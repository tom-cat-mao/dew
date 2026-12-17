import XCTest
@testable import DewCore

final class LocalAgentConfigurationTests: XCTestCase {
  func testExecutableResolverFindsPiAndNodeDsh() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dew-bin-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let pi = dir.appendingPathComponent("pi")
    let node = dir.appendingPathComponent("node")
    let dshJs = dir.appendingPathComponent("bin.js")
    for (url, text) in [(pi, "#!/bin/sh\n"), (node, "#!/bin/sh\n"), (dshJs, "#!/usr/bin/env node\n")] {
      try text.write(to: url, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
    let resolver = LocalAgentExecutableResolver(environment: ["PATH": dir.path, "HOME": NSHomeDirectory()])
    XCTAssertEqual(resolver.resolvePi(overridePath: nil)?.path, pi.path)
    XCTAssertEqual(resolver.resolvePi(overridePath: pi.path)?.path, pi.path)
    let dsh = try XCTUnwrap(resolver.resolveDsh(overridePath: dshJs.path))
    XCTAssertEqual(dsh.executable.path, node.path)
    XCTAssertEqual(dsh.argumentsPrefix, [dshJs.path])
    let direct = try XCTUnwrap(resolver.resolveDsh(overridePath: pi.path))
    XCTAssertEqual(direct.executable.path, pi.path)
    XCTAssertTrue(direct.argumentsPrefix.isEmpty)
    let missing = LocalAgentExecutableResolver(environment: ["PATH": "/nonexistent", "HOME": NSHomeDirectory()])
    XCTAssertNotEqual(missing.resolvePi(overridePath: "/nonexistent/pi")?.path, "/nonexistent/pi")
  }

  func testWorkspaceIsPrivateTemporaryAndCleanedUp() throws {
    let runID = UUID()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("dew-pi-sessions-test-\(runID.uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = try LocalAgentRunWorkspace.prepare(runID: runID, piSessionRoot: root)
    defer { workspace.cleanup() }
    let attrs = try FileManager.default.attributesOfItem(atPath: workspace.stateDirectory.path)
    XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    let ext = try PiBridgeExtension.install(in: workspace.stateDirectory)
    XCTAssertTrue(FileManager.default.fileExists(atPath: ext.path))
    let overlay = try DshAcpOverlay.install(in: workspace.stateDirectory)
    XCTAssertTrue(FileManager.default.fileExists(atPath: overlay.path))
    workspace.cleanup()
    XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.stateDirectory.path))
  }

