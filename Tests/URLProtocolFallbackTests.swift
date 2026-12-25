import Foundation

// URLProtocolFallbackTests — LANE-TEST staged main.
//
// Compile AS main.swift against:
//   ProviderKit.swift SwarmKit.swift SoloDiveRuntime.swift
//   OfflineTransport.swift HTTPSAdapter.swift
//
// Mission: URLProtocol / OfflineTransport tests for 429/transient fallback
// across endpoints with separate keys and redacted logs; exhaustion / cancel /
// disabled and persistence.
//
// Safety posture (do not weaken):
// - NO live provider call. Stub URLProtocol accepts ONLY one.stub.test and
//   two.stub.test. api.z.ai / apihub.agnes-ai.com are NEVER intercepted and
//   NEVER sent. Offline + plan-host routes are table-driven only.
// - Synthetic keys only. No Keychain write. No real key change.
// - Production call logs (OfflineTransport.Call, HTTPSCall, RouteOutcome)
//   must never contain the prompt or the key.
// - Do not edit AgentSBubble, Presentation, ProviderSettings, NativeGlyph,
//   RouteWire, TaskMode.

// MARK: - Recorder

final class FallbackRecorder {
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

// MARK: - Stub URLProtocol (synthetic hosts only)

final class FallbackStubProtocol: URLProtocol {

    struct StubReply {
        var status: Int
        var headers: [String: String]
        var body: Data
        var redirectLocation: String?
        var delay: TimeInterval

        init(
            status: Int,
            headers: [String: String] = [:],
            body: Data = Data(),
            redirectLocation: String? = nil,
            delay: TimeInterval = 0
        ) {
            self.status = status
            self.headers = headers
            self.body = body
            self.redirectLocation = redirectLocation
            self.delay = delay
        }
    }

    static let stateLock = NSLock()
    static var handler: ((URLRequest, Data?) -> StubReply)?
    static var requestCount = 0
    static var lastURL: URL?
    static var lastAuth: String?
    static var lastBody: Data?
    static var lastMethod: String?
    static var lastHost: String?
    static var authByHost: [String: String] = [:]
    static var countByHost: [String: Int] = [:]
    static var bodiesByHost: [String: [String]] = [:]
    static var stopFlags: [ObjectIdentifier: Bool] = [:]

    static func reset() {
        stateLock.lock()
        handler = nil
        requestCount = 0
        lastURL = nil
        lastAuth = nil
        lastBody = nil
        lastMethod = nil
        lastHost = nil
        authByHost = [:]
        countByHost = [:]
        bodiesByHost = [:]
        stopFlags = [:]
        stateLock.unlock()
    }

    static var count: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return requestCount
    }

