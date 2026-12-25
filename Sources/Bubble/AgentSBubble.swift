import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import CoreGraphics
import CryptoKit
import Foundation
import Speech
import Vision

#if AGENT_FIXTURE
let isFixtureBuild = true
#else
let isFixtureBuild = false
#endif
var agentLaunchCount = 0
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
    var fallbackModel: String = ""
    var liveVoice: Bool = true
    var continuousLoop: Bool = true
    var autoSubmit: Bool = true
    var speakReplies: Bool = true
    var localCommands: Bool = true
    var visualMode: Bool? = false
    var controlTarget: String = "live_mac"
    // Provider fields above are transient connection templates, not stored
    // credentials or routing configuration. The native provider store owns
    // provider metadata and endpoint-bound secrets live only in Keychain.
    enum CodingKeys: String, CodingKey {
        case liveVoice, continuousLoop, autoSubmit, speakReplies, localCommands
        case visualMode, controlTarget
    }
}

// New prefs never open or rewrite the historical plaintext-key/history file.
var configURL: URL { agentTestDir().appendingPathComponent(".solodive-ui-preferences.json") }

func loadConfig() -> BubbleConfig {
    guard let info = try? FileManager.default.attributesOfItem(atPath: configURL.path),
          info[.type] as? FileAttributeType == .typeRegular,
          (info[.size] as? NSNumber)?.intValue ?? Int.max <= 16_384,
          let data = try? Data(contentsOf: configURL),
          let cfg = try? JSONDecoder().decode(BubbleConfig.self, from: data),
          ["sandbox", "live_mac"].contains(cfg.controlTarget) else {
        return BubbleConfig()
    }
    return cfg
}

@discardableResult
func saveConfig(_ cfg: BubbleConfig) -> Bool {
    guard ["sandbox", "live_mac"].contains(cfg.controlTarget),
          let data = try? JSONEncoder().encode(cfg) else { return false }
    // A private temporary file is written with its final mode before atomic
    // replacement; no key, prompt or free-form provider template is encoded.
    let fm = FileManager.default
    let url = configURL
    if let info = try? fm.attributesOfItem(atPath: url.path),
       info[.type] as? FileAttributeType != .typeRegular { return false }
    let tmp = url.deletingLastPathComponent().appendingPathComponent(
        ".solodive-ui-preferences-" + UUID().uuidString + ".tmp")
    defer { try? fm.removeItem(at: tmp) }
    guard fm.createFile(atPath: tmp.path, contents: nil,
                        attributes: [.posixPermissions: 0o600]) else { return false }
    do {
        try data.write(to: tmp)
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: tmp, options: [.usingNewMetadataOnly])
        } else { try fm.moveItem(at: tmp, to: url) }
        return true
    } catch { return false }
}

// MARK: - Phase 1 presentation ownership

/// Shared identifiers with Agent! Cursor. Keep in sync with AgentCursor.swift.
enum AgentLink {
    /// New namespace and explicit receiver PID: never legacy broadcast.
    static let showLastReply = CompanionLaunchPolicy.showReplyName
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

/// Exact in-memory continuation scope. For remote/windowed apps we do not
/// guess account/thread from a title or same PID. Native local documents can
/// use the focused AX document URL and exact window; Discord has its stricter
/// route/account/composer proof. Text-only has no app-derived scope.
private struct LocalDocumentScope: Equatable {
    let bundleID: String
    let pid: pid_t
    let launchedAt: Date
    let bundlePath: String
    let executablePath: String
    let document: URL
    let window: AXUIElement

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.bundleID == rhs.bundleID && lhs.pid == rhs.pid
            && lhs.launchedAt == rhs.launchedAt && lhs.bundlePath == rhs.bundlePath
            && lhs.executablePath == rhs.executablePath && lhs.document == rhs.document
            && CFEqual(lhs.window, rhs.window)
    }

    static func observe(front app: NSRunningApplication) -> Self? {
        guard AXIsProcessTrusted(), !app.isTerminated, let bundle = app.bundleIdentifier,
              !DiscordInsert.isDiscordBundle(bundle), bundle != Bundle.main.bundleIdentifier,
              let launch = app.launchDate, let bp = app.bundleURL?.standardizedFileURL.path,
              let ep = app.executableURL?.standardizedFileURL.path else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard AXUIElementSetMessagingTimeout(root, 0.10) == .success else { return nil }
        func read(_ element: AXUIElement, _ attr: String) -> CFTypeRef? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success else { return nil }
            return ref
        }
        func focusedWindow() -> AXUIElement? {
            guard let ref = read(root, kAXFocusedWindowAttribute),
                  CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
            return unsafeBitCast(ref, to: AXUIElement.self)
        }
        guard let win = focusedWindow(),
              read(win, kAXRoleAttribute) as? String == "AXWindow",
              read(win, kAXSubroleAttribute) as? String == "AXStandardWindow" else { return nil }
        var modal: CFTypeRef?
        let modalErr = AXUIElementCopyAttributeValue(win, "AXModal" as CFString, &modal)
        guard modalErr == .attributeUnsupported || modalErr == .noValue
              || (modalErr == .success && modal as? Bool == false) else { return nil }
        guard let raw = read(win, kAXDocumentAttribute) else { return nil }
        let maybe: URL?
        if let u = raw as? URL { maybe = u }
        else if let str = raw as? String {
            maybe = str.hasPrefix("/") ? URL(fileURLWithPath: str) : URL(string: str)
        } else { maybe = nil }
        // Browser/web-account identity cannot be established by URL alone.
        // Unknown/remote document explicitly has no continuation scope.
        guard let document = maybe, document.isFileURL, !document.path.isEmpty,
              document.host == nil || document.host == "" || document.host == "localhost",
              let again = focusedWindow(), CFEqual(again, win),
              let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier == bundle, front.processIdentifier == app.processIdentifier,
              front.launchDate == launch, front.bundleURL?.standardizedFileURL.path == bp,
              front.executableURL?.standardizedFileURL.path == ep else { return nil }
        return Self(bundleID: bundle, pid: app.processIdentifier, launchedAt: launch,
                    bundlePath: bp, executablePath: ep, document: document.standardizedFileURL,
                    window: win)
    }
}

private enum LiveConversationScope: Equatable {
    case textOnly
    case discord(DiscordInsert.Snapshot<AXDiscordDraftTransport.Handle>)
    case localDocument(LocalDocumentScope)

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.textOnly, .textOnly): return true
        case (.discord(let a), .discord(let b)): return a.matchesOrigin(b)
        case (.localDocument(let a), .localDocument(let b)): return a == b
        default: return false
        }
    }

    var bundleID: String? {
        switch self {
        case .textOnly: return nil
        case .discord(let snap): return snap.identity.bundleID
        case .localDocument(let target): return target.bundleID
        }
    }
}

private struct ActiveConversationOrigin {
    let runID: String
    let projectPin: String
    let request: String  // literal, not the backend's tagged prompt
    let route: FollowContextRoute?
    let scope: LiveConversationScope?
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
    /// Exact owned, still-fresh Discord draft reopened only by an explicit
    /// local "insert the prior answer into Discord" request. Never executes.
    case contextualDraft(runID: String)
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
/// Selects the newest summary whose prompt begins with this run's exact
/// producer header. Tags in untrusted prompt/context body never authorize.
/// Unrelated newer summaries do not hide the matching terminal.
/// A missing tag is a fail-closed reject, never a guess from history position.
struct TerminalCorrelator {
    let identity: RunIdentity
    let knownIDs: Set<String>
    let startLastID: String?
    let startHadSummary: Bool

    /// Accept the observed wire wrapper ([[[RUN:uuid]]]) and the historical
    /// exact double-bracket form. No substring search, no malformed wrapper,
    /// no adjacent duplicate/foreign producer headers. A quoted tag later in
    /// normal task/context text belongs to that data, not producer identity.
    static func hasLeadingProducerTag(_ prompt: String, expectedTag: String) -> Bool {
        guard UpstreamStop.validRunTag(expectedTag) else { return false }
        let wrapped = "[\(expectedTag)]"
        let length: Int
        if prompt.hasPrefix(wrapped) { length = wrapped.count }
        else if prompt.hasPrefix(expectedTag) { length = expectedTag.count }
        else { return false }
        let rest = prompt.dropFirst(length)
        guard rest.isEmpty || rest.first?.isWhitespace == true else { return false }
        let firstContent = rest.drop(while: { $0.isWhitespace })
        guard !firstContent.hasPrefix("[[RUN:"), !firstContent.hasPrefix("[[[RUN:") else { return false }
        return true
    }

    func classify(_ entries: [AgentTaskEntry]) -> TerminalVerdict {
        // Newest-match first. Early exit. Same shape as the Rust candidate bench
        // without introducing FFI (real history is ~20 rows; both languages are
        // far below the 0.75 s thinking tick).
        for e in entries.reversed() {
            guard (e.isSummary ?? false) == false,
                  let summary = e.summary, !summary.isEmpty,
                  let prompt = e.prompt,
                  Self.hasLeadingProducerTag(prompt, expectedTag: identity.tag) else { continue }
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

private final class SettingsFlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class SettingsWindowController: NSWindowController {
    private var presetPopup: NSPopUpButton!
    private var urlField: NSTextField!
    private var modelField: NSTextField!
    private var fallbackField: NSTextField!
    private var targetPopup: NSPopUpButton!
    private var liveCheck: NSButton!
    private var loopCheck: NSButton!
    private var speakCheck: NSButton!
    private var localCheck: NSButton!
    private var statusField: NSTextField!
    private var onSave: (BubbleConfig) -> Void
    private var cfg: BubbleConfig

    // LANE-SET: existing Settings window gains an AI Providers section.
    // Full editing stays in ProviderSettingsWindowController (no duplicate window).
    private(set) var providersPane: ProvidersPaneView?
    private let onOpenProviders: (() -> Void)?
    private let onOpenMemory: (() -> Void)?
    private let onOpenMCP: (() -> Void)?
    private let paneStore: ProviderStore
    private var builtinProviderWC: ProviderSettingsWindowController?

    // Compact in-content sections; optional template rows collapse rather than
    // reserving an invisible band. All content scrolls above a fixed Save footer.
    private var settingsScroll: NSScrollView!
    private var settingsBody: SettingsFlippedView!
    private var isLayingOutSettings = false
    private var bodyHeading: NSTextField!
    private var templateToggle: NSButton!
    private var controlHeading: NSTextField!
    private var controlLabel: NSTextField!
    private var controlExplanation: NSTextField!
    private var managerHeading: NSTextField?
    private var memoryButton: NSButton?
    private var mcpButton: NSButton?
    private var copyButton: NSButton!
    private var saveButton: NSButton!
    private var footerLine: NSBox!
    private var legacyRevealed = false
    private var legacyViews: [NSView] = []

    init(
        config: BubbleConfig,
        onSave: @escaping (BubbleConfig) -> Void,
        openProviders: (() -> Void)? = nil,
        providerStore: ProviderStore? = nil,
        openMemory: (() -> Void)? = nil,
        openMCP: (() -> Void)? = nil
    ) {
        self.cfg = config
        self.onSave = onSave
        self.onOpenProviders = openProviders
        self.onOpenMemory = openMemory
        self.onOpenMCP = openMCP
        // Same default URL as AppDelegate.openProviderSettings. Tests inject a
        // temp-url MockSecretStore store; production uses KeychainStore.
        self.paneStore = providerStore ?? ProviderStore(secrets: KeychainStore())
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 630),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: true
        )
        win.title = "SoloDive Settings"
        win.contentMinSize = NSSize(width: 380, height: 380)
        win.center()
        super.init(window: win)
        win.delegate = self
        buildUI(win)
    }

    @objc private func openMemoryClicked() { onOpenMemory?() }
    @objc private func openMCPClicked() { onOpenMCP?() }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        window?.delegate = nil
    }

