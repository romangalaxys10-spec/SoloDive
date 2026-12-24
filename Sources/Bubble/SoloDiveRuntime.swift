import Foundation

// SoloDiveRuntime — @main-agnostic facade the production app can adopt later.
//
// Safety posture (do not weaken):
// - No URLSession sender lives in this file. Live network is NOT authorized.
// - Swarm is analyze-only. Default mode is Single. Agent! concurrent orchestration is unsupported.
// - Agent! write stays blocked. Keys never enter JSON. Legacy apiKey is never migrated.
// - `live(store:)` wires a fail-closed stub, not a real sender. It cannot silently spend.
// - `offline(store:transport:)` wires an injected OfflineTransport. It still cannot
//   reach the network. Consent (approved endpoint+model, plan-host exact, costCap)
//   is enforced by RouteEngine exactly as before. This factory does not spend.

/// Transport that can be cancelled. Protocol only in this lane.
/// A real HTTPS sender MUST NOT be implemented here without an explicit, separate
/// spend-authorization gate. There is intentionally no URLSession conforming type.
protocol CancellableTransport: Transport {
    func cancel()
}

/// Unreachable live transport. Attempting to send fails closed with a typed
/// outcome, not a process trap. Zero network. No URLSession. No retry.
final class LiveTransportStub: CancellableTransport {
    init() {}

    func send(endpoint: String, model: String, prompt: String, key: String?) -> MockResponse {
        // Fail closed before any I/O. Never a real request. Never a trap.
        MockResponse(code: 599, body: "live transport not authorized", retryAfter: nil)
    }

    func cancel() {
        // Nothing is ever in flight.
    }
}

/// Budget reserved before any offline send. costCap and maxSteps are applied to
/// RouteEngine at construction. tokenCap and timeCapMs are SwarmCaps concerns
/// (RouteEngine has no token accounting); they are stored so a later analyze
/// swarm can adopt the same numbers.
struct OfflineBudget: Equatable {
    var maxSteps: Int = 6
    var tokenCap: Int = 20_000
    var costCap: Double = 0
    var timeCapMs: Int = 30_000
}

final class SoloDiveRuntime {
    let store: ProviderStore
    let swarm: SwarmEngine?
    let route: RouteEngine

    /// Optional injected offline transport. Does NOT enable network.
    /// nil for `live(store:)`. Set by `offline(store:transport:)`.
    /// Status is still derived from `route.transport`, not from this var alone.
    var injectedTransport: Transport?

    /// Offline run budget. Applied to RouteEngine when created via offline().
    private(set) var budget = OfflineBudget()

    /// Caller-facing generation. Bumping it stales in-flight / queued `routeOnce` calls
    /// that were started with the previous value. Thread-safe.
    private var generationCounter: Int = 1
    private let genLock = NSLock()
    /// Serializes RouteEngine runs so two `routeOnce` calls cannot interleave sends.
    /// Held only around `route.run`, never around `genLock` waits that a transport could call.
    private let runLock = NSLock()

    init(store: ProviderStore, swarm: SwarmEngine?, route: RouteEngine, injectedTransport: Transport? = nil) {
        self.store = store
        self.swarm = swarm
        self.route = route
        self.injectedTransport = injectedTransport
    }

    /// Wire a "live" runtime that CANNOT reach the network.
    /// Transport is `LiveTransportStub` (fail-closed). Swarm, if present, is Single
    /// and its send closure also refuses. This factory does not spend.
    /// `routeOnce` still returns typed `.blocked`. Do not turn this into a real sender.
    static func live(store: ProviderStore) -> SoloDiveRuntime {
        let routeEngine = RouteEngine(store: store, transport: LiveTransportStub())
        let swarmEngine = SwarmEngine(
            store: store,
            mode: .single,
            bindings: [],
            caps: SwarmCaps(),
            send: { _, _, _, _, _ in
                SwarmWire(code: 599, body: "live transport not authorized", retryAfter: nil)
            },
            onToolWrite: { _ in false }
        )
        return SoloDiveRuntime(store: store, swarm: swarmEngine, route: routeEngine)
    }

    /// Wire an offline runtime for tests and future local analysis.
    /// - Transport is the injected OfflineTransport (scripted table; no network I/O).
    /// - Explicit consent still required: parsed https, exact approved endpoint+model,
    ///   plan-host exact (or both opt-ins + costCap > 0), key present.
    /// - Swarm is analyze-only, Single default, onToolWrite refused.
    /// - Budget reserved before send: maxSteps → maxTotalAttempts, costCap → RouteEngine.
    ///   401/403 still stop. Post-response cancel is observed by routeOnce.
    static func offline(
        store: ProviderStore,
        transport: OfflineTransport,
        budget: OfflineBudget = OfflineBudget()
    ) -> SoloDiveRuntime {
        let routeEngine = RouteEngine(store: store, transport: transport, costCap: budget.costCap)
        routeEngine.maxTotalAttempts = max(1, budget.maxSteps)
        let swarmEngine = SwarmEngine(
            store: store,
            mode: .single,
            bindings: [],
            caps: SwarmCaps(
                maxParallel: 1,
                maxSteps: budget.maxSteps,
                tokenCap: budget.tokenCap,
                timeCapMs: budget.timeCapMs,
                costCap: budget.costCap
            ),
            send: { [transport] ep, m, p, k, t in
                transport.swarmSend(ep, m, p, k, t)
            },
            onToolWrite: { _ in false }
        )
        let rt = SoloDiveRuntime(
            store: store, swarm: swarmEngine, route: routeEngine, injectedTransport: transport
        )
        rt.budget = budget
        return rt
    }

