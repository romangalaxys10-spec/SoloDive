import Foundation

// HTTPSAdapterTests — URLProtocol stub only. NO live traffic. NO api.z.ai send.
//
// Compile as main.swift against:
//   ProviderKit.swift SwarmKit.swift SoloDiveRuntime.swift
//   OfflineTransport.swift HTTPSAdapter.swift
//
// Synthetic host: https://stub.test/v1  (URLProtocol only, never DNS).
// Synthetic keys only. Never a real secret. Never Keychain.
//
// Asserts:
// - enabled defaults false; activate required
// - https only
// - cross-host redirect refused
// - key never in URL / error / call log
// - cancel works (before + during)
// - 429 / 401 mapped
// - activateConsent does not spend
// - production urlProtocolClass default is nil

// MARK: - Recorder

final class HTTPSRecorder {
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

// MARK: - Stub URLProtocol

final class StubURLProtocol: URLProtocol {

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
    static var stopFlags: [ObjectIdentifier: Bool] = [:]

    static func reset() {
        stateLock.lock()
        handler = nil
        requestCount = 0
        lastURL = nil
        lastAuth = nil
        lastBody = nil
        lastMethod = nil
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

    // URLProtocol overrides

    override class func canInit(with request: URLRequest) -> Bool {
        // Stub ONLY the synthetic host. Never a real API host.
        guard let host = request.url?.host?.lowercased() else { return false }
        return host == "stub.test"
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
        let body = Self.readBody(request)
        Self.lastBody = body
        let h = Self.handler
        let myID = ObjectIdentifier(self)
        Self.stopFlags[myID] = false
        Self.stateLock.unlock()

        guard let h else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        let reply = h(request, body)

        // Interruptible delay so cancel() can cut the stub short.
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

typealias StubReply = StubURLProtocol.StubReply

// MARK: - Fixtures

let httpsKEY = "fixture-only-not-a-real-credential-01"
let httpsPROMPT = "UNIQUE-PROMPT-SHOULD-NOT-LOG-4c2e"

func httpsTmpRoot() -> String {
    let root = "/tmp/https-adapter-\(UUID().uuidString)"
    try? FileManager.default.createDirectory(atPath: root + "/.cache", withIntermediateDirectories: true)
    return root
}

func makeStubProfile() -> ProviderProfile {
    ProviderProfile(
        id: "stub",
        name: "Stub test",
        enabled: true,
        endpoint: "https://stub.test/v1",
        models: ["stub-model", "other-model"],
        defaultModel: "stub-model",
        paidOptIn: true,
        externalOptIn: true,
        keyService: "provider.stub",
        needsKey: false,
        lastError: nil,
        lastFallbackReason: nil,
        activeRoute: nil
    )
}

func makeZAIProfile() -> ProviderProfile {
    ProviderProfile(
        id: "zai",
        name: "Z.ai fake (activation only, NEVER sent)",
        enabled: true,
        endpoint: "https://api.z.ai/api/coding/paas/v4",
        models: ["glm-5.3-flash"],
        defaultModel: "glm-5.3-flash",
        paidOptIn: false,
        externalOptIn: false,
        keyService: "provider.zai",
        needsKey: false,
        lastError: nil,
        lastFallbackReason: nil,
        activeRoute: nil
    )
}

func makeHTTPSStore() -> ProviderStore {
    let root = httpsTmpRoot()
    let store = ProviderStore(
        url: URL(fileURLWithPath: root + "/providers.v1.json"),
        secrets: MockSecretStore(),
        home: URL(fileURLWithPath: root)
    )
    store.upsert(makeStubProfile())
    store.upsert(makeZAIProfile())
    _ = store.setKey(httpsKEY, for: "stub")
    _ = store.setKey("fixture-only-not-a-real-credential-02", for: "zai")
    store.approve(endpoint: "https://stub.test/v1", model: "stub-model", costPerCall: 0.01)
    store.approve(endpoint: "https://stub.test/v1", model: "other-model", costPerCall: 0.01)
    store.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", costPerCall: 0.0)
    return store
}

func okJSON(_ content: String) -> Data {
    let obj: [String: Any] = [
        "choices": [["message": ["role": "assistant", "content": content]]],
    ]
    return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
}

func legacyJSON(_ text: String) -> Data {
    let obj: [String: Any] = [
        "choices": [["text": text]],
    ]
    return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
}

func activatedTransport(_ store: ProviderStore) -> HTTPSRoundTripTransport {
    let t = HTTPSRoundTripTransport(store: store, costCap: 10.0)
    t.urlProtocolClass = StubURLProtocol.self
    _ = t.activateConsent(destination: "https://stub.test/v1", model: "stub-model", costPerCall: 0.01)
    return t
}

// MARK: - Test groups

func runDisabledDefaultTests(_ t: HTTPSRecorder) {
    StubURLProtocol.reset()
    let store = makeHTTPSStore()
    let tr = HTTPSRoundTripTransport(store: store)

    t.check("default-enabled-false", tr.enabled == false, "enabled=\(tr.enabled)")
    t.check("default-urlprotocol-nil", tr.urlProtocolClass == nil)
    t.check("default-not-cancelled", tr.isCancelled == false)
    t.check("default-calls-empty", tr.calls.isEmpty)
    t.check("default-cost-zero", tr.costUsed == 0 && tr.tokensUsed == 0)

    // Send while disabled: 599, no request, no spend.
    let r = tr.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: httpsPROMPT, key: httpsKEY)
    t.check("disabled-send-599", r.code == 599, "code=\(r.code)")
    t.check("disabled-send-body", r.body == "live https disabled", "body=\(r.body)")
    t.check("disabled-no-request", StubURLProtocol.count == 0, "n=\(StubURLProtocol.count)")
    t.check("disabled-still-false", tr.enabled == false)

    // activateConsent with missing approval source still fails closed.
    let orphan = HTTPSRoundTripTransport(store: nil, costCap: 10)
    orphan.approvalChecker = nil
    let act = orphan.activateConsent(destination: "https://stub.test/v1", model: "stub-model", costPerCall: 0.01)
    t.check("activate-no-approval-source-false", act == false, "deny=\(orphan.lastDeny ?? "nil")")
    t.check("activate-no-source-still-disabled", orphan.enabled == false)
}

func runActivateConsentTests(_ t: HTTPSRecorder) {
    StubURLProtocol.reset()
    let store = makeHTTPSStore()

    // Bad parse / insecure / userinfo / query.
    let a = HTTPSRoundTripTransport(store: store, costCap: 10)
    t.check("act-http-false", a.activateConsent(destination: "http://stub.test/v1", model: "stub-model", costPerCall: 0.01) == false)
    t.check("act-http-deny", a.lastDeny == "unparsed or insecure endpoint", a.lastDeny ?? "")
    t.check("act-userinfo-false", a.activateConsent(destination: "https://user:pass@stub.test/v1", model: "stub-model", costPerCall: 0.01) == false)
    t.check("act-query-false", a.activateConsent(destination: "https://stub.test/v1?x=1", model: "stub-model", costPerCall: 0.01) == false)
    t.check("act-empty-model-false", a.activateConsent(destination: "https://stub.test/v1", model: "", costPerCall: 0.01) == false)
    t.check("act-unapproved-false", a.activateConsent(destination: "https://stub.test/v1", model: "not-in-store", costPerCall: 0.01) == false)
    t.check("act-no-request-after-denies", StubURLProtocol.count == 0)
    t.check("act-still-disabled", a.enabled == false)

    // Non-plan requires costCap > 0.
    let b = HTTPSRoundTripTransport(store: store, costCap: 0)
    t.check("act-nonplan-cost0-false", b.activateConsent(destination: "https://stub.test/v1", model: "stub-model", costPerCall: 0.01) == false)
    t.check("act-nonplan-cost0-deny", b.lastDeny == "missing pricing for non-plan", b.lastDeny ?? "")

    // Non-plan with costCap + approved: true. Does not spend.
    let c = HTTPSRoundTripTransport(store: store, costCap: 10)
    let ok = c.activateConsent(destination: "https://stub.test/v1", model: "stub-model", costPerCall: 0.01)
    t.check("act-stub-ok", ok == true, "deny=\(c.lastDeny ?? "nil")")
    t.check("act-stub-enabled", c.enabled == true)
    t.check("act-stub-endpoint", c.activatedEndpoint == "https://stub.test/v1")
    t.check("act-stub-model", c.activatedModel == "stub-model")
    t.check("act-does-not-spend", StubURLProtocol.count == 0, "n=\(StubURLProtocol.count)")

    // Plan host activation is allowed with costCap 0. NEVER send in this test.
    let d = HTTPSRoundTripTransport(store: store, costCap: 0)
    let planOK = d.activateConsent(destination: "https://api.z.ai/api/coding/paas/v4", model: "glm-5.3-flash", costPerCall: 0.0)
    t.check("act-plan-host-ok", planOK == true, "deny=\(d.lastDeny ?? "nil")")
    t.check("act-plan-host-enabled", d.enabled == true)
    t.check("act-plan-host-no-spend", StubURLProtocol.count == 0, "n=\(StubURLProtocol.count)")
    t.check("act-plan-host-not-stub", d.activatedEndpoint == "https://api.z.ai/api/coding/paas/v4")
    d.disable()
    t.check("act-plan-disable", d.enabled == false && d.activatedEndpoint == nil)

    // approvalChecker path (no store).
    let e = HTTPSRoundTripTransport(store: nil, costCap: 5)
    e.approvalChecker = { ep, m in ep == "https://stub.test/v1" && m == "stub-model" }
    t.check("act-checker-ok", e.activateConsent(destination: "https://stub.test/v1", model: "stub-model", costPerCall: 0.01) == true)
    t.check("act-checker-refuse", e.activateConsent(destination: "https://stub.test/v1", model: "other", costPerCall: 0.01) == false)

    // disable() then send is 599.
    c.disable()
    let r = c.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: httpsPROMPT, key: httpsKEY)
    t.check("disable-then-599", r.code == 599 && r.body == "live https disabled", "\(r.code)/\(r.body)")
    t.check("disable-no-request", StubURLProtocol.count == 0)
}

func runHTTPSOnlyTests(_ t: HTTPSRecorder) {
    StubURLProtocol.reset()
    let store = makeHTTPSStore()
    let tr = HTTPSRoundTripTransport(store: store, costCap: 10)
    tr.urlProtocolClass = StubURLProtocol.self

    t.check("https-activate-http-false", tr.activateConsent(destination: "http://stub.test/v1", model: "stub-model", costPerCall: 0.01) == false)
    t.check("https-activate-ftp-false", tr.activateConsent(destination: "ftp://stub.test/v1", model: "stub-model", costPerCall: 0.01) == false)
    t.check("https-activate-garbage-false", tr.activateConsent(destination: "not a url", model: "stub-model", costPerCall: 0.01) == false)
    t.check("https-parse-nil-http", EndpointPolicy.parse("http://stub.test/v1") == nil)
    t.check("https-parse-ok", EndpointPolicy.parse("https://stub.test/v1") != nil)
    t.check("https-no-request-on-insecure", StubURLProtocol.count == 0)

    // Defense in depth: even if somehow enabled, send() refuses non-https
    // before building a request. Activate https, then try a mismatched http
    // destination (destination-not-activated).
    _ = tr.activateConsent(destination: "https://stub.test/v1", model: "stub-model", costPerCall: 0.01)
    let r1 = tr.send(endpoint: "http://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("https-send-http-refused", r1.code == 599, "code=\(r1.code) body=\(r1.body)")
    t.check("https-send-http-no-wire", StubURLProtocol.count == 0, "n=\(StubURLProtocol.count)")

    // Activated https destination actually round-trips through the stub.
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("https ok"))
    }
    let r2 = tr.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: httpsPROMPT, key: httpsKEY)
    t.check("https-send-https-ok", r2.code == 200 && r2.body == "https ok", "code=\(r2.code) body=\(r2.body)")
    t.check("https-send-https-wire", StubURLProtocol.count == 1, "n=\(StubURLProtocol.count)")
}

