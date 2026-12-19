"""Tests for Polaris extensions: OAuth Bearer passthrough, wire `usage` event, and packager helpers."""

from __future__ import annotations

import asyncio
import json
import sys
import tarfile
from io import BytesIO
from pathlib import Path

import pytest
from jsonschema import Draft202012Validator
from PIL import Image

from freefall.config import Config
from freefall.providers import anthropic as anthropic_mod
from freefall.providers import gemini as gemini_mod
from freefall.providers.base import Message, ProviderError, StreamTiming
from freefall.redact import redact
from freefall.server.session import HEADER, Session

ROOT = Path(__file__).resolve().parent.parent
SPEC = json.loads((ROOT / "protocol/freefall-protocol.v1.json").read_text(encoding="utf-8"))
VALIDATOR = Draft202012Validator(SPEC)


async def _collect(ait):
    return [chunk async for chunk in ait]


# ------------------------------------------------------------------ OAuth Bearer passthrough
def test_anthropic_oauth_bearer_header_and_fallback(monkeypatch):
    seen: list[dict] = []

    async def fake_sse(url, *, headers, payload, timing, base_url, model_spec):
        seen.append(dict(headers))
        yield {"type": "message_start", "message": {"usage": {"input_tokens": 321, "cache_read_input_tokens": 111}}}
        yield {"type": "content_block_delta", "delta": {"type": "text_delta", "text": 'say "ok"\n'}}
        yield {"type": "message_delta", "usage": {"output_tokens": 12}, "delta": {"stop_reason": "end_turn"}}
        yield {"type": "message_stop"}

    monkeypatch.setattr(anthropic_mod, "sse_json", fake_sse)

    # OAuth token set -> Authorization: Bearer, no x-api-key
    monkeypatch.setenv("ANTHROPIC_OAUTH_TOKEN", "oauth-ant-secret-token-999")
    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)
    monkeypatch.delenv("CLAUDE_API_KEY", raising=False)
    cfg = Config()
    assert cfg.api_key("anthropic") == "oauth-ant-secret-token-999"
    assert "oauth-ant-secret-token-999" not in redact("failed with oauth-ant-secret-token-999")

    p = anthropic_mod.create("claude-sonnet-4-6", cfg)
    chunks = asyncio.run(_collect(p.stream([Message(role="user", content="hi")])))
    assert chunks == ['say "ok"\n']
    assert seen[-1]["Authorization"] == "Bearer oauth-ant-secret-token-999"
    assert "x-api-key" not in seen[-1]
    assert p.timing.input_tokens == 321
    assert p.timing.output_tokens == 12
    assert p.timing.cached_tokens == 111

    # Fallback untouched to x-api-key when OAuth token is unset
    monkeypatch.delenv("ANTHROPIC_OAUTH_TOKEN", raising=False)
    monkeypatch.setenv("ANTHROPIC_API_KEY", "sk-ant-regular-key-123456")
    p2 = anthropic_mod.create("claude-sonnet-4-6", Config())
    asyncio.run(_collect(p2.stream([Message(role="user", content="hi")])))
    assert seen[-1]["x-api-key"] == "sk-ant-regular-key-123456"
    assert "Authorization" not in seen[-1]

    # Neither set -> ProviderError
    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)
    p3 = anthropic_mod.create("claude-sonnet-4-6", Config())
    with pytest.raises(ProviderError):
        asyncio.run(_collect(p3.stream([Message(role="user", content="hi")])))


def test_gemini_oauth_bearer_header_and_fallback(monkeypatch):
    seen: list[dict] = []

    async def fake_sse(url, *, headers, payload, timing, base_url, model_spec):
        seen.append(dict(headers))
        yield {
            "candidates": [{"content": {"parts": [{"text": 'say "ok"\n'}]}}],
            "usageMetadata": {
                "promptTokenCount": 400,
                "candidatesTokenCount": 25,
                "cachedContentTokenCount": 150,
            },
        }

    monkeypatch.setattr(gemini_mod, "sse_json", fake_sse)

    # OAuth token set -> Authorization: Bearer, no x-goog-api-key
    monkeypatch.setenv("GEMINI_OAUTH_TOKEN", "oauth-gem-secret-token-888")
    monkeypatch.delenv("GEMINI_API_KEY", raising=False)
    monkeypatch.delenv("GOOGLE_API_KEY", raising=False)
    cfg = Config()
    assert cfg.api_key("gemini") == "oauth-gem-secret-token-888"
    assert "oauth-gem-secret-token-888" not in redact("err oauth-gem-secret-token-888")

    p = gemini_mod.create("gemini-3-flash", cfg)
    chunks = asyncio.run(_collect(p.stream([Message(role="user", content="hi")])))
    assert chunks == ['say "ok"\n']
    assert seen[-1]["Authorization"] == "Bearer oauth-gem-secret-token-888"
    assert "x-goog-api-key" not in seen[-1]
    assert p.timing.input_tokens == 400
    assert p.timing.output_tokens == 25
    assert p.timing.cached_tokens == 150

    # Fallback untouched to x-goog-api-key when OAuth token is unset
    monkeypatch.delenv("GEMINI_OAUTH_TOKEN", raising=False)
    monkeypatch.setenv("GEMINI_API_KEY", "AIzaSyRegularKeyForTest123456789012345")
    p2 = gemini_mod.create("gemini-3-flash", Config())
    asyncio.run(_collect(p2.stream([Message(role="user", content="hi")])))
    assert seen[-1]["x-goog-api-key"] == "AIzaSyRegularKeyForTest123456789012345"
    assert "Authorization" not in seen[-1]

    # Neither set -> ProviderError
    monkeypatch.delenv("GEMINI_API_KEY", raising=False)
    p3 = gemini_mod.create("gemini-3-flash", Config())
    with pytest.raises(ProviderError):
        asyncio.run(_collect(p3.stream([Message(role="user", content="hi")])))