    /// Build a swarm engine that sends through the injected OfflineTransport.
    /// Caller opts into `.swarm` mode explicitly. Default runtime swarm stays Single.
    /// `onToolWrite` is caller-supplied so tests can prove no action ran.
    func makeSwarmEngine(
        mode: SwarmMode,
        bindings: [SwarmRoleBinding],
        caps: SwarmCaps,
        onToolWrite: @escaping (SwarmEngine.ToolWrite) -> Bool
    ) -> SwarmEngine? {
        guard let ot = route.transport as? OfflineTransport else { return nil }
        return SwarmEngine(
            store: store,
            mode: mode,
            bindings: bindings,
            caps: caps,
            send: { [ot] ep, m, p, k, t in
                ot.swarmSend(ep, m, p, k, t)
            },
            onToolWrite: onToolWrite
        )
    }

    // MARK: - Generation (thread-safe)

    var currentGeneration: Int {
        genLock.lock()
        defer { genLock.unlock() }
        return generationCounter
    }

    /// Invalidate everything started with the previous generation. Returns the new value.
    @discardableResult
    func bumpGeneration() -> Int {
        genLock.lock()
        defer { genLock.unlock() }
        generationCounter += 1
        return generationCounter
    }

    /// Allocate a fresh generation for a new logical run.
    @discardableResult
    func startGeneration() -> Int {
        bumpGeneration()
    }

    // MARK: - Route

    /// Wraps RouteEngine. Honors `stop` and rejects stale generations.
    /// Never silently falls back to extra enabled profiles: the engine uses
    /// explicit main + explicit fallbacks only.
    /// Do not call `routeOnce` from inside a Transport.send: `runLock` is not recursive.
    ///
    /// live(store:): typed `.blocked`, engine never runs.
    /// offline(store:transport:): engine runs; transport-cancel after a send
    /// collapses the outcome to `.cancelled` (not a fake exhausted/ok).
    func routeOnce(prompt: String, generation: Int, stop: Bool) -> RouteOutcome {
        if stop { return .cancelled }
        // Unsupported / unauthorized route: typed blocked, not a process trap.
        if route.transport is LiveTransportStub {
            return .blocked(reason: "live transport not authorized")
        }
        genLock.lock()
        let expected = generationCounter
        genLock.unlock()
        if generation != expected { return .cancelled }

        runLock.lock()
        defer { runLock.unlock() }

        // Re-check after acquiring the run lock (another thread may have bumped).
        genLock.lock()
        let still = generationCounter
        genLock.unlock()
        if generation != still { return .cancelled }
        if stop { return .cancelled }

        let outcome = route.run(RouteRequest(prompt: prompt, generation: generation, stop: stop))

        // Post-send staleness: a transport may have bumped the runtime generation.
        genLock.lock()
        let after = generationCounter
        genLock.unlock()
        if generation != after { return .cancelled }

        // Post-response cancel from the offline transport: typed cancelled,
        // never rewritten into ok/exhausted. 401/403 already stopped inside run().
        if let ot = route.transport as? OfflineTransport, ot.isCancelled {
            return .cancelled
        }
        if let ot = injectedTransport as? OfflineTransport, ot.isCancelled {
            return .cancelled
        }
        return outcome
    }

    // MARK: - Swarm (analyze-only)

    /// Refuses unless the engine is in `.swarm` mode and `canSwarm()`.
    /// No production orchestration. One authorized action only after planner OK,
    /// and only if the underlying engine allows it.
    func swarmAnalyze(prompt: String, authorizedAction: String?) -> SwarmSynthesis {
        guard let swarm = swarm else {
            return SwarmSynthesis(blocked: "no swarm engine")
        }
        guard swarm.mode == .swarm else {
            return SwarmSynthesis(blocked: "mode=single")
        }
        guard swarm.canSwarm() else {
            return SwarmSynthesis(blocked: "need unique planner+reviewer")
        }
        return swarm.orchestrate(prompt: prompt, authorizedAction: authorizedAction)
    }

    // MARK: - Status

    /// Honest integration status when no runtime is wired. Do not turn this into a marketing line.
    static var integrationStatusText: String {
        "settings UI ready; routing unavailable (runtime not wired); swarm analyze-only; Agent! concurrent unsupported"
    }

    /// Single source of truth for the settings line.
    /// - nil runtime:            routing unavailable (runtime not wired)
    /// - live(store:):           live transport not authorized
    /// - offline(store:transport:): offline transport injected (no network)
    static func statusText(for runtime: SoloDiveRuntime?) -> String {
        runtime?.integrationStatus ?? integrationStatusText
    }

    var integrationStatus: String {
        let swarmPart: String
        if swarm == nil {
            swarmPart = "swarm analyze-only (no engine)"
        } else if swarm?.mode == .swarm, swarm?.canSwarm() == true {
            swarmPart = "swarm analyze-only"
        } else {
            swarmPart = "swarm analyze-only (Single default)"
        }
        let transportPart: String
        if route.transport is LiveTransportStub {
            transportPart = "live transport not authorized"
        } else if route.transport is OfflineTransport || injectedTransport is OfflineTransport {
            transportPart = "offline transport injected (no network)"
        } else {
            transportPart = "routing unavailable (runtime not wired)"
        }
        return [
            "settings UI ready",
            swarmPart,
            "Agent! concurrent unsupported",
            transportPart,
        ].joined(separator: "; ")
    }

    /// True only when an OfflineTransport is actually wired into `route`.
    var isOfflineWired: Bool {
        route.transport is OfflineTransport
    }

    /// Best-effort cancel of any cancellable transport plus swarm stop.
    /// Does not touch Agent! and does not write the store.
    func cancelAll() {
        (route.transport as? CancellableTransport)?.cancel()
        swarm?.cancel()
        bumpGeneration()
    }
}
