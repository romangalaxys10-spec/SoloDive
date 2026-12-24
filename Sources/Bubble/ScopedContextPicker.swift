// R21 local ephemeral attachments. Source capture and external transmission are
// intentionally absent. Host must collect ONLY explicit user selection via
// approved platform APIs and show the exact redacted preview before authorization.
import Foundation
import CryptoKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum ContextSelectionKind: String { case userText, selectedText, window, screenRegion, file, skill }
struct ContextSource: Equatable {
    let kind: ContextSelectionKind
    let selectionID: UUID // exact opaque capture/file selection identity, not a path
    let target: CapabilityTarget? // required for windows/regions/selected text
    var valid: Bool {
        switch kind {
        case .selectedText, .window, .screenRegion: return target?.valid == true
        case .userText, .file, .skill: return target == nil
        }
    }
}

struct ContextDestination: Equatable {
    let providerID: UUID
    let routeDigest: String // exact approved endpoint/model or MCP server/tool + revision
    var valid: Bool { !routeDigest.isEmpty && routeDigest.utf8.count <= 128 }
}

enum ContextPayload: Equatable {
    case text(String)
    case image(Data) // sanitized single-frame PNG; never original capture payload
    var byteCount: Int {
        switch self {
        case let .text(value): return value.utf8.count
        case let .image(bytes): return bytes.count
        }
    }
}
struct ScopedAttachment: Equatable {
    let id: UUID
    let source: ContextSource
    let payload: ContextPayload
}

enum ContextPickerError: Error, Equatable {
    case invalidSource, consent, budget, empty, invalidRedaction, staleApproval, wrongDestination, sensitiveText, invalidImage
}

struct ContextImageRedaction: Equatable {
    // Top-left origin in decoded image pixels (not desktop coordinates).
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

struct ContextReleasePermit: Equatable {
    fileprivate let nonce: UUID
    let projectID: UUID
    let runID: UUID
    let destination: ContextDestination
    let digest: String
    let expiresAt: Date
}

// No Codable, no local disk persistence, no automatic provider upload. One
// coordinator owns the selection. Permission to collect ≠ permission to send.
struct ScopedContextPicker {
    let projectID: UUID
    let runID: UUID
    private(set) var attachments: [ScopedAttachment] = []
    private var permit: ContextReleasePermit?
    private var closed = false
    let byteBudget: Int
    // Text pessimistically charged by UTF-8 byte, not a guessed model tokenizer.
    // Image uses bytes only here; adapter must enforce provider-specific vision
    // token and cost budgets independently before any real send.
    let textTokenBudget: Int

    init(projectID: UUID, runID: UUID, byteBudget: Int = 1_048_576, textTokenBudget: Int = 16_384) {
        self.projectID = projectID; self.runID = runID
        self.byteBudget = max(0, min(byteBudget, 4_194_304))
        self.textTokenBudget = max(0, min(textTokenBudget, 65_536))
    }

    private var bytes: Int { attachments.reduce(0) { $0 + $1.payload.byteCount } }
    private var textBytes: Int {
        attachments.reduce(0) { sum, attachment in
            if case let .text(value) = attachment.payload { return sum + value.utf8.count }
            return sum
        }
    }

    private func verifyCapture(source: ContextSource, userSelected: Bool, observedTarget: CapabilityTarget?) throws {
        guard !closed, userSelected else { throw ContextPickerError.consent }
        guard source.valid, source.target == observedTarget else { throw ContextPickerError.invalidSource }
        guard !attachments.contains(where: { $0.source.selectionID == source.selectionID }), attachments.count < 12 else { throw ContextPickerError.budget }
    }

    // Exact literal redaction chosen by user; no hidden inference/collection.
    // A simple sensitive-pattern tripwire is not a comprehensive secret detector.
    mutating func addText(source: ContextSource, text: String, redact: [String], userSelected: Bool,
                          observedTarget: CapabilityTarget?) throws {
        try verifyCapture(source: source, userSelected: userSelected, observedTarget: observedTarget)
        guard text.utf8.count <= 65_536, !text.isEmpty else { throw ContextPickerError.budget }
        let redacted = try Self.redact(text, literals: redact)
        guard !Self.looksSensitive(redacted) else { throw ContextPickerError.sensitiveText }
        guard bytes + redacted.utf8.count <= byteBudget, textBytes + redacted.utf8.count <= textTokenBudget else { throw ContextPickerError.budget }
        attachments.append(.init(id: UUID(), source: source, payload: .text(redacted))); permit = nil
    }

    mutating func redactText(id: UUID, literals: [String]) throws {
        guard !closed, let index = attachments.firstIndex(where: { $0.id == id }),
              case let .text(text) = attachments[index].payload else { throw ContextPickerError.invalidSource }
        let replacement = try Self.redact(text, literals: literals)
        guard !Self.looksSensitive(replacement) else { throw ContextPickerError.sensitiveText }
        guard bytes - text.utf8.count + replacement.utf8.count <= byteBudget,
              textBytes - text.utf8.count + replacement.utf8.count <= textTokenBudget else { throw ContextPickerError.budget }
        let prior = attachments[index]
        attachments[index] = .init(id: prior.id, source: prior.source, payload: .text(replacement))
        permit = nil
    }

