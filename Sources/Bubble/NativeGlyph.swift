import AppKit
import QuartzCore

// LANE-GLYPH — sprint 7 D native icon/asset integration PREP.
//
// HARD RULES (do not weaken):
// - SF Symbols for the named vocabulary. No glitter mark, no paper plane, no Apple logo.
// - Descending Aperture is an ORIGINAL parametric lower arc (bold, round caps).
//   It is NOT a screenshot. The Gemini studio JPEG is visual reference only and
//   is never loaded, traced, or shipped.
// - Fake RMS default is zero/quiet. No constant glow, glitter, cartoon faces,
//   or fake progress. Clamp only real samples.
// - Reduce Motion: opacity only. Never rotate, spin, or sweep the arc.
// - Five visible states: idle, listen, work, done, held/error.
//   Calm arc is identity. One small truthful indicator. Labels kept.
// - Destructive controls are never icon-only.
// - This file is NOT wired into AgentSBubble. The integrator does that.
// - No URL session type. No network. No app launch.

// MARK: - Selected Gemini-final assets (PNG first, parametric fallback)

/// Loads the selected production assets from `design-candidates/gemini-final-svg/`.
/// Bundle resource first; known lane path fallback. Never the studio JPEG.
/// 16/32 are menu-bar templates (`isTemplate == true`). 1024 is app-icon prep.
enum SoloDiveAsset {
    static let glyph16Name = "solodive-glyph-16.png"
    static let glyph32Name = "solodive-glyph-32.png"
    static let icon1024Name = "solodive-icon-1024.png"

    /// Production: Contents/Resources/gemini-final-svg/. Lane/QA fallback is AGENT_TEST only.
    static var fallbackDirectories: [String] {
        #if AGENT_TEST
        // Only the explicit fixture resource directory supplied by test.sh.
        // No developer scratch paths or user-home fallback.
        if let dir = ProcessInfo.processInfo.environment["SOLODIVE_TEST_ASSETS_DIR"], !dir.isEmpty {
            return [dir]
        }
        return []
        #else
        []
        #endif
    }

    static func url(forName name: String) -> URL? {
        let base = (name as NSString).deletingPathExtension
        if let u = Bundle.main.url(forResource: base, withExtension: "png", subdirectory: "gemini-final-svg") {
            return u
        }
        if let u = Bundle.main.url(forResource: base, withExtension: "png") {
            return u
        }
        if let u = Bundle(for: GlyphStateView.self).url(forResource: base, withExtension: "png", subdirectory: "gemini-final-svg") {
            return u
        }
        for dir in fallbackDirectories {
            let p = dir + "/" + name
            if FileManager.default.fileExists(atPath: p) {
                return URL(fileURLWithPath: p)
            }
        }
        return nil
    }

    /// Decoded PNG. Nil when missing/corrupt (caller falls back to the arc).
    static func image(named name: String) -> NSImage? {
        if let u = url(forName: name), let img = NSImage(contentsOf: u) {
            return img
        }
        return nil
    }

    /// Menu-bar template. 16pt prefers the 16px PNG; 32pt the 32px PNG.
    /// `isTemplate == true` so the status item adapts to appearance.
    static func menuTemplate(pointSize: CGFloat) -> NSImage? {
        let name = pointSize >= 24 ? glyph32Name : glyph16Name
        guard let img = image(named: name) else { return nil }
        img.isTemplate = true
        img.accessibilityDescription = "SoloDive"
        return img
    }

    /// 1024 app-icon prep. Not a template (full-color obsidian tile + teal arc).
    static func appIcon() -> NSImage? {
        image(named: icon1024Name)
    }
}

// MARK: - SF Symbol vocabulary (Dot selection)

/// Native SF Symbol names for the expression kit. Raw values are the exact
/// system symbol names; tests resolve each via NSImage(systemSymbolName:).
enum GlyphSymbol: String, CaseIterable, Equatable {
    case mic = "mic.fill"
    case waiting = "hourglass"
    case confirm = "checkmark.circle.fill"
    case error = "exclamationmark.triangle.fill"
    case stop = "stop.fill"
    case pause = "pause.fill"
    case resume = "play.fill"
    case copy = "doc.on.doc"
    case expand = "arrow.up.left.and.arrow.down.right"
    case dismiss = "xmark"
    case history = "clock.arrow.circlepath"
    case settings = "slider.horizontal.3"
    case model = "cpu"
    case permissions = "lock.shield"
    case cost = "dollarsign.circle"

