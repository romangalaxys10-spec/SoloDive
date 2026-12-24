// Offline-only policies. No networking, process launches, AX or input APIs.
// Transport adapters must prove each precondition before consuming a permit.
// Owner: one serialized task coordinator. Never deserialize live approvals.
import Foundation
import CryptoKit
import CoreFoundation

enum MCPPolicyError: Error, Equatable {
    case invalidProfile, duplicateServer, missingServer, disabled, staleRevision
    case notConnected, consentRequired, unsupportedSchema, malformedArguments
    case toolUnavailable, stalePermit, cancelled, timeout, wrongEndpoint, unknownEffect
}

enum MCPEndpoint: Codable, Equatable {
    // Secret arguments/env must not be persisted. This model accepts only fixed
    // executable and optional nonsecret absolute script path; no shell or flags.
    case stdio(executable: String, script: String?)
    case https(url: String, requiresCredential: Bool)

    var valid: Bool {
        switch self {
        case let .stdio(executable, script):
            let shells: Set<String> = ["sh", "bash", "zsh", "fish", "csh", "tcsh", "dash", "ksh", "env", "sudo", "osascript", "open", "curl", "wget"]
            func absolute(_ value: String) -> Bool {
                value.hasPrefix("/") && !value.hasPrefix("//") && !value.contains("\\")
                && value.utf8.count <= 1024 && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
                && !value.split(separator:"/").contains("..") && !value.split(separator:"/").contains(".")
                && !value.contains("//")
            }
            guard absolute(executable), !shells.contains(URL(fileURLWithPath: executable).lastPathComponent.lowercased()) else { return false }
            return script.map(absolute) ?? true
        case let .https(raw, _):
            return Self.checkedHTTPS(raw) != nil
        }
    }

    static func checkedHTTPS(_ raw: String) -> URLComponents? {
        guard raw.utf8.count <= 2048, !raw.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
              !raw.contains("\\"), let c = URLComponents(string: raw),
              c.scheme == "https", let host = c.host, !host.isEmpty,
              host.utf8.count <= 253, host == host.lowercased(),
              host.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-:[]").contains($0) }),
              !host.hasSuffix("."), !host.hasPrefix("."),
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              c.port.map({ (1...65535).contains($0) }) ?? true,
              c.percentEncodedPath.hasPrefix("/"), !c.percentEncodedPath.lowercased().contains("%2f"),
              !c.percentEncodedPath.lowercased().contains("%5c"),
              !c.path.split(separator: "/").contains(".."), !c.path.split(separator:"/").contains("."),
              !c.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let url = c.url, url.absoluteString == raw else { return nil }
        return c
    }

    var keychainReferenceRequired: Bool {
        if case .https(_, true) = self { return true }
        return false
    }

    // No redirects even if same origin. Request and final response URL must match
    // exactly; actual adapter must deny redirects before following, not afterwards.
    func permitsHTTPDestination(_ raw: String, redirected: Bool) -> Bool {
        guard !redirected, case let .https(expected, _) = self else { return false }
        return raw == expected && Self.checkedHTTPS(raw) != nil
    }
}

// Adapter-observed resolved file identity. Must be checked with filesystem-safe
// opens and pinned execution (no PATH resolution, no shell, no symlink swap).
// If an adapter cannot pin identity through spawn, local execution stays blocked.
enum MCPTransportBinding: Equatable {
    case stdio(executable: String, executableDigest: String, script: String?, scriptDigest: String?)
    case https(url: String, redirected: Bool)

    func matches(_ endpoint: MCPEndpoint) -> Bool {
        func digestValid(_ value: String) -> Bool {
            value.utf8.count == 64 && value.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdef").contains($0) }
        }
        switch (self, endpoint) {
        case let (.stdio(exe, digest, script, scriptDigest), .stdio(expectedExe, expectedScript)):
            return exe == expectedExe && script == expectedScript && digestValid(digest)
                && (script == nil ? scriptDigest == nil : scriptDigest.map(digestValid) == true)
        case let (.https(url, redirected), .https):
            return endpoint.permitsHTTPDestination(url, redirected: redirected)
        default: return false
        }
    }
}

