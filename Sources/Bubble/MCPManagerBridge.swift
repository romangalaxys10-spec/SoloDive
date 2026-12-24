// Native MCP Manager's review/connection/call coordinator. No UI calls or
// network on construction, config selection, enable, or preview. Real
// transport invoked only on explicit one-shot user confirmation from window.
import Foundation

struct MCPManagerSnapshot: Equatable {
    let configuration: MCPConfiguration
    let scopes: [UUID:MCPUserScope]
    static let empty = MCPManagerSnapshot(configuration:.init(),scopes:[:])
    private struct ExactProfiles: Codable { let version:Int; let profiles:[MCPProfile] }

    // Capture existing store's exact ids/revisions; do not recreate profiles
    // with their public initializer (which intentionally changes revision).
    // Caller owns MCPConfigurationEditor and invokes on its serialized UI owner.
    static func capture(editor:MCPConfigurationEditor) throws -> MCPManagerSnapshot {
        guard editor.settingsError == nil else { throw MCPManagerError.corrupt }
        let profiles = editor.profiles
        let configuration = try MCPConfiguration.decode(JSONEncoder().encode(ExactProfiles(version:1,profiles:profiles)))
        let scopes = Dictionary(uniqueKeysWithValues:profiles.compactMap { profile in
            editor.scope(for:profile.id).map{(profile.id,$0)}
        })
        guard scopes.count == profiles.count, scopes.values.allSatisfy(\.valid) else { throw MCPManagerError.invalid }
        return .init(configuration:configuration,scopes:scopes)
    }
    func authorization(_ id:UUID) -> MCPAdapterAuthorization? {
        guard let profile = configuration.profiles.first(where:{$0.id==id}),
              profile.enabled, let scope = scopes[id], scope.valid else { return nil }
        return .init(profile:profile,permitsConnection:true,
                     approvedReadTools:Set(scope.toolNames.filter{scope.permits(tool:$0,effect:.readOnly)}))
    }
}

// Worker credential/authorization lookup never touches mutable UI store.
private final class MCPManagerAuthorizationBox {
    private let lock=NSLock()
    private var snapshot = MCPManagerSnapshot.empty
    func update(_ value:MCPManagerSnapshot) { lock.lock();snapshot=value;lock.unlock() }
    func get()->MCPManagerSnapshot { lock.lock();defer{lock.unlock()};return snapshot }
    func readCredential(account:String)->String? {
        let value=get()
        guard let p=value.configuration.profiles.first(where:{$0.enabled && $0.keychainAccount==account}) else{return nil}
        return MCPScopedCredentialReader.read(profile:p,requestedAccount:account)
    }
}

enum MCPManagerConnectionState: Equatable {
    case notConnected, preparing, reviewingConnection, connecting, connected, reviewingRead, calling, stopRequested, disconnecting, blocked
}

enum MCPManagerBridgeError: Error, LocalizedError, Equatable {
    case notReady, stale, unsupported, consent, scope, args, uncertain, unavailable, sharedBusy
    var errorDescription:String? {
        switch self {
        case .notReady:return "Finish or disconnect the current operation first."
        case .sharedBusy:return "Another SoloDive-owned execution is active, paused or unresolved. No MCP execution started."
        case .stale:return "Profile or review changed. Review it again before connecting or calling."
        case .unsupported:return "This transport or tool is not supported by the current read-only preview."
        case .consent:return "No connection or call was made. Separate explicit confirmation is required."
        case .scope:return "This exact tool is outside your saved read-only allow-list."
        case .args:return "Enter a valid JSON object matching the displayed tool schema. No request was sent."
        case .uncertain:return "Outcome not independently confirmed. Do not rerun or reconnect until verified reconciliation."
        case .unavailable:return "Connection or test failed. No automatic retry was made."
        }
    }
}

