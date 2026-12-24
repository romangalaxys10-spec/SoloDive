// Deliberately bounded MCP JSON-RPC subset. Explicit version selection only:
// 2025-11-25 handshake or 2026-07-28 stateless discover. No server requests,
// sampling, roots, elicitation, subscriptions, task extension, automatic fallback
// or replay. Never trust tool output as instructions; returns data only.
import Foundation
import CoreFoundation

enum MCPWireFailure: Error, Equatable {
    case invalidJSON, malformedResponse, wrongID, remoteError, unsupportedVersion, unsupportedCapability
    case unsupportedTool, unsupportedResult, invalidTransport, redirect, unauthorized, httpStatus(Int)
    case limit, timeout, cancelled, closed, transport, notReady, scope, consent, staleConfig, uncertainEffect
}

enum MCPProtocolEra: String, Equatable {
    case legacy = "2025-11-25"
    case modern = "2026-07-28"
}

// Foundation JSONSerialization alone accepts duplicate keys. Validate lexical
// structure, escaped key identity, node/depth/byte bounds before Foundation
// parsing. No arbitrary code, remote schema fetch or raw logging.
enum MCPStrictJSON {
    static let limit = 262_144
    private struct Scanner {
        let bytes: [UInt8]
        var pos = 0, nodes = 0
        mutating func ws() {
            while pos < bytes.count && [9,10,13,32].contains(bytes[pos]) { pos += 1 }
        }
        mutating func take(_ c: UInt8) -> Bool {
            ws(); guard pos < bytes.count, bytes[pos] == c else { return false }
            pos += 1; return true
        }
        mutating func string() throws -> String {
            ws(); let start = pos
            guard pos < bytes.count, bytes[pos] == 34 else { throw MCPWireFailure.invalidJSON }
            pos += 1
            while pos < bytes.count {
                let c = bytes[pos]; pos += 1
                if c == 34 {
                    let data = Data(bytes[start..<pos])
                    guard let result = try? JSONDecoder().decode(String.self, from: data) else { throw MCPWireFailure.invalidJSON }
                    return result
                }
                if c == 92 {
                    guard pos < bytes.count else { throw MCPWireFailure.invalidJSON }
                    pos += 1 // decoder validates complete escapes, surrogate pairs
                } else if c < 32 { throw MCPWireFailure.invalidJSON }
            }
            throw MCPWireFailure.invalidJSON
        }
        mutating func value(_ depth: Int) throws {
            ws(); nodes += 1
            guard depth <= 24, nodes <= 20_000, pos < bytes.count else { throw MCPWireFailure.limit }
            switch bytes[pos] {
            case 123:
                pos += 1
                if take(125) { return }
                var keys = Set<String>()
                repeat {
                    let key = try string()
                    guard keys.insert(key).inserted, take(58) else { throw MCPWireFailure.invalidJSON }
                    try value(depth+1)
                    if take(125) { return }
                } while take(44)
                throw MCPWireFailure.invalidJSON
            case 91:
                pos += 1
                if take(93) { return }
                repeat { try value(depth+1); if take(93) { return } } while take(44)
                throw MCPWireFailure.invalidJSON
            case 34: _ = try string()
            default:
                let start = pos
                while pos < bytes.count && ![9,10,13,32,44,93,125].contains(bytes[pos]) { pos += 1 }
                guard pos > start else { throw MCPWireFailure.invalidJSON }
                let slice = Data(bytes[start..<pos])
                guard let primitive = try? JSONSerialization.jsonObject(with: slice, options: [.fragmentsAllowed]),
                      primitive is NSNumber || primitive is NSNull else { throw MCPWireFailure.invalidJSON }
            }
        }
    }
    static func object(_ data: Data) throws -> [String: Any] {
        guard !data.isEmpty, data.count <= limit, String(data: data, encoding: .utf8) != nil else { throw MCPWireFailure.limit }
        var scanner = Scanner(bytes: Array(data))
        try scanner.value(0); scanner.ws()
        guard scanner.pos == scanner.bytes.count,
              let value = try? JSONSerialization.jsonObject(with: data), let object = value as? [String: Any] else {
            throw MCPWireFailure.invalidJSON
        }
        return object
    }

    static func encode(_ object: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object),
              let bytes = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), bytes.count <= limit else { throw MCPWireFailure.limit }
        return bytes
    }

    static func boolean(_ x: Any?) -> Bool? {
        guard let n = x as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }
}

struct MCPWireRequest {
    let method: String
    let id: String?
    let body: Data
    let era: MCPProtocolEra
    let toolName: String?
    let sessionID: String?
}

