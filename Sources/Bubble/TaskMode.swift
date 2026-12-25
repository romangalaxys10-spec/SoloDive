import Foundation

// TaskMode — text-only offline task path. Default is .agent (existing Agent! workflow).
//
// Safety posture (do not weaken):
// - No URLSession. No data task. No live network. No key is logged.
// - No Agent! launch, no AX to Agent!, no pasteboard RUN tag, no fake progress bars.
// - Stop cancels the in-flight text-only work; a late callback is dropped by
//   generation + runID at the Bubble layer and by the cancelled flag here.
// - Swarm stays advisory: analyze-only, default Single, zero tool writes.
//   One executor = the planner text only. authorizedAction is nil.
// - A missing/corrupt mode file decodes as .agent. Text-only is opt-in.
// - Provider routing is a second explicit opt-in (RouteWire, default OFF).
//   nil store + RouteWire off, or no enabled profile, or no selected
//   main/fallback chain → local fake "text-only ok".
// - A readiness-ready store → SoloDiveRuntime.offline + OfflineTransport
//   (scripted, still no network). Consent is enforced by ProviderReadiness
//   before any send and again by RouteEngine. missingConsent / missingBudgetCap /
//   missingKey / offline / blocked → no send (typed blocked, not a fake ok).
// - Selected-but-revoked (disable / drop key / drop approval / drop cap on a
//   non-plan pair) is a no-send, not a fake ok.
// - Live HTTPS is never wired from this file.

enum TaskRouteMode: String, Codable, Equatable {
    case agent
    case textOnly
}

enum TaskPathDecision: Equatable {
    case agentLaunch
    case textOnlyOffline
    case held
    case fixture
}

/// Pure routing decision. submitText still returns early on held/fixture
/// before this is consulted; both are listed so tests pin the full gate.
func decideTaskPath(mode: TaskRouteMode, agentHeld: Bool, fixtureBuild: Bool) -> TaskPathDecision {
    if fixtureBuild { return .fixture }
    if agentHeld { return .held }
    if mode == .textOnly { return .textOnlyOffline }
    return .agentLaunch
}

/// Text-only tasks need no desktop executor authority, but still require
/// a clear local single-flight gate and explicit per-run provider consent.
enum TextTaskPreflight {
    static func permits(mode: TaskRouteMode, gate: RunGate, upstream: UpstreamAvailability) -> Bool {
        guard gate.canSubmit() else { return false }
        // Never automatically cold-launch Agent!; persisted AutoPilot can resume.
        return mode == .textOnly || upstream == .idle
    }
}

/// Small durable toggle. Default .agent. Missing/corrupt/hostile file is .agent.
enum TaskRouteStore {
    private struct Payload: Codable {
        var mode: TaskRouteMode = .agent
    }

    static func url() -> URL {
        agentTestDir().appendingPathComponent(".cache/task-route-mode.json")
    }

    static func load() -> TaskRouteMode {
        guard let data = try? Data(contentsOf: url()),
              let p = try? JSONDecoder().decode(Payload.self, from: data) else {
            return .agent
        }
        return p.mode
    }

    static func save(_ mode: TaskRouteMode) {
        guard let data = try? JSONEncoder().encode(Payload(mode: mode)) else { return }
        let u = url()
        try? FileManager.default.createDirectory(
            at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: u, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: u.path)
    }
}

struct TextOnlyOutcome: Equatable {
    var ok: Bool = false
    var text: String = ""
    var cancelled: Bool = false
    var blocked: String? = nil
    var usedModels: [String] = []
    var toolWriteCount: Int = 0
    /// "fake" | "offline" | "swarm" | "cancelled"
    var route: String = ""
    var routeNote: String? = nil
    // Local worker stopped, but in-flight provider request may have been
    // processed/charged. Never claim upstream cancellation from local exit.
    var remoteOutcomeUncertain: Bool = false
}

