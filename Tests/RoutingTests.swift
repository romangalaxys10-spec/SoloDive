import Foundation
import AppKit

// Routing lane offline tests. No network. No real Keychain. No spend.
// Top-level executable code lives only in main.swift.

final class RoutingRecorder {
    private(set) var passes = 0
    private(set) var failures: [String] = []

    func check(_ name: String, _ cond: Bool, _ extra: String = "") {
        if cond {
            passes += 1
            print("PASS \(name) \(extra)")
        } else {
            failures.append(name)
            print("FAIL \(name) \(extra)")
        }
    }

    var ok: Bool { failures.isEmpty }
}

struct RoutingTmp {
    let root: String
    init(_ prefix: String) {
        root = "/tmp/routing-\(prefix)-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(at: URL(fileURLWithPath: root), withIntermediateDirectories: true)
    }
    func url(_ name: String) -> URL {
        URL(fileURLWithPath: root + "/" + name)
    }
}

func makeZaiProfile() -> ProviderProfile {
    ProviderProfile(
        id: "zai", name: "Z.ai fake", enabled: true,
        endpoint: "https://api.z.ai/api/coding/paas/v4", models: ["glm-5.3-flash", "fixture-alternate-model"],
        defaultModel: "glm-5.3-flash", paidOptIn: false, externalOptIn: false,
        keyService: "provider.zai", needsKey: false,
        lastError: nil, lastFallbackReason: nil, activeRoute: nil
    )
}

func makeAgnesProfile() -> ProviderProfile {
    ProviderProfile(
        id: "agnes", name: "Agnes fake", enabled: true,
        endpoint: "https://apihub.agnes-ai.com/v1", models: ["agnes-3.0-flash"],
        defaultModel: "agnes-3.0-flash", paidOptIn: true, externalOptIn: true,
        keyService: "provider.agnes", needsKey: false,
        lastError: nil, lastFallbackReason: nil, activeRoute: nil
    )
}

func makeRogueProfile(id: String) -> ProviderProfile {
    ProviderProfile(
        id: id, name: "Rogue fake", enabled: true,
        endpoint: "https://evil.example.com/v1", models: ["rogue-model"],
        defaultModel: "rogue-model", paidOptIn: true, externalOptIn: true,
        keyService: "provider.\(id)", needsKey: false,
        lastError: nil, lastFallbackReason: nil, activeRoute: nil
    )
}

/// Plan-host pair store: zai main flash, fallbacks alternate + agnes. Keys + approvals set.
func makePairStore(_ tmp: RoutingTmp) -> ProviderStore {
    let store = ProviderStore(url: tmp.url("providers.v1.json"), secrets: MockSecretStore(), home: URL(fileURLWithPath: tmp.root))
    store.upsert(makeZaiProfile())
    store.upsert(makeAgnesProfile())
    _ = store.setKey("fake-zai-key-DO-NOT-LOG", for: "zai")
    _ = store.setKey("fake-agnes-key-DO-NOT-LOG", for: "agnes")
    store.setFallbacks([
        RoutePair(providerID: "zai", model: "glm-5.3-flash"),
        RoutePair(providerID: "zai", model: "fixture-alternate-model"),
        RoutePair(providerID: "agnes", model: "agnes-3.0-flash"),
    ])
    store.setMain(providerID: "zai", model: "glm-5.3-flash")
    store.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", costPerCall: 0.001)
    store.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "fixture-alternate-model", costPerCall: 0.001)
    store.approve(endpoint: "https://apihub.agnes-ai.com/v1", model: "agnes-3.0-flash", costPerCall: 0.001)
    return store
}

// MARK: - OfflineTransport unit

