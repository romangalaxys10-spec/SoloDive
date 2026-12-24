import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

@main struct CompetitiveFeaturesTests {
    static var pass = 0, fail = 0
    static let now = Date(timeIntervalSince1970: 10_000)
    static let target = CapabilityTarget(bundleID:"com.synthetic.editor",pid:123,processIncarnation:UUID(),windowID:"A",surfaceID:"document",elementID:"field")
    static let other = CapabilityTarget(bundleID:"com.synthetic.chat",pid:456,processIncarnation:UUID(),windowID:"B",surfaceID:"thread",elementID:"compose")
    static let frame = UUID()
    static let viewport = CapabilityFrame(x:0,y:0,width:1000,height:800)
    static let project = UUID(), run = UUID()
    static let scope = InteractionScope(runID:run, projectID:project,target:target,scopeDigest:"approved-scope",routes:[.scopedAX,.applicationAPI])

    static func check(_ name: String,_ value:Bool) {
        if value { pass += 1; print("PASS \(name)") } else { fail += 1; print("FAIL \(name)") }
    }
    static func expect<E:Error & Equatable>(_ name:String,_ error:E,_ body:() throws -> Void) {
        do { try body(); check(name,false) } catch let caught { check(name,(caught as? E) == error) }
    }
    static func obs(target t: CapabilityTarget = target, gen: UInt64 = 1, at: Date = now, unique:Bool = true, modal:Bool = false, foreground: Int32? = 123, scoped:Bool = true, frame f:UUID = frame, display:UInt32 = 1, region:CapabilityFrame = .init(x:20,y:20,width:50,height:30)) -> CapabilityObservation {
        .init(target:t, observationID:UUID(), observedAt:at, uiGeneration:gen, foregroundPID:foreground, uniqueTarget:unique, blockedByModalOrSystemUI:modal, appScoped:scoped, windowFrame:.init(x:0,y:0,width:500,height:400),actionFrame:region,frameID:f,displayID:display)
    }
    static func intent(id:UUID = UUID(), target t: CapabilityTarget = target, userConfirmed:Bool = true) -> CapabilityIntent {
        .init(runID:run,actionID:id,target:t,effect:.mutation,actionDigest:"edit-draft",allowedRoutes:[.scopedAX,.applicationAPI],explicitMutationConsent:userConfirmed,explicitRemoteMCPConsent:false)
    }
    static func reserve(_ c:inout TaskInteractionCoordinator, i:CapabilityIntent = intent()) throws -> InteractionLease {
        try c.reserve(intent:i,approvedScopeDigest:scope.scopeDigest,route:.scopedAX,observed:obs(gen:c.generation),now:now)
    }