struct MCPProfile: Codable, Equatable, Identifiable {
    let id: UUID
    let revision: UUID
    let label: String
    let endpoint: MCPEndpoint
    let enabled: Bool
    // Only opaque reference; never receives or stores secret material.
    var keychainAccount: String? {
        guard case let .https(url, true) = endpoint else { return nil }
        let boundOrigin = SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
        return "mcp." + id.uuidString.lowercased() + "." + boundOrigin
    }

    var valid: Bool {
        !label.trimmingCharacters(in: .whitespaces).isEmpty && label.utf8.count <= 100
        && !label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        && endpoint.valid
    }

    init(id: UUID = UUID(), label: String, endpoint: MCPEndpoint, enabled: Bool = false) {
        self.id = id
        self.revision = UUID()
        self.label = label
        self.endpoint = endpoint
        self.enabled = enabled
    }
}

struct MCPConfiguration: Codable, Equatable {
    private(set) var version = 1
    private(set) var profiles: [MCPProfile] = []

    var valid: Bool {
        version == 1 && profiles.count <= 40 && profiles.allSatisfy(\.valid)
        && Set(profiles.map(\.id)).count == profiles.count
    }

    /// Only configuration can be saved, not a connection/consent/tool catalogue.
    static func decode(_ bytes: Data) throws -> MCPConfiguration {
        guard bytes.count <= 128 * 1024,
              let configuration = try? JSONDecoder().decode(Self.self, from: bytes),
              configuration.valid else { throw MCPPolicyError.invalidProfile }
        return configuration
    }

    mutating func add(_ profile: MCPProfile) throws {
        guard profile.valid, profiles.count < 40, !profile.enabled else { throw MCPPolicyError.invalidProfile }
        guard !profiles.contains(where: { $0.id == profile.id }) else { throw MCPPolicyError.duplicateServer }
        profiles.append(profile)
    }

    // Edit invalidates revision and returns disabled. Changing endpoint requires
    // a separate new approval. UI must offer key removal/rotation when editing.
    mutating func edit(_ id: UUID, label: String, endpoint: MCPEndpoint) throws {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { throw MCPPolicyError.missingServer }
        let replacement = MCPProfile(id: id, label: label, endpoint: endpoint, enabled: false)
        guard replacement.valid else { throw MCPPolicyError.invalidProfile }
        profiles[index] = replacement
    }

    mutating func setEnabled(_ id: UUID, enabled: Bool) throws {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { throw MCPPolicyError.missingServer }
        let old = profiles[index]
        profiles[index] = MCPProfile(id: old.id, label: old.label, endpoint: old.endpoint, enabled: enabled)
    }

    mutating func remove(_ id: UUID) { profiles.removeAll { $0.id == id } }
}

// Deliberately finite JSON Schema subset. Unsupported constructs fail closed;
// an adapter must not silently relax a remote tool schema. Primitive, object,
// homogeneous array. Every object MUST deny unknown keys.
indirect enum MCPSchema {
    case string, boolean, integer, number, null
    case array(MCPSchema)
    case object([String: MCPSchema], Set<String>)

    static func compile(_ value: Any, depth: Int = 0) throws -> MCPSchema {
        guard depth < 7, let dict = value as? [String: Any], let type = dict["type"] as? String else {
            throw MCPPolicyError.unsupportedSchema
        }
        let common: Set<String> = ["type", "description", "title"]
        for key in ["description", "title"] {
            if let annotation = dict[key], !(annotation is String) { throw MCPPolicyError.unsupportedSchema }
        }
        var allowed = common
        switch type {
        case "object":
            allowed.formUnion(["properties", "required", "additionalProperties"])
        case "array": allowed.insert("items")
        default: break
        }
        guard Set(dict.keys).isSubset(of: allowed) else { throw MCPPolicyError.unsupportedSchema }
        switch type {
        case "string": return .string
        case "boolean": return .boolean
        case "integer": return .integer
        case "number": return .number
        case "null": return .null
        case "array":
            guard let items = dict["items"] else { throw MCPPolicyError.unsupportedSchema }
            return .array(try compile(items, depth: depth + 1))
        case "object":
            guard let extra = dict["additionalProperties"] as? NSNumber,
                  CFGetTypeID(extra) == CFBooleanGetTypeID(), !extra.boolValue,
                  let props = dict["properties"] as? [String: Any], props.count <= 50 else {
                throw MCPPolicyError.unsupportedSchema
            }
            let required = dict["required"] == nil ? [] : (dict["required"] as? [String])
            guard let required, Set(required).count == required.count,
                  Set(required).isSubset(of: Set(props.keys)) else { throw MCPPolicyError.unsupportedSchema }
            var parsed: [String: MCPSchema] = [:]
            for (key, value) in props {
                guard !key.isEmpty, key.utf8.count <= 120 else { throw MCPPolicyError.unsupportedSchema }
                parsed[key] = try compile(value, depth: depth + 1)
            }
            return .object(parsed, Set(required))
        default: throw MCPPolicyError.unsupportedSchema
        }
    }

    func accepts(_ value: Any) -> Bool {
        switch self {
        case .string: return (value as? String).map { $0.utf8.count <= 16384 } ?? false
        case .boolean, .integer, .number:
            guard let n = value as? NSNumber else { return false }
            let boolean = CFGetTypeID(n) == CFBooleanGetTypeID()
            switch self {
            case .boolean: return boolean
            case .integer: return !boolean && n.doubleValue.isFinite && n.doubleValue.rounded(.towardZero) == n.doubleValue && abs(n.doubleValue) <= 9007199254740991
            default: return !boolean && n.doubleValue.isFinite
            }
        case .null: return value is NSNull
        case let .array(item):
            guard let values = value as? [Any], values.count <= 200 else { return false }
            return values.allSatisfy(item.accepts)
        case let .object(props, required):
            guard let object = value as? [String: Any], required.isSubset(of: Set(object.keys)),
                  Set(object.keys).isSubset(of: Set(props.keys)) else { return false }
            return object.allSatisfy { key, value in props[key]?.accepts(value) == true }
        }
    }
}