func runOfflineTransportTests(_ t: RoutingRecorder) {
    let zai = makeZaiProfile()

    // Scripted 200 / 429 / 503 / 401 from the table.
    let ot = OfflineTransport()
    ot.script("glm-5.3-flash", MockResponse(code: 200, body: "ok-flash", retryAfter: nil))
    ot.script("rate", MockResponse(code: 429, body: "rate", retryAfter: 30))
    ot.script("unavail", MockResponse(code: 503, body: "unavail", retryAfter: 5))
    ot.script("noauth", MockResponse(code: 401, body: "unauthorized", retryAfter: nil))
    let r200 = ot.send(endpoint: zai.endpoint, model: "glm-5.3-flash", prompt: "p1", key: "k")
    t.check("ot-200", r200.code == 200 && r200.body == "ok-flash" && r200.retryAfter == nil, "\(r200)")
    t.check("ot-429", ot.send(endpoint: zai.endpoint, model: "rate", prompt: "p2", key: "k").code == 429)
    t.check("ot-503", ot.send(endpoint: zai.endpoint, model: "unavail", prompt: "p3", key: "k").code == 503)
    t.check("ot-401", ot.send(endpoint: zai.endpoint, model: "noauth", prompt: "p4", key: "k").code == 401)
    t.check("ot-unscripted-200", ot.send(endpoint: zai.endpoint, model: "other", prompt: "p5", key: nil).code == 200)
    t.check("ot-call-count", ot.calls.count == 5, "n=\(ot.calls.count)")

    // Sequence: deterministic queue then fall-through.
    let seq = OfflineTransport()
    seq.scriptSequence("m", [
        MockResponse(code: 429, body: "r1", retryAfter: nil),
        MockResponse(code: 429, body: "r2", retryAfter: nil),
        MockResponse(code: 200, body: "ok", retryAfter: nil),
    ])
    t.check("seq-1", seq.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "m", prompt: "p", key: "k").code == 429)
    t.check("seq-2", seq.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "m", prompt: "p", key: "k").code == 429)
    t.check("seq-3", seq.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "m", prompt: "p", key: "k").code == 200)
    t.check("seq-exhausted-fallthrough", seq.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "m", prompt: "p", key: "k").code == 200)

    // Call log: no prompt, no key, keyPresent Bool only.
    let logOT = OfflineTransport()
    logOT.script("glm-5.3-flash", MockResponse(code: 200, body: "ok", retryAfter: nil))
    _ = logOT.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", prompt: "UNIQUE-PROMPT-SHOULD-NOT-LOG", key: "UNIQUE-KEY-SHOULD-NOT-LOG")
    let dump = logOT.calls.map { "\($0)" }.joined(separator: ";")
    t.check("ot-log-no-prompt", !dump.contains("UNIQUE-PROMPT-SHOULD-NOT-LOG"), dump)
    t.check("ot-log-no-key", !dump.contains("UNIQUE-KEY-SHOULD-NOT-LOG"), dump)
    t.check("ot-log-keypresent", logOT.calls.first?.keyPresent == true)
    t.check("ot-log-endpoint", logOT.calls.first?.endpoint == "https://api.z.ai/api/coding/paas/v4")
    t.check("ot-log-model", logOT.calls.first?.model == "glm-5.3-flash")
    t.check("ot-log-nokeycase", {
        _ = logOT.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", prompt: "p", key: nil)
        return logOT.calls.last?.keyPresent == false
    }())

    // cancel() fails in-flight as cancelled (499), not the scripted 200.
    let cancelOT = OfflineTransport()
    cancelOT.script("m", MockResponse(code: 200, body: "should-not-deliver", retryAfter: nil))
    cancelOT.onSend = { [weak cancelOT] _, _ in cancelOT?.cancel() }
    let inFlight = cancelOT.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "m", prompt: "p", key: "k")
    t.check("ot-inflight-cancel", inFlight.code == OfflineTransport.cancelledCode && inFlight.body == "cancelled", "\(inFlight)")
    t.check("ot-inflight-not-200", inFlight.code != 200)
    t.check("ot-inflight-flag", cancelOT.calls.first?.cancelledInFlight == true)
    t.check("ot-after-cancel-refused", cancelOT.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "m", prompt: "p", key: "k").code == OfflineTransport.cancelledCode)
    t.check("ot-cancel-no-200-leak", cancelOT.calls.allSatisfy { $0.cancelledInFlight })

    // Bounded retryAfter: 30s script must not sleep 30s.
    let sleepOT = OfflineTransport()
    sleepOT.sleepOnRetryAfter = true
    sleepOT.script("m", MockResponse(code: 429, body: "rate", retryAfter: 30))
    let t0 = Date()
    _ = sleepOT.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "m", prompt: "p", key: "k")
    let dt = Date().timeIntervalSince(t0)
    t.check("ot-retryafter-bounded", dt < 0.25, "dt=\(dt)s (cap \(OfflineTransport.maxSleepSeconds)s)")
    t.check("ot-maxsleep-cap", OfflineTransport.maxSleepSeconds <= 0.05)

    // Default: no sleep at all.
    let nosleep = OfflineTransport()
    nosleep.script("m", MockResponse(code: 429, body: "rate", retryAfter: 30))
    let t1 = Date()
    _ = nosleep.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "m", prompt: "p", key: "k")
    t.check("ot-default-nosleep", Date().timeIntervalSince(t1) < 0.05, "dt=\(Date().timeIntervalSince(t1))")

    // Thread-safe parallel sends.
    let par = OfflineTransport()
    par.script("m", MockResponse(code: 200, body: "ok", retryAfter: nil))
    let group = DispatchGroup()
    let q = DispatchQueue(label: "routing.ot.par", attributes: .concurrent)
    for i in 0..<32 {
        group.enter()
        q.async {
            _ = par.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "m", prompt: "p\(i)", key: "k")
            group.leave()
        }
    }
    group.wait()
    t.check("ot-parallel-count", par.calls.count == 32, "n=\(par.calls.count)")
    t.check("ot-parallel-all-ok", par.calls.allSatisfy { !$0.cancelledInFlight })

    // Protocol conformance (compile + runtime).
    let asTransport: Transport = OfflineTransport()
    let asCancel: CancellableTransport = OfflineTransport()
    t.check("ot-conformance", asTransport is OfflineTransport && asCancel is OfflineTransport)
    t.check("ot-not-live-stub", !(asTransport is LiveTransportStub))

    // Source hygiene: no URLSession data task in the two owned runtime files.
    let here = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Sources/Bubble")
    for name in ["OfflineTransport.swift", "SoloDiveRuntime.swift"] {
        let s = (try? String(contentsOf: here.appendingPathComponent(name), encoding: .utf8)) ?? ""
        t.check("src-no-urlsession-call-\(name)", !s.contains("URLSession.shared") && !s.contains("URLSession(configuration"), name)
        t.check("src-no-datatask-\(name)", !s.contains("dataTask"), name)
    }
}

// MARK: - live(store:) still blocked

func runLiveStillBlockedTests(_ t: RoutingRecorder) {
    let tmp = RoutingTmp("live")
    let store = makePairStore(tmp)
    let rt = SoloDiveRuntime.live(store: store)

    t.check("live-stub-type", rt.route.transport is LiveTransportStub)
    t.check("live-not-offline", !(rt.route.transport is OfflineTransport))
    t.check("live-injected-nil", rt.injectedTransport == nil)
    t.check("live-not-offline-wired", !rt.isOfflineWired)

    let gen = rt.startGeneration()
    let out = rt.routeOnce(prompt: "p", generation: gen, stop: false)
    if case .blocked(let reason) = out {
        t.check("live-blocked-typed", reason == "live transport not authorized", reason)
    } else {
        t.check("live-blocked-typed", false, "\(out)")
    }

    // Direct stub send is still 599 fail-closed.
    let stubSend = (rt.route.transport as? LiveTransportStub)?.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "m", prompt: "p", key: "k")
    t.check("live-stub-599", stubSend?.code == 599 && stubSend?.body == "live transport not authorized", "\(String(describing: stubSend))")

    // Swarm default Single; analyze refuses.
    t.check("live-swarm-single", rt.swarm?.mode == .single)
    let syn = rt.swarmAnalyze(prompt: "p", authorizedAction: nil)
    t.check("live-swarm-blocked", syn.blocked == "mode=single", "\(syn)")
    t.check("live-makeSwarm-nil", rt.makeSwarmEngine(mode: .swarm, bindings: [], caps: SwarmCaps(), onToolWrite: { _ in true }) == nil)

    // Status: live transport not authorized (not offline, not unwired).
    let status = rt.integrationStatus
    t.check("live-status-live", status.contains("live transport not authorized"), status)
    t.check("live-status-not-offline", !status.contains("offline transport injected"))
    t.check("live-status-not-unwired", !status.contains("routing unavailable (runtime not wired)"))
    t.check("live-status-single", status.contains("Single default"))
}

