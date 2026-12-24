// R22 local recipe descriptors and explicit preview/revalidation gate. Recipes
// never store run arguments, passwords, paths, screen captures, raw prompts or
// historic PID/window IDs. No automation, library disk IO or provider calls.
import Foundation
import CryptoKit

enum WorkflowActionKind: String, Codable {
    case inspect, navigate, prefillDraft, editDocument, authorizedTool
    var requiresEffectConsent: Bool { self != .inspect }
}

struct WorkflowStep: Codable, Equatable, Identifiable {
    let id: UUID
    let action: WorkflowActionKind
    let appBundleID: String
    let route: CapabilityRouteName
    let inputSlots: [String] // placeholder LABELS, never values

    static let allowedSlotNames: Set<String> = ["query", "draft", "destination", "document", "value", "selection", "toolArguments"]

    var valid: Bool {
        !appBundleID.isEmpty && appBundleID.utf8.count <= 120
        && appBundleID.contains(".")
        && appBundleID.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-").contains($0) }
        && !["com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.authorizationhost", "com.apple.systempreferences",
              "com.apple.Settings", "com.apple.keychainaccess", "com.apple.Terminal", "Agent.app.toddbruss"].contains(appBundleID)
        && appBundleID.range(of: "(?i)(ghp_|glpat-|wak_|sk-|password|private.?key|api.?key|bearer)", options: .regularExpression) == nil
        && inputSlots.count <= 6 && Set(inputSlots).count == inputSlots.count
        && Set(inputSlots).isSubset(of: Self.allowedSlotNames)
        && (action != .authorizedTool || route == .approvedMCP || route == .applicationAPI)
    }
}

// Wire format is intentionally independent from actual executor handles.
enum CapabilityRouteName: String, Codable { case applicationAPI, approvedMCP, scopedAX, scopedVisual
    var route: CapabilityRoute { CapabilityRoute(rawValue: rawValue)! }
}

struct WorkflowStepEvidence {
    let projectID: UUID
    let runID: UUID
    let action: WorkflowActionKind
    let appBundleID: String
    let route: CapabilityRouteName
    let receiptID: UUID
    let verifiedApplied: Bool
}

enum WorkflowRecipeOrigin: String, Codable {
    case manualDraft, verifiedTemplate
}

struct WorkflowRecipe: Codable, Equatable, Identifiable {
    let id: UUID
    let revision: UUID
    let projectID: UUID
    let name: String
    let steps: [WorkflowStep]
    // Older local manifests have no provenance. They load as manual templates;
    // provenance is informational, never a reviewed run or permission.
    let origin: WorkflowRecipeOrigin?
    var provenance: WorkflowRecipeOrigin { origin ?? .manualDraft }
    var valid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && name.utf8.count <= 80
        && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        && name.range(of: "(?i)(password|passwd|api.?key|bearer|private.key|ghp_|github_pat_|glpat-|wak_|sk-|xox[baprs]-|auth.?token|://|/Users/|@)", options: .regularExpression) == nil
        && name.range(of: "[A-Za-z0-9_-]{24,}", options: .regularExpression) == nil
        && !steps.isEmpty && steps.count <= 20
        && Set(steps.map(\.id)).count == steps.count && steps.allSatisfy(\.valid)
    }

    fileprivate init(id: UUID = UUID(), projectID: UUID, name: String, steps: [WorkflowStep],
                     origin: WorkflowRecipeOrigin = .manualDraft) {
        self.id = id; self.revision = UUID(); self.projectID = projectID; self.name = name; self.steps = steps
        self.origin = origin
    }
}

enum WorkflowError: Error, Equatable {
    case invalid, scope, consent, evidence, missing, stale, unsupported, inFlight, stopped, unknownEffect
}

struct WorkflowLibrary {
    private(set) var recipes: [WorkflowRecipe] = []
    // Reviewed revision list exists only for current session; import/load is not
    // trust. Owner must review current recipe before opening a run every time.
    private var reviewed: [UUID: UUID] = [:]

    private struct Catalogue: Codable { let version: Int; let recipes: [WorkflowRecipe] }

    // Project-local persistence representation. Host owns an owner-only atomic
    // file. Decode yields unreviewed recipes, never a restored run/approval.
    func persistenceData(projectID: UUID) throws -> Data {
        try JSONEncoder().encode(Catalogue(version: 1, recipes: recipes.filter { $0.projectID == projectID }))
    }

    static func loadProject(_ bytes: Data, projectID: UUID) throws -> WorkflowLibrary {
        guard bytes.count <= 524_288,
              let document = try? JSONDecoder().decode(Catalogue.self, from: bytes), document.version == 1,
              document.recipes.count <= 100, Set(document.recipes.map(\.id)).count == document.recipes.count,
              document.recipes.allSatisfy({ $0.projectID == projectID && $0.valid }) else { throw WorkflowError.invalid }
        var library = WorkflowLibrary()
        library.recipes = document.recipes
        return library
    }

