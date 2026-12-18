import AppKit
import DewCore
import Foundation

/// Narrow adapter from `AppServices.localAgents` (`LocalAgentService`) to the UI's `LocalAgentRuntime` protocol.
@MainActor
final class LocalAgentServiceRuntime: LocalAgentRuntime {
  private final class ActiveBridgeRun {
    let threadID: UUID
    let runID: UUID
    let agent: LocalAgentKind
    let onEvent: @MainActor (LocalAgentRuntimeEvent) -> Void
    var approvalIDs: [UUID: String] = [:]
    var emittedError = false
    var settled = false
    var starting = true

    init(threadID: UUID, runID: UUID, agent: LocalAgentKind,
         onEvent: @escaping @MainActor (LocalAgentRuntimeEvent) -> Void) {
      self.threadID = threadID
      self.runID = runID
      self.agent = agent
      self.onEvent = onEvent
    }
  }

  private unowned let service: LocalAgentService
  private weak var services: AppServices?
  private var activeRuns: [UUID: ActiveBridgeRun] = [:]
  private var cancellations: [UUID: Task<Void, Never>] = [:]
  private var discoveredModels: [LocalAgentKind: [LocalAgentModelOption]] = [:]

  var ownsTranscriptPersistence: Bool { true }

  init(service: LocalAgentService, services: AppServices? = nil) {
    self.service = service
    self.services = services
    hookEvents()
  }

  func availableModels(for agent: LocalAgentKind) -> [LocalAgentModelOption] {
    var models = discoveredModels[agent] ?? []
    if let configured = service.preferences.model(for: agent.inAppKind),
       !configured.isEmpty,
       !models.contains(where: { $0.id == configured }) {
      models.insert(LocalAgentModelOption(id: configured, title: configured, supportsImages: true), at: 0)
    }
    return models
  }

  func startRun(_ request: LocalAgentSendRequest,
                onEvent: @escaping @MainActor (LocalAgentRuntimeEvent) -> Void) -> UUID {
    hookEvents()
    let runID = UUID()
    let bridge = ActiveBridgeRun(threadID: request.threadID, runID: runID, agent: request.agent, onEvent: onEvent)
    activeRuns[request.threadID] = bridge
    let priorCancellation = cancellations.removeValue(forKey: request.threadID)

    service.configureThread(
      request.threadID,
      agent: request.agent.inAppKind,
      cwd: request.workingFolder.path,
      fileAccess: request.fileAccess.permissionTier,
      model: request.modelID,
      modelSpecified: true,
      thinking: request.thinking.inAppThinking,
      thinkingSpecified: true
    )

    let prepared = Self.prepareAttachments(request.attachments, baseText: request.text)
    let page = currentPageContext()

    Task { @MainActor [weak self] in
      guard let self else { return }
      if let priorCancellation { await priorCancellation.value }
      guard let current = self.activeRuns[request.threadID], current.runID == runID, !current.settled else { return }
      current.starting = false
      do {
        _ = try await self.service.send(
          threadID: request.threadID,
          text: prepared.promptText,
          attachments: prepared.attachments,
          page: page,
          images: prepared.images,
          behavior: .prompt
        )
        guard let current = self.activeRuns[request.threadID], current.runID == runID else { return }
        let sessionID = self.service.snapshot(for: request.threadID)?.session?.identifier
        current.onEvent(.started(runID: runID, sessionID: sessionID))
      } catch {
        guard let current = self.activeRuns[request.threadID], current.runID == runID, !current.settled else { return }
        current.settled = true
        self.activeRuns.removeValue(forKey: request.threadID)
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        current.onEvent(.error(runID: runID, message: message, recoverable: true, nextStep: Self.nextStep(for: error)))
        current.onEvent(.settled(runID: runID, stopped: false))
      }
    }

    return runID
  }

  func stopRun(threadID: UUID, runID: UUID) {
    guard let current = activeRuns[threadID], current.runID == runID else { return }
    current.settled = true
    activeRuns.removeValue(forKey: threadID)
    cancellations[threadID] = Task { @MainActor [weak self] in
      await self?.service.cancel(threadID: threadID)
    }
  }

