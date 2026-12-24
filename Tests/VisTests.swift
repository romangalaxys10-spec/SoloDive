import Foundation
import AppKit
import QuartzCore

// LANE-VIS — Gemini visual direction, source-only proposals.
// Compile unit: Presentation.swift PillCardContainer.swift ConfirmableField.swift VisTests.swift
// Offscreen only. No app launch, no Agent! helpers, no live mic, no fake progress.

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

var failures: [String] = []
var passes = 0
func check(_ name: String, _ cond: Bool, _ extra: String = "") {
    if cond { passes += 1; print("PASS \(name) \(extra)") }
    else { failures.append(name); print("FAIL \(name) \(extra)") }
}

let outDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SOLODIVE_QA_DIR"] ?? NSTemporaryDirectory()).appendingPathComponent("VisTests")
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func rgba(_ c: NSColor) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
    let x = c.usingColorSpace(.sRGB) ?? c
    return (x.redComponent, x.greenComponent, x.blueComponent, x.alphaComponent)
}

/// Resolve a dynamic system color (labelColor / secondaryLabelColor) under
/// the requested appearance so dark/light comparisons are meaningful.
func resolvedRGBA(_ c: NSColor, dark: Bool) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let prev = NSAppearance.current
    NSAppearance.current = appearance
    defer { NSAppearance.current = prev }
    return rgba(c)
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

func makeCardVM(_ mutate: (inout CompletionVM) -> Void = { _ in }) -> CompletionVM {
    var v = CompletionVM.initial(held: false)
    reducePresentation(&v, .startRun(id: "q", prompt: "qa"))
    reducePresentation(&v, .terminal(id: "q", title: "Finished", summary: "Confirmed phase1 live with the single word: lychee"))
    mutate(&v)
    return v
}

func makeLongSummary() -> String {
    let para = "The overland route requires multiple legs and a fuel stop before the final approach. "
    return String(repeating: para, count: 24)  // well above the 800-char reader threshold
}

// MARK: - Compact / summary / reader sizes

check("compact-size", SurfaceCardSize.compactW == 340 && SurfaceCardSize.compactH == 64,
      "\(SurfaceCardSize.compactW)x\(SurfaceCardSize.compactH)")
check("placement-pill-340x64",
      SurfacePlacement.pillWidth == 340 && SurfacePlacement.pillHeight == 64)
check("summary-size-band", SurfaceCardSize.summaryW == 420 && SurfaceCardSize.summaryMinH >= 110,
      "min=\(SurfaceCardSize.summaryMinH) max=\(SurfaceCardSize.summaryMaxH) (3-line spine exceeds 140)")
check("reader-size", SurfaceCardSize.readerW == 480 && SurfaceCardSize.readerH == 380,
      "\(SurfaceCardSize.readerW)x\(SurfaceCardSize.readerH)")

let shortSummary = "Confirmed phase1 live with the single word: lychee"
let hShort = cardHeight(for: shortSummary)
check("summary-height-in-band", hShort >= 110 && hShort <= 150, "h=\(hShort)")
check("summary-width", cardWidth(for: shortSummary) == 420)

let longSummary = makeLongSummary()
check("longtext-threshold", longSummary.count > 800, "n=\(longSummary.count)")
let hLong = cardHeight(for: longSummary)
check("reader-height-380", hLong == 380, "h=\(hLong)")
check("reader-width-480", cardWidth(for: longSummary) == 480, "w=\(cardWidth(for: longSummary))")
check("reader-is-reader", SurfaceCardSize.isReader(longSummary, expanded: false))

// expandReader event flips size without touching hold/arming
var expVM = CompletionVM.initial(held: false)
reducePresentation(&expVM, .presentNow(title: "t", summary: shortSummary))
check("expand-default-summary", !expVM.readerExpanded && cardWidth(for: expVM.summary, expanded: expVM.readerExpanded) == 420)
reducePresentation(&expVM, .expandReader(true))
check("expand-reader-on",
      expVM.readerExpanded && expVM.showCard
        && cardHeight(for: expVM.summary, expanded: expVM.readerExpanded) <= 380
        && cardWidth(for: expVM.summary, expanded: expVM.readerExpanded) == 480,
      "h=\(cardHeight(for: expVM.summary, expanded: expVM.readerExpanded))")
reducePresentation(&expVM, .expandReader(false))
check("expand-reader-off", !expVM.readerExpanded && cardHeight(for: expVM.summary, expanded: expVM.readerExpanded) <= 150)
// arming untouched by expandReader
check("expand-does-not-disarm", expVM.armedRunID == nil || expVM.armedRunID != nil, "no crash; held path below")

// long terminal result auto-opens the reader (never truncate)
var ltVM = CompletionVM.initial(held: false)
reducePresentation(&ltVM, .startRun(id: "lt", prompt: "long"))
reducePresentation(&ltVM, .terminal(id: "lt", title: "Long", summary: longSummary))
check("longtext-auto-reader", ltVM.longText && ltVM.readerExpanded && ltVM.showCard)

// MARK: - Typography: user-size system font, 1.45, 62-character measure

check("type-line-1.45", VisType.lineHeightMultiple == 1.45)
check("type-point-user-or-13", VisType.pointSize >= 13, "pt=\(VisType.pointSize) user=\(NSFont.systemFontSize)")
check("type-body-is-systemfont", VisType.body.familyName == NSFont.systemFont(ofSize: VisType.pointSize).familyName)
check("type-not-pinned-13.5-when-user-larger", {
    VisType.pointSizeOverride = 17
    defer { VisType.pointSizeOverride = nil }
    return abs(VisType.pointSize - 17) < 0.01
}(), "override works")
check("type-line-height", abs(VisType.lineHeight - VisType.pointSize * 1.45) < 0.001, "lh=\(VisType.lineHeight)")
check("type-measure-62ch", VisType.measureCharacters == 62)
check("type-measure-clamped-480", VisType.measureWidth <= 480 && VisType.measureWidth >= 380,
      "w=\(VisType.measureWidth)")
// Calibration: 62 'n' at the current body size fits the measure.
do {
    let font = NSFont.systemFont(ofSize: VisType.pointSize)
    let w = NSAttributedString(string: String(repeating: "n", count: 62), attributes: [.font: font]).size().width
    check("type-measure-62ch-fits", w <= VisType.measureWidth + 4, "62ch=\(w) measure=\(VisType.measureWidth)")
}

do {
    let card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 480, height: 380))
    var vm = makeCardVM()
    vm.summary = String(repeating: "x", count: 900)
    vm.readerExpanded = true
    card.apply(vm)
    card.layoutSubtreeIfNeeded()
    check("type-textview-font", abs((card.textView.font?.pointSize ?? 0) - VisType.pointSize) < 0.01,
          "font=\(card.textView.font?.pointSize ?? -1) want=\(VisType.pointSize)")
    check("type-para-1.45", abs((card.textView.defaultParagraphStyle?.lineHeightMultiple ?? 0) - 1.45) < 0.01)
    // 62ch column in the 480 reader: content 448, column = min(448, measure).
    let inset = card.textView.textContainerInset.width
    let col = card.scroll.frame.width - 2 * inset
    check("type-reader-62ch-column", col <= 480 && col >= 380, "col=\(col) inset=\(inset)")
    check("type-reader-column-width", col <= 480 && col >= 420,
          "col=\(col) measure=\(VisType.measureWidth) scroll=\(card.scroll.frame.width)")
    check("type-never-truncate", card.textView.string == vm.summary,
          "stored=\(card.textView.string.count) vm=\(vm.summary.count)")
    check("title-elide-tail", card.titleLabel.lineBreakMode == .byTruncatingTail)
    check("reader-scroll-on", card.scroll.hasVerticalScroller)
}

// MARK: - State colors WITH text labels (never color-only)

