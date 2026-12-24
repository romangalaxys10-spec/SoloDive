import Foundation
import CryptoKit

private let fakeURL = "https://mcp.example.invalid/mcp"
private let fixtureArgs = Data(#"{"q":"synthetic"}"#.utf8)

private func reply(to request:[String:Any], changeSchema:Bool = false, toolError:Bool = false, wrongID:Bool = false) -> Data {
    let method = request["method"] as! String
    var result: [String:Any]
    switch method {
    case "initialize":
        result = ["protocolVersion":"2025-11-25","capabilities":["tools":[:]],"serverInfo":["name":"synthetic","version":"1"]]
    case "server/discover":
        result = ["resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":["tools":[:]],"instructions":"untrusted text"]
    case "tools/list":
        result = ["resultType":"complete","tools":[
            ["name":"fixture.read","annotations":["readOnlyHint":true],
             "inputSchema":["type":"object","properties":["q":["type":changeSchema ? "integer":"string"]],"required":["q"],"additionalProperties":false]],
            ["name":"fixture.write","annotations":["readOnlyHint":false],"inputSchema":["type":"object","properties":[:],"additionalProperties":false]],
            ["name":"fixture.unsupported","annotations":["readOnlyHint":true],"inputSchema":["type":"object","properties":[:],"additionalProperties":true]]
        ]]
    default:
        result = ["resultType":"complete","content":[["type":"text","text":"fixture result"]],"isError":toolError]
    }
    return try! MCPStrictJSON.encode(["jsonrpc":"2.0","id":wrongID ? "not-original":request["id"]!,"result":result])
}

final class FixtureChannel: MCPStdioByteChannel {
    var methods: [String] = []
    var requests: [[String:Any]] = []
    var pending = Data()
    var lists = 0
    var closed = false, changed = false, callError = false, timeoutCall = false, badID = false
    func write(_ bytes:Data,deadline:Date) throws {
        guard !closed, bytes.last == 10 else { throw MCPWireFailure.closed }
        let request = try MCPStrictJSON.object(Data(bytes.dropLast()))
        let method = request["method"] as! String
        methods.append(method); requests.append(request)
        if method == "notifications/initialized" { return }
        if method == "tools/list" { lists += 1 }
        if timeoutCall && method == "tools/call" { return }
        pending = reply(to:request,changeSchema:changed && lists > 1,toolError:callError,wrongID:badID)
        pending.append(10)
    }
    func readChunk(deadline:Date) throws -> Data {
        guard !closed else { throw MCPWireFailure.closed }
        guard !pending.isEmpty else { throw MCPWireFailure.timeout }
        let chunk = Data(pending.prefix(13)); pending.removeFirst(chunk.count); return chunk
    }
    func close() { closed = true }
}

final class BlockingChannel: MCPStdioByteChannel {
    private let base=FixtureChannel()
    private let lock=NSLock()
    let callWritten=DispatchSemaphore(value:0)
    private let stopped=DispatchSemaphore(value:0)
    private var blocking=false
    private(set) var dispatched=0
    func write(_ bytes:Data,deadline:Date) throws {
        let object=try MCPStrictJSON.object(Data(bytes.dropLast()))
        if object["method"] as? String=="tools/call" {
            lock.lock();blocking=true;dispatched+=1;lock.unlock();callWritten.signal()
        } else { try base.write(bytes,deadline:deadline) }
    }
    func readChunk(deadline:Date) throws -> Data {
        lock.lock();let hold=blocking;lock.unlock()
        if hold {
            _ = stopped.wait(timeout:.now()+2)
            throw MCPWireFailure.cancelled
        }
        return try base.readChunk(deadline:deadline)
    }
    func close() { stopped.signal() }
}

final class FixtureHTTPProtocol: URLProtocol {
    static let lock = NSLock()
    static var recorded:[URLRequest] = []
    static var forcedStatus:Int?
    static var sse = false
    static func reset(status:Int? = nil, sse:Bool = false) {
        lock.lock(); recorded=[]; forcedStatus=status; self.sse=sse; lock.unlock()
    }
    override class func canInit(with request: URLRequest) -> Bool { true } // intercept ALL destinations
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.recorded.append(request); let status = Self.forcedStatus; let useSSE = Self.sse; Self.lock.unlock()
        var bodyBytes = request.httpBody
        if bodyBytes == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = Data(), buffer = [UInt8](repeating:0,count:4096)
            while true {
                let n = stream.read(&buffer,maxLength:buffer.count)
                if n <= 0 { break }
                if bytes.count+n > MCPStrictJSON.limit { break }
                bytes.append(contentsOf:buffer.prefix(n))
            }
            bodyBytes = bytes
        }
        guard request.url?.absoluteString == fakeURL,
              let bytes = bodyBytes,
              let object = try? MCPStrictJSON.object(bytes),
              let method = object["method"] as? String else {
            client?.urlProtocol(self,didFailWithError:URLError(.badURL));return
        }
        var headers = ["Content-Type": "application/json"]
        let body:Data
        let code:Int
        if let status { code=status; body=Data(); if status==302 { headers["Location"]="https://other.example.invalid/unsafe" } }
        else if method == "notifications/initialized" { code=202;body=Data() }
        else {
            code=200
            let response = reply(to:object)
            if useSSE {
                headers["Content-Type"]="text/event-stream"
                body=Data(": fixture\r\ndata: \(String(decoding:response,as:UTF8.self))\r\n\r\n".utf8)
            } else { body=response }
            if method == "initialize" { headers["MCP-Session-Id"]="fixture-session" }
        }
        let response = HTTPURLResponse(url:request.url!,statusCode:code,httpVersion:"HTTP/1.1",headerFields:headers)!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        if !body.isEmpty { client?.urlProtocol(self,didLoad:body) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main struct MCPTransportTests {
    static var pass=0, fail=0
    static func check(_ name:String,_ value:Bool) {
        if value {pass+=1;print("PASS \(name)")} else {fail+=1;print("FAIL \(name)")}
    }
    static func expect(_ name:String,_ body:() throws->Void) {
        do { try body(); check(name,false) } catch { check(name,true) }
    }

    final class AuthBox {
        var snapshot: MCPAdapterAuthorization?
        var keyLookups:[String] = []
        init(_ profile:MCPProfile,tools:Set<String> = ["fixture.read"]) {
            snapshot = .init(profile:profile,permitsConnection:true,approvedReadTools:tools)
        }
    }
    static func setup(_ endpoint:MCPEndpoint, tools:Set<String> = ["fixture.read"]) throws -> (MCPConnectionAdapter,MCPProfile,AuthBox) {
        let profile=MCPProfile(label:"Synthetic",endpoint:endpoint)
        var config=MCPConfiguration();try config.add(profile);try config.setEnabled(profile.id,enabled:true)
        let p=config.profiles[0];let box=AuthBox(p,tools:tools)
        let adapter=MCPConnectionAdapter(configuration:config,currentAuthorization:{ id in
            guard box.snapshot?.profile.id == id else{return nil};return box.snapshot
        },secretLookup:{account in box.keyLookups.append(account);return "synthetic-fixture-only"})
        return (adapter,p,box)
    }

    static func testJSON() throws {
        check("valid strict JSON",try MCPStrictJSON.object(Data(#"{"a":{"x":1},"b":[true,false,null]}"#.utf8)).count==2)
        expect("duplicate key") { _ = try MCPStrictJSON.object(Data(#"{"a":1,"a":2}"#.utf8)) }
        expect("escaped duplicate key") { _ = try MCPStrictJSON.object(Data(#"{"a":1,"\u0061":2}"#.utf8)) }
        expect("nested duplicate") { _ = try MCPStrictJSON.object(Data(#"{"a":{"x":1,"x":2}}"#.utf8)) }
        expect("trailing JSON rejected") { _ = try MCPStrictJSON.object(Data(#"{}{}"#.utf8)) }
        expect("depth cap") { _ = try MCPStrictJSON.object(Data(("{\"a\":" + String(repeating:"[",count:30)+"0"+String(repeating:"]",count:30)+"}").utf8)) }
        let event=Data(": ignore\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":\"x\",\"result\":{}}\r\n\r\n".utf8)
        check("bounded SSE final",try MCPStrictJSON.object(MCPSSE.finalMessage(event,expectedID:"x"))["id"] as? String == "x")
        expect("SSE incomplete event") {_ = try MCPSSE.finalMessage(Data(event.dropLast(2)),expectedID:"x")}
        expect("SSE wrong ID") {_ = try MCPSSE.finalMessage(event,expectedID:"y")}
        expect("SSE second response") {_ = try MCPSSE.finalMessage(event+event,expectedID:"x")}
        expect("SSE independent server request") {_ = try MCPSSE.finalMessage(Data("data: {\"jsonrpc\":\"2.0\",\"id\":\"x\",\"method\":\"sampling/createMessage\"}\n\n".utf8),expectedID:"x")}
    }

    static func stdio() throws {
        let endpoint=MCPEndpoint.stdio(executable:"/tmp/synthetic",script:nil)
        let binding=MCPTransportBinding.stdio(executable:"/tmp/synthetic",executableDigest:String(repeating:"a",count:64),script:nil,scriptDigest:nil)
        for era in [MCPProtocolEra.legacy,.modern] {
            let (adapter,p,box)=try setup(endpoint)
            let ch=FixtureChannel()
            let transport=MCPConnectionAdapter.stdioFixture(binding:binding,channel:ch)
            check("no connect during init \(era)",ch.methods.isEmpty && adapter.health(server:p.id) == .notConnected)
            expect("connection consent denied") {_ = try adapter.approveConnection(server:p.id,binding:binding,era:era,userConfirmedExactConnection:false)}
            let permit=try adapter.approveConnection(server:p.id,binding:binding,era:era,userConfirmedExactConnection:true)
            let list=try adapter.connectFixture(permit,era:era,transport:transport)
            check("connection tools list \(era)",list.map(\.name)==["fixture.read","fixture.unsupported","fixture.write"] && adapter.health(server:p.id) == .tested)
            check("correct protocol \(era)",ch.methods == (era == .legacy ? ["initialize","notifications/initialized","tools/list"]:["server/discover","tools/list"]))
            if era == .modern {
                let meta=(ch.requests[0]["params"] as? [String:Any])?["_meta"] as? [String:Any]
                check("modern capabilities empty",meta?["io.modelcontextprotocol/protocolVersion"] as? String == era.rawValue && (meta?["io.modelcontextprotocol/clientCapabilities"] as? [String:Any])?.isEmpty == true)
            }
            expect("no arbitrary write", {_ = try adapter.approveReadCall(server:p.id,tool:"fixture.write",canonicalArguments:Data("{}".utf8),runID:UUID(),userConfirmedExactReadAndFreshList:true)})
            expect("no unsupported schema", {_ = try adapter.approveReadCall(server:p.id,tool:"fixture.unsupported",canonicalArguments:Data("{}".utf8),runID:UUID(),userConfirmedExactReadAndFreshList:true)})
            expect("no call consent", {_ = try adapter.approveReadCall(server:p.id,tool:"fixture.read",canonicalArguments:fixtureArgs,runID:UUID(),userConfirmedExactReadAndFreshList:false)})
            let run=UUID()
            var call=try adapter.approveReadCall(server:p.id,tool:"fixture.read",canonicalArguments:fixtureArgs,runID:run,userConfirmedExactReadAndFreshList:true)
            let count=ch.methods.count
            expect("changed args before wire"){_ = try adapter.executeRead(call,arguments:Data(#"{"q":"changed"}"#.utf8))}
            check("changed args zero wire",ch.methods.count==count)
            call=try adapter.approveReadCall(server:p.id,tool:"fixture.read",canonicalArguments:fixtureArgs,runID:run,userConfirmedExactReadAndFreshList:true)
            let out=try adapter.executeRead(call,arguments:fixtureArgs)
            check("actual fixture JSON result",out.textBlocks==["fixture result"] && !out.isError)
            check("one fresh list precedes call",Array(ch.methods.suffix(2))==["tools/list","tools/call"])
            let after=ch.methods.count
            expect("call replay denied"){_ = try adapter.executeRead(call,arguments:fixtureArgs)}
            check("replay zero wire",ch.methods.count==after)
            call=try adapter.approveReadCall(server:p.id,tool:"fixture.read",canonicalArguments:fixtureArgs,runID:run,userConfirmedExactReadAndFreshList:true)
            box.snapshot = .init(profile:p,permitsConnection:true,approvedReadTools:[])
            expect("scope revoked before dispatch"){_ = try adapter.executeRead(call,arguments:fixtureArgs)}
            check("revoked zero wire",ch.methods.count==after)
            check("completed run Stop cannot close idle unrelated connection",!adapter.cancel(runID:run) && !ch.closed)
            try adapter.disconnectIdle(userConfirmed:true);check("close owned fixture",ch.closed)
        }
        // Schema change after initial list => no tool call.
        let (adapter,p,_)=try setup(endpoint)
        let ch=FixtureChannel()
        let connection=try adapter.approveConnection(server:p.id,binding:binding,era:.modern,userConfirmedExactConnection:true)
        _ = try adapter.connectFixture(connection,era:.modern,transport:MCPConnectionAdapter.stdioFixture(binding:binding,channel:ch))
        ch.changed=true
        let call=try adapter.approveReadCall(server:p.id,tool:"fixture.read",canonicalArguments:fixtureArgs,runID:UUID(),userConfirmedExactReadAndFreshList:true)
        expect("fresh changed schema denied"){_ = try adapter.executeRead(call,arguments:fixtureArgs)}
        check("changed schema no call",!ch.methods.contains("tools/call"))
        let (a2,p2,_)=try setup(endpoint)
        let ch2=FixtureChannel()
        let con2=try a2.approveConnection(server:p2.id,binding:binding,era:.modern,userConfirmedExactConnection:true)
        _ = try a2.connectFixture(con2,era:.modern,transport:MCPConnectionAdapter.stdioFixture(binding:binding,channel:ch2))
        ch2.timeoutCall=true;let run2=UUID()
        let c2=try a2.approveReadCall(server:p2.id,tool:"fixture.read",canonicalArguments:fixtureArgs,runID:run2,userConfirmedExactReadAndFreshList:true)
        expect("timeout uncertain"){_ = try a2.executeRead(c2,arguments:fixtureArgs)}
        check("one dispatched on timeout",ch2.methods.filter{$0=="tools/call"}.count==1 && ch2.closed)
        expect("new test blocked until reconcile"){_ = try a2.approveConnection(server:p2.id,binding:binding,era:.modern,userConfirmedExactConnection:true)}
        try a2.reconcileUnknownRun(runID:run2,observedTerminal:true,userConfirmed:true)
        _ = try a2.approveConnection(server:p2.id,binding:binding,era:.modern,userConfirmedExactConnection:true)
        check("explicit reconcile permits new review",true)
    }

    static func cancellation() throws {
        let endpoint=MCPEndpoint.stdio(executable:"/tmp/synthetic",script:nil)
        let binding=MCPTransportBinding.stdio(executable:"/tmp/synthetic",executableDigest:String(repeating:"a",count:64),script:nil,scriptDigest:nil)
        let (a,p,_)=try setup(endpoint)
        var c=try a.approveConnection(server:p.id,binding:binding,era:.modern,userConfirmedExactConnection:true)
        check("pending connection cancelled exactly",a.cancelConnection(c))
        let ch=BlockingChannel()
        expect("cancelled connection cannot launch"){_ = try a.connectFixture(c,era:.modern,transport:MCPConnectionAdapter.stdioFixture(binding:binding,channel:ch))}
        c=try a.approveConnection(server:p.id,binding:binding,era:.modern,userConfirmedExactConnection:true)
        _ = try a.connectFixture(c,era:.modern,transport:MCPConnectionAdapter.stdioFixture(binding:binding,channel:ch))
        let run=UUID(), permit=try a.approveReadCall(server:p.id,tool:"fixture.read",canonicalArguments:fixtureArgs,runID:run,userConfirmedExactReadAndFreshList:true)
        let done=DispatchSemaphore(value:0)
        let resultLock=NSLock()
        // A test-owned worker, no actual desktop/provider work.
        final class ResultBox: @unchecked Sendable { var error:MCPWireFailure? }
        let result=ResultBox()
        DispatchQueue.global().async {
            do {_ = try a.executeRead(permit,arguments:fixtureArgs)}
            catch {resultLock.lock();result.error=error as? MCPWireFailure;resultLock.unlock()}
            done.signal()
        }
        check("observed synthetic in-flight call",ch.callWritten.wait(timeout:.now()+2) == .success)
        check("wrong run cannot cancel active call",!a.cancel(runID:UUID()))
        check("right run cancels",a.cancel(runID:run))
        check("cancelled operation returns bounded",done.wait(timeout:.now()+3) == .success)
        resultLock.lock();let error=result.error;resultLock.unlock()
        check("cancel marks uncertain not confirmed result",error == .uncertainEffect && ch.dispatched==1)
        expect("no new connection after uncertain cancel"){_ = try a.approveConnection(server:p.id,binding:binding,era:.modern,userConfirmedExactConnection:true)}
    }

    static func http() throws {
        let endpoint=MCPEndpoint.https(url:fakeURL,requiresCredential:true), binding=MCPTransportBinding.https(url:fakeURL,redirected:false)
        for era in [MCPProtocolEra.legacy,.modern] {
            FixtureHTTPProtocol.reset(sse:era == .modern)
            let (a,p,box)=try setup(endpoint)
            let c=try a.approveConnection(server:p.id,binding:binding,era:era,userConfirmedExactConnection:true)
            let list=try a.connectHTTPFixture(c,era:era,protocolClasses:[FixtureHTTPProtocol.self])
            check("HTTPS fixture list \(era)",list.count==3)
            let id=UUID()
            let call=try a.approveReadCall(server:p.id,tool:"fixture.read",canonicalArguments:fixtureArgs,runID:id,userConfirmedExactReadAndFreshList:true)
            let result=try a.executeRead(call,arguments:fixtureArgs)
            check("HTTPS fixture call \(era)",result.textBlocks==["fixture result"])
            FixtureHTTPProtocol.lock.lock(); let requests=FixtureHTTPProtocol.recorded; FixtureHTTPProtocol.lock.unlock()
            check("all requests exact POST destination",requests.allSatisfy{$0.url?.absoluteString==fakeURL && $0.httpMethod=="POST"})
            check("auth exact synthetic account only",box.keyLookups.count==requests.count && Set(box.keyLookups)==[p.keychainAccount!])
            check("authorization header only exact approved endpoint",requests.allSatisfy{$0.value(forHTTPHeaderField:"Authorization") == "Bearer synthetic-fixture-only"})
            check("accept JSON and SSE",requests.allSatisfy{$0.value(forHTTPHeaderField:"Accept") == "application/json, text/event-stream"})
            if era == .legacy {
                check("legacy initial no session then exact session",requests.first?.value(forHTTPHeaderField:"MCP-Session-Id")==nil && requests.dropFirst().allSatisfy{$0.value(forHTTPHeaderField:"MCP-Session-Id")=="fixture-session"})
            } else {
                check("modern headers exact",requests.allSatisfy{$0.value(forHTTPHeaderField:"MCP-Protocol-Version")==era.rawValue && $0.value(forHTTPHeaderField:"Mcp-Method") != nil} && requests.last?.value(forHTTPHeaderField:"Mcp-Name")=="fixture.read")
            }
            try a.disconnectIdle(userConfirmed:true)
        }
        for status in [302,401,429] {
            FixtureHTTPProtocol.reset(status:status)
            let (a,p,_)=try setup(endpoint)
            let c=try a.approveConnection(server:p.id,binding:binding,era:.modern,userConfirmedExactConnection:true)
            expect("HTTP \(status) stops no retry"){_ = try a.connectHTTPFixture(c,era:.modern,protocolClasses:[FixtureHTTPProtocol.self])}
            FixtureHTTPProtocol.lock.lock();let count=FixtureHTTPProtocol.recorded.count;FixtureHTTPProtocol.lock.unlock()
            check("HTTP \(status) one wire",count==1)
        }
    }

    static func nativeFixture(_ input:String) throws {
        let path=URL(fileURLWithPath:input).resolvingSymlinksInPath().path
        let digest=SHA256.hash(data:try Data(contentsOf:URL(fileURLWithPath:path))).map{String(format:"%02x",$0)}.joined()
        expect("native hash preview requires selection") {_ = try MCPConnectionAdapter.inspectNativeExecutable(path:path,userSelectedFile:false)}
        expect("known interpreter profile rejected before read") {_ = try MCPConnectionAdapter.inspectNativeExecutable(path:"/tmp/python3",userSelectedFile:true)}
        let endpoint=MCPEndpoint.stdio(executable:path,script:nil)
        let binding=MCPTransportBinding.stdio(executable:path,executableDigest:digest,script:nil,scriptDigest:nil)
        check("actual native fixture digest preview",try MCPConnectionAdapter.inspectNativeExecutable(path:path,userSelectedFile:true)==binding)
        let (a,p,_)=try setup(endpoint)
        let denied=try a.approveConnection(server:p.id,binding:binding,era:.legacy,userConfirmedExactConnection:true)
        expect("native fixture no local execution approval"){_ = try a.connect(denied,era:.legacy,userConfirmedProtocolVersion:true)}
        let wrong=MCPTransportBinding.stdio(executable:path,executableDigest:String(repeating:"0",count:64),script:nil,scriptDigest:nil)
        let mismatch=try a.approveConnection(server:p.id,binding:wrong,era:.legacy,userConfirmedExactConnection:true)
        expect("native fixture wrong fingerprint denied"){_ = try a.connect(mismatch,era:.legacy,userConfirmedProtocolVersion:true,localExecutionExplicitlyApproved:true)}
        let c=try a.approveConnection(server:p.id,binding:binding,era:.legacy,userConfirmedExactConnection:true)
        let tools=try a.connect(c,era:.legacy,userConfirmedProtocolVersion:true,localExecutionExplicitlyApproved:true)
        check("actual harmless bundled child list",tools.count==1 && tools[0].name=="fixture.read")
        let run=UUID();let permit=try a.approveReadCall(server:p.id,tool:"fixture.read",canonicalArguments:fixtureArgs,runID:run,userConfirmedExactReadAndFreshList:true)
        let out=try a.executeRead(permit,arguments:fixtureArgs)
        check("actual harmless bundled child result",out.textBlocks==["fixture result"])
        try a.disconnectIdle(userConfirmed:true)
    }

    static func main() {
        let done=DispatchSemaphore(value:0)
        DispatchQueue.global().async {
            do {
                try testJSON();try stdio();try cancellation();try http()
                if CommandLine.arguments.count == 2 { try nativeFixture(CommandLine.arguments[1]) }
                else { check("required fixture executable provided",false) }
            } catch { print("FAIL unexpected \(error)");fail+=1 }
            done.signal()
        }
        done.wait();print("PASS=\(pass) FAIL=\(fail)");exit(fail==0 ? 0:1)
    }
}