  func resolveApproval(threadID: UUID, requestID: UUID, decision: LocalAgentApprovalDecision) {
    guard let current = activeRuns[threadID], !current.settled,
          let wireID = current.approvalIDs.removeValue(forKey: requestID) else { return }
    let mapped = decision.inAppDecision
    Task { @MainActor [weak self] in
      await self?.service.respondToApproval(threadID: threadID, requestID: wireID, decision: mapped)
    }
  }

  func setModel(_ modelID: String?, for threadID: UUID) {
    service.configureThread(threadID, model: modelID, modelSpecified: true)
  }

  func setThinking(_ level: LocalAgentThinkingLevel, for threadID: UUID) {
    service.configureThread(threadID, thinking: level.inAppThinking, thinkingSpecified: true)
  }

  func configureThread(_ threadID: UUID, agent: LocalAgentKind, workingFolder: URL,
                       fileAccess: LocalAgentFileAccess, modelID: String?, thinking: LocalAgentThinkingLevel) {
    service.configureThread(
      threadID,
      agent: agent.inAppKind,
      cwd: workingFolder.path,
      fileAccess: fileAccess.permissionTier,
      model: modelID,
      modelSpecified: true,
      thinking: thinking.inAppThinking,
      thinkingSpecified: true
    )
  }

  func disposeThread(_ threadID: UUID) {
    activeRuns.removeValue(forKey: threadID)
    let exists = services?.library.agentThread(threadID) != nil
    Task { @MainActor [weak self] in
      await self?.service.stop(threadID: threadID, delete: !exists)
    }
  }

  // MARK: - Event Bridge

  private func hookEvents() {
    service.onEvent = { [weak self] threadID, event in
      self?.handleServiceEvent(event, threadID: threadID)
    }
  }

  private func handleServiceEvent(_ event: LocalAgentEvent, threadID: UUID) {
    guard let bridge = activeRuns[threadID], !bridge.settled, !bridge.starting else { return }
    let runID = bridge.runID

    switch event {
    case .state:
      break
    case .turnStarted:
      let sessionID = service.snapshot(for: threadID)?.session?.identifier
      bridge.onEvent(.started(runID: runID, sessionID: sessionID))
    case .sessionChanged(let session):
      bridge.onEvent(.started(runID: runID, sessionID: session.identifier))
    case .configOptionsChanged(let options):
      let models = Self.extractModels(from: options)
      if !models.isEmpty {
        discoveredModels[bridge.agent] = models
        bridge.onEvent(.modelCatalog(agent: bridge.agent, models: models))
      }
    case .reasoningDelta(let delta):
      bridge.onEvent(.thinkingDelta(runID: runID, text: delta))
    case .textDelta(let delta):
      bridge.onEvent(.textDelta(runID: runID, text: delta))
    case .toolStarted(let call):
      bridge.onEvent(.toolStarted(
        runID: runID,
        callID: call.toolCallID,
        name: call.name,
        title: Self.toolTitle(for: call),
        argumentsPreview: call.input.flatMap(Self.formatJSON)
      ))
    case .toolUpdated(let call):
      bridge.onEvent(.toolUpdated(
        runID: runID,
        callID: call.toolCallID,
        status: .running,
        outputPreview: call.resultPreview,
        openedURL: Self.openedURL(for: call),
        screenshotPath: call.images.first?.path
      ))
    case .toolFinished(let call):
      let status: LocalAgentToolStatus = (call.isError == true || call.status == .failed || call.status == .canceled)
        ? .failed : .completed
      bridge.onEvent(.toolUpdated(
        runID: runID,
        callID: call.toolCallID,
        status: status,
        outputPreview: call.resultPreview,
        openedURL: Self.openedURL(for: call),
        screenshotPath: call.images.first?.path
      ))
    case .approvalRequested(let req):
      let approvalID = UUID()
      bridge.approvalIDs[approvalID] = req.id
      let toolName = req.toolName ?? req.title
      let uiReq = LocalAgentApprovalRequest(
        id: approvalID,
        runID: runID,
        kind: Self.approvalKind(toolName: toolName, fallback: req.title),
        title: req.title,
        detail: req.message ?? "",
        lines: [],
        toolName: toolName,
        actionIdentity: req.actionIdentity,
        allowsChatScope: req.options.contains { $0.kind == .allowSession },
        allowsAlwaysScope: req.options.contains { $0.kind == .allowAlways }
      )
      bridge.onEvent(.approvalRequested(uiReq))
    case .approvalResolved(let requestID, _):
      bridge.approvalIDs = bridge.approvalIDs.filter { $0.value != requestID }
    case .usage:
      break
    case .error(let err):
      bridge.emittedError = true
      bridge.onEvent(.error(runID: runID, message: err.message, recoverable: err.retryable, nextStep: nil))
    case .notice:
      break
    case .turnFinished(_, let stopReason, let errorText):
      bridge.settled = true
      bridge.approvalIDs.removeAll()
      activeRuns.removeValue(forKey: threadID)
      if stopReason == .failed, !bridge.emittedError {
        let msg = errorText ?? "The local agent turn failed."
        bridge.onEvent(.error(runID: runID, message: msg, recoverable: true, nextStep: "Retry to send again."))
      }
      let stopped = (stopReason == .canceled || stopReason == .interrupted)
      bridge.onEvent(.settled(runID: runID, stopped: stopped))
    case .processExited(let exitCode, _):
      guard !bridge.settled else { return }
      bridge.settled = true
      bridge.approvalIDs.removeAll()
      activeRuns.removeValue(forKey: threadID)
      let suffix = exitCode.map { " (exit code \($0))" } ?? ""
      bridge.onEvent(.error(runID: runID, message: "The local agent exited\(suffix).", recoverable: true,
                            nextStep: "Retry to start a new session."))
      bridge.onEvent(.settled(runID: runID, stopped: true))
    }
  }

