import AppKit
import DewCore
import Foundation

enum LocalAgentServiceError: LocalizedError {
  case disabled
  case missingThread
  case notLocalThread
  case noWindow
  case noProcess
  case transcriptUnreadable

  var errorDescription: String? {
    switch self {
    case .disabled: return "Local agents are off in Settings › Advanced › Local agents."
    case .missingThread: return "That chat isn't here any more."
    case .notLocalThread: return "That chat isn't a local agent chat."
    case .noWindow: return "Dew isn't ready for a chat yet."
    case .noProcess: return "The local agent didn't start."
    case .transcriptUnreadable: return "This chat's saved transcript couldn't be read or backed up safely."
    }
  }
}

/// App-side host for local agents: one chat run per local `AgentThread`, its loopback MCP endpoint, runtime, transcript,
/// permissions/Stop/presence wiring and lifecycle cleanup. The UI talks to this service and the shared event/transcript
/// models; it never touches pi/dsh transports directly.
@MainActor
final class LocalAgentService {
  typealias EventHandler = @MainActor (_ threadID: UUID, _ event: LocalAgentEvent) -> Void

  @MainActor
  final class ActiveRun {
    let threadID: UUID
    var run: InAppAgentRun
    var process: AgentSession?
    var endpoint: InAppMCPEndpoint?
    var runtime: (any DewCore.LocalAgentRuntime)?
    var workspace: LocalAgentRunWorkspace?
    var transcript: LocalChatTranscript
    var state: LocalAgentRunState = .idle
    var configOptions: [LocalAgentConfigOption] = []
    var pendingApprovals: [LocalApprovalRequest] = []
    var pendingRequestIDs: [String: UUID] = [:]
    var currentTurnID: UUID?
    var notice: String?
    var dshProcessKey: String?
    var eventTask: Task<Void, Never>?
    var flushTask: Task<Void, Never>?
    var idleTask: Task<Void, Never>?
    var lastFlush = Date.distantPast
    var stopping = false
    var processKey: String?
    let queue: LocalAgentEventQueue

    init(threadID: UUID, run: InAppAgentRun, transcript: LocalChatTranscript, queue: LocalAgentEventQueue) {
      self.threadID = threadID
      self.run = run
      self.transcript = transcript
      self.queue = queue
    }

    var pendingApproval: LocalApprovalRequest? { pendingApprovals.first }

    var snapshot: LocalAgentRunSnapshot {
      LocalAgentRunSnapshot(run: run, state: state, session: run.session, transcript: transcript,
                            pendingApproval: pendingApproval, configOptions: configOptions, notice: notice)
    }
  }

  let commands: DewCommands
  let permissions: AgentPermissions
  let preferences: LocalAgentPreferences
  let dataDirectory: URL
  let backupDirectory: URL
  let piSessionDirectory: URL
  let dshDataDirectory: URL
  let workspaceRoot: URL
  let permissionsKey = "localAgents"
  let mcpBridge: LocalAgentMCPBridge

  private var runs: [UUID: ActiveRun] = [:]
  private var runKeys: [String: UUID] = [:]
  private var dshProcesses: [String: DshAcpProcess] = [:]
  private var knownSessionFiles: [UUID: String] = [:]
  private var loginEnvironment: [String: String]?
  private var didRecover = false

  /// UI integration hook: every normalized event after it has been applied to the transcript and thread row.
  var onEvent: EventHandler?

  init(commands: DewCommands, permissions: AgentPermissions, dataDirectory: URL, defaults: UserDefaults) {
    self.commands = commands
    self.permissions = permissions
    self.dataDirectory = dataDirectory
    self.preferences = LocalAgentPreferences(defaults: defaults)
    self.backupDirectory = dataDirectory.appendingPathComponent("AgentTranscripts/Backups", isDirectory: true)
    self.piSessionDirectory = dataDirectory.appendingPathComponent("AgentSessions/pi", isDirectory: true)
    self.dshDataDirectory = dataDirectory.appendingPathComponent("AgentSessions/dsh", isDirectory: true)
    self.workspaceRoot = dataDirectory.appendingPathComponent("AgentWorkspaces", isDirectory: true)
    self.mcpBridge = LocalAgentMCPBridge(service: nil)
    self.mcpBridge.service = self

    AgentPresence.shared.stopObservers[permissionsKey] = { [weak self] key in
      self?.presenceStopped(key)
    }
    if let library = commands.delegate?.appState?.library {
      library.agentThreadsLeftObservers[permissionsKey] = { [weak self] ids in
        self?.threadsLeft(ids)
      }
      library.agentThreadIsLiveObservers[permissionsKey] = { [weak self] id in
        self?.isThreadLive(id) ?? false
      }
    }
    if let actions = commands.delegate?.appState?.actions {
      actions.agentThreadsStoppingObservers[permissionsKey] = { [weak self] ids in
        self?.threadsStopping(ids)
      }
      actions.agentThreadIsLiveObservers[permissionsKey] = { [weak self] id in
        self?.isThreadLive(id) ?? false
      }
    }
  }

