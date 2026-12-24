import Cocoa
import CoreGraphics

enum OverlayMode: String {
    case alwaysOn = "Always Show"
    case whenMoving = "Show While Moving"
    case off = "Hidden"
}

/// Phase 1: Bubble is the exclusive owner of conversational and completion UI.
/// Cursor keeps pointer, click ripple, target highlights and short action captions.
enum AgentLink {
    /// New HELD first. Legacy Bubble ID kept only so a stray old process is detected, never launched.
    static let bubbleBundleIDs = ["local.opensky.solo-dive-beta", "local.opensky.agent-bubble", "com.local.agent-s-bubble"]
    /// Exact validated HELD path. Never old quarantine / never /Applications/Agent! Bubble.app.
    static let heldAppPath = "/Applications/SoloDiveBeta-HELD-complete.app"
    /// Documented local IPC preserved: Cursor asks the runtime to present the last terminal reply.
    static let showLastReply = Notification.Name("local.opensky.agent-bubble.showLastReply")

    static func holdLatched() -> Bool {
        let sent = NSString(string: "~/.cache/safety-suspend.sentinel").expandingTildeInPath
        let ctrl = NSString(string: "~/.cache/skydive-control.json").expandingTildeInPath
        var malformed = false
        if let data = FileManager.default.contents(atPath: sent),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if (obj["latched"] as? Bool) == true, let r = obj["reason"] as? String, r.contains("safety") {
                return true
            }
        } else if FileManager.default.fileExists(atPath: sent) {
            malformed = true
        }
        if let data = FileManager.default.contents(atPath: ctrl),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if (obj["stop"] as? Bool) == true, let r = obj["reason"] as? String, r.contains("safety") {
                return true
            }
        } else if FileManager.default.fileExists(atPath: ctrl) {
            malformed = true
        }
        return malformed
    }
}

/// Atomic single-instance lock. The fd is intentionally left open for the process lifetime.
/// A second launch exits before any window is created (no force-terminate of a visible peer).
@discardableResult
func acquireInstanceLock(_ path: String) -> Bool {
    let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
    guard fd >= 0 else { return false }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        close(fd)
        return false
    }
    ftruncate(fd, 0)
    var pidLine = "\(ProcessInfo.processInfo.processIdentifier)\n"
    let ok = pidLine.withUTF8 { buf -> Bool in
        write(fd, buf.baseAddress, buf.count) == buf.count
    }
    return ok
}

struct ClickRipple {
    var position: NSPoint
    var age: CGFloat
    var maxAge: CGFloat
    var isRightClick: Bool
}

struct AgentTaskEntry: Decodable {
    let id: String
    let isSummary: Bool?
    let date: Double?
    let prompt: String?
    let summary: String?
}

final class CursorOverlayView: NSView {
    var targetLocation: NSPoint = NSEvent.mouseLocation
    var displayLocation: NSPoint = NSEvent.mouseLocation
    var velocity: NSPoint = .zero
    var pointerAlpha: CGFloat = 0.95
    var isPressed: Bool = false
    var ripples: [ClickRipple] = []

    // Skydive-style element highlight & pointer callout
    var highlightRect: NSRect = .zero
    var highlightAlpha: CGFloat = 0.0
    var pointerNote: String = ""
    var pointerNoteAlpha: CGFloat = 0.0

    // Skydive-style on-screen writer state
    var writerAlpha: CGFloat = 0.0
    var writerPrompt: String = ""
    var writerFullText: String = ""
    var writerVisibleChars: Int = 0
    var writerIsTyping: Bool = false
    var writerStatusText: String? = nil // e.g. "Agent! is working…"
    var cursorBlinkPhase: CGFloat = 0.0

    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let origin = window?.frame.origin ?? .zero

