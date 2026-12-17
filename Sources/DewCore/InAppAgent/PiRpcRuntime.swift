import Foundation

/// Builds pi's RPC command line without hard-coding any model, credential or user configuration path.
public enum PiRpcArguments {
  public static func build(configuration: LocalAgentRuntimeConfiguration, extensionPath: URL) -> [String] {
    var args = ["--mode", "rpc"]
    if let session = configuration.session, session.agent == .pi {
      if let file = session.piSessionFile, !file.isEmpty {
        args += ["--session", file]
      } else if let id = session.piSessionID, !id.isEmpty {
        args += ["--session-id", id]
      }
    }
    if let sessionDirectory = configuration.workspace.piSessionDirectory {
      args += ["--session-dir", sessionDirectory.path]
    }
    switch configuration.piConfigMode {
    case .clean:
      args += ["--no-extensions", "-e", "builtin:mcp"]
    case .user:
      break
    }
    args += ["-e", extensionPath.path]
    if configuration.permissionTier == .readOnly {
      args += ["--tools", "read,grep,find,ls"]
    }
    args += [configuration.trustProject ? "--approve" : "--no-approve"]
    if let model = configuration.model, !model.isEmpty { args += ["--model", model] }
    if let thinking = configuration.thinking, !thinking.isEmpty { args += ["--thinking", thinking] }
    return args
  }
}