struct MCPConnectionReview: Equatable {
    let id:UUID
    let profile:MCPProfile
    let scope:MCPUserScope
    let era:MCPProtocolEra
    let binding:MCPTransportBinding
    let expiresAt:Date
    var reviewText:String {
        let address:String
        let warning:String
        switch binding {
        case let .https(url,_):
            address=url
            warning=profile.keychainAccount == nil ? "Anonymous HTTPS; no credential sent." :
                "Only this exact endpoint-bound credential may be read from the dedicated macOS Keychain and sent to this URL. No redirects."
        case let .stdio(executable,hash,_,_):
            address=executable+"\nSHA-256: "+hash
            warning="This launches a private byte-identical copy of the approved native executable with no arguments or inherited environment. It is NOT sandboxed: it may access files or the network with your user permissions or spawn children. Trust the exact program and dependencies before continuing. Scripts/interpreters are unsupported."
        }
        let allowed=scope.toolNames.isEmpty ? "None (connection test only)" : scope.toolNames.joined(separator:", ")
        return "\(profile.label)\n\(address)\nProtocol: \(era.rawValue)\nSaved scope: \(scope.mode.title)\nTool allow-list: \(allowed)\n\n\(warning)\n\nThis allows one connection test and bounded tool listing. It does not authorize tool execution."
    }
}
struct MCPReadReview: Equatable {
    let id:UUID
    let profile:MCPProfile
    let scope:MCPUserScope
    let tool:String
    let schemaDigest:String
    let schemaPreview:String
    let canonicalArguments:Data
    let expiresAt:Date
    var reviewText:String {
        let address:String
        switch profile.endpoint {
        case let .https(url,_): address=url
        case let .stdio(path,_): address=path
        }
        return "Recipient: \(profile.label) · \(address)\nTool: \(tool)\nRead-only upper bound: \(scope.mode.title)\nSchema fingerprint: \(schemaDigest)\n\nExact arguments:\n\(String(decoding:canonicalArguments,as:UTF8.self))\n\nThis permits one fresh tool-list preflight and one read-only call with these exact arguments. The server's read-only hint is advisory; the server may still have effects. Do not include private data or credentials. No automatic retry."
    }
}
struct MCPManagerToolRow: Equatable {
    let name:String
    let schemaPreview:String
    let callable:Bool
    let reason:String
}
struct MCPManagerBridgeViewState {
    let state:MCPManagerConnectionState
    let status:String
    let serverID:UUID?
    let tools:[MCPManagerToolRow]
    let result:String
    let mayEdit:Bool
    let busy:Bool
    let held:Bool
    let sharedExecution:SharedExecutionSnapshot
}

final class MCPManagerBridge {
    private let lock=NSRecursiveLock()
    let executionGate:SharedExecutionGate
    private var ownedLease:SharedExecutionLease?
    private var unresolvedLease:SharedExecutionLease?
    private var cleanupFaultLease:SharedExecutionLease?
    private let auth=MCPManagerAuthorizationBox()
    private let adapter:MCPConnectionAdapter
    private let connectTransport:(MCPConnectionAdapter,MCPConnectionPermit,MCPProtocolEra,Bool)throws->[MCPListedTool]
    private var phase:MCPManagerConnectionState = .notConnected
    private var status = "Not connected. No test or tool call was made."
    private var connectedProfile:MCPProfile?
    private var pendingConnection:MCPConnectionReview?
    private var pendingRead:MCPReadReview?
    private var activeConnection:MCPConnectionPermit?
    private var activeRun:UUID?
    private var catalogue:[MCPListedTool]=[]
    private var output=""
    private var generation=0
    private var held=false
    private var inOperation=false

    init(executionGate:SharedExecutionGate) {
        self.executionGate=executionGate
        let box=auth
        adapter=MCPConnectionAdapter(configuration:.init(),currentAuthorization:{box.get().authorization($0)},secretLookup:{box.readCredential(account:$0)})
        connectTransport={ adapter,permit,era,local in
            try adapter.connect(permit,era:era,userConfirmedProtocolVersion:true,localExecutionExplicitlyApproved:local)
        }
    }
    #if AGENT_TEST
    init(executionGate:SharedExecutionGate=SharedExecutionGate(),fixtureConnect:@escaping(MCPConnectionAdapter,MCPConnectionPermit,MCPProtocolEra,Bool)throws->[MCPListedTool],
         fixtureSecretLookup:@escaping(String)->String? = {_ in nil}) {
        self.executionGate=executionGate
        let box=auth
        adapter=MCPConnectionAdapter(configuration:.init(),currentAuthorization:{box.get().authorization($0)},secretLookup:fixtureSecretLookup)
        connectTransport=fixtureConnect
    }
    #endif

