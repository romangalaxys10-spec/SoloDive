import Foundation
import AppKit

// Explicit, single-use, text-only provider request. No tools, desktop actions,
// attachments, implicit providers, persistent authorization, or replay.
// All actual HTTPS uses the existing no-redirect bounded adapter.

struct ProviderRunDestination: Equatable {
    let providerID: String
    let name: String
    let model: String
    let endpoint: String
    let requestURL: URL
    let paidOptIn: Bool
    let planHost: Bool

    var label: String { "\(name) · \(model)" }
}

struct ProviderRunDraft: Equatable {
    let routes: [ProviderRunDestination]
    // Nil preserves Settings primary/fallback order. A manual one-task model
    // is exactly one route, never implicitly falls back to another provider.
    let oneTaskOverride: RoutePair?

    init(routes: [ProviderRunDestination], oneTaskOverride: RoutePair? = nil) {
        self.routes = routes
        self.oneTaskOverride = oneTaskOverride
    }

    static let maxRoutes = 6
    static let maxOutputTokens = 1024
    static let maxInputBytes = 12_000
    static let tokenCap = 40_000
    static let timeLimit: TimeInterval = 35

    // No secret lookup or network when preparing the consent display.
    static func prepare(_ s: ProviderStoreV1) -> ProviderRunDraft? {
        prepare(s, override: nil)
    }

    static func prepare(_ s: ProviderStoreV1, override: RoutePair?) -> ProviderRunDraft? {
        guard s.version == 1, Set(s.profiles.map(\.id)).count == s.profiles.count else { return nil }
        var pairs: [RoutePair]
        if let pair = override {
            guard let profile = s.profiles.first(where: { $0.id == pair.providerID }),
                  profile.models.contains(pair.model) else { return nil }
            pairs = [pair]
        } else {
            guard let id = s.mainProviderID, let model = s.mainModel,
                  !id.isEmpty, !model.isEmpty else { return nil }
            pairs = [RoutePair(providerID: id, model: model)]
            for candidate in s.fallbacks where !pairs.contains(candidate) { pairs.append(candidate) }
        }
        guard !pairs.isEmpty, pairs.count <= maxRoutes else { return nil }
        var routes: [ProviderRunDestination] = []
        for pair in pairs {
            guard let p = s.profiles.first(where: { $0.id == pair.providerID }),
                  p.enabled, p.externalOptIn,
                  !pair.model.isEmpty, pair.model.utf8.count <= 256,
                  !pair.model.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  !p.id.isEmpty, p.id.utf8.count <= 128,
                  !p.name.isEmpty, p.name.utf8.count <= 128,
                  !p.name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  let ep = EndpointPolicy.parse(p.endpoint),
                  let components = URLComponents(string: p.endpoint),
                  components.percentEncodedPath == components.path,
                  !components.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
                  let requestURL = HTTPSRoundTripTransport.chatCompletionsURL(from: ep),
                  p.endpoint.utf8.count <= 512 else { return nil }
            let plan = EndpointPolicy.isPlanHost(ep.host) && (ep.port ?? 443) == 443
            guard plan || p.paidOptIn else { return nil }
            routes.append(ProviderRunDestination(
                providerID: p.id, name: p.name, model: pair.model, endpoint: p.endpoint,
                requestURL: requestURL, paidOptIn: p.paidOptIn, planHost: plan))
        }
        return ProviderRunDraft(routes: routes, oneTaskOverride: override)
    }

    // Conservative local request bound. Provider billing/tokenization remain
    // external; actual charges cannot be guaranteed by a local estimator.
    static func reserveTokens(prompt: String) -> Int? {
        let bytes = prompt.utf8.count
        guard bytes > 0, bytes <= maxInputBytes else { return nil }
        return bytes + maxOutputTokens + 256
    }
}

enum ProviderAdvisoryRole: String, CaseIterable {
    case primary = "Primary suggestion"
    case reviewer = "Independent review"
    case specialist = "Specialist alternative"

    var instruction: String {
        switch self {
        case .primary: return "Offer the primary text-only answer."
        case .reviewer: return "Independently review the request, highlighting likely gaps and risks."
        case .specialist: return "Provide an independent specialist alternative where useful."
        }
    }
}

struct ProviderRunConsent {
    let draft: ProviderRunDraft
    let pricesUSD: [Double]
    let compare: Bool
    let roles: [ProviderAdvisoryRole]
    let costCapUSD: Double
    let tokenCap: Int
    let prompt: String       // exact consented text, never persisted or logged