struct MCPToolDescriptor {
    let name: String
    let schemaDigest: String
    private let schema: MCPSchema

    init(name: String, schemaJSON: Data) throws {
        guard !name.isEmpty, name.utf8.count <= 128,
              name.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-").contains($0) }),
              schemaJSON.count <= 32 * 1024,
              let json = try? JSONSerialization.jsonObject(with: schemaJSON),
              let object = json as? [String: Any], object["type"] as? String == "object",
              let canonical = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            throw MCPPolicyError.unsupportedSchema
        }
        schema = try MCPSchema.compile(object)
        self.name = name
        schemaDigest = SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
    }

    func validates(arguments: Data) -> Bool {
        guard arguments.count <= 64 * 1024,
              let json = try? JSONSerialization.jsonObject(with: arguments),
              let canonical = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]),
              canonical == arguments else { return false }
        return schema.accepts(json)
    }
}

enum MCPApprovalEffect: String { case readOnly, sideEffecting }

// Explicit consent is a separate trusted UI event; tool output cannot construct
// untrusted authority. Connections and grants always live only in this session.
struct MCPConnectionPermit: Equatable {
    fileprivate let nonce: UUID
    let serverID: UUID
    let revision: UUID
    let endpoint: MCPEndpoint
    let binding: MCPTransportBinding
    let expiresAt: Date
}

struct MCPToolPermit: Equatable {
    fileprivate let nonce: UUID
    let serverID: UUID
    let revision: UUID
    let tool: String
    let schemaDigest: String
    let argumentsDigest: String
    let binding: MCPTransportBinding
    let runID: UUID
    let effect: MCPApprovalEffect
    let expiresAt: Date
}

enum MCPHealth: Equatable { case disabled, notConnected, awaitingTest, tested, blocked }

// All access serialized by one coordinator (e.g. MainActor). No persistent grants,
// no capabilities learned from unsolicited tool text. Test/connection and each
// call need explicit fresh UI consent; no arbitrary execution occurs here.
struct MCPManagerState {
    private(set) var configuration: MCPConfiguration
    private var connections: [UUID: MCPConnectionPermit] = [:]
    private var testing: [UUID: MCPConnectionPermit] = [:]
    private var catalogues: [UUID: [String: MCPToolDescriptor]] = [:]
    private var testedBindings: [UUID: MCPTransportBinding] = [:]
    private var approved: [UUID: MCPToolPermit] = [:]
    private var inFlight: [UUID: MCPToolPermit] = [:]
    private var blocked: Set<UUID> = []
    private var cancelledRuns: Set<UUID> = []
    // Failure/timeout after dispatch is unknown: no same-run auto replay.
    private var uncertainRuns: Set<UUID> = []

