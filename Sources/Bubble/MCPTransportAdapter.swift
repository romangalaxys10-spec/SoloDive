// Actual bounded HTTPS candidate and separately authorized self-contained native
// stdio candidate. Default UI does not call these. Call only from the serialized
// manager below after one-shot policy consumption; never directly from model text.
import Foundation
import CryptoKit
import Darwin
import Security
import LocalAuthentication

// Request-scoped, bounded SSE decoder. No open-ended GET/listen, reconnect,
// event-ID replay or autonomous server requests. Wait for final stream close;
// a server that never closes times out conservatively.
enum MCPSSE {
    static func finalMessage(_ bytes: Data, expectedID: String) throws -> Data {
        guard bytes.count <= MCPStrictJSON.limit, let stream = String(data: bytes, encoding: .utf8) else { throw MCPWireFailure.limit }
        var dataLines: [String] = []
        var event: String?
        var final: Data?
        var eventCount = 0
        func flush() throws {
            defer { dataLines.removeAll(); event = nil }
            guard !dataLines.isEmpty else { return }
            eventCount += 1
            guard eventCount <= 100, event == nil || event == "message" else { throw MCPWireFailure.unsupportedResult }
            let text = dataLines.joined(separator: "\n")
            guard !text.isEmpty else { return }
            let data = Data(text.utf8)
            let object = try MCPStrictJSON.object(data)
            guard object["jsonrpc"] as? String == "2.0", final == nil else { throw MCPWireFailure.malformedResponse }
            if let id = object["id"] as? String {
                guard id == expectedID, object["method"] == nil else { throw MCPWireFailure.wrongID }
                final = data
            } else {
                guard object["id"] == nil, let method = object["method"] as? String,
                      ["notifications/progress", "notifications/message"].contains(method) else { throw MCPWireFailure.unsupportedResult }
                // Deliberately ignore untrusted notification bodies.
            }
        }
        let normalized = stream.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        if normalized.hasSuffix("\n") { lines.removeLast() } // trailing split artifact is not a blank SSE event line
        for line in lines {
            if line.isEmpty { try flush(); continue }
            if line.hasPrefix(":") { continue }
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let field = String(parts[0])
            var value = parts.count == 2 ? String(parts[1]) : ""
            if value.hasPrefix(" ") { value.removeFirst() }
            switch field {
            case "data": dataLines.append(value)
            case "event": event = value
            case "id", "retry": break
            default: break
            }
        }
        // Incomplete event is never accepted at abrupt EOF.
        guard dataLines.isEmpty, let final else { throw MCPWireFailure.malformedResponse }
        return final
    }
}

private final class MCPHTTPDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let endpoint: MCPEndpoint
    let expectedNotification: Bool
    let completion = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var data = Data()
    private var response: HTTPURLResponse?
    private var failure: MCPWireFailure?
    private var done = false
    init(endpoint: MCPEndpoint, expectedNotification: Bool) {
        self.endpoint = endpoint; self.expectedNotification = expectedNotification
    }

    private func fail(_ reason: MCPWireFailure) { lock.lock(); if failure == nil { failure = reason }; lock.unlock() }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        fail(.redirect); completionHandler(nil); task.cancel()
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil) // normal OS TLS validation
        } else {
            fail(.unauthorized); completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            fail(.unauthorized); completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse,
              let original = http.url?.absoluteString,
              endpoint.permitsHTTPDestination(original, redirected: false) else { fail(.redirect); completionHandler(.cancel); return }
        let status = http.statusCode
        guard (expectedNotification ? status == 202 : status == 200) else {
            let reason: MCPWireFailure = (300...399).contains(status) ? .redirect : ([401,403].contains(status) ? .unauthorized : .httpStatus(status))
            fail(reason); completionHandler(.cancel); return
        }
        guard response.expectedContentLength <= Int64(MCPStrictJSON.limit) else { fail(.limit); completionHandler(.cancel); return }
        if !expectedNotification {
            guard let type = response.mimeType?.lowercased(), ["application/json", "text/event-stream"].contains(type) else {
                fail(.invalidTransport); completionHandler(.cancel); return
            }
        }
        lock.lock(); self.response = http; lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let oversize = data.count > MCPStrictJSON.limit - self.data.count || (expectedNotification && !data.isEmpty)
        if oversize { if failure == nil { failure = .limit } }
        else { self.data.append(data) }
        lock.unlock()
        if oversize { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        if error != nil && failure == nil {
            let ns = error! as NSError
            failure = ns.code == NSURLErrorTimedOut ? .timeout : (ns.code == NSURLErrorCancelled ? .cancelled : .transport)
        }
        if !done { done = true; lock.unlock(); completion.signal() } else { lock.unlock() }
    }

    func result(request: MCPWireRequest) throws -> MCPWireResponse {
        lock.lock(); defer { lock.unlock() }
        if let failure { throw failure }
        guard let response else { throw MCPWireFailure.transport }
        let session = response.value(forHTTPHeaderField: "MCP-Session-Id")
        if request.id == nil {
            guard data.isEmpty else { throw MCPWireFailure.malformedResponse }
            return .init(message:nil,sessionID:session)
        }
        if response.mimeType?.lowercased() == "text/event-stream" {
            return .init(message:try MCPSSE.finalMessage(data,expectedID:request.id!),sessionID:session)
        }
        return .init(message:data,sessionID:session)
    }
}

