#!/usr/bin/env python3
"""Build a self-contained arm64 Polaris component archive for Freefall.

Outputs (under --out, default dist/polaris):
  freefall-<version>-darwin-arm64.tar.gz
  SHA256SUMS

Constraints enforced to match Polaris's component_install.rs:
  - ZERO symlinks anywhere in the staged payload or archive
  - <= 10,000 entries
  - <= 96 MiB per file
  - <= 256 MiB compressed archive
  - <= 512 MiB unpacked payload
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))

import dmg_brain  # noqa: E402

# Polaris component_install.rs hard limits.
MAX_ENTRIES = 10_000
MAX_FILE_BYTES = 96 * 1024 * 1024
MAX_ARCHIVE_BYTES = 256 * 1024 * 1024
MAX_UNPACKED_BYTES = 512 * 1024 * 1024

PY_BIN_REL = f"brain/python/bin/python{dmg_brain.PY_MINOR}"
SMOKE_IMPORTS = (
    "sys",
    "freefall.cli",
    "freefall.server",
    "websockets",
    "httpx",
    "PIL",
    "mcp",
    "cryptography",
    "pydantic_core",
)


def log(msg: str) -> None:
    print(f"[polaris-build] {msg}", flush=True)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def polaris_pins(root: Path = ROOT) -> tuple[dict[str, str], dict[str, str]]:
    """Runtime and build pins for Polaris: base deps minus pyobjc-* and local-stt."""
    pyproject = root / "pyproject.toml"
    base_runtime = dmg_brain.pinned(pyproject, extras=(), platform="darwin", py_minor=dmg_brain.PY_MINOR)
    runtime_pins = {name: ver for name, ver in base_runtime.items() if not name.startswith("pyobjc-")}
    build_pins = dmg_brain.pinned(pyproject, build=True, extras=(), platform="darwin", py_minor=dmg_brain.PY_MINOR)
    return runtime_pins, build_pins


def filter_lock_text(lock_text: str, keep_pins: dict[str, str]) -> str:
    """Extract exact hash-locked blocks from scripts/brain-lock.txt for `keep_pins`."""
    parsed = dmg_brain.parse_lock(lock_text)
    problems = [
        f"{name}: lock={parsed[name][0] if name in parsed else 'missing'}, pinned={ver}"
        for name, ver in sorted(keep_pins.items())
        if parsed.get(name, ("",))[0] != ver
    ]
    problems += [f"{name}: missing sha256 hashes in lock" for name in sorted(keep_pins) if name in parsed and not parsed[name][1]]
    if problems:
        raise SystemExit("error: scripts/brain-lock.txt mismatch for Polaris pins: " + "; ".join(problems))

    lines: list[str] = []
    for name in sorted(keep_pins):
        ver, hashes = parsed[name]
        lines.append(f"{name}=={ver} \\")
        for i, digest in enumerate(hashes):
            suffix = " \\" if i + 1 < len(hashes) else ""
            lines.append(f"    --hash=sha256:{digest}{suffix}")
    return "\n".join(lines) + "\n"


def build_freefall_client(root: Path) -> Path:
    """Build release arm64 `freefall-client` via SwiftPM."""
    log("building freefall-client (release)...")
    app_dir = root / "app"
    subprocess.run(
        ["swift", "build", "-c", "release", "--product", "freefall-client"],
        cwd=app_dir,
        check=True,
    )
    bin_dir = subprocess.run(
        ["swift", "build", "-c", "release", "--show-bin-path"],
        cwd=app_dir,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()
    binary = Path(bin_dir) / "freefall-client"
    if not binary.is_file():
        raise SystemExit(f"error: expected built binary at {binary}")
    return binary


def referenced_dylib_names(root: Path) -> set[str]:
    """Basenames referenced by LC_LOAD_DYLIB across all Mach-O binaries under `root`."""
    refs: set[str] = set()
    for p in root.rglob("*"):
        if not dmg_brain.is_macho(p):
            continue
        out = subprocess.run(["otool", "-L", str(p)], capture_output=True, text=True, check=True).stdout
        for line in out.splitlines()[1:]:
            target = line.strip().split(" ", 1)[0]
            if target:
                refs.add(Path(target).name)
    return refs


def eliminate_symlinks(stage: Path) -> None:
    """Remove or materialize every symlink in `stage` so ZERO symlinks remain."""
    py_bin = stage / "brain" / "python" / "bin"
    # Keep only the concrete python3.13 binary; drop python/python3 wrapper symlinks.
    if py_bin.is_dir():
        for name in ("python", "python3"):
            p = py_bin / name
            if p.is_symlink():
                p.unlink()

    dylib_refs = referenced_dylib_names(stage)
    # Process deepest paths first so directory symlinks (if any) resolve cleanly.
    symlinks = sorted((p for p in stage.rglob("*") if p.is_symlink()), key=lambda p: (-len(p.parts), str(p)))
    for link in symlinks:
        if not link.is_symlink():
            continue
        resolved = link.resolve()
        if not resolved.exists() or stage.resolve() not in resolved.parents:
            link.unlink()
            continue
        if resolved.is_file() and link.name in dylib_refs:
            link.unlink()
            shutil.copy2(resolved, link)
        else:
            link.unlink()

    remaining = [str(p.relative_to(stage)) for p in stage.rglob("*") if p.is_symlink()]
    if remaining:
        raise SystemExit("error: symlinks remain in staged payload: " + ", ".join(remaining[:20]))
    log("verified: zero symlinks in staged payload")


def stage_brain(stage: Path, cache: Path, work: Path, root: Path = ROOT) -> Path:
    """Stage pruned CPython 3.13 + hash-locked freefall brain (no local-stt, no pyobjc)."""
    tarball = dmg_brain.fetch(cache)
    brain = stage / "brain"
    shutil.rmtree(brain, ignore_errors=True)
    brain.mkdir(parents=True)

    with tarfile.open(tarball) as tar:
        members = list(dmg_brain._safe_members(tar))
        if hasattr(tarfile, "data_filter"):
            tar.extractall(brain, members=members, filter="data")
        else:
            tar.extractall(brain, members=members)  # noqa: S202

    py = brain / "python" / "bin" / f"python{dmg_brain.PY_MINOR}"
    if not py.is_file():
        raise SystemExit(f"error: expected runtime interpreter at {py}")
    log(f"unpacked CPython: {subprocess.run([str(py), '--version'], capture_output=True, text=True, check=True).stdout.strip()}")

    pip_work = work / "pip"
    shutil.rmtree(pip_work, ignore_errors=True)
    pip_work.mkdir(parents=True)

    runtime_pins, build_pins = polaris_pins(root)
    all_pins = runtime_pins | build_pins
    filtered_lock = pip_work / "polaris-lock.txt"
    filtered_lock.write_text(filter_lock_text(dmg_brain.LOCK.read_text(encoding="utf-8"), all_pins), encoding="utf-8")

    # Copy clean project source for offline wheel build.
    project = pip_work / "project"
    shutil.copytree(root / "src", project / "src", ignore=shutil.ignore_patterns("__pycache__", "*.pyc", "*.egg-info"))
    for name in ("pyproject.toml", "README.md", "LICENSE"):
        shutil.copy2(root / name, project / name)

    env = {k: v for k, v in os.environ.items() if not k.startswith(("PIP_", "PYTHON"))}
    env.update(PIP_CONFIG_FILE=os.devnull, PIP_NO_INPUT="1", TMPDIR=str(pip_work))
    report_path = pip_work / "report.json"
    common = [
        "-I",
        "-m",
        "pip",
        "install",
        "--quiet",
        "--disable-pip-version-check",
        "--no-cache-dir",
        "--no-compile",
        "--no-warn-script-location",
        "--no-deps",
    ]

    def pip(args: list[str], what: str) -> None:
        out = subprocess.run([str(py), *args], env=env, cwd=pip_work, capture_output=True, text=True)
        if out.returncode != 0:
            raise SystemExit(f"error: pip could not {what}:\n{out.stdout[-2000:]}{out.stderr[-4000:]}")

    pip(
        common
        + [
            "--require-hashes",
            "--only-binary",
            ":all:",
            "--index-url",
            dmg_brain.INDEX_URL,
            "--report",
            str(report_path),
            "-r",
            str(filtered_lock),
        ],
        "install hash-locked Polaris dependencies",
    )
    rows = [
        r
        for r in dmg_brain.check_report(json.loads(report_path.read_text(encoding="utf-8")), all_pins)
        if r["name"] in runtime_pins
    ]
    pip(common + ["--no-build-isolation", "--no-index", str(project)], "install freefall brain")
    log(f"installed {len(rows)} hash-locked runtime dependencies (excluded local-stt and pyobjc)")

    dmg_brain.strip_install_paths(brain / "python")
    dmg_brain.prune(brain / "python")

    # Remove console scripts in bin/ (they carry absolute build-host shebangs); keep python3.13 only.
    for script in (brain / "python" / "bin").iterdir():
        if script.name != f"python{dmg_brain.PY_MINOR}":
            if script.is_dir() and not script.is_symlink():
                shutil.rmtree(script)
            else:
                script.unlink()

    # Byte-compile cleanly with relative paths so startup is fast and leak-free.
    subprocess.run(
        [
            str(py),
            "-I",
            "-B",
            "-m",
            "compileall",
            "-f",
            "-q",
            "-j",
            "0",
            "--invalidation-mode",
            "unchecked-hash",
            "-s",
            str(brain / "python"),
            "-p",
            "/",
            str(brain / "python" / "lib"),
        ],
        check=True,
        env=env,
        stdout=subprocess.DEVNULL,
    )
    return py


def sign_payload(stage: Path, identity: str | None, work: Path) -> None:
    """Inside-out codesigning for every .dylib/.so, python3.13, and freefall-client."""
    libs, exes = dmg_brain.macho_files(stage / "brain")
    ents = dmg_brain.brain_entitlements(identity is None, work / "entitlements")
    for i in range(0, len(libs), 64):
        subprocess.run(
            dmg_brain.codesign_args(identity) + [str(p) for p in libs[i : i + 64]],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    if exes:
        subprocess.run(
            dmg_brain.codesign_args(identity, ents) + [str(p) for p in exes],
            check=True,
            stderr=subprocess.DEVNULL,
        )
    client_bin = stage / "freefall-client"
    subprocess.run(
        dmg_brain.codesign_args(identity) + [str(client_bin)],
        check=True,
        stderr=subprocess.DEVNULL,
    )
    for target in [*exes, client_bin]:
        subprocess.run(["codesign", "--verify", "--strict", str(target)], check=True)
    log(
        f"codesigned {len(libs)} libraries, {len(exes)} python executable(s), and freefall-client "
        f"({'identity' if identity else 'ad-hoc'})"
    )


def smoke_test(stage: Path) -> None:
    """Verify staged freefall-client and python3.13 brain work standalone."""
    clean_env = {"PATH": "/usr/bin:/bin", "HOME": os.environ.get("HOME", "/")}
    client_bin = stage / "freefall-client"
    py_bin = stage / PY_BIN_REL

    r_client = subprocess.run([str(client_bin), "--version"], capture_output=True, text=True, env=clean_env, cwd="/")
    if r_client.returncode != 0 or not r_client.stdout.strip():
        raise SystemExit(f"error: smoke test failed for freefall-client --version: {r_client.stderr}")

    r_py = subprocess.run([str(py_bin), "-I", "-m", "freefall", "--version"], capture_output=True, text=True, env=clean_env, cwd="/")
    if r_py.returncode != 0 or not r_py.stdout.strip():
        raise SystemExit(f"error: smoke test failed for python3.13 -I -m freefall --version: {r_py.stderr}")

    import_code = f"import {', '.join(SMOKE_IMPORTS)}; print(sys.version.split()[0])"
    r_imp = subprocess.run([str(py_bin), "-I", "-B", "-c", import_code], capture_output=True, text=True, env=clean_env, cwd="/")
    if r_imp.returncode != 0:
        raise SystemExit(f"error: smoke import failed:\n{r_imp.stderr[-2000:]}")

    log(f"smoke ok: {r_client.stdout.strip()} | {r_py.stdout.strip()} (Python {r_imp.stdout.strip()})")


def check_limits(stage: Path) -> tuple[int, int]:
    """Verify Polaris component_install.rs constraints before packing."""
    entries = list(stage.rglob("*"))
    file_count = 0
    total_bytes = 0
    for p in entries:
        if p.is_symlink():
            raise SystemExit(f"error: symlink forbidden in Polaris component: {p.relative_to(stage)}")
        if p.is_file():
            file_count += 1
            size = p.stat().st_size
            if size > MAX_FILE_BYTES:
                raise SystemExit(f"error: file exceeds 96 MiB limit ({size} bytes): {p.relative_to(stage)}")
            total_bytes += size
    if len(entries) > MAX_ENTRIES:
        raise SystemExit(f"error: entry count {len(entries)} exceeds Polaris limit of {MAX_ENTRIES}")
    if total_bytes > MAX_UNPACKED_BYTES:
        raise SystemExit(f"error: unpacked size {total_bytes} exceeds Polaris limit of {MAX_UNPACKED_BYTES}")
    log(f"limits ok: {len(entries)} entries ({file_count} files), {total_bytes / (1024 * 1024):.1f} MiB unpacked")
    return len(entries), total_bytes


def write_build_manifest(stage: Path, version: str, root: Path = ROOT) -> Path:
    """Write stage/build.json with version, commit, binary/python sha256, and full file hash map."""
    files_map: dict[str, str] = {}
    for p in sorted(stage.rglob("*"), key=lambda x: str(x.relative_to(stage))):
        if p.is_file() and p.name != "build.json":
            rel = p.relative_to(stage).as_posix()
            files_map[rel] = sha256_file(p)
    manifest = {
        "version": version,
        "commit": dmg_brain.git_head(root),
        "binarySha256": files_map["freefall-client"],
        "pythonSha256": files_map[PY_BIN_REL],
        "files": files_map,
    }
    out = stage / "build.json"
    out.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return out


def pack_deterministic(stage: Path, archive_path: Path) -> str:
    """Pack `stage` into a deterministic .tar.gz (no symlinks, sorted entries, mtime=0)."""
    archive_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = archive_path.with_suffix(".gz.part")

    def normalize(ti: tarfile.TarInfo) -> tarfile.TarInfo:
        if ti.issym() or ti.islnk():
            raise SystemExit(f"error: link forbidden in archive: {ti.name}")
        ti.uid = 0
        ti.gid = 0
        ti.uname = ""
        ti.gname = ""
        ti.mtime = 0
        return ti

    entries = sorted(stage.rglob("*"), key=lambda p: p.relative_to(stage).as_posix())
    with tmp.open("wb") as raw_fh:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw_fh, mtime=0) as gz:
            with tarfile.open(fileobj=gz, mode="w") as tar:
                for p in entries:
                    arcname = p.relative_to(stage).as_posix()
                    tar.add(p, arcname=arcname, recursive=False, filter=normalize)
    tmp.replace(archive_path)

    archive_size = archive_path.stat().st_size
    if archive_size > MAX_ARCHIVE_BYTES:
        raise SystemExit(f"error: archive exceeds 256 MiB limit ({archive_size} bytes)")
    digest = sha256_file(archive_path)
    log(f"packed {archive_path.name} ({archive_size / (1024 * 1024):.1f} MiB, sha256={digest[:16]}...)")
    return digest


def build(
    *,
    version: str,
    out_dir: Path,
    work_dir: Path,
    cache_dir: Path,
    identity: str | None,
    binary: Path | None = None,
    root: Path = ROOT,
) -> Path:
    stage = work_dir / "stage"
    shutil.rmtree(stage, ignore_errors=True)
    stage.mkdir(parents=True)

    client_bin = binary if binary is not None else build_freefall_client(root)
    shutil.copy2(client_bin, stage / "freefall-client")
    os.chmod(stage / "freefall-client", 0o755)

    stage_brain(stage, cache_dir, work_dir, root=root)
    eliminate_symlinks(stage)
    sign_payload(stage, identity, work_dir)
    smoke_test(stage)
    write_build_manifest(stage, version, root=root)
    check_limits(stage)

    archive = out_dir / f"freefall-{version}-darwin-arm64.tar.gz"
    digest = pack_deterministic(stage, archive)
    sums = out_dir / "SHA256SUMS"
    sums.write_text(f"{digest}  {archive.name}\n", encoding="utf-8")
    log(f"wrote {sums}")
    return archive


def main(argv: list[str] | None = None) -> int:
    default_version = dmg_brain._project_version(ROOT)
    ap = argparse.ArgumentParser(description="Build self-contained arm64 Polaris component archive for Freefall.")
    ap.add_argument("--version", default=default_version, help=f"component version string (default: {default_version})")
    ap.add_argument("--out", type=Path, default=ROOT / "dist" / "polaris", help="output directory for archive and SHA256SUMS")
    ap.add_argument("--work", type=Path, default=ROOT / "build" / "polaris", help="scratch work directory")
    ap.add_argument("--cache", type=Path, default=ROOT / "build" / "dmg" / "cache", help="python-build-standalone download cache")
    ap.add_argument("--identity", default=os.environ.get("CODESIGN_IDENTITY", ""), help="codesign identity (default: $CODESIGN_IDENTITY or ad-hoc)")
    ap.add_argument("--binary", type=Path, default=None, help="pre-built freefall-client binary (skips swift build)")
    args = ap.parse_args(argv)

    build(
        version=args.version,
        out_dir=args.out.resolve(),
        work_dir=args.work.resolve(),
        cache_dir=args.cache.resolve(),
        identity=args.identity.strip() or None,
        binary=args.binary.resolve() if args.binary else None,
        root=ROOT,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
