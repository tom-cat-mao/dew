import Foundation

/// The typed transcript of one local chat, stored as versioned JSON in `AgentThread.transcript`. It is Dew's canonical
/// history: pi/dsh session files are only for continuing the runtime's context after a relaunch.
public struct LocalChatTranscript: Codable, Equatable, Sendable {
  public static let formatName = "dew.localChat"
  public static let currentVersion = 1
  public static let maxEncodedBytes = 4 * 1024 * 1024
  public static let maxToolPreviewCharacters = 8 * 1024
  public static let maxReasoningCharacters = 32 * 1024
  public static let maxTextCharacters = 64 * 1024
  public static let maxQuestionCharacters = 32 * 1024
  public static let maxFieldCharacters = 8 * 1024
  public static let maxToolInputCharacters = 8 * 1024
  public static let maxPathCharacters = 4 * 1024
  public static let maxShortFieldCharacters = 512

  public struct Meta: Codable, Equatable, Sendable {
    public var agent: InAppAgentKind
    public var model: String?
    public var thinking: String?
    public var cwd: String?
    public var fileAccess: LocalAgentPermissionTier?
    public var sessionId: String?
    public var createdAt: Date
    public var updatedAt: Date?
    public var session: LocalAgentSessionRecord?

    public init(agent: InAppAgentKind, model: String? = nil, thinking: String? = nil, cwd: String? = nil,
                fileAccess: LocalAgentPermissionTier? = nil, sessionId: String? = nil,
                createdAt: Date = Date(), updatedAt: Date? = nil, session: LocalAgentSessionRecord? = nil) {
      self.agent = agent
      self.model = model
      self.thinking = thinking
      self.cwd = cwd
      self.fileAccess = fileAccess
      self.sessionId = sessionId
      self.createdAt = createdAt
      self.updatedAt = updatedAt
      self.session = session
    }
  }

  public struct Trimmed: Codable, Equatable, Sendable {
    public var turns: Int
    public var toolResults: Int

    public init(turns: Int = 0, toolResults: Int = 0) {
      self.turns = turns
      self.toolResults = toolResults
    }
  }

  public struct Attachment: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var path: String?
    public var mimeType: String?
    public var byteCount: Int?

