import Foundation

@main struct Tests {
    static var passed = 0
    static var failed = 0
    static func check(_ name: String, _ predicate: Bool) {
        if predicate { passed += 1; print("PASS \(name)") }
        else { failed += 1; print("FAIL \(name)") }
    }
    static func expect<E: Error & Equatable>(_ name: String, _ expected: E, _ body: () throws -> Void) {
        do { try body(); check(name, false) } catch { check(name, (error as? E) == expected) }
    }
    static func data(_ s: String) -> Data { Data(s.utf8) }
    static let now = Date(timeIntervalSince1970: 10_000)
    static let endpoint = MCPEndpoint.https(url: "https://mcp.example.invalid/mcp", requiresCredential: true)
    static let binding = MCPTransportBinding.https(url: "https://mcp.example.invalid/mcp", redirected: false)
    static let schema = data(#"{"type":"object","properties":{"n":{"type":"integer"},"ok":{"type":"boolean"},"items":{"type":"array","items":{"type":"string"}}},"required":["n","ok"],"additionalProperties":false}"#)
    static let arguments = data(#"{"items":["test"],"n":3,"ok":true}"#)

    static func mcp() throws {
        check("valid HTTPS", endpoint.valid)
        for invalid in ["http://mcp.example.invalid/mcp", "https://a:b@mcp.example.invalid/mcp", "https://mcp.example.invalid/mcp?token=bad", "https://mcp.example.invalid/mcp#hidden", "https://mcp.example.invalid/a/../mcp", "https://mcp.example.invalid/a%2Fmcp", "https://MCP.example.invalid/mcp", "https://mcp.example.invalid:0/mcp", "https://mcp.example.invalid"] {
            check("reject URL \(invalid)", !MCPEndpoint.https(url: invalid, requiresCredential: false).valid)
        }
        check("redirect denied exact endpoint", !endpoint.permitsHTTPDestination("https://mcp.example.invalid/mcp", redirected: true))
        check("wrong path denied", !endpoint.permitsHTTPDestination("https://mcp.example.invalid/other", redirected: false))
        check("wrong port denied", !endpoint.permitsHTTPDestination("https://mcp.example.invalid:8443/mcp", redirected: false))
        check("exact destination", endpoint.permitsHTTPDestination("https://mcp.example.invalid/mcp", redirected: false))
        let local = MCPEndpoint.stdio(executable: "/usr/local/bin/mcp-fixture", script: "/tmp/synthetic.py")
        check("absolute fixed local program", local.valid)
        check("relative command denied", !MCPEndpoint.stdio(executable: "mcp-fixture", script: nil).valid)
        check("shell denied", !MCPEndpoint.stdio(executable: "/bin/zsh", script: nil).valid)
        check("env denied", !MCPEndpoint.stdio(executable: "/usr/bin/env", script: nil).valid)
        check("traversal denied", !MCPEndpoint.stdio(executable: "/usr/bin/../bin/mcp-fixture", script: nil).valid)
        check("nonabsolute script denied", !MCPEndpoint.stdio(executable: "/usr/bin/python", script: "task.py").valid)
        let localBinding = MCPTransportBinding.stdio(executable: "/usr/local/bin/mcp-fixture", executableDigest: String(repeating:"a",count:64), script: "/tmp/synthetic.py", scriptDigest: String(repeating:"b",count:64))
        check("local binding exact digest shape", localBinding.matches(local))
        check("missing pin denied", !MCPTransportBinding.stdio(executable: "/usr/local/bin/mcp-fixture", executableDigest: "bad", script: "/tmp/synthetic.py", scriptDigest: nil).matches(local))
        let profile = MCPProfile(label: "Synthetic", endpoint: endpoint)
        var config = MCPConfiguration()
        try config.add(profile)
        check("default disabled", !profile.enabled)
        check("opaque key account", profile.keychainAccount?.hasPrefix("mcp.") == true)
        expect("duplicate id", MCPPolicyError.duplicateServer) { try config.add(profile) }
        let persisted = try JSONEncoder().encode(config)
        check("configuration roundtrip", try MCPConfiguration.decode(persisted) == config)
        expect("invalid serialized", MCPPolicyError.invalidProfile) { _ = try MCPConfiguration.decode(data("{}")) }
        var manager = MCPManagerState(configuration: config)
        expect("disabled cannot test", MCPPolicyError.disabled) { _ = try manager.approveConnection(server: profile.id, binding: binding, userConfirmed: true, now: now) }
        try config.setEnabled(profile.id, enabled: true)
        try manager.replaceConfiguration(config)
        check("new enable not connected", manager.health(profile.id) == .notConnected)
        expect("test requires consent", MCPPolicyError.consentRequired) { _ = try manager.approveConnection(server: profile.id, binding: binding, userConfirmed: false, now: now) }
        let tool = try MCPToolDescriptor(name: "fixture.read", schemaJSON: schema)
        check("valid schema", tool.validates(arguments: arguments))
        check("reject boolean as integer", !tool.validates(arguments: data(#"{"n":true,"ok":true}"#)))
        check("reject integer as bool", !tool.validates(arguments: data(#"{"n":2,"ok":1}"#)))
        check("reject fractional integer", !tool.validates(arguments: data(#"{"n":1.5,"ok":true}"#)))
        check("reject unknown property", !tool.validates(arguments: data(#"{"extra":"unknown","n":2,"ok":true}"#)))
        check("duplicate keys denied", !tool.validates(arguments: data(#"{"n":2,"n":3,"ok":true}"#)))
        check("reject missing required", !tool.validates(arguments: data(#"{"n":2}"#)))
        check("reject invalid array item", !tool.validates(arguments: data(#"{"items":[1],"n":2,"ok":true}"#)))
        expect("unsupported JSON Schema fails closed", MCPPolicyError.unsupportedSchema) {
            _ = try MCPToolDescriptor(name: "fixture", schemaJSON: data(#"{"type":"object","properties":{},"additionalProperties":true}"#))
        }
        expect("constraints not silently discarded", MCPPolicyError.unsupportedSchema) {
            _ = try MCPToolDescriptor(name: "fixture", schemaJSON: data(#"{"type":"object","properties":{"a":{"type":"string","pattern":"^[0-9]+$"}},"additionalProperties":false}"#))
        }
        expect("tool name injection rejected", MCPPolicyError.unsupportedSchema) {
            _ = try MCPToolDescriptor(name: "do next\ncommand", schemaJSON: schema)
        }
        let run = UUID()
        expect("not connected", MCPPolicyError.notConnected) {
            _ = try manager.approveCall(server: profile.id, tool: tool.name, arguments: arguments, runID: run, effect: .readOnly, userConfirmedExactArguments: true, now: now)
        }
        let c = try manager.approveConnection(server: profile.id, binding: binding, userConfirmed: true, now: now)
        check("approval pending not connected", manager.health(profile.id) == .awaitingTest)
        try manager.consumeConnection(c, observedBinding: binding, now: now)
        expect("single test in flight", MCPPolicyError.unknownEffect) { _ = try manager.approveConnection(server: profile.id, binding: binding, userConfirmed: true, now: now) }
        expect("connection nonce one-shot", MCPPolicyError.stalePermit) {
            try manager.consumeConnection(c, observedBinding: binding, now: now)
        }
        try manager.finishConnection(c, tools: [tool], now: now, success: true)
        check("observed test catalogue", manager.health(profile.id) == .tested && manager.listedTools(profile.id) == [tool.name])
        expect("duplicate list completion denied", MCPPolicyError.stalePermit) { try manager.finishConnection(c, tools: [tool], now: now, success: true) }
        expect("no unapproved call", MCPPolicyError.consentRequired) { _ = try manager.approveCall(server: profile.id, tool: tool.name, arguments: arguments, runID: run, effect: .readOnly, userConfirmedExactArguments: false, now: now) }
        expect("unknown tool denied", MCPPolicyError.toolUnavailable) { _ = try manager.approveCall(server: profile.id, tool: "fixture.other", arguments: arguments, runID: run, effect: .readOnly, userConfirmedExactArguments: true, now: now) }
        func approve(_ state: inout MCPManagerState, run: UUID = run) throws -> MCPToolPermit {
            try state.approveCall(server: profile.id, tool: tool.name, arguments: arguments, runID: run, effect: .sideEffecting, userConfirmedExactArguments: true, now: now)
        }
        var p = try approve(&manager)
        expect("wrong endpoint blocks", MCPPolicyError.wrongEndpoint) {
            try manager.consumeCall(p, observedBinding: .https(url:"https://mcp.example.invalid/else",redirected:false), freshToolSchemaDigest: tool.schemaDigest, arguments: arguments, now: now)
        }
        p = try approve(&manager)
        expect("schema changed blocks", MCPPolicyError.toolUnavailable) {
            try manager.consumeCall(p, observedBinding: binding, freshToolSchemaDigest: "wrong", arguments: arguments, now: now)
        }
        p = try approve(&manager)
        expect("arguments changed blocks", MCPPolicyError.malformedArguments) {
            try manager.consumeCall(p, observedBinding: binding, freshToolSchemaDigest: tool.schemaDigest, arguments: data(#"{"n":4,"ok":true}"#), now: now)
        }
        p = try approve(&manager)
        expect("clock rollback refuses call", MCPPolicyError.stalePermit) {
            try manager.consumeCall(p, observedBinding: binding, freshToolSchemaDigest: tool.schemaDigest, arguments: arguments, now: now.addingTimeInterval(-1))
        }
        p = try approve(&manager)
        expect("expired call blocks", MCPPolicyError.stalePermit) {
            try manager.consumeCall(p, observedBinding: binding, freshToolSchemaDigest: tool.schemaDigest, arguments: arguments, now: now.addingTimeInterval(16))
        }
        p = try approve(&manager)
        try manager.consumeCall(p, observedBinding: binding, freshToolSchemaDigest: tool.schemaDigest, arguments: arguments, now: now)
        expect("no replay", MCPPolicyError.stalePermit) {
            try manager.consumeCall(p, observedBinding: binding, freshToolSchemaDigest: tool.schemaDigest, arguments: arguments, now: now)
        }
        expect("single executor", MCPPolicyError.unknownEffect) { _ = try approve(&manager) }
        expect("timeout after dispatch uncertain", MCPPolicyError.timeout) { try manager.finishCall(p, now: now.addingTimeInterval(16), verifiedTerminal: false) }
        expect("same run no replay after timeout", MCPPolicyError.unknownEffect) { _ = try approve(&manager) }
        let other = UUID()
        expect("new run blocked until unknown state reconciled", MCPPolicyError.unknownEffect) { _ = try approve(&manager, run: other) }
        expect("no reconciliation without observed terminal", MCPPolicyError.unknownEffect) {
            try manager.reconcileUnknownRun(run, observedTerminal: false, userConfirmed: true)
        }
        try manager.reconcileUnknownRun(run, observedTerminal: true, userConfirmed: true)
        expect("old run permanently closed", MCPPolicyError.cancelled) { _ = try approve(&manager) }
        p = try approve(&manager, run: other)
        manager.cancel(runID: other)
        expect("cancel invalidates permit", MCPPolicyError.stalePermit) {
            try manager.consumeCall(p, observedBinding: binding, freshToolSchemaDigest: tool.schemaDigest, arguments: arguments, now: now)
        }
        expect("cancelled run not approved", MCPPolicyError.cancelled) { _ = try approve(&manager, run: other) }
        let restart = MCPManagerState(configuration: try MCPConfiguration.decode(JSONEncoder().encode(config)))
        check("restart no grants or tool catalogue", restart.health(profile.id) == .notConnected && restart.listedTools(profile.id).isEmpty)
        let oldAccount = config.profiles[0].keychainAccount
        try config.edit(profile.id, label: "New endpoint", endpoint: .https(url: "https://new.example.invalid/mcp", requiresCredential: true))
        try manager.replaceConfiguration(config)
        check("endpoint edit disables and invalidates", manager.health(profile.id) == .disabled && manager.listedTools(profile.id).isEmpty)
        check("endpoint change isolated key reference", config.profiles[0].keychainAccount != oldAccount)
        config.remove(profile.id)
        try manager.replaceConfiguration(config)
        check("remove configuration", manager.configuration.profiles.isEmpty)
        // Local mock configuration, identity pin only. No program executed.
        let lp = MCPProfile(label:"Local fixture",endpoint:local)
        try config.add(lp); try config.setEnabled(lp.id, enabled:true); try manager.replaceConfiguration(config)
        let lc = try manager.approveConnection(server: lp.id, binding: localBinding, userConfirmed:true, now:now)
        expect("local executable replacement denied", MCPPolicyError.wrongEndpoint) {
            try manager.consumeConnection(lc, observedBinding: .stdio(executable:"/usr/local/bin/mcp-fixture", executableDigest:String(repeating:"c",count:64),script:"/tmp/synthetic.py",scriptDigest:String(repeating:"b",count:64)), now:now)
        }
        let lc2 = try manager.approveConnection(server:lp.id,binding:localBinding,userConfirmed:true,now:now)
        try manager.consumeConnection(lc2, observedBinding:localBinding, now:now)
        try manager.finishConnection(lc2, tools:[tool],now:now,success:true)
        check("synthetic stdio catalogue not real launch", manager.listedTools(lp.id) == [tool.name])
    }

    static func capability() throws {
        let target = CapabilityTarget(bundleID:"com.synthetic.editor",pid:120,processIncarnation:UUID(),windowID:"window-A",surfaceID:"document-A",elementID:"field-A")
        check("system login UI unavailable", !CapabilityTarget(bundleID:"com.apple.loginwindow",pid:120,processIncarnation:UUID(),windowID:"x",surfaceID:"y",elementID:"z").valid)
        let other = CapabilityTarget(bundleID:"com.synthetic.chat",pid:121,processIncarnation:UUID(),windowID:"window-B",surfaceID:"channel-B",elementID:"composer")
        let frameID = UUID()
        func obs(_ target: CapabilityTarget = target, at: Date = now, gen: UInt64 = 1, pid: Int32? = 120, unique: Bool = true, modal: Bool = false, scoped: Bool = true, action: CapabilityFrame = .init(x:20,y:20,width:10,height:10), frame: UUID = frameID) -> CapabilityObservation {
            .init(target:target,observationID:UUID(),observedAt:at,uiGeneration:gen,foregroundPID:pid,uniqueTarget:unique,blockedByModalOrSystemUI:modal,appScoped:scoped,windowFrame:.init(x:0,y:0,width:100,height:100),actionFrame:action,frameID:frame,displayID:1)
        }
        let routes: Set<CapabilityRoute> = [.applicationAPI,.approvedMCP,.scopedAX,.scopedVisual]
        func intent(_ allowed: Set<CapabilityRoute> = routes, consent: Bool = true, remote: Bool = true) -> CapabilityIntent {
            .init(runID:UUID(),actionID:UUID(),target:target,effect:.mutation,actionDigest:"synthetic",allowedRoutes:allowed,explicitMutationConsent:consent,explicitRemoteMCPConsent:remote)
        }
        func support(_ first: CapabilityAvailability, _ second: CapabilityAvailability, _ third: CapabilityAvailability, _ fourth: CapabilityAvailability) -> [CapabilitySupport] {
            zip(CapabilityRoute.allCases,[first, second, third, fourth]).map { .init(route:$0.0,availability:$0.1,adapterID:$0.0.rawValue) }
        }
        let all = support(.supported,.supported,.supported,.supported)
        var planner = CapabilityPlanner(intent:intent())
        var p = try planner.plan(support:all,observation:obs(),now:now)
        check("API preferred", p.route == .applicationAPI)
        try planner.consume(p,fresh:obs(),adapterID:p.adapterID,now:now)
        expect("single active operation",CapabilityBlock.inFlight) { _ = try planner.plan(support:all,observation:obs(),now:now) }
        try planner.finish(p,outcome:.verifiedApplied)
        expect("verified completion no replay",CapabilityBlock.alreadyCompleted) { _ = try planner.plan(support:all,observation:obs(),now:now) }
        planner = CapabilityPlanner(intent:intent())
        p = try planner.plan(support:support(.unsupported,.supported,.supported,.supported),observation:obs(),now:now)
        check("MCP next", p.route == .approvedMCP)
        try planner.consume(p,fresh:obs(),adapterID:p.adapterID,now:now)
        try planner.finish(p,outcome:.verifiedNoEffect)
        p = try planner.plan(support:support(.unsupported,.supported,.supported,.supported),observation:obs(),now:now)
        check("confirmed no effect falls back to AX", p.route == .scopedAX)
        try planner.consume(p,fresh:obs(),adapterID:p.adapterID,now:now)
        try planner.finish(p,outcome:.verifiedNoEffect)
        expect("bounded fallback",CapabilityBlock.retryLimit) { _ = try planner.plan(support:all,observation:obs(),now:now) }
        planner = CapabilityPlanner(intent:intent())
        p = try planner.plan(support:all,observation:obs(),now:now)
        try planner.consume(p,fresh:obs(),adapterID:p.adapterID,now:now)
        try planner.finish(p,outcome:.unknownEffect)
        expect("unknown effect blocks",CapabilityBlock.uncertainEffect) { _ = try planner.plan(support:all,observation:obs(),now:now) }
        planner = CapabilityPlanner(intent:intent())
        expect("unknown API not bypassed",CapabilityBlock.ambiguous) { _ = try planner.plan(support:support(.uncertain,.supported,.supported,.supported),observation:obs(),now:now) }
        planner = CapabilityPlanner(intent:intent(consent:false))
        expect("no mutation without consent",CapabilityBlock.consent) { _ = try planner.plan(support:all,observation:obs(),now:now) }
        planner = CapabilityPlanner(intent:intent(remote:false))
        expect("no MCP without consent",CapabilityBlock.consent) { _ = try planner.plan(support:support(.unsupported,.supported,.supported,.supported),observation:obs(),now:now) }
        planner = CapabilityPlanner(intent:intent())
        expect("ambiguous target",CapabilityBlock.ambiguous) { _ = try planner.plan(support:all,observation:obs(unique:false),now:now) }
        expect("modal blocks",CapabilityBlock.unsafeFocus) { _ = try planner.plan(support:all,observation:obs(modal:true),now:now) }
        expect("unscoped adapter blocks",CapabilityBlock.ambiguous) { _ = try planner.plan(support:all,observation:obs(scoped:false),now:now) }
        expect("stale observation",CapabilityBlock.stale) { _ = try planner.plan(support:all,observation:obs(at:now.addingTimeInterval(-1)),now:now) }
        expect("wrong app (chat) before plan",CapabilityBlock.targetChanged) { _ = try planner.plan(support:all,observation:obs(other),now:now) }
        p = try planner.plan(support:all,observation:obs(),now:now)
        expect("wrong app (chat) at execution",CapabilityBlock.targetChanged) { try planner.consume(p,fresh:obs(other),adapterID:p.adapterID,now:now) }
        expect("wrong target holds run",CapabilityBlock.held) { _ = try planner.plan(support:all,observation:obs(),now:now) }
        planner = CapabilityPlanner(intent:intent())
        p = try planner.plan(support:all,observation:obs(),now:now)
        expect("generation changed",CapabilityBlock.stale) { try planner.consume(p,fresh:obs(gen:2),adapterID:p.adapterID,now:now) }
        expect("generation changed requires explicit new run", CapabilityBlock.held) { _ = try planner.plan(support:all,observation:obs(gen:2),now:now) }
        planner = CapabilityPlanner(intent:intent([.scopedVisual]))
        expect("visual wrong focus",CapabilityBlock.unsafeFocus) { _ = try planner.plan(support:all,observation:obs(pid:121),now:now) }
        expect("visual out of window",CapabilityBlock.outOfBounds) { _ = try planner.plan(support:all,observation:obs(action:.init(x:95,y:95,width:20,height:20)),now:now) }
        p = try planner.plan(support:all,observation:obs(),now:now)
        expect("fresh changed frame rejected",CapabilityBlock.targetChanged) { try planner.consume(p,fresh:obs(frame:UUID()),adapterID:p.adapterID,now:now) }
        p = try planner.plan(support:all,observation:obs(),now:now)
        check("bounded fresh visual reobserve", p.route == .scopedVisual)
        try planner.consume(p,fresh:obs(),adapterID:p.adapterID,now:now)
        try planner.finish(p,outcome:.verifiedApplied)
        expect("visual completion no replay",CapabilityBlock.alreadyCompleted) { _ = try planner.plan(support:all,observation:obs(),now:now) }
        planner = CapabilityPlanner(intent:intent())
        p = try planner.plan(support:all,observation:obs(),now:now)
        planner.hold()
        expect("Stop invalidates pending",CapabilityBlock.stale) { try planner.consume(p,fresh:obs(),adapterID:p.adapterID,now:now) }
        expect("held cannot replan",CapabilityBlock.held) { _ = try planner.plan(support:all,observation:obs(),now:now) }
        planner = CapabilityPlanner(intent:intent())
        expect("unavailable all routes honest blocked",CapabilityBlock.unsupported) { _ = try planner.plan(support:support(.unsupported,.unsupported,.unsupported,.unsupported),observation:obs(),now:now) }
    }

    static func main() {
        do { try mcp(); try capability() }
        catch { print("FAIL unexpected \(error)"); failed += 1 }
        print("PASS=\(passed) FAIL=\(failed)")
        exit(failed == 0 ? 0 : 1)
    }
}
