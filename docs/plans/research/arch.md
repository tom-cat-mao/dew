# Dew in-app agent architecture and extension points (public fork research)

Read-only research on `/Users/tomcat/dew` (checkout at `46c51ef0f`, working tree clean; installed
`/Applications/Dew.app` 0.0.277 not touched; no Dew launched/killed). All `path:line` references below are
to this checkout. Facts marked **[UNVERIFIED]** are inferences or depend on private code / pi/dsh behavior we
cannot see here.

## 0. Bottom line

- A public-only build has **no working built-in agent chat**. It ships a lot of the *skeleton* (thread
  model + persistence + hub sidebar data/routing + menus + design-system chat atoms), plus the complete
  *outside-agent* workflow (`dew` CLI/MCP, permissions, markers, menu-bar Agents panel, Ask Dew's dumb
  composer). What is missing is exactly what the private object (`DewAppPrivateExtras`) supplies through
  `AppExtras` + `DewExtras` hooks: the chat panel (`ShellExtras.askDewPanel`), the hub's chat pages
  (`ShellExtras.agentPage`), the hub's New chat/live-wall/header rows (`SidebarExtras.hubRow`/`newHubChat`),
  and every agent backend/LLM action.
- The intended seams are exceptionally clean for an in-fork local agent: one extra `NSObject` conforming
  to a handful of `@MainActor` hook protocols, plus (optionally) the public model-level closures
  `BrowserActions.onAgentThreadsStopping` / `agentThreadIsLive` and `BrowserLibrary.onAgentThreadsLeft` /
  `agentThreadIsLive`.
- Hosting pi/dsh as child processes is allowed (no App Sandbox; Hardened Runtime is off for local builds;
  existing `Process`/`posix_spawn`/login-shell/log-streaming code exists). There are no XPC helper targets
  in this repo besides CEF's helpers; adding one is not required for a first version.
- Minimum viable native chat = an `AppExtras` object returning a chat view from
  `ShellExtras.askDewPanel` (right panel) and/or `ShellExtras.agentPage` (hub), a transcript view built from
  public chat atoms, thread creation/persistence through public `BrowserActions`/`BrowserLibrary`, plus a
  process runner for pi/dsh. Hub routing additionally needs `SidebarExtras.hubRow`/`newHubChat` and
  `ShellExtras.agentPageRoute`/`agentChat`.

## 1. Public/private split and hooks

`docs/public-repo.md:3-8`: one checkout, two builds; a file is public **or** private as a whole; public
code may not name a type only `Private/` declares; basenames are unique per target across both trees.
`docs/public-repo.md:10-30`: no `#if`; each layer finds its private half **by name at run time**:

- DewCore: `DewExtras.core` = `NSClassFromString("DewCorePrivateExtras")` (`Sources/DewCore/Extras/DewExtras.swift:52-58`);
  protocol `DewCoreExtras` answers as if the feature weren't there when nil (protocol at lines 7-35; default
  extensions at 37-50).
- App: `AppExtras.object` = `NSClassFromString("DewAppPrivateExtras")` (`Sources/DewApp/App/AppExtras.swift:8-15`).
  Each area has its own protocol in `Sources/DewApp/App/Extras/`; its extension property is
  `object as? any <Area>Extras`. **Nil means the feature isn't there**; call sites hide or no-op.
  `AppExtras.isPresent` (`AppExtras.swift:13`) is simply `object != nil`.
- `dew` CLI: `cliExtras` = `NSClassFromString("DewCLIPrivateExtras")` (`Sources/DewCLI/CLIExtras.swift:15`).
- Private objects kept on public objects live in an `ExtrasBag` (`Sources/DewCore/Extras/ExtrasBag.swift:3-35`):
  `DewBackend.extras` (`Sources/DewCore/Backend/DewBackend.swift:24`), `AppServices.extras`
  (`Sources/DewApp/App/AppServices.swift:42-44`), `AppState.extras` (`Sources/DewApp/App/AppState.swift:148-150`),
  `DewAgentSettings.extras` (`DewBackend.swift:179`).
- `PrivateExpected` (`Sources/DewApp/App/Extras/PrivateExpected.swift:11-27`) only enforces presence when the
  Info.plist has `DewPrivateExpected=YES` (set by `Private/Config/Server.xcconfig`; empty here,
  `Config/Backend.xcconfig:25-27`). A public fork with its own extras class is not flagged.
- `scripts/check-public-private.py` rules 18 and 20: rule 18 forbids public files naming types/top-level
  functions declared only in `Private/`; rule 20 allows `Private/` paths only at hook points. The hook-point
  regex literally lists the private extras pattern `DewAppPrivateExtras+(<Area>.swift)` beside the app's
  private sources, so the intended private layout is one main extras file plus area extensions.
- Agent **data** stays public even where behavior is private: `docs/public-repo.md:28-30`.

### Hook surface in the app (`Sources/DewApp/App/Extras/`)