    mutating func saveVerified(name: String, projectID: UUID, steps: [WorkflowStep], evidence: [WorkflowStepEvidence],
                               userApprovedSave: Bool) throws -> WorkflowRecipe {
        guard userApprovedSave else { throw WorkflowError.consent }
        guard steps.count == evidence.count, !steps.isEmpty,
              Set(evidence.map(\.receiptID)).count == evidence.count,
              Set(evidence.map(\.runID)).count == 1,
              zip(steps, evidence).allSatisfy({ step, proof in
                  proof.verifiedApplied && proof.projectID == projectID
                  && step.action == proof.action && step.appBundleID == proof.appBundleID && step.route == proof.route
              }) else { throw WorkflowError.evidence }
        let recipe = WorkflowRecipe(projectID: projectID, name: name, steps: steps, origin: .verifiedTemplate)
        guard recipe.valid, recipes.count < 100 else { throw WorkflowError.invalid }
        recipes.append(recipe)
        // Save approval does not authorize running.
        return recipe
    }

    /// An owner-authored reusable checklist is honest even without receipts.
    /// Never present it as a successful past workflow or restore authority.
    mutating func createDraft(name: String, projectID: UUID, steps: [WorkflowStep],
                              userApprovedSave: Bool) throws -> WorkflowRecipe {
        guard userApprovedSave else { throw WorkflowError.consent }
        let recipe = WorkflowRecipe(projectID: projectID, name: name, steps: steps)
        guard recipe.valid, recipes.count < 100 else { throw WorkflowError.invalid }
        recipes.append(recipe)
        return recipe
    }

    mutating func edit(id: UUID, projectID: UUID, name: String, steps: [WorkflowStep], userApprovedEdit: Bool) throws -> WorkflowRecipe {
        guard userApprovedEdit else { throw WorkflowError.consent }
        guard let index = recipes.firstIndex(where: { $0.id == id }) else { throw WorkflowError.missing }
        guard recipes[index].projectID == projectID else { throw WorkflowError.scope }
        let new = WorkflowRecipe(id: id, projectID: projectID, name: name, steps: steps)
        guard new.valid else { throw WorkflowError.invalid }
        recipes[index] = new; reviewed[id] = nil
        return new
    }

    mutating func remove(id: UUID, projectID: UUID) throws {
        guard let recipe = recipes.first(where: { $0.id == id }) else { throw WorkflowError.missing }
        guard recipe.projectID == projectID else { throw WorkflowError.scope }
        recipes.removeAll { $0.id == id }; reviewed[id] = nil
    }

    // Explicit local export only after review. No arguments/evidence/session
    // tokens/credentials in the format; restore/import never auto-runs.
    func export(id: UUID, projectID: UUID, userApprovedExport: Bool) throws -> Data {
        guard userApprovedExport else { throw WorkflowError.consent }
        guard let recipe = recipes.first(where: { $0.id == id }) else { throw WorkflowError.missing }
        guard recipe.projectID == projectID else { throw WorkflowError.scope }
        return try JSONEncoder().encode(recipe)
    }

    mutating func importDraft(_ data: Data, projectID: UUID, userReviewedImport: Bool) throws -> WorkflowRecipe {
        guard userReviewedImport else { throw WorkflowError.consent }
        guard data.count <= 64 * 1024, let draft = try? JSONDecoder().decode(WorkflowRecipe.self, from: data),
              draft.valid, recipes.count < 100 else { throw WorkflowError.invalid }
        let steps = draft.steps.map { WorkflowStep(id: UUID(), action: $0.action, appBundleID: $0.appBundleID, route: $0.route, inputSlots: $0.inputSlots) }
        let imported = WorkflowRecipe(projectID: projectID, name: draft.name, steps: steps)
        recipes.append(imported)
        return imported
    }

    mutating func review(id: UUID, projectID: UUID, revision: UUID, userConfirmedDisplayedRecipe: Bool) throws {
        guard userConfirmedDisplayedRecipe else { throw WorkflowError.consent }
        guard let recipe = recipes.first(where: { $0.id == id }) else { throw WorkflowError.missing }
        guard recipe.projectID == projectID else { throw WorkflowError.scope }
        guard recipe.revision == revision else { throw WorkflowError.stale }
        reviewed[id] = revision
    }

    mutating func openRun(id: UUID, projectID: UUID, userConfirmedNewRun: Bool) throws -> WorkflowRun {
        guard userConfirmedNewRun else { throw WorkflowError.consent }
        guard let recipe = recipes.first(where: { $0.id == id }) else { throw WorkflowError.missing }
        guard recipe.projectID == projectID else { throw WorkflowError.scope }
        guard reviewed.removeValue(forKey: id) == recipe.revision else { throw WorkflowError.consent }
        return WorkflowRun(recipe: recipe)
    }
}

struct WorkflowStepPermit: Equatable {
    fileprivate let nonce: UUID
    let runID: UUID
    let recipeRevision: UUID
    let stepID: UUID
    let target: CapabilityTarget
    let generation: UInt64
    let bindingID: String // user-reviewed exact adapter/API/MCP route, ephemeral
    let argumentsDigest: String // hash of ephemeral canonical user-reviewed values
    let observationID: UUID
    let expiresAt: Date
}

