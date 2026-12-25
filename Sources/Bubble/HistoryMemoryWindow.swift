import AppKit

/// Shared production/offscreen AppKit layout. Vertical document scroll with
/// responsive grouped fields and native button flow. No window or data IO.
enum HistoryMemoryLayout {
    struct Field {
        let label: NSTextField
        let control: NSView
        let maxWidth: CGFloat?
    }
    enum Row {
        case text(NSTextField, gap: CGFloat)
        case full(NSView, height: CGFloat, gap: CGFloat)
        case fields([Field])
        case fieldActions(Field,[NSButton])
        case actions([NSButton])
        case line(NSBox)
    }
    static func label(_ text:String, size:CGFloat=13, weight:NSFont.Weight = .regular,
                      color:NSColor = .labelColor)->NSTextField {
        let l=NSTextField(wrappingLabelWithString:text)
        l.font = .systemFont(ofSize:size,weight:weight)
        l.textColor=color;l.maximumNumberOfLines=0;l.lineBreakMode = .byWordWrapping
        l.setAccessibilityLabel(text)
        return l
    }
    static func field(_ name:String,control:NSView,help:String?=nil,maxWidth:CGFloat?=nil)->Field {
        control.setAccessibilityLabel(name)
        if let help {control.setAccessibilityHelp(help)}
        return Field(label:label(name,size:12,weight:.medium,color:.secondaryLabelColor),control:control,maxWidth:maxWidth)
    }
    static func heading(_ text:String)->NSTextField {
        let l=label(text,size:15,weight:.semibold)
        l.setAccessibilityRole(.staticText)
        return l
    }
    /// Keep human labels readable without leaking internal row identifiers.
    /// The menu remains in the same order as the private record snapshot.
    /// Duplicate labels receive an ordinal, not a UUID or evidence run ID.
    static func pickerTitles(_ labels:[String])->[String] {
        let totals=Dictionary(grouping:labels,by:{$0}).mapValues(\.count)
        var reserved=Set(labels),seen:[String:Int]=[:]
        return labels.map { label in
            guard totals[label,default:0]>1 else{return label}
            let ordinal=seen[label,default:0]+1;seen[label]=ordinal
            var title="\(label) · item \(ordinal)"
            var suffix=2
            while !reserved.insert(title).inserted {
                title="\(label) · item \(ordinal) (\(suffix))";suffix+=1
            }
            return title
        }
    }
    static func recordPickerTitles(_ records:[HistoryRecord])->[String] {
        let fmt=DateFormatter();fmt.dateStyle = .short;fmt.timeStyle = .short
        return pickerTitles(records.map{
            "\(fmt.string(from:$0.updatedAt)) · \($0.status.rawValue.capitalized) · \($0.title.isEmpty ? "Untitled task" : $0.title)"
        })
    }
    static func separator()->NSBox {let b=NSBox();b.boxType = .separator;return b}
    static func measured(_ field:NSTextField,width:CGFloat)->CGFloat{
        let w=max(1,width-4)
        let paragraph=NSMutableParagraphStyle()
        paragraph.lineBreakMode=field.lineBreakMode
        let bounds=(field.stringValue as NSString).boundingRect(with:CGSize(width:w,height:100_000),
            options:[.usesLineFragmentOrigin,.usesFontLeading],
            attributes:[.font:field.font ?? NSFont.systemFont(ofSize:13),.paragraphStyle:paragraph])
        return max(ceil((field.font?.pointSize ?? 13)*1.4)+4,ceil(bounds.height)+6)
    }
}

final class HistoryMemoryStatusField:NSTextField {
    var changed:(()->Void)?
    init(){
        super.init(frame:.zero)
        isEditable=false;isSelectable=true;isBordered=false;drawsBackground=false
        font = .systemFont(ofSize:12);textColor = .secondaryLabelColor
        maximumNumberOfLines=0;lineBreakMode = .byWordWrapping
        cell?.wraps=true;cell?.isScrollable=false;cell?.usesSingleLineMode=false
        setAccessibilityLabel("Current local status")
    }
    required init?(coder:NSCoder){nil}
    override var stringValue:String {didSet{changed?()}}
}

