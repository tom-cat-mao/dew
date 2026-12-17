import Foundation

/// A JSON-RPC id as ACP uses it (an integer or a string).
public enum JSONRPCID: Hashable, Sendable, Codable {
  case number(Int)
  case string(String)

  public init?(_ value: JSONValue) {
    if let int = value.int { self = .number(int) }
    else if let string = value.string { self = .string(string) }
    else { return nil }
  }

  public var jsonValue: JSONValue {
    switch self {
    case .number(let value): return .number(Double(value))
    case .string(let value): return .string(value)
    }
  }

  public var stringValue: String {
    switch self {
    case .number(let value): return String(value)
    case .string(let value): return value
    }
  }
}

public struct DshCapabilities: Sendable, Equatable {
  public var imagePromptSupported: Bool
  public var sessionClose: Bool
  public var sessionList: Bool
  public var sessionResume: Bool
}

public struct DshAcpProcessConfiguration: Sendable {
  public var transport: LocalAgentTransportConfiguration
  public var transportFactory: LocalAgentTransportFactory

  public init(transport: LocalAgentTransportConfiguration,
              transportFactory: @escaping LocalAgentTransportFactory = { JSONLineProcess(configuration: $0) }) {
    self.transport = transport
    self.transportFactory = transportFactory
  }
}