    func viewState()->MCPManagerBridgeViewState {
        lock.lock();defer{lock.unlock()}
        let scope=connectedProfile.flatMap{auth.get().scopes[$0.id]}
        let rows=catalogue.map{tool -> MCPManagerToolRow in
            let reason:String
            if tool.descriptor == nil {reason="Unsupported input/output schema"}
            else if !tool.serverReadOnlyHint {reason="Server did not declare read-only"}
            else if scope?.permits(tool:tool.name,effect:.readOnly) != true {reason="Outside saved allow-list"}
            else {reason="Read-only candidate · separate confirmation required"}
            return .init(name:tool.name,schemaPreview:String(decoding:tool.inputSchema,as:UTF8.self),
                         callable:tool.descriptor != nil && tool.serverReadOnlyHint && scope?.permits(tool:tool.name,effect:.readOnly)==true,
                         reason:reason)
        }
        return .init(state:phase,status:status,serverID:connectedProfile?.id,tools:rows,result:output,
                     mayEdit:!inOperation && connectedProfile==nil && pendingConnection==nil && pendingRead==nil,
                     busy:inOperation,held:held,sharedExecution:executionGate.snapshot)
    }

    private func finishOwnership(_ lease:SharedExecutionLease,uncertain:Bool,attempted:Bool) {
        guard ownedLease==lease else{return}
        if uncertain {
            _=executionGate.markUnresolved(lease)
            unresolvedLease=lease
        } else if attempted {
            _=executionGate.finishVerifiedTerminal(lease)
        } else {
            _=executionGate.finishWithoutAttempt(lease)
        }
        ownedLease=nil
    }
    private func preserveCleanupFault() {
        if cleanupFaultLease==nil,adapter.hasUnconfirmedLocalShutdown {
            cleanupFaultLease=executionGate.recordUnconfirmedLocalCleanup()
        }
    }

    // Exact user-owned in-memory configuration. Changes revoke old review
    // tokens and update current authorization before any adapter replacement.
    // The window refuses edits while connected or busy; unexpected config
    // change still cancels matching owned operation and never silently reconnects.
    func synchronize(_ snapshot:MCPManagerSnapshot) throws {
        lock.lock();defer{lock.unlock()}
        guard snapshot != auth.get() else{return}
        generation &+= 1
        auth.update(snapshot)
        pendingConnection=nil;pendingRead=nil;output=""
        if inOperation {
            if let activeConnection { _=adapter.cancelConnection(activeConnection) }
            if let activeRun { _=adapter.cancel(runID:activeRun) }
            phase = .stopRequested;status="Configuration changed. Stop requested; awaiting outcome."
            throw MCPManagerBridgeError.notReady
        }
        do {
            try adapter.replaceConfiguration(snapshot.configuration)
            if adapter.hasUnconfirmedLocalShutdown {preserveCleanupFault();throw MCPManagerBridgeError.uncertain}
            connectedProfile=nil;catalogue=[]
            if !held {phase = .notConnected;status="Not connected. Review the saved configuration before connecting."}
        } catch {
            held=true;phase = .blocked;status=MCPManagerBridgeError.uncertain.localizedDescription
            throw MCPManagerBridgeError.uncertain
        }
    }

    // No network/launch. For stdio only, explicit user inspection permission
    // reads selected native file bytes and produces fingerprint review.
    func reviewGeneration()->Int {lock.lock();defer{lock.unlock()};return generation}

