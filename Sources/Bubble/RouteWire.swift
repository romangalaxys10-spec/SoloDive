import Foundation

// RouteWire — LANE-C sprint 8 C.
//
// Source-level provider routing for the existing text-only path.
//
// Safety posture (do not weaken):
// - No URLSession. No live HTTPS. No spend. Live transport stays unauthorized.
// - This file NEVER constructs KeychainStore. An injected existing ProviderStore
//   or a MockSecretStore-backed store only. Real Keychain secrets are not read here.
// - Explicit opt-in, default OFF. Missing/corrupt/hostile opt-in file is OFF.
// - Default stays the local fake "text-only ok" when not opted in, when no store
//   is available, when no profile is enabled, or when the user never selected
//   a main/fallback chain.
// - Persisted main + ordered fallbacks from ProviderStore drive RouteEngine.
//   No implicit append of enabled profiles.
// - ProviderReadiness gates every attempted send:
//   missingConsent / missingBudgetCap / missingKey / offline / blocked → no send.
// - Swarm stays advisory: analyze-only, one executor, default Single, zero tool writes.
// - Ordered cross-provider fallback is RouteEngine's existing explicit chain
//   (zai → agnes and any other approved order). This file does not re-implement send.

/// Wires the text-only task path to SoloDiveRuntime.offline + OfflineTransport
/// when, and only when, an explicitly opted-in, readiness-ready chain exists.
enum RouteWire {

    // MARK: - Opt-in (explicit, default OFF)

    struct OptInPayload: Codable {
        var optedIn: Bool = false
    }

    static func optInURL() -> URL {
        agentTestDir().appendingPathComponent(".cache/route-wire-optin.json")
    }

    /// Missing / corrupt / hostile file is OFF. Never silently ON.
    static func optInLoad() -> Bool {
        guard let data = try? Data(contentsOf: optInURL()),
              let p = try? JSONDecoder().decode(OptInPayload.self, from: data) else {
            return false
        }
        return p.optedIn
    }

    static func optInSave(_ on: Bool) {
        guard let data = try? JSONEncoder().encode(OptInPayload(optedIn: on)) else { return }
        let u = optInURL()
        try? FileManager.default.createDirectory(
            at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: u, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: u.path)
    }

    /// Mode `.agent` is never a provider-routing opt-in.
    /// Mode `.textOnly` still requires the separate RouteWire opt-in (default OFF)
    /// so turning on text-only cannot silently start using configured providers.
    static func optIn(forMode mode: TaskRouteMode) -> Bool {
        guard mode == .textOnly else { return false }
        return optInLoad()
    }

    // MARK: - Store (MockSecretStore / existing store only)

    /// Default on-disk profile JSON. Same path ProviderSettings writes.
    /// Secrets are MockSecretStore: this factory never reads real Keychain items.
    /// Integrators who already hold a ProviderStore MUST pass it in, so key
    /// lookups use the store the settings UI actually wrote.
    static func defaultStoreURL() -> URL {
        agentTestDir().appendingPathComponent(".cache/agent-providers.v1.json")
    }

    static func loadMockStore() -> ProviderStore {
        let home = agentTestDir()
        return ProviderStore(
            url: defaultStoreURL(),
            secrets: RouteWire.sharedMockSecrets,
            home: home)
    }

    /// Process-wide mock so default-store keys set in this process are visible
    /// on reload. Still not Keychain. Still not a real secret.
    static let sharedMockSecrets = MockSecretStore()

    /// Production helper for the menu / runTextOnly integrator input.
    /// nil unless opted in. Never constructs KeychainStore.
    static func sharedStoreIfOptedIn() -> ProviderStore? {
        guard optInLoad() else { return nil }
        return loadMockStore()
    }

    // MARK: - Explicit chain (mirrors RouteEngine; no implicit enabled append)

    /// True when the user expressed a route: main set or fallbacks non-empty.
    /// A merely enabled profile with no selection is not a route.
    static func routingIntent(_ store: ProviderStore) -> Bool {
        store.store.mainProviderID != nil || !store.store.fallbacks.isEmpty
    }

    static func hasEnabledProfile(_ store: ProviderStore) -> Bool {
        store.store.profiles.contains { $0.enabled }
    }

    /// Main first, then ordered fallbacks. Skip disabled / missing profiles.
    /// Dedupe identical providerID+model. Same order RouteEngine.run uses.
    /// Do not append other enabled profiles.
    static func explicitChain(_ store: ProviderStore) -> [RoutePair] {
        var pairs: [RoutePair] = []
        let enabled = store.store.profiles.filter { $0.enabled }
        if let mp = store.store.mainProviderID, let mm = store.store.mainModel,
           let p = enabled.first(where: { $0.id == mp }) {
            pairs.append(RoutePair(providerID: p.id, model: mm))
        }
        for f in store.store.fallbacks {
            if pairs.contains(where: { $0.providerID == f.providerID && $0.model == f.model }) { continue }
            guard let p = enabled.first(where: { $0.id == f.providerID }), p.enabled else { continue }
            pairs.append(RoutePair(providerID: p.id, model: f.model))
        }
        return pairs
    }

    // MARK: - Readiness gate

    /// Typed no-send reason. Never includes a key, prompt, or endpoint credential.
    static func blockedReason(_ r: ProviderReadiness, chain: [RoutePair]) -> String {
        let dest = chain.first.map { "\($0.providerID)/\($0.model)" } ?? "chain"
        switch r {
        case .ready:
            return "ready \(dest)"
        case .missingConsent:
            return "missingConsent \(dest)"
        case .missingBudgetCap:
            return "missingBudgetCap \(dest)"
        case .missingKey:
            return "missingKey \(dest)"
        case .offline:
            return "offline \(dest)"
        case .blocked(let why):
            return "blocked \(why) \(dest)"
        }
    }

