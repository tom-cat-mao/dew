import Foundation

/// What a local agent runtime is doing now.
public enum LocalAgentRunState: String, Codable, Sendable, Equatable {
  case idle
  case starting
  case running
  case waitingForApproval
  case waitingForPerson
  case stopping
  case suspended
  case canceled
  case failed
}

/// How a dsh session (and a pi run in a stricter tier) may touch the Mac. dsh's ACP permission preset is fixed at
/// session start; changing it starts a new session.
public enum LocalAgentPermissionTier: String, Codable, Sendable, Hashable, CaseIterable {
  case readOnly = "read-only"
  case workspaceWrite = "workspace-write"
  case dangerFullAccess = "danger-full-access"

  /// The value dsh reads from `DSH_PERMISSION_MODE`.
  public var dshPermissionMode: String { rawValue }

  public var displayName: String {
    switch self {
    case .readOnly: return "Read only"
    case .workspaceWrite: return "Working folder"
    case .dangerFullAccess: return "Your pi/dsh config"
    }
  }
}

/// Whether pi keeps the person's extensions and skills or runs a deterministic clean tool set.
public enum LocalAgentPiConfigMode: String, Codable, Sendable, Hashable {
  case user
  case clean
}

public enum LocalTurnStopReason: String, Codable, Sendable, Equatable {
  case completed
  case canceled
  case maxTokens
  case refusal
  case failed
  case interrupted
}

public enum LocalToolStatus: String, Codable, Sendable, Equatable {
  case pending
  case awaitingApproval
  case running
  case completed
  case failed
  case canceled
}

public enum LocalAgentImageSource: String, Codable, Sendable, Equatable {
  case toolResult
  case prompt
}

/// An image carried by a runtime event. Live events may include base64 `data`; persisted transcripts keep a path or
/// a short preview, never a large base64 payload.
public struct LocalAgentImage: Codable, Equatable, Sendable {
  public var mimeType: String
  public var dataBase64: String?
  public var path: String?
  public var width: Int?
  public var height: Int?

  public init(mimeType: String, dataBase64: String? = nil, path: String? = nil, width: Int? = nil, height: Int? = nil) {
    self.mimeType = mimeType
    self.dataBase64 = dataBase64
    self.path = path
    self.width = width
    self.height = height
  }
}

public struct LocalToolCall: Codable, Equatable, Sendable {
  public var toolCallID: String
  public var name: String
  public var input: JSONValue?
  public var status: LocalToolStatus
  public var resultPreview: String?
  public var images: [LocalAgentImage]
  public var isError: Bool?
  public var durationMs: Int?

  public init(toolCallID: String, name: String, input: JSONValue? = nil, status: LocalToolStatus = .running,
              resultPreview: String? = nil, images: [LocalAgentImage] = [], isError: Bool? = nil, durationMs: Int? = nil) {
    self.toolCallID = toolCallID
    self.name = name
    self.input = input
    self.status = status
    self.resultPreview = resultPreview
    self.images = images
    self.isError = isError
    self.durationMs = durationMs
  }
}

public struct LocalApprovalOption: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable, Equatable {
    case allowOnce
    case allowSession
    case allowAlways
    case reject
    case other
  }

  public var id: String
  public var title: String
  public var kind: Kind

  public init(id: String, title: String, kind: Kind) {
    self.id = id
    self.title = title
    self.kind = kind
  }
}

public struct LocalApprovalRequest: Codable, Equatable, Sendable, Identifiable {
  public var id: String
  public var toolCallID: String?
  public var toolName: String?
  public var input: JSONValue?
  /// Stable identity of the exact tool call (tool name and canonical arguments), so "Always allow" can never cover
  /// another invocation with the same tool name and different arguments.
  public var actionIdentity: String?
  public var title: String
  public var message: String?
  public var options: [LocalApprovalOption]
  public var createdAt: Date

