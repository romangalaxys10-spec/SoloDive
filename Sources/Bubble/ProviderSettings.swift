import AppKit

private final class ProviderSettingsContent: NSView { override var isFlipped: Bool { true } }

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
/// - Swarm copy: "Optional per-run comparison of explicitly configured models; advisory only."
/// - Add/Edit/Remove still use the existing ProviderStore commands.
final class ProviderSettingsWindowController: NSWindowController, NSWindowDelegate {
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

    static let swarmCopy = "Optional: compare AI models on a text-only task. Their answers are advisory, not actions."
    static let liveTestTitle = "Connection not tested"
    static let checkboxNote =
        "Optional text-only settings. Each request still asks you to review its exact text, destinations and estimated cost before sending. Switching permission off blocks future requests."
    private var body: ProviderSettingsContent!
    private var outerScroll: NSScrollView!
    private var footerLine: NSBox!
    private var saveStatus: NSTextField!
    private var discardButton:NSButton!
    private var profileScroll: NSScrollView!
    private var fallbackScroll: NSScrollView!
    private var providerHeading: NSTextField!
    private var profileEmpty: NSTextField!
    private var backupHeading: NSTextField!
    private var backupEmpty: NSTextField!
    private var editHeading: NSTextField!
    private var permissionHeading: NSTextField!
    private var statusHeading: NSTextField!
    private var nameLabel: NSTextField!, endpointLabel: NSTextField!, modelLabel: NSTextField!, keyLabel: NSTextField!
    private var addButton: NSButton!, removeButton: NSButton!, enableButton: NSButton!, mainButton: NSButton!, saveButton: NSButton!
    private var editingProfileID: String?
    private var isRefreshing = false
    private var isLayingOut = false

