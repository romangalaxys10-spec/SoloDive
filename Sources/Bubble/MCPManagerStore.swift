import Foundation
import Security

/// User-selected upper bound, NOT consent. Every eventual connection and call
/// must still pass MCPManagerState's fresh, exact endpoint/tool/argument permits.
enum MCPUserScopeMode: String, Codable, CaseIterable {
    case configurationOnly, readOnly, reviewMutations
    var title: String {
        switch self {
        case .configurationOnly: return "Configuration only"
        case .readOnly: return "Read-only requests · ask every time"
        case .reviewMutations: return "Read + proposed changes · ask every time"
        }
    }
}
struct MCPUserScope: Codable, Equatable {
    var mode: MCPUserScopeMode = .configurationOnly
    var toolNames: [String] = []
    var valid: Bool {
        toolNames.count <= 100 && Set(toolNames).count == toolNames.count &&
        toolNames.allSatisfy { name in
            !name.isEmpty && name.utf8.count <= 128 &&
            name.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-").contains($0)
            }
        }
    }
    /// Unknown tools do not match an empty allow-list. Remote descriptors never
    /// expand this user preference. Even true is only a bound, not a permit.
    func permits(tool: String, effect: MCPApprovalEffect) -> Bool {
        guard valid, mode != .configurationOnly, toolNames.contains(tool) else { return false }
        return effect == .readOnly || mode == .reviewMutations
    }
}
struct MCPManagerSettings: Codable, Equatable {
    private(set) var schema = 1
    var configuration = MCPConfiguration()
    var scopes: [UUID: MCPUserScope] = [:]
    var valid: Bool {
        schema == 1 && configuration.valid &&
        Set(scopes.keys) == Set(configuration.profiles.map(\.id)) &&
        scopes.values.allSatisfy(\.valid) && configuration.profiles.allSatisfy { p in
            MCPManagerStore.safeConfiguredText(p.label) &&
            {
                switch p.endpoint {
                case .stdio(let executable, let script):
                    return MCPManagerStore.safeConfiguredText(executable) &&
                        (script.map(MCPManagerStore.safeConfiguredText) ?? true)
                case .https(let url, _):
                    return MCPManagerStore.safeConfiguredText(url)
                }
            }()
        }
    }
}

enum MCPManagerError: Error, LocalizedError {
    case corrupt, invalid, conflict, missing, consent, storage, credential, adapterUnavailable
    var errorDescription: String? {
        switch self {
        case .corrupt: return "Configuration is unreadable or invalid. No changes were made."
        case .invalid: return "Check the server name, exact endpoint and tool allow-list. Do not include secrets."
        case .conflict: return "The profile changed. Select it again before editing."
        case .missing: return "Select an existing server."
        case .consent: return "Explicit confirmation is required."
        case .storage: return "Local configuration could not be saved safely."
        case .credential: return "Keychain operation did not succeed. Review your macOS permissions."
        case .adapterUnavailable: return "Transport is not connected. No test or call was attempted."
        }
    }
}