    init?(draft: ProviderRunDraft, pricesUSD: [Double], compare: Bool,
          costCapUSD: Double, tokenCap: Int = ProviderRunDraft.tokenCap, prompt: String,
          roles: [ProviderAdvisoryRole]? = nil) {
        guard pricesUSD.count == draft.routes.count, !draft.routes.isEmpty,
              costCapUSD.isFinite, costCapUSD >= 0,
              tokenCap > 0, tokenCap <= ProviderRunDraft.tokenCap,
              let reserve = ProviderRunDraft.reserveTokens(prompt: prompt), reserve <= tokenCap,
              !compare || draft.routes.count >= 2 else { return nil }
        if let pair = draft.oneTaskOverride {
            guard draft.routes.count == 1, draft.routes[0].providerID == pair.providerID,
                  draft.routes[0].model == pair.model, !compare else { return nil }
        }
        for (route, price) in zip(draft.routes, pricesUSD) {
            guard price.isFinite, price >= 0,
                  route.planHost || price > 0,
                  price == 0 || route.paidOptIn else { return nil }
        }
        let chosenRoles = roles ?? draft.routes.indices.map { $0 == 0 ? .primary : ($0 == 1 ? .reviewer : .specialist) }
        guard chosenRoles.count == draft.routes.count, chosenRoles.first == .primary,
              chosenRoles.dropFirst().allSatisfy({ $0 != .primary }) else { return nil }
        self.draft = draft
        self.pricesUSD = pricesUSD
        self.compare = compare
        self.roles = chosenRoles
        self.costCapUSD = costCapUSD
        self.tokenCap = tokenCap
        self.prompt = prompt
    }

    // Role instruction is static app text; never includes another provider's
    // result. The confirmation presents roles and discloses this fixed instruction.
    func wirePrompt(index: Int) -> String {
        guard compare else { return prompt }
        return "Advisory text-only role: \(roles[index].instruction) Do not perform actions.\n\nUser request:\n" + prompt
    }
}

final class AuthorizedProviderRun {
    typealias Configuration = () -> ProviderStoreV1?
    typealias KeyLookup = (_ providerID: String, _ exactEndpoint: String) -> String?
    typealias Factory = () -> HTTPSRoundTripTransport

    let consent: ProviderRunConsent
    private let configuration: Configuration
    private let keyLookup: KeyLookup
    private let transportFactory: Factory
    private let lock = NSLock()
    private var started = false
    private var cancelled = false
    private var current: HTTPSRoundTripTransport?
    private var wireMayHaveStarted = false
    private var reservedTokens = 0
    private var reservedCost: Double = 0

    // Production calls only after explicit current-task consent. Tests inject
    // their URLProtocol factory and synthetic key lookup. Neither constructs
    // or touches a provider's actual credentials during test.
    init(consent: ProviderRunConsent, configuration: @escaping Configuration,
         keyLookup: @escaping KeyLookup, transportFactory: @escaping Factory) {
        self.consent = consent
        self.configuration = configuration
        self.keyLookup = keyLookup
        self.transportFactory = transportFactory
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    var providerRequestAttempted: Bool {
        lock.lock(); defer { lock.unlock() }
        return wireMayHaveStarted
    }

    func cancel() {
        lock.lock(); cancelled = true; let active = current; lock.unlock()
        active?.cancel()
    }

    private func startOnce() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled, !started else { return false }
        started = true
        return true
    }

    private func stillConfigured() -> Bool {
        configuration().flatMap {
            ProviderRunDraft.prepare($0, override: consent.draft.oneTaskOverride)
        } == consent.draft
    }

    private func blocked(_ text: String, used: [String] = [], uncertain: Bool = false) -> TextOnlyOutcome {
        TextOnlyOutcome(blocked: text, usedModels: used, route: "authorized-provider",
            remoteOutcomeUncertain: uncertain && providerRequestAttempted)
    }

    private func stopped() -> TextOnlyOutcome {
        TextOnlyOutcome(cancelled: true, route: "authorized-provider",
            remoteOutcomeUncertain: providerRequestAttempted)
    }

