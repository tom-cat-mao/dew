import Foundation

/// The settings stored under `localAgents.*` in the app's defaults (never synced, never credentials). The model fields
/// are opaque runtime values the person picked; no model or credential is hard-coded.
@MainActor
public final class LocalAgentPreferences {
  public enum Keys {
    public static let enabled = "localAgents.enabled"
    public static let defaultAgent = "localAgents.agent"
    public static let piModel = "localAgents.pi.model"
    public static let dshModel = "localAgents.dsh.model"
    public static let thinking = "localAgents.thinking"
    public static let workingFolder = "localAgents.workingFolder"
    public static let fileAccess = "localAgents.fileAccess"
    public static let piConfigMode = "localAgents.pi.configMode"
    public static let askBeforeTools = "localAgents.askBeforeTools"
    public static let piExecutable = "localAgents.pi.executable"
    public static let dshExecutable = "localAgents.dsh.executable"
    public static let dshHome = "localAgents.dsh.home"
    public static let idleTimeout = "localAgents.idleTimeout"
    public static let alwaysAllowedTools = "localAgents.alwaysAllowedTools"
  }

  public let defaults: UserDefaults

  public init(defaults: UserDefaults) {
    self.defaults = defaults
  }

  public var isEnabled: Bool {
    get { defaults.object(forKey: Keys.enabled) as? Bool ?? true }
    set { defaults.set(newValue, forKey: Keys.enabled) }
  }

  public var defaultAgent: InAppAgentKind {
    get { defaults.string(forKey: Keys.defaultAgent).flatMap(InAppAgentKind.init(rawValue:)) ?? .pi }
    set { defaults.set(newValue.rawValue, forKey: Keys.defaultAgent) }
  }

  public func model(for agent: InAppAgentKind) -> String? {
    let key = agent == .pi ? Keys.piModel : Keys.dshModel
    return defaults.string(forKey: key).flatMap { $0.isEmpty ? nil : $0 }
  }

