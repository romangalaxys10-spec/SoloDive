import AppKit
import ApplicationServices
import Foundation

/// Explicit, origin-bound Discord draft prefill, never Send.
/// No keyboard events, activation, fallback focus, or clipboard writes.
/// A title/placeholder/channel name alone is not identity. If the native app
/// cannot expose a canonical channel URL, current account proof, focused window
/// and unique composer, the caller must leave Copy as the only available action.
enum DiscordInsert {
    enum Outcome: Equatable {
        case inserted
        case alreadyPresent
        case existingDraftPreserved
        case notDiscord
        case noUniqueField
        case axFailed(String)
        case staleTarget
    }

    struct Route: Equatable {
        let guild: String  // "@me" denotes a DM route, not an account identifier.
        let channel: String

        static func parse(_ url: URL) -> Route? {
            guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  c.scheme == "https", c.host == "discord.com",
                  c.user == nil, c.password == nil, c.port == nil,
                  c.query == nil, c.fragment == nil else { return nil }
            let p = c.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
            guard p.count == 4, p[0].isEmpty, p[1] == "channels",
                  p[2] == "@me" || isSnowflake(String(p[2])),
                  isSnowflake(String(p[3])) else { return nil }
            return Route(guild: String(p[2]), channel: String(p[3]))
        }
    }

    static func isSnowflake(_ s: String) -> Bool {
        // Numeric positive UInt64, no path escapes / leading zero / Unicode digits.
        (17...20).contains(s.utf8.count) && s.first != "0"
            && s.utf8.allSatisfy { (48...57).contains($0) } && UInt64(s) != nil
    }

    static func accountID(fromProfileURL url: URL) -> String? {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme == "https", c.host == "discord.com", c.port == nil,
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil else { return nil }
        let p = c.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard p.count == 3, p[0].isEmpty, p[1] == "users", isSnowflake(String(p[2])) else { return nil }
        return String(p[2])
    }

    static func isDiscordBundle(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        return ["com.hnc.discord", "com.hnc.discordptb", "com.hnc.discordcanary"].contains(id)
    }

    struct Identity: Equatable {
        let bundleID: String
        let pid: pid_t
        let launchedAt: Date
        let bundlePath: String
        let executablePath: String
        let route: Route
        let accountID: String
        let windowTitle: String
        var valid: Bool {
            DiscordInsert.isDiscordBundle(bundleID) && pid > 0
                && !bundlePath.isEmpty && !executablePath.isEmpty
                && DiscordInsert.isSnowflake(accountID)
                && !windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (route.guild == "@me" || DiscordInsert.isSnowflake(route.guild))
                && DiscordInsert.isSnowflake(route.channel)
        }
    }

    /// Normalized read-only AX topology. Synthetic tests exercise the same
    /// selection code as the native observer; role/ancestry scope is mandatory.
    /// Only candidate control labels/URLs are read, never message bodies.
    struct Evidence<H: Hashable> {
        let handle: H
        let ancestors: Set<H>
        let role: String
        var subrole: String? = nil
        var nonModal: Bool? = true
        var labels: [String] = []
        var url: URL? = nil
        var valueWritable: Bool? = nil

        var normalizedLabels: [String] {
            labels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        }

        var safe: Bool {
            let blocked = Set(["AXSheet", "AXDialog", "AXAlert", "AXAlertDialog",
                               "AXPopover", "AXMenu", "AXSystemDialog", "AXLandmarkDialog"])
            return nonModal == true && !role.isEmpty && !blocked.contains(role)
                && (subrole == nil || !blocked.contains(subrole!))
        }
    }

    struct Selection<H: Hashable> {
        let route: Route
        let accountID: String
        let document: H
        let accountProof: H
        let composer: H
    }

