#if DEW_HARNESS_BUNDLE
@testable import Dew
#endif
import AppKit
import DewCore
import DewEngine

private final class Seen { var focused: Bool? }

/// UI-level E2E of the real Dew shell. Everything a test verifies as user behavior is driven with posted NSEvents
/// on the real window (row clicks, 120 Hz real-time drags, menu shortcuts); the shell driver (E2EDrivers.shell, an
/// E2EShellAdapter over AppState) only provides model snapshots, geometry and fast setup. Runs on the mock engine;
/// web-content assertions switch to fixtures with the real engine. After every drop: conservation (no lost/duplicated
/// tab) + the tab-tree invariants (`E2ETabInvariants`, incl. display order and, where cheap, persistence read-back).
final class UISuites: E2ESuiteProvider {
  override func suites() -> [E2ESuite] {
    [ui(), E2ESuite("covered-windows", explicitOnly: true) { s in
      s.summary = "Pages of a hidden app, in a launch without the flags that keep them running (scripts/run-e2e.sh)."
      addDewCoveredWindowTests(s)
    }, E2ESuite("mission-control", explicitOnly: true) { s in
      s.summary = "Real Mission Control with grouping off: \"Dew is here\" on Dew's windows, screen captures (takes the whole screen: run it exclusive, on a test Mac)."
      addMissionControlTests(s)
    }, persistWrite(), persistVerify()] + windowRelaunchSuites() + sidebarStuckRelaunchSuites()
  }