  // MARK: Public API for the chat UI

  var isEnabled: Bool { preferences.isEnabled }

  func defaultWorkingDirectory(for agent: InAppAgentKind) -> URL {
    workingDirectory(for: agent)
  }

  /// Updates persisted per-thread configuration (agent/cwd/fileAccess/model/thinking) before or between runs.
  func configureThread(_ threadID: UUID, agent: InAppAgentKind? = nil, cwd: String? = nil,
                       fileAccess: LocalAgentPermissionTier? = nil, model: String? = nil,
                       modelSpecified: Bool = false, thinking: String? = nil, thinkingSpecified: Bool = false) {
    guard let library = library, let thread = library.agentThread(threadID), thread.kind == .local else { return }
    if let active = runs[threadID] {
      if let agent { active.transcript.meta.agent = agent }
      if let cwd { active.transcript.meta.cwd = cwd }
      if let fileAccess { active.transcript.meta.fileAccess = fileAccess }
      if modelSpecified { active.transcript.meta.model = model }
      if thinkingSpecified { active.transcript.meta.thinking = thinking }
      flush(active, immediate: false)
      return
    }
    let loaded = LocalAgentTranscriptStore.load(thread: thread, backupDirectory: backupDirectory)
    var transcript: LocalChatTranscript
    if let existing = loaded.transcript {
      transcript = existing
    } else {
      if let raw = thread.transcript, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, loaded.backupURL == nil {
        return
      }
      let resolvedAgent = agent ?? InAppAgentKind(rawValue: thread.agentName.lowercased()) ?? preferences.defaultAgent
      transcript = LocalChatTranscript(meta: .init(agent: resolvedAgent,
                                                   cwd: cwd ?? workingDirectory(for: resolvedAgent).path,
                                                   fileAccess: fileAccess ?? preferences.fileAccess))
    }
    if let agent { transcript.meta.agent = agent }
    if let cwd { transcript.meta.cwd = cwd }
    if let fileAccess { transcript.meta.fileAccess = fileAccess }
    if modelSpecified { transcript.meta.model = model }
    if thinkingSpecified { transcript.meta.thinking = thinking }
    _ = LocalAgentTranscriptStore.save(&transcript, threadID: threadID, library: library, touchActivity: false)
  }

  /// Creates a local chat thread in the Agents hub (no UI is built here; the coordinator's hub rows/pages render it).
  @discardableResult
  func createThread(agent: InAppAgentKind, title: String? = nil, surface: AgentThread.Surface = .hub,
                    in app: AppState? = nil) -> AgentThread? {
    guard let app = app ?? commands.delegate?.appState else { return nil }
    let workspace = app.library.currentWorkspace
    let thread = AgentThread(kind: .local, agentName: agent.displayName, title: title,
                             sourceWorkspaceID: workspace?.id, sourceProfileID: workspace?.profileID,
                             surface: surface, sourceIsPrivate: workspace?.isPrivate)
    if app.actions.openAgentThread(thread) != nil {
      return app.library.agentThread(thread.id) ?? thread
    }
    app.library.addAgentThread(thread)
    return thread
  }

