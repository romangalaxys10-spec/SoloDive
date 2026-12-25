// R03 independently implemented, opt-in native adapter.
// No LLM-driven actions, command execution, generic button presses, text writes,
// clipboard, global keys or mouse. Only explicit user-reviewed background app
// launch, read-only field metadata and app-local focus on a known text field.
import AppKit
import ApplicationServices
import CryptoKit
import Foundation

enum NativeScopeError: Error, Equatable {
    case invalidSelection, held, unknown, ambiguous, unavailable, wrongTarget
    case unsafeSurface, changed, alreadyUsed, noConsent, unsupported, uncertainEffect
}

enum NativeBrowserAddress {
    static func verifiedHTTPS(_ raw: String) -> URL? {
        guard raw.hasPrefix("https://"), raw.utf8.count <= 2048,
              raw.unicodeScalars.allSatisfy({ $0.isASCII && !CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0) }),
              !raw.utf8.contains(92), !raw.contains("@"),
              let c = URLComponents(string:raw), c.scheme == "https",
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              c.port == nil || c.port == 443,
              let rawHost = c.host, rawHost == rawHost.lowercased(), rawHost.utf8.count <= 253,
              !rawHost.hasSuffix("."), !rawHost.contains("%"), c.percentEncodedHost == rawHost,
              let decoded = raw.removingPercentEncoding,
              !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let url = c.url, url.absoluteString == raw else { return nil }
        let labels = rawHost.split(separator:".",omittingEmptySubsequences:false)
        guard labels.count >= 2, let tld = labels.last, tld.count >= 2,
              tld.allSatisfy({ $0.isASCII && $0.isLetter }),
              !["local","localhost","internal","lan","home","corp","test","invalid","example","onion"].contains(String(tld)),
              !labels.contains(where: { label in
                  label.isEmpty || label.utf8.count > 63 || label.hasPrefix("-") || label.hasSuffix("-") ||
                  label.hasPrefix("xn--") || !label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }) else { return nil }
        return url
    }
}

struct NativeProcessIdentity: Equatable {
    let bundleID: String
    let path: String
    let pid: pid_t
    let launchDate: Date
    var incarnation: UUID {
        let material = Data("\(bundleID)|\(path)|\(pid)|\(launchDate.timeIntervalSinceReferenceDate.bitPattern)".utf8)
        let h = Array(SHA256.hash(data: material))
        return UUID(uuid:(h[0],h[1],h[2],h[3],h[4],h[5],h[6],h[7],h[8],h[9],h[10],h[11],h[12],h[13],h[14],h[15]))
    }
}

