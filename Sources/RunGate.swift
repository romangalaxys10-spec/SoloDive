import Foundation

/// One in-flight executor. No silent queue. No replay of a side-effecting task.
/// A second submit is refused until the prior run is confirmed complete,
/// cancelled, or the user explicitly queued it (not implemented as auto-queue).
public enum RunPhase: Equatable {
    case idle
    case submitting(runTag: String, startedAt: Date)
    case queued(runTag: String, startedAt: Date)
    case executing(runTag: String, startedAt: Date)
    case blocked(runTag: String, reason: String)
    case completed(runTag: String)
    case cancelRequested(runTag: String, startedAt: Date)
    case cancelledConfirmed(runTag: String)
    case cancelLocalOnly(runTag: String, reason: String)
}

public enum RunRoute: Equatable { case pending, local, text, web, screen, agent }

public enum UpstreamAvailability: Equatable {
    case notRunning, idle, busy, unknown
    /// Only explicit current idle AND empty queue labels qualify. Never parse
    /// the log/terminal contents or use historical "Done" as current state.
    public static func classify(labels: [String]) -> Self {
        let normalized = Set(labels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let active = normalized.contains { label in
            ["running", "executing", "thinking", "working", "submitting", "canceling", "cancelling"].contains(label) ||
            label.range(of: #"^([1-9][0-9]*) queued(?: tasks?)?$"#, options: .regularExpression) != nil
        }
        if active { return .busy }
        let idle = normalized.contains("idle") || normalized.contains("llm settings idle")
        let empty = normalized.contains("no current or queued task") || normalized.contains("no current or queued") ||
            normalized.contains("0 queued") || normalized.contains("0 queued tasks") || normalized.contains("no queued tasks")
        return idle && empty ? .idle : .unknown
    }
    public var permitsSubmission: Bool { self == .notRunning || self == .idle }
}

/// Minimal status-file schema. Unknown thought/checklist/body keys are not
/// retained or shown. A fresh matching tag is still a reported phase, never
/// an independent tool/action receipt.
public struct BackendPhaseReport: Decodable {
    public enum Phase: String, Decodable { case queued, executing }
    public let runTag: String
    public let ts: Double // milliseconds since epoch
    public let phase: Phase
    public init(runTag: String, ts: Double, phase: Phase) {
        self.runTag = runTag; self.ts = ts; self.phase = phase
    }
}

/// Local lifecycle receipts from the actual RunGate transitions. These are
/// intentionally not tool traces: no prompt, output, target/account, raw error,
/// provider key, run tag, or remote reasoning belongs in the timeline.
public enum RunReceiptKind: String, Equatable {
    case submissionAccepted, routeSelected, dispatchAttempted
    case agentTransportAccepted, backendQueueReported, backendExecutionReported
    case textRouteStarted, providerConsentAccepted, providerAttemptObserved
    case localExecutionStarted, helperExecutionStarted, executionPhaseRecorded
    case terminalRecorded, blockedBeforeDispatch, blockedKnownTerminal, outcomeUncertain
    case stopRequested, cancellationHandling, cancellationConfirmed, cancellationUnconfirmed
    case interlockReleased, localTextWorkerReturned, trackerResetUnknown
    case voiceSteeringUnavailable, textSteeringUnavailable, pauseUnavailable
}

public struct RunReceipt: Identifiable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let kind: RunReceiptKind
    public let route: RunRoute
}

public struct RunTimelineRecord: Identifiable, Equatable {
    public let id: UUID       // session-local selection identity, not upstream run tag
    public let number: UInt64
    public let startedAt: Date
    public fileprivate(set) var route: RunRoute
    public fileprivate(set) var receipts: [RunReceipt]
    public fileprivate(set) var omittedReceipts: Int
}

public struct RunTimelineSnapshot: Equatable {
    public let records: [RunTimelineRecord]
    public let currentID: UUID?
    public let omittedRuns: Int
    public let canRequestStop: Bool
    public let canPrepareNewTask: Bool
}

public enum UnavailableRunControl {
    case voiceSteering, textSteering, pause
}

public final class RunGate {
    public let sharedExecutionGate: SharedExecutionGate
    private var sharedLease: SharedExecutionLease?
    public private(set) var phase: RunPhase = .idle
    public private(set) var route: RunRoute = .pending
    public private(set) var mayHaveDispatched = false
    /// One owned Stop request per run. A failed/uncertain press must not be
    /// replayed by another click; explicit backend-idle evidence reconciles it.
    public private(set) var stopRequestClaimed = false
    /// Set when upstream stop could not be confirmed. New submits stay blocked
    /// until `confirmUpstreamIdle()` or `forceUserAcknowledgedManualCancel()`.
    public private(set) var upstreamUnconfirmed = false

