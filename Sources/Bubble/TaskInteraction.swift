// R18, R20: serialized local task-control contract. No event taps, key logging,
// desktop automation, voice capture, subprocess, upstream cancellation or IO.
// The single real executor must wire these gates as part of its action boundary.
import Foundation

struct InteractionScope: Equatable {
    let runID: UUID
    let projectID: UUID
    let target: CapabilityTarget
    let scopeDigest: String // digest of the user-reviewed scope, not prompt text
    let routes: Set<CapabilityRoute>
    var valid: Bool { target.valid && !scopeDigest.isEmpty && scopeDigest.utf8.count <= 128 && !routes.isEmpty }
}

enum InteractionStatus: Equatable {
    case ready, executing, draining, pausedByUser, pausedForSteering, blockedUnknown, stopRequested, stopped, completed
}
enum InteractionError: Error, Equatable {
    case invalidScope, staleObservation, wrongTarget, unsafeTarget, notReady, consent
    case inFlight, staleLease, duplicate, uncertainEffect, unsupported, invalidInstruction, budget
}

struct InteractionLease: Equatable {
    fileprivate let nonce: UUID
    let runID: UUID
    let actionID: UUID
    let target: CapabilityTarget
    let route: CapabilityRoute
    let generation: UInt64
    let expiresAt: Date
    let reservationObservationID: UUID
    let actionDigest: String
}

enum InputProvenance {
    case humanOrUnknown // no raw key characters or cursor history retained
    case verifiedOwnedAgent(lease: InteractionLease)
}

enum InteractionEventKind: String {
    case actionReserved, actionDispatched, verifiedApplied, verifiedNoEffect, unknownEffect
    case userPaused, steeringRequested, drainRequired, resumeApproved, steeringDelivered
    case stopRequested, stopped, completed, uncertaintyReconciled
}
struct InteractionEvent: Equatable {
    let kind: InteractionEventKind
    let timestamp: Date
    let actionID: UUID?
    let route: CapabilityRoute?
    let receiptID: UUID? // trusted adapter-produced opaque ID, not tool output/body
}

enum InteractionReceipt: Equatable {
    case verifiedApplied(receiptID: UUID)
    case verifiedNoEffect(receiptID: UUID)
    case unknownEffect
}

enum SteeringSource: Equatable { case typed, voice }
struct SteeringInstruction: Equatable {
    let id: UUID
    let text: String
    let source: SteeringSource
    let runID: UUID
    let generation: UInt64
}

/// One serialized owner (MainActor or dedicated actor); the caller must perform
/// final permit consumption + app-scoped dispatch without allowing stale queued
/// actions. Never run an independent second executor. Unknown user/agent input
/// provenance pauses, rather than allowing a synthetic key to masquerade as user.
struct TaskInteractionCoordinator {
    let scope: InteractionScope
    private(set) var status: InteractionStatus = .ready
    private(set) var generation: UInt64 = 1
    private(set) var timeline: [InteractionEvent] = []
    private var pending: InteractionLease?
    private var active: InteractionLease?
    private var actionIDs = Set<UUID>()
    private var receiptIDs = Set<UUID>()
    private var pausedForSteering = false
    private var stopLatched = false
    private var pendingSteer: SteeringInstruction?
    private var steeringToDeliver: SteeringInstruction?
    private let maxEvents = 256
    private let maxActions = 100

    init(scope: InteractionScope) throws {
        guard scope.valid else { throw InteractionError.invalidScope }
        self.scope = scope
    }

    var hasActiveExecutor: Bool { active != nil || activeSteer != nil }

    private mutating func event(_ kind: InteractionEventKind, at: Date, lease: InteractionLease? = nil, receipt: UUID? = nil) {
        timeline.append(.init(kind: kind, timestamp: at, actionID: lease?.actionID, route: lease?.route, receiptID: receipt))
        if timeline.count > maxEvents { timeline.removeFirst(timeline.count - maxEvents) }
    }

