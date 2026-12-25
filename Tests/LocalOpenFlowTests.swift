import AppKit
import Foundation

@MainActor private final class LocalFakeWorkspace: NativeWorkspaceProbing {
    var diskID: String? = "org.example.SafeBrowser"
    var apps: [NativeProcessIdentity]? = []
    var front: pid_t? = 501
    var launches = 0
    var urlOpens: [(URL,String)] = []
    var pending: (@MainActor (NativeProcessIdentity?) -> Void)?
    func bundleID(at path: String) -> String? { diskID }
    func running(expectedID: String) -> [NativeProcessIdentity]? { apps }
    func foregroundPID() -> pid_t? { front }
    func openBackground(path: String, completion: @escaping @MainActor (NativeProcessIdentity?) -> Void) {
        launches += 1; pending = completion
    }
    func openURLBackground(_ url: URL, path: String, completion: @escaping @MainActor (NativeProcessIdentity?) -> Void) {
        urlOpens.append((url,path)); pending = completion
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
        // Literal browser handoff on the actual local RunGate route, no network.
        let command = "open https://example.com/docs in Firefox"
        let browserRequest = BrowserNavigationRequest.parse(command)!
        let browserIntent = LocalOpenIntent.navigate(browserRequest)
        check("browser-literal-entrypoint", LocalOpenEntrypoint.decide(text:command,textOnly:false,pendingFollow:false,continuation:false,originalOverride:nil) == .review(browserIntent))
        check("browser-alias-chrome", BrowserNavigationRequest.parse("open https://example.com/ in Chrome")?.browser == .chrome)
        check("browser-replay-refused", LocalOpenEntrypoint.decide(text:command,textOnly:false,pendingFollow:false,continuation:false,originalOverride:command) == .replayRefused)
        check("browser-followup-refused", LocalOpenEntrypoint.decide(text:command,textOnly:false,pendingFollow:true,continuation:false,originalOverride:nil) == .replayRefused)
        check("browser-textonly-never-dispatch", LocalOpenEntrypoint.decide(text:command,textOnly:true,pendingFollow:false,continuation:false,originalOverride:nil) == .notLocal)
        for (i,bad) in [
            "open in Firefox", "open https://example.com", "open https://example.com in Safari",
            "open https://example.com in Firefox and click it", "open http://example.com in Firefox",
            "open https://user:pass@example.com in Firefox", "open https://example.com/?secret=fixture in Firefox",
            "open https://example.com/#section in Firefox", "open https://127.0.0.1 in Firefox",
            "open https://[::1] in Firefox", "open https://local.internal in Firefox",
            "open https://localhost in Firefox", "open https://0x7f000001 in Firefox",
            "open https://example.com:444/path in Firefox", "open https://example.com/%0a in Firefox",
            "open https://%65xample.com in Firefox", "open https://example.com./ in Firefox",
            "open https://xn--example.com in Firefox", "open https://example.com/path\n in Firefox",
            "open file:///tmp/a in Firefox", "open https://example.com/ space in Firefox"
        ].enumerated() {
            check("browser-invalid-\(i)", BrowserNavigationRequest.parse(bad) == nil && LocalOpenIntent.parse(bad) == .invalid)
        }

        let firefox = LocalOpenCandidate(name:"Firefox",path:"/Applications/Firefox.app",
            bundleID:"org.mozilla.firefox",artifactStamp:"fixture-exact")
        let ffProcess = NativeProcessIdentity(bundleID:"org.mozilla.firefox",path:firefox.path,pid:621,launchDate:Date(timeIntervalSince1970:100))
        let browserWorkspace = LocalFakeWorkspace()
        browserWorkspace.diskID = firefox.bundleID
        browserWorkspace.apps = [ffProcess] // existing browser; an explicit URL still gets handed off.
        var browserCatalog:[LocalOpenCandidate]? = [firefox]
        var browserCurrent = true, browserHeld = false, browserReviews = 0
        var browserTimer: (@MainActor ()->Void)?
        let browserGate = RunGate()
        let browserFlow = LocalOpenFlow(catalog:{_ in browserCatalog},
            executor:NativeLaunchExecutor(probe:browserWorkspace,held:{browserHeld},scheduleTimeout:{browserTimer=$0}), held:{browserHeld})
        var browserResult:LocalOpenOutcome?
        var browserCallbacks=0
        func navigate(_ tag:String, review:((LocalOpenCandidate,BrowserNavigationRequest)->Bool)? = nil) {
            browserResult=nil
            _ = browserFlow.submit(intent:browserIntent,gate:browserGate,tag:tag,stillCurrent:{browserCurrent},review:{_ in false},
                reviewNavigation:{ candidate,req in
                    browserReviews += 1
                    return review?(candidate,req) ?? (candidate == firefox && req == browserRequest)
                },completion:{ result in
                    browserCallbacks += 1
                    browserResult=result
                    guard browserCurrent, browserGate.activeRunTag==tag, !browserGate.stopRequestClaimed else { return }
                    if result.successful { browserGate.markCompleted(runTag:tag) }
                    else { browserGate.markBlocked(runTag:tag,reason:result.label,uncertain:result.uncertain) }
                })
        }
        navigate("no-run")
        check("browser-no-run-no-review", browserReviews==0 && browserWorkspace.urlOpens.isEmpty)
        _=browserGate.beginSubmitting(runTag:"decline-nav")
        navigate("decline-nav",review:{_,_ in false})
        check("browser-decline-zero-wire",browserResult == .refused(.noConsent) && browserWorkspace.urlOpens.isEmpty && browserGate.canSubmit())
        _=browserGate.beginSubmitting(runTag:"wrong-name")
        browserCatalog=[LocalOpenCandidate(name:"Firefox",path:firefox.path,bundleID:"org.impostor.fixture",artifactStamp:"fixture")]
        navigate("wrong-name")
        check("browser-wrong-bundle-zero-wire",browserResult == .refused(.wrongTarget) && browserWorkspace.urlOpens.isEmpty)
        browserCatalog=[firefox]
        _=browserGate.beginSubmitting(runTag:"change-review")
        navigate("change-review",review:{_,_ in
            browserCatalog=[LocalOpenCandidate(name:"Firefox",path:firefox.path,bundleID:firefox.bundleID,artifactStamp:"different")]
            return true
        })
        check("browser-browser-artifact-changed-zero-wire",browserResult == .refused(.changed) && browserWorkspace.urlOpens.isEmpty)
        browserCatalog=[firefox]
        _=browserGate.beginSubmitting(runTag:"stale-nav")
        navigate("stale-nav",review:{_,_ in browserCurrent=false; return true})
        check("browser-stale-review-zero-wire",browserResult == .refused(.changed) && browserWorkspace.urlOpens.isEmpty)
        // Mimic the production stale transition: the old caller is discarded.
        browserGate.markBlocked(runTag:"stale-nav",reason:"stale")
        browserCurrent=true
        _=browserGate.beginSubmitting(runTag:"go-nav")
        navigate("go-nav")
        check("browser-exact-one-url-no-app-open",browserWorkspace.urlOpens.count==1 && browserWorkspace.urlOpens[0].0 == browserRequest.url && browserWorkspace.urlOpens[0].1==firefox.path && browserWorkspace.launches==0 && browserGate.route == .local && browserGate.isBusy)
        let count=browserCallbacks
        navigate("go-nav")
        check("browser-duplicate-no-replay", browserWorkspace.urlOpens.count==1 && browserCallbacks==count)
        browserWorkspace.pending?(ffProcess)
        check("browser-handoff-only-success", browserResult == .navigationAccepted && browserResult?.label.contains("page not verified") == true && browserGate.canSubmit())
        _=browserGate.beginSubmitting(runTag:"repeat-nav")
        navigate("repeat-nav",review:{_,_ in false})
        check("browser-repeat-requires-fresh-review",browserResult == .refused(.noConsent) && browserWorkspace.urlOpens.count==1)
        _=browserGate.beginSubmitting(runTag:"stop-review-nav")
        navigate("stop-review-nav",review:{_,_ in
            _=browserGate.claimStopRequest(tag:"stop-review-nav")
            return true
        })
        check("browser-stop-during-review-zero-wire",browserWorkspace.urlOpens.count==1 && browserResult == .refused(.changed))
        browserGate.markCancelledConfirmed(runTag:"stop-review-nav")
        _=browserGate.beginSubmitting(runTag:"stop-after-nav")
        navigate("stop-after-nav")
        _=browserGate.claimStopRequest(tag:"stop-after-nav")
        browserGate.markCancelLocalOnly(runTag:"stop-after-nav",reason:"URL handoff uncertain")
        browserWorkspace.pending?(ffProcess)
        check("browser-stop-after-handoff-not-false-cancel",!browserGate.canSubmit() && browserWorkspace.urlOpens.count==2)
        check("browser-stop-exact-callback-review-available",browserFlow.reconciliation(tag:"stop-after-nav") != nil)
        if let receipt = browserFlow.reconciliation(tag:"stop-after-nav") {
            let confirmed = browserFlow.consumeReconciliation(tag:"stop-after-nav",reviewed:receipt,userConfirmed:true)
            check("browser-safe-review-new-task-only",browserGate.resolveLocalLaunchAfterReview(tag:"stop-after-nav",verifiedDrained:confirmed,userReviewed:true) && browserGate.canSubmit())
        }
        _=browserGate.beginSubmitting(runTag:"timeout-nav")
        navigate("timeout-nav")
        browserTimer?()
        check("browser-timeout-blocks-replay",browserResult == .refused(.uncertainEffect) && !browserGate.canSubmit() && !browserGate.beginSubmitting(runTag:"timeout-retry"))
        let afterTimeout=browserCallbacks
        browserWorkspace.pending?(ffProcess)
        check("browser-late-callback-no-new-result",browserCallbacks==afterTimeout && browserWorkspace.urlOpens.count==3 && !browserGate.canSubmit())
        // Direct native boundary refuses malicious URL even with a known app.
        let boundaryWorkspace=LocalFakeWorkspace()
        boundaryWorkspace.diskID=firefox.bundleID
        let boundaryExecutor=NativeLaunchExecutor(probe:boundaryWorkspace,held:{false})
        var nativeResult:NativeLaunchResult?
        let privateURL=URL(string:"https://127.0.0.1")!
        boundaryExecutor.launch(ReviewedNativeApp(approvalID:UUID(),path:firefox.path,bundleID:firefox.bundleID!,navigationURL:privateURL),
            navigationURL:privateURL,completion:{nativeResult=$0})
        check("browser-native-boundary-refuses-local",nativeResult == .blocked(.invalidSelection) && boundaryWorkspace.urlOpens.isEmpty)
        boundaryExecutor.launch(ReviewedNativeApp(approvalID:UUID(),path:firefox.path,bundleID:firefox.bundleID!),navigationURL:browserRequest.url,completion:{nativeResult=$0})
        check("browser-app-only-approval-no-url",nativeResult == .blocked(.invalidSelection) && boundaryWorkspace.urlOpens.isEmpty)
        let reviewedURL=ReviewedNativeApp(approvalID:UUID(),path:firefox.path,bundleID:firefox.bundleID!,navigationURL:browserRequest.url)
        boundaryExecutor.launch(reviewedURL,navigationURL:URL(string:"https://example.com/different")!,completion:{nativeResult=$0})
        check("browser-exact-url-approval-no-substitution",nativeResult == .blocked(.invalidSelection) && boundaryWorkspace.urlOpens.isEmpty)
        boundaryExecutor.launch(reviewedURL,navigationURL:URL(string:"https://example.com/%64ocs")!,completion:{nativeResult=$0})
        check("browser-exact-url-approval-no-equivalent-encoding-substitution",nativeResult == .blocked(.invalidSelection) && boundaryWorkspace.urlOpens.isEmpty)
        boundaryExecutor.launch(reviewedURL,completion:{nativeResult=$0})
        check("browser-url-approval-no-app-only-substitution",nativeResult == .blocked(.invalidSelection) && boundaryWorkspace.launches==0)

        // Actual review UI, synthetic public URL, no modal/orderFront/launch.
        _ = NSApplication.shared
        for dark in [false,true] {
            let alert=BrowserNavigationReview.makeAlert(candidate:firefox,request:browserRequest)
            let window=alert.window
            window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
            alert.layout()
            let suffix=dark ? "dark" : "light"
            check("browser-review-cancel-default-\(suffix)",alert.buttons.first?.title=="Cancel" && alert.buttons.first?.keyEquivalent=="\r" && alert.buttons.last?.title=="Open URL" && alert.buttons.last?.keyEquivalent=="")
            let scroll=alert.accessoryView as? NSScrollView
            let text=scroll?.documentView as? NSTextView
            check("browser-review-exact-readable-\(suffix)", text?.string.contains(browserRequest.url.absoluteString)==true && text?.string.contains(firefox.path)==true && text?.isEditable==false && text?.isAutomaticLinkDetectionEnabled==false)
            check("browser-review-offscreen-\(suffix)",!window.isVisible && alert.informativeText.contains("not read or verify the page"))
            if let content=window.contentView {
                content.layoutSubtreeIfNeeded()
                let frame=scroll?.convert(scroll?.bounds ?? .zero,to:content) ?? .zero
                check("browser-review-bounded-accessory-\(suffix)",content.bounds.contains(frame) && frame.width<=330 && frame.height<=110)
                if let rep=content.bitmapImageRepForCachingDisplay(in:content.bounds) {
                    content.cacheDisplay(in:content.bounds,to:rep)
                    check("browser-review-render-\(suffix)",rep.pixelsWide>0 && rep.pixelsHigh>0)
                    if let dir=ProcessInfo.processInfo.environment["SOLODIVE_QA_DIR"],let png=rep.representation(using:.png,properties:[:]) {
                        try? png.write(to:URL(fileURLWithPath:dir).appendingPathComponent("browser-navigation-review-\(suffix).png"))
                    }
                } else { check("browser-review-render-\(suffix)",false) }
            } else { check("browser-review-render-\(suffix)",false) }
        }

        print("PASS=\(passes) FAIL=\(failures.count) \(failures)")
        exit(failures.isEmpty ? 0 : 1)
    }
}