/// One text-only run engine. Create a fresh instance per Bubble run so Stop
/// cannot be un-cancelled by a subsequent begin. No Agent!, no AX, no network.
final class TextOnlyTaskEngine {
    static let okText = "text-only ok"

    /// Advisory only. Default Single. When .swarm, orchestrate is analyze-only.
    var swarmMode: SwarmMode = .single
    /// One executor. maxParallel is pinned to 1. Cost cap 0 = plan-hosts only.
    var swarmCaps = SwarmCaps(
        maxParallel: 1, maxSteps: 6, tokenCap: 20_000, timeCapMs: 30_000, costCap: 0)
    /// Optional. nil → RouteWire production path (opt-in default OFF → fake).
    /// Injected non-nil store is itself an opt-in to the offline router.
    var store: ProviderStore?
    var transport: OfflineTransport?
    /// Reserved before any offline send. costCap=0 does not block plan hosts.
    var budget = OfflineBudget()
    /// Short delay so the pill "working" state is real. Not a progress bar.
    var fakeDelaySeconds: TimeInterval = 0.15

    private let lock = NSLock()
    private var _cancelled = false
    private var _refusedWrites = 0
    private var runtime: SoloDiveRuntime?
    private var authorizedProviderRun: AuthorizedProviderRun?

    /// Set only after the foreground one-task consent UI accepts. Same entry
    /// used by isolated URLProtocol tests. Never persists authorization.
    func attachAuthorized(_ run: AuthorizedProviderRun) {
        lock.lock()
        authorizedProviderRun = run
        let stopped = _cancelled
        lock.unlock()
        if stopped { run.cancel() }
    }

    static func resultID(runID: String) -> String {
        "textonly-\(runID)"
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _cancelled
    }

    var providerRequestAttempted: Bool {
        lock.lock(); let authorized = authorizedProviderRun; lock.unlock()
        return authorized?.providerRequestAttempted ?? false
    }