| Property | Protocol | Main role / nil behavior |
|---|---|---|
| `AppExtras.appChat` | `AppChatExtras` (`AppChatExtras.swift:4-61`) | AI actions (`perform`, `reword`), Ask Dew entry/collapse hooks, `windowStarted`, `hubEnteredAfterAway`, `panesLeft`, job/ask routing, `startPick`, sync deliveries, `threadMenuItems`, `commandsMade`, `isAgentPage`, `documentLoadStarted`, Tidy organize, `countAtRestart`. Nil: `performAIAction` only toggles the fallback Ask Dew panel; sync refuses agent words; thread menu fallback empty. |
| `AppExtras.shell` | `ShellExtras` (`ShellExtras.swift:4-38`) | `reportLayer`, `pageOverlays`/`pageOverlay` (Explain/Magic Previews/pick), `agentNotice`, `hubLiveChat`, **`agentPage`**, **`agentPageRoute`**, `agentChat`, `isPicking`, **`askDewPanel`**, **`openAskDew`**. Nil: no overlays/report/notice; hub agent pages draw nothing (`PageCard.swift:1353-1388`); Ask Dew falls back to `AskDewPanel` (`SideViews.swift:96-99`); side-home Ask Dew opens `.assistant` (`SideHome.swift:255-259`). |
| `AppExtras.sidebar` | `SidebarExtras` (`SidebarExtras.swift:4-34`) | **`hubRow`** (`newChat`/`liveWall`/`hubHeader`), `isHubRow`, `threadIcon`, `threadMark`, **`newHubChat`**, `suggestTitle`, Tidy (`tidyIsOn`/`tidy`/`isTidying`/`takeTidyGlide`). Nil: hub special rows are blank (`TabListRows.swift:140-143`); thread icon is blank (`Favicon.swift:194-201`); no unread/✋ mark; sidebar/+ New chat does nothing (`SidebarCreateMenu.swift:395`); no Tidy. |
| `AppExtras.core` | `AppCoreExtras` (`AppCoreExtras.swift:4-45`) | App start/end hooks: `appLaunched`, `dataRootReady`, `runtimeReady`, `libraryLoaded` (interrupted threads + `later`), `tipsStarted`, `importedUnnamedFolders`, `creditsMayHaveChanged`, account switch/`chatObject`, `savingRunningChats`, `savingRunsForQuit`, `terminating`, `letGo`, `runningAgents`. Nil: each step is skipped. |
| `AppExtras.commandLine` | `CommandLineExtras` (`CommandLineExtras.swift:4-78`) | Adds `dew` agent commands (`session`, `say`, `replies`, `cdp`, `picked`, `reply`), caller identity/sessions/asks, page markers/touch rules. Nil: every command runs for whoever runs it on the front pages; markers/Stop/ask-human dialogs are still public (`DewCommands+AgentHooks.swift:47-95`). |
| `AppExtras.commandLineStart` | `CommandLineStartExtras` (`CommandLineStartExtras.swift:4-28`) | Outside-agent files/asks in chat, Connect/skill, socket start/stop hooks. Nil: `dew` asks with the box only. |
| `AppExtras.settings` | `SettingsExtras` (`SettingsExtras.swift:4-27`) | Settings › AI page, Plan & usage, login card row. Nil: no AI tab (`PreferencesView.swift:253`), Advanced hosts Outside agents / Agent access (`DewCore/Commands/Modals/Modal.swift:198-201` uses core extras, not app extras). |
| `AppExtras.chatField` | `ChatFieldExtras` (`ChatFieldExtras.swift:4-16`) | Picture/file drag types into the composer. Nil: plain-text field. |
| `AppExtras.topBar` | `TopBarExtras` (`TopBarExtras.swift:4-41`) | Summary/Translate buttons, outside thread running state in title, agent label gap. |
| `AppExtras.needsYouAgents` | `NeedsYouAgentExtras` (`NeedsYouAgentExtras.swift:4-47`) | Agent asks/cards, job pages. Nil: only page asks/`ask-human` boxes; no agent asks in corner. |
| `AppExtras.hints`, `modals`, `onboarding`, `backendWiring`, `hindsight`, `downloadRename`, `notifications`, `sigmaOSAccount` | respective files | Not needed for chat MVP. |
| `AppExtras.isPresent` | `AppExtras.swift:12-13` | Gates `actions.ensureAgents()` at launch (`AppServices.swift:509-510`), onboarding `aiOn` (`OnboardingSystem.swift:978-981`), Hindsight copy (`HindsightSettings.swift:205`), auto-mode prompt (`BackendWiring.swift:157`), agent-switch wording (`AgentDialog.swift:190-198`). |

Core hook surface (`DewCoreExtras`, `DewExtras.swift:7-50`) covers chat file removal, page report
persistence, backend lifecycle, navigation guard, turn mirroring, agent logos, run journal recovery, billing,
analytics catalog. If only app extras are provided, `DewExtras.hasPrivateFeatures` stays false, so:
command-bar AI commands are hidden except Ask Dew (`CommandRegistry.swift:101-109`), settings categories
stay under Advanced (`Modal.swift:198-201`), interrupted `.dewAgent` threads are settled normally rather than
recovered (`BrowserLibrary+AgentThreads.swift:145`), and `settleInterruptedAgentThreads` stays public-safe.

### What actually runs in a public-only build (agent-related)

Runs (public):
- Outside-agent workflow: `dew` CLI + `dew mcp` + `dew connect`/`skill` (`docs/public-repo.md:59-69`),
  Unix-socket control server (`Sources/DewApp/Control/DewControlServer.swift:1-9, 117`), `DewCommands` page
  actions, `AgentPermissions`/`AgentSwitchGate` permission flow, `AgentDialog` UI
  (`Sources/DewApp/Agents/AgentDialog.swift:1-10`), marker/glow/pointer/Stop/menu-bar `AgentStatusItem` and
  `AgentsPanel` (`AgentStatusItem.swift:5-30, 71`), page question boxes (`NeedsYouCards`), `HiddenFromAgents`.
- Agent data/model/actions: `AgentThread`, `AgentThreadEvent`, `AgentAttachment`, DB tables/migrations,
  `BrowserLibrary` thread/event CRUD, `BrowserActions` thread lifecycle (open/archive/delete/folder/title),
  `AgentHubRows`/`SidebarRowsBuilder`, `AgentPanelMemory`, routing `dew://agent-thread/<id>`/`dew://agents`,
  `AgentHubChatMenu`, `Menus.swift:211-217`, thread row drawing in `TabRow`/`AgentThreadTitle`, top-bar
  title behavior, `AgentThreadIconLook` (nil icon = blank).
- Chat-design atoms & dialog UI: `DewAgentPersonBubble` (including agent/other-agent styling),
  `ChatFieldBox`, `ComposerSendButton`, `DewAgentFieldTextView`, `DewAgentChip`, `AgentInsetCardWell`,
  `DewAgentChatMetrics`, `SidePanelHeader`, `DewCloseButton`, `EmbossedCard`/`CardSlice`, `DewMenuList`,
  `DewPopover`, `AgentAskIcon`, `AskDewPanel` (echo only), `AgentTextSize`.
- Public unit tests cover model/rows/memory/persistence: e.g. `Tests/DewCoreTests/Sidebar/AgentHubRowsTests.swift`,
  `Tests/DewCoreTests/Shell/AgentPanelMemoryTests.swift`, `Tests/DewCoreTests/Model/AgentThread*`.

Only `Private/` provides (inferred from protocols/comments; private types not named):
- Real chat UI/runtimes: Dew Agent chat/panel, hub chat pages, hub New chat/live wall/sections, outside
  agent sessions/chats/events UI, question cards in chat, setup/Setup with Dew, Tidy, translation, reword,
  summaries, Magic Previews, page reports/overlays, NeedsYou agent cards, billing.
- Agent backend calls, model catalog/model requests, agent loop/tools, settings AI page, Connect agents
  onboarding page, sync/live-sync delivery for chats.
- `DewCLIPrivateExtras` switch wording (`DewCLIExtras.swift:15-20`).

## 2. Built-in agent UI and thread model in the public tree

### Hub workspace, routing, persistence

- Agents workspace is `Workspace.agentsWorkspaceId`; `ensureAgents()` creates/restores it
  (`DewCore/Model/BrowserLibrary.swift:300-322`). **At launch it is created only if `AppExtras.isPresent`**
  (`DewApp/App/AppServices.swift:509-510`). In a public-only build without that, there is no Agents tile at
  all unless some other path calls `ensureAgents` (e.g. sync, `openAgentThread`).