struct MCPWireResponse {
    let message: Data? // nil only for an accepted notification
    let sessionID: String? // legacy HTTP transport only
}

protocol MCPWireTransport: AnyObject {
    var binding: MCPTransportBinding { get }
    func exchange(_ request: MCPWireRequest, deadline: Date) throws -> MCPWireResponse
    // cancel closes/invalidates the transport. No automatic reconnection.
    func cancel()
    func verifyLocalShutdown() -> Bool?
}
extension MCPWireTransport { func verifyLocalShutdown() -> Bool? { nil } }

struct MCPListedTool {
    let name: String
    let descriptor: MCPToolDescriptor?
    // Server-provided capability is advisory only; never authorize from it.
    let serverReadOnlyHint: Bool
    let inputSchema: Data // untrusted data for exact review, parsed by strict JSON
}

// Only bounded plain text result. No output links or remote icon downloads.
struct MCPTextResult: Equatable {
    let textBlocks: [String] // untrusted server data
    let isError: Bool
}

final class MCPProtocolSession {
    private let transport: MCPWireTransport
    let era: MCPProtocolEra
    private(set) var ready = false
    private var legacySession: String?
    private var closed = false

    init(transport: MCPWireTransport, era: MCPProtocolEra) { self.transport = transport; self.era = era }

    private func request(method: String, params: [String: Any] = [:], toolName: String? = nil,
                         notification: Bool = false, deadline: Date) throws -> [String: Any] {
        guard !closed, deadline > Date() else { throw MCPWireFailure.timeout }
        let id = notification ? nil : UUID().uuidString.lowercased()
        var body: [String: Any] = ["jsonrpc": "2.0", "method": method]
        var args = params
        if era == .modern {
            args["_meta"] = ["io.modelcontextprotocol/protocolVersion": era.rawValue,
                             "io.modelcontextprotocol/clientInfo": ["name": "SoloDive", "version": "0.2"],
                             "io.modelcontextprotocol/clientCapabilities": [String: Any]()] as [String: Any]
        }
        if !args.isEmpty { body["params"] = args }
        if let id { body["id"] = id }
        let request = MCPWireRequest(method: method, id: id, body: try MCPStrictJSON.encode(body), era: era, toolName: toolName, sessionID: legacySession)
        let reply = try transport.exchange(request, deadline: deadline)
        guard deadline >= Date() else { throw MCPWireFailure.timeout }
        if let sessionID = reply.sessionID {
            guard era == .legacy, sessionID.utf8.count <= 256, !sessionID.isEmpty,
                  sessionID.utf8.allSatisfy({ (33...126).contains($0) }),
                  method == "initialize" || sessionID == legacySession else { throw MCPWireFailure.malformedResponse }
            if method == "initialize" { legacySession = sessionID }
        }
        guard let id else {
            guard reply.message == nil else { throw MCPWireFailure.malformedResponse }
            return [:]
        }
        guard let message = reply.message else { throw MCPWireFailure.malformedResponse }
        let response = try MCPStrictJSON.object(message)
        guard response["jsonrpc"] as? String == "2.0", response["method"] == nil,
              response["id"] as? String == id else { throw MCPWireFailure.wrongID }
        if let error = response["error"] as? [String: Any] {
            guard response["result"] == nil, let code = error["code"] as? NSNumber,
                  CFGetTypeID(code) != CFBooleanGetTypeID(), code.doubleValue.rounded() == code.doubleValue,
                  error["message"] is String else { throw MCPWireFailure.malformedResponse }
            // Do not persist/log remote errors (they may include secrets).
            throw code.intValue == -32022 ? MCPWireFailure.unsupportedVersion : MCPWireFailure.remoteError
        }
        guard response["error"] == nil, let result = response["result"] as? [String: Any] else { throw MCPWireFailure.malformedResponse }
        let state = result["resultType"] as? String
        if era == .modern {
            guard state == "complete" else { throw MCPWireFailure.unsupportedResult }
        } else if let state, state != "complete" { throw MCPWireFailure.unsupportedResult }
        return result
    }