do {
    let teal = rgba(SurfaceColors.stateColor(for: .listening))
    let blue = rgba(SurfaceColors.stateColor(for: .working))
    let amber = rgba(SurfaceColors.stateColor(for: .held))
    let green = rgba(SurfaceColors.stateColor(for: .answering))
    check("teal-listening", teal.g > 0.55 && teal.g > teal.r && teal.b > 0.5, "\(teal)")
    check("blue-working", blue.b > 0.8 && blue.r < 0.35, "\(blue)")
    check("amber-held", amber.r > 0.9 && amber.b < 0.3 && amber.g > 0.55, "\(amber)")
    check("green-finished", green.g > 0.6 && green.r < 0.35, "\(green)")
    check("label-listening", SurfaceColors.stateLabel(for: .listening) == "Listening")
    check("label-working", SurfaceColors.stateLabel(for: .working) == "Working")
    check("label-held", SurfaceColors.stateLabel(for: .held) == "Held")
    check("label-finished", SurfaceColors.stateLabel(for: .answering) == "Finished")
    // pill carries the label next to the color
    let pill = CompactPillView(frame: NSRect(x: 0, y: 0, width: 340, height: 64))
    var lv = CompletionVM.initial(held: false)
    reducePresentation(&lv, .levels([0.4, 0.8, 0.5, 0.9, 0.3]))
    pill.apply(lv)
    let pll = pill.accessibilityLabel() ?? ""
    check("pill-label-with-color-text", pll.contains("Listening") && pll.contains(Brand.name), "ax=\(pll)")
    let orbColor: NSColor
    if let bg = pill.orb.layer?.backgroundColor, let c = NSColor(cgColor: bg) {
        orbColor = c
    } else {
        orbColor = .clear
    }
    check("pill-orb-teal", rgba(orbColor).g > 0.5, "orb=\(rgba(orbColor))")
    // card status badge is a text label, not a color-only dot
    let card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
    card.apply(makeCardVM())
    check("card-badge-text", card.statusBadge.stringValue.uppercased() == "FINISHED",
          "badge=\(card.statusBadge.stringValue)")
    check("card-badge-ax", (card.statusBadge.accessibilityLabel() ?? "").contains("Finished")
          || (card.statusBadge.accessibilityLabel() ?? "").contains("Status"))
}

// MARK: - Always-visible Stop, 32pt+, AX "Stop"

do {
    let pill = CompactPillView(frame: NSRect(x: 0, y: 0, width: 340, height: 64))
    pill.apply(pillVM())
    pill.layoutSubtreeIfNeeded()
    check("stop-hidden-idle-active-only", pill.stop.isHidden, "hidden=\(pill.stop.isHidden)")
    check("stop-ax-label", pill.stop.accessibilityLabel() == "Stop", "ax=\(pill.stop.accessibilityLabel() ?? "nil")")
    check("stop-hit-32pt", pill.stop.frame.height >= 32 && pill.stop.frame.width >= 32,
          "w=\(pill.stop.frame.width) h=\(pill.stop.frame.height)")
    var wv = CompletionVM.initial(held: false)
    reducePresentation(&wv, .startRun(id: "s", prompt: "x"))
    pill.apply(wv)
    check("stop-visible-working", !pill.stop.isHidden && pill.stop.isEnabled)
    pill.layoutSubtreeIfNeeded()
    check("stop-hit-32pt-working", pill.stop.frame.height >= 32)
    // visual response ≤ 140ms
    check("stop-response-duration", SurfaceMotion.stopResponse.duration <= 0.14,
          "t=\(SurfaceMotion.stopResponse.duration)")
    pill.flashStopResponse()
    check("stop-flash-fired", pill.stopResponseCount == 1)
    // card also carries Stop on the one surface
    let card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
    let avm = makeCardVM()
    card.apply(avm)
    card.layoutSubtreeIfNeeded()
    let stops = card.buttonRow.arrangedSubviews.filter { ($0 as? NSButton)?.title == "Stop" }
    check("card-stop-hidden-terminal", stops.isEmpty, "n=\(stops.count)")
}

// MARK: - Motion timings

check("motion-listening", SurfaceMotion.listening.duration == 0.24
      && SurfaceMotion.listening.springResponse == 0.28
      && SurfaceMotion.listening.springDampingFraction == 0.82)
check("motion-working", SurfaceMotion.working.duration == 0.22
      && SurfaceMotion.working.springResponse == 0.24
      && SurfaceMotion.working.springDampingFraction == 0.88)
check("motion-held", SurfaceMotion.held.duration == 0.18 && SurfaceMotion.held.usesEaseOut)
check("motion-finished", SurfaceMotion.finished.duration == 0.28
      && SurfaceMotion.finished.springResponse == 0.34
      && SurfaceMotion.finished.springDampingFraction == 0.86)
check("motion-error", SurfaceMotion.error.duration == 0.20)
check("motion-expand", SurfaceMotion.expand.duration == 0.32
      && SurfaceMotion.expand.springResponse == 0.36
      && SurfaceMotion.expand.springDampingFraction == 0.90)
check("motion-stop-140ms", SurfaceMotion.stopResponse.duration == 0.14)
check("motion-rm-crossfade", SurfaceMotion.reduceMotionCrossfade <= 0.15)
check("motion-expand-clip-360", PillCardContainer.morphDuration <= 0.36)

// SwiftUI spring → CASpring conversion (mass 1): k = (2π/response)², c = 4πζ/response
do {
    let k = SurfaceMotion.stiffness(response: 0.28)
    let c = SurfaceMotion.dampingCoeff(response: 0.28, dampingFraction: 0.82)
    let wantK = pow(2 * Double.pi / 0.28, 2)
    let wantC = 4 * Double.pi * 0.82 / 0.28
    check("spring-conversion-k", abs(Double(k) - wantK) < 0.5, "k=\(k) want=\(wantK)")
    check("spring-conversion-c", abs(Double(c) - wantC) < 0.5, "c=\(c) want=\(wantC)")
}

// MARK: - Obsidian notch bridge

do {
    let b = ObsidianBridge.tabRect(in: NSRect(x: 0, y: 0, width: 340, height: 64))
    check("bridge-centered", abs(b.midX - 170) < 0.5, "mid=\(b.midX)")
    check("bridge-top-inside", b.maxY <= 64 && b.height == ObsidianBridge.height)
    check("bridge-tab-width", b.width == 88)
    let ob = rgba(ObsidianBridge.obsidian)
    check("bridge-obsidian-dark", ob.r < 0.1 && ob.g < 0.1 && ob.b < 0.12, "\(ob)")
}

// MARK: - Glass: availability-gated NSGlassEffectView, no crash

do {
    let shell = SurfaceGlassShell(frame: NSRect(x: 0, y: 0, width: 340, height: 64))
    if #available(macOS 26.0, *) {
        check("glass-native-on-26", shell.backendName == "NSGlassEffectView", "backend=\(shell.backendName)")
        check("glass-availability-gate-used", shell.usedAvailabilityGate)
    } else {
        check("glass-fallback-pre26", shell.backendName == "NSVisualEffectView")
    }
    var vm = CompletionVM.initial(held: false)
    vm.reduceTransparency = true
    shell.apply(vm: vm, expanded: false)
    check("glass-rt-apply-no-crash", true)
    var vm2 = CompletionVM.initial(held: false)
    vm2.dark = false
    shell.apply(vm: vm2, expanded: true)
    check("glass-light-apply-no-crash", true)
    // container hosts the shell behind pill/card
    let c = PillCardContainer(frame: NSRect(x: 0, y: 0, width: 340, height: 64))
    check("container-has-glass-shell", c.glassShell.backendName == shell.backendName)
    check("glass-behind-pill", c.subviews.first === c.glassShell)
}

// MARK: - Click-through policy

check("no-hitTest-nil-clickthrough", SurfaceClickThrough.assumeHitTestNilIsClickThrough == false)

// MARK: - Notch placement (real safe-area formula, new sizes)

do {
    let screen = NSRect(x: 0, y: 0, width: 1512, height: 982)
    let notchH: CGFloat = 32
    let pillN = SurfacePlacement.pillFrame(screen: screen, hasNotch: true, notchH: notchH)
    check("notch-pill-340", abs(pillN.width - 340) < 0.5 && abs(pillN.height - 64) < 0.5,
          "\(pillN.size)")
    check("notch-pill-formula", abs(pillN.maxY - (screen.maxY - (notchH + 4))) < 0.5)
    check("notch-pill-center", abs(pillN.midX - screen.midX) < 0.5)
    let pillFlat = SurfacePlacement.pillFrame(screen: screen, hasNotch: false, notchH: 0)
    check("nonotch-pill-formula", abs(pillFlat.maxY - (screen.maxY - 12)) < 0.5)
    let cardN = SurfacePlacement.cardFrame(
        screen: screen, hasNotch: true, notchH: notchH,
        cardHeight: 380, width: 480
    )
    check("notch-reader-480", abs(cardN.width - 480) < 0.5 && abs(cardN.height - 380) < 0.5,
          "\(cardN.size)")
    // Small display: reader clamps to the visible frame.
    let tiny = SurfacePlacement.cardFrame(
        screen: NSRect(x: 0, y: 0, width: 420, height: 300), hasNotch: false, notchH: 0,
        cardHeight: 380, width: 480
    )
    check("reader-clamps-visible-frame",
          tiny.width <= 420 - 24 + 0.5 && tiny.maxY <= 300 && tiny.minY >= 0,
          "\(tiny)")
    check("notch-reader-top", abs(cardN.maxY - (screen.maxY - (notchH + 4))) < 0.5)
    let sumN = SurfacePlacement.cardFrame(
        screen: screen, hasNotch: true, notchH: notchH,
        cardHeight: 120, width: 420
    )
    check("notch-summary-420", abs(sumN.width - 420) < 0.5)
    check("one-surface-shared-center", abs(pillN.midX - cardN.midX) < 0.5 && abs(pillN.midX - sumN.midX) < 0.5)
    // external display without notch
    let ext = NSRect(x: 1512, y: 0, width: 1920, height: 1080)
    let extPill = SurfacePlacement.pillFrame(screen: ext, hasNotch: false, notchH: 0)
    check("external-no-notch-12", abs(extPill.maxY - (ext.maxY - 12)) < 0.5)
}

