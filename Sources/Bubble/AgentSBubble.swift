import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import CoreGraphics
import Foundation
import Speech
import Vision

#if AGENT_FIXTURE
let isFixtureBuild = true
#else
let isFixtureBuild = false
#endif
var agentLaunchCount = 0
var agentGlobalKeyCount = 0
var agentScrollCount = 0
var agentDispatchCount = 0
var wizardHeld = false

func agentTestDir() -> URL {
    #if AGENT_TEST || AGENT_FIXTURE
    guard let cstr = getenv("AGENT_TEST_DIR"),
          let d = String(validatingUTF8: cstr), !d.isEmpty else {
        fatalError("[fixture] AGENT_TEST_DIR missing")
    }
    let u = URL(fileURLWithPath: d, isDirectory: true)
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue else {
        fatalError("[fixture] AGENT_TEST_DIR missing or not a directory: \(d)")
    }
    return u
    #else
    return FileManager.default.homeDirectoryForCurrentUser
    #endif
}

struct BubbleConfig: Codable {
    var preset: String = "zai"
    var baseUrl: String = "https://api.z.ai/api/coding/paas/v4"
    var model: String = "glm-5.3-flash"
    var fallbackModel: String = "glm-5.3-flashx-legal"
    var apiKey: String = ""
    var liveVoice: Bool = true
    var continuousLoop: Bool = true
    var autoSubmit: Bool = true
    var speakReplies: Bool = true
    var localCommands: Bool = true
    var visualMode: Bool? = false
    var controlTarget: String = "live_mac"
    var history: [String] = []
}

var configURL: URL { agentTestDir().appendingPathComponent(".agent-s-bubble.json") }

func loadConfig() -> BubbleConfig {
    guard let data = try? Data(contentsOf: configURL),
          let cfg = try? JSONDecoder().decode(BubbleConfig.self, from: data) else {
        return BubbleConfig()
    }
    return cfg
}

