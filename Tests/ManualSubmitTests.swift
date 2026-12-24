import AppKit
import ApplicationServices
import Foundation

// LANE-MANUAL — Offline tests for the manual Agent! fallback.
// Compiled with -D AGENT_TEST against the ACTUAL AgentSBubble.swift + ManualSubmit.swift.
// No app launch. No Agent! dispatch. No CGEvent. No System Events. No network.
// Real clipboard is not written (SpyPasteboard). Temp AGENT_TEST_DIR only.

let manualRoot = "/tmp/agent-manual-\(UUID().uuidString)"
try FileManager.default.createDirectory(atPath: manualRoot + "/.cache", withIntermediateDirectories: true)
setenv("AGENT_TEST_DIR", manualRoot, 1)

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

// Compile-time lock: SubmitOutcome still has exactly axConfirm / fail.
// Adding .return / .returnKey / .paste / .keycode fails this file to compile.
@discardableResult
func lockSubmitOutcome(_ o: AppDelegate.SubmitOutcome) -> String {
    switch o {
    case .axConfirm: return "axConfirm"
    case .fail(let why): return "fail(\(why))"
    }
}
_ = lockSubmitOutcome(.axConfirm)
_ = lockSubmitOutcome(.fail("x"))

// Compile-time lock: ManualSubmit decisions.
@discardableResult
func lockDecision(_ d: ManualSubmit.Decision) -> String {
    switch d {
    case .axConfirm: return "axConfirm"
    case .enterManual(let why): return "enterManual(\(why))"
    case .blocked(let why): return "blocked(\(why))"
    }
}
@discardableResult
func lockSend(_ s: ManualSubmit.SendDecision) -> String {
    switch s {
    case .blockedHold: return "blockedHold"
    case .blockedNoFlag: return "blockedNoFlag"
    case .manualOnly: return "manualOnly"
    }
}
_ = lockDecision(.axConfirm)
_ = lockDecision(.enterManual("x"))
_ = lockDecision(.blocked("x"))
_ = lockSend(.blockedHold)
_ = lockSend(.blockedNoFlag)
_ = lockSend(.manualOnly)
check("enum-locks-compile", true)

// Exact mission copy.
check("notice-exact",
      ManualSubmit.notice == "AXConfirm unavailable. Copy the draft and paste it into Agent! yourself.",
      ManualSubmit.notice)

// --- classify: uncertain / unsupported AXConfirm → manual, never Return ---
check("classify-success",
      ManualSubmit.classify(confirmSuccess: true, systemUI: false, genCurrent: 1, genWanted: 1, stop: false) == .axConfirm)
check("classify-uncertain-manual",
      ManualSubmit.classify(confirmSuccess: false, systemUI: false, genCurrent: 1, genWanted: 1, stop: false)
        == .enterManual("ax-confirm-not-success"))
check("classify-uncertain-not-axconfirm",
      ManualSubmit.classify(confirmSuccess: false, systemUI: false, genCurrent: 1, genWanted: 1, stop: false) != .axConfirm)
check("classify-actionUnsupported-manual",
      ManualSubmit.classify(confirmSuccess: false, systemUI: false, genCurrent: 1, genWanted: 1, stop: false,
                            confirmError: .actionUnsupported)
        == .enterManual("ax-confirm-unsupported"))
check("classify-notImplemented-manual",
      ManualSubmit.classify(confirmSuccess: false, systemUI: false, genCurrent: 1, genWanted: 1, stop: false,
                            confirmError: .notImplemented)
        == .enterManual("ax-confirm-unsupported"))
check("classify-systemui-blocked",
      ManualSubmit.classify(confirmSuccess: true, systemUI: true, genCurrent: 1, genWanted: 1, stop: false)
        == .blocked("system-ui"))
check("classify-stale-gen-blocked",
      ManualSubmit.classify(confirmSuccess: true, systemUI: false, genCurrent: 2, genWanted: 1, stop: false)
        == .blocked("stale-gen"))
check("classify-stop-blocked",
      ManualSubmit.classify(confirmSuccess: true, systemUI: false, genCurrent: 1, genWanted: 1, stop: true)
        == .blocked("stop-latch"))
check("classify-priority-systemui",
      ManualSubmit.classify(confirmSuccess: true, systemUI: true, genCurrent: 2, genWanted: 1, stop: true)
        == .blocked("system-ui"))