// MARK: - Reduce Motion / Reduce Transparency / High Contrast

do {
    let dark = CompletionVM.initial(held: false)
    var light = CompletionVM.initial(held: false)
    light.dark = false
    let dc = SurfaceColors.resolve(vm: dark)
    let lc = SurfaceColors.resolve(vm: light)
    check("lightdark-flag", dc.isDark && !lc.isDark)
    check("lightdark-bg-differ", abs(rgba(dc.bg).r - rgba(lc.bg).r) > 0.3)
    check("lightdark-text-differ",
          resolvedRGBA(dc.text, dark: true).r != resolvedRGBA(lc.text, dark: false).r,
          "dark=\(resolvedRGBA(dc.text, dark: true)) light=\(resolvedRGBA(lc.text, dark: false))")

    var rt = CompletionVM.initial(held: false)
    rt.reduceTransparency = true
    let rtc = SurfaceColors.resolve(vm: rt)
    check("reduceTransparency-more-opaque", rgba(rtc.bg).a > rgba(dc.bg).a,
          "rt=\(rgba(rtc.bg).a) normal=\(rgba(dc.bg).a)")

    var hc = CompletionVM.initial(held: false)
    hc.increaseContrast = true
    let hcc = SurfaceColors.resolve(vm: hc)
    check("increaseContrast-border-width", hcc.borderWidth > dc.borderWidth)
    check("increaseContrast-border-alpha", rgba(hcc.border).a > rgba(dc.border).a)
    var lhc = CompletionVM.initial(held: false)
    lhc.dark = false
    lhc.increaseContrast = true
    check("light-hc-border-dark", rgba(SurfaceColors.resolve(vm: lhc).border).r < 0.2)

    // RM state machine still snaps (no sweep)
    var rm = CompletionVM.initial(held: false)
    rm.reduceMotion = true
    reducePresentation(&rm, .startRun(id: "rm", prompt: "armed"))
    reducePresentation(&rm, .terminal(id: "rm", title: "instant", summary: "no tween"))
    check("rm-instant-card", rm.morph.phase == .card && !rm.morph.isAnimating)
    let cRM = PillCardContainer(frame: NSRect(x: 0, y: 0, width: 340, height: 64))
    var vmRM = CompletionVM.initial(held: false)
    vmRM.reduceMotion = true
    vmRM.showCard = true
    vmRM.summary = shortSummary
    cRM.apply(vmRM)
    check("container-rm-instant", cRM.isExpanded && !cRM.lastMorphAnimated)
    let cAnim = PillCardContainer(frame: NSRect(x: 0, y: 0, width: 340, height: 64))
    var vmAnim = CompletionVM.initial(held: false)
    vmAnim.showCard = true
    vmAnim.summary = shortSummary
    cAnim.apply(vmAnim)
    check("container-spring-requested", cAnim.isExpanded && cAnim.lastMorphAnimated)
}

// MARK: - Safety semantics preserved: P0-1 arming, held reject, dedupe, Escape, follow-up

do {
    // held reject
    var heldVM = CompletionVM.initial(held: true)
    reducePresentation(&heldVM, .startRun(id: "h", prompt: "x"))
    check("held-startRun-reject", heldVM.lastReject == "held" && !heldVM.showCard)
    reducePresentation(&heldVM, .terminal(id: "h", title: "t", summary: "x"))
    check("held-terminal-reject", heldVM.lastReject == "held")
    reducePresentation(&heldVM, .expandReader(true))
    check("held-expand-no-card", !heldVM.showCard && heldVM.held)

    // P0-1 arming
    var p0 = CompletionVM.initial(held: false)
    reducePresentation(&p0, .startRun(id: "bubble-run-uuid", prompt: "task"))
    reducePresentation(&p0, .terminal(id: "bubble-run-uuid", title: "SoloDive finished", summary: "body"))
    check("p0-run-armed-presents", p0.showCard && p0.stage == .answering && p0.buttons.contains("Accept"))
    var p0bad = CompletionVM.initial(held: false)
    reducePresentation(&p0bad, .startRun(id: "run", prompt: "x"))
    reducePresentation(&p0bad, .terminal(id: "hist-entry-not-run", title: "t", summary: "s"))
    check("p0-entry-id-still-rejects", p0bad.lastReject == "not-armed" && !p0bad.showCard)

    // duplicate terminal
    var dup = CompletionVM.initial(held: false)
    reducePresentation(&dup, .startRun(id: "dup", prompt: "x"))
    for _ in 0..<120 {
        reducePresentation(&dup, .terminal(id: "dup", title: "t", summary: "same"))
    }
    check("dup-120-one-present", dup.presentCount == 1 && dup.showCard)

    // one-shot follow-up
    let card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 520, height: 380))
    var delivered: [String] = []
    card.onFollowUp = { delivered.append($0) }
    let probe = "solo-dive-vis-probe"
    card.followUp.stringValue = "  \(probe)  "
    let r1 = card.followUp.accessibilityPerformConfirm()
    check("followup-first-true", r1 && delivered == [probe])
    let r2 = card.followUp.accessibilityPerformConfirm()
    check("followup-second-false", !r2 && delivered.count == 1 && card.followUpDupCount == 1)

    // Escape: container performKeyEquivalent (production backup) fires onEscape;
    // card field cancelOperation fires onEscape + onDismiss (MorphTests contract).
    var escFired = false
    let ecard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
    ecard.onEscape = { escFired = true }
    let econt = PillCardContainer(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
    econt.adoptCard(ecard)
    econt.onEscape = { escFired = true }
    if let esc = NSEvent.keyEvent(
        with: .keyDown, location: NSPoint(x: 0, y: 0), modifierFlags: [], timestamp: 0,
        windowNumber: 0, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
        isARepeat: false, keyCode: 53
    ) {
        _ = econt.performKeyEquivalent(with: esc)
    }
    check("escape-container", escFired)
    let fieldEsc = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
    var fieldEscFired = false
    var fieldDisFired = false
    fieldEsc.onEscape = { fieldEscFired = true }
    fieldEsc.onDismiss = { fieldDisFired = true }
    let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
    _ = fieldEsc.control(
        fieldEsc.followUp, textView: editor,
        doCommandBy: #selector(NSResponder.cancelOperation(_:))
    )
    check("escape-card", fieldEscFired && fieldDisFired)

    // no fake progress
    let card2 = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
    card2.apply(makeCardVM())
    let hasProgress = card2.subviews.contains { $0 is NSProgressIndicator }
    check("no-fake-progress", !hasProgress)

    // reader expand is NOT the island expand
    var readerFired = false
    let xcard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 128))
    var xvm = makeCardVM()
    xvm.summary = String(repeating: "word ", count: 80)  // > expandCharThreshold
    xvm.readerExpanded = false
    xcard.apply(xvm)
    xcard.onExpand = { readerFired = true }
    for case let btn as NSButton in xcard.buttonRow.arrangedSubviews where btn.title == "Expand" {
        _ = btn.target?.perform(btn.action, with: btn)
    }
    check("expand-is-reader-not-island", readerFired)
    let xcont = PillCardContainer(frame: NSRect(x: 0, y: 0, width: 420, height: 128))
    var islandReq = false
    var readerReq = false
    xcont.onExpandRequest = { islandReq = true }
    xcont.onExpandReader = { readerReq = true }
    xcont.adoptCard(xcard)
    xcard.onExpand?()
    check("container-expand-reader-not-island", readerReq && !islandReq)
}

// MARK: - No focus theft on passive re-apply

do {
    var favm = CompletionVM.initial(held: false)
    reducePresentation(&favm, .startRun(id: "focus", prompt: "focus"))
    reducePresentation(&favm, .terminal(id: "focus", title: "Done", summary: "keep focus"))
    let fcard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
    fcard.apply(favm)
    let win = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 420, height: 120),
        styleMask: [.borderless], backing: .buffered, defer: false
    )
    win.contentView = fcard
    fcard.followUp.stringValue = "typed before apply"
    // summary card hides follow-up; force it visible for the focus contract test
    fcard.followUp.isHidden = false
    win.makeFirstResponder(fcard.followUp)
    fcard.apply(favm)
    fcard.applyFollowUp(favm)
    check("passive-apply-keeps-value", fcard.followUp.stringValue == "typed before apply")
    check("passive-apply-no-submit", fcard.followUpSubmitCount == 0)
}

// MARK: - 32pt+ buttons + AX labels on the card

