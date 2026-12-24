import Foundation

/// A scoped review interface. Candidate editing resets approval and confidence.
/// No live task execution or lesson injection exists in this component.
/// Only exact candidate-specific evaluated versions can be explicitly approved
/// for local retrieval preview, never automatically inserted into a task.
final class ScopedLearningReview {
    let scope: HistoryMemoryScope
    private let store: LearningStore
    init(store: LearningStore, scope: HistoryMemoryScope) {
        self.store = store
        self.scope = scope
    }

    var lessons: [Lesson] { store.lessons(project: scope.learningProject) }
    var episodes: [LearningEpisode] { store.episodes(project: scope.learningProject) }

    /// Explicit correction; caller supplies a real completed/failed history record
    /// and a person-reviewed correction (never raw assistant output).
    func suggest(record: HistoryRecord, correction: String) throws -> Lesson {
        guard record.scope == scope,
              record.status == .completed || record.status == .failed else {
            throw HistoryMemoryError.unresolved
        }
        let correction = SuggestedLearning.boundedUTF8(correction, maxBytes: 2000)
        guard !correction.isEmpty, !HistoryMemoryStore.hasSensitivePattern(correction),
              !SuggestedLearning.isInstructionInjection(correction) else {
            throw HistoryMemoryError.unsafeContent
        }
        let outcome: LearningOutcome = record.status == .completed ? .completed : .failed
        let ep = LearningEpisode(runID: record.id.uuidString, project: scope.learningProject,
            appBundleID: record.targetBundleID, intentRedacted: record.title,
            outcome: outcome, correction: correction)
        guard let candidate = SuggestedLearning.candidateFromEpisode(ep) else {
            throw HistoryMemoryError.invalid
        }
        guard store.usesFile, store.isOpen else { throw HistoryMemoryError.unavailable }
        store.record(episode: ep)
        let saved = store.propose(lesson: candidate)
        guard store.currentLesson(id: saved.id) != nil else { throw HistoryMemoryError.unavailable }
        return saved
    }
    func revise(id: String, body: String) throws {
        guard !HistoryMemoryStore.hasSensitivePattern(body), !SuggestedLearning.isInstructionInjection(body)
        else { throw HistoryMemoryError.unsafeContent }
        guard store.reviseCandidate(id: id, project: scope.learningProject, body: body) != nil
        else { throw HistoryMemoryError.missing }
    }
    func evaluate(id:String) throws -> CandidateEvalReport {
        guard let l=lessons.first(where:{$0.id==id}) else { throw CandidateReviewError.missing }
        guard l.status == .candidate else { throw CandidateReviewError.notCandidate }
        return LearningCandidateEval.evaluate(l,episodes:episodes)
    }

    @discardableResult
    func promote(id:String,report:CandidateEvalReport,userConfirmed:Bool) throws -> Lesson {
        guard userConfirmed else { throw CandidateReviewError.confirmation }
        guard let l=lessons.first(where:{$0.id==id}), l.status == .candidate else { throw CandidateReviewError.notCandidate }
        guard l.id == report.candidateID,l.version == report.version,
              report.digest == LearningCandidateEval.digest(l) else { throw CandidateReviewError.stale }
        return try store.approveReviewed(expected:l,report:report,userConfirmed:true)
    }

    func proof(id:String) -> CandidateEvalReport? { store.reviewedProof(id:id,project:scope.learningProject) }

    struct Preview: Equatable {
        let id:String
        let version:Int
        let title:String
        let recommendation:String
        let correct:Int
        let total:Int
    }

    /// Deliberate local view, exact scope + app and positive lexical relevance.
    /// No raw correction body or prior model text enters the preview. No execution
    /// or prompt augmentation. Verified proof must match the retrieved version.
    func preview(appBundleID:String,query:String) -> [Preview] {
        let app=appBundleID.trimmingCharacters(in:.whitespacesAndNewlines)
        let q=query.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !app.isEmpty, !q.isEmpty, !HistoryMemoryStore.hasSensitivePattern(q),
              !SuggestedLearning.isInstructionInjection(q) else { return [] }
        let items=store.retrieve(project:scope.learningProject,appBundleID:app,query:q,k:10)
        return Array(items.compactMap { l -> Preview? in
            guard l.project==scope.learningProject,l.appBundleID==app,l.status == .approved,
                  let proof=proof(id:l.id),proof.version==l.version, proof.digest==LearningCandidateEval.digest(l),
                  let rule=proof.rule,
                  SuggestedLearning.lexicalScore(query:q,title:l.title,body:rule.recommendation)>0
            else { return nil }
            return Preview(id:l.id,version:l.version,title:l.title,recommendation:rule.recommendation,
                correct:proof.afterCorrect,total:proof.rows.count)
        }.prefix(3))
    }

    func reject(id: String) throws {
        guard lessons.contains(where: { $0.id == id }) else { throw HistoryMemoryError.missing }
        store.reject(id: id)
    }
    func rollback(id: String) throws {
        guard lessons.contains(where: { $0.id == id }) else { throw HistoryMemoryError.missing }
        try store.rollbackReviewed(id:id,project:scope.learningProject)
    }
    func delete(id: String) throws {
        guard store.purgeLesson(id: id, project: scope.learningProject) else { throw HistoryMemoryError.missing }
    }
    func clear() { store.wipe(project: scope.learningProject) }

    /// Scoped, data-only export. Never automatically exported or copied.
    func export() throws -> Data {
        struct Export: Codable {
            let scope: HistoryMemoryScope
            let episodes: [LearningEpisode]
            let lessons: [Lesson]
        }
        // Existing store already sanitizes textual content before persistence.
        let payload = Export(scope: scope, episodes: episodes, lessons: lessons)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(payload)
    }
}