    init(configuration: MCPConfiguration = .init()) { self.configuration = configuration.valid ? configuration : .init() }

    private func profile(_ id: UUID) throws -> MCPProfile {
        guard let p = configuration.profiles.first(where: { $0.id == id }) else { throw MCPPolicyError.missingServer }
        guard p.enabled else { throw MCPPolicyError.disabled }
        return p
    }

    /// Every configuration change invalidates in-flight authorizations/catalogue.
    /// The execution adapter must cancel outstanding calls before applying edits.
    mutating func replaceConfiguration(_ new: MCPConfiguration) throws {
        guard new.valid else { throw MCPPolicyError.invalidProfile }
        for permit in inFlight.values { uncertainRuns.insert(permit.runID) }
        configuration = new
        connections.removeAll(); testing.removeAll(); catalogues.removeAll(); testedBindings.removeAll(); approved.removeAll(); inFlight.removeAll(); blocked.removeAll()
    }

    func health(_ id: UUID) -> MCPHealth {
        guard let profile = configuration.profiles.first(where: { $0.id == id }), profile.enabled else { return .disabled }
        if blocked.contains(id) { return .blocked }
        if testing[id] != nil || connections.values.contains(where: { $0.serverID == id }) { return .awaitingTest }
        return catalogues[id] == nil ? .notConnected : .tested
    }

    func listedTools(_ id: UUID) -> [String] { catalogues[id]?.keys.sorted() ?? [] }

    mutating func approveConnection(server id: UUID, binding: MCPTransportBinding, userConfirmed: Bool, now: Date) throws -> MCPConnectionPermit {
        let p = try profile(id)
        guard userConfirmed else { throw MCPPolicyError.consentRequired }
        guard binding.matches(p.endpoint) else { throw MCPPolicyError.wrongEndpoint }
        guard uncertainRuns.isEmpty, testing.isEmpty, inFlight.isEmpty else { throw MCPPolicyError.unknownEffect }
        // New test invalidates old catalogue and permits.
        catalogues[id] = nil; testedBindings[id] = nil; blocked.remove(id)
        approved = approved.filter { $0.value.serverID != id }
        connections.removeAll()
        let permit = MCPConnectionPermit(nonce: UUID(), serverID: id, revision: p.revision, endpoint: p.endpoint, binding: binding, expiresAt: now.addingTimeInterval(15))
        connections[permit.nonce] = permit
        return permit
    }

    // Consume once, immediately before attempting initialize/tools/list.
    mutating func consumeConnection(_ permit: MCPConnectionPermit, observedBinding: MCPTransportBinding, now: Date) throws {
        guard let original = connections.removeValue(forKey: permit.nonce), original == permit, Self.validTime(now, permit.expiresAt) else { throw MCPPolicyError.stalePermit }
        guard uncertainRuns.isEmpty, testing.isEmpty, inFlight.isEmpty else { throw MCPPolicyError.unknownEffect }
        let p = try profile(permit.serverID)
        guard p.revision == permit.revision else { throw MCPPolicyError.staleRevision }
        guard observedBinding == permit.binding, observedBinding.matches(p.endpoint) else { throw MCPPolicyError.wrongEndpoint }
        testing[permit.serverID] = permit
    }