  public init(id: String, toolCallID: String? = nil, toolName: String? = nil, input: JSONValue? = nil,
              actionIdentity: String? = nil, title: String, message: String? = nil,
              options: [LocalApprovalOption], createdAt: Date = Date()) {
    self.id = id
    self.toolCallID = toolCallID
    self.toolName = toolName
    self.input = input
    self.actionIdentity = actionIdentity
    self.title = title
    self.message = message
    self.options = options
    self.createdAt = createdAt
  }
}

public enum LocalApprovalIdentity {
  /// A deterministic identity for the exact action: tool name plus canonical JSON arguments.
  public static func make(toolName: String, input: JSONValue?) -> String {
    let arguments = input.map { String(decoding: $0.encodedLine(), as: UTF8.self) } ?? "null"
    return toolName + "|" + arguments
  }
}

/// The person's answer to a tool/permission request. The runtime never answers one on the person's behalf.
public enum LocalApprovalDecision: Codable, Equatable, Sendable {
  case allowOnce
  case allowSession
  case allowAlways
  case reject
  case cancel
  case selected(String)

  public var allows: Bool {
    switch self {
    case .allowOnce, .allowSession, .allowAlways: return true
    case .reject, .cancel, .selected: return false
    }
  }
}

public struct LocalTokenUsage: Codable, Equatable, Sendable {
  public var inputTokens: Int?
  public var outputTokens: Int?
  public var cacheReadTokens: Int?
  public var cacheWriteTokens: Int?
  public var reasoningTokens: Int?
  public var totalTokens: Int?
  public var contextUsed: Int?
  public var contextSize: Int?

  public init(inputTokens: Int? = nil, outputTokens: Int? = nil, cacheReadTokens: Int? = nil,
              cacheWriteTokens: Int? = nil, reasoningTokens: Int? = nil, totalTokens: Int? = nil,
              contextUsed: Int? = nil, contextSize: Int? = nil) {
    self.inputTokens = inputTokens
    self.outputTokens = outputTokens
    self.cacheReadTokens = cacheReadTokens
    self.cacheWriteTokens = cacheWriteTokens
    self.reasoningTokens = reasoningTokens
    self.totalTokens = totalTokens
    self.contextUsed = contextUsed
    self.contextSize = contextSize
  }
}

public struct LocalAgentError: Codable, Equatable, Sendable {
  public var code: String?
  public var message: String
  public var retryable: Bool

  public init(_ message: String, code: String? = nil, retryable: Bool = true) {
    self.code = code
    self.message = message
    self.retryable = retryable
  }
}

public struct LocalAgentConfigChoice: Codable, Equatable, Sendable {
  public var value: String
  public var name: String
  public var group: String?

  public init(value: String, name: String, group: String? = nil) {
    self.value = value
    self.name = name
    self.group = group
  }
}

/// One configurable option advertised by a runtime (`model`, `reasoning_effort`, ...). Values are opaque strings from
/// the runtime, stored and sent back verbatim.
public struct LocalAgentConfigOption: Codable, Equatable, Sendable {
  public var id: String
  public var name: String?
  public var category: String?
  public var type: String?
  public var currentValue: String?
  public var choices: [LocalAgentConfigChoice]

  public init(id: String, name: String? = nil, category: String? = nil, type: String? = nil,
              currentValue: String? = nil, choices: [LocalAgentConfigChoice] = []) {
    self.id = id
    self.name = name
    self.category = category
    self.type = type
    self.currentValue = currentValue
    self.choices = choices
  }
}

/// The persisted recovery handle of a chat's runtime session: where it ran, which model/effort it used, the permission
/// tier pinned for dsh, and the runtime's own session file/id for resuming context.
public struct LocalAgentSessionRecord: Codable, Equatable, Hashable, Sendable {
  public var agent: InAppAgentKind
  public var cwd: String
  public var model: String?
  public var thinking: String?
  public var permissionTier: LocalAgentPermissionTier?
  public var piSessionFile: String?
  public var piSessionID: String?
  public var dshSessionID: String?