        // 1. Draw Skydive element highlight box (when clicking/annotating UI)
        if highlightAlpha > 0.02 && highlightRect.width > 4 && highlightRect.height > 4 {
            let localRect = CGRect(
                x: highlightRect.origin.x - origin.x - 4,
                y: highlightRect.origin.y - origin.y - 4,
                width: highlightRect.width + 8,
                height: highlightRect.height + 8
            )
            let boxPath = CGPath(roundedRect: localRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
            ctx.saveGState()
            ctx.setFillColor(NSColor(calibratedRed: 0.0, green: 0.85, blue: 1.0, alpha: 0.12 * highlightAlpha).cgColor)
            ctx.addPath(boxPath)
            ctx.fillPath()
            ctx.setStrokeColor(NSColor(calibratedRed: 0.0, green: 0.88, blue: 1.0, alpha: 0.88 * highlightAlpha).cgColor)
            ctx.setLineWidth(2.0)
            ctx.addPath(boxPath)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // 1b. Draw click ripples
        for ripple in ripples {
            let progress = min(1.0, max(0.0, ripple.age / ripple.maxAge))
            let alpha = (1.0 - progress) * 0.85
            let radius = 10.0 + progress * 34.0
            let localPt = NSPoint(x: ripple.position.x - origin.x, y: ripple.position.y - origin.y)

            let color = ripple.isRightClick
                ? NSColor(calibratedRed: 0.72, green: 0.42, blue: 1.0, alpha: alpha)
                : NSColor(calibratedRed: 0.22, green: 0.76, blue: 1.0, alpha: alpha)

            ctx.saveGState()
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(2.6 * (1.0 - progress * 0.5))
            ctx.strokeEllipse(in: CGRect(
                x: localPt.x - radius,
                y: localPt.y - radius,
                width: radius * 2.0,
                height: radius * 2.0
            ))

            if progress < 0.55 {
                let innerProgress = progress / 0.55
                let innerAlpha = (1.0 - innerProgress) * 0.45
                let innerRadius = 4.0 + innerProgress * 16.0
                ctx.setFillColor(color.withAlphaComponent(innerAlpha).cgColor)
                ctx.fillEllipse(in: CGRect(
                    x: localPt.x - innerRadius,
                    y: localPt.y - innerRadius,
                    width: innerRadius * 2.0,
                    height: innerRadius * 2.0
                ))
            }
            ctx.restoreGState()
        }

        // 2. Draw Skydive-style on-screen writer card on active screen
        if writerAlpha > 0.02 {
            drawWriterOverlay(ctx: ctx, windowOrigin: origin)
        }

        // 3. Draw 2nd mouse pointer
        guard pointerAlpha > 0.02 else { return }

        let tip = NSPoint(x: displayLocation.x - origin.x, y: displayLocation.y - origin.y)

        ctx.saveGState()
        let haloRadius: CGFloat = isPressed ? 22.0 : 18.0
        let haloColor = NSColor(calibratedRed: 0.16, green: 0.68, blue: 1.0, alpha: 0.28 * pointerAlpha)
        ctx.setFillColor(haloColor.cgColor)
        ctx.fillEllipse(in: CGRect(
            x: tip.x - haloRadius * 0.55,
            y: tip.y - haloRadius * 0.65,
            width: haloRadius,
            height: haloRadius
        ))

        let tilt = max(-0.22, min(0.22, velocity.x * 0.008))
        ctx.translateBy(x: tip.x, y: tip.y)
        ctx.rotate(by: tilt)

        let scale: CGFloat = isPressed ? 0.90 : 1.0
        ctx.scaleBy(x: scale, y: scale)

        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: 0, y: -22))
        path.addLine(to: CGPoint(x: 5.5, y: -17))
        path.addLine(to: CGPoint(x: 10.0, y: -26))
        path.addLine(to: CGPoint(x: 13.5, y: -24.2))
        path.addLine(to: CGPoint(x: 9.0, y: -15.4))
        path.addLine(to: CGPoint(x: 16.0, y: -15.4))
        path.closeSubpath()

        ctx.setShadow(
            offset: CGSize(width: 0, height: -2),
            blur: 6,
            color: NSColor(calibratedRed: 0.05, green: 0.45, blue: 0.95, alpha: 0.55 * pointerAlpha).cgColor
        )

