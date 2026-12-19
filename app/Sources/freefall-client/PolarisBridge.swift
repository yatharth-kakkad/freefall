import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import FreefallClient
import FreefallCore

/// Crash-safe macOS cursor visibility guard. Always restores the cursor on exit or signal.
enum CursorGuard {
    private typealias CGSDefaultConnectionFn = @convention(c) () -> Int32
    private typealias CGSSetConnectionPropertyFn = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    private typealias CGCursorIsVisibleFn = @convention(c) () -> Int32

    private static let lock = NSLock()
    private static let timerQueue = DispatchQueue(label: "freefall.polaris.cursor")
    nonisolated(unsafe) private static var hiddenFlag = false
    nonisolated(unsafe) private static var timer: DispatchSourceTimer?
    private static var handlersInstalled = false
    nonisolated(unsafe) static weak var activeSession: ClientSession?

    private static let cgsFunctions: (defaultConn: CGSDefaultConnectionFn, setProp: CGSSetConnectionPropertyFn)? = {
        guard let handle = dlopen(nil, RTLD_LAZY),
              let p1 = dlsym(handle, "_CGSDefaultConnection"),
              let p2 = dlsym(handle, "CGSSetConnectionProperty") else {
            return nil
        }
        return (
            unsafeBitCast(p1, to: CGSDefaultConnectionFn.self),
            unsafeBitCast(p2, to: CGSSetConnectionPropertyFn.self)
        )
    }()

    private static let cursorIsVisibleFn: CGCursorIsVisibleFn? = {
        guard let handle = dlopen(nil, RTLD_LAZY),
              let p = dlsym(handle, "CGCursorIsVisible") else {
            return nil
        }
        return unsafeBitCast(p, to: CGCursorIsVisibleFn.self)
    }()

    static var isHidden: Bool { lock.withLock { hiddenFlag } }

    private static func isCursorVisible() -> Bool? {
        cursorIsVisibleFn.map { $0() != 0 }
    }

    private static func enableBackgroundCursorControl() {
        guard let fns = cgsFunctions else { return }
        let cid = fns.defaultConn()
        _ = fns.setProp(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue!)
    }

    private static func hideIfVisible() {
        if isCursorVisible() == true {
            CGDisplayHideCursor(CGMainDisplayID())
        }
    }

    private static func showCursorBounded() {
        guard cursorIsVisibleFn != nil else {
            CGDisplayShowCursor(CGMainDisplayID())
            return
        }
        for _ in 0..<16 {
            if isCursorVisible() == true { break }
            CGDisplayShowCursor(CGMainDisplayID())
        }
    }

    private static func startTimerLocked() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: timerQueue)
        t.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200), leeway: .milliseconds(50))
        t.setEventHandler {
            lock.withLock {
                guard hiddenFlag else { return }
                hideIfVisible()
            }
        }
        timer = t
        t.resume()
    }

    private static func stopTimerLocked() {
        timer?.cancel()
        timer = nil
    }

    static func setHidden(_ hide: Bool) {
        if hide {
            let shouldStart = lock.withLock { () -> Bool in
                guard !hiddenFlag else { return false }
                hiddenFlag = true
                return true
            }
            guard shouldStart else { return }
            installHandlers()
            enableBackgroundCursorControl()
            lock.withLock {
                guard hiddenFlag else { return }
                hideIfVisible()
                startTimerLocked()
            }
        } else {
            let shouldRestore = lock.withLock { () -> Bool in
                stopTimerLocked()
                guard hiddenFlag else { return false }
                hiddenFlag = false
                return true
            }
            guard shouldRestore else { return }
            showCursorBounded()
        }
    }

    static func restore() { setHidden(false) }

    static func installHandlers() {
        let install = lock.withLock { () -> Bool in
            guard !handlersInstalled else { return false }
            handlersInstalled = true
            return true
        }
        if install {
            atexit {
                CursorGuard.timer?.cancel()
                CursorGuard.timer = nil
                if CursorGuard.hiddenFlag {
                    CursorGuard.hiddenFlag = false
                    CursorGuard.showCursorBounded()
                }
                CursorGuard.activeSession?.executor.releaseAll()
            }
        }
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig) { s in
                CursorGuard.timer?.cancel()
                CursorGuard.timer = nil
                if CursorGuard.hiddenFlag {
                    CursorGuard.hiddenFlag = false
                    CursorGuard.showCursorBounded()
                }
                CursorGuard.activeSession?.executor.releaseAll()
                signal(s, SIG_DFL)
                raise(s)
            }
        }
    }
}

/// Decoded NDJSON commands accepted on stdin by `freefall-client polaris`.
struct PolarisConfigure: Equatable, Sendable {
    var mode: InputMode?
    var capture: CaptureMode?
    var targetApp: String?
    var targetAppSpecified: Bool = false
    var confirmations: Bool?
    var driveConsent: Bool?
    var hideSystemCursor: Bool?
    var mic: Bool?
    var captureEnabled: Bool?
    var fps: Double?
    var speakLive: Bool?
    var brain: String?
}

