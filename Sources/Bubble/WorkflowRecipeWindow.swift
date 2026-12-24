import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Draft editor contains only a title, enum action/route, app capability
/// identity and input LABELS. No field for previous arguments, passwords,
/// screen contents, PID/window handles, prompts or arbitrary program strings.
struct WorkflowEditorStep: Identifiable {
    let id: UUID
    var action: String
    var bundleID: String
    var route: String
    var slots: String
    init(step: WorkflowStep? = nil) {
        id = step?.id ?? UUID()
        action = step?.action.rawValue ?? WorkflowActionKind.inspect.rawValue
        bundleID = step?.appBundleID ?? ""
        route = step?.route.rawValue ?? CapabilityRouteName.scopedAX.rawValue
        slots = step?.inputSlots.joined(separator: ", ") ?? ""
    }
    var step: WorkflowStep? {
        guard let action = WorkflowActionKind(rawValue: action),
              let route = CapabilityRouteName(rawValue: route) else { return nil }
        let labels = slots.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let result = WorkflowStep(id: id, action: action, appBundleID: bundleID.trimmingCharacters(in: .whitespacesAndNewlines),
            route: route, inputSlots: labels)
        return result.valid ? result : nil
    }
}

/// Ephemeral bridge from the actual read-only native adapter. A generic task
/// completion/history entry never creates evidence. The adapter must perform
/// the already-reviewed exact inspection successfully before offering a save.
/// This method is not called by opening the recipe window or by previewing a
/// recipe; native target-selection UI must supply the reviewed action.
@MainActor
final class WorkflowInspectionCapture {
    struct Candidate {
        let step: WorkflowStep
        let evidence: WorkflowStepEvidence
        let projectID: UUID
        let capturedAt: Date
        fileprivate init(step: WorkflowStep, evidence: WorkflowStepEvidence, projectID: UUID, capturedAt: Date) {
            self.step = step; self.evidence = evidence; self.projectID = projectID; self.capturedAt = capturedAt
        }
    }

    static func performReviewedInspection(executor: NativeFieldExecutor, selection: ReviewedFieldAction,
                                         project: WorkflowProjectScope, userRequestsCapture: Bool = false,
                                         now: Date = Date()) -> (NativeFieldResult, Candidate?) {
        // This bridge is intentionally read-only. Never call focus/edit/submit
        // through a recipe capture path, even with a review object.
        guard selection.kind == .inspect, selection.explicitConsent else { return (.blocked(.noConsent), nil) }
        let result = executor.perform(selection)
        guard userRequestsCapture, case .inspected = result else { return (result, nil) }
        let step = WorkflowStep(id: UUID(), action: .inspect, appBundleID: selection.target.bundleID,
            route: .scopedAX, inputSlots: [])
        guard step.valid else { return (result, nil) }
        let proof = WorkflowStepEvidence(projectID: project.id, runID: selection.approvalID,
            action: .inspect, appBundleID: step.appBundleID, route: .scopedAX,
            receiptID: selection.approvalID, verifiedApplied: true)
        return (result, Candidate(step: step, evidence: proof, projectID: project.id, capturedAt: now))
    }
}

@MainActor
final class WorkflowRecipeManagerModel: ObservableObject {
    let directory: URL
    @Published var scopeName = ""
    @Published private(set) var scope: WorkflowProjectScope?
    @Published private(set) var recipes: [WorkflowRecipe] = []
    @Published var selectedID: UUID?
    @Published private(set) var message = "Choose an explicit project. Opening this manager does not start any task."
    @Published private(set) var editing = false
    @Published var title = ""
    @Published var steps: [WorkflowEditorStep] = []
    @Published private(set) var importPreview: WorkflowRecipeStore.ImportPreview?
    @Published private(set) var previewRun: WorkflowRun?
    @Published private(set) var inspectionCandidate: WorkflowInspectionCapture.Candidate?
    @Published var verificationTitle = ""
    private var store: WorkflowRecipeStore?
    private var editRevision: UUID?
    private var editID: UUID?
    private var consumedEvidence: Set<UUID> = []

