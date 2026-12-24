import AppKit
import QuartzCore

enum Brand {
    static let name = "SoloDive"
    static let subtitle = "Built on Agent! Framework"
}

// MARK: - Stage

enum AgentStage: String, Equatable {
    case held, idle, hover, listening, transcribing, working, answering, ready
    case paused, interrupted, awaitingApproval, error
}

// MARK: - Surface morph state machine (pure, testable)

enum SurfaceMorphPhase: String, Equatable {
    case pill
    case toCard
    case card
    case toPill
}

struct MorphMachine: Equatable {
    var phase: SurfaceMorphPhase = .pill
    var reduceMotion: Bool = false

    var isCardVisible: Bool { phase == .card || phase == .toCard }
    var isPillVisible: Bool { phase == .pill || phase == .toPill }
    var isAnimating: Bool { phase == .toCard || phase == .toPill }

    mutating func expand() {
        switch phase {
        case .pill, .toPill:
            phase = reduceMotion ? .card : .toCard
        case .toCard, .card:
            break
        }
    }

    mutating func collapse() {
        switch phase {
        case .card, .toCard:
            phase = reduceMotion ? .pill : .toPill
        case .pill, .toPill:
            break
        }
    }

    mutating func settle() {
        if phase == .toCard { phase = .card }
        if phase == .toPill { phase = .pill }
    }

    mutating func setReduceMotion(_ on: Bool) {
        reduceMotion = on
        // Reduce-motion mid-flight snaps to the target frame (no Timer reveal).
        if on { settle() }
    }
}

// MARK: - VM

struct CompletionVM: Equatable {
    var stage: AgentStage = .idle
    var title: String = ""
    var summary: String = ""
    var showCard: Bool = false
    var buttons: [String] = []
    var reduceMotion: Bool = false
    var reduceTransparency: Bool = false
    var increaseContrast: Bool = false
    var dark: Bool = true
    var cardFrame: NSRect = NSRect(x: 0, y: 0, width: 520, height: 180)
    var pillFrame: NSRect = NSRect(x: 0, y: 0, width: 340, height: 64)
    var consumed: Set<String> = []
    var presentCount: Int = 0
    var lastReject: String? = nil
    var held: Bool = false
    var error: String? = nil
    var longText: Bool = false
    var armedRunID: String? = nil
    var fixture: Bool = false
    var levels: [CGFloat] = []  // synthetic waveform, not real mic
    var hover: Bool = false
    var pressed: Bool = false
    var swarmRoles: [String] = []  // planner/reviewer labels
    var morph = MorphMachine()
    /// LANE-VIS: user/AX requested the long reader (never truncate; expand instead).
    /// Does not touch arming, hold, or one-shot follow-up.
    var readerExpanded: Bool = false
    /// Exact hold reason. Never a generic Resume. Set upstream; Presentation
    /// never invents a reason. Nil keeps the existing "Held (safety)" copy.
    var heldReason: String? = nil

    static func initial(held: Bool) -> CompletionVM {
        var s = CompletionVM()
        s.held = held
        s.stage = held ? .held : .idle
        // No fake RMS. Quiet zeros until a real (or test-injected) sample arrives.
        s.levels = GlyphLevels.quiet
        return s
    }
}

enum PresentationEvent: Equatable {
    case startRun(id: String, prompt: String)
    case terminal(id: String, title: String, summary: String)
    case accept
    case dismiss
    case reopen
    case resize(width: CGFloat, height: CGFloat)
    case longText(String)
    case reduceMotion(Bool)
    case reduceTransparency(Bool)
    case increaseContrast(Bool)
    case appearance(dark: Bool)
    case displayChanged(screenW: CGFloat, screenH: CGFloat)
    case cancel
    case error(String)
    case held
    case hover(Bool)
    case press(Bool)
    case levels([CGFloat])
    case swarmRoles([String])
    case pillDrag(x: CGFloat, y: CGFloat)
    case morphSettled
    /// Present a card without requiring startRun arming (reopen / preflight / screen).
    case presentNow(title: String, summary: String)
    /// LANE-VIS: expand / collapse the long reader. Additive; no hold/arming change.
    case expandReader(Bool)
}

func reducePresentation(_ s: inout CompletionVM, _ ev: PresentationEvent) {
    switch ev {
    case .startRun(let id, let prompt):
        if s.held || s.stage == .held { s.lastReject = "held"; return }
        s.armedRunID = id
        s.stage = .working
        s.title = "Working…"
        s.summary = prompt
        s.showCard = false
        s.buttons = ["Stop"]
        s.error = nil
        s.lastReject = nil
        s.readerExpanded = false
        s.morph.reduceMotion = s.reduceMotion
        s.morph.collapse()
    case .terminal(let id, let title, let summary):
        if s.held || s.stage == .held { s.lastReject = "held"; return }
        guard s.armedRunID == id else { s.lastReject = "not-armed"; return }
        guard !s.consumed.contains(id) else { s.lastReject = "duplicate"; return }
        s.consumed.insert(id)
        s.title = title
        s.summary = summary
        s.showCard = true
        s.stage = .answering
        s.buttons = s.fixture ? ["Accept", "Dismiss"] : ["Accept", "Fresh", "Copy"]
        s.presentCount += 1
        s.longText = summary.count > 800
        s.error = nil
        s.lastReject = nil
        s.readerExpanded = s.longText  // never truncate: long results open in the reader
        s.morph.reduceMotion = s.reduceMotion
        s.morph.expand()
    case .accept, .dismiss:
        // Accept during working/listening is Stop, not orphan-the-run.
        if s.stage == .working || s.stage == .listening {
            s.stage = .interrupted
            s.showCard = false
            s.buttons = ["Stop"]
            s.armedRunID = nil
            s.readerExpanded = false
            s.morph.reduceMotion = s.reduceMotion
            s.morph.collapse()
            return
        }
        s.showCard = false
        s.buttons = []
        s.stage = s.held ? .held : .ready
        s.armedRunID = nil
        s.readerExpanded = false
        s.morph.reduceMotion = s.reduceMotion
        s.morph.collapse()
    case .reopen:
        if s.held || s.stage == .held { s.lastReject = "held"; return }
        guard !s.summary.isEmpty || !s.title.isEmpty else {
            s.lastReject = "reopen-empty"
            return
        }
        s.showCard = true
        s.stage = .answering
        s.buttons = s.fixture ? ["Accept", "Dismiss"] : ["Accept", "Fresh", "Copy"]
        s.morph.reduceMotion = s.reduceMotion
        s.morph.expand()
    case .resize(let w, let h):
        s.cardFrame = NSRect(x: s.cardFrame.minX, y: s.cardFrame.minY, width: max(240, w), height: max(80, h))
    case .longText(let text):
        if s.held || s.stage == .held { s.lastReject = "held"; return }
        s.summary = text
        s.title = "Finished"
        s.longText = true
        s.showCard = true
        s.stage = .answering
        s.buttons = s.fixture ? ["Accept", "Dismiss"] : ["Accept", "Fresh", "Copy"]
        s.readerExpanded = true
        s.morph.reduceMotion = s.reduceMotion
        s.morph.expand()
    case .reduceMotion(let on):
        s.reduceMotion = on
        s.morph.setReduceMotion(on)
    case .reduceTransparency(let on):
        s.reduceTransparency = on
    case .increaseContrast(let on):
        s.increaseContrast = on
    case .appearance(let dark):
        s.dark = dark
    case .displayChanged(let w, let h):
        s.cardFrame = NSRect(x: (w - s.cardFrame.width) / 2, y: h - s.cardFrame.height - 12, width: s.cardFrame.width, height: s.cardFrame.height)
        s.pillFrame = NSRect(x: (w - s.pillFrame.width) / 2, y: h - s.pillFrame.height - 4, width: s.pillFrame.width, height: s.pillFrame.height)
    case .cancel:
        s.armedRunID = nil
        s.stage = .interrupted
        s.showCard = false
        s.buttons = []
        s.readerExpanded = false
        s.morph.reduceMotion = s.reduceMotion
        s.morph.collapse()
    case .error(let e):
        s.stage = .error
        s.error = e
        s.title = "Error"
        s.summary = e
        s.showCard = true
        s.buttons = ["Dismiss"]
        s.armedRunID = nil
        s.readerExpanded = false
        s.morph.reduceMotion = s.reduceMotion
        s.morph.expand()
    case .held:
        s.held = true
        s.stage = .held
        s.showCard = false
        s.buttons = []
        s.armedRunID = nil
        s.readerExpanded = false
        s.morph.reduceMotion = s.reduceMotion
        s.morph.collapse()
    case .hover(let on):
        s.hover = on
        s.stage = s.showCard ? .answering : (s.held ? .held : (on ? .hover : .idle))
    case .press(let on):
        s.pressed = on
    case .levels(let l):
        s.levels = l
        if s.stage != .listening { s.stage = .listening }
    case .swarmRoles(let roles):
        s.swarmRoles = roles
    case .pillDrag(let x, let y):
        s.pillFrame.origin = NSPoint(x: x, y: y)
    case .morphSettled:
        s.morph.settle()
    case .presentNow(let title, let summary):
        // Reopen / preflight / screen reply. No arming required. Dedupe is upstream.
        // Safety hold stays inert: no card, no island, no resume.
        if s.held || s.stage == .held { s.lastReject = "held"; return }
        s.title = title
        s.summary = summary
        s.showCard = true
        s.stage = .answering
        s.buttons = s.fixture ? ["Accept", "Dismiss"] : ["Accept", "Fresh", "Copy"]
        s.longText = summary.count > 800
        s.readerExpanded = s.longText
        s.error = nil
        s.lastReject = nil
        s.morph.reduceMotion = s.reduceMotion
        s.morph.expand()
    case .expandReader(let on):
        // Additive presentation only. Hold, arming, one-shot follow-up untouched.
        // Hold must not be bypassed by an expand request.
        if s.held || s.stage == .held { s.lastReject = "held"; return }
        s.readerExpanded = on
        if on { s.showCard = true }
    }
}