struct ReviewedNativeApp: Equatable {
    // UI supplies this opaque one-use review, never model output or persistence.
    let approvalID: UUID
    let path: String
    let bundleID: String
    // A URL handoff approval is for this exact URL; app-only approval cannot
    // be upgraded into navigation or reused for a different address.
    let navigationURL: URL?
    init(approvalID:UUID,path:String,bundleID:String,navigationURL:URL? = nil) {
        self.approvalID=approvalID; self.path=path; self.bundleID=bundleID
        self.navigationURL=navigationURL
    }
    var valid: Bool {
        let url = URL(fileURLWithPath: path)
        let restricted: Set<String> = ["com.apple.loginwindow","com.apple.SecurityAgent","com.apple.authorizationhost",
            "com.apple.systempreferences","com.apple.Settings","com.apple.keychainaccess","com.apple.Terminal","com.apple.finder","Agent.app.toddbruss"]
        return !restricted.contains(bundleID) && !bundleID.isEmpty && bundleID.utf8.count <= 200 &&
            ["/Applications/", "/System/Applications/"].contains(where: { path.hasPrefix($0) }) &&
            url.pathExtension == "app" && url.standardizedFileURL.path == path &&
            url.resolvingSymlinksInPath().path == path &&
            !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

enum NativeLaunchResult: Equatable { case reused(NativeProcessIdentity), launched(NativeProcessIdentity), blocked(NativeScopeError) }

/// Actual OS callback, separate from timeout and terminal UI presentation.
/// Opaque local receipt for reviewing an uncertain launch after the worker
/// drained. Never use it to claim a prior cancellation succeeded.
struct NativeLaunchDrainReceipt: Equatable {
    fileprivate let approval: ReviewedNativeApp
    fileprivate let returned: NativeProcessIdentity?
}

struct NativeLaunchReconciliation: Equatable {
    fileprivate let receipt: NativeLaunchDrainReceipt
    let appPath: String
    let bundleID: String
    let running: NativeProcessIdentity?
    var summary: String {
        if let running {
            return "The reviewed app is currently running (PID \(running.pid)). The OS launch callback has returned."
        }
        return "The OS launch callback has returned. No matching app instance is currently observed."
    }
}

@MainActor protocol NativeWorkspaceProbing: AnyObject {
    func bundleID(at path: String) -> String?
    func running(expectedID: String) -> [NativeProcessIdentity]?
    func foregroundPID() -> pid_t?
    func openBackground(path: String, completion: @escaping @MainActor (NativeProcessIdentity?) -> Void)
    func openURLBackground(_ url: URL, path: String, completion: @escaping @MainActor (NativeProcessIdentity?) -> Void)
}

extension NativeWorkspaceProbing {
    // Legacy/mock implementations cannot silently fall back to an app launch.
    func openURLBackground(_ url: URL, path: String, completion: @escaping @MainActor (NativeProcessIdentity?) -> Void) {
        completion(nil)
    }
}

@MainActor final class NativeWorkspaceProbe: NativeWorkspaceProbing {
    static func identity(_ app: NSRunningApplication) -> NativeProcessIdentity? {
        guard !app.isTerminated, let id = app.bundleIdentifier,
              let path = app.bundleURL?.standardizedFileURL.path, let date = app.launchDate,
              app.processIdentifier > 0 else { return nil }
        return NativeProcessIdentity(bundleID:id,path:path,pid:app.processIdentifier,launchDate:date)
    }
    func bundleID(at path: String) -> String? { Bundle(url: URL(fileURLWithPath:path))?.bundleIdentifier }
    func running(expectedID: String) -> [NativeProcessIdentity]? {
        let matches = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated && $0.bundleIdentifier == expectedID }
        let identities = matches.compactMap(Self.identity)
        return identities.count == matches.count ? identities : nil
    }
    func foregroundPID() -> pid_t? {
        guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
              !["com.apple.loginwindow","com.apple.SecurityAgent","com.apple.authorizationhost",
                "com.apple.systempreferences","com.apple.Settings","com.apple.keychainaccess"].contains(id) else { return nil }
        return app.processIdentifier
    }
    func openBackground(path: String, completion: @escaping @MainActor (NativeProcessIdentity?) -> Void) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(at:URL(fileURLWithPath:path),configuration:config) { app,error in
            DispatchQueue.main.async { completion(error == nil ? app.flatMap(Self.identity) : nil) }
        }
    }
    func openURLBackground(_ url: URL, path: String, completion: @escaping @MainActor (NativeProcessIdentity?) -> Void) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.createsNewApplicationInstance = false
        NSWorkspace.shared.open([url], withApplicationAt:URL(fileURLWithPath:path),configuration:config) { app,error in
            DispatchQueue.main.async { completion(error == nil ? app.flatMap(Self.identity) : nil) }
        }
    }
}