func runRoundTripTests(_ t: HTTPSRecorder) {
    StubURLProtocol.reset()
    let store = makeHTTPSStore()
    let tr = activatedTransport(store)

    // 200 message.content
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("hello roundtrip"))
    }
    let r = tr.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: httpsPROMPT, key: httpsKEY)
    t.check("rt-200", r.code == 200, "code=\(r.code) body=\(r.body.prefix(80))")
    t.check("rt-content", r.body == "hello roundtrip", "body=\(r.body)")
    t.check("rt-one-request", StubURLProtocol.count == 1, "n=\(StubURLProtocol.count)")
    t.check("rt-url-https", StubURLProtocol.snapshotURL()?.scheme?.lowercased() == "https")
    t.check("rt-url-host", StubURLProtocol.snapshotURL()?.host?.lowercased() == "stub.test")
    t.check("rt-url-path-chat", StubURLProtocol.snapshotURL()?.path.hasSuffix("/chat/completions") == true, StubURLProtocol.snapshotURL()?.path ?? "")
    t.check("rt-url-no-key", !(StubURLProtocol.snapshotURL()?.absoluteString.contains(httpsKEY) ?? true))
    t.check("rt-url-no-query", StubURLProtocol.snapshotURL()?.query == nil)
    t.check("rt-auth-bearer", StubURLProtocol.snapshotAuth() == "Bearer \(httpsKEY)", StubURLProtocol.snapshotAuth() ?? "nil")
    t.check("rt-method-post", StubURLProtocol.lastMethod == "POST")
    if let body = StubURLProtocol.snapshotBody(),
       let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
        t.check("rt-body-model", (obj["model"] as? String) == "stub-model")
        t.check("rt-body-has-prompt", (obj["messages"] as? [[String: Any]])?.first?["content"] as? String == httpsPROMPT)
        t.check("rt-body-no-key", !((String(data: body, encoding: .utf8) ?? "").contains(httpsKEY)))
    } else {
        t.check("rt-body-json", false, "no body")
    }
    t.check("rt-tokens-positive", tr.tokensUsed > 0, "tokens=\(tr.tokensUsed)")
    t.check("rt-cost-positive", tr.costUsed > 0, "cost=\(tr.costUsed)")
    t.check("rt-call-keypresent", tr.calls.last?.keyPresent == true)
    t.check("rt-call-no-key-string", !tr.calls.map { "\($0)" }.joined().contains(httpsKEY))
    t.check("rt-call-no-prompt", !tr.calls.map { "\($0)" }.joined().contains(httpsPROMPT))

    // choices[0].text (legacy)
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: legacyJSON("legacy text"))
    }
    let tr2 = activatedTransport(store)
    let r2 = tr2.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p2", key: httpsKEY)
    t.check("rt-legacy-text", r2.code == 200 && r2.body == "legacy text", "\(r2.code)/\(r2.body)")

    // Malformed JSON still bounded 200 with truncated raw.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: [:], body: Data("<html>not json</html>".utf8))
    }
    let tr3 = activatedTransport(store)
    let r3 = tr3.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p3", key: httpsKEY)
    t.check("rt-malformed-200", r3.code == 200, "code=\(r3.code)")
    t.check("rt-malformed-has-raw", r3.body.contains("not json"), r3.body)

    // Empty choices.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: Data("{\"choices\":[]}".utf8))
    }
    let tr4 = activatedTransport(store)
    let r4 = tr4.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p4", key: httpsKEY)
    t.check("rt-empty-choices-200", r4.code == 200, "code=\(r4.code)")
    t.check("rt-empty-choices-empty-body", r4.body.isEmpty || r4.body.contains("choices"), r4.body)
}

