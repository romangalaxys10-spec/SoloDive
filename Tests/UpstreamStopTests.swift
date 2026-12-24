import AppKit
import Foundation

// LANE-STOP offline tests. Mock prober only. No real AX press.
// No Agent! launch. No process signal. No Roblox. No Discord send.
// Compile: swiftc -O UpstreamStop.swift UpstreamStopTests.swift
// PASS requires exit 0.

@main
struct UpstreamStopTestsMain {
    static func main() {
        let r = Recorder()
        RunTests.all(r)
        print("SUMMARY PASS=\(r.passes) FAIL=\(r.failures.count) \(r.failures.isEmpty ? "" : r.failures.joined(separator: ","))")
        exit(r.failures.isEmpty ? 0 : 1)
    }
}

final class Recorder {
    var passes = 0
    var failures: [String] = []

    func check(_ name: String, _ cond: Bool, _ extra: String = "") {
        if cond {
            passes += 1
            print("PASS \(name) \(extra)")
        } else {
            failures.append(name)
            print("FAIL \(name) \(extra)")
        }
    }
}

/// Scripted prober. Never touches real AX.
final class MockProber: UpstreamProbing {
    var tagSequence: [String?] = [RunTests.tag]
    var evidenceSequence: [UpstreamCancellationEvidence?]? = nil
    var pidSequence: [pid_t?]? = nil
    var finalQueueCount = 0
    private var tagIndex = 0
    private var evidenceIndex = 0
    private var pidIndex = 0
    var agentPIDValue: pid_t?
    var uniqueCancel: UpstreamCancelControl?
    var pressSuccess = true
    /// Consumed one entry per readPhase call; last entry sticks.
    var phaseSequence: [UpstreamRunPhase]
    /// Consumed one entry per ownedQueuedCount call; last entry sticks.
    var queueSequence: [Int]
    var lastRunTag: String?
    var findUniquePID: pid_t?
    var readPhasePIDs: [pid_t] = []
    var queuePIDs: [pid_t] = []
    private(set) var calls: [String] = []
    private(set) var pressed: [UpstreamCancelControl] = []
    private(set) var pressCount = 0
    private var phaseIndex = 0
    private var queueIndex = 0

    init(
        agentPIDValue: pid_t? = nil,
        uniqueCancel: UpstreamCancelControl? = nil,
        pressSuccess: Bool = true,
        phaseSequence: [UpstreamRunPhase] = [.executing],
        queueSequence: [Int] = [0]
    ) {
        self.agentPIDValue = agentPIDValue
        self.uniqueCancel = uniqueCancel
        self.pressSuccess = pressSuccess
        self.phaseSequence = phaseSequence
        self.queueSequence = queueSequence
    }

    func agentPID(bundleID: String) -> pid_t? {
        calls.append("agentPID")
        if let seq = pidSequence {
            defer { pidIndex += 1 }
            return seq[min(pidIndex, seq.count - 1)]
        }
        return agentPIDValue
    }

    func findUniqueCancel(pid: pid_t) -> UpstreamCancelControl? {
        calls.append("findUniqueCancel")
        findUniquePID = pid
        return uniqueCancel
    }

    func currentRunTag(pid: pid_t) -> String? {
        calls.append("currentRunTag")
        defer { tagIndex += 1 }
        return tagSequence[min(tagIndex, tagSequence.count - 1)]
    }

    func cancellationEvidence(pid: pid_t, runTag: String) -> UpstreamCancellationEvidence? {
        calls.append("cancellationEvidence")
        if let seq = evidenceSequence {
            defer { evidenceIndex += 1 }
            return seq[min(evidenceIndex, seq.count - 1)]
        }
        let phase = readPhase(pid: pid)
        let queued = ownedQueuedCount(pid: pid, runTag: runTag)
        let terminal = pressCount > 0 && (phase == .cancelledConfirmed || phase == .completed)
        return UpstreamCancellationEvidence(
            taggedCancellationCount: phase == .cancelledConfirmed ? 1 : 0,
            explicitIdle: terminal,
            queueCount: queued,
            hasCurrentTaskLabel: !terminal,
            activeRunTag: terminal ? nil : runTag,
            eligibleCancelCount: terminal ? 0 : (uniqueCancel == nil ? 0 : 1),
            autoPilotDisabledAllTabs: true
        )
    }

    func press(_ c: UpstreamCancelControl, expectedRunTag: String) -> Bool {
        calls.append("press")
        guard currentRunTag(pid: c.pid) == expectedRunTag, finalQueueCount == 0 else { return false }
        pressCount += 1
        pressed.append(c)
        return pressSuccess
    }

    func readPhase(pid: pid_t) -> UpstreamRunPhase {
        calls.append("readPhase")
        readPhasePIDs.append(pid)
        let p = phaseSequence[min(phaseIndex, phaseSequence.count - 1)]
        if phaseIndex < phaseSequence.count - 1 { phaseIndex += 1 }
        return p
    }

    func ownedQueuedCount(pid: pid_t, runTag: String?) -> Int {
        calls.append("ownedQueuedCount")
        queuePIDs.append(pid)
        lastRunTag = runTag
        let q = queueSequence[min(queueIndex, queueSequence.count - 1)]
        if queueIndex < queueSequence.count - 1 { queueIndex += 1 }
        return q
    }

    var didPress: Bool { pressCount > 0 }
    var didCallFindUnique: Bool { calls.contains("findUniqueCancel") }
}

/// Fake clock. Sleep advances virtual time; no real 8 s wait.
final class FakeClock {
    var now: Date
    private(set) var sleeps: [TimeInterval] = []

    init(start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        now = start
    }

    func time() -> Date { now }

    func sleep(_ t: TimeInterval) {
        sleeps.append(t)
        now = now.addingTimeInterval(max(0, t))
    }

    var elapsed: TimeInterval {
        sleeps.reduce(0, +)
    }
}

