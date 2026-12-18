import AppKit
import DewCore

/// Central UI-facing store for local agent threads, streaming transcripts, approvals, and runtime coordination.
/// Lives on `AppServices.extras` so hub pages, sidebar rows, and the right panel share one source of truth.
@MainActor
final class LocalAgentStore {
  private(set) weak var services: AppServices?
  private(set) var runtime: any LocalAgentRuntime
  private var transcripts: [UUID: LocalAgentTranscript] = [:]
  private var activeRuns: [UUID: UUID] = [:]
  private var chatAllowedTools: [UUID: Set<String>] = [:]
  private var alwaysAllowedTools: [String: Set<String>] = [:]
  private var observers: [UUID: (threadID: UUID?, handler: @MainActor () -> Void)] = [:]
  private var flushTasks: [UUID: Task<Void, Never>] = [:]
  private var lastUserPrompt: [UUID: (text: String, attachments: [LocalAgentAttachment])] = [:]
  private var readOnlyThreads: Set<UUID> = []
  private var leftObserverKey: String?

  /// Active thread shown in the right-hand Ask Dew panel.
  var activePanelThreadID: UUID? {
    didSet {
      if oldValue != activePanelThreadID { notifyObservers(threadID: nil) }
    }
  }

  init(services: AppServices? = nil, runtime: (any LocalAgentRuntime)? = nil) {
    self.services = services
    if let runtime {
      self.runtime = runtime
    } else if !TestLaunch.isE2E(), let service = services?.localAgents {
      self.runtime = LocalAgentServiceRuntime(service: service, services: services)
    } else {
      self.runtime = FakeLocalAgentRuntime()
    }
    if let persisted = services?.localAgents?.preferences.alwaysAllowedTools {
      for (agentKey, tools) in persisted {
        self.alwaysAllowedTools[agentKey] = Set(tools)
      }
    }
    if let library = services?.library {
      let key = "localAgentStore.\(UUID().uuidString)"
      leftObserverKey = key
      library.agentThreadsLeftObservers[key] = { [weak self] ids in
        self?.threadsLeft(ids)
      }
    }
  }

  /// Returns the shared `LocalAgentStore` for `app`.
  static func forApp(_ app: AppState) -> LocalAgentStore {
    app.services.extras.get { LocalAgentStore(services: app.services) }
  }

  /// Replaces the active runtime (for connecting the real Pi/Dsh backend or injecting a test fake).
  func connectRuntime(_ newRuntime: any LocalAgentRuntime) {
    runtime = newRuntime
    notifyObservers(threadID: nil)
  }

  // MARK: - Observation

  @discardableResult
  func observe(threadID: UUID?, _ handler: @escaping @MainActor () -> Void) -> UUID {
    let token = UUID()
    observers[token] = (threadID, handler)
    return token
  }

  func removeObserver(_ token: UUID) {
    observers.removeValue(forKey: token)
  }

  private func notifyObservers(threadID: UUID?) {
    for entry in observers.values {
      if entry.threadID == nil || threadID == nil || entry.threadID == threadID {
        entry.handler()
      }
    }
  }

  // MARK: - Thread Lifecycle

  func isLocalThread(_ thread: AgentThread) -> Bool {
    thread.kind == .local
  }

  private func isLocalThreadID(_ threadID: UUID) -> Bool {
    services?.library.agentThread(threadID)?.kind == .local
  }