    init(directory: URL) { self.directory = directory }
    var selected: WorkflowRecipe? { recipes.first { $0.id == selectedID } }
    var scopeReady: Bool {
        guard let scope, let store else { return false }
        return scope.name == scopeName.trimmingCharacters(in: .whitespacesAndNewlines) && store.readError == nil
    }

    func chooseProject() {
        guard let project = WorkflowProjectScope(name: scopeName.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            message = "Enter a project name using letters, numbers, dots, dashes or underscores."
            return
        }
        guard !editing, importPreview == nil, previewRun == nil else {
            message = "Close or save the current draft/review before changing projects."
            return
        }
        guard project != scope || store == nil else { refresh(); return }
        scope = project
        scopeName = project.name
        store = WorkflowRecipeStore(directory: directory, scope: project)
        selectedID = nil; clearEphemeral()
        recipes = store?.recipes ?? []
        message = store?.readError?.errorDescription ?? "Project opened. Recipes are templates, not permissions."
    }

    func refresh() {
        guard let store else { return }
        guard !editing, importPreview == nil, previewRun == nil else {
            message = "Close or save the current review before refreshing."
            return
        }
        do {
            try store.reload(); recipes = store.recipes
            if selectedID != nil && selected == nil { selectedID = nil }
            clearEphemeral()
            message = "Project refreshed. Review the current revision before any change."
        } catch { message = error.localizedDescription }
    }

    private func clearEphemeral() {
        editing = false; editID = nil; editRevision = nil; title = ""; steps = []
        importPreview = nil; previewRun = nil; inspectionCandidate = nil; verificationTitle = ""
    }

    func beginCreate() {
        guard scopeReady else { message = "Open the selected project first."; return }
        clearEphemeral(); editing = true
        steps = [WorkflowEditorStep()]
        message = "New manual template. Enter capability labels and input placeholders only."
    }

    func beginEdit() {
        guard scopeReady, let item = selected else { message = "Open the selected project first."; return }
        clearEphemeral(); editing = true
        editID = item.id; editRevision = item.revision
        title = item.name
        steps = item.steps.map { WorkflowEditorStep(step: $0) }
        message = "Editing creates a new, unreviewed revision. Prior verification does not carry over."
    }

    func cancelEditing() { editing = false; editID = nil; editRevision = nil; steps = []; title = "" }

    func saveDraft() {
        guard scopeReady, let store, editing else { message = "Open the selected project first."; return }
        let descriptors = steps.compactMap(\.step)
        guard descriptors.count == steps.count, !descriptors.isEmpty else {
            message = "Each step needs a valid app bundle identifier, action, route and placeholder labels."
            return
        }
        do {
            let item: WorkflowRecipe
            if let id = editID, let revision = editRevision {
                item = try store.edit(id: id, revision: revision, name: title, steps: descriptors, confirmed: true)
            } else {
                item = try store.createDraft(name: title, steps: descriptors, confirmed: true)
            }
            recipes = store.recipes; selectedID = item.id; cancelEditing()
            message = "Manual template saved. Nothing was executed or authorized."
        } catch { message = error.localizedDescription }
    }

    func moveStep(index: Int, delta: Int) {
        let target = index + delta
        guard steps.indices.contains(index), steps.indices.contains(target) else { return }
        steps.swapAt(index, target)
    }

    func deleteSelected() {
        guard scopeReady, let store, let item = selected else { message = "Open the selected project first."; return }
        let alert = NSAlert()
        alert.messageText = "Delete this recipe?"
        alert.informativeText = "Only the template “\(item.name)” in the selected project is removed. Tasks or documents are not changed."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Delete Recipe")
        alert.buttons.first?.keyEquivalent = "\r"; alert.buttons.last?.keyEquivalent = ""
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do {
            try store.remove(id: item.id, revision: item.revision, confirmed: true)
            recipes = store.recipes; selectedID = nil; clearEphemeral()
            message = "Recipe deleted from this project."
        } catch { message = error.localizedDescription }
    }