    /// Human label kept beside the glyph. Destructive actions are never icon-only.
    var label: String {
        switch self {
        case .mic: return "Mic"
        case .waiting: return "Waiting"
        case .confirm: return "Confirm"
        case .error: return "Error"
        case .stop: return "Stop"
        case .pause: return "Pause"
        case .resume: return "Resume"
        case .copy: return "Copy"
        case .expand: return "Expand"
        case .dismiss: return "Dismiss"
        case .history: return "History"
        case .settings: return "Settings"
        case .model: return "Model"
        case .permissions: return "Permissions"
        case .cost: return "Cost"
        }
    }

    var isDestructive: Bool {
        self == .stop || self == .dismiss
    }

    /// Resolve against the real system symbol set (not a simulated name).
    func image(pointSize: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
        let base = NSImage(systemSymbolName: rawValue, accessibilityDescription: label)
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        return base?.withSymbolConfiguration(cfg)
    }

    /// Menu-bar / toolbar template variant (monochrome, adapts to appearance).
    func templateImage(pointSize: CGFloat, weight: NSFont.Weight = .medium) -> NSImage? {
        guard let img = image(pointSize: pointSize, weight: weight) else { return nil }
        img.isTemplate = true
        return img
    }
}

// MARK: - Five visible states

/// Dot-selected five visible states. Expressive variants stay optional on
/// explicit interaction. No cartoon UI clutter.
/// listen(live:) is truthful: live=false never pretends the mic is open.
enum GlyphVisibleState: Equatable {
    case idle
    case listen(live: Bool)
    case work
    case done
    case heldError(isError: Bool)

    /// Compact key for logs / AX / PNG names.
    var key: String {
        switch self {
        case .idle: return "idle"
        case .listen(let live): return live ? "listen" : "listen-quiet"
        case .work: return "work"
        case .done: return "done"
        case .heldError(let isErr): return isErr ? "error" : "held"
        }
    }

    /// Label ALWAYS accompanies color. Never icon-only state.
    var label: String {
        switch self {
        case .idle: return "Idle"
        case .listen(let live): return live ? "Listening" : "Mic off"
        case .work: return "Working"
        case .done: return "Finished"
        case .heldError(let isErr): return isErr ? "Error" : "Held"
        }
    }

    /// One small truthful indicator. Nil = no dot (quiet idle / non-live listen).
    /// Color-only state is forbidden; the label still ships beside the arc.
    func indicatorColor(dark: Bool, highContrast: Bool = false) -> NSColor? {
        let a: CGFloat = highContrast ? 1.0 : 0.94
        switch self {
        case .idle:
            // Quiet warm gray — presence, not activity.
            return NSColor(calibratedRed: 0.55, green: 0.58, blue: 0.62, alpha: 0.85)
        case .listen(let live):
            guard live else { return nil }  // no fake listening
            return NSColor(calibratedRed: 0.05, green: 0.72, blue: 0.68, alpha: a)
        case .work:
            return NSColor(calibratedRed: 0.16, green: 0.48, blue: 1.0, alpha: a)
        case .done:
            return NSColor(calibratedRed: 0.14, green: 0.74, blue: 0.36, alpha: a)
        case .heldError(let isErr):
            if isErr { return NSColor.systemRed.withAlphaComponent(a) }
            return NSColor(calibratedRed: 1.0, green: 0.70, blue: 0.12, alpha: a)
        }
    }

    /// Held uses the smaller 6pt dot (UX P0). Others 8pt. Idle 6pt quiet.
    var indicatorDiameter: CGFloat {
        switch self {
        case .idle, .heldError(isError: false): return 6
        default: return 8
        }
    }

    /// Map an AgentStage-like raw name. Mic liveness is caller-supplied so we
    /// never invent a live listen from a stage name alone.
    /// composing→listen, waiting/stopped→held family (five visible states).
    static func from(stage: String, micLive: Bool) -> GlyphVisibleState {
        switch stage {
        case "listening", "transcribing", "composing":
            return .listen(live: micLive)
        case "working":
            return .work
        case "answering", "ready":
            return .done
        case "held", "interrupted", "paused", "awaitingApproval", "waiting", "stopped":
            return .heldError(isError: false)
        case "error":
            return .heldError(isError: true)
        default:
            return .idle
        }
    }
}

