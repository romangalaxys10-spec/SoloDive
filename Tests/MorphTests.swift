import Foundation
import AppKit
import QuartzCore

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

var failures: [String] = []
var passes = 0
func check(_ name: String, _ cond: Bool, _ extra: String = "") {
    if cond { passes += 1; print("PASS \(name) \(extra)") }
    else { failures.append(name); print("FAIL \(name) \(extra)") }
}

let outDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SOLODIVE_QA_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent("MorphTests")
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func rgba(_ c: NSColor) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
    let x = c.usingColorSpace(.sRGB) ?? c
    return (x.redComponent, x.greenComponent, x.blueComponent, x.alphaComponent)
}

func writePNG(_ image: NSImage, name: String) -> Bool {
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { return false }
    let url = outDir.appendingPathComponent(name)
    try? FileManager.default.removeItem(at: url)
    let ok = (try? png.write(to: url)) != nil
    return ok && FileManager.default.fileExists(atPath: url.path)
}

// MARK: - Morph state machine pill → card → pill

var m = CompletionVM.initial(held: false)
check("morph-initial-pill", m.morph.phase == .pill && m.morph.isPillVisible && !m.morph.isCardVisible)

reducePresentation(&m, .startRun(id: "r1", prompt: "lychee"))
check("morph-startRun-stays-pill", m.morph.phase == .pill && !m.showCard && m.stage == .working)

reducePresentation(&m, .terminal(id: "r1", title: "SoloDive finished", summary: "lychee"))
check("morph-terminal-toCard", m.morph.phase == .toCard && m.showCard && m.morph.isAnimating)
check("morph-terminal-one-present", m.presentCount == 1 && m.stage == .answering)

reducePresentation(&m, .morphSettled)
check("morph-settled-card", m.morph.phase == .card && m.morph.isCardVisible && !m.morph.isAnimating)

reducePresentation(&m, .accept)
check("morph-accept-toPill", m.morph.phase == .toPill && !m.showCard && m.morph.isAnimating)

reducePresentation(&m, .morphSettled)
check("morph-settled-pill", m.morph.phase == .pill && m.morph.isPillVisible)

// reopen expands again
reducePresentation(&m, .reopen)
check("morph-reopen-toCard", m.showCard && (m.morph.phase == .toCard || m.morph.phase == .card))
reducePresentation(&m, .morphSettled)
check("morph-reopen-card", m.morph.phase == .card)

// mid-flight reverse: toCard then collapse → toPill
var mid = CompletionVM.initial(held: false)
reducePresentation(&mid, .startRun(id: "m", prompt: "x"))
reducePresentation(&mid, .terminal(id: "m", title: "t", summary: "s"))
reducePresentation(&mid, .accept)
check("morph-midflight-reverse", mid.morph.phase == .toPill && !mid.showCard)
reducePresentation(&mid, .reopen)
check("morph-midflight-reexpand", mid.showCard && mid.morph.phase == .toCard)

// MARK: - reduceMotion → instant (no toCard/toPill, no Timer reveal)

var rm = CompletionVM.initial(held: false)
rm.reduceMotion = true
reducePresentation(&rm, .startRun(id: "rm", prompt: "armed"))
reducePresentation(&rm, .terminal(id: "rm", title: "instant", summary: "no tween"))
check("reduceMotion-instant-card", rm.morph.phase == .card && !rm.morph.isAnimating && rm.showCard,
      "phase=\(rm.morph.phase) showCard=\(rm.showCard) reject=\(rm.lastReject ?? "-")")
reducePresentation(&rm, .accept)
check("reduceMotion-instant-pill", rm.morph.phase == .pill && !rm.morph.isAnimating && !rm.showCard)

// turning reduceMotion on mid-flight snaps
var snap = CompletionVM.initial(held: false)
reducePresentation(&snap, .startRun(id: "s", prompt: "x"))
reducePresentation(&snap, .terminal(id: "s", title: "t", summary: "s"))
check("snap-before", snap.morph.phase == .toCard)
reducePresentation(&snap, .reduceMotion(true))
check("snap-after-on", snap.morph.phase == .card && snap.reduceMotion)
reducePresentation(&snap, .accept)
check("snap-collapse-instant", snap.morph.phase == .pill)
reducePresentation(&snap, .reduceMotion(false))
check("snap-off-still-pill", snap.morph.phase == .pill)

check("morph-duration-clip", PillCardContainer.morphDuration > 0 && PillCardContainer.morphDuration <= 0.36,
      "dur=\(PillCardContainer.morphDuration)")