  public func setModel(_ value: String?, for agent: InAppAgentKind) {
    let key = agent == .pi ? Keys.piModel : Keys.dshModel
    if let value, !value.isEmpty { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
  }

  public var thinking: String? {
    get { defaults.string(forKey: Keys.thinking).flatMap { $0.isEmpty ? nil : $0 } }
    set {
      if let newValue, !newValue.isEmpty { defaults.set(newValue, forKey: Keys.thinking) }
      else { defaults.removeObject(forKey: Keys.thinking) }
    }
  }

  public var workingFolderPath: String? {
    get { defaults.string(forKey: Keys.workingFolder).flatMap { $0.isEmpty ? nil : $0 } }
    set {
      if let newValue, !newValue.isEmpty { defaults.set(newValue, forKey: Keys.workingFolder) }
      else { defaults.removeObject(forKey: Keys.workingFolder) }
    }
  }

  /// Working folder by default: a missing or unreadable setting never silently grants full access.
  public var fileAccess: LocalAgentPermissionTier {
    get { defaults.string(forKey: Keys.fileAccess).flatMap(LocalAgentPermissionTier.init(rawValue:)) ?? .workspaceWrite }
    set { defaults.set(newValue.rawValue, forKey: Keys.fileAccess) }
  }

  public var piConfigMode: LocalAgentPiConfigMode {
    get { defaults.string(forKey: Keys.piConfigMode).flatMap(LocalAgentPiConfigMode.init(rawValue:)) ?? .user }
    set { defaults.set(newValue.rawValue, forKey: Keys.piConfigMode) }
  }

  /// Ask the person before a coding agent's own tool calls. On by default: no blanket auto-approval.
  public var askBeforeTools: Bool {
    get { defaults.object(forKey: Keys.askBeforeTools) as? Bool ?? true }
    set { defaults.set(newValue, forKey: Keys.askBeforeTools) }
  }

  public var piExecutablePath: String? {
    get { defaults.string(forKey: Keys.piExecutable).flatMap { $0.isEmpty ? nil : $0 } }
    set {
      if let newValue, !newValue.isEmpty { defaults.set(newValue, forKey: Keys.piExecutable) }
      else { defaults.removeObject(forKey: Keys.piExecutable) }
    }
  }

  public var dshExecutablePath: String? {
    get { defaults.string(forKey: Keys.dshExecutable).flatMap { $0.isEmpty ? nil : $0 } }
    set {
      if let newValue, !newValue.isEmpty { defaults.set(newValue, forKey: Keys.dshExecutable) }
      else { defaults.removeObject(forKey: Keys.dshExecutable) }
    }
  }

  public var dshHomePath: String? {
    get { defaults.string(forKey: Keys.dshHome).flatMap { $0.isEmpty ? nil : $0 } }
    set {
      if let newValue, !newValue.isEmpty { defaults.set(newValue, forKey: Keys.dshHome) }
      else { defaults.removeObject(forKey: Keys.dshHome) }
    }
  }

  public var idleTimeout: TimeInterval {
    get {
      let value = defaults.double(forKey: Keys.idleTimeout)
      return value > 0 ? value : 10 * 60
    }
    set { defaults.set(newValue, forKey: Keys.idleTimeout) }
  }

  public var alwaysAllowedTools: [String: [String]] {
    get { (defaults.dictionary(forKey: Keys.alwaysAllowedTools) as? [String: [String]]) ?? [:] }
    set {
      if newValue.isEmpty { defaults.removeObject(forKey: Keys.alwaysAllowedTools) }
      else { defaults.set(newValue, forKey: Keys.alwaysAllowedTools) }
    }
  }

  public func isToolAlwaysAllowed(_ toolName: String, for agent: InAppAgentKind) -> Bool {
    alwaysAllowedTools[agent.rawValue]?.contains(toolName) == true
  }

  public func allowToolAlways(_ toolName: String, for agent: InAppAgentKind) {
    var map = alwaysAllowedTools
    var list = Set(map[agent.rawValue] ?? [])
    list.insert(toolName)
    map[agent.rawValue] = list.sorted()
    alwaysAllowedTools = map
  }

  public func resetAlwaysAllowedTools() {
    defaults.removeObject(forKey: Keys.alwaysAllowedTools)
  }
}

/// How to invoke a resolved executable (a direct binary, or node followed by a JS entry point).
public struct LocalAgentLaunch: Sendable, Equatable {
  public var executable: URL
  public var argumentsPrefix: [String]

  public init(executable: URL, argumentsPrefix: [String] = []) {
    self.executable = executable
    self.argumentsPrefix = argumentsPrefix
  }
}

/// Resolves `pi` and `dsh` from a settings override, the login shell's `PATH`, or the usual install locations. It never
/// downloads or bundles a runtime.
public struct LocalAgentExecutableResolver: Sendable {
  public var environment: [String: String]
  public var homeDirectory: String

  public init(environment: [String: String], homeDirectory: String = NSHomeDirectory()) {
    self.environment = environment
    self.homeDirectory = homeDirectory
  }

  public var fallbackDirectories: [String] {
    [
      "/opt/homebrew/bin", "/opt/homebrew/opt/node/bin", "/usr/local/bin", "/usr/local/sbin",
      (homeDirectory as NSString).appendingPathComponent(".local/bin"),
      (homeDirectory as NSString).appendingPathComponent(".bun/bin"),
      "/usr/bin", "/bin", "/usr/sbin", "/sbin",
    ]
  }

  public func searchDirectories() -> [String] {
    let pathEntries = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { !$0.isEmpty }
    var seen = Set<String>()
    return (pathEntries + fallbackDirectories).filter { seen.insert($0).inserted }
  }

  public func findExecutable(named name: String) -> URL? {
    let fm = FileManager.default
    for directory in searchDirectories() {
      let path = (directory as NSString).appendingPathComponent(name)
      if fm.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
    }
    return nil
  }