// MARK: - Palette (matches Presentation.stateColor; adapts to appearance)

enum GlyphPalette {
    static let teal = NSColor(calibratedRed: 0.05, green: 0.72, blue: 0.68, alpha: 1)
    static let blue = NSColor(calibratedRed: 0.16, green: 0.48, blue: 1.0, alpha: 1)
    static let amber = NSColor(calibratedRed: 1.0, green: 0.70, blue: 0.12, alpha: 1)
    static let green = NSColor(calibratedRed: 0.14, green: 0.74, blue: 0.36, alpha: 1)
    static let idleGray = NSColor(calibratedRed: 0.55, green: 0.58, blue: 0.62, alpha: 0.85)

    /// Deep obsidian tile. Matches ObsidianBridge.obsidian.
    static let obsidian = NSColor(calibratedRed: 0.031, green: 0.035, blue: 0.047, alpha: 0.96)

    /// Brand arc teal. Slightly lighter on light appearance for contrast on the
    /// obsidian tile (tile stays dark in both appearances — it is the identity).
    static func arc(dark: Bool) -> NSColor {
        dark
            ? NSColor(calibratedRed: 0.10, green: 0.78, blue: 0.72, alpha: 1)
            : NSColor(calibratedRed: 0.02, green: 0.62, blue: 0.58, alpha: 1)
    }

    static func label(dark: Bool, highContrast: Bool = false) -> NSColor {
        if highContrast { return dark ? .white : .black }
        return dark ? NSColor.white.withAlphaComponent(0.92) : NSColor.black.withAlphaComponent(0.88)
    }
}

// MARK: - Fake RMS → zero/quiet

/// Replace any nonzero synthetic baseline with zero/quiet until actual sampled
/// mic input. No constant glow. Clamp only real samples.
///
/// Integrator: replace Presentation `CompletionVM.initial` levels
/// `[0.2, 0.4, 0.3, 0.5, 0.25]` and the synthetic `.levels([0.3, 0.7, ...])`
/// preview with `GlyphLevels.quiet` / `GlyphLevels.from(rms:)`.
struct GlyphRMS: Equatable {
    /// 0...1 after clamp. 0 when quiet / no live sample.
    var value: Double
    /// True only when a real sample arrived. Never true for the default.
    var isLive: Bool

    static let quiet = GlyphRMS(value: 0, isLive: false)

    init(value: Double, isLive: Bool) {
        self.value = value
        self.isLive = isLive
    }

    /// Default is zero/quiet. No fake waveform, no glow floor.
    init() {
        self.value = 0
        self.isLive = false
    }

    /// Clamp ONLY a real sample. Non-finite / nil stays quiet.
    /// A real 0 or negative sample is live silence (clamped to 0), not fake signal.
    static func clamped(_ raw: Double?) -> GlyphRMS {
        guard let r = raw, r.isFinite else { return .quiet }
        return GlyphRMS(value: min(max(0, r), 1), isLive: true)
    }

    /// Old fake baseline must never round-trip as live.
    static let forbiddenFakeBaseline: [CGFloat] = [0.2, 0.4, 0.3, 0.5, 0.25]
}

/// Five-bar levels for the existing wave surfaces. Zero default.
/// Integrator drops this in; do not keep a decorative idle waveform.
enum GlyphLevels {
    static let barCount = 5
    static let quiet: [CGFloat] = .init(repeating: 0, count: barCount)

    /// Map real RMS to bar heights 0...1. Quiet in → all zeros out.
    /// No minimum height floor (the old `max(4, ...)` / `max(0.05, ...)`
    /// invented motion on silence).
    static func from(rms: GlyphRMS) -> [CGFloat] {
        guard rms.isLive, rms.value > 0 else { return quiet }
        let v = CGFloat(rms.value)
        let weights: [CGFloat] = [0.55, 0.85, 1.0, 0.80, 0.50]
        return weights.map { min(1, max(0, v * $0)) }
    }
}

// MARK: - Reduce Motion (opacity only)