    // Same entrypoint for the real text task and the offline URLProtocol test.
    // Exact prompt and instance are one-shot. No automatic retry of ambiguous
    // transport failures, authorization errors, budget errors, invalid output.
    func runOnce(prompt: String) -> TextOnlyOutcome {
        guard startOnce() else { return isCancelled ? stopped() : blocked("Authorization already used.") }
        guard prompt == consent.prompt else { return blocked("Task changed; review consent again.") }
        guard ProviderRunDraft.reserveTokens(prompt: prompt) != nil else { return blocked("Text is too large.") }
        let deadline = ProcessInfo.processInfo.systemUptime + ProviderRunDraft.timeLimit
        var used: [String] = []
        var replies: [String] = []
        var issues: [String] = []

        // Verify every destination's key binding now. A misconfigured fallback
        // is not silently skipped or sent to a surprising alternate provider.
        guard stillConfigured() else { return blocked("Provider configuration changed; review again.") }
        for dest in consent.draft.routes {
            guard !isCancelled else { return stopped() }
            guard let key = keyLookup(dest.providerID, dest.endpoint), !key.isEmpty else {
                return blocked("Re-enter the provider key for its exact endpoint: \(dest.label).")
            }
        }

        for (index, dest) in consent.draft.routes.enumerated() {
            if isCancelled { return stopped() }
            guard stillConfigured() else { return blocked("Provider configuration changed; review again.", used: used) }
            // The adapter clamps timeout to >=5 s. Do not begin a later request
            // when the timeout allowance cannot fit within the run budget.
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining >= HTTPSRoundTripTransport.minTimeout + 5 else {
                issues.append("\(dest.label): time budget exhausted")
                break
            }
            let price = consent.pricesUSD[index]
            let wirePrompt = consent.wirePrompt(index: index)
            guard let reserve = ProviderRunDraft.reserveTokens(prompt: wirePrompt),
                  reservedTokens <= consent.tokenCap - reserve,
                  price <= consent.costCapUSD - reservedCost else {
                issues.append("\(dest.label): local budget exhausted")
                break
            }
            // No key is retained beyond this request. Binding is checked again
            // immediately before transmission, after consent/config validation.
            guard let key = keyLookup(dest.providerID, dest.endpoint), !key.isEmpty else {
                return blocked("Provider key missing or endpoint binding changed.", used: used)
            }

            let transport = transportFactory()
            transport.configuredTimeout = min(HTTPSRoundTripTransport.maxTimeout, remaining - 5)
            transport.costCap = price
            transport.tokenCap = reserve
            transport.maxOutputTokens = ProviderRunDraft.maxOutputTokens
            // Exact raw pair *and* fresh authorized configuration.
            transport.approvalChecker = { [weak self] endpoint, model in
                guard let self, !self.isCancelled else { return false }
                return endpoint == dest.endpoint && model == dest.model && self.stillConfigured()
            }
            guard transport.activateConsent(destination: dest.endpoint, model: dest.model, costPerCall: price) else {
                return isCancelled ? stopped() : blocked("Provider authorization refused.", used: used)
            }
            guard stillConfigured() else { return blocked("Provider configuration changed before request.", used: used) }
            // Reserve worst-case local estimate for EVERY attempted request.
            // Do not credit back a 429/5xx or uncertain bill.
            reservedTokens += reserve
            reservedCost += price
            lock.lock()
            if cancelled { lock.unlock(); transport.cancel(); return stopped() }
            current = transport
            // From here cancellation cannot prove whether the remote received
            // or charged the request, even if local transport returns 499.
            wireMayHaveStarted = true
            lock.unlock()
            let r = transport.send(endpoint: dest.endpoint, model: dest.model, prompt: wirePrompt, key: key)
            lock.lock(); current = nil; let stoppedNow = cancelled; lock.unlock()
            transport.disable()
            if stoppedNow || r.code == HTTPSRoundTripTransport.cancelledCode { return stopped() }
            if ProcessInfo.processInfo.systemUptime > deadline {
                return blocked("Request exceeded run time budget; remote outcome/charges may be unknown. No automatic replay.",
                    used: used, uncertain: true)
            }

            switch r.code {
            case 200:
                guard !r.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return blocked("Provider returned no usable text. No automatic replay.", used: used)
                }
                used.append("\(dest.providerID)/\(dest.model)")
                // A provider reporting more usage than reserved is never a
                // reason to send another request. Return only its existing text.
                if !consent.compare {
                    let routeNote = (["Answered by \(dest.label)"] + issues).joined(separator: " · ")
                    return TextOnlyOutcome(ok: true, text: r.body, usedModels: used,
                        route: "authorized-provider", routeNote: routeNote)
                }
                replies.append("\(consent.roles[index].rawValue) — \(dest.label)\n\(r.body)")
                if transport.tokensUsed > reserve {
                    issues.append("Reported token use exceeded local hold; no more requests.")
                    break
                }
            case 429, 500, 502, 503, 504:
                // Only known server-side transient HTTP statuses. Chat-only
                // text requests contain no tool definitions or actions.
                issues.append("\(dest.label): HTTP \(r.code)")
                continue
            case 401, 403:
                return blocked("Provider authentication refused (HTTP \(r.code)); stopped without fallback.", used: used)
            default:
                return blocked("Provider request stopped (HTTP \(r.code)). No automatic replay.",
                    used: used, uncertain: r.code == HTTPSRoundTripTransport.disabledCode)
            }
            if issues.last?.hasPrefix("Reported token use") == true { break }
        }

