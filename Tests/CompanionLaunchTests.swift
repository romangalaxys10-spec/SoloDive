import Foundation
import AppKit

@main
enum CompanionLaunchTests {
    static func main() {
        typealias P = CompanionLaunchPolicy
        var pass = 0
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool) {
            if ok { pass += 1; print("PASS \(name)") }
            else { failures.append(name); print("FAIL \(name)") }
        }
        let agent = P.Identity(pid: 11, bundleID: P.agentID, path: "/Applications/Agent!.app")
        let second = P.Identity(pid: 12, bundleID: P.agentID, path: "/Applications/Agent S.app")
        let bubble = P.Identity(pid: 20, bundleID: P.bubbleID, path: P.bubblePath)
        let old = P.Identity(pid: 21, bundleID: "local.opensky.agent-bubble", path: "/old.app")
        let wrongBubble = P.Identity(pid: 20, bundleID: P.bubbleID, path: "/tmp/fake.app")
        let wrong = P.Identity(pid: 11, bundleID: "com.other", path: "/elsewhere")
        let disk: (URL)->String? = { $0.path == P.agentPaths[0] ? P.agentID : ($0.path == P.bubblePath ? P.bubbleID : nil) }
        func plan(_ running: [P.Identity], _ held: Bool = false, _ intent: P.Intent = .background, id: String = P.agentID) -> P.Decision {
            P.decide(expectedID: id, paths: id == P.agentID ? P.agentPaths : [P.bubblePath],running: running,held: held,intent: intent,bundleIDAt: disk)
        }
        check("cold agent background strictly blocked",plan([]) == .blocked("agent-cold-launch-requires-user-open"))
        check("explicit user open can request cold Agent launch",plan([],false,.explicitOpen) == .launch(URL(fileURLWithPath:P.agentPaths[0]),activates:true))
        check("reuse no launch and no activation",plan([agent]) == .reuse(agent.pid,activates:false))
        check("explicit open activates",plan([agent],false,.explicitOpen) == .reuse(agent.pid,activates:true))
        check("duplicate agent blocked",plan([agent,second]) == .blocked("ambiguous-running-instance"))
        check("hold cold blocked",plan([],true) == .blocked("held"))
        check("hold reuse blocked",plan([agent],true) == .blocked("held"))
        check("hold explicit blocked",plan([agent],true,.explicitOpen) == .blocked("held"))
        check("wrong disk bundle blocked",P.decide(expectedID:P.agentID,paths:P.agentPaths,running:[],held:false,intent:.explicitOpen,bundleIDAt:{_ in "other"}) == .blocked("application-not-found-or-wrong-id"))
        check("ambiguous disk blocked",P.decide(expectedID:P.agentID,paths:P.agentPaths,running:[],held:false,intent:.explicitOpen,bundleIDAt:{_ in P.agentID}) == .blocked("ambiguous-installed-application"))
        check("cold bubble background",plan([],id:P.bubbleID) == .launch(URL(fileURLWithPath:P.bubblePath),activates:false))
        check("legacy running blocks cold launch",plan([old],id:P.bubbleID) == .blocked("legacy-companion-running"))
        check("legacy running blocks send even with new",plan([old,bubble],id:P.bubbleID) == .blocked("legacy-companion-running"))
        check("wrong path rejected",plan([wrongBubble],id:P.bubbleID) == .blocked("wrong-application-path"))
        check("pinned bubble reused",plan([bubble],id:P.bubbleID) == .reuse(bubble.pid,activates:false))
        check("background actual open config", !P.configuration(activates:false).activates && !P.configuration(activates:false).createsNewApplicationInstance)
        check("explicit actual config",P.configuration(activates:true).activates)
        check("exact callback accepted",P.verifiedRunning(expectedID:P.agentID,pid:agent.pid,running:[agent],held:false))
        check("hold after callback blocked",!P.verifiedRunning(expectedID:P.agentID,pid:agent.pid,running:[agent],held:true))
        check("PID reuse other app blocked",!P.verifiedRunning(expectedID:P.agentID,pid:agent.pid,running:[wrong],held:false))
        check("duplicate after launch blocked",!P.verifiedRunning(expectedID:P.agentID,pid:agent.pid,running:[agent,second],held:false))
        check("legacy after launch blocks",!P.verifiedRunning(expectedID:P.bubbleID,pid:bubble.pid,running:[bubble,old],held:false))
        check("new exact reply target accepted",P.acceptsShowReply(receiverID:P.bubbleID,receiverPID:20,targetID:P.bubbleID,targetPID:20,held:false))
        check("legacy receiver refused",!P.acceptsShowReply(receiverID:old.bundleID,receiverPID:21,targetID:P.bubbleID,targetPID:21,held:false))
        check("legacy untargeted broadcast refused",!P.acceptsShowReply(receiverID:P.bubbleID,receiverPID:20,targetID:nil,targetPID:nil,held:false))
        check("stale target PID refused",!P.acceptsShowReply(receiverID:P.bubbleID,receiverPID:20,targetID:P.bubbleID,targetPID:22,held:false))
        check("held receiver refused",!P.acceptsShowReply(receiverID:P.bubbleID,receiverPID:20,targetID:P.bubbleID,targetPID:20,held:true))
        check("namespace distinct from old",P.showReplyName.rawValue != "local.opensky.agent-bubble.showLastReply")
        check("unchanged front accepted",P.focusPreserved(before:"editor",after:"editor"))
        check("unexpected backend activation rejected",!P.focusPreserved(before:"editor",after:P.agentID))
        check("unknown focus rejected",!P.focusPreserved(before:nil,after:nil))
        // Mock launch/open contract executes the real decisions: no NSWorkspace calls.
        var launches = 0, activations = 0, ipcs = 0
        func perform(_ d: P.Decision, callbackApps: [P.Identity], held: Bool = false) {
            switch d {
            case .launch(_,let acts):
                launches += 1; if acts { activations += 1 }
                if P.verifiedRunning(expectedID:P.bubbleID,pid:bubble.pid,running:callbackApps,held:held) { ipcs += 1 }
            case .reuse(let pid,let acts):
                if acts { activations += 1 }
                if P.verifiedRunning(expectedID:P.bubbleID,pid:pid,running:callbackApps,held:held) { ipcs += 1 }
            case .blocked: break
            }
        }
        perform(plan([],id:P.bubbleID),callbackApps:[bubble],held:true)
        check("cold launch only, new hold no IPC",launches == 1 && activations == 0 && ipcs == 0)
        perform(plan([old],id:P.bubbleID),callbackApps:[old])
        check("old receiver zero launch/IPC",launches == 1 && ipcs == 0)
        perform(plan([bubble],id:P.bubbleID),callbackApps:[bubble])
        check("exact reuse single IPC no activation",launches == 1 && ipcs == 1 && activations == 0)
        perform(plan([],id:P.bubbleID),callbackApps:[wrongBubble])
        check("unexpected launched path zero new IPC",launches == 2 && ipcs == 1)
        // Production callsite guard checks: no hidden runtime app actions from polling.
        let cursor = (try? String(contentsOfFile:"Sources/Cursor/main.swift",encoding:.utf8)) ?? ""
        let body = (try? String(contentsOfFile:"Sources/Bubble/AgentSBubble.swift",encoding:.utf8)) ?? ""
        check("cursor no auto-hide",!cursor.isEmpty && !cursor.contains(".hide()") && !cursor.contains("scheduleHideAgent"))
        check("source new target-pid IPC",cursor.contains("postShowReply(to:") && cursor.contains("targetPID"))
        check("source receiver validates target",body.contains("CompanionLaunchPolicy.acceptsShowReply("))
        check("source no backend task cold launch",!body.contains("case .launch(let url, false) = plan") && body.contains("guard freshUpstreamAvailability() == .idle") && body.contains("No automatic cold launch"))
        check("explicit menu warning in both",body.contains("CompanionLaunchPolicy.confirmColdAgentOpen()") && cursor.contains("CompanionLaunchPolicy.confirmColdAgentOpen()"))
        check("passive hover does not make key",body.contains("} else {\n            panel.orderFrontRegardless()"))
        check("startup collapse without activation",body.contains("startAccessibilitySelfDetect()\n        collapseIsland()\n        panel.orderFrontRegardless()"))
        print("PASS=\(pass) FAIL=\(failures.count) \(failures)")
        exit(failures.isEmpty ? 0 : 1)
    }
}