    static func selectEvidence<H: Hashable>(_ nodes: [Evidence<H>], complete: Bool) -> Selection<H>? {
        guard complete, !nodes.isEmpty, nodes.allSatisfy({ $0.safe }) else { return nil }
        let all = Set(nodes.map(\.handle))
        guard all.count == nodes.count,
              nodes.allSatisfy({ !$0.ancestors.contains($0.handle) && $0.ancestors.isSubset(of: all) }) else { return nil }
        let docs = nodes.filter { $0.role == "AXWebArea" }
        guard docs.count == 1, let doc = docs.first, let docURL = doc.url,
              let route = Route.parse(docURL) else { return nil }
        let scoped = nodes.filter { $0.ancestors.contains(doc.handle) }
        let areas = scoped.filter { $0.role == "AXToolbar" && $0.normalizedLabels.contains("user area") }
        guard areas.count == 1, let area = areas.first else { return nil }
        // A malformed/unknown second candidate still makes proof ambiguous.
        let proofs = scoped.filter { n in
            n.ancestors.contains(area.handle) && n.role == "AXLink"
                && n.normalizedLabels.contains(where: { $0 == "current account" || $0 == "your profile" })
        }
        guard proofs.count == 1, let proof = proofs.first, let profileURL = proof.url,
              let account = accountID(fromProfileURL: profileURL) else { return nil }
        let fields = scoped.filter { n in
            n.role == "AXTextArea" && n.subrole != "AXSearchField" && n.subrole != "AXSecureText"
                && n.normalizedLabels.contains(where: { $0 == "message"
                    || $0.hasPrefix("message #") || $0.hasPrefix("message @") })
        }
        guard fields.count == 1, let field = fields.first, field.valueWritable == true else { return nil }
        return Selection(route: route, accountID: account, document: doc.handle,
                         accountProof: proof.handle, composer: field.handle)
    }

    /// Each snapshot must describe a fresh, uniquely resolved app/window,
    /// focused web document, account proof and composer. The adapter must not
    /// treat a read failure as empty, or a missing identity as a wildcard.
    struct Snapshot<Handle: Equatable>: Equatable {
        let identity: Identity
        let window: Handle
        let document: Handle
        let accountProof: Handle
        let composer: Handle
        let value: String
        let composerFocused: Bool
        func matchesOrigin(_ other: Self) -> Bool {
            identity.valid && other.identity.valid
                && identity == other.identity && window == other.window
                && document == other.document && accountProof == other.accountProof
                && composer == other.composer
        }
    }

    protocol Transport {
        associatedtype Handle: Equatable
        /// Read-only. Must resolve frontmost and fresh identity each time.
        func observe() -> Snapshot<Handle>?
        /// Set only the exact field from expected, with a fresh defensive
        /// compare of identity, field, focus, and current value before writing.
        /// Returns false when uncertain; no retries, focus, or keystrokes.
        func write(_ draft: String, expected: Snapshot<Handle>) -> Bool
    }

    /// In-memory only, not persisted or logged. Bound once to a run at its
    /// actual submission (not result/Copy time); expiration is fail-closed.
    struct Origin<Handle: Equatable> {
        let runID: String
        let capturedAt: Date
        let snapshot: Snapshot<Handle>
        static var ttl: TimeInterval { 600 }
        func isFresh(runID: String, now: Date) -> Bool {
            let age = now.timeIntervalSince(capturedAt)
            return !runID.isEmpty && self.runID == runID && age >= 0 && age <= Self.ttl
        }
    }

    /// Immutable result bound only by a verified correlated terminal source.
    /// A reopened, preflight, unowned, abandoned, or screen-only card has no
    /// insertion authority. UI token prevents a detached stale card callback.
    struct BoundDraft<Handle: Equatable> {
        let origin: Origin<Handle>
        let cardToken: UUID
        let draft: String
    }

    static func capture<T: Transport>(runID: String, at: Date = Date(), from transport: T)
      -> Origin<T.Handle>? {
        guard !runID.isEmpty, let snap = transport.observe(), snap.identity.valid else { return nil }
        return Origin(runID: runID, capturedAt: at, snapshot: snap)
    }

    static func bind<H>(origin: Origin<H>?, current: Snapshot<H>?, runID: String, activeRunID: String,
                       cardToken: UUID, draft: String, verifiedTerminal: Bool, now: Date = Date())
      -> BoundDraft<H>? {
        guard verifiedTerminal, let origin, let current, current.matchesOrigin(origin.snapshot),
              runID == activeRunID,
              origin.isFresh(runID: activeRunID, now: now),
              !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return BoundDraft(origin: origin, cardToken: cardToken, draft: draft)
    }