enum PolarisCommand: Equatable, Sendable {
    case configure(PolarisConfigure)
    case sendText(String)
    case setMemory(String)
    case confirmReply(id: String, approved: Bool)
    case talkStart
    case talkEnd
    case handsfreeStart
    case handsfreeStop
    case setCursorHidden(Bool)
    case liveStart(provider: String?, speak: Bool?)
    case liveStop
    case stop
    case resume
    case observe(reqId: String?)
    case act(reqId: String?, lines: [String])
    case doctor(reqId: String?)
    case quit

    enum DecodeError: Error, LocalizedError, Equatable {
        case invalidJSON
        case missingType
        case unknownType(String)
        case invalidField(String)

        var errorDescription: String? {
            switch self {
            case .invalidJSON: return "invalid JSON line"
            case .missingType: return "missing command type"
            case .unknownType(let t): return "unknown command type '\(t)'"
            case .invalidField(let m): return m
            }
        }
    }

    static func decode(_ line: String) throws -> PolarisCommand {
        guard let data = line.data(using: .utf8),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object(let obj) = root else {
            throw DecodeError.invalidJSON
        }
        guard let type = obj["type"]?.string, !type.isEmpty else {
            throw DecodeError.missingType
        }
        let reqId = obj["reqId"]?.string
        switch type {
        case "configure":
            var cfg = PolarisConfigure()
            if let m = obj["mode"]?.string {
                guard let parsed = InputMode(rawValue: m) else {
                    throw DecodeError.invalidField("invalid mode '\(m)'")
                }
                cfg.mode = parsed
            }
            if let c = obj["capture"]?.string {
                guard let parsed = CaptureMode(rawValue: c) else {
                    throw DecodeError.invalidField("invalid capture '\(c)'")
                }
                cfg.capture = parsed
            }
            if let targetVal = obj["targetApp"] {
                cfg.targetAppSpecified = true
                if case .null = targetVal {
                    cfg.targetApp = nil
                } else if let s = targetVal.string {
                    cfg.targetApp = s.isEmpty ? nil : s
                } else {
                    throw DecodeError.invalidField("targetApp must be string or null")
                }
            }
            if let b = obj["confirmations"]?.bool { cfg.confirmations = b }
            if let b = obj["driveConsent"]?.bool { cfg.driveConsent = b }
            if let b = obj["hideSystemCursor"]?.bool { cfg.hideSystemCursor = b }
            if let b = obj["mic"]?.bool { cfg.mic = b }
            if let b = obj["captureEnabled"]?.bool { cfg.captureEnabled = b }
            if let f = obj["fps"]?.double, f > 0 { cfg.fps = f }
            if let b = obj["speakLive"]?.bool { cfg.speakLive = b }
            if let b = obj["brain"]?.string, !b.isEmpty { cfg.brain = b }
            return .configure(cfg)
        case "send_text":
            guard let text = obj["text"]?.string else { throw DecodeError.invalidField("send_text requires string 'text'") }
            return .sendText(text)
        case "set_memory":
            guard let text = obj["text"]?.string else { throw DecodeError.invalidField("set_memory requires string 'text'") }
            return .setMemory(text)
        case "confirm_reply":
            guard let id = obj["id"]?.string, let approved = obj["approved"]?.bool else {
                throw DecodeError.invalidField("confirm_reply requires 'id' and 'approved'")
            }
            return .confirmReply(id: id, approved: approved)
        case "talk_start": return .talkStart
        case "talk_end": return .talkEnd
        case "handsfree_start": return .handsfreeStart
        case "handsfree_stop": return .handsfreeStop
        case "set_cursor_hidden":
            guard let hidden = obj["hidden"]?.bool else {
                throw DecodeError.invalidField("set_cursor_hidden requires bool 'hidden'")
            }
            return .setCursorHidden(hidden)
        case "live_start": return .liveStart(provider: obj["provider"]?.string, speak: obj["speak"]?.bool)
        case "live_stop": return .liveStop
        case "stop": return .stop
        case "resume": return .resume
        case "observe": return .observe(reqId: reqId)
        case "act":
            guard let arr = obj["lines"]?.array else { throw DecodeError.invalidField("act requires array 'lines'") }
            var lines: [String] = []
            for item in arr {
                guard let s = item.string else { throw DecodeError.invalidField("act 'lines' must contain strings") }
                lines.append(s)
            }
            return .act(reqId: reqId, lines: lines)
        case "doctor": return .doctor(reqId: reqId)
        case "quit": return .quit
        default:
            throw DecodeError.unknownType(type)
        }
    }
}

/// Serialized single-line NDJSON writer.
final class NDJSONWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "freefall.polaris.stdout")
    private let sink: @Sendable (String) -> Void

    init(sink: @escaping @Sendable (String) -> Void = { line in
        if let data = (line + "\n").data(using: .utf8) {
            FileHandle.standardOutput.write(data)
            fflush(stdout)
        }
    }) {
        self.sink = sink
    }

    func emit(_ type: String, fields: [String: JSONValue] = [:]) {
        var payload = fields
        payload["type"] = .string(type)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(JSONValue.object(payload)),
              let line = String(data: data, encoding: .utf8) else { return }
        queue.sync { sink(line) }
    }
}