    public init(id: UUID = UUID(), name: String, path: String? = nil, mimeType: String? = nil, byteCount: Int? = nil) {
      self.id = id
      self.name = name
      self.path = path
      self.mimeType = mimeType
      self.byteCount = byteCount
    }
  }

  public struct Page: Codable, Equatable, Sendable {
    public var url: String
    public var title: String?

    public init(url: String, title: String? = nil) {
      self.url = url
      self.title = title
    }
  }

  public struct Question: Codable, Equatable, Sendable {
    public var text: String
    public var attachments: [Attachment]
    public var page: Page?
    public var createdAt: Date?

    public init(text: String, attachments: [Attachment] = [], page: Page? = nil, createdAt: Date? = nil) {
      self.text = text
      self.attachments = attachments
      self.page = page
      self.createdAt = createdAt
    }
  }

  public enum AnswerStatus: String, Codable, Sendable {
    case streaming
    case done
    case canceled
    case error
    case interrupted
  }

  public struct Answer: Codable, Equatable, Sendable {
    public var status: AnswerStatus
    public var blocks: [LocalTranscriptBlock]
    public var usage: LocalTokenUsage?
    public var error: String?
    public var turnID: UUID?

    public init(status: AnswerStatus = .streaming, blocks: [LocalTranscriptBlock] = [],
                usage: LocalTokenUsage? = nil, error: String? = nil, turnID: UUID? = nil) {
      self.status = status
      self.blocks = blocks
      self.usage = usage
      self.error = error
      self.turnID = turnID
    }
  }

  public struct Turn: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var question: Question
    public var answer: Answer

    public init(id: UUID = UUID(), question: Question, answer: Answer) {
      self.id = id
      self.question = question
      self.answer = answer
    }
  }

  public struct ToolBlock: Codable, Equatable, Sendable {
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

    init(_ call: LocalToolCall) {
      self.init(toolCallID: call.toolCallID, name: call.name, input: call.input, status: call.status,
                resultPreview: call.resultPreview, images: call.images, isError: call.isError,
                durationMs: call.durationMs)
    }

    var asCall: LocalToolCall {
      LocalToolCall(toolCallID: toolCallID, name: name, input: input, status: status,
                    resultPreview: resultPreview, images: images, isError: isError, durationMs: durationMs)
    }
  }

  public struct ApprovalBlock: Codable, Equatable, Sendable {
    public var requestID: String
    public var toolCallID: String?
    public var title: String
    public var message: String?
    public var decision: LocalApprovalDecision?
    public var answeredByPerson: Bool?

    public init(requestID: String, toolCallID: String? = nil, title: String, message: String? = nil,
                decision: LocalApprovalDecision? = nil, answeredByPerson: Bool? = nil) {
      self.requestID = requestID
      self.toolCallID = toolCallID
      self.title = title
      self.message = message
      self.decision = decision
      self.answeredByPerson = answeredByPerson
    }
  }

  public struct AskBlock: Codable, Equatable, Sendable {
    public var requestID: String
    public var question: String
    public var answer: String?
    public var createdAt: Date?

    public init(requestID: String, question: String, answer: String? = nil, createdAt: Date? = nil) {
      self.requestID = requestID
      self.question = question
      self.answer = answer
      self.createdAt = createdAt
    }
  }

  public struct ErrorBlock: Codable, Equatable, Sendable {
    public var message: String
    public var retryable: Bool
    public var code: String?

    public init(message: String, retryable: Bool, code: String? = nil) {
      self.message = message
      self.retryable = retryable
      self.code = code
    }
  }

  public var format: String
  public var version: Int
  public var meta: Meta
  public var turns: [Turn]
  public var trimmed: Trimmed

  public init(meta: Meta, turns: [Turn] = [], trimmed: Trimmed = Trimmed()) {
    self.format = Self.formatName
    self.version = Self.currentVersion
    self.meta = meta
    self.turns = turns
    self.trimmed = trimmed
  }

  // MARK: Encoding

  public static func encoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return encoder
  }

  public static func decoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    return decoder
  }

  public func encodedString() throws -> String {
    String(decoding: try Self.encoder().encode(self), as: UTF8.self)
  }

  public func encodedSize() -> Int {
    (try? Self.encoder().encode(self).count) ?? Int.max
  }

  // MARK: Decoding and recovery

  public enum DecodeResult: Equatable, Sendable {
    case empty
    case decoded(LocalChatTranscript)
    /// A transcript from a newer Dew. Keep the raw string as a read-only backup; don't overwrite it silently.
    case unknownVersion(raw: String, version: Int)
    /// Not valid JSON or not a local chat transcript. Keep the raw string as a backup.
    case corrupt(raw: String, message: String)
  }

  public static func decodeResult(_ raw: String?) -> DecodeResult {
    guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .empty }
    guard let data = raw.data(using: .utf8), let json = JSONValue.decode(data), let object = json.object else {
      return .corrupt(raw: raw, message: "not JSON")
    }
    guard object["format"]?.string == formatName else {
      return .corrupt(raw: raw, message: "not a local chat transcript")
    }
    guard let version = object["version"]?.int else {
      return .corrupt(raw: raw, message: "missing version")
    }
    guard version == currentVersion else {
      return .unknownVersion(raw: raw, version: version)
    }
    do {
      return .decoded(try decoder().decode(LocalChatTranscript.self, from: data))
    } catch {
      return .corrupt(raw: raw, message: error.localizedDescription)
    }
  }

  // MARK: Transcript updates

  /// Starts a new streaming turn for a person's question. Returns its index.
  @discardableResult
  public mutating func beginTurn(id: UUID = UUID(), question: Question) -> Int {
    let turn = Turn(id: id, question: question, answer: Answer(status: .streaming, blocks: [], turnID: id))
    turns.append(turn)
    meta.updatedAt = Date()
    return turns.count - 1
  }

  /// Applies one normalized runtime event. `turnID` pins content, tool, usage and error events to that turn so a
  /// queued or late event can never mutate another turn's transcript.
  public mutating func apply(_ event: LocalAgentEvent, turnID: UUID? = nil) {
    switch event {
    case .state, .notice, .configOptionsChanged, .processExited, .approvalRequested, .approvalResolved:
      break
    case .sessionChanged(let session):
      meta.session = session
      meta.model = session.model ?? meta.model
      meta.thinking = session.thinking ?? meta.thinking
      meta.cwd = session.cwd
      meta.fileAccess = session.permissionTier ?? meta.fileAccess
      meta.sessionId = session.identifier ?? meta.sessionId
      meta.updatedAt = Date()
    case .turnStarted(let id):
      let index = ensureTurn(id)
      turns[index].answer.status = .streaming
    case .textDelta(let text):
      appendText(text, turnID: turnID)
    case .reasoningDelta(let text):
      appendReasoning(text, turnID: turnID)
    case .toolStarted(let call):
      upsertTool(call, turnID: turnID)
    case .toolUpdated(let call), .toolFinished(let call):
      upsertTool(call, turnID: turnID)
    case .usage(let usage):
      let index = targetIndex(for: turnID)
      turns[index].answer.usage = usage
    case .error(let error):
      let index = targetIndex(for: turnID)
      turns[index].answer.blocks.append(.error(ErrorBlock(message: error.message, retryable: error.retryable, code: error.code)))
      turns[index].answer.error = error.message
      meta.updatedAt = Date()
    case .turnFinished(let id, let stopReason, let errorMessage):
      let index = ensureTurn(id)
      if let errorMessage, !errorMessage.isEmpty {
        turns[index].answer.error = errorMessage
        turns[index].answer.blocks.append(.error(ErrorBlock(message: errorMessage, retryable: stopReason == .failed)))
      }
      turns[index].answer.status = switch stopReason {
      case .completed, .maxTokens: .done
      case .canceled: .canceled
      case .refusal, .failed: .error
      case .interrupted: .interrupted
      }
      meta.updatedAt = Date()
    }
    // Approval and ask blocks are appended by the app/runtime adapters directly (they need request metadata).
  }

  public mutating func applyApprovalRequest(_ request: LocalApprovalRequest, turnID: UUID? = nil) {
    let block = ApprovalBlock(requestID: request.id, toolCallID: request.toolCallID, title: request.title,
                              message: request.message)
    let index = targetIndex(for: turnID)
    turns[index].answer.blocks.append(.approval(block))
    if let toolCallID = request.toolCallID {
      updateTool(toolCallID, in: index) { $0.status = .awaitingApproval }
    }
    meta.updatedAt = Date()
  }

  public mutating func applyApprovalResolution(requestID: String, decision: LocalApprovalDecision) {
    for turnIndex in turns.indices.reversed() {
      if let blockIndex = turns[turnIndex].answer.blocks.lastIndex(where: { block in
        if case .approval(let approval) = block { return approval.requestID == requestID }
        return false
      }), case .approval(var approval) = turns[turnIndex].answer.blocks[blockIndex] {
        approval.decision = decision
        approval.answeredByPerson = true
        turns[turnIndex].answer.blocks[blockIndex] = .approval(approval)
        if let toolCallID = approval.toolCallID {
          updateTool(toolCallID, in: turnIndex) { tool in
            if tool.status == .awaitingApproval { tool.status = decision.allows ? .running : .canceled }
          }
        }
        meta.updatedAt = Date()
        return
      }
    }
  }

  /// Settles any turn left streaming and any approval left unanswered when Dew or the runtime stopped abruptly.
  /// Returns whether anything changed.
  @discardableResult
  public mutating func markInterrupted() -> Bool {
    var changed = false
    for turnIndex in turns.indices {
      if turns[turnIndex].answer.status == .streaming {
        turns[turnIndex].answer.status = .interrupted
        changed = true
      }
      for blockIndex in turns[turnIndex].answer.blocks.indices {
        if case .approval(var approval) = turns[turnIndex].answer.blocks[blockIndex], approval.decision == nil {
          approval.decision = .cancel
          approval.answeredByPerson = false
          turns[turnIndex].answer.blocks[blockIndex] = .approval(approval)
          changed = true
        }
      }
    }
    if changed { meta.updatedAt = Date() }
    return changed
  }

  public mutating func appendAsk(requestID: String, question: String) {
    let index = ensureCurrent()
    turns[index].answer.blocks.append(.ask(AskBlock(requestID: requestID, question: question, createdAt: Date())))
    meta.updatedAt = Date()
  }

  public mutating func answerAsk(requestID: String, answer: String) {
    for turnIndex in turns.indices.reversed() {
      if let blockIndex = turns[turnIndex].answer.blocks.lastIndex(where: { block in
        if case .ask(let ask) = block { return ask.requestID == requestID }
        return false
      }), case .ask(var ask) = turns[turnIndex].answer.blocks[blockIndex] {
        ask.answer = answer
        turns[turnIndex].answer.blocks[blockIndex] = .ask(ask)
        meta.updatedAt = Date()
        return
      }
    }
  }

  private mutating func ensureTurn(_ turnID: UUID?) -> Int {
    if let turnID, let index = turns.lastIndex(where: { $0.answer.turnID == turnID || $0.id == turnID }) {
      return index
    }
    if let turnID {
      turns.append(Turn(id: turnID, question: Question(text: ""),
                        answer: Answer(status: .streaming, blocks: [], turnID: turnID)))
      return turns.count - 1
    }
    if let index = turns.lastIndex(where: { $0.answer.status == .streaming }) { return index }
    turns.append(Turn(question: Question(text: ""), answer: Answer(status: .streaming)))
    return turns.count - 1
  }

  private mutating func targetIndex(for turnID: UUID?) -> Int {
    if let turnID, let index = turns.lastIndex(where: { $0.answer.turnID == turnID || $0.id == turnID }) {
      return index
    }
    if let turnID {
      turns.append(Turn(id: turnID, question: Question(text: ""),
                        answer: Answer(status: .streaming, blocks: [], turnID: turnID)))
      return turns.count - 1
    }
    if let index = turns.lastIndex(where: { $0.answer.status == .streaming }) { return index }
    if !turns.isEmpty { return turns.count - 1 }
    turns.append(Turn(question: Question(text: ""), answer: Answer(status: .streaming)))
    return 0
  }

  private mutating func ensureCurrent() -> Int {
    if turns.isEmpty {
      turns.append(Turn(question: Question(text: ""), answer: Answer(status: .streaming)))
    }
    return turns.count - 1
  }

  private mutating func mutateCurrent(_ change: (inout Turn) -> Void) {
    let index = ensureCurrent()
    var turn = turns[index]
    change(&turn)
    turns[index] = turn
    meta.updatedAt = Date()
  }

  private mutating func appendText(_ text: String, turnID: UUID? = nil) {
    guard !text.isEmpty else { return }
    let index = targetIndex(for: turnID)
    var turn = turns[index]
    if let last = turn.answer.blocks.indices.last, case .text(let id, let existing) = turn.answer.blocks[last] {
      turn.answer.blocks[last] = .text(id: id, text: existing + text)
    } else {
      turn.answer.blocks.append(.text(id: UUID(), text: text))
    }
    turns[index] = turn
    meta.updatedAt = Date()
  }

  private mutating func appendReasoning(_ text: String, turnID: UUID? = nil) {
    guard !text.isEmpty else { return }
    let index = targetIndex(for: turnID)
    var turn = turns[index]
    if let last = turn.answer.blocks.indices.last, case .reasoning(let id, let existing) = turn.answer.blocks[last] {
      turn.answer.blocks[last] = .reasoning(id: id, text: existing + text)
    } else {
      turn.answer.blocks.append(.reasoning(id: UUID(), text: text))
    }
    turns[index] = turn
    meta.updatedAt = Date()
  }

  private mutating func upsertTool(_ call: LocalToolCall, turnID: UUID? = nil) {
    let index = targetIndex(for: turnID)
    var turn = turns[index]
    if let blockIndex = turn.answer.blocks.lastIndex(where: { block in
      if case .tool(let tool) = block { return tool.toolCallID == call.toolCallID }
      return false
    }) {
      var merged = ToolBlock(call)
      if case .tool(let old) = turn.answer.blocks[blockIndex] {
        if merged.input == nil { merged.input = old.input }
        if merged.name.isEmpty { merged.name = old.name }
        if merged.resultPreview == nil { merged.resultPreview = old.resultPreview }
        if merged.images.isEmpty { merged.images = old.images }
        if merged.isError == nil { merged.isError = old.isError }
        if merged.durationMs == nil { merged.durationMs = old.durationMs }
        if merged.status == .running, old.status == .completed || old.status == .failed { merged.status = old.status }
      }
      turn.answer.blocks[blockIndex] = .tool(merged)
    } else {
      turn.answer.blocks.append(.tool(ToolBlock(call)))
    }
    turns[index] = turn
    meta.updatedAt = Date()
  }

  private mutating func updateTool(_ toolCallID: String, in turnIndex: Int, _ change: (inout ToolBlock) -> Void) {
    guard turns.indices.contains(turnIndex),
          let blockIndex = turns[turnIndex].answer.blocks.lastIndex(where: { block in
            if case .tool(let tool) = block { return tool.toolCallID == toolCallID }
            return false
          }), case .tool(var tool) = turns[turnIndex].answer.blocks[blockIndex] else { return }
    change(&tool)
    turns[turnIndex].answer.blocks[blockIndex] = .tool(tool)
  }

  private mutating func updateTool(_ toolCallID: String, _ change: (inout ToolBlock) -> Void) {
    for turnIndex in turns.indices.reversed() {
      if let blockIndex = turns[turnIndex].answer.blocks.lastIndex(where: { block in
        if case .tool(let tool) = block { return tool.toolCallID == toolCallID }
        return false
      }), case .tool(var tool) = turns[turnIndex].answer.blocks[blockIndex] {
        change(&tool)
        turns[turnIndex].answer.blocks[blockIndex] = .tool(tool)
        return
      }
    }
  }

  // MARK: Size limits and trimming

  /// Sanitizes persisted fields and trims old tool output/old turns so no large field can exceed its cap and the
  /// encoded transcript fits `maxBytes`.
  public mutating func enforceLimits(maxBytes: Int = LocalChatTranscript.maxEncodedBytes) {
    normalizeFields()
    while encodedSize() > maxBytes {
      guard let target = oldestToolPreviewIndex() else { break }
      turns[target.turn].answer.blocks[target.block] = .tool({
        if case .tool(var tool) = turns[target.turn].answer.blocks[target.block] {
          tool.resultPreview = nil
          tool.images = []
          return tool
        }
        return ToolBlock(toolCallID: "", name: "")
      }())
      trimmed.toolResults += 1
    }
    while encodedSize() > maxBytes, turns.count > 1 {
      turns.removeFirst()
      trimmed.turns += 1
    }
    var guardCount = 0
    while encodedSize() > maxBytes, guardCount < 10_000 {
      guardCount += 1
      if let target = oldestToolPreviewIndex() {
        if case .tool(var tool) = turns[target.turn].answer.blocks[target.block] {
          tool.resultPreview = nil
          tool.images = []
          turns[target.turn].answer.blocks[target.block] = .tool(tool)
          trimmed.toolResults += 1
          continue
        }
      }
      if let reasoning = longestBlockIndex(matching: { block in
        if case .reasoning(_, let text) = block, !text.isEmpty { return text.count }
        return nil
      }) {
        if case .reasoning(let id, let text) = turns[reasoning.turn].answer.blocks[reasoning.block] {
          let shortened = String(text.prefix(max(0, text.count / 2)))
          turns[reasoning.turn].answer.blocks[reasoning.block] = .reasoning(id: id, text: shortened)
          continue
        }
      }
      if let textIndex = longestBlockIndex(matching: { block in
        if case .text(_, let text) = block, text.count > 0 { return text.count }
        return nil
      }) {
        if case .text(let id, let text) = turns[textIndex.turn].answer.blocks[textIndex.block], text.count > 1 {
          let shortened = String(text.prefix(text.count / 2))
          turns[textIndex.turn].answer.blocks[textIndex.block] = .text(id: id, text: shortened)
          continue
        }
      }
      if let turnIndex = turns.indices.max(by: { turns[$0].question.text.count < turns[$1].question.text.count }),
         turns[turnIndex].question.text.count > 1 {
        let text = turns[turnIndex].question.text
        turns[turnIndex].question.text = String(text.prefix(text.count / 2))
        continue
      }
      if let last = turns.indices.last, turns[last].answer.blocks.count > 1 {
        turns[last].answer.blocks.removeFirst()
        continue
      }
      if let last = turns.indices.last, halveBlockFields(turnIndex: last, blockIndex: 0) { continue }
      if let last = turns.indices.last, turns[last].answer.blocks.count == 1, encodedSize() > maxBytes {
        turns[last].answer.blocks.removeAll()
        continue
      }
      if halveMetaFields() { continue }
      if let last = turns.indices.last, !turns[last].question.attachments.isEmpty {
        turns[last].question.attachments.removeFirst()
        continue
      }
      if let last = turns.indices.last, turns[last].question.page != nil {
        turns[last].question.page = nil
        continue
      }
      break
    }
  }

  private mutating func normalizeFields() {
    meta.model = clipOptional(meta.model, max: 1024)
    meta.thinking = clipOptional(meta.thinking, max: 1024)
    meta.cwd = clipOptional(meta.cwd, max: Self.maxPathCharacters)
    meta.sessionId = clipOptional(meta.sessionId, max: Self.maxPathCharacters)
    if var session = meta.session {
      session.cwd = clip(session.cwd, max: Self.maxPathCharacters)
      session.model = session.model.map { clip($0, max: 1024) }
      session.thinking = session.thinking.map { clip($0, max: 1024) }
      session.piSessionFile = session.piSessionFile.map { clip($0, max: Self.maxPathCharacters) }
      session.piSessionID = session.piSessionID.map { clip($0, max: Self.maxPathCharacters) }
      session.dshSessionID = session.dshSessionID.map { clip($0, max: Self.maxPathCharacters) }
      meta.session = session
    }
    for turnIndex in turns.indices {
      var turn = turns[turnIndex]
      turn.question.text = clip(turn.question.text, max: Self.maxQuestionCharacters)
      if turn.question.page != nil {
        var page = turn.question.page!
        page.url = clip(page.url, max: Self.maxPathCharacters)
        page.title = page.title.map { clip($0, max: 1024) }
        turn.question.page = page
      }
      for attachIndex in turn.question.attachments.indices {
        turn.question.attachments[attachIndex].name = clip(
          turn.question.attachments[attachIndex].name, max: Self.maxShortFieldCharacters)
        moveClip(&turn.question.attachments[attachIndex].path, max: Self.maxPathCharacters)
        moveClip(&turn.question.attachments[attachIndex].mimeType, max: 256)
      }
      turn.answer.error = turn.answer.error.map { clip($0, max: Self.maxFieldCharacters) }
      for blockIndex in turn.answer.blocks.indices {
        switch turn.answer.blocks[blockIndex] {
        case .text(let id, let text):
          turn.answer.blocks[blockIndex] = .text(id: id, text: clip(text, max: Self.maxTextCharacters))
        case .reasoning(let id, let text):
          turn.answer.blocks[blockIndex] = .reasoning(id: id, text: clip(text, max: Self.maxReasoningCharacters))
        case .tool(var tool):
          tool.toolCallID = clip(tool.toolCallID, max: Self.maxShortFieldCharacters)
          tool.name = clip(tool.name, max: Self.maxShortFieldCharacters)
          tool.input = clipJSON(tool.input, maxBytes: Self.maxToolInputCharacters)
          if let preview = tool.resultPreview {
            let clipped = clip(preview, max: Self.maxToolPreviewCharacters)
            if clipped != preview { trimmed.toolResults += 1 }
            tool.resultPreview = clipped
          }
          for imageIndex in tool.images.indices {
            tool.images[imageIndex].dataBase64 = nil
            tool.images[imageIndex].mimeType = clip(tool.images[imageIndex].mimeType, max: 256)
            moveClip(&tool.images[imageIndex].path, max: Self.maxPathCharacters)
          }
          turn.answer.blocks[blockIndex] = .tool(tool)
        case .approval(var approval):
          approval.requestID = clip(approval.requestID, max: Self.maxShortFieldCharacters)
          approval.toolCallID = approval.toolCallID.map { clip($0, max: Self.maxShortFieldCharacters) }
          approval.title = clip(approval.title, max: 1024)
          approval.message = approval.message.map { clip($0, max: Self.maxFieldCharacters) }
          turn.answer.blocks[blockIndex] = .approval(approval)
        case .ask(var ask):
          ask.requestID = clip(ask.requestID, max: Self.maxShortFieldCharacters)
          ask.question = clip(ask.question, max: Self.maxFieldCharacters)
          ask.answer = ask.answer.map { clip($0, max: Self.maxFieldCharacters) }
          turn.answer.blocks[blockIndex] = .ask(ask)
        case .error(var error):
          error.message = clip(error.message, max: Self.maxFieldCharacters)
          error.code = error.code.map { clip($0, max: 256) }
          turn.answer.blocks[blockIndex] = .error(error)
        }
      }
      turns[turnIndex] = turn
    }
  }

  private func moveClip(_ value: inout String?, max: Int) {
    if let text = value { value = clip(text, max: max) }
  }

  private func clipOptional(_ text: String?, max: Int) -> String? {
    text.map { clip($0, max: max) }
  }

  private func clip(_ text: String, max: Int) -> String {
    guard text.count > max else { return text }
    return String(text.prefix(max)) + "\n[trimmed]"
  }

  private func clipJSON(_ value: JSONValue?, maxBytes: Int) -> JSONValue? {
    guard let value else { return nil }
    let data = value.encodedLine()
    guard data.count > maxBytes else { return value }
    let prefix = String(decoding: data.prefix(maxBytes), as: UTF8.self)
    return .string(prefix + "\n[trimmed]")
  }

  private mutating func halveBlockFields(turnIndex: Int, blockIndex: Int) -> Bool {
    guard turns.indices.contains(turnIndex),
          turns[turnIndex].answer.blocks.indices.contains(blockIndex) else { return false }
    func half(_ text: String) -> String {
      guard text.count > 1 else { return text }
      return String(text.prefix(text.count / 2))
    }
    switch turns[turnIndex].answer.blocks[blockIndex] {
    case .text(let id, let text):
      guard text.count > 1 else { return false }
      turns[turnIndex].answer.blocks[blockIndex] = .text(id: id, text: half(text))
      return true
    case .reasoning(let id, let text):
      guard text.count > 1 else { return false }
      turns[turnIndex].answer.blocks[blockIndex] = .reasoning(id: id, text: half(text))
      return true
    case .tool(var tool):
      if let preview = tool.resultPreview, preview.count > 1 {
        tool.resultPreview = half(preview); turns[turnIndex].answer.blocks[blockIndex] = .tool(tool); return true
      }
      if case .string(let input)? = tool.input, input.count > 1 {
        tool.input = .string(half(input)); turns[turnIndex].answer.blocks[blockIndex] = .tool(tool); return true
      }
      if tool.name.count > 1 {
        tool.name = half(tool.name); turns[turnIndex].answer.blocks[blockIndex] = .tool(tool); return true
      }
      return false
    case .approval(var approval):
      if let message = approval.message, message.count > 1 {
        approval.message = half(message); turns[turnIndex].answer.blocks[blockIndex] = .approval(approval); return true
      }
      if approval.title.count > 1 {
        approval.title = half(approval.title); turns[turnIndex].answer.blocks[blockIndex] = .approval(approval); return true
      }
      return false
    case .ask(var ask):
      if let answer = ask.answer, answer.count > 1 {
        ask.answer = half(answer); turns[turnIndex].answer.blocks[blockIndex] = .ask(ask); return true
      }
      if ask.question.count > 1 {
        ask.question = half(ask.question); turns[turnIndex].answer.blocks[blockIndex] = .ask(ask); return true
      }
      return false
    case .error(var error):
      guard error.message.count > 1 else { return false }
      error.message = half(error.message); turns[turnIndex].answer.blocks[blockIndex] = .error(error); return true
    }
  }

  private mutating func halveMetaFields() -> Bool {
    func half(_ text: String) -> String {
      guard text.count > 1 else { return text }
      return String(text.prefix(text.count / 2))
    }
    if let model = meta.model, model.count > 1 { meta.model = half(model); return true }
    if let thinking = meta.thinking, thinking.count > 1 { meta.thinking = half(thinking); return true }
    if let cwd = meta.cwd, cwd.count > 1 { meta.cwd = half(cwd); return true }
    if let sessionId = meta.sessionId, sessionId.count > 1 { meta.sessionId = half(sessionId); return true }
    if var session = meta.session {
      if session.cwd.count > 1 { session.cwd = half(session.cwd); meta.session = session; return true }
      if let file = session.piSessionFile, file.count > 1 { session.piSessionFile = half(file); meta.session = session; return true }
      if let id = session.piSessionID, id.count > 1 { session.piSessionID = half(id); meta.session = session; return true }
      if let id = session.dshSessionID, id.count > 1 { session.dshSessionID = half(id); meta.session = session; return true }
      if let model = session.model, model.count > 1 { session.model = half(model); meta.session = session; return true }
      if let thinking = session.thinking, thinking.count > 1 { session.thinking = half(thinking); meta.session = session; return true }
    }
    return false
  }

  private func oldestToolPreviewIndex() -> (turn: Int, block: Int)? {
    for turnIndex in turns.indices {
      for blockIndex in turns[turnIndex].answer.blocks.indices {
        if case .tool(let tool) = turns[turnIndex].answer.blocks[blockIndex],
           tool.resultPreview != nil || !tool.images.isEmpty {
          return (turnIndex, blockIndex)
        }
      }
    }
    return nil
  }

  private func longestBlockIndex(matching: (LocalTranscriptBlock) -> Int?) -> (turn: Int, block: Int)? {
    var best: (turn: Int, block: Int, size: Int)?
    for turnIndex in turns.indices {
      for blockIndex in turns[turnIndex].answer.blocks.indices {
        guard let size = matching(turns[turnIndex].answer.blocks[blockIndex]) else { continue }
        if best == nil || size > best!.size { best = (turnIndex, blockIndex, size) }
      }
    }
    return best.map { ($0.turn, $0.block) }
  }

}