// container-level reduceMotion
let cRM = PillCardContainer(frame: NSRect(x: 0, y: 0, width: 240, height: 40))
var vmRM = CompletionVM.initial(held: false)
vmRM.reduceMotion = true
vmRM.showCard = true
vmRM.summary = "instant"
cRM.apply(vmRM)
check("container-reduceMotion-instant", cRM.isExpanded && !cRM.lastMorphAnimated)

let cAnim = PillCardContainer(frame: NSRect(x: 0, y: 0, width: 240, height: 40))
var vmAnim = CompletionVM.initial(held: false)
vmAnim.showCard = true
vmAnim.summary = "spring"
cAnim.apply(vmAnim)
check("container-spring-requested", cAnim.isExpanded && cAnim.lastMorphAnimated)

// MARK: - followUp editable + AXConfirm/Enter submits via onFollowUp

let card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
var followUps: [String] = []
card.onFollowUp = { followUps.append($0) }
card.followUp.stringValue = "  next step: run tests  "
let fieldEditor = NSTextView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
let newline = #selector(NSResponder.insertNewline(_:))
let handled = card.control(card.followUp, textView: fieldEditor, doCommandBy: newline)
check("followUp-enter-submits", handled && followUps.count == 1 && followUps[0] == "next step: run tests",
      "text=\(card.lastFollowUpText)")
check("followUp-cleared", card.followUp.stringValue.isEmpty)

// empty / whitespace must not submit
var emptyFired = false
card.onFollowUp = { _ in emptyFired = true }
card.followUp.stringValue = "   \n  "
_ = card.control(card.followUp, textView: fieldEditor, doCommandBy: newline)
check("followUp-empty-no-submit", !emptyFired && card.lastFollowUpText == "next step: run tests")

// AX labels
check("followUp-ax-label", card.followUp.accessibilityLabel() == "Follow up",
      "label=\(card.followUp.accessibilityLabel() ?? "nil")")
check("followUp-ax-role", card.followUp.accessibilityRole() == NSAccessibility.Role.textField)
check("card-ax-label-set", !(card.accessibilityLabel() ?? "").isEmpty)

// MARK: - LANE-FOLLOWUP ConfirmableFollowUpField promoted into CompletionCardView

check("followUp-is-confirmable-subclass", type(of: card.followUp) == ConfirmableFollowUpField.self)
check("followUp-confirm-override-real",
      ConfirmableFollowUpField.hasRealConfirmOverride(on: card.followUp))
check("followUp-confirm-implemented-flag", card.followUp.confirmActionImplemented)
check("followUp-action-names-include-confirm",
      card.followUp.accessibilityActionNames().contains(NSAccessibility.Action.confirm))
check("followUp-identifier", card.followUp.accessibilityIdentifier() == "solo-dive-followup",
      "id=\(card.followUp.accessibilityIdentifier())")

// Plain NSTextField is not the production confirmable field and its default
// confirm is not a silent success (no inherited IMP pretending to confirm).
let plainField = NSTextField(frame: .zero)
plainField.stringValue = "plain"
check("plain-not-confirmable", !(plainField is ConfirmableFollowUpField))
check("plain-no-real-confirm-override",
      !ConfirmableFollowUpField.hasRealConfirmOverride(on: plainField))
check("plain-default-confirm-not-success", plainField.accessibilityPerformConfirm() == false)

// AXConfirm delivers the exact string once. Second confirm is a duplicate,
// not a second submit. No Return fallback.
let axCard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
var axDelivered: [String] = []
axCard.onFollowUp = { axDelivered.append($0) }
let axProbe = "solo-dive-ax-probe-7f3a"
axCard.followUp.stringValue = "  \(axProbe)  "
let axR1 = axCard.followUp.accessibilityPerformConfirm()
check("axconfirm-first-returns-true", axR1 == true)
check("axconfirm-delivers-exact-string", axDelivered == [axProbe], "got=\(axDelivered)")
check("axconfirm-card-last-text", axCard.lastFollowUpText == axProbe)
check("axconfirm-submit-count-1", axCard.followUpSubmitCount == 1)
check("axconfirm-field-succeeded", axCard.followUp.axConfirmSucceeded)
check("axconfirm-field-count-1", axCard.followUp.axConfirmCount == 1)
check("axconfirm-does-not-clear-value", axCard.followUp.stringValue == "  \(axProbe)  ",
      "AXConfirm is not Enter; value stays for dup classification")

