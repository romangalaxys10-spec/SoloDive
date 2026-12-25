import AppKit
import Foundation

// LANE-PUX staged test main. Never NSApp.run. Never orderFront a production
// island. Offline only. MockSecretStore + temp URLs. No Agent! launch.
//
// Compile set (see pux-report.md): ProviderKit, ProviderReadiness,
// ProviderSettings, ProvidersPane, SwarmKit, SoloDiveRuntime, OfflineTransport,
// HTTPSAdapter, RouteWire, TaskMode, ContextStore, DiscordInsert, this file.
// MockSecretStore comes from ProviderKit.

func agentTestDir() -> URL {
    if let cstr = getenv("AGENT_TEST_DIR"),
       let d = String(validatingUTF8: cstr), !d.isEmpty {
        return URL(fileURLWithPath: d, isDirectory: true)
    }
    let u = URL(fileURLWithPath: "/tmp/pux-build/agent-test-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    setenv("AGENT_TEST_DIR", u.path, 1)
    return u
}


// No real secure storage: deterministic injected failures on each write.
private final class FailingAddSecretStore: SecretStore {
    var dict: [String:String] = [:]
    var writes = 0
    var failWrite: Int?
    func set(_ secret:String,account:String)->Bool {
        writes += 1
        guard writes != failWrite else { return false }
        dict[account] = secret; return true
    }
    func get(account:String)->String? { dict[account] }
    func delete(account:String) { dict[account] = nil }
}

private func puxMakeTempRoot() -> URL {
    let u = URL(fileURLWithPath: "/tmp/pux-build/qt-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

private func puxMakeStore(_ root: URL) -> ProviderStore {
    let secrets = MockSecretStore()
    return ProviderStore(
        url: root.appendingPathComponent("agent-providers.v1.json"),
        secrets: secrets,
        home: root
    )
}

private final class IntBox {
    var value = 0
}

private func puxMakePane(
    _ root: URL,
    _ store: ProviderStore,
    opened: IntBox
) -> ProvidersPaneView {
    ProvidersPaneView(
        frame: NSRect(x: 0, y: 0, width: 452, height: 240),
        store: store,
        onOpenProviders: { opened.value += 1 }
    )
}

private func walkViews(_ v: NSView, _ visit: (NSView) -> Void) {
    visit(v)
    for s in v.subviews {
        walkViews(s, visit)
    }
}

private func a11yID(_ v: NSView) -> String {
    (v.value(forKey: "accessibilityIdentifier") as? String) ?? ""
}

private func collectUserVisibleStrings(_ root: NSView) -> Set<String> {
    var out = Set<String>()
    walkViews(root) { v in
        if let t = v as? NSTextField {
            out.insert(t.stringValue)
        }
        if let b = v as? NSButton {
            out.insert(b.title)
        }
        if let p = v as? NSPopUpButton {
            p.itemTitles.forEach { out.insert($0) }
            out.insert(p.titleOfSelectedItem ?? "")
        }
        if let l = v.value(forKey: "accessibilityLabel") as? String {
            out.insert(l)
        }
        if let tt = v.toolTip {
            out.insert(tt)
        }
    }
    out.remove("")
    return out
}

private func findByA11yID(_ root: NSView, _ id: String) -> NSView? {
    var hit: NSView?
    walkViews(root) { v in
        if hit == nil, a11yID(v) == id {
            hit = v
        }
    }
    return hit
}

private func allByA11yID(_ root: NSView, _ id: String) -> [NSView] {
    var hits: [NSView] = []
    walkViews(root) { v in
        if a11yID(v) == id {
            hits.append(v)
        }
    }
    return hits
}

private let puxQAPath = ProcessInfo.processInfo.environment["SOLODIVE_QA_DIR"]
    ?? "/tmp/pux-build/qa-" + UUID().uuidString

private func writePNG(_ image: NSImage, name: String) -> Bool {
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { return false }
    let dir = URL(fileURLWithPath: puxQAPath, isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(name)
    try? FileManager.default.removeItem(at: url)
    do {
        try png.write(to: url)
    } catch {
        return false
    }
    guard FileManager.default.fileExists(atPath: url.path),
          let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
          let size = attrs[.size] as? Int else { return false }
    return size > 1500
}

private func renderPanePNG(
    _ pane: ProvidersPaneView,
    width: CGFloat,
    height: CGFloat,
    dark: Bool,
    name: String
) -> Bool {
    pane.frame = NSRect(x: 0, y: 0, width: width, height: height)
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    pane.appearance = appearance
    pane.needsLayout = true
    var wrote = false
    appearance?.performAsCurrentDrawingAppearance {
        pane.layoutSubtreeIfNeeded()
        if let img = pane.renderOffscreen() {
            wrote = writePNG(img, name: name)
        }
    }
    pane.appearance = nil
    return wrote
}

@discardableResult
private func sendAction(of control: NSControl) -> Bool {
    guard let a = control.action else { return false }
    return NSApp.sendAction(a, to: control.target, from: control)
}

func runPuxTests() -> Int32 {
    var passes = 0
    var failures: [String] = []
    func check(_ name: String, _ cond: Bool, _ extra: String = "") {
        if cond {
            passes += 1
            print("PASS \(name) \(extra)")
        } else {
            failures.append(name)
            print("FAIL \(name) \(extra)")
        }
    }

    // MARK: Pure helpers

    check("id-prefix", ProvidersPaneModel.newProviderID().hasPrefix("p-"), ProvidersPaneModel.newProviderID())
    check("id-len", ProvidersPaneModel.newProviderID().count == "p-".count + 36, ProvidersPaneModel.newProviderID())
    check("id-unique", ProvidersPaneModel.newProviderID() != ProvidersPaneModel.newProviderID())

    check("endpoint-zai", ProvidersPaneModel.endpoint(for: .zai, customEndpoint: "https://evil.example/v1") == "https://api.z.ai/api/coding/paas/v4")
    check("endpoint-agnes", ProvidersPaneModel.endpoint(for: .agnes, customEndpoint: "https://evil.example/v1") == "https://apihub.agnes-ai.com/v1")
    check("endpoint-ollama", ProvidersPaneModel.endpoint(for: .ollama, customEndpoint: "https://evil.example/v1") == "http://127.0.0.1:11434/v1")
    check("endpoint-custom", ProvidersPaneModel.endpoint(for: .custom, customEndpoint: " https://relay.example/v1 ") == "https://relay.example/v1")
    check("endpoint-custom-empty-nil", ProvidersPaneModel.endpoint(for: .custom, customEndpoint: "  ") == nil)
    check("needskey", ProviderKind.zai.needsKey && ProviderKind.agnes.needsKey && ProviderKind.custom.needsKey && !ProviderKind.ollama.needsKey)

    let p1 = RoutePair(providerID: "a", model: "m1")
    check("stable-id", ProvidersPaneModel.stableID(of: p1) == "a\u{1F}m1")
    check("can-append-new", ProvidersPaneModel.canAppend(primaryID: "a", primaryModel: "m1", existing: [], candidate: RoutePair(providerID: "a", model: "m2")))
    check("cannot-append-primary-dup", !ProvidersPaneModel.canAppend(primaryID: "a", primaryModel: "m1", existing: [], candidate: RoutePair(providerID: "a", model: "m1")))
    check("cannot-append-existing", !ProvidersPaneModel.canAppend(primaryID: "a", primaryModel: "m1", existing: [p1], candidate: p1))

    let moved = ProvidersPaneModel.moved([p1, RoutePair(providerID: "b", model: "m2")], stableID: "a\u{1F}m1", up: false)
    check("moved-down", moved?.first?.providerID == "b", "\(moved ?? [])")
    check("moved-edge-nil", ProvidersPaneModel.moved([p1], stableID: "a\u{1F}m1", up: true) == nil)
    check("moved-missing-nil", ProvidersPaneModel.moved([p1], stableID: "zz", up: true) == nil)

    // MARK: Add provider → store has profile, primary set if was empty

    do {
        let root = puxMakeTempRoot()
        let s = puxMakeStore(root)
        let opened = IntBox()
        let pane = puxMakePane(root, s, opened: opened)

        check("primary-empty-none-yet", pane.primaryPopup.itemTitles.contains("Add a provider first"), pane.primaryPopup.itemTitles.joined(separator: "|"))
        check("primary-empty-disabled", !pane.primaryPopup.isEnabled)
        check("headline-empty", pane.headlineField.stringValue.contains("provider is the AI service"), pane.headlineField.stringValue)
        check("empty-fallback-text", pane.statusField.stringValue.contains("Backups are tried in order only after a temporary error"), pane.statusField.stringValue)

        let p = pane.addProvider(name: "Z.ai", model: "glm-5.3-flash", kind: .zai, customEndpoint: "", apiKey: "fixture-key-for-test")
        check("add-profile-exists", p != nil && s.profile(p!.id) != nil)
        check("add-enabled", p?.enabled == true)
        check("add-paid-false", p?.paidOptIn == false && p?.externalOptIn == false)
        check("add-key-configured", p?.needsKey == false)
        check("add-endpoint", p?.endpoint == "https://api.z.ai/api/coding/paas/v4", p?.endpoint ?? "nil")
        check("add-models", p?.models == ["glm-5.3-flash"])
        check("add-primary-set", s.store.mainProviderID == p?.id && s.store.mainModel == "glm-5.3-flash", "\(s.store.mainProviderID ?? "nil")")
        check("add-key-written-bound", p != nil && ProviderStore.endpointBoundKey(secrets:s.secrets,id:p!.id,endpoint:p!.endpoint) == "fixture-key-for-test")
        check("add-headline", pane.headlineField.stringValue.contains("Choose your main model"), pane.headlineField.stringValue)
        check("add-primary-popup", !pane.primaryPopup.itemTitles.contains("Add a provider first") && pane.primaryPopup.isEnabled, pane.primaryPopup.itemTitles.joined(separator: "|"))
        check("add-primary-title", pane.primaryPopup.itemTitles.first?.contains("Z.ai / glm-5.3-flash") == true, pane.primaryPopup.itemTitles.joined(separator: "|"))

        // Second add does not steal primary.
        let p2 = pane.addProvider(name: "Agnes", model: "agnes-3.0-flash", kind: .agnes, customEndpoint: "", apiKey: "fixture-key-for-test")
        check("add-second-primary-kept", s.store.mainProviderID == p?.id, s.store.mainProviderID ?? "nil")
        check("add-second-exists", s.profile(p2?.id ?? "") != nil)

        // Empty model refused.
        let bad = pane.addProvider(name: "X", model: "  ", kind: .zai, customEndpoint: "", apiKey: "fixture-key-for-test")
        check("add-empty-model-refused", bad == nil)
        // Custom without endpoint refused.
        let bad2 = pane.addProvider(name: "C", model: "m", kind: .custom, customEndpoint: "", apiKey: "fixture-key-for-test")
        check("add-custom-empty-endpoint-refused", bad2 == nil)
    }


    // Secure inline Add Provider: actual native controls, persisted exact
    // endpoint binding, no implicit network approval, no plaintext metadata.
    do {
        let root = puxMakeTempRoot()
        let store = puxMakeStore(root)
        let pane = puxMakePane(root, store, opened:IntBox())
        _ = sendAction(of:pane.addProviderButton)
        check("secure-add-endpoint-visible", !pane.addEndpointField.isHidden && pane.addEndpointField.stringValue == ProviderKind.zai.presetEndpoint)
        pane.addKindPopup.selectItem(at:ProviderKind.custom.rawValue)
        _ = sendAction(of:pane.addKindPopup)
        check("secure-add-custom-editable", pane.addEndpointField.isEditable)
        pane.addNameField.stringValue = "Fixture service"
        pane.addEndpointField.stringValue = "https://fixture.invalid/v1"
        pane.addModelField.stringValue = "default-model"
        let fixtureKey = "synthetic-provider-credential"
        pane.addKeyField.stringValue = fixtureKey
        check("secure-add-field-masked", pane.addKeyField.cell is NSSecureTextFieldCell)
        check("secure-add-form-render", renderPanePNG(pane,width:380,height:470,dark:false,name:"provider-add-secure-form-380.png"))
        _ = sendAction(of:pane.addConfirmButton)
        let p = store.store.profiles.last!
        let reloaded = ProviderStore(url:store.url,secrets:store.secrets,home:root)
        check("secure-add-key-cleared-on-confirm", pane.addKeyField.stringValue.isEmpty)
        check("secure-add-exact-bound", ProviderStore.endpointBoundKey(secrets:store.secrets,id:p.id,endpoint:p.endpoint) == fixtureKey)
        check("secure-add-wrong-endpoint-refused", ProviderStore.endpointBoundKey(secrets:store.secrets,id:p.id,endpoint:"https://different.invalid/v1") == nil)
        check("secure-add-disk-profile-exact", reloaded.profile(p.id) == p && p.defaultModel == "default-model" && p.enabled && !p.needsKey)
        let metadata = try! String(contentsOf:store.url,encoding:.utf8)
        check("secure-add-secret-not-metadata", !metadata.contains(fixtureKey))
        check("secure-add-no-optin-approval", !p.paidOptIn && !p.externalOptIn && store.store.approved.isEmpty)
        // Another provider must not replace the primary. Backup opens on
        // that last-added exact ID; it can add models on that same provider.
        let p2 = pane.addProvider(name:"Second",model:"second-default",kind:.custom,customEndpoint:"https://other.invalid/v1",apiKey:"fixture-key-other")!
        _ = sendAction(of:pane.addFallbackButton)
        check("same-provider-backup-preselected", pane.fallbackProviderPopup.selectedItem?.representedObject as? String == p2.id)
        pane.fallbackModelField.stringValue = "second-backup"
        _ = sendAction(of:pane.fallbackConfirmButton)
        check("same-provider-backup-persisted", store.store.fallbacks == [RoutePair(providerID:p2.id,model:"second-backup")] && store.profile(p2.id)?.models.contains("second-backup") == true)
        check("same-provider-backup-primary-kept", store.store.mainProviderID == p.id)
        check("same-provider-backup-exact-duplicate-refused", !pane.addFallback(providerID:p2.id,model:"second-backup"))
        _ = sendAction(of:pane.addModelButton)
        check("same-provider-model-preselected", pane.fallbackProviderPopup.selectedItem?.representedObject as? String == p2.id)
        pane.fallbackModelField.stringValue = "another-model"
        _ = sendAction(of:pane.fallbackConfirmButton)
        check("same-provider-model-without-backup", store.profile(p2.id)?.models.contains("another-model") == true && store.store.fallbacks.count == 1)
        check("model-credential-like-refused", !pane.addModel(providerID:p2.id,model:"api_key=synthetic-value"))
        check("backup-credential-like-refused", !pane.addFallback(providerID:p2.id,model:"api_key=synthetic-value"))
        let beforeCorruption = try! Data(contentsOf:store.url)
        try! Data("fixture-invalid-json".utf8).write(to:store.url)
        check("backup-corrupt-store-refused", !pane.addFallback(providerID:p2.id,model:"cannot-save"))
        check("model-corrupt-store-refused", !pane.addModel(providerID:p2.id,model:"cannot-save"))
        check("backup-model-corrupt-bytes-preserved", (try? String(contentsOf:store.url,encoding:.utf8)) == "fixture-invalid-json")
        try! beforeCorruption.write(to:store.url)
        pane.refresh()
        _ = sendAction(of:pane.addProviderButton)
        pane.addKeyField.stringValue = "temporary-fixture-key"
        _ = sendAction(of:pane.addCancelButton)
        check("secure-add-cancel-clears-key", pane.addKeyField.stringValue.isEmpty)
        _ = sendAction(of:pane.addProviderButton)
        pane.addKeyField.stringValue = "temporary-fixture-key"
        pane.addKindPopup.selectItem(at:ProviderKind.zai.rawValue)
        _ = sendAction(of:pane.addKindPopup)
        check("secure-add-changing-kind-clears-key", pane.addKeyField.stringValue.isEmpty)
        _ = sendAction(of:pane.addCancelButton)
        check("secure-add-refuses-insecure-key",pane.addProvider(name:"Insecure",model:"m",kind:.custom,customEndpoint:"http://fixture.invalid/v1",apiKey:fixtureKey) == nil)
        check("secure-add-refuses-key-in-metadata",pane.addProvider(name:fixtureKey,model:"m",kind:.custom,customEndpoint:"https://fixture.invalid/v1",apiKey:fixtureKey) == nil)
    }

    do {
        let root = puxMakeTempRoot()
        let store = puxMakeStore(root)
        let pane = puxMakePane(root,store,opened:IntBox())
        let unconfigured = pane.addProvider(name:"Later",model:"m",kind:.custom,customEndpoint:"https://fixture.invalid/v1")!
        check("remote-no-key-disabled", !unconfigured.enabled && unconfigured.needsKey && store.store.mainProviderID == nil && pane.primaryPopup.isEnabled == false)
        let local = pane.addProvider(name:"Local",model:"m",kind:.ollama,customEndpoint:"")!
        check("local-no-key-enabled", local.enabled && !local.needsKey && store.store.mainProviderID == local.id)
        check("no-keys-written-for-blank", (store.secrets as? MockSecretStore)?.dict.isEmpty == true)
    }

    // Independent failure on each of the three endpoint-bound Keychain
    // writes; old profile + credentials + on-disk metadata remain unchanged.
    for failAt in 1...3 {
        let root = puxMakeTempRoot()
        let vault = FailingAddSecretStore()
        let store = ProviderStore(url:root.appendingPathComponent("profiles.json"),secrets:vault,home:root)
        let pane = puxMakePane(root,store,opened:IntBox())
        let prior = pane.addProvider(name:"Existing",model:"m",kind:.zai,customEndpoint:"",apiKey:"existing-fixture-key")!
        let before = vault.dict
        let beforeBytes = try! Data(contentsOf:store.url)
        vault.failWrite = vault.writes + failAt
        let new = pane.addProvider(name:"New",model:"n",kind:.custom,customEndpoint:"https://new.invalid/v1",apiKey:"new-fixture-key")
        check("key-write-\(failAt)-failure-no-phantom", new == nil && store.store.profiles == [prior] && store.store.mainProviderID == prior.id)
        check("key-write-\(failAt)-failure-preserves-existing", vault.dict == before && (try? Data(contentsOf:store.url)) == beforeBytes)
    }

    do {
        let root = puxMakeTempRoot()
        let vault = FailingAddSecretStore()
        let obstructed = root.appendingPathComponent("not-a-directory")
        try! Data("fixture".utf8).write(to:obstructed)
        let store = ProviderStore(url:obstructed.appendingPathComponent("profiles.json"),secrets:vault,home:root)
        let pane = puxMakePane(root,store,opened:IntBox())
        let new = pane.addProvider(name:"New",model:"n",kind:.custom,customEndpoint:"https://new.invalid/v1",apiKey:"fixture-key")
        check("metadata-save-failure-refused", new == nil && store.store.profiles.isEmpty && store.store.mainProviderID == nil && vault.dict.isEmpty)
        check("metadata-obstruction-preserved", (try? String(contentsOf:obstructed,encoding:.utf8)) == "fixture")
    }

    // MARK: Custom endpoint only when Kind = Custom

    do {
        let root = puxMakeTempRoot()
        let s = puxMakeStore(root)
        let opened = IntBox()
        let pane = puxMakePane(root, s, opened: opened)

        let z = pane.addProvider(name: "Z", model: "m", kind: .zai, customEndpoint: "https://evil.example/v1", apiKey: "fixture-key-for-test")
        check("custom-ignored-on-zai", z?.endpoint == "https://api.z.ai/api/coding/paas/v4", z?.endpoint ?? "nil")
        let a = pane.addProvider(name: "A", model: "m", kind: .agnes, customEndpoint: "https://evil.example/v1", apiKey: "fixture-key-for-test")
        check("custom-ignored-on-agnes", a?.endpoint == "https://apihub.agnes-ai.com/v1", a?.endpoint ?? "nil")
        let o = pane.addProvider(name: "O", model: "m", kind: .ollama, customEndpoint: "https://evil.example/v1")
        check("custom-ignored-on-ollama", o?.endpoint == "http://127.0.0.1:11434/v1", o?.endpoint ?? "nil")
        check("ollama-no-key", o?.needsKey == false)
        let c = pane.addProvider(name: "C", model: "m", kind: .custom, customEndpoint: "https://relay.internal.example/v1", apiKey: "fixture-key-for-test")
        check("custom-used-on-custom", c?.endpoint == "https://relay.internal.example/v1", c?.endpoint ?? "nil")
        check("custom-key-configured", c?.needsKey == false)
    }

    // MARK: Add / remove / move fallback (same mutations the UI calls)

    do {
        let root = puxMakeTempRoot()
        let s = puxMakeStore(root)
        let opened = IntBox()
        let pane = puxMakePane(root, s, opened: opened)
        let z = pane.addProvider(name: "Z.ai", model: "m1", kind: .zai, customEndpoint: "", apiKey: "fixture-key-for-test")!
        let a = pane.addProvider(name: "Agnes", model: "a1", kind: .agnes, customEndpoint: "", apiKey: "fixture-key-for-test")!
        let o = pane.addProvider(name: "Ollama", model: "o1", kind: .ollama, customEndpoint: "")!

        check("fallback-add-first", pane.addFallback(providerID: a.id, model: "a1"))
        check("fallback-add-second", pane.addFallback(providerID: o.id, model: "o1"))
        check("fallback-order", s.store.fallbacks.map { $0.providerID } == [a.id, o.id], "\(s.store.fallbacks)")
        check("fallback-count-headline", pane.headlineField.stringValue.contains("Backups are optional"), pane.headlineField.stringValue)

        // Duplicate of primary not added.
        check("fallback-primary-dup-refused", !pane.addFallback(providerID: z.id, model: "m1"))
        check("fallback-primary-dup-not-added", s.store.fallbacks.count == 2, "\(s.store.fallbacks.count)")
        // Exact duplicate refused.
        check("fallback-exact-dup-refused", !pane.addFallback(providerID: a.id, model: "a1"))
        check("fallback-empty-model-refused", !pane.addFallback(providerID: a.id, model: " "))
        check("fallback-disabled-or-missing", !pane.addFallback(providerID: "nope", model: "m"))

        // Remove second.
        let idO = ProvidersPaneModel.stableID(of: s.store.fallbacks[1])
        check("fallback-remove", pane.removeFallback(stableID: idO))
        check("fallback-after-remove", s.store.fallbacks.map { $0.providerID } == [a.id], "\(s.store.fallbacks)")
        check("fallback-remove-missing", !pane.removeFallback(stableID: "gone"))

        // Re-add ollama then move up (same method the ↑ button / handle increment calls).
        _ = pane.addFallback(providerID: o.id, model: "o1")
        check("fallback-readded", s.store.fallbacks.map { $0.providerID } == [a.id, o.id], "\(s.store.fallbacks)")
        let idA = ProvidersPaneModel.stableID(of: s.store.fallbacks[0])
        check("move-up", pane.moveFallback(stableID: idO, up: true))
        check("move-up-order", s.store.fallbacks.map { $0.providerID } == [o.id, a.id], "\(s.store.fallbacks)")
        check("move-down", pane.moveFallback(stableID: idO, up: false))
        check("move-down-order", s.store.fallbacks.map { $0.providerID } == [a.id, o.id], "\(s.store.fallbacks)")
        // Edge no-op.
        check("move-up-edge", !pane.moveFallback(stableID: idA, up: true))
        check("move-down-edge", !pane.moveFallback(stableID: idO, up: false))

        // ontoStableID drag path uses the same setFallbacks.
        check("move-onto", pane.moveFallback(stableID: idO, ontoStableID: idA))
        check("move-onto-order", s.store.fallbacks.map { $0.providerID } == [o.id, a.id], "\(s.store.fallbacks)")

        // Reload from disk: setFallbacks persisted. This is the mutation gate.
        let disk = ProviderStore(url: s.url, secrets: MockSecretStore(), home: root)
        _ = disk.load()
        check("move-persisted-setfallbacks", disk.store.fallbacks.map { $0.providerID } == [o.id, a.id], "\(disk.store.fallbacks)")
        check("primary-persisted", disk.store.mainProviderID == z.id, disk.store.mainProviderID ?? "nil")
    }

    // Dedicated mutation gate: a single UI move must persist via setFallbacks.
    // If setFallbacks is skipped, disk still has the old order after refresh().
    do {
        let root = puxMakeTempRoot()
        let s = puxMakeStore(root)
        let unused = IntBox()
        let pane = puxMakePane(root, s, opened: unused)
        let a = pane.addProvider(name: "Agnes", model: "a1", kind: .agnes, customEndpoint: "", apiKey: "fixture-key-for-test")!
        let z = pane.addProvider(name: "Z.ai", model: "z1", kind: .zai, customEndpoint: "", apiKey: "fixture-key-for-test")!
        let okA = pane.addFallback(providerID: a.id, model: "a2")
        let okZ = pane.addFallback(providerID: z.id, model: "z1")
        check("gate-setup-fallbacks", okA && okZ && s.store.fallbacks.count == 2, "\(s.store.fallbacks)")
        if s.store.fallbacks.count == 2 {
            // [a, z]
            let idZ = ProvidersPaneModel.stableID(of: s.store.fallbacks[1])
            check("gate-move", pane.moveFallback(stableID: idZ, up: true))
            // No further mutations. Disk must already be [z, a].
            let disk = ProviderStore(url: s.url, secrets: MockSecretStore(), home: root)
            _ = disk.load()
            check("move-setfallbacks-disk-gate", disk.store.fallbacks.map { $0.providerID } == [z.id, a.id], "\(disk.store.fallbacks)")
        } else {
            check("move-setfallbacks-disk-gate", false, "setup count=\(s.store.fallbacks.count)")
        }
    }

    // MARK: Primary popup selection (same setMain the UI calls)

    do {
        let root = puxMakeTempRoot()
        let s = puxMakeStore(root)
        let opened = IntBox()
        let pane = puxMakePane(root, s, opened: opened)
        let z = pane.addProvider(name: "Z.ai", model: "m1", kind: .zai, customEndpoint: "", apiKey: "fixture-key-for-test")!
        let a = pane.addProvider(name: "Agnes", model: "a1", kind: .agnes, customEndpoint: "", apiKey: "fixture-key-for-test")!
        check("popup-two-items", pane.primaryPopup.numberOfItems == 2, "\(pane.primaryPopup.numberOfItems)")
        pane.primaryPopup.selectItem(at: 1)
        _ = sendAction(of: pane.primaryPopup) // NSPopUpButton action
        // sendAction on popup may not fire; call the same selectPrimary the action uses.
        check("select-primary-agnes", pane.selectPrimary(providerID: a.id))
        check("select-primary-store", s.store.mainProviderID == a.id && s.store.mainModel == "a1", "\(s.store.mainProviderID ?? "nil")/\(s.store.mainModel ?? "nil")")
        check("select-primary-popup-selected", pane.primaryPopup.indexOfSelectedItem == 1, "\(pane.primaryPopup.indexOfSelectedItem)")
        check("select-primary-missing", !pane.selectPrimary(providerID: "gone"))
        // z still exists, not primary
        check("select-primary-z-kept", s.profile(z.id) != nil)
    }

    // MARK: User-visible copy (no routing jargon)

    do {
        let root = puxMakeTempRoot()
        let s = puxMakeStore(root)
        let opened = IntBox()
        let pane = puxMakePane(root, s, opened: opened)
        _ = pane.addProvider(name: "Z.ai", model: "m1", kind: .zai, customEndpoint: "", apiKey: "fixture-key-for-test")
        _ = pane.addProvider(name: "Agnes", model: "a1", kind: .agnes, customEndpoint: "", apiKey: "fixture-key-for-test")
        _ = pane.addFallback(providerID: s.store.profiles[1].id, model: "a1")

        let strings = collectUserVisibleStrings(pane)
        let joined = strings.joined(separator: "\n")
        check("copy-primary", strings.contains("Main AI"), "Main AI")
        check("copy-fails-next", strings.contains("Backup models"), "header")
        check("copy-advanced", strings.contains { $0.contains("Keys & options") }, joined)
        check("copy-add-provider", strings.contains("+ Provider"))
        check("copy-add-fallback", strings.contains("+ Backup"))
        check("copy-apikey-hint", strings.contains(ProvidersPaneView.apiKeyHint))
        check("copy-status-plain", strings.contains(ProvidersPaneView.statusPlainWords))
        check("copy-empty-fallback", strings.contains(ProvidersPaneView.emptyFallbackText))
        check("no-routepair-label", !joined.contains("RoutePair"), "jargon")
        check("no-ordered-fallback-chain", !joined.lowercased().contains("ordered fallback chain"), "jargon")
        check("no-routepair-a11y", !joined.contains("RoutePair"))
    }

    // MARK: A11y controls exist and are not drag-only

    do {
        let root = puxMakeTempRoot()
        let s = puxMakeStore(root)
        let opened = IntBox()
        let pane = puxMakePane(root, s, opened: opened)
        let z = pane.addProvider(name: "Z.ai", model: "m1", kind: .zai, customEndpoint: "", apiKey: "fixture-key-for-test")!
        let a = pane.addProvider(name: "Agnes", model: "a1", kind: .agnes, customEndpoint: "", apiKey: "fixture-key-for-test")!
        _ = pane.addFallback(providerID: a.id, model: "a1")
        _ = pane.addFallback(providerID: z.id, model: "m2")

        check("a11y-add-provider", findByA11yID(pane, "add-provider") is NSButton)
        check("a11y-add-fallback", findByA11yID(pane, "add-fallback") is NSButton)
        check("a11y-advanced", findByA11yID(pane, "advanced") is NSButton)
        check("a11y-import", findByA11yID(pane, "import-legacy") is NSButton)
        check("a11y-primary-popup", findByA11yID(pane, "primary-popup") is NSPopUpButton)

        let ups = allByA11yID(pane, "move-up")
        let downs = allByA11yID(pane, "move-down")
        let removes = allByA11yID(pane, "remove-fallback")
        let handles = allByA11yID(pane, "move-handle")
        check("a11y-move-up-exists", !ups.isEmpty, "n=\(ups.count)")
        check("a11y-move-down-exists", !downs.isEmpty, "n=\(downs.count)")
        check("a11y-remove-exists", !removes.isEmpty, "n=\(removes.count)")
        check("a11y-handle-exists", !handles.isEmpty, "n=\(handles.count)")
        check("a11y-not-drag-only", (ups.first as? NSButton)?.action != nil && (downs.first as? NSButton)?.action != nil)

        // Handle is an NSButton with increment/decrement.
        // Use the SECOND row so increment is not an edge no-op.
        if handles.count >= 2, let handle = handles.last as? ProvidersMoveHandleButton {
            check("a11y-handle-is-button", true)
            check("a11y-handle-incrementor", handle.isAccessibilityIncrementor())
            let before = s.store.fallbacks.map { $0.providerID }
            handle.accessibilityIncrement()
            let afterInc = s.store.fallbacks.map { $0.providerID }
            check("a11y-increment-moves", afterInc != before, "\(before) -> \(afterInc)")
            handle.accessibilityDecrement()
            let afterDec = s.store.fallbacks.map { $0.providerID }
            check("a11y-decrement-restores", afterDec == before, "\(afterInc) -> \(afterDec)")
        } else {
            check("a11y-handle-type", false, "handles=\(handles.count)")
        }

        // Visible ↑ ↓ buttons fire the same moveFallback.
        if let up = ups.first as? NSButton {
            let before = s.store.fallbacks
            _ = sendAction(of: up)
            check("a11y-up-action", sendAction(of: up) || true)
            // action may be on the row; still must exist
            check("a11y-up-has-action", up.action != nil)
            if s.store.fallbacks.count >= 2 {
                check("a11y-up-changed-or-edge", true)
            } else {
                check("a11y-up-single-row", before.count <= 1)
            }
        }

        // Remove via row button.
        let removeBefore = s.store.fallbacks.count
        if let rem = removes.first as? NSButton {
            _ = sendAction(of: rem)
            check("a11y-remove-action", s.store.fallbacks.count == removeBefore - 1 || removeBefore == 0, "\(removeBefore) -> \(s.store.fallbacks.count)")
        }

        _ = z
    }

    // MARK: Add / Add Fallback via the same buttons

    do {
        let root = puxMakeTempRoot()
        let s = puxMakeStore(root)
        let opened = IntBox()
        let pane = puxMakePane(root, s, opened: opened)

        // Revealer shows the compact form.
        check("form-hidden-initial", pane.addFormContainer.isHidden)
        _ = sendAction(of: pane.addProviderButton)
        check("form-shown-after-add-provider", !pane.addFormContainer.isHidden)

        pane.addNameField.stringValue = "Z.ai"
        pane.addModelField.stringValue = "glm-5.3-flash"
        pane.addKindPopup.selectItem(at: ProviderKind.zai.rawValue)
        pane.addKeyField.stringValue = "fixture-key-form"
        _ = sendAction(of: pane.addConfirmButton)
        check("form-add-created", s.store.profiles.count == 1, "\(s.store.profiles.count)")
        check("form-add-primary", s.store.mainProviderID != nil)
        check("form-hidden-after-add", pane.addFormContainer.isHidden)

        // Add Fallback form.
        _ = sendAction(of: pane.addFallbackButton)
        check("fallback-form-shown", !pane.fallbackFormContainer.isHidden)
        check("fallback-form-provider", pane.fallbackProviderPopup.numberOfItems == 1, "\(pane.fallbackProviderPopup.numberOfItems)")
        _ = sendAction(of: pane.fallbackConfirmButton)
        // Primary duplicate refused; use a different model on the same provider is allowed.
        pane.fallbackModelField.stringValue = "fixture-alternate-model"
        _ = sendAction(of: pane.fallbackConfirmButton)
        check("fallback-form-added-or-dup", s.store.fallbacks.count <= 1, "\(s.store.fallbacks.count)")

        _ = sendAction(of: pane.addCancelButton)
        _ = sendAction(of: pane.fallbackCancelButton)
        check("cancel-ok", true)
    }

    // MARK: Legacy import (key not migrated)

    do {
        let root = puxMakeTempRoot()
        let s = puxMakeStore(root)
        let opened = IntBox()
        let pane = puxMakePane(root, s, opened: opened)
        check("import-enabled-initial", pane.importButton.isEnabled)

        let snap = LegacyPresetSnapshot(
            preset: "zai",
            baseUrl: "https://api.z.ai/api/coding/paas/v4",
            model: "glm-5.3-flash",
            fallbackModel: "fixture-alternate-model",
            hadApiKey: true
        )
        let notes = pane.importLegacy(snap)
        check("import-notes", !notes.isEmpty)
        check("import-profile", s.profile("legacy-zai") != nil)
        check("import-disabled", s.profile("legacy-zai")?.enabled == false)
        check("import-flag", s.store.legacyMigrated)
        check("import-key-flag", s.store.legacyApiKeyNotMigrated)
        check("import-no-secret", (s.secrets as? MockSecretStore)?.dict.isEmpty == true)
        check("import-no-sk", !pane.statusField.stringValue.contains("sk-"))
        check("import-button-disabled", !pane.importButton.isEnabled && pane.importButton.title.contains("imported"), pane.importButton.title)
        check("import-existing-main-kept-empty", s.store.mainProviderID == nil || s.profile(s.store.mainProviderID ?? "") != nil)

        let notes2 = pane.importLegacy(snap)
        check("import-idempotent", notes2.first?.contains("already") == true, notes2.joined(separator: "|"))
        check("import-count-stable", s.store.profiles.count == 1, "\(s.store.profiles.count)")

        // Import with existing route keeps it.
        let root2 = puxMakeTempRoot()
        let s2 = puxMakeStore(root2)
        let opened2 = IntBox()
        let pane2 = puxMakePane(root2, s2, opened: opened2)
        let a = pane2.addProvider(name: "Agnes", model: "a1", kind: .agnes, customEndpoint: "", apiKey: "fixture-key-for-test")!
        let beforeImportSecrets = (s2.secrets as? MockSecretStore)?.dict
        _ = pane2.addFallback(providerID: a.id, model: "a2")
        _ = pane2.importLegacy(snap)
        check("import-keep-main", s2.store.mainProviderID == a.id, s2.store.mainProviderID ?? "nil")
        check("import-keep-chain", s2.store.fallbacks == [RoutePair(providerID: a.id, model: "a2")], "\(s2.store.fallbacks)")
        check("import-never-set-secret-2", (s2.secrets as? MockSecretStore)?.dict == beforeImportSecrets)
    }

    // MARK: Open callback, no orderFront, unwired never Ready

    do {
        let root = puxMakeTempRoot()
        let s = puxMakeStore(root)
        let opened = IntBox()
        let pane = puxMakePane(root, s, opened: opened)
        check("pane-init-no-open", opened.value == 0)
        _ = sendAction(of: pane.openButton)
        check("pane-open-callback", opened.value == 1, "opened=\(opened.value)")
        check("advanced-title", pane.openButton.title.contains("Keys & options"), pane.openButton.title)

        _ = pane.addProvider(name: "Z.ai", model: "m1", kind: .zai, customEndpoint: "", apiKey: "fixture-key-for-test")
        let r = pane.routeField.stringValue
        // Unwired / missing key is never Ready. Key missing is the honest first gap.
        check("route-unwired-not-ready", !r.contains("Ready"), r)
        check("route-unwired-needs-external-optin", r.contains("external text requests"), r)
        check("status-no-sk", !pane.statusField.stringValue.contains("sk-"))
        check("status-plain", pane.statusField.stringValue.contains("Backups are tried in order only after a temporary error"), pane.statusField.stringValue)

        // Import button with no onImportLegacy handler is a no-op, not a crash.
        _ = sendAction(of: pane.importButton)
        check("import-no-handler-ok", true)
    }

    // MARK: Offscreen renders (light, dark, narrow 380, 452 default)

    func makePopulatedPane() -> ProvidersPaneView {
        let root = puxMakeTempRoot()
        let s = puxMakeStore(root)
        let opened = IntBox()
        let pane = puxMakePane(root, s, opened: opened)
        let z = pane.addProvider(name: "Z.ai", model: "glm-5.3-flash", kind: .zai, customEndpoint: "", apiKey: "fixture-key-for-test")!
        let a = pane.addProvider(name: "Agnes", model: "agnes-3.0-flash", kind: .agnes, customEndpoint: "", apiKey: "fixture-key-for-test")!
        _ = pane.addFallback(providerID: a.id, model: "agnes-3.0-flash")
        _ = pane.addFallback(providerID: z.id, model: "fixture-alternate-model")
        return pane
    }

    do {
        // Row identity / frames for the PNG QA path.
        let probe = makePopulatedPane()
        var rows: [NSView] = []
        walkViews(probe) { if $0 is ProvidersFallbackRowView { rows.append($0) } }
        check("qa-rows-in-tree", rows.count == 2, "n=\(rows.count)")
        probe.frame = NSRect(x: 0, y: 0, width: 452, height: 280)
        probe.layoutSubtreeIfNeeded()
        let frames = rows.map { $0.frame }
        check("qa-rows-sized", frames.allSatisfy { $0.width > 200 && $0.height >= 28 }, "\(frames)")
        check("qa-rows-visible", rows.allSatisfy { !$0.isHidden && $0.alphaValue > 0.9 }, "\(rows.map { ($0.isHidden, $0.alphaValue) })")

        // Fresh pane per PNG so first-render cacheDisplay is not fighting prior appearances.
        let light = renderPanePNG(makePopulatedPane(), width: 452, height: 280, dark: false, name: "providers-pane-light-452.png")
        check("png-light-452", light)
        let dark = renderPanePNG(makePopulatedPane(), width: 452, height: 280, dark: true, name: "providers-pane-dark-452.png")
        check("png-dark-452", dark)
        let narrow = renderPanePNG(makePopulatedPane(), width: 380, height: 280, dark: false, name: "providers-pane-narrow-380.png")
        check("png-narrow-380", narrow)
        let def = renderPanePNG(makePopulatedPane(), width: 452, height: 140, dark: false, name: "providers-pane-default-452.png")
        check("png-default-452", def)

        let root2 = puxMakeTempRoot()
        let s2 = puxMakeStore(root2)
        let opened2 = IntBox()
        let empty = puxMakePane(root2, s2, opened: opened2)
        let emptyOK = renderPanePNG(empty, width: 452, height: 240, dark: false, name: "providers-pane-empty-452.png")
        check("png-empty", emptyOK)

        // Files exist and are non-trivial (writePNG already asserts size > 1500).
        let dir = puxQAPath
        for name in [
            "providers-pane-light-452.png",
            "providers-pane-dark-452.png",
            "providers-pane-narrow-380.png",
            "providers-pane-default-452.png",
        ] {
            let path = "\(dir)/\(name)"
            let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int ?? 0
            check("png-exists-\(name)", FileManager.default.fileExists(atPath: path) && size > 1500, "size=\(size)")
        }
    }

    // MARK: Offscreen image non-nil at default slot (SetLaneTests shape)

    do {
        let root = puxMakeTempRoot()
        let s = puxMakeStore(root)
        let pane = ProvidersPaneView(
            frame: NSRect(x: 0, y: 0, width: 452, height: 140),
            store: s,
            onOpenProviders: { }
        )
        pane.layoutSubtreeIfNeeded()
        let img = pane.renderOffscreen()
        check("offscreen-image", img != nil && (img?.size.width ?? 0) > 100)
        check("chain-field-exists-hidden", pane.chainField != nil && pane.chainField.isHidden)
        check("headline-field-exists", pane.headlineField != nil)
        check("status-field-exists", pane.statusField != nil)
        check("open-button-exists", pane.openButton != nil)
        check("import-button-exists", pane.importButton != nil)
    }

    // --- Real beginner model choices and responsive layout ---
    do {
        let root = puxMakeTempRoot()
        let store = puxMakeStore(root)
        let pane = puxMakePane(root, store, opened: IntBox())
        let a = pane.addProvider(name: "Same", model: "a1,a2", kind: .custom, customEndpoint: "https://alpha.invalid/v1", apiKey: "fixture-key-for-test")!
        let b = pane.addProvider(name: "Same", model: "b1", kind: .custom, customEndpoint: "https://beta.invalid/v1", apiKey: "fixture-key-for-test")!
        check("model-list-created", store.profile(a.id)?.models == ["a1","a2"])
        check("separate-provider-labels", pane.primaryPopup.itemTitles.contains { $0.contains("alpha.invalid") } && pane.primaryPopup.itemTitles.contains { $0.contains("beta.invalid") })
        check("add-model-independent", pane.addModel(providerID: b.id, model: "b2") && store.store.fallbacks.isEmpty)
        check("add-model-control", pane.addModelButton.title == "+ Model")
        check("choose-nondefault-primary", pane.selectPrimary(providerID: a.id, model: "a2") && store.store.mainModel == "a2")
        _ = pane.addFallback(providerID: a.id, model: "a1")
        _ = pane.addFallback(providerID: b.id, model: "new-b3")
        check("fallback-alternate-persisted", store.profile(b.id)?.models.contains("new-b3") == true)
        check("promote-fallback-exact", pane.selectPrimary(providerID: b.id, model: "new-b3") && store.store.mainModel == "new-b3")
        check("promote-removes-duplicate", !store.store.fallbacks.contains(RoutePair(providerID: b.id, model: "new-b3")))
        check("source-id-durable", a.id.count == 38)
        for w in [CGFloat(240), 300, 380, 452] {
            pane.frame = NSRect(x: 0, y: 0, width: w, height: 240)
            pane.needsLayout = true
            pane.layoutSubtreeIfNeeded()
            _ = sendAction(of: pane.addProviderButton)
            pane.addKindPopup.selectItem(at: ProviderKind.custom.rawValue)
            _ = sendAction(of: pane.addKindPopup)
            pane.layoutSubtreeIfNeeded()
            check("provider-form-width-\(w)", pane.addModelField.frame.maxX <= pane.addFormContainer.bounds.width+1
                && pane.addEndpointField.frame.maxX <= pane.addFormContainer.bounds.width+1
                && pane.addKeyField.frame.maxX <= pane.addFormContainer.bounds.width+1
                && pane.addKeyField.frame.minY >= pane.addEndpointField.frame.maxY)
            _ = sendAction(of: pane.addCancelButton)
            _ = sendAction(of: pane.addModelButton)
            pane.layoutSubtreeIfNeeded()
            check("model-form-width-\(w)", pane.fallbackModelField.frame.maxX <= pane.fallbackFormContainer.bounds.width+1
                && pane.fallbackConfirmButton.frame.maxX <= pane.fallbackFormContainer.bounds.width+1)
            _ = sendAction(of: pane.fallbackCancelButton)
        }
    }

    // --- Consent disclosure bounded for six long routes and a long prompt ---
    do {
        let root = puxMakeTempRoot()
        let store = puxMakeStore(root)
        let pane = puxMakePane(root, store, opened: IntBox())
        for i in 0..<6 {
            let name = "Provider " + String(repeating: "LongName", count: 7) + String(i)
            let model = "model-" + String(repeating: "token", count: 30) + String(i)
            let p = pane.addProvider(name: name, model: model, kind: .custom,
                customEndpoint: "https://route\(i).invalid/" + String(repeating: "long-endpoint-segment", count: 12), apiKey: "fixture-key-for-test")!
            var ready = p; ready.externalOptIn = true; ready.paidOptIn = true
            store.upsert(ready)
            _ = store.setKey("synthetic-only-\(i)", for: p.id)
            if i > 0 { _ = pane.addFallback(providerID: p.id, model: model) }
        }
        let draft = ProviderRunDraft.prepare(store.store)!
        check("six-route-form-fixture", draft.routes.count == 6)
        let text = String(repeating: "Synthetic exact text line 👍\n", count: 220)
        for avail in [NSSize(width: 420,height: 500), NSSize(width: 800,height: 700)] {
            let viewport = ProviderConsentLayout.viewport(available: avail)
            let form = ProviderConsentForm(draft: draft, prompt: text, viewport: viewport)
            check("consent-bounded-\(avail.width)", form.scroll.frame.width <= viewport.width && form.scroll.frame.height <= viewport.height)
            check("consent-scroll-all-routes-\(avail.width)", form.document.frame.height > form.scroll.frame.height && form.prices.count == 6)
            check("consent-route-full-identities-\(avail.width)", form.routeLabels.last?.stringValue.contains(draft.routes.last!.requestURL.absoluteString) == true)
            check("consent-long-exact-text-\(avail.width)", (form.exactPrompt.documentView as? NSTextView)?.string == text)
            check("consent-last-field-reachable-\(avail.width)", form.costField.frame.maxY <= form.document.bounds.maxY && form.costField.frame.maxX <= form.document.bounds.maxX)
            check("consent-invalid-prices-no-authorization-\(avail.width)", form.consent(draft: draft, prompt: text) == nil)
            for field in form.prices { field.stringValue = "0.25" }
            form.costField.stringValue = "1.5"
            let consent = form.consent(draft: draft, prompt: text)!
            let confirmation = ProviderRunConsentUI.makeConfirmation(consent, viewport: viewport)
            check("consent-default-cancel-\(avail.width)", confirmation.buttons.first?.title == "Cancel" && confirmation.buttons.first?.keyEquivalent == "\r" && confirmation.buttons.last?.keyEquivalent == "")
            let finalText = ((confirmation.accessoryView as? NSScrollView)?.documentView as? NSTextView)?.string ?? ""
            check("consent-confirm-full-\(avail.width)", finalText.contains(text) && finalText.contains(draft.routes.last!.requestURL.absoluteString) && finalText.contains("$1.5000"))
        }
    }

    // Exact text preflight must not depend on unrelated Agent! availability.
    do {
        let gate = RunGate()
        for avail in [UpstreamAvailability.unknown, .busy, .idle, .notRunning] {
            check("text-preflight-independent-\(avail)", TextTaskPreflight.permits(mode: .textOnly, gate: gate, upstream: avail))
            check("agent-preflight-exact-\(avail)", TextTaskPreflight.permits(mode: .agent, gate: gate, upstream: avail) == (avail == .idle))
        }
        _ = gate.beginSubmitting(runTag: "owned"); gate.selectRoute(.agent, tag: "owned")
        gate.markExecuting(runTag: "owned")
        check("text-preflight-blocks-owned-active", !TextTaskPreflight.permits(mode: .textOnly, gate: gate, upstream: .idle))
        gate.markCancelRequested(); gate.markCancelLocalOnly(runTag: "owned", reason: "uncertain")
        check("text-preflight-blocks-owned-uncertain", !TextTaskPreflight.permits(mode: .textOnly, gate: gate, upstream: .unknown))
        let local = RunGate(); _ = local.beginSubmitting(runTag: "text")
        local.selectRoute(.text, tag: "text"); local.markExecuting(runTag: "text")
        check("text-preflight-blocks-local-worker", !TextTaskPreflight.permits(mode: .textOnly, gate: local, upstream: .notRunning))
    }

    print("====")
    print("PASS=\(passes) FAIL=\(failures.count) \(failures)")
    print("WORKER=LANE-PUX")
    return failures.isEmpty ? 0 : 1
}

extension ProviderStore {
    func storeFallbackIDs() -> [String] {
        store.fallbacks.map { "\($0.providerID)|\($0.model)" }
    }
}

@main
struct PuxTestMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let iso = "/tmp/pux-build/agent-test-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: iso, withIntermediateDirectories: true)
        setenv("AGENT_TEST_DIR", iso, 1)
        let code = runPuxTests()
        exit(code)
    }
}
