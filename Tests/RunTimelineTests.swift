import Foundation
import AppKit
import SwiftUI

/// Actual RunGate implementation + view projection. Synthetic fixtures only;
/// no UI window, global input, provider, history file, credentials or AX.
@main
enum RunTimelineTests {
    @MainActor static func main() {
        var passed = 0
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool) {
            if ok { passed += 1; print("PASS \(name)") }
            else { failures.append(name); print("FAIL \(name)") }
        }
        func kinds(_ gate: RunGate) -> [RunReceiptKind] {
            gate.timelineSnapshot().records.last?.receipts.map(\.kind) ?? []
        }
        func count(_ gate: RunGate, _ kind: RunReceiptKind) -> Int {
            kinds(gate).filter { $0 == kind }.count
        }

        let g = RunGate()
        let empty = g.timelineSnapshot()
        check("empty-session-no-fake-receipts", empty.records.isEmpty && empty.currentID == nil)
        check("idle-can-prepare-new-no-stop", empty.canPrepareNewTask && !empty.canRequestStop)
        let at = Date(timeIntervalSince1970: 1000)
        let firstTag = "[[RUN:SECRET-INTERNAL-TAG]]"
        check("begin-accepted", g.beginSubmitting(runTag: firstTag, now: at))
        let firstID = g.currentTimelineID!
        check("begin-only-admission-receipt", kinds(g) == [.submissionAccepted])
        check("begin-record-real-timestamp", g.timelineSnapshot().records[0].startedAt == at
              && g.timelineSnapshot().records[0].receipts[0].timestamp == at)
        check("begin-stop-eligible-new-disabled", g.canStopTimelineRun(firstID)
              && !g.timelineSnapshot().canPrepareNewTask)
        check("duplicate-submission-no-ghost-run", !g.beginSubmitting(runTag: "duplicate")
              && g.timelineSnapshot().records.count == 1)
        g.selectRoute(.agent, tag: "wrong")
        check("wrong-tag-route-ignored", kinds(g) == [.submissionAccepted])
        g.selectRoute(.agent, tag: firstTag)
        g.selectRoute(.agent, tag: firstTag)
        check("route-selected-once", count(g, .routeSelected) == 1)
        g.noteAgentTransportAccepted(tag: firstTag)
        check("no-accept-before-attempt", count(g, .agentTransportAccepted) == 0)

