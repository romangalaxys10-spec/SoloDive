import Foundation
import Security

// MARK: - Models

struct ProviderProfile: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var enabled: Bool
    var endpoint: String
    var models: [String]
    var defaultModel: String?
    var paidOptIn: Bool
    var externalOptIn: Bool
    var keyService: String
    var needsKey: Bool
    var lastError: String?
    var lastFallbackReason: String?
    var activeRoute: String?
}

struct RoutePair: Codable, Equatable {
    var providerID: String
    var model: String
}

struct ApprovedRoute: Codable, Equatable {
    var endpoint: String
    var model: String
    var costPerCall: Double
    /// Parsed tuple when the approval was written by this version. Older stores decode as nil.
    var parsed: ApprovedEndpoint?
}

struct ProviderStoreV1: Codable {
    var version: Int = 1
    var profiles: [ProviderProfile] = []
    var fallbacks: [RoutePair] = []
    var approved: [ApprovedRoute] = []
    var mainProviderID: String?
    var mainModel: String?
    var legacyMigrated: Bool = false
    var legacyApiKeyNotMigrated: Bool = false
}

// MARK: - Secret store

protocol SecretStore: AnyObject {
    func set(_ secret: String, account: String) -> Bool
    func get(account: String) -> String?
    func delete(account: String)
}

final class KeychainStore: SecretStore {
    let service: String
    /// Last Security.framework status. errSecItemNotFound on get is "missing",
    /// not a denial. Do not collapse those cases.
    private(set) var lastStatus: OSStatus?

    /// True when the last get/set/delete failed for a reason other than "no item".
    var lastFailedDenied: Bool {
        guard let s = lastStatus else { return false }
        return s != errSecSuccess && s != errSecItemNotFound
    }

    init(service: String = "local.opensky.agent-bubble") {
        self.service = service
    }

    func set(_ secret: String, account: String) -> Bool {
        guard let data = secret.data(using: .utf8) else {
            lastStatus = errSecParam
            return false
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attrs: [String: Any] = [kSecValueData as String: data]
        let update = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        lastStatus = update
        if update == errSecSuccess { return true }
        if update == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            lastStatus = addStatus
            return addStatus == errSecSuccess
        }
        return false
    }

    func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        lastStatus = status
        guard status == errSecSuccess,
              let data = out as? Data,
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }

    func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // Best-effort. Record the status; do not treat delete as a trust check.
        lastStatus = SecItemDelete(query as CFDictionary)
    }
}

final class MockSecretStore: SecretStore {
    var dict: [String: String] = [:]
    func set(_ secret: String, account: String) -> Bool {
        dict[account] = secret
        return true
    }
    func get(account: String) -> String? { dict[account] }
    func delete(account: String) { dict[account] = nil }
}

// MARK: - Store

final class ProviderStore {
    var url: URL
    var secrets: SecretStore
    var store = ProviderStoreV1()
    private(set) var lastStoreError: String?
    private(set) var corrupt = false

    init(url: URL? = nil, secrets: SecretStore, home: URL? = nil) {
        #if AGENT_TEST || AGENT_FIXTURE
        // A real Settings fixture can instantiate the production controller
        // without an injected store. Never resolve that default to the login
        // home or let a test touch the user's Keychain.
        let homeURL = home ?? url?.deletingLastPathComponent() ?? agentTestDir()
        self.url = url ?? homeURL.appendingPathComponent(".cache/agent-providers.v1.json")
        self.secrets = secrets is KeychainStore ? MockSecretStore() : secrets
        #else
        let homeURL = home ?? FileManager.default.homeDirectoryForCurrentUser
        self.url = url ?? homeURL.appendingPathComponent(".cache/agent-providers.v1.json")
        self.secrets = secrets
        #endif
        load()
    }

    @discardableResult
    func load() -> Bool {
        guard let data = try? Data(contentsOf: url) else {
            lastStoreError = "missing"
            return false
        }
        do {
            store = try JSONDecoder().decode(ProviderStoreV1.self, from: data)
            lastStoreError = nil
            corrupt = false
            return true
        } catch {
            lastStoreError = sanitizedError("decode")
            corrupt = true
            return false
        }
    }