- A thread's chat is a native page at `dew://agent-thread/<id>` (`DewCore/Model/DewPages.swift:12-15,39-48`);
  `DewPage.agentThread` pages cannot be popped out (`DewPages.swift:56-62`). `AgentThread.url` is
  `agentThreadURL(id)` (`AgentThread.swift:185`).
- `BrowserActions.openAgentThread` creates the thread row + its hub tab in one batch
  (`BrowserActions+AgentThreads.swift:5-18`); `promoteAgentThread` creates the thread's folder on first
  action/second page (25-37); `openAgentThreadChat` opens its chat in the hub's main pane, closes other
  threads' pages, marks read/used (112-132). Archive/delete/folders/titles are public (see 235-375).
- Hub sidebar rows: `SidebarRowsBuilder.hubRows` = `liveWall`, `newChat`, then thread rows as ordinary
  `.tab(chat)` rows (public `TabRow`), pages on cards, section headers
  (`DewCore/Sidebar/AgentHubRows.swift:32-68`). `AgentHub.threads` (82-88), `isNewChat` (92-98),
  `showsNewChat` (100-108), `wantsNewChat` (111-115), `chatRow` (158-162) are public.
- **Gaps without private side**: the three special row kinds render nothing (`TabListRows.swift:140-143`),
  New chat is a no-op (`SidebarCreateMenu.swift:395`), thread icon blank / no unread/✋ mark
  (`Favicon.swift:194-201`, `TabRow.swift:2236-2247`), and the hub's middle for `.agentThread`, `.agents`,
  `.agents/live` is blank (`PageCard.showDewPage`: `ShellExtras.agentPage` at `PageCard.swift:1353`; if
  `made == nil`, function returns at 1371-1388; `agentPage` identity remake at 1375-1384;
  `PageCard.swift:100-108` fields; `dewRoute` at 1338-1340).
- Thread model: `AgentThread` fields (kind, agentName, title, sourceWorkspace/Profile, surface, tabID,
  folderID, sessionID, externalConversationID, execution Mac, sourceIsPrivate, timestamps, readAt,
  usedAt, archivedAt, state, runID, pendingRequest, transcript JSON, titleSource, leadID, renameRevision)
  at `AgentThread.swift:11-130`. `Kind` is `.dewAgent`/`.outside`; unknown raw values read as `.outside`
  (13-25). `isEmpty` (191-198) and `isUnstartedHubChat` (202-212) are **`.dewAgent`-only** — they drive
  "New chat has no row until first question" and empty-thread deletion. `hubSection`, `displayTitle`,
  `latestAt`, `isUnread`, `isDueForArchive` (218-264) are public.
- Persistence: `BrowserLibrary.addAgentThread`/`updateAgentThread`/`removeAgentThread`/`restoreAgentThreads`
  (`BrowserLibrary+AgentThreads.swift:96-141`); DB migrations exist for agent tables/transcripts
  (`Persistence/AppDatabase.swift:351-470`). `AgentThread.transcript` is public (`AgentThread.swift:96`,
  `Records.swift:209`); sync records do **not** include transcript, only events (`LiveAgentThreads.swift`).
- Public model hooks set by private chat (`DewCore/Services/BrowserActions.swift:122-132`,
  `DewCore/Model/BrowserLibrary.swift:102-114`): `onWorkspaceTurnedPrivate`, `onPagesTurnedPrivate`,
  `onAgentThreadsStopping` (archive/delete), `agentThreadIsLive` (protect a not-yet-saved/working chat),
  `agentClock`; library side `onAgentThreadsLeft`, `agentThreadIsLive`, `agentThreadsLeftObservers`,
  `agentThreadsBackObservers`. Also `library.onAgentPagesRefiled` (`BrowserLibrary.swift:102`).
  These are the intended seams for a new runtime controller.
- Archiving/sweep: `archiveAgentThreads`, `deleteAgentThread`, `unarchiveAgentThreads`,
  `sweepAgentThreads`, `nextAgentSweep` (`BrowserActions+AgentThreads.swift:241-396`) call the hooks above.
  An empty `.dewAgent` thread without live memory is deleted, not archived.
- Hub chat context menu works in public: `AgentHubChatMenu.items` (Rename, Show/Hide Pages, New Page in
  Chat, Paste Link, Copy All Links, Archive/Unarchive, Delete Chat) is wired before the private hook
  (`Sources/DewApp/Sidebar/Rows/AgentHubChatMenu.swift:10-51`, `UI/Menus.swift:211-217`). The private
  `threadMenuItems` is an addition only.
- Quick-access panel memory (public): `AgentPanelMemory` (`DewCore/Shell/AgentPanelMemory.swift`) decides
  list vs thread on entry (resume window 8 h, needs-you priority, explicit thread) and stores one pointer
  per account; `AgentPanelView`/`AgentPanelShown`/`AgentPanelPointer` (`AgentPanelMemory.swift:4-45`);
  `AgentPanelMemory.isListed` currently requires `thread.kind == .dewAgent` (line 104) and non-empty
  (line 105). `RightPanelState.agentPanel` + `assistantEntry` + `onAssistantEntry` + `agentPanelDraft`
  (`DewCore/Shell/RightPanelState.swift:160-198`) are the transient panel state; `AppState` wires
  `onAssistantEntry` to `AppChatExtras.assistantEntry` (`AppState.swift:360-365`). Private panel likely
  uses `AgentPanelMemory` + `AgentPanelView`; public provides the rules but not the list UI.

### Chat UI atoms (public) and the missing assistant view

- `DewAgentChatMetrics` (`UI/ChatPersonBubble.swift:4-19`): side inset 15, corner radius, 75% max width,
  read column 720, margin 16, exchange spacing 26.
- `DewAgentPersonBubble` (`ChatPersonBubble.swift:48-60`, init 99-102) is not just the person's bubble: it
  supports `byAgent`, `caption`, `fromCard/fromJob/fromWorker/fromDew`, `restarted`, `note`, `status`,
  `accessory`, `onEdit` — another agent's words sit on primary 6%/9% under their caption (48-49, 145).
  It uses `SelectableText` with plain attributed text (no markdown/code-block renderer).
- `ChatFieldBox` (`UI/ChatFieldBox.swift:4-13`, init 40-44): embossed composer with `DewAgentFieldTextView`,
  `ComposerSendButton`, placeholder, focus ring, `controlsBeforeSend` (chips before Send), `rowEnds`,
  `topRoom`/`placeTop` (owner content over the field), `boxDidLayOut`; height `height(width:)`.
  `AskDewPanel` uses it as-is; comments say Dew Agent's chat adds pictures, auto-mode chip, Attach, Stop.
