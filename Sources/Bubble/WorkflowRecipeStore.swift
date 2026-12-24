import Foundation
import CryptoKit
import Darwin

/// Explicitly named project, not inferred from an app window or prompt.
struct WorkflowProjectScope: Equatable {
    let name: String
    let id: UUID
    init?(name: String) {
        guard !name.isEmpty, name.utf8.count <= 80,
              name.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]*$", options: .regularExpression) != nil,
              name.range(of: "(?i)(ghp_|glpat-|wak_|sk-|password|secret|token)", options: .regularExpression) == nil else { return nil }
        self.name = name
        let h = Array(SHA256.hash(data: Data(("solodive-workflow-project-v1:" + name).utf8)))
        self.id = UUID(uuid: (h[0],h[1],h[2],h[3],h[4],h[5],h[6],h[7],h[8],h[9],h[10],h[11],h[12],h[13],h[14],h[15]))
    }
}

enum WorkflowStoreError: Error, LocalizedError, Equatable {
    case unreadable, storage, conflict, invalid, consent, missing
    var errorDescription: String? {
        switch self {
        case .unreadable: return "Recipe file is unreadable or not private. No changes made."
        case .storage: return "Could not write this owner-only file safely. No automatic retry."
        case .conflict: return "The recipe library changed. Reload the project and review again."
        case .invalid: return "Check the permitted recipe fields. Do not include credentials, actual input values or paths."
        case .consent: return "Review and explicitly confirm this action."
        case .missing: return "Choose an existing recipe."
        }
    }
}

/// Bounded project-local storage. No autosave from prompts, no Keychain reads,
/// no network, and no executable command strings. Directory opening is read-only;
/// owner-only files are created solely after explicit user-authored mutations.
/// Atomic rename under a per-project advisory lock plus snapshot comparison
/// prevents cooperating windows/processes from overwriting a newer library.
final class WorkflowRecipeStore {
    let scope: WorkflowProjectScope
    let directory: URL
    let fileName: String
    private(set) var readError: WorkflowStoreError?
    private var library = WorkflowLibrary()
    private var snapshot: Data?
    private let maxBytes = 524_288

    var recipes: [WorkflowRecipe] { library.recipes.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }

    init(directory: URL, scope: WorkflowProjectScope) {
        self.directory = directory; self.scope = scope
        self.fileName = scope.id.uuidString.lowercased() + ".recipes.v1.json"
        do { try reload() } catch { readError = .unreadable }
    }

    func reload() throws {
        do {
            let bytes: Data?
            if let d = try Self.openPrivateDirectory(directory, create: false) {
                defer { close(d) }
                bytes = try Self.readAt(d, name: fileName, max: maxBytes, requirePrivate: true)
            } else { bytes = nil }
            let decoded = try bytes.map { try WorkflowLibrary.loadProject($0, projectID: scope.id) } ?? WorkflowLibrary()
            library = decoded; snapshot = bytes; readError = nil
        } catch { readError = .unreadable; throw WorkflowStoreError.unreadable }
    }

    private func mutate<T>(_ operation: (inout WorkflowLibrary) throws -> T) throws -> T {
        guard readError == nil else { throw WorkflowStoreError.unreadable }
        var next = library
        let output = try operation(&next)
        let bytes = try next.persistenceData(projectID: scope.id)
        guard bytes.count <= maxBytes else { throw WorkflowStoreError.invalid }
        guard let fd = try Self.openPrivateDirectory(directory, create: true) else { throw WorkflowStoreError.storage }
        defer { close(fd) }
        let lockName = fileName + ".lock"
        let lockFD = openat(fd, lockName, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard lockFD >= 0 else { throw WorkflowStoreError.storage }
        defer { close(lockFD) }
        guard Self.isSafeFile(lockFD, requirePrivate: true), flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            throw WorkflowStoreError.conflict
        }
        defer { _ = flock(lockFD, LOCK_UN) }
        let current = try Self.readAt(fd, name: fileName, max: maxBytes, requirePrivate: true)
        guard current == snapshot else { throw WorkflowStoreError.conflict }
        try Self.writeAtomic(at: fd, name: fileName, bytes: bytes)
        snapshot = bytes; library = next
        return output
    }

    func createDraft(name: String, steps: [WorkflowStep], confirmed: Bool) throws -> WorkflowRecipe {
        try mutate { try $0.createDraft(name: name, projectID: scope.id, steps: steps, userApprovedSave: confirmed) }
    }

    // Only an actual adapter receipt, freshly observed and separately
    // authorized by the user, belongs here. A generic terminal/card or
    // remembered prompt is not verified step evidence.
    func saveVerified(name: String, steps: [WorkflowStep], evidence: [WorkflowStepEvidence],
                      confirmed: Bool) throws -> WorkflowRecipe {
        try mutate { try $0.saveVerified(name: name, projectID: scope.id, steps: steps,
            evidence: evidence, userApprovedSave: confirmed) }
    }