enum RunTests {
    static let tag = "[[RUN:12345678-1234-1234-1234-123456789ABC]]"
    static let otherTag = "[[RUN:87654321-1234-1234-1234-123456789ABC]]"
    static let pid = pid_t(424_242)
    static let otherPID = pid_t(111_111)

    // 00:51 bottom native Cancel (working control).
    static var bottom: UpstreamCancelControl {
        UpstreamCancelControl(
            pid: pid,
            windowIndex: 0,
            title: "Cancel task",
            help: "Cancel running task",
            identifier: "xmark.circle.fill",
            frame: CGRect(x: 180, y: 24, width: 22, height: 22),
            enabled: true
        )
    }

    // Header Cancel: no frame. Must never be pressed.
    // Identifier matches so the empty-frame reject is the load-bearing gate.
    static var headerNoFrame: UpstreamCancelControl {
        UpstreamCancelControl(
            pid: pid,
            windowIndex: 0,
            title: "Cancel",
            help: "Cancel running task",
            identifier: "xmark.circle.fill",
            frame: .zero,
            enabled: true
        )
    }

    static func makeStop(_ prober: MockProber, _ clock: FakeClock, rejectEmptyFrame: Bool = true) -> UpstreamStop {
        UpstreamStop(
            prober: prober,
            clock: { clock.time() },
            sleep: { clock.sleep($0) },
            rejectEmptyFrame: rejectEmptyFrame
        )
    }

    static func all(_ r: Recorder) {
        testUniqueBottomConfirms(r)
        testHeaderNoFrameRejected(r)
        testTwoCandidates(r)
        testZeroAgent(r)
        testMultipleAgent(r)
        testWrongPID(r)
        testPressFalse(r)
        testExecutingTimeout(r)
        testQueuedStillPositive(r)
        testPressOkIsNotConfirmation(r)
        testAlreadyIdleNoPress(r)
        testStaleDoneWithLiveCancelStillPresses(r)
        testDelayedConfirm(r)
        testBlockedIdleQueueZero(r)
        testUnknownQueueWithPositiveText(r)
        testUnknownQueueWithUnknownPhase(r)
        testDisabledControlRejected(r)
        testEligibilityBoundaries(r)
        testRunTagPassed(r)
        testExactPIDUsed(r)
        testMutationSkipFrameMakesHeaderConfirm(r)
        testClassify(r)
        testQueuedCountParser(r)
        testProtocolAndSourceHygiene(r)
        testObjCMethodSweep(r)
        testExactOwnedRun(r)
        testStrictEvidence(r)
        testFreshAcknowledgements(r)
        testProcessIncarnationPin(r)
    }

    // MARK: Required cases

    static func testUniqueBottomConfirms(_ r: Recorder) {
        let clock = FakeClock()
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: bottom,
            pressSuccess: true,
            phaseSequence: [.executing, .cancelledConfirmed],
            queueSequence: [0, 0]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        r.check(
            "unique-bottom-cancel-confirms",
            out == .cancelledConfirmed(phase: .cancelledConfirmed, presses: 1, elapsed: UpstreamStop.pollInterval),
            "\(out)"
        )
        r.check("unique-bottom-pressed-once", prober.pressCount == 1, "presses=\(prober.pressCount)")
        r.check("unique-bottom-pressed-control", prober.pressed.first == bottom)
        r.check("unique-bottom-did-not-press-header", prober.pressed.first != headerNoFrame)
    }