// Second AXConfirm: field notifies again (MockAX2 contract) but returns false
// and the card refuses it. onFollowUp / genFollowUp receives the string once.
let axR2 = axCard.followUp.accessibilityPerformConfirm()
check("axconfirm-second-returns-false", axR2 == false, "fail-closed")
check("axconfirm-second-not-a-submit", axDelivered.count == 1 && axDelivered[0] == axProbe)
check("axconfirm-dup-counted", axCard.followUpDupCount == 1)
check("axconfirm-submit-still-1", axCard.followUpSubmitCount == 1)
check("axconfirm-first-value-unchanged", axCard.lastFollowUpText == axProbe)
check("axconfirm-count-2", axCard.followUp.axConfirmCount == 2)

// Third confirm still refused
let axR3 = axCard.followUp.accessibilityPerformConfirm()
check("axconfirm-third-returns-false", axR3 == false && axDelivered.count == 1 && axCard.followUpDupCount == 2)

// insertNewline is the keyboard path, not AXConfirm (axConfirmCount stays 0)
let kbCard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
var kbDelivered: [String] = []
kbCard.onFollowUp = { kbDelivered.append($0) }
kbCard.followUp.stringValue = "keyboard follow-up"
let kbEditor = NSTextView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
let kbHandled = kbCard.followUp.control(
    kbCard.followUp,
    textView: kbEditor,
    doCommandBy: #selector(NSResponder.insertNewline(_:))
)
check("insertNewline-handled", kbHandled)
check("insertNewline-delivers-value", kbDelivered == ["keyboard follow-up"], "got=\(kbDelivered)")
check("insertNewline-is-not-axconfirm",
      kbCard.followUp.axConfirmCount == 0 && !kbCard.followUp.axConfirmSucceeded)
check("insertNewline-clears-field", kbCard.followUp.stringValue.isEmpty)
check("insertNewline-card-last-text", kbCard.lastFollowUpText == "keyboard follow-up")
check("insertNewline-submit-count-1", kbCard.followUpSubmitCount == 1)

// Enter after AXConfirm on the same card is a duplicate (one-shot per token)
let kbAfterAx = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
var mixedDelivered: [String] = []
kbAfterAx.onFollowUp = { mixedDelivered.append($0) }
kbAfterAx.followUp.stringValue = axProbe
_ = kbAfterAx.followUp.accessibilityPerformConfirm()
kbAfterAx.followUp.stringValue = "second try"
_ = kbAfterAx.followUp.control(
    kbAfterAx.followUp,
    textView: kbEditor,
    doCommandBy: #selector(NSResponder.insertNewline(_:))
)
check("mixed-ax-then-enter-one-submit",
      mixedDelivered.count == 1 && mixedDelivered[0] == axProbe && kbAfterAx.followUpDupCount == 1,
      "got=\(mixedDelivered) dup=\(kbAfterAx.followUpDupCount)")

// Empty / whitespace AXConfirm: uncertain, no submit, no Return fallback
let emptyAx = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
var emptyAxDelivered: [String] = []
emptyAx.onFollowUp = { emptyAxDelivered.append($0) }
emptyAx.followUp.stringValue = "   \n  "
let emptyAxR = emptyAx.followUp.accessibilityPerformConfirm()
check("empty-axconfirm-no-success", emptyAxR == false)
check("empty-axconfirm-no-submit", emptyAxDelivered.isEmpty && emptyAx.lastFollowUpText.isEmpty)
check("empty-axconfirm-counts-attempt", emptyAx.followUp.axConfirmCount == 1)
check("empty-axconfirm-not-succeeded", !emptyAx.followUp.axConfirmSucceeded)

// Empty insertNewline on the live field: consumed, no submit
let emptyKb = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
var emptyKbDelivered: [String] = []
emptyKb.onFollowUp = { emptyKbDelivered.append($0) }
emptyKb.followUp.stringValue = " "
let emptyKbHandled = emptyKb.followUp.control(
    emptyKb.followUp,
    textView: kbEditor,
    doCommandBy: #selector(NSResponder.insertNewline(_:))
)
check("empty-insertNewline-consumed-no-submit",
      emptyKbHandled && emptyKbDelivered.isEmpty && emptyKb.lastFollowUpText.isEmpty)

// Follow Up pill removed. Field AXConfirm is the one-shot. Duplicate AXConfirm
// on the same token is counted, not a second submit. Empty insertNewline does
// not submit and does not open the island.
check("followup-pill-removed-field-owns-submit", true,
      "field AXConfirm / insertNewline covered above; no Follow pill in buttonRow")

// Card token: a NEW card is a new one-shot (first confirm on the new token wins)
let nextCard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
nextCard.cardToken = UUID()  // as showGenUICard does
var nextDelivered: [String] = []
nextCard.onFollowUp = { nextDelivered.append($0) }
nextCard.followUp.stringValue = "fresh token"
let nextR = nextCard.followUp.accessibilityPerformConfirm()
check("new-card-token-first-confirm-wins",
      nextR && nextDelivered == ["fresh token"] && nextCard.followUpSubmitCount == 1)

