import AppKit
import ApplicationServices

// LANE-MANUAL — App-local manual Agent! fallback when AXConfirm is unsupported
// or uncertain.
//
// HARD RULES (do not weaken):
// - NEVER global Return. NEVER CGEvent keyboard for submit. NEVER System Events.
// - Uncertain / unsupported AXConfirm does NOT fall back to Return.
// - A manual-submit flag is set. App-local copy is surfaced:
//   "AXConfirm unavailable. Copy the draft and paste it into Agent! yourself."
// - Draft is preserved. Real programmatic send is never performed from here.
//   The only explicit user action is Copy (existing pasteboard path) plus the
//   user pasting into Agent! themselves.
// - Pasteboard is written ONLY on explicit Copy. No automatic write on failure.
// - Safety hold still blocks any real send (and the manual Copy helper).

/// Existing pasteboard surface used by genCopy. Injectable for offline tests.
/// Signatures match NSPasteboard.clearContents / setString(_:forType:).
protocol ManualPasteboard {
    @discardableResult
    func clearContents() -> Int
    func setString(_ string: String, forType type: NSPasteboard.PasteboardType) -> Bool
}

extension NSPasteboard: ManualPasteboard {}

enum ManualSubmit: Equatable {
    /// Exact app-local copy required by the mission. Do not paraphrase.
    static let notice = "AXConfirm unavailable. Copy the draft and paste it into Agent! yourself."

    /// Delivery `why` values that mean uncertain / unsupported AXConfirm.
    /// Other blocks (system-ui, stale-gen, stop-latch, no-ax, wrong-app, …)
    /// stay ordinary delivery failures: draft preserved, no manual flag.
    static let manualWhys: Set<String> = [
        "ax-confirm-not-success",
        "ax-confirm-unsupported",
        "ax-confirm-uncertain",
    ]

    static func isManualWhy(_ why: String) -> Bool {
        manualWhys.contains(why)
    }

    /// Map AXUIElementPerformAction("AXConfirm") outcome to a delivery why.
    /// Unsupported / not implemented is still manual, never Return.
    /// confirmSuccess == false with err == .success is still uncertain → manual.
    static func confirmWhy(_ err: AXError, confirmSuccess: Bool) -> String {
        if confirmSuccess { return "" }
        switch err {
        case .actionUnsupported, .attributeUnsupported, .notImplemented:
            return "ax-confirm-unsupported"
        default:
            return "ax-confirm-not-success"
        }
    }

    enum Decision: Equatable {
        /// AXConfirm succeeded. The only automatic submit.
        case axConfirm
        /// Uncertain / unsupported AXConfirm. Enter manual. Never Return.
        case enterManual(String)
        /// Other delivery block. Draft preserved. No manual flag.
        case blocked(String)
    }

    /// Same guard priority as AppDelegate.submitOutcome.
    /// AXConfirm success is the only `.axConfirm`.
    /// Uncertain / unsupported is `.enterManual`, never a pid Return.
    static func classify(
        confirmSuccess: Bool,
        systemUI: Bool,
        genCurrent: Int,
        genWanted: Int,
        stop: Bool,
        confirmError: AXError = .success
    ) -> Decision {
        if systemUI { return .blocked("system-ui") }
        if genCurrent != genWanted { return .blocked("stale-gen") }
        if stop { return .blocked("stop-latch") }
        if confirmSuccess { return .axConfirm }
        return .enterManual(confirmWhy(confirmError, confirmSuccess: confirmSuccess))
    }

    struct State: Equatable {
        public private(set) var flagged = false
        public private(set) var taggedDraft = ""
        public private(set) var userDraft = ""
        public private(set) var gen = -1
        public private(set) var copyCount = 0
        public private(set) var lastWhy = ""

        public init() {}

        /// Enter manual mode. Does NOT write the pasteboard.
        public mutating func enter(why: String, taggedDraft: String, userDraft: String, gen: Int) {
            flagged = true
            lastWhy = why
            self.taggedDraft = taggedDraft
            self.userDraft = userDraft
            self.gen = gen
        }

        public mutating func clear() {
            self = State()
        }

        /// Only the explicit Copy path may increment this.
        public mutating func recordCopySuccess() {
            copyCount += 1
        }
    }

    /// Explicit Copy only. Exactly one clearContents + one setString per call.
    /// Failure / hold does NOT call this.
    /// Hold blocks the manual-send helper as well: we do not help a held
    /// session put an Agent! draft on the clipboard.
    @discardableResult
    static func copyDraft(_ state: inout State, to pb: ManualPasteboard, held: Bool) -> Bool {
        guard !held else { return false }
        guard state.flagged, !state.taggedDraft.isEmpty else { return false }
        _ = pb.clearContents()
        let ok = pb.setString(state.taggedDraft, forType: .string)
        if ok { state.recordCopySuccess() }
        return ok
    }

    enum SendDecision: Equatable {
        case blockedHold
        case blockedNoFlag
        /// Manual mode never program-sends. User must Copy and paste themselves.
        case manualOnly
    }

    /// Real programmatic send is never allowed from manual mode.
    /// Hold still blocks send. Explicit user action is Copy + human paste.
    static func requestRealSend(held: Bool, flagged: Bool) -> SendDecision {
        if held { return .blockedHold }
        if !flagged { return .blockedNoFlag }
        return .manualOnly
    }
}