        func report(_ phase: BackendPhaseReport.Phase, tag: String = firstTag,
                    offset: Double = 1) -> BackendPhaseReport {
            BackendPhaseReport(runTag: tag, ts: (at.timeIntervalSince1970 + offset) * 1000, phase: phase)
        }
        check("status-before-dispatch-refused", !g.observeBackendPhase(report(.queued), now: at.addingTimeInterval(2)))
        g.recordDispatchAttempt(tag: firstTag)
        g.recordDispatchAttempt(tag: firstTag)
        check("attempt-once-not-accept", count(g, .dispatchAttempted) == 1 && count(g, .agentTransportAccepted) == 0)
        g.noteAgentTransportAccepted(tag: "foreign")
        check("wrong-tag-accept-ignored", count(g, .agentTransportAccepted) == 0)
        g.noteAgentTransportAccepted(tag: firstTag)
        g.noteAgentTransportAccepted(tag: firstTag)
        check("accept-one-not-completion", count(g, .agentTransportAccepted) == 1 && g.isBusy
              && count(g, .terminalRecorded) == 0 && count(g, .backendExecutionReported) == 0)
        check("foreign-status-refused", !g.observeBackendPhase(report(.queued, tag: "other"), now: at.addingTimeInterval(3)))
        check("past-start-status-refused", !g.observeBackendPhase(report(.queued, offset: -1), now: at.addingTimeInterval(3)))
        check("future-status-refused", !g.observeBackendPhase(report(.queued, offset: 5), now: at.addingTimeInterval(3)))
        check("stale-status-refused", !g.observeBackendPhase(report(.queued), now: at.addingTimeInterval(32)))
        check("nan-status-refused", !g.observeBackendPhase(BackendPhaseReport(runTag: firstTag, ts: .nan, phase: .queued), now: at.addingTimeInterval(3)))
        check("queued-report-accepted", g.observeBackendPhase(report(.queued), now: at.addingTimeInterval(3)))
        check("duplicate-report-no-extra-receipt", g.observeBackendPhase(report(.queued), now: at.addingTimeInterval(4))
              && count(g, .backendQueueReported) == 1)
        check("executing-reported-accepted", g.observeBackendPhase(report(.executing, offset: 2), now: at.addingTimeInterval(3)))
        check("executing-report-not-verified-action", count(g, .backendExecutionReported) == 1
              && RunReceiptText.detail(g.timelineSnapshot().records[0].receipts.last!).contains("Not independent proof"))
        check("queue-regression-refused", !g.observeBackendPhase(report(.queued, offset: 3), now: at.addingTimeInterval(4)))
        let rawStatus = Data("""
          {"runTag":"\(firstTag)","ts":1003000,"phase":"executing","thought":"PRIVATE-THOUGHT","todos":[{"text":"PRIVATE-PROMPT"}]}
          """.utf8)
        let decoded = try! JSONDecoder().decode(BackendPhaseReport.self, from: rawStatus)
        check("typed-status-no-private-data", !String(describing: decoded).contains("PRIVATE")
              && decoded.phase == .executing)
        check("typed-status-unknown-phase-fails", (try? JSONDecoder().decode(BackendPhaseReport.self,
            from: Data("{\"runTag\":\"x\",\"ts\":1000,\"phase\":\"invented\"}".utf8))) == nil)
        g.noteUnavailableControl(.voiceSteering, tag: firstTag)
        g.noteUnavailableControl(.voiceSteering, tag: firstTag)
        g.noteUnavailableControl(.textSteering, tag: firstTag)
        g.noteUnavailableControl(.pause, tag: "foreign")
        check("unavailable-control-fixed-no-action", count(g, .voiceSteeringUnavailable) == 1
              && count(g, .textSteeringUnavailable) == 1 && count(g, .pauseUnavailable) == 0 && g.isBusy)
        check("stop-claim-one", g.claimStopRequest(tag: firstTag) && !g.claimStopRequest(tag: firstTag)
              && count(g, .stopRequested) == 1)
        check("stop-disables-second-press", !g.canStopTimelineRun(firstID))
        check("status-after-stop-refused", !g.observeBackendPhase(report(.executing, offset: 4), now: at.addingTimeInterval(5)))
        g.markCompleted(runTag: firstTag)
        check("late-completion-no-success-after-stop", count(g, .terminalRecorded) == 0 && g.isBusy)
        g.markCancelLocalOnly(runTag: firstTag, reason: "PRIVATE-ERROR")
        check("uncertain-stop-receipt-and-interlock", kinds(g).last == .cancellationUnconfirmed
              && !g.timelineSnapshot().canPrepareNewTask)
        g.recoverAgentIdle(.notRunning)
        g.recoverAgentIdle(.unknown)
        check("no-idle-reconciliation-without-proof", count(g, .interlockReleased) == 0)
        g.recoverAgentIdle(.idle)
        check("idle-reconciles-not-cancellation", kinds(g).last == .interlockReleased
              && count(g, .cancellationConfirmed) == 0 && g.timelineSnapshot().canPrepareNewTask)
        let snapshotDescription = String(reflecting: g.timelineSnapshot())
        check("snapshot-no-tag-reason-or-prompt", !snapshotDescription.contains("SECRET")
              && !snapshotDescription.contains("PRIVATE"))

        check("second-task-distinct-selection", g.beginSubmitting(runTag: "second"))
        let secondID = g.currentTimelineID!
        check("previous-task-stop-not-authorized", firstID != secondID && !g.canStopTimelineRun(firstID)
              && g.canStopTimelineRun(secondID))
        g.selectRoute(.local, tag: "second")
        g.markBlocked(runTag: "second", reason: "PRIVATE-no dispatch")
        check("known-blocked-before-dispatch", kinds(g).last == .blockedBeforeDispatch)
        g.markCancelledConfirmed(runTag: "second")
        check("late-cancel-cannot-change-blocked-success", kinds(g).last == .blockedBeforeDispatch)
        check("new-after-known-block", g.beginSubmitting(runTag: "third"))
        g.selectRoute(.local, tag: "third")
        g.recordDispatchAttempt(tag: "third")
        g.markExecuting(runTag: "third")
        g.markCompleted(runTag: "third")
        check("local-completion-receipt", kinds(g).last == .terminalRecorded && g.canSubmit())
        g.markCancelLocalOnly(runTag: "third", reason: "late")
        check("late-stop-cannot-change-completed", kinds(g).last == .terminalRecorded && g.canSubmit())