# ------------------------------------------------------------------ Wire `usage` event
class _FakeWS:
    def __init__(self):
        self.events: list[dict] = []
        self.session: Session | None = None

    async def send(self, msg):
        if isinstance(msg, str):
            ev = json.loads(msg)
            self.events.append(ev)
            if ev["type"] == "computer.commands" and self.session is not None:
                results = [
                    {"cmd_id": c["cmd_id"], "ok": True, "at": 1.0, "observed": {"via": "dry-run", "planned": []}}
                    for c in ev["data"]["cmds"]
                ]
                asyncio.create_task(
                    self.session.receive(
                        json.dumps(
                            {
                                "type": "computer.command.results",
                                "id": f"evt_ack_{len(self.events)}",
                                "session": self.session.id,
                                "ts": 1.0,
                                "data": {"results": results},
                            }
                        )
                    )
                )


class _UsageProvider:
    name = "anthropic:claude-sonnet-4-6"
    supports_images = True
    supports_audio_in = False

    def __init__(self):
        self.timing = StreamTiming()

    async def stream(self, messages, *, images=(), tools=(), max_tokens=800):
        self.timing = StreamTiming(input_tokens=1234, output_tokens=89, cached_tokens=500, cost_usd=0.006)
        self.timing.mark_token()
        yield 'done "all set"\n'
        self.timing.mark_done()


class _RecordingTelemetry:
    def __init__(self):
        self.rows: list[tuple[str, dict]] = []

    def event(self, type_: str, **fields):
        self.rows.append((type_, fields))

    def close(self):
        pass


def _jpeg() -> bytes:
    buf = BytesIO()
    Image.new("RGB", (64, 48), "white").save(buf, "JPEG")
    return buf.getvalue()


def test_session_emits_schema_valid_usage_event_and_forwards_telemetry():
    async def run():
        ws = _FakeWS()
        s = Session(Config(provider="fake:demo", decider="fake"), ws)
        ws.session = s
        rec = _RecordingTelemetry()
        s.telemetry = rec
        await s.create(SPEC["$defs"]["SessionCreate"]["examples"][0])
        s.media(HEADER.pack(1, 0.5, 1) + _jpeg())
        await s.receive(
            json.dumps(
                {
                    "type": "media.frame.meta",
                    "id": "e1",
                    "session": s.id,
                    "ts": 0.5,
                    "data": {"seq": 1, "width": 64, "height": 48, "display": 1, "scale": 2.0, "changed_rect": []},
                }
            )
        )
        b = s.brain(planning=True, model=_UsageProvider())
        await b.run("say done")
        # Let scheduled usage emit task finish
        if s._usage_tasks:
            await asyncio.gather(*list(s._usage_tasks))
        await s.close()
        return ws.events, rec.rows

    events, rows = asyncio.run(run())
    usage_events = [e for e in events if e["type"] == "usage"]
    assert len(usage_events) == 1
    ev = usage_events[0]
    assert not list(VALIDATOR.iter_errors(ev)), list(VALIDATOR.iter_errors(ev))
    assert ev["data"] == {
        "provider": "anthropic",
        "model": "claude-sonnet-4-6",
        "input_tokens": 1234,
        "output_tokens": 89,
        "cached_tokens": 500,
        "cost_usd": 0.006,
    }
    assert any(t == "turn_done" for t, _ in rows)


def test_session_listen_emits_live_transcript_on_ptt(monkeypatch):
    from freefall.server import session as session_mod

    class _FakeSTT:
        async def transcribe(self, pcm, rate):
            return "open safari"

    monkeypatch.setattr(session_mod, "make_stt", lambda *_a, **_k: _FakeSTT())

    async def run():
        ws = _FakeWS()
        s = Session(Config(stt="openai:gpt-4o-mini-transcribe", provider="fake:demo", decider="fake"), ws)
        ws.session = s
        started: list[tuple[str, bool]] = []

        async def fake_start(text, user=False):
            started.append((text, user))

        s.start = fake_start
        await s.create(SPEC["$defs"]["SessionCreate"]["examples"][0])
        voiced = b"\x00\x30" * 24000
        await s.listen(voiced)
        await s.close()
        return ws.events, started

    events, started = asyncio.run(run())
    transcript_events = [e for e in events if e["type"] == "live.transcript"]
    assert len(transcript_events) == 1
    ev = transcript_events[0]
    assert not list(VALIDATOR.iter_errors(ev)), list(VALIDATOR.iter_errors(ev))
    assert ev["data"] == {"role": "user", "text": "open safari", "final": True}
    assert started == [("open safari", True)]