// MARK: - offline(store:transport:) happy path + consent + budget

func runOfflineRuntimeTests(_ t: RoutingRecorder) {
    let tmp = RoutingTmp("rt")
    let store = makePairStore(tmp)
    let ot = OfflineTransport()
    ot.script("glm-5.3-flash", MockResponse(code: 200, body: "hello offline", retryAfter: nil))
    let rt = SoloDiveRuntime.offline(store: store, transport: ot)

    t.check("off-wired", rt.isOfflineWired)
    t.check("off-injected-same", rt.injectedTransport as? OfflineTransport === ot)
    t.check("off-not-live", !(rt.route.transport is LiveTransportStub))
    t.check("off-swarm-single", rt.swarm?.mode == .single)
    t.check("off-default-budget", rt.budget == OfflineBudget())
    t.check("off-costcap-default0", rt.route.costCap == 0)

    // Happy path: plan host, approved, keyed.
    let gen = rt.startGeneration()
    if case .ok(let p, let m, let text) = rt.routeOnce(prompt: "p", generation: gen, stop: false) {
        t.check("off-ok-primary", p == "zai" && m == "glm-5.3-flash" && text == "hello offline", "p=\(p) m=\(m)")
    } else {
        t.check("off-ok-primary", false, "gen=\(gen)")
    }
    t.check("off-one-send", ot.calls.count == 1, "n=\(ot.calls.count)")
    t.check("off-send-planhost", ot.calls.first?.endpoint == "https://api.z.ai/api/coding/paas/v4")

    // Consent still required: disabled main with no enabled fallback is not sent to.
    // (Pair store still has agnes enabled; a disabled main must not be the send target.)
    let disStore = ProviderStore(url: tmp.url("dis.json"), secrets: MockSecretStore(), home: URL(fileURLWithPath: tmp.root))
    disStore.upsert(makeZaiProfile())
    _ = disStore.setKey("fake-zai-key-DO-NOT-LOG", for: "zai")
    disStore.setMain(providerID: "zai", model: "glm-5.3-flash")
    disStore.setFallbacks([])
    disStore.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", costPerCall: 0.001)
    disStore.setEnabled("zai", false)
    let otDis = OfflineTransport()
    let rtDis = SoloDiveRuntime.offline(store: disStore, transport: otDis)
    let genDis = rtDis.startGeneration()
    let outDis = rtDis.routeOnce(prompt: "p", generation: genDis, stop: false)
    // Disabled-only store: typed blocked (no enabled providers) or exhausted; never ok, never a send.
    let refused: Bool = {
        switch outDis {
        case .exhausted, .blocked: return true
        default: return false
        }
    }()
    t.check("off-consent-disabled", refused && otDis.calls.isEmpty, "out=\(outDis) n=\(otDis.calls.count)")

    // Missing key on a fresh profile that is main: no send.
    let noKeyStore = ProviderStore(url: tmp.url("nokey.json"), secrets: MockSecretStore(), home: URL(fileURLWithPath: tmp.root))
    noKeyStore.upsert(makeZaiProfile())
    noKeyStore.setMain(providerID: "zai", model: "glm-5.3-flash")
    noKeyStore.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", costPerCall: 0.001)
    let otNK = OfflineTransport()
    let rtNK = SoloDiveRuntime.offline(store: noKeyStore, transport: otNK)
    let genNK = rtNK.startGeneration()
    if case .exhausted = rtNK.routeOnce(prompt: "p", generation: genNK, stop: false) {
        t.check("off-consent-nokey", otNK.calls.isEmpty)
    } else {
        t.check("off-consent-nokey", false, "\(otNK.calls)")
    }

    // Not approved: skipped, no send.
    let unStore = ProviderStore(url: tmp.url("un.json"), secrets: MockSecretStore(), home: URL(fileURLWithPath: tmp.root))
    unStore.upsert(makeZaiProfile())
    _ = unStore.setKey("fake-zai-key-DO-NOT-LOG", for: "zai")
    unStore.setMain(providerID: "zai", model: "glm-5.3-flash")
    // deliberately not approved
    let otUn = OfflineTransport()
    let rtUn = SoloDiveRuntime.offline(store: unStore, transport: otUn)
    let genUn = rtUn.startGeneration()
    if case .exhausted(let why) = rtUn.routeOnce(prompt: "p", generation: genUn, stop: false) {
        t.check("off-unapproved-skip", otUn.calls.isEmpty && why.contains("approved"), why)
    } else {
        t.check("off-unapproved-skip", false, "\(otUn.calls)")
    }

    // Budget applied to RouteEngine.
    let bud = OfflineBudget(maxSteps: 2, tokenCap: 111, costCap: 0.5, timeCapMs: 1234)
    let otB = OfflineTransport()
    otB.script("glm-5.3-flash", MockResponse(code: 429, body: "rate", retryAfter: nil))
    otB.script("fixture-alternate-model", MockResponse(code: 429, body: "rate", retryAfter: nil))
    otB.script("agnes-3.0-flash", MockResponse(code: 429, body: "rate", retryAfter: nil))
    let rtB = SoloDiveRuntime.offline(store: store, transport: otB, budget: bud)
    t.check("off-budget-stored", rtB.budget == bud)
    t.check("off-budget-attempts", rtB.route.maxTotalAttempts == 2, "attempts=\(rtB.route.maxTotalAttempts)")
    t.check("off-budget-cost", rtB.route.costCap == 0.5)
    let genB = rtB.startGeneration()
    if case .exhausted = rtB.routeOnce(prompt: "p", generation: genB, stop: false) {
        t.check("off-budget-bounded", otB.calls.count == 2, "n=\(otB.calls.count) models=\(otB.calls.map { $0.model })")
    } else {
        t.check("off-budget-bounded", false, "\(otB.calls)")
    }

    // swarmAnalyze on default offline runtime is Single-blocked (analyze-only).
    let syn = rt.swarmAnalyze(prompt: "p", authorizedAction: "should-not-run")
    t.check("off-swarm-analyze-blocked", syn.blocked == "mode=single", "\(syn)")

    // Status string.
    let status = rt.integrationStatus
    t.check("off-status-offline", status.contains("offline transport injected (no network)"), status)
    t.check("off-status-not-live", !status.contains("live transport not authorized"))
    t.check("off-status-not-unwired", !status.contains("routing unavailable (runtime not wired)"))
    t.check("off-status-single", status.contains("Single default"))
}

