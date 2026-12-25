import AppKit
import Foundation

private final class LayoutVault:MCPSecretVault {
    var accesses=0
    func save(_ secret:String,account:String)->Bool{accesses+=1;return false}
    func remove(account:String)->Bool{accesses+=1;return false}
}

@main @MainActor struct MCPManagerLayoutTests {
    static func main() throws {
        var pass=0,fail=0
        func c(_ name:String,_ ok:Bool){print("\(ok ? "PASS":"FAIL") \(name)");if ok{pass+=1}else{fail+=1}}
        func contains(_ outer:NSRect,_ inner:NSRect)->Bool {
            inner.width>0 && inner.height>0 && inner.minX>=outer.minX-0.5 && inner.maxX<=outer.maxX+0.5 && inner.minY>=outer.minY-0.5 && inner.maxY<=outer.maxY+0.5
        }
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("mcp-layout-fixture-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let vault=LayoutVault(),editor=MCPConfigurationEditor(store:MCPManagerStore(directory:dir),vault:vault)
        let longPath="https://layout.example.invalid/"+String(repeating:"long-path-",count:15)+"mcp"
        let cases:[UUID?]=[nil, try editor.add(label:"Synthetic long fixture server",endpoint:.https(url:longPath,requiresCredential:true),scope:.init(mode:.readOnly,toolNames:["fixture.read","fixture.long_name"])).id,
            try editor.add(label:"Synthetic local server",endpoint:.stdio(executable:"/opt/layout/fixture/server",script:nil),scope:.init()).id]
        for (caseID,id) in cases.enumerated() {
            let controller=MCPManagerWindowController(fixtureEditor:editor)
            let root=controller.fixtureContent(select:id)
            let expected=["+ New","Delete…","HTTPS requires credential","Save profile","Enable…","Disable","Review saved scope…","Save to Keychain…","Remove key…","Review Connect & Test…","Disconnect…","Stop","Review Read-Only Call…"]
            let controls=root.document.subviews
            let buttons=controls.compactMap{$0 as? NSButton}.filter{!($0 is NSPopUpButton)}
            c("fixture \(caseID) actual action set",Set(buttons.map(\.title))==Set(expected))
            c("fixture \(caseID) exact action selectors retained",buttons.allSatisfy{$0.action != nil})
            c("fixture \(caseID) fixture authorization remains disabled",buttons.first{$0.title=="Review Connect & Test…"}?.isEnabled==false)
            let labels=controls.compactMap{$0 as? NSControl}.compactMap{$0.accessibilityLabel()}
            c("fixture \(caseID) accessible fields",Set(["Saved profile","Name","Transport","Exact URL / executable","Script (stdio only)","Permission upper bound","Tool allow-list","New credential","Protocol version","Observed tool"]).isSubset(of:Set(labels)))
            c("fixture \(caseID) no blank-form delete",buttons.first{$0.title=="Delete…"}?.isEnabled==(caseID != 0))
            c("fixture \(caseID) no blank-form credential operation",buttons.first{$0.title=="Remove key…"}?.isEnabled==(caseID == 1))
            var rows:[Int]=[]
            for appearance in [NSAppearance.Name.aqua,.darkAqua] {
                root.appearance=NSAppearance(named:appearance)
                for size in [NSSize(width:360,height:300),NSSize(width:420,height:350),NSSize(width:520,height:440),NSSize(width:780,height:760)] {
                    root.frame=NSRect(origin:.zero,size:size);root.reflow();root.layoutSubtreeIfNeeded();root.reflow()
                    let label="\(caseID) \(appearance.rawValue) \(Int(size.width))x\(Int(size.height))"
                    c("\(label) document width matches scroll",abs(root.document.frame.width-root.scroll.contentSize.width)<1)
                    let visible=controls.filter{!$0.isHidden}
                    c("\(label) all controls bounded",visible.allSatisfy{contains(root.document.bounds,$0.frame)})
                    c("\(label) no overlap",visible.enumerated().allSatisfy{i,v in visible.dropFirst(i+1).allSatisfy{v.frame.intersection($0.frame).isEmpty}})
                    c("\(label) native buttons not compressed",buttons.allSatisfy{$0.frame.width+1 >= $0.intrinsicContentSize.width && $0.frame.height+1 >= $0.intrinsicContentSize.height})
                    c("\(label) scroll exposes full document",root.scroll.hasVerticalScroller && root.scroll.scrollerStyle == .legacy && !root.scroll.autohidesScrollers && !root.scroll.hasHorizontalScroller && root.document.frame.height>root.scroll.contentSize.height)
                    c("\(label) three independent code text scroll areas",controls.compactMap{$0 as? NSScrollView}.count==3 && controls.compactMap{$0 as? NSScrollView}.allSatisfy{($0.documentView as? NSTextView)?.frame.width==max(1,$0.contentSize.width) && $0.hasVerticalScroller && !$0.hasHorizontalScroller})
                    rows.append(root.actionRows)
                    if let path=ProcessInfo.processInfo.environment["SOLODIVE_MCP_RENDER_DIR"],caseID<2,[360,780].contains(Int(size.width)) {
                        let dir=URL(fileURLWithPath:path,isDirectory:true);try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                        let theme=appearance == .aqua ? "light":"dark"
                        let clip=root.scroll.contentView
                        for position in ["top","bottom"] {
                            let offset:CGFloat=position=="top" ? 0:max(0,root.document.frame.height-clip.bounds.height)
                            clip.scroll(to:NSPoint(x:0,y:offset));root.scroll.reflectScrolledClipView(clip)
                            let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:Int(size.width),pixelsHigh:Int(size.height),bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
                            let ctx=NSGraphicsContext(bitmapImageRep:rep)!
                            NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=ctx
                            root.appearance?.performAsCurrentDrawingAppearance {
                                NSColor.windowBackgroundColor.setFill();NSBezierPath(rect:root.bounds).fill()
                                root.displayIgnoringOpacity(root.bounds,in:ctx)
                            }
                            NSGraphicsContext.restoreGraphicsState()
                            let file=dir.appendingPathComponent("mcp-\(caseID)-\(theme)-\(Int(size.width))-\(position).png")
                            try rep.representation(using:.png,properties:[:])!.write(to:file)
                        }
                        clip.scroll(to:.zero);root.scroll.reflectScrolledClipView(clip)
                    }
                }
            }
            c("fixture \(caseID) narrow wraps action rows",rows.first!>rows[3])
            let endpoint=controls.compactMap{$0 as? NSTextField}.first{$0.accessibilityLabel()=="Exact URL / executable"}
            c("fixture \(caseID) exact endpoint retained",endpoint?.stringValue==(caseID==0 ? "" : caseID==1 ? longPath:"/opt/layout/fixture/server"))
            c("fixture \(caseID) explicit scroll cue",controls.compactMap{$0 as? NSTextField}.contains{$0.stringValue=="↓ Scroll for connection & tools"})
            let script=controls.compactMap{$0 as? NSTextField}.first{$0.accessibilityLabel()=="Script (stdio only)"}!
            c("fixture \(caseID) script collapsed only HTTPS",script.isHidden==(caseID != 2) && (caseID==2 || script.frame.isEmpty))
            c("fixture \(caseID) exact saved endpoint tooltip",endpoint?.toolTip==(caseID==0 ? nil : caseID==1 ? longPath:"/opt/layout/fixture/server"))
            c("fixture \(caseID) full endpoint accessible value",(endpoint?.accessibilityValue() as? String)==endpoint?.stringValue)
            if caseID != 2 {
                let before=root.document.frame.height
                controller.fixtureSetTransport(local:true);root.reflow()
                c("fixture \(caseID) stdio reveals script and removes stale HTTPS tooltip",!script.isHidden && !script.frame.isEmpty && endpoint?.toolTip==nil && root.document.frame.height>before)
                controller.fixtureSetTransport(local:false);root.reflow()
                c("fixture \(caseID) switch back collapses script",script.isHidden && script.frame.isEmpty)
            }
            controller.fixtureEditEndpoint("https://fixture.invalid/unsaved")
            c("fixture \(caseID) unsaved text not echoed in tooltip",endpoint?.toolTip==nil)
            c("fixture \(caseID) no desktop window",controller.window==nil)
        }
        c("no credential access",vault.accesses==0)
        print("PASS=\(pass) FAIL=\(fail)");exit(fail==0 ? 0:1)
    }
}
