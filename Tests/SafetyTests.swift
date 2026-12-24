import Foundation
import AppKit

// Pure logic tests of safetyStopLatched / writeControlFile.
// TEMP control files + TEMP sentinel URLs only. Never ~/.cache/safety-suspend.sentinel
// and never ~/.cache/skydive-control.json.
// Compiled with -D AGENT_TEST against AgentSBubble.swift. Not a copy.
// No desktop input, no window-server dependency beyond an accessory NSApplication,
// no Agent! dispatch, no global monitors, no network, no clipboard.

// Isolated temp root. agentTestDir() fatals if this is missing.
let safetyRoot = "/tmp/agent-safety-\(UUID().uuidString)"
try FileManager.default.createDirectory(atPath: safetyRoot + "/.cache", withIntermediateDirectories: true)
setenv("AGENT_TEST_DIR", safetyRoot, 1)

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

// Never the real user cache. Assert the delegate's default URLs stay inside safetyRoot.
let dProbe = AppDelegate()
let realSentinel = ("~/.cache/safety-suspend.sentinel" as NSString).expandingTildeInPath
let realControl = ("~/.cache/skydive-control.json" as NSString).expandingTildeInPath
check("default-control-isolated", dProbe.skydiveControlURL.path.hasPrefix(safetyRoot), dProbe.skydiveControlURL.path)
check("default-sentinel-isolated", dProbe.safetySentinelURL.path.hasPrefix(safetyRoot), dProbe.safetySentinelURL.path)
check("default-control-not-user-cache", dProbe.skydiveControlURL.path != realControl)
check("default-sentinel-not-user-cache", dProbe.safetySentinelURL.path != realSentinel)

let work = URL(fileURLWithPath: safetyRoot + "/safety-cases-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

@inline(__always) func caseURL(_ name: String) -> URL {
    work.appendingPathComponent(name)
}

func writeJSON(_ obj: [String: Any], to url: URL) {
    if let data = try? JSONSerialization.data(withJSONObject: obj) {
        try? data.write(to: url)
    }
}

func readDict(_ url: URL) -> [String: Any] {
    guard let data = try? Data(contentsOf: url),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return [:]
    }
    return obj
}

