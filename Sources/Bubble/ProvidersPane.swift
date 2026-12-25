import AppKit
import Foundation
import Security

// ProvidersPane — LANE-PUX.
//
// Beginner-friendly native "AI Providers" editor embedded in the existing
// SettingsWindowController. Plain-language labels. No routing jargon
// ("RoutePair", "ordered fallback chain") in user-visible copy.
//
// This is NOT a second settings window. Add Provider captures its new key in
// a secure field, bound to the reviewed HTTPS endpoint by ProviderStore.
// Consent, budgets, paid/external opt-in, disable and full edit stay in the existing
// ProviderSettingsWindowController, opened by the quiet "Advanced…" button
// through the injected onOpenProviders callback.
//
// Safety posture (do not weaken):
// - New API keys are write-only from the secure field. Existing readiness
//   checks use ProviderStore; no existing key is displayed or copied.
// - Never writes a key during legacy import. `apiKey` is not placed on the
//   snapshot handed to ProviderMigrator.
// - Legacy import is additive and idempotent (`legacyMigrated`). It does not
//   rewrite BubbleConfig.
// - Existing explicit main + ordered fallbacks are kept on import.
// - Unwired / live-stub transport is never `.ready`. Status is text.
// - No Agent! launch, no task dispatch, no orderFront from this view.
//   The Advanced button only invokes the injected callback.
// - Store mutations use existing ProviderStore commands only:
//   upsert, remove, setMain, setFallbacks. Stable id, never a row index.
// - Keyboard / a11y reorder always exists. Drag is additional, never required.

/// Value snapshot of the legacy Settings fields used for a one-time import.
/// Intentionally does NOT carry the API key. `hadApiKey` only records that a
/// key existed so the store can keep `legacyApiKeyNotMigrated` honest.
struct LegacyPresetSnapshot: Equatable {
    var preset: String
    var baseUrl: String
    var model: String
    var fallbackModel: String
    var hadApiKey: Bool
}

/// Pure, window-free projections used by ProvidersPaneView and offline tests.
/// Same module contracts as ProviderKit / ProviderReadiness (no copies).
enum ProvidersSummary {

    /// One-line headline. Never includes a key or a full endpoint with creds.
    static func headline(_ s: ProviderStore) -> String {
        let n = s.store.profiles.count
        guard n > 0 else { return "No providers yet" }
        let enabled = s.store.profiles.filter { $0.enabled }.count
        let main: String
        if let mp = s.store.mainProviderID, let mm = s.store.mainModel {
            let name = s.profile(mp)?.name ?? mp
            main = "\(name)/\(mm)"
        } else {
            main = "none"
        }
        return "\(n) providers · \(enabled) enabled · main \(main) · \(s.store.fallbacks.count) fallbacks"
    }

    /// Ordered grouped chain. Same source of truth as ProviderStore.fallbacks.
    static func chainText(_ s: ProviderStore) -> String {
        guard !s.store.fallbacks.isEmpty else { return "chain: empty (no fallback pairs)" }
        return "chain: " + ProviderReadiness.groupedChainSummary(s.store.fallbacks, store: s)
    }

    /// Route status for the explicit main (then first distinct fallback count).
    /// `transport` / `costCap` are injected so this file does not need a runtime.
    /// Unwired is Offline, live stub is Blocked("live disabled"). Never invents Ready.
    static func routeText(
        _ s: ProviderStore,
        transport: ProviderTransportKind,
        costCap: Double
    ) -> String {
        // Mirror RouteEngine's explicit chain construction (no implicit append).
        var pairs: [RoutePair] = []
        if let mp = s.store.mainProviderID, let mm = s.store.mainModel,
           let p = s.store.profiles.first(where: { $0.id == mp && $0.enabled }) {
            pairs.append(RoutePair(providerID: p.id, model: mm))
        }
        for f in s.store.fallbacks {
            if pairs.contains(where: { $0.providerID == f.providerID && $0.model == f.model }) { continue }
            guard let p = s.store.profiles.first(where: { $0.id == f.providerID }), p.enabled else { continue }
            pairs.append(RoutePair(providerID: p.id, model: f.model))
        }
        guard let first = pairs.first else {
            return "route: none selected · live test disabled; text-only asks before each run"
        }
        let ready = ProviderReadiness.evaluate(
            pair: first,
            store: s,
            costCap: costCap,
            transport: transport
        )
        let name = s.profile(first.providerID)?.name ?? first.providerID
        let extra = pairs.count - 1
        let suffix: String
        switch transport {
        case .unwired:
            suffix = " (settings only)"
        case .liveStub:
            suffix = " (live stub)"
        default:
            suffix = ""
        }
        // Blocked reason is part of the text contract (not color-only), same as
        // the ProviderSettings readiness column.
        let readyTxt: String
        if case .blocked(let why) = ready {
            readyTxt = "Blocked (\(why))"
        } else {
            readyTxt = ready.columnText
        }
        return "route: \(name)/\(first.model) = \(readyTxt)\(suffix) · \(extra) more in chain · live test disabled; text-only asks before each run"
    }

    /// Actual text route requires per-task consent, not old persistent approval
    /// records. This is a configuration hint, never a live connection test.
    static func textRouteHint(_ s: ProviderStore) -> String {
        guard !s.corrupt else { return "Provider settings could not be read. Nothing will be sent." }
        guard let id = s.store.mainProviderID, let model = s.store.mainModel,
              let p = s.profile(id), p.enabled else { return "Add a provider, then choose a main model." }
        let label = "\(ProvidersPaneModel.providerLabel(p, store: s.store)) / \(model)"
        let pairs = [RoutePair(providerID: id, model: model)] + s.store.fallbacks
        for pair in pairs {
            guard let profile = s.profile(pair.providerID), profile.enabled else {
                return "A backup model is unavailable. Remove it or enable its provider. Nothing will be sent."
            }
            guard let ep = EndpointPolicy.parse(profile.endpoint) else {
                return "\(profile.name) needs a secure HTTPS address. Local HTTP is not supported."
            }
            guard profile.externalOptIn else { return "To use \(profile.name) for text-only AI, allow external text requests in Keys & options." }
            let plan = EndpointPolicy.isPlanHost(ep.host) && (ep.port ?? 443) == 443
            guard plan || profile.paidOptIn else { return "To use \(profile.name) for text-only AI, review paid requests in Keys & options." }
            guard s.secrets.get(account: ProviderStore.endpointBindingAccount(profile.id)) == profile.endpoint,
                  !profile.needsKey else { return "To use \(profile.name) for text-only AI, add or re-enter its API key in Keys & options." }
        }
        guard ProviderRunDraft.prepare(s.store) != nil else { return "Review your main and backup models (up to six secure connections)." }
        return "\(label) is configured. You still confirm each request; connection not tested."
    }

    /// Store / keychain / migration status. Never a key value. "missing" store
    /// on first run is not an error.
    static func statusText(_ s: ProviderStore) -> String {
        var t = "Keys in Keychain. Legacy apiKey not migrated. Agent! write blocked."
        if s.store.legacyMigrated { t += " Legacy preset imported." }
        if s.store.legacyApiKeyNotMigrated { t += " Existing apiKey left in place." }
        if s.corrupt, let e = s.lastStoreError {
            t += " store \(e)."
        }
        if let kc = s.secrets as? KeychainStore, let st = kc.lastStatus,
           st != errSecSuccess, st != errSecItemNotFound {
            t += " keychain=osstatus=\(st)."
        }
        return t
    }
}

/// One-time legacy → provider-store import. Uses ProviderMigrator; never stores
/// a key; never mutates BubbleConfig; keeps an already-selected route.
enum LegacyPresetImport {

    /// Local Codable shape so this file does not depend on BubbleConfig and so
    /// apiKey can never ride along by accident.
    private struct MigratorPayload: Codable {
        var baseUrl: String?
        var model: String?
        var fallbackModel: String?
        var preset: String?
        var apiKey: String?
    }