        if isCancelled { return stopped() }
        guard consent.compare, !replies.isEmpty else {
            return blocked(issues.isEmpty ? "No authorized provider completed the task." : issues.joined(separator: "\n"), used: used)
        }
        // Deterministic comparison: only user can decide between responses.
        // Never feed one provider's output to another or dispatch desktop actions.
        let summary = (["Advisory comparison — no actions executed."] + replies
            + (issues.isEmpty ? [] : ["Partial results:\n" + issues.joined(separator: "\n")])).joined(separator: "\n\n")
        return TextOnlyOutcome(ok: true, text: summary, usedModels: used, route: "authorized-advisory")
    }

    // Live factory exists only for explicit foreground consent from AppDelegate.
    // The constructor itself does no network or Keychain reads.
    static func production(consent: ProviderRunConsent, storeURL: URL) -> AuthorizedProviderRun {
        #if AGENT_TEST || AGENT_FIXTURE
        return AuthorizedProviderRun(consent: consent, configuration: { nil },
            keyLookup: { _, _ in nil }, transportFactory: { HTTPSRoundTripTransport() })
        #else
        return AuthorizedProviderRun(
            consent: consent,
            configuration: {
                guard let data = try? Data(contentsOf: storeURL) else { return nil }
                return try? JSONDecoder().decode(ProviderStoreV1.self, from: data)
            },
            keyLookup: { id, endpoint in
                let secretStore = KeychainStore()
                return ProviderStore.endpointBoundKey(secrets: secretStore, id: id, endpoint: endpoint)
            },
            transportFactory: { HTTPSRoundTripTransport() })
        #endif
    }
}

// MARK: - User-only per-run consent UI (bounded, scrollable, offscreen-testable)

private final class ProviderConsentDocument: NSView {
    override var isFlipped: Bool { true }
}

enum ProviderConsentLayout {
    /// Keep content within a bounded accessory even for six long destination
    /// labels on a small display. Full strings remain in scrollable document views.
    static func viewport(available: NSSize) -> NSSize {
        NSSize(width: min(480, max(280, available.width - 140)),
               height: min(360, max(200, available.height - 300)))
    }

    static func readOnlyText(_ value: String, width: CGFloat, height: CGFloat, label: String) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        scroll.borderType = .bezelBorder
        let textWidth = max(60, scroll.contentSize.width)
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: textWidth, height: height))
        text.string = value
        text.isEditable = false
        text.isSelectable = true
        text.font = .systemFont(ofSize: 12)
        text.setAccessibilityLabel(label)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainerInset = NSSize(width: 6, height: 6)
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize = NSSize(width: max(40, textWidth-12), height: CGFloat.greatestFiniteMagnitude)
        if let manager = text.layoutManager, let container = text.textContainer {
            manager.ensureLayout(for: container)
            let used = manager.usedRect(for: container)
            text.setFrameSize(NSSize(width: textWidth, height: max(height, ceil(used.height)+20)))
        }
        scroll.documentView = text
        return scroll
    }

    static func summary(_ consent: ProviderRunConsent) -> String {
        let mode = consent.draft.oneTaskOverride != nil ? "One-task selected model (no fallback)"
            : (consent.compare ? "Advisory comparison (no actions)" : "Ordered fallback")
        return "\(mode) · up to \(consent.draft.routes.count) requests\n"
            + String(format: "Total local estimated USD ceiling: $%.4f\n", consent.costCapUSD)
            + "Local token hold: \(consent.tokenCap); up to \(ProviderRunDraft.maxOutputTokens) output tokens per request. No replay after uncertain failure. Provider billing can differ.\n\n"
            + (consent.compare ? "Each request includes a fixed role instruction; no model output is shared with other providers.\n\n" : "")
            + consent.draft.routes.enumerated().map {
                let role = consent.compare ? " · " + consent.roles[$0.offset].rawValue : ""
                let price = String(format: "$%.4f estimated/call", consent.pricesUSD[$0.offset])
                return "\($0.offset + 1). \($0.element.label)\(role)\n\(price)\n\($0.element.requestURL.absoluteString)"
            }.joined(separator: "\n\n")
            + "\n\nExact task text:\n" + consent.prompt
    }
}

