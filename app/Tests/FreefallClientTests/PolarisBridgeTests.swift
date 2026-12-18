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

private final class StubOnDeviceRecognizer: OnDeviceRecognizer {
    var text: String
    init(text: String = "open calendar") { self.text = text }
    func supportsOnDevice(_ locale: Locale) -> Bool { true }
    func authorize() async -> Bool { true }
    func transcribe(_ pcm: Data, locale: Locale) async throws -> String { text }
}

private func makePCMChunk(amplitude: Int16, durationMs: Int = 40, sampleRate: Int = 24_000) -> Data {
    let count = sampleRate * durationMs / 1000
    return PCMChunker.littleEndian([Int16](repeating: amplitude, count: count))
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
        #expect(try PolarisCommand.decode(#"{"type":"handsfree_start"}"#) == .handsfreeStart)
        #expect(try PolarisCommand.decode(#"{"type":"handsfree_stop"}"#) == .handsfreeStop)
        #expect(try PolarisCommand.decode(#"{"type":"set_cursor_hidden","hidden":true}"#) == .setCursorHidden(true))
        #expect(try PolarisCommand.decode(#"{"type":"set_cursor_hidden","hidden":false}"#) == .setCursorHidden(false))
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

    @MainActor @Test func setCursorHiddenCommandDispatchesWithoutRecreatingSession() throws {
        let writer = NDJSONWriter { _ in }
        let bridge = PolarisBridge(
            brainURL: URL(string: "ws://127.0.0.1:8765/v1/session")!,
            writer: writer
        )
        bridge.autoStartSession = false
        bridge.defaultOnDeviceSpeech = nil
        var cursorStates: [Bool] = []
        bridge.cursorControl = { cursorStates.append($0) }
        var createdCount = 0
        bridge.sessionFactory = { cfg in
            createdCount += 1
            return ClientSession(config: cfg, overlay: nil)
        }

        // Works before configure without creating a session
        bridge.handleLine(#"{"type":"set_cursor_hidden","hidden":true}"#)
        #expect(cursorStates == [true])
        #expect(bridge.session == nil)
        #expect(createdCount == 0)

        // Configure creates session once
        bridge.handleLine(#"{"type":"configure","mode":"dry-run","capture":"screen"}"#)
        let firstSession = try #require(bridge.session)
        #expect(createdCount == 1)

        // Subsequent set_cursor_hidden toggles do NOT touch or recreate ClientSession
        bridge.handleLine(#"{"type":"set_cursor_hidden","hidden":false}"#)
        bridge.handleLine(#"{"type":"set_cursor_hidden","hidden":true}"#)
        #expect(cursorStates == [true, false, true])
        #expect(bridge.session === firstSession)
        #expect(createdCount == 1)

        // Missing/non-bool 'hidden' is rejected cleanly
        #expect(throws: PolarisCommand.DecodeError.invalidField("set_cursor_hidden requires bool 'hidden'")) {
            _ = try PolarisCommand.decode(#"{"type":"set_cursor_hidden","hidden":"yes"}"#)
        }
    }

    @Test func handsFreeVADPreRollOnsetSilenceNoiseSpikeAndMaxCap() {
        var vad = HandsFreeVAD()
        let quiet = makePCMChunk(amplitude: 0, durationMs: 40)
        let loud = makePCMChunk(amplitude: 4000, durationMs: 40)

        // 1. Idle silence stays idle and buffers up to 320 ms
        for _ in 0..<10 {
            #expect(vad.process(quiet) == .none)
            #expect(vad.state == .idle)
        }

        // 2. Brief noise spike (80 ms < 100 ms) is ignored
        #expect(vad.process(loud) == .none)
        #expect(vad.process(loud) == .none)
        #expect(vad.process(quiet) == .none)
        #expect(vad.state == .idle)

        // 3. Fill distinguishable 320 ms pre-roll (8 x 40 ms chunks)
        let preRollChunks = (1...8).map { makePCMChunk(amplitude: Int16($0), durationMs: 40) }
        for c in preRollChunks {
            #expect(vad.process(c) == .none)
        }

        // 4. Sustained speech >= 100 ms (3 x 40 ms = 120 ms) flushes pre-roll + onset chunks
        let onsetChunks = (1...3).map { makePCMChunk(amplitude: Int16(4000 + $0), durationMs: 40) }
        #expect(vad.process(onsetChunks[0]) == .none)
        #expect(vad.process(onsetChunks[1]) == .none)
        let startAction = vad.process(onsetChunks[2])
        #expect(startAction == .startUtterance(preRollChunks + onsetChunks))
        #expect(vad.state == .speaking)

        // 5. Continue speech to >= 200 ms total speech (3 more chunks = 240 ms)
        for _ in 0..<3 {
            #expect(vad.process(loud) == .continueUtterance(loud))
        }

        // 6. Silence < 750 ms (18 x 40 ms = 720 ms) keeps utterance open
        for _ in 0..<18 {
            #expect(vad.process(quiet) == .continueUtterance(quiet))
            #expect(vad.state == .speaking)
        }

        // 7. 19th silent chunk (760 ms >= 750 ms) ends utterance and returns to idle
        #expect(vad.process(quiet) == .endUtterance(quiet))
        #expect(vad.state == .idle)

        // 8. Max utterance safety cap (30 s) forces end even under continuous speech
        var capVad = HandsFreeVAD()
        var ended = false
        for _ in 0..<760 {
            if case .endUtterance = capVad.process(loud) {
                ended = true
                break
            }
        }
        #expect(ended)
        #expect(capVad.state == .idle)
    }

    @MainActor @Test func handsFreeBridgeAutoTurnsAndHandsfreeStopCancelsCleanly() throws {
        let writer = NDJSONWriter { _ in }
        let bridge = PolarisBridge(
            brainURL: URL(string: "ws://127.0.0.1:8765/v1/session")!,
            writer: writer
        )
        // Default bridge wires AppleOnDeviceSpeech
        #expect(bridge.defaultOnDeviceSpeech != nil)

        bridge.autoStartSession = false
        bridge.defaultOnDeviceSpeech = StubOnDeviceRecognizer(text: "open notes")
        let fakeMic = FakeMic()
        bridge.makeMic = { fakeMic }
        var clockNow: TimeInterval = 100.0
        bridge.now = { clockNow }

        bridge.handleLine(#"{"type":"configure","mode":"dry-run","capture":"screen","mic":true}"#)
        let s = try #require(bridge.session)
        #expect(s.config.onDeviceSpeech != nil)

        var sentEvents: [Envelope] = []
        s.connection.sentTap = { sentEvents.append($0) }

        let quiet = makePCMChunk(amplitude: 0, durationMs: 40)
        let loud = makePCMChunk(amplitude: 4000, durationMs: 40)

        bridge.handleLine(#"{"type":"handsfree_start"}"#)
        #expect(fakeMic.starts == 1)

        // Brief spike (< 100 ms) does not trigger beginTalk or endAudio
        for _ in 0..<8 { fakeMic.onChunk?(quiet) }
        fakeMic.onChunk?(loud)
        fakeMic.onChunk?(loud)
        fakeMic.onChunk?(quiet)
        #expect(s.talkPCM.isEmpty)
        #expect(sentEvents.filter { $0.type == EventType.inputAudioEnd }.isEmpty)

        // Pre-roll (8 quiet) + 6 loud (240 ms speech) triggers beginTalk + pre-roll flush
        for _ in 0..<8 { fakeMic.onChunk?(quiet) }
        for _ in 0..<6 { fakeMic.onChunk?(loud) }
        #expect(s.talkPCM.count == 14 * quiet.count)
        #expect(sentEvents.filter { $0.type == EventType.inputAudioEnd }.isEmpty)

        // 750 ms+ silence (19 x 40 ms = 760 ms) fires endAudio
        for _ in 0..<19 { fakeMic.onChunk?(quiet) }
        #expect(sentEvents.filter { $0.type == EventType.inputAudioEnd }.count == 1)

        // While gated transcribing, new speech does not start another utterance
        let pcmCountAfterEnd = s.talkPCM.count
        for _ in 0..<6 { fakeMic.onChunk?(loud) }
        #expect(s.talkPCM.count == pcmCountAfterEnd)

        // Receiving a transcript clears the transcribing gate so next utterance works immediately
        s.events.liveTranscript(LiveTranscript(role: "user", text: "open notes", final: true))
        for _ in 0..<6 { fakeMic.onChunk?(loud) }
        for _ in 0..<19 { fakeMic.onChunk?(quiet) }
        #expect(sentEvents.filter { $0.type == EventType.inputAudioEnd }.count == 2)

        // 8 s safety timeout also clears the transcribing gate even without server events
        clockNow += 8.1
        for _ in 0..<3 { fakeMic.onChunk?(loud) }
        #expect(s.talkPCM.count == 3 * loud.count)

        // handsfree_stop mid-utterance stops mic cleanly without submitting endAudio
        bridge.handleLine(#"{"type":"handsfree_stop"}"#)
        #expect(fakeMic.stops == 1)
        #expect(sentEvents.filter { $0.type == EventType.inputAudioEnd }.count == 2)

        // Further chunks after handsfree_stop are ignored
        fakeMic.onChunk?(loud)
        #expect(s.talkPCM.count == 3 * loud.count)
    }

    @MainActor @Test func finishOnDeviceEmitsLiveTranscriptWithoutOverlay() async throws {
        final class LineBox: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [String] = []
            func append(_ s: String) { lock.withLock { storage.append(s) } }
            var snapshot: [String] { lock.withLock { storage } }
        }
        let lines = LineBox()
        let writer = NDJSONWriter { line in lines.append(line) }
        let bridge = PolarisBridge(
            brainURL: URL(string: "ws://127.0.0.1:8765/v1/session")!,
            writer: writer
        )
        bridge.autoStartSession = false
        bridge.defaultOnDeviceSpeech = StubOnDeviceRecognizer(text: "open calendar")

        bridge.handleLine(#"{"type":"configure","mode":"dry-run","capture":"screen"}"#)
        let s = try #require(bridge.session)
        #expect(s.overlay == nil)

        var sent: [Envelope] = []
        s.connection.sentTap = { sent.append($0) }

        var transcripts: [LiveTranscript] = []
        let prev = s.events.liveTranscript
        s.events.liveTranscript = { t in
            transcripts.append(t)
            prev(t)
        }

        s.beginTalk()
        s.sendAudio(makePCMChunk(amplitude: 3000, durationMs: 40), seq: 1)
        s.endAudio()
        s.handle(Envelope(
            type: EventType.error,
            ts: 0,
            data: ["code": .string("audio"), "message": .string("No speech key"), "speech_fallback": .bool(true)]
        ))

        for _ in 0..<200 {
            if sent.contains(where: { $0.type == EventType.inputTextAppend }) { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        #expect(transcripts == [LiveTranscript(role: "user", text: "open calendar", final: true)])
        let emitted = lines.snapshot
        let transcriptLines = try emitted.compactMap { line -> [String: JSONValue]? in
            let obj = try decodeJSON(line)
            return obj["type"]?.string == "transcript" ? obj : nil
        }
        #expect(transcriptLines.count == 1)
        #expect(transcriptLines[0]["role"]?.string == "user")
        #expect(transcriptLines[0]["text"]?.string == "open calendar")
        #expect(transcriptLines[0]["final"]?.bool == true)
    }
}