final class MCPHTTPSWireTransport: MCPWireTransport {
    let binding: MCPTransportBinding
    private let endpoint: MCPEndpoint
    private let account: String?
    private let secretLookup: (String) -> String?
    private let protocolClasses: [AnyClass]?
    private let lock = NSLock()
    private var activeSession: URLSession?
    private var cancelled = false

    fileprivate init(profile: MCPProfile, binding: MCPTransportBinding, secretLookup: @escaping (String)->String?,
                     protocolClasses: [AnyClass]? = nil) throws {
        guard case .https = profile.endpoint, binding.matches(profile.endpoint) else { throw MCPWireFailure.invalidTransport }
        self.binding = binding; endpoint = profile.endpoint; account = profile.keychainAccount
        self.secretLookup = secretLookup; self.protocolClasses = protocolClasses
    }

    // Pure request construction for fixture evidence. No real auth secret appears
    // in logs. Only a per-profile exact account can supply the Authorization value.
    func makeRequest(_ request: MCPWireRequest, deadline: Date) throws -> URLRequest {
        guard case let .https(raw, _) = endpoint, let url = URL(string: raw), endpoint.permitsHTTPDestination(raw, redirected:false),
              request.body.count <= MCPStrictJSON.limit else { throw MCPWireFailure.invalidTransport }
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { throw MCPWireFailure.timeout }
        let decoded = try MCPStrictJSON.object(request.body)
        guard decoded["method"] as? String == request.method, decoded["id"] as? String == request.id,
              request.id != nil || decoded["id"] == nil,
              ["initialize","notifications/initialized","server/discover","tools/list","tools/call"].contains(request.method) else { throw MCPWireFailure.invalidTransport }
        var out = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:min(4,remaining))
        out.httpMethod = "POST"; out.httpBody = request.body
        out.setValue("application/json",forHTTPHeaderField:"Content-Type")
        out.setValue("application/json, text/event-stream",forHTTPHeaderField:"Accept")
        if request.era == .modern {
            let params = decoded["params"] as? [String: Any], meta = params?["_meta"] as? [String: Any]
            guard request.sessionID == nil, meta?["io.modelcontextprotocol/protocolVersion"] as? String == request.era.rawValue else { throw MCPWireFailure.invalidTransport }
            out.setValue(request.era.rawValue,forHTTPHeaderField:"MCP-Protocol-Version")
            out.setValue(request.method,forHTTPHeaderField:"Mcp-Method")
            if request.method == "tools/call" {
                guard let name = request.toolName, params?["name"] as? String == name,
                      name.utf8.count <= 128, !name.isEmpty,
                      name.unicodeScalars.allSatisfy({ CharacterSet(charactersIn:"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-").contains($0) }) else { throw MCPWireFailure.invalidTransport }
                out.setValue(name,forHTTPHeaderField:"Mcp-Name")
            }
        } else {
            if request.method != "initialize" { out.setValue(request.era.rawValue,forHTTPHeaderField:"MCP-Protocol-Version") }
            if let session = request.sessionID {
                guard request.method != "initialize", !session.isEmpty, session.utf8.count <= 256, session.utf8.allSatisfy({(33...126).contains($0)}) else { throw MCPWireFailure.invalidTransport }
                out.setValue(session,forHTTPHeaderField:"MCP-Session-Id")
            }
        }
        if let account {
            guard let token = secretLookup(account), !token.isEmpty, token.utf8.count <= 4096,
                  token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw MCPWireFailure.unauthorized }
            out.setValue("Bearer " + token,forHTTPHeaderField:"Authorization")
        }
        return out
    }

    func exchange(_ request: MCPWireRequest, deadline: Date) throws -> MCPWireResponse {
        let urlRequest = try makeRequest(request,deadline:deadline)
        let interval = min(4, deadline.timeIntervalSinceNow)
        guard interval > 0 else { throw MCPWireFailure.timeout }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil; config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = interval; config.timeoutIntervalForResource = interval
        if let protocolClasses { config.protocolClasses = protocolClasses } // injected tests only
        let delegate = MCPHTTPDelegate(endpoint:endpoint,expectedNotification:request.id == nil)
        let session = URLSession(configuration:config,delegate:delegate,delegateQueue:nil)
        lock.lock()
        guard !cancelled, activeSession == nil else { lock.unlock(); session.invalidateAndCancel(); throw MCPWireFailure.closed }
        activeSession = session
        let task = session.dataTask(with:urlRequest)
        task.resume()
        lock.unlock()
        defer {
            session.invalidateAndCancel()
            lock.lock(); activeSession = nil; lock.unlock()
        }
        guard delegate.completion.wait(timeout:.now() + interval) == .success else {
            task.cancel(); cancel(); throw MCPWireFailure.timeout
        }
        lock.lock(); let wasCancelled = cancelled; lock.unlock()
        guard !wasCancelled else { throw MCPWireFailure.cancelled }
        return try delegate.result(request:request)
    }

    func cancel() {
        lock.lock(); cancelled = true; let running = activeSession; lock.unlock()
        running?.invalidateAndCancel()
    }
}

