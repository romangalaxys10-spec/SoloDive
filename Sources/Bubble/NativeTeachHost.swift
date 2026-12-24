// R19: explicit read-only selection and one short visible outline.
// No screen pixels, clipboard, global input hook, key/mouse synthesis, app
// activation, AX write, permission prompt, provider or arbitrary automation.
import Foundation
import AppKit
import SwiftUI
import ApplicationServices
import CoreGraphics
import CryptoKit

struct TeachDisplayGeometry: Equatable {
    let id: UInt32
    let quartzFrame: CapabilityFrame
    let appKitFrame: CapabilityFrame
    let visibleFrame: CapabilityFrame
}
struct TeachWindowGeometry: Equatable {
    let id: UInt32
    let owner: pid_t
    let layer: Int
    let bounds: CapabilityFrame // Quartz top-left global coordinates
    let onScreen: Bool
    let alpha: Double
}
struct TeachVerifiedGeometry: Equatable {
    let displayID: UInt32
    let windowID: UInt32
    let appKitWindow: CapabilityFrame
    let appKitAction: CapabilityFrame
    let displayViewport: CapabilityFrame
    let frameID: UUID
}

enum TeachGeometryPolicy {
    static func intersects(_ a:CapabilityFrame,_ b:CapabilityFrame)->Bool {
        a.valid && b.valid && a.x < b.x+b.width && b.x < a.x+a.width &&
        a.y < b.y+b.height && b.y < a.y+a.height
    }
    static func exact(_ a:CapabilityFrame,_ b:CapabilityFrame)->Bool {
        a.valid && b.valid && abs(a.x-b.x)<=0.5 && abs(a.y-b.y)<=0.5 &&
        abs(a.width-b.width)<=0.5 && abs(a.height-b.height)<=0.5
    }
    /// Window list must be front-to-back OS metadata, never a screenshot.
    /// Refuse guessed scale/orientation, cross-display regions, ambiguous or
    /// covered target, and missing/invalid geometry. Own overlay ID excluded
    /// only during revalidation, never another app by name.
    static func verify(target:CapabilityTarget,axWindow:CapabilityFrame,axAction:CapabilityFrame,
                       windows:[TeachWindowGeometry],displays:[TeachDisplayGeometry],
                       ignoredOwnOverlay:UInt32?=nil,overlayOwnerPID:pid_t?=nil)->TeachVerifiedGeometry? {
        guard target.valid, axWindow.contains(axAction), axAction.width>=3, axAction.height>=3,
              windows.count<=512, Set(windows.map(\.id)).count==windows.count,
              windows.allSatisfy({$0.id>0 && $0.owner>0 && $0.bounds.valid && $0.alpha.isFinite && $0.alpha>=0 && $0.alpha<=1}),
              Set(displays.map(\.id)).count==displays.count else{return nil}
        let matches=windows.enumerated().filter{ _,w in
            w.owner==target.pid && w.layer==0 && w.onScreen && w.alpha==1 && exact(w.bounds,axWindow)
        }
        guard matches.count==1,let match=matches.first else{return nil}
        for (_,w) in windows.enumerated().prefix(match.offset) {
            if let ignoredOwnOverlay, let overlayOwnerPID, w.id == ignoredOwnOverlay && w.owner == overlayOwnerPID { continue }
            if w.onScreen && w.alpha>0 && intersects(w.bounds,axAction){return nil}
        }
        let containing=displays.filter{$0.quartzFrame.contains(axWindow) && $0.quartzFrame.contains(axAction)}
        guard containing.count==1,let d=containing.first,d.id>0,d.appKitFrame.valid,d.visibleFrame.valid,
              d.appKitFrame.contains(d.visibleFrame),
              abs(d.quartzFrame.width-d.appKitFrame.width)<=0.01,
              abs(d.quartzFrame.height-d.appKitFrame.height)<=0.01 else{return nil}
        func convert(_ r:CapabilityFrame)->CapabilityFrame {
            CapabilityFrame(x:d.appKitFrame.x+r.x-d.quartzFrame.x,
                            y:d.appKitFrame.y+d.appKitFrame.height-(r.y-d.quartzFrame.y)-r.height,
                            width:r.width,height:r.height)
        }
        let w=convert(axWindow),a=convert(axAction)
        guard w.contains(a),d.visibleFrame.contains(a) else{return nil}
        // Deterministic epoch from exact geometry, screen mapping and window ID;
        // no random frame claim, no screen capture, no source content.
        let raw="\(target.bundleID)|\(target.pid)|\(target.processIncarnation)|\(target.windowID)|\(target.surfaceID)|\(target.elementID)|\(match.element.id)|\(d.id)|\(w)|\(a)|\(d.appKitFrame)|\(d.visibleFrame)"
        let b=Array(SHA256.hash(data:Data(raw.utf8)))
        let frameID=UUID(uuid:(b[0],b[1],b[2],b[3],b[4],b[5],b[6],b[7],b[8],b[9],b[10],b[11],b[12],b[13],b[14],b[15]))
        return TeachVerifiedGeometry(displayID:d.id,windowID:match.element.id,appKitWindow:w,appKitAction:a,displayViewport:d.appKitFrame,frameID:frameID)
    }
}

