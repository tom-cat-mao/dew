import XCTest
@testable import DewCore

@MainActor
final class InAppAgentModelsTests: XCTestCase {
  func testTokenGenerationAndComparison() {
    let one = InAppRunToken.generate()
    let two = InAppRunToken.generate()
    XCTAssertEqual(one.count, 64)
    XCTAssertNotEqual(one, two)
    XCTAssertTrue(InAppRunToken.constantTimeEquals(one, one))
    XCTAssertFalse(InAppRunToken.constantTimeEquals(one, two))
    XCTAssertFalse(InAppRunToken.constantTimeEquals(one, String(one.dropLast())))
    XCTAssertTrue(InAppRunToken.bearer("Bearer \(one)", matches: one))
    XCTAssertTrue(InAppRunToken.bearer("bearer \(one)", matches: one))
    XCTAssertFalse(InAppRunToken.bearer("Basic \(one)", matches: one))
    XCTAssertFalse(InAppRunToken.bearer("Bearer \(two)", matches: one))
    XCTAssertFalse(InAppRunToken.bearer(nil, matches: one))
  }

  func testInAppIdentityUsesStableGrantKeyAndRun() {
    XCTAssertEqual(InAppAgentKind.pi.grantKey, "inapp:pi")
    XCTAssertEqual(InAppAgentKind.dsh.grantKey, "inapp:dsh")
    let session = AgentSession(pid: 4242, started: 1234.5)
    let identity = AgentIdentity.inApp(kind: .pi, session: session, run: "chat-1", runTitle: "Fix login")
    XCTAssertTrue(identity.isInApp)
    XCTAssertEqual(identity.name, "pi")
    XCTAssertEqual(identity.key, "inapp:pi")
    XCTAssertEqual(identity.kind, .agent)
    XCTAssertEqual(identity.sessionKind, .own)
    XCTAssertEqual(identity.session, session)
    XCTAssertEqual(identity.run, "chat-1")
    XCTAssertEqual(identity.runTitle, "Fix login")
    XCTAssertNil(identity.signer)
    XCTAssertFalse(identity.isUnverifiedAgent)
    let dsh = AgentIdentity.inApp(kind: .dsh, session: session, run: "chat-2")
    XCTAssertEqual(dsh.key, "inapp:dsh")
    XCTAssertTrue(dsh.isInApp)
  }

