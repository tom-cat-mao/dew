import Foundation
import XCTest
@testable import DewCore

/// An in-memory transport for runtime adapter tests. It records every JSON line written and lets a test feed stdout
/// lines, stderr and process exit at exact points.
final class FakeLocalAgentTransport: LocalAgentTransport, @unchecked Sendable {
  let processID: pid_t
  let startedAt: TimeInterval
  private let lock = NSLock()
  private var onLineHandler: (@Sendable (Data) -> Void)?
  private var onStderrHandler: (@Sendable (String) -> Void)?
  private var onExitHandler: (@Sendable (Int32?, Int32?) -> Void)?
  private var writtenObjects: [[String: Any]] = []
  private var started = false
  private(set) var stdinClosed = false
  private(set) var terminated = false
  var startError: Error?
  /// Called synchronously after a line is recorded, on the same thread; lets a test script deterministic responses.
  var onWrite: (@Sendable ([String: Any]) -> Void)?

  init(processID: pid_t = 4242, startedAt: TimeInterval = 1_000_000) {
    self.processID = processID
    self.startedAt = startedAt
  }

  func start(onLine: @escaping @Sendable (Data) -> Void, onStderr: @escaping @Sendable (String) -> Void,
             onExit: @escaping @Sendable (Int32?, Int32?) -> Void) throws {
    if let startError { throw startError }
    lock.lock()
    started = true
    onLineHandler = onLine
    onStderrHandler = onStderr
    onExitHandler = onExit
    lock.unlock()
  }

  func writeLine(_ data: Data) throws {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw NSError(domain: "FakeTransport", code: 1, userInfo: [NSLocalizedDescriptionKey: "not JSON"])
    }
    lock.lock()
    writtenObjects.append(object)
    let handler = onWrite
    lock.unlock()
    handler?(object)
  }

  func closeStdin() {
    lock.lock(); stdinClosed = true; lock.unlock()
  }

  func terminate(grace: TimeInterval) async {
    terminateSync(grace: grace)
  }

  func terminateSync(grace: TimeInterval) {
    lock.lock(); terminated = true; lock.unlock()
  }

  var written: [[String: Any]] {
    lock.lock(); defer { lock.unlock() }
    return writtenObjects
  }

  func clearWritten() {
    lock.lock(); writtenObjects.removeAll(); lock.unlock()
  }

  func emit(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
    lock.lock(); let handler = onLineHandler; lock.unlock()
    handler?(data)
  }

  func emitLine(_ line: String) {
    lock.lock(); let handler = onLineHandler; lock.unlock()
    handler?(Data(line.utf8))
  }

  func emitStderr(_ text: String) {
    lock.lock(); let handler = onStderrHandler; lock.unlock()
    handler?(text)
  }

  func emitExit(code: Int32? = 0, signal: Int32? = nil) {
    lock.lock(); let handler = onExitHandler; lock.unlock()
    handler?(code, signal)
  }

  func written(method: String) -> [[String: Any]] {
    written.filter { ($0["type"] as? String) == method || ($0["method"] as? String) == method }
  }

  func waitForWrite(method: String, timeout: TimeInterval = 2) async -> [String: Any]? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if let found = written(method: method).first { return found }
      try? await Task.sleep(for: .milliseconds(5))
    }
    return nil
  }
}

/// Collects runtime events until `stop` matches, with a timeout so a broken adapter fails instead of hanging.
func collectEvents(_ queue: LocalAgentEventQueue, timeout: TimeInterval = 3,
                   stop: @escaping (LocalAgentEvent) -> Bool) async -> [LocalAgentEvent] {
  let deadline = Date().addingTimeInterval(timeout)
  var events: [LocalAgentEvent] = []
  while Date() < deadline {
    let batch = queue.drain()
    for event in batch {
      events.append(event)
      if stop(event) { return events }
    }
    try? await Task.sleep(for: .milliseconds(5))
  }
  return events
}

func waitForEvent(_ queue: LocalAgentEventQueue, timeout: TimeInterval = 3,
                  matching: @escaping (LocalAgentEvent) -> Bool) async -> LocalAgentEvent? {
  let events = await collectEvents(queue, timeout: timeout, stop: matching)
  return events.first(where: matching)
}

func makeTestRuntimeConfiguration(agent: InAppAgentKind, runID: UUID = UUID(), session: LocalAgentSessionRecord? = nil,
                                  endpoint: URL = URL(string: "http://127.0.0.1:9/runs/test/mcp")!,
                                  token: String = "test-token") throws -> LocalAgentRuntimeConfiguration {
  let workspace = try LocalAgentRunWorkspace.prepare(runID: runID,
                                                     piSessionRoot: FileManager.default.temporaryDirectory
                                                       .appendingPathComponent("dew-pi-sessions-\(runID.uuidString)"))
  return LocalAgentRuntimeConfiguration(
    agent: agent, runID: runID, cwd: FileManager.default.temporaryDirectory,
    model: nil, thinking: nil, permissionTier: .workspaceWrite, piConfigMode: .clean,
    askBeforeTools: true, trustProject: false, workspace: workspace, loginEnvironment: ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"],
    session: session, mcpEndpointURL: endpoint, mcpToken: token)
}


/// A thread-safe async inbox for process/transport test callbacks.
final class AsyncInbox<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [T] = []
  private var waiter: CheckedContinuation<T?, Never>?

  func push(_ value: T) {
    let continuation: CheckedContinuation<T?, Never>? = locked {
      if let waiter { self.waiter = nil; return waiter }
      values.append(value)
      return nil
    }
    continuation?.resume(returning: value)
  }

  private func locked<R>(_ body: () -> R) -> R {
    lock.lock(); defer { lock.unlock() }
    return body()
  }

  func next(timeout: TimeInterval = 3) async -> T? {
    if let immediate = locked({ values.isEmpty ? nil : values.removeFirst() }) { return immediate }
    return await withTaskGroup(of: T?.self) { group in
      group.addTask { await withCheckedContinuation { continuation in
        let immediate: T?? = self.locked {
          if !self.values.isEmpty { return .some(self.values.removeFirst()) }
          self.waiter = continuation
          return nil
        }
        if let value = immediate { continuation.resume(returning: value) }
      } }
      group.addTask {
        try? await Task.sleep(for: .seconds(timeout))
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
  }
}