// Exact profile-bounded Keychain read for the final UI wiring. No keyring
// enumeration, no broad account-only lookup, no automatic blocking OS prompt.
// Never call on Settings open; only after explicit connection/call consent.
enum MCPScopedCredentialReader {
    static func read(profile: MCPProfile, requestedAccount: String) -> String? {
        guard profile.enabled, profile.keychainAccount == requestedAccount else { return nil }
        var result: CFTypeRef?
        let context = LAContext(); context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.opensky.solodive-mcp",
            kSecAttrAccount as String: requestedAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context
        ]
        guard SecItemCopyMatching(query as CFDictionary,&result) == errSecSuccess,
              let data = result as? Data, data.count <= 4096,
              let value = String(data:data,encoding:.utf8), !value.isEmpty else { return nil }
        return value
    }
}

// Stdio framing works with injectable fixture channels and an exact native
// executable factory. Each response is a bounded UTF-8 JSON line, no logs on
// stdout, no replay. Cancel closes owned transport; no automatic reconnect.
protocol MCPStdioByteChannel: AnyObject {
    func write(_ bytes: Data, deadline: Date) throws
    func readChunk(deadline: Date) throws -> Data
    func close()
    func verifyLocalShutdown() -> Bool?
    func hasUnsolicitedData() -> Bool
}
extension MCPStdioByteChannel {
    func verifyLocalShutdown() -> Bool? { nil }
    func hasUnsolicitedData() -> Bool { false }
}

final class MCPStdioWireTransport: MCPWireTransport {
    let binding: MCPTransportBinding
    private let channel: MCPStdioByteChannel
    private var buffer = Data()
    private let lock = NSLock()
    private var stopped = false
    fileprivate init(binding: MCPTransportBinding, channel: MCPStdioByteChannel) {
        self.binding = binding; self.channel = channel
    }
    func exchange(_ request: MCPWireRequest, deadline: Date) throws -> MCPWireResponse {
        lock.lock(); let open = !stopped; lock.unlock()
        guard open, deadline > Date(), request.sessionID == nil, request.body.count <= MCPStrictJSON.limit,
              !request.body.contains(10), !request.body.contains(13) else { throw MCPWireFailure.invalidTransport }
        guard buffer.isEmpty, !channel.hasUnsolicitedData() else { throw MCPWireFailure.unsupportedResult }
        var line = request.body; line.append(10)
        try channel.write(line,deadline:deadline)
        guard let id = request.id else { return .init(message:nil,sessionID:nil) }
        for _ in 0..<100 {
            while !buffer.contains(10) {
                guard deadline > Date() else { throw MCPWireFailure.timeout }
                let chunk = try channel.readChunk(deadline:deadline)
                guard !chunk.isEmpty else { throw MCPWireFailure.closed }
                guard chunk.count <= MCPStrictJSON.limit - buffer.count else { throw MCPWireFailure.limit }
                buffer.append(chunk)
            }
            let delimiter = buffer.firstIndex(of:10)!
            var next = Data(buffer[..<delimiter])
            buffer.removeSubrange(...delimiter)
            if next.last == 13 { next.removeLast() }
            let object = try MCPStrictJSON.object(next)
            guard object["jsonrpc"] as? String == "2.0" else { throw MCPWireFailure.malformedResponse }
            if let responseID = object["id"] as? String {
                guard responseID == id, object["method"] == nil else { throw MCPWireFailure.wrongID }
                return .init(message:next,sessionID:nil)
            }
            guard object["id"] == nil, let method = object["method"] as? String,
                  ["notifications/progress","notifications/message"].contains(method) else { throw MCPWireFailure.unsupportedResult }
        }
        throw MCPWireFailure.limit
    }
    func cancel() { lock.lock(); stopped = true; lock.unlock(); channel.close() }
    func verifyLocalShutdown() -> Bool? { channel.verifyLocalShutdown() }
}

