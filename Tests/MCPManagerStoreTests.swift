import Foundation

final class FixtureVault: MCPSecretVault {
    var keys:[String:String]=[:]
    var writes=0, removals=0
    var deny=false
    func save(_ secret:String, account:String)->Bool {
        writes+=1
        guard !deny else { return false }
        keys[account]=secret; return true
    }
    func remove(account:String)->Bool {
        removals+=1
        guard !deny else { return false }
        keys[account]=nil; return true
    }
}

@main struct MCPManagerStoreTests {
    static func main() throws {
        var passes=0, fails=0
        func check(_ condition:Bool,_ title:String) {
            print("\(condition ? "PASS":"FAIL") \(title)")
            if condition { passes+=1 } else { fails+=1 }
        }
        func deny(_ title:String,_ action:() throws -> Void) {
            do { try action(); check(false,title) } catch { check(true,title) }
        }
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("mcp-fixture-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let vault=FixtureVault()
        let store=MCPManagerStore(directory:dir)
        let editor=MCPConfigurationEditor(store:store,vault:vault)
        check(editor.profiles.isEmpty && !FileManager.default.fileExists(atPath:dir.path),"opening empty is read-only")
        let read=MCPUserScope(mode:.readOnly,toolNames:["status"])
        check(read.permits(tool:"status",effect:.readOnly),"read-only exact tool")
        check(!read.permits(tool:"status",effect:.sideEffecting),"read-only blocks mutation")
        check(!read.permits(tool:"other",effect:.readOnly),"unknown tool blocked")
        check(!MCPUserScope(mode:.reviewMutations,toolNames:[]).permits(tool:"all",effect:.sideEffecting),"empty allow-list blocks")
        deny("malformed allow-list") { _=try editor.add(label:"Bad",endpoint:.https(url:"https://mcp.example.test/mcp",requiresCredential:false),scope:.init(mode:.readOnly,toolNames:["*"])) }
        deny("reject credential in URL") { _=try editor.add(label:"Bad",endpoint:.https(url:"https://a:b@mcp.example.test/mcp",requiresCredential:false),scope:read) }
        deny("reject probable secret in label") { _=try editor.add(label:"token=fixture-secret",endpoint:.https(url:"https://mcp.example.test/mcp",requiresCredential:false),scope:read) }
        deny("reject shell") { _=try editor.add(label:"Bad",endpoint:.stdio(executable:"/bin/sh",script:nil),scope:read) }
        let remote=try editor.add(label:"Review server",endpoint:.https(url:"https://mcp.example.test/mcp",requiresCredential:true),scope:read)
        check(!remote.enabled && editor.health(id:remote.id) == .disabled,"new disabled")
        check(vault.writes==0 && vault.removals==0,"no automatic credential operations")
        check(remote.keychainAccount?.contains(remote.id.uuidString.lowercased())==true,"opaque profile-bound key reference")
        let unconfirmedPlan=try editor.testPlan(id:remote.id,revision:remote.revision)
        check(unconfirmedPlan.status.contains("Disabled") && unconfirmedPlan.steps.last?.contains("No process, network") == true,"review-only plan")
        deny("enable requires confirmation") { try editor.setEnabled(id:remote.id,revision:remote.revision,enabled:true,userConfirmed:false) }
        try editor.setEnabled(id:remote.id,revision:remote.revision,enabled:true,userConfirmed:true)
        var saved=editor.profiles.first!
        check(saved.enabled && saved.revision != remote.revision && editor.health(id:remote.id) == .notConnected,"enable changes revision not connected")
        deny("stale form edit blocked") { _=try editor.edit(id:saved.id,revision:remote.revision,label:"old",endpoint:saved.endpoint,scope:read,confirmedRemoveOldKey:true) }
        deny("credential requires explicit consent") {try editor.saveCredential(id:saved.id,revision:saved.revision,secret:"fixture-secret",userConfirmed:false)}
        check(vault.writes==0,"no secret write without consent")
        let before=saved.revision
        try editor.saveCredential(id:saved.id,revision:saved.revision,secret:"fixture-secret",userConfirmed:true)
        saved=editor.profiles.first!
        check(!saved.enabled && saved.revision != before,"credential rotation disables and changes revision")
        check(vault.keys[saved.keychainAccount!] == "fixture-secret","secret only fixture vault")
        let json=String(data:try Data(contentsOf:store.file),encoding:.utf8)!
        check(!json.contains("fixture-secret"),"no raw credential in config")
        check(!json.contains("permit") && !json.contains("catalogue"),"no live grants serialized")
        let mode=(try FileManager.default.attributesOfItem(atPath:store.file.path)[.posixPermissions] as? NSNumber)?.intValue
        check(mode==0o600,"private file mode")
        let restarted=MCPConfigurationEditor(store:MCPManagerStore(directory:dir),vault:vault)
        check(restarted.profiles==editor.profiles && restarted.scope(for:saved.id)==read,"persist exact profile/scope")
        check(restarted.health(id:saved.id) == .disabled,"restart does not connect")
        let local=try editor.add(label:"Local reviewed",endpoint:.stdio(executable:"/opt/fixture/mcp",script:"/opt/fixture/script"),scope:.init())
        let localPlan=try editor.testPlan(id:local.id,revision:local.revision)
        check(localPlan.steps.contains{$0.contains("pinned")}, "stdio plan pins executable")
        check(local.keychainAccount==nil,"stdio has no credential reference")
        let endpoint=MCPEndpoint.https(url:"https://other.example.test/mcp",requiresCredential:true)
        deny("change credential-bound origin requires removal approval") { _=try editor.edit(id:saved.id,revision:saved.revision,label:saved.label,endpoint:endpoint,scope:read,confirmedRemoveOldKey:false) }
        check(vault.removals==0,"no removal without approval")
        let old=saved.keychainAccount!
        let updated=try editor.edit(id:saved.id,revision:saved.revision,label:saved.label,endpoint:endpoint,scope:.init(mode:.reviewMutations,toolNames:["draft"]),confirmedRemoveOldKey:true)
        check(updated.keychainAccount != old && vault.keys[old]==nil && !updated.enabled,"endpoint isolated old key removed")
        check(editor.scope(for:updated.id)?.permits(tool:"draft",effect:.sideEffecting)==true,"mutation policy still explicit upper bound")
        deny("delete no consent") {try editor.remove(id:updated.id,revision:updated.revision,userConfirmed:false)}
        try editor.remove(id:updated.id,revision:updated.revision,userConfirmed:true)
        check(editor.profiles.count==1 && editor.scope(for:updated.id)==nil,"delete exact profile+scope")
        check(editor.profiles.first?.id==local.id,"unrelated profile remains")
        try Data("not valid".utf8).write(to:store.file)
        let bad=MCPConfigurationEditor(store:MCPManagerStore(directory:dir),vault:vault)
        check(bad.settingsError != nil,"corrupt fails closed")
        deny("corrupt never overwritten") {_=try bad.add(label:"New",endpoint:local.endpoint,scope:.init())}
        check(String(data:try Data(contentsOf:store.file),encoding:.utf8)=="not valid","corrupt bytes preserved")
        print("PASS=\(passes) FAIL=\(fails)")
        exit(fails==0 ? 0:1)
    }
}