check("classify-stale-not-manual",
      ManualSubmit.classify(confirmSuccess: true, systemUI: false, genCurrent: 2, genWanted: 1, stop: false) != .enterManual("stale-gen"))

// --- AppDelegate.submitOutcome contract is unchanged ---
let d = AppDelegate()
check("submitOutcome-success",
      d.submitOutcome(confirmSuccess: true, systemUI: false, genCurrent: 1, genWanted: 1, stop: false) == .axConfirm)
check("submitOutcome-uncertain-fail",
      d.submitOutcome(confirmSuccess: false, systemUI: false, genCurrent: 1, genWanted: 1, stop: false)
        == .fail("ax-confirm-not-success"))

// --- noteDeliveryFailure: uncertain → manual flag, draft kept, no copy ---
check("note-uncertain-flags",
      d.noteDeliveryFailure(why: "ax-confirm-not-success", tagged: "[[RUN:a]] hello world", userDraft: "hello world", gen: 7) == true)
check("note-flag-on", d.manualSubmit.flagged == true)
check("note-why", d.manualSubmit.lastWhy == "ax-confirm-not-success")
check("note-tagged-kept", d.manualSubmit.taggedDraft == "[[RUN:a]] hello world")
check("note-user-draft-kept", d.manualSubmit.userDraft == "hello world")
check("note-gen-kept", d.manualSubmit.gen == 7)
check("note-no-auto-copy", d.manualSubmit.copyCount == 0, "copyCount=\(d.manualSubmit.copyCount)")

// Other delivery blocks do not set the manual flag.
let d2 = AppDelegate()
check("note-systemui-not-manual",
      d2.noteDeliveryFailure(why: "system-ui", tagged: "x", userDraft: "x", gen: 1) == false)
check("note-systemui-flag-off", d2.manualSubmit.flagged == false)
check("note-stale-not-manual",
      d2.noteDeliveryFailure(why: "stale-gen", tagged: "x", userDraft: "x", gen: 1) == false)
check("note-stop-not-manual",
      d2.noteDeliveryFailure(why: "stop-latch", tagged: "x", userDraft: "x", gen: 1) == false)

// Hold still blocks the flag (and later send).
let dH = AppDelegate()
let seedH: [String: Any] = ["paused": false, "stop": true, "ts": Date().timeIntervalSince1970, "reason": "safety-suspend-logout"]
try? JSONSerialization.data(withJSONObject: seedH).write(to: dH.skydiveControlURL)
check("hold-held", dH.agentHeld == true)
check("hold-no-flag",
      dH.noteDeliveryFailure(why: "ax-confirm-not-success", tagged: "held-draft", userDraft: "held-draft", gen: 1) == false)
check("hold-flag-off", dH.manualSubmit.flagged == false)
check("hold-blocks-send", ManualSubmit.requestRealSend(held: true, flagged: true) == .blockedHold)
check("hold-blocks-send-even-unflagged",
      ManualSubmit.requestRealSend(held: true, flagged: false) == .blockedHold)

// --- explicit copy writes once; failure never writes ---
final class SpyPasteboard: ManualPasteboard {
    var clears = 0
    var writes: [String] = []
    var failNext = false
    func clearContents() -> Int { clears += 1; return 1 }
    func setString(_ string: String, forType type: NSPasteboard.PasteboardType) -> Bool {
        if failNext { return false }
        writes.append(string)
        return true
    }
}

let spy = SpyPasteboard()
var st = d.manualSubmit
check("copy-explicit-once", ManualSubmit.copyDraft(&st, to: spy, held: false) == true)
check("copy-once-clear", spy.clears == 1, "clears=\(spy.clears)")
check("copy-once-write", spy.writes.count == 1, "writes=\(spy.writes.count)")
check("copy-exact-draft", spy.writes.first == "[[RUN:a]] hello world", spy.writes.first ?? "nil")
check("copy-count-one", st.copyCount == 1, "copyCount=\(st.copyCount)")

// Second explicit Copy is another single write (still one per action).
check("copy-second-explicit", ManualSubmit.copyDraft(&st, to: spy, held: false) == true)
check("copy-second-still-once-per-action", spy.writes.count == 2 && spy.clears == 2)
check("copy-count-two", st.copyCount == 2)