  /// Sends a person's prompt, lazily starting/resuming the runtime and its per-run MCP endpoint. Returns the turn id.
  @discardableResult
  func send(threadID: UUID, text: String, attachments: [LocalChatTranscript.Attachment] = [],
            page: LocalChatTranscript.Page? = nil, images: [LocalAgentImage] = [],
            behavior: LocalAgentSendBehavior = .prompt) async throws -> UUID {
    guard preferences.isEnabled else { throw LocalAgentServiceError.disabled }
    guard let library = library, let thread = library.agentThread(threadID) else { throw LocalAgentServiceError.missingThread }
    guard thread.kind == .local else { throw LocalAgentServiceError.notLocalThread }
    guard thread.archivedAt == nil else { throw LocalAgentServiceError.missingThread }
    let active = try await prepareActiveRun(thread: thread)
    guard let runtime = active.runtime else { throw LocalAgentServiceError.noProcess }
    if let key = active.processKey { AgentPresence.shared.resume(AgentCallerKey.agent(key)) }
    let question = LocalChatTranscript.Question(text: text, attachments: attachments, page: page, createdAt: Date())
    let turnID = UUID()
    active.transcript.beginTurn(id: turnID, question: question)
    active.currentTurnID = turnID
    active.state = .running
    active.idleTask?.cancel(); active.idleTask = nil
    flush(active, immediate: true)
    let prompt = LocalAgentPrompt(text: text, images: images, turnID: turnID)
    Task { @MainActor [weak self] in
      do {
        try await runtime.send(prompt, behavior: behavior)
      } catch {
        self?.promptFailed(error, threadID: threadID, turnID: turnID)
      }
    }
    return turnID
  }

  /// Answers a tool/permission approval request emitted by the runtime.
  func respondToApproval(threadID: UUID, requestID: String, decision: LocalApprovalDecision) async {
    guard let active = runs[threadID], let runtime = active.runtime else { return }
    await runtime.respondToApproval(requestID: requestID, decision: decision)
  }

  /// Interrupts the current turn without ending the chat run (Stop button).
  func cancel(threadID: UUID) async {
    guard let active = runs[threadID], let runtime = active.runtime else { return }
    if let key = active.processKey { AgentPresence.shared.stop(AgentCallerKey.agent(key)) }
    permissions.threadsEnded([threadID])
    await runtime.cancel()
  }

  /// Resumes a suspended chat (loads its persisted session handle) without sending a prompt.
  func resume(threadID: UUID) async throws {
    guard preferences.isEnabled else { throw LocalAgentServiceError.disabled }
    guard let library = library, let thread = library.agentThread(threadID) else { throw LocalAgentServiceError.missingThread }
    guard thread.kind == .local else { throw LocalAgentServiceError.notLocalThread }
    let active = try await prepareActiveRun(thread: thread)
    if let key = active.processKey { AgentPresence.shared.resume(AgentCallerKey.agent(key)) }
  }

  /// Suspends a chat idle: closes its endpoint/process while keeping its transcript and session handle. The next send
  /// resumes the runtime context.
  func suspend(threadID: UUID) async {
    await closeRun(threadID: threadID, suspend: true, delete: false)
  }

  /// Ends a chat run now; `delete` also removes Dew's own pi session file for the chat.
  func stop(threadID: UUID, delete: Bool = false) async {
    await closeRun(threadID: threadID, suspend: false, delete: delete)
  }

  /// All local threads that existed at launch are settled idle (a relaunch never resumes an in-flight run), and any
  /// unreadable/newer transcript is backed up before the chat can replace it.
  func recoverInterruptedThreads() {
    guard !didRecover, let library = library else { return }
    didRecover = true
    for thread in library.agentThreads where thread.kind == .local {
      switch LocalChatTranscript.decodeResult(thread.transcript) {
      case .decoded(var transcript):
        if transcript.markInterrupted() {
          _ = LocalAgentTranscriptStore.save(&transcript, threadID: thread.id, library: library, state: .idle,
                                             runID: nil, pendingRequest: nil, touchActivity: false)
        }
      case .unknownVersion(let raw, _), .corrupt(let raw, _):
        _ = LocalAgentTranscriptStore.backup(raw, threadID: thread.id, directory: backupDirectory)
      case .empty:
        break
      }
      if thread.state != .idle || thread.runID != nil || thread.pendingRequest != nil {
        library.updateAgentThread(thread.id) {
          $0.state = .idle
          $0.runID = nil
          $0.pendingRequest = nil
        }
      }
    }
  }

  func isThreadLive(_ id: UUID) -> Bool { runs[id] != nil }