- `ComposerSendButton` (`UI/ComposerSendButton.swift:1-30`): Send/Stop/recording; `update(stops:enabled:tip:)`.
- `DewAgentChip` (`UI/DewAgentChip.swift:12-30`): choice chip (`on`, `action`, `title`, `size(maxWidth:)` at
  163) and picture/file removable chips. **No `fittingSize` override**; a small container or custom
  picker is needed for `ChatFieldBox.controlsBeforeSend`.
- `DewMenuList` (`UI/DewMenuList.swift:86-110, 282`) + `DewMenuItem.button/menu` (`DewCore/Control/DewMenuItem.swift:11-40`):
  ready-made popover picker (icons/images, check marks, keyboard, theme). No existing "agent picker" UI
  for embedded backends; `DewConnect`/`AgentsSettings` is for outside-agent connections, and
  `KnownAgent`/`AgentAskIcon` only know listed agents.
- `AgentInsetCardWell` (`UI/AgentInsetCardWell.swift:10`) for cards inside cards; `AgentAskIcon`
  (`Agents/AgentAskIcon.swift:10-24`); `AgentStatusItem`/`AgentsPanel` (`Agents/AgentStatusItem.swift`).
- Ask Dew fallback: `AskDewPanel` (`Shell/AskDewPanel.swift:11-15`) — header, transcript list, composer;
  submit appends user bubble only, **no answer/error** (92-123); transcript kept per window
  (`AskDewTranscript`, lines 4-9). Keyboard/button `.toggleAssistant` opens/closes it
  (`AppState+Backend.swift:67-72`); other AI actions no-op/toast in public build.

## 3. Where a local agent backend + chat UI can plug in

### Installing fork-local extras

Two mechanisms, both already supported:

1. **Recommended:** add a new public class (e.g. `LocalAgentExtras`, `@MainActor final class ...: NSObject`)
   in `Sources/DewApp/LocalAgent/` and add a fallback in `AppExtras.object`:
   `NSClassFromString("DewAppPrivateExtras")` first, else `NSClassFromString("LocalAgentExtras")`
   (`AppExtras.swift:10`). Private builds keep precedence; no private name collision; one-line public diff.
   If core hooks are ever wanted, the same fallback can be added to `DewExtras.core` (`DewExtras.swift:54`).