/// Pure, deterministic voice-activity detector for hands-free auto-turn capture
/// over 24 kHz mono Int16 little-endian PCM chunks.
struct HandsFreeVAD: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case idle
        case speaking
    }

    enum Action: Equatable, Sendable {
        case none
        /// Speech onset detected: caller calls `beginTalk()` and streams each chunk in order.
        case startUtterance([Data])
        /// Ongoing speech: caller streams this chunk.
        case continueUtterance(Data)
        /// Speech ended (silence timeout or max utterance cap): caller streams optional chunk and calls `endAudio()`.
        case endUtterance(Data?)
    }

    let sampleRate: Int
    let preRollMs: Double
    let onsetHoldMs: Double
    let minSpeechMs: Double
    let silenceEndMs: Double
    let maxUtteranceMs: Double
    let minNoiseFloor: Double
    let maxNoiseFloor: Double
    let initialNoiseFloor: Double
    let noiseFloorAlpha: Double
    let onsetMinRMS: Double
    let onsetMultiplier: Double
    let continueMinRMS: Double
    let continueMultiplier: Double

    private(set) var state: State = .idle
    private(set) var noiseFloor: Double
    private var preRoll: [Data] = []
    private var preRollDurationMs: Double = 0
    private var onsetBuffer: [Data] = []
    private var onsetMs: Double = 0
    private var speechMs: Double = 0
    private var silenceMs: Double = 0
    private var utteranceMs: Double = 0

    init(
        sampleRate: Int = 24_000,
        preRollMs: Double = 320,
        onsetHoldMs: Double = 80,
        minSpeechMs: Double = 160,
        silenceEndMs: Double = 450,
        maxUtteranceMs: Double = 30_000,
        minNoiseFloor: Double = 0.002,
        maxNoiseFloor: Double = 0.04,
        initialNoiseFloor: Double = 0.005,
        noiseFloorAlpha: Double = 0.05,
        onsetMinRMS: Double = 0.015,
        onsetMultiplier: Double = 2.8,
        continueMinRMS: Double = 0.010,
        continueMultiplier: Double = 2.0
    ) {
        self.sampleRate = sampleRate
        self.preRollMs = preRollMs
        self.onsetHoldMs = onsetHoldMs
        self.minSpeechMs = minSpeechMs
        self.silenceEndMs = silenceEndMs
        self.maxUtteranceMs = maxUtteranceMs
        self.minNoiseFloor = minNoiseFloor
        self.maxNoiseFloor = maxNoiseFloor
        self.initialNoiseFloor = min(maxNoiseFloor, max(minNoiseFloor, initialNoiseFloor))
        self.noiseFloorAlpha = noiseFloorAlpha
        self.onsetMinRMS = onsetMinRMS
        self.onsetMultiplier = onsetMultiplier
        self.continueMinRMS = continueMinRMS
        self.continueMultiplier = continueMultiplier
        self.noiseFloor = self.initialNoiseFloor
    }

    var onsetThreshold: Double { max(onsetMinRMS, noiseFloor * onsetMultiplier) }
    var continueThreshold: Double { max(continueMinRMS, noiseFloor * continueMultiplier) }

    mutating func reset() {
        state = .idle
        noiseFloor = initialNoiseFloor
        preRoll.removeAll()
        preRollDurationMs = 0
        onsetBuffer.removeAll()
        onsetMs = 0
        speechMs = 0
        silenceMs = 0
        utteranceMs = 0
    }

    static func chunkRMS(_ chunk: Data) -> Double {
        let count = chunk.count / 2
        guard count > 0 else { return 0 }
        var sum = 0.0
        chunk.withUnsafeBytes { raw in
            for i in 0..<count {
                let lo = UInt16(raw[i * 2])
                let hi = UInt16(raw[i * 2 + 1])
                let sample = Int16(bitPattern: lo | (hi << 8))
                let f = Double(sample) / 32768.0
                sum += f * f
            }
        }
        return (sum / Double(count)).squareRoot()
    }

    func durationMs(of chunk: Data) -> Double {
        let samples = chunk.count / 2
        guard samples > 0, sampleRate > 0 else { return 0 }
        return Double(samples) / Double(sampleRate) * 1000.0
    }

    private mutating func pushPreRoll(_ chunk: Data) {
        let dur = durationMs(of: chunk)
        preRoll.append(chunk)
        preRollDurationMs += dur
        while preRollDurationMs > preRollMs + 0.001, preRoll.count > 1 {
            let removed = preRoll.removeFirst()
            preRollDurationMs -= durationMs(of: removed)
        }
    }

    private mutating func updateNoiseFloor(_ rms: Double) {
        let next = noiseFloor * (1.0 - noiseFloorAlpha) + rms * noiseFloorAlpha
        noiseFloor = min(maxNoiseFloor, max(minNoiseFloor, next))
    }

    mutating func process(_ chunk: Data) -> Action {
        let dur = durationMs(of: chunk)
        guard dur > 0 else { return .none }
        let rms = Self.chunkRMS(chunk)

        switch state {
        case .idle:
            if rms > onsetThreshold {
                onsetBuffer.append(chunk)
                onsetMs += dur
                if onsetMs >= onsetHoldMs {
                    let chunks = preRoll + onsetBuffer
                    preRoll.removeAll()
                    preRollDurationMs = 0
                    onsetBuffer.removeAll()
                    state = .speaking
                    speechMs = onsetMs
                    utteranceMs = onsetMs
                    silenceMs = 0
                    onsetMs = 0
                    return .startUtterance(chunks)
                }
                return .none
            } else {
                if !onsetBuffer.isEmpty {
                    for c in onsetBuffer { pushPreRoll(c) }
                    onsetBuffer.removeAll()
                    onsetMs = 0
                }
                pushPreRoll(chunk)
                updateNoiseFloor(rms)
                return .none
            }

        case .speaking:
            utteranceMs += dur
            if rms > continueThreshold {
                speechMs += dur
                silenceMs = 0
            } else {
                silenceMs += dur
            }
            let hitMax = utteranceMs >= maxUtteranceMs
            let hitSilence = silenceMs >= silenceEndMs && speechMs >= minSpeechMs
            let hitShortSilenceTimeout = silenceMs >= silenceEndMs * 2
            if hitMax || hitSilence || hitShortSilenceTimeout {
                state = .idle
                speechMs = 0
                silenceMs = 0
                utteranceMs = 0
                return .endUtterance(chunk)
            }
            return .continueUtterance(chunk)
        }
    }
}