    private func buildUI(_ win: NSWindow) {
        let root = SettingsFlippedView(frame: win.contentView!.bounds)
        root.autoresizingMask = [.width, .height]
        settingsScroll = NSScrollView()
        settingsScroll.hasVerticalScroller = true
        settingsScroll.autohidesScrollers = true
        settingsScroll.borderType = .noBorder
        settingsScroll.drawsBackground = false
        settingsBody = SettingsFlippedView()
        settingsScroll.documentView = settingsBody
        root.addSubview(settingsScroll)

        func label(_ text: String, heading: Bool = false) -> NSTextField {
            let l = NSTextField(labelWithString: text)
            l.font = .systemFont(ofSize: heading ? 16 : 12.5, weight: heading ? .semibold : .medium)
            l.setAccessibilityLabel(text)
            settingsBody.addSubview(l)
            return l
        }
        func check(_ text: String) -> NSButton {
            let b = NSButton(checkboxWithTitle: text, target: nil, action: nil)
            b.setAccessibilityLabel(text)
            settingsBody.addSubview(b)
            return b
        }
        let pane = ProvidersPaneView(frame: .zero, store: paneStore,
            onOpenProviders: { [weak self] in
                if let cb = self?.onOpenProviders { cb() }
                else { self?.openBuiltinProviderWindow() }
            })
        pane.onImportLegacy = { [weak self] in self?.importLegacyFromFields() }
        // NSScrollView may draw beyond its nominal bounds when caching an
        // unshown native hierarchy. Clip the embedded provider content and
        // put its neighboring native controls above it in drawing order.
        pane.clipsToBounds = true
        settingsBody.addSubview(pane)
        providersPane = pane
        pane.showTemplateImport = legacyRevealed
        pane.onPreferredHeightChanged = { [weak self] _ in self?.layoutSettings() }
        bodyHeading = label("AI Providers", heading: true)
        templateToggle = NSButton(title:"Show advanced template…",target:self,action:#selector(toggleLegacy))
        templateToggle.bezelStyle = .rounded
        templateToggle.setAccessibilityLabel("Show advanced connection template")
        templateToggle.toolTip = "Optional preset import. No API key is imported."
        settingsBody.addSubview(templateToggle)

        let presetLabel = label("Service preset")
        presetPopup = NSPopUpButton()
        presetPopup.addItems(withTitles: ["Z.ai Coding Plan (glm-5.3-flash)", "Agnes (agnes-3.0-flash)", "Local Ollama", "Custom"])
        presetPopup.target = self; presetPopup.action = #selector(presetChanged)
        presetPopup.setAccessibilityLabel("Connection template preset")
        settingsBody.addSubview(presetPopup)
        let urlLabel = label("Connection URL")
        urlField = NSTextField(); urlField.setAccessibilityLabel("Connection template base URL")
        settingsBody.addSubview(urlField)
        let modelLabel = label("Main Model")
        modelField = NSTextField(); modelField.setAccessibilityLabel("Connection template main model")
        settingsBody.addSubview(modelField)
        let fallbackLabel = label("Backup model")
        fallbackField = NSTextField(); fallbackField.setAccessibilityLabel("Connection template fallback model")
        settingsBody.addSubview(fallbackField)
        let providerHint = NSTextField(wrappingLabelWithString:
            "Optional preset only. Import adds a disabled provider, not an API key. Use Keys & options to connect your account.")
        providerHint.font = .systemFont(ofSize: 11)
        providerHint.textColor = .secondaryLabelColor
        settingsBody.addSubview(providerHint)
        copyButton = NSButton(title: "Copy template details", target: self, action: #selector(copySummary))
        copyButton.bezelStyle = .rounded
        settingsBody.addSubview(copyButton)
        legacyViews = [presetLabel, presetPopup, urlLabel, urlField,
                       modelLabel, modelField, fallbackLabel, fallbackField, providerHint, copyButton]

        controlHeading = label("Control & voice", heading: true)
        controlLabel = label("Control mode")
        targetPopup = NSPopUpButton()
        targetPopup.addItems(withTitles: ["Mac control (Agent! when available)", "Sandbox"])
        targetPopup.setAccessibilityLabel("Control mode")
        settingsBody.addSubview(targetPopup)
        controlExplanation = NSTextField(wrappingLabelWithString:"Agent! is the separate Mac-control backend. Your text-only AI providers are managed above.")
        controlExplanation.font = .systemFont(ofSize:11)
        controlExplanation.textColor = .secondaryLabelColor
        settingsBody.addSubview(controlExplanation)
        liveCheck = check("Auto-submit spoken requests (1.4s pause)")
        loopCheck = check("Keep listening after replies")
        loopCheck.toolTip = "Say stop to end the continuous voice loop."
        speakCheck = check("Read confirmations aloud")
        localCheck = check("Allow reviewed local app opening")

        // Management actions belong to the form, never the title bar.
        if onOpenMemory != nil || onOpenMCP != nil {
            managerHeading = label("Local tools", heading: true)
            if onOpenMemory != nil {
                let b = NSButton(title: "Memory Manager…", target: self, action: #selector(openMemoryClicked))
                b.bezelStyle = .rounded; b.setAccessibilityLabel("Open Memory Manager")
                settingsBody.addSubview(b); memoryButton = b
            }
            if onOpenMCP != nil {
                let b = NSButton(title: "MCP Manager…", target: self, action: #selector(openMCPClicked))
                b.bezelStyle = .rounded; b.setAccessibilityLabel("Open MCP Manager")
                settingsBody.addSubview(b); mcpButton = b
            }
        }
        footerLine = NSBox(); footerLine.boxType = .separator
        root.addSubview(footerLine)
        saveButton = NSButton(title: "Save", target: self, action: #selector(saveClicked))
        saveButton.bezelStyle = .rounded
        saveButton.bezelColor = .controlAccentColor
        saveButton.keyEquivalent = "\r"
        saveButton.setAccessibilityLabel("Save SoloDive preferences")
        root.addSubview(saveButton)
        statusField = NSTextField(wrappingLabelWithString: "")
        statusField.font = .systemFont(ofSize: 11)
        statusField.textColor = .secondaryLabelColor
        root.addSubview(statusField)
        win.contentView = root
        syncFromConfig()
        applyLegacyHidden()
        pane.refresh()
        layoutSettings()
    }

    private func layoutSettings(resetScroll: Bool = false) {
        guard !isLayingOutSettings, let root = window?.contentView,
              settingsScroll != nil, footerLine != nil else { return }
        isLayingOutSettings = true
        defer { isLayingOutSettings = false }
        let width = root.bounds.width, height = root.bounds.height
        let footer: CGFloat = 54, pad: CGFloat = 20
        settingsScroll.frame = NSRect(x: 0, y: 0, width: width, height: max(1,height-footer))
        footerLine.frame = NSRect(x: 0, y: height-footer, width: width, height: 1)
        statusField.frame = NSRect(x: pad, y: height-footer+8, width: max(1,width-132), height: 36)
        saveButton.frame = NSRect(x: width-pad-88, y: height-footer+11, width: 88, height: 30)
        let docWidth = settingsScroll.contentSize.width
        let w = max(1, docWidth - 2*pad)
        var y: CGFloat = 18
        func place(_ view: NSView, height h: CGFloat, gap: CGFloat = 6) {
            view.frame = NSRect(x: pad, y: y, width: w, height: h)
            y += h + gap
        }
        func fieldRow(_ label: NSView, _ field: NSView) {
            let labelW: CGFloat = 112
            if w >= 325 {
                label.frame = NSRect(x: pad, y: y+4, width: labelW, height: 22)
                field.frame = NSRect(x: pad+labelW+8, y: y, width: w-labelW-8, height: 26)
                y += 32
            } else {
                place(label, height: 18, gap: 3)
                place(field, height: 26)
            }
        }
        place(bodyHeading, height: 24)
        if let pane = providersPane {
            // Give the actual provider form its current width first. Fit small
            // provider lists; bound long lists/forms with their own scroll.
            pane.frame = NSRect(x:pad,y:y,width:w,height:260)
            pane.needsLayout = true
            pane.layoutSubtreeIfNeeded()
            place(pane, height: min(320,max(150,pane.preferredContentHeight)), gap: 9)
        }
        templateToggle.frame = NSRect(x:pad,y:y,width:min(w,210),height:28)
        y += 36
        if legacyRevealed {
            for i in stride(from: 0, to: 8, by: 2) { fieldRow(legacyViews[i], legacyViews[i+1]) }
            place(legacyViews[8], height: 46)
            copyButton.frame = NSRect(x: pad, y: y, width: 170, height: 26)
            y += 36
        }
        place(controlHeading, height: 24)
        fieldRow(controlLabel, targetPopup)
        let explanationHeight = (controlExplanation.stringValue as NSString).boundingRect(with:CGSize(width:w-4,height:1000),options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:[.font:controlExplanation.font ?? NSFont.systemFont(ofSize:11)]).height
        controlExplanation.preferredMaxLayoutWidth=w
        place(controlExplanation,height:max(20,ceil(explanationHeight)+5))
        for item in [liveCheck!, loopCheck!, speakCheck!, localCheck!] {
            place(item, height: 22, gap: 4)
        }
        if let managerHeading {
            y += 8
            place(managerHeading, height: 24)
            let buttons = [memoryButton,mcpButton].compactMap { $0 }
            if buttons.count == 2 && w >= 326 {
                let buttonW = (w-10)/2
                for (i,b) in buttons.enumerated() {
                    b.frame = NSRect(x: pad+CGFloat(i)*(buttonW+10), y:y, width:buttonW,height:30)
                }
                y += 36
            } else {
                for b in buttons { place(b,height:30) }
            }
        }
        let contentHeight = y+12
        settingsBody.frame = NSRect(x:0,y:0,width:docWidth,height:contentHeight)
        // Reset only on the explicit disclosure transition to prevent clipping
        // or jumping into a now-hidden range. Ordinary resize preserves scroll.
        if resetScroll { settingsScroll.contentView.scroll(to: .zero) }
        settingsScroll.reflectScrolledClipView(settingsScroll.contentView)
    }

    private func applyLegacyHidden() {
        for view in legacyViews { view.isHidden = !legacyRevealed }
        templateToggle.title = legacyRevealed ? "Hide advanced template" : "Show advanced template…"
        templateToggle.setAccessibilityLabel(legacyRevealed ? "Hide advanced connection template" : "Show advanced connection template")
        providersPane?.showTemplateImport = legacyRevealed
        layoutSettings(resetScroll: true)
    }

    @objc private func toggleLegacy() {
        legacyRevealed.toggle()
        applyLegacyHidden()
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
            fallbackField.stringValue = ""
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
        cfg.controlTarget = targetPopup.indexOfSelectedItem == 1 ? "sandbox" : "live_mac"
        cfg.liveVoice = liveCheck.state == .on
        cfg.continuousLoop = loopCheck.state == .on
        cfg.speakReplies = speakCheck.state == .on
        cfg.localCommands = localCheck.state == .on
        guard saveConfig(cfg) else {
            statusField.stringValue = "Preferences not saved"
            return
        }
        onSave(cfg)
        statusField.stringValue = "Preferences saved"
        // Save never writes the provider store. Pane re-reads disk on next refresh.
        providersPane?.refresh()
    }

    // MARK: - LANE-SET AI Providers wiring

    private var currentPresetID: String {
        switch presetPopup.indexOfSelectedItem {
        case 0: return "zai"
        case 1: return "agnes"
        case 2: return "ollama"
        default: return "custom"
        }
    }

    /// Snapshot of current optional template fields, not legacy disk data.
    /// No key input or lookup occurs here.
    func currentLegacySnapshot() -> LegacyPresetSnapshot {
        LegacyPresetSnapshot(
            preset: currentPresetID,
            baseUrl: urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            model: modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            fallbackModel: fallbackField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            hadApiKey: false
        )
    }

    /// Internal so offline tests can drive the same path as the pane button.
    @discardableResult
    func importLegacyFromFields() -> [String] {
        guard let pane = providersPane else { return [] }
        let notes = pane.importLegacy(currentLegacySnapshot())
        if let first = notes.first {
            statusField.stringValue = first
        }
        return notes
    }

    /// Fallback only when no AppDelegate callback was injected (standalone / QA).
    /// Production openSettings always injects the existing providerWC path, so
    /// this does not create a duplicate window in the app.
    private func openBuiltinProviderWindow() {
        if builtinProviderWC == nil {
            builtinProviderWC = ProviderSettingsWindowController(
                store: paneStore,
                agentSnap: AgentRuntimeAdapter.snapshot()
            )
        }
        NSApp.activate(ignoringOtherApps: true)
        builtinProviderWC?.showWindow(nil)
        builtinProviderWC?.window?.makeKeyAndOrderFront(nil)
    }

    override func showWindow(_ sender: Any?) {
        providersPane?.refresh()
        super.showWindow(sender)
    }
}

extension SettingsWindowController: NSWindowDelegate {
    func windowDidResize(_ notification: Notification) { layoutSettings() }
    func windowDidBecomeKey(_ notification: Notification) {
        // Pick up edits made in ProviderSettingsWindowController.
        providersPane?.refresh()
    }
}

#if AGENT_TEST
// LANE-SET observation only. Same-file private access. No production behavior.
extension SettingsWindowController {
    var qaSettingsBody: NSView { settingsBody }
    var qaSettingsScroll: NSScrollView { settingsScroll }
    var qaSettingsManagerButtons: [NSButton] { [memoryButton,mcpButton].compactMap{$0} }
    var qaSettingsLegacyViews: [NSView] { legacyViews }
    var qaSettingsFooterSave: NSButton { saveButton }
    func qaSettingsLayout() { layoutSettings() }
    func qaToggleLegacy() { toggleLegacy() }
    var qaBuiltinProviderWCIsNil: Bool { builtinProviderWC == nil }
    var qaPaneExists: Bool { providersPane != nil }
    var qaOpenButtonTitle: String? { providersPane?.openButton.title }
    func qaSavePreferences() { saveClicked() }
    var qaHasLegacySecureField: Bool {
        func contains(_ view: NSView) -> Bool {
            view is NSSecureTextField || view.subviews.contains(where: contains)
        }
        return legacyViews.contains(where:contains)
    }
    var qaModernProviderKeySecure:Bool {
        guard let pane=providersPane,let key=pane.addKeyField else{return false}
        var credentialFields:[NSTextField]=[]
        func walk(_ v:NSView) {
            if let f=v as? NSTextField,f.isEditable,
               (f.accessibilityIdentifier()=="add-provider-api-key" || (f.accessibilityLabel() ?? "").lowercased().contains("api key")) {
                credentialFields.append(f)
            }
            for child in v.subviews {walk(child)}
        }
        walk(pane)
        return credentialFields.count==1 && credentialFields.first === key && key.cell is NSSecureTextFieldCell
    }
    var qaTemplateDisclosureTitle:String { templateToggle.title }
}
#endif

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

// Explicit click target for the compact readiness label, including the first
// click on a nonactivating panel. No global mouse monitor or event synthesis.
final class SetupFirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    static func make(frame: NSRect, target: AnyObject, action: Selector) -> SetupFirstClickButton {
        let button = SetupFirstClickButton(frame: frame)
        button.title = ""
        button.isBordered = false
        button.target = target
        button.action = action
        button.setAccessibilityLabel("Fix Setup — Enable Accessibility")
        button.toolTip = "Open SoloDive setup and grant Accessibility in System Settings"
        button.autoresizingMask = [.width, .height]
        button.isHidden = true
        return button
    }
}

enum SetupClickRoute: Equatable {
    case blocked, normal, showAccessibility
    static func decide(held: Bool, fixture: Bool, textOnly: Bool, trusted: Bool) -> Self {
        if held || fixture { return .blocked }
        return !textOnly && !trusted ? .showAccessibility : .normal
    }
    static let accessibilityPane = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
}

enum MissingAXSetupTrigger { case startup, explicitDesktop }
struct MissingAXSetupGate {
    private(set) var startupConsumed=false
    mutating func shouldPresent(trigger:MissingAXSetupTrigger,held:Bool,fixture:Bool,textOnly:Bool,trusted:Bool,visible:Bool)->Bool {
        guard !held,!fixture,!textOnly,!trusted else{return false}
        if trigger == .startup {
            guard !startupConsumed else{return false}
            startupConsumed=true
        }
        return !visible
    }
}

enum TextOnlyComposerGeometry {
    static func height(notch:Bool,notchHeight:CGFloat,typedOnly:Bool,normal:CGFloat)->CGFloat {
        typedOnly ? normal : (notch ? notchHeight+54 : normal)
    }
    static func topGap(notch:Bool,notchHeight:CGFloat,typedOnly:Bool)->CGFloat {
        notch ? (typedOnly ? notchHeight+4 : 0) : 6
    }
}
/// Text-only is a local text composer and separately consented provider route,
/// not a grant of Mac control. Missing AX never authorizes desktop work.
enum DesktopBoundary {
    static func permitsTask(textOnly:Bool, trusted:Bool)->Bool { textOnly || trusted }
    static func permitsDesktop(trusted:Bool)->Bool { trusted }
}
final class MagicWizardWindowController: NSWindowController {
    private var headerLabel: NSTextField!
    private var subtitleLabel: NSTextField!
    private var rowsStack: NSStackView!
    private var primaryBtn: NSButton!
    private var pollTimer: Timer?
    private var onAllReady: (() -> Void)?
    private var onUseTextOnly:(()->Void)?
    private var textOnlyBtn:NSButton!
    #if AGENT_TEST
    private var qaAXTrusted: Bool?
    private var qaPaneRequests: [String] = []
    var qaPrimaryTitle: String { primaryBtn.title }
    var qaPrimaryButton: NSButton { primaryBtn }
    var qaTextOnlyButton:NSButton { textOnlyBtn }
    var qaRequestedPanes: [String] { qaPaneRequests }
    #endif

    private struct CheckRow {
        let title: String
        let detail: String
        let ok: Bool
        let actionTitle: String
        let paneURL: String?
        let action: (() -> Void)?
    }

    init(qaSyntheticAX: Bool? = nil, onUseTextOnly:(()->Void)? = nil, onAllReady: @escaping () -> Void) {
        self.onAllReady = onAllReady
        self.onUseTextOnly = onUseTextOnly
        #if AGENT_TEST
        self.qaAXTrusted = qaSyntheticAX
        #endif
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 390),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "SoloDive Setup"
        win.isReleasedWhenClosed = false
        win.titlebarAppearsTransparent = true
        win.appearance = NSAppearance(named: .darkAqua)
        win.isOpaque = true
        win.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1)
        win.isMovableByWindowBackground = true
        win.center()
        super.init(window: win)
        buildUI()
        refresh()
    }

    func present() {
        refresh()
        showWindow(nil)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        startPolling()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { pollTimer?.invalidate() }

    private func buildUI() {
        guard let cv = window?.contentView else { return }
        // Setup instructions must remain readable over any desktop.
        // Opaque dark native surface, semantic label colors, no blur.
        let bg = NSView(frame: cv.bounds)
        bg.autoresizingMask = [.width, .height]
        bg.appearance = NSAppearance(named: .darkAqua)
        bg.wantsLayer = true
        bg.layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1).cgColor
        cv.addSubview(bg)

        headerLabel = NSTextField(labelWithString: "Checking SoloDive permissions…")
        headerLabel.frame = NSRect(x: 24, y: 326, width: 472, height: 26)
        headerLabel.font = .systemFont(ofSize: 18, weight: .bold)
        headerLabel.textColor = .labelColor
        bg.addSubview(headerLabel)

        subtitleLabel = NSTextField(labelWithString: "Accessibility is for Mac control. Text-only chat works without it.")
        subtitleLabel.frame = NSRect(x: 24, y: 302, width: 472, height: 18)
        subtitleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        bg.addSubview(subtitleLabel)

        rowsStack = NSStackView(frame: NSRect(x: 24, y: 74, width: 472, height: 224))
        rowsStack.orientation = .vertical
        rowsStack.spacing = 6
        rowsStack.alignment = .leading
        bg.addSubview(rowsStack)

        primaryBtn = NSButton(title: "Enable Accessibility", target: self, action: #selector(fixNext))
        primaryBtn.bezelStyle = .rounded
        primaryBtn.bezelColor = .controlAccentColor
        primaryBtn.frame = NSRect(x: 306, y: 20, width: 190, height: 34)
        bg.addSubview(primaryBtn)

        let closeBtn = NSButton(title: "Close", target: self, action: #selector(closeWizard))
        closeBtn.bezelStyle = .rounded
        closeBtn.frame = NSRect(x: 222, y: 20, width: 76, height: 34)
        bg.addSubview(closeBtn)

        textOnlyBtn=NSButton(title:"Use text-only chat",target:self,action:#selector(useTextOnly))
        textOnlyBtn.bezelStyle = .rounded
        textOnlyBtn.frame=NSRect(x:24,y:20,width:190,height:34)
        textOnlyBtn.setAccessibilityLabel("Use text-only chat without Accessibility")
        textOnlyBtn.toolTip="Open the text composer. Each AI request still requires provider consent."
        textOnlyBtn.isEnabled=onUseTextOnly != nil
        bg.addSubview(textOnlyBtn)
    }

    private func gatherChecks() -> [CheckRow] {
        // One observation per refresh. AGENT_TEST feeds the same production
        // five-row UI from synthetic values without touching permissions.
        let observed: (Bool, AVAuthorizationStatus, SFSpeechRecognizerAuthorizationStatus, Bool, Bool, Bool) = {
            #if AGENT_TEST
            if let trusted = qaAXTrusted {
                return (trusted, .denied, .denied, false, false, false)
            }
            #endif
            return (AXIsProcessTrusted(), AVCaptureDevice.authorizationStatus(for: .audio),
                SFSpeechRecognizer.authorizationStatus(),
                NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "Agent.app.toddbruss" },
                NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "com.local.agent-cursor-overlay" },
                CGPreflightScreenCaptureAccess())
        }()
        let (axOK, micStatus, speechStatus, agentRunning, cursorRunning, screenOK) = observed
        let micOK = micStatus == .authorized
        let speechOK = speechStatus == .authorized
        let appsOK = agentRunning && cursorRunning

        return [
            CheckRow(
                title: "SoloDive Accessibility",
                detail: axOK ? "Granted to SoloDive" : "For Mac control: add SoloDive with + and enable its switch.",
                ok: axOK,
                actionTitle: "",
                paneURL: SetupClickRoute.accessibilityPane,
                action: nil
            ),
            CheckRow(
                title: "Microphone (optional)",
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
                title: "Speech Recognition (optional)",
                detail: speechOK ? "Authorized — Live transcript ready" : "Needed only for voice transcription",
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
                title: "Screen Recording (optional)",
                detail: screenOK ? "Granted to SoloDive" : "Optional — enable separately if needed",
                ok: screenOK,
                actionTitle: "Open Settings",
                paneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
                action: nil
            ),
            CheckRow(
                title: "Companion apps (optional)",
                detail: appsOK ? "Agent! and Agent! Cursor running ✓" : "Use Open Agent! separately (may resume saved tasks)",
                ok: appsOK,
                actionTitle: "Optional",
                paneURL: nil,
                action: nil
            )
        ]
    }

    @objc private func refresh() {
        let checks = gatherChecks()
        rowsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        for (idx, item) in checks.enumerated() {
            let row = NSView(frame: NSRect(x: 0, y: 0, width: 472, height: 40))
            row.translatesAutoresizingMaskIntoConstraints = false
            row.widthAnchor.constraint(equalToConstant: 472).isActive = true
            row.heightAnchor.constraint(equalToConstant: 40).isActive = true
            row.wantsLayer = true
            row.layer?.cornerRadius = 8
            row.layer?.backgroundColor = NSColor(calibratedWhite: idx == 0 ? 0.23 : 0.18, alpha: 1).cgColor

            let badge = NSTextField(labelWithString: item.ok ? "✓" : (idx == 0 ? "⚠" : "○"))
            badge.frame = NSRect(x: 10, y: 10, width: 20, height: 20)
            badge.font = .systemFont(ofSize: 14, weight: .bold)
            badge.textColor = item.ok ? NSColor.systemGreen : (idx == 0 ? NSColor.systemOrange : NSColor.secondaryLabelColor)
            row.addSubview(badge)

            let title = NSTextField(labelWithString: item.title)
            title.frame = NSRect(x: 34, y: 20, width: idx == 0 || idx == 4 ? 426 : 300, height: 17)
            title.font = .systemFont(ofSize: 12.5, weight: .semibold)
            title.textColor = .labelColor
            row.addSubview(title)

            let detail = NSTextField(labelWithString: item.detail)
            detail.frame = NSRect(x: 34, y: 4, width: idx == 0 || idx == 4 ? 426 : 300, height: 15)
            detail.font = .systemFont(ofSize: 11, weight: .regular)
            detail.textColor = .secondaryLabelColor
            detail.lineBreakMode = .byTruncatingTail
            row.addSubview(detail)

            if idx != 0 && !item.ok && (item.action != nil || item.paneURL != nil) {
                let btn = NSButton(title: item.actionTitle, target: self, action: #selector(rowAction(_:)))
                btn.tag = idx
                btn.bezelStyle = .rounded
                btn.controlSize = .small
                btn.frame = NSRect(x: 340, y: 8, width: 124, height: 24)
                row.addSubview(btn)
            }
            rowsStack.addArrangedSubview(row)
        }

        let coreReady = checks[0].ok
        if coreReady {
            headerLabel.stringValue = "Accessibility granted ✓"
            headerLabel.textColor = NSColor.systemGreen
            primaryBtn.title = "Done — Start Using"
            onAllReady?()
        } else {
            headerLabel.stringValue = "Choose how to use SoloDive"
            headerLabel.textColor = .labelColor
            primaryBtn.title = "Enable Accessibility"
        }
    }

    @objc private func rowAction(_ sender: NSButton) {
        let checks = gatherChecks()
        guard sender.tag > 0 && sender.tag < checks.count else { return }
        let item = checks[sender.tag]
        item.action?()
        if let p = item.paneURL { openSetupPane(p) }
    }

    @objc private func useTextOnly() {
        guard let action=onUseTextOnly else{return}
        closeWizard()
        action()
    }

    @objc private func fixNext() {
        let checks = gatherChecks()
        // The primary setup action is Accessibility only; optional features
        // must receive their own explicit row click.
        guard let accessibility = checks.first, !accessibility.ok else {
            closeWizard(); return
        }
        if let p = accessibility.paneURL { openSetupPane(p) }
    }

    private func openSetupPane(_ pane: String) {
        #if AGENT_TEST
        if qaAXTrusted != nil { qaPaneRequests.append(pane); return }
        #endif
        if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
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
    /// P0 conversation continuity. Captured only after a verified same-conversation
    /// terminal. Frozen on the next follow-up. Fresh / explicitly new task resets.
    /// Never stale / abandoned / cross-project. Quote previous text as untrusted data.
    private var conversationBoundary = ConversationProjectBoundary()
    // Independent of origin/permit. Keep the exact old pin through a scope
    // switch so a not-yet-dispatched task cannot become a standalone fallback.
    private var activeTaskProjectPin: String?
    private var conversation: ScopedConversation<LiveConversationScope>?
    private var activeConversationOrigin: ActiveConversationOrigin?
    private var pendingCardFollowRequest: String?
    private var followContextDelivery: FollowContextDelivery<LiveConversationScope>?
    /// Kept solely for the text-only path after exact fresh binding/consume.
    /// Its actual outgoing text is previewed for per-task provider consent.
    private var pendingFollowEnvelope: String?
    private var currentFreshRequest: String?
    /// Read-only origin proof captured at this run's actual submit, never
    /// inferred from previousFrontApp or the app visible at completion/Copy.
    private let discordDraftTransport = AXDiscordDraftTransport()
    private var discordDraftOrigin: DiscordInsert.Origin<AXDiscordDraftTransport.Handle>?
    // Opaque shared ownership plus exact original target proof (no retained
    // raw draft/value). Unknown AX result must not be bypassed by a new task.
    private var discordUnresolved: (lease:SharedExecutionLease,
        target:DiscordInsert.Snapshot<AXDiscordDraftTransport.Handle>,expectedDigest:String)?
    private var discordOriginRunID: String?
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
    // Arrow recall stays in the current local conversation boundary only.
    // The historical on-disk raw prompt history is not imported or
    // appended. Existing config data is left untouched for explicit migration.
    private var scopedRecentPrompts: [String] = []
    private var rearmAfterTTS = false

    // Phase 1: presentation coordinator state. Main thread only.
    private var uiGeneration = 0
    private var cardToken = UUID()
    private var activeRunID = ""
    // Explicit user-selected local scope. No default capture and no history import.
    private var localHistoryScope: HistoryMemoryScope?
    private var historyCapture: (id: UUID, tag: String, scope: HistoryMemoryScope)?
    private lazy var localHistory = HistoryMemoryStore(directory: agentTestDir()
        .appendingPathComponent("Library/Application Support/SoloDive/LocalHistory", isDirectory: true))
    private var historyMemoryWC: HistoryMemoryWindowController?
    private var runTimelineWC: RunReceiptTimelineWindowController?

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
    // R21 session-local context staging. Never stored in preference/history.
    private let localContextSlot = LocalContextDraftSlot()
    private var localContextWindow: LocalContextPickerWindowController?
    // R19 read-only exact target selection and passive one-use outline.
    private var nativeTeachHost: NativeTeachHost?
    private var teachReviewWindow: TeachReviewWindowController?
    private var taskRouteMode: TaskRouteMode = TaskRouteStore.load()
    private var oneTaskModel = OneTaskModelSlot()
    private var modelPicker: OneTaskModelPicker?

    private func refreshModelPicker() {
        guard let modelPicker, taskRouteMode == .textOnly else { return }
        // load reads provider metadata only; never consult the keychain here.
        let storeURL = providerStoreForSettings().url
        let snapshot = (try? Data(contentsOf: storeURL)).flatMap { try? JSONDecoder().decode(ProviderStoreV1.self, from: $0) }
        modelPicker.reload(store: snapshot, selected: oneTaskModel.pending)
    }

    private func clearTaskModelOverride() {
        oneTaskModel.clear()
        if isIslandExpanded, !isShowingGenUI, !isTodoRolledDown { refreshModelPicker() }
    }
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
    /// P0 one in-flight executor. No silent queue. Local-only stop still blocks.
    let runGate = RunGate()
    // Explicit user takeover, not a guessed keyboard/mouse monitor. It
    // independently blocks new submissions until reviewed new-task resume.
    private var explicitTakeover = ExplicitTakeoverInterlock()
    private var takeoverMenuItem: NSMenuItem?
    /// The exact Agent! process incarnation that we attempted to submit to.
    /// Never choose a replacement running process when Stop is clicked.
    private var submittedAgentProcess: (tag: String, identity: UpstreamProcessIdentity)?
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
    private var setupClickButton: SetupFirstClickButton?
    private var missingAXSetupGate=MissingAXSetupGate()
    #if AGENT_TEST
    private var qaSetupSyntheticAX: Bool?
    private var qaSetupVisible=false
    private(set) var qaSetupPresentations=0
    func qaSetupFixture(trusted: Bool) -> SetupFirstClickButton {
        qaSetupSyntheticAX = trusted
        let button = SetupFirstClickButton.make(frame: NSRect(x:0,y:0,width:220,height:36),
                                                target:self, action:#selector(openSetupFromPill))
        button.isHidden = false
        return button
    }
    var qaSetupFixtureWizard: MagicWizardWindowController? { wizardWC }
    var qaChosenTextOnly:Bool { taskRouteMode == .textOnly }
    var qaSetupRoute:SetupClickRoute { setupClickRoute() }
    func qaRequestMissingAXSetup(_ trigger:MissingAXSetupTrigger) { presentMissingAXSetup(trigger) }
    func qaDismissSetup() { qaSetupVisible=false }
    var qaTypedOrb:Bool { orbButton?.image != nil && waveView?.isHidden == true }
    var qaVoiceOrb:Bool { orbButton?.image == nil && waveView?.isHidden == false }
    func qaChangeComposerTrust(_ trusted:Bool) { qaSetupSyntheticAX=trusted;updateReadinessGateUI() }
    func qaChangeComposerAppearance(_ appearance:NSAppearance?) {
        visual?.appearance=appearance
        updateReadinessGateUI()
    }
    // Same production panel/control tree, never shown and no startup. Mode has
    // already been selected via the actual wizard button in this fixture.
    func qaBuildTextComposer() -> (NSView,NSTextField)? {
        guard qaSetupSyntheticAX == false,taskRouteMode == .textOnly else{return nil}
        if panel==nil { buildPanel() }
        updateReadinessGateUI()
        guard let content=panel.contentView,!panel.isVisible else{return nil}
        return (content,input)
    }
    #endif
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
        // The app's own setup wizard may open in desktop mode; it never
        // automatically opens System Settings or grants permission.
        buildPanel()
        buildCornerTodoPanel()
        buildSkydiveCalloutPanel()
        buildStatusItem()
        if DesktopBoundary.permitsDesktop(trusted: AXIsProcessTrusted()) { registerHotKeys() }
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
        collapseIsland()
        panel.orderFrontRegardless()
        presentMissingAXSetup(.startup)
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
        if Thread.isMainThread {
            MainActor.assumeIsolated { nativeTeachHost?.shutDown() }
        }
        agentEventLog("TERMINATE pid=\(ProcessInfo.processInfo.processIdentifier)")
        if let m = escapeMonitor {
            NSEvent.removeMonitor(m)
            escapeMonitor = nil
        }
    }

    /// Cursor → Bubble IPC. Explicit user reopen is always permitted.
    @objc private func onShowLastReply(_ note: Notification) {
        guard !isFixtureBuild, !runGate.isBusy, !runGate.upstreamUnconfirmed,
              CompanionLaunchPolicy.acceptsShowReply(
                receiverID: Bundle.main.bundleIdentifier,
                receiverPID: ProcessInfo.processInfo.processIdentifier,
                targetID: note.userInfo?["targetBundleID"] as? String,
                targetPID: (note.userInfo?["targetPID"] as? NSNumber)?.int32Value,
                held: agentHeld) else { return }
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
        let idA = RunIdentity.make(runID: UUID().uuidString)
        let idB = RunIdentity.make(runID: UUID().uuidString)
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
        invalidateTeachPresentation("Display changed — teach cleared.")
        // All display-change / UI transitions pass through the same funnel as present/dismiss.
        // LANE-WAKE: a display change invalidates in-flight delayed UI work and
        // any frame captured on a screen that may no longer exist.
        if let tag = runGate.activeRunTag, runGate.isBusy {
            let uncertain = runGate.mayHaveDispatched || runGate.route != .agent
            if case .cancelRequested = runGate.phase {
                // No new run is permitted while Stop is pending. Preserve both
                // the exact cancellation interlock and history until its callback.
                // A display change does not itself acknowledge cancellation.
                agentEventLog("DISPLAY preserved pending cancellation")
            } else {
                _ = settleRun(tag: tag, generation: uiGeneration, success: false,
                              reason: "Desktop changed during run", uncertain: uncertain)
            }
        }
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
        clearTaskModelOverride()
        // Display/sleep invalidation also expires all prior target permits.
        conversation = nil
        activeConversationOrigin = nil
        pendingCardFollowRequest = nil
        followContextDelivery = nil
        pendingFollowEnvelope = nil
        currentFreshRequest = nil
        discordDraftOrigin = nil
        discordOriginRunID = nil
        currentCard?.onInsertDiscord = nil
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
        invalidateTeachPresentation("Sleeping — teach cleared.")
        localContextSlot.clearScope()
        if let tag = runGate.activeRunTag, runGate.isBusy {
            let uncertain = runGate.mayHaveDispatched || runGate.route != .agent
            if case .cancelRequested = runGate.phase {
                // No new run is permitted while Stop is pending. Preserve both
                // the exact cancellation interlock and history until its callback.
                // A display change does not itself acknowledge cancellation.
                agentEventLog("DISPLAY preserved pending cancellation")
            } else {
                _ = settleRun(tag: tag, generation: uiGeneration, success: false,
                              reason: "Desktop changed during run", uncertain: uncertain)
            }
        }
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

    private var noAXTypedComposer:Bool {
        guard taskRouteMode == .textOnly else{return false}
        #if AGENT_TEST
        if let trusted=qaSetupSyntheticAX {return !trusted}
        #endif
        return !AXIsProcessTrusted()
    }

    private func buildPanel() {
        let m = notchMetrics(for: NSScreen.main)
        let w: CGFloat = m.hasNotch ? 500 : expandedSize.width
        let typed=noAXTypedComposer
        let h=TextOnlyComposerGeometry.height(notch:m.hasNotch,notchHeight:m.notchH,typedOnly:typed,normal:expandedSize.height)
        let topGap=TextOnlyComposerGeometry.topGap(notch:m.hasNotch,notchHeight:m.notchH,typedOnly:typed)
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
        applyNotchAppearance(cornerRadius: m.hasNotch && !typed ? 22 : h / 2, hasNotch: m.hasNotch && !typed)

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

        let picker = OneTaskModelPicker(frame: OneTaskModelLayout.pickerFrame(width: w))
        picker.isHidden = taskRouteMode != .textOnly
        picker.refreshOnOpen = { [weak self] in self?.refreshModelPicker() }
        picker.onChoice = { [weak self] choice in
            guard let self else { return }
            guard self.taskRouteMode == .textOnly, self.isIslandExpanded,
                  !self.isShowingGenUI, !self.isTodoRolledDown, !self.agentHeld,
                  !self.explicitTakeover.pausedByUser, self.runGate.canSubmit() else {
                self.refreshModelPicker()
                return
            }
            self.oneTaskModel.pending = choice
            self.refreshModelPicker()
        }
        modelPicker = picker
        visualButton.isHidden = taskRouteMode == .textOnly
        if taskRouteMode == .textOnly { input.frame = OneTaskModelLayout.inputFrame(width: w) }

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
        visual.addSubview(picker)
        visual.addSubview(gearButton)
        refreshModelPicker()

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

        let setupButton = SetupFirstClickButton.make(frame: visual.bounds, target: self,
                                                    action: #selector(openSetupFromPill))
        visual.addSubview(setupButton)
        setupClickButton = setupButton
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
        if setupClickRoute() == .showAccessibility {
            updateReadinessGateUI()
            // Hover is not consent. Keep the visible, clickable Setup pill.
            return
        }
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

    /// Display only this exact run's local receipts; never translate planned
    /// steps or backend thought text into fabricated progress checkmarks.
    private func rebuildTodoRows() { populateReceiptRows(todoStack) }

    private func populateReceiptRows(_ stack: NSStackView?) {
        guard let stack else { return }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let snapshot = runGate.timelineSnapshot()
        let exact = activeIdentity != nil && activeIdentity?.tag == runGate.activeRunTag
        let receipts = RunReceiptText.compactReceipts(snapshot, exactCurrent: exact)
        func row(title: String, detail: String, icon: String) {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            image.widthAnchor.constraint(equalToConstant: 14).isActive = true
            image.heightAnchor.constraint(equalToConstant: 14).isActive = true
            image.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            image.contentTintColor = .secondaryLabelColor
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 11.5, weight: .medium)
            label.lineBreakMode = .byTruncatingTail
            label.textColor = .labelColor
            label.toolTip = detail
            label.setAccessibilityLabel(title + ". " + detail)
            row.addArrangedSubview(image)
            row.addArrangedSubview(label)
            stack.addArrangedSubview(row)
        }
        if receipts.isEmpty {
            if exact {
                row(title: "No observed receipts yet", detail: "Nothing is inferred", icon: "clock")
            } else {
                row(title: "Preparing local request", detail: "No dispatch confirmed for this run", icon: "clock")
            }
        } else {
            for receipt in receipts {
                row(title: RunReceiptText.title(receipt), detail: RunReceiptText.detail(receipt),
                    icon: RunReceiptText.symbol(receipt.kind))
            }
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

        let rows = 4 // bounded recent receipt list, stable geometry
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
            modelPicker?.isHidden = true
            modelPicker?.alphaValue = 0.0
            gearButton.animator().alphaValue = 0.0
            leftWingLabel.animator().alphaValue = 0.0
            islandLabel.alignment = .left
            islandLabel.animator().frame = NSRect(x: 50, y: headerY + 5, width: targetW - 70, height: 18)
            islandLabel.stringValue = "Task receipts"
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
        let typed=noAXTypedComposer
        let targetH=TextOnlyComposerGeometry.height(notch:m.hasNotch,notchHeight:m.notchH,typedOnly:typed,normal:expandedSize.height)
        let topGap=TextOnlyComposerGeometry.topGap(notch:m.hasNotch,notchHeight:m.notchH,typedOnly:typed)
        let targetFrame = NSRect(
            x: m.screenFrame.midX - targetW / 2,
            y: m.screenFrame.maxY - targetH - topGap,
            width: targetW,
            height: targetH
        )

        if focusInput {
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            panel.makeFirstResponder(input)
        } else {
            panel.orderFrontRegardless()
        }

        let rowY: CGFloat = 10
        let isText = taskRouteMode == .textOnly
        visualButton.isHidden = isText
        modelPicker?.isHidden = !isText
        modelPicker?.frame = OneTaskModelLayout.pickerFrame(width: targetW, rowY: rowY)
        modelPicker?.isEnabled = !agentHeld && !explicitTakeover.pausedByUser && runGate.canSubmit()
        refreshModelPicker()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.40
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 1.05, 0.30, 1.0)
            panel.animator().setFrame(targetFrame, display: true)
            orbButton.animator().frame = NSRect(x: 12, y: rowY, width: 38, height: 38)
            orbButton.layer?.cornerRadius = 19
            waveView.animator().frame = NSRect(x: 4, y: 4, width: 30, height: 30)
            input.animator().frame = isText
                ? OneTaskModelLayout.inputFrame(width: targetW, rowY: rowY)
                : NSRect(x: 60, y: rowY + 5, width: targetW - 176, height: 28)
            input.animator().alphaValue = 1.0
            visualButton.animator().frame = NSRect(x: targetW - 110, y: rowY + 6, width: 60, height: 26)
            visualButton.animator().alphaValue = isText ? 0.0 : 1.0
            modelPicker?.animator().alphaValue = isText ? 1.0 : 0.0
            gearButton.animator().frame = NSRect(x: targetW - 44, y: rowY + 4, width: 30, height: 30)
            gearButton.animator().alphaValue = 1.0
            leftWingLabel.animator().alphaValue = 0.0
            islandLabel.animator().alphaValue = 0.0
        }
        applyNotchAppearance(cornerRadius: m.hasNotch && !typed ? 22 : targetH / 2, hasNotch: m.hasNotch && !typed)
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

    private func abandonActiveRun(reason: String, preservingHistoryTag: String? = nil) {
        clearTaskModelOverride()
        activeTaskProjectPin = nil
        discordDraftOrigin = nil
        discordOriginRunID = nil
        conversation = nil
        activeConversationOrigin = nil
        pendingCardFollowRequest = nil
        followContextDelivery = nil
        pendingFollowEnvelope = nil
        currentFreshRequest = nil
        guard !activeRunID.isEmpty else { return }
        if let id = activeIdentity {
            abandonedTags.insert(id.tag)
            if abandonedTags.count > 16 {
                abandonedTags.remove(abandonedTags.first!)
            }
        }
        // Preserve exact owned history until the Stop callback supplies an outcome.
        // Other abandonment is uncertain, never a cancellation acknowledgement.
        if let capture = historyCapture, capture.tag != preservingHistoryTag,
           capture.id.uuidString == activeRunID {
            closeHistoryCapture(tag: capture.tag, status: .uncertain)
        }
        agentEventLog("RUN abandon run=\(activeRunID) reason=\(reason)")
        activeRunID = ""
        activeIdentity = nil
        activeRunKnownIDs = []
        pendingFollowEnvelope = nil
        lingeringWatchTimer?.invalidate()
        lingeringWatchTimer = nil
    }

    private func startThinkingState(textOnly: Bool = false, localLaunch: Bool = false) {
        let independentRoute = textOnly || localLaunch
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
        let snap = independentRoute ? HistorySnapshot(ids: [], lastID: nil, lastHadSummary: false) : loadHistorySnapshot()
        activeRunKnownIDs = snap.ids
        activeRunStartEntryID = snap.lastID
        activeRunStartHadSummary = snap.lastHadSummary
        if !independentRoute, let attrs = try? FileManager.default.attributesOfItem(atPath: agentTaskHistoryURL.path),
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

        currentTodos = independentRoute ? [] : [
            TodoItem(text: "Analyze task & context", done: false),
            TodoItem(text: "Build execution plan", done: false),
            TodoItem(text: "Run actions in target", done: false),
            TodoItem(text: "Verify & summarize", done: false)
        ]
        isPausedState = false
        submittedAgentProcess = nil
        // No untagged shared control-file reset. It could resume another run.
        showCornerTodoHUD()

        thinkingTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] t in
            guard let self, self.uiGeneration == gen else {
                t.invalidate()
                return
            }
            let elapsed = Date().timeIntervalSince(self.thinkingStartedAt)
            if independentRoute {
                // Explicit local and text-only requests never inspect Agent!
                // history/status. Only their own worker can settle the run.
                if self.isTodoRolledDown { self.rebuildTodoRows() }
                self.refreshCornerTodoRows()
                if !self.isTodoRolledDown {
                    let label: String
                    if case .cancelRequested = self.runGate.phase {
                        label = localLaunch ? "Open stop requested" : "Stopping local text request"
                    } else if localLaunch {
                        label = "Awaiting reviewed app open"
                    } else if self.runGate.timelineSnapshot().records.last?.receipts
                        .contains(where: { $0.kind == .providerConsentAccepted }) == true {
                        label = "Text request · awaiting outcome"
                    } else { label = "Awaiting text consent" }
                    self.islandLabel.stringValue = String(format: "%@ · %.0fs", label, elapsed)
                }
                return
            }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: self.agentTaskHistoryURL.path),
               let mod = attrs[.modificationDate] as? Date,
               mod != self.thinkingTaskModDate {
                self.thinkingTaskModDate = mod
                // A prompt-only append is not a terminal result. Only a NEW summary presents.
                if self.runGate.route == .agent && self.tryPresentTerminalResultForActiveRun() {
                    if let tag = self.activeIdentity?.tag {
                        self.runGate.markCompleted(runTag: tag)
                    }
                    if self.isTodoRolledDown { self.rebuildTodoRows() }
                    self.refreshCornerTodoRows()
                    self.stopThinkingState(doneLabel: "Done ✓")
                    self.scheduleHideCornerHUD(delay: 4.0)
                    return
                }
            }
            if elapsed > 60.0 {
                // P0: backend may still be running. Do not hide progress or
                // claim the task ended. Arm the lingering watch once so a late
                // terminal can still present. Stop remains available.
                if self.lingeringWatchTimer == nil {
                    self.startLingeringTerminalWatch(gen: gen)
                }
                if !self.isTodoRolledDown {
                    self.islandLabel.stringValue = String(format: "Awaiting verified result · %.0fs", elapsed)
                }
            }
            if self.isPausedState {
                if !self.isTodoRolledDown { self.islandLabel.stringValue = "Paused" }
                return
            }
            if self.runGate.route == .agent, self.runGate.mayHaveDispatched,
               self.activeIdentity?.tag == self.runGate.activeRunTag,
               let sData = Self.readBoundedPhaseStatus(at: self.skydiveStatusURL),
               let report = try? JSONDecoder().decode(BackendPhaseReport.self, from: sData),
               self.runGate.observeBackendPhase(report) {
                if self.isTodoRolledDown { self.rebuildTodoRows() }
                self.refreshCornerTodoRows()
                if !self.isTodoRolledDown {
                    let label = report.phase == .queued ? "Backend reported queued" : "Backend reported executing"
                    self.islandLabel.stringValue = String(format: "%@ · %.0fs", label, elapsed)
                }
                return
            }
            // Only local lifecycle receipts, exact-run status reports, and
            // observed terminals. No raw backend thought or planned TODO text.
            // Elapsed time is real; no fabricated progress checkmarks.
            if self.isTodoRolledDown { self.rebuildTodoRows() }
            self.refreshCornerTodoRows()
            if !self.isTodoRolledDown {
                let status: String
                switch self.runGate.phase {
                case .submitting:
                    if self.runGate.timelineSnapshot().records.last?.receipts
                        .contains(where: { $0.kind == .agentTransportAccepted }) == true {
                        status = "AX accepted · awaiting backend"
                    } else {
                        status = self.runGate.mayHaveDispatched ? "Dispatch attempted · awaiting confirmation" : "Submitting"
                    }
                case .queued: status = "Backend reported queued"
                case .executing: status = self.runGate.route == .agent ? "Backend reported executing" : "Local route active"
                case .cancelRequested: status = "Stop requested"
                default: status = "Waiting for verified result"
                }
                self.islandLabel.stringValue = String(format: "%@ · %.0fs", status, elapsed)
            }
        }
    }

    private static func readBoundedPhaseStatus(at url: URL) -> Data? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.intValue, (1...65_536).contains(size),
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 65_537), (1...65_536).contains(data.count) else { return nil }
        return data
    }

    private func stopThinkingState(doneLabel: String, sticky: Bool = false) {
        thinkingTimer?.invalidate()
        thinkingTimer = nil
        isThinkingActive = false
        waveView.setThinking(false)
        orbButton.layer?.backgroundColor = NSColor(calibratedRed: 0.14, green: 0.42, blue: 0.98, alpha: 0.95).cgColor
        visual.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        islandLabel.stringValue = explicitTakeover.pausedByUser
            ? "Taken over · \(doneLabel)" : doneLabel
        if sticky || explicitTakeover.pausedByUser { return }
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


    private func verifiedScopedRepeat(for text: String) -> ConversationContext? {
        guard let pair=conversation, pair.route == .agent,
              conversationBoundary.matches(activeTaskProjectPin),
              conversationBoundary.matches(activeConversationOrigin?.projectPin),
              pair.context.prompt == text, !ContextStore.containsCredentialLike(text),
              ContextStore.isFresh(pair.context,runID:activeRunID,project:conversationBoundary.pin,
                                   targetBundleID:pair.scope.bundleID),
              let observed=observeConversationScope(route:.agent), observed==pair.scope
        else { return nil }
        return pair.context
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
    func showGenUICard(title: String, summary: String, preflightRepeat: Bool, source: CompletionSource,
                       verifiedContextSuccess: Bool = false) -> Bool {
        // Correlation below still settles the exact backend run. A scope
        // switch only removes result content/continuity from the new scope.
        var title=title, summary=summary
        if !isFixtureBuild {
            switch source {
            case .terminal, .screenReply:
                (title,summary)=conversationBoundary.terminalDisplay(title:title,summary:summary,
                    originPin:activeTaskProjectPin)
            default: break
            }
        }
        // Consume first: a duplicate must not cancel the already-visible card's timers.
        let resultID: String
        let runID: String
        var verifiedDraftReopen = false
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
        case .contextualDraft(let run):
            guard !isFixtureBuild, let pair = conversation, pair.context.runID == run,
                  run == activeRunID, activeConversationOrigin?.runID == run,
                  conversationBoundary.matches(activeConversationOrigin?.projectPin),
                  conversationBoundary.matches(activeTaskProjectPin),
                  let tag = activeIdentity?.tag, runGate.phase == .completed(runTag: tag),
                  case .discord = pair.scope, pair.route != .textOnly,
                  ContextStore.isFresh(pair.context, runID: run, project: conversationBoundary.pin,
                                       targetBundleID: pair.scope.bundleID),
                  let origin = discordDraftOrigin, origin.isFresh(runID: run, now: Date()),
                  let now = discordDraftTransport.observe(), now.matchesOrigin(origin.snapshot),
                  summary == lastTaskSummary, !summary.isEmpty else { return false }
            verifiedDraftReopen = true
            resultID = "draft-reopen-\(UUID().uuidString)"
            runID = run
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
        // P1-5: fixture cards are Accept/Dismiss only. Production keeps Fresh/Copy.
        presVM.fixture = isFixtureBuild

        // P0-1: the reducer's armedRunID is Bubble's run UUID (startRun). Feeding
        // resultID (Agent! history id / reopen-UUID / preflight-UUID / screen-id)
        // always hit not-armed and left a Working/Stop card. Ledger dedupe already
        // consumed resultID above. Present with the armed run, or without arming.
        let resultKind: FollowResultSource
        switch source {
        case .terminal:
            reducePresentation(&presVM, .terminal(id: runID, title: title, summary: summary))
            if runGate.route == .agent { resultKind = .agentTerminal }
            else if runGate.route == .text { resultKind = .textTerminal }
            else { resultKind = .untrustedTerminal }
        case .screenReply:
            reducePresentation(&presVM, .presentNow(title: title, summary: summary))
            resultKind = .screenReply
        case .preflight:
            reducePresentation(&presVM, .presentNow(title: title, summary: summary))
            resultKind = .preflight
        case .userReopen, .contextualDraft:
            reducePresentation(&presVM, .presentNow(title: title, summary: summary))
            resultKind = .reopen
        }
        let origin = activeConversationOrigin
        let tag = activeIdentity?.tag
        let ownedPhase: Bool
        switch (resultKind, runGate.phase) {
        case (.agentTerminal, .submitting(let t, _)),
             (.agentTerminal, .queued(let t, _)),
             (.agentTerminal, .executing(let t, _)):
            ownedPhase = tag == t && runGate.mayHaveDispatched
        case (.textTerminal, .completed(let t)), (.screenReply, .completed(let t)):
            ownedPhase = tag == t
        default:
            ownedPhase = false
        }
        let ownedResult = !isFixtureBuild && !runID.isEmpty && runID == activeRunID
            && origin?.runID == runID && tag != nil && tag == runGate.activeRunTag && ownedPhase
            && conversationBoundary.matches(origin?.projectPin)
            && conversationBoundary.matches(activeTaskProjectPin)
        let safeRequest = origin.map {
            !ContextStore.containsCredentialLike($0.request) && redactSensitiveText($0.request).redactedCount == 0
        } == true
        let safePrior = safeRequest && !ContextStore.containsCredentialLike(summary)
            && redactSensitiveText(summary).redactedCount == 0
        // A reported upstream summary is still not verified success. Scope
        // matching and credential screening are necessary, never sufficient.
        let trustedResult = ContextStore.mayCapture(source: resultKind, route: origin?.route,
            owned: ownedResult && safePrior, verifiedSuccess: verifiedContextSuccess)
        if !verifiedDraftReopen { conversation = nil }
        pendingCardFollowRequest = nil
        // Fresh is a review/edit-only staging path for an explicitly owned
        // literal in this exact scope, not a replay or a context approval.
        currentFreshRequest = safeRequest &&
            (trustedResult || verifiedDraftReopen || (ownedResult && resultKind == .agentTerminal))
            ? origin?.request : nil
        if case .preflight = source,
           conversationBoundary.matches(activeTaskProjectPin),
           !ContextStore.containsCredentialLike(lastTaskPrompt) { currentFreshRequest = lastTaskPrompt }
        if trustedResult, let origin, let scope = origin.scope, let route = origin.route,
           let current = observeConversationScope(route: route), current == scope {
            conversation = ScopedConversation(
                context: ConversationContext(runID: runID,
                    prompt: ContextStore.boundedUTF8(origin.request),
                    result: ContextStore.boundedUTF8(summary),
                    project: origin.projectPin,
                    targetBundleID: scope.bundleID,
                    capturedAt: Date()),
                scope: scope, route: route
            )
        }

        let readerExpanded = presVM.readerExpanded
        let cardW: CGFloat = cardWidth(for: summary, expanded: readerExpanded)
        let cardH: CGFloat = cardHeight(for: summary, expanded: readerExpanded, width: cardW)
        let rich = buildRichCalloutAttributedString(summary)
        // Height is intrinsic from cardHeight(for:expanded:width:). No forced 420×160.

        // No fake typewriter. CompletionCardView paints the full summary.

        // Concise Skydive-style spoken lead-in (first sentence only, echo-suppressed)
        if !preflightRepeat && !verifiedDraftReopen && cfg.speakReplies && !isFixtureBuild {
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
        // Only a verified terminal for the actual captured run gets Insert.
        // It is separate from Copy and retains the immutable originating draft.
        if (trustedResult || verifiedDraftReopen), taskRouteMode != .textOnly,
           origin?.route != .textOnly, !manualSubmit.flagged,
           discordOriginRunID == runID, runID == activeRunID {
            if let origin = discordDraftOrigin,
               let bound = DiscordInsert.bind(origin: origin,
                   current: discordDraftTransport.observe(),
                   runID: runID, activeRunID: activeRunID, cardToken: cardToken,
                   draft: summary, verifiedTerminal: true) {
                card.onInsertDiscord = { [weak self, weak card] in
                    guard let self, let card else { return }
                    self.genInsertDiscord(bound, card: card)
                }
            } else {
                card.setDiscordInsertStatus("Discord target unverified — Copy only")
            }
        }
        let darkNow = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .aqua
        if presVM.dark != darkNow {
            reducePresentation(&presVM, .appearance(dark: darkNow))
        }
        card.apply(presVM)
        card.applyFollowUp(presVM)
        let actionToken = cardToken
        let dismissCurrent: () -> Void = { [weak self, weak card] in
            guard let self, let card, self.currentCard === card,
                  self.isShowingGenUI, self.cardToken == actionToken else { return }
            self.genAccept()
        }
        card.onAccept = dismissCurrent
        card.onDismiss = dismissCurrent
        let copyToken = cardToken
        card.onCopy = { [weak self, weak card] in
            guard let self, let card, self.currentCard === card,
                  self.isShowingGenUI, self.cardToken == copyToken else { return }
            self.genCopy()
        }
        let freshToken = cardToken
        card.onFresh = { [weak self, weak card] in
            guard let self, let card, self.currentCard === card,
                  self.isShowingGenUI, self.cardToken == freshToken else { return }
            self.genRunAgainFresh()
        }
        if !isFixtureBuild {
            // P1-1: deliver the typed follow-up; do not drop it on the floor.
            let followToken = cardToken
            card.onFollowUp = { [weak self, weak card] text in
                guard let self, let card, self.currentCard === card,
                      self.isShowingGenUI, self.cardToken == followToken else { return }
                self.genFollowUp(with: text)
            }
        }
        // VIS: Stop is the real cancel. Expand is the reader, not the island.
        card.onStop = { [weak self, weak card] in
            guard let self, let card, self.currentCard === card,
                  self.isShowingGenUI, self.cardToken == actionToken else { return }
            self.stopCurrentTask()
        }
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

    /// Fail-closed terminal presentation. Only an entry carrying this run's exact
    /// `[[RUN:<uuid>]]` tag may present. Unrelated, concurrent, cancelled or
    /// compacted history is never guessed into this run. User reopen remains available.
    private func tryPresentTerminalResultForActiveRun() -> Bool {
        guard !activeRunID.isEmpty, let identity = activeIdentity,
              runGate.activeRunTag == identity.tag, runGate.isBusy,
              runGate.mayHaveDispatched, [.agent, .web].contains(runGate.route) else { return false }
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
        case .present(let entryID, let summary, _):
            // The upstream history schema supplies text and a producer tag,
            // not an authoritative terminal-success receipt. Even a summary
            // saying "done" may represent a partial result or failure.
            let title = "Reported · outcome unverified"
            let presented = showGenUICard(
                title: title,
                summary: summary,
                preflightRepeat: false,
                source: .terminal(entryID: entryID, runID: activeRunID),
                verifiedContextSuccess: false
            )
            if presented {
                _ = settleReportedSummary(tag: identity.tag, generation: uiGeneration)
                stopThinkingState(doneLabel: "Outcome unverified — review Agent!", sticky: true)
                lingeringWatchTimer?.invalidate()
                lingeringWatchTimer = nil
            }
            return presented
        }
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
            guard self.runGate.route == .agent else { t.invalidate(); return }
            let presented = self.tryPresentTerminalResultForActiveRun()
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
        guard conversationBoundary.matches(activeTaskProjectPin) else { return }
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
        clearTaskModelOverride()
        let original = currentFreshRequest
        dismissCallout()
        conversation = nil
        pendingCardFollowRequest = nil
        followContextDelivery = nil
        pendingFollowEnvelope = nil
        guard let original, !original.isEmpty else {
            islandLabel.stringValue = "Original request unavailable — type a new task"
            expandIsland(focusInput: true)
            return
        }
        // Fresh is a review affordance, not permission to repeat any
        // previously side-effectful operation. The next explicit submit
        // applies current route, target, consent and run admission.
        localContextSlot.clearScope()
        discordDraftOrigin = nil
        discordOriginRunID = nil
        activeConversationOrigin = nil
        input.stringValue = original
        expandIsland(focusInput: true)
        islandLabel.stringValue = "Review original request, then submit"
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
        guard !trimmed.isEmpty else { pendingCardFollowRequest = nil; return }
        // Capture intent only. Never freeze an envelope before the actual
        // edited/submitted text and target are revalidated at submit.
        pendingCardFollowRequest = trimmed
        input.stringValue = trimmed
        if let route = ContextStore.continuationRoute(prior: conversation?.route,
               textOnlyMode: taskRouteMode == .textOnly),
           ContextStore.prepareFollow(pair: conversation, request: trimmed,
               activeRunID: activeRunID, project: conversationBoundary.pin, route: route,
               currentScope: observeConversationScope(route: route), explicitCard: true) != nil {
            islandLabel.stringValue = "Follow-up includes prior text"
        } else {
            islandLabel.stringValue = "Context unavailable — type a standalone task"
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
        let draft = lastTaskSummary
        guard !draft.isEmpty else {
            islandLabel.stringValue = "No draft to copy"
            dismissCallout()
            collapseIsland()
            return
        }
        // Copy is always clipboard-only, even when an old Discord target
        // exists. No AX prefill and no automatic paste.
        let pb = NSPasteboard.general
        pb.clearContents()
        let copied = pb.setString(draft, forType: .string)
        islandLabel.stringValue = copied ? "Copied ✓" : "Copy failed"
        dismissCallout()
        collapseIsland()
    }

    /// Explicit button-only prefill. Reject stale card/run/held state before
    /// even observing Discord. Failure stays on the card with Copy available;
    /// neither clipboard nor another application is changed as fallback.
    private func genInsertDiscord(
        _ bound: DiscordInsert.BoundDraft<AXDiscordDraftTransport.Handle>,
        card: CompletionCardView
    ) {
        guard currentCard === card, isShowingGenUI,
              cardToken == bound.cardToken, card.cardToken == bound.cardToken else { return }
        guard !isFixtureBuild, !agentHeld, !explicitTakeover.pausedByUser, !safetyStopLatched(),
              DesktopBoundary.permitsDesktop(trusted:AXIsProcessTrusted()),
              taskRouteMode != .textOnly, !manualSubmit.flagged, !isThinkingActive,
              discordOriginRunID == activeRunID,
              conversationBoundary.matches(activeTaskProjectPin),
              conversationBoundary.matches(activeConversationOrigin?.projectPin),
              let liveOrigin = discordDraftOrigin,
              liveOrigin.runID == bound.origin.runID,
              liveOrigin.snapshot.matchesOrigin(bound.origin.snapshot) else {
            card.setDiscordInsertStatus("Insert unavailable — Copy only")
            card.onInsertDiscord = nil
            card.apply(presVM)
            return
        }
        guard runGate.canSubmit(), let lease=runGate.sharedExecutionGate.acquire(.bubbleDraft) else {
            card.setDiscordInsertStatus(runGate.sharedExecutionGate.snapshot.blockMessage
                ?? "Prior owned execution unresolved — use Copy")
            card.apply(presVM)
            return
        }
        guard runGate.sharedExecutionGate.markAttempt(lease) else {
            _=runGate.sharedExecutionGate.finishWithoutAttempt(lease)
            card.setDiscordInsertStatus("Owned insertion unavailable — use Copy")
            card.apply(presVM)
            return
        }
        let result = DiscordInsert.insert(bound: bound, activeRunID: activeRunID,
                                         cardToken: cardToken, using: discordDraftTransport)
        if case .axFailed = result {
            _=runGate.sharedExecutionGate.markUnresolved(lease)
            let original=bound.origin.snapshot
            // Preserve only identity handles; not previous composer contents.
            let target=DiscordInsert.Snapshot(identity:original.identity,window:original.window,
                document:original.document,accountProof:original.accountProof,composer:original.composer,
                value:"",composerFocused:false)
            let digest=SHA256.hash(data:Data(bound.draft.utf8)).map{String(format:"%02x",$0)}.joined()
            discordUnresolved=(lease,target,digest)
        } else {
            _=runGate.sharedExecutionGate.finishVerifiedTerminal(lease)
        }
        switch result {
        case .inserted, .alreadyPresent:
            card.setDiscordInsertStatus("Draft ready — review in Discord")
        case .existingDraftPreserved:
            card.setDiscordInsertStatus("Existing draft preserved — use Copy")
        case .staleTarget, .notDiscord:
            card.setDiscordInsertStatus("Target changed — use Copy")
        case .noUniqueField:
            card.setDiscordInsertStatus("Composer not verified — use Copy")
        case .axFailed:
            card.setDiscordInsertStatus("Unconfirmed — review original composer via Resume; no retry")
        }
        // No replay after success, refusal, or uncertain side effect. Copy
        // remains a separate explicit action. A new task must bind fresh proof.
        card.onInsertDiscord = nil
        card.apply(presVM)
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
            modelPicker?.isHidden = true
            modelPicker?.alphaValue = 0.0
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
        rearmAfterTTS = rearm && cfg.liveVoice && cfg.continuousLoop && !explicitTakeover.pausedByUser
        guard cfg.speakReplies else {
            if rearmAfterTTS {
                rearmAfterTTS = false
                let gen = uiGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                    guard self.uiGeneration == gen else { return }
                    self.startListeningIfAllowed()
                }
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
        let gen = uiGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard self.uiGeneration == gen else { return }
            self.startListeningIfAllowed()
        }
    }

    private func startListeningIfAllowed() {
        guard DesktopBoundary.permitsDesktop(trusted:AXIsProcessTrusted()), !isListening, runGate.canSubmit(), !agentHeld, !explicitTakeover.pausedByUser else { return }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized &&
           SFSpeechRecognizer.authorizationStatus() == .authorized {
            startListening()
        }
    }

    @objc func toggleVoice() {
        if agentHeld || isFixtureBuild || explicitTakeover.pausedByUser { return }
        if taskRouteMode == .textOnly && !DesktopBoundary.permitsDesktop(trusted:AXIsProcessTrusted()) {
            showBubble();return // click opens typed entry, never microphone in the no-AX composer
        }
        if setupClickRoute() == .showAccessibility { openSetupFromPill(); return }
        if isListening {
            rearmAfterTTS = false
            stopListening()
            return
        }
        guard runGate.canSubmit() else {
            if let tag = runGate.activeRunTag { runGate.noteUnavailableControl(.voiceSteering, tag: tag) }
            islandLabel?.stringValue = "Live voice steering unavailable — Stop or wait"
            return
        }
        let micGeneration = uiGeneration
        SFSpeechRecognizer.requestAuthorization { auth in
            DispatchQueue.main.async {
                guard !self.agentHeld, !self.explicitTakeover.pausedByUser, self.uiGeneration == micGeneration,
                      self.runGate.canSubmit() else { return }
                guard auth == .authorized else { self.flashBorder(.systemRed); return }
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    DispatchQueue.main.async {
                        guard !self.agentHeld, !self.explicitTakeover.pausedByUser, self.uiGeneration == micGeneration,
                              self.runGate.canSubmit() else { return }
                        guard granted else { self.flashBorder(.systemRed); return }
                        self.panel.makeKeyAndOrderFront(nil)
                        self.startListening()
                    }
                }
            }
        }
    }

    private func startListening() {
        if agentHeld || explicitTakeover.pausedByUser {
            agentEventLog("HELD suppress mic")
            return
        }
        guard runGate.canSubmit() else { return }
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
        let voiceGeneration = uiGeneration
        recognitionTask = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let raw = result.bestTranscription.formattedString
                DispatchQueue.main.async {
                    guard !self.explicitTakeover.pausedByUser, self.isListening,
                          self.uiGeneration == voiceGeneration, self.recognitionRequest === req else { return }
                    if isSpokenStop(raw) || Self.explicitOwnedStopRequest(raw) {
                        self.handleExplicitStop(raw)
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
                DispatchQueue.main.async {
                    guard self.uiGeneration == voiceGeneration, self.recognitionRequest === req else { return }
                    self.stopListening()
                }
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

    /// User-reviewed local-only launch; never routed into Agent!, MCP, a
    /// subprocess, or a provider. The actual flow is injectable and tested
    /// without opening any app. Retain the executor until completion.
    @MainActor private lazy var localOpenFlow = LocalOpenFlow(
        catalog: LocalOpenCatalog.candidates(named:),
        executor: NativeLaunchExecutor(probe: NativeWorkspaceProbe(),
                                       held: { [weak self] in
                                           guard let self else { return true }
                                           return self.agentHeld || self.explicitTakeover.pausedByUser
                                       }),
        held: { [weak self] in
            guard let self else { return true }
            return self.agentHeld || self.explicitTakeover.pausedByUser
        })

    @MainActor private func reviewNativeOpen(_ candidate: LocalOpenCandidate) -> Bool {
        guard !agentHeld, !explicitTakeover.pausedByUser, !isFixtureBuild, !isSystemCriticalFrontmost(),
              let id = candidate.bundleID else { return false }
        let alert = NSAlert()
        alert.messageText = "Open \(candidate.name) in background?"
        alert.informativeText = "Exact app: \(candidate.path)\nBundle: \(id)\n\nThe app may restore its own previous sessions on startup. SoloDive will not activate it or send keyboard or mouse input."
        alert.addButton(withTitle: "Cancel")
        let open = alert.addButton(withTitle: "Open in Background")
        // Return defaults to Cancel. An explicit review click is required
        // for this exact candidate, not an old history or model instruction.
        alert.buttons.first?.keyEquivalent = "\r"
        open.keyEquivalent = ""
        return alert.runModal() == .alertSecondButtonReturn
    }

    @MainActor private func reviewBrowserNavigation(_ candidate: LocalOpenCandidate, _ request: BrowserNavigationRequest) -> Bool {
        guard !agentHeld, !explicitTakeover.pausedByUser, !isFixtureBuild, !isSystemCriticalFrontmost(),
              request.browser.accepts(candidate) else { return false }
        let alert = BrowserNavigationReview.makeAlert(candidate:candidate, request:request)
        return alert.runModal() == .alertSecondButtonReturn
    }

    @MainActor private func submitNativeOpen(_ intent: LocalOpenIntent, request: String) {
        guard DesktopBoundary.permitsDesktop(trusted:AXIsProcessTrusted()),
              taskRouteMode != .textOnly, !agentHeld, !explicitTakeover.pausedByUser, !isFixtureBuild,
              !isSystemCriticalFrontmost(), !safetyStopLatched() else { return }
        guard runGate.canSubmit() else {
            islandLabel.stringValue = "Prior run unresolved — no app opened"
            return
        }
        guard cfg.localCommands else {
            islandLabel.stringValue = "Local app commands are disabled"
            return
        }
        let localOpenProjectPin = conversationBoundary.pin
        manualSubmit.clear()
        lastTaskPrompt = request
        conversation = nil
        previousFrontApp = nil
        dismissCallout()
        input.stringValue = ""
        startThinkingState(localLaunch: true)
        activeTaskProjectPin = localOpenProjectPin
        collapseIsland()
        let gen = uiGeneration
        guard let identity = activeIdentity, identity.runID == activeRunID,
              runGate.beginSubmitting(runTag: identity.tag) else {
            stopThinkingState(doneLabel: "Local open unavailable", sticky: true)
            input.stringValue = request
            return
        }
        beginHistoryCapture(identity: identity, targetBundleID: nil)
        let tag = identity.tag
        let accepted = localOpenFlow.submit(intent: intent, gate: runGate, tag: tag,
            stillCurrent: { [weak self] in
                guard let self else { return false }
                return self.uiGeneration == gen && self.activeIdentity?.tag == tag &&
                    self.conversationBoundary.matches(localOpenProjectPin) &&
                    !self.explicitTakeover.pausedByUser && !self.isSystemCriticalFrontmost() &&
                    !self.safetyStopLatched()
            }, review: { [weak self] candidate in
                self?.reviewNativeOpen(candidate) ?? false
            }, reviewNavigation: { [weak self] candidate, request in
                self?.reviewBrowserNavigation(candidate, request) ?? false
            }, completion: { [weak self] outcome in
                guard let self, self.runGate.activeRunTag == tag,
                      self.uiGeneration == gen else { return }
                if outcome == .refused(.noConsent) && !self.runGate.mayHaveDispatched {
                    self.runGate.markCancelRequested()
                    guard self.settleHistoryCancellation(tag: tag, confirmed: true) else { return }
                    if self.conversationBoundary.matches(localOpenProjectPin) { self.input.stringValue = request }
                    self.stopThinkingState(doneLabel: self.conversationBoundary.matches(localOpenProjectPin)
                        ? outcome.label : "Previous-scope local task returned", sticky: true)
                    return
                }
                guard self.settleRun(tag: tag, generation: gen, success: outcome.successful,
                                     reason: outcome.label, uncertain: outcome.uncertain) else { return }
                let sameProject = self.conversationBoundary.matches(localOpenProjectPin)
                if !outcome.successful && sameProject { self.input.stringValue = request }
                self.stopThinkingState(doneLabel: sameProject ? outcome.label : "Previous-scope local task returned",
                                       sticky: !outcome.successful)
                self.scheduleHideCornerHUD(delay: 2.0)
            })
        if !accepted, runGate.activeRunTag == tag, uiGeneration == gen,
           !runGate.mayHaveDispatched {
            deliveryBlocked("Local open no longer authorized — nothing opened", gen: gen)
        }
    }

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = DescendingAperture.menuBarTemplate(pointSize: 16)
        statusItem.button?.image?.isTemplate = true
        statusItem.button?.image?.accessibilityDescription = "SoloDive"
        statusItem.button?.toolTip = "SoloDive — Built on Agent! Framework (⌥Space · ⌥M voice)"
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Show Bubble  (⌥Space)", action: #selector(showBubble), keyEquivalent: ""))
        let takeoverItem = NSMenuItem(title: "Take Over — stop SoloDive work", action: #selector(takeOverTask), keyEquivalent: "")
        takeoverItem.state = explicitTakeover.pausedByUser ? .on : .off
        takeoverMenuItem = takeoverItem
        menu.addItem(takeoverItem)
        menu.addItem(NSMenuItem(title: "Resume for New Task / Review Pending Open…", action: #selector(resumeForNewTask), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Teach: Select Focused Field…", action: #selector(selectNativeTeachField), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Teach: Show Reviewed Outline", action: #selector(showNativeTeachOutline), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Teach: Clear", action: #selector(clearNativeTeach), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Toggle Voice  (⌥M)", action: #selector(toggleVoice), keyEquivalent: ""))
        liveVoiceItem = NSMenuItem(title: "Live Voice Mode (auto-send)", action: #selector(toggleLiveVoice), keyEquivalent: "")
        liveVoiceItem.state = cfg.liveVoice ? .on : .off
        menu.addItem(liveVoiceItem)
        loopItem = NSMenuItem(title: "Continuous Hands-Free Loop", action: #selector(toggleLoop), keyEquivalent: "")
        loopItem.state = cfg.continuousLoop ? .on : .off
        menu.addItem(loopItem)
        autoSubmitItem = NSMenuItem(title: "Auto-Submit to Agent!", action: #selector(toggleAutoSubmit), keyEquivalent: "")
        autoSubmitItem.state = cfg.autoSubmit ? .on : .off
        menu.addItem(autoSubmitItem)
        textOnlyItem = NSMenuItem(title: "Text-only (ask before AI providers)", action: #selector(toggleTextOnly), keyEquivalent: "")
        textOnlyItem.state = taskRouteMode == .textOnly ? .on : .off
        menu.addItem(textOnlyItem)
        menu.addItem(NSMenuItem(title: "Open text-only chat (no Accessibility)", action:#selector(openTextOnlyChat), keyEquivalent:""))
        menu.addItem(NSMenuItem(title: "Selected Context… (text-only)", action: #selector(openLocalContextPicker), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Task History…", action: #selector(openTaskHistory), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Task Timeline…", action: #selector(openTaskTimeline), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Memory Manager…", action: #selector(openMemoryManager), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "MCP Manager…", action: #selector(openMCPManager), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Workflow Recipes…", action: #selector(openWorkflowRecipes), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Settings (Z.ai / Agnes / Ollama)...", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Providers & Advisory Comparison...", action: #selector(openProviderSettings), keyEquivalent: ""))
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
    @MainActor @objc func openLocalContextPicker() {
        invalidateTeachPresentation("Context selection — teach cleared.")
        guard !agentHeld, !explicitTakeover.pausedByUser, !isFixtureBuild, runGate.canSubmit() else { return }
        guard taskRouteMode == .textOnly else {
            islandLabel.stringValue = "Select Text-only mode first"
            return
        }
        if let localContextWindow {
            localContextWindow.showWindow(nil)
            return
        }
        let scopeID = localContextSlot.beginSelection()
        let controller = LocalContextPickerWindowController(scopeID: scopeID, held: { [weak self] in
            self.map { $0.agentHeld || $0.explicitTakeover.pausedByUser } ?? true
        }, onStage: { [weak self] draft in
            guard let self, !self.agentHeld, !self.explicitTakeover.pausedByUser, self.taskRouteMode == .textOnly, self.runGate.canSubmit() else { return }
            self.islandLabel.stringValue = self.localContextSlot.stage(draft)
                ? "Context ready · next text-only task" : "Context expired — select again"
        }, onClose: { [weak self] in self?.localContextWindow = nil })
        localContextWindow = controller
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
    }

    // No competing run or pending user context. Unknown external upstream
    // activity is not a safe target for teaching. The shared executor lane
    // can additionally pin its global can-begin predicate here.
    private func teachUnavailable() -> Bool {
        if !DesktopBoundary.permitsDesktop(trusted:AXIsProcessTrusted()) ||
            taskRouteMode == .textOnly || agentHeld || explicitTakeover.pausedByUser || isFixtureBuild || !runGate.canSubmit() || isSystemCriticalFrontmost() ||
            localContextSlot.hasPendingSelection() || localContextWindow != nil ||
            pendingCardFollowRequest != nil || followContextDelivery != nil || pendingFollowEnvelope != nil ||
            !(input?.stringValue.isEmpty ?? true) || !(currentCard?.followUp.stringValue.isEmpty ?? true) { return true }
        let upstream = freshUpstreamAvailability()
        return upstream != .notRunning && upstream != .idle
    }

    @MainActor private func teachHost() -> NativeTeachHost {
        if let nativeTeachHost { return nativeTeachHost }
        let held:()->Bool = { [weak self] in
            guard let self else { return true }
            return self.teachUnavailable()
        }
        let generation:()->UInt64 = {[weak self] in UInt64(bitPattern:Int64(self?.uiGeneration ?? -1))}
        let probe=NativeTeachProofProvider(workspace:NativeWorkspaceProbe(),held:held,generation:generation)
        let host=NativeTeachHost(probe:probe,surface:AppKitTeachOutlineSurface(),held:held)
        nativeTeachHost=host
        return host
    }

    @MainActor @objc func selectNativeTeachField() {
        guard !teachUnavailable() else {
            invalidateTeachPresentation("Prior task or context unresolved — teach unavailable.")
            islandLabel?.stringValue="Teach unavailable — finish task or clear pending context"
            return
        }
        teachReviewWindow?.close()
        let host=teachHost(),proof=host.selectFocused()
        let controller=TeachReviewWindowController(proof:proof,status:host.message,approve:{[weak host] id,instruction in
            host?.approve(selectionID:id,instruction:instruction,userConfirmed:true) ?? false
        },onClose:{[weak self,weak host] in
            if host?.session.reviewed == nil { host?.clearAll(reason:"Review closed.") }
            self?.teachReviewWindow=nil
        })
        teachReviewWindow=controller
        controller.showWindow(nil) // explicit user-opened own review only; no activation of target
    }

    @MainActor @objc func showNativeTeachOutline() {
        guard !teachUnavailable() else {
            invalidateTeachPresentation("Prior task or context unresolved — teach unavailable.")
            islandLabel?.stringValue="Teach unavailable — finish task or clear pending context"
            return
        }
        let host=teachHost()
        _=host.showReviewed()
        islandLabel?.stringValue=host.message
    }

    @MainActor @objc func clearNativeTeach() {
        nativeTeachHost?.clearAll()
        teachReviewWindow?.close()
    }

    private func invalidateTeachPresentation(_ reason:String) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { nativeTeachHost?.clearAll(reason:reason) }
        } else {
            DispatchQueue.main.async { [weak self] in self?.nativeTeachHost?.clearAll(reason:reason) }
        }
    }

    @objc func openTextOnlyChat() {
        guard !agentHeld,!isFixtureBuild,!explicitTakeover.pausedByUser,runGate.canSubmit() else{return}
        if taskRouteMode != .textOnly { toggleTextOnly() }
        guard taskRouteMode == .textOnly else{return}
        #if AGENT_TEST
        if qaSetupSyntheticAX != nil { return } // same mode entry; no visible UI
        #endif
        guard input != nil,panel != nil else{return}
        showBubble()
    }

    @objc func toggleTextOnly() {
        guard !agentHeld,!isFixtureBuild,!explicitTakeover.pausedByUser,runGate.canSubmit() else{return}
        invalidateTeachPresentation("Mode changed — teach cleared.")
        taskRouteMode = taskRouteMode == .textOnly ? .agent : .textOnly
        // Mode change is a new conversation scope, never implicit cross-route consent.
        conversationBoundary.invalidate()
        invalidateConversationScopeState()
        TaskRouteStore.save(taskRouteMode)
        RouteWire.optInSave(taskRouteMode == .textOnly)
        textOnlyItem?.state = taskRouteMode == .textOnly ? .on : .off
        if input != nil {
            updateReadinessGateUI()
            if isIslandExpanded, !isShowingGenUI, !isTodoRolledDown {
                expandIsland(focusInput: false)
            }
        }
        agentEventLog("TASKROUTE mode=\(taskRouteMode.rawValue)")
        if taskRouteMode == .agent { presentMissingAXSetup(.explicitDesktop) }
    }

    @objc func openSettings() {
        if agentHeld || isFixtureBuild { return }
        if settingsWC == nil {
            settingsWC = SettingsWindowController(
                config: cfg,
                onSave: { [weak self] updated in
                    guard let self else { return }
                    self.cfg = updated
                    self.liveVoiceItem.state = updated.liveVoice ? .on : .off
                    self.loopItem.state = updated.continuousLoop ? .on : .off
                },
                // Existing Providers window. No second provider window from Settings.
                openProviders: { [weak self] in self?.openProviderSettings() },
                providerStore: providerStoreForSettings(),
                openMemory: { [weak self] in self?.openMemoryManager() },
                openMCP: { [weak self] in self?.openMCPManager() }
            )
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWC?.showWindow(nil)
        settingsWC?.window?.makeKeyAndOrderFront(nil)
    }

    /// The history ledger is populated only after RunGate accepts this exact new run.
    /// Opening/reopening a result view is never an outcome or a history write.
    private func beginHistoryCapture(identity: RunIdentity, targetBundleID: String?) {
        guard runGate.activeRunTag == identity.tag, runGate.isBusy else { return }
        // A newly accepted run can supersede a previous unresolved capture only
        // as uncertain. Never infer its success/cancellation from a new run.
        if let old = historyCapture, old.tag != identity.tag {
            closeHistoryCapture(tag: old.tag, status: .uncertain)
        }
        guard let scope = localHistoryScope, localHistory.enabled(scope),
              let id = UUID(uuidString: identity.runID),
              historyCapture == nil else { return }
        do {
            try localHistory.begin(id: id, scope: scope, targetBundleID: targetBundleID)
            historyCapture = (id, identity.tag, scope)
        } catch { agentEventLog("LOCAL_HISTORY capture unavailable") }
    }

    private func closeHistoryCapture(tag: String, status: HistoryStatus) {
        guard let capture = historyCapture, tag == capture.tag else { return }
        historyCapture = nil
        do { try localHistory.finish(id: capture.id, scope: capture.scope, status: status) }
        catch { agentEventLog("LOCAL_HISTORY update unavailable") }
    }

    /// Explicit, nonactivating session receipt view. No background AX/provider
    /// reads and no new executor. Stop reuses the existing exact-run gate.
    @MainActor @objc private func openTaskTimeline() {
        guard !agentHeld, !isFixtureBuild else { return }
        if runTimelineWC == nil {
            runTimelineWC = RunReceiptTimelineWindowController(
                read: { [weak self] in
                    self?.runGate.timelineSnapshot()
                        ?? RunTimelineSnapshot(records: [], currentID: nil, omittedRuns: 0,
                                               canRequestStop: false, canPrepareNewTask: false)
                },
                requestStop: { [weak self] id in
                    guard let self, !self.agentHeld, self.runGate.canStopTimelineRun(id) else { return }
                    self.stopCurrentTask()
                },
                prepareNewInput: { [weak self] in self?.prepareNewTaskFromTimeline() })
        }
        runTimelineWC?.showTimeline()
    }

    @MainActor private func prepareNewTaskFromTimeline() {
        clearTaskModelOverride()
        // No replay, no history import, no implicit context or dispatch. The
        // user must review/type and explicitly submit a fresh request.
        guard !agentHeld, !explicitTakeover.pausedByUser, !isFixtureBuild, runGate.canSubmit(), input != nil else { return }
        let visible = input.stringValue
        let unsubmittedCardText = currentCard?.followUp.stringValue ?? ""
        let preserved = visible.isEmpty ? unsubmittedCardText : visible
        // Explicit new input must not carry staged attachments from another task.
        localContextSlot.clearScope()
        conversation = nil
        activeConversationOrigin = nil
        pendingCardFollowRequest = nil
        followContextDelivery = nil
        pendingFollowEnvelope = nil
        currentFreshRequest = nil
        discordDraftOrigin = nil
        discordOriginRunID = nil
        dismissCallout()
        input.stringValue = preserved
        runTimelineWC?.window?.close()
        showBubble()
        if preserved.isEmpty {
            islandLabel.stringValue = "New request — type and submit"
        } else {
            islandLabel.stringValue = "Existing text preserved — review before submit"
        }
    }

    private func invalidateConversationScopeState() {
        clearTaskModelOverride()
        scopedRecentPrompts.removeAll()
        historyIndex = -1
        conversation = nil
        activeConversationOrigin = nil
        if let old = pendingCardFollowRequest, input?.stringValue == old {
            input?.stringValue = ""
        }
        pendingCardFollowRequest = nil
        followContextDelivery = nil
        pendingFollowEnvelope = nil
        currentFreshRequest = nil
        discordDraftOrigin = nil
        discordOriginRunID = nil
        currentCard?.followUp.stringValue = ""
        currentCard?.onInsertDiscord = nil
        currentCard?.onCopy = nil
        currentCard?.onFresh = nil
        currentCard?.onFollowUp = nil
        // Retain active run metadata, not old card's copy/automatic reuse data.
        lastTaskSummary = ""
        manualSubmit.clear()
        // Staged and still-open context selectors cannot reattach old data.
        localContextSlot.clearScope()
        // Use the controller's explicit close path; it discards the staged
        // selection and closes its native window, never an unrelated app.
        if Thread.isMainThread {
            MainActor.assumeIsolated { localContextWindow?.close() }
        } else {
            DispatchQueue.main.async { [weak self] in self?.localContextWindow?.close() }
        }
        // activeTaskProjectPin intentionally remains the original pin until
        // abandonment/settlement so delayed delivery cannot become standalone.
    }

    private func selectConversationHistoryScope(_ scope: HistoryMemoryScope?) {
        if conversationBoundary.select(scope?.learningProject) {
            invalidateTeachPresentation("Project/session changed — teach cleared.")
            invalidateConversationScopeState()
        }
        localHistoryScope = scope
    }

    @objc private func openTaskHistory() { openHistoryMemory(.history) }
    @objc private func openMemoryManager() { openHistoryMemory(.memory) }
    private func openHistoryMemory(_ mode: HistoryMemoryWindowController.Mode) {
        guard !agentHeld, !isFixtureBuild else { return }
        if historyMemoryWC == nil {
            historyMemoryWC = HistoryMemoryWindowController(history: localHistory,
                learningDirectory: agentTestDir().appendingPathComponent(
                    "Library/Application Support/SoloDive/LocalMemory", isDirectory: true),
                onSelection: { [weak self] scope in
                    guard let self else { return }
                    if let scope, scope != self.localHistoryScope {
                        // Any records left active from a previous session are uncertain, not replayed.
                        if self.historyCapture == nil {
                            try? self.localHistory.reconcileInterrupted(scope: scope)
                        }
                    }
                    self.selectConversationHistoryScope(scope)
                })
        }
        NSApp.activate(ignoringOtherApps: true)
        historyMemoryWC?.open(mode, scope: localHistoryScope)
    }

    private var workflowRecipeWC: WorkflowRecipeWindowController?
    @MainActor @objc private func openWorkflowRecipes() {
        guard !agentHeld, !isFixtureBuild, runGate.canSubmit() else { return }
        if workflowRecipeWC == nil {
            // This user-opened manager reads a single explicitly chosen project.
            // No task is executed, no history or credential is read implicitly.
            let directory = agentTestDir().appendingPathComponent(".solodive-workflow-recipes", isDirectory: true)
            workflowRecipeWC = WorkflowRecipeWindowController(directory: directory)
        }
        NSApp.activate(ignoringOtherApps: true)
        workflowRecipeWC?.showWindow(nil)
        workflowRecipeWC?.window?.makeKeyAndOrderFront(nil)
    }

    private var mcpManagerWC: MCPManagerWindowController?
    @objc private func openMCPManager() {
        guard !agentHeld, !explicitTakeover.pausedByUser, !isFixtureBuild else { return }
        if mcpManagerWC == nil {
            // Explicit user visit only; never import another app's MCP profiles.
            // Construction reads this dedicated local file, not Keychain.
            let directory = agentTestDir().appendingPathComponent(
                "Library/Application Support/SoloDive/MCP", isDirectory: true)
            let editor = MCPConfigurationEditor(store: MCPManagerStore(directory: directory),
                                               vault: MCPKeychainVault())
            mcpManagerWC = MCPManagerWindowController(editor: editor, executionGate:runGate.sharedExecutionGate,
                canAuthorizeExecution:{[weak self] in
                    guard let self else {return false}
                    return !self.agentHeld && !self.explicitTakeover.pausedByUser && !isFixtureBuild
                })
        }
        NSApp.activate(ignoringOtherApps: true)
        mcpManagerWC?.showManager()
    }

    /// One settings-side ProviderStore so the compact pane and the existing
    /// ProviderSettingsWindowController see the same profiles and keys.
    /// KeychainStore is the settings path (RouteWire still never builds one).
    private var settingsProviderStore: ProviderStore?

    func providerStoreForSettings() -> ProviderStore {
        if let s = settingsProviderStore { return s }
        let s = ProviderStore(secrets: KeychainStore())
        settingsProviderStore = s
        return s
    }

    private var providerWC: ProviderSettingsWindowController?

    @objc func openProviderSettings() {
        if agentHeld || isFixtureBuild { return }
        if providerWC == nil {
            providerWC = ProviderSettingsWindowController(
                store: providerStoreForSettings(),
                agentSnap: AgentRuntimeAdapter.snapshot()
            )
        }
        NSApp.activate(ignoringOtherApps: true)
        providerWC?.showWindow(nil)
        providerWC?.window?.makeKeyAndOrderFront(nil)
    }

    private var hotKeyHandlerInstalled=false
    private func registerHotKeys() {
        guard DesktopBoundary.permitsDesktop(trusted:AXIsProcessTrusted()),
              !agentHeld,!isFixtureBuild,!hotKeyHandlerInstalled else{return}
        hotKeyHandlerInstalled=true
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let ptr = userData, let event else { return noErr }
            var hkID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hkID)
            let delegate = Unmanaged<AppDelegate>.fromOpaque(ptr).takeUnretainedValue()
            DispatchQueue.main.async {
                guard DesktopBoundary.permitsDesktop(trusted:AXIsProcessTrusted()) else{return}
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
        let route = setupClickRoute()
        if route == .blocked { return }
        if route == .showAccessibility { openSetupFromPill(); return }
        if panel.isVisible && isIslandExpanded {
            rearmAfterTTS = false
            stopListening()
            collapseIsland()
        } else {
            showBubble()
        }
    }

    @objc func showBubble() {
        switch setupClickRoute() {
        case .blocked: return
        case .showAccessibility: openSetupFromPill()
        case .normal:
            historyIndex = -1
            expandIsland(focusInput: true)
        }
    }

    @MainActor @objc func openAgent() {
        guard !agentHeld,!isFixtureBuild else{return}
        guard DesktopBoundary.permitsDesktop(trusted:AXIsProcessTrusted()) else {
            presentMissingAXSetup(.explicitDesktop)
            return
        }
        let plan = CompanionLaunchPolicy.decide(
            expectedID: CompanionLaunchPolicy.agentID, paths: CompanionLaunchPolicy.agentPaths,
            running: CompanionLaunchPolicy.observedRunning(), held: agentHeld,
            intent: .explicitOpen, bundleIDAt: CompanionLaunchPolicy.bundleID(at:))
        switch plan {
        case .reuse(let pid, let activates):
            guard activates, CompanionLaunchPolicy.verifiedRunning(
                expectedID: CompanionLaunchPolicy.agentID, pid: pid,
                running: CompanionLaunchPolicy.observedRunning(), held: agentHeld),
                let app = NSRunningApplication(processIdentifier: pid) else { return }
            if app.isHidden { app.unhide() }
            app.activate()
        case .launch(let url, let activates):
            guard CompanionLaunchPolicy.confirmColdAgentOpen(),
                  CompanionLaunchPolicy.decide(expectedID: CompanionLaunchPolicy.agentID,
                    paths: CompanionLaunchPolicy.agentPaths, running: CompanionLaunchPolicy.observedRunning(),
                    held: agentHeld, intent: .explicitOpen,
                    bundleIDAt: CompanionLaunchPolicy.bundleID(at:)) == plan else { return }
            NSWorkspace.shared.openApplication(at: url,
                configuration: CompanionLaunchPolicy.configuration(activates: activates),
                completionHandler: nil)
        case .blocked(let why):
            agentEventLog("OPEN AGENT blocked \(why)")
        }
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
            if !scopedRecentPrompts.isEmpty {
                historyIndex = min(scopedRecentPrompts.count - 1, historyIndex + 1)
                input.stringValue = scopedRecentPrompts[historyIndex]
            }
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            if historyIndex > 0 {
                historyIndex -= 1
                input.stringValue = scopedRecentPrompts[historyIndex]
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
        if let block = Self.deliveryGuardDecision(systemUI: isSystemCriticalFrontmost(),
                                                  genCurrent: uiGeneration, genWanted: wantGen) {
            return block
        }
        if safetyStopLatched() { return .stopLatch }
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier == "Agent.app.toddbruss",
              !app.isTerminated else {
            return .wrongApp
        }
        if !AXIsProcessTrusted() { return .noAX }
        return nil
    }

    static func deliveryGuardDecision(systemUI: Bool, genCurrent: Int, genWanted: Int) -> DeliveryBlock? {
        if systemUI { return .systemUI }
        if genCurrent != genWanted { return .staleGen }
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

    /// Pure prefill guard used for both initial and fresh post-focus reads.
    /// An unreadable value or any unrelated non-empty draft is never owned.
    static func agentDraftCanStage(_ observed: String?, outgoing: String) -> Bool {
        guard let observed, !outgoing.isEmpty else { return false }
        return observed.isEmpty || observed == outgoing
    }

    private func deliverToAgentWindow(pid: pid_t, text: String, gen: Int) {
        func fail(_ why: String) {
            guard uiGeneration == gen, let tag = activeIdentity?.tag,
                  settleRun(tag: tag, generation: gen, success: false, reason: why,
                            uncertain: runGate.mayHaveDispatched) else { return }
            agentEventLog("DELIVER fail \(why) gen=\(gen) pid=\(pid)")
            // LANE-MANUAL: uncertain / unsupported AXConfirm never falls back to
            // Return. Draft is preserved. Copy happens only on explicit user action.
            let sameProject = conversationBoundary.matches(activeTaskProjectPin)
            let manual = sameProject && !runGate.upstreamUnconfirmed
                && noteDeliveryFailure(why: why, tagged: text, userDraft: lastTaskPrompt, gen: gen)
            if sameProject, let field = input {
                // Preserve the owned user's draft only in its original scope.
                field.stringValue = lastTaskPrompt
            }
            if manual {
                stopThinkingState(doneLabel: ManualSubmit.notice, sticky: true)
                if panel != nil {
                    expandIsland(focusInput: false)
                }
                flashBorder(.systemOrange)
            } else {
                stopThinkingState(doneLabel: runGate.upstreamUnconfirmed
                                  ? "Delivery outcome unconfirmed — no retry"
                                  : "Delivery blocked: \(why)", sticky: true)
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
        guard let processPin = AXUpstreamProber.processIdentity(pid: pid),
              !runGate.mayHaveDispatched,
              freshUpstreamAvailability(expectedPID: pid) == .idle else {
            return fail("upstream state busy or unknown")
        }
        guard let startFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else {
            return fail("frontmost identity unknown")
        }
        if startFront != "Agent.app.toddbruss", startFront != Bundle.main.bundleIdentifier {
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

        // Preserve unrelated text before focus or staging. Read failures are
        // unknown, not an empty field. A verified missing AXConfirm action can
        // be offered manual Copy without first changing the upstream draft.
        var initialRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &initialRef) == .success,
              let initial = initialRef as? String, Self.agentDraftCanStage(initial, outgoing: text) else {
            return fail("upstream-draft-unverified-or-existing")
        }
        var canSet: DarwinBoolean = false
        var actions: CFArray?
        guard AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &canSet) == .success,
              canSet.boolValue, AXUIElementCopyActionNames(field, &actions) == .success,
              let actionNames = actions as? [String], actionNames.contains("AXConfirm") else {
            return fail("ax-confirm-not-success")
        }
        guard processPin.matches(AXUpstreamProber.processIdentity(pid: pid)),
              !isSystemCriticalFrontmost(), uiGeneration == gen, !safetyStopLatched() else {
            return fail("prefill-guard-changed")
        }
        // Focused + value, then read-back. No mouse click. Actual focus is read back, not inferred.
        let focusErr = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard focusErr == .success else { return fail("ax-focus \(focusErr.rawValue)") }
        guard CompanionLaunchPolicy.focusPreserved(before: startFront,
              after: NSWorkspace.shared.frontmostApplication?.bundleIdentifier) else {
            return fail("backend focus changed — no task sent")
        }
        var focusedRef: CFTypeRef?
        AXUIElementCopyAttributeValue(field, kAXFocusedAttribute as CFString, &focusedRef)
        guard let focused = focusedRef as? Bool, focused else {
            return fail("ax-focus-not-readback")
        }
        // Fresh field uniqueness, modal observation, process incarnation and
        // the ORIGINAL value after focus. Do not overwrite a changed draft.
        guard processPin.matches(AXUpstreamProber.processIdentity(pid: pid)),
              !isSystemCriticalFrontmost(), uiGeneration == gen, !safetyStopLatched(),
              let focusedSnap = snapshotAgentFields(pid: pid),
              uniqueFieldDecision(fieldCount: focusedSnap.fieldCount,
                                  anyModal: snap1.anyModal || focusedSnap.anyModal,
                                  subroleUnknown: snap1.subroleUnknown || focusedSnap.subroleUnknown,
                                  systemUI: isSystemCriticalFrontmost()) == nil,
              let stagedField = focusedSnap.field, CFEqual(stagedField, field) else {
            return fail("draft-field-changed-after-focus")
        }
        var freshDraftRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(stagedField, kAXValueAttribute as CFString, &freshDraftRef) == .success,
              let freshDraft = freshDraftRef as? String, freshDraft == initial,
              Self.agentDraftCanStage(freshDraft, outgoing: text) else {
            return fail("upstream-draft-changed-after-focus")
        }
        guard CompanionLaunchPolicy.focusPreserved(before: startFront,
              after: NSWorkspace.shared.frontmostApplication?.bundleIdentifier) else {
            return fail("focus-drift before staging — no task sent")
        }
        if freshDraft != text {
            let setErr = AXUIElementSetAttributeValue(stagedField, kAXValueAttribute as CFString, text as CFTypeRef)
            guard setErr == .success else { return fail("ax-set \(setErr.rawValue)") }
        }
        var readRef: CFTypeRef?
        AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &readRef)
        guard let read = readRef as? String, read == text else {
            return fail("ax-readback")
        }

        // Re-check at the moment of submit. No delayed closure. Fresh window tree, not stale fields.
        if isSystemCriticalFrontmost() { return fail("system-ui-at-submit") }
        if uiGeneration != gen { return fail("stale-gen-at-submit") }
        if safetyStopLatched() { return fail("stop-latch-at-submit") }
        guard CompanionLaunchPolicy.focusPreserved(before: startFront,
              after: NSWorkspace.shared.frontmostApplication?.bundleIdentifier) else {
            return fail("focus-drift — no task sent")
        }

        guard freshUpstreamAvailability(expectedPID: pid) == .idle else {
            return fail("upstream changed before submit")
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
        guard let field2 = snap2.field, CFEqual(field2, field) else {
            return fail("task-field-identity-changed-at-confirm")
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
        guard !isSystemCriticalFrontmost(), uiGeneration == gen, !safetyStopLatched(),
              CompanionLaunchPolicy.focusPreserved(before: startFront, after: NSWorkspace.shared.frontmostApplication?.bundleIdentifier),
              processPin.matches(AXUpstreamProber.processIdentity(pid: pid)),
              let tag = activeIdentity?.tag, runGate.activeRunTag == tag,
              runGate.route == .agent, runGate.isBusy, !runGate.stopRequestClaimed,
              !runGate.mayHaveDispatched else {
            return fail("submit guard changed")
        }
        submittedAgentProcess = (tag, processPin)
        runGate.recordDispatchAttempt(tag: tag)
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
            // Accepted by AX transport, but execution/queue state not yet proven.
            // Keep submitting until an exact tagged queue/execution observation.
            runGate.noteAgentTransportAccepted(tag: tag)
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

    private func setupClickRoute() -> SetupClickRoute {
        #if AGENT_TEST
        if let trusted = qaSetupSyntheticAX {
            return SetupClickRoute.decide(held:false,fixture:false,textOnly:taskRouteMode == .textOnly,trusted:trusted)
        }
        #endif
        return SetupClickRoute.decide(held: agentHeld, fixture: isFixtureBuild,
                               textOnly: taskRouteMode == .textOnly,
                               trusted: AXIsProcessTrusted())
    }

    @objc private func openSetupFromPill() {
        guard setupClickRoute() == .showAccessibility else {
            // Permission may have changed between paint and the click.
            #if AGENT_TEST
            if qaSetupSyntheticAX != nil { return }
            #endif
            updateReadinessGateUI()
            return
        }
        #if AGENT_TEST
        if qaSetupSyntheticAX != nil { openMagicWizard(); return }
        #endif
        islandCollapseWork?.cancel()
        updateReadinessGateUI()
        openMagicWizard()
        startAccessibilitySelfDetect()
    }

    func detectReadinessIssues() -> [(label: String, fix: String, pane: String)] {
        if taskRouteMode == .textOnly { return [] } // no desktop authority required
        var issues: [(String, String, String)] = []
        if !AXIsProcessTrusted() {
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
        guard input != nil, visual != nil else { return }
        // Log only transitions. Passive detection can run from hover and
        // timers; an unchanged missing grant must not flood event logs.
        if let setupButton = setupClickButton, setupButton.isHidden != ready {
            agentEventLog(ready ? "AX readiness changed ready" : "AX readiness changed missing no-prompt")
        }
        input.isEditable = ready
        setupClickButton?.isHidden = ready
        let trustedForComposer:Bool
        #if AGENT_TEST
        trustedForComposer=qaSetupSyntheticAX ?? AXIsProcessTrusted()
        #else
        trustedForComposer=AXIsProcessTrusted()
        #endif
        let typedOnly = taskRouteMode == .textOnly && !trustedForComposer
        // The no-AX composer routes the orb click to typed entry, so depict
        // typing rather than an unavailable microphone. Restore the existing
        // waveform/microphone view as soon as ordinary AX trust is granted.
        orbButton?.image = typedOnly
            ? (NSImage(systemSymbolName:"text.cursor",accessibilityDescription:"Type a request")
                ?? NSImage(systemSymbolName:"keyboard",accessibilityDescription:"Type a request"))
            : nil
        orbButton?.contentTintColor = .white
        waveView?.isHidden = typedOnly
        let lightComposer = typedOnly && visual?.effectiveAppearance.bestMatch(from:[.aqua,.darkAqua]) == .aqua
        input.textColor = lightComposer ? NSColor.black.withAlphaComponent(0.92) : .white
        gearButton?.contentTintColor = lightComposer ? NSColor.black.withAlphaComponent(0.85) : NSColor.white.withAlphaComponent(0.78)
        gearButton?.layer?.backgroundColor = lightComposer ? NSColor.black.withAlphaComponent(0.18).cgColor : NSColor.white.withAlphaComponent(0.08).cgColor
        orbButton?.setAccessibilityLabel(typedOnly ? "Type a text-only request" : "Speak a request")
        orbButton?.toolTip = ready
            ? (typedOnly ? "Click to type a text-only request" : "Click or press ⌥M to talk")
            : "Fix Setup — choose text-only or grant Accessibility"
        if ready {
            input.placeholderString = taskRouteMode == .textOnly ? "Ask in text-only mode…" : "Ask SoloDive…"
            if islandLabel.stringValue == "Fix Setup" {
                islandLabel.stringValue = "Ready ✓"
                visual.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            }
        } else {
            input.placeholderString = "Accessibility required — click Fix Setup"
            islandLabel.stringValue = "Fix Setup"
            if isIslandExpanded && !isThinkingActive && !isListening { collapseIsland() }
            visual.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.85).cgColor
        }
    }

    private func startAccessibilitySelfDetect() {
        updateReadinessGateUI()
        // Passive poll. No prompt, no Agent! open, no wizard force at startup.
        accessibilityMonitorTimer?.invalidate()
        accessibilityMonitorTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            guard !self.agentHeld, !isFixtureBuild else { t.invalidate(); self.accessibilityMonitorTimer = nil; return }
            self.updateReadinessGateUI()
            if DesktopBoundary.permitsDesktop(trusted:AXIsProcessTrusted()) {
                self.registerHotKeys()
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

    private func presentMissingAXSetup(_ trigger:MissingAXSetupTrigger) {
        let trusted:Bool
        let shown:Bool
        #if AGENT_TEST
        trusted = qaSetupSyntheticAX ?? AXIsProcessTrusted()
        shown = qaSetupSyntheticAX != nil ? qaSetupVisible : wizardWC?.window?.isVisible == true
        #else
        trusted = AXIsProcessTrusted()
        shown = wizardWC?.window?.isVisible == true
        #endif
        guard missingAXSetupGate.shouldPresent(trigger:trigger,held:agentHeld,fixture:isFixtureBuild,
                textOnly:taskRouteMode == .textOnly,trusted:trusted,visible:shown) else{return}
        openMagicWizard()
    }

    @objc private func openMagicWizard() {
        #if AGENT_TEST
        if let trust = qaSetupSyntheticAX {
            // Real controller and view construction; no activation or poll.
            if wizardWC == nil {
                wizardWC = MagicWizardWindowController(qaSyntheticAX:trust,onUseTextOnly:{[weak self] in self?.openTextOnlyChat()}) {}
            }
            qaSetupVisible=true
            qaSetupPresentations += 1
            return
        }
        #endif
        guard !agentHeld, !isFixtureBuild else { return }
        if wizardWC == nil {
            wizardWC = MagicWizardWindowController(onUseTextOnly:{[weak self] in self?.openTextOnlyChat()}) { [weak self] in
                self?.updateReadinessGateUI()
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        wizardWC?.present()
    }

    private func promptAccessibilityFix(force: Bool) {
        let issues = detectReadinessIssues()
        guard !issues.isEmpty else { return }

        stopThinkingState(doneLabel: "Fix Setup")
        updateReadinessGateUI()
        guard force || !didShowAXGuideThisSession else { return }
        didShowAXGuideThisSession = true
        presentMissingAXSetup(.explicitDesktop)
    }

    static func explicitStopTargetsOwnedRun(_ gate: RunGate) -> Bool {
        gate.activeRunTag != nil && (gate.isBusy || gate.upstreamUnconfirmed)
    }

    static func explicitOwnedStopRequest(_ raw: String) -> Bool {
        let clean = raw.precomposedStringWithCanonicalMapping.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        // "Stop listening", "mute mic", "quiet" and "pause" are not
        // authorization to cancel an upstream task.
        return ["stop", "cancel", "abort", "nevermind", "never mind",
                "停止", "取消", "중지", "취소", "стоп", "отмена"].contains(clean)
    }

    private func handleExplicitStop(_ raw: String) {
        clearTaskModelOverride()
        rearmAfterTTS = false
        input.stringValue = ""
        stopListening()
        if Self.explicitOwnedStopRequest(raw), Self.explicitStopTargetsOwnedRun(runGate) {
            stopCurrentTask()
        } else {
            // Local mic dismissal only: do not claim external cancellation.
            collapseIsland()
        }
    }

    private func submit(fromVoice: Bool) {
        stopListening()
        if explicitTakeover.pausedByUser {
            islandLabel.stringValue = "Taken over — choose Resume for New Task"
            return
        }
        let text = cleanTranscript(input.stringValue)
        if isSpokenStop(text) || Self.explicitOwnedStopRequest(text) {
            handleExplicitStop(text)
            return
        }
        guard !text.isEmpty else {
            collapseIsland()
            return
        }
        // A direct local-open intent or unsupported legacy helper is handled
        // before any Agent! readiness wizard, history lookup or upstream probe.
        if LocalOpenEntrypoint.decide(text: text, textOnly: taskRouteMode == .textOnly,
                pendingFollow: pendingCardFollowRequest != nil,
                continuation: ContextStore.isContinuation(text), originalOverride: nil) != .notLocal {
            submitText(text, fromVoice: fromVoice)
            return
        }
        if ContextStore.isDiscordDraftRequest(text)
            || (taskRouteMode != .textOnly && pendingCardFollowRequest == nil
                && !ContextStore.isContinuation(text) && isScreenQuestion(text)) {
            submitText(text, fromVoice: fromVoice)
            return
        }
        if taskRouteMode != .textOnly, !detectReadinessIssues().isEmpty {
            promptAccessibilityFix(force: true)
            startAccessibilitySelfDetect()
            return
        }
        // Refuse overlapping or unresolved work before mutating lastTaskPrompt,
        // history or opening a previous-result card. Explicit idle may release
        // only the interlock, not manufacture a cancelled/complete result.
        if !runGate.canSubmit() {
            if taskRouteMode != .textOnly { runGate.recoverAgentIdle(freshUpstreamAvailability()) }
            guard runGate.canSubmit() else {
                islandLabel.stringValue = "Prior run unresolved — no new task sent"
                return
            }
        }
        if !ContextStore.containsCredentialLike(text), redactSensitiveText(text).redactedCount == 0 {
            scopedRecentPrompts.removeAll { $0 == text }
            scopedRecentPrompts.insert(text, at: 0)
            if scopedRecentPrompts.count > 20 { scopedRecentPrompts = Array(scopedRecentPrompts.prefix(20)) }
        }
        lastTaskPrompt = text
        // Never silently reuse a global upstream history match. A repeated
        // literal prompt is a new explicit submission, not a cached result.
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
        guard DesktopBoundary.permitsDesktop(trusted:AXIsProcessTrusted()),taskRouteMode != .textOnly else{return}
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

        cornerTitleLabel = NSTextField(labelWithString: "Task status")
        cornerTitleLabel.frame = NSRect(x: 14, y: h - 30, width: 112, height: 18)
        cornerTitleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        cornerTitleLabel.textColor = NSColor(calibratedRed: 0.25, green: 0.85, blue: 1.0, alpha: 0.95)
        bg.addSubview(cornerTitleLabel)

        cornerPauseBtn = makePillButton(title: "Timeline", primary: false, action: #selector(openTaskTimeline))
        cornerPauseBtn.toolTip = "Show local run receipts and available controls"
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
        cornerInstrField.placeholderString = "Live steering unavailable — Stop or wait"
        cornerInstrField.isEditable = false
        cornerInstrField.isEnabled = false
        cornerInstrField.toolTip = "No verified same-run steering protocol. Stop or wait, then enter a new task."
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

    /// The current upstream app has no verified per-run steering contract.
    /// Never forward an instruction through its untagged shared control file.
    func midTaskInstruction(_ instr: String) -> Bool {
        if instr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        if let tag = runGate.activeRunTag { runGate.noteUnavailableControl(.textSteering, tag: tag) }
        agentEventLog("MIDTASK blocked — exact-run steering unavailable")
        return false
    }

    @objc private func sendMidTaskInstruction() {
        let instr = cornerInstrField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instr.isEmpty else { return }
        _ = midTaskInstruction(instr)
        // Preserve any typed draft. Do not claim it was delivered or display
        // an instruction as actual backend progress.
        cornerTitleLabel.stringValue = "Live steering unavailable"
    }

    /// True only when a *safety* stop is on disk. Ordinary task Stop (no safety reason)
    /// does not latch this, so a later user run can still proceed.
    /// Separate durable sentinel. Ordinary Stop / queued / midtask / restart cannot remove it.
    /// Only deliberate user-controlled sentinel removal lifts the safety hold.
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
        // the user lifts the hold by deleting the sentinel file.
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
        // Retained only for the isolated safety-file fixtures. A live
        // untagged write may release another run's stop or steering state.
        #if AGENT_TEST
        guard let target = url, sentinel != nil else { return }
        #else
        return
        #endif
        #if AGENT_TEST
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
        #endif
    }

    @objc private func togglePauseTask() {
        // No verified task-scoped pause/resume API is available. Do not
        // synthesize a paused state or mutate the backend's global file.
        isPausedState = false
        if let tag = runGate.activeRunTag { runGate.noteUnavailableControl(.pause, tag: tag) }
        cornerTitleLabel?.stringValue = "Pause unavailable — use Stop"
    }

    @objc private func takeOverTask() {
        guard Thread.isMainThread, !isFixtureBuild else { return }
        clearTaskModelOverride()
        invalidateTeachPresentation("Taken over — teach cleared.")
        MainActor.assumeIsolated { localContextWindow?.close() }
        rearmAfterTTS = false
        stopListening()
        localContextSlot.clearScope()
        let action = explicitTakeover.takeOver(gate: runGate)
        takeoverMenuItem?.state = .on
        switch action {
        case .noChange:
            return
        case .cancelOwned(let tag):
            // Exact existing stop route: no arbitrary process kill or
            // untagged Agent!/MCP pause. Unsupported cancellation stays
            // uncertain. The separate user interlock remains paused.
            stopOwnedRun(tag: tag)
            islandLabel.stringValue = "Taken over — owned stop requested"
        case .waitingForOwnedDrain:
            islandLabel.stringValue = "Taken over — awaiting owned worker"
        case .pauseOnly, .blockedUncertain:
            // Revoke stale delayed work even when no executor is active.
            uiGeneration &+= 1
            pendingDeliverWork?.cancel(); pendingDeliverWork = nil
            manualSubmit.clear()
            abandonActiveRun(reason: "user takeover")
            conversation = nil
            stopThinkingState(doneLabel: action == .pauseOnly ? "Taken over by you" : "Taken over — prior outcome unknown", sticky: true)
            cornerTodoPanel?.orderOut(nil)
        }
        agentEventLog("TAKEOVER explicit user request")
    }

    @objc private func resumeForNewTask() {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated { reviewResumeForNewTask() }
    }

    /// No input is sent during reconciliation. Read exact original composer
    /// before and after explicit review; if focus/identity/value changed or is
    /// unavailable, keep the unknown lease. No raw draft appears in alert/log.
    @MainActor private func reviewUnresolvedDiscordInsertion() -> Bool {
        guard let held=discordUnresolved else{return true}
        guard let first=discordDraftTransport.observe(),first.matchesOrigin(held.target),first.composerFocused else {
            islandLabel.stringValue="Return to original Discord composer to verify; no execution"
            return false
        }
        let before=SHA256.hash(data:Data(first.value.utf8)).map{String(format:"%02x",$0)}.joined()
        guard first.value.isEmpty || before==held.expectedDigest else {
            islandLabel.stringValue="Original composer has different content — unresolved; no execution"
            return false
        }
        let alert=NSAlert()
        alert.messageText="Review previous Discord draft insertion"
        alert.informativeText = "The exact original composer is currently " + (first.value.isEmpty ? "empty." : "showing the reviewed draft.") +
            " This does not replay, Send, or establish what happened earlier. Acknowledge the independently observed current composer state to allow a new request."
        let cancel=alert.addButton(withTitle:"Cancel")
        let confirm=alert.addButton(withTitle:"Acknowledge Current Composer")
        cancel.keyEquivalent="\r";confirm.keyEquivalent=""
        guard alert.runModal() == .alertSecondButtonReturn, !agentHeld,!safetyStopLatched(),
              let second=discordDraftTransport.observe(),second.matchesOrigin(held.target),second.composerFocused,
              SHA256.hash(data:Data(second.value.utf8)).map({String(format:"%02x",$0)}).joined()==before,
              discordUnresolved?.lease==held.lease,
              runGate.sharedExecutionGate.reconcile(held.lease,evidence:.verifiedOwnedTerminal) else {
            islandLabel.stringValue="Composer changed or review declined — still blocked"
            return false
        }
        discordUnresolved=nil
        return true
    }

    @MainActor private func reviewResumeForNewTask() {
        guard !isFixtureBuild, !agentHeld, !safetyStopLatched(), !isSystemCriticalFrontmost() else { return }
        let gen = uiGeneration
        var reviewedNewTask = false
        if discordUnresolved != nil {
            guard reviewUnresolvedDiscordInsertion() else{return}
            reviewedNewTask = true
        }
        if runGate.upstreamUnconfirmed {
            // Only a native local launch has a reviewed local reconciliation
            // adapter. Never clear an unresolved Agent!/MCP/other task by
            // pressing Resume or accepting a user assertion of completion.
            guard runGate.route == .local, let tag = runGate.activeRunTag,
                  let observation = localOpenFlow.reconciliation(tag: tag) else {
                islandLabel.stringValue = runGate.route == .local
                    ? "Awaiting exact app launch callback and process verification"
                    : "Prior task unconfirmed — review its backend; cannot resume"
                return
            }
            let alert = NSAlert()
            alert.messageText = "Review previous app open"
            alert.informativeText = "\(observation.appPath)\n\(observation.summary)\n\nThe previous outcome remains uncertain. This review only releases the drained local worker's interlock for a brand-new request. Nothing will be closed, opened or replayed."
            alert.addButton(withTitle: "Cancel")
            let approve = alert.addButton(withTitle: "Acknowledge & Allow New Task")
            alert.buttons.first?.keyEquivalent = "\r"; approve.keyEquivalent = ""
            guard alert.runModal() == .alertSecondButtonReturn,
                  !agentHeld, !safetyStopLatched(), !isSystemCriticalFrontmost(),
                  uiGeneration == gen, runGate.route == .local,
                  runGate.activeRunTag == tag, runGate.upstreamUnconfirmed,
                  localOpenFlow.consumeReconciliation(tag: tag, reviewed: observation, userConfirmed: true),
                  runGate.resolveLocalLaunchAfterReview(tag: tag, verifiedDrained: true, userReviewed: true) else {
                islandLabel.stringValue = "Review changed or declined — still blocked"
                return
            }
            reviewedNewTask = true
        }
        guard runGate.canResumeFromUserPause() else {
            islandLabel.stringValue = runGate.sharedExecutionGate.snapshot.blockMessage ?? "Owned worker still draining — no new task"
            return
        }
        guard explicitTakeover.pausedByUser else {
            islandLabel.stringValue = reviewedNewTask
                ? "Worker reviewed — prior outcome uncertain; enter a new task"
                : "Ready for a new task"
            return
        }
        if !reviewedNewTask {
            let alert = NSAlert()
            alert.messageText = "Allow a new SoloDive task?"
            alert.informativeText = "Take Over does not pause or resume Agent! itself. This only permits a newly entered request with fresh scope and approval. Previous tasks are never automatically repeated; an earlier provider request may still have completed or incurred usage."
            alert.addButton(withTitle: "Cancel")
            let approve = alert.addButton(withTitle: "Allow New Task")
            alert.buttons.first?.keyEquivalent = "\r"; approve.keyEquivalent = ""
            reviewedNewTask = alert.runModal() == .alertSecondButtonReturn
        }
        guard reviewedNewTask, uiGeneration == gen, !agentHeld, !safetyStopLatched(),
              !isSystemCriticalFrontmost(),
              explicitTakeover.resumeForNewRequest(userConfirmed: true, gate: runGate) else { return }
        // Remove previous context/steering/target permits. Preserve any
        // user-edited input text for review but never send it automatically.
        uiGeneration &+= 1
        rearmAfterTTS = false
        localContextSlot.clearScope()
        manualSubmit.clear()
        abandonActiveRun(reason: "user allowed new task")
        conversation = nil
        takeoverMenuItem?.state = .off
        islandLabel.stringValue = "Ready — enter a fresh request"
        agentEventLog("TAKEOVER explicit new-task approval")
    }

    @objc private func stopCurrentTask() {
        invalidateTeachPresentation("Stopped — teach cleared.")
        localContextSlot.clearScope()
        // Exactly one Stop attempt per run, even after failed or uncertain
        // cancellation. Never replay AXPress on another click.
        guard let tag = runGate.activeRunTag, runGate.claimStopRequest(tag: tag) else { return }
        stopOwnedRun(tag: tag)
    }

    private func stopOwnedRun(tag: String) {
        uiGeneration &+= 1
        let route = runGate.route
        let attempted = runGate.mayHaveDispatched
        let pinned = submittedAgentProcess?.tag == tag ? submittedAgentProcess?.identity : nil
        abandonActiveRun(reason: "stop", preservingHistoryTag: tag)
        pendingDeliverWork?.cancel()
        pendingDeliverWork = nil
        if route == .text { textOnlyEngine?.cancel() }
        isPausedState = false
        // claimStopRequest transitioned this exact run before any side effect.
        stopThinkingState(doneLabel: "Cancelling…", sticky: true)
        collapseIsland()
        cornerTodoPanel.orderOut(nil)
        if route == .text {
            // Wait for the exact text worker's return. It prevents further
            // requests, but a transmitted provider request may still consume
            // quota or complete remotely.
            return
        }
        if route == .web || route == .screen {
            if let proc = activeWebProcess, proc.isRunning { proc.terminate() }
            // Child termination is not proof that delegated side effects ceased.
            _ = settleHistoryCancellation(tag: tag, confirmed: false, reason: "helper outcome unknown")
            stopThinkingState(doneLabel: "Helper stop requested — outcome unconfirmed", sticky: true)
            return
        }
        if route == .local && attempted {
            // NSWorkspace opening cannot be undone or safely canceled by
            // killing the launched target. Actual native callback is needed
            // before a separate user-reviewed reconciliation.
            _ = settleHistoryCancellation(tag: tag, confirmed: false, reason: "native open outcome unknown")
            stopThinkingState(doneLabel: "Open stop requested — await callback and review", sticky: true)
            return
        }
        if route != .agent || !attempted {
            _ = settleHistoryCancellation(tag: tag, confirmed: true)
            stopThinkingState(doneLabel: "Cancelled before delivery", sticky: true)
            return
        }
        // Refuse a different process incarnation, including PID reuse or a
        // replacement app. The prober repeats this pin before native press
        // and every postcondition observation.
        guard !agentHeld, !safetyStopLatched(), !isSystemCriticalFrontmost(),
              let pinned, pinned.matches(AXUpstreamProber.processIdentity(pid: pinned.pid)) else {
            _ = settleHistoryCancellation(tag: tag, confirmed: false, reason: "submitted Agent! process or safe action boundary unverified")
            stopThinkingState(doneLabel: "Stop unconfirmed — review Agent!", sticky: true)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let prober = AXUpstreamProber(expectedProcess: pinned)
            let outcome = UpstreamStop(prober: prober).requestStop(runTag: tag, pid: pinned.pid)
            DispatchQueue.main.async {
                guard self.runGate.activeRunTag == tag else { return }
                switch outcome {
                case .cancelledConfirmed:
                    guard self.settleHistoryCancellation(tag: tag, confirmed: true) else { return }
                    self.stopThinkingState(doneLabel: "Cancelled ✓", sticky: true)
                    agentEventLog("STOP confirmed tag=\(tag)")
                case .localOnly(let reason):
                    guard self.settleHistoryCancellation(tag: tag, confirmed: false, reason: reason) else { return }
                    self.stopThinkingState(doneLabel: "Stop is local only — cancel in Agent!", sticky: true)
                    self.islandLabel.stringValue = "Not confirmed: \(reason). Cancel in Agent!."
                    self.flashBorder(.systemOrange)
                    agentEventLog("STOP local-only tag=\(tag) reason=\(reason)")
                }
            }
        }
    }

    private func showCornerTodoHUD() {
        cornerAutoHideWork?.cancel()
        let sf = (panel.screen ?? NSScreen.main)?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let w: CGFloat = 284
        let rows = 4
        let h: CGFloat = 92 + CGFloat(rows) * 24
        cornerTodoPanel.setFrame(NSRect(x: sf.maxX - w - 14, y: sf.maxY - h - 54, width: w, height: h), display: true)
        cornerTitleLabel.frame = NSRect(x: 14, y: h - 30, width: 112, height: 18)
        cornerTitleLabel.stringValue = "Task status"
        cornerPauseBtn.frame = NSRect(x: w - 152, y: h - 35, width: 74, height: 26)
        cornerPauseBtn.attributedTitle = NSAttributedString(
            string: "Timeline",
            attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.white]
        )
        cornerStopBtn.frame = NSRect(x: w - 74, y: h - 35, width: 62, height: 26)
        cornerTodoStack.frame = NSRect(x: 14, y: 40, width: w - 28, height: h - 84)
        cornerInstrField.frame = NSRect(x: 14, y: 10, width: w - 28, height: 24)
        refreshCornerTodoRows()
        cornerTodoPanel.orderFrontRegardless()
    }

    private func refreshCornerTodoRows() { populateReceiptRows(cornerTodoStack) }


    private func scheduleHideCornerHUD(delay: TimeInterval) {
        cornerAutoHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.cornerTodoPanel.orderOut(nil)
        }
        cornerAutoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func isWebTask(_ text: String) -> Bool {
        LocalOpenEntrypoint.webIntent(text)
    }

    private func isScreenQuestion(_ text: String) -> Bool {
        // Run Again Fresh / forced Agent! runs must not fall into the screen-reply path
        // ("PREVIOUS ANSWER" contains the "answer" hint).
        if text.hasPrefix("[FORCE FRESH RUN") { return false }
        let lower = text.lowercased()
        if lower.hasPrefix("agent!:") || lower.hasPrefix("agent:") { return false }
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

    // Legacy full-screen OCR plus implicit zai-code transmission is no
    // longer a supported route. A future screen adapter must have a selected,
    // bounded context and explicit recipient/provider consent, not a global
    // screenshot and a guessed external process.

    // Read-only fail-closed observation, never a generic history/terminal text scan.
    // An inaccessible or ambiguous Agent! window means unknown, not idle.
    private func freshUpstreamAvailability(expectedPID: pid_t? = nil) -> UpstreamAvailability {
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == "Agent.app.toddbruss" && !$0.isTerminated
        }
        if apps.isEmpty { return expectedPID == nil ? .notRunning : .unknown }
        guard apps.count == 1, let app = apps.first,
              expectedPID == nil || app.processIdentifier == expectedPID,
              AXIsProcessTrusted() else { return .unknown }
        // R02 authoritative positive idle: an unknown/ambiguous observation
        // never clears a previous interlock or authorizes a new task. A new
        // process's idle state is not proof about the old submitted run.
        if runGate.route == .agent && runGate.upstreamUnconfirmed {
            guard let pinned = submittedAgentProcess, pinned.tag == runGate.activeRunTag,
                  pinned.identity.matches(AXUpstreamProber.processIdentity(pid: app.processIdentifier)) else {
                return .unknown
            }
            return AXUpstreamProber(expectedProcess: pinned.identity)
                .verifiedIdle(pid: app.processIdentifier) ? .idle : .unknown
        }
        return AXUpstreamProber().verifiedIdle(pid: app.processIdentifier) ? .idle : .unknown
    }

    // The same generation/tag guard is shared by all real route callbacks.
    // No styling/UI access here: isolated source tests can exercise this function.
    @discardableResult
    func settleRun(tag: String, generation: Int, success: Bool, reason: String = "", uncertain: Bool = false) -> Bool {
        guard generation == uiGeneration, runGate.activeRunTag == tag, runGate.isBusy else { return false }
        if case .cancelRequested = runGate.phase { return false }
        if success { runGate.markCompleted(runTag: tag) }
        else { runGate.markBlocked(runTag: tag, reason: reason, uncertain: uncertain) }
        closeHistoryCapture(tag: tag, status: success ? .completed : (uncertain ? .uncertain : .failed))
        return true
    }

    // A text-only history report does not prove upstream completion, success
    // or idle. Preserve the interlock until authoritative idle/Stop evidence.
    @discardableResult
    func settleReportedSummary(tag: String, generation: Int) -> Bool {
        settleRun(tag: tag, generation: generation, success: false,
                  reason: "Upstream summary received; outcome unverified", uncertain: true)
    }

    /// Only an exact run-correlated stop callback can record cancellation.
    /// Local-only/ambiguous stops record uncertainty, not success or cancellation.
    @discardableResult
    func settleHistoryCancellation(tag: String, confirmed: Bool, reason: String = "") -> Bool {
        guard runGate.activeRunTag == tag else { return false }
        // A completed run must never be retroactively labelled cancelled.
        switch runGate.phase {
        case .cancelRequested, .cancelLocalOnly: break
        case .blocked:
            guard runGate.upstreamUnconfirmed else { return false }
        default: return false
        }
        if confirmed { runGate.markCancelledConfirmed(runTag: tag) }
        else { runGate.markCancelLocalOnly(runTag: tag, reason: reason) }
        closeHistoryCapture(tag: tag, status: confirmed ? .cancelled : .uncertain)
        return true
    }

    private func deliveryBlocked(_ label: String, gen: Int, uncertain: Bool = false) {
        guard let tag = activeIdentity?.tag,
              settleRun(tag: tag, generation: gen, success: false, reason: label, uncertain: uncertain) else { return }
        if conversationBoundary.matches(activeTaskProjectPin) { input?.stringValue = lastTaskPrompt }
        stopThinkingState(doneLabel: label, sticky: true)
    }

    /// Classify only the literal user request, never the untrusted envelope.
    private func contextRoute(for text: String) -> FollowContextRoute? {
        if taskRouteMode == .textOnly { return .textOnly }
        if isWebTask(text) { return nil }  // no context to a different helper
        if isScreenQuestion(text) { return .screen }
        return .agent
    }

    private func observeConversationScope(route: FollowContextRoute,
        discordSnapshot: DiscordInsert.Snapshot<AXDiscordDraftTransport.Handle>? = nil
    ) -> LiveConversationScope? {
        if route == .textOnly { return .textOnly }
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        if DiscordInsert.isDiscordBundle(front.bundleIdentifier) {
            guard let snap = discordSnapshot ?? discordDraftTransport.observe(),
                  snap.identity.bundleID == front.bundleIdentifier,
                  snap.identity.pid == front.processIdentifier,
                  snap.identity.launchedAt == front.launchDate else { return nil }
            return .discord(snap)
        }
        return LocalDocumentScope.observe(front: front).map(LiveConversationScope.localDocument)
    }

    /// nil is a refused contextual submission (do not send a standalone
    /// pronoun command by accident). Empty string means no context requested.
    /// The permit is consumed only once, immediately before the chosen route.
    private func consumeFollowContext(request: String, route: FollowContextRoute, gen: Int) -> String? {
        guard gen == uiGeneration else { return nil }
        guard conversationBoundary.matches(activeTaskProjectPin) else {
            deliveryBlocked("Project/session changed — no task sent", gen: gen)
            return nil
        }
        guard var delivery = followContextDelivery else { return "" }
        let outcome = delivery.consume(request: request, activeRunID: activeRunID,
            generation: gen, project: conversationBoundary.pin, route: route,
            currentScope: observeConversationScope(route: route))
        followContextDelivery = delivery
        switch outcome {
        case .envelope(let envelope): return envelope
        case .refused:
            deliveryBlocked("Prior context changed — no task sent", gen: gen)
            return nil
        }
    }

    private func submitText(_ text: String, fromVoice: Bool, originalRequestOverride: String? = nil) {
        if explicitTakeover.pausedByUser {
            islandLabel.stringValue = "Taken over — choose Resume for New Task"
            return
        }
        invalidateTeachPresentation("New task — teach cleared.")
        if agentHeld || isFixtureBuild { localContextSlot.clearScope(); return }
        if taskRouteMode != .textOnly { localContextSlot.clearScope() }
        guard DesktopBoundary.permitsTask(textOnly:taskRouteMode == .textOnly,trusted:AXIsProcessTrusted()) else {
            islandLabel?.stringValue="Enable Accessibility for Mac control, or choose text-only chat"
            presentMissingAXSetup(.explicitDesktop)
            return
        }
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
        switch LocalOpenEntrypoint.decide(text: text, textOnly: taskRouteMode == .textOnly,
                pendingFollow: pendingCardFollowRequest != nil,
                continuation: ContextStore.isContinuation(text), originalOverride: originalRequestOverride) {
        case .notLocal:
            break
        case .review(let local):
            // submitText is also called by legacy nonisolated helpers.
            // Only an actual main-thread UI event can reach app review.
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated { submitNativeOpen(local, request: text) }
            return
        case .replayRefused:
            islandLabel.stringValue = "Enter a new explicit app or browser URL request for review"
            return
        case .legacyLocalUnavailable:
            islandLabel.stringValue = "This local action has no reviewed adapter — nothing done"
            return
        case .webUnavailable:
            // The old arbitrary executable helper and silent Agent fallback
            // remain blocked until a reviewed web adapter is wired.
            islandLabel.stringValue = "Open exact HTTPS URL in Firefox; page automation unavailable"
            return
        }
        // Explicit prior-draft shortcut is a local verified presentation,
        // not a new Agent!/provider task or automatic prefill. Even if original
        // result came from the screen helper, no cross-route transmission occurs.
        if ContextStore.isDiscordDraftRequest(text) {
            guard taskRouteMode != .textOnly else {
                islandLabel.stringValue = "Text-only cannot insert into apps — use Copy"
                return
            }
            if let expected = pendingCardFollowRequest, expected != text {
                pendingCardFollowRequest = nil
                islandLabel.stringValue = "Follow-up edited — confirm the new text again"
                return
            }
            guard runGate.canSubmit(),
                  showGenUICard(title: "Review Discord draft", summary: lastTaskSummary,
                      preflightRepeat: false, source: .contextualDraft(runID: activeRunID)) else {
                islandLabel.stringValue = "No verified Discord draft — use Copy"
                return
            }
            input.stringValue = ""
            return
        }
        if taskRouteMode != .textOnly, pendingCardFollowRequest == nil,
           !ContextStore.isContinuation(text), isScreenQuestion(text) {
            islandLabel.stringValue = "Screen reply needs selected context and consent — no task sent"
            expandIsland(focusInput: true)
            return
        }
        // P0: one in-flight executor. Text-only never probes Agent!, but an
        // unresolved prior owned action still blocks the new request.
        let upstream = taskRouteMode == .textOnly ? UpstreamAvailability.unknown : freshUpstreamAvailability()
        if taskRouteMode != .textOnly { runGate.recoverAgentIdle(upstream) }
        if !runGate.canSubmit() {
            agentEventLog("GATE busy phase=\(runGate.phase)")
            islandLabel.stringValue = runGate.sharedExecutionGate.snapshot.blockMessage
                ?? (runGate.upstreamUnconfirmed ? "Prior run unconfirmed — review its backend" : "Prior run still executing — Stop first")
            flashBorder(.systemOrange)
            return
        }
        guard TextTaskPreflight.permits(mode: taskRouteMode, gate: runGate, upstream: upstream) else {
            islandLabel.stringValue = upstream == .busy
                ? "Agent! is busy — no task sent"
                : "Agent! idle state unverified — no task sent"
            flashBorder(.systemOrange)
            return
        }
        // LANE-MANUAL: a new submit supersedes any prior manual flag. If this
        // attempt also hits unsupported AXConfirm, the flag is set again in fail().
        manualSubmit.clear()
        // Snapshot the current target at actual submission, not at Copy or
        // from a stale previousFrontApp. Revalidate again just before delivery.
        let explicitCard = pendingCardFollowRequest != nil
        if let expected = pendingCardFollowRequest, expected != text {
            pendingCardFollowRequest = nil
            islandLabel.stringValue = "Follow-up edited — confirm the new text again"
            expandIsland(focusInput: true)
            return
        }
        let wantsFollow = explicitCard || ContextStore.isContinuation(text)
        let submittedProjectPin = conversationBoundary.pin
        let route = wantsFollow
            ? ContextStore.continuationRoute(prior: conversation?.route, textOnlyMode: taskRouteMode == .textOnly)
            : contextRoute(for: text)
        if route == .screen {
            // No selected-screen consent adapter is wired yet. Keep the
            // request as editable text; no capture, process, or provider call.
            islandLabel.stringValue = "Screen reply needs selected context and consent — no task sent"
            expandIsland(focusInput: true)
            return
        }
        let discordOriginTime = Date()
        let wasDiscordOrigin = route != .textOnly
            && DiscordInsert.isDiscordBundle(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        let discordOriginSnapshot = wasDiscordOrigin ? discordDraftTransport.observe() : nil
        let scope = route.flatMap { observeConversationScope(route: $0, discordSnapshot: discordOriginSnapshot) }
        let prepared: PreparedFollowContext<LiveConversationScope>?
        if wantsFollow {
            guard let route,
                  let p = ContextStore.prepareFollow(pair: conversation, request: text,
                      activeRunID: activeRunID, project: conversationBoundary.pin, route: route,
                      currentScope: scope, explicitCard: explicitCard) else {
                pendingCardFollowRequest = nil
                islandLabel.stringValue = "Prior context unverified — no task sent"
                expandIsland(focusInput: true)
                return
            }
            prepared = p
        } else {
            prepared = nil
        }
        let selectedTaskModel = taskRouteMode == .textOnly ? oneTaskModel.take() : nil
        let submittedLiteral = originalRequestOverride ?? text
        lastTaskPrompt = submittedLiteral
        if taskRouteMode != .textOnly,
           let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousFrontApp = front
        } else {
            previousFrontApp = nil
        }
        dismissCallout()
        flashBorder(.systemGreen)
        input.stringValue = ""
        startThinkingState(textOnly: taskRouteMode == .textOnly)
        // Preserve the local prepared permit across the intentional abandon
        // of the prior run; bind it only to the newly allocated run/generation.
        activeTaskProjectPin = submittedProjectPin
        activeConversationOrigin = ActiveConversationOrigin(runID: activeRunID,
            projectPin: submittedProjectPin, request: submittedLiteral, route: route, scope: scope)
        followContextDelivery = ContextStore.transferFollow(prepared,
            newRunID: activeRunID, generation: uiGeneration)
        // The new run now exists; startThinkingState abandoned prior origin.
        if wasDiscordOrigin, !activeRunID.isEmpty { discordOriginRunID = activeRunID }
        if let snap = discordOriginSnapshot, snap.identity.valid, !activeRunID.isEmpty {
            discordDraftOrigin = DiscordInsert.Origin(runID: activeRunID,
                                                       capturedAt: discordOriginTime,
                                                       snapshot: snap)
        }
        collapseIsland()
        let gen = uiGeneration
        // Producer identity for Agent! delivery. Fail closed if we cannot tag.
        guard let identity = activeIdentity, identity.runID == activeRunID else {
            agentEventLog("RUN no-identity")
            stopThinkingState(doneLabel: "No run identity")
            return
        }
        let tagged = "[\(identity.tag)] \(text)"
        guard runGate.beginSubmitting(runTag: identity.tag) else {
            let reason=runGate.sharedExecutionGate.snapshot.blockMessage ?? "Another owned execution started — no task sent"
            stopThinkingState(doneLabel:reason,sticky:true)
            input.stringValue=text
            expandIsland(focusInput:true)
            return
        }
        if prepared != nil && followContextDelivery == nil {
            deliveryBlocked("Could not bind follow-up — no task sent", gen: gen)
            return
        }
        if !isFixtureBuild {
            beginHistoryCapture(identity: identity, targetBundleID: previousFrontApp?.bundleIdentifier)
        }

        // Text-only (per-task provider consent): no Agent! dispatch, no AX, no pasteboard RUN tag.
        // Pill already startRun'd via startThinkingState. Terminal funnels through showGenUICard.
        if taskRouteMode == .textOnly {
            runGate.selectRoute(.text, tag: identity.tag)
            runGate.markExecuting(runTag: identity.tag)
            guard let envelope = consumeFollowContext(request: text, route: .textOnly, gen: gen) else { return }
            pendingFollowEnvelope = envelope.isEmpty ? nil : envelope
            runTextOnly(text: text, gen: gen, selectedModel: selectedTaskModel)
            return
        }

        if prepared == nil, isWebTask(text) {
            runGate.selectRoute(.web, tag: identity.tag)
            deliveryBlocked("Web automation unavailable — no task sent", gen: gen)
            return
        }

        if route == .screen {
            runGate.selectRoute(.screen, tag: identity.tag)
            deliveryBlocked("Screen reply needs selected context and consent — no task sent", gen: gen)
            return
        }

        // LANE-MANUAL: no automatic clipboard write on the send path. Delivery is
        // AX value-set. Copy is explicit only (Copy button / copyManualDraft).

        runGate.selectRoute(.agent, tag: identity.tag)
        guard freshUpstreamAvailability() == .idle else {
            deliveryBlocked("Agent! idle state unverified — use explicit Open Agent! and review existing tasks; nothing sent", gen: gen)
            return
        }
        guard cfg.autoSubmit else {
            deliveryBlocked("Auto-submit disabled — no task sent", gen: gen)
            return
        }
        if !AXIsProcessTrusted() {
            deliveryBlocked("Accessibility unavailable — no task sent", gen: gen)
            return
        }
        let shouldSend = true
        let plan = CompanionLaunchPolicy.decide(
            expectedID: CompanionLaunchPolicy.agentID, paths: CompanionLaunchPolicy.agentPaths,
            running: CompanionLaunchPolicy.observedRunning(), held: agentHeld,
            intent: .background, bundleIDAt: CompanionLaunchPolicy.bundleID(at:))
        if case .blocked(let why) = plan {
            deliveryBlocked("Agent! unavailable: \(why)", gen: gen)
            return
        }
        if case .reuse(let pid, false) = plan {
            guard let running = NSRunningApplication(processIdentifier: pid) else {
                deliveryBlocked("Agent! closed", gen: gen)
                return
            }
            agentEventLog("LAUNCH reuse pid=\(running.processIdentifier) run=\(activeRunID) send=\(shouldSend)")
            guard shouldSend else { self.deliveryBlocked("Auto-submit disabled — no task sent", gen: gen); return }
            guard FileManager.default.createFile(atPath: Self.deliverFlagPath, contents: nil) else {
                agentEventLog("DELIVER flag-create-fail")
                deliveryBlocked("Deliver flag failed", gen: gen)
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
                    self.deliveryBlocked("Accessibility unavailable", gen: gen)
                    return
                }
                guard self.isSystemCriticalFrontmost() == false else {
                    agentEventLog("FOCUS-GUARD reject deliver")
                    self.deliveryBlocked("Unsafe focus", gen: gen)
                    return
                }
                // PID must still be the exact Agent! app, not a reused PID.
                guard CompanionLaunchPolicy.verifiedRunning(
                    expectedID: CompanionLaunchPolicy.agentID, pid: running.processIdentifier,
                    running: CompanionLaunchPolicy.observedRunning(), held: self.agentHeld) else {
                    agentEventLog("DELIVER pid-gone-or-reused \(running.processIdentifier) run=\(self.activeRunID)")
                    self.deliveryBlocked("Agent! closed", gen: gen)
                    return
                }
                agentEventLog("DELIVER dispatch pid=\(running.processIdentifier) run=\(self.activeRunID)")
                guard let envelope = self.consumeFollowContext(request: text, route: .agent, gen: gen) else { return }
                let outgoing = envelope.isEmpty ? tagged : tagged + "\n" + envelope
                self.deliverToAgentWindow(pid: running.processIdentifier, text: outgoing, gen: gen)
            }
            self.pendingDeliverWork?.cancel()
            self.pendingDeliverWork = work
            if let w = work {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: w)
            }
            return
        }
        // No automatic cold launch. Even if the backend closes between
        // the idle check and plan, don't start it and resume saved AutoPilot.
        deliveryBlocked("Agent! closed or unavailable — no task sent", gen: gen)
    }

    /// Text-only offline task path. startThinkingState already armed the pill
    /// (reducePresentation .startRun). Completion funnels through the existing
    /// showGenUICard / reducePresentation .terminal. No Agent! launch, no AX,
    /// no fake progress bars. Duplicate resultID and stale/cancelled runs never present.
    private func runTextOnly(text: String, gen: Int, selectedModel: OneTaskModelChoice?) {
        let runID = activeRunID
        guard !runID.isEmpty, activeIdentity != nil else {
            agentEventLog("TEXTONLY no-identity")
            stopThinkingState(doneLabel: "No run identity")
            return
        }
        // A new submit supersedes any in-flight text-only work.
        textOnlyEngine?.cancel()
        guard let runTag = activeIdentity?.tag else {
            deliveryBlocked("No run identity", gen: gen)
            return
        }
        let engine = TextOnlyTaskEngine()
        textOnlyEngine = engine
        let basePrompt: String
        if let env = pendingFollowEnvelope {
            basePrompt = text + "\n" + env
            pendingFollowEnvelope = nil
            agentEventLog("FOLLOWUP consume-textonly run=\(runID)")
        } else {
            basePrompt = text
        }
        // Per-task exact destinations, model order, text and budget consent.
        // The selection toggle is NOT authorization and never yields fake OK.
        let providerStore = providerStoreForSettings()
        let loaded = providerStore.load()
        let scoped: ProviderRunDraft?
        if let selectedModel {
            guard loaded, let exact = selectedModel.validated(in: providerStore.store) else {
                deliveryBlocked("Selected model changed or is no longer permitted — choose again; nothing sent", gen: gen)
                return
            }
            scoped = exact
        } else {
            scoped = loaded ? ProviderRunDraft.prepare(providerStore.store) : nil
        }
        let localDraft = localContextSlot.take()
        var contextPreview: ContextProviderPreview?
        var candidatePrompt = basePrompt
        if let localDraft {
            guard let scoped, let taskID=UUID(uuidString:runID),
                  localContextSlot.isCurrent(localDraft.scopeID) else {
                deliveryBlocked("Selected context expired or no provider configured — nothing sent", gen:gen)
                return
            }
            do {
                let preview=try ContextProviderPreview(localDraft:localDraft,basePrompt:basePrompt,providerDraft:scoped,
                    projectID:localDraft.scopeID,runID:taskID)
                contextPreview=preview;candidatePrompt=preview.exactPrompt
            } catch {
                deliveryBlocked("Selected context exceeds budget or changed — nothing sent", gen:gen)
                return
            }
        }
        let authorized = scoped.flatMap { ProviderRunConsentUI.ask(draft: $0, prompt: candidatePrompt) }
        // A Stop while the modal is open has no worker return; settle that exact
        // run as cancelled before transmission. Never launch after generation change.
        guard uiGeneration == gen, activeRunID == runID else {
            contextPreview?.discard()
            if runGate.activeRunTag == runTag, case .cancelRequested = runGate.phase {
                _ = settleHistoryCancellation(tag: runTag, confirmed: true)
                stopThinkingState(doneLabel: "Cancelled before request", sticky: true)
            }
            return
        }
        guard !agentHeld else {
            contextPreview?.discard()
            deliveryBlocked("Held before provider request", gen: gen)
            return
        }
        guard conversationBoundary.matches(activeTaskProjectPin) else {
            contextPreview?.discard()
            deliveryBlocked("Project/session changed before provider request — nothing sent", gen: gen)
            return
        }
        let outgoingPrompt: String
        if let preview=contextPreview {
            guard let authorized, let localDraft, let taskID=UUID(uuidString:runID),
                  localContextSlot.isCurrent(localDraft.scopeID) else {
                preview.discard()
                deliveryBlocked("Context not authorized — nothing sent", gen:gen)
                return
            }
            do {
                outgoingPrompt=try preview.consume(consent:authorized,currentProject:localDraft.scopeID,
                    currentRun:taskID,stillAuthorized:!agentHeld && taskRouteMode == .textOnly)
            } catch {
                deliveryBlocked("Context approval expired or changed — nothing sent", gen:gen)
                return
            }
        } else { outgoingPrompt=candidatePrompt }
        if let authorized {
            runGate.noteProviderConsentAccepted(tag: runTag)
            engine.attachAuthorized(AuthorizedProviderRun.production(consent: authorized, storeURL: providerStore.url))
        }
        agentEventLog("TEXTONLY start run=\(runID) gen=\(gen) swarm=\(engine.swarmMode.rawValue)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = authorized != nil ? engine.runOnce(prompt: outgoingPrompt)
                : TextOnlyOutcome(blocked: scoped == nil
                    ? "Configure a primary provider and fallback chain, allow external text requests, then re-enter keys for their exact endpoints."
                    : "No provider request authorized.", route: "authorized-provider")
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if engine.providerRequestAttempted {
                    self.runGate.noteProviderAttemptObserved(tag: runTag)
                }
                if self.runGate.activeRunTag == runTag,
                   case .cancelRequested = self.runGate.phase {
                    // Exact worker returned; no further request can start.
                    // It cannot prove cancellation of a request already sent to a provider.
                    let uncertain = engine.providerRequestAttempted || outcome.remoteOutcomeUncertain
                    guard self.settleHistoryCancellation(tag: runTag, confirmed: !uncertain,
                        reason: uncertain ? "Provider may have processed or charged request" : "") else { return }
                    if uncertain { self.runGate.resolveTextWorkerExit(tag: runTag) }
                    self.stopThinkingState(doneLabel: uncertain
                        ? "Stopped locally — provider outcome unconfirmed" : "Cancelled before request", sticky: true)
                    return
                }
                // Stale / superseded / stopped run never presents.
                guard self.uiGeneration == gen, self.activeRunID == runID else {
                    agentEventLog("TEXTONLY stale run=\(runID) gen=\(gen)")
                    return
                }
                if outcome.cancelled {
                    agentEventLog("TEXTONLY cancelled run=\(runID)")
                    if let tag = self.activeIdentity?.tag, self.runGate.activeRunTag == tag {
                        self.runGate.markCancelRequested()
                        let uncertain = outcome.remoteOutcomeUncertain || engine.providerRequestAttempted
                        _ = self.settleHistoryCancellation(tag: tag, confirmed: !uncertain,
                            reason: uncertain ? "Provider may have processed or charged request" : "")
                        if uncertain { self.runGate.resolveTextWorkerExit(tag: tag) }
                    }
                    self.stopThinkingState(doneLabel: outcome.remoteOutcomeUncertain
                        ? "Stopped locally — provider outcome unconfirmed" : "Cancelled before request")
                    return
                }
                let ok = outcome.ok
                if let tag = self.activeIdentity?.tag {
                    guard self.settleRun(tag: tag, generation: gen, success: ok,
                        reason: outcome.blocked ?? "text-only failed", uncertain: outcome.remoteOutcomeUncertain) else { return }
                    if outcome.remoteOutcomeUncertain { self.runGate.resolveTextWorkerExit(tag: tag) }
                }
                let summary = ok ? (outcome.routeNote.map { $0 + "\n\n" } ?? "") + outcome.text
                    : (outcome.blocked ?? "text-only failed")
                        + (outcome.remoteOutcomeUncertain ? "\nRemote outcome or charges may be unknown. No replay." : "")
                let title = ok ? "SoloDive · Text-only reply" : "SoloDive · Text-only blocked"
                let presented = self.showGenUICard(
                    title: title,
                    summary: summary,
                    preflightRepeat: false,
                    source: .terminal(
                        entryID: TextOnlyTaskEngine.resultID(runID: runID),
                        runID: runID
                    ),
                    verifiedContextSuccess: ok && authorized != nil
                        && engine.providerRequestAttempted && !outcome.remoteOutcomeUncertain
                        && ["authorized-provider", "authorized-advisory"].contains(outcome.route)
                )
                agentEventLog("TEXTONLY present=\(presented) ok=\(ok) run=\(runID) route=\(outcome.route)")
                self.stopThinkingState(doneLabel: ok ? "Done ✓" : (outcome.remoteOutcomeUncertain
                    ? "Provider outcome unconfirmed" : "Blocked"))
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

    // History integration tests use the same production capture and settlement
    // helpers with an injected temporary store; no startup, AX or UI is invoked.
    func qaHistoryCapture(identity: RunIdentity, scope: HistoryMemoryScope) throws {
        selectConversationHistoryScope(scope)
        try localHistory.setEnabled(true, scope: scope)
        activeRunID = identity.runID
        activeIdentity = identity
        beginHistoryCapture(identity: identity, targetBundleID: "fixture.app")
    }
    func qaHistoryRecords(scope: HistoryMemoryScope) -> [HistoryRecord] {
        localHistory.records(scope: scope)
    }
    func qaAbandonHistoryForStop(tag: String) {
        abandonActiveRun(reason: "stop", preservingHistoryTag: tag)
    }


    // Synthetic context-scope checks use the same selection invalidation as
    // the History Manager; no renderer, clipboard, AX, task or provider calls.
    func qaSelectConversationScope(_ scope: HistoryMemoryScope?) {
        selectConversationHistoryScope(scope)
    }
    var qaConversationPin: String { conversationBoundary.pin }
    var qaActiveProjectMatches: Bool { conversationBoundary.matches(activeTaskProjectPin) }
    func qaPrimeConversationScope(runID: String) {
        activeTaskProjectPin = conversationBoundary.pin
        activeConversationOrigin = ActiveConversationOrigin(runID:runID,
            projectPin:conversationBoundary.pin,request:"fixture request",route:.textOnly,scope:.textOnly)
        conversation = ScopedConversation(context:ConversationContext(runID:runID,prompt:"fixture request",
            result:"fixture answer",project:conversationBoundary.pin),scope:.textOnly,route:.textOnly)
        pendingCardFollowRequest = "continue"
        pendingFollowEnvelope = "fixture prior envelope"
        currentFreshRequest = "fixture request"
        scopedRecentPrompts = ["fixture request"]
        followContextDelivery = ContextStore.transferFollow(
            ContextStore.prepareFollow(pair:conversation, request:"continue",activeRunID:runID,
                project:conversationBoundary.pin,route:.textOnly,currentScope:.textOnly,explicitCard:true),
            newRunID:UUID().uuidString,generation:uiGeneration)
        discordOriginRunID = runID
    }
    var qaPriorScopeStatePresent: Bool {
        conversation != nil || activeConversationOrigin != nil || pendingCardFollowRequest != nil ||
            followContextDelivery != nil || pendingFollowEnvelope != nil || currentFreshRequest != nil ||
            discordDraftOrigin != nil || discordOriginRunID != nil || !scopedRecentPrompts.isEmpty
    }
    func qaScopedContextSelectionID() -> UUID { localContextSlot.beginSelection() }
    func qaContextSelectionCurrent(_ id:UUID) -> Bool { localContextSlot.isCurrent(id) }

    // LANE-B observation only. Same-file private access. No production behavior.
    var e2eUiGeneration: Int { uiGeneration }
    static func e2eIsEnterTaskField(role: String?, placeholder: String?) -> Bool {
        isEnterTaskField(role: role, placeholder: placeholder)
    }
}
#endif
