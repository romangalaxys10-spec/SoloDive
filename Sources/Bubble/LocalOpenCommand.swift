// R03 user entrypoint for literal, explicitly reviewed local app opening.
// No shell, web helper, generic UI input, activation, or Agent! dispatch.
import AppKit
import Foundation

enum LocalOpenIntent: Equatable {
    case notOpen
    case invalid
    case literal(String)

    static func parse(_ raw: String) -> Self {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        guard lower == "open" || lower.hasPrefix("open ") || lower.hasPrefix("open\t") ||
              lower.hasPrefix("open\n") else { return .notOpen }
        guard lower.hasPrefix("open "),
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return .invalid }
        var name = String(text.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        if name.lowercased().hasSuffix(".app") { name = String(name.dropLast(4)) }
        guard !name.isEmpty, name.utf8.count <= 120,
              !name.contains(".."), !name.hasPrefix("-"),
              name.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.contains($0) || " -_+".unicodeScalars.contains($0)
              }) else { return .invalid }
        return .literal(name)
    }
}

/// Shared pure decision used by both Bubble submit entry points. No backend
/// probing is needed to recognize literal opens or blocked legacy paths.
enum LocalOpenEntryDecision: Equatable {
    case notLocal
    case review(LocalOpenIntent)
    case replayRefused
    case legacyLocalUnavailable
    case webUnavailable
}

enum LocalOpenEntrypoint {
    static func decide(text: String, textOnly: Bool, pendingFollow: Bool,
                       continuation: Bool, originalOverride: String?) -> LocalOpenEntryDecision {
        guard !textOnly else { return .notLocal }
        let intent = LocalOpenIntent.parse(text)
        let replay = originalOverride.map { LocalOpenIntent.parse($0) != .notOpen } == true
        if intent != .notOpen || replay {
            guard originalOverride == nil, !pendingFollow, !continuation else { return .replayRefused }
            return .review(intent)
        }
        if unsupportedLegacyLocal(text) { return .legacyLocalUnavailable }
        if webIntent(text) { return .webUnavailable }
        return .notLocal
    }

    static func unsupportedLegacyLocal(_ text: String) -> Bool {
        let q = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return ["screenshot", "copy screenshot", "mute", "mute audio", "volume up", "volume down"].contains(q)
    }

    static func webIntent(_ text: String) -> Bool {
        let lower = text.lowercased()
        let desktopHints = ["roblox", "finder", "xcode", "terminal", "system settings", "notes", "spotify", "slack", "discord"]
        if desktopHints.contains(where: { lower.contains($0) }) { return false }
        let webHints = ["http://", "https://", "chrome", "browser", "website", "search", "online", "ticket", "flight", "hotel", "bus ", "price", "google", ".com", ".org", ".asia", ".io"]
        return webHints.contains(where: { lower.contains($0) })
    }
}

struct LocalOpenCandidate: Equatable {
    let name: String
    let path: String
    let bundleID: String?
    /// In-process metadata stamp for the exact bundle, Info.plist and
    /// executable observed at review; never persisted or sent externally.
    let artifactStamp: String?

    var canReview: Bool {
        // Only direct third-party bundles in /Applications. System apps,
        // the companion/Agent! itself, archived/test/symlink bundles and
        // known sensitive startup surfaces do not get a hidden launch.
        let url = URL(fileURLWithPath: path)
        guard let id = bundleID, !id.isEmpty,
              let artifactStamp, !artifactStamp.isEmpty,
              url.deletingLastPathComponent().path == "/Applications",
              url.lastPathComponent == name + ".app",
              url.standardizedFileURL.path == path,
              url.resolvingSymlinksInPath().path == path else { return false }
        let lower = id.lowercased()
        let forbidden = [
            "com.apple.", "agent.app.", "local.opensky.", "com.local.agent",
            "com.1password.", "com.agilebits.", "com.bitwarden.", "org.keepassxc.",
            "com.passwordwallet."
        ]
        guard !forbidden.contains(where: { lower.hasPrefix($0) }),
              !["agent!", "agent", "solodive", "opensky"].contains(name.lowercased()) else { return false }
        return ReviewedNativeApp(approvalID: UUID(), path: path, bundleID: id).valid
    }
}