/// A transcript block: text, reasoning, tool step, approval card, ask, or error. Encoded with a `kind` discriminator.
public enum LocalTranscriptBlock: Equatable, Sendable {
  case text(id: UUID, text: String)
  case reasoning(id: UUID, text: String)
  case tool(LocalChatTranscript.ToolBlock)
  case approval(LocalChatTranscript.ApprovalBlock)
  case ask(LocalChatTranscript.AskBlock)
  case error(LocalChatTranscript.ErrorBlock)

  public var kind: String {
    switch self {
    case .text: return "text"
    case .reasoning: return "reasoning"
    case .tool: return "tool"
    case .approval: return "approval"
    case .ask: return "ask"
    case .error: return "error"
    }
  }
}

extension LocalTranscriptBlock: Codable {
  private enum CodingKeys: String, CodingKey {
    case kind, id, text, toolCallID, name, input, status, resultPreview, images, isError, durationMs
    case requestID, title, message, decision, answeredByPerson, question, answer, createdAt
    case retryable, code
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let kind = try container.decode(String.self, forKey: .kind)
    switch kind {
    case "text":
      self = .text(id: try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
                   text: try container.decode(String.self, forKey: .text))
    case "reasoning":
      self = .reasoning(id: try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
                        text: try container.decode(String.self, forKey: .text))
    case "tool":
      self = .tool(LocalChatTranscript.ToolBlock(
        toolCallID: try container.decode(String.self, forKey: .toolCallID),
        name: try container.decode(String.self, forKey: .name),
        input: try container.decodeIfPresent(JSONValue.self, forKey: .input),
        status: try container.decodeIfPresent(LocalToolStatus.self, forKey: .status) ?? .running,
        resultPreview: try container.decodeIfPresent(String.self, forKey: .resultPreview),
        images: try container.decodeIfPresent([LocalAgentImage].self, forKey: .images) ?? [],
        isError: try container.decodeIfPresent(Bool.self, forKey: .isError),
        durationMs: try container.decodeIfPresent(Int.self, forKey: .durationMs)))
    case "approval":
      self = .approval(LocalChatTranscript.ApprovalBlock(
        requestID: try container.decode(String.self, forKey: .requestID),
        toolCallID: try container.decodeIfPresent(String.self, forKey: .toolCallID),
        title: try container.decode(String.self, forKey: .title),
        message: try container.decodeIfPresent(String.self, forKey: .message),
        decision: try container.decodeIfPresent(LocalApprovalDecision.self, forKey: .decision),
        answeredByPerson: try container.decodeIfPresent(Bool.self, forKey: .answeredByPerson)))
    case "ask":
      self = .ask(LocalChatTranscript.AskBlock(
        requestID: try container.decode(String.self, forKey: .requestID),
        question: try container.decode(String.self, forKey: .question),
        answer: try container.decodeIfPresent(String.self, forKey: .answer),
        createdAt: try container.decodeIfPresent(Date.self, forKey: .createdAt)))
    case "error":
      self = .error(LocalChatTranscript.ErrorBlock(
        message: try container.decode(String.self, forKey: .message),
        retryable: try container.decodeIfPresent(Bool.self, forKey: .retryable) ?? true,
        code: try container.decodeIfPresent(String.self, forKey: .code)))
    default:
      throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "unknown block kind \(kind)")
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(kind, forKey: .kind)
    switch self {
    case .text(let id, let text):
      try container.encode(id, forKey: .id); try container.encode(text, forKey: .text)
    case .reasoning(let id, let text):
      try container.encode(id, forKey: .id); try container.encode(text, forKey: .text)
    case .tool(let tool):
      try container.encode(tool.toolCallID, forKey: .toolCallID); try container.encode(tool.name, forKey: .name)
      try container.encodeIfPresent(tool.input, forKey: .input); try container.encode(tool.status, forKey: .status)
      try container.encodeIfPresent(tool.resultPreview, forKey: .resultPreview); try container.encode(tool.images, forKey: .images)
      try container.encodeIfPresent(tool.isError, forKey: .isError); try container.encodeIfPresent(tool.durationMs, forKey: .durationMs)
    case .approval(let approval):
      try container.encode(approval.requestID, forKey: .requestID); try container.encodeIfPresent(approval.toolCallID, forKey: .toolCallID)
      try container.encode(approval.title, forKey: .title); try container.encodeIfPresent(approval.message, forKey: .message)
      try container.encodeIfPresent(approval.decision, forKey: .decision)
      try container.encodeIfPresent(approval.answeredByPerson, forKey: .answeredByPerson)
    case .ask(let ask):
      try container.encode(ask.requestID, forKey: .requestID); try container.encode(ask.question, forKey: .question)
      try container.encodeIfPresent(ask.answer, forKey: .answer); try container.encodeIfPresent(ask.createdAt, forKey: .createdAt)
    case .error(let error):
      try container.encode(error.message, forKey: .message); try container.encode(error.retryable, forKey: .retryable)
      try container.encodeIfPresent(error.code, forKey: .code)
    }
  }
}