  func snapshot(for threadID: UUID) -> LocalAgentRunSnapshot? {
    if let active = runs[threadID] { return active.snapshot }
    guard let thread = library?.agentThread(threadID), let transcript = LocalAgentTranscriptStore.load(
      thread: thread, backupDirectory: backupDirectory).transcript else { return nil }
    let agent = transcript.meta.agent
    let run = InAppAgentRun(runID: thread.id, chatID: thread.id, title: thread.title ?? "", agent: agent,
                            workspaceID: thread.sourceWorkspaceID, threadID: thread.id, session: transcript.meta.session)
    return LocalAgentRunSnapshot(run: run, state: .idle, session: transcript.meta.session, transcript: transcript)
  }

  func transcript(for threadID: UUID) -> LocalChatTranscript? {
    if let active = runs[threadID] { return active.transcript }
    guard let thread = library?.agentThread(threadID) else { return nil }
    return LocalAgentTranscriptStore.load(thread: thread, backupDirectory: backupDirectory).transcript
  }

  // MARK: In-app MCP requests

  /// Called on the main actor by `LocalAgentMCPBridge` for one MCP `tools/call`.
  func handleMCPRequest(_ request: DewRequest, runID: UUID, stream: @escaping @Sendable (String) -> Void,
                        notice: @escaping @Sendable (String) -> Void) async -> DewResponse {
    guard let active = runs[runID], let process = active.process else {
      return DewResponse(exitCode: 10, stderr: "dew: the local chat isn't running any more")
    }
    let threadPages = makeThreadPages(for: active.run)
    return await commands.handleInApp(request, run: active.run, process: process, threadPages: threadPages,
                                      stream: stream, notice: notice)
  }

  // MARK: Preparing a run

  private var library: BrowserLibrary? { commands.delegate?.appState?.library }

  private var app: AppState? { commands.delegate?.appState }