    init(store: ProviderStore, agentSnap: AgentRuntimeSnapshot) {
        self.store = store
        self.agentSnap = agentSnap
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: store.store.profiles.isEmpty ? 420 : 690),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: true
        )
        win.title = "AI Keys & Options"
        win.contentMinSize = NSSize(width: 380, height: 380)
        // Do not center onto the active display as a "show". Offscreen QA never orderFronts.
        super.init(window: win)
        win.delegate = self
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

    private func label(_ text:String, heading:Bool=false) -> NSTextField {
        let l=NSTextField(wrappingLabelWithString:text)
        l.font = .systemFont(ofSize:heading ? 16 : 12,weight:heading ? .semibold : .regular)
        l.textColor = heading ? .labelColor : .secondaryLabelColor
        l.lineBreakMode = .byWordWrapping
        body.addSubview(l)
        return l
    }
    private func button(_ title:String,_ action:Selector,ax:String?=nil) -> NSButton {
        let b=NSButton(title:title,target:self,action:action)
        b.bezelStyle = .rounded
        b.setAccessibilityLabel(ax ?? title)
        body.addSubview(b)
        return b
    }
    private func field(_ placeholder:String,ax:String,secure:Bool=false) -> NSTextField {
        let f:NSTextField = secure ? NSSecureTextField() : NSTextField()
        f.placeholderString=placeholder
        f.setAccessibilityLabel(ax)
        body.addSubview(f)
        return f
    }
    private func makeTable(idMain:String) -> (NSTableView, NSScrollView) {
        // A document view's frame starts at its own origin, never the former
        // absolute window coordinate. Separate scroller frame from table frame.
        let tv=NSTableView(frame:NSRect(x:0,y:0,width:400,height:66))
        let column=NSTableColumn(identifier:NSUserInterfaceItemIdentifier(idMain))
        column.width=400; column.minWidth=100
        tv.addTableColumn(column)
        tv.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tv.rowHeight=52
        tv.headerView=nil
        tv.dataSource=self;tv.delegate=self
        tv.target=self; tv.action=#selector(rowClicked)
        tv.allowsEmptySelection=true
        tv.setAccessibilityLabel(idMain=="profile" ? "AI provider list" : "Backup models in order")
        let scroll=NSScrollView()
        scroll.documentView=tv;scroll.hasVerticalScroller=true
        scroll.autohidesScrollers=true
        scroll.borderType = .bezelBorder
        scroll.clipsToBounds=true
        body.addSubview(scroll)
        return (tv,scroll)
    }
    private func build() {
        guard let win=window else{return}
        let root=NSView(frame:win.contentView!.bounds)
        root.autoresizingMask=[.width,.height]
        outerScroll=NSScrollView(frame:root.bounds)
        outerScroll.autoresizingMask=[.width,.height]
        outerScroll.hasVerticalScroller=true;outerScroll.autohidesScrollers=true
        outerScroll.drawsBackground=false
        body=ProviderSettingsContent()
        outerScroll.documentView=body
        root.addSubview(outerScroll)

        providerHeading=label("AI providers",heading:true)
        (tableView,profileScroll)=makeTable(idMain:"profile")
        profileEmpty=label("No providers yet. Add an AI service to begin.")
        addButton=button("+ Provider",#selector(addProfile),ax:"Add provider")
        removeButton=button("Remove…",#selector(removeProfile),ax:"Remove selected provider")
        enableButton=button("Enable / disable",#selector(toggleEnable),ax:"Enable or disable selected provider")
        mainButton=button("Use as main",#selector(setMain),ax:"Use selected provider as main model")

        editHeading=label("Provider details",heading:true)
        nameLabel=label("Provider name");nameField=field("e.g. Example AI",ax:"Provider name")
        endpointLabel=label("Connection URL");endpointField=field("https://…",ax:"Provider endpoint")
        modelLabel=label("Models (comma-separated)");modelField=field("Model names",ax:"Provider models")
        keyLabel=label("API key (private)");keyField=field("Enter or re-enter a key",ax:"Provider API key",secure:true) as? NSSecureTextField
        statusField=label("API keys stay in macOS Keychain; existing keys are never shown.")
        permissionHeading=label("Optional text-only AI",heading:true)
        extCheck=NSButton(checkboxWithTitle:"Allow external AI requests",target:self,action:#selector(permissionChanged))
        paidCheck=NSButton(checkboxWithTitle:"Allow paid AI requests",target:self,action:#selector(permissionChanged))
        extCheck.setAccessibilityLabel("Allow external text requests for this provider")
        paidCheck.setAccessibilityLabel("Allow paid text requests for this provider")
        body.addSubview(extCheck);body.addSubview(paidCheck)
        consentField=label(Self.checkboxNote)
        consentField.setAccessibilityLabel("Text-only approval requirements")
        saveButton=button("Save provider & key",#selector(saveEdit),ax:"Save provider details and key")
        saveButton.keyEquivalent="\r"
        saveButton.removeFromSuperview()
        root.addSubview(saveButton)
        saveButton.bezelColor = .controlAccentColor
        discardButton=button("Discard edits",#selector(discardEdits),ax:"Discard unsaved provider edits")
        discardButton.removeFromSuperview()
        discardButton.keyEquivalent="\u{1b}"
        root.addSubview(discardButton)
        footerLine=NSBox();footerLine.boxType = .separator;root.addSubview(footerLine)
        saveStatus=NSTextField(wrappingLabelWithString:"")
        saveStatus.font = .systemFont(ofSize:11)
        saveStatus.textColor = .labelColor
        root.addSubview(saveStatus)

        backupHeading=label("Backup models",heading:true)
        (fallbackTable,fallbackScroll)=makeTable(idMain:"chain")
        backupEmpty=label("Optional. Add backup models in the main Settings window.")
        moveUpButton=button("↑ Move up",#selector(moveFallbackUp),ax:"Move backup model up")
        moveDownButton=button("↓ Move down",#selector(moveFallbackDown),ax:"Move backup model down")
        chainField=label("Backup order")
        chainField.isHidden=true // exact rows already show order

        statusHeading=label("Connection status",heading:true)
        routeField=label("");routeField.setAccessibilityLabel("Configured main model")
        errField=label("");errField.setAccessibilityLabel("Provider attention needed")
        agentField=label("");agentField.setAccessibilityLabel("Agent control availability")
        integrationField=label("");integrationField.setAccessibilityLabel("Text-only connection status")
        swarmField=label(Self.swarmCopy)
        liveTestButton=NSButton(title:Self.liveTestTitle,target:nil,action:nil)
        liveTestButton.isEnabled=false;liveTestButton.setAccessibilityLabel(Self.liveTestTitle)
        body.addSubview(liveTestButton)
        win.contentView=root
        layoutForm()
    }
    func windowDidResize(_ notification:Notification){layoutForm()}
    private func layoutForm(){
        guard !isLayingOut, let root=window?.contentView,body != nil else{return}
        isLayingOut=true;defer{isLayingOut=false}
        let footer:CGFloat=54
        outerScroll.frame=NSRect(x:0,y:footer,width:root.bounds.width,height:max(1,root.bounds.height-footer))
        footerLine.frame=NSRect(x:0,y:footer-1,width:root.bounds.width,height:1)
        let narrow=root.bounds.width<500
        let saveW:CGFloat=narrow ? 150 : 180
        saveButton.frame=NSRect(x:root.bounds.width-20-saveW,y:12,width:saveW,height:30)
        discardButton.frame=NSRect(x:saveButton.frame.minX-110,y:12,width:104,height:30)
        saveStatus.frame=NSRect(x:20,y:7,width:max(1,discardButton.frame.minX-26),height:40)
        let width=outerScroll.contentSize.width
        let pad:CGFloat=20,w=max(1,width-2*pad)
        var y:CGFloat=16
        func place(_ v:NSView,_ h:CGFloat,gap:CGFloat=6) {
            v.frame=NSRect(x:pad,y:y,width:w,height:h);y += h+gap
        }
        func text(_ f:NSTextField,gap:CGFloat=6) {
            let b=(f.stringValue as NSString).boundingRect(with:CGSize(width:max(1,w-4),height:10_000),options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:[.font:f.font ?? NSFont.systemFont(ofSize:12)])
            f.preferredMaxLayoutWidth=w
            place(f,max(19,ceil(b.height)+6),gap:gap)
        }
        func group(_ buttons:[NSButton]) {
            let count=buttons.count
            if count==0{return}
            // Two columns on normal windows; at narrow size, a two-column
            // row remains comfortably readable with the compact labels.
            let columns = w>=500 && count==4 ? 4 : min(count,2)
            let bw=(w-CGFloat(columns-1)*8)/CGFloat(columns)
            for (i,b) in buttons.enumerated(){
                b.frame=NSRect(x:pad+CGFloat(i%columns)*(bw+8),y:y+CGFloat(i/columns)*32,width:bw,height:28)
            }
            y += CGFloat((count+columns-1)/columns)*32+5
        }
        func list(_ tv:NSTableView,_ sc:NSScrollView,_ empty:NSTextField,count:Int) {
            sc.isHidden=count==0;empty.isHidden=count>0
            if count==0 { text(empty); return }
            let h=CGFloat(min(count,3))*tv.rowHeight+CGFloat(min(count,3))*tv.intercellSpacing.height+4
            place(sc,h)
            let contentW=max(120,sc.contentSize.width)
            tv.tableColumns.first?.width=contentW-2
            tv.frame=NSRect(x:0,y:0,width:contentW,height:max(h,CGFloat(count)*(tv.rowHeight+tv.intercellSpacing.height)))
            tv.noteHeightOfRows(withIndexesChanged:IndexSet(integersIn:0..<count))
            tv.needsLayout=true
        }
        func form(_ l:NSTextField,_ f:NSTextField) {
            if w>=460 {
                l.frame=NSRect(x:pad,y:y+4,width:175,height:22)
                f.frame=NSRect(x:pad+180,y:y,width:w-180,height:26)
                y+=32
            } else { text(l,gap:2);place(f,26) }
        }
        text(providerHeading)
        list(tableView,profileScroll,profileEmpty,count:store.store.profiles.count)
        group([addButton,removeButton,enableButton,mainButton])
        y += 4;text(backupHeading)
        list(fallbackTable,fallbackScroll,backupEmpty,count:store.store.fallbacks.count)
        if !store.store.fallbacks.isEmpty{group([moveUpButton,moveDownButton])}
        moveUpButton.isHidden=store.store.fallbacks.isEmpty;moveDownButton.isHidden=store.store.fallbacks.isEmpty
        // Empty state has no placeholder editor or giant disabled table.
        let editorViews:[NSView]=[editHeading,nameLabel,nameField,endpointLabel,endpointField,modelLabel,modelField,keyLabel,keyField,statusField,permissionHeading,extCheck,paidCheck,consentField]
        let editorVisible=editingProfileID != nil
        for v in editorViews { v.isHidden = !editorVisible }
        if editorVisible {
            y += 4;text(editHeading)
            for (l,f) in [(nameLabel!,nameField!),(endpointLabel!,endpointField!),(modelLabel!,modelField!),(keyLabel!,keyField!)]{form(l,f)}
            text(statusField)
            y += 4;text(permissionHeading)
            place(extCheck,22);place(paidCheck,22)
            text(consentField)
        } else {
            saveStatus.stringValue="Add a provider to begin."
        }
        y += 4;text(statusHeading)
        for f in [routeField!,errField!,agentField!,integrationField!,swarmField!]{text(f)}
        group([liveTestButton])
        body.frame=NSRect(x:0,y:0,width:width,height:y+4)
        outerScroll.reflectScrolledClipView(outerScroll.contentView)
    }

    // MARK: - Refresh

    func refresh() {
        let prior=editingProfileID
        isRefreshing=true
        tableView.reloadData();fallbackTable.reloadData()
        if let prior,let row=store.store.profiles.firstIndex(where:{$0.id==prior}) {
            tableView.selectRowIndexes(IndexSet(integer:row),byExtendingSelection:false)
        } else if !store.store.profiles.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer:0),byExtendingSelection:false)
        } else { tableView.deselectAll(nil) }
        isRefreshing=false
        if let id=store.store.mainProviderID,let p=store.profile(id),let model=store.store.mainModel {
            routeField.stringValue="Main AI: \(p.name) / \(model). \(store.store.fallbacks.count) backup model(s)."
        } else {routeField.stringValue="No main model selected."}
        let errors=store.store.profiles.filter{$0.lastError != nil}.count
        errField.stringValue=errors==0 ? "No saved provider errors." : "\(errors) provider(s) need attention. Review their settings."
        // Do not read or expose the user's unrelated Agent! model or raw runtime reason.
        agentField.stringValue=agentSnap.blocked ? "Agent! control is unavailable." : "Agent! control is separate from these AI providers."
        statusField.stringValue="API keys stay in macOS Keychain. Existing keys are never shown."
        integrationField.stringValue=runtime == nil
            ? "Configured text providers ask before sending; connection not tested."
            : SoloDiveRuntime.statusText(for:runtime)
        swarmField.stringValue=Self.swarmCopy
        chainField.stringValue="Backup models: "+ProviderReadiness.groupedChainSummary(store.store.fallbacks,store:store)
        liveTestButton.title=Self.liveTestTitle;liveTestButton.isEnabled=false
        loadSelectedEditor()
        updateMoveAccessibility()
        layoutForm()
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
        consentField.stringValue = [
            "Text-only AI: \(p.name) / \(model).",
            "Each request asks you to review the exact text, destination and estimated cost. Permissions here do not approve a request.",
            "Permission switches save immediately. Discard edits resets only unsaved fields.",
            "Re-enter the key if its connection URL changes.",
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
        guard let id=selectedID,let profile=store.profile(id) else{return}
        let alert=NSAlert()
        alert.messageText="Remove \(profile.name)?"
        alert.informativeText="This removes the provider, its backup models and its saved API key from Keychain."
        alert.addButton(withTitle:"Cancel")
        let remove=alert.addButton(withTitle:"Remove Provider")
        remove.keyEquivalent=""
        guard alert.runModal() == .alertSecondButtonReturn,
              selectedID==id,store.profile(id)==profile else{return}
        store.remove(id:id)
        refresh()
        saveStatus.stringValue=store.lastStoreError == nil ? "Provider removed." : "Provider removal was not saved. Review settings and key."
    }

    @objc private func toggleEnable() {
        if let id = selectedID, let p = store.profile(id) {
            store.setEnabled(id, !p.enabled)
        }
        refresh()
    }

    @objc private func permissionChanged() {
        guard let id=selectedID,id==editingProfileID,var profile=store.profile(id) else{return}
        // Persist only the explicitly toggled permissions; do not accidentally
        // save the user's unsaved rename, model, endpoint, or key edits.
        profile.externalOptIn = extCheck.state == .on
        profile.paidOptIn = paidCheck.state == .on
        store.upsert(profile)
        if store.lastStoreError != nil {
            store.load()
            if let current=store.profile(id) {
                extCheck.state=current.externalOptIn ? .on : .off
                paidCheck.state=current.paidOptIn ? .on : .off
            }
            saveStatus.stringValue="Permission change was not saved."
        } else {
            saveStatus.stringValue="Permission updated. Each request still needs approval."
        }
        isRefreshing=true
        tableView.reloadData()
        if let row=store.store.profiles.firstIndex(where:{$0.id==id}) {
            tableView.selectRowIndexes(IndexSet(integer:row),byExtendingSelection:false)
        }
        isRefreshing=false
        updateConsentSummary()
        layoutForm()
    }
    @objc private func discardEdits() {
        // No store mutation, no credential retrieval. Checkbox permission changes
        // are already saved by their explicit actions and aren't silently undone.
        loadSelectedEditor()
        saveStatus.stringValue="Unsaved edits discarded."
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
        guard store.lastStoreError == nil else {
            saveStatus.stringValue="Provider settings were not saved."
            return false
        }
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
                errField.stringValue="API key could not be saved. Check the connection URL or your Keychain access."
                saveStatus.stringValue="API key was not saved."
                layoutForm()
                return false
            }
        }
        refresh()
        // Re-select by stable id; the row index may have moved.
        if let row = store.store.profiles.firstIndex(where: { $0.id == id }) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        guard store.lastStoreError == nil else {
            saveStatus.stringValue="Provider settings were not saved."
            return false
        }
        saveStatus.stringValue="Provider settings saved."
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
        if selectedID != editingProfileID { loadSelectedEditor() }
    }
    private func loadSelectedEditor() {
        let p=selectedID.flatMap{store.profile($0)}
        if editingProfileID != p?.id { saveStatus.stringValue="" }
        editingProfileID=p?.id
        nameField.stringValue=p?.name ?? ""
        endpointField.stringValue=p?.endpoint ?? ""
        modelField.stringValue=p?.models.joined(separator:", ") ?? ""
        keyField.stringValue="" // never display or carry a previous key
        paidCheck.state=p?.paidOptIn==true ? .on : .off
        extCheck.state=p?.externalOptIn==true ? .on : .off
        for item in [nameField!,endpointField!,modelField!,keyField!,paidCheck!,extCheck!,removeButton!,enableButton!,mainButton!,saveButton!,discardButton!] as [NSControl] {
            item.isEnabled=p != nil
        }
        enableButton.title=p?.enabled==true ? "Disable" : "Enable"
        editHeading.stringValue=p.map{"Edit \($0.name)"} ?? "Provider details"
        updateConsentSummary()
        updateMoveAccessibility()
        layoutForm()
    }

    #if AGENT_TEST
    var qaBody:NSView { body }
    var qaScroll:NSScrollView { outerScroll }
    var qaProfileScroll:NSScrollView { profileScroll }
    var qaBackupScroll:NSScrollView { fallbackScroll }
    var qaEditHeading:NSTextField { editHeading }
    var qaSaveButton:NSButton { saveButton }
    var qaDiscardButton:NSButton { discardButton }
    func qaDiscard(){discardEdits()}
    func qaChangePermission(){permissionChanged()}
    func qaLayout(){layoutForm()}
    #endif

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
        let cell=NSTableCellView(frame:NSRect(x:0,y:0,width:tableColumn?.width ?? 300,height:tableView.rowHeight))
        let t=NSTextField(wrappingLabelWithString:"")
        t.frame=NSRect(x:8,y:4,width:max(40,cell.bounds.width-16),height:cell.bounds.height-8)
        t.autoresizingMask=[.width,.height]
        t.font = .systemFont(ofSize:12)
        t.maximumNumberOfLines=2
        t.lineBreakMode = .byTruncatingTail
        cell.addSubview(t);cell.textField=t
        if tableView===self.tableView,row<store.store.profiles.count {
            let p=store.store.profiles[row]
            let state=p.enabled ? "Enabled" : "Disabled"
            let key=store.hasKey(p.id) ? "Key saved" : "No key saved"
            let main=store.store.mainProviderID==p.id ? " · Main AI" : ""
            let detail=p.enabled && p.externalOptIn ? "Text requests enabled" : "Text requests off"
            t.stringValue="\(p.name)\(main)\n\(state) · \(key) · \(detail)"
            t.setAccessibilityLabel(t.stringValue)
        }else if tableView===self.fallbackTable,row<store.store.fallbacks.count {
            let f=store.store.fallbacks[row]
            let name=store.profile(f.providerID)?.name ?? "Unavailable provider"
            t.stringValue="\(row+1). \(name)\n\(f.model)"
            t.setAccessibilityLabel("Backup \(row+1), \(name), \(f.model)")
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let tv = notification.object as? NSTableView else { return }
        if tv === fallbackTable {
            updateMoveAccessibility()
        }
        if tv === self.tableView, !isRefreshing, selectedID != editingProfileID {
            loadSelectedEditor()
        }
    }
}