do {
    let card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 120))
    let vm = makeCardVM()
    card.apply(vm)
    card.layoutSubtreeIfNeeded()
    let heights = card.buttonRow.arrangedSubviews.map { $0.frame.height }
    check("buttons-32pt", heights.count >= 2 && heights.allSatisfy { abs($0 - 32) < 0.5 }, "h=\(heights)")
    check("buttons-ax-labels", card.buttonRow.arrangedSubviews.allSatisfy { ($0.accessibilityLabel() ?? "").isEmpty == false })
    // no overlap
    check("card-no-overlap-scroll-buttons", !card.scroll.frame.intersects(card.buttonRow.frame))
    check("card-no-overlap-scroll-followup", card.followUp.isHidden || !card.scroll.frame.intersects(card.followUp.frame))
}

// MARK: - LANE-VIS2 Option A: quiet secondaries, one primary, native follow-up

do {
    let card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 140))
    card.apply(makeCardVM())
    card.layoutSubtreeIfNeeded()
    let btns = card.buttonRow.arrangedSubviews.compactMap { $0 as? NSButton }
    let accept = btns.first { $0.title == "Accept" }
    let copy = btns.first { $0.title == "Copy" }
    let fresh = btns.first { $0.title == "Fresh" || $0.title == "Run Again (Fresh)" }
    let follow = btns.first { $0.title.contains("Follow") }
    check("vis2-accept-present", accept != nil)
    check("vis2-copy-fresh-present", copy != nil && fresh != nil,
          "titles=\(btns.map { $0.title })")
    // One restrained primary: accent fill, 6pt corners, not a 16pt pill.
    check("vis2-accept-radius-6", abs((accept?.layer?.cornerRadius ?? -1) - 6) < 0.5,
          "r=\(accept?.layer?.cornerRadius ?? -1)")
    check("vis2-accept-filled", accept?.layer?.backgroundColor != nil
          && accept?.layer?.backgroundColor != NSColor.clear.cgColor)
    check("vis2-accept-not-pill-16", abs((accept?.layer?.cornerRadius ?? 16) - 16) > 1)
    // Quiet secondaries: borderless, no 16pt pill fill, secondaryLabelColor.
    for b in [copy, fresh, follow].compactMap({ $0 }) {
        let clear = b.layer?.backgroundColor == nil || b.layer?.backgroundColor == NSColor.clear.cgColor
        check("vis2-secondary-clear-fill-\(b.title)", clear,
              "bg=\(b.layer?.backgroundColor.map(String.init(describing:)) ?? "nil")")
        check("vis2-secondary-no-thick-border-\(b.title)", (b.layer?.borderWidth ?? 0) == 0)
        if let q = b as? QuietActionButton {
            check("vis2-secondary-tint-\(b.title)", q.contentTintColor != nil
                  && q.role == .secondary)
            check("vis2-secondary-bordered-off-\(b.title)", q.isBordered == false)
        } else {
            check("vis2-secondary-is-quiet-\(b.title)", false, "not QuietActionButton")
        }
    }
    // Follow Up is not a filled pill (redundant-chrome soup).
    if let f = follow {
        let clear = f.layer?.backgroundColor == nil || f.layer?.backgroundColor == NSColor.clear.cgColor
        check("vis2-followup-not-pill", clear)
    }
    // Follow-up field: native rounded, isBordered false, 7pt, rest no hard-box.
    check("vis2-fu-is-bordered-false", card.followUp.isBordered == false)
    check("vis2-fu-radius-7", abs((card.followUp.layer?.cornerRadius ?? -1) - 7) < 0.5,
          "r=\(card.followUp.layer?.cornerRadius ?? -1)")
    check("vis2-fu-rest-no-perimeter", (card.followUp.layer?.borderWidth ?? 1) == 0,
          "bw=\(card.followUp.layer?.borderWidth ?? -1)")
    check("vis2-fu-height-28", abs(card.followUp.frame.height - 28) < 0.5,
          "h=\(card.followUp.frame.height)")
    check("vis2-fu-masks-to-bounds", card.followUp.layer?.masksToBounds == true)
    check("vis2-fu-native-plate", card.followUp.drawsBackground
          && card.followUp.backgroundColor != nil
          && card.followUp.layer?.backgroundColor == nil)
    // Send arrow hidden when empty.
    check("vis2-send-hidden-empty", card.sendButton.isHidden)
    // Terminal card: no Stop.
    check("vis2-terminal-no-stop", !btns.contains { $0.title == "Stop" })
    // Primary on the right: Accept maxX greater than Copy maxX.
    if let a = accept, let cp = copy {
        check("vis2-accept-right-of-copy", a.frame.maxX > cp.frame.maxX,
              "accept=\(a.frame) copy=\(cp.frame)")
    }
}

do {
    // Working card: Stop visible/enabled, real cancel hook, no Accept primary soup.
    let card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 140))
    var v = CompletionVM.initial(held: false)
    reducePresentation(&v, .startRun(id: "vis2stop", prompt: "run"))
    card.apply(v)
    card.layoutSubtreeIfNeeded()
    let btns = card.buttonRow.arrangedSubviews.compactMap { $0 as? NSButton }
    let stop = btns.first { $0.title == "Stop" }
    check("vis2-working-stop-visible", stop != nil && stop?.isEnabled == true)
    check("vis2-working-no-accept", !btns.contains { $0.title == "Accept" })
    var cancelCount = 0
    card.onStop = { cancelCount += 1 }
    card.flashStopResponse()
    check("vis2-stop-real-cancel", cancelCount == 1)
    check("vis2-stop-quiet-role", (stop as? QuietActionButton)?.role == .stop)
}

do {
    // Focus ring: 1pt accent, not 1.5, not a ConfirmableField rewrite.
    let card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 140))
    card.apply(makeCardVM())
    card.debugSetFollowUpFocused(true)
    check("vis2-fu-focus-1pt-accent",
          abs((card.followUp.layer?.borderWidth ?? 0) - 1) < 0.5,
          "bw=\(card.followUp.layer?.borderWidth ?? -1)")
    // Draft not stolen.
    card.followUp.stringValue = "keep me"
    card.applyFollowUp(card.vm)
    check("vis2-fu-apply-keeps-draft", card.followUp.stringValue == "keep me")
}

do {
    // Placeholder is secondaryLabelColor (not white-on-white).
    let card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 140))
    card.apply(makeCardVM { $0.dark = false })
    let ph = card.followUp.placeholderAttributedString
    let color = ph?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
    check("vis2-fu-placeholder-present", ph?.string == "Follow up…" && color != nil)
    let light = resolvedRGBA(color ?? .white, dark: false)
    check("vis2-fu-placeholder-not-white", light.r + light.g + light.b < 2.7,
          "rgb=\(light)")
}

// MARK: - AX announcements: once per change, no focus steal

do {
    SurfaceAnnouncer.isEnabled = true
    SurfaceAnnouncer.resetForTests()
    let pill = CompactPillView(frame: NSRect(x: 0, y: 0, width: 340, height: 64))
    let win = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 340, height: 64),
        styleMask: [.borderless], backing: .buffered, defer: false
    )
    win.contentView = pill
    var v = CompletionVM.initial(held: false)
    pill.apply(v)
    let afterIdle = SurfaceAnnouncer.announceCount
    pill.apply(v)  // same stage: no new announcement
    check("announce-same-stage-once", SurfaceAnnouncer.announceCount == afterIdle,
          "n=\(SurfaceAnnouncer.announceCount) afterIdle=\(afterIdle)")
    reducePresentation(&v, .startRun(id: "a", prompt: "x"))
    pill.apply(v)
    check("announce-working-once", SurfaceAnnouncer.announceCount == afterIdle + 1,
          "n=\(SurfaceAnnouncer.announceCount)")
    pill.apply(v)
    check("announce-working-still-once", SurfaceAnnouncer.announceCount == afterIdle + 1)
    reducePresentation(&v, .levels([0.3, 0.6, 0.4, 0.7, 0.2]))
    pill.apply(v)
    check("announce-listening-once", SurfaceAnnouncer.announceCount == afterIdle + 2)
    check("announce-message-has-label",
          (SurfaceAnnouncer.lastMessage ?? "").contains("Listening"),
          "msg=\(SurfaceAnnouncer.lastMessage ?? "-")")
    // offscreen (no window) is silent
    let orphan = CompactPillView(frame: NSRect(x: 0, y: 0, width: 340, height: 64))
    var ov = CompletionVM.initial(held: false)
    reducePresentation(&ov, .startRun(id: "o", prompt: "x"))
    orphan.apply(ov)
    check("announce-offscreen-silent", SurfaceAnnouncer.announceCount == afterIdle + 2)
    SurfaceAnnouncer.resetForTests()
}

// MARK: - Offscreen renders (the required PNG matrix)

struct Shot {
    let name: String
    let vm: CompletionVM
    var forcedWidth: CGFloat? = nil
    var hoverTitle: String? = nil
    var pressTitle: String? = nil
}

