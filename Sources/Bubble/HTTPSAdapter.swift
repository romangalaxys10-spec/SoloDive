import Foundation

// HTTPSRoundTripTransport — actual native HTTPS request adapter.
//
// Safety posture (do not weaken):
// - `enabled` defaults to **false**. Live stays dark until an explicit
//   `activateConsent(destination:model:costPerCall:)` succeeds. Activation
//   never spends (no data task, no DNS, no URLSession resume).
// - `send` while disabled is fail-closed 599 "live https disabled".
// - HTTPS only. Non-https is refused before any request is built.
// - Authorization comes **only** from the `key` argument. This file does not
//   import Security and never reads Keychain. The key is never placed in the
//   URL, the call log, or an error string.
// - Cross-host redirects are refused. A URLSessionTaskDelegate refuses them
//   on a real-network stack. A 3xx that is handed back without a delegate
//   callback (observed with URLProtocol on this OS) is inspected the same way:
//   Location host != original host, or scheme != https, → refused.
// - Response bodies are bounded (default 1 MiB).
// - Errors are sanitized (no prompt, no key, no bearer; truncated).
// - Cost/token estimate: conservative UTF-8 byte pre-reserve (ZERO wire if over
//   cap). After a 200, actual `usage.prompt_tokens`/`completion_tokens` replace
//   the estimate (never below 1). Missing usage keeps the conservative estimate.
// - Injectable `urlProtocolClass` defaults to **nil** (no stub in production).
//   Tests set it explicitly. This type does not register a URLProtocol itself.
// - This type is NOT wired as the SoloDiveRuntime default. `live(store:)`
//   still uses LiveTransportStub. Production default remains disabled.

/// Native HTTPS round-trip transport. Live disabled until explicit activate().
final class HTTPSRoundTripTransport: CancellableTransport {

    // MARK: - Constants

    /// Hard cap on any response body this type will accept.
    static let maxBodyBytesDefault = 1_048_576 // 1 MiB
    /// Timeout is clamped into [5, 30] seconds.
    static let minTimeout: TimeInterval = 5
    static let maxTimeout: TimeInterval = 30
    /// Fixed adder for chat-completions envelope overhead (role, message framing,
    /// model field, `max_tokens` field). Not a tokenizer. Conservative.
    static let tokenEnvelope = 32
    /// Same typed cancelled outcome as OfflineTransport (not 200, not 599).
    static let cancelledCode = 499
    /// Fail-closed code when live is not authorized / transport-level refused.
    static let disabledCode = 599
    static let maxRedirectHops = 5

    // MARK: - State (lock-guarded)

    private let lock = NSLock()
    private var _enabled = false
    private var _cancelled = false
    private var _activatedEndpoint: String?
    private var _activatedModel: String?
    private var _activatedCostPerCall: Double = 0
    private var _currentTask: URLSessionTask?
    private var _calls: [HTTPSCall] = []
    private var _lastDeny: String?
    private var _tokensUsed = 0
    private var _costUsed = 0.0
    private var _tokensReserved = 0
    private var _costReserved = 0.0
    private var _inFlight = 0
    private var _activatedPort: Int?

    // MARK: - Configuration (set before activate / send)

    /// Test-only injectable URLProtocol. Default nil = no stub in production.
    /// Never populated by this type. Tests assign a URLProtocol.Type explicitly.
    var urlProtocolClass: URLProtocol.Type?

    /// Caller-configured timeout. Effective value is min(30, max(5, configured)).
    var configuredTimeout: TimeInterval = 30

    /// Budget cap for this transport. 0 = unset (non-plan activation refused).
    /// After a response, estimated cost over this cap is refused.
    var costCap: Double = 0

    /// Token estimate cap. 0 = unset (worst-case maxOutputTokens still reserved).
    var tokenCap: Int = 0

    /// Explicit bounded output. Always sent as `max_tokens`. Conservative worst-case
    /// reserve is utf8Bytes + maxOutputTokens + envelope. Not optional.
    var maxOutputTokens: Int = 1024