struct NativeTeachProof: Equatable {
    let selectionID: UUID
    let observation: CapabilityObservation
    let geometry: TeachVerifiedGeometry
    var target:CapabilityTarget{observation.target}
    func sameSurface(_ other:NativeTeachProof)->Bool {
        selectionID==other.selectionID && target==other.target && geometry==other.geometry &&
        observation.uiGeneration==other.observation.uiGeneration
    }
}
struct ReviewedTeachSelection: Equatable {
    let proof:NativeTeachProof
    let instruction:String
    let expires:Date
}

struct NativeTeachSession {
    private(set) var selected:NativeTeachProof?
    private(set) var reviewed:ReviewedTeachSelection?
    private(set) var active:NativeTeachProof?
    private var mode=TeachMode()
    var presentation:TeachPresentation?{mode.presentation}

    private func consistent(_ p:NativeTeachProof,now:Date)->Bool {
        let o=p.observation,g=p.geometry
        return o.target.valid && o.uniqueTarget && o.appScoped && !o.blockedByModalOrSystemUI &&
            o.foregroundPID==o.target.pid && o.frameID==g.frameID && o.displayID==g.displayID &&
            o.windowFrame==g.appKitWindow && o.actionFrame==g.appKitAction &&
            g.appKitWindow.contains(g.appKitAction) && g.displayViewport.contains(g.appKitAction) &&
            now.timeIntervalSince(o.observedAt)>=0 && now.timeIntervalSince(o.observedAt)<=0.5
    }
    mutating func select(_ proof:NativeTeachProof,now:Date)->Bool {
        clearAll();guard consistent(proof,now:now) else{return false}
        selected=proof;return true
    }
    mutating func approve(selectionID:UUID,instruction:String,userConfirmed:Bool,now:Date)->Bool {
        reviewed=nil
        guard userConfirmed,let selected,selected.selectionID==selectionID,
              now.timeIntervalSince(selected.observation.observedAt)>=0,
              now.timeIntervalSince(selected.observation.observedAt)<=60,
              !instruction.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              instruction.utf8.count<=512,
              !instruction.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0) && $0 != "\n"}) else{return false}
        reviewed=ReviewedTeachSelection(proof:selected,instruction:instruction,expires:now.addingTimeInterval(30))
        return true
    }
    mutating func show(fresh:NativeTeachProof,reduceMotion:Bool,now:Date)throws->TeachPresentation {
        clearActive()
        guard let r=reviewed else{throw TeachBlock.stale}
        reviewed=nil // one explicit review, one outline; even a blocked attempt consumes it
        selected=nil
        guard now<=r.expires,now>=r.expires.addingTimeInterval(-30),
              r.proof.sameSurface(fresh),consistent(fresh,now:now) else{throw TeachBlock.changed}
        // Host is sized only to the verified target rectangle. Display viewport
        // remains independently pinned in proof (no fullscreen overlay).
        let p=try mode.show(target:fresh.target,generation:fresh.observation.uiGeneration,
            observation:fresh.observation,viewport:fresh.geometry.appKitAction,
            instruction:r.instruction,reduceMotion:reduceMotion,now:now)
        active=fresh
        return p
    }
    mutating func revalidate(_ fresh:NativeTeachProof,now:Date)->Bool{
        guard let active,active.sameSurface(fresh),consistent(fresh,now:now),
              mode.revalidate(fresh.observation,viewport:fresh.geometry.appKitAction,now:now) else{
            clearActive();return false
        }
        return true
    }
    mutating func clearActive(){active=nil;mode.clear()}
    mutating func clearAll(){clearActive();selected=nil;reviewed=nil}
}

