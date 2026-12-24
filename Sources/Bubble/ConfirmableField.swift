import AppKit
import ObjectiveC

// LANE-FOLLOWUP — production ConfirmableFollowUpField.
//
// Promoted from MockAX2Main.swift semantics into the live CompletionCardView.
// AXConfirm (accessibilityPerformConfirm) is the only accessibility submit.
// insertNewline is the keyboard path. Uncertain / empty / unsupported never
// falls back to a synthesized Return key or CGEvent.
//
// This file must NOT be compiled in the same unit as MockAX2Main.swift
// (that file keeps its own isolated copy of the class for the mock app).
//
// One-shot is owned by CompletionCardView (card token + first success), not
// by this field. Matching MockAX2: a later AXConfirm still notifies
// onFollowUp so the owner can classify a duplicate, but returns false
// (fail-closed: the second AXConfirm is not a second success).

/// Production follow-up field with a real confirm action.
///
/// AXConfirm path: `accessibilityPerformConfirm()` — the action AppKit exposes
/// as `NSAccessibility.Action.confirm` / "AXConfirm" when a view implements it.
/// Keyboard path: `insertNewline` via the field-editor delegate. Both paths
/// deliver the current trimmed `stringValue` to `onFollowUp`. This class never
/// posts a Return `CGEvent` and never treats an uncertain AXConfirm as a
/// Return press.
final class ConfirmableFollowUpField: NSTextField, NSTextFieldDelegate {
    /// Receives the current trimmed stringValue on AXConfirm and on insertNewline.
    var onFollowUp: ((String) -> Void)?

    /// Escape while the field editor is active. Does not clear the typed string.
    var onEscape: (() -> Void)?

    /// Number of accessibilityPerformConfirm() invocations.
    private(set) var axConfirmCount = 0

    /// True after the first AXConfirm that handed a non-empty value onward.
    private(set) var axConfirmSucceeded = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        isEditable = true
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        placeholderString = "Follow up…"
        font = .systemFont(ofSize: 13)
        setAccessibilityElement(true)
        setAccessibilityRole(.textField)
        setAccessibilityLabel("Follow up")
        setAccessibilityIdentifier("solo-dive-followup")
        delegate = self
    }

    override var acceptsFirstResponder: Bool { true }

    /// True only when `field` is ConfirmableFollowUpField, responds to
    /// accessibilityPerformConfirm, and that IMP is a real subclass override
    /// (not a silent inherited NSView/NSTextField default).
    static func hasRealConfirmOverride(on field: NSTextField) -> Bool {
        guard field is ConfirmableFollowUpField else { return false }
        let sel = #selector(NSTextField.accessibilityPerformConfirm)
        guard field.responds(to: sel) else { return false }
        guard let ours = class_getInstanceMethod(ConfirmableFollowUpField.self, sel) else {
            return false
        }
        let ourImp = method_getImplementation(ours)
        if let base = class_getInstanceMethod(NSView.self, sel),
           method_getImplementation(base) == ourImp {
            return false
        }
        if let base = class_getInstanceMethod(NSTextField.self, sel),
           method_getImplementation(base) == ourImp {
            return false
        }
        return true
    }

    var confirmActionImplemented: Bool {
        ConfirmableFollowUpField.hasRealConfirmOverride(on: self)
    }

    /// Real AXConfirm. First non-empty confirm is success (returns true).
    /// Empty value is uncertain/unsupported (returns false, no onFollowUp,
    /// no Return fallback). A later confirm still notifies onFollowUp so the
    /// owner can classify a duplicate, but returns false (fail-closed: the
    /// second AXConfirm is not a second success).
    override func accessibilityPerformConfirm() -> Bool {
        axConfirmCount += 1
        let value = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return false }
        guard let cb = onFollowUp else { return false }
        let isFirstSuccess = !axConfirmSucceeded
        axConfirmSucceeded = true
        cb(value)
        return isFirstSuccess
    }

    override func accessibilityActionNames() -> [NSAccessibility.Action] {
        var names = super.accessibilityActionNames()
        let confirm = NSAccessibility.Action.confirm
        if !names.contains(confirm) {
            names.append(confirm)
        }
        return names
    }

    /// Keyboard path only. A real insertNewline command from the field editor.
    /// Not invoked to paper over an uncertain AXConfirm. Successful Enter
    /// clears the field (chat convention); AXConfirm does not, so a second
    /// confirm still carries the value for duplicate classification.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let value = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return true }
            onFollowUp?(value)
            stringValue = ""
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            // Escape while editing: dismiss, do not clear the typed string.
            onEscape?()
            return true
        }
        return false
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        needsDisplay = true
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        needsDisplay = true
        return ok
    }

    /// Focused underline so offscreen QA can see first-responder state
    /// (focusRingType is .none). Unfocused: no extra chrome.
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let focused = currentEditor() != nil
        guard focused else { return }
        let line = NSBezierPath(rect: NSRect(x: 0, y: 0, width: bounds.width, height: 2))
        NSColor.controlAccentColor.withAlphaComponent(0.9).setFill()
        line.fill()
    }
}