/// Headless NDJSON bridge wrapping `ClientSession(config: ..., overlay: nil)`.
final class PolarisBridge {
    private static let vadTranscribeTimeoutS: TimeInterval = 8.0

    let writer: NDJSONWriter
    private(set) var brainURL: URL
    private let ownerToken: String?
    private(set) var config: SessionConfig
    private(set) var session: ClientSession?
    private var mic: MicrophoneStreaming?
    private var micEnabled = true
    private var liveActive = false
    private var talkActive = false
    private var handsfreeActive = false
    private var vad = HandsFreeVAD()
    private var vadTranscribing = false
    private var vadTranscribeDeadline: TimeInterval = 0
    private let vadLock = NSLock()
    private var audioSeq: UInt32 = 0
    private let audioSeqLock = NSLock()
    private var pendingCommands: [PolarisCommand] = []
    private var lastFrame: CapturedFrame?
    private var observedEntries: [ElementEntry<AXNode>] = []
    private let axQueue = DispatchQueue(label: "freefall.polaris.ax")
    private let actQueue = DispatchQueue(label: "freefall.polaris.act")
    private var oneShotCapturer: ScreenCapturer?

    var makeMic: () -> MicrophoneStreaming = { MicStreamer() }
    var defaultOnDeviceSpeech: OnDeviceRecognizer? = AppleOnDeviceSpeech()
    var cursorControl: (Bool) -> Void = { CursorGuard.setHidden($0) }
    var doctorCheck: () -> [String: JSONValue] = { PolarisBridge.defaultDoctor() }
    var sessionFactory: (SessionConfig) -> ClientSession = { ClientSession(config: $0, overlay: nil) }
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var onExit: () -> Void = { exit(0) }
    var autoStartSession = true

    init(brainURL: URL, ownerToken: String? = nil, writer: NDJSONWriter = NDJSONWriter()) {
        self.brainURL = brainURL
        self.ownerToken = ownerToken?.isEmpty == true ? nil : ownerToken
        self.writer = writer
        var cfg = SessionConfig()
        cfg.brainURL = brainURL
        cfg.ownerToken = self.ownerToken
        cfg.flyToTargets = true
        cfg.sendsMicrophone = true
        self.config = cfg
    }

    static func normalizeBrainURL(_ raw: String) -> URL? {
        let s = raw.contains("/v1/") ? raw : raw.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/session"
        return URL(string: s)
    }

    static func defaultDoctor() -> [String: JSONValue] {
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let micLabel: String
        switch micStatus {
        case .authorized: micLabel = "authorized"
        case .denied: micLabel = "denied"
        case .restricted: micLabel = "restricted"
        case .notDetermined: micLabel = "not_determined"
        @unknown default: micLabel = "unknown"
        }
        return [
            "screenRecording": .bool(CGPreflightScreenCaptureAccess()),
            "accessibility": .bool(AXIsProcessTrusted()),
            "inputMonitoring": .bool(CGPreflightListenEventAccess()),
            "microphone": .bool(micStatus == .authorized),
            "microphoneStatus": .string(micLabel),
            "postEvent": .bool(CGPreflightPostEventAccess()),
        ]
    }

