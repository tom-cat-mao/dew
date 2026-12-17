import Darwin
import Foundation

/// Finds the process behind a loopback TCP connection. `LOCAL_PEERPID` works only for Unix sockets on macOS, so for
/// loopback TCP we scan the candidate process tree's socket file descriptors with `proc_pidfdinfo` and match the
/// client's local/foreign ports (the accepted connection's remote/local pair).
public enum LoopbackPeer {
  /// The pid that owns the connected TCP socket whose local port is `clientPort` and foreign port is `serverPort`.
  /// With `root`, only the process tree rooted at `root` is scanned (the run's child and its descendants).
  public static func pid(serverPort: UInt16, clientPort: UInt16, root: AgentSession? = nil) -> pid_t? {
    let candidates: [pid_t]
    if let root {
      guard isAlive(root) else { return nil }
      candidates = descendantPIDs(of: root.pid)
    } else {
      candidates = allPIDs()
    }
    for pid in candidates where pid > 0 {
      if hasConnectedSocket(pid: pid, localPort: clientPort, foreignPort: serverPort) { return pid }
    }
    return nil
  }

  /// Whether `pid` is `root` or one of its descendants, with the root's start time checked.
  public static func isDescendant(_ pid: pid_t, of root: AgentSession) -> Bool {
    guard isAlive(root) else { return false }
    return descendantPIDs(of: root.pid).contains(pid)
  }

  public static func isAlive(_ session: AgentSession) -> Bool {
    let expected = UInt64(max(0, session.started * 1_000_000))
    guard let started = ProcessTree.startTime(session.pid) else { return false }
    return abs(Double(started) - Double(expected)) <= 2_000
  }

  static func descendantPIDs(of root: pid_t) -> [pid_t] {
    var result: [pid_t] = []
    var queue = [root]
    var seen = Set<pid_t>()
    while let pid = queue.popLast() {
      guard seen.insert(pid).inserted else { continue }
      result.append(pid)
      queue.append(contentsOf: ProcessTree.children(of: pid))
    }
    return result
  }

  static func allPIDs() -> [pid_t] {
    let count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
    guard count > 0 else { return [] }
    var buffer = [pid_t](repeating: 0, count: Int(count) / MemoryLayout<pid_t>.size + 64)
    let bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &buffer, Int32(buffer.count * MemoryLayout<pid_t>.size))
    guard bytes > 0 else { return [] }
    return Array(buffer.prefix(Int(bytes) / MemoryLayout<pid_t>.size)).filter { $0 > 1 }
  }

  static func hasConnectedSocket(pid: pid_t, localPort: UInt16, foreignPort: UInt16) -> Bool {
    let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard bytes > 0 else { return false }
    let capacity = Int(bytes) / MemoryLayout<proc_fdinfo>.size + 8
    var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
    let read = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * MemoryLayout<proc_fdinfo>.size))
    guard read > 0 else { return false }
    let count = Int(read) / MemoryLayout<proc_fdinfo>.size
    for index in 0..<min(count, fds.count) {
      let fd = fds[index]
      guard fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { continue }
      var info = socket_fdinfo()
      let size = Int32(MemoryLayout<socket_fdinfo>.size)
      guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size else { continue }
      guard info.psi.soi_kind == SOCKINFO_TCP else { continue }
      let tcp = info.psi.soi_proto.pri_tcp.tcpsi_ini
      let lport = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.insi_lport))
      let fport = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.insi_fport))
      if lport == localPort, fport == foreignPort { return true }
    }
    return false
  }
}

/// How the in-app MCP bridge decides a loopback connection is the run's agent. Production uses the run's process tree;
/// tests inject a resolver.
public struct InAppMCPPeerTrust: Sendable {
  public var resolvePeer: @Sendable (_ serverPort: UInt16, _ clientPort: UInt16) -> pid_t?
  public var isAllowed: @Sendable (pid_t) -> Bool

  public init(resolvePeer: @escaping @Sendable (UInt16, UInt16) -> pid_t?,
              isAllowed: @escaping @Sendable (pid_t) -> Bool) {
    self.resolvePeer = resolvePeer
    self.isAllowed = isAllowed
  }

  public static func process(_ session: AgentSession) -> InAppMCPPeerTrust {
    InAppMCPPeerTrust(resolvePeer: { serverPort, clientPort in
      LoopbackPeer.pid(serverPort: serverPort, clientPort: clientPort, root: session)
    }, isAllowed: { pid in
      LoopbackPeer.isDescendant(pid, of: session)
    })
  }
}