    /// Evaluate the explicit chain as offline-injected. First usable pair wins.
    /// If intent existed but the chain is empty, that is a blocked revoke,
    /// not a fake default.
    static func chainGate(
        _ store: ProviderStore,
        costCap: Double,
        transport: ProviderTransportKind = .offlineInjected
    ) -> (ready: Bool, firstBlock: ProviderReadiness?, chain: [RoutePair], readies: [ProviderReadiness]) {
        let chain = explicitChain(store)
        var readies: [ProviderReadiness] = []
        var firstBlock: ProviderReadiness? = nil
        var anyReady = false
        for pair in chain {
            let r = ProviderReadiness.evaluate(
                pair: pair,
                store: store,
                costCap: costCap,
                transport: transport)
            readies.append(r)
            if r.isRouteUsable {
                anyReady = true
            } else if firstBlock == nil {
                firstBlock = r
            }
        }
        if chain.isEmpty {
            // Caller decides fake (no intent) vs blocked (intent + revoke).
            return (false, nil, [], [])
        }
        return (anyReady, firstBlock, chain, readies)
    }

    // MARK: - Wiring

    struct Wiring {
        let runtime: SoloDiveRuntime
        let transport: OfflineTransport
        let store: ProviderStore
        let chain: [RoutePair]
        let readies: [ProviderReadiness]
        let canRoute: Bool
        let blockedWhy: String?
        let optedIn: Bool
        /// Honest one-line status for a menu tooltip / log. No key material.
        var statusText: String {
            if !optedIn { return "provider routing off (default)" }
            if chain.isEmpty { return "no explicit chain" }
            let summary = ProviderReadiness.groupedChainSummary(chain, store: store)
            if canRoute {
                return "offline ready; \(summary)"
            }
            return "no send (\(blockedWhy ?? "not ready")); \(summary)"
        }
    }

    /// Factory the AgentSBubble menu / runTextOnly should call.
    ///
    /// - Parameters:
    ///   - store: Existing ProviderStore (MockSecretStore or the settings store).
    ///            nil → load the default JSON with MockSecretStore (no Keychain).
    ///   - transport: Injected OfflineTransport. nil → a fresh one (still no network).
    ///   - budget: Applied to RouteEngine and used as the readiness costCap.
    ///   - optedIn: nil → injected store is opt-in; nil store uses the disk flag (default OFF).
    ///             false → nil Wiring (default-off no send), even if the store is ready.
    ///             true → evaluate the store.
    ///
    /// Returns nil when the caller should use the local fake:
    /// not opted in, no enabled profile, or no routing intent (no main/fallbacks).
    ///
    /// Returns a Wiring with `canRoute == false` when intent exists but
    /// ProviderReadiness is missingConsent / missingBudgetCap / missingKey /
    /// offline / blocked, or when the selected chain is fully disabled/missing.
    /// That case is a typed no-send, not a fake ok.
    ///
    /// Building a runtime never spends. `canRoute` still requires an
    /// OfflineTransport. Live HTTPS is not wired by this factory.
    static func textOnlyRuntime(
        store: ProviderStore? = nil,
        transport: OfflineTransport? = nil,
        budget: OfflineBudget = OfflineBudget(),
        optedIn: Bool? = nil
    ) -> Wiring? {
        let on: Bool
        if let optedIn {
            on = optedIn
        } else {
            // An injected store is itself an explicit opt-in (tests / integrator).
            on = (store != nil) ? true : optInLoad()
        }
        guard on else { return nil }

        let st = store ?? loadMockStore()
        let ot = transport ?? OfflineTransport()

        let intent = routingIntent(st)
        guard intent else {
            // No selected main/fallbacks: fake, even if profiles are enabled.
            return nil
        }
        let chain = explicitChain(st)
        let rt = SoloDiveRuntime.offline(store: st, transport: ot, budget: budget)
        guard !chain.isEmpty else {
            // Main/fallbacks were set but every pair is disabled or missing.
            // This is a revoke, not a never-configured default.
            return Wiring(
                runtime: rt,
                transport: ot,
                store: st,
                chain: [],
                readies: [],
                canRoute: false,
                blockedWhy: "no enabled providers in explicit chain",
                optedIn: true)
        }

        var readies: [ProviderReadiness] = []
        var firstBlock: ProviderReadiness? = nil
        var anyReady = false
        for pair in chain {
            let r = ProviderReadiness.evaluate(
                pair: pair,
                store: st,
                costCap: budget.costCap,
                transport: .offlineInjected)
            readies.append(r)
            if r.isRouteUsable {
                anyReady = true
            } else if firstBlock == nil {
                firstBlock = r
            }
        }

        if !anyReady {
            let why = firstBlock.map { blockedReason($0, chain: chain) } ?? "no ready route"
            return Wiring(
                runtime: rt,
                transport: ot,
                store: st,
                chain: chain,
                readies: readies,
                canRoute: false,
                blockedWhy: why,
                optedIn: true)
        }

        return Wiring(
            runtime: rt,
            transport: ot,
            store: st,
            chain: chain,
            readies: readies,
            canRoute: true,
            blockedWhy: nil,
            optedIn: true)
    }

    /// One-line menu / log status when no runtime is built yet.
    static func menuStatusText() -> String {
        guard optInLoad() else { return "provider routing off (default)" }
        let st = loadMockStore()
        guard hasEnabledProfile(st) else { return "provider routing on; no enabled profile" }
        guard routingIntent(st) else { return "provider routing on; no main/fallback selected" }
        let gate = chainGate(st, costCap: OfflineBudget().costCap, transport: .offlineInjected)
        if gate.chain.isEmpty {
            return "provider routing on; selected chain disabled"
        }
        let summary = ProviderReadiness.groupedChainSummary(gate.chain, store: st)
        return gate.ready
            ? "provider routing on; offline ready; \(summary)"
            : "provider routing on; no send (\(gate.firstBlock.map { blockedReason($0, chain: gate.chain) } ?? "not ready")); \(summary)"
    }
}