// Real stdio is deliberately limited to an approved self-contained native
// Mach-O. Snapshot the exact already-approved byte fingerprint from a no-follow
// file descriptor into a private 0700 temp directory and execute that copy.
// No shell, PATH search, flags, inherited environment, user library or script.
// This is NOT a sandbox: the user must separately approve local executable
// access; unexpected actions by a malicious binary cannot be prevented here.
private final class MCPNativeProcessChannel: MCPStdioByteChannel {
    private let process: Process
    private let stdinPipe: Pipe
    private let stdoutPipe: Pipe
    private let staging: URL
    private let lock = NSLock()
    private var closed = false

    private init(process: Process, stdin: Pipe, stdout: Pipe, staging: URL) {
        self.process = process; stdinPipe = stdin; stdoutPipe = stdout; self.staging = staging
    }

    static func inspectBytes(_ executable: String, deadline: Date) throws -> Data {
        // Disallow known interpreters/runtimes and shell helpers. A malicious
        // renamed binary is not sandboxed or attested by this deny list; owner
        // explicitly trusts the exact pinned program and its code dependencies.
        let base = URL(fileURLWithPath:executable).lastPathComponent.lowercased()
        let blocked = ["sh","bash","zsh","fish","csh","tcsh","dash","ksh","env","sudo","osascript","open","curl","wget","python","ruby","perl","node","nodejs","php","lua","swift","swiftc","osascript","deno","bun","java","js","rscript"]
        guard !blocked.contains(base), !["python","ruby","perl","node","php","lua","swift"].contains(where: { base.hasPrefix($0) && base.dropFirst($0.count).first?.isNumber == true }) else { throw MCPWireFailure.invalidTransport }
        // Require canonical no-symlink resolution; do not follow a replacement.
        guard URL(fileURLWithPath:executable).resolvingSymlinksInPath().path == executable else { throw MCPWireFailure.invalidTransport }
        let fd = Darwin.open(executable, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw MCPWireFailure.invalidTransport }
        defer { Darwin.close(fd) }
        var fs = statfs()
        guard fstatfs(fd,&fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0, deadline > Date() else { throw MCPWireFailure.invalidTransport }
        var st = stat()
        guard fstat(fd,&st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size >= 4,
              st.st_size <= 33_554_432, st.st_mode & S_IXUSR != 0 else { throw MCPWireFailure.invalidTransport }
        var bytes = Data(), scratch = [UInt8](repeating:0,count:65_536)
        while true {
            guard deadline > Date() else { throw MCPWireFailure.timeout }
            let n = scratch.withUnsafeMutableBytes { Darwin.read(fd,$0.baseAddress,$0.count) }
            if n == 0 { break }
            if n < 0 { if errno == EINTR { continue }; throw MCPWireFailure.transport }
            guard n <= 33_554_432 - bytes.count else { throw MCPWireFailure.limit }
            bytes.append(contentsOf:scratch.prefix(n))
        }
        let magic = Array(bytes.prefix(4))
        // Native Mach-O 64 or universal. No interpreter/script/shell fallback.
        guard ([UInt8(0xcf),0xfa,0xed,0xfe] == magic || [0xca,0xfe,0xba,0xbe] == magic || [0xca,0xfe,0xba,0xbf] == magic) else { throw MCPWireFailure.invalidTransport }
        return bytes
    }

    static func open(profile: MCPProfile, binding: MCPTransportBinding, localExecutionExplicitlyApproved: Bool, deadline: Date) throws -> MCPNativeProcessChannel {
        guard localExecutionExplicitlyApproved, binding.matches(profile.endpoint),
              case let .stdio(executable, fingerprint, script, scriptDigest) = binding,
              script == nil, scriptDigest == nil else { throw MCPWireFailure.consent }
        let bytes = try inspectBytes(executable,deadline:deadline)
        guard SHA256.hash(data:bytes).map({String(format:"%02x",$0)}).joined() == fingerprint else { throw MCPWireFailure.invalidTransport }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("solodive-mcp-owned.XXXXXX").path
        var pattern = Array(temp.utf8CString)
        guard let path = pattern.withUnsafeMutableBufferPointer({ p in mkdtemp(p.baseAddress!).map { String(cString:$0) } }) else { throw MCPWireFailure.transport }
        let staging = URL(fileURLWithPath:path,isDirectory:true)
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at:staging) } }
        let binary = staging.appendingPathComponent("approved-mcp")
        try bytes.write(to:binary,options:.withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions:0o500],ofItemAtPath:binary.path)
        guard SHA256.hash(data:try Data(contentsOf:binary)).map({String(format:"%02x",$0)}).joined() == fingerprint else { throw MCPWireFailure.invalidTransport }
        let child = Process()
        let input = Pipe(), output = Pipe()
        child.executableURL = binary; child.arguments = []
        child.environment = [:]; child.currentDirectoryURL = staging
        child.standardInput = input; child.standardOutput = output; child.standardError = FileHandle.nullDevice
        let writeFD = input.fileHandleForWriting.fileDescriptor
        let readFD = output.fileHandleForReading.fileDescriptor
        guard fcntl(writeFD,F_SETNOSIGPIPE,1) == 0,
              fcntl(writeFD,F_SETFL,O_NONBLOCK) == 0, fcntl(readFD,F_SETFL,O_NONBLOCK) == 0 else { throw MCPWireFailure.transport }
        guard deadline > Date() else { throw MCPWireFailure.timeout }
        try child.run()
        // Foundation owns child-side pipe endpoints after Process.run. Never
        // access any user's other process or use global input.
        keep = true
        return .init(process:child,stdin:input,stdout:output,staging:staging)
    }

    private func wait(fd: Int32, events: Int16, deadline: Date) throws {
        // Short polls make external cancel responsive; cap elapsed with
        // monotonic outer deadline supplied by coordinator's bounded request.
        let upper = DispatchTime.now() + min(4,max(0,deadline.timeIntervalSinceNow))
        while deadline > Date(), DispatchTime.now() < upper {
            lock.lock(); let stopped = closed; lock.unlock()
            guard !stopped else { throw MCPWireFailure.cancelled }
            var p = pollfd(fd:fd,events:events,revents:0)
            let status = poll(&p,1,40)
            if status > 0 {
                if p.revents & events != 0 { return }
                if p.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { throw MCPWireFailure.closed }
            } else if status < 0 && errno != EINTR { throw MCPWireFailure.transport }
        }
        throw MCPWireFailure.timeout
    }

    func write(_ bytes: Data, deadline: Date) throws {
        guard bytes.count <= MCPStrictJSON.limit + 1 else { throw MCPWireFailure.limit }
        let fd = stdinPipe.fileHandleForWriting.fileDescriptor
        var offset = 0
        let end = min(deadline,Date().addingTimeInterval(4))
        while offset < bytes.count {
            try wait(fd:fd,events:Int16(POLLOUT),deadline:end)
            let n = bytes.withUnsafeBytes { Darwin.write(fd,$0.baseAddress!.advanced(by:offset),bytes.count-offset) }
            if n > 0 { offset += n }
            else if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
            else { throw MCPWireFailure.transport }
        }
    }
    func readChunk(deadline: Date) throws -> Data {
        let fd = stdoutPipe.fileHandleForReading.fileDescriptor
        let end = min(deadline,Date().addingTimeInterval(4))
        while end > Date() {
            try wait(fd:fd,events:Int16(POLLIN),deadline:end)
            var bytes = [UInt8](repeating:0,count:16_384)
            let n = bytes.withUnsafeMutableBytes { Darwin.read(fd,$0.baseAddress,$0.count) }
            if n > 0 { return Data(bytes.prefix(n)) }
            if n == 0 { return Data() }
            if errno == EAGAIN || errno == EINTR { continue }
            throw MCPWireFailure.transport
        }
        throw MCPWireFailure.timeout
    }
    func hasUnsolicitedData() -> Bool {
        var p = pollfd(fd:stdoutPipe.fileHandleForReading.fileDescriptor,events:Int16(POLLIN),revents:0)
        return poll(&p,1,0) != 0
    }
    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        // Terminate only this owned Foundation child, not an arbitrary PID.
        if process.isRunning { process.terminate() }
        lock.unlock()
    }
    func verifyLocalShutdown() -> Bool? {
        let wait = DispatchTime.now() + 0.3
        while process.isRunning && DispatchTime.now() < wait { Thread.sleep(forTimeInterval:0.01) }
        return !process.isRunning
    }
    deinit {
        close()
        try? stdinPipe.fileHandleForWriting.close()
        try? stdoutPipe.fileHandleForReading.close()
        try? FileManager.default.removeItem(at:staging)
    }
}