    var refusedWriteCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _refusedWrites
    }

    func cancel() {
        lock.lock()
        _cancelled = true
        let authorized = authorizedProviderRun
        lock.unlock()
        authorized?.cancel()
        transport?.cancel()
        runtime?.cancelAll()
    }

    /// Reuse this engine for a new logical run. Prefer a fresh instance.
    func beginRun() {
        lock.lock()
        _cancelled = false
        lock.unlock()
        transport?.resetRun()
    }

    /// True only when at least one enabled profile also has a key. Approval is
    /// still RouteEngine + ProviderReadiness's job; this is not the send gate.
    static func hasRoutableProfile(_ store: ProviderStore) -> Bool {
        store.store.profiles.contains { p in
            p.enabled && store.hasKey(p.id)
        }
    }

    /// Attach a RouteWire wiring (menu / runTextOnly integrator input).
    /// Does not send. Does not enable live HTTPS.
    func attach(_ w: RouteWire.Wiring) {
        store = w.store
        transport = w.transport
        budget = w.runtime.budget
    }

    /// Resolve this run's offline wiring.
    /// Injected `store` is an explicit opt-in (tests / integrator).
    /// nil store → RouteWire production path (disk opt-in, default OFF).
    func resolveWiring() -> RouteWire.Wiring? {
        if let s = store {
            return RouteWire.textOnlyRuntime(
                store: s,
                transport: transport,
                budget: budget,
                optedIn: true)
        }
        return RouteWire.textOnlyRuntime(transport: transport, budget: budget)
    }

    /// Synchronous run. Callers hop off main; they hop back and check
    /// uiGeneration + activeRunID before presenting.
    func runOnce(prompt: String) -> TextOnlyOutcome {
        if isCancelled {
            return TextOnlyOutcome(cancelled: true, route: "cancelled")
        }
        lock.lock()
        let authorized = authorizedProviderRun
        lock.unlock()
        if let authorized { return authorized.runOnce(prompt: prompt) }
        #if !AGENT_TEST && !AGENT_FIXTURE
        return TextOnlyOutcome(blocked: "No live text request authorized.", route: "authorized-provider")
        #else
        guard let w = resolveWiring() else {
            // Default: fake. Also covers RouteWire off, empty store,
            // enabled-but-never-selected, and missing store.
            return runFake(prompt: prompt)
        }
        // Bind the wired transport so Stop / obtainTransport / defaultOK
        // hit the same OfflineTransport the runtime will use.
        if transport == nil {
            transport = w.transport
        }
        w.transport.defaultOK = Self.okText
        // ProviderReadiness gate: missingConsent / missingBudgetCap / missingKey
        // / offline / blocked, or a selected chain that is fully disabled,
        // never reaches the transport.
        if !w.canRoute {
            return TextOnlyOutcome(blocked: w.blockedWhy ?? "not ready", route: "offline")
        }
        if swarmMode == .swarm {
            let out = runSwarmAdvisory(prompt: prompt, store: w.store, runtime: w.runtime)
            if out.cancelled || out.ok {
                return out
            }
            // Advisory swarm blocked (roles/consent) falls through to single.
        }
        return runOfflineSingle(prompt: prompt, store: w.store, runtime: w.runtime)
        #endif
    }

    // MARK: - Fake (no store / no routable profile)

    private func runFake(prompt: String) -> TextOnlyOutcome {
        _ = prompt  // never logged, never sent anywhere
        if fakeDelaySeconds > 0 {
            let deadline = Date().addingTimeInterval(fakeDelaySeconds)
            while Date() < deadline {
                if isCancelled {
                    return TextOnlyOutcome(cancelled: true, route: "cancelled")
                }
                Thread.sleep(forTimeInterval: min(0.02, max(0.001, deadline.timeIntervalSinceNow)))
            }
        }
        if isCancelled {
            return TextOnlyOutcome(cancelled: true, route: "cancelled")
        }
        return TextOnlyOutcome(ok: true, text: Self.okText, route: "fake")
    }

    // MARK: - Offline router (RouteEngine + OfflineTransport; still no network)

    private func obtainTransport() -> OfflineTransport {
        if let t = transport { return t }
        let t = OfflineTransport()
        transport = t
        return t
    }

    private func runOfflineSingle(
        prompt: String,
        store: ProviderStore,
        runtime prebuilt: SoloDiveRuntime? = nil
    ) -> TextOnlyOutcome {
        let ot = obtainTransport()
        ot.defaultOK = Self.okText
        let rt = prebuilt ?? SoloDiveRuntime.offline(store: store, transport: ot, budget: budget)
        lock.lock(); runtime = rt; lock.unlock()
        if isCancelled {
            return TextOnlyOutcome(cancelled: true, route: "cancelled")
        }
        let gen = rt.startGeneration()
        let outcome = rt.routeOnce(prompt: prompt, generation: gen, stop: false)
        switch outcome {
        case .ok(let pid, let model, let text):
            return TextOnlyOutcome(
                ok: true, text: text, usedModels: ["\(pid)/\(model)"], route: "offline")
        case .cancelled:
            return TextOnlyOutcome(cancelled: true, route: "offline")
        case .blocked(let r):
            return TextOnlyOutcome(blocked: r, route: "offline")
        case .exhausted(let e):
            return TextOnlyOutcome(blocked: e, route: "offline")
        case .authStop(let pid, let code):
            return TextOnlyOutcome(blocked: "auth \(code) \(pid)", route: "offline")
        case .skipped(let r):
            return TextOnlyOutcome(blocked: r, route: "offline")
        }
    }

    // MARK: - Swarm advisory (analyze-only, no tool write)

    private func runSwarmAdvisory(
        prompt: String,
        store: ProviderStore,
        runtime prebuilt: SoloDiveRuntime? = nil
    ) -> TextOnlyOutcome {
        let ot = obtainTransport()
        ot.defaultOK = Self.okText
        let rt = prebuilt ?? SoloDiveRuntime.offline(store: store, transport: ot, budget: budget)
        lock.lock(); runtime = rt; lock.unlock()
        guard let engine = rt.makeSwarmEngine(
            mode: .swarm,
            bindings: SwarmEngine.bindingsFromStore(store),
            caps: swarmCaps,
            onToolWrite: { [weak self] _ in
                // Analyze-only. Zero tool writes. Planner text is the only executor.
                self?.noteRefusedWrite()
                return false
            }
        ) else {
            return TextOnlyOutcome(blocked: "offline transport required for swarm", route: "swarm")
        }
        if isCancelled {
            return TextOnlyOutcome(cancelled: true, route: "cancelled")
        }
        // authorizedAction: nil → no tool write is attempted.
        // One executor = the planner text only.
        let syn = engine.orchestrate(prompt: prompt, authorizedAction: nil)
        let refused = refusedWriteCount
        if syn.cancelled {
            return TextOnlyOutcome(cancelled: true, toolWriteCount: refused, route: "swarm")
        }
        if let b = syn.blocked {
            return TextOnlyOutcome(blocked: b, toolWriteCount: refused, route: "swarm")
        }
        if syn.text.isEmpty {
            return TextOnlyOutcome(
                blocked: "no planner text", usedModels: syn.usedModels,
                toolWriteCount: refused, route: "swarm")
        }
        return TextOnlyOutcome(
            ok: true, text: syn.text, usedModels: syn.usedModels,
            toolWriteCount: refused, route: "swarm")
    }

    private func noteRefusedWrite() {
        lock.lock()
        _refusedWrites += 1
        lock.unlock()
    }
}

