import Foundation

// Optional multi-model analyze-only orchestration.
// One coordinator. One authorized action executor. Branches do not click/send/spend/write.
// Ordered fallback is NOT swarm. Default is Single.
// Runtime Agent! concurrent orchestration is unsupported; this engine is for explicitly configured providers only.

enum SwarmMode: String, Equatable, Codable {
    case single
    case swarm
}

enum SwarmRole: String, Equatable, Codable, CaseIterable {
    case planner
    case reviewer
    case specialist
}

struct SwarmRoleBinding: Equatable, Codable {
    var role: SwarmRole
    var providerID: String
    var model: String
    var enabled: Bool
}

struct SwarmCaps: Equatable, Codable {
    var maxParallel: Int = 3
    var maxSteps: Int = 6
    var tokenCap: Int = 20_000
    var timeCapMs: Int = 30_000
    var costCap: Double = 0
    var maxParallelOverride: Int { max(1, min(8, maxParallel)) }
}

struct SwarmConfig: Equatable, Codable {
    var mode: SwarmMode = .single
    var bindings: [SwarmRoleBinding] = []
    var caps = SwarmCaps()
}

struct SwarmBranch: Equatable {
    var role: SwarmRole
    var providerID: String
    var model: String
    var status: SwarmBranchStatus = .pending
    var text: String = ""
    var error: String? = nil
    var tokens: Int = 0
    var durationMs: Int = 0
    var evidence: String = ""
    var stale: Bool = false
}

enum SwarmBranchStatus: String, Equatable {
    case pending, running, ok, failed, stale, cancelled
}

struct SwarmSynthesis: Equatable {
    var text: String = ""
    var contradictions: [String] = []
    var evidence: [String] = []
    var usedModels: [String] = []
    var presentCount: Int = 0
    var cancelled: Bool = false
    var blocked: String? = nil
    var stale: Bool = false
}

final class CancelToken {
    private let q = DispatchQueue(label: "swarm.cancel")
    private var flag = false
    func cancel() { q.sync { flag = true } }
    var isCancelled: Bool { q.sync { flag } }
}

struct SwarmWire {
    var code: Int
    var body: String
    var retryAfter: TimeInterval?
}

// Sanitize: never prompt, never key.
private func swarmSanitize(_ raw: String) -> String {
    var s = raw.replacingOccurrences(of: "\n", with: " ")
    if s.count > 80 { s = String(s.prefix(80)) + "…" }
    if s.lowercased().contains("bearer") || s.lowercased().contains("key") || s.lowercased().contains("prompt") {
        s = "redacted"
    }
    return s
}

final class SwarmEngine {
    struct Call: Equatable {
        var providerID: String
        var model: String
        var role: SwarmRole
        var promptHash: Int
    }
    struct ToolWrite: Equatable {
        var kind: String
        var target: String
        var branch: SwarmRole
    }

    var store: ProviderStore
    var mode: SwarmMode
    var bindings: [SwarmRoleBinding]
    var caps: SwarmCaps
    var send: (String, String, String, String?, CancelToken) -> SwarmWire
    var onToolWrite: (ToolWrite) -> Bool
    var generation = 0

    private(set) var branches: [SwarmBranch] = []
    private(set) var calls: [Call] = []
    private(set) var toolWrites: [ToolWrite] = []
    private(set) var tokens = 0
    private(set) var cost = 0.0
    private(set) var blockedReason: String? = nil
    private(set) var startedAt = Date.distantPast
    private let token = CancelToken()
    private let stateLock = NSLock()
    private var _cancelled = false

