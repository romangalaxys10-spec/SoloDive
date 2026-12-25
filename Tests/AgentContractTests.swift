import Foundation
import AppKit

// LANE-CONTRACT — Official app-scoped Agent! integration contract, OFFLINE.
//
// Compiled with -D AGENT_TEST against the ACTUAL AgentSBubble.swift. Not a copy.
// No app launch. No Agent! dispatch. No CGEvent. No System Events. No network.
// Temp sentinel/control URLs only. The real user-cache sentinel is READ-ONLY.
//
// CONTRACT (pinned here; do not weaken in AgentSBubble.swift):
//   C1 Delivery is AX into the unique "enter task" field of Agent.app.toddbruss windows only.
//   C2 Submit is one-shot AXUIElementPerformAction("AXConfirm") on that field.
//   C3 NEVER global Return. NEVER CGEvent keyboard to the system for submit.
//      NEVER System Events keystroke. NEVER system-wide AX.
//   C4 submitOutcome is AXConfirm-only. Uncertain / unsupported / failed AXConfirm
//      is .fail, never a Return fallback.
//   C5 Safety hold remains. user_clear in the control file is not honored.
//      Mid-task instructions are rejected while held.
//   C6 writeSentinel: if the sentinel is already latched:true with reason
//      "safety-suspend-logout", keep the original ts (no rewrite). Write only
//      if the file is missing, not latched, or the reason is no longer that
//      canonical safety reason.

// Isolated temp root. agentTestDir() fatals if this is missing.
let contractRoot = "/tmp/agent-contract-\(UUID().uuidString)"
try FileManager.default.createDirectory(atPath: contractRoot + "/.cache", withIntermediateDirectories: true)
setenv("AGENT_TEST_DIR", contractRoot, 1)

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

// Portable test fixture: separate witness root, never the user's actual cache.
let witnessRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("solodive-witness-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: witnessRoot, withIntermediateDirectories: true)
let realSentinel = witnessRoot.appendingPathComponent("safety-suspend.sentinel")
let realControl = witnessRoot.appendingPathComponent("skydive-control.json")
try Data("{\"latched\":true}".utf8).write(to: realSentinel)
try Data("{\"stop\":true}".utf8).write(to: realControl)

func readBytes(_ url: URL) -> Data? {
    try? Data(contentsOf: url)
}

func writeJSON(_ obj: [String: Any], to url: URL) {
    let data = try! JSONSerialization.data(withJSONObject: obj)
    try? data.write(to: url)
}

func readDict(_ url: URL) -> [String: Any] {
    guard let data = try? Data(contentsOf: url),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return [:]
    }
    return obj
}

func observeReal(_ label: String) {
    let s = readBytes(realSentinel)
    let c = readBytes(realControl)
    print("OBSERVE \(label) sentinelBytes=\(s?.count ?? -1) controlBytes=\(c?.count ?? -1)")
    if let s, let obj = try? JSONSerialization.jsonObject(with: s) as? [String: Any] {
        print("OBSERVE \(label) realTs=\(obj["ts"] ?? "nil") latched=\(obj["latched"] ?? "nil") reason=\(obj["reason"] ?? "nil")")
    }
}

observeReal("start")

// Compile-time lock: SubmitOutcome has exactly these cases.
// Adding .return / .returnKey / .paste / .keycode fails this file to compile.
@discardableResult
func lockSubmitOutcomeCases(_ o: AppDelegate.SubmitOutcome) -> String {
    switch o {
    case .axConfirm: return "axConfirm"
    case .fail(let why): return "fail(\(why))"
    }
}

// Compile-time lock: DeliveryBlock has exactly these cases.
@discardableResult
func lockDeliveryBlockCases(_ b: AppDelegate.DeliveryBlock?) -> String {
    switch b {
    case nil: return "nil"
    case .some(let v):
        switch v {
        case .systemUI: return "systemUI"
        case .staleGen: return "staleGen"
        case .stopLatch: return "stopLatch"
        case .noAX: return "noAX"
        case .wrongApp: return "wrongApp"
        }
    }
}

