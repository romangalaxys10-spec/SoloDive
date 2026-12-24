import AppKit
import ApplicationServices
import Foundation

// LANE-STOP — fail-closed upstream cancel for the exact Agent! app
// (bundle identifier "Agent.app.toddbruss").
//
// Matches the 00:51 live verification:
//   - Bottom native Cancel worked: description "Cancel task",
//     help "Cancel running task", identifier "xmark.circle.fill",
//     enabled, NON-EMPTY frame.
//   - Header "Cancel" had NO frame → must be rejected.
//   - AXPress success is NOT "cancelled". Confirmation requires fresh
//     owned cancellation evidence + explicit quiescence + known empty queue.
//
// Fail-closed rules (no waivers):
//   * Exact PID when given; else the UNIQUE running Agent.app.toddbruss.
//     Zero or more than one Agent! → localOnly.
//   * Unique cancel control only. Empty-frame, disabled, and non-matching
//     buttons are never pressed. 0 or >1 candidates → localOnly("ambiguous-cancel").
//   * AXPress only. No confirm action, no Return, no synthetic keyboard,
//     no scripting bridge, no process signal, no other app.
//   * "Press ok" alone is never cancelledConfirmed.
//   * Only that PID's AX windows are walked. No Roblox-specific code.
//
// This module is additive. It does not wire stopCurrentTask, does not
// write a control file, and does not launch Agent!.

/// Observed upstream run phase, as far as AX / optional history can see.
/// Unknown is incomplete evidence, not absence of a run.
public enum UpstreamRunPhase: Equatable {
    case unknown
    case submitting
    case queued
    case executing
    case blocked
    case completed
    case cancelRequested
    case cancelledConfirmed
    case cancelLocalOnly(String)
}

/// Snapshot of one AX cancel control. Value type; press re-observes.
public struct UpstreamCancelControl: Equatable {
    public let pid: pid_t
    public let windowIndex: Int
    public let title: String?
    public let help: String?
    public let identifier: String?
    /// Must be non-empty (width > 1 and height > 1) to be eligible.
    public let frame: CGRect
    public let enabled: Bool

    public init(
        pid: pid_t,
        windowIndex: Int,
        title: String?,
        help: String?,
        identifier: String?,
        frame: CGRect,
        enabled: Bool
    ) {
        self.pid = pid
        self.windowIndex = windowIndex
        self.title = title
        self.help = help
        self.identifier = identifier
        self.frame = frame
        self.enabled = enabled
    }
}

/// The only upstream surface. No process signal, no synthetic keyboard,
/// no scripting bridge, no other app. Implementations must be synchronous.
public protocol UpstreamProbing: AnyObject {
    /// PID of the unique running app with this bundle identifier, else nil.
    /// Nil when zero or more than one instance is running (fail-closed).
    func agentPID(bundleID: String) -> pid_t?

    /// The unique eligible cancel control for this PID, else nil.
    /// Eligible means enabled, frame.width > 1 and frame.height > 1, and
    /// the exact visible Cancel task title/description or help semantics.
    /// SF Symbol identity alone cannot identify a Cancel action.
    func findUniqueCancel(pid: pid_t) -> UpstreamCancelControl?

    /// AXPress on this control only. No fallback action. False if the
    /// control is gone, disabled, ambiguous, or the press errored.
    func press(_ c: UpstreamCancelControl, expectedRunTag: String) -> Bool

    /// Exact current task identity, not a tag found somewhere in the history.
    func currentRunTag(pid: pid_t) -> String?

    /// Fresh cancellation evidence. Nil means an incomplete observation.
    func cancellationEvidence(pid: pid_t, runTag: String) -> UpstreamCancellationEvidence?

    /// Best observed phase from AX static texts / window title,
    /// and from a task_history path only if the prober was given one.
    func readPhase(pid: pid_t) -> UpstreamRunPhase

    /// Owned queued task count for this PID.
    /// >= 0: observed count. < 0 (including -1): unknown / not visible.
    /// Explicit "no current or queued" text returns 0.
    func ownedQueuedCount(pid: pid_t, runTag: String?) -> Int
}

/// A strict observation separate from the approximate display phase.
/// Unknown queue, active task labels, ambiguous status, inaccessible AX
/// surfaces and stale/generic cancellation history cannot confirm Stop.
public struct UpstreamCancellationEvidence: Equatable {
    public let taggedCancellationCount: Int
    public let genericCancellationCount: Int
    public let explicitIdle: Bool
    public let queueCount: Int
    public let hasCurrentTaskLabel: Bool
    public let activeRunTag: String?
    public let eligibleCancelCount: Int
    /// A supported global controller explicitly established that AutoPilot
    /// is disabled for all tabs. Selected-tab/log text and a missing banner
    /// cannot establish this. The pinned native AX backend exposes no such
    /// global positive indication, therefore leaves it false.
    public let autoPilotDisabledAllTabs: Bool

