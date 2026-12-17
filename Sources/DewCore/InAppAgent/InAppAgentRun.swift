import Foundation

/// One local agent run: a chat thread (`chatID` / `runID`) and the agent hosted for it. The token and process are
/// runtime state, never part of this persisted record.
public struct InAppAgentRun: Codable, Sendable, Hashable, Identifiable {
  /// The chat/thread id. One chat has one run at a time; a resumed run keeps the same id.
  public var runID: UUID
  public var chatID: UUID
  public var title: String
  public var agent: InAppAgentKind
  public var workspaceID: UUID?
  public var threadID: UUID?
  public var session: LocalAgentSessionRecord?

  public var id: UUID { runID }
  public var grantKey: String { agent.grantKey }

  public init(runID: UUID = UUID(), chatID: UUID? = nil, title: String = "", agent: InAppAgentKind,
              workspaceID: UUID? = nil, threadID: UUID? = nil, session: LocalAgentSessionRecord? = nil) {
    self.runID = runID
    self.chatID = chatID ?? runID
    self.title = title
    self.agent = agent
    self.workspaceID = workspaceID
    self.threadID = threadID ?? runID
    self.session = session
  }

  /// The identity a command runs under, constructed only by Dew from a live run record and its spawned process.
  public func identity(session process: AgentSession, title: String? = nil) -> AgentIdentity {
    let name = title ?? self.title
    return AgentIdentity.inApp(kind: agent, session: process, run: runID.uuidString,
                               runTitle: name.isEmpty ? nil : name)
  }
}

/// The per-run bearer token and its constant-time comparison. The token lives in app memory and the child's private
/// environment/temporary config only; it never enters logs, transcripts or the profile database.
public enum InAppRunToken {
  /// 256 bits from the system CSPRNG, hex encoded.
  public static func generate(byteCount: Int = 32) -> String {
    var generator = SystemRandomNumberGenerator()
    return (0..<byteCount).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
  }

  public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
    let a = Array(lhs.utf8)
    let b = Array(rhs.utf8)
    guard a.count == b.count else { return false }
    var difference: UInt8 = 0
    for index in a.indices { difference |= a[index] ^ b[index] }
    return difference == 0
  }

  /// Whether an HTTP `Authorization` header carries `token` as its Bearer credential.
  public static func bearer(_ authorization: String?, matches token: String) -> Bool {
    guard let authorization, token.utf8.count > 0 else { return false }
    let parts = authorization.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
    guard parts.count == 2, parts[0].lowercased() == "bearer" else { return false }
    return constantTimeEquals(String(parts[1]), token)
  }
}
