import AppKit
import QuartzCore

/// One coordinated surface: CompactPillView (collapsed, notch-attached) morphs
/// to/from CompletionCardView (expanded) on the SAME panel/window.
/// No second overlapping panel. Reduce-motion snaps to the target frame.
///
/// LANE-VIS: restrained translucent native glass. NSGlassEffectView is used on
/// macOS 26+ (availability-gated; NSVisualEffectView fallback on older macOS).
/// Obsidian notch bridge is drawn by the pill/card themselves.
/// Per-state motion follows the Gemini timings; Reduce Motion is a short
/// crossfade or instant (no sweep, no pulse).
final class PillCardContainer: NSView {
    static let morphDuration: CFTimeInterval = 0.32  // expand spec ≤ 0.36
    static let springDamping: CGFloat = 18
    static let springStiffness: CGFloat = 220

    let pill: CompactPillView
    /// Native glass shell. NSGlassEffectView on macOS 26+, else NSVisualEffectView.
    let glassShell: SurfaceGlassShell
    private(set) var card: CompletionCardView

    /// True after a non-reduce-motion morph was requested (even without a window).
    private(set) var lastMorphAnimated = false
    private(set) var isExpanded = false
    private var lastShowCard: Bool?
    private var lastStage: AgentStage?

    var onEscape: (() -> Void)?
    /// Island expand (existing Agent! path). NOT the reader expand.
    var onExpandRequest: (() -> Void)?
    var onCollapseRequest: (() -> Void)?
    /// LANE-VIS reader expand/collapse. Integrator reduces `.expandReader`.
    /// Distinct from onExpandRequest so the island is not hijacked.
    var onExpandReader: (() -> Void)?
    var onCollapseReader: (() -> Void)?
    /// Wired by the integrator to the real cancel path. Visual Stop response is local.
    var onStopRequest: (() -> Void)?

