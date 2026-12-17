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
    XCTAssertEqual(preferences.fileAccess, .dangerFullAccess)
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
}