  private func ui() -> E2ESuite {
    E2ESuite("ui") { s in
      s.summary = "Sidebar create/switch/close/undo, drag reorder/indent/un-indent/family/cross-workspace/new-workspace/split/outside/cancel with invariants after every drop, 500-tab drag+scroll+switch stress, links/popup modal/mini-window, ⌘Q guard, shortcuts & command bar (hooks)."
      let shell: Set<E2ERequirement> = [.shellDriver, .fixtures]
      let web: Set<E2ERequirement> = [.shellDriver, .foreground, .fixtures, .realEngine]

      // MARK: Launch & basic tab lifecycle

      s.test("launch: main window key, no ghost windows, invariants hold", requires: shell.union([.foreground])) { ctx in
        let (d, w) = try await ctx.shell()
        ctx.expect(w.isKeyWindow && NSApp.isActive, "main window key")
        ctx.expect(!d.e2eWorkspaces().isEmpty, "at least one workspace")
        ctx.expect(ctx.env.windowCensus().engineOwnedVisible == 0, "no visible engine-owned (ghost) windows", "\(ctx.env.windowCensus())")
        ctx.capture(w, "main-window")
        ctx.checkTree(d, "at launch")
      }

      s.test("sidebar: created tabs get rows; clicking rows switches the displayed page", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let ids = try await ctx.workspace(d, "Switch", tree: [("1", []), ("2", []), ("3", [])]).order
        for id in ids { ctx.expect(d.e2eSidebarRowFrame(tabID: id) != nil, "row rendered for tab \(ctx.name(d, id))") }
        for id in ids + [ids[0]] {
          let (_, ms) = try await ctx.measure("switch.row_click_to_displayed", record: false) {
            try await ctx.clickRow(d, w, id)
            try await ctx.waitUntil("row click shows \(ctx.name(d, id))", timeout: 3) { ctx.isDisplayed(d, w, id) }
          }
          ctx.log("switch to \(ctx.name(d, id)) displayed after \(Int(ms)) ms")
          for other in ids where other != id {
            if let b = d.e2eBrowser(tabID: other) { ctx.expect(b.view.window == nil || b.view.isHiddenOrHasHiddenAncestor, "inactive \(ctx.name(d, other)) hidden") }
          }
        }
        ctx.checkTree(d, "after switching")
      }

      s.test("sidebar: ⌘W marks the active page done (next selected), ⌘Z restores it in place", requires: shell.union([.foreground])) { ctx in
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Close", tree: [("1", []), ("2", []), ("3", [])])
        let o = t.order
        try await ctx.clickRow(d, w, o[1])
        try await ctx.waitUntil("middle tab displayed", timeout: 3) { ctx.isDisplayed(d, w, o[1]) }
        let before = d.e2eWorkspaces()
        await E2EInput.press("w", modifiers: .command, in: w)
        try await ctx.waitUntil("middle tab removed", timeout: 3) { ctx.tab(d, o[1]) == nil }
        ctx.expectEqual(d.e2eActiveTabID(), o[2], "next tab selected after closing")
        ctx.expect(E2ETabInvariants.conservation(before: before, after: d.e2eWorkspaces(), expectRemoved: [o[1]]).isEmpty, "only the closed tab left the tree")
        ctx.checkTree(d, "after ⌘W")
        await E2EInput.press("w", modifiers: .command, in: w)   // closing the last tab → the previous one becomes active
        try await ctx.waitUntil("last tab removed", timeout: 3) { ctx.tab(d, o[2]) == nil }
        ctx.expectEqual(d.e2eActiveTabID(), o[0], "closing the last tab selects the previous one")
        ctx.log("⌘Z: first responder \(w.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")")
        // Whether the next page has the keyboard yet or not, ⌘Z is Dew's undo there (Edit ▸ Undo too: UIEditUndoMenuTests).
        await E2EInput.press("z", modifiers: .command, in: w)
        try await ctx.waitUntil("⌘Z restores the last closed tab", timeout: 3) { ctx.tab(d, o[2]) != nil }
        await E2EInput.press("z", modifiers: .command, in: w)
        try await ctx.waitUntil("second ⌘Z restores the first closed tab", timeout: 3) { ctx.tab(d, o[1]) != nil }
        ctx.expectEqual(ctx.order(d, t.ws), o, "⌘Z restores the original positions")
        ctx.checkTree(d, "after ⌘Z")
        await ctx.checkPersisted(d, "after ⌘Z")
      }

      // MARK: Drag & drop (real posted mouse events)

      s.test("drag: reorder (above the first row, below the last row)", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Reorder", tree: [("1", []), ("2", []), ("3", []), ("4", []), ("5", [])])
        let o = t.order
        let r = try await ctx.drag(d, w, o[3], onto: o[0], above: true, indent: false)
        ctx.expectEqual(ctx.order(d, t.ws), [o[3], o[0], o[1], o[2], o[4]], "4th row dropped above the 1st")
        await ctx.afterDrop(d, r, "reorder up", persisted: true)
        let r2 = try await ctx.drag(d, w, o[0], onto: o[4], above: false, indent: false)
        ctx.expectEqual(ctx.order(d, t.ws), [o[3], o[1], o[2], o[4], o[0]], "former 1st row dropped below the last")
        await ctx.afterDrop(d, r2, "reorder down", persisted: true)
      }

      s.test("drag: indent into a sub-page, un-indent, no indent at the top slot (45/55 % rule)", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Indent", tree: [("1", []), ("2", []), ("3", []), ("4", [])])
        let o = t.order
        let r1 = try await ctx.drag(d, w, o[2], onto: o[1], above: false, indent: true)
        ctx.expectEqual(ctx.tab(d, o[2])?.parentID, o[1], "3rd row became a sub-page of the 2nd")
        await ctx.afterDrop(d, r1, "indent")
        let r2 = try await ctx.drag(d, w, o[2], onto: o[1], above: false, indent: false)
        ctx.expect(ctx.tab(d, o[2])?.parentID == nil, "back to top level", ctx.describe(d, t.ws))
        await ctx.afterDrop(d, r2, "un-indent")
        let r3 = try await ctx.drag(d, w, o[3], onto: o[0], above: true, indent: nil, indentX: 0.8)
        ctx.expect(ctx.tab(d, o[3])?.parentID == nil, "no sub-page at the top slot of a section", ctx.describe(d, t.ws))
        ctx.expectEqual(ctx.order(d, t.ws).first, o[3], "4th row moved to the top")
        await ctx.afterDrop(d, r3, "top-slot indent attempt", persisted: true)
      }

      s.test("drag: a parent carries its children; a child dragged out becomes top level", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Family", tree: [("P", ["c1", "c2"]), ("X", []), ("Y", [])])
        let p = t["P"], family = [t["P"], t["c1"], t["c2"]]
        let q = try ctx.unwrap(t.order.first { ctx.tab(d, $0)?.parentID == nil && $0 != p }, "another top-level tab")
        let r1 = try await ctx.drag(d, w, p, onto: q, above: false, indent: false)
        var expected = t.order.filter { !family.contains($0) }
        expected.insert(contentsOf: family, at: expected.firstIndex(of: q)! + 1)
        ctx.expectEqual(ctx.order(d, t.ws), expected, "family moved below \(ctx.name(d, q))")
        ctx.expect(ctx.tab(d, t["c1"])?.parentID == p && ctx.tab(d, t["c2"])?.parentID == p, "children still under P")
        await ctx.afterDrop(d, r1, "family move")
        let first = ctx.order(d, t.ws)[0]
        let r2 = try await ctx.drag(d, w, t["c2"], onto: first, above: true, indent: false)
        ctx.expect(ctx.tab(d, t["c2"])?.parentID == nil, "c2 dragged out is top level", ctx.describe(d, t.ws))
        ctx.expectEqual(ctx.order(d, t.ws).first, t["c2"], "c2 at the top")
        await ctx.afterDrop(d, r2, "child out", persisted: true)
      }

      s.test("drag: tab onto another workspace's tile moves it (children follow)", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        await ctx.classicSidebarOn()
        let target = try await ctx.workspace(d, "Target", tree: [("t1", [])]).ws
        let t = try await ctx.workspace(d, "Source", tree: [("A", ["a1"]), ("B", [])])
        let tile = try await ctx.visibleWorkspaceTile(d, w, target)   // many workspaces: scrolled into view first
        let r = try await ctx.drag(d, w, t["A"], toPoint: NSPoint(x: tile.midX, y: tile.midY), expectTarget: "workspace")
        try await ctx.waitUntil("A moved to Target", timeout: 3) { ctx.order(d, target).contains(t["A"]) }
        ctx.expect(ctx.order(d, target).contains(t["a1"]), "child a1 moved with its parent")
        ctx.expectEqual(ctx.order(d, t.ws), [t["B"]], "source keeps only B")
        await ctx.afterDrop(d, r, "cross-workspace", persisted: true)
      }

      s.test("drag: a page ticks the trackpad on each workspace tile and the \"+\" it moves onto", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        await ctx.classicSidebarOn()
        let adapter = try ctx.unwrap(d as? E2EShellAdapter, "shell adapter")
        let one = try await ctx.workspace(d, "Tick one", tree: [("x", [])]).ws
        let two = try await ctx.workspace(d, "Tick two", tree: [("y", [])]).ws
        let t = try await ctx.workspace(d, "Tick source", tree: [("A", []), ("B", [])])
        // One, two, the page's own workspace and "+" end the column: with "+" in view, so are the three tiles.
        let plus = try ctx.unwrap(await ctx.revealInWorkspaceColumn(d, w) { d.e2eNewWorkspaceButtonFrame() }.frame, "+ button in view")
        let tileOne = try await ctx.visibleWorkspaceTile(d, w, one), tileTwo = try await ctx.visibleWorkspaceTile(d, w, two)
        try await ctx.env.ensureForeground(w)
        let before = d.e2eWorkspaces()
        let src = try ctx.unwrap(await ctx.rowFrame(d, t["A"]), "row A")
        let g = await E2EDragGesture.begin(at: NSPoint(x: src.minX + src.width * 0.3, y: src.midY), in: w)
        await g.move(to: NSPoint(x: g.position.x + 12, y: g.position.y + 14), duration: 0.06)
        guard await ctx.poll(timeout: 1.0, interval: 0.01, { d.e2eDragProjection() != nil }) else {
          await g.release()
          try ctx.fail("posted mouse drag of row A did not start a sidebar drag")
        }
        // Moves onto `rect`'s center, holds, and returns the haptics fired on the way.
        @MainActor func ticks(to rect: NSRect, expect target: String, _ what: String) async -> Int {
          let start = adapter.dragHapticCount()
          await g.move(to: NSPoint(x: rect.midX, y: rect.midY), duration: 0.25)
          await g.hover(0.15)
          ctx.expectEqual(adapter.dragHoveredTarget(), target, "\(what): hovering the \(target) target")
          return adapter.dragHapticCount() - start
        }
        _ = await ticks(to: tileOne, expect: "workspace", "tile one")   // the way there crosses rows (their own ticks)
        ctx.expectEqual(await ticks(to: tileTwo, expect: "workspace", "tile two"), 1, "one tick onto the next tile")
        let still = adapter.dragHapticCount()
        await g.hover(0.3)
        ctx.expectEqual(adapter.dragHapticCount() - still, 0, "no tick while held on a tile")
        ctx.expectEqual(await ticks(to: plus, expect: "newWorkspaceButton", "+"), 1,
                        "one tick onto \"+\" (the page's own tile on the way is no target)")
        ctx.expectEqual(await ticks(to: tileOne, expect: "workspace", "back to tile one"), 2, "one tick per tile on the way back up")
        await g.release()
        _ = await ctx.poll(timeout: 1.5, interval: 0.01) { d.e2eDragProjection() == nil }
        try await ctx.waitUntil("A moved to tile one's workspace", timeout: 3) { ctx.order(d, one).contains(t["A"]) }
        await ctx.afterDrop(d, E2EDragResult(before: before, started: true, projectionMatched: true, projection: nil), "tile drop after the ticks")
      }

      s.test("drag: tab onto the \"+\" button creates a new workspace containing it", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Plus", tree: [("A", []), ("B", [])])
        let before = Set(d.e2eWorkspaces().map(\.id))
        let plus = try ctx.unwrap(await ctx.revealInWorkspaceColumn(d, w) { d.e2eNewWorkspaceButtonFrame() }.frame, "+ button in view")
        let r = try await ctx.drag(d, w, t["A"], toPoint: NSPoint(x: plus.midX, y: plus.midY), expectTarget: "newWorkspaceButton")
        try await ctx.waitUntil("new workspace created", timeout: 3) { d.e2eWorkspaces().count > before.count }
        let created = d.e2eWorkspaces().first { !before.contains($0.id) }
        // It goes with the test, as `ctx.workspace`'s do: left, every later test of a full run had a "127.0.0.1"
        // workspace in the column, and other tests' pages ended up in it.
        if let id = created?.id { ctx.onLateCleanup { await d.e2eDeleteWorkspace(id: id) } }
        ctx.expectEqual(created?.tabs.map(\.id), [t["A"]], "new workspace holds the dropped tab")
        // An ordinary workspace named for the page's site, not a random quick one. Dew Agent may rename it.
        ctx.expect(created?.isSpecial == false, "an ordinary workspace")
        ctx.log("new workspace's name: \(created?.title ?? "nil"), the page's site \(created?.tabs.first?.url?.host() ?? "nil")")
        ctx.expectEqual(ctx.order(d, t.ws), [t["B"]], "source keeps B")
        await ctx.afterDrop(d, r, "new-workspace drop", persisted: true)
      }

      s.test("drag: tab onto the split-screen target becomes the side page", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Split", tree: [("A", []), ("B", []), ("C", [])])
        let (ws, ids) = (t.ws, [t["A"], t["B"], t["C"]])
        try await ctx.clickRow(d, w, ids[0])
        let before = d.e2eWorkspaces()
        let src = try ctx.unwrap(await ctx.rowFrame(d, ids[1]), "row B")
        let g = await E2EDragGesture.begin(at: NSPoint(x: src.minX + src.width * 0.3, y: src.midY), in: w)
        await g.move(to: NSPoint(x: g.position.x + 14, y: g.position.y - 14), duration: 0.08)
        try await ctx.waitUntil("drag started", timeout: 1.5) { d.e2eDragProjection() != nil }
        try await ctx.waitUntil("split-screen drop target shown", timeout: 2) { d.e2eSplitDropTargetFrame() != nil }
        let split = d.e2eSplitDropTargetFrame()!
        await g.move(to: NSPoint(x: split.midX, y: split.midY), duration: 0.4)
        await g.hover(0.15)
        ctx.expectEqual((d as? E2EShellAdapter)?.dragHoveredTarget(), "splitScreen", "hovering the split-screen target")
        await g.release()
        try await ctx.waitUntil("B is a side page", timeout: 3) { ctx.tab(d, ids[1])?.area == .side }
        let snap = d.e2eWorkspaces().first { $0.id == ws }
        ctx.expectEqual(snap?.secondaryTabID, ids[1], "B shown in the side pane")
        ctx.expect(E2ETabInvariants.conservation(before: before, after: d.e2eWorkspaces()).isEmpty, "no tab lost/duplicated")
        ctx.checkTree(d, "after split drop")
        await ctx.checkPersisted(d, "after split drop")
        ctx.capture(w, "split-drop")
      }

      s.test("drag: releasing over no target cancels without changes; Esc doesn't cancel (old behavior)", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Cancel", tree: [("1", []), ("2", []), ("3", [])])
        let (ws, ids) = (t.ws, t.order)
        let before = ctx.order(d, ws)
        let src = try ctx.unwrap(await ctx.rowFrame(d, ids[0]), "row 1")
        // Esc during the drag.
        var g = await E2EDragGesture.begin(at: NSPoint(x: src.minX + src.width * 0.3, y: src.midY), in: w)
        await g.move(to: NSPoint(x: g.position.x + 10, y: g.position.y - 60), duration: 0.2)
        try await ctx.waitUntil("drag started", timeout: 1.5) { d.e2eDragProjection() != nil }
        ctx.log("main run-loop mode while the mouse is held during the drag: \(e2eMainRunLoopMode())")
        var escSeenAt: Double?
        let escMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { e in
          if e.keyCode == 53 && escSeenAt == nil { escSeenAt = ctx.elapsedMs }
          return e
        }
        await E2EInput.press(.escape, in: w)
        let ended = await ctx.poll(timeout: 1.5) { d.e2eDragProjection() == nil }
        let releaseAt = ctx.elapsedMs
        // Back over the source row's place before releasing: the drop lands in the original slot. Its upper half: page 2
        // is there by now, and at its exact middle the slot stays under it (the midline rule, `updateVertical`).
        await g.move(to: NSPoint(x: src.minX + src.width * 0.3, y: src.midY + 8), duration: 0.2)
        await g.hover(0.1)
        ctx.log("the slot before the release: \(d.e2eDragProjection().map { "\($0.anchorTabID.map { ctx.name(d, $0) } ?? "none"), above \($0.above)" } ?? "none"); target \((d as? E2EShellAdapter)?.dragHoveredTarget() ?? "none")")
        await g.release()
        await E2EInput.settle(0.2)
        ctx.log("after the release: \(ctx.describe(d, ws))")
        if let escMonitor { NSEvent.removeMonitor(escMonitor) }
        ctx.log("Esc keyDown reached local monitors at \(escSeenAt.map { String(format: "%.0f ms", $0) } ?? "never"); mouse released at \(String(format: "%.0f ms", releaseAt))")
        // Esc does not cancel a drag — AppKit's mouse tracking loop holds key events until mouse-up.
        ctx.expect(!ended, "Esc during a drag does not cancel it",
                   "drag ended on Esc (Esc seen at \(escSeenAt.map { String(format: "%.0f ms", $0) } ?? "never"))")
        try await ctx.waitUntil("drag ended after release", timeout: 2) { d.e2eDragProjection() == nil }
        ctx.expectEqual(ctx.order(d, ws), before, "released on its own slot after Esc: order unchanged")
        _ = releaseAt
        // Release over the page content (not a drop target; split target avoided by using the top bar area).
        let src2 = try ctx.unwrap(await ctx.rowFrame(d, ids[0]), "row 1 again")
        g = await E2EDragGesture.begin(at: NSPoint(x: src2.minX + src2.width * 0.3, y: src2.midY), in: w)
        await g.move(to: NSPoint(x: g.position.x + 12, y: g.position.y - 40), duration: 0.15)
        try await ctx.waitUntil("drag started", timeout: 1.5) { d.e2eDragProjection() != nil }
        let content = w.contentView!.bounds
        await g.move(to: NSPoint(x: content.midX, y: content.maxY - 12), duration: 0.35)
        await g.hover(0.1)
        let hovered = (d as? E2EShellAdapter)?.dragHoveredTarget()
        let anchored = d.e2eDragProjection()?.anchorTabID != nil
        await g.release()
        try await ctx.waitUntil("drag ended", timeout: 2) { d.e2eDragProjection() == nil }
        if hovered == nil && !anchored { ctx.expectEqual(ctx.order(d, ws), before, "release over no target: order unchanged") }
        else { ctx.log("release point hovered \(hovered ?? "a row slot") — cancel-by-release not asserted") }
        ctx.checkTree(d, "after cancels")
      }

      s.test("drag: dropping outside the window opens a mini-window with the same live page; closing brings it back", requires: shell.union([.foreground])) { ctx in
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Outside", tree: [("A", []), ("B", [])])
        let ids = [t["A"], t["B"]]
        try await ctx.clickRow(d, w, ids[1])
        try await ctx.waitUntil("B displayed", timeout: 3) { ctx.isDisplayed(d, w, ids[1]) }
        let browserID = d.e2eBrowser(tabID: ids[1])?.id
        let src = try ctx.unwrap(await ctx.rowFrame(d, ids[1]), "row B")
        let g = await E2EDragGesture.begin(at: NSPoint(x: src.minX + src.width * 0.3, y: src.midY), in: w)
        await g.move(to: NSPoint(x: g.position.x + 14, y: g.position.y - 14), duration: 0.08)
        try await ctx.waitUntil("drag started", timeout: 1.5) { d.e2eDragProjection() != nil }
        await g.move(to: NSPoint(x: -120, y: w.contentView!.bounds.midY), duration: 0.35)
        await g.hover(0.1)
        ctx.expect(d.e2eDragProjection()?.outsideWindow == true, "drag knows it left the window")
        await g.release()
        try await ctx.waitUntil("mini-window opened for B", timeout: 3) { d.e2eMiniWindow(tabID: ids[1]) != nil }
        let mini = d.e2eMiniWindow(tabID: ids[1])!
        ctx.env.registerOwnWindow(mini)
        let b = try ctx.unwrap(d.e2eBrowser(tabID: ids[1]), "browser for B")
        ctx.expectEqual(b.id, browserID, "same live browser (no recreation/reload)")
        let moved = await ctx.poll(timeout: 3) { b.view.window === mini }
        ctx.expect(moved, "page view moved into the mini-window",
                   "view.window=\(b.view.window.map { "\(type(of: $0)) #\($0.windowNumber)" } ?? "nil") mini=#\(mini.windowNumber) hidden=\(b.view.isHiddenOrHasHiddenAncestor) main shows it=\(b.view.window === w)")
        ctx.capture(mini, "mini-window")
        ctx.expect(ctx.tab(d, ids[1]) != nil, "tab still in the sidebar")
        mini.performClose(nil)
        try await ctx.waitUntil("mini-window closed", timeout: 3) { d.e2eMiniWindow(tabID: ids[1]) == nil }
        try await ctx.env.ensureForeground(w)
        try await ctx.clickRow(d, w, ids[1])
        try await ctx.waitUntil("page back in the main window", timeout: 3) { b.view.window === w || d.e2eBrowser(tabID: ids[1])?.view.window === w }
        ctx.expectEqual(d.e2eBrowser(tabID: ids[1])?.id, browserID, "still the same browser after bringing it back")
        ctx.checkTree(d, "after mini-window round trip")
      }

      // Column regression guards: fresh pickup indent inside 300 ms, closed-panel loose Side
      // reorder keeping the panel closed, and column exterior tear-out when mouse-up reports another Dew window.
      s.test("drag: column preserves pickup indent, closed-panel Side reorder, and second-window exterior tear-out",
             timeout: 120, requires: shell.union([.foreground])) { ctx in
        let (d, w) = try await ctx.shell()
        let app = try ctx.unwrap((NSApp.delegate as? AppDelegate)?.appState, "app state")
        let priorPlacement = app.sidebarPlacement
        let (priorFloating, priorShown) = (app.layout.leftPanelFloatingEnabled, app.layout.showLeftPanel)
        let t = try await ctx.workspace(d, "ColR3", tree: [("A", []), ("B", []), ("C", [])])
        let ws = try ctx.unwrap(app.library.workspaces.first { $0.id.uuidString == t.ws }, "column workspace")
        let a = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["A"] }, "tab A")
        let b = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["B"] }, "tab B")
        let c = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["C"] }, "tab C")
        let otherWS = app.actions.createWorkspace(title: "ColR3 Other", icon: "star", goTo: false)
        var secondApp: AppState?
        ctx.onCleanup {
          if let secondApp, !secondApp.isClosed { secondApp.window?.close() }
          for tab in [a, b, c] {
            if tab.liveState.miniWindowID != nil { app.effects.returnFromMiniWindow(tab) }
            if tab.parent != nil { app.actions.removeSubtab(tab, canUndo: false) }
            if tab.displayInSideView { app.actions.toggleTabInSideView(tab) }
          }
          app.rightPanel.showHover = false
          app.rightPanel.showing = false
          app.actions.deleteWorkspace(otherWS, undoable: false)
          app.setLeftPanel(showing: priorShown, floating: priorFloating)
          app.sidebarPlacement = priorPlacement
        }

        app.sidebarPlacement = .left
        app.setLeftPanel(showing: true, floating: false)
        app.actions.goToWorkspace(ws)
        app.actions.goToTab(a)
        app.rightPanel.showHover = false
        app.rightPanel.showing = false
        await ctx.sleep(0.35)

        // 1. Bug 1: lift B and move right past 55% of its row at the same height inside the 300 ms pickup band.
        let bRow = try ctx.unwrap(await ctx.rowFrame(d, t["B"]), "row B for pickup indent")
        let g1 = await E2EDragGesture.begin(at: NSPoint(x: bRow.minX + bRow.width * 0.22, y: bRow.midY), in: w)
        await g1.move(to: NSPoint(x: bRow.minX + bRow.width * 0.78, y: bRow.midY), duration: 0.08)
        let hadSlot = app.sidebar.tabDrag?.draggedPosition != nil
        let hadIndent = app.sidebar.tabDrag?.draggedIsSubTab == true
        await g1.release()
        try await ctx.waitUntil("Bug 1: drag finished", timeout: 2) { d.e2eDragProjection() == nil }
        ctx.expect(hadSlot && hadIndent, "Bug 1: fresh column pickup keeps its slot lit and indents within 300 ms",
                   "slot=\(hadSlot) indent=\(hadIndent)")
        ctx.expect(b.parent === a, "Bug 1: B becomes A's child on release")
        if b.parent != nil { app.actions.removeSubtab(b, canUndo: false) }
        await ctx.sleep(0.25)

        // 2. Bug 2: reorder two loose Side pages with the right panel closed; the panel must stay closed.
        app.actions.sendPagesAcross([b, c], toSide: true)
        app.rightPanel.showHover = false
        app.rightPanel.showing = false
        try await ctx.waitUntil("Bug 2: right panel closed", timeout: 3) {
          !app.rightPanel.showing && !app.rightPanel.isShowingOrOpening
        }
        await ctx.sleep(0.3)
        try ctx.require(ws.secondaryTabs.count >= 2, "Bug 2: two loose Side pages")
        let firstSide = ws.secondaryTabs[0]
        let secondSide = ws.secondaryTabs[1]
        let secondRow = try ctx.unwrap(await ctx.rowFrame(d, secondSide.id.uuidString), "second side row")
        let g2 = await E2EDragGesture.begin(at: NSPoint(x: secondRow.minX + secondRow.width * 0.3, y: secondRow.midY), in: w)
        await g2.move(to: NSPoint(x: secondRow.minX + secondRow.width * 0.3, y: secondRow.midY + 14), duration: 0.1)
        try await ctx.waitUntil("Bug 2: Side drag started", timeout: 2) { d.e2eDragProjection() != nil }
        // Re-read the target row after drag-start rows (Pin / headers) shift the list.
        let liveFirstRow = try ctx.unwrap(await ctx.rowFrame(d, firstSide.id.uuidString), "live first side row")
        await g2.move(to: NSPoint(x: liveFirstRow.minX + liveFirstRow.width * 0.3, y: liveFirstRow.maxY - 4), duration: 0.25)
        await g2.hover(0.1)
        await g2.release()
        try await ctx.waitUntil("Bug 2: second Side page moved before first in Side", timeout: 3) {
          let sideIDs = ws.secondaryTabs.map(\.id)
          guard let si = sideIDs.firstIndex(of: secondSide.id), let fi = sideIDs.firstIndex(of: firstSide.id) else { return false }
          return si < fi && d.e2eDragProjection() == nil
        }
        await ctx.sleep(0.25)
        ctx.expect(!app.rightPanel.showing && !app.rightPanel.isShowingOrOpening,
                   "Bug 2: column loose Side reorder preserves closed right panel")

        // 3. Bug 8: column exterior drag released with a second Dew window as event.window still tears out.
        app.actions.sendPagesAcross([b, c], toSide: false)
        app.rightPanel.showHover = false
        app.rightPanel.showing = false
        await ctx.sleep(0.3)
        let second = app.services.windows.openWindow(showing: otherWS,
                                                     frame: NSRect(x: w.frame.maxX + 40, y: w.frame.minY, width: 520, height: 420),
                                                     makeKey: false)
        secondApp = second
        let w2 = try ctx.unwrap(second.window, "second Dew window")
        w.makeKeyAndOrderFront(nil)
        await ctx.sleep(0.25)
        let bMain = try ctx.unwrap(await ctx.rowFrame(d, t["B"]), "main row B for tear-out")
        let start = NSPoint(x: bMain.minX + bMain.width * 0.3, y: bMain.midY)
        if let down = E2EInput.mouseEvent(.leftMouseDown, at: start, in: w, pressure: 1) { E2EInput.dispatch(down) }
        await ctx.sleep(0.08)
        if let drag1 = E2EInput.mouseEvent(.leftMouseDragged, at: NSPoint(x: start.x + 14, y: start.y), in: w, pressure: 1) {
          E2EInput.dispatch(drag1)
        }
        try await ctx.waitUntil("Bug 8: column drag started", timeout: 2) { app.sidebar.tabDrag?.draggingTab === b }
        if let dragOut = E2EInput.mouseEvent(.leftMouseDragged, at: NSPoint(x: -100, y: start.y), in: w, pressure: 1) {
          E2EInput.dispatch(dragOut)
        }
        await ctx.sleep(0.08)
        let outsideInW2 = w2.convertPoint(fromScreen: NSPoint(x: w.frame.minX - 100, y: w.frame.midY))
        if let up = E2EInput.mouseEvent(.leftMouseUp, at: outsideInW2, in: w2, pressure: 0) { E2EInput.dispatch(up) }
        try await ctx.waitUntil("Bug 8: column drag still tears out to mini-window on second-window mouse-up", timeout: 3) {
          b.liveState.miniWindowID != nil && !app.sidebar.isDragging
        }
        app.effects.returnFromMiniWindow(b)
        w2.close()
        secondApp = nil
      }

      // Ordinary left-column Main -> empty Side list drop and Side pane-card Undo keep pre-PR (e2bfe39bf)
      // right-panel behavior.
      s.test("drag: column empty Side list drop and pane-card Undo keep pre-PR right-panel state", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let app = try ctx.unwrap((d as? E2EShellAdapter)?.app, "AppState")
        let priorPlacement = app.sidebarPlacement
        let (priorFloating, priorShown) = (app.layout.leftPanelFloatingEnabled, app.layout.showLeftPanel)
        let t = try await ctx.workspace(d, "ColR4", tree: [("A", []), ("B", []), ("C", [])])
        let ws = try ctx.unwrap(app.library.workspaces.first { $0.id.uuidString == t.ws }, "column workspace")
        let a = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["A"] }, "tab A")
        let b = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["B"] }, "tab B")
        let c = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["C"] }, "tab C")
        ctx.onCleanup {
          for tab in [a, b, c] {
            if tab.parent != nil { app.actions.removeSubtab(tab, canUndo: false) }
            if tab.displayInSideView { app.actions.toggleTabInSideView(tab) }
          }
          app.rightPanel.showHover = false
          app.rightPanel.showing = false
          app.setLeftPanel(showing: priorShown, floating: priorFloating)
          app.sidebarPlacement = priorPlacement
        }

        @MainActor func emptySideDropRect() -> NSRect? {
          guard let tabList = app.dragController.tabList, let sideTable = tabList.sideTable else { return nil }
          for i in 0..<sideTable.numberOfRows {
            if case .emptyDropArea(.side)? = tabList.row(i, in: sideTable)?.kind {
              return sideTable.convert(sideTable.rect(ofRow: i), to: nil)
            }
          }
          return nil
        }

        app.sidebarPlacement = .left
        app.setLeftPanel(showing: true, floating: false)
        app.actions.goToWorkspace(ws)
        app.actions.goToTab(a)
        app.rightPanel.showHover = false
        app.rightPanel.showing = false
        app.rightPanel.sideViewType = .home
        try await ctx.waitUntil("Bug 1: right panel closed before column empty-Side drop", timeout: 3) {
          !app.rightPanel.showing && !app.rightPanel.isShowingOrOpening
        }
        await ctx.sleep(0.3)

        // 1. Lift Main page B, wait for hover split, drop on the empty Side list area: B moves to Side and the split
        // screen stays open showing B; Undo puts B back in Main and closes the panel as before the drag (2026-12-07).
        let bRow1 = try ctx.unwrap(await ctx.rowFrame(d, t["B"]), "row B for empty Side list drop")
        let gEmpty = await E2EDragGesture.begin(at: NSPoint(x: bRow1.minX + bRow1.width * 0.3, y: bRow1.midY), in: w)
        await gEmpty.move(to: NSPoint(x: bRow1.minX + bRow1.width * 0.3 + 12, y: bRow1.midY), duration: 0.08)
        try await ctx.waitUntil("Bug 1: drag started with hover split open", timeout: 2) {
          app.sidebar.tabDrag?.draggingTab === b && app.rightPanel.showing && app.rightPanel.showHover
        }
        await ctx.sleep(0.35)
        let sideArea = try ctx.unwrap(emptySideDropRect(), "column empty Side drop area")
        await gEmpty.move(to: NSPoint(x: sideArea.midX, y: sideArea.midY), duration: 0.2)
        try await ctx.waitUntil("Bug 1: empty Side list area lit", timeout: 2) {
          app.sidebar.tabDrag?.hoveredTarget == .emptyArea(.side)
        }
        await gEmpty.release()
        try await ctx.waitUntil("Bug 1: B moved to Side via empty Side list area and split stays open showing B", timeout: 3) {
          b.displayInSideView && ws.secondaryTab === b && !app.sidebar.isDragging
            && app.rightPanel.showing && !app.rightPanel.showHover && app.rightPanel.sideViewType == .sideWebView
        }
        await ctx.sleep(0.25)
        app.undo()
        try await ctx.waitUntil("Bug 1: Undo after column empty-Side drop returns B to Main with panel closed", timeout: 3) {
          !b.displayInSideView && ws.secondaryTab == nil
            && !app.rightPanel.showing && !app.rightPanel.isShowingOrOpening && !app.rightPanel.showHover
        }
        await ctx.sleep(0.25)

        // 2. Lift Main page B, wait for hover split, drop on the Side pane card, then Undo: B returns to Main and Undo
        // closes the panel back to its pre-drag state (2026-12-07).
        let bRow2 = try ctx.unwrap(await ctx.rowFrame(d, t["B"]), "row B for Side pane card drop")
        let gCard = await E2EDragGesture.begin(at: NSPoint(x: bRow2.minX + bRow2.width * 0.3, y: bRow2.midY), in: w)
        await gCard.move(to: NSPoint(x: bRow2.minX + bRow2.width * 0.3 + 12, y: bRow2.midY), duration: 0.08)
        try await ctx.waitUntil("Bug 1: pane-card drag started with hover split and target", timeout: 3) {
          app.sidebar.tabDrag?.draggingTab === b && app.rightPanel.showing && app.rightPanel.showHover
            && d.e2eSplitDropTargetFrame() != nil
        }
        let splitCard = try ctx.unwrap(d.e2eSplitDropTargetFrame(), "Side pane card frame")
        await gCard.move(to: NSPoint(x: splitCard.midX, y: splitCard.midY), duration: 0.25)
        try await ctx.waitUntil("Bug 1: Side pane card lit", timeout: 2) {
          app.sidebar.tabDrag?.hoveredTarget == .splitScreen(toSide: true)
        }
        await gCard.release()
        try await ctx.waitUntil("Bug 1: B moved to Side via pane card and panel stays open", timeout: 3) {
          b.displayInSideView && ws.secondaryTab === b && !app.sidebar.isDragging
            && app.rightPanel.showing && !app.rightPanel.showHover && app.rightPanel.sideViewType == .sideWebView
        }
        await ctx.sleep(0.25)
        app.undo()
        try await ctx.waitUntil("Bug 1: Undo after column Side pane-card drop returns B to Main with panel closed", timeout: 3) {
          !b.displayInSideView && ws.secondaryTab == nil
            && !app.rightPanel.showing && !app.rightPanel.isShowingOrOpening && !app.rightPanel.showHover
        }
        await ctx.sleep(0.25)

        // 3. Column populated Side, panel closed: with B in Side and right panel closed, dragging
        // background Main C beside B keeps the split open showing C; Undo restores B and closes the panel (2026-12-07).
        app.actions.sendPagesAcross([b], toSide: true)
        app.actions.goToTab(a)
        app.rightPanel.showHover = false
        app.rightPanel.showing = false
        try await ctx.waitUntil("Decision 1 column: panel closed with B in Side", timeout: 3) {
          b.displayInSideView && ws.secondaryTab === b && !app.rightPanel.showing && !app.rightPanel.isShowingOrOpening
        }
        await ctx.sleep(0.25)
        let cRowClosed = try ctx.unwrap(await ctx.rowFrame(d, t["C"]), "row C for closed-panel populated Side drop")
        let gPopClosed = await E2EDragGesture.begin(at: NSPoint(x: cRowClosed.minX + cRowClosed.width * 0.3, y: cRowClosed.midY), in: w)
        await gPopClosed.move(to: NSPoint(x: cRowClosed.minX + cRowClosed.width * 0.3, y: cRowClosed.midY - 14), duration: 0.08)
        try await ctx.waitUntil("Decision 1 column: hover split opened for C", timeout: 2) {
          app.sidebar.tabDrag?.draggingTab === c && app.rightPanel.showing && app.rightPanel.showHover
        }
        let bRowClosed = try ctx.unwrap(await ctx.rowFrame(d, t["B"]), "live Side row B (panel closed)")
        await gPopClosed.move(to: NSPoint(x: bRowClosed.minX + bRowClosed.width * 0.3, y: bRowClosed.minY + 4), duration: 0.25)
        await gPopClosed.hover(0.1)
        await gPopClosed.release()
        try await ctx.waitUntil("Decision 1 column: C moved to populated Side keeping split open showing C", timeout: 3) {
          c.displayInSideView && ws.secondaryTab === c && !app.sidebar.isDragging
            && app.rightPanel.showing && !app.rightPanel.showHover && app.rightPanel.sideViewType == .sideWebView
        }
        await ctx.sleep(0.25)
        app.undo()
        try await ctx.waitUntil("Decision 1 column: Undo after populated Side drop restores B and closes panel", timeout: 3) {
          !c.displayInSideView && ws.secondaryTab === b
            && !app.rightPanel.showing && !app.rightPanel.isShowingOrOpening && !app.rightPanel.showHover
        }
        await ctx.sleep(0.25)

        // 4. Column canceled drag: lifting Main C opens hover split; releasing back on C closes
        // the preview and leaves C in Main (2026-12-07).
        let cRowCancel = try ctx.unwrap(await ctx.rowFrame(d, t["C"]), "row C for canceled column drag")
        let gCancel = await E2EDragGesture.begin(at: NSPoint(x: cRowCancel.minX + cRowCancel.width * 0.3, y: cRowCancel.midY), in: w)
        await gCancel.move(to: NSPoint(x: cRowCancel.minX + cRowCancel.width * 0.3 + 12, y: cRowCancel.midY), duration: 0.08)
        try await ctx.waitUntil("Decision 1 column cancel: hover split opened", timeout: 2) {
          app.sidebar.tabDrag?.draggingTab === c && app.rightPanel.showing && app.rightPanel.showHover
        }
        await gCancel.move(to: NSPoint(x: cRowCancel.minX + cRowCancel.width * 0.3, y: cRowCancel.midY), duration: 0.1)
        await gCancel.release()
        try await ctx.waitUntil("Decision 1 column cancel: canceled drag closes hover split", timeout: 3) {
          !c.displayInSideView && !app.sidebar.isDragging
            && !app.rightPanel.showing && !app.rightPanel.isShowingOrOpening && !app.rightPanel.showHover
        }
        await ctx.sleep(0.25)

        // 5. Column populated Side with Downloads open: dropping background Main C beside B shows
        // C in .sideWebView, and Undo restores Downloads and B (2026-12-07).
        app.actions.goToTab(a)
        app.rightPanel.sideViewType = .downloadManager
        app.rightPanel.showing = true
        try await ctx.waitUntil("F4 column: Downloads open with B in Side", timeout: 3) {
          b.displayInSideView && ws.secondaryTab === b && app.rightPanel.showing && app.rightPanel.sideViewType == .downloadManager
        }
        await ctx.sleep(0.25)
        let cRow = try ctx.unwrap(await ctx.rowFrame(d, t["C"]), "row C for column background Main -> Side")
        let gBg = await E2EDragGesture.begin(at: NSPoint(x: cRow.minX + cRow.width * 0.3, y: cRow.midY), in: w)
        await gBg.move(to: NSPoint(x: cRow.minX + cRow.width * 0.3, y: cRow.midY - 14), duration: 0.08)
        try await ctx.waitUntil("F4 column: drag started", timeout: 2) { app.sidebar.tabDrag?.draggingTab === c }
        let liveBRow = try ctx.unwrap(await ctx.rowFrame(d, t["B"]), "live Side row B")
        await gBg.move(to: NSPoint(x: liveBRow.minX + liveBRow.width * 0.3, y: liveBRow.minY + 4), duration: 0.25)
        await gBg.hover(0.1)
        await gBg.release()
        try await ctx.waitUntil("Decision 1 column: background C moved to Side showing C in .sideWebView", timeout: 3) {
          c.displayInSideView && ws.secondaryTab === c && !app.sidebar.isDragging
            && app.rightPanel.showing && app.rightPanel.sideViewType == .sideWebView
        }
        await ctx.sleep(0.25)
        app.undo()
        try await ctx.waitUntil("Decision 1 column: Undo restores Downloads and B", timeout: 3) {
          !c.displayInSideView && ws.secondaryTab === b
            && app.rightPanel.showing && app.rightPanel.sideViewType == .downloadManager
        }
      }

      // F6 in the real left column: returning a displayed Side page to Main through a positional gap keeps its dormant
      // pair asleep (matches e2bfe39bf verbatim).
      s.test("drag: column Side-to-Main keeps dormant pair asleep", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let app = try ctx.unwrap((d as? E2EShellAdapter)?.app, "AppState")
        let priorPlacement = app.sidebarPlacement
        let (priorFloating, priorShown) = (app.layout.leftPanelFloatingEnabled, app.layout.showLeftPanel)
        let t = try await ctx.workspace(d, "ColF6", tree: [("A", []), ("M", []), ("S", []), ("R", [])],
                                        urls: [
                                          URL(string: "https://a.f6.example")!,
                                          URL(string: "https://m.f6.example")!,
                                          URL(string: "https://s.f6.example")!,
                                          URL(string: "https://r.f6.example")!,
                                        ])
        let ws = try ctx.unwrap(app.library.workspaces.first { $0.id.uuidString == t.ws }, "column workspace")
        let a = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["A"] }, "tab A")
        let m = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["M"] }, "tab M")
        let s = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["S"] }, "tab S")
        let r = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["R"] }, "tab R")
        ctx.onCleanup {
          for tab in [a, m, s, r] {
            tab.attachedToID = nil
            if tab.parent != nil { app.actions.removeSubtab(tab, canUndo: false) }
            if tab.displayInSideView { app.actions.toggleTabInSideView(tab) }
          }
          app.rightPanel.showHover = false
          app.rightPanel.showing = false
          app.rightPanel.sideViewType = .home
          app.setLeftPanel(showing: priorShown, floating: priorFloating)
          app.sidebarPlacement = priorPlacement
        }

        app.sidebarPlacement = .left
        app.setLeftPanel(showing: true, floating: false)
        app.actions.goToWorkspace(ws)
        app.actions.toggleTabInSideView(s)
        app.actions.toggleTabInSideView(r)
        app.actions.goToTab(m)
        try ctx.require(app.actions.attach(s, to: m), "F6: paired S with M")
        // Send M to Side and keep a dormant attachment ID on S (as when synced/restored while M is in Side), arrange M
        // above loose R, with M showing in Side.
        app.actions.toggleTabInSideView(m, roundTrip: true)
        s.attachedToID = m.id
        try ctx.require(s.attachedToID == m.id && ws.attachedSide(of: m) == nil, "F6: dormant pair S on Side M")
        app.actions.moveTab(m, relativeTo: r, isAbove: true, updateSection: false)
        app.actions.setSecondary(m, in: ws)
        app.rightPanel.sideViewType = .sideWebView
        app.rightPanel.showing = true
        await ctx.sleep(0.35)

        let mRow = try ctx.unwrap(await ctx.rowFrame(d, t["M"]), "row M in Side")
        let gF6 = await E2EDragGesture.begin(at: NSPoint(x: mRow.minX + mRow.width * 0.3, y: mRow.midY), in: w)
        await gF6.move(to: NSPoint(x: mRow.minX + mRow.width * 0.3, y: mRow.midY + 14), duration: 0.08)
        try await ctx.waitUntil("F6: M lifted in column", timeout: 2) { app.sidebar.tabDrag?.draggingTab === m }
        let aRow = try ctx.unwrap(await ctx.rowFrame(d, t["A"]), "row A in Main")
        await gF6.move(to: NSPoint(x: aRow.minX + aRow.width * 0.3, y: aRow.minY + 4), duration: 0.25)
        await gF6.hover(0.1)
        await gF6.release()
        try await ctx.waitUntil("F6: M returned to Main leaving loose successor R showing, not dormant pair S", timeout: 3) {
          !m.displayInSideView && ws.primaryTab === m && ws.secondaryTab === r && !app.sidebar.isDragging
        }
      }

      // H1 in the real left column: dropping an untouched active New Page N with a background page B beside Side S
      // preserves both page identities in both pickup orders ([N, B] and [B, N]) with one Undo.
      s.test("drag: column grouped active New Page and background page beside Side preserves both (H1)", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let app = try ctx.unwrap((d as? E2EShellAdapter)?.app, "AppState")
        let priorPlacement = app.sidebarPlacement
        let (priorFloating, priorShown) = (app.layout.leftPanelFloatingEnabled, app.layout.showLeftPanel)
        let t = try await ctx.workspace(d, "ColH1", tree: [("A", []), ("B", []), ("S", [])],
                                        urls: [
                                          URL(string: "https://a.h1.example")!,
                                          URL(string: "https://b.h1.example")!,
                                          URL(string: "https://s.h1.example")!,
                                        ])
        let ws = try ctx.unwrap(app.library.workspaces.first { $0.id.uuidString == t.ws }, "column workspace")
        let a = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["A"] }, "tab A")
        let b = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["B"] }, "tab B")
        let s = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["S"] }, "tab S")
        ctx.onCleanup {
          ws.liveState.selection = []
          for tab in ws.tabs {
            tab.attachedToID = nil
            if tab.parent != nil { app.actions.removeSubtab(tab, canUndo: false) }
            if tab.displayInSideView { app.actions.toggleTabInSideView(tab) }
          }
          app.rightPanel.showHover = false
          app.rightPanel.showing = false
          app.rightPanel.sideViewType = .home
          app.setLeftPanel(showing: priorShown, floating: priorFloating)
          app.sidebarPlacement = priorPlacement
        }

        app.sidebarPlacement = .left
        app.setLeftPanel(showing: true, floating: false)
        app.actions.goToWorkspace(ws)
        app.actions.toggleTabInSideView(s)
        app.actions.setSecondary(s, in: ws)
        let n = try ctx.unwrap(app.actions.newPage(openCommandBar: false), "fresh New Page N")
        try ctx.require(n.isFreshNewPage && ws.primaryTab === n && ws.primaryTabs.map(\.id) == [n.id, a.id, b.id],
                        "H1 setup: N, A, B in Main with active fresh New Page N")
        app.rightPanel.showHover = false
        app.rightPanel.sideViewType = .sideWebView
        app.rightPanel.showing = false
        await ctx.sleep(0.35)

        for (label, lifted) in [("lift N ([N, B])", n), ("lift B ([B, N])", b)] {
          ws.liveState.selection = [n, b]
          await ctx.sleep(0.2)
          let changeBefore = app.undoChangeCount
          let liftRow = try ctx.unwrap(await ctx.rowFrame(d, lifted.id.uuidString), "\(label) lift row")
          let g = await E2EDragGesture.begin(at: NSPoint(x: liftRow.minX + liftRow.width * 0.3, y: liftRow.midY), in: w)
          await g.move(to: NSPoint(x: liftRow.minX + liftRow.width * 0.3, y: liftRow.midY - 14), duration: 0.08)
          try await ctx.waitUntil("H1 \(label): lifted with both N and B selected", timeout: 2) {
            app.sidebar.tabDrag?.draggingTab === lifted
              && app.sidebar.tabDrag?.roots.map(\.id).contains(n.id) == true
              && app.sidebar.tabDrag?.roots.map(\.id).contains(b.id) == true
          }
          let sRow = try ctx.unwrap(await ctx.rowFrame(d, t["S"]), "\(label) row S in Side")
          await g.move(to: NSPoint(x: sRow.minX + sRow.width * 0.3, y: sRow.minY + 4), duration: 0.25)
          await g.hover(0.1)
          await g.release()
          try await ctx.waitUntil("H1 \(label): both N and B survive in Side with Side open", timeout: 3) {
            !app.sidebar.isDragging
              && n.workspace === ws && !n.liveState.pendingDeletion && n.displayInSideView
              && b.workspace === ws && !b.liveState.pendingDeletion && b.displayInSideView
              && ws.primaryTab === a && ws.secondaryTab === n
              && app.rightPanel.showing && !app.rightPanel.showHover && app.rightPanel.sideViewType == .sideWebView
          }
          ctx.expectEqual(app.undoChangeCount, changeBefore + 1, "H1 \(label): one Undo step")
          app.undo()
          try await ctx.waitUntil("H1 \(label): Undo restores N and B to Main and closes Side", timeout: 3) {
            ws.primaryTabs.map(\.id) == [n.id, a.id, b.id]
              && !n.displayInSideView && !b.displayInSideView
              && ws.primaryTab === n && ws.secondaryTab === s
              && !app.rightPanel.showing && !app.rightPanel.isShowingOrOpening
          }
          await ctx.sleep(0.25)
        }
      }

      // H5 in the real left column: opening Side (⌘→) between two inverse Main-only reorders within 5s still coalesces
      // Drop 1's Undo, matching e2bfe39bf.
      s.test("drag: column inverse Main reorders with Side toggle between them coalesce Undo (H5)", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let app = try ctx.unwrap((d as? E2EShellAdapter)?.app, "AppState")
        let priorPlacement = app.sidebarPlacement
        let (priorFloating, priorShown) = (app.layout.leftPanelFloatingEnabled, app.layout.showLeftPanel)
        let t = try await ctx.workspace(d, "ColH5", tree: [("A", []), ("B", []), ("C", []), ("S", []), ("Z", [])],
                                        urls: [
                                          URL(string: "https://a.h5.example")!,
                                          URL(string: "https://b.h5.example")!,
                                          URL(string: "https://c.h5.example")!,
                                          URL(string: "https://s.h5.example")!,
                                          URL(string: "https://z.h5.example")!,
                                        ])
        let ws = try ctx.unwrap(app.library.workspaces.first { $0.id.uuidString == t.ws }, "column workspace")
        let a = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["A"] }, "tab A")
        let b = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["B"] }, "tab B")
        let c = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["C"] }, "tab C")
        let s = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["S"] }, "tab S")
        let sentinel = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == t["Z"] }, "tab Z")
        ctx.onCleanup {
          for tab in [a, b, c, s, sentinel] {
            tab.attachedToID = nil
            if tab.parent != nil { app.actions.removeSubtab(tab, canUndo: false) }
            if tab.displayInSideView { app.actions.toggleTabInSideView(tab) }
          }
          app.rightPanel.showHover = false
          app.rightPanel.showing = false
          app.rightPanel.sideViewType = .home
          app.setLeftPanel(showing: priorShown, floating: priorFloating)
          app.sidebarPlacement = priorPlacement
        }

        app.sidebarPlacement = .left
        app.setLeftPanel(showing: true, floating: false)
        app.actions.goToWorkspace(ws)
        app.actions.toggleTabInSideView(s)
        app.actions.setSecondary(s, in: ws)
        app.actions.goToTab(a)
        // Push a known prior Undo step (closing sentinel Z) so we can verify ⌘Z after Drop 2 restores Z instead of
        // re-moving B after C, even if the global undo stack is at capacity.
        app.actions.removeTab(sentinel)
        app.rightPanel.showHover = false
        app.rightPanel.sideViewType = .sideWebView
        app.rightPanel.showing = true
        await ctx.sleep(0.3)
        // Close Side with ⌘→ while its view is `.sideWebView`.
        app.toggleSplitScreen()
        try await ctx.waitUntil("H5 setup: Side closed with view sideWebView", timeout: 3) {
          !app.rightPanel.showing && !app.rightPanel.isShowingOrOpening && app.rightPanel.sideViewType == .sideWebView
        }
        await ctx.sleep(0.25)

        let changeBefore = app.undoChangeCount
        // Drop 1: drag B after C in Main (hover preview opens during drag, closes on finish).
        let r1 = try await ctx.drag(d, w, t["B"], onto: t["C"], above: false, indent: false, duration: 0.3)
        try ctx.require(r1.projectionMatched, "H5 Drop 1: projection matched below C")
        try await ctx.waitUntil("H5 Drop 1: B moved after C and hover closed", timeout: 3) {
          !app.sidebar.isDragging && ws.primaryTabs.map(\.id) == [a.id, c.id, b.id]
            && !app.rightPanel.showing && !app.rightPanel.showHover
        }
        ctx.expectEqual(app.undoChangeCount, changeBefore + 1, "H5 Drop 1: registered 1 Undo")

        // Open Side with ⌘→ (adds no Undo, leaves primary/secondary IDs intact).
        app.toggleSplitScreen()
        try await ctx.waitUntil("H5: Side opened with ⌘→", timeout: 3) {
          app.rightPanel.showing && !app.rightPanel.showHover && app.rightPanel.sideViewType == .sideWebView
            && ws.primaryTab === a && ws.secondaryTab === s
        }
        ctx.expectEqual(app.undoChangeCount, changeBefore + 1, "H5: panel toggle adds no Undo")

        // Drop 2 (within 5s): drag B back before C at root depth.
        let r2 = try await ctx.drag(d, w, t["B"], onto: t["C"], above: true, indent: false, duration: 0.3)
        try ctx.require(r2.projectionMatched, "H5 Drop 2: projection matched above C")
        try await ctx.waitUntil("H5 Drop 2: B restored before C", timeout: 3) {
          !app.sidebar.isDragging && ws.primaryTabs.map(\.id) == [a.id, b.id, c.id]
        }
        // Coalescing removed Drop 1's Undo instead of stacking a 2nd step: ⌘Z now restores sentinel Z, NOT B after C.
        app.undo()
        try await ctx.waitUntil("H5: ⌘Z restores prior closed page Z and keeps [A, B, C] order", timeout: 3) {
          !sentinel.liveState.pendingDeletion && ws.tabs.contains { $0 === sentinel }
            && ws.primaryTabs.prefix(3).map(\.id) == [a.id, b.id, c.id]
        }
      }

      // In the real left column: Main has fresh active New Page N, A, M (paired with P), and loose Side T.
      // Selecting N, lifting P from M's right half, and dropping level beside T preserves both P and N, keeps Side open,
      // and restores N in Main plus P's pair on M with one Undo.
      s.test("drag: column detached paired Side half with selected active New Page beside Side preserves both and restores pair on Undo (H1)",
             requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let app = try ctx.unwrap((d as? E2EShellAdapter)?.app, "AppState")
        let priorPlacement = app.sidebarPlacement
        let (priorFloating, priorShown) = (app.layout.leftPanelFloatingEnabled, app.layout.showLeftPanel)
        let tTree = try await ctx.workspace(d, "ColR12H1", tree: [("A", []), ("M", []), ("P", []), ("T", [])],
                                            urls: [
                                              URL(string: "https://a.r12h1.example")!,
                                              URL(string: "https://m.r12h1.example")!,
                                              URL(string: "https://p.r12h1.example")!,
                                              URL(string: "https://t.r12h1.example")!,
                                            ])
        let ws = try ctx.unwrap(app.library.workspaces.first { $0.id.uuidString == tTree.ws }, "column workspace")
        let a = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == tTree["A"] }, "tab A")
        let m = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == tTree["M"] }, "tab M")
        let p = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == tTree["P"] }, "tab P")
        let t = try ctx.unwrap(ws.tabs.first { $0.id.uuidString == tTree["T"] }, "tab T")
        ctx.onCleanup {
          ws.liveState.selection = []
          for tab in ws.tabs {
            tab.attachedToID = nil
            if tab.parent != nil { app.actions.removeSubtab(tab, canUndo: false) }
            if tab.displayInSideView { app.actions.toggleTabInSideView(tab) }
          }
          app.rightPanel.showHover = false
          app.rightPanel.showing = false
          app.rightPanel.sideViewType = .home
          app.setLeftPanel(showing: priorShown, floating: priorFloating)
          app.sidebarPlacement = priorPlacement
        }

        try await ctx.env.ensureForeground(w)
        app.sidebarPlacement = .left
        app.setLeftPanel(showing: true, floating: false)
        app.actions.goToWorkspace(ws)
        app.actions.toggleTabInSideView(p)
        app.actions.toggleTabInSideView(t)
        try ctx.require(app.actions.attach(p, to: m), "H1 setup: pair P with M")
        let n = try ctx.unwrap(app.actions.newPage(openCommandBar: false), "fresh New Page N")
        app.actions.setSecondary(t, in: ws)
        try ctx.require(n.isFreshNewPage && ws.primaryTab === n && ws.primaryTabs.map(\.id) == [n.id, a.id, m.id]
                          && p.attachedToID == m.id && ws.secondaryTab === t,
                        "H1 setup: N, A, M(paired P) in Main; loose T in Side")
        app.rightPanel.showHover = false
        app.rightPanel.sideViewType = .sideWebView
        app.rightPanel.showing = false
        await ctx.sleep(0.35)

        // Select N only, then lift P from the right half of M's row and drop level beside T.
        ws.liveState.selection = [n]
        await ctx.sleep(0.2)
        let changeBefore = app.undoChangeCount
        let mRow = try ctx.unwrap(await ctx.rowFrame(d, tTree["M"]), "paired row M")
        let start = NSPoint(x: mRow.minX + mRow.width * 0.72, y: mRow.midY)
        let g = await E2EDragGesture.begin(at: start, in: w)
        await g.move(to: NSPoint(x: start.x, y: start.y - 14), duration: 0.08)
        try await ctx.waitUntil("H1 column: paired half P lifted carrying [P, N]", timeout: 2) {
          app.sidebar.tabDrag?.draggingTab === p
            && app.sidebar.tabDrag?.roots.map(\.id) == [p.id, n.id]
        }
        let tRow = try ctx.unwrap(await ctx.rowFrame(d, tTree["T"]), "Side row T")
        await g.move(to: NSPoint(x: tRow.minX + tRow.width * 0.25, y: tRow.minY + 4), duration: 0.25)
        await g.hover(0.1)
        await g.release()

        try await ctx.waitUntil("H1 column: both P and N survive in Side with Side open", timeout: 3) {
          !app.sidebar.isDragging
            && p.workspace === ws && !p.liveState.pendingDeletion && p.displayInSideView && p.attachedToID == nil
            && n.workspace === ws && !n.liveState.pendingDeletion && n.displayInSideView
            && ws.primaryTab === a && ws.secondaryTab === n
            && app.rightPanel.showing && !app.rightPanel.showHover && app.rightPanel.sideViewType == .sideWebView
        }
        ctx.expectEqual(app.undoChangeCount, changeBefore + 1, "H1 column: one Undo step")
        app.undo()
        try await ctx.waitUntil("H1 column: Undo restores N in Main, P's pair on M, and closes Side", timeout: 3) {
          ws.primaryTabs.map(\.id) == [n.id, a.id, m.id]
            && !n.displayInSideView && n.workspace === ws && !n.liveState.pendingDeletion
            && p.displayInSideView && p.attachedToID == m.id
            && ws.primaryTab === n && ws.secondaryTab === t
            && !app.rightPanel.showing && !app.rightPanel.isShowingOrOpening
        }
      }

      // MARK: Links, popup modal (mock engine draws links; real engine uses fixtures)

      s.test("links: target=_blank opens a child sub-page and switches; ⌘-click opens a background sub-page", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Links", tree: [("opener", [])])
        let (ws, opener) = (t.ws, t["opener"])
        try await ctx.clickRow(d, w, opener)
        try await ctx.waitUntil("opener displayed", timeout: 3) { ctx.isDisplayed(d, w, opener) }
        if ctx.runner.engineIsMock {
          try await ctx.clickMockLink(d, w, tabID: opener, index: 1)
        } else {
          let b = try await ctx.readyBrowser(d, w, opener, fixtureReady: false)
          try await ctx.loadFixture(b, "/popup/links.html")
          await E2EInput.click(at: try await ctx.windowPoint(for: "#blank-opener", handle: b), in: w)
        }
        try await ctx.waitUntil("child sub-page created under the opener", timeout: 4) { ctx.children(d, ws, of: opener).count == 1 }
        let child = ctx.children(d, ws, of: opener)[0]
        try await ctx.waitUntil("switched to the child", timeout: 3) { d.e2eActiveTabID() == child }
        ctx.checkTree(d, "after target=_blank")
        try await ctx.clickRow(d, w, opener)
        try await ctx.waitUntil("opener displayed again", timeout: 3) { ctx.isDisplayed(d, w, opener) }
        if ctx.runner.engineIsMock {
          try await ctx.clickMockLink(d, w, tabID: opener, index: 0, modifiers: .command)
        } else {
          let b = d.e2eBrowser(tabID: opener)!
          // Shown again after the child was active: wait until the page is really visible before clicking into it.
          try await ctx.waitForJS(b, "document.visibilityState === 'visible'", timeout: 5)
          await E2EInput.click(at: try await ctx.windowPoint(for: "#plain", handle: b), in: w, modifiers: .command)
        }
        try await ctx.waitUntil("background sub-page created", timeout: 4) { ctx.children(d, ws, of: opener).count == 2 }
        ctx.expectEqual(d.e2eActiveTabID(), opener, "⌘-click keeps the opener active")
        if !ctx.runner.engineIsMock, let app = (d as? E2EShellAdapter)?.app {
          // It counts as just used: the next suspension pass would leave it loaded (asked of the policy, nothing unloaded).
          // Its own last-used time stays unset until it's shown (Lazy Search's Recent Pages).
          let background = try ctx.unwrap(ctx.children(d, ws, of: opener).first { $0 != child }.flatMap(UUID.init(uuidString:)), "background sub-page")
          ctx.expect(app.runtime.suspensionCandidates.contains { $0.id == background && $0.lastAccessed != nil }, "loaded, ranked as just opened")
          ctx.expect(app.findTab(background)?.lastAccessed == nil, "not a recent page until shown")
          ctx.expect(!SuspensionPolicy.tabsToSuspend(app.runtime.suspensionCandidates, now: Date()).contains(background),
                     "not unloaded by the next suspension pass")
        }
        ctx.checkTree(d, "after ⌘-click")
        await ctx.checkPersisted(d, "after ⌘-click")
      }

      // CEF resets the views behind a page to the theme's background, dark gray in Dark mode, as the page's window is made
      // and at each theme change, and a page that paints no background of its own shows them: in a tab, and in the pop-up
      // a page opens (window.open). It's white behind such a page in both; a page asking for a dark color scheme still
      // gets Chromium's dark canvas.
      s.test("links: in Dark mode a page that paints no background is white behind it, in a tab and when a page opens it",
             requires: [.shellDriver, .fixtures, .realEngine]) { ctx in
        let (d, w) = try await ctx.shell()
        let was = NSApp.appearance
        ctx.onCleanup { NSApp.appearance = was }
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let t = try await ctx.workspace(d, "No background", tree: [("opener", [])], urls: [try ctx.fixture("/popup/no-background.html")])
        let (ws, opener) = (t.ws, t["opener"])
        try await ctx.clickRow(d, w, opener)
        let b = try await ctx.readyBrowser(d, w, opener)
        let white = E2ECapture.Pixel(hex: "#ffffff")
        // Low and left in the page, away from its heading.
        @MainActor func behind(_ handle: any BrowserHandle) -> E2ECapture.Pixel? { E2ECapture.pixel(in: handle.view, at: NSPoint(x: 24, y: 24)) }
        let inTab = behind(b)
        ctx.expect(inTab.map { $0.close(to: white) } ?? false, "in a tab: white behind the page", "\(inTab.map(String.init(describing:)) ?? "no capture")")
        for (scheme, want) in [("light", white), ("dark", E2ECapture.Pixel(hex: "#121212"))] {
          let before = ctx.children(d, ws, of: opener)
          let url = try ctx.fixture("/popup/no-background.html", ["scheme": scheme])
          _ = try await ctx.js(b, "(window.open(\(ctx.jsString(url.absoluteString))), 1)", userGesture: true)
          try await ctx.waitUntil("the page it opened (\(scheme))", timeout: 6) { ctx.children(d, ws, of: opener).count == before.count + 1 }
          let child = try ctx.unwrap(ctx.children(d, ws, of: opener).first { !before.contains($0) }, "the page it opened")
          try await ctx.waitUntil("switched to it (\(scheme))", timeout: 4) { d.e2eActiveTabID() == child }
          let c = try await ctx.readyBrowser(d, w, child)
          var shown: E2ECapture.Pixel?
          let ok = await ctx.poll(timeout: 3) { shown = behind(c); return shown?.close(to: want) ?? false }
          ctx.expect(ok, "opened by the page, a \(scheme) scheme: \(scheme == "light" ? "white" : "Chromium's dark canvas") behind it",
                     "\(shown.map(String.init(describing:)) ?? "no capture")")
          try await ctx.clickRow(d, w, opener)
          try await ctx.waitUntil("the opener shown again (\(scheme))", timeout: 4) { ctx.isDisplayed(d, w, opener) }
        }
      }

      // A forum writes a link typed as "site.test\" as http://www.site.test%5C, which Chromium (Chrome too) opens as
      // about:blank#blocked; Dew's page script repairs it as it's clicked (`BrokenLinkRepair`).
      s.test("links: a link broken by junk after the site's name (a forum's %5C) opens the site, not about:blank#blocked",
             requires: [.shellDriver, .fixtures, .foreground, .realEngine]) { ctx in
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Broken link", tree: [("page", [])])
        let page = t["page"]
        try await ctx.clickRow(d, w, page)
        let b = try await ctx.readyBrowser(d, w, page, fixtureReady: false)
        try await ctx.loadFixture(b, "/popup/links.html")
        let href = try await ctx.js(b, "document.getElementById('broken-host').getAttribute('href')").string ?? ""
        ctx.expect(href.hasSuffix("%5C/popup/child.html?via=broken"), "the page wrote the broken address", href)
        // Verify capture-time repair runs BEFORE the page's own click handler so handlers calling preventDefault() and
        // reading a.href (SPA routers, window.open) also see the repaired address, then restore the broken href and
        // verify default navigation opens the site.
        _ = try await ctx.js(b, """
          (function () {
            var a = document.getElementById('broken-host');
            var orig = a.getAttribute('href');
            window.__dewPreventedHref = null;
            a.addEventListener('click', function onFirst(e) {
              e.preventDefault();
              window.__dewPreventedHref = a.href;
              a.removeEventListener('click', onFirst);
              a.setAttribute('href', orig);
            });
            a.click();
            return true;
          })()
          """)
        let handlerHref = try await ctx.js(b, "window.__dewPreventedHref || ''").string ?? ""
        ctx.expect(!handlerHref.contains("%5C") && handlerHref.hasSuffix("/popup/child.html?via=broken"),
                   "page click handler calling preventDefault() sees repaired a.href", handlerHref)
        // The click as the page should get it: the window in front and the page's own mousedown recorded, so a click
        // that never reached the page (one run in 27 on a test Mac: no navigation, the fixture page still on
        // screen) is told apart from a link that doesn't open. Only a click the page never saw is tried again, once,
        // and counted as lost (`input.lost_clicks`), as `E2EBrowserKit.click` does.
        try await ctx.env.ensureForeground(w)
        _ = try await ctx.js(b, "(window.__dewTestDown = null, window.addEventListener('mousedown', function (e) { var t = e.target; window.__dewTestDown = (t && (t.id || t.localName)) + ' trusted=' + e.isTrusted; }, true), true)")
        let start = b.state.url
        let linked = { b.state.url?.path == "/popup/child.html" }
        // The click reached the page: it left (for the linked page or anywhere else: a navigation the link shouldn't
        // make fails below, as a link that doesn't open), or the fixture page saw its mousedown. Nil: nothing yet.
        let delivery: () async -> String? = {
          if linked() || b.state.url != start { return "the page navigated" }
          let seen = try? await ctx.js(b, "!document.getElementById('broken-host') ? 'the page left' : window.__dewTestDown")
          return seen?.string
        }
        for attempt in 0..<2 {
          // A second click only while the fixture page is still there and has seen nothing (a late mousedown or
          // navigation after the first poll ends counts as delivered: no second click on the page it opened).
          if attempt > 0, await delivery() != nil { break }
          let point = try await ctx.windowPoint(for: "#broken-host", handle: b)
          if attempt > 0, await delivery() != nil { break }
          await E2EInput.click(at: point, in: w)
          var seen: String?
          _ = await ctx.poll(timeout: 1.5, interval: 0.03) {
            seen = await delivery()
            return seen != nil
          }
          if let seen {
            ctx.log("click #broken-host → \(seen)\(attempt > 0 ? " (after retry)" : "")")
            break
          }
          let rect = (try? await ctx.js(b, "JSON.stringify(document.getElementById('broken-host').getBoundingClientRect())").string) ?? "?"
          ctx.runner.lostClicks += 1
          ctx.log("click #broken-host at window \(point), rect \(rect), NOT seen by the page (window key \(w.isKeyWindow), app active \(NSApp.isActive))\(attempt == 0 ? ": trying once more" : "")")
          if attempt == 0 { try await ctx.env.ensureForeground(w) }
        }
        try await ctx.waitUntil("the linked page loads", timeout: 8) { linked() && !b.state.isLoading }
        ctx.expectEqual(b.state.url?.query, "via=broken", "the link's own page")
        ctx.expectEqual(b.state.url?.host, ctx.fixtures?.baseURL.host, "the site the link named")
      }

      s.test("popup: window.open with features shows the tab-scoped popup modal; window.close dismisses it", requires: shell.union([.foreground])) { [self] ctx in
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Popup", tree: [("site", [])])
        let (ws, ids) = (t.ws, [t["site"]])
        try await ctx.clickRow(d, w, ids[0])
        try await ctx.waitUntil("site displayed", timeout: 3) { ctx.isDisplayed(d, w, ids[0]) }
        let tabsBefore = ctx.order(d, ws)
        if ctx.runner.engineIsMock {
          try await ctx.clickMockLink(d, w, tabID: ids[0], index: 2)
        } else {
          let b = try await ctx.readyBrowser(d, w, ids[0], fixtureReady: false)
          try await ctx.loadFixture(b, "/popup/opener.html")
          await E2EInput.click(at: try await ctx.windowPoint(for: "#open-manual", handle: b), in: w)
        }
        try await ctx.waitUntil("popup modal presented", timeout: 4) { d.e2ePresentedPopupTabID() != nil }
        let popupID = d.e2ePresentedPopupTabID()!
        let popup = try ctx.unwrap(d.e2eBrowser(tabID: popupID), "popup browser")
        try await ctx.waitUntil("popup hosted in the main window", timeout: 3) { popup.view.window === w }
        ctx.expectEqual(ctx.order(d, ws), tabsBefore, "popup did not create a sidebar tab")
        ctx.capture(w, "popup-modal")
        // Another workspace shown in this window by something other than its sidebar (⌃1…9, another window's action, a
        // link): the pop-up goes with its page, unseen, and the window takes clicks; it's back over its page with it.
        // (It once stayed over the other workspace in E2E runs, a blank card taking every click in the window.)
        let app = try ctx.unwrap((NSApp.delegate as? AppDelegate)?.appState, "app state")
        let site = try ctx.unwrap(UUID(uuidString: ids[0]).flatMap { app.library.tab(withID: $0) }, "the page")
        let elsewhere = try await ctx.workspace(d, "Popup elsewhere", tree: [("there", [])])
        try await ctx.waitUntil("the pop-up leaves with its page", timeout: 3) { d.e2ePresentedPopupTabID() == nil }
        ctx.expect(popup.view.window == nil, "the pop-up isn't on screen")
        ctx.expect(app.runtime.popupHandle(for: site) === popup, "the pop-up stays open with its page")
        try await ctx.clickRow(d, w, elsewhere["there"])
        _ = try await ctx.readyBrowser(d, w, elsewhere["there"], fixtureReady: false, timeout: 5)
        await d.e2eSelectWorkspace(id: ws)
        try await ctx.waitUntil("the pop-up is back over its page", timeout: 3) {
          d.e2ePresentedPopupTabID() == popupID && popup.view.window === w
        }
        if let mock = popup as? MockBrowserHandle {
          mock.simulateWindowClose()
        } else {
          try await ctx.waitForJS(popup, "window.__ready === true", timeout: 10)
          await E2EInput.click(at: try await ctx.windowPoint(for: "#authorize", handle: popup), in: w)
          let b = d.e2eBrowser(tabID: ids[0])!
          try await ctx.waitForJS(b, "window.__result.pass === true", timeout: 15)
        }
        try await ctx.waitUntil("popup dismissed after window.close()", timeout: 4) { d.e2ePresentedPopupTabID() == nil }
        ctx.checkTree(d, "after popup")
        // The page closed with its pop-up up, by `dew` (or an agent, another window, a sync): the pop-up closes with it.
        // (It left with its page, unseen, and nothing showed the page again: it stayed open until quit.)
        if ctx.runner.engineIsMock {
          try await ctx.clickMockLink(d, w, tabID: ids[0], index: 2)
        } else {
          let b = try ctx.unwrap(d.e2eBrowser(tabID: ids[0]), "the opener")
          await E2EInput.click(at: try await ctx.windowPoint(for: "#open-manual", handle: b), in: w)
        }
        try await ctx.waitUntil("the pop-up is up again", timeout: 4) { app.runtime.popupHandle(for: site) != nil }
        let delegate = try ctx.unwrap(NSApp.delegate as? AppDelegate, "app delegate")
        let (dew, _) = try await dewTool(ctx, delegate)
        ctx.expectEqual(await dew(["close", ids[0]]).status, 0, "dew close")
        try await ctx.waitUntil("the pop-up closes with its page", timeout: 4) {
          app.runtime.popupHandle(for: site) == nil && d.e2ePresentedPopupTabID() == nil
        }
      }

      // Found: Bitwarden's "Log in with passkey?" window, opened during Google's sign-in pop-up, went to the
      // sidebar under the pop-up's card. The probe extension opens and removes its window the same way
      // (`chrome.windows.create` popup, `chrome.windows.remove`).
      s.test("popup: a window an extension opens during a sign-in pop-up shows over it; the pop-up is back once the extension closes it", requires: web) { ctx in
        let (d, w) = try await ctx.shell()
        _ = try await ctx.probeExtension()
        let t = try await ctx.workspace(d, "Extension window", tree: [("site", [])])
        let (ws, id) = (t.ws, t["site"])
        try await ctx.clickRow(d, w, id)
        try await ctx.waitUntil("site displayed", timeout: 3) { ctx.isDisplayed(d, w, id) }
        let b = try await ctx.readyBrowser(d, w, id, fixtureReady: false)
        try await ctx.loadFixture(b, "/popup/opener.html")
        try await ctx.waitForJS(b, "document.documentElement.getAttribute('data-dewprobe') === 'cs-ran'", timeout: 15)
        let tabsBefore = ctx.order(d, ws)
        await E2EInput.click(at: try await ctx.windowPoint(for: "#open-manual", handle: b), in: w)
        try await ctx.waitUntil("sign-in popup presented", timeout: 4) { d.e2ePresentedPopupTabID() != nil }
        let signIn = d.e2ePresentedPopupTabID()!
        let signInPopup = try ctx.unwrap(d.e2eBrowser(tabID: signIn), "sign-in popup browser")
        try await ctx.waitForJS(signInPopup, "window.__ready === true", timeout: 10)
        ctx.capture(w, "sign-in-popup")
        let windowURL = try ctx.fixture("/popup/child.html", ["via": "chrome-windows-create"])
        _ = try await ctx.js(b, "(window.postMessage({type: 'dewprobe-request', what: 'open-window', url: '\(windowURL.absoluteString)'}, '*'), true)")
        try await ctx.waitUntil("the extension's window presented over the sign-in popup", timeout: 15) {
          d.e2ePresentedPopupTabID().map { $0 != signIn } ?? false
        }
        let ext = try ctx.unwrap(d.e2eBrowser(tabID: d.e2ePresentedPopupTabID()!), "extension window browser")
        try await ctx.waitUntil("extension window hosted in the main window", timeout: 5) { ext.view.window === w }
        // Its card is the size the extension asked for (the probe's 400 × 600 window), never the size Dew gave Chrome's
        // window before its page was in (the 800 × 600 host view).
        let app = try ctx.unwrap((NSApp.delegate as? AppDelegate)?.appState, "app state")
        let asked = try ctx.unwrap(app.runtime.popupContentSize(of: ext), "the size the window asked for")
        ctx.expectEqual(asked.width, 400, "Chrome lays it out 400 wide")
        ctx.expect(asked.height > 400 && asked.height <= 600, "600 tall, less Chrome's title bar", "\(asked)")
        try await ctx.waitUntil("the card takes that size", timeout: 5) { abs(ext.view.bounds.width - asked.width) <= 1 }
        try await ctx.waitUntil("the sign-in popup's card shows behind it, its top edge above", timeout: 5) {
          guard signInPopup.view.window === w else { return false }
          let back = signInPopup.view.convert(signInPopup.view.bounds, to: nil), front = ext.view.convert(ext.view.bounds, to: nil)
          return back.maxY - front.maxY >= PopupModalContainer.behindOffset - 4
        }
        // Its address can come a moment after its card is hosted (CEF 158: nil when read at once).
        try await ctx.waitUntil("it's the extension's window", timeout: 5) {
          ext.state.url?.query?.contains("chrome-windows-create") == true
        }
        ctx.expectEqual(ctx.order(d, ws), tabsBefore, "not a page in the sidebar")
        try await ctx.waitForJS(ext, "document.readyState === 'complete' && document.visibilityState === 'visible'", timeout: 10)
        try await Task.sleep(for: .milliseconds(300))
        ctx.capture(w, "extension-window-over-popup")
        _ = try await ctx.js(b, "(window.postMessage({type: 'dewprobe-request', what: 'close-window'}, '*'), true)")
        try await ctx.waitUntil("the sign-in popup is back on top", timeout: 10) { d.e2ePresentedPopupTabID() == signIn }
        let popup = signInPopup
        try await ctx.waitForJS(popup, "window.__ready === true", timeout: 10)
        try await Task.sleep(for: .milliseconds(300))
        ctx.capture(w, "sign-in-popup-back")
        await E2EInput.click(at: try await ctx.windowPoint(for: "#authorize", handle: popup), in: w)
        try await ctx.waitForJS(b, "window.__result.pass === true", timeout: 15)
        try await ctx.waitUntil("sign-in popup dismissed", timeout: 4) { d.e2ePresentedPopupTabID() == nil }
        ctx.expectEqual(ctx.order(d, ws), tabsBefore, "still no page in the sidebar")
      }

      // Found: an extension's popup window (Bitwarden's unlock window) opened as a new page in the sidebar,
      // and in a card it was the standard 548 pt card, the extension's page a column on its left with a blank strip
      // beside it. The probe asks for 400 × 600 (`chrome.windows.create`), then 480 × 520 (`chrome.windows.update`).
      s.test("popup: a window an extension opens over a page in the main window is a card at the size it asked for; it follows a resize and goes when the extension closes it",
             requires: [.shellDriver, .fixtures, .realEngine]) { ctx in
        let (d, w) = try await ctx.shell()
        let app = try ctx.unwrap((NSApp.delegate as? AppDelegate)?.appState, "app state")
        _ = try await ctx.probeExtension()
        let t = try await ctx.workspace(d, "Extension window card", tree: [("site", [])])
        let (ws, id) = (t.ws, t["site"])
        try await ctx.clickRow(d, w, id)
        try await ctx.waitUntil("site displayed", timeout: 3) { ctx.isDisplayed(d, w, id) }
        let b = try await ctx.readyBrowser(d, w, id, fixtureReady: false)
        try await ctx.loadFixture(b, "/popup/opener.html")
        try await ctx.waitForJS(b, "document.documentElement.getAttribute('data-dewprobe') === 'cs-ran'", timeout: 15)
        let tabsBefore = ctx.order(d, ws)
        let windowURL = try ctx.fixture("/popup/child.html", ["via": "chrome-windows-create"])
        _ = try await ctx.js(b, "(window.postMessage({type: 'dewprobe-request', what: 'open-window', url: '\(windowURL.absoluteString)'}, '*'), true)")
        try await ctx.waitUntil("the extension's window shows as a card", timeout: 15) { d.e2ePresentedPopupTabID() != nil }
        let ext = try ctx.unwrap(d.e2eBrowser(tabID: d.e2ePresentedPopupTabID()!), "extension window browser")
        try await ctx.waitUntil("hosted in the main window", timeout: 5) { ext.view.window === w }
        // Its address can come a moment after its card is hosted (CEF 158 reported it once only later: nil here).
        try await ctx.waitUntil("it's the extension's window", timeout: 5) {
          ext.state.url?.query?.contains("chrome-windows-create") == true
        }
        ctx.expectEqual(ctx.order(d, ws), tabsBefore, "not a page in the sidebar")
        let asked = try ctx.unwrap(app.runtime.popupContentSize(of: ext), "the size the window asked for")
        ctx.expectEqual(asked.width, 400, "Chrome lays it out 400 wide")
        ctx.expect(asked.height > 400 && asked.height <= 600, "600 tall, less Chrome's title bar", "\(asked)")
        @MainActor func card() -> CGSize { ext.view.bounds.size }
        try await ctx.waitUntil("the card takes that size", timeout: 5) {
          abs(card().width - asked.width) <= 1 && abs(card().height - asked.height) <= 1
        }
        try await ctx.waitForJS(ext, "document.readyState === 'complete' && document.visibilityState === 'visible'", timeout: 10)
        // The page fills the card: no blank strip beside it.
        try await ctx.waitForJS(ext, "Math.abs(innerWidth - \(Int(card().width))) <= 1 && Math.abs(innerHeight - \(Int(card().height))) <= 1",
                                timeout: 5)
        try await Task.sleep(for: .milliseconds(300))
        ctx.capture(w, "extension-window-card")

        _ = try await ctx.js(b, "(window.postMessage({type: 'dewprobe-request', what: 'resize-window', width: 480, height: 520}, '*'), true)")
        try await ctx.waitUntil("the card follows the resize", timeout: 10) { abs(card().width - 480) <= 1 }
        ctx.expect(card().height < asked.height, "shorter too", "\(card())")
        try await ctx.waitForJS(ext, "Math.abs(innerWidth - 480) <= 1", timeout: 5)
        ctx.capture(w, "extension-window-card-resized")
        // Chrome never sees the old size again once it took the new one (the window isn't put back before the card
        // resized): no extra relayout, no `windows.onBoundsChanged` with the old width for the extension to answer.
        try await Task.sleep(for: .milliseconds(600))
        _ = try await ctx.js(b, "(document.documentElement.removeAttribute('data-dewprobe-window-bounds'), window.postMessage({type: 'dewprobe-request', what: 'window-bounds'}, '*'), true)")
        try await ctx.waitForJS(b, "document.documentElement.hasAttribute('data-dewprobe-window-bounds')", timeout: 5)
        let reply = JSONValue.parse(try await ctx.js(b, "document.documentElement.getAttribute('data-dewprobe-window-bounds')").string)
        if reply.at("supported").bool == true {
          let widths = (reply.at("bounds").array ?? []).compactMap { $0.at("width").int }
          let afterResize = widths.drop { $0 != 480 }
          ctx.expect(!afterResize.isEmpty, "Chrome reported the new width", "\(widths)")
          ctx.expect(!afterResize.contains(400), "no bounce back to the old width after the resize", "\(widths)")
        } else {
          ctx.log("windows.onBoundsChanged unavailable: \(reply.brief())")
        }

        _ = try await ctx.js(b, "(window.postMessage({type: 'dewprobe-request', what: 'close-window'}, '*'), true)")
        try await ctx.waitUntil("its card goes", timeout: 10) { d.e2ePresentedPopupTabID() == nil }
        ctx.expectEqual(ctx.order(d, ws), tabsBefore, "still no page in the sidebar")
      }

      s.test("tabs: title / favicon / loading state flow into the sidebar model", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let url = try ctx.fixture(ctx.runner.engineIsMock ? "/tab" : "/nav/title-change.html", ["n": "77"])
        let ids = [try await ctx.workspace(d, "State", tree: [("t", [])], urls: [url])["t"]]
        try await ctx.clickRow(d, w, ids[0])
        let expected = ctx.runner.engineIsMock ? MockPage.title(for: url) : "Title 5"
        try await ctx.waitUntil("sidebar title \(expected)", timeout: 10) { ctx.tab(d, ids[0])?.title == expected }
        try await ctx.waitUntil("not loading", timeout: 5) { ctx.tab(d, ids[0])?.isLoading == false }
      }

      // MARK: HTML fullscreen

      s.test("html fullscreen: the page goes full screen in a window of its own, the browser window stays; Esc brings it back", requires: shell.union([.foreground])) { ctx in
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Fullscreen", tree: [("A", []), ("B", [])])
        let id = t.order[0]
        try await ctx.clickRow(d, w, id)
        let b = try await ctx.readyBrowser(d, w, id, fixtureReady: false)
        let hole = b.view.convert(b.view.bounds, to: nil)
        let wasFullScreen = w.styleMask.contains(.fullScreen)
        if let mock = b as? MockBrowserHandle {
          mock.simulateHTMLFullscreen(true)
        } else {
          // Real click on the fixture's button (transient user activation, like a video's fullscreen control).
          try await ctx.loadFixture(b, "/media/fullscreen.html", ready: "window.__ready === true || !!document.querySelector('#enter')")
          await E2EInput.click(at: try await ctx.windowPoint(for: "#enter", handle: b), in: w)
        }
        try await ctx.waitUntil("page reports fullscreen", timeout: 5) { b.state.isFullscreen }
        try await ctx.waitUntil("page in a fullscreen window of its own", timeout: 5) {
          guard let fw = d.e2eHTMLFullscreenWindow(tabID: id) else { return false }
          return fw !== w && b.view.window === fw
        }
        let fw = try ctx.unwrap(d.e2eHTMLFullscreenWindow(tabID: id), "fullscreen window")
        // Its full-screen transitions end with didEnter / willClose: key events posted while the window is still
        // animating are dropped by AppKit (or dispatched without the local monitors), so keys wait for them. The style
        // mask says full screen as soon as the transition starts: only the notification says it ended.
        var entered = false, closed = false
        let center = NotificationCenter.default
        let observers = [
          center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: fw, queue: .main) { _ in MainActor.assumeIsolated { entered = true } },
          center.addObserver(forName: NSWindow.willCloseNotification, object: fw, queue: .main) { _ in MainActor.assumeIsolated { closed = true } },
        ]
        ctx.onCleanup { observers.forEach(center.removeObserver) }
        try await ctx.waitUntil("fullscreen window finished entering full screen", timeout: 5) { entered }
        try await ctx.waitUntil("page fills the fullscreen window", timeout: 5) {
          guard let content = fw.contentView?.bounds, b.view.window === fw else { return false }
          let f = b.view.convert(b.view.bounds, to: nil)
          return abs(f.width - content.width) < 1 && abs(f.height - content.height) < 1
        }
        // Named after the page in Mission Control and the Window menu, not after the workspace.
        if fw.title == w.title { try ctx.fail("fullscreen window is named after the workspace (\(fw.title))") }
        if w.styleMask.contains(.fullScreen) != wasFullScreen { try ctx.fail("the browser window changed its own full screen") }
        if !w.isVisible { try ctx.fail("the browser window went away") }
        _ = ctx.capture(fw, "html-fullscreen")
        await ctx.sleep(0.3)
        ctx.log("before Esc: key=\(fw.isKeyWindow) fr=\(fw.firstResponder.map { String(describing: type(of: $0)) } ?? "nil") title=\(fw.title.isEmpty ? "empty" : "set")")
        await E2EInput.press(.escape, in: fw)
        try await ctx.waitUntil("Esc leaves page fullscreen", timeout: 5) { !b.state.isFullscreen }
        try await ctx.waitUntil("fullscreen window closed", timeout: 6) { closed && d.e2eHTMLFullscreenWindow(tabID: id) == nil }
        try await ctx.waitUntil("page back in its content hole", timeout: 5) {
          let f = b.view.convert(b.view.bounds, to: nil)
          return b.view.window === w && abs(f.width - hole.width) < 1 && abs(f.height - hole.height) < 1
        }
        ctx.checkTree(d, "after html fullscreen")
        // Leaving the fullscreen window's Space switches Spaces; later keyboard tests need the window key again.
        ctx.log("after exit: key=\(NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "nil") active=\(NSApp.isActive) fr=\(w.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")")
        try await ctx.env.ensureForeground(w)
        await ctx.sleep(0.5)
      }

      s.test("html fullscreen: ⌘W in the video window brings the page back, and no second video window opens", requires: shell.union([.foreground])) { ctx in
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Fullscreen W", tree: [("A", [])])
        let id = t.order[0]
        try await ctx.clickRow(d, w, id)
        let b = try await ctx.readyBrowser(d, w, id, fixtureReady: false)
        let fw = try await ctx.enterHTMLFullscreen(d, w, id, b)
        var closed = false
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: fw, queue: .main) { _ in
          MainActor.assumeIsolated { closed = true }
        }
        ctx.onCleanup { NotificationCenter.default.removeObserver(observer) }
        await E2EInput.press("w", modifiers: .command, in: fw)
        try await ctx.waitUntil("⌘W leaves page fullscreen", timeout: 5) { !b.state.isFullscreen }
        try await ctx.waitUntil("the video window closed", timeout: 6) { closed }
        // The page said fullscreen for a moment after its window was let go: it must not get a new one.
        var reopened = false
        _ = await ctx.poll(timeout: 2, interval: 0.02) {
          if d.e2eHTMLFullscreenWindow(tabID: id) != nil || NSApp.windows.contains(where: { $0 is HTMLFullscreenWindow && $0.isVisible }) { reopened = true }
          return reopened
        }
        if reopened { try ctx.fail("a second video window opened after ⌘W") }
        try await ctx.waitUntil("page back in the browser window", timeout: 5) { b.view.window === w }
        try await ctx.env.ensureForeground(w)
      }

      // "Exit full screen" clicked in the browser window, with the video in its own Space, took you
      // to that Space for the exit animation and back.
      s.test("html fullscreen: Exit full screen clicked in the browser window closes the video window where it is, without a Space change",
             timeout: 60, requires: shell.union([.foreground])) { ctx in
        try ctx.requireSpaceSwitching()
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Fullscreen placeholder", tree: [("A", [])])
        let id = t.order[0]
        try await ctx.clickRow(d, w, id)
        let b = try await ctx.readyBrowser(d, w, id, fixtureReady: false)
        let hole = b.view.convert(b.view.bounds, to: nil)
        let fw = try await ctx.enterHTMLFullscreen(d, w, id, b)
        if let videoScreen = fw.screen, let browserScreen = w.screen, videoScreen != browserScreen {
          try ctx.skip("the video went full screen on another display: its Space is the one in front there")
        }
        var closed = false, spaceChanges = 0
        let center = NotificationCenter.default, workspaceCenter = NSWorkspace.shared.notificationCenter
        let closeObserver = center.addObserver(forName: NSWindow.willCloseNotification, object: fw, queue: .main) { _ in
          MainActor.assumeIsolated { closed = true }
        }
        let spaceObserver = workspaceCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in
          MainActor.assumeIsolated { spaceChanges += 1 }
        }
        ctx.onCleanup { center.removeObserver(closeObserver); workspaceCenter.removeObserver(spaceObserver) }
        // Back to the browser window: macOS goes to its Space, the video stays full screen in its own.
        w.makeKeyAndOrderFront(nil)
        try await ctx.waitUntil("the browser window is in front, the video in a Space you aren't looking at", timeout: 6) {
          w.isKeyWindow && w.isOnActiveSpace && !fw.isOnActiveSpace
        }
        await ctx.sleep(0.8)
        spaceChanges = 0
        _ = ctx.capture(w, "html-fullscreen-placeholder")
        await E2EInput.hover(to: NSPoint(x: hole.midX, y: hole.midY), in: w)
        await E2EInput.click(at: NSPoint(x: hole.midX, y: hole.midY), in: w)
        try await ctx.waitUntil("the page leaves full screen", timeout: 5) { !b.state.isFullscreen }
        try await ctx.waitUntil("the video window closes at once", timeout: 1.5) { closed }
        await ctx.sleep(2)
        ctx.expectEqual(spaceChanges, 0, "no Space change: you stay where you clicked")
        ctx.expect(w.isKeyWindow, "the browser window keeps the keyboard")
        try await ctx.waitUntil("page back in the browser window", timeout: 5) { b.view.window === w }
      }

      s.test("html fullscreen: closing the browser window of a page in full screen closes its video window too, even one already on its way out", timeout: 90,
             requires: [.shellDriver, .foreground, .fixtures]) { ctx in
        let (d, w) = try await ctx.shell()
        let delegate = try ctx.unwrap(NSApp.delegate as? AppDelegate, "app delegate")
        let first = try ctx.unwrap(delegate.appState, "app state")
        let windows = try ctx.unwrap(first.services.windows, "windows")
        // The first window stays on another workspace; the second shows the page's (one window per workspace).
        let stay = try await ctx.workspace(d, "Fullscreen stays", tree: [("S", [])])
        // Round 1: the browser window closes while its video is in full screen. Round 2: the video window was just asked
        // to close (⌘W's path, an animated exit) when its browser window closes: it mustn't wait for that animation.
        for videoClosingFirst in [false, true] {
          let round = videoClosingFirst ? "video window closing first" : "plain"
          let t = try await ctx.workspace(d, "Fullscreen parent", tree: [("A", [])])
          let id = t.order[0]
          await d.e2eSelectWorkspace(id: stay.ws)
          try await ctx.env.ensureForeground(w)
          await E2EInput.press("n", modifiers: .command, in: w)
          try await ctx.waitUntil("\(round): ⌘N opens a second window, the active one", timeout: 4) {
            windows.open.count == 2 && windows.active !== first && windows.active?.window?.isKeyWindow == true
          }
          let second = try ctx.unwrap(windows.active, "second window's state")
          let w2 = try ctx.unwrap(second.window, "second window")
          ctx.onCleanup { if !second.isClosed { w2.close() } }
          await d.e2eSelectWorkspace(id: t.ws)
          try await ctx.waitUntil("\(round): the second window shows the page", timeout: 10) { ctx.isDisplayed(d, w2, id) }
          let b = try await ctx.readyBrowser(d, w2, id, fixtureReady: false)
          let fw = try await ctx.enterHTMLFullscreen(d, w2, id, b)
          var closed = false
          let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: fw, queue: .main) { _ in
            MainActor.assumeIsolated { closed = true }
          }
          ctx.onCleanup { NotificationCenter.default.removeObserver(observer) }
          if videoClosingFirst { fw.performClose(nil) }
          w2.performClose(nil)
          try await ctx.waitUntil("\(round): the browser window closed", timeout: 4) { second.isClosed }
          // Well under the 3 s transition deadline: closed by the browser window, not by the fallback.
          try await ctx.waitUntil("\(round): its video window closed with it", timeout: 1.5) { closed }
          try await ctx.waitUntil("\(round): no video window left on screen", timeout: 6) {
            !NSApp.windows.contains { $0 is HTMLFullscreenWindow && $0.isVisible }
          }
          try await ctx.waitUntil("\(round): the page left fullscreen", timeout: 5) { !b.state.isFullscreen }
          try await ctx.env.ensureForeground(w)
        }
      }

      s.test("html fullscreen: a second window's video asked for as that window comes forward from the first video's Space goes full screen too",
             timeout: 90, requires: [.shellDriver, .foreground, .fixtures]) { ctx in
        try ctx.requireSpaceSwitching()
        let (d, w) = try await ctx.shell()
        let delegate = try ctx.unwrap(NSApp.delegate as? AppDelegate, "app delegate")
        let first = try ctx.unwrap(delegate.appState, "app state")
        let windows = try ctx.unwrap(first.services.windows, "windows")
        let one = try await ctx.workspace(d, "Fullscreen one", tree: [("A", [])])
        let two = try await ctx.workspace(d, "Fullscreen two", tree: [("B", [])])
        let id1 = one.order[0], id2 = two.order[0]
        await d.e2eSelectWorkspace(id: one.ws)
        try await ctx.env.ensureForeground(w)
        try await ctx.waitUntil("the first window shows its page", timeout: 10) { ctx.isDisplayed(d, w, id1) }
        let b1 = try await ctx.readyBrowser(d, w, id1, fixtureReady: false)
        await E2EInput.press("n", modifiers: .command, in: w)
        try await ctx.waitUntil("⌘N opens a second window, the active one", timeout: 4) {
          windows.open.count == 2 && windows.active !== first && windows.active?.window?.isKeyWindow == true
        }
        let second = try ctx.unwrap(windows.active, "second window's state")
        let w2 = try ctx.unwrap(second.window, "second window")
        ctx.onCleanup { if !second.isClosed { w2.close() } }
        await d.e2eSelectWorkspace(id: two.ws)
        try await ctx.waitUntil("the second window shows its page", timeout: 10) { ctx.isDisplayed(d, w2, id2) }
        let b2 = try await ctx.readyBrowser(d, w2, id2, fixtureReady: false)
        try await ctx.loadFixture(b2, "/media/fullscreen.html", ready: "window.__ready === true || !!document.querySelector('#enter')")
        try await ctx.loadFixture(b1, "/media/fullscreen.html", ready: "window.__ready === true || !!document.querySelector('#enter')")
        windows.bringForward(first)
        try await ctx.env.ensureForeground(w)
        // Video windows that finished entering full screen (the style mask says full screen from the start of the zoom).
        var entered: [ObjectIdentifier] = []
        let enterObserver = NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: nil, queue: .main) { note in
          let id = (note.object as AnyObject?).map { ObjectIdentifier($0) }
          MainActor.assumeIsolated { if let id { entered.append(id) } }
        }
        ctx.onCleanup { NotificationCenter.default.removeObserver(enterObserver) }
        @MainActor func inFullScreen(_ id: String, _ b: any BrowserHandle) -> NSWindow? {
          guard let fw = d.e2eHTMLFullscreenWindow(tabID: id), b.view.window === fw, fw.styleMask.contains(.fullScreen),
                entered.contains(ObjectIdentifier(fw)) else { return nil }
          return fw
        }
        // The first page's fullscreen as the second's below: the fixture's button pressed with a user gesture.
        _ = try await ctx.js(b1, "(document.querySelector('#enter').click(), true)", userGesture: true)
        try await ctx.waitUntil("the first page reports fullscreen", timeout: 5) { b1.state.isFullscreen }
        try await ctx.waitUntil("the first page's video window finished entering full screen", timeout: 8) { inFullScreen(id1, b1) != nil }
        let fw1 = try ctx.unwrap(inFullScreen(id1, b1), "first video window")
        await ctx.sleep(1)
        ctx.onCleanup {
          for b in [b2, b1] where b.state.isFullscreen { b.exitFullscreen() }
        }
        // From the first video's Space, the second window comes forward and its page asks for fullscreen at once (a click
        // landing while macOS is still changing Space): the new video window must not land in the Space being left.
        windows.bringForward(second)
        _ = try await ctx.js(b2, "(document.querySelector('#enter').click(), true)", userGesture: true)
        try await ctx.waitUntil("the second page reports fullscreen", timeout: 5) { b2.state.isFullscreen }
        try await ctx.waitUntil("the second page's own video window finished entering full screen", timeout: 8) {
          inFullScreen(id2, b2).map { $0 !== fw1 } ?? false
        }
        await ctx.sleep(1.5)
        ctx.expect(b2.state.isFullscreen && inFullScreen(id2, b2) != nil, "the second video stays in full screen")
        ctx.expect(b1.state.isFullscreen && fw1.styleMask.contains(.fullScreen), "the first video is still in full screen")
        // Out again, one after the other.
        b2.exitFullscreen()
        try await ctx.waitUntil("the second page back in its browser window", timeout: 8) {
          !b2.state.isFullscreen && b2.view.window === w2 && d.e2eHTMLFullscreenWindow(tabID: id2) == nil
        }
        b1.exitFullscreen()
        try await ctx.waitUntil("no video window left on screen", timeout: 8) {
          !NSApp.windows.contains { $0 is HTMLFullscreenWindow && $0.isVisible }
        }
        w2.performClose(nil)
        try await ctx.waitUntil("the second window closed", timeout: 4) { second.isClosed }
        try await ctx.env.ensureForeground(w)
      }

      // Found: with the browser window itself in full screen (its own Space), a video's full-screen button did nothing:
      // macOS took the video's window straight back out of the full screen it was asked for there, ending the page's.
      // The video now shows over the browser window in that Space. Each way out (Esc, ⌘W, ⌃⌘F, the browser window
      // leaving its full screen) brings the page back to its pane, and only the last one takes the browser window out.
      s.test("html fullscreen: with the browser window in full screen, the page's video goes full screen over it in its Space and comes back to it",
             timeout: 180, requires: shell.union([.foreground])) { ctx in
        let (d, w) = try await ctx.shell()
        let app = try ctx.unwrap((NSApp.delegate as? AppDelegate)?.appState, "app state")
        let t = try await ctx.workspace(d, "Fullscreen in full screen", tree: [("A", [])])
        let id = t.order[0]
        try await ctx.clickRow(d, w, id)
        let b = try await ctx.readyBrowser(d, w, id, fixtureReady: false)
        // Every window and Space event in order, logged at the end: what macOS did with the video window.
        let timeline = FullscreenTimeline()
        let center = NotificationCenter.default, workspaceCenter = NSWorkspace.shared.notificationCenter
        var tokens: [NSObjectProtocol] = []
        for name in [NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
                     NSWindow.willExitFullScreenNotification, NSWindow.didExitFullScreenNotification,
                     NSWindow.willCloseNotification, NSWindow.didBecomeKeyNotification] {
          tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
            let id = (note.object as AnyObject?).map { ObjectIdentifier($0) }
            MainActor.assumeIsolated {
              timeline.note(name.rawValue, id.flatMap { id in NSApp.windows.first { ObjectIdentifier($0) == id } }, browser: w)
            }
          })
        }
        let spaceToken = workspaceCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { _ in
          MainActor.assumeIsolated { timeline.note("activeSpaceDidChange", nil, browser: w) }
        }
        ctx.onCleanup {
          tokens.forEach(center.removeObserver)
          workspaceCenter.removeObserver(spaceToken)
          ctx.log("timeline:\n" + timeline.lines.joined(separator: "\n"))
          if b.state.isFullscreen { b.exitFullscreen() }
          _ = await ctx.poll(timeout: 6) { !NSApp.windows.contains { $0 is HTMLFullscreenWindow && $0.isVisible } }
          if w.styleMask.contains(.fullScreen) {
            w.toggleFullScreen(nil)
            _ = await ctx.poll(timeout: 6) { !w.styleMask.contains(.fullScreen) }
            await ctx.sleep(1)
          }
        }
        @MainActor func browserFullScreen() async throws {
          if !w.styleMask.contains(.fullScreen) {
            await E2EInput.press("f", modifiers: [.control, .command], in: w)
            try await ctx.waitUntil("the browser window finished entering full screen", timeout: 8) {
              w.styleMask.contains(.fullScreen) && timeline.didEnter(w)
            }
          }
          await ctx.sleep(1.5)
          try await ctx.waitUntil("the app follows the browser window into full screen", timeout: 3) { app.isFullScreen }
          try await ctx.env.ensureForeground(w)
        }
        try await browserFullScreen()
        let hole = b.view.convert(b.view.bounds, to: nil)
        if !(b is MockBrowserHandle) {
          try await ctx.loadFixture(b, "/media/fullscreen.html", ready: "window.__ready === true || !!document.querySelector('#enter')")
        }
        /// The video's full-screen button (`button`: the stage's, or the video's own); the page's video window shown over
        /// the browser window, in its Space.
        @MainActor func enter(_ round: String, button: String = "#enter") async throws -> NSWindow {
          timeline.mark("\(round): video full-screen button")
          let spaceChanges = timeline.spaceChanges, leaving = timeline.videoWindowLeaving
          if let mock = b as? MockBrowserHandle {
            mock.simulateHTMLFullscreen(true)
          } else {
            await E2EInput.click(at: try await ctx.windowPoint(for: button, handle: b), in: w)
          }
          // macOS taking the video's window straight back out of full screen (the bug) shows here, before anything else
          // happens to the app.
          try await ctx.waitUntil("\(round): page in a video window of its own, shown", timeout: 5) {
            timeline.videoWindowLeaving != leaving
              || (b.state.isFullscreen && d.e2eHTMLFullscreenWindow(tabID: id).map { $0 !== w && b.view.window === $0 && $0.isVisible } ?? false)
          }
          if timeline.videoWindowLeaving != leaving {
            try ctx.fail("\(round): the video's window left full screen or closed before anything asked it to (macOS took it back)")
          }
          let fw = try ctx.unwrap(d.e2eHTMLFullscreenWindow(tabID: id), "\(round): video window")
          // The page has the keyboard there without a click: a key typed now reaches it.
          if !(b is MockBrowserHandle) {
            _ = try await ctx.js(b, "(window.__keys = [], window.__keyLog || (window.__keyLog = document.addEventListener('keydown', function (e) { window.__keys.push(e.key) }, true) || 1), true)")
            await ctx.sleep(0.3)
            await E2EInput.press("k", in: fw)
            try await ctx.waitUntil("\(round): a key typed in the video window reaches the page", timeout: 3) {
              if timeline.videoWindowLeaving != leaving { return true }
              return try await ctx.js(b, "window.__keys.includes('k')").bool == true
            }
            if timeline.videoWindowLeaving != leaving {
              try ctx.fail("\(round): the video's window left full screen or closed before anything asked it to (macOS took it back)")
            }
          }
          // Past every transition deadline (3 s): the video stays, filling the browser window's screen in its Space.
          await ctx.sleep(4)
          ctx.expect(b.state.isFullscreen, "\(round): the page is still in fullscreen")
          ctx.expect(fw.isVisible && b.view.window === fw, "\(round): the video window still shows the page")
          ctx.expect(fw.isOnActiveSpace && w.isOnActiveSpace, "\(round): the video shows in the browser window's Space, the one in front")
          ctx.expectEqual(timeline.spaceChanges - spaceChanges, 0, "\(round): no Space change going into the video's full screen")
          ctx.expect(fw.frame == w.frame, "\(round): the video window covers the browser window", "\(fw.frame) vs \(w.frame)")
          if let content = fw.contentView?.bounds, b.view.window === fw {
            let f = b.view.convert(b.view.bounds, to: nil)
            ctx.expect(abs(f.width - content.width) < 1 && abs(f.height - content.height) < 1, "\(round): the page fills the video window")
          }
          ctx.expect(fw.isKeyWindow, "\(round): the video window has the keyboard")
          ctx.expectEqual(timeline.videoWindowLeaving, leaving, "\(round): the video's window stayed")
          ctx.expect(w.isVisible && w.styleMask.contains(.fullScreen) && app.isFullScreen, "\(round): the browser window stays in its own full screen")
          return fw
        }
        /// Back in the pane of the browser window, in its Space.
        @MainActor func back(_ round: String, from fw: NSWindow, spaceChanges: Int, browserStaysFullScreen: Bool = true) async throws {
          try await ctx.waitUntil("\(round): the page leaves fullscreen", timeout: 5) { !b.state.isFullscreen }
          try await ctx.waitUntil("\(round): the video window closed", timeout: 6) { !fw.isVisible && d.e2eHTMLFullscreenWindow(tabID: id) == nil }
          try await ctx.waitUntil("\(round): page back in its pane", timeout: 8) {
            b.view.window === w && (!browserStaysFullScreen || {
              let f = b.view.convert(b.view.bounds, to: nil)
              return abs(f.width - hole.width) < 1 && abs(f.height - hole.height) < 1
            }())
          }
          if browserStaysFullScreen {
            await ctx.sleep(1.5)
            ctx.expect(w.styleMask.contains(.fullScreen) && app.isFullScreen, "\(round): the browser window is still in full screen, and the app knows")
            ctx.expectEqual(timeline.spaceChanges - spaceChanges, 0, "\(round): no Space change on the way back")
            ctx.expect(w.isKeyWindow, "\(round): the browser window has the keyboard back")
          }
        }

        // Esc (the page has the keyboard).
        var fw = try await enter("Esc")
        _ = ctx.capture(fw, "html-fullscreen-over-full-screen-window")
        var before = timeline.spaceChanges
        timeline.mark("Esc")
        await E2EInput.press(.escape, in: fw)
        try await back("Esc", from: fw, spaceChanges: before)
        ctx.checkTree(d, "after Esc")

        // ⌘W in the video window (the window has no close button of its own here).
        fw = try await enter("⌘W")
        before = timeline.spaceChanges
        timeline.mark("⌘W")
        await E2EInput.press("w", modifiers: .command, in: fw)
        try await back("⌘W", from: fw, spaceChanges: before)
        ctx.expect(ctx.tab(d, id) != nil, "⌘W: the page is still there")

        // ⌃⌘F: ends the video's full screen only; the browser window stays in its own.
        fw = try await enter("⌃⌘F")
        before = timeline.spaceChanges
        timeline.mark("⌃⌘F")
        await E2EInput.press("f", modifiers: [.control, .command], in: fw)
        try await back("⌃⌘F", from: fw, spaceChanges: before)

        // The browser window chosen over the video (Settings, a link opened from another app, the Window menu): the page
        // leaves fullscreen and shows in its pane, the browser window keeps the keyboard.
        fw = try await enter("browser window chosen")
        before = timeline.spaceChanges
        timeline.mark("browser window brought forward")
        w.makeKeyAndOrderFront(nil)
        try await back("browser window chosen", from: fw, spaceChanges: before)

        // Dew › Settings with the video's keyboard: Settings opens in the browser window under the video, so the page
        // leaves fullscreen for it and Settings is in front with the keyboard.
        fw = try await enter("Settings")
        before = timeline.spaceChanges
        timeline.mark("Dew › Settings")
        let modals = try ctx.unwrap(app.commandSystem?.env.modals, "modals")
        ctx.onCleanup { if modals.modal != nil { modals.dismiss() } }
        let settingsItem = try ctx.unwrap(UISuites.menuItem(representing: CommandID.accountPreferences.rawValue), "Dew › Settings")
        let settingsMenu = try ctx.unwrap(settingsItem.menu, "Settings' menu")
        settingsMenu.performActionForItem(at: settingsMenu.index(of: settingsItem))
        try await ctx.waitUntil("Settings: open", timeout: 3) {
          if case .accountPreferences = modals.modal { return true }
          return false
        }
        try await back("Settings", from: fw, spaceChanges: before)
        modals.dismiss()
        try await ctx.waitUntil("Settings: closed", timeout: 3) { modals.modal == nil }

        // A sheet on the browser window, begun while the video has the keyboard: the page leaves fullscreen, and the
        // sheet shows on the browser window.
        fw = try await enter("sheet")
        timeline.mark("sheet on the browser window")
        let alert = NSAlert()
        alert.messageText = "E2E sheet"
        alert.beginSheetModal(for: w) { _ in }
        ctx.onCleanup { if let sheet = w.attachedSheet { w.endSheet(sheet) } }
        try await ctx.waitUntil("sheet: the page leaves fullscreen", timeout: 5) { !b.state.isFullscreen }
        try await ctx.waitUntil("sheet: the video window closed", timeout: 6) { !fw.isVisible && d.e2eHTMLFullscreenWindow(tabID: id) == nil }
        ctx.expect(w.attachedSheet?.isVisible == true && w.isOnActiveSpace, "sheet: the sheet shows on the browser window, in front")
        w.endSheet(alert.window)
        try await ctx.waitUntil("sheet: page back in its pane", timeout: 8) { b.view.window === w && w.attachedSheet == nil }
        ctx.expect(w.styleMask.contains(.fullScreen) && app.isFullScreen, "sheet: the browser window is still in full screen")
        try await ctx.env.ensureForeground(w)

        // Picture in Picture from the playing video over the browser window: the page leaves fullscreen and the video
        // floats at once (no Space change to wait for, nothing left of the 4 s fallback), the browser window still in
        // its own full screen.
        if !(b is MockBrowserHandle), let tabID = UUID(uuidString: id), let tab = app.runtime.anyTab(withID: tabID) {
          ctx.onCleanup { if tab.liveState.isInPictureInPicture { app.runtime.browser(for: tab)?.exitPictureInPicture() } }
          try await ctx.waitUntil("PiP: the video plays", timeout: 8) { tab.liveState.hasVideo }
          fw = try await enter("PiP", button: "#video-fs")
          before = timeline.spaceChanges
          timeline.mark("PiP")
          let asked = ContinuousClock.now
          // Its key, as bound, typed in the video window.
          try await E2EVideoFullscreen.pressPictureInPicture(ctx, app, in: fw)
          try await ctx.waitUntil("PiP: the video floats, out of fullscreen", timeout: 8) {
            tab.liveState.isInPictureInPicture && !b.state.isFullscreen
          }
          let took = ContinuousClock.now - asked
          ctx.expect(took < .seconds(2), "PiP: it floats without waiting out the fallback", "\(took)")
          try await E2EVideoFullscreen.expectFloatingAndPlaying(ctx, b, "PiP")
          try await ctx.waitUntil("PiP: the video window closed, the page back in its pane", timeout: 5) {
            !fw.isVisible && b.view.window === w
          }
          ctx.expect(w.styleMask.contains(.fullScreen) && app.isFullScreen && w.isOnActiveSpace, "PiP: the browser window still in its own full screen, in front")
          ctx.expectEqual(timeline.spaceChanges - before, 0, "PiP: no Space change")
          app.commandSystem?.env.run(.togglePipInMainPage, keyboardShortcut: true)
          try await ctx.waitUntil("PiP: and back", timeout: 8) { !tab.liveState.isInPictureInPicture }
          await ctx.sleep(1)
          try await ctx.env.ensureForeground(w)
        }

        // The browser window leaving its own full screen (its green button, Mission Control) with the video over it:
        // the video ends at once, nothing is left covering the desktop.
        fw = try await enter("browser window out")
        before = timeline.spaceChanges
        timeline.mark("browser window leaves full screen")
        w.toggleFullScreen(nil)
        try await back("browser window out", from: fw, spaceChanges: before, browserStaysFullScreen: false)
        try await ctx.waitUntil("browser window out: the browser window is out of full screen", timeout: 8) {
          !w.styleMask.contains(.fullScreen) && !app.isFullScreen
        }
        await ctx.sleep(1)
        ctx.expect(!NSApp.windows.contains { $0 is HTMLFullscreenWindow && $0.isVisible }, "browser window out: no video window left on screen")
        try await ctx.waitUntil("browser window out: page back in its pane", timeout: 5) { ctx.isDisplayed(d, w, id) }
        ctx.checkTree(d, "after html fullscreen from full screen")
        try await ctx.env.ensureForeground(w)
      }

      // Found: a mini-window put in full screen by the person (green button, ⌃⌘F) left it as its page's video left
      // fullscreen, and Picture in Picture from there waited its whole deadline for a Space change that never came.
      // A mini-window the page's fullscreen took into full screen still leaves it with the page.
      s.test("html fullscreen: a mini-window in its own full screen stays there as its page's video leaves fullscreen; one the video took in leaves with it",
             timeout: 150, requires: shell.union([.foreground])) { ctx in
        let (d, w) = try await ctx.shell()
        let app = try ctx.unwrap((NSApp.delegate as? AppDelegate)?.appState, "app state")
        let t = try await ctx.workspace(d, "Mini video full screen", tree: [("m", [])])
        let id = t["m"]
        let tabID = try ctx.unwrap(UUID(uuidString: id), "page id")
        try await ctx.clickRow(d, w, id)
        let b = try await ctx.readyBrowser(d, w, id, fixtureReady: false)
        await d.e2eOpenMiniWindow(tabID: id)
        try await ctx.waitUntil("mini-window open", timeout: 3) { d.e2eMiniWindow(tabID: id) != nil }
        let mini = try ctx.unwrap(d.e2eMiniWindow(tabID: id), "mini-window")
        let tab = try ctx.unwrap(app.runtime.anyTab(withID: tabID), "page")
        try await ctx.waitUntil("page shown in the mini-window", timeout: 3) { b.view.window === mini }
        var entered = 0, exited = 0, leaving = 0
        let center = NotificationCenter.default
        let tokens = [
          center.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: mini, queue: .main) { _ in MainActor.assumeIsolated { entered += 1 } },
          center.addObserver(forName: NSWindow.willExitFullScreenNotification, object: mini, queue: .main) { _ in MainActor.assumeIsolated { leaving += 1 } },
          center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: mini, queue: .main) { _ in MainActor.assumeIsolated { exited += 1 } },
        ]
        ctx.onCleanup {
          tokens.forEach(center.removeObserver)
          if b.state.isFullscreen { b.exitFullscreen(); await ctx.sleep(1) }
          if mini.styleMask.contains(.fullScreen) {
            mini.toggleFullScreen(nil)
            _ = await ctx.poll(timeout: 6) { !mini.styleMask.contains(.fullScreen) }
            await ctx.sleep(1)
          }
          app.effects.miniWindows.close(tabID: tabID)
        }
        if !(b is MockBrowserHandle) {
          try await ctx.loadFixture(b, "/media/fullscreen.html", ready: "window.__ready === true || !!document.querySelector('#enter')")
        }
        try await ctx.env.ensureForeground(mini)
        @MainActor func videoFullScreen(_ round: String) async throws {
          if let mock = b as? MockBrowserHandle {
            mock.simulateHTMLFullscreen(true)
          } else {
            await E2EInput.click(at: try await ctx.windowPoint(for: "#enter", handle: b), in: mini)
          }
          try await ctx.waitUntil("\(round): page reports fullscreen", timeout: 5) { b.state.isFullscreen }
        }

        // 1. The person's full screen first (⌃⌘F), then the video's: Esc leaves the window in full screen.
        await E2EInput.press("f", modifiers: [.control, .command], in: mini)
        try await ctx.waitUntil("own: the mini-window finished entering full screen", timeout: 8) { entered == 1 && mini.styleMask.contains(.fullScreen) }
        await ctx.sleep(1)
        try await videoFullScreen("own")
        await ctx.sleep(1)
        ctx.expect(mini.styleMask.contains(.fullScreen) && b.view.window === mini, "own: the video shows in the mini-window, still in full screen")
        await E2EInput.press(.escape, in: mini)
        try await ctx.waitUntil("own: Esc leaves page fullscreen", timeout: 5) { !b.state.isFullscreen }
        // Picture in Picture asked now would go at once: nothing waits for a Space change.
        ctx.expect(!AppState.pageIsInFullScreenWindow(tab), "own: no full-screen window left for Picture in Picture to wait for")
        await ctx.sleep(2.5)
        ctx.expectEqual(leaving, 0, "own: the mini-window never started leaving its full screen")
        ctx.expect(mini.styleMask.contains(.fullScreen) && mini.isVisible, "own: the mini-window is still in full screen")
        ctx.expect(b.view.window === mini, "own: the page is still in the mini-window")
        // Picture in Picture from the playing video there: it floats at once (the mini-window stays in its full screen:
        // no Space change to wait for, nothing left of the 4 s fallback), the mini-window still in full screen.
        if !(b is MockBrowserHandle) {
          ctx.onCleanup { if tab.liveState.isInPictureInPicture { app.runtime.browser(for: tab)?.exitPictureInPicture() } }
          try await ctx.waitUntil("own: the video plays", timeout: 8) { tab.liveState.hasVideo }
          await E2EInput.click(at: try await ctx.windowPoint(for: "#video-fs", handle: b), in: mini)
          try await ctx.waitUntil("own: the video in fullscreen", timeout: 5) { b.state.isFullscreen }
          await ctx.sleep(0.5)
          let asked = ContinuousClock.now
          try await E2EVideoFullscreen.pressPictureInPicture(ctx, app, in: mini)
          try await ctx.waitUntil("own: the video floats, out of fullscreen", timeout: 8) { tab.liveState.isInPictureInPicture && !b.state.isFullscreen }
          let took = ContinuousClock.now - asked
          ctx.expect(took < .seconds(2), "own: Picture in Picture without waiting out the fallback", "\(took)")
          try await E2EVideoFullscreen.expectFloatingAndPlaying(ctx, b, "own")
          await ctx.sleep(1)
          ctx.expect(mini.styleMask.contains(.fullScreen) && leaving == 0, "own: the mini-window still in its full screen after Picture in Picture")
          app.commandSystem?.env.run(.togglePipInMainPage, keyboardShortcut: true)
          try await ctx.waitUntil("own: and back", timeout: 8) { !tab.liveState.isInPictureInPicture }
          await ctx.sleep(0.5)
          try await ctx.env.ensureForeground(mini)
        }
        // Out of the person's full screen, by hand.
        await E2EInput.press("f", modifiers: [.control, .command], in: mini)
        try await ctx.waitUntil("own: out of full screen with ⌃⌘F", timeout: 8) { exited == 1 && !mini.styleMask.contains(.fullScreen) }
        await ctx.sleep(1.5)
        try await ctx.env.ensureForeground(mini)

        // 2. Windowed: the video takes the window into full screen, and Esc takes it back out.
        try await videoFullScreen("page's")
        try await ctx.waitUntil("page's: the mini-window goes full screen for the video", timeout: 8) { entered == 2 && mini.styleMask.contains(.fullScreen) }
        await ctx.sleep(1)
        await E2EInput.press(.escape, in: mini)
        try await ctx.waitUntil("page's: Esc leaves page fullscreen", timeout: 5) { !b.state.isFullscreen }
        try await ctx.waitUntil("page's: the mini-window leaves full screen with it", timeout: 8) { exited == 2 && !mini.styleMask.contains(.fullScreen) }
        try await ctx.waitUntil("page's: the page is back in the windowed mini-window", timeout: 5) { b.view.window === mini && mini.isVisible }

        // 3. Picture in Picture asked right after Esc, the mini-window still leaving the video's full screen: it waits
        // for that, and floats on the Space in front (asked at once, it went with the Space being left).
        if !(b is MockBrowserHandle) {
          await ctx.sleep(1)
          await E2EInput.click(at: try await ctx.windowPoint(for: "#video-fs", handle: b), in: mini)
          try await ctx.waitUntil("PiP after Esc: the mini-window goes full screen for the video", timeout: 8) { entered == 3 && mini.styleMask.contains(.fullScreen) }
          await ctx.sleep(1)
          await E2EInput.press(.escape, in: mini)
          try await ctx.waitUntil("PiP after Esc: Esc leaves page fullscreen", timeout: 5) { !b.state.isFullscreen }
          ctx.log("PiP after Esc: mini-window still leaving full screen as PiP is asked: \(AppState.pageIsInFullScreenWindow(tab))")
          try await E2EVideoFullscreen.pressPictureInPicture(ctx, app, in: mini)
          try await ctx.waitUntil("PiP after Esc: the video floats", timeout: 8) { tab.liveState.isInPictureInPicture }
          ctx.expect(exited == 3 && !mini.styleMask.contains(.fullScreen), "PiP after Esc: the mini-window is out of full screen")
          try await E2EVideoFullscreen.expectFloatingAndPlaying(ctx, b, "PiP after Esc")
          app.commandSystem?.env.run(.togglePipInMainPage, keyboardShortcut: true)
          try await ctx.waitUntil("PiP after Esc: and back", timeout: 8) { !tab.liveState.isInPictureInPicture }
        }
        try await ctx.env.ensureForeground(w)
      }

      // MARK: Quit guard

      s.test("quit guard: a single ⌘Q shows \"Quitting Dew?\" and keeps running", requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let monitor = E2ECommandDriver.system?.monitor
        let missedBefore = monitor?.missedByMonitors ?? 0
        ctx.log("before ⌘Q: key=\(NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "nil") active=\(NSApp.isActive) fr=\(w.firstResponder.map { String(describing: type(of: $0)) } ?? "nil") modals=\(d.e2ePresentedModalIDs()) onActiveSpace=\(w.isOnActiveSpace) fullScreen=\(w.styleMask.contains(.fullScreen))")
        await E2EInput.press("q", modifiers: .command, in: w)
        try await ctx.waitUntil("quit confirmation shown", timeout: 2) { d.e2ePresentedModalIDs().contains { $0.contains("Quitting") } }
        if let monitor, monitor.missedByMonitors != missedBefore {
          ctx.log("⌘Q: \(monitor.missedByMonitors - missedBefore) key event(s) reached the pipeline through a fallback (AppKit skipped the monitors)")
        }
        await ctx.sleep(1.3)
        ctx.expect(!d.e2ePresentedModalIDs().contains { $0.contains("Quitting") }, "confirmation auto-dismissed after 1 s")
        ctx.expect(w.isVisible, "app still running")
      }

      // MARK: Shortcuts / command bar

      s.test("shortcuts: single-key shortcuts vs typing (editable focus)", requires: web.union([.commandDriver])) { ctx in
        let (d, w) = try await ctx.shell()
        let kt = try await ctx.workspace(d, "Keys", tree: [("a", []), ("b", [])], urls: [try ctx.fixture("/focus/editable.html"), try ctx.fixture("/tab", ["n": "60"])])
        let ids = [kt["a"], kt["b"]]
        try await ctx.clickRow(d, w, ids[0])
        let br = try await ctx.readyBrowser(d, w, ids[0])
        await E2EInput.click(at: try await ctx.windowPoint(for: "#text", handle: br), in: w)
        try await ctx.waitUntil("page input focused (isEditableFocused)", timeout: 4) { br.state.isEditableFocused }
        await E2EInput.type("jk", in: w)
        try await ctx.waitForJS(br, "document.getElementById('text').value === 'jk'", timeout: 4)
        ctx.expectEqual(d.e2eActiveTabID(), ids[0], "typing 'j'/'k' in an input did not switch tabs")
        await E2EInput.press(.escape, in: w)
        try await ctx.waitUntil("blurred", timeout: 4) { !br.state.isEditableFocused }
        await E2EInput.press("j", in: w)
        try await ctx.waitUntil("'j' switched to the next tab", timeout: 4) { d.e2eActiveTabID() == ids[1] }
      }

      // A page hidden with the keyboard focus in it has no next key view while it hides, so the window takes the focus
      // (AppKit would otherwise look for one over the whole window); the page shown next takes it, and keys still reach
      // it.
      s.test("workspace switch: the focused page hands the focus over as it hides, the shown page takes it and gets the keys",
             requires: web.union([.commandDriver])) { ctx in
        let (d, w) = try await ctx.shell()
        let editable = try ctx.fixture("/focus/editable.html")
        let b = try await ctx.workspace(d, "Focus B", tree: [("b", [])], urls: [editable])
        try await ctx.clickRow(d, w, b["b"])  // shown only once it's the active page (readyBrowser waits for that)
        let brB = try await ctx.readyBrowser(d, w, b["b"])
        let a = try await ctx.workspace(d, "Focus A", tree: [("a", []), ("a2", [])], urls: [editable, try ctx.fixture("/tab", ["n": "61"])])
        ctx.onCleanup {
          await d.e2eDeleteWorkspace(id: a.ws)
          await d.e2eDeleteWorkspace(id: b.ws)
        }
        try await ctx.clickRow(d, w, a["a"])
        let brA = try await ctx.readyBrowser(d, w, a["a"])
        await E2EInput.click(at: try await ctx.windowPoint(for: "#text", handle: brA), in: w)
        try await ctx.waitUntil("page A's field has the focus", timeout: 4) { brA.state.isEditableFocused }
        @MainActor func stat(_ h: any BrowserHandle, _ k: String) -> Int { (DewEngineBootstrap.diagnostics(h)[k] as? NSNumber)?.intValue ?? -1 }
        @MainActor func inside(_ h: any BrowserHandle) -> Bool { (DewEngineBootstrap.diagnostics(h)["firstResponderInside"] as? Bool) ?? false }
        let oldArm = ProcessInfo.processInfo.environment["DEW_ENGINE_KEY_SEARCH_ON_HIDE"] != nil
        // The switch hides page A after the window's commit, and the window took the keyboard from it in the switch's
        // turn already (`AppState.releaseKeysFromPagesLeftBehind`): its hide finds no focus to hand over, and AppKit
        // asks it nothing. `DEW_SWITCH_SYNC_SAME_TURN=1`: hidden in the turn, it hands the focus over itself, as before.
        let releasedInTurn = !AppState.switchSyncSameTurn
        let released = stat(brA, "focusReleasedOnHide"), after = stat(brA, "focusReleasedAfterHide")
        let skipped = stat(brA, "keySearchesSkipped")
        await d.e2eSelectWorkspace(id: b.ws)
        try await ctx.waitUntil("page B has the keyboard focus", timeout: 4) { inside(brB) && !inside(brA) }
        ctx.log("A hidden: the window had the focus right after +\(stat(brA, "focusReleasedOnHide") - released), moved by Dew after the hide +\(stat(brA, "focusReleasedAfterHide") - after), AppKit's asks answered with none +\(stat(brA, "keySearchesSkipped") - skipped)\(oldArm ? " (old arm)" : ""); first responder \(w.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")")
        // Counted only when the window itself is first responder right after the hide: no view was picked, so no search.
        ctx.expectEqual(stat(brA, "focusReleasedOnHide") - released, oldArm || releasedInTurn ? 0 : 1, "right after page A hid, the window had the focus")
        if !oldArm {
          if !releasedInTurn {
            ctx.expect(stat(brA, "keySearchesSkipped") > skipped, "AppKit asked page A's views for the next key view and got none")
          }
          ctx.expectEqual(stat(brA, "focusReleasedAfterHide") - after, 0, "AppKit itself handed the focus over (no move by Dew after)")
        }
        ctx.expectEqual(w.firstResponder.map { String(describing: type(of: $0)) }, "RenderWidgetHostViewCocoa", "the page has it, not a sidebar view")
        // Back: page A takes the focus again, its field still focused inside it, and typing lands there.
        await d.e2eSelectWorkspace(id: a.ws)
        try await ctx.waitUntil("page A has the keyboard focus again", timeout: 4) { inside(brA) && brA.state.isEditableFocused }
        await E2EInput.type("jk", in: w)
        try await ctx.waitForJS(brA, "document.getElementById('text').value === 'jk'", timeout: 4)
        ctx.expectEqual(d.e2eActiveTabID(), a["a"], "typing 'j'/'k' went to the field, not to the tab shortcuts")
        // A page switch gives the page shown the keyboard in the switch's turn, as Chromium's tab change does: waiting
        // 50 ms, a key typed right after a quick page showed would go to Dew. The test is foreground-only; a run that
        // lost the front (the window not key: the pass then waits for it to become key) skips this check, logged.
        if NSApp.isActive, w.isKeyWindow {
          try await ctx.clickRow(d, w, a["a2"])
          let brA2 = try await ctx.readyBrowser(d, w, a["a2"])
          try await ctx.clickRow(d, w, a["a"])
          try await ctx.waitUntil("page A has the keyboard focus before the switch", timeout: 4) { inside(brA) }
          // Read at the end of the run-loop turn that first shows it (before the run loop sleeps).
          let seen = Seen()
          let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 3_000_001) { _, _ in
            MainActor.assumeIsolated {
              if seen.focused == nil, ctx.isDisplayed(d, w, a["a2"]) { seen.focused = inside(brA2) }
            }
          }
          CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
          await d.e2eSelectTab(id: a["a2"])
          _ = await ctx.poll(timeout: 4) { seen.focused != nil }
          CFRunLoopObserverInvalidate(observer)
          ctx.expect(seen.focused == true, "the page shown has the keyboard at the end of the turn it shows in", String(describing: seen.focused))
        } else {
          ctx.log("window not key: the switch-turn focus check isn't run")
        }
      }
      s.test("workspace switch in the background (another window key): back in the window, the page has the keys without a click",
             requires: web.union([.commandDriver])) { ctx in
        let (d, w) = try await ctx.shell()
        let editable = try ctx.fixture("/focus/editable.html")
        let b = try await ctx.workspace(d, "Back B", tree: [("b", [])], urls: [editable])
        try await ctx.clickRow(d, w, b["b"])  // shown only once it's the active page (readyBrowser waits for that)
        _ = try await ctx.readyBrowser(d, w, b["b"])
        let a = try await ctx.workspace(d, "Back A", tree: [("a", [])], urls: [editable])
        let other = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 320, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        other.title = "E2E other window"
        ctx.onCleanup {
          other.close()
          await d.e2eDeleteWorkspace(id: a.ws)
          await d.e2eDeleteWorkspace(id: b.ws)
        }
        try await ctx.clickRow(d, w, a["a"])
        let brA = try await ctx.readyBrowser(d, w, a["a"])
        await E2EInput.click(at: try await ctx.windowPoint(for: "#text", handle: brA), in: w)
        try await ctx.waitUntil("page A's field has the focus", timeout: 4) { brA.state.isEditableFocused }
        @MainActor func inside(_ h: any BrowserHandle) -> Bool { (DewEngineBootstrap.diagnostics(h)["firstResponderInside"] as? Bool) ?? false }
        other.makeKeyAndOrderFront(nil)
        try await ctx.waitUntil("the other window is key", timeout: 3) { other.isKeyWindow && !w.isKeyWindow }
        // Away and back while the window isn't key, as a `dew workspaces` call from a terminal does.
        await d.e2eSelectWorkspace(id: b.ws)
        await ctx.sleep(0.3)
        await d.e2eSelectWorkspace(id: a.ws)
        await ctx.sleep(0.3)
        ctx.log("in the background: first responder \(w.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"), A inside \(inside(brA))")
        other.orderOut(nil)
        w.makeKeyAndOrderFront(nil)
        try await ctx.waitUntil("the window is key again", timeout: 3) { w.isKeyWindow }
        try await ctx.waitUntil("page A has the keyboard focus again, its field focused", timeout: 4) { inside(brA) && brA.state.isEditableFocused }
        await E2EInput.type("jk", in: w)
        try await ctx.waitForJS(brA, "document.getElementById('text').value === 'jk'", timeout: 4)
      }

      s.test("command bar: open with Space, type a URL, Enter navigates", requires: shell.union([.commandDriver, .foreground])) { ctx in
        let (d, w) = try await ctx.shell()
        let c = E2EDrivers.commands!
        let ct = try await ctx.workspace(d, "Cmd", tree: [("a", [])])
        let (ws, ids) = (ct.ws, [ct["a"]])
        try await ctx.clickRow(d, w, ids[0])
        await E2EInput.click(at: NSPoint(x: w.contentView!.bounds.midX, y: w.contentView!.bounds.midY), in: w)
        await E2EInput.press(.space, in: w)
        try await ctx.waitUntil("command bar open", timeout: 3) { c.e2eIsCommandBarOpen }
        let target = try ctx.fixture("/nav/c.html")
        let v0 = c.e2eCommandBarResultsVersion
        await E2EInput.type(target.absoluteString, in: w, interval: 0.005)
        try await ctx.waitUntil("results updated", timeout: 3) { c.e2eCommandBarResultsVersion > v0 && !c.e2eCommandBarResults().isEmpty }
        await E2EInput.press(.returnKey, in: w)
        try await ctx.waitUntil("navigated to /nav/c.html", timeout: 10) {
          d.e2eWorkspaces().first { $0.id == ws }?.tabs.contains { $0.url?.path == "/nav/c.html" } ?? false
        }
        ctx.expect(!c.e2eIsCommandBarOpen, "command bar closed after execute")
      }

      // MARK: First click into the page after a reload / command bar / modal (UIFirstClickTests.swift)
      addFirstClickTests(s)

      // MARK: A clicked video or player keeps Space, ↑ and ↓ (UIVideoKeysTests.swift)
      addVideoKeysTests(s)

      // MARK: The window's drag regions at rest (UIDragRegionTests.swift)
      addDragRegionTests(s)

      // MARK: A local page's project: the title pill's button, its card, the refused page (UILocalProjectTests.swift)
      addLocalProjectTests(s)
      addDevServerTests(s)
      addLocalPageErrorTests(s)

      // MARK: The title pill's hover follows a quick pointer (UITitlePillHoverTests.swift)
      addTitlePillHoverTests(s)

      // MARK: Sidebar row animations (UISidebarAnimationTests.swift)
      addSidebarAnimationTests(s)
      // MARK: Reduce Motion: the sidebar crossfades in place, the page card snaps (UISidebarReduceMotionTests.swift)
      addSidebarReduceMotionTests(s)
      // MARK: Closing the shown page shows the next one before the row pass (UISidebarCloseTests.swift)
      addSidebarCloseTests(s)
      // MARK: A closed page's browser closes after the commit that shows the next page (UICloseUnloadAfterCommitTests.swift)
      addCloseUnloadAfterCommitTests(s)
      // MARK: Classic sidebar's flip keeps the rows both sidebars have (UISidebarClassicSwitchTests.swift)
      addSidebarClassicSwitchTests(s)
      // MARK: A workspace switch gives the rows in view their new rows in place (UISidebarSwitchRowsTests.swift)
      addSidebarSwitchRowsTests(s)
      // MARK: A workspace switch draws the pinned pages and Favorites as they end up (UISidebarSwitchFlickerTests.swift)
      addSidebarSwitchFlickerTests(s)
      addSidebarListGeometryTests(s)
      // MARK: Page rows take their pages' title, favicon and load once a frame (UISidebarRowUpdateTests.swift)
      addSidebarRowUpdateTests(s)
      // MARK: A page row's pill is a tap button: same look, same clicks (UISidebarRowLookTests.swift)
      addSidebarRowLookTests(s)

      // MARK: Empty workspace: New Page row + wallpaper from the first frames (UIEmptyWorkspaceTests.swift)
      addEmptyWorkspaceTests(s)
      // An empty workspace's New Page button turns into its New Page (UIEmptyWorkspaceNewPageTests.swift)
      addEmptyWorkspaceNewPageTests(s)
      // Free (unload) on the shown page leaves no page shown, and nothing loads (UIUnloadByHandTests.swift)
      addUnloadByHandTests(s)
      // Task Manager: each page's, extension's and Dew's own memory and CPU; Unload and End process (UITaskManagerTests.swift)
      addTaskManagerTests(s)
      // Shelves: a click on empty space keeps a shelf's name (UIShelfNameTests.swift)
      addShelfNameTests(s)
      // Shelves: sideways scrolls over a card move the strip, a card's ⋯, the sheet's Export (UIShelvesModalTests.swift)
      addShelvesModalTests(s)
      // MARK: Quick, the one inbox Q goes to (UIQuickWorkspaceTests.swift)
      addQuickWorkspaceTests(s)

      // MARK: New Page row pinned to the bottom of a long list (UISidebarNewPagePinTests.swift)
      addNewPagePinTests(s)
      // A click on New Page: card, page and row in one frame (UISidebarNewPageClickTests.swift)
      addNewPageClickTests(s)

      // MARK: The Side section follows Main and grows with its pages up to 70 % of the window (UISidebarSideSectionTests.swift)
      addSideSectionTests(s)
      // A side page dropped on a main page's row attaches to it (UISidebarAttachSideTests.swift)
      addAttachSideTests(s)

      // MARK: A page dragged above Main's first page lands at its top (UISidebarDragOvershootTests.swift)
      addDragOvershootTests(s)

      // MARK: The list scrolls under a page held on its edge; a page picked up low moves it up (UISidebarDragScrollTests.swift)
      addDragScrollTests(s)

      // MARK: A page drag's rows at most once a display frame; the drop's at once (UISidebarDragFrameTests.swift)
      addDragFrameTests(s)

      // MARK: A page dropped where it shows as a subpage becomes one (UISidebarSubpageDropTests.swift)
      addSubpageDropTests(s)

      // MARK: Peek: a link shown over its page, and every way out (UIPeekTests.swift)
      addPeekTests(s)
      // Peek in a mini-window: only close and pop out (UIPeekMiniWindowTests.swift)
      addPeekMiniWindowTests(s)
      // MARK: A pop-up popped out from a mini-window's page leaves the main window alone (UIMiniWindowPopupPopOutTests.swift)
      addMiniWindowPopupPopOutTests(s)

      // MARK: The dew command line tool, run as a user or agent runs it (UIDewCommandLineTests.swift)
      addDewCommandLineTests(s)
      addDewPageTextTests(s)

      // MARK: "Send to Agent" and dew picked; an agent's ask in its chat in Agents (Private/)
      s.addTests(at: "agents.connect")
      // MARK: dew mcp and dew skill, run as an MCP client and an agent run them (UIDewMCPTests.swift)
      addDewMCPTests(s)
      // MARK: Connected agents and the skill's copies (UIDewConnectTests.swift)
      addDewConnectTests(s)

      // MARK: Agents asked before they control a site, and the answers in Settings (UIDewAgentPermissionTests.swift)
      addDewAgentPermissionTests(s)

      // MARK: AppleScript, as launchers drive it (UIAppleScriptTests.swift)
      addAppleScriptTests(s)

      // Developer mode's switch, menu, command-bar section and tools (UIDeveloperModeTests.swift)
      addDeveloperModeTests(s)

      // MARK: With agents off, Dew asks to turn them on (UIDewAgentSwitchTests.swift)
      addDewAgentSwitchTests(s)

      // MARK: Agents' sessions, runs, threads and composer; dew cdp, extension frames and debugging extensions (Private/)
      s.addTests(at: "agents")
      // An extension controlling a page: its marker and Stop (UIExtensionMarkerTests.swift)
      addExtensionMarkerTests(s)

      // Drop-down lists in the page, a page's own tools (UIDewAgentPageTests.swift)
      addDewAgentPageTests(s)

      // The agent's pointer, and the person taking a page over (UIAgentCursorTests.swift), and what agents point out
      // (UIAgentPointTests.swift)
      addAgentCursorTests(s)
      addAgentPopupTests(s)
      addAgentPointTests(s)
      // An agent's question on a page in a mini-window (UIAgentMiniWindowAskTests.swift)
      addAgentMiniWindowAskTests(s)

      // MARK: "Open subpage?" in a mini-window (UIMiniWindowSubpageTests.swift)
      addMiniWindowSubpageTests(s)
      addDesktopFollowTests(s)
      addDesktopNotificationTests(s)

      // MARK: A click on a modal's card keeps it; only a click beside it is a click out (UIModalClickInsideTests.swift)
      addModalClickInsideTests(s)
      // MARK: The list modals on Lazy Search's recipe (UIListModalTests.swift)
      addListModalTests(s)
      // Esc in the private modals (Organize's quick card): the agents' tests' provider adds them
      s.addTests(at: "modals")
      // A click on Peek or between its buttons never reaches the layer that closes it (UIClickThroughTests.swift)
      addClickThroughTests(s)

      // MARK: Mini-window: "Open in" for links from other apps; every way out returns the page (UIMiniWindowReturnTests.swift)
      addMiniWindowReturnTests(s)

      // MARK: Mini-window: opens on the display in use, ⌥⌘N's bar's (UIMiniWindowDisplayTests.swift)
      addMiniWindowDisplayTests(s)

      // MARK: Mini-window: the page keeps its rounded corners (UIMiniWindowCornerTests.swift)
      addMiniWindowCornerTests(s)

      // MARK: Air Traffic: "always open in" rules for links from other apps (UIAirTrafficTests.swift)
      addAirTrafficTests(s)
      addMiniWindowPolishTests(s)
      addMiniWindowOrderTests(s)

      // MARK: Mini-window: D / ⌘W mark its page as done (UIMiniWindowShortcutTests.swift)
      addMiniWindowShortcutTests(s)

      // MARK: Edit ▸ Undo: Dew's last step or a field's typing, one item (UIEditUndoMenuTests.swift)
      addEditUndoMenuTests(s)

      // MARK: Mini-window: what its page asks shows there, not in the main window (UIMiniWindowPromptTests.swift)
      addMiniWindowPromptTests(s)
      addPageCardsTests(s)

      // MARK: A page with unsaved changes asks before it's left (UILeavePageTests.swift, patch 0087)
      addLeavePageTests(s)
      addLeavePagePeekTests(s)

      // MARK: Mini-window: extensions see its page as the active tab (UIMiniWindowExtensionTests.swift)
      addMiniWindowExtensionTests(s)

      // MARK: A site's device chooser is Dew's own (UISiteDeviceTests.swift, patch 0018)
      addSiteDeviceTests(s)
      addSiteDeviceMoveTests(s)
      addPageQuestionCardTests(s)
      s.addTests(at: "needsYou")

      // MARK: A site's passkey with a phone or a security key is Dew's own card (UIPasskeyTests.swift, patch 0029)
      addPasskeyTests(s)
      // Dew's own passkey store answers as this Mac's (UIPasskeyStoreTests.swift, patch 0067)
      addPasskeyStoreTests(s)

      // MARK: Mini-window: closed with a header tooltip up, nothing is left behind (UIMiniWindowLeftoverTests.swift)
      addMiniWindowLeftoverTests(s)

      // MARK: Mini-window: the ⌄ list starts fresh each time and ⌄ again closes it (UIMiniWindowWorkspaceListTests.swift)
      addMiniWindowWorkspaceListTests(s)

      // MARK: Scroll hover: only the row under a still pointer is lit as a list scrolls (UIScrollHoverTests.swift)
      addScrollHoverTests(s)

      // MARK: Popover buttons: two quick clicks never zoom the window; a second click closes the popover, a third opens it (UITitleBarDoubleClickTests.swift)
      addTitleBarDoubleClickTests(s)

      // MARK: Leftover pages: an app link's or a sign-in's subpage closes, back to its opener (UILeftoverPagesTests.swift)
      addLeftoverPagesTests(s)

      // MARK: Magic theme follows the page's sampled top color (UIMagicPaletteTests.swift)
      addMagicPaletteTests(s)
      // MARK: The Custom theme's picker (UIThemePickerTests.swift)
      addThemePickerTests(s)
      // MARK: Settings' search: the title row's field, its results and the jump (UISettingsSearchTests.swift)
      addSettingsSearchTests(s)
      addDiscardTests(s)
      // MARK: A freed page comes back with its last picture (UICrashNoteComebackTests.swift)
      addComebackTests(s)
      // MARK: The note after a crash, under the pages (UICrashNoteComebackTests.swift)
      addCrashNoteTests(s)
      // MARK: Help's reports: the send sheet, Your reports, the crash note's Report it (UIReportsTests.swift)
      addReportsTests(s)
      // MARK: The page in front's errors on the send sheet (UIReportPageErrorsTests.swift)
      addReportPageErrorsTests(s)

      // MARK: Unified top bar: the URL row's band takes the page's top color (UIUnifiedTopBarTests.swift)
      addUnifiedTopBarTests(s)

      // MARK: A Peek asked to go full screen (UIPeekFullScreenTests.swift)
      addPeekFullScreenTests(s)
      // An extension bringing its popup window forward: Bitwarden's Unlock (UIExtensionWindowForwardTests.swift)
      addExtensionWindowForwardTests(s)

      // MARK: Your buttons: the top bar's and the title bar's buttons, Edit buttons… (UIYourButtonsTests.swift)
      addYourButtonsTests(s)
      // Drawn symbols in the top bar, beside SF Symbols (UIDrawnSymbolsTests.swift)
      addDrawnSymbolsTests(s)
      // The pinned extensions in the title pill, Ask Dew by Lazy Search (UITopBarExtensionsTests.swift)
      addTopBarExtensionsTests(s)
      // The pages' rows cut at their cards' edges as a side page slides in and out (UITopBarPageCutTests.swift)
      addTopBarPageCutTests(s)
      // An extension's Activate the extension key toggles its popup (UIExtensionActionKeyTests.swift)
      addExtensionActionKeyTests(s)

      // MARK: The find bar has the band's look from the start (UIFindBarTests.swift)
      addFindBarTests(s)
      // ⌘F in a mini-window and in a Peek (UIFindBarElsewhereTests.swift)
      addFindBarElsewhereTests(s)
      // Using a web page: the sweep's fixes against the real engine (UIPageSweepTests.swift)
      addPageSweepTests(s)

      // MARK: A page's sign-in and prompt() cards take the keys from the page (UIPromptFocusTests.swift)
      addPromptFocusTests(s)
      addKeyboardHomeTests(s)
      addLeavePageFieldTests(s)
      addScreenSharePickerTests(s)

      // MARK: The error card goes when Chromium's own retry loads the page (UIErrorCardTests.swift)
      addErrorCardTests(s)

      // MARK: A slow page says so, the pill is full once the main content is in, the error card retries (UISlowPageTests.swift)
      addSlowPageTests(s)

      // MARK: dew://extensions is Chromium's extensions page under Dew's name (UIDewPagesTests.swift)
      addDewPagesTests(s)

      // MARK: Liquid Glass frame and sidebar (UILiquidGlassTests.swift)
      addLiquidGlassTests(s)

      // MARK: No glass over the rows or the page lets their text through (UIGlassLegibilityTests.swift)
      addGlassLegibilityTests(s)
      addGlassPourTests(s)
      addGlassShadowTests(s)

      // MARK: Toasts take hover and clicks (UIToastTests.swift)
      addToastTests(s)

      // MARK: The top bar's downloads glyph takes progress 4 times a second (UIDownloadsGlyphTests.swift)
      addDownloadsGlyphTests(s)
      // MARK: The right panel's Downloads: Clear all, a finished row, Back (UIDownloadsPanelTests.swift)
      addDownloadsPanelTests(s)
      // MARK: Native local-agent chat UI and fake runtime (LocalAgentE2ETests.swift)
      addLocalAgentTests(s)
      // MARK: Tips: hints as toasts and card models, the tour in the Playground; run with --hints (UIHintsTests.swift)
      addHintsTests(s)

      // MARK: History (⌘Y): the clock, rows with the site, Remove with Undo, picks (UIHistoryTests.swift)
      addHistoryTests(s)

      // MARK: Lazy Search's answers on the Mac: first, Return copies (UILazySearchAnswerTests.swift)
      addLazySearchAnswerTests(s)

      // MARK: Lazy Search's ⌘⌫ with real keys: the line on an open page's row, no ⌘ lock (UILazySearchKeysTests.swift)
      addLazySearchKeysTests(s)

      // MARK: Lazy Search's close: the dim lifts once, no flicker (UILazySearchCloseDimTests.swift)
      addLazySearchCloseDimTests(s)

      // MARK: A question over Settings, open and close: frames and timings (UISettingsSheetMotionTests.swift)
      addSettingsSheetMotionTests(s)

      // MARK: The permission guide over System Settings (UIPermissionGuideTests.swift)
      addPermissionGuideTests(s)

      // MARK: A link's or image's page menu opens it as a subpage, in the split screen or as a separate page (UIPageContextMenuTests.swift)
      addPageContextMenuTests(s)

      // MARK: Row hover over the favicon / title / buttons (UISidebarHoverTests.swift)
      addSidebarHoverTests(s)

      // MARK: An assistive app asking late reads the column's pages (UISidebarAccessibilityTests.swift)
      addSidebarAccessibilityTests(s)

      // MARK: A menu's color row reads its dots enabled, dimmed only when they can't be picked (UIMenuSwatchTests.swift)
      addMenuSwatchTests(s)

      // MARK: Folders and dividers of Main pages (UISidebarFolderTests.swift)
      addSidebarFolderTests(s)

      // MARK: The selected page is embossed like a favorite tile (UISidebarEmbossTests.swift)
      addSidebarEmbossTests(s)

      // MARK: Leaving focus mode resizes the page with its card (UIFocusModeResizeTests.swift)
      addFocusModeResizeTests(s)

      // MARK: The window dragged to its smallest (UIWindowMinimumTests.swift)
      addWindowMinimumTests(s)

      // MARK: A page shown on a switch is framed before it joins its pane (UIPaneAttachTests.swift)
      addPaneAttachTests(s)

      // MARK: The band crossfades only a color change that can be seen (UIBandFadeTests.swift)
      addBandFadeTests(s)

      // MARK: ⌘← slides the page and its card's top bar as one piece (UISidebarPageClipTests.swift)
      addSidebarPageClipTests(s)

      // MARK: ⌘→ opening and closing the right panel, frame by frame (UIRightPanelClipTests.swift)
      addRightPanelClipTests(s)

      // MARK: ⌃⌘F pressed again while the window leaves full screen (UIWindowFullScreenTests.swift)
      addWindowFullScreenTests(s)

      // MARK: An extension's popup and windows in a full-screen window (UIExtensionFullScreenTests.swift)
      addExtensionFullScreenTests(s)

      // MARK: The stoplights' size, gap and place (UIStoplightsTests.swift)
      addStoplightsTests(s)

      // MARK: Side views' toggles pressed again while the right panel opens (UISideViewToggleTests.swift)
      addSideViewToggleTests(s)
      addCheatSheetKeptTests(s)

      // MARK: ⌥[ / ⌥] walk the recently used pages (UILastAccessedTests.swift)
      addLastAccessedTests(s)

      // MARK: The controls guides point at are tagged where they show (UIAnchorsTests.swift)
      addAnchorsTests(s)

      // MARK: The Undo pill takes a click anywhere (UIToastUndoTests.swift)
      addToastUndoTests(s)

      // MARK: Toasts drawn in their own layer; a download's toast at most 4 updates a second (UIToastLayerTests.swift)
      addToastLayerTests(s)

      // MARK: The shell's animations on the parts they move, not the whole root (UIRootAnimationScopeTests.swift)
      addRootAnimationScopeTests(s)

      // MARK: The workspace column's drop frames follow layout and scroll during a drag only (UISidebarDropFramesTests.swift)
      addSidebarDropFramesTests(s)

      // MARK: Peek, the pages' questions and pop-ups drawn in their own layer (UIModalLayerHostTests.swift)
      addModalLayerHostTests(s)

      // MARK: A palette update with the same outputs writes nothing (UIPaletteEqualUpdatesTests.swift)
      addPaletteEqualUpdatesTests(s)

      // MARK: Labels keep their size, and showing a page wakes only two rows (UIRowWakeTests.swift)
      addRowWakeTests(s)

      // MARK: ⌘K, Lazy Search and the ⌘T card drawn in a layer beside the root (UICommandLayerTests.swift)
      addCommandLayerTests(s)

      // MARK: A page dropped into a closed folder is swallowed by a Core Animation move (UISidebarGulpTests.swift)
      addSidebarGulpTests(s)

      // MARK: macOS puts the one-time code bubble under the caret (UIAutofillAnchorTests.swift)
      addAutofillAnchorTests(s)

      // MARK: The floating sidebar comes out as a panel over the page (UIFloatingSidebarPanelTests.swift)
      addFloatingSidebarPanelTests(s)
      addFloatingSidebarDockTests(s)
      // MARK: Side Page and the stoplights move with their surface as they change homes (UISidebarControlsMotionTests.swift)
      addSidebarControlsMotionTests(s)

      // MARK: The sidebar on the right, the left one's mirror image (UIRightSidebarTests.swift)
      addRightSidebarTests(s)

      // MARK: The top bar's controls over the sidebar's column as it opens from closed (UITopBarOpenMotionTests.swift)
      addTopBarOpenMotionTests(s)
      // MARK: The sidebar as a strip at the top (UITopStripTests.swift, UITopStripFoldersTests.swift)
      addTopStripTests(s)
      addTopStripFolderTests(s)
      addTopStripFeedbackTests(s)
      addStripMouseReview(s)

      // MARK: A file dropped on a page reaches it, wherever the sidebar is (UIPageFileDropTests.swift)
      addPageFileDropTests(s)

      // MARK: ⌘→ shows the side page on the next turn, not after the 100 ms debounce (UISidePageNextTurnTests.swift)
      addSidePageNextTurnTests(s)
      // MARK: A pop-up popped out from a Side page is a Side subpage (UISidePopupPopOutTests.swift)
      addSidePopupPopOutTests(s)
      // MARK: A pop-up's card shows in place; its action bar slides in (UIPopupCardTests.swift)
      addPopupCardTests(s)

      // MARK: A workspace switch hides the page left behind after the window's commit (UISwitchTurnTests.swift)
      addSwitchTurnTests(s)
      // MARK: ⌘→ puts the side page in the side card in the open's own pass (UISplitOpenStepTests.swift)
      addSplitOpenStepTests(s)
      // MARK: The side page dragged by its address onto the main card goes to Main (UISidePageAddressDragTests.swift)
      addSidePageAddressDragTests(s)
      // MARK: A click on the split divider keeps the chosen width (UISplitDividerTests.swift)
      addSplitDividerTests(s)
      // MARK: A mouse's Back and Forward side buttons act on the page under the pointer (UIMouseSideButtonTests.swift)
      addMouseSideButtonTests(s)

      // MARK: The workspace row: workspaces under the title (UIWorkspaceRowTests.swift)
      addWorkspaceRowTests(s)

      // MARK: The sidebar's corner "+" and its create menu, with the workspace row (UISidebarCreateMenuTests.swift)
      addSidebarCreateMenuTests(s)
      addPopoverHoverTests(s)

      // MARK: What covers a page keeps its own pointer (UICursorHoverTests.swift)
      addCursorHoverTests(s)

      // MARK: Dew's popovers over dense text, light and dark (UIPopoverGlassTests.swift)
      addPopoverGlassTests(s)

      // MARK: Preferences rows take effect (UIPreferencesTests.swift)
      addPreferencesTests(s)
      addSavedSiteSettingsTests(s)
      addSiteSettingsDefaultRowTests(s)
      addSiteZoomResetTests(s)
      // MARK: Websites › User agent Chrome / Edge: user agent and client hints (UISiteUserAgentTests.swift)
      addSiteUserAgentTests(s)
      // MARK: FedCM: Chromium's bubble, the IdP's pop-up card, Sign-in prompts (UIFedCMTests.swift)
      addFedCMTests(s)

      // MARK: Settings › General › Theme's pictures as stills (UISettingsLookPictureTests.swift)
      addSettingsLookPictureTests(s)
      // MARK: Settings › Shortcuts: recording keys keeps the app answering (UIShortcutsRecordingTests.swift)
      addShortcutsRecordingTests(s)
      // MARK: The quick search's and Reopen closed page's keys in Classic, as stills (UIQuickSearchKeyLookTests.swift)
      addQuickSearchKeyLookTests(s)

      // MARK: Tweak records: Settings › Tweaks, the switches, versions (UITweaksTests.swift)
      addTweaksTests(s)
      addSuggestionsTests(s)
      addSuggestionMakersTests(s)
      addSiteSuggestionToastTests(s)

      // MARK: Workspace profiles: toggles move the shown page (UIWorkspaceProfileTests.swift)
      addWorkspaceProfileTests(s)
      // MARK: The Workspaces sheet: every workspace's pages; go to one, drag one to another workspace (UIWorkspaceOverviewTests.swift)
      addWorkspaceOverviewTests(s)
      // MARK: Dew's own workspaces' glyphs, rest and hovered (UISpecialWorkspaceIconsTests.swift)
      addAgentsTitleGlyphTest(s)
      // MARK: Extensions reach every profile's workspaces (UIExtensionProfileTests.swift)
      addExtensionProfileTests(s)
      // MARK: Installing: the Web Store prompt left unanswered, unpacked folders (UIExtensionInstallTests.swift)
      addExtensionInstallTests(s)
      // MARK: The Extensions panel: +, the empty panel, tiles three a row (UIExtensionsManagerTests.swift)
      addExtensionsManagerTests(s)
      // MARK: An extension's kept camera / microphone in Site settings (UIExtensionMediaSettingsTests.swift)
      addExtensionMediaSettingsTests(s)
      addExtensionPermissionsTests(s)
      // MARK: An extension's pages asking for the microphone (UIExtensionMediaTests.swift)
      addExtensionMediaTests(s)

      // MARK: Sidebar bottom: no footer, ⌘ in the top bar, the bottom place; title → Workspace Settings (UISidebarBottomTests.swift)
      addSidebarBottomTests(s)
      // MARK: The player card at the sidebar's bottom (UINowPlayingTests.swift)
      addNowPlayingTests(s)
      // MARK: Tooltips draw their own bubble and tip (UIToolTipTests.swift)
      addToolTipTests(s)
      // MARK: A page's preview card beside the sidebar (UIPageHoverCardTests.swift)
      addPageHoverCardTests(s)
      // MARK: Favorites (pinned pages above every shared-profile workspace's pages)
      addFavoritesTests(s)
      addFavoriteHomeTests(s)
      // MARK: More windows on one session (UIWindowsTests.swift)
      addWindowsTests(s)
      // MARK: DevTools docked beside its page (UIDevToolsDockTests.swift)
      addDevToolsDockTests(s)
      // MARK: A window takes its frame before its content is laid out (UILaunchFrameTests.swift)
      addLaunchFrameTests(s)
      // MARK: The page is laid out at its card's inner size in every layout (UIPageViewportTests.swift)
      addPageViewportTests(s)
      // MARK: Launch work the first picture doesn't need waits until it's drawn (UILaunchAfterShowTests.swift)
      addLaunchAfterShowTests(s)
      // MARK: Background services start after the window's first frame (UILaunchServicesTests.swift)
      addLaunchServicesTests(s)
      // MARK: A Dock click keeps the window that was in front (UIDockReopenTests.swift)
      addDockReopenTests(s)
      // MARK: A page draws when its window comes on screen, covered or with Dew in the background (UIWindowShownTests.swift)
      addWindowShownTests(s)
      // MARK: "Dew is here" in Mission Control, forced on (UIMissionControlOverlayTests.swift)
      addMissionControlOverlayTests(s)
      // MARK: A closed window's pages are freed, with their processes (UIClosedWindowMemoryTests.swift)
      addClosedWindowMemoryTests(s)
      // MARK: Memory pressure frees hidden pages, iframe-heavy ones first (UIMemoryPressureTests.swift)
      addMemoryPressureTests(s)
      // MARK: "Keep loaded"'s warning, its buttons one row at one width (UIKeepLoadedTests.swift)
      addKeepLoadedTests(s)
      // MARK: "Unload after" frees a page its wait after you left it, on the real engine (UIUnloadAfterTests.swift)
      addUnloadAfterTests(s)
      // MARK: Marking a page as done shows the next one loaded (UIPageAfterClosingTests.swift)
      addPageAfterClosingTests(s)
      // MARK: A freed page's row grays without its fade's frames while Dew is unseen and not in front (UIUnseenRowFadeTests.swift)
      addUnseenRowFadeTests(s)
      // MARK: A page's dialog and a crashed page's reload (UIStabilityTests.swift)
      addStabilityTests(s)
      addPageTroubleTests(s)
      // MARK: Page switch, tile click and resize lag (UILagTests.swift)
      addLagTests(s)
    }
  }

  // MARK: Relaunch persistence (two launches on one profile: scripts/run-e2e.sh relaunch)

  private func persistWrite() -> E2ESuite {
    E2ESuite("persist-write", explicitOnly: true) { s in
      s.summary = "Relaunch phase 1: build a tree (workspaces, sub-pages, side page, drag, close), record it, quit."
      // First: the tree recorded next includes its workspace (not the page it pins as a favorite).
      addFaviconPersistWriteTest(s)
      // Also before the tree: it includes the saved profile's workspace (UIProfilePersistTests.swift).
      addProfilePersistWriteTest(s)
      // A command's drawn icon in the top bar (UIDrawnSymbolsTests.swift).
      addDrawnSymbolPersistWriteTest(s)
      // Before the tree is recorded too: it includes the incognito workspace.
      s.test("shell: an incognito workspace with two pages, kept through the relaunch", requires: [.shellDriver, .foreground, .fixtures]) { ctx in
        let (d, _) = try await ctx.shell()
        let app = try ctx.unwrap((d as? E2EShellAdapter)?.app, "app")
        let from = try ctx.unwrap(app.currentWorkspace, "current workspace")
        let ws = app.actions.createPrivateWorkspace()
        let token = UUID().uuidString.prefix(8).lowercased()
        let urls = [try ctx.fixture("/nav/a.html", ["incognito": "\(token)-1"]), try ctx.fixture("/nav/b.html", ["incognito": "\(token)-2"])]
        var tabs: [BrowserTab] = []
        for url in urls {
          let tab = try ctx.unwrap(app.actions.createTab(in: ws, url: url, switchToTab: true), "incognito page")
          app.runtime.ensureBrowser(for: tab)
          tabs.append(tab)
        }
        try await ctx.waitUntil("its pages loaded", timeout: 15) { tabs.allSatisfy { $0.liveState.loadState == .loaded(nil) } }
        await ctx.sleep(0.5)
        for url in urls {
          let item = try await app.history.item(for: url)
          ctx.expect(item == nil, "not in history", url.query)
        }
        app.actions.goToWorkspace(from)
        try ctx.persistExpected(["incognitoWorkspace": ws.id.uuidString, "incognitoTitle": ws.title ?? "",
                                 "incognitoPages": tabs.map(\.id.uuidString).joined(separator: ","),
                                 "incognitoURLs": urls.map(\.absoluteString).joined(separator: " ")])
        ctx.log("incognito workspace at \(app.library.workspaces.firstIndex(of: ws) ?? -1) in the rail, \(tabs.count) pages")
      }
      // Dew Agent's: a run going when Dew quits, a report on a side page (Private/).
      s.addTests(at: "beforeTree")
      s.test("shell: build and record the tree, then quit through applicationWillTerminate", requires: [.shellDriver, .foreground, .fixtures]) { ctx in
        let (d, w) = try await ctx.shell()
        _ = try await ctx.workspace(d, "Persist B", tree: [("b1", []), ("b2", ["b2a"])], keep: true)
        let a = try await ctx.workspace(d, "Persist A", tree: [("a1", ["a1x", "a1y"]), ("a2", []), ("a3", []), ("a4", [])], keep: true)
        let first = a.order[0]
        let r = try await ctx.drag(d, w, a["a3"], onto: first, above: true, indent: false)     // a3 to the top
        await ctx.afterDrop(d, r, "persist drag")
        try await ctx.clickRow(d, w, a["a4"])
        await E2EInput.press("w", modifiers: .command, in: w)                                  // close a4
        try await ctx.waitUntil("a4 closed", timeout: 3) { ctx.tab(d, a["a4"]) == nil }
        if let adapter = d as? E2EShellAdapter, let app = adapter.app, let side = adapter.tab(a["a2"]) {
          app.actions.toggleTabInSideView(side)                                               // a2 → side page
        }
        // With the sidebar new accounts have, Main's rows move down about 30 pt within a moment of a2 going to the Side:
        // a1x is clicked once its row stays put, or the press lands on the row that moved there.
        var at = d.e2eSidebarRowFrame(tabID: a["a1x"]), since = Date()
        _ = await ctx.poll(timeout: 3, interval: 0.05) {
          let now = d.e2eSidebarRowFrame(tabID: a["a1x"])
          if now != at { at = now; since = Date() }
          return Date().timeIntervalSince(since) >= 0.4
        }
        try await ctx.clickRow(d, w, a["a1x"])
        try await ctx.waitUntil("a1x active", timeout: 3) { d.e2eActiveTabID() == a["a1x"] }
        let wsA = a.ws
        let live = d.e2eWorkspaces()
        ctx.checkTree(d, "before quit")
        await ctx.checkPersisted(d, "before quit")
        try ctx.persistExpected(["workspaces": String(decoding: try JSONEncoder().encode(live), as: UTF8.self),
                                 "currentWorkspace": d.e2eCurrentWorkspaceID() ?? "", "workspaceA": wsA])
        ctx.log("recorded \(live.count) workspaces, \(live.reduce(0) { $0 + $1.tabs.count }) tabs; the runner quits via applicationWillTerminate")
      }
      // A second window open at quit (UIWindowsTests.swift); before the burst, which records the tree last.
      addWindowsPersistWriteTest(s)
      s.test("shell: quit right after a large change (write-behind still in flight)", requires: [.shellDriver, .foreground, .fixtures]) { ctx in
        let (d, _) = try await ctx.shell()
        let ws = await d.e2eCreateWorkspace(title: "Persist Burst")
        let urls = try (0..<1000).map { try ctx.fixture("/tab", ["n": "\($0)"]) }
        let ids = await d.e2eCreateTabs(urls: urls, parents: Array(repeating: nil, count: urls.count), workspaceID: ws)
        ctx.expectEqual(ids.count, 1000, "1000 tabs created")
        await ctx.sleep(0.17)                     // autosave (150 ms coalescing) hands a large batch to the writer actor
        await d.e2eCloseTab(id: ids[500])         // one more change, then quit immediately
        let live = d.e2eWorkspaces()
        try ctx.persistExpected(["workspaces": String(decoding: try JSONEncoder().encode(live), as: UTF8.self),
                                 "currentWorkspace": d.e2eCurrentWorkspaceID() ?? ""])
        ctx.log("recorded burst: quitting now without waiting for the writer (like ⌘Q right after a bulk change)")
      }
      s.test("engine: cookie + localStorage written", requires: [.realEngine, .fixtures, .foreground]) { ctx in
        let token = UUID().uuidString.prefix(8).lowercased()
        let br = try await ctx.openBrowser(try ctx.fixture("/nav/persist.html", ["mode": "write", "key": "e2e", "value": String(token)]))
        try await ctx.waitForJS(br.handle, "window.__result.localStorage === '\(token)' && window.__result.cookie === '\(token)'", timeout: 5)
        try ctx.persistExpected(["engineToken": String(token)])
      }
      s.test("engine: a page's renderer crashes on purpose (counted for the next launch's crash summary)", requires: [.realEngine]) { ctx in
        let app = try ctx.unwrap((NSApp.delegate as? AppDelegate)?.appState, "app state")
        // A page already loaded: crashing it changes nothing that's saved (it reloads at its address).
        let tab = try ctx.unwrap(app.library.allTabs.first { app.runtime.browser(for: $0) != nil && !app.runtime.isPrivate($0) }, "a loaded page")
        let handle = try ctx.unwrap(app.runtime.browser(for: tab), "its browser")
        let before = CrashReports.lastRun(in: app.defaults)?.pageCrashes ?? 0
        let crashStart = Date().addingTimeInterval(-1)
        // Intended: its report (written up to ~20 s later) isn't a finding. Nothing is deleted.
        ctx.onCleanup { ctx.runner.acknowledgeRendererCrashes(from: crashStart, to: Date().addingTimeInterval(25)) }
        Task { @MainActor in _ = await DewEngineBootstrap.devTools(handle, method: "Page.crash", params: nil) }
        try await ctx.waitUntil("the crash is counted for this run", timeout: 10) {
          (CrashReports.lastRun(in: app.defaults)?.pageCrashes ?? 0) == before + 1
        }
        try ctx.persistExpected(["pageCrashes": String(before + 1)])
      }
    }
  }

  private func persistVerify() -> E2ESuite {
    E2ESuite("persist-verify", explicitOnly: true) { s in
      s.summary = "Relaunch phase 2: the restored tree is identical."
      // First: nothing has loaded the pages whose icons it checks.
      addFaviconPersistVerifyTest(s)
      addProfilePersistVerifyTest(s)
      addDrawnSymbolPersistVerifyTest(s)
      // Dew Agent's report back after the relaunch (Private/).
      s.addTests(at: "beforeTree")
      s.test("shell: identical tree after relaunch (ids, order, hierarchy, areas, active pages, current workspace)", requires: [.shellDriver, .foreground]) { ctx in
        let (d, w) = try await ctx.shell()
        let exp = ctx.persistedExpected()
        let json = try ctx.unwrap(exp["workspaces"], "phase-1 record (did persist-write run on this profile?)")
        let expected = try JSONDecoder().decode([E2EWorkspaceSnapshot].self, from: Data(json.utf8))
        let live = d.e2eWorkspaces()
        let problems = E2ETabInvariants.persisted(live: expected, disk: live)
        ctx.expect(problems.isEmpty, "restored tree equals the recorded tree", problems.prefix(6).map(\.description).joined(separator: "; "))
        ctx.expectEqual(d.e2eCurrentWorkspaceID(), exp["currentWorkspace"], "current workspace restored")
        ctx.expectEqual(live.count, expected.count, "workspace count")
        ctx.expectEqual(live.reduce(0) { $0 + $1.tabs.count }, expected.reduce(0) { $0 + $1.tabs.count }, "tab count")
        ctx.checkTree(d, "after relaunch")
        ctx.capture(w, "after-relaunch")
      }
      s.test("shell: the incognito workspace is back in place with its pages, still out of history and normal Lazy Search",
             requires: [.shellDriver, .foreground]) { ctx in
        let (d, w) = try await ctx.shell()
        let app = try ctx.unwrap((d as? E2EShellAdapter)?.app, "app")
        let exp = ctx.persistedExpected()
        let id = try ctx.unwrap(exp["incognitoWorkspace"].flatMap(UUID.init(uuidString:)), "phase-1 record (did persist-write run on this profile?)")
        let ws = try ctx.unwrap(app.library.workspace(withID: id), "the incognito workspace came back")
        ctx.expect(ws.isPrivate, "still incognito")
        ctx.expectEqual(ws.title ?? "", exp["incognitoTitle"] ?? "-", "with its name")
        let tree = try JSONDecoder().decode([E2EWorkspaceSnapshot].self, from: Data(try ctx.unwrap(exp["workspaces"], "recorded tree").utf8))
        let recorded = tree.sorted { $0.index < $1.index }.map(\.id)
        ctx.expectEqual(app.library.workspaces.map(\.id.uuidString).filter(recorded.contains), recorded, "in the same place in the rail")
        ctx.expectEqual(ws.tabs.map(\.id.uuidString).joined(separator: ","), exp["incognitoPages"] ?? "-", "its pages, in order")
        let urls = (exp["incognitoURLs"] ?? "").split(separator: " ").compactMap { URL(string: String($0)) }
        ctx.expectEqual(ws.tabs.compactMap(\.url), urls, "at their addresses")
        ctx.expect(ws.tabs.allSatisfy { $0.isPrivatePage && $0.faviconURL == nil && $0.lastAccessed == nil && !$0.pinned },
                   "with nothing else kept")
        for url in urls {
          let item = try await app.history.item(for: url)
          ctx.expect(item == nil, "not in history", url.query)
        }
        // Lazy Search from a normal workspace lists none of it.
        if app.currentWorkspace?.isPrivate == true, let normal = app.library.workspaces.first(where: { !$0.isPrivate && !$0.isSpecial }) {
          app.actions.goToWorkspace(normal)
        }
        let env = try ctx.unwrap(app.commandSystem?.env, "command environment")
        let pageIDs = Set(ws.tabs.map(\.id))
        let snapshot = LazySearchSnapshot.capture(env)
        ctx.expect(!snapshot.tabs.contains { pageIDs.contains($0.id) }, "no incognito page in a normal workspace's Lazy Search")
        ctx.expect(!snapshot.workspaces.contains { $0.id == id }, "nor the incognito workspace")
        ctx.expect(!snapshot.history.contains { urls.contains($0.url) }, "nor its addresses as history")
        // Its page loads off the record when shown.
        app.actions.goToWorkspace(ws)
        let first = try ctx.unwrap(ws.tabs.first, "a page")
        app.actions.goToTab(first)
        try await ctx.waitUntil("its page loads again", timeout: 15) { first.liveState.loadState == .loaded(nil) }
        ctx.expect(app.runtime.browser(for: first)?.profile.isIncognito == true, "off the record")
        await ctx.sleep(0.5)
        let item = try await app.history.item(for: try ctx.unwrap(first.url, "url"))
        ctx.expect(item == nil, "loading it adds no history")
        ctx.capture(w, "incognito-after-relaunch")
      }
      s.test("engine: cookie + localStorage survived relaunch", requires: [.realEngine, .fixtures, .foreground]) { ctx in
        let token = try ctx.unwrap(ctx.persistedExpected()["engineToken"], "phase-1 token (did persist-write run?)")
        let br = try await ctx.openBrowser(try ctx.fixture("/nav/persist.html", ["key": "e2e"]))
        let r = try await ctx.pageResult(br.handle)
        ctx.expectEqual(r["localStorage"].string, token, "localStorage persisted")
        ctx.expectEqual(r["cookie"].string, token, "cookie persisted")
      }
      s.test("relaunch: the previous run's crash summary has the page crash it counted, and Dew itself didn't crash",
             timeout: AppDelegate.previousRunCrashLookDelay + 55, requires: [.realEngine]) { ctx in
        let expected = try ctx.unwrap(ctx.persistedExpected()["pageCrashes"].flatMap { Int($0) }, "phase-1 crash (did persist-write run?)")
        let app = try ctx.unwrap((NSApp.delegate as? AppDelegate)?.appState, "app state")
        // The app looks `previousRunCrashLookDelay` after its first frame (for Dew's own crash report), then scans.
        try await ctx.waitUntil("the previous run's summary", timeout: AppDelegate.previousRunCrashLookDelay + 25, poll: 1) {
          CrashReports.previousRunSummary(in: app.defaults) != nil
        }
        let summary = try ctx.unwrap(CrashReports.previousRunSummary(in: app.defaults), "summary")
        ctx.log("previous run: page crashes \(summary.pageCrashes), Dew crashed \(summary.appCrashed)")
        ctx.expectEqual(summary.pageCrashes, expected, "the page crash counted by that run")
        ctx.expect(!summary.appCrashed, "the app itself didn't crash")
        ctx.expectEqual(CrashReports.lastRun(in: app.defaults)?.pid, ProcessInfo.processInfo.processIdentifier, "this launch is on record now")
      }
      // After the tree's checks: Dew Agent's run cut off by the quit (Private/).
      s.addTests(at: "afterTree")
      // Last: it closes the restored second window.
      addWindowsPersistVerifyTest(s)
    }
  }
}

