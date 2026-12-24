// Native window's actual user-action bridge exercised without creating NSApp
// or any desktop window. Every remote URL intercepted by URLProtocol; no real
// Keychain access. Uses real local configuration editor+validated persistence.
import Foundation
import CryptoKit

private let endpointURL="https://bridge.example.invalid/mcp"
final class BridgeFixtureURLProtocol:URLProtocol {
    static let lock=NSLock()
    static var requests:[URLRequest]=[]
    static var failCall=false
    static var stallCall=false
    static var callStarted=DispatchSemaphore(value:0)
    static func reset(fail:Bool=false,stall:Bool=false){
        lock.lock();requests=[];failCall=fail;stallCall=stall;callStarted=DispatchSemaphore(value:0);lock.unlock()
    }
    static func count()->Int {lock.lock();defer{lock.unlock()};return requests.count}
    override class func canInit(with request:URLRequest)->Bool {true} // intercept ALL, not network
    override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
    override func startLoading() {
        Self.lock.lock();Self.requests.append(request);let fail=Self.failCall;let stall=Self.stallCall;Self.lock.unlock()
        var body=request.httpBody
        if body==nil,let stream=request.httpBodyStream {
            stream.open();defer{stream.close()}
            var result=Data(),buf=[UInt8](repeating:0,count:4096)
            while true {
                let n=stream.read(&buf,maxLength:buf.count)
                if n<=0{break}
                guard result.count+n<=MCPStrictJSON.limit else{client?.urlProtocol(self,didFailWithError:URLError(.dataLengthExceedsMaximum));return}
                result.append(contentsOf:buf.prefix(n))
            }
            body=result
        }
        guard request.url?.absoluteString==endpointURL,let body,let json=try? MCPStrictJSON.object(body),
              let id=json["id"] as? String,let method=json["method"] as? String else {
            client?.urlProtocol(self,didFailWithError:URLError(.badURL));return
        }
        let schema:[String:Any]=["type":"object","properties":["q":["type":"string"]],"required":["q"],"additionalProperties":false]
        let response:[String:Any]
        var status=200
        switch method {
        case "server/discover":
            response=["resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":["tools":[:]]]
        case "tools/list":
            response=["resultType":"complete","tools":[
                ["name":"fixture.read","annotations":["readOnlyHint":true],"inputSchema":schema],
                ["name":"fixture.outside","annotations":["readOnlyHint":true],"inputSchema":schema],
                ["name":"fixture.write","annotations":["readOnlyHint":false],"inputSchema":schema],
                ["name":"fixture.unsupported","annotations":["readOnlyHint":true],"inputSchema":["type":"object","additionalProperties":true]]
            ]]
        case "tools/call":
            guard let params=json["params"] as? [String:Any],params["name"] as? String=="fixture.read",
                  let args=params["arguments"] as? [String:Any],args["q"] as? String=="synthetic" else{
                client?.urlProtocol(self,didFailWithError:URLError(.badServerResponse));return
            }
            if stall {Self.callStarted.signal();return}
            response=["resultType":"complete","isError":false,"content":[["type":"text","text":"observed fixture result"]]]
            if fail {status=500}
        default:client?.urlProtocol(self,didFailWithError:URLError(.badServerResponse));return
        }
        let data=try! MCPStrictJSON.encode(["jsonrpc":"2.0","id":id,"result":response])
        let http=HTTPURLResponse(url:request.url!,statusCode:status,httpVersion:"HTTP/1.1",headerFields:["Content-Type":"application/json"])!
        client?.urlProtocol(self,didReceive:http,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading(){}
}

final class FixtureVault:MCPSecretVault {
    var values:[String:String]=[:]
    func save(_ secret:String,account:String)->Bool {values[account]=secret;return true}
    func remove(account:String)->Bool {values[account]=nil;return true}
}
final class LookupBox {
    var accounts:[String]=[]
}

@main struct BridgeTests {
    static var pass=0,fail=0
    static func check(_ name:String,_ ok:Bool){
        if ok{pass+=1;print("PASS \(name)")}else{fail+=1;print("FAIL \(name)")}
    }
    static func expect(_ name:String,_ body:()throws->Void){
        do{try body();check(name,false)}catch{check(name,true)}
    }

    static func sync(_ bridge:MCPManagerBridge,_ editor:MCPConfigurationEditor)throws {
        try bridge.synchronize(MCPManagerSnapshot.capture(editor:editor))
    }

    static func prepare(_ bridge:MCPManagerBridge,_ profile:MCPProfile,now:Date=Date())throws->MCPConnectionReview {
        try bridge.prepareConnection(profileID:profile.id,revision:profile.revision,era:.modern,
                                     localFileInspectionApproved:false,expectedGeneration:bridge.reviewGeneration(),now:now)
    }

    static func fixture(_ directory:URL,credential:Bool=false)throws->(MCPManagerBridge,MCPConfigurationEditor,MCPProfile,LookupBox) {
        let store=MCPManagerStore(directory:directory),vault=FixtureVault(),editor=MCPConfigurationEditor(store:store,vault:vault)
        let lookups=LookupBox()
        let bridge=MCPManagerBridge(fixtureConnect:{adapter,permit,era,_ in
            try adapter.connectHTTPFixture(permit,era:era,protocolClasses:[BridgeFixtureURLProtocol.self])
        },fixtureSecretLookup:{account in lookups.accounts.append(account);return "synthetic-test-only"})
        let scope=MCPUserScope(mode:.readOnly,toolNames:["fixture.read","fixture.unsupported","fixture.write"])
        let p=try editor.add(label:"Synthetic manager",endpoint:.https(url:endpointURL,requiresCredential:credential),scope:scope)
        try sync(bridge,editor)
        return (bridge,editor,p,lookups)
    }

    static func journey(_ directory:URL)throws {
        BridgeFixtureURLProtocol.reset()
        let (bridge,editor,p,keys)=try fixture(directory,credential:true)
        check("configuration alone no connection or credential read",BridgeFixtureURLProtocol.count()==0 && keys.accounts.isEmpty && bridge.viewState().state == .notConnected)
        expect("disabled profile cannot prepare"){_ = try prepare(bridge,p)}
        try editor.saveCredential(id:p.id,revision:p.revision,secret:"synthetic-test-only",userConfirmed:true)
        var current=editor.profiles[0]
        try editor.setEnabled(id:current.id,revision:current.revision,enabled:true,userConfirmed:true)
        current=editor.profiles[0]
        try sync(bridge,editor)
        let exact=try MCPManagerSnapshot.capture(editor:editor)
        check("saved exact enabled revision retained",exact.configuration.profiles[0]==current && current.enabled)
        check("enable and fake key save do not call",BridgeFixtureURLProtocol.count()==0 && keys.accounts.isEmpty)
        let gen=bridge.reviewGeneration();bridge.requestStop()
        expect("Stop before worker prevents preparation"){_ = try bridge.prepareConnection(profileID:current.id,revision:current.revision,era:.modern,localFileInspectionApproved:false,expectedGeneration:gen)}
        expect("stale revision cannot review"){_ = try prepare(bridge,p)}
        var review=try prepare(bridge,current)
        check("review text exact URL and upper bound",review.reviewText.contains(endpointURL) && review.reviewText.contains("fixture.read") && review.reviewText.contains("2026-07-28"))
        check("review not connected and zero wire",bridge.viewState().state == .reviewingConnection && BridgeFixtureURLProtocol.count()==0 && keys.accounts.isEmpty)
        bridge.rejectConnection(review)
        check("reject connection zero wire",bridge.viewState().state == .notConnected && BridgeFixtureURLProtocol.count()==0)
        review=try prepare(bridge,current)
        expect("false confirmation denies connection"){try bridge.confirmConnection(review,userConfirmedExactReview:false)}
        check("false confirmation zero wire",BridgeFixtureURLProtocol.count()==0)
        review=try prepare(bridge,current,now:Date().addingTimeInterval(-121))
        expect("expired review denied"){try bridge.confirmConnection(review,userConfirmedExactReview:true)}
        check("expired review zero wire",BridgeFixtureURLProtocol.count()==0)
        review=try prepare(bridge,current)
        try bridge.confirmConnection(review,userConfirmedExactReview:true)
        let observed=bridge.viewState()
        check("connection status actual response",observed.state == .connected && observed.status.contains("4 observed") && observed.tools.count==4)
        check("observed exact read-only candidate only",observed.tools.filter(\.callable).map(\.name)==["fixture.read"])
        check("unsupported schema explicit unavailable",observed.tools.first{$0.name=="fixture.unsupported"}?.reason=="Unsupported input/output schema")
        check("outside scope explicit unavailable",observed.tools.first{$0.name=="fixture.outside"}?.reason=="Outside saved allow-list")
        check("non-read-only unavailable",observed.tools.first{$0.name=="fixture.write"}?.reason=="Server did not declare read-only")
        check("authorized test only two actual fixture requests",BridgeFixtureURLProtocol.count()==2)
        check("only exact account looked up after confirmation",keys.accounts.count==2 && Set(keys.accounts)==[current.keychainAccount!])
        expect("connection review one-shot"){try bridge.confirmConnection(review,userConfirmedExactReview:true)}
        check("stale confirm cannot lie disconnect",bridge.viewState().state == .connected && BridgeFixtureURLProtocol.count()==2)
        expect("outside tool selection denied"){_ = try bridge.prepareRead(tool:"fixture.outside",argumentsText:#"{"q":"synthetic"}"#)}
        expect("mutation tool selection denied"){_ = try bridge.prepareRead(tool:"fixture.write",argumentsText:#"{"q":"synthetic"}"#)}
        expect("unsupported tool selection denied"){_ = try bridge.prepareRead(tool:"fixture.unsupported",argumentsText:"{}")}
        expect("invalid JSON duplicate keys"){_ = try bridge.prepareRead(tool:"fixture.read",argumentsText:#"{"q":"one","q":"two"}"#)}
        expect("schema mismatched args"){_ = try bridge.prepareRead(tool:"fixture.read",argumentsText:#"{"q":2}"#)}
        expect("credential-like args denied"){_ = try bridge.prepareRead(tool:"fixture.read",argumentsText:#"{"q":"password: synthetic-not-real"}"#)}
        check("all invalid previews zero wire",BridgeFixtureURLProtocol.count()==2)
        var call=try bridge.prepareRead(tool:"fixture.read",argumentsText:" { \"q\" : \"synthetic\" } ")
        check("canonical arguments exact preview",String(decoding:call.canonicalArguments,as:UTF8.self)==#"{"q":"synthetic"}"# && call.reviewText.contains(endpointURL) && call.reviewText.contains("fixture.read"))
        check("review no tool call",bridge.viewState().state == .reviewingRead && BridgeFixtureURLProtocol.count()==2)
        bridge.rejectRead(call)
        check("reject read zero wire",bridge.viewState().state == .connected && BridgeFixtureURLProtocol.count()==2)
        call=try bridge.prepareRead(tool:"fixture.read",argumentsText:#"{"q":"synthetic"}"#)
        expect("false read approval"){try bridge.confirmRead(call,userConfirmedExactReview:false)}
        check("false read zero wire",BridgeFixtureURLProtocol.count()==2)
        call=try bridge.prepareRead(tool:"fixture.read",argumentsText:#"{"q":"synthetic"}"#)
        try bridge.confirmRead(call,userConfirmedExactReview:true)
        check("actual fixture result visible with tool provenance",bridge.viewState().result.contains("fixture.read") && bridge.viewState().result.contains("observed fixture result"))
        check("actual fresh list and one read call",BridgeFixtureURLProtocol.count()==4 && bridge.viewState().state == .connected)
        expect("old read review no replay"){try bridge.confirmRead(call,userConfirmedExactReview:true)}
        check("old review zero wire and connected status real",BridgeFixtureURLProtocol.count()==4 && bridge.viewState().state == .connected)
        call=try bridge.prepareRead(tool:"fixture.read",argumentsText:#"{"q":"synthetic"}"#)
        // External config revision change while review exists: revoke immediately,
        // disconnect local session, never re-enable silently.
        _=try editor.edit(id:current.id,revision:current.revision,label:current.label,endpoint:current.endpoint,
                          scope:MCPUserScope(mode:.configurationOnly,toolNames:[]),confirmedRemoveOldKey:false)
        try sync(bridge,editor)
        check("configuration edit invalidates observed session",bridge.viewState().state == .notConnected && bridge.viewState().tools.isEmpty)
        expect("stale reviewed read revoked"){try bridge.confirmRead(call,userConfirmedExactReview:true)}
        check("revoked read zero wire",BridgeFixtureURLProtocol.count()==4)
    }

    static func uncertain(_ directory:URL)throws {
        BridgeFixtureURLProtocol.reset(fail:true)
        let (b,e,p,_)=try fixture(directory)
        try e.setEnabled(id:p.id,revision:p.revision,enabled:true,userConfirmed:true)
        let current=e.profiles[0];try sync(b,e)
        let review=try prepare(b,current);try b.confirmConnection(review,userConfirmedExactReview:true)
        let call=try b.prepareRead(tool:"fixture.read",argumentsText:#"{"q":"synthetic"}"#)
        expect("fixture transport error after call uncertain"){try b.confirmRead(call,userConfirmedExactReview:true)}
        check("uncertain hold not fake completed",b.viewState().held && b.viewState().state == .blocked && b.viewState().result.isEmpty)
        check("failed call exactly one no replay",BridgeFixtureURLProtocol.count()==4)
        expect("hold prevents new connection review"){_ = try prepare(b,current)}
        b.requestStop()
        check("Stop cannot clear uncertain hold",b.viewState().held && b.viewState().state == .blocked)
        try sync(b,e)
        check("unchanged config does not clear hold",b.viewState().held)
    }

    static func stopActive(_ directory:URL)throws {
        BridgeFixtureURLProtocol.reset(stall:true)
        let (b,e,p,_)=try fixture(directory)
        try e.setEnabled(id:p.id,revision:p.revision,enabled:true,userConfirmed:true)
        try sync(b,e)
        let c=try prepare(b,e.profiles[0]);try b.confirmConnection(c,userConfirmedExactReview:true)
        let read=try b.prepareRead(tool:"fixture.read",argumentsText:#"{"q":"synthetic"}"#)
        let done=DispatchSemaphore(value:0)
        DispatchQueue.global().async {defer{done.signal()};try? b.confirmRead(read,userConfirmedExactReview:true)}
        check("observed fixture call in flight",BridgeFixtureURLProtocol.callStarted.wait(timeout:.now()+3) == .success)
        b.requestStop()
        check("Stop request never reports confirmed result",b.viewState().state == .stopRequested || b.viewState().state == .blocked)
        check("Stop returns bounded",done.wait(timeout:.now()+6) == .success)
        check("cancelled call held uncertain",b.viewState().held && b.viewState().state == .blocked && b.viewState().result.isEmpty)
        check("cancelled call no replay",BridgeFixtureURLProtocol.count()==4)
    }

    static func localReviewOnly(_ directory:URL)throws {
        let e=MCPConfigurationEditor(store:MCPManagerStore(directory:directory),vault:FixtureVault())
        let b=MCPManagerBridge(fixtureConnect:{_,_,_,_ in throw MCPWireFailure.invalidTransport})
        let scope=MCPUserScope(mode:.configurationOnly,toolNames:[])
        let p=try e.add(label:"Local draft",endpoint:.stdio(executable:"/tmp/synthetic-native-fixture",script:nil),scope:scope)
        try e.setEnabled(id:p.id,revision:p.revision,enabled:true,userConfirmed:true)
        try sync(b,e)
        let current=e.profiles[0]
        expect("stdio review requires explicit file inspection"){_ = try b.prepareConnection(profileID:current.id,revision:current.revision,era:.legacy,localFileInspectionApproved:false,expectedGeneration:b.reviewGeneration())}
        check("no local connection on declined inspection",b.viewState().state == .notConnected)
        let edited=try e.edit(id:current.id,revision:current.revision,label:current.label,endpoint:.stdio(executable:"/tmp/synthetic-native-fixture",script:"/tmp/synthetic-script"),scope:scope,confirmedRemoveOldKey:false)
        try e.setEnabled(id:edited.id,revision:edited.revision,enabled:true,userConfirmed:true)
        try sync(b,e)
        let script=e.profiles[0]
        expect("script profile visibly unavailable even with inspection consent"){_ = try b.prepareConnection(profileID:script.id,revision:script.revision,era:.legacy,localFileInspectionApproved:true,expectedGeneration:b.reviewGeneration())}
        check("script no launch",b.viewState().state == .notConnected)
    }

    static func disconnect(_ directory:URL)throws {
        BridgeFixtureURLProtocol.reset()
        let (b,e,p,_)=try fixture(directory)
        try e.setEnabled(id:p.id,revision:p.revision,enabled:true,userConfirmed:true)
        try sync(b,e)
        let c=try prepare(b,e.profiles[0]);try b.confirmConnection(c,userConfirmedExactReview:true)
        expect("idle disconnect requires user approval"){try b.disconnect(userConfirmed:false)}
        check("denied disconnect preserves observed status",b.viewState().state == .connected)
        try b.disconnect(userConfirmed:true)
        check("explicit idle local close",b.viewState().state == .notConnected && b.viewState().tools.isEmpty)
        check("disconnect no extra network",BridgeFixtureURLProtocol.count()==2)
    }

    static func main() {
        let done=DispatchSemaphore(value:0)
        DispatchQueue.global().async {
            let dir=FileManager.default.temporaryDirectory.appendingPathComponent("mcp-manager-fixture-"+UUID().uuidString)
            defer{try? FileManager.default.removeItem(at:dir)}
            do {
                try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
                try journey(dir.appendingPathComponent("journey"))
                try uncertain(dir.appendingPathComponent("uncertain"))
                try disconnect(dir.appendingPathComponent("disconnect"))
                try stopActive(dir.appendingPathComponent("stop"))
                try localReviewOnly(dir.appendingPathComponent("local"))
            }catch{print("FAIL unexpected type \(type(of:error))");fail+=1}
            done.signal()
        }
        done.wait();print("PASS=\(pass) FAIL=\(fail)");exit(fail==0 ? 0:1)
    }
}
