import Foundation

private let endpointURL="https://shared-executor.example.invalid/mcp"
private let fixtureArgs=Data(#"{"q":"synthetic"}"#.utf8)

// Entirely injected transport, no filesystem/network/executable. Bounded
// semaphores prove exact ownership while a worker is in flight.
final class SharedFixtureTransport:MCPWireTransport {
    let binding=MCPTransportBinding.https(url:endpointURL,redirected:false)
    private let lock=NSLock()
    private var methods:[String]=[]
    private var cancelled=false
    private var blockMethod:String?
    private var failMethod:String?
    private(set) var entered=DispatchSemaphore(value:0)
    private var proceed=DispatchSemaphore(value:0)
    init(block:String?=nil,fail:String?=nil){blockMethod=block;failMethod=fail}
    func setBlock(_ method:String?) {
        lock.lock();blockMethod=method;entered=DispatchSemaphore(value:0);proceed=DispatchSemaphore(value:0);lock.unlock()
    }
    func setFail(_ method:String?) {lock.lock();failMethod=method;lock.unlock()}
    func release(){proceed.signal()}
    var observed:[String] {lock.lock();defer{lock.unlock()};return methods}
    func exchange(_ request:MCPWireRequest,deadline:Date)throws->MCPWireResponse {
        lock.lock()
        guard !cancelled else{lock.unlock();throw MCPWireFailure.cancelled}
        methods.append(request.method)
        let shouldBlock=blockMethod==request.method,shouldFail=failMethod==request.method
        let enter=entered,continueSignal=proceed
        lock.unlock()
        if shouldBlock {
            enter.signal()
            guard continueSignal.wait(timeout:.now()+3) == .success else{throw MCPWireFailure.timeout}
        }
        lock.lock();let wasCancelled=cancelled;lock.unlock()
        if wasCancelled {throw MCPWireFailure.cancelled}
        if shouldFail {throw MCPWireFailure.timeout}
        guard let id=request.id else{return .init(message:nil,sessionID:nil)}
        let result:[String:Any]
        switch request.method {
        case "server/discover":result=["resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":["tools":[:]]]
        case "tools/list":result=["resultType":"complete","tools":[["name":"fixture.read","annotations":["readOnlyHint":true],
            "inputSchema":["type":"object","properties":["q":["type":"string"]],"required":["q"],"additionalProperties":false]]]]
        case "tools/call":result=["resultType":"complete","content":[["type":"text","text":"fixture result"]],"isError":false]
        default:throw MCPWireFailure.unsupportedCapability
        }
        return .init(message:try MCPStrictJSON.encode(["jsonrpc":"2.0","id":id,"result":result]),sessionID:nil)
    }
    func cancel(){lock.lock();cancelled=true;let signal=proceed;lock.unlock();signal.signal()}
}

@main struct SharedExecutionTests {
    static var pass=0,fail=0
    static func check(_ name:String,_ result:Bool){if result{pass+=1;print("PASS \(name)")}else{fail+=1;print("FAIL \(name)")}}
    static func expect(_ name:String,_ body:()throws->Void){do{try body();check(name,false)}catch{check(name,true)}}

    static func gateCore() {
        let shared=SharedExecutionGate()
        check("initial shared idle",shared.snapshot.available&&shared.snapshot.active==nil)
        let a=shared.acquire(.mcpConnection)!
        check("connection lease owns executor",shared.snapshot.active == .mcpConnection && shared.acquire(.bubbleTask)==nil)
        check("pre-dispatch refusal releases",shared.finishWithoutAttempt(a)&&shared.snapshot.available)
        let b=shared.acquire(.bubbleTask)!
        check("old lease cannot release new",!shared.finishVerifiedTerminal(a)&&shared.snapshot.active == .bubbleTask)
        check("dispatch attempt recorded",shared.markAttempt(b))
        check("cannot claim predispatch after attempt",!shared.finishWithoutAttempt(b))
        check("unknown moves to exact latch",shared.markUnresolved(b)&&shared.snapshot.active==nil&&shared.snapshot.unresolved==[.bubbleTask])
        check("late terminal cannot clear unknown",!shared.finishVerifiedTerminal(b)&&shared.acquire(.mcpRead)==nil)
        check("wrong lease cannot reconcile",!shared.reconcile(a,evidence:.verifiedOwnedTerminal))
        check("exact verified reconciliation",shared.reconcile(b,evidence:.verifiedOwnedIdle)&&shared.snapshot.available)
        let c=shared.acquire(.mcpRead)!
        shared.pauseNewExecution()
        check("takeover cannot steal current lease",shared.snapshot.active == .mcpRead && shared.snapshot.userPaused)
        check("resume busy denied",!shared.resumeUserPause(userConfirmed:true))
        check("MCP owned verified completion",shared.finishVerifiedTerminal(c)&&shared.snapshot.userPaused)
        check("paused no new execution",shared.acquire(.bubbleTask)==nil && shared.snapshot.drained)
        check("resume requires explicit consent",!shared.resumeUserPause(userConfirmed:false))
        check("explicit drained resume",shared.resumeUserPause(userConfirmed:true)&&shared.snapshot.available)
        let d=shared.acquire(.bubbleTask)!
        let cleanup=shared.recordUnconfirmedLocalCleanup()
        check("unconfirmed idle cleanup does not steal Bubble lease",shared.snapshot.active == .bubbleTask && shared.snapshot.unresolved == [.mcpCleanup])
        check("current Bubble can settle while cleanup fault",shared.finishVerifiedTerminal(d) && !shared.snapshot.available)
        check("wrong reconciliation evidence rejected",!shared.reconcile(cleanup,evidence:.verifiedOwnedIdle))
        check("exact verified direct cleanup releases",shared.reconcile(cleanup,evidence:.verifiedOwnedLocalCleanup)&&shared.snapshot.available)
        // Real contention with 32 in-process contenders: no dual owner.
        final class Race: @unchecked Sendable {let lock=NSLock();var leases:[SharedExecutionLease]=[]}
        let race=Race()
        DispatchQueue.concurrentPerform(iterations:32){index in
            if let lease=shared.acquire(index%2==0 ? .bubbleTask:.mcpRead){
                race.lock.lock();race.leases.append(lease);race.lock.unlock()
            }
        }
        check("atomic cross-thread acquisition only one",race.leases.count==1)
        if let lease=race.leases.first {_=shared.finishWithoutAttempt(lease)}
    }

    static func runGate() {
        let shared=SharedExecutionGate(),gate=RunGate(sharedExecutionGate:shared)
        let m=shared.acquire(.mcpConnection)!
        check("RunGate refuses MCP active",!gate.canSubmit() && !gate.beginSubmitting(runTag:"task") && gate.activeRunTag==nil)
        _=shared.finishVerifiedTerminal(m)
        check("Bubble owns exact begin",gate.beginSubmitting(runTag:"task")&&shared.snapshot.active == .bubbleTask)
        check("manager cannot acquire while Bubble reserved",shared.acquire(.mcpConnection)==nil)
        gate.markCompleted(runTag:"foreign")
        check("wrong tag does not release",shared.snapshot.active == .bubbleTask)
        gate.selectRoute(.agent,tag:"task");gate.recordDispatchAttempt(tag:"task")
        gate.markBlocked(runTag:"task",reason:"fixture uncertain",uncertain:true)
        check("Agent unknown shared latch",shared.snapshot.unresolved==[.bubbleTask] && !gate.canSubmit())
        gate.markCompleted(runTag:"task")
        check("late exact completion not unknown unlock",!shared.snapshot.available)
        for state in [UpstreamAvailability.busy,.unknown,.notRunning] {gate.recoverAgentIdle(state)}
        check("nonverified backend idle not release",!shared.snapshot.available)
        gate.recoverAgentIdle(.idle)
        check("verified owned idle releases local lease",gate.canSubmit()&&shared.snapshot.available && gate.phase == .blocked(runTag:"task",reason:"fixture uncertain"))
        check("text begin",gate.beginSubmitting(runTag:"text"))
        gate.selectRoute(.text,tag:"text");gate.markExecuting(runTag:"text")
        gate.markCancelRequested();gate.markCancelLocalOnly(runTag:"text",reason:"remote uncertain")
        check("text unresolved until worker exits",!shared.snapshot.available)
        gate.resolveTextWorkerExit(tag:"wrong")
        check("wrong worker cannot release",!shared.snapshot.available)
        gate.resolveTextWorkerExit(tag:"text")
        check("exact worker drained local only",shared.snapshot.available && gate.canSubmit() && gate.phase == .cancelLocalOnly(runTag:"text",reason:"remote uncertain"))
        check("native begin",gate.beginSubmitting(runTag:"native"))
        gate.selectRoute(.local,tag:"native");gate.recordDispatchAttempt(tag:"native")
        gate.markBlocked(runTag:"native",reason:"launch uncertain",uncertain:true)
        check("native user assertion denied",!gate.resolveLocalLaunchAfterReview(tag:"native",verifiedDrained:false,userReviewed:true))
        check("native wrong tag denied",!gate.resolveLocalLaunchAfterReview(tag:"other",verifiedDrained:true,userReviewed:true))
        check("native reviewed exact drained release",gate.resolveLocalLaunchAfterReview(tag:"native",verifiedDrained:true,userReviewed:true)&&shared.snapshot.available)
        // Takeover while unrelated MCP owns execution pauses new work only.
        let active=shared.acquire(.mcpRead)!
        var takeover=ExplicitTakeoverInterlock()
        check("takeover unrelated active MCP pause only",takeover.takeOver(gate:gate) == .pauseOnly && shared.snapshot.active == .mcpRead)
        check("R18 resume cannot steal MCP lease",!takeover.resumeForNewRequest(userConfirmed:true,gate:gate))
        _=shared.finishVerifiedTerminal(active)
        check("R18 resume after drain explicitly",takeover.resumeForNewRequest(userConfirmed:true,gate:gate)&&gate.canSubmit())
        check("reset fixture begin",gate.beginSubmitting(runTag:"reset"))
        gate.recordDispatchAttempt(tag:"reset")
        gate.reset()
        check("tracker reset never clears actual unknown lease",shared.snapshot.unresolved==[.bubbleTask] && !gate.canSubmit())
        gate.confirmUpstreamIdle()
        check("reset lost exact tag cannot guess terminal",!shared.snapshot.available)
    }

    static func fixtureBridge(_ shared:SharedExecutionGate,_ transport:SharedFixtureTransport)throws->(MCPManagerBridge,MCPProfile) {
        let initial=MCPProfile(label:"Synthetic",endpoint:.https(url:endpointURL,requiresCredential:false))
        var configuration=MCPConfiguration();try configuration.add(initial);try configuration.setEnabled(initial.id,enabled:true)
        let p=configuration.profiles[0]
        let snapshot=MCPManagerSnapshot(configuration:configuration,scopes:[p.id:MCPUserScope(mode:.readOnly,toolNames:["fixture.read"])])
        let bridge=MCPManagerBridge(executionGate:shared,fixtureConnect:{adapter,permit,era,_ in
            try adapter.connectFixture(permit,era:era,transport:transport)
        })
        try bridge.synchronize(snapshot)
        return (bridge,p)
    }
    static func prepare(_ bridge:MCPManagerBridge,_ profile:MCPProfile)throws->MCPConnectionReview {
        try bridge.prepareConnection(profileID:profile.id,revision:profile.revision,era:.modern,
                                     localFileInspectionApproved:false,expectedGeneration:bridge.reviewGeneration())
    }

    static func crossRuntime()throws {
        let shared=SharedExecutionGate(),gate=RunGate(sharedExecutionGate:shared)
        let transport=SharedFixtureTransport()
        let (bridge,p)=try fixtureBridge(shared,transport)
        check("initial manager open idle no lease",bridge.viewState().sharedExecution.available && transport.observed.isEmpty)
        check("Bubble begin for manager refusal",gate.beginSubmitting(runTag:"B1"))
        expect("manager cannot review/execute while owned task active"){_ = try prepare(bridge,p)}
        check("refusal no fixture wire",transport.observed.isEmpty)
        gate.markCompleted(runTag:"B1")
        var review=try prepare(bridge,p)
        check("connection review itself owns no lease",shared.snapshot.available)
        check("Bubble acquired while review pending",gate.beginSubmitting(runTag:"B2"))
        expect("confirmation rechecks gate and refuses after race"){try bridge.confirmConnection(review,userConfirmedExactReview:true)}
        check("stale approval zero wire",transport.observed.isEmpty)
        gate.markCompleted(runTag:"B2")
        review=try prepare(bridge,p)
        transport.setBlock("server/discover")
        let done=DispatchSemaphore(value:0),connectReview=review
        DispatchQueue.global().async {defer{done.signal()};try? bridge.confirmConnection(connectReview,userConfirmedExactReview:true)}
        check("actual fixture connect in flight",transport.entered.wait(timeout:.now()+2) == .success)
        check("actual connecting blocks Bubble",shared.snapshot.active == .mcpConnection && !gate.beginSubmitting(runTag:"during-connect"))
        transport.release()
        check("connect callback completes",done.wait(timeout:.now()+4) == .success)
        check("tested idle connection no execution lease",bridge.viewState().state == .connected && shared.snapshot.available)
        check("Bubble can work while idle MCP connected",gate.beginSubmitting(runTag:"B3"))
        expect("idle connected manager cannot review read during Bubble task"){_ = try bridge.prepareRead(tool:"fixture.read",argumentsText:#"{"q":"synthetic"}"#)}
        gate.markCompleted(runTag:"B3")
        let pending=try bridge.prepareRead(tool:"fixture.read",argumentsText:#"{"q":"synthetic"}"#)
        check("read review does not reserve execution",shared.snapshot.available)
        check("Bubble started after read review",gate.beginSubmitting(runTag:"B4"))
        let before=transport.observed.count
        expect("read confirmation collision zero dispatch"){try bridge.confirmRead(pending,userConfirmedExactReview:true)}
        check("collision leaves true MCP idle and no wire",bridge.viewState().state == .connected && transport.observed.count==before)
        gate.markCompleted(runTag:"B4")
        transport.setBlock("tools/call")
        let actual=try bridge.prepareRead(tool:"fixture.read",argumentsText:#"{"q":"synthetic"}"#)
        let doneRead=DispatchSemaphore(value:0)
        DispatchQueue.global().async{defer{doneRead.signal()};try? bridge.confirmRead(actual,userConfirmedExactReview:true)}
        check("observed actual read in flight",transport.entered.wait(timeout:.now()+2) == .success)
        check("actual read blocks Bubble",shared.snapshot.active == .mcpRead && !gate.beginSubmitting(runTag:"during-read"))
        transport.release()
        check("read callback completes",doneRead.wait(timeout:.now()+4) == .success)
        check("verified tool response releases lease",bridge.viewState().state == .connected && bridge.viewState().result.contains("fixture result") && shared.snapshot.available)
        // User takeover while only idle connection exists prevents new call,
        // does not disconnect it. Explicit drained resume restores availability.
        var takeover=ExplicitTakeoverInterlock()
        check("takeover idle connection pause only",takeover.takeOver(gate:gate) == .pauseOnly && bridge.viewState().state == .connected)
        expect("paused manager cannot review read"){_ = try bridge.prepareRead(tool:"fixture.read",argumentsText:#"{"q":"synthetic"}"#)}
        check("explicit resumed after idle",takeover.resumeForNewRequest(userConfirmed:true,gate:gate))
        transport.setBlock(nil);transport.setFail("tools/call")
        let uncertain=try bridge.prepareRead(tool:"fixture.read",argumentsText:#"{"q":"synthetic"}"#)
        expect("actual uncertain read fails without replay"){try bridge.confirmRead(uncertain,userConfirmedExactReview:true)}
        check("MCP unknown blocks Bubble",shared.snapshot.unresolved == [.mcpRead] && bridge.viewState().held && !gate.beginSubmitting(runTag:"unknown"))
        gate.reset();gate.confirmUpstreamIdle()
        check("Bubble reset/idle cannot release MCP unknown",shared.snapshot.unresolved == [.mcpRead])
        bridge.requestStop()
        check("manager Stop cannot clear unknown",shared.snapshot.unresolved == [.mcpRead])
    }

    static func main(){
        let done=DispatchSemaphore(value:0)
        DispatchQueue.global().async{
            do{gateCore();runGate();try crossRuntime()}
            catch{print("FAIL unexpected \(type(of:error))");fail+=1}
            done.signal()
        }
        done.wait();print("PASS=\(pass) FAIL=\(fail)");exit(fail==0 ? 0:1)
    }
}