    public init(taggedCancellationCount: Int, genericCancellationCount: Int = 0,
                explicitIdle: Bool, queueCount: Int,
                hasCurrentTaskLabel: Bool, activeRunTag: String? = nil, eligibleCancelCount: Int,
                autoPilotDisabledAllTabs: Bool = false) {
        self.taggedCancellationCount = taggedCancellationCount
        self.genericCancellationCount = genericCancellationCount
        self.explicitIdle = explicitIdle
        self.queueCount = queueCount
        self.hasCurrentTaskLabel = hasCurrentTaskLabel
        self.activeRunTag = activeRunTag
        self.eligibleCancelCount = eligibleCancelCount
        self.autoPilotDisabledAllTabs = autoPilotDisabledAllTabs
    }

    /// An untagged cancellation marker may be attributed only when the
    /// exact owned current task was the sole run before press and the
    /// complete postcondition independently proves no active/queued task.
    public func freshlyAcknowledges(_ baseline: UpstreamCancellationEvidence, runTag: String) -> Bool {
        guard baseline.activeRunTag == runTag else { return false }
        return (baseline.taggedCancellationCount == 0 && taggedCancellationCount == 1) ||
            (baseline.queueCount == 0 && baseline.genericCancellationCount == 0 &&
             genericCancellationCount == 1)
    }

    public var isQuiescent: Bool {
        explicitIdle && queueCount == 0 && !hasCurrentTaskLabel && eligibleCancelCount == 0 &&
            autoPilotDisabledAllTabs
    }
}

/// Alias so `AXUpstreamProber: UpstreamProber` also reads correctly.
public typealias UpstreamProber = UpstreamProbing

public enum UpstreamStopOutcome: Equatable {
    case cancelledConfirmed(phase: UpstreamRunPhase, presses: Int, elapsed: TimeInterval)
    case localOnly(reason: String)

    public var isConfirmed: Bool {
        if case .cancelledConfirmed = self { return true }
        return false
    }

    public var localReason: String? {
        if case .localOnly(let r) = self { return r }
        return nil
    }
}

/// Fail-closed upstream stop. One AXPress on the unique eligible control,
/// then a bounded poll for a positive postcondition. Never treats a
/// successful press as cancellation.
public final class UpstreamStop {

    public static let agentBundleID = "Agent.app.toddbruss"
    public static let confirmTimeout: TimeInterval = 8.0
    public static let pollInterval: TimeInterval = 0.25

    /// Exact SF Symbol identifier observed on the working bottom Cancel.
    public static let expectedIdentifier = "xmark.circle.fill"
    /// Substring observed in the working control's AX help.
    public static let expectedHelpFragment = "Cancel running task"
    /// Substring observed in the working control's AX title/description.
    public static let expectedTitleFragment = "Cancel task"

    private let prober: UpstreamProbing
    private let clock: () -> Date
    private let sleep: (TimeInterval) -> Void
    /// Mutation-testing hook. Production callers always use true.
    /// When false, the empty-frame reject is skipped so the header test
    /// can be proven load-bearing.
    private let rejectEmptyFrame: Bool

    public convenience init(
        prober: UpstreamProbing,
        clock: @escaping () -> Date = { Date() },
        sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) {
        self.init(prober: prober, clock: clock, sleep: sleep, rejectEmptyFrame: true)
    }

    /// Internal initializer. `rejectEmptyFrame` is mutation-testing only.
    init(
        prober: UpstreamProbing,
        clock: @escaping () -> Date,
        sleep: @escaping (TimeInterval) -> Void,
        rejectEmptyFrame: Bool
    ) {
        self.prober = prober
        self.clock = clock
        self.sleep = sleep
        self.rejectEmptyFrame = rejectEmptyFrame
    }