// MARK: - Notch-attached placement (pure; no NSScreen in tests)

struct SurfacePlacement {
    /// Gemini compact card: ~340×64. Replaces the old 240×40 pill.
    static let pillWidth: CGFloat = 340
    static let pillHeight: CGFloat = 64
    /// Legacy width kept for existing cardFrame(screen:hasNotch:notchH:cardHeight:)
    /// call sites. Reader max is 480. Summary cards use summaryWidth.
    static let cardWidth: CGFloat = 480
    static let summaryWidth: CGFloat = 420
    static let readerWidth: CGFloat = 480

    /// Mission formula: top center, hasNotch ? notchH+4 : 12 below the screen top.
    static func topAnchorY(screen: NSRect, hasNotch: Bool, notchH: CGFloat) -> CGFloat {
        screen.maxY - (hasNotch ? notchH + 4 : 12)
    }

    static func pillFrame(screen: NSRect, hasNotch: Bool, notchH: CGFloat) -> NSRect {
        let top = topAnchorY(screen: screen, hasNotch: hasNotch, notchH: notchH)
        return NSRect(
            x: screen.midX - pillWidth / 2,
            y: top - pillHeight,
            width: pillWidth,
            height: pillHeight
        )
    }

    static func cardFrame(
        screen: NSRect,
        hasNotch: Bool,
        notchH: CGFloat,
        cardHeight: CGFloat,
        width: CGFloat
    ) -> NSRect {
        let top = topAnchorY(screen: screen, hasNotch: hasNotch, notchH: notchH)
        // Adapt to the visible frame (scaled text, small displays, external
        // monitors). Reader ideal is 480×380; never overflow the screen.
        let availW = max(280, screen.width - 24)
        let availH = max(120, (top - screen.minY) - 8)
        let w = min(max(240, width), availW)
        let h = min(max(80, cardHeight), availH)
        return NSRect(
            x: screen.midX - w / 2,
            y: top - h,
            width: w,
            height: h
        )
    }

    /// Legacy 4-arg form (reader width). New call sites should pass `width:`.
    static func cardFrame(
        screen: NSRect,
        hasNotch: Bool,
        notchH: CGFloat,
        cardHeight: CGFloat
    ) -> NSRect {
        cardFrame(screen: screen, hasNotch: hasNotch, notchH: notchH, cardHeight: cardHeight, width: cardWidth)
    }

    /// One surface: pill and card share top-anchor X center on the same panel.
    static func sharedTopCenter(screen: NSRect, hasNotch: Bool, notchH: CGFloat) -> NSPoint {
        NSPoint(x: screen.midX, y: topAnchorY(screen: screen, hasNotch: hasNotch, notchH: notchH))
    }
}

/// Gemini guardrail: a nil NSView.hitTest does NOT prove cross-app click-through
/// for a large transparent NSPanel. Pass-through must be proven before any
/// window-level ignoresMouseEvents is enabled. This flag is a compile-time
/// statement of the policy; the integrator owns the actual panel.
enum SurfaceClickThrough {
    static let assumeHitTestNilIsClickThrough = false
}

// MARK: - Typography (user-size NSFont.systemFont, 62ch measure, 1.45)

enum VisType {
    /// Test / AX override. Nil follows the user's system font size.
    /// Large-text proofs set this (e.g. 17) and must reset it after.
    nonisolated(unsafe) static var pointSizeOverride: CGFloat? = nil

    /// Body uses NSFont.systemFont of user size (dynamic type). Preferred
    /// reading band is 13–14pt. Larger user sizes are honored — a pinned
    /// 13.5 must not block large text. Floor is 13pt.
    static var pointSize: CGFloat {
        if let o = pointSizeOverride, o >= 9 { return o }
        let user = NSFont.systemFontSize
        return user >= 13 ? user : 13
    }

    static let lineHeightMultiple: CGFloat = 1.45
    static let measureCharacters = 62
    /// 62-character measure at the CURRENT body size, clamped to the 480pt
    /// reader maximum. Recalibrated when user size or the override changes.
    static var measureWidth: CGFloat {
        let font = NSFont.systemFont(ofSize: pointSize)
        let w = NSAttributedString(
            string: String(repeating: "n", count: measureCharacters),
            attributes: [.font: font]
        ).size().width
        return min(SurfaceCardSize.readerW, ceil(w))
    }

    static var lineHeight: CGFloat { pointSize * lineHeightMultiple }

    static var body: NSFont { .systemFont(ofSize: pointSize) }
    static var title: NSFont { .systemFont(ofSize: pointSize, weight: .semibold) }
    static var button: NSFont { .systemFont(ofSize: pointSize, weight: .medium) }
    static var caption: NSFont { .systemFont(ofSize: 11, weight: .medium) }

    static func paragraphStyle(alignment: NSTextAlignment = .left) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineHeightMultiple = lineHeightMultiple
        p.alignment = alignment
        p.lineBreakMode = .byWordWrapping
        return p
    }

    static func attributes(color: NSColor) -> [NSAttributedString.Key: Any] {
        [
            .font: body,
            .paragraphStyle: paragraphStyle(),
            .foregroundColor: color,
        ]
    }
}

// MARK: - Card sizing (compact / summary / long reader)

enum SurfaceCardSize {
    static let compactW: CGFloat = 340
    static let compactH: CGFloat = 64
    static let summaryW: CGFloat = 420
    /// Header + 8pt rhythm + follow-up + 32pt actions, without body.
    /// 10 + 18 + 8 + 8 + 28 + 8 + 32 + 10 = 122. 1-line body is 28 → 150 band.
    static let chromeH: CGFloat = 122
    /// Option A: 14pt horizontal card padding.
    static let padX: CGFloat = 14
    /// P0 reader clamp: MAX 480 wide / 380 tall. Compact summary is NOT
    /// forced to 420×160 — height is intrinsic from measured text, capped
    /// at 3 lines (more is an explicit Expand).
    static let readerW: CGFloat = 480
    static let readerH: CGFloat = 380
    /// Matches the reducer's longText threshold: substantive results never truncate.
    static let readerCharThreshold = 800
    /// Kept as a cheap prefilter; the real Expand gate is measured wrap > 3 lines.
    static let expandCharThreshold = 170

    static var summaryMinH: CGFloat { chromeH + VisType.lineHeight }
    static var summaryMaxH: CGFloat { chromeH + VisType.lineHeight * 3 }
    static var readerMinH: CGFloat { chromeH + VisType.lineHeight }

    static func isReader(_ summary: String, expanded: Bool) -> Bool {
        expanded || summary.count > readerCharThreshold
    }

    static func width(for summary: String, expanded: Bool = false, available: CGFloat? = nil) -> CGFloat {
        let ideal = isReader(summary, expanded: expanded) ? readerW : summaryW
        if let avail = available, avail >= 240 {
            return min(ideal, avail)
        }
        return ideal
    }

    /// Intrinsic wrapped height of `text` at the current body font.
    static func measuredBodyHeight(_ text: String, width: CGFloat) -> CGFloat {
        guard !text.isEmpty, width > 8 else { return VisType.lineHeight }
        let attr = NSAttributedString(
            string: text,
            attributes: [
                .font: VisType.body,
                .paragraphStyle: VisType.paragraphStyle(),
            ]
        )
        let b = attr.boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return ceil(b.height) + ceil(VisType.pointSize * 0.28)
    }

    /// True when the summary wraps past 3 lines at `width` (Expand, not clip).
    static func exceedsThreeLines(_ summary: String, width: CGFloat? = nil) -> Bool {
        guard !summary.isEmpty else { return false }
        let w = width ?? summaryW
        let measured = measuredBodyHeight(summary, width: max(40, w - padX * 2))
        return measured > VisType.lineHeight * 3 + 0.5
    }

    static func height(for summary: String, expanded: Bool = false, width: CGFloat? = nil) -> CGFloat {
        let w = width ?? self.width(for: summary, expanded: expanded)
        let contentW = max(40, w - padX * 2)
        let measured = measuredBodyHeight(summary, width: min(contentW, VisType.measureWidth))
        if isReader(summary, expanded: expanded) {
            // Intrinsic from text; bounded scroll above 380. Never a forced 230.
            let intrinsic = chromeH + measured
            return min(readerH, max(readerMinH, intrinsic))
        }
        // Compact: intrinsic up to 3 lines + chrome. Not a forced 420×160.
        let bodyH = min(VisType.lineHeight * 3, max(VisType.lineHeight, measured))
        let h = chromeH + bodyH
        return min(summaryMaxH, max(summaryMinH, h))
    }
}