@MainActor final class NativeLaunchExecutor {
    private let probe: NativeWorkspaceProbing
    private let held: () -> Bool
    private var consumed = Set<UUID>()
    private var inFlight = false
    private let scheduleTimeout: (@escaping @MainActor ()->Void)->Void
    init(probe: NativeWorkspaceProbing, held: @escaping () -> Bool,
         scheduleTimeout: @escaping (@escaping @MainActor ()->Void)->Void = { action in
             DispatchQueue.main.asyncAfter(deadline:.now()+10) { action() }
         }) {
        self.probe = probe; self.held = held; self.scheduleTimeout = scheduleTimeout
    }
    func launch(_ approved: ReviewedNativeApp,
                navigationURL: URL? = nil,
                onDrained: ((NativeLaunchDrainReceipt) -> Void)? = nil,
                completion: @escaping (NativeLaunchResult) -> Void) {
        guard !held() else { completion(.blocked(.held)); return }
        guard !inFlight, !consumed.contains(approved.approvalID), consumed.count < 256 else {
            completion(.blocked(.alreadyUsed)); return
        }
        guard approved.valid, approved.navigationURL?.absoluteString == navigationURL?.absoluteString,
              probe.bundleID(at:approved.path) == approved.bundleID else {
            completion(.blocked(.invalidSelection)); return
        }
        if let url = navigationURL {
            // The reviewed literal browser flow performs the full syntax check.
            // This action boundary additionally refuses arbitrary app targets,
            // non-HTTPS and embedded URL credentials; no generic URL dispatch.
            let allowed: [String:String] = [
                "com.google.Chrome":"/Applications/Google Chrome.app",
                "org.mozilla.firefox":"/Applications/Firefox.app",
                "com.microsoft.edgemac":"/Applications/Microsoft Edge.app",
                "com.brave.Browser":"/Applications/Brave Browser.app"
            ]
            guard allowed[approved.bundleID] == approved.path,
                  NativeBrowserAddress.verifiedHTTPS(url.absoluteString)?.absoluteString == url.absoluteString else {
                completion(.blocked(.invalidSelection)); return
            }
        }
        consumed.insert(approved.approvalID)
        guard let matching = probe.running(expectedID:approved.bundleID),
              matching.allSatisfy({$0.bundleID == approved.bundleID}) else {
            completion(.blocked(.unknown)); return
        }
        guard matching.count <= 1 else { completion(.blocked(.ambiguous)); return }
        if let prior = matching.first {
            guard prior.path == approved.path else { completion(.blocked(.wrongTarget)); return }
            if navigationURL == nil { completion(.reused(prior)); return }
        }
        guard let priorFront = probe.foregroundPID(), priorFront > 0, !held(),
              probe.bundleID(at:approved.path) == approved.bundleID else { completion(.blocked(.unknown)); return }
        // Fresh observation before one launch, no implicit retry even on error.
        guard probe.running(expectedID:approved.bundleID) == matching,
              probe.foregroundPID() == priorFront, !held(),
              probe.bundleID(at:approved.path) == approved.bundleID else {
            completion(.blocked(.changed)); return
        }
        inFlight = true
        var delivered = false
        var actualCallbackObserved = false
        scheduleTimeout { [weak self] in
            guard self != nil, !delivered else { return }
            delivered = true
            // Do not unlock on timeout; the actual launch may still be in flight.
            completion(.blocked(.uncertainEffect))
        }
        let callback: @MainActor (NativeProcessIdentity?) -> Void = { [weak self] returned in
            guard let self, !actualCallbackObserved else { return }
            actualCallbackObserved = true
            self.inFlight = false // actual launch completion, not timeout
            // Report a separate, exact, independently observable drain receipt.
            // This is not another terminal callback, retry, or false success.
            if self.probe.bundleID(at: approved.path) == approved.bundleID,
               let observed = self.probe.running(expectedID: approved.bundleID) {
                if let returned, returned.bundleID == approved.bundleID,
                   returned.path == approved.path, observed == [returned] {
                    onDrained?(NativeLaunchDrainReceipt(approval: approved, returned: returned))
                } else if returned == nil, observed.isEmpty {
                    // A failed/nil OS completion with no current matching app
                    // permits user review of absence, not a prior-effect claim.
                    onDrained?(NativeLaunchDrainReceipt(approval: approved, returned: nil))
                }
            }
            guard !delivered else { return }; delivered = true
            guard let returned, returned.bundleID == approved.bundleID, returned.path == approved.path,
                  matching.isEmpty || matching == [returned],
                  self.probe.running(expectedID:approved.bundleID) == [returned],
                  self.probe.foregroundPID() == priorFront, !self.held() else {
                completion(.blocked(.uncertainEffect)); return
            }
            completion(.launched(returned))
        }
        if let url = navigationURL {
            probe.openURLBackground(url,path:approved.path,completion:callback)
        } else {
            probe.openBackground(path:approved.path,completion:callback)
        }
    }