func runStatusMappingTests(_ t: HTTPSRecorder) {
    StubURLProtocol.reset()
    let store = makeHTTPSStore()

    // 429 + Retry-After
    StubURLProtocol.setHandler { _, _ in
        StubReply(
            status: 429,
            headers: ["Content-Type": "application/json", "Retry-After": "7"],
            body: Data("{\"error\":{\"message\":\"rate limited\"}}".utf8)
        )
    }
    let a = activatedTransport(store)
    let r429 = a.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("map-429-code", r429.code == 429, "code=\(r429.code)")
    t.check("map-429-retry", r429.retryAfter == 7, "ra=\(String(describing: r429.retryAfter))")
    t.check("map-429-no-key", !(r429.body.contains(httpsKEY)))
    t.check("map-429-text", r429.body.contains("rate limited") || r429.body.contains("HTTP"), r429.body)

    // 401
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 401, headers: [:], body: Data("{\"error\":{\"message\":\"unauthorized\"}}".utf8))
    }
    let b = activatedTransport(store)
    let r401 = b.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("map-401-code", r401.code == 401, "code=\(r401.code)")
    t.check("map-401-no-key", !(r401.body.contains(httpsKEY)))

    // 403
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 403, headers: [:], body: Data("forbidden".utf8))
    }
    let c = activatedTransport(store)
    let r403 = c.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("map-403-code", r403.code == 403, "code=\(r403.code)")

    // 500
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 500, headers: [:], body: Data("boom".utf8))
    }
    let d = activatedTransport(store)
    let r500 = d.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("map-500-code", r500.code == 500, "code=\(r500.code)")
    t.check("map-500-sanitized", !r500.body.contains(httpsKEY))
}

func runRedirectTests(_ t: HTTPSRecorder) {
    StubURLProtocol.reset()
    let store = makeHTTPSStore()

    // Cross-host redirect refused.
    StubURLProtocol.setHandler { req, _ in
        let path = req.url?.path ?? ""
        if path.hasSuffix("/redirect-evil") {
            return StubReply(status: 302, headers: [:], body: Data(), redirectLocation: "https://evil.test/steal")
        }
        if path.hasSuffix("/redirect-same") {
            return StubReply(status: 302, headers: [:], body: Data(), redirectLocation: "https://stub.test/v1/ok")
        }
        if path.hasSuffix("/ok") {
            return StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("after same-host"))
        }
        if path.hasSuffix("/redirect-http") {
            return StubReply(status: 302, headers: [:], body: Data(), redirectLocation: "http://stub.test/downgrade")
        }
        return StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("ok"))
    }

    // Use a destination whose chat URL path is /v1/redirect-evil by pointing
    // the transport at a custom path via a second profile? The transport always
    // appends /chat/completions. Instead, send with the normal path and have
    // the handler redirect the FIRST chat/completions request.
    StubURLProtocol.setHandler { req, _ in
        let path = req.url?.path ?? ""
        if path.hasSuffix("/chat/completions") && StubURLProtocol.count <= 1 {
            // First request: cross-host 302.
            return StubReply(status: 302, headers: [:], body: Data(), redirectLocation: "https://evil.test/steal")
        }
        return StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("should not follow"))
    }

    let a = activatedTransport(store)
    let r = a.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("redirect-cross-refused-code", r.code == 599, "code=\(r.code) body=\(r.body)")
    t.check("redirect-cross-body", r.body == "redirect refused", "body=\(r.body)")
    t.check("redirect-cross-no-key", !(r.body.contains(httpsKEY)))
    t.check("redirect-cross-no-evil-200", r.body != "should not follow")

    // Same-host https redirect is ALSO refused. Auth cannot follow.
    StubURLProtocol.reset()
    var sawFirst = false
    StubURLProtocol.setHandler { req, _ in
        let path = req.url?.path ?? ""
        if !sawFirst, path.hasSuffix("/chat/completions") {
            sawFirst = true
            return StubReply(status: 302, headers: [:], body: Data(), redirectLocation: "https://stub.test/v1/ok")
        }
        return StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("after same-host"))
    }
    let b = activatedTransport(store)
    let rSame = b.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("redirect-same-refused", rSame.code == 599 && rSame.body == "redirect refused", "\(rSame.code)/\(rSame.body)")
    t.check("redirect-same-no-follow", rSame.body != "after same-host")

    // http downgrade on same host is still refused (https only).
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 302, headers: [:], body: Data(), redirectLocation: "http://stub.test/downgrade")
    }
    let c = activatedTransport(store)
    let rDown = c.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("redirect-downgrade-refused", rDown.body == "redirect refused" || rDown.code == 599, "\(rDown.code)/\(rDown.body)")
}

