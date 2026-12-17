import DewCore
import Foundation

/// Persisted attachment metadata stored inside `AgentThread.transcript`.
struct LocalChatAttachmentRecord: Codable, Equatable, Sendable {
  enum Kind: String, Codable, Sendable {
    case picture
    case file
  }

  var id: UUID
  var kind: Kind
  var name: String
  var detail: String
  var path: String?
}

/// Completion state of an assistant turn.
enum LocalAnswerStatus: String, Codable, Equatable, Sendable {
  case streaming
  case completed
  case stopped
  case failed
}

/// One structured segment inside an assistant turn.
enum LocalAssistantSegment: Identifiable, Codable, Equatable, Sendable {
  case reasoning(id: UUID, text: String, collapsed: Bool)
  case markdown(id: UUID, text: String)
  case tool(id: UUID, callID: String, name: String, title: String, argumentsPreview: String?,
            outputPreview: String?, status: LocalAgentToolStatus, expanded: Bool,
            openedURL: URL?, screenshotPath: String?)
  case approval(id: UUID, request: LocalAgentApprovalRequest, decision: LocalAgentApprovalDecision?, expired: Bool)
  case error(id: UUID, message: String, nextStep: String?, recoverable: Bool)

  var id: UUID {
    switch self {
    case .reasoning(let id, _, _),
         .markdown(let id, _),
         .tool(let id, _, _, _, _, _, _, _, _, _),
         .approval(let id, _, _, _),
         .error(let id, _, _, _):
      return id
    }
  }
}

/// One top-level item in a local agent chat transcript.
enum LocalChatItem: Identifiable, Codable, Equatable, Sendable {
  case user(id: UUID, text: String, attachments: [LocalChatAttachmentRecord], createdAt: Date)
  case assistant(id: UUID, agent: LocalAgentKind, segments: [LocalAssistantSegment],
                 status: LocalAnswerStatus, createdAt: Date)
  case notice(id: UUID, text: String, createdAt: Date)

  var id: UUID {
    switch self {
    case .user(let id, _, _, _),
         .assistant(let id, _, _, _, _),
         .notice(let id, _, _):
      return id
    }
  }
}

/// Per-thread configuration metadata persisted with the transcript.
struct LocalChatMeta: Codable, Equatable, Sendable {
  var agent: LocalAgentKind
  var modelID: String?
  var thinking: LocalAgentThinkingLevel
  var workingFolderPath: String
  var fileAccess: LocalAgentFileAccess
  var sessionID: String?

  init(agent: LocalAgentKind = .pi,
       modelID: String? = nil,
       thinking: LocalAgentThinkingLevel = .medium,
       workingFolderPath: String = NSHomeDirectory(),
       fileAccess: LocalAgentFileAccess = .workspace,
       sessionID: String? = nil) {
    self.agent = agent
    self.modelID = modelID
    self.thinking = thinking
    self.workingFolderPath = workingFolderPath
    self.fileAccess = fileAccess
    self.sessionID = sessionID
  }
}

/// Versioned JSON document stored in `AgentThread.transcript`.
struct LocalAgentTranscript: Codable, Equatable, Sendable {
  static let currentVersion = 1
  static let maxToolPreviewBytes = 4096
  static let maxReasoningBytes = 32768

  var version: Int
  var meta: LocalChatMeta
  var items: [LocalChatItem]

  init(version: Int = Self.currentVersion, meta: LocalChatMeta = LocalChatMeta(), items: [LocalChatItem] = []) {
    self.version = version
    self.meta = meta
    self.items = items
  }

  var hasUserTurns: Bool {
    items.contains {
      if case .user = $0 { return true }
      return false
    }
  }

  func encoded() -> String? {
    let trimmed = bounded()
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    guard let data = try? encoder.encode(trimmed) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func decode(_ raw: String?) -> LocalAgentTranscript? {
    guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8) else { return nil }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    if let parsed = try? decoder.decode(LocalAgentTranscript.self, from: data),
       parsed.version == currentVersion {
      return parsed
    }
    if case .decoded(let chat) = LocalChatTranscript.decodeResult(raw) {
      return from(chat)
    }
    return nil
  }

