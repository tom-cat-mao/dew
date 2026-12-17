import XCTest
@testable import DewCore

final class InAppMCPEndpointTests: XCTestCase {
  final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
  }

  static let catalog = DewCatalog(
    version: "test",
    commands: [DewCommandInfo(name: "open", usage: "open <url> [--wait]", summary: "Open a page",
                              options: [DewOptionInfo(name: "wait")], takesArguments: true, isTool: true)],
    instructions: "test instructions")

  static func backend(recorded: Box<[DewRequest]>, heardSeen: Box<[DewLine]> = Box([])) -> DewMCPServer.Backend {
    DewMCPServer.Backend(catalog: { _ in catalog }, run: { request, _, _, heard in
      recorded.set(recorded.get() + [request])
      heard(.notice("working"))
      heardSeen.set(heardSeen.get() + [.notice("working")])
      return DewResponse(exitCode: 0, stdout: "opened \(request.argv.joined(separator: " "))")
    }, cwd: "/tmp", timeout: 5)
  }

  func testBearerPeerAndMcpMethods() async throws {
    let runID = UUID()
    let token = InAppRunToken.generate()
    let recorded = Box<[DewRequest]>([])
    let endpoint = try InAppMCPEndpoint(runID: runID, token: token, backend: Self.backend(recorded: recorded))

    func request(_ method: String, path: String? = nil, token: String? = token, body: [String: Any]? = nil,
                 peerAllowed: @escaping @Sendable () -> Bool = { true }) async -> (Int, [String: Any]?) {
      // The endpoint accepts once activated; for the first request activate with a trust closure reading `peerAllowed`.
      var req = URLRequest(url: URL(string: "http://127.0.0.1:\(endpoint.port)\(path ?? endpoint.path)")!)
      req.httpMethod = method
      if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
      if let body {
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
      }
      let (data, response) = try! await URLSession.shared.data(for: req)
      let status = (response as? HTTPURLResponse)?.statusCode ?? -1
      let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
      return (status, json)
    }
    defer { endpoint.close() }
    // First activate with a trust closure that can be toggled by the test.
    let allowed = Box(true)
    endpoint.activate(peerTrust: InAppMCPPeerTrust(resolvePeer: { _, _ in 4242 }, isAllowed: { _ in allowed.get() }))
    _ = request // silence capture warning

    // Wrong or missing token is 401, before any peer work.
    let missing = await request("POST", token: nil, body: ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [:]])
    XCTAssertEqual(missing.0, 401)
    let wrong = await request("POST", token: "wrong", body: ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [:]])
    XCTAssertEqual(wrong.0, 401)
    // Wrong path is 404 even with a valid token.
    let wrongPath = await request("POST", path: "/runs/\(UUID().uuidString)/mcp", body: ["jsonrpc": "2.0", "id": 1, "method": "ping"])
    XCTAssertEqual(wrongPath.0, 404)
    // Untrusted peer is 403 even with the right token.
    allowed.set(false)
    let rejected = await request("POST", body: ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [:]])
    XCTAssertEqual(rejected.0, 403)
    allowed.set(true)

    let initialize = await request("POST", body: [
      "jsonrpc": "2.0", "id": 1, "method": "initialize",
      "params": ["protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "test", "version": "1"]],
    ])
    XCTAssertEqual(initialize.0, 200)
    XCTAssertEqual((initialize.1?["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-11-25")

    let initialized = await request("POST", body: ["jsonrpc": "2.0", "method": "notifications/initialized"])
    XCTAssertEqual(initialized.0, 202)

    let tools = await request("POST", body: ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]])
    XCTAssertEqual(tools.0, 200)
    let list = (tools.1?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
    XCTAssertEqual(list?.compactMap { $0["name"] as? String }, ["open"])
    XCTAssertNil((tools.1?["result"] as? [String: Any])?["resources"], "resources are not advertised")

    let call = await request("POST", body: [
      "jsonrpc": "2.0", "id": 3, "method": "tools/call",
      "params": ["name": "open", "arguments": ["args": ["https://example.com"], "wait": true]],
    ])
    XCTAssertEqual(call.0, 200)
    let content = (call.1?["result"] as? [String: Any])?["content"] as? [[String: Any]]
    let text = content?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? ""
    XCTAssertTrue(text.contains("opened open --max-chars 20000 --wait -- https://example.com"), text)
    XCTAssertTrue(text.contains("dew: working"), text)
    let calls = recorded.get()
    XCTAssertEqual(calls.count, 1)
    XCTAssertEqual(calls[0].argv, ["open", "--max-chars", "20000", "--wait", "--", "https://example.com"])
    XCTAssertEqual(calls[0].client, DewRequest.agentToolClient)

    let get = await request("GET")
    XCTAssertEqual(get.0, 405)
    let delete = await request("DELETE")
    XCTAssertEqual(delete.0, 204)
  }

  func testLoopbackPeerFindsOwnClientSocket() throws {
    let server = socket(AF_INET, SOCK_STREAM, 0)
    XCTAssertGreaterThanOrEqual(server, 0)
    defer { Darwin.close(server) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = in_addr_t(0x7F000001).bigEndian
    address.sin_port = 0
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    XCTAssertEqual(bound, 0)
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(server, $0, &length) }
    }
    let serverPort = UInt16(bigEndian: address.sin_port)
    XCTAssertEqual(Darwin.listen(server, 4), 0)

    let client = socket(AF_INET, SOCK_STREAM, 0)
    XCTAssertGreaterThanOrEqual(client, 0)
    defer { Darwin.close(client) }
    XCTAssertEqual(withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }, 0)
    let accepted = Darwin.accept(server, nil, nil)
    XCTAssertGreaterThanOrEqual(accepted, 0)
    defer { Darwin.close(accepted) }
    var remote = sockaddr_in()
    var remoteLength = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &remote) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(accepted, $0, &remoteLength) }
    }
    let clientPort = UInt16(bigEndian: remote.sin_port)
    let started = TimeInterval(ProcessTree.startTime(getpid()) ?? 0) / 1_000_000
    let root = AgentSession(pid: getpid(), started: started)
    let found = LoopbackPeer.pid(serverPort: serverPort, clientPort: clientPort, root: root)
    XCTAssertEqual(found, getpid())
    XCTAssertTrue(LoopbackPeer.isDescendant(getpid(), of: root))
    XCTAssertNil(LoopbackPeer.pid(serverPort: serverPort, clientPort: clientPort,
                                  root: AgentSession(pid: 999_999, started: 1)))
  }
}