  // MARK: - Helpers

  private func currentPageContext() -> LocalChatTranscript.Page? {
    guard let tab = services?.library.currentWorkspace?.activeTab,
          let url = tab.url,
          tab.dewPage == nil else { return nil }
    return LocalChatTranscript.Page(url: url.absoluteString, title: tab.title)
  }

  private static func extractModels(from options: [LocalAgentConfigOption]) -> [LocalAgentModelOption] {
    guard let modelOpt = options.first(where: { $0.category == "model" || $0.id == "model" }) else { return [] }
    return modelOpt.choices.map { LocalAgentModelOption(id: $0.value, title: $0.name, supportsImages: true) }
  }

  private static func toolTitle(for call: LocalToolCall) -> String {
    if case .object(let object) = call.input {
      for key in ["url", "path", "file", "command", "query"] {
        if case .string(let value) = object[key], !value.isEmpty {
          return "\(call.name): \(value)"
        }
      }
    }
    return call.name
  }

  private static func openedURL(for call: LocalToolCall) -> URL? {
    guard case .object(let object) = call.input,
          case .string(let raw) = object["url"] else { return nil }
    return URL(string: raw)
  }

  private static func approvalKind(toolName: String, fallback: String) -> LocalAgentApprovalKind {
    let lower = (toolName + " " + fallback).lowercased()
    if lower.contains("bash") || lower.contains("command") || lower.contains("shell") { return .command }
    if lower.contains("edit") || lower.contains("write") { return .fileEdit }
    return .tool
  }

  private static func formatJSON(_ value: JSONValue) -> String? {
    guard let data = try? JSONEncoder().encode(value),
          let text = String(data: data, encoding: .utf8) else { return nil }
    return text
  }

  private static func nextStep(for error: Error) -> String? {
    if let serviceError = error as? LocalAgentServiceError, serviceError == .disabled {
      return "Turn on Local agents in Settings › Advanced."
    }
    if let runtimeError = error as? LocalAgentRuntimeError {
      switch runtimeError {
      case .executableNotFound(let name):
        return "Install \(name) or set its path in Settings › Advanced › Local agents."
      case .handshakeTimedOut:
        return "Check that the agent is signed in and try again."
      default:
        return "Retry to try again."
      }
    }
    return "Retry to try again."
  }