2. **Zero public-file diff:** declare `@objc(DewAppPrivateExtras)` in a public file. It will be found by the
   existing lookup. Downside: shadows the reserved private class name; collides if `Private/` is ever
   present/merged; `PrivateExpected` would find it (only if Info.plist expected=YES, which it isn't here).
   Acceptable for a public-only fork, less clean.

`AppExtras.object` is a `static let`, initialized lazily on first access (at `AppServices.start` line 510
via `isPresent`). Its `init()` must be cheap/hook-safe; build controllers lazily from hooks (`runtimeReady`
/`libraryLoaded` / first panel/page request), as private does. `ExtrasBag` is the intended place for
services/window state (`services.extras`, `app.extras`). `AppState.services` is internal and visible to
fork code in `Sources/DewApp`.

Consequences of making `object` non-nil (`isPresent == true`): hub is created at launch, wording/copy changes
as listed in §1, onboarding `aiOn` becomes true if no backend (`?? true`), Hindsight copy changes. No private
core features become active unless `DewExtras.core` is also provided. For a local agent feature this is
mostly desirable; if unwanted, split `isPresent` into private-only and add a local flag + change the
`AppServices.swift:510` gate. Do **not** provide core extras unless needed: it re-enables AI command-bar
visibility, settings category hosts, run-journal assumptions, etc.

### Hooks a fork must implement (minimum, by feature)

**A. Native chat panel only (right-panel Ask Dew replacement):**
- `ShellExtras.askDewPanel(app:) -> NSView?` — return our chat view; this alone replaces the echo-only
  `AskDewPanel` because `SideViews.swift:96-99` prefers it. Optionally `ShellExtras.openAskDew` (return true
  after opening) and `SidePanelExtrasHolder` on the view.
- If we do not conform to `AppChatExtras`, `.toggleAssistant` still opens the panel (fallback path,
  `AppState+Backend.swift:67-72`) and side-home Ask Dew falls back to opening `.assistant`
  (`SideHome.swift:255-259`). We lose: `assistantEntry` callback (view must observe
  `rightPanel.assistantEntry`/`agentPanel` itself), hold-open across page switches (auto-collapse may
  close the panel if that preference is on), `panesLeft`, `countAtRestart`, other AI actions. If needed,
  either conform to `AppChatExtras` (30 methods; most no-ops — or add default implementations in
  `AppChatExtras.swift` in the fork) or keep the panel's own state in `app.extras`.
- Panel state: use `rightPanel.agentPanel` (`AgentPanelShown`) + `agentPanelDraft` + `AgentPanelMemory`
  (`DewCore/Shell/RightPanelState.swift:160-198`) for list/thread/draft; or keep a single session for MVP.

**B. Hub thread/hub routing:**
- `SidebarExtras.newHubChat(in:)` — create a hub thread (draft or real `AgentThread`) and open it:
  `actions.openAgentThread(thread)` + `actions.openAgentThreadChat(thread.id)`; source workspace/profile
  from `app.currentWorkspace` (or nil/Personal per public test `AgentHubRowsTests.newChat`); set
  `sourceIsPrivate`. For an unstarted draft, either use `.dewAgent` thread with no transcript (public
  `isUnstartedHubChat` rules drive no-row-until-first-question) or keep our own draft.
- `SidebarExtras.hubRow(_:reusing:app:)` + `isHubRow` — provide views for `.liveWall`, `.newChat`,
  `.hubHeader(AgentHubSection,count:)`. Heights are assigned by public code (`RowSize.pitch` for
  newChat/liveWall, `TabListTable.swift:1989-1990`; `TabListRowMetrics.dividerHeight` for headers).
  Without them those rows are blank; thread rows themselves are public `TabRow`s.
- `SidebarExtras.threadIcon` and `threadMark` — optional but recommended (nil = blank icon/no unread dot).
  Icon input includes `outside = thread.kind == .outside` and `agentName` (`AgentThreadIconLook.swift:7-23`);
  mark is `ThreadRowMark` (`SidebarExtras.swift:44-51`).
- `ShellExtras.agentPage(app:tab:page:liveChat:) -> AgentPageMaker?` — return a maker for
  `page == .agentThread` (thread chat), optionally `.agents`/`.agents/live`; **do not construct the view
  eagerly**: `PageCard` calls `agentPage` on every update and only runs `make` when a view is needed or
  `identity` changes (`PageCard.swift:1353-1388`). `identity` should encode thread id (+ kind/live chat).
- `ShellExtras.agentPageRoute(app:tab:) -> String?` — stable route string for `dewRoute` identity
  (`PageCard.swift:1338-1340`); return thread id/kind/live-chat id for `.agentThread`/`.agents`.
- `ShellExtras.agentChat(containing:)` — optional; lets a click in our chat field focus its pane
  (`PageCards.swift:678-690`). `hubLiveChat` can return nil.
- `DewPageView` conformance on the chat page (`Content/AcknowledgementsPage.swift:957-965`):
  `setTopInset(_:animation:)`, `cut(inset:radius:animation:)`; `PageCard` adds the page under the band
  over the New Page backdrop (`showDewPage`).
- Model closures: set `actions.onAgentThreadsStopping` (stop/kill run before archive/delete), `actions.agentThreadIsLive`
  and `library.agentThreadIsLive` (protect live/unsaved chats), `library.onAgentThreadsLeft` (cleanup/process
  stop), optionally `onWorkspaceTurnedPrivate`/`onPagesTurnedPrivate` (privacy), and use public
  `openAgentThread`/`promoteAgentThread`/`placeInAgentThread`/`openInAgentThread` to put pages in the
  thread's folder. `promoteAgentThread` is public and may be used by our controller if we want page-folder
  association; without private session commands, pages opened by pi/dsh via `dew open` land in their own
  session/front workspace unless we manage them.
- Thread `Kind` choice:
  - `.dewAgent` (agentName "pi"/"dsh"): least model change; `AgentPanelMemory.isListed`, `isEmpty`/
    `isUnstartedHubChat`, New chat rules, `dewAgentRunningThreadCount` all work; `AgentThreadIconLook`
    uses Dew mark (override icon via `threadIcon`), `TopBar` title-run behavior skipped. Semantically
    mislabels local agents as Dew Agent and would sync as such if a server/Private is later added.
  - `.outside` (agentName "pi"/"dsh", optional `sessionID`): semantically "outside agent"; hub rows work;
    already treated as outside in icon/title code; but `AgentPanelMemory.isListed` excludes it, `isEmpty`/
    `isUnstartedHubChat` exclude it (so New chat must be our own draft, and create the thread on first send;
    empty cleanup is our job). Good if local agents are modeled as outside agents whose process Dew hosts.
  - New `.local` case (raw value e.g. `"local"`; older builds read unknown as `.outside`): cleanest
    semantics, but update `isEmpty`, `isUnstartedHubChat`, `AgentPanelMemory.isListed`,
    `AgentThreadIconLook`, `settleInterruptedAgentThreads`, `dewAgentRunningThreadCount`, sync/turn
    mirroring, and any private code's switches. Storage is just a raw string (no migration needed), but
    private merge compatibility is uncertain **[UNVERIFIED]**.
- Agent picker: no existing embedded-agent picker. Recommended: a `DewAgentChip` (title = current agent)
  or small toolbar button in the chat header / composer, anchored with `DewMenuList` (`DewMenuItem.button`
  with checked state); persist chosen default in `UserDefaults` and/or encode per thread via `agentName`
  (and `kind` if new). Add pi/dsh assets or use `terminal`/known symbol fallback (`AgentAskIcon` pattern).
  For hub chat, the `PageCard` band already carries the thread title/agent name; put the picker over the
  field (`ChatFieldBox.topRoom`/`placeTop`) or in `controlsBeforeSend`.

**C. Full native chat page + panel:** share one `LocalAgentChatView`/controller class; panel variant adds
`SidePanelHeader` (title/close) like `AskDewPanel` (125-155); hub page variant centers a 720 pt reading
column and implements `DewPageView`. Both reuse `DewAgentPersonBubble` (person + `byAgent` assistant
bubbles), `ChatFieldBox`/`ComposerSendButton` (Stop while running), `DewAgentChatMetrics`, `SelectableText`,
`DewAgentChip`/`DewMenuList` picker, `AgentInsetCardWell` for cards.

### How private appears wired (mirroring without naming private types)

- One `@objc(DewAppPrivateExtras)` `NSObject` conforming to the area protocols; lookups by
  `object as? any ...`; area extensions (`DewAppPrivateExtras+<Area>.swift`) from lint hook list
  (`scripts/check-public-private.py` `PRIVATE_POINTS`).
- App-wide objects on `AppServices.extras`, per-window on `AppState.extras`, per-backend/agent-settings on
  `DewBackend.extras`/`DewAgentSettings.extras`; lifecycle via `AppCoreExtras`/`DewCoreExtras`.
- Model hooks set by the chat runtime (`onAgentThreadsStopping`, `agentThreadIsLive`,
  `onAgentThreadsLeft`, privacy hooks) — public comments explicitly say "Set by the Dew Agent chat, which
  runs them" (`BrowserActions.swift:123-129`) and "Nil without Dew Agent" (`BrowserLibrary.swift:107-110`).
- `ShellExtras.agentPage` returns an `AgentPageMaker` closure/identity rather than an eager view
  (`ShellExtras.swift:88-95`); `ShellExtras.askDewPanel` returns a view; `SidebarExtras.hubRow` reuses or
  creates row views.
- Ask Dew panel's decision loop uses `AgentPanelMemory`/`RightPanelState.agentPanel`; `AskDewPanel` is the
  explicit nil fallback (composer only).
- Outside agents' hub sessions/events machinery is public data + hooks (`AgentThreadEvent`, `CommandLineExtras`),
  while private supplies sessions, asks-in-chat, and rendering. For a local agent, the simplest first
  version does **not** need to reproduce private's outside-session plumbing; it can create its own threads.

## 4. Running pi/dsh as child processes of Dew

### Sandbox/signing

- `Config/Dew.entitlements:5-10` has only `allow-jit`, `allow-unsigned-executable-memory`,
  `disable-library-validation`, camera, audio-input, location. **No `com.apple.security.app-sandbox`**.
- `project.yml:71` sets `ENABLE_HARDENED_RUNTIME: NO`; local builds are ad-hoc signed (`project.yml:66-71`),
  release entitlements (`Config/Dew-Distribution.entitlements`) also lack app-sandbox and add
  keychain groups/passkeys. So spawning arbitrary user executables and piping stdin/stdout/stderr is
  allowed exactly as a normal non-sandboxed macOS app. CEF helpers do run with CEF sandbox
  (`project.yml:151`), unrelated to the app process.
- No XPC helper target exists: `project.yml` targets are DewCore/DewEngine/DewSync/DewUpdates/Dew/DewHarness/
  DewDockTile/DewCLI + five CEF `Dew Helper*` apps (`project.yml:135-162, 400-440`). `Sources/Helper` is
  CEF helper code. Adding a separate XPC helper would require `project.yml` + embedding/signing (and
  `scripts/embed-cef.sh`-style work); not needed for a first in-app runner. Reuse public process code.

### Existing process/I/O patterns

- Short command: `ProcessRun.run` (`DewCore/LocalProjects/LocalProject.swift:240-268`) — `Process`, `Pipe`,
  `readabilityHandler` appending to a lock-protected buffer, `terminationHandler` + semaphore timeout.
- Long-running dev servers: `DevServerProcess.spawn` (`DewCore/LocalProjects/DevServerProcess.swift:9-47`) uses
  `posix_spawn` with `/bin/sh -c`, own session/process group (`POSIX_SPAWN_SETSID`), stdin `/dev/null`,
  stdout/stderr appended to a 0600 log file; `ProcessTree`/group sweep for stop. `DevServers.swift`
  (`DewApp/LocalProjects`) spawns, tracks pid/start time, reads the log file incrementally (`read()` lines
  around 250-330), and renders lines via `DevServerOutput`/`DevServerLines` (`DevServerViews.swift:560-700`),
  coalescing updates once per run-loop turn. This is the closest existing "child output → native view"
  pattern, though it is one-way and file-based (no stdin).
- Login-shell environment: `LoginEnvironment.read` (`DevServerProcess.swift:185-235`) runs the user's shell
  (`-lic`) to recover PATH/nvm/Homebrew, writes to a temp file with a marker, strips shell bookkeeping;
  `LoginEnvironment.forServer` (237-250). `DewCommandInstall.loginShellVariables` / `DewConnectModel`
  use `DewRequest.connectVariables` for agent discovery (`DewConnectModel.swift:78-104`).
- Concurrency/isolation: app views/state are `@MainActor`; background work uses `Task.detached`/`DispatchQueue`
  and hops to main (`DispatchQueue.main.async { MainActor.assumeIsolated { ... } }`) — e.g. `DevServers.swift`,
  `AcknowledgementsPage.swift:95-105`. Swift 6 strict concurrency is on (`project.yml:49`); `@unchecked
  Sendable` boxes are used only for locked byte buffers (`LocalProject.swift:271-278`). For pi/dsh, a
  `@MainActor` run controller + a nonisolated stream reader that hops chunks to main (or an `AsyncStream`)
  fits the codebase.
- Long-lived duplex I/O (stdin + stdout streaming) is **not** currently used anywhere in public code; it
  would be new but straightforward `Process`/`Pipe`/`FileHandle` code. PTY (`openpty`/`forkpty`) is also not
  used; a TUI agent requiring a TTY would need new PTY plumbing or an agent headless/RPC mode.

### Reaching the running Dew from a spawned agent

- Public `dew` CLI is built as `DewCLI` and copied to `Dew.app/Contents/Helpers/dew` by
  `scripts/embed-cef.sh:73-84`; `DewCLI/main.swift:118-141` finds the enclosing app/profile. It talks to the
  app over a Unix socket (`Sources/DewShared/DewWire.swift:11-34`; `DewControlServer.swift:6-9`); target
  profile can be set with `--profile` or `DEW_PROFILE` (`DewCLI/main.swift:25,41,74; DewTarget.swift:22`).
- The existing outside-agent workflow therefore already gives pi/dsh page tools (`dew open/js/snapshot/...`,
  `dew mcp`) and user-consent dialogs (`AgentSwitchGate` / `AgentPermissions`). But:
  - The "Let agents control Dew" switch must be on (or the CLI asks the person), unless local agents get
    special identity/permission treatment.
  - Caller identity is resolved from the socket peer's process tree (`DewControlServer.swift:117`,
    `AgentIdentity.resolve`, `AgentIdentity.swift:5-10`). `KnownAgent.all` (`AgentIdentity.swift:248-270`)
    has Claude Code/Codex/Gemini/Grok/OpenCode/etc. but **not pi or dsh**. A `dew` child of pi/dsh spawned by
    Dew may resolve to the Dew app / unknown program, affecting asker naming, Agent access rows, and
    `isAgentsOwnProcess`/`fromAgent` policy (`DewCommands.swift:96-98`). Adding `KnownAgent` entries for
    pi/dsh (or a dedicated local-agent identity) would be needed for clean attribution/permissions.
  - Private `CommandLineExtras` adds `session`, `say`, `replies`, `cdp`, `picked`, `reply` and hub-session
    ownership (`CommandLineExtras.swift:16-78`). Public `dew` alone has no session/hub-thread commands, so
    making pi/dsh's pages appear in a thread's folder requires either implementing a subset of those hooks
    in the fork or using public `BrowserActions.openInAgentThread`/`placeInAgentThread` from our controller
    when the agent asks for a page (no automatic CLI→thread association without session plumbing).
