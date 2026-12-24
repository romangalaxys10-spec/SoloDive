import Foundation
@main
enum RG {
    static func main() {
        var p = 0
        var f: [String] = []
        func c(_ n: String, _ ok: Bool) {
            if ok { p += 1; print("PASS \(n)") } else { f.append(n); print("FAIL \(n)") }
        }
        let g = RunGate()
        c("init-idle", g.phase == .idle && g.canSubmit())
        g.beginSubmitting(runTag: "T1")
        c("busy-after-begin", g.isBusy && !g.canSubmit())
        g.markExecuting(runTag: "T1")
        c("executing", g.isBusy)
        g.markCompleted(runTag: "T1")
        c("completed-not-busy", !g.isBusy && g.canSubmit())
        g.beginSubmitting(runTag: "T2")
        g.markCancelRequested()
        c("cancel-requested-busy", g.isBusy)
        g.markCancelledConfirmed(runTag: "T2")
        c("confirmed-not-busy", !g.isBusy && !g.upstreamUnconfirmed)
        g.beginSubmitting(runTag: "T3")
        g.markCancelRequested()
        g.markCancelLocalOnly(runTag: "T3", reason: "no unique cancel")
        c("local-only-blocks", !g.canSubmit() && g.upstreamUnconfirmed)
        g.confirmUpstreamIdle()
        c("idle-unblocks", g.canSubmit() && !g.upstreamUnconfirmed)
        // wrong tag ignored
        g.beginSubmitting(runTag: "T4")
        g.markCompleted(runTag: "WRONG")
        c("wrong-tag-not-complete", g.isBusy)
        c("duplicate begin refused", !g.beginSubmitting(runTag:"T5") && g.activeRunTag == "T4")
        g.markBlocked(runTag:"T4",reason:"no-window")
        c("pre-dispatch known fail permits next",g.canSubmit())
        g.beginSubmitting(runTag:"T5")
        g.selectRoute(.agent, tag:"T5")
        g.recordDispatchAttempt(tag:"T5")
        g.markBlocked(runTag:"T5",reason:"uncertain AXConfirm",uncertain:true)
        c("uncertain blocks",!g.canSubmit())
        g.markCompleted(runTag:"T5")
        c("late callback cannot release blocked run",!g.canSubmit())
        for state in [UpstreamAvailability.busy, .unknown, .notRunning] { g.recoverAgentIdle(state) }
        c("unknown busy absent cannot unlock", !g.canSubmit())
        g.recoverAgentIdle(.idle)
        c("positive idle releases",g.canSubmit())
        c("idle does not invent canceled outcome",g.phase == .blocked(runTag:"T5",reason:"uncertain AXConfirm"))
        for route in [RunRoute.local,.text,.web,.screen] {
            c("route begins \(route)",g.beginSubmitting(runTag:"\(route)"))
            g.selectRoute(route,tag:"\(route)")
            g.markExecuting(runTag:"\(route)")
            g.markCompleted(runTag:"\(route)")
            c("terminal releases \(route)",g.canSubmit())
        }
        c("idle plus empty",UpstreamAvailability.classify(labels:["Idle","0 queued"]) == .idle)
        c("historical done unknown",UpstreamAvailability.classify(labels:["Done","0 queued"]) == .unknown)
        c("idle alone unknown",UpstreamAvailability.classify(labels:["Idle"]) == .unknown)
        c("idle + nonempty busy",UpstreamAvailability.classify(labels:["Idle","0 queued","2 queued"]) == .busy)
        c("running trumps idle",UpstreamAvailability.classify(labels:["Idle","0 queued","Executing"]) == .busy)
        c("no untrusted phrase matching",UpstreamAvailability.classify(labels:["A log mentioning Idle and no queued tasks"]) == .unknown)
        // User-initiated Stop is a single claim, even if the backend outcome
        // is uncertain and a late callback or display change arrives.
        let stop = RunGate()
        c("stop not claimable idle", !stop.claimStopRequest(tag: "S"))
        c("owned stop begin", stop.beginSubmitting(runTag: "S"))
        stop.selectRoute(.agent, tag: "S")
        stop.recordDispatchAttempt(tag: "S")
        c("wrong tag stop rejected", !stop.claimStopRequest(tag: "foreign"))
        c("first owned stop claimed", stop.claimStopRequest(tag: "S"))
        c("second stop rejected while draining", !stop.claimStopRequest(tag: "S"))
        c("stop phase busy", stop.isBusy && stop.stopRequestClaimed)
        stop.markBlocked(runTag: "S", reason: "display changed", uncertain: true)
        c("display change cannot reopen cancellation", stop.isBusy && !stop.canSubmit())
        stop.markCompleted(runTag: "S")
        c("late completion cannot release cancel interlock", stop.isBusy && !stop.canSubmit())
        stop.markCancelLocalOnly(runTag: "S", reason: "unknown press")
        c("no repeated stop after uncertainty", !stop.claimStopRequest(tag: "S"))
        c("unknown press interlock remains", !stop.canSubmit())
        stop.recoverAgentIdle(.idle)
        c("positive idle releases but outcome stays uncertain", stop.canSubmit() &&
          stop.phase == .cancelLocalOnly(runTag: "S", reason: "unknown press"))
        c("new run resets one-shot claim", stop.beginSubmitting(runTag: "S2") &&
           !stop.stopRequestClaimed)
        stop.selectRoute(.agent, tag: "S2")
        stop.recordDispatchAttempt(tag: "S2")
        stop.markBlocked(runTag:"S2", reason:"uncertain delivery", uncertain:true)
        c("first stop after uncertain dispatch allowed", stop.claimStopRequest(tag:"S2"))
        stop.recoverAgentIdle(.idle)
        c("idle cannot release in-flight stop", stop.isBusy && stop.upstreamUnconfirmed)
        stop.markCancelledConfirmed(runTag:"S2")
        c("confirmed exact stop releases", stop.canSubmit())
        print("PASS=\(p) FAIL=\(f.count) \(f)")
        exit(f.isEmpty ? 0 : 1)
    }
}
