import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore
@testable import freefall_client

private final class FakeMic: MicrophoneStreaming {
    var onChunk: ((Data) -> Void)?
    var onLevel: ((Double) -> Void)?
    var deviceID: UInt32?
    var starts = 0
    var stops = 0
    func start() throws { starts += 1 }
    func stop() { stops += 1 }
}

@Suite struct PolarisBridgeTests {
    private func decodeJSON(_ line: String) throws -> [String: JSONValue] {
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
        guard case .object(let o) = v else { Issue.record("expected JSON object"); return [:] }
        return o
    }

    @Test func decodeAllSupportedCommands() throws {
        let cfg = try PolarisCommand.decode(#"{"type":"configure","mode":"drive","capture":"app","targetApp":"Safari","confirmations":false,"driveConsent":true,"hideSystemCursor":true,"mic":false}"#)
        guard case .configure(let p) = cfg else { Issue.record("expected configure"); return }
        #expect(p.mode == .drive)
        #expect(p.capture == .app)
        #expect(p.targetApp == "Safari")
        #expect(p.confirmations == false)
        #expect(p.driveConsent == true)
        #expect(p.hideSystemCursor == true)
        #expect(p.mic == false)

        #expect(try PolarisCommand.decode(#"{"type":"send_text","text":"open mail"}"#) == .sendText("open mail"))
        #expect(try PolarisCommand.decode(#"{"type":"set_memory","text":"prefer Safari"}"#) == .setMemory("prefer Safari"))
        #expect(try PolarisCommand.decode(#"{"type":"confirm_reply","id":"c1","approved":true}"#) == .confirmReply(id: "c1", approved: true))
        #expect(try PolarisCommand.decode(#"{"type":"talk_start"}"#) == .talkStart)
        #expect(try PolarisCommand.decode(#"{"type":"talk_end"}"#) == .talkEnd)
        #expect(try PolarisCommand.decode(#"{"type":"live_start","provider":"gemini-live:gemini-4-live","speak":true}"#) == .liveStart(provider: "gemini-live:gemini-4-live", speak: true))
        #expect(try PolarisCommand.decode(#"{"type":"live_stop"}"#) == .liveStop)
        #expect(try PolarisCommand.decode(#"{"type":"stop"}"#) == .stop)
        #expect(try PolarisCommand.decode(#"{"type":"resume"}"#) == .resume)
        #expect(try PolarisCommand.decode(#"{"type":"observe","reqId":"o1"}"#) == .observe(reqId: "o1"))
        #expect(try PolarisCommand.decode(#"{"type":"act","reqId":"a1","lines":["click 10 20","wait 50"]}"#) == .act(reqId: "a1", lines: ["click 10 20", "wait 50"]))
        #expect(try PolarisCommand.decode(#"{"type":"doctor","reqId":"d1"}"#) == .doctor(reqId: "d1"))
        #expect(try PolarisCommand.decode(#"{"type":"quit"}"#) == .quit)

        #expect(throws: PolarisCommand.DecodeError.invalidJSON) { _ = try PolarisCommand.decode("not json") }
        #expect(throws: PolarisCommand.DecodeError.missingType) { _ = try PolarisCommand.decode("{}") }
        #expect(throws: PolarisCommand.DecodeError.unknownType("bogus")) { _ = try PolarisCommand.decode(#"{"type":"bogus"}"#) }
    }

    @MainActor @Test func bridgeEmitsDoctorConfigureSessionEventsActAndQuit() async throws {
        let lock = NSLock()
        var lines: [String] = []
        let writer = NDJSONWriter { line in lock.withLock { lines.append(line) } }
        let secretToken = "super-secret-owner-token-12345"
        let bridge = PolarisBridge(
            brainURL: URL(string: "ws://127.0.0.1:8765/v1/session")!,
            ownerToken: secretToken,
            writer: writer
        )
        bridge.autoStartSession = false
        var cursorStates: [Bool] = []
        bridge.cursorControl = { cursorStates.append($0) }
        let fakeMic = FakeMic()
        bridge.makeMic = { fakeMic }
        bridge.doctorCheck = {
            [
                "screenRecording": .bool(true),
                "accessibility": .bool(true),
                "inputMonitoring": .bool(false),
                "microphone": .bool(true),
            ]
        }
        var exited = false
        bridge.onExit = { exited = true }

        // 1. Doctor
        bridge.handleLine(#"{"type":"doctor","reqId":"req-doc"}"#)
        let doc = try decodeJSON(lock.withLock { lines.last! })
        #expect(doc["type"]?.string == "doctor_result")
        #expect(doc["reqId"]?.string == "req-doc")
        #expect(doc["screenRecording"]?.bool == true)
        #expect(doc["inputMonitoring"]?.bool == false)

        // 2. Drive without consent is rejected
        bridge.handleLine(#"{"type":"configure","mode":"drive","driveConsent":false}"#)
        let err = try decodeJSON(lock.withLock { lines.last! })
        #expect(err["type"]?.string == "error")
        #expect(err["code"]?.string == "drive_consent_required")

        // 3. Valid configure creates headless session (overlay == nil) and hides cursor
        bridge.handleLine(#"{"type":"configure","mode":"dry-run","capture":"screen","hideSystemCursor":true,"mic":true}"#)
        #expect(cursorStates == [true])
        let s = try #require(bridge.session)
        #expect(s.overlay == nil)
        #expect(s.config.ownerToken == secretToken)

        // 4. Simulated brain events forward to NDJSON
        s.events.connected(SessionCreated(session: "s_42", brain: "0.3.0", provider: "anthropic:claude-sonnet-4-6", decider: "local"))
        s.events.label(LabelUpdated(label: "Thinking", detail: "step 1"))
        s.events.pointer?("preview", 320, 240, nil)
        s.events.confirm?("cf_9", "Send email?", 10)
        s.events.safety(SafetyEvent(cmd_id: "c1", risk: 0.2, outcome: "allow", reason: nil, target: nil, frame_seq: nil, withdrawn: nil), true)
        s.events.say("Done!")
        s.events.liveTranscript(LiveTranscript(role: "user", text: "open Safari", final: true))
        s.events.guide(GuideMark(kind: "point", point: CGPoint(x: 10, y: 20), label: "Here"))
        s.events.task(TaskUpdated(taskID: "t1", state: "done", title: "Open Safari"))
        s.events.nack?("escape")
        s.events.micLevel?(0.42)
        s.events.usage?(UsageEvent(provider: "anthropic", model: "claude-sonnet-4-6", input_tokens: 500, output_tokens: 100, cached_tokens: 200, cost_usd: 0.004))

        // 5. Talk start/end drives mic
        bridge.handleLine(#"{"type":"talk_start"}"#)
        #expect(fakeMic.starts == 1)
        bridge.handleLine(#"{"type":"talk_end"}"#)
        #expect(fakeMic.stops == 1)

        // 5b. Cached frame -> observe emits observe_result with jpegBase64, width, height, display, elements
        let disp = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 800, heightPt: 600, scale: 2)
        let fakeFrame = CapturedFrame(jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]), seq: 1, ts: 1.0, width: 800, height: 600, display: disp)
        s.events.frame(fakeFrame)
        bridge.handleLine(#"{"type":"observe","reqId":"obs-1"}"#)
        for _ in 0..<60 {
            let hasObs = lock.withLock { lines.contains { $0.contains(#""type":"observe_result""#) } }
            if hasObs { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // 5c. action_done forwarding
        s.events.commandDone(WireCommand(cmdID: "c9", line: "click 10 20"), ExecOutcome(ok: true, via: "dry-run"))

        // 6. Act runs dry-run lines asynchronously and emits act_result
        bridge.handleLine(#"{"type":"act","reqId":"a-1","lines":["click 10 20","bogus line"]}"#)
        for _ in 0..<60 {
            let hasAct = lock.withLock { lines.contains { $0.contains(#""type":"act_result""#) } }
            if hasAct { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // 7. Quit restores cursor and exits
        bridge.handleLine(#"{"type":"quit"}"#)
        #expect(cursorStates == [true, false])
        #expect(exited)

        let emitted = lock.withLock { lines }
        // Owner token must NEVER appear in emitted output!
        #expect(!emitted.contains { $0.contains(secretToken) })

        let types = Set(try emitted.compactMap { try decodeJSON($0)["type"]?.string })
        let expected: Set<String> = [
            "doctor_result", "error", "ready", "label", "pointer", "action_done",
            "confirm_request", "safety", "say", "transcript", "guide_mark",
            "task", "nack", "mic_level", "usage", "observe_result", "act_result",
        ]
        #expect(expected.isSubset(of: types))
    }
}