enum GlyphMotion {
    /// Short crossfade. Never a sweep, pulse, spin, or geometry tween.
    static let reduceMotionCrossfade: CFTimeInterval = 0.12

    /// Apply opacity only. Explicitly does not add a rotation, scale,
    /// or path animation to the aperture.
    static func applyOpacity(_ layer: CALayer, opacity: CGFloat, reduceMotion: Bool, animated: Bool) {
        layer.removeAnimation(forKey: "glyphOpacity")
        if reduceMotion || !animated {
            // Never add a spin/sweep to the aperture. Opacity only.
            layer.opacity = Float(opacity)
            return
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.duration = reduceMotionCrossfade
        fade.fromValue = layer.opacity
        fade.toValue = Float(opacity)
        layer.add(fade, forKey: "glyphOpacity")
        layer.opacity = Float(opacity)
    }

    /// Guard: the aperture layer must never carry a rotation animation.
    static func hasArcRotation(_ layer: CALayer) -> Bool {
        let keys = layer.animationKeys() ?? []
        return keys.contains { $0.contains("rotation") || $0.contains("spin") }
    }
}

// MARK: - Descending Aperture (original mark)

/// Original parametric Descending Aperture: one bold lower arc, round caps.
/// Geometry is computed from center/radius/angles — not sampled from the
/// Gemini JPEG (which is a 2048px studio shot on white with a drop shadow
/// and is NOT a deployable icon).
enum DescendingAperture {
    /// Lower-arc sweep. AppKit angles: 0° right, 90° top, 270° bottom.
    /// 150° → 30° counterclockwise passes through 270° (the descending bowl).
    static let startAngle: CGFloat = 150
    static let endAngle: CGFloat = 30

    /// Bold stroke. 16px menu-bar stays legible (3pt). Scales for 32 / 128.
    static func lineWidth(for size: CGFloat) -> CGFloat {
        if size <= 16 { return 3.0 }
        if size <= 22 { return 4.0 }
        if size <= 32 { return 5.5 }
        if size <= 64 { return max(8, size * 0.16) }
        return max(12, size * 0.14)
    }

    /// Arc center sits slightly above middle so the lower bowl has room.
    static func center(in bounds: NSRect) -> CGPoint {
        let size = min(bounds.width, bounds.height)
        return CGPoint(x: bounds.midX, y: bounds.midY + size * 0.08)
    }

    static func radius(in bounds: NSRect) -> CGFloat {
        min(bounds.width, bounds.height) * 0.32
    }

    /// NSBezierPath lower arc. Round caps. Open stroke (not a closed ring).
    static func path(in bounds: NSRect, lineWidth overrideWidth: CGFloat? = nil) -> NSBezierPath {
        let size = max(1, min(bounds.width, bounds.height))
        let lw = overrideWidth ?? lineWidth(for: size)
        let p = NSBezierPath()
        p.appendArc(
            withCenter: center(in: bounds),
            radius: radius(in: bounds),
            startAngle: startAngle,
            endAngle: endAngle,
            clockwise: false  // counterclockwise = through the bottom
        )
        p.lineWidth = lw
        p.lineCapStyle = .round
        p.lineJoinStyle = .round
        return p
    }

    /// CALayer shape. Same geometry. No implicit rotation.
    static func shapeLayer(bounds: NSRect, color: NSColor, lineWidth overrideWidth: CGFloat? = nil) -> CAShapeLayer {
        let l = CAShapeLayer()
        let size = max(1, min(bounds.width, bounds.height))
        l.frame = bounds
        l.bounds = NSRect(origin: .zero, size: bounds.size)
        l.position = bounds.origin
        l.path = cgPath(in: NSRect(origin: .zero, size: bounds.size), lineWidth: overrideWidth)
        l.strokeColor = color.cgColor
        l.fillColor = NSColor.clear.cgColor
        l.lineWidth = overrideWidth ?? Self.lineWidth(for: size)
        l.lineCap = .round
        l.lineJoin = .round
        l.opacity = 1
        return l
    }