    static func interaction() throws {
        var c = try TaskInteractionCoordinator(scope:scope)
        let i = intent()
        var l = try reserve(&c,i:i)
        check("reserve not actual execution",c.status == .ready && c.timeline.last?.kind == .actionReserved)
        c.observeInput(.humanOrUnknown,now:now)
        check("human takeover pauses pending",c.status == .pausedByUser && !c.hasActiveExecutor)
        expect("stale queued lease can't dispatch",InteractionError.staleLease) { try c.consume(l,actionDigest:l.actionDigest,fresh:obs(gen:c.generation),now:now) }
        expect("pause cannot reserve",InteractionError.notReady) { _ = try reserve(&c) }
        expect("explicit resume required",InteractionError.consent) { try c.resume(exactScope:scope,fresh:obs(gen:c.generation),userConfirmed:false,adapterCanResumeSameRun:true,now:now) }
        expect("unsupported upstream resume not faked",InteractionError.unsupported) { try c.resume(exactScope:scope,fresh:obs(gen:c.generation),userConfirmed:true,adapterCanResumeSameRun:false,now:now) }
        expect("resume wrong app",InteractionError.wrongTarget) { try c.resume(exactScope:scope,fresh:obs(target:other,gen:c.generation),userConfirmed:true,adapterCanResumeSameRun:true,now:now) }
        expect("resume stale gen",InteractionError.staleObservation) { try c.resume(exactScope:scope,fresh:obs(gen:1),userConfirmed:true,adapterCanResumeSameRun:true,now:now) }
        try c.resume(exactScope:scope,fresh:obs(gen:c.generation),userConfirmed:true,adapterCanResumeSameRun:true,now:now)
        check("real fresh resume",c.status == .ready)
        expect("old reserved action ID not replayable",InteractionError.duplicate) { _ = try reserve(&c,i:i) }
        expect("no effect consent",InteractionError.consent) { _ = try reserve(&c,i:intent(userConfirmed:false)) }
        l = try reserve(&c)
        try c.consume(l,actionDigest:l.actionDigest,fresh:obs(gen:c.generation),now:now)
        c.observeInput(.verifiedOwnedAgent(lease:l),now:now)
        check("verified own agent interaction not human",c.status == .executing)
        c.observeInput(.humanOrUnknown,now:now)
        check("human during action drains",c.status == .draining && c.hasActiveExecutor)
        expect("cannot resume while active",InteractionError.notReady) { try c.resume(exactScope:scope,fresh:obs(gen:c.generation),userConfirmed:true,adapterCanResumeSameRun:true,now:now) }
        try c.finish(l,receipt:.verifiedApplied(receiptID:UUID()),now:now)
        check("verified drain pauses no auto resume",c.status == .pausedByUser && c.timeline.last?.kind == .verifiedApplied)
        try c.resume(exactScope:scope,fresh:obs(gen:c.generation),userConfirmed:true,adapterCanResumeSameRun:true,now:now)
        l = try reserve(&c)
        try c.consume(l,actionDigest:l.actionDigest,fresh:obs(gen:c.generation),now:now)
        let wrongScope = InteractionScope(runID:UUID(),projectID:project,target:target,scopeDigest:"approved-scope",routes:[.scopedAX,.applicationAPI])
        expect("steer changed run denied",InteractionError.invalidScope) { try c.requestSteering(text:"refine",source:.typed,exactScope:wrongScope,userConfirmed:true,now:now) }
        expect("voice requires actual consent and visible state",InteractionError.consent) { try c.requestSteering(text:"refine",source:.voice,exactScope:scope,userConfirmed:true,now:now) }
        try c.requestSteering(text:"revise current draft",source:.typed,exactScope:scope,userConfirmed:true,now:now)
        check("steering requires drain",c.status == .draining)
        expect("second steering denied",InteractionError.inFlight) { try c.requestSteering(text:"another",source:.typed,exactScope:scope,userConfirmed:true,now:now) }
        try c.finish(l,receipt:.verifiedNoEffect(receiptID:UUID()),now:now)
        check("steering paused after drain",c.status == .pausedForSteering)
        try c.resume(exactScope:scope,fresh:obs(gen:c.generation),userConfirmed:true,adapterCanResumeSameRun:true,now:now)
        expect("cannot execute ahead of pending steering",InteractionError.notReady) { _ = try reserve(&c) }
        let steering = try c.consumeSteering(exactScope:scope,userConfirmed:true,fresh:obs(gen:c.generation),now:now)!
        check("same-run one steering executor",steering.runID == run && steering.text == "revise current draft" && c.hasActiveExecutor)
        c.observeInput(.humanOrUnknown,now:now)
        check("human takeover during steering drains",c.status == .draining)
        expect("no resume during steering drain",InteractionError.notReady) { try c.resume(exactScope:scope,fresh:obs(gen:c.generation),userConfirmed:true,adapterCanResumeSameRun:true,now:now) }
        try c.finishSteering(id:steering.id,acknowledgedSameRun:true,receiptID:UUID(),now:now)
        check("human pause wins after steering ack",c.status == .pausedByUser && c.timeline.last?.kind == .steeringDelivered)
        check("timeline event contains no text",!String(describing:c.timeline).contains("revise current draft"))
        try c.resume(exactScope:scope,fresh:obs(gen:c.generation),userConfirmed:true,adapterCanResumeSameRun:true,now:now)
        l = try reserve(&c)
        try c.consume(l,actionDigest:l.actionDigest,fresh:obs(gen:c.generation),now:now)
        c.stop(now:now)
        check("Stop active honest requested",c.status == .stopRequested)
        expect("unknown Stop effect still uncertain",InteractionError.uncertainEffect) { try c.finish(l,receipt:.unknownEffect,now:now) }
        check("unknown Stop not falsely confirmed",c.status == .blockedUnknown)
        c.stop(now:now); check("repeat Stop preserves uncertainty",c.status == .blockedUnknown)
        expect("reconcile needs actual terminal",InteractionError.uncertainEffect) { try c.reconcileUnknown(verifiedTerminal:false,userConfirmed:true,now:now) }
        try c.reconcileUnknown(verifiedTerminal:true,userConfirmed:true,now:now)
        check("reconciled old run closed",c.status == .stopped)
        expect("no old run resume",InteractionError.notReady) { try c.resume(exactScope:scope,fresh:obs(gen:c.generation),userConfirmed:true,adapterCanResumeSameRun:true,now:now) }
        c = try TaskInteractionCoordinator(scope:scope)
        l = try reserve(&c)
        expect("changed action digest denied",InteractionError.staleLease) { try c.consume(l,actionDigest:"changed",fresh:obs(),now:now) }
        l = try reserve(&c)
        expect("wrong target at actual boundary pauses",InteractionError.wrongTarget) { try c.consume(l,actionDigest:l.actionDigest,fresh:obs(target:other),now:now) }
        check("wrong target paused",c.status == .pausedByUser)
        c = try TaskInteractionCoordinator(scope:scope)
        expect("unknown terminal not completion",InteractionError.notReady) { try c.complete(verifiedTaskTerminal:false,now:now) }
        try c.complete(verifiedTaskTerminal:true,now:now)
        check("verified terminal complete",c.status == .completed)
    }