/// Explicit user-authored settings only; no import, execution history, grants,
/// tool catalogues or secrets persisted in this file.
final class MCPManagerStore {
    let file: URL
    private(set) var settings = MCPManagerSettings()
    private(set) var readError: MCPManagerError?
    private let maximumBytes = 128 * 1024
    init(directory: URL) {
        file = directory.appendingPathComponent("mcp-profiles.v1.json")
        let fm = FileManager.default
        // Merely opening settings cannot create files or contact services.
        guard fm.fileExists(atPath: file.path) else {
            if let values = try? file.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
                readError = .corrupt
            }
            return
        }
        do {
            let meta = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            guard meta.isSymbolicLink == false, meta.isRegularFile == true,
                let size = meta.fileSize, size <= maximumBytes,
                Self.privateDirectory(directory) else { throw MCPManagerError.corrupt }
            let data = try Data(contentsOf: file)
            guard data.count <= maximumBytes else { throw MCPManagerError.corrupt }
            let decoded = try JSONDecoder().decode(MCPManagerSettings.self, from: data)
            guard decoded.valid else { throw MCPManagerError.corrupt }
            settings = decoded
        } catch { readError = .corrupt }
    }

    static func safeConfiguredText(_ value: String) -> Bool {
        // Model also forbids URL user-info/query/fragment, shell strings and flags.
        // Reject common credential forms; arbitrary private text still requires
        // user judgment (never paste secrets into names/URL paths/file paths).
        let patterns = [
            #"(?i)\b(?:password|passwd|secret|token|api[_-]?key|authorization)\s*[:=]\s*[^\s]+"#,
            #"(?i)\bbearer\s+[A-Za-z0-9_.-]+"#,
            #"(?:ghp_|github_pat_|glpat-|wak_|sk-|xox[baprs]-)[A-Za-z0-9_.-]{8,}"#,
            #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#,
        ]
        return !patterns.contains { value.range(of: $0, options: .regularExpression) != nil }
    }

    private static func privateDirectory(_ url: URL) -> Bool {
        guard let meta = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              meta.isDirectory == true, meta.isSymbolicLink == false,
              let mode = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber
        else { return false }
        return mode.intValue & 0o077 == 0
    }

    func replace(_ value: MCPManagerSettings) throws {
        guard readError == nil else { throw MCPManagerError.corrupt }
        guard value.valid else { throw MCPManagerError.invalid }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(value)
        guard data.count <= maximumBytes else { throw MCPManagerError.invalid }
        let fm = FileManager.default
        let directory = file.deletingLastPathComponent()
        if fm.fileExists(atPath: directory.path) {
            guard Self.privateDirectory(directory) else { throw MCPManagerError.storage }
        } else {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            guard Self.privateDirectory(directory) else { throw MCPManagerError.storage }
        }
        if let attrs = try? file.resourceValues(forKeys: [.isSymbolicLinkKey]), attrs.isSymbolicLink == true {
            throw MCPManagerError.storage
        }
        try data.write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        settings = value
    }
}