// MARK: - UI helpers

struct SeededRandom {
  var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state = state &* 6364136223846793005 &+ 1442695040888963407
    return state >> 33
  }
}

struct E2ETree {
  var ws: String
  var byName: [String: String]
  /// Tab ids in model order right after creation.
  var order: [String]
  subscript(name: String) -> String { byName[name] ?? "missing:\(name)" }
}

struct E2EDragResult {
  var before: [E2EWorkspaceSnapshot]
  var started: Bool
  var projectionMatched: Bool
  var projection: E2EDragProjection?
}

extension E2EContext {
  /// Shell driver + main window, brought to the foreground (ENV-BLOCKED if activation is refused).
  func shell() async throws -> (any E2EShellDriving, NSWindow) {
    guard let d = E2EDrivers.shell else { try skip("E2EShellDriving not registered") }
    await d.e2eWaitUntilReady()
    let w = try unwrap(d.e2eMainWindow, "main window")
    try await env.ensureForeground(w)
    guardWindow = w
    return (d, w)
  }

  /// The tab's browser once the shell created it lazily (on display) and, by default, its fixture page is ready.
  func readyBrowser(_ d: any E2EShellDriving, _ w: NSWindow, _ id: String, fixtureReady: Bool = true, timeout: TimeInterval = 20) async throws -> any BrowserHandle {
    try await waitUntil("browser for \(name(d, id)) created and displayed", timeout: timeout) { isDisplayed(d, w, id) && d.e2eBrowser(tabID: id) != nil }
    let b = d.e2eBrowser(tabID: id)!
    try await waitUntil("page of \(name(d, id)) loaded", timeout: timeout) { !b.state.isLoading && b.state.url != nil }
    if fixtureReady, !runner.engineIsMock { try await waitForJS(b, "window.__ready === true", timeout: timeout) }
    return b
  }

