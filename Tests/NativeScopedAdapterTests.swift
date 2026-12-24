import Foundation
import AppKit

@MainActor final class FakeWorkspace: NativeWorkspaceProbing {
    var apps: [NativeProcessIdentity]? = []
    var diskID: String? = "org.example.fixture"
    var front: pid_t? = 21
    var launches = 0
    var pending: (@MainActor (NativeProcessIdentity?) -> Void)?
    func bundleID(at path: String) -> String? { diskID }
    func running(expectedID:String) -> [NativeProcessIdentity]? { apps?.filter{$0.bundleID == expectedID} }
    func foregroundPID() -> pid_t? { front }
    func openBackground(path:String,completion:@escaping @MainActor (NativeProcessIdentity?)->Void) {
        launches += 1; pending = completion
    }
}

@MainActor final class FakeField: NativeFieldProbing {
    var observations: [NativeFieldSnapshot] = []
    var observed = 0
    var focused = 0
    var effect: CapabilityOutcome = .verifiedApplied
    func observe(_ target: CapabilityTarget) throws -> NativeFieldSnapshot {
        observed += 1
        guard !observations.isEmpty else { throw NativeScopeError.unknown }
        return observations.removeFirst()
    }
    func focus(_ snapshot: NativeFieldSnapshot) -> CapabilityOutcome { focused += 1; return effect }
}

