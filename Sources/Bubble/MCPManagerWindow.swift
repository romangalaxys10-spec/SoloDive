import AppKit

private final class MCPManagerContentView:NSView { override var isFlipped:Bool {true} }

/// Native MCP profile editor and explicitly reviewed connection/read-only flow.
/// Configuration/enable/open never starts a transport. The worker bridge
/// requires an exact user-confirmed version/endpoint/file fingerprint review.
final class MCPManagerWindowController: NSWindowController, NSWindowDelegate {
    private let editor: MCPConfigurationEditor
    private let bridge:MCPManagerBridge
    private let canAuthorizeExecution:()->Bool
    private var gateTimer:Timer?
    private var lastGateSnapshot:SharedExecutionSnapshot?
    private let connectionStatus=NSTextField(wrappingLabelWithString:"Not connected.")
    private let protocolMenu=NSPopUpButton()
    private let connectButton=NSButton()
    private let disconnectButton=NSButton()
    private let stopButton=NSButton()
    private let toolsMenu=NSPopUpButton()
    private let readButton=NSButton()
    private let schemaView=NSTextView()
    private let argumentsView=NSTextView()
    private let resultView=NSTextView()
    private var configButtons:[NSButton]=[]
    private var workerBusy=false
    private var closing=false
    private var windowEpoch=0
    private var lastSelectedTool:String?
    private let profiles = NSPopUpButton()
    private let labelField = NSTextField(string: "")
    private let transport = NSPopUpButton()
    private let primaryField = NSTextField(string: "")
    private let scriptField = NSTextField(string: "")
    private let requiresKey = NSButton(checkboxWithTitle: "HTTPS requires credential", target: nil, action: nil)
    private let scopeMenu = NSPopUpButton()
    private let toolField = NSTextField(string: "")
    private let keyField = NSSecureTextField(string: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let transportNotice = NSTextField(wrappingLabelWithString: "")
    private let credentialNotice = NSTextField(wrappingLabelWithString: "")
    private lazy var list: [MCPProfile] = []
    private var selected: MCPProfile?

    init(editor: MCPConfigurationEditor,executionGate:SharedExecutionGate,
         canAuthorizeExecution:@escaping()->Bool={true}) {
        self.editor = editor
        self.bridge=MCPManagerBridge(executionGate:executionGate)
        self.canAuthorizeExecution=canAuthorizeExecution
        let w = NSWindow(contentRect: NSRect(x: 0,y:0,width:780,height:760),
            styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
        w.title = "SoloDive · MCP Manager"
        w.minSize = NSSize(width:710,height:560)
        w.center()
        super.init(window:w)
        w.delegate = self
        build(w)
    }
    required init?(coder:NSCoder) { nil }

    func showManager() {
        closing=false
        refresh(select: selected?.id)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        gateTimer?.invalidate()
        lastGateSnapshot=bridge.executionGate.snapshot
        // Local metadata only, while this Settings window is visibly open.
        // No transport/probe/keyboard activity; actual authorization is still
        // checked atomically at the worker's lease acquisition boundary.
        gateTimer=Timer.scheduledTimer(withTimeInterval:0.5,repeats:true){[weak self] _ in
            guard let self else{return}
            let snapshot=self.bridge.executionGate.snapshot
            if snapshot != self.lastGateSnapshot {
                self.lastGateSnapshot=snapshot;self.updateConnectionControls()
            }
        }
    }
    func windowWillClose(_ notification: Notification) {
        gateTimer?.invalidate();gateTimer=nil
        keyField.stringValue="";argumentsView.string="";resultView.string=""
        closing=true;windowEpoch &+= 1;bridge.requestStop()
        closeIfIdle()
    }

    private func closeIfIdle() {
        let b=bridge
        guard !workerBusy,!b.viewState().busy,b.viewState().serverID != nil else{return}
        worker("Closing owned connection.",operation:{try b.disconnect(userConfirmed:true)},complete:{_ in})
    }

    private func title(_ s:String) -> NSTextField { NSTextField(wrappingLabelWithString:s) }
    private func button(_ title:String,_ action:Selector) -> NSButton {
        let b=NSButton(title:title,target:self,action:action); b.bezelStyle = .rounded; return b
    }
    private func configButton(_ title:String,_ action:Selector)->NSButton {
        let b=button(title,action);configButtons.append(b);return b
    }
    private func configure(_ b:NSButton,title:String,action:Selector) {
        b.title=title;b.target=self;b.action=action;b.bezelStyle = .rounded
    }
    private func textBox(_ field:NSTextView,height:CGFloat,editable:Bool)->NSScrollView {
        let scroll=NSScrollView();scroll.hasVerticalScroller=true;scroll.borderType = .bezelBorder
        field.isRichText=false;field.isEditable=editable;field.isSelectable=true
        field.font = .monospacedSystemFont(ofSize:12,weight:.regular)
        field.textContainerInset=NSSize(width:6,height:6)
        field.isVerticallyResizable=true;field.isHorizontallyResizable=false
        field.autoresizingMask=[.width]
        field.textContainer?.widthTracksTextView=true
        scroll.documentView=field
        scroll.heightAnchor.constraint(equalToConstant:height).isActive=true
        return scroll
    }
    private func row(_ views:[NSView]) -> NSStackView {
        let v=NSStackView(views:views); v.orientation = .horizontal; v.alignment = .centerY; v.spacing=10; return v
    }
    private func fieldRow(_ name:String,_ field:NSView) -> NSStackView {
        let l=title(name); l.widthAnchor.constraint(equalToConstant:145).isActive=true
        field.widthAnchor.constraint(greaterThanOrEqualToConstant:435).isActive=true
        return row([l,field])
    }
    private func build(_ w:NSWindow) {
        let root=MCPManagerContentView()
        let scroll=NSScrollView();scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true
        scroll.documentView=root;root.translatesAutoresizingMaskIntoConstraints=false
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo:scroll.contentView.topAnchor),
            root.leadingAnchor.constraint(equalTo:scroll.contentView.leadingAnchor),
            root.trailingAnchor.constraint(equalTo:scroll.contentView.trailingAnchor),
            root.widthAnchor.constraint(equalTo:scroll.contentView.widthAnchor)
        ])
        let stack=NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing=10
        stack.translatesAutoresizingMaskIntoConstraints=false; root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:22),
            stack.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-22),
            stack.topAnchor.constraint(equalTo:root.topAnchor,constant:20),
            stack.bottomAnchor.constraint(equalTo:root.bottomAnchor,constant:-20)
        ])
        let header=title("MCP Servers"); header.font = .systemFont(ofSize:24,weight:.semibold); stack.addArrangedSubview(header)
        let intro=title("Configure local stdio or HTTPS servers. Enabling a configuration does not connect, launch or grant a tool permission.")
        stack.addArrangedSubview(intro); intro.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true
        profiles.target=self; profiles.action=#selector(selectProfile)
        profiles.widthAnchor.constraint(greaterThanOrEqualToConstant:410).isActive=true
        stack.addArrangedSubview(row([profiles,configButton("+ New",#selector(newProfile)),configButton("Delete…",#selector(deleteProfile))]))
        labelField.placeholderString="A short server name (no secrets)"
        stack.addArrangedSubview(fieldRow("Name",labelField))
        transport.addItems(withTitles:["HTTPS endpoint","Local stdio"])
        transport.target=self; transport.action=#selector(changeTransport)
        stack.addArrangedSubview(fieldRow("Transport",transport))
        primaryField.placeholderString="https://example.org/mcp"
        scriptField.placeholderString="Optional absolute nonsecret script path"
        stack.addArrangedSubview(fieldRow("Exact URL / executable",primaryField))
        stack.addArrangedSubview(fieldRow("Script (stdio only)",scriptField))
        requiresKey.target=self; requiresKey.action=#selector(changeTransport)
        stack.addArrangedSubview(requiresKey)
        stack.addArrangedSubview(transportNotice); transportNotice.textColor = .secondaryLabelColor
        transportNotice.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true
        scopeMenu.addItems(withTitles:MCPUserScopeMode.allCases.map(\.title))
        stack.addArrangedSubview(fieldRow("Permission upper bound",scopeMenu))
        toolField.placeholderString="Exact tool names, comma-separated (unverified until tools/list)"
        stack.addArrangedSubview(fieldRow("Tool allow-list",toolField))
        stack.addArrangedSubview(row([configButton("Save profile",#selector(saveProfile)),
            configButton("Enable…",#selector(enableProfile)),configButton("Disable",#selector(disableProfile)),
            configButton("Review saved scope…",#selector(reviewTestPlan))]))
        let keyHeader=title("Credential · macOS Keychain"); keyHeader.font = .systemFont(ofSize:14,weight:.semibold)
        stack.addArrangedSubview(keyHeader)
        keyField.placeholderString="Enter a new credential, never stored in the profile"
        stack.addArrangedSubview(fieldRow("New credential",keyField))
        stack.addArrangedSubview(row([configButton("Save to Keychain…",#selector(saveKey)),
            configButton("Remove key…",#selector(removeKey))]))
        stack.addArrangedSubview(credentialNotice); credentialNotice.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true
        credentialNotice.textColor = .secondaryLabelColor
        status.textColor = .secondaryLabelColor
        stack.addArrangedSubview(status); status.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true
        let connectionHeader=title("Connection & read-only tools");connectionHeader.font = .systemFont(ofSize:18,weight:.semibold)
        stack.addArrangedSubview(connectionHeader)
        let explanation=title("Test a saved, enabled profile only after a separate exact review. Tool list and call status below reflect observed protocol results; arbitrary mutations are unavailable.")
        stack.addArrangedSubview(explanation);explanation.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true
        protocolMenu.addItems(withTitles:["MCP 2026-07-28 · modern","MCP 2025-11-25 · legacy"])
        protocolMenu.setAccessibilityLabel("MCP protocol version")
        stack.addArrangedSubview(fieldRow("Protocol version",protocolMenu))
        configure(connectButton,title:"Review Connect & Test…",action:#selector(reviewConnection))
        configure(disconnectButton,title:"Disconnect…",action:#selector(disconnect))
        configure(stopButton,title:"Stop",action:#selector(stop))
        stack.addArrangedSubview(row([connectButton,disconnectButton,stopButton]))
        connectionStatus.textColor = .secondaryLabelColor
        stack.addArrangedSubview(connectionStatus);connectionStatus.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true
        toolsMenu.target=self;toolsMenu.action=#selector(selectTool)
        toolsMenu.setAccessibilityLabel("Observed MCP tool")
        stack.addArrangedSubview(fieldRow("Observed tool",toolsMenu))
        let schemaLabel=title("Observed input schema (untrusted server data)")
        stack.addArrangedSubview(schemaLabel)
        schemaView.setAccessibilityLabel("Observed input schema, untrusted server data")
        let schemaBox=textBox(schemaView,height:90,editable:false)
        stack.addArrangedSubview(schemaBox);schemaBox.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true
        stack.addArrangedSubview(title("Exact JSON arguments · no passwords, keys or unreviewed private content"))
        argumentsView.string="{}"
        argumentsView.setAccessibilityLabel("Exact JSON tool arguments")
        let argsBox=textBox(argumentsView,height:95,editable:true)
        stack.addArrangedSubview(argsBox);argsBox.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true
        configure(readButton,title:"Review Read-Only Call…",action:#selector(reviewRead))
        stack.addArrangedSubview(readButton)
        stack.addArrangedSubview(title("Observed response · untrusted plain text"))
        resultView.setAccessibilityLabel("Observed untrusted tool response")
        let resultBox=textBox(resultView,height:125,editable:false)
        stack.addArrangedSubview(resultBox);resultBox.widthAnchor.constraint(equalTo:stack.widthAnchor).isActive=true
        w.contentView=scroll
        updateConnectionControls()
    }

    private func refresh(select id: UUID?) {
        list=editor.profiles
        profiles.removeAllItems()
        profiles.addItem(withTitle:"New profile")
        for p in list {
            let state=p.enabled ? "enabled configuration" : "disabled"
            profiles.addItem(withTitle:"\(p.label) · \(state) · \(p.id.uuidString.prefix(8))")
        }
        if let id, let i=list.firstIndex(where:{$0.id==id}) { profiles.selectItem(at:i+1) }
        else { profiles.selectItem(at:0) }
        selectProfile()
        if let error=editor.settingsError { status.stringValue=error.localizedDescription }
        do {try bridge.synchronize(MCPManagerSnapshot.capture(editor:editor))}
        catch {connectionStatus.stringValue=error.localizedDescription}
        updateConnectionControls()
    }
    @objc private func selectProfile() {
        let i=profiles.indexOfSelectedItem-1
        keyField.stringValue=""
        if list.indices.contains(i) {
            let p=list[i]; selected=p; labelField.stringValue=p.label
            switch p.endpoint {
            case .https(let url,let key):
                transport.selectItem(at:0); primaryField.stringValue=url
                scriptField.stringValue=""; requiresKey.state=key ? .on:.off
            case .stdio(let executable,let script):
                transport.selectItem(at:1); primaryField.stringValue=executable
                scriptField.stringValue=script ?? ""; requiresKey.state = .off
            }
            let scope=editor.scope(for:p.id) ?? MCPUserScope()
            scopeMenu.selectItem(at:MCPUserScopeMode.allCases.firstIndex(of:scope.mode) ?? 0)
            toolField.stringValue=scope.toolNames.joined(separator:", ")
            status.stringValue=p.enabled ? "Enabled configuration · connection and tool status below." :
                "Disabled configuration. Saving edits always disables and changes revision."
        } else {
            selected=nil; labelField.stringValue=""; transport.selectItem(at:0); primaryField.stringValue=""
            scriptField.stringValue=""; requiresKey.state = .off; scopeMenu.selectItem(at:0); toolField.stringValue=""
            status.stringValue="New profile · disabled until explicitly enabled."
        }
        changeTransport()
        updateConnectionControls()
    }
    @objc private func newProfile() { profiles.selectItem(at:0); selectProfile() }
    @objc private func changeTransport() {
        let remote=transport.indexOfSelectedItem==0
        primaryField.placeholderString=remote ? "https://example.org/mcp":"/absolute/path/to/server"
        scriptField.isEnabled = !remote
        requiresKey.isEnabled = remote
        transportNotice.stringValue=remote ?
            "Exact HTTPS URL only. No redirects, user information, query strings or fragments." :
            "Connection testing supports only an explicitly trusted self-contained native executable. Script/interpreter profiles can be saved but cannot connect in this preview. No shell, flags or inherited environment."
        let requires=remote && requiresKey.state == .on
        keyField.isEnabled = requires && selected?.keychainAccount != nil
        credentialNotice.stringValue=requires ?
            "Save the credential only after saving the exact HTTPS profile. Keychain values are never read back by this view." :
            "No credential reference for the current transport."
    }

    private func requireSelected() throws -> MCPProfile {
        guard let selected else { throw MCPManagerError.missing }
        return selected
    }
    private func form() throws -> (String,MCPEndpoint,MCPUserScope) {
        let label=labelField.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
        let primary=primaryField.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
        let script=scriptField.stringValue.trimmingCharacters(in:.whitespacesAndNewlines)
        let endpoint: MCPEndpoint=transport.indexOfSelectedItem==0 ?
            .https(url:primary,requiresCredential:requiresKey.state == .on) :
            .stdio(executable:primary,script:script.isEmpty ? nil:script)
        guard MCPUserScopeMode.allCases.indices.contains(scopeMenu.indexOfSelectedItem) else { throw MCPManagerError.invalid }
        let names=toolField.stringValue.split(separator:",").map { $0.trimmingCharacters(in:.whitespacesAndNewlines) }
        let scope=MCPUserScope(mode:MCPUserScopeMode.allCases[scopeMenu.indexOfSelectedItem],toolNames:names)
        return (label,endpoint,scope)
    }
    @objc private func saveProfile() { perform {
        guard bridge.viewState().mayEdit,!workerBusy else {throw MCPManagerBridgeError.notReady}
        let (label,endpoint,scope)=try form()
        if let p=selected {
            let candidate=MCPProfile(id:p.id,label:label,endpoint:endpoint)
            let keyChange=p.keychainAccount != nil && p.keychainAccount != candidate.keychainAccount
            let ok = !keyChange || confirm("Replace endpoint?","The old endpoint-bound Keychain credential will be removed. The edited server will be disabled.")
            guard ok else { return }
            let edited=try editor.edit(id:p.id,revision:p.revision,label:label,endpoint:endpoint,
                scope:scope,confirmedRemoveOldKey:ok)
            refresh(select:edited.id)
        } else {
            let added=try editor.add(label:label,endpoint:endpoint,scope:scope)
            refresh(select:added.id)
        }
    } }
    @objc private func enableProfile() { perform {
        guard bridge.viewState().mayEdit,!workerBusy else {throw MCPManagerBridgeError.notReady}
        let p=try requireSelected()
        let plan=try editor.testPlan(id:p.id,revision:p.revision)
        guard confirm("Enable saved configuration?",
            "\(plan.title)\n\(plan.endpoint)\nThis only enables the saved configuration. It does not connect or launch anything. Every future connection and call must be separately approved.") else { return }
        try editor.setEnabled(id:p.id,revision:p.revision,enabled:true,userConfirmed:true)
        refresh(select:p.id)
    } }
    @objc private func disableProfile() { perform {
        guard bridge.viewState().mayEdit,!workerBusy else {throw MCPManagerBridgeError.notReady}
        let p=try requireSelected()
        try editor.setEnabled(id:p.id,revision:p.revision,enabled:false,userConfirmed:false)
        refresh(select:p.id)
    } }
    @objc private func deleteProfile() { perform {
        guard bridge.viewState().mayEdit,!workerBusy else {throw MCPManagerBridgeError.notReady}
        let p=try requireSelected()
        guard confirm("Delete \(p.label)?","Remove this saved configuration and its exact endpoint-bound credential if present. No server will be contacted.") else { return }
        try editor.remove(id:p.id,revision:p.revision,userConfirmed:true)
        refresh(select:nil)
    } }
    @objc private func reviewTestPlan() { perform {
        let p=try requireSelected()
        let plan=try editor.testPlan(id:p.id,revision:p.revision)
        let a=NSAlert(); a.messageText="Saved configuration and scope · NOT CONNECTED"
        a.informativeText=plan.status+"\n"+plan.endpoint+"\n\nReview Connect & Test separately to authorize one bounded connection and observed tool listing."
        a.addButton(withTitle:"Close"); _=a.runModal()
    } }
    @objc private func saveKey() { perform {
        guard bridge.viewState().mayEdit,!workerBusy else {throw MCPManagerBridgeError.notReady}
        let p=try requireSelected()
        guard p.keychainAccount != nil, try form().1 == p.endpoint else { throw MCPManagerError.conflict }
        let saved = try editor.testPlan(id:p.id,revision:p.revision)
        guard confirm("Save credential to Keychain?","Saved endpoint: \(saved.endpoint)\nThis replaces only that endpoint's credential. The profile will be disabled and must be explicitly enabled again.") else { return }
        let secret=keyField.stringValue
        keyField.stringValue=""
        do {
            try editor.saveCredential(id:p.id,revision:p.revision,secret:secret,userConfirmed:true)
            refresh(select:p.id)
            credentialNotice.stringValue="Keychain write succeeded. Not connected; credential was not read back."
        } catch { refresh(select:p.id); throw error }
    } }
    @objc private func removeKey() { perform {
        guard bridge.viewState().mayEdit,!workerBusy else {throw MCPManagerBridgeError.notReady}
        let p=try requireSelected()
        let saved = try editor.testPlan(id:p.id,revision:p.revision)
        guard confirm("Remove this endpoint's credential?","Saved endpoint: \(saved.endpoint)\nOnly its exact Keychain entry is removed. This disables the profile.") else { return }
        do {
            try editor.removeCredential(id:p.id,revision:p.revision,userConfirmed:true)
            refresh(select:p.id)
            credentialNotice.stringValue="Keychain removal succeeded or entry was already absent."
        } catch { refresh(select:p.id); throw error }
    } }
    private func updateConnectionControls() {
        let view=bridge.viewState()
        let allowEdit=view.mayEdit && !workerBusy
        for v in [profiles,labelField,transport,primaryField,scopeMenu,toolField] as [NSControl] {v.isEnabled=allowEdit}
        for b in configButtons {b.isEnabled=allowEdit}
        scriptField.isEnabled=allowEdit && transport.indexOfSelectedItem==1
        requiresKey.isEnabled=allowEdit && transport.indexOfSelectedItem==0
        keyField.isEnabled=allowEdit && transport.indexOfSelectedItem==0 && requiresKey.state == .on && selected?.keychainAccount != nil
        protocolMenu.isEnabled=allowEdit
        connectButton.isEnabled=allowEdit && !view.held && view.sharedExecution.available && canAuthorizeExecution() && selected?.enabled==true && editor.settingsError==nil
        disconnectButton.isEnabled = !workerBusy && view.serverID != nil && !view.busy
        stopButton.isEnabled = workerBusy || view.busy
        connectionStatus.stringValue=view.status
        if !view.busy,let reason=view.sharedExecution.blockMessage {connectionStatus.stringValue += "\n"+reason}
        else if !view.busy,!canAuthorizeExecution() {connectionStatus.stringValue += "\nNew execution unavailable while held."}
        let prior=toolsMenu.selectedItem?.representedObject as? String
        toolsMenu.removeAllItems()
        if view.tools.isEmpty {toolsMenu.addItem(withTitle:"No observed tools")}
        else {
            for item in view.tools {
                toolsMenu.addItem(withTitle:item.name+" · "+(item.callable ? "read-only candidate":"unavailable"))
                toolsMenu.lastItem?.representedObject=item.name
            }
            if let prior,let index=view.tools.firstIndex(where:{$0.name==prior}) {toolsMenu.selectItem(at:index)}
        }
        toolsMenu.isEnabled = !workerBusy && view.state == .connected && !view.tools.isEmpty
        argumentsView.isEditable = toolsMenu.isEnabled
        resultView.string=view.result
        selectTool()
    }

    @objc private func selectTool() {
        let state=bridge.viewState(), name=toolsMenu.selectedItem?.representedObject as? String
        let item=state.tools.first(where:{$0.name==name})
        if name != lastSelectedTool {argumentsView.string="{}";lastSelectedTool=name}
        schemaView.string=item.map{$0.reason+"\n"+$0.schemaPreview} ?? "No observed tool schema."
        readButton.isEnabled = !workerBusy && state.state == .connected && item?.callable == true && state.sharedExecution.available && canAuthorizeExecution()
    }

    /// All native process/remote tests run on a worker only, never as side
    /// effects of opening or changing the Settings window.
    private func worker<T>(_ message:String, operation:@escaping ()throws->T,
                           complete:@escaping(Result<T,Error>)->Void) {
        guard !workerBusy else{return}
        workerBusy=true;let epoch=windowEpoch;updateConnectionControls();connectionStatus.stringValue=message
        DispatchQueue.global(qos:.userInitiated).async { [weak self] in
            let result=Result {try operation()}
            DispatchQueue.main.async {
                guard let self else{return}
                self.workerBusy=false;self.updateConnectionControls()
                if self.closing || self.windowEpoch != epoch {self.closeIfIdle();return}
                complete(result)
            }
        }
    }
    private func exactSavedProfile() throws -> MCPProfile {
        let p=try requireSelected()
        let (label,endpoint,scope)=try form()
        guard p.enabled,label==p.label,endpoint==p.endpoint,scope==editor.scope(for:p.id) else {throw MCPManagerBridgeError.stale}
        try bridge.synchronize(MCPManagerSnapshot.capture(editor:editor))
        return p
    }
    @objc private func reviewConnection() {perform {
        guard canAuthorizeExecution(),bridge.executionGate.snapshot.available else{throw MCPManagerBridgeError.sharedBusy}
        let p=try exactSavedProfile()
        let era:MCPProtocolEra=protocolMenu.indexOfSelectedItem==0 ? .modern:.legacy
        let inspection:Bool
        switch p.endpoint {
        case let .stdio(path,script):
            guard script==nil else {throw MCPManagerBridgeError.unsupported}
            inspection=confirm("Inspect selected native executable?","Read only this selected file to calculate its exact SHA-256 fingerprint. It will not be executed yet.\n"+path)
            guard inspection else{return}
        case .https:inspection=false
        }
        let b=bridge, generation=bridge.reviewGeneration()
        worker("Preparing explicit connection review. No connection started.",operation:{
            try b.prepareConnection(profileID:p.id,revision:p.revision,era:era,localFileInspectionApproved:inspection,expectedGeneration:generation)
        },complete:{[weak self] result in
            guard let self else{return}
            switch result {
            case let .failure(error):self.showBridgeError(error)
            case let .success(review):
                guard self.confirmReview("Connect and test exactly this server?",text:review.reviewText,action:"Connect & Test") else {
                    b.rejectConnection(review);self.updateConnectionControls();return
                }
                guard self.canAuthorizeExecution(),b.executionGate.snapshot.available else {
                    b.rejectConnection(review);self.showBridgeError(MCPManagerBridgeError.sharedBusy);return
                }
                self.worker("Connection test requested. Awaiting observed result.",operation:{
                    try b.confirmConnection(review,userConfirmedExactReview:true)
                },complete:{[weak self] result in
                    if case let .failure(error)=result {self?.showBridgeError(error)}
                })
            }
        })
    }}
    @objc private func reviewRead() {perform {
        guard canAuthorizeExecution(),bridge.executionGate.snapshot.available else{throw MCPManagerBridgeError.sharedBusy}
        guard let name=toolsMenu.selectedItem?.representedObject as? String else {throw MCPManagerBridgeError.scope}
        let review=try bridge.prepareRead(tool:name,argumentsText:argumentsView.string)
        updateConnectionControls()
        guard confirmReview("Approve one exact read-only tool call?",text:review.reviewText+"\n\nObserved input schema:\n"+review.schemaPreview,action:"Allow One Read Call") else {
            bridge.rejectRead(review);updateConnectionControls();return
        }
        guard canAuthorizeExecution(),bridge.executionGate.snapshot.available else {
            bridge.rejectRead(review);throw MCPManagerBridgeError.sharedBusy
        }
        let b=bridge
        worker("Read-only call approved. Checking current schema and result.",operation:{
            try b.confirmRead(review,userConfirmedExactReview:true)
        },complete:{[weak self] result in
            if case let .failure(error)=result {self?.showBridgeError(error)}
        })
    }}
    @objc private func stop() {
        bridge.requestStop();argumentsView.string="{}";updateConnectionControls()
    }
    @objc private func disconnect() {
        guard confirm("Disconnect this local session?","Close only the owned connection. This does not claim rollback of any remote effect.") else{return}
        let b=bridge
        worker("Closing owned connection.",operation:{try b.disconnect(userConfirmed:true)},complete:{[weak self] result in
            if case let .failure(error)=result {self?.showBridgeError(error)}
        })
    }
    private func showBridgeError(_ error:Error) {
        updateConnectionControls()
        // Known typed errors may be displayed; never print arbitrary adapter,
        // transport/server bodies, Keychain values, or private input.
        if let typed=error as? MCPManagerBridgeError {connectionStatus.stringValue=typed.localizedDescription}
        else if let typed=error as? MCPWireFailure {
            switch typed {
            case .uncertainEffect:connectionStatus.stringValue=MCPManagerBridgeError.uncertain.localizedDescription
            case .unsupportedVersion:connectionStatus.stringValue="Protocol version unsupported. No automatic downgrade."
            case .unauthorized:connectionStatus.stringValue="Authorization unavailable or rejected. Review current profile."
            case .redirect:connectionStatus.stringValue="Unexpected redirect refused; nothing followed."
            default:break
            }
        }
        else {connectionStatus.stringValue="Operation not completed. No automatic retry."}
    }
    private func confirmReview(_ title:String,text:String,action:String)->Bool {
        let a=NSAlert();a.messageText=title
        a.informativeText="Review the exact destination, scope and data. This is a one-time authorization."
        let view=NSTextView(frame:NSRect(x:0,y:0,width:540,height:260))
        view.string=text;view.isEditable=false;view.isRichText=false;view.font = .systemFont(ofSize:13)
        view.isVerticallyResizable=true;view.autoresizingMask=[.width];view.textContainer?.widthTracksTextView=true
        let scroll=NSScrollView(frame:NSRect(x:0,y:0,width:540,height:260));scroll.hasVerticalScroller=true
        scroll.borderType = .bezelBorder;scroll.documentView=view
        a.accessoryView=scroll
        a.addButton(withTitle:action);a.addButton(withTitle:"Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }
    private func confirm(_ title:String,_ text:String)->Bool {
        let a=NSAlert(); a.messageText=title; a.informativeText=text
        a.addButton(withTitle:"Confirm"); a.addButton(withTitle:"Cancel"); return a.runModal() == .alertFirstButtonReturn
    }
    private func perform(_ action:() throws -> Void) {
        do { try action() } catch { status.stringValue=error.localizedDescription }
    }
}