    /// CGPath for CAShapeLayer. Same angles as the NSBezierPath.
    static func cgPath(in bounds: NSRect, lineWidth overrideWidth: CGFloat? = nil) -> CGPath {
        let size = max(1, min(bounds.width, bounds.height))
        let c = CGPoint(
            x: bounds.midX,
            y: bounds.midY + size * 0.08
        )
        let r = min(bounds.width, bounds.height) * 0.32
        let p = CGMutablePath()
        p.addArc(
            center: c,
            radius: r,
            startAngle: startAngle * .pi / 180,
            endAngle: endAngle * .pi / 180,
            clockwise: false  // CGPath: false = counterclockwise through bottom in y-up
        )
        return p
    }

    /// Obsidian rounded tile + one bold teal lower arc. Original mark.
    /// No drop shadow, no white studio background, no glow bloom.
    static func drawTile(in bounds: NSRect, dark: Bool = true) {
        let size = min(bounds.width, bounds.height)
        let tile = NSRect(
            x: bounds.midX - size / 2,
            y: bounds.midY - size / 2,
            width: size,
            height: size
        )
        let radius = size * 0.2237  // macOS icon squircle-ish
        let path = NSBezierPath(roundedRect: tile, xRadius: radius, yRadius: radius)
        GlyphPalette.obsidian.setFill()
        path.fill()
        let arc = self.path(in: tile, lineWidth: lineWidth(for: size))
        GlyphPalette.arc(dark: dark).setStroke()
        arc.stroke()
    }

    /// Monochrome template glyph for the menu bar. Arc only (no tile).
    /// Prefers the selected 16/32 PNG templates. Parametric arc is the
    /// fallback when the bundle resource is missing. Never the JPEG.
    static func menuBarTemplate(pointSize: CGFloat) -> NSImage {
        if let png = SoloDiveAsset.menuTemplate(pointSize: pointSize) {
            return png
        }
        let size = NSSize(width: pointSize, height: pointSize)
        let img = NSImage(size: size, flipped: false) { rect in
            let p = path(in: rect, lineWidth: lineWidth(for: pointSize))
            NSColor.black.setStroke()
            p.stroke()
            return true
        }
        img.isTemplate = true
        return img
    }

    /// Transparent foreground (tile + arc) for icon composition. Not the JPEG.
    static func tileImage(pixelSize: Int, dark: Bool = true) -> NSImage {
        let s = CGFloat(pixelSize)
        let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { rect in
            drawTile(in: rect, dark: dark)
            return true
        }
        return img
    }
}

// MARK: - Swarm fallback (only if legible at 16px)

/// Custom fallback swarm mark: three coordinated dots (leader + two).
/// Not a glitter mark. Not a cartoon face. Shipped only if a real 16px
/// offscreen render has enough ink to be legible.
enum SwarmGlyph {
    /// Leader slightly larger. Diagonal cascade — a coordinated cluster,
    /// not a cartoon face.
    static func dots(in bounds: NSRect) -> [(center: CGPoint, radius: CGFloat)] {
        let s = min(bounds.width, bounds.height)
        return [
            (CGPoint(x: bounds.midX - s * 0.22, y: bounds.midY + s * 0.22), s * 0.13),
            (CGPoint(x: bounds.midX, y: bounds.midY), s * 0.16),
            (CGPoint(x: bounds.midX + s * 0.22, y: bounds.midY - s * 0.22), s * 0.13),
        ]
    }

    static func path(in bounds: NSRect) -> NSBezierPath {
        let p = NSBezierPath()
        for d in dots(in: bounds) {
            let oval = NSBezierPath(
                ovalIn: NSRect(
                    x: d.center.x - d.radius,
                    y: d.center.y - d.radius,
                    width: d.radius * 2,
                    height: d.radius * 2
                )
            )
            p.append(oval)
        }
        return p
    }

    /// Real 16px offscreen render. Legible = ink ratio in [0.10, 0.55]
    /// (not invisible, not a blob). Uses the production draw path.
    static func isLegibleAt16px() -> Bool {
        let ratio = NativeGlyph.inkRatio(size: 16) { rect in
            NSColor.black.setFill()
            path(in: rect).fill()
        }
        return ratio >= 0.10 && ratio <= 0.55
    }

