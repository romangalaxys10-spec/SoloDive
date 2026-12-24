import Foundation

// OfflineTransport — deterministic offline Transport + CancellableTransport.
//
// Safety posture (do not weaken):
// - No URLSession. No data task. No real URL is fetched. No key is stored or logged.
// - Responses come from a caller-supplied table (200 / 429 / 503 / 401 / anything).
// - Call log records endpoint, model, keyPresent (Bool) and a prompt hash. Never prompt, never key.
// - cancel() fails the in-flight send as cancelled (code 499) and refuses later sends.
// - retryAfter is returned in the response. This transport never sleeps more than
//   `maxSleepSeconds` (50ms). Default is no sleep at all, so tests stay fast.
//
// Injectable into RouteEngine (Transport) and SwarmEngine (via swarmSend).
// This type does not authorize live network. SoloDiveRuntime.live(store:) still
// wires LiveTransportStub, not this type.

/// Deterministic offline transport for tests and future local analysis.
final class OfflineTransport: CancellableTransport {
    struct Call: Equatable {
        var index: Int
        var endpoint: String
        var model: String
        var keyPresent: Bool
        var promptHash: Int
        var cancelledInFlight: Bool
        // Intentionally no prompt. Intentionally no key.
    }

    /// Hard cap on any sleep this type will ever perform. Tests default to zero sleep.
    static let maxSleepSeconds: TimeInterval = 0.05
    /// Typed cancelled outcome. Not 200, not 401/403, not 599 (live-stub).
    static let cancelledCode = 499

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _cancelled = false
    private var inFlight = 0
    private var completed = 0
    private var callIndex = 0
    private var sequences: [String: [MockResponse]] = [:]
    private var _responses: [String: MockResponse] = [:]

    /// Scripted responses keyed by model. Unscripted models get `defaultCode`/`defaultOK`.
    /// Configure before the run; mutations are lock-guarded.
    var responses: [String: MockResponse] {
        get { lock.lock(); defer { lock.unlock() }; return _responses }
        set { lock.lock(); defer { lock.unlock() }; _responses = newValue }
    }

    var defaultCode = 200
    var defaultOK = "ok"

    /// Test hook: runs after the call is admitted, before the response is chosen.
    /// Still in-flight here: calling cancel() from this hook fails THIS send as 499.
    var onSend: ((String, String) -> Void)?

    /// Test hook: runs after the response is chosen, before the in-flight close.
    /// Calling cancel() here also fails THIS send as 499 (true in-flight cancel).
    var onResponse: ((_ endpoint: String, _ model: String, _ response: MockResponse) -> Void)?

    /// After this many completed (non-pre-cancelled) sends, auto-cancel FUTURE sends.
    /// The Nth send still returns its scripted response. Use this for
    /// "cancel after planner" so the planner 200 is delivered, then no reviewer/action.
    var cancelAfterCompletedSends: Int?

    /// false (default): never sleep. true: sleep min(retryAfter, 50ms) on 429/5xx only.
    var sleepOnRetryAfter: Bool = false

    init() {}

    // MARK: - Observers (thread-safe)

    var calls: [Call] {
        lock.lock(); defer { lock.unlock() }
        return _calls
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _cancelled
    }

    var inFlightCount: Int {
        lock.lock(); defer { lock.unlock() }
        return inFlight
    }

    // MARK: - Scripting (thread-safe)

    func script(_ model: String, _ resp: MockResponse) {
        lock.lock(); defer { lock.unlock() }
        _responses[model] = resp
    }

    /// Deterministic per-model queue. Exhausted queue falls through to `responses`/default.
    func scriptSequence(_ model: String, _ resps: [MockResponse]) {
        lock.lock(); defer { lock.unlock() }
        sequences[model] = resps
    }

    /// Clear log/cancel/completed counters. Keep scripts. For reuse across cases.
    func resetRun() {
        lock.lock(); defer { lock.unlock() }
        _calls = []
        _cancelled = false
        inFlight = 0
        completed = 0
        callIndex = 0
    }

    // MARK: - CancellableTransport

    /// Fails any in-flight send as cancelled (499) and refuses later sends.
    /// Does not write the provider store. Does not touch Agent!.
    func cancel() {
        lock.lock()
        _cancelled = true
        lock.unlock()
    }

    // MARK: - Transport

    func send(endpoint: String, model: String, prompt: String, key: String?) -> MockResponse {
        var h = prompt.hashValue
        if h < 0 { h = h == Int.min ? Int.max : -h }
        let hadKey = key != nil && !(key ?? "").isEmpty

        lock.lock()
        if _cancelled {
            let call = Call(
                index: callIndex, endpoint: endpoint, model: model,
                keyPresent: hadKey, promptHash: h, cancelledInFlight: true
            )
            callIndex += 1
            _calls.append(call)
            lock.unlock()
            return MockResponse(code: Self.cancelledCode, body: "cancelled", retryAfter: nil)
        }
        inFlight += 1
        lock.unlock()

        // Hooks run without holding the lock so cancel() cannot deadlock.
        onSend?(endpoint, model)

        lock.lock()
        let resp: MockResponse
        if var seq = sequences[model], !seq.isEmpty {
            resp = seq.removeFirst()
            sequences[model] = seq.isEmpty ? nil : seq
        } else {
            resp = _responses[model] ?? MockResponse(code: defaultCode, body: defaultOK, retryAfter: nil)
        }
        lock.unlock()

        // Bounded retryAfter. Never a multi-second test stall.
        if sleepOnRetryAfter,
           let ra = resp.retryAfter, ra > 0,
           resp.code == 429 || resp.code == 503 || (500...599).contains(resp.code) {
            Thread.sleep(forTimeInterval: min(ra, Self.maxSleepSeconds))
        }

        onResponse?(endpoint, model, resp)

        lock.lock()
        inFlight -= 1
        let wasCancelled = _cancelled
        let call = Call(
            index: callIndex, endpoint: endpoint, model: model,
            keyPresent: hadKey, promptHash: h, cancelledInFlight: wasCancelled
        )
        callIndex += 1
        _calls.append(call)
        if !wasCancelled {
            completed += 1
            if let n = cancelAfterCompletedSends, completed >= n {
                // Deliver THIS scripted response; refuse the next send.
                _cancelled = true
            }
        }
        lock.unlock()

        if wasCancelled {
            return MockResponse(code: Self.cancelledCode, body: "cancelled", retryAfter: nil)
        }
        return resp
    }

    // MARK: - SwarmEngine adapter

    /// Adapter for SwarmEngine.send. Current branch keeps its actual wire
    /// (planner 200 stays 200). Cancel is applied to FUTURE branches via the token.
    /// 401/403 still stop the whole orchestration inside SwarmEngine.
    func swarmSend(
        _ endpoint: String, _ model: String, _ prompt: String, _ key: String?, _ token: CancelToken
    ) -> SwarmWire {
        if token.isCancelled || isCancelled {
            return SwarmWire(code: Self.cancelledCode, body: "cancelled", retryAfter: nil)
        }
        let r = send(endpoint: endpoint, model: model, prompt: prompt, key: key)
        if isCancelled || token.isCancelled {
            token.cancel()
        }
        return SwarmWire(code: r.code, body: r.body, retryAfter: r.retryAfter)
    }
}