    /// Response body bound in bytes.
    var maxBodyBytes: Int = HTTPSRoundTripTransport.maxBodyBytesDefault

    /// When true, request `stream: true` and parse SSE `data:` lines.
    /// Default false (bounded non-stream JSON is sufficient).
    var preferStream = false

    /// Approval source. Preferred: the same ProviderStore used by RouteEngine.
    /// Fail-closed: activate() refuses if both `store` and `approvalChecker` are nil.
    var store: ProviderStore?
    var approvalChecker: ((_ endpoint: String, _ model: String) -> Bool)?

    // MARK: - Observers

    struct HTTPSCall: Equatable {
        var index: Int
        var endpoint: String
        var model: String
        var keyPresent: Bool
        var promptHash: Int
        var code: Int
        // Intentionally no prompt. Intentionally no key. Intentionally no URL query.
    }

    var enabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _enabled
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _cancelled
    }

    var calls: [HTTPSCall] {
        lock.lock(); defer { lock.unlock() }
        return _calls
    }

    var tokensUsed: Int {
        lock.lock(); defer { lock.unlock() }
        return _tokensUsed
    }

    var costUsed: Double {
        lock.lock(); defer { lock.unlock() }
        return _costUsed
    }

    var tokensReserved: Int {
        lock.lock(); defer { lock.unlock() }
        return _tokensReserved
    }

    var inFlight: Int {
        lock.lock(); defer { lock.unlock() }
        return _inFlight
    }

    /// Last activation deny reason (sanitized). nil after a successful activate.
    var lastDeny: String? {
        lock.lock(); defer { lock.unlock() }
        return _lastDeny
    }

    var activatedEndpoint: String? {
        lock.lock(); defer { lock.unlock() }
        return _activatedEndpoint
    }

    var activatedModel: String? {
        lock.lock(); defer { lock.unlock() }
        return _activatedModel
    }

    /// Effective timeout after clamping. Observable without sending.
    var effectiveTimeout: TimeInterval {
        min(Self.maxTimeout, max(Self.minTimeout, configuredTimeout))
    }

    // MARK: - Init

    init(store: ProviderStore? = nil, costCap: Double = 0) {
        self.store = store
        self.costCap = costCap
    }

    // MARK: - Activation (does not spend)

    /// Explicit consent. Returns true only if:
    /// - EndpointPolicy.parse(destination) succeeds (https, no userinfo/query/fragment)
    /// - exact approved model (store.isApproved or approvalChecker)
    /// - exact plan endpoint OR positive pricing and costCap
    /// Sets `enabled`. Does NOT send a request or otherwise spend.
    @discardableResult
    func activateConsent(destination: String, model: String, costPerCall: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }

        func deny(_ why: String) -> Bool {
            _lastDeny = why
            _enabled = false
            return false
        }

        guard !_cancelled else { return deny("cancelled") }
        guard let ep = EndpointPolicy.parse(destination) else {
            return deny("unparsed or insecure endpoint")
        }
        guard !model.isEmpty else { return deny("empty model") }
        guard costPerCall.isFinite, costPerCall >= 0 else { return deny("bad costPerCall") }
        guard maxOutputTokens >= 1, maxOutputTokens <= 32_768 else { return deny("maxOutputTokens out of range") }

        let plan = EndpointPolicy.isPlanEndpoint(ep)
        if !plan {
            guard costPerCall > 0, costCap > 0, costCap.isFinite else { return deny("missing pricing for non-plan") }
        }

        let approved: Bool
        if let s = store {
            approved = s.isApproved(endpoint: destination, model: model)
        } else if let check = approvalChecker {
            approved = check(destination, model)
        } else {
            approved = false
        }
        guard approved else { return deny("not approved") }

        _activatedEndpoint = destination
        _activatedModel = model
        _activatedCostPerCall = costPerCall
        _activatedPort = ep.port
        _enabled = true
        _lastDeny = nil
        return true
    }

    func disable() {
        lock.lock()
        _enabled = false
        _activatedEndpoint = nil
        _activatedModel = nil
        _activatedCostPerCall = 0
        lock.unlock()
    }

    // MARK: - Cancel

    /// Cancels any in-flight URLSessionTask and refuses later sends (499),
    /// matching OfflineTransport semantics. Does not write the provider store.
    func cancel() {
        lock.lock()
        _cancelled = true
        let t = _currentTask
        lock.unlock()
        t?.cancel()
    }

    /// Clear cancel/calls/cost for reuse across cases. Keeps activation off
    /// (activation is re-consented; cancel is not silently forgotten unless
    /// the caller resets).
    func resetRun() {
        lock.lock()
        guard _inFlight == 0 else { lock.unlock(); return }
        _enabled = false
        _activatedEndpoint = nil
        _activatedModel = nil
        _activatedCostPerCall = 0
        _cancelled = false
        _calls = []
        _tokensUsed = 0
        _costUsed = 0
        _tokensReserved = 0
        _costReserved = 0
        _inFlight = 0
        _currentTask = nil
        lock.unlock()
    }

    // MARK: - Transport

    func send(endpoint: String, model: String, prompt: String, key: String?) -> MockResponse {
        send(endpoint: endpoint, model: model, prompt: prompt, key: key, token: nil)
    }

    /// CancelToken-aware send. Still synchronous. `token.isCancelled` fails
    /// the send as 499 and cancels the URLSessionTask.
    func send(
        endpoint: String,
        model: String,
        prompt: String,
        key: String?,
        token: CancelToken?
    ) -> MockResponse {
        var ph = prompt.hashValue
        if ph < 0 { ph = ph == Int.min ? Int.max : -ph }
        let hadKey = key != nil && !(key ?? "").isEmpty

        lock.lock()
        if !_enabled {
            appendCallLocked(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.disabledCode)
            lock.unlock()
            return MockResponse(code: Self.disabledCode, body: "live https disabled", retryAfter: nil)
        }
        if _cancelled || token?.isCancelled == true {
            appendCallLocked(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.cancelledCode)
            lock.unlock()
            return MockResponse(code: Self.cancelledCode, body: "cancelled", retryAfter: nil)
        }
        // Send must match the activated pair AND exact origin (scheme/host/port).
        if endpoint != _activatedEndpoint || model != _activatedModel {
            appendCallLocked(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.disabledCode)
            lock.unlock()
            return MockResponse(code: Self.disabledCode, body: "destination not activated", retryAfter: nil)
        }
        let costPerCall = _activatedCostPerCall
        let outCap = maxOutputTokens
        let usePort = _activatedPort
        lock.unlock()

        guard let ep = EndpointPolicy.parse(endpoint), ep.scheme == "https" else {
            record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.disabledCode)
            return MockResponse(code: Self.disabledCode, body: "https only", retryAfter: nil)
        }
        let originPort = ep.port ?? 443
        if originPort != (usePort ?? 443) {
            record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.disabledCode)
            return MockResponse(code: Self.disabledCode, body: "origin port mismatch", retryAfter: nil)
        }

        // Pre-transport reserve. Conservative UTF-8 BYTE bound (NOT prompt.count/4).
        // ZERO wire if over cap. `max_tokens` is still sent on the wire.
        let worstTokens = Self.worstCaseTokenEstimate(prompt: prompt, maxOutputTokens: outCap)
        let worstCost = max(0, costPerCall)
        lock.lock()
        if _cancelled || token?.isCancelled == true {
            appendCallLocked(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.cancelledCode)
            lock.unlock()
            return MockResponse(code: Self.cancelledCode, body: "cancelled", retryAfter: nil)
        }
        let (nextReservedT, overflow) = _tokensReserved.addingReportingOverflow(worstTokens)
        let nextReservedC = _costReserved + worstCost
        let overT = overflow || (tokenCap > 0 && (nextReservedT > tokenCap || _tokensUsed > tokenCap - nextReservedT))
        let overC = costCap > 0 && (nextReservedC > costCap || _costUsed > costCap - nextReservedC)
        if overT || overC {
            appendCallLocked(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: 402)
            lock.unlock()
            return MockResponse(code: 402, body: overC ? "cost cap exceeded (pre-reserve)" : "token cap exceeded (pre-reserve)", retryAfter: nil)
        }
        guard _inFlight == 0 else {
            appendCallLocked(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: 409)
            lock.unlock()
            return MockResponse(code: 409, body: "another request is in flight", retryAfter: nil)
        }
        _tokensReserved += worstTokens
        _costReserved += worstCost
        _inFlight += 1
        lock.unlock()

        func settle(commit: Bool = false, release: Bool = false, actualTokens: Int = 0) {
            lock.lock()
            _inFlight = max(0, _inFlight - 1)
            if commit {
                let actual = max(1, actualTokens)
                let (sum, overflow) = _tokensUsed.addingReportingOverflow(actual)
                _tokensUsed = overflow ? Int.max : sum
                _costUsed += costPerCall
                _tokensReserved = max(0, _tokensReserved - worstTokens)
                _costReserved = max(0, _costReserved - worstCost)
            } else if release {
                _tokensReserved = max(0, _tokensReserved - worstTokens)
                _costReserved = max(0, _costReserved - worstCost)
            }
            // else keep the hold
            lock.unlock()
        }

        // Build request. Key never enters the URL.
        guard let currentURL = Self.chatCompletionsURL(from: ep) else {
            settle(release: true)
            record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.disabledCode)
            return MockResponse(code: Self.disabledCode, body: "bad url", retryAfter: nil)
        }

        let payload: [String: Any] = [
            "model": model,
            "messages": [["role": "user", "content": prompt]],
            "max_tokens": outCap,
            "stream": preferStream,
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
            settle(release: true)
            record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.disabledCode)
            return MockResponse(code: Self.disabledCode, body: "encode failed", retryAfter: nil)
        }

        // Ephemeral session. No cookies, no cache, no shared credentials.
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = effectiveTimeout
        config.timeoutIntervalForResource = effectiveTimeout
        config.waitsForConnectivity = false
        if let cls = urlProtocolClass {
            var protocols = config.protocolClasses ?? []
            protocols.insert(cls, at: 0)
            config.protocolClasses = protocols
        }

        let originalHost = ep.host
        let box = LoadBox()
        let delegate = HTTPSSessionDelegate(originalHost: originalHost, maxBody: max(1, min(Self.maxBodyBytesDefault, maxBodyBytes)), box: box)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        // Watcher: CancelToken → task.cancel().
        let done = DispatchWorkItem {}
        if let token = token {
            let w = DispatchWorkItem { [weak self, weak token] in
                while !done.isCancelled {
                    if token?.isCancelled == true {
                        self?.cancel()
                        return
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
            DispatchQueue.global().async(execute: w)
        }
        defer { done.cancel() }

        // ANY redirect is refused. Auth cannot follow.
        var wireData = Data()
        var wireResp: URLResponse?
        var wireErr: Error?

        var req = URLRequest(url: currentURL)
        req.httpMethod = "POST"
        req.timeoutInterval = effectiveTimeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        // Per-profile isolation: Authorization from the key argument only.
        if let k = key, !k.isEmpty {
            req.setValue("Bearer \(k)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = bodyData

        // Use delegate streaming rather than completion-handler buffering.
        // The body limit must be enforced while receiving, not after allocation.
        let task = session.dataTask(with: req)

        lock.lock()
        if _cancelled || token?.isCancelled == true {
            lock.unlock()
            settle(release: true)
            record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.cancelledCode)
            return MockResponse(code: Self.cancelledCode, body: "cancelled", retryAfter: nil)
        }
        guard _enabled, _activatedEndpoint == endpoint, _activatedModel == model,
              (store?.isApproved(endpoint: endpoint, model: model)
                ?? approvalChecker?(endpoint, model) ?? false) else {
            lock.unlock()
            settle(release: true)
            record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.disabledCode)
            return MockResponse(code: Self.disabledCode, body: "consent changed before transmission", retryAfter: nil)
        }
        _currentTask = task
        // Start inside the activation/cancel lock. cancel() cannot miss a
        // resumed task, and no revoked activation is observed after unlocking.
        task.resume()
        lock.unlock()
        let waitOK = box.wait(timeout: effectiveTimeout + 5)

        lock.lock()
        _currentTask = nil
        let wasCancelled = _cancelled || token?.isCancelled == true
        lock.unlock()

        if wasCancelled {
            task.cancel()
            settle()  // uncertain: keep the hold
            record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.cancelledCode)
            return MockResponse(code: Self.cancelledCode, body: "cancelled", retryAfter: nil)
        }
        if waitOK == false {
            task.cancel()
            settle()  // uncertain: keep the hold
            record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.disabledCode)
            return MockResponse(code: Self.disabledCode, body: "https timeout", retryAfter: nil)
        }

        wireData = box.data ?? Data()
        wireResp = box.response
        wireErr = box.error

        // ANY redirect refused. Auth cannot follow.
        if delegate.redirectRefused {
            settle()  // uncertain
            record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.disabledCode)
            return MockResponse(code: Self.disabledCode, body: "redirect refused", retryAfter: nil)
        }

        if let http = wireResp as? HTTPURLResponse, (300...399).contains(http.statusCode) {
            settle()  // uncertain
            record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.disabledCode)
            return MockResponse(code: Self.disabledCode, body: "redirect refused", retryAfter: nil)
        }

        let bodyOut: Data
        if !delegate.body.isEmpty {
            bodyOut = delegate.body
        } else {
            bodyOut = wireData
        }
        if delegate.tooLarge || bodyOut.count > max(1, maxBodyBytes) {
            settle()  // uncertain
            record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: 413)
            return MockResponse(code: 413, body: "body too large", retryAfter: nil)
        }

        if let err = wireErr {
            settle()  // uncertain
            record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.disabledCode)
            return MockResponse(
                code: Self.disabledCode,
                body: Self.sanitize(err.localizedDescription, key: key, prompt: prompt),
                retryAfter: nil
            )
        }

        guard let http = wireResp as? HTTPURLResponse else {
            settle()  // uncertain
            record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: Self.disabledCode)
            return MockResponse(code: Self.disabledCode, body: "no http response", retryAfter: nil)
        }

        let code = http.statusCode
        var retryAfter: TimeInterval?
        if let ra = http.value(forHTTPHeaderField: "Retry-After"),
           let secs = Double(ra.trimmingCharacters(in: .whitespaces)), secs.isFinite, secs >= 0 {
            retryAfter = secs
        }

        if code != 200 {
            let serverMsg = Self.extractErrorMessage(bodyOut) ?? ""
            var text = serverMsg.isEmpty ? "HTTP \(code)" : serverMsg
            text = Self.sanitize(text, key: key, prompt: prompt)
            if text.isEmpty { text = "HTTP \(code)" }
            if (400...499).contains(code) {
                settle(release: true)  // known no-completion
            } else {
                settle()  // 5xx / unknown: keep
            }
            record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: code)
            return MockResponse(code: code, body: text, retryAfter: retryAfter)
        }

        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let parsed: String?
        if preferStream || contentType.contains("text/event-stream") {
            parsed = Self.parseSSE(bodyOut) ?? Self.parseJSONContent(bodyOut)
        } else {
            parsed = Self.parseJSONContent(bodyOut)
        }
        let content = parsed ?? ""

        // Reconcile: actual usage when the stub/real body has it; otherwise keep
        // the conservative UTF-8 pre-reserve estimate. Never below 1.
        let committedTokens: Int
        if let u = Self.parseUsageTokens(bodyOut) {
            let (sum, overflow) = u.prompt.addingReportingOverflow(u.completion)
            committedTokens = overflow ? Int.max : max(1, sum)
        } else {
            committedTokens = worstTokens
        }
        settle(commit: true, actualTokens: committedTokens)
        record(endpoint: endpoint, model: model, keyPresent: hadKey, promptHash: ph, code: 200)
        return MockResponse(code: 200, body: content, retryAfter: retryAfter)
    }

    // MARK: - Private helpers

    /// Conservative local token hold: one token per UTF-8 input byte plus
    /// the *whole* requested output-token cap and framing allowance.
    /// Provider-specific tokenization/extra context can differ; this is not
    /// a guarantee of external usage or billing.
    static func worstCaseTokenEstimate(prompt: String, maxOutputTokens: Int) -> Int {
        let (subtotal, a) = prompt.utf8.count.addingReportingOverflow(max(0, maxOutputTokens))
        let (total, b) = subtotal.addingReportingOverflow(tokenEnvelope)
        return a || b ? Int.max : max(1, total)
    }

    private func appendCallLocked(endpoint: String, model: String, keyPresent: Bool, promptHash: Int, code: Int) {
        _calls.append(
            HTTPSCall(
                index: _calls.count, endpoint: endpoint, model: model,
                keyPresent: keyPresent, promptHash: promptHash, code: code
            )
        )
    }

    private func record(endpoint: String, model: String, keyPresent: Bool, promptHash: Int, code: Int) {
        lock.lock()
        appendCallLocked(endpoint: endpoint, model: model, keyPresent: keyPresent, promptHash: promptHash, code: code)
        lock.unlock()
    }

    /// https URL for chat completions. No query, no fragment, no credentials.
    static func chatCompletionsURL(from ep: ApprovedEndpoint) -> URL? {
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = ep.host
        comps.port = ep.port
        let base = ep.path.hasSuffix("/") ? String(ep.path.dropLast()) : ep.path
        let path = base.hasSuffix("/chat/completions") ? base : base + "/chat/completions"
        comps.path = path
        comps.query = nil
        comps.fragment = nil
        return comps.url
    }

    // MARK: - Parsing (static, testable)

    struct OpenAIResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                var content: String?
            }
            struct Delta: Decodable {
                var content: String?
            }
            var message: Message?
            var delta: Delta?
            var text: String?
        }
        struct APIError: Decodable {
            var message: String?
        }
        var choices: [Choice]?
        var error: APIError?
    }

    /// OpenAI-compatible `usage` block. Optional fields so a partial usage
    /// object still decodes. Kept OUT of `OpenAIResponse` on purpose: a
    /// malformed `usage` must not poison content parsing.
    struct APIUsage: Decodable {
        var prompt_tokens: Int?
        var completion_tokens: Int?
    }

    private struct UsageEnvelope: Decodable {
        var usage: APIUsage?
    }

    /// OpenAI-compatible `choices[0].message.content` or `choices[0].text`.
    static func parseJSONContent(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        guard let obj = try? JSONDecoder().decode(OpenAIResponse.self, from: data) else {
            // Not JSON / unexpected shape: return truncated raw text so callers
            // still see a bounded body. Never raises.
            if let raw = String(data: data, encoding: .utf8) {
                return String(raw.prefix(2048))
            }
            return nil
        }
        if let c = obj.choices?.first?.message?.content, !c.isEmpty { return c }
        if let t = obj.choices?.first?.text, !t.isEmpty { return t }
        return nil
    }

    /// SSE `data:` lines. Optional path; non-stream is the default.
    static func parseSSE(_ data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var out = ""
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let d = payload.data(using: .utf8),
                  let obj = try? JSONDecoder().decode(OpenAIResponse.self, from: d) else { continue }
            if let c = obj.choices?.first?.delta?.content { out += c }
            else if let t = obj.choices?.first?.text { out += t }
            else if let c = obj.choices?.first?.message?.content { out += c }
        }
        return out.isEmpty ? nil : out
    }

    static func extractErrorMessage(_ data: Data) -> String? {
        guard !data.isEmpty,
              let obj = try? JSONDecoder().decode(OpenAIResponse.self, from: data),
              let m = obj.error?.message else { return nil }
        return m
    }

    /// `usage.prompt_tokens` / `usage.completion_tokens` from a JSON or SSE body.
    ///
    /// Returns nil when usage is absent or unparseable (caller keeps the
    /// conservative UTF-8 estimate). A malformed usage value never poisons
    /// content parsing: this is a separate decode.
    /// Negative reported counts are clamped to 0; all-nil fields are "missing".
    static func parseUsageTokens(_ data: Data) -> (prompt: Int, completion: Int)? {
        guard !data.isEmpty else { return nil }
        if let obj = try? JSONDecoder().decode(UsageEnvelope.self, from: data),
           let u = obj.usage {
            return Self.normalizedUsage(u)
        }
        // SSE: last `data:` line that carries usage.
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var last: (Int, Int)?
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let d = payload.data(using: .utf8),
                  let obj = try? JSONDecoder().decode(UsageEnvelope.self, from: d),
                  let u = obj.usage else { continue }
            last = Self.normalizedUsage(u)
        }
        return last
    }

    private static func normalizedUsage(_ u: APIUsage) -> (Int, Int)? {
        guard u.prompt_tokens != nil || u.completion_tokens != nil else { return nil }
        return (max(0, u.prompt_tokens ?? 0), max(0, u.completion_tokens ?? 0))
    }

    /// No prompt, no key, no bearer. Truncate. Never raises.
    static func sanitize(_ raw: String, key: String?, prompt: String?) -> String {
        var s = raw.replacingOccurrences(of: "\n", with: " ")
        s = s.replacingOccurrences(of: "\r", with: " ")
        if s.count > 120 { s = String(s.prefix(120)) + "…" }
        let lower = s.lowercased()
        if lower.contains("bearer") || lower.contains("api_key")
            || lower.contains("apikey") || lower.contains("authorization") {
            s = "error (redacted)"
        }
        if let k = key, !k.isEmpty, s.contains(k) {
            s = "error (redacted)"
        }
        if let p = prompt, !p.isEmpty, p.count >= 8, s.contains(p) {
            s = "error (redacted)"
        }
        return s
    }
}

