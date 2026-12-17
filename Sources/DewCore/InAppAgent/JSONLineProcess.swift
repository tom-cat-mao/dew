import Darwin
import Foundation

/// How a local agent process is launched. The environment is complete (the caller passes the login shell's environment
/// plus the per-run additions); no shell wraps the program.
public struct LocalAgentTransportConfiguration: Sendable, Equatable {
  public var executable: URL
  public var arguments: [String]
  public var environment: [String: String]
  public var currentDirectory: URL?
  public var label: String

  public init(executable: URL, arguments: [String] = [], environment: [String: String],
              currentDirectory: URL? = nil, label: String = "local-agent") {
    self.executable = executable
    self.arguments = arguments
    self.environment = environment
    self.currentDirectory = currentDirectory
    self.label = label
  }
}

/// A duplex JSON-line child: one JSON object per LF-delimited line on stdout/stdin, diagnostics on stderr, in a session
/// and process group of its own. Tests substitute an in-memory implementation.
public protocol LocalAgentTransport: AnyObject, Sendable {
  var processID: pid_t { get }
  var startedAt: TimeInterval { get }
  func start(onLine: @escaping @Sendable (Data) -> Void,
             onStderr: @escaping @Sendable (String) -> Void,
             onExit: @escaping @Sendable (Int32?, Int32?) -> Void) throws
  func writeLine(_ data: Data) throws
  func closeStdin()
  func terminate(grace: TimeInterval) async
  /// Stops the process group synchronously (application quit / force cleanup). Never throws.
  func terminateSync(grace: TimeInterval)
}

public typealias LocalAgentTransportFactory = @Sendable (LocalAgentTransportConfiguration) throws -> any LocalAgentTransport

/// Keeps live local-agent transports so application teardown can always end what Dew started, even if an async stop
/// never gets a turn before the process exits.
public final class LocalAgentProcessRegistry: @unchecked Sendable {
  public static let shared = LocalAgentProcessRegistry()
  private let lock = NSLock()
  private var transports: [UUID: any LocalAgentTransport] = [:]

  public init() {}

  public func register(_ transport: any LocalAgentTransport) {
    let id = UUID()
    lock.lock()
    transports[id] = transport
    lock.unlock()
  }

  public func unregister(_ transport: any LocalAgentTransport) {
    lock.lock()
    transports = transports.filter { $0.value !== transport }
    lock.unlock()
  }

  /// Sends SIGTERM then SIGKILL to every live agent process group. Called on quit and account switches.
  public func terminateAll(grace: TimeInterval = 1.0) {
    lock.lock()
    let all = Array(transports.values)
    transports.removeAll()
    lock.unlock()
    for transport in all { transport.terminateSync(grace: grace) }
  }
}

public final class JSONLineProcess: LocalAgentTransport, @unchecked Sendable {
  public enum ProcessError: Error, LocalizedError {
    case alreadyStarted
    case launchFailed(String)
    case writeFailed(String)
    case notRunning

    public var errorDescription: String? {
      switch self {
      case .alreadyStarted: return "The local agent process was already started."
      case .launchFailed(let message): return message
      case .writeFailed(let message): return message
      case .notRunning: return "The local agent process isn't running."
      }
    }
  }

  public let configuration: LocalAgentTransportConfiguration
  public let stderrLimit: Int
  public let maxLineBytes: Int
  private let queue: DispatchQueue
  private let lock = NSLock()
  private var pidValue: pid_t = 0
  private var startedValue: TimeInterval = 0
  private var stdinHandle: FileHandle?
  private var stdoutSource: DispatchSourceRead?
  private var stderrSource: DispatchSourceRead?
  private var processSource: DispatchSourceProcess?
  private var stdoutBuffer = Data()
  private var stderrBuffer = Data()
  private var stderrTail = Data()
  private var onLine: (@Sendable (Data) -> Void)?
  private var onStderr: (@Sendable (String) -> Void)?
  private var onExit: (@Sendable (Int32?, Int32?) -> Void)?
  private var started = false
  private var exited = false
  private var exitCode: Int32?
  private var exitSignal: Int32?
  private var stdoutClosed = false
  private var stderrClosed = false
  private var exitDelivered = false

  public init(configuration: LocalAgentTransportConfiguration, stderrLimit: Int = 16 * 1024,
              maxLineBytes: Int = 32 * 1024 * 1024, label: String? = nil) {
    self.configuration = configuration
    self.stderrLimit = stderrLimit
    self.maxLineBytes = maxLineBytes
    self.queue = DispatchQueue(label: "dew.local-agent.\(label ?? configuration.label).\(UUID().uuidString)", qos: .userInitiated)
  }

  public var processID: pid_t {
    lock.lock(); defer { lock.unlock() }
    return pidValue
  }

  public var startedAt: TimeInterval {
    lock.lock(); defer { lock.unlock() }
    return startedValue
  }

  public var session: AgentSession? {
    let id = processID
    guard id > 0 else { return nil }
    return AgentSession(pid: id, started: startedAt)
  }