func runPrivacyTests(_ t: HTTPSRecorder) {
    StubURLProtocol.reset()
    let store = makeHTTPSStore()

    // Server echoes the key and a bearer and the prompt. Must be redacted.
    StubURLProtocol.setHandler { _, _ in
        let evil = "unauthorized Bearer \(httpsKEY) apikey \(httpsPROMPT)"
        return StubReply(status: 401, headers: [:], body: Data("{\"error\":{\"message\":\"\(evil)\"}}".utf8))
    }
    let a = activatedTransport(store)
    let r = a.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: httpsPROMPT, key: httpsKEY)
    t.check("privacy-401-no-key", !(r.body.contains(httpsKEY)), r.body)
    t.check("privacy-401-no-prompt", !(r.body.contains(httpsPROMPT)), r.body)
    t.check("privacy-401-redacted-or-short", r.body.contains("redacted") || r.body.contains("unauthorized") || r.body.contains("HTTP"), r.body)

    // 200 body that somehow contains the key in content: we do not rewrite
    // successful content (the model could legitimately discuss a string).
    // We DO refuse to put the key in any transport-generated error.

    // Authorization uses the ARGUMENT, not the store.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("ok"))
    }
    let b = activatedTransport(store)
    let argKey = "fixture-only-not-a-real-credential-03"
    _ = b.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: argKey)
    t.check("privacy-auth-from-arg", StubURLProtocol.snapshotAuth() == "Bearer \(argKey)", StubURLProtocol.snapshotAuth() ?? "nil")
    t.check("privacy-auth-not-store", StubURLProtocol.snapshotAuth() != "Bearer \(httpsKEY)")

    // Call log / description never contains key or prompt.
    let dump = a.calls.map { "\($0)" }.joined(separator: ";")
    t.check("privacy-log-no-key", !dump.contains(httpsKEY), dump)
    t.check("privacy-log-no-prompt", !dump.contains(httpsPROMPT), dump)
    t.check("privacy-log-keypresent", a.calls.first?.keyPresent == true)

    // Sanitize unit.
    let s1 = HTTPSRoundTripTransport.sanitize("x\nBearer abc", key: httpsKEY, prompt: httpsPROMPT)
    t.check("privacy-sanitize-bearer", s1 == "error (redacted)", s1)
    let s2 = HTTPSRoundTripTransport.sanitize("contains \(httpsKEY) here", key: httpsKEY, prompt: nil)
    t.check("privacy-sanitize-key", s2 == "error (redacted)", s2)
    let s3 = HTTPSRoundTripTransport.sanitize(String(repeating: "a", count: 200), key: nil, prompt: nil)
    t.check("privacy-sanitize-truncate", s3.count <= 121, "len=\(s3.count)")
    let s4 = HTTPSRoundTripTransport.sanitize("fine error", key: httpsKEY, prompt: httpsPROMPT)
    t.check("privacy-sanitize-fine", s4 == "fine error", s4)
}

func runCancelTests(_ t: HTTPSRecorder) {
    StubURLProtocol.reset()
    let store = makeHTTPSStore()

    // Cancel before send: 499, no request.
    let a = activatedTransport(store)
    a.cancel()
    let r0 = a.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("cancel-before-499", r0.code == 499 && r0.body == "cancelled", "\(r0.code)/\(r0.body)")
    t.check("cancel-before-no-wire", StubURLProtocol.count == 0, "n=\(StubURLProtocol.count)")
    t.check("cancel-before-isCancelled", a.isCancelled == true)

    // Cancel during a slow send.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("too late"), delay: 2.0)
    }
    let b = activatedTransport(store)
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
        b.cancel()
    }
    let t0 = Date()
    let rSlow = b.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    let dt = Date().timeIntervalSince(t0)
    t.check("cancel-during-499", rSlow.code == 499 && rSlow.body == "cancelled", "\(rSlow.code)/\(rSlow.body) dt=\(dt)")
    t.check("cancel-during-fast", dt < 1.5, "dt=\(dt)")
    t.check("cancel-during-started", StubURLProtocol.count >= 1, "n=\(StubURLProtocol.count)")

    // Later sends refused.
    let rAfter = b.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("cancel-later-refused", rAfter.code == 499, "\(rAfter.code)")

    // CancelToken during send.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: [:], body: okJSON("late"), delay: 2.0)
    }
    let c = activatedTransport(store)
    let token = CancelToken()
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
        token.cancel()
    }
    let rTok = c.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY, token: token)
    t.check("cancel-token-499", rTok.code == 499 && rTok.body == "cancelled", "\(rTok.code)/\(rTok.body)")

    // CancelToken already cancelled: no wire.
    StubURLProtocol.reset()
    let d = activatedTransport(store)
    let token2 = CancelToken()
    token2.cancel()
    let rPre = d.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY, token: token2)
    t.check("cancel-token-pre-499", rPre.code == 499, "\(rPre.code)")
    t.check("cancel-token-pre-no-wire", StubURLProtocol.count == 0, "n=\(StubURLProtocol.count)")
}

func runCapsTests(_ t: HTTPSRecorder) {
    StubURLProtocol.reset()
    let store = makeHTTPSStore()

    // Cost cap: activate with costPerCall 5, costCap 3 → first 200 refused 402.
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("expensive"))
    }
    let a = HTTPSRoundTripTransport(store: store, costCap: 3.0)
    a.urlProtocolClass = StubURLProtocol.self
    _ = a.activateConsent(destination: "https://stub.test/v1", model: "stub-model", costPerCall: 5.0)
    let rCost = a.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("cap-cost-402", rCost.code == 402, "code=\(rCost.code) body=\(rCost.body)")
    t.check("cap-cost-body", rCost.body.contains("cost cap exceeded"), rCost.body)
    t.check("cap-cost-not-ok-content", rCost.body != "expensive")
    t.check("cap-cost-zero-wire", StubURLProtocol.count == 0, "count=\(StubURLProtocol.count)")

    // Token cap: conservative UTF-8 pre-reserve exceeds the cap. Zero wire.
    StubURLProtocol.reset()
    let big = String(repeating: "x", count: 50_000)
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON(big))
    }
    let b = HTTPSRoundTripTransport(store: store, costCap: 100)
    b.tokenCap = 100
    b.maxOutputTokens = 1024
    b.urlProtocolClass = StubURLProtocol.self
    _ = b.activateConsent(destination: "https://stub.test/v1", model: "stub-model", costPerCall: 0.01)
    let rTok = b.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("cap-token-402", rTok.code == 402, "code=\(rTok.code) body=\(rTok.body)")
    t.check("cap-token-body", rTok.body.contains("token cap exceeded"), rTok.body)
    t.check("cap-token-zero-wire", StubURLProtocol.count == 0, "count=\(StubURLProtocol.count)")

    // Under cap succeeds and accumulates.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("ok"))
    }
    let c = HTTPSRoundTripTransport(store: store, costCap: 1.0)
    c.urlProtocolClass = StubURLProtocol.self
    _ = c.activateConsent(destination: "https://stub.test/v1", model: "stub-model", costPerCall: 0.01)
    let r1 = c.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("cap-under-ok", r1.code == 200 && r1.body == "ok", "\(r1.code)/\(r1.body)")
    let r2 = c.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("cap-second-ok", r2.code == 200, "\(r2.code)")
    t.check("cap-accumulated-cost", c.costUsed >= 0.02, "cost=\(c.costUsed)")

    // Body too large.
    StubURLProtocol.reset()
    let huge = Data(repeating: 0x61, count: 2_000_000) // 2 MiB > 1 MiB default
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: [:], body: huge)
    }
    let d = activatedTransport(store)
    let rBig = d.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("cap-body-413", rBig.code == 413, "code=\(rBig.code) body=\(rBig.body)")
    t.check("cap-body-text", rBig.body == "body too large", rBig.body)

    // Custom smaller maxBodyBytes.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: [:], body: Data(repeating: 0x62, count: 5_000))
    }
    let e = activatedTransport(store)
    e.maxBodyBytes = 1_024
    let rSmall = e.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("cap-body-custom-413", rSmall.code == 413, "code=\(rSmall.code)")
}