// Read-only scope supplied by the current Settings store. Remote readOnlyHint
// alone is NOT authority: user-configured exact upper bound and per-call preview
// are both checked. Caller must supply an atomic current authorization snapshot,
// NOT a cached model-generated object.
struct MCPAdapterAuthorization {
    let profile: MCPProfile
    let permitsConnection: Bool
    let approvedReadTools: Set<String>
}

final class MCPConnectionAdapter {
    private let lock = NSRecursiveLock()
    private var state: MCPManagerState
    private let currentAuthorization: (UUID) -> MCPAdapterAuthorization?
    private let secretLookup: (String) -> String?
    private var pendingConnection: MCPConnectionPermit?
    private var pendingEra: MCPProtocolEra?
    private var pendingTool: MCPToolPermit?
    private var activeTransport: MCPWireTransport?
    private var session: MCPProtocolSession?
    private var serverID: UUID?
    private var revision: UUID?
    private var catalogue: [MCPListedTool] = []
    private var busy = false
    private var activeRunID: UUID?
    private var activeConnection: MCPConnectionPermit?
    private var unconfirmedLocal: MCPWireTransport?
    private var generation = 0

    // Explicit user test/call actions only; constructor never connects.
    init(configuration: MCPConfiguration,
         currentAuthorization: @escaping (UUID)->MCPAdapterAuthorization?,
         secretLookup: @escaping (String)->String?) {
        state = MCPManagerState(configuration:configuration)
        self.currentAuthorization = currentAuthorization; self.secretLookup = secretLookup
    }