    /// Request a real upstream cancel.
    ///
    /// - Parameters:
    ///   - runTag: exact UUID tag of the owned active task. Missing/malformed
    ///     tags are rejected before observing or pressing an upstream control.
    ///   - pid: exact Agent! PID, or the unique running Agent! instance.
    public func requestStop(runTag: String?, pid: pid_t?) -> UpstreamStopOutcome {
        guard let expectedTag = runTag, Self.validRunTag(expectedTag) else {
            return .localOnly(reason: "missing-owned-run")
        }

        let live = prober.agentPID(bundleID: Self.agentBundleID)
        let target: pid_t
        if let requested = pid {
            guard let live, live == requested, requested > 0 else {
                return .localOnly(reason: "wrong-pid")
            }
            target = requested
        } else {
            guard let live, live > 0 else {
                return .localOnly(reason: "no-unique-agent")
            }
            target = live
        }

        // The currently visible active task, never a queued/history prompt,
        // must carry this exact tag. No unscoped already-idle success.
        guard prober.currentRunTag(pid: target) == expectedTag else {
            return .localOnly(reason: "unverified-active-run")
        }
        guard let control = prober.findUniqueCancel(pid: target),
              control.pid == target,
              Self.isEligibleCancel(control, rejectEmptyFrame: rejectEmptyFrame) else {
            return .localOnly(reason: "ambiguous-cancel")
        }

        // Native Agent! Stop clears its entire main task queue; exact active
        // ownership alone is insufficient. Require a fresh explicit *global*
        // queue count zero before authorizing any press. Unknown/nonzero is
        // manual-only. The native prober repeats this check at the action.
        guard let baseline = prober.cancellationEvidence(pid: target, runTag: expectedTag),
              baseline.activeRunTag == expectedTag, baseline.queueCount == 0 else {
            return .localOnly(reason: "queue-or-active-run-unverified")
        }
        let started = clock()
        guard prober.agentPID(bundleID: Self.agentBundleID) == target,
              prober.currentRunTag(pid: target) == expectedTag,
              prober.press(control, expectedRunTag: expectedTag) else {
            return .localOnly(reason: "press-failed")
        }

        // A fresh exact-tag receipt (or new cancellation marker correlated
        // to the sole previously verified active task) AND explicit idle with a known EMPTY
        // global queue and no remaining current task or cancel control.
        // The global count is intentionally stricter than a guessed owned
        // count because Agent! does not expose task-specific queue deletion.
        // Require two consecutive fresh positive observations.
        let deadline = started.addingTimeInterval(Self.confirmTimeout)
        var positiveReads = 0
        // Independent iteration bound also handles a backward wall-clock
        // correction. Each production snapshot has a separate node/time cap.
        var polls = 0
        let maxPolls = Int(Self.confirmTimeout / Self.pollInterval)
        while polls < maxPolls && clock() < deadline {
            polls += 1
            guard prober.agentPID(bundleID: Self.agentBundleID) == target else {
                return .localOnly(reason: "agent-changed")
            }
            if let now = prober.cancellationEvidence(pid: target, runTag: expectedTag),
               now.isQuiescent,
               now.freshlyAcknowledges(baseline, runTag: expectedTag) {
                positiveReads += 1
                if positiveReads >= 2 {
                    return .cancelledConfirmed(phase: .cancelledConfirmed, presses: 1,
                                               elapsed: max(0, clock().timeIntervalSince(started)))
                }
            } else {
                positiveReads = 0
            }
            sleep(Self.pollInterval)
        }
        return .localOnly(reason: "no-confirm")
    }

    public static func validRunTag(_ tag: String) -> Bool {
        guard tag.hasPrefix("[[RUN:"), tag.hasSuffix("]]") else { return false }
        let id = String(tag.dropFirst(6).dropLast(2))
        return id.count == 36 && UUID(uuidString: id) != nil
    }

    /// Parse a unique, leading Current task label. Multiple labels (even
    /// identical ones on distinct elements), multiline output, malformed
    /// bracket wrappers and tags embedded in prompts are unverified.
    public static func currentTag(from texts: [String]) -> String? {
        let rows = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.hasPrefix("Current task:") }
        guard rows.count == 1, let row = rows.first,
              !row.contains("\n"), !row.contains("\r") else { return nil }
        let payload = String(row.dropFirst("Current task:".count))
            .trimmingCharacters(in: .whitespaces)
        let wrapped = payload.hasPrefix("[[[RUN:")
        let normalized = wrapped ? String(payload.dropFirst()) : payload
        guard normalized.hasPrefix("[[RUN:"), let end = normalized.range(of: "]]") else {
            return nil
        }
        let tag = String(normalized[..<end.upperBound])
        guard validRunTag(tag) else { return nil }
        var tail = normalized[end.upperBound...]
        if wrapped {
            guard tail.first == "]" else { return nil }
            tail = tail.dropFirst()
        }
        guard tail.isEmpty || tail.first?.isWhitespace == true else { return nil }
        let body = tail.drop(while: { $0.isWhitespace })
        guard !body.hasPrefix("[[RUN:"), !body.hasPrefix("[[[RUN:") else { return nil }
        return tag
    }

    /// Eligibility for the unique cancel control.
    ///
    /// Matches observed native Cancel semantics and a real enabled frame.
    /// The icon identifier alone is not sufficient (it is a common close
    /// glyph). Exact label or help only, not arbitrary text mentioning cancel.
    ///
    /// `rejectEmptyFrame` is the mutation switch. Skipping it must make
    /// the header no-frame test fail (the header becomes pressable).
    public static func isEligibleCancel(
        _ c: UpstreamCancelControl,
        rejectEmptyFrame: Bool = true
    ) -> Bool {
        guard c.enabled else { return false }
        if rejectEmptyFrame {
            // Header "Cancel" had no frame. Zero / tiny / null / NaN frames
            // are never eligible. Strictly greater than 1 point.
            guard c.frame.width > 1, c.frame.height > 1 else { return false }
            guard !c.frame.isNull, !c.frame.isEmpty else { return false }
            guard c.frame.width.isFinite, c.frame.height.isFinite else { return false }
        }
        let title = c.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let help = c.help?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard title == expectedTitleFragment || help == expectedHelpFragment else { return false }
        // Do not allow a conflicting title for a different action, even
        // if the help happens to mention the right action.
        if let title, !title.isEmpty, title != expectedTitleFragment && title != "Cancel" { return false }
        return true
    }


}