    @discardableResult
    static func apply(_ snap: LegacyPresetSnapshot, into store: ProviderStore) -> [String] {
        if store.store.legacyMigrated {
            return ["already migrated; open AI Providers to edit"]
        }
        if store.corrupt {
            return ["store corrupt; refuse import"]
        }
        guard ["zai", "agnes", "ollama", "custom"].contains(snap.preset),
              ![snap.baseUrl, snap.model, snap.fallbackModel].contains(where: ContextStore.containsCredentialLike),
              let endpoint = URLComponents(string: snap.baseUrl),
              endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
              !snap.baseUrl.isEmpty, snap.baseUrl.utf8.count <= 2048,
              [snap.model, snap.fallbackModel].allSatisfy({ $0.utf8.count <= 256 }) else {
            return ["Template contains unsupported metadata; enter credentials only in AI Providers."]
        }
        let prevFallbacks = store.store.fallbacks
        let prevMainID = store.store.mainProviderID
        let prevMainModel = store.store.mainModel
        let hadRoute = !prevFallbacks.isEmpty || prevMainID != nil

        let payload = MigratorPayload(
            baseUrl: snap.baseUrl.isEmpty ? nil : snap.baseUrl,
            model: snap.model.isEmpty ? nil : snap.model,
            fallbackModel: snap.fallbackModel.isEmpty ? nil : snap.fallbackModel,
            preset: snap.preset.isEmpty ? "custom" : snap.preset,
            apiKey: nil
        )
        guard let data = try? JSONEncoder().encode(payload) else {
            return ["legacy encode failed"]
        }
        var notes = ProviderMigrator.migrate(legacyJSON: data, secrets: store.secrets, into: store)
        if snap.hadApiKey {
            store.store.legacyApiKeyNotMigrated = true
            notes.append("legacy apiKey NOT migrated")
            // Persist the flag even when there was no prior route. refresh()
            // reloads from disk, so an in-memory-only flag would be lost.
            store.save()
        }
        if hadRoute {
            // ProviderMigrator.setFallbacks replaces the whole chain. Restore the
            // explicit route the user already had. Main is restored by id so a
            // newly added legacy profile cannot become main by accident.
            store.setFallbacks(prevFallbacks)
            store.setMain(providerID: prevMainID, model: prevMainModel)
            notes.append("existing main/fallbacks kept")
        }
        if let e = store.lastStoreError, e != "missing", !e.isEmpty {
            notes.append("store: \(e)")
        }
        return notes
    }
}

// MARK: - Beginner kind (preset endpoints; no key field here)

/// Preset kinds shown in the inline Add Provider form.
/// Custom endpoint is used ONLY when kind == .custom.
enum ProviderKind: Int, CaseIterable, Equatable {
    case zai
    case agnes
    case ollama
    case custom

    var displayName: String {
        switch self {
        case .zai: return "Z.ai"
        case .agnes: return "Agnes"
        case .ollama: return "Ollama"
        case .custom: return "Custom"
        }
    }

    var presetEndpoint: String {
        switch self {
        case .zai: return "https://api.z.ai/api/coding/paas/v4"
        case .agnes: return "https://apihub.agnes-ai.com/v1"
        case .ollama: return "http://127.0.0.1:11434/v1"
        case .custom: return ""
        }
    }

    var presetModel: String {
        switch self {
        case .zai: return "glm-5.3-flash"
        case .agnes: return "agnes-3.0-flash"
        case .ollama: return "qwen3-vl:2b-instruct"
        case .custom: return ""
        }
    }

    var presetName: String {
        switch self {
        case .zai: return "Z.ai"
        case .agnes: return "Agnes"
        case .ollama: return "Ollama"
        case .custom: return "Custom"
        }
    }

    /// Ollama is local and does not need a key. Everything else does.
    var needsKey: Bool { self != .ollama }
}

// MARK: - Pure helpers (same mutations the UI calls)

enum ProvidersPaneModel {

    static func newProviderID() -> String {
        "p-" + UUID().uuidString
    }

    /// Stable identity of a fallback pair. Profile id + model. Not the row index.
    static func stableID(of pair: RoutePair) -> String {
        "\(pair.providerID)\u{1F}\(pair.model)"
    }

    /// Endpoint is the preset except when Kind is Custom, which uses the user field.
    /// Custom field is ignored for every built-in kind.
    static func endpoint(for kind: ProviderKind, customEndpoint: String) -> String? {
        switch kind {
        case .zai, .agnes, .ollama:
            return kind.presetEndpoint
        case .custom:
            let e = customEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !e.isEmpty else { return nil }
            return e
        }
    }

    /// True only when the incoming pair is not already the Primary pair and is
    /// not already in the chain. Duplicate of the Primary is never added.
    static func canAppend(
        primaryID: String?,
        primaryModel: String?,
        existing: [RoutePair],
        candidate: RoutePair
    ) -> Bool {
        if let pid = primaryID, let pm = primaryModel, pid == candidate.providerID, pm == candidate.model {
            return false
        }
        return !existing.contains(candidate)
    }

    static func models(for profile: ProviderProfile, store: ProviderStoreV1) -> [String] {
        let selected = store.mainProviderID == profile.id ? [store.mainModel].compactMap { $0 } : []
        let fallbacks = store.fallbacks.filter { $0.providerID == profile.id }.map(\.model)
        var out: [String] = []
        for m in [profile.defaultModel].compactMap({ $0 }) + profile.models + selected + fallbacks
            where !m.isEmpty && !out.contains(m) { out.append(m) }
        return out
    }

    static func providerLabel(_ p: ProviderProfile, store: ProviderStoreV1) -> String {
        guard store.profiles.filter({ $0.name == p.name }).count > 1 else { return p.name }
        let host = URLComponents(string: p.endpoint)?.host ?? "custom"
        return "\(p.name) · \(host) · \(String(p.id.suffix(8)))"
    }

    /// Swap by stable id. Returns the next array, or nil when the move is a
    /// no-op (missing id or already at the edge). Callers still persist via
    /// ProviderStore.setFallbacks.
    static func moved(_ pairs: [RoutePair], stableID id: String, up: Bool) -> [RoutePair]? {
        guard let i = pairs.firstIndex(where: { stableID(of: $0) == id }) else { return nil }
        let j = up ? i - 1 : i + 1
        guard pairs.indices.contains(j) else { return nil }
        var next = pairs
        next.swapAt(i, j)
        return next
    }
}

// MARK: - Flipped document view

final class ProvidersFlippedView: NSView {
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Drag handle (a11y increment/decrement; drag is extra)

final class ProvidersMoveHandleButton: NSButton {
    var onIncrement: (() -> Void)?
    var onDecrement: (() -> Void)?
    var onBeginDrag: ((NSEvent) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setButtonType(.momentaryPushIn)
        isBordered = false
        font = .systemFont(ofSize: 13, weight: .medium)
        contentTintColor = .secondaryLabelColor
        toolTip = "Drag to reorder, or use the up and down buttons. Keyboard: VoiceOver increment / decrement."
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("move-handle")
    }

    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        onBeginDrag?(event)
    }

    @objc func accessibilityIncrement() {
        onIncrement?()
    }

    @objc func accessibilityDecrement() {
        onDecrement?()
    }

    @objc func isAccessibilityIncrementor() -> Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - One fallback row

final class ProvidersFallbackRowView: NSView {
    static let dragType = NSPasteboard.PasteboardType("org.solodive.pux.fallback")

    let stableID: String
    let displayLabel: String
    let handle: ProvidersMoveHandleButton
    let titleLabel: NSTextField
    let upButton: NSButton
    let downButton: NSButton
    let removeButton: NSButton
    var onDropID: ((String) -> Bool)?
    var onRemove: (() -> Void)?

