import AppKit
import Foundation

@MainActor private final class TakeoverFakeWorkspace: NativeWorkspaceProbing {
    var diskID: String? = "org.fixture.ReviewedApp"
    var apps: [NativeProcessIdentity]? = []
    var front: pid_t? = 142
    var launches = 0
    var callback: (@MainActor (NativeProcessIdentity?) -> Void)?
    func bundleID(at path: String) -> String? { diskID }
    func running(expectedID: String) -> [NativeProcessIdentity]? { apps }
    func foregroundPID() -> pid_t? { front }
    func openBackground(path: String, completion: @escaping @MainActor (NativeProcessIdentity?) -> Void) {
        launches += 1; callback = completion
    }
}

@main @MainActor struct ExplicitTakeoverTests {
    static func main() {
        var passes = 0, failures: [String] = []
        func check(_ label: String, _ condition: Bool) {
            if condition { passes += 1; print("PASS \(label)") }
            else { failures.append(label); print("FAIL \(label)") }
        }

        // Actual Bubble policy, no human-input provenance fabrication.
        let g = RunGate(); var policy = ExplicitTakeoverInterlock()
        check("initial-ready", !policy.pausedByUser && g.canSubmit())
        check("takeover-idle-pauses-only", policy.takeOver(gate:g) == .pauseOnly && policy.pausedByUser)
        check("repeat-takeover-no-change", policy.takeOver(gate:g) == .noChange)
        check("resume-needs-explicit-choice", !policy.resumeForNewRequest(userConfirmed:false,gate:g))
        check("explicit-fresh-request-resume", policy.resumeForNewRequest(userConfirmed:true,gate:g) && !policy.pausedByUser)
        _ = g.beginSubmitting(runTag:"A")
        g.selectRoute(.agent,tag:"A")
        g.recordDispatchAttempt(tag:"A")
        check("takeover-exact-owned-run", policy.takeOver(gate:g) == .cancelOwned(runTag:"A"))
        check("owned-stop-claimed-single-flight", g.stopRequestClaimed && g.isBusy && !g.canSubmit())
        check("resume-while-draining-refused", !policy.resumeForNewRequest(userConfirmed:true, gate:g))
        g.markCancelLocalOnly(runTag:"A",reason:"Agent! unknown")
        check("unknown-agent-no-user-only-clear", !policy.resumeForNewRequest(userConfirmed:true,gate:g) && policy.pausedByUser)
        check("native-launch-review-cannot-clear-agent", !g.resolveLocalLaunchAfterReview(tag:"A",verifiedDrained:true,userReviewed:true))
        check("unknown-agent-stays-blocked", !g.canSubmit())
        let existing = RunGate(); var p2 = ExplicitTakeoverInterlock()
        _ = existing.beginSubmitting(runTag:"B"); existing.selectRoute(.text, tag:"B")
        existing.markCancelRequested()
        check("already-stopping-no-second-cancel", p2.takeOver(gate:existing) == .waitingForOwnedDrain)
        check("resume-only-after-exact-worker-return", !p2.resumeForNewRequest(userConfirmed:true, gate:existing))
        existing.markCancelledConfirmed(runTag:"B")
        check("resume-after-confirmed-worker-with-consent", p2.resumeForNewRequest(userConfirmed:true,gate:existing))
        check("no-blind-replay-old-run", existing.activeRunTag == "B" && existing.canSubmit())
        check("new-request-is-new-tag", existing.beginSubmitting(runTag:"C"))
        check("local-reconcile-not-for-busy", !existing.resolveLocalLaunchAfterReview(tag:"C",verifiedDrained:true,userReviewed:true))
        let already = RunGate(); var p3 = ExplicitTakeoverInterlock()
        _ = already.beginSubmitting(runTag:"D"); already.selectRoute(.agent, tag:"D")
        _ = already.claimStopRequest(tag:"D")
        already.markCancelLocalOnly(runTag:"D",reason:"unknown")
        check("uncertain-existing-stop-never-replayed", p3.takeOver(gate:already) == .blockedUncertain)

        // Actual LocalOpenFlow + NativeLaunchExecutor mocked OS callback;
        // the actual timeout presentation does not create a drain receipt.
        let ws = TakeoverFakeWorkspace()
        let app = LocalOpenCandidate(name:"ReviewedApp",path:"/Applications/ReviewedApp.app",
                                     bundleID:ws.diskID,artifactStamp:"fixture-exact")
        let pid = NativeProcessIdentity(bundleID:app.bundleID!,path:app.path,pid:901,
                                        launchDate:Date(timeIntervalSince1970:20))
        var timeout: (@MainActor ()->Void)?
        let executor = NativeLaunchExecutor(probe:ws,held:{false},scheduleTimeout:{timeout=$0})
        let flow = LocalOpenFlow(catalog:{_ in [app]}, executor:executor, held:{false})
        let gate = RunGate()
        _ = gate.beginSubmitting(runTag:"local-1")
        var results:[LocalOpenOutcome] = []
        _ = flow.submit(intent:.literal("ReviewedApp"),gate:gate,tag:"local-1",
                         stillCurrent:{true},review:{_ in true},completion:{outcome in
            results.append(outcome)
            if outcome.successful { gate.markCompleted(runTag:"local-1") }
            else { gate.markBlocked(runTag:"local-1",reason:outcome.label,uncertain:outcome.uncertain) }
        })
        check("exact-local-worker-inflight", ws.launches == 1 && gate.isBusy)
        check("no-reconcile-before-callback", flow.reconciliation(tag:"local-1") == nil)
        timeout?()
        check("timeout-unconfirmed-not-a-drain", results == [.refused(.uncertainEffect)] && !gate.canSubmit() &&
              flow.reconciliation(tag:"local-1") == nil)
        ws.apps = [pid]; ws.callback?(pid)
        check("late-callback-no-second-terminal", results.count == 1 && !gate.canSubmit())
        guard let observed = flow.reconciliation(tag:"local-1") else {
            check("exact-callback-fresh-process-proof",false); print("PASS=\(passes) FAIL=\(failures.count)"); exit(1)
        }
        check("exact-callback-fresh-process-proof", observed.running == pid)
        check("wrong-run-proof-refused", flow.reconciliation(tag:"another") == nil)
        check("review-declined-does-not-clear", !flow.consumeReconciliation(tag:"local-1", reviewed:observed, userConfirmed:false) &&
              !gate.canSubmit())
        let replaced = NativeProcessIdentity(bundleID:pid.bundleID,path:pid.path,pid:pid.pid,
                                              launchDate:pid.launchDate.addingTimeInterval(2))
        ws.apps = [replaced]
        check("process-reincarnation-blocks-review", flow.reconciliation(tag:"local-1") == nil)
        check("stale-review-cannot-clear", !flow.consumeReconciliation(tag:"local-1",reviewed:observed,userConfirmed:true))
        ws.apps = [pid]
        check("wrong-gate-tag-no-clear", !gate.resolveLocalLaunchAfterReview(tag:"not-local-1",verifiedDrained:true,userReviewed:true))
        check("no-proof-no-clear", !gate.resolveLocalLaunchAfterReview(tag:"local-1",verifiedDrained:false,userReviewed:true))
        check("no-user-review-no-clear", !gate.resolveLocalLaunchAfterReview(tag:"local-1",verifiedDrained:true,userReviewed:false))
        let verified = flow.consumeReconciliation(tag:"local-1",reviewed:observed,userConfirmed:true)
        check("actual-proof-consumed-once", verified && flow.reconciliation(tag:"local-1") == nil)
        ws.callback?(pid)
        check("duplicate-os-callback-cannot-resurrect-receipt", flow.reconciliation(tag:"local-1") == nil && results.count == 1)

        check("exact-reviewed-drain-permits-new-run", gate.resolveLocalLaunchAfterReview(tag:"local-1",verifiedDrained:verified,userReviewed:true) && gate.canSubmit())
        if case .blocked(let tag, _) = gate.phase {
            check("prior-outcome-still-uncertain-not-cancelled",tag == "local-1")
        } else { check("prior-outcome-still-uncertain-not-cancelled",false) }
        check("review-release-receipt-exact-once", gate.timelineSnapshot().records.last?.receipts.filter { $0.kind == .interlockReleased }.count == 1)
        check("never-replayed-open", ws.launches == 1)

        // User takeover during a launch leaves outcome uncertain, even if the
        // exact OS callback later returns successfully after user took over.
        let ws2 = TakeoverFakeWorkspace()
        let flow2 = LocalOpenFlow(catalog:{_ in [app]},
                                  executor:NativeLaunchExecutor(probe:ws2,held:{false},scheduleTimeout:{_ in}),
                                  held:{false})
        let gate2 = RunGate(); var p4 = ExplicitTakeoverInterlock()
        _ = gate2.beginSubmitting(runTag:"local-take")
        var late:[LocalOpenOutcome] = []
        _ = flow2.submit(intent:.literal("ReviewedApp"),gate:gate2,tag:"local-take",
                          stillCurrent:{true},review:{_ in true},completion:{late.append($0)})
        check("takeover-active-native-open",p4.takeOver(gate:gate2) == .cancelOwned(runTag:"local-take"))
        gate2.markCancelLocalOnly(runTag:"local-take",reason:"cannot undo open")
        ws2.apps = [pid]; ws2.callback?(pid)
        check("callback-after-takeover-still-uncertain",late == [.launched] && !gate2.canSubmit())
        check("no-user-resume-without-review",!p4.resumeForNewRequest(userConfirmed:true,gate:gate2))
        if let reviewed = flow2.reconciliation(tag:"local-take") {
            let accepted = flow2.consumeReconciliation(tag:"local-take",reviewed:reviewed,userConfirmed:true)
            check("owned-callback-review-after-takeover",gate2.resolveLocalLaunchAfterReview(tag:"local-take",verifiedDrained:accepted,userReviewed:true))
            check("user-explicit-new-request-after-takeover",p4.resumeForNewRequest(userConfirmed:true,gate:gate2))
        } else { check("owned-callback-review-after-takeover",false) }

        // Nil OS callback plus positive no-app observation permits review of
        // absence only (not success or cancelled).
        let ws3 = TakeoverFakeWorkspace()
        let noApp = LocalOpenFlow(catalog:{_ in [app]},
                                  executor:NativeLaunchExecutor(probe:ws3,held:{false},scheduleTimeout:{_ in}),
                                  held:{false})
        let g3 = RunGate(); _ = g3.beginSubmitting(runTag:"absent")
        _ = noApp.submit(intent:.literal("ReviewedApp"),gate:g3,tag:"absent",
                          stillCurrent:{true},review:{_ in true},completion:{outcome in g3.markBlocked(runTag:"absent",reason:outcome.label,uncertain:outcome.uncertain)})
        ws3.callback?(nil)
        check("nil-callback-positive-no-app-review", noApp.reconciliation(tag:"absent")?.running == nil && noApp.reconciliation(tag:"absent") != nil && !g3.canSubmit())

        print("PASS=\(passes) FAIL=\(failures.count) \(failures)")
        exit(failures.isEmpty ? 0 : 1)
    }
}
