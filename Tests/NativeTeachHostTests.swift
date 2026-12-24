import Foundation
import AppKit
import CoreGraphics

@MainActor final class MockTeachProbe:TeachProofProviding{
    var result:NativeTeachProof?
    var captures=0,refreshes=0,clears=0
    var onRefresh:(()->Void)?
    func captureFocused()throws->NativeTeachProof{captures+=1;guard let result else{throw TeachBlock.noUniqueTarget};return result}
    func refresh(_ prior:NativeTeachProof,ignoredOverlay:UInt32?)throws->NativeTeachProof{refreshes+=1;onRefresh?();guard let result else{throw TeachBlock.stale};return result}
    func clearSelection(){clears+=1}
}

@MainActor final class MockTeachSurface:TeachOutlineSurface{
    var ownWindowID:UInt32?
    var presentations:[TeachPresentation]=[]
    var clears=0
    var available=true
    func present(_ p:TeachPresentation)->Bool{
        guard available else{return false};presentations.append(p);ownWindowID=777;return true
    }
    func clear(){clears+=1;ownWindowID=nil}
}

@main @MainActor enum NativeTeachHostTests{
    static func main(){
        var pass=0,fail:[String]=[]
        func c(_ name:String,_ ok:Bool){if ok{pass+=1;print("PASS \(name)")}else{fail.append(name);print("FAIL \(name)")}}
        func r(_ x:Double,_ y:Double,_ w:Double,_ h:Double)->CapabilityFrame{.init(x:x,y:y,width:w,height:h)}
        let target=CapabilityTarget(bundleID:"org.example.own-fixture",pid:123,processIncarnation:UUID(),windowID:"fixtureWindow",surfaceID:"fixtureDocument",elementID:"fixtureField")
        let other=CapabilityTarget(bundleID:"org.example.other",pid:124,processIncarnation:UUID(),windowID:"otherWindow",surfaceID:"otherDocument",elementID:"otherField")
        let display=TeachDisplayGeometry(id:11,quartzFrame:r(0,0,1440,900),appKitFrame:r(0,0,1440,900),visibleFrame:r(0,30,1440,840))
        let leftDisplay=TeachDisplayGeometry(id:12,quartzFrame:r(-1000,-200,1000,800),appKitFrame:r(-1000,300,1000,800),visibleFrame:r(-1000,320,1000,760))
        let win=r(100,100,600,400),field=r(120,150,180,25)
        let w=TeachWindowGeometry(id:40,owner:target.pid,layer:0,bounds:win,onScreen:true,alpha:1)
        func o(id:UInt32=41,owner:pid_t=124,frame:CapabilityFrame=field,alpha:Double=1)->TeachWindowGeometry{
            .init(id:id,owner:owner,layer:3,bounds:frame,onScreen:true,alpha:alpha)
        }
        let verified=TeachGeometryPolicy.verify(target:target,axWindow:win,axAction:field,windows:[w],displays:[display])!
        c("primary coordinate flip",verified.appKitAction==r(120,725,180,25))
        c("window mapped exactly",verified.appKitWindow==r(100,400,600,400))
        c("stable epoch",TeachGeometryPolicy.verify(target:target,axWindow:win,axAction:field,windows:[w],displays:[display])?.frameID==verified.frameID)
        c("occlusion refused",TeachGeometryPolicy.verify(target:target,axWindow:win,axAction:field,windows:[o(),w],displays:[display])==nil)
        c("other window below target safe",TeachGeometryPolicy.verify(target:target,axWindow:win,axAction:field,windows:[w,o()],displays:[display]) != nil)
        c("non-overlap safe",TeachGeometryPolicy.verify(target:target,axWindow:win,axAction:field,windows:[o(frame:r(900,300,20,20)),w],displays:[display]) != nil)
        c("transparent overlay harmless",TeachGeometryPolicy.verify(target:target,axWindow:win,axAction:field,windows:[o(alpha:0),w],displays:[display]) != nil)
        c("ignore only exact own overlay",TeachGeometryPolicy.verify(target:target,axWindow:win,axAction:field,windows:[o(owner:999),w],displays:[display],ignoredOwnOverlay:41,overlayOwnerPID:999) != nil)
        c("wrong owner cannot be ignored",TeachGeometryPolicy.verify(target:target,axWindow:win,axAction:field,windows:[o(),w],displays:[display],ignoredOwnOverlay:41,overlayOwnerPID:999)==nil)
        c("duplicate window identities blocked",TeachGeometryPolicy.verify(target:target,axWindow:win,axAction:field,windows:[w,w],displays:[display])==nil)
        let second=TeachWindowGeometry(id:42,owner:target.pid,layer:0,bounds:win,onScreen:true,alpha:1)
        c("ambiguous matching native window blocked",TeachGeometryPolicy.verify(target:target,axWindow:win,axAction:field,windows:[w,second],displays:[display])==nil)
        c("wrong owner not guessed",TeachGeometryPolicy.verify(target:other,axWindow:win,axAction:field,windows:[w],displays:[display])==nil)
        c("out-of-window action refused",TeachGeometryPolicy.verify(target:target,axWindow:win,axAction:r(800,120,20,20),windows:[w],displays:[display])==nil)
        c("unknown display refused",TeachGeometryPolicy.verify(target:target,axWindow:win,axAction:field,windows:[w],displays:[])==nil)
        let mismatched=TeachDisplayGeometry(id:11,quartzFrame:r(0,0,2880,1800),appKitFrame:r(0,0,1440,900),visibleFrame:r(0,30,1440,840))
        c("do not guess scale",TeachGeometryPolicy.verify(target:target,axWindow:win,axAction:field,windows:[w],displays:[mismatched])==nil)
        let leftW=r(-900,-100,450,300),leftF=r(-875,-50,100,20)
        let lw=TeachWindowGeometry(id:45,owner:123,layer:0,bounds:leftW,onScreen:true,alpha:1)
        let left=TeachGeometryPolicy.verify(target:target,axWindow:leftW,axAction:leftF,windows:[lw],displays:[display,leftDisplay])
        c("negative multi-display coordinates",left?.displayID==12 && left?.appKitAction==r(-875,930,100,20))
        let cross=r(-100,100,250,200),crossW=TeachWindowGeometry(id:46,owner:123,layer:0,bounds:cross,onScreen:true,alpha:1)
        c("cross-display window blocked",TeachGeometryPolicy.verify(target:target,axWindow:cross,axAction:r(20,130,40,20),windows:[crossW],displays:[display,leftDisplay])==nil)
        let menuW=r(10,0,400,100),menu=TeachWindowGeometry(id:47,owner:123,layer:0,bounds:menuW,onScreen:true,alpha:1)
        c("unsafe viewport menu region blocked",TeachGeometryPolicy.verify(target:target,axWindow:menuW,axAction:r(20,0,30,15),windows:[menu],displays:[display])==nil)
        var date=Date(timeIntervalSince1970:100)
        let selection=UUID()
        func proof(_ g:TeachVerifiedGeometry=verified,target t:CapabilityTarget=target,gen:UInt64=1,modal:Bool=false,front:pid_t=123,at:Date?=nil,selectionID:UUID=selection)->NativeTeachProof{
            .init(selectionID:selectionID,observation:.init(target:t,observationID:UUID(),observedAt:at ?? date,uiGeneration:gen,foregroundPID:front,
                uniqueTarget:true,blockedByModalOrSystemUI:modal,appScoped:true,windowFrame:g.appKitWindow,actionFrame:g.appKitAction,frameID:g.frameID,displayID:g.displayID),geometry:g)
        }
        var session=NativeTeachSession()
        c("stale select blocked",!session.select(proof(at:date.addingTimeInterval(-1)),now:date))
        c("modal select blocked",!session.select(proof(modal:true),now:date))
        c("current exact selected",session.select(proof(),now:date))
        c("explicit review required",!session.approve(selectionID:selection,instruction:"Choose field",userConfirmed:false,now:date))
        c("wrong selection review blocked",!session.approve(selectionID:UUID(),instruction:"Choose field",userConfirmed:true,now:date))
        c("explicit review accepted",session.approve(selectionID:selection,instruction:"Choose field",userConfirmed:true,now:date))
        let changed=try? session.show(fresh:proof(target:other,front:124),reduceMotion:true,now:date)
        c("wrong app never outlines",changed==nil && session.presentation==nil)
        c("failed attempt consumed review",(try? session.show(fresh:proof(),reduceMotion:true,now:date))==nil)
        c("reselect",session.select(proof(),now:date))
        c("review again",session.approve(selectionID:selection,instruction:"Focus field",userConfirmed:true,now:date))
        let p=try! session.show(fresh:proof(),reduceMotion:true,now:date)
        c("only action-rectangle viewport",p.viewport==verified.appKitAction && p.reducedMotion)
        c("expiry bounded",p.expiresAt==date.addingTimeInterval(0.75))
        c("same exact fresh revalidation",session.revalidate(proof(),now:date))
        c("focus change clear",!session.revalidate(proof(front:124),now:date) && session.presentation==nil)

        let probe=MockTeachProbe(),surface=MockTeachSurface()
        var held=false
        let host=NativeTeachHost(probe:probe,surface:surface,held:{held},now:{date},motion:{true},observeSystemEvents:false)
        probe.result=proof()
        c("explicit capture no overlay",host.selectFocused() != nil && surface.presentations.isEmpty)
        c("review no overlay",host.approve(selectionID:selection,instruction:"Select field",userConfirmed:true) && surface.presentations.isEmpty)
        c("explicit show one native presentation",host.showReviewed() && surface.presentations.count==1 && surface.ownWindowID==777)
        c("host uses selected action frame",surface.presentations.first?.actionFrame==verified.appKitAction)
        probe.onRefresh={c("outline absent while reobserving",surface.ownWindowID==nil)}
        date=date.addingTimeInterval(0.2);probe.result=proof()
        host.revalidateOnce()
        c("fresh same revalidation within original expiry",surface.presentations.count==2 && surface.ownWindowID==777)
        c("same expiry not renewed",surface.presentations[0].expiresAt==surface.presentations[1].expiresAt)
        date=date.addingTimeInterval(1);host.revalidateOnce()
        c("expires and removes overlay",surface.ownWindowID==nil && host.session.presentation==nil)
        c("no automatic replay",!host.showReviewed())
        probe.result=proof();_=host.selectFocused();_=host.approve(selectionID:selection,instruction:"Select field",userConfirmed:true)
        probe.result=proof(modal:true)
        c("modal changed after approval no outline",!host.showReviewed() && surface.ownWindowID==nil)
        probe.result=proof();_=host.selectFocused();_=host.approve(selectionID:selection,instruction:"Select field",userConfirmed:true)
        held=true
        c("hold refuses show",!host.showReviewed() && surface.ownWindowID==nil)
        held=false;probe.result=proof();_=host.selectFocused();_=host.approve(selectionID:selection,instruction:"Select field",userConfirmed:true)
        c("show after explicit reapproval",host.showReviewed())
        host.focusChanged()
        c("focus notification clears",surface.ownWindowID==nil && host.session.reviewed==nil)
        probe.result=nil
        c("unknown target manual guidance",host.selectFocused()==nil && host.message.contains("manual text guidance"))
        host.shutDown()

        // Offscreen actual static AppKit view. No NSWindow/NSApp activation.
        let view=TeachOutlineView(frame:NSRect(x:0,y:0,width:180,height:25))
        view.update(p)
        c("actual view ignores hit testing",view.hitTest(NSPoint(x:2,y:2))==nil && !view.acceptsFirstResponder)
        c("actual view visible only with proof",!view.isHidden)
        let bitmap=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:180,pixelsHigh:25,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        if let graphics=NSGraphicsContext(bitmapImageRep:bitmap){
            NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=graphics
            graphics.cgContext.clear(view.bounds)
            view.draw(view.bounds);NSGraphicsContext.restoreGraphicsState()
            let nonzero=(0..<180).contains{x in (0..<25).contains{y in (bitmap.colorAt(x:x,y:y)?.alphaComponent ?? 0)>0.01}}
            c("actual offscreen outline rendered",nonzero && (bitmap.colorAt(x:90,y:12)?.alphaComponent ?? 1)<0.01)
        }else{c("actual offscreen outline rendered",false)}
        view.update(nil);c("clear hides own outline",view.isHidden)
        let src=(try? String(contentsOfFile:"Sources/Bubble/NativeTeachHost.swift",encoding:.utf8)) ?? ""
        c("no screen capture or input synthesis",!src.isEmpty && !src.contains("CGWindowListCreateImage") && !src.contains("CGEvent") && !src.contains("AXUIElementSetAttributeValue") && !src.contains("AXUIElementPerformAction") && !src.contains("addGlobalMonitor"))
        c("passive window flags",src.contains(".nonactivatingPanel") && src.contains("ignoresMouseEvents=true") && src.contains("canBecomeKey:Bool{false}"))
        c("no other app activation or hide",!src.contains(".activate(") && !src.contains(".hide()") && !src.contains("makeKeyAndOrderFront"))
        let hook=(try? String(contentsOfFile:"Sources/Bubble/AgentSBubble.swift",encoding:.utf8)) ?? ""
        c("menu actual explicit gate",hook.contains("func teachUnavailable()") && hook.contains("!runGate.canSubmit()") &&
            hook.contains("localContextSlot.hasPendingSelection()") && hook.contains("pendingCardFollowRequest != nil") &&
            hook.contains("return upstream != .notRunning && upstream != .idle"))
        c("show and select both reject busy/held/context",hook.contains("func selectNativeTeachField() {\n        guard !teachUnavailable()") &&
            hook.contains("func showNativeTeachOutline() {\n        guard !teachUnavailable()"))
        c("explicit stop/scope/display/sleep invalidation",["Stopped — teach cleared.","Mode changed — teach cleared.","Context selection — teach cleared.","Sleeping — teach cleared.","Display changed — teach cleared.","New task — teach cleared."].allSatisfy{hook.contains($0)})
        print("PASS=\(pass) FAIL=\(fail.count) \(fail)");exit(fail.isEmpty ? 0:1)
    }
}