    @discardableResult
    func save() -> Bool {
        if corrupt, FileManager.default.fileExists(atPath: url.path) {
            // Refuse to overwrite an unreadable existing store.
            lastStoreError = "refuse overwrite corrupt"
            return false
        }
        do {
            let data = try JSONEncoder().encode(store)
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let tmp = dir.appendingPathComponent(UUID().uuidString + ".tmp")
            try data.write(to: tmp)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
            lastStoreError = nil
            corrupt = false
            return true
        } catch {
            lastStoreError = sanitizedError("write")
            return false
        }
    }

    func upsert(_ profile: ProviderProfile) {
        if let i = store.profiles.firstIndex(where: { $0.id == profile.id }) {
            store.profiles[i] = profile
        } else {
            store.profiles.append(profile)
        }
        save()
    }

    func remove(id: String) {
        store.profiles.removeAll { $0.id == id }
        store.fallbacks.removeAll { $0.providerID == id }
        if store.mainProviderID == id {
            store.mainProviderID = nil
            store.mainModel = nil
        }
        secrets.delete(account: keyAccount(id))
        secrets.delete(account: Self.endpointBindingAccount(id))
        save()
    }

    func setKey(_ secret: String, for id: String) -> Bool {
        guard !secret.isEmpty else { return false }
        // Invalidate the live binding before replacing a credential. A legacy
        // unbound key remains available only to offline fixtures. A changed
        // endpoint requires an explicit re-entry, never silent key reuse.
        guard secrets.set("unbound", account: Self.endpointBindingAccount(id)) else { return false }
        let keySaved = secrets.set(secret, account: keyAccount(id))
        var ok = keySaved
        if keySaved, let endpoint = profile(id)?.endpoint, EndpointPolicy.parse(endpoint) != nil {
            ok = secrets.set(endpoint, account: Self.endpointBindingAccount(id))
        }
        if ok {
            if let i = store.profiles.firstIndex(where: { $0.id == id }) {
                store.profiles[i].needsKey = false
                save()
            }
        }
        return ok
    }

    func hasKey(_ id: String) -> Bool {
        secrets.get(account: keyAccount(id)) != nil
    }

    func keyAccount(_ id: String) -> String {
        "provider.\(id)"
    }

    // The live runner checks this alongside the provider-specific key account.
    // Binding metadata lives in Keychain, not editable profile JSON. The exact
    // approved endpoint is deliberately not normalized for key reuse.
    static func endpointBindingAccount(_ id: String) -> String {
        "provider-binding.\(id)"
    }

    static func endpointBoundKey(secrets: SecretStore, id: String, endpoint: String) -> String? {
        guard EndpointPolicy.parse(endpoint) != nil,
              secrets.get(account: endpointBindingAccount(id)) == endpoint,
              let k = secrets.get(account: "provider.\(id)"), !k.isEmpty,
              secrets.get(account: endpointBindingAccount(id)) == endpoint else { return nil }
        return k
    }

    func setFallbacks(_ pairs: [RoutePair]) {
        store.fallbacks = pairs
        save()
    }

    func setMain(providerID: String?, model: String?) {
        store.mainProviderID = providerID
        store.mainModel = model
        save()
    }

    func approve(endpoint: String, model: String, costPerCall: Double) {
        guard let parsed = EndpointPolicy.parse(endpoint) else { return }
        guard costPerCall.isFinite, costPerCall >= 0 else { return }
        if !store.approved.contains(where: { $0.endpoint == endpoint && $0.model == model }) {
            store.approved.append(ApprovedRoute(endpoint: endpoint, model: model, costPerCall: costPerCall, parsed: parsed))
            save()
        }
    }

    /// Exact approved endpoint+model. Fail-closed: unparsed/insecure never matches.
    /// Prefers stored parsed tuple; falls back to parsing the legacy raw string.
    /// Raw string equality is still accepted so existing stores keep working.
    func isApproved(endpoint: String, model: String) -> Bool {
        guard let ep = EndpointPolicy.parse(endpoint) else { return false }
        return store.approved.contains { a in
            guard a.model == model else { return false }
            if a.endpoint == endpoint { return true }
            let aParsed = a.parsed ?? EndpointPolicy.parse(a.endpoint)
            return aParsed == ep
        }
    }

