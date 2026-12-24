import AppKit
import Foundation

/// Synthetic fixtures only. The production insert transaction is exercised
/// through its actual transport boundary; no AX calls, Discord, clipboard,
/// network, global keys, app launch or permission prompt.
@main
enum DiscordInsertTests {
    typealias Snap = DiscordInsert.Snapshot<String>
    typealias Origin = DiscordInsert.Origin<String>
    typealias Bound = DiscordInsert.BoundDraft<String>
    typealias Outcome = DiscordInsert.Outcome

    final class Fixture: DiscordInsert.Transport {
        typealias Handle = String
        var reads: [Snap?]
        var writes: [(String, Snap)] = []
        var observeCount = 0
        var allowWrite = true
        init(_ reads: [Snap?]) { self.reads = reads }
        func observe() -> Snap? {
            observeCount += 1
            return reads.isEmpty ? nil : reads.removeFirst()
        }
        func write(_ draft: String, expected: Snap) -> Bool {
            writes.append((draft, expected))
            return allowWrite
        }
    }

    static let time = Date(timeIntervalSince1970: 1000)
    static let run = "test-run-A"
    static let token = UUID()
    static let draft = "Review this.\nNo auto-send."

    static func snapshot(
        bundle: String = "com.hnc.Discord", pid: pid_t = 101,
        launchedAt: Date = time,
        bundlePath: String = "/Applications/Discord.app",
        executablePath: String = "/Applications/Discord.app/Contents/MacOS/Discord",
        guild: String = "111111111111111111",
        channel: String = "222222222222222222", account: String = "333333333333333333",
        title: String = "#general | duplicated label", window: String = "window-A",
        doc: String = "document-A", accountProof: String = "account-proof-A",
        composer: String = "composer-A", value: String = "", focused: Bool = true
    ) -> Snap {
        Snap(identity: DiscordInsert.Identity(bundleID: bundle, pid: pid,
                launchedAt: launchedAt, bundlePath: bundlePath, executablePath: executablePath,
                route: DiscordInsert.Route(guild: guild, channel: channel),
                accountID: account, windowTitle: title),
             window: window, document: doc, accountProof: accountProof,
             composer: composer, value: value, composerFocused: focused)
    }