enum LocalOpenSelection: Equatable {
    case ready(LocalOpenCandidate)
    case refused(NativeScopeError)
}

/// Enumerate exact root filenames only. An unreadable catalog is unknown;
/// duplicate names, symlinks, unavailable metadata and protected apps are
/// never picked by order, fuzzy matching or model output.
enum LocalOpenCatalog {
    static let roots = ["/Applications", "/System/Applications", "/System/Applications/Utilities"]

    static func sameName(_ lhs: String, _ rhs: String) -> Bool {
        lhs.precomposedStringWithCanonicalMapping.lowercased()
            == rhs.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func candidates(named name: String) -> [LocalOpenCandidate]? {
        var matches: [LocalOpenCandidate] = []
        for root in roots {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: root) else { return nil }
            for item in entries where item.hasSuffix(".app") {
                let base = String(item.dropLast(4))
                guard sameName(base, name) else { continue }
                let url = URL(fileURLWithPath: root).appendingPathComponent(item, isDirectory: true)
                let bundle = Bundle(url: url)
                let bid = bundle?.bundleIdentifier
                let stamp = bundle.flatMap { stampOf(bundle: $0, at: url) }
                matches.append(LocalOpenCandidate(name: base, path: url.standardizedFileURL.path,
                                                  bundleID: bid, artifactStamp: stamp))
            }
        }
        return matches
    }

    private static func stampOf(bundle: Bundle, at url: URL) -> String? {
        // File metadata, not executing the app or reading unrelated contents.
        // A replaced inode/executable, changed Info.plist, symlink or missing
        // metadata cannot carry over the prior review.
        guard let executable = bundle.executableURL?.standardizedFileURL,
              executable.path.hasPrefix(url.standardizedFileURL.path + "/Contents/MacOS/"),
              executable.resolvingSymlinksInPath().path == executable.path else { return nil }
        let info = url.appendingPathComponent("Contents/Info.plist")
        var stamps: [String] = []
        for file in [url, info, executable] {
            guard file.resolvingSymlinksInPath().path == file.standardizedFileURL.path,
                  let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let dev = attrs[.systemNumber] as? NSNumber,
                  let inode = attrs[.systemFileNumber] as? NSNumber,
                  let size = attrs[.size] as? NSNumber,
                  let modified = attrs[.modificationDate] as? Date else { return nil }
            stamps.append("\(file.path)|\(dev)|\(inode)|\(size)|\(modified.timeIntervalSince1970.bitPattern)")
        }
        return stamps.joined(separator: ";")
    }

    static func select(name: String, candidates: [LocalOpenCandidate]?) -> LocalOpenSelection {
        guard let candidates else { return .refused(.unknown) }
        let matches = candidates.filter { sameName($0.name, name) }
        guard !matches.isEmpty else { return .refused(.unavailable) }
        guard matches.count == 1 else { return .refused(.ambiguous) }
        let match = matches[0]
        guard match.canReview else { return .refused(.unsafeSurface) }
        return .ready(match)
    }
}

enum LocalOpenOutcome: Equatable {
    case launched
    case alreadyRunning
    case refused(NativeScopeError)
}

extension LocalOpenOutcome {
    var successful: Bool {
        self == .launched || self == .alreadyRunning
    }
    var uncertain: Bool { self == .refused(.uncertainEffect) }
    var label: String {
        switch self {
        case .launched: return "Opened in background"
        case .alreadyRunning: return "App already running — focus unchanged"
        case .refused(.invalidSelection): return "Use the literal request: open App Name"
        case .refused(.unavailable): return "No exact installed app match — nothing opened"
        case .refused(.ambiguous): return "Several matching apps — open the intended app manually"
        case .refused(.unsafeSurface): return "Protected or unverified app — open manually"
        case .refused(.noConsent): return "Open cancelled before launch"
        case .refused(.changed), .refused(.wrongTarget): return "App or target changed — nothing opened"
        case .refused(.uncertainEffect): return "Open outcome unconfirmed — review app before retrying"
        case .refused(.held): return "Held — nothing opened"
        case .refused(.alreadyUsed): return "Another or previous open is unresolved — no launch"
        case .refused: return "App state unavailable — nothing opened"
        }
    }
}