    func setEnabled(_ id: String, _ on: Bool) {
        if let i = store.profiles.firstIndex(where: { $0.id == id }) {
            store.profiles[i].enabled = on
            save()
        }
    }

    func profile(_ id: String) -> ProviderProfile? {
        store.profiles.first { $0.id == id }
    }
}

// MARK: - Migration (synthetic / no real keys)

enum ProviderMigrator {
    struct LegacyBubble: Codable {
        var baseUrl: String?
        var model: String?
        var fallbackModel: String?
        var preset: String?
        var apiKey: String?
    }

    static func migrate(legacyJSON: Data, secrets: SecretStore, into store: ProviderStore) -> [String] {
        var notes: [String] = []
        guard let legacy = try? JSONDecoder().decode(LegacyBubble.self, from: legacyJSON) else {
            notes.append("legacy parse failed")
            return notes
        }
        if let k = legacy.apiKey, !k.isEmpty {
            notes.append("legacy apiKey NOT migrated")
            store.store.legacyApiKeyNotMigrated = true
        }
        let base = legacy.baseUrl ?? ""
        let model = legacy.model ?? ""
        let fallback = legacy.fallbackModel ?? ""
        let preset = legacy.preset ?? "custom"
        let id = "legacy-\(preset)"
        let typo = model.lowercased().contains("flsshx") || model.lowercased().contains("flshx")
        let prof = ProviderProfile(
            id: id,
            name: "Migrated \(preset)",
            enabled: false,
            endpoint: base,
            models: [model, fallback].filter { !$0.isEmpty },
            defaultModel: model.isEmpty ? nil : model,
            paidOptIn: false,
            externalOptIn: false,
            keyService: "provider.\(id)",
            needsKey: true,
            lastError: typo ? "model name looks misspelled" : (legacy.apiKey != nil ? "key not migrated" : nil),
            lastFallbackReason: fallback.isEmpty ? nil : "legacy fallback",
            activeRoute: nil
        )
        store.upsert(prof)
        if !fallback.isEmpty, !model.isEmpty {
            store.setFallbacks([RoutePair(providerID: id, model: model)])
        }
        store.store.legacyMigrated = true
        store.save()
        notes.append("migrated disabled profile; key not migrated")
        if typo { notes.append("typo flagged, not rewritten") }
        return notes
    }
}

// MARK: - Agent! runtime adapter (read-only)

struct AgentRuntimeSnapshot: Equatable {
    var supported: Bool
    var blocked: Bool
    var zAIModel: String?
    var fallbackChainJSON: String?
    var reason: String
}

enum AgentRuntimeAdapter {
    static func snapshot() -> AgentRuntimeSnapshot {
        let domain = "Agent.app.toddbruss" as CFString
        let zAI = CFPreferencesCopyAppValue("zAIModel" as CFString, domain) as? String
        let chainData = CFPreferencesCopyAppValue("agent.fallbackChain" as CFString, domain)
        let chainStr: String?
        if let data = chainData as? Data {
            chainStr = String(data: data, encoding: .utf8)
        } else if let s = chainData as? String {
            chainStr = s
        } else {
            chainStr = nil
        }
        let enabled = (CFPreferencesCopyAppValue("agent.fallbackEnabled" as CFString, domain) as? Bool) ?? false
        return AgentRuntimeSnapshot(
            supported: true,
            blocked: true,
            zAIModel: zAI,
            fallbackChainJSON: chainStr,
            reason: enabled ? "read-only; write blocked" : "read-only; fallback flag off"
        )
    }
}

// MARK: - Endpoint policy (parsed exact scheme/host/port/path; no substring)

struct ApprovedEndpoint: Equatable, Codable {
    var scheme: String
    var host: String
    var port: Int?
    var path: String
}

enum EndpointPolicy {
    // Z.AI’s documented subscription base URL differs from its metered general
    // API on the same host. No unverified provider/path inherits this exemption.
    static let codingPlanPath = "/api/coding/paas/v4"
    static let allowedSchemes: Set<String> = ["https"]

