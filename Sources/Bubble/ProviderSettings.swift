import AppKit

/// Provider manager window. Can be instantiated for offscreen render without launching Agent!.
///
/// LANE-WIRE sprint 5 B:
/// - Row identity is the stable profile id (and providerID+model for fallbacks),
///   never a table index. Mutations look the id up again after any reorder/removal.
/// - Accessible "Move [name] up/down" on the ordered fallback chain.
/// - Readiness column is text (Ready / Needs consent / Cap required / Key missing /
///   Offline / Blocked), not color-only.
/// - A checkbox is not consent: endpoint, model, data sent, per-run cost and
///   opt-in are shown together. Revocation (opt-in off, disable, key delete)
///   marks the route not-ready on the next store-backed evaluation.
/// - Connection test is an explicitly disabled button: "live test disabled".
/// - Swarm copy: "Compare suggestions without automatically launching parallel paid calls."
/// - Add/Edit/Remove still use the existing ProviderStore commands.
final class ProviderSettingsWindowController: NSWindowController {
    var store: ProviderStore
    var agentSnap: AgentRuntimeSnapshot
    private(set) var tableView: NSTableView!
    private(set) var fallbackTable: NSTableView!
    private(set) var statusField: NSTextField!
    private(set) var routeField: NSTextField!
    private(set) var errField: NSTextField!
    private(set) var nameField: NSTextField!
    private(set) var endpointField: NSTextField!
    private(set) var modelField: NSTextField!
    private(set) var keyField: NSSecureTextField!
    private(set) var paidCheck: NSButton!
    private(set) var extCheck: NSButton!
    private(set) var agentField: NSTextField!
    private(set) var integrationField: NSTextField!
    private(set) var swarmField: NSTextField!
    private(set) var consentField: NSTextField!
    private(set) var chainField: NSTextField!
    private(set) var liveTestButton: NSButton!
    private(set) var moveUpButton: NSButton!
    private(set) var moveDownButton: NSButton!
    /// Optional injected runtime. When nil, the window shows the static honest status.
    var runtime: SoloDiveRuntime?

    static let swarmCopy = "Compare suggestions without automatically launching parallel paid calls."
    static let liveTestTitle = "live test disabled"
    static let checkboxNote =
        "Checkbox is not consent. Show endpoint, model, data sent, per-run cost, opt-in. "
        + "Revocation marks the route not-ready immediately."

