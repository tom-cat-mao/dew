import AppKit
import Foundation

/// Which local agent binary/runtime powers a chat thread.
enum LocalAgentKind: String, Codable, CaseIterable, Sendable {
  case pi
  case dsh

  var displayName: String {
    switch self {
    case .pi: return "pi"
    case .dsh: return "dsh"
    }
  }

  var iconSymbol: String {
    switch self {
    case .pi: return "apple.terminal.fill"
    case .dsh: return "terminal.fill"
    }
  }
}

/// File-access tier for a local agent session.
enum LocalAgentFileAccess: String, Codable, CaseIterable, Sendable {
  case workspace
  case readOnly
  case noSandbox

  var displayName: String {
    switch self {
    case .workspace: return "Workspace files"
    case .readOnly: return "Read only"
    case .noSandbox: return "No sandbox"
    }
  }

  var subtitle: String {
    switch self {
    case .workspace: return "Read and edit inside the working folder"
    case .readOnly: return "Read files without modifying them"
    case .noSandbox: return "Unrestricted file and command access"
    }
  }
}

/// Reasoning/thinking depth advertised to the runtime.
enum LocalAgentThinkingLevel: String, Codable, CaseIterable, Sendable {
  case agentDefault = "default"
  case off
  case low
  case medium
  case high

  var displayName: String {
    switch self {
    case .agentDefault: return "Agent's default"
    case .off: return "Off"
    case .low: return "Low"
    case .medium: return "Medium"
    case .high: return "High"
    }
  }
}

/// A model option advertised by a local agent runtime.
struct LocalAgentModelOption: Codable, Equatable, Sendable {
  var id: String
  var title: String
  var supportsImages: Bool

  init(id: String, title: String, supportsImages: Bool = true) {
    self.id = id
    self.title = title
    self.supportsImages = supportsImages
  }
}

/// An attachment included with a user prompt.
struct LocalAgentAttachment: Identifiable, Sendable {
  enum Kind: Sendable {
    case picture(url: URL?, thumbnail: CGImage?, name: String)
    case file(url: URL, name: String, detail: String)
  }

  let id: UUID
  let kind: Kind

  init(id: UUID = UUID(), kind: Kind) {
    self.id = id
    self.kind = kind
  }

  var displayName: String {
    switch kind {
    case .picture(_, _, let name): return name
    case .file(_, let name, _): return name
    }
  }
}

/// Input payload passed from `LocalAgentStore` to `LocalAgentRuntime.startRun`.
struct LocalAgentSendRequest: Sendable {
  var threadID: UUID
  var agent: LocalAgentKind
  var text: String
  var attachments: [LocalAgentAttachment]
  var workingFolder: URL
  var fileAccess: LocalAgentFileAccess
  var modelID: String?
  var thinking: LocalAgentThinkingLevel
  var sessionID: String?
}

/// Lifecycle state of a single tool invocation row.
enum LocalAgentToolStatus: String, Codable, Equatable, Sendable {
  case running
  case completed
  case failed
}

/// Category of an inline approval prompt requested by the runtime.
enum LocalAgentApprovalKind: String, Codable, Equatable, Sendable {
  case command
  case fileEdit
  case tool
}

/// An inline approval request emitted by a local agent runtime.
struct LocalAgentApprovalRequest: Identifiable, Codable, Equatable, Sendable {
  var id: UUID
  var runID: UUID
  var kind: LocalAgentApprovalKind
  var title: String
  var detail: String
  var lines: [String]
  var toolName: String
  /// Exact tool + canonical arguments identity; always/chat allow keys use this, never just the tool name.
  var actionIdentity: String?
  var allowsChatScope: Bool
  var allowsAlwaysScope: Bool

  init(id: UUID = UUID(), runID: UUID, kind: LocalAgentApprovalKind, title: String, detail: String,
       lines: [String] = [], toolName: String, actionIdentity: String? = nil,
       allowsChatScope: Bool = true, allowsAlwaysScope: Bool = true) {
    self.id = id
    self.runID = runID
    self.kind = kind
    self.title = title
    self.detail = detail
    self.lines = lines
    self.toolName = toolName
    self.actionIdentity = actionIdentity
    self.allowsChatScope = allowsChatScope
    self.allowsAlwaysScope = allowsAlwaysScope
  }
}

/// User decision for an inline approval card.
enum LocalAgentApprovalDecision: String, Codable, Equatable, Sendable {
  case allowOnce
  case allowForChat
  case allowAlways
  case deny

  var summaryText: String {
    switch self {
    case .allowOnce: return "Allowed once"
    case .allowForChat: return "Allowed for this chat"
    case .allowAlways: return "Always allowed"
    case .deny: return "Not allowed"
    }
  }
}

/// Normalized streaming and lifecycle events from a `LocalAgentRuntime` into `LocalAgentStore`.
enum LocalAgentRuntimeEvent: Sendable {
  case started(runID: UUID, sessionID: String?)
  case modelCatalog(agent: LocalAgentKind, models: [LocalAgentModelOption])
  case thinkingDelta(runID: UUID, text: String)
  case textDelta(runID: UUID, text: String)
  case toolStarted(runID: UUID, callID: String, name: String, title: String, argumentsPreview: String?)
  case toolUpdated(runID: UUID, callID: String, status: LocalAgentToolStatus, outputPreview: String?,
                   openedURL: URL?, screenshotPath: String?)
  case approvalRequested(LocalAgentApprovalRequest)
  case error(runID: UUID, message: String, recoverable: Bool, nextStep: String?)
  case settled(runID: UUID, stopped: Bool)
}

/// Narrow UI-facing adapter contract for connecting a real Pi/Dsh backend or a fake test runtime.
@MainActor
protocol LocalAgentRuntime: AnyObject {
  /// True when the runtime's backing service owns `AgentThread.transcript` persistence (e.g. `LocalAgentService`).
  var ownsTranscriptPersistence: Bool { get }

  /// Returns currently known models for `agent` (empty until discovered or cached).
  func availableModels(for agent: LocalAgentKind) -> [LocalAgentModelOption]

  /// Starts a turn for `request` and delivers normalized events to `onEvent` on the main actor.
  func startRun(_ request: LocalAgentSendRequest, onEvent: @escaping @MainActor (LocalAgentRuntimeEvent) -> Void) -> UUID

  /// Requests cancellation of an active run.
  func stopRun(threadID: UUID, runID: UUID)

  /// Delivers the user's decision for a pending approval request.
  func resolveApproval(threadID: UUID, requestID: UUID, decision: LocalAgentApprovalDecision)

  /// Updates the selected model for future turns in `threadID`.
  func setModel(_ modelID: String?, for threadID: UUID)

  /// Updates the selected thinking level for future turns in `threadID`.
  func setThinking(_ level: LocalAgentThinkingLevel, for threadID: UUID)

  /// Syncs per-thread draft/config metadata (agent, working folder, file access, model, thinking) to the backend.
  func configureThread(_ threadID: UUID, agent: LocalAgentKind, workingFolder: URL,
                       fileAccess: LocalAgentFileAccess, modelID: String?, thinking: LocalAgentThinkingLevel)

  /// Releases runtime resources associated with `threadID` (e.g. on archive/delete).
  func disposeThread(_ threadID: UUID)
}

extension LocalAgentRuntime {
  var ownsTranscriptPersistence: Bool { false }

  func configureThread(_ threadID: UUID, agent: LocalAgentKind, workingFolder: URL,
                       fileAccess: LocalAgentFileAccess, modelID: String?, thinking: LocalAgentThinkingLevel) {}
}
