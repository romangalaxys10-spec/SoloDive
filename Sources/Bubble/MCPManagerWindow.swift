import AppKit

// Production and offscreen tests use the same responsive native document.
private final class MCPFlippedDocument:NSView { override var isFlipped:Bool{true} }

final class MCPManagerLayout:NSView {
    enum Row {
        case text(NSTextField)
        case field(NSTextField,NSView)
        case actions([NSButton])
        case full(NSView,CGFloat)
    }
    let scroll=NSScrollView()
    let document:NSView=MCPFlippedDocument(frame:.zero)
    let rows:[Row]
    private(set) var actionRows=0
    override var isFlipped:Bool {true}
    init(rows:[Row]) {
        self.rows=rows;super.init(frame:.zero)
        scroll.hasVerticalScroller=true;scroll.hasHorizontalScroller=false
        scroll.autohidesScrollers=false;scroll.scrollerStyle = .legacy;scroll.documentView=document
        scroll.setAccessibilityLabel("MCP manager controls")
        addSubview(scroll)
        for row in rows {
            switch row {
            case .text(let l):document.addSubview(l)
            case .field(let l,let v):document.addSubview(l);document.addSubview(v)
            case .actions(let buttons):buttons.forEach{document.addSubview($0)}
            case .full(let v,_):document.addSubview(v)
            }
        }
    }
    required init?(coder:NSCoder){nil}
    override func resizeSubviews(withOldSize oldSize:NSSize){super.resizeSubviews(withOldSize:oldSize);needsLayout=true}
    override func layout(){super.layout();reflow()}
    func reflow() {
        scroll.frame=bounds
        let w=max(1,scroll.contentSize.width),margin:CGFloat=18,usable=max(1,w-2*margin)
        let paragraph=NSMutableParagraphStyle();paragraph.lineBreakMode = .byWordWrapping
        var y:CGFloat=18;actionRows=0
        func label(_ l:NSTextField,x:CGFloat,width:CGFloat,top:CGFloat)->CGFloat{
            let font=l.font ?? .systemFont(ofSize:13)
            let h=max(ceil(font.pointSize*1.4)+4,ceil((l.stringValue as NSString).boundingRect(
                with:NSSize(width:max(1,width-4),height:100_000),options:[.usesLineFragmentOrigin,.usesFontLeading],
                attributes:[.font:font,.paragraphStyle:paragraph]).height)+6)
            l.preferredMaxLayoutWidth=width
            l.frame=NSRect(x:x,y:top,width:width,height:h)
            return h
        }
        for row in rows {
            switch row {
            case .text(let l):
                y += label(l,x:margin,width:usable,top:y)+8
            case .field(let l,let v):
                l.isHidden=v.isHidden
                if v.isHidden {l.frame = .zero;v.frame = .zero;continue}
                // Never impose an intrinsic minimum for a long URL, path or menu item.
                // Keep the full value editable/selectable; visible single-line text can scroll.
                let side=usable>=590
                if side {
                    let h=label(l,x:margin,width:170,top:y)
                    v.frame=NSRect(x:margin+182,y:y,width:usable-182,height:max(28,h))
                    y += max(28,h)+8
                } else {
                    y += label(l,x:margin,width:usable,top:y)+2
                    v.frame=NSRect(x:margin,y:y,width:usable,height:28);y+=36
                }
            case .actions(let buttons):
                var x=margin,lineHeight:CGFloat=0
                if !buttons.isEmpty {actionRows+=1}
                for b in buttons {
                    let size=b.intrinsicContentSize
                    let bw=min(usable,max(82,ceil(size.width)+12)),bh=max(30,ceil(size.height)+4)
                    if x>margin && x+bw>margin+usable+0.1 {y+=lineHeight+6;x=margin;lineHeight=0;actionRows+=1}
                    b.frame=NSRect(x:x,y:y,width:bw,height:bh);x+=bw+8;lineHeight=max(lineHeight,bh)
                }
                y+=lineHeight+8
            case .full(let v,let h):
                v.frame=NSRect(x:margin,y:y,width:usable,height:h);y+=h+8
                if let box=v as? NSScrollView,let editor=box.documentView as? NSTextView {
                    let cw=max(1,box.contentSize.width)
                    editor.minSize=NSSize(width:0,height:h);editor.maxSize=NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
                    editor.frame.size.width=cw;editor.textContainer?.containerSize=NSSize(width:cw,height:CGFloat.greatestFiniteMagnitude)
                    if let manager=editor.layoutManager,let container=editor.textContainer {
                        manager.ensureLayout(for:container)
                        editor.frame.size.height=max(h,ceil(manager.usedRect(for:container).height+editor.textContainerInset.height*2+4))
                    }
                }
            }
        }
        // Frame-based document geometry avoids competing width constraints.
        let height=y+14
        if document.frame.size != NSSize(width:w,height:height) {document.frame.size=NSSize(width:w,height:height)}
    }
}