    /// Reobserve after actual OS callback and again after explicit user
    /// review. Unknown, replacement/relaunched app, or a changed path/identity
    /// refuses reconciliation. A timeout before callback has no receipt.
    func reconciliation(_ receipt: NativeLaunchDrainReceipt) -> NativeLaunchReconciliation? {
        let app = receipt.approval
        guard !inFlight, consumed.contains(app.approvalID), app.valid,
              probe.bundleID(at: app.path) == app.bundleID,
              let observed = probe.running(expectedID: app.bundleID), observed.count <= 1 else { return nil }
        if let now = observed.first {
            guard let returned = receipt.returned, now == returned,
                  now.path == app.path, now.bundleID == app.bundleID else { return nil }
        }
        return NativeLaunchReconciliation(receipt:receipt, appPath:app.path,
                                          bundleID:app.bundleID, running:observed.first)
    }
}

struct NativeFieldSnapshot: Equatable {
    let observation: CapabilityObservation
    let role: String
    let focused: Bool
    let handle: UUID // transient, valid only in the in-process live adapter
}

/// Observe exactly the reviewed target. Never return the field's text/value.
@MainActor protocol NativeFieldProbing: AnyObject {
    func observe(_ target: CapabilityTarget) throws -> NativeFieldSnapshot
    func focus(_ snapshot: NativeFieldSnapshot) -> CapabilityOutcome
}

enum NativeFieldResult: Equatable {
    case inspected(role: String, focused: Bool)
    case focused
    case alreadyFocused
    case blocked(NativeScopeError)
}

/// Authority must be instantiated by an explicit review UI for the exact
/// action digest (not a general allow-all grant). Non-Codable; consumed once.
struct ReviewedFieldAction: Equatable {
    let approvalID: UUID
    let target: CapabilityTarget
    let kind: Kind
    enum Kind: String { case inspect, focus }
    let explicitConsent: Bool
}

@MainActor final class NativeFieldExecutor {
    private let probe: NativeFieldProbing
    private let held: () -> Bool
    private let now: () -> Date
    private var consumed = Set<UUID>()
    init(probe: NativeFieldProbing, held: @escaping ()->Bool, now: @escaping ()->Date = {Date()}) {
        self.probe = probe; self.held = held; self.now = now
    }
    func perform(_ action: ReviewedFieldAction) -> NativeFieldResult {
        guard !held() else { return .blocked(.held) }
        guard action.explicitConsent else { return .blocked(.noConsent) }
        guard !consumed.contains(action.approvalID), consumed.count < 256 else { return .blocked(.alreadyUsed) }
        guard action.target.valid, Set([action.target.windowID, action.target.surfaceID, action.target.elementID]).count == 3 else { return .blocked(.invalidSelection) }
        consumed.insert(action.approvalID)
        let effect: CapabilityActionEffect = action.kind == .focus ? .mutation : .readOnly
        let intent = CapabilityIntent(runID:action.approvalID,actionID:action.approvalID,target:action.target,
            effect:effect,actionDigest:"native-field-\(action.kind.rawValue)",allowedRoutes:[.scopedAX],
            explicitMutationConsent:action.explicitConsent,explicitRemoteMCPConsent:false)
        var planner = CapabilityPlanner(intent:intent)
        do {
            let before = try probe.observe(action.target)
            guard before.role == kAXTextFieldRole, before.observation.foregroundPID == action.target.pid else {
                return .blocked(.unsafeSurface)
            }
            let permit = try planner.plan(support:[CapabilitySupport(route:.scopedAX,availability:.supported,adapterID:"native-field-v1")],
                                          observation:before.observation,now:now())
            let fresh = try probe.observe(action.target)
            guard !held(), fresh.role == before.role, fresh.observation.foregroundPID == action.target.pid else {
                planner.hold(); return .blocked(.held)
            }
            try planner.consume(permit,fresh:fresh.observation,adapterID:"native-field-v1",now:now())
            if action.kind == .inspect {
                try planner.finish(permit,outcome:.verifiedApplied)
                return .inspected(role:fresh.role,focused:fresh.focused)
            }
            if fresh.focused {
                try planner.finish(permit,outcome:.verifiedApplied)
                return .alreadyFocused
            }
            let outcome = probe.focus(fresh)
            try planner.finish(permit,outcome:outcome)
            return outcome == .verifiedApplied ? .focused : .blocked(.uncertainEffect)
        } catch let err as NativeScopeError { return .blocked(err) }
        catch { return .blocked(.changed) }
    }
}

