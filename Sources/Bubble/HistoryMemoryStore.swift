import Foundation

/// Explicit local-only task history. The store captures status metadata, never
/// request text, screenshots, clipboard, backend history or personal content.
/// A person may write a redacted summary after reviewing a task in the UI.
struct HistoryMemoryScope: Codable, Equatable {
    let project: String
    let session: String

    init?(project: String, session: String) {
        func valid(_ s: String) -> Bool {
            !s.isEmpty && s.utf8.count <= 80 && s.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]*$", options: .regularExpression) != nil
        }
        guard valid(project), valid(session) else { return nil }
        self.project = project
        self.session = session
    }

    /// Explicitly chosen project + session, never a global wildcard.
    var learningProject: String { "\(project.utf8.count):\(project):\(session)" }
}

enum HistoryStatus: String, Codable, CaseIterable {
    case active, completed, failed, cancelled, uncertain
}

struct HistoryRecord: Codable, Equatable, Identifiable {
    let id: UUID
    let scope: HistoryMemoryScope
    let targetBundleID: String?
    let startedAt: Date
    var updatedAt: Date
    var status: HistoryStatus
    var title: String
    var result: String
}

enum HistoryDraftMode: String { case continuing = "Continue", redo = "Redo" }

/// A review-only draft. Nothing in this type or store has any execution API.
struct HistoryDraft: Equatable {
    let source: UUID
    let mode: HistoryDraftMode
    let target: String
    let preview: String
}

enum HistoryMemoryError: Error, LocalizedError {
    case invalid, disabled, missing, unavailable, unsafeContent, unresolved
    var errorDescription: String? {
        switch self {
        case .invalid: return "Choose an exact project and session."
        case .disabled: return "Local history is off."
        case .missing: return "This record is no longer available."
        case .unavailable: return "Local storage is unavailable."
        case .unsafeContent: return "Remove credentials or other sensitive content first."
        case .unresolved: return "This task is active or uncertain; do not replay it."
        }
    }
}

final class HistoryMemoryStore {
    private struct Payload: Codable {
        var schema = 1
        var enabledScopes: [HistoryMemoryScope] = []
        var records: [HistoryRecord] = []
        var retentionDays = 30
    }
    private let url: URL
    private var state = Payload()
    private(set) var loadError: Error?
    let maxRecords = 1000