/// Exact process incarnation at the actual delivery attempt. PID and
/// bundle alone cannot distinguish a restarted/reused process.
public struct UpstreamProcessIdentity: Equatable {
    public let pid: pid_t
    public let launchDate: Date
    public let bundlePath: String
    public let executablePath: String

    public init(pid: pid_t, launchDate: Date, bundlePath: String, executablePath: String) {
        self.pid = pid
        self.launchDate = launchDate
        self.bundlePath = bundlePath
        self.executablePath = executablePath
    }

    public var valid: Bool {
        pid > 0 && !bundlePath.isEmpty && !executablePath.isEmpty
    }

    /// Pure comparison used at native observation and press boundaries.
    public func matches(_ fresh: UpstreamProcessIdentity?) -> Bool {
        guard valid, let fresh, fresh.valid else { return false }
        return self == fresh
    }
}

// MARK: - Real AX prober

/// Real Accessibility implementation scoped to one PID.
/// Walks only that PID's windows. Never system-wide. Never another app.
/// Never sends a confirm action, Return, or synthetic event.
public final class AXUpstreamProber: UpstreamProbing {

    /// Optional verified task-history path. Default nil: AX only.
    public var taskHistoryURL: URL?

    /// Depth limit so a pathological AX tree cannot hang the poll.
    private let maxDepth: Int

    private let expectedProcess: UpstreamProcessIdentity?

    public init(taskHistoryURL: URL? = nil, maxDepth: Int = 16,
                expectedProcess: UpstreamProcessIdentity? = nil) {
        self.taskHistoryURL = taskHistoryURL
        self.maxDepth = max(1, maxDepth)
        self.expectedProcess = expectedProcess
    }