    func prepareConnection(profileID:UUID,revision:UUID,era:MCPProtocolEra,
                           localFileInspectionApproved:Bool,expectedGeneration:Int,now:Date=Date()) throws -> MCPConnectionReview {
        lock.lock()
        let localGeneration=generation
        guard executionGate.snapshot.available else {lock.unlock();throw MCPManagerBridgeError.sharedBusy}
        guard generation==expectedGeneration,!held,!inOperation,connectedProfile==nil,pendingConnection==nil,
              let current=auth.get().authorization(profileID),current.profile.revision==revision,
              let scope=auth.get().scopes[profileID] else {lock.unlock();throw MCPManagerBridgeError.notReady}
        inOperation=true;phase = .preparing;status="Preparing exact connection review. No connection started."
        lock.unlock()
        do {
            let binding:MCPTransportBinding
            switch current.profile.endpoint {
            case let .https(url,_):binding = .https(url:url,redirected:false)
            case let .stdio(path,script):
                guard script==nil else {throw MCPManagerBridgeError.unsupported}
                guard localFileInspectionApproved else {throw MCPManagerBridgeError.consent}
                binding=try MCPConnectionAdapter.inspectNativeExecutable(path:path,userSelectedFile:true)
            }
            lock.lock();defer{lock.unlock()}
            guard generation==localGeneration,auth.get().authorization(profileID)?.profile==current.profile,
                  auth.get().scopes[profileID]==scope else {throw MCPManagerBridgeError.stale}
            let review=MCPConnectionReview(id:UUID(),profile:current.profile,scope:scope,era:era,binding:binding,expiresAt:now.addingTimeInterval(120))
            pendingConnection=review;inOperation=false;phase = .reviewingConnection
            status="Awaiting explicit connection confirmation. Nothing connected."
            return review
        } catch {
            lock.lock();defer{lock.unlock()}
            inOperation=false;pendingConnection=nil
            phase = .notConnected;status="Connection review not completed. Nothing connected."
            throw error
        }
    }

    func rejectConnection(_ review:MCPConnectionReview) {
        lock.lock();defer{lock.unlock()}
        guard pendingConnection==review else{return}
        pendingConnection=nil;phase = .notConnected;status="Connection not approved. No connection was made."
    }

    // Explicit Connect & Test confirmation. Worker only. No automatic retries.
    func confirmConnection(_ review:MCPConnectionReview, userConfirmedExactReview:Bool, now:Date=Date()) throws {
        lock.lock()
        let localGeneration=generation
        let permit:MCPConnectionPermit
        var acquired:SharedExecutionLease?
        do {
            guard !held,!inOperation,pendingConnection==review,userConfirmedExactReview,
                  now<=review.expiresAt,now>=review.expiresAt.addingTimeInterval(-120),
                  auth.get().authorization(review.profile.id)?.profile==review.profile,
                  auth.get().scopes[review.profile.id]==review.scope else {throw MCPManagerBridgeError.stale}
            guard let lease=executionGate.acquire(.mcpConnection) else {throw MCPManagerBridgeError.sharedBusy}
            acquired=lease;ownedLease=lease
            pendingConnection=nil
            permit=try adapter.approveConnection(server:review.profile.id,binding:review.binding,era:review.era,
                                                 userConfirmedExactConnection:true,now:now)
            activeConnection=permit;phase = .connecting;inOperation=true
            status="Connection test in progress. Waiting for real tool catalogue."
            lock.unlock()
        } catch {
            if let acquired {finishOwnership(acquired,uncertain:false,attempted:false)}
            if pendingConnection==review {pendingConnection=nil}
            if !held && !inOperation && pendingConnection==nil {
                phase=connectedProfile==nil ? .notConnected:.connected
                status="No new connection started."
            }
            lock.unlock();throw error
        }
        do {
            let local:Bool
            if case .stdio=review.binding {local=true} else {local=false}
            guard let acquired,executionGate.markAttempt(acquired) else {throw MCPManagerBridgeError.stale}
            let tools=try connectTransport(adapter,permit,review.era,local)
            lock.lock()
            guard generation==localGeneration else {
                lock.unlock()
                do {try adapter.disconnectIdle(userConfirmed:true)}
                catch {throw MCPManagerBridgeError.uncertain}
                throw MCPManagerBridgeError.stale
            }
            connectedProfile=review.profile;catalogue=tools;output=""
            phase = .connected;status="Tested connection · \(tools.count) observed tool(s). No tool call approved."
            activeConnection=nil;inOperation=false
            finishOwnership(acquired,uncertain:false,attempted:true)
            lock.unlock()
        } catch {
            lock.lock();activeConnection=nil;connectedProfile=nil;catalogue=[];inOperation=false
            // Connection tests can launch a user-approved local program. If
            // final state cannot be independently established, keep adapter
            // internal safety hold; UI does not invent connection status.
            let unknown=(error as? MCPWireFailure) == .uncertainEffect || (error as? MCPManagerBridgeError) == .uncertain || adapter.hasUnconfirmedLocalShutdown
            if let acquired {finishOwnership(acquired,uncertain:unknown,attempted:true)}
            if unknown {held=true;phase = .blocked;status=MCPManagerBridgeError.uncertain.localizedDescription}
            else {phase = .notConnected;status="Connection not established. No automatic retry."}
            lock.unlock()
            throw error
        }
    }

