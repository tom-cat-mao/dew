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
    var queuedTurns: [(turnID: UUID, prompt: LocalAgentPrompt, behavior: LocalAgentSendBehavior)] = []
    var sendTask: Task<Void, Never>?
    var sendToken: UUID?
    var notice: String?
    var dshProcessKey: String?
    var eventTask: Task<Void, Never>?
    var flushTask: Task<Void, Never>?
    var idleTask: Task<Void, Never>?
    var lastFlush = Date.distantPast
    var stopping = false
    var restartRequired = false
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
  private var preparing: [UUID: Task<ActiveRun, Error>] = [:]
  private var runKeys: [String: UUID] = [:]
  private var dshProcesses: [String: DshAcpProcess] = [:]
  private var knownSessionFiles: [UUID: String] = [:]
  private var localThreadIDs: Set<UUID> = []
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
    if let library = commands.delegate?.appState?.library {
      localThreadIDs = Set(library.agentThreads.filter { $0.kind == .local }.map(\.id))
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
    localThreadIDs.insert(threadID)
    if let active = runs[threadID] {
      let previous = active.transcript.meta
      applyConfiguration(agent: agent, cwd: cwd, fileAccess: fileAccess, model: model,
                         modelSpecified: modelSpecified, thinking: thinking, thinkingSpecified: thinkingSpecified,
                         to: &active.transcript)
      let current = active.transcript.meta
      if previous.agent != current.agent || previous.model != current.model || previous.thinking != current.thinking ||
          previous.cwd != current.cwd || previous.fileAccess != current.fileAccess {
        active.restartRequired = true
        active.transcript.meta.session = nil
        active.transcript.meta.sessionId = nil
        active.run.session = nil
      }
      flush(active, immediate: false)
      return
    }
    let loaded = LocalAgentTranscriptStore.load(thread: thread, backupDirectory: backupDirectory)
    if loaded.readOnly { return }
    var transcript: LocalChatTranscript
    if let existing = loaded.transcript {
      transcript = existing
    } else {
      if let raw = thread.transcript, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return
      }
      let resolvedAgent = agent ?? InAppAgentKind(rawValue: thread.agentName.lowercased()) ?? preferences.defaultAgent
      transcript = LocalChatTranscript(meta: .init(agent: resolvedAgent,
                                                   model: modelSpecified ? model : preferences.model(for: resolvedAgent),
                                                   thinking: thinkingSpecified ? thinking : preferences.thinking,
                                                   cwd: cwd ?? workingDirectory(for: resolvedAgent).path,
                                                   fileAccess: fileAccess ?? preferences.fileAccess))
    }
    applyConfiguration(agent: agent, cwd: cwd, fileAccess: fileAccess, model: model,
                       modelSpecified: modelSpecified, thinking: thinking, thinkingSpecified: thinkingSpecified,
                       to: &transcript)
    _ = LocalAgentTranscriptStore.save(&transcript, threadID: threadID, library: library, touchActivity: false)
  }

  private func applyConfiguration(agent: InAppAgentKind?, cwd: String?, fileAccess: LocalAgentPermissionTier?,
                                  model: String?, modelSpecified: Bool, thinking: String?,
                                  thinkingSpecified: Bool, to transcript: inout LocalChatTranscript) {
    if let agent {
      if transcript.meta.agent != agent, transcript.meta.session?.agent != agent { transcript.meta.session = nil }
      transcript.meta.agent = agent
    }
    if let cwd {
      transcript.meta.cwd = cwd
      if var session = transcript.meta.session { session.cwd = cwd; transcript.meta.session = session }
    }
    if let fileAccess {
      transcript.meta.fileAccess = fileAccess
      if var session = transcript.meta.session { session.permissionTier = fileAccess; transcript.meta.session = session }
    }
    if modelSpecified {
      transcript.meta.model = model
      if var session = transcript.meta.session { session.model = model; transcript.meta.session = session }
    }
    if thinkingSpecified {
      transcript.meta.thinking = thinking
      if var session = transcript.meta.session { session.thinking = thinking; transcript.meta.session = session }
    }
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
    localThreadIDs.insert(thread.id)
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
    guard active.runtime != nil else { throw LocalAgentServiceError.noProcess }
    if let key = active.processKey { AgentPresence.shared.resume(AgentCallerKey.agent(key)) }
    let question = LocalChatTranscript.Question(text: text, attachments: attachments, page: page, createdAt: Date())
    let turnID = UUID()
    active.transcript.beginTurn(id: turnID, question: question)
    let prompt = LocalAgentPrompt(text: text, images: images, turnID: turnID)
    active.idleTask?.cancel(); active.idleTask = nil
    if active.currentTurnID == nil, active.sendTask == nil {
      startTurn(active, threadID: threadID, turnID: turnID, prompt: prompt, behavior: behavior)
    } else {
      active.queuedTurns.append((turnID: turnID, prompt: prompt, behavior: behavior))
      flush(active, immediate: true)
    }
    return turnID
  }

  private func startTurn(_ active: ActiveRun, threadID: UUID, turnID: UUID,
                         prompt: LocalAgentPrompt, behavior: LocalAgentSendBehavior) {
    active.currentTurnID = turnID
    active.state = .running
    guard let runtime = active.runtime else {
      promptFailed(LocalAgentServiceError.noProcess, threadID: threadID, turnID: turnID)
      return
    }
    active.idleTask?.cancel(); active.idleTask = nil
    flush(active, immediate: true)
    let token = UUID()
    active.sendToken = token
    active.sendTask = Task { @MainActor [weak self, weak active] in
      do {
        try await runtime.send(prompt, behavior: behavior)
      } catch {
        self?.promptFailed(error, threadID: threadID, turnID: turnID)
      }
      guard let self, let active, active.sendToken == token else { return }
      active.sendToken = nil
      active.sendTask = nil
      self.startNextQueuedTurn(active, threadID: threadID)
    }
  }

  private func startNextQueuedTurn(_ active: ActiveRun, threadID: UUID) {
    guard !active.stopping, active.currentTurnID == nil, active.sendTask == nil,
          !active.queuedTurns.isEmpty else { return }
    let next = active.queuedTurns.removeFirst()
    startTurn(active, threadID: threadID, turnID: next.turnID, prompt: next.prompt, behavior: next.behavior)
  }

  private func cancelQueuedTurns(_ active: ActiveRun, reason: LocalTurnStopReason = .canceled) {
    guard !active.queuedTurns.isEmpty else { return }
    let queued = active.queuedTurns
    active.queuedTurns.removeAll()
    for item in queued {
      let event = LocalAgentEvent.turnFinished(turnID: item.turnID, stopReason: reason, error: nil)
      active.transcript.apply(event)
      onEvent?(active.threadID, event)
    }
    flush(active, immediate: true)
  }

  /// Answers a tool/permission approval request emitted by the runtime.
  func respondToApproval(threadID: UUID, requestID: String, decision: LocalApprovalDecision) async {
    guard let active = runs[threadID], let runtime = active.runtime,
          active.pendingApprovals.contains(where: { $0.id == requestID }) else { return }
    await runtime.respondToApproval(requestID: requestID, decision: decision)
  }

  /// Interrupts the current turn without ending the chat run (Stop button).
  func cancel(threadID: UUID) async {
    guard let active = runs[threadID], let runtime = active.runtime else { return }
    cancelQueuedTurns(active)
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
      localThreadIDs.insert(thread.id)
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
    guard let thread = library?.agentThread(threadID), thread.kind == .local,
          let transcript = LocalAgentTranscriptStore.load(thread: thread, backupDirectory: backupDirectory).transcript else { return nil }
    let agent = transcript.meta.agent
    let run = InAppAgentRun(runID: thread.id, chatID: thread.id, title: thread.title ?? "", agent: agent,
                            workspaceID: thread.sourceWorkspaceID, threadID: thread.id, session: transcript.meta.session)
    return LocalAgentRunSnapshot(run: run, state: .idle, session: transcript.meta.session, transcript: transcript)
  }

  func transcript(for threadID: UUID) -> LocalChatTranscript? {
    if let active = runs[threadID] { return active.transcript }
    guard let thread = library?.agentThread(threadID), thread.kind == .local else { return nil }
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
    let id = inputThread.id
    if let task = preparing[id] {
      _ = try await task.value
      if let active = runs[id], usable(active) { return active }
      guard let fresh = library?.agentThread(id) else { throw LocalAgentServiceError.missingThread }
      return try await prepareActiveRun(thread: fresh)
    }
    if let active = runs[id], usable(active) { return active }
    let task = Task { @MainActor [weak self] in
      guard let self else { throw LocalAgentServiceError.missingThread }
      return try await self.buildAndStart(thread: inputThread)
    }
    preparing[id] = task
    do {
      let active = try await task.value
      preparing.removeValue(forKey: id)
      return active
    } catch {
      preparing.removeValue(forKey: id)
      throw error
    }
  }

  private func usable(_ active: ActiveRun) -> Bool {
    active.runtime != nil && active.endpoint != nil && !active.stopping && !active.restartRequired
      && active.state != .suspended && active.state != .failed && active.state != .canceled
  }

  private func buildAndStart(thread inputThread: AgentThread) async throws -> ActiveRun {
    var thread = inputThread
    localThreadIDs.insert(thread.id)
    if runs[thread.id] != nil {
      await closeRun(threadID: thread.id, suspend: false, delete: false)
      guard let fresh = library?.agentThread(thread.id) else { throw LocalAgentServiceError.missingThread }
      thread = fresh
    }
    let loaded = LocalAgentTranscriptStore.load(thread: thread, backupDirectory: backupDirectory)
    if loaded.readOnly { throw LocalAgentServiceError.transcriptUnreadable }
    var transcript: LocalChatTranscript
    let hasExistingTranscript: Bool
    if let existing = loaded.transcript {
      transcript = existing
      hasExistingTranscript = true
    } else {
      if let raw = thread.transcript, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        // Never overwrite an unreadable/newer transcript, with or without a backup.
        throw LocalAgentServiceError.transcriptUnreadable
      }
      let agent = InAppAgentKind(rawValue: thread.agentName.lowercased()) ?? preferences.defaultAgent
      transcript = LocalChatTranscript(meta: .init(agent: agent, model: preferences.model(for: agent),
                                                   thinking: preferences.thinking,
                                                   cwd: workingDirectory(for: agent).path,
                                                   fileAccess: preferences.fileAccess))
      hasExistingTranscript = false
    }
    let agent = transcript.meta.agent
    guard agent == .pi || agent == .dsh else { throw LocalAgentServiceError.notLocalThread }
    let session = transcript.meta.session
    let cwd: URL
    if let saved = transcript.meta.cwd ?? session?.cwd, !saved.isEmpty {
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
    let model = transcript.meta.model ?? session?.model
      ?? (hasExistingTranscript ? nil : preferences.model(for: agent))
    let thinking = transcript.meta.thinking ?? session?.thinking
      ?? (hasExistingTranscript ? nil : preferences.thinking)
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
    // The shared process pins sandbox, approval, model, thinking and cwd in its overlay and launch directory:
    // only chats with the same effective settings may share it (workspace-write never shares another cwd).
    let key = DshAcpRuntime.stableKey(for: configuration)
    if let existing = dshProcesses[key] {
      let pid = await existing.processID
      if pid > 0 { return (existing, key) }
      await existing.stop()
      dshProcesses.removeValue(forKey: key)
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
      active.transcript.apply(event, turnID: turnID)
    case .textDelta, .reasoningDelta:
      active.transcript.apply(event, turnID: active.currentTurnID)
      immediate = false
    case .toolStarted, .toolUpdated, .toolFinished, .usage:
      active.transcript.apply(event, turnID: active.currentTurnID)
      immediate = !(event.isToolUpdate)
    case .approvalRequested(let request):
      active.transcript.applyApprovalRequest(request, turnID: active.currentTurnID)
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
      active.transcript.apply(.error(error), turnID: active.currentTurnID)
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
        if active.queuedTurns.isEmpty {
          scheduleIdle(active)
        } else {
          startNextQueuedTurn(active, threadID: threadID)
        }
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
      cancelQueuedTurns(active)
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
    guard !active.stopping, active.flushTask == nil else { return }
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
      var sessionID = knownSessionFiles.removeValue(forKey: threadID) ?? library?.agentThread(threadID)?.sessionID
      if sessionID == nil, delete {
        sessionID = nil
      }
      if delete {
        if let sessionID {
          LocalAgentRunWorkspace.removePiSessionFile(sessionID, sessionRoot: piSessionDirectory)
          LocalAgentRunWorkspace.removeDshSessionData(sessionID, dataDirectory: dshDataDirectory)
        }
        AgentGrantStore.current?.remove(run: threadID.uuidString)
        AgentGrantStore.current?.prune()
      }
      return
    }
    active.stopping = true
    active.flushTask?.cancel()
    active.flushTask = nil
    active.idleTask?.cancel()
    active.idleTask = nil
    active.sendToken = nil
    active.sendTask?.cancel()
    active.sendTask = nil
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
    await drainEvents(active, threadID: threadID)
    finalizeForClose(active, suspend: suspend)
    active.endpoint?.close()
    active.endpoint = nil
    active.runtime = nil
    active.workspace?.cleanup()
    active.workspace = nil
    permissions.threadsEnded([threadID])
    let session = active.transcript.meta.session ?? active.run.session
    let thread = library?.agentThread(threadID)
    if delete {
      LocalAgentRunWorkspace.removePiSessionFile(session?.piSessionFile ?? session?.identifier,
                                               sessionRoot: piSessionDirectory)
      LocalAgentRunWorkspace.removeDshSessionData(session?.dshSessionID ?? session?.identifier,
                                                 dataDirectory: dshDataDirectory)
      knownSessionFiles.removeValue(forKey: threadID)
    }
    if delete || thread == nil || thread?.archivedAt != nil {
      AgentGrantStore.current?.remove(run: threadID.uuidString)
      AgentGrantStore.current?.prune()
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

  /// Closes the queue and lets the event task apply every buffered event before finalizing a run.
  private func drainEvents(_ active: ActiveRun, threadID: UUID) async {
    active.queue.close()
    if let task = active.eventTask {
      await task.value
      active.eventTask = nil
    }
    for event in active.queue.drain() {
      receive(event, threadID: threadID)
    }
  }

  private func finalizeForClose(_ active: ActiveRun, suspend: Bool) {
    for request in active.pendingApprovals {
      active.transcript.applyApprovalResolution(requestID: request.id, decision: .cancel)
    }
    active.pendingApprovals.removeAll()
    active.pendingRequestIDs.removeAll()
    let reason: LocalTurnStopReason = suspend ? .interrupted : .canceled
    for item in active.queuedTurns {
      active.transcript.apply(.turnFinished(turnID: item.turnID, stopReason: reason, error: nil))
    }
    active.queuedTurns.removeAll()
    if let turnID = active.currentTurnID {
      active.transcript.apply(.turnFinished(turnID: turnID, stopReason: reason, error: nil))
    }
    active.currentTurnID = nil
    active.sendToken = nil
    active.sendTask = nil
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
      guard localThreadIDs.contains(id) || library?.agentThread(id)?.kind == .local else { continue }
      localThreadIDs.insert(id)
      if let sessionID = runs[id]?.run.session?.identifier ?? library?.agentThread(id)?.sessionID {
        knownSessionFiles[id] = sessionID
      }
      if runs[id] != nil {
        Task { @MainActor [weak self] in await self?.stop(threadID: id, delete: false) }
      } else {
        AgentGrantStore.current?.prune()
      }
    }
  }

  private func threadsLeft(_ ids: [UUID]) {
    for id in ids {
      let wasLocal = localThreadIDs.contains(id) || runs[id] != nil
      guard wasLocal else { continue }
      let deleted = library?.agentThread(id) == nil
      if deleted {
        let sessionID = runs[id]?.run.session?.identifier ?? knownSessionFiles.removeValue(forKey: id)
        LocalAgentRunWorkspace.removePiSessionFile(sessionID, sessionRoot: piSessionDirectory)
        LocalAgentRunWorkspace.removeDshSessionData(sessionID, dataDirectory: dshDataDirectory)
        AgentGrantStore.current?.remove(run: id.uuidString)
        AgentGrantStore.current?.prune()
        localThreadIDs.remove(id)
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
    preparing.values.forEach { $0.cancel() }
    preparing.removeAll()
    for (threadID, active) in runs {
      active.stopping = true
      active.flushTask?.cancel(); active.flushTask = nil
      active.idleTask?.cancel(); active.idleTask = nil
      active.sendToken = nil
      active.sendTask?.cancel(); active.sendTask = nil
      active.queue.close()
      active.eventTask?.cancel(); active.eventTask = nil
      for event in active.queue.drain() { receive(event, threadID: threadID) }
      finalizeForClose(active, suspend: true)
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
    localThreadIDs.removeAll()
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