@main @MainActor enum NativeScopedAdapterTests {
    static func main() {
        var pass=0; var fail:[String]=[]
        func c(_ name:String,_ ok:Bool) { if ok {pass += 1; print("PASS \(name)")} else {fail.append(name);print("FAIL \(name)")} }
        let id="org.example.fixture",path="/Applications/SoloDiveFixtureFake.app"
        let process=NativeProcessIdentity(bundleID:id,path:path,pid:44,launchDate:Date(timeIntervalSince1970:100))
        let other=NativeProcessIdentity(bundleID:id,path:path,pid:44,launchDate:Date(timeIntervalSince1970:101))
        c("PID reused different incarnation",process.incarnation != other.incarnation)
        c("same observed launch stable",process.incarnation == process.incarnation)
        let w=FakeWorkspace(); var hold=false
        let launch=NativeLaunchExecutor(probe:w,held:{hold})
        func approval(_ appPath:String=path, _ bundleID:String=id)->ReviewedNativeApp {ReviewedNativeApp(approvalID:UUID(),path:appPath,bundleID:bundleID)}
        c("Agent upstream requires explicit dedicated menu",!approval("/Applications/Agent!.app","Agent.app.toddbruss").valid)
        var result:NativeLaunchResult?
        let a=approval()
        launch.launch(a){result=$0}
        c("explicit launch one call",w.launches == 1 && result == nil)
        launch.launch(approval()){result=$0}
        c("no concurrent launch",result == .blocked(.alreadyUsed) && w.launches == 1)
        w.apps=[process];w.pending?(process)
        c("fresh exact callback verified",result == .launched(process))
        launch.launch(a){result=$0}
        c("same approval never replay",result == .blocked(.alreadyUsed) && w.launches == 1)
        launch.launch(approval()){result=$0}
        c("existing exact reuse no launch",result == .reused(process) && w.launches == 1)
        w.apps=[process,other]
        launch.launch(approval()){result=$0}
        c("duplicate instances blocked",result == .blocked(.ambiguous) && w.launches == 1)
        w.apps=nil
        launch.launch(approval()){result=$0}
        c("unobservable app identity blocks",result == .blocked(.unknown) && w.launches == 1)
        w.apps=[];hold=true
        launch.launch(approval()){result=$0}
        c("hold no launch",result == .blocked(.held) && w.launches == 1)
        hold=false
        launch.launch(approval("/tmp/untrusted.app")){result=$0}
        c("unapproved location blocked",result == .blocked(.invalidSelection) && w.launches == 1)
        w.diskID="other"
        launch.launch(approval()){result=$0}
        c("wrong disk ID blocked",result == .blocked(.invalidSelection))
        w.diskID=id;w.apps=[];w.front=nil
        launch.launch(approval()){result=$0}
        c("unknown front blocks",result == .blocked(.unknown) && w.launches == 1)
        w.front=21
        launch.launch(approval()){result=$0};hold=true;w.apps=[process];w.pending?(process)
        c("hold during launch no false success",result == .blocked(.uncertainEffect) && w.launches == 2)
        hold=false;w.apps=[];w.front=21
        launch.launch(approval()){result=$0};w.apps=[other];w.pending?(process)
        c("PID reuse during callback unknown",result == .blocked(.uncertainEffect) && w.launches == 3)
        w.apps=[];w.front=21
        launch.launch(approval()){result=$0};w.apps=[process];w.front=44;w.pending?(process)
        c("unexpected activation unknown no hide",result == .blocked(.uncertainEffect) && w.launches == 4)

        let timeoutProbe=FakeWorkspace()
        var fireTimeout:(@MainActor ()->Void)?
        let timed=NativeLaunchExecutor(probe:timeoutProbe,held:{false},scheduleTimeout:{fireTimeout=$0})
        var timedResult:NativeLaunchResult?
        var timedCallbacks=0
        timed.launch(approval()){timedResult=$0;timedCallbacks += 1}
        fireTimeout?()
        c("bounded timeout unknown",timedResult == .blocked(.uncertainEffect) && timedCallbacks == 1)
        timed.launch(approval()){timedResult=$0}
        c("timed-out launch keeps interlock until callback",timedResult == .blocked(.alreadyUsed) && timeoutProbe.launches == 1)
        timeoutProbe.apps=[process];timeoutProbe.pending?(process)
        c("late callback never double delivers",timedCallbacks == 1)
        let target=CapabilityTarget(bundleID:id,pid:44,processIncarnation:process.incarnation,windowID:"window",surfaceID:"document",elementID:"field")
        let now=Date(timeIntervalSince1970:200)
        func snap(_ t:CapabilityTarget=target,role:String=kAXTextFieldRole,focus:Bool=false,modal:Bool=false,unique:Bool=true,gen:UInt64=1,front:pid_t=44,at:Date=now,oid:UUID=UUID())->NativeFieldSnapshot {
            NativeFieldSnapshot(observation:CapabilityObservation(target:t,observationID:oid,observedAt:at,uiGeneration:gen,foregroundPID:front,
                uniqueTarget:unique,blockedByModalOrSystemUI:modal,appScoped:true,windowFrame:nil,actionFrame:nil,frameID:nil,displayID:nil),
                role:role,focused:focus,handle:UUID())
        }
        let f=FakeField(); let field=NativeFieldExecutor(probe:f,held:{hold},now:{now})
        func action(_ kind:ReviewedFieldAction.Kind = .focus,_ consent:Bool=true)->ReviewedFieldAction {
            ReviewedFieldAction(approvalID:UUID(),target:target,kind:kind,explicitConsent:consent)
        }
        f.observations=[snap(),snap()]
        c("read-only inspect returns metadata",field.perform(action(.inspect)) == .inspected(role:kAXTextFieldRole,focused:false) && f.focused == 0)
        f.observations=[snap(),snap()]
        let exact=action()
        c("one exact app-local focus",field.perform(exact) == .focused && f.focused == 1)
        c("duplicate action refused",field.perform(exact) == .blocked(.alreadyUsed) && f.focused == 1)
        f.observations=[snap(),snap(focus:true)]
        c("already focused no side effect",field.perform(action()) == .alreadyFocused && f.focused == 1)
        f.observations=[snap(role:"AXSecureTextField"),snap()]
        c("secure role blocked",field.perform(action()) == .blocked(.unsafeSurface) && f.focused == 1)
        f.observations=[snap(modal:true),snap()]
        c("modal blocked",field.perform(action()) == .blocked(.changed) && f.focused == 1)
        f.observations=[snap(unique:false),snap()]
        c("ambiguous field blocked",field.perform(action()) == .blocked(.changed) && f.focused == 1)
        f.observations=[snap(),snap(gen:2)]
        c("generation drift blocked",field.perform(action()) == .blocked(.changed) && f.focused == 1)
        let changed=CapabilityTarget(bundleID:id,pid:44,processIncarnation:process.incarnation,windowID:"window",surfaceID:"otherDoc",elementID:"field")
        f.observations=[snap(),snap(changed)]
        c("surface changed blocked",field.perform(action()) == .blocked(.changed) && f.focused == 1)
        f.observations=[snap(),snap(front:21)]
        c("foreground changed blocked",field.perform(action()) != .focused && f.focused == 1)
        let same=UUID();f.observations=[snap(oid:same),snap(oid:same)]
        c("same observation rejected",field.perform(action()) == .blocked(.changed) && f.focused == 1)
        f.observations=[snap(at:now.addingTimeInterval(-1)),snap()]
        c("stale observation rejected",field.perform(action()) == .blocked(.changed) && f.focused == 1)
        hold=true;f.observations=[snap(),snap()]
        c("held field zero action",field.perform(action()) == .blocked(.held) && f.focused == 1)
        hold=false
        c("no consent zero action",field.perform(action(.focus,false)) == .blocked(.noConsent) && f.focused == 1)
        f.observations=[snap(),snap()];f.effect = .unknownEffect
        let uncertain=action()
        c("uncertain focus reports unknown",field.perform(uncertain) == .blocked(.uncertainEffect) && f.focused == 2)
        c("uncertain cannot replay same approval",field.perform(uncertain) == .blocked(.alreadyUsed) && f.focused == 2)
        let source=(try? String(contentsOfFile:"Sources/Bubble/NativeScopedAdapter.swift",encoding:.utf8)) ?? ""
        c("no global event injection",!source.isEmpty && !source.contains("CGEvent") && !source.contains("AXUIElementPerformAction"))
        c("no value read/write",!source.contains("kAXValueAttribute") && source.components(separatedBy:"AXUIElementSetAttributeValue").count == 2)
        c("local focus only",source.contains("AXUIElementSetAttributeValue(el,kAXFocusedAttribute"))
        c("actual background opener configuration",source.contains("config.activates = false") && source.contains("config.createsNewApplicationInstance = false"))
        print("PASS=\(pass) FAIL=\(fail.count) \(fail)");exit(fail.isEmpty ? 0:1)
    }
}