// MARK: - Route behaviors required by the mission (through offline runtime)

func runRouteMissionTests(_ t: RoutingRecorder) {
    let tmp = RoutingTmp("route")
    let store = makePairStore(tmp)

    // 429 on main → next pair (no same-model retry).
    let ot429 = OfflineTransport()
    ot429.script("glm-5.3-flash", MockResponse(code: 429, body: "rate", retryAfter: 30))
    ot429.script("fixture-alternate-model", MockResponse(code: 200, body: "alternate-ok", retryAfter: nil))
    let rt429 = SoloDiveRuntime.offline(store: store, transport: ot429)
    let gen429 = rt429.startGeneration()
    if case .ok(_, let m, let text) = rt429.routeOnce(prompt: "p", generation: gen429, stop: false) {
        let flash = ot429.calls.filter { $0.model == "glm-5.3-flash" }.count
        t.check("route-429-next-pair", m != "glm-5.3-flash" && flash == 1 && text == "alternate-ok", "m=\(m) flash=\(flash) text=\(text)")
    } else {
        t.check("route-429-next-pair", false, "\(ot429.calls)")
    }

    // 503 also goes to next pair.
    let ot503 = OfflineTransport()
    ot503.script("glm-5.3-flash", MockResponse(code: 503, body: "unavail", retryAfter: 5))
    ot503.script("fixture-alternate-model", MockResponse(code: 200, body: "alternate-503-fall", retryAfter: nil))
    let rt503 = SoloDiveRuntime.offline(store: store, transport: ot503)
    let gen503 = rt503.startGeneration()
    if case .ok(_, let m, _) = rt503.routeOnce(prompt: "p", generation: gen503, stop: false) {
        t.check("route-503-next-pair", m != "glm-5.3-flash", "m=\(m)")
    } else {
        t.check("route-503-next-pair", false, "\(ot503.calls)")
    }

    // 401: exactly one call, authStop, no fallback spend.
    let ot401 = OfflineTransport()
    ot401.script("glm-5.3-flash", MockResponse(code: 401, body: "unauthorized", retryAfter: nil))
    let rt401 = SoloDiveRuntime.offline(store: store, transport: ot401)
    let gen401 = rt401.startGeneration()
    if case .authStop(let p, let c) = rt401.routeOnce(prompt: "p", generation: gen401, stop: false) {
        t.check("route-401-one-call", c == 401 && p == "zai" && ot401.calls.count == 1, "p=\(p) c=\(c) n=\(ot401.calls.count)")
    } else {
        t.check("route-401-one-call", false, "\(ot401.calls)")
    }

    // 403: same stop semantics.
    let ot403 = OfflineTransport()
    ot403.script("glm-5.3-flash", MockResponse(code: 403, body: "forbidden", retryAfter: nil))
    let rt403 = SoloDiveRuntime.offline(store: store, transport: ot403)
    let gen403 = rt403.startGeneration()
    if case .authStop(_, let c) = rt403.routeOnce(prompt: "p", generation: gen403, stop: false) {
        t.check("route-403-stop", c == 403 && ot403.calls.count == 1)
    } else {
        t.check("route-403-stop", false, "\(ot403.calls)")
    }

    // stop=true never sends.
    let otStop = OfflineTransport()
    let rtStop = SoloDiveRuntime.offline(store: store, transport: otStop)
    let genStop = rtStop.startGeneration()
    if case .cancelled = rtStop.routeOnce(prompt: "p", generation: genStop, stop: true) {
        t.check("route-stop-no-send", otStop.calls.isEmpty)
    } else {
        t.check("route-stop-no-send", false)
    }

    // Unapproved enabled provider in the explicit chain is never sent to.
    let rogue = makeRogueProfile(id: "rogue")
    store.upsert(rogue)
    _ = store.setKey("fake-rogue-key-DO-NOT-LOG", for: "rogue")
    var fb = store.store.fallbacks
    fb.append(RoutePair(providerID: "rogue", model: "rogue-model"))
    store.setFallbacks(fb)
    let otNA = OfflineTransport()
    otNA.script("glm-5.3-flash", MockResponse(code: 200, body: "ok", retryAfter: nil))
    let rtNA = SoloDiveRuntime.offline(store: store, transport: otNA, budget: OfflineBudget(maxSteps: 6, tokenCap: 20_000, costCap: 0.01, timeCapMs: 5_000))
    let genNA = rtNA.startGeneration()
    if case .ok = rtNA.routeOnce(prompt: "p", generation: genNA, stop: false) {
        t.check("route-unapproved-skipped", otNA.calls.allSatisfy { !$0.endpoint.contains("evil.example.com") }, "eps=\(otNA.calls.map { $0.endpoint })")
    } else {
        t.check("route-unapproved-skipped", false, "\(otNA.calls)")
    }

    // costCap = 0: non-plan refused before send even with both opt-ins + approval + key.
    let costStore = ProviderStore(url: tmp.url("cost.json"), secrets: MockSecretStore(), home: URL(fileURLWithPath: tmp.root))
    let nonPlan = ProviderProfile(
        id: "np", name: "Non-plan fake", enabled: true,
        endpoint: "https://offline.example/v1", models: ["np-model"],
        defaultModel: "np-model", paidOptIn: true, externalOptIn: true,
        keyService: "provider.np", needsKey: false,
        lastError: nil, lastFallbackReason: nil, activeRoute: nil
    )
    costStore.upsert(nonPlan)
    _ = costStore.setKey("fake-np-key-DO-NOT-LOG", for: "np")
    costStore.setMain(providerID: "np", model: "np-model")
    costStore.approve(endpoint: "https://offline.example/v1", model: "np-model", costPerCall: 0.01)
    let otCost = OfflineTransport()
    otCost.script("np-model", MockResponse(code: 200, body: "should-not-send", retryAfter: nil))
    let rtCost = SoloDiveRuntime.offline(store: costStore, transport: otCost) // default costCap 0
    let genCost = rtCost.startGeneration()
    if case .exhausted(let why) = rtCost.routeOnce(prompt: "p", generation: genCost, stop: false) {
        t.check("route-costcap0-refused", otCost.calls.isEmpty, why)
        t.check("route-costcap0-why", why.contains("paid") || why.contains("cost") || why.contains("unapproved"), why)
    } else {
        t.check("route-costcap0-refused", false, "\(otCost.calls)")
    }

    // Same non-plan with costCap > 0 is allowed (still offline, still no network).
    let otPay = OfflineTransport()
    otPay.script("np-model", MockResponse(code: 200, body: "np-ok", retryAfter: nil))
    let rtPay = SoloDiveRuntime.offline(store: costStore, transport: otPay, budget: OfflineBudget(maxSteps: 3, tokenCap: 1_000, costCap: 0.5, timeCapMs: 2_000))
    let genPay = rtPay.startGeneration()
    if case .ok(_, let m, let text) = rtPay.routeOnce(prompt: "p", generation: genPay, stop: false) {
        t.check("route-costcap-positive-ok", m == "np-model" && text == "np-ok" && otPay.calls.count == 1)
    } else {
        t.check("route-costcap-positive-ok", false, "\(otPay.calls)")
    }
}

