import Foundation

/// One runtime adapter behind the local chat UI. Implementations own a child process/transport and normalize wire
/// events into `LocalAgentEvent`s; they never execute browser commands themselves.
public protocol LocalAgentRuntime: AnyObject, Sendable {
  var kind: InAppAgentKind { get }
  var eventQueue: LocalAgentEventQueue { get }

  /// Starts (or resumes) the runtime and performs its handshake.
  func start() async throws
  /// Called as soon as the child process exists, before any MCP-mounting handshake (`session/new` for dsh, extension
  /// MCP connect for pi), so the in-app bridge can activate its peer trust for that process without a startup race.
  func setProcessStartedHandler(_ handler: @escaping @Sendable (AgentSession) async -> Void) async
  /// Sends one prompt. For pi `prompt` returns when accepted; for dsh it returns when the turn settles.
  func send(_ prompt: LocalAgentPrompt, behavior: LocalAgentSendBehavior) async throws
  /// Interrupts the current turn without necessarily ending the process/session.
  func cancel() async
  /// Ends the run and closes the process/session. The session handle for a later resume remains the caller's.
  func stop() async
  /// Reaps the idle process/session while keeping the persisted session handle.
  func suspend() async
  /// Starts the runtime again from the persisted session handle, without sending a prompt.
  func resume() async throws
  /// Answers an approval request from the runtime. Never called automatically by the adapter.
  func respondToApproval(requestID: String, decision: LocalApprovalDecision) async

  /// The spawned process, once running, for the in-app MCP bridge's peer trust check.
  func processSession() async -> AgentSession?
  /// The current session handle, updated as the runtime reports its own session id/file/config values.
  func currentSession() async -> LocalAgentSessionRecord?
}