    func chooseImport() {
        guard scopeReady, let store else { message = "Open the selected project first."; return }
        let panel = NSOpenPanel()
        panel.message = "Select a local recipe JSON file. No other file is read."
        panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let bytes = try WorkflowRecipeStore.readImportFile(url)
            importPreview = try store.previewImport(bytes)
            previewRun = nil; cancelEditing()
            message = "Review the descriptor below. Import creates a new manual template, not a permission."
        } catch { message = error.localizedDescription }
    }

    func cancelImport() { importPreview = nil }
    func commitImport() {
        guard scopeReady, let store, let preview = importPreview else { message = "Open the selected project first."; return }
        do {
            let item = try store.commitImport(preview, confirmed: true)
            recipes = store.recipes; selectedID = item.id; importPreview = nil
            message = "Imported as manual template in this project. New identity; no saved permissions."
        } catch { message = error.localizedDescription }
    }

    func exportSelected() {
        guard scopeReady, let store, let item = selected else { message = "Open the selected project first."; return }
        let panel = NSSavePanel()
        panel.message = "Export the reviewed, selected recipe as a new local JSON file. No overwrite or upload."
        panel.nameFieldStringValue = "solodive-recipe.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            let bytes = try store.export(id: item.id, revision: item.revision, confirmed: true)
            try WorkflowRecipeStore.exportToNewFile(bytes, userSelectedURL: destination, confirmed: true)
            message = "Descriptor exported locally. No input values or permissions included."
        } catch { message = error.localizedDescription }
    }

    func reviewNewRun() {
        guard scopeReady, let store, let item = selected else { message = "Open the selected project first."; return }
        let alert = NSAlert()
        alert.messageText = "Prepare a new manual preview?"
        alert.informativeText = "Review the current step template on screen. No executor or app target is selected here. A fresh verified target, current inputs and step-specific consent are required before any future action."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Prepare Preview")
        alert.buttons.first?.keyEquivalent = "\r"; alert.buttons.last?.keyEquivalent = ""
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do {
            previewRun = try store.openReviewedRun(id: item.id, revision: item.revision, confirmedReview: true, confirmedNewRun: true)
            message = "New review-only run prepared. Every step remains pending; this window cannot execute them."
        } catch { message = error.localizedDescription }
    }

    func closePreview() { previewRun = nil }

    /// Invoked only by the native inspection bridge after a successful,
    /// explicitly reviewed read-only field action. Nothing is autosaved.
    func offerVerifiedInspection(_ candidate: WorkflowInspectionCapture.Candidate) {
        guard scopeReady, candidate.projectID == scope?.id,
              !consumedEvidence.contains(candidate.evidence.receiptID) else { return }
        inspectionCandidate = candidate
        verificationTitle = ""
        message = "A verified, read-only inspection is available to save as a template. Review before saving."
    }

    func saveVerifiedInspection() {
        guard scopeReady, let store, let candidate = inspectionCandidate, candidate.projectID == scope?.id,
            Date().timeIntervalSince(candidate.capturedAt) >= 0,
            Date().timeIntervalSince(candidate.capturedAt) <= 300,
            !consumedEvidence.contains(candidate.evidence.receiptID) else {
            inspectionCandidate = nil; message = "Inspection evidence expired; perform a new reviewed inspection."; return
        }
        do {
            let recipe = try store.saveVerified(name: verificationTitle, steps: [candidate.step],
                evidence: [candidate.evidence], confirmed: true)
            consumedEvidence.insert(candidate.evidence.receiptID)
            recipes = store.recipes; selectedID = recipe.id; inspectionCandidate = nil
            message = "Verified inspection template saved. Future executions require fresh target review."
        } catch { message = error.localizedDescription }
    }
}