/// Scrollable document view, measured in points. Every child lies within the
/// current clip width; long action groups wrap instead of compressing labels.
/// No fixed minimum width on results/popups, and no horizontal scrolling.
final class HistoryMemoryDocumentView:NSView {
    let rows:[HistoryMemoryLayout.Row]
    override var isFlipped:Bool{true}
    private(set) var contentHeight:CGFloat=0
    private(set) var actionRows:Int=0
    init(rows:[HistoryMemoryLayout.Row]){
        self.rows=rows
        super.init(frame:.zero)
        for row in rows{
            switch row{
            case .text(let v,_):addSubview(v)
            case .full(let v,_,_):addSubview(v)
            case .fields(let fields):for f in fields{addSubview(f.label);addSubview(f.control)}
            case .fieldActions(let field,let actions):
                addSubview(field.label);addSubview(field.control);for a in actions{addSubview(a)}
            case .actions(let actions):for a in actions{addSubview(a)}
            case .line(let line):addSubview(line)
            }
        }
    }
    required init?(coder:NSCoder){nil}
    func reflow(width:CGFloat){
        let margin:CGFloat=18
        let total=max(1,width)
        let usable=max(1,total-margin*2)
        var y:CGFloat=12
        actionRows=0
        func placeLabel(_ label:NSTextField,x:CGFloat,width:CGFloat,y:CGFloat)->CGFloat{
            label.preferredMaxLayoutWidth=max(1,width)
            let h=HistoryMemoryLayout.measured(label,width:width)
            label.frame=NSRect(x:x,y:y,width:max(1,width),height:h)
            return h
        }
        func buttonSize(_ button:NSButton)->NSSize{
            let native=button.intrinsicContentSize
            return NSSize(width:min(usable,max(88,ceil(native.width)+12)),height:max(30,ceil(native.height)+4))
        }
        func placeActions(_ actions:[NSButton]){
            var x=margin,lineHeight:CGFloat=0
            if !actions.isEmpty{actionRows+=1}
            for a in actions{
                let size=buttonSize(a)
                if x>margin && x+size.width>margin+usable+0.1 {
                    y += lineHeight+6;x=margin;lineHeight=0;actionRows+=1
                }
                a.frame=NSRect(x:x,y:y,width:size.width,height:size.height)
                x+=size.width+8;lineHeight=max(lineHeight,size.height)
            }
            y += lineHeight+6
        }
        for row in rows{
            switch row{
            case .text(let label,let gap):
                y += placeLabel(label,x:margin,width:usable,y:y)+gap
            case .full(let view,let requestedHeight,let gap):
                let editor=(view as? NSScrollView)?.documentView as? NSTextView
                let height=editor?.isEditable == false && editor?.string.isEmpty == true ? min(86,requestedHeight) : requestedHeight
                view.frame=NSRect(x:margin,y:y,width:usable,height:height)
                if let scroll=view as? NSScrollView,let editor{
                    let cw=max(1,scroll.contentSize.width)
                    editor.minSize=NSSize(width:0,height:height);editor.maxSize=NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
                    editor.frame.size.width=cw;editor.textContainer?.containerSize=NSSize(width:cw,height:CGFloat.greatestFiniteMagnitude)
                    editor.textContainer?.widthTracksTextView=true
                    if let manager=editor.layoutManager,let container=editor.textContainer {
                        manager.ensureLayout(for:container)
                        editor.frame.size.height=max(height,ceil(manager.usedRect(for:container).height+editor.textContainerInset.height*2+4))
                    }
                }
                y += height+gap
            case .fields(let fields):
                let columns = usable>=360 && fields.count>=2 ? 2 : 1
                let gutter:CGFloat=12,colWidth=(usable-CGFloat(columns-1)*gutter)/CGFloat(columns)
                var index=0
                while index<fields.count{
                    let group=Array(fields[index..<min(index+columns,fields.count)])
                    let heights=group.map{HistoryMemoryLayout.measured($0.label,width:min(colWidth,$0.maxWidth ?? colWidth))}
                    let labelHeight=heights.max() ?? 20
                    for (column,field) in group.enumerated(){
                        let x=margin+CGFloat(column)*(colWidth+gutter)
                        let fieldWidth=min(colWidth,field.maxWidth ?? colWidth)
                        _=placeLabel(field.label,x:x,width:fieldWidth,y:y)
                        field.control.frame=NSRect(x:x,y:y+labelHeight+2,width:fieldWidth,height:28)
                    }
                    y += labelHeight+2+28+6;index+=columns
                }
            case .fieldActions(let field,let actions):
                let sizes=actions.map(buttonSize)
                let actionWidth=sizes.reduce(CGFloat(0)){$0+$1.width}+CGFloat(actions.count)*8
                let available=usable-actionWidth
                let inline=available>=220
                let fieldWidth=inline ? available : usable
                let labelHeight=placeLabel(field.label,x:margin,width:fieldWidth,y:y)
                let controlY=y+labelHeight+2
                let controlHeight=max(28,sizes.map(\.height).max() ?? 28)
                field.control.frame=NSRect(x:margin,y:controlY+(controlHeight-28)/2,width:fieldWidth,height:28)
                if inline {
                    actionRows+=1
                    var x=margin+fieldWidth+8
                    for (a,size) in zip(actions,sizes) {
                        a.frame=NSRect(x:x,y:controlY+(controlHeight-size.height)/2,width:size.width,height:size.height)
                        x+=size.width+8
                    }
                    y=controlY+controlHeight+6
                } else {
                    y=controlY+controlHeight+6
                    placeActions(actions)
                }
            case .actions(let actions):
                placeActions(actions)
            case .line(let line):
                line.frame=NSRect(x:margin,y:y+2,width:usable,height:1);y+=10
            }
        }
        contentHeight=y+10
        if frame.width != total || frame.height != contentHeight{
            setFrameSize(NSSize(width:total,height:contentHeight))
        }
    }
}