    init(
        pair: RoutePair,
        displayLabel: String,
        canUp: Bool,
        canDown: Bool,
        onUp: @escaping () -> Void,
        onDown: @escaping () -> Void,
        onRemove: @escaping () -> Void,
        onBeginDrag: @escaping (NSEvent, ProvidersFallbackRowView) -> Void
    ) {
        self.stableID = ProvidersPaneModel.stableID(of: pair)
        self.displayLabel = displayLabel
        self.handle = ProvidersMoveHandleButton(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        self.titleLabel = NSTextField(labelWithString: displayLabel)
        self.upButton = NSButton(title: "↑", target: nil, action: nil)
        self.downButton = NSButton(title: "↓", target: nil, action: nil)
        self.removeButton = NSButton(title: "–", target: nil, action: nil)
        self.onRemove = onRemove
        super.init(frame: NSRect(x: 0, y: 0, width: 380, height: 28))

        wantsLayer = true
        registerForDraggedTypes([Self.dragType])

        handle.title = "≡"
        handle.onIncrement = onUp
        handle.onDecrement = onDown
        handle.onBeginDrag = { [weak self] event in
            guard let self else { return }
            onBeginDrag(event, self)
        }
        handle.setAccessibilityLabel("Move \(displayLabel) up/down")
        addSubview(handle)

        titleLabel.font = .systemFont(ofSize: 11)
        titleLabel.lineBreakMode = .byCharWrapping
        titleLabel.maximumNumberOfLines = 0
        titleLabel.toolTip = displayLabel
        titleLabel.setAccessibilityLabel(displayLabel)
        titleLabel.isEditable = false
        titleLabel.isBordered = false
        titleLabel.drawsBackground = false
        addSubview(titleLabel)

        func quiet(_ b: NSButton, _ title: String, _ a11y: String, _ id: String, _ action: Selector) {
            b.title = title
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            b.contentTintColor = .secondaryLabelColor
            b.setAccessibilityLabel(a11y)
            b.setAccessibilityIdentifier(id)
            b.target = self
            b.action = action
            addSubview(b)
        }
        quiet(upButton, "↑", "Move \(displayLabel) up", "move-up", #selector(upClicked))
        quiet(downButton, "↓", "Move \(displayLabel) down", "move-down", #selector(downClicked))
        quiet(removeButton, "–", "Remove \(displayLabel)", "remove-fallback", #selector(removeClicked))
        upButton.isEnabled = canUp
        downButton.isEnabled = canDown

        setAccessibilityElement(true)
        setAccessibilityRole(.row)
        setAccessibilityLabel(displayLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func upClicked() { handle.onIncrement?() }
    @objc private func downClicked() { handle.onDecrement?() }
    @objc private func removeClicked() {
        // Same mutation path as the pane method. The row does not own the store.
        onRemove?()
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        handle.frame = NSRect(x: 4, y: (h - 22) / 2, width: 22, height: 22)
        let rightPad: CGFloat = 4
        let btn: CGFloat = 22
        removeButton.frame = NSRect(x: w - rightPad - btn, y: (h - 20) / 2, width: btn, height: 20)
        downButton.frame = NSRect(x: removeButton.frame.minX - btn - 2, y: (h - 20) / 2, width: btn, height: 20)
        upButton.frame = NSRect(x: downButton.frame.minX - btn - 2, y: (h - 20) / 2, width: btn, height: 20)
        let textRight = upButton.frame.minX - 6
        titleLabel.frame = NSRect(x: 30, y: 3, width: max(32, textRight - 30), height: max(16, h - 6))
        // Layer-backed rounded 8 row so offscreen cacheDisplay still shows the card
        // even when draw(_:) is skipped without a window.
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderColor = NSColor.quaternaryLabelColor.cgColor
        titleLabel.textColor = .labelColor
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        NSColor.controlBackgroundColor.setFill()
        path.fill()
        NSColor.quaternaryLabelColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // Drag destination (optional; keyboard / buttons never depend on this)

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSource is ProvidersPaneView,
              sender.draggingPasteboard.string(forType: Self.dragType) != nil else { return [] }
        return .move
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard sender.draggingSource is ProvidersPaneView,
              let id = sender.draggingPasteboard.string(forType: Self.dragType),
              id != stableID else { return false }
        return onDropID?(id) ?? false
    }
}

extension NSView {
    func firstAncestorOfType<T: NSView>(_ type: T.Type) -> T? {
        var cur = superview
        while let v = cur {
            if let hit = v as? T { return hit }
            cur = v.superview
        }
        return nil
    }
}

// MARK: - Pane

/// Compact embeddable beginner editor. Owns no second source of truth.
final class ProvidersPaneView: NSView, NSDraggingSource {

    /// Production wiring: AppDelegate.openProviderSettings (the existing window).
    /// Must not create a second ProviderSettingsWindowController in init.
    private let onOpenProviders: () -> Void

    /// SettingsWindowController builds the field snapshot (no key value).
    var onImportLegacy: (() -> Void)?

    private(set) var headlineField: NSTextField!
    private(set) var chainField: NSTextField!
    private(set) var routeField: NSTextField!
    private(set) var statusField: NSTextField!
    private(set) var openButton: NSButton!
    private(set) var importButton: NSButton!
    private(set) var primaryPopup: NSPopUpButton!
    private(set) var addProviderButton: NSButton!
    private(set) var addModelButton: NSButton!
    private(set) var addFallbackButton: NSButton!

    // Inline Add Provider form
    private(set) var addFormContainer: NSView!
    private(set) var addNameField: NSTextField!
    private(set) var addModelField: NSTextField!
    private(set) var addKindPopup: NSPopUpButton!
    private(set) var addEndpointField: NSTextField!
    private(set) var addKeyField: NSSecureTextField!
    private(set) var addConfirmButton: NSButton!
    private(set) var addCancelButton: NSButton!
    private(set) var addHintField: NSTextField!

    // Inline Add Fallback form
    private(set) var fallbackFormContainer: NSView!
    private(set) var fallbackProviderPopup: NSPopUpButton!
    private(set) var fallbackModelField: NSTextField!
    private(set) var fallbackConfirmButton: NSButton!
    private(set) var fallbackCancelButton: NSButton!

    private var fallbackHeaderLabel: NSTextField!
    private var emptyFallbackLabel: NSTextField!
    /// Host Settings can collapse unused vertical space without guessing
    /// row counts; independent standalone panes retain their own scrolling.
    var onPreferredHeightChanged: ((CGFloat) -> Void)?
    // The beginner host reveals template import only with the optional template.
    // Standalone pane tests and callers keep the existing control available.
    var showTemplateImport = true {
        didSet {
            guard oldValue != showTemplateImport else { return }
            importButton?.isHidden = !showTemplateImport
            if documentHeight != nil { performContentLayout() }
        }
    }
    var preferredContentHeight: CGFloat { documentHeight?.constant ?? 180 }
    private var scrollView: NSScrollView!
    private var documentView: ProvidersFlippedView!
    private var documentHeight: NSLayoutConstraint!

    private let store: ProviderStore
    private var lastImportNotes: [String] = []
    private var isAddFormVisible = false
    private var isFallbackFormVisible = false
    private var isRefreshingUI = false
    private var enabledIDs: [String] = []
    private var primaryPairs: [RoutePair] = []
    private var addingModelOnly = false
    private var lastAddedProviderID: String?
    private(set) var fallbackErrorField: NSTextField!
    private var fallbackRows: [ProvidersFallbackRowView] = []
    private(set) var lastAddError: String?

    /// Transport shown in the route line. Settings is unwired unless an
    /// integrator injects a real runtime kind later.
    var transportKind: ProviderTransportKind = .unwired
    var costCap: Double = 0

    static let statusPlainWords =
        "Backups are tried in order only after a temporary error. Text-only asks before sending; Agent! control is separate."
    static let emptyFallbackText = "Optional — add a backup if you want another model to try."
    static let apiKeyHint = "API key is stored in Keychain. Remote provider without a key is saved disabled. No requests are sent."

    init(
        frame: NSRect,
        store: ProviderStore,
        onOpenProviders: @escaping () -> Void
    ) {
        self.store = store
        self.onOpenProviders = onOpenProviders
        super.init(frame: frame)
        wantsLayer = true
        build()
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Build

    private func makeLabel(_ t: String, _ size: CGFloat = 11, _ weight: NSFont.Weight = .regular) -> NSTextField {
        let l = NSTextField(labelWithString: t)
        l.font = .systemFont(ofSize: size, weight: weight)
        l.lineBreakMode = .byTruncatingTail
        return l
    }

    private func makeQuietButton(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.font = .systemFont(ofSize: 11)
        return b
    }

    private func build() {
        scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        documentView = ProvidersFlippedView()
        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView
        NSLayoutConstraint.activate([
            documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
        ])
        documentHeight = documentView.heightAnchor.constraint(equalToConstant: 160)
        documentHeight.isActive = true

        headlineField = makeLabel("—", 11, .medium)
        headlineField.setAccessibilityLabel("AI Providers summary")
        headlineField.textColor = .secondaryLabelColor
        documentView.addSubview(headlineField)

        let primaryLabel = makeLabel("Main AI", 12, .medium)
        primaryLabel.setAccessibilityLabel("Main AI model")
        documentView.addSubview(primaryLabel)
        self.primaryLabel = primaryLabel

        primaryPopup = NSPopUpButton()
        primaryPopup.target = self
        primaryPopup.action = #selector(primaryChanged)
        primaryPopup.setAccessibilityLabel("Main AI model")
        primaryPopup.setAccessibilityIdentifier("primary-popup")
        documentView.addSubview(primaryPopup)

        addProviderButton = NSButton(title: "+ Provider", target: self, action: #selector(addProviderClicked))
        addProviderButton.controlSize = .small
        addProviderButton.font = .systemFont(ofSize: 11, weight: .medium)
        addProviderButton.bezelColor = .controlAccentColor
        addProviderButton.setAccessibilityLabel("Add Provider")
        addProviderButton.setAccessibilityIdentifier("add-provider")
        addProviderButton.toolTip = "Add an AI service with its endpoint, API key and default model."
        documentView.addSubview(addProviderButton)
        addModelButton = makeQuietButton("+ Model", #selector(addModelClicked))
        addModelButton.setAccessibilityLabel("Add Model to Existing Provider")
        addModelButton.setAccessibilityIdentifier("add-model")
        addModelButton.toolTip = "Add another model to an existing provider without changing your main model or backups."
        documentView.addSubview(addModelButton)

        buildAddForm()
        buildFallbackSection()
        buildFallbackForm()

        statusField = NSTextField(wrappingLabelWithString: Self.statusPlainWords)
        statusField.font = .systemFont(ofSize: 11)
        statusField.textColor = .secondaryLabelColor
        statusField.setAccessibilityLabel(Self.statusPlainWords)
        statusField.setAccessibilityIdentifier("status-plain")
        documentView.addSubview(statusField)

        chainField = NSTextField(wrappingLabelWithString: "—")
        chainField.font = .systemFont(ofSize: 11)
        chainField.textColor = .secondaryLabelColor
        chainField.setAccessibilityLabel("Backup model order (shown above)")
        chainField.isHidden = true
        documentView.addSubview(chainField)

        routeField = NSTextField(wrappingLabelWithString: "route: —")
        routeField.font = .systemFont(ofSize: 11)
        routeField.textColor = .secondaryLabelColor
        routeField.setAccessibilityLabel("Active route status")
        documentView.addSubview(routeField)

        openButton = NSButton(title: "Keys & options…", target: self, action: #selector(openClicked))
        openButton.controlSize = .small
        openButton.bezelStyle = .rounded
        openButton.font = .systemFont(ofSize: 11)
        openButton.setAccessibilityLabel("Open API keys and advanced provider options")
        openButton.setAccessibilityIdentifier("advanced")
        openButton.toolTip = "Manage providers, private API keys, connection addresses, request permissions and budgets."
        documentView.addSubview(openButton)

        importButton = NSButton(title: "Import template", target: self, action: #selector(importClicked))
        importButton.controlSize = .small
        importButton.bezelStyle = .rounded
        importButton.font = .systemFont(ofSize: 11)
        importButton.contentTintColor = .secondaryLabelColor
        importButton.setAccessibilityLabel("Import the current connection template as a disabled provider. Set the key separately.")
        importButton.setAccessibilityIdentifier("import-legacy")
        documentView.addSubview(importButton)
    }

    private var primaryLabel: NSTextField!

    private func buildAddForm() {
        addFormContainer = ProvidersFlippedView()
        addFormContainer.wantsLayer = true
        addFormContainer.isHidden = true
        documentView.addSubview(addFormContainer)

        let nameLabel = makeLabel("Name", 11)
        addFormContainer.addSubview(nameLabel)
        nameLabelInForm = nameLabel
        addNameField = NSTextField()
        addNameField.placeholderString = "Z.ai"
        addNameField.font = .systemFont(ofSize: 12)
        addNameField.setAccessibilityLabel("Provider name")
        addFormContainer.addSubview(addNameField)

        let modelLabel = makeLabel("Default model", 11)
        addFormContainer.addSubview(modelLabel)
        modelLabelInForm = modelLabel
        addModelField = NSTextField()
        addModelField.placeholderString = "e.g. glm-5.3-flash"
        addModelField.font = .systemFont(ofSize: 12)
        addModelField.setAccessibilityLabel("Default model")
        addFormContainer.addSubview(addModelField)

        let kindLabel = makeLabel("Service", 11)
        addFormContainer.addSubview(kindLabel)
        kindLabelInForm = kindLabel
        addKindPopup = NSPopUpButton()
        for k in ProviderKind.allCases {
            addKindPopup.addItem(withTitle: k.displayName)
        }
        addKindPopup.target = self
        addKindPopup.action = #selector(kindChanged)
        addKindPopup.setAccessibilityLabel("AI service type")
        addFormContainer.addSubview(addKindPopup)

        endpointLabelInForm = makeLabel("Endpoint", 11)
        addFormContainer.addSubview(endpointLabelInForm)
        addEndpointField = NSTextField()
        addEndpointField.placeholderString = "https://your-endpoint/v1"
        addEndpointField.font = .systemFont(ofSize: 12)
        addEndpointField.setAccessibilityLabel("Provider endpoint")
        addEndpointField.toolTip = "Built-in endpoints are fixed. Choose Custom to enter your own HTTPS endpoint."
        addEndpointField.isEditable = false
        addEndpointField.stringValue = ProviderKind.zai.presetEndpoint
        addFormContainer.addSubview(addEndpointField)

        keyLabelInForm = makeLabel("API key", 11)
        addFormContainer.addSubview(keyLabelInForm)
        addKeyField = NSSecureTextField()
        addKeyField.placeholderString = "Paste API key (optional)"
        addKeyField.font = .systemFont(ofSize: 12)
        addKeyField.setAccessibilityLabel("API key, secure input")
        addKeyField.setAccessibilityIdentifier("add-provider-api-key")
        addFormContainer.addSubview(addKeyField)

        addHintField = NSTextField(wrappingLabelWithString: Self.apiKeyHint)
        addHintField.font = .systemFont(ofSize: 11)
        addHintField.textColor = .secondaryLabelColor
        addFormContainer.addSubview(addHintField)

        addConfirmButton = NSButton(title: "Add", target: self, action: #selector(addConfirmClicked))
        addConfirmButton.controlSize = .small
        addConfirmButton.bezelColor = .controlAccentColor
        addConfirmButton.setAccessibilityLabel("Add")
        addConfirmButton.setAccessibilityIdentifier("add-provider-confirm")
        addFormContainer.addSubview(addConfirmButton)

        addCancelButton = makeQuietButton("Cancel", #selector(addCancelClicked))
        addCancelButton.setAccessibilityLabel("Cancel")
        addFormContainer.addSubview(addCancelButton)
        addNameField.nextKeyView = addKindPopup
        addKindPopup.nextKeyView = addEndpointField
        addEndpointField.nextKeyView = addModelField
        addModelField.nextKeyView = addKeyField
        addKeyField.nextKeyView = addConfirmButton
        addConfirmButton.nextKeyView = addCancelButton
    }

    private func buildFallbackSection() {
        fallbackHeaderLabel = makeLabel("Backup models", 12, .medium)
        fallbackHeaderLabel.setAccessibilityLabel("Optional backup models in order")
        documentView.addSubview(fallbackHeaderLabel)

        addFallbackButton = NSButton(title: "+ Backup", target: self, action: #selector(addFallbackClicked))
        addFallbackButton.controlSize = .small
        addFallbackButton.bezelStyle = .rounded
        addFallbackButton.font = .systemFont(ofSize: 11)
        addFallbackButton.contentTintColor = .secondaryLabelColor
        addFallbackButton.setAccessibilityLabel("Add Backup model")
        addFallbackButton.setAccessibilityIdentifier("add-fallback")
        documentView.addSubview(addFallbackButton)

        emptyFallbackLabel = makeLabel(Self.emptyFallbackText, 11)
        emptyFallbackLabel.textColor = .secondaryLabelColor
        emptyFallbackLabel.setAccessibilityLabel(Self.emptyFallbackText)
        documentView.addSubview(emptyFallbackLabel)
    }

    private func buildFallbackForm() {
        fallbackFormContainer = ProvidersFlippedView()
        fallbackFormContainer.isHidden = true
        documentView.addSubview(fallbackFormContainer)

        let pLabel = makeLabel("Provider", 11)
        fallbackFormContainer.addSubview(pLabel)
        fallbackProviderPopup = NSPopUpButton()
        fallbackProviderPopup.target = self
        fallbackProviderPopup.action = #selector(fallbackProviderChanged)
        fallbackProviderPopup.setAccessibilityLabel("Backup provider")
        fallbackFormContainer.addSubview(fallbackProviderPopup)

        let mLabel = makeLabel("Model", 11)
        fallbackFormContainer.addSubview(mLabel)
        fallbackModelField = NSTextField()
        fallbackModelField.placeholderString = "model"
        fallbackModelField.font = .systemFont(ofSize: 12)
        fallbackModelField.setAccessibilityLabel("Backup model")
        fallbackFormContainer.addSubview(fallbackModelField)

        fallbackConfirmButton = makeQuietButton("Add", #selector(fallbackConfirmClicked))
        fallbackConfirmButton.setAccessibilityLabel("Add Backup model")
        fallbackConfirmButton.setAccessibilityIdentifier("add-fallback-confirm")
        fallbackFormContainer.addSubview(fallbackConfirmButton)

        fallbackCancelButton = makeQuietButton("Cancel", #selector(fallbackCancelClicked))
        fallbackCancelButton.setAccessibilityLabel("Cancel")
        fallbackFormContainer.addSubview(fallbackCancelButton)
        fallbackErrorField = NSTextField(wrappingLabelWithString: "")
        fallbackErrorField.font = .systemFont(ofSize: 11)
        fallbackErrorField.textColor = .systemOrange
        fallbackFormContainer.addSubview(fallbackErrorField)
        fallbackFormLabels = (pLabel, mLabel)
    }

    private var fallbackFormLabels: (provider: NSTextField, model: NSTextField)!

    // MARK: - Refresh (store.load first so a sibling editor is visible)

    func refresh() {
        store.load()
        headlineField.stringValue = store.store.profiles.isEmpty
            ? "A provider is the AI service you use. Add one to begin."
            : "Choose your main model. Backups are optional."
        chainField.stringValue = ProvidersSummary.chainText(store)
        routeField.stringValue = transportKind == .unwired
            ? ProvidersSummary.textRouteHint(store)
            : ProvidersSummary.routeText(store, transport: transportKind, costCap: costCap)
        addHintField.stringValue = lastAddError ?? Self.apiKeyHint
        fallbackErrorField.stringValue = lastAddError ?? ""
        var status = Self.statusPlainWords
        if !lastImportNotes.isEmpty {
            status += " " + lastImportNotes.joined(separator: " | ")
        }
        if let err = lastAddError, !err.isEmpty {
            status += " " + err
        }
        statusField.stringValue = status
        statusField.setAccessibilityLabel(status)
        routeField.toolTip = routeField.stringValue
        routeField.setAccessibilityLabel(routeField.stringValue)
        chainField.toolTip = chainField.stringValue
        chainField.setAccessibilityLabel(chainField.stringValue)

        let migrated = store.store.legacyMigrated
        importButton.isEnabled = !migrated
        importButton.title = migrated ? "Template imported" : "Import template"

        rebuildPrimaryPopup()
        rebuildFallbackRows()
        rebuildFallbackProviderPopup()
        addFallbackButton.isEnabled = !enabledIDs.isEmpty
        addModelButton.isEnabled = !enabledIDs.isEmpty
        needsLayout = true
        performContentLayout()
    }

    private func rebuildPrimaryPopup() {
        isRefreshingUI = true
        defer { isRefreshingUI = false }
        primaryPopup.removeAllItems()
        enabledIDs = store.store.profiles.filter { $0.enabled }.map { $0.id }
        primaryPairs = enabledIDs.flatMap { id in
            guard let p = store.profile(id) else { return [RoutePair]() }
            return ProvidersPaneModel.models(for: p, store: store.store).map { RoutePair(providerID: id, model: $0) }
        }
        let selected = primaryPairs.first { $0.providerID == store.store.mainProviderID && $0.model == store.store.mainModel }
        guard !primaryPairs.isEmpty else {
            primaryPopup.addItem(withTitle: "Add a provider first")
            primaryPopup.isEnabled = false
            return
        }
        primaryPopup.isEnabled = true
        if selected == nil { primaryPopup.addItem(withTitle: "Choose Main AI…") }
        for pair in primaryPairs {
            guard let p = store.profile(pair.providerID) else { continue }
            let label = "\(ProvidersPaneModel.providerLabel(p, store: store.store)) / \(pair.model)"
            primaryPopup.addItem(withTitle: label)
            primaryPopup.lastItem?.representedObject = ProvidersPaneModel.stableID(of: pair)
            primaryPopup.lastItem?.toolTip = label
        }
        if let selected, let item = primaryPopup.itemArray.first(where: {
            $0.representedObject as? String == ProvidersPaneModel.stableID(of: selected)
        }) {
            primaryPopup.select(item)
            primaryPopup.toolTip = item.title
        } else {
            primaryPopup.selectItem(at: 0)
            primaryPopup.toolTip = "Choose the preferred provider and model."
        }
    }

    private func rebuildFallbackRows() {
        fallbackRows.forEach { $0.removeFromSuperview() }
        fallbackRows.removeAll()
        let pairs = store.store.fallbacks
        emptyFallbackLabel.isHidden = !pairs.isEmpty
        for (i, pair) in pairs.enumerated() {
            let profile = store.profile(pair.providerID)
            let name = profile.map { ProvidersPaneModel.providerLabel($0, store: store.store) } ?? pair.providerID
            let label = "\(i + 1). \(name) / \(pair.model)" + (profile?.enabled == true ? "" : " · unavailable")
            let row = ProvidersFallbackRowView(
                pair: pair,
                displayLabel: label,
                canUp: i > 0,
                canDown: i + 1 < pairs.count,
                onUp: { [weak self] in
                    guard let self else { return }
                    _ = self.moveFallback(stableID: ProvidersPaneModel.stableID(of: pair), up: true)
                },
                onDown: { [weak self] in
                    guard let self else { return }
                    _ = self.moveFallback(stableID: ProvidersPaneModel.stableID(of: pair), up: false)
                },
                onRemove: { [weak self] in
                    guard let self else { return }
                    _ = self.removeFallback(stableID: ProvidersPaneModel.stableID(of: pair))
                },
                onBeginDrag: { [weak self] event, row in
                    self?.beginRowDrag(event: event, row: row)
                }
            )
            row.onDropID = { [weak self] sourceID in
                self?.moveFallback(stableID: sourceID, ontoStableID: ProvidersPaneModel.stableID(of: pair)) ?? false
            }
            documentView.addSubview(row)
            fallbackRows.append(row)
        }
    }

    private func rebuildFallbackProviderPopup() {
        let prior = fallbackProviderPopup.selectedItem?.representedObject as? String
        let typed = fallbackModelField.stringValue
        fallbackProviderPopup.removeAllItems()
        for id in enabledIDs {
            guard let p = store.profile(id) else { continue }
            fallbackProviderPopup.addItem(withTitle: ProvidersPaneModel.providerLabel(p, store: store.store))
            fallbackProviderPopup.lastItem?.representedObject = id
        }
        if let prior, let item = fallbackProviderPopup.itemArray.first(where: { $0.representedObject as? String == prior }) {
            fallbackProviderPopup.select(item)
            if isFallbackFormVisible { fallbackModelField.stringValue = typed }
        } else if !enabledIDs.isEmpty {
            fallbackProviderPopup.selectItem(at: 0)
            prefillFallbackModel()
        }
    }

    private func prefillFallbackModel() {
        guard let id = fallbackProviderPopup.selectedItem?.representedObject as? String,
              let p = store.profile(id) else { fallbackModelField.stringValue = ""; return }
        if addingModelOnly { fallbackModelField.stringValue = ""; return }
        let used = store.store.fallbacks.filter { $0.providerID == id }.map(\.model)
        fallbackModelField.stringValue = ProvidersPaneModel.models(for: p, store: store.store)
            .first { m in !used.contains(m) && !(store.store.mainProviderID == id && store.store.mainModel == m) } ?? ""
    }

    // MARK: - Testable / UI mutations (same methods the controls call)

    /// Creates an enabled profile via store.upsert. Sets Primary when there is
    /// no primary yet. Custom endpoint is used only when kind == .custom.
    @discardableResult
    func addProvider(
        name: String,
        model: String,
        kind: ProviderKind,
        customEndpoint: String,
        apiKey: String = ""
    ) -> ProviderProfile? {
        lastAddError = nil
        var models: [String] = []
        for part in model.split(separator: ",") {
            let m = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if !m.isEmpty && !models.contains(m) { models.append(m) }
        }
        guard let trimmedModel = models.first, models.count <= 40,
              models.allSatisfy({ $0.utf8.count <= 256 && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }) else {
            lastAddError = "Model is required."
            refresh()
            return nil
        }
        guard let endpoint = ProvidersPaneModel.endpoint(for: kind, customEndpoint: customEndpoint) else {
            lastAddError = "Custom endpoint is required."
            refresh()
            return nil
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty ? kind.presetName : trimmedName
        guard finalName.utf8.count <= 128,
              !finalName.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            lastAddError = "Use a shorter provider name without control characters."
            refresh(); return nil
        }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let metadata = [finalName, endpoint] + models
        guard !metadata.contains(where: ContextStore.containsCredentialLike),
              key.isEmpty || !metadata.contains(where: { $0.contains(key) }) else {
            lastAddError = "Put credentials only in the secure API key field."
            refresh(); return nil
        }
        guard endpoint.utf8.count <= 4096, !endpoint.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              kind == .ollama || EndpointPolicy.parse(endpoint) != nil else {
            lastAddError = "Enter a valid HTTPS endpoint without credentials, query, or fragment."
            refresh(); return nil
        }
        guard key.isEmpty || (key.utf8.count <= 8192 &&
              !key.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) &&
              EndpointPolicy.parse(endpoint) != nil) else {
            lastAddError = "A key requires a valid HTTPS endpoint. Check the key format."
            refresh(); return nil
        }
        // Snapshot the persisted state before any mutation. A corrupt file is
        // never overwritten. New UUID owns only its own two Keychain accounts.
        _ = store.load()
        guard !store.corrupt, store.lastStoreError == nil || store.lastStoreError == "missing" else {
            lastAddError = "Provider settings could not be read. Nothing was added."
            refresh(); return nil
        }
        let previous = store.store
        let id = ProvidersPaneModel.newProviderID()
        var profile = ProviderProfile(
            id: id,
            name: finalName,
            enabled: !kind.needsKey || !key.isEmpty,
            endpoint: endpoint,
            models: models,
            defaultModel: trimmedModel,
            paidOptIn: false,
            externalOptIn: false,
            keyService: "provider.\(id)",
            needsKey: kind.needsKey,
            lastError: nil,
            lastFallbackReason: nil,
            activeRoute: nil
        )
        func failAdd(_ message: String) -> ProviderProfile? {
            // Never remove another provider or its credentials. A partially
            // staged key is unusable without its exact binding.
            if !key.isEmpty {
                store.secrets.delete(account: ProviderStore.endpointBindingAccount(id))
                store.secrets.delete(account: store.keyAccount(id))
            }
            _ = store.load()
            if store.profile(id) != nil {
                // A persisted staging profile was disabled, so even failed
                // rollback leaves no usable enabled route.
                store.store = previous
                _ = store.save()
            } else { store.store = previous }
            lastAddError = message
            refresh()
            return nil
        }
        if !key.isEmpty {
            // Existing setKey binds to profile.endpoint and saves metadata.
            // Stage DISABLED first; no route can use a partial transaction.
            var staged = profile
            staged.enabled = false
            store.store.profiles.append(staged)
            guard store.setKey(key, for:id), store.lastStoreError == nil,
                  store.load(), let saved = store.profile(id),
                  !saved.enabled, !saved.needsKey, saved.endpoint == endpoint,
                  store.secrets.get(account:ProviderStore.endpointBindingAccount(id)) == endpoint else {
                return failAdd("API key could not be saved securely. Provider was not enabled.")
            }
            profile.needsKey = false
        }
        // One final metadata write includes profile + first explicit default.
        if let idx = store.store.profiles.firstIndex(where: { $0.id == id }) {
            store.store.profiles[idx] = profile
        } else { store.store.profiles.append(profile) }
        if profile.enabled && store.store.mainProviderID == nil {
            store.store.mainProviderID = id
            store.store.mainModel = trimmedModel
        }
        guard store.save(), store.load(), store.profile(id) == profile else {
            return failAdd("Could not save provider settings. Provider was not added.")
        }
        lastAddedProviderID = id
        hideAddForm()
        if !profile.enabled {
            lastAddError = "Saved disabled — add a key and enable in Keys & options."
        }
        refresh()
        return profile
    }

    /// Appends to the ordered fallbacks via store.setFallbacks.
    /// Duplicate of the Primary pair is not added. Exact duplicate is not added.
    @discardableResult
    func addFallback(providerID: String, model: String) -> Bool {
        lastAddError = nil
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !m.isEmpty, m.utf8.count <= 256, !ContextStore.containsCredentialLike(m),
              !m.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            lastAddError = "Enter a valid model name (not a key)."
            refresh()
            return false
        }
        guard store.load(), !store.corrupt, let p = store.profile(providerID), p.enabled else {
            lastAddError = "Pick an enabled provider."
            refresh()
            return false
        }
        let pair = RoutePair(providerID: providerID, model: m)
        guard ProvidersPaneModel.canAppend(
            primaryID: store.store.mainProviderID,
            primaryModel: store.store.mainModel,
            existing: store.store.fallbacks,
            candidate: pair
        ) else {
            lastAddError = "Already in use."
            refresh()
            return false
        }
        guard store.store.fallbacks.count < ProviderRunDraft.maxRoutes - 1 else {
            lastAddError = "Up to five fallbacks per text-only run."
            refresh()
            return false
        }
        let previous = store.store
        if let index = store.store.profiles.firstIndex(where: { $0.id == providerID }),
           !store.store.profiles[index].models.contains(m) {
            store.store.profiles[index].models.append(m)
        }
        store.store.fallbacks.append(pair)
        // One atomic metadata write: no unlisted backup model from a failed
        // intermediate save and no success unless the exact pair persisted.
        guard store.save(), store.load(), store.store.fallbacks.contains(pair),
              store.profile(providerID)?.models.contains(m) == true else {
            store.store = previous
            lastAddError = "Could not save backup model."
            refresh(); return false
        }
        hideFallbackForm()
        refresh()
        return true
    }

    @discardableResult
    func removeFallback(stableID: String) -> Bool {
        var next = store.store.fallbacks
        guard let i = next.firstIndex(where: { ProvidersPaneModel.stableID(of: $0) == stableID }) else {
            return false
        }
        next.remove(at: i)
        store.setFallbacks(next)
        refresh()
        return true
    }

    /// Reorder by stable id. Persists with store.setFallbacks (never a local-only array).
    @discardableResult
    func moveFallback(stableID: String, up: Bool) -> Bool {
        guard let next = ProvidersPaneModel.moved(store.store.fallbacks, stableID: stableID, up: up) else {
            return false
        }
        store.setFallbacks(next)
        refresh()
        return true
    }

    /// Drop source onto dest (drag). Same setFallbacks path.
    @discardableResult
    func moveFallback(stableID sourceID: String, ontoStableID destID: String) -> Bool {
        var pairs = store.store.fallbacks
        guard let si = pairs.firstIndex(where: { ProvidersPaneModel.stableID(of: $0) == sourceID }),
              let di = pairs.firstIndex(where: { ProvidersPaneModel.stableID(of: $0) == destID }),
              si != di else { return false }
        let item = pairs.remove(at: si)
        pairs.insert(item, at: di)
        store.setFallbacks(pairs)
        refresh()
        return true
    }

    @discardableResult
    func addModel(providerID: String, model: String) -> Bool {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !m.isEmpty, m.utf8.count <= 256, !ContextStore.containsCredentialLike(m),
              !m.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              store.load(), !store.corrupt, var p = store.profile(providerID), p.enabled else {
            lastAddError = "Choose a provider and enter a model name."
            refresh(); return false
        }
        guard !ProvidersPaneModel.models(for: p, store: store.store).contains(m) else {
            lastAddError = "That model already exists."
            refresh(); return false
        }
        let previous = store.store
        p.models.append(m)
        guard let index = store.store.profiles.firstIndex(where: { $0.id == providerID }) else { return false }
        store.store.profiles[index] = p
        guard store.save(), store.load(), store.profile(providerID) == p else {
            store.store = previous
            lastAddError = "Could not save model."
            refresh(); return false
        }
        hideFallbackForm()
        lastAddError = nil
        refresh()
        return true
    }

    /// Select exact provider + model, not the provider's default model.
    @discardableResult
    func selectPrimary(providerID: String, model: String? = nil) -> Bool {
        guard let p = store.profile(providerID), p.enabled else { return false }
        let options = ProvidersPaneModel.models(for: p, store: store.store)
        guard let chosen = model ?? options.first, options.contains(chosen) else { return false }
        store.setMain(providerID: providerID, model: chosen)
        // A newly promoted existing fallback is now primary; don't leave a duplicate.
        let pair = RoutePair(providerID: providerID, model: chosen)
        let remaining = store.store.fallbacks.filter { $0 != pair }
        if remaining != store.store.fallbacks { store.setFallbacks(remaining) }
        refresh()
        return true
    }

    /// Testable import from the Settings fields. Does not touch cfg.
    @discardableResult
    func importLegacy(_ snap: LegacyPresetSnapshot) -> [String] {
        lastImportNotes = LegacyPresetImport.apply(snap, into: store)
        lastAddError = nil
        refresh()
        return lastImportNotes
    }

    // MARK: - Actions

    @objc private func openClicked() {
        onOpenProviders()
    }

    @objc private func importClicked() {
        onImportLegacy?()
    }

    @objc private func primaryChanged() {
        guard !isRefreshingUI else { return }
        guard let id = primaryPopup.selectedItem?.representedObject as? String,
              let pair = primaryPairs.first(where: { ProvidersPaneModel.stableID(of: $0) == id }) else { return }
        _ = selectPrimary(providerID: pair.providerID, model: pair.model)
    }

    @objc private func addProviderClicked() {
        isAddFormVisible.toggle()
        if isAddFormVisible {
            isFallbackFormVisible = false
            fallbackFormContainer.isHidden = true
            if addNameField.stringValue.isEmpty {
                addNameField.stringValue = ProviderKind(rawValue: addKindPopup.indexOfSelectedItem)?.presetName ?? ""
            }
            if addModelField.stringValue.isEmpty {
                addModelField.stringValue = ProviderKind(rawValue: addKindPopup.indexOfSelectedItem)?.presetModel ?? ""
            }
            lastAddError = nil
        } else { clearAddKey(); addFormContainer.isHidden = true }
        refresh()
    }

    @objc private func kindChanged() {
        guard let k = ProviderKind(rawValue: addKindPopup.indexOfSelectedItem) else { return }
        clearAddKey()
        let previousPreset = ProviderKind.allCases.map(\.presetEndpoint)
        if k != .custom || previousPreset.contains(addEndpointField.stringValue) {
            addEndpointField.stringValue = k.presetEndpoint
        }
        addEndpointField.isEditable = k == .custom
        // Prefill only when the field is empty or still holds another preset default.
        let presets = ProviderKind.allCases.map { $0.presetName }
        if addNameField.stringValue.isEmpty || presets.contains(addNameField.stringValue) {
            addNameField.stringValue = k.presetName
        }
        if addModelField.stringValue.isEmpty || ProviderKind.allCases.map({ $0.presetModel }).contains(addModelField.stringValue) {
            addModelField.stringValue = k.presetModel
        }
        performContentLayout()
    }

    @objc private func addConfirmClicked() {
        let kind = ProviderKind(rawValue: addKindPopup.indexOfSelectedItem) ?? .custom
        let key = addKeyField.stringValue
        clearAddKey()
        _ = addProvider(
            name: addNameField.stringValue,
            model: addModelField.stringValue,
            kind: kind,
            customEndpoint: addEndpointField.stringValue,
            apiKey: key
        )
    }

    @objc private func addCancelClicked() {
        hideAddForm()
        lastAddError = nil
        refresh()
    }

    private func clearAddKey() {
        _ = addKeyField?.abortEditing()
        addKeyField?.stringValue = ""
    }

    private func hideAddForm() {
        clearAddKey()
        isAddFormVisible = false
        addFormContainer.isHidden = true
        lastAddError = nil
    }

    @objc private func addModelClicked() {
        showModelForm(asFallback: false)
    }

    @objc private func addFallbackClicked() {
        showModelForm(asFallback: true)
    }

    private func showModelForm(asFallback: Bool) {
        let wasSame = isFallbackFormVisible && addingModelOnly == !asFallback
        addingModelOnly = !asFallback
        isFallbackFormVisible = !wasSame
        fallbackConfirmButton.title = asFallback ? "Add Backup" : "Save Model"
        fallbackConfirmButton.setAccessibilityLabel(fallbackConfirmButton.title)
        if isFallbackFormVisible {
            isAddFormVisible = false
            addFormContainer.isHidden = true
            clearAddKey()
            rebuildFallbackProviderPopup()
            if let id = lastAddedProviderID,
               let item = fallbackProviderPopup.itemArray.first(where: { $0.representedObject as? String == id }) {
                fallbackProviderPopup.select(item)
            }
            prefillFallbackModel()
        }
        lastAddError = nil
        refresh()
    }

    @objc private func fallbackProviderChanged() {
        guard !isRefreshingUI else { return }
        prefillFallbackModel()
    }

    @objc private func fallbackConfirmClicked() {
        guard let id = fallbackProviderPopup.selectedItem?.representedObject as? String,
              enabledIDs.contains(id) else {
            lastAddError = "Pick an enabled provider."
            refresh()
            return
        }
        if addingModelOnly { _ = addModel(providerID: id, model: fallbackModelField.stringValue) }
        else { _ = addFallback(providerID: id, model: fallbackModelField.stringValue) }
    }

    @objc private func fallbackCancelClicked() {
        hideFallbackForm()
        lastAddError = nil
        refresh()
    }

    private func hideFallbackForm() {
        isFallbackFormVisible = false
        fallbackFormContainer.isHidden = true
    }

    // MARK: - Layout

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        dirtyRect.fill()
        super.draw(dirtyRect)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        performContentLayout()
    }

    override func layout() {
        super.layout()
        performContentLayout()
    }

    private func textHeight(_ field: NSTextField, width: CGFloat, minHeight: CGFloat = 14) -> CGFloat {
        let text = field.stringValue as NSString
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = (field === statusField || field === addHintField) ? .byWordWrapping : .byCharWrapping
        let rect = text.boundingRect(with: CGSize(width: max(24, width - 4), height: 10_000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: field.font ?? NSFont.systemFont(ofSize: 11), .paragraphStyle: paragraph])
        return max(minHeight, ceil(rect.height) + 4)
    }

    private func layoutWrapped(_ field: NSTextField, y: inout CGFloat, width: CGFloat, gap: CGFloat = 4) {
        field.preferredMaxLayoutWidth = width
        field.lineBreakMode = (field === statusField || field === addHintField) ? .byWordWrapping : .byCharWrapping
        let h = textHeight(field, width: width)
        field.frame = NSRect(x: 0, y: y, width: width, height: h)
        y += h + gap
    }

    private func performContentLayout() {
        // Available content width, not outer scroll frame including the scrollbar.
        let w = max(120, scrollView.contentSize.width > 0 ? scrollView.contentSize.width : bounds.width)
        var y: CGFloat = 8
        layoutWrapped(headlineField, y: &y, width: w, gap: 6)
        headlineField.toolTip = headlineField.stringValue
        if w >= 410 {
            primaryLabel.frame = NSRect(x: 0, y: y + 5, width: 52, height: 16)
            primaryPopup.frame = NSRect(x: 56, y: y, width: w - 56 - 166, height: 26)
            addProviderButton.frame = NSRect(x: w - 162, y: y, width: 88, height: 26)
            addModelButton.frame = NSRect(x: w - 70, y: y, width: 70, height: 26)
            y += 32
        } else {
            primaryLabel.frame = NSRect(x: 0, y: y + 4, width: 52, height: 16)
            primaryPopup.frame = NSRect(x: 56, y: y, width: max(60, w - 56), height: 26)
            y += 29
            addProviderButton.frame = NSRect(x: 56, y: y, width: min(88, (w - 60)/2), height: 24)
            addModelButton.frame = NSRect(x: addProviderButton.frame.maxX + 4, y: y,
                width: min(76, max(20, w - addProviderButton.frame.maxX - 4)), height: 24)
            y += 29
        }
        // While the inline form is open, one visual primary action: Add.
        // The header toggle remains available as a quiet close affordance.
        addProviderButton.bezelColor = isAddFormVisible ? nil : .controlAccentColor
        addProviderButton.title = isAddFormVisible ? "Close" : "+ Provider"
        addProviderButton.setAccessibilityLabel(isAddFormVisible ? "Close provider editor" : "Add Provider")
        if isAddFormVisible { layoutAddForm(&y, w) }
        fallbackHeaderLabel.frame = NSRect(x: 0, y: y + 2, width: max(24, w - 108), height: 16)
        fallbackHeaderLabel.toolTip = "Optional models in the order SoloDive can try after a temporary error."
        addFallbackButton.frame = NSRect(x: w - 104, y: y, width: 104, height: 22)
        y += 28
        if fallbackRows.isEmpty {
            emptyFallbackLabel.isHidden = false
            layoutWrapped(emptyFallbackLabel, y: &y, width: w)
        } else {
            emptyFallbackLabel.isHidden = true
            for row in fallbackRows {
                let h = max(28, textHeight(row.titleLabel, width: max(40, w - 110)) + 8)
                row.frame = NSRect(x: 0, y: y, width: w, height: h)
                row.needsLayout = true
                y += h + 4
            }
        }
        if isFallbackFormVisible { layoutFallbackForm(&y, w) }
        layoutWrapped(statusField, y: &y, width: w)
        // Ordered rows already show the exact chain; repeating technical
        // pair strings adds visual noise. The advanced provider view retains
        // the detailed chain and readiness diagnostics.
        layoutWrapped(routeField, y: &y, width: w)
        let advW: CGFloat = 130
        openButton.frame = NSRect(x: 0, y: y, width: min(w, advW), height: 24)
        if !showTemplateImport {
            importButton.isHidden = true
            y += 30
        } else if w >= 285 {
            importButton.frame = NSRect(x: advW + 8, y: y, width: min(180, w - advW - 8), height: 24)
            y += 30
        } else {
            y += 28
            importButton.frame = NSRect(x: 0, y: y, width: min(w, 180), height: 24)
            y += 30
        }
        let previousHeight = documentHeight.constant
        documentHeight.constant = y + 6
        documentView.needsLayout = true
        if abs(previousHeight - documentHeight.constant) > 0.5 {
            onPreferredHeightChanged?(documentHeight.constant)
        }
    }

    private func layoutAddForm(_ y: inout CGFloat, _ w: CGFloat) {
        addFormContainer.isHidden = false
        var fy: CGFloat = 6
        let x: CGFloat = 91
        let inputW = max(24, w - x - 4)
        nameLabelInForm.frame = NSRect(x: 4, y: fy+3, width: 83, height: 14)
        addNameField.frame = NSRect(x: x, y: fy, width: inputW, height: 22)
        fy += 27
        kindLabelInForm.frame = NSRect(x: 4, y: fy+3, width: 83, height: 14)
        addKindPopup.frame = NSRect(x: x, y: fy, width: inputW, height: 24)
        fy += 29
        endpointLabelInForm.frame = NSRect(x: 4, y: fy+3, width: 83, height: 14)
        addEndpointField.frame = NSRect(x: x, y: fy, width: inputW, height: 22)
        fy += 28
        modelLabelInForm.frame = NSRect(x: 4, y: fy+3, width: 83, height: 14)
        addModelField.frame = NSRect(x: x, y: fy, width: inputW, height: 22)
        fy += 27
        keyLabelInForm.frame = NSRect(x: 4, y: fy+3, width: 83, height: 14)
        addKeyField.frame = NSRect(x: x, y: fy, width: inputW, height: 22)
        fy += 28
        layoutWrapped(addHintField, y: &fy, width: w)
        addConfirmButton.frame = NSRect(x: 4, y: fy, width: 70, height: 24)
        addCancelButton.frame = NSRect(x: 80, y: fy, width: 70, height: 24)
        fy += 29
        addFormContainer.frame = NSRect(x: 0, y: y, width: w, height: fy)
        y += fy + 5
    }

    private var nameLabelInForm: NSTextField!
    private var modelLabelInForm: NSTextField!
    private var kindLabelInForm: NSTextField!
    private var endpointLabelInForm: NSTextField!
    private var keyLabelInForm: NSTextField!

    private func layoutFallbackForm(_ y: inout CGFloat, _ w: CGFloat) {
        fallbackFormContainer.isHidden = false
        var fy: CGFloat = 6
        fallbackFormLabels.provider.frame = NSRect(x: 4, y: fy+3, width: 56, height: 14)
        fallbackProviderPopup.frame = NSRect(x: 64, y: fy, width: max(36, w - 68), height: 24)
        fy += 29
        fallbackFormLabels.model.frame = NSRect(x: 4, y: fy+3, width: 56, height: 14)
        fallbackModelField.frame = NSRect(x: 64, y: fy, width: max(36, w - 68), height: 22)
        fy += 27
        if !fallbackErrorField.stringValue.isEmpty { layoutWrapped(fallbackErrorField, y: &fy, width: w) }
        else { fallbackErrorField.frame = .zero }
        fallbackConfirmButton.frame = NSRect(x: 4, y: fy, width: 100, height: 24)
        fallbackCancelButton.frame = NSRect(x: 108, y: fy, width: 70, height: 24)
        fy += 29
        fallbackFormContainer.frame = NSRect(x: 0, y: y, width: w, height: fy)
        y += fy + 5
    }

    // MARK: - Drag source (optional; a11y never depends on this)

    private func beginRowDrag(event: NSEvent, row: ProvidersFallbackRowView) {
        let pb = NSPasteboardItem()
        pb.setString(row.stableID, forType: ProvidersFallbackRowView.dragType)
        let item = NSDraggingItem(pasteboardWriter: pb)
        item.setDraggingFrame(row.handle.bounds, contents: row.handle)
        _ = row.beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .move
    }

    // MARK: - Offscreen

    /// Offscreen cacheDisplay only. Never orderFront, never makeKey, never app.run.
    func renderOffscreen() -> NSImage? {
        layoutSubtreeIfNeeded()
        performContentLayout()
        layoutSubtreeIfNeeded()
        let b = bounds
        guard b.width > 10, b.height > 10 else { return nil }
        // Paint an opaque background so QA PNGs are not a transparent/black page.
        if let rep = bitmapImageRepForCachingDisplay(in: b) {
            NSGraphicsContext.saveGraphicsState()
            let ctx = NSGraphicsContext(bitmapImageRep: rep)
            NSGraphicsContext.current = ctx
            NSColor.controlBackgroundColor.setFill()
            b.fill()
            cacheDisplay(in: b, to: rep)
            NSGraphicsContext.restoreGraphicsState()
            let img = NSImage(size: b.size)
            img.addRepresentation(rep)
            return img
        }
        return nil
    }
}
