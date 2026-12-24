import Foundation
import SQLite3

/// Small native local structured store. SQLite + FTS5 under the injected directory only.
/// No Python, no vector DB, no OpenAI, no Mem0, no network.
///
/// Retrieve hard-filters project + app + status == .approved, then lexical rank.
/// Never returns another project's lessons.
public final class LearningStore {

    public static let schemaVersion = 1
    public static let dbFileName = "learning.sqlite3"

    public let directory: URL
    public let usesFile: Bool

    private var db: OpaquePointer?
    private let lock = NSLock()
    private var lastErrorInternal: String?

    public init(directory: URL) {
        self.directory = directory
        let fm = FileManager.default
        var isDir: ObjCBool = false
        var path = directory.appendingPathComponent(Self.dbFileName).path
        if fm.fileExists(atPath: directory.path, isDirectory: &isDir), !isDir.boolValue {
            // Not a directory: in-memory fallback (a persistence test will fail, as it should).
            path = ":memory:"
        } else if !fm.fileExists(atPath: directory.path) {
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                lastErrorInternal = "mkdir failed: \(error.localizedDescription)"
                path = ":memory:"
            }
        }

        let (handle, ok) = Self.open(path: path)
        if let handle, ok {
            db = handle
            usesFile = (path != ":memory:")
            Self.configure(db: handle)
            if !Self.migrate(db: handle), lastErrorInternal == nil {
                lastErrorInternal = "migrate failed"
            }
        } else {
            let (mem, _) = Self.open(path: ":memory:")
            db = mem
            usesFile = false
            lastErrorInternal = "sqlite open failed for \(path)"
            if let mem {
                Self.configure(db: mem)
                _ = Self.migrate(db: mem)
            }
        }
    }

    deinit {
        lock.lock()
        if let db { sqlite3_close_v2(db) }
        db = nil
        lock.unlock()
    }

    public var lastError: String? {
        lock.lock(); defer { lock.unlock() }
        return lastErrorInternal
    }

    public var isOpen: Bool { db != nil }

    // MARK: - Open / schema

    private static func open(path: String) -> (OpaquePointer?, Bool) {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            return (nil, false)
        }
        return (handle, true)
    }

    private static func configure(db: OpaquePointer) {
        _ = execRaw(db, "PRAGMA journal_mode=WAL;")
        _ = execRaw(db, "PRAGMA synchronous=NORMAL;")
        _ = execRaw(db, "PRAGMA busy_timeout=5000;")
        _ = execRaw(db, "PRAGMA foreign_keys=ON;")
    }

    private static func migrate(db: OpaquePointer) -> Bool {
        let ddl = """
        CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS episodes (
          id TEXT PRIMARY KEY,
          run_id TEXT NOT NULL,
          project TEXT NOT NULL,
          app_bundle_id TEXT,
          intent_redacted TEXT NOT NULL,
          route TEXT,
          outcome TEXT NOT NULL,
          correction TEXT,
          elapsed REAL,
          captured_at REAL NOT NULL,
          schema_version INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_episodes_project ON episodes(project);
        CREATE INDEX IF NOT EXISTS idx_episodes_run ON episodes(run_id);
        CREATE TABLE IF NOT EXISTS lessons (
          id TEXT NOT NULL,
          version INTEGER NOT NULL,
          project TEXT NOT NULL,
          app_bundle_id TEXT,
          kind TEXT NOT NULL,
          title TEXT NOT NULL,
          body TEXT NOT NULL,
          evidence_run_id TEXT NOT NULL,
          status TEXT NOT NULL,
          confidence REAL NOT NULL,
          created_at REAL NOT NULL,
          approved_at REAL,
          is_current INTEGER NOT NULL DEFAULT 1,
          PRIMARY KEY (id, version)
        );
        CREATE TABLE IF NOT EXISTS reviewed_evaluations (
          id TEXT NOT NULL,
          version INTEGER NOT NULL,
          report TEXT NOT NULL,
          PRIMARY KEY(id,version),
          FOREIGN KEY(id,version) REFERENCES lessons(id,version) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_lessons_project ON lessons(project, status, is_current);
        CREATE UNIQUE INDEX IF NOT EXISTS idx_lessons_one_current ON lessons(id) WHERE is_current = 1;
        CREATE VIRTUAL TABLE IF NOT EXISTS lessons_fts USING fts5(
          id UNINDEXED,
          version UNINDEXED,
          title,
          body,
          tokenize='unicode61 remove_diacritics 2'
        );
        """
        guard execRaw(db, ddl) else { return false }
        setMeta(db, key: "schema_version", value: String(LearningStore.schemaVersion))
        return true
    }

    private static func execRaw(_ db: OpaquePointer?, _ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private static func setMeta(_ db: OpaquePointer?, key: String, value: String) {
        guard let stmt = prepare(
            db,
            "INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value"
        ) else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        bindText(stmt, 2, value)
        _ = sqlite3_step(stmt)
    }

    // MARK: - Public writes

    /// Stores a redacted, bounded episode. Idempotent on the same id.
    /// Secrets in intent/correction are stripped before they hit disk.
    public func record(episode: LearningEpisode) {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return }
        let intent = SuggestedLearning.redactSecrets(
            SuggestedLearning.boundedUTF8(episode.intentRedacted, maxBytes: SuggestedLearning.maxIntentBytes)
        )
        let corr = episode.correction.map {
            SuggestedLearning.redactSecrets(
                SuggestedLearning.boundedUTF8($0, maxBytes: SuggestedLearning.maxCorrectionBytes)
            )
        }
        let sql = """
        INSERT INTO episodes(id, run_id, project, app_bundle_id, intent_redacted, route, outcome, correction, elapsed, captured_at, schema_version)
        VALUES(?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET
          run_id=excluded.run_id, project=excluded.project, app_bundle_id=excluded.app_bundle_id,
          intent_redacted=excluded.intent_redacted, route=excluded.route, outcome=excluded.outcome,
          correction=excluded.correction, elapsed=excluded.elapsed, captured_at=excluded.captured_at,
          schema_version=excluded.schema_version
        """
        guard let stmt = Self.prepare(db, sql) else { fail("prepare record"); return }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, episode.id)
        Self.bindText(stmt, 2, episode.runID)
        Self.bindText(stmt, 3, episode.project)
        Self.bindOptionalText(stmt, 4, episode.appBundleID)
        Self.bindText(stmt, 5, intent)
        Self.bindOptionalText(stmt, 6, episode.route)
        Self.bindText(stmt, 7, episode.outcome.rawValue)
        Self.bindOptionalText(stmt, 8, corr)
        if let elapsed = episode.elapsed {
            sqlite3_bind_double(stmt, 9, elapsed)
        } else {
            sqlite3_bind_null(stmt, 9)
        }
        sqlite3_bind_double(stmt, 10, episode.capturedAt.timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 11, Int64(episode.schemaVersion))
        guard sqlite3_step(stmt) == SQLITE_DONE else { fail("step record"); return }
    }

    /// Forces status .candidate, version 1. Sanitizes title/body. Idempotent on existing id.
    public func propose(lesson lessonIn: Lesson) -> Lesson {
        lock.lock(); defer { lock.unlock() }
        guard db != nil else { return lessonIn }
        if let existing = currentLocked(id: lessonIn.id) {
            return existing
        }
        var lesson = lessonIn
        lesson.version = 1
        lesson.status = .candidate
        lesson.confidence = min(1, max(0, lesson.confidence))
        lesson.title = SuggestedLearning.boundedUTF8(
            SuggestedLearning.redactSecrets(lesson.title), maxBytes: SuggestedLearning.maxTitleBytes
        )
        lesson.body = SuggestedLearning.sanitizeUntrustedBody(
            SuggestedLearning.redactSecrets(lesson.body)
        )
        guard insertLocked(lesson, isCurrent: true) else { return lesson }
        return lesson
    }

    /// Approve a candidate (or re-approve rejected / rolled-back). `editedBody` bumps the version.
    /// Edited body is sanitized: injection stays data.
    public func approve(id: String, editedBody: String?) -> Lesson? {
        lock.lock(); defer { lock.unlock() }
        guard db != nil else { return nil }
        guard var cur = currentLocked(id: id) else { return nil }
        if cur.status == .deleted { return nil }

        let now = Date()
        if let edited = editedBody {
            let newBody = SuggestedLearning.sanitizeUntrustedBody(
                SuggestedLearning.redactSecrets(edited)
            )
            if newBody != cur.body {
                let nextVer = (maxVersionLocked(id: id) ?? cur.version) + 1
                var next = cur
                next.version = nextVer
                next.body = newBody
                next.status = .approved
                next.approvedAt = now
                guard retireCurrentLocked(id: id) else { return nil }
                guard insertLocked(next, isCurrent: true) else { return nil }
                return next
            }
        }
        cur.status = .approved
        cur.approvedAt = now
        guard updateCurrentLocked(cur, isCurrent: true) else { return nil }
        return cur
    }

    /// Application-facing approval gate. Re-evaluate the current exact candidate
    /// with its local source evidence inside the store lock; stale or fabricated
    /// results cannot promote. Legacy approve() remains for isolated fixture suites.
    func approveReviewed(expected: Lesson, report: CandidateEvalReport, userConfirmed: Bool) throws -> Lesson {
        guard userConfirmed else { throw CandidateReviewError.confirmation }
        lock.lock(); defer { lock.unlock() }
        guard let db, Self.execRaw(db,"BEGIN IMMEDIATE;") else { throw CandidateReviewError.notEvaluated }
        var committed = false
        defer { if !committed { _ = Self.execRaw(db,"ROLLBACK;") } }
        guard let cur = currentLocked(id: expected.id), cur == expected,
              cur.status == .candidate else { throw CandidateReviewError.stale }
        let verified = LearningCandidateEval.evaluate(cur, episodes: episodesLocked(project: cur.project))
        guard verified.passed, verified == report else { throw CandidateReviewError.notEvaluated }
        guard let encoded = try? JSONEncoder().encode(verified),
              let json = String(data:encoded,encoding:.utf8),
              let stmt = Self.prepare(db,"INSERT INTO reviewed_evaluations(id,version,report) VALUES(?,?,?) ON CONFLICT(id,version) DO UPDATE SET report=excluded.report")
        else { throw CandidateReviewError.notEvaluated }
        Self.bindText(stmt,1,cur.id); sqlite3_bind_int64(stmt,2,Int64(cur.version)); Self.bindText(stmt,3,json)
        let stored = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        guard stored else { throw CandidateReviewError.notEvaluated }
        var promoted = cur
        promoted.status = .approved
        promoted.approvedAt = Date()
        promoted.confidence = Double(verified.afterCorrect) / Double(verified.rows.count)
        guard updateCurrentLocked(promoted,isCurrent:true), Self.execRaw(db,"COMMIT;")
        else { throw CandidateReviewError.notEvaluated }
        committed = true
        return promoted
    }

    /// A persisted proof is validated again against exact approved content,
    /// current evaluator version and current evidence. Old unproved approvals
    /// (e.g. fixture-only approve()) do not become previewable recommendations.
    func reviewedProof(id: String, project: String) -> CandidateEvalReport? {
        lock.lock(); defer { lock.unlock() }
        guard let cur = currentLocked(id:id), cur.project == project, cur.status == .approved else { return nil }
        return validatedProofLocked(cur)
    }

    private func validatedProofLocked(_ lesson: Lesson) -> CandidateEvalReport? {
        guard let db, let stmt = Self.prepare(db,"SELECT report FROM reviewed_evaluations WHERE id=? AND version=?")
        else { return nil }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt,1,lesson.id); sqlite3_bind_int64(stmt,2,Int64(lesson.version))
        guard sqlite3_step(stmt)==SQLITE_ROW, let raw=sqlite3_column_text(stmt,0),
              let decoded=try? JSONDecoder().decode(CandidateEvalReport.self,from:Data(String(cString:raw).utf8)),
              decoded.passed else { return nil }
        let recomputed=LearningCandidateEval.evaluate(lesson,episodes:episodesLocked(project:lesson.project))
        return decoded==recomputed ? decoded:nil
    }

    /// Undo can restore a previously evaluated approved version only, not an
    /// unproved historical approval. Otherwise mark current version rolled back.
    func rollbackReviewed(id:String, project:String) throws {
        lock.lock(); defer { lock.unlock() }
        guard let db, Self.execRaw(db,"BEGIN IMMEDIATE;") else { throw CandidateReviewError.notEvaluated }
        var committed=false
        defer { if !committed { _ = Self.execRaw(db,"ROLLBACK;") } }
        guard let cur=currentLocked(id:id), cur.project==project else { throw CandidateReviewError.missing }
        var marked=cur
        marked.status = .rolledBack
        if let prev=previousApprovedLocked(id:id,below:cur.version), validatedProofLocked(prev) != nil {
            guard updateCurrentLocked(marked,isCurrent:false), updateVersionLocked(prev,isCurrent:true)
            else { throw CandidateReviewError.notEvaluated }
        } else {
            marked.approvedAt=nil
            guard updateCurrentLocked(marked,isCurrent:true) else { throw CandidateReviewError.notEvaluated }
        }
        guard Self.execRaw(db,"COMMIT;") else { throw CandidateReviewError.notEvaluated }
        committed=true
    }

    public func reject(id: String) {
        lock.lock(); defer { lock.unlock() }
        guard let db, var cur = currentLocked(id: id), Self.execRaw(db,"BEGIN IMMEDIATE;") else { return }
        var committed=false
        defer { if !committed { _ = Self.execRaw(db,"ROLLBACK;") } }
        guard let stmt=Self.prepare(db,"DELETE FROM reviewed_evaluations WHERE id=? AND version=?") else { return }
        Self.bindText(stmt,1,id); sqlite3_bind_int64(stmt,2,Int64(cur.version))
        let revoked=sqlite3_step(stmt)==SQLITE_DONE
        sqlite3_finalize(stmt)
        guard revoked else { return }
        cur.status = .rejected
        cur.approvedAt = nil
        guard updateCurrentLocked(cur,isCurrent:true), Self.execRaw(db,"COMMIT;") else { return }
        committed=true
    }

    /// Restore the previous approved version, or mark the current version .rolledBack.
    public func rollback(id: String) {
        lock.lock(); defer { lock.unlock() }
        guard db != nil, let cur = currentLocked(id: id) else { return }
        if let prev = previousApprovedLocked(id: id, below: cur.version) {
            var marked = cur
            marked.status = .rolledBack
            _ = updateCurrentLocked(marked, isCurrent: false)

            var restored = prev
            restored.status = .approved
            _ = updateVersionLocked(restored, isCurrent: true)
        } else {
            var marked = cur
            marked.status = .rolledBack
            _ = updateCurrentLocked(marked, isCurrent: true)
        }
    }

    /// Soft delete every version of this lesson. Retrieve never returns deleted.
    public func delete(id: String) {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return }
        guard let stmt = Self.prepare(db, "UPDATE lessons SET status='deleted', is_current=0 WHERE id=?") else { return }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, id)
        _ = sqlite3_step(stmt)
        dropFTS(id: id)
    }

    /// Physically delete the selected lesson's versions and FTS entries.
    /// This is an application-level deletion, not a forensic disk guarantee.
    public func purgeLesson(id: String, project: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let db, !project.isEmpty, let cur = currentLocked(id: id), cur.project == project else { return false }
        guard Self.execRaw(db, "PRAGMA secure_delete=ON;"), Self.execRaw(db, "BEGIN IMMEDIATE;") else { return false }
        var committed = false
        defer { if !committed { _ = Self.execRaw(db, "ROLLBACK;") } }
        guard let stmt = Self.prepare(db, "DELETE FROM lessons WHERE id=? AND project=?") else { return false }
        Self.bindText(stmt, 1, id); Self.bindText(stmt, 2, project)
        let deleted = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        guard deleted, let fts = Self.prepare(db, "DELETE FROM lessons_fts WHERE id=?") else { return false }
        Self.bindText(fts, 1, id)
        let cleared = sqlite3_step(fts) == SQLITE_DONE
        sqlite3_finalize(fts)
        guard cleared, Self.execRaw(db, "COMMIT;") else { return false }
        committed = true
        _ = Self.execRaw(db, "PRAGMA wal_checkpoint(TRUNCATE);")
        return true
    }

    /// Editing a suggested lesson does NOT approve it. Version remains quarantined
    /// pending an evaluation of the edited content and a separate review decision.
    public func reviseCandidate(id: String, project: String, body: String) -> Lesson? {
        lock.lock(); defer { lock.unlock() }
        guard let db, let cur = currentLocked(id: id), cur.project == project,
              cur.status != .deleted else { return nil }
        guard Self.execRaw(db, "BEGIN IMMEDIATE;") else { return nil }
        var committed = false
        defer { if !committed { _ = Self.execRaw(db, "ROLLBACK;") } }
        var next = cur
        next.version = (maxVersionLocked(id: id) ?? cur.version) + 1
        next.body = SuggestedLearning.sanitizeUntrustedBody(SuggestedLearning.redactSecrets(body))
        next.status = .candidate
        next.approvedAt = nil
        next.confidence = 0
        guard retireCurrentLocked(id: id), insertLocked(next, isCurrent: true),
              Self.execRaw(db, "COMMIT;") else { return nil }
        committed = true
        return next
    }

    /// nil project = wipe everything. The db file stays; rows go.
    public func wipe(project: String?) {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return }
        if let project {
            if let s = Self.prepare(db, "DELETE FROM episodes WHERE project=?") {
                Self.bindText(s, 1, project)
                _ = sqlite3_step(s); sqlite3_finalize(s)
            }
            if let s = Self.prepare(db, "DELETE FROM lessons WHERE project=?") {
                Self.bindText(s, 1, project)
                _ = sqlite3_step(s); sqlite3_finalize(s)
            }
        } else {
            _ = Self.execRaw(db, "DELETE FROM episodes;")
            _ = Self.execRaw(db, "DELETE FROM lessons;")
        }
        _ = Self.execRaw(db, "DELETE FROM lessons_fts;")
        for lesson in allCurrentLocked() where lesson.status == .approved {
            indexFTS(lesson)
        }
    }

    // MARK: - Public reads

    /// Hard filter: exact project, app scope, status == .approved, current version.
    /// Then FTS5 (when the query has terms) + local lexical/confidence/recency rank.
    /// Never returns another project. Never returns candidates / rejected / deleted / rolled-back.
    public func retrieve(project: String, appBundleID: String?, query: String, k: Int = 3) -> [Lesson] {
        lock.lock(); defer { lock.unlock() }
        let p = project.trimmingCharacters(in: .whitespaces)
        guard !p.isEmpty, k > 0 else { return [] }
        let qApp = appBundleID.flatMap { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
        let scope = approvedScopeLocked(project: p, appBundleID: qApp)
        guard !scope.isEmpty else { return [] }

        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            return SuggestedLearning.rank(lessons: scope, query: "", k: k).map(\.lesson)
        }

        let ftsIDs = ftsMatchIDs(query: q, allowed: Set(scope.map(\.id)))
        let pool = ftsIDs.isEmpty ? scope : scope.filter { ftsIDs.contains($0.id) }
        let ranked = SuggestedLearning.rank(lessons: pool, query: q, k: k).map(\.lesson)
        if !ranked.isEmpty { return ranked }
        // Tokenizer gap fallback: still scoped, still ranked.
        return SuggestedLearning.rank(lessons: scope, query: q, k: k).map(\.lesson)
    }

    public func currentLesson(id: String) -> Lesson? {
        lock.lock(); defer { lock.unlock() }
        return currentLocked(id: id)
    }

    public func episodes(project: String? = nil) -> [LearningEpisode] {
        lock.lock(); defer { lock.unlock() }
        return episodesLocked(project: project)
    }

    public func lessons(project: String? = nil, status: LessonStatus? = nil) -> [Lesson] {
        lock.lock(); defer { lock.unlock() }
        return allCurrentLocked(project: project, status: status)
    }

    public func episodeCount(project: String? = nil) -> Int {
        episodes(project: project).count
    }

    /// Eval may set measured (not invented) confidence after a held-out run.
    @discardableResult
    public func updateConfidence(id: String, confidence: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var cur = currentLocked(id: id) else { return false }
        cur.confidence = min(1, max(0, confidence))
        return updateCurrentLocked(cur, isCurrent: true)
    }

    /// JSON export of episodes + current lessons. `redact` additionally scrubs lesson text
    /// (episodes are already redacted at record time). Deleted rows are omitted.
    public func export(redact: Bool) -> Data {
        lock.lock(); defer { lock.unlock() }
        struct ExportFile: Codable {
            var format: String
            var schemaVersion: Int
            var exportedAt: Date
            var redacted: Bool
            var episodes: [LearningEpisode]
            var lessons: [Lesson]
        }
        let eps = episodesLocked(project: nil)
        let les = allCurrentLocked().filter { $0.status != .deleted }
        var payload = ExportFile(
            format: "solodive-learning-export",
            schemaVersion: LearningStore.schemaVersion,
            exportedAt: Date(),
            redacted: redact,
            episodes: eps,
            lessons: les
        )
        if redact {
            payload.episodes = eps.map { e in
                LearningEpisode(
                    id: e.id, runID: e.runID, project: e.project, appBundleID: e.appBundleID,
                    intentRedacted: SuggestedLearning.redactSecrets(e.intentRedacted),
                    route: e.route, outcome: e.outcome,
                    correction: e.correction.map(SuggestedLearning.redactSecrets),
                    elapsed: e.elapsed, capturedAt: e.capturedAt, schemaVersion: e.schemaVersion
                )
            }
            payload.lessons = les.map { l in
                var c = l
                c.title = SuggestedLearning.redactSecrets(c.title)
                c.body = SuggestedLearning.redactSecrets(c.body)
                return c
            }
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .prettyPrinted]
        enc.dateEncodingStrategy = .iso8601
        return (try? enc.encode(payload)) ?? Data()
    }

    // MARK: - Locked internals

    private func insertLocked(_ lesson: Lesson, isCurrent: Bool) -> Bool {
        guard let db else { return false }
        let sql = """
        INSERT INTO lessons(id, version, project, app_bundle_id, kind, title, body, evidence_run_id, status, confidence, created_at, approved_at, is_current)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
        """
        guard let stmt = Self.prepare(db, sql) else { fail("prepare insert"); return false }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, lesson.id)
        sqlite3_bind_int64(stmt, 2, Int64(lesson.version))
        Self.bindText(stmt, 3, lesson.project)
        Self.bindOptionalText(stmt, 4, lesson.appBundleID)
        Self.bindText(stmt, 5, lesson.kind.rawValue)
        Self.bindText(stmt, 6, lesson.title)
        Self.bindText(stmt, 7, lesson.body)
        Self.bindText(stmt, 8, lesson.evidenceRunID)
        Self.bindText(stmt, 9, lesson.status.rawValue)
        sqlite3_bind_double(stmt, 10, lesson.confidence)
        sqlite3_bind_double(stmt, 11, lesson.createdAt.timeIntervalSince1970)
        if let at = lesson.approvedAt {
            sqlite3_bind_double(stmt, 12, at.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(stmt, 12)
        }
        sqlite3_bind_int(stmt, 13, isCurrent ? 1 : 0)
        guard sqlite3_step(stmt) == SQLITE_DONE else { fail("step insert"); return false }
        if isCurrent && lesson.status == .approved {
            indexFTS(lesson)
        }
        return true
    }

    private func updateCurrentLocked(_ lesson: Lesson, isCurrent: Bool) -> Bool {
        updateVersionLocked(lesson, isCurrent: isCurrent, onlyCurrent: true)
    }

    private func updateVersionLocked(_ lesson: Lesson, isCurrent: Bool, onlyCurrent: Bool = false) -> Bool {
        guard let db else { return false }
        var sql = """
        UPDATE lessons SET project=?, app_bundle_id=?, kind=?, title=?, body=?, evidence_run_id=?,
          status=?, confidence=?, created_at=?, approved_at=?, is_current=?
        WHERE id=? AND version=?
        """
        if onlyCurrent {
            sql += " AND is_current=1"
        }
        guard let stmt = Self.prepare(db, sql) else { fail("prepare update"); return false }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, lesson.project)
        Self.bindOptionalText(stmt, 2, lesson.appBundleID)
        Self.bindText(stmt, 3, lesson.kind.rawValue)
        Self.bindText(stmt, 4, lesson.title)
        Self.bindText(stmt, 5, lesson.body)
        Self.bindText(stmt, 6, lesson.evidenceRunID)
        Self.bindText(stmt, 7, lesson.status.rawValue)
        sqlite3_bind_double(stmt, 8, lesson.confidence)
        sqlite3_bind_double(stmt, 9, lesson.createdAt.timeIntervalSince1970)
        if let at = lesson.approvedAt {
            sqlite3_bind_double(stmt, 10, at.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(stmt, 10)
        }
        sqlite3_bind_int(stmt, 11, isCurrent ? 1 : 0)
        Self.bindText(stmt, 12, lesson.id)
        sqlite3_bind_int64(stmt, 13, Int64(lesson.version))
        guard sqlite3_step(stmt) == SQLITE_DONE else { fail("step update"); return false }
        dropFTS(id: lesson.id)
        if let cur = currentLocked(id: lesson.id), cur.status == .approved {
            indexFTS(cur)
        }
        return true
    }

    private func retireCurrentLocked(id: String) -> Bool {
        guard let db else { return false }
        guard let stmt = Self.prepare(db, "UPDATE lessons SET is_current=0 WHERE id=? AND is_current=1") else { return false }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, id)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func maxVersionLocked(id: String) -> Int? {
        guard let db else { return nil }
        guard let stmt = Self.prepare(db, "SELECT MAX(version) FROM lessons WHERE id=?") else { return nil }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        if sqlite3_column_type(stmt, 0) == SQLITE_NULL { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func currentLocked(id: String) -> Lesson? {
        if let cur = lessonLocked(
            where: "id=? AND is_current=1",
            bind: { Self.bindText($0, 1, id) }
        ) {
            return cur
        }
        // Deleted rows have is_current=0. Return the tombstone so callers can see status.
        return lessonLocked(
            where: "id=? ORDER BY version DESC LIMIT 1",
            bind: { Self.bindText($0, 1, id) }
        )
    }

    private func previousApprovedLocked(id: String, below version: Int) -> Lesson? {
        lessonLocked(
            where: "id=? AND version<? AND status='approved' ORDER BY version DESC LIMIT 1",
            bind: {
                Self.bindText($0, 1, id)
                sqlite3_bind_int64($0, 2, Int64(version))
            }
        )
    }

    private func lessonLocked(where clause: String, bind: (OpaquePointer?) -> Void) -> Lesson? {
        guard let db else { return nil }
        let sql = """
        SELECT id, version, project, app_bundle_id, kind, title, body, evidence_run_id, status, confidence, created_at, approved_at
        FROM lessons WHERE \(clause)
        """
        guard let stmt = Self.prepare(db, sql) else { return nil }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return lessonFrom(stmt)
    }

    private func allCurrentLocked(project: String? = nil, status: LessonStatus? = nil) -> [Lesson] {
        guard let db else { return [] }
        var sql = """
        SELECT id, version, project, app_bundle_id, kind, title, body, evidence_run_id, status, confidence, created_at, approved_at
        FROM lessons WHERE is_current=1
        """
        var binds: [String] = []
        if let project {
            sql += " AND project=?"
            binds.append(project)
        }
        if let status {
            sql += " AND status=?"
            binds.append(status.rawValue)
        }
        sql += " ORDER BY created_at DESC"
        guard let stmt = Self.prepare(db, sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        for (i, b) in binds.enumerated() { Self.bindText(stmt, Int32(i + 1), b) }
        var out: [Lesson] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let l = lessonFrom(stmt) { out.append(l) }
        }
        return out
    }

    /// Approved + current + in-scope. Project-wide (nil app) lessons match any app in the project.
    /// App-bound lessons never match a different app, and never match a nil query app.
    private func approvedScopeLocked(project: String, appBundleID: String?) -> [Lesson] {
        allCurrentLocked(project: project, status: .approved).filter { lesson in
            let lApp = lesson.appBundleID.flatMap { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
            if let lApp {
                guard let qApp = appBundleID else { return false }
                return lApp == qApp
            }
            return true
        }
    }

    private func episodesLocked(project: String?) -> [LearningEpisode] {
        guard let db else { return [] }
        let sql: String
        if project == nil {
            sql = "SELECT id, run_id, project, app_bundle_id, intent_redacted, route, outcome, correction, elapsed, captured_at, schema_version FROM episodes ORDER BY captured_at ASC"
        } else {
            sql = "SELECT id, run_id, project, app_bundle_id, intent_redacted, route, outcome, correction, elapsed, captured_at, schema_version FROM episodes WHERE project=? ORDER BY captured_at ASC"
        }
        guard let stmt = Self.prepare(db, sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        if let project { Self.bindText(stmt, 1, project) }
        var out: [LearningEpisode] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = Self.text(stmt, 0) ?? ""
            let runID = Self.text(stmt, 1) ?? ""
            let proj = Self.text(stmt, 2) ?? ""
            let app = Self.optText(stmt, 3)
            let intent = Self.text(stmt, 4) ?? ""
            let route = Self.optText(stmt, 5)
            let outcomeRaw = Self.text(stmt, 6) ?? ""
            let corr = Self.optText(stmt, 7)
            let elapsed: TimeInterval? = sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 8)
            let captured = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9))
            let schema = Int(sqlite3_column_int64(stmt, 10))
            let outcome = LearningOutcome(rawValue: outcomeRaw) ?? .uncertain
            out.append(LearningEpisode(
                id: id, runID: runID, project: proj, appBundleID: app,
                intentRedacted: intent, route: route, outcome: outcome,
                correction: corr, elapsed: elapsed, capturedAt: captured, schemaVersion: schema
            ))
        }
        return out
    }

    private func lessonFrom(_ stmt: OpaquePointer?) -> Lesson? {
        guard let id = Self.optText(stmt, 0),
              let project = Self.optText(stmt, 2),
              let kindRaw = Self.optText(stmt, 4),
              let title = Self.optText(stmt, 5),
              let body = Self.optText(stmt, 6),
              let evidence = Self.optText(stmt, 7),
              let statusRaw = Self.optText(stmt, 8)
        else { return nil }
        let version = Int(sqlite3_column_int64(stmt, 1))
        let kind = LessonKind(rawValue: kindRaw) ?? .procedure
        let status = LessonStatus(rawValue: statusRaw) ?? .candidate
        let app = Self.optText(stmt, 3)
        let conf = sqlite3_column_double(stmt, 9)
        let created = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 10))
        let approved: Date? = sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11))
        return Lesson(
            id: id, version: version, project: project, appBundleID: app,
            kind: kind, title: title, body: body, evidenceRunID: evidence,
            status: status, confidence: conf, createdAt: created, approvedAt: approved
        )
    }

    // MARK: FTS

    private func indexFTS(_ lesson: Lesson) {
        guard let db else { return }
        dropFTS(id: lesson.id)
        guard let stmt = Self.prepare(db, "INSERT INTO lessons_fts(id, version, title, body) VALUES(?,?,?,?)") else { return }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, lesson.id)
        sqlite3_bind_int64(stmt, 2, Int64(lesson.version))
        Self.bindText(stmt, 3, lesson.title)
        Self.bindText(stmt, 4, lesson.body)
        _ = sqlite3_step(stmt)
    }

    private func dropFTS(id: String) {
        guard let db else { return }
        if let stmt = Self.prepare(db, "DELETE FROM lessons_fts WHERE id=?") {
            Self.bindText(stmt, 1, id)
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    private func ftsMatchIDs(query: String, allowed: Set<String>) -> Set<String> {
        guard let db else { return [] }
        let match = SuggestedLearning.ftsQuery(query)
        guard !match.isEmpty, let stmt = Self.prepare(db, "SELECT id FROM lessons_fts WHERE lessons_fts MATCH ?") else { return [] }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, match)
        var out: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let id = Self.optText(stmt, 0), allowed.contains(id) {
                out.insert(id)
            }
        }
        return out
    }

    // MARK: sqlite helpers

    private static func prepare(_ db: OpaquePointer?, _ sql: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        return stmt
    }

    private static func bindText(_ stmt: OpaquePointer?, _ i: Int32, _ s: String) {
        sqlite3_bind_text(stmt, i, s, -1, SQLITE_TRANSIENT)
    }

    private static func bindOptionalText(_ stmt: OpaquePointer?, _ i: Int32, _ s: String?) {
        if let s { bindText(stmt, i, s) } else { sqlite3_bind_null(stmt, i) }
    }

    private static func text(_ stmt: OpaquePointer?, _ i: Int32) -> String? {
        guard sqlite3_column_type(stmt, i) != SQLITE_NULL, let c = sqlite3_column_text(stmt, i) else { return nil }
        return String(cString: c)
    }

    private static func optText(_ stmt: OpaquePointer?, _ i: Int32) -> String? {
        text(stmt, i)
    }

    private func fail(_ what: String) {
        lastErrorInternal = what
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