func saveConfig(_ cfg: BubbleConfig) {
    guard let data = try? JSONEncoder().encode(cfg) else { return }
    try? data.write(to: configURL, options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
}

// MARK: - Phase 1 presentation ownership

/// Shared identifiers with Agent! Cursor. Keep in sync with AgentCursor.swift.
enum AgentLink {
    /// Installed + legacy Bubble bundle identifiers.
    static let bubbleBundleIDs = ["local.opensky.agent-bubble", "com.local.agent-s-bubble"]
    /// Documented local IPC: Cursor → Bubble "show last terminal reply".
    static let showLastReply = Notification.Name("local.opensky.agent-bubble.showLastReply")
    /// Atomic ledger of consumed terminal result IDs.
    static var resultLedgerURL: URL { agentTestDir().appendingPathComponent(".cache/agent-result-ledger.json") }
    static var eventsLogURL: URL { agentTestDir().appendingPathComponent(".cache/agent-bubble-events.log") }
}

/// Isolated QA build only (`swiftc -D AGENT_QA`). Never registered in the production binary.
#if AGENT_QA
extension AgentLink {
    static let qaDuplicate = Notification.Name("local.opensky.agent-bubble.qaDuplicate")
}
#endif

/// Append-only QA/diagnostic log. Never a source of truth for presentation.
func agentEventLog(_ message: String) {
    let line = String(format: "%.3f %@\n", Date().timeIntervalSince1970, message)
    let path = AgentLink.eventsLogURL.path
    if let fh = FileHandle(forWritingAtPath: path) {
        defer { try? fh.close() }
        fh.seekToEndOfFile()
        if let d = line.data(using: .utf8) { fh.write(d) }
    } else {
        try? FileManager.default.createDirectory(
            at: AgentLink.eventsLogURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try? line.write(toFile: path, atomically: true, encoding: .utf8)
    }
}

/// Atomic single-instance lock. A second launch exits before any window is created.
/// Unlike the old forceTerminate loop, a already-visible instance is never killed.
@discardableResult
func acquireInstanceLock(_ path: String) -> Bool {
    let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
    guard fd >= 0 else { return false }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        close(fd)
        return false
    }
    ftruncate(fd, 0)
    var pidLine = "\(ProcessInfo.processInfo.processIdentifier)\n"
    let ok = pidLine.withUTF8 { buf -> Bool in
        write(fd, buf.baseAddress, buf.count) == buf.count
    }
    return ok
}

/// Consumes stable terminal result IDs. First consumer wins; duplicates are ignored.
/// Two different runs with identical text have different IDs and both present.
/// Explicit user reopen (Show Last Reply) bypasses consumption.
final class TerminalResultLedger {
    private struct Payload: Codable {
        var presented: [String: Double]
        var lastResultID: String?
    }
    private let url: URL
    private var presented: [String: Double]

    init(url: URL = AgentLink.resultLedgerURL) {
        self.url = url
        if let data = try? Data(contentsOf: url),
           let p = try? JSONDecoder().decode(Payload.self, from: data) {
            presented = p.presented
        } else {
            presented = [:]
        }
    }

    /// Returns true exactly once per resultID.
    func consume(_ resultID: String) -> Bool {
        if presented[resultID] != nil { return false }
        presented[resultID] = Date().timeIntervalSince1970
        if presented.count > 256 {
            let oldest = presented.sorted { $0.value < $1.value }
            for (k, _) in oldest.prefix(presented.count - 200) {
                presented.removeValue(forKey: k)
            }
        }
        persist(lastResultID: resultID)
        return true
    }

    private func persist(lastResultID: String) {
        let payload = Payload(presented: presented, lastResultID: lastResultID)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

/// CompletionSource is the only way a card may appear. All transitions funnel
/// through AppDelegate.showGenUICard (the @MainActor-equivalent main-thread coordinator).
enum CompletionSource {
    /// A terminal Agent! result. Consumed by stable entry ID.
    case terminal(entryID: String, runID: String)
    /// A direct Bubble screen-reply. Deduped by active run.
    case screenReply
    /// User submitted a prompt that matches a prior result — a choice card, not terminal.
    case preflight
    /// Explicit user reopen via Cursor "Show Last Agent! Reply" IPC.
    case userReopen
}

/// Injected producer identity. Bubble tags the task it delivers with a UUID.
/// Only a history entry whose prompt carries that exact tag may present as this run.
/// Adapter contract: if the producer strips the tag, we fail closed.
struct RunIdentity: Equatable {
    let runID: String
    let tag: String
    static func make(runID: String) -> RunIdentity {
        RunIdentity(runID: runID, tag: "[[RUN:\(runID)]]")
    }
}

enum TerminalVerdict: Equatable {
    case present(entryID: String, summary: String, prompt: String)
    case reject(reason: String)
}

/// Pure correlation. No file I/O, no UI. Fixture-testable.
/// Selects the newest summary whose prompt contains this run's exact tag.
/// Unrelated newer summaries do not hide the matching terminal.
/// A missing tag is a fail-closed reject, never a guess from history position.
struct TerminalCorrelator {
    let identity: RunIdentity
    let knownIDs: Set<String>
    let startLastID: String?
    let startHadSummary: Bool

    func classify(_ entries: [AgentTaskEntry]) -> TerminalVerdict {
        // Newest-match first. Early exit. Same shape as the Rust candidate bench
        // without introducing FFI (real history is ~20 rows; both languages are
        // far below the 0.75 s thinking tick).
        for e in entries.reversed() {
            guard (e.isSummary ?? false) == false,
                  let summary = e.summary, !summary.isEmpty,
                  let prompt = e.prompt, prompt.contains(identity.tag) else { continue }
            let wasUnfinishedStart = (e.id == startLastID && !startHadSummary)
            let isNewID = !knownIDs.contains(e.id)
            guard isNewID || wasUnfinishedStart else {
                return .reject(reason: "stale-id")
            }
            return .present(entryID: e.id, summary: summary, prompt: prompt)
        }
        return .reject(reason: "no-producer-tag")
    }
}

func isSpokenStop(_ raw: String) -> Bool {
    let clean = raw
        .precomposedStringWithCanonicalMapping
        .lowercased()
        .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
    let exact: Set<String> = [
        "stop", "stop listening", "pause", "cancel", "abort", "nevermind", "never mind",
        "quiet", "mute mic", "停止", "停止聆听", "停止聆聽", "중지", "듣기 중지", "стоп", "отмена", "пауза",
    ]
    return exact.contains(clean)
}

func cleanTranscript(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let prefixes = [
        "hey agent s ", "okay agent s ", "ok agent s ",
        "hey agent ", "okay agent ", "ok agent ", "agent ",
        "hey opensky ", "opensky ", "hey skydive ", "skydive ",
    ]
    let lower = s.lowercased()
    for p in prefixes where lower.hasPrefix(p) {
        s = String(s.dropFirst(p.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        break
    }
    return s
}

final class AdaptiveNoiseFloor {
    private var levels: [Double] = []
    private(set) var floor: Double = 0
    private(set) var threshold: Double = 0.015

    func isSpeech(rms: Double) -> Bool {
        levels.append(rms)
        if levels.count > 120 {
            levels.removeFirst()
            let sorted = levels.sorted()
            floor = sorted[min(5, sorted.count - 1)]
            threshold = max(0.015, min(floor * 3.0, max(0.08, floor * 1.7)))
        }
        return rms > threshold
    }
}

final class VoiceWaveView: NSView {
    private var bars: [CALayer] = []
    private let micView = NSImageView()
    private let outerRing = CAShapeLayer()
    private let innerRing = CAShapeLayer()
    private let coreDot = CAShapeLayer()
    private var isThinking = false
    private var isListeningState = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        micView.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Voice Control")
        micView.contentTintColor = .white
        micView.imageScaling = .scaleProportionallyDown
        micView.frame = NSRect(x: 4, y: 4, width: frameRect.width - 8, height: frameRect.height - 8)
        micView.autoresizingMask = [.width, .height]
        addSubview(micView)

        for _ in 0..<5 {
            let b = CALayer()
            b.cornerRadius = 1.3
            b.backgroundColor = NSColor.white.withAlphaComponent(0.92).cgColor
            b.isHidden = true
            layer?.addSublayer(b)
            bars.append(b)
        }
        layoutBars()

        outerRing.fillColor = NSColor.clear.cgColor
        outerRing.strokeColor = NSColor(calibratedRed: 0.22, green: 0.82, blue: 1.0, alpha: 0.95).cgColor
        outerRing.lineWidth = 2.0
        outerRing.lineCap = .round
        outerRing.strokeStart = 0.05
        outerRing.strokeEnd = 0.68
        outerRing.isHidden = true

        innerRing.fillColor = NSColor.clear.cgColor
        innerRing.strokeColor = NSColor(calibratedRed: 0.14, green: 0.48, blue: 1.0, alpha: 0.85).cgColor
        innerRing.lineWidth = 1.8
        innerRing.lineCap = .round
        innerRing.strokeStart = 0.15
        innerRing.strokeEnd = 0.58
        innerRing.isHidden = true

        coreDot.fillColor = NSColor(calibratedRed: 0.45, green: 0.88, blue: 1.0, alpha: 0.9).cgColor
        coreDot.isHidden = true

        layer?.addSublayer(outerRing)
        layer?.addSublayer(innerRing)
        layer?.addSublayer(coreDot)
        layoutThinkingLayers()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let pad: CGFloat = newSize.width < 24 ? 3.5 : 5.5
        micView.frame = NSRect(x: pad, y: pad, width: max(8, newSize.width - pad * 2), height: max(8, newSize.height - pad * 2))
        layoutBars()
        layoutThinkingLayers()
    }

    private func layoutBars() {
        let b = bounds
        let barW: CGFloat = b.width < 24 ? 2.2 : 3.0
        let gap: CGFloat = b.width < 24 ? 1.8 : 2.8
        let totalW = CGFloat(5) * barW + CGFloat(4) * gap
        let startX = (b.width - totalW) / 2
        for (i, bar) in bars.enumerated() {
            let h: CGFloat = i == 2 ? (b.height * 0.42) : (i == 1 || i == 3 ? b.height * 0.28 : b.height * 0.18)
            bar.frame = CGRect(x: startX + CGFloat(i) * (barW + gap), y: (b.height - h) / 2, width: barW, height: h)
        }
    }

    private func layoutThinkingLayers() {
        let b = bounds
        let center = CGPoint(x: b.midX, y: b.midY)
        let rOuter = max(4, min(b.width, b.height) * 0.42)
        let rInner = max(3, min(b.width, b.height) * 0.27)

        outerRing.bounds = b
        outerRing.position = center
        outerRing.path = CGPath(ellipseIn: CGRect(x: center.x - rOuter, y: center.y - rOuter, width: rOuter * 2, height: rOuter * 2), transform: nil)

        innerRing.bounds = b
        innerRing.position = center
        innerRing.path = CGPath(ellipseIn: CGRect(x: center.x - rInner, y: center.y - rInner, width: rInner * 2, height: rInner * 2), transform: nil)

        let dotR: CGFloat = max(2.2, min(b.width, b.height) * 0.11)
        coreDot.bounds = CGRect(x: 0, y: 0, width: dotR * 2, height: dotR * 2)
        coreDot.position = center
        coreDot.path = CGPath(ellipseIn: coreDot.bounds, transform: nil)
    }

    func setThinking(_ active: Bool) {
        guard active != isThinking else { return }
        isThinking = active
        layoutThinkingLayers()

        micView.isHidden = active || isListeningState
        for b in bars { b.isHidden = active || !isListeningState }
        outerRing.isHidden = !active
        innerRing.isHidden = !active
        coreDot.isHidden = !active

        outerRing.removeAllAnimations()
        innerRing.removeAllAnimations()
        coreDot.removeAllAnimations()

        if active {
            let spin1 = CABasicAnimation(keyPath: "transform.rotation.z")
            spin1.fromValue = 0
            spin1.toValue = Double.pi * 2.0
            spin1.duration = 2.1
            spin1.repeatCount = .infinity
            spin1.timingFunction = CAMediaTimingFunction(name: .linear)
            outerRing.add(spin1, forKey: "asmrSpin1")

            let spin2 = CABasicAnimation(keyPath: "transform.rotation.z")
            spin2.fromValue = Double.pi * 2.0
            spin2.toValue = 0
            spin2.duration = 1.55
            spin2.repeatCount = .infinity
            spin2.timingFunction = CAMediaTimingFunction(name: .linear)
            innerRing.add(spin2, forKey: "asmrSpin2")

            let breathe = CABasicAnimation(keyPath: "transform.scale")
            breathe.fromValue = 0.78
            breathe.toValue = 1.24
            breathe.duration = 1.15
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            coreDot.add(breathe, forKey: "asmrBreathe")
        }
    }

    func update(level: Double, listening: Bool) {
        isListeningState = listening
        micView.isHidden = isThinking || listening
        for b in bars { b.isHidden = isThinking || !listening }
        guard listening && !isThinking else { return }
        let clamped = max(0.05, min(1.0, level * 14.0))
        let weights: [CGFloat] = [0.55, 0.85, 1.0, 0.8, 0.5]
        let b = bounds
        let barW: CGFloat = b.width < 24 ? 2.2 : 3.0
        let gap: CGFloat = b.width < 24 ? 1.8 : 2.8
        let totalW = CGFloat(5) * barW + CGFloat(4) * gap
        let startX = (b.width - totalW) / 2
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.08)
        for (i, bar) in bars.enumerated() {
            let maxH = b.height * 0.68
            let targetH: CGFloat = max(4, min(maxH, 4 + (maxH - 4) * CGFloat(clamped) * weights[i]))
            bar.frame = CGRect(x: startX + CGFloat(i) * (barW + gap), y: (b.height - targetH) / 2, width: barW, height: targetH)
            bar.backgroundColor = NSColor.systemCyan.cgColor
        }
        CATransaction.commit()
    }
}

final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class SettingsWindowController: NSWindowController {
    private var presetPopup: NSPopUpButton!
    private var urlField: NSTextField!
    private var modelField: NSTextField!
    private var fallbackField: NSTextField!
    private var keyField: NSSecureTextField!
    private var targetPopup: NSPopUpButton!
    private var liveCheck: NSButton!
    private var loopCheck: NSButton!
    private var speakCheck: NSButton!
    private var localCheck: NSButton!
    private var statusField: NSTextField!
    private var onSave: (BubbleConfig) -> Void
    private var cfg: BubbleConfig

    init(config: BubbleConfig, onSave: @escaping (BubbleConfig) -> Void) {
        self.cfg = config
        self.onSave = onSave
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 416),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "SoloDive Settings — Built on Agent! Framework"
        win.center()
        super.init(window: win)
        buildUI(win)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildUI(_ win: NSWindow) {
        let v = NSView(frame: win.contentView!.bounds)
        v.autoresizingMask = [.width, .height]
        func addLabel(_ text: String, y: CGFloat) {
            let l = NSTextField(labelWithString: text)
            l.frame = NSRect(x: 24, y: y, width: 120, height: 22)
            l.font = .systemFont(ofSize: 12.5, weight: .medium)
            v.addSubview(l)
        }
        addLabel("AI Preset:", y: 366)
        presetPopup = NSPopUpButton(frame: NSRect(x: 150, y: 363, width: 320, height: 26))
        presetPopup.addItems(withTitles: ["Z.ai Coding Plan (glm-5.3-flash)", "Agnes (agnes-3.0-flash)", "Local Ollama", "Custom"])
        presetPopup.target = self
        presetPopup.action = #selector(presetChanged)
        v.addSubview(presetPopup)

        addLabel("Base URL:", y: 328)
        urlField = NSTextField(frame: NSRect(x: 150, y: 326, width: 320, height: 24))
        v.addSubview(urlField)

        addLabel("Main Model:", y: 294)
        modelField = NSTextField(frame: NSRect(x: 150, y: 292, width: 320, height: 24))
        v.addSubview(modelField)

        addLabel("Fallback Model:", y: 260)
        fallbackField = NSTextField(frame: NSRect(x: 150, y: 258, width: 320, height: 24))
        v.addSubview(fallbackField)

        addLabel("API Key:", y: 226)
        keyField = NSSecureTextField(frame: NSRect(x: 150, y: 224, width: 320, height: 24))
        keyField.placeholderString = "Stored locally (chmod 600), never logged"
        v.addSubview(keyField)

        addLabel("Control Mode:", y: 190)
        targetPopup = NSPopUpButton(frame: NSRect(x: 150, y: 187, width: 320, height: 26))
        targetPopup.addItems(withTitles: ["Live Mac Control (Agent!)", "Sandbox"])
        v.addSubview(targetPopup)

        liveCheck = NSButton(checkboxWithTitle: "Live Voice Mode (auto-send after 1.4s silence)", target: nil, action: nil)
        liveCheck.frame = NSRect(x: 150, y: 154, width: 330, height: 22)
        v.addSubview(liveCheck)

        loopCheck = NSButton(checkboxWithTitle: "Continuous hands-free re-arm (say \"stop\" to end)", target: nil, action: nil)
        loopCheck.frame = NSRect(x: 150, y: 128, width: 330, height: 22)
        v.addSubview(loopCheck)

        speakCheck = NSButton(checkboxWithTitle: "Speak confirmations (echo-suppressed TTS)", target: nil, action: nil)
        speakCheck.frame = NSRect(x: 150, y: 102, width: 330, height: 22)
        v.addSubview(speakCheck)

        localCheck = NSButton(checkboxWithTitle: "Instant local commands (open app, scroll, volume)", target: nil, action: nil)
        localCheck.frame = NSRect(x: 150, y: 76, width: 330, height: 22)
        v.addSubview(localCheck)

        let copyBtn = NSButton(title: "Copy URL + Models", target: self, action: #selector(copySummary))
        copyBtn.frame = NSRect(x: 24, y: 24, width: 150, height: 30)
        v.addSubview(copyBtn)

        let saveBtn = NSButton(title: "Save", target: self, action: #selector(saveClicked))
        saveBtn.bezelStyle = .rounded
        saveBtn.keyEquivalent = "\r"
        saveBtn.frame = NSRect(x: 380, y: 24, width: 90, height: 30)
        v.addSubview(saveBtn)

        statusField = NSTextField(labelWithString: "")
        statusField.frame = NSRect(x: 184, y: 30, width: 188, height: 18)
        statusField.font = .systemFont(ofSize: 11)
        statusField.textColor = .secondaryLabelColor
        v.addSubview(statusField)

        win.contentView = v
        syncFromConfig()
    }

    private func syncFromConfig() {
        switch cfg.preset {
        case "zai": presetPopup.selectItem(at: 0)
        case "agnes": presetPopup.selectItem(at: 1)
        case "ollama": presetPopup.selectItem(at: 2)
        default: presetPopup.selectItem(at: 3)
        }
        urlField.stringValue = cfg.baseUrl
        modelField.stringValue = cfg.model
        fallbackField.stringValue = cfg.fallbackModel
        keyField.stringValue = cfg.apiKey
        targetPopup.selectItem(at: cfg.controlTarget == "sandbox" ? 1 : 0)
        liveCheck.state = cfg.liveVoice ? .on : .off
        loopCheck.state = cfg.continuousLoop ? .on : .off
        speakCheck.state = cfg.speakReplies ? .on : .off
        localCheck.state = cfg.localCommands ? .on : .off
    }

    @objc private func presetChanged() {
        switch presetPopup.indexOfSelectedItem {
        case 0:
            cfg.preset = "zai"
            urlField.stringValue = "https://api.z.ai/api/coding/paas/v4"
            modelField.stringValue = "glm-5.3-flash"
            fallbackField.stringValue = "glm-5.3-flashx-legal"
        case 1:
            cfg.preset = "agnes"
            urlField.stringValue = "https://apihub.agnes-ai.com/v1"
            modelField.stringValue = "agnes-3.0-flash"
            fallbackField.stringValue = ""
        case 2:
            cfg.preset = "ollama"
            urlField.stringValue = "http://localhost:11434/v1"
            modelField.stringValue = "qwen3-vl:2b-instruct"
            fallbackField.stringValue = ""
        default:
            cfg.preset = "custom"
        }
    }

    @objc private func copySummary() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("\(urlField.stringValue) | main=\(modelField.stringValue) | fallback=\(fallbackField.stringValue)", forType: .string)
        statusField.stringValue = "Copied URL + Models"
    }

    @objc private func saveClicked() {
        cfg.baseUrl = urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        cfg.model = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        cfg.fallbackModel = fallbackField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        cfg.apiKey = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        cfg.controlTarget = targetPopup.indexOfSelectedItem == 1 ? "sandbox" : "live_mac"
        cfg.liveVoice = liveCheck.state == .on
        cfg.continuousLoop = loopCheck.state == .on
        cfg.speakReplies = speakCheck.state == .on
        cfg.localCommands = localCheck.state == .on
        saveConfig(cfg)
        onSave(cfg)
        statusField.stringValue = "Saved (chmod 600)"
    }
}

final class DraggableAppIconView: NSView, NSDraggingSource {
    private let appURL: URL

    init(frame: NSRect, appPath: String, label: String) {
        self.appURL = URL(fileURLWithPath: appPath)
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        layer?.borderWidth = 0.8
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        let imgView = NSImageView(frame: NSRect(x: 6, y: 4, width: 22, height: 22))
        imgView.image = NSWorkspace.shared.icon(forFile: appPath)
        imgView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(imgView)

        let lbl = NSTextField(labelWithString: "Drag \(label)")
        lbl.frame = NSRect(x: 32, y: 7, width: frame.width - 38, height: 16)
        lbl.font = .systemFont(ofSize: 11, weight: .medium)
        lbl.textColor = NSColor.white.withAlphaComponent(0.90)
        addSubview(lbl)

        toolTip = "Drag \(appPath) into System Settings > Privacy & Security"
    }

    required init?(coder: NSCoder) { fatalError() }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link] : .copy
    }

    override func mouseDragged(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: appURL as NSURL)
        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        icon.size = NSSize(width: 32, height: 32)
        item.setDraggingFrame(NSRect(x: 0, y: 0, width: 32, height: 32), contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }
}

final class MagicWizardWindowController: NSWindowController {
    private var headerLabel: NSTextField!
    private var subtitleLabel: NSTextField!
    private var rowsStack: NSStackView!
    private var primaryBtn: NSButton!
    private var pollTimer: Timer?
    private var onAllReady: (() -> Void)?

    private struct CheckRow {
        let title: String
        let detail: String
        let ok: Bool
        let actionTitle: String
        let paneURL: String?
        let action: (() -> Void)?
    }

    init(onAllReady: @escaping () -> Void) {
        self.onAllReady = onAllReady
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 390),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Agent! Magic Setup Wizard"
        win.titlebarAppearsTransparent = true
        win.appearance = NSAppearance(named: .darkAqua)
        win.isMovableByWindowBackground = true
        win.center()
        super.init(window: win)
        buildUI()
        refresh()
        startPolling()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { pollTimer?.invalidate() }

    private func buildUI() {
        guard let cv = window?.contentView else { return }
        let bg = NSVisualEffectView(frame: cv.bounds)
        bg.autoresizingMask = [.width, .height]
        bg.material = .hudWindow
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.appearance = NSAppearance(named: .darkAqua)
        cv.addSubview(bg)

        headerLabel = NSTextField(labelWithString: "Checking Agent! Permissions…")
        headerLabel.frame = NSRect(x: 24, y: 326, width: 472, height: 26)
        headerLabel.font = .systemFont(ofSize: 18, weight: .bold)
        headerLabel.textColor = .white
        bg.addSubview(headerLabel)

        subtitleLabel = NSTextField(labelWithString: "Live status updates automatically as you toggle switches in System Settings.")
        subtitleLabel.frame = NSRect(x: 24, y: 302, width: 472, height: 18)
        subtitleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        subtitleLabel.textColor = NSColor.white.withAlphaComponent(0.70)
        bg.addSubview(subtitleLabel)

        rowsStack = NSStackView(frame: NSRect(x: 24, y: 74, width: 472, height: 214))
        rowsStack.orientation = .vertical
        rowsStack.spacing = 10
        rowsStack.alignment = .leading
        bg.addSubview(rowsStack)

        primaryBtn = NSButton(title: "Fix Next Missing Item", target: self, action: #selector(fixNext))
        primaryBtn.bezelStyle = .rounded
        primaryBtn.frame = NSRect(x: 316, y: 20, width: 180, height: 34)
        bg.addSubview(primaryBtn)

        let closeBtn = NSButton(title: "Close", target: self, action: #selector(closeWizard))
        closeBtn.bezelStyle = .rounded
        closeBtn.frame = NSRect(x: 222, y: 20, width: 84, height: 34)
        bg.addSubview(closeBtn)

        let dragBubble = DraggableAppIconView(frame: NSRect(x: 24, y: 22, width: 92, height: 30), appPath: Bundle.main.bundleURL.path, label: "SoloDive")
        bg.addSubview(dragBubble)

        let dragAgent = DraggableAppIconView(frame: NSRect(x: 122, y: 22, width: 92, height: 30), appPath: "/Applications/Agent!.app", label: "Agent!")
        bg.addSubview(dragAgent)
    }

    private func gatherChecks() -> [CheckRow] {
        let axOK = AXIsProcessTrusted()
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let micOK = (micStatus == .authorized)
        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        let speechOK = (speechStatus == .authorized)
        let agentRunning = !NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == "Agent.app.toddbruss" }.isEmpty
        let cursorRunning = !NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == "com.local.agent-cursor-overlay" }.isEmpty
        let appsOK = agentRunning && cursorRunning
        let screenOK: Bool = {
            if CGPreflightScreenCaptureAccess() { return true }
            let errPath = agentTestDir().appendingPathComponent("Library/Application Support/Agent/task_history.json")
            if let data = try? Data(contentsOf: errPath),
               let str = String(data: data.suffix(2500), encoding: .utf8)?.lowercased(),
               str.contains("screen recording permission") {
                return false
            }
            return agentRunning
        }()

        return [
            CheckRow(
                title: "SoloDive Accessibility",
                detail: axOK ? "Granted — can submit tasks into Agent!" : "Click Enable Accessibility, then add \(Bundle.main.bundleURL.path)",
                ok: axOK,
                actionTitle: "Open Accessibility",
                paneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
                action: {
                    // User-click opens the pane via rowAction. No AX system prompt.
                }
            ),
            CheckRow(
                title: "Microphone (Voice Control)",
                detail: micOK ? "Authorized — Live Voice mic ready" : "Allow Microphone for SoloDive",
                ok: micOK,
                actionTitle: micStatus == .notDetermined ? "Request Mic" : "Open Microphone",
                paneURL: micStatus == .notDetermined ? nil : "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
                action: {
                    if micStatus == .notDetermined {
                        AVCaptureDevice.requestAccess(for: .audio) { _ in }
                    }
                }
            ),
            CheckRow(
                title: "Speech Recognition",
                detail: speechOK ? "Authorized — Live transcript ready" : "Allow Speech Recognition for Agent! Bubble",
                ok: speechOK,
                actionTitle: speechStatus == .notDetermined ? "Request Speech" : "Open Speech",
                paneURL: speechStatus == .notDetermined ? nil : "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition",
                action: {
                    if speechStatus == .notDetermined {
                        SFSpeechRecognizer.requestAuthorization { _ in }
                    }
                }
            ),
            CheckRow(
                title: "Screen Recording (Agent! Desktop View)",
                detail: screenOK ? "Active for Agent! ✓ (drag Agent! icon below if needed)" : "Drag Agent! icon into Screen & System Audio Recording",
                ok: screenOK,
                actionTitle: "Open Screen Rec",
                paneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
                action: { _ = CGRequestScreenCaptureAccess() }
            ),
            CheckRow(
                title: "Companion Apps (Agent! + 2nd Cursor)",
                detail: appsOK ? "Agent! and Agent! Cursor running ✓" : "Click to launch Agent! and Agent! Cursor",
                ok: appsOK,
                actionTitle: "Start Apps",
                paneURL: nil,
                action: {
                    for path in ["/Applications/Agent!.app", "/Applications/Agent! Cursor.app"] {
                        let u = URL(fileURLWithPath: path)
                        if FileManager.default.fileExists(atPath: u.path) {
                            if wizardHeld {
                agentLaunchCount += 1
                agentEventLog("HELD suppress openApplication")
            } else {
                NSWorkspace.shared.openApplication(at: u, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            }
                        }
                    }
                }
            )
        ]
    }

    @objc private func refresh() {
        let checks = gatherChecks()
        rowsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        for (idx, item) in checks.enumerated() {
            let row = NSView(frame: NSRect(x: 0, y: 0, width: 472, height: 34))
            row.translatesAutoresizingMaskIntoConstraints = false
            row.widthAnchor.constraint(equalToConstant: 472).isActive = true
            row.heightAnchor.constraint(equalToConstant: 34).isActive = true
            row.wantsLayer = true
            row.layer?.cornerRadius = 8
            row.layer?.backgroundColor = NSColor.white.withAlphaComponent(item.ok ? 0.05 : 0.09).cgColor

            let badge = NSTextField(labelWithString: item.ok ? "✓" : "⚠")
            badge.frame = NSRect(x: 10, y: 7, width: 20, height: 20)
            badge.font = .systemFont(ofSize: 14, weight: .bold)
            badge.textColor = item.ok ? NSColor.systemGreen : NSColor.systemOrange
            row.addSubview(badge)

            let title = NSTextField(labelWithString: item.title)
            title.frame = NSRect(x: 34, y: 15, width: 300, height: 16)
            title.font = .systemFont(ofSize: 12.5, weight: .semibold)
            title.textColor = .white
            row.addSubview(title)

            let detail = NSTextField(labelWithString: item.detail)
            detail.frame = NSRect(x: 34, y: 2, width: 300, height: 13)
            detail.font = .systemFont(ofSize: 10.5, weight: .regular)
            detail.textColor = NSColor.white.withAlphaComponent(0.68)
            detail.lineBreakMode = .byTruncatingTail
            row.addSubview(detail)

            if !item.ok {
                let btn = NSButton(title: item.actionTitle, target: self, action: #selector(rowAction(_:)))
                btn.tag = idx
                btn.bezelStyle = .rounded
                btn.controlSize = .small
                btn.frame = NSRect(x: 340, y: 5, width: 124, height: 24)
                row.addSubview(btn)
            }
            rowsStack.addArrangedSubview(row)
        }

        let coreReady = checks[0].ok && checks[1].ok && checks[2].ok && checks[4].ok
        if coreReady {
            headerLabel.stringValue = "All Core Permissions Ready ✓"
            headerLabel.textColor = NSColor.systemGreen
            primaryBtn.title = "Done — Start Using"
            onAllReady?()
        } else {
            headerLabel.stringValue = "Magic Setup Wizard — Fix Highlighted Items"
            headerLabel.textColor = .white
            primaryBtn.title = "Fix Next Missing Item"
        }
    }

    @objc private func rowAction(_ sender: NSButton) {
        let checks = gatherChecks()
        guard sender.tag >= 0 && sender.tag < checks.count else { return }
        let item = checks[sender.tag]
        item.action?()
        if let p = item.paneURL, let u = URL(string: p) {
            NSWorkspace.shared.open(u)
        }
    }

    @objc private func fixNext() {
        let checks = gatherChecks()
        if let firstMissing = checks.first(where: { !$0.ok }) {
            firstMissing.action?()
            if let p = firstMissing.paneURL, let u = URL(string: p) {
                NSWorkspace.shared.open(u)
            }
        } else {
            closeWizard()
        }
    }

    @objc private func closeWizard() {
        pollTimer?.invalidate()
        pollTimer = nil
        window?.close()
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] t in
            guard let self, self.window?.isVisible == true else { t.invalidate(); return }
            self.refresh()
        }
    }
}

struct AgentTaskEntry: Decodable {
    let id: String
    let isSummary: Bool?
    let prompt: String?
    let summary: String?
}

struct TodoItem {
    var text: String
    var done: Bool
}

private var reduceMotion: Bool {
    NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSTextFieldDelegate, AVSpeechSynthesizerDelegate {
    /// Runtime held: fixture build is always held.
    /// Production is held when the durable sentinel or safety control file says so.
    /// AGENT_TEST_DIR is ignored outside fixture/test builds.
    var agentHeld: Bool {
        if isFixtureBuild { return true }
        return safetyStopLatched() || sentinelLatched() || sawSafetyStop
    }
    private var stage: AgentStage = .idle

    private var cfg = loadConfig()
    private var panel: FloatingPanel!
    private var visual: NSVisualEffectView!
    private var input: NSTextField!
    private var leftWingLabel: NSTextField!
    private var islandLabel: NSTextField!
    private var orbButton: NSButton!
    private var waveView: VoiceWaveView!
    private var visualButton: NSButton!
    private var gearButton: NSButton!
    private var genContainer: NSView!
    private var genSummaryLabel: NSTextField!
    private var genBulletsStack: NSStackView!
    private var genButtonsStack: NSStackView!
    private var todoContainer: NSView!
    private var todoStack: NSStackView!
    private var cornerTodoPanel: FloatingPanel!
    private var cornerTodoStack: NSStackView!
    private var cornerTitleLabel: NSTextField!
    private var cornerPauseBtn: NSButton!
    private var cornerStopBtn: NSButton!
    private var cornerInstrField: NSTextField!
    private var cornerAutoHideWork: DispatchWorkItem?
    private var skydiveCalloutPanel: FloatingPanel!
    /// Lane1 one-surface morph: CompactPillView ↔ CompletionCardView on `panel`.
    /// UI-only. Correlator/dedupe in showGenUICard is untouched.
    private var morphContainer: PillCardContainer?
    private var calloutTitleLabel: NSTextField!
    private var calloutScrollView: NSScrollView!
    private var calloutTextView: NSTextView!
    private var calloutInputField: NSTextField!
    private var calloutButtonsStack: NSStackView!
    private var calloutAutoHideWork: DispatchWorkItem?
    private var calloutTypeTimer: Timer?
    private var previousFrontApp: NSRunningApplication?
    private var activeWebProcess: Process?
    private var isPausedState = false
    var skydiveControlURL: URL { agentTestDir().appendingPathComponent(".cache/skydive-control.json") }
    private var isIslandExpanded = false
    private var isShowingGenUI = false
    private var isTodoRolledDown = false
    private var currentTodos: [TodoItem] = []
    private var lastTaskPrompt = ""
    private var lastTaskSummary = ""
    private var genAutoHideWork: DispatchWorkItem?
    private var islandCollapseWork: DispatchWorkItem?
    private var islandTrackingArea: NSTrackingArea?
    private let compactSize = NSSize(width: 212, height: 36)
    private let expandedSize = NSSize(width: 476, height: 58)
    private let genExpandedSize = NSSize(width: 520, height: 164)
    private var statusItem: NSStatusItem!
    private var autoSubmitItem: NSMenuItem!
    private var liveVoiceItem: NSMenuItem!
    private var loopItem: NSMenuItem!
    private var textOnlyItem: NSMenuItem!
    private var settingsWC: SettingsWindowController?
    private var wizardWC: MagicWizardWindowController?
    private var hotKeyToggleRef: EventHotKeyRef?
    private var hotKeyMicRef: EventHotKeyRef?
    private var historyIndex: Int = -1
    private var rearmAfterTTS = false

    // Phase 1: presentation coordinator state. Main thread only.
    private var uiGeneration = 0
    private var cardToken = UUID()
    private var activeRunID = ""
    private var activeIdentity: RunIdentity?
    private var activeRunKnownIDs: Set<String> = []
    private var activeRunStartEntryID: String?
    private var activeRunStartHadSummary = false
    private var lingeringWatchTimer: Timer?
    private var pendingDeliverWork: DispatchWorkItem?
    /// P0 Cursor coordination: present while this file exists. Never hide Firefox/modal.
    static let deliverFlagPath = "/tmp/local.opensky.agent-bubble.delivering"
    /// Text-only offline router. Default mode is .agent; this is nil until a
    /// text-only submit actually starts. Stop cancels the live engine.
    private var textOnlyEngine: TextOnlyTaskEngine?
    /// LANE-MANUAL: set only on uncertain / unsupported AXConfirm. Never a Return fallback.
    var manualSubmit = ManualSubmit.State()
    private var taskRouteMode: TaskRouteMode = TaskRouteStore.load()
    private var lastHistoryDecodeOK = true
    private var activeIsSpawnedWeb = false
    private var abandonedTags: Set<String> = []
    private var escapeMonitor: Any?
    private var lastPresentedFrame: NSRect?
    /// P1-4: live card (not the orphaned calloutInputField) gates 90s auto-hide.
    private weak var currentCard: CompletionCardView?
    /// LANE-FOLLOWUP: first successful follow-up on a card token is the only
    /// island submit. A second genFollowUp(with:) for the same token is a
    /// duplicate and is refused. Reset when a new card is presented.
    private var followUpConsumedToken: UUID?
    /// P1-2: only restore the island if it was visible when the card was presented.
    private var wasIslandVisible = false
    private let resultLedger = TerminalResultLedger()
    /// Phase 2 presentation state. Same reducer as the isolated tests.
    var presVM = CompletionVM.initial(held: false)
    /// Durable latch: missing/malformed control file cannot silently lift a known safety hold.
    private var sawSafetyStop = false
    /// Separate sentinel so ordinary Stop / queued / midtask / restart cannot drop the hold.
    var safetySentinelURL: URL { agentTestDir().appendingPathComponent(".cache/safety-suspend.sentinel") }

    private let audioEngine = AVAudioEngine()
    private let noiseFloor = AdaptiveNoiseFloor()
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let synthesizer = AVSpeechSynthesizer()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var isListening = false
    private var accessibilityMonitorTimer: Timer?
    private var didShowAXGuideThisSession = false
    private var thinkingTimer: Timer?
    private var isThinkingActive = false
    private var thinkingStartedAt = Date.distantPast
    private var thinkingTaskModDate: Date?
    private var thoughtIndex = 0
    private let gentleThoughts = [
        "SoloDive · Thinking…",
        "SoloDive · Reading screen…",
        "SoloDive · Planning steps…",
        "SoloDive · Working on task…",
        "SoloDive · Checking result…"
    ]
    var agentTaskHistoryURL: URL { agentTestDir().appendingPathComponent("Library/Application Support/Agent/task_history.json") }
    var skydiveStatusURL: URL { agentTestDir().appendingPathComponent(".cache/skydive-status.json") }
    private var skydiveWebBin: URL { agentTestDir().appendingPathComponent(".local/bin/skydive-web") }

    private var fixtureWindow: NSWindow?

    private func buildFixtureCard() {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 170),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        w.title = "Fixture · synthetic (no Agent! dispatch)"
        w.isMovableByWindowBackground = true
        w.center()
        let v = NSView(frame: w.contentView!.bounds)
        let title = NSTextField(labelWithString: "Synthetic held fixture — no Agent! dispatch, no island, no mic")
        title.frame = NSRect(x: 18, y: 128, width: 484, height: 20)
        v.addSubview(title)
        let body = NSTextField(wrappingLabelWithString: "App-local controls only. Accept / Dismiss / Escape closes this card and quits. No input field. No Run Again. No Copy. No Paste. No settings.")
        body.frame = NSRect(x: 18, y: 56, width: 484, height: 64)
        v.addSubview(body)
        let accept = NSButton(title: "Accept (quit)", target: self, action: #selector(fixtureAccept(_:)))
        accept.frame = NSRect(x: 18, y: 16, width: 130, height: 28)
        v.addSubview(accept)
        let dismiss = NSButton(title: "Dismiss (quit)", target: self, action: #selector(fixtureDismiss(_:)))
        dismiss.frame = NSRect(x: 160, y: 16, width: 140, height: 28)
        v.addSubview(dismiss)
        w.contentView = v
        fixtureWindow = w
        w.orderFrontRegardless()
        agentEventLog("FIXTURE card up (no island)")
    }

    @objc private func fixtureAccept(_ sender: Any?) { closeFixture() }
    @objc private func fixtureDismiss(_ sender: Any?) { closeFixture() }

    private func closeFixture() {
        fixtureWindow?.orderOut(nil)
        agentEventLog("FIXTURE close quit")
        NSApp.terminate(nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Guard sensitive startup before any side effect.
        if isFixtureBuild {
            agentEventLog("FIXTURE didFinishLaunching card-only")
            buildFixtureCard()
            DispatchQueue.main.asyncAfter(deadline: .now() + 20.0) {
                agentEventLog("FIXTURE timeout quit")
                self.closeFixture()
            }
            // Local Escape closes the card and quits. No island, no mic, no settings.
            NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                if event.keyCode == 53 {
                    self.closeFixture()
                    return nil
                }
                return event
            }
            return
        }
        if agentHeld {
            // Real safety hold is not a synthetic success. Return before any build/show/speech/registration.
            agentEventLog("HELD startup return before build")
            return
        }
        // Phase 1: atomic single instance. A second launch exits before any window exists.
        guard acquireInstanceLock("/tmp/local.opensky.agent-bubble.lock") else {
            exit(0)
        }
        NSApp.setActivationPolicy(.accessory)
        presVM.fixture = isFixtureBuild
        synthesizer.delegate = self
        // At most one ordinary macOS AX prompt on first unheld startup.
        // Never in polling. Never accepted programmatically. User decides.
        if !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            agentEventLog("AX ordinary-prompt once")
        }
        buildPanel()
        buildCornerTodoPanel()
        buildSkydiveCalloutPanel()
        buildStatusItem()
        registerHotKeys()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        // LANE-WAKE: display reconfiguration / screen wake also funnels through
        // the same screensChanged path. Never assume the old screen still exists.
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        // LANE-WAKE: sleep/wake invalidates the UI generation and every delayed
        // callback listed in wakeCancelStaleDelayedWork(). No stuck spinner.
        // No auto replay on wake. Does not write the control file or dispatch Agent!.
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleWillSleep(_:)),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleDidWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        // Documented local IPC from Agent! Cursor: Show Last Reply.
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(onShowLastReply(_:)),
            name: AgentLink.showLastReply,
            object: nil
        )
        #if AGENT_QA
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(onQADuplicate(_:)),
            name: AgentLink.qaDuplicate,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(onQACorrelate(_:)),
            name: Notification.Name("local.opensky.agent-bubble.qaCorrelate"),
            object: nil
        )
        #endif
        startAccessibilitySelfDetect()
        showBubble()
        agentEventLog("LAUNCH pid=\(ProcessInfo.processInfo.processIdentifier)")
        // Restart diagnosis: last-gasp + heartbeat so a silent death is visible.
        func lastGasp() {
            agentEventLog("LASTGASP pid=\(ProcessInfo.processInfo.processIdentifier)")
        }
        atexit(lastGasp)
        Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { _ in
            agentEventLog("HEARTBEAT pid=\(ProcessInfo.processInfo.processIdentifier) run=\(self.activeRunID)")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        agentEventLog("TERMINATE pid=\(ProcessInfo.processInfo.processIdentifier)")
        if let m = escapeMonitor {
            NSEvent.removeMonitor(m)
            escapeMonitor = nil
        }
    }

    /// Cursor → Bubble IPC. Explicit user reopen is always permitted.
    @objc private func onShowLastReply(_ note: Notification) {
        if agentHeld || isFixtureBuild { return }
        agentEventLog("IPC showLastReply")
        guard let data = try? Data(contentsOf: agentTaskHistoryURL),
              let entries = try? JSONDecoder().decode([AgentTaskEntry].self, from: data) else {
            agentEventLog("IPC no-history")
            return
        }
        let latest = entries.filter { ($0.isSummary ?? false) == false && !($0.summary ?? "").isEmpty }.last
            ?? entries.last
        guard let entry = latest, let summary = entry.summary, !summary.isEmpty else {
            agentEventLog("IPC empty-summary")
            return
        }
        lastTaskPrompt = entry.prompt ?? lastTaskPrompt
        showGenUICard(title: "SoloDive · Last Reply", summary: summary, preflightRepeat: false, source: .userReopen)
    }

    /// Isolated QA build only (`swiftc -D AGENT_QA`). Not compiled into production.
    /// Drives the real showGenUICard funnel: 100 duplicate consume attempts → one panel.
    #if AGENT_QA
    @objc private func onQADuplicate(_ note: Notification) {
        agentEventLog("QA duplicate-start")
        let id = "qa-\(UUID().uuidString)"
        let text = "QA identical text \(id). Harmless disposable test data."
        for _ in 0..<100 {
            _ = showGenUICard(
                title: "QA · 100 duplicate terminal events",
                summary: text,
                preflightRepeat: false,
                source: .terminal(entryID: id, runID: "qa-dup")
            )
        }
        // Two distinct runs, identical text: both must present (second updates the panel).
        let idA = "qa-a-\(UUID().uuidString)"
        let idB = "qa-b-\(UUID().uuidString)"
        let okA = showGenUICard(
            title: "QA · run A (identical text)",
            summary: text,
            preflightRepeat: false,
            source: .terminal(entryID: idA, runID: "qa-A")
        )
        let okB = showGenUICard(
            title: "QA · run B (identical text)",
            summary: text,
            preflightRepeat: false,
            source: .terminal(entryID: idB, runID: "qa-B")
        )
        agentEventLog("QA duplicate-end presentA=\(okA) presentB=\(okB)")
    }

    /// Isolated fixture tests for TerminalCorrelator. No task_history mutation.
    /// Covers: matching tag, prompt-only, cancelled A during B, identical prompts,
    /// unrelated concurrent result, compaction, stale matching ID.
    @objc private func onQACorrelate(_ note: Notification) {
        agentEventLog("QA correlate-start")
        var pass = 0
        var fail = 0
        func check(_ name: String, _ verdict: TerminalVerdict, _ want: TerminalVerdict) {
            let ok = verdict == want
            if ok { pass += 1 } else { fail += 1 }
            agentEventLog("QA FIX \(name) ok=\(ok) got=\(verdict) want=\(want)")
        }

        // 1. Matching producer tag, new ID → present
        let runID = UUID().uuidString
        let id = RunIdentity.make(runID: runID)
        let corr = TerminalCorrelator(
            identity: id, knownIDs: ["old-1"], startLastID: "old-1", startHadSummary: true)
        let entries = [
            AgentTaskEntry(id: "old-1", isSummary: false, prompt: "old", summary: "old answer"),
            AgentTaskEntry(id: "new-1", isSummary: false, prompt: "\(id.tag) user q", summary: "run answer"),
        ]
        check("match-new", corr.classify(entries), .present(entryID: "new-1", summary: "run answer", prompt: "\(id.tag) user q"))

        // 2. Prompt-only append (no summary) → reject
        let e2 = [AgentTaskEntry(id: "p1", isSummary: false, prompt: "\(id.tag) q", summary: nil)]
        check("prompt-only", corr.classify(e2), .reject(reason: "no-producer-tag"))

        // 3. Cancelled A finishing during B: B looks for B tag, sees only A tag → fail closed
        let idA = RunIdentity.make(runID: "run-A")
        let idB = RunIdentity.make(runID: "run-B")
        let corrB = TerminalCorrelator(
            identity: idB, knownIDs: ["base"], startLastID: "base", startHadSummary: true)
        let lateA = [
            AgentTaskEntry(id: "base", isSummary: false, prompt: "base", summary: "base"),
            AgentTaskEntry(id: "a-done", isSummary: false, prompt: "\(idA.tag) same user words", summary: "A result"),
        ]
        check("A-during-B", corrB.classify(lateA), .reject(reason: "no-producer-tag"))

        // 4. Identical user prompts, each run only accepts its own tag
        let same = "identical user words"
        let both = [
            AgentTaskEntry(id: "a", isSummary: false, prompt: "\(idA.tag) \(same)", summary: "A"),
            AgentTaskEntry(id: "b", isSummary: false, prompt: "\(idB.tag) \(same)", summary: "B"),
        ]
        let corrA = TerminalCorrelator(
            identity: idA, knownIDs: [], startLastID: nil, startHadSummary: false)
        let corrB2 = TerminalCorrelator(
            identity: idB, knownIDs: [], startLastID: nil, startHadSummary: false)
        check("identical-A", corrA.classify(both), .present(entryID: "a", summary: "A", prompt: "\(idA.tag) \(same)"))
        check("identical-B", corrB2.classify(both), .present(entryID: "b", summary: "B", prompt: "\(idB.tag) \(same)"))

        // 5. Unrelated concurrent summary (no tag) → fail closed
        let unrelated = [
            AgentTaskEntry(id: "u1", isSummary: false, prompt: "totally other task", summary: "other"),
        ]
        check("unrelated", corr.classify(unrelated), .reject(reason: "no-producer-tag"))

        // 6. Compaction / isSummary blob → ignored even if it mentions the tag
        let compacted = [
            AgentTaskEntry(id: "sum", isSummary: true, prompt: "summary \(id.tag)", summary: "blob"),
        ]
        check("compaction", corr.classify(compacted), .reject(reason: "no-producer-tag"))

        // 7. Matching tag but ID already known at start → stale
        let stale = [
            AgentTaskEntry(id: "old-1", isSummary: false, prompt: "\(id.tag) old", summary: "old"),
        ]
        check("stale-matching", corr.classify(stale), .reject(reason: "stale-id"))

        // 8. Unfinished start-last gains tag+summary → present
        let unfinishedCorr = TerminalCorrelator(
            identity: id, knownIDs: ["p-start"], startLastID: "p-start", startHadSummary: false)
        let gained = [
            AgentTaskEntry(id: "p-start", isSummary: false, prompt: "\(id.tag) q", summary: "now done"),
        ]
        check("unfinished-gains", unfinishedCorr.classify(gained), .present(entryID: "p-start", summary: "now done", prompt: "\(id.tag) q"))

        // 9. Newer unrelated summary does not hide an older matching terminal
        let hidden = [
            AgentTaskEntry(id: "mine", isSummary: false, prompt: "\(id.tag) q", summary: "mine"),
            AgentTaskEntry(id: "other-new", isSummary: false, prompt: "unrelated", summary: "noise"),
        ]
        check("not-hidden", corr.classify(hidden), .present(entryID: "mine", summary: "mine", prompt: "\(id.tag) q"))

        // Live funnel: real history has no tag for this run → fail closed
        lastTaskPrompt = "qa live \(UUID().uuidString)"
        startThinkingState()
        let live = tryPresentTerminalResultForActiveRun()
        agentEventLog("QA live-funnel presented=\(live) expect=false")
        if live { fail += 1 } else { pass += 1 }
        uiGeneration &+= 1
        abandonActiveRun(reason: "qa-end")
        stopThinkingState(doneLabel: "QA done")
        agentEventLog("QA correlate-end pass=\(pass) fail=\(fail)")
    }
    #endif

    /// Display change / reconfigure / screen wake. Internal so WakeTests can
    /// drive the same selector the notifications use.
    @objc func screensChanged() {
        // All display-change / UI transitions pass through the same funnel as present/dismiss.
        // LANE-WAKE: a display change invalidates in-flight delayed UI work and
        // any frame captured on a screen that may no longer exist.
        uiGeneration &+= 1
        wakeCancelStaleDelayedWork()
        if isThinkingActive {
            // The thinking timer was just cancelled. Do not leave a stuck spinner.
            if waveView != nil, orbButton != nil, islandLabel != nil, visual != nil {
                stopThinkingState(doneLabel: "Display changed")
            } else {
                isThinkingActive = false
            }
            // Keep watching for this run's terminal under the NEW generation so
            // a mid-task display change does not silently drop the result.
            startLingeringTerminalWatch(gen: uiGeneration)
        }
        recenterAfterDisplayChange()
    }

    /// Existing displayChanged recenter path, split so sleep/wake can reuse it
    /// without a second generation bump. Guarded for a not-yet-built panel.
    private func recenterAfterDisplayChange() {
        cardToken = UUID()
        guard panel != nil else { return }
        // Do not assume the old screen still exists. Prefer a screen that is
        // still in NSScreen.screens; never a detached panel.screen.
        let placementScreen = wakeLiveScreen(for: panel)
        if isShowingGenUI, let frame = lastPresentedFrame {
            let m = notchMetrics(for: placementScreen)
            let topAnchorY = m.screenFrame.maxY - (m.hasNotch ? m.notchH + 4 : 12)
            let target = NSRect(
                x: m.screenFrame.midX - frame.width / 2,
                y: topAnchorY - frame.height,
                width: frame.width,
                height: frame.height
            )
            lastPresentedFrame = target
            if morphContainer?.window === panel {
                PillCardContainer.moveWindow(panel, to: target, reduceMotion: reduceMotion)
            } else {
                skydiveCalloutPanel.setFrame(target, display: true)
            }
        }
        if isIslandExpanded {
            expandIsland(focusInput: false)
        } else {
            collapseIsland()
        }
    }

    // MARK: - LANE-WAKE (sprint 7 B) — sleep/wake + display invalidation
    //
    // Additive only. Does not touch stopCurrentTask, manualSubmit, AXConfirm-only
    // submit, correlator, safety hold, VIS onStop/reader wiring, or P0-1 arming.
    // This path never dispatches Agent!, never writes a mid-task instruction,
    // and never replays the last reply on wake.

    /// Cancel delayed UI callbacks that must not fire into a stale screen or
    /// after sleep. Idempotent. Safe before buildPanel().
    func wakeCancelStaleDelayedWork() {
        calloutTypeTimer?.invalidate()
        calloutTypeTimer = nil
        calloutAutoHideWork?.cancel()
        calloutAutoHideWork = nil
        pendingDeliverWork?.cancel()
        pendingDeliverWork = nil
        thinkingTimer?.invalidate()
        thinkingTimer = nil
        lingeringWatchTimer?.invalidate()
        lingeringWatchTimer = nil
        genAutoHideWork?.cancel()
        genAutoHideWork = nil
        islandCollapseWork?.cancel()
        islandCollapseWork = nil
        cornerAutoHideWork?.cancel()
        cornerAutoHideWork = nil
    }

    /// Sleep path. Bumps uiGeneration so late deliver / think / replay work is
    /// stale. Clears the thinking spinner so it cannot survive sleep as a stuck
    /// state. Safety hold, control file, and Agent! are untouched.
    func wakePrepareForSleep() {
        uiGeneration &+= 1
        wakeCancelStaleDelayedWork()
        if isThinkingActive {
            if waveView != nil, orbButton != nil, islandLabel != nil, visual != nil {
                stopThinkingState(doneLabel: "Paused — sleep")
            } else {
                // UI not built (tests / held startup). Still kill the spinner state.
                isThinkingActive = false
            }
        }
    }

    /// Wake path. Bumps again so nothing scheduled before sleep is still live.
    /// Recenters a still-presented card/pill via the existing displayChanged
    /// path. Does not resubmit, speak, or reopen the last reply.
    func wakePrepareForWake() {
        uiGeneration &+= 1
        wakeCancelStaleDelayedWork()
        recenterAfterDisplayChange()
    }

    /// A live NSScreen for placement, or nil when none is attached.
    /// Never returns a screen that is no longer in NSScreen.screens.
    func wakeLiveScreen(for window: NSWindow?) -> NSScreen? {
        guard !NSScreen.screens.isEmpty else { return nil }
        if let s = window?.screen, NSScreen.screens.contains(where: { $0 === s }) {
            return s
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    @objc private func handleWillSleep(_ note: Notification) {
        agentEventLog("SLEEP willSleep gen=\(uiGeneration)")
        wakePrepareForSleep()
    }

    @objc private func handleDidWake(_ note: Notification) {
        agentEventLog("WAKE didWake gen=\(uiGeneration)")
        wakePrepareForWake()
    }

    // WakeTests observation / injection. Not a production API.
    // Same slots the production code uses so cancellation is observable.
    var wakeUIGeneration: Int { uiGeneration }
    var wakeIsThinkingActive: Bool {
        get { isThinkingActive }
        set { isThinkingActive = newValue }
    }
    var wakeActiveRunID: String { activeRunID }
    var wakePendingDeliver: DispatchWorkItem? { pendingDeliverWork }
    var wakeCalloutAutoHide: DispatchWorkItem? { calloutAutoHideWork }
    var wakeThinkingTimer: Timer? { thinkingTimer }
    var wakeCalloutTypeTimer: Timer? { calloutTypeTimer }
    func wakeInjectPendingDeliver(_ work: DispatchWorkItem?) { pendingDeliverWork = work }
    func wakeInjectCalloutAutoHide(_ work: DispatchWorkItem?) { calloutAutoHideWork = work }
    func wakeInjectThinkingTimer(_ t: Timer?) { thinkingTimer = t }
    func wakeInjectCalloutTypeTimer(_ t: Timer?) { calloutTypeTimer = t }

    private func notchMetrics(for screen: NSScreen?) -> (hasNotch: Bool, notchW: CGFloat, notchH: CGFloat, screenFrame: NSRect) {
        let scr = screen ?? NSScreen.main ?? NSScreen.screens.first
        let sf = scr?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if let s = scr, s.safeAreaInsets.top > 0 {
            let topH = max(34, s.safeAreaInsets.top)
            var nw: CGFloat = 196
            if let left = s.auxiliaryTopLeftArea, let right = s.auxiliaryTopRightArea {
                let gap = right.minX - left.maxX
                if gap > 80 && gap < 340 { nw = gap }
            }
            return (true, nw, topH, sf)
        }
        return (false, 0, 0, sf)
    }

    private func applyNotchAppearance(cornerRadius: CGFloat, hasNotch: Bool) {
        visual.layer?.cornerRadius = cornerRadius
        if hasNotch {
            visual.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            visual.layer?.backgroundColor = NSColor(calibratedRed: 0.02, green: 0.025, blue: 0.035, alpha: 0.96).cgColor
            visual.layer?.borderWidth = 0.8
            visual.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        } else {
            visual.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            visual.layer?.backgroundColor = NSColor(calibratedRed: 0.04, green: 0.06, blue: 0.10, alpha: 0.72).cgColor
            visual.layer?.borderWidth = 0.9
            visual.layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
        }
    }

    private func buildPanel() {
        let m = notchMetrics(for: NSScreen.main)
        let w: CGFloat = m.hasNotch ? 500 : expandedSize.width
        let h: CGFloat = m.hasNotch ? (m.notchH + 54) : expandedSize.height
        let topGap: CGFloat = m.hasNotch ? 0 : 6
        let origin = NSPoint(x: m.screenFrame.midX - w / 2, y: m.screenFrame.maxY - h - topGap)
        panel = FloatingPanel(
            contentRect: NSRect(origin: origin, size: NSSize(width: w, height: h)),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = false

        visual = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        visual.autoresizingMask = [.width, .height]
        visual.material = .hudWindow
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.appearance = NSAppearance(named: .darkAqua)
        visual.wantsLayer = true
        visual.layer?.masksToBounds = true
        applyNotchAppearance(cornerRadius: m.hasNotch ? 22 : h / 2, hasNotch: m.hasNotch)

        orbButton = NSButton(frame: NSRect(x: 12, y: 10, width: 36, height: 36))
        orbButton.title = ""
        orbButton.bezelStyle = .rounded
        orbButton.isBordered = false
        orbButton.wantsLayer = true
        orbButton.layer?.cornerRadius = 18
        orbButton.layer?.backgroundColor = NSColor(calibratedRed: 0.18, green: 0.52, blue: 1.0, alpha: 0.92).cgColor
        orbButton.target = self
        orbButton.action = #selector(toggleVoice)
        orbButton.toolTip = "Click or press ⌥M to talk (say \"stop\" to end)"

        waveView = VoiceWaveView(frame: NSRect(x: 4, y: 4, width: 28, height: 28))
        orbButton.addSubview(waveView)

        leftWingLabel = NSTextField(labelWithString: "Agent!")
        leftWingLabel.frame = NSRect(x: 42, y: 9, width: 64, height: 18)
        leftWingLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        leftWingLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        leftWingLabel.alphaValue = 0.0

        islandLabel = NSTextField(labelWithString: "⌥Space")
        islandLabel.frame = NSRect(x: 38, y: 9, width: 206, height: 18)
        islandLabel.font = .systemFont(ofSize: 12.0, weight: .medium)
        islandLabel.textColor = NSColor.white.withAlphaComponent(0.78)
        islandLabel.alphaValue = 0.0

        input = NSTextField(frame: NSRect(x: 58, y: 13, width: w - 110, height: 28))
        input.placeholderString = "Ask SoloDive…"
        input.isBordered = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.font = .systemFont(ofSize: 15.5)
        input.textColor = .white
        input.delegate = self

        visualButton = NSButton(frame: NSRect(x: w - 108, y: 15, width: 60, height: 26))
        visualButton.bezelStyle = .rounded
        visualButton.isBordered = false
        visualButton.wantsLayer = true
        visualButton.layer?.cornerRadius = 13
        visualButton.target = self
        visualButton.action = #selector(toggleVisualMode)
        visualButton.toolTip = "Visual Mode: ON = visible desktop Agent!, OFF = background browser"
        updateVisualButtonUI()

        gearButton = NSButton(frame: NSRect(x: w - 42, y: 13, width: 30, height: 30))
        gearButton.bezelStyle = .rounded
        gearButton.isBordered = false
        gearButton.wantsLayer = true
        gearButton.layer?.cornerRadius = 15
        gearButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        gearButton.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "Settings")
        gearButton.contentTintColor = NSColor.white.withAlphaComponent(0.78)
        gearButton.target = self
        gearButton.action = #selector(openSettings)
        gearButton.toolTip = "Settings (Z.ai / Agnes / Ollama)"

        visual.addSubview(orbButton)
        visual.addSubview(leftWingLabel)
        visual.addSubview(islandLabel)
        visual.addSubview(input)
        visual.addSubview(visualButton)
        visual.addSubview(gearButton)

        genContainer = NSView(frame: NSRect(x: 16, y: 10, width: genExpandedSize.width - 32, height: 120))
        genContainer.alphaValue = 0.0
        genContainer.isHidden = true

        genSummaryLabel = NSTextField(labelWithString: "")
        genSummaryLabel.frame = NSRect(x: 0, y: 88, width: genExpandedSize.width - 32, height: 22)
        genSummaryLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        genSummaryLabel.textColor = .white
        genSummaryLabel.lineBreakMode = .byTruncatingTail
        genSummaryLabel.usesSingleLineMode = true

        genBulletsStack = NSStackView(frame: NSRect(x: 0, y: 40, width: genExpandedSize.width - 32, height: 42))
        genBulletsStack.orientation = .vertical
        genBulletsStack.alignment = .leading
        genBulletsStack.spacing = 4

        genButtonsStack = NSStackView(frame: NSRect(x: 0, y: 4, width: genExpandedSize.width - 32, height: 30))
        genButtonsStack.orientation = .horizontal
        genButtonsStack.spacing = 10
        genButtonsStack.alignment = .centerY

        genContainer.addSubview(genSummaryLabel)
        genContainer.addSubview(genBulletsStack)
        genContainer.addSubview(genButtonsStack)
        visual.addSubview(genContainer)

        todoContainer = NSView(frame: NSRect(x: 16, y: 10, width: 428, height: 96))
        todoContainer.alphaValue = 0.0
        todoContainer.isHidden = true

        todoStack = NSStackView(frame: NSRect(x: 0, y: 0, width: 428, height: 96))
        todoStack.orientation = .vertical
        todoStack.alignment = .leading
        todoStack.spacing = 5
        todoStack.autoresizingMask = [.width, .height]
        todoContainer.addSubview(todoStack)
        visual.addSubview(todoContainer)

        panel.contentView = visual

        let area = NSTrackingArea(
            rect: visual.bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        visual.addTrackingArea(area)
        islandTrackingArea = area
        isIslandExpanded = true
    }

    @objc func mouseEntered(_ event: NSEvent) {
        islandCollapseWork?.cancel()
        if isThinkingActive {
            if !isTodoRolledDown {
                rollDownTodoList()
            }
        } else if !isIslandExpanded {
            expandIsland(focusInput: false)
        }
    }

    @objc func mouseExited(_ event: NSEvent) {
        if isTodoRolledDown {
            scheduleIslandCollapse(delay: 0.45)
            return
        }
        guard !isListening, !isShowingGenUI, input.stringValue.isEmpty else { return }
        scheduleIslandCollapse(delay: 0.75)
    }

    private func scheduleIslandCollapse(delay: TimeInterval) {
        islandCollapseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isListening, !self.isShowingGenUI else { return }
            if !self.isTodoRolledDown && !self.input.stringValue.isEmpty { return }
            self.collapseIsland()
        }
        islandCollapseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func rebuildTodoRows() {
        todoStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let items = currentTodos.isEmpty ? [TodoItem(text: "Preparing task plan…", done: false)] : currentTodos
        var foundActive = false
        for item in items.prefix(6) {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 8
            row.alignment = .centerY

            let iconView = NSImageView()
            iconView.translatesAutoresizingMaskIntoConstraints = false
            iconView.widthAnchor.constraint(equalToConstant: 14).isActive = true
            iconView.heightAnchor.constraint(equalToConstant: 14).isActive = true

            let label = NSTextField(labelWithString: item.text)
            label.font = .systemFont(ofSize: 12.0, weight: item.done ? .regular : .medium)
            label.lineBreakMode = .byTruncatingTail

            if item.done {
                iconView.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Done")
                iconView.contentTintColor = NSColor.systemGreen
                label.textColor = NSColor.white.withAlphaComponent(0.60)
            } else if !foundActive {
                foundActive = true
                iconView.image = NSImage(systemSymbolName: "circle.inset.filled", accessibilityDescription: "In Progress")
                iconView.contentTintColor = NSColor.systemCyan
                label.textColor = NSColor.white.withAlphaComponent(0.95)
            } else {
                iconView.image = NSImage(systemSymbolName: "circle", accessibilityDescription: "Pending")
                iconView.contentTintColor = NSColor.white.withAlphaComponent(0.35)
                label.textColor = NSColor.white.withAlphaComponent(0.50)
            }

            row.addArrangedSubview(iconView)
            row.addArrangedSubview(label)
            todoStack.addArrangedSubview(row)
        }
    }

    private func rollDownTodoList() {
        guard isThinkingActive else { return }
        islandCollapseWork?.cancel()
        isTodoRolledDown = true
        isIslandExpanded = true
        isShowingGenUI = false
        genContainer.isHidden = true
        todoContainer.isHidden = false
        rebuildTodoRows()

        let rows = max(2, min(6, currentTodos.count))
        let listH = CGFloat(rows) * 21.0 + 10.0
        let m = notchMetrics(for: panel.screen ?? NSScreen.main)
        let targetW: CGFloat = 460
        let targetH: CGFloat = (m.hasNotch ? m.notchH + 34 : 52) + listH
        let topGap: CGFloat = m.hasNotch ? 0 : 6
        let targetFrame = NSRect(
            x: m.screenFrame.midX - targetW / 2,
            y: m.screenFrame.maxY - targetH - topGap,
            width: targetW,
            height: targetH
        )
        let headerY: CGFloat = m.hasNotch ? (targetH - m.notchH - 30) : (targetH - 42)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.34
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 1.05, 0.30, 1.0)
            panel.animator().setFrame(targetFrame, display: true)
            orbButton.animator().frame = NSRect(x: 14, y: headerY, width: 28, height: 28)
            orbButton.layer?.cornerRadius = 14
            waveView.animator().frame = NSRect(x: 2, y: 2, width: 24, height: 24)
            input.animator().alphaValue = 0.0
            visualButton.animator().alphaValue = 0.0
            gearButton.animator().alphaValue = 0.0
            leftWingLabel.animator().alphaValue = 0.0
            islandLabel.alignment = .left
            islandLabel.animator().frame = NSRect(x: 50, y: headerY + 5, width: targetW - 70, height: 18)
            islandLabel.stringValue = "To Do Roller  ·  Live Progress"
            islandLabel.animator().alphaValue = 1.0
            todoContainer.animator().frame = NSRect(x: 18, y: 10, width: targetW - 36, height: listH)
            todoContainer.animator().alphaValue = 1.0
        }
        applyNotchAppearance(cornerRadius: 20, hasNotch: m.hasNotch)
        panel.invalidateShadow()
    }

    private func expandIsland(focusInput: Bool) {
        islandCollapseWork?.cancel()
        genAutoHideWork?.cancel()
        isShowingGenUI = false
        isTodoRolledDown = false
        isIslandExpanded = true
        genContainer.isHidden = true
        genContainer.alphaValue = 0.0
        todoContainer.isHidden = true
        todoContainer.alphaValue = 0.0

        let m = notchMetrics(for: panel.screen ?? NSScreen.main)
        let targetW: CGFloat = m.hasNotch ? 500 : expandedSize.width
        let targetH: CGFloat = m.hasNotch ? (m.notchH + 54) : expandedSize.height
        let topGap: CGFloat = m.hasNotch ? 0 : 6
        let targetFrame = NSRect(
            x: m.screenFrame.midX - targetW / 2,
            y: m.screenFrame.maxY - targetH - topGap,
            width: targetW,
            height: targetH
        )

        panel.makeKeyAndOrderFront(nil)
        if focusInput {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeFirstResponder(input)
        }

        let rowY: CGFloat = 10
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.40
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 1.05, 0.30, 1.0)
            panel.animator().setFrame(targetFrame, display: true)
            orbButton.animator().frame = NSRect(x: 12, y: rowY, width: 38, height: 38)
            orbButton.layer?.cornerRadius = 19
            waveView.animator().frame = NSRect(x: 4, y: 4, width: 30, height: 30)
            input.animator().frame = NSRect(x: 60, y: rowY + 5, width: targetW - 176, height: 28)
            input.animator().alphaValue = 1.0
            visualButton.animator().frame = NSRect(x: targetW - 110, y: rowY + 6, width: 60, height: 26)
            visualButton.animator().alphaValue = 1.0
            gearButton.animator().frame = NSRect(x: targetW - 44, y: rowY + 4, width: 30, height: 30)
            gearButton.animator().alphaValue = 1.0
            leftWingLabel.animator().alphaValue = 0.0
            islandLabel.animator().alphaValue = 0.0
        }
        applyNotchAppearance(cornerRadius: m.hasNotch ? 22 : targetH / 2, hasNotch: m.hasNotch)
        panel.invalidateShadow()
    }

    private struct HistorySnapshot {
        let ids: Set<String>
        let lastID: String?
        let lastHadSummary: Bool
    }

    private func loadHistorySnapshot() -> HistorySnapshot {
        guard let data = try? Data(contentsOf: agentTaskHistoryURL),
              let entries = try? JSONDecoder().decode([AgentTaskEntry].self, from: data) else {
            return HistorySnapshot(ids: [], lastID: nil, lastHadSummary: false)
        }
        let ids = Set(entries.map(\.id))
        return HistorySnapshot(ids: ids, lastID: entries.last?.id, lastHadSummary: !(entries.last?.summary ?? "").isEmpty)
    }

    private func normPrompt(_ s: String) -> String {
        s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    private func abandonActiveRun(reason: String) {
        guard !activeRunID.isEmpty else { return }
        if let id = activeIdentity {
            abandonedTags.insert(id.tag)
            if abandonedTags.count > 16 {
                abandonedTags.remove(abandonedTags.first!)
            }
        }
        agentEventLog("RUN abandon run=\(activeRunID) reason=\(reason)")
        activeRunID = ""
        activeIdentity = nil
        activeRunKnownIDs = []
        lingeringWatchTimer?.invalidate()
        lingeringWatchTimer = nil
    }

    private func startThinkingState() {
        thinkingTimer?.invalidate()
        lingeringWatchTimer?.invalidate()
        lingeringWatchTimer = nil
        abandonActiveRun(reason: "superseded")
        isThinkingActive = true
        thinkingStartedAt = Date()
        thoughtIndex = 0
        uiGeneration &+= 1
        let gen = uiGeneration
        activeRunID = UUID().uuidString
        activeIdentity = RunIdentity.make(runID: activeRunID)
        activeIsSpawnedWeb = false
        let snap = loadHistorySnapshot()
        activeRunKnownIDs = snap.ids
        activeRunStartEntryID = snap.lastID
        activeRunStartHadSummary = snap.lastHadSummary
        if let attrs = try? FileManager.default.attributesOfItem(atPath: agentTaskHistoryURL.path),
           let mod = attrs[.modificationDate] as? Date {
            thinkingTaskModDate = mod
        } else {
            thinkingTaskModDate = nil
        }
        agentEventLog("RUN start run=\(activeRunID) gen=\(gen) lastID=\(snap.lastID ?? "nil") hadSummary=\(snap.lastHadSummary) known=\(snap.ids.count) tag=\(activeIdentity?.tag ?? "?")")
        reducePresentation(&presVM, .startRun(id: activeRunID, prompt: lastTaskPrompt))

        waveView.setThinking(true)
        orbButton.layer?.backgroundColor = NSColor(calibratedRed: 0.04, green: 0.10, blue: 0.22, alpha: 1.0).cgColor
        visual.layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.58).cgColor
        islandLabel.stringValue = gentleThoughts[0]

        currentTodos = [
            TodoItem(text: "Analyze task & context", done: true),
            TodoItem(text: "Build execution plan", done: false),
            TodoItem(text: "Run actions in target", done: false),
            TodoItem(text: "Verify & summarize", done: false)
        ]
        isPausedState = false
        writeControlFile(paused: false, stop: false)
        showCornerTodoHUD()

        thinkingTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] t in
            guard let self, self.uiGeneration == gen else {
                t.invalidate()
                return
            }
            let elapsed = Date().timeIntervalSince(self.thinkingStartedAt)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: self.agentTaskHistoryURL.path),
               let mod = attrs[.modificationDate] as? Date,
               mod != self.thinkingTaskModDate {
                self.thinkingTaskModDate = mod
                // A prompt-only append is not a terminal result. Only a NEW summary presents.
                if self.tryPresentTerminalResultForActiveRun() {
                    self.currentTodos = self.currentTodos.map { TodoItem(text: $0.text, done: true) }
                    if self.isTodoRolledDown { self.rebuildTodoRows() }
                    self.refreshCornerTodoRows()
                    self.stopThinkingState(doneLabel: "Done ✓")
                    self.scheduleHideCornerHUD(delay: 4.0)
                    return
                }
            }
            if elapsed > 60.0 {
                // UI thinking ends; the run stays alive so a late terminal can still present.
                stopThinkingState(doneLabel: "Agent!  ·  ⌥Space")
                self.scheduleHideCornerHUD(delay: 2.0)
                self.startLingeringTerminalWatch(gen: gen)
                return
            }
            if self.isPausedState {
                if !self.isTodoRolledDown { self.islandLabel.stringValue = "Paused" }
                return
            }
            if let sData = try? Data(contentsOf: self.skydiveStatusURL),
               let obj = try? JSONSerialization.jsonObject(with: sData) as? [String: Any],
               let ts = obj["ts"] as? Double,
               (ts / 1000.0) > self.thinkingStartedAt.timeIntervalSince1970 {
                if let rawTodos = obj["todos"] as? [[String: Any]], !rawTodos.isEmpty {
                    self.currentTodos = rawTodos.map {
                        TodoItem(text: ($0["text"] as? String) ?? "", done: ($0["done"] as? Bool) ?? false)
                    }
                    if self.isTodoRolledDown { self.rebuildTodoRows() }
                    self.refreshCornerTodoRows()
                }
                if let thought = obj["thought"] as? String, !thought.isEmpty, !self.isTodoRolledDown {
                    let shortThought = thought.replacingOccurrences(of: "Agent! · ", with: "").replacingOccurrences(of: "SoloDive · ", with: "")
                    self.islandLabel.stringValue = shortThought.count > 22 ? String(shortThought.prefix(20)) + "…" : shortThought
                }
                return
            }
            let doneCount = min(3, max(1, Int(elapsed / 3.0) + 1))
            for i in 0..<self.currentTodos.count {
                self.currentTodos[i].done = (i < doneCount)
            }
            if self.isTodoRolledDown { self.rebuildTodoRows() }
            self.refreshCornerTodoRows()
            let nextIdx = Int(elapsed / 2.4) % self.gentleThoughts.count
            if nextIdx != self.thoughtIndex && !self.isTodoRolledDown {
                self.thoughtIndex = nextIdx
                self.islandLabel.stringValue = self.gentleThoughts[nextIdx]
            }
        }
    }

    private func stopThinkingState(doneLabel: String, sticky: Bool = false) {
        thinkingTimer?.invalidate()
        thinkingTimer = nil
        isThinkingActive = false
        waveView.setThinking(false)
        orbButton.layer?.backgroundColor = NSColor(calibratedRed: 0.14, green: 0.42, blue: 0.98, alpha: 0.95).cgColor
        visual.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        islandLabel.stringValue = doneLabel
        if sticky { return }
        if doneLabel != "Agent!  ·  ⌥Space" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
                guard let self, !self.isThinkingActive, !self.isShowingGenUI, !self.isTodoRolledDown else { return }
                self.islandLabel.stringValue = "⌥Space"
            }
        }
    }

    private func makePillButton(title: String, primary: Bool, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.isBordered = false
        btn.wantsLayer = true
        btn.font = .systemFont(ofSize: 12.5, weight: primary ? .bold : .medium)
        btn.contentTintColor = primary ? .black : .white
        if primary {
            btn.layer?.backgroundColor = NSColor(calibratedRed: 0.0, green: 0.83, blue: 1.0, alpha: 1.0).cgColor
            btn.layer?.cornerRadius = 15
        } else {
            btn.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
            btn.layer?.borderWidth = 1.0
            btn.layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
            btn.layer?.cornerRadius = 15
        }
        btn.attributedTitle = NSAttributedString(
            string: "  \(title)  ",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: primary ? .bold : .medium),
                .foregroundColor: primary ? NSColor.black : NSColor.white
            ]
        )
        btn.sizeToFit()
        btn.heightAnchor.constraint(equalToConstant: 30).isActive = true
        return btn
    }

    private func findRecentMatchingTask(for prompt: String) -> AgentTaskEntry? {
        let norm = { (s: String) in s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ") }
        let target = norm(prompt)
        guard target.count >= 6,
              let data = try? Data(contentsOf: agentTaskHistoryURL),
              let entries = try? JSONDecoder().decode([AgentTaskEntry].self, from: data) else { return nil }
        return entries.reversed().first {
            ($0.isSummary ?? false) == false && !($0.summary ?? "").isEmpty && norm($0.prompt ?? "") == target
        }
    }

    private func formatCleanReply(_ raw: String) -> (headline: String, bullets: [String]) {
        let clean = raw
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "### ", with: "")
            .replacingOccurrences(of: "## ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let rawLines = clean
            .components(separatedBy: CharacterSet.newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var parts: [String] = []
        if rawLines.count >= 2 {
            parts = rawLines.map { line in
                line.replacingOccurrences(of: #"^(\d+[\)\.]|[-•*])\s+"#, with: "", options: .regularExpression)
            }
        } else {
            parts = clean
                .components(separatedBy: ". ")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        let headline = parts.first ?? clean
        let bullets = Array(parts.dropFirst().prefix(3))
        return (headline, bullets)
    }

    private func makeGenBulletRow(_ text: String, width: CGFloat) -> NSView {
        let row = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 22))
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
        row.heightAnchor.constraint(equalToConstant: 22).isActive = true
        row.wantsLayer = true
        row.layer?.cornerRadius = 6
        row.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor

        let dot = NSView(frame: NSRect(x: 8, y: 8, width: 6, height: 6))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.backgroundColor = NSColor(calibratedRed: 0.0, green: 0.85, blue: 1.0, alpha: 0.90).cgColor
        row.addSubview(dot)

        let lbl = NSTextField(labelWithString: text)
        lbl.frame = NSRect(x: 20, y: 3, width: width - 28, height: 16)
        lbl.font = .systemFont(ofSize: 11.5, weight: .medium)
        lbl.textColor = NSColor.white.withAlphaComponent(0.86)
        lbl.lineBreakMode = .byTruncatingTail
        lbl.usesSingleLineMode = true
        row.addSubview(lbl)
        return row
    }

    private func buildRichCalloutAttributedString(_ raw: String) -> NSAttributedString {
        var sanitized = raw.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\\"", with: "\"")
        if sanitized.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{"),
           let range = sanitized.range(of: #""summary"\s*:\s*""#, options: .regularExpression) {
            sanitized = String(sanitized[range.upperBound...])
            if sanitized.hasSuffix("\"}") { sanitized = String(sanitized.dropLast(2)) }
            else if sanitized.hasSuffix("\"") { sanitized = String(sanitized.dropLast(1)) }
        }
        let out = NSMutableAttributedString()
        let basePara = NSMutableParagraphStyle()
        basePara.lineSpacing = 3.5
        basePara.paragraphSpacing = 5.0

        let headFont = NSFont.systemFont(ofSize: 14.5, weight: .bold)
        let bodyFont = NSFont.systemFont(ofSize: 13.0, weight: .regular)
        let boldFont = NSFont.systemFont(ofSize: 13.0, weight: .semibold)
        let cyanColor = NSColor(calibratedRed: 0.35, green: 0.88, blue: 1.0, alpha: 1.0)

        let lines = sanitized.components(separatedBy: CharacterSet.newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // Skip raw markdown dividers & table separator rows (---, |---|---|)
            if trimmed == "---" || trimmed == "***" || trimmed.range(of: #"^\|?[\s:\-\|]+\|?$"#, options: .regularExpression) != nil {
                continue
            }
            if trimmed.isEmpty { continue }

            // Headings (#, ##, ###)
            if trimmed.hasPrefix("#") {
                let heading = trimmed.replacingOccurrences(of: #"^#+\s*"#, with: "", options: .regularExpression)
                out.append(NSAttributedString(string: heading + "\n", attributes: [
                    .font: headFont, .foregroundColor: NSColor.white, .paragraphStyle: basePara
                ]))
                continue
            }

            // Markdown table row (| a | b |) -> clean bullet
            var formatted = trimmed
            if formatted.hasPrefix("|") && formatted.hasSuffix("|") {
                let cols = formatted.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if cols.count >= 2 && cols[0].lowercased() == "site" && cols[1].lowercased() == "url" { continue }
                formatted = "• " + cols.joined(separator: ": ")
            } else if formatted.hasPrefix("- ") || formatted.hasPrefix("* ") {
                formatted = "• " + String(formatted.dropFirst(2))
            }

            // Render **bold** inline cleanly without raw asterisks
            let cleanLine = formatted.replacingOccurrences(of: "`", with: "")
            let parts = cleanLine.components(separatedBy: "**")
            let lineAttr = NSMutableAttributedString()
            for (idx, part) in parts.enumerated() where !part.isEmpty {
                let isBold = (idx % 2 == 1)
                let color = part.contains("http://") || part.contains("https://") ? cyanColor : NSColor.white.withAlphaComponent(isBold ? 0.98 : 0.88)
                lineAttr.append(NSAttributedString(string: part, attributes: [
                    .font: isBold ? boldFont : bodyFont,
                    .foregroundColor: color,
                    .paragraphStyle: basePara
                ]))
            }
            lineAttr.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: basePara]))
            out.append(lineAttr)
        }
        return out
    }

    /// Single presentation funnel. Every completion, preflight, screen reply and
    /// user reopen must pass through here. Duplicate terminal result IDs are ignored.
    /// If a card is already visible, a new result updates that same NSPanel.
    @discardableResult
    func showGenUICard(title: String, summary: String, preflightRepeat: Bool, source: CompletionSource) -> Bool {
        // Consume first: a duplicate must not cancel the already-visible card's timers.
        let resultID: String
        let runID: String
        switch source {
        case .terminal(let entryID, let run):
            resultID = entryID
            runID = run
            guard resultLedger.consume(entryID) else {
                agentEventLog("DEDUPE ignore terminal \(entryID)")
                return false
            }
        case .screenReply:
            // Same run cannot present the screen reply twice; a new run gets a new ID.
            resultID = "screen-\(activeRunID.isEmpty ? UUID().uuidString : activeRunID)"
            runID = activeRunID
            guard resultLedger.consume(resultID) else {
                agentEventLog("DEDUPE ignore screen \(resultID)")
                return false
            }
        case .preflight:
            resultID = "preflight-\(UUID().uuidString)"
            runID = "preflight"
        case .userReopen:
            resultID = "reopen-\(UUID().uuidString)"
            runID = "reopen"
        }

        // Only a presenting call may rotate the token / cancel stale hide+typing jobs.
        cardToken = UUID()
        followUpConsumedToken = nil
        calloutTypeTimer?.invalidate()
        calloutTypeTimer = nil
        calloutAutoHideWork?.cancel()
        calloutAutoHideWork = nil

        cornerTodoPanel.orderOut(nil)
        lastTaskSummary = summary
        // P1-5: fixture cards are Accept/Dismiss only. Production keeps Fresh/FollowUp/Copy.
        presVM.fixture = isFixtureBuild

        // P0-1: the reducer's armedRunID is Bubble's run UUID (startRun). Feeding
        // resultID (Agent! history id / reopen-UUID / preflight-UUID / screen-id)
        // always hit not-armed and left a Working/Stop card. Ledger dedupe already
        // consumed resultID above. Present with the armed run, or without arming.
        switch source {
        case .terminal:
            reducePresentation(&presVM, .terminal(id: runID, title: title, summary: summary))
        case .userReopen, .preflight, .screenReply:
            reducePresentation(&presVM, .presentNow(title: title, summary: summary))
        }

        let readerExpanded = presVM.readerExpanded
        let cardW: CGFloat = cardWidth(for: summary, expanded: readerExpanded)
        let cardH: CGFloat = cardHeight(for: summary, expanded: readerExpanded, width: cardW)
        let rich = buildRichCalloutAttributedString(summary)
        // Height is intrinsic from cardHeight(for:expanded:width:). No forced 420×160.

        // No fake typewriter. CompletionCardView paints the full summary.

        // Concise Skydive-style spoken lead-in (first sentence only, echo-suppressed)
        if !preflightRepeat && cfg.speakReplies && !isFixtureBuild {
            let firstSentence = rich.string
                .components(separatedBy: CharacterSet(charactersIn: ".\n"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? ""
            if !firstSentence.isEmpty {
                let spoken = firstSentence.count > 130 ? String(firstSentence.prefix(130)) : firstSentence
                speak(spoken, rearm: false)
            }
        }

        let m = notchMetrics(for: panel.screen ?? NSScreen.main)
        let topAnchorY = m.screenFrame.maxY - (m.hasNotch ? m.notchH + 4 : 12)
        let frame = NSRect(x: m.screenFrame.midX - cardW / 2, y: topAnchorY - cardH, width: cardW, height: cardH)
        lastPresentedFrame = frame
        // One coordinated surface: keep `panel` visible; do not order it out in
        // favor of skydiveCalloutPanel. Correlator/dedupe above is unchanged.
        if !isShowingGenUI {
            // First present: remember whether the island was actually up.
            // A second card while already showing must not mark the island visible.
            wasIslandVisible = panel.isVisible
        }
        isShowingGenUI = true
        if escapeMonitor == nil {
            // Local Escape-to-dismiss on the card we own. Not a global click/keyboard test.
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isShowingGenUI, event.keyCode == 53 else { return event }
                self.dismissCallout()
                return nil
            }
        }
        agentEventLog("PRESENT \(resultID) run=\(runID) gen-tokens-ok")
        // SoloDive paint: actual CompletionCardView on the existing panel.
        // Set final content view and valid focus BEFORE presenting.
        // Production keeps Copy / Fresh / Follow Up. Fixture is Accept/Dismiss only.
        let card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: cardW, height: cardH))
        card.cardToken = cardToken
        let darkNow = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .aqua
        if presVM.dark != darkNow {
            reducePresentation(&presVM, .appearance(dark: darkNow))
        }
        card.apply(presVM)
        card.applyFollowUp(presVM)
        card.onAccept = { [weak self] in self?.genAccept() }
        card.onDismiss = { [weak self] in self?.genAccept() }
        card.onCopy = { [weak self] in self?.genCopy() }
        card.onFresh = { [weak self] in self?.genRunAgainFresh() }
        if !isFixtureBuild {
            // P1-1: deliver the typed follow-up; do not drop it on the floor.
            card.onFollowUp = { [weak self] text in self?.genFollowUp(with: text) }
        }
        // VIS: Stop is the real cancel. Expand is the reader, not the island.
        card.onStop = { [weak self] in self?.stopCurrentTask() }
        card.onExpand = { [weak self, weak card] in
            guard let self, let card else { return }
            let expand = !self.presVM.readerExpanded
            reducePresentation(&self.presVM, .expandReader(expand))
            card.apply(self.presVM)
        }
        currentCard = card
        // SoloDive one-surface morph: CompletionCardView on the existing island panel.
        presentCardOnSinglePanel(card, frame: frame)
        // Legacy two-panel path stays built but hidden (reversible).
        skydiveCalloutPanel.orderOut(nil)

        let hideToken = cardToken
        let hideWork = DispatchWorkItem { [weak self] in
            guard let self, self.isShowingGenUI, self.cardToken == hideToken else { return }
            // P1-4: gate on the live follow-up field, not the orphaned calloutInputField.
            guard self.currentCard?.followUp.stringValue.isEmpty ?? true else { return }
            self.dismissCallout()
        }
        calloutAutoHideWork = hideWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 90.0, execute: hideWork)
        return true
    }

    /// UI-only one-surface present. Installs PillCardContainer on the existing
    /// island `panel` (no second overlapping NSPanel). Reversible: dismiss
    /// restores `visual` and the prior island frame via collapseIsland().
    private func presentCardOnSinglePanel(_ card: CompletionCardView, frame: NSRect) {
        let container: PillCardContainer
        if let c = morphContainer, c.window === panel {
            container = c
        } else {
            container = PillCardContainer(frame: NSRect(origin: .zero, size: frame.size))
            morphContainer = container
            container.onEscape = { [weak self] in self?.dismissCallout() }
            // VIS: Stop is the real cancel. Reader expand is not the island.
            container.onStopRequest = { [weak self] in self?.stopCurrentTask() }
            container.onExpandReader = { [weak self] in
                guard let self else { return }
                let expand = !self.presVM.readerExpanded
                reducePresentation(&self.presVM, .expandReader(expand))
            }
            container.onCollapseReader = { [weak self] in
                guard let self else { return }
                reducePresentation(&self.presVM, .expandReader(false))
            }
        }
        container.adoptCard(card)
        container.frame = NSRect(origin: .zero, size: frame.size)
        applyPresentationAppearance()
        container.apply(presVM)
        panel.contentView = container
        PillCardContainer.moveWindow(panel, to: frame, reduceMotion: reduceMotion)
        panel.invalidateShadow()
        panel.makeFirstResponder(card.preferredFirstResponder ?? card.followUp)
        panel.orderFrontRegardless()
        agentEventLog("MORPH present card w=\(Int(frame.width)) h=\(Int(frame.height)) rm=\(reduceMotion)")
    }

    /// Returns true if the one-surface morph was active. Island is restored only
    /// if it was visible when the card was presented (P1-2).
    @discardableResult
    private func collapseSinglePanelToPill() -> Bool {
        guard let c = morphContainer, c.window === panel else { return false }
        morphContainer = nil
        currentCard = nil
        if panel.contentView !== visual {
            panel.contentView = visual
        }
        if wasIslandVisible {
            if !isFixtureBuild {
                collapseIsland()
            }
        } else {
            // Card was opened over a hidden island (e.g. IPC showLastReply). Do not
            // surprise the user with an island they did not ask for.
            panel.orderOut(nil)
        }
        agentEventLog("MORPH collapse islandWasVisible=\(wasIslandVisible)")
        return true
    }

    private func applyPresentationAppearance() {
        let darkNow = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .aqua
        if presVM.dark != darkNow {
            reducePresentation(&presVM, .appearance(dark: darkNow))
        }
    }

    private func dismissCallout() {
        cardToken = UUID()
        calloutTypeTimer?.invalidate()
        calloutTypeTimer = nil
        isShowingGenUI = false
        calloutAutoHideWork?.cancel()
        let restoredIsland = collapseSinglePanelToPill()
        skydiveCalloutPanel.orderOut(nil)
        // P1-2: do not orderFront the island after every card. Restore only if it
        // was visible when the card came up (or if the legacy two-panel path ran
        // and the island was already up).
        if !restoredIsland, wasIslandVisible, !isFixtureBuild {
            panel.orderFrontRegardless()
        }
        if let m = escapeMonitor {
            NSEvent.removeMonitor(m)
            escapeMonitor = nil
        }
        agentEventLog("DISMISS")
    }

    @objc private func genPasteToFrontApp() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lastTaskSummary, forType: .string)
        dismissCallout()
        if let app = previousFrontApp, !app.isTerminated {
            app.activate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                self.postGlobalKey(kVK_ANSI_V, [.maskCommand])
            }
        }
    }

    /// Fail-closed terminal presentation. Only an entry carrying this run's exact
    /// `[[RUN:<uuid>]]` tag may present. Unrelated, concurrent, cancelled or
    /// compacted history is never guessed into this run. User reopen remains available.
    private func tryPresentTerminalResultForActiveRun() -> Bool {
        guard !activeRunID.isEmpty, let identity = activeIdentity else { return false }
        guard let data = try? Data(contentsOf: agentTaskHistoryURL),
              let entries = try? JSONDecoder().decode([AgentTaskEntry].self, from: data) else {
            lastHistoryDecodeOK = false
            agentEventLog("HISTORY malformed run=\(activeRunID)")
            return false
        }
        lastHistoryDecodeOK = true
        let corr = TerminalCorrelator(
            identity: identity,
            knownIDs: activeRunKnownIDs,
            startLastID: activeRunStartEntryID,
            startHadSummary: activeRunStartHadSummary
        )
        switch corr.classify(entries) {
        case .reject(let reason):
            agentEventLog("HISTORY reject \(reason) run=\(activeRunID)")
            return false
        case .present(let entryID, let summary, let prompt):
            lastTaskPrompt = prompt
            let lower = summary.lowercased()
            let looksCached = ["already", "earlier", "previous", "previously", "existing", "still open"].contains { lower.contains($0) }
            let title = looksCached ? "SoloDive used prior result — pick an option:" : "SoloDive finished — choose next:"
            let presented = showGenUICard(
                title: title,
                summary: summary,
                preflightRepeat: false,
                source: .terminal(entryID: entryID, runID: activeRunID)
            )
            if presented {
                lingeringWatchTimer?.invalidate()
                lingeringWatchTimer = nil
            }
            return presented
        }
    }

    /// Provably isolated adapter for skydive-web: Bubble spawned exactly one process.
    /// Present only if exactly one new summary appeared relative to run start.
    /// Zero or 2+ new summaries fail closed.
    private func tryPresentSpawnedWebResult() -> Bool {
        guard !activeRunID.isEmpty, activeIdentity != nil else { return false }
        guard let data = try? Data(contentsOf: agentTaskHistoryURL),
              let entries = try? JSONDecoder().decode([AgentTaskEntry].self, from: data) else {
            lastHistoryDecodeOK = false
            return false
        }
        lastHistoryDecodeOK = true
        let newSummaries = entries.filter {
            !activeRunKnownIDs.contains($0.id)
            && ($0.isSummary ?? false) == false
            && !($0.summary ?? "").isEmpty
        }
        guard newSummaries.count == 1, let e = newSummaries.first, let summary = e.summary else {
            agentEventLog("WEB ambiguous-new=\(newSummaries.count) run=\(activeRunID)")
            return false
        }
        return showGenUICard(
            title: "Agent! finished — choose next:",
            summary: summary,
            preflightRepeat: false,
            source: .terminal(entryID: e.id, runID: activeRunID)
        )
    }

    /// After the 60s thinking UI ends, keep watching for this run's terminal so a
    /// delayed result is not lost. Superseded by the next run or by Stop.
    private func startLingeringTerminalWatch(gen: Int) {
        lingeringWatchTimer?.invalidate()
        var lastMtime: Date?
        if let attrs = try? FileManager.default.attributesOfItem(atPath: agentTaskHistoryURL.path),
           let mod = attrs[.modificationDate] as? Date {
            lastMtime = mod
        }
        lingeringWatchTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] t in
            guard let self, self.uiGeneration == gen, !self.activeRunID.isEmpty else {
                t.invalidate()
                return
            }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: self.agentTaskHistoryURL.path),
                  let mod = attrs[.modificationDate] as? Date else { return }
            guard mod != lastMtime else { return }
            let presented: Bool
            if activeIsSpawnedWeb {
                presented = self.tryPresentSpawnedWebResult()
            } else {
                presented = self.tryPresentTerminalResultForActiveRun()
            }
            if presented {
                lastMtime = mod
                t.invalidate()
            } else if self.lastHistoryDecodeOK {
                // Definitive no (stale / no summary / orphan). Don't retry this write.
                // Malformed/partial history leaves lastMtime alone so the next tick retries.
                lastMtime = mod
            }
        }
        agentEventLog("RUN linger-start run=\(activeRunID) gen=\(gen)")
    }

    @objc private func genEditPrompt() {
        input.stringValue = lastTaskPrompt
        expandIsland(focusInput: true)
    }

    @objc private func genAccept() {
        dismissCallout()
        if isFixtureBuild {
            closeFixture()
        } else {
            collapseIsland()
        }
    }

    @objc private func genRunAgainFresh() {
        dismissCallout()
        guard !lastTaskPrompt.isEmpty else { collapseIsland(); return }
        let forced = "[FORCE FRESH RUN]: \(lastTaskPrompt). Answer the task directly. Do not search the filesystem. Do not open other apps."
        submitText(forced, fromVoice: false)
    }

    @objc private func genFollowUp() {
        // Selector path (legacy callout buttons). Live card uses genFollowUp(with:).
        genFollowUp(with: currentCard?.lastFollowUpText ?? "")
    }

    /// P1-1: keep the typed follow-up. Empty text still opens the island input.
    /// LANE-FOLLOWUP one-shot: the first non-empty genFollowUp(with:) on a card
    /// token is the only island submit. A second call on the same token is a
    /// duplicate and is refused (no second expand, no second stringValue write).
    /// Empty text does not consume the one-shot.
    private func genFollowUp(with text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let token = currentCard?.cardToken {
            if followUpConsumedToken == token {
                agentEventLog("FOLLOWUP duplicate-refused token=\(token.uuidString)")
                return
            }
            if !trimmed.isEmpty {
                followUpConsumedToken = token
            }
        }
        dismissCallout()
        expandIsland(focusInput: true)
        if !trimmed.isEmpty {
            input.stringValue = trimmed
        }
    }

    /// Explicit user Copy of the pending manual draft. Existing pasteboard path.
    /// Never called automatically on failure.
    @objc func copyManualDraft() {
        var st = manualSubmit
        let ok = ManualSubmit.copyDraft(&st, to: NSPasteboard.general, held: agentHeld)
        manualSubmit = st
        if let label = islandLabel {
            label.stringValue = ok ? "Copied ✓" : (agentHeld ? "Held" : "No draft to copy")
        }
    }

    @objc private func genCopy() {
        // LANE-MANUAL: explicit Copy of the pending draft when manual mode is on.
        // Existing pasteboard path. No automatic write on failure.
        if manualSubmit.flagged {
            copyManualDraft()
            dismissCallout()
            collapseIsland()
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lastTaskSummary, forType: .string)
        islandLabel.stringValue = "Copied ✓"
        dismissCallout()
        collapseIsland()
    }

    private func collapseIsland() {
        isIslandExpanded = false
        isShowingGenUI = false
        isTodoRolledDown = false
        genAutoHideWork?.cancel()
        genContainer.alphaValue = 0.0
        genContainer.isHidden = true
        todoContainer.alphaValue = 0.0
        todoContainer.isHidden = true

        let m = notchMetrics(for: panel.screen ?? NSScreen.main)
        let wingW: CGFloat = isThinkingActive ? 132 : 96
        let targetW: CGFloat = m.hasNotch ? (m.notchW + wingW * 2) : (isThinkingActive ? 254 : compactSize.width)
        let targetH: CGFloat = m.hasNotch ? max(36, m.notchH + 2) : compactSize.height
        let topGap: CGFloat = m.hasNotch ? 0 : 6
        let targetFrame = NSRect(
            x: m.screenFrame.midX - targetW / 2,
            y: m.screenFrame.maxY - targetH - topGap,
            width: targetW,
            height: targetH
        )

        let orbSize: CGFloat = 24
        let orbY = (targetH - orbSize) / 2
        let labelY = (targetH - 18) / 2

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.36
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 1.04, 0.30, 1.0)
            panel.animator().setFrame(targetFrame, display: true)
            orbButton.animator().frame = NSRect(x: 8, y: orbY, width: orbSize, height: orbSize)
            orbButton.layer?.cornerRadius = orbSize / 2
            waveView.animator().frame = NSRect(x: 2, y: 2, width: 20, height: 20)
            input.animator().alphaValue = 0.0
            visualButton.animator().alphaValue = 0.0
            gearButton.animator().alphaValue = 0.0
            if m.hasNotch {
                leftWingLabel.animator().frame = NSRect(x: 36, y: labelY, width: wingW - 38, height: 18)
                leftWingLabel.animator().alphaValue = 1.0
                islandLabel.alignment = .right
                islandLabel.animator().frame = NSRect(x: targetW - wingW + 2, y: labelY, width: wingW - 12, height: 18)
            } else {
                leftWingLabel.animator().alphaValue = 0.0
                islandLabel.alignment = .left
                islandLabel.animator().frame = NSRect(x: 38, y: labelY, width: targetW - 48, height: 18)
            }
            islandLabel.animator().alphaValue = 1.0
        }
        applyNotchAppearance(cornerRadius: m.hasNotch ? 16 : targetH / 2, hasNotch: m.hasNotch)
        panel.invalidateShadow()
    }

    private func updateOrbUI(listening: Bool) {
        DispatchQueue.main.async {
            if listening {
                self.orbButton.layer?.backgroundColor = NSColor(calibratedRed: 0.06, green: 0.14, blue: 0.24, alpha: 1.0).cgColor
                self.visual.layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.78).cgColor
                self.input.placeholderString = "Listening…  (say \"stop\" to cancel)"
            } else {
                self.orbButton.layer?.backgroundColor = NSColor(calibratedRed: 0.14, green: 0.42, blue: 0.98, alpha: 0.95).cgColor
                self.visual.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
                self.input.placeholderString = "Ask Agent!…"
                self.waveView.update(level: 0, listening: false)
            }
        }
    }

    private func flashBorder(_ color: NSColor) {
        DispatchQueue.main.async {
            self.visual.layer?.borderColor = color.cgColor
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
                self.visual.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            }
        }
    }

    // Echo-suppressed TTS: pauses mic while speaking, re-arms after if continuousLoop is ON.
    private func speak(_ text: String, rearm: Bool = false) {
        rearmAfterTTS = rearm && cfg.liveVoice && cfg.continuousLoop
        guard cfg.speakReplies else {
            if rearmAfterTTS {
                rearmAfterTTS = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { self.startListeningIfAllowed() }
            }
            return
        }
        let utt = AVSpeechUtterance(string: text)
        utt.rate = 0.52
        synthesizer.speak(utt)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        guard rearmAfterTTS else { return }
        rearmAfterTTS = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            self.startListeningIfAllowed()
        }
    }

    private func startListeningIfAllowed() {
        guard !isListening else { return }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized &&
           SFSpeechRecognizer.authorizationStatus() == .authorized {
            startListening()
        }
    }

    @objc func toggleVoice() {
        if agentHeld || isFixtureBuild { return }
        if isListening {
            rearmAfterTTS = false
            stopListening()
            return
        }
        SFSpeechRecognizer.requestAuthorization { auth in
            DispatchQueue.main.async {
                guard auth == .authorized else { self.flashBorder(.systemRed); return }
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    DispatchQueue.main.async {
                        guard granted else { self.flashBorder(.systemRed); return }
                        self.panel.makeKeyAndOrderFront(nil)
                        self.startListening()
                    }
                }
            }
        }
    }

    private func startListening() {
        if agentHeld {
            agentEventLog("HELD suppress mic")
            return
        }
        stopListening()
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            flashBorder(.systemOrange)
            return
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        recognitionRequest = req
        let node = audioEngine.inputNode
        let fmt = node.outputFormat(forBus: 0)
        node.removeTap(onBus: 0)
        node.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
            guard let self else { return }
            self.recognitionRequest?.append(buf)
            if let ch = buf.floatChannelData?[0] {
                let n = Int(buf.frameLength)
                var sum: Double = 0
                for i in 0..<n { let v = Double(ch[i]); sum += v * v }
                let rms = n > 0 ? sqrt(sum / Double(n)) : 0
                _ = self.noiseFloor.isSpeech(rms: rms)
                DispatchQueue.main.async {
                    if self.isListening { self.waveView.update(level: rms, listening: true) }
                }
            }
        }
        audioEngine.prepare()
        do { try audioEngine.start() } catch {
            flashBorder(.systemRed)
            return
        }
        isListening = true
        updateOrbUI(listening: true)
        recognitionTask = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let raw = result.bestTranscription.formattedString
                DispatchQueue.main.async {
                    if isSpokenStop(raw) {
                        self.rearmAfterTTS = false
                        self.input.stringValue = ""
                        self.stopListening()
                        self.flashBorder(.systemOrange)
                        return
                    }
                    let text = cleanTranscript(raw)
                    self.input.stringValue = text
                    if self.cfg.liveVoice && !text.isEmpty {
                        self.silenceTimer?.invalidate()
                        self.silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.4, repeats: false) { _ in
                            self.submit(fromVoice: true)
                        }
                    }
                }
            }
            if error != nil || (result?.isFinal ?? false) {
                self.stopListening()
            }
        }
    }

    private func stopListening() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        if isListening {
            isListening = false
            updateOrbUI(listening: false)
        }
    }

    private func tryLocalCommand(_ text: String, fromVoice: Bool) -> Bool {
        guard cfg.localCommands else { return false }
        let q = text.lowercased().trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        if q.hasPrefix("open ") {
            let appName = String(q.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            if appName.contains("..") || appName.contains("/") || appName == "__proto__" { return false }
            if let path = resolveLocalApp(appName) {
                if agentHeld {
            agentLaunchCount += 1
            agentEventLog("HELD suppress openApplication local")
        } else {
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        }
                speak("Opening \(appName)", rearm: fromVoice)
                return true
            }
        }
        if q == "screenshot" || q == "copy screenshot" {
            if agentHeld {
                agentEventLog("HELD suppress screenshot")
                return true
            }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            proc.arguments = ["-c", "-x"]
            try? proc.run()
            speak("Screenshot copied", rearm: fromVoice)
            return true
        }
        if q == "mute" || q == "mute audio" {
            runAppleScript("set volume with output muted")
            speak("Muted", rearm: fromVoice)
            return true
        }
        if q == "volume up" {
            runAppleScript("set volume output volume ((output volume of (get volume settings)) + 15)")
            return true
        }
        if q == "volume down" {
            runAppleScript("set volume output volume ((output volume of (get volume settings)) - 15)")
            return true
        }
        if q == "scroll down" { postScroll(dy: -5); return true }
        if q == "scroll up" { postScroll(dy: 5); return true }
        if q == "new tab" { postGlobalKey(kVK_ANSI_T, [.maskCommand]); return true }
        if q == "close tab" { postGlobalKey(kVK_ANSI_W, [.maskCommand]); return true }
        if q == "undo" { postGlobalKey(kVK_ANSI_Z, [.maskCommand]); return true }
        if q == "copy" { postGlobalKey(kVK_ANSI_C, [.maskCommand]); return true }
        if q == "paste" { postGlobalKey(kVK_ANSI_V, [.maskCommand]); return true }
        return false
    }

    private func runAppleScript(_ src: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", src]
        try? p.run()
    }

    private func resolveLocalApp(_ name: String) -> String? {
        let norm = { (v: String) in v.lowercased().filter { $0.isLetter || $0.isNumber } }
        let qNorm = norm(name)
        guard !qNorm.isEmpty else { return nil }
        for dir in ["/Applications", "/System/Applications", "/System/Applications/Utilities"] {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") {
                if norm(String(item.dropLast(4))) == qNorm { return "\(dir)/\(item)" }
            }
        }
        return nil
    }

    private func postScroll(dy: Int32) {
        agentScrollCount += 1
        if agentHeld {
            agentEventLog("HELD suppress scroll")
            return
        }
        guard AXIsProcessTrusted(),
              let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) else { return }
        ev.post(tap: .cghidEventTap)
    }

    private func postGlobalKey(_ code: Int, _ flags: CGEventFlags) {
        agentGlobalKeyCount += 1
        if agentHeld {
            agentEventLog("HELD suppress globalKey")
            return
        }
        guard AXIsProcessTrusted() else { return }
        if isSystemCriticalFrontmost() {
            agentEventLog("FOCUS-GUARD reject postGlobalKey")
            return
        }
        let src = CGEventSource(stateID: .hidSystemState)
        guard let d = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code), keyDown: true),
              let u = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code), keyDown: false) else { return }
        d.flags = flags; u.flags = flags
        d.post(tap: .cghidEventTap); u.post(tap: .cghidEventTap)
    }

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = DescendingAperture.menuBarTemplate(pointSize: 16)
        statusItem.button?.image?.isTemplate = true
        statusItem.button?.image?.accessibilityDescription = "SoloDive"
        statusItem.button?.toolTip = "SoloDive — Built on Agent! Framework (⌥Space · ⌥M voice)"
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Show Bubble  (⌥Space)", action: #selector(showBubble), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Toggle Voice  (⌥M)", action: #selector(toggleVoice), keyEquivalent: ""))
        liveVoiceItem = NSMenuItem(title: "Live Voice Mode (auto-send)", action: #selector(toggleLiveVoice), keyEquivalent: "")
        liveVoiceItem.state = cfg.liveVoice ? .on : .off
        menu.addItem(liveVoiceItem)
        loopItem = NSMenuItem(title: "Continuous Hands-Free Loop", action: #selector(toggleLoop), keyEquivalent: "")
        loopItem.state = cfg.continuousLoop ? .on : .off
        menu.addItem(loopItem)
        autoSubmitItem = NSMenuItem(title: "Auto-Submit (Cmd+V + Enter)", action: #selector(toggleAutoSubmit), keyEquivalent: "")
        autoSubmitItem.state = cfg.autoSubmit ? .on : .off
        menu.addItem(autoSubmitItem)
        textOnlyItem = NSMenuItem(title: "Text-only (offline providers)", action: #selector(toggleTextOnly), keyEquivalent: "")
        textOnlyItem.state = taskRouteMode == .textOnly ? .on : .off
        menu.addItem(textOnlyItem)
        menu.addItem(NSMenuItem(title: "Settings (Z.ai / Agnes / Ollama)...", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Providers & Swarm (analyze-only)...", action: #selector(openProviderSettings), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Copy draft (paste into Agent!)", action: #selector(copyManualDraft), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Magic Setup Wizard...", action: #selector(openMagicWizard), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Check Accessibility...", action: #selector(checkAccessibilityManual), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Open Agent!", action: #selector(openAgent), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit SoloDive", action: #selector(quitApp), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    @objc func toggleLiveVoice() {
        cfg.liveVoice.toggle()
        liveVoiceItem.state = cfg.liveVoice ? .on : .off
        saveConfig(cfg)
    }

    @objc func toggleLoop() {
        cfg.continuousLoop.toggle()
        loopItem.state = cfg.continuousLoop ? .on : .off
        saveConfig(cfg)
    }

    @objc func toggleAutoSubmit() {
        cfg.autoSubmit.toggle()
        autoSubmitItem.state = cfg.autoSubmit ? .on : .off
        saveConfig(cfg)
    }

    /// Off by default. ON routes submit to the offline text-only router
    /// (no Agent! launch, no AX, no live network). OFF is the existing Agent! path.
    @objc func toggleTextOnly() {
        taskRouteMode = taskRouteMode == .textOnly ? .agent : .textOnly
        TaskRouteStore.save(taskRouteMode)
        RouteWire.optInSave(taskRouteMode == .textOnly)
        textOnlyItem.state = taskRouteMode == .textOnly ? .on : .off
        agentEventLog("TASKROUTE mode=\(taskRouteMode.rawValue)")
    }

    @objc func openSettings() {
        if agentHeld || isFixtureBuild { return }
        if settingsWC == nil {
            settingsWC = SettingsWindowController(config: cfg) { [weak self] updated in
                guard let self else { return }
                self.cfg = updated
                self.liveVoiceItem.state = updated.liveVoice ? .on : .off
                self.loopItem.state = updated.continuousLoop ? .on : .off
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWC?.showWindow(nil)
        settingsWC?.window?.makeKeyAndOrderFront(nil)
    }

    private var providerWC: ProviderSettingsWindowController?

    @objc func openProviderSettings() {
        if agentHeld || isFixtureBuild { return }
        if providerWC == nil {
            let store = ProviderStore(secrets: KeychainStore())
            providerWC = ProviderSettingsWindowController(store: store, agentSnap: AgentRuntimeAdapter.snapshot())
        }
        NSApp.activate(ignoringOtherApps: true)
        providerWC?.showWindow(nil)
        providerWC?.window?.makeKeyAndOrderFront(nil)
    }

    private func registerHotKeys() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let ptr = userData, let event else { return noErr }
            var hkID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hkID)
            let delegate = Unmanaged<AppDelegate>.fromOpaque(ptr).takeUnretainedValue()
            DispatchQueue.main.async {
                if hkID.id == 1 { delegate.toggleBubble() }
                else if hkID.id == 2 { delegate.toggleVoice() }
            }
            return noErr
        }, 1, &eventType, selfPtr, nil)
        let id1 = EventHotKeyID(signature: OSType(0x41474233), id: 1) // "AGB3"
        let id2 = EventHotKeyID(signature: OSType(0x41474233), id: 2)
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), id1, GetApplicationEventTarget(), 0, &hotKeyToggleRef)
        RegisterEventHotKey(UInt32(kVK_ANSI_M), UInt32(optionKey), id2, GetApplicationEventTarget(), 0, &hotKeyMicRef)
    }

    @objc func toggleBubble() {
        if agentHeld || isFixtureBuild { return }
        if panel.isVisible && isIslandExpanded {
            rearmAfterTTS = false
            stopListening()
            collapseIsland()
        } else {
            showBubble()
        }
    }

    @objc func showBubble() {
        if agentHeld {
            agentEventLog("HELD startup no-show")
            return
        }
        historyIndex = -1
        if !detectReadinessIssues().isEmpty {
            updateReadinessGateUI()
            promptAccessibilityFix(force: true)
            startAccessibilitySelfDetect()
            return
        }
        expandIsland(focusInput: true)
    }

    private func findAgentURL() -> URL? {
        for path in ["/Applications/Agent!.app", "/Applications/Agent S.app"] {
            if FileManager.default.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    @objc func openAgent() {
        if agentHeld || isFixtureBuild { return }
        guard let url = findAgentURL() else { return }
        if agentHeld {
            agentLaunchCount += 1
            agentEventLog("HELD suppress openAgent")
        } else {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        }
    }

    @discardableResult
    private func postKey(pid: pid_t, keyCode: CGKeyCode, flags: CGEventFlags = []) -> Bool {
        if agentHeld {
            agentEventLog("HELD suppress postKey")
            return true
        }
        let src = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else { return false }
        down.flags = flags; up.flags = flags
        down.postToPid(pid); up.postToPid(pid)
        return true
    }

    @objc func quitApp() {
        rearmAfterTTS = false
        stopListening()
        NSApp.terminate(nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if let tf = control as? NSTextField, tf === calloutInputField {
                dismissCallout()
                return true
            }
            rearmAfterTTS = false
            stopListening()
            collapseIsland()
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            if !cfg.history.isEmpty {
                historyIndex = min(cfg.history.count - 1, historyIndex + 1)
                input.stringValue = cfg.history[historyIndex]
            }
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            if historyIndex > 0 {
                historyIndex -= 1
                input.stringValue = cfg.history[historyIndex]
            } else {
                historyIndex = -1
                input.stringValue = ""
            }
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if let tf = control as? NSTextField, tf === cornerInstrField {
                sendMidTaskInstruction()
                return true
            }
            if let tf = control as? NSTextField, tf === calloutInputField {
                sendCalloutReply()
                return true
            }
            submit(fromVoice: false)
            return true
        }
        return false
    }

    /// Shared pure predicate. collectTaskFields and the AGENT_TEST preflight use this,
    /// not a duplicated mirror.
    static func isEnterTaskField(role: String?, placeholder: String?) -> Bool {
        guard role == "AXTextField" else { return false }
        return (placeholder ?? "").lowercased().contains("enter task")
    }

    private func collectTaskFields(in el: AXUIElement, depth: Int, into out: inout [AXUIElement]) {
        if depth > 12 { return }
        var r: CFTypeRef?; var p: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &r)
        AXUIElementCopyAttributeValue(el, kAXPlaceholderValueAttribute as CFString, &p)
        if Self.isEnterTaskField(role: r as? String, placeholder: p as? String) {
            out.append(el)
            // keep scanning: duplicate candidates must fail closed
        }
        var ch: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ch) == .success, let arr = ch as? [AXUIElement] {
            for c in arr {
                collectTaskFields(in: c, depth: depth + 1, into: &out)
            }
        }
    }

    /// Unique verified field, sticky any-modal, and incomplete-observation fail closed.
    /// First-match is not enough. Unknown AX subrole is not proof of absence.
    func uniqueFieldDecision(fieldCount: Int, anyModal: Bool, subroleUnknown: Bool, systemUI: Bool) -> String? {
        if systemUI { return "system-ui" }
        if anyModal { return "modal-window" }
        if subroleUnknown { return "incomplete-observation" }
        if fieldCount == 0 { return "no-task-field" }
        if fieldCount > 1 { return "ambiguous-field" }
        return nil
    }

    private func isModalSubrole(_ sub: String) -> Bool {
        let l = sub.lowercased()
        return l.contains("sheet") || l.contains("dialog") || l.contains("modal")
    }

    private struct FieldSnapshot {
        let fieldCount: Int
        let anyModal: Bool
        let subroleUnknown: Bool
        let field: AXUIElement?
    }

    /// Fresh observation of Agent!'s window tree. Unknown subrole is incomplete, not absence.
    private func snapshotAgentFields(pid: pid_t) -> FieldSnapshot? {
        let axApp = AXUIElementCreateApplication(pid)
        var winsRef: CFTypeRef?
        AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef)
        guard let wins = winsRef as? [AXUIElement], !wins.isEmpty else { return nil }
        var fields: [AXUIElement] = []
        var anyModal = false
        var subroleUnknown = false
        for w in wins {
            var subRef: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(w, kAXSubroleAttribute as CFString, &subRef)
            if err != .success {
                subroleUnknown = true
            } else if let sub = subRef as? String, isModalSubrole(sub) {
                anyModal = true
            }
            collectTaskFields(in: w, depth: 0, into: &fields)
        }
        return FieldSnapshot(
            fieldCount: fields.count,
            anyModal: anyModal,
            subroleUnknown: subroleUnknown,
            field: fields.count == 1 ? fields[0] : nil
        )
    }

    /// App-scoped one-shot delivery. No global HID click, no global Cmd+A/V, no global Return.
    /// Synchronous: generation, focus, Stop and system-UI are checked at each step.
    /// Any AX failure, focus drift, modal or stale generation fails closed (no fallback paste).
    enum DeliveryBlock: Equatable {
        case systemUI, staleGen, stopLatch, noAX, wrongApp
    }

    /// Actual pre-AX guards used by deliverToAgentWindow. Testable without a desktop field.
    func deliveryPrecheck(pid: pid_t, wantGen: Int) -> DeliveryBlock? {
        if isSystemCriticalFrontmost() { return .systemUI }
        if wantGen != uiGeneration { return .staleGen }
        if safetyStopLatched() { return .stopLatch }
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier == "Agent.app.toddbruss",
              !app.isTerminated else {
            return .wrongApp
        }
        if !AXIsProcessTrusted() { return .noAX }
        return nil
    }

    enum SubmitOutcome: Equatable {
        case axConfirm
        case fail(String)
    }

    /// AXConfirm success is the only submit. Uncertain / unsupported / failed
    /// AXConfirm does NOT fall back to Return (ambiguous outcome).
    func submitOutcome(confirmSuccess: Bool, systemUI: Bool, genCurrent: Int, genWanted: Int, stop: Bool) -> SubmitOutcome {
        if systemUI { return .fail("system-ui") }
        if genCurrent != genWanted { return .fail("stale-gen") }
        if stop { return .fail("stop-latch") }
        if confirmSuccess { return .axConfirm }
        return .fail("ax-confirm-not-success")
    }

    private func deliverToAgentWindow(pid: pid_t, text: String, gen: Int) {
        func fail(_ why: String) {
            agentEventLog("DELIVER fail \(why) gen=\(gen) pid=\(pid)")
            // LANE-MANUAL: uncertain / unsupported AXConfirm never falls back to
            // Return. Draft is preserved. Copy happens only on explicit user action.
            let manual = noteDeliveryFailure(why: why, tagged: text, userDraft: lastTaskPrompt, gen: gen)
            if let field = input {
                // Preserve the user's draft on blocked/manual. Do not leave it empty.
                field.stringValue = lastTaskPrompt
            }
            if manual {
                stopThinkingState(doneLabel: ManualSubmit.notice, sticky: true)
                if panel != nil {
                    expandIsland(focusInput: false)
                }
                flashBorder(.systemOrange)
            } else {
                stopThinkingState(doneLabel: "Delivery blocked")
                flashBorder(.systemRed)
            }
        }

        if let block = deliveryPrecheck(pid: pid, wantGen: gen) {
            switch block {
            case .systemUI: return fail("system-ui")
            case .staleGen: return fail("stale-gen")
            case .stopLatch: return fail("stop-latch")
            case .noAX: return fail("no-ax")
            case .wrongApp: return fail("wrong-app")
            }
        }
        let startFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if let startFront, startFront != "Agent.app.toddbruss", startFront != Bundle.main.bundleIdentifier {
            // We do not activate Agent! (that would steal focus). AX value-set can still work.
            agentEventLog("DELIVER note front=\(startFront) (no activate)")
        }

        guard let snap1 = snapshotAgentFields(pid: pid) else {
            return fail("no-windows")
        }
        if let why = uniqueFieldDecision(
            fieldCount: snap1.fieldCount,
            anyModal: snap1.anyModal,
            subroleUnknown: snap1.subroleUnknown,
            systemUI: isSystemCriticalFrontmost()
        ) {
            return fail(why)
        }
        guard let field = snap1.field else {
            return fail("no-unique-field")
        }

        // Focused + value, then read-back. No mouse click. Actual focus is read back, not inferred.
        let focusErr = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard focusErr == .success else { return fail("ax-focus \(focusErr.rawValue)") }
        var focusedRef: CFTypeRef?
        AXUIElementCopyAttributeValue(field, kAXFocusedAttribute as CFString, &focusedRef)
        guard let focused = focusedRef as? Bool, focused else {
            return fail("ax-focus-not-readback")
        }
        let setErr = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFTypeRef)
        guard setErr == .success else { return fail("ax-set \(setErr.rawValue)") }
        var readRef: CFTypeRef?
        AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &readRef)
        guard let read = readRef as? String, read == text else {
            return fail("ax-readback")
        }

        // Re-check at the moment of submit. No delayed closure. Fresh window tree, not stale fields.
        if isSystemCriticalFrontmost() { return fail("system-ui-at-submit") }
        if uiGeneration != gen { return fail("stale-gen-at-submit") }
        if safetyStopLatched() { return fail("stop-latch-at-submit") }
        if let nowFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
           nowFront != startFront, nowFront != "Agent.app.toddbruss" {
            return fail("focus-drift \(nowFront)")
        }

        // Fresh snapshot immediately before AXConfirm. Sticky any-modal across both looks.
        guard let snap2 = snapshotAgentFields(pid: pid) else {
            return fail("no-windows-at-confirm")
        }
        let anyModal = snap1.anyModal || snap2.anyModal
        let subUnknown = snap1.subroleUnknown || snap2.subroleUnknown
        if let why = uniqueFieldDecision(
            fieldCount: snap2.fieldCount,
            anyModal: anyModal,
            subroleUnknown: subUnknown,
            systemUI: isSystemCriticalFrontmost()
        ) {
            return fail("recheck-\(why)")
        }
        guard let field2 = snap2.field else {
            return fail("no-unique-field-at-confirm")
        }
        // The unique field must still hold exactly the tagged text.
        var read2Ref: CFTypeRef?
        AXUIElementCopyAttributeValue(field2, kAXValueAttribute as CFString, &read2Ref)
        guard let read2 = read2Ref as? String, read2 == text else {
            return fail("ax-readback-at-confirm")
        }
        var focused2Ref: CFTypeRef?
        AXUIElementCopyAttributeValue(field2, kAXFocusedAttribute as CFString, &focused2Ref)
        guard let focused2 = focused2Ref as? Bool, focused2 else {
            return fail("ax-focus-not-readback-at-confirm")
        }

        // One-shot AXConfirm. Uncertain / unsupported / failed outcome does NOT fall back to Return.
        let confirmErr = AXUIElementPerformAction(field2, "AXConfirm" as CFString)
        agentEventLog("DELIVER ax-confirm err=\(confirmErr.rawValue) gen=\(gen)")
        switch submitOutcome(
            confirmSuccess: confirmErr == .success,
            systemUI: isSystemCriticalFrontmost(),
            genCurrent: uiGeneration,
            genWanted: gen,
            stop: safetyStopLatched()
        ) {
        case .axConfirm:
            // The only automatic submit. Any prior manual flag is done.
            manualSubmit.clear()
            return
        case .fail(let why):
            return fail(why)
        }
    }

    /// LANE-MANUAL: only uncertain / unsupported AXConfirm enters manual mode.
    /// Hold still blocks the flag (and any later send). No pasteboard write here.
    @discardableResult
    func noteDeliveryFailure(why: String, tagged: String, userDraft: String, gen: Int) -> Bool {
        guard ManualSubmit.isManualWhy(why) else { return false }
        guard !agentHeld else {
            agentEventLog("MANUAL hold-blocks-flag why=\(why) gen=\(gen)")
            return false
        }
        manualSubmit.enter(why: why, taggedDraft: tagged, userDraft: userDraft, gen: gen)
        agentEventLog("MANUAL flagged why=\(why) gen=\(gen) draft=\(tagged.count)ch")
        return true
    }

    func detectReadinessIssues() -> [(label: String, fix: String, pane: String)] {
        var issues: [(String, String, String)] = []
        if !AXIsProcessTrusted() {
            agentEventLog("AX passive-missing no-prompt")
            issues.append((
                "Accessibility: MISSING",
                "Click Enable Accessibility, then add \(Bundle.main.bundleURL.path) (old Agent! Bubble is quarantined).",
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            ))
        }
        // No auto-open Agent! or Cursor. User clicks Open Agent! in the menu.
        return issues
    }

    private func updateReadinessGateUI() {
        let issues = detectReadinessIssues()
        let ready = issues.isEmpty
        input.isEditable = ready
        if ready {
            input.placeholderString = "Ask SoloDive…"
        } else {
            input.placeholderString = "Permissions required — fix Accessibility/Screen Recording first"
            islandLabel.stringValue = "Fix Setup"
            visual.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.85).cgColor
        }
    }

    private func startAccessibilitySelfDetect() {
        updateReadinessGateUI()
        // Passive poll. No prompt, no Agent! open, no wizard force at startup.
        accessibilityMonitorTimer?.invalidate()
        accessibilityMonitorTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            self.updateReadinessGateUI()
            if self.detectReadinessIssues().isEmpty {
                t.invalidate()
                self.accessibilityMonitorTimer = nil
                self.didShowAXGuideThisSession = false
                self.flashBorder(.systemGreen)
                self.islandLabel.stringValue = "Ready ✓"
            }
        }
    }

    @objc private func checkAccessibilityManual() {
        let bubbleAX = AXIsProcessTrusted()
        let screenRec = CGPreflightScreenCaptureAccess()
        let agentRunning = !NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == "Agent.app.toddbruss" }.isEmpty
        let cursorRunning = !NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == "com.local.agent-cursor-overlay" }.isEmpty

        var agentBlockedAX = false
        if let data = try? Data(contentsOf: agentTaskHistoryURL),
           let entries = try? JSONDecoder().decode([AgentTaskEntry].self, from: data),
           let last = entries.last,
           (last.summary ?? "").lowercased().contains("accessibility permission") {
            agentBlockedAX = true
        }

        let report = """
        • Agent! Bubble Accessibility: \(bubbleAX ? "OK ✓" : "MISSING ✕ (toggle OFF/ON in Accessibility)")
        • Screen Recording: \(screenRec ? "OK ✓" : "MISSING ✕ (enable in Screen & System Audio Recording)")
        • Agent! App: \(agentRunning ? "Running ✓" : "Not running")\(agentBlockedAX ? " (reported Accessibility block!)" : "")
        • Agent! Cursor (2nd Mouse): \(cursorRunning ? "Running ✓" : "Not running")
        """

        if bubbleAX && screenRec && !agentBlockedAX && agentRunning && cursorRunning {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "All Agent! Components Healthy"
            alert.informativeText = report
            alert.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        } else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Agent! Suite Diagnostics"
            alert.informativeText = report + "\n\nClick a button below to open the macOS Privacy pane."
            alert.addButton(withTitle: "Open Accessibility")
            alert.addButton(withTitle: "Open Screen Recording")
            alert.addButton(withTitle: "Close")
            NSApp.activate(ignoringOtherApps: true)
            let resp = alert.runModal()
            if resp == .alertFirstButtonReturn,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            } else if resp == .alertSecondButtonReturn,
                      let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    @objc private func openMagicWizard() {
        if wizardWC == nil {
            wizardWC = MagicWizardWindowController { [weak self] in
                self?.updateReadinessGateUI()
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        wizardWC?.showWindow(nil)
        wizardWC?.window?.makeKeyAndOrderFront(nil)
    }

    private func promptAccessibilityFix(force: Bool) {
        let issues = detectReadinessIssues()
        guard !issues.isEmpty else { return }

        stopThinkingState(doneLabel: "Fix Setup")
        updateReadinessGateUI()
        guard force || !didShowAXGuideThisSession else { return }
        didShowAXGuideThisSession = true
        openMagicWizard()
    }

    private func submit(fromVoice: Bool) {
        stopListening()
        let text = cleanTranscript(input.stringValue)
        if isSpokenStop(text) {
            rearmAfterTTS = false
            input.stringValue = ""
            collapseIsland()
            return
        }
        guard !text.isEmpty else {
            collapseIsland()
            return
        }
        if !detectReadinessIssues().isEmpty {
            promptAccessibilityFix(force: true)
            startAccessibilitySelfDetect()
            return
        }
        cfg.history.removeAll { $0 == text }
        cfg.history.insert(text, at: 0)
        if cfg.history.count > 20 { cfg.history = Array(cfg.history.prefix(20)) }
        saveConfig(cfg)
        lastTaskPrompt = text
        if let prior = findRecentMatchingTask(for: text), let priorSummary = prior.summary {
            input.stringValue = ""
            showGenUICard(title: "Found recent result — run again or accept?", summary: priorSummary, preflightRepeat: true, source: .preflight)
            return
        }
        submitText(text, fromVoice: fromVoice)
    }

    private func updateVisualButtonUI() {
        let on = cfg.visualMode ?? false
        visualButton.attributedTitle = NSAttributedString(
            string: on ? "◉ Visual" : "○ Visual",
            attributes: [
                .font: NSFont.systemFont(ofSize: 10.5, weight: on ? .semibold : .medium),
                .foregroundColor: on ? NSColor(calibratedRed: 0.0, green: 0.90, blue: 1.0, alpha: 1.0) : NSColor.white.withAlphaComponent(0.70)
            ]
        )
        visualButton.layer?.backgroundColor = on
            ? NSColor(calibratedRed: 0.0, green: 0.68, blue: 0.95, alpha: 0.22).cgColor
            : NSColor.white.withAlphaComponent(0.08).cgColor
        visualButton.layer?.borderWidth = 0.8
        visualButton.layer?.borderColor = on
            ? NSColor(calibratedRed: 0.0, green: 0.85, blue: 1.0, alpha: 0.70).cgColor
            : NSColor.white.withAlphaComponent(0.14).cgColor
    }

    @objc private func toggleVisualMode() {
        cfg.visualMode = !(cfg.visualMode ?? false)
        saveConfig(cfg)
        updateVisualButtonUI()
    }

    private func buildCornerTodoPanel() {
        let w: CGFloat = 284
        let h: CGFloat = 178
        let sf = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        cornerTodoPanel = FloatingPanel(
            contentRect: NSRect(x: sf.maxX - w - 14, y: sf.maxY - h - 54, width: w, height: h),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        cornerTodoPanel.isFloatingPanel = true
        cornerTodoPanel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        cornerTodoPanel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        cornerTodoPanel.isOpaque = false
        cornerTodoPanel.backgroundColor = .clear
        cornerTodoPanel.hasShadow = true

        let bg = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        bg.autoresizingMask = [.width, .height]
        bg.material = .hudWindow
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.appearance = NSAppearance(named: .darkAqua)
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 18
        bg.layer?.masksToBounds = true
        bg.layer?.backgroundColor = NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.08, alpha: 0.78).cgColor
        bg.layer?.borderWidth = 0.9
        bg.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor

        cornerTitleLabel = NSTextField(labelWithString: "To Do Roller")
        cornerTitleLabel.frame = NSRect(x: 14, y: h - 30, width: 112, height: 18)
        cornerTitleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        cornerTitleLabel.textColor = NSColor(calibratedRed: 0.25, green: 0.85, blue: 1.0, alpha: 0.95)
        bg.addSubview(cornerTitleLabel)

        cornerPauseBtn = makePillButton(title: "⏸ Pause", primary: false, action: #selector(togglePauseTask))
        cornerPauseBtn.frame = NSRect(x: w - 152, y: h - 35, width: 74, height: 26)
        bg.addSubview(cornerPauseBtn)

        cornerStopBtn = makePillButton(title: "⏹ Stop", primary: false, action: #selector(stopCurrentTask))
        cornerStopBtn.frame = NSRect(x: w - 74, y: h - 35, width: 62, height: 26)
        cornerStopBtn.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.24).cgColor
        cornerStopBtn.layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.45).cgColor
        bg.addSubview(cornerStopBtn)

        cornerTodoStack = NSStackView(frame: NSRect(x: 14, y: 42, width: w - 28, height: h - 84))
        cornerTodoStack.orientation = .vertical
        cornerTodoStack.alignment = .leading
        cornerTodoStack.spacing = 6
        cornerTodoStack.autoresizingMask = [.width, .height]
        bg.addSubview(cornerTodoStack)

        cornerInstrField = NSTextField(frame: NSRect(x: 14, y: 10, width: w - 28, height: 24))
        cornerInstrField.placeholderString = "Add mid-task instruction… ⏎"
        cornerInstrField.font = .systemFont(ofSize: 11.5)
        cornerInstrField.textColor = .white
        cornerInstrField.backgroundColor = NSColor.white.withAlphaComponent(0.08)
        cornerInstrField.isBezeled = false
        cornerInstrField.focusRingType = .none
        cornerInstrField.wantsLayer = true
        cornerInstrField.layer?.cornerRadius = 8
        cornerInstrField.layer?.borderWidth = 0.7
        cornerInstrField.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        cornerInstrField.delegate = self
        bg.addSubview(cornerInstrField)

        cornerTodoPanel.contentView = bg
    }

    private func buildSkydiveCalloutPanel() {
        let w: CGFloat = 520
        let h: CGFloat = 180
        let sf = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        skydiveCalloutPanel = FloatingPanel(
            contentRect: NSRect(x: sf.midX - w / 2, y: sf.maxY - h - 60, width: w, height: h),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        skydiveCalloutPanel.isFloatingPanel = true
        skydiveCalloutPanel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        skydiveCalloutPanel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        skydiveCalloutPanel.isOpaque = false
        skydiveCalloutPanel.backgroundColor = .clear
        skydiveCalloutPanel.hasShadow = true

        let bg = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        bg.autoresizingMask = [.width, .height]
        bg.material = .hudWindow
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.appearance = NSAppearance(named: .darkAqua)
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 18
        bg.layer?.masksToBounds = true
        bg.layer?.backgroundColor = NSColor(calibratedRed: 0.03, green: 0.04, blue: 0.07, alpha: 0.90).cgColor
        bg.layer?.borderWidth = 1.0
        bg.layer?.borderColor = NSColor(calibratedRed: 0.0, green: 0.85, blue: 1.0, alpha: 0.35).cgColor

        calloutTitleLabel = NSTextField(labelWithString: "SoloDive · Response")
        calloutTitleLabel.frame = NSRect(x: 18, y: h - 32, width: w - 36, height: 18)
        calloutTitleLabel.font = .systemFont(ofSize: 12.0, weight: .bold)
        calloutTitleLabel.textColor = NSColor(calibratedRed: 0.30, green: 0.85, blue: 1.0, alpha: 1.0)
        bg.addSubview(calloutTitleLabel)

        calloutScrollView = NSScrollView(frame: NSRect(x: 16, y: 54, width: w - 32, height: 86))
        calloutScrollView.drawsBackground = false
        calloutScrollView.hasVerticalScroller = true
        calloutScrollView.autohidesScrollers = true
        calloutScrollView.borderType = .noBorder
        calloutScrollView.wantsLayer = true
        calloutScrollView.layer?.masksToBounds = true

        calloutTextView = NSTextView(frame: NSRect(x: 0, y: 0, width: w - 36, height: 86))
        calloutTextView.isEditable = false
        calloutTextView.isSelectable = true
        calloutTextView.drawsBackground = false
        calloutTextView.textContainerInset = NSSize(width: 2, height: 4)
        calloutTextView.isVerticallyResizable = true
        calloutTextView.isHorizontallyResizable = false
        calloutTextView.textContainer?.widthTracksTextView = true
        calloutScrollView.documentView = calloutTextView
        bg.addSubview(calloutScrollView)

        calloutButtonsStack = NSStackView(frame: NSRect(x: 18, y: 12, width: w - 36, height: 30))
        calloutButtonsStack.orientation = .horizontal
        calloutButtonsStack.spacing = 10
        calloutButtonsStack.alignment = .centerY
        bg.addSubview(calloutButtonsStack)

        calloutInputField = NSTextField(frame: NSRect(x: 18, y: 50, width: w - 36, height: 28))
        calloutInputField.placeholderString = "Reply or ask a follow-up… ⏎"
        calloutInputField.font = .systemFont(ofSize: 12.5)
        calloutInputField.textColor = .white
        calloutInputField.backgroundColor = NSColor.white.withAlphaComponent(0.08)
        calloutInputField.isBezeled = false
        calloutInputField.focusRingType = .none
        calloutInputField.wantsLayer = true
        calloutInputField.layer?.cornerRadius = 8
        calloutInputField.layer?.borderWidth = 0.8
        calloutInputField.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        calloutInputField.delegate = self
        bg.addSubview(calloutInputField)

        skydiveCalloutPanel.contentView = bg
    }

    @objc private func sendCalloutReply() {
        let text = calloutInputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        calloutInputField.stringValue = ""
        lastTaskPrompt = text
        dismissCallout()
        submitText(text, fromVoice: false)
    }

    /// Actual mid-task path. Returns false if the safety hold rejects it (no Updated, no write).
    func midTaskInstruction(_ instr: String) -> Bool {
        let trimmed = instr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if safetyStopLatched() {
            agentEventLog("MIDTASK rejected latched")
            return false
        }
        writeControlFile(paused: isPausedState, stop: false, instruction: trimmed)
        return true
    }

    @objc private func sendMidTaskInstruction() {
        let instr = cornerInstrField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instr.isEmpty else { return }
        guard midTaskInstruction(instr) else {
            // Do not clear the draft. Do not report Updated.
            cornerTitleLabel.stringValue = "Held (safety)"
            return
        }
        cornerInstrField.stringValue = ""
        cornerTitleLabel.stringValue = "Updated ✓"
        currentTodos.append(TodoItem(text: instr, done: false))
        refreshCornerTodoRows()
    }

    /// True only when a *safety* stop is on disk. Ordinary task Stop (no safety reason)
    /// does not latch this, so a later user run can still proceed.
    /// Separate durable sentinel. Ordinary Stop / queued / midtask / restart cannot remove it.
    /// Only `user_clear:true` + `stop:false` in the control file (or Roman deleting the sentinel) lifts the hold.
    private func writeSentinel(_ url: URL? = nil) {
        let target = url ?? safetySentinelURL
        // Already latched with the canonical safety reason: keep the original ts.
        // Every safetyStopLatched() poll would otherwise rewrite ts and look like a new hold.
        if let data = try? Data(contentsOf: target),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (obj["latched"] as? Bool) == true,
           (obj["reason"] as? String) == "safety-suspend-logout" {
            sawSafetyStop = true
            return
        }
        let obj: [String: Any] = [
            "latched": true,
            "reason": "safety-suspend-logout",
            "ts": Date().timeIntervalSince1970,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        atomicWrite(data, to: target)
        sawSafetyStop = true
    }

    private func sentinelLatched(_ url: URL? = nil) -> Bool {
        let target = url ?? safetySentinelURL
        guard let data = try? Data(contentsOf: target),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return (obj["latched"] as? Bool) == true
    }

    private func atomicWrite(_ data: Data, to target: URL) {
        let dir = target.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(UUID().uuidString + ".tmp")
        guard (try? data.write(to: tmp)) != nil else { return }
        if FileManager.default.fileExists(atPath: target.path) {
            if (try? FileManager.default.replaceItemAt(target, withItemAt: tmp)) == nil {
                try? FileManager.default.removeItem(at: target)
                try? FileManager.default.moveItem(at: tmp, to: target)
            }
        } else {
            try? FileManager.default.moveItem(at: tmp, to: target)
        }
    }

    func safetyStopLatched(at url: URL? = nil, sentinel: URL? = nil) -> Bool {
        let target = url ?? skydiveControlURL
        let sentURL = sentinel ?? safetySentinelURL
        // Sentinel is the durable hold. The control file cannot drop it.
        // user_clear in the control file is NOT honored (any writer could set it).
        // Roman lifts the hold by deleting the sentinel file.
        let sent = sentinelLatched(sentURL)
        if let data = try? Data(contentsOf: target),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if (obj["stop"] as? Bool) == true,
               let reason = obj["reason"] as? String, reason.contains("safety") {
                sawSafetyStop = true
                writeSentinel(sentURL)
                return true
            }
            if (obj["stop"] as? Bool) == true {
                // Plain Stop, or a writer that dropped the reason: hold stays if known.
                if sent || sawSafetyStop {
                    writeSentinel(sentURL)
                    writeControlStopTruePreservingReason(at: target)
                    return true
                }
                return false
            }
            if (obj["stop"] as? Bool) == false {
                if sent || sawSafetyStop {
                    // A writer dropped the hold after we saw it. Fail closed and restore.
                    writeSentinel(sentURL)
                    writeControlStopTruePreservingReason(at: target)
                    return true
                }
                return false
            }
        }
        if sent || sawSafetyStop {
            // Missing/unreadable/malformed control file after a known hold: fail closed.
            writeSentinel(sentURL)
            writeControlStopTruePreservingReason(at: target)
            return true
        }
        // Malformed control file with no prior hold: still fail closed (cannot prove safe).
        if FileManager.default.fileExists(atPath: target.path) {
            writeSentinel(sentURL)
            return true
        }
        // Fresh start with no control file and no sentinel.
        return false
    }

    private func writeControlStopTruePreservingReason(at target: URL) {
        var obj: [String: Any] = [
            "paused": false,
            "stop": true,
            "ts": Date().timeIntervalSince1970,
            "reason": "safety-suspend-logout",
        ]
        if let data = try? Data(contentsOf: target),
           let prev = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let reason = prev["reason"] as? String, !reason.isEmpty {
            obj["reason"] = reason
        }
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            atomicWrite(data, to: target)
        }
    }

    func writeControlFile(paused: Bool, stop: Bool, instruction: String? = nil, at url: URL? = nil, sentinel: URL? = nil) {
        let target = url ?? skydiveControlURL
        let latched = safetyStopLatched(at: target, sentinel: sentinel)
        if latched {
            // Preserve the hold. Do not write a mid-task instruction while latched.
            writeControlStopTruePreservingReason(at: target)
            agentEventLog("SAFETY-LATCH keep stop=true")
            return
        }
        var obj: [String: Any] = ["paused": paused, "stop": stop, "ts": Date().timeIntervalSince1970]
        if let instruction { obj["instruction"] = instruction }
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            atomicWrite(data, to: target)
        }
    }

    @objc private func togglePauseTask() {
        isPausedState.toggle()
        writeControlFile(paused: isPausedState, stop: false)
        cornerPauseBtn.attributedTitle = NSAttributedString(
            string: isPausedState ? "▶ Resume" : "⏸ Pause",
            attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.white]
        )
        cornerTitleLabel.stringValue = isPausedState ? "Paused" : "To Do Roller"
        orbButton.layer?.backgroundColor = isPausedState
            ? NSColor.systemOrange.withAlphaComponent(0.85).cgColor
            : NSColor(calibratedRed: 0.04, green: 0.10, blue: 0.22, alpha: 1.0).cgColor
    }

    @objc private func stopCurrentTask() {
        // Reject late thinking/history/deliver callbacks from the cancelled run.
        uiGeneration &+= 1
        abandonActiveRun(reason: "stop")
        pendingDeliverWork?.cancel()
        pendingDeliverWork = nil
        textOnlyEngine?.cancel()
        isPausedState = false
        writeControlFile(paused: false, stop: true)
        if let proc = activeWebProcess, proc.isRunning {
            proc.terminate()
        }
        activeWebProcess = nil
        stopThinkingState(doneLabel: "Stopped")
        collapseIsland()
        cornerTodoPanel.orderOut(nil)
    }

    private func showCornerTodoHUD() {
        cornerAutoHideWork?.cancel()
        let sf = (panel.screen ?? NSScreen.main)?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let w: CGFloat = 284
        let rows = max(2, min(6, currentTodos.count))
        let h: CGFloat = 92 + CGFloat(rows) * 24
        cornerTodoPanel.setFrame(NSRect(x: sf.maxX - w - 14, y: sf.maxY - h - 54, width: w, height: h), display: true)
        cornerTitleLabel.frame = NSRect(x: 14, y: h - 30, width: 112, height: 18)
        cornerTitleLabel.stringValue = "To Do Roller"
        cornerPauseBtn.frame = NSRect(x: w - 152, y: h - 35, width: 74, height: 26)
        cornerPauseBtn.attributedTitle = NSAttributedString(
            string: "⏸ Pause",
            attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.white]
        )
        cornerStopBtn.frame = NSRect(x: w - 74, y: h - 35, width: 62, height: 26)
        cornerTodoStack.frame = NSRect(x: 14, y: 40, width: w - 28, height: h - 84)
        cornerInstrField.frame = NSRect(x: 14, y: 10, width: w - 28, height: 24)
        refreshCornerTodoRows()
        cornerTodoPanel.orderFrontRegardless()
    }

    private func refreshCornerTodoRows() {
        guard cornerTodoStack != nil else { return }
        cornerTodoStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let items = currentTodos.isEmpty ? [TodoItem(text: "Preparing plan…", done: false)] : currentTodos
        var foundActive = false
        for item in items.prefix(6) {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 8
            row.alignment = .centerY

            let iconView = NSImageView()
            iconView.translatesAutoresizingMaskIntoConstraints = false
            iconView.widthAnchor.constraint(equalToConstant: 14).isActive = true
            iconView.heightAnchor.constraint(equalToConstant: 14).isActive = true

            let label = NSTextField(labelWithString: item.text)
            label.font = .systemFont(ofSize: 12.0, weight: item.done ? .regular : .medium)
            label.lineBreakMode = .byTruncatingTail

            if item.done {
                iconView.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Done")
                iconView.contentTintColor = NSColor(calibratedRed: 0.20, green: 0.78, blue: 0.35, alpha: 1.0)
                label.textColor = NSColor.white.withAlphaComponent(0.60)
            } else if !foundActive {
                foundActive = true
                iconView.image = NSImage(systemSymbolName: "circle.inset.filled", accessibilityDescription: "Now")
                iconView.contentTintColor = NSColor(calibratedRed: 0.0, green: 0.90, blue: 1.0, alpha: 1.0)
                label.textColor = NSColor.white.withAlphaComponent(0.96)
            } else {
                iconView.image = NSImage(systemSymbolName: "circle", accessibilityDescription: "Next")
                iconView.contentTintColor = NSColor.white.withAlphaComponent(0.32)
                label.textColor = NSColor.white.withAlphaComponent(0.48)
            }
            row.addArrangedSubview(iconView)
            row.addArrangedSubview(label)
            cornerTodoStack.addArrangedSubview(row)
        }
    }

    private func scheduleHideCornerHUD(delay: TimeInterval) {
        cornerAutoHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.cornerTodoPanel.orderOut(nil)
        }
        cornerAutoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func isWebTask(_ text: String) -> Bool {
        let lower = text.lowercased()
        let desktopHints = ["roblox", "finder", "xcode", "terminal", "system settings", "notes", "spotify", "slack", "discord"]
        if desktopHints.contains(where: { lower.contains($0) }) { return false }
        let webHints = ["http://", "https://", "chrome", "browser", "website", "search", "online", "ticket", "flight", "hotel", "bus ", "price", "google", ".com", ".org", ".asia", ".io"]
        return FileManager.default.isExecutableFile(atPath: skydiveWebBin.path) && webHints.contains(where: { lower.contains($0) })
    }

    private func isScreenQuestion(_ text: String) -> Bool {
        // Run Again Fresh / forced Agent! runs must not fall into the screen-reply path
        // ("PREVIOUS ANSWER" contains the "answer" hint).
        if text.hasPrefix("[FORCE FRESH RUN") { return false }
        let lower = text.lowercased()
        let actionVerbs = ["open ", "build ", "create ", "make ", "click ", "search ", "find ", "book ", "go to "]
        if actionVerbs.contains(where: { lower.hasPrefix($0) }) { return false }
        let qHints = ["reply", "answer", "discord", "slack", "email", "what is", "explain", "help me", "on my screen", "how do i", "what's this"]
        return qHints.contains(where: { lower.contains($0) })
    }

    /// Fail closed if loginwindow / SecurityAgent / System Settings is frontmost,
    /// or if we cannot read the frontmost app. Never synthesize input in that state.
    func isSystemCriticalFrontmost() -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication,
              let bid = front.bundleIdentifier else { return true }
        let blocked = [
            "com.apple.loginwindow",
            "com.apple.SecurityAgent",
            "com.apple.systempreferences",
            "com.apple.Settings",
            "com.apple.ControlCenter",
        ]
        return blocked.contains(bid)
    }

    private func redactSensitiveText(_ raw: String) -> (text: String, redactedCount: Int) {
        let patterns = [
            #"(?i)bearer\s+[A-Za-z0-9\-_\.=]{16,}"#,
            #"\b(sk|cpk|pk)-[A-Za-z0-9\-_]{16,}\b"#,
            #"\b(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b"#,
            #"\bxox[bpars]-[A-Za-z0-9\-]{16,}\b"#,
            #"\bAIza[0-9A-Za-z\-_]{25,}\b"#,
            #"\bAKIA[0-9A-Z]{16}\b"#,
            #"\beyJ[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+\b"#,
            #"\b[0-9a-f]{32,}\.[A-Za-z0-9]{10,}\b"#,
            #"\b(?:\d[ -]*?){13,19}\b"#
        ]
        var result = raw
        var count = 0
        for pat in patterns {
            if let rx = try? NSRegularExpression(pattern: pat) {
                let ns = NSRange(result.startIndex..., in: result)
                let matches = rx.numberOfMatches(in: result, range: ns)
                if matches > 0 {
                    count += matches
                    result = rx.stringByReplacingMatches(in: result, range: ns, withTemplate: "[REDACTED]")
                }
            }
        }
        return (result, count)
    }

    private func captureActiveScreenContext() -> String {
        let front = NSWorkspace.shared.frontmostApplication
        let appName = front?.localizedName ?? "Unknown App"
        var lines: [String] = ["Frontmost app: \(appName)"]

        if let pid = front?.processIdentifier, AXIsProcessTrusted() {
            let axApp = AXUIElementCreateApplication(pid)
            var focusedWin: CFTypeRef?
            AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedWin)
            if let win = focusedWin {
                var titleRef: CFTypeRef?
                AXUIElementCopyAttributeValue(win as! AXUIElement, kAXTitleAttribute as CFString, &titleRef)
                if let t = titleRef as? String, !t.isEmpty {
                    lines.append("Window title: \(t)")
                }
            }
        }

        // Vision OCR on screen capture (works whenever Screen Recording is allowed)
        let tmpShot = "/tmp/skydive_ocr_\(ProcessInfo.processInfo.processIdentifier).png"
        let sc = Process()
        sc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        sc.arguments = ["-x", "-t", "png", tmpShot]
        try? sc.run()
        sc.waitUntilExit()
        if let nsImg = NSImage(contentsOfFile: tmpShot),
           let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            var ocrTexts: [String] = []
            let req = VNRecognizeTextRequest { r, _ in
                if let obs = r.results as? [VNRecognizedTextObservation] {
                    ocrTexts = obs.compactMap { $0.topCandidates(1).first?.string }
                }
            }
            req.recognitionLevel = .fast
            let handler = VNImageRequestHandler(cgImage: cgImg, options: [:])
            try? handler.perform([req])
            if !ocrTexts.isEmpty {
                lines.append("Visible screen text:\n" + ocrTexts.prefix(45).joined(separator: " | "))
            }
        }
        try? FileManager.default.removeItem(atPath: tmpShot)
        let joined = lines.joined(separator: "\n")
        let (safeText, redactedCount) = redactSensitiveText(joined)
        if redactedCount > 0 {
            return "[Privacy Mask: \(redactedCount) sensitive token(s) redacted]\n" + safeText
        }
        return safeText
    }

    private func submitText(_ text: String, fromVoice: Bool) {
        if agentHeld || isFixtureBuild { return }
        // Safety: never synthesize a task while a system-critical surface is frontmost,
        // or while a safety-stop is latched.
        if isSystemCriticalFrontmost() {
            agentEventLog("FOCUS-GUARD reject submit")
            flashBorder(.systemRed)
            return
        }
        if safetyStopLatched() {
            agentEventLog("SAFETY-LATCH reject submit")
            return
        }
        // LANE-MANUAL: a new submit supersedes any prior manual flag. If this
        // attempt also hits unsupported AXConfirm, the flag is set again in fail().
        manualSubmit.clear()
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousFrontApp = front
        }
        dismissCallout()
        flashBorder(.systemGreen)
        input.stringValue = ""
        startThinkingState()
        collapseIsland()
        let gen = uiGeneration
        // Producer identity for Agent! delivery. Fail closed if we cannot tag.
        guard let identity = activeIdentity, identity.runID == activeRunID else {
            agentEventLog("RUN no-identity")
            stopThinkingState(doneLabel: "No run identity")
            return
        }
        let tagged = "[\(identity.tag)] \(text)"

        if tryLocalCommand(text, fromVoice: fromVoice) {
            // Local commands complete immediately; do not leave a stale thinking timer.
            guard uiGeneration == gen else { return }
            stopThinkingState(doneLabel: "Done ✓")
            scheduleHideCornerHUD(delay: 2.0)
            return
        }

        // Text-only (offline providers): no Agent! dispatch, no AX, no pasteboard RUN tag.
        // Pill already startRun'd via startThinkingState. Terminal funnels through showGenUICard.
        if taskRouteMode == .textOnly {
            runTextOnly(text: text, gen: gen)
            return
        }

        if isWebTask(text) {
            if agentHeld {
                agentEventLog("HELD suppress web")
                stopThinkingState(doneLabel: "Held")
                return
            }
            activeIsSpawnedWeb = true
            let showVisibleChrome = (cfg.visualMode ?? false)
            speak(showVisibleChrome ? "Opening browser" : "Working in background", rearm: fromVoice)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                let p = Process()
                p.executableURL = self.skydiveWebBin
                p.arguments = showVisibleChrome ? ["--visible", text] : [text]
                p.standardOutput = Pipe()
                p.standardError = Pipe()
                self.activeWebProcess = p
                try? p.run()
                p.waitUntilExit()
                self.activeWebProcess = nil
                DispatchQueue.main.async {
                    // Simultaneous history write and process-exit still present once:
                    // whichever path fires first consumes the result ID.
                    guard self.uiGeneration == gen else { return }
                    if p.terminationStatus != 0 {
                        agentEventLog("WEB fail exit=\(p.terminationStatus) run=\(self.activeRunID)")
                        self.stopThinkingState(doneLabel: "Web task failed")
                        self.scheduleHideCornerHUD(delay: 4.0)
                        return
                    }
                    if self.tryPresentSpawnedWebResult() { return }
                    // Missing terminal result is not Done. Keep watching.
                    agentEventLog("WEB exit-no-result run=\(self.activeRunID)")
                    self.startLingeringTerminalWatch(gen: gen)
                    self.islandLabel.stringValue = "Waiting for result…"
                }
            }
            return
        }

        if isScreenQuestion(text) {
            if agentHeld {
                agentEventLog("HELD suppress screen-question")
                stopThinkingState(doneLabel: "Held")
                return
            }
            let screenCtx = captureActiveScreenContext()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: agentTestDir().appendingPathComponent(".local/bin/zai-code").path)
                p.arguments = ["-p", "fast", "User is looking at their Mac screen and asked: '\(text)'. Screen context:\n\(screenCtx)\nIMPORTANT: If the user asks how to reply/respond to a client, user, or message (Discord, Slack, email, chat), output ONLY the exact ready-to-send reply text itself (natural, concise, calm tone) with NO coaching tips, NO bullet lists of advice, NO quotes, and NO meta commentary. Otherwise give a direct concise answer (max 6 short lines, plain text or simple bullets, NO markdown tables, NO # headings, NO --- dividers)."]
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = Pipe()
                try? p.run()
                p.waitUntilExit()
                let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                DispatchQueue.main.async {
                    // Late callback from a cancelled/superseded run is rejected.
                    guard self.uiGeneration == gen else {
                        agentEventLog("STALE screen-callback gen=\(gen)")
                        return
                    }
                    if out.isEmpty {
                        agentEventLog("SCREEN empty-reply run=\(self.activeRunID)")
                        self.stopThinkingState(doneLabel: "No reply")
                        self.scheduleHideCornerHUD(delay: 3.0)
                        return
                    }
                    self.stopThinkingState(doneLabel: "Ready ✓")
                    self.cornerTodoPanel.orderOut(nil)
                    let targetApp = self.previousFrontApp?.localizedName ?? "App"
                    self.showGenUICard(title: "SoloDive · Screen Reply for \(targetApp)", summary: out, preflightRepeat: false, source: .screenReply)
                }
            }
            return
        }

        // LANE-MANUAL: no automatic clipboard write on the send path. Delivery is
        // AX value-set. Copy is explicit only (Copy button / copyManualDraft).

        guard let url = findAgentURL() else {
            agentEventLog("LAUNCH no-url run=\(activeRunID)")
            stopThinkingState(doneLabel: "Agent! not found")
            scheduleHideCornerHUD(delay: 3.0)
            return
        }
        if cfg.autoSubmit && !AXIsProcessTrusted() {
            promptAccessibilityFix(force: true)
            startAccessibilitySelfDetect()
            stopThinkingState(doneLabel: "Fix Setup")
            return
        }
        let shouldSend = cfg.autoSubmit && AXIsProcessTrusted()
        // P0: background-first. Reuse exact running Agent!. No backend window pop.
        if let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "Agent.app.toddbruss" }) {
            agentEventLog("LAUNCH reuse pid=\(running.processIdentifier) run=\(activeRunID) send=\(shouldSend)")
            guard shouldSend else { return }
            guard FileManager.default.createFile(atPath: Self.deliverFlagPath, contents: nil) else {
                agentEventLog("DELIVER flag-create-fail")
                stopThinkingState(doneLabel: "Deliver flag failed")
                return
            }
            let runningPID = running.processIdentifier
            var work: DispatchWorkItem?
            work = DispatchWorkItem { [weak self] in
                guard let self, let w = work, !w.isCancelled else { return }
                defer { try? FileManager.default.removeItem(atPath: Self.deliverFlagPath) }
                guard self.uiGeneration == gen, !self.activeRunID.isEmpty else {
                    agentEventLog("DELIVER cancelled gen=\(gen)")
                    return
                }
                guard AXIsProcessTrusted() else {
                    agentEventLog("DELIVER no-ax run=\(self.activeRunID)")
                    self.promptAccessibilityFix(force: true)
                    return
                }
                guard self.isSystemCriticalFrontmost() == false else {
                    agentEventLog("FOCUS-GUARD reject deliver")
                    self.stopThinkingState(doneLabel: "Unsafe focus")
                    return
                }
                // PID must still be the exact Agent! app, not a reused PID.
                guard let app = NSRunningApplication(processIdentifier: running.processIdentifier),
                      app.bundleIdentifier == "Agent.app.toddbruss" else {
                    agentEventLog("DELIVER pid-gone-or-reused \(running.processIdentifier) run=\(self.activeRunID)")
                    self.stopThinkingState(doneLabel: "Agent! closed")
                    return
                }
                agentEventLog("DELIVER dispatch pid=\(running.processIdentifier) run=\(self.activeRunID)")
                self.deliverToAgentWindow(pid: running.processIdentifier, text: tagged, gen: gen)
            }
            self.pendingDeliverWork?.cancel()
            self.pendingDeliverWork = work
            if let w = work {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: w)
            }
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false  // P0: background-first launch. No backend window pop.
        if agentHeld {
            agentLaunchCount += 1
            agentDispatchCount += 1
            agentEventLog("HELD suppress dispatch")
            DispatchQueue.main.async { self.stopThinkingState(doneLabel: "Held") }
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] running, error in
            guard let self else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.uiGeneration == gen else {
                    agentEventLog("STALE launch-callback gen=\(gen)")
                    return
                }
                if let error {
                    agentEventLog("LAUNCH fail \(error.localizedDescription) run=\(self.activeRunID)")
                    self.stopThinkingState(doneLabel: "Launch failed")
                    self.scheduleHideCornerHUD(delay: 4.0)
                    return
                }
                guard let pid = running?.processIdentifier, pid > 0 else {
                    agentEventLog("LAUNCH no-pid run=\(self.activeRunID)")
                    self.stopThinkingState(doneLabel: "Launch failed")
                    self.scheduleHideCornerHUD(delay: 4.0)
                    return
                }
                agentEventLog("LAUNCH ok pid=\(pid) run=\(self.activeRunID) send=\(shouldSend)")
                guard shouldSend else { return }
                let launchedPID = pid
                guard FileManager.default.createFile(atPath: Self.deliverFlagPath, contents: nil) else {
                    agentEventLog("DELIVER flag-create-fail")
                    stopThinkingState(doneLabel: "Deliver flag failed")
                    return
                }
                var work: DispatchWorkItem?
                work = DispatchWorkItem { [weak self] in
                    guard let self, let w = work, !w.isCancelled else { return }
                    defer { try? FileManager.default.removeItem(atPath: Self.deliverFlagPath) }
                    guard self.uiGeneration == gen, !self.activeRunID.isEmpty else {
                        agentEventLog("DELIVER cancelled gen=\(gen)")
                        return
                    }
                    guard AXIsProcessTrusted() else {
                        agentEventLog("DELIVER no-ax run=\(self.activeRunID)")
                        self.promptAccessibilityFix(force: true)
                        return
                    }
                    guard self.isSystemCriticalFrontmost() == false else {
                        agentEventLog("FOCUS-GUARD reject deliver")
                        self.stopThinkingState(doneLabel: "Unsafe focus")
                        return
                    }
                    guard let app = NSRunningApplication(processIdentifier: launchedPID),
                          app.bundleIdentifier == "Agent.app.toddbruss" else {
                        agentEventLog("DELIVER pid-gone-or-reused \(launchedPID) run=\(self.activeRunID)")
                        self.stopThinkingState(doneLabel: "Agent! closed")
                        return
                    }
                    agentEventLog("DELIVER dispatch pid=\(launchedPID) run=\(self.activeRunID)")
                    self.deliverToAgentWindow(pid: launchedPID, text: tagged, gen: gen)
                }
                self.pendingDeliverWork?.cancel()
                self.pendingDeliverWork = work
                if let w = work {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: w)
                }
            }
        }
    }

    /// Text-only offline task path. startThinkingState already armed the pill
    /// (reducePresentation .startRun). Completion funnels through the existing
    /// showGenUICard / reducePresentation .terminal. No Agent! launch, no AX,
    /// no fake progress bars. Duplicate resultID and stale/cancelled runs never present.
    private func runTextOnly(text: String, gen: Int) {
        let runID = activeRunID
        guard !runID.isEmpty, activeIdentity != nil else {
            agentEventLog("TEXTONLY no-identity")
            stopThinkingState(doneLabel: "No run identity")
            return
        }
        // A new submit supersedes any in-flight text-only work.
        textOnlyEngine?.cancel()
        let engine = TextOnlyTaskEngine()
        engine.fakeDelaySeconds = 0.15
        // Opt-in offline routing if the store has an explicit main/fallback chain.
        // Otherwise local fake "text-only ok". Still no URLSession, no Agent!.
        if let w = RouteWire.textOnlyRuntime() {
            engine.attach(w)
        } else {
            engine.store = nil
            engine.transport = OfflineTransport()
        }
        textOnlyEngine = engine
        agentEventLog("TEXTONLY start run=\(runID) gen=\(gen) swarm=\(engine.swarmMode.rawValue)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = engine.runOnce(prompt: text)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Stale / superseded / stopped run never presents.
                guard self.uiGeneration == gen, self.activeRunID == runID else {
                    agentEventLog("TEXTONLY stale run=\(runID) gen=\(gen)")
                    return
                }
                if outcome.cancelled {
                    agentEventLog("TEXTONLY cancelled run=\(runID)")
                    return
                }
                let ok = outcome.ok
                let summary = ok ? outcome.text : (outcome.blocked ?? "text-only failed")
                let title = ok ? "SoloDive · Text-only reply" : "SoloDive · Text-only blocked"
                let presented = self.showGenUICard(
                    title: title,
                    summary: summary,
                    preflightRepeat: false,
                    source: .terminal(
                        entryID: TextOnlyTaskEngine.resultID(runID: runID),
                        runID: runID
                    )
                )
                agentEventLog("TEXTONLY present=\(presented) ok=\(ok) run=\(runID) route=\(outcome.route)")
                self.stopThinkingState(doneLabel: ok ? "Done ✓" : "Blocked")
                self.scheduleHideCornerHUD(delay: 4.0)
            }
        }
    }
}

// Production entry point lives in ProdMain.swift so fixture/test builds can link this file without launching.

#if AGENT_TEST
// LANE-QA tiny observation hook. Same-file private access only.
// No behavior change. Lets held-startup QA prove no UI/hotkey/window was built
// without launching the app or reaching into ObjC ivars.
extension AppDelegate {
    var qaUIBuilt: Bool {
        if panel != nil { return true }
        if statusItem != nil { return true }
        if visual != nil { return true }
        if hotKeyToggleRef != nil { return true }
        if hotKeyMicRef != nil { return true }
        if wizardWC != nil { return true }
        if settingsWC != nil { return true }
        if providerWC != nil { return true }
        if morphContainer != nil { return true }
        if fixtureWindow != nil { return true }
        return false
    }
    var qaHotKeysRegistered: Bool { hotKeyToggleRef != nil || hotKeyMicRef != nil }

    // LANE-B observation only. Same-file private access. No production behavior.
    var e2eUiGeneration: Int { uiGeneration }
    static func e2eIsEnterTaskField(role: String?, placeholder: String?) -> Bool {
        isEnterTaskField(role: role, placeholder: placeholder)
    }
}
#endif