/// One run's loopback Streamable HTTP MCP endpoint: `http://127.0.0.1:<port>/runs/<runID>/mcp`, bearer token, and a
/// fail-closed loopback peer check. The listener binds in `init` (so the URL exists before the child spawns) and begins
/// accepting only after `activate` records the child process.
public final class InAppMCPEndpoint: @unchecked Sendable {
  public let runID: UUID
  public let token: String
  public let path: String
  public let port: UInt16
  public var url: URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

  private final class Gate: @unchecked Sendable {
    let lock = NSLock()
    var closed = false
    var activeCancellations: [ObjectIdentifier: DewMCPCancellation] = [:]
  }

  private let backend: DewMCPServer.Backend
  private let server: DewMCPServer
  private let queue: DispatchQueue
  private let gate = Gate()
  private var lock: NSLock { gate.lock }
  private var listener: Int32
  private var acceptSource: DispatchSourceRead?
  private var peerTrust: InAppMCPPeerTrust?
  private var activeClients: Set<Int32> = []
  private var closed: Bool {
    get { gate.closed }
    set { gate.closed = newValue }
  }

  public init(runID: UUID, token: String = InAppRunToken.generate(), backend: DewMCPServer.Backend,
              serverVersion: String = "1") throws {
    self.runID = runID
    self.token = token
    self.path = "/runs/\(runID.uuidString)/mcp"
    self.backend = backend
    self.queue = DispatchQueue(label: "dew.local-agent.mcp.\(runID.uuidString)", qos: .userInitiated, attributes: .concurrent)
    let gate = self.gate
    let guardedBackend = DewMCPServer.Backend(
      catalog: { way in
        gate.lock.lock()
        let isClosed = gate.closed
        gate.lock.unlock()
        guard !isClosed else { throw DewToolFailure("endpoint closed", code: 1) }
        return try backend.catalog(way)
      },
      run: { request, timeout, cancel, heard in
        gate.lock.lock()
        if gate.closed || cancel.isCancelled {
          gate.lock.unlock()
          throw DewToolFailure("canceled", code: 1)
        }
        let key = ObjectIdentifier(cancel)
        gate.activeCancellations[key] = cancel
        gate.lock.unlock()
        defer {
          gate.lock.lock()
          gate.activeCancellations.removeValue(forKey: key)
          gate.lock.unlock()
        }
        return try backend.run(request, timeout, cancel, heard)
      },
      cwd: backend.cwd,
      timeout: backend.timeout
    )
    self.server = DewMCPServer(backend: guardedBackend, serverVersion: serverVersion)
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw NSError(domain: "InAppMCP", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Couldn't make MCP listener"]) }
    var reuse: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = in_addr_t(0x7F000001).bigEndian
    address.sin_port = 0
    let bound = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard bound == 0 else {
      Darwin.close(fd)
      throw NSError(domain: "InAppMCP", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Couldn't bind MCP listener"])
    }
    guard listen(fd, 32) == 0 else {
      Darwin.close(fd)
      throw NSError(domain: "InAppMCP", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Couldn't listen for MCP"])
    }
    var actual = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &actual) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    guard named == 0, actual.sin_port != 0 else {
      Darwin.close(fd)
      throw NSError(domain: "InAppMCP", code: 1, userInfo: [NSLocalizedDescriptionKey: "MCP listener has no port"])
    }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    self.listener = fd
    self.port = UInt16(bigEndian: actual.sin_port)
  }

  deinit { close() }

  public var isClosed: Bool {
    lock.lock(); defer { lock.unlock() }
    return closed
  }

  /// Records the child process and starts accepting. Connections that arrived before activation waited in the backlog.
  public func activate(process: AgentSession) {
    activate(peerTrust: .process(process))
  }

  public func activate(peerTrust: InAppMCPPeerTrust) {
    lock.lock()
    guard !closed, acceptSource == nil, listener >= 0 else { lock.unlock(); return }
    self.peerTrust = peerTrust
    let fd = listener
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler { [weak self] in self?.acceptConnections() }
    source.setCancelHandler { Darwin.close(fd) }
    acceptSource = source
    lock.unlock()
    source.resume()
  }

  public func close() {
    lock.lock()
    if closed { lock.unlock(); return }
    closed = true
    let source = acceptSource
    acceptSource = nil
    let fd = listener
    listener = -1
    let cancellations = Array(gate.activeCancellations.values)
    gate.activeCancellations.removeAll()
    // Wake blocked readers while holding `lock` so `serve` cannot close a descriptor and allow OS FD reuse first.
    for client in activeClients { shutdown(client, SHUT_RDWR) }
    activeClients.removeAll()
    lock.unlock()
    if let source {
      source.cancel()
    } else if fd >= 0 {
      Darwin.close(fd)
    }
    for cancellation in cancellations { cancellation.cancel() }
  }

  private func acceptConnections() {
    while true {
      let fd: Int32 = {
        lock.lock(); defer { lock.unlock() }
        return closed ? -1 : listener
      }()
      guard fd >= 0 else { return }
      let client = accept(fd, nil, nil)
      guard client >= 0 else {
        if errno == EINTR { continue }
        return
      }
      lock.lock()
      if closed { lock.unlock(); Darwin.close(client); return }
      activeClients.insert(client)
      let trust = peerTrust
      lock.unlock()
      queue.async { [weak self] in
        guard let self else { Darwin.close(client); return }
        self.serve(client, trust: trust)
      }
    }
  }

  private func serve(_ client: Int32, trust: InAppMCPPeerTrust?) {
    defer {
      lock.lock()
      activeClients.remove(client)
      Darwin.close(client)
      lock.unlock()
    }
    guard !isClosed else { return }
    _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
    var noSigPipe: Int32 = 1
    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 30, tv_usec: 0)
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    guard let request = HTTPRequest.read(from: client) else {
      if !isClosed { respond(client, status: 400, "Bad Request", body: Data("bad request".utf8)) }
      return
    }
    guard !isClosed else { return }
    let segments = request.path.split(separator: "/", omittingEmptySubsequences: true)
    let isRunPath = segments.count == 3 && segments[0].lowercased() == "runs"
      && segments[1].caseInsensitiveCompare(runID.uuidString) == .orderedSame
      && segments[2].lowercased() == "mcp"
    guard request.path == path || isRunPath else {
      respond(client, status: 404, "Not Found", body: Data("no such MCP endpoint".utf8))
      return
    }
    // Auth before any work; never reveal whether the run id exists.
    guard InAppRunToken.bearer(request.headers["authorization"], matches: token) else {
      respond(client, status: 401, "Unauthorized", body: Data("unauthorized".utf8),
              extra: ["WWW-Authenticate": "Bearer realm=\"Dew\""])
      return
    }
    guard verifyPeer(client: client, trust: trust) else {
      respond(client, status: 403, "Forbidden", body: Data("peer isn't this run's agent".utf8))
      return
    }
    switch request.method {
    case "GET":
      respond(client, status: 405, "Method Not Allowed", body: Data(), extra: ["Allow": "POST, DELETE"])
    case "DELETE":
      respond(client, status: 204, "No Content", body: Data())
    case "POST":
      guard let body = request.body, let message = try? JSONSerialization.jsonObject(with: body) else {
        respond(client, status: 400, "Bad Request", body: Data("invalid JSON".utf8))
        return
      }
      let answer = server.handle(message)
      cleanupRequestIDs(message)
      if let answer {
        guard let data = try? JSONSerialization.data(withJSONObject: answer, options: [.withoutEscapingSlashes]) else {
          respond(client, status: 500, "Internal Server Error", body: Data("couldn't encode answer".utf8))
          return
        }
        respond(client, status: 200, "OK", body: data, extra: ["Content-Type": "application/json"])
      } else {
        respond(client, status: 202, "Accepted", body: Data())
      }
    default:
      respond(client, status: 405, "Method Not Allowed", body: Data(), extra: ["Allow": "POST, DELETE"])
    }
  }

  private func cleanupRequestIDs(_ message: Any) {
    if let batch = message as? [Any] {
      for item in batch { cleanupRequestIDs(item) }
      return
    }
    guard let object = message as? [String: Any], let id = object["id"] else { return }
    _ = server.finished(requestID: id)
  }

  private func verifyPeer(client: Int32, trust: InAppMCPPeerTrust?) -> Bool {
    guard let trust else { return false }
    var remote = sockaddr_in()
    var remoteLength = socklen_t(MemoryLayout<sockaddr_in>.size)
    let peerOK = withUnsafeMutablePointer(to: &remote) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(client, $0, &remoteLength) }
    }
    guard peerOK == 0, remote.sin_family == sa_family_t(AF_INET) else { return false }
    guard UInt32(bigEndian: remote.sin_addr.s_addr) == 0x7F000001 else { return false }
    var local = sockaddr_in()
    var localLength = socklen_t(MemoryLayout<sockaddr_in>.size)
    let localOK = withUnsafeMutablePointer(to: &local) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(client, $0, &localLength) }
    }
    guard localOK == 0 else { return false }
    let serverPort = UInt16(bigEndian: local.sin_port)
    let clientPort = UInt16(bigEndian: remote.sin_port)
    guard serverPort == port else { return false }
    guard let pid = trust.resolvePeer(serverPort, clientPort) else { return false }
    return trust.isAllowed(pid)
  }

  private func respond(_ client: Int32, status: Int, _ reason: String, body: Data, extra: [String: String] = [:]) {
    var head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(extra["Content-Type"] ?? "text/plain; charset=utf-8")\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n"
    for (key, value) in extra where key != "Content-Type" { head += "\(key): \(value)\r\n" }
    head += "\r\n"
    var out = Data(head.utf8)
    out.append(body)
    out.withUnsafeBytes { buffer in
      var offset = 0
      while offset < buffer.count {
        let written = send(client, buffer.baseAddress! + offset, buffer.count - offset, 0)
        if written <= 0 {
          if written < 0, errno == EINTR { continue }
          break
        }
        offset += written
      }
    }
  }
}