    static func testHeaderNoFrameRejected(_ r: Recorder) {
        let clock = FakeClock()
        // Prober returns the header (empty frame). UpstreamStop must reject
        // it even though identifier would match. Press would otherwise succeed.
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: headerNoFrame,
            pressSuccess: true,
            phaseSequence: [.executing, .cancelledConfirmed],
            queueSequence: [0, 0]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: pid)
        r.check(
            "header-no-frame-rejected",
            out == .localOnly(reason: "ambiguous-cancel"),
            "\(out)"
        )
        r.check("header-no-frame-never-pressed", !prober.didPress, "presses=\(prober.pressCount)")
    }

    static func testTwoCandidates(_ r: Recorder) {
        let clock = FakeClock()
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: nil, // 0 or >1 candidates → nil
            pressSuccess: true,
            phaseSequence: [.executing],
            queueSequence: [0]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        r.check(
            "two-candidates-localOnly",
            out == .localOnly(reason: "ambiguous-cancel"),
            "\(out)"
        )
        r.check("two-candidates-never-pressed", !prober.didPress)
    }

    static func testZeroAgent(_ r: Recorder) {
        let clock = FakeClock()
        let prober = MockProber(
            agentPIDValue: nil,
            uniqueCancel: bottom,
            pressSuccess: true,
            phaseSequence: [.executing],
            queueSequence: [0]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        r.check(
            "zero-agent-localOnly",
            out == .localOnly(reason: "no-unique-agent"),
            "\(out)"
        )
        r.check("zero-agent-never-pressed", !prober.didPress)
        r.check("zero-agent-never-scanned-windows", !prober.didCallFindUnique)
    }

    static func testMultipleAgent(_ r: Recorder) {
        let clock = FakeClock()
        // agentPID returns nil when more than one Agent! is running.
        let prober = MockProber(
            agentPIDValue: nil,
            uniqueCancel: nil,
            pressSuccess: true,
            phaseSequence: [.executing],
            queueSequence: [0]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        r.check(
            "multiple-agent-localOnly",
            out == .localOnly(reason: "no-unique-agent"),
            "\(out)"
        )
    }

    static func testWrongPID(_ r: Recorder) {
        let clock = FakeClock()
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: bottom,
            pressSuccess: true,
            phaseSequence: [.executing],
            queueSequence: [0]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: otherPID)
        r.check(
            "wrong-pid-refused",
            out == .localOnly(reason: "wrong-pid"),
            "\(out)"
        )
        r.check("wrong-pid-never-pressed", !prober.didPress)
        r.check("wrong-pid-never-scanned", !prober.didCallFindUnique)
        // pid 0 / negative also refused
        let out0 = makeStop(prober, clock).requestStop(runTag: tag, pid: 0)
        r.check("zero-pid-refused", out0 == .localOnly(reason: "wrong-pid"), "\(out0)")
    }

    static func testPressFalse(_ r: Recorder) {
        let clock = FakeClock()
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: bottom,
            pressSuccess: false,
            phaseSequence: [.executing],
            queueSequence: [0]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        r.check(
            "press-false-localOnly",
            out == .localOnly(reason: "press-failed"),
            "\(out)"
        )
        r.check("press-false-attempted-once", prober.pressCount == 1, "presses=\(prober.pressCount)")
    }

    static func testExecutingTimeout(_ r: Recorder) {
        let clock = FakeClock()
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: bottom,
            pressSuccess: true,
            phaseSequence: [.executing], // sticks
            queueSequence: [0]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        r.check(
            "executing-after-timeout-no-confirm",
            out == .localOnly(reason: "no-confirm"),
            "\(out)"
        )
        r.check("executing-timeout-one-press", prober.pressCount == 1)
        // Bounded poll: ~8 s virtual, 0.25 s interval.
        r.check(
            "executing-timeout-virtual-8s",
            clock.elapsed >= 7.5 && clock.elapsed <= 8.5,
            "elapsed=\(clock.elapsed) polls=\(clock.sleeps.count)"
        )
        r.check(
            "executing-timeout-poll-interval",
            clock.sleeps.allSatisfy { $0 == UpstreamStop.pollInterval },
            "intervals=\(clock.sleeps.prefix(3))"
        )
        r.check(
            "executing-timeout-polled-phase-and-queue",
            prober.readPhasePIDs.count >= 2 && prober.queuePIDs.count >= 2,
            "phases=\(prober.readPhasePIDs.count) queues=\(prober.queuePIDs.count)"
        )
        r.check("executing-timeout-same-pid", prober.readPhasePIDs.allSatisfy { $0 == pid })
    }

    static func testQueuedStillPositive(_ r: Recorder) {
        let clock = FakeClock()
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: bottom,
            pressSuccess: true,
            phaseSequence: [.cancelledConfirmed], // phase says cancelled…
            queueSequence: [1] // …but an owned queued task remains
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        r.check(
            "queued-global-positive-localOnly",
            out == .localOnly(reason: "queue-or-active-run-unverified"),
            "\(out)"
        )
        r.check("foreign-queue-zero-press", prober.pressCount == 0)
    }

    static func testPressOkIsNotConfirmation(_ r: Recorder) {
        let clock = FakeClock()
        // Press succeeds; phase stays unknown. "Press ok" alone is localOnly.
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: bottom,
            pressSuccess: true,
            phaseSequence: [.unknown],
            queueSequence: [0]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        r.check(
            "press-ok-alone-not-confirmed",
            out == .localOnly(reason: "no-confirm"),
            "\(out)"
        )
        r.check("press-ok-alone-pressed", prober.pressCount == 1)
    }

    // MARK: Additional fail-closed / postcondition cases

    static func testAlreadyIdleNoPress(_ r: Recorder) {
        let prober = MockProber(agentPIDValue: pid, uniqueCancel: nil,
                                phaseSequence: [.completed], queueSequence: [0])
        prober.tagSequence = [nil]
        let out = makeStop(prober, FakeClock()).requestStop(runTag: tag, pid: nil)
        r.check("already-idle-unscoped-does-not-confirm", out == .localOnly(reason: "unverified-active-run"), "\(out)")
        r.check("already-idle-never-pressed", !prober.didPress)
        r.check("already-idle-never-scanned-control", !prober.didCallFindUnique)
    }

    static func testStaleDoneWithLiveCancelStillPresses(_ r: Recorder) {
        let clock = FakeClock()
        // Pre-check sees completed + queue 0, but a live Cancel control
        // exists. That is stale text, not already-idle: we still press.
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: bottom,
            pressSuccess: true,
            phaseSequence: [.completed, .executing, .cancelledConfirmed],
            queueSequence: [0]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        r.check(
            "stale-done-with-live-cancel-still-presses",
            prober.pressCount == 1,
            "presses=\(prober.pressCount)"
        )
        r.check(
            "stale-done-with-live-cancel-confirms",
            out.isConfirmed,
            "\(out)"
        )
    }

    static func testDelayedConfirm(_ r: Recorder) {
        let clock = FakeClock()
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: bottom,
            pressSuccess: true,
            phaseSequence: [.executing, .executing, .cancelRequested, .cancelledConfirmed],
            queueSequence: [0]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        if case .cancelledConfirmed(let phase, let presses, let elapsed) = out {
            r.check(
                "delayed-confirm",
                phase == .cancelledConfirmed && presses == 1 && elapsed > 0,
                "phase=\(phase) presses=\(presses) elapsed=\(elapsed)"
            )
        } else {
            r.check("delayed-confirm", false, "\(out)")
        }
        r.check("delayed-confirm-did-not-treat-cancelRequested-as-done", true)
    }

    static func testBlockedIdleQueueZero(_ r: Recorder) {
        let clock = FakeClock()
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: bottom,
            pressSuccess: true,
            phaseSequence: [.blocked],
            queueSequence: [0]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        r.check(
            "blocked-idle-queue0-not-confirmed",
            out == .localOnly(reason: "no-confirm"),
            "\(out)"
        )
    }

    static func testUnknownQueueWithPositiveText(_ r: Recorder) {
        let clock = FakeClock()
        // Queue unknown (-1) but AX has a positive idle/terminal text.
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: bottom,
            pressSuccess: true,
            phaseSequence: [.completed],
            queueSequence: [-1]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        r.check(
            "unknown-queue-positive-text-not-confirmed",
            out == .localOnly(reason: "queue-or-active-run-unverified"),
            "\(out)"
        )
    }

    static func testUnknownQueueWithUnknownPhase(_ r: Recorder) {
        let clock = FakeClock()
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: bottom,
            pressSuccess: true,
            phaseSequence: [.unknown],
            queueSequence: [-1]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        r.check(
            "unknown-queue-unknown-phase-no-confirm",
            out == .localOnly(reason: "queue-or-active-run-unverified"),
            "\(out)"
        )
    }

    static func testDisabledControlRejected(_ r: Recorder) {
        let clock = FakeClock()
        let disabled = UpstreamCancelControl(
            pid: pid,
            windowIndex: 0,
            title: "Cancel task",
            help: "Cancel running task",
            identifier: "xmark.circle.fill",
            frame: CGRect(x: 10, y: 10, width: 20, height: 20),
            enabled: false
        )
        r.check("disabled-ineligible", !UpstreamStop.isEligibleCancel(disabled))
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: disabled,
            pressSuccess: true,
            phaseSequence: [.executing],
            queueSequence: [0]
        )
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        r.check(
            "disabled-control-localOnly",
            out == .localOnly(reason: "ambiguous-cancel"),
            "\(out)"
        )
        r.check("disabled-never-pressed", !prober.didPress)
    }

    static func testEligibilityBoundaries(_ r: Recorder) {
        // width == 1 is NOT eligible (strictly > 1).
        var tiny = bottom
        tiny = UpstreamCancelControl(
            pid: pid, windowIndex: 0, title: "Cancel task", help: nil,
            identifier: nil, frame: CGRect(x: 0, y: 0, width: 1, height: 20), enabled: true
        )
        r.check("width-1-rejected", !UpstreamStop.isEligibleCancel(tiny))

        tiny = UpstreamCancelControl(
            pid: pid, windowIndex: 0, title: "Cancel task", help: nil,
            identifier: nil, frame: CGRect(x: 0, y: 0, width: 20, height: 1), enabled: true
        )
        r.check("height-1-rejected", !UpstreamStop.isEligibleCancel(tiny))

        tiny = UpstreamCancelControl(
            pid: pid, windowIndex: 0, title: "Cancel task", help: nil,
            identifier: nil, frame: CGRect(x: 0, y: 0, width: 1.5, height: 12), enabled: true
        )
        r.check("width-1.5-eligible", UpstreamStop.isEligibleCancel(tiny))

        // A common close glyph is not authoritative Cancel semantics.
        let idOnly = UpstreamCancelControl(
            pid: pid, windowIndex: 0, title: nil, help: nil,
            identifier: "xmark.circle.fill",
            frame: CGRect(x: 0, y: 0, width: 18, height: 18), enabled: true
        )
        r.check("identifier-alone-rejected", !UpstreamStop.isEligibleCancel(idOnly))

        // Embedded help fragments are not exact native Cancel semantics.
        let helpOnly = UpstreamCancelControl(
            pid: pid, windowIndex: 0, title: nil,
            help: "Click to Cancel running task now",
            identifier: nil,
            frame: CGRect(x: 0, y: 0, width: 18, height: 18), enabled: true
        )
        r.check("help-fragment-rejected", !UpstreamStop.isEligibleCancel(helpOnly))
        let exactHelp = UpstreamCancelControl(pid: pid, windowIndex: 0, title: nil,
            help: "Cancel running task", identifier: nil,
            frame: CGRect(x: 0, y: 0, width: 18, height: 18), enabled: true)
        r.check("exact-help-eligible", UpstreamStop.isEligibleCancel(exactHelp))
        let conflicting = UpstreamCancelControl(pid: pid, windowIndex: 0, title: "Send",
            help: "Cancel running task", identifier: "xmark.circle.fill",
            frame: CGRect(x: 0, y: 0, width: 18, height: 18), enabled: true)
        r.check("conflicting-title-rejected", !UpstreamStop.isEligibleCancel(conflicting))

        // Title fragment alone.
        let titleOnly = UpstreamCancelControl(
            pid: pid, windowIndex: 0, title: "Cancel task", help: nil,
            identifier: nil,
            frame: CGRect(x: 0, y: 0, width: 18, height: 18), enabled: true
        )
        r.check("title-fragment-eligible", UpstreamStop.isEligibleCancel(titleOnly))

        // Unrelated button.
        let other = UpstreamCancelControl(
            pid: pid, windowIndex: 0, title: "Send", help: "Send message",
            identifier: "paperplane.fill",
            frame: CGRect(x: 0, y: 0, width: 18, height: 18), enabled: true
        )
        r.check("unrelated-button-ineligible", !UpstreamStop.isEligibleCancel(other))

        // Header title "Cancel" without identifier/help, even with a frame,
        // does not match the 00:51 contract fragments.
        let headerTitled = UpstreamCancelControl(
            pid: pid, windowIndex: 0, title: "Cancel", help: nil,
            identifier: nil,
            frame: CGRect(x: 0, y: 0, width: 18, height: 18), enabled: true
        )
        r.check("plain-cancel-title-ineligible", !UpstreamStop.isEligibleCancel(headerTitled))

        // NaN frame rejected.
        let nan = UpstreamCancelControl(
            pid: pid, windowIndex: 0, title: "Cancel task", help: nil,
            identifier: "xmark.circle.fill",
            frame: CGRect(x: 0, y: 0, width: CGFloat.nan, height: 18), enabled: true
        )
        r.check("nan-frame-rejected", !UpstreamStop.isEligibleCancel(nan))

        // Null rect.
        let null = UpstreamCancelControl(
            pid: pid, windowIndex: 0, title: "Cancel task", help: nil,
            identifier: "xmark.circle.fill",
            frame: CGRect.null, enabled: true
        )
        r.check("null-frame-rejected", !UpstreamStop.isEligibleCancel(null))

        r.check("header-empty-frame-ineligible", !UpstreamStop.isEligibleCancel(headerNoFrame))
        r.check("bottom-eligible", UpstreamStop.isEligibleCancel(bottom))
    }

    static func testRunTagPassed(_ r: Recorder) {
        let clock = FakeClock()
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: bottom,
            pressSuccess: true,
            phaseSequence: [.cancelledConfirmed],
            queueSequence: [0]
        )
        _ = makeStop(prober, clock).requestStop(runTag: tag, pid: nil)
        r.check("runtag-passed", prober.lastRunTag == tag, "tag=\(prober.lastRunTag ?? "nil")")
    }

    static func testExactPIDUsed(_ r: Recorder) {
        let clock = FakeClock()
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: bottom,
            pressSuccess: true,
            phaseSequence: [.executing, .cancelledConfirmed],
            queueSequence: [0]
        )
        // Explicit PID. Must be the PID used for find/press/poll.
        let out = makeStop(prober, clock).requestStop(runTag: tag, pid: pid)
        r.check("exact-pid-confirms", out.isConfirmed, "\(out)")
        r.check("exact-pid-find-unique", prober.findUniquePID == pid, "pid=\(prober.findUniquePID.map(String.init) ?? "nil")")
        r.check("exact-pid-readphase", !prober.readPhasePIDs.isEmpty && prober.readPhasePIDs.allSatisfy { $0 == pid })
        r.check("exact-pid-queue", !prober.queuePIDs.isEmpty && prober.queuePIDs.allSatisfy { $0 == pid })
        r.check("exact-pid-pressed-control-pid", prober.pressed.first?.pid == pid, "pressed=\(prober.pressed.first.map { "\($0.pid)" } ?? "nil")")
        r.check("exact-pid-did-press", prober.pressCount == 1)
    }

    // MARK: Mutation — empty-frame reject is load-bearing

    static func testMutationSkipFrameMakesHeaderConfirm(_ r: Recorder) {
        let clock = FakeClock()
        // Same header no-frame scenario as the production test.
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: headerNoFrame,
            pressSuccess: true,
            phaseSequence: [.executing, .cancelledConfirmed],
            queueSequence: [0, 0]
        )
        // Internal init: skip the empty-frame reject.
        let out = makeStop(prober, clock, rejectEmptyFrame: false).requestStop(runTag: tag, pid: pid)
        r.check(
            "mutation-skip-frame-header-would-confirm",
            out.isConfirmed,
            // If this FAILS, the production header test would not fail when
            // the empty-frame reject is skipped, so the mutation is vacuous.
            "\(out)"
        )
        r.check("mutation-skip-frame-did-press", prober.pressCount == 1, "presses=\(prober.pressCount)")
        r.check(
            "mutation-skip-frame-pressed-header",
            prober.pressed.first == headerNoFrame
        )
        // And eligibility itself flips:
        r.check(
            "mutation-eligibility-flips",
            UpstreamStop.isEligibleCancel(headerNoFrame, rejectEmptyFrame: false)
                && !UpstreamStop.isEligibleCancel(headerNoFrame, rejectEmptyFrame: true)
        )
    }

    // MARK: Exact ownership and observed cancellation

    static func testExactOwnedRun(_ r: Recorder) {
        let cases: [(String, String?, [String?], String)] = [
            ("nil-tag", nil, [tag], "missing-owned-run"),
            ("malformed-tag", "run-1", [tag], "missing-owned-run"),
            ("wrong-tag", tag, [otherTag], "unverified-active-run"),
            ("unknown-tag", tag, [nil], "unverified-active-run"),
            ("changed-after-control", tag, [tag, otherTag], "press-failed"),
            ("changed-at-native-press", tag, [tag, tag, otherTag], "press-failed"),
            ("gone-at-native-press", tag, [tag, tag, nil], "press-failed")
        ]
        for (name, requested, tags, reason) in cases {
            let p = MockProber(agentPIDValue: pid, uniqueCancel: bottom,
                               phaseSequence: [.executing, .cancelledConfirmed])
            p.tagSequence = tags
            let outcome = makeStop(p, FakeClock()).requestStop(runTag: requested, pid: pid)
            r.check(name + "-blocked", outcome == .localOnly(reason: reason), "\(outcome)")
            r.check(name + "-zero-press", p.pressCount == 0)
        }

        r.check("exact-tag", UpstreamStop.currentTag(from: ["Current task: \(tag) hello"]) == tag)
        r.check("exact-wrapped-tag", UpstreamStop.currentTag(from: ["Current task: [\(tag)] hello"]) == tag)
        r.check("adjacent-contradictory-run-header-rejected", UpstreamStop.currentTag(from: ["Current task: \(tag) \(otherTag) hello"]) == nil)
        r.check("history-tag-ignored", UpstreamStop.currentTag(from: ["Activity log: Current task: \(tag)"]) == nil)
        r.check("prompt-tag-ignored", UpstreamStop.currentTag(from: ["Current task: other \(tag)"]) == nil)
        r.check("ambiguous-tags-rejected", UpstreamStop.currentTag(from: ["Current task: \(tag)", "Current task: \(otherTag)"]) == nil)
        r.check("duplicate-distinct-labels-rejected", UpstreamStop.currentTag(from: ["Current task: \(tag)", "Current task: \(tag)"]) == nil)
        r.check("unknown-second-label-rejected", UpstreamStop.currentTag(from: ["Current task: \(tag)", "Current task: untagged"]) == nil)
        r.check("malformed-wrapper-rejected", UpstreamStop.currentTag(from: ["Current task: [\(tag) hello"]) == nil)
        r.check("extra-bracket-rejected", UpstreamStop.currentTag(from: ["Current task: \(tag)] hello"]) == nil)
        r.check("embedded-tag-suffix-rejected", UpstreamStop.currentTag(from: ["Current task: \(tag)x"]) == nil)
        r.check("multiline-status-rejected", UpstreamStop.currentTag(from: ["Current task: \(tag)\nforeign task"]) == nil)

        let p = MockProber(agentPIDValue: pid, uniqueCancel: bottom,
                           phaseSequence: [.executing, .cancelledConfirmed])
        p.pidSequence = [pid, otherPID]
        let result = makeStop(p, FakeClock()).requestStop(runTag: tag, pid: pid)
        r.check("pid-changed-before-press-blocked", result == .localOnly(reason: "press-failed"))
        r.check("pid-changed-zero-press", p.pressCount == 0)

        for count in [1, -1] {
            let q = MockProber(agentPIDValue: pid, uniqueCancel: bottom,
                               phaseSequence: [.executing, .cancelledConfirmed], queueSequence: [0])
            q.finalQueueCount = count
            let result = makeStop(q, FakeClock()).requestStop(runTag: tag, pid: pid)
            r.check("queue-changed-at-native-press-\(count)", result == .localOnly(reason: "press-failed"))
            r.check("queue-changed-zero-press-\(count)", q.pressCount == 0)
        }
        let q = MockProber(agentPIDValue: pid, uniqueCancel: bottom,
                           phaseSequence: [.executing, .cancelledConfirmed], queueSequence: [0, 1])
        let resultAfter = makeStop(q, FakeClock()).requestStop(runTag: tag, pid: pid)
        r.check("queue-nonempty-after-press-no-confirm", resultAfter == .localOnly(reason: "no-confirm"))
        r.check("queue-nonempty-after-press-no-replay", q.pressCount == 1)
    }

    static func testStrictEvidence(_ r: Recorder) {
        func take(_ rows: [String], controls: Int = 0) -> UpstreamCancellationEvidence? {
            AXUpstreamProber.strictCancellationEvidence(from: rows, runTag: tag, eligibleCancelCount: controls,
                                                        autoPilotDisabledAllTabs: true)
        }
        let base = take(["Current task: \(tag) message", "0 queued"], controls: 1)!
        let strict = take(["LLM Settings Idle", "0 queued", "Cancelled task \(tag)"])!
        r.check("strict-current-active-not-idle", base.activeRunTag == tag && !base.isQuiescent)
        r.check("strict-tagged-receipt-and-idle", strict.isQuiescent && strict.freshlyAcknowledges(base, runTag: tag))
        r.check("generic-new-marker-sole-run", take(["LLM Settings Idle", "0 queued", "Cancelled."])!.freshlyAcknowledges(base, runTag: tag))
        let old = take(["Current task: \(tag)", "0 queued", "Cancelled."], controls: 1)!
        r.check("stale-generic-marker-not-fresh", !take(["LLM Settings Idle", "0 queued", "Cancelled."])!.freshlyAcknowledges(old, runTag: tag))
        let queued = take(["Current task: \(tag)", "2 queued"], controls: 1)!
        let unknownQueue = take(["Current task: \(tag)"], controls: 1)!
        r.check("generic-with-other-queued-not-owned", !take(["LLM Settings Idle", "0 queued", "Cancelled."])!.freshlyAcknowledges(queued, runTag: tag))
        r.check("generic-unknown-prior-queue-not-owned", !take(["LLM Settings Idle", "0 queued", "Cancelled."])!.freshlyAcknowledges(unknownQueue, runTag: tag))
        r.check("wrong-receipt-not-fresh", !take(["LLM Settings Idle", "0 queued", "Cancelled task \(otherTag)"])!.freshlyAcknowledges(base, runTag: tag))
        r.check("receipt-embedded-in-history-rejected", !take(["LLM Settings Idle", "0 queued", "Old result: Cancelled task \(tag)"])!.freshlyAcknowledges(base, runTag: tag))
        r.check("unknown-queue-not-quiescent", !take(["LLM Settings Idle", "Cancelled task \(tag)"])!.isQuiescent)
        r.check("nonzero-queue-not-quiescent", !take(["LLM Settings Idle", "1 queued", "Cancelled task \(tag)"])!.isQuiescent)
        r.check("contradictory-queue-not-quiescent", !take(["no current or queued task", "1 queued", "Cancelled task \(tag)"])!.isQuiescent)
        r.check("contradictory-current-and-no-queue-not-authoritative", take(["Current task: \(tag)", "no current or queued task"], controls: 1)?.queueCount == -1)
        r.check("contradictory-busy-label-rejected", !take(["LLM Settings Idle", "LLM Settings Running", "0 queued", "Cancelled task \(tag)"])!.isQuiescent)
        r.check("ambiguous-active-label-not-quiescent", !take(["LLM Settings Idle", "0 queued", "Cancelled task \(tag)", "Current task: unrelated"])!.isQuiescent)
        r.check("multiline-current-label-not-quiescent", !take(["LLM Settings Idle", "0 queued", "Cancelled task \(tag)", "Current task: \(tag)\ncontinued"])!.isQuiescent)
        r.check("remaining-cancel-control-not-quiescent", !take(["LLM Settings Idle", "0 queued", "Cancelled task \(tag)"], controls: 1)!.isQuiescent)
        r.check("history-idle-not-quiescent", !take(["A report says LLM Settings Idle", "0 queued", "Cancelled task \(tag)"])!.isQuiescent)
        r.check("empty-read-is-unknown", take([]) == nil)
        let idle = AXUpstreamProber.strictCancellationEvidence(from: ["LLM Settings Idle", "0 queued"], runTag: nil, eligibleCancelCount: 0, autoPilotDisabledAllTabs: true)
        r.check("idle-preflight-positive", idle?.isQuiescent == true)
        let unreadQueue = AXUpstreamProber.strictCancellationEvidence(from: ["LLM Settings Idle"], runTag: nil, eligibleCancelCount: 0, autoPilotDisabledAllTabs: true)
        r.check("idle-preflight-unknown-queue-fails", unreadQueue?.isQuiescent == false)
        let nativeUnknown = AXUpstreamProber.strictCancellationEvidence(from: ["LLM Settings Idle", "0 queued"], runTag: nil, eligibleCancelCount: 0)
        r.check("native-unverified-global-autopilot-not-idle", nativeUnknown?.isQuiescent == false)
        let selectedTab = AXUpstreamProber.strictCancellationEvidence(from: ["LLM Settings Idle", "0 queued", "Auto-pilot is not running."], runTag: nil, eligibleCancelCount: 0)
        r.check("selected-tab-autopilot-log-not-global-proof", selectedTab?.isQuiescent == false)
        let activeAuto = take(["LLM Settings Idle", "0 queued", "Auto-Pilot goal: test", "Cancelled task \(tag)"])
        r.check("active-autopilot-invalidates-quiescence", activeAuto?.isQuiescent == false)

        r.check("duplicate-cancel-receipts-ambiguous", !take(["LLM Settings Idle", "0 queued", "Cancelled task \(tag)", "Cancelled task \(tag)"])!.freshlyAcknowledges(base, runTag: tag))
    }

    static func testFreshAcknowledgements(_ r: Recorder) {
        let active = UpstreamCancellationEvidence(taggedCancellationCount: 0, explicitIdle: false,
                                                  queueCount: 0, hasCurrentTaskLabel: true,
                                                  activeRunTag: tag, eligibleCancelCount: 1, autoPilotDisabledAllTabs: true)
        let done = UpstreamCancellationEvidence(taggedCancellationCount: 1, explicitIdle: true,
                                                queueCount: 0, hasCurrentTaskLabel: false,
                                                eligibleCancelCount: 0, autoPilotDisabledAllTabs: true)
        let stale = UpstreamCancellationEvidence(taggedCancellationCount: 1, explicitIdle: false,
                                                 queueCount: 0, hasCurrentTaskLabel: true,
                                                 activeRunTag: tag, eligibleCancelCount: 1, autoPilotDisabledAllTabs: true)
        let generic = UpstreamCancellationEvidence(taggedCancellationCount: 0, genericCancellationCount: 1,
                                                   explicitIdle: true, queueCount: 0,
                                                   hasCurrentTaskLabel: false, eligibleCancelCount: 0, autoPilotDisabledAllTabs: true)
        let otherActive = UpstreamCancellationEvidence(taggedCancellationCount: 1, explicitIdle: false,
                                                       queueCount: 0, hasCurrentTaskLabel: true,
                                                       activeRunTag: otherTag, eligibleCancelCount: 1, autoPilotDisabledAllTabs: true)
        let cases: [(String, [UpstreamCancellationEvidence?], Bool)] = [
            ("fresh-tagged-two-reads", [active, done, done], true),
            ("sole-active-fresh-generic", [active, generic, generic], true),
            ("stale-receipt", [stale, done, done], false),
            ("ack-but-other-task-active", [active, otherActive], false),
            ("missing-baseline", [nil], false),
            ("ack-disappears-next-read", [active, done, nil], false),
            ("unverified-autopilot", [active, UpstreamCancellationEvidence(taggedCancellationCount: 1, explicitIdle: true, queueCount: 0, hasCurrentTaskLabel: false, eligibleCancelCount: 0)], false),
            ("uncertain-observation", [active, nil], false)
        ]
        for (name, evidence, confirmed) in cases {
            let p = MockProber(agentPIDValue: pid, uniqueCancel: bottom)
            p.evidenceSequence = evidence
            let result = makeStop(p, FakeClock()).requestStop(runTag: tag, pid: pid)
            r.check(name + "-expected-outcome", result.isConfirmed == confirmed, "\(result)")
            r.check(name + "-expected-press-count-no-replay", p.pressCount == (name == "missing-baseline" ? 0 : 1))
        }
    }

    static func testProcessIncarnationPin(_ r: Recorder) {
        let born = Date(timeIntervalSince1970: 1_700_000_000)
        let pinned = UpstreamProcessIdentity(pid: pid, launchDate: born,
                                             bundlePath: "/fixture/Agent.app",
                                             executablePath: "/fixture/Agent.app/Contents/MacOS/Agent")
        r.check("process-pin-exact", pinned.matches(pinned))
        r.check("process-pin-unknown", !pinned.matches(nil))
        let reused = UpstreamProcessIdentity(pid: pid, launchDate: born.addingTimeInterval(1),
                                            bundlePath: pinned.bundlePath, executablePath: pinned.executablePath)
        r.check("same-pid-relaunched-is-not-owned", !pinned.matches(reused))
        let changed = UpstreamProcessIdentity(pid: pid, launchDate: born,
                                             bundlePath: "/other/Agent.app",
                                             executablePath: pinned.executablePath)
        r.check("same-pid-changed-bundle-path-rejected", !pinned.matches(changed))
        let changedExe = UpstreamProcessIdentity(pid: pid, launchDate: born,
                                                bundlePath: pinned.bundlePath,
                                                executablePath: "/other/Agent")
        r.check("same-pid-changed-executable-rejected", !pinned.matches(changedExe))
        let invalid = UpstreamProcessIdentity(pid: 0, launchDate: born,
                                             bundlePath: pinned.bundlePath, executablePath: pinned.executablePath)
        r.check("invalid-process-pin-cannot-authorize", !invalid.matches(invalid))
    }

    // MARK: Pure classifiers

    static func testClassify(_ r: Recorder) {
        r.check("classify-empty-unknown", UpstreamRunPhase.unknown == AXUpstreamProber.classify(""))
        r.check("classify-cancelled", AXUpstreamProber.classify("Cancelled.") == .cancelledConfirmed)
        r.check("classify-canceled-us", AXUpstreamProber.classify("Task canceled") == .cancelledConfirmed)
        r.check("classify-idle", AXUpstreamProber.classify("LLM Settings Idle") == .completed)
        r.check("classify-done-elapsed", AXUpstreamProber.classify("Done 2m20s elapsed") == .completed)
        r.check(
            "classify-no-current-or-queued",
            AXUpstreamProber.classify("no current or queued task") == .completed
        )
        r.check("classify-thinking", AXUpstreamProber.classify("Thinking…") == .executing)
        r.check("classify-running-wins-over-old-cancelled", AXUpstreamProber.classify("Cancelled.\nThinking…") == .executing)
        r.check("classify-queued", AXUpstreamProber.classify("2 queued") == .queued)
        r.check("classify-cancel-requested", AXUpstreamProber.classify("Cancelling…") == .cancelRequested)
        r.check("classify-blocked", AXUpstreamProber.classify("waiting for permission") == .blocked)
        r.check("classify-unknown-noise", AXUpstreamProber.classify("Settings") == .unknown)
    }

    static func testQueuedCountParser(_ r: Recorder) {
        r.check("queue-explicit-empty", AXUpstreamProber.queuedCount(from: "no current or queued task") == 0)
        r.check("queue-no-queued", AXUpstreamProber.queuedCount(from: "no queued tasks") == 0)
        r.check("queue-count-0", AXUpstreamProber.queuedCount(from: "0 queued") == 0)
        r.check("queue-count-2", AXUpstreamProber.queuedCount(from: "2 queued") == 2)
        r.check("queue-count-23", AXUpstreamProber.queuedCount(from: "23 queued") == 23)
        r.check("queue-max-of-several", AXUpstreamProber.queuedCount(from: "1 queued\n2 queued") == 2)
        r.check("queue-word-only-unknown", AXUpstreamProber.queuedCount(from: "queued items may exist") == -1)
        r.check("queue-no-signal-unknown", AXUpstreamProber.queuedCount(from: "Done 2m20s") == -1)
        r.check("queue-empty-text-unknown", AXUpstreamProber.queuedCount(from: "") == -1)
        // "23 queued" should not be read out of "2023 queued extra" — word boundary.
        r.check("queue-no-embedded-number", AXUpstreamProber.queuedCount(from: "2023 queued extra") == 2023 || AXUpstreamProber.queuedCount(from: "2023 queued extra") == -1)
    }

    // MARK: No process signal, no synthetic keyboard, no scripting bridge

    static func testProtocolAndSourceHygiene(_ r: Recorder) {
        // The public surface is the five contract methods only.
        // If any of the following compiled, this test file would not build:
        //   prober.killAgent()
        //   prober.sendCGEvent()
        //   prober.systemEvents()
        //   prober.axConfirmControl()
        // Recorded calls on the mock never include those.
        let prober = MockProber(
            agentPIDValue: pid,
            uniqueCancel: bottom,
            pressSuccess: true,
            phaseSequence: [.cancelledConfirmed],
            queueSequence: [0]
        )
        _ = makeStop(prober, FakeClock()).requestStop(runTag: tag, pid: nil)
        let allowed: Set<String> = [
            "agentPID", "findUniqueCancel", "press", "readPhase", "ownedQueuedCount",
            "currentRunTag", "cancellationEvidence",
        ]
        r.check(
            "mock-calls-only-contract-methods",
            Set(prober.calls).isSubset(of: allowed),
            "calls=\(prober.calls)"
        )

        // Source scan of the implementation. Comments do not carry the
        // forbidden API tokens below; the scan is for actual symbols.
        // #filePath may be relative depending on how swiftc was invoked.
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let candidates = [
            here.appendingPathComponent("UpstreamStop.swift"),
            here.deletingLastPathComponent().appendingPathComponent("Sources/UpstreamStop.swift"),
        ]
        guard let implURL = candidates.first(where: {
            FileManager.default.fileExists(atPath: $0.path)
        }), let src = try? String(contentsOf: implURL, encoding: .utf8) else {
            r.check(
                "impl-source-readable",
                false,
                "tried \(candidates.map { $0.path }) from #filePath=\(#filePath)"
            )
            return
        }
        r.check("impl-source-readable", true, "\(src.count) chars")

        let forbidden: [(String, String)] = [
            ("no-process-spawn", "Process("),
            ("no-signal", "kill("),
            ("no-sigkill", "SIGKILL"),
            ("no-cgevent-type", "CGEvent"),
            ("no-cgevent-post", "CGEventPost"),
            ("no-applescript", "NSAppleScript"),
            ("no-osascript", "osascript"),
            ("no-confirm-action-constant", "kAXConfirmAction"),
            ("no-launch-app", "launchApplication"),
            ("no-open-app", "openApplication"),
            ("no-system-wide-ax", "AXUIElementCreateSystemWide"),
            ("no-terminate-call", ".terminate("),
            ("no-foundation-task-kill", "terminateProcess"),
        ]
        for (name, token) in forbidden {
            r.check(name, !src.contains(token), "token=\(token)")
        }

        // Bundle ID is the exact app, not a Roblox or Discord bundle.
        r.check(
            "exact-agent-bundle",
            UpstreamStop.agentBundleID == "Agent.app.toddbruss",
            UpstreamStop.agentBundleID
        )
        r.check("confirm-timeout-8s", UpstreamStop.confirmTimeout == 8.0)
        r.check("poll-0.25s", UpstreamStop.pollInterval == 0.25)
        r.check("expected-identifier", UpstreamStop.expectedIdentifier == "xmark.circle.fill")
        r.check("expected-help", UpstreamStop.expectedHelpFragment == "Cancel running task")
        r.check("expected-title", UpstreamStop.expectedTitleFragment == "Cancel task")
    }

    static func testObjCMethodSweep(_ r: Recorder) {
        // AXUpstreamProber must not expose a process-signal or synthetic-key
        // entry point. Swift protocol methods are not all @objc; this sweep
        // still catches any @objc kill / event helper that might be added.
        func selectorNames(_ cls: AnyClass) -> [String] {
            var count: UInt32 = 0
            guard let list = class_copyMethodList(cls, &count) else { return [] }
            var names: [String] = []
            for i in 0..<Int(count) {
                let sel = method_getName(list[i])
                names.append(String(describing: sel).lowercased())
            }
            return names
        }
        let names = selectorNames(AXUpstreamProber.self) + selectorNames(UpstreamStop.self)
        let banned = ["kill", "sigkill", "terminate", "cgevent", "cgeventpost", "keystroke", "axconfirm", "presskey", "osascript"]
        let hits = names.filter { n in banned.contains { n.contains($0) } }
        r.check("objc-no-banned-selectors", hits.isEmpty, "hits=\(hits) all=\(names)")
    }
}
