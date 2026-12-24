// Synthetic bundled MCP test peer. No filesystem reads, network, process spawn,
// environment use, user data or side effects. Reads JSON lines, replies fixed.
import Foundation
while let line = readLine() {
    guard let bytes = line.data(using:.utf8), let request = try? JSONSerialization.jsonObject(with:bytes) as? [String:Any],
          request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String else { exit(2) }
    if method == "notifications/initialized" { continue }
    guard let id = request["id"] as? String else { exit(3) }
    var result: [String:Any]
    switch method {
    case "initialize":
        result = ["protocolVersion":"2025-11-25","capabilities":["tools":[:]],"serverInfo":["name":"synthetic","version":"1"]]
    case "server/discover":
        result = ["resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":["tools":[:]]]
    case "tools/list":
        result = ["resultType":"complete","tools":[["name":"fixture.read","annotations":["readOnlyHint":true],
            "inputSchema":["type":"object","properties":["q":["type":"string"]],"required":["q"],"additionalProperties":false]]]]
    case "tools/call":
        guard let params = request["params"] as? [String:Any], params["name"] as? String == "fixture.read",
              let args = params["arguments"] as? [String:Any], args["q"] as? String == "synthetic" else { exit(4) }
        result = ["resultType":"complete","content":[["type":"text","text":"fixture result"]],"isError":false]
    default: exit(5)
    }
    let data = try! JSONSerialization.data(withJSONObject:["jsonrpc":"2.0","id":id,"result":result],options:[.sortedKeys])
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data([10]))
}