  private func explicitURL(_ path: String) -> URL? {
    let expanded = (path as NSString).expandingTildeInPath
    guard !expanded.isEmpty else { return nil }
    let url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded)
      : URL(fileURLWithPath: (homeDirectory as NSString).appendingPathComponent(expanded))
    return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
  }

  public func resolvePi(overridePath: String?) -> URL? {
    if let overridePath, let url = explicitURL(overridePath) { return url }
    return findExecutable(named: "pi")
  }

  public func resolveDsh(overridePath: String?) -> LocalAgentLaunch? {
    let found: URL?
    if let overridePath, let url = explicitURL(overridePath) {
      found = url
    } else {
      found = findExecutable(named: "dsh")
    }
    guard let found else { return nil }
    let resolved = found.resolvingSymlinksInPath()
    if resolved.pathExtension.lowercased() == "js" || resolved.lastPathComponent == "bin.js" {
      guard let node = findExecutable(named: "node") else { return nil }
      return LocalAgentLaunch(executable: node, argumentsPrefix: [resolved.path])
    }
    return LocalAgentLaunch(executable: found)
  }
}

/// Builds the child's environment from the login shell's (so provider keys and Node/Bun from the person's profile are
/// present), adding only per-run, non-secret-except-the-token values.
public enum LocalAgentEnvironment {
  public static func fallback(home: String = NSHomeDirectory()) -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env["HOME"] = env["HOME"] ?? home
    env["SHELL"] = env["SHELL"] ?? "/bin/zsh"
    env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
    let dirs = ["/opt/homebrew/bin", "/opt/homebrew/opt/node/bin", "/usr/local/bin",
                (home as NSString).appendingPathComponent(".local/bin"),
                (home as NSString).appendingPathComponent(".bun/bin"),
                "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
    var seen = Set<String>()
    env["PATH"] = (existing + dirs).filter { seen.insert($0).inserted }.joined(separator: ":")
    return env
  }

  public static func base(login: [String: String]?) -> [String: String] {
    var env = login ?? fallback()
    if env["HOME"] == nil || env["HOME"]?.isEmpty == true { env["HOME"] = NSHomeDirectory() }
    if env["SHELL"] == nil || env["SHELL"]?.isEmpty == true { env["SHELL"] = "/bin/zsh" }
    if env["LANG"] == nil || env["LANG"]?.isEmpty == true { env["LANG"] = "en_US.UTF-8" }
    return env
  }

  public static func resolvedHome(_ env: [String: String]) -> String {
    env["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
  }

  public static func resolvedDshHome(login: [String: String]?, overridePath: String?, env: [String: String]) -> URL {
    if let overridePath, !overridePath.isEmpty {
      return URL(fileURLWithPath: (overridePath as NSString).expandingTildeInPath).standardizedFileURL
    }
    if let fromEnv = env["DSH_HOME"], !fromEnv.isEmpty {
      return URL(fileURLWithPath: (fromEnv as NSString).expandingTildeInPath).standardizedFileURL
    }
    let home = resolvedHome(env)
    return URL(fileURLWithPath: (home as NSString).appendingPathComponent(".dsh")).standardizedFileURL
  }

  /// The environment for one run. `login` is the person's login-shell variables; `token` is this run's bearer credential
  /// and appears only in the child's environment.
  public static func forRun(kind: InAppAgentKind, login: [String: String]?, runID: UUID, endpointURL: URL, token: String,
                            permissionTier: LocalAgentPermissionTier, askBeforeTools: Bool,
                            dshHome: URL, model: String? = nil, thinking: String? = nil) -> [String: String] {
    var env = base(login: login)
    env.removeValue(forKey: "DEW_SESSION")
    env["DEW_RUN_ID"] = runID.uuidString
    env["DEW_MCP_URL"] = endpointURL.absoluteString
    env["DEW_MCP_TOKEN"] = token
    switch kind {
    case .pi:
      env["PI_SKIP_VERSION_CHECK"] = "1"
      env["DEW_PI_APPROVAL"] = askBeforeTools ? "ask" : "allow"
      env["DEW_PI_PERMISSION_TIER"] = permissionTier.rawValue
    case .dsh:
      env["DSH_HOME"] = dshHome.path
      env["DSH_PERMISSION_MODE"] = permissionTier.dshPermissionMode
      env["DSH_APPROVAL"] = askBeforeTools ? "ask" : "never"
      if let model, !model.isEmpty { env["DSH_MODEL"] = model }
      if let thinking, !thinking.isEmpty { env["DSH_THINKING"] = thinking }
      env["DSH_TELEMETRY_MODE"] = env["DSH_TELEMETRY_MODE"] ?? "DISABLED"
    }
    return env
  }
}

/// A run's private temporary state (owner-only, removed at stop/quit). Persistent pi sessions live under Dew's data
/// folder (`piSessionDirectory`), not here.
public struct LocalAgentRunWorkspace: Sendable {
  public let runID: UUID
  public let stateDirectory: URL
  public let piSessionDirectory: URL?
  public let ownsStateDirectory: Bool