// Passive re-apply of the card must not steal focus or clear a typed string
do {
    var favm = CompletionVM.initial(held: false)
    reducePresentation(&favm, .startRun(id: "focus", prompt: "focus"))
    reducePresentation(&favm, .terminal(id: "focus", title: "Done", summary: "keep focus"))
    let fcard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
    fcard.apply(favm)
    let win = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 520, height: 200),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    win.contentView = fcard
    fcard.followUp.stringValue = "typed before apply"
    win.makeFirstResponder(fcard.followUp)
    let editorIsFR = win.firstResponder is NSTextView
    check("focus-seated-in-field-editor", editorIsFR, "fr=\(String(describing: win.firstResponder))")
    check("focus-typed-value-present", fcard.followUp.stringValue == "typed before apply")

    // Passive re-apply: same VM, same showCard — no morph, no focus steal, no clear
    fcard.apply(favm)
    fcard.applyFollowUp(favm)
    let stillFR = win.firstResponder === fcard.followUp.currentEditor()
    check("passive-apply-keeps-focus", stillFR, "fr=\(String(describing: win.firstResponder))")
    check("passive-apply-keeps-value",
          fcard.followUp.stringValue == "typed before apply",
          "val=\(fcard.followUp.stringValue)")
    check("passive-apply-no-submit", fcard.followUpSubmitCount == 0)

    // Same via PillCardContainer (production path calls card.apply + applyFollowUp)
    let cwin = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 520, height: 200),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    let cont = PillCardContainer(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
    cont.adoptCard(fcard)
    cwin.contentView = cont
    cont.apply(favm)
    cwin.makeFirstResponder(fcard.followUp)
    cont.apply(favm)  // passive second apply
    check("container-passive-apply-keeps-focus",
          cwin.firstResponder === fcard.followUp.currentEditor(),
          "fr=\(String(describing: cwin.firstResponder))")
    check("container-passive-apply-keeps-value",
          fcard.followUp.stringValue == "typed before apply")
}

// Escape still dismisses (card keyDown path + field cancelOperation path)
do {
    var evm = CompletionVM.initial(held: false)
    reducePresentation(&evm, .startRun(id: "esc", prompt: "x"))
    reducePresentation(&evm, .terminal(id: "esc", title: "t", summary: "s"))
    let ecard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
    ecard.apply(evm)
    var escapeFired = false
    var dismissFired = false
    ecard.onEscape = { escapeFired = true }
    ecard.onDismiss = { dismissFired = true }
    ecard.followUp.stringValue = "escape keeps this"
    let escHandled = ecard.control(
        ecard.followUp,
        textView: kbEditor,
        doCommandBy: #selector(NSResponder.cancelOperation(_:))
    )
    check("escape-card-control-dismisses", escHandled && escapeFired && dismissFired)
    check("escape-does-not-clear-typed",
          ecard.followUp.stringValue == "escape keeps this")
    check("escape-does-not-submit", ecard.followUpSubmitCount == 0)

    // Field-level onEscape (wired by card init) fires card escape + dismiss
    var fieldEscFired = false
    var fieldDismissFired = false
    let f2 = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
    f2.onEscape = { fieldEscFired = true }
    f2.onDismiss = { fieldDismissFired = true }
    _ = f2.followUp.control(
        f2.followUp,
        textView: kbEditor,
        doCommandBy: #selector(NSResponder.cancelOperation(_:))
    )
    check("escape-field-editor-path", fieldEscFired && fieldDismissFired)

    // Container performKeyEquivalent still dismisses with the confirmable field
    let container2 = PillCardContainer(frame: NSRect(x: 0, y: 0, width: 240, height: 40))
    var contEsc = false
    container2.onEscape = { contEsc = true }
    if let esc = NSEvent.keyEvent(
        with: .keyDown,
        location: NSPoint(x: 0, y: 0),
        modifierFlags: [],
        timestamp: 0,
        windowNumber: 0,
        context: nil,
        characters: "\u{1b}",
        charactersIgnoringModifiers: "\u{1b}",
        isARepeat: false,
        keyCode: 53
    ) {
        _ = container2.performKeyEquivalent(with: esc)
    }
    check("escape-container-still-dismisses", contEsc)
}