  private func prepareActiveRun(thread inputThread: AgentThread) async throws -> ActiveRun {
    if let active = runs[inputThread.id], active.runtime != nil, active.endpoint != nil,
       active.state != .suspended, active.state != .failed, active.state != .canceled, !active.stopping {
      return active
    }
    var thread = inputThread
    if runs[thread.id] != nil {
      await closeRun(threadID: thread.id, suspend: false, delete: false)
      guard let fresh = library?.agentThread(thread.id) else { throw LocalAgentServiceError.missingThread }
      thread = fresh
    }
    let loaded = LocalAgentTranscriptStore.load(thread: thread, backupDirectory: backupDirectory)
    var transcript: LocalChatTranscript
    if let existing = loaded.transcript {
      transcript = existing
    } else {
      if let raw = thread.transcript, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, loaded.backupURL == nil {
        // Never overwrite an unreadable/newer transcript when it couldn't be backed up safely.
        throw LocalAgentServiceError.transcriptUnreadable
      }
      let agent = InAppAgentKind(rawValue: thread.agentName.lowercased()) ?? preferences.defaultAgent
      transcript = LocalChatTranscript(meta: .init(agent: agent, cwd: workingDirectory(for: agent).path,
                                                   fileAccess: preferences.fileAccess))
    }
    let agent = transcript.meta.agent
    guard agent == .pi || agent == .dsh else { throw LocalAgentServiceError.notLocalThread }
    let session = transcript.meta.session
    let cwd: URL
    if let saved = session?.cwd ?? transcript.meta.cwd, !saved.isEmpty {
      cwd = URL(fileURLWithPath: saved).standardizedFileURL
      try? FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } else {
      cwd = workingDirectory(for: agent)
    }
    let run = InAppAgentRun(runID: thread.id, chatID: thread.id, title: thread.title ?? "",
                            agent: agent, workspaceID: thread.sourceWorkspaceID, threadID: thread.id, session: session)
    let endpointBackend = mcpBridge.backend(runID: thread.id, cwd: cwd)
    let endpoint: InAppMCPEndpoint
    do {
      endpoint = try InAppMCPEndpoint(runID: thread.id, backend: endpointBackend)
    } catch {
      throw LocalAgentRuntimeError.launchFailed("Couldn't start the browser-tool bridge: \(error.localizedDescription)")
    }
    let workspace: LocalAgentRunWorkspace
    do {
      workspace = try LocalAgentRunWorkspace.prepare(runID: thread.id, piSessionRoot: agent == .pi ? piSessionDirectory : nil)
    } catch {
      endpoint.close()
      throw error
    }
    let env = await loginEnvironmentValue()
    let model = transcript.meta.model ?? session?.model ?? preferences.model(for: agent)
    let thinking = transcript.meta.thinking ?? session?.thinking ?? preferences.thinking
    let permissionTier = transcript.meta.fileAccess ?? session?.permissionTier ?? preferences.fileAccess
    let configuration = LocalAgentRuntimeConfiguration(
      agent: agent, runID: thread.id, cwd: cwd, model: model, thinking: thinking,
      permissionTier: permissionTier,
      piConfigMode: preferences.piConfigMode, askBeforeTools: preferences.askBeforeTools,
      trustProject: false, workspace: workspace, loginEnvironment: env,
      piExecutableOverride: preferences.piExecutablePath, dshExecutableOverride: preferences.dshExecutablePath,
      dshHomeOverride: preferences.dshHomePath, dshDataDirectory: agent == .dsh ? dshDataDirectory : nil,
      session: session, mcpEndpointURL: endpoint.url, mcpToken: endpoint.token)
    let queue = LocalAgentEventQueue(capacity: 512)
    var dshProcessKey: String?
    let runtime: any DewCore.LocalAgentRuntime
    switch agent {
    case .pi:
      runtime = PiRpcRuntime(configuration: configuration, eventQueue: queue)
    case .dsh:
      do {
        let (process, key) = try await dshProcess(for: configuration)
        dshProcessKey = key
        runtime = DshAcpRuntime(configuration: configuration, process: process, eventQueue: queue)
      } catch {
        endpoint.close()
        workspace.cleanup()
        throw error
      }
    }
    let active = ActiveRun(threadID: thread.id, run: run, transcript: transcript, queue: queue)
    active.endpoint = endpoint
    active.workspace = workspace
    active.runtime = runtime
    active.dshProcessKey = dshProcessKey
    active.state = .starting
    if let notice = loaded.problem { active.notice = notice }
    runs[thread.id] = active
    active.eventTask = Task { @MainActor [weak self] in
      while let event = await queue.next() {
        guard let self else { return }
        self.receive(event, threadID: thread.id)
      }
    }
    let endpointForProcess = endpoint
    await runtime.setProcessStartedHandler { [weak active] session in
      endpointForProcess.activate(process: session)
      await MainActor.run { active?.process = session }
    }
    do {
      try await runtime.start()
      guard let process = await runtime.processSession() else {
        throw LocalAgentServiceError.noProcess
      }
      active.process = process
      let identity = run.identity(session: process, title: run.title)
      let processKey = DewCaller.processKey(identity)
      active.processKey = processKey
      runKeys[processKey] = thread.id
      endpoint.activate(process: process)
      if let current = await runtime.currentSession() {
        active.run.session = current
        active.transcript.meta.session = current
        active.transcript.meta.sessionId = current.identifier
        active.transcript.meta.model = current.model ?? active.transcript.meta.model
        active.transcript.meta.thinking = current.thinking ?? active.transcript.meta.thinking
        active.transcript.meta.cwd = current.cwd
        active.transcript.meta.fileAccess = current.permissionTier ?? active.transcript.meta.fileAccess
      }
      flush(active, immediate: true)
      return active
    } catch {
      endpoint.close()
      active.endpoint = nil
      active.eventTask?.cancel()
      active.eventTask = nil
      await closeRun(threadID: thread.id, suspend: false, delete: false)
      throw error
    }
  }

  private func loginEnvironmentValue() async -> [String: String]? {
    if let loginEnvironment { return loginEnvironment }
    let value = await Task.detached(priority: .userInitiated) { LoginEnvironment.read() }.value
    loginEnvironment = value
    return value
  }

  private func workingDirectory(for agent: InAppAgentKind) -> URL {
    let fm = FileManager.default
    let url: URL
    if let path = preferences.workingFolderPath, !path.isEmpty {
      url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    } else {
      url = workspaceRoot
    }
    try? fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return url
  }

  private func dshProcess(for configuration: LocalAgentRuntimeConfiguration) async throws -> (DshAcpProcess, String) {
    let baseEnv = LocalAgentEnvironment.base(login: configuration.loginEnvironment)
    let resolver = LocalAgentExecutableResolver(environment: baseEnv)
    guard resolver.resolveDsh(overridePath: configuration.dshExecutableOverride) != nil else {
      throw LocalAgentRuntimeError.executableNotFound("dsh")
    }
    let dshHome = LocalAgentEnvironment.resolvedDshHome(login: configuration.loginEnvironment,
                                                        overridePath: configuration.dshHomeOverride, env: baseEnv)
    let key = [
      configuration.permissionTier.rawValue,
      dshHome.path,
      configuration.dshDataDirectory?.path ?? "",
      configuration.dshExecutableOverride ?? "",
      configuration.dshHomeOverride ?? "",
    ].joined(separator: "|")
    if let existing = dshProcesses[key] {
      let pid = await existing.processID
      if pid > 0 { return (existing, key) }
    }
    let processConfig = DshAcpRuntime.processConfiguration(for: configuration)
    let process = DshAcpProcess(configuration: processConfig)
    dshProcesses[key] = process
    return (process, key)
  }