/// Separate service, exact origin-bound account from MCPProfile. UI never reads
/// existing key values and never exports or logs them. Only explicit save/remove.
protocol MCPSecretVault: AnyObject {
    func save(_ secret: String, account: String) -> Bool
    func remove(account: String) -> Bool
}
final class MCPKeychainVault: MCPSecretVault {
    let service = "local.opensky.solodive-mcp"
    private func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
    func save(_ secret: String, account: String) -> Bool {
        let data = Data(secret.utf8)
        let q = query(account: account)
        let update = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var add = q
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
    func remove(account: String) -> Bool {
        let result = SecItemDelete(query(account: account) as CFDictionary)
        return result == errSecSuccess || result == errSecItemNotFound
    }
}

struct MCPTestPlan: Equatable {
    let profileID: UUID
    let revision: UUID
    let title: String
    let endpoint: String
    let steps: [String]
    let status: String
}

/// Settings view's actual persistence controller, not a transport. Exact
/// revision checks prevent stale form events. No secret retrieval capability.
final class MCPConfigurationEditor {
    private let store: MCPManagerStore
    private let vault: MCPSecretVault
    init(store: MCPManagerStore, vault: MCPSecretVault) {
        self.store = store
        self.vault = vault
    }
    var settingsError: MCPManagerError? { store.readError }
    var profiles: [MCPProfile] { store.settings.configuration.profiles }
    func scope(for id: UUID) -> MCPUserScope? { store.settings.scopes[id] }
    private func current(id: UUID, revision: UUID) throws -> MCPProfile {
        guard store.readError == nil else { throw MCPManagerError.corrupt }
        guard let item = profiles.first(where: { $0.id == id }) else { throw MCPManagerError.missing }
        guard item.revision == revision else { throw MCPManagerError.conflict }
        return item
    }
    @discardableResult
    func add(label: String, endpoint: MCPEndpoint, scope: MCPUserScope) throws -> MCPProfile {
        let p = MCPProfile(label: label, endpoint: endpoint)
        var next = store.settings
        try next.configuration.add(p)
        next.scopes[p.id] = scope
        try store.replace(next)
        return p
    }
    @discardableResult
    func edit(id: UUID, revision: UUID, label: String, endpoint: MCPEndpoint,
              scope: MCPUserScope, confirmedRemoveOldKey: Bool) throws -> MCPProfile {
        let p = try current(id: id, revision: revision)
        var next = store.settings
        try next.configuration.edit(id, label: label, endpoint: endpoint)
        next.scopes[id] = scope
        guard next.valid, let edited = next.configuration.profiles.first(where: { $0.id == id })
        else { throw MCPManagerError.invalid }
        if let old = p.keychainAccount, old != edited.keychainAccount {
            guard confirmedRemoveOldKey else { throw MCPManagerError.consent }
            guard vault.remove(account: old) else { throw MCPManagerError.credential }
        }
        // Any edit disables the profile, replaces revision, invalidates old
        // approvals. This UI has no active transport to cancel.
        try store.replace(next)
        return edited
    }
    func setEnabled(id: UUID, revision: UUID, enabled: Bool, userConfirmed: Bool) throws {
        _ = try current(id:id,revision:revision)
        guard !enabled || userConfirmed else { throw MCPManagerError.consent }
        var next = store.settings
        try next.configuration.setEnabled(id, enabled: enabled)
        try store.replace(next)
    }
    func remove(id: UUID, revision: UUID, userConfirmed: Bool) throws {
        let p = try current(id: id, revision: revision)
        guard userConfirmed else { throw MCPManagerError.consent }
        if let account = p.keychainAccount, !vault.remove(account: account) {
            throw MCPManagerError.credential
        }
        var next = store.settings
        next.configuration.remove(id)
        next.scopes.removeValue(forKey:id)
        try store.replace(next)
    }
    func saveCredential(id: UUID, revision: UUID, secret: String, userConfirmed: Bool) throws {
        let p = try current(id: id, revision: revision)
        guard userConfirmed else { throw MCPManagerError.consent }
        guard let account = p.keychainAccount, !secret.isEmpty, secret.utf8.count <= 8192,
            !secret.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw MCPManagerError.invalid }
        // Credential rotation invalidates prior profile revision/approval. No secret
        // survives in config; old profile is disabled before Keychain update.
        var next = store.settings
        try next.configuration.setEnabled(id, enabled: false)
        try store.replace(next)
        guard vault.save(secret, account: account) else { throw MCPManagerError.credential }
    }
    func removeCredential(id: UUID, revision: UUID, userConfirmed: Bool) throws {
        let p = try current(id: id, revision: revision)
        guard userConfirmed else { throw MCPManagerError.consent }
        guard let account = p.keychainAccount else { throw MCPManagerError.invalid }
        var next = store.settings
        try next.configuration.setEnabled(id, enabled: false)
        try store.replace(next)
        guard vault.remove(account:account) else { throw MCPManagerError.credential }
    }

    func health(id: UUID) -> MCPHealth {
        MCPManagerState(configuration: store.settings.configuration).health(id)
    }

    /// Read-only review plan; not a test/consent/permit and no I/O.
    func testPlan(id: UUID, revision: UUID) throws -> MCPTestPlan {
        let p = try current(id:id,revision:revision)
        let scope = scope(for: id) ?? MCPUserScope()
        let endpoint: String
        var steps = ["Review exact profile/revision, enabled state and selected scope.",
            "Require separate user approval for connection; no standing or persisted grants."]
        switch p.endpoint {
        case .stdio(let executable, let script):
            endpoint = executable + (script.map { "\nScript: \($0)" } ?? "")
            steps.append("Verify pinned resolved executable/script identity and digest through spawn; no shell, PATH expansion or symlink swap. If unverifiable, stop.")
            steps.append("Review explicit local process permission and bounded lifetime; no inherited secret environment.")
        case .https(let url, let credential):
            endpoint = url
            steps.append("Verify exact HTTPS destination, resolved address and TLS; deny redirects before following.")
            steps.append(credential ? "Obtain only this endpoint-bound Keychain item after explicit approval." : "No credential is configured.")
        }
        steps += ["Correlate initialize + tools/list with bounded timeout; validate tool schemas.",
                  "Permission upper bound: \(scope.mode.title). Verified tool allow-list required.",
                  "Tool name, schema, arguments and run identity must be approved afresh for each call.",
                  "Current build has no connected transport adapter. No process, network, or tool call attempted."]
        return MCPTestPlan(profileID:id, revision:revision, title:p.label, endpoint:endpoint,
            steps:steps, status:p.enabled ? "Enabled configuration · not connected" : "Disabled · not connected")
    }
}