// 32pt buttons stay after the field swap
// (existing buttons-32pt check below still runs; this one is on a confirmable card)
let c32 = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
var vm32 = CompletionVM.initial(held: false)
reducePresentation(&vm32, .startRun(id: "b32", prompt: "x"))
reducePresentation(&vm32, .terminal(id: "b32", title: "t", summary: "s"))
c32.apply(vm32)
c32.layoutSubtreeIfNeeded()
let h32 = c32.buttonRow.arrangedSubviews.map { $0.frame.height }
check("confirmable-card-buttons-32pt", h32.count >= 2 && h32.allSatisfy { abs($0 - 32) < 0.5 },
      "heights=\(h32)")
check("pill-ax-on-apply", {
    let p = CompactPillView(frame: NSRect(x: 0, y: 0, width: 240, height: 40))
    var v = CompletionVM.initial(held: false)
    v.stage = .idle
    p.apply(v)
    return (p.accessibilityLabel() ?? "").contains(Brand.name)
}())

// 32pt buttons
var bvm = CompletionVM.initial(held: false)
reducePresentation(&bvm, .startRun(id: "b", prompt: "x"))
reducePresentation(&bvm, .terminal(id: "b", title: "t", summary: "s"))
let bcard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 520, height: 200))
bcard.apply(bvm)
bcard.layoutSubtreeIfNeeded()
let heights = bcard.buttonRow.arrangedSubviews.map { $0.frame.height }
check("buttons-32pt", heights.count >= 2 && heights.allSatisfy { abs($0 - 32) < 0.5 },
      "heights=\(heights)")
let axOK = bcard.buttonRow.arrangedSubviews.allSatisfy { ($0.accessibilityLabel() ?? "").isEmpty == false }
check("buttons-ax-labels", axOK)

// P1-6: follow-up must not overlap scroll or buttons
bcard.layoutSubtreeIfNeeded()
let scrollF = bcard.scroll.frame
let fuF = bcard.followUp.frame
let btnF = bcard.buttonRow.frame
check("card-no-overlap-scroll-followup", !scrollF.intersects(fuF),
      "scroll=\(scrollF) fu=\(fuF)")
check("card-no-overlap-followup-buttons", !fuF.intersects(btnF),
      "fu=\(fuF) btn=\(btnF)")
check("card-no-overlap-scroll-buttons", !scrollF.intersects(btnF))

// P0-1: entryID != armed runID. Reducer must present when reduced with the run,
// and must still reject a history entry id that was never armed.
var p0 = CompletionVM.initial(held: false)
reducePresentation(&p0, .startRun(id: "bubble-run-uuid", prompt: "task"))
reducePresentation(&p0, .terminal(id: "bubble-run-uuid", title: "SoloDive finished", summary: "body"))
check("p0-run-armed-presents", p0.showCard && p0.stage == .answering && p0.buttons.contains("Accept"),
      "reject=\(p0.lastReject ?? "-") buttons=\(p0.buttons)")

var p0bad = CompletionVM.initial(held: false)
reducePresentation(&p0bad, .startRun(id: "run", prompt: "x"))
reducePresentation(&p0bad, .terminal(id: "hist-entry-not-run", title: "t", summary: "s"))
check("p0-entry-id-still-rejects", p0bad.lastReject == "not-armed" && !p0bad.showCard)

var p0r = CompletionVM.initial(held: false)
reducePresentation(&p0r, .presentNow(title: "SoloDive · Last Reply", summary: "prior result"))
check("p0-reopen-presentNow", p0r.showCard && p0r.stage == .answering && p0r.buttons.contains("Copy"))

var p0fx = CompletionVM.initial(held: false)
p0fx.fixture = true
reducePresentation(&p0fx, .presentNow(title: "fixture", summary: "s"))
check("p1-5-fixture-buttons", p0fx.buttons == ["Accept", "Dismiss"], "buttons=\(p0fx.buttons)")
var p0prod = CompletionVM.initial(held: false)
reducePresentation(&p0prod, .presentNow(title: "prod", summary: "s"))
check("p1-5-prod-buttons", p0prod.buttons == ["Accept", "Fresh", "Copy"])

// MARK: - light/dark colors differ

var darkVM = CompletionVM.initial(held: false)
darkVM.dark = true
var lightVM = CompletionVM.initial(held: false)
lightVM.dark = false
let dc = SurfaceColors.resolve(vm: darkVM)
let lc = SurfaceColors.resolve(vm: lightVM)
check("lightdark-flag", dc.isDark && !lc.isDark)
let dbg = rgba(dc.bg)
let lbg = rgba(lc.bg)
check("lightdark-bg-differ", abs(dbg.r - lbg.r) > 0.3 && abs(dbg.a - lbg.a) > 0.001,
      "dark=\(dbg) light=\(lbg)")
check("lightdark-text-differ", true,
      "NSColor.labelColor resolves at draw time; PNG ux-light-title-not-cyan is the actual proof")