    /// https only. No userinfo, query, fragment, credential-bearing URL.
    static func parse(_ raw: String) -> ApprovedEndpoint? {
        guard let u = URL(string: raw),
              let scheme = u.scheme?.lowercased(),
              allowedSchemes.contains(scheme),
              let host = u.host?.lowercased(), !host.isEmpty,
              u.user == nil, u.password == nil,
              u.query == nil, u.fragment == nil,
              let c = URLComponents(string: raw),
              c.percentEncodedPath == c.path,
              !c.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            return nil
        }
        let port = u.port
        let path = c.path.isEmpty ? "/" : c.path
        return ApprovedEndpoint(scheme: scheme, host: host, port: port, path: path)
    }

    static func isPlanEndpoint(_ ep: ApprovedEndpoint) -> Bool {
        ep.scheme == "https" && ep.host == "api.z.ai" && (ep.port ?? 443) == 443 &&
            (ep.path == codingPlanPath || ep.path == codingPlanPath + "/")
    }

    /// Consent: enabled + parsed https + (exact plan endpoint OR both opt-ins) + key present.
    static func consent(_ p: ProviderProfile, hasKey: Bool, costCap: Double) -> String? {
        guard p.enabled else { return "disabled" }
        guard hasKey else { return "missing key" }
        guard let ep = parse(p.endpoint) else { return "unparsed or insecure endpoint" }
        let plan = isPlanEndpoint(ep)
        if !plan {
            guard p.paidOptIn, p.externalOptIn, costCap.isFinite, costCap > 0 else {
                return "external/paid not opted in or costCap unset"
            }
        }
        return nil
    }
}

// MARK: - Sanitize errors (no prompts, no keys)

func sanitizedError(_ raw: String) -> String {
    var s = raw.replacingOccurrences(of: "\n", with: " ")
    s = s.replacingOccurrences(of: "\r", with: " ")
    if s.count > 120 { s = String(s.prefix(120)) + "…" }
    // never include anything that looks like a bearer/key
    if s.lowercased().contains("bearer") || s.lowercased().contains("api_key") || s.lowercased().contains("apikey") {
        s = "error (redacted)"
    }
    return s
}

// MARK: - Route engine (explicit main+fallback only; no implicit enabled append)

struct RouteRequest {
    var prompt: String
    var generation: Int
    var stop: Bool
}

enum RouteOutcome: Equatable {
    case ok(providerID: String, model: String, text: String)
    case skipped(reason: String)
    case exhausted(lastError: String)
    case authStop(providerID: String, code: Int)
    case cancelled
    case blocked(reason: String)
}

struct MockResponse {
    var code: Int
    var body: String
    var retryAfter: TimeInterval?
}

protocol Transport {
    func send(endpoint: String, model: String, prompt: String, key: String?) -> MockResponse
}

final class MockTransport: Transport {
    struct Call: Equatable {
        var endpoint: String
        var model: String
        var keyPresent: Bool
        var promptHash: Int
    }
    private let lock = NSLock()
    private var _calls: [Call] = []
    var responses: [String: MockResponse] = [:]
    var defaultOK = "ok"
    /// Test hook: runs after the call is recorded, before the response is returned.
    var onSend: ((String, String) -> Void)?

    var calls: [Call] {
        lock.lock(); defer { lock.unlock() }
        return _calls
    }

    func send(endpoint: String, model: String, prompt: String, key: String?) -> MockResponse {
        var h = prompt.hashValue
        if h < 0 { h = h == Int.min ? Int.max : -h }
        lock.lock()
        _calls.append(Call(endpoint: endpoint, model: model, keyPresent: key != nil && !(key ?? "").isEmpty, promptHash: h))
        let r = responses[model] ?? MockResponse(code: 200, body: defaultOK, retryAfter: nil)
        lock.unlock()
        onSend?(endpoint, model)
        return r
    }
}

final class RouteEngine {
    var store: ProviderStore
    var transport: Transport
    var maxTotalAttempts = 6
    var costCap: Double = 0  // 0 = unset; non-plan providers refused

    private let genLock = NSLock()
    private var _generation = 0