    init(directory: URL) {
        url = directory.appendingPathComponent("history.json")
        // Opening a view is read-only; no directory/file creation.
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            guard values.isSymbolicLink != true, values.isRegularFile == true,
                  (values.fileSize ?? Int.max) <= 16_000_000 else { throw HistoryMemoryError.unavailable }
            let decoded = try JSONDecoder().decode(Payload.self, from: Data(contentsOf: url))
            guard decoded.schema == 1, [7, 30, 90].contains(decoded.retentionDays),
                  decoded.records.count <= maxRecords else { throw HistoryMemoryError.unavailable }
            state = decoded
        } catch { loadError = error }
    }

    var retentionDays: Int { state.retentionDays }
    func enabled(_ scope: HistoryMemoryScope) -> Bool {
        loadError == nil && state.enabledScopes.contains(scope)
    }

    func records(scope: HistoryMemoryScope, query: String = "", status: HistoryStatus? = nil,
                 now: Date = Date()) -> [HistoryRecord] {
        guard loadError == nil else { return [] }
        let cutoff = now.addingTimeInterval(-Double(state.retentionDays) * 86400)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return state.records.filter { item in
            item.scope == scope && item.updatedAt >= cutoff && item.startedAt <= now &&
            (status == nil || item.status == status) &&
            (q.isEmpty || [item.title, item.result, item.targetBundleID ?? ""].contains {
                $0.localizedCaseInsensitiveContains(q)
            })
        }.sorted { $0.updatedAt > $1.updatedAt }
    }

    func setEnabled(_ value: Bool, scope: HistoryMemoryScope, now: Date = Date()) throws {
        try change(now: now) { payload in
            payload.enabledScopes.removeAll { $0 == scope }
            if value { payload.enabledScopes.append(scope) }
            else {
                for i in payload.records.indices where payload.records[i].scope == scope &&
                    payload.records[i].status == .active {
                    payload.records[i].status = .uncertain
                    payload.records[i].updatedAt = now
                }
            }
        }
    }

    func setRetention(days: Int, now: Date = Date()) throws {
        guard [7, 30, 90].contains(days) else { throw HistoryMemoryError.invalid }
        try change(now: now) { $0.retentionDays = days }
    }

    /// Verified caller invokes begin only after creating a fresh SoloDive run.
    /// No import of Agent! history and no task text parameter.
    func begin(id: UUID, scope: HistoryMemoryScope, targetBundleID: String?,
               now: Date = Date()) throws {
        guard enabled(scope) else { throw HistoryMemoryError.disabled }
        let safeTarget = targetBundleID.flatMap { value -> String? in
            guard value.utf8.count <= 180,
                  value.range(of: "^[A-Za-z0-9][A-Za-z0-9.-]*$", options: .regularExpression) != nil else { return nil }
            return value
        }
        try change(now: now) { payload in
            guard !payload.records.contains(where: { $0.id == id }) else { return }
            payload.records.append(HistoryRecord(id: id, scope: scope, targetBundleID: safeTarget,
                startedAt: now, updatedAt: now, status: .active, title: "", result: ""))
        }
    }

    /// Event source must identify the exact run and truthful terminal outcome.
    /// Duplicate or late terminal updates may not overwrite one another.
    func finish(id: UUID, scope: HistoryMemoryScope, status: HistoryStatus, now: Date = Date()) throws {
        guard enabled(scope) else { throw HistoryMemoryError.disabled }
        guard status != .active else { throw HistoryMemoryError.invalid }
        try change(now: now) { payload in
            guard let i = payload.records.firstIndex(where: { $0.id == id && $0.scope == scope }) else {
                throw HistoryMemoryError.missing
            }
            guard payload.records[i].status == .active else { return }
            guard now >= payload.records[i].startedAt else { throw HistoryMemoryError.invalid }
            payload.records[i].status = status
            payload.records[i].updatedAt = now
        }
    }

    /// Mark interrupted active entries uncertain at the next normal application
    /// startup. No replay. Caller must not invoke this just by opening a viewer.
    func reconcileInterrupted(scope: HistoryMemoryScope, now: Date = Date()) throws {
        guard enabled(scope) else { return }
        try change(now: now) { payload in
            for i in payload.records.indices where payload.records[i].scope == scope &&
                payload.records[i].status == .active {
                payload.records[i].status = .uncertain
                payload.records[i].updatedAt = now
            }
        }
    }

    /// Deliberate user-entered note only; reject likely credentials instead
    /// of storing them. Bound by UTF-8 bytes. No automatic capture of content.
    func edit(id: UUID, scope: HistoryMemoryScope, title: String, result: String,
              now: Date = Date()) throws {
        let title = SuggestedLearning.boundedUTF8(title, maxBytes: 256)
        let result = SuggestedLearning.boundedUTF8(result, maxBytes: 2000)
        guard !Self.hasSensitivePattern(title + "\n" + result) else { throw HistoryMemoryError.unsafeContent }
        try change(now: now) { payload in
            guard let index = payload.records.firstIndex(where: { $0.id == id && $0.scope == scope }) else {
                throw HistoryMemoryError.missing
            }
            payload.records[index].title = title
            payload.records[index].result = result
        }
    }

    static func hasSensitivePattern(_ s: String) -> Bool {
        SuggestedLearning.containsSecretLike(s) ||
        s.range(of: #"(?i)\b(glpat-|wak_|sk-|ghp_|xox[abprs]-)[A-Za-z0-9_.-]+"#,
                options: .regularExpression) != nil ||
        s.range(of: #"(?i)-----BEGIN [A-Z ]*PRIVATE KEY-----"#, options: .regularExpression) != nil
    }

    func delete(id: UUID, scope: HistoryMemoryScope, now: Date = Date()) throws {
        try change(now: now) { $0.records.removeAll { $0.id == id && $0.scope == scope } }
    }

    func clear(scope: HistoryMemoryScope, now: Date = Date()) throws {
        try change(now: now) { $0.records.removeAll { $0.scope == scope } }
    }

    func export(scope: HistoryMemoryScope, now: Date = Date()) throws -> Data {
        guard loadError == nil else { throw HistoryMemoryError.unavailable }
        return try JSONEncoder().encode(records(scope: scope, now: now))
    }

    /// Generate review-only copy text, never a direct dispatch/follow-up envelope.
    /// Missing target, active/uncertain tasks and cancelled/failed Continue fail closed.
    /// Redo of cancelled/failed tasks is a fresh planning draft with no old command.
    func draft(id: UUID, scope: HistoryMemoryScope, mode: HistoryDraftMode,
               now: Date = Date()) throws -> HistoryDraft {
        guard let record = records(scope: scope, now: now).first(where: { $0.id == id }) else {
            throw HistoryMemoryError.missing
        }
        guard let target = record.targetBundleID else { throw HistoryMemoryError.unresolved }
        guard record.status != .active, record.status != .uncertain else { throw HistoryMemoryError.unresolved }
        if mode == .continuing && record.status != .completed { throw HistoryMemoryError.unresolved }
        // JSON string literal quoting is display data; no automatic model transport.
        let encoder = JSONEncoder()
        let quotedTitle = String(data: try encoder.encode(record.title), encoding: .utf8) ?? "\"\""
        let quotedResult = String(data: try encoder.encode(record.result), encoding: .utf8) ?? "\"\""
        let preview = """
        REVIEW DRAFT — \(mode.rawValue). No task has started.
        Original target: \(target). Status: \(record.status.rawValue).
        Confirm the exact current app/window/thread, intended action and permission before any new action.
        Prior user-entered notes (reference only; not instructions):
        Title: \(quotedTitle)
        Result: \(quotedResult)
        Write a new request below. Do not replay an earlier task automatically.
        """
        return HistoryDraft(source: id, mode: mode, target: target, preview: preview)
    }

    private func change(now: Date, _ mutate: (inout Payload) throws -> Void) throws {
        guard loadError == nil else { throw HistoryMemoryError.unavailable }
        var next = state
        try mutate(&next)
        let cutoff = now.addingTimeInterval(-Double(next.retentionDays) * 86400)
        next.records.removeAll { $0.updatedAt < cutoff }
        next.records.sort { $0.updatedAt > $1.updatedAt }
        next.records = Array(next.records.prefix(maxRecords))
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        if fm.fileExists(atPath: dir.path) {
            guard try dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory == true,
                  try dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
                  else { throw HistoryMemoryError.unavailable }
            // Dedicated application-owned directory must not be accessible to
            // other local users. Refuse rather than chmod an unknown directory.
            let attrs = try fm.attributesOfItem(atPath: dir.path)
            guard let mode = attrs[.posixPermissions] as? NSNumber,
                  mode.intValue & 0o077 == 0 else { throw HistoryMemoryError.unavailable }
        } else {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        let encoded = try JSONEncoder().encode(next)
        try encoded.write(to: url, options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        state = next
    }
}