#if AGENT_TEST
// Staged-main tests. Declarations only in this file; top-level code lives in
// the build-dir main.swift that calls runTaskPathTests(). Not compiled into
// the production binary.

func runTaskPathTests() -> Int32 {
    var passes = 0
    var failures: [String] = []
    func check(_ name: String, _ cond: Bool, _ extra: String = "") {
        if cond {
            passes += 1
            print("PASS \(name) \(extra)")
        } else {
            failures.append(name)
            print("FAIL \(name) \(extra)")
        }
    }

    let root = "/tmp/taskpath-test-\(UUID().uuidString)"
    try? FileManager.default.createDirectory(
        atPath: root + "/.cache", withIntermediateDirectories: true)
    setenv("AGENT_TEST_DIR", root, 1)

    // --- default mode is agent ---
    check("default-agent", TaskRouteMode.agent == .agent)
    check("default-raw", TaskRouteMode.agent.rawValue == "agent")
    check("textonly-raw", TaskRouteMode.textOnly.rawValue == "textOnly")

    // TaskRouteStore missing file → .agent
    check("store-missing-agent", TaskRouteStore.load() == .agent)

    // round-trip
    TaskRouteStore.save(.textOnly)
    check("store-roundtrip-textonly", TaskRouteStore.load() == .textOnly)
    TaskRouteStore.save(.agent)
    check("store-roundtrip-agent", TaskRouteStore.load() == .agent)

    // corrupt / hostile → .agent, never silent textOnly
    try? "not json".write(toFile: TaskRouteStore.url().path, atomically: true, encoding: .utf8)
    check("store-corrupt-agent", TaskRouteStore.load() == .agent)
    try? #"{"mode":"bogus"}"#.write(toFile: TaskRouteStore.url().path, atomically: true, encoding: .utf8)
    check("store-hostile-agent", TaskRouteStore.load() == .agent)

    // --- decideTaskPath ---
    check("decide-default-agent", decideTaskPath(mode: .agent, agentHeld: false, fixtureBuild: false) == .agentLaunch)
    check("decide-textonly", decideTaskPath(mode: .textOnly, agentHeld: false, fixtureBuild: false) == .textOnlyOffline)
    check("decide-held", decideTaskPath(mode: .textOnly, agentHeld: true, fixtureBuild: false) == .held)
    check("decide-fixture", decideTaskPath(mode: .textOnly, agentHeld: false, fixtureBuild: true) == .fixture)
    check("decide-held-beats-textonly", decideTaskPath(mode: .textOnly, agentHeld: true, fixtureBuild: false) != .textOnlyOffline)

    // --- fake send: deterministic text-only ok ---
    let e1 = TextOnlyTaskEngine()
    e1.fakeDelaySeconds = 0
    check("engine-default-swarm-single", e1.swarmMode == .single)
    let o1 = e1.runOnce(prompt: "hello")
    check("fake-ok", o1.ok && o1.text == TextOnlyTaskEngine.okText, "route=\(o1.route)")
    check("fake-not-cancelled", !o1.cancelled)
    check("fake-no-block", o1.blocked == nil)
    check("fake-no-tools", o1.toolWriteCount == 0)
    check("fake-no-agent-dispatch", o1.route == "fake")

    // cancel before run
    let e2 = TextOnlyTaskEngine()
    e2.cancel()
    let o2 = e2.runOnce(prompt: "x")
    check("cancel-before-run", o2.cancelled && !o2.ok, "route=\(o2.route)")
    check("cancel-no-ok-text", o2.text != TextOnlyTaskEngine.okText)

    // cancel during fake delay suppresses the late ok
    let e3 = TextOnlyTaskEngine()
    e3.fakeDelaySeconds = 0.5
    var o3: TextOnlyOutcome?
    let sem3 = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        o3 = e3.runOnce(prompt: "slow")
        sem3.signal()
    }
    Thread.sleep(forTimeInterval: 0.12)
    e3.cancel()
    sem3.wait()
    check("cancel-during-delay", o3?.cancelled == true, "ok=\(String(describing: o3?.ok)) text=\(String(describing: o3?.text))")
    check("cancel-suppresses-late-ok", o3?.text != TextOnlyTaskEngine.okText)
    check("cancel-no-partial-ok", o3?.ok != true)

    // beginRun un-cancels (fresh logical run on a reused engine)
    e3.beginRun()
    e3.fakeDelaySeconds = 0
    let o3b = e3.runOnce(prompt: "again")
    check("beginrun-new-run-ok", o3b.ok && o3b.text == TextOnlyTaskEngine.okText)

    // --- resultID + 120 duplicate consumes + replay refused ---
    check("resultid-format", TextOnlyTaskEngine.resultID(runID: "abc") == "textonly-abc")
    let ledger = TerminalResultLedger(url: URL(fileURLWithPath: root + "/.cache/ledger.json"))
    let rid = TextOnlyTaskEngine.resultID(runID: "run-1")
    var presents = 0
    for _ in 0..<120 {
        if ledger.consume(rid) { presents += 1 }
    }
    check("120-dup-one-present", presents == 1, "presents=\(presents)")
    check("120-dup-replay-refused", ledger.consume(rid) == false)
    // a different run with identical text has a different resultID and may present
    check("second-run-new-id", ledger.consume(TextOnlyTaskEngine.resultID(runID: "run-2")) == true)
    // old resultID replay is refused
    _ = ledger.consume("textonly-old-run")
    check("replay-old-resultid-refused", ledger.consume("textonly-old-run") == false)

    // --- pill: startRun → working; terminal → card; no stale; no dup ---
    var vm = CompletionVM.initial(held: false)
    reducePresentation(&vm, .startRun(id: "r1", prompt: "hello"))
    check("startrun-working", vm.stage == .working && vm.showCard == false && vm.armedRunID == "r1")
    reducePresentation(&vm, .terminal(id: "r1", title: "SoloDive · Text-only reply", summary: TextOnlyTaskEngine.okText))
    check("terminal-one-present", vm.presentCount == 1 && vm.showCard == true && vm.stage == .answering)
    check("terminal-summary", vm.summary == TextOnlyTaskEngine.okText)
    for _ in 0..<120 {
        reducePresentation(&vm, .terminal(id: "r1", title: "t", summary: TextOnlyTaskEngine.okText))
    }
    check("120-reduce-dup", vm.presentCount == 1, "presentCount=\(vm.presentCount) lastReject=\(vm.lastReject ?? "nil")")
    check("reduce-dup-reject", vm.lastReject == "duplicate")

    // stale: different run id is not-armed
    var vmStale = CompletionVM.initial(held: false)
    reducePresentation(&vmStale, .startRun(id: "rA", prompt: "p"))
    reducePresentation(&vmStale, .terminal(id: "rB", title: "t", summary: "x"))
    check("stale-not-armed", vmStale.presentCount == 0 && vmStale.lastReject == "not-armed")

    // Stop: cancel clears arm; late terminal is refused
    var vmStop = CompletionVM.initial(held: false)
    reducePresentation(&vmStop, .startRun(id: "r2", prompt: "p"))
    reducePresentation(&vmStop, .cancel)
    reducePresentation(&vmStop, .terminal(id: "r2", title: "t", summary: TextOnlyTaskEngine.okText))
    check("stop-late-refused", vmStop.presentCount == 0 && vmStop.lastReject == "not-armed")
    check("stop-stage-interrupted", vmStop.stage == .interrupted && vmStop.showCard == false)

    // held never presents
    var vmHeld = CompletionVM.initial(held: true)
    reducePresentation(&vmHeld, .startRun(id: "r3", prompt: "p"))
    check("held-startrun-reject", vmHeld.lastReject == "held" && vmHeld.showCard == false)
    reducePresentation(&vmHeld, .terminal(id: "r3", title: "t", summary: "x"))
    check("held-terminal-reject", vmHeld.presentCount == 0 && vmHeld.lastReject == "held")

    // --- agent mode still uses correlator classify (existing AgentTest ideas) ---
    let ident = RunIdentity.make(runID: "00000000-0000-4000-8000-000000000001")
    let corr = TerminalCorrelator(
        identity: ident, knownIDs: ["old-1"], startLastID: "old-1", startHadSummary: true)
    func mkEntry(_ id: String, _ prompt: String, _ summary: String?, isSum: Bool = false) -> AgentTaskEntry {
        AgentTaskEntry(id: id, isSummary: isSum, prompt: prompt, summary: summary)
    }
    if case .present(let eid, let sum, _) = corr.classify([
        mkEntry("old-1", "old", "old"),
        mkEntry("new-1", "\(ident.tag) q", "agent answer"),
    ]) {
        check("agent-correlator-match", eid == "new-1" && sum == "agent answer")
    } else {
        check("agent-correlator-match", false)
    }
    if case .reject(let r) = corr.classify([mkEntry("old-1", "\(ident.tag) old", "old")]) {
        check("agent-correlator-stale", r == "stale-id")
    } else {
        check("agent-correlator-stale", false)
    }
    if case .reject(let r) = corr.classify([mkEntry("p", "\(ident.tag) q", nil)]) {
        check("agent-correlator-no-summary", r == "no-producer-tag")
    } else {
        check("agent-correlator-no-summary", false)
    }
    check("agent-decide-still-launch", decideTaskPath(mode: .agent, agentHeld: false, fixtureBuild: false) == .agentLaunch)

    // --- offline router via SoloDiveRuntime.offline + OfflineTransport ---
    func mkProfile(id: String, name: String, endpoint: String, model: String) -> ProviderProfile {
        ProviderProfile(
            id: id, name: name, enabled: true,
            endpoint: endpoint, models: [model], defaultModel: model,
            paidOptIn: id == "agnes", externalOptIn: id == "agnes",
            keyService: "provider.\(id)", needsKey: false,
            lastError: nil, lastFallbackReason: nil, activeRoute: nil)
    }
    let pairRoot = root + "/pair"
    try? FileManager.default.createDirectory(atPath: pairRoot, withIntermediateDirectories: true)
    let store = ProviderStore(
        url: URL(fileURLWithPath: pairRoot + "/providers.v1.json"),
        secrets: MockSecretStore(),
        home: URL(fileURLWithPath: pairRoot))
    store.upsert(mkProfile(id: "zai", name: "Z.ai fake", endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash"))
    store.upsert(mkProfile(id: "agnes", name: "Agnes fake", endpoint: "https://apihub.agnes-ai.com/v1", model: "agnes-3.0-flash"))
    _ = store.setKey("fake-zai-key-DO-NOT-LOG", for: "zai")
    _ = store.setKey("fake-agnes-key-DO-NOT-LOG", for: "agnes")
    store.setMain(providerID: "zai", model: "glm-5.3-flash")
    store.setFallbacks([
        RoutePair(providerID: "zai", model: "glm-5.3-flash"),
        RoutePair(providerID: "agnes", model: "agnes-3.0-flash"),
    ])
    store.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", costPerCall: 0)
    store.approve(endpoint: "https://apihub.agnes-ai.com/v1", model: "agnes-3.0-flash", costPerCall: 0.01)
    check("has-routable", TextOnlyTaskEngine.hasRoutableProfile(store))

    let eOff = TextOnlyTaskEngine()
    eOff.fakeDelaySeconds = 0
    eOff.store = store
    let otOff = OfflineTransport()
    otOff.script("glm-5.3-flash", MockResponse(code: 200, body: TextOnlyTaskEngine.okText, retryAfter: nil))
    eOff.transport = otOff
    let oOff = eOff.runOnce(prompt: "offline hello")
    check("offline-ok", oOff.ok && oOff.text == TextOnlyTaskEngine.okText, "route=\(oOff.route) used=\(oOff.usedModels)")
    check("offline-route-tag", oOff.route == "offline")
    check("offline-one-send", otOff.calls.count == 1, "calls=\(otOff.calls.count)")
    check("offline-no-tools", oOff.toolWriteCount == 0)
    check("offline-not-live-stub", String(describing: type(of: otOff)).contains("OfflineTransport"))

    // unapproved destination is a typed block, not a fake ok
    let rogueRoot = root + "/rogue"
    try? FileManager.default.createDirectory(atPath: rogueRoot, withIntermediateDirectories: true)
    let rogueStore = ProviderStore(
        url: URL(fileURLWithPath: rogueRoot + "/providers.v1.json"),
        secrets: MockSecretStore(),
        home: URL(fileURLWithPath: rogueRoot))
    rogueStore.upsert(mkProfile(id: "evil", name: "evil", endpoint: "https://evil.example.com/v1", model: "rogue"))
    _ = rogueStore.setKey("k", for: "evil")
    rogueStore.setMain(providerID: "evil", model: "rogue")
    let eRogue = TextOnlyTaskEngine()
    eRogue.store = rogueStore
    eRogue.fakeDelaySeconds = 0
    let oRogue = eRogue.runOnce(prompt: "x")
    check("offline-unapproved-blocked", !oRogue.ok && oRogue.blocked != nil, "blocked=\(oRogue.blocked ?? "nil")")
    check("offline-unapproved-not-fake-ok", oRogue.text != TextOnlyTaskEngine.okText)

    // enabled but no key → fake path (not a blocked card, not a spend)
    let nokeyRoot = root + "/nokey"
    try? FileManager.default.createDirectory(atPath: nokeyRoot, withIntermediateDirectories: true)
    let nokeyStore = ProviderStore(
        url: URL(fileURLWithPath: nokeyRoot + "/providers.v1.json"),
        secrets: MockSecretStore(),
        home: URL(fileURLWithPath: nokeyRoot))
    nokeyStore.upsert(mkProfile(id: "zai", name: "z", endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash"))
    check("no-key-not-routable", !TextOnlyTaskEngine.hasRoutableProfile(nokeyStore))
    let eNokey = TextOnlyTaskEngine()
    eNokey.store = nokeyStore
    eNokey.fakeDelaySeconds = 0
    let oNokey = eNokey.runOnce(prompt: "x")
    check("nokey-falls-to-fake", oNokey.ok && oNokey.route == "fake" && oNokey.text == TextOnlyTaskEngine.okText)

    // --- swarm advisory: no tool write, planner text is the executor ---
    let eSwarm = TextOnlyTaskEngine()
    eSwarm.budget=OfflineBudget(maxSteps:6,tokenCap:20_000,costCap:1,timeCapMs:5000)
    eSwarm.swarmCaps.costCap=1
    eSwarm.store = store
    eSwarm.swarmMode = .swarm
    eSwarm.fakeDelaySeconds = 0
    let otSwarm = OfflineTransport()
    otSwarm.script("glm-5.3-flash", MockResponse(code: 200, body: "planner-text-only-executor", retryAfter: nil))
    otSwarm.script("agnes-3.0-flash", MockResponse(code: 200, body: "reviewer-noise", retryAfter: nil))
    eSwarm.transport = otSwarm
    let oSwarm = eSwarm.runOnce(prompt: "analyze this")
    check("swarm-ok-planner-text", oSwarm.ok && oSwarm.text == "planner-text-only-executor", "text=\(oSwarm.text) route=\(oSwarm.route)")
    check("swarm-no-tool-write", oSwarm.toolWriteCount == 0 && eSwarm.refusedWriteCount == 0, "refused=\(eSwarm.refusedWriteCount)")
    check("swarm-two-models", oSwarm.usedModels.count == 2, "used=\(oSwarm.usedModels)")
    check("swarm-route-tag", oSwarm.route == "swarm")

    // swarm Single default never orchestrates
    let eSingle = TextOnlyTaskEngine()
    eSingle.store = store
    eSingle.fakeDelaySeconds = 0
    let otSingle = OfflineTransport()
    otSingle.script("glm-5.3-flash", MockResponse(code: 200, body: TextOnlyTaskEngine.okText, retryAfter: nil))
    eSingle.transport = otSingle
    let oSingle = eSingle.runOnce(prompt: "single")
    check("default-single-not-swarm", oSingle.route != "swarm")
    check("default-single-ok", oSingle.ok)

    // swarm with no routable store → fake, still no tool write
    let eSwarmFake = TextOnlyTaskEngine()
    eSwarmFake.swarmMode = .swarm
    eSwarmFake.fakeDelaySeconds = 0
    let oSwarmFake = eSwarmFake.runOnce(prompt: "x")
    check("swarm-nostore-fake", oSwarmFake.ok && oSwarmFake.route == "fake")
    check("swarm-nostore-no-tools", oSwarmFake.toolWriteCount == 0)

    // offline cancel: transport cancel collapses to cancelled, not fake ok
    let eOffCancel = TextOnlyTaskEngine()
    eOffCancel.store = store
    let otC = OfflineTransport()
    otC.script("glm-5.3-flash", MockResponse(code: 200, body: TextOnlyTaskEngine.okText, retryAfter: nil))
    eOffCancel.transport = otC
    otC.cancel()
    let oOffCancel = eOffCancel.runOnce(prompt: "x")
    check("offline-cancel-typed", oOffCancel.cancelled && !oOffCancel.ok, "route=\(oOffCancel.route) text=\(oOffCancel.text)")

    // keys never appear in the store JSON
    let jsonData = (try? Data(contentsOf: URL(fileURLWithPath: pairRoot + "/providers.v1.json"))) ?? Data()
    let jsonStr = String(data: jsonData, encoding: .utf8) ?? ""
    check("json-no-zai-key", !jsonStr.contains("fake-zai-key-DO-NOT-LOG"))
    check("json-no-agnes-key", !jsonStr.contains("fake-agnes-key-DO-NOT-LOG"))

    print("====")
    print("PASS=\(passes) FAIL=\(failures.count) \(failures)")
    print("WORKER=LANE-TASKPATH")
    return failures.isEmpty ? 0 : 1
}
#endif