  func testDshSessionDataCleanupStaysInsideDewDirectory() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("dew-dsh-data-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let sessionID = UUID().uuidString
    let sessionDir = root.appendingPathComponent("sessions/--tmp-project--/\(sessionID)")
    try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
    let cacheDir = root.appendingPathComponent("storages/session_projcache/sessions")
    try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    let cache = cacheDir.appendingPathComponent("\(sessionID).json")
    try Data("{}".utf8).write(to: cache)
    LocalAgentRunWorkspace.removeDshSessionData(sessionID, dataDirectory: root)
    XCTAssertFalse(FileManager.default.fileExists(atPath: sessionDir.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    // Rejects traversal / separators and never touches anything outside the root.
    LocalAgentRunWorkspace.removeDshSessionData("../outside", dataDirectory: root)
    LocalAgentRunWorkspace.removeDshSessionData(sessionID, dataDirectory: nil)
  }

  @MainActor
  func testPreferencesDefaultsAndRoundTrip() {
    let suite = "dew-local-agent-prefs-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = LocalAgentPreferences(defaults: defaults)
    XCTAssertTrue(preferences.isEnabled)
    XCTAssertEqual(preferences.defaultAgent, .pi)
    XCTAssertTrue(preferences.askBeforeTools)
    XCTAssertEqual(preferences.fileAccess, .workspaceWrite)
    XCTAssertEqual(preferences.piConfigMode, .user)
    XCTAssertNil(preferences.model(for: .pi))
    preferences.isEnabled = false
    preferences.defaultAgent = .dsh
    preferences.setModel("provider/model", for: .dsh)
    preferences.thinking = "low"
    preferences.fileAccess = .workspaceWrite
    preferences.piConfigMode = .clean
    preferences.askBeforeTools = false
    preferences.workingFolderPath = "/tmp/project"
    preferences.idleTimeout = 120
    XCTAssertFalse(preferences.isEnabled)
    XCTAssertEqual(preferences.defaultAgent, .dsh)
    XCTAssertEqual(preferences.model(for: .dsh), "provider/model")
    XCTAssertNil(preferences.model(for: .pi))
    XCTAssertEqual(preferences.thinking, "low")
    XCTAssertEqual(preferences.fileAccess, .workspaceWrite)
    XCTAssertEqual(preferences.piConfigMode, .clean)
    XCTAssertFalse(preferences.askBeforeTools)
    XCTAssertEqual(preferences.workingFolderPath, "/tmp/project")
    XCTAssertEqual(preferences.idleTimeout, 120)
  }
  func testDshOverlayPinsSandboxApprovalAndModel() throws {
    let data = URL(fileURLWithPath: "/tmp/dew-dsh-data")
    let ask = DshAcpOverlay.source(dshDataDirectory: data, permissionTier: .workspaceWrite,
                                   askBeforeTools: true, model: "provider/model", thinking: "high")
    XCTAssertTrue(ask.contains("sandbox: workspace-write"))
    XCTAssertTrue(ask.contains("approval: ask"))
    XCTAssertTrue(ask.contains("default: 'provider/model'"))
    XCTAssertTrue(ask.contains("reasoningEffort: 'high'"))
    let full = DshAcpOverlay.source(dshDataDirectory: data, permissionTier: .dangerFullAccess, askBeforeTools: true)
    XCTAssertTrue(full.contains("sandbox: danger-full-access"))
    XCTAssertTrue(full.contains("approval: ask"), "askBeforeTools still gates full-access presets")
    let noAsk = DshAcpOverlay.source(dshDataDirectory: data, permissionTier: .readOnly, askBeforeTools: false)
    XCTAssertTrue(noAsk.contains("sandbox: read-only"))
    XCTAssertTrue(noAsk.contains("approval: never"))
    let env = LocalAgentEnvironment.forRun(kind: .dsh, login: ["PATH": "/usr/bin"],
                                           runID: UUID(), endpointURL: URL(string: "http://127.0.0.1:1/runs/x/mcp")!,
                                           token: "token", permissionTier: .dangerFullAccess, askBeforeTools: true,
                                           dshHome: URL(fileURLWithPath: "/tmp/dsh"), model: "provider/model", thinking: "high")
    XCTAssertEqual(env["DSH_PERMISSION_MODE"], "danger-full-access")
    XCTAssertEqual(env["DSH_APPROVAL"], "ask")
    XCTAssertEqual(env["DSH_MODEL"], "provider/model")
    XCTAssertEqual(env["DSH_THINKING"], "high")
  }

  func testDshProcessKeySeparatesWorkspaceWriteCwdsAndPinnedValues() throws {
    var a = try makeTestRuntimeConfiguration(agent: .dsh)
    a.cwd = URL(fileURLWithPath: "/tmp/project-a")
    a.permissionTier = .workspaceWrite
    var b = a
    b.cwd = URL(fileURLWithPath: "/tmp/project-b")
    XCTAssertNotEqual(DshAcpRuntime.stableKey(for: a), DshAcpRuntime.stableKey(for: b),
                      "workspace-write chats with different cwd never share one process")
    var c = a
    c.model = "provider/model"
    XCTAssertNotEqual(DshAcpRuntime.stableKey(for: a), DshAcpRuntime.stableKey(for: c))
    var d = a
    d.askBeforeTools = false
    XCTAssertNotEqual(DshAcpRuntime.stableKey(for: a), DshAcpRuntime.stableKey(for: d))
    var e = a
    e.permissionTier = .readOnly
    XCTAssertNotEqual(DshAcpRuntime.stableKey(for: a), DshAcpRuntime.stableKey(for: e))
  }

  func testPiBridgeGatesEveryToolAndHonorsAskSetting() {
    XCTAssertTrue(PiBridgeExtension.source.contains("Gate every tool"))
    XCTAssertFalse(PiBridgeExtension.source.contains("startsWith('mcp__dew__')"), "browser tools are not the only gated tools")
    let off = LocalAgentEnvironment.forRun(kind: .pi, login: ["PATH": "/usr/bin"], runID: UUID(),
                                           endpointURL: URL(string: "http://127.0.0.1:1/runs/x/mcp")!,
                                           token: "token", permissionTier: .workspaceWrite, askBeforeTools: false,
                                           dshHome: URL(fileURLWithPath: "/tmp/dsh"))
    XCTAssertEqual(off["DEW_PI_APPROVAL"], "allow")
  }

}
