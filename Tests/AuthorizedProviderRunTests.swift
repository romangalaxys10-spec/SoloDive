import Foundation
import AppKit

// All actual HTTP requests from the production routing entry point are caught
// by this URLProtocol. Never register globally or permit network fallback.
final class ConsentStubProtocol: URLProtocol {
    struct Seen {
        let host: String
        let path: String
        let model: String
        let authorization: String
        let prompt: String
        let maxTokens: Int
        let hasTools: Bool
    }
    static let lock = NSLock()
    nonisolated(unsafe) static var calls: [Seen] = []
    nonisolated(unsafe) static var responses: [Int] = []
    nonisolated(unsafe) static var hook: ((Int) -> Void)?
    static func reset(_ codes: [Int], hook: ((Int) -> Void)? = nil) {
        lock.lock(); defer { lock.unlock() }
        calls = []; responses = codes; self.hook = hook
    }
    static func snapshot() -> [Seen] {
        lock.lock(); defer { lock.unlock() }
        return calls
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                body.append(buffer, count: n)
            }
        }
        let o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let model = o["model"] as? String ?? "?"
        let messages = o["messages"] as? [[String: String]]
        let call = Seen(host: request.url?.host ?? "?", path: request.url?.path ?? "?",
            model: model, authorization: request.value(forHTTPHeaderField: "Authorization") ?? "",
            prompt: messages?.first?["content"] ?? "", maxTokens: o["max_tokens"] as? Int ?? -1,
            hasTools: o["tools"] != nil || o["functions"] != nil)
        Self.lock.lock()
        let i = Self.calls.count
        Self.calls.append(call)
        let code = i < Self.responses.count ? Self.responses[i] : 599
        let hook = Self.hook
        Self.lock.unlock()
        hook?(i)
        guard let url = request.url else { return }
        if code == 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let headers = code == 302 ? ["Location": "https://wrong.invalid/v1", "Content-Type": "application/json"] : ["Content-Type": "application/json"]
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        let payload: [String: Any] = [
            "choices": [["message": ["role": "assistant", "content": "answer-" + model]]],
            "usage": ["prompt_tokens": 12, "completion_tokens": 9],
        ]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class Fixture {
    let root: URL
    let secrets = MockSecretStore()
    let store: ProviderStore
    let prompt = "Synthetic text-only test 👍, no tools."
    init() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("solodive-consent-test-" + UUID().uuidString)
        store = ProviderStore(url: root.appendingPathComponent("providers.json"), secrets: secrets, home: root)
        for (id, host, models) in [
            ("alpha", "alpha.invalid", ["a1","a2"]),
            ("beta", "beta.invalid", ["b1"]),
            ("unselected", "unselected.invalid", ["unused"])
        ] {
            store.upsert(ProviderProfile(id: id, name: id, enabled: true,
                endpoint: "https://\(host)/v1", models: models, defaultModel: models[0],
                paidOptIn: true, externalOptIn: true, keyService: "fixture", needsKey: true,
                lastError: nil, lastFallbackReason: nil, activeRoute: nil))
            precondition(store.setKey("synthetic-" + id, for: id))
        }
        store.setMain(providerID: "alpha", model: "a1")
        store.setFallbacks([
            RoutePair(providerID: "alpha", model: "a1"),
            RoutePair(providerID: "alpha", model: "a2"),
            RoutePair(providerID: "beta", model: "b1")
        ])
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    func consent(compare: Bool = false, cap: Double = 1.0, prices: [Double] = [0.125, 0.25, 0.5], tokenCap: Int = ProviderRunDraft.tokenCap) -> ProviderRunConsent? {
        guard let draft = ProviderRunDraft.prepare(store.store) else { return nil }
        return ProviderRunConsent(draft: draft, pricesUSD: prices, compare: compare,
            costCapUSD: cap, tokenCap: tokenCap, prompt: prompt)
    }
    func run(consent: ProviderRunConsent) -> AuthorizedProviderRun {
        AuthorizedProviderRun(consent: consent, configuration: { [self] in store.store },
            keyLookup: { [self] id, endpoint in
                ProviderStore.endpointBoundKey(secrets: secrets, id: id, endpoint: endpoint)
            }, transportFactory: {
                let t = HTTPSRoundTripTransport()
                t.urlProtocolClass = ConsentStubProtocol.self
                return t
            })
    }
    func engine(consent: ProviderRunConsent) -> TextOnlyTaskEngine {
        let e = TextOnlyTaskEngine()
        e.attachAuthorized(run(consent: consent))
        return e
    }
}