@MainActor protocol TeachProofProviding: AnyObject {
    func captureFocused() throws->NativeTeachProof
    func refresh(_ prior:NativeTeachProof,ignoredOverlay:UInt32?)throws->NativeTeachProof
    func clearSelection()
}

/// Live read-only OS metadata adapter. It deliberately supports only a focused
/// native text field with stable AX identifiers. No browser/OCR guessing.
@MainActor final class NativeTeachProofProvider:TeachProofProviding {
    private let workspace:NativeWorkspaceProbing
    private let held:()->Bool
    private let generation:()->UInt64
    private let now:()->Date
    private struct Refs {
        let target:CapabilityTarget
        let window:AXUIElement
        let surface:AXUIElement
        let field:AXUIElement
        let root:AXUIElement
    }
    private var captured:(UUID,Refs)?
    init(workspace:NativeWorkspaceProbing,held:@escaping()->Bool,generation:@escaping()->UInt64,now:@escaping()->Date={Date()}) {
        self.workspace=workspace;self.held=held;self.generation=generation;self.now=now
    }
    private func attr(_ element:AXUIElement,_ key:String)throws->CFTypeRef?{
        var value:CFTypeRef?
        switch AXUIElementCopyAttributeValue(element,key as CFString,&value){
        case .success:return value
        case .noValue,.attributeUnsupported:return nil
        default:throw TeachBlock.unsafe
        }
    }
    private func string(_ e:AXUIElement,_ key:String)throws->String?{try attr(e,key) as? String}
    private func element(_ e:AXUIElement,_ key:String)throws->AXUIElement{
        guard let r=try attr(e,key),CFGetTypeID(r)==AXUIElementGetTypeID() else{throw TeachBlock.noUniqueTarget}
        return unsafeBitCast(r,to:AXUIElement.self)
    }
    private func frame(_ e:AXUIElement)throws->CapabilityFrame{
        guard let x=try attr(e,kAXPositionAttribute),CFGetTypeID(x)==AXValueGetTypeID(),
              let y=try attr(e,kAXSizeAttribute),CFGetTypeID(y)==AXValueGetTypeID() else{throw TeachBlock.invalidRegion}
        let position=unsafeBitCast(x,to:AXValue.self),size=unsafeBitCast(y,to:AXValue.self)
        var point=CGPoint.zero;var dimensions=CGSize.zero
        guard AXValueGetType(position) == .cgPoint,AXValueGetType(size) == .cgSize,
              AXValueGetValue(position,.cgPoint,&point),AXValueGetValue(size,.cgSize,&dimensions) else{throw TeachBlock.invalidRegion}
        let rect=CapabilityFrame(x:point.x,y:point.y,width:dimensions.width,height:dimensions.height)
        guard rect.valid else{throw TeachBlock.invalidRegion};return rect
    }
    private func refs()throws->Refs{
        guard !held(),AXIsProcessTrusted(),let pid=workspace.foregroundPID(),
              let app=NSRunningApplication(processIdentifier:pid),let observed=NativeWorkspaceProbe.identity(app),
              let matches=workspace.running(expectedID:observed.bundleID),matches==[observed] else{throw TeachBlock.unsafe}
        let forbidden=["com.apple.keychainaccess","com.apple.Terminal","com.apple.finder","com.apple.loginwindow","local.opensky.solo-dive-beta"]
        guard !forbidden.contains(observed.bundleID) else{throw TeachBlock.unsafe}
        let root=AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root,0.1)
        let win=try element(root,kAXFocusedWindowAttribute)
        let field=try element(root,kAXFocusedUIElementAttribute)
        guard try string(win,kAXRoleAttribute)==kAXWindowRole,
              try string(win,kAXSubroleAttribute)==kAXStandardWindowSubrole,
              let windowID=try string(win,kAXIdentifierAttribute),!windowID.isEmpty,
              try string(field,kAXRoleAttribute)==kAXTextFieldRole,
              try string(field,kAXSubroleAttribute) != "AXSecureTextField",
              let fieldID=try string(field,kAXIdentifierAttribute),!fieldID.isEmpty else{throw TeachBlock.noUniqueTarget}
        // A stable named ancestor, not a title, is required. Bind actual AX
        // object identity at selection, not arbitrary model-provided identifiers.
        var parent=try element(field,kAXParentAttribute)
        var surface:AXUIElement?
        var surfaceID:String?
        for _ in 0..<8{
            if CFEqual(parent,win){break}
            guard let role=try string(parent,kAXRoleAttribute),!["AXWebArea","AXSheet","AXDialog","AXPopover","AXMenu"].contains(role) else{throw TeachBlock.unsafe}
            if surface==nil,let id=try string(parent,kAXIdentifierAttribute),!id.isEmpty,id != fieldID,id != windowID {
                surface=parent;surfaceID=id
            }
            let next=try element(parent,kAXParentAttribute)
            guard !CFEqual(parent,next) else{throw TeachBlock.noUniqueTarget}
            parent=next
        }
        guard CFEqual(parent,win),let surface,let surfaceID else{throw TeachBlock.noUniqueTarget}
        let target=CapabilityTarget(bundleID:observed.bundleID,pid:pid,processIncarnation:observed.incarnation,
            windowID:windowID,surfaceID:surfaceID,elementID:fieldID)
        guard target.valid,Set([windowID,surfaceID,fieldID]).count==3 else{throw TeachBlock.noUniqueTarget}
        return Refs(target:target,window:win,surface:surface,field:field,root:root)
    }
    private func same(_ a:Refs,_ b:Refs)->Bool{
        a.target==b.target && CFEqual(a.window,b.window) && CFEqual(a.surface,b.surface) && CFEqual(a.field,b.field)
    }
    private func rect(_ r:CGRect)->CapabilityFrame{
        CapabilityFrame(x:r.minX,y:r.minY,width:r.width,height:r.height)
    }
    private func displays()throws->[TeachDisplayGeometry]{
        try NSScreen.screens.map{screen in
            guard let n=screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else{throw TeachBlock.invalidRegion}
            let id=n.uint32Value
            return TeachDisplayGeometry(id:id,quartzFrame:rect(CGDisplayBounds(id)),appKitFrame:rect(screen.frame),visibleFrame:rect(screen.visibleFrame))
        }
    }
    private func windows()throws->[TeachWindowGeometry]{
        // Onscreen metadata only. Never reads window title, app content, image
        // or pixels; permission unavailability is unknown, never a prompt.
        guard let raw=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]],
              raw.count<=512 else{throw TeachBlock.invalidRegion}
        return try raw.map{row in
            guard let id=row[kCGWindowNumber as String] as? NSNumber,
                  let pid=row[kCGWindowOwnerPID as String] as? NSNumber,
                  let layer=row[kCGWindowLayer as String] as? NSNumber,
                  let alpha=row[kCGWindowAlpha as String] as? NSNumber,
                  let onscreen=row[kCGWindowIsOnscreen as String] as? NSNumber,
                  let bounds=row[kCGWindowBounds as String] as? [String:Any],
                  let frame=CGRect(dictionaryRepresentation:bounds as CFDictionary) else{throw TeachBlock.invalidRegion}
            return TeachWindowGeometry(id:id.uint32Value,owner:pid.int32Value,layer:layer.intValue,bounds:rect(frame),onScreen:onscreen.boolValue,alpha:alpha.doubleValue)
        }
    }
    private func proof(_ original:Refs,id:UUID,ignoredOverlay:UInt32?)throws->NativeTeachProof{
        let start=now(),gen=generation()
        let scoped=NativeAXFieldProbe(workspace:workspace,held:held,generation:generation,now:now)
        let p=try scoped.observe(original.target)
        guard p.focused,p.observation.uniqueTarget,p.observation.appScoped,!p.observation.blockedByModalOrSystemUI else{throw TeachBlock.unsafe}
        let current=try refs()
        guard same(original,current),gen==generation(),!held(),
              let g=TeachGeometryPolicy.verify(target:original.target,axWindow:try frame(current.window),axAction:try frame(current.field),
                windows:try windows(),displays:try displays(),ignoredOwnOverlay:ignoredOverlay,overlayOwnerPID:ProcessInfo.processInfo.processIdentifier) else{throw TeachBlock.invalidRegion}
        // A final new focused-window/field reference and geometry observation
        // must agree, otherwise no highlight on stale coordinates.
        let final=try refs()
        guard same(current,final),gen==generation(),!held(),
              let second=TeachGeometryPolicy.verify(target:original.target,axWindow:try frame(final.window),axAction:try frame(final.field),
                  windows:try windows(),displays:try displays(),ignoredOwnOverlay:ignoredOverlay,overlayOwnerPID:ProcessInfo.processInfo.processIdentifier),
              second==g,now().timeIntervalSince(start)<=0.5 else{throw TeachBlock.stale}
        let observation=CapabilityObservation(target:original.target,observationID:UUID(),observedAt:now(),uiGeneration:gen,
            foregroundPID:original.target.pid,uniqueTarget:true,blockedByModalOrSystemUI:false,appScoped:true,
            windowFrame:g.appKitWindow,actionFrame:g.appKitAction,frameID:g.frameID,displayID:g.displayID)
        return NativeTeachProof(selectionID:id,observation:observation,geometry:g)
    }
    func captureFocused()throws->NativeTeachProof{
        captured=nil
        let r=try refs(),id=UUID()
        let result=try proof(r,id:id,ignoredOverlay:nil)
        captured=(id,r);return result
    }
    func refresh(_ previous:NativeTeachProof,ignoredOverlay:UInt32?)throws->NativeTeachProof{
        guard let captured,captured.0==previous.selectionID,captured.1.target==previous.target else{throw TeachBlock.changed}
        return try proof(captured.1,id:captured.0,ignoredOverlay:ignoredOverlay)
    }
    func clearSelection(){captured=nil}
}

