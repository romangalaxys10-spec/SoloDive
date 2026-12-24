import Foundation

@main struct HistoryMemoryTests {
    static func main() throws {
        var passes = 0, fails = 0
        func check(_ ok: Bool, _ label: String) {
            if ok { passes += 1; print("PASS \(label)") }
            else { fails += 1; print("FAIL \(label)") }
        }
        func rejects(_ label: String, _ action: () throws -> Void) {
            do { try action(); check(false, label) } catch { check(true, label) }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = HistoryMemoryScope(project: "one", session: "a")!
        let b = HistoryMemoryScope(project: "one", session: "b")!
        let c = HistoryMemoryScope(project: "two", session: "a")!
        check(HistoryMemoryScope(project: "../bad", session: "x") == nil, "scope traversal rejected")
        check(a.learningProject != b.learningProject && a.learningProject != c.learningProject, "scope exact")
        let store = HistoryMemoryStore(directory: root)
        check(!FileManager.default.fileExists(atPath: root.path), "opening does not write")
        check(!store.enabled(a), "default off")
        let id = UUID()
        rejects("disabled capture") { try store.begin(id: id, scope: a, targetBundleID: "example.app") }
        try store.setEnabled(true, scope: a)
        check(store.enabled(a), "explicit opt-in")
        check(!store.enabled(b) && !store.enabled(c), "opt-in exact scope")
        try store.begin(id: id, scope: a, targetBundleID: "example.app")
        try store.begin(id: id, scope: a, targetBundleID: "wrong.app")
        check(store.records(scope: a).count == 1, "duplicate begin deduped")
        check(store.records(scope: a).first?.targetBundleID == "example.app", "target immutable")
        check(store.records(scope: b).isEmpty && store.records(scope: c).isEmpty, "scope records isolated")
        rejects("active redo blocked") { _ = try store.draft(id: id, scope: a, mode: .redo) }
        try store.finish(id: id, scope: a, status: .completed)
        try store.finish(id: id, scope: a, status: .failed)
        check(store.records(scope: a).first?.status == .completed, "late duplicate terminal ignored")
        try store.edit(id: id, scope: a, title: "Garden", result: "reviewed result")
        check(store.records(scope: a, query: "garden").count == 1, "search")
        check(store.records(scope: a, status: .failed).isEmpty, "status filter")
        rejects("wrong-scope edit") { try store.edit(id: id, scope: b, title: "wrong", result: "wrong") }
        rejects("credential note") { try store.edit(id: id, scope: a, title: "token: synthetic-secret", result: "other") }
        let draft = try store.draft(id: id, scope: a, mode: .continuing)
        check(draft.preview.contains("No task has started."), "review-only draft")
        check(draft.preview.contains("reference only"), "prior note data")
        check(draft.target == "example.app", "original target shown")
        let restarted = HistoryMemoryStore(directory: root)
        check(restarted.enabled(a) && restarted.records(scope: a).count == 1, "persistence")
        let f = UUID()
        try restarted.begin(id: f, scope: a, targetBundleID: "example.app")
        try restarted.reconcileInterrupted(scope: a)
        check(restarted.records(scope: a, status: .uncertain).count == 1, "interrupted uncertain")
        rejects("uncertain redo blocked") { _ = try restarted.draft(id: f, scope: a, mode: .redo) }
        let data = try restarted.export(scope: b)
        check(try JSONDecoder().decode([HistoryRecord].self, from: data).isEmpty, "scope export")
        try restarted.delete(id: id, scope: b)
        check(restarted.records(scope: a).count == 2, "wrong-scope delete no effect")
        try restarted.delete(id: id, scope: a)
        check(restarted.records(scope: a).count == 1, "deletion")
        try restarted.setRetention(days: 7, now: Date().addingTimeInterval(8*86400))
        check(restarted.records(scope: a).isEmpty, "retention purge")
        try restarted.setEnabled(false, scope: a)
        check(!restarted.enabled(a), "disable capture")
        let corrupt = root.appendingPathComponent("history.json")
        try Data("bad data".utf8).write(to: corrupt)
        let invalid = HistoryMemoryStore(directory: root)
        check(invalid.loadError != nil, "malformed fail closed")
        rejects("cannot overwrite malformed") { try invalid.setEnabled(true, scope: a) }
        print("PASS=\(passes) FAIL=\(fails)")
        exit(fails == 0 ? 0 : 1)
    }
}