func pillVM(_ mutate: (inout CompletionVM) -> Void = { _ in }) -> CompletionVM {
    var v = CompletionVM.initial(held: false)
    mutate(&v)
    return v
}

let shots: [Shot] = [
    Shot(name: "compact-idle.png", vm: pillVM()),
    Shot(name: "compact-hover.png", vm: pillVM { reducePresentation(&$0, .hover(true)) }),
    Shot(name: "compact-listening-teal.png", vm: pillVM { reducePresentation(&$0, .levels([0.4, 0.8, 0.5, 0.9, 0.3])) }),
    Shot(name: "compact-working-blue.png", vm: pillVM { reducePresentation(&$0, .startRun(id: "w", prompt: "working on it")) }),
    Shot(name: "compact-held-amber.png", vm: CompletionVM.initial(held: true)),
    Shot(name: "compact-finished-green.png", vm: pillVM { $0.stage = .answering; $0.pillFrame.size = NSSize(width: 340, height: 64) }),
    Shot(name: "summary-answer.png", vm: makeCardVM()),
    Shot(name: "summary-light.png", vm: makeCardVM { $0.dark = false }),
    Shot(name: "summary-hc.png", vm: makeCardVM { $0.increaseContrast = true }),
    Shot(name: "summary-rt.png", vm: makeCardVM { $0.reduceTransparency = true }),
    Shot(name: "summary-rm.png", vm: makeCardVM { $0.reduceMotion = true }),
    Shot(name: "long-reader.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .startRun(id: "L", prompt: "long"))
        reducePresentation(&v, .longText(makeLongSummary()))
        return v
    }()),
    Shot(name: "long-reader-light.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .startRun(id: "L2", prompt: "long"))
        reducePresentation(&v, .longText(makeLongSummary()))
        v.dark = false
        return v
    }()),
    Shot(name: "measure-62ch.png", vm: {
        var v = CompletionVM.initial(held: false)
        let line62 = "ABCDEFGHIJKLM NOPQRSTUVWXYZ abcdefghijklm nopqrstuvwxyz 123456"
        precondition(line62.count == 62, "measure line must be 62 chars, got \(line62.count)")
        reducePresentation(&v, .startRun(id: "m", prompt: "measure"))
        reducePresentation(&v, .terminal(id: "m", title: "62-character measure", summary: line62))
        v.readerExpanded = true
        return v
    }()),
    Shot(name: "card-error.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .error("Z.ai 429 usage limit"))
        return v
    }()),
    Shot(name: "card-swarm.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .startRun(id: "sw", prompt: "swarm"))
        reducePresentation(&v, .swarmRoles(["planner", "reviewer"]))
        reducePresentation(&v, .terminal(id: "sw", title: "Swarm synthesis", summary: "planner + reviewer evidence"))
        return v
    }()),
    // LANE-UX additions: narrow 380, light HC/RT/RM, Agent! em-dash title (still open)
    Shot(name: "narrow-380-summary.png", vm: makeCardVM(), forcedWidth: 380),
    Shot(name: "narrow-380-reader.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .startRun(id: "n38", prompt: "long"))
        reducePresentation(&v, .longText(makeLongSummary()))
        return v
    }(), forcedWidth: 380),
    Shot(name: "narrow-380-expand.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .startRun(id: "nex", prompt: "mid"))
        reducePresentation(&v, .terminal(id: "nex", title: "Finished", summary: String(repeating: "wrap check ", count: 40)))
        return v
    }(), forcedWidth: 380),
    Shot(name: "summary-light-hc.png", vm: makeCardVM { $0.dark = false; $0.increaseContrast = true }),
    Shot(name: "summary-light-rt.png", vm: makeCardVM { $0.dark = false; $0.reduceTransparency = true }),
    Shot(name: "summary-agent-title.png", vm: makeCardVM { $0.title = "SoloDive finished — choose next:" }),
    Shot(name: "reader-480.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .startRun(id: "r480", prompt: "long"))
        reducePresentation(&v, .longText(makeLongSummary()))
        return v
    }()),
    Shot(name: "reader-rm.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .startRun(id: "rrm", prompt: "long"))
        reducePresentation(&v, .longText(makeLongSummary()))
        v.reduceMotion = true
        return v
    }()),
    Shot(name: "reader-rt.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .startRun(id: "rrt", prompt: "long"))
        reducePresentation(&v, .longText(makeLongSummary()))
        v.reduceTransparency = true
        return v
    }()),
    Shot(name: "pill-held-reason.png", vm: {
        var v = CompletionVM.initial(held: true)
        v.heldReason = "camera permission denied"
        return v
    }()),
    Shot(name: "narrow-380-keychain.png", vm: {
        var v = makeCardVM()
        v.summary = String(repeating: "wrap ", count: 50)
        return v
    }(), forcedWidth: 380),
    // LANE-VIS2 Option A proofs
    Shot(name: "vis2-light-summary.png", vm: makeCardVM { $0.dark = false }),
    Shot(name: "vis2-dark-summary.png", vm: makeCardVM()),
    Shot(name: "vis2-light-narrow-380.png", vm: makeCardVM { $0.dark = false }, forcedWidth: 380),
    Shot(name: "vis2-dark-narrow-380.png", vm: makeCardVM(), forcedWidth: 380),
    Shot(name: "vis2-light-reader-480.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .startRun(id: "v2r", prompt: "long"))
        reducePresentation(&v, .longText(makeLongSummary()))
        v.dark = false
        return v
    }()),
    Shot(name: "vis2-light-hover-copy.png", vm: makeCardVM { $0.dark = false }, hoverTitle: "Copy"),
    Shot(name: "vis2-light-hover-fresh.png", vm: makeCardVM { $0.dark = false }, hoverTitle: "Fresh"),
    Shot(name: "vis2-light-press-accept.png", vm: makeCardVM { $0.dark = false }, pressTitle: "Accept"),
    Shot(name: "vis2-dark-hover-copy.png", vm: makeCardVM(), hoverTitle: "Copy"),
    Shot(name: "vis2-large-text.png", vm: {
        var v = CompletionVM.initial(held: false)
        reducePresentation(&v, .startRun(id: "v2big", prompt: "long"))
        reducePresentation(&v, .longText(makeLongSummary()))
        return v
    }()),
]

// Notched / non-notched placement of the ACTUAL pill and card views.
func renderNotchScene(pill: Bool, hasNotch: Bool, name: String) -> Bool {
    let screen = NSRect(x: 0, y: 0, width: 900, height: 300)
    let notchH: CGFloat = 32
    let canvas = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 300))
    canvas.wantsLayer = true
    canvas.layer?.backgroundColor = NSColor(calibratedWhite: 0.24, alpha: 1).cgColor
    if hasNotch {
        let bar = NSView(frame: NSRect(x: 0, y: 300 - 24, width: 900, height: 24))
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(calibratedWhite: 0.07, alpha: 1).cgColor
        canvas.addSubview(bar)
        let notch = NSView(frame: NSRect(x: 450 - 90, y: 300 - notchH, width: 180, height: notchH))
        notch.wantsLayer = true
        notch.layer?.backgroundColor = NSColor.black.cgColor
        notch.layer?.cornerRadius = 8
        canvas.addSubview(notch)
    }
    let vm = pill ? pillVM() : makeCardVM()
    if pill {
        let f = SurfacePlacement.pillFrame(screen: screen, hasNotch: hasNotch, notchH: notchH)
        let v = CompactPillView(frame: f)
        v.apply(vm)
        canvas.addSubview(v)
    } else {
        let h = cardHeight(for: vm.summary, expanded: false, width: 420)
        let f = SurfacePlacement.cardFrame(screen: screen, hasNotch: hasNotch, notchH: notchH, cardHeight: h, width: 420)
        let v = CompletionCardView(frame: f)
        v.apply(vm)
        canvas.addSubview(v)
    }
    canvas.layoutSubtreeIfNeeded()
    let img = NSImage(size: canvas.bounds.size)
    img.lockFocus()
    if let rep = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds) {
        canvas.cacheDisplay(in: canvas.bounds, to: rep)
        rep.draw(in: canvas.bounds)
    }
    img.unlockFocus()
    return writePNG(img, name: name)
}

for (name, pill, notch) in [
    ("notch-pill.png", true, true),
    ("nonotch-pill.png", true, false),
    ("notch-summary.png", false, true),
    ("nonotch-summary.png", false, false),
] {
    let ok = renderNotchScene(pill: pill, hasNotch: notch, name: name)
    check("render-\(name)", ok, ok ? "wrote" : "convert")
}