// MARK: - Cancel mid-run + cancel after planner

func runCancelTests(_ t: RoutingRecorder) {
    let tmp = RoutingTmp("cancel")

    // Single-pair store: cancel during first send → .cancelled, one call, no 200.
    let single = ProviderStore(url: tmp.url("single.json"), secrets: MockSecretStore(), home: URL(fileURLWithPath: tmp.root))
    single.upsert(makeZaiProfile())
    _ = single.setKey("fake-zai-key-DO-NOT-LOG", for: "zai")
    single.setMain(providerID: "zai", model: "glm-5.3-flash")
    single.setFallbacks([])
    single.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", costPerCall: 0.001)

    let otMid = OfflineTransport()
    otMid.script("glm-5.3-flash", MockResponse(code: 200, body: "should-not-deliver", retryAfter: nil))
    otMid.onSend = { [weak otMid] _, _ in otMid?.cancel() }
    let rtMid = SoloDiveRuntime.offline(store: single, transport: otMid)
    let genMid = rtMid.startGeneration()
    let outMid = rtMid.routeOnce(prompt: "p", generation: genMid, stop: false)
    if case .cancelled = outMid {
        t.check("midrun-cancel-typed", true)
    } else {
        t.check("midrun-cancel-typed", false, "\(outMid)")
    }
    t.check("midrun-one-call", otMid.calls.count == 1, "n=\(otMid.calls.count)")
    t.check("midrun-no-200", otMid.calls.allSatisfy { $0.cancelledInFlight })
    t.check("midrun-transport-cancelled", otMid.isCancelled)

    // Multi-pair: cancel on first send; later pairs also refused; outcome still .cancelled.
    let multi = makePairStore(tmp)
    let otMulti = OfflineTransport()
    otMulti.onSend = { [weak otMulti] _, _ in otMulti?.cancel() }
    let rtMulti = SoloDiveRuntime.offline(store: multi, transport: otMulti)
    let genMulti = rtMulti.startGeneration()
    if case .cancelled = rtMulti.routeOnce(prompt: "p", generation: genMulti, stop: false) {
        t.check("midrun-multi-cancel", true)
    } else {
        t.check("midrun-multi-cancel", false, "\(otMulti.calls)")
    }
    t.check("midrun-multi-no-200", otMulti.calls.allSatisfy { $0.cancelledInFlight }, "n=\(otMulti.calls.count)")
    t.check("midrun-never-ok-body", otMulti.calls.isEmpty || otMulti.isCancelled)

    // cancelAll on the runtime also cancels the offline transport and bumps generation.
    let otCA = OfflineTransport()
    let rtCA = SoloDiveRuntime.offline(store: single, transport: otCA)
    let genCA = rtCA.startGeneration()
    rtCA.cancelAll()
    let outCA = rtCA.routeOnce(prompt: "p", generation: genCA, stop: false)
    if case .cancelled = outCA {
        t.check("cancelall-stales-run", true)
    } else {
        t.check("cancelall-stales-run", false, "\(outCA)")
    }
    t.check("cancelall-transport", otCA.isCancelled)

    // Swarm: cancel after planner → no reviewer, no action, planner 200 kept.
    let store = makePairStore(tmp)
    let otPlan = OfflineTransport()
    otPlan.script("glm-5.3-flash", MockResponse(code: 200, body: "planner north", retryAfter: nil))
    otPlan.script("agnes-3.0-flash", MockResponse(code: 200, body: "reviewer south", retryAfter: nil))
    otPlan.cancelAfterCompletedSends = 1
    let rtPlan = SoloDiveRuntime.offline(store: store, transport: otPlan, budget: OfflineBudget(maxSteps: 6, tokenCap: 50_000, costCap: 10, timeCapMs: 5000))
    var actionCalled = false
    let swarm = rtPlan.makeSwarmEngine(
        mode: .swarm,
        bindings: [
            SwarmRoleBinding(role: .planner, providerID: "zai", model: "glm-5.3-flash", enabled: true),
            SwarmRoleBinding(role: .reviewer, providerID: "agnes", model: "agnes-3.0-flash", enabled: true),
        ],
        caps: SwarmCaps(maxParallel: 2, maxSteps: 4, tokenCap: 50_000, timeCapMs: 5_000, costCap: 10.0),
        onToolWrite: { _ in actionCalled = true; return true }
    )
    t.check("swarm-engine-built", swarm != nil)
    let syn = swarm?.orchestrate(prompt: "p", authorizedAction: "must-not-write")
    // SwarmEngine post-send token check stales the planner branch even on a 200 wire.
    // Contract under test: cancel after planner → no reviewer send, no authorized action.
    t.check("planner-then-cancel", syn?.cancelled == true, "\(String(describing: syn))")
    t.check("planner-only-used", (syn?.usedModels ?? []).contains("agnes/agnes-3.0-flash") == false, "used=\(String(describing: syn?.usedModels))")
    t.check("no-action-after-planner", actionCalled == false)
    t.check("swarm-one-call", otPlan.calls.count == 1, "n=\(otPlan.calls.count)")
    t.check("swarm-planner-model", otPlan.calls.first?.model == "glm-5.3-flash")
    t.check("no-toolwrites", swarm?.toolWrites.isEmpty == true)
    t.check("planner-200-not-leaked-to-reviewer", otPlan.calls.allSatisfy { $0.model != "agnes-3.0-flash" })
}