    func handleLine(_ rawLine: String) {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let cmd = try PolarisCommand.decode(trimmed)
            dispatch(cmd)
        } catch {
            writer.emit("error", fields: [
                "code": .string("bad_command"),
                "message": .string(error.localizedDescription),
            ])
        }
    }

    func dispatch(_ cmd: PolarisCommand) {
        switch cmd {
        case .configure(let p):
            applyConfigure(p)
        case .setCursorHidden(let hidden):
            cursorControl(hidden)
        case .doctor(let reqId):
            var fields = doctorCheck()
            if let reqId { fields["reqId"] = .string(reqId) }
            writer.emit("doctor_result", fields: fields)
        case .observe(let reqId):
            runObserve(reqId: reqId)
        case .act(let reqId, let lines):
            runAct(reqId: reqId, lines: lines)
        case .quit:
            shutdown()
        case .sendText, .setMemory, .confirmReply, .talkStart, .talkEnd, .handsfreeStart, .handsfreeStop, .liveStart, .liveStop, .stop, .resume:
            guard let s = session else {
                writer.emit("error", fields: [
                    "code": .string("not_configured"),
                    "message": .string("send configure before session commands"),
                ])
                return
            }
            if autoStartSession && s.sessionID == nil {
                pendingCommands.append(cmd)
                return
            }
            dispatchSession(cmd, on: s)
        }
    }

    private func dispatchSession(_ cmd: PolarisCommand, on s: ClientSession) {
        switch cmd {
        case .sendText(let text):
            s.sendText(text)
        case .setMemory(let text):
            s.setMemory(text)
        case .confirmReply(let id, let approved):
            s.replyConfirm(id: id, approved: approved)
        case .talkStart:
            vadLock.withLock {
                handsfreeActive = false
                talkActive = true
                vad.reset()
                vadTranscribing = false
                vadTranscribeDeadline = 0
            }
            s.beginTalk()
            startMic(on: s)
        case .talkEnd:
            let shouldStopMic = vadLock.withLock { !liveActive && !handsfreeActive }
            if shouldStopMic { stopMic() }
            vadLock.withLock { talkActive = false }
            s.endAudio()
        case .handsfreeStart:
            vadLock.withLock {
                handsfreeActive = true
                talkActive = false
                vad.reset()
                vadTranscribing = false
                vadTranscribeDeadline = 0
            }
            startMic(on: s)
        case .handsfreeStop:
            let shouldStopMic = vadLock.withLock { () -> Bool in
                handsfreeActive = false
                vad.reset()
                vadTranscribing = false
                vadTranscribeDeadline = 0
                return !liveActive && !talkActive
            }
            if shouldStopMic { stopMic() }
        case .liveStart(let provider, let speak):
            if let speak { s.speakLive = speak }
            vadLock.withLock {
                liveActive = true
                handsfreeActive = false
                talkActive = false
                vad.reset()
                vadTranscribing = false
                vadTranscribeDeadline = 0
            }
            s.startLive(provider: provider)
            startMic(on: s)
        case .liveStop:
            let shouldStopMic = vadLock.withLock { () -> Bool in
                liveActive = false
                return !handsfreeActive && !talkActive
            }
            if shouldStopMic { stopMic() }
            s.stopLive()
        case .stop:
            vadLock.withLock {
                liveActive = false
                handsfreeActive = false
                talkActive = false
                vad.reset()
                vadTranscribing = false
                vadTranscribeDeadline = 0
            }
            stopMic()
            s.userStop()
        case .resume:
            s.resumeInput()
        default:
            break
        }
    }

    private func applyConfigure(_ p: PolarisConfigure) {
        if let hide = p.hideSystemCursor { cursorControl(hide) }
        if let micOn = p.mic {
            micEnabled = micOn
            if !micOn {
                vadLock.withLock {
                    handsfreeActive = false
                    talkActive = false
                    vad.reset()
                    vadTranscribing = false
                    vadTranscribeDeadline = 0
                }
                stopMic()
            }
        }
        let nextMode = p.mode ?? config.mode
        let nextConsent = p.driveConsent ?? config.driveConsent
        if nextMode == .drive && !nextConsent {
            writer.emit("error", fields: [
                "code": .string("drive_consent_required"),
                "message": .string("drive mode requires driveConsent: true"),
            ])
            return
        }
        let nextTarget = p.targetAppSpecified ? p.targetApp : config.targetApp
        let nextCapture = p.capture ?? config.captureMode
        if nextCapture == .app && nextTarget == nil {
            writer.emit("error", fields: [
                "code": .string("target_app_required"),
                "message": .string("capture 'app' requires targetApp"),
            ])
            return
        }
        if let b = p.brain {
            guard let u = Self.normalizeBrainURL(b) else {
                writer.emit("error", fields: ["code": .string("bad_brain_url"), "message": .string("invalid brain URL")])
                return
            }
            brainURL = u
        }

        var next = config
        next.brainURL = brainURL
        next.ownerToken = ownerToken
        next.mode = nextMode
        next.driveConsent = nextConsent
        next.targetApp = nextTarget
        next.captureMode = nextCapture
        next.confirmations = p.confirmations ?? config.confirmations
        next.sendsMicrophone = micEnabled
        next.flyToTargets = true
        next.onDeviceSpeech = defaultOnDeviceSpeech
        if let cap = p.captureEnabled { next.captureEnabled = cap }
        if let fps = p.fps { next.capture.maxFPS = fps }
        if let speak = p.speakLive { next.speakLive = speak }

        let needsRecreate = session == nil
            || next.brainURL != config.brainURL
            || next.mode != config.mode
            || next.driveConsent != config.driveConsent
            || next.targetApp != config.targetApp
            || next.captureMode != config.captureMode
            || next.confirmations != config.confirmations
            || next.captureEnabled != config.captureEnabled
            || next.capture.maxFPS != config.capture.maxFPS
        config = next

        if !needsRecreate, let s = session {
            if let speak = p.speakLive { s.speakLive = speak }
            return
        }
        vadLock.withLock {
            liveActive = false
            handsfreeActive = false
            talkActive = false
            vad.reset()
            vadTranscribing = false
            vadTranscribeDeadline = 0
        }
        stopMic()
        mic = nil
        pendingCommands.removeAll()
        session?.close()
        let s = sessionFactory(config)
        wireEvents(s)
        session = s
        CursorGuard.activeSession = s
        if autoStartSession {
            s.start()
            if CursorGuard.isHidden { CursorGuard.installHandlers() }
        }
    }

    func wireEvents(_ s: ClientSession) {
        s.events.connected = { [weak self, weak s] c in
            guard let self, let s, self.session === s else { return }
            var fields: [String: JSONValue] = [
                "session": .string(c.session),
                "version": .string(Freefall.version),
            ]
            if let b = c.brain { fields["brain"] = .string(b) }
            if let p = c.provider { fields["provider"] = .string(p) }
            if let d = c.decider { fields["decider"] = .string(d) }
            self.writer.emit("ready", fields: fields)
            let queued = self.pendingCommands
            self.pendingCommands.removeAll()
            for cmd in queued { self.dispatchSession(cmd, on: s) }
        }
        s.events.disconnected = { [weak self, weak s] why in
            guard let self, self.session === s else { return }
            self.writer.emit("error", fields: ["code": .string("disconnected"), "message": .string(why)])
        }
        s.events.label = { [weak self] l in
            self?.clearVadTranscribing()
            var f: [String: JSONValue] = ["label": .string(l.label)]
            if let d = l.detail { f["detail"] = .string(d) }
            self?.writer.emit("label", fields: f)
        }
        s.events.pointer = { [weak self] kind, x, y, actionKind in
            var f: [String: JSONValue] = ["kind": .string(kind), "x": .number(x), "y": .number(y)]
            if let actionKind { f["actionKind"] = .string(actionKind) }
            self?.writer.emit("pointer", fields: f)
        }
        s.events.commandDone = { [weak self] cmd, out in
            var f: [String: JSONValue] = [
                "cmdId": .string(cmd.cmd_id),
                "line": .string(cmd.line),
                "ok": .bool(out.ok),
                "via": .string(out.via),
                "observed": out.observedJSON,
            ]
            if let e = out.error { f["error"] = .string(e) }
            self?.writer.emit("action_done", fields: f)
        }
        s.events.confirm = { [weak self] id, summary, countdownS in
            self?.writer.emit("confirm_request", fields: [
                "id": .string(id),
                "summary": .string(summary),
                "countdownS": .number(countdownS),
            ])
        }
        s.events.safety = { [weak self] ev, finished in
            var f: [String: JSONValue] = ["cmdId": .string(ev.cmd_id), "finished": .bool(finished)]
            if let r = ev.risk { f["risk"] = .number(r) }
            if let o = ev.outcome { f["outcome"] = .string(o) }
            if let reason = ev.reason { f["reason"] = .string(reason) }
            if let w = ev.withdrawn { f["withdrawn"] = .bool(w) }
            self?.writer.emit("safety", fields: f)
        }
        s.events.say = { [weak self] text in
            self?.writer.emit("say", fields: ["text": .string(text)])
        }
        s.events.liveState = { [weak self] ls in
            var f: [String: JSONValue] = ["on": .bool(ls.on)]
            if let p = ls.provider { f["provider"] = .string(p) }
            if let fps = ls.fps { f["fps"] = .number(fps) }
            if let err = ls.error { f["error"] = .string(err) }
            self?.writer.emit("live_state", fields: f)
        }
        s.events.liveTranscript = { [weak self] t in
            self?.clearVadTranscribing()
            var f: [String: JSONValue] = ["role": .string(t.role), "text": .string(t.text)]
            if let fin = t.final { f["final"] = .bool(fin) }
            self?.writer.emit("transcript", fields: f)
        }
        s.events.guide = { [weak self] m in
            var f: [String: JSONValue] = ["kind": .string(m.kind)]
            if let p = m.point {
                f["x"] = .number(Double(p.x))
                f["y"] = .number(Double(p.y))
            }
            if let r = m.rect {
                f["rect"] = .array([.number(Double(r.minX)), .number(Double(r.minY)), .number(Double(r.width)), .number(Double(r.height))])
            }
            if let l = m.label { f["label"] = .string(l) }
            self?.writer.emit("guide_mark", fields: f)
        }
        s.events.task = { [weak self] t in
            self?.clearVadTranscribing()
            var f: [String: JSONValue] = [
                "taskId": .string(t.task_id),
                "state": .string(t.state),
                "title": .string(t.title),
            ]
            if let notes = t.notes { f["notes"] = .array(notes.map(JSONValue.string)) }
            if let origin = t.origin { f["origin"] = .string(origin) }
            self?.writer.emit("task", fields: f)
        }
        s.events.nack = { [weak self] reason in
            self?.writer.emit("nack", fields: ["reason": .string(reason)])
        }
        s.events.micLevel = { [weak self] level in
            self?.writer.emit("mic_level", fields: ["level": .number(level)])
        }
        s.events.usage = { [weak self] u in
            var f: [String: JSONValue] = ["provider": .string(u.provider), "model": .string(u.model)]
            if let v = u.input_tokens { f["input_tokens"] = .number(Double(v)) }
            if let v = u.output_tokens { f["output_tokens"] = .number(Double(v)) }
            if let v = u.cached_tokens { f["cached_tokens"] = .number(Double(v)) }
            if let v = u.cost_usd { f["cost_usd"] = .number(v) }
            self?.writer.emit("usage", fields: f)
        }
        s.events.error = { [weak self] e in
            self?.clearVadTranscribing()
            self?.writer.emit("error", fields: ["code": .string(e.code), "message": .string(e.message)])
        }
        s.events.frame = { [weak self] f in
            self?.lastFrame = f
        }
    }

    private func sendAudioChunk(_ chunk: Data, on s: ClientSession) {
        let seq = audioSeqLock.withLock { () -> UInt32 in
            audioSeq &+= 1
            return audioSeq
        }
        s.sendAudio(chunk, seq: seq)
    }

    private func clearVadTranscribing() {
        vadLock.withLock {
            vadTranscribing = false
            vadTranscribeDeadline = 0
        }
    }

    private func handleMicChunk(_ chunk: Data, on s: ClientSession) {
        enum ChunkRoute {
            case passthrough
            case handsfree(HandsFreeVAD.Action)
            case drop
        }
        let route: ChunkRoute = vadLock.withLock {
            if handsfreeActive {
                if vadTranscribing {
                    if now() >= vadTranscribeDeadline {
                        vadTranscribing = false
                        vadTranscribeDeadline = 0
                    } else {
                        return .drop
                    }
                }
                let action = vad.process(chunk)
                if case .endUtterance = action {
                    vadTranscribing = true
                    vadTranscribeDeadline = now() + Self.vadTranscribeTimeoutS
                }
                return .handsfree(action)
            }
            if liveActive || talkActive {
                return .passthrough
            }
            return .drop
        }

        switch route {
        case .passthrough:
            sendAudioChunk(chunk, on: s)
        case .handsfree(let action):
            switch action {
            case .none:
                break
            case .startUtterance(let chunks):
                s.beginTalk()
                for c in chunks { sendAudioChunk(c, on: s) }
            case .continueUtterance(let c):
                sendAudioChunk(c, on: s)
            case .endUtterance(let finalChunk):
                if let c = finalChunk { sendAudioChunk(c, on: s) }
                s.endAudio()
            }
        case .drop:
            break
        }
    }

    private func startMic(on s: ClientSession) {
        guard micEnabled else { return }
        if mic == nil {
            let m = makeMic()
            m.onChunk = { [weak self] chunk in
                guard let self, let active = self.session else { return }
                self.handleMicChunk(chunk, on: active)
            }
            m.onLevel = { [weak self] level in self?.session?.reportMicLevel(level) }
            mic = m
        }
        do {
            try mic?.start()
        } catch {
            writer.emit("error", fields: ["code": .string("mic_error"), "message": .string(error.localizedDescription)])
        }
    }

    private func stopMic() {
        mic?.stop()
    }

    private func runObserve(reqId: String?) {
        if let frame = lastFrame {
            finishObserve(frame: frame, reqId: reqId)
            return
        }
        var opts = config.capture
        opts.mode = config.captureMode
        opts.targetApp = config.targetApp
        if opts.mode == .screen, let d = Displays.containing(Displays.pointer) { opts.displayID = d.id }
        let clock = session?.clock ?? SessionClock()
        var capRef: ScreenCapturer?
        let cap = ScreenCapturer(options: opts, clock: clock) { [weak self] frame in
            DispatchQueue.main.async {
                guard let self, let active = self.oneShotCapturer, active === capRef else { return }
                self.oneShotCapturer = nil
                active.stop()
                self.lastFrame = frame
                self.finishObserve(frame: frame, reqId: reqId)
            }
        }
        capRef = cap
        cap.onError = { [weak self, weak cap] msg in
            DispatchQueue.main.async {
                guard let self, let cap, self.oneShotCapturer === cap else { return }
                self.oneShotCapturer = nil
                cap.stop()
                var f: [String: JSONValue] = ["code": .string("observe_failed"), "message": .string(msg)]
                if let reqId { f["reqId"] = .string(reqId) }
                self.writer.emit("error", fields: f)
            }
        }
        oneShotCapturer?.stop()
        oneShotCapturer = cap
        Task {
            do {
                try await cap.start()
            } catch {
                await MainActor.run {
                    self.observeFailed(cap, message: error.localizedDescription, reqId: reqId)
                }
            }
        }
    }

    private func observeFailed(_ cap: ScreenCapturer, message: String, reqId: String?) {
        guard oneShotCapturer === cap else { return }
        oneShotCapturer = nil
        cap.stop()
        var f: [String: JSONValue] = ["code": .string("observe_failed"), "message": .string(message)]
        if let reqId { f["reqId"] = .string(reqId) }
        writer.emit("error", fields: f)
    }

    private func finishObserve(frame: CapturedFrame, reqId: String?) {
        let target = config.targetApp
        let mapping = frame.mapping
        axQueue.async { [weak self] in
            let app = AXSearch.app(target: target, bound: nil)
            let (entries, _) = ElementReader.table(of: app, mapping: mapping)
            let elementsJSON = (try? JSONValue.from(entries.map(\.info))) ?? .array([])
            let displayJSON = (try? JSONValue.from(Displays.info(frame.display))) ?? .object([:])
            DispatchQueue.main.async {
                guard let self else { return }
                self.observedEntries = entries
                var fields: [String: JSONValue] = [
                    "jpegBase64": .string(frame.jpeg.base64EncodedString()),
                    "width": .number(Double(frame.width)),
                    "height": .number(Double(frame.height)),
                    "display": displayJSON,
                    "elements": elementsJSON,
                ]
                if let reqId { fields["reqId"] = .string(reqId) }
                self.writer.emit("observe_result", fields: fields)
            }
        }
    }

    private func runAct(reqId: String?, lines: [String]) {
        if config.mode == .drive && !config.driveConsent {
            var f: [String: JSONValue] = ["code": .string("drive_consent_required"), "message": .string("drive mode requires driveConsent: true")]
            if let reqId { f["reqId"] = .string(reqId) }
            writer.emit("error", fields: f)
            return
        }
        let exec = session?.executor ?? Executor(mode: config.mode, targetApp: config.targetApp)
        let mapping = lastFrame?.mapping ?? Displays.mapping(for: Displays.main)
        let entries = observedEntries
        actQueue.async { [weak self] in
            var results: [JSONValue] = []
            for line in lines {
                let parsed = CommandParser.parse(line, width: mapping.shotW, height: mapping.shotH)
                guard let p = parsed, let command = p.command else {
                    var reason = "unparsed"
                    if case .rejected(let r)? = parsed?.result { reason = r }
                    results.append(.object([
                        "line": .string(line),
                        "ok": .bool(false),
                        "via": .string("none"),
                        "error": .string("bad_command: \(reason)"),
                    ]))
                    continue
                }
                let out: ExecOutcome
                if let n = command.element {
                    if let entry = entries.first(where: { $0.info.n == n }) {
                        if let c = entry.snapshot.center {
                            self?.writer.emit("pointer", fields: [
                                "kind": .string("act"),
                                "x": .number(c.x),
                                "y": .number(c.y),
                                "actionKind": .string(command.verb),
                            ])
                        }
                        out = exec.executeElement(command, node: entry.ref, expected: entry.snapshot, mapping: mapping)
                    } else {
                        out = ExecOutcome(ok: false, error: "stale_target", via: "none")
                    }
                } else {
                    if let pt = command.point {
                        let g = mapping.toGlobal(Double(pt.x), Double(pt.y))
                        self?.writer.emit("pointer", fields: [
                            "kind": .string("act"),
                            "x": .number(g.x),
                            "y": .number(g.y),
                            "actionKind": .string(command.verb),
                        ])
                    }
                    out = exec.execute(command, mapping: mapping)
                }
                var row: [String: JSONValue] = [
                    "line": .string(line),
                    "ok": .bool(out.ok),
                    "via": .string(out.via),
                    "observed": out.observedJSON,
                ]
                if let e = out.error { row["error"] = .string(e) }
                results.append(.object(row))
            }
            var fields: [String: JSONValue] = ["results": .array(results)]
            if let reqId { fields["reqId"] = .string(reqId) }
            self?.writer.emit("act_result", fields: fields)
        }
    }

    func shutdown() {
        oneShotCapturer?.stop()
        oneShotCapturer = nil
        vadLock.withLock {
            liveActive = false
            handsfreeActive = false
            talkActive = false
            vad.reset()
            vadTranscribing = false
            vadTranscribeDeadline = 0
        }
        stopMic()
        cursorControl(false)
        session?.close()
        session = nil
        onExit()
    }
}

/// CLI entrypoint for `freefall-client polaris --brain <ws-url>`.
enum PolarisBridgeCommand {
    static var bridge: PolarisBridge?

    static func run(_ args: Args) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let rawBrain = args.options["brain"] ?? Freefall.defaultBrainURL
        guard let url = PolarisBridge.normalizeBrainURL(rawBrain) else { fail("bad --brain URL") }
        let token = ProcessInfo.processInfo.environment["FREEFALL_OWNER_TOKEN"]
        let b = PolarisBridge(brainURL: url, ownerToken: token)
        bridge = b

        DispatchQueue(label: "freefall.polaris.stdin").async {
            while let line = readLine(strippingNewline: true) {
                DispatchQueue.main.async { b.handleLine(line) }
            }
            DispatchQueue.main.async { b.shutdown() }
        }
        app.run()
    }
}
