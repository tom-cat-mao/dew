import XCTest
@testable import DewCore

final class DshAcpRuntimeTests: XCTestCase {
  final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    @discardableResult
    func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
  }

  final class SessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [AgentSession] = []
    func append(_ session: AgentSession) { lock.lock(); value.append(session); lock.unlock() }
    func get() -> [AgentSession] { lock.lock(); defer { lock.unlock() }; return value }
  }

  func makeTransport(onWrite: @escaping @Sendable (FakeLocalAgentTransport, [String: Any]) -> Void = { _, _ in })
    -> FakeLocalAgentTransport {
    let transport = FakeLocalAgentTransport(processID: 2000, startedAt: 2_000_000)
    transport.onWrite = { object in onWrite(transport, object) }
    return transport
  }

  func testDshSharedProcessHostsIndependentSessionsAndRoutesUpdates() async throws {
    let transport = makeTransport()
    let newSessions = Counter()
    let initializeCount = Counter()
    transport.onWrite = { object in
      guard let method = object["method"] as? String, let id = object["id"] else { return }
      switch method {
      case "initialize":
        initializeCount.next()
        transport.emit(["jsonrpc": "2.0", "id": id, "result": [
          "protocolVersion": 1,
          "agentCapabilities": [
            "mcpCapabilities": ["http": true],
            "promptCapabilities": ["image": false],
            "sessionCapabilities": ["close": [:], "list": [:], "resume": [:]],
          ],
        ]])
      case "session/new":
        let n = newSessions.next()
        transport.emit(["jsonrpc": "2.0", "id": id, "result": ["sessionId": "sess-\(n)", "configOptions": []]])
      case "session/close":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": [:]])
      default:
        break
      }
    }
    let processConfig = DshAcpProcessConfiguration(
      transport: LocalAgentTransportConfiguration(executable: URL(fileURLWithPath: "/usr/bin/env"), arguments: ["dsh"], environment: [:]),
      transportFactory: { _ in transport })
    let process = DshAcpProcess(configuration: processConfig)
    let queueA = LocalAgentEventQueue()
    let queueB = LocalAgentEventQueue()
    let configA = try makeTestRuntimeConfiguration(agent: .dsh, runID: UUID())
    let configB = try makeTestRuntimeConfiguration(agent: .dsh, runID: UUID())
    let runtimeA = DshAcpRuntime(configuration: configA, process: process, eventQueue: queueA)
    let runtimeB = DshAcpRuntime(configuration: configB, process: process, eventQueue: queueB)
    try await runtimeA.start()
    try await runtimeB.start()
    XCTAssertEqual(initializeCount.get(), 1, "one shared process initializes once")
    XCTAssertEqual(newSessions.get(), 2)
    let count = await process.sessionCount()
    XCTAssertEqual(count, 2)
    let eventsA = await collectEvents(queueA, stop: { if case .state(.idle) = $0 { return true }; return false })
    let eventsB = await collectEvents(queueB, stop: { if case .state(.idle) = $0 { return true }; return false })
    XCTAssertTrue(eventsA.contains { if case .sessionChanged(let session) = $0 { return session.dshSessionID == "sess-1" }; return false })
    XCTAssertTrue(eventsB.contains { if case .sessionChanged(let session) = $0 { return session.dshSessionID == "sess-2" }; return false })

    transport.emit(["jsonrpc": "2.0", "method": "session/update", "params": [
      "sessionId": "sess-1",
      "update": ["sessionUpdate": "agent_message_chunk", "messageId": "m1", "content": ["type": "text", "text": "for A"]],
    ]])
    let a = await waitForEvent(queueA, matching: { if case .textDelta = $0 { return true }; return false })
    XCTAssertEqual(a, .textDelta("for A"))
    let b = queueB.drain()
    XCTAssertFalse(b.contains(where: { if case .textDelta = $0 { return true }; return false }))
  }

  func testDshPermissionIsNotAutoApprovedAndMapsOptions() async throws {
    let transport = makeTransport()
    let openPrompt = Counter()
    transport.onWrite = { object in
      guard let method = object["method"] as? String, let id = object["id"] else { return }
      switch method {
      case "initialize":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": [
          "protocolVersion": 1,
          "agentCapabilities": ["mcpCapabilities": ["http": true], "promptCapabilities": ["image": false],
                                "sessionCapabilities": ["close": [:], "resume": [:]],
          ],
        ]])
      case "session/new":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": ["sessionId": "sess-p", "configOptions": []]])
      case "session/close":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": [:]])
      case "session/prompt":
        openPrompt.next()
      default:
        break
      }
    }
    let process = DshAcpProcess(configuration: DshAcpProcessConfiguration(
      transport: LocalAgentTransportConfiguration(executable: URL(fileURLWithPath: "/usr/bin/env"), environment: [:]),
      transportFactory: { _ in transport }))
    let queue = LocalAgentEventQueue()
    let config = try makeTestRuntimeConfiguration(agent: .dsh)
    let runtime = DshAcpRuntime(configuration: config, process: process, eventQueue: queue)
    try await runtime.start()
    _ = await collectEvents(queue, stop: { if case .state(.idle) = $0 { return true }; return false })

    transport.clearWritten()
    let promptTask = Task { try await runtime.send(LocalAgentPrompt(text: "run bash", turnID: UUID()), behavior: .prompt) }
    let promptWrite = await transport.waitForWrite(method: "session/prompt")
    let prompt = try XCTUnwrap(promptWrite)
    let promptID = try XCTUnwrap(prompt["id"] as? Int)
    transport.emit(["jsonrpc": "2.0", "method": "session/update", "params": [
      "sessionId": "sess-p",
      "update": ["sessionUpdate": "tool_call", "toolCallId": "call-bash", "title": "bash", "kind": "other",
                 "status": "in_progress", "rawInput": ["command": "ls"]],
    ]])
    transport.emit(["jsonrpc": "2.0", "id": 7, "method": "session/request_permission", "params": [
      "sessionId": "sess-p",
      "toolCall": ["toolCallId": "call-bash"],
      "options": [["optionId": "allow-once", "name": "Allow once", "kind": "allow_once"],
                  ["optionId": "reject-once", "name": "Reject", "kind": "reject_once"]],
    ]])
    let preApproval = await collectEvents(queue, stop: { if case .approvalRequested = $0 { return true }; return false })
    guard case .approvalRequested(let request)? = preApproval.last(where: { if case .approvalRequested = $0 { return true }; return false }) else {
      return XCTFail("no approval requested")
    }
    XCTAssertEqual(request.toolCallID, "call-bash")
    XCTAssertEqual(request.options.map(\.kind), [.allowOnce, .reject])
    XCTAssertFalse(transport.written.contains { ($0["id"] as? Int) == 7 && ($0["result"] != nil || $0["error"] != nil) },
                   "runtime must wait for the person's answer")
    await runtime.respondToApproval(requestID: request.id, decision: .allowOnce)
    let response = try XCTUnwrap(transport.written.first { ($0["id"] as? Int) == 7 })
    let outcome = try XCTUnwrap((response["result"] as? [String: Any])?["outcome"] as? [String: Any])
    XCTAssertEqual(outcome["outcome"] as? String, "selected")
    XCTAssertEqual(outcome["optionId"] as? String, "allow-once")

    transport.emit(["jsonrpc": "2.0", "id": promptID, "result": ["stopReason": "end_turn"]])
    try await promptTask.value
    let events = await collectEvents(queue, stop: { if case .turnFinished = $0 { return true }; return false })
    XCTAssertTrue(preApproval.contains { if case .toolStarted(let tool) = $0 { return tool.toolCallID == "call-bash" && tool.name == "bash" }; return false }, "\(preApproval)")
    XCTAssertTrue(events.contains { if case .approvalResolved(_, let decision) = $0 { return decision == .allowOnce }; return false })
    XCTAssertTrue(events.contains { if case .turnFinished(_, let reason, _) = $0 { return reason == .completed }; return false })
  }

  func testDshCancelNotifiesSessionAndSettles() async throws {
    let transport = makeTransport()
    transport.onWrite = { object in
      guard let method = object["method"] as? String, let id = object["id"] else { return }
      switch method {
      case "initialize":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": [
          "protocolVersion": 1,
          "agentCapabilities": ["mcpCapabilities": ["http": true], "promptCapabilities": ["image": false],
                                "sessionCapabilities": ["close": [:]]],
        ]])
      case "session/new":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": ["sessionId": "sess-c", "configOptions": []]])
      case "session/close":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": [:]])
      default:
        break
      }
    }
    let process = DshAcpProcess(configuration: DshAcpProcessConfiguration(
      transport: LocalAgentTransportConfiguration(executable: URL(fileURLWithPath: "/usr/bin/env"), environment: [:]),
      transportFactory: { _ in transport }))
    let queue = LocalAgentEventQueue()
    let runtime = DshAcpRuntime(configuration: try makeTestRuntimeConfiguration(agent: .dsh), process: process, eventQueue: queue)
    try await runtime.start()
    _ = await collectEvents(queue, stop: { if case .state(.idle) = $0 { return true }; return false })
    transport.clearWritten()
    let promptTask = Task { try await runtime.send(LocalAgentPrompt(text: "slow", turnID: UUID()), behavior: .prompt) }
    let promptWrite = await transport.waitForWrite(method: "session/prompt")
    let prompt = try XCTUnwrap(promptWrite)
    let promptID = try XCTUnwrap(prompt["id"] as? Int)
    await runtime.cancel()
    let cancel = try XCTUnwrap(transport.written(method: "session/cancel").first)
    XCTAssertEqual((cancel["params"] as? [String: Any])?["sessionId"] as? String, "sess-c")
    transport.emit(["jsonrpc": "2.0", "id": promptID, "result": ["stopReason": "cancelled"]]) // lint: spelling-ok ACP wire value
    try await promptTask.value
    let events = await collectEvents(queue, stop: { if case .turnFinished = $0 { return true }; return false })
    XCTAssertTrue(events.contains { if case .turnFinished(_, let reason, _) = $0 { return reason == .canceled }; return false }, "\(events)")
  }

  final class LockedList: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
    func get() -> [String] { lock.lock(); defer { lock.unlock() }; return values }
  }

  func testDshResumeFailureFallsBackToNewSession() async throws {
    let transport = makeTransport()
    let order = LockedList()
    transport.onWrite = { object in
      guard let method = object["method"] as? String, let id = object["id"] else { return }
      order.append(method)
      switch method {
      case "initialize":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": [
          "protocolVersion": 1,
          "agentCapabilities": ["mcpCapabilities": ["http": true], "promptCapabilities": ["image": false],
                                "sessionCapabilities": ["close": [:], "resume": [:]],
          ],
        ]])
      case "session/resume":
        transport.emit(["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "Invalid params: session is missing"]])
      case "session/new":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": ["sessionId": "new-session", "configOptions": []]])
      default:
        break
      }
    }
    let process = DshAcpProcess(configuration: DshAcpProcessConfiguration(
      transport: LocalAgentTransportConfiguration(executable: URL(fileURLWithPath: "/usr/bin/env"), environment: [:]),
      transportFactory: { _ in transport }))
    let queue = LocalAgentEventQueue()
    let old = LocalAgentSessionRecord(agent: .dsh, cwd: "/tmp", permissionTier: .workspaceWrite, dshSessionID: "old-session")
    let config = try makeTestRuntimeConfiguration(agent: .dsh, session: old)
    let runtime = DshAcpRuntime(configuration: config, process: process, eventQueue: queue)
    try await runtime.start()
    let events = await collectEvents(queue, stop: { if case .state(.idle) = $0 { return true }; return false })
    XCTAssertTrue(events.contains { if case .notice(let text) = $0 { return text.contains("resume") }; return false }, "\(events)")
    XCTAssertTrue(events.contains {
      if case .sessionChanged(let session) = $0 { return session.dshSessionID == "new-session" }
      return false
    }, "\(events)")
    XCTAssertEqual(order.get(), ["initialize", "session/resume", "session/new"])
  }

  func testDshReportsProcessBeforeSessionNew() async throws {
    let queue = LocalAgentEventQueue()
    let transport = FakeLocalAgentTransport(processID: 5555, startedAt: 42)
    let config = try makeTestRuntimeConfiguration(agent: .dsh)
    let processConfig = DshAcpProcessConfiguration(
      transport: LocalAgentTransportConfiguration(executable: URL(fileURLWithPath: "/usr/bin/env"), arguments: ["dsh"], environment: [:]),
      transportFactory: { _ in transport })
    let process = DshAcpProcess(configuration: processConfig)
    let runtime = DshAcpRuntime(configuration: config, process: process, eventQueue: queue)
    transport.onWrite = { object in
      guard let method = object["method"] as? String, let id = object["id"] else { return }
      if method == "initialize" {
        transport.emit(["jsonrpc": "2.0", "id": id, "result": ["agentCapabilities": ["sessionCapabilities": ["resume": [:]]]]])
      } else if method == "session/new" {
        transport.emit(["jsonrpc": "2.0", "id": id, "result": ["sessionId": "sess-1", "configOptions": []]])
      }
    }
    let seen = SessionBox()
    await runtime.setProcessStartedHandler { session in
      seen.append(session)
      let wroteNewSession = transport.written(method: "session/new").isEmpty == false
      XCTAssertFalse(wroteNewSession, "endpoint must be activatable before session/new")
    }
    try await runtime.start()
    XCTAssertEqual(seen.get().first, AgentSession(pid: 5555, started: 42))
  }

  func testDshProcessConfigurationInheritsWebPatchAndPinsPermissionLast() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("dew-dsh-home-\(UUID().uuidString)")
    let web = home.appendingPathComponent("profiles/web", isDirectory: true)
    try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
    let webPatch = web.appendingPathComponent("cordis.patch.yml")
    try "[]".write(to: webPatch, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: home) }
    let bin = FileManager.default.temporaryDirectory.appendingPathComponent("dew-dsh-bin-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let fakeDsh = bin.appendingPathComponent("dsh")
    try "#!/bin/sh\n".write(to: fakeDsh, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeDsh.path)
    defer { try? FileManager.default.removeItem(at: bin) }
    var config = try makeTestRuntimeConfiguration(agent: .dsh)
    config.dshExecutableOverride = fakeDsh.path
    config.dshHomeOverride = home.path
    config.loginEnvironment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"]
    let processConfig = DshAcpRuntime.processConfiguration(for: config)
    let args = processConfig.transport.arguments
    let webIndex = try XCTUnwrap(args.firstIndex(of: webPatch.path))
    let overlayIndex = try XCTUnwrap(args.firstIndex(where: { $0.hasSuffix("/" + DshAcpOverlay.fileName) }))
    XCTAssertLessThan(webIndex, overlayIndex, "Dew's permission overlay must be the last patch")
    XCTAssertEqual(processConfig.transport.environment["DSH_PERMISSION_MODE"], LocalAgentPermissionTier.workspaceWrite.rawValue)
    XCTAssertEqual(processConfig.transport.environment["DSH_HOME"], home.path)
    XCTAssertNil(processConfig.transport.environment["DEW_MCP_TOKEN"], "shared dsh process holds no run token")
    let overlaySource = DshAcpOverlay.source(dshDataDirectory: URL(fileURLWithPath: "/tmp/dew-dsh-data"))
    XCTAssertTrue(overlaySource.contains("defaultPreset: !!js process.env.DSH_PERMISSION_MODE"))
    XCTAssertTrue(overlaySource.contains("read-only"))
    XCTAssertTrue(overlaySource.contains("session-persistence-jsonl"))
    XCTAssertTrue(overlaySource.contains("/tmp/dew-dsh-data/sessions"))
    XCTAssertFalse(overlaySource.contains("deepseek"), "overlay has no hard-coded model")
  }
  func testDshProcessStartIsSerializedAndInitializesOnce() async throws {
    let transport = makeTransport()
    let initializeCount = Counter()
    transport.onWrite = { object in
      guard let method = object["method"] as? String, let id = object["id"] else { return }
      if method == "initialize" {
        initializeCount.next()
        let requestID = (id as? Int) ?? 0
        Task {
          try? await Task.sleep(for: .milliseconds(30))
          transport.emit(["jsonrpc": "2.0", "id": requestID, "result": [
            "protocolVersion": 1,
            "agentCapabilities": ["sessionCapabilities": ["resume": [:]]],
          ]])
        }
      }
    }
    let process = DshAcpProcess(configuration: DshAcpProcessConfiguration(
      transport: LocalAgentTransportConfiguration(executable: URL(fileURLWithPath: "/usr/bin/env"), environment: [:]),
      transportFactory: { _ in transport }))
    async let first: Void = process.start()
    async let second: Void = process.start()
    _ = try await (first, second)
    XCTAssertEqual(initializeCount.get(), 1, "concurrent starts share one initialize")
    XCTAssertEqual(transport.written(method: "initialize").count, 1)
  }

  func testDshResumeApplyErrorDoesNotStartSilently() async throws {
    let transport = makeTransport()
    let order = LockedList()
    transport.onWrite = { object in
      guard let method = object["method"] as? String, let id = object["id"] else { return }
      order.append(method)
      switch method {
      case "initialize":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": [
          "protocolVersion": 1,
          "agentCapabilities": ["sessionCapabilities": ["close": [:], "resume": [:]]],
        ]])
      case "session/resume":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": [
          "sessionId": "old-session",
          "configOptions": [[
            "id": "model", "name": "Model", "currentValue": "other",
            "options": [["value": "other", "name": "Other"]],
          ]],
        ]])
      case "session/close":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": [:]])
      case "session/new":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": ["sessionId": "unexpected", "configOptions": []]])
      default:
        break
      }
    }
    let process = DshAcpProcess(configuration: DshAcpProcessConfiguration(
      transport: LocalAgentTransportConfiguration(executable: URL(fileURLWithPath: "/usr/bin/env"), environment: [:]),
      transportFactory: { _ in transport }))
    let queue = LocalAgentEventQueue()
    var config = try makeTestRuntimeConfiguration(agent: .dsh)
    config.model = "wanted/model"
    config.session = LocalAgentSessionRecord(agent: .dsh, cwd: config.cwd.path, permissionTier: .workspaceWrite,
                                             dshSessionID: "old-session")
    let runtime = DshAcpRuntime(configuration: config, process: process, eventQueue: queue)
    do {
      try await runtime.start()
      XCTFail("unsupported model must fail the resume")
    } catch let error as LocalAgentRuntimeError {
      guard case .unsupported = error else { return XCTFail("expected unsupported, got \(error)") }
    }
    XCTAssertFalse(order.get().contains("session/new"), "a failed resume must not silently use another session")
    XCTAssertTrue(order.get().contains("session/close"), "the attached resumed session is closed on apply failure")
    let current = await runtime.currentSession()
    XCTAssertNil(current?.dshSessionID)
  }

  func testDshCancelStopsQueuedPrompts() async throws {
    let transport = makeTransport()
    transport.onWrite = { object in
      guard let method = object["method"] as? String, let id = object["id"] else { return }
      switch method {
      case "initialize":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": [
          "protocolVersion": 1,
          "agentCapabilities": ["mcpCapabilities": ["http": true], "promptCapabilities": ["image": false],
                                "sessionCapabilities": ["close": [:]]],
        ]])
      case "session/new":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": ["sessionId": "sess-q", "configOptions": []]])
      case "session/close":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": [:]])
      default:
        break
      }
    }
    let process = DshAcpProcess(configuration: DshAcpProcessConfiguration(
      transport: LocalAgentTransportConfiguration(executable: URL(fileURLWithPath: "/usr/bin/env"), environment: [:]),
      transportFactory: { _ in transport }))
    let queue = LocalAgentEventQueue()
    let runtime = DshAcpRuntime(configuration: try makeTestRuntimeConfiguration(agent: .dsh), process: process, eventQueue: queue)
    try await runtime.start()
    _ = await collectEvents(queue, stop: { if case .state(.idle) = $0 { return true }; return false })
    transport.clearWritten()
    let turn1 = UUID()
    let turn2 = UUID()
    let promptTask = Task { try await runtime.send(LocalAgentPrompt(text: "first", turnID: turn1), behavior: .prompt) }
    let promptWriteRaw = await transport.waitForWrite(method: "session/prompt")
    let promptWrite = try XCTUnwrap(promptWriteRaw)
    let promptID = try XCTUnwrap(promptWrite["id"] as? Int)
    try await runtime.send(LocalAgentPrompt(text: "second", turnID: turn2), behavior: .prompt)
    await runtime.cancel()
    let events = await collectEvents(queue, stop: { event in
      if case .turnFinished(let id, _, _) = event { return id == turn2 }
      return false
    })
    XCTAssertTrue(events.contains {
      if case .turnFinished(let id, let reason, _) = $0 { return id == turn2 && reason == .canceled }
      return false
    }, "\(events)")
    transport.emit(["jsonrpc": "2.0", "id": promptID, "result": ["stopReason": "cancelled"]]) // lint: spelling-ok ACP wire value
    try await promptTask.value
    XCTAssertEqual(transport.written(method: "session/prompt").count, 1, "the queued prompt is never sent")
  }

  func testDshSelectsRequestedOptionAndBindsActionIdentity() async throws {
    let transport = makeTransport()
    transport.onWrite = { object in
      guard let method = object["method"] as? String, let id = object["id"] else { return }
      switch method {
      case "initialize":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": [
          "protocolVersion": 1,
          "agentCapabilities": ["promptCapabilities": ["image": false], "sessionCapabilities": ["close": [:]]],
        ]])
      case "session/new":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": ["sessionId": "sess-opt", "configOptions": []]])
      case "session/close":
        transport.emit(["jsonrpc": "2.0", "id": id, "result": [:]])
      default:
        break
      }
    }
    let process = DshAcpProcess(configuration: DshAcpProcessConfiguration(
      transport: LocalAgentTransportConfiguration(executable: URL(fileURLWithPath: "/usr/bin/env"), environment: [:]),
      transportFactory: { _ in transport }))
    let queue = LocalAgentEventQueue()
    let runtime = DshAcpRuntime(configuration: try makeTestRuntimeConfiguration(agent: .dsh), process: process, eventQueue: queue)
    try await runtime.start()
    _ = await collectEvents(queue, stop: { if case .state(.idle) = $0 { return true }; return false })
    transport.clearWritten()
    let promptTask = Task { try await runtime.send(LocalAgentPrompt(text: "run", turnID: UUID()), behavior: .prompt) }
    let promptWriteRaw = await transport.waitForWrite(method: "session/prompt")
    let promptWrite = try XCTUnwrap(promptWriteRaw)
    let promptID = try XCTUnwrap(promptWrite["id"] as? Int)
    transport.emit(["jsonrpc": "2.0", "method": "session/update", "params": [
      "sessionId": "sess-opt",
      "update": ["sessionUpdate": "tool_call", "toolCallId": "c1", "title": "bash", "status": "in_progress",
                 "rawInput": ["command": "ls"]],
    ]])
    transport.emit(["jsonrpc": "2.0", "id": 11, "method": "session/request_permission", "params": [
      "sessionId": "sess-opt",
      "toolCall": ["toolCallId": "c1"],
      "options": [["optionId": "always", "name": "Always allow", "kind": "allow_always"],
                  ["optionId": "session", "name": "Allow session", "kind": "allow_session"],
                  ["optionId": "once", "name": "Allow once", "kind": "allow_once"],
                  ["optionId": "no", "name": "Reject", "kind": "reject_once"]],
    ]])
    let events = await collectEvents(queue, stop: { if case .approvalRequested = $0 { return true }; return false })
    guard case .approvalRequested(let request)? = events.last(where: {
      if case .approvalRequested = $0 { return true }; return false
    }) else { return XCTFail("no request") }
    XCTAssertEqual(request.toolName, "bash")
    XCTAssertEqual(request.actionIdentity,
                   LocalApprovalIdentity.make(toolName: "bash", input: ["command": "ls"]))
    await runtime.respondToApproval(requestID: request.id, decision: .allowOnce)
    let response = try XCTUnwrap(transport.written.first { ($0["id"] as? Int) == 11 })
    let outcome = try XCTUnwrap((response["result"] as? [String: Any])?["outcome"] as? [String: Any])
    XCTAssertEqual(outcome["optionId"] as? String, "once", "must pick allow_once, not the first option")
    transport.emit(["jsonrpc": "2.0", "id": promptID, "result": ["stopReason": "end_turn"]])
    try await promptTask.value
  }

}