var pass = 0, fail = 0
func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { pass += 1; print("PASS \(name)") }
    else { fail += 1; print("FAIL \(name)") }
}

do {
    let f = Fixture()
    let draft = ProviderRunDraft.prepare(f.store.store)!
    check("exact chain dedupe + no implicit provider", draft.routes.map(\.model) == ["a1","a2","b1"])
    check("actual request URL disclosed", draft.routes[0].requestURL.absoluteString == "https://alpha.invalid/v1/chat/completions")
    check("separate provider key account", f.store.keyAccount("alpha") != f.store.keyAccount("beta"))
    check("origin-bound key", ProviderStore.endpointBoundKey(secrets: f.secrets, id: "alpha", endpoint: "https://alpha.invalid/v1") == "synthetic-alpha")
    check("changed host key refused", ProviderStore.endpointBoundKey(secrets: f.secrets, id: "alpha", endpoint: "https://different.invalid/v1") == nil)
    check("changed path key refused", ProviderStore.endpointBoundKey(secrets: f.secrets, id: "alpha", endpoint: "https://alpha.invalid/v2") == nil)
    check("changed port key refused", ProviderStore.endpointBoundKey(secrets: f.secrets, id: "alpha", endpoint: "https://alpha.invalid:444/v1") == nil)
    check("non-plan missing pricing denied", f.consent(prices: [0, 1, 1]) == nil)
    check("negative price denied", f.consent(prices: [-1, 1, 1]) == nil)
    check("infinite price denied", f.consent(prices: [Double.infinity, 1, 1]) == nil)
    check("nan cap denied", f.consent(cap: Double.nan) == nil)
    check("insufficient token cap denied", f.consent(tokenCap: 10) == nil)
    check("prices must include all destinations", f.consent(prices: [0.125, 0.25]) == nil)
    check("full output tokens in transport hold", HTTPSRoundTripTransport.worstCaseTokenEstimate(prompt: "👍", maxOutputTokens: 1024) >= 1028)

    ConsentStubProtocol.reset([429,503,200])
    let e = f.engine(consent: f.consent()!)
    let result = e.runOnce(prompt: f.prompt)
    let c = ConsentStubProtocol.snapshot()
    check("actual entry single ordered same/cross provider success", result.ok && result.text == "answer-b1" && result.usedModels == ["beta/b1"])
    check("explicit fallback order", c.map(\.model) == ["a1","a2","b1"])
    check("exact wire hosts", c.map(\.host) == ["alpha.invalid","alpha.invalid","beta.invalid"])
    check("exact wire path", c.allSatisfy { $0.path == "/v1/chat/completions" })
    check("authorization never crosses providers", c.map(\.authorization) == ["Bearer synthetic-alpha","Bearer synthetic-alpha","Bearer synthetic-beta"])
    check("exact prompt no extra context/tools", c.allSatisfy { $0.prompt == f.prompt && !$0.hasTools && $0.maxTokens == 1024 })
    check("actual route and fallback status", result.routeNote?.contains("Answered by beta") == true && result.routeNote?.contains("HTTP 429") == true)
    check("no tool writes", result.toolWriteCount == 0)
    _ = e.runOnce(prompt: f.prompt)
    check("one-shot authorization never replayed", ConsentStubProtocol.snapshot().count == 3)

    for code in [401,403,402,404,302,0,599] {
        ConsentStubProtocol.reset([code,200])
        let r = f.engine(consent: f.consent()!).runOnce(prompt: f.prompt)
        check("no fallback HTTP/transport \(code)", !r.ok && ConsentStubProtocol.snapshot().count == 1)
        if code == 0 || code == 599 || code == 302 {
            check("remote uncertainty after transport \(code)", r.remoteOutcomeUncertain)
        }
    }
    ConsentStubProtocol.reset([429,429,503])
    let allFail = f.engine(consent: f.consent()!).runOnce(prompt: f.prompt)
    check("exhaustion honest bounded", !allFail.ok && ConsentStubProtocol.snapshot().count == 3)
    ConsentStubProtocol.reset([429,503,200])
    let low = f.engine(consent: f.consent(cap: 0.125)!).runOnce(prompt: f.prompt)
    check("aggregate cap reserves failed call", !low.ok && ConsentStubProtocol.snapshot().count == 1)
    ConsentStubProtocol.reset([429,200])
    let heldTokens = ProviderRunDraft.reserveTokens(prompt: f.prompt)!
    let lowTokens = f.engine(consent: f.consent(tokenCap: heldTokens)!).runOnce(prompt: f.prompt)
    check("aggregate token hold includes failed call", !lowTokens.ok && ConsentStubProtocol.snapshot().count == 1)
    ConsentStubProtocol.reset([200])
    let changed = f.engine(consent: f.consent()!)
    check("changed exact prompt denied", !changed.runOnce(prompt: "different").ok && ConsentStubProtocol.snapshot().isEmpty)
    check("changed prompt consumes authorization", !changed.runOnce(prompt: f.prompt).ok && ConsentStubProtocol.snapshot().isEmpty)
    let cancelled = f.engine(consent: f.consent()!)
    cancelled.cancel()
    let stopped = cancelled.runOnce(prompt: f.prompt)
    check("stop before wire", stopped.cancelled && !stopped.remoteOutcomeUncertain && ConsentStubProtocol.snapshot().isEmpty)
}
do {
    let f = Fixture()
    ConsentStubProtocol.reset([429,200], hook: { _ in f.store.setEnabled("beta", false) })
    let r = f.engine(consent: f.consent()!).runOnce(prompt: f.prompt)
    check("revocation during fallback stops next wire", !r.ok && ConsentStubProtocol.snapshot().count == 1)
}
do {
    let f = Fixture()
    let e = f.engine(consent: f.consent()!)
    ConsentStubProtocol.reset([429,200], hook: { _ in e.cancel() })
    let r = e.runOnce(prompt: f.prompt)
    check("cancel during request prevents fallback", r.cancelled && ConsentStubProtocol.snapshot().count == 1)
    check("remote cancel uncertainty disclosed", r.remoteOutcomeUncertain && e.providerRequestAttempted)
}
do {
    let f = Fixture()
    let e = f.engine(consent: f.consent()!)
    f.secrets.delete(account: ProviderStore.endpointBindingAccount("beta"))
    ConsentStubProtocol.reset([200])
    check("missing fallback key binding preflight zero wire", !e.runOnce(prompt: f.prompt).ok && ConsentStubProtocol.snapshot().isEmpty)
}
do {
    let f = Fixture()
    let e = f.engine(consent: f.consent()!)
    var p = f.store.profile("alpha")!
    p.endpoint = "https://different.invalid/v1"
    f.store.upsert(p)
    ConsentStubProtocol.reset([200])
    check("configuration edit after consent zero wire", !e.runOnce(prompt: f.prompt).ok && ConsentStubProtocol.snapshot().isEmpty)
    check("endpoint edit requires explicit key re-entry", ProviderStore.endpointBoundKey(secrets: f.secrets, id: "alpha", endpoint: p.endpoint) == nil)
    check("re-enter key binds new endpoint", f.store.setKey("synthetic-alpha-new", for: "alpha") && ProviderStore.endpointBoundKey(secrets: f.secrets, id: "alpha", endpoint: p.endpoint) == "synthetic-alpha-new")
    check("old endpoint binding invalidated", ProviderStore.endpointBoundKey(secrets: f.secrets, id: "alpha", endpoint: "https://alpha.invalid/v1") == nil)
    p.externalOptIn = false
    f.store.upsert(p)
    check("external opt-in required", ProviderRunDraft.prepare(f.store.store) == nil)
}
do {
    let f = Fixture()
    ConsentStubProtocol.reset([200,429,200])
    let r = f.engine(consent: f.consent(compare: true)!).runOnce(prompt: f.prompt)
    check("advisory compare actually runs configured routes", r.ok && r.route == "authorized-advisory" && ConsentStubProtocol.snapshot().count == 3)
    check("partial failure disclosed", r.text.contains("Partial results") && r.text.contains("HTTP 429"))
    check("deterministic output order", (r.text.range(of: "answer-a1")?.lowerBound ?? r.text.endIndex) < (r.text.range(of: "answer-b1")?.lowerBound ?? r.text.startIndex))
    check("no provider output sent to other provider", ConsentStubProtocol.snapshot().allSatisfy {
        $0.prompt.hasSuffix(f.prompt) && !$0.hasTools && !$0.prompt.contains("answer-a1")
    })
    check("explicit role instructions", ConsentStubProtocol.snapshot()[0].prompt.contains("primary text-only answer")
        && ConsentStubProtocol.snapshot()[1].prompt.contains("review the request")
        && ConsentStubProtocol.snapshot()[2].prompt.contains("specialist alternative"))
    check("advisory only zero tool writes", r.toolWriteCount == 0)
    ConsentStubProtocol.reset([200,401,200])
    let denied = f.engine(consent: f.consent(compare: true)!).runOnce(prompt: f.prompt)
    check("advisory auth stops further requests", !denied.ok && ConsentStubProtocol.snapshot().count == 2)
}