    override init(frame: NSRect) {
        glassShell = SurfaceGlassShell(frame: frame)
        pill = CompactPillView(frame: NSRect(x: 0, y: 0, width: SurfacePlacement.pillWidth, height: SurfacePlacement.pillHeight))
        card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: SurfacePlacement.cardWidth, height: 180))
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        addSubview(glassShell)
        addSubview(pill)
        addSubview(card)
        pill.onActivate = { [weak self] in
            guard let self else { return }
            self.onExpandRequest?()
        }
        pill.onStop = { [weak self] in
            guard let self else { return }
            self.onStopRequest?()
        }
        card.onEscape = { [weak self] in
            self?.onEscape?()
        }
        card.onStop = { [weak self] in
            guard let self else { return }
            self.onStopRequest?()
        }
        card.onExpand = { [weak self] in
            guard let self else { return }
            self.onExpandReader?()
        }
        card.onCollapse = { [weak self] in
            guard let self else { return }
            self.onCollapseReader?()
        }
        setAccessibilityRole(.group)
        setAccessibilityLabel("SoloDive surface")
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    /// Integrator: after present, seat Stop when a run is active, else follow-up.
    /// Does not steal focus if the window is not key.
    func makePreferredFirstResponder() {
        guard let w = window else { return }
        let target: NSView? = vmExpandedCard
            ? card.preferredFirstResponder
            : pill.preferredFirstResponder
        if let t = target, t.acceptsFirstResponder, !t.isHidden {
            w.makeFirstResponder(t)
        }
    }

    private var vmExpandedCard: Bool { isExpanded }

    // MARK: Adopt production card (keeps showGenUICard callbacks)

    /// showGenUICard already wired onAccept/onDismiss/onCopy/onFresh/onFollowUp.
    /// Adopt that instance so correlator/dedupe glue is untouched.
    func adoptCard(_ newCard: CompletionCardView) {
        card.removeFromSuperview()
        card = newCard
        addSubview(card)
        card.onEscape = { [weak self] in self?.onEscape?() }
        card.onStop = { [weak self] in self?.onStopRequest?() }
        card.onExpand = { [weak self] in self?.onExpandReader?() }
        card.onCollapse = { [weak self] in self?.onCollapseReader?() }
        needsLayout = true
    }

    // MARK: Apply VM / morph

    func apply(_ vm: CompletionVM) {
        glassShell.apply(vm: vm, expanded: vm.showCard)
        pill.apply(vm)
        card.apply(vm)
        card.applyFollowUp(vm)
        let wantExpanded = vm.showCard
        if lastShowCard == nil || wantExpanded != lastShowCard {
            morph(to: wantExpanded, vm: vm)
        }
        // Per-state motion when the stage changes without a pill↔card morph.
        if lastStage != nil, lastStage != vm.stage, !vm.reduceMotion {
            animateStageChange(vm.stage)
        }
        lastStage = vm.stage
        lastShowCard = wantExpanded
        setAccessibilityLabel(vm.showCard ? "SoloDive answer" : "\(Brand.name) \(pill.field.stringValue)")
        SurfaceAnnouncer.announceIfChanged(vm: vm, in: self)
    }

    private func animateStageChange(_ stage: AgentStage) {
        let motion: SurfaceMotion
        switch stage {
        case .listening, .transcribing: motion = .listening
        case .working: motion = .working
        case .held, .interrupted: motion = .held
        case .answering, .ready: motion = .finished
        case .error: motion = .error
        default: return
        }
        guard let layer = self.layer else { return }
        if motion.usesEaseOut {
            // held: 180ms ease-out, no spring
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.duration = motion.duration
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            anim.fromValue = 0.96
            anim.toValue = 1.0
            layer.removeAnimation(forKey: "solodive.stage")
            layer.add(anim, forKey: "solodive.stage")
        } else if let response = motion.springResponse, let damp = motion.springDampingFraction {
            PillCardContainer.addSwiftSpring(
                layer,
                keyPath: "opacity",
                from: 0.94,
                to: 1.0,
                response: response,
                damping: damp,
                duration: motion.duration
            )
        }
    }

    /// Morph pill ↔ card on this view (and the attached window, if any).
    /// reduceMotion → instant frame (no Timer, no spring, no sweep).
    func morph(to expanded: Bool, vm: CompletionVM) {
        isExpanded = expanded
        lastMorphAnimated = !vm.reduceMotion
        layoutForState(expanded: expanded)
        if let win = window {
            let m = PillCardContainer.notchMetrics(for: win.screen)
            let target: NSRect
            if expanded {
                let ch = cardHeight(for: vm.summary, expanded: vm.readerExpanded)
                let cw = cardWidth(for: vm.summary, expanded: vm.readerExpanded)
                target = SurfacePlacement.cardFrame(
                    screen: m.screenFrame,
                    hasNotch: m.hasNotch,
                    notchH: m.notchH,
                    cardHeight: ch,
                    width: cw
                )
            } else {
                target = SurfacePlacement.pillFrame(
                    screen: m.screenFrame,
                    hasNotch: m.hasNotch,
                    notchH: m.notchH
                )
            }
            PillCardContainer.moveWindow(win, to: target, reduceMotion: vm.reduceMotion)
        }
        if let layer = self.layer {
            let fromR: CGFloat = expanded ? SurfacePlacement.pillHeight / 2 : 16
            let toR: CGFloat = expanded ? 16 : SurfacePlacement.pillHeight / 2
            if vm.reduceMotion {
                // Short crossfade, no sweep.
                PillCardContainer.addCrossfade(layer, duration: SurfaceMotion.reduceMotionCrossfade)
            } else {
                PillCardContainer.addSwiftSpring(
                    layer,
                    keyPath: "cornerRadius",
                    from: fromR,
                    to: toR,
                    response: SurfaceMotion.expand.springResponse ?? 0.36,
                    damping: SurfaceMotion.expand.springDampingFraction ?? 0.90,
                    duration: SurfaceMotion.expand.duration
                )
            }
        }
    }

    private func layoutForState(expanded: Bool) {
        let b = bounds
        glassShell.frame = b
        glassShell.cornerRadius = expanded ? 16 : b.height / 2
        if expanded {
            card.isHidden = false
            card.frame = NSRect(x: 0, y: 0, width: b.width, height: b.height)
            pill.isHidden = true
            card.alphaValue = 1
            pill.alphaValue = 0
        } else {
            pill.isHidden = false
            let pw = min(SurfacePlacement.pillWidth, b.width)
            let ph = min(SurfacePlacement.pillHeight, b.height)
            pill.frame = NSRect(x: (b.width - pw) / 2, y: (b.height - ph) / 2, width: pw, height: ph)
            card.isHidden = true
            pill.alphaValue = 1
            card.alphaValue = 0
        }
    }

    override func layout() {
        super.layout()
        layoutForState(expanded: isExpanded)
    }

    // MARK: Escape on the container (backup for the showGenUICard local monitor)

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 || event.charactersIgnoringModifiers == "\u{1b}" {
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 || event.charactersIgnoringModifiers == "\u{1b}" {
            onEscape?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: Window frame — top center, notch-attached when collapsed

    struct NotchSnapshot {
        let hasNotch: Bool
        let notchH: CGFloat
        let screenFrame: NSRect
    }

    /// Real notch / safe-area geometry from NSScreen.safeAreaInsets.
    /// External screens with no notch report hasNotch = false.
    static func notchMetrics(for screen: NSScreen?) -> NotchSnapshot {
        let scr = screen ?? NSScreen.main ?? NSScreen.screens.first
        let sf = scr?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if let s = scr, s.safeAreaInsets.top > 0 {
            let topH = max(34, s.safeAreaInsets.top)
            return NotchSnapshot(hasNotch: true, notchH: topH, screenFrame: sf)
        }
        return NotchSnapshot(hasNotch: false, notchH: 0, screenFrame: sf)
    }

    static func moveWindow(_ win: NSWindow, to frame: NSRect, reduceMotion: Bool) {
        if reduceMotion {
            win.setFrame(frame, display: true)
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = SurfaceMotion.expand.duration
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 1.05, 0.30, 1.0)
            ctx.allowsImplicitAnimation = true
            win.animator().setFrame(frame, display: true)
        }
        if let layer = win.contentView?.layer {
            addSwiftSpring(
                layer,
                keyPath: "opacity",
                from: 0.92,
                to: 1.0,
                response: SurfaceMotion.expand.springResponse ?? 0.36,
                damping: SurfaceMotion.expand.springDampingFraction ?? 0.90,
                duration: SurfaceMotion.expand.duration
            )
        }
    }

    /// CASpringAnimation from SwiftUI-style (response, dampingFraction), mass 1.
    /// Duration clamped to the requested duration (expand ≤ 0.36s).
    static func addSwiftSpring(
        _ layer: CALayer,
        keyPath: String,
        from: Any,
        to: Any,
        response: Double,
        damping: Double,
        duration: CFTimeInterval
    ) {
        layer.removeAnimation(forKey: "solodive.morph.\(keyPath)")
        let spring = CASpringAnimation(keyPath: keyPath)
        spring.stiffness = SurfaceMotion.stiffness(response: response)
        spring.damping = SurfaceMotion.dampingCoeff(response: response, dampingFraction: damping)
        spring.mass = 1
        spring.initialVelocity = 0
        spring.fromValue = from
        spring.toValue = to
        spring.duration = min(duration, max(0.12, spring.settlingDuration))
        layer.add(spring, forKey: "solodive.morph.\(keyPath)")
    }

    /// Reduce Motion: short crossfade. No sweep, no pulse, no spring.
    static func addCrossfade(_ layer: CALayer, duration: CFTimeInterval) {
        layer.removeAnimation(forKey: "solodive.morph.crossfade")
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.duration = duration
        anim.fromValue = 0.85
        anim.toValue = 1.0
        anim.timingFunction = CAMediaTimingFunction(name: .linear)
        layer.add(anim, forKey: "solodive.morph.crossfade")
    }

    /// Legacy spring helper (kept for any external caller).
    static func addSpring(_ layer: CALayer, keyPath: String, from: Any, to: Any, reduceMotion: Bool) {
        guard !reduceMotion else { return }
        addSwiftSpring(
            layer,
            keyPath: keyPath,
            from: from,
            to: to,
            response: SurfaceMotion.expand.springResponse ?? 0.36,
            damping: SurfaceMotion.expand.springDampingFraction ?? 0.90,
            duration: morphDuration
        )
    }

    // MARK: Offscreen QA of the coordinated surface

    static func renderOffscreen(
        _ vmIn: CompletionVM,
        forcedCardWidth: CGFloat? = nil,
        hoverTitle: String? = nil,
        pressTitle: String? = nil
    ) -> NSImage? {
        // No synthetic mic. Quiet unless the caller supplied levels.
        let vm = vmIn
        let showCard = vm.showCard
        var w = showCard ? cardWidth(for: vm.summary, expanded: vm.readerExpanded) : SurfacePlacement.pillWidth
        if let fw = forcedCardWidth, showCard { w = fw }
        let cardH = showCard ? cardHeight(for: vm.summary, expanded: vm.readerExpanded, width: w) : SurfacePlacement.pillHeight
        let h = cardH
        let canvas = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = (vm.dark
            ? NSColor(calibratedWhite: 0.16, alpha: 1)
            : NSColor(calibratedWhite: 0.80, alpha: 1)
        ).cgColor
        let container = PillCardContainer(frame: canvas.bounds)
        container.apply(vm)
        if showCard, let t = pressTitle {
            container.card.debugSetActionVisual(title: t, hover: false, press: true)
        } else if showCard, let t = hoverTitle {
            container.card.debugSetActionVisual(title: t, hover: true, press: false)
        }
        // Force the visual state even without a window (apply() morphs on showCard change).
        container.isExpandedForce(showCard)
        canvas.addSubview(container)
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

    /// Test/QA hook: force expanded/collapsed layout without a window.
    func isExpandedForce(_ expanded: Bool) {
        isExpanded = expanded
        lastShowCard = expanded
        layoutForState(expanded: expanded)
    }
}

// MARK: - Native glass shell (availability-gated)

/// Restrained translucent native glass behind the card/pill.
/// macOS 26+: NSGlassEffectView (obsidian tint). Older: NSVisualEffectView.
/// Reduce Transparency: more opaque either way. Never a crash on older macOS.
final class SurfaceGlassShell: NSView {
    private var nativeGlass: AnyObject?  // NSGlassEffectView when available
    private let fallback = NSVisualEffectView()
    private(set) var backendName: String = "NSVisualEffectView"
    private(set) var usedAvailabilityGate = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        if #available(macOS 26.0, *) {
            usedAvailabilityGate = true
            let g = NSGlassEffectView(frame: bounds)
            g.style = .regular
            g.cornerRadius = 16
            // Obsidian tint: dark, restrained, not a color statement.
            g.tintColor = NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.06, alpha: 0.42)
            if #available(macOS 27.0, *) {
                // Interactive glass behind interactive controls.
                g.effectIsInteractive = true
            }
            nativeGlass = g
            addSubview(g)
            backendName = "NSGlassEffectView"
        } else {
            configureFallback()
            addSubview(fallback)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func configureFallback() {
        fallback.material = .hudWindow
        fallback.blendingMode = .behindWindow
        fallback.state = .followsWindowActiveState
        fallback.appearance = NSAppearance(named: .darkAqua)
        fallback.wantsLayer = true
        fallback.layer?.masksToBounds = true
        fallback.layer?.cornerRadius = 16
    }

    var cornerRadius: CGFloat {
        get {
            if #available(macOS 26.0, *), let g = nativeGlass as? NSGlassEffectView {
                return g.cornerRadius
            }
            return fallback.layer?.cornerRadius ?? 16
        }
        set {
            if #available(macOS 26.0, *), let g = nativeGlass as? NSGlassEffectView {
                g.cornerRadius = newValue
            }
            fallback.layer?.cornerRadius = newValue
        }
    }

    func apply(vm: CompletionVM, expanded: Bool) {
        let appearance = NSAppearance(named: vm.dark ? .darkAqua : .aqua)
        if #available(macOS 26.0, *), let g = nativeGlass as? NSGlassEffectView {
            g.appearance = appearance
            g.cornerRadius = expanded ? 16 : bounds.height / 2
            // Reduce Transparency → more opaque obsidian tint.
            let tintAlpha: CGFloat = vm.reduceTransparency ? 0.96 : (vm.dark ? 0.42 : 0.28)
            g.tintColor = NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.06, alpha: tintAlpha)
            g.frame = bounds
        } else {
            fallback.frame = bounds
            fallback.appearance = appearance
            fallback.material = vm.reduceTransparency
                ? .windowBackground  // opaque system surface
                : (vm.dark ? .hudWindow : .popover)
            fallback.layer?.cornerRadius = expanded ? 16 : bounds.height / 2
        }
    }

    override func layout() {
        super.layout()
        if #available(macOS 26.0, *), let g = nativeGlass as? NSGlassEffectView {
            g.frame = bounds
        } else {
            fallback.frame = bounds
        }
    }
}