    /// Read-only unique exact Agent! process identity. Unavailable launch
    /// date/paths or more than one Agent! instance are unknown.
    public static func processIdentity(pid: pid_t) -> UpstreamProcessIdentity? {
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == UpstreamStop.agentBundleID && !$0.isTerminated
        }
        guard running.count == 1, let app = running.first,
              app.processIdentifier == pid, pid > 0,
              let launched = app.launchDate,
              let bundle = app.bundleURL?.standardizedFileURL.path,
              let executable = app.executableURL?.standardizedFileURL.path else { return nil }
        let identity = UpstreamProcessIdentity(pid: pid, launchDate: launched,
                                                bundlePath: bundle, executablePath: executable)
        return identity.valid ? identity : nil
    }

    /// Unique running Agent.app.toddbruss, else nil.
    /// Zero or more than one instance is nil (fail-closed).
    public func agentPID(bundleID: String) -> pid_t? {
        let running = NSWorkspace.shared.runningApplications.filter { app in
            app.bundleIdentifier == bundleID && !app.isTerminated
        }
        guard running.count == 1, let only = running.first else { return nil }
        let pid = only.processIdentifier
        guard pid > 0 else { return nil }
        if let expectedProcess,
           !expectedProcess.matches(Self.processIdentity(pid: pid)) { return nil }
        return pid
    }

    public func findUniqueCancel(pid: pid_t) -> UpstreamCancelControl? {
        guard let snapshot = stopSnapshot(pid: pid), snapshot.controls.count == 1 else { return nil }
        return snapshot.controls.first?.control
    }

    /// Re-observe all candidates and the exact task label in the same
    /// window as the eligible control. No press on stale snapshots.
    public func press(_ c: UpstreamCancelControl, expectedRunTag: String) -> Bool {
        guard UpstreamStop.validRunTag(expectedRunTag),
              c.pid > 0, agentPID(bundleID: UpstreamStop.agentBundleID) == c.pid,
              let fresh = stopSnapshot(pid: c.pid),
              fresh.controls.count == 1, let target = fresh.controls.first,
              UpstreamStop.currentTag(from: fresh.rows.map { $0.text }) == expectedRunTag,
              UpstreamStop.currentTag(from: fresh.rows.filter { $0.windowIndex == c.windowIndex }.map { $0.text }) == expectedRunTag,
              Self.strictCancellationEvidence(from: fresh.rows.map { $0.text }, runTag: expectedRunTag,
                                              eligibleCancelCount: fresh.controls.count)?.queueCount == 0 else {
            return false
        }
        let observed = target.control
        guard observed.pid == c.pid, observed.windowIndex == c.windowIndex,
              observed.identifier == c.identifier, observed.title == c.title,
              observed.help == c.help, UpstreamStop.isEligibleCancel(observed),
              abs(observed.frame.minX - c.frame.minX) < 4,
              abs(observed.frame.minY - c.frame.minY) < 4,
              abs(observed.frame.width - c.frame.width) < 4,
              abs(observed.frame.height - c.frame.height) < 4 else { return false }

        var actions: CFArray?
        guard AXUIElementCopyActionNames(target.element, &actions) == .success,
              let names = actions as? [String], names.contains(kAXPressAction) else { return false }

        // Final full observation after matching the control, including the
        // global queue immediately before AXPress. Native Stop clears all
        // queued tasks. A changed queue, unknown evidence, or replacement
        // control aborts without any fallback action.
        guard let final = stopSnapshot(pid: c.pid), final.controls.count == 1,
              let finalTarget = final.controls.first, CFEqual(finalTarget.element, target.element),
              finalTarget.control == observed,
              let finalEvidence = Self.strictCancellationEvidence(from: final.rows.map { $0.text },
                  runTag: expectedRunTag, eligibleCancelCount: final.controls.count),
              finalEvidence.activeRunTag == expectedRunTag, finalEvidence.queueCount == 0 else { return false }
        let labels = final.rows.filter { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("Current task:") }
        let queueRows = final.rows.filter { row in
            let t = row.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return t == "0 queued" || t == "no queued tasks" || t == "no current or queued task"
        }
        // Re-read the exact status elements once more before the single native
        // call; stale zero or active-tag evidence is not a cancellation permit.
        let rereadQueue = queueRows.flatMap { staticRows($0.element) }
        guard labels.count == 1, let label = labels.first, label.windowIndex == c.windowIndex,
              axString(label.element, kAXRoleAttribute) == kAXStaticTextRole,
              UpstreamStop.currentTag(from: staticRows(label.element)) == expectedRunTag,
              Self.strictCancellationEvidence(from: rereadQueue, runTag: expectedRunTag,
                  eligibleCancelCount: final.controls.count)?.queueCount == 0,
              axBool(finalTarget.element, kAXEnabledAttribute) == true,
              agentPID(bundleID: UpstreamStop.agentBundleID) == c.pid else { return false }
        return AXUIElementPerformAction(finalTarget.element, kAXPressAction as CFString) == .success
    }

    public func currentRunTag(pid: pid_t) -> String? {
        guard let snapshot = stopSnapshot(pid: pid) else { return nil }
        return UpstreamStop.currentTag(from: snapshot.rows.map { $0.text })
    }

    public func cancellationEvidence(pid: pid_t, runTag: String) -> UpstreamCancellationEvidence? {
        guard let snapshot = stopSnapshot(pid: pid) else { return nil }
        return Self.strictCancellationEvidence(from: snapshot.rows.map { $0.text },
                                               runTag: runTag,
                                               eligibleCancelCount: snapshot.controls.count)
    }

    /// Positive direct preflight/idle observation, separate from the
    /// approximate readPhase display classifier. No history fallback.
    public func verifiedIdle(pid: pid_t) -> Bool {
        guard let snapshot = stopSnapshot(pid: pid) else { return false }
        return Self.strictCancellationEvidence(from: snapshot.rows.map { $0.text },
                                               runTag: nil,
                                               eligibleCancelCount: snapshot.controls.count)?.isQuiescent == true
    }

    /// Strict parser, not a substring classifier. A tagged cancel receipt
    /// is an adapter contract: if Agent! only exposes generic Cancelled/Done
    /// text, no tagged acknowledgement can be inferred from that history.
    static func strictCancellationEvidence(from texts: [String], runTag: String?,
                                           eligibleCancelCount: Int,
                                           autoPilotDisabledAllTabs: Bool = false) -> UpstreamCancellationEvidence? {
        if let runTag, !UpstreamStop.validRunTag(runTag) { return nil }
        guard eligibleCancelCount >= 0, !texts.isEmpty else { return nil }
        let allRows = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let rows = allRows.filter { !$0.isEmpty && !$0.contains("\r") && !$0.contains("\n") }
        let statuses = rows.map { $0.lowercased() }
        let busyStatuses: Set<String> = ["llm settings running", "llm settings working",
                                         "llm settings thinking", "llm settings executing",
                                         "thinking…", "executing", "running", "cancelling…"]
        let exactIdle = (statuses.contains("llm settings idle") || statuses.contains("no current or queued task")) &&
            !statuses.contains(where: { busyStatuses.contains($0) })
        let queueRows = statuses.compactMap { row -> Int? in
            if row == "no current or queued task" || row == "no queued tasks" { return 0 }
            let pieces = row.split(separator: " ")
            guard pieces.count == 2, pieces[1] == "queued", let n = Int(pieces[0]), n >= 0 else { return nil }
            return n
        }
        let active = allRows.contains { $0.hasPrefix("Current task:") }
        let contradictoryCurrent = active && statuses.contains("no current or queued task")
        let queueCount = queueRows.isEmpty || contradictoryCurrent ? -1
            : (Set(queueRows).count == 1 ? queueRows[0] : -1)
        // Require the original case-sensitive run tag and a complete row;
        // a copied prompt that only mentions the tag is NOT a receipt.
        let receipts: Set<String>
        if let runTag {
            receipts = Set([
                "Cancelled task \(runTag)", "Canceled task \(runTag)",
                "Cancelled task \(runTag).", "Canceled task \(runTag).",
                "\(runTag) Cancelled.", "\(runTag) Canceled."
            ])
        } else {
            receipts = []
        }
        let count = rows.filter { receipts.contains($0) }.count
        let generic = rows.filter { $0 == "Cancelled." || $0 == "Canceled." }.count
        // A current native Auto-Pilot goal or Stop All action is affirmative
        // active evidence. Neither their absence nor selected-tab status is
        // positive proof of global AutoPilot inactivity.
        let activeAutoPilot = statuses.contains { $0.hasPrefix("auto-pilot goal:") ||
            $0 == "stop all" || $0 == "auto-pilot running" }
        return UpstreamCancellationEvidence(taggedCancellationCount: count, genericCancellationCount: generic,
                                            explicitIdle: exactIdle,
                                            queueCount: queueCount, hasCurrentTaskLabel: active,
                                            activeRunTag: UpstreamStop.currentTag(from: allRows),
                                            eligibleCancelCount: eligibleCancelCount,
                                            autoPilotDisabledAllTabs: autoPilotDisabledAllTabs && !activeAutoPilot)
    }

    public func readPhase(pid: pid_t) -> UpstreamRunPhase {
        let texts = observedTexts(pid: pid)
        let joined = texts.joined(separator: "\n")
        let phase = Self.classify(joined)
        if phase != .unknown { return phase }
        if let url = taskHistoryURL {
            return Self.classify((try? String(contentsOf: url, encoding: .utf8)) ?? "")
        }
        return .unknown
    }

    public func ownedQueuedCount(pid: pid_t, runTag: String?) -> Int {
        let texts = observedTexts(pid: pid)
        return Self.queuedCount(from: texts.joined(separator: "\n"))
    }

    // MARK: Classification (pure, testable)

    /// Order matters. A current running/thinking signal wins over an old
    /// "Cancelled" in a history list. Positive idle text is required for
    /// confirmation; UpstreamStop never invents it.
    static func classify(_ raw: String) -> UpstreamRunPhase {
        let text = raw.lowercased()
        guard !text.isEmpty else { return .unknown }

        let running = text.contains("executing")
            || text.contains("running")
            || text.contains("thinking")
            || text.contains("in progress")
            || text.contains("working")

        let cancelRequested = text.contains("cancelling")
            || text.contains("canceling")
            || text.contains("cancel requested")
            || text.contains("stopping")

        let cancelled = text.contains("cancelled") || text.contains("canceled")

        let idleEmpty = text.contains("no current or queued")
            || text.contains("no current or queued task")
            || text.contains("idle")

        let done = text.contains("done")
        let queued = text.contains("queued")
        let blocked = text.contains("blocked")
            || text.contains("waiting for permission")
            || text.contains("waiting for approval")
        let submitting = text.contains("submitting") || text.contains("sending")

        if running { return .executing }
        if cancelRequested { return .cancelRequested }
        if cancelled { return .cancelledConfirmed }
        if idleEmpty { return .completed }
        if done { return .completed }
        if queued { return .queued }
        if blocked { return .blocked }
        if submitting { return .submitting }
        return .unknown
    }

    /// Explicit empty queue → 0. Counted "N queued" → N (max if several).
    /// "queued" with no number, or no queue signal → -1 (unknown).
    static func queuedCount(from raw: String) -> Int {
        let text = raw.lowercased()
        guard !text.isEmpty else { return -1 }
        if text.contains("no current or queued") { return 0 }
        if text.contains("no queued") { return 0 }
        guard let re = try? NSRegularExpression(pattern: #"(?<!\S)(\d{1,3})\s+queued"#) else {
            return text.contains("queued") ? -1 : -1
        }
        let ns = text as NSString
        let matches = re.matches(
            in: text,
            range: NSRange(location: 0, length: ns.length)
        )
        var maxQ: Int?
        for m in matches {
            guard m.numberOfRanges > 1,
                  let n = Int(ns.substring(with: m.range(at: 1))),
                  n >= 0
            else { continue }
            maxQ = max(maxQ ?? -1, n)
        }
        if let maxQ { return maxQ }
        // "queued" mentioned without a count: unknown, never guessed as 1.
        return -1
    }

    // MARK: AX walking

    private struct Snap {
        let element: AXUIElement
        let control: UpstreamCancelControl
    }

    private struct StaticRow {
        let element: AXUIElement
        let windowIndex: Int
        let text: String
    }

    private struct StopAXSnapshot {
        var controls: [Snap] = []
        var rows: [StaticRow] = []
    }

    private func staticRows(_ element: AXUIElement) -> [String] {
        // Coalesce matching title/value of one element only, while separate
        // elements remain independent and can make task identity ambiguous.
        let value = axString(element, kAXValueAttribute)
        let title = axString(element, kAXTitleAttribute)
        let label = value == nil && title == nil ? axString(element, kAXDescriptionAttribute) : nil
        return Array(Set([value, title, label].compactMap { $0 }.filter { !$0.isEmpty }))
    }

    /// One bounded walk of the targeted Agent! windows. A failed or
    /// truncated read isn't an empty window/queue. Writable text fields are
    /// explicitly excluded from ownership and cancellation evidence.
    private func stopSnapshot(pid: pid_t) -> StopAXSnapshot? {
        guard pid > 0, agentPID(bundleID: UpstreamStop.agentBundleID) == pid else { return nil }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        var winsRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef)
        guard err == .success, let wins = winsRef as? [AXUIElement], !wins.isEmpty else { return nil }

        var snapshot = StopAXSnapshot()
        var remaining = 2000
        let deadline = ProcessInfo.processInfo.systemUptime + 2.0
        for (index, win) in wins.enumerated() {
            guard scanStopWindow(win, windowIndex: index, pid: pid, depth: 0, statusAllowed: true,
                                 remaining: &remaining, deadline: deadline, into: &snapshot) else { return nil }
        }
        return snapshot
    }

    private func scanStopWindow(_ el: AXUIElement, windowIndex: Int, pid: pid_t, depth: Int,
                                statusAllowed: Bool, remaining: inout Int, deadline: TimeInterval,
                                into snapshot: inout StopAXSnapshot) -> Bool {
        guard depth <= maxDepth, remaining > 0, ProcessInfo.processInfo.systemUptime < deadline,
              let role = axString(el, kAXRoleAttribute) else { return false }
        remaining -= 1
        if role == kAXSheetRole || role == "AXDialog" ||
            axString(el, kAXSubroleAttribute) == "AXDialog" ||
            axBool(el, kAXModalAttribute) == true { return false }
        // The current task and idle markers must come from native status
        // text outside editable, web, and scrollable transcript surfaces.
        // A page, prompt, output or old history row must not be the authority.
        let contentRoles: Set<String> = [kAXScrollAreaRole, kAXTextAreaRole, kAXTextFieldRole,
                                         kAXTableRole, kAXOutlineRole, kAXListRole, "AXWebArea"]
        // Do not walk potentially large/untrusted transcript trees at all.
        // Their labels, buttons and text cannot establish ownership or idle.
        let childStatusAllowed = statusAllowed && !contentRoles.contains(role)
        guard childStatusAllowed else { return true }
        if role == kAXStaticTextRole {
            for t in staticRows(el) {
                snapshot.rows.append(StaticRow(element: el, windowIndex: windowIndex, text: t))
            }
        }
        if role == kAXButtonRole && childStatusAllowed {
            // A button in a transcript/web document cannot be a trusted
            // upstream Stop control even if it resembles the native label.
            let title = axString(el, kAXTitleAttribute) ?? axString(el, kAXDescriptionAttribute)
            let help = axString(el, kAXHelpAttribute)
            let ident = axString(el, kAXIdentifierAttribute)
            let possibleCancel = help?.trimmingCharacters(in: .whitespacesAndNewlines) == UpstreamStop.expectedHelpFragment ||
                title?.trimmingCharacters(in: .whitespacesAndNewlines) == UpstreamStop.expectedTitleFragment
            if possibleCancel {
                guard let enabled = axBool(el, kAXEnabledAttribute) else { return false }
                if enabled, let frame = axRect(el) {
                    let control = UpstreamCancelControl(pid: pid, windowIndex: windowIndex,
                                                       title: title, help: help, identifier: ident,
                                                       frame: frame, enabled: true)
                    if UpstreamStop.isEligibleCancel(control) {
                        snapshot.controls.append(Snap(element: el, control: control))
                    }
                }
            }
        }
        var kidsRef: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kidsRef)
        if result == .noValue || result == .attributeUnsupported { return true }
        guard result == .success, let kids = kidsRef as? [AXUIElement] else { return false }
        for kid in kids {
            guard scanStopWindow(kid, windowIndex: windowIndex, pid: pid, depth: depth + 1,
                                 statusAllowed: childStatusAllowed, remaining: &remaining,
                                 deadline: deadline, into: &snapshot) else { return false }
        }
        return true
    }

    private func observedTexts(pid: pid_t) -> [String] {
        guard pid > 0 else { return [] }
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier == UpstreamStop.agentBundleID,
              !app.isTerminated
        else { return [] }

        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 1.0)
        var winsRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef)
        guard err == .success, let wins = winsRef as? [AXUIElement] else { return [] }

        var texts: [String] = []
        for win in wins {
            if let t = axString(win, kAXTitleAttribute), !t.isEmpty {
                texts.append(t)
            }
            collectTexts(in: win, depth: 0, into: &texts)
        }
        return texts
    }

    private func collectTexts(in el: AXUIElement, depth: Int, into: inout [String]) {
        guard depth <= maxDepth else { return }
        if let role = axString(el, kAXRoleAttribute),
           role == kAXStaticTextRole || role == kAXTextFieldRole
        {
            if let v = axString(el, kAXValueAttribute), !v.isEmpty {
                into.append(v)
            }
            if let t = axString(el, kAXTitleAttribute), !t.isEmpty {
                into.append(t)
            }
        }
        var kidsRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kidsRef)
        guard err == .success, let kids = kidsRef as? [AXUIElement] else { return }
        for kid in kids {
            collectTexts(in: kid, depth: depth + 1, into: &into)
        }
    }

    private func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        guard err == .success else { return nil }
        guard let s = ref as? String else { return nil }
        return s.isEmpty ? nil : s
    }

    private func axBool(_ el: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        guard err == .success, let cf = ref else { return nil }
        if let b = cf as? Bool { return b }
        if let n = cf as? NSNumber { return n.boolValue }
        if cf === kCFBooleanTrue { return true }
        if cf === kCFBooleanFalse { return false }
        return nil
    }

    /// AX has no single frame attribute on this SDK. Position + size → CGRect.
    /// Unreadable position or size is treated as an empty frame (never eligible).
    private func axRect(_ el: AXUIElement) -> CGRect? {
        guard let origin = axPoint(el, kAXPositionAttribute) else { return nil }
        guard let size = axSize(el, kAXSizeAttribute) else { return nil }
        let rect = CGRect(origin: origin, size: size)
        guard !rect.isNull, !rect.isEmpty else { return nil }
        return rect
    }

    private func axPoint(_ el: AXUIElement, _ attr: String) -> CGPoint? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        guard err == .success, let cf = ref else { return nil }
        guard CFGetTypeID(cf) == AXValueGetTypeID() else { return nil }
        let value = cf as! AXValue
        guard AXValueGetType(value) == .cgPoint else { return nil }
        var pt = CGPoint.zero
        guard AXValueGetValue(value, .cgPoint, &pt) else { return nil }
        return pt
    }

    private func axSize(_ el: AXUIElement, _ attr: String) -> CGSize? {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        guard err == .success, let cf = ref else { return nil }
        guard CFGetTypeID(cf) == AXValueGetTypeID() else { return nil }
        let value = cf as! AXValue
        guard AXValueGetType(value) == .cgSize else { return nil }
        var sz = CGSize.zero
        guard AXValueGetValue(value, .cgSize, &sz) else { return nil }
        return sz
    }
}