    // Image supplied by explicit source capture adapter, not automatically read
    // from file/screen. Decode one frame, render opaque RGB pixels, apply exact
    // user-selected redaction rectangles, JPEG/EXIF/etc metadata not copied.
    // Require user preview of the emitted PNG at release, not original bytes.
    mutating func addImage(source: ContextSource, imageBytes: Data, redactions: [ContextImageRedaction],
                           userSelected: Bool, observedTarget: CapabilityTarget?) throws {
        try verifyCapture(source: source, userSelected: userSelected, observedTarget: observedTarget)
        guard [.window, .screenRegion, .file].contains(source.kind) else { throw ContextPickerError.invalidSource }
        let clean = try Self.sanitizeImage(imageBytes, redactions: redactions)
        guard bytes + clean.count <= byteBudget else { throw ContextPickerError.budget }
        attachments.append(.init(id: UUID(), source: source, payload: .image(clean))); permit = nil
    }

    mutating func remove(id: UUID) { attachments.removeAll { $0.id == id }; permit = nil }
    mutating func clear() { attachments.removeAll(); permit = nil }
    mutating func closeOnStopOrScopeChange() { clear(); closed = true }

    func previewDigest(destination: ContextDestination) throws -> String {
        guard !closed, destination.valid, !attachments.isEmpty else { throw ContextPickerError.empty }
        var hash = SHA256()
        func digestField(_ value: String) {
            let bytes = Data(value.utf8)
            hash.update(data: Data(String(bytes.count).utf8)); hash.update(data: Data([0])); hash.update(data: bytes)
        }
        digestField(projectID.uuidString); digestField(runID.uuidString)
        digestField(destination.providerID.uuidString); digestField(destination.routeDigest)
        for attachment in attachments {
            digestField(attachment.id.uuidString); digestField(attachment.source.kind.rawValue)
            digestField(attachment.source.selectionID.uuidString)
            if let target = attachment.source.target {
                digestField(target.bundleID); digestField(String(target.pid)); digestField(target.processIncarnation.uuidString)
                digestField(target.windowID); digestField(target.surfaceID); digestField(target.elementID)
            }
            switch attachment.payload {
            case let .text(value): digestField("text"); digestField(value)
            case let .image(data): digestField("image"); digestField(String(data.count)); hash.update(data: data)
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    mutating func approveRelease(destination: ContextDestination, reviewedPreviewDigest: String,
                                 userConfirmedExactDataAndRecipient: Bool, recipientSeparatelyAuthorized: Bool,
                                 now: Date) throws -> ContextReleasePermit {
        guard userConfirmedExactDataAndRecipient, recipientSeparatelyAuthorized else { throw ContextPickerError.consent }
        let digest = try previewDigest(destination: destination)
        guard digest == reviewedPreviewDigest else { throw ContextPickerError.staleApproval }
        let p = ContextReleasePermit(nonce: UUID(), projectID: projectID, runID: runID,
                                     destination: destination, digest: digest, expiresAt: now.addingTimeInterval(15))
        permit = p; return p
    }

    // One use. The coordinator MUST verify the recipient's independently
    // authorized current exact route/provider/tool and use normal budgets.
    // No API, process, or network access takes place here.
    mutating func consumeRelease(_ p: ContextReleasePermit, currentProject: UUID, currentRun: UUID,
                                 currentDestination: ContextDestination, stillAuthorized: Bool, now: Date) throws -> [ScopedAttachment] {
        guard permit == p else { throw ContextPickerError.staleApproval }
        permit = nil
        guard !closed, p.projectID == currentProject, p.runID == currentRun,
              currentProject == projectID, currentRun == runID,
              currentDestination == p.destination, stillAuthorized else { throw ContextPickerError.wrongDestination }
        guard now >= p.expiresAt.addingTimeInterval(-15), now <= p.expiresAt,
              try previewDigest(destination: currentDestination) == p.digest else { throw ContextPickerError.staleApproval }
        let output = attachments
        clear(); closed = true
        return output
    }

    private static func redact(_ text: String, literals: [String]) throws -> String {
        guard literals.count <= 40 else { throw ContextPickerError.invalidRedaction }
        var result = text
        for literal in literals.sorted(by: { $0.utf8.count > $1.utf8.count }) {
            guard !literal.isEmpty, literal.utf8.count <= 2048, result.contains(literal) else { throw ContextPickerError.invalidRedaction }
            result = result.replacingOccurrences(of: literal, with: "[redacted]")
        }
        return result
    }
    private static func looksSensitive(_ text: String) -> Bool {
        let patterns = ["(?i)-----BEGIN [A-Z ]*PRIVATE KEY-----",
                        "(?i)\u{005c}b(?:password|api[_ -]?key|secret|bearer|token)\u{005c}s*[:=]?\u{005c}s*[A-Za-z0-9_+/=-]{10,}",
                        "\u{005c}b(?:ghp_|glpat-|sk-|wak_)[A-Za-z0-9_-]{10,}"]
        return patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    private static func sanitizeImage(_ bytes: Data, redactions: [ContextImageRedaction]) throws -> Data {
        guard bytes.count <= 2_097_152, redactions.count <= 40,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 2048, height <= 2048, width * height <= 2_097_152,
              (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == width, image.height == height,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ContextPickerError.invalidImage
        }
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        for rect in redactions {
            guard rect.x >= 0, rect.y >= 0, rect.width > 0, rect.height > 0,
                  rect.x <= width, rect.y <= height,
                  rect.width <= width - rect.x, rect.height <= height - rect.y else { throw ContextPickerError.invalidRedaction }
            ctx.fill(CGRect(x: rect.x, y: height - rect.y - rect.height, width: rect.width, height: rect.height))
        }
        guard let cleanImage = ctx.makeImage() else { throw ContextPickerError.invalidImage }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            throw ContextPickerError.invalidImage
        }
        CGImageDestinationAddImage(destination, cleanImage, nil)
        guard CGImageDestinationFinalize(destination), output.length <= 1_048_576 else { throw ContextPickerError.budget }
        return output as Data
    }
}