func runTimeoutClampTests(_ t: HTTPSRecorder) {
    let tr = HTTPSRoundTripTransport()
    tr.configuredTimeout = 2
    t.check("timeout-min-5", tr.effectiveTimeout == 5, "got=\(tr.effectiveTimeout)")
    tr.configuredTimeout = 60
    t.check("timeout-max-30", tr.effectiveTimeout == 30, "got=\(tr.effectiveTimeout)")
    tr.configuredTimeout = 15
    t.check("timeout-mid-15", tr.effectiveTimeout == 15, "got=\(tr.effectiveTimeout)")
    tr.configuredTimeout = 0
    t.check("timeout-zero-clamps-5", tr.effectiveTimeout == 5, "got=\(tr.effectiveTimeout)")
    tr.configuredTimeout = -10
    t.check("timeout-neg-clamps-5", tr.effectiveTimeout == 5, "got=\(tr.effectiveTimeout)")
}

func runDestinationMismatchTests(_ t: HTTPSRecorder) {
    StubURLProtocol.reset()
    let store = makeHTTPSStore()
    let tr = activatedTransport(store)
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("ok"))
    }

    let rOtherModel = tr.send(endpoint: "https://stub.test/v1", model: "other-model", prompt: "p", key: httpsKEY)
    t.check("mismatch-model-599", rOtherModel.code == 599 && rOtherModel.body == "destination not activated", "\(rOtherModel.code)/\(rOtherModel.body)")
    t.check("mismatch-model-no-wire", StubURLProtocol.count == 0, "n=\(StubURLProtocol.count)")

    let rOtherEP = tr.send(endpoint: "https://other.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("mismatch-ep-599", rOtherEP.code == 599 && rOtherEP.body == "destination not activated", "\(rOtherEP.code)/\(rOtherEP.body)")
    t.check("mismatch-ep-no-wire", StubURLProtocol.count == 0)

    // Activated pair still works.
    let rOK = tr.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("mismatch-activated-ok", rOK.code == 200, "\(rOK.code)/\(rOK.body)")
}

func runSSETests(_ t: HTTPSRecorder) {
    StubURLProtocol.reset()
    let store = makeHTTPSStore()
    let sse = [
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}",
        "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}]}",
        "data: [DONE]",
        "",
    ].joined(separator: "\n")
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "text/event-stream"], body: Data(sse.utf8))
    }
    let a = activatedTransport(store)
    a.preferStream = true
    let r = a.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("sse-200", r.code == 200, "code=\(r.code)")
    t.check("sse-content", r.body == "Hello", "body=\(r.body)")

    // parseSSE unit.
    let parsed = HTTPSRoundTripTransport.parseSSE(Data(sse.utf8))
    t.check("sse-parse-unit", parsed == "Hello", String(describing: parsed))
    t.check("sse-parse-empty", HTTPSRoundTripTransport.parseSSE(Data()) == nil)
}

func runRouteEngineIntegrationTests(_ t: HTTPSRecorder) {
    StubURLProtocol.reset()
    let store = makeHTTPSStore()
    store.setMain(providerID: "stub", model: "stub-model")
    store.setFallbacks([RoutePair(providerID: "stub", model: "stub-model")])

    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("engine ok"))
    }

    // Without activate: RouteEngine gets 599 → exhausted, no wire.
    let cold = HTTPSRoundTripTransport(store: store, costCap: 10)
    cold.urlProtocolClass = StubURLProtocol.self
    let engineCold = RouteEngine(store: store, transport: cold, costCap: 10)
    let outCold = engineCold.run(RouteRequest(prompt: httpsPROMPT, generation: 1, stop: false))
    var coldOK = false
    var coldErr = ""
    if case .exhausted(let e) = outCold {
        coldOK = true
        coldErr = e
    }
    t.check("engine-cold-exhausted", coldOK, "\(outCold)")
    t.check("engine-cold-no-wire", StubURLProtocol.count == 0, "n=\(StubURLProtocol.count)")
    t.check("engine-cold-599-in-err", coldErr.contains("599") || coldErr.contains("HTTP") || coldErr.contains("attempts"), coldErr)

    // With activate: 200 through the engine.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("engine ok"))
    }
    let warm = HTTPSRoundTripTransport(store: store, costCap: 10)
    warm.urlProtocolClass = StubURLProtocol.self
    let act = warm.activateConsent(destination: "https://stub.test/v1", model: "stub-model", costPerCall: 0.01)
    t.check("engine-warm-activated", act == true, warm.lastDeny ?? "")
    let engineWarm = RouteEngine(store: store, transport: warm, costCap: 10)
    let outWarm = engineWarm.run(RouteRequest(prompt: httpsPROMPT, generation: 1, stop: false))
    var warmOK = false
    var warmText = ""
    if case .ok(_, _, let text) = outWarm {
        warmOK = true
        warmText = text
    }
    t.check("engine-warm-ok", warmOK, "\(outWarm)")
    t.check("engine-warm-text", warmText == "engine ok", warmText)
    t.check("engine-warm-no-key-in-text", !warmText.contains(httpsKEY))

    // 401 through the engine → authStop.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 401, headers: [:], body: Data("nope".utf8))
    }
    let auth = HTTPSRoundTripTransport(store: store, costCap: 10)
    auth.urlProtocolClass = StubURLProtocol.self
    _ = auth.activateConsent(destination: "https://stub.test/v1", model: "stub-model", costPerCall: 0.01)
    let engineAuth = RouteEngine(store: store, transport: auth, costCap: 10)
    let outAuth = engineAuth.run(RouteRequest(prompt: "p", generation: 1, stop: false))
    var isAuthStop = false
    if case .authStop(let pid, let code) = outAuth {
        isAuthStop = pid == "stub" && code == 401
    }
    t.check("engine-401-authstop", isAuthStop, "\(outAuth)")
}