    /// Run-scoped cancel (e.g. 401/403 this orchestrate). Durable Stop is `token`.
    /// Locked so concurrent branches do not race a plain Bool.
    private(set) var cancelled: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _cancelled
        }
        set {
            stateLock.lock()
            defer { stateLock.unlock() }
            _cancelled = newValue
        }
    }

    /// Durable Stop: cancels in-flight and future orchestrate() calls on this engine.
    func cancel() { token.cancel() }

    init(store: ProviderStore,
         mode: SwarmMode = .single,
         bindings: [SwarmRoleBinding] = [],
         caps: SwarmCaps = SwarmCaps(),
         send: @escaping (String, String, String, String?, CancelToken) -> SwarmWire,
         onToolWrite: @escaping (ToolWrite) -> Bool = { _ in true }) {
        self.store = store
        self.mode = mode
        self.bindings = bindings
        self.caps = caps
        self.send = send
        self.onToolWrite = onToolWrite
    }

    static func defaultConfig(store: ProviderStore) -> SwarmConfig {
        SwarmConfig(mode: .single, bindings: [], caps: SwarmCaps())
    }

    /// Unique roles only. Explicit enabled providers. No auto-enable.
    static func bindingsFromStore(_ store: ProviderStore, specialist: Bool = false) -> [SwarmRoleBinding] {
        let enabled = store.store.profiles.filter { $0.enabled }
        var out: [SwarmRoleBinding] = []
        func bind(_ role: SwarmRole, _ index: Int) {
            guard index < enabled.count else { return }
            let p = enabled[index]
            guard let m = p.defaultModel ?? p.models.first, !m.isEmpty else { return }
            let b = SwarmRoleBinding(role: role, providerID: p.id, model: m, enabled: true)
            guard !out.contains(b) else { return }
            out.append(b)
        }
        bind(.planner, 0)
        bind(.reviewer, 1)
        if specialist { bind(.specialist, 2) }
        return out
    }

    func canSwarm() -> Bool {
        mode == .swarm
            && bindings.filter { $0.enabled }.count >= 2
            && Set(bindings.filter { $0.enabled }.map { $0.role }).count == bindings.filter { $0.enabled }.count
    }

    /// Analyze-only. No action before coordinator authorization (planner OK).
    /// Caps reserved before any send. Stop / stale / late / denied / exhausted fail closed.
    func orchestrate(prompt: String, authorizedAction: String? = nil) -> SwarmSynthesis {
        branches = []
        calls = []
        toolWrites = []
        tokens = 0
        cost = 0
        cancelled = false
        blockedReason = nil

        if mode != .swarm {
            blockedReason = "mode=single"
            return SwarmSynthesis(blocked: "mode=single")
        }
        if token.isCancelled {
            return SwarmSynthesis(cancelled: true, blocked: "stop-before-start")
        }
        let enabledBindings = bindings.filter { $0.enabled }
        // unique roles
        let roles = enabledBindings.map { $0.role }
        guard roles.count == Set(roles).count, enabledBindings.count >= 2, canSwarm() else {
            blockedReason = "need unique planner+reviewer"
            return SwarmSynthesis(blocked: "need unique planner+reviewer")
        }
        // consent + parsed https + exact approved endpoint+model for every binding
        for b in enabledBindings {
            guard let p = store.profile(b.providerID), p.enabled else {
                blockedReason = "provider missing"
                return SwarmSynthesis(blocked: "provider missing")
            }
            let why = EndpointPolicy.consent(p, hasKey: store.hasKey(b.providerID), costCap: caps.costCap)
            if let why {
                blockedReason = "consent \(b.role): \(why)"
                return SwarmSynthesis(blocked: blockedReason!)
            }
            guard store.isApproved(endpoint: p.endpoint, model: b.model) else {
                blockedReason = "not approved \(b.role) \(b.providerID)/\(b.model)"
                return SwarmSynthesis(blocked: blockedReason!)
            }
        }

        startedAt = Date()
        let deadline = startedAt.addingTimeInterval(Double(caps.timeCapMs) / 1000.0)
        let slice = String(prompt.prefix(2000))
        var ph = slice.hashValue
        if ph < 0 { ph = ph == Int.min ? Int.max : -ph }
        let promptHash = ph

        var out: [SwarmBranch] = []
        var evidence: [String] = []
        var used: [String] = []
        var contradictions: [String] = []
        var steps = 0
        var tokensUsed = 0
        var costUsed = 0.0
        var coordinatorOK = false
        var plannerText: String? = nil
        let lock = NSLock()

        /// Bounded send: a hanging send fails the branch stale instead of hanging group.wait().
        /// Caller holds no lock. Uses wall-clock wait; does not pump the main thread.
        /// Do not call orchestrate from main if `send` dispatches synchronous work to main.
        func timedSend(_ endpoint: String, _ model: String, _ prompt: String, _ key: String) -> SwarmWire {
            let timeout = Double(caps.timeCapMs) / 1000.0
            guard timeout > 0 else {
                return self.send(endpoint, model, prompt, key, self.token)
            }
            var result: SwarmWire?
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                result = self.send(endpoint, model, prompt, key, self.token)
            }
            DispatchQueue.global().async(execute: item)
            if item.wait(wallTimeout: .now() + timeout) == .success, let r = result {
                return r
            }
            item.cancel()
            return SwarmWire(code: 0, body: "send-timeout", retryAfter: nil)
        }

        /// One send with post-send cancel/deadline/caps. Caller holds no lock.
        func runBranch(_ b: SwarmRoleBinding) -> SwarmBranch {
            guard let p = store.profile(b.providerID) else {
                return SwarmBranch(role: b.role, providerID: b.providerID, model: b.model, status: .failed, error: "provider missing")
            }
            guard let key = store.secrets.get(account: store.keyAccount(b.providerID)) else {
                return SwarmBranch(role: b.role, providerID: b.providerID, model: b.model, status: .failed, error: "missing key")
            }
            let t0 = Date()
            let wire = timedSend(p.endpoint, b.model, slice, key)
            let dt = Int(Date().timeIntervalSince(t0) * 1000)
            let bodyTokens = max(1, slice.count / 4) + max(1, wire.body.count / 4)
            let bodyCost = 0.001 * Double(wire.body.count)
            var br = SwarmBranch(role: b.role, providerID: b.providerID, model: b.model, durationMs: dt)
            if token.isCancelled || cancelled {
                br.status = .stale
                br.stale = true
            } else if Date() > deadline {
                br.status = .stale
                br.stale = true
            } else {
                switch wire.code {
                case 200:
                    br.status = .ok
                    br.text = wire.body
                    br.evidence = swarmSanitize(String(wire.body.prefix(200)))
                case 0:
                    // timedSend timeout / cancelled work item: fail the branch stale.
                    br.status = .stale
                    br.stale = true
                    br.error = "send-timeout"
                case 401, 403:
                    br.status = .failed
                    br.error = "auth \(wire.code)"
                case 429, 503, 500...599:
                    br.status = .failed
                    br.error = swarmSanitize("HTTP \(wire.code)")
                default:
                    br.status = .failed
                    br.error = swarmSanitize("HTTP \(wire.code)")
                }
            }
            lock.lock()
            self.calls.append(Call(providerID: b.providerID, model: b.model, role: b.role, promptHash: promptHash))
            tokensUsed += bodyTokens
            costUsed += bodyCost
            self.tokens = tokensUsed
            self.cost = costUsed
            if br.status == .ok {
                used.append("\(b.providerID)/\(b.model)")
                evidence.append("\(b.role): \(br.evidence)")
                if b.role == .planner {
                    coordinatorOK = true
                    plannerText = br.text
                }
            }
            if wire.code == 401 || wire.code == 403 {
                self.cancelled = true
            }
            out.append(br)
            lock.unlock()
            return br
        }

        func reserveStep() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if steps >= caps.maxSteps { return false }
            if tokensUsed >= caps.tokenCap { return false }
            if caps.costCap > 0 && costUsed > caps.costCap { return false }
            steps += 1
            return true
        }

        // One coordinator: planner first. 401/403/Stop/deadline fails closed before any other send.
        guard let planner = enabledBindings.first(where: { $0.role == .planner }) else {
            blockedReason = "no planner"
            return SwarmSynthesis(blocked: "no planner")
        }
        if token.isCancelled {
            return SwarmSynthesis(cancelled: true, blocked: "stop-before-start")
        }
        if reserveStep() {
            _ = runBranch(planner)
        }
        if token.isCancelled || cancelled || Date() > deadline {
            branches = out
            var syn = SwarmSynthesis()
            syn.cancelled = true
            syn.stale = out.contains { $0.stale }
            syn.usedModels = used
            syn.evidence = evidence
            return syn
        }

        // Remaining branches bounded-concurrent. 429/5xx on planner does not block reviewers.
        let rest = enabledBindings.filter { $0.role != .planner }
        let toRun = Array(rest.prefix(caps.maxParallelOverride).prefix(max(0, caps.maxSteps - steps)))
        if !toRun.isEmpty {
            let group = DispatchGroup()
            let sem = DispatchSemaphore(value: max(1, caps.maxParallelOverride))
            for b in toRun {
                if token.isCancelled || cancelled { break }
                if Date() > deadline { break }
                if !reserveStep() { break }
                group.enter()
                sem.wait()
                // [weak self] requested by review. runBranch is a nested func and still
                // captures self strongly; group.wait() below keeps the engine alive for
                // the duration of the run. Do not replace group.wait() with a callback
                // without also making runBranch a method that takes weak self.
                DispatchQueue.global().async { [weak self] in
                    defer { sem.signal(); group.leave() }
                    // runBranch already holds the engine via the nested closure.
                    // The weak test still lets a released engine skip new work.
                    guard self != nil else { return }
                    _ = runBranch(b)
                }
            }
            group.wait()
        }

        // stale running branches
        for i in out.indices where out[i].status == .running {
            out[i].status = .stale
            out[i].stale = true
        }
        branches = out

        // contradictions among OK branches
        let oks = out.filter { $0.status == .ok }
        if oks.count >= 2 {
            for i in 1..<oks.count where oks[i].text != oks[0].text {
                contradictions.append("\(oks[0].role) vs \(oks[i].role)")
            }
        }

        var syn = SwarmSynthesis()
        syn.usedModels = used
        syn.evidence = evidence
        syn.contradictions = contradictions
        syn.cancelled = cancelled
        syn.stale = out.contains { $0.stale }
        if let blockedReason { syn.blocked = blockedReason; return syn }
        if cancelled { syn.cancelled = true; return syn }

        // No action before coordinator authorization.
        if let action = authorizedAction {
            guard coordinatorOK, !cancelled else {
                syn.blocked = "no coordinator auth for action"
                return syn
            }
            let tw = ToolWrite(kind: "authorized-action", target: action, branch: .planner)
            if !onToolWrite(tw) {
                syn.blocked = "duplicate-or-refused-action"
                return syn
            }
            toolWrites.append(tw)
        }

        syn.text = plannerText ?? oks.map { $0.text }.joined(separator: "\n---\n")
        if syn.text.isEmpty && !oks.isEmpty { syn.text = "no coordinator text" }
        if syn.text.isEmpty { syn.blocked = "no ok branches" }
        return syn
    }
}