    init(store: ProviderStore, agentSnap: AgentRuntimeSnapshot) {
        self.store = store
        self.agentSnap = agentSnap
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "SoloDive Providers — Built on Agent! Framework"
        // Do not center onto the active display as a "show". Offscreen QA never orderFronts.
        super.init(window: win)
        build()
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Stable identity (never a naked table index)

    /// Stable identity of a fallback pair. Profile id + model. Not the row index.
    static func stableID(of pair: RoutePair) -> String {
        "\(pair.providerID)\u{1F}\(pair.model)"
    }

    /// Current profile ids in store order. Row identity for the profiles table.
    func profileStableIDs() -> [String] {
        store.store.profiles.map { $0.id }
    }

    /// Current fallback stable ids in chain order. Row identity for the chain table.
    func fallbackStableIDs() -> [String] {
        store.store.fallbacks.map { Self.stableID(of: $0) }
    }

    func profileID(atRow row: Int) -> String? {
        guard row >= 0, row < store.store.profiles.count else { return nil }
        return store.store.profiles[row].id
    }

    func fallbackID(atRow row: Int) -> String? {
        guard row >= 0, row < store.store.fallbacks.count else { return nil }
        return Self.stableID(of: store.store.fallbacks[row])
    }

    /// Selected profile id, looked up through the current store snapshot.
    /// Index is only a hint; the id is the identity.
    var selectedID: String? {
        let i = tableView.selectedRow
        return profileID(atRow: i)
    }

    var selectedFallbackID: String? {
        let i = fallbackTable.selectedRow
        return fallbackID(atRow: i)
    }

    // MARK: - Readiness (store-backed, live)

    func readiness(forProfileID id: String) -> ProviderReadiness? {
        guard let p = store.profile(id) else { return nil }
        return ProviderReadiness.evaluate(
            profile: p,
            store: store,
            costCap: ProviderReadiness.costCap(runtime),
            transport: ProviderReadiness.transportKind(runtime)
        )
    }

    func readiness(forPair pair: RoutePair) -> ProviderReadiness {
        ProviderReadiness.evaluate(
            pair: pair,
            store: store,
            costCap: ProviderReadiness.costCap(runtime),
            transport: ProviderReadiness.transportKind(runtime)
        )
    }

    func readiness(forFallbackID id: String) -> ProviderReadiness? {
        guard let pair = store.store.fallbacks.first(where: { Self.stableID(of: $0) == id }) else {
            return nil
        }
        return readiness(forPair: pair)
    }

    // MARK: - Build

    private func addLabel(_ t: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat) -> NSTextField {
        let l = NSTextField(labelWithString: t)
        l.frame = NSRect(x: x, y: y, width: w, height: 16)
        l.font = .systemFont(ofSize: 11, weight: .medium)
        window?.contentView?.addSubview(l)
        return l
    }

    private func makeTable(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, idMain: String, idReady: String, mainTitle: String) -> NSTableView {
        let tv = NSTableView(frame: NSRect(x: x, y: y, width: w, height: h))
        tv.wantsLayer = true
        let colMain = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(idMain))
        colMain.title = mainTitle
        colMain.width = w - 110
        colMain.minWidth = 140
        tv.addTableColumn(colMain)
        let colReady = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(idReady))
        colReady.title = "Readiness"
        colReady.width = 110
        colReady.minWidth = 90
        tv.addTableColumn(colReady)
        tv.rowHeight = 52
        tv.headerView = nil  // offscreen + no header/row0 overlap; group labels sit above
        tv.dataSource = self
        tv.delegate = self
        tv.target = self
        tv.action = #selector(rowClicked)
        tv.sizeLastColumnToFit()
        let scroll = NSScrollView(frame: tv.frame)
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        window?.contentView?.addSubview(scroll)
        return tv
    }

    private func build() {
        guard let cv = window?.contentView else { return }

        _ = addLabel("Profiles (enable / edit / remove) — identity is profile id, not row index", 16, 576, 360)
        tableView = makeTable(
            x: 16, y: 380, w: 360, h: 190,
            idMain: "profile", idReady: "ready", mainTitle: "Name / endpoint / models"
        )

        let addBtn = NSButton(title: "Add", target: self, action: #selector(addProfile))
        addBtn.frame = NSRect(x: 16, y: 348, width: 64, height: 24)
        addBtn.setAccessibilityLabel("Add provider profile")
        cv.addSubview(addBtn)
        let rmBtn = NSButton(title: "Remove", target: self, action: #selector(removeProfile))
        rmBtn.frame = NSRect(x: 86, y: 348, width: 80, height: 24)
        rmBtn.setAccessibilityLabel("Remove selected provider profile")
        cv.addSubview(rmBtn)
        let enBtn = NSButton(title: "Toggle Enable", target: self, action: #selector(toggleEnable))
        enBtn.frame = NSRect(x: 172, y: 348, width: 120, height: 24)
        enBtn.setAccessibilityLabel("Toggle enable selected provider profile")
        cv.addSubview(enBtn)

        _ = addLabel("Ordered fallback chain (grouped when adjacent; same or cross provider)", 400, 576, 360)
        fallbackTable = makeTable(
            x: 400, y: 380, w: 360, h: 190,
            idMain: "chain", idReady: "ready", mainTitle: "Order / provider · model"
        )

        moveUpButton = NSButton(title: "↑ Move up", target: self, action: #selector(moveFallbackUp))
        moveUpButton.frame = NSRect(x: 400, y: 348, width: 140, height: 24)
        moveUpButton.setAccessibilityLabel("Move fallback up")
        cv.addSubview(moveUpButton)
        moveDownButton = NSButton(title: "↓ Move down", target: self, action: #selector(moveFallbackDown))
        moveDownButton.frame = NSRect(x: 546, y: 348, width: 150, height: 24)
        moveDownButton.setAccessibilityLabel("Move fallback down")
        cv.addSubview(moveDownButton)
        let main = NSButton(title: "Set as main", target: self, action: #selector(setMain))
        main.frame = NSRect(x: 400, y: 320, width: 120, height: 24)
        main.setAccessibilityLabel("Set selected profile as main")
        cv.addSubview(main)

        liveTestButton = NSButton(title: Self.liveTestTitle, target: nil, action: nil)
        liveTestButton.frame = NSRect(x: 530, y: 320, width: 170, height: 24)
        liveTestButton.isEnabled = false
        liveTestButton.setAccessibilityLabel(Self.liveTestTitle)
        cv.addSubview(liveTestButton)

        _ = addLabel("Edit selected (key stored in Keychain, never logged)", 16, 322, 320)
        nameField = NSTextField(frame: NSRect(x: 16, y: 294, width: 160, height: 22))
        nameField.placeholderString = "name"
        nameField.setAccessibilityLabel("Provider name")
        cv.addSubview(nameField)
        endpointField = NSTextField(frame: NSRect(x: 182, y: 294, width: 194, height: 22))
        endpointField.placeholderString = "https://openai-compatible/endpoint"
        endpointField.setAccessibilityLabel("Provider endpoint")
        cv.addSubview(endpointField)
        modelField = NSTextField(frame: NSRect(x: 16, y: 266, width: 160, height: 22))
        modelField.placeholderString = "model (manual or list, comma sep)"
        modelField.setAccessibilityLabel("Provider models")
        cv.addSubview(modelField)
        keyField = NSSecureTextField(frame: NSRect(x: 182, y: 266, width: 194, height: 22))
        keyField.placeholderString = "key (Keychain, not migrated from legacy)"
        keyField.setAccessibilityLabel("Provider key")
        cv.addSubview(keyField)
        paidCheck = NSButton(checkboxWithTitle: "Opt in to paid fallback", target: self, action: #selector(saveEdit))
        paidCheck.frame = NSRect(x: 16, y: 240, width: 180, height: 18)
        paidCheck.setAccessibilityLabel("Opt in to paid fallback")
        cv.addSubview(paidCheck)
        extCheck = NSButton(checkboxWithTitle: "Opt in to external endpoint fallback", target: self, action: #selector(saveEdit))
        extCheck.frame = NSRect(x: 200, y: 240, width: 240, height: 18)
        extCheck.setAccessibilityLabel("Opt in to external endpoint fallback")
        cv.addSubview(extCheck)
        let keyBtn = NSButton(title: "Save key + profile", target: self, action: #selector(saveEdit))
        keyBtn.frame = NSRect(x: 16, y: 214, width: 160, height: 24)
        keyBtn.setAccessibilityLabel("Save key and profile")
        cv.addSubview(keyBtn)

        // Checkbox is not consent. Scoped facts live here, not only in the checkboxes.
        _ = addLabel("Consent scope (checkbox is not consent)", 400, 294, 360)
        consentField = NSTextField(wrappingLabelWithString: Self.checkboxNote)
        consentField.frame = NSRect(x: 400, y: 214, width: 360, height: 76)
        consentField.font = .systemFont(ofSize: 10)
        consentField.textColor = .secondaryLabelColor
        consentField.setAccessibilityLabel("Consent scope")
        cv.addSubview(consentField)

        swarmField = NSTextField(labelWithString: "Swarm: " + Self.swarmCopy)
        swarmField.frame = NSRect(x: 16, y: 190, width: 744, height: 16)
        swarmField.font = .systemFont(ofSize: 11)
        swarmField.setAccessibilityLabel("Swarm")
        cv.addSubview(swarmField)

        chainField = NSTextField(labelWithString: "chain: —")
        chainField.frame = NSRect(x: 16, y: 170, width: 744, height: 16)
        chainField.font = .systemFont(ofSize: 10)
        chainField.textColor = .secondaryLabelColor
        chainField.setAccessibilityLabel("Grouped ordered fallback chain")
        cv.addSubview(chainField)

        _ = addLabel("Active route / last error / fallback reason", 16, 148, 320)
        routeField = NSTextField(labelWithString: "")
        routeField.frame = NSRect(x: 16, y: 128, width: 744, height: 16)
        routeField.font = .systemFont(ofSize: 11)
        routeField.setAccessibilityLabel("Active route")
        cv.addSubview(routeField)
        errField = NSTextField(labelWithString: "")
        errField.frame = NSRect(x: 16, y: 108, width: 744, height: 16)
        errField.font = .systemFont(ofSize: 11)
        errField.textColor = .secondaryLabelColor
        errField.setAccessibilityLabel("Last error")
        cv.addSubview(errField)

        agentField = NSTextField(labelWithString: "")
        agentField.frame = NSRect(x: 16, y: 88, width: 744, height: 16)
        agentField.font = .systemFont(ofSize: 11)
        agentField.setAccessibilityLabel("Agent runtime")
        cv.addSubview(agentField)

        statusField = NSTextField(labelWithString: "Keys in Keychain. Legacy apiKey not migrated. Agent! write blocked.")
        statusField.frame = NSRect(x: 16, y: 68, width: 744, height: 16)
        statusField.font = .systemFont(ofSize: 11)
        statusField.textColor = .secondaryLabelColor
        statusField.setAccessibilityLabel("Store status")
        cv.addSubview(statusField)

        integrationField = NSTextField(labelWithString: SoloDiveRuntime.integrationStatusText)
        integrationField.frame = NSRect(x: 16, y: 48, width: 744, height: 16)
        integrationField.font = .systemFont(ofSize: 11)
        integrationField.textColor = .secondaryLabelColor
        integrationField.setAccessibilityLabel("Integration status")
        cv.addSubview(integrationField)

        let note = NSTextField(labelWithString: "No real keys. No network. No spend. Per-run cap only, not monthly.")
        note.frame = NSRect(x: 16, y: 28, width: 744, height: 16)
        note.font = .systemFont(ofSize: 10)
        note.textColor = .secondaryLabelColor
        cv.addSubview(note)
    }

    // MARK: - Refresh

    func refresh() {
        tableView.reloadData()
        fallbackTable.reloadData()
        let enabled = store.store.profiles.filter { $0.enabled }.count
        routeField.stringValue = "main=\(store.store.mainProviderID ?? "—")/\(store.store.mainModel ?? "—")  fallbacks=\(store.store.fallbacks.count)  enabled=\(enabled)/\(store.store.profiles.count)"
        var errText = store.store.profiles.compactMap { p -> String? in
            p.lastError.map { "\($0)" }
        }.joined(separator: " | ")
        if errText.isEmpty { errText = "no last error" }
        if let kc = store.secrets as? KeychainStore {
            if let st = kc.lastStatus, st != errSecSuccess {
                if st == errSecItemNotFound {
                    errText += "  keychain=itemNotFound (missing, not denied)"
                } else {
                    errText += "  keychain=osstatus=\(st)"
                }
            }
        }
        errField.stringValue = errText
        let snap = AgentRuntimeAdapter.snapshot()
        agentField.stringValue = "Agent! runtime: \(snap.zAIModel ?? "—")  \(snap.reason)  blocked=\(snap.blocked)"
        statusField.stringValue = "Keys in Keychain. Legacy apiKey not migrated. Agent! write blocked. v\(store.store.version)"
        integrationField.stringValue = SoloDiveRuntime.statusText(for: runtime)
        swarmField.stringValue = "Swarm: " + Self.swarmCopy
        chainField.stringValue = "chain: " + ProviderReadiness.groupedChainSummary(store.store.fallbacks, store: store)
        liveTestButton.title = Self.liveTestTitle
        liveTestButton.isEnabled = false
        updateMoveAccessibility()
        updateConsentSummary()
    }

    // MARK: - Accessible move controls

    /// Accessible names use the provider display name, e.g. "Move Z.ai fake up".
    /// Index is validated after a stable-id lookup. No index is stored across a mutation.
    func updateMoveAccessibility() {
        guard let id = selectedFallbackID,
              let i = store.store.fallbacks.firstIndex(where: { Self.stableID(of: $0) == id }),
              i < store.store.fallbacks.count else {
            moveUpButton.setAccessibilityLabel("Move fallback up")
            moveDownButton.setAccessibilityLabel("Move fallback down")
            moveUpButton.isEnabled = false
            moveDownButton.isEnabled = false
            return
        }
        let pair = store.store.fallbacks[i]
        let name = store.profile(pair.providerID)?.name ?? pair.providerID
        moveUpButton.setAccessibilityLabel("Move \(name) up")
        moveDownButton.setAccessibilityLabel("Move \(name) down")
        moveUpButton.isEnabled = i > 0
        moveDownButton.isEnabled = i + 1 < store.store.fallbacks.count
    }

    // MARK: - Consent summary (checkbox is not consent)

    func updateConsentSummary() {
        guard let id = selectedID, let p = store.profile(id) else {
            consentField.stringValue = Self.checkboxNote
            return
        }
        let model = p.defaultModel ?? p.models.first ?? "—"
        let approved = store.isApproved(endpoint: p.endpoint, model: model)
        let cost: String
        if approved, let a = store.store.approved.first(where: { $0.model == model && $0.endpoint == p.endpoint }) {
            cost = String(format: "$%.4f per run", a.costPerCall)
        } else if approved {
            cost = "approved (cost on another exact pair)"
        } else {
            cost = "unapproved (route refused)"
        }
        let ready = readiness(forProfileID: id)?.columnText ?? "—"
        consentField.stringValue = [
            "endpoint: \(p.endpoint)",
            "model: \(model)",
            "data sent: prompt text and run settings for this model; no files unless attached; key stays in Keychain and is never logged",
            "per-run cost: \(cost)",
            "opt-in paid=\(p.paidOptIn) external=\(p.externalOptIn) enabled=\(p.enabled)",
            "readiness: \(ready)",
            Self.checkboxNote,
        ].joined(separator: "\n")
    }

    // MARK: - Store commands (existing; no view-local flags)

    @objc private func addProfile() {
        let id = "p-" + UUID().uuidString
        store.upsert(ProviderProfile(
            id: id, name: "New provider", enabled: false,
            endpoint: "https://", models: [], defaultModel: nil,
            paidOptIn: false, externalOptIn: false,
            keyService: "provider.\(id)", needsKey: true,
            lastError: nil, lastFallbackReason: nil, activeRoute: nil
        ))
        refresh()
        if let row = store.store.profiles.firstIndex(where: { $0.id == id }) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }

    @objc private func removeProfile() {
        if let id = selectedID { store.remove(id: id) }
        refresh()
    }

    @objc private func toggleEnable() {
        if let id = selectedID, let p = store.profile(id) {
            store.setEnabled(id, !p.enabled)
        }
        refresh()
    }

    @objc private func saveEdit() {
        _ = saveSelected()
    }

    /// Testable commit of the editor. Returns false if a non-empty key was not saved.
    /// Does not discard setKey's Bool. Uses existing store commands only.
    @discardableResult
    func saveSelected() -> Bool {
        guard let id = selectedID, var p = store.profile(id) else { return false }
        p.name = nameField.stringValue.isEmpty ? p.name : nameField.stringValue
        p.endpoint = endpointField.stringValue
        p.models = modelField.stringValue.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        p.paidOptIn = paidCheck.state == .on
        p.externalOptIn = extCheck.state == .on
        p.defaultModel = p.models.first
        store.upsert(p)
        let k = keyField.stringValue
        if !k.isEmpty {
            let ok = store.setKey(k, for: id)
            if !ok {
                if var cur = store.profile(id) {
                    let st = (store.secrets as? KeychainStore)?.lastStatus
                    cur.lastError = st.map { "key save failed osstatus=\($0)" } ?? "key save failed"
                    store.upsert(cur)
                }
                refresh()
                return false
            }
        }
        refresh()
        // Re-select by stable id; the row index may have moved.
        if let row = store.store.profiles.firstIndex(where: { $0.id == id }) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        return true
    }

    @objc private func setMain() {
        if let id = selectedID, let p = store.profile(id) {
            store.setMain(providerID: id, model: p.defaultModel ?? p.models.first)
        }
        refresh()
    }

    /// Move a fallback by stable id. Returns the new index, or nil if the id is gone.
    /// Edge moves are a no-op that still returns the current index (not an error).
    @discardableResult
    func moveFallback(stableID: String, up: Bool) -> Int? {
        let f = store.store.fallbacks
        guard let i = f.firstIndex(where: { Self.stableID(of: $0) == stableID }) else { return nil }
        let j = up ? i - 1 : i + 1
        guard j >= 0, j < f.count else { return i }
        var next = f
        next.swapAt(i, j)
        store.setFallbacks(next)
        refresh()
        if let newRow = store.store.fallbacks.firstIndex(where: { Self.stableID(of: $0) == stableID }) {
            fallbackTable.selectRowIndexes(IndexSet(integer: newRow), byExtendingSelection: false)
            return newRow
        }
        return nil
    }

    @objc private func moveFallbackUp() {
        guard let id = selectedFallbackID else { return }
        _ = moveFallback(stableID: id, up: true)
        updateMoveAccessibility()
    }

    @objc private func moveFallbackDown() {
        guard let id = selectedFallbackID else { return }
        _ = moveFallback(stableID: id, up: false)
        updateMoveAccessibility()
    }

    @objc private func rowClicked() {
        guard let id = selectedID, let p = store.profile(id) else { return }
        nameField.stringValue = p.name
        endpointField.stringValue = p.endpoint
        modelField.stringValue = p.models.joined(separator: ", ")
        keyField.stringValue = ""  // never show real key
        paidCheck.state = p.paidOptIn ? .on : .off
        extCheck.state = p.externalOptIn ? .on : .off
        updateConsentSummary()
        updateMoveAccessibility()
    }

    /// Offscreen cacheDisplay only. Never orderFront, never makeKey, never app.run.
    func renderOffscreen() -> NSImage? {
        guard let cv = window?.contentView else { return nil }
        cv.layoutSubtreeIfNeeded()
        let bounds = cv.bounds
        guard bounds.width > 10, bounds.height > 10 else { return nil }
        let img = NSImage(size: bounds.size)
        img.lockFocus()
        if let rep = cv.bitmapImageRepForCachingDisplay(in: bounds) {
            cv.cacheDisplay(in: bounds, to: rep)
            rep.draw(in: bounds)
        }
        img.unlockFocus()
        return img
    }
}

extension ProviderSettingsWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === self.tableView ? store.store.profiles.count : store.store.fallbacks.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTableCellView()
        let t = NSTextField(labelWithString: "")
        let colW = tableColumn?.width ?? 120
        t.frame = NSRect(x: 4, y: 6, width: max(40, colW - 8), height: tableView.rowHeight - 12)
        t.font = .systemFont(ofSize: 11)
        t.lineBreakMode = .byTruncatingTail
        t.maximumNumberOfLines = 3
        t.usesSingleLineMode = false
        cell.addSubview(t)
        cell.textField = t

        let isReadyCol = tableColumn?.identifier.rawValue == "ready"
        if tableView === self.tableView, row < store.store.profiles.count {
            let p = store.store.profiles[row]
            let key = store.hasKey(p.id) ? "key✓" : "needsKey"
            let ready = readiness(forProfileID: p.id) ?? .offline
            if isReadyCol {
                t.stringValue = ready.columnText
                if case .blocked(let why) = ready {
                    t.stringValue = "Blocked\n\(why)"
                }
            } else {
                t.stringValue = "\(p.enabled ? "ON" : "OFF") \(p.name)  \(key)  paid=\(p.paidOptIn ? 1 : 0) ext=\(p.externalOptIn ? 1 : 0)\n\(p.endpoint)\n[\(p.models.joined(separator: ", "))]"
            }
            t.setAccessibilityLabel("\(p.name), \(p.enabled ? "enabled" : "disabled"), readiness \(ready.columnText)")
        } else if tableView === self.fallbackTable, row < store.store.fallbacks.count {
            let f = store.store.fallbacks[row]
            let name = store.profile(f.providerID)?.name ?? f.providerID
            let ready = readiness(forPair: f)
            if isReadyCol {
                t.stringValue = ready.columnText
                if case .blocked(let why) = ready {
                    t.stringValue = "Blocked\n\(why)"
                }
            } else {
                t.stringValue = "#\(row + 1)  \(name)\n\(f.model)"
            }
            t.setAccessibilityLabel("Fallback \(row + 1), \(name), \(f.model), readiness \(ready.columnText)")
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let tv = notification.object as? NSTableView else { return }
        if tv === fallbackTable {
            updateMoveAccessibility()
        }
        if tv === self.tableView {
            updateConsentSummary()
        }
    }
}