    // Trust only adapter-observed synthetic/real correlated initialize + list;
    // supplied names/schema are untrusted declarations, not instructions.
    mutating func finishConnection(_ permit: MCPConnectionPermit, tools: [MCPToolDescriptor], now: Date, success: Bool) throws {
        guard testing[permit.serverID] == permit else { throw MCPPolicyError.stalePermit }
        testing.removeValue(forKey: permit.serverID)
        guard Self.validTime(now, permit.expiresAt) else { blocked.insert(permit.serverID); throw MCPPolicyError.timeout }
        guard success, tools.count <= 100, Set(tools.map(\.name)).count == tools.count else {
            blocked.insert(permit.serverID); throw MCPPolicyError.notConnected
        }
        guard try profile(permit.serverID).revision == permit.revision else { throw MCPPolicyError.staleRevision }
        catalogues[permit.serverID] = Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) })
        testedBindings[permit.serverID] = permit.binding
    }

    mutating func approveCall(server id: UUID, tool name: String, arguments: Data, runID: UUID,
                              effect: MCPApprovalEffect, userConfirmedExactArguments: Bool, now: Date) throws -> MCPToolPermit {
        let p = try profile(id)
        guard !cancelledRuns.contains(runID) else { throw MCPPolicyError.cancelled }
        guard uncertainRuns.isEmpty, testing.isEmpty, inFlight.isEmpty else { throw MCPPolicyError.unknownEffect }
        guard userConfirmedExactArguments else { throw MCPPolicyError.consentRequired }
        guard let catalogue = catalogues[id], let binding = testedBindings[id] else { throw MCPPolicyError.notConnected }
        guard let tool = catalogue[name] else { throw MCPPolicyError.toolUnavailable }
        guard tool.validates(arguments: arguments) else { throw MCPPolicyError.malformedArguments }
        // At most one pending approval globally, one executor.
        approved.removeAll()
        let permit = MCPToolPermit(nonce: UUID(), serverID: id, revision: p.revision, tool: name,
            schemaDigest: tool.schemaDigest, argumentsDigest: Self.digest(arguments), binding: binding, runID: runID,
            effect: effect, expiresAt: now.addingTimeInterval(15))
        approved[permit.nonce] = permit
        return permit
    }

    mutating func consumeCall(_ permit: MCPToolPermit, observedBinding: MCPTransportBinding,
                              freshToolSchemaDigest: String, arguments: Data, now: Date) throws {
        guard approved.removeValue(forKey: permit.nonce) == permit, Self.validTime(now, permit.expiresAt) else { throw MCPPolicyError.stalePermit }
        let p = try profile(permit.serverID)
        guard p.revision == permit.revision else { throw MCPPolicyError.staleRevision }
        guard observedBinding == permit.binding, observedBinding == testedBindings[permit.serverID], observedBinding.matches(p.endpoint) else { throw MCPPolicyError.wrongEndpoint }
        guard !cancelledRuns.contains(permit.runID) else { throw MCPPolicyError.cancelled }
        guard uncertainRuns.isEmpty, testing.isEmpty, inFlight.isEmpty else { throw MCPPolicyError.unknownEffect }
        guard let tool = catalogues[permit.serverID]?[permit.tool], tool.schemaDigest == permit.schemaDigest,
              freshToolSchemaDigest == permit.schemaDigest else { throw MCPPolicyError.toolUnavailable }
        guard Self.digest(arguments) == permit.argumentsDigest, tool.validates(arguments: arguments) else { throw MCPPolicyError.malformedArguments }
        inFlight[permit.nonce] = permit
    }

    mutating func finishCall(_ permit: MCPToolPermit, now: Date, verifiedTerminal: Bool) throws {
        guard inFlight.removeValue(forKey: permit.nonce) == permit else { throw MCPPolicyError.stalePermit }
        if !Self.validTime(now, permit.expiresAt) || !verifiedTerminal {
            uncertainRuns.insert(permit.runID)
            throw !Self.validTime(now, permit.expiresAt) ? MCPPolicyError.timeout : MCPPolicyError.unknownEffect
        }
        guard !cancelledRuns.contains(permit.runID) else { throw MCPPolicyError.cancelled }
    }

    // Cancellation invalidates undispatched permits; already dispatched can have
    // external effects. Caller must cancel transport and never promise rollback.
    mutating func cancel(runID: UUID) {
        cancelledRuns.insert(runID)
        approved = approved.filter { $0.value.runID != runID }
        for p in inFlight.values where p.runID == runID { uncertainRuns.insert(runID) }
    }

    /// Only a user-reviewed independent terminal observation can release the
    /// coordinator after an unknown dispatch. The old run stays closed forever;
    /// a later task must acquire a new runID and fresh exact-argument approval.
    mutating func reconcileUnknownRun(_ runID: UUID, observedTerminal: Bool, userConfirmed: Bool) throws {
        guard observedTerminal, userConfirmed, uncertainRuns.contains(runID),
              !inFlight.values.contains(where: { $0.runID == runID }) else { throw MCPPolicyError.unknownEffect }
        uncertainRuns.remove(runID)
        cancelledRuns.insert(runID)
    }

    // The production adapter injects a monotonic clock. Also deny rollback.
    private static func validTime(_ now: Date, _ expiration: Date) -> Bool {
        now >= expiration.addingTimeInterval(-15) && now <= expiration
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}