/// One shared `dsh --profile acp` process, hosting one ACP session per chat. Requests are correlated by JSON-RPC id;
/// session updates and permission requests are routed to the attached runtime.
public actor DshAcpProcess {
  private struct Pending {
    var continuation: CheckedContinuation<JSONValue, Error>
    var method: String
  }

  public let configuration: DshAcpProcessConfiguration
  private var transport: (any LocalAgentTransport)?
  private var inboundStream: AsyncStream<Data>?
  private var inboundContinuation: AsyncStream<Data>.Continuation?
  private var inboundTask: Task<Void, Never>?
  private var nextRequestID = 1
  private var pending: [Int: Pending] = [:]
  private var timers: [Int: Task<Void, Never>] = [:]
  private var sessions: [String: DshAcpRuntime] = [:]
  private var initialized = false
  private var intentionalStop = false
  private var starting = false
  private var startWaiters: [CheckedContinuation<Void, Error>] = []
  private var capabilities = DshCapabilities(imagePromptSupported: false, sessionClose: false, sessionList: false, sessionResume: false)
  private var lastExit: (Int32?, Int32?)?

  public init(configuration: DshAcpProcessConfiguration) {
    self.configuration = configuration
  }

  public var processID: pid_t {
    transport?.processID ?? 0
  }

  public var processStartedAt: TimeInterval {
    transport?.startedAt ?? 0
  }

  public var processSession: AgentSession? {
    guard let transport, transport.processID > 0 else { return nil }
    return AgentSession(pid: transport.processID, started: transport.startedAt)
  }

  public func start() async throws {
    if let transport, transport.processID > 0, initialized, !intentionalStop { return }
    if starting {
      try await withCheckedThrowingContinuation { startWaiters.append($0) }
      return
    }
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
    if let transport, transport.processID > 0, initialized, !intentionalStop { return }
    intentionalStop = false
    let newTransport = try configuration.transportFactory(configuration.transport)
    let continuation = prepareInbound()
    try newTransport.start(
      onLine: { data in continuation.yield(data) },
      onStderr: { _ in },
      onExit: { [weak self] code, signal in Task { await self?.handleExit(code: code, signal: signal) } })
    transport = newTransport
    do {
      let response = try await request("initialize", params: [
        "protocolVersion": .number(1),
        "clientCapabilities": .object([:]),
        "clientInfo": .object(["name": .string("Dew"), "version": .string("1")]),
      ], timeout: 15)
      let caps = response["agentCapabilities"]?.object ?? [:]
      let mcpCaps = caps["mcpCapabilities"]?.object ?? [:]
      let promptCaps = caps["promptCapabilities"]?.object ?? [:]
      let sessionCaps = caps["sessionCapabilities"]?.object ?? [:]
      capabilities = DshCapabilities(
        imagePromptSupported: promptCaps["image"]?.bool ?? false,
        sessionClose: sessionCaps["close"] != nil,
        sessionList: sessionCaps["list"] != nil,
        sessionResume: sessionCaps["resume"] != nil)
      _ = mcpCaps
      initialized = true
    } catch {
      await tearDown()
      throw error
    }
  }

  private func prepareInbound() -> AsyncStream<Data>.Continuation {
    inboundTask?.cancel()
    inboundTask = nil
    var captured: AsyncStream<Data>.Continuation!
    let stream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(4096)) { captured = $0 }
    inboundStream = stream
    inboundContinuation = captured
    inboundTask = Task { [weak self] in
      for await line in stream {
        guard let self else { return }
        await self.handleLine(line)
      }
    }
    return captured
  }

  public func currentCapabilities() -> DshCapabilities { capabilities }

  public func attach(sessionID: String, runtime: DshAcpRuntime) {
    sessions[sessionID] = runtime
  }

  public func detach(sessionID: String) {
    sessions.removeValue(forKey: sessionID)
  }

  public func sessionCount() -> Int { sessions.count }

  public func request(_ method: String, params: JSONValue, timeout: TimeInterval = 30) async throws -> JSONValue {
    guard let transport, transport.processID > 0 else { throw LocalAgentRuntimeError.notRunning }
    let id = nextRequestID
    nextRequestID += 1
    let object: JSONValue = [
      "jsonrpc": .string("2.0"),
      "id": .number(Double(id)),
      "method": .string(method),
      "params": params,
    ]
    return try await withCheckedThrowingContinuation { continuation in
      pending[id] = Pending(continuation: continuation, method: method)
      timers[id] = Task { [weak self] in
        try? await Task.sleep(for: .seconds(timeout))
        guard !Task.isCancelled else { return }
        await self?.timeout(id: id, method: method)
      }
      do {
        try transport.writeLine(object.encodedLine())
      } catch {
        let waiter = pending.removeValue(forKey: id)
        timers.removeValue(forKey: id)?.cancel()
        waiter?.continuation.resume(throwing: LocalAgentRuntimeError.requestFailed("Couldn't write to dsh: \(error.localizedDescription)"))
      }
    }
  }

  public func notify(_ method: String, params: JSONValue) {
    guard let transport, transport.processID > 0 else { return }
    let object: JSONValue = ["jsonrpc": .string("2.0"), "method": .string(method), "params": params]
    try? transport.writeLine(object.encodedLine())
  }

  public func respondToPermission(id: JSONRPCID, result: JSONValue) {
    guard let transport, transport.processID > 0 else { return }
    let object: JSONValue = ["jsonrpc": .string("2.0"), "id": id.jsonValue, "result": result]
    try? transport.writeLine(object.encodedLine())
  }

  public func respond(methodNotSupported id: JSONRPCID, method: String) {
    guard let transport, transport.processID > 0 else { return }
    let object: JSONValue = [
      "jsonrpc": .string("2.0"), "id": id.jsonValue,
      "error": .object(["code": .number(-32601), "message": .string("Method not found: \(method)")]),
    ]
    try? transport.writeLine(object.encodedLine())
  }

  public func closeSession(sessionID: String) async {
    guard initialized, transport != nil else { return }
    _ = try? await request("session/close", params: ["sessionId": .string(sessionID)], timeout: 5)
    detach(sessionID: sessionID)
  }

  public func stop() async {
    intentionalStop = true
    failPending(error: LocalAgentRuntimeError.notRunning)
    await tearDown()
    sessions.removeAll()
    initialized = false
  }

  private func tearDown() async {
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

  private func timeout(id: Int, method: String) {
    guard let waiter = pending.removeValue(forKey: id) else { return }
    timers.removeValue(forKey: id)?.cancel()
    let error: LocalAgentRuntimeError = method == "initialize"
      ? .handshakeTimedOut("dsh didn't answer initialize in time.")
      : .requestFailed("dsh didn't answer \(method) in time.")
    waiter.continuation.resume(throwing: error)
  }

  private func failPending(error: Error) {
    let all = pending
    pending.removeAll()
    for timer in timers.values { timer.cancel() }
    timers.removeAll()
    for waiter in all.values { waiter.continuation.resume(throwing: error) }
  }

  private func handleLine(_ data: Data) async {
    guard let json = JSONValue.decode(data), let object = json.object else { return }
    let method = object["method"]?.string
    if let method {
      let id = object["id"].flatMap(JSONRPCID.init)
      let params = object["params"] ?? .object([:])
      if method == "session/update" {
        let sessionID = params["sessionId"]?.string
        let update = params["update"] ?? .null
        if let sessionID, let runtime = sessions[sessionID] {
          await runtime.receiveUpdate(update)
        }
        return
      }
      if method == "session/request_permission" {
        let sessionID = params["sessionId"]?.string
        if let id, let sessionID, let runtime = sessions[sessionID] {
          await runtime.receivePermissionRequest(id: id, params: params)
        } else if let id {
          // Unknown session: cancel rather than approve anything.
          respondToPermission(id: id, result: ["outcome": .object(["outcome": .string("cancelled")])]) // lint: spelling-ok ACP wire value
        }
        return
      }
      if let id {
        respond(methodNotSupported: id, method: method)
      }
      return
    }
    guard let rawID = object["id"], let id = rawID.int else { return }
    guard let waiter = pending.removeValue(forKey: id) else { return }
    timers.removeValue(forKey: id)?.cancel()
    if let error = object["error"]?.object {
      let message = error["message"]?.string ?? "dsh request failed"
      waiter.continuation.resume(throwing: LocalAgentRuntimeError.requestFailed(message))
    } else {
      waiter.continuation.resume(returning: object["result"] ?? .null)
    }
  }

  private func handleExit(code: Int32?, signal: Int32?) {
    lastExit = (code, signal)
    guard !intentionalStop else {
      failPending(error: LocalAgentRuntimeError.notRunning)
      return
    }
    transport = nil
    initialized = false
    failPending(error: LocalAgentRuntimeError.processExited("dsh exited (code \(code.map(String.init) ?? "-"), signal \(signal.map(String.init) ?? "-"))."))
    let attached = sessions
    sessions.removeAll()
    for (_, runtime) in attached {
      Task { await runtime.handleProcessExit(code: code, signal: signal) }
    }
  }
}