    // One serialized owner (the existing main-thread coordinator). Session
    // metadata only; never written to disk or read from an upstream log.
    private var timelineRecords: [RunTimelineRecord] = []
    private var timelineSequence: UInt64 = 0
    private var omittedTimelineRuns = 0
    private let timelineRunLimit = 24
    private let timelineReceiptLimit = 48

    public init(sharedExecutionGate:SharedExecutionGate = SharedExecutionGate()) {
        self.sharedExecutionGate=sharedExecutionGate
    }

    // Only exact observed terminal or independent route reconciliation
    // releases the run's opaque cross-runtime lease. No status payload shared.
    private func settleSharedLease(uncertain:Bool) {
        guard let lease=sharedLease else{return}
        if uncertain { _=sharedExecutionGate.markUnresolved(lease) }
        else if sharedExecutionGate.finishVerifiedTerminal(lease) {sharedLease=nil}
        else {upstreamUnconfirmed=true}
    }

    @discardableResult
    private func reconcileSharedLease(_ evidence:SharedExecutionReconciliation)->Bool {
        guard let lease=sharedLease else{return false}
        guard sharedExecutionGate.reconcile(lease,evidence:evidence) else{return false}
        sharedLease=nil;return true
    }

    public var currentTimelineID: UUID? {
        activeRunTag == nil ? nil : timelineRecords.last?.id
    }

    /// Same exact eligibility as a user Stop claim; no action is performed.
    public func canStopTimelineRun(_ id: UUID) -> Bool {
        guard currentTimelineID == id, activeRunTag != nil, !stopRequestClaimed else { return false }
        switch phase {
        case .submitting, .queued, .executing: return true
        case .blocked: return upstreamUnconfirmed
        default: return false
        }
    }

    public func timelineSnapshot() -> RunTimelineSnapshot {
        RunTimelineSnapshot(records: timelineRecords, currentID: currentTimelineID,
            omittedRuns: omittedTimelineRuns,
            canRequestStop: currentTimelineID.map(canStopTimelineRun) ?? false,
            canPrepareNewTask: canSubmit())
    }

    /// Called only after an actual accepted state transition or an exact
    /// observed route receipt. A repeated report cannot create fake progress.
    private func receipt(_ kind: RunReceiptKind, now: Date = Date(), once: Bool = false) {
        guard !timelineRecords.isEmpty, activeRunTag != nil else { return }
        let i = timelineRecords.count - 1
        if once && timelineRecords[i].receipts.contains(where: { $0.kind == kind }) { return }
        timelineRecords[i].route = route
        timelineRecords[i].receipts.append(RunReceipt(id: UUID(), timestamp: now, kind: kind, route: route))
        if timelineRecords[i].receipts.count > timelineReceiptLimit {
            let extra = timelineRecords[i].receipts.count - timelineReceiptLimit
            timelineRecords[i].receipts.removeFirst(extra)
            timelineRecords[i].omittedReceipts += extra
        }
    }

    private func beginTimeline(now: Date) {
        timelineSequence &+= 1
        timelineRecords.append(RunTimelineRecord(id: UUID(), number: timelineSequence,
            startedAt: now, route: route, receipts: [], omittedReceipts: 0))
        if timelineRecords.count > timelineRunLimit {
            let extra = timelineRecords.count - timelineRunLimit
            timelineRecords.removeFirst(extra)
            omittedTimelineRuns += extra
        }
        receipt(.submissionAccepted, now: now)
    }

