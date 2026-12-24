import Foundation

// ProviderReadiness — LANE-WIRE sprint 5 B (offline only).
//
// Safety posture (do not weaken):
// - Pure mapping from actual store state + EndpointPolicy + approved + costCap
//   + hasKey + transport kind. No network. No URLSession. No key is read into
//   a log or a pasteboard. No spend.
// - Live disabled (only transport is LiveTransportStub) is NEVER `.ready`.
//   That case is `.blocked(reason: "live disabled")`.
// - An injected OfflineTransport MAY be `.ready` when consent, key and a
//   positive finite per-run budget cap are complete. It still cannot reach
//   the network.
// - A checkbox alone is not consent. Readiness requires the same contracts
//   RouteEngine enforces: parsed https, exact approved endpoint+model,
//   plan-host exact or both opt-ins, key present, costCap policy.
// - Revocation (disable, drop opt-in, drop key, drop approval, drop cap)
//   flips the value on the next evaluation against the same store. The
//   computed API does not wait for a table reload.

/// How the runtime would actually send. Derived from the wired transport,
/// never from a wish or a checkbox.
enum ProviderTransportKind: Equatable {
    /// No runtime wired. Settings can still show configuration gaps.
    case unwired
    /// SoloDiveRuntime.live(store:). Fail-closed stub. Never `.ready`.
    case liveStub
    /// SoloDiveRuntime.offline(store:transport:). OfflineTransport injected.
    case offlineInjected
    /// Any other Transport (including a live HTTPS sender). Fail-closed.
    case unsupported
}

enum ProviderReadiness: Equatable {
    case ready
    case missingConsent
    case missingBudgetCap
    case missingKey
    case offline
    case blocked(reason: String)

    /// Readiness column text. Text is the accessible signal, not color.
    /// These six strings are the contract with the settings table.
    var columnText: String {
        switch self {
        case .ready: return "Ready"
        case .missingConsent: return "Needs consent"
        case .missingBudgetCap: return "Cap required"
        case .missingKey: return "Key missing"
        case .offline: return "Offline"
        case .blocked: return "Blocked"
        }
    }

    /// True only when an offline-injected, consented, keyed, capped route
    /// may be attempted by RouteEngine. Live stub and unwired are not usable.
    var isRouteUsable: Bool {
        if case .ready = self { return true }
        return false
    }

    /// Canonical live-disabled reason. Do not invent a friendlier string.
    static let liveDisabledReason = "live disabled"

    /// Transport kind actually wired into `runtime`. Fail-closed on unknown.
    static func transportKind(_ runtime: SoloDiveRuntime?) -> ProviderTransportKind {
        guard let rt = runtime else { return .unwired }
        if rt.route.transport is LiveTransportStub { return .liveStub }
        if rt.route.transport is OfflineTransport { return .offlineInjected }
        return .unsupported
    }

    /// The per-run cost cap RouteEngine will actually use. 0 = unset.
    /// This is a per-run cap, not a monthly cap.
    static func costCap(_ runtime: SoloDiveRuntime?) -> Double {
        runtime?.route.costCap ?? 0
    }

    /// Pure mapping. Same module as EndpointPolicy / ProviderProfile, so the
    /// contracts are the live ones, not a copy.
    static func evaluate(
        enabled: Bool,
        endpoint: String,
        model: String?,
        paidOptIn: Bool,
        externalOptIn: Bool,
        hasKey: Bool,
        isApproved: Bool,
        costCap: Double,
        transport: ProviderTransportKind
    ) -> ProviderReadiness {
        // Configuration first so the settings table stays actionable.
        // A live-stub runtime with a missing key still shows the key gap;
        // a complete profile on a live stub can never become `.ready`.
        guard enabled else { return .missingConsent }
        guard let model, !model.isEmpty else { return .missingConsent }
        guard hasKey else { return .missingKey }
        guard let ep = EndpointPolicy.parse(endpoint) else {
            return .blocked(reason: "unparsed or insecure endpoint")
        }
        guard isApproved else { return .missingConsent }
        let plan = EndpointPolicy.isPlanHost(ep.host)
        // Negative or non-finite cap is never a budget.
        guard costCap.isFinite, costCap >= 0 else { return .missingBudgetCap }
        if !plan {
            // RouteEngine refuses non-plan without both opt-ins and cap > 0.
            guard paidOptIn, externalOptIn else { return .missingConsent }
            guard costCap > 0 else { return .missingBudgetCap }
        }
        // Transport overlay. Live disabled is never `.ready`.
        switch transport {
        case .liveStub:
            return .blocked(reason: Self.liveDisabledReason)
        case .unwired:
            return .offline
        case .offlineInjected:
            return .ready
        case .unsupported:
            return .blocked(reason: "unsupported transport")
        }
    }

    /// Readiness of one profile using the actual store (key, approval of
    /// defaultModel or first model) plus the given cap and transport.
    static func evaluate(
        profile: ProviderProfile?,
        store: ProviderStore,
        costCap: Double,
        transport: ProviderTransportKind
    ) -> ProviderReadiness {
        guard let p = profile else { return .blocked(reason: "profile missing") }
        let model = p.defaultModel ?? p.models.first
        let approved = model.map { store.isApproved(endpoint: p.endpoint, model: $0) } ?? false
        return evaluate(
            enabled: p.enabled,
            endpoint: p.endpoint,
            model: model,
            paidOptIn: p.paidOptIn,
            externalOptIn: p.externalOptIn,
            hasKey: store.hasKey(p.id),
            isApproved: approved,
            costCap: costCap,
            transport: transport
        )
    }

    /// Readiness of one explicit fallback pair. Uses the pair's model for
    /// approval, not the profile default. Missing profile is blocked, not ready.
    static func evaluate(
        pair: RoutePair,
        store: ProviderStore,
        costCap: Double,
        transport: ProviderTransportKind
    ) -> ProviderReadiness {
        guard let p = store.profile(pair.providerID) else {
            return .blocked(reason: "profile missing")
        }
        let approved = store.isApproved(endpoint: p.endpoint, model: pair.model)
        return evaluate(
            enabled: p.enabled,
            endpoint: p.endpoint,
            model: pair.model,
            paidOptIn: p.paidOptIn,
            externalOptIn: p.externalOptIn,
            hasKey: store.hasKey(p.id),
            isApproved: approved,
            costCap: costCap,
            transport: transport
        )
    }

    /// Order-preserving group summary of the explicit fallback chain.
    /// Adjacent pairs that share a provider are one group. Order is chain order.
    /// This is a summary, not a second source of truth: mutations still go
    /// through ProviderStore.setFallbacks on the ordered array.
    static func groupedChainSummary(_ fallbacks: [RoutePair], store: ProviderStore) -> String {
        guard !fallbacks.isEmpty else { return "empty chain" }
        var parts: [String] = []
        var i = 0
        while i < fallbacks.count {
            let id = fallbacks[i].providerID
            let name = store.profile(id)?.name ?? id
            var models: [String] = []
            while i < fallbacks.count, fallbacks[i].providerID == id {
                models.append(fallbacks[i].model)
                i += 1
            }
            parts.append("\(name): \(models.joined(separator: ", "))")
        }
        return parts.joined(separator: "  →  ")
    }
}
