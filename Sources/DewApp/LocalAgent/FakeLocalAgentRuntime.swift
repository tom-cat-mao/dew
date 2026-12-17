import Foundation

/// Deterministic, scriptable fake implementation of `LocalAgentRuntime` for UI development and automated tests.
/// Makes no network or LLM calls.
@MainActor
final class FakeLocalAgentRuntime: LocalAgentRuntime {
  /// One scripted step emitted by `ScriptedTurn`.
  enum Step: Sendable {
    case thinking(String)
    case text(String)
    case toolStart(callID: String, name: String, title: String, args: String?)
    case toolFinish(callID: String, status: LocalAgentToolStatus, output: String?, openedURL: URL? = nil)
    case approval(kind: LocalAgentApprovalKind, title: String, detail: String, lines: [String], toolName: String,
                  allowsChatScope: Bool = true, allowsAlwaysScope: Bool = true)
    case error(message: String, recoverable: Bool, nextStep: String?)
    case settle(stopped: Bool = false)
  }

  /// A complete scripted response for a single `startRun` call.
  struct ScriptedTurn: Sendable {
    var sessionID: String?
    var steps: [Step]
    var afterApprovalSteps: [Step]
    var afterDenySteps: [Step]

    init(sessionID: String? = nil,
         steps: [Step],
         afterApprovalSteps: [Step] = [],
         afterDenySteps: [Step] = []) {
      self.sessionID = sessionID
      self.steps = steps
      self.afterApprovalSteps = afterApprovalSteps
      self.afterDenySteps = afterDenySteps
    }
  }

  private struct ActiveFakeRun {
    var threadID: UUID
    var runID: UUID
    var onEvent: @MainActor (LocalAgentRuntimeEvent) -> Void
    var pendingApprovalID: UUID?
    var afterApprovalSteps: [Step]
    var afterDenySteps: [Step]
    var stopped = false
    var scheduledTask: Task<Void, Never>?
  }

  var stepDelayNanoseconds: UInt64 = 0
  private var scriptedQueue: [ScriptedTurn] = []
  private var activeRuns: [UUID: ActiveFakeRun] = [:]
  private var threadModels: [UUID: String?] = [:]
  private var threadThinking: [UUID: LocalAgentThinkingLevel] = [:]

  private let piModels: [LocalAgentModelOption] = [
    LocalAgentModelOption(id: "claude-sonnet-4", title: "Claude Sonnet 4", supportsImages: true),
    LocalAgentModelOption(id: "gpt-5", title: "GPT-5", supportsImages: true),
    LocalAgentModelOption(id: "deepseek-r1", title: "DeepSeek R1", supportsImages: false),
  ]

  private let dshModels: [LocalAgentModelOption] = [
    LocalAgentModelOption(id: "kimi-for-coding", title: "Kimi for Coding", supportsImages: true),
    LocalAgentModelOption(id: "o4-mini", title: "o4-mini", supportsImages: true),
  ]

  private(set) var recordedRequests: [LocalAgentSendRequest] = []
  private(set) var recordedApprovals: [(threadID: UUID, requestID: UUID, decision: LocalAgentApprovalDecision)] = []
  private(set) var recordedStops: [(threadID: UUID, runID: UUID)] = []

  func enqueue(_ turn: ScriptedTurn) {
    scriptedQueue.append(turn)
  }

  func resetScripts() {
    scriptedQueue.removeAll()
    recordedRequests.removeAll()
    recordedApprovals.removeAll()
    recordedStops.removeAll()
  }

  func availableModels(for agent: LocalAgentKind) -> [LocalAgentModelOption] {
    switch agent {
    case .pi: return piModels
    case .dsh: return dshModels
    }
  }

  func startRun(_ request: LocalAgentSendRequest, onEvent: @escaping @MainActor (LocalAgentRuntimeEvent) -> Void) -> UUID {
    recordedRequests.append(request)
    let runID = UUID()
    let turn = scriptedQueue.isEmpty ? defaultTurn(for: request) : scriptedQueue.removeFirst()
    let sessionID = turn.sessionID ?? request.sessionID ?? "fake-\(request.agent.rawValue)-\(runID.uuidString.prefix(8))"

    var active = ActiveFakeRun(
      threadID: request.threadID,
      runID: runID,
      onEvent: onEvent,
      pendingApprovalID: nil,
      afterApprovalSteps: turn.afterApprovalSteps,
      afterDenySteps: turn.afterDenySteps
    )
    activeRuns[request.threadID] = active

    onEvent(.modelCatalog(agent: request.agent, models: availableModels(for: request.agent)))
    onEvent(.started(runID: runID, sessionID: sessionID))

    if stepDelayNanoseconds == 0 {
      executeSteps(turn.steps, threadID: request.threadID, runID: runID)
    } else {
      let delay = stepDelayNanoseconds
      active.scheduledTask = Task { @MainActor [weak self] in
        for step in turn.steps {
          try? await Task.sleep(nanoseconds: delay)
          guard let self, let current = self.activeRuns[request.threadID],
                current.runID == runID, !current.stopped else { return }
          self.executeStep(step, threadID: request.threadID, runID: runID)
        }
      }
      activeRuns[request.threadID] = active
    }
    return runID
  }

  func stopRun(threadID: UUID, runID: UUID) {
    recordedStops.append((threadID, runID))
    guard var active = activeRuns[threadID], active.runID == runID else { return }
    active.stopped = true
    active.scheduledTask?.cancel()
    activeRuns[threadID] = nil
    active.onEvent(.settled(runID: runID, stopped: true))
  }