    private func require(_ id: UUID, revision: UUID, in value: WorkflowLibrary) throws -> WorkflowRecipe {
        guard let found = value.recipes.first(where: { $0.id == id && $0.projectID == scope.id }) else {
            throw WorkflowStoreError.missing
        }
        guard found.revision == revision else { throw WorkflowStoreError.conflict }
        return found
    }

    func edit(id: UUID, revision: UUID, name: String, steps: [WorkflowStep], confirmed: Bool) throws -> WorkflowRecipe {
        try mutate {
            _ = try require(id, revision: revision, in: $0)
            return try $0.edit(id: id, projectID: scope.id, name: name, steps: steps, userApprovedEdit: confirmed)
        }
    }

    func remove(id: UUID, revision: UUID, confirmed: Bool) throws {
        guard confirmed else { throw WorkflowStoreError.consent }
        try mutate {
            _ = try require(id, revision: revision, in: $0)
            try $0.remove(id: id, projectID: scope.id)
        }
    }

    struct ImportPreview {
        fileprivate let bytes: Data
        fileprivate let destination: UUID
        let recipe: WorkflowRecipe
    }

    /// Parses only the descriptor schema. Unknown keys (e.g. old prompt, raw
    /// arguments, screenshot) are rejected, not silently copied or displayed.
    static func validateImport(_ bytes: Data) throws {
        guard bytes.count <= 64 * 1024,
              let root = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(root.keys).isSubset(of: ["id","revision","projectID","name","steps","origin"]),
              let steps = root["steps"] as? [[String: Any]],
              steps.allSatisfy({ Set($0.keys) == Set(["id","action","appBundleID","route","inputSlots"]) })
        else { throw WorkflowStoreError.invalid }
    }

    func previewImport(_ bytes: Data) throws -> ImportPreview {
        try Self.validateImport(bytes)
        var candidate = WorkflowLibrary()
        let recipe = try candidate.importDraft(bytes, projectID: scope.id, userReviewedImport: true)
        return ImportPreview(bytes: bytes, destination: scope.id, recipe: recipe)
    }

    func commitImport(_ preview: ImportPreview, confirmed: Bool) throws -> WorkflowRecipe {
        guard confirmed else { throw WorkflowStoreError.consent }
        guard preview.destination == scope.id, preview.recipe.projectID == scope.id else { throw WorkflowStoreError.invalid }
        return try mutate { try $0.importDraft(preview.bytes, projectID: scope.id, userReviewedImport: true) }
    }

    /// Refresh from the exact on-disk revision before exposing the export or
    /// creating a fresh run; old display state cannot grant either.
    func export(id: UUID, revision: UUID, confirmed: Bool) throws -> Data {
        guard confirmed else { throw WorkflowStoreError.consent }
        try reload()
        _ = try require(id, revision: revision, in: library)
        return try library.export(id: id, projectID: scope.id, userApprovedExport: confirmed)
    }

    func openReviewedRun(id: UUID, revision: UUID, confirmedReview: Bool, confirmedNewRun: Bool) throws -> WorkflowRun {
        guard confirmedReview, confirmedNewRun else { throw WorkflowStoreError.consent }
        try reload()
        _ = try require(id, revision: revision, in: library)
        var ephemeral = library
        try ephemeral.review(id: id, projectID: scope.id, revision: revision, userConfirmedDisplayedRecipe: true)
        return try ephemeral.openRun(id: id, projectID: scope.id, userConfirmedNewRun: true)
    }

    /// Executor integration: fetch the freshly persisted revision immediately
    /// before every preview/consume; never trust the original run's saved copy.
    func currentRevision(recipeID: UUID) throws -> UUID {
        try reload()
        guard let recipe = library.recipes.first(where: { $0.id == recipeID && $0.projectID == scope.id })
        else { throw WorkflowStoreError.missing }
        return recipe.revision
    }

    /// Safe integration seam: resolves the actual stored revision on each
    /// review and immediately before consumption. A deleted/corrupt recipe
    /// or changed project closes the pending review instead of falling back
    /// to the old in-memory template. Still no dispatch here.
    func previewStep(run: inout WorkflowRun, observed: CapabilityObservation, resolvedBinding: String,
                     inputs: [String: String], adapterSupportsExactStep: Bool,
                     userReviewedExactStep: Bool, userConfirmedEffects: Bool, now: Date) throws -> WorkflowStepPermit {
        guard run.recipe.projectID == scope.id else { run.stop(); throw WorkflowError.scope }
        let revision: UUID
        do { revision = try currentRevision(recipeID: run.recipe.id) }
        catch { run.stop(); throw error }
        return try run.previewStep(currentProject: scope.id, currentRecipeRevision: revision,
            observed: observed, resolvedBinding: resolvedBinding, inputs: inputs,
            adapterSupportsExactStep: adapterSupportsExactStep,
            userReviewedExactStep: userReviewedExactStep, userConfirmedEffects: userConfirmedEffects, now: now)
    }