  // MARK: Events and persistence

  private func receive(_ event: LocalAgentEvent, threadID: UUID) {
    guard let active = runs[threadID] else { return }
    var immediate = true
    switch event {
    case .state(let state):
      if state == .idle, active.currentTurnID != nil {
        // A queued/follow-up turn is about to start; keep the thread working until its own turnFinished.
        active.state = .running
      } else {
        active.state = state
        if state == .idle, active.currentTurnID == nil { scheduleIdle(active) }
      }
    case .turnStarted(let turnID):
      active.currentTurnID = turnID
      active.state = .running
      active.transcript.apply(event)
    case .textDelta, .reasoningDelta:
      active.transcript.apply(event)
      immediate = false
    case .toolStarted, .toolUpdated, .toolFinished, .usage:
      active.transcript.apply(event)
      immediate = !(event.isToolUpdate)
    case .approvalRequested(let request):
      active.transcript.applyApprovalRequest(request)
      if !active.pendingApprovals.contains(where: { $0.id == request.id }) {
        active.pendingApprovals.append(request)
        active.pendingRequestIDs[request.id] = UUID()
      }
      active.state = .waitingForApproval
    case .approvalResolved(let requestID, let decision):
      active.transcript.applyApprovalResolution(requestID: requestID, decision: decision)
      active.pendingApprovals.removeAll { $0.id == requestID }
      active.pendingRequestIDs.removeValue(forKey: requestID)
      if active.state == .waitingForApproval {
        active.state = active.pendingApprovals.isEmpty ? .running : .waitingForApproval
      }
    case .error(let error):
      active.transcript.apply(.error(error))
    case .notice(let text):
      active.notice = text
      immediate = false
    case .turnFinished(let turnID, _, _):
      active.transcript.apply(event)
      let matchesCurrent = turnID == nil || active.currentTurnID == nil || active.currentTurnID == turnID
      if matchesCurrent {
        active.currentTurnID = nil
        active.state = .idle
        active.pendingApprovals.removeAll()
        active.pendingRequestIDs.removeAll()
        scheduleIdle(active)
      }
      immediate = true
    case .sessionChanged(let session):
      active.run.session = session
      active.transcript.apply(event)
      if let id = session.identifier {
        active.transcript.meta.sessionId = id
        knownSessionFiles[threadID] = id
      }
    case .configOptionsChanged(let options):
      active.configOptions = options
      active.transcript.apply(event)
      immediate = false
    case .processExited:
      active.transcript.apply(event)
      active.state = .failed
      active.endpoint?.close()
      active.endpoint = nil
      active.pendingApprovals.removeAll()
      active.pendingRequestIDs.removeAll()
      active.queue.close()
    }
    if immediate { flush(active, immediate: true) }
    else { scheduleFlush(active) }
    onEvent?(threadID, event)
  }

  private func promptFailed(_ error: Error, threadID: UUID, turnID: UUID) {
    guard let active = runs[threadID], active.currentTurnID == turnID else { return }
    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    let event = LocalAgentEvent.error(LocalAgentError(message, retryable: true))
    receive(event, threadID: threadID)
    receive(.turnFinished(turnID: turnID, stopReason: .failed, error: message), threadID: threadID)
  }

  private func flush(_ active: ActiveRun, immediate: Bool) {
    active.flushTask?.cancel(); active.flushTask = nil
    active.lastFlush = Date()
    guard let library = library else { return }
    let pending: AgentThread.PendingRequest? = active.pendingApproval.flatMap { request in
      active.pendingRequestIDs[request.id].map { AgentThread.PendingRequest(id: $0, runID: active.run.runID, title: request.title) }
    }
    var transcript = active.transcript
    _ = LocalAgentTranscriptStore.save(&transcript, threadID: active.threadID, library: library,
                                       state: active.state,
                                       runID: active.currentTurnID != nil ? active.run.runID : nil,
                                       pendingRequest: pending, touchActivity: immediate || active.currentTurnID == nil)
    active.transcript = transcript
    _ = immediate
  }