        ctx.addPath(path)
        ctx.setFillColor(NSColor(calibratedRed: 0.14, green: 0.66, blue: 1.0, alpha: 0.95 * pointerAlpha).cgColor)
        ctx.fillPath()

        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.addPath(path)
        ctx.setStrokeColor(NSColor(white: 1.0, alpha: 0.96 * pointerAlpha).cgColor)
        ctx.setLineWidth(1.8)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        // Skydive-style callout pill next to pointer (shows live note when acting, or "Agent!" badge)
        let showNote = pointerNoteAlpha > 0.08 && !pointerNote.isEmpty
        let badgeText = showNote ? pointerNote : "Agent!"
        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: showNote ? 10.5 : 8.5, weight: .semibold),
            .foregroundColor: NSColor(white: 1.0, alpha: 0.96 * pointerAlpha)
        ]
        let label = NSAttributedString(string: badgeText, attributes: badgeAttrs)
        let textSz = label.size()
        let pillW = max(42, textSz.width + 14)
        let pillH: CGFloat = showNote ? 20 : 14
        let badgeRect = CGRect(x: 15, y: -14 - pillH, width: pillW, height: pillH)
        let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: pillH / 2, cornerHeight: pillH / 2, transform: nil)
        ctx.addPath(badgePath)
        ctx.setFillColor(NSColor(calibratedRed: 0.06, green: 0.10, blue: 0.18, alpha: 0.88 * pointerAlpha).cgColor)
        ctx.fillPath()
        ctx.addPath(badgePath)
        ctx.setStrokeColor(NSColor(calibratedRed: 0.22, green: 0.78, blue: 1.0, alpha: 0.80 * pointerAlpha).cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        label.draw(at: NSPoint(x: 22.0, y: badgeRect.minY + (pillH - textSz.height) / 2))

        ctx.restoreGState()
    }

    private func drawWriterOverlay(ctx: CGContext, windowOrigin: NSPoint) {
        let activeScreen = NSScreen.screens.first(where: { $0.frame.contains(targetLocation) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = activeScreen else { return }

        let visibleFrame = screen.visibleFrame
        let cardWidth: CGFloat = min(560, visibleFrame.width - 48)
        let padX: CGFloat = 18
        let padY: CGFloat = 14

        // Status-only compact pill when Agent! is working
        if let status = writerStatusText, writerFullText.isEmpty {
            let statusAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor(white: 0.96, alpha: writerAlpha)
            ]
            let attrStatus = NSAttributedString(string: status, attributes: statusAttrs)
            let textSize = attrStatus.size()
            let pillW = textSize.width + 44
            let pillH: CGFloat = 34
            let pillX = (visibleFrame.midX - windowOrigin.x) - pillW * 0.5
            let pillY = (visibleFrame.maxY - windowOrigin.y) - pillH - 14
            let rect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
            let bgPath = CGPath(roundedRect: rect, cornerWidth: 17, cornerHeight: 17, transform: nil)

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -4), blur: 16, color: NSColor.black.withAlphaComponent(0.35 * writerAlpha).cgColor)
            ctx.addPath(bgPath)
            ctx.setFillColor(NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 0.88 * writerAlpha).cgColor)
            ctx.fillPath()
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.addPath(bgPath)
            ctx.setStrokeColor(NSColor(calibratedRed: 0.22, green: 0.76, blue: 1.0, alpha: 0.6 * writerAlpha).cgColor)
            ctx.setLineWidth(1.2)
            ctx.strokePath()

            // Pulsing cyan dot
            let pulse = 0.55 + 0.45 * sin(cursorBlinkPhase * 2.0)
            ctx.setFillColor(NSColor(calibratedRed: 0.22, green: 0.82, blue: 1.0, alpha: pulse * writerAlpha).cgColor)
            ctx.fillEllipse(in: CGRect(x: pillX + 14, y: pillY + 12.5, width: 9, height: 9))
            attrStatus.draw(at: NSPoint(x: pillX + 30, y: pillY + 9))
            ctx.restoreGState()
            return
        }

        // Full typewriter response card
        let count = max(0, min(writerFullText.count, writerVisibleChars))
        let idx = writerFullText.index(writerFullText.startIndex, offsetBy: count)
        var shown = String(writerFullText[..<idx])
        if writerIsTyping || sin(cursorBlinkPhase) > 0 {
            if writerIsTyping {
                shown += " ▍"
            }
        }

        let bodyParagraph = NSMutableParagraphStyle()
        bodyParagraph.lineSpacing = 3.5

        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .regular),
            .foregroundColor: NSColor(white: 0.96, alpha: writerAlpha),
            .paragraphStyle: bodyParagraph
        ]
        let bodyAttrStr = NSAttributedString(string: shown, attributes: bodyAttrs)
        let maxTextW = cardWidth - padX * 2
        let bodyRect = bodyAttrStr.boundingRect(
            with: NSSize(width: maxTextW, height: 260),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let clampedBodyH = min(240, max(20, ceil(bodyRect.height)))
        let headerH: CGFloat = 22
        let cardH = padY * 2 + headerH + 6 + clampedBodyH

        let cardX = (visibleFrame.midX - windowOrigin.x) - cardWidth * 0.5
        let slideOffset = (1.0 - writerAlpha) * 10.0
        let cardY = (visibleFrame.maxY - windowOrigin.y) - cardH - 14 + slideOffset
        let cardRect = CGRect(x: cardX, y: cardY, width: cardWidth, height: cardH)
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 16, cornerHeight: 16, transform: nil)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: -6),
            blur: 22,
            color: NSColor.black.withAlphaComponent(0.45 * writerAlpha).cgColor
        )
        ctx.addPath(cardPath)
        ctx.setFillColor(NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 0.90 * writerAlpha).cgColor)
        ctx.fillPath()

        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        ctx.addPath(cardPath)
        ctx.setStrokeColor(NSColor(calibratedRed: 0.22, green: 0.76, blue: 1.0, alpha: 0.55 * writerAlpha).cgColor)
        ctx.setLineWidth(1.25)
        ctx.strokePath()

        // Header dot + "Agent!" + prompt snippet
        let headerY = cardRect.maxY - padY - 14
        ctx.setFillColor(NSColor(calibratedRed: 0.22, green: 0.78, blue: 1.0, alpha: 0.95 * writerAlpha).cgColor)
        ctx.fillEllipse(in: CGRect(x: cardX + padX, y: headerY + 3, width: 8, height: 8))

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .bold),
            .foregroundColor: NSColor(calibratedRed: 0.45, green: 0.85, blue: 1.0, alpha: writerAlpha)
        ]
        NSAttributedString(string: "Agent!", attributes: titleAttrs).draw(at: NSPoint(x: cardX + padX + 14, y: headerY))

        if !writerPrompt.isEmpty {
            let trimmedPrompt = writerPrompt.count > 62 ? String(writerPrompt.prefix(62)) + "..." : writerPrompt
            let promptAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11.0, weight: .medium),
                .foregroundColor: NSColor(white: 0.72, alpha: writerAlpha)
            ]
            NSAttributedString(string: trimmedPrompt, attributes: promptAttrs).draw(at: NSPoint(x: cardX + padX + 64, y: headerY + 0.5))
        }

        // Body text
        let drawBodyRect = NSRect(
            x: cardX + padX,
            y: cardY + padY,
            width: maxTextW,
            height: clampedBodyH
        )
        bodyAttrStr.draw(with: drawBodyRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        ctx.restoreGState()
    }
}