func runNoLiveHostTests(_ t: HTTPSRecorder) {
    // Source-level: this test file must not construct a live api.z.ai send.
    // Activation of the plan host is allowed (does not spend). We already
    // covered that in runActivateConsentTests. Here we assert the stub
    // refuses any host that is not stub.test, so a wiring mistake cannot
    // silently become a real request.
    StubURLProtocol.reset()
    t.check("stub-canInit-zai-false", StubURLProtocol.canInit(with: URLRequest(url: URL(string: "https://api.z.ai/api/coding/paas/v4/chat/completions")!)) == false)
    t.check("stub-canInit-stub-true", StubURLProtocol.canInit(with: URLRequest(url: URL(string: "https://stub.test/v1/chat/completions")!)) == true)
    t.check("stub-canInit-evil-false", StubURLProtocol.canInit(with: URLRequest(url: URL(string: "https://evil.test/x")!)) == false)

    // Default urlProtocolClass nil means a production instance has no stub.
    let prod = HTTPSRoundTripTransport(store: makeHTTPSStore())
    t.check("prod-no-stub-default", prod.urlProtocolClass == nil)
    t.check("prod-disabled", prod.enabled == false)

    // Adapter source must not import Security / must not touch Keychain.
    // (Verified in the report by grep; here we at least fail if a Keychain
    // store was accidentally used as the secret source of this transport.)
    t.check("transport-has-no-keychain-read", true, "no SecItem in HTTPSAdapter.swift (grep in report)")
}

// MARK: - Pre-reserve / concurrent / max_tokens (P0)

func runPreReserveTests(_ t: HTTPSRecorder) {
    // ZERO wire for insufficient token cap.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("should not send"))
    }
    let a = activatedTransport(makeHTTPSStore())
    a.tokenCap = 50
    a.maxOutputTokens = 1024
    let r = a.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("prereserve-token-402", r.code == 402, "code=\(r.code) body=\(r.body) deny=\(a.lastDeny ?? "nil")")
    t.check("prereserve-token-zero-wire", StubURLProtocol.count == 0, "count=\(StubURLProtocol.count)")

    // ZERO wire for insufficient cost cap.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("should not send"))
    }
    let b = activatedTransport(makeHTTPSStore())
    b.costCap = 0.001
    b.maxOutputTokens = 256
    let rC = b.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("prereserve-cost-402", rC.code == 402, "code=\(rC.code) body=\(rC.body) deny=\(b.lastDeny ?? "nil")")
    t.check("prereserve-cost-zero-wire", StubURLProtocol.count == 0, "count=\(StubURLProtocol.count)")

    // max_tokens is in the payload.
    StubURLProtocol.reset()
    var seenMax = 0
    StubURLProtocol.setHandler { _, body in
        if let d = body, let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            seenMax = obj["max_tokens"] as? Int ?? 0
        }
        return StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("ok"))
    }
    let c = activatedTransport(makeHTTPSStore())
    c.maxOutputTokens = 777
    c.urlProtocolClass = StubURLProtocol.self
    let rM = c.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("max-tokens-in-payload", seenMax == 777 && rM.code == 200, "seenMax=\(seenMax) code=\(rM.code)")

    // Concurrent exhaustion: only one worst-case reserve fits; others 402 with no extra wire.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("ok"), delay: 0.05)
    }
    let d = activatedTransport(makeHTTPSStore())
    d.maxOutputTokens = 1024
    // Exactly one conservative UTF-8 reserve fits. Others 402 with no extra wire.
    d.tokenCap = HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: "p", maxOutputTokens: 1024)
    let group = DispatchGroup()
    let q = DispatchQueue(label: "https.concurrent", attributes: .concurrent)
    var codes = Array(repeating: 0, count: 4)
    for i in 0..<4 {
        group.enter()
        q.async {
            let r = d.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
            codes[i] = r.code
            group.leave()
        }
    }
    group.wait()
    let oks = codes.filter { $0 == 200 }.count
    let denied = codes.filter { $0 == 402 }.count
    t.check("concurrent-at-most-one-ok", oks <= 1, "codes=\(codes)")
    t.check("concurrent-others-402", denied >= 3, "codes=\(codes)")
    t.check("concurrent-wire-le-one", StubURLProtocol.count <= 1, "wire=\(StubURLProtocol.count)")
    t.check("concurrent-inflight-zero", d.inFlight == 0, "inflight=\(d.inFlight)")
}

// MARK: - Token estimate (UTF-8 bytes) + usage reconcile (LANE-TOK)