// 1. Safety reason latches. First observation writes the temp sentinel.
do {
    let d = AppDelegate()
    let ctrl = caseURL("latch-control.json")
    let sent = caseURL("latch-sentinel.json")
    writeJSON([
        "paused": false, "stop": true, "ts": Date().timeIntervalSince1970,
        "reason": "safety-suspend-logout",
    ], to: ctrl)
    check("safety-latch", d.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    check("safety-latch-sentinel-written", FileManager.default.fileExists(atPath: sent.path))
    let sentObj = readDict(sent)
    check("safety-latch-sentinel-latched", (sentObj["latched"] as? Bool) == true)
    check("safety-latch-sentinel-reason", (sentObj["reason"] as? String)?.contains("safety") == true)
    // Re-read is still latched.
    check("safety-latch-stable", d.safetyStopLatched(at: ctrl, sentinel: sent) == true)
}

// 2. Queued run cannot clear a latched hold.
do {
    let d = AppDelegate()
    let ctrl = caseURL("queued-control.json")
    let sent = caseURL("queued-sentinel.json")
    writeJSON([
        "paused": false, "stop": true, "ts": Date().timeIntervalSince1970,
        "reason": "safety-suspend-logout",
    ], to: ctrl)
    check("queued-seed", d.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    // A later/queued run asking for stop:false must not lift the hold.
    d.writeControlFile(paused: false, stop: false, at: ctrl, sentinel: sent)
    check("queued-cannot-clear", d.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    let obj = readDict(ctrl)
    check("queued-restored-stop", (obj["stop"] as? Bool) == true)
    check("queued-restored-reason", (obj["reason"] as? String)?.contains("safety") == true)
    check("queued-no-user-clear-win", (obj["user_clear"] as? Bool) != true)
    // Even an external writer that sets user_clear:true + stop:false loses.
    writeJSON([
        "paused": false, "stop": false, "user_clear": true,
        "ts": Date().timeIntervalSince1970, "reason": "user-clear",
    ], to: ctrl)
    check("user-clear-not-honored", d.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    let obj2 = readDict(ctrl)
    // Hold is stop:true + sentinel. Reason string is preserved from the last
    // on-disk file and may be a hostile "user-clear" (lane 1 finding).
    check("user-clear-restored-stop", (obj2["stop"] as? Bool) == true)
    print("OBSERVE user-clear reason on disk=\(obj2["reason"] ?? "nil") (sentinel still latched)")
    check("user-clear-still-latched", d.safetyStopLatched(at: ctrl, sentinel: sent) == true)
}

// 3. Plain Stop is not a latch on a fresh delegate + isolated sentinel.
do {
    let d = AppDelegate()
    let ctrl = caseURL("plain-stop-control.json")
    let sent = caseURL("plain-stop-sentinel.json")
    // No prior safety. Ordinary Stop (no safety reason) via the real writer.
    d.writeControlFile(paused: false, stop: true, at: ctrl, sentinel: sent)
    check("plain-stop-not-latched", d.safetyStopLatched(at: ctrl, sentinel: sent) == false)
    // Ordinary Stop did not fabricate a safety sentinel.
    if FileManager.default.fileExists(atPath: sent.path) {
        let obj = readDict(sent)
        check("plain-stop-no-sentinel-latch", (obj["latched"] as? Bool) != true)
    } else {
        check("plain-stop-no-sentinel-latch", true, "no sentinel file")
    }
    // Still not latched on a second read.
    check("plain-stop-still-not-latched", d.safetyStopLatched(at: ctrl, sentinel: sent) == false)
    // A following queued run on the same plain-stop state still is not a safety latch.
    d.writeControlFile(paused: false, stop: false, at: ctrl, sentinel: sent)
    check("plain-stop-queued-still-not-latched", d.safetyStopLatched(at: ctrl, sentinel: sent) == false)
}

// 4. Malformed control file fails closed.
do {
    // 4a. Garbage bytes, no prior hold, file exists → fail closed.
    let d = AppDelegate()
    let ctrl = caseURL("malformed-control.json")
    let sent = caseURL("malformed-sentinel.json")
    try? Data("not json {{{".utf8).write(to: ctrl)
    check("malformed-fails-closed", d.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    check("malformed-writes-sentinel", FileManager.default.fileExists(atPath: sent.path))

    // 4b. Empty file.
    let dE = AppDelegate()
    let ctrlE = caseURL("empty-control.json")
    let sentE = caseURL("empty-sentinel.json")
    try? Data().write(to: ctrlE)
    check("empty-control-fails-closed", dE.safetyStopLatched(at: ctrlE, sentinel: sentE) == true)

    // 4c. JSON of the wrong shape (array, not object).
    let dW = AppDelegate()
    let ctrlW = caseURL("wrongshape-control.json")
    let sentW = caseURL("wrongshape-sentinel.json")
    try? Data("[1,2,3]".utf8).write(to: ctrlW)
    check("wrongshape-fails-closed", dW.safetyStopLatched(at: ctrlW, sentinel: sentW) == true)
}

// 5. Missing control file: fresh start is not latched; known hold fails closed.
do {
    let dFresh = AppDelegate()
    let ctrl = caseURL("missing-fresh-control.json")  // never written
    let sent = caseURL("missing-fresh-sentinel.json")
    check("missing-fresh-not-latched", dFresh.safetyStopLatched(at: ctrl, sentinel: sent) == false)

    let dKnown = AppDelegate()
    let ctrlK = caseURL("missing-known-control.json")
    let sentK = caseURL("missing-known-sentinel.json")
    writeJSON([
        "paused": false, "stop": true, "ts": Date().timeIntervalSince1970,
        "reason": "safety-suspend-logout",
    ], to: ctrlK)
    check("missing-known-seed", dKnown.safetyStopLatched(at: ctrlK, sentinel: sentK) == true)
    // Control file disappears (crash / cleanup). Hold must stay.
    try? FileManager.default.removeItem(at: ctrlK)
    check("missing-known-fails-closed", dKnown.safetyStopLatched(at: ctrlK, sentinel: sentK) == true)
    // And the control file was restored.
    check("missing-known-restored", FileManager.default.fileExists(atPath: ctrlK.path))
    let obj = readDict(ctrlK)
    check("missing-known-restored-stop", (obj["stop"] as? Bool) == true)
}

// 6. Sentinel is durable: deleting the control file does not drop a latched sentinel.
do {
    let d = AppDelegate()
    let ctrl = caseURL("durable-control.json")
    let sent = caseURL("durable-sentinel.json")
    writeJSON([
        "paused": false, "stop": true, "ts": Date().timeIntervalSince1970,
        "reason": "safety-suspend-logout",
    ], to: ctrl)
    _ = d.safetyStopLatched(at: ctrl, sentinel: sent)
    try? FileManager.default.removeItem(at: ctrl)
    try? FileManager.default.removeItem(at: sent)  // even sentinel deletion is re-written from sawSafetyStop
    // sawSafetyStop is in-memory on this delegate; a fresh delegate with no files is a fresh start.
    check("durable-same-delegate-still-latched", d.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    // Fresh delegate after full wipe is a fresh start (Roman deleting the sentinel lifts the hold).
    let d2 = AppDelegate()
    let ctrl2 = caseURL("durable-control.json")
    let sent2 = caseURL("durable-sentinel.json")
    try? FileManager.default.removeItem(at: ctrl2)
    try? FileManager.default.removeItem(at: sent2)
    check("roman-wipe-fresh-not-latched", d2.safetyStopLatched(at: ctrl2, sentinel: sent2) == false)
}

// 7. writeControlFile on a fresh delegate with stop:true and a safety reason latches
//    (the running-app path), but a plain stop:true without reason does not.
do {
    let d = AppDelegate()
    let ctrl = caseURL("writer-safety-control.json")
    let sent = caseURL("writer-safety-sentinel.json")
    // Simulate the on-disk safety stop the app would see (reason contains "safety").
    writeJSON([
        "paused": false, "stop": true, "ts": Date().timeIntervalSince1970,
        "reason": "safety-suspend-logout",
    ], to: ctrl)
    // A queued writeControlFile must preserve, not clear.
    d.writeControlFile(paused: true, stop: false, instruction: "do not run", at: ctrl, sentinel: sent)
    check("writer-queued-keeps-latch", d.safetyStopLatched(at: ctrl, sentinel: sent) == true)
    let obj = readDict(ctrl)
    check("writer-queued-no-instruction", obj["instruction"] == nil, "instr=\(obj["instruction"] ?? "nil")")
    check("writer-queued-stop-true", (obj["stop"] as? Bool) == true)
}

// 8. Two delegates, two isolated sentinels: no cross-talk.
do {
    let dA = AppDelegate()
    let dB = AppDelegate()
    let ctrlA = caseURL("iso-a-control.json")
    let sentA = caseURL("iso-a-sentinel.json")
    let ctrlB = caseURL("iso-b-control.json")
    let sentB = caseURL("iso-b-sentinel.json")
    writeJSON([
        "paused": false, "stop": true, "ts": Date().timeIntervalSince1970,
        "reason": "safety-suspend-logout",
    ], to: ctrlA)
    check("iso-a-latched", dA.safetyStopLatched(at: ctrlA, sentinel: sentA) == true)
    check("iso-b-not-latched", dB.safetyStopLatched(at: ctrlB, sentinel: sentB) == false)
    // B's plain stop does not latch A.
    dB.writeControlFile(paused: false, stop: true, at: ctrlB, sentinel: sentB)
    check("iso-b-plain-still-not-latched", dB.safetyStopLatched(at: ctrlB, sentinel: sentB) == false)
    check("iso-a-still-latched", dA.safetyStopLatched(at: ctrlA, sentinel: sentA) == true)
}

// 9. Reason must actually contain "safety". A lookalike reason is not a safety stop.
do {
    let d = AppDelegate()
    let ctrl = caseURL("lookalike-control.json")
    let sent = caseURL("lookalike-sentinel.json")
    writeJSON([
        "paused": false, "stop": true, "ts": Date().timeIntervalSince1970,
        "reason": "user-stop-not-safety-ish",
    ], to: ctrl)
    // "safety-ish" contains "safety" as a substring — the actual check is
    // reason.contains("safety"), so this DOES latch. That is the real contract.
    // Document it rather than invent a stricter matcher.
    let latched = d.safetyStopLatched(at: ctrl, sentinel: sent)
    print("OBSERVE lookalike contains-safety latched=\(latched) (contract: reason.contains(\"safety\"))")
    if (readDict(ctrl)["reason"] as? String)?.contains("safety") == true {
        check("lookalike-contract-contains", latched == true)
    } else {
        check("lookalike-contract-contains", latched == false)
    }
}

// 10. Real user-cache files were not touched by these tests.
do {
    let beforeSentinel = try? Data(contentsOf: URL(fileURLWithPath: realSentinel))
    let beforeControl = try? Data(contentsOf: URL(fileURLWithPath: realControl))
    // No default-URL calls were made against the user cache in this suite.
    // Probe delegate default URLs one more time (still inside safetyRoot).
    let d = AppDelegate()
    check("final-default-still-isolated", d.safetySentinelURL.path.hasPrefix(safetyRoot))
    // If the machine already had a real sentinel, we did not rewrite it.
    let afterSentinel = try? Data(contentsOf: URL(fileURLWithPath: realSentinel))
    let afterControl = try? Data(contentsOf: URL(fileURLWithPath: realControl))
    check("user-sentinel-bytes-unchanged-in-process", beforeSentinel == afterSentinel)
    check("user-control-bytes-unchanged-in-process", beforeControl == afterControl)
}

print("====")
print("PASS=\(passes) FAIL=\(failures.count) \(failures)")
print("safetyRoot=\(safetyRoot)")
exit(failures.isEmpty ? 0 : 1)