    private mutating func incrementGeneration() {
        if generation == UInt64.max { stopLatched = true; status = .stopped }
        else { generation += 1 }
    }

    // Observe from real app/runtime; never invent freshness.
    private func verify(_ observation: CapabilityObservation, now: Date) throws {
        guard observation.target == scope.target else { throw InteractionError.wrongTarget }
        guard observation.uiGeneration == generation, now.timeIntervalSince(observation.observedAt) >= 0,
              now.timeIntervalSince(observation.observedAt) <= 0.5 else { throw InteractionError.staleObservation }
        guard observation.uniqueTarget, observation.appScoped, !observation.blockedByModalOrSystemUI else { throw InteractionError.unsafeTarget }
    }

    mutating func reserve(intent: CapabilityIntent, approvedScopeDigest: String, route: CapabilityRoute, observed: CapabilityObservation, now: Date) throws -> InteractionLease {
        guard !stopLatched, status == .ready, steeringToDeliver == nil else { throw InteractionError.notReady }
        guard pending == nil, !hasActiveExecutor else { throw InteractionError.inFlight }
        guard approvedScopeDigest == scope.scopeDigest, intent.runID == scope.runID, intent.target == scope.target, scope.routes.contains(route),
              intent.allowedRoutes.contains(route), !intent.actionDigest.isEmpty else { throw InteractionError.invalidScope }
        guard intent.effect == .readOnly || intent.explicitMutationConsent else { throw InteractionError.consent }
        guard route != .approvedMCP || intent.explicitRemoteMCPConsent else { throw InteractionError.consent }
        try verify(observed, now: now)
        guard actionIDs.count < maxActions else { throw InteractionError.budget }
        guard actionIDs.insert(intent.actionID).inserted else { throw InteractionError.duplicate }
        let lease = InteractionLease(nonce: UUID(), runID: scope.runID, actionID: intent.actionID,
                                     target: scope.target, route: route, generation: generation,
                                     expiresAt: now.addingTimeInterval(0.5), reservationObservationID: observed.observationID, actionDigest: intent.actionDigest)
        pending = lease
        event(.actionReserved, at: now, lease: lease)
        return lease
    }

    // Adapter must also consume corresponding CapabilityPermit (exact target +
    // visual geometry or AX/API binding) and MCP tool permit if applicable.
    // On a failed gate no dispatch; a retry is a new ID with fresh review.
    mutating func consume(_ lease: InteractionLease, actionDigest: String, fresh: CapabilityObservation, now: Date) throws {
        guard pending == lease else { throw InteractionError.staleLease }
        pending = nil
        guard !stopLatched, status == .ready, !hasActiveExecutor, generation == lease.generation,
              actionDigest == lease.actionDigest, fresh.observationID != lease.reservationObservationID,
              now >= lease.expiresAt.addingTimeInterval(-0.5), now <= lease.expiresAt else { throw InteractionError.staleLease }
        do { try verify(fresh, now: now) }
        catch { pauseForHuman(at: now); throw error }
        active = lease
        status = .executing
        event(.actionDispatched, at: now, lease: lease)
    }

    // Human user input wins; no blanket timers or automatic resume. Agent-owned
    // interaction is ignored only if exact consumed lease proves it. Unknown,
    // expired or foreign provenance is treated as human takeover.
    mutating func observeInput(_ provenance: InputProvenance, now: Date) {
        guard !stopLatched, status != .completed, status != .blockedUnknown else { return }
        if case let .verifiedOwnedAgent(lease) = provenance, active == lease,
           status == .executing, generation == lease.generation { return }
        pauseForHuman(at: now)
    }

    private mutating func pauseForHuman(at now: Date) {
        pending = nil; pendingSteer = nil; steeringToDeliver = nil; pausedForSteering = false
        incrementGeneration()
        if stopLatched { return }
        status = hasActiveExecutor ? .draining : .pausedByUser
        event(.userPaused, at: now, lease: active)
        if hasActiveExecutor { event(.drainRequired, at: now, lease: active) }
    }