- Spawn env: use the login shell env (so `pi`/`dsh` on PATH and credentials/model config work), add
  `Contents/Helpers` to PATH or call `dew` by absolute path, set `DEW_PROFILE`/`--profile` to the running
  instance's profile, and choose a working directory (likely a project folder from `LocalProjects`
  (`LocalProjects.swift`, `LocalProject.folder` at `DewCore/LocalProjects/LocalProject.swift:7-8`) or a
  chosen folder — product decision; coding agents need a cwd).
- Stopping: reuse process-group/session spawning and `ProcessTree`-style cleanup (`DevServerProcess.swift:49-180`)
  or simple `terminate()` + wait; handle app quit/logout/archive/delete via `AppCoreExtras` hooks
  (`savingRunningChats`/`terminating`/`letGo`) and `onAgentThreadsStopping`. Resource goal: start on demand,
  one process per active thread or per turn, idle timeout, no process for archived/idle chats, stop on
  quit; no private AI bundle/billing/telemetry loaded in a public fork.

### pi/dsh protocol unknowns [UNVERIFIED]

This research did not inspect pi/dsh's CLI/headless interface. A robust integration needs a structured
streaming mode (JSON/JSONL/RPC/ACP-like) with session resume and tool/permission events; plain terminal
output parsing is fragile. Check whether pi and dsh expose:
- non-interactive prompt mode with streamed structured events and multi-turn sessions;
- a way to pass MCP/CLI tools (e.g. `dew mcp` config) and to surface tool calls/approvals to the host;
- model/auth config location and env vars (so the app doesn't need API keys);
- exit/stop semantics and session IDs for persistence.
If only TUI/interactive mode exists, the fork needs a PTY + lightweight terminal/ANSI renderer, which is a
much larger UI effort. This is the biggest feasibility risk.

## 5. Constraints and conventions for adding code

- `AGENTS.md`: scope (upstream declines features; this is the user's fork so that constraint is a social
  one, not a technical blocker); edit `project.yml`, never generated `.xcodeproj`; AppKit only, **no
  SwiftUI**; follow file style; no reformatting; reuse `Sources/DewCore/DesignSystem` and `Sources/DewApp/UI`;
  plain short copy, no em dash, no ellipsis on labels/buttons.
- `HACKING.md:122-198`: Swift 6, two-space indent; strict concurrency (`project.yml:49`); no SwiftUI
  enforced by `make lint` and `scripts/check-no-swiftui.sh`; no localization framework found (UI strings are
  hardcoded English; `CFBundleDevelopmentRegion` en only); tests: `make test` selective, `make test
  UNIT_ALL=1` full, `make lint`, E2E via `scripts/run-e2e.sh`; E2E suites register themselves through
  `E2ESuiteProvider` subclasses discovered with `objc_enumerateClasses` (`Testing/Core/E2ESuite.swift:10-20,
  112-116`), harness built as `DewHarness` in Debug and excluded in Release (`project.yml:85-90, 344-372`).
- `scripts/lint.py` rules relevant to new AppKit UI: no system tooltips (Dew's own `ToolTip`); every
  pointer/click/drag handler needs its `// Pointer action:` comment (rule 2); button-style menus; keyboard-
  taking panels; no test switches; harness depth; no SwiftUI; clear-glass rules; Motion usage; right-panel
  rules; American spelling; accessibility; no em dash/ellipsis on labels. Run `make lint`; known findings
  live in `scripts/lint-known.txt`. `make test` runs lint first.
- `project.yml`: target sources are directory paths (`Sources/DewApp` line 253, `Sources/DewCore` line 167,
  `Sources/DewCLI` 446, `DewHarness` 355), so **new files under those directories are picked up by
  `xcodegen` automatically**; no project.yml change for new Swift files. New targets/helpers/entitlements
  do require `project.yml` + build/embed script changes. Basenames must be unique per target across
  `Sources/` and `Private/` (`docs/public-repo.md:7-8`), since both compile into one module.
  `# private-begin`/`# private-end` stanzas surround `Private/` sources; `make PUBLIC=1` strips them.
- `scripts/check-public-private.py` rule 18/20 as above; avoid naming private-only types or `Private/` paths
  beyond hook points in new comments/docs. `make lint` includes it.
- E2E/public tests: public already has unit tests for `AgentHubRows`, `AgentPanelMemory`, agent thread
  persistence, etc.; new behavior should extend these tables/tests. For UI, E2E suites can call actions
  directly rather than key presses (HACKING.md:184-187); `DEW_E2E_BACKGROUND=1` for background runs.
- No SwiftUI anywhere; use `NSView`, `StateObservation`, `DewType`, `EmbossedCard`, `Label`/`WrapLabel`,
  `SelectableText`, `DewMenuList`, etc. No new web views/terminals if avoidable (resource goal).
- Localization: none; strings are English in code. No need for `.strings` for an initial fork feature.

## 6. Recommended designs (pros/cons/effort) and risks

### Design A (recommended, phased): one extras object + shared native chat view, thread/hub routed

- Add `LocalAgentExtras` (new class; `AppExtras.object` fallback), conforming to `ShellExtras`,
  `SidebarExtras`, `AppCoreExtras` (and optionally `SettingsExtras`/`ChatFieldExtras`), plus a
  `LocalAgentController`/`LocalAgentRun` and shared `LocalAgentChatView` used by both panel and hub page.
  Implement `askDewPanel`, `agentPage`/`agentPageRoute`/`agentChat`, `hubRow`/`isHubRow`/`newHubChat`/
  `threadIcon`/`threadMark`; wire `onAgentThreadsStopping`/`agentThreadIsLive`/`onAgentThreadsLeft` and
  process cleanup. Use `.dewAgent` or new `.local` kind; transcript JSON in `AgentThread.transcript`.
- Phase 1: panel-only chat (Design B below) with pi/dsh process streaming. Phase 2: thread/hub routing
  (`newHubChat`, `hubRow`, `agentPage`, `agentPageRoute`) and thread creation on first send. Phase 3:
  agent picker (`DewMenuList`+`DewAgentChip`), settings, page/thread association via CLI/MCP, richer
  assistant rendering (markdown/code/tool cards), approvals.
- Pros: mirrors intended seams; reuses ~everything public (threads, sidebar, menus, archiving, bubbles,
  composer); native AppKit; supports both Ask Dew panel and Agent hub; no new web view. Cons: medium-large;
  must implement hub row views, picker, transcript/states, child-process lifecycle; gaps in rich rendering
  and outside-session integration. Effort: high (~1.5-2.5k LOC + tests) for full A; ~600-900 LOC for
  Phase 1+2 MVP. **Recommended.**

### Design B (fastest): right-panel native chat only (Ask Dew replacement)

- Implement only `ShellExtras.askDewPanel` (+ `openAskDew` optional) with a self-contained chat view and
  process runner; optional thread persistence via `AgentThread` and `AgentPanelMemory`; no hub page/rows.
  Agent picker in composer; spawn pi/dsh; store transcript per window/thread.
- Pros: smallest diff, earliest validation of pi/dsh streaming and UX; `.toggleAssistant` and side-home row
  already open it; no hub row/page/route work. Cons: no Agent hub/new chat/sidebar/thread persistence
  unless we also add model; `AppExtras.isPresent` still creates an empty hub (unless we split the gate);
  not the full "Agent hub" experience; hub routes remain blank. Effort: low-medium (~400-800 LOC).
  Good as Phase 1 of A.

### Design C (largest): full in-app agent runtime with in-process tools / session parity

- Add a local session layer so pi/dsh's pages land in their thread's hub folder, runs show in the hub and
  Ask Dew list, page questions/approvals render in chat, and tool calls/permissions are governed like
  Dew Agent (custom `CommandLineExtras` subset or a dedicated MCP/tool bridge plus `DewCommands` caller
  identity). Pros: closest to the official Ask Dew/Agent hub experience; pages/markers/permissions tied to
  chat. Cons: large effort; must design tool bridge, approval UX, navigation/privacy policy, identity;
  duplicate parts of private behavior; high risk without pi/dsh protocol certainty. Effort: very high;
  consider after A works. (Alternative "new side view type / new DewPage" chat is not recommended: it
  bypasses thread/hub model and touches public enums/persistence for little gain.)

### Minimum viable in-app chat (checklist)

1. `AppExtras` object non-nil, returning a chat view from `ShellExtras.askDewPanel` (and/or `agentPage`).
2. Native transcript view: list + `DewAgentPersonBubble` (person; assistant via `byAgent`/`caption` or a
   custom streaming bubble) + `ChatFieldBox`/`ComposerSendButton`, keyboard/focus handling, Stop.
3. Process runner for pi/dsh: spawn with login env (PATH, `DEW_PROFILE`), stream output, send follow-ups,
   stop/kill, settle on quit, surface errors (missing binary, auth, exit status).
4. Model persistence if threads wanted: `AgentThread` create/update via public `BrowserActions`/`library`;
   transcript JSON; set `lastMessageAt`/`lastActivityAt`/state; new-chat draft/first send.
5. Hub routing (if hub wanted): `SidebarExtras.newHubChat` + `hubRow` (at minimum New chat; headers/live wall
   for layout), `ShellExtras.agentPage` + `agentPageRoute`, optional `agentChat`; `ensureAgents` works via
   `isPresent`.
6. Agent picker: `DewMenuList`/`DewAgentChip` in composer/header; default in defaults, per-thread via
   `agentName`; pi/dsh icons.
7. Permissions: decide whether local agents use the existing "Let agents control Dew" + per-site cards
   (recommended; reuse public `dew` CLI/MCP) or bypass; add `KnownAgent` entries for pi/dsh if using CLI.
8. Tests: unit for transcript/settings/state; E2E for panel open/send/stop; lint clean.

### Riskiest unknowns

1. pi/dsh headless/streaming/session interface and approvals; without structured streaming, TUI/PTY parsing
   is fragile. **[UNVERIFIED — coordinate with pi/dsh research]**
2. Conversation/process model: one long-lived process per thread vs one-shot per message with session
   resume; resume/session ids; follow-up delivery; stop/cancel; concurrent threads; app quit/logout cleanup.
3. Rich assistant output: plain `DewAgentPersonBubble` is immutable text; streaming markdown/code blocks,
   ANSI/tool-call cards, diffs, and interactive permission prompts are not public chat components (would
   need new AppKit views). MVP should be plain text first.
4. Thread kind/state semantics and migration: `.dewAgent` mislabels/syncs, `.outside` is excluded by
   `AgentPanelMemory.isEmpty/isUnstartedHubChat`, new `.local` touches several public predicates and any
   private switches. New chat draft/liveness requires the model closures to be set before hub actions.
5. CLI identity/permissions/pages: `dew` child of a Dew-hosted pi/dsh may be named/authorized as an unknown
   program or app; "Let agents control Dew" switch is required for CLI-based actions; without session
   plumbing pages won't land in the thread's folder. If local agents bypass the switch, that's a security
  /product decision.
6. Working directory/auth for coding agents: which folder pi/dsh runs in (project folder vs home; reuse
   `LocalProjects`/folder picker), and how model credentials/config are found (login env, `pi`/`dsh`
   config). Product/UX gap.
7. `AppExtras.isPresent` side effects (hub creation, onboarding `aiOn`, copy/wording) and `DewExtras.core`
   staying nil (AI settings tab/commands/hosts); decide whether to split presence flags and whether to
   implement a core extras subset. `PrivateExpected`/`Private/` merge compatibility if using the reserved
   class name.
8. Resource goal: child Node/Bun agent processes plus browser pages can be heavy; need lifecycle/idle
   limits, no per-window duplicate agents, no private AI services/telemetry. The native AppKit chat itself
   is light.
9. Packaging/distribution: user's pi/dsh may be installed via bun/npm/Homebrew with shell-only PATH; dev vs
   release bundle IDs/profiles; if the official Dew is also installed, ensure the fork's `DEW_PROFILE` and
   data stay separate (dev build has its own bundle id/data root).

## 7. Quick file/line index

- Public/private docs: `docs/public-repo.md:3-30, 34-41, 59-69`.
- Extras lookup: `Sources/DewApp/App/AppExtras.swift:8-15`; `Sources/DewCore/Extras/DewExtras.swift:7-58`;
  `Sources/DewCLI/CLIExtras.swift:4-20`; `Sources/DewCore/Extras/ExtrasBag.swift:3-35`;
  `Sources/DewApp/App/Extras/PrivateExpected.swift:11-27`; `scripts/check-public-private.py` rules 18/20.
- Hook protocols: `Sources/DewApp/App/Extras/{AppChat,Shell,Sidebar,AppCore,Settings,ChatField,TopBar,...}Extras.swift`.
- Hub creation/gate: `AppServices.swift:509-514`; `BrowserLibrary.swift:300-322`; `DewPage.swift`/`DewPages.swift:12-15,39-48`.
- Hub rows: `AgentHubRows.swift:12-68,70-162`; `TabListRows.swift:140-143`; `SidebarCreateMenu.swift:390-397`.
- Agent page gap: `PageCard.swift:1338-1340,1347-1388`; `SideViews.swift:96-99`; `SideHome.swift:255-259`.
- Thread model/actions: `AgentThread.swift:11-130,185-264`; `BrowserActions+AgentThreads.swift:5-18,25-37,112-132,235-396`;
  `BrowserLibrary+AgentThreads.swift:96-141,145-154`; `BrowserActions.swift:122-132`; `BrowserLibrary.swift:102-114`.
- Menus/panel memory: `AgentHubChatMenu.swift:10-51`; `Menus.swift:211-217`; `AgentPanelMemory.swift:4-45,80-140`;
  `RightPanelState.swift:160-198`; `AppState.swift:360-365`.
- Chat atoms: `ChatPersonBubble.swift:4-19,48-60,99-102`; `ChatFieldBox.swift:4-13,40-44,151-213`;
  `ComposerSendButton.swift:1-30`; `DewAgentChip.swift:12-30,127,163`; `DewMenuList.swift:86-110,282`;
  `DewMenuItem.swift:11-40`; `AgentInsetCardWell.swift:10`; `AskDewPanel.swift:11-15,92-123`;
  `AppState+Backend.swift:67-72`.
- Process/sandbox: `Config/Dew.entitlements:5-10`; `Config/Dew-Distribution.entitlements`; `project.yml:49,66-71,135-162,400-440`;
  `LocalProject.swift:240-278`; `DevServerProcess.swift:9-47,185-250`; `DevServers.swift:1-12,97,228-250`;
  `DevServerViews.swift:560-700`; `DewCLI/main.swift:41,118-141`; `DewTarget.swift:22-26`; `embed-cef.sh:73-84`.
- Agent identity/CLI: `AgentIdentity.swift:5-40,248-270`; `DewControlServer.swift:6-9,117`; `DewCommands.swift:91-100,180-211`;
  `DewCommands+AgentHooks.swift:47-95`; `AgentSwitchGate.swift`; `DewConnectModel.swift:78-104`; `DewConnect.swift:13-56`.
- Build/lint/tests: `Makefile:30-40,82-130`; `HACKING.md:122-198`; `AGENTS.md`; `scripts/lint.py`; `scripts/check-public-private.py`;
  `project.yml:85-90,253-257,344-372`; `Testing/Core/E2ESuite.swift:10-20,112-116`; `scripts/run-e2e.sh`.