/// Scrollable form. All fields are present even below the viewport, accessible
/// with scrolling and keyboard navigation. Constructor never prompts or sends.
final class ProviderConsentForm {
    let scroll: NSScrollView
    let document: NSView
    let exactPrompt: NSScrollView
    let prices: [NSTextField]
    let roles: [NSPopUpButton]
    let compare: NSButton
    let costField: NSTextField
    let routeLabels: [NSTextField]

    init(draft: ProviderRunDraft, prompt: String, viewport: NSSize) {
        scroll = NSScrollView(frame: NSRect(origin: .zero, size: viewport))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        scroll.borderType = .bezelBorder
        let doc = ProviderConsentDocument()
        document = doc
        let width = max(120, scroll.contentSize.width - 16)
        var y: CGFloat = 8
        func addLabel(_ value: String, weight: NSFont.Weight = .regular) -> NSTextField {
            let label = NSTextField(wrappingLabelWithString: value)
            label.font = .systemFont(ofSize: 12, weight: weight)
            label.lineBreakMode = .byCharWrapping
            label.maximumNumberOfLines = 0
            label.preferredMaxLayoutWidth = width
            label.setAccessibilityLabel(value)
            label.toolTip = value
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byCharWrapping
            let r = (value as NSString).boundingRect(with: CGSize(width: width-4, height: 10_000),
                options: [.usesLineFragmentOrigin,.usesFontLeading],
                attributes: [.font: label.font!, .paragraphStyle: paragraph])
            let height = max(18, ceil(r.height)+6)
            label.frame = NSRect(x: 8, y: y, width: width, height: height)
            doc.addSubview(label)
            y += height+4
            return label
        }
        _ = addLabel("Exact task text (including prior context)", weight: .semibold)
        exactPrompt = ProviderConsentLayout.readOnlyText(prompt, width: width, height: 105, label: "Exact text to be sent")
        exactPrompt.frame.origin = NSPoint(x: 8, y: y)
        document.addSubview(exactPrompt)
        y += 115
        var fields: [NSTextField] = [], popups: [NSPopUpButton] = [], labels: [NSTextField] = []
        _ = addLabel(draft.oneTaskOverride == nil ? "Possible destinations in order"
            : "Selected destination — one task only, no fallback", weight: .semibold)
        for (index, route) in draft.routes.enumerated() {
            labels.append(addLabel("\(index + 1). \(route.label)\n\(route.requestURL.absoluteString)", weight: .medium))
            _ = addLabel(route.planHost ? "USD estimate per call (0 only for plan quota)" : "USD estimate per call (required)")
            let field = NSTextField(string: route.planHost ? "0" : "")
            field.placeholderString = "Estimated USD"
            field.setAccessibilityLabel("Estimated USD for route \(index + 1)")
            field.frame = NSRect(x: 8, y: y, width: width, height: 24)
            document.addSubview(field)
            y += 29
            let role = NSPopUpButton()
            role.addItems(withTitles: index == 0 ? [ProviderAdvisoryRole.primary.rawValue]
                : [ProviderAdvisoryRole.reviewer.rawValue, ProviderAdvisoryRole.specialist.rawValue])
            if index > 1 { role.selectItem(at: 1) }
            role.setAccessibilityLabel("Comparison role for route \(index + 1) (used only when comparison selected)")
            role.frame = NSRect(x: 8, y: y, width: width, height: 24)
            document.addSubview(role)
            y += 34
            fields.append(field); popups.append(role)
        }
        prices = fields; roles = popups; routeLabels = labels
        compare = NSButton(checkboxWithTitle: "Compare models (advisory only)", target: nil, action: nil)
        compare.state = .off
        compare.isEnabled = draft.routes.count >= 2
        compare.toolTip = "Sends the exact task to each listed model with its selected advisory role; no desktop actions."
        compare.frame = NSRect(x: 8, y: y, width: width, height: 24)
        document.addSubview(compare); y += 29
        _ = addLabel("Total estimated USD cap (optional; blank uses sum)")
        costField = NSTextField(string: "")
        costField.placeholderString = "USD cap"
        costField.setAccessibilityLabel("Total estimated USD cap")
        costField.frame = NSRect(x: 8, y: y, width: width, height: 24)
        document.addSubview(costField); y += 34
        // Explicit key loop follows visual order through the scroll document.
        let controls: [NSView] = (zip(prices, roles).flatMap { [$0.0 as NSView, $0.1 as NSView] }) + [compare, costField]
        for (i, view) in controls.enumerated() where i+1 < controls.count { view.nextKeyView = controls[i+1] }
        document.frame = NSRect(x: 0, y: 0, width: width+16, height: y)
        scroll.documentView = document
    }