    /// AXConfirm transport acknowledgement, NOT backend execution/completion.
    /// Actual caller records this only on exact scoped AXConfirm success.
    public func noteAgentTransportAccepted(tag: String) {
        guard activeRunTag == tag, route == .agent, isBusy, mayHaveDispatched else { return }
        if case .cancelRequested = phase { return }
        receipt(.agentTransportAccepted, once: true)
    }

    /// Exact outgoing text/recipient review explicitly approved. No statement
    /// about remote receipt until the actual worker reports its attempt.
    public func noteProviderConsentAccepted(tag: String) {
        guard activeRunTag == tag, route == .text, isBusy else { return }
        if case .cancelRequested = phase { return }
        receipt(.providerConsentAccepted, once: true)
    }

    /// Observed when the exact local worker returns. Not the network send time,
    /// not proof that a provider processed a request or charge.
    public func noteProviderAttemptObserved(tag: String) {
        guard activeRunTag == tag, route == .text else { return }
        receipt(.providerAttemptObserved, once: true)
    }

    public func noteUnavailableControl(_ control: UnavailableRunControl, tag: String) {
        guard activeRunTag == tag, isBusy || upstreamUnconfirmed else { return }
        switch control {
        case .voiceSteering: receipt(.voiceSteeringUnavailable, once: true)
        case .textSteering: receipt(.textSteeringUnavailable, once: true)
        case .pause: receipt(.pauseUnavailable, once: true)
        }
    }

    public var activeRunTag: String? {
        switch phase {
        case .submitting(let t, _), .queued(let t, _), .executing(let t, _),
             .blocked(let t, _), .completed(let t), .cancelRequested(let t, _),
             .cancelledConfirmed(let t), .cancelLocalOnly(let t, _):
            return t
        case .idle:
            return nil
        }
    }

    public var isBusy: Bool {
        switch phase {
        case .submitting, .queued, .executing, .cancelRequested:
            return true
        case .idle, .blocked, .completed, .cancelledConfirmed, .cancelLocalOnly:
            return false
        }
    }

    /// True when a new task may start. Local-only stop still blocks.
    public func canSubmit() -> Bool {
        if upstreamUnconfirmed { return false }
        return !isBusy && sharedExecutionGate.snapshot.available
    }

    // Explicit R18 Resume may clear user-pause only after every currently
    // owned Gate lease is drained; a pause is not itself an unresolved task.
    public func canResumeFromUserPause()->Bool {
        !isBusy && !upstreamUnconfirmed && sharedExecutionGate.snapshot.drained
    }

    @discardableResult
    public func beginSubmitting(runTag: String, now: Date = Date()) -> Bool {
        guard canSubmit(), let lease=sharedExecutionGate.acquire(.bubbleTask) else { return false }
        sharedLease=lease
        route = .pending
        mayHaveDispatched = false
        stopRequestClaimed = false
        phase = .submitting(runTag: runTag, startedAt: now)
        beginTimeline(now: now)
        return true
    }

    public func selectRoute(_ route: RunRoute, tag: String) {
        guard activeRunTag == tag, case .submitting = phase else { return }
        if self.route != route {
            self.route = route
            receipt(.routeSelected)
        }
    }

    /// Must be called before the first potentially side-effecting dispatch.
    public func recordDispatchAttempt(tag: String) {
        guard activeRunTag == tag, isBusy else { return }
        if !mayHaveDispatched {
            guard let lease=sharedLease,sharedExecutionGate.markAttempt(lease) else{return}
            mayHaveDispatched = true
            receipt(.dispatchAttempted)
        }
    }

    /// Only authoritative positive idle observation—not absent PID, history,
    /// or a guessed completion—can release a potentially dispatched Agent run.
    public func recoverAgentIdle(_ availability: UpstreamAvailability) {
        guard route == .agent, upstreamUnconfirmed, availability == .idle, !isBusy else { return }
        confirmUpstreamIdle()
    }

