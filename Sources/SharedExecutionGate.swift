// One process-local coordinator for SoloDive-owned executions only. It is not
// a claim about external Agent!/MCP/server activity or other macOS apps.
// Exact lease identity is private. Snapshot includes only categories, never
// run tags, URLs, arguments, prompts, raw errors, credentials, or tool output.
import Foundation

public enum SharedExecutionOwner: String, Equatable, CaseIterable {
    case bubbleTask, bubbleDraft, mcpConnection, mcpRead, mcpCleanup
    var displayName:String {
        switch self {
        case .bubbleTask:return "Bubble task"
        case .bubbleDraft:return "Bubble draft insertion"
        case .mcpConnection:return "MCP connection test"
        case .mcpRead:return "MCP read-only tool call"
        case .mcpCleanup:return "MCP local process cleanup"
        }
    }
}

public struct SharedExecutionSnapshot: Equatable {
    public let active: SharedExecutionOwner?
    public let unresolved: [SharedExecutionOwner]
    public let userPaused:Bool
    public var drained:Bool {active==nil && unresolved.isEmpty}
    public var available:Bool {drained && !userPaused}
    public var blockMessage:String? {
        if !unresolved.isEmpty {
            return "Owned execution outcome unresolved (" + unresolved.map(\.displayName).joined(separator:", ") + "). New execution blocked."
        }
        if let active {return active.displayName + " owns execution. Finish or Stop that exact operation first."}
        if userPaused {return "Paused by you. Review and explicitly resume before new execution."}
        return nil
    }
}

// Opaque nonce, no user data. No constructible lease from text or metadata.
public struct SharedExecutionLease: Equatable {
    fileprivate let nonce: UUID
    public let owner: SharedExecutionOwner
}

/// Caller must be the verified owner transition, not model/tool content.
public enum SharedExecutionReconciliation {
    case verifiedOwnedTerminal
    case verifiedOwnedIdle
    case verifiedLocalTextWorkerExit
    case verifiedOwnedLocalCleanup
}

public final class SharedExecutionGate: @unchecked Sendable {
    private let lock=NSLock()
    private struct Active {var lease:SharedExecutionLease;var attempted:Bool}
    private var active:Active?
    private var unresolved:[UUID:SharedExecutionLease]=[:]
    private var userPaused=false
    public init(){}
    public var snapshot:SharedExecutionSnapshot {
        lock.lock();defer{lock.unlock()}
        let owners=SharedExecutionOwner.allCases.filter{kind in unresolved.values.contains{$0.owner==kind}}
        return .init(active:active?.lease.owner,unresolved:owners,userPaused:userPaused)
    }

    // Atomic one-shot acquisition. A mere review or connected idle MCP session
    // acquires nothing. A caller may precheck snapshot for display only.
    @discardableResult
    public func acquire(_ owner:SharedExecutionOwner)->SharedExecutionLease? {
        lock.lock();defer{lock.unlock()}
        guard active==nil,unresolved.isEmpty,!userPaused,owner != .mcpCleanup else{return nil}
        let lease=SharedExecutionLease(nonce:UUID(),owner:owner)
        active=Active(lease:lease,attempted:false)
        return lease
    }

    @discardableResult
    public func markAttempt(_ lease:SharedExecutionLease)->Bool {
        lock.lock();defer{lock.unlock()}
        guard active?.lease==lease else{return false}
        active?.attempted=true
        return true
    }

    // Only a proven pre-attempt refusal; cannot release after dispatch claim.
    @discardableResult
    public func finishWithoutAttempt(_ lease:SharedExecutionLease)->Bool {
        lock.lock();defer{lock.unlock()}
        guard active?.lease==lease,active?.attempted==false else{return false}
        active=nil;return true
    }

    // Verified known terminal/closure, not a timer or local Stop flag.
    // Unknown leases cannot be released by a late callback via this function.
    @discardableResult
    public func finishVerifiedTerminal(_ lease:SharedExecutionLease)->Bool {
        lock.lock();defer{lock.unlock()}
        guard active?.lease==lease else{return false}
        active=nil;return true
    }

    @discardableResult
    public func markUnresolved(_ lease:SharedExecutionLease)->Bool {
        lock.lock();defer{lock.unlock()}
        guard active?.lease==lease else{return false}
        active=nil;unresolved[lease.nonce]=lease;return true
    }

    // An explicitly disconnected *idle* local MCP child may fail to exit;
    // cleanup is not a new tool executor and must not cancel unrelated current
    // Bubble work. Add a fault barrier without touching that active lease.
    public func recordUnconfirmedLocalCleanup()->SharedExecutionLease {
        lock.lock();defer{lock.unlock()}
        let lease=SharedExecutionLease(nonce:UUID(),owner:.mcpCleanup)
        unresolved[lease.nonce]=lease
        return lease
    }

    // User takeover only prevents NEW ownership. The current exact owner keeps
    // its lease; never cancel unrelated MCP or Bubble by toggling this flag.
    public func pauseNewExecution() {lock.lock();userPaused=true;lock.unlock()}
    @discardableResult
    public func resumeUserPause(userConfirmed:Bool)->Bool {
        lock.lock();defer{lock.unlock()}
        guard userConfirmed,userPaused,active==nil,unresolved.isEmpty else{return false}
        userPaused=false;return true
    }

    // Exact unresolved owner only, and typed source of independently verified
    // evidence. User approval to restart/rerun is not such evidence. No reset
    // or blanket unlock. Text worker exit proves local execution ended, not
    // whether a provider processed/charged its earlier request.
    @discardableResult
    public func reconcile(_ lease:SharedExecutionLease,evidence:SharedExecutionReconciliation)->Bool {
        lock.lock();defer{lock.unlock()}
        guard unresolved[lease.nonce]==lease else{return false}
        switch evidence {
        case .verifiedLocalTextWorkerExit:
            guard lease.owner == .bubbleTask else{return false}
        case .verifiedOwnedIdle:
            guard lease.owner == .bubbleTask else{return false}
        case .verifiedOwnedLocalCleanup:
            guard lease.owner == .mcpCleanup else{return false}
        case .verifiedOwnedTerminal:
            guard lease.owner != .mcpCleanup else{return false}
        }
        unresolved.removeValue(forKey:lease.nonce);return true
    }
}