    func consent(draft: ProviderRunDraft, prompt: String) -> ProviderRunConsent? {
        let values = prices.compactMap { Double($0.stringValue.trimmingCharacters(in: .whitespaces)) }
        guard values.count == prices.count else { return nil }
        let total = values.reduce(0, +)
        let capText = costField.stringValue.trimmingCharacters(in: .whitespaces)
        guard let cap = capText.isEmpty ? total : Double(capText) else { return nil }
        let chosen = roles.compactMap { $0.titleOfSelectedItem.flatMap(ProviderAdvisoryRole.init(rawValue:)) }
        return ProviderRunConsent(draft: draft, pricesUSD: values, compare: compare.state == .on,
            costCapUSD: cap, prompt: prompt, roles: chosen)
    }
}

enum ProviderRunConsentUI {
    /// Same confirmation object QA can inspect offscreen, without running it.
    static func makeConfirmation(_ consent: ProviderRunConsent, viewport: NSSize) -> NSAlert {
        let confirmation = NSAlert()
        confirmation.messageText = "Authorize this one text-only run?"
        confirmation.informativeText = (consent.draft.oneTaskOverride == nil
            ? "Review every possible destination, the local estimated USD cap, and task text below."
            : "One-task model override: only this selected provider and model, no fallbacks or comparison. Review the exact destination, local estimated USD cap and task text.")
            + " Scroll to read the full details. Only clicking Authorize once sends."
        confirmation.accessoryView = ProviderConsentLayout.readOnlyText(ProviderConsentLayout.summary(consent),
            width: viewport.width, height: viewport.height, label: "Exact destinations, budget and task text")
        // Default action is Cancel; Return must never authorize a send.
        confirmation.addButton(withTitle: "Cancel")
        confirmation.addButton(withTitle: "Authorize once")
        confirmation.buttons.first?.keyEquivalent = "\r"
        confirmation.buttons.last?.keyEquivalent = ""
        return confirmation
    }

    static func ask(draft: ProviderRunDraft, prompt: String) -> ProviderRunConsent? {
        #if AGENT_TEST || AGENT_FIXTURE
        return nil
        #else
        guard ProviderRunDraft.reserveTokens(prompt: prompt) != nil else { return nil }
        let viewport = ProviderConsentLayout.viewport(available: NSScreen.main?.visibleFrame.size ?? NSSize(width: 620, height: 650))
        let form = ProviderConsentForm(draft: draft, prompt: prompt, viewport: viewport)
        let alert = NSAlert()
        alert.messageText = "Review AI providers"
        let explanation = "Your exact text may be sent to the listed HTTPS destinations. No screens, files or tools. Scroll to review all routes and enter a conservative USD estimate per call. Plan calls consume quota. Provider billing may differ from local estimates."
        alert.informativeText = explanation
        alert.addButton(withTitle: "Review limits…")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.keyEquivalent = ""
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        alert.accessoryView = form.scroll
        while alert.runModal() == .alertFirstButtonReturn {
            guard let consent = form.consent(draft: draft, prompt: prompt) else {
                // Preserves all entered values and lets the user correct a
                // malformed price/budget or Cancel. No provider request yet.
                alert.informativeText = "Check all route prices and the total cap. Non-plan routes need a positive USD estimate. Only opted-in providers can use paid estimates.\n\n" + explanation
                continue
            }
            return makeConfirmation(consent, viewport: viewport).runModal() == .alertSecondButtonReturn ? consent : nil
        }
        return nil
        #endif
    }
}