  /// Loads fixture `path` into `b` and waits for that document to be ready. The tab's previous fixture page also reports
  /// `window.__ready`, so waiting on it alone can pass before the navigation commits (the next evaluation then lands
  /// mid-navigation: "F is not defined" / "Cannot find default execution context").
  func loadFixture(_ b: any BrowserHandle, _ path: String, ready: String = "window.__ready === true", timeout: TimeInterval = 10) async throws {
    let url = try fixture(path)
    b.load(url)
    try await waitForJS(b, "location.pathname === \(jsString(url.path)) && (\(ready))", timeout: timeout)
  }

  func tab(_ d: any E2EShellDriving, _ id: String) -> E2ETabSnapshot? { d.e2eWorkspaces().flatMap(\.tabs).first { $0.id == id } }
  func order(_ d: any E2EShellDriving, _ ws: String) -> [String] { d.e2eWorkspaces().first { $0.id == ws }?.tabs.map(\.id) ?? [] }
  func children(_ d: any E2EShellDriving, _ ws: String, of parent: String) -> [String] {
    d.e2eWorkspaces().first { $0.id == ws }?.tabs.filter { $0.parentID == parent }.map(\.id) ?? []
  }
  func isDescendant(_ d: any E2EShellDriving, _ id: String, of parent: String) -> Bool { tab(d, id)?.parentID == parent }