let _ = NSApplication.shared
do {
    let f = Fixture()
    let pair = RoutePair(providerID: "beta", model: "b1")
    let pin = OneTaskModelChoice(pair: pair, store: f.store.store)!
    check("override exact selected provider model", pin.pinned.routes.map(\.label) == ["beta · b1"]
        && pin.pinned.oneTaskOverride == pair)
    check("override outside defaults allowed if configured", OneTaskModelChoice(
        pair: RoutePair(providerID: "unselected", model: "unused"), store: f.store.store) != nil)
    check("model not configured denied", OneTaskModelChoice(
        pair: RoutePair(providerID: "beta", model: "bogus"), store: f.store.store) == nil)
    check("default primary fallback unchanged", ProviderRunDraft.prepare(f.store.store)?.routes.map(\.model)
        == ["a1", "a2", "b1"])
    var slot = OneTaskModelSlot(pending: pin)
    check("override once", slot.take() == pin && slot.take() == nil)
    slot.pending = pin; slot.clear()
    check("explicit clear restores default", slot.pending == nil)
    check("override cannot enable swarm", ProviderRunConsent(draft: pin.pinned,
        pricesUSD: [0.25], compare: true, costCapUSD: 1, prompt: f.prompt) == nil)
    let malformed = ProviderRunDraft(routes: ProviderRunDraft.prepare(f.store.store)!.routes, oneTaskOverride: pair)
    check("forged override with fallback denied", ProviderRunConsent(draft: malformed,
        pricesUSD: [1,1,1], compare: false, costCapUSD: 3, prompt: f.prompt) == nil)
    check("override non-plan needs price", ProviderRunConsent(draft: pin.pinned,
        pricesUSD: [0], compare: false, costCapUSD: 1, prompt: f.prompt) == nil)
    let consent = ProviderRunConsent(draft: pin.pinned, pricesUSD: [0.25], compare: false,
        costCapUSD: 1, prompt: f.prompt)!
    ConsentStubProtocol.reset([200])
    let r = f.engine(consent: consent).runOnce(prompt: f.prompt)
    check("one selected actual request only", r.ok && r.text == "answer-b1"
        && ConsentStubProtocol.snapshot().map(\.host) == ["beta.invalid"]
        && ConsentStubProtocol.snapshot().map(\.model) == ["b1"])
    ConsentStubProtocol.reset([429,200])
    check("override 429 never silently uses configured fallback", !f.engine(consent: consent).runOnce(prompt: f.prompt).ok
        && ConsentStubProtocol.snapshot().count == 1)
    f.store.setEnabled("beta", false)
    ConsentStubProtocol.reset([200])
    check("disabled between pick and consent fails closed", pin.validated(in: f.store.store) == nil)
    check("disabled after consent has zero wire", !f.engine(consent: consent).runOnce(prompt: f.prompt).ok
        && ConsentStubProtocol.snapshot().isEmpty)
    f.store.setEnabled("beta", true)
    var beta = f.store.profile("beta")!
    beta.models = ["b2"]; f.store.upsert(beta)
    check("removed model rejects stale selection", pin.validated(in: f.store.store) == nil)
    beta.models = ["b1"]; beta.externalOptIn = false; f.store.upsert(beta)
    check("external permission not implied by selection", pin.validated(in: f.store.store) == nil)
    beta.externalOptIn = true; beta.endpoint = "https://changed.invalid/v1"; f.store.upsert(beta)
    check("changed exact destination invalidates pin", pin.validated(in: f.store.store) == nil)
    let alert = ProviderRunConsentUI.makeConfirmation(consent, viewport: NSSize(width: 460, height: 300))
    check("consent discloses exact one task no fallback", alert.informativeText.contains("no fallbacks")
        && alert.buttons.first?.keyEquivalent == "\r" && alert.buttons.last?.keyEquivalent == "")
}
do {
    // Actual native picker view, no window and no popup presentation.
    let f = Fixture()
    let picker = OneTaskModelPicker(frame: OneTaskModelLayout.pickerFrame(width: 476))
    let selected = OneTaskModelChoice(pair: RoutePair(providerID: "beta", model: "b1"), store: f.store.store)!
    picker.reload(store: f.store.store, selected: nil)
    check("native popup default and entries", picker.titleOfSelectedItem == "Default"
        && picker.numberOfItems == 5 && picker.window == nil)
    check("native popup accessibility", picker.accessibilityLabel() == "Model for next text-only task")
    var selectedFromUI: OneTaskModelChoice?
    picker.onChoice = { selectedFromUI = $0 }
    let targetIndex = picker.indexOfItem(withTitle: selected.label)
    picker.selectItem(at: targetIndex)
    if let action = picker.action { _ = picker.perform(action, with: picker) }
    check("native selection exact provider pair", selectedFromUI == selected)
    picker.reload(store: f.store.store, selected: selected)
    check("native selected model displayed", picker.titleOfSelectedItem == selected.label)
    f.store.setEnabled("beta", false)
    picker.reload(store: f.store.store, selected: selected)
    check("stale selection explicitly asks reselect", picker.titleOfSelectedItem == "Reselect model"
        && picker.selectedItem?.isEnabled == false)
    for w: CGFloat in [476, 500] {
        let input = OneTaskModelLayout.inputFrame(width: w)
        let menu = OneTaskModelLayout.pickerFrame(width: w)
        let gear = NSRect(x: w - 44, y: 14, width: 30, height: 30)
        let mic = NSRect(x: 12, y: 10, width: 38, height: 38)
        check("picker no overlap normal/notch \(Int(w))", input.width > 200 && input.maxX < menu.minX
            && menu.maxX < gear.minX && mic.maxX < input.minX)
    }
    // Render the genuine native control in the same view hierarchy, offscreen.
    picker.reload(store: f.store.store, selected: nil)
    picker.appearance = NSAppearance(named: .darkAqua)
    let root = NSView(frame: NSRect(x:0,y:0,width:476,height:58))
    root.appearance = NSAppearance(named: .darkAqua)
    root.wantsLayer = true
    root.layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1).cgColor
    root.layer?.cornerRadius = 20
    let input = NSTextField(frame: OneTaskModelLayout.inputFrame(width: 476))
    input.isBordered = false; input.drawsBackground = false
    input.font = .systemFont(ofSize: 15.5)
    input.placeholderString = "Ask SoloDive…"
    let mic = NSButton(frame: NSRect(x:12,y:10,width:38,height:38))
    mic.image = NSImage(systemSymbolName:"mic", accessibilityDescription:"Mic")
    let gear = NSButton(frame:NSRect(x:432,y:14,width:30,height:30))
    gear.image = NSImage(systemSymbolName:"slider.horizontal.3", accessibilityDescription:"Settings")
    root.addSubview(input); root.addSubview(mic); root.addSubview(gear); root.addSubview(picker)
    // Never order the test window front or run the application event loop.
    // An unshown backing surface lets native AppKit controls paint at all.
    let surface = NSWindow(contentRect: root.bounds, styleMask: [.borderless],
        backing: .buffered, defer: true)
    surface.contentView = root
    root.layoutSubtreeIfNeeded()
    let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds)
    if let rep {
        root.cacheDisplay(in: root.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]),
           let qa = ProcessInfo.processInfo.environment["SOLODIVE_QA_DIR"] {
            try? png.write(to: URL(fileURLWithPath:qa).appendingPathComponent("one-task-model-picker.png"))
            check("native synthetic row offscreen cache", png.count > 100 && !surface.isVisible)
            f.store.setEnabled("beta", true)
            picker.reload(store: f.store.store, selected: selected)
            root.cacheDisplay(in: root.bounds, to: rep)
            if let selectedPNG = rep.representation(using: .png, properties: [:]) {
                try? selectedPNG.write(to: URL(fileURLWithPath:qa).appendingPathComponent("one-task-model-selected.png"))
                check("selected model offscreen cache", selectedPNG != png && !surface.isVisible)
            } else { check("selected model offscreen cache", false) }
        } else { check("native synthetic row offscreen cache", false) }
    } else { check("native synthetic row offscreen cache", false) }
}

