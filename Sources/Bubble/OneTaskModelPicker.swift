import AppKit

/// A transient, metadata-only pin; never persisted, no key lookup. A changed
/// endpoint, disabled/deleted model, revoked opt-in etc. fails closed.
struct OneTaskModelChoice: Equatable {
    let pair: RoutePair
    let pinned: ProviderRunDraft

    init?(pair: RoutePair, store: ProviderStoreV1) {
        guard let draft = ProviderRunDraft.prepare(store, override: pair) else { return nil }
        self.pair = pair
        pinned = draft
    }

    func validated(in store: ProviderStoreV1) -> ProviderRunDraft? {
        let fresh = ProviderRunDraft.prepare(store, override: pair)
        return fresh == pinned ? fresh : nil
    }

    var label: String { pinned.routes.first?.label ?? "Unavailable model" }
}

struct OneTaskModelSlot {
    var pending: OneTaskModelChoice?
    mutating func take() -> OneTaskModelChoice? {
        defer { pending = nil }
        return pending
    }
    mutating func clear() { pending = nil }
}

/// Fixed geometry shared by actual Bubble expanded row and offline QA.
/// Replace desktop-only Visual toggle, never compete with mic or Settings.
enum OneTaskModelLayout {
    static func pickerFrame(width: CGFloat, rowY: CGFloat = 10) -> NSRect {
        NSRect(x: width - 166, y: rowY + 6, width: 116, height: 26)
    }
    static func inputFrame(width: CGFloat, rowY: CGFloat = 10) -> NSRect {
        NSRect(x: 60, y: rowY + 5, width: max(0, width - 232), height: 28)
    }
}

/// Genuine native dropdown presentation. No settings writes or execution.
final class OneTaskModelPicker: NSPopUpButton {
    private final class ChoiceBox: NSObject {
        let choice: OneTaskModelChoice
        init(_ choice: OneTaskModelChoice) { self.choice = choice }
    }

    var onChoice: ((OneTaskModelChoice?) -> Void)?
    var refreshOnOpen: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame, pullsDown: false)
        font = .systemFont(ofSize: 11.5, weight: .medium)
        controlSize = .small
        bezelStyle = .rounded
        setAccessibilityLabel("Model for next text-only task")
        toolTip = "Choose one model for this task only. Settings uses the normal fallback chain. Authorize separately before sending."
        target = self
        action = #selector(didChoose)
        menu?.autoenablesItems = false
    }

    required init?(coder: NSCoder) { nil }

    override func mouseDown(with event: NSEvent) {
        refreshOnOpen?()
        super.mouseDown(with: event)
    }

    func reload(store: ProviderStoreV1?, selected: OneTaskModelChoice?) {
        removeAllItems()
        addItem(withTitle: "Default")
        item(at: 0)?.toolTip = "Use configured primary and fallbacks."
        var selectedIndex = selected == nil ? 0 : -1
        if let store {
            var usedTitles: Set<String> = ["Default", "Reselect model", "Configure permitted models in Settings"]
            for p in store.profiles where p.enabled {
                var seen = Set<String>()
                for model in p.models where seen.insert(model).inserted {
                    // Labels can be untrusted config. Use only validated,
                    // bounded provider/model names for enabled entries.
                    guard let choice = OneTaskModelChoice(pair: RoutePair(providerID: p.id, model: model), store: store) else { continue }
                    var title = choice.label
                    if usedTitles.contains(title) {
                        let base = title + " (" + (choice.pinned.routes.first?.requestURL.host ?? "provider") + ")"
                        title = base
                        var suffix = 2
                        while usedTitles.contains(title) { title = base + " #\(suffix)"; suffix += 1 }
                    }
                    usedTitles.insert(title)
                    addItem(withTitle: title)
                    let item = self.item(at: numberOfItems - 1)
                    item?.representedObject = ChoiceBox(choice)
                    item?.toolTip = "One task only; no automatic fallback or comparison."
                    if selected == choice { selectedIndex = numberOfItems - 1 }
                }
            }
        }
        if selectedIndex < 0 {
            addItem(withTitle: "Reselect model")
            item(at: numberOfItems - 1)?.isEnabled = false
            selectedIndex = numberOfItems - 1
        }
        if numberOfItems == 1 {
            addItem(withTitle: "Configure permitted models in Settings")
            item(at: numberOfItems - 1)?.isEnabled = false
        }
        selectItem(at: selectedIndex)
        let stale = selected != nil && selected?.validated(in: store ?? ProviderStoreV1()) == nil
        let label = stale ? "Reselect model — previous selection unavailable"
            : (selected?.label ?? "Settings default")
        setAccessibilityValue(label)
        toolTip = label + ". Next text-only task only. Settings uses its fallback chain. Authorize separately before sending."
    }

    @objc private func didChoose() {
        guard let item = selectedItem, item.isEnabled else { return }
        if indexOfSelectedItem == 0 { onChoice?(nil); return }
        guard let box = item.representedObject as? ChoiceBox else { return }
        setAccessibilityValue(box.choice.label)
        onChoice?(box.choice)
    }
}