/// The actual local user route. A human reviews the exact candidate;
/// afterwards resolve the same literal against a new catalog and require the
/// exact same candidate, generation and RunGate state. The executor verifies
/// app identity and keeps focus unchanged; no fallback path exists.
@MainActor final class LocalOpenFlow {
    private let catalog: (String) -> [LocalOpenCandidate]?
    private let executor: NativeLaunchExecutor
    private let held: () -> Bool
    private var lastDrain: (tag: String, receipt: NativeLaunchDrainReceipt)?

    init(catalog: @escaping (String) -> [LocalOpenCandidate]?,
         executor: NativeLaunchExecutor, held: @escaping () -> Bool) {
        self.catalog = catalog; self.executor = executor; self.held = held
    }

    @discardableResult
    func submit(intent: LocalOpenIntent, gate: RunGate, tag: String,
                stillCurrent: () -> Bool, review: (LocalOpenCandidate) -> Bool,
                completion: @escaping (LocalOpenOutcome) -> Void) -> Bool {
        func permitted() -> Bool {
            guard gate.activeRunTag == tag, !gate.stopRequestClaimed,
                  !gate.mayHaveDispatched, !held(), stillCurrent() else { return false }
            guard case .submitting = gate.phase else { return false }
            return true
        }
        // A duplicate invocation (including same tag while executing) cannot
        // even call the terminal callback and release the original worker.
        guard permitted() else { return false }
        gate.selectRoute(.local, tag: tag)
        guard gate.route == .local else { return false }
        lastDrain = nil
        guard case .literal(let name) = intent else { completion(.refused(.invalidSelection)); return true }
        let selected = LocalOpenCatalog.select(name: name, candidates: catalog(name))
        guard case .ready(let candidate) = selected, let bid = candidate.bundleID else {
            if case .refused(let why) = selected { completion(.refused(why)) }
            else { completion(.refused(.invalidSelection)) }
            return true
        }
        // No approval can be created by the parser, old history, or an LLM.
        guard permitted() else { completion(.refused(.changed)); return true }
        guard review(candidate) else { completion(.refused(.noConsent)); return true }
        guard permitted(), LocalOpenCatalog.select(name: name, candidates: catalog(name)) == .ready(candidate) else {
            completion(.refused(.changed)); return true
        }
        let approval = ReviewedNativeApp(approvalID: UUID(), path: candidate.path, bundleID: bid)
        // Track potential side effect before entering executor, even if it
        // synchronously reports an already-running app or a preflight refusal.
        gate.recordDispatchAttempt(tag: tag)
        gate.markExecuting(runTag: tag)
        executor.launch(approval, onDrained: { [weak self] receipt in
            self?.lastDrain = (tag, receipt)
        }) { outcome in
            switch outcome {
            case .launched: completion(.launched)
            case .reused: completion(.alreadyRunning)
            case .blocked(let reason): completion(.refused(reason))
            }
        }
        return true
    }

    /// A fresh exact observation only after the actual OS worker callback.
    /// The GUI must review it then obtain the same snapshot again.
    func reconciliation(tag: String) -> NativeLaunchReconciliation? {
        guard let drain = lastDrain, drain.tag == tag else { return nil }
        return executor.reconciliation(drain.receipt)
    }

    func consumeReconciliation(tag: String, reviewed: NativeLaunchReconciliation,
                               userConfirmed: Bool) -> Bool {
        guard userConfirmed, reconciliation(tag: tag) == reviewed else { return false }
        lastDrain = nil
        return true
    }
}