  public init(agent: InAppAgentKind, cwd: String, model: String? = nil, thinking: String? = nil,
              permissionTier: LocalAgentPermissionTier? = nil, piSessionFile: String? = nil,
              piSessionID: String? = nil, dshSessionID: String? = nil) {
    self.agent = agent
    self.cwd = cwd
    self.model = model
    self.thinking = thinking
    self.permissionTier = permissionTier
    self.piSessionFile = piSessionFile
    self.piSessionID = piSessionID
    self.dshSessionID = dshSessionID
  }

  public var identifier: String? {
    switch agent {
    case .pi: return piSessionFile ?? piSessionID
    case .dsh: return dshSessionID
    }
  }
}

public struct LocalAgentPrompt: Equatable, Sendable {
  public var turnID: UUID?
  public var text: String
  public var images: [LocalAgentImage]

  public init(text: String, images: [LocalAgentImage] = [], turnID: UUID? = nil) {
    self.turnID = turnID
    self.text = text
    self.images = images
  }
}

public enum LocalAgentSendBehavior: Sendable {
  case prompt
  case steer
  case followUp
}

/// The normalized events every runtime adapter emits. The UI/reducer depends only on these, never on pi or ACP wire
/// records directly.
public enum LocalAgentEvent: Equatable, Sendable {
  case state(LocalAgentRunState)
  case turnStarted(turnID: UUID)
  case textDelta(String)
  case reasoningDelta(String)
  case toolStarted(LocalToolCall)
  case toolUpdated(LocalToolCall)
  case toolFinished(LocalToolCall)
  case approvalRequested(LocalApprovalRequest)
  case approvalResolved(requestID: String, decision: LocalApprovalDecision)
  case usage(LocalTokenUsage)
  case error(LocalAgentError)
  case notice(String)
  case turnFinished(turnID: UUID?, stopReason: LocalTurnStopReason, error: String?)
  case sessionChanged(LocalAgentSessionRecord)
  case configOptionsChanged([LocalAgentConfigOption])
  case processExited(exitCode: Int32?, signal: Int32?)
}

/// A read-only snapshot the UI can render without reaching into a runtime.
public struct LocalAgentRunSnapshot: Equatable, Sendable {
  public var run: InAppAgentRun
  public var state: LocalAgentRunState
  public var session: LocalAgentSessionRecord?
  public var transcript: LocalChatTranscript
  public var pendingApproval: LocalApprovalRequest?
  public var configOptions: [LocalAgentConfigOption]
  public var notice: String?

  public init(run: InAppAgentRun, state: LocalAgentRunState, session: LocalAgentSessionRecord? = nil,
              transcript: LocalChatTranscript, pendingApproval: LocalApprovalRequest? = nil,
              configOptions: [LocalAgentConfigOption] = [], notice: String? = nil) {
    self.run = run
    self.state = state
    self.session = session
    self.transcript = transcript
    self.pendingApproval = pendingApproval
    self.configOptions = configOptions
    self.notice = notice
  }
}

public enum LocalAgentRuntimeError: Error, LocalizedError, Equatable, Sendable {
  case executableNotFound(String)
  case launchFailed(String)
  case notRunning
  case handshakeTimedOut(String)
  case requestFailed(String)
  case invalidResponse(String)
  case unsupported(String)
  case processExited(String)

  public var errorDescription: String? {
    switch self {
    case .executableNotFound(let name):
      return "\(name) isn't installed or isn't on your login PATH. Install it or set its path in Local agents settings."
    case .launchFailed(let message): return message
    case .notRunning: return "The local agent isn't running."
    case .handshakeTimedOut(let message): return message
    case .requestFailed(let message): return message
    case .invalidResponse(let message): return "The local agent sent an invalid response: \(message)"
    case .unsupported(let message): return message
    case .processExited(let message): return message
    }
  }
}