# ------------------------------------------------------------------ Packager unit tests
def test_polaris_packager_pins_symlinks_manifest_and_deterministic_tar(tmp_path):
    sys.path.insert(0, str(ROOT / "scripts"))
    import build_polaris_component as bp
    import dmg_brain

    runtime_pins, build_pins = bp.polaris_pins(ROOT)
    assert runtime_pins
    assert "setuptools" in build_pins
    assert not any(k.startswith("pyobjc-") for k in runtime_pins)
    for excluded in ("onnxruntime", "onnx-asr", "numpy"):
        assert excluded not in runtime_pins

    lock_text = bp.filter_lock_text(dmg_brain.LOCK.read_text(encoding="utf-8"), runtime_pins | build_pins)
    assert "--hash=sha256:" in lock_text
    assert "pyobjc" not in lock_text
    assert "onnxruntime" not in lock_text

    # Stage synthetic payload with symlinks and verify zero-symlink elimination, build.json, and deterministic tar.
    stage = tmp_path / "stage"
    (stage / "brain/python/bin").mkdir(parents=True)
    (stage / "brain/python/lib").mkdir(parents=True)
    (stage / "freefall-client").write_bytes(b"client-bin")
    (stage / "brain/python/bin/python3.13").write_bytes(b"py-bin")
    (stage / "brain/python/bin/python3").symlink_to("python3.13")
    (stage / "brain/python/lib/libfoo.1.dylib").write_bytes(b"dylib")
    (stage / "brain/python/lib/libfoo.dylib").symlink_to("libfoo.1.dylib")

    bp.eliminate_symlinks(stage)
    assert not any(p.is_symlink() for p in stage.rglob("*"))
    assert not (stage / "brain/python/bin/python3").exists()
    assert (stage / "brain/python/bin/python3.13").is_file()

    manifest_path = bp.write_build_manifest(stage, "0.3.0-polaris.1", root=ROOT)
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    assert manifest["version"] == "0.3.0-polaris.1"
    assert manifest["binarySha256"] == bp.sha256_file(stage / "freefall-client")
    assert manifest["pythonSha256"] == bp.sha256_file(stage / "brain/python/bin/python3.13")
    assert "freefall-client" in manifest["files"]
    assert "brain/python/bin/python3.13" in manifest["files"]
    assert "build.json" not in manifest["files"]

    bp.check_limits(stage)
    a1 = tmp_path / "out1/freefall-0.3.0-polaris.1-darwin-arm64.tar.gz"
    a2 = tmp_path / "out2/freefall-0.3.0-polaris.1-darwin-arm64.tar.gz"
    d1 = bp.pack_deterministic(stage, a1)
    d2 = bp.pack_deterministic(stage, a2)
    assert d1 == d2
    with tarfile.open(a1, "r:gz") as tf:
        members = tf.getmembers()
        assert all(not m.issym() and not m.islnk() for m in members)
        names = {m.name for m in members}
        assert {"freefall-client", "brain/python/bin/python3.13", "build.json"} <= names


def test_owner_verified_session_steers_active_task_instead_of_busy_error():
    async def run():
        ws = _FakeWS()
        cfg = Config(provider="fake:demo", decider="local", confirmations=False)
        sess = Session(cfg, ws)
        ws.session = sess
        sess.owner = True
        sess.mode = "dry-run"
        sess.modes = {"dry-run"}

        # Simulate an active in-flight task
        gate = asyncio.Event()
        async def stalled_job():
            await gate.wait()

        sess.job = asyncio.create_task(stalled_job())
        assert sess.turn_busy()

        # Spoken steering while busy must cleanly stop the old task and start the new one
        # (never emitting 'Speech recognized. Task did not start.').
        async def fake_transcribe(_pcm):
            return "scroll down"

        sess.transcribe = fake_transcribe  # type: ignore[method-assign]
        # Non-silent PCM so heard_speech() returns True
        pcm = (b"\x00\x20" * 4800)
        await sess.listen(pcm)
        errors = [e for e in ws.events if e.get("type") == "error"]
        assert not errors, f"unexpected error during voice steering: {errors}"
        transcripts = [e for e in ws.events if e.get("type") == "live.transcript"]
        assert any(t["data"]["text"] == "scroll down" for t in transcripts)
        await sess.close()

    asyncio.run(run())


def test_openai_responses_adds_low_reasoning_and_headroom_for_gpt6_luna():
    from freefall.providers.openai_responses import THINKING_HEADROOM, _is_reasoning_model

    assert _is_reasoning_model("gpt-6-luna") is True
    assert _is_reasoning_model("gpt-5.4-mini") is True
    assert _is_reasoning_model("o3-mini") is True
    assert _is_reasoning_model("gpt-4o") is False
    assert THINKING_HEADROOM == 2048