struct WorkflowRun {
    let recipe: WorkflowRecipe
    let runID = UUID() // no historical runID ever inherited
    private(set) var index = 0
    private(set) var stopped = false
    private(set) var uncertain = false
    private var pending: WorkflowStepPermit?
    private var active: WorkflowStepPermit?
    private var receipts: Set<UUID> = []

    fileprivate init(recipe: WorkflowRecipe) { self.recipe = recipe }
    var currentStep: WorkflowStep? { index < recipe.steps.count ? recipe.steps[index] : nil }
    var completed: Bool { index == recipe.steps.count && !stopped && !uncertain }

    // A recipe is a suggestion, never a permission. Preview exact resolved
    // current target + route + fresh user inputs and reapprove every step.
    mutating func previewStep(currentProject: UUID, currentRecipeRevision: UUID,
                              observed: CapabilityObservation, resolvedBinding: String,
                              inputs: [String: String], adapterSupportsExactStep: Bool,
                              userReviewedExactStep: Bool, userConfirmedEffects: Bool, now: Date) throws -> WorkflowStepPermit {
        guard !stopped, !uncertain else { throw WorkflowError.stopped }
        guard pending == nil, active == nil else { throw WorkflowError.inFlight }
        guard currentProject == recipe.projectID, currentRecipeRevision == recipe.revision else { stopped = true; throw WorkflowError.scope }
        guard let step = currentStep else { throw WorkflowError.missing }
        guard adapterSupportsExactStep else { throw WorkflowError.unsupported }
        guard userReviewedExactStep, !step.action.requiresEffectConsent || userConfirmedEffects else { throw WorkflowError.consent }
        guard observed.target.valid, observed.target.bundleID == step.appBundleID, observed.uniqueTarget, observed.appScoped,
              !observed.blockedByModalOrSystemUI, now.timeIntervalSince(observed.observedAt) >= 0,
              now.timeIntervalSince(observed.observedAt) <= 0.5, !resolvedBinding.isEmpty, resolvedBinding.utf8.count <= 512,
              Set(inputs.keys) == Set(step.inputSlots), inputs.values.allSatisfy({ $0.utf8.count <= 16_384 }) else { throw WorkflowError.invalid }
        let permit = WorkflowStepPermit(nonce: UUID(), runID: runID, recipeRevision: recipe.revision, stepID: step.id,
                                        target: observed.target, generation: observed.uiGeneration, bindingID: resolvedBinding,
                                        argumentsDigest: try Self.digest(inputs), observationID: observed.observationID,
                                        expiresAt: now.addingTimeInterval(0.5))
        pending = permit
        return permit
    }

    // This does not dispatch. The same executor must also satisfy interaction,
    // capability, provider/MCP and budget gates; never run raw app-wide scripts.
    mutating func consumeStep(_ permit: WorkflowStepPermit, fresh: CapabilityObservation, currentProject: UUID,
                              currentRecipeRevision: UUID, actualBinding: String, inputs: [String: String],
                              now: Date) throws {
        guard pending == permit else { throw WorkflowError.stale }
        pending = nil
        guard !stopped, !uncertain else { throw WorkflowError.stopped }
        guard currentProject == recipe.projectID, currentRecipeRevision == recipe.revision,
              currentStep?.id == permit.stepID else { stopped = true; throw WorkflowError.scope }
        guard fresh.target == permit.target, fresh.uiGeneration == permit.generation,
              fresh.observationID != permit.observationID, fresh.uniqueTarget, fresh.appScoped,
              !fresh.blockedByModalOrSystemUI, actualBinding == permit.bindingID,
              now.timeIntervalSince(fresh.observedAt) >= 0, now.timeIntervalSince(fresh.observedAt) <= 0.5,
              now >= permit.expiresAt.addingTimeInterval(-0.5), now <= permit.expiresAt,
              try Self.digest(inputs) == permit.argumentsDigest else {
            stopped = true; throw WorkflowError.stale
        }
        active = permit
    }

    // Only unique, actually verified result advances recipe step. No automatic
    // replay even when no-effect receipt; require deliberate new run/review.
    mutating func finishStep(_ permit: WorkflowStepPermit, receipt: InteractionReceipt) throws {
        guard active == permit else { throw WorkflowError.stale }
        active = nil
        if stopped { return } // late callbacks never reopen old run
        switch receipt {
        case let .verifiedApplied(id):
            guard receipts.insert(id).inserted else { uncertain = true; stopped = true; throw WorkflowError.unknownEffect }
            index += 1
        case .verifiedNoEffect: stopped = true
        case .unknownEffect: uncertain = true; stopped = true; throw WorkflowError.unknownEffect
        }
    }

    mutating func stop() {
        pending = nil
        if active != nil { uncertain = true } // cancellation external; no rollback promise
        stopped = true
    }

    private static func digest(_ input: [String: String]) throws -> String {
        let bytes = try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}
