import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import FreefallClient
import FreefallCore

/// Crash-safe macOS cursor visibility guard. Always restores the cursor on exit or signal.
enum CursorGuard {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var hiddenFlag = false
    private static var handlersInstalled = false
    nonisolated(unsafe) static weak var activeSession: ClientSession?

    static var isHidden: Bool { lock.withLock { hiddenFlag } }

    static func setHidden(_ hide: Bool) {
        let shouldChange = lock.withLock { () -> Bool in
            guard hiddenFlag != hide else { return false }
            hiddenFlag = hide
            return true
        }
        guard shouldChange else { return }
        if hide {
            installHandlers()
            CGDisplayHideCursor(CGMainDisplayID())
        } else {
            CGDisplayShowCursor(CGMainDisplayID())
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
                if CursorGuard.hiddenFlag {
                    CursorGuard.hiddenFlag = false
                    CGDisplayShowCursor(CGMainDisplayID())
                }
                CursorGuard.activeSession?.executor.releaseAll()
            }
        }
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig) { s in
                if CursorGuard.hiddenFlag {
                    CursorGuard.hiddenFlag = false
                    CGDisplayShowCursor(CGMainDisplayID())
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

/// Headless NDJSON bridge wrapping `ClientSession(config: ..., overlay: nil)`.
final class PolarisBridge {
    let writer: NDJSONWriter
    private(set) var brainURL: URL
    private let ownerToken: String?
    private(set) var config: SessionConfig
    private(set) var session: ClientSession?
    private var mic: MicrophoneStreaming?
    private var micEnabled = true
    private var liveActive = false
    private var audioSeq: UInt32 = 0
    private let audioSeqLock = NSLock()
    private var pendingCommands: [PolarisCommand] = []
    private var lastFrame: CapturedFrame?
    private var observedEntries: [ElementEntry<AXNode>] = []
    private let axQueue = DispatchQueue(label: "freefall.polaris.ax")
    private let actQueue = DispatchQueue(label: "freefall.polaris.act")
    private var oneShotCapturer: ScreenCapturer?

    var makeMic: () -> MicrophoneStreaming = { MicStreamer() }
    var cursorControl: (Bool) -> Void = { CursorGuard.setHidden($0) }
    var doctorCheck: () -> [String: JSONValue] = { PolarisBridge.defaultDoctor() }
    var sessionFactory: (SessionConfig) -> ClientSession = { ClientSession(config: $0, overlay: nil) }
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
        case .sendText, .setMemory, .confirmReply, .talkStart, .talkEnd, .liveStart, .liveStop, .stop, .resume:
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
            s.beginTalk()
            startMic(on: s)
        case .talkEnd:
            if !liveActive { stopMic() }
            s.endAudio()
        case .liveStart(let provider, let speak):
            if let speak { s.speakLive = speak }
            liveActive = true
            s.startLive(provider: provider)
            startMic(on: s)
        case .liveStop:
            liveActive = false
            stopMic()
            s.stopLive()
        case .stop:
            liveActive = false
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
            if !micOn { stopMic() }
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
        stopMic()
        liveActive = false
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
        s.events.liveTranscript = { [weak self] t in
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
            self?.writer.emit("error", fields: ["code": .string(e.code), "message": .string(e.message)])
        }
        s.events.frame = { [weak self] f in
            self?.lastFrame = f
        }
    }

    private func startMic(on s: ClientSession) {
        guard micEnabled else { return }
        if mic == nil {
            let m = makeMic()
            m.onChunk = { [weak self, weak s] chunk in
                guard let self, let s else { return }
                let seq = self.audioSeqLock.withLock { () -> UInt32 in
                    self.audioSeq &+= 1
                    return self.audioSeq
                }
                s.sendAudio(chunk, seq: seq)
            }
            m.onLevel = { [weak s] level in s?.reportMicLevel(level) }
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