  func transcript(for threadID: UUID) -> LocalAgentTranscript {
    if let cached = transcripts[threadID] { return cached }
    guard let thread = services?.library.agentThread(threadID), thread.kind == .local else {
      return LocalAgentTranscript()
    }
    if let decoded = LocalAgentTranscript.decode(thread.transcript) {
      readOnlyThreads.remove(threadID)
      let settled = expirePendingApprovalsIfNeeded(decoded, thread: thread)
      transcripts[threadID] = settled
      return settled
    }
    if let raw = thread.transcript, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      // Corrupt or newer transcript: keep the original bytes read-only; never persist over it.
      readOnlyThreads.insert(threadID)
    }
    let fresh = LocalAgentTranscript()
    transcripts[threadID] = fresh
    return fresh
  }

  func isRunning(_ threadID: UUID) -> Bool {
    activeRuns[threadID] != nil
  }

  func recentLocalThreads() -> [AgentThread] {
    guard let library = services?.library else { return [] }
    return library.agentThreads
      .filter { $0.archivedAt == nil && isLocalThread($0) }
      .sorted { $0.latestAt > $1.latestAt }
  }

  /// Creates a new local agent thread in the Agents hub (or for the side panel) and optionally opens it.
  @discardableResult
  func createNewThread(in app: AppState,
                       surface: AgentThread.Surface = .hub,
                       agent: LocalAgentKind? = nil,
                       openInHub: Bool = true) -> AgentThread {
    let now = app.actions.clock()
    let id = UUID()
    let prefs = app.services.localAgents?.preferences
    let resolvedAgent = agent ?? prefs?.defaultAgent.uiKind ?? .pi
    let defaultFolder = app.services.localAgents?.defaultWorkingDirectory(for: resolvedAgent.inAppKind).path
      ?? prefs?.workingFolderPath
      ?? NSHomeDirectory()
    let meta = LocalChatMeta(
      agent: resolvedAgent,
      modelID: prefs?.model(for: resolvedAgent.inAppKind),
      thinking: LocalAgentThinkingLevel.from(inApp: prefs?.thinking),
      workingFolderPath: defaultFolder,
      fileAccess: prefs?.fileAccess.uiFileAccess ?? .workspace
    )
    let initialTranscript = LocalAgentTranscript(meta: meta, items: [])
    transcripts[id] = initialTranscript

    let sourceWorkspace = app.currentWorkspace?.isAgents == true ? nil : app.currentWorkspace
    var thread = AgentThread(
      id: id,
      kind: .local,
      agentName: resolvedAgent.displayName,
      title: nil,
      sourceWorkspaceID: sourceWorkspace?.id,
      sourceProfileID: sourceWorkspace?.profileID,
      surface: surface,
      createdAt: now,
      sourceIsPrivate: sourceWorkspace?.isPrivate
    )
    thread.readAt = now
    thread.usedAt = now
    thread.transcript = runtime.ownsTranscriptPersistence ? nil : initialTranscript.encoded()
    thread.titleSource = .provisional

    if surface == .hub {
      app.actions.openAgentThread(thread)
      if openInHub {
        app.actions.openAgentThreadChat(id)
      }
    } else {
      app.library.addAgentThread(thread)
      activePanelThreadID = id
    }
    runtime.configureThread(id, agent: resolvedAgent, workingFolder: URL(fileURLWithPath: meta.workingFolderPath),
                            fileAccess: meta.fileAccess, modelID: meta.modelID, thinking: meta.thinking)
    notifyObservers(threadID: id)
    return app.library.agentThread(id) ?? thread
  }

  /// Ensures a panel thread exists for `app` and returns its ID.
  @discardableResult
  func ensurePanelThread(in app: AppState) -> UUID {
    if let id = activePanelThreadID,
       let existing = app.library.agentThread(id),
       existing.archivedAt == nil {
      return id
    }
    if let recent = recentLocalThreads().first {
      activePanelThreadID = recent.id
      return recent.id
    }
    return createNewThread(in: app, surface: .panel, openInHub: false).id
  }

  // MARK: - Metadata / Picker Updates

  func updateDraftAgent(_ agent: LocalAgentKind, for threadID: UUID) {
    guard isLocalThreadID(threadID), !readOnlyThreads.contains(threadID) else { return }
    var current = transcript(for: threadID)
    guard !current.hasUserTurns, !isRunning(threadID) else { return }
    current.meta.agent = agent
    current.meta.modelID = nil
    transcripts[threadID] = current
    services?.library.updateAgentThread(threadID) {
      $0.agentName = agent.displayName
    }
    runtime.configureThread(threadID, agent: agent,
                            workingFolder: URL(fileURLWithPath: current.meta.workingFolderPath),
                            fileAccess: current.meta.fileAccess, modelID: nil, thinking: current.meta.thinking)
    persistImmediately(threadID: threadID)
    notifyObservers(threadID: threadID)
  }

  func updateModel(_ modelID: String?, for threadID: UUID) {
    guard isLocalThreadID(threadID), !readOnlyThreads.contains(threadID), !isRunning(threadID) else { return }
    var current = transcript(for: threadID)
    current.meta.modelID = modelID
    transcripts[threadID] = current
    runtime.setModel(modelID, for: threadID)
    persistImmediately(threadID: threadID)
    notifyObservers(threadID: threadID)
  }

  func updateThinking(_ thinking: LocalAgentThinkingLevel, for threadID: UUID) {
    guard isLocalThreadID(threadID), !readOnlyThreads.contains(threadID), !isRunning(threadID) else { return }
    var current = transcript(for: threadID)
    current.meta.thinking = thinking
    transcripts[threadID] = current
    runtime.setThinking(thinking, for: threadID)
    persistImmediately(threadID: threadID)
    notifyObservers(threadID: threadID)
  }

  func updateWorkingFolder(_ url: URL, for threadID: UUID) {
    guard isLocalThreadID(threadID), !readOnlyThreads.contains(threadID) else { return }
    var current = transcript(for: threadID)
    guard !current.hasUserTurns, !isRunning(threadID) else { return }
    current.meta.workingFolderPath = url.path
    transcripts[threadID] = current
    runtime.configureThread(threadID, agent: current.meta.agent, workingFolder: url,
                            fileAccess: current.meta.fileAccess, modelID: current.meta.modelID,
                            thinking: current.meta.thinking)
    persistImmediately(threadID: threadID)
    notifyObservers(threadID: threadID)
  }

  func updateFileAccess(_ access: LocalAgentFileAccess, for threadID: UUID) {
    guard isLocalThreadID(threadID), !readOnlyThreads.contains(threadID) else { return }
    var current = transcript(for: threadID)
    guard !current.hasUserTurns, !isRunning(threadID) else { return }
    current.meta.fileAccess = access
    transcripts[threadID] = current
    runtime.configureThread(threadID, agent: current.meta.agent,
                            workingFolder: URL(fileURLWithPath: current.meta.workingFolderPath),
                            fileAccess: access, modelID: current.meta.modelID, thinking: current.meta.thinking)
    persistImmediately(threadID: threadID)
    notifyObservers(threadID: threadID)
  }

  // MARK: - Sending, Interrupting, Stopping

  func send(threadID: UUID, text: String, attachments: [LocalAgentAttachment] = []) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty || !attachments.isEmpty else { return }
    guard isLocalThreadID(threadID) else { return }
    if let enabled = services?.localAgents?.preferences.isEnabled, !enabled { return }
    _ = transcript(for: threadID)
    guard !readOnlyThreads.contains(threadID) else { return }

    // Interrupt any active run cleanly before starting the new turn.
    if activeRuns[threadID] != nil {
      stopRun(threadID: threadID)
    }

    lastUserPrompt[threadID] = (trimmed, attachments)
    var current = transcript(for: threadID)
    let now = services?.actions.clock() ?? Date()
    let attachmentRecords = attachments.map { att -> LocalChatAttachmentRecord in
      switch att.kind {
      case .picture(let url, _, let name):
        return LocalChatAttachmentRecord(id: att.id, kind: .picture, name: name, detail: "Image", path: url?.path)
      case .file(let url, let name, let detail):
        return LocalChatAttachmentRecord(id: att.id, kind: .file, name: name, detail: detail, path: url.path)
      }
    }
    current.items.append(.user(id: UUID(), text: trimmed, attachments: attachmentRecords, createdAt: now))
    let assistantID = UUID()
    current.items.append(.assistant(id: assistantID, agent: current.meta.agent, segments: [], status: .streaming, createdAt: now))
    transcripts[threadID] = current

    services?.library.updateAgentThread(threadID) { thread in
      if !runtime.ownsTranscriptPersistence { thread.state = .working }
      thread.lastActivityAt = now
      thread.lastMessageAt = now
      thread.readAt = now
      if thread.title == nil, let provisional = AgentThread.provisionalTitle(trimmed) {
        thread.title = provisional
        thread.titleSource = .provisional
      }
    }

    let request = LocalAgentSendRequest(
      threadID: threadID,
      agent: current.meta.agent,
      text: trimmed,
      attachments: attachments,
      workingFolder: URL(fileURLWithPath: current.meta.workingFolderPath),
      fileAccess: current.meta.fileAccess,
      modelID: current.meta.modelID,
      thinking: current.meta.thinking,
      sessionID: current.meta.sessionID
    )

    let runID = runtime.startRun(request) { [weak self] event in
      self?.handle(event: event, threadID: threadID, assistantItemID: assistantID)
    }
    activeRuns[threadID] = runID
    if !runtime.ownsTranscriptPersistence {
      services?.library.updateAgentThread(threadID) { $0.runID = runID }
    }
    persistImmediately(threadID: threadID)
    notifyObservers(threadID: threadID)
  }

  func stopRun(threadID: UUID) {
    guard let runID = activeRuns[threadID] else { return }
    activeRuns[threadID] = nil
    runtime.stopRun(threadID: threadID, runID: runID)
    markTurnStopped(threadID: threadID, runID: runID)
  }

  func retryLastTurn(threadID: UUID) {
    if let last = lastUserPrompt[threadID] {
      send(threadID: threadID, text: last.text, attachments: last.attachments)
      return
    }
    let current = transcript(for: threadID)
    for item in current.items.reversed() {
      if case .user(_, let text, let records, _) = item {
        let attachments = records.compactMap { rec -> LocalAgentAttachment? in
          guard let path = rec.path else { return nil }
          let url = URL(fileURLWithPath: path)
          switch rec.kind {
          case .picture: return LocalAgentAttachment(id: rec.id, kind: .picture(url: url, thumbnail: nil, name: rec.name))
          case .file: return LocalAgentAttachment(id: rec.id, kind: .file(url: url, name: rec.name, detail: rec.detail))
          }
        }
        send(threadID: threadID, text: text, attachments: attachments)
        return
      }
    }
  }

  func resolveApproval(threadID: UUID, requestID: UUID, decision: LocalAgentApprovalDecision) {
    guard isLocalThreadID(threadID) else { return }
    var current = transcript(for: threadID)
    var resolvedToolName: String?
    var resolvedIdentity: String?
    var agentName = current.meta.agent.rawValue
    for itemIndex in current.items.indices {
      guard case .assistant(let id, let agent, var segments, let status, let createdAt) = current.items[itemIndex] else { continue }
      agentName = agent.rawValue
      for segIndex in segments.indices {
        if case .approval(let sid, let req, nil, false) = segments[segIndex], req.id == requestID {
          segments[segIndex] = .approval(id: sid, request: req, decision: decision, expired: false)
          resolvedToolName = req.toolName
          resolvedIdentity = req.actionIdentity
        }
      }
      current.items[itemIndex] = .assistant(id: id, agent: agent, segments: segments, status: status, createdAt: createdAt)
    }
    transcripts[threadID] = current

    if let identity = resolvedIdentity, !identity.isEmpty {
      if decision == .allowForChat {
        chatAllowedTools[threadID, default: []].insert(identity)
      } else if decision == .allowAlways {
        alwaysAllowedTools[agentName, default: []].insert(identity)
        if let kind = InAppAgentKind(rawValue: agentName) {
          services?.localAgents?.preferences.allowToolAlways(identity, for: kind)
        }
      }
    }
    if decision == .allowAlways || decision == .allowForChat {
      // Keep the UI's local cache aligned with what was just persisted.
      _ = resolvedToolName
    }

    if !runtime.ownsTranscriptPersistence {
      services?.library.updateAgentThread(threadID) { thread in
        thread.pendingRequest = nil
        if activeRuns[threadID] != nil { thread.state = .working }
      }
    }
    runtime.resolveApproval(threadID: threadID, requestID: requestID, decision: decision)
    persistImmediately(threadID: threadID)
    notifyObservers(threadID: threadID)
  }

  func toggleReasoningCollapsed(threadID: UUID, segmentID: UUID) {
    mutateSegment(threadID: threadID, segmentID: segmentID) { seg in
      guard case .reasoning(let id, let text, let collapsed) = seg else { return seg }
      return .reasoning(id: id, text: text, collapsed: !collapsed)
    }
  }

  func toggleToolExpanded(threadID: UUID, segmentID: UUID) {
    mutateSegment(threadID: threadID, segmentID: segmentID) { seg in
      guard case .tool(let id, let callID, let name, let title, let args, let out, let st, let expanded, let url, let shot) = seg else {
        return seg
      }
      return .tool(id: id, callID: callID, name: name, title: title, argumentsPreview: args,
                   outputPreview: out, status: st, expanded: !expanded, openedURL: url, screenshotPath: shot)
    }
  }

  func disposeThread(_ threadID: UUID) {
    flushTasks[threadID]?.cancel()
    flushTasks[threadID] = nil
    activeRuns[threadID] = nil
    chatAllowedTools[threadID] = nil
    lastUserPrompt[threadID] = nil
    transcripts[threadID] = nil
    readOnlyThreads.remove(threadID)
    runtime.disposeThread(threadID)
  }

  private func threadsLeft(_ ids: [UUID]) {
    for id in ids {
      let hadLocalState = transcripts[id] != nil || activeRuns[id] != nil || chatAllowedTools[id] != nil
        || lastUserPrompt[id] != nil || flushTasks[id] != nil || readOnlyThreads.contains(id)
      flushTasks[id]?.cancel()
      flushTasks[id] = nil
      activeRuns[id] = nil
      chatAllowedTools[id] = nil
      lastUserPrompt[id] = nil
      transcripts[id] = nil
      readOnlyThreads.remove(id)
      if hadLocalState { runtime.disposeThread(id) }
    }
  }

  // MARK: - Event Handling

  private func handle(event: LocalAgentRuntimeEvent, threadID: UUID, assistantItemID: UUID) {
    switch event {
    case .started(let runID, let sessionID):
      if let sessionID {
        var current = transcript(for: threadID)
        current.meta.sessionID = sessionID
        transcripts[threadID] = current
        services?.library.updateAgentThread(threadID) { $0.sessionID = sessionID }
      }
      activeRuns[threadID] = runID

    case .modelCatalog:
      notifyObservers(threadID: threadID)

    case .thinkingDelta(let runID, let delta):
      guard activeRuns[threadID] == runID else { return }
      mutateAssistantItem(threadID: threadID, itemID: assistantItemID) { segments, _ in
        if let lastIndex = segments.indices.last,
           case .reasoning(let id, let existing, let collapsed) = segments[lastIndex] {
          segments[lastIndex] = .reasoning(id: id, text: existing + delta, collapsed: collapsed)
        } else {
          segments.append(.reasoning(id: UUID(), text: delta, collapsed: true))
        }
      }
      scheduleThrottledPersist(threadID: threadID)
      notifyObservers(threadID: threadID)

    case .textDelta(let runID, let delta):
      guard activeRuns[threadID] == runID else { return }
      mutateAssistantItem(threadID: threadID, itemID: assistantItemID) { segments, _ in
        if let lastIndex = segments.indices.last,
           case .markdown(let id, let existing) = segments[lastIndex] {
          segments[lastIndex] = .markdown(id: id, text: existing + delta)
        } else {
          segments.append(.markdown(id: UUID(), text: delta))
        }
      }
      scheduleThrottledPersist(threadID: threadID)
      notifyObservers(threadID: threadID)

    case .toolStarted(let runID, let callID, let name, let title, let args):
      guard activeRuns[threadID] == runID else { return }
      mutateAssistantItem(threadID: threadID, itemID: assistantItemID) { segments, _ in
        segments.append(.tool(id: UUID(), callID: callID, name: name, title: title, argumentsPreview: args,
                              outputPreview: nil, status: .running, expanded: false, openedURL: nil, screenshotPath: nil))
      }
      scheduleThrottledPersist(threadID: threadID)
      notifyObservers(threadID: threadID)

    case .toolUpdated(let runID, let callID, let status, let output, let openedURL, let shot):
      guard activeRuns[threadID] == runID else { return }
      mutateAssistantItem(threadID: threadID, itemID: assistantItemID) { segments, _ in
        if let idx = segments.lastIndex(where: {
          if case .tool(_, let cid, _, _, _, _, _, _, _, _) = $0 { return cid == callID }
          return false
        }), case .tool(let id, let cid, let name, let title, let args, _, _, let expanded, let oldURL, let oldShot) = segments[idx] {
          segments[idx] = .tool(id: id, callID: cid, name: name, title: title, argumentsPreview: args,
                                outputPreview: output, status: status, expanded: expanded,
                                openedURL: openedURL ?? oldURL, screenshotPath: shot ?? oldShot)
        }
      }
      scheduleThrottledPersist(threadID: threadID)
      notifyObservers(threadID: threadID)

    case .approvalRequested(let req):
      guard activeRuns[threadID] == req.runID, isLocalThreadID(threadID) else { return }
      let uiAgent = transcript(for: threadID).meta.agent
      let agentKey = uiAgent.rawValue
      let identity = req.actionIdentity?.isEmpty == false ? req.actionIdentity : nil
      let isAlways = identity.map { id -> Bool in
        if let preferences = services?.localAgents?.preferences {
          return preferences.isToolAlwaysAllowed(id, for: uiAgent.inAppKind)
        }
        return alwaysAllowedTools[agentKey]?.contains(id) == true
      } ?? false
      if let identity, isAlways {
        mutateAssistantItem(threadID: threadID, itemID: assistantItemID) { segments, _ in
          segments.append(.approval(id: UUID(), request: req, decision: .allowAlways, expired: false))
        }
        runtime.resolveApproval(threadID: threadID, requestID: req.id, decision: .allowAlways)
        persistImmediately(threadID: threadID)
        notifyObservers(threadID: threadID)
        return
      }
      if let identity, chatAllowedTools[threadID]?.contains(identity) == true {
        mutateAssistantItem(threadID: threadID, itemID: assistantItemID) { segments, _ in
          segments.append(.approval(id: UUID(), request: req, decision: .allowForChat, expired: false))
        }
        runtime.resolveApproval(threadID: threadID, requestID: req.id, decision: .allowForChat)
        persistImmediately(threadID: threadID)
        notifyObservers(threadID: threadID)
        return
      }

      mutateAssistantItem(threadID: threadID, itemID: assistantItemID) { segments, _ in
        segments.append(.approval(id: UUID(), request: req, decision: nil, expired: false))
      }
      services?.library.updateAgentThread(threadID) { thread in
        if !runtime.ownsTranscriptPersistence {
          thread.state = .needsYou
          thread.pendingRequest = AgentThread.PendingRequest(id: req.id, runID: req.runID, title: req.title)
        }
        thread.lastActivityAt = services?.actions.clock() ?? Date()
      }
      persistImmediately(threadID: threadID)
      notifyObservers(threadID: threadID)
      postVoiceOverAnnouncement(req.title, priority: .high)

    case .error(let runID, let message, let recoverable, let nextStep):
      guard activeRuns[threadID] == runID else { return }
      activeRuns[threadID] = nil
      mutateAssistantItem(threadID: threadID, itemID: assistantItemID) { segments, status in
        segments.append(.error(id: UUID(), message: message, nextStep: nextStep, recoverable: recoverable))
        status = .failed
      }
      services?.library.updateAgentThread(threadID) { thread in
        if !runtime.ownsTranscriptPersistence {
          thread.state = .idle
          thread.runID = nil
          thread.pendingRequest = nil
        }
        thread.lastActivityAt = services?.actions.clock() ?? Date()
      }
      persistImmediately(threadID: threadID)
      notifyObservers(threadID: threadID)
      postVoiceOverAnnouncement(message, priority: .medium)

    case .settled(let runID, let stopped):
      guard activeRuns[threadID] == runID else { return }
      activeRuns[threadID] = nil
      mutateAssistantItem(threadID: threadID, itemID: assistantItemID) { _, status in
        status = stopped ? .stopped : .completed
      }
      let now = services?.actions.clock() ?? Date()
      services?.library.updateAgentThread(threadID) { thread in
        if !runtime.ownsTranscriptPersistence {
          thread.state = .idle
          thread.runID = nil
          thread.pendingRequest = nil
        }
        thread.lastMessageAt = now
        thread.lastActivityAt = now
      }
      persistImmediately(threadID: threadID)
      notifyObservers(threadID: threadID)
      if !stopped {
        postVoiceOverAnnouncement("Response ready", priority: .medium)
      }
    }
  }

  private func markTurnStopped(threadID: UUID, runID: UUID) {
    var current = transcript(for: threadID)
    if let lastIdx = current.items.lastIndex(where: {
      if case .assistant = $0 { return true }
      return false
    }), case .assistant(let id, let agent, var segments, _, let createdAt) = current.items[lastIdx] {
      for idx in segments.indices {
        if case .approval(let sid, let req, nil, false) = segments[idx] {
          segments[idx] = .approval(id: sid, request: req, decision: .deny, expired: false)
        } else if case .tool(let tid, let cid, let name, let title, let args, let out, .running, let exp, let url, let shot) = segments[idx] {
          segments[idx] = .tool(id: tid, callID: cid, name: name, title: title, argumentsPreview: args,
                                outputPreview: out ?? "Stopped", status: .failed, expanded: exp,
                                openedURL: url, screenshotPath: shot)
        }
      }
      current.items[lastIdx] = .assistant(id: id, agent: agent, segments: segments, status: .stopped, createdAt: createdAt)
      transcripts[threadID] = current
    }
    let now = services?.actions.clock() ?? Date()
    services?.library.updateAgentThread(threadID) { thread in
      if !runtime.ownsTranscriptPersistence {
        thread.state = .idle
        thread.runID = nil
        thread.pendingRequest = nil
      }
      thread.lastActivityAt = now
    }
    persistImmediately(threadID: threadID)
    notifyObservers(threadID: threadID)
  }

  private func expirePendingApprovalsIfNeeded(_ loaded: LocalAgentTranscript, thread: AgentThread) -> LocalAgentTranscript {
    guard thread.state == .idle else { return loaded }
    var copy = loaded
    for itemIndex in copy.items.indices {
      guard case .assistant(let id, let agent, var segments, var status, let createdAt) = copy.items[itemIndex] else { continue }
      for segIndex in segments.indices {
        if case .approval(let sid, let req, nil, false) = segments[segIndex] {
          segments[segIndex] = .approval(id: sid, request: req, decision: nil, expired: true)
        }
      }
      if status == .streaming { status = .stopped }
      copy.items[itemIndex] = .assistant(id: id, agent: agent, segments: segments, status: status, createdAt: createdAt)
    }
    return copy
  }

  private func mutateAssistantItem(threadID: UUID, itemID: UUID, _ body: (inout [LocalAssistantSegment], inout LocalAnswerStatus) -> Void) {
    var current = transcript(for: threadID)
    guard let idx = current.items.firstIndex(where: { $0.id == itemID }),
          case .assistant(let id, let agent, var segments, var status, let createdAt) = current.items[idx] else { return }
    body(&segments, &status)
    current.items[idx] = .assistant(id: id, agent: agent, segments: segments, status: status, createdAt: createdAt)
    transcripts[threadID] = current
  }

  private func mutateSegment(threadID: UUID, segmentID: UUID, _ transform: (LocalAssistantSegment) -> LocalAssistantSegment) {
    var current = transcript(for: threadID)
    for itemIndex in current.items.indices {
      guard case .assistant(let id, let agent, var segments, let status, let createdAt) = current.items[itemIndex] else { continue }
      if let segIndex = segments.firstIndex(where: { $0.id == segmentID }) {
        segments[segIndex] = transform(segments[segIndex])
        current.items[itemIndex] = .assistant(id: id, agent: agent, segments: segments, status: status, createdAt: createdAt)
        transcripts[threadID] = current
        persistImmediately(threadID: threadID)
        notifyObservers(threadID: threadID)
        return
      }
    }
  }

  private func scheduleThrottledPersist(threadID: UUID) {
    guard flushTasks[threadID] == nil else { return }
    flushTasks[threadID] = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 1_500_000_000)
      guard let self else { return }
      self.flushTasks[threadID] = nil
      self.persistImmediately(threadID: threadID)
    }
  }

  private func persistImmediately(threadID: UUID) {
    flushTasks[threadID]?.cancel()
    flushTasks[threadID] = nil
    guard !runtime.ownsTranscriptPersistence else { return }
    guard !readOnlyThreads.contains(threadID), isLocalThreadID(threadID) else { return }
    guard let current = transcripts[threadID], let encoded = current.encoded() else { return }
    services?.library.updateAgentThread(threadID) { thread in
      thread.transcript = encoded
    }
  }

  private func postVoiceOverAnnouncement(_ text: String, priority: NSAccessibilityPriorityLevel) {
    guard NSWorkspace.shared.isVoiceOverEnabled, let app = NSApp else { return }
    NSAccessibility.post(
      element: app as Any,
      notification: .announcementRequested,
      userInfo: [.announcement: text, .priority: priority.rawValue]
    )
  }
}