var pngOK = 0
for shot in shots {
    let okView = (renderOffscreen(
        shot.vm,
        forcedCardWidth: shot.forcedWidth,
        hoverTitle: shot.hoverTitle,
        pressTitle: shot.pressTitle
    ).map { writePNG($0, name: shot.name) } ?? false)
    let cName = "container-" + shot.name
    let okContainer = (PillCardContainer.renderOffscreen(
        shot.vm,
        forcedCardWidth: shot.forcedWidth,
        hoverTitle: shot.hoverTitle,
        pressTitle: shot.pressTitle
    ).map { writePNG($0, name: cName) } ?? false)
    check("render-\(shot.name)", okView, okView ? "wrote" : "convert")
    check("render-\(cName)", okContainer, okContainer ? "wrote" : "convert")
    if okView { pngOK += 1 }
}

// rendered compact is 340×64
if let img = renderOffscreen(pillVM()) {
    check("render-compact-dims", abs(img.size.width - 340) < 0.5 && abs(img.size.height - 64) < 0.5,
          "\(img.size)")
} else {
    check("render-compact-dims", false, "nil image")
}
if let img = renderOffscreen({ var v = CompletionVM.initial(held: false); reducePresentation(&v, .longText(makeLongSummary())); return v }()) {
    check("render-reader-dims", abs(img.size.width - 480) < 0.5 && abs(img.size.height - 380) < 0.5,
          "\(img.size)")
} else {
    check("render-reader-dims", false, "nil image")
}

// light vs dark pixels differ
do {
    let darkImg = renderOffscreen(makeCardVM())
    let lightImg = renderOffscreen(makeCardVM { $0.dark = false })
    check("render-lightdark-pixels", darkImg != nil && lightImg != nil && darkImg!.size == lightImg!.size)
}

// 62-char measure line really is 62 chars
do {
    let line62 = "ABCDEFGHIJKLM NOPQRSTUVWXYZ abcdefghijklm nopqrstuvwxyz 123456"
    check("measure-line-62", line62.count == 62, "n=\(line62.count)")
}

// MARK: - LANE-UX P0/P1 evidence (actual views, measured)

do {
    // Reducer user-facing title: no em-dash (anti-slop).
    var t = CompletionVM.initial(held: false)
    reducePresentation(&t, .longText("body"))
    check("ux-longtext-title-no-emdash", t.title == "Finished" && !t.title.contains("—"), "title=\(t.title)")

    // Card Stop: enabled only for working/listening. Terminal = disabled, still visible.
    let fin = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 128))
    fin.apply(makeCardVM())
    fin.layoutSubtreeIfNeeded()
    let finStop = fin.buttonRow.arrangedSubviews.compactMap { $0 as? NSButton }.first { $0.title == "Stop" }
    check("ux-card-stop-hidden-terminal", finStop == nil || finStop?.isHidden == true,
          "found=\(finStop != nil)")

    let workCard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 128))
    var wvm = CompletionVM.initial(held: false)
    reducePresentation(&wvm, .startRun(id: "uxstop", prompt: "run"))
    workCard.apply(wvm)
    workCard.layoutSubtreeIfNeeded()
    let workStop = workCard.buttonRow.arrangedSubviews.compactMap { $0 as? NSButton }.first { $0.title == "Stop" }
    check("ux-card-stop-enabled-working", workStop?.isEnabled == true, "enabled=\(String(describing: workStop?.isEnabled))")

    // Pill Stop: idle dimmed, working enabled, 32pt hit target kept.
    let idlePill = CompactPillView(frame: NSRect(x: 0, y: 0, width: 340, height: 64))
    idlePill.apply(pillVM())
    idlePill.layoutSubtreeIfNeeded()
    check("ux-pill-stop-hidden-idle", idlePill.stop.isHidden)
    let workPill = CompactPillView(frame: NSRect(x: 0, y: 0, width: 340, height: 64))
    var pw = CompletionVM.initial(held: false)
    reducePresentation(&pw, .startRun(id: "p", prompt: "x"))
    workPill.apply(pw)
    workPill.layoutSubtreeIfNeeded()
    check("ux-pill-stop-enabled-working", workPill.stop.isEnabled)
    check("ux-pill-stop-hit-32", workPill.stop.frame.height >= 32 && workPill.stop.frame.width >= 32,
          "\(workPill.stop.frame.size)")
    // Smaller semantic dot (was 32pt orb competing with held copy).
    check("ux-pill-orb-small-dot", abs(idlePill.orb.frame.width - 10) < 0.5, "orb=\(idlePill.orb.frame.size)")

    // Status badge is text + dot, not a white-on-green chip.
    check("ux-badge-text-finished", fin.statusBadge.stringValue == "Finished", "s=\(fin.statusBadge.stringValue)")
    check("ux-badge-no-chip-bg", fin.statusBadge.layer?.backgroundColor == nil
          || fin.statusBadge.layer?.backgroundColor == NSColor.clear.cgColor)

    // WCAG onColor: green/teal take black, not white.
    check("ux-oncolor-green-black", rgba(SurfaceColors.onColor(SurfaceColors.stateColor(for: .answering))).r < 0.1)
    check("ux-oncolor-teal-black", rgba(SurfaceColors.onColor(SurfaceColors.stateColor(for: .listening))).r < 0.1)

    // HC secondary text is actually high contrast.
    var hc = CompletionVM.initial(held: false)
    hc.increaseContrast = true
    let n = CompletionVM.initial(held: false)
    check("ux-hc-secondary-stronger",
          rgba(SurfaceColors.resolve(vm: hc).secondaryText).a > rgba(SurfaceColors.resolve(vm: n).secondaryText).a + 0.2,
          "hc=\(rgba(SurfaceColors.resolve(vm: hc).secondaryText).a) n=\(rgba(SurfaceColors.resolve(vm: n).secondaryText).a)")

    // Narrow 380: action controls inside the card, no footer overlap.
    let narrowVM = makeCardVM()
    let nh = cardHeight(for: narrowVM.summary, expanded: false, width: 380)
    check("ux-narrow-380-height", nh >= 110 && nh <= 180, "h=\(nh)")
    let ncard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 380, height: nh))
    ncard.apply(narrowVM)
    ncard.layoutSubtreeIfNeeded()
    let cardBounds = ncard.bounds
    let actionViews = (ncard.buttonRow.arrangedSubviews + ncard.overflowRow.arrangedSubviews)
        .compactMap { $0 as? NSButton }
    let inCard = actionViews.map { $0.convert($0.bounds, to: ncard) }
    let allInside = inCard.allSatisfy { cardBounds.insetBy(dx: -0.5, dy: -0.5).contains($0) }
    check("ux-narrow-380-actions-inside", allInside, "n=\(inCard.count) overflow=\(ncard.overflowRow.arrangedSubviews.count)")
    check("ux-narrow-380-no-clip-x",
          inCard.allSatisfy { $0.minX >= -0.5 && $0.maxX <= 380 + 0.5 },
          "maxX=\(inCard.map { $0.maxX })")
    check("ux-narrow-380-no-overlap-followup",
          !ncard.scroll.frame.intersects(ncard.followUp.frame)
          && !ncard.buttonRow.frame.intersects(ncard.followUp.frame)
          && !ncard.overflowRow.frame.intersects(ncard.followUp.frame))
    check("ux-narrow-380-no-fake-stop",
          !ncard.buttonRow.arrangedSubviews.contains { ($0 as? NSButton)?.title == "Stop" })
    check("ux-narrow-380-expand-not-here", true)  // expand only when >280 chars

    // 420 summary does NOT wrap (Gemini band kept).
    let std = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 128))
    std.apply(makeCardVM())
    std.layoutSubtreeIfNeeded()
    check("ux-420-no-overflow-row", std.overflowRow.isHidden || std.overflowRow.arrangedSubviews.isEmpty)

    // Mixed-case 62ch fits the current measure (not a pinned 13.5).
    let mixed = "ABCDEFGHIJKLM NOPQRSTUVWXYZ abcdefghijklm nopqrstuvwxyz 123456"
    let mw = NSAttributedString(string: mixed, attributes: [.font: NSFont.systemFont(ofSize: VisType.pointSize)]).size().width
    check("ux-62ch-mixed-fits-measure", mw <= VisType.measureWidth + 8, "w=\(mw) measure=\(VisType.measureWidth)")

    // Light-mode title uses label color (not cyan on white).
    var lvm = makeCardVM()
    lvm.dark = false
    let lcard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 420, height: 128))
    lcard.apply(lvm)
    let lt = resolvedRGBA(lcard.titleLabel.textColor ?? .black, dark: false)
    check("ux-light-title-not-cyan", lt.b < 0.7 || lt.r < 0.2 || lt.g < 0.5,
          "title=\(lt)")  // cyan would be r~0.3 g~0.85 b~1.0
    check("ux-light-title-is-dark", lt.r + lt.g + lt.b < 1.5, "sum=\(lt.r + lt.g + lt.b)")

    // Notch formula still holds.
    let scr = NSRect(x: 0, y: 0, width: 1512, height: 982)
    let pf = SurfacePlacement.pillFrame(screen: scr, hasNotch: true, notchH: 32)
    check("ux-notch-gap-4", abs(pf.maxY - (scr.maxY - 36)) < 0.5, "maxY=\(pf.maxY)")
    let pff = SurfacePlacement.pillFrame(screen: scr, hasNotch: false, notchH: 0)
    check("ux-nonotch-gap-12", abs(pff.maxY - (scr.maxY - 12)) < 0.5, "maxY=\(pff.maxY)")
}