/// pi over `pi --mode rpc`: one process per live chat, strict LF JSONL on stdin/stdout, normalizing streaming text,
/// reasoning, tool lifecycle, extension UI approvals, usage and settle into `LocalAgentEvent`s.
public actor PiRpcRuntime: LocalAgentRuntime {
  public nonisolated let kind: InAppAgentKind = .pi
  public nonisolated let eventQueue: LocalAgentEventQueue

  private struct PendingRequest {
    var continuation: CheckedContinuation<JSONValue, Error>
    var command: String
  }

  private struct PendingApproval {
    var method: String
    var options: [LocalApprovalOption]
  }

  private let configuration: LocalAgentRuntimeConfiguration
  private let transportFactory: LocalAgentTransportFactory
  private let settleGrace: TimeInterval
  private let requestTimeout: TimeInterval
  private let handshakeTimeout: TimeInterval

  private var inboundStream: AsyncStream<Data>?
  private var inboundContinuation: AsyncStream<Data>.Continuation?
  private var inboundTask: Task<Void, Never>?

  private var transport: (any LocalAgentTransport)?
  private var extensionURL: URL?
  private var sessionRecord: LocalAgentSessionRecord
  private var nextRequestID = 0
  private var pendingRequests: [String: PendingRequest] = [:]
  private var pendingTimers: [String: Task<Void, Never>] = [:]
  private var pendingApprovals: [String: PendingApproval] = [:]
  private var tools: [String: LocalToolCall] = [:]
  private var currentTurnID: UUID?
  private var turnActive = false
  private var settleTimer: Task<Void, Never>?
  private var state: LocalAgentRunState = .idle
  private var intentionalStop = false
  private var hasStarted = false
  private var starting = false
  private var startWaiters: [CheckedContinuation<Void, Error>] = []
  private var sendTail: Task<Void, Error>?
  private var processStartedHandler: (@Sendable (AgentSession) async -> Void)?

  public init(configuration: LocalAgentRuntimeConfiguration,
              eventQueue: LocalAgentEventQueue = LocalAgentEventQueue(),
              transportFactory: @escaping LocalAgentTransportFactory = { JSONLineProcess(configuration: $0) },
              settleGrace: TimeInterval = 1.0,
              requestTimeout: TimeInterval = 30,
              handshakeTimeout: TimeInterval = 15) {
    self.configuration = configuration
    self.eventQueue = eventQueue
    self.transportFactory = transportFactory
    self.settleGrace = settleGrace
    self.requestTimeout = requestTimeout
    self.handshakeTimeout = handshakeTimeout
    self.sessionRecord = configuration.session ?? LocalAgentSessionRecord(
      agent: .pi, cwd: configuration.cwd.path, model: configuration.model, thinking: configuration.thinking,
      permissionTier: configuration.permissionTier)
  }

  // MARK: Lifecycle

  public func setProcessStartedHandler(_ handler: @escaping @Sendable (AgentSession) async -> Void) async {
    processStartedHandler = handler
  }

  public func start() async throws {
    if starting {
      try await withCheckedThrowingContinuation { startWaiters.append($0) }
      return
    }
    if let transport, transport.processID > 0, !intentionalStop { return }
    starting = true
    do {
      try await performStart()
      finishStart(nil)
    } catch {
      finishStart(error)
      throw error
    }
  }

  private func finishStart(_ error: Error?) {
    starting = false
    let waiters = startWaiters
    startWaiters.removeAll()
    for waiter in waiters {
      if let error { waiter.resume(throwing: error) } else { waiter.resume() }
    }
  }

  private func performStart() async throws {
    if let transport, transport.processID > 0, !intentionalStop { return }
    if hasStarted, transport != nil { return }
    hasStarted = true
    intentionalStop = false
    emit(.state(.starting))
    let envBase = LocalAgentEnvironment.base(login: configuration.loginEnvironment)
    let resolver = LocalAgentExecutableResolver(environment: envBase)
    guard let executable = resolver.resolvePi(overridePath: configuration.piExecutableOverride) else {
      hasStarted = false
      emit(.state(.failed))
      throw LocalAgentRuntimeError.executableNotFound("pi")
    }
    let extensionPath = try PiBridgeExtension.install(in: configuration.workspace.stateDirectory)
    extensionURL = extensionPath
    var launchConfiguration = configuration
    launchConfiguration.session = sessionRecord
    let args = PiRpcArguments.build(configuration: launchConfiguration, extensionPath: extensionPath)
    let dshHome = LocalAgentEnvironment.resolvedDshHome(login: configuration.loginEnvironment,
                                                        overridePath: configuration.dshHomeOverride, env: envBase)
    let environment = LocalAgentEnvironment.forRun(
      kind: .pi, login: configuration.loginEnvironment, runID: configuration.runID,
      endpointURL: configuration.mcpEndpointURL, token: configuration.mcpToken,
      permissionTier: configuration.permissionTier, askBeforeTools: configuration.askBeforeTools, dshHome: dshHome)
    let transportConfiguration = LocalAgentTransportConfiguration(
      executable: executable, arguments: args, environment: environment,
      currentDirectory: configuration.cwd, label: "pi")
    do {
      let newTransport = try transportFactory(transportConfiguration)
      let continuation = prepareInbound()
      try newTransport.start(
        onLine: { data in continuation.yield(data) },
        onStderr: { _ in },
        onExit: { [weak self] code, signal in
          Task { await self?.handleProcessExit(exitCode: code, signal: signal) }
        })
      transport = newTransport
      if newTransport.processID > 0, let handler = processStartedHandler {
        await handler(AgentSession(pid: newTransport.processID, started: newTransport.startedAt))
      }
      let stateResponse = try await request("get_state", fields: [:], timeout: handshakeTimeout)
      updateSessionFromState(stateResponse)
      state = .idle
      emit(.sessionChanged(sessionRecord))
      emit(.state(.idle))
    } catch {
      await tearDownTransport()
      hasStarted = false
      if case LocalAgentRuntimeError.executableNotFound = error {
        throw error
      }
      if let runtimeError = error as? LocalAgentRuntimeError {
        emit(.state(.failed))
        throw runtimeError
      }
      emit(.error(LocalAgentError("Couldn't start pi: \(error.localizedDescription)", retryable: true)))
      emit(.state(.failed))
      throw LocalAgentRuntimeError.launchFailed("Couldn't start pi: \(error.localizedDescription)")
    }
  }

  private func prepareInbound() -> AsyncStream<Data>.Continuation {
    inboundTask?.cancel()
    inboundTask = nil
    var continuation: AsyncStream<Data>.Continuation!
    let stream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(4096)) { continuation = $0 }
    inboundStream = stream
    inboundContinuation = continuation
    inboundTask = Task { [weak self] in
      for await line in stream {
        guard let self else { return }
        await self.handleLine(line)
      }
    }
    return continuation
  }

  public func resume() async throws {
    if let transport, transport.processID > 0, !intentionalStop { return }
    hasStarted = false
    try await start()
  }

  public func suspend() async {
    guard transport != nil else { return }
    if turnActive, let turnID = currentTurnID {
      finishTurn(turnID: turnID, reason: .interrupted, error: nil)
    }
    settleTimer?.cancel(); settleTimer = nil
    await tearDownTransport()
    state = .suspended
    emit(.state(.suspended))
  }

  public func stop() async {
    intentionalStop = true
    sendTail?.cancel()
    sendTail = nil
    if turnActive, let turnID = currentTurnID {
      finishTurn(turnID: turnID, reason: .canceled, error: nil)
    }
    cancelAllPending(error: LocalAgentRuntimeError.notRunning)
    resolvePendingApprovalsAsCanceled()
    settleTimer?.cancel(); settleTimer = nil
    await tearDownTransport()
    hasStarted = false
    state = .idle
    emit(.state(.idle))
  }

  private func tearDownTransport() async {
    intentionalStop = true
    inboundTask?.cancel()
    inboundTask = nil
    inboundContinuation?.finish()
    inboundContinuation = nil
    inboundStream = nil
    guard let transport else { return }
    self.transport = nil
    LocalAgentProcessRegistry.shared.unregister(transport)
    transport.closeStdin()
    await transport.terminate(grace: 2)
  }

  public func processSession() async -> AgentSession? {
    guard let transport, transport.processID > 0 else { return nil }
    return AgentSession(pid: transport.processID, started: transport.startedAt)
  }

  public func currentSession() async -> LocalAgentSessionRecord? { sessionRecord }

  // MARK: Sending and canceling

  public func send(_ prompt: LocalAgentPrompt, behavior: LocalAgentSendBehavior = .prompt) async throws {
    let previous = sendTail
    let task = Task { [weak self] () throws -> Void in
      _ = await previous?.result
      guard let self else { throw LocalAgentRuntimeError.notRunning }
      try await self.performSend(prompt, behavior: behavior)
    }
    sendTail = task
    try await task.value
  }

  private func performSend(_ prompt: LocalAgentPrompt, behavior: LocalAgentSendBehavior) async throws {
    if Task.isCancelled { throw LocalAgentRuntimeError.notRunning }
    if transport == nil || state == .suspended || state == .failed || state == .canceled {
      try await start()
    }
    guard transport != nil else { throw LocalAgentRuntimeError.notRunning }
    let turnID = prompt.turnID ?? UUID()
    let wasActive = turnActive
    currentTurnID = turnID
    turnActive = true
    emit(.turnStarted(turnID: turnID))
    state = .running
    emit(.state(.running))
    var fields: [String: JSONValue] = ["message": .string(prompt.text)]
    if !prompt.images.isEmpty {
      fields["images"] = .array(prompt.images.map { image in
        [
          "type": .string("image"),
          "data": .string(image.dataBase64 ?? ""),
          "mimeType": .string(image.mimeType),
        ]
      })
    }
    if behavior == .steer {
      fields["streamingBehavior"] = .string("steer")
    } else if behavior == .followUp || (behavior == .prompt && wasActive) {
      // A prompt while pi is streaming needs pi's streamingBehavior (a new prompt without it errors).
      fields["streamingBehavior"] = .string("followUp")
    }
    do {
      let response = try await request("prompt", fields: fields, timeout: requestTimeout)
      let disposition = response["disposition"]?.string
      if disposition == "handled" {
        // An extension command consumed the prompt: no model run will settle.
        finishTurn(turnID: turnID, reason: .completed, error: nil)
      }
    } catch {
      if turnActive, currentTurnID == turnID {
        finishTurn(turnID: turnID, reason: .failed, error: error.localizedDescription)
      }
      throw error
    }
  }

  public func cancel() async {
    guard transport != nil, turnActive, let turnID = currentTurnID else { return }
    state = .stopping
    emit(.state(.stopping))
    resolvePendingApprovalsAsCanceled()
    _ = try? await request("clear_queue", fields: [:], timeout: 2)
    do {
      _ = try await request("abort", fields: [:], timeout: 5)
      // The settle event (`agent_settled {aborted:true}`) normally finishes the turn; a build without it settles here.
      if turnActive, currentTurnID == turnID {
        finishTurn(turnID: turnID, reason: .canceled, error: nil)
      }
    } catch {
      if turnActive, currentTurnID == turnID {
        await tearDownTransport()
        finishTurn(turnID: turnID, reason: .canceled, error: nil)
      }
    }
  }

  public func respondToApproval(requestID: String, decision: LocalApprovalDecision) async {
    guard let approval = pendingApprovals.removeValue(forKey: requestID) else { return }
    var response: [String: JSONValue] = ["type": .string("extension_ui_response"), "id": .string(requestID)]
    switch approval.method {
    case "confirm":
      if decision == .cancel {
        response["cancelled"] = .bool(true) // lint: spelling-ok pi RPC response key
      } else {
        response["confirmed"] = .bool(decision.allows)
      }
    case "select":
      if let option = Self.selectOption(for: decision, in: approval.options) {
        response["value"] = .string(option.id)
      } else {
        response["cancelled"] = .bool(true) // lint: spelling-ok pi RPC response key
      }
    default:
      response["cancelled"] = .bool(true) // lint: spelling-ok pi RPC response key
    }
    do { try write(response) } catch {
      emit(.error(LocalAgentError("Couldn't answer pi's approval request: \(error.localizedDescription)", retryable: true)))
    }
    emit(.approvalResolved(requestID: requestID, decision: decision))
    updateStateAfterApprovals()
  }

  private static func selectOption(for decision: LocalApprovalDecision,
                                  in options: [LocalApprovalOption]) -> LocalApprovalOption? {
    switch decision {
    case .cancel:
      return nil
    case .selected(let value):
      return options.first { $0.id == value }
    case .allowOnce:
      return options.first { $0.kind == .allowOnce }
    case .allowSession:
      return options.first { $0.kind == .allowSession }
    case .allowAlways:
      return options.first { $0.kind == .allowAlways }
    case .reject:
      return options.first { $0.kind == .reject }
    }
  }

  // MARK: Wire

  private func write(_ object: [String: JSONValue]) throws {
    guard let transport else { throw LocalAgentRuntimeError.notRunning }
    let data = JSONValue.object(object).encodedLine()
    do {
      try transport.writeLine(data)
    } catch {
      throw LocalAgentRuntimeError.requestFailed("Couldn't write to pi: \(error.localizedDescription)")
    }
  }

  private func request(_ command: String, fields: [String: JSONValue], timeout: TimeInterval? = nil) async throws -> JSONValue {
    nextRequestID += 1
    let id = "dew-\(nextRequestID)"
    var object = fields
    object["id"] = .string(id)
    object["type"] = .string(command)
    return try await withCheckedThrowingContinuation { continuation in
      pendingRequests[id] = PendingRequest(continuation: continuation, command: command)
      let limit = timeout ?? requestTimeout
      pendingTimers[id] = Task { [weak self] in
        try? await Task.sleep(for: .seconds(limit))
        guard !Task.isCancelled else { return }
        await self?.timeoutRequest(id: id, command: command)
      }
      do {
        try write(object)
      } catch {
        let pending = pendingRequests.removeValue(forKey: id)
        pendingTimers.removeValue(forKey: id)?.cancel()
        pending?.continuation.resume(throwing: error)
      }
    }
  }

  private func timeoutRequest(id: String, command: String) {
    guard let pending = pendingRequests.removeValue(forKey: id) else { return }
    pendingTimers.removeValue(forKey: id)?.cancel()
    let error: LocalAgentRuntimeError = command == "get_state" || command == "initialize"
      ? .handshakeTimedOut("pi didn't answer \(command) in time.")
      : .requestFailed("pi didn't answer \(command) in time.")
    pending.continuation.resume(throwing: error)
  }

  private func cancelAllPending(error: Error) {
    let all = pendingRequests
    pendingRequests.removeAll()
    for timer in pendingTimers.values { timer.cancel() }
    pendingTimers.removeAll()
    for pending in all.values { pending.continuation.resume(throwing: error) }
  }

  private func handleLine(_ data: Data) {
    guard let json = JSONValue.decode(data), let object = json.object else { return }
    guard let type = object["type"]?.string else { return }
    switch type {
    case "response":
      handleResponse(object)
    case "extension_ui_request":
      handleUIRequest(object)
    default:
      handleEvent(type: type, object: object)
    }
  }

  private func handleResponse(_ object: [String: JSONValue]) {
    let id: String?
    if let string = object["id"]?.string { id = string }
    else if let number = object["id"]?.int { id = String(number) }
    else { id = nil }
    guard let id, let pending = pendingRequests.removeValue(forKey: id) else { return }
    pendingTimers.removeValue(forKey: id)?.cancel()
    if object["success"]?.bool == true {
      pending.continuation.resume(returning: object["data"] ?? object["result"] ?? .null)
    } else {
      let message = object["error"]?.string ?? object["message"]?.string ?? "pi request failed"
      pending.continuation.resume(throwing: LocalAgentRuntimeError.requestFailed(message))
    }
  }

  private func handleUIRequest(_ object: [String: JSONValue]) {
    guard let id = object["id"]?.string ?? object["id"]?.int.map(String.init),
          let method = object["method"]?.string else { return }
    switch method {
    case "confirm", "select", "input", "editor":
      var toolCallID: String?
      var toolName: String?
      var parsedInput: JSONValue?
      var parsedDetails = false
      if let message = object["message"]?.string,
         let parsed = JSONValue.decode(Data(message.utf8))?.object {
        toolCallID = parsed["toolCallId"]?.string
        toolName = parsed["toolName"]?.string
        parsedInput = parsed["input"]
        parsedDetails = true
      }
      let title = toolName.map { "Allow \($0)?" }
        ?? object["title"]?.string ?? object["message"]?.string ?? "Allow tool call?"
      let message = object["message"]?.string
      var options: [LocalApprovalOption] = []
      if method == "confirm" {
        options = [LocalApprovalOption(id: "allow", title: "Allow once", kind: .allowOnce),
                   LocalApprovalOption(id: "reject", title: "Reject", kind: .reject)]
      } else if let rawOptions = object["options"]?.array {
        for (index, item) in rawOptions.enumerated() {
          let value = item.string ?? item["value"]?.string ?? item["label"]?.string ?? "\(index)"
          let name = item.string ?? item["label"]?.string ?? item["name"]?.string ?? value
          options.append(LocalApprovalOption(id: value, title: name,
                                             kind: Self.optionKind(id: value, title: name)))
        }
      } else {
        options = [LocalApprovalOption(id: "allow", title: "Allow once", kind: .allowOnce),
                   LocalApprovalOption(id: "reject", title: "Reject", kind: .reject)]
      }
      pendingApprovals[id] = PendingApproval(method: method, options: options)
      if let toolCallID {
        if var tool = tools[toolCallID] {
          tool.status = .awaitingApproval
          if tool.name.isEmpty, let toolName { tool.name = toolName }
          if tool.input == nil { tool.input = parsedInput }
          tools[toolCallID] = tool
          emit(.toolUpdated(tool))
        } else if let toolName {
          let tool = LocalToolCall(toolCallID: toolCallID, name: toolName, input: parsedInput, status: .awaitingApproval)
          tools[toolCallID] = tool
          emit(.toolStarted(tool))
        }
      }
      let resolvedToolName = toolName ?? object["title"]?.string
      let identity = resolvedToolName.map { LocalApprovalIdentity.make(toolName: $0, input: parsedInput) }
      emit(.approvalRequested(LocalApprovalRequest(
        id: id, toolCallID: toolCallID, toolName: resolvedToolName, input: parsedInput, actionIdentity: identity,
        title: title, message: message, options: options)))
      state = .waitingForApproval
      emit(.state(.waitingForApproval))
    case "notify":
      if let message = object["message"]?.string { emit(.notice(message)) }
    case "setStatus", "setWidget", "setTitle", "set_editor_text":
      break
    default:
      if object["id"] != nil {
        // An unsupported dialog: cancel it rather than approve anything automatically.
        try? write(["type": .string("extension_ui_response"), "id": .string(id), "cancelled": .bool(true)]) // lint: spelling-ok pi RPC response key
      }
    }
  }

  private static func optionKind(id: String, title: String) -> LocalApprovalOption.Kind {
    let raw = id.lowercased()
    let name = title.lowercased()
    let combined = raw + " " + name
    if combined.contains("always") { return .allowAlways }
    if combined.contains("session") || combined.contains("chat") { return .allowSession }
    if combined.contains("reject") || combined.contains("deny") || combined.contains("cancel") || combined.contains("don't") || combined.contains("no") {
      return .reject
    }
    if combined.contains("allow") || combined.contains("approve") || combined.contains("yes") || combined.contains("accept") {
      return .allowOnce
    }
    return .other
  }

  private func handleEvent(type: String, object: [String: JSONValue]) {
    switch type {
    case "agent_start":
      state = .running
      emit(.state(.running))
    case "message_update":
      guard let update = object["assistantMessageEvent"]?.object, let kind = update["type"]?.string else { return }
      switch kind {
      case "text_delta":
        if let delta = update["delta"]?.string { emit(.textDelta(delta)) }
      case "thinking_delta":
        if let delta = update["delta"]?.string { emit(.reasoningDelta(delta)) }
      default:
        break
      }
    case "message_end":
      if let message = object["message"]?.object {
        if let usage = Self.usage(from: message["usage"]) { emit(.usage(usage)) }
        if message["role"]?.string == "assistant", message["stopReason"]?.string == "error" {
          let errorMessage = message["errorMessage"]?.string ?? "pi reported an error"
          emit(.error(LocalAgentError(errorMessage, retryable: true)))
        }
      }
    case "tool_execution_start":
      guard let id = object["toolCallId"]?.string else { return }
      let name = object["toolName"]?.string ?? "tool"
      let tool = LocalToolCall(toolCallID: id, name: name, input: object["args"], status: .running)
      tools[id] = tool
      emit(.toolStarted(tool))
    case "tool_execution_update":
      guard let id = object["toolCallId"]?.string else { return }
      var tool = tools[id] ?? LocalToolCall(toolCallID: id, name: object["toolName"]?.string ?? "tool", status: .running)
      if let preview = Self.piToolPreview(object["partialResult"]) { tool.resultPreview = preview }
      tools[id] = tool
      emit(.toolUpdated(tool))
    case "tool_execution_end":
      guard let id = object["toolCallId"]?.string else { return }
      var tool = tools[id] ?? LocalToolCall(toolCallID: id, name: object["toolName"]?.string ?? "tool", status: .running)
      let isError = object["isError"]?.bool ?? false
      let parsed = Self.piToolResult(object["result"])
      tool.resultPreview = parsed.text
      tool.images = parsed.images
      tool.isError = isError
      tool.durationMs = object["durationMs"]?.int
      tool.status = isError ? .failed : .completed
      tools[id] = tool
      emit(.toolFinished(tool))
    case "turn_end":
      if let usage = Self.usage(from: object["message"]?["usage"] ?? object["usage"]) { emit(.usage(usage)) }
    case "agent_end":
      if object["willRetry"]?.bool == true { return }
      settleTimer?.cancel()
      let grace = settleGrace
      settleTimer = Task { [weak self] in
        guard let self else { return }
        try? await Task.sleep(for: .seconds(grace))
        guard !Task.isCancelled else { return }
        await self.finishFromFallbackSettle()
      }
    case "agent_settled":
      settleTimer?.cancel(); settleTimer = nil
      let aborted = object["aborted"]?.bool ?? false
      if turnActive {
        finishTurn(turnID: currentTurnID, reason: aborted ? .canceled : .completed, error: nil)
      }
      state = .idle
      emit(.state(.idle))
    case "auto_retry_start":
      let attempt = object["attempt"]?.int
      let delay = object["delayMs"]?.int
      let detail = [attempt.map { "attempt \($0)" }, delay.map { "in \($0) ms" }].compactMap { $0 }.joined(separator: " ")
      emit(.notice("pi is retrying" + (detail.isEmpty ? "" : " (\(detail))")))
    case "extension_error":
      let message = object["error"]?.string ?? object["message"]?.string ?? "pi extension error"
      emit(.error(LocalAgentError(message, retryable: true)))
    default:
      break
    }
  }

  private func finishFromFallbackSettle() {
    guard turnActive else { return }
    finishTurn(turnID: currentTurnID, reason: .completed, error: nil)
    state = .idle
    emit(.state(.idle))
  }

  private func finishTurn(turnID: UUID?, reason: LocalTurnStopReason, error: String?) {
    turnActive = false
    if currentTurnID == turnID { currentTurnID = nil }
    emit(.turnFinished(turnID: turnID, stopReason: reason, error: error))
    if state != .idle {
      state = .idle
      emit(.state(.idle))
    }
  }

  private func updateStateAfterApprovals() {
    guard turnActive else {
      state = .idle
      emit(.state(.idle))
      return
    }
    if !pendingApprovals.isEmpty {
      state = .waitingForApproval
      emit(.state(.waitingForApproval))
    } else {
      state = .running
      emit(.state(.running))
    }
  }

  private func resolvePendingApprovalsAsCanceled() {
    let pending = pendingApprovals
    pendingApprovals.removeAll()
    for id in pending.keys {
      let response: [String: JSONValue] = [
        "type": .string("extension_ui_response"), "id": .string(id),
        "cancelled": .bool(true), // lint: spelling-ok pi RPC response key
      ]
      try? write(response)
      emit(.approvalResolved(requestID: id, decision: .cancel))
    }
  }

  private func handleProcessExit(exitCode: Int32?, signal: Int32?) {
    guard !intentionalStop else {
      cancelAllPending(error: LocalAgentRuntimeError.notRunning)
      return
    }
    transport = nil
    cancelAllPending(error: LocalAgentRuntimeError.processExited("pi exited (code \(exitCode.map(String.init) ?? "-"), signal \(signal.map(String.init) ?? "-"))."))
    resolvePendingApprovalsAsCanceled()
    if turnActive {
      let message = "pi exited before finishing the turn."
      finishTurn(turnID: currentTurnID, reason: .failed, error: message)
    }
    settleTimer?.cancel(); settleTimer = nil
    state = .failed
    emit(.processExited(exitCode: exitCode, signal: signal))
    emit(.state(.failed))
    hasStarted = false
  }

  // MARK: Session and parsing helpers

  private func updateSessionFromState(_ data: JSONValue) {
    guard let object = data.object else { return }
    if let file = object["sessionFile"]?.string { sessionRecord.piSessionFile = file }
    if let id = object["sessionId"]?.string { sessionRecord.piSessionID = id }
    if let model = Self.modelName(object["model"]) { sessionRecord.model = model }
    if let thinking = object["thinkingLevel"]?.string { sessionRecord.thinking = thinking }
    sessionRecord.cwd = configuration.cwd.path
    sessionRecord.permissionTier = configuration.permissionTier
    if let identifier = sessionRecord.identifier { sessionRecord = sessionRecordWithIdentifier(identifier) }
  }

  private func sessionRecordWithIdentifier(_ identifier: String) -> LocalAgentSessionRecord {
    var copy = sessionRecord
    if copy.piSessionFile == nil { copy.piSessionFile = identifier }
    return copy
  }

  private static func modelName(_ value: JSONValue?) -> String? {
    guard let value else { return nil }
    if let string = value.string { return string }
    if let object = value.object {
      if let id = object["id"]?.string ?? object["modelId"]?.string ?? object["model"]?.string {
        if let provider = object["provider"]?.string, !provider.isEmpty { return "\(provider)/\(id)" }
        return id
      }
    }
    return nil
  }

  private static func usage(from value: JSONValue?) -> LocalTokenUsage? {
    guard let object = value?.object else { return nil }
    let usage = LocalTokenUsage(
      inputTokens: object["input"]?.int ?? object["inputTokens"]?.int,
      outputTokens: object["output"]?.int ?? object["outputTokens"]?.int,
      cacheReadTokens: object["cacheRead"]?.int ?? object["cacheReadTokens"]?.int,
      cacheWriteTokens: object["cacheWrite"]?.int ?? object["cacheWriteTokens"]?.int,
      reasoningTokens: object["reasoning"]?.int ?? object["reasoningTokens"]?.int,
      totalTokens: object["totalTokens"]?.int ?? object["total"]?.int)
    return usage
  }

  private static func textAndImages(from content: JSONValue?) -> (String, [LocalAgentImage]) {
    guard let content else { return ("", []) }
    if let string = content.string { return (string, []) }
    guard let array = content.array else { return ("", []) }
    var parts: [String] = []
    var images: [LocalAgentImage] = []
    for item in array {
      guard let object = item.object else { continue }
      switch object["type"]?.string {
      case "text":
        if let text = object["text"]?.string { parts.append(text) }
      case "image":
        if let data = object["data"]?.string {
          images.append(LocalAgentImage(mimeType: object["mimeType"]?.string ?? "image/png", dataBase64: data))
        }
      default:
        if let text = object["text"]?.string { parts.append(text) }
      }
    }
    return (parts.joined(separator: "\n"), images)
  }

  private static func piToolResult(_ value: JSONValue?) -> (text: String?, images: [LocalAgentImage]) {
    guard let value else { return (nil, []) }
    if let object = value.object {
      let (text, images) = textAndImages(from: object["content"])
      return (text.isEmpty ? nil : clipPreview(text), images)
    }
    let (text, images) = textAndImages(from: value)
    return (text.isEmpty ? nil : clipPreview(text), images)
  }

  private static func piToolPreview(_ value: JSONValue?) -> String? {
    guard let value else { return nil }
    if let object = value.object {
      let (text, _) = textAndImages(from: object["content"])
      if !text.isEmpty { return clipPreview(text) }
      return String(decoding: value.encodedLine(), as: UTF8.self)
    }
    let (text, _) = textAndImages(from: value)
    return text.isEmpty ? nil : clipPreview(text)
  }

  private static func clipPreview(_ text: String) -> String {
    let limit = LocalChatTranscript.maxToolPreviewCharacters
    guard text.count > limit else { return text }
    return String(text.prefix(limit)) + "\n[trimmed]"
  }

  private func emit(_ event: LocalAgentEvent) {
    eventQueue.push(event)
  }
}