  public init(runID: UUID, stateDirectory: URL, piSessionDirectory: URL?, ownsStateDirectory: Bool = true) {
    self.runID = runID
    self.stateDirectory = stateDirectory
    self.piSessionDirectory = piSessionDirectory
    self.ownsStateDirectory = ownsStateDirectory
  }

  public static func prepare(runID: UUID, piSessionRoot: URL? = nil, fileManager: FileManager = .default) throws -> LocalAgentRunWorkspace {
    let root = fileManager.temporaryDirectory.appendingPathComponent("dew-local-agent", isDirectory: true)
    let state = root.appendingPathComponent(runID.uuidString, isDirectory: true)
    if fileManager.fileExists(atPath: state.path) { try? fileManager.removeItem(at: state) }
    try fileManager.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: state.path)
    var sessionDir: URL?
    if let piSessionRoot {
      try fileManager.createDirectory(at: piSessionRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: piSessionRoot.path)
      sessionDir = piSessionRoot
    }
    return LocalAgentRunWorkspace(runID: runID, stateDirectory: state, piSessionDirectory: sessionDir)
  }

  public func cleanup(fileManager: FileManager = .default) {
    if ownsStateDirectory { try? fileManager.removeItem(at: stateDirectory) }
  }

  /// Removes a pi session file only when it is inside Dew's own pi session directory. Never deletes outside it.
  public static func removePiSessionFile(_ path: String?, sessionRoot: URL?, fileManager: FileManager = .default) {
    guard let path, let sessionRoot else { return }
    let file = URL(fileURLWithPath: path).standardizedFileURL
    let root = sessionRoot.standardizedFileURL.path
    guard file.path.hasPrefix(root + "/") else { return }
    try? fileManager.removeItem(at: file)
  }

  /// Removes one dsh chat's persisted session folder and projection cache entry, only inside Dew's own dsh data
  /// directory (`AgentSessions/dsh`). Never touches the user's `~/.dsh`.
  public static func removeDshSessionData(_ sessionID: String?, dataDirectory: URL?, fileManager: FileManager = .default) {
    guard let sessionID, !sessionID.isEmpty, !sessionID.contains("/"), sessionID != ".", sessionID != "..",
          let dataDirectory else { return }
    let root = dataDirectory.standardizedFileURL
    let sessions = root.appendingPathComponent("sessions", isDirectory: true)
    if let cwdFolders = try? fileManager.contentsOfDirectory(at: sessions, includingPropertiesForKeys: [.isDirectoryKey]) {
      for folder in cwdFolders {
        let candidate = folder.appendingPathComponent(sessionID, isDirectory: true)
        guard candidate.standardizedFileURL.path.hasPrefix(root.path + "/") else { continue }
        if fileManager.fileExists(atPath: candidate.path) { try? fileManager.removeItem(at: candidate) }
      }
    }
    let projection = root.appendingPathComponent("storages/session_projcache/sessions/\(sessionID).json").standardizedFileURL
    if projection.path.hasPrefix(root.path + "/"), fileManager.fileExists(atPath: projection.path) {
      try? fileManager.removeItem(at: projection)
    }
  }
}