/// One chat's ACP session on a shared `DshAcpProcess` (or its own process when created standalone). ACP has no token
/// streaming, one prompt in flight per session, no steer, and permission/approval requests must be answered by the app.
public actor DshAcpRuntime: LocalAgentRuntime {
  public nonisolated let kind: InAppAgentKind = .dsh
  public nonisolated let eventQueue: LocalAgentEventQueue

  private struct PendingApproval {
    var rpcID: JSONRPCID
    var options: [LocalApprovalOption]
  }

  private let configuration: LocalAgentRuntimeConfiguration
  private let process: DshAcpProcess
  private let ownsProcess: Bool
  private let promptTimeout: TimeInterval
  private let cancelTimeout: TimeInterval

  private var sessionRecord: LocalAgentSessionRecord
  private var sessionID: String?
  private var capabilities = DshCapabilities(imagePromptSupported: false, sessionClose: false, sessionList: false, sessionResume: false)
  private var configOptions: [LocalAgentConfigOption] = []
  private var activeTurnID: UUID?
  private var promptInFlight = false
  private var queuedPrompts: [(turnID: UUID, prompt: LocalAgentPrompt)] = []
  private var cancelTimer: Task<Void, Never>?
  private var pendingApprovals: [String: PendingApproval] = [:]
  private var tools: [String: LocalToolCall] = [:]
  private var toolNames: [String: String] = [:]
  private var state: LocalAgentRunState = .idle
  private var hasStarted = false
  private var starting = false
  private var startWaiters: [CheckedContinuation<Void, Error>] = []
  private var processStartedHandler: (@Sendable (AgentSession) async -> Void)?

  public init(configuration: LocalAgentRuntimeConfiguration,
              process: DshAcpProcess? = nil,
              eventQueue: LocalAgentEventQueue = LocalAgentEventQueue(),
              promptTimeout: TimeInterval = 600,
              cancelTimeout: TimeInterval = 10) {
    self.configuration = configuration
    self.eventQueue = eventQueue
    self.promptTimeout = promptTimeout
    self.cancelTimeout = cancelTimeout
    if let process {
      self.process = process
      self.ownsProcess = false
    } else {
      let config = Self.processConfiguration(for: configuration)
      self.process = DshAcpProcess(configuration: DshAcpProcessConfiguration(transport: config.transport,
                                                                            transportFactory: config.transportFactory))
      self.ownsProcess = true
    }
    self.sessionRecord = configuration.session ?? LocalAgentSessionRecord(
      agent: .dsh, cwd: configuration.cwd.path, model: configuration.model, thinking: configuration.thinking,
      permissionTier: configuration.permissionTier)
  }

  /// Builds the shared process's configuration from one run's resolved paths/environment. The dsh process never
  /// receives a per-run MCP token: each session mounts its own per-run HTTP server in `session/new` / `session/resume`.
  public static func processConfiguration(for configuration: LocalAgentRuntimeConfiguration,
                                         transportFactory: @escaping LocalAgentTransportFactory = { JSONLineProcess(configuration: $0) }) -> DshAcpProcessConfiguration {
    let baseEnv = LocalAgentEnvironment.base(login: configuration.loginEnvironment)
    let resolver = LocalAgentExecutableResolver(environment: baseEnv)
    let launch = resolver.resolveDsh(overridePath: configuration.dshExecutableOverride)
    let executable = launch?.executable ?? URL(fileURLWithPath: "/usr/bin/env")
    let dshHome = LocalAgentEnvironment.resolvedDshHome(login: configuration.loginEnvironment,
                                                        overridePath: configuration.dshHomeOverride, env: baseEnv)
    let overlayDirectory: URL
    if let data = configuration.dshDataDirectory {
      overlayDirectory = data.appendingPathComponent("overlays/\(Self.stableKey(for: configuration))", isDirectory: true)
    } else {
      overlayDirectory = configuration.workspace.stateDirectory
    }
    let overlay = (try? DshAcpOverlay.install(in: overlayDirectory,
                                              dshDataDirectory: configuration.dshDataDirectory,
                                              permissionTier: configuration.permissionTier,
                                              askBeforeTools: configuration.askBeforeTools,
                                              model: configuration.model, thinking: configuration.thinking,
                                              cwd: configuration.cwd))
      ?? overlayDirectory.appendingPathComponent(DshAcpOverlay.fileName)
    let userWebPatch = dshHome.appendingPathComponent("profiles/web/cordis.patch.yml")
    var args = launch?.argumentsPrefix ?? []
    args += ["--profile", "acp"]
    if FileManager.default.isReadableFile(atPath: userWebPatch.path) {
      args += ["--patch", userWebPatch.path]
    }
    args += ["--patch", overlay.path]
    var env = LocalAgentEnvironment.forRun(
      kind: .dsh, login: configuration.loginEnvironment, runID: configuration.runID,
      endpointURL: configuration.mcpEndpointURL, token: configuration.mcpToken,
      permissionTier: configuration.permissionTier, askBeforeTools: configuration.askBeforeTools, dshHome: dshHome,
      model: configuration.model, thinking: configuration.thinking)
    // The shared process serves several runs: no run's bearer token belongs in its environment.
    env.removeValue(forKey: "DEW_MCP_URL")
    env.removeValue(forKey: "DEW_MCP_TOKEN")
    env.removeValue(forKey: "DEW_RUN_ID")
    env["DSH_HOME"] = dshHome.path
    env["DSH_PERMISSION_MODE"] = configuration.permissionTier.dshPermissionMode
    env["DSH_APPROVAL"] = configuration.askBeforeTools ? "ask" : "never"
    let transport = LocalAgentTransportConfiguration(
      executable: executable, arguments: args, environment: env, currentDirectory: configuration.cwd, label: "dsh")
    return DshAcpProcessConfiguration(transport: transport, transportFactory: transportFactory)
  }

  /// Stable key for the process-wide overlay directory: every value pinned in the overlay is part of it.
  public static func stableKey(for configuration: LocalAgentRuntimeConfiguration) -> String {
    var hash: UInt64 = 14_695_981_039_346_656_037
    let parts = [
      configuration.permissionTier.rawValue,
      configuration.askBeforeTools ? "ask" : "never",
      configuration.model ?? "",
      configuration.thinking ?? "",
      configuration.cwd.standardizedFileURL.path,
      configuration.dshDataDirectory?.standardizedFileURL.path ?? "",
      configuration.dshExecutableOverride ?? "",
      configuration.dshHomeOverride ?? "",
    ].joined(separator: "|")
    for byte in parts.utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 1_099_511_628_211
    }
    return String(hash, radix: 16)
  }

  public func setProcessStartedHandler(_ handler: @escaping @Sendable (AgentSession) async -> Void) async {
    processStartedHandler = handler
  }

  public func start() async throws {
    if hasStarted, sessionID != nil, state != .suspended, state != .failed, state != .canceled { return }
    if starting {
      try await withCheckedThrowingContinuation { startWaiters.append($0) }
      return
    }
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
    if hasStarted, sessionID != nil, state != .suspended, state != .failed, state != .canceled { return }
    emit(.state(.starting))
    let baseEnv = LocalAgentEnvironment.base(login: configuration.loginEnvironment)
    let resolver = LocalAgentExecutableResolver(environment: baseEnv)
    if ownsProcess, resolver.resolveDsh(overridePath: configuration.dshExecutableOverride) == nil {
      emit(.state(.failed))
      throw LocalAgentRuntimeError.executableNotFound("dsh")
    }
    do {
      try await process.start()
      if let session = await process.processSession, let handler = processStartedHandler {
        await handler(session)
      }
      capabilities = await process.currentCapabilities()
      let mcpServer = mcpServerJSON()
      var resumed = false
      if let existing = sessionRecord.dshSessionID, !existing.isEmpty,
         sessionRecord.permissionTier == configuration.permissionTier,
         capabilities.sessionResume {
        var resumeResponse: JSONValue?
        do {
          resumeResponse = try await process.request("session/resume", params: [
            "sessionId": .string(existing),
            "cwd": .string(configuration.cwd.path),
            "mcpServers": .array([mcpServer]),
          ], timeout: 30)
        } catch {
          emit(.notice("Couldn't resume the dsh session; starting a new one."))
        }
        if let response = resumeResponse {
          sessionID = existing
          sessionRecord.cwd = configuration.cwd.path
          sessionRecord.permissionTier = configuration.permissionTier
          await process.attach(sessionID: existing, runtime: self)
          do {
            try await apply(response: response, resumed: true)
            resumed = true
          } catch {
            sessionID = nil
            sessionRecord.dshSessionID = nil
            await process.closeSession(sessionID: existing)
            throw error
          }
        }
      }
      if !resumed {
        let response = try await process.request("session/new", params: [
          "cwd": .string(configuration.cwd.path),
          "mcpServers": .array([mcpServer]),
        ], timeout: 30)
        guard let newID = response["sessionId"]?.string, !newID.isEmpty else {
          throw LocalAgentRuntimeError.invalidResponse("dsh session/new returned no sessionId")
        }
        sessionID = newID
        sessionRecord.dshSessionID = newID
        sessionRecord.cwd = configuration.cwd.path
        sessionRecord.permissionTier = configuration.permissionTier
        await process.attach(sessionID: newID, runtime: self)
        try await apply(response: response, resumed: false)
      }
      hasStarted = true
      state = .idle
      emit(.sessionChanged(sessionRecord))
      emit(.state(.idle))
    } catch {
      hasStarted = false
      await closeAndDetach()
      if let runtimeError = error as? LocalAgentRuntimeError {
        emit(.state(.failed))
        throw runtimeError
      }
      emit(.error(LocalAgentError("Couldn't start dsh: \(error.localizedDescription)", retryable: true)))
      emit(.state(.failed))
      throw LocalAgentRuntimeError.launchFailed("Couldn't start dsh: \(error.localizedDescription)")
    }
  }

  private func apply(response: JSONValue, resumed: Bool) async throws {
    let rawOptions = response["configOptions"]?.array ?? []
    configOptions = rawOptions.compactMap(Self.configOption)
    try await applyRequestedConfig()
    updateSessionFromConfigOptions()
    emit(.configOptionsChanged(configOptions))
    emit(.sessionChanged(sessionRecord))
  }

  private func applyRequestedConfig() async throws {
    guard let sessionID else { return }
    if let model = configuration.model, !model.isEmpty {
      guard let option = configOptions.first(where: { $0.id == "model" }) else {
        throw LocalAgentRuntimeError.unsupported("This dsh session doesn't expose a model setting to pin \(model).")
      }
      if option.currentValue != model {
        guard option.choices.isEmpty || option.choices.contains(where: { $0.value == model }) else {
          throw LocalAgentRuntimeError.unsupported("That dsh model isn't offered by this dsh session. Pick one from the model list.")
        }
        let response = try await process.request("session/set_config_option", params: [
          "sessionId": .string(sessionID), "configId": .string("model"), "value": .string(model),
        ], timeout: 15)
        configOptions = response["configOptions"]?.array?.compactMap(Self.configOption) ?? configOptions
      }
    }
    if let thinking = configuration.thinking, !thinking.isEmpty {
      guard let option = configOptions.first(where: { $0.id == "reasoning_effort" }) else {
        throw LocalAgentRuntimeError.unsupported("This dsh session doesn't expose a reasoning effort setting to pin \(thinking).")
      }
      if option.currentValue != thinking {
        guard option.choices.isEmpty || option.choices.contains(where: { $0.value == thinking }) else {
          throw LocalAgentRuntimeError.unsupported("That dsh reasoning effort isn't offered by this dsh session.")
        }
        let response = try await process.request("session/set_config_option", params: [
          "sessionId": .string(sessionID), "configId": .string("reasoning_effort"), "value": .string(thinking),
        ], timeout: 15)
        configOptions = response["configOptions"]?.array?.compactMap(Self.configOption) ?? configOptions
      }
    }
  }

  private func updateSessionFromConfigOptions() {
    if let model = configOptions.first(where: { $0.id == "model" })?.currentValue { sessionRecord.model = model }
    if let effort = configOptions.first(where: { $0.id == "reasoning_effort" })?.currentValue { sessionRecord.thinking = effort }
  }

  public func resume() async throws {
    hasStarted = false
    try await start()
  }

  public func suspend() async {
    cancelTimer?.cancel(); cancelTimer = nil
    if promptInFlight {
      await cancel()
      cancelTimer?.cancel(); cancelTimer = nil
      finishForcedCancelIfNeeded()
    }
    cancelQueuedPrompts()
    await closeAndDetach()
    if ownsProcess { await process.stop() }
    hasStarted = false
    state = .suspended
    emit(.state(.suspended))
  }

  public func stop() async {
    cancelTimer?.cancel(); cancelTimer = nil
    if promptInFlight {
      await cancel()
      cancelTimer?.cancel(); cancelTimer = nil
      finishForcedCancelIfNeeded()
    }
    cancelQueuedPrompts()
    await closeAndDetach()
    if ownsProcess { await process.stop() }
    hasStarted = false
    state = .idle
    emit(.state(.idle))
  }

  private func closeAndDetach() async {
    await resolvePendingApprovalsAsCanceledAsync()
    if let sessionID {
      await process.closeSession(sessionID: sessionID)
      self.sessionID = nil
    }
  }

  public func processSession() async -> AgentSession? {
    await process.processSession
  }

  public func currentSession() async -> LocalAgentSessionRecord? { sessionRecord }

  // MARK: Prompts

  public func send(_ prompt: LocalAgentPrompt, behavior: LocalAgentSendBehavior = .prompt) async throws {
    if sessionID == nil || state == .suspended || state == .failed || state == .canceled {
      try await start()
    }
    let turnID = prompt.turnID ?? UUID()
    if !prompt.images.isEmpty, !capabilities.imagePromptSupported {
      let error = LocalAgentRuntimeError.unsupported("The current dsh model doesn't accept images. Pick a model that supports images or send text only.")
      emit(.error(LocalAgentError(error.localizedDescription, retryable: false)))
      throw error
    }
    if promptInFlight {
      // ACP allows one prompt in flight per session; no steer. Queue and send after the current turn settles.
      queuedPrompts.append((turnID, prompt))
      emit(.notice("Queued for the next turn."))
      return
    }
    await performPrompt(turnID: turnID, prompt: prompt)
  }

  private func performPrompt(turnID: UUID, prompt: LocalAgentPrompt) async {
    guard let sessionID else {
      emit(.error(LocalAgentError("dsh session isn't ready.", retryable: true)))
      return
    }
    promptInFlight = true
    activeTurnID = turnID
    emit(.turnStarted(turnID: turnID))
    state = .running
    emit(.state(.running))
    var blocks: [JSONValue] = [["type": .string("text"), "text": .string(prompt.text)]]
    for image in prompt.images {
      blocks.append(["type": .string("image"), "data": .string(image.dataBase64 ?? ""), "mimeType": .string(image.mimeType)])
    }
    do {
      let response = try await process.request("session/prompt", params: [
        "sessionId": .string(sessionID),
        "prompt": .array(blocks),
      ], timeout: promptTimeout)
      guard activeTurnID == turnID else { return }
      promptInFlight = false
      activeTurnID = nil
      let stopReason = Self.stopReason(response["stopReason"]?.string)
      finishTurn(turnID: turnID, reason: stopReason, error: nil)
    } catch {
      guard activeTurnID == turnID else { return }
      promptInFlight = false
      activeTurnID = nil
      let message = error.localizedDescription
      emit(.error(LocalAgentError(message, retryable: true)))
      finishTurn(turnID: turnID, reason: .failed, error: message)
    }
    if !queuedPrompts.isEmpty {
      let next = queuedPrompts.removeFirst()
      Task { [weak self] in await self?.performPrompt(turnID: next.turnID, prompt: next.prompt) }
    }
  }

  public func cancel() async {
    guard promptInFlight, let turnID = activeTurnID, let sessionID else {
      cancelQueuedPrompts()
      return
    }
    if activeTurnID == turnID, state == .stopping { return }
    state = .stopping
    emit(.state(.stopping))
    cancelQueuedPrompts()
    await resolvePendingApprovalsAsCanceledAsync()
    await process.notify("session/cancel", params: ["sessionId": .string(sessionID)])
    cancelTimer?.cancel()
    let timeout = cancelTimeout
    cancelTimer = Task { [weak self] in
      try? await Task.sleep(for: .seconds(timeout))
      guard !Task.isCancelled else { return }
      await self?.cancelTimedOut(turnID: turnID)
    }
  }

  private func cancelTimedOut(turnID: UUID) {
    guard activeTurnID == turnID, promptInFlight else { return }
    promptInFlight = false
    activeTurnID = nil
    cancelQueuedPrompts()
    finishTurn(turnID: turnID, reason: .canceled, error: nil)
    // Backstop: the session may be stuck; close it (and an owned process) so a later send starts a fresh session.
    if let sessionID {
      self.sessionID = nil
      hasStarted = false
      let ownsProcess = self.ownsProcess
      Task { [process] in
        await process.closeSession(sessionID: sessionID)
        if ownsProcess { await process.stop() }
      }
    }
  }

  private func finishForcedCancelIfNeeded() {
    guard promptInFlight, let turnID = activeTurnID else { return }
    promptInFlight = false
    activeTurnID = nil
    finishTurn(turnID: turnID, reason: .canceled, error: nil)
  }

  private func cancelQueuedPrompts() {
    guard !queuedPrompts.isEmpty else { return }
    let queued = queuedPrompts
    queuedPrompts.removeAll()
    for item in queued {
      emit(.turnFinished(turnID: item.turnID, stopReason: .canceled, error: nil))
    }
  }

  public func respondToApproval(requestID: String, decision: LocalApprovalDecision) async {
    guard let approval = pendingApprovals.removeValue(forKey: requestID) else { return }
    let result: JSONValue
    if let option = Self.selectOption(for: decision, in: approval.options) {
      result = ["outcome": .object(["outcome": .string("selected"), "optionId": .string(option.id)])]
    } else {
      result = ["outcome": .object(["outcome": .string("cancelled")])] // lint: spelling-ok ACP wire value
    }
    await process.respondToPermission(id: approval.rpcID, result: result)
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

  // MARK: Incoming ACP

  public func receiveUpdate(_ update: JSONValue) {
    guard let object = update.object, let kind = object["sessionUpdate"]?.string else { return }
    switch kind {
    case "agent_message_chunk":
      if let text = Self.contentText(object["content"]) { emit(.textDelta(text)) }
    case "agent_thought_chunk":
      if let text = Self.contentText(object["content"]) { emit(.reasoningDelta(text)) }
    case "tool_call":
      guard let id = object["toolCallId"]?.string else { return }
      let name = object["title"]?.string ?? "tool"
      toolNames[id] = name
      let tool = LocalToolCall(toolCallID: id, name: name, input: object["rawInput"], status: .running)
      tools[id] = tool
      emit(.toolStarted(tool))
    case "tool_call_update":
      guard let id = object["toolCallId"]?.string else { return }
      var tool = tools[id] ?? LocalToolCall(toolCallID: id, name: toolNames[id] ?? "tool", status: .running)
      let status = object["status"]?.string
      let (preview, images) = Self.contentBlocks(object["content"])
      if preview != nil { tool.resultPreview = preview }
      if !images.isEmpty { tool.images = images }
      if status == "completed" {
        tool.status = tool.isError == true ? .failed : .completed
      } else if status == "failed" {
        tool.status = .failed
        tool.isError = true
      } else if status == "in_progress" {
        tool.status = .running
      }
      tools[id] = tool
      emit(tool.status == .completed || tool.status == .failed ? .toolFinished(tool) : .toolUpdated(tool))
    case "usage_update":
      let usage = LocalTokenUsage(contextUsed: object["used"]?.int, contextSize: object["size"]?.int)
      emit(.usage(usage))
    case "config_option_update":
      if let options = object["configOptions"]?.array {
        configOptions = options.compactMap(Self.configOption)
        updateSessionFromConfigOptions()
        emit(.configOptionsChanged(configOptions))
        emit(.sessionChanged(sessionRecord))
      }
    default:
      break
    }
  }

  public func receivePermissionRequest(id: JSONRPCID, params: JSONValue) {
    guard let object = params.object else { return }
    let toolCall = object["toolCall"]?.object
    let toolCallID = toolCall?["toolCallId"]?.string
    let knownTool = toolCallID.flatMap { tools[$0] }
    let toolName = knownTool?.name ?? toolNames[toolCallID ?? ""] ?? toolCall?["title"]?.string ?? "tool call"
    let rawInput = toolCall?["rawInput"] ?? knownTool?.input
    let rawOptions = object["options"]?.array ?? []
    var options: [LocalApprovalOption] = []
    for item in rawOptions {
      guard let option = item.object, let optionID = option["optionId"]?.string else { continue }
      let name = option["name"]?.string ?? optionID
      let rawKind = option["kind"]?.string ?? ""
      options.append(LocalApprovalOption(id: optionID, title: name,
                                         kind: Self.optionKind(rawKind: rawKind, optionID: optionID, title: name)))
    }
    if options.isEmpty {
      options = [LocalApprovalOption(id: "allow-once", title: "Allow once", kind: .allowOnce),
                 LocalApprovalOption(id: "reject-once", title: "Reject", kind: .reject)]
    }
    let requestID = "dsh:\(id.stringValue)"
    pendingApprovals[requestID] = PendingApproval(rpcID: id, options: options)
    if let toolCallID, var tool = tools[toolCallID] {
      tool.status = .awaitingApproval
      tools[toolCallID] = tool
      emit(.toolUpdated(tool))
    }
    let identity = LocalApprovalIdentity.make(toolName: toolName, input: rawInput)
    emit(.approvalRequested(LocalApprovalRequest(
      id: requestID, toolCallID: toolCallID, toolName: toolName, input: rawInput, actionIdentity: identity,
      title: "Allow \(toolName)?",
      message: "dsh wants to run \(toolName) with wider access.", options: options)))
    state = .waitingForApproval
    emit(.state(.waitingForApproval))
  }

  private static func optionKind(rawKind: String, optionID: String, title: String) -> LocalApprovalOption.Kind {
    let kind = rawKind.lowercased()
    if kind.contains("allow_always") || kind == "always" { return .allowAlways }
    if kind.contains("allow_session") || kind == "session" { return .allowSession }
    if kind.contains("allow_once") || kind == "allow" { return .allowOnce }
    if kind.contains("reject") || kind == "deny" { return .reject }
    let combined = (kind + " " + optionID + " " + title).lowercased()
    if combined.contains("always") { return .allowAlways }
    if combined.contains("session") || combined.contains("chat") { return .allowSession }
    if combined.contains("reject") || combined.contains("deny") || combined.contains("cancel") || combined.contains("don't") {
      return .reject
    }
    if combined.contains("allow") || combined.contains("approve") || combined.contains("accept") {
      return .allowOnce
    }
    return .other
  }

  public func handleProcessExit(code: Int32?, signal: Int32?) {
    cancelTimer?.cancel(); cancelTimer = nil
    cancelQueuedPrompts()
    sessionID = nil
    hasStarted = false
    resolvePendingApprovalsAsCanceled()
    if promptInFlight, let turnID = activeTurnID {
      promptInFlight = false
      activeTurnID = nil
      let message = "dsh exited before finishing the turn."
      finishTurn(turnID: turnID, reason: .failed, error: message)
    }
    state = .failed
    emit(.processExited(exitCode: code, signal: signal))
    emit(.state(.failed))
  }

  // MARK: Helpers

  private func mcpServerJSON() -> JSONValue {
    [
      "type": .string("http"),
      "name": .string("dew"),
      "url": .string(configuration.mcpEndpointURL.absoluteString),
      "headers": .array([
        ["name": .string("Authorization"), "value": .string("Bearer \(configuration.mcpToken)")],
        ["name": .string("X-Dew-Run"), "value": .string(configuration.runID.uuidString)],
      ]),
    ]
  }

  private func finishTurn(turnID: UUID, reason: LocalTurnStopReason, error: String?) {
    cancelTimer?.cancel(); cancelTimer = nil
    emit(.turnFinished(turnID: turnID, stopReason: reason, error: error))
    state = .idle
    emit(.state(.idle))
  }

  private func resolvePendingApprovalsAsCanceled() {
    let approvals = pendingApprovals
    pendingApprovals.removeAll()
    for (requestID, approval) in approvals {
      let result: JSONValue = ["outcome": .object(["outcome": .string("cancelled")])] // lint: spelling-ok ACP wire value
      Task { [process] in await process.respondToPermission(id: approval.rpcID, result: result) }
      emit(.approvalResolved(requestID: requestID, decision: .cancel))
    }
  }

  private func resolvePendingApprovalsAsCanceledAsync() async {
    let approvals = pendingApprovals
    pendingApprovals.removeAll()
    for (requestID, approval) in approvals {
      let result: JSONValue = ["outcome": .object(["outcome": .string("cancelled")])] // lint: spelling-ok ACP wire value
      await process.respondToPermission(id: approval.rpcID, result: result)
      emit(.approvalResolved(requestID: requestID, decision: .cancel))
    }
  }

  private func updateStateAfterApprovals() {
    guard promptInFlight else {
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

  private static func stopReason(_ raw: String?) -> LocalTurnStopReason {
    switch raw {
    case "end_turn": return .completed
    case "max_tokens": return .maxTokens
    case "cancelled": return .canceled // lint: spelling-ok ACP wire value
    case "refusal": return .refusal
    default: return raw == nil ? .completed : .failed
    }
  }

  private static func configOption(_ value: JSONValue) -> LocalAgentConfigOption? {
    guard let object = value.object, let id = object["id"]?.string else { return nil }
    var choices: [LocalAgentConfigChoice] = []
    func collect(_ items: [JSONValue], group: String?) {
      for item in items {
        if let nested = item["options"]?.array {
          let groupName = item["group"]?.string ?? item["name"]?.string ?? group
          collect(nested, group: groupName)
        } else if let choiceValue = item["value"]?.string {
          choices.append(LocalAgentConfigChoice(value: choiceValue,
                                                name: item["name"]?.string ?? choiceValue,
                                                group: item["group"]?.string ?? group))
        }
      }
    }
    if let raw = object["options"]?.array { collect(raw, group: nil) }
    return LocalAgentConfigOption(id: id, name: object["name"]?.string, category: object["category"]?.string,
                                  type: object["type"]?.string, currentValue: object["currentValue"]?.string,
                                  choices: choices)
  }

  private static func contentText(_ content: JSONValue?) -> String? {
    guard let object = content?.object else { return content?.string }
    if object["type"]?.string == "text" { return object["text"]?.string }
    return object["text"]?.string
  }

  private static func contentBlocks(_ content: JSONValue?) -> (String?, [LocalAgentImage]) {
    guard let array = content?.array else {
      if let text = contentText(content) { return (text, []) }
      return (nil, [])
    }
    var parts: [String] = []
    var images: [LocalAgentImage] = []
    for item in array {
      guard let object = item.object else { continue }
      let inner = object["content"]?.object ?? object
      if inner["type"]?.string == "text", let text = inner["text"]?.string {
        parts.append(text)
      } else if inner["type"]?.string == "image", let data = inner["data"]?.string {
        images.append(LocalAgentImage(mimeType: inner["mimeType"]?.string ?? "image/png", dataBase64: data))
      }
    }
    let text = parts.joined(separator: "\n")
    let clipped: String?
    if text.isEmpty { clipped = nil }
    else if text.count > LocalChatTranscript.maxToolPreviewCharacters {
      clipped = String(text.prefix(LocalChatTranscript.maxToolPreviewCharacters)) + "\n[trimmed]"
    } else { clipped = text }
    return (clipped, images)
  }

  private func emit(_ event: LocalAgentEvent) {
    eventQueue.push(event)
  }
}