final class OverlayWindow: NSWindow {
    init(frame: NSRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        sharingType = .none
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: OverlayWindow!
    private var overlayView: CursorOverlayView!
    private var statusItem: NSStatusItem!
    private var timer: Timer?

    private var mode: OverlayMode = .alwaysOn
    private var writerEnabled: Bool = false
    private var autoHideAgentAfterBubble: Bool = true
    private let agentBundleID = "Agent.app.toddbruss"
    private let bubbleBundleIDs = AgentLink.bubbleBundleIDs
    private var lastActivatedBundleID: String = ""
    private var pendingAutoHideWorkItem: DispatchWorkItem?
    private var userRequestedAgentOpen: Bool = false
    private var syntheticTargetUntil: Date = .distantPast
    private var lastPhysicalMouse: NSPoint = NSEvent.mouseLocation
    private var globalMouseMonitor: Any?
    private var prevLeftDown = false
    private var prevRightDown = false
    private var lastMovementTime = Date()
    private var lastTargetLocation = NSEvent.mouseLocation

    // Task history & token usage watching
    private let taskHistoryURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Agent/task_history.json")
    private let tokenUsageURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Agent/token_usage_session.json")
    private let skydiveStatusURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".cache/skydive-status.json")

    private var lastTaskModDate: Date?
    private var lastTokenModDate: Date?
    private var lastSkydiveCursorTs: Double = 0
    private var agentCursorLockUntil: Date = .distantPast
    private var lastSeenSignature: String = ""
    private var latestEntry: AgentTaskEntry?

    private var writerTargetAlpha: CGFloat = 0.0
    private var writerFinishedTime: Date?
    private var writerCharAccumulator: CGFloat = 0.0
    private var pollTickCounter: Int = 0

    private var alwaysOnItem: NSMenuItem!
    private var whenMovingItem: NSMenuItem!
    private var offItem: NSMenuItem!
    private var writerToggleItem: NSMenuItem!
    private var autoHideToggleItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Phase 1: atomic single instance. The new process exits before any window exists.
        guard acquireInstanceLock("/tmp/com.local.agent-cursor-overlay.lock") else {
            exit(0)
        }
        let unionFrame = computeAllScreensFrame()
        window = OverlayWindow(frame: unionFrame)
        overlayView = CursorOverlayView(frame: NSRect(origin: .zero, size: unionFrame.size))
        window.contentView = overlayView
        window.orderFrontRegardless()

        lastActivatedBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(appDidActivate(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        seedInitialTaskState()
        setupMenuBar()
        installGlobalMouseMonitor()
        startTrackingTimer()
    }

    private func isAgentFrontmost() -> Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == agentBundleID
    }