    func consumeStep(run: inout WorkflowRun, permit: WorkflowStepPermit, fresh: CapabilityObservation,
                     actualBinding: String, inputs: [String: String], now: Date) throws {
        guard run.recipe.projectID == scope.id else { run.stop(); throw WorkflowError.scope }
        let revision: UUID
        do { revision = try currentRevision(recipeID: run.recipe.id) }
        catch { run.stop(); throw error }
        try run.consumeStep(permit, fresh: fresh, currentProject: scope.id,
            currentRecipeRevision: revision, actualBinding: actualBinding, inputs: inputs, now: now)
    }

    // MARK: private IO, no path supplied by recipe descriptor
    private static func openPrivateDirectory(_ url: URL, create: Bool) throws -> Int32? {
        guard url.isFileURL else { throw WorkflowStoreError.storage }
        var fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT {
            if !create { return nil }
            guard mkdir(url.path, mode_t(0o700)) == 0 || errno == EEXIST else { throw WorkflowStoreError.storage }
            fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { throw WorkflowStoreError.unreadable }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == geteuid(), (st.st_mode & 0o077) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR else {
            close(fd); throw WorkflowStoreError.unreadable
        }
        return fd
    }

    private static func isSafeFile(_ fd: Int32, requirePrivate: Bool, max: Int = 524_288) -> Bool {
        var st = stat()
        return fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
            && st.st_size >= 0 && st.st_size <= max && st.st_nlink == 1
            && (!requirePrivate || (st.st_uid == geteuid() && (st.st_mode & 0o077) == 0))
    }

    private static func readAt(_ dir: Int32, name: String, max: Int, requirePrivate: Bool) throws -> Data? {
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw WorkflowStoreError.unreadable }
        guard isSafeFile(fd, requirePrivate: requirePrivate, max: max) else {
            close(fd); throw WorkflowStoreError.unreadable
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let bytes = try handle.read(upToCount: max + 1) ?? Data()
        guard bytes.count <= max else { throw WorkflowStoreError.unreadable }
        return bytes
    }

    private static func writeBytes(_ fd: Int32, _ bytes: Data) throws {
        let ok = bytes.withUnsafeBytes { b -> Bool in
            guard let base = b.baseAddress else { return bytes.isEmpty }
            var offset = 0
            while offset < b.count {
                let n = Darwin.write(fd, base.advanced(by: offset), b.count-offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
        guard ok, fsync(fd) == 0 else { throw WorkflowStoreError.storage }
    }

    private static func writeAtomic(at dir: Int32, name: String, bytes: Data, replace: Bool = true) throws {
        let temporary = ".workflow-" + UUID().uuidString + ".tmp"
        let fd = openat(dir, temporary, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw WorkflowStoreError.storage }
        defer { close(fd); _ = unlinkat(dir, temporary, 0) }
        try writeBytes(fd, bytes)
        if replace {
            guard renameat(dir, temporary, dir, name) == 0 else { throw WorkflowStoreError.storage }
        } else {
            // Atomic no-overwrite export: destination link creation fails if
            // already exists; never follow or overwrite an existing path.
            guard linkat(dir, temporary, dir, name, 0) == 0 else { throw WorkflowStoreError.storage }
        }
        _ = fsync(dir) // best effort metadata flush; rename/link already committed.
    }

    static func readImportFile(_ url: URL) throws -> Data {
        guard url.isFileURL else { throw WorkflowStoreError.invalid }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw WorkflowStoreError.unreadable }
        guard isSafeFile(fd, requirePrivate: false, max: 64 * 1024) else { close(fd); throw WorkflowStoreError.unreadable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let bytes = try handle.read(upToCount: 64*1024+1) ?? Data()
        try validateImport(bytes)
        return bytes
    }

    /// Only after an owner-selected local Save panel destination. New file
    /// 0600, no overwrite, no uploading or external sharing.
    static func exportToNewFile(_ bytes: Data, userSelectedURL url: URL, confirmed: Bool) throws {
        guard confirmed else { throw WorkflowStoreError.consent }
        try validateImport(bytes)
        guard url.isFileURL, !url.lastPathComponent.isEmpty else { throw WorkflowStoreError.invalid }
        let parent = url.deletingLastPathComponent()
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw WorkflowStoreError.storage }
        defer { close(fd) }
        try writeAtomic(at: fd, name: url.lastPathComponent, bytes: bytes, replace: false)
    }
}