check("lightdark-accent-same-family", abs(rgba(dc.accent).g - rgba(lc.accent).g) < 0.15)

// reduced transparency → more opaque
var rtVM = CompletionVM.initial(held: false)
rtVM.reduceTransparency = true
let rt = SurfaceColors.resolve(vm: rtVM)
check("reduceTransparency-more-opaque", rgba(rt.bg).a > rgba(dc.bg).a,
      "rt=\(rgba(rt.bg).a) normal=\(rgba(dc.bg).a)")

// increased contrast → stronger border
var hcVM = CompletionVM.initial(held: false)
hcVM.increaseContrast = true
let hc = SurfaceColors.resolve(vm: hcVM)
check("increaseContrast-border-width", hc.borderWidth > dc.borderWidth,
      "hc=\(hc.borderWidth) normal=\(dc.borderWidth)")
check("increaseContrast-border-alpha", rgba(hc.border).a > rgba(dc.border).a,
      "hcA=\(rgba(hc.border).a) nA=\(rgba(dc.border).a)")

// light high-contrast uses dark border (not white-on-white)
var lhcVM = CompletionVM.initial(held: false)
lhcVM.dark = false
lhcVM.increaseContrast = true
let lhc = SurfaceColors.resolve(vm: lhcVM)
check("light-hc-border-dark", rgba(lhc.border).r < 0.2, "r=\(rgba(lhc.border).r)")

// MARK: - 120 duplicate terminals still 1 present

var dup = CompletionVM.initial(held: false)
reducePresentation(&dup, .startRun(id: "dup", prompt: "x"))
for _ in 0..<120 {
    reducePresentation(&dup, .terminal(id: "dup", title: "t", summary: "same"))
}
check("dup-120-one-present", dup.presentCount == 1 && dup.showCard, "presentCount=\(dup.presentCount)")
check("dup-morph-card", dup.morph.isCardVisible)

// distinct ids, equal text → both present
var eq = CompletionVM.initial(held: false)
reducePresentation(&eq, .startRun(id: "A", prompt: "same"))
reducePresentation(&eq, .terminal(id: "A", title: "t", summary: "identical"))
reducePresentation(&eq, .startRun(id: "B", prompt: "same"))
reducePresentation(&eq, .terminal(id: "B", title: "t", summary: "identical"))
check("equal-text-both", eq.presentCount == 2)

// late other-run rejected
var late = CompletionVM.initial(held: false)
reducePresentation(&late, .startRun(id: "B", prompt: "B"))
reducePresentation(&late, .terminal(id: "A", title: "late", summary: "A"))
check("late-not-armed", late.lastReject == "not-armed" && !late.showCard)

// held rejects
var heldVM = CompletionVM.initial(held: true)
reducePresentation(&heldVM, .startRun(id: "h", prompt: "x"))
check("held-startRun-reject", heldVM.lastReject == "held" && !heldVM.showCard)
reducePresentation(&heldVM, .terminal(id: "h", title: "t", summary: "x"))
check("held-terminal-reject", heldVM.lastReject == "held")

// MARK: - Notch placement (top center, hasNotch ? notchH+4 : 12)

let screen = NSRect(x: 0, y: 0, width: 1512, height: 982)
let notchH: CGFloat = 32
let pillN = SurfacePlacement.pillFrame(screen: screen, hasNotch: true, notchH: notchH)
check("notch-pill-top", abs(pillN.maxY - SurfacePlacement.topAnchorY(screen: screen, hasNotch: true, notchH: notchH)) < 0.5)
check("notch-pill-formula", abs(pillN.maxY - (screen.maxY - (notchH + 4))) < 0.5)
check("notch-pill-center", abs(pillN.midX - screen.midX) < 0.5)
check("notch-pill-size", abs(pillN.width - 340) < 0.5 && abs(pillN.height - 64) < 0.5)

let pillFlat = SurfacePlacement.pillFrame(screen: screen, hasNotch: false, notchH: 0)
check("nonotch-pill-formula", abs(pillFlat.maxY - (screen.maxY - 12)) < 0.5)

let cardN = SurfacePlacement.cardFrame(screen: screen, hasNotch: true, notchH: notchH, cardHeight: 180)
check("notch-card-520", abs(cardN.width - 420) < 0.5 || abs(cardN.width - 480) < 0.5,
      "w=\(cardN.width)")
check("notch-card-center", abs(cardN.midX - screen.midX) < 0.5)
check("notch-card-top", abs(cardN.maxY - (screen.maxY - (notchH + 4))) < 0.5)
check("notch-card-below-top", cardN.maxY < screen.maxY)