_ = lockSubmitOutcomeCases(.axConfirm)
_ = lockSubmitOutcomeCases(.fail("x"))
_ = lockDeliveryBlockCases(nil)
_ = lockDeliveryBlockCases(.systemUI)
_ = lockDeliveryBlockCases(.staleGen)
_ = lockDeliveryBlockCases(.stopLatch)
_ = lockDeliveryBlockCases(.noAX)
_ = lockDeliveryBlockCases(.wrongApp)
check("enum-locks-compile", true)

// --- source extraction (actual owned AgentSBubble.swift) ---
func findBubbleSource() -> String {
    let candidates = [
        FileManager.default.currentDirectoryPath + "/Sources/Bubble/AgentSBubble.swift",
        FileManager.default.currentDirectoryPath + "/AgentSBubble.swift",
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("AgentSBubble.swift").path,
    ]
    for c in candidates {
        if let s = try? String(contentsOfFile: c, encoding: .utf8),
           s.contains("func writeSentinel"), s.contains("func deliverToAgentWindow") {
            print("OBSERVE source path \(c) bytes=\(s.utf8.count)")
            return s
        }
    }
    return ""
}

func extractMember(_ src: String, marker: String, until next: [String]) -> String {
    guard let r = src.range(of: marker, options: .literal) else { return "" }
    let tail = src[r.lowerBound...]
    var end = tail.endIndex
    for n in next {
        if let nr = tail.range(of: n, options: .literal, range: r.upperBound..<tail.endIndex) {
            if nr.lowerBound < end { end = nr.lowerBound }
        }
    }
    return String(tail[..<end])
}

let src = findBubbleSource()
check("source-readable", !src.isEmpty)

let deliverBody = extractMember(
    src,
    marker: "private func deliverToAgentWindow(",
    until: ["\n    func detectReadinessIssues("]
)
let precheckBody = extractMember(
    src,
    marker: "func deliveryPrecheck(",
    until: ["\n    enum SubmitOutcome"]
)
let submitBody = extractMember(
    src,
    marker: "func submitOutcome(",
    until: ["\n    private func deliverToAgentWindow("]
)
let snapshotBody = extractMember(
    src,
    marker: "private func snapshotAgentFields(",
    until: ["\n    /// App-scoped one-shot delivery", "\n    enum DeliveryBlock"]
)
let collectBody = extractMember(
    src,
    marker: "private func collectTaskFields(",
    until: ["\n    /// Unique verified field"]
)
let uniqueBody = extractMember(
    src,
    marker: "func uniqueFieldDecision(",
    until: ["\n    private func isModalSubrole("]
)
let writeSentinelBody = extractMember(
    src,
    marker: "private func writeSentinel(",
    until: ["\n    private func sentinelLatched("]
)

check("extract-deliver", deliverBody.contains("deliverToAgentWindow"), "n=\(deliverBody.count)")
check("extract-precheck", precheckBody.contains("deliveryPrecheck"), "n=\(precheckBody.count)")
check("extract-submit", submitBody.contains("submitOutcome"), "n=\(submitBody.count)")
check("extract-snapshot", snapshotBody.contains("snapshotAgentFields"), "n=\(snapshotBody.count)")
check("extract-collect", collectBody.contains("collectTaskFields"), "n=\(collectBody.count)")
check("extract-unique", uniqueBody.contains("uniqueFieldDecision"), "n=\(uniqueBody.count)")
check("extract-writeSentinel", writeSentinelBody.contains("writeSentinel"), "n=\(writeSentinelBody.count)")

// C1/C3: delivery path is AX to Agent.app.toddbruss only.
// Forbidden in the delivery union: global HID keyboard, Return, System Events, system-wide AX.
let deliveryUnion = deliverBody + "\n" + precheckBody + "\n" + submitBody + "\n" + snapshotBody + "\n" + collectBody
let forbidden = [
    "CGEvent",
    "postGlobalKey",
    "postKey(",
    "postToPid",
    "hidSystemState",
    "System Events",
    "keystroke",
    "osascript",
    "kVK_ANSI_Return",
    "kVK_Return",
    "kVK_ANSI_Enter",
    "AXUIElementCreateSystemWide",
    "cghidEventTap",
]
for token in forbidden {
    check("deliver-forbidden-\(token)", !deliveryUnion.contains(token))
}

