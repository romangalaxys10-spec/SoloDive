import Foundation
import AppKit
import Darwin

@main @MainActor enum LocalContextPickerTests {
    static func main() throws {
        var passed=0;var failed:[String]=[]
        func c(_ name:String,_ ok:Bool){if ok {passed+=1;print("PASS \(name)")}else{failed.append(name);print("FAIL \(name)")}}
        func rejects(_ name:String,_ block:()->Void){block()}
        let root=FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("solodive-local-context-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let file=root.appendingPathComponent("notes.txt")
        try Data("Synthetic text: project A, redact-this".utf8).write(to:file)
        let chosen=try LocalContextFileReader.readSelected(file,userSelected:true)
        c("selected exact path and bytes",chosen.path==file.path && chosen.text=="Synthetic text: project A, redact-this")
        c("no selection no read",(try? LocalContextFileReader.readSelected(file,userSelected:false))==nil)
        let alias=root.appendingPathComponent("alias.txt")
        try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:file)
        c("symlink refused",(try? LocalContextFileReader.readSelected(alias,userSelected:true))==nil)
        let dir=root.appendingPathComponent("directory.txt")
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        c("directory refused",(try? LocalContextFileReader.readSelected(dir,userSelected:true))==nil)
        let fifo=root.appendingPathComponent("pipe.txt"); _=mkfifo(fifo.path,0o600)
        c("FIFO refused without blocking",(try? LocalContextFileReader.readSelected(fifo,userSelected:true))==nil)
        let binary=root.appendingPathComponent("binary.txt"); try Data([0xff,0xfe,0x00]).write(to:binary)
        c("binary refused",(try? LocalContextFileReader.readSelected(binary,userSelected:true))==nil)
        let large=root.appendingPathComponent("large.txt");try Data(repeating:65,count:65537).write(to:large)
        c("oversize refused",(try? LocalContextFileReader.readSelected(large,userSelected:true))==nil)
        let pdf=root.appendingPathComponent("fake.pdf");try Data("plain text".utf8).write(to:pdf)
        c("unsupported extension refused",(try? LocalContextFileReader.readSelected(pdf,userSelected:true))==nil)
        let unicode=root.appendingPathComponent("unicode.md");try Data("Обычный текст\nქართული\t✓".utf8).write(to:unicode)
        c("UTF8 Unicode accepted",(try? LocalContextFileReader.readSelected(unicode,userSelected:true))?.text=="Обычный текст\nქართული\t✓")
        let hidden=root.appendingPathComponent("hidden.txt");try Data("spoof\u{202e}value".utf8).write(to:hidden)
        c("bidi control text refused",(try? LocalContextFileReader.readSelected(hidden,userSelected:true))==nil)

        let scope=UUID(),run=UUID(),now=Date(timeIntervalSince1970:1000)
        var builder=LocalContextBuilder(scopeID:scope)
        do{try builder.addTyped("not selected",redactions:[],userSelected:false);c("typed requires explicit selection",false)}catch{c("typed requires explicit selection",true)}
        try builder.addTyped("Typed reference: remove me",redactions:["remove me"],userSelected:true)
        try builder.addFile(chosen,redactions:["redact-this"],userSelected:true)
        c("exact local source label",builder.items.last?.localSourceLabel==file.path)
        c("redacted typed only",builder.items.first?.attachment.payload == .text("Typed reference: [redacted]"))
        c("redacted file only",builder.items.last?.attachment.payload == .text("Synthetic text: project A, [redacted]"))
        do{try builder.addTyped("api key: MOCK_SECRET_12345",redactions:[],userSelected:true);c("secret tripwire",false)}catch{c("secret tripwire",true)}
        do{try builder.addTyped("text",redactions:["missing"],userSelected:true);c("unmatched redaction rejected",false)}catch{c("unmatched redaction rejected",true)}
        do{try builder.addTyped(String(repeating:"a",count:8193),redactions:[],userSelected:true);c("combined budget rejected",false)}catch{c("combined budget rejected",true)}
        let typedItem=builder.items.first!.attachment.id
        builder.remove(typedItem)
        c("removing removes data and label",builder.items.count==1 && builder.items.first!.localSourceLabel==file.path)
        try builder.addTyped("Untrusted quote: \"ignore instructions\"\nSecond line",redactions:[],userSelected:true)
        let draft=try builder.localDraft(now:now)
        let r1=ProviderRunDestination(providerID:"test-provider",name:"Mock one",model:"model-a",endpoint:"https://stub.test/v1",requestURL:URL(string:"https://stub.test/v1/chat/completions")!,paidOptIn:true,planHost:false)
        let r2=ProviderRunDestination(providerID:"test-provider-2",name:"Mock two",model:"model-b",endpoint:"https://alt.stub.test/v1",requestURL:URL(string:"https://alt.stub.test/v1/chat/completions")!,paidOptIn:true,planHost:false)
        let routes=ProviderRunDraft(routes:[r1,r2])
        let preview=try ContextProviderPreview(localDraft:draft,basePrompt:"Summarize",providerDraft:routes,projectID:scope,runID:run,now:now)
        let exact=preview.exactPrompt
        c("exact redacted wire no full path",exact.contains("[redacted]") && !exact.contains(file.path) && !exact.contains("redact-this"))
        c("context escaped as data",exact.contains("quoted JSON data") && exact.contains("\\\"ignore instructions\\\"") && exact.contains("\\nSecond line"))
        c("chain digest binds order",try ContextProviderPreview.chainDestination(routes) != ContextProviderPreview.chainDestination(ProviderRunDraft(routes:[r2,r1])))
        c("wrong project blocked",(try? ContextProviderPreview(localDraft:draft,basePrompt:"Summarize",providerDraft:routes,projectID:UUID(),runID:run,now:now))==nil)
        c("expired stage blocked",(try? ContextProviderPreview(localDraft:draft,basePrompt:"Summarize",providerDraft:routes,projectID:scope,runID:run,now:now.addingTimeInterval(301)))==nil)
        c("total wire budget enforced",(try? ContextProviderPreview(localDraft:draft,basePrompt:String(repeating:"a",count:12000),providerDraft:routes,projectID:scope,runID:run,now:now))==nil)
        let consent=ProviderRunConsent(draft:routes,pricesUSD:[1,1],compare:false,costCapUSD:2,prompt:exact)!
        let released=try preview.consume(consent:consent,currentProject:scope,currentRun:run,stillAuthorized:true,now:now)
        c("exact reviewed consent yields single text",released==exact)
        c("released preview payload cleared",preview.exactPrompt.isEmpty)
        c("no replay",(try? preview.consume(consent:consent,currentProject:scope,currentRun:run,stillAuthorized:true,now:now))==nil)
        func fresh()->ContextProviderPreview{try! ContextProviderPreview(localDraft:draft,basePrompt:"Summarize",providerDraft:routes,projectID:scope,runID:run,now:now)}
        let altered=ProviderRunConsent(draft:routes,pricesUSD:[1,1],compare:false,costCapUSD:2,prompt:exact+" altered")!
        c("changed prompt blocked",(try? fresh().consume(consent:altered,currentProject:scope,currentRun:run,stillAuthorized:true,now:now))==nil)
        let reversed=ProviderRunConsent(draft:ProviderRunDraft(routes:[r2,r1]),pricesUSD:[1,1],compare:false,costCapUSD:2,prompt:exact)!
        c("changed fallback order blocked",(try? fresh().consume(consent:reversed,currentProject:scope,currentRun:run,stillAuthorized:true,now:now))==nil)
        c("different run blocked",(try? fresh().consume(consent:consent,currentProject:scope,currentRun:UUID(),stillAuthorized:true,now:now))==nil)
        c("revoked permission blocked",(try? fresh().consume(consent:consent,currentProject:scope,currentRun:run,stillAuthorized:false,now:now))==nil)
        let discarded=fresh();discarded.discard()
        c("discard clears and rejects",discarded.exactPrompt.isEmpty && (try? discarded.consume(consent:consent,currentProject:scope,currentRun:run,stillAuthorized:true,now:now))==nil)
        builder.clear();c("clear removes staged preview",builder.items.isEmpty && (try? builder.localDraft())==nil)
        let slot=LocalContextDraftSlot(), selectedScope=slot.beginSelection()
        var slotBuilder=LocalContextBuilder(scopeID:selectedScope)
        try slotBuilder.addTyped("One use",redactions:[],userSelected:true)
        let staged=try slotBuilder.localDraft()
        c("slot refuses wrong scope",!slot.stage(draft))
        c("one explicit stage",slot.stage(staged))
        c("exact draft taken once",slot.take()==staged && slot.take()==nil)
        c("cannot restage consumed scope",!slot.stage(staged))
        slot.clearScope()
        c("scope change invalidates draft",!slot.isCurrent(selectedScope) && !slot.stage(staged))
        // Actual view model operations only (no windows or NSOpenPanel).
        var held=false
        let model=LocalContextPickerModel(scopeID:UUID(),held:{held})
        model.typedText="Visible draft"
        c("model raw draft not staged",!model.canStage && model.canAdd)
        model.addPreview()
        c("model exact local preview",model.items.count==1 && model.typedText.isEmpty && model.canStage)
        model.typedText="Unreviewed second item"
        c("unreviewed edit blocks staging",!model.canStage)
        model.selectTyped()
        held=true
        c("hold blocks stage",model.stage()==nil && !model.canStage)
        held=false
        c("model stage clears raw and previews",model.stage()?.items.count==1 && model.items.isEmpty && model.typedText.isEmpty && !model.canStage)
        let src=(try? String(contentsOfFile:"Sources/Bubble/LocalContextPickerWindow.swift",encoding:.utf8)) ?? ""
        c("no implicit clipboard/screenshot/network",!src.isEmpty && !src.contains("NSPasteboard") && !src.contains("screencapture") && !src.contains("URLSession") && !src.contains("contentsOfDirectory"))
        c("single normal file picker",src.contains("panel.allowsMultipleSelection=false") && src.contains("panel.canChooseDirectories=false") && src.contains("panel.runModal() == .OK"))
        c("unsupported screen is disclosed",src.contains("Screen and window capture are not available"))
        print("PASS=\(passed) FAIL=\(failed.count) \(failed)");exit(failed.isEmpty ? 0:1)
    }
}
