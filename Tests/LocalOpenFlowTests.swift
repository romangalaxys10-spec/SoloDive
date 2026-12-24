import AppKit
import Foundation

@MainActor private final class LocalFakeWorkspace: NativeWorkspaceProbing {
    var diskID: String? = "org.example.SafeBrowser"
    var apps: [NativeProcessIdentity]? = []
    var front: pid_t? = 501
    var launches = 0
    var pending: (@MainActor (NativeProcessIdentity?) -> Void)?
    func bundleID(at path: String) -> String? { diskID }
    func running(expectedID: String) -> [NativeProcessIdentity]? { apps }
    func foregroundPID() -> pid_t? { front }
    func openBackground(path: String, completion: @escaping @MainActor (NativeProcessIdentity?) -> Void) {
        launches += 1; pending = completion
    }
}

@main @MainActor struct LocalOpenFlowTests {
    static func main() {
        var passes = 0, failures: [String] = []
        func check(_ name: String, _ ok: Bool) {
            if ok { passes += 1; print("PASS \(name)") }
            else { failures.append(name); print("FAIL \(name)") }
        }
        let name = "SafeBrowser"
        let exact = LocalOpenCandidate(name: name, path: "/Applications/SafeBrowser.app",
                                       bundleID: "org.example.SafeBrowser", artifactStamp: "simulated-exact")
        let process = NativeProcessIdentity(bundleID: exact.bundleID!, path: exact.path, pid: 123,
                                            launchDate: Date(timeIntervalSince1970: 10))
        let wrapped = LocalOpenIntent.literal(name)
        check("literal-case-insensitive-open", LocalOpenIntent.parse("Open SafeBrowser") == wrapped)
        check("literal-app-suffix", LocalOpenIntent.parse("open SafeBrowser.app") == wrapped)
        check("explicit-open-only", LocalOpenIntent.parse("please open SafeBrowser") == .notOpen)
        check("entrypoint-direct-request-review", LocalOpenEntrypoint.decide(text:"open SafeBrowser",
              textOnly:false,pendingFollow:false,continuation:false,originalOverride:nil) == .review(wrapped))
        check("entrypoint-textonly-never-open", LocalOpenEntrypoint.decide(text:"open SafeBrowser",
              textOnly:true,pendingFollow:false,continuation:false,originalOverride:nil) == .notLocal)
        check("entrypoint-followup-not-local-action", LocalOpenEntrypoint.decide(text:"open SafeBrowser",
              textOnly:false,pendingFollow:true,continuation:false,originalOverride:nil) == .replayRefused)
        check("entrypoint-context-pronoun-refused", LocalOpenEntrypoint.decide(text:"open that",
              textOnly:false,pendingFollow:false,continuation:true,originalOverride:nil) == .replayRefused)
        check("entrypoint-fresh-replay-refused", LocalOpenEntrypoint.decide(text:"[FORCE FRESH RUN] open SafeBrowser",
              textOnly:false,pendingFollow:false,continuation:false,originalOverride:"open SafeBrowser") == .replayRefused)
        check("legacy-web-unavailable-without-fs-probe", LocalOpenEntrypoint.decide(text:"find flight tickets",
              textOnly:false,pendingFollow:false,continuation:false,originalOverride:nil) == .webUnavailable)
        check("legacy-volume-unavailable-not-shell", LocalOpenEntrypoint.decide(text:"volume up",
              textOnly:false,pendingFollow:false,continuation:false,originalOverride:nil) == .legacyLocalUnavailable)
        check("legacy-screenshot-unavailable-not-shell", LocalOpenEntrypoint.decide(text:"screenshot",
              textOnly:false,pendingFollow:false,continuation:false,originalOverride:nil) == .legacyLocalUnavailable)

        for malformed in ["open", "open ../SafeBrowser", "open https://example.com", "open SafeBrowser; say hello",
                          "open /Applications/SafeBrowser.app", "open --args", "open\nSafeBrowser", "open SafeBrowser\nnext"] {
            check("invalid-\(malformed)", LocalOpenIntent.parse(malformed) == .invalid)
        }
        check("no-fuzzy-name-match", LocalOpenCatalog.select(name: "Safe Browser", candidates: [exact]) == .refused(.unavailable))
        check("unique-exact-name", LocalOpenCatalog.select(name: "safebrowser", candidates: [exact]) == .ready(exact))
        check("unknown-catalog", LocalOpenCatalog.select(name: name, candidates: nil) == .refused(.unknown))
        let duplicate = LocalOpenCandidate(name: name, path: "/System/Applications/SafeBrowser.app",
                                           bundleID: "com.apple.SafeBrowser", artifactStamp: "fixture")
        check("duplicate-never-first-match", LocalOpenCatalog.select(name: name, candidates: [exact, duplicate]) == .refused(.ambiguous))
        check("system-app-never-hidden-launch", LocalOpenCatalog.select(name: name, candidates: [duplicate]) == .refused(.unsafeSurface))
        let agent = LocalOpenCandidate(name: "Agent", path: "/Applications/Agent.app",
                                       bundleID: "Agent.app.toddbruss", artifactStamp: "fixture")
        check("agent-only-manual-dedicated-control", LocalOpenCatalog.select(name: "Agent", candidates: [agent]) == .refused(.unsafeSurface))
        let other = LocalOpenCandidate(name: name, path: "/tmp/SafeBrowser.app",
                                       bundleID: exact.bundleID, artifactStamp: "fixture")
        check("untrusted-directory-refused", LocalOpenCatalog.select(name: name, candidates: [other]) == .refused(.unsafeSurface))
        let missing = LocalOpenCandidate(name: name, path: exact.path, bundleID: nil, artifactStamp: nil)
        check("unreadable-identity-refused", LocalOpenCatalog.select(name: name, candidates: [missing]) == .refused(.unsafeSurface))

        let w = LocalFakeWorkspace()
        let gate = RunGate()
        var catalog: [LocalOpenCandidate]? = [exact]
        var hold = false, current = true, reviewed: [LocalOpenCandidate] = []
        var timer: (@MainActor () -> Void)?
        let executor = NativeLaunchExecutor(probe: w, held: { hold }, scheduleTimeout: { timer = $0 })
        let flow = LocalOpenFlow(catalog: { _ in catalog }, executor: executor, held: { hold })
        var result: LocalOpenOutcome?
        var callbacks = 0
        func run(_ intent: LocalOpenIntent = wrapped, tag: String, review: ((LocalOpenCandidate)->Bool)? = nil) {
            result = nil
            flow.submit(intent: intent, gate: gate, tag: tag, stillCurrent: { current }, review: {
                reviewed.append($0)
                return review?($0) ?? true
            }, completion: { outcome in
                callbacks += 1; result = outcome
                // Same RunGate API as the production AppDelegate callback.
                guard gate.activeRunTag == tag else { return }
                if outcome.successful { gate.markCompleted(runTag: tag) }
                else { gate.markBlocked(runTag: tag, reason: outcome.label, uncertain: outcome.uncertain) }
            })
        }
        check("requires-actual-gate-ownership", gate.canSubmit())
        run(tag: "missing")
        check("no-owned-run-zero-review-zero-launch", result == nil && reviewed.isEmpty && w.launches == 0 && callbacks == 0)
        _ = gate.beginSubmitting(runTag: "decline")
        run(tag: "decline", review: { _ in false })
        check("explicit-user-decline-zero-launch", result == .refused(.noConsent) && reviewed.count == 1 && w.launches == 0)
        check("decline-definite-releases", gate.canSubmit() && !gate.mayHaveDispatched)
        _ = gate.beginSubmitting(runTag: "changed")
        run(tag: "changed", review: { _ in catalog = [duplicate]; return true })
        check("target-changed-during-review-zero-launch", result == .refused(.changed) && w.launches == 0)
        catalog = [exact]
        _ = gate.beginSubmitting(runTag: "replaced")
        run(tag: "replaced", review: { _ in
            catalog = [LocalOpenCandidate(name: name, path: exact.path, bundleID: exact.bundleID,
                                          artifactStamp: "different executable")]
            return true
        })
        check("same-path-new-artifact-refused", result == .refused(.changed) && w.launches == 0)
        catalog = [exact]
        _ = gate.beginSubmitting(runTag: "generation")
        run(tag: "generation", review: { _ in current = false; return true })
        check("stale-generation-during-review-zero-launch", result == .refused(.changed) && w.launches == 0)
        current = true
        _ = gate.beginSubmitting(runTag: "held")
        run(tag: "held", review: { _ in hold = true; return true })
        check("hold-during-review-zero-launch", result == .refused(.changed) && w.launches == 0)
        hold = false
        _ = gate.beginSubmitting(runTag: "launch")
        run(tag: "launch")
        check("actual-flow-one-native-open", result == nil && w.launches == 1 && gate.isBusy &&
              gate.route == .local && gate.mayHaveDispatched)
        // No second user entry can begin while the launch is unresolved.
        check("single-flight-active-launch", !gate.beginSubmitting(runTag: "concurrent"))
        let priorCallbacks = callbacks
        run(tag: "launch")
        check("same-tag-duplicate-no-callback-no-dispatch", callbacks == priorCallbacks &&
              w.launches == 1 && gate.isBusy)
        w.apps = [process]; w.pending?(process)
        check("actual-flow-verified-completion", result == .launched && gate.canSubmit())
        _ = gate.beginSubmitting(runTag: "reuse")
        run(tag: "reuse")
        check("actual-flow-reused-no-open", result == .alreadyRunning && w.launches == 1 && gate.canSubmit())

        w.apps = []; _ = gate.beginSubmitting(runTag: "timeout")
        run(tag: "timeout")
        let before = callbacks
        timer?()
        check("actual-flow-timeout-explicit-uncertain", result == .refused(.uncertainEffect) && !gate.canSubmit())
        w.apps = [process]; w.pending?(process)
        check("late-callback-no-duplicate-or-unlock", callbacks == before + 1 && !gate.canSubmit() && w.launches == 2)
        check("unresolved-owned-launch-no-redo", !gate.beginSubmitting(runTag: "redo"))

        let stopped = RunGate(); let w2 = LocalFakeWorkspace()
        let flow2 = LocalOpenFlow(catalog: { _ in [exact] },
                                  executor: NativeLaunchExecutor(probe:w2,held:{false}), held:{false})
        _ = stopped.beginSubmitting(runTag: "stop")
        flow2.submit(intent: wrapped, gate: stopped, tag:"stop", stillCurrent:{true}, review:{ _ in
            _ = stopped.claimStopRequest(tag: "stop")
            return true
        }, completion:{ result = $0 })
        check("stop-during-review-no-launch", w2.launches == 0 && result == .refused(.changed) && stopped.isBusy)
        print("PASS=\(passes) FAIL=\(failures.count) \(failures)")
        exit(failures.isEmpty ? 0 : 1)
    }
}