  /// Short label for a tab (the `n=` of its fixture URL) for logs.
  func name(_ d: any E2EShellDriving, _ id: String) -> String {
    if E2EPrivacy.enabled {   // private runs: a position, never a title / URL / id
      let index = d.e2eWorkspaces().lazy.compactMap { $0.tabs.firstIndex { $0.id == id } }.first
      return index.map { "row #\($0 + 1)" } ?? "row"
    }
    guard let t = tab(d, id) else { return String(id.prefix(6)) }
    return t.url?.query?.replacingOccurrences(of: "n=", with: "") ?? t.title
  }

  func describe(_ d: any E2EShellDriving, _ ws: String) -> String {
    (d.e2eWorkspaces().first { $0.id == ws }?.tabs ?? []).map { t in
      (t.parentID == nil ? "" : "↳") + (t.url?.query?.replacingOccurrences(of: "n=", with: "") ?? t.title) + (t.area == .main ? "" : "[\(t.area.rawValue)]")
    }.joined(separator: " ")
  }

  /// The tab's page view is on screen in `w` (displayed pane).
  /// Takes the page in `w` to HTML fullscreen (a real click on the fixture's button; the mock flips its state) and
  /// returns its video window once that has finished entering full screen (keys sent during the animation are dropped).
  func enterHTMLFullscreen(_ d: any E2EShellDriving, _ w: NSWindow, _ id: String, _ b: any BrowserHandle) async throws -> NSWindow {
    if let mock = b as? MockBrowserHandle {
      mock.simulateHTMLFullscreen(true)
    } else {
      try await loadFixture(b, "/media/fullscreen.html", ready: "window.__ready === true || !!document.querySelector('#enter')")
      await E2EInput.click(at: try await windowPoint(for: "#enter", handle: b), in: w)
    }
    try await waitUntil("page reports fullscreen", timeout: 5) { b.state.isFullscreen }
    try await waitUntil("page in its video window", timeout: 5) {
      d.e2eHTMLFullscreenWindow(tabID: id).map { b.view.window === $0 } ?? false
    }
    let fw = try unwrap(d.e2eHTMLFullscreenWindow(tabID: id), "video window")
    var entered = false
    let observer = NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: fw, queue: .main) { _ in
      MainActor.assumeIsolated { entered = true }
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    try await waitUntil("video window finished entering full screen", timeout: 5) { entered }
    await sleep(0.3)
    return fw
  }