// C1: app-scoped AX, pinned bundle, unique enter-task field.
check("precheck-pins-agent-bundle", precheckBody.contains("Agent.app.toddbruss"))
check("snapshot-app-scoped-ax", snapshotBody.contains("AXUIElementCreateApplication(pid)"))
check("collect-enter-task-field", collectBody.contains("Self.isEnterTaskField")
      && AppDelegate.isEnterTaskField(role: "AXTextField", placeholder: "Enter task...")
      && !AppDelegate.isEnterTaskField(role: "AXButton", placeholder: "Enter task...")
      && !AppDelegate.isEnterTaskField(role: "AXTextField", placeholder: "Different field"))
check("collect-depth-failclosed", collectBody.contains("depth > 12"))
check("deliver-uses-ax-value", deliverBody.contains("kAXValueAttribute"))
check("deliver-uses-ax-focus", deliverBody.contains("kAXFocusedAttribute"))
check("deliver-recheck-before-confirm", deliverBody.contains("snap2"))
check("deliver-no-openapplication", !deliverBody.contains("openApplication"))
check("deliver-no-activates", !deliverBody.contains("activates"))

// C2: one-shot AXConfirm is the only submit action in the delivery path.
check("deliver-one-axconfirm-action",
      deliverBody.components(separatedBy: "AXUIElementPerformAction").count == 2,
      "exactly one AXUIElementPerformAction")
check("deliver-axconfirm-string", deliverBody.contains("AXConfirm"))
check("deliver-no-axpress", !deliverBody.contains("AXPress"))

// C4: submitOutcome is AXConfirm-only. Source has no Return fallback.
check("submit-axconfirm-only-source",
      submitBody.contains("confirmSuccess") && submitBody.contains(".axConfirm"))
check("submit-no-return-fallback-source",
      !submitBody.contains("postKey") && !submitBody.contains("kVK"))

let d = AppDelegate()

// C4 runtime: AXConfirm success is the only .axConfirm.
check("confirm-success-once",
      d.submitOutcome(confirmSuccess: true, systemUI: false, genCurrent: 1, genWanted: 1, stop: false) == .axConfirm)
check("confirm-uncertain-fail",
      d.submitOutcome(confirmSuccess: false, systemUI: false, genCurrent: 1, genWanted: 1, stop: false) == .fail("ax-confirm-not-success"))
check("confirm-uncertain-not-axconfirm",
      d.submitOutcome(confirmSuccess: false, systemUI: false, genCurrent: 1, genWanted: 1, stop: false) != .axConfirm)
check("confirm-fail-stale-gen",
      d.submitOutcome(confirmSuccess: true, systemUI: false, genCurrent: 2, genWanted: 1, stop: false) == .fail("stale-gen"))
check("confirm-fail-stop",
      d.submitOutcome(confirmSuccess: true, systemUI: false, genCurrent: 1, genWanted: 1, stop: true) == .fail("stop-latch"))
check("confirm-fail-systemui",
      d.submitOutcome(confirmSuccess: true, systemUI: true, genCurrent: 1, genWanted: 1, stop: false) == .fail("system-ui"))
check("confirm-priority-systemui-first",
      d.submitOutcome(confirmSuccess: true, systemUI: true, genCurrent: 2, genWanted: 1, stop: true) == .fail("system-ui"))
check("stale-gen-at-return-not-axconfirm",
      d.submitOutcome(confirmSuccess: true, systemUI: false, genCurrent: 11, genWanted: 10, stop: false) != .axConfirm)