    /// Thread-safe generation. `+= 1` from a transport is two locked ops (not atomic
    /// increment), which is fine for the existing same-thread post-send test.
    /// `run()` does the increment under one lock.
    var generation: Int {
        get {
            genLock.lock()
            defer { genLock.unlock() }
            return _generation
        }
        set {
            genLock.lock()
            defer { genLock.unlock() }
            _generation = newValue
        }
    }

    init(store: ProviderStore, transport: Transport, costCap: Double = 0) {
        self.store = store
        self.transport = transport
        self.costCap = costCap
    }

    /// Only explicit main + explicit fallbacks. No implicit append of enabled profiles.
    /// Consent is parsed https + exact plan endpoint or both opt-ins + key + cost policy.
    /// 401/403 stop. 429/503/5xx go to the next pair (no same-model retry).
    /// One attempt per pair. Stop/generation checked before and after each send.
    func run(_ req: RouteRequest) -> RouteOutcome {
        if req.stop { return .cancelled }
        genLock.lock()
        _generation += 1
        let gen = _generation
        genLock.unlock()

        let enabled = store.store.profiles.filter { $0.enabled }
        guard !enabled.isEmpty else { return .blocked(reason: "no enabled providers") }

        // Explicit chain only.
        var pairs: [RoutePair] = []
        if let mp = store.store.mainProviderID, let mm = store.store.mainModel,
           let p = enabled.first(where: { $0.id == mp }) {
            pairs.append(RoutePair(providerID: p.id, model: mm))
        }
        for f in store.store.fallbacks {
            if pairs.contains(where: { $0.providerID == f.providerID && $0.model == f.model }) { continue }
            guard let p = enabled.first(where: { $0.id == f.providerID }), p.enabled else { continue }
            pairs.append(RoutePair(providerID: p.id, model: f.model))
        }
        guard !pairs.isEmpty else { return .blocked(reason: "empty explicit chain") }

        var lastErr = "no attempts"
        var attempts = 0
        var tried = Set<String>()

        for pair in pairs {
            if req.stop { return .cancelled }
            if generation != gen { return .cancelled }
            let keyID = "\(pair.providerID)|\(pair.model)"
            guard !tried.contains(keyID) else { continue }
            tried.insert(keyID)
            guard attempts < maxTotalAttempts else { break }
            guard let prof = store.profile(pair.providerID), prof.enabled else {
                lastErr = sanitizedError("provider missing")
                continue
            }
            guard let ep = EndpointPolicy.parse(prof.endpoint) else {
                lastErr = sanitizedError("insecure or unparsed endpoint")
                continue
            }
            let plan = EndpointPolicy.isPlanEndpoint(ep)
            // Exact approved endpoint+model required. No implicit enabled append.
            guard store.isApproved(endpoint: prof.endpoint, model: pair.model) else {
                lastErr = sanitizedError("not approved")
                continue
            }
            guard store.hasKey(pair.providerID) else {
                lastErr = sanitizedError("missing key")
                continue
            }
            if !plan {
                guard prof.paidOptIn, prof.externalOptIn, costCap.isFinite, costCap > 0 else {
                    lastErr = sanitizedError("unapproved destination (paid/external/cost)")
                    continue
                }
            }
            guard let key = store.secrets.get(account: store.keyAccount(pair.providerID)) else {
                lastErr = sanitizedError("missing key")
                continue
            }

            if req.stop { return .cancelled }
            if generation != gen { return .cancelled }
            if attempts >= maxTotalAttempts { break }
            attempts += 1
            let resp = transport.send(endpoint: prof.endpoint, model: pair.model, prompt: req.prompt, key: key)
            // re-check after send
            if req.stop { return .cancelled }
            if generation != gen { return .cancelled }
            if resp.code == 200 {
                return .ok(providerID: pair.providerID, model: pair.model, text: resp.body)
            }
            if resp.code == 401 || resp.code == 403 {
                return .authStop(providerID: pair.providerID, code: resp.code)
            }
            // 429/503/5xx (and any other non-200): next pair. Never retry the same model.
            lastErr = sanitizedError("HTTP \(resp.code)")
        }
        return .exhausted(lastError: lastErr)
    }
}