  /// For a test that brings a window forward from a full-screen Space and needs macOS to go to that window's Space:
  /// with Desktop & Dock's "When switching to an application, switch to a Space with open windows for the application"
  /// off (`com.apple.dock workspaces-auto-swoosh`), macOS makes the window key and stays where it is (a test Mac had it
  /// off from 2026-11-13 to 11-16, and both html fullscreen Space tests timed out there).
  func requireSpaceSwitching() throws {
    if CFPreferencesCopyAppValue("workspaces-auto-swoosh" as CFString, "com.apple.dock" as CFString) as? Bool == false {
      try envBlocked("Desktop & Dock: \"switch to a Space with open windows for the application\" is off (com.apple.dock workspaces-auto-swoosh): macOS doesn't go to a window brought forward from a full-screen Space")
    }
  }

  func isDisplayed(_ d: any E2EShellDriving, _ w: NSWindow, _ id: String) -> Bool {
    guard d.e2eActiveTabID() == id, let b = d.e2eBrowser(tabID: id) else { return false }
    return b.view.window === w && !b.view.isHiddenOrHasHiddenAncestor
  }

  /// Fresh workspace with a tree given as [(name, [child names])] created through the normal use cases. Tab URLs are
  /// fixture pages (`/tab?n=<name>`) unless `urls` is given. `order` is the resulting MODEL order (creation rules
  /// decide positions, e.g. top-level tabs go first when the workspace has no active tab).
  /// The workspace goes when the test ends, after all of the test's `onCleanup` bodies (`onLateCleanup`): left behind,
  /// one per test, a spec of a few suites filled the workspace column until the "+" scrolled out of it (the guides' New
  /// workspace step then had nothing to point at). It stays when `keep` is set (a relaunch's first launch records it for
  /// the next one) and when the test asked for the real quit (`E2ERunner.requestRealQuit`): the quit starts once the
  /// test's cleanups are done, and the quit suites check what the app does with these pages live and shown as it quits.
  func workspace(_ d: any E2EShellDriving, _ title: String, tree: [(String, [String])], urls: [URL]? = nil,
                 keep: Bool = false) async throws -> E2ETree {
    let ws = await d.e2eCreateWorkspace(title: "E2E \(title) \(Int.random(in: 100...999))")
    if !keep {
      onLateCleanup { [runner] in
        guard !runner.realQuitRequested else { return }
        await d.e2eDeleteWorkspace(id: ws)
      }
    }
    await d.e2eSelectWorkspace(id: ws)
    try await waitUntil("workspace \(title) current", timeout: 3) { d.e2eCurrentWorkspaceID() == ws }
    var list: [URL] = [], parents: [Int?] = [], names: [String] = []
    for (name, kids) in tree {
      list.append(try urls?[safeIndex: list.count] ?? fixture("/tab", ["n": name])); parents.append(nil); names.append(name)
      let pi = list.count - 1
      for k in kids { list.append(try urls?[safeIndex: list.count] ?? fixture("/tab", ["n": k])); parents.append(pi); names.append(k) }
    }
    let ids = await d.e2eCreateTabs(urls: list, parents: parents, workspaceID: ws)
    try require(ids.count == list.count, "created \(list.count) tabs", "\(ids.count)")
    // Fresh workspaces may carry a seed page; only our tabs matter for order assertions.
    let ours = Set(ids)
    for extra in order(d, ws) where !ours.contains(extra) { await d.e2eCloseTab(id: extra) }
    // The rows on screen laid out: every row has a frame, or (a shorter window, a 1280x800 screen: rows below the sidebar's
    // fold get none) the rows from the top have frames down to the first without one, and that stays so for two looks
    // in a row (the list has finished laying out what's on screen).
    var lastLaidOut = -1
    try await waitUntil("rows laid out", timeout: 3, poll: 0.1) {
      if ids.count > 12 { return true }
      let framed = ids.map { d.e2eSidebarRowFrame(tabID: $0) != nil }
      if framed.allSatisfy({ $0 }) { return true }
      let top = framed.prefix(while: { $0 }).count
      let stable = top > 0 && top == framed.filter({ $0 }).count && top == lastLaidOut
      lastLaidOut = top
      return stable
    }
    let tree = E2ETree(ws: ws, byName: Dictionary(uniqueKeysWithValues: zip(names, ids)), order: order(d, ws))
    log("workspace \(title): \(describe(d, ws))")
    return tree
  }

  func rowFrame(_ d: any E2EShellDriving, _ id: String) async -> NSRect? {
    if let f = d.e2eSidebarRowFrame(tabID: id) { return f }
    await d.e2eRevealTab(id: id)
    return d.e2eSidebarRowFrame(tabID: id)
  }

  /// Like a user, scrolls the workspace column with the wheel until `frame` (a tile or the "+" button as laid out,
  /// window coordinates) is inside the column's visible part. With 20+ workspaces (real profiles) a new workspace's tile
  /// or the "+" is laid out below the window (drops at y = −38 … −1226 missed every target). Returns the frame then (nil
  /// if it couldn't be brought into view) and the wheel steps it took.
  @discardableResult
  func revealInWorkspaceColumn(_ d: any E2EShellDriving, _ w: NSWindow, _ frame: @MainActor () -> NSRect?) async -> (frame: NSRect?, steps: Int) {
    guard let adapter = d as? E2EShellAdapter else { return (frame(), 0) }
    var steps = 0
    for _ in 0..<20 {
      guard let target = frame() else { return (nil, steps) }
      guard let viewport = adapter.e2eWorkspaceListViewport() else { return (target, steps) }
      if viewport.insetBy(dx: 0, dy: -1).contains(target) { return (target, steps) }
      // Window coordinates: a target below the viewport has a smaller y. Negative wheel deltas scroll further down.
      let dy = target.minY < viewport.minY ? -(viewport.minY - target.minY + 12) : (target.maxY - viewport.maxY + 12)
      E2EInput.scroll(dy: dy, at: NSPoint(x: viewport.midX, y: viewport.midY), in: w)
      steps += 1
      await sleep(0.12)
    }
    guard let target = frame(), let viewport = adapter.e2eWorkspaceListViewport(), viewport.insetBy(dx: 0, dy: -1).contains(target) else {
      return (nil, steps)
    }
    return (target, steps)
  }

