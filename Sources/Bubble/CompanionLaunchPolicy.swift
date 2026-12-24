import Foundation
import AppKit

/// Pure launch/reuse decision shared by Bubble and Cursor. The caller supplies
/// observed identities and disk bundle metadata; tests inject them without
/// launching apps or observing the user's desktop.
struct CompanionLaunchPolicy {
    static let agentID = "Agent.app.toddbruss"
    static let bubbleID = "local.opensky.solo-dive-beta"
    static let cursorID = "com.local.agent-cursor-overlay"
    static let oldBubbleIDs: Set<String> = ["local.opensky.agent-bubble", "com.local.agent-s-bubble"]
    static let bubblePath = "/Applications/SoloDiveBeta-HELD-complete.app"
    static let agentPaths = ["/Applications/Agent!.app", "/Applications/Agent S.app"]
    static let showReplyName = Notification.Name("local.opensky.solo-dive-beta.showLastReply.v2")

    enum Intent { case background, explicitOpen }
    struct Identity: Equatable {
        let pid: pid_t
        let bundleID: String
        let path: String?
    }
    enum Decision: Equatable {
        case reuse(pid_t, activates: Bool)
        case launch(URL, activates: Bool)
        case blocked(String)
    }

    static func decide(expectedID: String, paths: [String], running: [Identity],
                       held: Bool, intent: Intent, bundleIDAt: (URL) -> String?) -> Decision {
        guard !held else { return .blocked("held") }
        if expectedID == bubbleID && running.contains(where: { oldBubbleIDs.contains($0.bundleID) }) {
            return .blocked("legacy-companion-running")
        }
        let expected = running.filter { $0.bundleID == expectedID }
        guard expected.count <= 1 else { return .blocked("ambiguous-running-instance") }
        let activates = intent == .explicitOpen
        if let app = expected.first {
            guard app.pid > 0 else { return .blocked("invalid-pid") }
            if expectedID == bubbleID, app.path != bubblePath { return .blocked("wrong-application-path") }
            return .reuse(app.pid, activates: activates)
        }
        // Pinned upstream resumes persisted AutoPilot sessions on launch.
        // A task/background request must never cold-start Agent!.
        if expectedID == agentID && intent != .explicitOpen {
            return .blocked("agent-cold-launch-requires-user-open")
        }
        let valid = paths.map { URL(fileURLWithPath: $0) }.filter { bundleIDAt($0) == expectedID }
        guard valid.count == 1, let url = valid.first else { return .blocked(valid.isEmpty ? "application-not-found-or-wrong-id" : "ambiguous-installed-application") }
        return .launch(url, activates: activates)
    }

    static func verifiedRunning(expectedID: String, pid: pid_t, running: [Identity], held: Bool) -> Bool {
        guard !held, pid > 0 else { return false }
        if expectedID == bubbleID && running.contains(where: { oldBubbleIDs.contains($0.bundleID) }) { return false }
        let exact = running.filter { $0.bundleID == expectedID }
        guard exact.count == 1, exact[0].pid == pid else { return false }
        return expectedID != bubbleID || exact[0].path == bubblePath
    }

    static func acceptsShowReply(receiverID: String?, receiverPID: pid_t, targetID: String?, targetPID: pid_t?, held: Bool) -> Bool {
        !held && receiverID == bubbleID && targetID == bubbleID && receiverPID > 0 && targetPID == receiverPID
    }

    static func focusPreserved(before: String?, after: String?) -> Bool {
        guard let before, let after else { return false }
        return before == after
    }

    /// Live adapters only read identity; no activation, hide, launch or IPC.
    static func observedRunning() -> [Identity] {
        NSWorkspace.shared.runningApplications.compactMap {
            guard !$0.isTerminated, let id = $0.bundleIdentifier else { return nil }
            return Identity(pid: $0.processIdentifier, bundleID: id, path: $0.bundleURL?.standardizedFileURL.path)
        }
    }

    static func bundleID(at url: URL) -> String? {
        Bundle(url: url)?.bundleIdentifier
    }

    /// Invoke only from an explicit Open Agent! menu action; never from
    /// a task, background callback, preflight or polling path.
    @MainActor static func confirmColdAgentOpen() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Open Agent!?"
        alert.informativeText = "Agent! may resume previously saved Auto-Pilot tasks when it opens. Review its existing task state before submitting anything new."
        alert.addButton(withTitle: "Open Agent!")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func configuration(activates: Bool) -> NSWorkspace.OpenConfiguration {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activates
        config.createsNewApplicationInstance = false
        return config
    }
}