struct WorkflowRecipeManagerView: View {
    @ObservedObject var model: WorkflowRecipeManagerModel
    private let actions = ["inspect","navigate","prefillDraft","editDocument","authorizedTool"]
    private let routes = ["applicationAPI","approvedMCP","scopedAX","scopedVisual"]
    private func actionLabel(_ value: String) -> String {
        ["inspect":"Inspect","navigate":"Navigate","prefillDraft":"Prepare a draft","editDocument":"Edit document","authorizedTool":"Use an approved tool"][value] ?? value
    }
    private func routeLabel(_ value: String) -> String {
        ["applicationAPI":"App integration","approvedMCP":"Approved MCP","scopedAX":"Accessibility","scopedVisual":"Verified visual"][value] ?? value
    }

    private var projectField: some View {
        TextField("e.g. personal-work", text: $model.scopeName)
            .accessibilityLabel("Workflow project identifier")
            .disabled(model.editing || model.importPreview != nil || model.previewRun != nil)
    }
    private var projectControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Project").font(.subheadline.weight(.semibold))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    projectField.frame(minWidth: 180)
                    Button("Open Project", action: model.chooseProject)
                    Button("Reload", action: model.refresh).disabled(model.scope == nil)
                }
                VStack(alignment: .leading, spacing: 8) {
                    projectField
                    HStack {
                        Button("Open Project", action: model.chooseProject)
                        Button("Reload", action: model.refresh).disabled(model.scope == nil)
                    }
                }
            }
            if let scope = model.scope {
                Text("Open project: \(scope.name)" + (model.scopeReady ? "" : " · open the typed project or reload to enable actions"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func recipeList(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recipes").font(.headline)
            if model.recipes.isEmpty {
                Text(model.scopeReady ? "No recipes yet. Create a template or import local JSON." : "Open a project to view its recipes.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                List(selection: $model.selectedID) {
                    ForEach(model.recipes) { recipe in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(recipe.name)
                            Text(recipe.provenance == .verifiedTemplate ? "Verified template" : "Manual template")
                                .font(.caption).foregroundStyle(.secondary)
                        }.tag(recipe.id)
                    }
                }.frame(height: compact ? 144 : nil)
                    .accessibilityLabel("Recipes in the open project")
                    .disabled(model.editing || model.importPreview != nil || model.previewRun != nil)
            }
            HStack {
                Button("+ New", action: model.beginCreate)
                Button("Import…", action: model.chooseImport)
            }.disabled(!model.scopeReady || model.editing || model.importPreview != nil || model.previewRun != nil)
        }.frame(minWidth: compact ? nil : 180, idealWidth: compact ? nil : 220,
                maxWidth: compact ? .infinity : 260, alignment: .leading)
    }

    @ViewBuilder private var detail: some View {
        if let imported = model.importPreview {
            Text("Import review").font(.headline)
            Text("Imports are always manual templates. No authority or original project identity is retained.").font(.callout)
            WorkflowRecipePreviewView(recipe: imported.recipe, review: nil)
            HStack {
                Button("Cancel", action: model.cancelImport)
                Button("Import as Manual", action: model.commitImport)
            }
        } else if let candidate = model.inspectionCandidate {
            Text("Verified read-only inspection").font(.headline)
            Text("\(candidate.step.appBundleID) · Accessibility · Inspect")
            Text("Save only this verified capability descriptor. No field value, screen or actual target identity is stored.")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Recipe title", text: $model.verificationTitle)
                .accessibilityLabel("Verified template title")
            Button("Save Verified Template", action: model.saveVerifiedInspection)
        } else if model.editing {
            Text("Manual step template").font(.headline)
            TextField("Recipe title (never a prompt or credential)", text: $model.title)
                .accessibilityLabel("Manual recipe title")
            ForEach($model.steps) { $step in
                let index = model.steps.firstIndex(where: { $0.id == step.id }) ?? 0
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Step \(index + 1)").font(.subheadline.weight(.medium))
                        Spacer()
                        Button("↑") { model.moveStep(index: index, delta: -1) }
                            .accessibilityLabel("Move step \(index + 1) up")
                            .help("Move this step earlier").disabled(index == 0)
                        Button("↓") { model.moveStep(index: index, delta: 1) }
                            .accessibilityLabel("Move step \(index + 1) down")
                            .help("Move this step later").disabled(index + 1 >= model.steps.count)
                        Button("Remove") { model.steps.removeAll { $0.id == step.id } }
                            .accessibilityLabel("Remove step \(index + 1)")
                    }
                    Picker("Action type", selection: $step.action) {
                        ForEach(actions, id: \.self) { Text(actionLabel($0)).tag($0) }
                    }
                    TextField("App bundle identifier (e.g. com.example.app)", text: $step.bundleID)
                        .accessibilityLabel("Step \(index + 1) app bundle identifier")
                    Picker("Exact capability", selection: $step.route) {
                        ForEach(routes, id: \.self) { Text(routeLabel($0)).tag($0) }
                    }
                    TextField("Input labels only (e.g. query, selection)", text: $step.slots)
                        .accessibilityLabel("Step \(index + 1) input labels")
                    Text("Allowed labels: query, draft, destination, document, value, selection, toolArguments. No values, commands, URLs, passwords or saved targets.").font(.caption).foregroundStyle(.secondary)
                }.padding(9).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Button("+ Step") { model.steps.append(WorkflowEditorStep()) }.disabled(model.steps.count >= 20)
                Spacer()
                Button("Cancel", action: model.cancelEditing)
                Button("Save Draft", action: model.saveDraft)
            }
        } else if let run = model.previewRun {
            Text("Manual run preview").font(.headline)
            Text("Fresh review-only run. No app, target or executor selected. No steps executed.")
                .font(.callout).foregroundStyle(.secondary)
            WorkflowRecipePreviewView(recipe: run.recipe, review: nil)
            Button("Close Preview", action: model.closePreview)
        } else if let recipe = model.selected {
            Text(recipe.provenance == .verifiedTemplate ? "Verified template · fresh review required" : "Manual template · not automatically executable")
                .font(.caption).foregroundStyle(.secondary)
            WorkflowRecipePreviewView(recipe: recipe, review: model.reviewNewRun)
            ViewThatFits(in: .horizontal) {
                HStack {
                    Button("Edit…", action: model.beginEdit)
                    Button("Export Local JSON…", action: model.exportSelected)
                    Button("Delete…", action: model.deleteSelected)
                }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) {
                    Button("Edit…", action: model.beginEdit)
                    Button("Export Local JSON…", action: model.exportSelected)
                    Button("Delete…", action: model.deleteSelected)
                }
            }
        } else {
            Text("Select or create a recipe.").font(.headline)
            Text("A recipe stores reusable capability and input labels, not actual past tasks or permissions.")
                .foregroundStyle(.secondary)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Workflow Recipes").font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text("Local project templates · review before every new run.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            projectControls
        }
    }
    private var footer: some View {
        Text(model.message).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("Workflow status: " + model.message)
    }
    static func compactLayout(width: CGFloat) -> Bool { width < 700 }
    var body: some View {
        GeometryReader { geometry in
            if Self.compactLayout(width: geometry.size.width) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        header
                        Divider()
                        recipeList(compact: true)
                        Divider()
                        detail
                        Divider()
                        footer
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    Divider()
                    HStack(alignment: .top, spacing: 16) {
                        recipeList(compact: false)
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) { detail }
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.frame(maxHeight: .infinity)
                    Divider()
                    footer
                }.padding(16)
            }
        }.frame(minWidth: 420, minHeight: 360)
    }
}

@MainActor
final class WorkflowRecipeWindowController: NSWindowController {
    let model: WorkflowRecipeManagerModel
    init(directory: URL) {
        let model = WorkflowRecipeManagerModel(directory: directory)
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 580),
            styleMask: [.titled,.closable,.miniaturizable,.resizable], backing: .buffered, defer: true)
        window.title = "SoloDive · Workflow Recipes"
        window.contentMinSize = NSSize(width: 420, height: 360)
        window.contentView = NSHostingView(rootView: WorkflowRecipeManagerView(model: model))
        super.init(window: window)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }
}