    /// Exact production transaction with an injectable read-only/set-value
    /// adapter. No retries. Never changes the focused app, focus, or clipboard.
    static func insert<T: Transport>(bound: BoundDraft<T.Handle>, activeRunID: String,
                                     cardToken: UUID, now: Date = Date(), using transport: T) -> Outcome {
        guard bound.cardToken == cardToken,
              bound.origin.isFresh(runID: activeRunID, now: now) else { return .staleTarget }
        guard !bound.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .axFailed("empty-draft")
        }
        guard let first = transport.observe() else { return .staleTarget }
        if let refusal = check(first, bound: bound) { return refusal }
        // New snapshot, not reused field/current app from a previous read.
        guard let final = transport.observe() else { return .staleTarget }
        if let refusal = check(final, bound: bound) { return refusal }
        guard final.matchesOrigin(first) else { return .staleTarget }
        guard transport.write(bound.draft, expected: final) else {
            // A failed set may be ambiguous. Never try again or claim success.
            return .axFailed("set-unconfirmed")
        }
        guard let after = transport.observe(), after.matchesOrigin(bound.origin.snapshot),
              after.composerFocused, after.value == bound.draft else {
            return .axFailed("readback-unconfirmed")
        }
        return .inserted
    }

    private static func check<H>(_ current: Snapshot<H>, bound: BoundDraft<H>) -> Outcome? {
        guard current.matchesOrigin(bound.origin.snapshot) else { return .staleTarget }
        guard current.composerFocused else { return .noUniqueField }
        if current.value == bound.draft { return .alreadyPresent }
        // Even whitespace is a user draft when entered into the composer.
        if !current.value.isEmpty { return .existingDraftPreserved }
        return nil
    }
}

/// Native AX route. This conservative observer requires capabilities that not
/// every Discord/Electron build exposes. Current-account proof must be a unique
/// profile link explicitly marked Current account / Your profile inside the
/// dedicated User area toolbar. Do not infer the current user from message
/// links or display names. If absent/ambiguous, observe() returns nil; only
/// Copy is offered. This contract is tested with synthetic snapshots, not a
/// claim that any particular installed Discord build exposes these attributes.
struct AXDiscordDraftTransport: DiscordInsert.Transport {
    struct Handle: Hashable {
        fileprivate let element: AXUIElement
        static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }

    typealias Snap = DiscordInsert.Snapshot<Handle>

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &ref) == .success else { return nil }
        return ref
    }

    private func axElement(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private func string(_ el: AXUIElement, _ name: String) -> String? {
        attribute(el, name) as? String
    }

    private func role(_ el: AXUIElement) -> String? { string(el, kAXRoleAttribute) }

    private func url(_ el: AXUIElement) -> URL? {
        if let url = attribute(el, kAXURLAttribute) as? URL { return url }
        if let s = string(el, kAXURLAttribute) { return URL(string: s) }
        return nil
    }

    private func labels(_ el: AXUIElement) -> [String] {
        [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { string(el, $0)?.lowercased() }
    }

    /// An AXModal attribute may be unsupported on standard elements. A
    /// transport failure or non-boolean value is not proof of absence.
    private func knownNonModal(_ el: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        let e = AXUIElementCopyAttributeValue(el, "AXModal" as CFString, &ref)
        if e == .attributeUnsupported || e == .noValue { return true }
        guard e == .success, let b = ref as? Bool else { return false }
        return !b
    }

    private struct Node {
        let element: AXUIElement
        let role: String
        let subrole: String?
        let ancestors: Set<Handle>
    }

    /// One bounded topology walk: no screenshots, no unrelated text/value
    /// reads. Same topology is reused for scoped selectors; do not walk large
    /// message lists repeatedly. Unexpected AX error/modal/excess => no proof.
    private func descendants(_ root: AXUIElement, deadline: UInt64) -> [Node]? {
        var pending: [(AXUIElement, Set<Handle>)] = [(root, [])]
        var visited = Set<Handle>()
        var out = [Node]()
        while let (el, ancestors) = pending.popLast() {
            let handle = Handle(element: el)
            if visited.contains(handle) {
                // Reused element with multiple parent paths is ambiguous.
                return nil
            }
            guard ancestors.count <= 24, visited.count < 1800,
                  DispatchTime.now().uptimeNanoseconds < deadline else { return nil }
            visited.insert(handle)
            guard let r = role(el), knownNonModal(el) else { return nil }
            var subRef: CFTypeRef?
            let subErr = AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &subRef)
            let sub: String?
            if subErr == .success {
                guard let value = subRef as? String else { return nil }
                sub = value
            } else if subErr == .attributeUnsupported || subErr == .noValue {
                sub = nil
            } else { return nil }
            let evidence = DiscordInsert.Evidence(handle: handle, ancestors: ancestors, role: r, subrole: sub)
            guard evidence.safe else { return nil }
            out.append(Node(element: el, role: r, subrole: sub, ancestors: ancestors))
            var ref: CFTypeRef?
            let e = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref)
            if e == .success {
                guard let children = ref as? [AXUIElement], pending.count + children.count < 1800 else { return nil }
                let parents = ancestors.union([handle])
                pending.append(contentsOf: children.reversed().map { ($0, parents) })
            } else if e != .attributeUnsupported && e != .noValue { return nil }
        }
        return out
    }

    func observe() -> Snap? {
        // A busy/complex accessibility tree must not stall the task UI.
        let deadline = DispatchTime.now().uptimeNanoseconds + 350_000_000
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication,
              !app.isTerminated, let bundle = app.bundleIdentifier,
              DiscordInsert.isDiscordBundle(bundle),
              let launched = app.launchDate,
              let bundlePath = app.bundleURL?.standardizedFileURL.path,
              let executablePath = app.executableURL?.standardizedFileURL.path else { return nil }
        let pid = app.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        // Per-app AX timeout is reduced for this client; never modify OS permissions.
        guard AXUIElementSetMessagingTimeout(axApp, 0.10) == .success else { return nil }
        // No first-window fallback: the actual focused window must be known.
        guard let win = axElement(attribute(axApp, kAXFocusedWindowAttribute)),
              role(win) == "AXWindow",
              string(win, kAXSubroleAttribute) == "AXStandardWindow",
              let title = string(win, kAXTitleAttribute), !title.isEmpty,
              let wins = attribute(axApp, kAXWindowsAttribute) as? [AXUIElement],
              wins.contains(where: { CFEqual($0, win) }),
              wins.allSatisfy({ role($0) == "AXWindow" && string($0, kAXSubroleAttribute) == "AXStandardWindow"
                  && knownNonModal($0) }),
              let tree = descendants(win, deadline: deadline) else { return nil }

        // Populate only scoped control metadata. The pure selector below,
        // not this read filter, is authoritative for uniqueness and identity.
        // Message body/profile links outside the account area are never read.
        let docs = tree.filter { $0.role == "AXWebArea" }
        guard docs.count == 1, let doc = docs.first?.element else { return nil }
        let docHandle = Handle(element: doc)
        let scoped = tree.filter { $0.ancestors.contains(docHandle) }
        let areaHandles = Set(scoped.filter {
            $0.role == "AXToolbar" && labels($0.element).contains("user area")
        }.map { Handle(element: $0.element) })
        var evidence: [DiscordInsert.Evidence<Handle>] = []
        for n in tree {
            guard DispatchTime.now().uptimeNanoseconds < deadline else { return nil }
            var item = DiscordInsert.Evidence(handle: Handle(element: n.element),
                ancestors: n.ancestors, role: n.role, subrole: n.subrole)
            if n.role == "AXWebArea" {
                item.url = url(n.element)
            } else if n.ancestors.contains(docHandle) {
                if n.role == "AXToolbar" {
                    item.labels = labels(n.element)
                } else if n.role == "AXLink", !n.ancestors.isDisjoint(with: areaHandles) {
                    item.labels = labels(n.element)
                    if item.normalizedLabels.contains(where: { $0 == "current account" || $0 == "your profile" }) {
                        item.url = url(n.element)
                    }
                } else if n.role == "AXTextArea" {
                    item.labels = labels(n.element) + [string(n.element, kAXPlaceholderValueAttribute) ?? ""]
                    var writable: DarwinBoolean = false
                    if AXUIElementIsAttributeSettable(n.element, kAXValueAttribute as CFString, &writable) == .success {
                        item.valueWritable = writable.boolValue
                    }
                }
            }
            evidence.append(item)
        }
        guard let choice = DiscordInsert.selectEvidence(evidence, complete: true) else { return nil }
        let field = choice.composer.element
        let proof = choice.accountProof.element
        let route = choice.route
        let account = choice.accountID
        guard let value = string(field, kAXValueAttribute) else { return nil }
        let focused = axElement(attribute(axApp, kAXFocusedUIElementAttribute))
        let focusOK = focused.map { CFEqual($0, field) } == true
            && attribute(field, kAXFocusedAttribute) as? Bool == true
        // Check frontmost and focused window again after traversal: a switch
        // during enumeration is not a valid snapshot.
        guard DispatchTime.now().uptimeNanoseconds < deadline,
              let last = NSWorkspace.shared.frontmostApplication,
              last.bundleIdentifier == bundle, last.processIdentifier == pid,
              last.launchDate == launched,
              last.bundleURL?.standardizedFileURL.path == bundlePath,
              last.executableURL?.standardizedFileURL.path == executablePath,
              let lastWindow = axElement(attribute(axApp, kAXFocusedWindowAttribute)),
              CFEqual(lastWindow, win) else { return nil }

        let identity = DiscordInsert.Identity(bundleID: bundle, pid: pid, launchedAt: launched,
            bundlePath: bundlePath, executablePath: executablePath, route: route, accountID: account, windowTitle: title)
        return Snap(identity: identity, window: Handle(element: win), document: Handle(element: doc),
                    accountProof: Handle(element: proof), composer: Handle(element: field),
                    value: value, composerFocused: focusOK)
    }

    func write(_ draft: String, expected: Snap) -> Bool {
        // Last defensive read just before one scoped AXValue write. AX has no
        // atomic CAS across an application's internal mutations: the user must
        // keep the verified composer focused. Never blindly retry a race.
        guard let fresh = observe(), fresh.matchesOrigin(expected),
              fresh.composerFocused, expected.composerFocused,
              fresh.value.isEmpty, expected.value.isEmpty,
              let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier == fresh.identity.bundleID,
              front.processIdentifier == fresh.identity.pid,
              front.launchDate == fresh.identity.launchedAt,
              front.bundleURL?.standardizedFileURL.path == fresh.identity.bundlePath,
              front.executableURL?.standardizedFileURL.path == fresh.identity.executablePath,
              let documentURL = url(fresh.document.element),
              DiscordInsert.Route.parse(documentURL) == fresh.identity.route,
              let profileURL = url(fresh.accountProof.element),
              DiscordInsert.accountID(fromProfileURL: profileURL) == fresh.identity.accountID,
              knownNonModal(fresh.window.element),
              let value = string(fresh.composer.element, kAXValueAttribute), value.isEmpty else { return false }
        let app = AXUIElementCreateApplication(fresh.identity.pid)
        guard let win = axElement(attribute(app, kAXFocusedWindowAttribute)),
              CFEqual(win, fresh.window.element),
              let focus = axElement(attribute(app, kAXFocusedUIElementAttribute)),
              CFEqual(focus, fresh.composer.element),
              attribute(fresh.composer.element, kAXFocusedAttribute) as? Bool == true,
              let last = NSWorkspace.shared.frontmostApplication,
              last.bundleIdentifier == fresh.identity.bundleID,
              last.processIdentifier == fresh.identity.pid,
              last.launchDate == fresh.identity.launchedAt,
              last.bundleURL?.standardizedFileURL.path == fresh.identity.bundlePath,
              last.executableURL?.standardizedFileURL.path == fresh.identity.executablePath,
              string(fresh.composer.element, kAXValueAttribute) == "" else { return false }
        return AXUIElementSetAttributeValue(fresh.composer.element,
                                           kAXValueAttribute as CFString,
                                           draft as CFTypeRef) == .success
    }
}