/// Free functions kept for existing call sites (MorphTests / PreviewMain / AgentSBubble).
func cardHeight(for summary: String, expanded: Bool = false, width: CGFloat? = nil) -> CGFloat {
    SurfaceCardSize.height(for: summary, expanded: expanded, width: width)
}

func cardWidth(for summary: String, expanded: Bool = false, available: CGFloat? = nil) -> CGFloat {
    SurfaceCardSize.width(for: summary, expanded: expanded, available: available)
}

// MARK: - Motion (Gemini timings)

enum SurfaceMotion {
    case listening, working, held, finished, expand, stopResponse, error

    var duration: CFTimeInterval {
        switch self {
        case .listening: return 0.24
        case .working: return 0.22
        case .held: return 0.18
        case .finished: return 0.28
        case .expand: return 0.32
        case .stopResponse: return 0.14
        case .error: return 0.20
        }
    }

    /// SwiftUI-style spring (response, dampingFraction) where specified.
    var springResponse: Double? {
        switch self {
        case .listening: return 0.28
        case .working: return 0.24
        case .finished: return 0.34
        case .expand: return 0.36
        case .held, .stopResponse, .error: return nil  // ease-out / immediate
        }
    }

    var springDampingFraction: Double? {
        switch self {
        case .listening: return 0.82
        case .working: return 0.88
        case .finished: return 0.86
        case .expand: return 0.90
        case .held, .stopResponse, .error: return nil
        }
    }

    var usesEaseOut: Bool { self == .held }

    /// Convert SwiftUI spring(response, damping, mass=1) to CASpringAnimation
    /// stiffness/damping: k = m(2π/response)², c = 4πmζ/response.
    static func stiffness(response: Double, mass: Double = 1) -> CGFloat {
        CGFloat(mass * pow(2 * .pi / response, 2))
    }

    static func dampingCoeff(response: Double, dampingFraction: Double, mass: Double = 1) -> CGFloat {
        CGFloat(4 * .pi * mass * dampingFraction / response)
    }

    /// Reduce Motion: short crossfade or instant. No sweep, no pulse.
    static let reduceMotionCrossfade: CFTimeInterval = 0.12
}

// MARK: - Obsidian notch bridge

enum ObsidianBridge {
    static let height: CGFloat = 8
    static let tabWidth: CGFloat = 88
    static let hairline: CGFloat = 1

    static func tabRect(in bounds: NSRect) -> NSRect {
        NSRect(
            x: bounds.midX - tabWidth / 2,
            y: bounds.height - height,
            width: tabWidth,
            height: height
        )
    }

    static var obsidian: NSColor {
        NSColor(calibratedRed: 0.031, green: 0.035, blue: 0.047, alpha: 0.96)
    }

    /// Draws the dark bridge that visually joins the surface to the hardware notch.
    static func draw(in bounds: NSRect, accent: NSColor) {
        let clip = NSBezierPath(roundedRect: bounds, xRadius: min(16, bounds.height / 2), yRadius: min(16, bounds.height / 2))
        clip.addClip()
        obsidian.setFill()
        tabRect(in: bounds).fill()
        // Restrained accent hairline under the bridge — never color-only (label lives beside it).
        let line = NSRect(x: bounds.midX - tabWidth / 2 + 8, y: bounds.height - height - hairline, width: tabWidth - 16, height: hairline)
        accent.withAlphaComponent(0.55).setFill()
        line.fill()
    }
}

// MARK: - Appearance helpers

struct SurfaceColors {
    let bg: NSColor
    let border: NSColor
    let borderWidth: CGFloat
    let text: NSColor
    let secondaryText: NSColor
    let accent: NSColor
    let orb: NSColor
    let stop: NSColor
    let isDark: Bool
    /// State color with a mandatory text label (never color-only).
    let stateColor: NSColor
    let stateLabel: String

    static func resolve(vm: CompletionVM) -> SurfaceColors {
        let dark = vm.dark
        let hc = vm.increaseContrast
        // P0: semantic label colors. No hardcoded white/black text, no neon cyan.
        // Dynamic system colors resolve against the view appearance set in apply().
        let secondary = hc
            ? (dark ? NSColor.white : NSColor.black)
            : NSColor.secondaryLabelColor
        // Reduce Transparency → opaque system background.
        let bg: NSColor
        if vm.reduceTransparency {
            bg = NSColor.windowBackgroundColor
        } else {
            let alpha: CGFloat = dark ? 0.90 : 0.86
            let luma: CGFloat = dark ? 0.07 : 0.98
            bg = NSColor(white: luma, alpha: alpha)
        }
        let borderAlpha: CGFloat = hc ? (dark ? 0.92 : 0.85) : 1.0
        let border: NSColor = hc
            ? (dark
                ? NSColor.white.withAlphaComponent(borderAlpha)
                : NSColor.black.withAlphaComponent(borderAlpha))
            : .separatorColor
        let state = stateColor(for: vm.stage, highContrast: hc)
        return SurfaceColors(
            bg: bg,
            border: border,
            // P0 expression: 0.5pt neutral hairline (2pt only for high contrast).
            borderWidth: hc ? 2.0 : 0.5,
            text: .labelColor,
            secondaryText: secondary,
            accent: .controlAccentColor,
            orb: state,
            stop: .systemRed,
            isDark: dark,
            stateColor: state,
            stateLabel: stateLabel(for: vm.stage)
        )
    }

    /// Gemini: teal listening, blue working, amber held, green finished.
    /// Error stays red. Idle is obsidian-quiet. Labels ALWAYS accompany color.
    static func stateColor(for stage: AgentStage, highContrast: Bool = false) -> NSColor {
        let a: CGFloat = highContrast ? 1.0 : 0.94
        switch stage {
        case .listening, .transcribing:
            // teal
            return NSColor(calibratedRed: 0.05, green: 0.72, blue: 0.68, alpha: a)
        case .working:
            // blue
            return NSColor(calibratedRed: 0.16, green: 0.48, blue: 1.0, alpha: a)
        case .held, .interrupted, .paused, .awaitingApproval:
            // amber
            return NSColor(calibratedRed: 1.0, green: 0.70, blue: 0.12, alpha: a)
        case .answering, .ready:
            // green finished
            return NSColor(calibratedRed: 0.14, green: 0.74, blue: 0.36, alpha: a)
        case .error:
            return NSColor.systemRed.withAlphaComponent(a)
        case .hover:
            return .controlAccentColor
        default:
            // quiet obsidian-warm idle
            return NSColor(calibratedRed: 0.55, green: 0.58, blue: 0.62, alpha: 0.85)
        }
    }

    static func stateLabel(for stage: AgentStage) -> String {
        switch stage {
        case .held: return "Held"
        case .idle: return "Idle"
        case .hover: return "Ready"
        case .listening: return "Listening"
        case .transcribing: return "Composing"
        case .working: return "Working"
        case .answering: return "Finished"
        case .ready: return "Finished"
        case .paused: return "Paused"
        case .interrupted: return "Stopped"
        case .awaitingApproval: return "Waiting"
        case .error: return "Error"
        }
    }

    /// Text color on a state-color chip. WCAG relative luminance, not Rec.601.
    /// Green/teal chips take black (>=8:1). Blue/red take white.
    static func onColor(_ c: NSColor) -> NSColor {
        guard let s = c.usingColorSpace(.sRGB) else { return .black }
        func lin(_ v: CGFloat) -> CGFloat {
            v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let L = 0.2126 * lin(s.redComponent) + 0.7152 * lin(s.greenComponent) + 0.0722 * lin(s.blueComponent)
        let onWhite = (1.05) / (L + 0.05)
        let onBlack = (L + 0.05) / 0.05
        return onWhite >= onBlack ? NSColor.white : NSColor.black
    }

    static func warmOrb(_ vm: CompletionVM) -> NSColor {
        stateColor(for: vm.stage)
    }
}

// MARK: - AX announcements (once per change, no focus theft)

enum SurfaceAnnouncer {
    private(set) static var lastKey: String?
    private(set) static var announceCount = 0
    private(set) static var lastMessage: String?
    /// Tests / offscreen renders stay silent.
    static var isEnabled = true