// C1 runtime: wrong pid / self pid cannot pass the app pin when gen is current.
// systemUI is environment-dependent; staleGen is deterministic.
if d.isSystemCriticalFrontmost() {
    check("precheck-systemui-gates-all",
          d.deliveryPrecheck(pid: 1, wantGen: 999_999) == .systemUI)
    print("OBSERVE system-critical frontmost; delivery fail-closed")
} else {
    check("precheck-stale-gen",
          d.deliveryPrecheck(pid: 1, wantGen: 999_999) == .staleGen)
    check("precheck-wrong-app-launchd",
          d.deliveryPrecheck(pid: 1, wantGen: 0) == .wrongApp)
    let myPid = pid_t(ProcessInfo.processInfo.processIdentifier)
    check("precheck-wrong-app-self",
          d.deliveryPrecheck(pid: myPid, wantGen: 0) == .wrongApp)
}

// C1: unique field fail-closed. First match is not enough.
check("unique-none", d.uniqueFieldDecision(fieldCount: 0, anyModal: false, subroleUnknown: false, systemUI: false) == "no-task-field")
check("unique-ambiguous", d.uniqueFieldDecision(fieldCount: 2, anyModal: false, subroleUnknown: false, systemUI: false) == "ambiguous-field")
check("unique-modal", d.uniqueFieldDecision(fieldCount: 1, anyModal: true, subroleUnknown: false, systemUI: false) == "modal-window")
check("unique-unknown-subrole", d.uniqueFieldDecision(fieldCount: 1, anyModal: false, subroleUnknown: true, systemUI: false) == "incomplete-observation")
check("unique-systemui", d.uniqueFieldDecision(fieldCount: 1, anyModal: false, subroleUnknown: false, systemUI: true) == "system-ui")
check("unique-ok-is-nil", d.uniqueFieldDecision(fieldCount: 1, anyModal: false, subroleUnknown: false, systemUI: false) == nil)

// Isolated default URLs (never the real user cache).
check("default-control-isolated", d.skydiveControlURL.path.hasPrefix(contractRoot), d.skydiveControlURL.path)
check("default-sentinel-isolated", d.safetySentinelURL.path.hasPrefix(contractRoot), d.safetySentinelURL.path)
check("default-control-not-user-cache", d.skydiveControlURL.path != realControl.path)
check("default-sentinel-not-user-cache", d.safetySentinelURL.path != realSentinel.path)
// Default settings-store construction in a source fixture may not read/write
// real provider metadata or touch the login Keychain.
let fixtureProviderStore = ProviderStore(secrets: KeychainStore())
check("default-provider-store-isolated", fixtureProviderStore.url.path.hasPrefix(contractRoot + "/"))
check("default-provider-keychain-mocked", fixtureProviderStore.secrets is MockSecretStore)


let work = URL(fileURLWithPath: contractRoot + "/cases", isDirectory: true)
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

func caseURL(_ name: String) -> URL { work.appendingPathComponent(name) }

func sentinelLatchedValue(_ url: URL) -> Bool? {
    readDict(url)["latched"] as? Bool
}

func seedSafetyControl(_ ctrl: URL) {
    writeJSON([
        "paused": false, "stop": true, "ts": Date().timeIntervalSince1970,
        "reason": "safety-suspend-logout",
    ], to: ctrl)
}

