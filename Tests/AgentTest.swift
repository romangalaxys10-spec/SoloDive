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

// --- TerminalCorrelator (actual top-level types from AgentSBubble.swift) ---
typealias Corr = TerminalCorrelator
typealias Ident = RunIdentity
typealias Entry = AgentTaskEntry

let id = Ident.make(runID: "test-run")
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
let idA = Ident.make(runID: "A")
let idB = Ident.make(runID: "B")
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
check("precheck-stale-gen", d.deliveryPrecheck(pid: 1, wantGen: 999_999) == .staleGen)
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