// MARK: - Load box (completion → semaphore)

final class LoadBox {
    private let sem = DispatchSemaphore(value: 0)
    var data: Data?
    var response: URLResponse?
    var error: Error?

    func signal() { sem.signal() }

    /// true when signaled before timeout.
    func wait(timeout extra: TimeInterval) -> Bool {
        sem.wait(timeout: .now() + extra) == .success
    }
}

// MARK: - Session delegate (real-network redirect block + bounded body)

final class HTTPSSessionDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    let originalHost: String
    let maxBody: Int
    private let box: LoadBox

    private(set) var body = Data()
    private(set) var tooLarge = false
    private(set) var redirectRefused = false

    init(originalHost: String, maxBody: Int, box: LoadBox) {
        self.originalHost = originalHost.lowercased()
        self.maxBody = maxBody
        self.box = box
    }

    /// ANY redirect is refused. Auth cannot follow to another origin, port, or path.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        redirectRefused = true
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !tooLarge, data.count <= maxBody - body.count else {
            tooLarge = true
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        box.response = response
        if response.expectedContentLength > Int64(maxBody) { tooLarge = true }
        if tooLarge {
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        box.data = body
        box.error = error
        box.signal()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // Preserve platform TLS trust. Refuse any challenge seeking additional
        // credentials; the only authentication is the scoped bearer header.
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
