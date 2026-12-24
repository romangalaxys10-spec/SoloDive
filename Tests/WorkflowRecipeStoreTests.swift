import Foundation
import AppKit
import SwiftUI
import ApplicationServices
import Darwin

@MainActor final class RecipeInspectProbe: NativeFieldProbing {
    var observations = 0
    var focusCalls = 0
    var weakTarget = false
    let now: Date
    init(now: Date) { self.now = now }
    func observe(_ target: CapabilityTarget) throws -> NativeFieldSnapshot {
        observations += 1
        let observation = CapabilityObservation(target: target, observationID: UUID(), observedAt: now,
            uiGeneration: 1, foregroundPID: target.pid, uniqueTarget: !weakTarget,
            blockedByModalOrSystemUI: false, appScoped: true,
            windowFrame: CapabilityFrame(x: 0,y: 0,width: 500,height: 400),
            actionFrame: CapabilityFrame(x: 20,y: 20,width: 100,height: 30), frameID: UUID(),displayID: 1)
        return NativeFieldSnapshot(observation: observation, role: kAXTextFieldRole, focused: false, handle: UUID())
    }
    func focus(_ snapshot: NativeFieldSnapshot) -> CapabilityOutcome { focusCalls += 1; return .verifiedApplied }
}

@main @MainActor struct WorkflowRecipeStoreTests {
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("solodive-recipe-test-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        var pass=0, fail=0
        func check(_ name:String,_ expect:Bool) {
            if expect { pass += 1; print("PASS \(name)") }
            else { fail += 1; print("FAIL \(name)") }
        }
        func refuses(_ name:String,_ action:() throws -> Void) {
            do { try action(); check(name,false) } catch { check(name,true) }
        }
        func mode(_ url:URL) -> Int { ((try? fm.attributesOfItem(atPath:url.path)[.posixPermissions]) as? NSNumber)?.intValue ?? -1 }

        let project = WorkflowProjectScope(name: "synthetic-project")!
        let other = WorkflowProjectScope(name: "other-project")!
        check("project identity durable", WorkflowProjectScope(name: "synthetic-project")?.id == project.id)
        check("project identity separate", project.id != other.id)
        check("project secret-like scope rejected", WorkflowProjectScope(name:"ghp_testcredential") == nil)
        check("project path rejected", WorkflowProjectScope(name:"../other") == nil)
        let dir = root.appendingPathComponent("recipes")
        let store = WorkflowRecipeStore(directory:dir, scope:project)
        let stale = WorkflowRecipeStore(directory:dir, scope:project)
        let target = CapabilityTarget(bundleID:"com.example.fixture",pid:42,processIncarnation:UUID(),windowID:"win",surfaceID:"doc",elementID:"field")
        let step = WorkflowStep(id:UUID(),action:.inspect,appBundleID:target.bundleID,route:.scopedAX,inputSlots:["selection"])
        check("opening absent project no writes", !fm.fileExists(atPath: dir.path) && store.recipes.isEmpty)
        refuses("save consent required") { _ = try store.createDraft(name:"Inspect",steps:[step],confirmed:false) }
        check("denied save no writes", !fm.fileExists(atPath: dir.path))
        let draft = try store.createDraft(name:"Inspect template",steps:[step],confirmed:true)
        let file = dir.appendingPathComponent(store.fileName)
        check("manual provenance", draft.provenance == .manualDraft)
        check("directory owner-only", mode(dir) == 0o700)
        check("file owner-only", mode(file) == 0o600)
        check("lock owner-only", mode(dir.appendingPathComponent(store.fileName+".lock")) == 0o600)
        let bytes = try Data(contentsOf:file)
        let text = String(decoding:bytes,as:UTF8.self)
        check("no prompt or actual target persisted", !text.contains("field\"") && !text.contains("processIncarnation") && !text.contains("windowID") && !text.contains("pid") && !text.contains("prompt"))
        refuses("stale second writer refused"){ _ = try stale.createDraft(name:"Stale",steps:[step],confirmed:true) }
        check("stale writer didn't overwrite", try Data(contentsOf:file) == bytes)
        let reopened = WorkflowRecipeStore(directory:dir,scope:project)
        check("durable restored recipe", reopened.recipes == [draft])
        let emptyOther = WorkflowRecipeStore(directory:dir,scope:other)
        check("other project isolated", emptyOther.recipes.isEmpty)
        refuses("unreviewed new run refused") { _ = try reopened.openReviewedRun(id:draft.id,revision:draft.revision,confirmedReview:false,confirmedNewRun:true) }
        var run = try reopened.openReviewedRun(id:draft.id,revision:draft.revision,confirmedReview:true,confirmedNewRun:true)
        let run2 = try reopened.openReviewedRun(id:draft.id,revision:draft.revision,confirmedReview:true,confirmedNewRun:true)
        check("new review has fresh run UUID", run.runID != run2.runID && run.index == 0 && !run.completed)
        refuses("secret-like name refused") { _ = try reopened.createDraft(name:"password abc",steps:[step],confirmed:true) }
        let dangerous = WorkflowStep(id:UUID(),action:.inspect,appBundleID:"com.apple.keychainaccess",route:.scopedAX,inputSlots:[])
        refuses("sensitive bundle refused") { _ = try reopened.createDraft(name:"Bad",steps:[dangerous],confirmed:true) }
        let raw = WorkflowStep(id:UUID(),action:.inspect,appBundleID:target.bundleID,route:.scopedAX,inputSlots:["actual-value"])
        refuses("raw argument labels refused") { _ = try reopened.createDraft(name:"Bad slots",steps:[raw],confirmed:true) }

        let now = Date()
        func obs() -> CapabilityObservation {
            CapabilityObservation(target:target,observationID:UUID(),observedAt:now,uiGeneration:1,foregroundPID:target.pid,
                uniqueTarget:true,blockedByModalOrSystemUI:false,appScoped:true,
                windowFrame:CapabilityFrame(x:0,y:0,width:500,height:400),actionFrame:CapabilityFrame(x:20,y:20,width:40,height:20),frameID:UUID(),displayID:1)
        }
        refuses("no adapter no permit") {
            _ = try reopened.previewStep(run:&run,observed:obs(),resolvedBinding:"fixture",inputs:["selection":"synthetic"],adapterSupportsExactStep:false,userReviewedExactStep:true,userConfirmedEffects:true,now:now)
        }
        let permit = try reopened.previewStep(run:&run,observed:obs(),resolvedBinding:"fixture",inputs:["selection":"synthetic"],adapterSupportsExactStep:true,userReviewedExactStep:true,userConfirmedEffects:true,now:now)
        let edited = try store.edit(id:draft.id,revision:draft.revision,name:"New revision",steps:[step],confirmed:true)
        check("edit revision changed and provenance manual", edited.revision != draft.revision && edited.provenance == .manualDraft)
        refuses("stale permit refused after persisted edit") {
            try reopened.consumeStep(run:&run,permit:permit,fresh:obs(),actualBinding:"fixture",inputs:["selection":"synthetic"],now:now)
        }
        check("stale run closed", run.stopped && !run.completed)
        refuses("old displayed revision export refused") { _ = try reopened.export(id:draft.id,revision:draft.revision,confirmed:true) }
        let exported = try store.export(id:edited.id,revision:edited.revision,confirmed:true)
        let output = root.appendingPathComponent("export.json")
        refuses("no export without consent") { try WorkflowRecipeStore.exportToNewFile(exported,userSelectedURL:output,confirmed:false) }
        check("denied export no file", !fm.fileExists(atPath:output.path))
        try WorkflowRecipeStore.exportToNewFile(exported,userSelectedURL:output,confirmed:true)
        check("export owner-only", mode(output) == 0o600)
        refuses("export existing path not overwritten") { try WorkflowRecipeStore.exportToNewFile(exported,userSelectedURL:output,confirmed:true) }
        check("export exact bytes", try Data(contentsOf: output) == exported)
        let input = try WorkflowRecipeStore.readImportFile(output)
        let preview = try emptyOther.previewImport(input)
        check("preview new project manual identity", preview.recipe.projectID == other.id && preview.recipe.id != edited.id && preview.recipe.provenance == .manualDraft)
        check("preview no write", emptyOther.recipes.isEmpty && !fm.fileExists(atPath:dir.appendingPathComponent(emptyOther.fileName).path))
        refuses("import consent required") { _ = try emptyOther.commitImport(preview,confirmed:false) }
        refuses("cross-project preview binding enforced") { _ = try store.commitImport(preview,confirmed:true) }
        let imported = try emptyOther.commitImport(preview,confirmed:true)
        check("import persisted only in target project", emptyOther.recipes == [imported] && store.recipes == [edited])
        var malicious = try JSONSerialization.jsonObject(with:exported) as! [String:Any]
        malicious["previousPrompt"] = "synthetic secret value"
        refuses("unknown/raw imported field rejected") { _ = try store.previewImport(try JSONSerialization.data(withJSONObject:malicious)) }
        refuses("delete requires confirmation") { try store.remove(id:edited.id,revision:edited.revision,confirmed:false) }
        check("denied deletion retains", store.recipes == [edited])
        try store.remove(id:edited.id,revision:edited.revision,confirmed:true)
        check("only selected project deleted", store.recipes.isEmpty && emptyOther.recipes == [imported])

        // Private file and local symlink refusal. Preserve original target bytes.
        let otherFile = dir.appendingPathComponent(emptyOther.fileName)
        let otherBytes = try Data(contentsOf:otherFile)
        chmod(otherFile.path, 0o644)
        let unprivate = WorkflowRecipeStore(directory:dir,scope:other)
        check("non-private file unreadable", unprivate.readError == .unreadable)
        refuses("non-private file never overwritten") { _ = try unprivate.createDraft(name:"Bad",steps:[step],confirmed:true) }
        check("non-private file unchanged", try Data(contentsOf:otherFile) == otherBytes)
        chmod(otherFile.path,0o600)
        let symlinkDir = root.appendingPathComponent("linked-dir")
        try fm.createSymbolicLink(at:symlinkDir,withDestinationURL:dir)
        check("symlink root rejected", WorkflowRecipeStore(directory:symlinkDir,scope:project).readError == .unreadable)
        let symlinkImport = root.appendingPathComponent("linked.json")
        try fm.createSymbolicLink(at:symlinkImport,withDestinationURL:output)
        refuses("symlink import rejected") { _ = try WorkflowRecipeStore.readImportFile(symlinkImport) }
        let injected = WorkflowProjectScope(name:"injected-project")!
        let injectedStore=WorkflowRecipeStore(directory:dir,scope:injected)
        let targetLink = dir.appendingPathComponent(injectedStore.fileName)
        try fm.createSymbolicLink(at:targetLink,withDestinationURL:output)
        check("symlink recipe file rejected", WorkflowRecipeStore(directory:dir,scope:injected).readError == .unreadable)
        refuses("symlink later created refuses write") { _ = try injectedStore.createDraft(name:"Bad",steps:[step],confirmed:true) }
        check("symlink destination untouched", try Data(contentsOf:output) == exported)

        // Native read-only evidence bridge: exact fake adapter; no actual AX.
        let probe=RecipeInspectProbe(now:now)
        let executor=NativeFieldExecutor(probe:probe,held:{false},now:{now})
        let selection=ReviewedFieldAction(approvalID:UUID(),target:target,kind:.inspect,explicitConsent:true)
        let (result,candidate)=WorkflowInspectionCapture.performReviewedInspection(executor:executor,selection:selection,project:project,userRequestsCapture:true,now:now)
        check("actual inspected adapter return yields evidence", result == .inspected(role:kAXTextFieldRole,focused:false) && candidate?.evidence.verifiedApplied == true)
        check("actual inspect read-only", probe.observations == 2 && probe.focusCalls == 0)
        let verified = try store.saveVerified(name:"Verified inspection",steps:[candidate!.step],evidence:[candidate!.evidence],confirmed:true)
        check("verified provenance persisted", verified.provenance == .verifiedTemplate && WorkflowRecipeStore(directory:dir,scope:project).recipes.first?.provenance == .verifiedTemplate)
        let (_,duplicate)=WorkflowInspectionCapture.performReviewedInspection(executor:executor,selection:selection,project:project,userRequestsCapture:true,now:now)
        check("duplicate adapter attempt yields no evidence", duplicate == nil && probe.observations == 2)
        let before=probe.observations
        let (_,focus)=WorkflowInspectionCapture.performReviewedInspection(executor:executor,selection:.init(approvalID:UUID(),target:target,kind:.focus,explicitConsent:true),project:project,userRequestsCapture:true,now:now)
        check("mutation excluded by capture bridge", focus == nil && probe.observations == before && probe.focusCalls == 0)
        let verifiedData = try store.export(id:verified.id,revision:verified.revision,confirmed:true)
        let importedVerified = try emptyOther.previewImport(verifiedData)
        check("verified source imports as manual, never evidence", importedVerified.recipe.provenance == .manualDraft)

        // Native view constructed offscreen only. No project read until chosen.
        let uiDir=root.appendingPathComponent("ui-recipes")
        let wc=WorkflowRecipeWindowController(directory:uiDir)
        check("native window constructed but never shown", wc.window != nil && wc.window?.isVisible == false)
        check("window construction no store", !fm.fileExists(atPath:uiDir.path) && wc.model.scope == nil)
        wc.model.scopeName="ui-test"; wc.model.chooseProject()
        wc.model.beginCreate(); wc.model.title="Draft from native editor"
        wc.model.steps[0].bundleID=target.bundleID
        wc.model.steps[0].slots="query"
        wc.model.saveDraft()
        check("native editor real local save", wc.model.recipes.count == 1 && wc.model.recipes.first?.steps.first?.inputSlots == ["query"])
        check("native editor no window launch/dispatch", wc.window?.isVisible == false && wc.model.previewRun == nil)
        wc.model.scopeName = "different-project"
        check("typed scope not mistaken for open project", !wc.model.scopeReady && wc.model.scope?.name == "ui-test")
        wc.model.beginCreate()
        check("unopened new scope cannot edit old project", !wc.model.editing)
        wc.model.chooseProject()
        check("explicit scope switch isolated", wc.model.scope?.name == "different-project" && wc.model.recipes.isEmpty)

        check("compact threshold", WorkflowRecipeManagerView.compactLayout(width:420) && WorkflowRecipeManagerView.compactLayout(width:699) && !WorkflowRecipeManagerView.compactLayout(width:700))
        check("native content minimum", wc.window?.contentMinSize == NSSize(width:420,height:360))
        wc.model.beginCreate()
        wc.model.title="A synthetic workflow with a deliberately long descriptive title"
        wc.model.steps[0].bundleID="com.example.long.synthetic.workflow.fixture"
        wc.model.steps[0].slots="query, selection, document"
        wc.model.steps.append(WorkflowEditorStep())
        let proofDir = ProcessInfo.processInfo.environment["R07_RECIPE_PROOF"]
        for width in [420.0, 620, 840] {
            for dark in [false,true] {
                let size=NSSize(width:width,height:560)
                let root=WorkflowRecipeManagerView(model:wc.model)
                    .environment(\.colorScheme,dark ? .dark : .light)
                let host=NSHostingView(rootView:root)
                host.frame=NSRect(origin:.zero,size:size)
                let appearance=NSAppearance(named:dark ? .darkAqua : .aqua)
                host.appearance=appearance
                host.layoutSubtreeIfNeeded()
                check("offscreen hosting exact bounds \(width) dark=\(dark)",host.bounds.size == size && host.window == nil)
                if let proofDir,
                   let rep=host.bitmapImageRepForCachingDisplay(in:host.bounds) {
                    appearance?.performAsCurrentDrawingAppearance {
                        host.cacheDisplay(in:host.bounds,to:rep)
                    }
                    if let png=rep.representation(using:.png,properties:[:]) {
                        try png.write(to:URL(fileURLWithPath:proofDir).appendingPathComponent("recipe-\(Int(width))-\(dark ? "dark" : "light").png"))
                    }
                }
            }
        }
        check("offscreen visual audit never presents",wc.window?.isVisible == false)
        print("PASS=\(pass) FAIL=\(fail)")
        exit(fail==0 ? 0 : 1)
    }
}