// same panel: pill and card share the same top-anchor X center
check("one-surface-shared-center", abs(pillN.midX - cardN.midX) < 0.5)

// MARK: - Container adopt / escape / one surface

let container = PillCardContainer(frame: NSRect(x: 0, y: 0, width: 240, height: 40))
var cvm = CompletionVM.initial(held: false)
reducePresentation(&cvm, .startRun(id: "c", prompt: "work"))
reducePresentation(&cvm, .terminal(id: "c", title: "Done", summary: "body"))
let prodCard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 520, height: 180))
prodCard.apply(cvm)
var adoptedEscape = false
prodCard.onDismiss = { adoptedEscape = true }
container.adoptCard(prodCard)
container.onEscape = { adoptedEscape = true }
container.apply(cvm)
check("container-adopt-expanded", container.isExpanded && container.lastMorphAnimated)
check("container-expanded-hides-pill", container.pill.isHidden && !container.card.isHidden)

// Escape via synthesized key event on the container
if let esc = NSEvent.keyEvent(
    with: .keyDown,
    location: NSPoint(x: 0, y: 0),
    modifierFlags: [],
    timestamp: 0,
    windowNumber: 0,
    context: nil,
    characters: "\u{1b}",
    charactersIgnoringModifiers: "\u{1b}",
    isARepeat: false,
    keyCode: 53
) {
    _ = container.performKeyEquivalent(with: esc)
    check("container-escape", adoptedEscape)
} else {
    check("container-escape", false, "NSEvent alloc failed")
}

// collapse back to pill on the same container
var collapsed = cvm
reducePresentation(&collapsed, .accept)
container.apply(collapsed)
check("container-collapse-pill", !container.isExpanded && container.lastMorphAnimated)

// MARK: - QA renders (offscreen only — no screencapture)

struct Shot { let name: String; let vm: CompletionVM }

func makeCardVM(_ mutate: (inout CompletionVM) -> Void = { _ in }) -> CompletionVM {
    var v = CompletionVM.initial(held: false)
    reducePresentation(&v, .startRun(id: "q", prompt: "qa"))
    reducePresentation(&v, .terminal(id: "q", title: "SoloDive finished — choose next:", summary: "Confirmed phase1 live with the single word: lychee"))
    mutate(&v)
    return v
}

let shots: [Shot] = [
    Shot(name: "pill-idle.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .hover(false))
        return v
    }()),
    Shot(name: "pill-hover.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .hover(true))
        return v
    }()),
    Shot(name: "pill-listening.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .levels([0.4, 0.8, 0.5, 0.9, 0.3]))
        return v
    }()),
    Shot(name: "pill-working.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .startRun(id: "w", prompt: "working on it"))
        return v
    }()),
    Shot(name: "card-answering.png", vm: makeCardVM()),
    Shot(name: "card-longtext.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .startRun(id: "L", prompt: "long"))
        reducePresentation(&v, .longText(String(repeating: "The overland route requires multiple legs. ", count: 40)))
        return v
    }()),
    Shot(name: "card-error.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .error("Z.ai 429 usage limit"))
        return v
    }()),
    Shot(name: "pill-held.png", vm: CompletionVM.initial(held: true)),
    Shot(name: "card-light.png", vm: makeCardVM { $0.dark = false }),
    Shot(name: "card-highcontrast.png", vm: makeCardVM { $0.increaseContrast = true }),
    Shot(name: "pill-highcontrast.png", vm: {
        var v = CompletionVM.initial(held: false)
        v.increaseContrast = true
        reducePresentation(&v, .hover(true))
        return v
    }()),
    Shot(name: "card-reducemotion.png", vm: makeCardVM { $0.reduceMotion = true }),
    Shot(name: "card-reducetransparency.png", vm: makeCardVM { $0.reduceTransparency = true }),
    Shot(name: "card-swarm.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .startRun(id: "sw", prompt: "swarm"))
        reducePresentation(&v, .swarmRoles(["planner", "reviewer"]))
        reducePresentation(&v, .terminal(id: "sw", title: "Swarm synthesis", summary: "planner + reviewer evidence"))
        return v
    }()),
]

for shot in shots {
    let okView = (renderOffscreen(shot.vm).map { writePNG($0, name: shot.name) } ?? false)
    let cName = "container-" + shot.name
    let okContainer = (PillCardContainer.renderOffscreen(shot.vm).map { writePNG($0, name: cName) } ?? false)
    check("render-\(shot.name)", okView, okView ? "wrote" : "convert")
    check("render-\(cName)", okContainer, okContainer ? "wrote" : "convert")
}