    private func current(_ id: UUID, revision expected: UUID) throws -> MCPAdapterAuthorization {
        guard let auth = currentAuthorization(id), auth.permitsConnection, auth.profile.enabled,
              auth.profile.id == id, auth.profile.revision == expected,
              state.configuration.profiles.first(where: {$0.id == id}) == auth.profile else { throw MCPWireFailure.staleConfig }
        return auth
    }

    // Read-only local child cleanup evidence. No PID/path or credential.
    var hasUnconfirmedLocalShutdown:Bool {
        lock.lock();defer{lock.unlock()};return unconfirmedLocal != nil
    }

    func health(server id: UUID) -> MCPHealth {
        lock.lock(); defer { lock.unlock() }
        let health = state.health(id)
        if health == .tested && (serverID != id || session == nil) { return .notConnected }
        return health
    }
    func listedTools(server id: UUID) -> [MCPListedTool] {
        lock.lock(); defer { lock.unlock() }
        guard serverID == id, let revision, (try? current(id,revision:revision)) != nil else { return [] }
        return catalogue
    }

    // User explicitly selects a local file to inspect. Read one bounded,
    // canonical local native file only; no execution or directory discovery.
    static func inspectNativeExecutable(path: String, userSelectedFile: Bool) throws -> MCPTransportBinding {
        guard userSelectedFile, MCPEndpoint.stdio(executable:path,script:nil).valid else { throw MCPWireFailure.consent }
        let bytes = try MCPNativeProcessChannel.inspectBytes(path,deadline:Date().addingTimeInterval(4))
        let digest = SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined()
        return .stdio(executable:path,executableDigest:digest,script:nil,scriptDigest:nil)
    }

    // UI reviews exact endpoint or resolved binary hash and protocol version.
    // The caller cannot obtain a connection permit from a mere enabled profile.
    func approveConnection(server id: UUID, binding: MCPTransportBinding, era: MCPProtocolEra, userConfirmedExactConnection: Bool, now: Date = Date()) throws -> MCPConnectionPermit {
        lock.lock(); defer { lock.unlock() }
        guard !busy, session == nil, activeTransport == nil, unconfirmedLocal == nil else { throw MCPWireFailure.notReady }
        guard let profile = state.configuration.profiles.first(where: {$0.id == id}) else { throw MCPWireFailure.staleConfig }
        _ = try current(id,revision:profile.revision)
        let permit = try state.approveConnection(server:id,binding:binding,userConfirmed:userConfirmedExactConnection,now:now)
        pendingConnection = permit; pendingEra = era
        return permit
    }

    // Actual production factory. User must explicitly authorize both protocol
    // version and local executable (if any). No caller-supplied argument/env
    // values. HTTPS credential lookup can only use profile.keychainAccount.
    func connect(_ permit: MCPConnectionPermit, era: MCPProtocolEra,
                 userConfirmedProtocolVersion: Bool, localExecutionExplicitlyApproved: Bool = false) throws -> [MCPListedTool] {
        try connectInternal(permit,era:era,userConfirmedProtocolVersion:userConfirmedProtocolVersion) { profile in
            switch profile.endpoint {
            case .https:
                return try MCPHTTPSWireTransport(profile:profile,binding:permit.binding,secretLookup:self.secretLookup)
            case .stdio:
                let channel = try MCPNativeProcessChannel.open(profile:profile,binding:permit.binding,localExecutionExplicitlyApproved:localExecutionExplicitlyApproved,deadline:permit.expiresAt)
                return MCPStdioWireTransport(binding:permit.binding,channel:channel)
            }
        }
    }

    #if AGENT_TEST
    // Fixture factories never available to ordinary production UI.
    func connectFixture(_ permit: MCPConnectionPermit, era: MCPProtocolEra, transport: MCPWireTransport) throws -> [MCPListedTool] {
        try connectInternal(permit,era:era,userConfirmedProtocolVersion:true) { _ in transport }
    }
    func connectHTTPFixture(_ permit: MCPConnectionPermit, era: MCPProtocolEra, protocolClasses: [AnyClass]) throws -> [MCPListedTool] {
        try connectInternal(permit,era:era,userConfirmedProtocolVersion:true) { profile in
            try MCPHTTPSWireTransport(profile:profile,binding:permit.binding,secretLookup:self.secretLookup,protocolClasses:protocolClasses)
        }
    }
    static func stdioFixture(binding: MCPTransportBinding, channel: MCPStdioByteChannel) -> MCPWireTransport {
        MCPStdioWireTransport(binding:binding,channel:channel)
    }
    #endif