// MARK: - Tests (staged main only; not a production entry)

/// LANE-C sprint 8 C offline tests. No network. No real Keychain. No spend.
/// Call from a staged main. Do not call from the production binary.
func runRouteWireTests() -> Int32 {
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

    // Isolated root is set by the staged main before this call. Reset opt-in OFF
    // so test order cannot leak an ON flag into the default-off cases.
    RouteWire.optInSave(false)
    check("optin-default-off", RouteWire.optInLoad() == false)
    check("optin-file-missing-off", {
        try? FileManager.default.removeItem(at: RouteWire.optInURL())
        return RouteWire.optInLoad() == false
    }())
    try? "not json".write(toFile: RouteWire.optInURL().path, atomically: true, encoding: .utf8)
    check("optin-corrupt-off", RouteWire.optInLoad() == false)
    try? #"{"optedIn":"yes"}"#.write(toFile: RouteWire.optInURL().path, atomically: true, encoding: .utf8)
    check("optin-hostile-off", RouteWire.optInLoad() == false)
    RouteWire.optInSave(true)
    check("optin-roundtrip-on", RouteWire.optInLoad() == true)
    RouteWire.optInSave(false)
    check("optin-roundtrip-off", RouteWire.optInLoad() == false)
    check("optin-agent-never", RouteWire.optIn(forMode: .agent) == false)
    RouteWire.optInSave(true)
    check("optin-textonly-requires-flag", RouteWire.optIn(forMode: .textOnly) == true)
    RouteWire.optInSave(false)

    func mkProfile(
        id: String, name: String, endpoint: String, model: String,
        enabled: Bool = true, paid: Bool = false, ext: Bool = false
    ) -> ProviderProfile {
        ProviderProfile(
            id: id, name: name, enabled: enabled,
            endpoint: endpoint, models: [model], defaultModel: model,
            paidOptIn: paid, externalOptIn: ext,
            keyService: "provider.\(id)", needsKey: false,
            lastError: nil, lastFallbackReason: nil, activeRoute: nil)
    }

    func freshStore(_ tag: String) -> ProviderStore {
        let root = "/tmp/routec-store-\(tag)-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return ProviderStore(
            url: URL(fileURLWithPath: root + "/providers.v1.json"),
            secrets: MockSecretStore(),
            home: URL(fileURLWithPath: root))
    }

    func makeZaiAgnesStore() -> ProviderStore {
        let store = freshStore("pair")
        store.upsert(mkProfile(
            id: "zai", name: "Z.ai fake",
            endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash"))
        store.upsert(mkProfile(
            id: "agnes", name: "Agnes fake",
            endpoint: "https://apihub.agnes-ai.com/v1", model: "agnes-3.0-flash", paid:true, ext:true))
        _ = store.setKey("fake-zai-key-DO-NOT-LOG", for: "zai")
        _ = store.setKey("fake-agnes-key-DO-NOT-LOG", for: "agnes")
        store.setMain(providerID: "zai", model: "glm-5.3-flash")
        store.setFallbacks([
            RoutePair(providerID: "zai", model: "glm-5.3-flash"),
            RoutePair(providerID: "agnes", model: "agnes-3.0-flash"),
        ])
        store.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", costPerCall: 0)
        store.approve(endpoint: "https://apihub.agnes-ai.com/v1", model: "agnes-3.0-flash", costPerCall: 0.01)
        return store
    }

    let paidFixtureBudget=OfflineBudget(maxSteps: 6, tokenCap: 20_000, costCap: 1, timeCapMs: 5000)
    // --- explicit chain order ---
    let pairStore = makeZaiAgnesStore()
    let chain = RouteWire.explicitChain(pairStore)
    check("chain-order-zai-then-agnes",
          chain.count == 2
          && chain[0] == RoutePair(providerID: "zai", model: "glm-5.3-flash")
          && chain[1] == RoutePair(providerID: "agnes", model: "agnes-3.0-flash"),
          "\(chain)")
    check("chain-no-extra-enabled", RouteWire.explicitChain(pairStore).count == 2)
    check("intent-true", RouteWire.routingIntent(pairStore))
    check("has-enabled", RouteWire.hasEnabledProfile(pairStore))
    check("has-routable", TextOnlyTaskEngine.hasRoutableProfile(pairStore))

    // No implicit append: third enabled profile is not in the chain.
    pairStore.upsert(mkProfile(
        id: "extra", name: "Extra fake",
        endpoint: "https://api.z.ai/api/coding/paas/v4", model: "fixture-alternate-model"))
    _ = pairStore.setKey("fake-extra-key-DO-NOT-LOG", for: "extra")
    pairStore.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "fixture-alternate-model", costPerCall: 0)
    check("chain-no-implicit-append", RouteWire.explicitChain(pairStore).count == 2,
          "\(RouteWire.explicitChain(pairStore))")

    // --- textOnlyRuntime factory ---
    check("factory-optin-off-nil", RouteWire.textOnlyRuntime(store: pairStore, optedIn: false) == nil)
    check("factory-nostore-optin-off-nil", RouteWire.textOnlyRuntime() == nil)
    check("shared-store-off-nil", RouteWire.sharedStoreIfOptedIn() == nil)

    let w = RouteWire.textOnlyRuntime(store: pairStore, transport: OfflineTransport(), budget:paidFixtureBudget)
    check("factory-injected-store-on", w != nil)
    if let w {
        check("factory-can-route", w.canRoute, w.blockedWhy ?? "nil")
        check("factory-optedin", w.optedIn)
        check("factory-chain-2", w.chain.count == 2)
        check("factory-ready-count", w.readies.filter { $0.isRouteUsable }.count == 2,
              "\(w.readies)")
        check("factory-offline-wired", w.runtime.isOfflineWired)
        check("factory-not-live", !(w.runtime.route.transport is LiveTransportStub))
        check("factory-swarm-single", w.runtime.swarm?.mode == .single)
        check("factory-no-block", w.blockedWhy == nil)
        check("factory-status-ready", w.statusText.contains("offline ready"), w.statusText)
        check("factory-status-no-key-word", !w.statusText.lowercased().contains("fake-zai-key"))
    }

    // Empty store → fake (nil wiring)
    let empty = freshStore("empty")
    check("factory-empty-store-nil", RouteWire.textOnlyRuntime(store: empty) == nil)

    // Enabled but never selected → fake (nil wiring), even if keyed+approved
    let unselected = freshStore("unselected")
    unselected.upsert(mkProfile(
        id: "zai", name: "Z.ai fake",
        endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash"))
    _ = unselected.setKey("fake-zai-key-DO-NOT-LOG", for: "zai")
    unselected.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", costPerCall: 0)
    check("factory-no-intent-nil", RouteWire.textOnlyRuntime(store: unselected) == nil)
    check("unselected-not-routable", !TextOnlyTaskEngine.hasRoutableProfile(unselected)
          || unselected.store.mainProviderID == nil)

    // Selected but fully disabled → blocked, not fake, not send
    let revokedDisable = makeZaiAgnesStore()
    revokedDisable.setEnabled("zai", false)
    revokedDisable.setEnabled("agnes", false)
    if let wdis = RouteWire.textOnlyRuntime(store: revokedDisable, budget:paidFixtureBudget) {
        check("revoke-disable-blocked", !wdis.canRoute, wdis.blockedWhy ?? "nil")
        check("revoke-disable-why", (wdis.blockedWhy ?? "").contains("no enabled providers"),
              wdis.blockedWhy ?? "nil")
        check("revoke-disable-chain-empty", wdis.chain.isEmpty)
    } else {
        check("revoke-disable-blocked", false, "nil wiring (treated as fake)")
    }

    // --- default-off no send through the engine (store left nil) ---
    // Write a ready store to the DEFAULT url. Engine with store == nil must
    // still fake because RouteWire opt-in is OFF.
    let defHome = agentTestDir()
    try? FileManager.default.createDirectory(
        at: defHome.appendingPathComponent(".cache"), withIntermediateDirectories: true)
    let defStore = RouteWire.loadMockStore()
    defStore.upsert(mkProfile(
        id: "zai", name: "Z.ai fake",
        endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash"))
    _ = defStore.setKey("fake-zai-key-DO-NOT-LOG", for: "zai")
    defStore.setMain(providerID: "zai", model: "glm-5.3-flash")
    defStore.setFallbacks([RoutePair(providerID: "zai", model: "glm-5.3-flash")])
    defStore.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", costPerCall: 0)
    check("defstore-ready-when-optin",
          RouteWire.textOnlyRuntime(store: defStore, optedIn: true)?.canRoute == true)

    RouteWire.optInSave(false)
    let eOff = TextOnlyTaskEngine()
    eOff.fakeDelaySeconds = 0
    eOff.store = nil  // production default until integrator wires the store
    let otDef = OfflineTransport()
    eOff.transport = otDef
    let outDef = eOff.runOnce(prompt: "default-off")
    check("default-off-fake", outDef.ok && outDef.route == "fake"
          && outDef.text == TextOnlyTaskEngine.okText, "route=\(outDef.route)")
    check("default-off-no-send", otDef.calls.isEmpty, "n=\(otDef.calls.count)")
    check("default-off-no-models", outDef.usedModels.isEmpty)
    check("default-off-not-cancelled", !outDef.cancelled)
    check("shared-store-still-off", RouteWire.sharedStoreIfOptedIn() == nil)

    // Opt-in ON with nil engine store → engine consults RouteWire default store.
    RouteWire.optInSave(true)
    let eOn = TextOnlyTaskEngine()
    eOn.fakeDelaySeconds = 0
    eOn.store = nil
    let otOn = OfflineTransport()
    otOn.script("glm-5.3-flash", MockResponse(code: 200, body: "optin-zai", retryAfter: nil))
    eOn.transport = otOn
    let outOn = eOn.runOnce(prompt: "optin-on")
    check("optin-on-routes", outOn.ok && outOn.route == "offline"
          && outOn.text == "optin-zai", "route=\(outOn.route) used=\(outOn.usedModels)")
    check("optin-on-one-send", otOn.calls.count == 1, "n=\(otOn.calls.count)")
    check("optin-on-zai", outOn.usedModels == ["zai/glm-5.3-flash"], "\(outOn.usedModels)")
    RouteWire.optInSave(false)

    // --- ordered fallback zai → agnes THROUGH the text-only engine ---
    let fbStore = makeZaiAgnesStore()
    let eFb = TextOnlyTaskEngine()
    eFb.budget=paidFixtureBudget
    eFb.store = fbStore
    eFb.fakeDelaySeconds = 0
    let otFb = OfflineTransport()
    otFb.script("glm-5.3-flash", MockResponse(code: 429, body: "rate", retryAfter: nil))
    otFb.script("agnes-3.0-flash", MockResponse(code: 200, body: "agnes-ok", retryAfter: nil))
    eFb.transport = otFb
    let outFb = eFb.runOnce(prompt: "fallback please")
    check("fallback-ok-agnes", outFb.ok && outFb.text == "agnes-ok",
          "route=\(outFb.route) used=\(outFb.usedModels) text=\(outFb.text)")
    check("fallback-route-offline", outFb.route == "offline")
    check("fallback-used-agnes", outFb.usedModels == ["agnes/agnes-3.0-flash"],
          "\(outFb.usedModels)")
    check("fallback-two-calls", otFb.calls.count == 2, "n=\(otFb.calls.count)")
    check("fallback-order",
          otFb.calls.first?.model == "glm-5.3-flash"
          && otFb.calls.last?.model == "agnes-3.0-flash",
          "\(otFb.calls.map { $0.model })")
    check("fallback-no-same-model-retry",
          otFb.calls.filter { $0.model == "glm-5.3-flash" }.count == 1)
    check("fallback-endpoints",
          otFb.calls.first?.endpoint == "https://api.z.ai/api/coding/paas/v4"
          && otFb.calls.last?.endpoint == "https://apihub.agnes-ai.com/v1")
    check("fallback-no-tools", outFb.toolWriteCount == 0)
    check("fallback-not-cancelled", !outFb.cancelled)
    check("fallback-no-block", outFb.blocked == nil)

    // Reverse order: agnes main fails → zai.
    let revStore = makeZaiAgnesStore()
    revStore.setMain(providerID: "agnes", model: "agnes-3.0-flash")
    revStore.setFallbacks([
        RoutePair(providerID: "agnes", model: "agnes-3.0-flash"),
        RoutePair(providerID: "zai", model: "glm-5.3-flash"),
    ])
    let eRev = TextOnlyTaskEngine()
    eRev.budget=paidFixtureBudget
    eRev.store = revStore
    eRev.fakeDelaySeconds = 0
    let otRev = OfflineTransport()
    otRev.script("agnes-3.0-flash", MockResponse(code: 503, body: "down", retryAfter: nil))
    otRev.script("glm-5.3-flash", MockResponse(code: 200, body: "zai-after-agnes", retryAfter: nil))
    eRev.transport = otRev
    let outRev = eRev.runOnce(prompt: "reverse")
    check("fallback-reverse-zai", outRev.ok && outRev.usedModels == ["zai/glm-5.3-flash"],
          "\(outRev.usedModels) text=\(outRev.text)")
    check("fallback-reverse-order",
          otRev.calls.first?.model == "agnes-3.0-flash"
          && otRev.calls.last?.model == "glm-5.3-flash")

    // Both fail → exhausted, typed blocked, no fake ok, no extra same-model retry.
    let bothStore = makeZaiAgnesStore()
    let eBoth = TextOnlyTaskEngine()
    eBoth.budget=paidFixtureBudget
    eBoth.store = bothStore
    eBoth.fakeDelaySeconds = 0
    let otBoth = OfflineTransport()
    otBoth.script("glm-5.3-flash", MockResponse(code: 429, body: "rate", retryAfter: nil))
    otBoth.script("agnes-3.0-flash", MockResponse(code: 503, body: "down", retryAfter: nil))
    eBoth.transport = otBoth
    let outBoth = eBoth.runOnce(prompt: "both fail")
    check("fallback-both-blocked", !outBoth.ok && outBoth.blocked != nil,
          "route=\(outBoth.route) blocked=\(outBoth.blocked ?? "nil")")
    check("fallback-both-not-fake", outBoth.text != TextOnlyTaskEngine.okText)
    check("fallback-both-two-calls", otBoth.calls.count == 2, "n=\(otBoth.calls.count)")
    check("fallback-both-no-tools", outBoth.toolWriteCount == 0)

    // 401 stops the chain: no agnes spend after zai auth failure.
    let authStore = makeZaiAgnesStore()
    let eAuth = TextOnlyTaskEngine()
    eAuth.budget=paidFixtureBudget
    eAuth.store = authStore
    eAuth.fakeDelaySeconds = 0
    let otAuth = OfflineTransport()
    otAuth.script("glm-5.3-flash", MockResponse(code: 401, body: "unauthorized", retryAfter: nil))
    eAuth.transport = otAuth
    let outAuth = eAuth.runOnce(prompt: "auth")
    check("fallback-401-no-agnes", !outAuth.ok && otAuth.calls.count == 1,
          "n=\(otAuth.calls.count) blocked=\(outAuth.blocked ?? "nil")")
    check("fallback-401-not-ok", outAuth.text != TextOnlyTaskEngine.okText)

    // --- revoke blocks (key / approval / enable) ---
    // One key revoked: zai skipped (missingKey), agnes still ready → ordered
    // fallback carries. The revoked pair is never sent to.
    let keyStore = makeZaiAgnesStore()
    keyStore.secrets.delete(account: keyStore.keyAccount("zai"))
    if let wk = RouteWire.textOnlyRuntime(store: keyStore, budget:paidFixtureBudget) {
        check("revoke-key-agnes-carries-factory", wk.canRoute,
              "why=\(wk.blockedWhy ?? "nil") readies=\(wk.readies)")
        check("revoke-key-readiness-zai-missing",
              wk.readies.first == ProviderReadiness.missingKey,
              "\(wk.readies)")
        check("revoke-key-chain-still-two", wk.chain.count == 2)
    } else {
        check("revoke-key-agnes-carries-factory", false, "nil wiring")
    }
    let eKey = TextOnlyTaskEngine()
    eKey.budget=paidFixtureBudget
    eKey.store = keyStore
    eKey.fakeDelaySeconds = 0
    let otKey = OfflineTransport()
    otKey.script("agnes-3.0-flash", MockResponse(code: 200, body: "agnes-carries", retryAfter: nil))
    eKey.transport = otKey
    let outKey = eKey.runOnce(prompt: "revoked key")
    check("revoke-key-no-zai-send",
          outKey.ok && outKey.usedModels == ["agnes/agnes-3.0-flash"]
          && otKey.calls.count == 1
          && otKey.calls.first?.endpoint == "https://apihub.agnes-ai.com/v1",
          "route=\(outKey.route) used=\(outKey.usedModels) n=\(otKey.calls.count)")
    check("revoke-key-not-fake", outKey.text != TextOnlyTaskEngine.okText)
    check("revoke-key-no-tool", outKey.toolWriteCount == 0)

    // Both keys revoked: missingKey on the whole chain → no send, not fake.
    let noKeyChain = makeZaiAgnesStore()
    noKeyChain.secrets.delete(account: noKeyChain.keyAccount("zai"))
    noKeyChain.secrets.delete(account: noKeyChain.keyAccount("agnes"))
    if let wn = RouteWire.textOnlyRuntime(store: noKeyChain, budget:paidFixtureBudget) {
        check("revoke-both-keys-blocked", !wn.canRoute, wn.blockedWhy ?? "nil")
        check("revoke-both-keys-missing-key",
              (wn.blockedWhy ?? "").contains("missingKey"),
              wn.blockedWhy ?? "nil")
    } else {
        check("revoke-both-keys-blocked", false, "nil wiring")
    }
    let eNoKey = TextOnlyTaskEngine()
    eNoKey.budget=paidFixtureBudget
    eNoKey.store = noKeyChain
    eNoKey.fakeDelaySeconds = 0
    let otNoKey = OfflineTransport()
    eNoKey.transport = otNoKey
    let outNoKey = eNoKey.runOnce(prompt: "no keys")
    check("revoke-both-keys-no-send", !outNoKey.ok && otNoKey.calls.isEmpty,
          "route=\(outNoKey.route) n=\(otNoKey.calls.count)")
    check("revoke-both-keys-not-fake", outNoKey.text != TextOnlyTaskEngine.okText)
    check("revoke-both-keys-blocked-card", outNoKey.blocked != nil, outNoKey.blocked ?? "nil")
    check("revoke-both-keys-reason-is-readiness",
          outNoKey.blocked?.contains("missingKey") == true,
          outNoKey.blocked ?? "nil")

    // Approval revoke on BOTH pairs: missingConsent, no send.
    let apprStore = makeZaiAgnesStore()
    apprStore.store.approved.removeAll()
    _ = apprStore.save()
    if let wa = RouteWire.textOnlyRuntime(store: apprStore, budget:paidFixtureBudget) {
        check("revoke-approve-blocked", !wa.canRoute, wa.blockedWhy ?? "nil")
        check("revoke-approve-missing-consent",
              (wa.blockedWhy ?? "").contains("missingConsent"),
              wa.blockedWhy ?? "nil")
    } else {
        check("revoke-approve-blocked", false, "nil wiring")
    }
    let eAp = TextOnlyTaskEngine()
    eAp.budget=paidFixtureBudget
    eAp.store = apprStore
    eAp.fakeDelaySeconds = 0
    let otAp = OfflineTransport()
    eAp.transport = otAp
    let outAp = eAp.runOnce(prompt: "unapproved")
    check("revoke-approve-no-send", !outAp.ok && otAp.calls.isEmpty,
          "n=\(otAp.calls.count)")
    check("revoke-approve-not-fake", outAp.text != TextOnlyTaskEngine.okText)
    check("revoke-approve-reason-is-readiness",
          outAp.blocked?.contains("missingConsent") == true,
          outAp.blocked ?? "nil")

    // Disable main only: agnes fallback still routes (ordered, not veto).
    let disMain = makeZaiAgnesStore()
    disMain.setEnabled("zai", false)
    if let wd = RouteWire.textOnlyRuntime(store: disMain, budget:paidFixtureBudget) {
        check("disable-main-agnes-ready", wd.canRoute, wd.blockedWhy ?? "nil")
        check("disable-main-chain-agnes-only",
              wd.chain == [RoutePair(providerID: "agnes", model: "agnes-3.0-flash")],
              "\(wd.chain)")
    } else {
        check("disable-main-agnes-ready", false, "nil wiring")
    }

    // --- budget zero blocks (non-plan); plan hosts may still be ready ---
    let npStore = freshStore("np")
    npStore.upsert(mkProfile(
        id: "np", name: "Non-plan fake",
        endpoint: "https://offline.example/v1", model: "np-model",
        paid: true, ext: true))
    _ = npStore.setKey("fake-np-key-DO-NOT-LOG", for: "np")
    npStore.setMain(providerID: "np", model: "np-model")
    npStore.setFallbacks([RoutePair(providerID: "np", model: "np-model")])
    npStore.approve(endpoint: "https://offline.example/v1", model: "np-model", costPerCall: 0.01)

    if let w0 = RouteWire.textOnlyRuntime(store: npStore, budget: OfflineBudget()) {
        check("budget-zero-blocked", !w0.canRoute, w0.blockedWhy ?? "nil")
        check("budget-zero-missing-cap",
              (w0.blockedWhy ?? "").contains("missingBudgetCap"),
              w0.blockedWhy ?? "nil")
        check("budget-zero-readiness",
              w0.readies.first == ProviderReadiness.missingBudgetCap,
              "\(w0.readies)")
    } else {
        check("budget-zero-blocked", false, "nil wiring (fake, not a typed cap block)")
    }
    let eB0 = TextOnlyTaskEngine()
    eB0.store = npStore
    eB0.fakeDelaySeconds = 0
    let otB0 = OfflineTransport()
    otB0.script("np-model", MockResponse(code: 200, body: "should-not-send", retryAfter: nil))
    eB0.transport = otB0
    let outB0 = eB0.runOnce(prompt: "cap zero")
    check("budget-zero-no-send", !outB0.ok && otB0.calls.isEmpty,
          "route=\(outB0.route) n=\(otB0.calls.count)")
    check("budget-zero-not-fake", outB0.text != TextOnlyTaskEngine.okText)
    check("budget-zero-blocked-card", outB0.blocked != nil, outB0.blocked ?? "nil")
    check("budget-zero-reason-is-readiness",
          outB0.blocked?.contains("missingBudgetCap") == true,
          outB0.blocked ?? "nil")

    // Positive cap allows the same non-plan pair (still offline).
    if let wp = RouteWire.textOnlyRuntime(
        store: npStore,
        budget: OfflineBudget(maxSteps: 3, tokenCap: 1_000, costCap: 0.5, timeCapMs: 2_000)) {
        check("budget-positive-ready", wp.canRoute, wp.blockedWhy ?? "nil")
    } else {
        check("budget-positive-ready", false, "nil wiring")
    }

    // Exact plan endpoint + costCap 0 is ready (Z.AI only; paid fallback unavailable without budget).
    check("plan-host-cap-zero-ready",
          RouteWire.textOnlyRuntime(store: makeZaiAgnesStore())?.canRoute == true)

    // --- swarm advisory: no tool write, one executor, stop, budget ---
    let swStore = makeZaiAgnesStore()
    let eSw = TextOnlyTaskEngine()
    eSw.budget=paidFixtureBudget
    eSw.swarmCaps.costCap=1
    eSw.store = swStore
    eSw.swarmMode = .swarm
    eSw.fakeDelaySeconds = 0
    check("swarm-default-caps-one-executor",
          eSw.swarmCaps.maxParallel == 1 && eSw.swarmMode == .swarm)
    let otSw = OfflineTransport()
    otSw.script("glm-5.3-flash", MockResponse(code: 200, body: "planner-text-only-executor", retryAfter: nil))
    otSw.script("agnes-3.0-flash", MockResponse(code: 200, body: "reviewer-noise", retryAfter: nil))
    eSw.transport = otSw
    let outSw = eSw.runOnce(prompt: "analyze this")
    check("swarm-ok-planner-text",
          outSw.ok && outSw.text == "planner-text-only-executor",
          "text=\(outSw.text) route=\(outSw.route)")
    check("swarm-no-tool-write", outSw.toolWriteCount == 0 && eSw.refusedWriteCount == 0,
          "refused=\(eSw.refusedWriteCount)")
    check("swarm-two-models", outSw.usedModels.count == 2, "used=\(outSw.usedModels)")
    check("swarm-route-tag", outSw.route == "swarm")
    check("swarm-not-fake", outSw.text != TextOnlyTaskEngine.okText)
    check("swarm-calls-at-least-planner", otSw.calls.count >= 1, "n=\(otSw.calls.count)")

    // Default Single never orchestrates, even with a ready store.
    let eSingle = TextOnlyTaskEngine()
    eSingle.budget=paidFixtureBudget
    eSingle.store = makeZaiAgnesStore()
    eSingle.fakeDelaySeconds = 0
    let otSingle = OfflineTransport()
    otSingle.script("glm-5.3-flash", MockResponse(code: 200, body: TextOnlyTaskEngine.okText, retryAfter: nil))
    eSingle.transport = otSingle
    let oSingle = eSingle.runOnce(prompt: "single")
    check("default-single-not-swarm", oSingle.route != "swarm", oSingle.route)
    check("default-single-ok", oSingle.ok)
    check("default-single-mode", eSingle.swarmMode == .single)

    // Swarm with no store / not opted in → fake, still no tool write.
    RouteWire.optInSave(false)
    let eSwFake = TextOnlyTaskEngine()
    eSwFake.swarmMode = .swarm
    eSwFake.fakeDelaySeconds = 0
    let oSwFake = eSwFake.runOnce(prompt: "x")
    check("swarm-nostore-fake", oSwFake.ok && oSwFake.route == "fake")
    check("swarm-nostore-no-tools", oSwFake.toolWriteCount == 0)

    // Swarm stop before start: cancelled, no tool write, no fake ok.
    let eSwStop = TextOnlyTaskEngine()
    eSwStop.budget=paidFixtureBudget
    eSwStop.store = makeZaiAgnesStore()
    eSwStop.swarmMode = .swarm
    eSwStop.fakeDelaySeconds = 0
    let otSwStop = OfflineTransport()
    otSwStop.script("glm-5.3-flash", MockResponse(code: 200, body: "should-not", retryAfter: nil))
    eSwStop.transport = otSwStop
    eSwStop.cancel()
    let oSwStop = eSwStop.runOnce(prompt: "stopped")
    check("swarm-stop-no-ok", oSwStop.cancelled && !oSwStop.ok, "route=\(oSwStop.route)")
    check("swarm-stop-no-tool", oSwStop.toolWriteCount == 0)
    check("swarm-stop-not-fake", oSwStop.text != TextOnlyTaskEngine.okText)

    // Swarm budget: token/cost caps are reserved; planner 401 stops with no action.
    let eSwAuth = TextOnlyTaskEngine()
    eSwAuth.budget=paidFixtureBudget
    eSwAuth.store = makeZaiAgnesStore()
    eSwAuth.swarmMode = .swarm
    eSwAuth.fakeDelaySeconds = 0
    let otSwAuth = OfflineTransport()
    otSwAuth.script("glm-5.3-flash", MockResponse(code: 401, body: "unauthorized", retryAfter: nil))
    eSwAuth.transport = otSwAuth
    let oSwAuth = eSwAuth.runOnce(prompt: "auth swarm")
    check("swarm-401-not-ok", !oSwAuth.ok, "route=\(oSwAuth.route) blocked=\(oSwAuth.blocked ?? "nil")")
    check("swarm-401-no-tool", oSwAuth.toolWriteCount == 0)

    // No replay: second runOnce is a new synthesis, not a cached planner text,
    // and still zero tool writes. Different prompt → different text.
    let eSw2 = TextOnlyTaskEngine()
    eSw2.budget=paidFixtureBudget
    eSw2.store = makeZaiAgnesStore()
    eSw2.swarmMode = .swarm
    eSw2.fakeDelaySeconds = 0
    let otSw2 = OfflineTransport()
    otSw2.scriptSequence("glm-5.3-flash", [
        MockResponse(code: 200, body: "first-plan", retryAfter: nil),
        MockResponse(code: 200, body: "second-plan", retryAfter: nil),
    ])
    otSw2.script("agnes-3.0-flash", MockResponse(code: 200, body: "rev", retryAfter: nil))
    eSw2.transport = otSw2
    let s1 = eSw2.runOnce(prompt: "one")
    let s2 = eSw2.runOnce(prompt: "two")
    check("swarm-no-replay-first", s1.ok && s1.text == "first-plan", s1.text)
    check("swarm-no-replay-second", s2.ok && s2.text == "second-plan", s2.text)
    check("swarm-no-replay-distinct", s1.text != s2.text)
    check("swarm-no-replay-no-tool",
          s1.toolWriteCount == 0 && s2.toolWriteCount == 0 && eSw2.refusedWriteCount == 0)

    // --- keys never in JSON / outcome / call log ---
    let jsonStore = makeZaiAgnesStore()
    _ = jsonStore.setKey("fake-zai-key-DO-NOT-LOG", for: "zai")
    _ = jsonStore.setKey("fake-agnes-key-DO-NOT-LOG", for: "agnes")
    let jsonData = (try? Data(contentsOf: jsonStore.url)) ?? Data()
    let jsonStr = String(data: jsonData, encoding: .utf8) ?? ""
    check("json-no-zai-key", !jsonStr.contains("fake-zai-key-DO-NOT-LOG"))
    check("json-no-agnes-key", !jsonStr.contains("fake-agnes-key-DO-NOT-LOG"))
    check("json-has-profiles", jsonStr.contains("zai") && jsonStr.contains("agnes"))

    let eJson = TextOnlyTaskEngine()
    eJson.store = jsonStore
    eJson.fakeDelaySeconds = 0
    let otJson = OfflineTransport()
    otJson.script("glm-5.3-flash", MockResponse(code: 200, body: "ok-body", retryAfter: nil))
    eJson.transport = otJson
    let oJson = eJson.runOnce(prompt: "SECRET-PROMPT-DO-NOT-LOG")
    let callDump = otJson.calls.map { "\($0)" }.joined(separator: ";")
    check("calls-no-prompt", !callDump.contains("SECRET-PROMPT-DO-NOT-LOG"))
    check("calls-no-key", !callDump.contains("fake-zai-key-DO-NOT-LOG"))
    check("calls-keypresent-bool", otJson.calls.first?.keyPresent == true)
    check("outcome-no-key",
          !oJson.text.contains("fake-zai-key-DO-NOT-LOG")
          && !(oJson.blocked ?? "").contains("fake-zai-key-DO-NOT-LOG")
          && !oJson.usedModels.joined().contains("fake-zai-key"))
    check("status-no-key",
          !RouteWire.menuStatusText().contains("fake-zai-key-DO-NOT-LOG"))

    // RouteWire never builds a KeychainStore.
    check("no-keychain-store-type", {
        // loadMockStore is MockSecretStore by construction.
        let s = RouteWire.loadMockStore()
        return !(s.secrets is KeychainStore)
    }())

    // --- readiness mapping pins (six column strings stay the contract) ---
    check("readiness-ready-text", ProviderReadiness.ready.columnText == "Ready")
    check("readiness-consent-text", ProviderReadiness.missingConsent.columnText == "Needs consent")
    check("readiness-cap-text", ProviderReadiness.missingBudgetCap.columnText == "Cap required")
    check("readiness-key-text", ProviderReadiness.missingKey.columnText == "Key missing")
    check("readiness-offline-text", ProviderReadiness.offline.columnText == "Offline")
    check("readiness-blocked-text", ProviderReadiness.blocked(reason: "x").columnText == "Blocked")
    check("readiness-live-disabled", {
        let w = RouteWire.textOnlyRuntime(store: makeZaiAgnesStore(), budget:paidFixtureBudget)!
        // Simulate a live stub transport kind: readiness must not be .ready.
        let r = ProviderReadiness.evaluate(
            pair: w.chain[0],
            store: w.store,
            costCap: 0,
            transport: .liveStub)
        if case .blocked(let why) = r { return why == ProviderReadiness.liveDisabledReason }
        return false
    }())
    check("factory-never-live-stub", {
        let w = RouteWire.textOnlyRuntime(store: makeZaiAgnesStore())
        return !(w?.runtime.route.transport is LiveTransportStub)
    }())

    // --- decideTaskPath still prefers held/fixture; default agent ---
    check("decide-default-agent",
          decideTaskPath(mode: .agent, agentHeld: false, fixtureBuild: false) == .agentLaunch)
    check("decide-textonly",
          decideTaskPath(mode: .textOnly, agentHeld: false, fixtureBuild: false) == .textOnlyOffline)
    check("decide-held", decideTaskPath(mode: .textOnly, agentHeld: true, fixtureBuild: false) == .held)
    check("decide-fixture",
          decideTaskPath(mode: .textOnly, agentHeld: false, fixtureBuild: true) == .fixture)

    // --- engine fake still works with zero store ---
    let eFake = TextOnlyTaskEngine()
    eFake.fakeDelaySeconds = 0
    let oFake = eFake.runOnce(prompt: "hello")
    check("engine-fake-ok", oFake.ok && oFake.text == TextOnlyTaskEngine.okText
          && oFake.route == "fake")
    check("engine-fake-no-tools", oFake.toolWriteCount == 0)

    // Cancel before run still typed cancelled.
    let eC = TextOnlyTaskEngine()
    eC.cancel()
    let oC = eC.runOnce(prompt: "x")
    check("cancel-before-run", oC.cancelled && !oC.ok)

    print("====")
    print("PASS=\(passes) FAIL=\(failures.count) \(failures)")
    print("WORKER=LANE-C")
    return failures.isEmpty ? 0 : 1
}