    static func announceIfChanged(vm: CompletionVM, in view: NSView?) {
        guard isEnabled, view?.window != nil else { return }
        let key = "\(vm.stage)|\(vm.title)"
        guard key != lastKey else { return }
        lastKey = key
        announceCount += 1
        let msg = "\(SurfaceColors.stateLabel(for: vm.stage)). \(vm.title)"
        lastMessage = msg
        // Live-region style announcement. Does not make this view first responder.
        NSAccessibility.post(
            element: NSApplication.shared,
            notification: .announcementRequested,
            userInfo: [
                .announcement: msg,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    static func resetForTests() {
        lastKey = nil
        announceCount = 0
        lastMessage = nil
    }
}

// MARK: - Calm identity mark (Descending Aperture, not a generic glyph)

/// One calm identity mark for the card header. Parametric lower arc.
/// PNG 16/32 remain the menu-bar templates; this is the in-surface mark.
/// No glow, no sparkle, no rotation.
final class ApertureMarkView: NSView {
    var dark: Bool = true
    var tinted: Bool = false  // false = brand teal; true = current state color

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("SoloDive")
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let isDark = (superview as? CompletionCardView)?.vm.dark ?? dark
        let arc = DescendingAperture.path(in: bounds, lineWidth: 2.25)
        let col: NSColor
        if tinted, let vm = (superview as? CompletionCardView)?.vm {
            col = SurfaceColors.stateColor(for: vm.stage, highContrast: false)
        } else {
            col = GlyphPalette.arc(dark: isDark)
        }
        col.setStroke()
        arc.stroke()
    }
}

// MARK: - Compact pill (idle / hover / held / working / listening)

final class CompactPillView: NSView {
    let orb = NSButton(title: "", target: nil, action: nil)
    let field = NSTextField(labelWithString: "Ask SoloDive…")
    let stop = NSButton(title: "Stop", target: nil, action: nil)
    let wave = CALayer()
    var bars: [CALayer] = []
    var tracking = false
    var vm: CompletionVM = .initial(held: false)
    /// Whole-pill activate (expand to card). Stop is a separate 32pt+ control.
    var onActivate: (() -> Void)?
    var onStop: (() -> Void)?
    /// Always-visible Stop hit target: 64×32 (≥32pt).
    static let stopSize = NSSize(width: 64, height: 32)
    private(set) var stopResponseCount = 0
    private var stopRestore: DispatchWorkItem?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        orb.isBordered = false
        orb.wantsLayer = true
        orb.setAccessibilityLabel("Microphone or invoke")
        orb.target = self
        orb.action = #selector(orbClicked)
        addSubview(orb)
        field.isSelectable = false
        field.font = VisType.body
        field.setAccessibilityLabel("Status")
        addSubview(field)
        stop.isBordered = false
        stop.contentTintColor = .systemRed
        stop.font = VisType.button
        stop.setAccessibilityLabel("Stop")
        stop.target = self
        stop.action = #selector(stopClicked)
        // Always visible (Gemini). Enabled only when something can be stopped.
        stop.isHidden = false
        addSubview(stop)
        wave.backgroundColor = NSColor.clear.cgColor
        layer?.addSublayer(wave)
        for _ in 0..<5 {
            let b = CALayer()
            b.cornerRadius = 2
            b.isHidden = true
            wave.addSublayer(b)
            bars.append(b)
        }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    var canStop: Bool { vm.stage == .working || vm.stage == .listening }

    /// Stop-first Tab when a run is active. Idle/hover: orb is first.
    var preferredFirstResponder: NSView? {
        canStop ? stop : orb
    }

    /// Visible, enabled controls only. Active: Stop ↔ orb. Idle: orb ↔ field
    /// (hidden Stop is skipped by the key loop).
    func applyKeyViewChain() {
        if canStop {
            orb.nextKeyView = stop
            stop.nextKeyView = orb
            field.nextKeyView = stop
        } else {
            orb.nextKeyView = field
            field.nextKeyView = orb
            stop.nextKeyView = orb
        }
    }

    override func layout() {
        super.layout()
        let c = SurfaceColors.resolve(vm: vm)
        layer?.cornerRadius = bounds.height / 2
        layer?.borderWidth = c.borderWidth
        layer?.borderColor = c.border.cgColor
        let orbS: CGFloat = vm.stage == .held ? 6 : 10
        orb.frame = NSRect(x: 12, y: (bounds.height - orbS) / 2, width: orbS, height: orbS)
        orb.layer?.cornerRadius = orbS / 2
        let stopW = CompactPillView.stopSize.width
        let stopH = CompactPillView.stopSize.height
        stop.frame = NSRect(
            x: bounds.width - stopW - 8,
            y: (bounds.height - stopH) / 2,
            width: stopW,
            height: stopH
        )
        stop.layer?.cornerRadius = stopH / 2
        let listening = vm.stage == .listening || vm.stage == .transcribing
        if listening {
            field.frame = NSRect(x: 32, y: (bounds.height - 18) / 2, width: 96, height: 18)
            wave.frame = NSRect(x: 132, y: 12, width: max(36, bounds.width - 216), height: bounds.height - 24)
        } else {
            field.frame = NSRect(x: 32, y: (bounds.height - 18) / 2, width: max(40, bounds.width - 124), height: 18)
            wave.frame = NSRect(x: 32, y: 10, width: 80, height: bounds.height - 20)
        }
        layoutBars()
    }

    private func layoutBars() {
        let n = bars.count
        guard n > 0 else { return }
        let bw: CGFloat = 4
        let gap: CGFloat = 6
        let total = CGFloat(n) * bw + CGFloat(n - 1) * gap
        let x0 = wave.frame.width / 2 - total / 2
        for (i, b) in bars.enumerated() {
            // No 4pt floor. Quiet / missing samples are zero-height (hidden).
            // Fake RMS default is forbidden.
            let raw = vm.levels.indices.contains(i) ? CGFloat(vm.levels[i]) * wave.frame.height : 0
            let h = min(max(0, raw), max(0, wave.frame.height))
            b.frame = NSRect(x: x0 + CGFloat(i) * (bw + gap), y: (wave.frame.height - h) / 2, width: bw, height: h)
            b.isHidden = h < 0.5
        }
    }

    override func mouseEntered(with event: NSEvent) {
        tracking = true
        applyHover(true)
    }

    override func mouseExited(with event: NSEvent) {
        tracking = false
        applyHover(false)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if stop.frame.contains(p) { return }  // stop has its own action
        if vm.stage == .working || vm.stage == .listening {
            onStop?()
        } else {
            onActivate?()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        if vm.stage == .working || vm.stage == .listening {
            onStop?()
        } else {
            onActivate?()
        }
        return true
    }

    @objc private func orbClicked() {
        if vm.stage == .working || vm.stage == .listening {
            onStop?()
        } else {
            onActivate?()
        }
    }

    @objc private func stopClicked() {
        flashStopResponse()
        if canStop { onStop?() }
    }

    /// Stop visual response ≤ 140ms. Actual cancellation is verified separately
    /// upstream (Agent! path) — this is the visual acknowledgment only.
    func flashStopResponse() {
        stopResponseCount += 1
        stopRestore?.cancel()
        CATransaction.begin()
        CATransaction.setAnimationDuration(SurfaceMotion.stopResponse.duration)
        stop.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.88).cgColor
        stop.contentTintColor = .white
        CATransaction.commit()
        let restore = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stop.layer?.backgroundColor = NSColor.clear.cgColor
            self.stop.contentTintColor = .systemRed
        }
        stopRestore = restore
        DispatchQueue.main.asyncAfter(deadline: .now() + SurfaceMotion.stopResponse.duration, execute: restore)
    }

    private func applyHover(_ on: Bool) {
        var vm = self.vm
        reducePresentation(&vm, .hover(on))
        apply(vm)
    }

    func apply(_ vmIn: CompletionVM) {
        vm = vmIn
        appearance = NSAppearance(named: vm.dark ? .darkAqua : .aqua)
        let c = SurfaceColors.resolve(vm: vm)
        needsDisplay = true
        layer?.borderWidth = c.borderWidth
        layer?.borderColor = c.border.cgColor
        orb.layer?.backgroundColor = c.orb.cgColor
        field.textColor = c.text
        field.font = VisType.body
        // Always-visible Stop on an ACTIVE run. Terminal/hold: hidden (P0).
        // No fake Stop affordance when nothing can be cancelled.
        stop.isHidden = !canStop
        stop.isEnabled = canStop
        stop.contentTintColor = canStop ? .systemRed : c.secondaryText
        stop.layer?.borderWidth = canStop ? 1 : 0
        stop.layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.55).cgColor
        stop.setAccessibilityLabel("Stop")
        stop.setAccessibilityValue(canStop ? "Stop the current run" : "Nothing to stop")
        field.stringValue = {
            switch vm.stage {
            case .held:
                return vm.heldReason.map { "Held: \($0)" } ?? "Held (safety)"
            case .listening: return "Listening…"
            case .transcribing: return "Composing…"
            case .working: return "Working…"
            case .awaitingApproval: return "Waiting…"
            case .answering: return "Finished"
            case .error: return vm.error ?? "Error"
            case .interrupted: return "Stopped"
            case .hover: return Brand.name
            default: return Brand.name
            }
        }()
        let listening = vm.stage == .listening || vm.stage == .transcribing
        for b in bars {
            b.isHidden = !listening
            if listening {
                b.backgroundColor = c.stateColor.cgColor
            }
        }
        layoutBars()
        // VoiceOver: color never carries the state alone.
        setAccessibilityLabel("\(Brand.name) \(c.stateLabel). \(field.stringValue)")
        setAccessibilityRole(.group)
        setAccessibilityElement(true)
        // Held: 6pt amber dot is the orb; the exact reason is the field copy.
        // Never a generic Resume.
        if vm.stage == .held {
            setAccessibilityValue(vm.heldReason ?? "safety")
        } else {
            setAccessibilityValue(c.stateLabel)
        }
        applyKeyViewChain()
        SurfaceAnnouncer.announceIfChanged(vm: vm, in: self)
    }