  private static func prepareAttachments(_ attachments: [LocalAgentAttachment],
                                         baseText: String) -> (promptText: String,
                                                               attachments: [LocalChatTranscript.Attachment],
                                                               images: [LocalAgentImage]) {
    var records: [LocalChatTranscript.Attachment] = []
    var images: [LocalAgentImage] = []
    var filePaths: [String] = []

    for attachment in attachments {
      switch attachment.kind {
      case .picture(let url, let thumbnail, let name):
        if let url, let data = try? Data(contentsOf: url) {
          let mime = mimeType(for: url)
          images.append(LocalAgentImage(mimeType: mime, dataBase64: data.base64EncodedString(), path: url.path))
          records.append(LocalChatTranscript.Attachment(id: attachment.id, name: name, path: url.path,
                                                        mimeType: mime, byteCount: data.count))
        } else if let thumbnail, let data = pngData(from: thumbnail) {
          images.append(LocalAgentImage(mimeType: "image/png", dataBase64: data.base64EncodedString()))
          records.append(LocalChatTranscript.Attachment(id: attachment.id, name: name, path: nil,
                                                        mimeType: "image/png", byteCount: data.count))
        }
      case .file(let url, let name, _):
        records.append(LocalChatTranscript.Attachment(id: attachment.id, name: name, path: url.path))
        filePaths.append(url.path)
      }
    }

    var promptText = baseText
    if !filePaths.isEmpty {
      let suffix = filePaths.map { "[Attached file: \($0)]" }.joined(separator: "\n")
      promptText = promptText.isEmpty ? suffix : "\(promptText)\n\n\(suffix)"
    }
    return (promptText, records, images)
  }

  private static func mimeType(for url: URL) -> String {
    switch url.pathExtension.lowercased() {
    case "jpg", "jpeg": return "image/jpeg"
    case "webp": return "image/webp"
    case "gif": return "image/gif"
    default: return "image/png"
    }
  }

  private static func pngData(from image: CGImage) -> Data? {
    let rep = NSBitmapImageRep(cgImage: image)
    return rep.representation(using: .png, properties: [:])
  }
}

// MARK: - Type Mapping Helpers

extension LocalAgentKind {
  var inAppKind: InAppAgentKind {
    switch self {
    case .pi: return .pi
    case .dsh: return .dsh
    }
  }
}

extension InAppAgentKind {
  var uiKind: LocalAgentKind {
    switch self {
    case .pi: return .pi
    case .dsh: return .dsh
    }
  }
}

extension LocalAgentFileAccess {
  var permissionTier: LocalAgentPermissionTier {
    switch self {
    case .readOnly: return .readOnly
    case .workspace: return .workspaceWrite
    case .noSandbox: return .dangerFullAccess
    }
  }
}

extension LocalAgentPermissionTier {
  var uiFileAccess: LocalAgentFileAccess {
    switch self {
    case .readOnly: return .readOnly
    case .workspaceWrite: return .workspace
    case .dangerFullAccess: return .noSandbox
    }
  }
}

extension LocalAgentThinkingLevel {
  var inAppThinking: String? {
    switch self {
    case .agentDefault: return nil
    case .off, .low, .medium, .high: return rawValue
    }
  }

  static func from(inApp raw: String?) -> LocalAgentThinkingLevel {
    guard let raw, !raw.isEmpty else { return .agentDefault }
    return LocalAgentThinkingLevel(rawValue: raw.lowercased()) ?? .agentDefault
  }
}

extension LocalAgentApprovalDecision {
  var inAppDecision: LocalApprovalDecision {
    switch self {
    case .allowOnce: return .allowOnce
    case .allowForChat: return .allowSession
    case .allowAlways: return .allowAlways
    case .deny: return .reject
    }
  }
}