    /// Fallback image. Nil when 16px is not legible (do not ship a blur).
    static func templateImage(pixelSize: Int) -> NSImage? {
        guard isLegibleAt16px() || pixelSize > 16 else { return nil }
        let s = CGFloat(pixelSize)
        let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { rect in
            NSColor.black.setFill()
            path(in: rect).fill()
            return true
        }
        img.isTemplate = true
        return img
    }
}

// MARK: - Actions (labels kept; destructive never icon-only)

struct GlyphActionItem: Equatable {
    let symbol: GlyphSymbol
    let title: String
    let isDestructive: Bool

    init?(symbol: GlyphSymbol, title: String, isDestructive: Bool? = nil) {
        let destructive = isDestructive ?? symbol.isDestructive
        // HARD: no icon-only destructive controls.
        guard !(destructive && title.trimmingCharacters(in: .whitespaces).isEmpty) else { return nil }
        self.symbol = symbol
        self.title = title
        self.isDestructive = destructive
    }

    var accessibilityLabel: String { title }
}

// MARK: - NativeGlyph rendering

enum NativeGlyph {
    /// Offscreen bitmap draw. Real pixels, not a simulated size.
    static func bitmapRep(pixels: Int, scale: Int = 1, draw: (NSRect) -> Void) -> NSBitmapImageRep {
        let px = max(1, pixels * max(1, scale))
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: px,
            pixelsHigh: px,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        rep.size = NSSize(width: pixels, height: pixels)
        NSGraphicsContext.saveGraphicsState()
        let ctx = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.current = ctx
        draw(NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    /// Fraction of pixels with alpha > 0.08. Used for non-empty / legibility.
    static func inkRatio(size: Int, draw: (NSRect) -> Void) -> Double {
        let rep = bitmapRep(pixels: size, scale: 1, draw: draw)
        var ink = 0
        let total = size * size
        for y in 0..<size {
            for x in 0..<size {
                if let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.08 { ink += 1 }
            }
        }
        return Double(ink) / Double(max(1, total))
    }

    /// PNG data from a rep. Color space preserved.
    static func png(_ rep: NSBitmapImageRep) -> Data? {
        rep.representation(using: .png, properties: [:])
    }

    /// Menu-bar template at exact 16 / 32. PNG resource first, arc fallback.
    static func menuBarImage(pointSize: CGFloat) -> NSImage {
        DescendingAperture.menuBarTemplate(pointSize: pointSize)
    }

    /// True when the selected 16px PNG template loaded (not the parametric arc).
    static func usesPNGMenuTemplate(pointSize: CGFloat) -> Bool {
        SoloDiveAsset.menuTemplate(pointSize: pointSize) != nil
    }

    /// App-icon prep: selected 1024 PNG, parametric tile fallback.
    static func appIconImage() -> NSImage {
        if let png = SoloDiveAsset.appIcon() {
            return png
        }
        return DescendingAperture.tileImage(pixelSize: 1024, dark: true)
    }

    /// True when the selected 1024 PNG loaded.
    static func usesPNGAppIcon() -> Bool {
        SoloDiveAsset.appIcon() != nil
    }

    /// State snapshot: calm arc + one small indicator + label.
    /// Used for QA PNGs and as the reference composition for the integrator.
    static func stateSnapshot(
        _ state: GlyphVisibleState,
        size: CGFloat = 48,
        dark: Bool = true,
        reduceMotion: Bool = false,
        rms: GlyphRMS = .quiet,
        includeLabel: Bool = true
    ) -> NSImage {
        let w = includeLabel ? size + 72 : size
        let h = max(size, 24)
        let img = NSImage(size: NSSize(width: w, height: h), flipped: false) { rect in
            let arcRect = NSRect(x: 2, y: (rect.height - size) / 2, width: size, height: size)
            // Calm identity arc (teal). Does not change shape per state.
            let arc = DescendingAperture.path(in: arcRect)
            GlyphPalette.arc(dark: dark).setStroke()
            arc.stroke()

            // One small truthful indicator. listen(live:false) draws none.
            if let col = state.indicatorColor(dark: dark) {
                let d = state.indicatorDiameter
                // Indicator sits at the lower-right of the arc, not a halo.
                let ix = arcRect.maxX - d * 0.4
                let iy = arcRect.midY - d * 0.9
                let dot = NSBezierPath(ovalIn: NSRect(x: ix, y: iy, width: d, height: d))
                col.setFill()
                dot.fill()
            }

            if includeLabel {
                let font = NSFont.systemFont(ofSize: 11, weight: .medium)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: GlyphPalette.label(dark: dark),
                ]
                let s = NSAttributedString(string: state.label, attributes: attrs)
                let ts = s.size()
                s.draw(
                    at: CGPoint(
                        x: arcRect.maxX + 8,
                        y: (rect.height - ts.height) / 2
                    )
                )
            }
            return true
        }
        _ = reduceMotion  // snapshots are static; RM is opacity-only at runtime
        return img
    }

    /// CALayer composition the integrator can drop into the pill / status item.
    /// Aperture never rotates. Indicator is a separate sublayer.
    static func makeIdentityLayers(bounds: NSRect, dark: Bool = true) -> (arc: CAShapeLayer, indicator: CALayer) {
        let arc = DescendingAperture.shapeLayer(
            bounds: bounds,
            color: GlyphPalette.arc(dark: dark)
        )
        let ind = CALayer()
        ind.cornerRadius = 4
        ind.masksToBounds = true
        return (arc, ind)
    }
}

// MARK: - State view (optional drop-in; integrator wires, this lane does not)

/// Small AppKit view for the five visible states. Labels kept.
/// Not installed in AgentSBubble by this lane.
final class GlyphStateView: NSView {
    private let arcLayer = CAShapeLayer()
    private let indicator = CALayer()
    private let label = NSTextField(labelWithString: "Idle")