/// Native MCP profile editor and explicitly reviewed connection/read-only flow.
/// Configuration/enable/open never starts a transport. The worker bridge
/// requires an exact user-confirmed version/endpoint/file fingerprint review.
final class MCPManagerWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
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
    private weak var managerLayout:MCPManagerLayout?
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
        w.contentMinSize = NSSize(width:360,height:300)
        if let screen=w.screen ?? NSScreen.main {
            let visible=screen.visibleFrame
            w.setContentSize(NSSize(width:min(780,max(360,visible.width-36)),height:min(760,max(300,visible.height-70))))
        }
        w.center()
        super.init(window:w)
        w.delegate = self
        w.contentView=build()
    }
    required init?(coder:NSCoder) { nil }
    #if AGENT_TEST
    init(fixtureEditor:MCPConfigurationEditor) {
        editor=fixtureEditor;bridge=MCPManagerBridge(executionGate:SharedExecutionGate())
        canAuthorizeExecution={false};super.init(window:nil)
    }
    func fixtureContent(select:UUID?) -> MCPManagerLayout {
        let view=build();refresh(select:select);return view
    }
    func fixtureSetTransport(local:Bool) {
        transport.selectItem(at:local ? 1:0);changeTransport()
    }
    func fixtureEditEndpoint(_ text:String) {
        primaryField.stringValue=text
        controlTextDidChange(Notification(name:NSControl.textDidChangeNotification,object:primaryField))
    }
    #endif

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

    private func title(_ s:String) -> NSTextField {
        let f=NSTextField(wrappingLabelWithString:s);f.maximumNumberOfLines=0
        f.lineBreakMode = .byWordWrapping;return f
    }
    private func button(_ title:String,_ action:Selector) -> NSButton {
        let b=NSButton(title:title,target:self,action:action); b.bezelStyle = .rounded; b.setAccessibilityLabel(title);return b
    }
    private func configButton(_ title:String,_ action:Selector)->NSButton {
        let b=button(title,action);b.hasDestructiveAction=(action == #selector(deleteProfile) || action == #selector(removeKey));configButtons.append(b);return b
    }
    private func configure(_ b:NSButton,title:String,action:Selector) {
        b.title=title;b.target=self;b.action=action;b.bezelStyle = .rounded;b.setAccessibilityLabel(title)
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
        scroll.hasHorizontalScroller=false
        scroll.autohidesScrollers=false
        return scroll
    }
    private func fieldRow(_ name:String,_ field:NSView) -> MCPManagerLayout.Row {
        let label=title(name);label.font = .systemFont(ofSize:12,weight:.medium)
        label.textColor = .secondaryLabelColor;field.setAccessibilityLabel(name)
        return .field(label,field)
    }
    private func build() -> MCPManagerLayout {
        var rows:[MCPManagerLayout.Row]=[]
        func text(_ l:NSTextField){rows.append(.text(l))}
        func actions(_ buttons:[NSButton]){rows.append(.actions(buttons))}
        let header=title("MCP Servers"); header.font = .systemFont(ofSize:24,weight:.semibold); text(header)
        let intro=title("Configure local stdio or HTTPS servers. Enabling a configuration does not connect, launch or grant a tool permission.")
        text(intro)
        let scrollCue=title("↓ Scroll for connection & tools")
        scrollCue.font = .systemFont(ofSize:12,weight:.medium)
        scrollCue.textColor = .secondaryLabelColor
        text(scrollCue)
        profiles.target=self; profiles.action=#selector(selectProfile)
        rows.append(fieldRow("Saved profile",profiles))
        actions([configButton("+ New",#selector(newProfile)),configButton("Delete…",#selector(deleteProfile))])
        labelField.placeholderString="A short server name (no secrets)"
        rows.append(fieldRow("Name",labelField))
        transport.addItems(withTitles:["HTTPS endpoint","Local stdio"])
        transport.target=self; transport.action=#selector(changeTransport)
        rows.append(fieldRow("Transport",transport))
        primaryField.placeholderString="https://example.org/mcp"
        primaryField.delegate=self
        scriptField.placeholderString="Optional absolute nonsecret script path"
        rows.append(fieldRow("Exact URL / executable",primaryField))
        rows.append(fieldRow("Script (stdio only)",scriptField))
        requiresKey.target=self; requiresKey.action=#selector(changeTransport)
        requiresKey.setAccessibilityLabel("HTTPS requires credential")
        actions([requiresKey])
        text(transportNotice); transportNotice.textColor = .secondaryLabelColor
        scopeMenu.addItems(withTitles:MCPUserScopeMode.allCases.map(\.title))
        rows.append(fieldRow("Permission upper bound",scopeMenu))
        toolField.placeholderString="Exact tool names, comma-separated (unverified until tools/list)"
        rows.append(fieldRow("Tool allow-list",toolField))
        actions([configButton("Save profile",#selector(saveProfile)),
            configButton("Enable…",#selector(enableProfile)),configButton("Disable",#selector(disableProfile)),
            configButton("Review saved scope…",#selector(reviewTestPlan))])
        let keyHeader=title("Credential · macOS Keychain"); keyHeader.font = .systemFont(ofSize:14,weight:.semibold)
        text(keyHeader)
        keyField.placeholderString="Enter a new credential, never stored in the profile"
        rows.append(fieldRow("New credential",keyField))
        actions([configButton("Save to Keychain…",#selector(saveKey)),
            configButton("Remove key…",#selector(removeKey))])
        text(credentialNotice)
        credentialNotice.textColor = .secondaryLabelColor
        status.textColor = .secondaryLabelColor
        text(status)
        let connectionHeader=title("Connection & read-only tools");connectionHeader.font = .systemFont(ofSize:18,weight:.semibold)
        text(connectionHeader)
        let explanation=title("Test a saved, enabled profile only after a separate exact review. Tool list and call status below reflect observed protocol results; arbitrary mutations are unavailable.")
        text(explanation)
        protocolMenu.addItems(withTitles:["MCP 2026-07-28 · modern","MCP 2025-11-25 · legacy"])
        protocolMenu.setAccessibilityLabel("MCP protocol version")
        rows.append(fieldRow("Protocol version",protocolMenu))
        configure(connectButton,title:"Review Connect & Test…",action:#selector(reviewConnection))
        configure(disconnectButton,title:"Disconnect…",action:#selector(disconnect))
        configure(stopButton,title:"Stop",action:#selector(stop))
        actions([connectButton,disconnectButton,stopButton])
        connectionStatus.textColor = .secondaryLabelColor
        text(connectionStatus)
        toolsMenu.target=self;toolsMenu.action=#selector(selectTool)
        toolsMenu.setAccessibilityLabel("Observed MCP tool")
        rows.append(fieldRow("Observed tool",toolsMenu))
        let schemaLabel=title("Observed input schema (untrusted server data)")
        text(schemaLabel)
        schemaView.setAccessibilityLabel("Observed input schema, untrusted server data")
        let schemaBox=textBox(schemaView,height:90,editable:false)
        rows.append(.full(schemaBox,90))
        text(title("Exact JSON arguments · no passwords, keys or unreviewed private content"))
        argumentsView.string="{}"
        argumentsView.setAccessibilityLabel("Exact JSON tool arguments")
        let argsBox=textBox(argumentsView,height:95,editable:true)
        rows.append(.full(argsBox,95))
        configure(readButton,title:"Review Read-Only Call…",action:#selector(reviewRead))
        actions([readButton])
        text(title("Observed response · untrusted plain text"))
        resultView.setAccessibilityLabel("Observed untrusted tool response")
        let resultBox=textBox(resultView,height:125,editable:false)
        rows.append(.full(resultBox,125))
        let layout=MCPManagerLayout(rows:rows);managerLayout=layout
        updateConnectionControls()
        return layout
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
        scriptField.isHidden = remote
        scriptField.isEnabled = !remote
        refreshEndpointTooltip()
        requiresKey.isEnabled = remote
        transportNotice.stringValue=remote ?
            "Exact HTTPS URL only. No redirects, user information, query strings or fragments." :
            "Connection testing supports only an explicitly trusted self-contained native executable. Script/interpreter profiles can be saved but cannot connect in this preview. No shell, flags or inherited environment."
        managerLayout?.needsLayout=true
        let requires=remote && requiresKey.state == .on
        keyField.isEnabled = requires && selected?.keychainAccount != nil
        credentialNotice.stringValue=requires ?
            "Save the credential only after saving the exact HTTPS profile. Keychain values are never read back by this view." :
            "No credential reference for the current transport."
    }

    private func refreshEndpointTooltip() {
        // Only expose an already validated, saved endpoint in this local UI.
        // Never echo arbitrary unsaved text (which could contain a credential).
        guard let profile=selected else {primaryField.toolTip=nil;return}
        let saved:String
        switch profile.endpoint {
        case .https(let url,_):
            guard transport.indexOfSelectedItem==0 else {primaryField.toolTip=nil;return};saved=url
        case .stdio(let executable,_):
            guard transport.indexOfSelectedItem==1 else {primaryField.toolTip=nil;return};saved=executable
        }
        primaryField.toolTip=primaryField.stringValue==saved ? saved:nil
    }
    func controlTextDidChange(_ obj:Notification) {
        if (obj.object as? NSTextField) === primaryField {refreshEndpointTooltip()}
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
        // Never offer destructive or saved-profile actions for a blank new form.
        for b in configButtons {
            switch b.action {
            case #selector(newProfile),#selector(saveProfile):b.isEnabled=allowEdit
            case #selector(enableProfile):b.isEnabled=allowEdit && selected?.enabled==false
            case #selector(disableProfile):b.isEnabled=allowEdit && selected?.enabled==true
            case #selector(saveKey),#selector(removeKey):b.isEnabled=allowEdit && selected?.keychainAccount != nil
            default:b.isEnabled=allowEdit && selected != nil
            }
        }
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
        managerLayout?.needsLayout=true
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
        let width=min(540,max(280,(window?.screen?.visibleFrame.width ?? 540)-100))
        let view=NSTextView(frame:NSRect(x:0,y:0,width:width,height:260))
        view.string=text;view.isEditable=false;view.isRichText=false;view.font = .systemFont(ofSize:13)
        view.isVerticallyResizable=true;view.autoresizingMask=[.width];view.textContainer?.widthTracksTextView=true
        let scroll=NSScrollView(frame:NSRect(x:0,y:0,width:width,height:260));scroll.hasVerticalScroller=true
        scroll.borderType = .bezelBorder;scroll.documentView=view
        scroll.hasHorizontalScroller=false;scroll.autohidesScrollers=false
        let contentWidth=max(1,scroll.contentSize.width)
        view.frame.size.width=contentWidth
        view.textContainer?.containerSize=NSSize(width:contentWidth,height:CGFloat.greatestFiniteMagnitude)
        if let manager=view.layoutManager,let container=view.textContainer {
            manager.ensureLayout(for:container)
            view.frame.size.height=max(260,ceil(manager.usedRect(for:container).height+view.textContainerInset.height*2+4))
        }
        a.accessoryView=scroll
        a.addButton(withTitle:action);a.addButton(withTitle:"Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }
    private func confirm(_ title:String,_ text:String)->Bool {
        let a=NSAlert(); a.messageText=title; a.informativeText=text
        a.addButton(withTitle:"Confirm"); a.addButton(withTitle:"Cancel"); return a.runModal() == .alertFirstButtonReturn
    }
    private func perform(_ action:() throws -> Void) {
        defer {managerLayout?.needsLayout=true}
        do { try action() } catch { status.stringValue=error.localizedDescription }
    }
}