    static func teach() throws {
        var t = TeachMode()
        let p = try t.show(target:target,generation:1,observation:obs(),viewport:viewport,instruction:"Choose field",reduceMotion:true,now:now)
        check("teach target exact nonacting",p.target == target && p.instruction == "Choose field" && p.reducedMotion)
        check("fresh same display highlight",t.revalidate(obs(),viewport:viewport,now:now))
        check("display change clears",!t.revalidate(obs(display:2),viewport:viewport,now:now) && t.presentation == nil)
        expect("wrong app teaching rejected",TeachBlock.changed) { _ = try t.show(target:target,generation:1,observation:obs(target:other),viewport:viewport,instruction:"Choose",reduceMotion:false,now:now) }
        expect("modal no highlight",TeachBlock.unsafe) { _ = try t.show(target:target,generation:1,observation:obs(modal:true),viewport:viewport,instruction:"Choose",reduceMotion:false,now:now) }
        expect("offscreen highlight rejected",TeachBlock.invalidRegion) { _ = try t.show(target:target,generation:1,observation:obs(region:.init(x:490,y:10,width:40,height:10)),viewport:viewport,instruction:"Choose",reduceMotion:false,now:now) }
        expect("stale highlight rejected",TeachBlock.stale) { _ = try t.show(target:target,generation:1,observation:obs(at:now.addingTimeInterval(-1)),viewport:viewport,instruction:"Choose",reduceMotion:false,now:now) }
        _ = try t.show(target:target,generation:1,observation:obs(),viewport:viewport,instruction:"Choose",reduceMotion:false,now:now)
        check("expires without fresh verification",!t.revalidate(obs(at:now.addingTimeInterval(1)),viewport:viewport,now:now.addingTimeInterval(1)))
    }