    var state: GlyphVisibleState = .idle {
        didSet { apply() }
    }
    var dark: Bool = true {
        didSet { apply() }
    }
    var reduceMotion: Bool = false {
        didSet { apply() }
    }
    var rms: GlyphRMS = .quiet {
        didSet { apply() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        arcLayer.fillColor = NSColor.clear.cgColor
        arcLayer.lineCap = .round
        arcLayer.lineJoin = .round
        layer?.addSublayer(arcLayer)
        indicator.cornerRadius = 3
        indicator.masksToBounds = true
        layer?.addSublayer(indicator)
        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        addSubview(label)
        apply()
    }

    required init?(coder: NSCoder) { fatalError("GlyphStateView is code-only") }

    override func layout() {
        super.layout()
        let arcSize = min(bounds.height, 32)
        let arcRect = NSRect(
            x: 4,
            y: (bounds.height - arcSize) / 2,
            width: arcSize,
            height: arcSize
        )
        arcLayer.frame = arcRect
        arcLayer.bounds = NSRect(origin: .zero, size: arcRect.size)
        arcLayer.path = DescendingAperture.cgPath(
            in: NSRect(origin: .zero, size: arcRect.size),
            lineWidth: DescendingAperture.lineWidth(for: arcSize)
        )
        arcLayer.lineWidth = DescendingAperture.lineWidth(for: arcSize)
        apply()
    }

    private func apply() {
        wantsLayer = true
        arcLayer.strokeColor = GlyphPalette.arc(dark: dark).cgColor
        label.stringValue = state.label
        label.textColor = GlyphPalette.label(dark: dark)
        // Reduce Motion: opacity only. Never rotate the arc.
        GlyphMotion.applyOpacity(arcLayer, opacity: 1, reduceMotion: reduceMotion, animated: !reduceMotion)

        if let col = state.indicatorColor(dark: dark) {
            let d = state.indicatorDiameter
            indicator.isHidden = false
            indicator.backgroundColor = col.cgColor
            // Slight live-RMS grow, clamped; quiet stay at base diameter.
            let grow = rms.isLive ? CGFloat(rms.value) * 2 : 0
            let sz = d + grow
            indicator.frame = NSRect(
                x: bounds.width - sz - 4,
                y: (bounds.height - sz) / 2,
                width: sz,
                height: sz
            )
            indicator.cornerRadius = sz / 2
        } else {
            indicator.isHidden = true
        }

        let arcW = min(bounds.height, 32) + 8
        label.frame = NSRect(
            x: arcW + 4,
            y: (bounds.height - 16) / 2,
            width: max(40, bounds.width - arcW - 12),
            height: 16
        )
        setAccessibilityElement(true)
        setAccessibilityLabel("SoloDive \(state.label)")
        setAccessibilityRole(.image)
    }
}