    override func draw(_ dirtyRect: NSRect) {
        let c = SurfaceColors.resolve(vm: vm)
        c.bg.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        c.border.setStroke()
        let inset = c.borderWidth / 2
        let b = NSBezierPath(
            roundedRect: bounds.insetBy(dx: inset, dy: inset),
            xRadius: max(1, (bounds.height - c.borderWidth) / 2),
            yRadius: max(1, (bounds.height - c.borderWidth) / 2)
        )
        b.lineWidth = c.borderWidth
        b.stroke()
        ObsidianBridge.draw(in: bounds, accent: c.stateColor)
        super.draw(dirtyRect)
    }
}

// MARK: - Option A action controls (existing AppKit; no SwiftUI rewrite)

/// Quiet borderless text/icon control. `.secondaryLabelColor` at rest,
/// `.labelColor` on hover/press. No 16pt pill fill. No thick outline.
/// SF Symbol + 12pt label, image-leading. Hit target stays 32pt (MorphTests).
final class QuietActionButton: NSButton {
    enum Role { case secondary, stop }
    let role: Role
    private let originalTitle: String
    var isHovered = false
    var isPressed = false
    /// Narrow fallback: labeled accessible icon (AX label kept, text dropped).
    var iconOnly = false { didSet { updateVisual() } }

    init(title: String, symbol: String?, role: Role = .secondary) {
        self.role = role
        self.originalTitle = title
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 6
        font = NSFont.systemFont(ofSize: 12, weight: .medium)
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            imagePosition = .imageLeading
        }
        setAccessibilityLabel(title)
        updateVisual()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Lock the hit target to the 32pt row (MorphTests contract). ≥28.
    override var intrinsicContentSize: NSSize {
        let s = super.intrinsicContentSize
        return NSSize(width: max(32, s.width), height: 32)
    }

    /// Semantic tint only. No arbitrary hex. No perimeter chrome.
    func updateVisual() {
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.borderWidth = 0
        layer?.borderColor = NSColor.clear.cgColor
        imagePosition = iconOnly ? .imageOnly : .imageLeading
        let tint: NSColor
        switch role {
        case .secondary:
            tint = (isHovered || isPressed) ? .labelColor : .secondaryLabelColor
        case .stop:
            tint = .systemRed
        }
        contentTintColor = tint
        let f = font ?? NSFont.systemFont(ofSize: 12, weight: .medium)
        // imagePosition hides text when narrow; keep the canonical title.
        // Clearing attributedTitle also erased NSButton.title and could make
        // the icon-only action silently do nothing (including Insert).
        attributedTitle = NSAttributedString(
            string: originalTitle,
            attributes: [.foregroundColor: tint, .font: f]
        )
        if role == .stop, isPressed {
            // ≤140ms visual acknowledgment. Real cancel is onStop.
            layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.88).cgColor
            contentTintColor = .white
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateVisual()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateVisual()
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        updateVisual()
        super.mouseDown(with: event)
        isPressed = false
        updateVisual()
    }
}

/// One restrained primary. Accent fill, 6pt continuous corners, white label.
/// Not a 16pt pill. Height is owned by the row (32pt hit target).
final class PrimaryActionButton: NSButton {
    var isHovered = false
    var isPressed = false

    init(title: String) {
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        wantsLayer = true
        font = VisType.button
        bezelColor = .controlAccentColor
        setAccessibilityLabel(title)
        updateVisual()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let s = super.intrinsicContentSize
        return NSSize(width: max(64, s.width), height: 32)
    }

    func updateVisual() {
        layer?.cornerRadius = 6
        layer?.borderWidth = 0
        let accent = NSColor.controlAccentColor
        layer?.backgroundColor = accent.cgColor
        contentTintColor = .white
        attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .foregroundColor: NSColor.white,
                .font: font ?? VisType.button,
            ]
        )
        if isPressed {
            layer?.backgroundColor = accent.withAlphaComponent(0.82).cgColor
        } else if isHovered {
            layer?.backgroundColor = accent.withAlphaComponent(0.92).cgColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateVisual()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateVisual()
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        updateVisual()
        super.mouseDown(with: event)
        isPressed = false
        updateVisual()
    }
}

/// Action row that keeps every button at the 32pt hit target after stack layout
/// (SF Symbols can otherwise report 33–34pt intrinsic frames).
final class ActionRowStackView: NSStackView {
    override func layout() {
        super.layout()
        for v in arrangedSubviews where v is NSButton {
            var f = v.frame
            f.size.height = 32
            f.origin.y = (bounds.height - 32) / 2
            v.frame = f
        }
    }
}

// MARK: - Completion card (answering / error) — summary + long reader

final class CompletionCardView: NSView, NSTextFieldDelegate {
    let titleLabel = NSTextField(labelWithString: "")
    let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
    let buttonRow = ActionRowStackView()
    let scroll = NSScrollView()
    /// LANE-FOLLOWUP: AXConfirm is the only accessibility submit. See ConfirmableField.swift.
    let followUp = ConfirmableFollowUpField()
    /// State chip: small color dot + TEXT LABEL (never color-only, not white-on-green).
    let statusBadge = NSTextField(labelWithString: "")
    /// 6pt state dot adjacent to the header. Not a right-edge duplicate badge.
    let statusDot = NSView()
    /// Calm identity mark (Descending Aperture). One mark on the surface.
    let brandMark = ApertureMarkView()
    /// Narrow / 6-button overflow. Stop, Expand, Follow Up stay in buttonRow.
    let overflowRow = NSStackView()
    /// Visible only when the follow-up field has valid (non-empty) text.
    /// Option A: trailing send arrow on the full-width follow-up row.
    let sendButton = NSButton(title: "Send", target: nil, action: nil)
    /// 1pt bottom hairline inside the field at rest (light plate discoverability).
    /// Not a perimeter hard-box. Hidden on focus (1pt accent ring takes over).
    let followUpRule = NSView()
    var vm: CompletionVM = .initial(held: false)
    var onAccept: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onCopy: (() -> Void)?
    /// Optional verified context action. No alternate behavior for Copy.
    var onInsertDiscord: (() -> Void)?
    private var discordInsertStatus: String?
    func setDiscordInsertStatus(_ message: String) {
        discordInsertStatus = message
        titleLabel.stringValue = message
        titleLabel.toolTip = message
        setAccessibilityLabel(message)
        if SurfaceAnnouncer.isEnabled && window != nil {
            NSAccessibility.post(element: self, notification: .announcementRequested,
                userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }
    var onFresh: (() -> Void)?
    var onFollowUp: ((String) -> Void)?
    var onEscape: (() -> Void)?
    var onStop: (() -> Void)?
    /// LANE-VIS: accessible expand / collapse of the long reader.
    var onExpand: (() -> Void)?
    var onCollapse: (() -> Void)?
    private(set) var lastFollowUpText: String = ""
    /// App-local one-shot: first successful follow-up on this card token wins.
    /// A second AXConfirm / Enter / Follow Up on the same token is a duplicate,
    /// not a second submit. Fresh card → fresh token.
    var cardToken = UUID()
    private(set) var followUpSubmitCount = 0
    private(set) var followUpDupCount = 0
    /// Distinct focus: accent rim while the field editor is active.
    /// ConfirmableField still draws its own 2pt underline.
    private(set) var followUpFocused = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.masksToBounds = true
        titleLabel.font = VisType.title
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.cell?.wraps = false
        titleLabel.setAccessibilityLabel("Answer title")
        addSubview(titleLabel)
        statusBadge.font = VisType.caption
        statusBadge.isEditable = false
        statusBadge.isBordered = false
        statusBadge.drawsBackground = false
        statusBadge.setAccessibilityLabel("Status")
        addSubview(statusBadge)
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3
        statusDot.setAccessibilityLabel("State color")
        addSubview(statusDot)
        brandMark.setAccessibilityLabel("SoloDive")
        brandMark.setAccessibilityRole(.image)
        addSubview(brandMark)
        overflowRow.orientation = .horizontal
        overflowRow.spacing = 8
        overflowRow.alignment = .centerY
        overflowRow.isHidden = true
        addSubview(overflowRow)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        textView.isEditable = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 2, height: 4)
        textView.font = VisType.body
        textView.textColor = .white
        textView.defaultParagraphStyle = VisType.paragraphStyle()
        textView.typingAttributes = VisType.attributes(color: .white)
        textView.setAccessibilityLabel("Answer")
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        scroll.documentView = textView
        addSubview(scroll)
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 12
        buttonRow.alignment = .centerY
        addSubview(buttonRow)

        // ConfirmableFollowUpField owns editability, AX role/label/identifier,
        // and its own delegate. The card is NOT the field delegate (that would
        // replace the field's insertNewline / cancelOperation path).
        followUp.textColor = .white  // apply() re-resolves from SurfaceColors
        followUp.onFollowUp = { [weak self] text in
            self?.submitFollowUp(text, clearAfter: false)
        }
        followUp.onEscape = { [weak self] in
            self?.onEscape?()
            self?.onDismiss?()
        }
        addSubview(followUp)
        // Low-profile native rounded field. ConfirmableField stays unedited.
        // isBordered false. 7pt continuous corners. controlBackgroundColor.
        // Rest: no perimeter hard-box, no stray vertical edges (masksToBounds).
        // Focus: 1pt controlAccentColor ring (not a ConfirmableField rewrite).
        followUp.isBordered = false
        followUp.focusRingType = .none
        // Native plate: NSTextField draws controlBackgroundColor under the
        // view appearance. masksToBounds clips the square cell to 7pt corners
        // so there are no stray vertical edges and no hard-box perimeter.
        followUp.drawsBackground = true
        followUp.wantsLayer = true
        followUp.layer?.cornerRadius = 7
        followUp.layer?.masksToBounds = true
        followUp.layer?.borderWidth = 0
        followUp.layer?.borderColor = NSColor.clear.cgColor
        followUp.layer?.backgroundColor = nil
        followUp.backgroundColor = .controlBackgroundColor
        // Rest hairline: 1pt, inset so it cannot read as a vertical edge.
        followUpRule.wantsLayer = true
        followUpRule.layer?.cornerRadius = 0.5
        followUpRule.setAccessibilityElement(false)
        addSubview(followUpRule)
        // Trailing send arrow. Primary only when the draft is non-empty.
        sendButton.isBordered = false
        sendButton.wantsLayer = true
        sendButton.layer?.cornerRadius = 6
        sendButton.layer?.masksToBounds = true
        sendButton.font = VisType.button
        sendButton.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: "Send")
        sendButton.imagePosition = .imageOnly
        sendButton.setAccessibilityLabel("Send follow-up")
        sendButton.isHidden = true  // visible only on valid text
        sendButton.target = self
        sendButton.action = #selector(sendFollowUp(_:))
        addSubview(sendButton)
        NotificationCenter.default.addObserver(
            self, selector: #selector(followUpTextChanged),
            name: NSControl.textDidChangeNotification, object: followUp
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(followUpFocusDidChange),
            name: NSControl.textDidBeginEditingNotification, object: followUp
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(followUpFocusDidChange),
            name: NSControl.textDidEndEditingNotification, object: followUp
        )

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("SoloDive answer")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// P0: Send is visible only when the field has valid text.
    @objc private func followUpTextChanged() {
        let t = followUp.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        sendButton.isHidden = t.isEmpty
        needsLayout = true
    }