    private func connectInternal(_ permit: MCPConnectionPermit, era: MCPProtocolEra, userConfirmedProtocolVersion: Bool,
                                 factory: (MCPProfile)throws->MCPWireTransport) throws -> [MCPListedTool] {
        lock.lock()
        var consumed = false
        let initialGeneration = generation
        let localSession: MCPProtocolSession
        do {
            guard !Thread.isMainThread, !busy, pendingConnection == permit, pendingEra == era, userConfirmedProtocolVersion else { throw MCPWireFailure.consent }
            pendingConnection = nil; pendingEra = nil
            let auth = try current(permit.serverID,revision:permit.revision)
            try state.consumeConnection(permit,observedBinding:permit.binding,now:Date()); consumed = true
            let transport = try factory(auth.profile) // authorized local child may launch here
            guard transport.binding == permit.binding else { transport.cancel(); throw MCPWireFailure.invalidTransport }
            activeTransport = transport; activeConnection = permit
            localSession = MCPProtocolSession(transport:transport,era:era)
            busy = true
            lock.unlock()
        } catch {
            if consumed { try? state.finishConnection(permit,tools:[],now:Date(),success:false) }
            lock.unlock()
            throw error as? MCPWireFailure ?? .consent
        }
        do {
            let tools = try localSession.connect(deadline:permit.expiresAt)
            lock.lock(); defer { lock.unlock() }
            guard generation == initialGeneration else { throw MCPWireFailure.cancelled }
            _ = try current(permit.serverID,revision:permit.revision)
            try state.finishConnection(permit,tools:tools.compactMap { item in item.serverReadOnlyHint ? item.descriptor : nil },now:Date(),success:true)
            session = localSession; serverID = permit.serverID; revision = permit.revision
            catalogue = tools; busy = false; activeConnection = nil
            return tools
        } catch {
            localSession.close()
            lock.lock()
            try? state.finishConnection(permit,tools:[],now:Date(),success:false)
            preserveUnconfirmedLocal(activeTransport)
            let localUnknown=unconfirmedLocal != nil
            activeConnection = nil
            session = nil; serverID = nil; revision = nil; activeTransport = nil
            catalogue = []; busy = false
            lock.unlock()
            if localUnknown {throw MCPWireFailure.uncertainEffect}
            throw error as? MCPWireFailure ?? .transport
        }
    }

    func approveReadCall(server id: UUID, tool name: String, canonicalArguments: Data, runID: UUID,
                         userConfirmedExactReadAndFreshList: Bool, now: Date = Date()) throws -> MCPToolPermit {
        lock.lock(); defer { lock.unlock() }
        guard !busy, serverID == id, let revision, session != nil else { throw MCPWireFailure.notReady }
        let auth = try current(id,revision:revision)
        guard auth.approvedReadTools.contains(name),
              let tool = catalogue.first(where: {$0.name == name}), tool.serverReadOnlyHint, tool.descriptor != nil,
              userConfirmedExactReadAndFreshList else { throw MCPWireFailure.scope }
        let permit = try state.approveCall(server:id,tool:name,arguments:canonicalArguments,runID:runID,effect:.readOnly,
                                          userConfirmedExactArguments:true,now:now)
        pendingTool = permit
        return permit
    }