    static func fixturePNG() -> Data {
        let space = CGColorSpace(name:CGColorSpace.sRGB)!
        let ctx = CGContext(data:nil,width:10,height:10,bitsPerComponent:8,bytesPerRow:40,space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red:1,green:1,blue:1,alpha:1); ctx.fill(CGRect(x:0,y:0,width:10,height:10))
        let output = NSMutableData()
        let dest = CGImageDestinationCreateWithData(output,UTType.png.identifier as CFString,1,nil)!
        CGImageDestinationAddImage(dest,ctx.makeImage()!,nil)
        precondition(CGImageDestinationFinalize(dest))
        return output as Data
    }
    static func pixel(_ png:Data,x:Int,y:Int) -> (UInt8,UInt8,UInt8) {
        let source = CGImageSourceCreateWithData(png as CFData,nil)!
        let image = CGImageSourceCreateImageAtIndex(source,0,nil)!
        let ctx = CGContext(data:nil,width:10,height:10,bitsPerComponent:8,bytesPerRow:40,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.draw(image,in:CGRect(x:0,y:0,width:10,height:10))
        let p = ctx.data!.assumingMemoryBound(to:UInt8.self)
        return (p[(y*10+x)*4],p[(y*10+x)*4+1],p[(y*10+x)*4+2])
    }
    static func context() throws {
        let recipient = ContextDestination(providerID:UUID(),routeDigest:"reviewed-route-v1")
        let changed = ContextDestination(providerID:recipient.providerID,routeDigest:"route-v2")
        func source(_ kind:ContextSelectionKind = .selectedText) -> ContextSource { .init(kind:kind,selectionID:UUID(),target:[.selectedText,.window,.screenRegion].contains(kind) ? target:nil) }
        var picker = ScopedContextPicker(projectID:project,runID:run)
        expect("no implicit collection",ContextPickerError.consent) { try picker.addText(source:source(),text:"test",redact:[],userSelected:false,observedTarget:target) }
        expect("wrong app collection denied",ContextPickerError.invalidSource) { try picker.addText(source:source(),text:"test",redact:[],userSelected:true,observedTarget:other) }
        expect("secret tripwire",ContextPickerError.sensitiveText) { try picker.addText(source:source(),text:"password: synthetic-secret-123",redact:[],userSelected:true,observedTarget:target) }
        try picker.addText(source:source(),text:"hello private value",redact:["private value"],userSelected:true,observedTarget:target)
        check("explicit redaction preview",picker.attachments.first?.payload == .text("hello [redacted]"))
        let digest = try picker.previewDigest(destination:recipient)
        expect("recipient not authorized",ContextPickerError.consent) { _ = try picker.approveRelease(destination:recipient,reviewedPreviewDigest:digest,userConfirmedExactDataAndRecipient:true,recipientSeparatelyAuthorized:false,now:now) }
        var p = try picker.approveRelease(destination:recipient,reviewedPreviewDigest:digest,userConfirmedExactDataAndRecipient:true,recipientSeparatelyAuthorized:true,now:now)
        expect("route change denies disclosure",ContextPickerError.wrongDestination) { _ = try picker.consumeRelease(p,currentProject:project,currentRun:run,currentDestination:changed,stillAuthorized:true,now:now) }
        p = try picker.approveRelease(destination:recipient,reviewedPreviewDigest:digest,userConfirmedExactDataAndRecipient:true,recipientSeparatelyAuthorized:true,now:now)
        expect("cross project denied",ContextPickerError.wrongDestination) { _ = try picker.consumeRelease(p,currentProject:UUID(),currentRun:run,currentDestination:recipient,stillAuthorized:true,now:now) }
        p = try picker.approveRelease(destination:recipient,reviewedPreviewDigest:digest,userConfirmedExactDataAndRecipient:true,recipientSeparatelyAuthorized:true,now:now)
        try picker.redactText(id:picker.attachments[0].id,literals:["hello"])
        expect("edited data invalidates old approval",ContextPickerError.staleApproval) { _ = try picker.consumeRelease(p,currentProject:project,currentRun:run,currentDestination:recipient,stillAuthorized:true,now:now) }
        expect("old preview not new approval",ContextPickerError.staleApproval) { _ = try picker.approveRelease(destination:recipient,reviewedPreviewDigest:digest,userConfirmedExactDataAndRecipient:true,recipientSeparatelyAuthorized:true,now:now) }
        let image = fixturePNG()
        expect("image invalid redaction rejected",ContextPickerError.invalidRedaction) { try picker.addImage(source:source(.screenRegion),imageBytes:image,redactions:[.init(x:9,y:9,width:2,height:2)],userSelected:true,observedTarget:target) }
        try picker.addImage(source:source(.screenRegion),imageBytes:image,redactions:[.init(x:3,y:3,width:4,height:4)],userSelected:true,observedTarget:target)
        if case let .image(data) = picker.attachments[1].payload {
            check("real synthetic redaction pixel black",pixel(data,x:5,y:5) == (0,0,0))
            check("unredacted fixture pixel retained",pixel(data,x:0,y:0) == (255,255,255))
        } else { check("image sanitized",false) }
        let newDigest = try picker.previewDigest(destination:recipient)
        p = try picker.approveRelease(destination:recipient,reviewedPreviewDigest:newDigest,userConfirmedExactDataAndRecipient:true,recipientSeparatelyAuthorized:true,now:now)
        let delivered = try picker.consumeRelease(p,currentProject:project,currentRun:run,currentDestination:recipient,stillAuthorized:true,now:now)
        check("one exact reviewed release no network",delivered.count == 2 && picker.attachments.isEmpty)
        expect("no replay",ContextPickerError.staleApproval) { _ = try picker.consumeRelease(p,currentProject:project,currentRun:run,currentDestination:recipient,stillAuthorized:true,now:now) }
        expect("closed run no new attachments",ContextPickerError.consent) { try picker.addText(source:source(),text:"new",redact:[],userSelected:true,observedTarget:target) }
        picker = .init(projectID:project,runID:run,byteBudget:10,textTokenBudget:5)
        expect("pessimistic byte/token cap",ContextPickerError.budget) { try picker.addText(source:source(),text:"123456",redact:[],userSelected:true,observedTarget:target) }
        try picker.addText(source:source(),text:"hi",redact:[],userSelected:true,observedTarget:target)
        p = try picker.approveRelease(destination:recipient,reviewedPreviewDigest:picker.previewDigest(destination:recipient),userConfirmedExactDataAndRecipient:true,recipientSeparatelyAuthorized:true,now:now)
        picker.closeOnStopOrScopeChange()
        check("stop clears all local context",picker.attachments.isEmpty)
        expect("stopped context permit rejected",ContextPickerError.staleApproval) { _ = try picker.consumeRelease(p,currentProject:project,currentRun:run,currentDestination:recipient,stillAuthorized:true,now:now) }
    }

    static func workflow() throws {
        var lib = WorkflowLibrary()
        let step = WorkflowStep(id:UUID(),action:.prefillDraft,appBundleID:target.bundleID,route:.scopedAX,inputSlots:["draft"])
        let proof = WorkflowStepEvidence(projectID:project,runID:run,action:.prefillDraft,appBundleID:target.bundleID,route:.scopedAX,receiptID:UUID(),verifiedApplied:true)
        expect("unverified recipe not saved",WorkflowError.evidence) { _ = try lib.saveVerified(name:"Draft recipe",projectID:project,steps:[step],evidence:[],userApprovedSave:true) }
        expect("no auto save",WorkflowError.consent) { _ = try lib.saveVerified(name:"Draft recipe",projectID:project,steps:[step],evidence:[proof],userApprovedSave:false) }
        let recipe = try lib.saveVerified(name:"Draft recipe",projectID:project,steps:[step],evidence:[proof],userApprovedSave:true)
        expect("save does not authorize run",WorkflowError.consent) { _ = try lib.openRun(id:recipe.id,projectID:project,userConfirmedNewRun:true) }
        expect("wrong project review",WorkflowError.scope) { try lib.review(id:recipe.id,projectID:UUID(),revision:recipe.revision,userConfirmedDisplayedRecipe:true) }
        let local = try lib.persistenceData(projectID:project)
        var restored = try WorkflowLibrary.loadProject(local,projectID:project)
        // Assert the persisted wire schema rather than a one-character suffix
        // search: a random recipe UUID may legitimately end in the letter A.
        let document = try JSONSerialization.jsonObject(with:local) as? [String:Any]
        let rows = document?["recipes"] as? [[String:Any]]
        let steps = rows?.first?["steps"] as? [[String:Any]]
        let expectedRecipeKeys: Set<String> = ["id","revision","projectID","name","steps","origin"]
        let expectedStepKeys: Set<String> = ["id","action","appBundleID","route","inputSlots"]
        let noRuntimeFields = Set(document?.keys.map{$0} ?? []) == ["version","recipes"]
            && rows?.count == 1 && Set(rows?.first?.keys.map{$0} ?? []) == expectedRecipeKeys
            && steps?.count == 1 && Set(steps?.first?.keys.map{$0} ?? []) == expectedStepKeys
        let encoded = String(decoding:local,as:UTF8.self)
        check("persisted recipe no run private data",restored.recipes == [recipe] && noRuntimeFields
            && !encoded.contains(run.uuidString) && !encoded.contains(proof.receiptID.uuidString)
            && !encoded.contains(target.processIncarnation.uuidString))

        expect("restore does not grant run",WorkflowError.consent) { _ = try restored.openRun(id:recipe.id,projectID:project,userConfirmedNewRun:true) }
        expect("cross project load denied",WorkflowError.invalid) { _ = try WorkflowLibrary.loadProject(local,projectID:UUID()) }
        try lib.review(id:recipe.id,projectID:project,revision:recipe.revision,userConfirmedDisplayedRecipe:true)
        var r = try lib.openRun(id:recipe.id,projectID:project,userConfirmedNewRun:true)
        check("fresh run id",r.runID != run)
        expect("review consumed",WorkflowError.consent) { _ = try lib.openRun(id:recipe.id,projectID:project,userConfirmedNewRun:true) }
        let args = ["draft":"synthetic draft"]
        expect("no side effect without confirmation",WorkflowError.consent) { _ = try r.previewStep(currentProject:project,currentRecipeRevision:recipe.revision,observed:obs(),resolvedBinding:"adapter",inputs:args,adapterSupportsExactStep:true,userReviewedExactStep:true,userConfirmedEffects:false,now:now) }
        var p = try r.previewStep(currentProject:project,currentRecipeRevision:recipe.revision,observed:obs(),resolvedBinding:"adapter",inputs:args,adapterSupportsExactStep:true,userReviewedExactStep:true,userConfirmedEffects:true,now:now)
        expect("changed target at dispatch blocks recipe",WorkflowError.stale) { try r.consumeStep(p,fresh:obs(target:other),currentProject:project,currentRecipeRevision:recipe.revision,actualBinding:"adapter",inputs:args,now:now) }
        check("changed target stops old run",r.stopped)
        try lib.review(id:recipe.id,projectID:project,revision:recipe.revision,userConfirmedDisplayedRecipe:true)
        r = try lib.openRun(id:recipe.id,projectID:project,userConfirmedNewRun:true)
        p = try r.previewStep(currentProject:project,currentRecipeRevision:recipe.revision,observed:obs(),resolvedBinding:"adapter",inputs:args,adapterSupportsExactStep:true,userReviewedExactStep:true,userConfirmedEffects:true,now:now)
        try r.consumeStep(p,fresh:obs(),currentProject:project,currentRecipeRevision:recipe.revision,actualBinding:"adapter",inputs:args,now:now)
        expect("unknown effect no replay",WorkflowError.unknownEffect) { try r.finishStep(p,receipt:.unknownEffect) }
        check("unknown recipe stopped",r.uncertain && r.stopped && !r.completed)
        try lib.review(id:recipe.id,projectID:project,revision:recipe.revision,userConfirmedDisplayedRecipe:true)
        r = try lib.openRun(id:recipe.id,projectID:project,userConfirmedNewRun:true)
        p = try r.previewStep(currentProject:project,currentRecipeRevision:recipe.revision,observed:obs(),resolvedBinding:"adapter",inputs:args,adapterSupportsExactStep:true,userReviewedExactStep:true,userConfirmedEffects:true,now:now)
        try r.consumeStep(p,fresh:obs(),currentProject:project,currentRecipeRevision:recipe.revision,actualBinding:"adapter",inputs:args,now:now)
        try r.finishStep(p,receipt:.verifiedApplied(receiptID:UUID()))
        check("only verified recipe step completes",r.completed)
        let exported = try lib.export(id:recipe.id,projectID:project,userApprovedExport:true)
        check("export excludes runtime inputs",!String(decoding:exported,as:UTF8.self).contains(args["draft"]!))
        let imported = try lib.importDraft(exported,projectID:project,userReviewedImport:true)
        check("import fresh ID",imported.id != recipe.id && imported.revision != recipe.revision)
        expect("import draft not executable",WorkflowError.consent) { _ = try lib.openRun(id:imported.id,projectID:project,userConfirmedNewRun:true) }
        try lib.review(id:recipe.id,projectID:project,revision:recipe.revision,userConfirmedDisplayedRecipe:true)
        let edited = try lib.edit(id:recipe.id,projectID:project,name:"Edited draft",steps:[step],userApprovedEdit:true)
        check("edit fresh revision",edited.revision != recipe.revision)
        expect("edit invalidates prior review",WorkflowError.consent) { _ = try lib.openRun(id:recipe.id,projectID:project,userConfirmedNewRun:true) }
        try lib.remove(id:recipe.id,projectID:project)
        check("local removal",lib.recipes.count == 1)
    }
    static func main() {
        do { try interaction(); try teach(); try context(); try workflow() }
        catch { print("FAIL unexpected \(error)"); fail += 1 }
        print("PASS=\(pass) FAIL=\(fail)")
        exit(fail == 0 ? 0 : 1)
    }
}
