#if DEW_HARNESS_BUNDLE
@testable import Dew
#endif
import AppKit
import DewCore

/// Deterministic fake-runtime unit-style and UI/E2E tests for the native local-agent chat UI and store.
extension UISuites {
  func addLocalAgentTests(_ s: E2ESuite) {
    s.test("local agent: fake runtime streaming, reasoning, tools, approval, error/retry, and transcript round-trip",
           timeout: 30, requires: [.shellDriver]) { ctx in
      let _ = try await ctx.shell()
      let app = try ctx.unwrap((NSApp.delegate as? AppDelegate)?.appState, "app state")
      let store = LocalAgentStore.forApp(app)
      let fake = FakeLocalAgentRuntime()
      let previousRuntime = store.runtime
      store.connectRuntime(fake)
      ctx.onCleanup {
        store.connectRuntime(previousRuntime)
      }

      let thread = store.createNewThread(in: app, surface: .hub, agent: .pi, openInHub: false)
      ctx.onCleanup {
        store.disposeThread(thread.id)
        app.actions.deleteAgentThread(thread.id)
      }

      ctx.expect(store.isLocalThread(thread), "created thread is recognized as local")
      ctx.expect(store.recentLocalThreads().contains(where: { $0.id == thread.id }), "thread appears in recent local threads")

      try await ctx.step("streaming thinking, tool, and markdown settle and persist") {
        fake.enqueue(.init(
          sessionID: "pi-session-1",
          steps: [
            .thinking("Analyzing files."),
            .toolStart(callID: "t1", name: "read_file", title: "Read Package.swift", args: "{\"path\":\"Package.swift\"}"),
            .toolFinish(callID: "t1", status: .completed, output: "OK", openedURL: URL(string: "https://example.com")),
            .text("# Heading\n\nHello **Dew**.\n\n```swift\nlet x = 1\n```"),
            .settle(),
          ]
        ))

        store.send(threadID: thread.id, text: "Inspect Package.swift")
        let transcript = store.transcript(for: thread.id)
        ctx.expectEqual(transcript.items.count, 2, "user + assistant items")

        if case .assistant(_, let agent, let segments, let status, _) = transcript.items[1] {
          ctx.expectEqual(agent, .pi, "agent is pi")
          ctx.expectEqual(status, .completed, "assistant turn completed")
          ctx.expectEqual(segments.count, 3, "reasoning + tool + markdown segments")
        } else {
          try ctx.fail("expected assistant item")
        }

        let persisted = try ctx.unwrap(app.library.agentThread(thread.id)?.transcript, "persisted transcript JSON")
        let decoded = try ctx.unwrap(LocalAgentTranscript.decode(persisted), "decoded transcript")
        ctx.expectEqual(decoded.meta.sessionID, "pi-session-1", "sessionID persisted in transcript meta")
        ctx.expectEqual(decoded.items.count, 2, "decoded item count matches")
      }

      try await ctx.step("approval request sets needsYou and resolves with allowOnce") {
        fake.enqueue(.init(
          steps: [
            .approval(kind: .command, title: "pi wants to run a command", detail: "Run tests",
                      lines: ["swift test"], toolName: "bash"),
          ],
          afterApprovalSteps: [
            .text("Tests passed."),
            .settle(),
          ]
        ))

        store.send(threadID: thread.id, text: "Run tests")
        let liveThread = try ctx.unwrap(app.library.agentThread(thread.id), "thread in library")
        ctx.expectEqual(liveThread.state, .needsYou, "thread state is needsYou while approval is pending")
        let reqID = try ctx.unwrap(liveThread.pendingRequest?.id, "pendingRequest id")

        store.resolveApproval(threadID: thread.id, requestID: reqID, decision: .allowOnce)
        let afterThread = try ctx.unwrap(app.library.agentThread(thread.id), "thread after approval")
        ctx.expectEqual(afterThread.state, .idle, "thread returns to idle after approval settles")
        ctx.expect(afterThread.pendingRequest == nil, "pendingRequest cleared")
      }

      try await ctx.step("recoverable error supports retry") {
        fake.enqueue(.init(steps: [
          .error(message: "Temporary failure", recoverable: true, nextStep: "Retry now"),
        ]))
        fake.enqueue(.init(steps: [
          .text("Recovered."),
          .settle(),
        ]))

        store.send(threadID: thread.id, text: "Trigger error")
        let failedTranscript = store.transcript(for: thread.id)
        if case .assistant(_, _, let segs, let status, _) = failedTranscript.items.last {
          ctx.expectEqual(status, .failed, "status is failed")
          ctx.expect(segs.contains {
            if case .error(_, let msg, _, _) = $0 { return msg == "Temporary failure" }
            return false
          }, "error segment recorded")
        } else {
          try ctx.fail("expected failed assistant item")
        }

        store.retryLastTurn(threadID: thread.id)
        let retried = store.transcript(for: thread.id)
        if case .assistant(_, _, _, let status, _) = retried.items.last {
          ctx.expectEqual(status, .completed, "retry succeeded")
        } else {
          try ctx.fail("expected retried assistant item")
        }
      }
    }

    s.test("local agent: hub chat page, markdown/tool/approval views, attachment strip, and right panel",
           timeout: 45, requires: [.shellDriver]) { ctx in
      let (_, w) = try await ctx.shell()
      let app = try ctx.unwrap((NSApp.delegate as? AppDelegate)?.appState, "app state")
      let store = LocalAgentStore.forApp(app)
      let fake = FakeLocalAgentRuntime()
      let previousRuntime = store.runtime
      store.connectRuntime(fake)
      ctx.onCleanup {
        store.connectRuntime(previousRuntime)
        app.rightPanel.showing = false
      }

      let hub = app.actions.ensureAgents()
      app.actions.goToWorkspace(hub, userInitiated: false)
      let thread = store.createNewThread(in: app, surface: .hub, agent: .pi, openInHub: true)
      ctx.onCleanup {
        store.disposeThread(thread.id)
        app.actions.deleteAgentThread(thread.id)
      }

      try await ctx.waitUntil("local chat page mounted in hub", timeout: 5) {
        !UIScenarios.views(of: LocalAgentChatPage.self, in: w.contentView).isEmpty
      }

      let page = try ctx.unwrap(UIScenarios.views(of: LocalAgentChatPage.self, in: w.contentView).first, "LocalAgentChatPage")
      let composer = try ctx.unwrap(UIScenarios.views(of: LocalAgentComposer.self, in: page).first, "LocalAgentComposer")

      composer.addAttachment(LocalAgentAttachment(kind: .file(
        url: URL(fileURLWithPath: "/tmp/demo.txt"),
        name: "demo.txt",
        detail: "12 bytes"
      )))
      ctx.expect(!UIScenarios.views(of: DewAgentChip.self, in: composer).isEmpty, "attachment chip shown in composer")

      fake.enqueue(.init(steps: [
        .thinking("Checking workspace."),
        .toolStart(callID: "c1", name: "read_file", title: "Read demo.txt", args: "{\"path\":\"demo.txt\"}"),
        .toolFinish(callID: "c1", status: .completed, output: "hello"),
        .text("## Result\n\n```txt\nhello\n```"),
        .approval(kind: .command, title: "pi wants to run a command", detail: "Echo hello",
                  lines: ["echo hello"], toolName: "bash"),
      ], afterApprovalSteps: [
        .text("\nDone."),
        .settle(),
      ]))

      store.send(threadID: thread.id, text: "Check demo.txt")

      try await ctx.waitUntil("assistant, reasoning, tool, code, and approval views rendered", timeout: 5) {
        !UIScenarios.views(of: LocalReasoningRow.self, in: page).isEmpty
          && !UIScenarios.views(of: LocalToolStepRow.self, in: page).isEmpty
          && !UIScenarios.views(of: LocalCodeBlockView.self, in: page).isEmpty
          && !UIScenarios.views(of: LocalApprovalRow.self, in: page).isEmpty
      }

      if let reqID = app.library.agentThread(thread.id)?.pendingRequest?.id {
        store.resolveApproval(threadID: thread.id, requestID: reqID, decision: .allowOnce)
      }

      try await ctx.waitUntil("approval settled", timeout: 5) {
        app.library.agentThread(thread.id)?.state == .idle
      }

      // Verify LocalAgentChatPanel hosts LocalAgentChatView with dewAgent.chat.close anchor
      if AppExtras.shell == nil {
        if let regular = app.library.workspaces.first(where: { !$0.isAgents }) {
          app.actions.goToWorkspace(regular, userInitiated: false)
        }
        app.toggleSideView(.assistant)
        try await ctx.waitUntil("right panel shows LocalAgentChatPanel", timeout: 5) {
          app.rightPanel.showing
            && app.rightPanel.sideViewType == .assistant
            && !UIScenarios.views(of: LocalAgentChatPanel.self, in: w.contentView).isEmpty
            && E2EViewFrames.frame("dewAgent.chat.close", in: w) != nil
        }
        app.rightPanel.showing = false
      } else {
        let panel = LocalAgentChatPanel(app: app)
        panel.frame = NSRect(x: 0, y: 0, width: 380, height: 600)
        panel.layoutSubtreeIfNeeded()
        ctx.expect(!UIScenarios.views(of: LocalAgentChatView.self, in: panel).isEmpty, "LocalAgentChatPanel hosts LocalAgentChatView")
        ctx.expect(UIScenarios.views(of: DewCloseButton.self, in: panel).first?.accessibilityIdentifier() == "dewAgent.chat.close",
                   "LocalAgentChatPanel exposes dewAgent.chat.close")
      }
    }

    s.test("local agent: defaults, switch, corrupt read-only, delete cleanup and nonlocal isolation",
           timeout: 30, requires: [.shellDriver]) { ctx in
      let _ = try await ctx.shell()
      let app = try ctx.unwrap((NSApp.delegate as? AppDelegate)?.appState, "app state")
      let store = LocalAgentStore.forApp(app)
      let fake = FakeLocalAgentRuntime()
      let previousRuntime = store.runtime
      store.connectRuntime(fake)
      let service = try ctx.unwrap(app.services.localAgents, "local agent service")
      let prefs = service.preferences
      let oldEnabled = prefs.isEnabled
      let oldAgent = prefs.defaultAgent
      let oldThinking = prefs.thinking
      let oldFileAccess = prefs.fileAccess
      let oldFolder = prefs.workingFolderPath
      ctx.onCleanup {
        store.connectRuntime(previousRuntime)
        prefs.isEnabled = oldEnabled
        prefs.defaultAgent = oldAgent
        prefs.thinking = oldThinking
        prefs.fileAccess = oldFileAccess
        prefs.workingFolderPath = oldFolder
      }

      let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dew-local-e2e-\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      ctx.onCleanup { try? FileManager.default.removeItem(at: folder) }
      prefs.defaultAgent = .dsh
      prefs.thinking = "high"
      prefs.fileAccess = .workspaceWrite
      prefs.workingFolderPath = folder.path
      let created = store.createNewThread(in: app, surface: .hub, agent: nil, openInHub: false)
      ctx.onCleanup {
        store.disposeThread(created.id)
        app.actions.deleteAgentThread(created.id)
      }
      let meta = store.transcript(for: created.id).meta
      ctx.expectEqual(meta.agent, .dsh, "default agent preference applies")
      ctx.expectEqual(meta.thinking, .high, "default thinking preference applies")
      ctx.expectEqual(meta.fileAccess, .workspace, "default file access preference applies")
      ctx.expectEqual(meta.workingFolderPath, folder.path, "default working folder preference applies")

      prefs.isEnabled = false
      let countBefore = store.recentLocalThreads().count
      LocalAgentHubIntegration.newHubChat(in: app)
      ctx.expectEqual(store.recentLocalThreads().count, countBefore, "switch off prevents new local chats")
      prefs.isEnabled = true

      var corruptThread = AgentThread(kind: .local, agentName: "pi", title: "Corrupt", sourceWorkspaceID: nil,
                                      sourceProfileID: nil, surface: .hub)
      corruptThread.transcript = "{broken"
      app.library.addAgentThread(corruptThread)
      ctx.onCleanup {
        store.disposeThread(corruptThread.id)
        app.actions.deleteAgentThread(corruptThread.id)
      }
      _ = store.transcript(for: corruptThread.id)
      store.send(threadID: corruptThread.id, text: "must not overwrite")
      ctx.expectEqual(app.library.agentThread(corruptThread.id)?.transcript, "{broken",
                      "corrupt transcript stays read-only without overwrite")

      var nonlocal = AgentThread(kind: .dewAgent, agentName: AgentThread.ownAgentName, title: "Keep",
                                 sourceWorkspaceID: nil, sourceProfileID: nil, surface: .hub)
      nonlocal.transcript = "keep-me"
      app.library.addAgentThread(nonlocal)
      ctx.onCleanup { app.actions.deleteAgentThread(nonlocal.id) }
      _ = store.transcript(for: nonlocal.id)
      store.send(threadID: nonlocal.id, text: "must not touch")
      if let kept = app.library.agentThread(nonlocal.id) {
        ctx.expect(!store.isLocalThread(kept), "nonlocal thread is never treated as local")
      }
      ctx.expectEqual(app.library.agentThread(nonlocal.id)?.transcript, "keep-me",
                      "local store never overwrites a nonlocal transcript")

      let sessionFile = service.piSessionDirectory.appendingPathComponent("\(created.id.uuidString).jsonl")
      try FileManager.default.createDirectory(at: service.piSessionDirectory, withIntermediateDirectories: true)
      try Data("{}\n".utf8).write(to: sessionFile)
      app.library.updateAgentThread(created.id) { $0.sessionID = sessionFile.path }
      service.configureThread(created.id, agent: .pi, cwd: folder.path, fileAccess: .workspaceWrite)
      app.actions.deleteAgentThread(created.id)
      try await ctx.waitUntil("deletion removes local session data", timeout: 5) {
        !FileManager.default.fileExists(atPath: sessionFile.path)
      }
      ctx.expect(!FileManager.default.fileExists(atPath: sessionFile.path),
                 "deleting a local thread removes its saved pi session file")
    }
  }
}