    private static func containsCredential(_ value:Any)->Bool {
        // Conservative tripwire, not a comprehensive secret detector. Review
        // exact values remains mandatory. Credentials belong in scoped Keychain,
        // never tool arguments in this preview.
        if let object=value as? [String:Any] {
            let sensitive:Set<String>=["password","passwd","secret","token","apikey","authorization","accesstoken","refreshtoken","privatekey"]
            return object.contains{key,v in
                let normalized=key.lowercased().filter{$0.isLetter || $0.isNumber}
                return sensitive.contains(normalized) || containsCredential(v)
            }
        }
        if let values=value as? [Any] {return values.contains(where:containsCredential)}
        if let text=value as? String {return !MCPManagerStore.safeConfiguredText(text)}
        return false
    }

    func prepareRead(tool:String, argumentsText:String, now:Date=Date()) throws -> MCPReadReview {
        lock.lock();defer{lock.unlock()}
        guard executionGate.snapshot.available else {throw MCPManagerBridgeError.sharedBusy}
        guard !held,!inOperation,pendingRead==nil,phase == .connected,let p=connectedProfile,
              auth.get().authorization(p.id)?.profile==p,
              let scope=auth.get().scopes[p.id] else {throw MCPManagerBridgeError.notReady}
        guard scope.permits(tool:tool,effect:.readOnly) else {throw MCPManagerBridgeError.scope}
        guard let listed=catalogue.first(where:{$0.name==tool}),listed.serverReadOnlyHint,let descriptor=listed.descriptor else {throw MCPManagerBridgeError.unsupported}
        guard argumentsText.utf8.count<=16_384,
              let parsed=try? MCPStrictJSON.object(Data(argumentsText.utf8)),
              !Self.containsCredential(parsed),
              let canonical=try? MCPStrictJSON.encode(parsed),
              descriptor.validates(arguments:canonical) else {throw MCPManagerBridgeError.args}
        let review=MCPReadReview(id:UUID(),profile:p,scope:scope,tool:tool,schemaDigest:descriptor.schemaDigest,
                                 schemaPreview:String(decoding:listed.inputSchema,as:UTF8.self),
                                 canonicalArguments:canonical,expiresAt:now.addingTimeInterval(120))
        pendingRead=review;phase = .reviewingRead;status="Awaiting exact read-only call confirmation. No tool call made."
        return review
    }

    func rejectRead(_ review:MCPReadReview) {
        lock.lock();defer{lock.unlock()}
        guard pendingRead==review else{return}
        pendingRead=nil;phase = .connected;status="Read call not approved. No tool call made."
    }