  public var stderrTailText: String {
    lock.lock(); defer { lock.unlock() }
    return String(decoding: stderrTail, as: UTF8.self)
  }

  public func start(onLine: @escaping @Sendable (Data) -> Void,
                    onStderr: @escaping @Sendable (String) -> Void,
                    onExit: @escaping @Sendable (Int32?, Int32?) -> Void) throws {
    lock.lock()
    guard !started else { lock.unlock(); throw ProcessError.alreadyStarted }
    started = true
    self.onLine = onLine
    self.onStderr = onStderr
    self.onExit = onExit
    lock.unlock()

    var stdinPipe: [Int32] = [-1, -1]
    var stdoutPipe: [Int32] = [-1, -1]
    var stderrPipe: [Int32] = [-1, -1]
    guard pipe(&stdinPipe) == 0, pipe(&stdoutPipe) == 0, pipe(&stderrPipe) == 0 else {
      let error = String(cString: strerror(errno))
      closeIfOpen(&stdinPipe); closeIfOpen(&stdoutPipe); closeIfOpen(&stderrPipe)
      throw ProcessError.launchFailed("Couldn't make pipes for \(configuration.label): \(error)")
    }
    for fd in [stdinPipe[0], stdinPipe[1], stdoutPipe[0], stdoutPipe[1], stderrPipe[0], stderrPipe[1]] {
      _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }
    let noSigPipe: Int32 = 1
    _ = fcntl(stdinPipe[1], F_SETNOSIGPIPE, noSigPipe)

    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_adddup2(&actions, stdinPipe[0], 0)
    posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], 1)
    posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], 2)
    if let directory = configuration.currentDirectory {
      if #available(macOS 26, *) {
        posix_spawn_file_actions_addchdir(&actions, directory.path)
      } else {
        posix_spawn_file_actions_addchdir_np(&actions, directory.path)
      }
    }

    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
    var noSignals = sigset_t()
    sigemptyset(&noSignals)
    posix_spawnattr_setsigmask(&attributes, &noSignals)
    var allSignals = sigset_t()
    sigfillset(&allSignals)
    posix_spawnattr_setsigdefault(&attributes, &allSignals)

    let argv = [configuration.executable.path] + configuration.arguments
    let cArgs = argv.map { strdup($0) } + [nil]
    let cEnv = configuration.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer {
      cArgs.forEach { free($0) }
      cEnv.forEach { free($0) }
    }
    var child: pid_t = 0
    let spawned = posix_spawn(&child, configuration.executable.path, &actions, &attributes, cArgs, cEnv)
    // Parent's copies of the child's ends close now, on every path.
    close(stdinPipe[0]); close(stdoutPipe[1]); close(stderrPipe[1])
    guard spawned == 0 else {
      close(stdinPipe[1]); close(stdoutPipe[0]); close(stderrPipe[0])
      throw ProcessError.launchFailed("Couldn't start \(configuration.label): \(String(cString: strerror(spawned)))")
    }

    let startSeconds = TimeInterval(ProcessTree.startTime(child) ?? 0) / 1_000_000
    lock.lock()
    pidValue = child
    startedValue = startSeconds
    stdinHandle = FileHandle(fileDescriptor: stdinPipe[1], closeOnDealloc: true)
    lock.unlock()
    LocalAgentProcessRegistry.shared.register(self)

    let outSource = DispatchSource.makeReadSource(fileDescriptor: stdoutPipe[0], queue: queue)
    outSource.setEventHandler { [weak self] in self?.readStdout(stdoutPipe[0]) }
    outSource.setCancelHandler { close(stdoutPipe[0]) }
    let errSource = DispatchSource.makeReadSource(fileDescriptor: stderrPipe[0], queue: queue)
    errSource.setEventHandler { [weak self] in self?.readStderr(stderrPipe[0]) }
    errSource.setCancelHandler { close(stderrPipe[0]) }
    lock.lock()
    stdoutSource = outSource
    stderrSource = errSource
    lock.unlock()
    outSource.resume()
    errSource.resume()

    let exitSource = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: queue)
    exitSource.setEventHandler { [weak self] in self?.processExited() }
    exitSource.setCancelHandler {}
    lock.lock()
    processSource = exitSource
    lock.unlock()
    exitSource.resume()
  }

  private func closeIfOpen(_ pipe: inout [Int32]) {
    for index in pipe.indices where pipe[index] >= 0 { close(pipe[index]); pipe[index] = -1 }
  }

  private func readStdout(_ fd: Int32) {
    var bytes = [UInt8](repeating: 0, count: 32 * 1024)
    while true {
      let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
      if count > 0 {
        lock.lock()
        stdoutBuffer.append(contentsOf: bytes[0..<count])
        let lines = Self.takeLines(from: &stdoutBuffer, maxLineBytes: maxLineBytes)
        lock.unlock()
        for line in lines { emitLine(line) }
        continue
      }
      if count < 0, errno == EINTR { continue }
      if count == 0 {
        lock.lock()
        let rest = stdoutBuffer
        stdoutBuffer.removeAll()
        stdoutClosed = true
        let source = stdoutSource
        stdoutSource = nil
        lock.unlock()
        if !rest.isEmpty { emitLine(rest) }
        source?.cancel()
        deliverExitIfReady()
        return
      }
      return
    }
  }

  private func emitLine(_ data: Data) {
    guard !data.isEmpty else { return }
    lock.lock()
    let handler = onLine
    lock.unlock()
    handler?(data)
  }

  private static func takeLines(from buffer: inout Data, maxLineBytes: Int) -> [Data] {
    var lines: [Data] = []
    while let newline = buffer.firstIndex(of: 0x0A) {
      var line = Data(buffer[buffer.startIndex..<newline])
      buffer.removeSubrange(buffer.startIndex...newline)
      if line.last == 0x0D { line.removeLast() }
      if line.count <= maxLineBytes, !line.isEmpty { lines.append(line) }
    }
    if buffer.count > maxLineBytes { buffer.removeAll() }
    return lines
  }

  private func readStderr(_ fd: Int32) {
    var bytes = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
      let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
      if count > 0 {
        let data = Data(bytes[0..<count])
        let text = String(decoding: data, as: UTF8.self)
        lock.lock()
        stderrTail.append(data)
        if stderrTail.count > stderrLimit {
          stderrTail.removeFirst(stderrTail.count - stderrLimit)
        }
        let handler = onStderr
        lock.unlock()
        handler?(text)
        continue
      }
      if count < 0, errno == EINTR { continue }
      if count == 0 {
        lock.lock()
        stderrClosed = true
        let source = stderrSource
        stderrSource = nil
        lock.unlock()
        source?.cancel()
        deliverExitIfReady()
        return
      }
      return
    }
  }

  private func processExited() {
    let child = processID
    var status: Int32 = 0
    var reaped = waitpid(child, &status, WNOHANG)
    if reaped == 0 {
      // The source can fire just before waitpid sees it; a blocking wait on this utility queue reaps it.
      reaped = waitpid(child, &status, 0)
    }
    let signal = reaped > 0 ? status & 0x7F : 0
    let code: Int32? = reaped > 0 && signal == 0 ? (status >> 8) & 0xFF : nil
    let termSignal: Int32? = reaped > 0 && signal != 0 ? signal : nil
    lock.lock()
    if !exited {
      exited = true
      exitCode = code
      exitSignal = termSignal
    }
    let source = processSource
    processSource = nil
    lock.unlock()
    source?.cancel()
    // Let stdout/stderr drain for a short moment, then deliver even if a descendant kept a pipe open.
    queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.deliverExitIfReady(force: true) }
    deliverExitIfReady()
  }

  private func deliverExitIfReady(force: Bool = false) {
    lock.lock()
    guard exited, !exitDelivered, force || (stdoutClosed && stderrClosed) else { lock.unlock(); return }
    exitDelivered = true
    let handler = onExit
    let code = exitCode
    let signal = exitSignal
    let sources = [stdoutSource, stderrSource, processSource]
    stdoutSource = nil; stderrSource = nil; processSource = nil
    let closedStdin = stdinHandle
    stdinHandle = nil
    lock.unlock()
    try? closedStdin?.close()
    sources.compactMap { $0 }.forEach { $0.cancel() }
    LocalAgentProcessRegistry.shared.unregister(self)
    handler?(code, signal)
  }

  public func writeLine(_ data: Data) throws {
    var payload = data
    if payload.last != 0x0A { payload.append(0x0A) }
    lock.lock()
    guard let handle = stdinHandle, !exited else {
      lock.unlock()
      throw ProcessError.notRunning
    }
    do {
      try handle.write(contentsOf: payload)
      lock.unlock()
    } catch {
      lock.unlock()
      throw ProcessError.writeFailed(error.localizedDescription)
    }
  }

  public func closeStdin() {
    lock.lock()
    let handle = stdinHandle
    stdinHandle = nil
    lock.unlock()
    try? handle?.close()
  }

  public func terminate(grace: TimeInterval) async {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async { [self] in
        terminateSync(grace: grace)
        continuation.resume()
      }
    }
  }

  public func terminateSync(grace: TimeInterval) {
    closeStdin()
    let child = processID
    guard child > 0 else { return }
    func isGone() -> Bool {
      lock.lock(); defer { lock.unlock() }
      return exitDelivered || exited
    }
    if isGone() { return }
    kill(-child, SIGTERM)
    kill(child, SIGTERM)
    let deadline = Date().addingTimeInterval(max(0, grace))
    while Date() < deadline {
      var status: Int32 = 0
      let done = waitpid(child, &status, WNOHANG)
      if done == child || done == -1 {
        lock.lock()
        if !exited {
          exited = true
          let signal = status & 0x7F
          exitCode = signal == 0 ? (status >> 8) & 0xFF : nil
          exitSignal = signal == 0 ? nil : signal
        }
        lock.unlock()
        deliverExitIfReady(force: true)
        return
      }
      usleep(20_000)
    }
    kill(-child, SIGKILL)
    kill(child, SIGKILL)
    usleep(50_000)
    kill(-child, SIGKILL)
  }
}