  func resolveApproval(threadID: UUID, requestID: UUID, decision: LocalAgentApprovalDecision) {
    recordedApprovals.append((threadID, requestID, decision))
    guard var active = activeRuns[threadID], active.pendingApprovalID == requestID, !active.stopped else { return }
    active.pendingApprovalID = nil
    activeRuns[threadID] = active
    let steps = decision == .deny ? active.afterDenySteps : active.afterApprovalSteps
    if steps.isEmpty {
      active.onEvent(.settled(runID: active.runID, stopped: decision == .deny))
      activeRuns[threadID] = nil
    } else {
      executeSteps(steps, threadID: threadID, runID: active.runID)
    }
  }

  func setModel(_ modelID: String?, for threadID: UUID) {
    threadModels[threadID] = modelID
  }

  func setThinking(_ level: LocalAgentThinkingLevel, for threadID: UUID) {
    threadThinking[threadID] = level
  }

  func disposeThread(_ threadID: UUID) {
    if let active = activeRuns[threadID] {
      active.scheduledTask?.cancel()
      activeRuns[threadID] = nil
    }
    threadModels[threadID] = nil
    threadThinking[threadID] = nil
  }

  private func executeSteps(_ steps: [Step], threadID: UUID, runID: UUID) {
    for step in steps {
      guard let current = activeRuns[threadID], current.runID == runID, !current.stopped else { return }
      executeStep(step, threadID: threadID, runID: runID)
      if activeRuns[threadID]?.pendingApprovalID != nil { return }
    }
  }

  private func executeStep(_ step: Step, threadID: UUID, runID: UUID) {
    guard var active = activeRuns[threadID], active.runID == runID, !active.stopped else { return }
    switch step {
    case .thinking(let text):
      active.onEvent(.thinkingDelta(runID: runID, text: text))
    case .text(let text):
      active.onEvent(.textDelta(runID: runID, text: text))
    case .toolStart(let callID, let name, let title, let args):
      active.onEvent(.toolStarted(runID: runID, callID: callID, name: name, title: title, argumentsPreview: args))
    case .toolFinish(let callID, let status, let output, let url):
      active.onEvent(.toolUpdated(runID: runID, callID: callID, status: status, outputPreview: output,
                                  openedURL: url, screenshotPath: nil))
    case .approval(let kind, let title, let detail, let lines, let toolName, let allowsChat, let allowsAlways):
      let identity = toolName + "|" + lines.joined(separator: "\n")
      let req = LocalAgentApprovalRequest(
        runID: runID, kind: kind, title: title, detail: detail, lines: lines,
        toolName: toolName, actionIdentity: identity,
        allowsChatScope: allowsChat, allowsAlwaysScope: allowsAlways
      )
      active.pendingApprovalID = req.id
      activeRuns[threadID] = active
      active.onEvent(.approvalRequested(req))
    case .error(let message, let recoverable, let nextStep):
      active.onEvent(.error(runID: runID, message: message, recoverable: recoverable, nextStep: nextStep))
      activeRuns[threadID] = nil
    case .settle(let stopped):
      activeRuns[threadID] = nil
      active.onEvent(.settled(runID: runID, stopped: stopped))
    }
  }

  private func defaultTurn(for request: LocalAgentSendRequest) -> ScriptedTurn {
    let lower = request.text.lowercased()
    if lower.contains("error") {
      return ScriptedTurn(steps: [
        .thinking("Checking runtime environment before running request.\n"),
        .error(message: "\(request.agent.displayName) failed to connect to provider.",
               recoverable: true,
               nextStep: "Check your login or retry this message.")
      ])
    }
    if lower.contains("approve") || lower.contains("command") {
      return ScriptedTurn(
        steps: [
          .thinking("Preparing shell command for the working folder.\n"),
          .toolStart(callID: "call-1", name: "bash", title: "Run git status", args: "{\"cmd\":\"git status\"}"),
          .approval(
            kind: .command,
            title: "\(request.agent.displayName) wants to run a command",
            detail: "Inspect repository status in \(request.workingFolder.lastPathComponent).",
            lines: ["git status -sb"],
            toolName: "bash"
          )
        ],
        afterApprovalSteps: [
          .toolFinish(callID: "call-1", status: .completed, output: "## main\nnothing to commit, working tree clean"),
          .text("Repository is clean.\n\n```sh\ngit status -sb\n```"),
          .settle()
        ],
        afterDenySteps: [
          .toolFinish(callID: "call-1", status: .failed, output: "Command denied by user"),
          .text("Skipped running `git status` because permission was denied."),
          .settle()
        ]
      )
    }

    let attachmentNote = request.attachments.isEmpty
      ? ""
      : "\n\nReceived \(request.attachments.count) attachment(s): " + request.attachments.map(\.displayName).joined(separator: ", ") + "."
    return ScriptedTurn(steps: [
      .thinking("Reading request for \(request.workingFolder.lastPathComponent).\n"),
      .toolStart(callID: "call-read", name: "read_file", title: "Inspect workspace", args: "{\"path\":\"README.md\"}"),
      .toolFinish(callID: "call-read", status: .completed, output: "Read 24 lines from README.md"),
      .text("### Summary from \(request.agent.displayName)\n\nYou asked: **\(request.text)**\(attachmentNote)\n\n```swift\nlet agent = \"\(request.agent.displayName)\"\nprint(agent)\n```"),
      .settle()
    ])
  }
}