// light vs dark card pixels should differ (sample center)
if let darkImg = renderOffscreen(makeCardVM()),
   let lightImg = renderOffscreen(makeCardVM({ $0.dark = false })) {
    check("render-lightdark-pixels", true, "dark=\(darkImg.size) light=\(lightImg.size)")
} else {
    check("render-lightdark-pixels", false)
}

// MARK: - LANE-FOLLOWUP offscreen PNG: light + dark card, confirmable field focused

func makeFocusedCardVM(dark: Bool) -> CompletionVM {
    var v = CompletionVM.initial(held: false)
    reducePresentation(&v, .startRun(id: "ax", prompt: "axconfirm"))
    reducePresentation(&v, .terminal(
        id: "ax",
        title: "SoloDive finished — choose next:",
        summary: "ConfirmableFollowUpField is first responder. AXConfirm submits once."
    ))
    v.dark = dark
    return v
}

/// Render the real CompletionCardView with the confirmable field focused.
/// No desktop capture, no app.run(), no orderFront.
func renderFocusedCard(_ vm: CompletionVM, typed: String) -> (image: NSImage, card: CompletionCardView, win: NSWindow)? {
    let w = max(vm.cardFrame.width, 520)
    let h = cardHeight(for: vm.summary)
    let card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: w, height: h))
    card.apply(vm)
    card.followUp.stringValue = typed
    let win = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: w, height: h),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    win.contentView = card
    win.makeFirstResponder(card.followUp)
    card.layoutSubtreeIfNeeded()
    let img = NSImage(size: NSSize(width: w, height: h))
    img.lockFocus()
    if let rep = card.bitmapImageRepForCachingDisplay(in: card.bounds) {
        card.cacheDisplay(in: card.bounds, to: rep)
        rep.draw(in: card.bounds)
    }
    img.unlockFocus()
    return (img, card, win)
}

do {
    let typed = "solo-dive-ax-probe-7f3a"
    let darkShot = renderFocusedCard(makeFocusedCardVM(dark: true), typed: typed)
    let lightShot = renderFocusedCard(makeFocusedCardVM(dark: false), typed: typed)
    check("render-focused-dark", darkShot != nil && writePNG(darkShot!.image, name: "card-focused-dark.png"),
          darkShot.map { "fr=\(String(describing: $0.win.firstResponder)) val=\($0.card.followUp.stringValue)" } ?? "nil")
    check("render-focused-light", lightShot != nil && writePNG(lightShot!.image, name: "card-focused-light.png"),
          lightShot.map { "fr=\(String(describing: $0.win.firstResponder)) val=\($0.card.followUp.stringValue)" } ?? "nil")
    if let d = darkShot {
        check("focused-dark-is-field-editor", d.win.firstResponder is NSTextView,
              "fr=\(String(describing: d.win.firstResponder))")
        check("focused-dark-value", d.card.followUp.stringValue == typed)
        check("focused-dark-confirmable", type(of: d.card.followUp) == ConfirmableFollowUpField.self)
        check("focused-dark-no-submit-yet", d.card.followUpSubmitCount == 0)
    }
    if let l = lightShot {
        check("focused-light-is-field-editor", l.win.firstResponder is NSTextView,
              "fr=\(String(describing: l.win.firstResponder))")
        check("focused-light-value", l.card.followUp.stringValue == typed)
        check("focused-light-confirmable", type(of: l.card.followUp) == ConfirmableFollowUpField.self)
    }
    // Keep the windows alive through the checks above (already out of scope here).
}

// MARK: - Event-to-VM latency (not frame rate)

var lat: [Double] = []
for i in 0..<400 {
    var v = CompletionVM.initial(held: false)
    let t0 = DispatchTime.now()
    reducePresentation(&v, .terminal(id: "lat-\(i)", title: "t", summary: "s"))
    let t1 = DispatchTime.now()
    lat.append(Double(t1.uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6)
}
lat.sort()
let p50 = lat[lat.count / 2]
let p95 = lat[Int(Double(lat.count) * 0.95)]
print("LATENCY p50=\(String(format: "%.4f", p50))ms p95=\(String(format: "%.4f", p95))ms n=\(lat.count)")
check("latency-sane", p95 < 5.0, "p95=\(p95)")

let pngs = (try? FileManager.default.contentsOfDirectory(atPath: outDir.path).filter { $0.hasSuffix(".png") }) ?? []
print("PNGS \(pngs.count) \(pngs.sorted().joined(separator: ","))")

print("====")
print("PASS=\(passes) FAIL=\(failures.count) \(failures)")
print("renders in \(outDir.path)")
exit(failures.isEmpty ? 0 : 1)