  /// Converts `DewCore.LocalChatTranscript` (persisted by `LocalAgentService`) into the UI's `LocalAgentTranscript`.
  static func from(_ chat: LocalChatTranscript) -> LocalAgentTranscript {
    let agent = chat.meta.agent.uiKind
    let meta = LocalChatMeta(
      agent: agent,
      modelID: chat.meta.model ?? chat.meta.session?.model,
      thinking: LocalAgentThinkingLevel.from(inApp: chat.meta.thinking ?? chat.meta.session?.thinking),
      workingFolderPath: chat.meta.cwd ?? chat.meta.session?.cwd ?? NSHomeDirectory(),
      fileAccess: (chat.meta.fileAccess ?? chat.meta.session?.permissionTier)?.uiFileAccess ?? .noSandbox,
      sessionID: chat.meta.sessionId ?? chat.meta.session?.identifier
    )
    var items: [LocalChatItem] = []
    for turn in chat.turns {
      let qDate = turn.question.createdAt ?? chat.meta.createdAt
      let attachments = turn.question.attachments.map { att in
        let isImage = att.mimeType?.hasPrefix("image/") == true
        return LocalChatAttachmentRecord(
          id: att.id,
          kind: isImage ? .picture : .file,
          name: att.name,
          detail: isImage ? "Image" : (att.byteCount.map { "\($0) bytes" } ?? "File"),
          path: att.path
        )
      }
      items.append(.user(id: UUID(), text: turn.question.text, attachments: attachments, createdAt: qDate))

      let status: LocalAnswerStatus = switch turn.answer.status {
      case .streaming: .streaming
      case .done: .completed
      case .canceled, .interrupted: .stopped
      case .error: .failed
      }
      let segments: [LocalAssistantSegment] = turn.answer.blocks.map { block in
        switch block {
        case .reasoning(let id, let text):
          return .reasoning(id: id, text: text, collapsed: true)
        case .text(let id, let text):
          return .markdown(id: id, text: text)
        case .tool(let tool):
          let toolStatus: LocalAgentToolStatus = switch tool.status {
          case .pending, .awaitingApproval, .running: .running
          case .completed: .completed
          case .failed, .canceled: .failed
          }
          let args = tool.input.flatMap { value -> String? in
            guard let d = try? JSONEncoder().encode(value) else { return nil }
            return String(data: d, encoding: .utf8)
          }
          let openedURL: URL? = if case .object(let obj) = tool.input, case .string(let raw) = obj["url"] {
            URL(string: raw)
          } else {
            nil
          }
          return .tool(id: UUID(), callID: tool.toolCallID, name: tool.name, title: tool.name,
                       argumentsPreview: args, outputPreview: tool.resultPreview,
                       status: toolStatus, expanded: false, openedURL: openedURL,
                       screenshotPath: tool.images.first?.path)
        case .approval(let app):
          let uiDecision: LocalAgentApprovalDecision? = switch app.decision {
          case .allowOnce: .allowOnce
          case .allowSession: .allowForChat
          case .allowAlways: .allowAlways
          case .reject, .cancel, .selected: .deny
          case nil: nil
          }
          let req = LocalAgentApprovalRequest(id: UUID(), runID: turn.id, kind: .tool, title: app.title,
                                              detail: app.message ?? "", toolName: app.title)
          return .approval(id: UUID(), request: req, decision: uiDecision,
                           expired: uiDecision == nil && status != .streaming)
        case .ask(let ask):
          let body = "**Question:** \(ask.question)" + (ask.answer.map { "\n\n\($0)" } ?? "")
          return .markdown(id: UUID(), text: body)
        case .error(let err):
          return .error(id: UUID(), message: err.message, nextStep: nil, recoverable: err.retryable)
        }
      }
      items.append(.assistant(id: turn.id, agent: agent, segments: segments, status: status, createdAt: qDate))
    }
    return LocalAgentTranscript(version: currentVersion, meta: meta, items: items)
  }

  /// Clips oversized tool outputs and reasoning blocks before persisting.
  func bounded() -> LocalAgentTranscript {
    var copy = self
    copy.items = items.map { item in
      guard case .assistant(let id, let agent, let segments, let status, let createdAt) = item else { return item }
      let clippedSegments = segments.map { segment -> LocalAssistantSegment in
        switch segment {
        case .reasoning(let sid, let text, let collapsed):
          return .reasoning(id: sid, text: Self.clip(text, maxBytes: Self.maxReasoningBytes), collapsed: collapsed)
        case .tool(let sid, let callID, let name, let title, let args, let out, let st, let expanded, let url, let shot):
          return .tool(id: sid, callID: callID, name: name, title: title,
                       argumentsPreview: args.map { Self.clip($0, maxBytes: Self.maxToolPreviewBytes) },
                       outputPreview: out.map { Self.clip($0, maxBytes: Self.maxToolPreviewBytes) },
                       status: st, expanded: expanded, openedURL: url, screenshotPath: shot)
        default:
          return segment
        }
      }
      return .assistant(id: id, agent: agent, segments: clippedSegments, status: status, createdAt: createdAt)
    }
    return copy
  }

  private static func clip(_ string: String, maxBytes: Int) -> String {
    guard string.utf8.count > maxBytes else { return string }
    let prefixData = Data(string.utf8.prefix(maxBytes))
    let prefix = String(decoding: prefixData, as: UTF8.self)
    return prefix + "\n[truncated]"
  }
}
