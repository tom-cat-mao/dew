import Foundation

/// A local coding agent Dew can host in-process: pi over its RPC mode (`--mode rpc`) and dsh over ACP
/// (`--profile acp`). Each chat is one run, with its own identity and browser-tool grants.
public enum InAppAgentKind: String, Codable, Sendable, Hashable, CaseIterable {
  case pi
  case dsh

  /// What the person sees: the agent's own name.
  public var displayName: String { rawValue }

  /// The stable key the person's answers are filed under (`inapp:pi`, `inapp:dsh`), never Dew Agent's own `dewAgent`.
  public var grantKey: String { "inapp:\(rawValue)" }

  /// The command name looked up on the login shell's `PATH` when no explicit executable is set.
  public var executableName: String { rawValue }
}