  /// A control tagged `.e2eFrame(id)`, once on screen and — inside a scroll view — scrolled fully into sight with the
  /// wheel like a user (e.g. Preferences › Advanced rows below the fold). Returns its visible frame.
  ///
  /// `scrollingIn`: the tag of a lazy list's scroll view (`LazyVStack` creates rows only near its visible part, so a
  /// row far below the fold has no view yet): the list is scrolled down until the control exists.
  func visibleControl(_ id: String, in w: NSWindow, _ what: String, scrollingIn scrollID: String? = nil,
                      timeout: TimeInterval = 3) async throws -> NSRect {
    if let scrollID {
      try await waitUntil("\(what)'s list on screen", timeout: timeout) { E2EViewFrames.frame(scrollID, in: w) != nil }
      for step in 0..<30 where E2EViewFrames.frame(id, in: w) == nil {
        guard let list = E2EViewFrames.frame(scrollID, in: w) else { break }
        // Down first; a row that isn't below (already scrolled past) is found on the way back up.
        E2EInput.scroll(dy: (step < 12 ? -1 : 1) * list.height * 0.6, at: NSPoint(x: list.midX, y: list.midY), in: w)
        await sleep(0.15)
      }
    }
    try await waitUntil("\(what) on screen", timeout: timeout) { E2EViewFrames.frame(id, in: w) != nil }
    for _ in 0..<15 {
      guard let full = E2EViewFrames.frame(id, in: w) else { break }
      if let visible = E2EViewFrames.visibleFrame(id, in: w), visible.height >= full.height - 1 {
        // Where it stays: a control still moving (rows above it coming in, a card sliding in as a sheet goes) is clicked
        // beside it at its first frame. Two reads 50 ms apart agree, within 1 s.
        var last = visible
        for _ in 0..<20 {
          await sleep(0.05)
          guard let now = E2EViewFrames.visibleFrame(id, in: w) else { break }
          if now == last { return now }
          last = now
        }
        if let now = E2EViewFrames.visibleFrame(id, in: w), now.height >= full.height - 1 { return now }
        continue
      }
      guard let viewport = E2EViewFrames.scrollViewport(id, in: w) else { break }
      // Window coordinates: below the viewport = smaller y; negative wheel deltas scroll further down.
      let dy = full.minY < viewport.minY ? -(viewport.minY - full.minY + 12) : (full.maxY - viewport.maxY + 12)
      E2EInput.scroll(dy: dy, at: NSPoint(x: viewport.midX, y: viewport.midY), in: w)
      await sleep(0.15)
    }
    return try unwrap(E2EViewFrames.visibleFrame(id, in: w), "\(what) in sight")
  }

  /// A workspace's tile, scrolled into view first (`revealInWorkspaceColumn`).
  func visibleWorkspaceTile(_ d: any E2EShellDriving, _ w: NSWindow, _ workspaceID: String) async throws -> NSRect {
    let (tile, steps) = await revealInWorkspaceColumn(d, w) { d.e2eWorkspaceTileFrame(workspaceID: workspaceID) }
    if steps > 0 { log("scrolled the workspace column \(steps)× to show the tile") }
    return try unwrap(tile, "workspace tile in the column's visible part")
  }

  func clickRow(_ d: any E2EShellDriving, _ w: NSWindow, _ id: String) async throws {
    try await env.ensureForeground(w)
    let f = try unwrap(await rowFrame(d, id), "row frame for \(name(d, id))")
    await E2EInput.click(at: NSPoint(x: f.minX + min(70, f.width / 3), y: f.midY), in: w)
  }

  /// Clicks one of the links the MockBrowserEngine draws (0 same tab, 1 target=_blank, 2 popup with features).
  func clickMockLink(_ d: any E2EShellDriving, _ w: NSWindow, tabID: String, index: Int, modifiers: NSEvent.ModifierFlags = []) async throws {
    let page = try unwrap(d.e2ePageView(tabID: tabID), "page view")
    let rect = NSRect(x: 40 + CGFloat(index) * 200, y: 190, width: 180, height: 24)   // MockPageView.linkRect (flipped)
    let yInView = page.isFlipped ? rect.midY : page.bounds.height - rect.midY
    let p = page.convert(NSPoint(x: rect.minX + 30, y: yInView), to: nil)
    await E2EInput.click(at: p, in: w, modifiers: modifiers)
  }

  /// Mouse-down on row `id` at `press` (inside `src`, its frame as read), to start a drag. The row's frame is read again
  /// right before the mouse-down, with no await between them (`E2EDragGesture.begin(onlyIf:)`): a list that scrolled
  /// after the first read (the slide back to the active page's row, `TabListTable.trackActiveTab`) moved the row from
  /// under the pointer, and the press then hit another row or none and started no drag. That fails here,
  /// saying where the row went. `pressed` gets the view AppKit gives the mouse-down, read at the press.
  func pressRow(_ d: any E2EShellDriving, _ w: NSWindow, _ id: String, at press: NSPoint, readAt src: NSRect,
                pressed: ((String) -> Void)? = nil) async throws -> E2EDragGesture {
    var now: NSRect?
    let g = await E2EDragGesture.begin(at: press, in: w, onlyIf: {
      now = d.e2eSidebarRowFrame(tabID: id)
      guard let now, abs(now.minY - src.minY) < 0.5, abs(now.minX - src.minX) < 0.5, now.contains(press) else { return false }
      pressed?(w.contentView?.superview?.hitTest(press).map { String(describing: type(of: $0)) } ?? "nothing")
      return true
    })
    guard let g else {
      let scroll = d.e2eSidebarScrollView()?.contentView.bounds.origin
      try fail("row \(name(d, id)) moved before the press: read at \(src), at the press \(now.map { "\($0)" } ?? "out of view") "
               + "(the list scrolled; its offset now \(scroll.map { "\($0)" } ?? "nil")); no press made")
    }
    return g
  }

  /// Real posted-event drag of row `id` onto row `target`: upper/lower quarter → above/below; x at 25 % / 75 % of the
  /// row → top level / sub-page (`indent: nil` leaves x at `indentX`). Adjusts like a user until
  /// the projection shows the intended slot (rows move as the placeholder moves), then releases.
  @discardableResult
  func drag(_ d: any E2EShellDriving, _ w: NSWindow, _ id: String, onto target: String, above: Bool, indent: Bool?,
            indentX: CGFloat? = nil, duration: TimeInterval = 0.5, quiet: Bool = false) async throws -> E2EDragResult {
    try await env.ensureForeground(w)
    let before = d.e2eWorkspaces()
    let src = try unwrap(await rowFrame(d, id), "source row frame")
    let press = NSPoint(x: src.minX + src.width * 0.3, y: src.midY)
    // What the press lands on (the view AppKit gives the mouse-down), said only when the drag doesn't start.
    var pressedView = "nothing"
    let g = try await pressRow(d, w, id, at: press, readAt: src) { pressedView = $0 }
    let dstGuess = d.e2eSidebarRowFrame(tabID: target) ?? src
    await g.move(to: NSPoint(x: g.position.x + 12, y: g.position.y + (dstGuess.midY > src.midY ? 14 : -14)), duration: 0.06)
    let started = await poll(timeout: 1.0, interval: 0.01) { d.e2eDragProjection() != nil }
    if !started {
      await g.release()
      log("drag not started: the press at \(press) hit \(pressedView); the row now at \(String(describing: d.e2eSidebarRowFrame(tabID: id))) "
          + "(was \(src)); key=\(w.isKeyWindow) active=\(NSApp.isActive)")
      try fail("posted mouse drag of row \(name(d, id)) did not start a sidebar drag")
    }
    var matched = false
    for attempt in 0..<5 {
      guard let dst = d.e2eSidebarRowFrame(tabID: target) else {
        if !quiet { log("target row not visible (attempt \(attempt))") }
        break
      }
      let y = above ? dst.maxY - dst.height * 0.25 : dst.minY + dst.height * 0.25
      let fx = indentX ?? ((indent ?? false) ? 0.75 : 0.25)
      await g.move(to: NSPoint(x: dst.minX + dst.width * fx, y: y), duration: attempt == 0 ? duration : 0.08)
      await g.hover(0.05)
      if let p = d.e2eDragProjection(), p.anchorTabID == target, p.above == above, indent == nil || p.indent == indent {
        matched = true
        break
      }
    }
    let projection = d.e2eDragProjection()
    await g.release()
    _ = await poll(timeout: 1.5, interval: 0.01) { d.e2eDragProjection() == nil }
    await E2EInput.settle(0.05)
    if !quiet { log("drag \(name(d, id)) → \(above ? "above" : "below") \(name(d, target)) indent=\(indent.map { "\($0)" } ?? "x") matched=\(matched)") }
    return E2EDragResult(before: before, started: started, projectionMatched: matched, projection: projection)
  }

  /// Drag of row `id` to an arbitrary window point (workspace tile, "+", …), asserting the hovered target kind.
  @discardableResult
  func drag(_ d: any E2EShellDriving, _ w: NSWindow, _ id: String, toPoint p: NSPoint, expectTarget: String?) async throws -> E2EDragResult {
    try await env.ensureForeground(w)
    let before = d.e2eWorkspaces()
    let src = try unwrap(await rowFrame(d, id), "source row frame")
    let g = try await pressRow(d, w, id, at: NSPoint(x: src.minX + src.width * 0.3, y: src.midY), readAt: src)
    await g.move(to: NSPoint(x: g.position.x + 12, y: g.position.y + 14), duration: 0.06)
    let started = await poll(timeout: 1.0, interval: 0.01) { d.e2eDragProjection() != nil }
    if !started { await g.release(); try fail("posted mouse drag of row \(name(d, id)) did not start a sidebar drag") }
    await g.move(to: p, duration: 0.45)
    await g.hover(0.1)
    let hovered = (d as? E2EShellAdapter)?.dragHoveredTarget()
    if hovered != expectTarget {
      log("drop point \(p) (window coords); projection \(String(describing: d.e2eDragProjection())); tiles \((d as? E2EShellAdapter)?.debugDropFrames() ?? "")")
      capture(w, "drag-to-point-miss")
    }
    if let expectTarget, d is E2EShellAdapter { expectEqual(hovered, expectTarget, "hovering the \(expectTarget) drop target") }
    let projection = d.e2eDragProjection()
    await g.release()
    _ = await poll(timeout: 1.5, interval: 0.01) { d.e2eDragProjection() == nil }
    return E2EDragResult(before: before, started: started, projectionMatched: hovered == expectTarget, projection: projection)
  }

  /// After every drop: projection reached the intended slot, drag ended, no tab lost/duplicated, invariants 1–10
  /// (+ 11 persistence read-back when `persisted`).
  func afterDrop(_ d: any E2EShellDriving, _ r: E2EDragResult, _ what: String, persisted: Bool = false, requireProjectionMatch: Bool = true) async {
    if requireProjectionMatch { expect(r.projectionMatched, "\(what): projection reached the intended slot", "\(String(describing: r.projection))") }
    expect(d.e2eDragProjection() == nil, "\(what): drag ended")
    let problems = E2ETabInvariants.conservation(before: r.before, after: d.e2eWorkspaces())
    expect(problems.isEmpty, "\(what): no tab lost or duplicated", problems.joined(separator: "; "))
    checkTree(d, "after \(what)")
    if persisted { await checkPersisted(d, "after \(what)") }
  }

  /// Invariants 1–10 on the live tree.
  @discardableResult
  func checkTree(_ d: any E2EShellDriving, _ when: String) -> Bool {
    let v = E2ETabInvariants.check(d.e2eWorkspaces(), context: d.e2eTreeContext())
    return expect(v.isEmpty, "invariants hold \(when)", v.prefix(5).map(\.description).joined(separator: "; "))
  }

  /// Invariant 11: after all queued writes finished, the tree read back from disk equals the live tree.
  @discardableResult
  func checkPersisted(_ d: any E2EShellDriving, _ when: String) async -> Bool {
    guard let disk = await d.e2eReloadPersistedWorkspaces() else { log("persistence read-back unavailable"); return true }
    let p = E2ETabInvariants.persisted(live: d.e2eWorkspaces(), disk: disk)
    return expect(p.isEmpty, "invariant 11: persisted tree equals live tree \(when)", p.prefix(5).map(\.description).joined(separator: "; "))
  }

  /// Point for a page element when the browser lives in the app's UI (no E2EBrowser wrapper).
  func windowPoint(for selector: String, handle: any BrowserHandle) async throws -> NSPoint {
    let r = try await js(handle, "(() => { const e = document.querySelector(\(jsString(selector))); if (!e) return null; const r = e.getBoundingClientRect(); return {cx: r.x + r.width / 2, cy: r.y + r.height / 2}; })()")
    guard let cx = r["cx"].double, let cy = r["cy"].double else { try fail("element \(selector) not found") }
    let zoom = pow(1.2, handle.state.zoomLevel)
    let v = handle.view
    return v.convert(NSPoint(x: cx * zoom, y: v.isFlipped ? cy * zoom : v.bounds.height - cy * zoom), to: nil)
  }

  // Relaunch expectations live in the (shared) user-data directory.
  private var expectedURL: URL { runner.options.dataDirectory.appendingPathComponent("e2e-persist-expected.json") }

  func persistExpected(_ values: [String: String]) throws {
    var cur = persistedExpected()
    cur.merge(values) { $1 }
    try JSONSerialization.data(withJSONObject: cur, options: [.prettyPrinted]).write(to: expectedURL)
  }

  func persistedExpected() -> [String: String] {
    guard let d = try? Data(contentsOf: expectedURL), let o = try? JSONSerialization.jsonObject(with: d) as? [String: String] else { return [:] }
    return o
  }
}

extension Array {
  subscript(safeIndex i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// Current mode of the main run loop ("kCFRunLoopDefaultMode", "NSEventTrackingRunLoopMode", …).
func e2eMainRunLoopMode() -> String {
  (CFRunLoopCopyCurrentMode(CFRunLoopGetMain()).map { $0.rawValue as String }) ?? "none"
}

// MARK: - Quit cleanly (real ⌘Q path; scripts/run-e2e.sh times the exit and scans crash reports for this pid)

final class QuitSuites: E2ESuiteProvider {
  override func suites() -> [E2ESuite] {
    [E2ESuite("quit-clean", explicitOnly: true) { s in
      s.summary = "≥5 tabs incl. a popup modal and a mini-window, then quit via the real ⌘Q (double tap) path. The script asserts exit ≤ 10 s and no crash report for the pid."
      s.test("prepare tabs + popup + mini-window, then quit via ⌘Q", requires: [.shellDriver, .foreground, .fixtures]) { ctx in
        try await Self.prepareCleanQuit(ctx)
        ctx.runner.requestRealQuit()
      }
    },
    E2ESuite("quit-private", explicitOnly: true) { s in
      s.summary = "Private pages (one with DevTools in a window of its own, one in a mini-window, one shown) beside ordinary pages, then a plain quit Apple event. Once quit begins, the engine keeps each private page's off-the-record profile as its pages close, and lets them all go just before CefShutdown, once no page is left. The script asserts no private profile is let go while quit closes pages, exit ≤ 10 s, CefShutdown and no crash report for the pid."
      s.test("prepare private pages (DevTools, a mini-window) + pages, then a quit Apple event", requires: [.shellDriver, .fixtures, .realEngine]) { ctx in
        _ = try await Self.preparePrivatePagesForQuit(ctx)
        ctx.runner.requestRealQuit(.appleEvent(reason: nil))
      }
    },
    // Private pages with what else can live in their off-the-record profile at quit, one launch each (`A;;B`).
    E2ESuite("quit-private-restart", explicitOnly: true) { s in
      s.summary = "quit-private's pages, then the quit Restart to update sends: Dew's restart mark, then NSApp.terminate as Sparkle's installer does. The script asserts exit ≤ 10 s and no crash report."
      s.test("prepare private pages + pages, then the update's Restart quit", requires: [.shellDriver, .fixtures, .realEngine]) { ctx in
        _ = try await Self.preparePrivatePagesForQuit(ctx)
        ctx.runner.appDelegate?.appState?.updater?.onRestartToUpdate?()
        ctx.runner.requestRealQuit(.terminate)
      }
    },
    E2ESuite("quit-private-discard", explicitOnly: true) { s in
      s.summary = "quit-private's pages with one private page discarded in place (its page let go, the row kept), then a plain quit Apple event. The script asserts exit ≤ 10 s, CefShutdown and no crash report."
      s.test("prepare private pages, one discarded, then a quit Apple event", requires: [.shellDriver, .fixtures, .realEngine]) { ctx in
        let (app, _, _, tabs) = try await Self.preparePrivatePagesForQuit(ctx)
        ctx.expect(app.runtime.discard(tabs[0]), "the private page with DevTools is discarded")
        await ctx.sleep(1)
        ctx.runner.requestRealQuit(.appleEvent(reason: nil))
      }
    },
    E2ESuite("quit-private-popups", explicitOnly: true) { s in
      s.summary = "quit-private's pages, then a pop-up from a private page and a Peek from a pinned private page left open (each opened by a click the page script makes with a user gesture), then a plain quit Apple event. The script asserts exit ≤ 10 s, CefShutdown and no crash report."
      s.test("prepare private pages with a pop-up and a Peek open, then a quit Apple event", requires: [.shellDriver, .fixtures, .realEngine]) { ctx in
        let (app, d, w, _) = try await Self.preparePrivatePagesForQuit(ctx)
        let privateSpace = try ctx.unwrap(app.currentWorkspace, "the private workspace")
        let opener = try ctx.unwrap(app.actions.createTab(in: privateSpace, url: try ctx.fixture("/popup/opener.html", ["n": "21"]), switchToTab: true), "opener")
        let ob = try await ctx.readyBrowser(d, w, opener.id.uuidString)
        _ = try await ctx.js(ob, "(document.querySelector('#open-manual').click(), true)", userGesture: true)
        try await ctx.waitUntil("the private page's pop-up presented", timeout: 8) { d.e2ePresentedPopupTabID() != nil }
        let links = try ctx.unwrap(app.actions.createTab(in: privateSpace, url: try ctx.fixture("/popup/links.html"), switchToTab: true), "links page")
        links.pinned = true
        links.pinnedURL = links.url
        let lb = try await ctx.readyBrowser(d, w, links.id.uuidString)
        _ = try await ctx.js(lb, "(document.querySelector('#blank').click(), true)", userGesture: true)
        let peeked = await ctx.poll(timeout: 6) {
          guard case .popup(let handle, _)? = app.cards.top else { return false }
          return app.runtime.isPeek(handle)
        }
        ctx.log("Peek from the pinned private page: \(peeked ? "open" : "not shown")")
        ctx.runner.requestRealQuit(.appleEvent(reason: nil))
      }
    },
    E2ESuite("quit-logout", explicitOnly: true) { s in
      s.summary = "Live pages and a mini-window, then the quit macOS sends as the Mac logs out (a quit Apple event with kAEReallyLogOut, from another process). The script asserts the reply has no error (an error shows \"Dew interrupted logout\"), exit ≤ 10 s, a clean CefShutdown and no crash report."
      s.test("prepare pages + mini-window, then quit as the Mac logs out", requires: [.shellDriver, .fixtures]) { ctx in
        let event = { (reason: OSType?) in
          let e = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
                                         targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                         transactionID: AETransactionID(kAnyTransactionID))
          if let reason { e.setAttribute(NSAppleEventDescriptor(typeCode: reason), forKeyword: AEKeyword(kAEQuitReason)) }
          return e
        }
        for reason in [kAELogOut, kAEReallyLogOut, kAERestart, kAEShutDown] {
          ctx.expect(PowerOffQuit.reason(of: event(OSType(reason))) == OSType(reason), "a quit for \(PowerOffQuit.describe(OSType(reason))) is macOS's")
        }
        ctx.expect(PowerOffQuit.reason(of: event(nil)) == nil, "a quit without a reason (⌘Q, the Dock, scripts) isn't")
        try await Self.preparePagesForQuit(ctx, "Log out")
        ctx.runner.requestRealQuit(.appleEvent(reason: OSType(kAEReallyLogOut)))
      }
    },
    E2ESuite("quit-event", explicitOnly: true) { s in
      s.summary = "Live pages and a mini-window, then a plain quit Apple event (as the Dock or a script sends), from another process: AppKit's answer as before (userCanceledErr from the first, canceled request) and the script's exit ≤ 10 s, CefShutdown and crash report checks."
      s.test("prepare pages + mini-window, then a quit Apple event without a reason", requires: [.shellDriver, .fixtures]) { ctx in
        try await Self.preparePagesForQuit(ctx, "Quit event")
        ctx.runner.requestRealQuit(.appleEvent(reason: nil))
      }
    },
    E2ESuite("applescript-dictionary", explicitOnly: true) { s in
      s.summary = "Script Editor's view of Dew's AppleScript dictionary, captured for review (opens Script Editor; needs the screen, so not in background mode)."
      UISuites.addAppleScriptDictionaryCapture(s)
    },
    E2ESuite("quit-close-light", explicitOnly: true) { s in
      s.summary = "Live pages and a mini-window, then the close light of the only browser window: it closes the mini-window too and the app quits. The script asserts exit ≤ 10 s, CefShutdown, no crash report, and nothing of Dew left on screen once the quit starts."
      s.test("prepare pages + mini-window, then the last window's close light", requires: [.shellDriver, .fixtures]) { ctx in
        try await Self.preparePagesForQuit(ctx, "Close light")
        ctx.expect(ctx.runner.appDelegate?.services?.windows.open.filter { !$0.isClosed }.count == 1, "one browser window: its close light is the last one's")
        ctx.runner.requestRealQuit(.closeLight)
      }
    },
    E2ESuite("quit-system-close", explicitOnly: true) { s in
      s.summary = "Live pages and a mini-window, then the only browser window's own close request (performClose: the system's close button shown in full screen, a script's close window): it goes as the close light does, the mini-window closes too and the app quits. The script asserts exit ≤ 10 s, CefShutdown, no crash report, and nothing of Dew left on screen once the quit starts."
      s.test("prepare pages + mini-window, then the last window's system close", requires: [.shellDriver, .fixtures]) { ctx in
        try await Self.preparePagesForQuit(ctx, "System close")
        ctx.expect(ctx.runner.appDelegate?.services?.windows.open.filter { !$0.isClosed }.count == 1, "one browser window: the last one")
        ctx.runner.requestRealQuit(.systemClose)
      }
    },
    E2ESuite("quit-system-close-fullscreen", explicitOnly: true) { s in
      s.summary = "quit-system-close with the last browser window in full screen, where Dew's close light is hidden and the system's close button is the one shown: live pages and a mini-window, then that window's own close request goes as the close light does (the mini-window closes, the app quits). The script asserts exit ≤ 10 s, CefShutdown, no crash report, and nothing of Dew left on screen once the quit starts."
      s.test("prepare pages + mini-window, full screen, then the last window's system close", requires: [.shellDriver, .foreground, .fixtures]) { ctx in
        let (_, w) = try await ctx.shell()
        try await Self.preparePagesForQuit(ctx, "System close full screen")
        ctx.expect(ctx.runner.appDelegate?.services?.windows.open.filter { !$0.isClosed }.count == 1, "one browser window: the last one")
        try await ctx.env.ensureForeground(w)
        if !w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
        try await ctx.waitUntil("the last window is in full screen", timeout: 8) { w.styleMask.contains(.fullScreen) }
        await ctx.sleep(1.5) // Finish entering, so the close comes from full screen and not mid-animation.
        ctx.expect(w.styleMask.contains(.fullScreen), "the close starts in full screen")
        ctx.runner.requestRealQuit(.systemClose)
      }
    },
    E2ESuite("quit-two-windows", explicitOnly: true) { s in
      s.summary = "Two browser windows on two workspaces, the first in front, then the real ⌘Q (double tap). As the quit starts the windows leave the screen one by one: the script asserts the one behind didn't become the active window, so the current workspace the session saves last (the next launch's first window) is the one at the quit, plus the quit-clean checks."
      s.test("two windows on two workspaces, the first in front, then ⌘Q", requires: [.shellDriver, .foreground, .fixtures]) { ctx in
        try await Self.prepareTwoWindowsQuit(ctx)
        ctx.runner.requestRealQuit()
      }
    }] + Self.quitMarksSuites() + Self.quitStressSuites()
  }

  /// quit-clean's state: five pages and an opener, a mini-window with a live page and a popup modal left open.
  private static func prepareCleanQuit(_ ctx: E2EContext) async throws {
    let (d, w) = try await ctx.shell()
    let t = try await ctx.workspace(d, "Quit", tree: [("1", []), ("2", []), ("3", []), ("4", []), ("5", []), ("opener", [])],
                                    urls: try (1...5).map { try ctx.fixture("/tab", ["n": "\($0)"]) }
                                      + [try ctx.fixture(ctx.runner.engineIsMock ? "/tab" : "/popup/opener.html", ["n": "99"])])
    for id in t.order where id != t["opener"] {
      try await ctx.clickRow(d, w, id)
      _ = await ctx.poll(timeout: 5) { ctx.isDisplayed(d, w, id) }
    }
    // Mini-window with a live page.
    await d.e2eOpenMiniWindow(tabID: t["5"])
    try await ctx.waitUntil("mini-window open", timeout: 5) { d.e2eMiniWindow(tabID: t["5"]) != nil }
    if let mini = d.e2eMiniWindow(tabID: t["5"]) { ctx.env.registerOwnWindow(mini) }
    // Popup modal (window.open with features) left open.
    try await ctx.env.ensureForeground(w)
    try await ctx.clickRow(d, w, t["opener"])
    try await ctx.waitUntil("opener displayed", timeout: 5) { ctx.isDisplayed(d, w, t["opener"]) }
    if ctx.runner.engineIsMock {
      try await ctx.clickMockLink(d, w, tabID: t["opener"], index: 2)
    } else {
      let b = try await ctx.readyBrowser(d, w, t["opener"])
      await E2EInput.click(at: try await ctx.windowPoint(for: "#open-manual", handle: b), in: w)
    }
    try await ctx.waitUntil("popup modal presented", timeout: 8) { d.e2ePresentedPopupTabID() != nil }
    let live = d.e2eLiveBrowserCount() ?? -1
    ctx.metric("quit.live_browsers_before_quit", Double(live), unit: "count")
    ctx.log("state before quit: \(ctx.order(d, t.ws).count) tabs, popup open, mini-window open, \(live) live browsers; quitting via ⌘Q ⌘Q")
    if ctx.runner.options.passthroughSwitches.keys.contains("e2e-quit-fullscreen-exit") {
      if !w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
      try await ctx.waitUntil("full-screen entered before quit race", timeout: 8) { w.styleMask.contains(.fullScreen) }
      await ctx.sleep(1.5) // Finish entering; the runner sends Cmd-Q immediately after requesting exit.
      ctx.expect(w.styleMask.contains(.fullScreen), "quit race starts in full-screen")
    }
    if ctx.runner.options.passthroughSwitches.keys.contains("e2e-quit-signed-out") {
      let app = try ctx.unwrap(ctx.runner.appDelegate?.appState, "app for signed-out quit")
      app.backend?.account.logOut()
      app.onboarding = nil
      app.enforcesAccountGate = true
      try await ctx.waitUntil("welcome gate visible before quit", timeout: 5) { app.requiresSignIn }
      _ = try await ctx.visibleControl("signin.google", in: w, "sign-in card's Continue with Google", timeout: 12)
    }
  }

  /// quit-two-windows' state: two browser windows on two workspaces, the first in front and the active one.
  private static func prepareTwoWindowsQuit(_ ctx: E2EContext) async throws {
    let (d, w) = try await ctx.shell()
    let first = try ctx.unwrap((NSApp.delegate as? AppDelegate)?.appState, "app state")
    let windows = try ctx.unwrap(first.services.windows, "windows")
    let a = try await ctx.workspace(d, "Quit A", tree: [("a", [])], urls: [try ctx.fixture("/tab", ["n": "1"])])
    let b = try await ctx.workspace(d, "Quit B", tree: [("b", [])], urls: [try ctx.fixture("/tab", ["n": "2"])])
    let workspaceB = try ctx.unwrap(first.library.workspaces.first { $0.id.uuidString == b.ws }, "workspace B")
    await d.e2eSelectWorkspace(id: b.ws)
    _ = try await ctx.readyBrowser(d, w, b["b"])
    await d.e2eSelectWorkspace(id: a.ws)
    _ = try await ctx.readyBrowser(d, w, a["a"])
    let second = windows.openWindow(showing: workspaceB, frame: NSRect(x: w.frame.minX + 60, y: w.frame.minY + 40, width: 900, height: 640),
                                    makeKey: false)
    let w2 = try ctx.unwrap(second.window, "second window")
    ctx.env.registerOwnWindow(w2)
    try await ctx.waitUntil("B's page shows in the second window", timeout: 10) { d.e2eBrowser(tabID: b["b"])?.view.window === w2 }
    try await ctx.env.ensureForeground(w)
    try await ctx.waitUntil("the first window is key and the active one", timeout: 4) { w.isKeyWindow && windows.active === first }
    ctx.expect(first.library.currentWorkspace?.id.uuidString == a.ws, "the current workspace is A, the first window's")
    let order = NSApp.windows.filter(\.isVisible).map { $0 === w ? "first" : $0 === w2 ? "second" : "other" }
    ctx.log("visible windows in NSApp.windows order before the quit: \(order.joined(separator: ", "))")
  }

  /// The quit timing pass (`scripts/run-e2e.sh quit-marks`, `DEW_QUIT_MARKS=1`): a seed launch makes ten live pages and
  /// quits; six launches after it on the same profile each find the ten pages back (the session the last quit wrote),
  /// show each one so all ten are live, and quit through the real ⌘Q. The script keeps each launch's `dew quit:` lines
  /// (`app-stderr.txt`), times the exit and the helpers' exit from outside, and `Tests/E2E/tools/quit-split.mjs` reads them.
  private static func quitMarksSuites() -> [E2ESuite] {
    var suites = [E2ESuite("quit-marks-seed", explicitOnly: true) { s in
      s.summary = "Quit timing pass, launch 0: ten fixture pages in a workspace of their own, each shown once, then the real ⌘Q (double tap). Its quit isn't counted; the six launches after it restore the pages and quit the same way."
      s.test("ten live pages, then quit via ⌘Q", requires: [.shellDriver, .foreground, .fixtures]) { ctx in
        let (d, w) = try await ctx.shell()
        let t = try await ctx.workspace(d, "Quit marks", tree: (1...10).map { ("\($0)", []) })
        try await Self.showEach(ctx, d, w, t.order)
        try ctx.persistExpected(["quitMarksWorkspace": t.ws, "quitMarksPages": t.order.joined(separator: ",")])
        ctx.metric("quit.pages", Double(t.order.count), unit: "count")
        try await Self.leaveQuitTraces(ctx, d, w, t.order, launch: 0)
        ctx.runner.requestRealQuit()
      }
    }]
    for n in 1...6 {
      suites.append(E2ESuite("quit-marks-\(n)", explicitOnly: true) { s in
        s.summary = "Quit timing pass, launch \(n) of 6: the seed's ten pages are back in their workspace, the current one (what the last quit saved); each is shown, then the real ⌘Q (double tap)."
        s.test("the ten pages are back; each shown, then quit via ⌘Q", requires: [.shellDriver, .foreground, .fixtures]) { ctx in
          let (d, w) = try await ctx.shell()
          let exp = ctx.persistedExpected()
          let ws = try ctx.unwrap(exp["quitMarksWorkspace"], "seed record (did quit-marks-seed run on this profile?)")
          let pages = try ctx.unwrap(exp["quitMarksPages"], "seed pages").split(separator: ",").map(String.init)
          ctx.expectEqual(d.e2eCurrentWorkspaceID(), ws, "the workspace at the last quit is current again")
          // The page that was loading at the last ⌘Q (`leaveQuitTraces`) is back too; it goes, so the ten are as before.
          let loading = try ctx.unwrap(exp["quitMarksLoading"], "the last launch's loading page")
          ctx.expect(ctx.order(d, ws).contains(loading), "the page loading at the last ⌘Q is back")
          await d.e2eCloseTab(id: loading)
          ctx.expectEqual(ctx.order(d, ws), pages, "its ten pages are back, in order")
          try await Self.showEach(ctx, d, w, pages)
          ctx.metric("quit.pages", Double(pages.count), unit: "count")
          try await Self.checkQuitTraces(ctx, d, w, pages)
          try await Self.leaveQuitTraces(ctx, d, w, pages, launch: n)
          ctx.runner.requestRealQuit()
        }
      })
    }
    return suites
  }

  /// Right before the quit: an eleventh page starts a load that streams for two minutes (still loading at ⌘Q); the last
  /// page goes to an address of this launch's own, its load committed and ended but its visit not waited for in history;
  /// it sets a cookie and localStorage to this launch's token and, on `pagehide` (which comes as the quit closes the
  /// page, inside the engine's close), a second token to both. The quit follows at once. The next launch checks all of it
  /// is back (`checkQuitTraces`): whatever the quit's waits are, what a page wrote before and during ⌘Q is kept.
  private static func leaveQuitTraces(_ ctx: E2EContext, _ d: any E2EShellDriving, _ w: NSWindow, _ pages: [String], launch: Int) async throws {
    let ws = try ctx.unwrap(d.e2eCurrentWorkspaceID(), "the current workspace")
    let token = "q\(launch)-\(UUID().uuidString.prefix(8).lowercased())"
    let hideToken = "h\(launch)-\(UUID().uuidString.prefix(8).lowercased())"
    let loading = await d.e2eCreateTab(url: try ctx.fixture("/slow-body", ["ms": "120000", "chunks": "240"]), workspaceID: ws,
                                       parentID: nil, select: true)
    try await ctx.waitUntil("the eleventh page is loading", timeout: 10) {
      d.e2eBrowser(tabID: loading).map { $0.state.isLoading && $0.state.url?.path == "/slow-body" } ?? false
    }
    let last = try ctx.unwrap(pages.last, "a page")
    try await ctx.clickRow(d, w, last)
    let b = try await ctx.readyBrowser(d, w, last)
    b.load(try ctx.fixture("/tab", ["n": "10", "quitmarks": token]))
    try await ctx.waitForJS(b, "location.search.includes(\(ctx.jsString(token))) && window.__ready === true", timeout: 10)
    // Its load ended (TabRuntime records the visit then, in a task of its own); the quit doesn't wait for the visit.
    try await ctx.waitUntil("its load ended", timeout: 5) { !b.state.isLoading && b.state.url?.absoluteString.contains(token) == true }
    let visited = try ctx.unwrap(b.state.url, "the page's address")
    _ = try await ctx.js(b, """
      (document.cookie = 'quitmarks=\(token); max-age=86400; path=/; samesite=lax',
       localStorage.setItem('quitmarks', \(ctx.jsString(token))),
       addEventListener('pagehide', () => {
         document.cookie = 'quithide=\(hideToken); max-age=86400; path=/; samesite=lax';
         localStorage.setItem('quithide', \(ctx.jsString(hideToken)));
       }), true)
      """)
    let leftAt = Date().timeIntervalSince1970
    ctx.expect(d.e2eBrowser(tabID: loading)?.state.isLoading == true, "the eleventh page is still loading as the quit starts")
    try ctx.persistExpected(["quitMarksToken": token, "quitMarksHideToken": hideToken, "quitMarksVisit": visited.absoluteString,
                             "quitMarksLeftAt": "\(leftAt)", "quitMarksLoading": loading])
    ctx.log("launch \(launch): a visit, a cookie and localStorage written, a pagehide handler set, a page loading; quitting at once")
  }

  /// The last launch's `leaveQuitTraces`: the page that was loading is back (then closed, so the ten are as before), the
  /// visit made right before ⌘Q is in history (a visit to its address from before the quit: this launch loads it again),
  /// and the cookie and localStorage tokens, the ones set before ⌘Q and the ones `pagehide` set during it, are this site's.
  private static func checkQuitTraces(_ ctx: E2EContext, _ d: any E2EShellDriving, _ w: NSWindow, _ pages: [String]) async throws {
    let app = try ctx.unwrap((NSApp.delegate as? AppDelegate)?.appState, "app state")
    let exp = ctx.persistedExpected()
    let token = try ctx.unwrap(exp["quitMarksToken"], "the last launch's token")
    let hideToken = try ctx.unwrap(exp["quitMarksHideToken"], "the last launch's pagehide token")
    let visited = try ctx.unwrap(exp["quitMarksVisit"].flatMap(URL.init(string:)), "the last launch's visit")
    let leftAt = try ctx.unwrap(exp["quitMarksLeftAt"].flatMap(Double.init), "when the last launch quit")
    let visits = try await app.history.visits(for: visited)
    ctx.expect(visits.contains { $0.visitedAt.timeIntervalSince1970 <= leftAt }, "the visit made right before the last ⌘Q is in history",
               "\(visits.count) visit(s) to that address")
    let b = try await ctx.readyBrowser(d, w, try ctx.unwrap(pages.last, "a page"))
    let r = try await ctx.js(b, """
      (() => { const c = n => (document.cookie.split('; ').find(x => x.startsWith(n + '=')) || '').slice(n.length + 1) || null;
               return {cookie: c('quitmarks'), local: localStorage.getItem('quitmarks'),
                       hideCookie: c('quithide'), hideLocal: localStorage.getItem('quithide')} })()
      """)
    ctx.expectEqual(r["cookie"].string, token, "the cookie set right before the last ⌘Q is back")
    ctx.expectEqual(r["local"].string, token, "the localStorage set right before the last ⌘Q is back")
    ctx.expectEqual(r["hideCookie"].string, hideToken, "the cookie the page's pagehide set during the last quit is back")
    ctx.expectEqual(r["hideLocal"].string, hideToken, "the localStorage the page's pagehide set during the last quit is back")
  }

  // MARK: quit-stress

  /// Launches in `scripts/run-e2e.sh quit-stress`.
  static let quitStressLaunches = 50

  /// The quit stress (`scripts/run-e2e.sh quit-stress`): launches on a fresh profile each, each quit with the real ⌘Q while
  /// Chromium has under way what the old fixed settle wait could absorb: DevTools on two pages (in windows of their own;
  /// one asked to dock), a video in Picture in Picture, a page still loading, a download in progress and
  /// the probe extension's service worker at work. Then odd launches set up quit-clean's windows, even ones
  /// quit-two-windows'. The script checks each quit as it does theirs: exit ≤ 10 s, no crash report, no watchdog,
  /// CefShutdown not skipped, every process of the app gone.
  private static func quitStressSuites() -> [E2ESuite] {
    (1...quitStressLaunches).map { n in
      E2ESuite("quit-stress-\(n)", explicitOnly: true) { s in
        let shape = n.isMultiple(of: 2) ? "quit-two-windows" : "quit-clean"
        s.summary = "Quit stress, launch \(n) of \(quitStressLaunches): two DevTools windows (one asked to dock), a video in Picture in Picture, a page still loading, a download in progress, the probe extension's service worker at work; then \(shape)'s windows and the real ⌘Q (double tap), with \(shape)'s checks."
        s.test("Chromium busy, \(shape)'s windows, then quit via ⌘Q", timeout: 240,
               requires: [.shellDriver, .foreground, .fixtures, .realEngine]) { ctx in
          let busy = try await QuitStress.start(ctx)
          if n.isMultiple(of: 2) { try await Self.prepareTwoWindowsQuit(ctx) } else { try await Self.prepareCleanQuit(ctx) }
          busy.expectStillBusy()
          ctx.runner.requestRealQuit()
        }
      }
    }
  }

  /// Shows each page once (so it is live), waits for its page to load, then a second for things to settle.
  private static func showEach(_ ctx: E2EContext, _ d: any E2EShellDriving, _ w: NSWindow, _ ids: [String]) async throws {
    for id in ids {
      try await ctx.clickRow(d, w, id)
      _ = try await ctx.readyBrowser(d, w, id)
    }
    await ctx.sleep(1)
  }

  /// `quit-private`: ordinary pages, then a private workspace whose pages are live (DevTools open on one, another in a
  /// mini-window, the third shown).
  @discardableResult
  private static func preparePrivatePagesForQuit(_ ctx: E2EContext) async throws
    -> (app: AppState, d: any E2EShellDriving, w: NSWindow, tabs: [BrowserTab]) {
    try await preparePagesForQuit(ctx, "Private quit")
    let (d, w) = try await ctx.shell()
    let app = try ctx.unwrap(ctx.runner.appDelegate?.appState, "app state")
    let privateSpace = app.actions.createPrivateWorkspace()
    var tabs: [BrowserTab] = []
    for url in [try ctx.fixture("/tab", ["n": "11"]), try ctx.fixture("/tab", ["n": "12"]), try ctx.fixture("/tab", ["n": "13"])] {
      let tab = try ctx.unwrap(app.actions.createTab(in: privateSpace, url: url, switchToTab: true), "private page")
      app.runtime.ensureBrowser(for: tab)
      try await ctx.waitUntil("the private page's browser", timeout: 10) { d.e2eBrowser(tabID: tab.id.uuidString) != nil }
      tabs.append(tab)
    }
    let devTools = try await QuitStress.openDevTools(ctx, try ctx.unwrap(d.e2eBrowser(tabID: tabs[0].id.uuidString), "private page's browser"))
    ctx.env.registerOwnWindow(devTools)
    await d.e2eOpenMiniWindow(tabID: tabs[1].id.uuidString)
    try await ctx.waitUntil("the private page's mini-window open", timeout: 5) { d.e2eMiniWindow(tabID: tabs[1].id.uuidString) != nil }
    if let mini = d.e2eMiniWindow(tabID: tabs[1].id.uuidString) { ctx.env.registerOwnWindow(mini) }
    try await ctx.clickRow(d, w, tabs[2].id.uuidString)
    _ = await ctx.poll(timeout: 5) { ctx.isDisplayed(d, w, tabs[2].id.uuidString) }
    let live = d.e2eLiveBrowserCount() ?? -1
    ctx.metric("quit.live_browsers_before_quit", Double(live), unit: "count")
    ctx.log("state before quit: \(live) live browsers, 3 private pages (DevTools, a mini-window), mini-windows open")
    return (app, d, w, tabs)
  }

  /// Three live pages, each shown once, and the third in a mini-window.
  private static func preparePagesForQuit(_ ctx: E2EContext, _ name: String) async throws {
    let (d, w) = try await ctx.shell()
    let t = try await ctx.workspace(d, name, tree: [("1", []), ("2", []), ("3", [])],
                                    urls: try (1...3).map { try ctx.fixture("/tab", ["n": "\($0)"]) })
    for id in t.order {
      try await ctx.clickRow(d, w, id)
      _ = await ctx.poll(timeout: 5) { ctx.isDisplayed(d, w, id) }
    }
    await d.e2eOpenMiniWindow(tabID: t["3"])
    try await ctx.waitUntil("mini-window open", timeout: 5) { d.e2eMiniWindow(tabID: t["3"]) != nil }
    if let mini = d.e2eMiniWindow(tabID: t["3"]) { ctx.env.registerOwnWindow(mini) }
    let live = d.e2eLiveBrowserCount() ?? -1
    ctx.metric("quit.live_browsers_before_quit", Double(live), unit: "count")
    ctx.log("state before quit: \(live) live browsers, mini-window open")
  }
}


/// What `quit-stress` leaves under way at ⌘Q, and the check that it still is, right before the quit. Each part is set up
/// on its own: one that fails is a failed check, and the quit still comes with the rest under way.
@MainActor
private final class QuitStress {
  let ctx: E2EContext
  private var video: BrowserTab?
  private var loading: (any BrowserHandle)?
  private var download: Int?
  private var devToolsWindow: NSWindow?
  private var docked = false
  private weak var app: AppState?