// MARK: - Swarm 429 planner → reviewer

func runSwarmTests(_ t: RoutingRecorder) {
    let tmp = RoutingTmp("swarm")
    let store = makePairStore(tmp)
    let ot = OfflineTransport()
    ot.script("glm-5.3-flash", MockResponse(code: 429, body: "rate", retryAfter: 5))
    ot.script("agnes-3.0-flash", MockResponse(code: 200, body: "reviewer only", retryAfter: nil))
    let rt = SoloDiveRuntime.offline(store: store, transport: ot, budget: OfflineBudget(maxSteps: 6, tokenCap: 50_000, costCap: 10, timeCapMs: 5000))
    let swarm = rt.makeSwarmEngine(
        mode: .swarm,
        bindings: [
            SwarmRoleBinding(role: .planner, providerID: "zai", model: "glm-5.3-flash", enabled: true),
            SwarmRoleBinding(role: .reviewer, providerID: "agnes", model: "agnes-3.0-flash", enabled: true),
        ],
        caps: SwarmCaps(maxParallel: 2, maxSteps: 4, tokenCap: 50_000, timeCapMs: 5_000, costCap: 10.0),
        onToolWrite: { _ in false }
    )
    let syn = swarm?.orchestrate(prompt: "p", authorizedAction: nil)
    t.check("swarm-429-planner-to-reviewer", syn?.usedModels == ["agnes/agnes-3.0-flash"], "used=\(String(describing: syn?.usedModels))")
    t.check("swarm-429-not-cancelled", syn?.cancelled == false)
    t.check("swarm-429-two-calls", ot.calls.count == 2, "n=\(ot.calls.count)")
    t.check("swarm-429-models", ot.calls.map { $0.model } == ["glm-5.3-flash", "agnes-3.0-flash"], "\(ot.calls.map { $0.model })")
    t.check("swarm-429-no-tool", swarm?.toolWrites.isEmpty == true)
    t.check("swarm-429-reviewer-text", syn?.text == "reviewer only", "text=\(syn?.text ?? "nil")")

    // Reverse: reviewer-scripted 429, planner ok — planner still first.
    let otRev = OfflineTransport()
    otRev.script("glm-5.3-flash", MockResponse(code: 200, body: "planner ok", retryAfter: nil))
    otRev.script("agnes-3.0-flash", MockResponse(code: 429, body: "rate", retryAfter: 5))
    let rtRev = SoloDiveRuntime.offline(store: store, transport: otRev, budget: OfflineBudget(maxSteps: 6, tokenCap: 50_000, costCap: 10, timeCapMs: 5000))
    let swarmRev = rtRev.makeSwarmEngine(
        mode: .swarm,
        bindings: [
            SwarmRoleBinding(role: .planner, providerID: "zai", model: "glm-5.3-flash", enabled: true),
            SwarmRoleBinding(role: .reviewer, providerID: "agnes", model: "agnes-3.0-flash", enabled: true),
        ],
        caps: SwarmCaps(maxParallel: 2, maxSteps: 4, tokenCap: 50_000, timeCapMs: 5_000, costCap: 10.0),
        onToolWrite: { _ in false }
    )
    let synRev = swarmRev?.orchestrate(prompt: "p", authorizedAction: nil)
    t.check("swarm-reverse-planner-ok", synRev?.usedModels == ["zai/glm-5.3-flash"], "used=\(String(describing: synRev?.usedModels))")
    t.check("swarm-reverse-text", synRev?.text == "planner ok")

    // Both 429 → no ok branches, no action.
    let otBoth = OfflineTransport()
    otBoth.script("glm-5.3-flash", MockResponse(code: 429, body: "rate", retryAfter: nil))
    otBoth.script("agnes-3.0-flash", MockResponse(code: 503, body: "unavail", retryAfter: nil))
    let rtBoth = SoloDiveRuntime.offline(store: store, transport: otBoth, budget: OfflineBudget(maxSteps: 6, tokenCap: 50_000, costCap: 10, timeCapMs: 5000))
    var actionBoth = false
    let swarmBoth = rtBoth.makeSwarmEngine(
        mode: .swarm,
        bindings: [
            SwarmRoleBinding(role: .planner, providerID: "zai", model: "glm-5.3-flash", enabled: true),
            SwarmRoleBinding(role: .reviewer, providerID: "agnes", model: "agnes-3.0-flash", enabled: true),
        ],
        caps: SwarmCaps(maxParallel: 2, maxSteps: 4, tokenCap: 50_000, timeCapMs: 5_000, costCap: 10.0),
        onToolWrite: { _ in actionBoth = true; return true }
    )
    let synBoth = swarmBoth?.orchestrate(prompt: "p", authorizedAction: "no")
    t.check("swarm-both-fail-no-action", actionBoth == false)
    t.check("swarm-both-fail-blocked", synBoth?.blocked == "no coordinator auth for action" || synBoth?.usedModels.isEmpty == true, "\(String(describing: synBoth))")
    t.check("swarm-both-calls", otBoth.calls.count == 2)
}

// MARK: - Privacy: keys not in JSON, not in logs