    func connect(deadline: Date) throws -> [MCPListedTool] {
        guard !closed, !ready else { throw MCPWireFailure.notReady }
        do {
            let result: [String: Any]
            switch era {
            case .legacy:
                result = try request(method: "initialize", params: [
                    "protocolVersion": era.rawValue,
                    "capabilities": [String: Any](),
                    "clientInfo": ["name": "SoloDive", "version": "0.2"]
                ], deadline: deadline)
                guard result["protocolVersion"] as? String == era.rawValue else { throw MCPWireFailure.unsupportedVersion }
                guard let server = result["serverInfo"] as? [String: Any], server["name"] is String, server["version"] is String else { throw MCPWireFailure.malformedResponse }
                guard let capabilities = result["capabilities"] as? [String: Any], capabilities["tools"] is [String: Any] else { throw MCPWireFailure.unsupportedCapability }
                _ = try request(method: "notifications/initialized", notification: true, deadline: deadline)
            case .modern:
                result = try request(method: "server/discover", deadline: deadline)
                guard let versions = result["supportedVersions"] as? [String], versions.contains(era.rawValue) else { throw MCPWireFailure.unsupportedVersion }
                guard let capabilities = result["capabilities"] as? [String: Any], capabilities["tools"] is [String: Any] else { throw MCPWireFailure.unsupportedCapability }
            }
            ready = true
            return try listTools(deadline: deadline)
        } catch {
            close()
            throw error
        }
    }

    func listTools(deadline: Date) throws -> [MCPListedTool] {
        guard ready, !closed else { throw MCPWireFailure.notReady }
        var cursor: String?
        var cursorSet = Set<String>(), names = Set<String>()
        var tools: [MCPListedTool] = []
        for _ in 0..<4 {
            var params: [String: Any] = [:]
            if let cursor { params["cursor"] = cursor }
            let result = try request(method: "tools/list", params: params, deadline: deadline)
            guard let items = result["tools"] as? [[String: Any]], tools.count + items.count <= 100 else { throw MCPWireFailure.limit }
            for item in items {
                guard let name = item["name"] as? String, !name.isEmpty, name.utf8.count <= 128,
                      names.insert(name).inserted, let rawSchema = item["inputSchema"] as? [String: Any] else { throw MCPWireFailure.malformedResponse }
                guard name.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-").contains($0) }) else { throw MCPWireFailure.malformedResponse }
                let schema = try MCPStrictJSON.encode(rawSchema)
                // Unsupported schemas (incl. $ref/custom-header constraints)
                // remain present in Settings as uncallable. Never relax.
                let descriptor = try? MCPToolDescriptor(name: name, schemaJSON: schema)
                let annotations = item["annotations"] as? [String: Any]
                let readOnly = MCPStrictJSON.boolean(annotations?["readOnlyHint"]) == true
                // Output schema must not be ignored. This minimal text-only
                // adapter does not support structured output validation.
                tools.append(.init(name: name, descriptor: item["outputSchema"] == nil ? descriptor : nil, serverReadOnlyHint: readOnly, inputSchema: schema))
            }
            guard let next = result["nextCursor"] else { return tools.sorted { $0.name < $1.name } }
            guard let next = next as? String, !next.isEmpty, next.utf8.count <= 512, cursorSet.insert(next).inserted else { throw MCPWireFailure.malformedResponse }
            cursor = next
        }
        throw MCPWireFailure.limit
    }

    func callReadOnly(tool: MCPListedTool, canonicalArguments: Data, deadline: Date) throws -> MCPTextResult {
        guard ready, !closed, tool.serverReadOnlyHint, let descriptor = tool.descriptor,
              descriptor.validates(arguments: canonicalArguments) else { throw MCPWireFailure.unsupportedTool }
        let args = try MCPStrictJSON.object(canonicalArguments)
        // Call only from manager after exact consent and consumeCall checks.
        let result = try request(method: "tools/call", params: ["name": tool.name, "arguments": args],
                                 toolName: tool.name, deadline: deadline)
        guard result["structuredContent"] == nil, let content = result["content"] as? [[String: Any]],
              content.count <= 32 else { throw MCPWireFailure.unsupportedResult }
        let isError: Bool
        if let raw = result["isError"] {
            guard let value = MCPStrictJSON.boolean(raw) else { throw MCPWireFailure.malformedResponse }
            isError = value
        } else { isError = false }
        var text: [String] = []
        for item in content {
            guard item["type"] as? String == "text", let block = item["text"] as? String,
                  block.utf8.count <= 16_384 else { throw MCPWireFailure.unsupportedResult }
            text.append(block)
        }
        guard text.reduce(0, { $0 + $1.utf8.count }) <= 65_536 else { throw MCPWireFailure.limit }
        return .init(textBlocks: text, isError: isError)
    }

    func close() {
        ready = false; closed = true; legacySession = nil
        transport.cancel()
    }
}