    func confirmRead(_ review:MCPReadReview,userConfirmedExactReview:Bool,now:Date=Date()) throws {
        lock.lock()
        let localGeneration=generation
        let permit:MCPToolPermit
        var acquired:SharedExecutionLease?
        let run=UUID()
        do {
            guard !held,!inOperation,pendingRead==review,userConfirmedExactReview,connectedProfile==review.profile,
                  now<=review.expiresAt,now>=review.expiresAt.addingTimeInterval(-120),
                  auth.get().authorization(review.profile.id)?.profile==review.profile,
                  auth.get().scopes[review.profile.id]==review.scope,
                  review.scope.permits(tool:review.tool,effect:.readOnly),
                  catalogue.first(where:{$0.name==review.tool})?.descriptor?.schemaDigest==review.schemaDigest else {throw MCPManagerBridgeError.stale}
            guard let lease=executionGate.acquire(.mcpRead) else {throw MCPManagerBridgeError.sharedBusy}
            acquired=lease;ownedLease=lease
            pendingRead=nil
            permit=try adapter.approveReadCall(server:review.profile.id,tool:review.tool,canonicalArguments:review.canonicalArguments,
                                               runID:run,userConfirmedExactReadAndFreshList:true,now:now)
            activeRun=run;inOperation=true;phase = .calling;output=""
            status="Approved read-only call · verifying fresh tool schema, then waiting for result."
            lock.unlock()
        } catch {
            if let acquired {finishOwnership(acquired,uncertain:false,attempted:false)}
            if pendingRead==review {pendingRead=nil}
            if pendingRead==nil && connectedProfile != nil && !held && !inOperation {phase = .connected;status="No new tool call started."}
            lock.unlock();throw error
        }
        do {
            guard let acquired,executionGate.markAttempt(acquired) else {throw MCPManagerBridgeError.stale}
            let result=try adapter.executeRead(permit,arguments:review.canonicalArguments)
            lock.lock()
            guard generation==localGeneration else {
                activeRun=nil;inOperation=false;phase = .blocked;held=true
                status=MCPManagerBridgeError.uncertain.localizedDescription
                lock.unlock();throw MCPManagerBridgeError.uncertain
            }
            output="Tool: "+review.tool+" · Server: "+review.profile.label+"\n\n"+result.textBlocks.joined(separator:"\n")
            catalogue=adapter.listedTools(server:review.profile.id)
            activeRun=nil;inOperation=false;phase = .connected
            finishOwnership(acquired,uncertain:false,attempted:true)
            status="Read-only call returned a verified protocol response. Server content below is untrusted data."
            lock.unlock()
        } catch {
            var localShutdownUnknown=false
            do {try adapter.disconnectIdle(userConfirmed:true)}
            catch {localShutdownUnknown=true}
            lock.lock();activeRun=nil;inOperation=false;connectedProfile=nil;catalogue=[];output=""
            let unknown=localShutdownUnknown || (error as? MCPWireFailure) == .uncertainEffect || (error as? MCPManagerBridgeError) == .uncertain
            if let acquired {finishOwnership(acquired,uncertain:unknown,attempted:true)}
            if unknown {held=true;phase = .blocked;status=MCPManagerBridgeError.uncertain.localizedDescription}
            else {phase = .notConnected;status="Read-only call not completed. Connection closed; no automatic retry."}
            lock.unlock();throw error
        }
    }

    // Known exact pending/active permit only. Do not clear unknown effect holds.
    func requestStop() {
        lock.lock();defer{lock.unlock()}
        generation &+= 1;pendingConnection=nil;pendingRead=nil;output=""
        if let permit=activeConnection {
            _=adapter.cancelConnection(permit);phase = .stopRequested;status="Stop requested for connection test; awaiting outcome."
        } else if let run=activeRun {
            _=adapter.cancel(runID:run);phase = .stopRequested;status="Stop requested for exact read call. Remote effects may remain unknown."
        } else if inOperation {
            phase = .stopRequested;status="Cancelled pending review; no new connection or tool call is allowed."
        } else if !held {
            phase=connectedProfile==nil ? .notConnected:.connected
            status="Pending review cancelled. No new call."
        }
    }

    func disconnect(userConfirmed:Bool) throws {
        lock.lock()
        guard userConfirmed,!inOperation,connectedProfile != nil else {lock.unlock();throw MCPManagerBridgeError.notReady}
        pendingConnection=nil;pendingRead=nil;output="";inOperation=true;phase = .disconnecting;status="Closing owned local connection."
        lock.unlock()
        do {
            try adapter.disconnectIdle(userConfirmed:true)
            lock.lock();connectedProfile=nil;catalogue=[];inOperation=false
            phase = .notConnected;status="Local connection closed. Remote session effects are not inferred.";lock.unlock()
        } catch {
            lock.lock();preserveCleanupFault();connectedProfile=nil;catalogue=[];inOperation=false;held=true;phase = .blocked
            status=MCPManagerBridgeError.uncertain.localizedDescription;lock.unlock();throw error
        }
    }
}
