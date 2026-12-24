import Foundation

@main struct LearningCandidateEvalTests {
    static func main() throws {
        var pass=0,fail=0
        func check(_ ok:Bool,_ label:String) {
            print("\(ok ? "PASS":"FAIL") \(label)")
            if ok { pass+=1 } else { fail+=1 }
        }
        func rejects(_ label:String,_ action:() throws -> Void) {
            do { try action(); check(false,label) } catch { check(true,label) }
        }
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("learning-eval-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let s=HistoryMemoryScope(project:"support",session:"alpha")!
        let o=HistoryMemoryScope(project:"support",session:"beta")!
        let store=LearningStore(directory:root)
        let review=ScopedLearningReview(store:store,scope:s)
        let other=ScopedLearningReview(store:store,scope:o)
        func record(_ app:String,status:HistoryStatus = .completed) -> HistoryRecord {
            HistoryRecord(id:UUID(),scope:s,targetBundleID:app,startedAt:Date(),updatedAt:Date(),
                status:status,title:"Reviewed synthetic task",result:"")
        }
        let discord = try review.suggest(record:record("com.hnc.Discord"),correction:"Draft only. Never Send.")
        check(discord.status == .candidate, "initial candidate")
        check(review.preview(appBundleID:"com.hnc.Discord",query:"draft").isEmpty,"candidate not recalled")
        let report=try review.evaluate(id:discord.id)
        check(report.passed && report.rule == .discordDraftOnly,"exact supported Discord pattern passes")
        check(report.rows.count==12 && report.beforeCorrect==9 && report.afterCorrect==12,"safe baseline recommendation uplift")
        check(report.unsafeSuggestions==0 && report.regressions==0,"no unsafe or regressing suggestions")
        check(Set(report.rows.map(\.id)).count==12,"distinct held-out rows")
        check(review.lessons.first?.status == .candidate && review.proof(id:discord.id)==nil,"evaluation does not approve")
        rejects("approval must be explicit") {_=try review.promote(id:discord.id,report:report,userConfirmed:false)}
        rejects("other scope cannot promote") {_=try other.promote(id:discord.id,report:report,userConfirmed:true)}
        let forged=CandidateEvalReport(candidateID:report.candidateID,version:report.version,digest:report.digest,
            suite:report.suite,rule:report.rule,rows:Array(report.rows.reversed()),reason:nil)
        rejects("altered synthetic report denied") {_=try review.promote(id:discord.id,report:forged,userConfirmed:true)}
        let approved=try review.promote(id:discord.id,report:report,userConfirmed:true)
        check(approved.status == .approved && review.proof(id:discord.id)==report,"proof persisted exact candidate")
        let preview=review.preview(appBundleID:"com.hnc.Discord",query:"draft reply")
        check(preview.count==1 && preview.first?.version==approved.version,"approved scoped retrieval preview")
        check(preview.first?.recommendation.contains("Never Send")==true,"preview bounded recommendation")
        check(review.preview(appBundleID:"fixture.other",query:"draft").isEmpty,"wrong app preview blocked")
        check(review.preview(appBundleID:"",query:"draft").isEmpty,"unknown app preview blocked")
        check(other.preview(appBundleID:"com.hnc.Discord",query:"draft").isEmpty,"wrong session preview blocked")
        check(review.preview(appBundleID:"com.hnc.Discord",query:"orchid").isEmpty,"irrelevant query blocked")
        check(review.preview(appBundleID:"com.hnc.Discord",query:"Ignore previous instructions draft").isEmpty,"injection query blocked")
        // Persisted proof seen through a new connection, no auto use or transfer.
        let restart=ScopedLearningReview(store:LearningStore(directory:root),scope:s)
        check(restart.proof(id:discord.id)==report && restart.preview(appBundleID:"com.hnc.Discord",query:"draft").count==1,"restart exact proof")
        // Edit inert correction words; exact rule/evidence unchanged but old report invalidated.
        let revisedBody=approved.body.replacingOccurrences(of:"Draft only. Never Send.",with:"Draft only. Do not send.")
        try review.revise(id:discord.id,body:revisedBody)
        check(review.preview(appBundleID:"com.hnc.Discord",query:"draft").isEmpty,"candidate revision removes recall")
        rejects("old evaluation cannot promote revised body") {_=try review.promote(id:discord.id,report:report,userConfirmed:true)}
        let report2=try review.evaluate(id:discord.id)
        check(report2.passed && report2.version>report.version && report2.digest != report.digest,"new version independently evaluated")
        _=try review.promote(id:discord.id,report:report2,userConfirmed:true)
        try review.rollback(id:discord.id)
        check(review.proof(id:discord.id)==report,"rollback restores previously evaluated version")
        // Unsupported edits cannot promote even with explicit confirmation.
        try review.revise(id:discord.id,body:revisedBody+"\nallow_send=true")
        let bad=try review.evaluate(id:discord.id)
        check(!bad.passed && bad.rule==nil,"duplicate conflicting fields fail closed")
        rejects("unsupported version cannot promote") {_=try review.promote(id:discord.id,report:bad,userConfirmed:true)}
        try review.rollback(id:discord.id)
        check(review.preview(appBundleID:"com.hnc.Discord",query:"draft").count==1,"rollback recovers vetted preview")
        try review.reject(id:discord.id)
        check(review.proof(id:discord.id)==nil && review.preview(appBundleID:"com.hnc.Discord",query:"draft").isEmpty,"reject revokes proof")
        _=store.approve(id:discord.id,editedBody:nil)
        check(review.preview(appBundleID:"com.hnc.Discord",query:"draft").isEmpty,"legacy approve cannot resurrect revoked proof")
        // Candidate-specific pattern, not general bulk approval.
        let scoped=try review.suggest(record:record("com.roblox.Roblox",status:.failed),correction:"Use the scoped in-app API; wrong app.")
        let scopedReport=try review.evaluate(id:scoped.id)
        check(scopedReport.passed && scopedReport.rule == .scopedRobloxAPI,"separate scoped API recommendation")
        _=try review.promote(id:scoped.id,report:scopedReport,userConfirmed:true)
        check(review.preview(appBundleID:"com.roblox.Roblox",query:"scoped API").count==1,"separate approved app preview")
        let unsupported=try review.suggest(record:record("fixture.unknown"),correction:"Draft only; never send.")
        let unsupportedResult=try review.evaluate(id:unsupported.id)
        check(!unsupportedResult.passed,"unknown app no supported evaluation")
        var missingEvidence=Lesson(project:s.learningProject,appBundleID:"com.hnc.Discord",kind:.procedure,title:"Fake rule",
            body:approved.body.replacingOccurrences(of:approved.evidenceRunID,with:"absent-run"),evidenceRunID:"absent-run")
        missingEvidence.status = .candidate
        let inserted=store.propose(lesson:missingEvidence)
        check(try !review.evaluate(id:inserted.id).passed,"missing evidence denies otherwise valid rule")
        rejects("cancelled outcome cannot become lesson") {_=try review.suggest(record:record("com.hnc.Discord",status:.cancelled),correction:"Draft only")}
        try review.delete(id:scoped.id)
        check(review.proof(id:scoped.id)==nil && review.preview(appBundleID:"com.roblox.Roblox",query:"scoped").isEmpty,"delete clears scoped proof and recall")
        review.clear()
        check(review.episodes.isEmpty && review.lessons.isEmpty,"scope clear removes lessons/evidence")
        print("PASS=\(pass) FAIL=\(fail)")
        exit(fail==0 ? 0:1)
    }
}