  private func scheduleFlush(_ active: ActiveRun) {
    guard active.flushTask == nil else { return }
    let threadID = active.threadID
    active.flushTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(1.5))
      guard !Task.isCancelled, let self, let active = self.runs[threadID] else { return }
      active.flushTask = nil
      self.flush(active, immediate: false)
    }
  }

  private func scheduleIdle(_ active: ActiveRun) {
    guard !active.stopping else { return }
    active.idleTask?.cancel()
    let timeout = preferences.idleTimeout
    let threadID = active.threadID
    active.idleTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(timeout))
      guard !Task.isCancelled, let self, let current = self.runs[threadID],
            current.currentTurnID == nil, current.state == .idle || current.state == .suspended else { return }
      await self.suspend(threadID: threadID)
    }
  }

  private func closeRun(threadID: UUID, suspend: Bool, delete: Bool) async {
    guard let active = runs[threadID] else {
      if delete, let thread = library?.agentThread(threadID), thread.kind == .local {
        LocalAgentRunWorkspace.removePiSessionFile(thread.sessionID, sessionRoot: piSessionDirectory)
        LocalAgentRunWorkspace.removeDshSessionData(thread.sessionID, dataDirectory: dshDataDirectory)
      }
      return
    }
    active.stopping = true
    active.flushTask?.cancel()
    active.flushTask = nil
    active.idleTask?.cancel()
    active.idleTask = nil
    if let key = active.processKey {
      let callerKey = AgentCallerKey.agent(key)
      // Cancels in-flight page commands and withdraws open page questions without triggering our own stop observer
      // twice (the runtime is stopped/resumed explicitly below).
      AgentPresence.shared.stop(callerKey)
      AgentPresence.shared.forget(callerKey)
      runKeys.removeValue(forKey: key)
    }
    flush(active, immediate: true)
    if suspend {
      await active.runtime?.suspend()
    } else {
      await active.runtime?.stop()
    }
    active.queue.close()
    active.eventTask?.cancel()
    active.eventTask = nil
    finalizeForClose(active, suspend: suspend)
    active.endpoint?.close()
    active.endpoint = nil
    active.runtime = nil
    active.workspace?.cleanup()
    active.workspace = nil
    permissions.threadsEnded([threadID])
    let session = active.run.session
    if delete {
      LocalAgentRunWorkspace.removePiSessionFile(session?.piSessionFile ?? session?.identifier, sessionRoot: piSessionDirectory)
      LocalAgentRunWorkspace.removeDshSessionData(session?.dshSessionID ?? session?.identifier, dataDirectory: dshDataDirectory)
      knownSessionFiles.removeValue(forKey: threadID)
    }
    // Keep the final transcript and recovery handle in the thread record before removing the live run.
    active.state = suspend ? .suspended : .idle
    flush(active, immediate: true)
    // Mark the thread idle (suspended runs are not working and have no pending card).
    if let library = library {
      library.updateAgentThread(threadID) {
        $0.state = .idle
        $0.runID = nil
        $0.pendingRequest = nil
      }
    }
    runs.removeValue(forKey: threadID)
    if let key = active.dshProcessKey, let process = dshProcesses[key],
       !runs.values.contains(where: { $0.dshProcessKey == key }) {
      if await process.sessionCount() == 0 {
        dshProcesses.removeValue(forKey: key)
        await process.stop()
      }
    }
  }

  private func finalizeForClose(_ active: ActiveRun, suspend: Bool) {
    for request in active.pendingApprovals {
      active.transcript.applyApprovalResolution(requestID: request.id, decision: .cancel)
    }
    active.pendingApprovals.removeAll()
    active.pendingRequestIDs.removeAll()
    if let turnID = active.currentTurnID {
      active.transcript.apply(.turnFinished(turnID: turnID, stopReason: suspend ? .interrupted : .canceled, error: nil))
    }
    active.currentTurnID = nil
  }

  // MARK: Presence, thread lifecycle and app teardown

  private func presenceStopped(_ key: AgentCallerKey) {
    guard case .agent(let processKey) = key, let threadID = runKeys[processKey], let active = runs[threadID] else { return }
    guard !active.stopping else { return }
    permissions.threadsEnded([threadID])
    Task { @MainActor [weak self] in
      guard let self, let current = self.runs[threadID] else { return }
      await current.runtime?.cancel()
    }
  }

  private func threadsStopping(_ ids: [UUID]) {
    for id in ids {
      if let sessionID = runs[id]?.run.session?.identifier ?? library?.agentThread(id)?.sessionID {
        knownSessionFiles[id] = sessionID
      }
      if runs[id] != nil {
        Task { @MainActor [weak self] in await self?.stop(threadID: id, delete: false) }
      }
    }
  }

  private func threadsLeft(_ ids: [UUID]) {
    for id in ids {
      let deleted = library?.agentThread(id) == nil
      if deleted {
        let sessionID = runs[id]?.run.session?.identifier ?? knownSessionFiles.removeValue(forKey: id)
        LocalAgentRunWorkspace.removePiSessionFile(sessionID, sessionRoot: piSessionDirectory)
        LocalAgentRunWorkspace.removeDshSessionData(sessionID, dataDirectory: dshDataDirectory)
      }
      if runs[id] != nil || deleted {
        Task { @MainActor [weak self] in await self?.stop(threadID: id, delete: deleted) }
      }
    }
  }

  /// Synchronous teardown for app quit / account switch: saves transcripts, closes every endpoint and kills every
  /// spawned runtime process group so no orphan pi/dsh/dew child survives.
  func shutdown() {
    var stopped = Set<UUID>()
    for (threadID, active) in runs {
      active.stopping = true
      active.flushTask?.cancel(); active.flushTask = nil
      active.idleTask?.cancel(); active.idleTask = nil
      finalizeForClose(active, suspend: true)
      active.queue.close()
      active.eventTask?.cancel(); active.eventTask = nil
      active.endpoint?.close()
      active.endpoint = nil
      active.runtime = nil
      active.state = .idle
      flush(active, immediate: true)
      if let library = self.library {
        library.updateAgentThread(threadID) {
          $0.state = .idle
          $0.runID = nil
          $0.pendingRequest = nil
        }
      }
      if let key = active.processKey {
        let callerKey = AgentCallerKey.agent(key)
        AgentPresence.shared.stop(callerKey)
        AgentPresence.shared.forget(callerKey)
      }
      active.workspace?.cleanup()
      active.workspace = nil
      stopped.insert(threadID)
    }
    if !stopped.isEmpty { permissions.threadsEnded(stopped) }
    runs.removeAll()
    runKeys.removeAll()
    knownSessionFiles.removeAll()
    dshProcesses.removeAll()
    LocalAgentProcessRegistry.shared.terminateAll(grace: 1.0)
    AgentPresence.shared.stopObservers.removeValue(forKey: permissionsKey)
    library?.agentThreadsLeftObservers.removeValue(forKey: permissionsKey)
    library?.agentThreadIsLiveObservers.removeValue(forKey: permissionsKey)
    app?.actions.agentThreadsStoppingObservers.removeValue(forKey: permissionsKey)
    app?.actions.agentThreadIsLiveObservers.removeValue(forKey: permissionsKey)
  }

  // MARK: Thread placement

  private func makeThreadPages(for run: InAppAgentRun) -> DewCommands.ThreadPages? {
    guard let app = app else { return nil }
    let library = app.library
    let actions = app.actions
    let hub = library.workspace(withID: Workspace.agentsWorkspaceId) ?? actions.ensureAgents()
    let threadID = run.threadID ?? run.chatID
    var refusal: String?
    if let thread = library.agentThread(threadID), library.agentThreadProfileIsMissing(thread) {
      refusal = "This chat's workspace sign-ins are gone, so it can't open pages in its folder until they're restored"
    }
    let place: @MainActor @Sendable (UUID) -> Void = { tabID in
      guard let tab = library.tab(withID: tabID) else { return }
      actions.placeInAgentThread(tab, thread: threadID)
    }
    return DewCommands.ThreadPages(workspace: hub.id, refusal: refusal, ownThread: threadID,
                                   navigatesOnlyIn: threadID, chatThread: threadID, place: place)
  }
}

private extension LocalAgentEvent {
  var isToolUpdate: Bool {
    if case .toolUpdated = self { return true }
    if case .toolStarted = self { return true }
    return false
  }
}