    func executeRead(_ permit: MCPToolPermit, arguments: Data) throws -> MCPTextResult {
        lock.lock()
        let localSession: MCPProtocolSession
        let localTransport: MCPWireTransport
        let initialGeneration = generation
        do {
            guard !Thread.isMainThread, !busy, pendingTool == permit, permit.effect == .readOnly,
                  let session, let activeTransport, serverID == permit.serverID, revision == permit.revision,
                  Date() >= permit.expiresAt.addingTimeInterval(-15), Date() <= permit.expiresAt else { throw MCPWireFailure.notReady }
            // Before any fresh tools/list wire, reject changed args and scopes.
            guard let item = catalogue.first(where: {$0.name == permit.tool}), let descriptor = item.descriptor,
                  descriptor.validates(arguments:arguments),
                  SHA256.hash(data:arguments).map({String(format:"%02x",$0)}).joined() == permit.argumentsDigest else { throw MCPWireFailure.scope }
            let auth = try current(permit.serverID,revision:permit.revision)
            guard auth.approvedReadTools.contains(permit.tool) else { throw MCPWireFailure.scope }
            pendingTool = nil
            localSession = session; localTransport = activeTransport; busy = true; activeRunID = permit.runID
            lock.unlock()
        } catch {
            pendingTool = nil; lock.unlock()
            throw error as? MCPWireFailure ?? .consent
        }
        var dispatched = false
        do {
            // Explicit approval included the fresh read-only tools/list check.
            // Never use stale catalogue digest or a model-generated assumption.
            let fresh = try localSession.listTools(deadline:permit.expiresAt)
            guard let item = fresh.first(where: {$0.name == permit.tool}), item.serverReadOnlyHint,
                  let descriptor = item.descriptor, descriptor.schemaDigest == permit.schemaDigest else { throw MCPWireFailure.unsupportedTool }
            lock.lock()
            do {
                guard generation == initialGeneration else { throw MCPWireFailure.cancelled }
                let auth = try current(permit.serverID,revision:permit.revision)
                guard auth.approvedReadTools.contains(permit.tool) else { throw MCPWireFailure.scope }
                try state.consumeCall(permit,observedBinding:localTransport.binding,freshToolSchemaDigest:descriptor.schemaDigest,arguments:arguments,now:Date())
                dispatched = true
                lock.unlock()
            } catch {
                lock.unlock(); throw error
            }
            // Transport cancellation races are checked by the transport itself.
            // The real adapter never retries even a nominally read-only call.
            let result = try localSession.callReadOnly(tool:item,canonicalArguments:arguments,deadline:permit.expiresAt)
            lock.lock(); defer { lock.unlock() }
            guard generation == initialGeneration, (try? current(permit.serverID,revision:permit.revision)) != nil else { throw MCPWireFailure.cancelled }
            try state.finishCall(permit,now:Date(),verifiedTerminal:!result.isError)
            busy = false; activeRunID = nil; catalogue = fresh
            return result
        } catch {
            // Protocol error, timeout, cancellation or server isError AFTER
            // consuming a call is unknown effect, not a verified rollback.
            localSession.close()
            lock.lock()
            if dispatched { try? state.finishCall(permit,now:Date(),verifiedTerminal:false) }
            preserveUnconfirmedLocal(localTransport)
            session = nil; serverID = nil; revision = nil; activeTransport = nil
            catalogue = []; busy = false; activeRunID = nil
            lock.unlock()
            throw dispatched ? MCPWireFailure.uncertainEffect : (error as? MCPWireFailure ?? .transport)
        }
    }

    // Exact run ownership only. User Stop invalidates the pending/active
    // matching run; an unrelated or already completed run cannot close another
    // run's transport. Remote effects after dispatch may remain unknown.
    @discardableResult
    func cancel(runID: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard activeRunID == runID || pendingTool?.runID == runID else { return false }
        generation &+= 1
        state.cancel(runID:runID)
        pendingTool = nil
        if activeRunID == runID {
            catalogue = []
            activeTransport?.cancel()
        }
        return true
    }

    // Only an explicitly requested idle connection close. Never terminate an
    // unrelated run. Legacy remote session cleanup is local disconnection only.
    func disconnectIdle(userConfirmed: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        guard userConfirmed else { throw MCPWireFailure.consent }
        guard !busy, activeRunID == nil else { throw MCPWireFailure.notReady }
        generation &+= 1
        pendingConnection = nil; pendingEra = nil; pendingTool = nil; catalogue = []
        session?.close(); activeTransport?.cancel()
        preserveUnconfirmedLocal(activeTransport)
        session = nil; activeTransport = nil; serverID = nil; revision = nil
        if unconfirmedLocal != nil { throw MCPWireFailure.uncertainEffect }
    }

    private func preserveUnconfirmedLocal(_ transport: MCPWireTransport?) {
        if let transport, transport.verifyLocalShutdown() == false { unconfirmedLocal = transport }
    }

    func reconcileLocalShutdown(userConfirmed: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        guard userConfirmed, let transport = unconfirmedLocal, transport.verifyLocalShutdown() == true else { throw MCPWireFailure.uncertainEffect }
        unconfirmedLocal = nil
    }

    @discardableResult
    func cancelConnection(_ permit: MCPConnectionPermit) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard pendingConnection == permit || activeConnection == permit else { return false }
        generation &+= 1; pendingConnection = nil; pendingEra = nil
        if activeConnection == permit { activeTransport?.cancel() }
        return true
    }

    // Configuration replacement must explicitly close session first; ordinary
    // Settings changes revoke old authorizations through current() even before
    // replacement. No reconnect or legacy fallback.
    func replaceConfiguration(_ config: MCPConfiguration) throws {
        lock.lock(); defer { lock.unlock() }
        guard !busy else { throw MCPWireFailure.notReady }
        generation &+= 1
        try state.replaceConfiguration(config)
        session?.close(); activeTransport?.cancel()
        preserveUnconfirmedLocal(activeTransport)
        session = nil; activeTransport = nil; serverID = nil; revision = nil
        pendingConnection = nil; pendingEra = nil; pendingTool = nil; catalogue = []
    }

    func reconcileUnknownRun(runID: UUID, observedTerminal: Bool, userConfirmed: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        guard !busy else { throw MCPWireFailure.notReady }
        try state.reconcileUnknownRun(runID,observedTerminal:observedTerminal,userConfirmed:userConfirmed)
    }
}
