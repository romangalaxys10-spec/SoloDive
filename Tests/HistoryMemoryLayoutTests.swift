import Foundation
import AppKit

@main @MainActor struct HistoryMemoryLayoutTests {
    static func main() {
        var pass=0,fail:[String]=[]
        func c(_ name:String,_ ok:Bool){if ok{pass+=1;print("PASS \(name)")}else{fail.append(name);print("FAIL \(name)")}}
        let long=String(repeating:"Synthetic reviewed note — exact local data. Русский / ქართული. ",count:80)
        func fits(_ inner:NSRect,_ outer:NSRect)->Bool{
            inner.minX>=outer.minX-0.6 && inner.minY>=outer.minY-0.6 &&
            inner.maxX<=outer.maxX+0.6 && inner.maxY<=outer.maxY+0.6 &&
            inner.width>0 && inner.height>0
        }
        // Actual production factory, no NSWindow or history/learning stores.
        for mode in [HistoryMemoryWindowController.Mode.history,.memory] {
            let name=mode == .history ? "history":"memory"
            let controls=HistoryMemoryControls.empty()
            let root=HistoryMemoryWindowController.makeContent(mode:mode,controls:controls,retentionDays:30,actionTarget:nil)
            controls.project.stringValue="synthetic-project-"+String(repeating:"X",count:60)
            controls.session.stringValue="synthetic-session"
            controls.titleField.stringValue=String(repeating:"Long candidate title ",count:12)
            controls.items.addItems(withTitles:[String(repeating:"Long exact selected row • status • ",count:20),"Second row"])
            controls.notes.string=long
            controls.message.stringValue=long
            let buttons=root.document.subviews.compactMap{$0 as? NSButton}.filter{$0 !== controls.optIn && !($0 is NSPopUpButton)}
            let expected=mode == .history
                ? ["Open scope","Use scope for new history","Refresh","Save reviewed note","Copy note","Continue…","Redo…","Suggest learning…","Delete record…","Clear scope…","Export…"]
                : ["Open scope","Enable local memory","Refresh","Edit as candidate","Evaluate & review…","Preview recall…","Reject candidate","Undo…","Delete lesson…","Clear scope…","Export…"]
            c("\(name) all actual actions retained",Set(buttons.map(\.title))==Set(expected))
            c("\(name) every action wired to selector",buttons.allSatisfy{$0.action != nil})
            c("\(name) native destructive affordance",buttons.filter{$0.title.hasPrefix("Delete") || $0.title.hasPrefix("Clear") || $0.title.hasPrefix("Reject")}.allSatisfy(\.hasDestructiveAction))
            c("\(name) every action AX labeled",buttons.allSatisfy{$0.accessibilityLabel()==$0.title})
            c("\(name) project/session accessible",controls.project.accessibilityLabel()=="Project identifier" && controls.session.accessibilityLabel()=="Session identifier")
            c("\(name) search/filter accessible",controls.query.accessibilityLabel()=="Search" && controls.filter.accessibilityLabel()=="Status filter")
            c("\(name) exact item picker accessible",controls.items.accessibilityLabel()==(mode == .history ? "Matching records":"Matching lessons"))
            c("\(name) note editor accessible and editable",controls.notes.accessibilityLabel()==(mode == .history ? "User-reviewed note text":"Candidate lesson text") && controls.notes.isEditable)
            c("\(name) title edit mode preserved",controls.titleField.isEditable==(mode == .history))
            c("\(name) outer vertical scroll only",root.scroller.hasVerticalScroller && !root.scroller.hasHorizontalScroller)
            c("\(name) status independently scrollable",root.statusScroller.hasVerticalScroller && !root.statusScroller.hasHorizontalScroller)
            var flows:[Int]=[]
            for size in [NSSize(width:360,height:300),NSSize(width:420,height:350),NSSize(width:520,height:420),NSSize(width:680,height:580),NSSize(width:900,height:760)]{
                root.frame=NSRect(origin:.zero,size:size);root.reflow();root.layoutSubtreeIfNeeded();root.reflow()
                let doc=root.document
                let label="\(name) \(Int(size.width))x\(Int(size.height))"
                c("\(label) document width tracks clip",abs(doc.frame.width-root.scroller.contentSize.width)<1)
                c("\(label) all controls inside document",doc.subviews.allSatisfy{fits($0.frame,doc.bounds)})
                c("\(label) buttons not compressed",buttons.allSatisfy{$0.frame.width+1 >= $0.intrinsicContentSize.width && $0.frame.height+1 >= $0.intrinsicContentSize.height})
                if mode == .history { c("\(label) opt-in label not compressed",controls.optIn.frame.width+1>=controls.optIn.intrinsicContentSize.width) }
                c("\(label) scroll root inside window",fits(root.scroller.frame,root.bounds))
                c("\(label) status footer visible",fits(root.statusHeader.frame,root.bounds) && fits(root.statusScroller.frame,root.bounds))
                c("\(label) long status scrolls without truncating",controls.message.stringValue==long && controls.message.frame.height>root.statusScroller.frame.height)
                let refresh=buttons.first{$0.title=="Refresh"}!
                c("\(label) responsive picker and refresh do not overlap",
                    controls.items.frame.width>=min(220,doc.frame.width-36)-1 &&
                    !controls.items.frame.intersects(refresh.frame) &&
                    fits(controls.items.frame,doc.bounds) && fits(refresh.frame,doc.bounds))
                c("\(label) explicit scroll cue visible",root.statusHeader.stringValue.contains("Scroll for more controls"))
                c("\(label) long note exact",controls.notes.string==long && controls.notes.frame.height>=185)
                c("\(label) scrollable document",doc.contentHeight>root.scroller.contentSize.height)
                flows.append(doc.actionRows)
            }
            c("\(name) narrow action flow wraps more than wide",flows.first!>flows.last!)
            c("\(name) user-selected long title complete",controls.titleField.stringValue==String(repeating:"Long candidate title ",count:12))
            // At standard initial window size discoverability is bounded:
            // selected item picker visible and editor begins above the fold.
            root.frame=NSRect(x:0,y:0,width:680,height:650)
            controls.message.stringValue="2 synthetic records"
            root.reflow()
            c("\(name) selected item visible at standard height",controls.items.frame.maxY<root.scroller.contentSize.height)
            let editorScroll=controls.notes.enclosingScrollView!
            let save=buttons.first{$0.title==(mode == .history ? "Save reviewed note":"Edit as candidate")}!
            c("\(name) explicit save before editor and visible at standard height",save.frame.maxY<editorScroll.frame.minY && save.frame.maxY<root.scroller.contentSize.height)
            let lineHeight=controls.notes.layoutManager?.defaultLineHeight(for:controls.notes.font ?? .systemFont(ofSize:13)) ?? 18
            // Two non-empty lines may have a blank separator. Leave 8pt
            // at the clip edge below the third physical line's descenders.
            let noteEnd=editorScroll.frame.minY+controls.notes.textContainerInset.height+ceil(lineHeight*3)+8
            c("\(name) first two note lines and descender padding above footer",noteEnd<=root.scroller.contentSize.height)
            root.frame=NSRect(x:0,y:0,width:420,height:350);root.reflow()
            let opening=buttons.first{$0.title=="Open scope"}!
            c("\(name) open scope fully reachable at narrow size",opening.frame.maxY<=root.scroller.contentSize.height)
            controls.items.removeAllItems();controls.notes.string=""
            HistoryMemoryWindowController.presentAvailability(root:root,controls:controls,mode:mode,validScope:false,hasRows:false,captureEnabled:false,memoryEnabled:false)
            c("\(name) empty state prompt",controls.items.titleOfSelectedItem=="Open a project and session first")
            c("\(name) empty controls disabled",!controls.notes.isEditable && !controls.query.isEnabled && !controls.items.isEnabled && opening.isEnabled)
            c("\(name) empty editor compact",editorScroll.frame.height<=86)
            c("\(name) empty destructive controls unavailable",buttons.filter(\.hasDestructiveAction).allSatisfy{!$0.isEnabled})
            controls.items.removeAllItems();controls.items.addItem(withTitle:"Synthetic item")
            controls.notes.string=long
            HistoryMemoryWindowController.presentAvailability(root:root,controls:controls,mode:mode,validScope:true,hasRows:true,captureEnabled:true,memoryEnabled:true)
            c("\(name) populated actions enabled",controls.notes.isEditable && controls.items.isEnabled && controls.query.isEnabled)
            controls.message.stringValue=long;root.reflow()
            let before=root.status.frame.height
            controls.message.stringValue="No automatic actions. Status ready."
            root.reflow()
            c("\(name) status shrinks with short text",root.status.frame.height<before && fits(root.statusScroller.frame,root.bounds))
            let review=historyReviewPreview(long,width:280,height:180,label:"Synthetic exact review")
            let reviewText=review.documentView as? NSTextView
            c("\(name) long modal preview exact scrollable",review.hasVerticalScroller && !review.hasHorizontalScroller && reviewText?.string==long && (reviewText?.frame.height ?? 0)>180)
            c("\(name) modal review read-only but selectable",reviewText?.isEditable==false && reviewText?.isSelectable==true && reviewText?.accessibilityLabel()=="Synthetic exact review")
        }
        let scope=HistoryMemoryScope(project:"fixture",session:"review")!
        let date=Date(timeIntervalSince1970:1_700_000_000)
        let a=HistoryRecord(id:UUID(),scope:scope,targetBundleID:nil,startedAt:date,updatedAt:date,status:.completed,title:"Same title",result:"First")
        let b=HistoryRecord(id:UUID(),scope:scope,targetBundleID:nil,startedAt:date,updatedAt:date,status:.completed,title:"Same title",result:"Second")
        let rows=[a,b]
        let names=HistoryMemoryLayout.recordPickerTitles(rows)
        c("duplicate human history titles remain distinct",names.count==2 && names[0] != names[1] && names.allSatisfy{$0.contains("Same title") && $0.contains("Completed")})
        c("private record identifiers not displayed",!names.contains(where:{$0.contains(a.id.uuidString.prefix(8)) || $0.contains(b.id.uuidString.prefix(8))}))
        let menu=NSPopUpButton()
        menu.addItems(withTitles:names)
        menu.selectItem(at:1)
        c("native picker preserves private exact row index",menu.numberOfItems==2 && rows[menu.indexOfSelectedItem].id==b.id)
        let collision=HistoryMemoryLayout.pickerTitles(["Same","Same","Same · item 1","Other"])
        c("ordinal never collides with existing human label",Set(collision).count==4 && collision[2]=="Same · item 1")
        let src=(try? String(contentsOfFile:"Sources/Bubble/HistoryMemoryWindow.swift",encoding:.utf8)) ?? ""
        c("actual scope activation stays explicit",src.contains("onSelection(optIn.state == .on ? scope : nil)") && src.contains("guard history.enabled(scope)"))
        c("actual candidate approval preserved",src.contains("review.promote(id:id,report:report,userConfirmed:true)") && src.contains("if a.runModal() == .alertFirstButtonReturn"))
        c("actual candidate exact-version gate preserved",src.contains("notes.string == selected.body, review.lessons.contains(selected)"))
        c("actual delete scope confirmation remains",src.contains("guard confirm(\"Clear this exact scope?\"") && src.contains("guard confirm(\"Delete selected record?\""))
        c("actual draft remains copy-only",src.contains("history.draft(id: r.id, scope: r.scope, mode: mode)") && src.contains("Copy draft") && src.contains("no task started"))
        c("no task transport or automation added",!src.contains("AXUIElement") && !src.contains("CGEvent") && !src.contains("URLSession") && !src.contains("Process("))
        print("PASS=\(pass) FAIL=\(fail.count) \(fail)");exit(fail.isEmpty ? 0:1)
    }
}