    /// Distinct focus rim. Does not steal focus or clear the draft.
    @objc private func followUpFocusDidChange() {
        let focused = followUp.currentEditor() != nil
        guard focused != followUpFocused else { return }
        followUpFocused = focused
        applyFollowUp(vm)
        needsLayout = true
    }

    @objc private func sendFollowUp(_ sender: Any) {
        let t = followUp.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        submitFollowUp(t, clearAfter: true)
        sendButton.isHidden = true
    }

    /// Real editable follow-up. AXConfirm on this field is the one-shot submit.
    /// Geometry is owned by layout(); this only refreshes placeholder / AX.
    /// Passive re-apply (PillCardContainer.apply on every VM tick) MUST NOT
    /// steal focus or clear a typed string.
    func applyFollowUp(_ vm: CompletionVM) {
        let c = SurfaceColors.resolve(vm: vm)
        followUp.textColor = c.text
        followUp.font = VisType.body
        followUp.appearance = NSAppearance(named: vm.dark ? .darkAqua : .aqua)
        followUp.wantsLayer = true
        followUp.isBordered = false
        // Native rounded plate under the card appearance (not a baked CGColor).
        // masksToBounds clips the square cell so light mode stays light and
        // there are no stray vertical edges.
        followUp.drawsBackground = true
        followUp.backgroundColor = .controlBackgroundColor
        followUp.layer?.masksToBounds = true
        followUp.layer?.cornerRadius = 7
        followUp.layer?.backgroundColor = nil
        // Distinct focus: 1pt accent. Rest: no perimeter (HC keeps a 1pt rim).
        if followUpFocused {
            followUp.layer?.borderWidth = 1
            followUp.layer?.borderColor = NSColor.controlAccentColor.cgColor
        } else if vm.increaseContrast {
            followUp.layer?.borderWidth = 1
            followUp.layer?.borderColor = c.border.cgColor
        } else {
            followUp.layer?.borderWidth = 0
            followUp.layer?.borderColor = NSColor.clear.cgColor
        }
        followUp.setAccessibilityLabel("Follow up")
        followUp.setAccessibilityPlaceholderValue("Follow up…")
        // Placeholder is secondaryLabelColor in both appearances.
        followUp.placeholderAttributedString = NSAttributedString(
            string: "Follow up…",
            attributes: [
                .foregroundColor: NSColor.secondaryLabelColor,
                .font: VisType.body,
            ]
        )
        followUpRule.layer?.backgroundColor = NSColor.separatorColor.cgColor
        followUpRule.isHidden = followUpFocused
        // Trailing send arrow: restrained accent, not a second 56pt pill.
        sendButton.layer?.cornerRadius = 6
        sendButton.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        sendButton.contentTintColor = .white
        sendButton.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: "Send")
        sendButton.imagePosition = .imageOnly
        // Intentionally does not touch stringValue, firstResponder, or cardToken.
    }

    /// App-local one-shot. First non-empty submit on this card token is the
    /// only success. Later AXConfirm / Enter / Follow Up on the same token is
    /// a duplicate (counted, not delivered to onFollowUp). Empty is neither a
    /// success nor a dup (the user may still type and submit).
    @discardableResult
    private func submitFollowUp(_ raw: String, clearAfter: Bool) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if followUpSubmitCount > 0 {
            followUpDupCount += 1
            return false
        }
        guard !t.isEmpty else { return false }
        followUpSubmitCount = 1
        lastFollowUpText = t
        if clearAfter {
            followUp.stringValue = ""
        }
        onFollowUp?(t)
        return true
    }

    /// Single layout owner (P1-6): title / scroll / followUp / buttons do not overlap.
    /// Follow-up stays visible on summary and reader alike (P1-1 / one-shot).
    /// P0 narrow width: Fresh/Copy wrap so nothing clips. Expand, Accept,
    /// Follow Up and Stop stay in `buttonRow` (VisTests / MorphTests contract).
    private func syncActionRows() {
        // Option A: keep the full input row. Icon-only secondaries first.
        // Overflow is the last resort below ~300pt, not the 380 default.
        let allowOverflow = bounds.width > 0 && bounds.width < 300 && onInsertDiscord == nil
        if !allowOverflow {
            if !overflowRow.arrangedSubviews.isEmpty {
                for v in overflowRow.arrangedSubviews {
                    overflowRow.removeArrangedSubview(v)
                    buttonRow.addArrangedSubview(v)
                }
            }
            overflowRow.isHidden = true
            return
        }
        if overflowRow.arrangedSubviews.isEmpty {
            let buttons = buttonRow.arrangedSubviews.compactMap { $0 as? NSButton }
            let total = buttons.reduce(CGFloat(0)) { $0 + max(56, $1.intrinsicContentSize.width) }
                + CGFloat(max(0, buttons.count - 1)) * buttonRow.spacing
            if total <= bounds.width - 32 { return }
            let movable = buttonRow.arrangedSubviews.filter { view in
                guard let b = view as? NSButton else { return false }
                return b.title == "Fresh" || b.title == "Copy" || b.title == "Insert into Discord"
            }
            for v in movable {
                buttonRow.removeArrangedSubview(v)
                overflowRow.addArrangedSubview(v)
            }
        }
        overflowRow.isHidden = overflowRow.arrangedSubviews.isEmpty
    }

    override func layout() {
        super.layout()
        let c = SurfaceColors.resolve(vm: vm)
        syncActionRows()
        applyNarrowIconFallback()
        followUp.isHidden = false
        // Option A spine: header → unclipped plate → 8pt → follow-up → actions.
        // 14pt horizontal padding, 12pt vertical padding, 8pt rhythm.
        let pad: CGFloat = 10
        let padX: CGFloat = 14
        let headerH: CGFloat = 18
        let fuH: CGFloat = 28
        let actionH: CGFloat = (!overflowRow.isHidden && !overflowRow.arrangedSubviews.isEmpty) ? 72 : 32
        let gapHeaderBody: CGFloat = 8
        let gapBodyFU: CGFloat = 8
        let gapFUAction: CGFloat = 8
        let headerY = bounds.height - pad - headerH
        let bodyTop = headerY - gapHeaderBody
        let bodyBottom = pad + actionH + gapFUAction + fuH + gapBodyFU
        let bodyH = max(24, bodyTop - bodyBottom)
        // Header spine: [aperture 16] [6pt state dot] [concise true state].
        brandMark.frame = NSRect(x: padX, y: headerY, width: 16, height: 16)
        statusDot.frame = NSRect(x: padX + 20, y: headerY + 6, width: 6, height: 6)
        titleLabel.frame = NSRect(x: padX + 30, y: headerY, width: bounds.width - padX - 44, height: headerH)
        statusBadge.frame = NSRect(x: padX, y: headerY, width: bounds.width - padX * 2, height: headerH)
        statusBadge.isHidden = true  // header IS the concise state; no duplicate chip
        scroll.frame = NSRect(x: padX, y: bodyBottom, width: bounds.width - padX * 2, height: bodyH)
        let contentW = max(0, bounds.width - padX * 2)
        let colW = min(contentW, VisType.measureWidth)
        let insetX = max(2, (contentW - colW) / 2)
        textView.textContainerInset = NSSize(width: insetX, height: 4)
        // Full-width follow-up row. Trailing 28pt send arrow only when nonempty;
        // the slot is reserved so the row does not jump when a draft appears.
        let sendW: CGFloat = 28
        let fuW = max(40, bounds.width - padX * 2 - sendW - 6)
        let fuY = pad + actionH + gapFUAction
        followUp.frame = NSRect(x: padX, y: fuY, width: fuW, height: fuH)
        followUpRule.frame = NSRect(
            x: padX + 8,
            y: fuY + 3,
            width: max(20, fuW - 16),
            height: 1
        )
        sendButton.frame = NSRect(x: bounds.width - padX - sendW, y: fuY, width: sendW, height: fuH)
        buttonRow.frame = NSRect(x: padX, y: pad + (actionH > 32 ? 40 : 0), width: bounds.width - padX * 2, height: 32)
        overflowRow.frame = NSRect(x: padX, y: pad, width: bounds.width - padX * 2, height: 32)
        overflowRow.isHidden = !(actionH > 32)
        layer?.borderWidth = c.borderWidth
        layer?.borderColor = c.border.cgColor
        // Body scroll only in the reader. Summary clips at 3 lines with Expand.
        let reader = SurfaceCardSize.isReader(vm.summary, expanded: vm.readerExpanded)
        scroll.hasVerticalScroller = reader
        scroll.verticalScroller?.isHidden = !reader
        scroll.verticalScrollElasticity = reader ? .automatic : .none
    }

    /// Option A narrow fallback: keep the full input row. Quiet secondaries
    /// become labeled accessible icons only if they would clip.
    private func applyNarrowIconFallback() {
        let contentW = max(40, bounds.width - 28)
        let buttons = buttonRow.arrangedSubviews.compactMap { $0 as? NSButton }
        guard !buttons.isEmpty else { return }
        let needed = buttons.reduce(CGFloat(0)) { $0 + max(28, $1.intrinsicContentSize.width) }
            + CGFloat(max(0, buttons.count - 1)) * buttonRow.spacing
        let tight = needed > contentW
        for case let b as QuietActionButton in buttonRow.arrangedSubviews where b.role == .secondary {
            b.iconOnly = tight
        }
    }

    /// Test / compatibility path. Live keyboard goes through
    /// ConfirmableFollowUpField.control (the field is its own delegate).
    /// Same one-shot contract.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let t = followUp.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return true }
            submitFollowUp(t, clearAfter: true)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onEscape?()
            onDismiss?()
            return true
        }
        return false
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func cardAction(_ sender: NSButton) {
        let t = sender.identifier?.rawValue ?? sender.title
        if t.contains("Accept") { onAccept?() }
        else if t.contains("Dismiss") { onDismiss?() }
        else if t == "Insert into Discord" { onInsertDiscord?() }
        else if t.contains("Copy") { onCopy?() }
        else if t.contains("Fresh") { onFresh?() }
        else if t == "Expand" || t.contains("Expand") { onExpand?() }
        else if t == "Collapse" || t.contains("Collapse") { onCollapse?() }
        else if t == "Stop" || t.contains("Stop") { onStop?() }
        else if t.contains("Follow") {
            // P0: Follow Up focuses the field. Keep the MorphTests one-shot
            // contract: empty still notifies onFollowUp("") without consuming.
            if let w = window { w.makeFirstResponder(followUp) }
            let cur = followUp.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if cur.isEmpty && lastFollowUpText.isEmpty {
                // P1-1: empty Follow Up still opens the island input. Not a success.
                onFollowUp?("")
            } else {
                submitFollowUp(cur.isEmpty ? lastFollowUpText : cur, clearAfter: false)
            }
        }
    }

    override var acceptsFirstResponder: Bool { true }

    /// Local Escape on the card itself (container also handles Escape).
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 || event.charactersIgnoringModifiers == "\u{1b}" {
            onEscape?()
            onDismiss?()
            return
        }
        super.keyDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        let vm = self.vm
        let c = SurfaceColors.resolve(vm: vm)
        // Matte system reading plate, not neon glass. RT = more opaque.
        let plate: NSColor = c.isDark
            ? NSColor(calibratedWhite: 0.11, alpha: vm.reduceTransparency ? 0.99 : 0.95)
            : NSColor(calibratedWhite: 0.98, alpha: vm.reduceTransparency ? 1.0 : 0.96)
        plate.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 16, yRadius: 16).fill()
        c.border.setStroke()
        let b = NSBezierPath(roundedRect: bounds.insetBy(dx: c.borderWidth / 2, dy: c.borderWidth / 2), xRadius: 16, yRadius: 16)
        b.lineWidth = c.borderWidth
        b.stroke()
        ObsidianBridge.draw(in: bounds, accent: c.stateColor)
        super.draw(dirtyRect)
    }

    /// Passive re-apply must not steal focus or clear a typed follow-up.
    /// First-responder is owned by presentCardOnSinglePanel / the user.
    func apply(_ vmIn: CompletionVM) {
        vm = vmIn
        appearance = NSAppearance(named: vm.dark ? .darkAqua : .aqua)
        let c = SurfaceColors.resolve(vm: vm)
        // P0: one concise header state. Collapse duplicate "SoloDive finished —
        // choose next:" / FINISHED chips into a single label.
        let genericTitles: Set<String> = [
            "Finished", "Error", "SoloDive finished", "SoloDive finished — choose next:",
            "choose next:", "SoloDive · Last Reply",
        ]
        let header = genericTitles.contains(vm.title) ? c.stateLabel : vm.title
        titleLabel.stringValue = vm.swarmRoles.isEmpty ? header : "\(header)  ·  \(vm.swarmRoles.joined(separator: " / "))"
        titleLabel.textColor = c.text
        titleLabel.font = VisType.title
        setAccessibilityLabel("SoloDive answer: \(titleLabel.stringValue). \(c.stateLabel)")
        // Never truncate substantive results. Title may elide; the full string
        // stays in AX and the body lives in the scroll view in full.
        // layout() owns frames (P1-6). apply() does not reset title x/y.
        textView.string = vm.summary
        textView.font = VisType.body
        textView.textColor = c.text
        textView.typingAttributes = VisType.attributes(color: c.text)
        if let storage = textView.textStorage {
            let full = NSRange(location: 0, length: storage.length)
            storage.setAttributes(VisType.attributes(color: c.text), range: full)
        }
        // Status: 6pt state-color DOT next to the header (not a right-edge duplicate).
        // Never a white-on-green chip (was 2.15:1).
        statusBadge.stringValue = c.stateLabel
        statusBadge.font = VisType.caption
        statusBadge.textColor = c.text
        statusBadge.wantsLayer = false
        statusBadge.layer?.backgroundColor = nil
        statusBadge.alignment = .left
        statusBadge.setAccessibilityLabel("Status: \(c.stateLabel)")
        statusDot.layer?.backgroundColor = c.stateColor.cgColor
        statusDot.alphaValue = 1
        statusDot.isHidden = false
        brandMark.dark = c.isDark
        brandMark.needsDisplay = true
        followUp.textColor = c.text
        applyFollowUp(vm)
        // P1-6: layout() owns frames. apply() must not reset scroll y (it overlapped followUp).
        needsLayout = true
        let narrow = bounds.width < 480
        buttonRow.spacing = bounds.width < 300 && onInsertDiscord != nil ? 4 : (narrow ? 6 : 10)
        // Option A 10pt rhythm
        overflowRow.spacing = narrow ? 6 : 10
        rebuildActionRow(narrow: narrow, c: c)
        needsLayout = true
        if let message = discordInsertStatus {
            titleLabel.stringValue = message
            titleLabel.toolTip = message
        }
        setAccessibilityLabel("SoloDive answer: \(vm.title). \(discordInsertStatus ?? c.stateLabel)")
        needsDisplay = true
        applyKeyViewChain()
        SurfaceAnnouncer.announceIfChanged(vm: vm, in: self)
    }

    /// Option A action row. Quiet Copy/Fresh/Follow Up (and Dismiss/Expand/
    /// Collapse) on the LEFT. One restrained accent Accept on the RIGHT.
    /// No Follow Up pill: the field is always present; Follow Up focuses it.
    /// Stop only when working/listening; real cancel via onStop. Terminal/held: none.
    /// `vm.buttons` (public contract) is not rewritten.
    private func rebuildActionRow(narrow: Bool, c: SurfaceColors) {
        buttonRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        overflowRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        overflowRow.isHidden = true
        var titles = vm.buttons
        if onInsertDiscord != nil, titles.contains("Copy"), vm.stage == .answering {
            titles.insert("Insert into Discord", at: titles.firstIndex(of: "Copy")!)
        }
        let reader = SurfaceCardSize.isReader(vm.summary, expanded: vm.readerExpanded)
        let measureW = bounds.width > 0 ? bounds.width : SurfaceCardSize.summaryW
        let overflows3 = SurfaceCardSize.exceedsThreeLines(vm.summary, width: measureW)
            || vm.summary.count > SurfaceCardSize.expandCharThreshold
        if vm.readerExpanded && overflows3 {
            titles.insert("Collapse", at: 0)
        } else if !reader && overflows3 {
            titles.insert("Expand", at: 0)
        }
        // Active run only. Terminal cards do not grow a fake Stop.
        if !titles.contains("Stop"), canStopNow {
            titles.append("Stop")
        }
        var secondaries: [(full: String, display: String)] = []
        var primary: String?
        var stop: String?
        for b in titles {
            switch b {
            case "Accept":
                primary = b
            case "Stop":
                stop = b
            default:
                let display = ((narrow || titles.count >= 5) && b == "Run Again (Fresh)") ? "Fresh" : b
                secondaries.append((b, display))
            }
        }
        func addHeight(_ btn: NSButton, minW: CGFloat) {
            btn.heightAnchor.constraint(equalToConstant: 32).isActive = true
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: minW).isActive = true
        }
        for s in secondaries {
            let btn = QuietActionButton(
                title: s.display,
                symbol: CompletionCardView.symbol(for: s.full)
            )
            btn.target = self
            btn.action = #selector(cardAction(_:))
            btn.setAccessibilityLabel(s.full)
            btn.identifier = NSUserInterfaceItemIdentifier(s.full)
            if s.full == "Insert into Discord" {
                btn.toolTip = "Prefill the original Discord composer. Review and send yourself."
            }
            addHeight(btn, minW: 32)
            buttonRow.addArrangedSubview(btn)
        }
        if primary != nil || (stop != nil && canStopNow) {
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            spacer.heightAnchor.constraint(equalToConstant: 32).isActive = true
            // Keep existing arrangedSubviews AX sweeps (MorphTests) green:
            // the spacer is not an action, but it is not an unnamed view either.
            spacer.setAccessibilityElement(true)
            spacer.setAccessibilityLabel("Flexible space")
            spacer.setAccessibilityRole(.unknown)
            buttonRow.addArrangedSubview(spacer)
        }
        if let p = primary {
            let btn = PrimaryActionButton(title: p)
            btn.target = self
            btn.action = #selector(cardAction(_:))
            addHeight(btn, minW: 64)
            buttonRow.addArrangedSubview(btn)
        }
        if let s = stop, canStopNow {
            // P0: Stop only for an active run. Terminal: hidden.
            let btn = QuietActionButton(title: s, symbol: "stop.fill", role: .stop)
            btn.target = self
            btn.action = #selector(cardAction(_:))
            btn.setAccessibilityLabel("Stop")
            btn.setAccessibilityValue("Stop the current run")
            addHeight(btn, minW: 64)
            buttonRow.addArrangedSubview(btn)
        }
    }

    static func symbol(for title: String) -> String? {
        switch title {
        case "Copy": return "doc.on.doc"
        case "Insert into Discord": return "square.and.pencil"
        case "Run Again (Fresh)", "Fresh": return "arrow.clockwise"
        case "Follow Up": return "text.bubble"
        case "Dismiss": return "xmark"
        case "Expand": return "arrow.down.forward.and.arrow.up.backward"
        case "Collapse": return "arrow.up.backward.and.arrow.down.forward"
        default: return nil
        }
    }

    private var canStopNow: Bool { vm.stage == .working || vm.stage == .listening }

    /// Stop-first when a run is active; follow-up otherwise.
    /// Integrator: `panel.makeFirstResponder(card.preferredFirstResponder)`
    /// instead of always seating the follow-up field.
    var preferredFirstResponder: NSView? {
        let buttons = (buttonRow.arrangedSubviews + overflowRow.arrangedSubviews).compactMap { $0 as? NSButton }
        if canStopNow,
           let stop = buttons.first(where: { $0.title == "Stop" && $0.isEnabled && !$0.isHidden }) {
            return stop
        }
        if !followUp.isHidden { return followUp }
        return buttons.first { $0.isEnabled && !$0.isHidden }
    }

    /// P0 Stop-first Tab order. Visible enabled controls only.
    /// Answering: primary(Accept) → Copy → Fresh → Dismiss → followUp.
    /// Active: Stop first, then the same chain. Hidden Stop is skipped.
    func applyKeyViewChain() {
        let buttons = (buttonRow.arrangedSubviews + overflowRow.arrangedSubviews).compactMap { $0 as? NSButton }
        func pick(_ pred: (NSButton) -> Bool) -> NSButton? {
            buttons.first { pred($0) && $0.isEnabled && !$0.isHidden }
        }
        var chain: [NSView] = [
            pick { $0.title == "Stop" },
            pick { $0.title.contains("Accept") },
            pick { $0.title.contains("Copy") },
            pick { $0.title == "Insert into Discord" },
            pick { $0.title.contains("Fresh") },
            pick { $0.title.contains("Dismiss") },
            pick { $0.title.contains("Expand") || $0.title.contains("Collapse") },
            pick { $0.title.contains("Follow") },
        ].compactMap { $0 }
        for b in buttons where b.isEnabled && !b.isHidden && !chain.contains(b) {
            chain.append(b)
        }
        if !followUp.isHidden { chain.append(followUp) }
        if !sendButton.isHidden && sendButton.isEnabled { chain.append(sendButton) }
        guard !chain.isEmpty else { return }
        for (i, v) in chain.enumerated() {
            v.nextKeyView = chain[(i + 1) % chain.count]
        }
        window?.recalculateKeyViewLoop()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyKeyViewChain()
    }

    /// Offscreen / test hook mirroring CompactPillView.flashStopResponse.
    /// Visual ≤ 140ms. Real cancel is still onStop (existing wiring).
    func flashStopResponse() {
        let stops = (buttonRow.arrangedSubviews + overflowRow.arrangedSubviews)
            .compactMap { $0 as? QuietActionButton }
            .filter { $0.role == .stop }
        if let stop = stops.first {
            CATransaction.begin()
            CATransaction.setAnimationDuration(SurfaceMotion.stopResponse.duration)
            stop.isPressed = true
            stop.updateVisual()
            CATransaction.commit()
            DispatchQueue.main.asyncAfter(deadline: .now() + SurfaceMotion.stopResponse.duration) { [weak stop] in
                stop?.isPressed = false
                stop?.updateVisual()
            }
        }
        onStop?()
    }

    /// Offscreen QA: force hover/press on a titled action. Not a production path.
    func debugSetActionVisual(title: String, hover: Bool, press: Bool) {
        let views = buttonRow.arrangedSubviews + overflowRow.arrangedSubviews
        for case let b as QuietActionButton in views where b.title == title {
            b.isHovered = hover
            b.isPressed = press
            b.updateVisual()
        }
        for case let b as PrimaryActionButton in views where b.title == title {
            b.isHovered = hover
            b.isPressed = press
            b.updateVisual()
        }
        needsLayout = true
    }

    /// Offscreen QA: 1pt accent focus rim without a live field editor.
    func debugSetFollowUpFocused(_ on: Bool) {
        followUpFocused = on
        applyFollowUp(vm)
        needsLayout = true
    }
}