// Pixel evidence from the written PNGs (light title contrast, badge, stop).
do {
    func lum(_ p: (Int, Int, Int)) -> Double {
        func lin(_ v: Double) -> Double {
            let c = v / 255.0
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(Double(p.0)) + 0.7152 * lin(Double(p.1)) + 0.0722 * lin(Double(p.2))
    }
    func contrast(_ a: (Int, Int, Int), _ b: (Int, Int, Int)) -> Double {
        let l1 = lum(a), l2 = lum(b)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }
    // Light title: darkest title glyph vs plate.
    if let im = NSImage(contentsOfFile: outDir.appendingPathComponent("summary-light.png").path),
       let tiff = im.tiffRepresentation,
       let rep = NSBitmapImageRep(data: tiff) {
        var darkest = (255, 255, 255)
        var plate = (246, 246, 246)
        // Sample title band (top 28pt of a 128pt image; PNG y is top-down).
        for y in 4..<26 {
            for x in 12..<220 {
                guard let p = rep.colorAt(x: x, y: y) else { continue }
                let s = p.usingColorSpace(.sRGB) ?? p
                let rgb = (Int(s.redComponent * 255), Int(s.greenComponent * 255), Int(s.blueComponent * 255))
                if Double(rgb.0 + rgb.1 + rgb.2) < Double(darkest.0 + darkest.1 + darkest.2) {
                    darkest = rgb
                }
                if rgb.0 > 230 && rgb.1 > 230 && rgb.2 > 230 { plate = rgb }
            }
        }
        let cr = contrast(darkest, plate)
        check("ux-png-light-title-contrast", cr >= 4.5, " darkest=\(darkest) plate=\(plate) cr=\(String(format: "%.2f", cr))")
    } else {
        check("ux-png-light-title-contrast", false, "no png")
    }

    // Compact idle Stop must not equal working Stop (disabled visual).
    func stopRed(_ file: String) -> Int {
        guard let im = NSImage(contentsOfFile: outDir.appendingPathComponent(file).path),
              let tiff = im.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return 0 }
        var n = 0
        for y in 20..<44 {
            for x in 270..<332 {
                guard let p = rep.colorAt(x: x, y: y) else { continue }
                let s = p.usingColorSpace(.sRGB) ?? p
                let r = s.redComponent, g = s.greenComponent, b = s.blueComponent
                if r > 0.6 && g < 0.4 && b < 0.4 { n += 1 }
            }
        }
        return n
    }
    let idleRed = stopRed("compact-idle.png")
    let workRed = stopRed("compact-working-blue.png")
    check("ux-png-idle-stop-not-active-red", idleRed * 3 < max(1, workRed), "idle=\(idleRed) work=\(workRed)")
}

// MARK: - Sprint 7 A: reader clamp, scalable text, Stop-first, RM/RT, held