/// Live AX adapter. Generic surfaces lacking stable IDs are intentionally
/// unsupported. One exact foreground app/window/surface/field; no window title
/// heuristics, global input, permission request, tab switching or app activation.
@MainActor final class NativeAXFieldProbe: NativeFieldProbing {
    private let workspace: NativeWorkspaceProbing
    private let held: ()->Bool
    private let generation: ()->UInt64
    private let now: ()->Date
    private var last: (NativeFieldSnapshot, AXUIElement)?
    init(workspace: NativeWorkspaceProbing, held: @escaping ()->Bool,
         generation: @escaping ()->UInt64, now: @escaping ()->Date = {Date()}) {
        self.workspace = workspace; self.held = held; self.generation = generation; self.now = now
    }
    private func verifiedProcess(_ target: CapabilityTarget) -> Bool {
        guard let apps = workspace.running(expectedID:target.bundleID) else { return false }
        return apps.count == 1 && apps[0].pid == target.pid && apps[0].incarnation == target.processIncarnation &&
            workspace.foregroundPID() == target.pid && !held()
    }
    private func attribute(_ e: AXUIElement, _ key: String) throws -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(e,key as CFString,&value)
        switch err {
        case .success: return value
        case .attributeUnsupported, .noValue: return nil
        default: throw NativeScopeError.unknown
        }
    }
    private func str(_ e: AXUIElement,_ key:String) throws -> String? {
        try attribute(e,key) as? String
    }
    private func bool(_ e:AXUIElement,_ key:String) throws -> Bool? {
        try attribute(e,key) as? Bool
    }
    private func list(_ e:AXUIElement,_ key:String) throws -> [AXUIElement] {
        guard let value = try attribute(e,key) else { return [] }
        guard let elements = value as? [AXUIElement] else { throw NativeScopeError.unknown }
        return elements
    }
    private func isUnsafe(_ role:String,_ subrole:String?) -> Bool {
        let prohibited: Set<String> = ["AXSheet","AXDialog","AXSystemDialog","AXSecureTextField","AXPopover","AXWebArea","AXMenu","AXMenuBar"]
        return prohibited.contains(role) || subrole.map(prohibited.contains) == true
    }
    func observe(_ target: CapabilityTarget) throws -> NativeFieldSnapshot {
        last = nil
        let forbidden = ["com.apple.keychainaccess","com.apple.Terminal","com.apple.finder","com.apple.loginwindow"]
        guard target.valid, !forbidden.contains(target.bundleID), AXIsProcessTrusted(), verifiedProcess(target) else {
            throw NativeScopeError.unsafeSurface
        }
        let start = now()
        let gen = generation()
        let root = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(root, 0.1)
        let windows = try list(root,kAXWindowsAttribute)
        // Reject ambiguous windows and all modal/incomplete surfaces. More than
        // one open window needs a dedicated application-specific adapter.
        guard windows.count == 1, let win = windows.first,
              let focusedWindow = try attribute(root,kAXFocusedWindowAttribute),
              CFEqual(focusedWindow,win),
              try str(win,kAXRoleAttribute) == kAXWindowRole,
              try str(win,kAXSubroleAttribute) == kAXStandardWindowSubrole,
              try str(win,kAXIdentifierAttribute) == target.windowID,
              try bool(win,kAXModalAttribute) != true else { throw NativeScopeError.ambiguous }
        var nodes = 0
        var surfaceCount = 0
        var matches: [AXUIElement] = []
        var seen: [AXUIElement] = []
        func walk(_ node:AXUIElement,depth:Int,inside:Bool) throws {
            guard depth <= 10, nodes < 160, now().timeIntervalSince(start) <= 0.4,
                  !seen.contains(where:{ CFEqual($0,node) }) else { throw NativeScopeError.unknown }
            nodes += 1; seen.append(node)
            guard let role = try str(node,kAXRoleAttribute), !role.isEmpty else { throw NativeScopeError.unknown }
            let subrole = try str(node,kAXSubroleAttribute)
            guard !isUnsafe(role,subrole), try bool(node,kAXModalAttribute) != true else {
                throw NativeScopeError.unsafeSurface
            }
            let id = try str(node,kAXIdentifierAttribute)
            let isSurface = id == target.surfaceID && node != win
            if isSurface { surfaceCount += 1 }
            let within = inside || isSurface
            if within && id == target.elementID {
                guard role == kAXTextFieldRole, subrole != "AXSecureTextField",
                      try bool(node,kAXEnabledAttribute) == true else { throw NativeScopeError.unsupported }
                matches.append(node)
            }
            for child in try list(node,kAXChildrenAttribute) {
                try walk(child,depth:depth+1,inside:within)
            }
        }
        try walk(win,depth:0,inside:false)
        guard let focusedUI = try attribute(root,kAXFocusedUIElementAttribute),
              seen.contains(where:{CFEqual($0,focusedUI)}),
              let focusedWindowAgain = try attribute(root,kAXFocusedWindowAttribute),
              CFEqual(focusedWindowAgain,win) else { throw NativeScopeError.unsafeSurface }
        guard surfaceCount == 1, matches.count == 1, let element = matches.first,
              let focused = try bool(element,kAXFocusedAttribute),
              verifiedProcess(target), generation() == gen,
              now().timeIntervalSince(start) <= 0.4 else { throw NativeScopeError.ambiguous }
        let observation = CapabilityObservation(target:target,observationID:UUID(),observedAt:now(),
            uiGeneration:gen,foregroundPID:target.pid,uniqueTarget:true,blockedByModalOrSystemUI:false,
            appScoped:true,windowFrame:nil,actionFrame:nil,frameID:nil,displayID:nil)
        let snapshot = NativeFieldSnapshot(observation:observation,role:kAXTextFieldRole,focused:focused,handle:UUID())
        last = (snapshot,element)
        return snapshot
    }
    func focus(_ snapshot: NativeFieldSnapshot) -> CapabilityOutcome {
        let original = last; last = nil
        let target = snapshot.observation.target
        guard let original, original.0 == snapshot, verifiedProcess(target),
              snapshot.observation.uiGeneration == generation(),
              now().timeIntervalSince(snapshot.observation.observedAt) >= 0,
              now().timeIntervalSince(snapshot.observation.observedAt) <= 0.25,
              snapshot.role == kAXTextFieldRole else { return .verifiedNoEffect }
        let el = original.1
        do {
            guard try str(el,kAXRoleAttribute) == kAXTextFieldRole,
                  try str(el,kAXIdentifierAttribute) == target.elementID,
                  try str(el,kAXSubroleAttribute) != "AXSecureTextField",
                  try bool(el,kAXEnabledAttribute) == true, verifiedProcess(target) else {
                return .verifiedNoEffect
            }
        } catch { return .verifiedNoEffect }
        // Only scoped focus. Non-success is uncertain; never retry.
        let err = AXUIElementSetAttributeValue(el,kAXFocusedAttribute as CFString,kCFBooleanTrue)
        guard err == .success else { return .unknownEffect }
        do {
            guard verifiedProcess(target),
                  let focused = try bool(el,kAXFocusedAttribute), focused,
                  try str(el,kAXIdentifierAttribute) == target.elementID,
                  generation() == snapshot.observation.uiGeneration else { return .unknownEffect }
            let after = try observe(target)
            last = nil
            return after.focused && after.observation.target == target ? .verifiedApplied : .unknownEffect
        } catch { return .unknownEffect }
    }
}