/// A minimal HTTP/1.1 request reader for the loopback MCP listener (POST/GET/DELETE, Content-Length or chunked body).
struct HTTPRequest {
  var method: String
  var path: String
  var headers: [String: String]
  var body: Data?

  static func read(from fd: Int32) -> HTTPRequest? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    func readMore() -> Bool {
      while true {
        let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
        if count > 0 { data.append(contentsOf: buffer[0..<count]); return true }
        if count < 0, errno == EINTR { continue }
        return false
      }
    }
    let separator = Data("\r\n\r\n".utf8)
    while data.range(of: separator) == nil {
      if data.count > 128 * 1024 { return nil }
      if !readMore() { return nil }
    }
    guard let headerRange = data.range(of: separator) else { return nil }
    let head = String(decoding: data[data.startIndex..<headerRange.lowerBound], as: UTF8.self)
    let lines = head.components(separatedBy: "\r\n")
    guard let requestLine = lines.first else { return nil }
    let parts = requestLine.split(separator: " ")
    guard parts.count >= 2 else { return nil }
    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      headers[key] = value
    }
    var body = Data(data[headerRange.upperBound...])
    if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
      guard let decoded = readChunked(fd: fd, initial: body) else { return nil }
      body = decoded
    } else if let rawLength = headers["content-length"] {
      guard let contentLength = Int(rawLength), contentLength >= 0, contentLength <= maxBodyBytes else { return nil }
      if contentLength > 0 {
        while body.count < contentLength {
          if !readMore() { return nil }
          body = Data(data[headerRange.upperBound...])
        }
        if body.count > contentLength { body = Data(body.prefix(contentLength)) }
      } else {
        body = Data()
      }
    } else {
      body = Data()
    }
    let path = String(parts[1]).split(separator: "?", maxSplits: 1).first.map(String.init) ?? String(parts[1])
    return HTTPRequest(method: String(parts[0]).uppercased(), path: path, headers: headers, body: body)
  }

  static let maxBodyBytes = 64 * 1024 * 1024
  private static let maxChunkHeaderBytes = 16 * 1024

  private static func readChunked(fd: Int32, initial: Data) -> Data? {
    var input = initial
    var output = Data()
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    func readMore() -> Bool {
      while true {
        let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
        if count > 0 { input.append(contentsOf: buffer[0..<count]); return true }
        if count < 0, errno == EINTR { continue }
        return false
      }
    }
    func ensure(_ minimum: Int) -> Bool {
      while input.count < minimum {
        if !readMore() { return false }
      }
      return true
    }
    let crlf = Data("\r\n".utf8)
    while true {
      while input.range(of: crlf) == nil {
        if input.count > maxChunkHeaderBytes { return nil }
        if !readMore() { return nil }
      }
      guard let lineEnd = input.range(of: crlf) else { return nil }
      let line = String(decoding: input[input.startIndex..<lineEnd.lowerBound], as: UTF8.self)
      let hex = line.split(separator: ";", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
      guard !hex.isEmpty, let size = Int(hex, radix: 16), size >= 0,
            size <= maxBodyBytes, output.count <= maxBodyBytes - size else { return nil }
      input.removeSubrange(input.startIndex..<lineEnd.upperBound)
      guard ensure(size + 2) else { return nil }
      let crIndex = input.index(input.startIndex, offsetBy: size)
      let lfIndex = input.index(after: crIndex)
      guard input[crIndex] == 0x0D, input[lfIndex] == 0x0A else { return nil }
      if size > 0 {
        output.append(input.prefix(size))
      }
      input.removeFirst(size + 2)
      if size == 0 { return output }
    }
  }
}