// Unflagged / empty draft does not write.
var empty = ManualSubmit.State()
let spy2 = SpyPasteboard()
check("copy-unflagged-no-write", ManualSubmit.copyDraft(&empty, to: spy2, held: false) == false)
check("copy-unflagged-spy-clean", spy2.clears == 0 && spy2.writes.isEmpty)

// Hold blocks Copy of the Agent! draft (Copy is not a hold bypass).
let spy3 = SpyPasteboard()
var stHeld = st
check("copy-held-refused", ManualSubmit.copyDraft(&stHeld, to: spy3, held: true) == false)
check("copy-held-no-write", spy3.clears == 0 && spy3.writes.isEmpty)
check("copy-held-count-unchanged", stHeld.copyCount == st.copyCount)

// Real send: manual mode never program-sends; hold blocks; unflagged blocks.
check("send-manual-only", ManualSubmit.requestRealSend(held: false, flagged: true) == .manualOnly)
check("send-unflagged", ManualSubmit.requestRealSend(held: false, flagged: false) == .blockedNoFlag)
check("send-hold-wins", ManualSubmit.requestRealSend(held: true, flagged: true) == .blockedHold)

// Clear resets.
st.clear()
check("clear-resets", st == ManualSubmit.State())

// --- source locks: no Return / CGEvent / System Events in owned files ---
func readSrc(_ path: String) -> String {
    (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
}
let bubbleSrc = readSrc("Sources/Bubble/AgentSBubble.swift")
let manualSrc = readSrc("Sources/Bubble/ManualSubmit.swift")
check("src-readable-bubble", bubbleSrc.contains("deliverToAgentWindow"))
check("src-readable-manual", manualSrc.contains("ManualSubmit"))

func extract(_ src: String, marker: String, until next: [String]) -> String {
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

let deliverBody = extract(
    bubbleSrc,
    marker: "private func deliverToAgentWindow(",
    until: ["\n    func detectReadinessIssues("]
)
let submitBody = extract(
    bubbleSrc,
    marker: "func submitOutcome(",
    until: ["\n    private func deliverToAgentWindow("]
)
let noteBody = extract(
    bubbleSrc,
    marker: "func noteDeliveryFailure(",
    until: ["\n    @objc func copyManualDraft("]
)

check("extract-deliver", deliverBody.contains("deliverToAgentWindow"), "n=\(deliverBody.count)")
check("extract-submit", submitBody.contains("submitOutcome"), "n=\(submitBody.count)")
check("extract-note", noteBody.contains("noteDeliveryFailure"), "n=\(noteBody.count)")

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
func stripLineComments(_ s: String) -> String {
    s.components(separatedBy: "\n").map { line in
        if let r = line.range(of: "//") { return String(line[..<r.lowerBound]) }
        return line
    }.joined(separator: "\n")
}
let deliveryUnion = stripLineComments(
    deliverBody + "\n" + submitBody + "\n" + noteBody + "\n" + manualSrc
)
for token in forbidden {
    check("forbidden-\(token)", !deliveryUnion.contains(token))
}

// AXConfirm is still the only submit action in the delivery path.
check("deliver-one-axconfirm",
      deliverBody.components(separatedBy: "AXUIElementPerformAction").count == 2)
check("deliver-axconfirm-string", deliverBody.contains("AXConfirm"))

// Manual path does not auto-write pasteboard on failure.
check("note-no-pasteboard", !noteBody.contains("NSPasteboard"))
check("enter-no-pasteboard",
      !extract(manualSrc, marker: "public mutating func enter(", until: ["\n        public mutating func clear()"])
        .contains("Pasteboard"))
check("copydraft-uses-existing-path",
      manualSrc.contains("clearContents") && manualSrc.contains("setString"))

// submitText no longer auto-writes the clipboard on the send path.
let submitTextBody = extract(
    bubbleSrc,
    marker: "private func submitText(",
    until: ["\n    /// Text-only offline task path"]
)
check("submitText-no-auto-pb",
      !submitTextBody.contains("pb.setString(tagged"),
      "auto tagged write present")

// Notice is surfaced in the fail path.
check("fail-surfaces-notice", deliverBody.contains("ManualSubmit.notice"))

print("====")
print("PASS=\(passes) FAIL=\(failures.count) \(failures)")
print("WORKER=LANE-MANUAL")
print("manualRoot=\(manualRoot)")
exit(failures.isEmpty ? 0 : 1)