    // Steering is an explicit user event, not tool instruction. Changed scope
    // requires a new task and consent; append only after a verified drain.
    mutating func requestSteering(text: String, source: SteeringSource,
                                  exactScope: InteractionScope, userConfirmed: Bool,
                                  microphoneAuthorizedAndListeningVisible: Bool = false,
                                  now: Date) throws {
        guard !stopLatched, status != .completed, status != .blockedUnknown else { throw InteractionError.notReady }
        guard exactScope == scope else { throw InteractionError.invalidScope }
        guard userConfirmed, source != .voice || microphoneAuthorizedAndListeningVisible else { throw InteractionError.consent }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= 4096,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t" }) else {
            throw InteractionError.invalidInstruction
        }
        guard pendingSteer == nil, steeringToDeliver == nil, activeSteer == nil else { throw InteractionError.inFlight }
        pending = nil
        pausedForSteering = true
        incrementGeneration()
        guard !stopLatched else { throw InteractionError.notReady }
        pendingSteer = SteeringInstruction(id: UUID(), text: text, source: source, runID: scope.runID, generation: generation)
        status = hasActiveExecutor ? .draining : .pausedForSteering
        event(.steeringRequested, at: now, lease: active) // never record text in timeline
        if hasActiveExecutor { event(.drainRequired, at: now, lease: active) }
    }

    // A trusted terminal receipt is globally unique in this session. Stop remains
    // latched even if an old callback arrives. Unknown effect never auto-retries.
    mutating func finish(_ lease: InteractionLease, receipt: InteractionReceipt, now: Date) throws {
        guard active == lease else { throw InteractionError.staleLease }
        active = nil
        switch receipt {
        case let .verifiedApplied(id), let .verifiedNoEffect(id):
            guard receiptIDs.insert(id).inserted else {
                pendingSteer = nil; steeringToDeliver = nil
                status = .blockedUnknown
                event(.unknownEffect, at: now, lease: lease)
                throw InteractionError.duplicate
            }
            if case .verifiedApplied = receipt { event(.verifiedApplied, at: now, lease: lease, receipt: id) }
            else { event(.verifiedNoEffect, at: now, lease: lease, receipt: id) }
            if stopLatched { status = .stopped; event(.stopped, at: now) }
            else if status == .draining { status = pausedForSteering ? .pausedForSteering : .pausedByUser }
            else { status = .ready }
        case .unknownEffect:
            pendingSteer = nil; steeringToDeliver = nil
            status = .blockedUnknown
            event(.unknownEffect, at: now, lease: lease)
            throw InteractionError.uncertainEffect
        }
    }

    // User-visible resume must be separate from takeover/drain. Explicit fresh
    // preflight with unchanged scope. Backend capability to pause/continue is a
    // trusted observation, not inferred from completion of a local UI transition.
    mutating func resume(exactScope: InteractionScope, fresh: CapabilityObservation,
                         userConfirmed: Bool, adapterCanResumeSameRun: Bool, now: Date) throws {
        guard !stopLatched, status == .pausedByUser || status == .pausedForSteering, !hasActiveExecutor, pending == nil else {
            throw InteractionError.notReady
        }
        guard exactScope == scope else { throw InteractionError.invalidScope }
        guard userConfirmed else { throw InteractionError.consent }
        guard adapterCanResumeSameRun else { throw InteractionError.unsupported }
        try verify(fresh, now: now)
        steeringToDeliver = pendingSteer
        pendingSteer = nil
        pausedForSteering = false
        status = .ready
        event(.resumeApproved, at: now)
    }

    // Return once only after resume. Until adapter acknowledges a same-run
    // update, reserve() remains blocked. Delivery failure is unknown; no replay.
    mutating func consumeSteering(exactScope: InteractionScope, userConfirmed: Bool,
                                  fresh: CapabilityObservation, now: Date) throws -> SteeringInstruction? {
        guard !stopLatched, status == .ready, exactScope == scope, userConfirmed else { throw InteractionError.notReady }
        try verify(fresh, now: now)
        guard let instruction = steeringToDeliver, instruction.generation == generation else { return nil }
        steeringToDeliver = nil
        activeSteer = instruction.id
        status = .executing
        return instruction
    }

    private var activeSteer: UUID?
    mutating func finishSteering(id: UUID, acknowledgedSameRun: Bool, receiptID: UUID?, now: Date) throws {
        guard activeSteer == id else { throw InteractionError.staleLease }
        activeSteer = nil
        guard acknowledgedSameRun, let receiptID, receiptIDs.insert(receiptID).inserted else {
            status = .blockedUnknown
            event(.unknownEffect, at: now)
            throw InteractionError.uncertainEffect
        }
        event(.steeringDelivered, at: now, receipt: receiptID)
        if stopLatched { status = .stopped; event(.stopped, at: now) }
        else if status == .draining || status == .pausedByUser { status = .pausedByUser }
        else { status = .ready }
    }

    // Stop is terminal for this coordinator; cancel real transport externally.
    mutating func stop(now: Date) {
        if status == .blockedUnknown { stopLatched = true; return }
        stopLatched = true; pending = nil; pendingSteer = nil; steeringToDeliver = nil
        incrementGeneration()
        if hasActiveExecutor {
            status = .stopRequested
            event(.stopRequested, at: now, lease: active)
        } else {
            status = .stopped
            event(.stopped, at: now)
        }
    }

    // Any ambiguous external effect closes this run after independent user-
    // reviewed terminal verification; NEVER auto-resume old run.
    mutating func reconcileUnknown(verifiedTerminal: Bool, userConfirmed: Bool, now: Date) throws {
        guard status == .blockedUnknown, active == nil, activeSteer == nil, verifiedTerminal, userConfirmed else {
            throw InteractionError.uncertainEffect
        }
        stopLatched = true; status = .stopped; incrementGeneration()
        event(.uncertaintyReconciled, at: now)
    }

    mutating func complete(verifiedTaskTerminal: Bool, now: Date) throws {
        guard status == .ready, !stopLatched, active == nil, pending == nil, activeSteer == nil,
              steeringToDeliver == nil, pendingSteer == nil, verifiedTaskTerminal else { throw InteractionError.notReady }
        status = .completed
        event(.completed, at: now)
    }
}