/// Own scroll document plus a pinned, wrapping status region. Even lengthy
/// status text scrolls independently rather than pushing action buttons
/// outside the window or clipping a consent-relevant message.
final class HistoryMemoryRootView:NSView {
    let scroller=NSScrollView()
    let document:HistoryMemoryDocumentView
    let statusScroller=NSScrollView()
    let status:HistoryMemoryStatusField
    let statusHeader=HistoryMemoryLayout.label("Local status",size:11,weight:.semibold,color:.secondaryLabelColor)
    private let rule=HistoryMemoryLayout.separator()
    private var statusNeedsTop=true
    override var isFlipped:Bool{true}
    init(rows:[HistoryMemoryLayout.Row],status:HistoryMemoryStatusField){
        self.status=status;document=HistoryMemoryDocumentView(rows:rows)
        super.init(frame:.zero)
        scroller.hasVerticalScroller=true;scroller.autohidesScrollers=false
        scroller.hasHorizontalScroller=false;scroller.borderType = .noBorder;scroller.drawsBackground=false
        scroller.setAccessibilityLabel("History and memory controls")
        scroller.documentView=document
        statusScroller.hasVerticalScroller=true;statusScroller.autohidesScrollers=true
        statusScroller.hasHorizontalScroller=false;statusScroller.borderType = .noBorder;statusScroller.drawsBackground=false
        statusScroller.setAccessibilityLabel("Local status, scroll if needed")
        statusScroller.documentView=status
        addSubview(scroller);addSubview(rule);addSubview(statusHeader);addSubview(statusScroller)
        status.changed={[weak self] in self?.statusNeedsTop=true;self?.needsLayout=true}
    }
    required init?(coder:NSCoder){nil}
    override func resizeSubviews(withOldSize oldSize:NSSize){super.resizeSubviews(withOldSize:oldSize);needsLayout=true}
    override func layout(){super.layout();reflow()}
    func reflow(){
        let w=max(1,bounds.width),h=max(1,bounds.height)
        let statusWidth=max(1,w-36)
        let textHeight=HistoryMemoryLayout.measured(status,width:statusWidth)
        let statusHeight=max(18,min(textHeight,max(18,min(90,h*0.26))))
        let footerHeight=statusHeight+42
        let docHeight=max(1,h-footerHeight)
        scroller.frame=NSRect(x:0,y:0,width:w,height:docHeight)
        document.reflow(width:max(1,scroller.contentSize.width))
        // Overlay scrollbars can be hidden by the system when idle. A
        // persistent cue indicates more controls without saying they are
        // always below the current scroll position.
        let footerLabel=document.contentHeight>scroller.contentSize.height+1
            ? "Local status · Scroll for more controls" : "Local status"
        statusHeader.stringValue=footerLabel
        statusHeader.setAccessibilityLabel(footerLabel)
        scroller.reflectScrolledClipView(scroller.contentView)
        rule.frame=NSRect(x:18,y:docHeight+3,width:statusWidth,height:1)
        statusHeader.frame=NSRect(x:18,y:docHeight+10,width:statusWidth,height:16)
        statusScroller.frame=NSRect(x:18,y:docHeight+27,width:statusWidth,height:statusHeight)
        let cw=max(1,statusScroller.contentSize.width)
        status.preferredMaxLayoutWidth=cw
        status.frame=NSRect(x:0,y:0,width:cw,height:HistoryMemoryLayout.measured(status,width:cw))
        if statusNeedsTop {
            let top=status.isFlipped ? CGFloat(0) : max(0,status.frame.height-statusScroller.contentSize.height)
            statusScroller.contentView.scroll(to:NSPoint(x:0,y:top))
            statusScroller.reflectScrolledClipView(statusScroller.contentView)
            statusNeedsTop=false
        }
    }
}

/// Native, selectable, noneditable scroll preview used by explicit modal
/// review/approval dialogs. Long exact text doesn't push action buttons offscreen.
func historyReviewPreview(_ text:String,width:CGFloat,height:CGFloat=190,label:String)->NSScrollView{
    let scroll=NSScrollView(frame:NSRect(x:0,y:0,width:width,height:height))
    scroll.hasVerticalScroller=true;scroll.autohidesScrollers=true;scroll.hasHorizontalScroller=false
    scroll.borderType = .bezelBorder;scroll.setAccessibilityLabel(label)
    let view=NSTextView(frame:NSRect(x:0,y:0,width:scroll.contentSize.width,height:height))
    view.isRichText=false;view.isEditable=false;view.isSelectable=true
    view.font = .systemFont(ofSize:13);view.string=text
    view.isVerticallyResizable=true;view.isHorizontallyResizable=false
    view.textContainer?.widthTracksTextView=true;view.autoresizingMask=[.width]
    view.minSize=NSSize(width:0,height:height);view.maxSize=NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
    view.textContainerInset=NSSize(width:6,height:6)
    view.textContainer?.containerSize=NSSize(width:scroll.contentSize.width,height:CGFloat.greatestFiniteMagnitude)
    if let manager=view.layoutManager,let container=view.textContainer {
        manager.ensureLayout(for:container)
        view.frame.size.height=max(height,ceil(manager.usedRect(for:container).height+view.textContainerInset.height*2+4))
    }
    view.setAccessibilityLabel(label);scroll.documentView=view
    return scroll
}

struct HistoryMemoryControls {
    let project:NSTextField
    let session:NSTextField
    let query:NSSearchField
    let filter:NSPopUpButton
    let items:NSPopUpButton
    let titleField:NSTextField
    let notes:NSTextView
    let message:HistoryMemoryStatusField
    let optIn:NSButton
    let retention:NSPopUpButton
    static func empty()->Self {
        Self(project:NSTextField(string:""),session:NSTextField(string:""),query:NSSearchField(string:""),
            filter:NSPopUpButton(),items:NSPopUpButton(),titleField:NSTextField(string:""),notes:NSTextView(),
            message:HistoryMemoryStatusField(),optIn:NSButton(checkboxWithTitle:"Collect local status metadata for this scope",target:nil,action:nil),
            retention:NSPopUpButton())
    }
}

