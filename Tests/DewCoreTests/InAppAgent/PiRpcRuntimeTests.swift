import XCTest
@testable import DewCore

final class PiRpcRuntimeTests: XCTestCase {
  final class LockedList<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [T] = []
    func append(_ value: T) { lock.lock(); values.append(value); lock.unlock() }
    func get() -> [T] { lock.lock(); defer { lock.unlock() }; return values }
  }

  func testPiArgumentsCoverUserCleanSessionModelAndTier() throws {
    let config = try makeTestRuntimeConfiguration(agent: .pi)
    let extensionURL = URL(fileURLWithPath: "/tmp/dew-bridge.mjs")
    let base = PiRpcArguments.build(configuration: config, extensionPath: extensionURL)
    XCTAssertTrue(base.contains("--mode"))
    XCTAssertTrue(base.contains("rpc"))
    XCTAssertTrue(base.contains("--no-extensions"))
    XCTAssertTrue(base.contains("-e"))
    XCTAssertTrue(base.contains("builtin:mcp"))
    XCTAssertTrue(base.contains(extensionURL.path))
    XCTAssertTrue(base.contains("--no-approve"))
    XCTAssertFalse(base.contains("--model"), "no model is hard-coded")
    XCTAssertFalse(base.contains("--thinking"), "no thinking level is hard-coded")

    var user = config
    user.piConfigMode = .user
    user.model = "provider/model"
    user.thinking = "low"
    user.permissionTier = .readOnly
    user.trustProject = true
    user.session = LocalAgentSessionRecord(agent: .pi, cwd: "/tmp", permissionTier: .readOnly, piSessionFile: "/tmp/session.jsonl")
    let args = PiRpcArguments.build(configuration: user, extensionPath: extensionURL)
    XCTAssertFalse(args.contains("--no-extensions"))
    XCTAssertTrue(args.contains("--session"))
    XCTAssertTrue(args.contains("/tmp/session.jsonl"))
    XCTAssertTrue(args.contains("--model"))
    XCTAssertTrue(args.contains("provider/model"))
    XCTAssertTrue(args.contains("--thinking"))
    XCTAssertTrue(args.contains("low"))
    XCTAssertTrue(args.contains("--approve"))
    let toolsIndex = try XCTUnwrap(args.firstIndex(of: "--tools"))
    XCTAssertEqual(args[toolsIndex + 1], "read,grep,find,ls")
  }

  func testPiExtensionAndEnvironmentDoNotHardCodeSecretsOrModels() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dew-pi-ext-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try PiBridgeExtension.install(in: dir)
    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    let source = try String(contentsOf: url, encoding: .utf8)
    XCTAssertTrue(source.contains("registerMcpServer"))
    XCTAssertTrue(source.contains("DEW_MCP_URL"))
    XCTAssertTrue(source.contains("DEW_MCP_TOKEN"))
    XCTAssertTrue(source.contains("tool_call"))
    XCTAssertTrue(source.contains("ctx.ui.confirm"))
    XCTAssertTrue(source.contains("mcp__dew__"))
    XCTAssertFalse(source.contains("deepseek"))
    XCTAssertFalse(source.contains("openai"))
    let env = LocalAgentEnvironment.forRun(kind: .pi, login: ["PATH": "/usr/bin", "DEEPSEEK_API_KEY": "login-key"],
                                           runID: UUID(), endpointURL: URL(string: "http://127.0.0.1:1/runs/x/mcp")!,
                                           token: "run-token", permissionTier: .workspaceWrite, askBeforeTools: true,
                                           dshHome: URL(fileURLWithPath: "/tmp/dsh"))
    XCTAssertEqual(env["DEEPSEEK_API_KEY"], "login-key")
    XCTAssertEqual(env["DEW_MCP_TOKEN"], "run-token")
    XCTAssertEqual(env["DEW_PI_APPROVAL"], "ask")
    XCTAssertEqual(env["PI_SKIP_VERSION_CHECK"], "1")
    XCTAssertNil(env["DEW_SESSION"])
  }

  func testPiTurnApprovalToolsUsageAndNoAutoApprove() async throws {
    let queue = LocalAgentEventQueue()
    let transport = FakeLocalAgentTransport()
    let configs = LockedList<LocalAgentTransportConfiguration>()
    let config = try makeTestRuntimeConfiguration(agent: .pi)
    let runtime = PiRpcRuntime(configuration: config, eventQueue: queue, transportFactory: { configuration in
      configs.append(configuration)
      return transport
    }, settleGrace: 0.05)
    transport.onWrite = { object in
      guard let type = object["type"] as? String, let id = object["id"] else { return }
      switch type {
      case "get_state":
        transport.emit(["type": "response", "id": id, "success": true, "data": [
          "sessionFile": "/tmp/dew-pi-session.jsonl", "sessionId": "abc",
          "model": ["provider": "test", "id": "model-1"], "thinkingLevel": "medium",
        ]])
      case "prompt":
        transport.emit(["type": "response", "id": id, "success": true, "data": ["disposition": "started"]])
      case "clear_queue", "abort":
        transport.emit(["type": "response", "id": id, "success": true, "data": [:]])
      default:
        break
      }
    }
    try await runtime.start()
    let started = await collectEvents(queue, stop: { event in
      if case .state(.idle) = event { return true }
      return false
    })
    XCTAssertTrue(started.contains { event in
      if case .sessionChanged(let session) = event {
        return session.piSessionFile == "/tmp/dew-pi-session.jsonl" && session.model == "test/model-1"
      }
      return false
    }, "\(started)")
    XCTAssertTrue(FileManager.default.fileExists(atPath: config.workspace.stateDirectory.appendingPathComponent(PiBridgeExtension.fileName).path))
    XCTAssertFalse(configs.get().isEmpty)
    XCTAssertTrue(configs.get()[0].arguments.contains("--no-extensions"))
    XCTAssertNil(configs.get()[0].arguments.firstIndex(of: "--model"))

    let turnID = UUID()
    try await runtime.send(LocalAgentPrompt(text: "Open example.com", turnID: turnID), behavior: .prompt)
    transport.emit(["type": "message_update", "assistantMessageEvent": ["type": "text_delta", "delta": "Hi "]])
    transport.emit(["type": "message_update", "assistantMessageEvent": ["type": "text_delta", "delta": "there"]])
    transport.emit(["type": "message_update", "assistantMessageEvent": ["type": "thinking_delta", "delta": "plan"]])
    transport.emit(["type": "tool_execution_start", "toolCallId": "call-1", "toolName": "mcp__dew__open",
                    "args": ["url": "https://example.com"]])
    let details = String(decoding: try JSONSerialization.data(withJSONObject: [
      "toolCallId": "call-1", "toolName": "mcp__dew__open", "input": ["url": "https://example.com"],
    ]), as: UTF8.self)
    transport.emit(["type": "extension_ui_request", "id": "ui-1", "method": "confirm", "title": "Allow tool call?",
                    "message": details])
    let beforeApproval = await collectEvents(queue, stop: { event in
      if case .approvalRequested = event { return true }
      return false
    })
    guard case .approvalRequested(let request)? = beforeApproval.last(where: { event in
      if case .approvalRequested = event { return true }
      return false
    }) else { return XCTFail("no approval request") }
    XCTAssertEqual(request.id, "ui-1")
    XCTAssertEqual(request.toolCallID, "call-1")
    XCTAssertEqual(request.toolName, "mcp__dew__open")
    XCTAssertEqual(request.actionIdentity,
                   LocalApprovalIdentity.make(toolName: "mcp__dew__open", input: ["url": "https://example.com"]))
    XCTAssertFalse(transport.written.contains { ($0["type"] as? String) == "extension_ui_response" },
                   "runtime must not auto-approve")
    await runtime.respondToApproval(requestID: "ui-1", decision: .allowOnce)
    let answer = transport.written.first { ($0["type"] as? String) == "extension_ui_response" }
    XCTAssertEqual(answer?["id"] as? String, "ui-1")
    XCTAssertEqual(answer?["confirmed"] as? Bool, true)

    transport.emit(["type": "tool_execution_end", "toolCallId": "call-1", "toolName": "mcp__dew__open",
                    "result": ["content": [["type": "text", "text": "opened ok"]]], "isError": false, "durationMs": 12])
    transport.emit(["type": "message_end", "message": ["role": "assistant",
                                                       "usage": ["input": 10, "output": 5, "totalTokens": 15]]])
    transport.emit(["type": "agent_settled", "aborted": false])
    let finished = await collectEvents(queue, stop: { event in
      if case .state(.idle) = event { return true }
      return false
    })
    let all = beforeApproval + finished
    let texts = all.compactMap { event -> String? in
      if case .textDelta(let text) = event { return text }
      return nil
    }.joined()
    XCTAssertEqual(texts, "Hi there")
    XCTAssertTrue(all.contains { event in
      if case .reasoningDelta(let text) = event { return text == "plan" }
      return false
    })
    XCTAssertTrue(all.contains { event in
      if case .toolFinished(let call) = event { return call.status == .completed && call.resultPreview == "opened ok" && call.durationMs == 12 }
      return false
    })
    XCTAssertTrue(all.contains { event in
      if case .usage(let usage) = event { return usage.inputTokens == 10 && usage.outputTokens == 5 && usage.totalTokens == 15 }
      return false
    })
    XCTAssertTrue(finished.contains { event in
      if case .turnFinished(let id, let reason, let error) = event { return id == turnID && reason == .completed && error == nil }
      return false
    })
  }

  func testPiCancelSendsClearQueueAndAbort() async throws {
    let queue = LocalAgentEventQueue()
    let transport = FakeLocalAgentTransport()
    let config = try makeTestRuntimeConfiguration(agent: .pi)
    let runtime = PiRpcRuntime(configuration: config, eventQueue: queue, transportFactory: { _ in transport })
    transport.onWrite = { object in
      guard let type = object["type"] as? String, let id = object["id"] else { return }
      if type == "get_state" {
        transport.emit(["type": "response", "id": id, "success": true, "data": ["sessionFile": "/tmp/session.jsonl"]])
      } else if type == "prompt" {
        transport.emit(["type": "response", "id": id, "success": true, "data": ["disposition": "started"]])
        transport.emit(["type": "extension_ui_request", "id": "ui-1", "method": "confirm",
                        "title": "Allow tool call?", "message": "{\"toolCallId\":\"call-1\",\"toolName\":\"bash\"}"])
      } else if type == "clear_queue" || type == "abort" {
        transport.emit(["type": "response", "id": id, "success": true, "data": [:]])
      }
    }
    try await runtime.start()
    _ = await collectEvents(queue, stop: { if case .state(.idle) = $0 { return true }; return false })
    try await runtime.send(LocalAgentPrompt(text: "slow", turnID: UUID()), behavior: .prompt)
    _ = await collectEvents(queue, stop: { if case .approvalRequested = $0 { return true }; return false })
    await runtime.cancel()
    XCTAssertNotNil(transport.written(method: "clear_queue").first)
    XCTAssertNotNil(transport.written(method: "abort").first)
    let response = transport.written(method: "extension_ui_response").first
    XCTAssertEqual(response?["cancelled"] as? Bool, true) // lint: spelling-ok pi RPC response key
    let events = await collectEvents(queue, stop: { if case .turnFinished = $0 { return true }; return false })
    XCTAssertTrue(events.contains { if case .turnFinished(_, let reason, _) = $0 { return reason == .canceled }; return false }, "\(events)")
  }

  func testPiSuspendAndResumeReusesPersistedSession() async throws {
    let queue = LocalAgentEventQueue()
    let first = FakeLocalAgentTransport(processID: 1001)
    let second = FakeLocalAgentTransport(processID: 1002)
    let configs = LockedList<LocalAgentTransportConfiguration>()
    let config = try makeTestRuntimeConfiguration(agent: .pi)
    let runtime = PiRpcRuntime(configuration: config, eventQueue: queue, transportFactory: { configuration in
      configs.append(configuration)
      return configs.get().count == 1 ? first : second
    })
    for transport in [first, second] {
      transport.onWrite = { object in
        guard let type = object["type"] as? String, let id = object["id"] else { return }
        if type == "get_state" {
          transport.emit(["type": "response", "id": id, "success": true,
                          "data": ["sessionFile": "/tmp/persisted.jsonl", "sessionId": "sess"]])
        }
      }
    }
    try await runtime.start()
    _ = await collectEvents(queue, stop: { if case .state(.idle) = $0 { return true }; return false })
    await runtime.suspend()
    XCTAssertTrue(first.terminated)
    let suspended = await collectEvents(queue, stop: { if case .state(.suspended) = $0 { return true }; return false })
    XCTAssertTrue(suspended.contains { if case .state(.suspended) = $0 { return true }; return false })
    try await runtime.resume()
    _ = await collectEvents(queue, stop: { if case .state(.idle) = $0 { return true }; return false })
    XCTAssertEqual(configs.get().count, 2)
    let resumedArgs = configs.get()[1].arguments
    let sessionIndex = try XCTUnwrap(resumedArgs.firstIndex(of: "--session"))
    XCTAssertEqual(resumedArgs[sessionIndex + 1], "/tmp/persisted.jsonl")
  }

  func testPiProcessExitFailsRun() async throws {
    let queue = LocalAgentEventQueue()
    let transport = FakeLocalAgentTransport()
    let config = try makeTestRuntimeConfiguration(agent: .pi)
    let runtime = PiRpcRuntime(configuration: config, eventQueue: queue, transportFactory: { _ in transport })
    transport.onWrite = { object in
      guard let type = object["type"] as? String, let id = object["id"] else { return }
      if type == "get_state" {
        transport.emit(["type": "response", "id": id, "success": true, "data": ["sessionFile": "/tmp/session.jsonl"]])
      }
    }
    try await runtime.start()
    _ = await collectEvents(queue, stop: { if case .state(.idle) = $0 { return true }; return false })
    transport.emitExit(code: 1, signal: nil)
    let events = await collectEvents(queue, stop: { if case .state(.failed) = $0 { return true }; return false })
    XCTAssertTrue(events.contains { if case .processExited(let code, _) = $0 { return code == 1 }; return false }, "\(events)")
    XCTAssertTrue(events.contains { if case .state(.failed) = $0 { return true }; return false })
  }
  func testPiStartIsSerializedUntilHandshakeCompletes() async throws {
    let queue = LocalAgentEventQueue()
    let transport = FakeLocalAgentTransport()
    let config = try makeTestRuntimeConfiguration(agent: .pi)
    let runtime = PiRpcRuntime(configuration: config, eventQueue: queue, transportFactory: { _ in transport })
    let stateIDs = LockedList<String>()
    transport.onWrite = { object in
      guard (object["type"] as? String) == "get_state", let id = object["id"] as? String else { return }
      stateIDs.append(id)
    }
    let first = Task { try await runtime.start() }
    let stateWrite = await transport.waitForWrite(method: "get_state")
    let stateID = try XCTUnwrap(stateWrite?["id"] as? String)
    let secondDone = LockedList<Bool>()
    let second = Task {
      try await runtime.start()
      secondDone.append(true)
    }
    try? await Task.sleep(for: .milliseconds(60))
    XCTAssertTrue(secondDone.get().isEmpty, "the second start waits for the first handshake")
    XCTAssertEqual(stateIDs.get(), [stateID])
    transport.emit(["type": "response", "id": stateID, "success": true, "data": [
      "sessionFile": "/tmp/session.jsonl", "sessionId": "s1",
    ]])
    try await first.value
    try await second.value
    XCTAssertEqual(secondDone.get().count, 1)
  }

  func testPiSendIsSerializedAndPreservesPromptOrder() async throws {
    let queue = LocalAgentEventQueue()
    let transport = FakeLocalAgentTransport()
    let config = try makeTestRuntimeConfiguration(agent: .pi)
    let runtime = PiRpcRuntime(configuration: config, eventQueue: queue, transportFactory: { _ in transport })
    let promptIDs = LockedList<String>()
    transport.onWrite = { object in
      guard let type = object["type"] as? String, let id = object["id"] as? String else { return }
      if type == "get_state" {
        transport.emit(["type": "response", "id": id, "success": true, "data": ["sessionFile": "/tmp/s.jsonl"]])
      } else if type == "prompt" {
        promptIDs.append(id)
      } else if type == "clear_queue" || type == "abort" {
        transport.emit(["type": "response", "id": id, "success": true, "data": [:]])
      }
    }
    try await runtime.start()
    _ = await collectEvents(queue, stop: { if case .state(.idle) = $0 { return true }; return false })
    transport.clearWritten()
    let first = Task { try await runtime.send(LocalAgentPrompt(text: "one", turnID: UUID()), behavior: .prompt) }
    let firstWriteRaw = await transport.waitForWrite(method: "prompt")
    let firstWrite = try XCTUnwrap(firstWriteRaw)
    let firstID = try XCTUnwrap(firstWrite["id"] as? String)
    let second = Task { try await runtime.send(LocalAgentPrompt(text: "two", turnID: UUID()), behavior: .prompt) }
    try? await Task.sleep(for: .milliseconds(60))
    XCTAssertEqual(transport.written(method: "prompt").count, 1, "the second send waits for the first response")
    transport.emit(["type": "response", "id": firstID, "success": true, "data": ["disposition": "started"]])
    let deadline = Date().addingTimeInterval(2)
    while transport.written(method: "prompt").count < 2, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    let writtenPrompts = transport.written(method: "prompt")
    XCTAssertEqual(writtenPrompts.count, 2)
    XCTAssertEqual(writtenPrompts.map { $0["message"] as? String }, ["one", "two"])
    let secondID = try XCTUnwrap(writtenPrompts[1]["id"] as? String)
    transport.emit(["type": "response", "id": secondID, "success": true, "data": ["disposition": "started"]])
    try await first.value
    try await second.value
  }

  func testPiSelectRespondsWithRequestedOptionByKindNotFirst() async throws {
    let queue = LocalAgentEventQueue()
    let transport = FakeLocalAgentTransport()
    let config = try makeTestRuntimeConfiguration(agent: .pi)
    let runtime = PiRpcRuntime(configuration: config, eventQueue: queue, transportFactory: { _ in transport })
    transport.onWrite = { object in
      guard let type = object["type"] as? String, let id = object["id"] else { return }
      if type == "get_state" {
        transport.emit(["type": "response", "id": id, "success": true, "data": ["sessionFile": "/tmp/s.jsonl"]])
      }
    }
    try await runtime.start()
    _ = await collectEvents(queue, stop: { if case .state(.idle) = $0 { return true }; return false })
    transport.clearWritten()
    let options: [[String: Any]] = [
      ["value": "always", "label": "Always allow"],
      ["value": "once", "label": "Allow once"],
      ["value": "reject", "label": "Reject"],
    ]
    transport.emit(["type": "extension_ui_request", "id": "sel-1", "method": "select",
                    "title": "Pick", "options": options])
    let events = await collectEvents(queue, stop: { if case .approvalRequested = $0 { return true }; return false })
    guard case .approvalRequested(let request)? = events.last(where: {
      if case .approvalRequested = $0 { return true }; return false
    }) else { return XCTFail("no select request") }
    XCTAssertEqual(request.options.map(\.kind), [.allowAlways, .allowOnce, .reject])
    await runtime.respondToApproval(requestID: request.id, decision: .allowOnce)
    var response = try XCTUnwrap(transport.written.first { ($0["id"] as? String) == "sel-1" })
    XCTAssertEqual(response["value"] as? String, "once", "allow_once must be chosen, not the first option")

    transport.emit(["type": "extension_ui_request", "id": "sel-2", "method": "select",
                    "title": "Pick", "options": options])
    _ = await collectEvents(queue, stop: { if case .approvalRequested = $0 { return true }; return false })
    await runtime.respondToApproval(requestID: "sel-2", decision: .selected("not-offered"))
    response = try XCTUnwrap(transport.written.first { ($0["id"] as? String) == "sel-2" })
    XCTAssertEqual(response["cancelled"] as? Bool, true) // lint: spelling-ok pi RPC response key
  }

}