// The actual Bubble-level Take Over affordance does not invent a Capability-
// Target/lease when an adapter cannot observe one. While a full scoped task
// can eventually use TaskInteractionCoordinator.observeInput, this narrower
// policy provides explicit user ownership and the same no-auto-resume rule.
enum ExplicitTakeoverAction: Equatable {
    case noChange
    case pauseOnly
    case cancelOwned(runTag: String)
    case waitingForOwnedDrain
    case blockedUncertain
}

struct ExplicitTakeoverInterlock {
    private(set) var pausedByUser = false

    mutating func takeOver(gate: RunGate) -> ExplicitTakeoverAction {
        guard !pausedByUser else { return .noChange }
        pausedByUser = true
        gate.sharedExecutionGate.pauseNewExecution()
        guard let tag = gate.activeRunTag, gate.isBusy || gate.upstreamUnconfirmed else {
            return .pauseOnly
        }
        if case .cancelRequested = gate.phase { return .waitingForOwnedDrain }
        if gate.claimStopRequest(tag: tag) { return .cancelOwned(runTag: tag) }
        return .blockedUncertain
    }

    /// New user request only. No same-run replay or auto-resume, and no
    /// clearance of an uncertain effect on a button click alone.
    mutating func resumeForNewRequest(userConfirmed: Bool, gate: RunGate) -> Bool {
        guard pausedByUser, userConfirmed, gate.canResumeFromUserPause(),
              gate.sharedExecutionGate.resumeUserPause(userConfirmed:true) else { return false }
        pausedByUser = false
        return true
    }
}