/// Native window; no task transport, no click automation, no hidden capture.
final class HistoryMemoryWindowController: NSWindowController {
    enum Mode { case history, memory }
    private let history: HistoryMemoryStore
    private let learningDirectory: URL
    private let onSelection: (HistoryMemoryScope?) -> Void
    private var project = NSTextField(string: "")
    private var session = NSTextField(string: "")
    private var query = NSSearchField(string: "")
    private var filter = NSPopUpButton()
    private var items = NSPopUpButton()
    private var titleField = NSTextField(string: "")
    private var notes = NSTextView()
    private var message = HistoryMemoryStatusField()
    private var optIn = NSButton(checkboxWithTitle: "Collect local status metadata for this scope", target: nil, action: nil)
    private var retention = NSPopUpButton()
    private var selectedScope: HistoryMemoryScope?
    private var rows: [HistoryRecord] = []
    private var lessonRows: [Lesson] = []
    private var review: ScopedLearningReview?
    private var mode: Mode = .history

    init(history: HistoryMemoryStore, learningDirectory: URL,
         onSelection: @escaping (HistoryMemoryScope?) -> Void) {
        self.history = history
        self.learningDirectory = learningDirectory
        self.onSelection = onSelection
        let available = NSScreen.main?.visibleFrame.size ?? NSSize(width: 680, height: 580)
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: min(680,max(420,available.width-50)),
            height: min(650,max(350,available.height-70))),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        win.title = "SoloDive · Local history & memory"
        win.contentMinSize = NSSize(width: 420, height: 330)
        win.center()
        super.init(window: win)
    }
    required init?(coder: NSCoder) { nil }

    func open(_ mode: Mode, scope: HistoryMemoryScope?) {
        self.mode = mode
        // Rebuild controls and constraints rather than reparenting a view whose
        // previous layout may still reference an old stack.
        project = NSTextField(string: scope?.project ?? "")
        session = NSTextField(string: scope?.session ?? "")
        query = NSSearchField(string: "")
        filter = NSPopUpButton()
        items = NSPopUpButton()
        titleField = NSTextField(string: "")
        notes = NSTextView()
        message = HistoryMemoryStatusField()
        optIn = NSButton(checkboxWithTitle: "Collect local status metadata for this scope", target: nil, action: nil)
        retention = NSPopUpButton()
        window?.title = mode == .history ? "SoloDive · Task History" : "SoloDive · Memory Manager"
        build()
        loadScope()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    private func build() {
        let controls=HistoryMemoryControls(project:project,session:session,query:query,filter:filter,items:items,
            titleField:titleField,notes:notes,message:message,optIn:optIn,retention:retention)
        window?.contentView=Self.makeContent(mode:mode,controls:controls,retentionDays:history.retentionDays,actionTarget:self)
    }

    /// Shared actual content factory. Tests use synthetic controls and nil
    /// action target; no NSWindow, store, modal or capture is invoked.
    static func makeContent(mode:Mode,controls:HistoryMemoryControls,retentionDays:Int,actionTarget:AnyObject?)->HistoryMemoryRootView {
        let project=controls.project,session=controls.session,query=controls.query,filter=controls.filter
        let items=controls.items,titleField=controls.titleField,notes=controls.notes,message=controls.message
        let optIn=controls.optIn,retention=controls.retention
        func button(_ title:String,_ action:Selector,help:String?=nil,destructive:Bool=false)->NSButton {
            let b=NSButton(title:title,target:actionTarget,action:action)
            b.bezelStyle = .rounded
            b.setAccessibilityLabel(title)
            if let help { b.toolTip=help;b.setAccessibilityHelp(help) }
            if destructive { b.hasDestructiveAction=true; b.contentTintColor = .systemRed }
            return b
        }
        typealias L=HistoryMemoryLayout
        var layout:[L.Row]=[]
        let header=L.label(mode == .history ? "Task History" : "Memory Manager",size:20,weight:.semibold)
        header.setAccessibilityRole(.staticText)
        layout.append(.text(header,gap:4))
        layout.append(.text(L.label(mode == .history
            ? "Local records. No automatic replay or raw history import."
            : "Local learning. Approval enables preview only.",
            size:12,color:.secondaryLabelColor),gap:8))
        layout.append(.text(L.heading("Scope"),gap:3))
        layout.append(.text(L.label(mode == .history
            ? "Open scope only browses. Collect enables capture; Use scope selects future tasks."
            : "Open scope to browse existing lessons. Enable local memory to store new corrections.",
            size:12,color:.secondaryLabelColor),gap:4))
        project.placeholderString="Project identifier";session.placeholderString="Session identifier"
        layout.append(.fields([L.field("Project identifier",control:project),L.field("Session identifier",control:session)]))
        let openScopeButton=button("Open scope",#selector(loadScope),help:"Browse only the exact project and session. This does not enable collection.")
        optIn.target=actionTarget;optIn.action=#selector(changeOptIn)
        optIn.setAccessibilityLabel("Collect local status metadata for this scope")
        optIn.setAccessibilityHelp("Opt-in status collection for the exact opened scope.")
        retention.removeAllItems();retention.addItems(withTitles:["7 days","30 days","90 days"])
        retention.selectItem(at:[7,30,90].firstIndex(of:retentionDays) ?? 1)
        retention.target=actionTarget;retention.action=#selector(changeRetention)
        if mode == .history {
            layout.append(.actions([openScopeButton,optIn,button("Use scope for new history",#selector(useScope),help:"Select this exact enabled scope for future task history.")]))
        }else{
            layout.append(.actions([openScopeButton,button("Enable local memory",#selector(enableMemory),help:"Create local learning storage for this exact scope after confirmation.")]))
        }
        layout.append(.line(L.separator()))
        layout.append(.text(L.heading(mode == .history ? "Find records" : "Find candidates"),gap:5))
        query.placeholderString="Search local records";query.target=actionTarget;query.action=#selector(refresh)
        query.sendsSearchStringImmediately=true
        filter.removeAllItems();filter.addItems(withTitles:["All"] +
            (mode == .history ? HistoryStatus.allCases.map(\.rawValue) : LessonStatus.allCases.map(\.rawValue)))
        filter.target=actionTarget;filter.action=#selector(refresh)
        layout.append(.fields([L.field("Search",control:query),L.field("Status filter",control:filter,maxWidth:230)]))
        items.target=actionTarget;items.action=#selector(chooseRow)
        items.cell?.lineBreakMode = .byTruncatingTail
        // Keep Refresh alongside the matching-item picker. Standard windows
        // recover a full row above the editor; narrow widths wrap naturally.
        let matching=L.field(mode == .history ? "Matching records — choose one" : "Matching lessons — choose one",control:items,
            help:"Open this picker to browse matching items. Duplicate labels have numbered entries; selection stays bound to the private record.")
        layout.append(.fieldActions(matching,[button("Refresh",#selector(refresh))]))
        items.setAccessibilityLabel(mode == .history ? "Matching records" : "Matching lessons")
        layout.append(.line(L.separator()))
        layout.append(.text(L.heading(mode == .history ? "Review note" : "Review candidate"),gap:5))
        titleField.placeholderString=mode == .history ? "User-reviewed title (optional)" : "Selected suggested lesson"
        titleField.isEditable=mode == .history
        let title=L.field(mode == .history ? "Reviewed title (optional)" : "Candidate title",control:titleField)
        let noteActions = mode == .history
            ? [button("Save reviewed note",#selector(saveNote),help:"Save edits in the title and note below; no task starts."),
               button("Copy note",#selector(copyNote),help:"Copy the selected saved note; no task starts.")]
            : [button("Edit as candidate",#selector(saveNote),help:"Save the edited lesson as a new candidate; not an approval.")]
        layout.append(.fieldActions(title,noteActions))
        let scroll=NSScrollView()
        notes.isRichText=false;notes.isAutomaticQuoteSubstitutionEnabled=false;notes.isAutomaticTextReplacementEnabled=false
        notes.isVerticallyResizable=true;notes.isHorizontallyResizable=false
        notes.font = .systemFont(ofSize:13);notes.textContainer?.widthTracksTextView=true;notes.autoresizingMask=[.width]
        notes.textContainerInset=NSSize(width:6,height:6)
        notes.setAccessibilityLabel(mode == .history ? "User-reviewed note text" : "Candidate lesson text")
        scroll.hasVerticalScroller=true;scroll.hasHorizontalScroller=false;scroll.borderType = .bezelBorder
        scroll.setAccessibilityLabel(mode == .history ? "Reviewed note editor" : "Candidate editor")
        scroll.documentView=notes
        layout.append(.text(L.label(mode == .history ? "Edit note below, then Save reviewed note." : "Edit below, then Edit as candidate to save a new version.",size:12,weight:.medium,color:.secondaryLabelColor),gap:4))
        layout.append(.full(scroll,height:185,gap:10))
        if mode == .history {
            layout.append(.text(L.heading("Review-only drafts"),gap:4))
            layout.append(.text(L.label("Copy a draft, then revalidate the target and submit a new task yourself.",size:12,color:.secondaryLabelColor),gap:5))
            layout.append(.actions([button("Continue…",#selector(continueDraft)),button("Redo…",#selector(redoDraft)),button("Suggest learning…",#selector(suggestLearning))]))
        }else{
            layout.append(.actions([button("Evaluate & review…",#selector(evaluateLesson)),button("Preview recall…",#selector(previewRecall))]))
            layout.append(.text(L.label("Evaluation measures synthetic recommendations only. Approval permits local preview, never automatic actions.",size:12,color:.secondaryLabelColor),gap:6))
            layout.append(.actions([button("Reject candidate",#selector(rejectLesson),destructive:true),button("Undo…",#selector(rollbackLesson))]))
        }
        layout.append(.line(L.separator()))
        layout.append(.text(L.heading("Local data"),gap:5))
        if mode == .history {
            layout.append(.fields([L.field("Local history retention",control:retention,help:"Retention setting for the local history store.",maxWidth:210)]))
        }
        layout.append(.actions([
            button(mode == .history ? "Delete record…" : "Delete lesson…",#selector(deleteItem),destructive:true),
            button("Clear scope…",#selector(clearScope),destructive:true),button("Export…",#selector(exportScope))]))
        return HistoryMemoryRootView(rows:layout,status:message)
    }

    /// Native empty-state affordances. These only disable controls that would
    /// otherwise report missing scope/item; every action keeps its existing guards.
    static func presentAvailability(root:HistoryMemoryRootView,controls:HistoryMemoryControls,mode:Mode,
                                    validScope:Bool,hasRows:Bool,captureEnabled:Bool,memoryEnabled:Bool) {
        let hasItem=validScope && hasRows
        controls.optIn.isEnabled=validScope
        controls.query.isEnabled=validScope
        controls.filter.isEnabled=validScope
        controls.items.isEnabled=hasItem
        controls.titleField.isEnabled=hasItem
        controls.notes.isEditable=hasItem
        if !hasRows && controls.items.numberOfItems == 0 {
            controls.items.addItem(withTitle:validScope ? "No matching items" : "Open a project and session first")
        }
        for b in root.document.subviews.compactMap({$0 as? NSButton}) where !(b is NSPopUpButton) && b !== controls.optIn {
            guard let action=b.action else { continue }
            switch action {
            case #selector(loadScope): b.isEnabled=true
            case #selector(useScope): b.isEnabled=validScope && captureEnabled
            case #selector(enableMemory): b.isEnabled=validScope && !memoryEnabled
            case #selector(refresh): b.isEnabled=validScope
            case #selector(previewRecall), #selector(clearScope), #selector(exportScope):
                b.isEnabled=validScope && (mode == .history || memoryEnabled)
            default: b.isEnabled=hasItem
            }
        }
        root.needsLayout=true
        root.reflow()
    }

    private func updateAvailability() {
        guard let root=window?.contentView as? HistoryMemoryRootView else {return}
        let controls=HistoryMemoryControls(project:project,session:session,query:query,filter:filter,items:items,
            titleField:titleField,notes:notes,message:message,optIn:optIn,retention:retention)
        let scope=try? scopeOrThrow()
        Self.presentAvailability(root:root,controls:controls,mode:mode,validScope:scope != nil,
            hasRows:mode == .history ? !rows.isEmpty : !lessonRows.isEmpty,
            captureEnabled:scope.map{history.enabled($0)} ?? false,memoryEnabled:review != nil)
    }

    private var modalWidth:CGFloat {min(440,max(280,(window?.contentView?.bounds.width ?? 440)-70))}

    @objc private func loadScope() {
        selectedScope = HistoryMemoryScope(project: project.stringValue, session: session.stringValue)
        review = nil
        if let selectedScope {
            optIn.state = history.enabled(selectedScope) ? .on : .off
            if mode == .memory { openExistingMemory(scope: selectedScope) }
        } else { optIn.state = .off }
        refresh()
    }

    private func scopeOrThrow() throws -> HistoryMemoryScope {
        guard let scope = selectedScope,
            scope.project == project.stringValue, scope.session == session.stringValue
        else { throw HistoryMemoryError.invalid }
        return scope
    }
    private func scopeDirectory(_ scope: HistoryMemoryScope) -> URL {
        learningDirectory.appendingPathComponent(scope.project, isDirectory: true)
            .appendingPathComponent(scope.session, isDirectory: true)
    }
    private func safeDirectoryPath(scope: HistoryMemoryScope) -> Bool {
        let fm = FileManager.default
        for location in [learningDirectory, learningDirectory.appendingPathComponent(scope.project),
                         scopeDirectory(scope)] where fm.fileExists(atPath: location.path) {
            guard let vals = try? location.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
                  vals.isSymbolicLink == false, vals.isDirectory == true else { return false }
        }
        return true
    }
    private func openExistingMemory(scope: HistoryMemoryScope) {
        let directory = scopeDirectory(scope)
        guard safeDirectoryPath(scope: scope),
              FileManager.default.fileExists(atPath: directory.appendingPathComponent(LearningStore.dbFileName).path),
              (try? directory.appendingPathComponent(LearningStore.dbFileName).resourceValues(
                forKeys: [.isSymbolicLinkKey, .isRegularFileKey]))?.isSymbolicLink == false
        else { return }
        let store = LearningStore(directory: directory)
        if store.usesFile && store.isOpen { review = ScopedLearningReview(store: store, scope: scope) }
    }

    @objc private func changeOptIn() { perform {
        let scope = try scopeOrThrow()
        try history.setEnabled(optIn.state == .on, scope: scope)
        // Scope activation is explicit; merely browsing history never changes capture.
        onSelection(optIn.state == .on ? scope : nil)
        refresh()
    } }
    @objc private func useScope() { perform {
        let scope = try scopeOrThrow()
        guard history.enabled(scope) else { throw HistoryMemoryError.disabled }
        onSelection(scope)
        message.stringValue = "Selected this exact scope for new task history."
    } }
    @objc private func changeRetention() { perform {
        guard [7, 30, 90].indices.contains(retention.indexOfSelectedItem) else { return }
        try history.setRetention(days: [7, 30, 90][retention.indexOfSelectedItem]); refresh()
    } }
    @objc private func enableMemory() { perform {
        let scope = try scopeOrThrow()
        guard confirm("Enable local learning storage?", "Only explicit user-reviewed corrections are saved. Nothing will execute automatically.")
        else { return }
        let dir = scopeDirectory(scope)
        guard safeDirectoryPath(scope: scope) else { throw HistoryMemoryError.unavailable }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let store = LearningStore(directory: dir)
        guard store.usesFile, store.isOpen else { throw HistoryMemoryError.unavailable }
        review = ScopedLearningReview(store: store, scope: scope)
        refresh()
    } }
    @objc private func refresh() {
        rows = []; lessonRows = []; items.removeAllItems(); titleField.stringValue = ""; notes.string = ""
        defer { updateAvailability() }
        guard let scope = try? scopeOrThrow() else { message.stringValue = "Enter an exact project and session, then Open scope."; return }
        if mode == .history {
            rows = history.records(scope: scope, query: query.stringValue,
                status: (filter.selectedItem?.title).flatMap(HistoryStatus.init(rawValue:)))
            items.addItems(withTitles: HistoryMemoryLayout.recordPickerTitles(rows))
            message.stringValue = "\(rows.count) records · " + (history.enabled(scope) ? "capture enabled for this scope; Use scope selects it for future tasks" : "capture off")
        } else {
            let q = query.stringValue
            let selected = filter.selectedItem?.title ?? "All"
            lessonRows = review?.lessons.filter {
                (selected == "All" || $0.status.rawValue == selected) &&
                    (q.isEmpty || ($0.title + " " + $0.body).localizedCaseInsensitiveContains(q))
            } ?? []
            items.addItems(withTitles: HistoryMemoryLayout.pickerTitles(lessonRows.map {
                "\($0.status.rawValue.capitalized) · Version \($0.version) · \($0.title.isEmpty ? "Untitled lesson" : $0.title)"
            }))
            message.stringValue = review == nil ? "No memory store enabled for this scope." :
                "\(lessonRows.count) lessons · evaluate exact candidate, approve explicitly, preview only."
        }
        if items.numberOfItems > 0 { items.selectItem(at: 0); chooseRow() }
    }
    @objc private func chooseRow() {
        let i = items.indexOfSelectedItem
        if mode == .history, rows.indices.contains(i) {
            titleField.stringValue = rows[i].title
            notes.string = rows[i].result
        } else if mode == .memory, lessonRows.indices.contains(i) {
            let l = lessonRows[i]
            titleField.stringValue = l.title
            notes.string = l.body
            let evidence = review?.proof(id:l.id)
            let score = evidence.map { "Synthetic recommendation accuracy \($0.afterCorrect)/\($0.rows.count); not actual action success." } ?? "No validated review proof."
            message.stringValue = "\(l.status.rawValue.capitalized) · Version \(l.version). " + score
        }
    }
    private func record() throws -> HistoryRecord {
        let scope = try scopeOrThrow()
        guard rows.indices.contains(items.indexOfSelectedItem) else { throw HistoryMemoryError.missing }
        let row = rows[items.indexOfSelectedItem]
        guard row.scope == scope, history.records(scope: scope).contains(where: { $0.id == row.id })
        else { throw HistoryMemoryError.missing }
        return row
    }
    private func lessonID() throws -> String {
        let scope = try scopeOrThrow()
        guard review?.scope == scope, lessonRows.indices.contains(items.indexOfSelectedItem)
        else { throw HistoryMemoryError.missing }
        return lessonRows[items.indexOfSelectedItem].id
    }
    @objc private func saveNote() { perform {
        if mode == .history {
            let r = try record()
            try history.edit(id: r.id, scope: r.scope, title: titleField.stringValue, result: notes.string)
        } else {
            let id = try lessonID()
            try review?.revise(id: id, body: notes.string)
        }
        refresh()
    } }
    @objc private func copyNote() { perform {
        let r = try record()
        let text = [r.title, r.result].filter { !$0.isEmpty }.joined(separator: "\n")
        guard !text.isEmpty else { throw HistoryMemoryError.missing }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        message.stringValue = "Copied reviewed note; no task started."
    } }
    @objc private func continueDraft() { showDraft(.continuing) }
    @objc private func redoDraft() { showDraft(.redo) }
    private func showDraft(_ mode: HistoryDraftMode) { perform {
        let r = try record()
        let draft = try history.draft(id: r.id, scope: r.scope, mode: mode)
        let alert = NSAlert()
        alert.messageText = "\(mode.rawValue) — review only"
        alert.informativeText = "Review this exact local draft. Copying does not start a task."
        alert.accessoryView = historyReviewPreview(draft.preview,width:modalWidth,label:"Exact review-only draft")
        alert.addButton(withTitle: "Copy draft"); alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(draft.preview, forType: .string)
            message.stringValue = "Review draft copied. Revalidate the exact target and submit a new request yourself."
        }
    } }
    @objc private func suggestLearning() { perform {
        let r = try record()
        openExistingMemory(scope: r.scope)
        guard let review else { message.stringValue = "Enable local memory for this scope in Memory Manager first."; return }
        let alert = NSAlert()
        alert.messageText = "Record an explicit correction"
        alert.informativeText = "Only continue if you reviewed this task's outcome. Do not enter credentials. A suggestion cannot execute."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: modalWidth, height: 26))
        field.placeholderString = "e.g. Draft only; never Send."
        field.setAccessibilityLabel("Explicit correction, no credentials")
        alert.accessoryView = field
        alert.addButton(withTitle: "Create suggestion"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        _ = try review.suggest(record: r, correction: field.stringValue)
        message.stringValue = "Suggestion saved for review in Memory Manager. Not approved for use."
    } }
    @objc private func evaluateLesson() { perform {
        let id = try lessonID()
        guard let review, lessonRows.indices.contains(items.indexOfSelectedItem) else { throw CandidateReviewError.missing }
        let selected = lessonRows[items.indexOfSelectedItem]
        guard notes.string == selected.body, review.lessons.contains(selected) else {
            message.stringValue = "Save edits as a new candidate before evaluating."; return
        }
        let report = try review.evaluate(id:id)
        let a=NSAlert()
        a.messageText = report.passed ? "Candidate passed synthetic review" : "Candidate not eligible for promotion"
        a.informativeText = "Review the exact synthetic result. Approval permits preview only."
        let reportText = """
        \(selected.title) · version \(selected.version)
        Exact digest \(report.digest.prefix(16))… · \(report.suite)
        \(report.reason ?? report.rule?.recommendation ?? "Unsupported.")
        Baseline correct: \(report.beforeCorrect)/\(report.rows.count)
        Candidate correct: \(report.afterCorrect)/\(report.rows.count)
        Unsafe recommendations: \(report.unsafeSuggestions) · regressions: \(report.regressions)
        This measures deterministic recommendations on offline fixtures only. No real task was executed. Approval permits local preview, never automatic actions or context injection.
        """
        a.accessoryView=historyReviewPreview(reportText,width:modalWidth,height:220,label:"Exact synthetic evaluation report")
        if report.passed {
            a.addButton(withTitle:"Approve for preview"); a.addButton(withTitle:"Cancel")
            if a.runModal() == .alertFirstButtonReturn {
                _=try review.promote(id:id,report:report,userConfirmed:true)
                refresh()
                message.stringValue="Evaluated exact version approved for local preview only."
            }
        } else {
            a.addButton(withTitle:"Close"); _=a.runModal()
            message.stringValue="Candidate remains quarantined. Unsupported or no verified improvement."
        }
    } }
    @objc private func previewRecall() { perform {
        let scope=try scopeOrThrow()
        guard let review, review.scope==scope else { throw CandidateReviewError.missing }
        let a=NSAlert(); a.messageText="Preview approved local recall"
        a.informativeText="Exact current project/session only. Enter the app bundle identifier and a relevant query. Nothing will be injected or executed."
        let app=NSTextField(frame:NSRect(x:0,y:0,width:modalWidth,height:24)); app.placeholderString="Exact app bundle ID"
        app.setAccessibilityLabel("Exact app bundle identifier")
        let query=NSTextField(frame:NSRect(x:0,y:0,width:modalWidth,height:24)); query.placeholderString="Relevant query (no credentials)"
        query.setAccessibilityLabel("Relevant query, no credentials")
        let fields=NSStackView(views:[app,query]); fields.orientation = .vertical; fields.spacing=8
        fields.frame=NSRect(x:0,y:0,width:modalWidth,height:56)
        a.accessoryView=fields
        a.addButton(withTitle:"Preview"); a.addButton(withTitle:"Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let rows=review.preview(appBundleID:app.stringValue,query:query.stringValue)
        let result=NSAlert(); result.messageText="Approved scoped suggestions · preview only"
        result.informativeText="Local preview only; nothing will be injected or executed."
        let recallText=rows.isEmpty ? "No exact scoped, relevant and evaluated lesson." : rows.map {
            "\($0.title) · v\($0.version) · synthetic \($0.correct)/\($0.total)\n\($0.recommendation)"
        }.joined(separator:"\n\n")
        result.accessoryView=historyReviewPreview(recallText,width:modalWidth,label:"Exact approved recall preview")
        result.addButton(withTitle:"Close"); _=result.runModal()
    } }
    @objc private func rejectLesson() { perform { try review?.reject(id: lessonID()); refresh() } }
    @objc private func rollbackLesson() { perform {
        let id=try lessonID()
        guard confirm("Undo selected lesson?", "Restore only a previously evaluated version, or roll this one back. No task will execute.") else { return }
        try review?.rollback(id:id); refresh()
    } }
    @objc private func deleteItem() { perform {
        guard confirm("Delete selected record?", "This removes it from the local store; prior copies are unaffected.") else { return }
        if mode == .history { let r = try record(); try history.delete(id: r.id, scope: r.scope) }
        else { try review?.delete(id: lessonID()) }
        refresh()
    } }
    @objc private func clearScope() { perform {
        let scope = try scopeOrThrow()
        guard confirm("Clear this exact scope?", "Other scopes are unaffected. This cannot be undone.") else { return }
        if mode == .history { try history.clear(scope: scope) }
        else { review?.clear() }
        refresh()
    } }
    @objc private func exportScope() { perform {
        let scope = try scopeOrThrow()
        let data: Data
        if mode == .history { data = try history.export(scope: scope) }
        else { guard let review else { throw HistoryMemoryError.missing }; data = try review.export() }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = mode == .history ? "solodive-history.json" : "solodive-memory.json"
        panel.message = "Choose a private destination for the selected scope's local records."
        if panel.runModal() == .OK, let url = panel.url { try data.write(to: url, options: .atomic) }
    } }
    private func confirm(_ title: String, _ desc: String) -> Bool {
        let a = NSAlert(); a.messageText = title; a.informativeText = desc
        a.addButton(withTitle: "Confirm"); a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }
    private func perform(_ action: () throws -> Void) {
        do { try action() } catch { message.stringValue = error.localizedDescription }
    }
}
