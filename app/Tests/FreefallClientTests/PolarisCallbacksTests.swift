import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

@Suite struct PolarisCallbacksTests {
    @MainActor @Test func confirmCallbackDefersToReplyConfirmWithoutOverlay() {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        let s = ClientSession(config: cfg, overlay: nil)

        var prompts: [(id: String, summary: String, countdown: Double)] = []
        s.events.confirm = { id, summary, wait in
            prompts.append((id, summary, wait))
        }

        s.handle(Envelope(
            type: EventType.confirmRequest,
            ts: 1,
            data: ["confirm_id": "cf_1", "summary": "Delete file?", "countdown_s": 8]
        ))

        #expect(prompts.count == 1)
        #expect(prompts[0].id == "cf_1")
        #expect(prompts[0].summary == "Delete file?")
        #expect(prompts[0].countdown == 8)
        // Did not auto-reply while callback is set.
        #expect(s.connection.sentEvents == 0)

        s.replyConfirm(id: "cf_1", approved: true)
        #expect(s.connection.sentEvents == 1)
    }

    @MainActor @Test func confirmFallsBackToAutoConfirmPolicyWhenCallbackUnset() {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        cfg.autoConfirm = false
        let s = ClientSession(config: cfg, overlay: nil)

        s.handle(Envelope(
            type: EventType.confirmRequest,
            ts: 1,
            data: ["confirm_id": "cf_2", "summary": "Quit?", "countdown_s": 5]
        ))
        #expect(s.connection.sentEvents == 1)
    }

    @MainActor @Test func pointerPreviewActAndCancelFireWithoutOverlay() async throws {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        cfg.flyToTargets = true
        let s = ClientSession(config: cfg, overlay: nil)

        let display = DisplayGeometry(id: 1, x: 100, y: 200, widthPt: 1000, heightPt: 500, scale: 2)
        let mapping = Mapping(shotW: 1000, shotH: 500, display: display)
        s.latest = mapping
        s.frames[1] = mapping

        var events: [(kind: String, x: Double, y: Double, action: String?)] = []
        s.events.pointer = { kind, x, y, action in
            events.append((kind, x, y, action))
        }

        // Preview from computer.safety.started
        s.handle(Envelope(
            type: EventType.safetyStarted,
            ts: 1,
            data: ["cmd_id": "c1", "frame_seq": 1, "target": ["x": 50, "y": 25]]
        ))
        #expect(events.count == 1)
        #expect(events[0].kind == "preview")
        let p1 = mapping.toGlobal(50, 25)
        #expect(events[0].x == p1.x)
        #expect(events[0].y == p1.y)
        #expect(events[0].action == nil)

        // Cancel on block
        s.handle(Envelope(
            type: EventType.safetyFinished,
            ts: 1.1,
            data: ["cmd_id": "c1", "outcome": "block", "reason": "blocked"]
        ))
        #expect(events.count == 2)
        #expect(events[1].kind == "cancel")

        // Act on command execution
        s.handle(Envelope(
            type: EventType.commands,
            ts: 1.2,
            data: ["frame_seq": 1, "cmds": [["cmd_id": "c2", "line": "click 10 20", "mode": "dry-run"]]]
        ))
        #expect(events.count == 3)
        #expect(events[2].kind == "act")
        let p2 = mapping.toGlobal(10, 20)
        #expect(events[2].x == p2.x)
        #expect(events[2].y == p2.y)
        #expect(events[2].action == "click")

        // Cancel on userStop
        s.userStop()
        #expect(events.last?.kind == "cancel")
    }

    @MainActor @Test func nackCallbackReportsUserInputAndEscape() {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        let s = ClientSession(config: cfg, overlay: nil)

        var reasons: [String] = []
        s.events.nack = { reasons.append($0) }

        s.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": "Thinking"]))
        s.userInput(.interrupt)
        #expect(reasons == ["user_input"])

        s.resumeInput()
        s.userStop()
        #expect(reasons == ["user_input", "escape"])
    }

    @MainActor @Test func micLevelThrottlesWithin50msAndClamps() async throws {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        let s = ClientSession(config: cfg, overlay: nil)

        var levels: [Double] = []
        s.events.micLevel = { levels.append($0) }

        // Loud PCM16 chunk (~0.5 amplitude)
        let loud = PCMChunker.littleEndian([Int16](repeating: 16384, count: 160))
        s.sendAudio(loud, seq: 1)
        // Immediate second chunk within 50 ms should be throttled.
        s.sendAudio(loud, seq: 2)
        #expect(levels.count == 1)
        #expect(levels[0] > 0.5 && levels[0] <= 1.0)

        try await Task.sleep(nanoseconds: 60_000_000)
        s.reportMicLevel(2.5)
        #expect(levels.count == 2)
        #expect(levels[1] == 1.0)
    }

    @MainActor @Test func usageCallbackReceivesBrainUsageEvent() {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        let s = ClientSession(config: cfg, overlay: nil)

        var received: [UsageEvent] = []
        s.events.usage = { received.append($0) }

        s.handle(Envelope(
            type: EventType.usage,
            ts: 2.0,
            data: [
                "provider": "anthropic",
                "model": "claude-sonnet-4-6",
                "input_tokens": 1200,
                "output_tokens": 180,
                "cached_tokens": 400,
                "cost_usd": 0.012,
            ]
        ))

        #expect(received.count == 1)
        #expect(received[0].provider == "anthropic")
        #expect(received[0].model == "claude-sonnet-4-6")
        #expect(received[0].input_tokens == 1200)
        #expect(received[0].output_tokens == 180)
        #expect(received[0].cached_tokens == 400)
        #expect(received[0].cost_usd == 0.012)
    }
}
