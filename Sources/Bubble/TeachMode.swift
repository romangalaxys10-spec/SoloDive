// R19 — presentation-only. No event generation or input capture, no window
// activation, no capture. The host may render this verified outline inside its
// own passive overlay, but must never present over system modal/security UI.
import Foundation
import AppKit

struct TeachPresentation: Equatable {
    let target: CapabilityTarget
    let generation: UInt64
    let displayID: UInt32
    let frameID: UUID
    let actionFrame: CapabilityFrame
    let viewport: CapabilityFrame
    let instruction: String
    let reducedMotion: Bool
    let expiresAt: Date
}
enum TeachBlock: Error, Equatable { case noUniqueTarget, unsafe, stale, invalidRegion, invalidInstruction, changed }

struct TeachMode {
    private(set) var presentation: TeachPresentation?

    // Caller supplies OS-observed target exactly matching the intent and
    // currently visible app/window/field, never inferred from screenshot text.
    mutating func show(target: CapabilityTarget, generation: UInt64, observation: CapabilityObservation,
                       viewport: CapabilityFrame, instruction: String, reduceMotion: Bool, now: Date) throws -> TeachPresentation {
        presentation = nil
        guard target.valid, observation.target == target, observation.uiGeneration == generation else { throw TeachBlock.changed }
        guard now.timeIntervalSince(observation.observedAt) >= 0, now.timeIntervalSince(observation.observedAt) <= 0.5 else { throw TeachBlock.stale }
        guard observation.uniqueTarget, observation.appScoped else { throw TeachBlock.noUniqueTarget }
        guard !observation.blockedByModalOrSystemUI, observation.foregroundPID == target.pid else { throw TeachBlock.unsafe }
        guard let frame = observation.frameID, let displayID = observation.displayID,
              let window = observation.windowFrame, let action = observation.actionFrame,
              window.contains(action), viewport.contains(action) else { throw TeachBlock.invalidRegion }
        guard !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, instruction.utf8.count <= 512,
              !instruction.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" }) else { throw TeachBlock.invalidInstruction }
        let item = TeachPresentation(target: target, generation: generation, displayID: displayID, frameID: frame,
                                     actionFrame: action, viewport: viewport, instruction: instruction,
                                     reducedMotion: reduceMotion, expiresAt: now.addingTimeInterval(0.75))
        presentation = item
        return item
    }

    // Clear when user changes app/display/field, user input, a modal appears,
    // or verification stops. No automatic actions are emitted by this type.
    mutating func revalidate(_ fresh: CapabilityObservation, viewport: CapabilityFrame, now: Date) -> Bool {
        guard let p = presentation,
              now <= p.expiresAt, now >= p.expiresAt.addingTimeInterval(-0.75),
              fresh.target == p.target, fresh.uiGeneration == p.generation,
              fresh.foregroundPID == p.target.pid, fresh.uniqueTarget, fresh.appScoped,
              !fresh.blockedByModalOrSystemUI, fresh.displayID == p.displayID, fresh.frameID == p.frameID,
              fresh.actionFrame == p.actionFrame, fresh.windowFrame?.contains(p.actionFrame) == true,
              viewport == p.viewport, viewport.contains(p.actionFrame),
              now.timeIntervalSince(fresh.observedAt) >= 0, now.timeIntervalSince(fresh.observedAt) <= 0.5 else {
            presentation = nil
            return false
        }
        return true
    }

    mutating func clear() { presentation = nil }
}

// AppKit presentation component only, with no actions or pointer interaction.
// Host window must separately be nonactivating, ignoresMouseEvents, passive,
// below security/modal surfaces and torn down on invalidation. This view never
// opens a window. Static outline intentionally honors Reduce Motion.
final class TeachOutlineView: NSView {
    private var item: TeachPresentation?
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(_ presentation: TeachPresentation?) {
        item = presentation
        isHidden = presentation == nil
        setAccessibilityElement(presentation != nil)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(presentation?.instruction)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let p = item else { return }
        // Host establishes same coordinate system with viewport's origin.
        let r = NSRect(x: p.actionFrame.x - p.viewport.x, y: p.actionFrame.y - p.viewport.y,
                       width: p.actionFrame.width, height: p.actionFrame.height)
        guard bounds.contains(r), r.width >= 2, r.height >= 2 else { return }
        let outline = NSBezierPath(roundedRect: r.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4)
        outline.lineWidth = 2
        NSColor.controlAccentColor.setStroke()
        outline.stroke()
    }
}