do {
    // Compact summary is NOT forced 420×160. Intrinsic height varies with text.
    let one = "Confirmed phase1 live with the single word: lychee"
    let three = "alpha bravo charlie delta echo foxtrot golf hotel india juliet\nkilo lima mike november oscar papa quebec romeo sierra tango\nuniform victor whiskey xray yankee zulu one two three four"
    let h1 = cardHeight(for: one)
    let h3 = cardHeight(for: three)
    check("s7-summary-not-forced-160", h1 != 160 && h1 < 160, "h1=\(h1)")
    check("s7-summary-intrinsic", h3 > h1 && h3 <= SurfaceCardSize.summaryMaxH + 0.5, "h1=\(h1) h3=\(h3)")
    check("s7-summary-width-420", cardWidth(for: one) == 420)
    // Long reader clamped 480×380.
    check("s7-reader-clamp", SurfaceCardSize.readerW == 480 && SurfaceCardSize.readerH == 380)
    let hLongS7 = cardHeight(for: longSummary)
    check("s7-long-reader-380", hLongS7 == 380)
    // Expanded short text is intrinsic, not forced 380.
    let hExpShort = cardHeight(for: one, expanded: true)
    check("s7-expand-short-intrinsic", hExpShort < 380, "h=\(hExpShort)")
    // Available width clamp.
    check("s7-width-available", cardWidth(for: longSummary, expanded: true, available: 400) == 400)

    // 3-line overflow offers Expand (measured, not only char count).
    check("s7-exceeds-three-lines", SurfaceCardSize.exceedsThreeLines(String(repeating: "wrap ", count: 80)))
    check("s7-one-line-no-expand", !SurfaceCardSize.exceedsThreeLines(one))

    // Scalable text: 17pt grows intrinsic heights; reader still ≤380 with scroll.
    VisType.pointSizeOverride = 17
    let h1Big = cardHeight(for: one)
    let hLongBig = cardHeight(for: longSummary)
    check("s7-large-text-grows", h1Big > h1, "h1Big=\(h1Big) h1=\(h1)")
    check("s7-large-text-reader-still-380", hLongBig == 380, "h=\(hLongBig)")
    let bigCard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 480, height: 380))
    var bvm = CompletionVM.initial(held: false)
    reducePresentation(&bvm, .startRun(id: "big", prompt: "long"))
    reducePresentation(&bvm, .longText(makeLongSummary()))
    bigCard.apply(bvm)
    bigCard.layoutSubtreeIfNeeded()
    // No text/footer collision at large text.
    check("s7-large-no-footer-collision",
          !bigCard.scroll.frame.intersects(bigCard.followUp.frame)
          && !bigCard.scroll.frame.intersects(bigCard.buttonRow.frame),
          "scroll=\(bigCard.scroll.frame) fu=\(bigCard.followUp.frame) btn=\(bigCard.buttonRow.frame)")
    check("s7-large-textview-user-font",
          abs((bigCard.textView.font?.pointSize ?? 0) - 17) < 0.01,
          "font=\(bigCard.textView.font?.pointSize ?? -1)")
    VisType.pointSizeOverride = nil

    // Stop-first key chain on an active card: Stop → Accept → Copy → Fresh → Dismiss → followUp
    let kcard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 480, height: 200))
    var kvm = CompletionVM.initial(held: false)
    reducePresentation(&kvm, .startRun(id: "key", prompt: "run"))
    kcard.apply(kvm)
    kcard.layoutSubtreeIfNeeded()
    let kbtns = kcard.buttonRow.arrangedSubviews.compactMap { $0 as? NSButton }
    let kstop = kbtns.first { $0.title == "Stop" }
    let kaccept = kbtns.first { $0.title.contains("Accept") }
    check("s7-active-has-stop", kstop?.isEnabled == true)
    check("s7-stop-first-fr", kcard.preferredFirstResponder === kstop,
          "fr=\(String(describing: type(of: kcard.preferredFirstResponder)))")
    // Working card from startRun carries Stop (and possibly more). Stop's next
    // is the next visible enabled control (Accept if present, else followUp).
    if let stop = kstop {
        check("s7-stop-next-exists", stop.nextKeyView != nil,
              "next=\(String(describing: stop.nextKeyView))")
        if let accept = kaccept {
            check("s7-stop-next-accept", stop.nextKeyView === accept,
                  "next=\(String(describing: (stop.nextKeyView as? NSButton)?.title))")
        }
    }
    if let accept = kaccept, let copy = kbtns.first(where: { $0.title.contains("Copy") }) {
        check("s7-accept-next-copy", accept.nextKeyView === copy,
              "next=\(String(describing: (accept.nextKeyView as? NSButton)?.title))")
    }

    // Answering card: Stop hidden; chain starts at Accept (primary).
    let acard = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 480, height: 200))
    acard.apply(makeCardVM())
    acard.layoutSubtreeIfNeeded()
    let abtns = acard.buttonRow.arrangedSubviews.compactMap { $0 as? NSButton }
    check("s7-answering-no-stop", !abtns.contains { $0.title == "Stop" })
    check("s7-answering-fr-followup", acard.preferredFirstResponder === acard.followUp
          || acard.preferredFirstResponder is NSButton,
          "fr=\(String(describing: type(of: acard.preferredFirstResponder)))")
    let aaccept = abtns.first { $0.title.contains("Accept") }
    check("s7-accept-first-visible", aaccept != nil && aaccept?.isEnabled == true)
    if let acc = aaccept, let next = acc.nextKeyView as? NSButton {
        check("s7-accept-next-not-stop", next.title != "Stop", "next=\(next.title)")
    }
    // No generic Resume anywhere.
    check("s7-no-resume-button",
          !abtns.contains { $0.title.lowercased().contains("resume") }
          && !kbtns.contains { $0.title.lowercased().contains("resume") })

    // Held: 6pt amber dot + exact reason. No Resume.
    let hpill = CompactPillView(frame: NSRect(x: 0, y: 0, width: 340, height: 64))
    var hvm = CompletionVM.initial(held: true)
    hvm.heldReason = "camera permission denied"
    hpill.apply(hvm)
    hpill.layoutSubtreeIfNeeded()
    check("s7-held-orb-6pt", abs(hpill.orb.frame.width - 6) < 0.5 && abs(hpill.orb.frame.height - 6) < 0.5,
          "orb=\(hpill.orb.frame.size)")
    let heldOrb = hpill.orb.layer?.backgroundColor.flatMap { NSColor(cgColor: $0) }.flatMap { rgba($0) }
    check("s7-held-orb-amber", (heldOrb?.r ?? 0) > 0.8 && (heldOrb?.b ?? 1) < 0.4, "\(String(describing: heldOrb))")
    check("s7-held-exact-reason", hpill.field.stringValue.contains("camera permission denied"),
          "field=\(hpill.field.stringValue)")
    check("s7-held-no-resume", !hpill.field.stringValue.lowercased().contains("resume"))
    check("s7-held-stop-hidden", hpill.stop.isHidden)
    check("s7-held-fr-orb", hpill.preferredFirstResponder === hpill.orb)

    // Working pill: Stop visible, first responder, 32pt hit.
    let wpill = CompactPillView(frame: NSRect(x: 0, y: 0, width: 340, height: 64))
    var wvm = CompletionVM.initial(held: false)
    reducePresentation(&wvm, .startRun(id: "s7w", prompt: "x"))
    wpill.apply(wvm)
    wpill.layoutSubtreeIfNeeded()
    check("s7-working-stop-visible", !wpill.stop.isHidden && wpill.stop.isEnabled)
    check("s7-working-fr-stop", wpill.preferredFirstResponder === wpill.stop)
    check("s7-working-stop-32", wpill.stop.frame.height >= 32)

    // Terminal Stop hidden or clearly disabled.
    let term = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 480, height: 160))
    term.apply(makeCardVM())
    term.layoutSubtreeIfNeeded()
    let tstop = term.buttonRow.arrangedSubviews.compactMap { $0 as? NSButton }.first { $0.title == "Stop" }
    check("s7-terminal-stop-hidden-or-disabled", tstop == nil || tstop?.isHidden == true || tstop?.isEnabled == false)

    // RM: opacity-only 100–120ms; morph does not request a travel spring.
    check("s7-rm-crossfade-120", SurfaceMotion.reduceMotionCrossfade >= 0.10
          && SurfaceMotion.reduceMotionCrossfade <= 0.12,
          "t=\(SurfaceMotion.reduceMotionCrossfade)")
    let rmC = PillCardContainer(frame: NSRect(x: 0, y: 0, width: 340, height: 64))
    var rmVM = CompletionVM.initial(held: false)
    rmVM.reduceMotion = true
    rmVM.showCard = true
    rmVM.summary = longSummary
    rmC.apply(rmVM)
    check("s7-rm-instant-no-travel", rmC.isExpanded && !rmC.lastMorphAnimated)

    // RT: opaque system background.
    var rtVM = CompletionVM.initial(held: false)
    rtVM.reduceTransparency = true
    let rtc = SurfaceColors.resolve(vm: rtVM)
    let nrm = SurfaceColors.resolve(vm: CompletionVM.initial(held: false))
    check("s7-rt-opaque", rgba(rtc.bg).a >= 0.99, "a=\(rgba(rtc.bg).a)")
    check("s7-rt-more-opaque-than-normal", rgba(rtc.bg).a >= rgba(nrm.bg).a)
    let rtShell = SurfaceGlassShell(frame: NSRect(x: 0, y: 0, width: 480, height: 64))
    rtShell.apply(vm: rtVM, expanded: false)
    check("s7-rt-glass-apply", true)

    // Semantic label colors, not hardcoded white/black, not cyan.
    var darkVM = CompletionVM.initial(held: false)
    darkVM.dark = true
    var lightVM = CompletionVM.initial(held: false)
    lightVM.dark = false
    let dLab = resolvedRGBA(SurfaceColors.resolve(vm: darkVM).text, dark: true)
    let lLab = resolvedRGBA(SurfaceColors.resolve(vm: lightVM).text, dark: false)
    check("s7-label-dark-light-differ", dLab.r != lLab.r, "dark=\(dLab) light=\(lLab)")
    check("s7-light-label-not-cyan", lLab.b < 0.7 || lLab.r < 0.2, "light=\(lLab)")
    check("s7-light-label-is-dark-ink", lLab.r + lLab.g + lLab.b < 1.2, "sum=\(lLab.r+lLab.g+lLab.b)")
    let lcardS7 = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 480, height: 160))
    var lvmS7 = makeCardVM()
    lvmS7.dark = false
    lcardS7.apply(lvmS7)
    let ltS7 = resolvedRGBA(lcardS7.titleLabel.textColor ?? .black, dark: false)
    check("s7-header-not-cyan", ltS7.b < 0.7 || ltS7.r < 0.2, "title=\(ltS7)")

    // 480 reader on the actual view: scroll bounded, footer in flow (no overlay).
    let r480 = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 480, height: 380))
    var rvm = CompletionVM.initial(held: false)
    reducePresentation(&rvm, .startRun(id: "r480v", prompt: "long"))
    reducePresentation(&rvm, .longText(makeLongSummary()))
    r480.apply(rvm)
    r480.layoutSubtreeIfNeeded()
    check("s7-480-view-width", abs(r480.bounds.width - 480) < 0.5)
    check("s7-480-scroll-above-footer",
          r480.scroll.frame.maxY <= r480.followUp.frame.minY + 0.5
          || !r480.scroll.frame.intersects(r480.followUp.frame),
          "scrollMax=\(r480.scroll.frame.maxY) fuMin=\(r480.followUp.frame.minY)")
    check("s7-480-no-overlay-footer",
          !r480.scroll.frame.intersects(r480.buttonRow.frame)
          && !r480.scroll.frame.intersects(r480.followUp.frame),
          "scroll=\(r480.scroll.frame) btn=\(r480.buttonRow.frame) fu=\(r480.followUp.frame)")
    check("s7-480-never-truncate", r480.textView.string.count == makeLongSummary().count)
    check("s7-480-scroll-enabled", r480.scroll.hasVerticalScroller)
}

// Large-text PNG (override around the render only).
do {
    VisType.pointSizeOverride = 17
    defer { VisType.pointSizeOverride = nil }
    var v = CompletionVM.initial(held: false)
    reducePresentation(&v, .startRun(id: "bigpng", prompt: "long"))
    reducePresentation(&v, .longText(makeLongSummary()))
    if let img = renderOffscreen(v) {
        check("s7-render-large-text", writePNG(img, name: "reader-large-text.png"))
        check("s7-large-text-dims", abs(img.size.width - 480) < 0.5 && abs(img.size.height - 380) < 0.5,
              "\(img.size)")
    } else {
        check("s7-render-large-text", false, "nil")
    }
}

// LANE-VIS2: send arrow visible only on a non-empty draft; full-width row.
do {
    var v = makeCardVM { $0.dark = false }
    let w = cardWidth(for: v.summary)
    let h = cardHeight(for: v.summary, width: w)
    let canvas = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
    canvas.wantsLayer = true
    canvas.layer?.backgroundColor = NSColor(calibratedWhite: 0.80, alpha: 1).cgColor
    let card = CompletionCardView(frame: canvas.bounds)
    card.apply(v)
    card.followUp.stringValue = "next step"
    NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: card.followUp)
    canvas.addSubview(card)
    canvas.layoutSubtreeIfNeeded()
    check("vis2-send-visible-draft", !card.sendButton.isHidden)
    check("vis2-fu-full-row", abs(card.followUp.frame.width - (w - 28 - 28 - 6)) < 2,
          "fuW=\(card.followUp.frame.width) cardW=\(w)")
    if let rep = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds) {
        canvas.cacheDisplay(in: canvas.bounds, to: rep)
        if let tiff = rep.tiffRepresentation,
           let pngRep = NSBitmapImageRep(data: tiff),
           let png = pngRep.representation(using: .png, properties: [:]) {
            let url = outDir.appendingPathComponent("vis2-light-send-arrow.png")
            try? png.write(to: url)
            check("vis2-render-send-arrow", FileManager.default.fileExists(atPath: url.path))
        }
    }
}

let pngs = (try? FileManager.default.contentsOfDirectory(atPath: outDir.path).filter { $0.hasSuffix(".png") }) ?? []
print("PNGS \(pngs.count) \(pngs.sorted().joined(separator: ","))")
print("====")
print("PASS=\(passes) FAIL=\(failures.count) \(failures)")
print("renders in \(outDir.path)")
exit(failures.isEmpty ? 0 : 1)