    /// Only a current owned Agent! run after the actual dispatch-attempt
    /// boundary may consume an exact-tag phase report. No stale/future
    /// report, pre-delivery queue, regression, or post-stop signal.
    @discardableResult
    public func observeBackendPhase(_ report: BackendPhaseReport, now: Date = Date()) -> Bool {
        guard route == .agent, mayHaveDispatched, activeRunTag == report.runTag,
              report.ts.isFinite, report.ts > 0 else { return false }
        let started: Date
        switch phase {
        case .submitting(_, let at), .queued(_, let at), .executing(_, let at): started = at
        default: return false
        }
        let seenAt = Date(timeIntervalSince1970: report.ts / 1000)
        let age = now.timeIntervalSince(seenAt)
        guard seenAt >= started, age >= 0, age <= 30 else { return false }
        switch report.phase {
        case .queued:
            if case .executing = phase { return false }
            markQueued(runTag: report.runTag)
        case .executing:
            markExecuting(runTag: report.runTag)
        }
        return true
    }

    public func markQueued(runTag: String) {
        guard activeRunTag == runTag else { return }
        if case .submitting(let t, let at) = phase, t == runTag {
            phase = .queued(runTag: t, startedAt: at)
            receipt(.backendQueueReported)
        }
    }

    public func markExecuting(runTag: String) {
        guard activeRunTag == runTag else { return }
        if case .submitting(let t, let at) = phase, t == runTag {
            phase = .executing(runTag: t, startedAt: at)
            recordExecutionPhase()
        } else if case .queued(let t, let at) = phase, t == runTag {
            phase = .executing(runTag: t, startedAt: at)
            recordExecutionPhase()
        }
    }

    private func recordExecutionPhase() {
        switch route {
        case .agent: receipt(.backendExecutionReported)
        case .text: receipt(.textRouteStarted)
        case .local: receipt(.localExecutionStarted)
        case .web, .screen: receipt(.helperExecutionStarted)
        case .pending: receipt(.executionPhaseRecorded)
        }
    }

    public func markBlocked(runTag: String, reason: String, uncertain: Bool = false) {
        guard activeRunTag == runTag, isBusy else { return }
        // Display/sleep/reconfiguration must not release an active stop or
        // change its run-correlated worker-drain phase to .blocked.
        if case .cancelRequested = phase { return }
        phase = .blocked(runTag: runTag, reason: reason)
        upstreamUnconfirmed = uncertain
        let attemptObserved = mayHaveDispatched ||
            (timelineRecords.last?.receipts.contains(where: { $0.kind == .providerAttemptObserved }) == true)
        receipt(uncertain ? .outcomeUncertain : (attemptObserved ? .blockedKnownTerminal : .blockedBeforeDispatch))
        settleSharedLease(uncertain:uncertain)
    }

    public func markCompleted(runTag: String) {
        guard activeRunTag == runTag, isBusy else { return }
        if case .cancelRequested = phase { return }
        phase = .completed(runTag: runTag)
        upstreamUnconfirmed = false
        receipt(.terminalRecorded)
        settleSharedLease(uncertain:false)
    }

    /// Atomically claim a user-initiated Stop in the main-thread coordinator.
    /// Allow one initial Stop for an uncertain blocked run. CancelLocalOnly
    /// already means the one attempt failed/was uncertain; no repeat press.
    @discardableResult
    public func claimStopRequest(tag: String, now: Date = Date()) -> Bool {
        guard activeRunTag == tag, !stopRequestClaimed else { return false }
        switch phase {
        case .submitting(_, let at), .queued(_, let at), .executing(_, let at):
            phase = .cancelRequested(runTag: tag, startedAt: at)
        case .blocked:
            guard upstreamUnconfirmed else { return false }
            phase = .cancelRequested(runTag: tag, startedAt: now)
        default:
            return false
        }
        stopRequestClaimed = true
        receipt(.stopRequested, now: now)
        return true
    }

