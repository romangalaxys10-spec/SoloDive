import AppKit
import Foundation
import Security

// LANE-SET offline tests. No network. No real Keychain. No spend. No app.run.
// No Agent! launch. No task dispatch. No Cursor restart. No sentinel write.

func setMakeTempRoot() -> URL {
    let u = URL(fileURLWithPath: "/tmp/set-build/qt-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

func setMakeStore(_ root: URL) -> ProviderStore {
    let secrets = MockSecretStore()
    return ProviderStore(
        url: root.appendingPathComponent("agent-providers.v1.json"),
        secrets: secrets,
        home: root
    )
}

func setProfile(
    id: String,
    name: String,
    endpoint: String,
    models: [String],
    enabled: Bool = true,
    paid: Bool = false,
    ext: Bool = false,
    defaultModel: String? = nil
) -> ProviderProfile {
    ProviderProfile(
        id: id,
        name: name,
        enabled: enabled,
        endpoint: endpoint,
        models: models,
        defaultModel: defaultModel ?? models.first,
        paidOptIn: paid,
        externalOptIn: ext,
        keyService: "provider.\(id)",
        needsKey: models.isEmpty,
        lastError: nil,
        lastFallbackReason: nil,
        activeRoute: nil
    )
}

func runSetLaneTests() -> Int32 {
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

    // MARK: Headline / chain (pure)

    do {
        let root = setMakeTempRoot()
        let s = setMakeStore(root)
        check("headline-empty", ProvidersSummary.headline(s) == "No providers yet", ProvidersSummary.headline(s))
        check("chain-empty", ProvidersSummary.chainText(s) == "chain: empty (no fallback pairs)")
        check("route-none", ProvidersSummary.routeText(s, transport: .unwired, costCap: 0).hasPrefix("route: none selected"))
    }

    do {
        let root = setMakeTempRoot()
        let s = setMakeStore(root)
        s.upsert(setProfile(id: "zai", name: "Z.ai", endpoint: "https://api.z.ai/api/coding/paas/v4", models: ["glm-5.3-flash", "fixture-alternate-model"]))
        s.setMain(providerID: "zai", model: "glm-5.3-flash")
        s.setFallbacks([
            RoutePair(providerID: "zai", model: "fixture-alternate-model"),
            RoutePair(providerID: "zai", model: "glm-5.3-flash"),
        ])
        let h = ProvidersSummary.headline(s)
        check("headline-main", h.contains("1 providers") && h.contains("1 enabled") && h.contains("main Z.ai/glm-5.3-flash") && h.contains("2 fallbacks"), h)
        let c = ProvidersSummary.chainText(s)
        check("chain-same-provider-grouped", c.contains("Z.ai: fixture-alternate-model, glm-5.3-flash"), c)
    }

    do {
        let root = setMakeTempRoot()
        let s = setMakeStore(root)
        s.upsert(setProfile(id: "zai", name: "Z.ai", endpoint: "https://api.z.ai/api/coding/paas/v4", models: ["glm-5.3-flash"]))
        s.upsert(setProfile(id: "agnes", name: "Agnes", endpoint: "https://apihub.agnes-ai.com/v1", models: ["agnes-3.0-flash"]))
        s.setMain(providerID: "zai", model: "glm-5.3-flash")
        s.setFallbacks([
            RoutePair(providerID: "agnes", model: "agnes-3.0-flash"),
            RoutePair(providerID: "zai", model: "glm-5.3-flash"),
        ])
        let c = ProvidersSummary.chainText(s)
        // Order is chain order; cross-provider pairs stay separate groups.
        check("chain-cross-provider-order", c.hasPrefix("chain: Agnes: agnes-3.0-flash") && c.contains("Z.ai: glm-5.3-flash"), c)
        // Reorder
        s.setFallbacks([
            RoutePair(providerID: "zai", model: "glm-5.3-flash"),
            RoutePair(providerID: "agnes", model: "agnes-3.0-flash"),
        ])
        let c2 = ProvidersSummary.chainText(s)
        check("chain-reorder", c2.hasPrefix("chain: Z.ai: glm-5.3-flash") && c2.contains("Agnes: agnes-3.0-flash"), c2)
    }

    // MARK: Route status — unwired / live stub never Ready

    do {
        let root = setMakeTempRoot()
        let s = setMakeStore(root)
        s.upsert(setProfile(id: "zai", name: "Z.ai", endpoint: "https://api.z.ai/api/coding/paas/v4", models: ["m1"]))
        s.setMain(providerID: "zai", model: "m1")
        _ = s.setKey("mock-not-real", for: "zai")
        s.approve(endpoint: "https://api.z.ai/api/coding/paas/v4", model: "m1", costPerCall: 0)
        let r = ProvidersSummary.routeText(s, transport: .unwired, costCap: 0)
        check("route-unwired-not-ready", !r.contains("Ready") && r.contains("Offline") && r.contains("settings only"), r)
        let r2 = ProvidersSummary.routeText(s, transport: .liveStub, costCap: 0)
        check("route-livestub-blocked", !r2.contains("Ready") && r2.contains("Blocked") && r2.contains("live disabled"), r2)
        // Complete offline-injected plan-host route with cap 0 on a plan host is Ready.
        // Plan hosts do not require costCap > 0.
        let r3 = ProvidersSummary.routeText(s, transport: .offlineInjected, costCap: 0)
        check("route-offline-injected-ready", r3.contains("Ready"), r3)
    }

    do {
        let root = setMakeTempRoot()
        let s = setMakeStore(root)
        // Non-plan host without opt-ins: missingConsent even if offline-injected.
        s.upsert(setProfile(id: "ext", name: "Ext", endpoint: "https://example.com/v1", models: ["m1"], enabled: true, paid: false, ext: false))
        s.setMain(providerID: "ext", model: "m1")
        let r = ProvidersSummary.routeText(s, transport: .offlineInjected, costCap: 0)
        check("route-external-needs-consent", !r.contains("Ready"), r)
    }

    // MARK: Legacy import

    do {
        let root = setMakeTempRoot()
        let s = setMakeStore(root)
        let snap = LegacyPresetSnapshot(
            preset: "zai",
            baseUrl: "https://api.z.ai/api/coding/paas/v4",
            model: "glm-5.3-flash",
            fallbackModel: "fixture-alternate-model",
            hadApiKey: false
        )
        let notes = LegacyPresetImport.apply(snap, into: s)
        check("import-notes", notes.contains { $0.contains("migrated disabled profile") }, notes.joined(separator: "|"))
        check("import-profile-exists", s.profile("legacy-zai") != nil)
        let p = s.profile("legacy-zai")
        check("import-disabled", p?.enabled == false, p.map { "enabled=\($0.enabled)" } ?? "nil")
        check("import-models", p?.models == ["glm-5.3-flash", "fixture-alternate-model"], p.map { $0.models.joined(separator: ",") } ?? "nil")
        check("import-default-model", p?.defaultModel == "glm-5.3-flash")
        check("import-no-optin", p?.paidOptIn == false && p?.externalOptIn == false)
        check("import-legacy-flag", s.store.legacyMigrated == true)
        check("import-no-key-set", (s.secrets as? MockSecretStore)?.dict.isEmpty == true)
        // JSON must not contain a key material field beyond the profile shape.
        if let data = try? Data(contentsOf: s.url), let str = String(data: data, encoding: .utf8) {
            check("import-json-no-apikey-value", !str.contains("sk-") && !str.contains("apiKey\":\"sk"), "len=\(str.count)")
        } else {
            check("import-json-readable", false)
        }

        // Idempotent. Second apply does not duplicate or wipe.
        let before = s.store.profiles.count
        let notes2 = LegacyPresetImport.apply(snap, into: s)
        check("import-idempotent-notes", notes2.first?.contains("already migrated") == true, notes2.joined(separator: "|"))
        check("import-idempotent-count", s.store.profiles.count == before, "n=\(s.store.profiles.count)")
        check("import-idempotent-chain", s.store.fallbacks.count == 1, "n=\(s.store.fallbacks.count)")
    }

    do {
        let root = setMakeTempRoot()
        let s = setMakeStore(root)
        // Existing explicit route must survive import.
        s.upsert(setProfile(id: "agnes", name: "Agnes", endpoint: "https://apihub.agnes-ai.com/v1", models: ["agnes-3.0-flash"]))
        s.setMain(providerID: "agnes", model: "agnes-3.0-flash")
        s.setFallbacks([RoutePair(providerID: "agnes", model: "agnes-3.0-flash")])
        let snap = LegacyPresetSnapshot(
            preset: "zai",
            baseUrl: "https://api.z.ai/api/coding/paas/v4",
            model: "glm-5.3-flash",
            fallbackModel: "fixture-alternate-model",
            hadApiKey: true
        )
        let notes = LegacyPresetImport.apply(snap, into: s)
        check("import-keep-route-note", notes.contains("existing main/fallbacks kept"), notes.joined(separator: "|"))
        check("import-keep-main", s.store.mainProviderID == "agnes" && s.store.mainModel == "agnes-3.0-flash", "\(s.store.mainProviderID ?? "nil")/\(s.store.mainModel ?? "nil")")
        check("import-keep-chain", s.store.fallbacks == [RoutePair(providerID: "agnes", model: "agnes-3.0-flash")], "\(s.store.fallbacks)")
        check("import-added-legacy-profile", s.profile("legacy-zai") != nil)
        check("import-apikey-flag", s.store.legacyApiKeyNotMigrated == true)
        check("import-never-set-secret", (s.secrets as? MockSecretStore)?.dict.isEmpty == true)
    }

    do {
        let root = setMakeTempRoot()
        let s = setMakeStore(root)
        // Empty model still imports a disabled custom profile, no crash, no fake model.
        let snap = LegacyPresetSnapshot(preset: "custom", baseUrl: "https://example.com/v1", model: "", fallbackModel: "", hadApiKey: false)
        let notes = LegacyPresetImport.apply(snap, into: s)
        check("import-empty-model-profile", s.profile("legacy-custom") != nil)
        check("import-empty-model-list", s.profile("legacy-custom")?.models.isEmpty == true)
        check("import-empty-no-fake-chain", s.store.fallbacks.isEmpty)
        check("import-empty-ok", !notes.isEmpty)
    }

    do {
        let root = setMakeTempRoot()
        let s = setMakeStore(root)
        try? "not json".write(to: s.url, atomically: true, encoding: .utf8)
        _ = s.load()
        check("corrupt-flag", s.corrupt)
        let snap = LegacyPresetSnapshot(preset: "zai", baseUrl: "https://api.z.ai/api/coding/paas/v4", model: "m", fallbackModel: "", hadApiKey: false)
        let notes = LegacyPresetImport.apply(snap, into: s)
        check("import-corrupt-refused", notes.first?.contains("corrupt") == true, notes.joined(separator: "|"))
        // Corrupt store is not silently overwritten into a "success".
        check("import-corrupt-still-corrupt", s.corrupt || (s.lastStoreError ?? "").contains("refuse") || notes.contains { $0.contains("corrupt") })
    }

    do {
        let s = setMakeStore(setMakeTempRoot())
        let forbidden = [
            LegacyPresetSnapshot(preset: "custom", baseUrl: "https://fixture.test/?secret=synthetic", model: "m", fallbackModel: "", hadApiKey: false),
            LegacyPresetSnapshot(preset: "custom", baseUrl: "https://fixture:synthetic@fixture.test/v1", model: "m", fallbackModel: "", hadApiKey: false),
            LegacyPresetSnapshot(preset: "custom", baseUrl: "https://fixture.test/v1", model: "token=synthetic", fallbackModel: "", hadApiKey: false)
        ]
        for (i, snap) in forbidden.enumerated() {
            let notes = LegacyPresetImport.apply(snap, into: s)
            check("template-refuses-credential-metadata-\(i)", notes.first?.contains("unsupported") == true && s.store.profiles.isEmpty)
        }
        check("template-refusal-never-migrated", !s.store.legacyMigrated)
    }

    // MARK: Pane view (offscreen, no orderFront)

    do {
        let root = setMakeTempRoot()
        let s = setMakeStore(root)
        var opened = 0
        let pane = ProvidersPaneView(
            frame: NSRect(x: 0, y: 0, width: 452, height: 140),
            store: s,
            onOpenProviders: { opened += 1 }
        )
        check("pane-init-no-open", opened == 0)
        check("pane-headline-empty", pane.headlineField.stringValue.contains("provider is the AI service"), pane.headlineField.stringValue)
        check("pane-import-enabled", pane.importButton.isEnabled)

        let snap = LegacyPresetSnapshot(
            preset: "zai",
            baseUrl: "https://api.z.ai/api/coding/paas/v4",
            model: "glm-5.3-flash",
            fallbackModel: "fixture-alternate-model",
            hadApiKey: false
        )
        let notes = pane.importLegacy(snap)
        check("pane-import-returned", !notes.isEmpty)
        check("pane-headline-after", pane.headlineField.stringValue.contains("Choose your main model"), pane.headlineField.stringValue)
        check("pane-import-disabled-after", !pane.importButton.isEnabled && pane.importButton.title.contains("imported"), pane.importButton.title)
        check("pane-no-secret-in-headline", !pane.headlineField.stringValue.lowercased().contains("key") || pane.headlineField.stringValue.contains("providers"), pane.headlineField.stringValue)
        // Status may mention Keychain as a location, never a key value.
        check("pane-no-sk", !pane.statusField.stringValue.contains("sk-"))

        if let a = pane.openButton.action {
            _ = NSApp.sendAction(a, to: pane.openButton.target, from: pane.openButton)
        }
        check("pane-open-callback", opened == 1, "opened=\(opened)")

        // Import button with no onImportLegacy handler is a no-op, not a crash.
        if let a = pane.importButton.action {
            _ = NSApp.sendAction(a, to: pane.importButton.target, from: pane.importButton)
        }
        check("pane-import-no-handler-ok", true)

        let img = pane.renderOffscreen()
        check("pane-offscreen-image", img != nil && (img?.size.width ?? 0) > 100)
    }

    // MARK: Custom HTTPS base URL + store commands (existing contracts)

    do {
        let root = setMakeTempRoot()
        let s = setMakeStore(root)
        let id = "p-custom"
        s.upsert(ProviderProfile(
            id: id, name: "Custom", enabled: true,
            endpoint: "https://relay.internal.example/v1",
            models: ["custom-m"], defaultModel: "custom-m",
            paidOptIn: true, externalOptIn: true,
            keyService: "provider.\(id)", needsKey: true,
            lastError: nil, lastFallbackReason: nil, activeRoute: nil
        ))
        check("custom-https-parse", EndpointPolicy.parse("https://relay.internal.example/v1") != nil)
        check("custom-not-plan", !EndpointPolicy.isPlanEndpoint(EndpointPolicy.parse("https://relay.internal.example/v1")!))
        check("custom-set-key", s.setKey("test-key-not-real", for: id))
        check("custom-has-key", s.hasKey(id))
        check("custom-key-account", s.keyAccount(id) == "provider.\(id)")
        // Unapproved route is not ready even with key + opt-ins.
        let ready = ProviderReadiness.evaluate(
            profile: s.profile(id),
            store: s,
            costCap: 0.01,
            transport: .offlineInjected
        )
        check("custom-unapproved-not-ready", !ready.isRouteUsable, ready.columnText)
        s.approve(endpoint: "https://relay.internal.example/v1", model: "custom-m", costPerCall: 0.01)
        let ready2 = ProviderReadiness.evaluate(
            profile: s.profile(id),
            store: s,
            costCap: 0.01,
            transport: .offlineInjected
        )
        check("custom-approved-ready-offline", ready2.isRouteUsable, ready2.columnText)
        // Revocation: drop opt-in.
        var p = s.profile(id)!
        p.paidOptIn = false
        s.upsert(p)
        let ready3 = ProviderReadiness.evaluate(
            profile: s.profile(id),
            store: s,
            costCap: 0.01,
            transport: .offlineInjected
        )
        check("custom-revoke-paid-not-ready", !ready3.isRouteUsable, ready3.columnText)
        // http is never parsed.
        check("http-refused", EndpointPolicy.parse("http://relay.internal.example/v1") == nil)
        // userinfo refused
        check("userinfo-refused", EndpointPolicy.parse("https://user:pass@relay.internal.example/v1") == nil)
    }

    // MARK: SettingsWindowController (offscreen; AGENT_TEST hooks)

    #if AGENT_TEST
    do {
        let root = setMakeTempRoot()
        let store = setMakeStore(root)
        var opened = 0
        var savedCfg: BubbleConfig?
        var cfg = BubbleConfig()
        cfg.preset = "zai"
        cfg.baseUrl = "https://api.z.ai/api/coding/paas/v4"
        cfg.model = "glm-5.3-flash"
        cfg.fallbackModel = "fixture-alternate-model"
        let wc = SettingsWindowController(
            config: cfg,
            onSave: { savedCfg = $0 },
            openProviders: { opened += 1 },
            providerStore: store,
            openMemory: {},
            openMCP: {}
        )
        check("settings-pane-exists", wc.qaPaneExists)
        check("settings-no-builtin-wc", wc.qaBuiltinProviderWCIsNil)
        check("settings-window-taller", (wc.window?.frame.height ?? 0) > 500, "h=\(wc.window?.frame.height ?? 0)")
        check("settings-title-compact", wc.window?.title == "SoloDive Settings", wc.window?.title ?? "nil")
        check("settings-no-titlebar-buttons", wc.window?.titlebarAccessoryViewControllers.isEmpty == true)
        func geometry(_ name: String) {
            let v = wc.qaSettingsBody
            let views = v.subviews.filter{ !$0.isHidden }
            check("settings-\(name)-all-controls-contained", views.allSatisfy{v.bounds.contains($0.frame)})
            let pairs = views.enumerated().flatMap { i,a in views.dropFirst(i+1).map{(a,$0)} }
            check("settings-\(name)-no-overlap", pairs.allSatisfy{!$0.0.frame.intersects($0.1.frame)})
            check("settings-\(name)-provider-first", (wc.providersPane?.frame.minY ?? 999) < 55)
            check("settings-\(name)-managers-in-content", wc.qaSettingsManagerButtons.count == 2 &&
                wc.qaSettingsManagerButtons.allSatisfy{$0.superview === v})
            check("settings-\(name)-footer-outside-scroll", wc.qaSettingsFooterSave.superview === wc.window?.contentView &&
                wc.qaSettingsFooterSave.frame.minY >= wc.qaSettingsScroll.frame.maxY)
            check("settings-\(name)-not-visible", wc.window?.isVisible == false)
        }
        func render(_ name: String, dark: Bool) {
            guard let window = wc.window, let content = window.contentView,
                  let dir = ProcessInfo.processInfo.environment["SOLODIVE_QA_DIR"] else { return }
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            content.layoutSubtreeIfNeeded()
            // Capture the actual unshown AppKit window frame view if present,
            // including native title bar. No orderFront or screen capture.
            let chrome = content.superview ?? content
            guard let rep = chrome.bitmapImageRepForCachingDisplay(in: chrome.bounds) else {
                check("settings-render-\(name)",false);return
            }
            window.appearance?.performAsCurrentDrawingAppearance {
                chrome.cacheDisplay(in:chrome.bounds,to:rep)
            }
            let png=rep.representation(using:.png,properties:[:])
            if let png {
                try? png.write(to:URL(fileURLWithPath:dir).appendingPathComponent("settings-\(name).png"))
            }
            check("settings-render-\(name)",(png?.count ?? 0)>3000)
        }
        wc.qaSettingsLayout()
        let collapsedHeight = wc.qaSettingsBody.frame.height
        check("settings-disclosure-collapsed",wc.qaTemplateDisclosureTitle.hasPrefix("Show"))
        check("settings-template-hidden", wc.qaSettingsLegacyViews.allSatisfy(\.isHidden) && wc.providersPane?.importButton.isHidden == true)
        geometry("default")
        render("default-light",dark:false); render("default-dark",dark:true)
        wc.qaToggleLegacy()
        check("settings-disclosure-expanded",wc.qaTemplateDisclosureTitle.hasPrefix("Hide"))
        check("settings-template-expanded", wc.qaSettingsLegacyViews.allSatisfy{!$0.isHidden} && wc.providersPane?.importButton.isHidden == false)
        check("settings-expanded-adds-only-visible-height", wc.qaSettingsBody.frame.height-collapsedHeight > 150 && wc.qaSettingsBody.frame.height-collapsedHeight < 300)
        geometry("expanded")
        render("expanded-light",dark:false)
        wc.qaToggleLegacy()
        check("settings-collapse-reclaims-space",wc.qaSettingsBody.frame.height==collapsedHeight && wc.providersPane?.importButton.isHidden == true)
        wc.window?.setContentSize(NSSize(width:380,height:420))
        wc.qaSettingsLayout()
        geometry("narrow")
        render("narrow-dark",dark:true)
        wc.window?.setContentSize(NSSize(width:520,height:630))
        wc.qaSettingsLayout()
        // Populated beginner preview: only synthetic providers, no real keys,
        // no service requests. Actual window/controls, including fallback rows.
        store.upsert(setProfile(id:"sample-a", name:"Example AI", endpoint:"https://example-a.invalid/v1", models:["sample-main","sample-light"]))
        store.upsert(setProfile(id:"sample-b", name:"Another AI", endpoint:"https://example-b.invalid/v1", models:["sample-backup"]))
        store.setMain(providerID:"sample-a",model:"sample-main")
        store.setFallbacks([RoutePair(providerID:"sample-a",model:"sample-light"), RoutePair(providerID:"sample-b",model:"sample-backup")])
        wc.providersPane?.refresh()
        wc.qaSettingsLayout()
        geometry("populated")
        check("settings-populated-main-label",wc.providersPane?.primaryPopup.selectedItem?.title.contains("sample-main")==true)
        check("settings-populated-backups",store.store.fallbacks.count==2)
        check("settings-populated-honest-next-step",wc.providersPane?.routeField.stringValue.contains("external text requests")==true)
        check("settings-no-technical-chain-row",wc.providersPane?.chainField.isHidden==true)
        render("populated-light",dark:false); render("populated-dark",dark:true)
        wc.window?.setContentSize(NSSize(width:380,height:520)); wc.qaSettingsLayout()
        geometry("populated-narrow")
        render("populated-narrow-dark",dark:true)
        wc.window?.setContentSize(NSSize(width:520,height:630)); wc.qaSettingsLayout()

        store.remove(id:"sample-a")
        store.remove(id:"sample-b")
        wc.providersPane?.refresh()
        wc.qaSettingsLayout()

        // Open callback is the injected one; builtin WC stays nil (no duplicate).
        if let pane = wc.providersPane, let a = pane.openButton.action {
            _ = NSApp.sendAction(a, to: pane.openButton.target, from: pane.openButton)
        }
        check("settings-open-callback", opened == 1, "opened=\(opened)")
        check("settings-still-no-builtin-wc", wc.qaBuiltinProviderWCIsNil)

        // Import from fields keeps BubbleConfig and writes a disabled profile.
        let notes = wc.importLegacyFromFields()
        check("settings-import-notes", notes.contains { $0.contains("migrated") }, notes.joined(separator: "|"))
        check("settings-import-profile", store.profile("legacy-zai") != nil)
        check("settings-import-disabled", store.profile("legacy-zai")?.enabled == false)
        check("settings-cfg-preset-kept", cfg.preset == "zai")
        check("settings-cfg-fallback-kept", cfg.fallbackModel == "fixture-alternate-model")
        check("settings-cfg-url-kept", cfg.baseUrl == "https://api.z.ai/api/coding/paas/v4")
        check("settings-no-legacy-secure-field", !wc.qaHasLegacySecureField)
        check("settings-modern-provider-key-secure",wc.qaModernProviderKeySecure)
        check("settings-no-secret-set", (store.secrets as? MockSecretStore)?.dict.isEmpty == true)

        // Second import is a no-op.
        let n2 = wc.importLegacyFromFields()
        check("settings-import-idempotent", n2.first?.contains("already") == true, n2.joined(separator: "|"))

        // Save still writes BubbleConfig through the existing path (AGENT_TEST_DIR).
        if let pane = wc.providersPane {
            // drive save via the Save button target/action is private; call through
            // the window's default button by invoking saveClicked is private.
            // Field-level: mutate a field then save via the button.
            _ = pane // silence
        }
        // Save button is private; use the key equivalent path is overkill.
        // Public contract: onSave is stored. We prove import did not call onSave.
        check("settings-import-did-not-save-cfg", savedCfg == nil)

        // Actual production save path, in an isolated AGENT_TEST_DIR. Legacy
        // plaintext and raw task content must be untouched and never loaded.
        let legacy = agentTestDir().appendingPathComponent(".agent-s-bubble.json")
        let legacyBytes = Data(#"{"apiKey":"synthetic-legacy-value","history":["synthetic private prompt"],"liveVoice":false,"model":"synthetic-private-model"}"#.utf8)
        try! legacyBytes.write(to: legacy)
        try? FileManager.default.removeItem(at: configURL)
        let initial = loadConfig()
        check("prefs-dont-load-old-file", initial.liveVoice && initial.model == "glm-5.3-flash")
        wc.qaSavePreferences()
        check("settings-actual-save-called", savedCfg != nil)
        check("prefs-old-file-byte-identical", (try? Data(contentsOf: legacy)) == legacyBytes)
        check("prefs-new-filename", configURL.lastPathComponent == ".solodive-ui-preferences.json")
        var next = loadConfig()
        next.liveVoice = false
        next.baseUrl = "https://fixture.test/?token=synthetic-value"
        next.model = "synthetic private model"
        next.fallbackModel = "synthetic private prompt"
        check("prefs-save-metadata-only", saveConfig(next))
        let prefs = try! Data(contentsOf: configURL)
        let obj = try! JSONSerialization.jsonObject(with: prefs) as! [String: Any]
        check("prefs-exact-allowlist", Set(obj.keys).isSubset(of: ["liveVoice","continuousLoop","autoSubmit","speakReplies","localCommands","visualMode","controlTarget"]))
        check("prefs-no-secret-or-history", !(String(data: prefs, encoding: .utf8) ?? "").contains("synthetic"))
        check("prefs-settings-retained", !loadConfig().liveVoice)
        check("prefs-provider-template-not-imported", loadConfig().model == "glm-5.3-flash")
        check("prefs-private-mode", ((try? FileManager.default.attributesOfItem(atPath: configURL.path)[.posixPermissions]) as? NSNumber)?.intValue == 0o600)
        check("prefs-legacy-still-byte-identical", (try? Data(contentsOf: legacy)) == legacyBytes)
        try! FileManager.default.removeItem(at: configURL)
        try! FileManager.default.createSymbolicLink(at: configURL, withDestinationURL: legacy)
        check("prefs-symlink-read-refused", loadConfig().liveVoice)
        check("prefs-symlink-write-refused", !saveConfig(next))
        check("prefs-symlink-legacy-unchanged", (try? Data(contentsOf: legacy)) == legacyBytes)
        try! FileManager.default.removeItem(at: configURL)

        // Snapshot helper never carries the key.
        check("settings-pane-still-exists", wc.qaPaneExists)
        let snap = wc.currentLegacySnapshot()
        check("settings-snapshot-preset", snap.preset == "zai")
        check("settings-snapshot-had-apikey-false-when-empty", snap.hadApiKey == false)
    }
    #endif

    print("====")
    print("PASS=\(passes) FAIL=\(failures.count) \(failures)")
    print("WORKER=LANE-SET")
    return failures.isEmpty ? 0 : 1
}