@MainActor protocol TeachOutlineSurface:AnyObject{
    // Actual own overlay window number, never an injected target window.
    var ownWindowID:UInt32?{get}
    func present(_ presentation:TeachPresentation)->Bool
    func clear()
}
private final class PassiveTeachPanel:NSPanel{
    override var canBecomeKey:Bool{false}
    override var canBecomeMain:Bool{false}
}
@MainActor final class AppKitTeachOutlineSurface:TeachOutlineSurface{
    private var panel:PassiveTeachPanel?
    private var view:TeachOutlineView?
    var ownWindowID:UInt32?{
        guard let number=panel?.windowNumber,number>0,number<=Int(UInt32.max),panel?.isVisible==true else{return nil}
        return UInt32(number)
    }
    func present(_ presentation:TeachPresentation)->Bool{
        clear()
        let a=presentation.actionFrame
        guard a.valid,a==presentation.viewport else{return false}
        let r=NSRect(x:a.x,y:a.y,width:a.width,height:a.height)
        let p=PassiveTeachPanel(contentRect:r,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        p.isOpaque=false;p.backgroundColor = .clear;p.hasShadow=false
        p.ignoresMouseEvents=true;p.isFloatingPanel=true
        p.level = .floating // normal floating level, not above modal/security surfaces
        p.collectionBehavior=[.moveToActiveSpace,.transient,.ignoresCycle]
        p.hidesOnDeactivate=false;p.isMovable=false
        let v=TeachOutlineView(frame:NSRect(origin:.zero,size:r.size))
        v.update(presentation);p.contentView=v
        panel=p;view=v
        // Only our overlay ordered front, never another app or key window.
        p.orderFrontRegardless()
        guard ownWindowID != nil else{clear();return false}
        return true
    }
    func clear(){view?.update(nil);panel?.orderOut(nil);view=nil;panel=nil}
}

@MainActor final class NativeTeachHost {
    private(set) var session=NativeTeachSession()
    private let probe:TeachProofProviding
    private let surface:TeachOutlineSurface
    private let held:()->Bool
    private let now:()->Date
    private let motion:()->Bool
    private var timer:Timer?
    private var workspaceObservers:[NSObjectProtocol]=[]
    private var observers:[NSObjectProtocol]=[]
    private let automaticTimer:Bool
    private(set) var message="Teach Mode: select a focused field from the menu."
    init(probe:TeachProofProviding,surface:TeachOutlineSurface,held:@escaping()->Bool,
         now:@escaping()->Date={Date()},motion:@escaping()->Bool={NSWorkspace.shared.accessibilityDisplayShouldReduceMotion},
         observeSystemEvents:Bool=true) {
        self.probe=probe;self.surface=surface;self.held=held;self.now=now;self.motion=motion
        automaticTimer=observeSystemEvents
        if observeSystemEvents {registerNotifications()}
    }
    private func registerNotifications(){
        let nc=NSWorkspace.shared.notificationCenter
        let all:[Notification.Name]=[NSWorkspace.willSleepNotification,NSWorkspace.screensDidSleepNotification,NSWorkspace.activeSpaceDidChangeNotification]
        for name in all{
            workspaceObservers.append(nc.addObserver(forName:name,object:nil,queue:.main){[weak self]_ in
                MainActor.assumeIsolated { self?.clearAll(reason:"Desktop changed; select again.") }
            })
        }
        workspaceObservers.append(nc.addObserver(forName:NSWorkspace.didActivateApplicationNotification,object:nil,queue:.main){[weak self]_ in
            // Pending reviewed target can be returned to explicitly; active
            // outline is immediately cleared on focus transition.
            MainActor.assumeIsolated { self?.focusChanged() }
        })
        workspaceObservers.append(nc.addObserver(forName:NSWorkspace.didTerminateApplicationNotification,object:nil,queue:.main){[weak self]_ in
            MainActor.assumeIsolated { self?.focusChanged() }
        })
        observers.append(NotificationCenter.default.addObserver(forName:NSApplication.didChangeScreenParametersNotification,object:nil,queue:.main){[weak self]_ in
            MainActor.assumeIsolated { self?.clearAll(reason:"Display changed; select again.") }
        })
    }
    func focusChanged(){
        if session.active != nil {clearAll(reason:"Focus changed; outline removed.")}
    }
    func selectFocused()->NativeTeachProof?{
        clearAll(reason:"Review focused field.")
        guard !held() else{message="Held; no outline.";return nil}
        do {
            let proof=try probe.captureFocused()
            guard session.select(proof,now:now()) else{throw TeachBlock.stale}
            message="Review exact selected field. No action will be executed."
            return proof
        }catch{
            clearAll(reason:"No verified field/region. Use manual text guidance.")
            return nil
        }
    }
    func approve(selectionID:UUID,instruction:String,userConfirmed:Bool)->Bool{
        guard !held(),session.approve(selectionID:selectionID,instruction:instruction,userConfirmed:userConfirmed,now:now()) else{
            clearAll(reason:"Selection expired or not reviewed. Select again.")
            return false
        }
        message="Reviewed once. Return to that exact focused field and choose Show Reviewed Outline."
        timer?.invalidate()
        if automaticTimer {
            let t=Timer(timeInterval:30,repeats:false){[weak self]_ in MainActor.assumeIsolated{
                self?.clearAll(reason:"Reviewed selection expired; select again.")
            }}
            timer=t;RunLoop.main.add(t,forMode:.common)
        }
        return true
    }
    @discardableResult func showReviewed()->Bool{
        clearActive(reason:"Review required.")
        guard !held(),let approved=session.reviewed else{
            clearAll(reason:"No fresh reviewed target. Use manual text guidance.")
            return false
        }
        do{
            let fresh=try probe.refresh(approved.proof,ignoredOverlay:nil)
            guard !held() else{throw TeachBlock.unsafe}
            let p=try session.show(fresh:fresh,reduceMotion:motion(),now:now())
            guard surface.present(p),surface.ownWindowID != nil else{throw TeachBlock.invalidRegion}
            message="Outline shown briefly. No input executed."
            if automaticTimer {
                let t=Timer(timeInterval:0.10,repeats:true){[weak self]_ in MainActor.assumeIsolated{self?.revalidateOnce()}}
                timer=t;RunLoop.main.add(t,forMode:.common)
            }
            return true
        }catch{
            clearAll(reason:"Verified target changed, expired, or unavailable. No outline; use manual guidance.")
            return false
        }
    }
    func revalidateOnce(){
        guard !held(),let active=session.active,let p=session.presentation,now()<=p.expiresAt,
              let own=surface.ownWindowID else{
            clearAll(reason:"Outline expired or no longer verified.");return
        }
        // A potentially slow AX observation must not leave an unverified
        // rectangle visible. Suspend our own outline before observation, then
        // re-present only for the remainder of the original bounded expiry.
        surface.clear()
        do{
            let fresh=try probe.refresh(active,ignoredOverlay:own)
            guard !held(),session.revalidate(fresh,now:now()),let verified=session.presentation,
                  surface.present(verified),surface.ownWindowID != nil else{throw TeachBlock.changed}
        }catch{clearAll(reason:"Target or geometry changed; outline removed.")}
    }
    private func clearActive(reason:String){timer?.invalidate();timer=nil;surface.clear();session.clearActive();message=reason}
    func clearAll(reason:String="Teach Mode cleared."){
        clearActive(reason:reason);session.clearAll();probe.clearSelection()
    }
    func shutDown(){
        clearAll()
        for o in workspaceObservers{NSWorkspace.shared.notificationCenter.removeObserver(o)}
        for o in observers{NotificationCenter.default.removeObserver(o)}
        workspaceObservers=[];observers=[]
    }
}

private struct TeachReviewView:View{
    let proof:NativeTeachProof?
    let status:String
    let approve:(UUID,String)->Bool
    let cancel:()->Void
    @State private var instruction=""
    @State private var confirmed=false
    @State private var note=""
    @State private var armed=false
    var body:some View{
        VStack(alignment:.leading,spacing:12){
            Text("Teach Mode").font(.title2.weight(.semibold))
            Text("Passive guidance · no clicks or keyboard input").font(.subheadline).foregroundStyle(.secondary)
            if let p=proof{
                let g=p.geometry
                VStack(alignment:.leading,spacing:5){
                    Text("Exact selected field").font(.headline)
                    Text("App: \(p.target.bundleID) · PID \(p.target.pid)")
                    Text("Window: \(p.target.windowID)")
                    Text("Surface: \(p.target.surfaceID)")
                    Text("Field: \(p.target.elementID)")
                    Text("Display \(g.displayID) · window \(g.windowID)")
                    Text("Region: x \(g.appKitAction.x), y \(g.appKitAction.y), \(g.appKitAction.width) × \(g.appKitAction.height) pt")
                }.font(.callout).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                    .padding(10).background(.quaternary,in:RoundedRectangle(cornerRadius:9))
                Text("Write the manual instruction shown here. A short outline can mark this field only if its exact target and visibility are still verified.")
                    .font(.callout).foregroundStyle(.secondary)
                TextEditor(text:$instruction).disabled(armed).frame(height:90).overlay(RoundedRectangle(cornerRadius:8).stroke(.quaternary,lineWidth:1))
                    .accessibilityLabel("Manual guidance text")
                Toggle("I reviewed this exact field and region.",isOn:$confirmed).disabled(armed)
                HStack{
                    Button(armed ? "Close review" : "Cancel",action:cancel).keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Arm one outline"){
                        armed=approve(p.selectionID,instruction)
                        note=armed ? "Return to the exact field, then choose Show Reviewed Outline in the menu. Clear Teach Mode cancels this approval."
                            : "Selection expired or cannot be verified. Select again."
                    }.disabled(armed || !confirmed || instruction.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || instruction.utf8.count>512)
                }
            }else{
                Text("No verified native field. Screen capture, generic visual targeting and automatic interaction are unavailable.")
                    .font(.callout).foregroundStyle(.secondary)
                Text("Manual guidance").font(.headline)
                TextEditor(text:$instruction).frame(height:110).overlay(RoundedRectangle(cornerRadius:8).stroke(.quaternary,lineWidth:1))
                    .accessibilityLabel("Write manual steps without an outline")
                Text("Keep these steps visible locally; no target is highlighted, and nothing is executed.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Close",action:cancel).keyboardShortcut(.cancelAction)
            }
            if !note.isEmpty{Text(note).font(.callout)}
            Text(status).font(.caption).foregroundStyle(.secondary)
            Text("To select a different field: focus it yourself, then choose Teach: Select Focused Field from the menu. If identity or geometry is unknown, SoloDive will not draw an outline.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(18).frame(minWidth:400)
    }
}
@MainActor final class TeachReviewWindowController:NSWindowController,NSWindowDelegate{
    private let onClose:()->Void
    init(proof:NativeTeachProof?,status:String,approve:@escaping(UUID,String)->Bool,onClose:@escaping()->Void={}){
        self.onClose=onClose
        let size=NSScreen.main?.visibleFrame.size ?? NSSize(width:570,height:570)
        let w=NSWindow(contentRect:NSRect(x:0,y:0,width:min(560,max(400,size.width-60)),height:min(570,max(390,size.height-60))),
            styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
        super.init(window:w)
        w.title="SoloDive · Teach Mode";w.contentMinSize=NSSize(width:400,height:350)
        w.isReleasedWhenClosed=false;w.delegate=self;w.center()
        // This review window is opened only by an explicit user menu action.
        // It is not the outline; it contains no interaction with another app.
        w.contentViewController=NSHostingController(rootView:ScrollView {
            TeachReviewView(proof:proof,status:status,approve:approve,cancel:{[weak self] in self?.close()})
        })
    }
    required init?(coder:NSCoder){fatalError("Teach review is not restored")}
    func windowWillClose(_ notification:Notification){onClose()}
}