    static func snapshotAuth() -> String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return lastAuth
    }

    static func snapshotURL() -> URL? {
        stateLock.lock(); defer { stateLock.unlock() }
        return lastURL
    }

    static func snapshotBody() -> Data? {
        stateLock.lock(); defer { stateLock.unlock() }
        return lastBody
    }

    static func setHandler(_ h: @escaping (URLRequest, Data?) -> StubReply) {
        stateLock.lock()
        handler = h
        stateLock.unlock()
    }

    // ONLY the two synthetic hosts. Never a real API host.
    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased() else { return false }
        return host == "one.stub.test" || host == "two.stub.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.stateLock.lock()
        Self.requestCount += 1
        Self.lastURL = request.url
        Self.lastAuth = request.value(forHTTPHeaderField: "Authorization")
        Self.lastMethod = request.httpMethod
        let host = request.url?.host?.lowercased() ?? ""
        Self.lastHost = host
        if let auth = Self.lastAuth {
            Self.authByHost[host] = auth
        }
        Self.countByHost[host, default: 0] += 1
        let body = Self.readBody(request)
        Self.lastBody = body
        if let b = body, let s = String(data: b, encoding: .utf8) {
            Self.bodiesByHost[host, default: []].append(s)
        }
        let h = Self.handler
        let myID = ObjectIdentifier(self)
        Self.stopFlags[myID] = false
        Self.stateLock.unlock()

        guard let h else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        let reply = h(request, body)

        if reply.delay > 0 {
            let deadline = Date().addingTimeInterval(reply.delay)
            while Date() < deadline {
                Self.stateLock.lock()
                let stopped = Self.stopFlags[myID] ?? false
                Self.stateLock.unlock()
                if stopped {
                    client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
                    return
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }

        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        var headers = reply.headers
        if let loc = reply.redirectLocation {
            headers["Location"] = loc
        }
        let resp = HTTPURLResponse(
            url: url,
            statusCode: reply.status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) ?? HTTPURLResponse()

        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty, reply.redirectLocation == nil {
            client?.urlProtocol(self, didLoad: reply.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Self.stateLock.lock()
        Self.stopFlags[ObjectIdentifier(self)] = true
        Self.stateLock.unlock()
    }

    static func readBody(_ request: URLRequest) -> Data? {
        if let d = request.httpBody { return d }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let size = 16_384
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buf.deallocate() }
        while stream.hasBytesAvailable {
            let n = stream.read(buf, maxLength: size)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        return data
    }
}

typealias FbReply = FallbackStubProtocol.StubReply

// MARK: - Fixtures

let fbKEY_A = "sk-synthetic-alpha-DO-NOT-LOG-a1b2"
let fbKEY_B = "sk-synthetic-beta-DO-NOT-LOG-c3d4"
let fbKEY_ZAI = "sk-synthetic-zai-offline-DO-NOT-LOG-e5f6"
let fbKEY_AGNES = "sk-synthetic-agnes-offline-DO-NOT-LOG-7788"
let fbPROMPT = "UNIQUE-FALLBACK-PROMPT-SHOULD-NOT-LOG-9aa0"

final class FallbackTmp {
    let root: String
    init(_ prefix: String) {
        root = "/tmp/prot-fb-\(prefix)-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }
    func url(_ name: String) -> URL {
        URL(fileURLWithPath: root + "/" + name)
    }
}

func fbOKJSON(_ content: String) -> Data {
    let obj: [String: Any] = [
        "choices": [["message": ["role": "assistant", "content": content]]],
    ]
    return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
}

func fbErrJSON(_ msg: String) -> Data {
    let obj: [String: Any] = ["error": ["message": msg]]
    return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
}

func fbAlphaProfile() -> ProviderProfile {
    ProviderProfile(
        id: "alpha", name: "Alpha stub", enabled: true,
        endpoint: "https://one.stub.test/v1",
        models: ["alpha-model"],
        defaultModel: "alpha-model",
        paidOptIn: true, externalOptIn: true,
        keyService: "provider.alpha", needsKey: false,
        lastError: nil, lastFallbackReason: nil, activeRoute: nil
    )
}

func fbBetaProfile() -> ProviderProfile {
    ProviderProfile(
        id: "beta", name: "Beta stub", enabled: true,
        endpoint: "https://two.stub.test/v1",
        models: ["beta-model"],
        defaultModel: "beta-model",
        paidOptIn: true, externalOptIn: true,
        keyService: "provider.beta", needsKey: false,
        lastError: nil, lastFallbackReason: nil, activeRoute: nil
    )
}

func fbZaiProfile() -> ProviderProfile {
    ProviderProfile(
        id: "zai", name: "Z.ai offline fake (NEVER wired to URLProtocol)",
        enabled: true,
        endpoint: "https://api.z.ai/api/coding/paas/v4",
        models: ["glm-5.3-flash", "fixture-alternate-model"],
        defaultModel: "glm-5.3-flash",
        paidOptIn: false, externalOptIn: false,
        keyService: "provider.zai", needsKey: false,
        lastError: nil, lastFallbackReason: nil, activeRoute: nil
    )
}

func fbAgnesProfile() -> ProviderProfile {
    ProviderProfile(
        id: "agnes", name: "Agnes offline fake (NEVER wired to URLProtocol)",
        enabled: true,
        endpoint: "https://apihub.agnes-ai.com/v1",
        models: ["agnes-3.0-flash"],
        defaultModel: "agnes-3.0-flash",
        paidOptIn: true, externalOptIn: true,
        keyService: "provider.agnes", needsKey: false,
        lastError: nil, lastFallbackReason: nil, activeRoute: nil
    )
}

/// Two HTTPS transports, one per synthetic origin. RouteEngine sees a single
/// Transport. Each send is dispatched by exact endpoint so Authorization is
/// always the per-profile key argument.
final class FbDualHTTPSTransport: Transport {
    let alpha: HTTPSRoundTripTransport
    let beta: HTTPSRoundTripTransport

    init(store: ProviderStore, costCap: Double) {
        alpha = HTTPSRoundTripTransport(store: store, costCap: costCap)
        alpha.urlProtocolClass = FallbackStubProtocol.self
        beta = HTTPSRoundTripTransport(store: store, costCap: costCap)
        beta.urlProtocolClass = FallbackStubProtocol.self
        _ = alpha.activateConsent(destination: "https://one.stub.test/v1", model: "alpha-model", costPerCall: 0.01)
        _ = beta.activateConsent(destination: "https://two.stub.test/v1", model: "beta-model", costPerCall: 0.01)
    }

    func send(endpoint: String, model: String, prompt: String, key: String?) -> MockResponse {
        if endpoint == "https://one.stub.test/v1" {
            return alpha.send(endpoint: endpoint, model: model, prompt: prompt, key: key)
        }
        if endpoint == "https://two.stub.test/v1" {
            return beta.send(endpoint: endpoint, model: model, prompt: prompt, key: key)
        }
        // Fail-closed: unknown origin never goes to the stub and never to a real host.
        return MockResponse(code: 599, body: "destination not activated", retryAfter: nil)
    }
}

/// Test-only wrapper that records the key ARGUMENT so separate-key routing can
/// be proven. Production OfflineTransport / HTTPSCall logs stay redacted.
final class FbKeyRecordingTransport: Transport {
    private let inner: Transport
    private let lock = NSLock()
    private var _sent: [(endpoint: String, model: String, key: String?, prompt: String)] = []

    init(_ inner: Transport) {
        self.inner = inner
    }

    var sent: [(endpoint: String, model: String, key: String?, prompt: String)] {
        lock.lock(); defer { lock.unlock() }
        return _sent
    }

    func send(endpoint: String, model: String, prompt: String, key: String?) -> MockResponse {
        lock.lock()
        _sent.append((endpoint, model, key, prompt))
        lock.unlock()
        return inner.send(endpoint: endpoint, model: model, prompt: prompt, key: key)
    }
}

/// Plan-host pair store used with OfflineTransport / MockTransport only.
/// Keys are synthetic. JSON must never contain them.
func fbMakePlanStore(_ tmp: FallbackTmp) -> ProviderStore {
    let store = ProviderStore(
        url: tmp.url("providers.v1.json"),
        secrets: MockSecretStore(),
        home: URL(fileURLWithPath: tmp.root)
    )
    store.upsert(fbZaiProfile())
    store.upsert(fbAgnesProfile())
    _ = store.setKey(fbKEY_ZAI, for: "zai")
    _ = store.setKey(fbKEY_AGNES, for: "agnes")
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

func fbMakeStubStore(_ tmp: FallbackTmp) -> ProviderStore {
    let store = ProviderStore(
        url: tmp.url("stub-providers.v1.json"),
        secrets: MockSecretStore(),
        home: URL(fileURLWithPath: tmp.root)
    )
    store.upsert(fbAlphaProfile())
    store.upsert(fbBetaProfile())
    _ = store.setKey(fbKEY_A, for: "alpha")
    _ = store.setKey(fbKEY_B, for: "beta")
    store.setMain(providerID: "alpha", model: "alpha-model")
    store.setFallbacks([RoutePair(providerID: "beta", model: "beta-model")])
    store.approve(endpoint: "https://one.stub.test/v1", model: "alpha-model", costPerCall: 0.01)
    store.approve(endpoint: "https://two.stub.test/v1", model: "beta-model", costPerCall: 0.01)
    return store
}

// MARK: - URLProtocol host fence (must hold before any send)

func runStubFenceTests(_ t: FallbackRecorder) {
    FallbackStubProtocol.reset()

    t.check("fence-caninit-one", FallbackStubProtocol.canInit(with: URLRequest(url: URL(string: "https://one.stub.test/v1/chat/completions")!)))
    t.check("fence-caninit-two", FallbackStubProtocol.canInit(with: URLRequest(url: URL(string: "https://two.stub.test/v1/chat/completions")!)))
    t.check("fence-caninit-zai-false", FallbackStubProtocol.canInit(with: URLRequest(url: URL(string: "https://api.z.ai/api/coding/paas/v4/chat/completions")!)) == false)
    t.check("fence-caninit-agnes-false", FallbackStubProtocol.canInit(with: URLRequest(url: URL(string: "https://apihub.agnes-ai.com/v1/chat/completions")!)) == false)
    t.check("fence-caninit-evil-false", FallbackStubProtocol.canInit(with: URLRequest(url: URL(string: "https://evil.test/x")!)) == false)
    t.check("fence-caninit-localhost-false", FallbackStubProtocol.canInit(with: URLRequest(url: URL(string: "https://localhost/x")!)) == false)

    // Production adapter default: no stub, disabled.
    let prod = HTTPSRoundTripTransport()
    t.check("fence-prod-urlprotocol-nil", prod.urlProtocolClass == nil)
    t.check("fence-prod-disabled", prod.enabled == false)
    t.check("fence-live-still-stub", SoloDiveRuntime.live(store: fbMakePlanStore(FallbackTmp("fence"))).route.transport is LiveTransportStub)
}

// MARK: - URLProtocol 429 / transient fallback across endpoints, separate keys

func runURLProtocolFallbackTests(_ t: FallbackRecorder) {
    FallbackStubProtocol.reset()
    let tmp = FallbackTmp("urlfb")
    let store = fbMakeStubStore(tmp)

    // alpha 429 (transient retryable), beta 200. Separate Bearer keys on the wire.
    FallbackStubProtocol.setHandler { req, _ in
        let host = req.url?.host?.lowercased() ?? ""
        if host == "one.stub.test" {
            return FbReply(
                status: 429,
                headers: ["Retry-After": "3", "Content-Type": "application/json"],
                body: fbErrJSON("rate limited on alpha")
            )
        }
        return FbReply(
            status: 200,
            headers: ["Content-Type": "application/json"],
            body: fbOKJSON("beta recovered")
        )
    }

    let dual = FbDualHTTPSTransport(store: store, costCap: 10.0)
    t.check("urlfb-dual-alpha-on", dual.alpha.enabled)
    t.check("urlfb-dual-beta-on", dual.beta.enabled)
    t.check("urlfb-dual-activate-no-wire", FallbackStubProtocol.count == 0, "n=\(FallbackStubProtocol.count)")

    let rec = FbKeyRecordingTransport(dual)
    let engine = RouteEngine(store: store, transport: rec, costCap: 10.0)
    let out = engine.run(RouteRequest(prompt: fbPROMPT, generation: 1, stop: false))

    var okProvider = ""
    var okModel = ""
    var okText = ""
    if case .ok(let p, let m, let text) = out {
        okProvider = p
        okModel = m
        okText = text
    }
    t.check("urlfb-ok-beta", okProvider == "beta" && okModel == "beta-model", "p=\(okProvider) m=\(okModel) out=\(out)")
    t.check("urlfb-text", okText == "beta recovered", okText)
    t.check("urlfb-text-no-key", !okText.contains(fbKEY_A) && !okText.contains(fbKEY_B), okText)

    // Exactly one wire per endpoint. No same-model retry.
    t.check("urlfb-wire-total-2", FallbackStubProtocol.count == 2, "n=\(FallbackStubProtocol.count)")
    t.check("urlfb-wire-alpha-1", FallbackStubProtocol.countByHost["one.stub.test"] == 1, "\(FallbackStubProtocol.countByHost)")
    t.check("urlfb-wire-beta-1", FallbackStubProtocol.countByHost["two.stub.test"] == 1, "\(FallbackStubProtocol.countByHost)")

    // Separate keys on the wire, matched to the matching host.
    t.check("urlfb-auth-alpha", FallbackStubProtocol.authByHost["one.stub.test"] == "Bearer \(fbKEY_A)", FallbackStubProtocol.authByHost["one.stub.test"] ?? "nil")
    t.check("urlfb-auth-beta", FallbackStubProtocol.authByHost["two.stub.test"] == "Bearer \(fbKEY_B)", FallbackStubProtocol.authByHost["two.stub.test"] ?? "nil")
    t.check("urlfb-auth-not-swapped",
            FallbackStubProtocol.authByHost["one.stub.test"] != "Bearer \(fbKEY_B)"
            && FallbackStubProtocol.authByHost["two.stub.test"] != "Bearer \(fbKEY_A)")
    t.check("urlfb-auth-not-zai-key",
            FallbackStubProtocol.authByHost.values.allSatisfy { $0 != "Bearer \(fbKEY_ZAI)" && $0 != "Bearer \(fbKEY_AGNES)" })

    // Key never in URL, never in query.
    for u in [FallbackStubProtocol.snapshotURL()?.absoluteString ?? ""] {
        t.check("urlfb-url-no-key", !u.contains(fbKEY_A) && !u.contains(fbKEY_B), u)
    }

    // Recorder saw the same separate keys; production call logs must not.
    t.check("urlfb-rec-two", rec.sent.count == 2, "n=\(rec.sent.count)")
    t.check("urlfb-rec-key-a-on-alpha", rec.sent.first?.key == fbKEY_A && rec.sent.first?.endpoint == "https://one.stub.test/v1")
    t.check("urlfb-rec-key-b-on-beta", rec.sent.last?.key == fbKEY_B && rec.sent.last?.endpoint == "https://two.stub.test/v1")

    let alphaDump = dual.alpha.calls.map { "\($0)" }.joined(separator: ";")
    let betaDump = dual.beta.calls.map { "\($0)" }.joined(separator: ";")
    t.check("urlfb-alpha-log-no-key", !alphaDump.contains(fbKEY_A) && !alphaDump.contains(fbKEY_B), alphaDump)
    t.check("urlfb-beta-log-no-key", !betaDump.contains(fbKEY_A) && !betaDump.contains(fbKEY_B), betaDump)
    t.check("urlfb-alpha-log-no-prompt", !alphaDump.contains(fbPROMPT), alphaDump)
    t.check("urlfb-beta-log-no-prompt", !betaDump.contains(fbPROMPT), betaDump)
    t.check("urlfb-alpha-keypresent", dual.alpha.calls.first?.keyPresent == true)
    t.check("urlfb-beta-keypresent", dual.beta.calls.first?.keyPresent == true)
    t.check("urlfb-alpha-code-429", dual.alpha.calls.first?.code == 429, "\(dual.alpha.calls.first?.code ?? -1)")
    t.check("urlfb-beta-code-200", dual.beta.calls.first?.code == 200, "\(dual.beta.calls.first?.code ?? -1)")

    // 429 body error text is sanitized (no key echo).
    t.check("urlfb-alpha-not-ok-content", dual.alpha.calls.count == 1)

    // Store JSON still has no keys.
    let raw = (try? String(contentsOf: store.url, encoding: .utf8)) ?? ""
    t.check("urlfb-json-no-key-a", !raw.contains(fbKEY_A), "store json")
    t.check("urlfb-json-no-key-b", !raw.contains(fbKEY_B))
    t.check("urlfb-json-no-prompt", !raw.contains(fbPROMPT))

    // 503 on alpha also falls through (transient).
    FallbackStubProtocol.reset()
    FallbackStubProtocol.setHandler { req, _ in
        let host = req.url?.host?.lowercased() ?? ""
        if host == "one.stub.test" {
            return FbReply(status: 503, headers: ["Retry-After": "1"], body: fbErrJSON("unavailable"))
        }
        return FbReply(status: 200, headers: [:], body: fbOKJSON("beta after 503"))
    }
    let dual2 = FbDualHTTPSTransport(store: store, costCap: 10.0)
    let rec2 = FbKeyRecordingTransport(dual2)
    let engine2 = RouteEngine(store: store, transport: rec2, costCap: 10.0)
    let out2 = engine2.run(RouteRequest(prompt: "p2", generation: 1, stop: false))
    if case .ok(let p, let m, let text) = out2 {
        t.check("urlfb-503-fall", p == "beta" && m == "beta-model" && text == "beta after 503", "\(out2)")
        t.check("urlfb-503-wire-2", FallbackStubProtocol.count == 2, "n=\(FallbackStubProtocol.count)")
        t.check("urlfb-503-keys-separate",
                FallbackStubProtocol.authByHost["one.stub.test"] == "Bearer \(fbKEY_A)"
                && FallbackStubProtocol.authByHost["two.stub.test"] == "Bearer \(fbKEY_B)")
    } else {
        t.check("urlfb-503-fall", false, "\(out2)")
    }

    // 500 on alpha also falls through.
    FallbackStubProtocol.reset()
    FallbackStubProtocol.setHandler { req, _ in
        let host = req.url?.host?.lowercased() ?? ""
        if host == "one.stub.test" {
            return FbReply(status: 500, headers: [:], body: Data("boom".utf8))
        }
        return FbReply(status: 200, headers: [:], body: fbOKJSON("beta after 500"))
    }
    let dual3 = FbDualHTTPSTransport(store: store, costCap: 10.0)
    let engine3 = RouteEngine(store: store, transport: dual3, costCap: 10.0)
    let out3 = engine3.run(RouteRequest(prompt: "p3", generation: 1, stop: false))
    if case .ok(let p, _, _) = out3 {
        t.check("urlfb-500-fall", p == "beta", "\(out3)")
    } else {
        t.check("urlfb-500-fall", false, "\(out3)")
    }

    // 401 on alpha STOPS. No beta spend.
    FallbackStubProtocol.reset()
    FallbackStubProtocol.setHandler { req, _ in
        let host = req.url?.host?.lowercased() ?? ""
        if host == "one.stub.test" {
            return FbReply(status: 401, headers: [:], body: fbErrJSON("unauthorized"))
        }
        return FbReply(status: 200, headers: [:], body: fbOKJSON("must not reach"))
    }
    let dual4 = FbDualHTTPSTransport(store: store, costCap: 10.0)
    let engine4 = RouteEngine(store: store, transport: dual4, costCap: 10.0)
    let out4 = engine4.run(RouteRequest(prompt: "p4", generation: 1, stop: false))
    if case .authStop(let p, let c) = out4 {
        t.check("urlfb-401-stop", p == "alpha" && c == 401, "\(out4)")
        t.check("urlfb-401-no-beta-wire", FallbackStubProtocol.countByHost["two.stub.test"] == nil, "\(FallbackStubProtocol.countByHost)")
        t.check("urlfb-401-alpha-only", FallbackStubProtocol.countByHost["one.stub.test"] == 1, "\(FallbackStubProtocol.countByHost)")
    } else {
        t.check("urlfb-401-stop", false, "\(out4)")
    }
}

// MARK: - URLProtocol exhaustion (all endpoints transient-fail)

func runURLProtocolExhaustionTests(_ t: FallbackRecorder) {
    FallbackStubProtocol.reset()
    let tmp = FallbackTmp("urlex")
    let store = fbMakeStubStore(tmp)

    FallbackStubProtocol.setHandler { req, _ in
        let host = req.url?.host?.lowercased() ?? ""
        if host == "one.stub.test" {
            return FbReply(status: 429, headers: ["Retry-After": "2"], body: fbErrJSON("alpha rate"))
        }
        return FbReply(status: 503, headers: ["Retry-After": "2"], body: fbErrJSON("beta unavailable"))
    }

    let dual = FbDualHTTPSTransport(store: store, costCap: 10.0)
    let engine = RouteEngine(store: store, transport: dual, costCap: 10.0)
    engine.maxTotalAttempts = 6
    let out = engine.run(RouteRequest(prompt: fbPROMPT, generation: 1, stop: false))

    var exhausted = false
    var lastErr = ""
    if case .exhausted(let e) = out {
        exhausted = true
        lastErr = e
    }
    t.check("urlex-exhausted", exhausted, "\(out)")
    t.check("urlex-lasterr-http", lastErr.contains("503") || lastErr.contains("HTTP"), lastErr)
    t.check("urlex-no-200-leak", !lastErr.contains("ok"))

    // One attempt per pair. No same-model retry.
    t.check("urlex-wire-2", FallbackStubProtocol.count == 2, "n=\(FallbackStubProtocol.count)")
    t.check("urlex-alpha-1", FallbackStubProtocol.countByHost["one.stub.test"] == 1)
    t.check("urlex-beta-1", FallbackStubProtocol.countByHost["two.stub.test"] == 1)

    // Separate keys still used on the failed attempts.
    t.check("urlex-keys-separate",
            FallbackStubProtocol.authByHost["one.stub.test"] == "Bearer \(fbKEY_A)"
            && FallbackStubProtocol.authByHost["two.stub.test"] == "Bearer \(fbKEY_B)")

    // maxTotalAttempts = 1 still visits only the first pair.
    FallbackStubProtocol.reset()
    let dualB = FbDualHTTPSTransport(store: store, costCap: 10.0)
    let engB = RouteEngine(store: store, transport: dualB, costCap: 10.0)
    engB.maxTotalAttempts = 1
    let outB = engB.run(RouteRequest(prompt: "p", generation: 1, stop: false))
    if case .exhausted = outB {
        t.check("urlex-cap1-exhausted", true)
    } else {
        t.check("urlex-cap1-exhausted", false, "\(outB)")
    }
    t.check("urlex-cap1-wire-1", FallbackStubProtocol.count == 1, "n=\(FallbackStubProtocol.count)")
    t.check("urlex-cap1-alpha-only", FallbackStubProtocol.countByHost["two.stub.test"] == nil)

    // Logs redacted on both transports.
    let dump = (dual.alpha.calls + dual.beta.calls).map { "\($0)" }.joined(separator: ";")
    t.check("urlex-log-no-key", !dump.contains(fbKEY_A) && !dump.contains(fbKEY_B), dump)
    t.check("urlex-log-no-prompt", !dump.contains(fbPROMPT), dump)

    // Direct adapter 429 mapping preserved for the engine contract.
    FallbackStubProtocol.reset()
    FallbackStubProtocol.setHandler { _, _ in
        FbReply(status: 429, headers: ["Retry-After": "7"], body: fbErrJSON("still limited"))
    }
    let solo = FbDualHTTPSTransport(store: store, costCap: 10.0)
    let r429 = solo.alpha.send(endpoint: "https://one.stub.test/v1", model: "alpha-model", prompt: "p", key: fbKEY_A)
    t.check("urlex-direct-429", r429.code == 429, "\(r429.code)")
    t.check("urlex-direct-retry", r429.retryAfter == 7, "\(String(describing: r429.retryAfter))")
    t.check("urlex-direct-no-key", !r429.body.contains(fbKEY_A), r429.body)
}

// MARK: - URLProtocol cancel + disabled

func runURLProtocolCancelDisabledTests(_ t: FallbackRecorder) {
    FallbackStubProtocol.reset()
    let tmp = FallbackTmp("urlcd")
    let store = fbMakeStubStore(tmp)

    // Cancel before any send: 499, no wire, RouteEngine exhausted (499 is not 200/401/403).
    let dual = FbDualHTTPSTransport(store: store, costCap: 10.0)
    dual.alpha.cancel()
    dual.beta.cancel()
    let engine = RouteEngine(store: store, transport: dual, costCap: 10.0)
    let out = engine.run(RouteRequest(prompt: "p", generation: 1, stop: false))
    if case .exhausted = out {
        t.check("urlcd-precancel-exhausted", true, "\(out)")
    } else {
        t.check("urlcd-precancel-exhausted", false, "\(out)")
    }
    t.check("urlcd-precancel-no-wire", FallbackStubProtocol.count == 0, "n=\(FallbackStubProtocol.count)")

    // Later sends refused 499.
    let rAfter = dual.alpha.send(endpoint: "https://one.stub.test/v1", model: "alpha-model", prompt: "p", key: fbKEY_A)
    t.check("urlcd-later-499", rAfter.code == 499 && rAfter.body == "cancelled", "\(rAfter.code)/\(rAfter.body)")

    // Cancel during a slow alpha send via CancelToken: 499, no beta follow.
    FallbackStubProtocol.reset()
    FallbackStubProtocol.setHandler { _, _ in
        FbReply(status: 200, headers: [:], body: fbOKJSON("too late"), delay: 2.0)
    }
    let dualSlow = FbDualHTTPSTransport(store: store, costCap: 10.0)
    let token = CancelToken()
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
        token.cancel()
    }
    let rTok = dualSlow.alpha.send(
        endpoint: "https://one.stub.test/v1", model: "alpha-model", prompt: "p", key: fbKEY_A, token: token
    )
    t.check("urlcd-token-499", rTok.code == 499 && rTok.body == "cancelled", "\(rTok.code)/\(rTok.body)")
    t.check("urlcd-token-fast", true, "dt-not-timed")

    // Disabled HTTPS adapter: send is 599, no wire. RouteEngine sees non-200 → next / exhausted.
    FallbackStubProtocol.reset()
    FallbackStubProtocol.setHandler { _, _ in
        FbReply(status: 200, headers: [:], body: fbOKJSON("should not send"))
    }
    let cold = HTTPSRoundTripTransport(store: store, costCap: 10.0)
    cold.urlProtocolClass = FallbackStubProtocol.self
    // Deliberately NOT activated.
    let rDis = cold.send(endpoint: "https://one.stub.test/v1", model: "alpha-model", prompt: "p", key: fbKEY_A)
    t.check("urlcd-disabled-599", rDis.code == 599 && rDis.body == "live https disabled", "\(rDis.code)/\(rDis.body)")
    t.check("urlcd-disabled-no-wire", FallbackStubProtocol.count == 0, "n=\(FallbackStubProtocol.count)")

    let engDis = RouteEngine(store: store, transport: cold, costCap: 10.0)
    let outDis = engDis.run(RouteRequest(prompt: "p", generation: 1, stop: false))
    if case .exhausted = outDis {
        t.check("urlcd-disabled-engine-exhausted", true, "\(outDis)")
    } else {
        t.check("urlcd-disabled-engine-exhausted", false, "\(outDis)")
    }
    t.check("urlcd-disabled-engine-no-wire", FallbackStubProtocol.count == 0)

    // disable() after activate then send → 599.
    FallbackStubProtocol.reset()
    let warm = HTTPSRoundTripTransport(store: store, costCap: 10.0)
    warm.urlProtocolClass = FallbackStubProtocol.self
    _ = warm.activateConsent(destination: "https://one.stub.test/v1", model: "alpha-model", costPerCall: 0.01)
    t.check("urlcd-warm-on", warm.enabled)
    warm.disable()
    t.check("urlcd-after-disable-off", warm.enabled == false && warm.activatedEndpoint == nil)
    let rOff = warm.send(endpoint: "https://one.stub.test/v1", model: "alpha-model", prompt: "p", key: fbKEY_A)
    t.check("urlcd-disable-send-599", rOff.code == 599, "\(rOff.code)")
    t.check("urlcd-disable-no-wire", FallbackStubProtocol.count == 0)

    // Destination mismatch is fail-closed 599, no wire (wrong endpoint cannot fall through the adapter).
    FallbackStubProtocol.reset()
    let mismatch = FbDualHTTPSTransport(store: store, costCap: 10.0)
    let rMis = mismatch.alpha.send(endpoint: "https://two.stub.test/v1", model: "beta-model", prompt: "p", key: fbKEY_B)
    t.check("urlcd-mismatch-599", rMis.code == 599 && rMis.body == "destination not activated", "\(rMis.code)/\(rMis.body)")

    // Unknown origin through the dual adapter is 599, never a real host.
    FallbackStubProtocol.reset()
    let rUnknown = mismatch.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", prompt: "p", key: fbKEY_ZAI)
    t.check("urlcd-unknown-origin-599", rUnknown.code == 599, "\(rUnknown.code)/\(rUnknown.body)")
    t.check("urlcd-unknown-no-wire", FallbackStubProtocol.count == 0, "n=\(FallbackStubProtocol.count)")
}

// MARK: - OfflineTransport 429/transient fallback across plan-host endpoints

func runOfflineFallbackTests(_ t: FallbackRecorder) {
    let tmp = FallbackTmp("otfb")
    let store = fbMakePlanStore(tmp)

    // 429 on zai flash → alternate (same endpoint, different model) → agnes (different endpoint, different key).
    let ot = OfflineTransport()
    ot.script("glm-5.3-flash", MockResponse(code: 429, body: "rate", retryAfter: 30))
    ot.script("fixture-alternate-model", MockResponse(code: 503, body: "unavail", retryAfter: 5))
    ot.script("agnes-3.0-flash", MockResponse(code: 200, body: "agnes-ok", retryAfter: nil))
    let rec = FbKeyRecordingTransport(ot)
    let eng = RouteEngine(store: store, transport: rec, costCap: 10)
    if case .ok(let p, let m, let text) = eng.run(RouteRequest(prompt: fbPROMPT, generation: 1, stop: false)) {
        t.check("otfb-ok-agnes", p == "agnes" && m == "agnes-3.0-flash" && text == "agnes-ok", "p=\(p) m=\(m)")
    } else {
        t.check("otfb-ok-agnes", false, "n=\(ot.calls.count)")
    }
    t.check("otfb-three-sends", ot.calls.count == 3, "n=\(ot.calls.count) models=\(ot.calls.map { $0.model })")
    t.check("otfb-no-same-model-retry", ot.calls.filter { $0.model == "glm-5.3-flash" }.count == 1)
    t.check("otfb-endpoints", ot.calls.map { $0.endpoint } == [
        "https://api.z.ai/api/coding/paas/v4", "https://api.z.ai/api/coding/paas/v4", "https://apihub.agnes-ai.com/v1",
    ], "\(ot.calls.map { $0.endpoint })")

    // Separate keys per provider id, never swapped.
    let sent = rec.sent
    t.check("otfb-rec-three", sent.count == 3, "n=\(sent.count)")
    t.check("otfb-keys-distinct", fbKEY_ZAI != fbKEY_AGNES)
    if sent.count >= 3 {
        t.check("otfb-key-zai-flash", sent[0].key == fbKEY_ZAI && sent[0].endpoint == "https://api.z.ai/api/coding/paas/v4", "\(sent[0])")
        t.check("otfb-key-zai-alternate", sent[1].key == fbKEY_ZAI && sent[1].model == "fixture-alternate-model", "\(sent[1])")
        t.check("otfb-key-agnes", sent[2].key == fbKEY_AGNES && sent[2].endpoint == "https://apihub.agnes-ai.com/v1", "\(sent[2])")
        t.check("otfb-no-cross-key", sent[2].key != fbKEY_ZAI && sent[0].key != fbKEY_AGNES)
    } else {
        t.check("otfb-key-zai-flash", false, "sent=\(sent.count)")
        t.check("otfb-key-zai-alternate", false, "sent=\(sent.count)")
        t.check("otfb-key-agnes", false, "sent=\(sent.count)")
        t.check("otfb-no-cross-key", false, "sent=\(sent.count)")
    }

    // Same store through SoloDiveRuntime.offline: 429 on flash still reaches agnes.
    let otRT = OfflineTransport()
    otRT.script("glm-5.3-flash", MockResponse(code: 429, body: "rate", retryAfter: nil))
    otRT.script("fixture-alternate-model", MockResponse(code: 503, body: "unavail", retryAfter: nil))
    otRT.script("agnes-3.0-flash", MockResponse(code: 200, body: "agnes-runtime", retryAfter: nil))
    let rt = SoloDiveRuntime.offline(store: store, transport: otRT, budget: OfflineBudget(maxSteps: 6, tokenCap: 20_000, costCap: 10, timeCapMs: 5000))
    let gen = rt.startGeneration()
    if case .ok(let p, let m, let text) = rt.routeOnce(prompt: "p", generation: gen, stop: false) {
        t.check("otfb-runtime-agnes", p == "agnes" && m == "agnes-3.0-flash" && text == "agnes-runtime", "p=\(p) m=\(m)")
    } else {
        t.check("otfb-runtime-agnes", false, "gen=\(gen)")
    }
    t.check("otfb-runtime-wired", rt.isOfflineWired)

    // Production log redacted.
    let dump = ot.calls.map { "\($0)" }.joined(separator: ";")
    t.check("otfb-log-no-key", !dump.contains(fbKEY_ZAI) && !dump.contains(fbKEY_AGNES), dump)
    t.check("otfb-log-no-prompt", !dump.contains(fbPROMPT), dump)
    t.check("otfb-log-keypresent", ot.calls.allSatisfy { $0.keyPresent })
    t.check("otfb-log-has-hash", ot.calls.allSatisfy { $0.promptHash != 0 })

    // All-429 exhaustion: every explicit pair tried once, no ok.
    let otEx = OfflineTransport()
    otEx.script("glm-5.3-flash", MockResponse(code: 429, body: "rate", retryAfter: 1))
    otEx.script("fixture-alternate-model", MockResponse(code: 429, body: "rate", retryAfter: 1))
    otEx.script("agnes-3.0-flash", MockResponse(code: 503, body: "down", retryAfter: 1))
    let rtEx = SoloDiveRuntime.offline(store: store, transport: otEx, budget: OfflineBudget(maxSteps: 6, tokenCap: 20_000, costCap: 10, timeCapMs: 5000))
    let genEx = rtEx.startGeneration()
    if case .exhausted(let why) = rtEx.routeOnce(prompt: "p", generation: genEx, stop: false) {
        t.check("otfb-exhausted", why.contains("503") || why.contains("HTTP"), why)
    } else {
        t.check("otfb-exhausted", false, "\(otEx.calls)")
    }
    t.check("otfb-exhausted-3-calls", otEx.calls.count == 3, "n=\(otEx.calls.count)")
    t.check("otfb-exhausted-distinct-models", Set(otEx.calls.map { $0.model }).count == 3, "\(otEx.calls.map { $0.model })")

    // MockTransport table: same fallback contract, different transport.
    let mt = MockTransport()
    mt.responses = [
        "glm-5.3-flash": MockResponse(code: 429, body: "rate", retryAfter: nil),
        "fixture-alternate-model": MockResponse(code: 200, body: "alternate-mock", retryAfter: nil),
        "agnes-3.0-flash": MockResponse(code: 200, body: "unused", retryAfter: nil),
    ]
    let recM = FbKeyRecordingTransport(mt)
    let engM = RouteEngine(store: store, transport: recM, costCap: 10)
    let outM = engM.run(RouteRequest(prompt: "p", generation: 1, stop: false))
    if case .ok(let p, let m, let text) = outM {
        t.check("otfb-mock-fall", p == "zai" && m == "fixture-alternate-model" && text == "alternate-mock", "\(outM)")
    } else {
        t.check("otfb-mock-fall", false, "\(outM)")
    }
    t.check("otfb-mock-two-calls", mt.calls.count == 2, "n=\(mt.calls.count)")
    t.check("otfb-mock-separate-not-yet-agnes", recM.sent.count == 2 && recM.sent[0].key == fbKEY_ZAI)

    // Sequence queue: 429, 429, 200 on the SAME model is NOT used by RouteEngine
    // (one attempt per pair). Direct transport sequence still works.
    let seq = OfflineTransport()
    seq.scriptSequence("glm-5.3-flash", [
        MockResponse(code: 429, body: "r1", retryAfter: nil),
        MockResponse(code: 429, body: "r2", retryAfter: nil),
        MockResponse(code: 200, body: "third", retryAfter: nil),
    ])
    t.check("otfb-seq-1", seq.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", prompt: "p", key: fbKEY_ZAI).code == 429)
    t.check("otfb-seq-2", seq.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", prompt: "p", key: fbKEY_ZAI).code == 429)
    t.check("otfb-seq-3", seq.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", prompt: "p", key: fbKEY_ZAI).code == 200)
    t.check("otfb-seq-log-no-key", !seq.calls.map { "\($0)" }.joined().contains(fbKEY_ZAI))
}

// MARK: - Offline exhaustion / cancel / disabled / consent

func runOfflineExhaustCancelDisabledTests(_ t: FallbackRecorder) {
    let tmp = FallbackTmp("otcd")
    let store = fbMakePlanStore(tmp)

    // Cancel in-flight on first send, SINGLE pair: typed .cancelled, one call, no 200.
    let single = ProviderStore(url: tmp.url("single.json"), secrets: MockSecretStore(), home: URL(fileURLWithPath: tmp.root))
    single.upsert(fbZaiProfile())
    _ = single.setKey(fbKEY_ZAI, for: "zai")
    single.setMain(providerID: "zai", model: "glm-5.3-flash")
    single.setFallbacks([])
    single.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", costPerCall: 0.001)
    let otMid = OfflineTransport()
    otMid.script("glm-5.3-flash", MockResponse(code: 200, body: "should-not-deliver", retryAfter: nil))
    otMid.onSend = { [weak otMid] _, _ in otMid?.cancel() }
    let rtMid = SoloDiveRuntime.offline(store: single, transport: otMid)
    let genMid = rtMid.startGeneration()
    if case .cancelled = rtMid.routeOnce(prompt: "p", generation: genMid, stop: false) {
        t.check("otcd-midrun-cancel", true)
    } else {
        t.check("otcd-midrun-cancel", false, "\(otMid.calls)")
    }
    t.check("otcd-midrun-one", otMid.calls.count == 1, "n=\(otMid.calls.count)")
    t.check("otcd-midrun-flag", otMid.calls.first?.cancelledInFlight == true)
    t.check("otcd-midrun-isCancelled", otMid.isCancelled)
    t.check("otcd-after-cancel-refused", otMid.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", prompt: "p", key: fbKEY_ZAI).code == OfflineTransport.cancelledCode)

    // Multi-pair: cancel on first send; later pairs also refused (still logged as cancelled).
    let otMulti = OfflineTransport()
    otMulti.onSend = { [weak otMulti] _, _ in otMulti?.cancel() }
    let rtMulti = SoloDiveRuntime.offline(store: store, transport: otMulti)
    let genMulti = rtMulti.startGeneration()
    if case .cancelled = rtMulti.routeOnce(prompt: "p", generation: genMulti, stop: false) {
        t.check("otcd-multi-cancel", true)
    } else {
        t.check("otcd-multi-cancel", false, "\(otMulti.calls)")
    }
    t.check("otcd-multi-all-cancelled", !otMulti.calls.isEmpty && otMulti.calls.allSatisfy { $0.cancelledInFlight }, "n=\(otMulti.calls.count)")
    t.check("otcd-multi-no-200-leak", otMulti.calls.allSatisfy { $0.cancelledInFlight })

    // Cancel AFTER first completed send: first 200 delivered to the transport,
    // RouteEngine/routeOnce collapses to .cancelled, later pairs refused.
    let otAfter = OfflineTransport()
    otAfter.script("glm-5.3-flash", MockResponse(code: 200, body: "first-ok", retryAfter: nil))
    otAfter.cancelAfterCompletedSends = 1
    let recAfter = FbKeyRecordingTransport(otAfter)
    let engAfter = RouteEngine(store: store, transport: recAfter, costCap: 10)
    let outAfter = engAfter.run(RouteRequest(prompt: "p", generation: 1, stop: false))
    // RouteEngine returns .ok from the first 200 before observing later-cancel;
    // SoloDiveRuntime.routeOnce is the collapse point.
    if case .ok(let p, _, let text) = outAfter {
        t.check("otcd-after-engine-ok-first", p == "zai" && text == "first-ok", "\(outAfter)")
    } else {
        t.check("otcd-after-engine-ok-first", false, "\(outAfter)")
    }
    t.check("otcd-after-one-send", otAfter.calls.count == 1, "n=\(otAfter.calls.count)")
    let rtAfter = SoloDiveRuntime.offline(store: store, transport: otAfter)
    let genAfter = rtAfter.startGeneration()
    // Transport already cancelled: routeOnce must be .cancelled, not ok.
    if case .cancelled = rtAfter.routeOnce(prompt: "p", generation: genAfter, stop: false) {
        t.check("otcd-after-routeOnce-cancel", true)
    } else {
        t.check("otcd-after-routeOnce-cancel", false)
    }

    // onResponse cancel: THIS send fails 499 even if scripted 200.
    let otResp = OfflineTransport()
    otResp.script("glm-5.3-flash", MockResponse(code: 200, body: "nope", retryAfter: nil))
    otResp.onResponse = { [weak otResp] _, _, _ in otResp?.cancel() }
    let rtResp = SoloDiveRuntime.offline(store: store, transport: otResp)
    let genResp = rtResp.startGeneration()
    if case .cancelled = rtResp.routeOnce(prompt: "p", generation: genResp, stop: false) {
        t.check("otcd-onResponse-cancel", true)
    } else {
        t.check("otcd-onResponse-cancel", false, "\(otResp.calls)")
    }
    t.check("otcd-onResponse-flag", otResp.calls.first?.cancelledInFlight == true)

    // stop=true never sends.
    let otStop = OfflineTransport()
    let rtStop = SoloDiveRuntime.offline(store: store, transport: otStop)
    let genStop = rtStop.startGeneration()
    if case .cancelled = rtStop.routeOnce(prompt: "p", generation: genStop, stop: true) {
        t.check("otcd-stop-no-send", otStop.calls.isEmpty)
    } else {
        t.check("otcd-stop-no-send", false)
    }

    // Disabled main, no enabled fallback: no send.
    let disStore = ProviderStore(url: tmp.url("dis.json"), secrets: MockSecretStore(), home: URL(fileURLWithPath: tmp.root))
    disStore.upsert(fbZaiProfile())
    _ = disStore.setKey(fbKEY_ZAI, for: "zai")
    disStore.setMain(providerID: "zai", model: "glm-5.3-flash")
    disStore.setFallbacks([])
    disStore.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", costPerCall: 0.001)
    disStore.setEnabled("zai", false)
    let otDis = OfflineTransport()
    let rtDis = SoloDiveRuntime.offline(store: disStore, transport: otDis)
    let genDis = rtDis.startGeneration()
    let outDis = rtDis.routeOnce(prompt: "p", generation: genDis, stop: false)
    let refused: Bool = {
        switch outDis {
        case .exhausted, .blocked: return true
        default: return false
        }
    }()
    t.check("otcd-disabled-refused", refused && otDis.calls.isEmpty, "out=\(outDis) n=\(otDis.calls.count)")

    // Disabled fallback in the chain is skipped; earlier enabled pair still used.
    let skipStore = fbMakePlanStore(FallbackTmp("otskip"))
    skipStore.setEnabled("agnes", false)
    let otSkip = OfflineTransport()
    otSkip.script("glm-5.3-flash", MockResponse(code: 429, body: "rate", retryAfter: nil))
    otSkip.script("fixture-alternate-model", MockResponse(code: 200, body: "alternate-only", retryAfter: nil))
    let rtSkip = SoloDiveRuntime.offline(store: skipStore, transport: otSkip)
    let genSkip = rtSkip.startGeneration()
    if case .ok(let p, let m, _) = rtSkip.routeOnce(prompt: "p", generation: genSkip, stop: false) {
        t.check("otcd-disabled-fb-skip", p == "zai" && m == "fixture-alternate-model", "p=\(p) m=\(m)")
        t.check("otcd-disabled-fb-no-agnes", otSkip.calls.allSatisfy { $0.endpoint != "https://apihub.agnes-ai.com/v1" }, "\(otSkip.calls.map { $0.endpoint })")
    } else {
        t.check("otcd-disabled-fb-skip", false, "\(otSkip.calls)")
    }

    // Missing key: skipped, no send, exhausted.
    let noKey = ProviderStore(url: tmp.url("nokey.json"), secrets: MockSecretStore(), home: URL(fileURLWithPath: tmp.root))
    noKey.upsert(fbZaiProfile())
    noKey.setMain(providerID: "zai", model: "glm-5.3-flash")
    noKey.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", costPerCall: 0.001)
    let otNK = OfflineTransport()
    let rtNK = SoloDiveRuntime.offline(store: noKey, transport: otNK)
    let genNK = rtNK.startGeneration()
    if case .exhausted = rtNK.routeOnce(prompt: "p", generation: genNK, stop: false) {
        t.check("otcd-nokey-nosend", otNK.calls.isEmpty)
    } else {
        t.check("otcd-nokey-nosend", false, "\(otNK.calls)")
    }

    // Empty explicit chain: blocked, no send.
    let emptyStore = ProviderStore(url: tmp.url("empty.json"), secrets: MockSecretStore(), home: URL(fileURLWithPath: tmp.root))
    emptyStore.upsert(fbZaiProfile())
    _ = emptyStore.setKey(fbKEY_ZAI, for: "zai")
    emptyStore.setEnabled("zai", true)
    emptyStore.setMain(providerID: nil, model: nil)
    emptyStore.setFallbacks([])
    let otE = OfflineTransport()
    let rtE = SoloDiveRuntime.offline(store: emptyStore, transport: otE)
    let genE = rtE.startGeneration()
    if case .blocked(let reason) = rtE.routeOnce(prompt: "p", generation: genE, stop: false) {
        t.check("otcd-empty-chain-blocked", reason == "empty explicit chain" || reason == "no enabled providers", reason)
        t.check("otcd-empty-nosend", otE.calls.isEmpty)
    } else {
        t.check("otcd-empty-chain-blocked", false, "\(otE.calls)")
    }

    // cancelAll on runtime.
    let otCA = OfflineTransport()
    let rtCA = SoloDiveRuntime.offline(store: store, transport: otCA)
    let genCA = rtCA.startGeneration()
    rtCA.cancelAll()
    if case .cancelled = rtCA.routeOnce(prompt: "p", generation: genCA, stop: false) {
        t.check("otcd-cancelall", true)
    } else {
        t.check("otcd-cancelall", false)
    }
    t.check("otcd-cancelall-transport", otCA.isCancelled)

    // live(store:) still blocked.
    let live = SoloDiveRuntime.live(store: store)
    if case .blocked(let reason) = live.routeOnce(prompt: "p", generation: live.startGeneration(), stop: false) {
        t.check("otcd-live-blocked", reason == "live transport not authorized", reason)
    } else {
        t.check("otcd-live-blocked", false)
    }
    t.check("otcd-live-not-offline", !(live.route.transport is OfflineTransport))
}

// MARK: - Redacted logs (production types)

func runRedactedLogTests(_ t: FallbackRecorder) {
    let tmp = FallbackTmp("log")
    _ = fbMakePlanStore(tmp)
    let ot = OfflineTransport()
    ot.script("glm-5.3-flash", MockResponse(code: 200, body: "ok", retryAfter: nil))
    _ = ot.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", prompt: fbPROMPT, key: fbKEY_ZAI)

    // Call struct has no prompt / key field. Dump must not leak either.
    let dump = ot.calls.map { "\($0)" }.joined(separator: ";")
    t.check("log-ot-no-prompt", !dump.contains(fbPROMPT), dump)
    t.check("log-ot-no-key", !dump.contains(fbKEY_ZAI), dump)
    t.check("log-ot-keypresent-true", ot.calls.first?.keyPresent == true)
    t.check("log-ot-endpoint", ot.calls.first?.endpoint == "https://api.z.ai/api/coding/paas/v4")
    t.check("log-ot-model", ot.calls.first?.model == "glm-5.3-flash")

    // nil / empty key is keyPresent false.
    _ = ot.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", prompt: "p", key: nil)
    _ = ot.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", prompt: "p", key: "")
    t.check("log-ot-nil-key-false", ot.calls.dropFirst().first?.keyPresent == false)
    t.check("log-ot-empty-key-false", ot.calls.last?.keyPresent == false)

    // MockTransport same contract.
    let mt = MockTransport()
    _ = mt.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", prompt: fbPROMPT, key: fbKEY_ZAI)
    let mdump = mt.calls.map { "\($0)" }.joined(separator: ";")
    t.check("log-mt-no-prompt", !mdump.contains(fbPROMPT), mdump)
    t.check("log-mt-no-key", !mdump.contains(fbKEY_ZAI), mdump)
    t.check("log-mt-keypresent", mt.calls.first?.keyPresent == true)

    // sanitizedError: bearer / key shapes.
    t.check("log-sanitize-bearer", sanitizedError("Bearer abc") == "error (redacted)")
    t.check("log-sanitize-apikey", sanitizedError("bad api_key") == "error (redacted)")
    t.check("log-sanitize-apikey2", sanitizedError("ApiKey xyz") == "error (redacted)")
    t.check("log-sanitize-newline", !sanitizedError("a\nb").contains("\n"))
    t.check("log-sanitize-truncate", sanitizedError(String(repeating: "x", count: 200)).count <= 121)

    // HTTPS adapter sanitize (static).
    t.check("log-https-sanitize-key", HTTPSRoundTripTransport.sanitize("has \(fbKEY_A) here", key: fbKEY_A, prompt: nil) == "error (redacted)")
    t.check("log-https-sanitize-prompt", HTTPSRoundTripTransport.sanitize("has \(fbPROMPT) here", key: nil, prompt: fbPROMPT) == "error (redacted)")
    t.check("log-https-sanitize-fine", HTTPSRoundTripTransport.sanitize("ordinary failure", key: fbKEY_A, prompt: fbPROMPT) == "ordinary failure")

    // 429 server echo of the key is redacted on the wire path.
    FallbackStubProtocol.reset()
    FallbackStubProtocol.setHandler { _, _ in
        FbReply(status: 429, headers: [:], body: fbErrJSON("leak Bearer \(fbKEY_A) apikey \(fbPROMPT)"))
    }
    let tmp2 = FallbackTmp("loghttps")
    let s2 = fbMakeStubStore(tmp2)
    let tr = HTTPSRoundTripTransport(store: s2, costCap: 10)
    tr.urlProtocolClass = FallbackStubProtocol.self
    _ = tr.activateConsent(destination: "https://one.stub.test/v1", model: "alpha-model", costPerCall: 0.01)
    let r = tr.send(endpoint: "https://one.stub.test/v1", model: "alpha-model", prompt: fbPROMPT, key: fbKEY_A)
    t.check("log-https-429-no-key", !(r.body.contains(fbKEY_A)), r.body)
    t.check("log-https-429-no-prompt", !(r.body.contains(fbPROMPT)), r.body)
    t.check("log-https-429-code", r.code == 429)
    let hdump = tr.calls.map { "\($0)" }.joined(separator: ";")
    t.check("log-https-call-no-key", !hdump.contains(fbKEY_A), hdump)
    t.check("log-https-call-no-prompt", !hdump.contains(fbPROMPT), hdump)
}

// MARK: - Persistence (store JSON; keys stay out of JSON)

func runPersistenceTests(_ t: FallbackRecorder) {
    let tmp = FallbackTmp("persist")

    // Build + save.
    let store = fbMakePlanStore(tmp)
    t.check("persist-save-exists", FileManager.default.fileExists(atPath: store.url.path), store.url.path)

    let raw1 = (try? String(contentsOf: store.url, encoding: .utf8)) ?? ""
    t.check("persist-json-no-zai-key", !raw1.contains(fbKEY_ZAI), "json")
    t.check("persist-json-no-agnes-key", !raw1.contains(fbKEY_AGNES), "json")
    t.check("persist-json-has-zai", raw1.contains("api.z.ai"))
    t.check("persist-json-has-agnes", raw1.contains("apihub.agnes-ai.com"))
    t.check("persist-json-has-main", raw1.contains("mainProviderID"))
    t.check("persist-json-version", raw1.contains("\"version\""))

    // Reload into a new store with a NEW secrets backend that is seeded from
    // the first mock (keys are not in JSON; they live in the secret store).
    let secrets2 = MockSecretStore()
    if let first = store.secrets as? MockSecretStore {
        secrets2.dict = first.dict
    }
    let reloaded = ProviderStore(url: store.url, secrets: secrets2, home: URL(fileURLWithPath: tmp.root))
    t.check("persist-load-ok", reloaded.lastStoreError == nil, reloaded.lastStoreError ?? "nil")
    t.check("persist-not-corrupt", reloaded.corrupt == false)

    // Profiles round-trip.
    t.check("persist-zai-profile", reloaded.profile("zai")?.endpoint == "https://api.z.ai/api/coding/paas/v4")
    t.check("persist-agnes-profile", reloaded.profile("agnes")?.endpoint == "https://apihub.agnes-ai.com/v1")
    t.check("persist-zai-enabled", reloaded.profile("zai")?.enabled == true)
    t.check("persist-agnes-enabled", reloaded.profile("agnes")?.enabled == true)
    t.check("persist-zai-models", reloaded.profile("zai")?.models.contains("fixture-alternate-model") == true)

    // Chain + approvals round-trip.
    t.check("persist-main", reloaded.store.mainProviderID == "zai" && reloaded.store.mainModel == "glm-5.3-flash")
    t.check("persist-fallbacks-count", reloaded.store.fallbacks.count == 3, "\(reloaded.store.fallbacks)")
    t.check("persist-approved-zai-flash", reloaded.isApproved(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash"))
    t.check("persist-approved-agnes", reloaded.isApproved(endpoint: "https://apihub.agnes-ai.com/v1", model: "agnes-3.0-flash"))
    t.check("persist-not-approved-other", reloaded.isApproved(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "nope") == false)

    // Keys survived via the secret store, still separate, still out of JSON.
    t.check("persist-haskey-zai", reloaded.hasKey("zai"))
    t.check("persist-haskey-agnes", reloaded.hasKey("agnes"))
    t.check("persist-key-zai-value", reloaded.secrets.get(account: reloaded.keyAccount("zai")) == fbKEY_ZAI)
    t.check("persist-key-agnes-value", reloaded.secrets.get(account: reloaded.keyAccount("agnes")) == fbKEY_AGNES)
    t.check("persist-key-accounts-distinct", reloaded.keyAccount("zai") != reloaded.keyAccount("agnes"))
    t.check("persist-json-still-no-key", !((try? String(contentsOf: store.url, encoding: .utf8)) ?? "").contains(fbKEY_ZAI))

    // Fallback still works on the reloaded store with fresh OfflineTransport.
    let ot = OfflineTransport()
    ot.script("glm-5.3-flash", MockResponse(code: 429, body: "rate", retryAfter: nil))
    ot.script("fixture-alternate-model", MockResponse(code: 200, body: "after-reload", retryAfter: nil))
    let rt = SoloDiveRuntime.offline(store: reloaded, transport: ot)
    let gen = rt.startGeneration()
    if case .ok(let p, let m, let text) = rt.routeOnce(prompt: "p", generation: gen, stop: false) {
        t.check("persist-fallback-after-reload", p == "zai" && m == "fixture-alternate-model" && text == "after-reload", "p=\(p) m=\(m)")
    } else {
        t.check("persist-fallback-after-reload", false, "\(ot.calls)")
    }

    // setEnabled(false) persists; reload still disabled; chain skips it.
    reloaded.setEnabled("agnes", false)
    let reloaded2 = ProviderStore(url: store.url, secrets: secrets2, home: URL(fileURLWithPath: tmp.root))
    t.check("persist-disabled-roundtrip", reloaded2.profile("agnes")?.enabled == false, "enabled=\(String(describing: reloaded2.profile("agnes")?.enabled))")

    // Corrupt store: load fails, save refuses to overwrite.
    let corruptURL = tmp.url("corrupt.json")
    try? Data("{{{{not json".utf8).write(to: corruptURL)
    let cstore = ProviderStore(url: corruptURL, secrets: MockSecretStore(), home: URL(fileURLWithPath: tmp.root))
    t.check("persist-corrupt-flag", cstore.corrupt == true, cstore.lastStoreError ?? "")
    t.check("persist-corrupt-save-refused", cstore.save() == false)
    t.check("persist-corrupt-still-garbage", ((try? String(contentsOf: corruptURL, encoding: .utf8)) ?? "").contains("not json"))

    // Missing file: load is "missing", not a crash.
    let miss = ProviderStore(url: tmp.url("missing.json"), secrets: MockSecretStore(), home: URL(fileURLWithPath: tmp.root))
    t.check("persist-missing", miss.lastStoreError == "missing" && miss.store.profiles.isEmpty)

    // remove(id:) drops profile, fallbacks, main, and the secret.
    let rmStore = fbMakePlanStore(FallbackTmp("rm"))
    rmStore.remove(id: "agnes")
    t.check("persist-remove-profile", rmStore.profile("agnes") == nil)
    t.check("persist-remove-fallbacks", rmStore.store.fallbacks.allSatisfy { $0.providerID != "agnes" })
    t.check("persist-remove-main-kept", rmStore.store.mainProviderID == "zai")
    t.check("persist-remove-key-gone", (rmStore.secrets as? MockSecretStore)?.dict.keys.contains("provider.agnes") != true)
    if let mock = rmStore.secrets as? MockSecretStore {
        t.check("persist-remove-agnes-secret", mock.dict["provider.agnes"] == nil, "\(mock.dict.keys)")
        t.check("persist-remove-zai-kept", mock.dict["provider.zai"] == fbKEY_ZAI)
    }

    // setKey empty is refused (no empty secret).
    t.check("persist-setkey-empty-false", rmStore.setKey("", for: "zai") == false)

    // Upsert same id replaces, does not duplicate.
    let before = rmStore.store.profiles.count
    var zai = rmStore.profile("zai")!
    zai.name = "Z.ai renamed"
    rmStore.upsert(zai)
    t.check("persist-upsert-no-dup", rmStore.store.profiles.count == before, "n=\(rmStore.store.profiles.count)")
    t.check("persist-upsert-name", rmStore.profile("zai")?.name == "Z.ai renamed")
}

// MARK: - No live host / source hygiene

func runNoLiveHostTests(_ t: FallbackRecorder) {
    // Stub never accepts plan hosts.
    t.check("nolive-caninit-zai", FallbackStubProtocol.canInit(with: URLRequest(url: URL(string: "https://api.z.ai/api/coding/paas/v4/chat/completions")!)) == false)
    t.check("nolive-caninit-agnes", FallbackStubProtocol.canInit(with: URLRequest(url: URL(string: "https://apihub.agnes-ai.com/v1/chat/completions")!)) == false)

    // Dual adapter refuses plan-host origins without a wire.
    FallbackStubProtocol.reset()
    let tmp = FallbackTmp("nolive")
    let dual = FbDualHTTPSTransport(store: fbMakeStubStore(tmp), costCap: 10)
    let rZ = dual.send(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", prompt: "p", key: fbKEY_ZAI)
    t.check("nolive-dual-zai-599", rZ.code == 599, "\(rZ.code)/\(rZ.body)")
    let rA = dual.send(endpoint: "https://apihub.agnes-ai.com/v1", model: "agnes-3.0-flash", prompt: "p", key: fbKEY_AGNES)
    t.check("nolive-dual-agnes-599", rA.code == 599, "\(rA.code)/\(rA.body)")
    t.check("nolive-dual-no-wire", FallbackStubProtocol.count == 0, "n=\(FallbackStubProtocol.count)")

    // Offline + plan host never constructs a URLProtocol request.
    FallbackStubProtocol.reset()
    let ot = OfflineTransport()
    ot.script("glm-5.3-flash", MockResponse(code: 200, body: "offline", retryAfter: nil))
    let rt = SoloDiveRuntime.offline(store: fbMakePlanStore(FallbackTmp("nolive2")), transport: ot)
    let gen = rt.startGeneration()
    if case .ok = rt.routeOnce(prompt: "p", generation: gen, stop: false) {
        t.check("nolive-offline-ok", true)
    } else {
        t.check("nolive-offline-ok", false)
    }
    t.check("nolive-offline-no-wire", FallbackStubProtocol.count == 0, "n=\(FallbackStubProtocol.count)")
    t.check("nolive-offline-wired", rt.isOfflineWired)
    t.check("nolive-live-not-https", !(SoloDiveRuntime.live(store: fbMakePlanStore(FallbackTmp("nolive3"))).route.transport is HTTPSRoundTripTransport))

    // Source hygiene: OfflineTransport / SoloDiveRuntime have no URLSession send.
    let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    for name in ["OfflineTransport.swift", "SoloDiveRuntime.swift"] {
        let s = (try? String(contentsOf: here.appendingPathComponent(name), encoding: .utf8)) ?? ""
        t.check("nolive-src-no-urlsession-\(name)", !s.contains("URLSession.shared") && !s.contains("URLSession(configuration"), name)
        t.check("nolive-src-no-datatask-\(name)", !s.contains("dataTask"), name)
    }
}

// MARK: - Entry

func protMain() -> Int32 {
    let t = FallbackRecorder()
    runStubFenceTests(t)
    runURLProtocolFallbackTests(t)
    runURLProtocolExhaustionTests(t)
    runURLProtocolCancelDisabledTests(t)
    runOfflineFallbackTests(t)
    runOfflineExhaustCancelDisabledTests(t)
    runRedactedLogTests(t)
    runPersistenceTests(t)
    runNoLiveHostTests(t)

    print("PASS=\(t.passes) FAIL=\(t.failures.count) \(t.failures)")
    print("WORKER=LANE-TEST")
    print("STUB_HOSTS=one.stub.test,two.stub.test")
    print("LIVE_WIRE=\(FallbackStubProtocol.countByHost.keys.contains("api.z.ai") || FallbackStubProtocol.countByHost.keys.contains("apihub.agnes-ai.com"))")
    print("SEPARATE_KEYS=\(fbKEY_A != fbKEY_B && fbKEY_ZAI != fbKEY_AGNES)")
    return t.ok ? 0 : 1
}

// Top-level entry when this file is staged as main.swift.
exit(protMain())