        let text = RunGate()
        text.beginSubmitting(runTag: "txt")
        text.selectRoute(.text, tag: "txt")
        text.markExecuting(runTag: "txt")
        check("text-route-no-implicit-transmission", kinds(text).last == .textRouteStarted
              && count(text, .providerConsentAccepted) == 0 && count(text, .dispatchAttempted) == 0)
        text.noteAgentTransportAccepted(tag: "txt")
        check("agent-receipt-not-text", count(text, .agentTransportAccepted) == 0)
        text.noteProviderConsentAccepted(tag: "wrong")
        check("foreign-provider-consent-ignored", count(text, .providerConsentAccepted) == 0)
        text.noteProviderConsentAccepted(tag: "txt")
        text.noteProviderConsentAccepted(tag: "txt")
        check("provider-consent-not-attempt", count(text, .providerConsentAccepted) == 1
              && count(text, .providerAttemptObserved) == 0)
        text.noteProviderAttemptObserved(tag: "txt")
        text.noteProviderAttemptObserved(tag: "txt")
        check("worker-attempt-observed-once", count(text, .providerAttemptObserved) == 1
              && RunReceiptText.detail(text.timelineSnapshot().records[0].receipts.last!).contains("observation time"))
        text.markBlocked(runTag: "txt", reason: "known provider rejection")
        check("provider-attempt-block-not-before-dispatch", kinds(text).last == .blockedKnownTerminal)
        text.beginSubmitting(runTag: "txt2")
        text.selectRoute(.text, tag: "txt2")
        text.markExecuting(runTag: "txt2")
        text.markBlocked(runTag: "txt2", reason: "consent absent")
        check("text-no-consent-block-before-attempt", kinds(text).last == .blockedBeforeDispatch)
        text.beginSubmitting(runTag: "txt3")
        text.selectRoute(.text, tag: "txt3")
        text.markExecuting(runTag: "txt3")
        text.claimStopRequest(tag: "txt3")
        text.noteProviderAttemptObserved(tag: "txt3")
        text.markCancelLocalOnly(runTag: "txt3", reason: "remote uncertain")
        text.resolveTextWorkerExit(tag: "txt3")
        check("text-worker-exit-not-remote-cancellation", kinds(text).last == .localTextWorkerReturned
              && count(text, .cancellationConfirmed) == 0 && text.canSubmit())
        text.beginSubmitting(runTag: "txt4")
        text.selectRoute(.text, tag: "txt4")
        text.markExecuting(runTag: "txt4")
        text.markCancelRequested()
        text.markCancelledConfirmed(runTag: "txt4")
        check("confirmed-exact-cancellation-receipt", kinds(text).last == .cancellationConfirmed && text.canSubmit())

        // Bounded session, no replay/export side effect and no stale controls.
        let limit = RunGate()
        for n in 1...30 {
            limit.beginSubmitting(runTag: "R\(n)")
            limit.markBlocked(runTag: "R\(n)", reason: "known")
        }
        check("bounded-session-24-runs", limit.timelineSnapshot().records.count == 24
              && limit.timelineSnapshot().omittedRuns == 6
              && limit.timelineSnapshot().records.first?.number == 7)
        limit.beginSubmitting(runTag: "many")
        for n in 1...80 { limit.selectRoute(n % 2 == 0 ? .local : .agent, tag: "many") }
        let many = limit.timelineSnapshot().records.last!
        check("bounded-receipts", many.receipts.count == 48 && many.omittedReceipts > 0)
        check("compact-receipts-only-exact-current", RunReceiptText.compactReceipts(limit.timelineSnapshot(), exactCurrent: true).count == 4
              && RunReceiptText.compactReceipts(limit.timelineSnapshot(), exactCurrent: false).isEmpty)
        limit.reset()
        check("reset-does-not-invent-result", kinds(limit).last == .trackerResetUnknown
              && limit.timelineSnapshot().currentID == nil && !limit.timelineSnapshot().canRequestStop)
        check("steering-disclosed", RunReceiptText.steeringNotice.contains("unavailable") && RunReceiptText.steeringNotice.contains("Nothing is queued"))

        // Compile and instantiate the actual SwiftUI view offscreen. No
        // NSWindow/controller launch/orderFront, no action invocation.
        _ = NSApplication.shared
        let model = RunTimelineViewModel(snapshot: empty)
        model.update(g.timelineSnapshot())
        check("view-model-projects-current-snapshot", model.snapshot == g.timelineSnapshot())
        var stops = 0, starts = 0
        let hosted = NSHostingView(rootView: RunReceiptTimelineView(model: model,
            requestStop: { _ in stops += 1 }, prepareNewInput: { starts += 1 }))
        hosted.frame = NSRect(x: 0, y: 0, width: 570, height: 510)
        hosted.layoutSubtreeIfNeeded()
        check("actual-timeline-view-offscreen-layout", hosted.bounds.width == 570 && hosted.bounds.height == 510
              && hosted.window == nil && stops == 0 && starts == 0)

        print("PASS=\(passed) FAIL=\(failures.count)")
        if !failures.isEmpty { print("FAILURES \(failures)") }
        exit(failures.isEmpty ? 0 : 1)
    }
}