    public func markCancelRequested() {
        guard let t = activeRunTag, isBusy else { return }
        if case .submitting(_, let at) = phase {
            phase = .cancelRequested(runTag: t, startedAt: at)
        } else if case .queued(_, let at) = phase {
            phase = .cancelRequested(runTag: t, startedAt: at)
        } else if case .executing(_, let at) = phase {
            phase = .cancelRequested(runTag: t, startedAt: at)
        }
    }

    public func markCancelledConfirmed(runTag: String) {
        guard activeRunTag == runTag else { return }
        switch phase {
        case .cancelRequested, .cancelLocalOnly: break
        case .blocked: guard upstreamUnconfirmed else { return }
        default: return
        }
        let wasUnknown=upstreamUnconfirmed
        if wasUnknown {
            guard reconcileSharedLease(.verifiedOwnedTerminal) else{return}
        } else {
            settleSharedLease(uncertain:false)
            guard sharedLease==nil else{return}
        }
        phase = .cancelledConfirmed(runTag: runTag)
        upstreamUnconfirmed = false
        receipt(.cancellationConfirmed)
    }

    /// Fail closed: we stopped the UI but could not confirm Agent! is idle.
    public func markCancelLocalOnly(runTag: String, reason: String) {
        guard activeRunTag == runTag else { return }
        switch phase {
        case .cancelRequested: break
        case .blocked: guard upstreamUnconfirmed else { return }
        default: return
        }
        phase = .cancelLocalOnly(runTag: runTag, reason: reason)
        upstreamUnconfirmed = true
        receipt(.cancellationUnconfirmed)
        settleSharedLease(uncertain:true)
    }

    /// A later observation that Agent! is actually idle (user confirmed, or a
    /// fresh read). Clears the local-only block.
    public func confirmUpstreamIdle() {
        if upstreamUnconfirmed,activeRunTag != nil,!isBusy,
           reconcileSharedLease(.verifiedOwnedIdle) {
            receipt(.interlockReleased)
            upstreamUnconfirmed = false
        }
        // Idle only proves the backend is no longer busy; it does not prove
        // whether the earlier operation completed, failed or was cancelled.
        // Keep the prior outcome and clear the submission interlock only.

    }

    /// Only after the exact text worker has returned: no more local requests
    /// can start. Preserve the uncertain prior outcome (provider may process or
    /// charge a request) without falsely holding an Agent! pending-run interlock.
    /// A subsequent user explicitly authorizes a new text request; no replay.
    public func resolveTextWorkerExit(tag: String) {
        guard route == .text, activeRunTag == tag, upstreamUnconfirmed else { return }
        switch phase {
        case .blocked, .cancelLocalOnly:
            guard reconcileSharedLease(.verifiedLocalTextWorkerExit) else{return}
            upstreamUnconfirmed = false
            receipt(.localTextWorkerReturned)
        default: break
        }
    }

    /// Unlock only after the exact local launch's actual callback drained,
    /// independently reobserved app/process state and explicit user review.
    /// The caller supplies this proof via LocalOpenFlow.consumeReconciliation;
    /// an idle Agent! status or user assertion alone never clears this route.
    @discardableResult
    public func resolveLocalLaunchAfterReview(tag: String, verifiedDrained: Bool,
                                               userReviewed: Bool) -> Bool {
        guard route == .local, activeRunTag == tag, upstreamUnconfirmed,
              verifiedDrained, userReviewed else { return false }
        switch phase {
        case .blocked, .cancelLocalOnly:
            guard reconcileSharedLease(.verifiedOwnedTerminal) else{return false}
            upstreamUnconfirmed = false
            receipt(.interlockReleased)
            // Preserve uncertain outcome. Do not invent cancellation success.
            return true
        default:
            return false
        }
    }

    public func reset() {
        let hadUnresolved=sharedLease != nil
        if isBusy || upstreamUnconfirmed {
            receipt(.trackerResetUnknown)
            // Tracker reset is not a terminal acknowledgement. Never release
            // this exact lease or another executor's lease by clearing UI state.
            settleSharedLease(uncertain:true)
        }
        phase = .idle
        route = .pending
        mayHaveDispatched = false
        stopRequestClaimed = false
        upstreamUnconfirmed = hadUnresolved
    }
}
