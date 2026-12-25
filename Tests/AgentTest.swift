import Foundation
import AppKit

// Negative tests of the ACTUAL newest AgentSBubble source logic.
// Compiled with -D AGENT_TEST against AgentSBubble.swift. Not a copy.
// No desktop input, no install, no Agent! dispatch.

// Isolated temp root. agentTestDir() fatals if this is missing.
let agentTestRoot = "/tmp/agent-test-\(UUID().uuidString)"
try FileManager.default.createDirectory(atPath: agentTestRoot + "/.cache", withIntermediateDirectories: true)
setenv("AGENT_TEST_DIR", agentTestRoot, 1)

var failures: [String] = []
var passes = 0

func check(_ name: String, _ cond: Bool, _ extra: String = "") {
    if cond {
        passes += 1
        print("PASS \(name) \(extra)")
    } else {
        failures.append(name)
        print("FAIL \(name) \(extra)")
    }
}

let d = AppDelegate()

// The compact Fix Setup affordance uses native first-click behavior even
// while SoloDive's own nonactivating panel is not key. No windows shown.
for held in [false,true] {
    for fixture in [false,true] {
        for textOnly in [false,true] {
            for trusted in [false,true] {
                let expected: SetupClickRoute = held || fixture ? .blocked : (!textOnly && !trusted ? .showAccessibility : .normal)
                check("setup route held=\(held) fixture=\(fixture) text=\(textOnly) trusted=\(trusted)",
                      SetupClickRoute.decide(held:held,fixture:fixture,textOnly:textOnly,trusted:trusted) == expected)
            }
        }
    }
}
var setupGate = MissingAXSetupGate()
check("missing desktop startup requests setup once",setupGate.shouldPresent(trigger:.startup,held:false,fixture:false,textOnly:false,trusted:false,visible:false))
check("missing desktop startup not repeated",!setupGate.shouldPresent(trigger:.startup,held:false,fixture:false,textOnly:false,trusted:false,visible:false))
check("visible setup coalesces desktop attempt",!setupGate.shouldPresent(trigger:.explicitDesktop,held:false,fixture:false,textOnly:false,trusted:false,visible:true))
check("explicit attempted desktop after dismiss reopens",setupGate.shouldPresent(trigger:.explicitDesktop,held:false,fixture:false,textOnly:false,trusted:false,visible:false))
for t in [MissingAXSetupTrigger.startup,.explicitDesktop] {
    check("text-only never auto-opens setup",!setupGate.shouldPresent(trigger:t,held:false,fixture:false,textOnly:true,trusted:false,visible:false))
    check("already trusted never auto-opens setup",!setupGate.shouldPresent(trigger:t,held:false,fixture:false,textOnly:false,trusted:true,visible:false))
    check("held never auto-opens setup",!setupGate.shouldPresent(trigger:t,held:true,fixture:false,textOnly:false,trusted:false,visible:false))
}
let autoSetup=AppDelegate()
_ = autoSetup.qaSetupFixture(trusted:false)
autoSetup.qaRequestMissingAXSetup(.startup)
check("actual synthetic startup constructs wizard once",autoSetup.qaSetupFixtureWizard != nil && autoSetup.qaSetupPresentations==1)
autoSetup.qaRequestMissingAXSetup(.startup)
autoSetup.qaRequestMissingAXSetup(.explicitDesktop)
check("actual visible wizard coalesces requests",autoSetup.qaSetupPresentations==1)
autoSetup.qaDismissSetup()
autoSetup.qaRequestMissingAXSetup(.explicitDesktop)
check("actual explicit retry reopens one existing wizard",autoSetup.qaSetupPresentations==2 && autoSetup.qaSetupFixtureWizard?.qaRequestedPanes.isEmpty==true && autoSetup.qaSetupFixtureWizard?.window?.isVisible==false)
check("typed notch composer one row",TextOnlyComposerGeometry.height(notch:true,notchHeight:44,typedOnly:true,normal:58)==58)
check("typed notch composer safe below hardware",TextOnlyComposerGeometry.topGap(notch:true,notchHeight:44,typedOnly:true)==48)
check("normal voice notch geometry unchanged",TextOnlyComposerGeometry.height(notch:true,notchHeight:44,typedOnly:false,normal:58)==98 && TextOnlyComposerGeometry.topGap(notch:true,notchHeight:44,typedOnly:false)==0)
check("text-only without Accessibility allowed",DesktopBoundary.permitsTask(textOnly:true,trusted:false))
check("desktop task without Accessibility blocked",!DesktopBoundary.permitsTask(textOnly:false,trusted:false))
check("desktop actions without Accessibility blocked",!DesktopBoundary.permitsDesktop(trusted:false))
check("desktop with Accessibility permitted by boundary only",DesktopBoundary.permitsDesktop(trusted:true))
check("setup opens only ordinary Accessibility settings URL", SetupClickRoute.accessibilityPane == "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
let setupFrame = NSRect(x:0,y:0,width:220,height:36)
let setupButton = SetupFirstClickButton.make(frame:setupFrame,target:d,action:NSSelectorFromString("openSetupFromPill"))
check("setup actual button accepts first click", setupButton.acceptsFirstMouse(for:nil))
check("setup button targets actual setup handler", setupButton.target === d && setupButton.action == NSSelectorFromString("openSetupFromPill") && d.responds(to:setupButton.action!))
check("setup button covers entire pill and resizes", setupButton.frame == setupFrame && setupButton.autoresizingMask.contains([.width,.height]))
check("setup button initially hidden with explicit accessible label", setupButton.isHidden && setupButton.accessibilityLabel() == "Fix Setup — Enable Accessibility")

// Native target/action executes the real setup click path. Injected AX status,
// offscreen actual window/view and recorded settings URL only.
let wizardFixture = AppDelegate()
let fixtureClick = wizardFixture.qaSetupFixture(trusted:false)
check("wizard not created until user click", wizardFixture.qaSetupFixtureWizard == nil)
fixtureClick.performClick(nil)
if let wizard = wizardFixture.qaSetupFixtureWizard {
    check("native click constructed real setup wizard", wizard.window?.title == "SoloDive Setup")
    check("wizard remains offscreen in fixture", wizard.window?.isVisible == false)
    check("wizard presents explicit accessibility action", wizard.qaPrimaryTitle == "Enable Accessibility")
    check("no settings request merely showing wizard", wizard.qaRequestedPanes.isEmpty)
    if let content = wizard.window?.contentView {
        content.layoutSubtreeIfNeeded()
        func descendants(_ view:NSView)->[NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        let allViews = descendants(content)
        let buttons = allViews.compactMap { $0 as? NSButton }
        check("wizard single Accessibility primary", buttons.filter { $0.title == "Enable Accessibility" }.count == 1)
        check("wizard no ambiguous drag affordance", !allViews.contains { $0 is DraggableAppIconView })
        check("wizard optional separate controls", buttons.contains { $0.title == "Open Microphone" } && buttons.contains { $0.title == "Open Speech" })
        check("wizard opaque native window", wizard.window?.isOpaque == true)
        let frame = wizard.qaPrimaryButton.convert(wizard.qaPrimaryButton.bounds, to:content)
        check("actual button fits setup content", content.bounds.contains(frame) && frame.width >= 160 && frame.height >= 28)
        if let rep = content.bitmapImageRepForCachingDisplay(in:content.bounds) {
            content.cacheDisplay(in:content.bounds,to:rep)
            check("actual setup view rendered", rep.pixelsWide > 0 && rep.pixelsHigh > 0)
            if let qa=ProcessInfo.processInfo.environment["SOLODIVE_QA_DIR"], let png=rep.representation(using:.png,properties:[:]) {
                try? png.write(to:URL(fileURLWithPath:qa).appendingPathComponent("setup-wizard-synthetic.png"))
            }
        } else { check("actual setup view rendered",false) }
    } else { check("setup content present",false) }
    wizard.qaPrimaryButton.performClick(nil)
    check("explicit native settings button only records intended URL", wizard.qaRequestedPanes == [SetupClickRoute.accessibilityPane])
    fixtureClick.performClick(nil)
    check("repeated setup click reuses wizard", wizardFixture.qaSetupFixtureWizard === wizard)
    check("wizard explicit text-only action exists",wizard.qaTextOnlyButton.title=="Use text-only chat" && wizard.qaTextOnlyButton.isEnabled)
    check("text-only before click not selected",!wizardFixture.qaChosenTextOnly)
    wizard.qaTextOnlyButton.performClick(nil)
    check("native text-only click selects actual route",wizardFixture.qaChosenTextOnly && wizardFixture.qaSetupRoute == .normal)
    check("no hotkeys registered or provider request on selection",!wizardFixture.qaHotKeysRegistered && wizard.qaRequestedPanes==[SetupClickRoute.accessibilityPane])
    if let (view,field)=wizardFixture.qaBuildTextComposer() {
        check("actual text-only composer editable without AX",field.isEditable && field.placeholderString?.contains("text-only")==true)
        check("no-AX composer shows typed icon, not mic",wizardFixture.qaTypedOrb)
        wizardFixture.qaChangeComposerTrust(true)
        check("ordinary AX grant restores normal voice orb",wizardFixture.qaVoiceOrb)
        wizardFixture.qaChangeComposerTrust(false)
        check("revoked AX restores typed action",wizardFixture.qaTypedOrb)
        field.stringValue="Synthetic text request"
        check("actual text entry retains draft",field.stringValue=="Synthetic text request")
        check("actual composer window unshown",view.window?.isVisible==false)
        // NSPanel can round the borderless frame up by one backing pixel.
        // The pure height is pinned at 58pt above; reject any multi-row band.
        check("actual compact composer one row",view.bounds.height>=58 && view.bounds.height<=60,"height=\(view.bounds.height)")
        view.layoutSubtreeIfNeeded()
        for dark in [false,true] {
            // Notch remains its native dark material; capture actual host with
            // the appearance changed solely in this unshown synthetic fixture.
            wizardFixture.qaChangeComposerAppearance(NSAppearance(named:dark ? .darkAqua : .aqua))
            let rgb=field.textColor?.usingColorSpace(.deviceRGB)
            check("typed composer readable ink \(dark)",dark ? (rgb?.redComponent ?? 0)>0.8 : (rgb?.redComponent ?? 1)<0.2)
            if let rep=view.bitmapImageRepForCachingDisplay(in:view.bounds) {
                view.cacheDisplay(in:view.bounds,to:rep)
                if let qa=ProcessInfo.processInfo.environment["SOLODIVE_QA_DIR"],
                   let png=rep.representation(using:.png,properties:[:]) {
                    try? png.write(to:URL(fileURLWithPath:qa).appendingPathComponent("text-only-noax-\(dark ? "dark" : "light").png"))
                    check("text-only native offscreen render \(dark)",png.count>100 && view.window?.isVisible==false)
                }
            }
        }
    } else {check("actual text-only composer editable without AX",false)}
    TaskRouteStore.save(.agent)
} else { check("native click constructed real setup wizard",false) }
let readyFixture = AppDelegate()
readyFixture.qaSetupFixture(trusted:true).performClick(nil)
check("trusted simulated click doesn't reopen wizard", readyFixture.qaSetupFixtureWizard == nil)



// Actual production prefill guard: unrelated or unread drafts are not
// considered empty, including whitespace and stale owned-tagged drafts.
let ownedDraft = "[[[RUN:12345678-1234-1234-1234-123456789ABC]]] test"
check("agent-draft-empty-allowed", AppDelegate.agentDraftCanStage("", outgoing: ownedDraft))
check("agent-draft-same-exact-allowed", AppDelegate.agentDraftCanStage(ownedDraft, outgoing: ownedDraft))
check("agent-draft-unreadable-refused", !AppDelegate.agentDraftCanStage(nil, outgoing: ownedDraft))
check("agent-draft-unrelated-refused", !AppDelegate.agentDraftCanStage("user draft", outgoing: ownedDraft))
check("agent-draft-whitespace-preserved", !AppDelegate.agentDraftCanStage(" ", outgoing: ownedDraft))
check("agent-draft-stale-tag-refused", !AppDelegate.agentDraftCanStage("[[[RUN:OLD]]] test", outgoing: ownedDraft))
check("agent-draft-empty-outgoing-refused", !AppDelegate.agentDraftCanStage("", outgoing: ""))

// Steering is blocked on the real production helper even when unheld;
// the user's shared control-file bytes are not modified. This uses only
// the test directory selected above.
let steeringFixture = d.skydiveControlURL
let steeringOriginal = Data(#"{"stop":true,"paused":true,"reason":"fixture-owner"}"#.utf8)
try steeringOriginal.write(to: steeringFixture)
check("unscoped-midtask-refused", !d.midTaskInstruction("do not dispatch"))
check("unscoped-midtask-byte-identical", (try? Data(contentsOf: steeringFixture)) == steeringOriginal)
d.writeControlFile(paused: false, stop: false)
check("unscoped-production-write-noop", (try? Data(contentsOf: steeringFixture)) == steeringOriginal)
try FileManager.default.removeItem(at: steeringFixture)

// Actual shared production callback transition; no windows or launch.
let transitionGen = d.wakeUIGeneration
for (tag, route) in [("local", RunRoute.local), ("text", .text), ("web", .web), ("screen", .screen)] {
    check("actual gate begin \(tag)", d.runGate.beginSubmitting(runTag: tag))
    d.runGate.selectRoute(route, tag: tag)
    check("actual callback rejects stale generation \(tag)", !d.settleRun(tag: tag, generation: transitionGen-1, success: true))
    check("actual callback completion \(tag)", d.settleRun(tag: tag, generation: transitionGen, success: true) && d.runGate.canSubmit())
}
check("actual gate agent begin", d.runGate.beginSubmitting(runTag:"agent"))
d.runGate.selectRoute(.agent,tag:"agent")
check("actual no-window callback", d.settleRun(tag:"agent",generation:transitionGen,success:false,reason:"no-windows") && d.runGate.canSubmit())
check("actual retry new identity", d.runGate.beginSubmitting(runTag:"agent-2"))
d.runGate.selectRoute(.agent,tag:"agent-2")
d.runGate.recordDispatchAttempt(tag:"agent-2")
check("actual uncertain callback blocks",d.settleRun(tag:"agent-2",generation:transitionGen,success:false,reason:"uncertain",uncertain:true) && !d.runGate.canSubmit())
check("actual late callback rejects", !d.settleRun(tag:"agent-2",generation:transitionGen,success:true))
d.runGate.reset()


// Production scope selection/invalidation with synthetic fixtures only.
let scopeTest=AppDelegate()
let scopeA=HistoryMemoryScope(project:"test",session:"one")!
let scopeB=HistoryMemoryScope(project:"test",session:"two")!
let scopeC=HistoryMemoryScope(project:"other",session:"one")!
scopeTest.qaSelectConversationScope(scopeA)
let scopeAPin=scopeTest.qaConversationPin
scopeTest.qaPrimeConversationScope(runID:UUID().uuidString)
let attachmentA=scopeTest.qaScopedContextSelectionID()
check("scope fixture primed",scopeTest.qaPriorScopeStatePresent && scopeTest.qaActiveProjectMatches)
scopeTest.qaSelectConversationScope(scopeA)
check("same project/session preserves pin",scopeTest.qaConversationPin==scopeAPin && scopeTest.qaPriorScopeStatePresent && scopeTest.qaContextSelectionCurrent(attachmentA))
scopeTest.qaSelectConversationScope(scopeB)
check("changed session invalidates prior origin/follow/draft/recall",!scopeTest.qaPriorScopeStatePresent)
check("changed session keeps old active pin mismatched",!scopeTest.qaActiveProjectMatches)
check("changed session expires selected attachment",!scopeTest.qaContextSelectionCurrent(attachmentA))
scopeTest.qaSelectConversationScope(scopeA)
check("switch back does not revive old pin",scopeTest.qaConversationPin != scopeAPin && !scopeTest.qaActiveProjectMatches)
scopeTest.qaPrimeConversationScope(runID:UUID().uuidString)
scopeTest.qaSelectConversationScope(scopeC)
check("different project invalidates prior state",!scopeTest.qaPriorScopeStatePresent && !scopeTest.qaActiveProjectMatches)

// Actual history-capture helpers share the production exact-tag lifecycle.
let historyScope = HistoryMemoryScope(project: "test", session: "isolated")!
let hist = AppDelegate()
let historyGen = hist.wakeUIGeneration
func beginHistory(_ route: RunRoute) throws -> RunIdentity {
    let id = RunIdentity.make(runID: UUID().uuidString)
    check("history gate begin", hist.runGate.beginSubmitting(runTag: id.tag))
    hist.runGate.selectRoute(route, tag: id.tag)
    try hist.qaHistoryCapture(identity: id, scope: historyScope)
    return id
}
func historyStatus(_ identity: RunIdentity) -> HistoryStatus? {
    hist.qaHistoryRecords(scope: historyScope).first { $0.id.uuidString == identity.runID }?.status
}
let h1 = try beginHistory(.local)
check("history exact run starts active", historyStatus(h1) == .active)
check("history stale callback rejected", !hist.settleRun(tag:h1.tag,generation:historyGen-1,success:true))
check("history wrong tag rejected", !hist.settleRun(tag:"wrong",generation:historyGen,success:true))
check("history stale callbacks keep active", historyStatus(h1) == .active)
check("history local actual settle", hist.settleRun(tag:h1.tag,generation:historyGen,success:true))
check("history success completed", historyStatus(h1) == .completed)
check("history reject late stop on completed", !hist.settleHistoryCancellation(tag:h1.tag,confirmed:true))
check("history completed unchanged", historyStatus(h1) == .completed)
let h2 = try beginHistory(.text)
check("history actual failure settles", hist.settleRun(tag:h2.tag,generation:historyGen,success:false,reason:"blocked"))
check("history failure not completed", historyStatus(h2) == .failed)
let h3 = try beginHistory(.agent)
check("history uncertain settle", hist.settleRun(tag:h3.tag,generation:historyGen,success:false,uncertain:true))
check("history uncertain outcome", historyStatus(h3) == .uncertain)
hist.runGate.confirmUpstreamIdle()
let h4 = try beginHistory(.text)
hist.runGate.markCancelRequested()
hist.qaAbandonHistoryForStop(tag:h4.tag)
check("history pending stop preserved active", historyStatus(h4) == .active)
check("history wrong cancel rejected", !hist.settleHistoryCancellation(tag:h3.tag,confirmed:true))
check("history pending ordinary completion rejected", !hist.settleRun(tag:h4.tag,generation:historyGen,success:true))
check("history exact cancel acknowledgement", hist.settleHistoryCancellation(tag:h4.tag,confirmed:true))
check("history true cancellation recorded", historyStatus(h4) == .cancelled)
let h5 = try beginHistory(.agent)
hist.runGate.markCancelRequested()
hist.qaAbandonHistoryForStop(tag:h5.tag)
check("history local-only stop settles", hist.settleHistoryCancellation(tag:h5.tag,confirmed:false,reason:"unknown"))
check("history local-only is uncertain not cancelled", historyStatus(h5) == .uncertain)
check("history metadata no raw prompt/result", hist.qaHistoryRecords(scope:historyScope).allSatisfy { $0.title.isEmpty && $0.result.isEmpty })

// Reported nonempty upstream summary is not terminal proof.
check("literal Stop requests cancellation", AppDelegate.explicitOwnedStopRequest(" STOP! "))
check("mute and pause do not cancel", !AppDelegate.explicitOwnedStopRequest("stop listening")
      && !AppDelegate.explicitOwnedStopRequest("pause")
      && !AppDelegate.explicitOwnedStopRequest("mute mic"))
let reported = AppDelegate()
let reportGen = reported.wakeUIGeneration
let reportID = RunIdentity.make(runID: UUID().uuidString)
check("explicit stop idle only dismisses", !AppDelegate.explicitStopTargetsOwnedRun(reported.runGate))
check("reported run begins", reported.runGate.beginSubmitting(runTag: reportID.tag))
reported.runGate.selectRoute(.agent, tag: reportID.tag)
reported.runGate.recordDispatchAttempt(tag: reportID.tag)
try reported.qaHistoryCapture(identity: reportID, scope: historyScope)
check("explicit stop targets owned dispatched run", AppDelegate.explicitStopTargetsOwnedRun(reported.runGate))
check("stale summary generation refused", !reported.settleReportedSummary(tag: reportID.tag, generation: reportGen - 1))
check("foreign summary refused", !reported.settleReportedSummary(tag: "foreign", generation: reportGen))
check("correlated summary remains uncertain", reported.settleReportedSummary(tag: reportID.tag, generation: reportGen)
      && reported.runGate.upstreamUnconfirmed && !reported.runGate.canSubmit())
check("summary history not recorded as complete", reported.qaHistoryRecords(scope: historyScope)
      .first { $0.id.uuidString == reportID.runID }?.status == .uncertain)
check("explicit stop targets unknown owned run", AppDelegate.explicitStopTargetsOwnedRun(reported.runGate))
check("claimed stop exact", reported.runGate.claimStopRequest(tag: reportID.tag))
check("summary cannot replace requested cancellation", !reported.settleReportedSummary(tag: reportID.tag, generation: reportGen))
check("stop not replayable", !reported.runGate.claimStopRequest(tag: reportID.tag))
check("stop confirmation distinct", reported.settleHistoryCancellation(tag: reportID.tag, confirmed: true))
check("explicit stop completed never dispatches cancellation", !AppDelegate.explicitStopTargetsOwnedRun(reported.runGate))

// --- TerminalCorrelator (actual top-level types from AgentSBubble.swift) ---
typealias Corr = TerminalCorrelator
typealias Ident = RunIdentity
typealias Entry = AgentTaskEntry

let id = Ident.make(runID: "12345678-1234-1234-1234-123456789ABC")
let corr = Corr(identity: id, knownIDs: ["old-1"], startLastID: "old-1", startHadSummary: true)

func entry(_ id: String, _ prompt: String, _ summary: String?, isSum: Bool = false) -> Entry {
    Entry(id: id, isSummary: isSum, prompt: prompt, summary: summary)
}

// 1. matching tag + new id
if case .present(let eid, let sum, _) = corr.classify([
    entry("old-1", "old", "old"),
    entry("new-1", "\(id.tag) q", "answer"),
]) {
    check("classify-match", eid == "new-1" && sum == "answer")
} else { check("classify-match", false) }

// Actual three-bracket producer wrapper and exact header parsing.
let wrapped = "[\(id.tag)] user text"
check("classify-actual-triple-wrapper", corr.classify([entry("triple", wrapped, "answer")]) ==
      .present(entryID: "triple", summary: "answer", prompt: wrapped))
let foreignTag = Ident.make(runID: "22222222-2222-2222-2222-222222222222").tag
let malformed = [
    "Quoted \(id.tag) data", "[\(foreignTag)] old result cites \(id.tag)",
    "[\(id.tag) malformed", "\(id.tag)] malformed", "\(id.tag)x",
    "\(id.tag) \(id.tag) duplicate", "[\(id.tag)] [\(foreignTag)] duplicate",
    "\(id.tag) [[RUN:broken]] malformed second header",
    "  \(id.tag) not-leading"
]
for (index, prompt) in malformed.enumerated() {
    check("classify-invalid-header-\(index)", corr.classify([entry("bad-\(index)", prompt, "answer")]) ==
          .reject(reason: "no-producer-tag"))
}
let normalWithQuotedForeign = "[\(id.tag)] User says old context was \(foreignTag)"
check("classify-leading-current-tag-with-old-data", corr.classify([entry("new-data", normalWithQuotedForeign, "answer")]) ==
      .present(entryID: "new-data", summary: "answer", prompt: normalWithQuotedForeign))
check("classify-malformed-identity-refused", !Corr.hasLeadingProducerTag("[[RUN:x]] task", expectedTag: "[[RUN:x]]"))

// 2. prompt-only (no summary)
if case .reject(let r) = corr.classify([entry("p", "\(id.tag) q", nil)]) {
    check("classify-prompt-only", r == "no-producer-tag")
} else { check("classify-prompt-only", false) }

// 3. compaction
if case .reject(let r) = corr.classify([entry("s", "summary \(id.tag)", "blob", isSum: true)]) {
    check("classify-compaction", r == "no-producer-tag")
} else { check("classify-compaction", false) }

// 4. stale matching id
if case .reject(let r) = corr.classify([entry("old-1", "\(id.tag) old", "old")]) {
    check("classify-stale", r == "stale-id")
} else { check("classify-stale", false) }

// 5. cancelled A during B
let idA = Ident.make(runID: "87654321-1234-1234-1234-123456789ABC")
let idB = Ident.make(runID: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")
let corrB = Corr(identity: idB, knownIDs: ["base"], startLastID: "base", startHadSummary: true)
if case .reject(let r) = corrB.classify([
    entry("base", "base", "base"),
    entry("a-done", "\(idA.tag) same", "A result"),
]) {
    check("classify-A-during-B", r == "no-producer-tag")
} else { check("classify-A-during-B", false) }

// 6. identical prompts, each tag binds its own row
let both = [
    entry("a", "\(idA.tag) same words", "A"),
    entry("b", "\(idB.tag) same words", "B"),
]
let corrA = Corr(identity: idA, knownIDs: [], startLastID: nil, startHadSummary: false)
if case .present(let eid, _, _) = corrA.classify(both) { check("identical-A", eid == "a") } else { check("identical-A", false) }
if case .present(let eid, _, _) = corrB.classify(both) { check("identical-B", eid == "b") } else { check("identical-B", false) }

// 7. unfinished start gains summary
let unfinished = Corr(identity: id, knownIDs: ["p-start"], startLastID: "p-start", startHadSummary: false)
if case .present(let eid, _, _) = unfinished.classify([entry("p-start", "\(id.tag) q", "done")]) {
    check("unfinished-gains", eid == "p-start")
} else { check("unfinished-gains", false) }

// 8. newer unrelated does not hide older match
if case .present(let eid, _, _) = corr.classify([
    entry("mine", "\(id.tag) q", "mine"),
    entry("noise", "other", "noise"),
]) {
    check("not-hidden", eid == "mine")
} else { check("not-hidden", false) }

// --- safetyStopLatched on the REAL file (read-only observation) ---
let realLatched = d.safetyStopLatched()
print("OBSERVE real-file-latched=\(realLatched) (not a pass/fail; depends on machine state)")

// --- writeControlFile latch on a TEMP file (actual source function) ---
let dir = URL(fileURLWithPath: agentTestRoot).appendingPathComponent("scratch")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
var temps: [URL] = []
@inline(__always) func tempURL() -> URL {
    let u = dir.appendingPathComponent("test-control-\(UUID().uuidString).json")
    temps.append(u)
    return u
}

let tmp = tempURL()
let sent1 = tempURL()
// Seed a safety stop the way the running app would.
let seed: [String: Any] = ["paused": false, "stop": true, "ts": Date().timeIntervalSince1970, "reason": "safety-suspend-logout"]
try? JSONSerialization.data(withJSONObject: seed).write(to: tmp)
check("latch-write", d.safetyStopLatched(at: tmp, sentinel: sent1))
d.writeControlFile(paused: false, stop: false, at: tmp, sentinel: sent1)  // queued run must not clear
check("latch-keep", d.safetyStopLatched(at: tmp, sentinel: sent1))

// plain Stop (no safety reason) on a fresh delegate + isolated sentinel is not a latch
let d2 = AppDelegate()
let tmp2 = tempURL()
let sent2 = tempURL()
d2.writeControlFile(paused: false, stop: true, at: tmp2, sentinel: sent2)
check("plain-stop-not-latched", d2.safetyStopLatched(at: tmp2, sentinel: sent2) == false)

// --- deliveryPrecheck: stale gen always; stop latch on real file ---
check("deterministic-systemui-first", AppDelegate.deliveryGuardDecision(systemUI: true,genCurrent: 1,genWanted: 2) == .systemUI)
check("deterministic-stale-gen",AppDelegate.deliveryGuardDecision(systemUI: false,genCurrent: 1,genWanted: 2) == .staleGen)
check("deterministic-current-gen",AppDelegate.deliveryGuardDecision(systemUI: false,genCurrent: 2,genWanted: 2) == nil)
// On a locked/safety-critical desktop, systemUI has intentional priority.
let expectedPrecheck: AppDelegate.DeliveryBlock = d.isSystemCriticalFrontmost() ? .systemUI : .staleGen
check("precheck-stale-gen-or-systemui-first", d.deliveryPrecheck(pid: 1, wantGen: 999_999) == expectedPrecheck)
let pre = d.deliveryPrecheck(pid: 1, wantGen: 0)
print("OBSERVE precheck pid=1 wantGen=0 → \(String(describing: pre))")
let myPid = ProcessInfo.processInfo.processIdentifier
print("OBSERVE precheck self-pid → \(String(describing: d.deliveryPrecheck(pid: pid_t(myPid), wantGen: 0)))")

// --- submitOutcome: AXConfirm only, no Return fallback ---
check("confirm-success-once", d.submitOutcome(confirmSuccess: true, systemUI: false, genCurrent: 1, genWanted: 1, stop: false) == .axConfirm)
// uncertain AXConfirm → fail, never a pid Return
check("confirm-uncertain-fail", d.submitOutcome(confirmSuccess: false, systemUI: false, genCurrent: 1, genWanted: 1, stop: false) == .fail("ax-confirm-not-success"))
// stale gen
check("confirm-fail-stale-gen", d.submitOutcome(confirmSuccess: true, systemUI: false, genCurrent: 2, genWanted: 1, stop: false) == .fail("stale-gen"))
// stop
check("confirm-fail-stop", d.submitOutcome(confirmSuccess: true, systemUI: false, genCurrent: 1, genWanted: 1, stop: true) == .fail("stop-latch"))
// system UI
check("confirm-fail-systemui", d.submitOutcome(confirmSuccess: true, systemUI: true, genCurrent: 1, genWanted: 1, stop: false) == .fail("system-ui"))

// AGENT_TEST_DIR must be required in test builds
let envSet = getenv("AGENT_TEST_DIR") != nil
print("OBSERVE AGENT_TEST_DIR set=\(envSet) (test builds refuse missing dir via agentTestDir())")

// --- duplicate consume: real ledger, then the classify stale-id analogue ---
let ledgerURL = URL(fileURLWithPath: agentTestRoot + "/.cache/test-ledger-\(UUID().uuidString).json")
let ledger = TerminalResultLedger(url: ledgerURL)
check("ledger-first-consume", ledger.consume("res-1") == true)
check("ledger-duplicate-consume", ledger.consume("res-1") == false)
check("ledger-second-id", ledger.consume("res-2") == true)
check("ledger-dup-res-2", ledger.consume("res-2") == false)

// After the matching id has been presented, a later classify of the same id
// is a stale-id reject (conceptual duplicate consume at the correlator).
let corrConsumed = Corr(identity: id, knownIDs: ["old-1", "new-1"], startLastID: "old-1", startHadSummary: true)
if case .reject(let r) = corrConsumed.classify([entry("new-1", "\(id.tag) q", "answer")]) {
    check("classify-duplicate-consume", r == "stale-id")
} else { check("classify-duplicate-consume", false) }

// --- uncertain AXConfirm is never a submit ---
check("uncertain-not-axconfirm", d.submitOutcome(confirmSuccess: false, systemUI: false, genCurrent: 1, genWanted: 1, stop: false) != .axConfirm)
check("uncertain-is-fail", d.submitOutcome(confirmSuccess: false, systemUI: false, genCurrent: 1, genWanted: 1, stop: false) == .fail("ax-confirm-not-success"))
// Even a reported-success AXConfirm at a stale generation is not a submit.
check("stale-gen-at-return", d.submitOutcome(confirmSuccess: true, systemUI: false, genCurrent: 11, genWanted: 10, stop: false) == .fail("stale-gen"))
check("stale-gen-not-axconfirm", d.submitOutcome(confirmSuccess: true, systemUI: false, genCurrent: 11, genWanted: 10, stop: false) != .axConfirm)

// --- user_clear is not honored; queued run cannot clear a safety latch ---
@inline(__always) func tempURL2() -> URL {
    let u = dir.appendingPathComponent("test-control-\(UUID().uuidString).json")
    temps.append(u)
    return u
}
let dUC = AppDelegate()
let ucCtrl = tempURL2()
let ucSent = tempURL2()
let seedUC: [String: Any] = ["paused": false, "stop": true, "ts": Date().timeIntervalSince1970, "reason": "safety-suspend-logout"]
try? JSONSerialization.data(withJSONObject: seedUC).write(to: ucCtrl)
check("user-clear-seed-latch", dUC.safetyStopLatched(at: ucCtrl, sentinel: ucSent))
// A writer (anyone) drops stop and claims user_clear. The hold must stay.
let clearObj: [String: Any] = [
    "paused": false, "stop": false, "user_clear": true,
    "ts": Date().timeIntervalSince1970, "reason": "user-clear",
]
try? JSONSerialization.data(withJSONObject: clearObj).write(to: ucCtrl)
check("user-clear-not-honored", dUC.safetyStopLatched(at: ucCtrl, sentinel: ucSent) == true)
// Queued (not-running) write with stop:false cannot lift the hold either.
dUC.writeControlFile(paused: false, stop: false, at: ucCtrl, sentinel: ucSent)
check("queued-cannot-clear", dUC.safetyStopLatched(at: ucCtrl, sentinel: ucSent) == true)
// Control file was restored to stop:true. Reason string is preserved from the
// last on-disk file (writeControlStopTruePreservingReason keeps any non-empty
// reason, including a hostile "user-clear"). The durable hold is the sentinel,
// not the reason string. Finding for lane 1: only preserve reasons containing
// "safety"; otherwise rewrite to "safety-suspend-logout".
let restoredData = try? Data(contentsOf: ucCtrl)
let restored = restoredData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
check("queued-restored-stop-true", (restored["stop"] as? Bool) == true)
print("OBSERVE restored reason=\(restored["reason"] ?? "nil") (preserving-reason may keep a hostile string; hold is the sentinel)")
check("queued-still-latched-after-hostile-reason", dUC.safetyStopLatched(at: ucCtrl, sentinel: ucSent) == true)

// --- LANE-MANUAL wiring on a FRESH delegate (prior latch tests dirty `d` and default URLs) ---
try? FileManager.default.removeItem(at: AppDelegate().skydiveControlURL)
try? FileManager.default.removeItem(at: AppDelegate().safetySentinelURL)
let dMan = AppDelegate()
check("manual-not-held-fresh", dMan.agentHeld == false)
check("manual-note-flags",
      dMan.noteDeliveryFailure(why: "ax-confirm-not-success", tagged: "[[RUN:m]] draft keep", userDraft: "draft keep", gen: 3) == true)
check("manual-flag-on", dMan.manualSubmit.flagged == true)
check("manual-draft-kept", dMan.manualSubmit.taggedDraft == "[[RUN:m]] draft keep")
check("manual-user-draft-kept", dMan.manualSubmit.userDraft == "draft keep")
check("manual-no-auto-copy", dMan.manualSubmit.copyCount == 0)
check("manual-send-manualOnly", ManualSubmit.requestRealSend(held: false, flagged: dMan.manualSubmit.flagged) == .manualOnly)
check("manual-hold-blocks-send", ManualSubmit.requestRealSend(held: true, flagged: true) == .blockedHold)

let dManHold = AppDelegate()
let manHoldSeed: [String: Any] = ["paused": false, "stop": true, "ts": Date().timeIntervalSince1970, "reason": "safety-suspend-logout"]
try? JSONSerialization.data(withJSONObject: manHoldSeed).write(to: dManHold.skydiveControlURL)
check("manual-hold-held", dManHold.agentHeld == true)
check("manual-hold-no-flag",
      dManHold.noteDeliveryFailure(why: "ax-confirm-not-success", tagged: "x", userDraft: "x", gen: 1) == false)
check("manual-hold-flag-off", dManHold.manualSubmit.flagged == false)
check("manual-other-why-not-manual",
      d.noteDeliveryFailure(why: "wrong-app", tagged: "y", userDraft: "y", gen: 1) == false)

print("====")
print("PASS=\(passes) FAIL=\(failures.count) \(failures)")
print("WORKER=LANE-MANUAL")
exit(failures.isEmpty ? 0 : 1)