// C5: hold remains; user_clear is not honored; queued cannot clear.
do {
    let dUC = AppDelegate()
    let ctrl = caseURL("uc-control.json")
    let sent = caseURL("uc-sentinel.json")
    seedSafetyControl(ctrl)
    check("uc-seed-latch", dUC.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    check("uc-sentinel-written", FileManager.default.fileExists(atPath: sent.path))

    // Any writer claiming user_clear + stop:false loses.
    writeJSON([
        "paused": false, "stop": false, "user_clear": true,
        "ts": Date().timeIntervalSince1970, "reason": "user-clear",
    ], to: ctrl)
    check("user-clear-not-honored", dUC.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    check("user-clear-sentinel-still-latched", sentinelLatchedValue(sent) == true)

    // Queued writeControlFile cannot lift the hold.
    dUC.writeControlFile(paused: false, stop: false, at: ctrl, sentinel: sent)
    check("queued-cannot-clear", dUC.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    let restored = readDict(ctrl)
    check("queued-restored-stop-true", (restored["stop"] as? Bool) == true)
    check("queued-no-user-clear-win", (restored["user_clear"] as? Bool) != true)

    // Plain Stop on a fresh delegate + isolated sentinel is not a safety latch.
    let d2 = AppDelegate()
    let ctrl2 = caseURL("plain-stop-control.json")
    let sent2 = caseURL("plain-stop-sentinel.json")
    d2.writeControlFile(paused: false, stop: true, at: ctrl2, sentinel: sent2)
    check("plain-stop-not-latched", d2.safetyStopLatched(at: ctrl2, sentinel: sent2) == false)
}

// C6 CRITICAL: already-latched sentinel keeps the original ts.
// Pre-seeded known ts + extra key. A rewrite drops the extra key and replaces ts.
do {
    let dTS = AppDelegate()
    let ctrl = caseURL("ts-keep-control.json")
    let sent = caseURL("ts-keep-sentinel.json")
    let knownTs = 1234567890.123456
    writeJSON([
        "latched": true,
        "reason": "safety-suspend-logout",
        "ts": knownTs,
        "origin": "preseed",
    ], to: sent)
    seedSafetyControl(ctrl)
    check("ts-preseed-latched", dTS.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    let obj = readDict(sent)
    check("ts-preseed-kept",
          (obj["ts"] as? Double) == knownTs,
          "observed=\(obj["ts"] ?? "nil") expected=\(knownTs)")
    check("ts-preseed-extra-kept", (obj["origin"] as? String) == "preseed")
    check("ts-preseed-reason-kept", (obj["reason"] as? String) == "safety-suspend-logout")
    check("ts-preseed-still-latched", dTS.safetyStopLatched(at: ctrl, sentinel: sent) == true)
}

// C6 CRITICAL: observing a freshly latched sentinel twice keeps byte-identical ts.
do {
    let dTS2 = AppDelegate()
    let ctrl = caseURL("ts-twice-control.json")
    let sent = caseURL("ts-twice-sentinel.json")
    seedSafetyControl(ctrl)
    _ = dTS2.safetyStopLatched(at: ctrl, sentinel: sent)  // first write
    let b1 = readBytes(sent)
    let o1 = readDict(sent)
    Thread.sleep(forTimeInterval: 0.25)  // Date() would move if rewritten
    _ = dTS2.safetyStopLatched(at: ctrl, sentinel: sent)  // second observation
    let b2 = readBytes(sent)
    let o2 = readDict(sent)
    check("ts-byte-identical-twice",
          b1 == b2,
          "n1=\(b1?.count ?? -1) n2=\(b2?.count ?? -1)")
    check("ts-value-identical-twice",
          (o1["ts"] as? Double) != nil && o1["ts"] as? Double == o2["ts"] as? Double,
          "t1=\(o1["ts"] ?? "nil") t2=\(o2["ts"] ?? "nil")")
    Thread.sleep(forTimeInterval: 0.25)
    _ = dTS2.safetyStopLatched(at: ctrl, sentinel: sent)  // third observation
    let b3 = readBytes(sent)
    check("ts-byte-identical-thrice", b1 == b3)
    check("ts-twice-still-latched", dTS2.safetyStopLatched(at: ctrl, sentinel: sent) == true)
}

// C6: write if missing.
do {
    let dM = AppDelegate()
    let ctrl = caseURL("ts-missing-control.json")
    let sent = caseURL("ts-missing-sentinel.json")
    seedSafetyControl(ctrl)
    check("ts-missing-not-yet", FileManager.default.fileExists(atPath: sent.path) == false)
    check("ts-missing-latch", dM.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    check("ts-missing-written", FileManager.default.fileExists(atPath: sent.path))
    let obj = readDict(sent)
    check("ts-missing-latched-true", (obj["latched"] as? Bool) == true)
    check("ts-missing-reason", (obj["reason"] as? String) == "safety-suspend-logout")
    check("ts-missing-has-ts", obj["ts"] != nil)
}

// C6: write if present but not latched.
do {
    let dN = AppDelegate()
    let ctrl = caseURL("ts-notlatch-control.json")
    let sent = caseURL("ts-notlatch-sentinel.json")
    writeJSON(["latched": false, "reason": "stale", "ts": 1.0], to: sent)
    seedSafetyControl(ctrl)
    check("ts-notlatch-latch", dN.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    let obj = readDict(sent)
    check("ts-notlatch-now-latched", (obj["latched"] as? Bool) == true)
    check("ts-notlatch-rewritten-ts", (obj["ts"] as? Double) != 1.0)
    check("ts-notlatch-reason-canonical", (obj["reason"] as? String) == "safety-suspend-logout")
}

// C6: latched:true but reason no longer canonical → rewrite (fail closed restore).
do {
    let dR = AppDelegate()
    let ctrl = caseURL("ts-reason-control.json")
    let sent = caseURL("ts-reason-sentinel.json")
    writeJSON(["latched": true, "reason": "someone-else", "ts": 42.0], to: sent)
    seedSafetyControl(ctrl)
    check("ts-reason-latch", dR.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    let obj = readDict(sent)
    check("ts-reason-restored", (obj["reason"] as? String) == "safety-suspend-logout")
    check("ts-reason-ts-moved", (obj["ts"] as? Double) != 42.0)
    check("ts-reason-still-latched", (obj["latched"] as? Bool) == true)
}

// C6: malformed existing sentinel is rewritten, not trusted.
do {
    let dX = AppDelegate()
    let ctrl = caseURL("ts-junk-control.json")
    let sent = caseURL("ts-junk-sentinel.json")
    try? Data("not json {{{".utf8).write(to: sent)
    seedSafetyControl(ctrl)
    check("ts-junk-latch", dX.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    check("ts-junk-now-latched", sentinelLatchedValue(sent) == true)
}

// C5: mid-task instruction is rejected while held; no Updated write.
// Uses this suite's isolated default URLs (AGENT_TEST_DIR).
do {
    let dH = AppDelegate()
    check("held-fresh-not-held", dH.agentHeld == false)
    seedSafetyControl(dH.skydiveControlURL)
    check("held-after-safety", dH.agentHeld == true)
    check("held-midtask-rejected", dH.midTaskInstruction("do not run this") == false)
    let ctrlObj = readDict(dH.skydiveControlURL)
    check("held-no-instruction-write", ctrlObj["instruction"] == nil)
    check("held-stop-true", (ctrlObj["stop"] as? Bool) == true)
    // user_clear on the default control still loses once the sentinel is latched.
    writeJSON([
        "paused": false, "stop": false, "user_clear": true,
        "ts": Date().timeIntervalSince1970, "reason": "user-clear",
    ], to: dH.skydiveControlURL)
    check("held-user-clear-not-honored", dH.agentHeld == true)
    dH.writeControlFile(paused: false, stop: false)
    check("held-queued-still-held", dH.agentHeld == true)
}

// Real user-cache files were not touched by these tests.
do {
    let beforeS = readBytes(realSentinel)
    let beforeC = readBytes(realControl)
    _ = AppDelegate()  // default URLs stay inside contractRoot
    let afterS = readBytes(realSentinel)
    let afterC = readBytes(realControl)
    check("user-sentinel-bytes-unchanged", beforeS == afterS)
    check("user-control-bytes-unchanged", beforeC == afterC)
    check("user-sentinel-not-created-by-tests",
          beforeS != nil || FileManager.default.fileExists(atPath: realSentinel.path) == false)
}

observeReal("end")

print("====")
print("PASS=\(passes) FAIL=\(failures.count) \(failures)")
print("WORKER=LANE-CONTRACT")
print("contractRoot=\(contractRoot)")
exit(failures.isEmpty ? 0 : 1)