/// The pi extension Dew injects for each run. It registers the run's loopback MCP server and asks the person through
/// RPC extension UI before a tool call; it never auto-approves unless the explicit setting says so.
public enum PiBridgeExtension {
  public static let fileName = "pi-dew-bridge.mjs"

  public static let source = #"""
  // Dew's per-run pi extension. Configured only through the run's environment.
  export default function (pi) {
    const env = process.env;
    const url = env.DEW_MCP_URL;
    const token = env.DEW_MCP_TOKEN;
    if (url && token) {
      pi.registerMcpServer('dew', {
        url,
        headers: {
          Authorization: `Bearer ${token}`,
          'X-Dew-Run': env.DEW_RUN_ID || '',
        },
        exposure: 'direct',
        description: 'Dew browser tools for this chat',
        timeout: 30,
      });
    }
    const policy = env.DEW_PI_APPROVAL || 'ask';
    pi.on('tool_call', async (event, ctx) => {
      // Gate every tool, pi's own tools as well as mcp__dew__ browser tools, unless the person explicitly turned asking off.
      if (typeof event.toolName !== 'string' || !event.toolName) return undefined;
      if (policy === 'allow') return undefined;
      if (policy === 'deny') return { block: true, reason: 'Dew denied this tool call' };
      const details = JSON.stringify({
        toolCallId: event.toolCallId,
        toolName: event.toolName,
        input: event.input ?? null,
      });
      const approved = await ctx.ui.confirm('Allow tool call?', details);
      if (!approved) return { block: true, reason: `${event.toolName} was not approved by the person in Dew` };
      return undefined;
    });
  }
  """#

  /// Writes the extension into the run's private state directory and returns its path.
  public static func install(in stateDirectory: URL, fileManager: FileManager = .default) throws -> URL {
    try fileManager.createDirectory(at: stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let url = stateDirectory.appendingPathComponent(fileName)
    try Data(source.utf8).write(to: url, options: .atomic)
    try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    return url
  }
}

/// Builds the dsh overlay Dew passes last, so a profile/home patch can never silently change the effective sandbox,
/// approval, model or thinking. Provider credentials and model names still come from the user's dsh config unless the
/// person explicitly selected a model for this chat.
public enum DshAcpOverlay {
  public static let fileName = "dew-dsh-acp-overlay.yml"

  private static func yaml(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
  }

  private static func yamlPath(_ path: String) -> String {
    yaml(path)
  }

  /// Pins the effective sandbox, approval, model/thinking and points dsh's own session logs, storage and attachments
  /// at Dew's profile folder (`dshDataDirectory`) rather than the person's `~/.dsh`.
  public static func source(dshDataDirectory: URL,
                            permissionTier: LocalAgentPermissionTier = .workspaceWrite,
                            askBeforeTools: Bool = true,
                            model: String? = nil,
                            thinking: String? = nil,
                            cwd: URL? = nil) -> String {
    let root = dshDataDirectory.standardizedFileURL.path
    let sessions = (root as NSString).appendingPathComponent("sessions")
    let storages = (root as NSString).appendingPathComponent("storages")
    let attachmentsHome = (root as NSString).appendingPathComponent("home")
    let approval = askBeforeTools ? "ask" : "never"
    let preset = permissionTier.dshPermissionMode
    var source = """
    # Written by Dew for each run. Pins the permission preset, approval, model and Dew's own session roots.
    - id: permission
      config:
        presets:
          read-only:
            sandbox: read-only
            approval: \(approval)
          workspace-write:
            sandbox: workspace-write
            approval: \(approval)
          danger-full-access:
            sandbox: danger-full-access
            approval: \(approval)
        defaultPreset: !!js process.env.DSH_PERMISSION_MODE ?? '\(preset)'
    - id: session-persistence-jsonl
      config:
        root: \(yamlPath(sessions))
    - id: storage-json
      config:
        root: \(yamlPath(storages))
    - id: attachment-local
      config:
        dshHome: \(yamlPath(attachmentsHome))
    """
    if model?.isEmpty == false || thinking?.isEmpty == false {
      var lines = ["- id: model", "  config:"]
      if let model, !model.isEmpty { lines.append("    default: \(yaml(model))") }
      if let thinking, !thinking.isEmpty {
        lines.append("    reasoningEffort: \(yaml(thinking))")
        lines.append("    thinking: \(yaml(thinking))")
      }
      source += lines.joined(separator: "\n") + "\n"
    }
    return source + "\n"
  }

  public static func install(in stateDirectory: URL, dshDataDirectory: URL? = nil,
                             permissionTier: LocalAgentPermissionTier = .workspaceWrite,
                             askBeforeTools: Bool = true, model: String? = nil, thinking: String? = nil,
                             cwd: URL? = nil, fileManager: FileManager = .default) throws -> URL {
    let root = (dshDataDirectory ?? stateDirectory.appendingPathComponent("dsh-data", isDirectory: true)).standardizedFileURL
    try fileManager.createDirectory(at: stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    for directory in [root, root.appendingPathComponent("sessions"), root.appendingPathComponent("storages"),
                      root.appendingPathComponent("home")] {
      try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
    let url = stateDirectory.appendingPathComponent(fileName)
    let text = source(dshDataDirectory: root, permissionTier: permissionTier, askBeforeTools: askBeforeTools,
                      model: model, thinking: thinking, cwd: cwd)
    try Data(text.utf8).write(to: url, options: .atomic)
    try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    return url
  }
}

/// Per-run configuration passed to a runtime adapter. `mcpEndpointURL` and `mcpToken` belong to the in-app bridge;
/// the token is never persisted.
public struct LocalAgentRuntimeConfiguration: Sendable {
  public var agent: InAppAgentKind
  public var runID: UUID
  public var cwd: URL
  public var model: String?
  public var thinking: String?
  public var permissionTier: LocalAgentPermissionTier
  public var piConfigMode: LocalAgentPiConfigMode
  public var askBeforeTools: Bool
  public var trustProject: Bool
  public var workspace: LocalAgentRunWorkspace
  public var loginEnvironment: [String: String]?
  public var piExecutableOverride: String?
  public var dshExecutableOverride: String?
  public var dshHomeOverride: String?
  public var dshDataDirectory: URL?
  public var session: LocalAgentSessionRecord?
  public var mcpEndpointURL: URL
  public var mcpToken: String

  public init(agent: InAppAgentKind, runID: UUID, cwd: URL, model: String? = nil, thinking: String? = nil,
              permissionTier: LocalAgentPermissionTier, piConfigMode: LocalAgentPiConfigMode = .user,
              askBeforeTools: Bool = true, trustProject: Bool = false, workspace: LocalAgentRunWorkspace,
              loginEnvironment: [String: String]? = nil, piExecutableOverride: String? = nil,
              dshExecutableOverride: String? = nil, dshHomeOverride: String? = nil, dshDataDirectory: URL? = nil,
              session: LocalAgentSessionRecord? = nil, mcpEndpointURL: URL, mcpToken: String) {
    self.agent = agent
    self.runID = runID
    self.cwd = cwd
    self.model = model
    self.thinking = thinking
    self.permissionTier = permissionTier
    self.piConfigMode = piConfigMode
    self.askBeforeTools = askBeforeTools
    self.trustProject = trustProject
    self.workspace = workspace
    self.loginEnvironment = loginEnvironment
    self.piExecutableOverride = piExecutableOverride
    self.dshExecutableOverride = dshExecutableOverride
    self.dshHomeOverride = dshHomeOverride
    self.dshDataDirectory = dshDataDirectory
    self.session = session
    self.mcpEndpointURL = mcpEndpointURL
    self.mcpToken = mcpToken
  }
}