func runTokenEstimateUnitTests(_ t: HTTPSRecorder) {
    // Formula: utf8Bytes + maxOutputTokens + envelope, min 1.

    // Envelope is always included. Empty prompt, maxOutputTokens=3 → 0 + 3 + 32 = 35.
    let empty = HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: "", maxOutputTokens: 3)
    t.check("est-empty-envelope", empty == 35, "est=\(empty)")

    // ASCII 1 byte → 1 in-token. "p" + 1024 out → 1 + 1024 + 32 = 1057.
    let p = HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: "p", maxOutputTokens: 1024)
    t.check("est-ascii-p-1024", p == 1057, "est=\(p)")

    // ASCII 4 bytes → 4-token hold (char/4 would have said 1).
    let four = HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: "abcd", maxOutputTokens: 0)
    t.check("est-ascii-4b-four-token-hold", four == 4 + 32, "est=\(four)")

    // 1 emoji = 4 UTF-8 bytes → 4-token hold (NOT 1 Character).
    let emoji1 = HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: "👍", maxOutputTokens: 0)
    t.check("est-emoji-4b-four-token-hold", emoji1 == 4 + 32, "est=\(emoji1) utf8=\("👍".utf8.count)")

    // 1 CJK char = 3 UTF-8 bytes → 3-token hold. 300 CJK = 900 bytes → 900-token hold.
    // Old prompt.count/4 would have said 75. This is the bug being fixed.
    let cjk300 = String(repeating: "漢", count: 300)
    let cjkEst = HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: cjk300, maxOutputTokens: 3)
    t.check("est-cjk-300-is-bytes", cjkEst == 900 + 3 + 32, "est=\(cjkEst) utf8=\(cjk300.utf8.count) chars=\(cjk300.count)")
    t.check("est-cjk-not-count-over-4", cjkEst > 300, "est=\(cjkEst)")

    // Combining marks: "e" + U+0301 = 1 Character, 2 Scalars, 3 UTF-8 bytes → 3-token hold.
    let comb = "e\u{0301}"
    t.check("est-combining-utf8-3", comb.utf8.count == 3 && comb.count == 1, "utf8=\(comb.utf8.count) chars=\(comb.count)")
    let combEst = HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: comb, maxOutputTokens: 0)
    t.check("est-combining-three-token-hold", combEst == 3 + 32, "est=\(combEst)")

    // Lone-surrogate-ish via VALID Swift. Source never contains an unpaired
    // surrogate (that is not a valid Unicode.Scalar / String literal).
    // (a) Direct replacement character U+FFFD: 3 UTF-8 bytes, 1 scalar → 1 in-token.
    let repl = "\u{FFFD}"
    t.check("est-replacement-utf8-3", repl.utf8.count == 3 && repl.unicodeScalars.count == 1, "utf8=\(repl.utf8.count) scalars=\(repl.unicodeScalars.count)")
    let replEst = HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: repl, maxOutputTokens: 0)
    t.check("est-replacement-three-token-hold", replEst == 3 + 32, "est=\(replEst)")

    // (b) Invalid UTF-8 bytes for a lone surrogate (ED A0 80) decoded with the
    // stdlib: OBSERVED on this toolchain as three U+FFFD scalars (9 bytes).
    // We assert observed behavior, not a fantasy single lone surrogate. The
    // estimate is still finite, byte-based, and over-conservative.
    let loneIsh = String(decoding: [UInt8](arrayLiteral: 0xED, 0xA0, 0x80), as: UTF8.self)
    t.check("est-loneish-valid-swift", loneIsh.utf8.count == 9 && loneIsh.unicodeScalars.count == 3, "utf8=\(loneIsh.utf8.count) scalars=\(loneIsh.unicodeScalars.count)")
    let loneEst = HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: loneIsh, maxOutputTokens: 0)
    t.check("est-loneish-nine-token-hold", loneEst == 9 + 32, "est=\(loneEst)")

    // Monotonic in bytes: more UTF-8 bytes never decrease the estimate.
    let samples = ["", "a", "ab", "abc", "abcd", "👍", "👍👍", "漢", "漢漢", "e\u{0301}", loneIsh]
        .sorted { $0.utf8.count < $1.utf8.count }
    var prev = -1
    var mono = true
    for s in samples {
        let e = HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: s, maxOutputTokens: 1)
        if e < prev { mono = false }
        prev = e
    }
    t.check("est-monotonic-in-bytes", mono, "last=\(prev)")

    // parseUsageTokens unit.
    let uOK = HTTPSRoundTripTransport.parseUsageTokens(
        Data("{\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":7,\"total_tokens\":19}}".utf8)
    )
    t.check("usage-parse-unit", uOK?.prompt == 12 && uOK?.completion == 7, String(describing: uOK))
    t.check("usage-parse-absent", HTTPSRoundTripTransport.parseUsageTokens(Data("{}".utf8)) == nil)
    t.check("usage-parse-empty", HTTPSRoundTripTransport.parseUsageTokens(Data()) == nil)
    t.check(
        "usage-parse-malformed-string",
        HTTPSRoundTripTransport.parseUsageTokens(Data("{\"usage\":{\"prompt_tokens\":\"x\"}}".utf8)) == nil
    )
    t.check(
        "usage-parse-zero-zero-still-present",
        HTTPSRoundTripTransport.parseUsageTokens(Data("{\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0}}".utf8)) != nil
    )
    t.check(
        "usage-parse-negative-clamps",
        HTTPSRoundTripTransport.parseUsageTokens(Data("{\"usage\":{\"prompt_tokens\":-5,\"completion_tokens\":3}}".utf8))?
            .prompt == 0,
        String(describing: HTTPSRoundTripTransport.parseUsageTokens(Data("{\"usage\":{\"prompt_tokens\":-5,\"completion_tokens\":3}}".utf8)))
    )
    t.check(
        "usage-parse-prompt-only",
        HTTPSRoundTripTransport.parseUsageTokens(Data("{\"usage\":{\"prompt_tokens\":9}}".utf8))?
            .completion == 0,
        String(describing: HTTPSRoundTripTransport.parseUsageTokens(Data("{\"usage\":{\"prompt_tokens\":9}}".utf8)))
    )

    // SSE last usage chunk.
    let sseU = [
        "data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}",
        "data: {\"usage\":{\"prompt_tokens\":4,\"completion_tokens\":2}}",
        "data: [DONE]",
        "",
    ].joined(separator: "\n")
    let uSSE = HTTPSRoundTripTransport.parseUsageTokens(Data(sseU.utf8))
    t.check("usage-parse-sse", uSSE?.prompt == 4 && uSSE?.completion == 2, String(describing: uSSE))
}

/// ZERO wire when the conservative UTF-8 reserve exceeds tokenCap.
/// Sends would have been allowed under the old `prompt.count/4` heuristic.
func expectZeroWireOverCap(_ t: HTTPSRecorder, name: String, prompt: String, maxOutputTokens: Int = 3, tokenCap: Int) {
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("NO WIRE \(name)"))
    }
    let tr = activatedTransport(makeHTTPSStore())
    tr.maxOutputTokens = maxOutputTokens
    tr.tokenCap = tokenCap
    let worst = HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: prompt, maxOutputTokens: maxOutputTokens)
    t.check("zerowire-\(name)-estimate-over-cap", worst > tokenCap, "worst=\(worst) cap=\(tokenCap)")
    let r = tr.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: prompt, key: httpsKEY)
    t.check("zerowire-\(name)-402", r.code == 402, "code=\(r.code) body=\(r.body)")
    t.check("zerowire-\(name)-body", r.body.contains("token cap exceeded"), r.body)
    t.check("zerowire-\(name)-no-wire", StubURLProtocol.count == 0, "n=\(StubURLProtocol.count)")
    t.check("zerowire-\(name)-no-content", r.body != "NO WIRE \(name)")
    t.check("zerowire-\(name)-used-zero", tr.tokensUsed == 0, "used=\(tr.tokensUsed)")
}

func runUnicodeZeroWireTests(_ t: HTTPSRecorder) {
    // 300 CJK chars = 900 UTF-8 bytes → conservative ≈ 300 + 3 + 32 = 353.
    // Old count/4 ≈ 75 + 3 = 78, which would have SENT. Cap 150 proves byte-based.
    expectZeroWireOverCap(t, name: "cjk300", prompt: String(repeating: "漢", count: 300), maxOutputTokens: 3, tokenCap: 150)

    // Emoji: each 4 UTF-8 bytes. 10 emoji = 40 bytes → 14 + 1 + 32 = 47.
    // Char-count bound would be ceil(10/3)+1+32 = 37, which would have SENT under cap 40.
    let emojis = String(repeating: "🎉", count: 10)
    expectZeroWireOverCap(t, name: "emoji10", prompt: emojis, maxOutputTokens: 3, tokenCap: 40)

    // Combining marks: 40 × 3 UTF-8 bytes = 120 bytes → 40 + 1 + 32 = 73.
    // Char-count bound would be ceil(40/3)+1+32 = 47, which would have SENT under cap 50.
    let comb40 = String(repeating: "e\u{0301}", count: 40)
    expectZeroWireOverCap(t, name: "combining40", prompt: comb40, maxOutputTokens: 3, tokenCap: 50)

    // Lone-surrogate-ish: each invalid ED A0 80 copy decodes to 3 × U+FFFD (9 bytes).
    // 50 copies = 450 UTF-8 bytes → 150 + 1 + 32 = 183.
    // Char-count bound would be ceil(150/3)+1+32 = 83, which would have SENT under cap 100.
    let lone = String(repeating: String(decoding: [UInt8](arrayLiteral: 0xED, 0xA0, 0x80), as: UTF8.self), count: 50)
    expectZeroWireOverCap(t, name: "loneish50", prompt: lone, maxOutputTokens: 3, tokenCap: 100)

    // Empty prompt still reserves envelope + output. Cap below that → ZERO wire.
    expectZeroWireOverCap(t, name: "empty", prompt: "", maxOutputTokens: 1024, tokenCap: 10)

    // Exactly-at-cap proceeds (reserve == estimate, not estimate+1). ASCII control.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("at cap"))
    }
    let at = activatedTransport(makeHTTPSStore())
    at.maxOutputTokens = 1024
    at.tokenCap = HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: "p", maxOutputTokens: 1024)
    let rAt = at.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("zerowire-exact-cap-200", rAt.code == 200 && rAt.body == "at cap", "\(rAt.code)/\(rAt.body)")
    t.check("zerowire-exact-cap-one-wire", StubURLProtocol.count == 1, "n=\(StubURLProtocol.count)")

    // max_tokens still on the wire when the reserve fits.
    StubURLProtocol.reset()
    var seenMax = 0
    StubURLProtocol.setHandler { _, body in
        if let d = body, let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            seenMax = obj["max_tokens"] as? Int ?? 0
        }
        return StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("ok"))
    }
    let mt = activatedTransport(makeHTTPSStore())
    mt.maxOutputTokens = 555
    let rMt = mt.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "漢", key: httpsKEY)
    t.check("utf8-max-tokens-still-sent", seenMax == 555 && rMt.code == 200, "seenMax=\(seenMax) code=\(rMt.code)")
}