    private func scheduleHideAgent(delay: TimeInterval = 0.60) {
        guard autoHideAgentAfterBubble, !userRequestedAgentOpen else { return }
        // P0: no hide race with AXConfirm. Never hide Firefox / modal / other apps.
        if FileManager.default.fileExists(atPath: "/tmp/local.opensky.agent-bubble.delivering") { return }
        guard isAgentFrontmost() else { return }
        pendingAutoHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.autoHideAgentAfterBubble, !self.userRequestedAgentOpen else { return }
            if FileManager.default.fileExists(atPath: "/tmp/local.opensky.agent-bubble.delivering") { return }
            if !isAgentFrontmost() { return }  // never hide Firefox / modal / other
            if let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == self.agentBundleID }),
               !app.isTerminated {
                app.hide()
            }
        }
        pendingAutoHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    @objc private func appDidActivate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bid = app.bundleIdentifier else { return }

        lastActivatedBundleID = bid

        if bid == agentBundleID {
            if autoHideAgentAfterBubble && !userRequestedAgentOpen {
                // Keep Agent! in background (Bubble is LSUIElement so it doesn't fire didActivate)
                scheduleHideAgent(delay: 0.60)
            } else {
                // User explicitly opened Agent! UI: keep it open and suppress duplicate HUD
                pendingAutoHideWorkItem?.cancel()
                writerTargetAlpha = 0.0
                overlayView.writerStatusText = nil
                overlayView.needsDisplay = true
            }
        } else if userRequestedAgentOpen {
            // User switched away from Agent! after inspecting it -> resume background mode
            userRequestedAgentOpen = false
        }
    }

    private func computeAllScreensFrame() -> NSRect {
        let screens = NSScreen.screens
        guard let first = screens.first else {
            return NSRect(x: 0, y: 0, width: 1440, height: 900)
        }
        return screens.dropFirst().reduce(first.frame) { $0.union($1.frame) }
    }

    @objc private func screensChanged() {
        let unionFrame = computeAllScreensFrame()
        window.setFrame(unionFrame, display: true)
        overlayView.frame = NSRect(origin: .zero, size: unionFrame.size)
        overlayView.needsDisplay = true
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: "cursorarrow.motionlines", accessibilityDescription: "Agent! Cursor") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "2nd"
            }
            button.toolTip = "Agent! 2nd Pointer & On-Screen Writer"
        }

        let menu = NSMenu()
        let titleItem = NSMenuItem(title: "Agent! Cursor & Overlay", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)
        menu.addItem(.separator())

        alwaysOnItem = NSMenuItem(title: "Pointer: Always Show", action: #selector(selectAlwaysOn), keyEquivalent: "")
        alwaysOnItem.target = self
        menu.addItem(alwaysOnItem)

        whenMovingItem = NSMenuItem(title: "Pointer: Show While Moving", action: #selector(selectWhenMoving), keyEquivalent: "")
        whenMovingItem.target = self
        menu.addItem(whenMovingItem)

        offItem = NSMenuItem(title: "Pointer: Hidden", action: #selector(selectOff), keyEquivalent: "")
        offItem.target = self
        menu.addItem(offItem)

        menu.addItem(.separator())

        writerToggleItem = NSMenuItem(title: "On-Screen Text Writer", action: #selector(toggleWriter), keyEquivalent: "")
        writerToggleItem.target = self
        menu.addItem(writerToggleItem)

        autoHideToggleItem = NSMenuItem(title: "Keep Agent! in Background", action: #selector(toggleAutoHide), keyEquivalent: "")
        autoHideToggleItem.target = self
        menu.addItem(autoHideToggleItem)

        let openAgentItem = NSMenuItem(title: "Open Agent! Window", action: #selector(openAgentWindow), keyEquivalent: "")
        openAgentItem.target = self
        menu.addItem(openAgentItem)

        let showLastItem = NSMenuItem(title: "Show Last Agent! Reply", action: #selector(showLastReply), keyEquivalent: "")
        showLastItem.target = self
        menu.addItem(showLastItem)

        let hideNowItem = NSMenuItem(title: "Dismiss Text Overlay", action: #selector(dismissOverlay), keyEquivalent: "")
        hideNowItem.target = self
        menu.addItem(hideNowItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit Agent! Cursor", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        updateMenuChecks()
    }

    private func updateMenuChecks() {
        alwaysOnItem.state = (mode == .alwaysOn) ? .on : .off
        whenMovingItem.state = (mode == .whenMoving) ? .on : .off
        offItem.state = (mode == .off) ? .on : .off
        writerToggleItem.state = writerEnabled ? .on : .off
        autoHideToggleItem.state = autoHideAgentAfterBubble ? .on : .off
    }

    @objc private func selectAlwaysOn() { mode = .alwaysOn; updateMenuChecks(); overlayView.needsDisplay = true }
    @objc private func selectWhenMoving() { mode = .whenMoving; updateMenuChecks(); overlayView.needsDisplay = true }
    @objc private func selectOff() { mode = .off; updateMenuChecks(); overlayView.needsDisplay = true }

    @objc private func toggleWriter() {
        writerEnabled.toggle()
        if !writerEnabled {
            writerTargetAlpha = 0.0
        }
        updateMenuChecks()
        overlayView.needsDisplay = true
    }

    @objc private func toggleAutoHide() {
        autoHideAgentAfterBubble.toggle()
        if !autoHideAgentAfterBubble {
            pendingAutoHideWorkItem?.cancel()
        } else {
            userRequestedAgentOpen = false
            if isAgentFrontmost() { scheduleHideAgent(delay: 0.1) }
        }
        updateMenuChecks()
    }

    @objc private func openAgentWindow() {
        userRequestedAgentOpen = true
        pendingAutoHideWorkItem?.cancel()
        if let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == agentBundleID }) {
            app.unhide()
            app.activate(options: [.activateAllWindows])
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Agent!.app"))
        }
    }

    /// Show Last Reply is routed over documented local IPC to the current bundle only.
    /// No auto-start while held. Never old quarantine. Never /Applications/Agent! Bubble.app.
    /// Fresh hold/identity check before IPC and after any asynchronous launch. No delayed IPC after hold.
    @objc private func showLastReply() {
        if AgentLink.holdLatched() {
            NSLog("CURSOR hold-blocks-showLastReply")
            return
        }
        let intended = URL(fileURLWithPath: AgentLink.heldAppPath)
        if isBubbleRunning() {
            // Fresh hold before IPC.
            if AgentLink.holdLatched() { return }
            DistributedNotificationCenter.default().postNotificationName(
                AgentLink.showLastReply, object: nil, userInfo: nil, deliverImmediately: true)
            return
        }
        guard FileManager.default.fileExists(atPath: intended.path) else {
            NSLog("CURSOR held-app-missing")
            return
        }
        if AgentLink.holdLatched() { return }
        NSWorkspace.shared.openApplication(at: intended, configuration: NSWorkspace.OpenConfiguration()) { running, error in
            guard error == nil, running?.bundleIdentifier == "local.opensky.solo-dive-beta" else {
                NSLog("CURSOR launch-wrong-id")
                return
            }
            if AgentLink.holdLatched() {
                NSLog("CURSOR hold-after-launch-blocks-IPC")
                return
            }
            DistributedNotificationCenter.default().postNotificationName(
                AgentLink.showLastReply, object: nil, userInfo: nil, deliverImmediately: true)
        }
    }

    @objc private func dismissOverlay() {
        writerTargetAlpha = 0.0
        overlayView.writerStatusText = nil
        overlayView.needsDisplay = true
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func seedInitialTaskState() {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: taskHistoryURL.path),
           let mod = attrs[.modificationDate] as? Date {
            lastTaskModDate = mod
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: tokenUsageURL.path),
           let mod = attrs[.modificationDate] as? Date {
            lastTokenModDate = mod
        }
        loadLatestEntry()
        if let entry = latestEntry {
            lastSeenSignature = "\(entry.id)|\(entry.summary ?? "")"
        }
    }

    private func loadLatestEntry() {
        guard let data = try? Data(contentsOf: taskHistoryURL),
              let entries = try? JSONDecoder().decode([AgentTaskEntry].self, from: data) else {
            return
        }
        let nonSummaries = entries.filter { ($0.isSummary ?? false) == false && !($0.summary ?? "").isEmpty }
        if let last = nonSummaries.last ?? entries.last {
            latestEntry = last
        }
    }

    private func isBubbleRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            app.bundleIdentifier == "local.opensky.solo-dive-beta"
        }
    }

    private func pollSkydiveCursor() {
        guard let data = try? Data(contentsOf: skydiveStatusURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cts = obj["cursorTs"] as? Double, cts > lastSkydiveCursorTs,
              let cx = obj["cursorX"] as? Double, let cy = obj["cursorY"] as? Double else { return }
        lastSkydiveCursorTs = cts
        let primaryH = NSScreen.screens.first?.frame.height ?? 1330.0
        let appKitPt = NSPoint(x: cx, y: primaryH - cy)
        lastMovementTime = Date()
        agentCursorLockUntil = Date().addingTimeInterval(4.5)
        overlayView.targetLocation = appKitPt
        lastTargetLocation = appKitPt
        if (obj["click"] as? Bool) == true && mode != .off {
            overlayView.ripples.append(ClickRipple(position: appKitPt, age: 0, maxAge: 0.55, isRightClick: false))
        }
        if let cw = obj["cursorW"] as? Double, let ch = obj["cursorH"] as? Double, cw > 4, ch > 4 {
            overlayView.highlightRect = NSRect(x: cx - cw / 2.0, y: (primaryH - cy) - ch / 2.0, width: cw, height: ch)
            overlayView.highlightAlpha = 1.0
        }
        if let note = obj["cursorNote"] as? String, !note.isEmpty {
            overlayView.pointerNote = note.count > 36 ? String(note.prefix(34)) + "…" : note
            overlayView.pointerNoteAlpha = 1.0
        }
        overlayView.needsDisplay = true
    }

    private func pollAgentFiles() {
        // Phase 1: when Bubble is running, Cursor never draws conversational/completion UI.
        if isBubbleRunning() {
            if writerTargetAlpha > 0.01 || overlayView.writerStatusText != nil {
                writerTargetAlpha = 0.0
                overlayView.writerStatusText = nil
                overlayView.writerIsTyping = false
                overlayView.needsDisplay = true
            }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: taskHistoryURL.path),
               let mod = attrs[.modificationDate] as? Date {
                lastTaskModDate = mod
            }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: tokenUsageURL.path),
               let mod = attrs[.modificationDate] as? Date {
                lastTokenModDate = mod
            }
            return
        }

        guard writerEnabled else { return }

        if let attrs = try? FileManager.default.attributesOfItem(atPath: taskHistoryURL.path),
           let mod = attrs[.modificationDate] as? Date,
           mod != lastTaskModDate {
            lastTaskModDate = mod
            loadLatestEntry()
            // Bubble owns full-result cards. Record the signature so a later
            // Bubble handoff cannot treat this as unconsumed.
            if let entry = latestEntry {
                lastSeenSignature = "\(entry.id)|\(entry.summary ?? "")"
            }
        }

        if let attrs = try? FileManager.default.attributesOfItem(atPath: tokenUsageURL.path),
           let mod = attrs[.modificationDate] as? Date,
           mod != lastTokenModDate {
            lastTokenModDate = mod
            // Short action caption only — never a full reply card.
            if writerTargetAlpha < 0.1 && !isAgentFrontmost() {
                overlayView.writerStatusText = "Agent! is working..."
                overlayView.writerPrompt = ""
                overlayView.writerFullText = ""
                overlayView.writerVisibleChars = 0
                overlayView.writerIsTyping = false
                writerTargetAlpha = 1.0
                writerFinishedTime = Date().addingTimeInterval(6.0)
            }
        }
    }

    private func installGlobalMouseMonitor() {
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .otherMouseDown]
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self = self else { return }
            let pt = NSEvent.mouseLocation
            let eventPt = (event.window == nil) ? event.locationInWindow : pt
            let target = (eventPt.x == 0 && eventPt.y == 0) ? pt : eventPt

            DispatchQueue.main.async {
                self.lastMovementTime = Date()
                let physMoved = hypot(pt.x - self.lastPhysicalMouse.x, pt.y - self.lastPhysicalMouse.y) > 1.5
                if !physMoved || event.type == .leftMouseDown || event.type == .rightMouseDown {
                    self.syntheticTargetUntil = Date().addingTimeInterval(1.4)
                }
                self.overlayView.targetLocation = target
                self.lastTargetLocation = target

                if self.mode != .off {
                    if event.type == .leftMouseDown {
                        self.overlayView.ripples.append(ClickRipple(position: target, age: 0, maxAge: 0.45, isRightClick: false))
                    } else if event.type == .rightMouseDown {
                        self.overlayView.ripples.append(ClickRipple(position: target, age: 0, maxAge: 0.50, isRightClick: true))
                    }
                }
                self.overlayView.needsDisplay = true
            }
        }
    }

    private func startTrackingTimer() {
        let dt: CGFloat = 1.0 / 60.0
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(dt), repeats: true) { [weak self] _ in
            self?.tick(dt: dt)
        }
        if let timer = timer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func tick(dt: CGFloat) {
        pollTickCounter += 1
        if pollTickCounter % 2 == 0 { // 30Hz low-latency check for live CDP 2nd cursor
            pollSkydiveCursor()
        }
        if pollTickCounter >= 24 { // ~2.5Hz task history check
            pollTickCounter = 0
            pollAgentFiles()
        }

        let currentMouse = NSEvent.mouseLocation
        let physDelta = hypot(currentMouse.x - lastPhysicalMouse.x, currentMouse.y - lastPhysicalMouse.y)
        let physMoved = physDelta > 1.5
        if physMoved {
            lastPhysicalMouse = currentMouse
            // "Your Mouse Wins": deliberate human mouse movement yields agent cursor lock
            if physDelta > 18.0 && Date() <= agentCursorLockUntil {
                agentCursorLockUntil = .distantPast
            }
            if Date() > agentCursorLockUntil {
                lastMovementTime = Date()
                syntheticTargetUntil = .distantPast
                overlayView.targetLocation = currentMouse
                lastTargetLocation = currentMouse
            }
        } else if Date() > syntheticTargetUntil && Date() > agentCursorLockUntil {
            overlayView.targetLocation = currentMouse
            lastTargetLocation = currentMouse
        }

        let targetPt = overlayView.targetLocation
        let smooth: CGFloat = (Date() <= agentCursorLockUntil) ? 0.45 : 0.28
        let prevDisplay = overlayView.displayLocation
        let nextX = prevDisplay.x + (targetPt.x - prevDisplay.x) * smooth
        let nextY = prevDisplay.y + (targetPt.y - prevDisplay.y) * smooth
        overlayView.velocity = NSPoint(x: nextX - prevDisplay.x, y: nextY - prevDisplay.y)
        overlayView.displayLocation = NSPoint(x: nextX, y: nextY)

        let leftDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
        let rightDown = CGEventSource.buttonState(.combinedSessionState, button: .right)
        overlayView.isPressed = leftDown || rightDown

        if leftDown && !prevLeftDown && mode != .off {
            lastMovementTime = Date()
            overlayView.ripples.append(ClickRipple(position: targetPt, age: 0, maxAge: 0.42, isRightClick: false))
        }
        if rightDown && !prevRightDown && mode != .off {
            lastMovementTime = Date()
            overlayView.ripples.append(ClickRipple(position: targetPt, age: 0, maxAge: 0.48, isRightClick: true))
        }
        prevLeftDown = leftDown
        prevRightDown = rightDown

        overlayView.ripples = overlayView.ripples.compactMap { ripple in
            var next = ripple
            next.age += dt
            return next.age < next.maxAge ? next : nil
        }

        // Advance typewriter animation (~85 chars/sec)
        overlayView.cursorBlinkPhase += dt * 4.5
        if overlayView.writerIsTyping {
            writerCharAccumulator += dt * 85.0
            let step = Int(writerCharAccumulator)
            if step > 0 {
                writerCharAccumulator -= CGFloat(step)
                overlayView.writerVisibleChars = min(overlayView.writerFullText.count, overlayView.writerVisibleChars + step)
                if overlayView.writerVisibleChars >= overlayView.writerFullText.count {
                    overlayView.writerIsTyping = false
                    writerFinishedTime = Date()
                }
            }
        } else if let doneAt = writerFinishedTime, writerTargetAlpha > 0.05 {
            let holdSeconds: TimeInterval = overlayView.writerStatusText != nil ? 4.0 : 12.0
            if Date().timeIntervalSince(doneAt) > holdSeconds {
                writerTargetAlpha = 0.0
                writerFinishedTime = nil
            }
        }

        overlayView.writerAlpha += (writerTargetAlpha - overlayView.writerAlpha) * 0.16
        if overlayView.writerAlpha < 0.01 && writerTargetAlpha == 0.0 {
            overlayView.writerAlpha = 0.0
        }

        let targetAlpha: CGFloat
        switch mode {
        case .alwaysOn:
            targetAlpha = 0.96
        case .whenMoving:
            let elapsed = Date().timeIntervalSince(lastMovementTime)
            targetAlpha = elapsed < 1.2 ? 0.96 : 0.0
        case .off:
            targetAlpha = 0.0
        }
        overlayView.pointerAlpha += (targetAlpha - overlayView.pointerAlpha) * 0.18

        if overlayView.highlightAlpha > 0.01 {
            overlayView.highlightAlpha = max(0, overlayView.highlightAlpha - dt * 0.45)
        }
        if overlayView.pointerNoteAlpha > 0.01 {
            overlayView.pointerNoteAlpha = max(0, overlayView.pointerNoteAlpha - dt * 0.30)
        }

        let moving = hypot(targetPt.x - nextX, targetPt.y - nextY) > 0.25
        let writerActive = overlayView.writerAlpha > 0.01 || abs(writerTargetAlpha - overlayView.writerAlpha) > 0.01 || overlayView.writerIsTyping
        let calloutActive = overlayView.highlightAlpha > 0.01 || overlayView.pointerNoteAlpha > 0.01
        if moving || !overlayView.ripples.isEmpty || abs(targetAlpha - overlayView.pointerAlpha) > 0.01 || overlayView.isPressed || writerActive || calloutActive {
            overlayView.needsDisplay = true
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