// MARK: - Offscreen render of actual views

func renderOffscreen(
    _ vmIn: CompletionVM,
    forcedCardWidth: CGFloat? = nil,
    hoverTitle: String? = nil,
    pressTitle: String? = nil
) -> NSImage? {
    // No synthetic mic. Callers that want a waveform inject .levels themselves.
    // Default remains GlyphLevels.quiet.
    let vm = vmIn
    let showCard = vm.showCard
    let pillH = SurfaceCardSize.compactH
    var w = showCard
        ? cardWidth(for: vm.summary, expanded: vm.readerExpanded)
        : SurfaceCardSize.compactW
    if let fw = forcedCardWidth, showCard { w = fw }
    let cardH = showCard ? cardHeight(for: vm.summary, expanded: vm.readerExpanded, width: w) : pillH
    let h = showCard ? cardH : pillH
    let canvas = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
    canvas.wantsLayer = true
    // Desktop-ish backing so glass alpha / light-dark is visible in QA PNGs.
    canvas.layer?.backgroundColor = (vm.dark
        ? NSColor(calibratedWhite: 0.16, alpha: 1)
        : NSColor(calibratedWhite: 0.80, alpha: 1)
    ).cgColor
    if showCard {
        let card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: w, height: cardH))
        card.apply(vm)
        if let t = pressTitle {
            card.debugSetActionVisual(title: t, hover: false, press: true)
        } else if let t = hoverTitle {
            card.debugSetActionVisual(title: t, hover: true, press: false)
        }
        canvas.addSubview(card)
    } else {
        let pill = CompactPillView(frame: NSRect(x: 0, y: 0, width: SurfaceCardSize.compactW, height: pillH))
        pill.apply(vm)
        canvas.addSubview(pill)
    }
    canvas.layoutSubtreeIfNeeded()
    let img = NSImage(size: canvas.bounds.size)
    img.lockFocus()
    if let rep = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds) {
        canvas.cacheDisplay(in: canvas.bounds, to: rep)
        rep.draw(in: canvas.bounds)
    }
    img.unlockFocus()
    return img
}