func runPrivacyTests(_ t: RoutingRecorder) {
    let tmp = RoutingTmp("priv")
    let store = makePairStore(tmp)
    let ot = OfflineTransport()
    ot.script("glm-5.3-flash", MockResponse(code: 200, body: "ok", retryAfter: nil))
    let rt = SoloDiveRuntime.offline(store: store, transport: ot)
    let gen = rt.startGeneration()
    _ = rt.routeOnce(prompt: "UNIQUE-PROMPT-JSON", generation: gen, stop: false)

    let raw = (try? String(contentsOf: store.url, encoding: .utf8)) ?? ""
    t.check("json-no-zai-key", !raw.contains("fake-zai-key-DO-NOT-LOG"), "store json")
    t.check("json-no-agnes-key", !raw.contains("fake-agnes-key-DO-NOT-LOG"))
    t.check("json-no-prompt", !raw.contains("UNIQUE-PROMPT-JSON"))
    t.check("json-has-profiles", raw.contains("zai") && raw.contains("api.z.ai"), "json exists \(raw.count)")

    let dump = ot.calls.map { "\($0)" }.joined(separator: ";")
    t.check("log-no-zai-key", !dump.contains("fake-zai-key-DO-NOT-LOG"), dump)
    t.check("log-no-prompt", !dump.contains("UNIQUE-PROMPT-JSON"))
    t.check("log-keypresent-true", ot.calls.first?.keyPresent == true)

    // Keychain mock holds the key; store JSON must not.
    if let mock = store.secrets as? MockSecretStore {
        t.check("mock-has-key", mock.dict.values.contains("fake-zai-key-DO-NOT-LOG"))
        t.check("mock-account-shape", mock.dict.keys.allSatisfy {
            $0.hasPrefix("provider.") || $0.hasPrefix("provider-binding.")
        } && mock.dict[ProviderStore.endpointBindingAccount("zai")] == store.profile("zai")?.endpoint)
    } else {
        t.check("mock-has-key", false, "not mock secrets")
    }
}

// MARK: - Status strings (three distinct) + settings UI