  func testChatScopedGrantDoesNotLeakAcrossDshSessions() {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("dew-grants-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let session = AgentSession(pid: 5000, started: 999)
    var runAlive = true
    let store = AgentGrantStore(file: file, isAlive: { _ in true }, isRunAlive: { _ in runAlive })
    let first = AgentIdentity.inApp(kind: .dsh, session: session, run: "chat-a")
    let second = AgentIdentity.inApp(kind: .dsh, session: session, run: "chat-b")
    store.record(AgentGrant(agentKey: first.key, agentName: first.name, site: "example.com", scope: .session(session),
                            allowed: true, run: first.run), session: session)
    XCTAssertEqual(store.access(for: first, site: "example.com"), .allowed)
    XCTAssertEqual(store.access(for: second, site: "example.com"), .ask)
    // An always answer for the agent covers every chat.
    store.record(AgentGrant(agentKey: first.key, agentName: first.name, site: "example.com", scope: .always,
                            allowed: true), session: session)
    XCTAssertEqual(store.access(for: first, site: "example.com"), .allowed)
    XCTAssertEqual(store.access(for: second, site: "example.com"), .allowed)
    // Remove the always grant; the session grant is gone after it was replaced. A new chat-scoped grant expires with its run.
    store.removeAll(agentKey: first.key)
    let third = AgentIdentity.inApp(kind: .dsh, session: session, run: "chat-c")
    store.record(AgentGrant(agentKey: third.key, agentName: third.name, site: "example.org", scope: .session(session),
                            allowed: true, run: third.run), session: session)
    XCTAssertEqual(store.access(for: third, site: "example.org"), .allowed)
    runAlive = false
    XCTAssertEqual(store.access(for: third, site: "example.org"), .ask)
    store.prune()
    XCTAssertTrue(store.grants.isEmpty)
  }


  func testAlwaysGrantAppliesAcrossRunsButRunScopedDoesNot() {
    let firstRun = UUID()
    let secondRun = UUID()
    let session = AgentSession(pid: 20, started: 200)
    let first = AgentIdentity.inApp(kind: .dsh, session: session, run: firstRun.uuidString)
    let second = AgentIdentity.inApp(kind: .dsh, session: session, run: secondRun.uuidString)
    let always = AgentGrant(agentKey: InAppAgentKind.dsh.grantKey, agentName: "dsh", site: "example.com",
                            scope: .always, allowed: true)
    let scoped = AgentGrant(agentKey: InAppAgentKind.dsh.grantKey, agentName: "dsh", site: "example.com",
                            scope: .session(session), allowed: true, run: firstRun.uuidString)
    XCTAssertTrue(always.applies(to: first, site: "example.com", kind: .control))
    XCTAssertTrue(always.applies(to: second, site: "example.com", kind: .control))
    XCTAssertTrue(scoped.applies(to: first, site: "example.com", kind: .control))
    XCTAssertFalse(scoped.applies(to: second, site: "example.com", kind: .control))
  }

  func testLocalThreadKindAndPredicates() {
    XCTAssertEqual(AgentThread.Kind(rawValue: "local"), .local)
    let thread = AgentThread(kind: .local, agentName: "pi", sourceWorkspaceID: nil, sourceProfileID: nil, surface: .hub)
    XCTAssertTrue(thread.isEmpty)
    XCTAssertTrue(thread.isUnstartedHubChat)
    XCTAssertEqual(thread.displayTitle, "pi")
  }
  func testChatScopedGrantKeepsAlwaysAndRunRemovalAndConsumeOnce() {
    let session = AgentSession(pid: 900, started: 9)
    var alive = true
    let store = AgentGrantStore(file: nil, isAlive: { _ in true }, isRunAlive: { _ in alive })
    let runA = UUID().uuidString
    let runB = UUID().uuidString
    let agentA = AgentIdentity.inApp(kind: .dsh, session: session, run: runA)
    let agentB = AgentIdentity.inApp(kind: .dsh, session: session, run: runB)
    store.record(AgentGrant(agentKey: agentA.key, agentName: "dsh", site: "example.com", scope: .always,
                            allowed: true), session: session)
    store.record(AgentGrant(agentKey: agentA.key, agentName: "dsh", site: "example.com",
                            scope: .session(session), allowed: false, run: runA), session: session)
    XCTAssertEqual(store.access(for: agentA, site: "example.com"), .denied)
    XCTAssertEqual(store.access(for: agentB, site: "example.com"), .allowed,
                   "a chat-scoped deny must not delete the agent-wide Always answer")
    XCTAssertEqual(store.grants.filter { $0.scope == .always }.count, 1)
    store.record(AgentGrant(agentKey: agentA.key, agentName: "dsh", site: "site.example",
                            scope: .session(session), allowed: true, run: runA), session: session)
    store.remove(run: runA)
    XCTAssertEqual(store.access(for: agentA, site: "site.example"), .ask)
    XCTAssertEqual(store.access(for: agentB, site: "site.example"), .ask)
    XCTAssertEqual(store.access(for: agentB, site: "example.com"), .allowed)

    let now = Date()
    store.record(AgentGrant(agentKey: agentA.key, agentName: "dsh", site: "once.example",
                            scope: .once(session, until: now.addingTimeInterval(600)), allowed: true, run: runA),
                 session: session)
    guard case .allowedOnce = store.consumeAccess(for: agentA, site: "once.example") else {
      return XCTFail("first consume uses the late once answer")
    }
    XCTAssertEqual(store.consumeAccess(for: agentA, site: "once.example"), .ask,
                   "the second concurrent/next consume must not get the same once answer")
    alive = false
    _ = store.access(for: agentB, site: "example.com")
    XCTAssertFalse(store.grants.contains { $0.run == runA }, "chat-scoped answers go with their run")
  }

}