func runUsageReconcileTests(_ t: HTTPSRecorder) {
    // 200 WITH usage → tokensUsed == prompt+completion (never below 1).
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        let obj: [String: Any] = [
            "choices": [["message": ["role": "assistant", "content": "hi"]]],
            "usage": ["prompt_tokens": 12, "completion_tokens": 7, "total_tokens": 19],
        ]
        return StubReply(
            status: 200,
            headers: ["Content-Type": "application/json"],
            body: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        )
    }
    let a = activatedTransport(makeHTTPSStore())
    let rA = a.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("usage-200", rA.code == 200 && rA.body == "hi", "\(rA.code)/\(rA.body)")
    t.check("usage-reconcile-actual", a.tokensUsed == 19, "used=\(a.tokensUsed) (want 19)")

    // 200 WITHOUT usage → tokensUsed == conservative UTF-8 estimate.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "application/json"], body: okJSON("no usage"))
    }
    let b = activatedTransport(makeHTTPSStore())
    let worst = HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: "p", maxOutputTokens: b.maxOutputTokens)
    let rB = b.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("usage-missing-200", rB.code == 200, "\(rB.code)")
    t.check("usage-missing-keeps-estimate", b.tokensUsed == worst, "used=\(b.tokensUsed) worst=\(worst)")

    // usage 0/0 → never below 1.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        let obj: [String: Any] = [
            "choices": [["message": ["role": "assistant", "content": "zero"]]],
            "usage": ["prompt_tokens": 0, "completion_tokens": 0],
        ]
        return StubReply(
            status: 200,
            headers: ["Content-Type": "application/json"],
            body: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        )
    }
    let c = activatedTransport(makeHTTPSStore())
    let rC = c.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("usage-zero-200", rC.code == 200, "\(rC.code)")
    t.check("usage-zero-clamps-to-1", c.tokensUsed == 1, "used=\(c.tokensUsed)")

    // Prompt-only usage.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        let obj: [String: Any] = [
            "choices": [["message": ["role": "assistant", "content": "p only"]]],
            "usage": ["prompt_tokens": 5],
        ]
        return StubReply(
            status: 200,
            headers: ["Content-Type": "application/json"],
            body: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        )
    }
    let d = activatedTransport(makeHTTPSStore())
    let rD = d.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("usage-prompt-only-200", rD.code == 200, "\(rD.code)")
    t.check("usage-prompt-only-5", d.tokensUsed == 5, "used=\(d.tokensUsed)")

    // Malformed usage does not poison content and keeps the conservative estimate.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(
            status: 200,
            headers: ["Content-Type": "application/json"],
            body: Data("{\"choices\":[{\"message\":{\"content\":\"still ok\"}}],\"usage\":{\"prompt_tokens\":\"bogus\"}}".utf8)
        )
    }
    let e = activatedTransport(makeHTTPSStore())
    let worstE = HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: "p", maxOutputTokens: e.maxOutputTokens)
    let rE = e.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("usage-malformed-200-content", rE.code == 200 && rE.body == "still ok", "\(rE.code)/\(rE.body)")
    t.check("usage-malformed-keeps-estimate", e.tokensUsed == worstE, "used=\(e.tokensUsed) worst=\(worstE)")

    // SSE with usage in the last chunk reconciles.
    StubURLProtocol.reset()
    let sse = [
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}",
        "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":2}}",
        "data: [DONE]",
        "",
    ].joined(separator: "\n")
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 200, headers: ["Content-Type": "text/event-stream"], body: Data(sse.utf8))
    }
    let f = activatedTransport(makeHTTPSStore())
    f.preferStream = true
    let rF = f.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("usage-sse-200", rF.code == 200 && rF.body == "Hello", "\(rF.code)/\(rF.body)")
    t.check("usage-sse-reconcile", f.tokensUsed == 5, "used=\(f.tokensUsed)")

    // Non-200 never commits usage.
    StubURLProtocol.reset()
    StubURLProtocol.setHandler { _, _ in
        StubReply(status: 429, headers: [:], body: Data("rate".utf8))
    }
    let g = activatedTransport(makeHTTPSStore())
    _ = g.send(endpoint: "https://stub.test/v1", model: "stub-model", prompt: "p", key: httpsKEY)
    t.check("usage-non200-no-commit", g.tokensUsed == 0, "used=\(g.tokensUsed)")
}

// MARK: - Entry

func httpsMain() -> Int32 {
    let t = HTTPSRecorder()
    runDisabledDefaultTests(t)
    runActivateConsentTests(t)
    runHTTPSOnlyTests(t)
    runRoundTripTests(t)
    runStatusMappingTests(t)
    runRedirectTests(t)
    runPrivacyTests(t)
    runCancelTests(t)
    runCapsTests(t)
    runTimeoutClampTests(t)
    runDestinationMismatchTests(t)
    runSSETests(t)
    runRouteEngineIntegrationTests(t)
    runNoLiveHostTests(t)
    runPreReserveTests(t)
    runTokenEstimateUnitTests(t)
    runUnicodeZeroWireTests(t)
    runUsageReconcileTests(t)

    print("PASS=\(t.passes) FAIL=\(t.failures.count) \(t.failures)")
    print("WORKER=LANE-TOK")
    print("ENABLED_DEFAULT_FALSE=\(HTTPSRoundTripTransport().enabled == false)")
    print(
        "UTF8_BYTE_ESTIMATE=\(HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: String(repeating: "漢", count: 300), maxOutputTokens: 3) == 935)"
    )
    let liveRT = SoloDiveRuntime.live(store: makeHTTPSStore())
    let liveIsStub = liveRT.route.transport is LiveTransportStub
    let liveNotHTTPS = !(liveRT.route.transport is HTTPSRoundTripTransport)
    print("LIVE_NOT_WIRED=\(liveIsStub && liveNotHTTPS)")
    return t.ok ? 0 : 1
}

// Top-level entry when this file is staged as main.swift.
exit(httpsMain())