func runStatusTests(_ t: RoutingRecorder) {
    let tmp = RoutingTmp("status")
    let store = makePairStore(tmp)
    let snap = AgentRuntimeSnapshot(supported:false,blocked:true,zAIModel:"private-runtime-fixture",fallbackChainJSON:nil,reason:"private-reason-fixture")

    // Unwired static text.
    let unwired = SoloDiveRuntime.integrationStatusText
    t.check("status-unwired", unwired.contains("routing unavailable (runtime not wired)"), unwired)
    t.check("status-unwired-not-live", !unwired.contains("live transport not authorized"))
    t.check("status-unwired-not-offline", !unwired.contains("offline transport injected"))
    t.check("status-unwired-agent", unwired.contains("Agent! concurrent unsupported"))

    // statusText(for: nil) matches static.
    t.check("status-nil-runtime", SoloDiveRuntime.statusText(for: nil) == unwired)

    // Live.
    let liveRT = SoloDiveRuntime.live(store: store)
    let liveStatus = SoloDiveRuntime.statusText(for: liveRT)
    t.check("status-live", liveStatus.contains("live transport not authorized"), liveStatus)
    t.check("status-live-not-offline", !liveStatus.contains("offline transport injected"))
    t.check("status-live-not-unwired", !liveStatus.contains("routing unavailable (runtime not wired)"))

    // Offline.
    let offRT = SoloDiveRuntime.offline(store: store, transport: OfflineTransport())
    let offStatus = SoloDiveRuntime.statusText(for: offRT)
    t.check("status-offline", offStatus.contains("offline transport injected (no network)"), offStatus)
    t.check("status-offline-not-live", !offStatus.contains("live transport not authorized"))
    t.check("status-offline-not-unwired", !offStatus.contains("routing unavailable (runtime not wired)"))
    t.check("status-offline-no-urlsession", !offStatus.lowercased().contains("urlsession"))

    // Three strings are pairwise distinct on the load-bearing suffix.
    t.check("status-three-distinct",
            unwired.contains("routing unavailable (runtime not wired)")
            && liveStatus.contains("live transport not authorized")
            && offStatus.contains("offline transport injected (no network)"))

    // Settings window: nil runtime → unwired.
    let uiNil = ProviderSettingsWindowController(store: store, agentSnap: snap)
    t.check("ui-configured-awaits-per-run-consent", uiNil.integrationField.stringValue.contains("Configured text providers ask before sending"), uiNil.integrationField.stringValue)
    t.check("ui-unwired-not-live", !uiNil.integrationField.stringValue.contains("live transport not authorized"))
    t.check("ui-agent-blocked", uiNil.agentField.stringValue.contains("unavailable"))

    // Settings window: offline runtime → offline injected.
    let uiOff = ProviderSettingsWindowController(store: store, agentSnap: snap)
    uiOff.runtime = offRT
    uiOff.refresh()
    t.check("ui-offline", uiOff.integrationField.stringValue.contains("offline transport injected (no network)"), uiOff.integrationField.stringValue)
    t.check("ui-offline-not-unwired", !uiOff.integrationField.stringValue.contains("routing unavailable (runtime not wired)"))

    // Settings window: live runtime → live not authorized.
    let uiLive = ProviderSettingsWindowController(store: store, agentSnap: snap)
    uiLive.runtime = liveRT
    uiLive.refresh()
    t.check("ui-live", uiLive.integrationField.stringValue.contains("live transport not authorized"), uiLive.integrationField.stringValue)
    t.check("ui-live-not-offline", !uiLive.integrationField.stringValue.contains("offline transport injected"))

    t.check("ui-keychain-note", uiOff.statusField.stringValue.contains("macOS Keychain"))
    t.check("ui-live-test-plain-status",uiNil.liveTestStatus.stringValue.contains("unavailable") && !uiNil.liveTestStatus.isEditable && !uiNil.liveTestStatus.isBezeled && uiNil.liveTestStatus.target == nil && uiNil.liveTestStatus.action == nil)
    t.check("ui-no-runtime-model-or-reason", !uiNil.agentField.stringValue.contains("private-"))
    #if AGENT_TEST
    let visualTmp=RoutingTmp("advanced-visual")
    let vstore=ProviderStore(url:visualTmp.url("providers.json"),secrets:MockSecretStore(),home:URL(fileURLWithPath:visualTmp.root))
    let wc=ProviderSettingsWindowController(store:vstore,agentSnap:snap)
    func checkGeometry(_ label:String) {
        wc.qaLayout()
        let views=wc.qaBody.subviews.filter{!$0.isHidden}
        t.check("advanced-\(label)-bounds",views.allSatisfy{wc.qaBody.bounds.contains($0.frame)})
        t.check("advanced-\(label)-no-overlap",views.enumerated().allSatisfy{i,a in views.dropFirst(i+1).allSatisfy{!a.frame.intersects($0.frame)}})
        t.check("advanced-\(label)-not-visible",wc.window?.isVisible==false)
        t.check("advanced-\(label)-save-visible-footer",wc.qaSaveButton.superview === wc.window?.contentView && wc.qaSaveButton.frame.maxY < wc.qaScroll.frame.minY)
        t.check("advanced-\(label)-discard-footer",wc.qaDiscardButton.superview === wc.window?.contentView && !wc.qaDiscardButton.frame.intersects(wc.qaSaveButton.frame))
    }
    func render(_ label:String,dark:Bool,edit:Bool=false) {
        guard let win=wc.window,let cv=win.contentView,let dir=ProcessInfo.processInfo.environment["SOLODIVE_QA_DIR"] else{return}
        win.appearance=NSAppearance(named:dark ? .darkAqua : .aqua)
        cv.layoutSubtreeIfNeeded()
        let y=edit ? wc.qaEditHeading.frame.minY-10 : 0
        wc.qaScroll.contentView.scroll(to:NSPoint(x:0,y:max(0,y)))
        wc.qaScroll.reflectScrolledClipView(wc.qaScroll.contentView)
        let chrome=cv.superview ?? cv
        guard let rep=chrome.bitmapImageRepForCachingDisplay(in:chrome.bounds) else{t.check("advanced-render-\(label)",false);return}
        win.appearance?.performAsCurrentDrawingAppearance{chrome.cacheDisplay(in:chrome.bounds,to:rep)}
        let png=rep.representation(using:.png,properties:[:])
        if let png { try? png.write(to:URL(fileURLWithPath:dir).appendingPathComponent("advanced-\(label).png")) }
        t.check("advanced-render-\(label)",(png?.count ?? 0)>3000)
    }
    checkGeometry("empty")
    t.check("advanced-empty-no-blank-tables",wc.qaProfileScroll.isHidden && wc.qaBackupScroll.isHidden && wc.qaEditHeading.isHidden)
    render("empty-light",dark:false)
    var example=makeZaiProfile();example.id="example-a";example.name="Example AI";example.endpoint="https://example-a.invalid/v1";example.models=["sample-main","sample-backup"];example.defaultModel="sample-main";example.keyService="provider.example-a"
    var other=makeAgnesProfile();other.id="example-b";other.name="Another AI";other.endpoint="https://example-b.invalid/v1";other.models=["sample-other"];other.defaultModel="sample-other";other.keyService="provider.example-b"
    vstore.upsert(example);vstore.upsert(other)
    vstore.setMain(providerID:example.id,model:"sample-main")
    vstore.setFallbacks([RoutePair(providerID:example.id,model:"sample-backup"),RoutePair(providerID:other.id,model:"sample-other")])
    wc.refresh();wc.window?.setContentSize(NSSize(width:580,height:690));checkGeometry("populated")
    t.check("advanced-real-row-count",wc.tableView.numberOfRows==2 && wc.fallbackTable.numberOfRows==2)
    t.check("advanced-list-height-compact",wc.qaProfileScroll.frame.height<130 && wc.qaBackupScroll.frame.height<130)
    t.check("advanced-key-never-presented",wc.keyField.stringValue.isEmpty)
    t.check("advanced-selected-editor",wc.nameField.stringValue=="Example AI")
    wc.tableView.selectRowIndexes(IndexSet(integer:1),byExtendingSelection:false)
    t.check("advanced-keyboard-selection-editor",wc.nameField.stringValue=="Another AI")
    wc.tableView.selectRowIndexes(IndexSet(integer:0),byExtendingSelection:false)
    wc.nameField.stringValue="Unsaved name"
    wc.keyField.stringValue="synthetic-discard"
    wc.extCheck.state = .on
    wc.qaChangePermission()
    t.check("advanced-permission-does-not-save-unsaved-fields",vstore.profile(example.id)?.name=="Example AI" && wc.nameField.stringValue=="Unsaved name" && wc.keyField.stringValue=="synthetic-discard")
    t.check("advanced-permission-explicit-only",vstore.profile(example.id)?.externalOptIn==true && (vstore.secrets as? MockSecretStore)?.dict.isEmpty==true)
    wc.qaDiscard()
    t.check("advanced-discard-restores-editor-not-permission",wc.nameField.stringValue=="Example AI" && wc.keyField.stringValue.isEmpty && vstore.profile(example.id)?.externalOptIn==true)
    wc.extCheck.state = .off
    wc.qaChangePermission()
    t.check("advanced-revoke-immediately",vstore.profile(example.id)?.externalOptIn==false)
    render("populated-light",dark:false);render("populated-dark",dark:true)
    render("populated-edit-light",dark:false,edit:true)
    wc.window?.setContentSize(NSSize(width:380,height:580));checkGeometry("narrow")
    render("narrow-dark",dark:true);render("narrow-edit-dark",dark:true,edit:true)
    #endif
}

// MARK: - Entry

func routingMain() -> Int32 {
    let t = RoutingRecorder()
    runOfflineTransportTests(t)
    runLiveStillBlockedTests(t)
    runOfflineRuntimeTests(t)
    runRouteMissionTests(t)
    runCancelTests(t)
    runSwarmTests(t)
    runPrivacyTests(t)
    runStatusTests(t)

    print("PASS=\(t.passes) FAIL=\(t.failures.count) \(t.failures)")
    print("WORKER=LANE-ROUTING")
    return t.ok ? 0 : 1
}