    static func main() {
        var passes = 0
        var failures = [String]()
        func check(_ name: String, _ cond: Bool) {
            if cond { passes += 1; print("PASS \(name)") }
            else { failures.append(name); print("FAIL \(name)") }
        }

        for good in [
            "https://discord.com/channels/111111111111111111/222222222222222222",
            "https://discord.com/channels/@me/222222222222222222"
        ] {
            check("route-valid-\(good)", DiscordInsert.Route.parse(URL(string: good)!) != nil)
        }
        let badRoutes = [
            "https://discord.com/channels/111111111111111111",
            "https://discord.com/channels/111111111111111111/222222222222222222/333333333333333333",
            "https://discord.com/channels/@me/222222222222222222?x=1",
            "https://discord.com/channels/@me/222222222222222222#reply",
            "https://discord.com/channels/%40me/222222222222222222",
            "https://discord.com/channels/@me/022222222222222222",
            "https://discord.com/channels/@me/99999999999999999999",
            "http://discord.com/channels/@me/222222222222222222",
            "https://discord.com.evil.test/channels/@me/222222222222222222",
            "https://discord.com@evil.test/channels/@me/222222222222222222",
            "https://user@discord.com/channels/@me/222222222222222222",
            "https://discord.com:443/channels/@me/222222222222222222",
            "https://discord.com/channels/@me/other",
            "https://discord.com/channels/@me/222222222222222222/"
        ]
        for (i, r) in badRoutes.enumerated() {
            check("route-invalid-\(i)", DiscordInsert.Route.parse(URL(string: r)!) == nil)
        }
        check("account-canonical",
              DiscordInsert.accountID(fromProfileURL: URL(string: "https://discord.com/users/333333333333333333")!) == "333333333333333333")
        check("account-not-channel", DiscordInsert.accountID(fromProfileURL: URL(string: "https://discord.com/channels/@me/333333333333333333")!) == nil)
        check("account-spoof-origin", DiscordInsert.accountID(fromProfileURL: URL(string: "https://evil.test/users/333333333333333333")!) == nil)
        check("bundle-exact", DiscordInsert.isDiscordBundle("com.hnc.Discord"))
        check("bundle-other-release", DiscordInsert.isDiscordBundle("com.hnc.DiscordCanary"))
        check("bundle-fake", !DiscordInsert.isDiscordBundle("com.fake.discord"))

        // Actual selector over normalized synthetic AX topology. These are
        // not fabricated observations of the installed Discord application.
        typealias E = DiscordInsert.Evidence<String>
        let root = E(handle: "win", ancestors: [], role: "AXWindow", subrole: "AXStandardWindow")
        let doc = E(handle: "doc", ancestors: ["win"], role: "AXWebArea",
                    url: URL(string: "https://discord.com/channels/@me/222222222222222222")!)
        let area = E(handle: "area", ancestors: ["win", "doc"], role: "AXToolbar", labels: ["User area"])
        let proof = E(handle: "proof", ancestors: ["win", "doc", "area"], role: "AXLink", labels: ["Current account"],
                      url: URL(string: "https://discord.com/users/333333333333333333")!)
        let composer = E(handle: "field", ancestors: ["win", "doc"], role: "AXTextArea",
                         labels: ["Message @Someone"], valueWritable: true)
        let tree = [root, doc, area, proof, composer]
        func select(_ nodes: [E] = tree, complete: Bool = true) -> DiscordInsert.Selection<String>? {
            DiscordInsert.selectEvidence(nodes, complete: complete)
        }
        let chosen = select()
        check("native-selector-exact-scope", chosen?.document == "doc" && chosen?.accountProof == "proof"
              && chosen?.composer == "field" && chosen?.route.channel == "222222222222222222"
              && chosen?.accountID == "333333333333333333")
        check("native-selector-incomplete-read", select(complete: false) == nil)
        check("native-selector-no-account-area", select([root, doc, composer]) == nil)
        check("native-selector-no-account-proof", select([root, doc, area, composer]) == nil)
        check("native-selector-no-composer", select([root, doc, area, proof]) == nil)
        check("native-selector-duplicate-element", select(tree + [composer]) == nil)
        let fakeLink = E(handle: "message-link", ancestors: ["win", "doc"], role: "AXLink", labels: ["Current account"],
                         url: URL(string: "https://discord.com/users/444444444444444444")!)
        check("native-selector-chat-link-not-account-proof", select([root, doc, area, fakeLink, composer]) == nil)
        check("native-selector-ignore-unrelated-chat-profile", select(tree + [fakeLink])?.accountID == "333333333333333333")
        let extraProof = E(handle: "proof2", ancestors: ["win", "doc", "area"], role: "AXLink", labels: ["Your profile"])
        check("native-selector-ambiguous-account-even-invalid-second", select(tree + [extraProof]) == nil)
        let spoofProfile = E(handle: "proof", ancestors: ["win", "doc", "area"], role: "AXLink", labels: ["Current account"],
                             url: URL(string: "https://evil.test/users/333333333333333333")!)
        check("native-selector-noncanonical-account-url", select([root, doc, area, spoofProfile, composer]) == nil)
        let area2 = E(handle: "area2", ancestors: ["win", "doc"], role: "AXToolbar", labels: ["User area"])
        check("native-selector-ambiguous-account-area", select(tree + [area2]) == nil)
        let wrongDoc = E(handle: "doc", ancestors: ["win"], role: "AXWebArea",
                         url: URL(string: "https://evil.test/channels/@me/222222222222222222")!)
        check("native-selector-wrong-document-origin", select([root, wrongDoc, area, proof, composer]) == nil)
        let unknownDoc = E(handle: "doc", ancestors: ["win"], role: "AXWebArea")
        check("native-selector-no-document-route", select([root, unknownDoc, area, proof, composer]) == nil)
        let secondDoc = E(handle: "doc2", ancestors: ["win"], role: "AXWebArea", url: doc.url)
        check("native-selector-ambiguous-document", select(tree + [secondDoc]) == nil)
        let outsideField = E(handle: "outside", ancestors: ["win"], role: "AXTextArea", labels: ["Message"], valueWritable: true)
        check("native-selector-composer-outside-document", select([root, doc, area, proof, outsideField]) == nil)
        let unknownField = E(handle: "field2", ancestors: ["win", "doc"], role: "AXTextArea", labels: ["Message"])
        check("native-selector-ambiguous-composer-even-unknown", select(tree + [unknownField]) == nil)
        check("native-selector-field-writeability-unknown", select([root, doc, area, proof, unknownField]) == nil)
        let search = E(handle: "search", ancestors: ["win", "doc"], role: "AXTextArea",
                       subrole: "AXSearchField", labels: ["Message"], valueWritable: true)
        check("native-selector-search-not-composer", select([root, doc, area, proof, search]) == nil)
        let password = E(handle: "password", ancestors: ["win", "doc"], role: "AXTextArea",
                         subrole: "AXSecureText", labels: ["Message"], valueWritable: true)
        check("native-selector-secure-not-composer", select([root, doc, area, proof, password]) == nil)
        let labelOnly = E(handle: "label", ancestors: ["win", "doc"], role: "AXStaticText", labels: ["Message"], valueWritable: true)
        check("native-selector-static-not-composer", select([root, doc, area, proof, labelOnly]) == nil)
        let modal = E(handle: "modal", ancestors: ["win", "doc"], role: "AXGroup", subrole: "AXDialog")
        check("native-selector-modal-subrole", select(tree + [modal]) == nil)
        let modalUnknown = E(handle: "modal-unknown", ancestors: ["win", "doc"], role: "AXGroup", nonModal: nil)
        check("native-selector-modal-status-unknown", select(tree + [modalUnknown]) == nil)
        let modalTrue = E(handle: "modal-true", ancestors: ["win", "doc"], role: "AXGroup", nonModal: false)
        check("native-selector-modal-flag", select(tree + [modalTrue]) == nil)
        let invalidPath = E(handle: "path", ancestors: ["win", "absent-parent"], role: "AXGroup")
        check("native-selector-incomplete-ancestry", select(tree + [invalidPath]) == nil)

        let a = snapshot()
        let origin = DiscordInsert.capture(runID: run, at: time, from: Fixture([a]))!
        check("origin-exact", origin.snapshot == a && origin.runID == run)
        check("origin-nil", DiscordInsert.capture(runID: run, at: time, from: Fixture([nil])) == nil)
        check("origin-wrong-app", DiscordInsert.capture(runID: run, at: time, from: Fixture([snapshot(bundle: "com.apple.Safari")])) == nil)
        check("origin-account-unknown", DiscordInsert.capture(runID: run, at: time, from: Fixture([snapshot(account: "")])) == nil)
        check("origin-route-unknown", DiscordInsert.capture(runID: run, at: time, from: Fixture([snapshot(channel: "")])) == nil)
        check("origin-window-unknown", DiscordInsert.capture(runID: run, at: time, from: Fixture([snapshot(title: "")])) == nil)
        check("origin-empty-run", DiscordInsert.capture(runID: "", at: time, from: Fixture([a])) == nil)

        func bind(_ o: Origin? = origin, current: Snap? = a, runID: String = run,
                  active: String = run, text: String = draft,
                  terminal: Bool = true, now: Date = time) -> Bound? {
            DiscordInsert.bind(origin: o, current: current, runID: runID, activeRunID: active,
                               cardToken: token, draft: text, verifiedTerminal: terminal, now: now)
        }
        let bound = bind()!
        check("bound-original", bound.draft == draft && bound.origin.snapshot == a)
        check("bound-no-origin", bind(nil) == nil)
        check("bound-terminal-unknown-target", bind(current: nil) == nil)
        check("bound-terminal-switched-channel", bind(current: snapshot(channel: "444444444444444444")) == nil)
        check("bound-terminal-switched-account", bind(current: snapshot(account: "444444444444444444")) == nil)
        check("bound-stale-run", bind(runID: "old") == nil)
        check("bound-no-active-run", bind(active: "") == nil)
        check("bound-reopen-preflight-screen-no-terminal", bind(terminal: false) == nil)
        check("bound-empty", bind(text: " \n") == nil)
        check("bound-clock-before-origin", bind(now: time.addingTimeInterval(-1)) == nil)
        check("bound-expires", bind(now: time.addingTimeInterval(601)) == nil)
        check("bound-fresh-at-ttl", bind(now: time.addingTimeInterval(600)) != nil)

        func doInsert(_ fixture: Fixture, active: String = run,
                      card: UUID = token, now: Date = time) -> Outcome {
            DiscordInsert.insert(bound: bound, activeRunID: active, cardToken: card,
                                 now: now, using: fixture)
        }
        func refuses(_ name: String, _ reads: [Snap?], _ expected: Outcome) {
            let f = Fixture(reads)
            check(name, doInsert(f) == expected && f.writes.isEmpty)
        }

        let stale = Fixture([a])
        check("stale-card-refuses-before-observe",
              doInsert(stale, card: UUID()) == .staleTarget && stale.observeCount == 0 && stale.writes.isEmpty)
        let abandoned = Fixture([a])
        check("abandoned-refuses-before-observe",
              doInsert(abandoned, active: "") == .staleTarget && abandoned.observeCount == 0)
        let expired = Fixture([a])
        check("expired-refuses-before-observe",
              doInsert(expired, now: time.addingTimeInterval(601)) == .staleTarget && expired.observeCount == 0)

        // Same title, different route is stale. Labels cannot authorize.
        let b = snapshot(channel: "444444444444444444")
        refuses("A-to-B-after-completion-zero-writes", [b], .staleTarget)
        refuses("A-to-B-between-observations-zero-writes", [a, b], .staleTarget)
        refuses("same-title-other-guild-zero-writes", [snapshot(guild: "444444444444444444")], .staleTarget)
        refuses("same-dm-route-other-account-zero-writes", [snapshot(account: "444444444444444444")], .staleTarget)
        refuses("account-switch-between-observations", [a, snapshot(account: "444444444444444444")], .staleTarget)
        refuses("unknown-account-zero-writes", [snapshot(account: "")], .staleTarget)
        refuses("account-control-replaced-zero-writes", [snapshot(accountProof: "other-proof")], .staleTarget)
        refuses("wrong-app-zero-writes", [snapshot(bundle: "com.apple.Safari")], .staleTarget)
        refuses("new-pid-zero-writes", [snapshot(pid: 202)], .staleTarget)
        refuses("bundle-path-changed-zero-writes", [snapshot(bundlePath: "/Other/Discord.app")], .staleTarget)
        refuses("executable-path-changed-zero-writes", [snapshot(executablePath: "/Other/Discord")], .staleTarget)
        refuses("pid-reused-after-relaunch-zero-writes", [snapshot(launchedAt: time.addingTimeInterval(1))], .staleTarget)
        refuses("focused-window-changed-zero-writes", [snapshot(window: "window-B")], .staleTarget)
        refuses("document-replaced-zero-writes", [snapshot(doc: "document-B")], .staleTarget)
        refuses("composer-replaced-zero-writes", [snapshot(composer: "composer-B")], .staleTarget)
        refuses("unknown-modal-missing-route-ambiguous-zero-writes", [nil], .staleTarget)
        refuses("modal-between-observations-zero-writes", [a, nil], .staleTarget)
        refuses("not-focused-zero-writes", [snapshot(focused: false)], .noUniqueField)
        refuses("focus-lost-between-reads-zero-writes", [a, snapshot(focused: false)], .noUniqueField)
        refuses("existing-unrelated-draft", [snapshot(value: "user typed")], .existingDraftPreserved)
        refuses("existing-whitespace-draft-preserved", [snapshot(value: " ")], .existingDraftPreserved)
        refuses("existing-draft-appears-between-reads", [a, snapshot(value: "user typed")], .existingDraftPreserved)
        refuses("already-identical-no-write", [snapshot(value: draft)], .alreadyPresent)
        refuses("already-identical-appears-between-reads", [a, snapshot(value: draft)], .alreadyPresent)
        refuses("same-trimmed-but-different-preserve", [snapshot(value: " " + draft)], .existingDraftPreserved)

        let success = Fixture([a, a, snapshot(value: draft)])
        check("one-value-write-readback-exact",
              doInsert(success) == .inserted && success.writes.count == 1
                && success.writes.first?.0 == draft && success.writes.first?.1 == a
                && success.observeCount == 3)
        let failure = Fixture([a, a])
        failure.allowWrite = false
        check("failed-write-not-retried", doInsert(failure) == .axFailed("set-unconfirmed") && failure.writes.count == 1)
        let noReadBack = Fixture([a, a, nil])
        check("missing-readback-unconfirmed-not-retried", doInsert(noReadBack) == .axFailed("readback-unconfirmed")
            && noReadBack.writes.count == 1)
        let changed = Fixture([a, a, snapshot(channel: "444444444444444444", value: draft)])
        check("post-set-channel-change-unconfirmed", doInsert(changed) == .axFailed("readback-unconfirmed")
            && changed.writes.count == 1)
        let altered = Fixture([a, a, snapshot(value: "altered")])
        check("post-set-altered-value-unconfirmed", doInsert(altered) == .axFailed("readback-unconfirmed")
            && altered.writes.count == 1)
        let unfocused = Fixture([a, a, snapshot(value: draft, focused: false)])
        check("post-set-focus-loss-unconfirmed", doInsert(unfocused) == .axFailed("readback-unconfirmed")
            && unfocused.writes.count == 1)

        #if DISCORD_CARD_TEST
        // Actual rendering/action path, no window or application run.
        SurfaceAnnouncer.isEnabled = false
        _ = NSApplication.shared
        var vm = CompletionVM.initial(held: false)
        reducePresentation(&vm, .startRun(id: run, prompt: "Draft a reply"))
        reducePresentation(&vm, .terminal(id: run, title: "Finished", summary: draft))
        let card = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 380, height: 220))
        var copies = 0
        var inserts = 0
        card.onCopy = { copies += 1 }
        card.apply(vm)
        func buttons() -> [NSButton] {
            (card.buttonRow.arrangedSubviews + card.overflowRow.arrangedSubviews).compactMap { $0 as? NSButton }
        }
        check("card-no-proof-copy-only", buttons().contains { $0.title == "Copy" }
              && !buttons().contains { $0.title == "Insert into Discord" })
        card.onInsertDiscord = { inserts += 1 }
        card.apply(vm)
        card.layoutSubtreeIfNeeded()
        let copy = buttons().first { $0.title == "Copy" }
        let insert = buttons().first { $0.title == "Insert into Discord" }
        check("card-separate-copy-insert", copy != nil && insert != nil)
        if let copy { _ = copy.sendAction(copy.action, to: copy.target) }
        check("card-copy-never-inserts", copies == 1 && inserts == 0)
        if let insert { _ = insert.sendAction(insert.action, to: insert.target) }
        check("card-insert-never-copies", copies == 1 && inserts == 1)
        // Force narrow/long-reader actions to icon-only: action identity and
        // accessibility label must still survive the visual compression.
        let narrow = CompletionCardView(frame: NSRect(x: 0, y: 0, width: 280, height: 240))
        narrow.onCopy = { copies += 1 }
        narrow.onInsertDiscord = { inserts += 1 }
        var long = vm
        long.summary = String(repeating: "Long draft ", count: 100)
        narrow.apply(long)
        narrow.layout()
        let narrowButtons = (narrow.buttonRow.arrangedSubviews + narrow.overflowRow.arrangedSubviews).compactMap { $0 as? NSButton }
        let narrowInsert = narrowButtons.first { $0.identifier?.rawValue == "Insert into Discord" }
        let narrowCopy = narrowButtons.first { $0.identifier?.rawValue == "Copy" }
        check("narrow-insert-explicit-identity-and-label", narrowInsert?.title == "Insert into Discord"
              && narrowInsert?.accessibilityLabel() == "Insert into Discord")
        if let narrowInsert { _ = narrowInsert.sendAction(narrowInsert.action, to: narrowInsert.target) }
        if let narrowCopy { _ = narrowCopy.sendAction(narrowCopy.action, to: narrowCopy.target) }
        check("narrow-icon-actions-kept-separate", copies == 2 && inserts == 2)
        card.setDiscordInsertStatus("Discord target no longer verified — use Copy")
        card.onInsertDiscord = nil
        card.apply(vm)
        check("card-uncertain-insert-removed-copy-remains", buttons().contains { $0.title == "Copy" }
              && !buttons().contains { $0.title == "Insert into Discord" })
        check("card-honest-status-survives-passive-apply",
              card.titleLabel.stringValue == "Discord target no longer verified — use Copy")
        #endif

        print("PASS=\(passes) FAIL=\(failures.count)")
        if !failures.isEmpty { print("FAILED: \(failures.joined(separator: ", "))") }
        exit(failures.isEmpty ? 0 : 1)
    }
}