  private init(_ ctx: E2EContext) { self.ctx = ctx }

  static func start(_ ctx: E2EContext) async throws -> QuitStress {
    let s = QuitStress(ctx)
    let (d, w) = try await ctx.shell()
    let app = try ctx.unwrap((NSApp.delegate as? AppDelegate)?.appState, "app state")
    s.app = app
    let t = try await ctx.workspace(d, "Quit stress", tree: [("tools1", []), ("tools2", []), ("video", []), ("download", []), ("loading", [])],
                                    urls: [try ctx.fixture("/tab", ["n": "1"]), try ctx.fixture("/tab", ["n": "2"]),
                                           try ctx.fixture("/media/video.html"), try ctx.fixture("/downloads/"),
                                           try ctx.fixture("/tab", ["n": "5"])])
    func part(_ what: String, _ body: () async throws -> Void) async {
      do { try await body() } catch { ctx.expect(false, what, "\(error)") }
    }

    // DevTools on two pages, each in a window of its own (how Dew opens it); the second is then asked to dock (DevTools'
    // ⌘⇧D, "restore last dock position"). Dew's DevTools didn't dock in 50 of 50 launches (16 Nov 2026), so docking is
    // logged and counted, not required: both stay in windows of their own.
    await part("DevTools in a window of its own") {
      try await ctx.clickRow(d, w, t["tools1"])
      s.devToolsWindow = try await openDevTools(ctx, try await ctx.readyBrowser(d, w, t["tools1"]))
    }
    await part("DevTools docked") {
      try await ctx.clickRow(d, w, t["tools2"])
      // An engine that docks DevTools beside its page (patch 0057): docked right, so ⌘Q comes with it docked.
      let b2 = try await ctx.readyBrowser(d, w, t["tools2"])
      if DewEngineBootstrap.diagnostics(ctx.engine)["devToolsDock"] as? Bool == true {
        DewEngineBootstrap.setDevToolsDockSide(b2, "right")
        b2.showDevTools()
        s.docked = await ctx.poll(timeout: 5) { DewEngineBootstrap.devToolsDockFrames(b2)?.devTools != nil }
        ctx.expect(s.docked, "the second page's DevTools docks beside it")
        return
      }
      let window = try await openDevTools(ctx, b2)
      NSApp.activate()
      window.makeKeyAndOrderFront(nil)
      await ctx.sleep(1)   // its frontend loaded and focused
      await E2EInput.press("d", modifiers: [.command, .shift], in: window)
      s.docked = await ctx.poll(timeout: 5) { !window.isVisible }
      ctx.log("the second page's DevTools \(s.docked ? "docked (its window left the screen)" : "stays in a window of its own")")
      try await ctx.env.ensureForeground(w)
    }
    ctx.metric("quit_stress.devtools_docked", s.docked ? 1 : 0, unit: "count")

    await part("a video in Picture in Picture") {
      try await ctx.clickRow(d, w, t["video"])
      let vb = try await ctx.readyBrowser(d, w, t["video"])
      let video = try ctx.unwrap(UUID(uuidString: t["video"]).flatMap { app.library.tab(withID: $0) }, "the video's page")
      try await ctx.waitForJS(vb, "document.getElementById('main').readyState >= 1", timeout: 10)
      _ = try await ctx.js(vb, "document.getElementById('main').requestPictureInPicture().then(() => true)", userGesture: true)
      try await ctx.waitUntil("the video is in Picture in Picture", timeout: 8) { video.liveState.isInPictureInPicture }
      s.video = video
      try await ctx.env.ensureForeground(w)
    }

    await part("a download in progress") {
      // 100 MB at 64 KB/s, into a folder in the profile (the script deletes the throwaway profile).
      let folder = app.services.dataDirectory.appending(path: "e2e-quit-stress-downloads", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      app.preferences.downloadsFolder = folder
      try await ctx.clickRow(d, w, t["download"])
      let db = try await ctx.readyBrowser(d, w, t["download"])
      let known = Set(app.downloads.entries.map(\.id))
      _ = try await ctx.js(db, """
        (() => { const a = document.createElement('a');
                 a.href = '/download/slow?size=104857600&rate=65536&name=e2e-quit-stress.bin';
                 document.body.appendChild(a); a.click(); a.remove(); return true })()
        """, userGesture: true)
      try await ctx.waitUntil("the download is under way", timeout: 10) {
        s.download = app.downloads.entries.first { !known.contains($0.id) && $0.state == .inProgress }?.id
        return s.download != nil
      }
    }

    await part("a page still loading") {
      // A body that streams for two minutes.
      try await ctx.clickRow(d, w, t["loading"])
      let lb = try await ctx.readyBrowser(d, w, t["loading"])
      lb.load(try ctx.fixture("/slow-body", ["ms": "120000", "chunks": "240"]))
      try await ctx.waitUntil("the page is loading", timeout: 10) { lb.state.isLoading && lb.state.url?.path == "/slow-body" }
      s.loading = lb
    }

    await part("the extension's service worker at work") {
      // Until after the quit: storage writes every 20 ms and a fetch that hangs.
      try await ctx.clickRow(d, w, t["tools1"])
      let pb = try await ctx.readyBrowser(d, w, t["tools1"])
      _ = try await ctx.js(pb, "(window.postMessage({type: 'dewprobe-request', what: 'busy', ms: 120000}, '*'), true)")
      let busy = try await ctx.waitForJS(pb, "JSON.parse(document.documentElement.getAttribute('data-dewprobe-busy') || 'null')", timeout: 15)
      ctx.expectEqual(busy["busy"].bool, true, "the extension's service worker is at work")
    }
    return s
  }

  /// Right before ⌘Q: what was set up is still under way.
  func expectStillBusy() {
    let downloading = download.map { id in app?.downloads.entries.first { $0.id == id }?.state == .inProgress } ?? false
    let pip = video?.liveState.isInPictureInPicture ?? false
    let loadingNow = loading?.state.isLoading ?? false
    let window = devToolsWindow?.isVisible ?? false
    ctx.log("at ⌘Q: Picture in Picture \(pip), download in progress \(downloading), page loading \(loadingNow), DevTools window \(window), docked \(docked)")
    ctx.expect(pip, "the video is still in Picture in Picture at ⌘Q")
    ctx.expect(downloading, "the download is still in progress at ⌘Q")
    ctx.expect(loadingNow, "the page is still loading at ⌘Q")
    ctx.expect(window, "the first DevTools window is still open at ⌘Q")
  }

  /// Opens DevTools for |b| (Dew's own way: in a window of its own) and returns that window.
  fileprivate static func openDevTools(_ ctx: E2EContext, _ b: any BrowserHandle) async throws -> NSWindow {
    DewEngineBootstrap.setDevToolsDockSide(b, "undocked")   // an engine that docks it (patch 0057) would put it in the page
    let before = Set(NSApp.windows.map(ObjectIdentifier.init))
    b.showDevTools()
    var window: NSWindow?
    try await ctx.waitUntil("a DevTools window opens", timeout: 10, poll: 0.1) {
      window = NSApp.windows.first { !before.contains(ObjectIdentifier($0)) && $0.isVisible && $0.frame.width > 200 }
      return window != nil
    }
    return try ctx.unwrap(window, "the DevTools window")
  }
}


// MARK: - Stress (runs after every other suite in `all`: it can leave the engine degraded)

final class StressSuites: E2ESuiteProvider {
  override func suites() -> [E2ESuite] {
    [E2ESuite("stress") { s in
      s.order = 100
      s.summary = "500-tab sidebar stress (UI) and 50-browser engine stress; always last."
      let shell: Set<E2ERequirement> = [.shellDriver, .fixtures]
      let web: Set<E2ERequirement> = [.realEngine, .fixtures]
      s.test("stress: 500 tabs (100 parents × 4) — create, scroll, 60 row switches, 40 random drags with invariants", timeout: 900, requires: shell) { ctx in
        let (d, w) = try await ctx.shell()
        let wsID = await d.e2eCreateWorkspace(title: "E2E 500 \(Int.random(in: 100...999))")
        await d.e2eSelectWorkspace(id: wsID)
        var urls: [URL] = [], parents: [Int?] = []
        for p in 0..<100 {
          urls.append(try ctx.fixture("/tab", ["n": "\(p * 5)"])); parents.append(nil)
          let pi = urls.count - 1
          for c in 1...4 { urls.append(try ctx.fixture("/tab", ["n": "\(p * 5 + c)"])); parents.append(pi) }
        }
        let (ids, createMs) = await ctx.measure("stress.create_500_tabs_ms") { await d.e2eCreateTabs(urls: urls, parents: parents, workspaceID: wsID) }
        ctx.log("created \(ids.count) tabs in \(Int(createMs)) ms")
        ctx.expectEqual(ctx.order(d, wsID).count, 500, "500 tabs in the workspace")
        ctx.checkTree(d, "after creating 500")
        await ctx.checkPersisted(d, "after creating 500")
        let scroll = try ctx.unwrap(d.e2eSidebarScrollView(), "sidebar scroll view")
        let timer = E2EFrameTimer()

        try await ctx.step("scroll the 500-row sidebar down and up (frame pacing)") {
          scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView)
          await E2EInput.settle(0.2)
          let at = scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
          timer.start(on: w.contentView!)
          let y0 = scroll.contentView.bounds.origin.y
          await E2EInput.smoothScroll(dy: -12000, at: at, in: w, duration: 2.0)
          await E2EInput.settle(0.2)
          let y1 = scroll.contentView.bounds.origin.y
          await E2EInput.smoothScroll(dy: 12000, at: at, in: w, duration: 2.0)
          await E2EInput.settle(0.2)
          timer.stop()
          ctx.expect(abs(y1 - y0) > 2000, "sidebar scrolled far down", "\(y0) → \(y1)")
          ctx.expect(scroll.contentView.bounds.origin.y < y1 - 2000, "and back up", "\(scroll.contentView.bounds.origin.y)")
          timer.record(into: ctx, prefix: "stress.scroll500")
        }

        var rng = SeededRandom(seed: 0x5157_4D41)
        try await ctx.step("60 random row-click switches") {
          var selectMs: [Double] = [], displayMs: [Double] = []
          for _ in 0..<60 {
            let id = ids[Int(rng.next() % UInt64(ids.count))]
            await d.e2eRevealTab(id: id)
            guard let f = d.e2eSidebarRowFrame(tabID: id) else { continue }
            let p = NSPoint(x: f.minX + min(70, f.width / 3), y: f.midY)
            await E2EInput.move(to: p, in: w)
            if let e = E2EInput.mouseEvent(.leftMouseDown, at: p, in: w) { E2EInput.dispatch(e) }
            await E2EInput.settle(0.03)
            let t0 = e2eNowNs()   // latency is measured from mouse-up (when a click completes)
            if let e = E2EInput.mouseEvent(.leftMouseUp, at: p, in: w, pressure: 0) { E2EInput.dispatch(e) }
            var selected: Double?
            let ok = await ctx.poll(timeout: 2, interval: 0.002) {
              if selected == nil, d.e2eActiveTabID() == id { selected = Double(e2eNowNs() - t0) / 1e6 }
              return ctx.isDisplayed(d, w, id)
            }
            if let selected { selectMs.append(selected) }
            if ok { displayMs.append(Double(e2eNowNs() - t0) / 1e6) }
          }
          ctx.expect(displayMs.count >= 55, "≥55/60 switches displayed", "\(displayMs.count)")
          ctx.metric("stress.switch_mouseup_to_selected_ms", samples: selectMs, keepSamples: false)
          ctx.metric("stress.switch_mouseup_to_displayed_ms", samples: displayMs, keepSamples: false)
        }

        try await ctx.step("40 random real drags, invariants after each") {
          let dragTimer = E2EFrameTimer()
          dragTimer.start(on: w.contentView!)
          var commitMs: [Double] = []
          var failures = 0
          for i in 0..<40 {
            let tabs = ctx.order(d, wsID)
            guard tabs.count == 500 else { try ctx.fail("tab count changed to \(tabs.count) before drag \(i)") }
            let src = tabs[Int(rng.next() % 500)]
            await d.e2eRevealTab(id: src)
            let visible = tabs.filter { $0 != src && d.e2eSidebarRowFrame(tabID: $0) != nil && !ctx.isDescendant(d, $0, of: src) }
            guard !visible.isEmpty else { continue }
            let dst = visible[Int(rng.next() % UInt64(visible.count))]
            let above = rng.next() % 2 == 0, indent = rng.next() % 3 == 0
            let t0 = e2eNowNs()
            do {
              let r = try await ctx.drag(d, w, src, onto: dst, above: above, indent: indent, duration: 0.3, quiet: true)
              commitMs.append(Double(e2eNowNs() - t0) / 1e6)
              await ctx.afterDrop(d, r, "drag \(i)", persisted: i % 10 == 9, requireProjectionMatch: false)
            } catch {
              failures += 1
              ctx.expect(false, "drag \(i) completed", "\(error)")
            }
          }
          dragTimer.stop()
          dragTimer.record(into: ctx, prefix: "stress.drag500")
          ctx.metric("stress.drag_total_ms", samples: commitMs, keepSamples: false)
          ctx.metric("stress.drag_failures", Double(failures), unit: "count")
        }
      }

      s.test("stress: 50 browsers create/load/close, memory and window census", timeout: 240, requires: web) { ctx in
        let host = E2EBrowserWindow(title: "stress")
        ctx.env.registerOwnWindow(host.window)
        ctx.onCleanup { host.close() }
        host.show()
        try await ctx.env.ensureForeground(host.window)
        let before = E2EProcess.snapshot()
        var all: [E2EBrowser] = []
        var createMs: [Double] = []
        for i in 0..<50 {
          let t0 = e2eNowNs()
          let b = try await ctx.openBrowser(try ctx.fixture("/tab", ["n": "\(i)"]), in: host, name: "s\(i)", foreground: false)
          createMs.append(Double(e2eNowNs() - t0) / 1e6)
          all.last?.handle.setVisible(false)
          all.append(b)
        }
        ctx.metric("stress.create_to_loaded", samples: createMs)
        let after = E2EProcess.snapshot()
        let census = ctx.env.windowCensus()
        ctx.metric("stress.rss_mb_50", Double(after.residentBytes) / 1_048_576, unit: "MB")
        ctx.metric("stress.footprint_mb_50", Double(after.footprintBytes) / 1_048_576, unit: "MB")
        ctx.metric("stress.rss_mb_per_tab", Double(after.residentBytes - min(after.residentBytes, before.residentBytes)) / 1_048_576 / 50, unit: "MB")
        ctx.metric("stress.helpers_50", Double(after.helperCount), unit: "count")
        ctx.metric("stress.nswindows_50", Double(census.total), unit: "count")
        ctx.metric("stress.engine_windows_50", Double(census.engineOwned), unit: "count")
        if let n = E2EDrivers.engineIntrospection?.ghostWindowCount { ctx.metric("stress.ghost_windows_50", Double(n), unit: "count") }
        let t0 = e2eNowNs()
        for b in all { b.handle.close(force: true) }
        try await ctx.waitUntil("all 50 closed", timeout: 30) { all.allSatisfy { $0.probe.closed == 1 } }
        ctx.metric("stress.close_all_50", Double(e2eNowNs() - t0) / 1e6)
      }
    }]
  }
}

extension E2EContext {
  /// The Pinned section on for this test, as it was after. The sidebar suites test the Pinned section's list, which the
  /// sidebar people have shows already (Classic sidebar off: the workspace row with it); with Classic sidebar on (a
  /// test that turned it on) the section joins the workspace column, without the row (`Preferences.pinnedSectionForTests`).
  /// The rows are made again before the test goes on.
  @MainActor func pinnedSectionOn() async {
    guard let app = (NSApp.delegate as? AppDelegate)?.appState, !app.preferences.pinnedSectionEnabled else { return }
    app.preferences.pinnedSectionForTests = true
    onCleanup {
      app.preferences.pinnedSectionForTests = nil
      await E2EInput.settle(0.3)
    }
    await E2EInput.settle(0.3)
  }

  /// Classic sidebar's switch shown for this test, as the accounts with the server's flag have it: tests start as
  /// everyone else does, without it (`Preferences.classicSidebarShownDefault`), where setting Classic sidebar does nothing.
  /// A test that flips Classic sidebar itself (Settings, `dew settings`, `enableWorkspaceRow`) shows it first. After the
  /// test the stored choice is as it was and the switch hidden again, the sidebar with it.
  @MainActor func classicSidebarSwitchShown() async {
    guard let app = (NSApp.delegate as? AppDelegate)?.appState, !app.preferences.classicSidebarShown else { return }
    let choice = app.preferences.syncedBool(.classicSidebar)
    app.preferences.classicSidebarShown = true
    if app.preferences.classicSidebar { app.preferenceDidChange(.classicSidebar) }
    onCleanup {
      let on = app.preferences.classicSidebar
      app.preferences.setSyncedBool(.classicSidebar, choice)
      app.preferences.classicSidebarShown = false
      if on { app.preferenceDidChange(.classicSidebar) }
      await E2EInput.settle(0.3)
    }
    await E2EInput.settle(0.3)
  }

  /// The sidebar Classic sidebar keeps, for this test: the workspace column, no workspace row, no Pinned section. For
  /// tests of the column (its tiles, the column's title and bottom) and of Classic sidebar itself;
  /// everything else runs on the sidebar people have. Its switch shown and on (`classicSidebarSwitchShown`), both as they
  /// were after.
  @MainActor func classicSidebarOn() async {
    await classicSidebarSwitchShown()
    guard let app = (NSApp.delegate as? AppDelegate)?.appState, !app.preferences.classicSidebar else { return }
    app.setBoolPreference(.classicSidebar, true)
    onCleanup { if app.preferences.classicSidebar { app.setBoolPreference(.classicSidebar, false) } }
    await E2EInput.settle(0.3)
  }
}

/// Window and Space events in order, with their time from the first one (for full-screen tests' logs).
@MainActor private final class FullscreenTimeline {
  private(set) var lines: [String] = []
  /// `activeSpaceDidChange`s so far.
  private(set) var spaceChanges = 0
  /// A page's video window starting to leave full screen or closing, so far.
  private(set) var videoWindowLeaving = 0
  private var entered: Set<ObjectIdentifier> = []
  private let start = ProcessInfo.processInfo.systemUptime

  func note(_ name: String, _ window: NSWindow?, browser: NSWindow) {
    if name == "activeSpaceDidChange" { spaceChanges += 1 }
    if window is HTMLFullscreenWindow,
       [NSWindow.willExitFullScreenNotification.rawValue, NSWindow.willCloseNotification.rawValue].contains(name) { videoWindowLeaving += 1 }
    let event = name.replacingOccurrences(of: "NSWindow", with: "").replacingOccurrences(of: "Notification", with: "")
    if let window, name == NSWindow.didEnterFullScreenNotification.rawValue { entered.insert(ObjectIdentifier(window)) }
    if let window, name == NSWindow.didExitFullScreenNotification.rawValue { entered.remove(ObjectIdentifier(window)) }
    let who = window.map { $0 === browser ? "browser" : String(describing: type(of: $0)) } ?? "-"
    let detail = window.map { " fs=\($0.styleMask.contains(.fullScreen)) activeSpace=\($0.isOnActiveSpace) visible=\($0.isVisible)" } ?? ""
    lines.append(String(format: "%7.3f ", ProcessInfo.processInfo.systemUptime - start) + "\(event) \(who)\(detail)")
  }

  func mark(_ text: String) { lines.append(String(format: "%7.3f ", ProcessInfo.processInfo.systemUptime - start) + "— \(text)") }

  /// Finished entering full screen and not out since.
  func didEnter(_ window: NSWindow) -> Bool { entered.contains(ObjectIdentifier(window)) }
}

/// Picture in Picture from a page's video full screen, as a person does it.
@MainActor enum E2EVideoFullscreen {
  /// The command's key as bound (the first one on), typed in `window`.
  static func pressPictureInPicture(_ ctx: E2EContext, _ app: AppState, in window: NSWindow) async throws {
    let shortcuts = try ctx.unwrap(app.commandSystem?.env.shortcuts, "shortcuts")
    let bound = try ctx.unwrap(shortcuts.shortcuts(for: .togglePipInMainPage).first { !shortcuts.isDisabled($0) }, "Picture in Picture's key")
    await LagInput.press(shortcuts.keycap(bound), in: window)
  }

  /// The floating window is on the Space in front, and the page's video plays on in it.
  static func expectFloatingAndPlaying(_ ctx: E2EContext, _ b: any BrowserHandle, _ round: String) async throws {
    try await ctx.waitUntil("\(round): its floating window on the Space in front", timeout: 3) {
      NSApp.windows.contains {
        $0.isVisible && $0.level == .floating && NSStringFromClass(type(of: $0)).contains("NativeWidgetMac") && $0.isOnActiveSpace
      }
    }
    let start = try await ctx.js(b, "document.getElementById('v').currentTime").double ?? 0
    await ctx.sleep(1)
    let later = try await ctx.js(b, "document.getElementById('v').currentTime").double ?? 0
    // It loops: moving at all is playing.
    ctx.expect(abs(later - start) > 0.1, "\(round): the video plays on in it", "\(start) s, then \(later) s")
  }
}