// Same host does not mean same billing. No genuine credentials or network.
do {
    let canonical="https://api.z.ai/api/coding/paas/v4"
    let planURLs=[canonical,canonical+"/","https://api.z.ai:443/api/coding/paas/v4"]
    for (i,url) in planURLs.enumerated() {
        let ep=EndpointPolicy.parse(url)!
        check("exact subscription base [\(i)]",EndpointPolicy.isPlanEndpoint(ep))
        check("canonical wire path [\(i)]",HTTPSRoundTripTransport.chatCompletionsURL(from:ep)?.path=="/api/coding/paas/v4/chat/completions")
    }
    let nonPlans=["https://api.z.ai/api/paas/v4","https://api.z.ai/v1","https://api.z.ai/api/coding/paas/v4//","https://api.z.ai/api/coding/paas/v4/other","https://api.z.ai:444/api/coding/paas/v4","https://api.z.ai.evil.invalid/api/coding/paas/v4","https://apihub.agnes-ai.com/v1","https://api.z.ai/api/coding/paas/v4/chat/completions"]
    for (i,url) in nonPlans.enumerated() {
        let ep=EndpointPolicy.parse(url)!
        check("not a plan endpoint [\(i)]",!EndpointPolicy.isPlanEndpoint(ep))
        let f=Fixture()
        var p=f.store.profile("alpha")!;p.endpoint=url;p.paidOptIn=false
        f.store.upsert(p);_ = f.store.setKey("synthetic-alpha",for:"alpha")
        f.store.setFallbacks([])
        f.store.approve(endpoint:url,model:"a1",costPerCall:0)
        ConsentStubProtocol.reset([200])
        check("general/custom route denied before consent [\(i)]",ProviderRunDraft.prepare(f.store.store)==nil)
        check("general/custom readiness denied [\(i)]",ProviderReadiness.evaluate(profile:p,store:f.store,costCap:0,transport:.offlineInjected) == .missingConsent)
        let offline=OfflineTransport()
        let route=RouteEngine(store:f.store,transport:offline,costCap:0)
        let generation=route.generation
        _=route.run(RouteRequest(prompt:"synthetic",generation:generation,stop:false))
        check("general/custom offline route zero sends [\(i)]",offline.calls.isEmpty)
        let adapter=HTTPSRoundTripTransport(store:f.store,costCap:0)
        adapter.urlProtocolClass=ConsentStubProtocol.self
        check("general/custom transport activation denied [\(i)]",!adapter.activateConsent(destination:url,model:"a1",costPerCall:0))
        _=adapter.send(endpoint:url,model:"a1",prompt:"synthetic",key:"fixture")
        check("general/custom zero wire [\(i)]",ConsentStubProtocol.snapshot().isEmpty)
        p.paidOptIn=true;f.store.upsert(p)
        if let paid=ProviderRunDraft.prepare(f.store.store) {
            check("paid route not labeled plan [\(i)]",!paid.routes[0].planHost)
            check("paid route zero-price denied [\(i)]",ProviderRunConsent(draft:paid,pricesUSD:[0],compare:false,costCapUSD:1,prompt:f.prompt)==nil)
            check("paid route positive-price allowed [\(i)]",ProviderRunConsent(draft:paid,pricesUSD:[0.25],compare:false,costCapUSD:1,prompt:f.prompt) != nil)
        } else { check("paid route draft [\(i)]",false) }
    }
    for url in ["https://api.z.ai/api/coding/paas/%76%34","https://api.z.ai/api/coding/paas/../paas/v4","https://api.z.ai/api/coding/paas/v4?x=q","https://api.z.ai/api/coding/paas/v4#fragment"] {
        check("ambiguous path never treated as plan",EndpointPolicy.parse(url).map{!EndpointPolicy.isPlanEndpoint($0)} ?? true)
    }
}

print("PASS=\(pass) FAIL=\(fail)")
exit(fail == 0 ? 0 : 1)
