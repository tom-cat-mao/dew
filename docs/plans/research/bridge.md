# Dew in-app agent bridge: tool, identity, permission and presence analysis

Task: task-3 (read-only research on `/Users/tomcat/dew`, public fork). Notes by teammate `bridge`.
Target topology per lead: a Dew built from this public fork spawns `pi` / `dsh` as children of Dew and uses them as the
backend of a native in-app chat (right-panel chat + Agent hub threads). Tool calls must reach Dew's browser tools, show
Dew's per-site permission cards, marker/Stop/takeover, and carry per-run identity ("pi"/"dsh", one run per chat).

Everything below was read from the public checkout at `46c51ef0f` unless marked **[INSTALLED-APP]** (read-only symbols/strings
from `/Applications/Dew.app` v0.0.277, private code) or **[WIP]** (a teammate's in-progress probe artifacts). Line numbers are
for this checkout.

---

## 1. TL;DR recommendation

1. **Do not rely on the shared profile socket as the authority for in-app runs.** Give each chat run an app-owned,
   loopback-only MCP endpoint (Streamable HTTP; pi 1.10's extension `pi.registerMcpServer` accepts an `McpServerConfig`
   that includes an HTTP `url` + `headers`, and dsh ACP's `session/new`/`session/resume` `mcpServers` advertise
   `mcpCapabilities.http: true`) that the app authenticates with a per-run credential and binds to the run record.
   Execute every tool call **in-process** through `DewCommands.handle(...)` under an explicit run identity, so
   `DewCaller`, `AgentPresence`, `AgentPermissions`, `AgentTakeover`, `ask-human` and thread/page placement all run
   through the same public paths. This avoids the outside agent "Allow agents" switch, avoids `client == "mcp"`
   outside-tool classification, avoids a helper process, and avoids resolving identity from process ancestry for the
   common case. Teammate notes **[WIP]** verified pi's MCP wiring over stdio (`registerMcpServer` with `command/args`),
   not yet HTTP; POC should validate HTTP (or we fall back to a per-run stdio bridge, see §5.3).
2. **Identity is a run record created at spawn, never derived from anything the agent sends.** Recommended identity:
   - `name` = `"pi"` / `"dsh"` (or product display name)
   - `key` = `"inapp:pi"` / `"inapp:dsh"` (stable, app-owned; grants filed under it; never signature/path-bound)
   - `kind` = `.agent` (or a new explicit `.inApp`), `sessionKind` = `.own`
   - `session` = the run's spawned process (`AgentSession(pid, started)`) — this is what "this session" lasts for
   - `run` = chat UUID (stable across the chat), `runTitle` = chat title
   - `signer` = nil (trusted built-in app agent; not an "unverified agent")
   Add a public `AgentIdentity.isInApp` marker (derived from the key prefix or a stored field) rather than reusing
   `key == "dewAgent"` (which would share Dew Agent's grants, "Dew" styling, and settings rows).
3. **Grant mapping**: agent-key is per agent type (`inapp:pi`, `inapp:dsh`); `session` is per chat run.
   - Allow once = one tool call.
   - "Allow this session" = this chat only, ending when the chat ends (close/stop/relaunch).
   - "Always allow" / every site = all chats of that agent type, stored in `agent-grants.json`, visible/removable in
     Settings › Agent access as "pi"/"dsh".
   - pi's recommended runtime is one process per live chat (`pi --mode rpc`), so `AgentSession(pid, started)` naturally
     identifies the chat. dsh's recommended runtime is one shared ACP process hosting many sessions, so **pid alone cannot
     identify a dsh chat**; either spawn one dsh process per chat (simpler, ~233 MB each) or add a chat-stable run scope
     to `AgentGrant`/`AgentPermissions` (e.g., `run` stored with session/once grants and checked for liveness). Do not
     silently make "this session" mean "until the shared dsh process exits" unless the product accepts it. **Open
     question; recommend chat-scoped grants.**
4. **Impersonation**: run identity comes only from the per-run endpoint/credential plus loopback peer-pid ancestry
   (peer PID must be the run's process or a descendant). Never treat `--session`, `DEW_SESSION`, `client`, env markers,
   argv, or request JSON as identity. Reject token-only connections from other processes. Bind loopback only, mode
   owner-only, throw the credential away when the run ends.
5. **Fallback/MVP** if HTTP MCP interop is delayed: reuse `dew mcp` + shared socket, add a run registry that maps the
   resolved peer's direct-child `AgentSession` (or ancestry) to a run, remap before `admitWhileOff` and permission checks,
   and exempt in-app runs from the outside-agent switch/policy. This is smaller but couples in-app agents to the outside
   switch, `client == "mcp"` rules and `dew` helper configuration.

The rest of this file gives the evidence, alternatives and precise touchpoints.

---

## 2. Control plane

### 2.1 Wire and socket

- `Sources/DewShared/DewWire.swift`
  - Socket name `dew.sock` inside the profile (`:11`); path computed per profile, with a temp fallback if >103 bytes
    (`:31-39`). Socket is owner-only (`chmod 0o600`, `DewControlServer.swift:53`), and each connection's peer UID must be
    the current user (`getpeereid`, `DewControlServer.swift:94-95`).
  - One JSON `DewRequest` line in; the app may send `DewStream` lines and `DewNotice` lines before the single
    `DewResponse` line (`DewWire.swift:125-197`). Framing lines are newline-terminated JSON; request read cap 32 MB
    (`DewControlServer.swift:104-112`).
  - `DewRequest` fields (`DewWire.swift:127-168`): `argv`, `cwd`, `json`, `timeout`, `client`, `environment` (only for
    `connect`/`disconnect`), `session` (`DEW_SESSION`), `sessionFromEnvironment`. `client == "mcp"` is the only client
    hint (`agentToolClient`, `:147`); it means "through `dew mcp`", not identity.
  - There is **no identity/caller hint** in the wire format. Identity is resolved from the socket peer in the app.
- `Sources/DewApp/Control/DewControlServer.swift`
  - Listens only while `Preferences.allowCommandLineControl` is on, or while `listensWhenOff()` is true so the app can
    ask "let agents use Dew?" (`:6-12, 29-45`).
  - At connect: peer PID from `LOCAL_PEERPID` (`:96-98`), then `AgentIdentity.resolve(peer:in:)` on a background queue
    (`:117`), before dispatch on the main actor (`:127-134`).
  - Hang-up cancels the running task (`:135-142`); this is how `dew mcp`/CLI cancellation stops a command.
  - Comment at `:11-12`: "Who connected is the app's to decide: the peer's pid (`LOCAL_PEERPID`) and its parents give the
    `AgentIdentity` each command runs for, never what the tool says." This is the core security invariant.
- Identity/task locals in `Sources/DewApp/Control/DewCommands.swift`
  - `caller` (`:88-93`), `fromAgent` (`:94-102`), `isDewAgentCall` (`:99-100`), `outsideAgentTool` (`:101-102`),
    `notice`/`stream`/`opensChat`/`threadPages` (`:103-110`).
  - `handle(_ request:caller:stream:notice:)` (`:142-157`): applies private `AppExtras.commandLine?.identity(for:)`
    (`:144`), sets task locals, calls `admitWhileOff` (`:149`), analytics (`:151`), then `handle(request)`.
  - `handleInShell` (`:175-226`): `request.client == "mcp"` sets `forAgentTool` (`:176-178`); parses `argv`; looks up
    command in `commands`/`aliases` (`:188-192`); `fromAgent` triggers `refuseForAgent` (`:207`); caller from private
    hook or `DewCaller(command:name, identity: caller)` (`:209-210`); private `admit` or public `checkNotStopped`/
    `checkNoOpenQuestion` (`:213-218`); `run(as:)` (`:222-225`).
  - `open` page placement (`:1293-1327`): sets `ensureAutomaticSession()` unless `--workspace`/`threadPages`; chooses
    `threadPages ?? sessionThreadPlacement`; workspace = named ?? thread.workspace ?? sessionWorkspace; `place(id)` after
    create; `hubSession`/`inSession` control whether the window switches (`:1302-1318`).
  - `navigate` placement (`:1340-1395`): uses `sessionWorkspace`, `sessionThreadPages()`, `ownThreadPages()`,
    `sessionThreadPlacement`; no-session/no-open creates a page in `session` and calls `placement?.place(id)`.
- CLI:
  - `Sources/DewCLI/main.swift`: options `--profile`, `--app`, `--session`, `--json`, `--timeout`, `--no-launch`
    (`:9-31`, parsing `:40-106`); `--session`/`DEW_SESSION` are sent only as `DewRequest.session` (`:86-88, 270`), not
    identity. Tool notices go to stderr, streams to stdout (`:264-279`).
  - `Sources/DewCLI/DewTarget.swift`: socket connect (`:51-58`), request/response (`:62-101`), launch/launch rules
    (`:105-191`), default switch text (`:16-20`). If Dew is closed and the switch is off, it refuses rather than asking
    (`:24-30, 156-190`).
- MCP:
  - `Sources/DewCLI/MCP.swift`: `dew mcp` stdio server; `CatalogSource` gets the app's catalog over the socket or from
    the saved `dew-catalog.json` (`:22-53`); calls run concurrently (`:72-113`); cancellation closes the socket
    (`:79-81`); text/notice framing (`:4-20`).
  - `Sources/DewShared/DewMCP.swift` (`DewMCPServer`, compiled into both DewCore and `dew`): one MCP tool per catalog
    command with `isTool` (`:204-212`); tool schema built from usage lines (`:217-330`); `tools/call` maps arguments to
    `argv`, sends `DewRequest.fromTool(..., client: DewRequest.agentToolClient)` (`:383-400`); result text/images/
    progress (`:400-500`); cancel (`:547-574`); `dew mcp --config` text (`:577-625`); cancellation handle (`:627-654`).
  - `Sources/DewApp/Control/DewCommands+Catalog.swift`: catalog is built from `Self.commands` (`:134-145`) and saved only
    when `AppExtras.commandLine != nil` (`:147-160`), which is false in a stock public build (so public `dew mcp` fetches
    `catalog` from the running app; `catalog` is answered while the outside switch is off,
    `AgentSwitchGate.swift:14-18`).
- Command surface (public): `DewCommands.swift:790+` has 52 commands: `help version status windows workspaces tabs tab
  open go navigate back forward reload wait close commands run press settings shortcuts buttons symbol setup history hints
  batch catalog skill connect disconnect js text html snapshot elements click select type key scroll tools dialog project
  console network screenshot ui modal ask-human point focus quit`. Private `CommandLineExtras` adds session/server
  commands (`session`, `say`, `replies`, `cdp`, `picked`, `reply`) — see `Sources/DewApp/App/Extras/CommandLineExtras.swift:11-13`.
  Command groups: navigation/pages; page reading (`snapshot`, `elements`, `text`, `html`, `js`, `console`, `network`,
  `screenshot`, `tools`); page interaction (`click`, `select`, `type`, `key`, `scroll`, `point`); Dew UI (`ui`, `run`,
  `press`, `modal`, `dialog`, `buttons`, `symbol`, `focus`); questions (`ask-human`, `dialog ask`); setup/connect
  (`connect`, `disconnect`, `skill`, `catalog`); batch. `notAgentTools` hides `help`, `catalog`, `skill`, `connect`,
  `disconnect`, `quit`, `focus`, `reply` from MCP (`DewCommands+Catalog.swift:10`); `notToolOptions` hides `--follow`,
  `--output` (`:126-129`); image commands `screenshot`, `symbol` (`:131-132`).

### 2.2 Identity resolution and security

- `Sources/DewCore/Control/AgentIdentity.swift`
  - `Kind`: `.agent` (known agent), `.app` (no agent; the app that ran it), `.unknown` (`:11-18`).
  - `key`: durable agent key (`cmd:…`, `app:…`, `exe:…`) for grants (`:20-27`); `AgentIdentity.dewAgentKey = "dewAgent"` and
    `dewAgent` identity = name "Dew Agent", key `dewAgent`, kind `.app`, sessionKind `.own`, session = Dew's own process
    (`:28-43`).
  - `run`/`runTitle`: one run inside a process (a Dew Agent chat); grants stay the agent's (`:55-60`). `run` is what
    `AgentPermissions` uses to tie a question to a chat (`AgentPermissions.swift:23, 40-45, 265`).
  - `KnownAgent.all` (`:246-277`): claude-code, codex, gemini-cli, grok, cursor, copilot, opencode, amp, aider, goose,
    qwen-code, cline, droid, openclaw, hermes-agent, claude, chatgpt, windsurf, kiro. **No pi, no dsh.**
  - `resolve(peer:in:)` (`:439-569`):
    - walks parent chain (up to 64) from the peer (`:442-453`), skipping the `dew` tool itself (`:484-485`);
    - first known agent (by app or executable/script match) wins; otherwise first process with an app bundle
      (`:542-555`); otherwise outermost program (`:557-568`);
    - for an app, "session" is the process the app started on the way to the peer (`session(below:from:in:)`, `:686-690`),
      and `sessionKind` is `.started`; for an agent found by its own process, `.own`;
    - for an agent app that runs others (`runsOthers`), session is what the app started (`:509-514`).
  - Consequences for a Dew-spawned child: with pi/dsh unknown, a `dew`/`dew mcp` descendant resolves through the
    child to **Dew.app** → identity name "Dew", key `app:<bundle>@team` (or path if unsigned), kind `.app`,
    `session` = the process directly below Dew (the spawned child if spawned directly), `sessionKind` = `.started`.
    It is *not* `dewAgent` (name "Dew Agent", key `dewAgent`, session = Dew's pid).
  - `AgentIdentity.appKey` (`:599-610`) binds an app key to code signature/team; `isAgentsOwnProcess` (`:629-633`) is
    true for a known agent's own process (not `.app`); `isUnverifiedAgent` (`:621-624`) only for `cmd:` keys.
  - `resolve(appleEventSender:in:)` (`:571-597`) is used by AppleScript and feeds the in-process path.
- `Sources/DewCore/Control/LiveProcessTable.swift` (`:6-9`): libproc + `KERN_PROCARGS2` parent/path/signature data used by
  resolution. This is also why env/argv is readable by same-user processes and must not be treated as a secret identity.
- `Sources/DewApp/Control/DewCaller.swift`:
  - `DewCaller.current` task-local (`:8-9`); identity (`:47-48`); `process` = run key from `AgentIdentity`
    (`:49-51`, `processKey` = `key[~run]#pid-started`, `:82-86`); `linkedProcess` only for `.agent` (`:53-55`);
    `key`/`startKey`/`allKeys` for Stop (`:56-65`); `label` = session title, else `"<name> · <runTitle>"`, else name
    (`:70-75`); `isDewAgent` (`:76-78, 88-94`); `getsAutomaticSession` (`:79-80`).
  - Stop key for a recognisable agent is `AgentCallerKey.agent(processKey)`; if a session exists, `.session(id)` is also
    in `allKeys` (`:60-65`).
- `Sources/DewCore/Control/AgentCallerKey.swift:1-21`: Stop/panel key = session (if any), else agent run, else anonymous.
- `Sources/DewCore/Control/AgentGrants.swift`:
  - `AgentSite` / `AgentGrant` scopes: `.always`, `.session(AgentSession)`, `.once(AgentSession, until)`; keys per site/tools/
    workspace/every-site (`:1-236`); `applies` requires same `agentKey` and same session for session/once grants
    (`:230-235`); `isCurrent` checks `isAlive(session)` (`:221-228`).
  - `AgentGrantStore.access(for:site:kind:)`: deny wins; then allow in force; then late once; else ask (`:332-349`).
    Password-manager pages and unverified `cmd:` agents never get every-site (`:341-343`).
  - `record` replaces earlier grants for same agent/target/session (`:358-368`); `prune` drops non-current grants
    (`:405-411`); `byAgent` names rows using `KnownAgent.name(forKey:) ?? latest.agentName` (`:413-434`).
  - Legacy command answers: `:183-195` (comment on line 186) notes an agent key with no current caller "but a run Dew
    started itself"; this is the existing precedent that Dew-started runs can use stable agent keys + per-run identity.
  - `hasDewAgentAnswers` (`:328-330`) special-cases `dewAgent` for Settings visibility when the switch is off.
- `Sources/DewCore/Control/AgentSwitchGate.swift`: outside-agent switch decisions and quiet period (`:3-18, 68-83`);
  `answeredWhileOff` includes `help`, `version`, `catalog`, `catalogue` (`:14-18`).
- `Sources/DewApp/Control/DewCommands+Switch.swift:9-53`: refuses while switch off, asking `permissions.askToTurnOn(for:
  caller)`; messages name `AgentSwitchText.place` and the agent.
- `Sources/DewApp/Control/DewCommands+Permissions.swift`:
  - `requireAgentAccess(to:for:)` (`:19-57`) asks per site, re-checks if site changes; `requireAgentAccess(toSite:for:)`
    (`:116-162`) is the core. **Hard invariant**: a caller is required (`Self.caller`), else refused (`:120-122`).
  - notice + ask thread (`:123-137`), `AgentInput.outside` while waiting (`:136`), `automaticRead` / `dewAgentRefusal`
    private hooks (`:134-143`), refusals exit codes 7/8 (`:144-161`), `askThread()` private hook (`:164-168`).
  - `refusePageForOutsideAgent` (`:109-114`) blocks `file://` and extension-management pages for outside agents only;
    `DewAgentPolicy.pageRefusal` (`DewAgentPolicy.swift:164-170`).
  - `requireAgentAccess(toQuestion:)` (`:171-358`) for answering page prompts; full-access refusal etc.
- `Sources/DewApp/Control/DewCommands+Catalog.swift:24-46`: `refuseForAgent` applies to `fromAgent`:
  - MCP-only restrictions: `notAgentTools`, pasting clipboard, screenshot output path, `-o` output.
  - `settings set/remove` requires Full access (`OutsideAgentAccess.Held.settings`).
- `Sources/DewCore/Control/DewAgentPolicy.swift`:
  - Person-only commands/settings (`:3-52`); outside-agent held actions (settings, permission answers, certificate warning,
    cookies) behind Full access (`:55-120`); files/extension pages refused to outside agents (`:112-170`); other-app links
    through MCP refused/asked (`:180-186`); `settings` never changed from `dew` for command-line/full-access (`:101-103,
    188-194`).
- `Sources/DewApp/Control/DewCommands.swift`: `fromAgent = forAgentTool || caller?.isAgentsOwnProcess == true` (`:94-102`);
  `isDewAgentCall` is only `key == "dewAgent"`; `outsideAgentTool = forAgentTool && !isDewAgentCall` (`:101-102`).
- `Sources/DewApp/Agents/AgentDialog.swift` (permission card words):
  - `asker`: Dew Agent shown by name; `.agent` → name; `.app` → "A program in <app>"; `.unknown` → "An unknown program"
    (`:57-70`).
  - `sessionText`: only for `.unknown` own process ("Lasts while this process runs"); normal agents show no extra line
    (`:72-76`).
  - `allowTitle` (`:26-37`): once "Allow once"; session "Allow this session"; always "Always allow" (every-site variants);
    Dew Agent special case "Allow" / tooltip "Until Dew quits".
  - `AgentPermissionModalView.lengths` (`:16-20`), dropdown scopes ("This site"/"Every site", `:247-253`), `NeedsYouCards`
    uses same words (`NeedsYouCards.swift:960-1004`).
  - `AgentAccessText.swift`: settings row naming/descriptions (`:21-85`); `AgentSwitchText` (`:99-105`).
  - `AgentsSettings.swift`: outside agents settings group, switch, Pause/Allow, Full access, Agent access link (`:13-137`).
- `Sources/DewApp/Control/AgentPermissions.swift`:
  - `asks`/wait limits: `waitLimit = 60` (under Claude Code's 2 min tool limit), `openWithoutWaiters = 120`,
    `lateOnceLasts = 600` (`:127-135`); tests/dev copies may not ask (`:138-140`).
  - `isDewAgent` = `agent.key == AgentIdentity.dewAgentKey` (`:226-228`); duration/limit text (`:262-265`); question
    `callID` (`:410-415`); wait has **no time limit for Dew Agent**, 60 s otherwise (`:458-485`); questions close
    immediately when the run stops for Dew Agent/file questions (`:494-505`).
  - `allowsLastingAnswers`/`allowsEverySite` (`:74-87`): lasting answers need a process (`sessionKind != .none`), not
    updated (`signer != .changed`), known site; every-site also requires not unverified and not password manager.
  - `answer`/`record` (`:270-309`): `.session` grant stores `agent.session`; `.always` no session; `.once` stores session
    + 10-min expiry; deny is a session-scoped grant when lasting; `answerWithoutQuestion` for shared cards; `settleCovered`.
  - `askToTurnOn` (`:339-350`), answer (`:352-361`), `askToGiveFiles` (`:382-406`).
- `Sources/DewApp/AppDelegate.swift:2354-2425` (`startCommandLineControl`): creates `DewCommands`, `AgentGrantStore`
  (sealed, isAlive via `LiveProcessTable`), `AgentPermissions` (asks normally true), wires present/withdraw/thread hooks
  (`:2384-2406`), installs command gate for `dew run`/`press` full access (`:2371-2373`), creates `DewControlServer`
  (`:2407-2413`), `onStop` stops page watchers and private commandLineStopped (`:2414-2418`), starts listening, saves
  catalog and skill (`:2419-2427`).

### 2.3 Presence, Stop, takeover, questions

- `Sources/DewApp/Control/AgentPresence.swift`:
  - Markers `marks`/`popupMarks` (`:76-86`); agents list (`:157-175`); links session↔run (`:177-193`); stopped keys and
    `related` (`:184-199`).
  - `began` (`:201-212`), `touched` (`:214-234`), `finished` (`:236-247`), `removeMarkLater` (`:294-305`), `pages(of:)`
    (`:307-310`), `withMarkersHidden` (`:312-318`).
  - Stop (`:320-372`): `stopped.insert(key)`; cancels running command tasks via stoppers; resolves open questions
    `.withdrawn`; clears markers/cursors/pointings/UIPoint; stops takeovers; notifies `stopObservers` (public hook,
    `:325-327, 330`). `resume` clears stopped keys (`:344-347`). `forget` removes a session and its linked runs
    (`:349-372`).
  - Questions (`:374-430`): page banner question state keyed by tab, run key preserved; `answerByPerson` only;
    `resolve` resumes waiting command; typed answer validation hook (`:402-416`).
- `Sources/DewCore/Control/AgentTakeover.swift:1-22, 45-199`: pure takeover state machine: watch starts on agent input
  command, person's pointer movement/click/scroll/keys pauses, next agent command waits until Resume/pointer leave;
  `stopped(keys)` ends pauses; `left`/`expire`.
- `Sources/DewApp/Control/AgentPresence+Takeover.swift`: `agentActing` registers watch (`:47-60`), waits while paused
  (`:76-83`), person input/pointer handlers (`:125-180`), stop clears takeovers (`:172-178`).
- `Sources/DewApp/Control/DewCommands+AgentHooks.swift`:
  - `installPresenceHooks` (`:49-69`): `showPage`, `pageIsOpen`, menu-bar `AgentStatusItem` (not dev/test).
  - `checkNotStopped` (`:71-75`): exit 10 for stopped callers, except `allowedWhileStopped` (help/version/status/catalog).
  - `checkNoOpenQuestion` (`:77-92`): refuses `ui`/`press`/`picked` while a page question or Dew Agent card is open.
  - `markedRun` (`:107-128`): `DewCaller.current`, `presence.began(startKey, label, color, id, stop:)`; Stop cancels
    current script execution (`Runtime.terminateExecution`), cancels task, answers exit 10; `presence.finished`.
  - `run(as:)` (`:99-105`): private `agents.run` if present, else `markedRun`.
  - Session hooks (`:133-173`) all forward to `AppExtras.commandLine` and are nil/no-op in public build.
- `Sources/DewApp/Control/DewCommands+AskHuman.swift`: asks on a page (`:12-49`), notices to the agent every 20 s
  (`:84-96`), thread questions via private hooks (`:101-120`), notification/needs-you handling (`:106-124`), caller label
  (`:22, 115`), timeout default 600 s (`:21`). `AgentPresence.ask` banner.
- `Sources/DewApp/Control/DewCommands+Point.swift:385-401`: pointings end on Stop.
- `Sources/DewApp/Shell/AgentPageOverlay.swift:555-562`, `AgentEdgeGlows.swift:69`, `AgentAskIcon.swift:14-23`,
  `NeedsYouCards.swift:971` and `DewCommands+UIPoint.swift:53`: `DewCaller.isDewAgent` gets special purple Dew presentation
  ("● fix login · Claude Code | Stop" label etc.).
- `Sources/DewCore/Control/AgentInput.swift`: agent UI input marked as agent (`during`/`outside`/`handling`); controls
  person-only; outsideAgent flag for policy (`:1-126`).

### 2.4 Private hook seams (what the private build adds; public build runs without)

- `Sources/DewApp/App/Extras/CommandLineExtras.swift:11-78` (`AppExtras.commandLine`): installs hooks on `DewCommands`;
  adds private commands/aliases; maps `identity(for:)` (e.g., an agent run Dew started), builds caller with sessions,
  refuses stopped agents/open questions (`admit`), runs command as caller (`run`), agentRun, sessions/automatic session,
  ownCopy, page touch/refusal, ask thread/note questions. This is the exact seam that makes outside agents have sessions,
  copies, hub threads and in-chat asks in the private build.
- `Sources/DewApp/App/Extras/CommandLineStartExtras.swift:11-30`: private startup for agents' files, restart continuation,
  thread ask presentation (`openThreadAsk`, `threadAskClosed`, `placeAsk`, `askClosed`), stop.
- `Sources/DewApp/App/Extras/AppChatExtras.swift:8-61`: Dew Agent chat, hub, jobs, multi-Mac asks, AI actions.
- `Sources/DewApp/Scripting/DewScripting.swift:62-71, 121-180`: existing **public** in-process command path. AppleScript
  sender resolves identity (`resolve(appleEventSender:in:)`), then calls
  `commands.handle(DewRequest(argv:cwd:json:), caller: caller, stream: { _ in }, notice: { _ in })` (line 139) and treats
  it exactly like the socket (permission cards, Stop, notices). This is the template for an in-app run bridge.
- `Sources/DewCore/Model/AgentThread.swift`: public thread record kinds are only `.dewAgent` and `.outside` (`:13-28`,
  comment "Dew Agent today, outside agents through `dew` later"); fields include `agentName`, `title`, `sessionID`,
  `externalConversationID`, `tabID`, `folderID`, `runID`, `pendingRequest`, `transcript` (`:51-108`). A new in-app pi/dsh
  chat can be stored as `.outside` or a new kind in the fork, but the public model already supports per-thread title/tab/
  folder/state.
- **[INSTALLED-APP]** `/Applications/Dew.app` v0.0.277 (read-only symbols/strings; private source unavailable to this
  checkout) already contains private prior art which is useful to mirror:
  - Private DewCore source names in the binary include `DewCore/AgentRun.swift`, `AgentRunResume.swift`, `ClaudeBridge.swift`,
    `CodexBridge.swift`, `DewAgentToolbox*.swift`, `AgentThreads.swift`, `OutsideAgentPlace.swift`, etc.
  - Symbols: `AgentRun.init(agent:folder:resuming:openingNote:)`,
    `AgentRun.launch(program:arguments:environment:mcpServers:bridge:)`,
    `AgentRun.connect(peer:stop:mcpServers:)`, `AgentKind.Native/Program`,
    `AgentBridgeKind.arguments(mcpServers:resuming:sessionID:effort:readable:)`,
    `JSONRPCPeer`, `AgentProcess`, `AgentTranscript`, `LoopbackPeer.pid(localPort:remotePort:excluding:)`,
    `OutsideBindingEvidence.gather(pid:agents:t3:parents:environment:folder:)`.
  - This shows the private build already spawns agents as children and bridges them (with MCP servers, transcripts,
    loopback peer-pid binding and run resume). It is **not** source we can call from the public fork; treat as design
    validation only (uncertainty: installed version may be ahead of the fork).
- **[WIP]** Teammate `pi-dsh` findings (`/tmp/dew-research/pidsh.md`, 23:00) that constrain this design:
  - pi 1.10.0: best surface `pi --mode rpc` (long-lived JSONL stdin/stdout, one process per session/chat; token deltas,
    tool lifecycle, steer/abort, session resume); no ACP. A Dew-loaded extension (`-e`) can register an MCP server
    (`registerMcpServer`, stdio or HTTP per `mcp-config-schema.d.ts`; verified over stdio, `mcp__dew__echo` appears with
    `-e builtin:mcp`), inspect/gate `tool_call`, and ask via `ctx.ui.*` (becomes `extension_ui_request` in RPC). Pi has
    no built-in core-tool approval.
  - dsh 0.3.0-rc.2: best surface ACP v1 (`dsh --profile acp`), one shared process can host many sessions; `session/new`/
    `session/resume` take per-session `mcpServers` (stdio or HTTP; `mcpCapabilities.http: true`), `session/cancel`,
    `session/list|resume|close`; dsh's own tool approvals arrive as `session/request_permission`. No transcript replay on
    resume. `DSH_PERMISSION_MODE` tiers; MCP mounts fail session creation if broken.
  - Recommended runtimes: `PiRpcRuntime` (one process per chat, idle-reaped) and `DshAcpRuntime` (one shared process per
    permission tier, one ACP session per chat), reusing Dew's `dew mcp` server or an in-app bridge. The shared dsh
    process is why grant session scope must be chat-scoped, not merely pid-scoped (see §5.5).
- **[WIP]** Teammate `dew-arch` findings (`/tmp/dew-research/arch.md`): the native chat surface is new public UI through
  `AppExtras.shell` (`ShellExtras.askDewPanel`, `agentPage`, `agentPageRoute`, `agentChat`), hub rows through
  `SidebarExtras`, and lifecycle hooks on the public model: `BrowserActions.onAgentThreadsStopping`,
  `agentThreadIsLive`, `BrowserLibrary.onAgentThreadsLeft`/`agentThreadIsLive`, `agentThreadsLeftObservers`; page
  placement via public `openAgentThread`/`openAgentThreadChat`/`promoteAgentThread`/`placeInAgentThread`/
  `openInAgentThread`; `AgentThread.Kind` choices `.dewAgent`/`.outside`/new `.local` (trade-offs in that file). Bridge
  should set `threadID`/`folderID` and `ThreadPages`, and register stop/cleanup with those hooks.

---

## 3. What breaks if Dew simply spawns pi/dsh

Assume app spawns `pi` (or `dsh`), which spawns `dew mcp` (MCP stdio) and connects over the shared profile socket.

- **Identity**: pi/dsh are not in `KnownAgent.all`. `AgentIdentity.resolve` skips `dew`, skips pi, finds Dew.app, and
  returns:
  - name = "Dew" (the app), key = `app:com.dewbrowser.macos@<team>`, kind `.app`, session = the spawned child (if spawned
    directly; or a wrapper shell if not), sessionKind `.started`.
  - Permission cards would read "A program in Dew wants to control github.com" (`AgentDialog.swift:63-69`); Settings ›
    Agent access would list "Dew"; grants would be filed under the Dew app key, shared by every child of Dew.
  - `isDewAgentCall` false; `isDewAgent` false. If the call came via `dew mcp`, `forAgentTool`/`fromAgent` are true, so
    outside-agent rules apply; if identity is `.app` and not known agent, `isAgentsOwnProcess` false, so an agent's shell
    `dew` isn't held to agent rules. `fromAgent` true only for MCP.
  - `AgentPermissions.wait` uses the 60 s outside-agent limit (Dew Agent has none); a question waiting on the person can
    time out while the in-app chat sits there. Question closure after run stop also behaves as outside agent.
  - No `run`/`runTitle`: multiple pi/dsh chats of the same app all appear as "Dew"; marking/Stop keys are per child but
    labels are identical; `AgentPermissions` questions can't be tied to a chat (`threadID`/`run` absent); Settings rows
    and "Ask again" semantics are app-wide.
- **Presence/Stop**: the public `markedRun` path still gives per-process markers, panel rows, Stop and takeover (if calls
  go through `DewCommands.handle`), but:
  - no per-chat label (`"pi · <chat>"`) unless identity has `run`/`runTitle`;
  - Stop does not kill or cancel the agent's turn; it only cancels the current tool command and denies later commands.
    The process may keep generating and calling tools; a run manager/observer is needed to interrupt pi/dsh and clean up.
  - `AgentPresence.stopObservers` and `forget` exist for this (`AgentPresence.swift:325-327, 349-372`), but nothing
    registers in-app runs there yet.
- **Permissions**: `AgentGrants` will record by app key or by `cmd:pi` (if pi is added to `KnownAgent`), not a stable
  in-app key:
  - Adding pi/dsh to `KnownAgent` as npm/Bun commands gives `cmd:pi@<signer>` or `cmd:pi@<place>` keys; they are likely
    "unverified" (interpreter signature isn't the agent's), so every-site is disabled and the card adds "Dew can't confirm
    this is pi…" (`AgentDialog.swift:80-93`; `AgentIdentity.swift:621-624`; `AgentGrants.swift:330-343`). Keys can change
    on upgrade/path change.
  - Without a per-run session, "For this session" lasts until the app process ends (if session = Dew) or per child (if
    session = child); with the default app resolution session is `.started` = direct child, so session grants at least
    expire with child. But grants are not separated per agent type.
- **Sessions/copies/threads**: in the private build, `CommandLineExtras` gives outside agents automatic session workspaces
  and default page copies (`AgentPageCopy`), and routes asks to sessions; the public fork lacks these hooks, so commands
  run on pages in front and ask in the front window. If the fork adds hub-thread/session infrastructure, in-app agents
  must be explicitly excluded from outside-agent copies/automatic sessions and instead use their chat placement.
- **Switch**: the shared socket only listens when "Let agents control Dew" is on (or for asking). In-app agents are not
  outside agents; requiring the outside switch just to let the in-app chat read a page is confusing, and the ask would
  name the wrong agent/app. A dedicated in-app bridge or an explicit in-app exemption is needed.

---

## 4. Options compared

| | (a) `dew mcp` on shared socket (no hints) | (b) app-hosted per-run MCP server (HTTP or socket) | (c) direct in-process bridge | (d) extend protocol with token/caller |
|---|---|---|---|---|
| Per-run identity | Only via new app-side run registry + peer ancestry mapping; otherwise "Dew"/`cmd:pi`; client has no hint today (`DewWire.swift:127-168`; `DEW_SESSION` only session) | Explicit: endpoint/credential maps to run record; constructed identity, no ancestry needed for main path | Explicit synthetic `AgentIdentity` passed to `DewCommands.handle`; strongest/simplest identity | Explicit token → run map, but token is a bearer capability; ancestry should also be checked |
| Impersonation | Cannot forge parent chain; other local processes get normal identity; need registry mapping by child session/ancestry; shared socket accepts any same-user process | Per-run token + peer ancestry (loopback PID in run subtree); reject token-only; no shared socket surface | No network/socket tool surface at all; only app's adapter invokes commands; other processes can't impersonate | Token could be read from env/config by another same-user process; require ancestry or strong secret handling |
| Permission UX | Existing `AgentPermissions` cards work, but card shows "Dew"/`cmd:pi` unless remapped; 60 s limit; outside switch may gate | Cards show "pi"/"dsh" naturally; in-app wait semantics / chat placement can be explicit; bypass outside switch | Same, easiest to route questions into chat and customize | Same as (b) |
| Per-run attribution | Need remap before `admitWhileOff`/permission; `DewCaller` constructed after | Clean; run ID/chat ID supplied to identity; `runTitle`/chat; page placement task-local | Cleanest: caller + threadPages + notice/stream passed directly | Clean |
| Concurrency | Each tool call opens a socket; fine; Stop cancels per task; MCP helper cancellation closes socket | Each request mapped to run; direct Task cancel; multiple runs/endpoints naturally isolated | Direct Task cancel; shared `DewCommands` main actor | Similar to (a)/(b) |
| Artifacts/screenshots | `DewMCPServer` handles image results and output window; `-o` refused via MCP | Reuse `DewMCPServer` result handling; can also attach images to chat | Must reuse/duplicate MCP result conversion (DewMCPServer internal helpers not public; can use public `handle`) | Same as (a) |
| `ask-human` | Page banner/needs-you; notices progress; in-chat asks need thread/chat routing | Same; can pass `threadID`/present hook into chat; no 60 s wait | Same; easiest direct chat sink | Same |
| Takeover/Stop | Works if commands go through `DewCommands.handle`; Stop requires run manager to interrupt agent and clean up | Same; plus run stop can cancel bridge tasks and close endpoint | Same; direct cancellation | Same |
| Auto session / thread placement | Needs `ThreadPages`/session provider; otherwise pages in front; copies if private | Explicit task-local `ThreadPages` per run; clean hub/right-panel placement | Explicit; easiest | Same |
| Testability | Existing `DewMCPTests`/`DewControlTests`; new registry tests; E2E with real `dew mcp` | Need HTTP transport tests + MCP tests; reusable `DewMCPServer`; mock in-process backend | Unit-testable pure adapter; depends on pi/dsh SDK/RPC | Protocol tests + token tests |
| Effort | Low–medium: registry, remap, policy flags, Stop observer; no MCP/transport code | Medium–high: HTTP MCP server (or socket + stdio proxy), config injection, auth, lifecycle | Low if pi/dsh expose in-process tools; otherwise impossible | Medium: wire/CLI/token lifecycle + auth; still needs policy work |
| Main risk | Wrong/ambiguous identity; outside switch coupling; `forAgentTool` classification; `dew mcp` catalog saved-file quirk in public build | Streamable HTTP interop and MCP session/SSE/cancel details; config injection into pi/dsh; listener lifecycle | pi/dsh support in-process custom tools not confirmed; otherwise more adapter work | Token leakage; protocol/version complexity; doesn't solve UX by itself |

**Why HTTP in-app MCP (option b) is preferred over `dew` CLI token:**
- Both pi 1.10 and dsh 0.3.0-rc.2 support MCP **Streamable HTTP with headers** (pi
  `mcp-config-schema.d.ts` exposes `McpHttpServerEntry` with `url`/`headers`, and the extension example at
  `extensions/types.d.ts:1469-1471` registers a `url` server; dsh `dsh-mcp-client/lib/types/transport.js:9,38` uses
  `StreamableHTTPClientTransport` with `headers`; dsh ACP advertises `mcpCapabilities.http: true`). Neither needs a
  helper executable or shared profile socket. Injection points are agent-native: pi extension `registerMcpServer`
  (loaded with `-e`), dsh ACP `session/new`/`session/resume` `mcpServers`.
- Identity can be fixed at the transport boundary: per-run URL/token -> run record -> `AgentIdentity`; no reliance on
  `dew` CLI process tree, and no exposure of the profile socket to the in-app path.
- Tool calls execute in-process with explicit caller/thread context; no `forAgentTool`/outside switch; Stop/takeover/
  permissions use public `DewCommands` paths directly, and cancellation is Task cancellation rather than closing a
  subprocess connection.
- `DewMCPServer` (public, in `DewShared`, linked into DewCore) already implements the MCP tool catalog/argv/result logic;
  only the HTTP transport and main-actor backend bridge are new. Reuse rather than reimplement.
- **Teammate caveat [WIP]**: `pi-dsh` already verified pi MCP wiring over stdio via `pi.registerMcpServer("dew", {
  command, args })` and recommended reusing the existing `dew mcp` server for browser tools; HTTP is unverified in
  pi/dsh yet. If the POC finds HTTP MCP awkward (or wants to reuse `dew mcp`), use a per-run stdio bridge: still host
  the MCP backend in the app per run, but put a tiny helper (`dew in-app-mcp` or `dew mcp` pointed at a per-run socket)
  in front of it. Do not drop the per-run credential/ancestry check when using stdio; a raw shared-profile-socket
  `dew mcp` should be the last fallback.

**Why not rely on `dew mcp` alone:** it is a good fallback and useful for outside agents; but for in-app chat it forces
the outside switch/policy, lacks per-run identity, and makes the bridge depend on pi/dsh spawning the `dew` helper and
on process-chain resolution. Use it only as an MVP fallback.

**Why not token-only on `DewRequest`:** the existing security model explicitly never trusts client-asserted identity
(`DewControlServer.swift:11-12`, `DewRequest` has no identity). A token in env/argv is readable by same-user processes via
`KERN_PROCARGS2` and would let any local process impersonate the run. If added, it must be combined with process ancestry
and per-run scoping; HTTP loopback token + peer PID ancestry is cleaner.

---

## 5. Recommended design in detail

### 5.1 Objects and lifecycle

- New `InAppAgentRun` record (pure, in DewCore; testable):
  - `runID: UUID` (= chat/thread ID, stable for the chat; one run per chat)
  - `chatID: UUID`, `title: String`
  - `agent: InAppAgentKind` (`.pi`, `.dsh`), `displayName` ("pi", "dsh"), `grantKey` ("inapp:pi"/"inapp:dsh")
  - `process: AgentSession` (pid + start of the spawned child)
  - `workspaceID: UUID?`, `threadID: UUID?`, `placement` (concrete `ThreadPages` when the chat is a hub thread / right-
    panel chat)
  - `endpoint`/`token` (kept in app memory only; or per-run MCP server)
- New app service (`InAppAgentService` in DewApp, MainActor) owns:
  - spawning pi/dsh with `Process`/`posix_spawn` (no shell wrapper; pass `cwd` = chat folder/workspace), environment, and
    per-run MCP config (HTTP URL + bearer header) via a per-run config file (0600) or agent-supported flags;
  - registering the run in a registry before/at first response;
  - stopping/interrupting the agent turn via pi/dsh protocol/signal; closing endpoint; monitoring exit; marking chat idle /
    interrupted; `AgentPresence.forget` cleanup;
  - registering `AgentPresence.stopObservers[runKey]` and the chat UI's Stop/Resume actions.

### 5.2 Identity construction

```swift
// AgentIdentity additions (DewCore/Control/AgentIdentity.swift)
public static let inAppKeyPrefix = "inapp:"
public var isInApp: Bool { kind == .agent && key.hasPrefix(Self.inAppKeyPrefix) }
public static func inApp(name: String, key: String, session: AgentSession, run: String, runTitle: String?) -> AgentIdentity
```
Construct with: name "pi"/"dsh"; key "inapp:pi"/"inapp:dsh"; kind `.agent`; session = child process; sessionKind `.own`;
run = chat UUID; runTitle = chat title; signer = nil. If an explicit `Kind.inApp` is preferred, add the case and update
`asker`, `isAgentsOwnProcess`, policy checks; key-prefix + computed flag avoids Codable/enum churn and keeps all public
switch sites compiling. Do **not** set key `dewAgent` (would share grants/styling with Dew Agent and make `isDewAgent`
true everywhere; `AgentPermissions.swift:228`, `DewCaller.swift:88-94`, `AgentPageOverlay.swift:555-562`).
The identity is only created by the run registry; endpoints map token → run → identity.

### 5.3 HTTP MCP endpoint and backend

- One loopback listener per run (or one app listener with per-run path + token). Use `NWListener` with
  `requiredLocalEndpoint = 127.0.0.1:any` and `acceptLocalOnly = true` as `LoopbackSignIn.swift:44-58` / `FixtureServer.swift:13-48`
  do. Port ephemeral; endpoint URL e.g. `http://127.0.0.1:<port>/mcp/<runToken>`.
- Agent-side injection (per teammate **[WIP]** findings):
  - **pi**: launch `pi --mode rpc` with a Dew extension (`-e`) that registers the per-run MCP endpoint via
    `pi.registerMcpServer("dew", { url: ..., headers: { Authorization: "Bearer <token>" }, exposure: "direct" })`
    (extension API accepts `McpServerConfig`; stdio `{command,args}` is the already-verified alternative). Use
    `--no-extensions -e dew-bridge -e builtin:mcp` for deterministic clean mode, or the user's extensions for fidelity.
    One pi process per live chat (`PiRpcRuntime`); stop/abort via RPC `abort`, resume via session file. Pi's `tool_call`
    extension hook/`ctx.ui` approvals are for pi's own tools and can also block MCP tools if desired; Dew's per-site cards
    happen inside the MCP server when the tool executes.
  - **dsh**: mount the per-run endpoint in ACP `session/new` / `session/resume` under `mcpServers` (HTTP supported,
    `mcpCapabilities.http: true`; stdio also accepted). One shared `dsh --profile acp` process can host many chats;
    `session/cancel` interrupts a chat. dsh's own tool approvals arrive as ACP `session/request_permission` and are
    separate from Dew's per-site cards; the chat UI/controller must answer those too. Keep MCP mounts `failOnStartupError`
    in mind; avoid eager-loading too many tools if token cost matters.
  - If the POC chooses stdio `dew mcp` instead of HTTP: pi extension registers `{command: "<Dew.app>/Contents/Helpers/dew",
    args: ["mcp", "--profile", <profile>]}`; dsh ACP mounts the same stdio server. Then identity must be mapped via the
    run registry (see §5.4.5) or a per-run helper; do not use the plain shared profile socket without mapping.
- Reuse `DewMCPServer` per run:
  - `Backend.catalog` returns `DewCommands.catalog()` (in-memory; no saved catalog needed). The app is on main actor; cache
    a snapshot or bridge synchronously; invalidate on command changes (catalog version unchanged during app run).
  - `Backend.run(request, timeout, cancel, heard)` → execute in-process:
    - Set/carry a run context: `DewCommands.handleInApp(request, run: run, stream:..., notice:...)` (new entry point; or
      `handle` overload) which sets `$caller = run.identity`, `$threadPages = run.placement`, `$stream`/`$notice`, and
      dispatches to the shared command path. Skip `admitWhileOff` for in-app runs (in-app chat is initiated by the user,
      like Dew Agent; per-site cards still ask); skip `forAgentTool` unless explicit in-app policy wants outside-tool
      restrictions; set an explicit `inApp` flag for policy checks.
    - Bridge to MainActor with a semaphore or async main-actor run loop; cancellation cancels the Task. `DewCommands.handle`
      is `@MainActor async`; `DewMCPServer.Backend.run` is synchronous, so run MCP handling off-main and block on a
      main-actor Task (careful: never block main actor waiting on main actor). Verify with POC; alternative is a small
      async MCP dispatcher that calls `DewCommands.handle` directly and formats using `DewMCPServer` public helpers
      (`DewMCPServer.tool`, `argv`, `handle`), or run `DewMCPServer.handle` on a background queue.
  - `DewMCPServer` supports handshake versions 2024-11-05..2026-07-28 and stateless 2026-07-28; pi's `protocol` can be
    `"auto"`/`"2026-07-28"`, dsh uses the MCP SDK. POC must validate Streamable HTTP framing (Accept headers, JSON vs SSE,
    session headers, notifications/progress/cancel). If Streamable HTTP is painful, fall back to a thin stdio proxy helper
    (`dew in-app-mcp`) talking to the same per-run backend over a Unix socket; identity/auth unchanged.
- Per-tool-call context:
  - `DewCaller` is created in `handle` from `$caller`; `DewCaller.current` is set in `run(as:)` (`markedRun`), so marker,
    Stop, takeover, permission questions, `ask-human` all work. `caller.label` becomes `"pi · <chat title>"` if
    `sessionTitle` nil and `runTitle` set (`DewCaller.swift:70-75`).
  - `notice`/`stream` closures can feed chat UI progress (e.g., "waiting for the person to let pi control github.com") and
    streamed console output; HTTP MCP can surface them via MCP progress/log if supported or prefix the final result (as
    `DewMCPServer` already does in `Heard`, `DewMCP.swift:432-460`).
  - `DewCommands.threadPages` must be set for the call so `open`/`navigate` route to the chat's placement (see 5.6).
  - Run context also supplies the **chat UI sink**: `stream`/`notice` can append to the chat's tool-step/notice rows;
    agent events (pi RPC/ACP) are handled by the runtime separately (task-1/task-2), which owns chat rows and the
    thread's `state`/`runID`/`pendingRequest` (`AgentThread.swift:35-96`).
  - `request.client`: leave nil or `"inapp"` (do not set `"mcp"`); if an in-app run must be held to outside-agent tool
    restrictions, enforce explicitly in `DewCommands` (e.g., `Self.inApp` + a policy flag) rather than through
    `client == "mcp"`/`forAgentTool`. Recommend: keep `DewAgentPolicy` person-only and `OutsideAgentAccess` held actions
    (Full access off by default), allow page/UI/ask tools, act on real pages, and add a new public in-app classification
    so every exemption is explicit.

### 5.4 Authentication / preventing impersonation

1. **Endpoint credential**: 256-bit random `runToken` (CSPRNG), URL path or `Authorization: Bearer`; stored only in app
   memory and the run's private config (0600) / agent arg; never in logs, never shared across runs. Listener bound to
   `127.0.0.1` and `acceptLocalOnly`; closed on run end; compare constant-time.
2. **Loopback peer binding**: for each HTTP connection, map the local/remote TCP 4-tuple to the connecting PID (private
   prior art `LoopbackPeer.pid(localPort:remotePort:excluding:)`; implement in public code, e.g. via `libproc`/
   `proc_pidfdinfo` or `lsof`-equivalent). Require that PID == `run.process.pid` with matching start time or is a
   descendant of `run.process` (walk live process table, same logic as `AgentIdentity.resolve`). Reject otherwise, even
   with a valid token. This stops a same-user process that read the token from env/config/argv from impersonating the run.
   If PID lookup fails in some environment, fail closed for in-app identity (fall back to user-visible error/ask), not
   open. (Token-only is not enough; ancestry-only is weaker only if another process is genuinely inside the run's subtree,
   which is the agent's own delegation and acceptable.)
3. **No client assertion**: ignore `DewRequest.session`, `DEW_SESSION`, `--session`, `client`, env markers, argv, or JSON
   fields for identity. Identity only comes from endpoint → run. `runID`/`chatID` are never accepted from the client.
4. **Run lifecycle**: only while the run is registered, child alive (pid+start check), not ended; remove registry entry,
   close listener, zero/forget token on exit; stale tokens 401. Do not allow an in-app run to address another run's
   endpoint/token (per-run listener or per-run route).
5. **Shared-socket fallback** (if used): no token; resolve peer ancestry in app and match the *registered direct child*
   `AgentSession` (or nearest descendant); only map to a run if the peer chain includes the recorded child; no client
   hints; never derive run identity from env. Remap **before** `admitWhileOff` and permission checks. Because `dew` may be
   spawned by a shell wrapper, map by direct-child ancestry rather than only `caller.session`; spawn directly to make
   this deterministic. Note: same-user process can't fake parentage; a process inside the run's subtree legitimately
   shares the run.
6. **Stop/cleanup**: on Stop, remove/mark run stopped so tool calls return exit 10 (existing `checkNotStopped`/`admit`
   behavior); cancel in-flight bridge tasks; send interrupt to pi/dsh or terminate child; close endpoint only if chat is
   ending (not merely Stop, if chat should resume). Clear stopped state on Resume; if child was killed, new process =
   new session grants.

### 5.5 Permissions and grants mapping

- **Per-site card**: reuse `AgentPermissions.access` / `AgentQuestion` / `AgentDialog`. With identity above, title is
  "pi wants to control github.com" (or "use tools from…"), buttons from `AgentPermissionModalView`. Add an in-app branch:
  - `asker`: `.agent` already gives `agent.name` (`AgentDialog.swift:63-64`), so "pi"/"dsh" works without special-casing
    (unless you choose `.app`; then special-case).
  - `sessionText`: for in-app, state "Lasts while this chat runs." (or "Lasts until you close this chat.") so "Allow this
    session" is unambiguous; for kind `.agent` today it is nil (`:73-76`).
  - `allowTitle`: keep "Allow this session" / "Always allow" / "Allow once" for tests/vocabulary, or special-case to
    "Allow this chat" if product wants; any change should be in `AgentDialog` + `NeedsYouCards` and specs.
  - `AgentPermissions.wait`: no 60 s timeout for `isInApp` (like Dew Agent, `:458-485`); close open questions when the
    run stops (`:494-505`); `isDewAgent` remains Dew Agent only. Add `isInAppAgent` helper used at those points and at
    `DewCommands+Permissions` for `automaticRead`/`dewAgentRefusal` (keep those Dew Agent only).
  - Ask routing: `AgentPermissions.present`/`withdraw`/`threadIsKept` closures are public seams (`AppDelegate.swift:2384-2406`);
    set `threadID` to the chat thread (or add a public in-app question sink) so cards can show in the chat instead of the
    front window. `ask-human` banner/needs-you works out of the box with `DewCaller`; in-chat rendering can hook the
    same present/withdraw closures or add an in-app task-local similar to `DewCommands.opensChat`.
- **Grants**:
  - Key = `inapp:pi` / `inapp:dsh`; `agentName` = "pi"/"dsh"; `signer` nil; not `unverified` so every-site allowed
    (decision; trusted in-app agent). Rows appear in Settings › Agent access via `AgentGrantStore.byAgent` (`AgentGrants.swift:413-434`)
    and can be removed there.
  - `.always` → all chats of that agent type (agentKey match, no session).
  - `.session(agent.session)` → only the run whose child process is `agent.session`; "Allow this session" ends when that
    process exits (chat closes, Stop+kill, crash). `AgentGrantStore.access` checks `isAlive` (`:221-228, 338-349`), and
    `prune` cleans expired (`:405-411`). This fits pi's one-process-per-chat (`PiRpcRuntime`). It does **not** fit dsh's
    recommended shared ACP process hosting many chats: two dsh chats would share the same `AgentSession` and therefore a
    "this session" grant, and closing one chat would not expire it while the shared process lives. For dsh either
    (a) spawn one dsh process per chat (simplest, ~233 MB RSS each per teammate measurement), or (b) store `run` (chat id)
    with `.session`/`.once` grants and make `AgentGrantStore` check run liveness/equality (`isRunAlive`), including `run`
    in grant `id`/`target`/`applies`, while keeping `.always` keyed only by agentKey. Option (b) is more code and touches
    persistence/`AgentAccessText` rows, but is the correct "session = chat" model for a shared process. **Recommend (b) or
    per-chat dsh process; confirm with POC.**
  - `.once(agent.session, until)` → next call (or late once for 10 min if nobody waited); consumed on next access. Same
    run-scoping need if dsh shares a process: an "Allow once" in one chat must not be consumed by another chat.
  - Deny `.session` → blocks that chat's run; new chat asks again. "Ask again" naturally occurs for a new run; for same
    run after deny, user can remove in Agent access/answer again. If dsh shares a process, a session deny must also be
    run-scoped so it doesn't block sibling chats.
  - If pi/dsh processes are respawned per turn within the same chat, keep one child per chat or use run-scoped grants
    (chat UUID) so "this session" survives the respawn; otherwise it expires each turn. **Confirm with POC.**
  - Not-yet-started chats with no process: `AgentPermissionModalView.lengths` shows only `.once` when
    `allowsLastingAnswers` is false (`AgentDialog.swift:16-20`); `AgentSession(pid,start)` must exist before the first tool
    call so the card can offer this-session/always.
  - Password manager / extension pages: existing special cases still apply (`AgentGrants.swift:341-343`, `AgentDialog`).
  - Full access: recommend in-app agents still require Full access for `OutsideAgentAccess.Held` (settings, prompt answers,
    cert warnings, cookies), and `DewAgentPolicy` person-only commands; they act like agents, not like Dew Agent. If
    product wants Dew Agent parity, add explicit in-app exemptions. **Decision needed.**
- **Copies/real tabs**: user wants in-app agents on the real tabs. In public build, `ownCopy` is a private hook
  (`CommandLineExtras.swift:64`) and absent, so commands already act on real pages; ensure any fork-added copy/session
  layer treats `isInApp` like Dew Agent (no copies). `--in-place` default for in-app if copies ever apply.
- **Stop / takeover**:
  - Tool calls run under `DewCommands.run(as:)` → `markedRun`: `AgentPresence.began(startKey, label, color, ...)`;
    page touches mark pages; `AgentPresence.stop(runKey)` cancels current tool task, returns exit 10, withdraws questions,
    ends takeover pauses.
  - Add run manager as `AgentPresence.stopObservers[runKey]` (public `:327`): cancel agent turn (pi RPC `abort`; dsh ACP
    `session/cancel`; fall back to SIGINT/SIGTERM), reject further bridge calls, mark chat stopped; `presence.resume(runKey)`
    when user continues; for dsh's shared process, only cancel the one ACP session (never the shared process); for pi,
    keep the process for follow-up or kill/restart with session resume. Also register the chat controller with the public
    thread lifecycle hooks (`onAgentThreadsStopping`, `agentThreadIsLive`, `onAgentThreadsLeft` per arch notes). If the
    child died, start a fresh process (new `AgentSession`) and notify UI; `AgentPresence.forget` on chat close/archive.
  - Menu bar `AgentsPanel` uses `AgentPresence.listed` (`AgentPresence.swift:157-175`, `AgentStatusItem.swift`): each
    run gets a row labeled "pi · <title>" via `runTitle`; color can be set through `markedRun` color provider (currently
    public `run(as:)` passes nil; private `run` gets color from session). For in-app, add a color (e.g., per agent type
    or chat) or let fallback accent show. `isDewAgent` special purple/logo remains Dew Agent only; if in-app should look
    like Dew's own agent, add a separate in-app presentation flag rather than reusing dewAgent key.
  - Takeover: `AgentTakeover`/`AgentPresence+Takeover` are public and keyed by `AgentCallerKey`; in-app calls through
    `DewCommands` participate automatically (`agentActing`, `waitForPerson`, pointer watches). Stop ends pauses via
    `stopTakeovers` (`AgentPresence.swift:339`; `AgentPresence+Takeover.swift:172-178`).
- **Secrets/files**: MCP screenshots return pictures inline; `-o` remains refused through MCP if using `DewMCPServer`
  policy; files from ask-human/file questions use existing `AgentFileQuestion` and `askToGiveFiles`; in-app bridge should
  keep these paths. No new file exposure.
- **Analytics**: `DewCommands.swift:151` captures `.agentActiveDay(agent:)`; `analyticsName` likely works for any identity;
  decide whether in-app pi/dsh counts as `.agent` or `.dewAgent` (currently only `dewAgentKey` special). Flag.

### 5.6 Page attribution and thread placement

- Each run has a placement (the lead: right-panel chat + Agent hub threads):
  - Agent hub thread: `ThreadPages(workspace: hub, refusal: ..., ownThread: threadID, navigatesOnlyIn: threadID, place:
    { tabID in move/place tab into the thread's folder })`.
  - Right-panel chat: `ThreadPages(workspace: chat's workspace/source workspace, ownThread: nil, place: { ... })`; if the
    chat is attached to a page, pages the agent opens could go into the current workspace or a chat folder; confirm
    product behavior. 
- **New public chat surface / seams** (from teammate `dew-arch` notes **[WIP]**): the fork's chat is new public UI through
  `AppExtras.shell` (`ShellExtras.askDewPanel` for right-panel chat, `agentPage`/`agentPageRoute`/`agentChat` for hub
  chat pages), hub rows through `SidebarExtras`; lifecycle hooks are public on the model
  (`BrowserActions.onAgentThreadsStopping`, `agentThreadIsLive`, `BrowserLibrary.onAgentThreadsLeft`/
  `agentThreadIsLive`/`agentThreadsLeftObservers`); page placement helpers exist in `BrowserActions`:
  `openAgentThread`/`openAgentThreadChat`/`promoteAgentThread`/`placeInAgentThread`/`openInAgentThread`. `AgentThread.Kind`
  options: `.dewAgent` with `agentName` "pi"/"dsh" (least model change; icon can be overridden), `.outside`, or a new
  `.local` kind (see arch notes). For bridge purposes, the run needs a `threadID` + folder/workspace and a placement
  callback; the chat controller owns the thread state/transcript.
- Set `DewCommands.$threadPages` for the whole tool call (task-local) in the in-app handler. Effects:
  - `open` (`DewCommands.swift:1298-1327`): skips `ensureAutomaticSession`; uses `thread.workspace`; calls `place(id)`;
    `hubSession` false for `Self.threadPages` so it doesn't call private session placement; creates pages in the target
    workspace/folder. It currently sets `inSession` only when `workspaceID == sessionWorkspace?.id`; with
    `sessionWorkspace` nil in public build, `inSession` false, so no window switching (good for background chat; chat UI
    decides whether to show tabs).
  - `navigate` (`:1340-1395`) uses `sessionWorkspace`/`sessionThreadPlacement` for new pages; if the fork wants `navigate`
    to create pages in the chat folder when no tab is open, either provide `sessionThreadPlacement`/`sessionWorkspace`
    (the private hook seam) or extend `navigate` to consult `Self.threadPages`. Otherwise it navigates the person's
    active page (or opens a new page only when none).
  - `tabs`/`tab` and `ownThreadPages()` (`:129-140, 463-469`): for hub threads, provide `sessionThreadPages`/`ownThread`
    so an in-app agent's `tabs` defaults to its thread's pages; otherwise it sees the workspace's pages in front.
  - Reads/actions on the person's real tabs: do not route to copies; `touchPage` marks the run on them; `waitForPerson`
    and takeover work on them. If the in-app chat's open pages are in a thread folder, the agent can still `tab`/`click`
    on person's pages by id/name; the `--in-place`/copy distinction should be bypassed for in-app.
- Attribution:
  - Marker/glow/edge label reads `label` ("pi · <chat title>") and `AgentCallerKey` (run key); panel row per run.
  - Permission cards: `AgentAsk.threadID`/`run` connect to the chat; `AgentQuestion.agent.run` feeds `waiterRuns`; add
    `threadID` via `AgentPermissions` call or conversation context.
  - `AgentThread` row: update `state`/`working`/`needsYou`, `runID`, `lastMessageAt`, transcript from the chat UI/agent
    events; `AgentThread.Kind` may need `.pi`/`.dsh` or `.inApp` if product distinguishes; otherwise `.outside` plus
    `agentName` "pi" can work for persistence. Existing Agent hub/thread code (`BrowserActions+AgentThreads.swift`,
    `AgentThreads.swift`) should be reviewed by task-1; `AgentThread` already has `sessionID`, `externalConversationID`,
    `tabID`, `folderID`, `runID`, `pendingRequest`, `transcript` (`AgentThread.swift:51-108`).
- Auto-session/copies: ensure `DewCaller.getsAutomaticSession` returns false for in-app (`DewCaller.swift:79-80`) if
  private session hooks exist; if fork implements its own session layer, treat in-app like Dew Agent (no automatic
  session workspace; act in person's workspace/chat folder).

### 5.7 Policy decision (in-app vs outside vs Dew Agent)

Recommended classification: **in-app agent** = new category with:
- always per-site permission cards; no outside "Allow agents" switch gating;
- Full access (`OutsideAgentAccess.Held`) still required for settings/prompt answers/cert warnings/cookies, and person-only
  commands refused (same as outside agents) unless product chooses Dew Agent parity;
- real pages (no copies), thread placement for newly opened pages;
- no 60 s permission wait limit; question closes with run stop;
- no automatic session workspace/outside-agent session semantics; no `session`/`say`/`replies`/`cdp` tools unless deliberately
  exposed (catalog filtering can hide them; they are private commands anyway);
- distinct marker/panel rows per chat, `runTitle`, colors; purple Dew styling optional and separate from `isDewAgent`.
Where to implement: `AgentIdentity.isInApp`, `DewCommands` (classification/entry point), `AgentPermissions.isInAppAgent`,
`AgentDialog`/`NeedsYouCards` copy, `DewCaller.isDewAgent/getsAutomaticSession` still Dew Agent only.

---

## 6. Minimal public files to add/modify

**New**
- `Sources/DewCore/Control/InAppAgentRun.swift` — `InAppAgentRun`, `InAppAgentKind`, pure registry/matching helpers,
  `AgentIdentity.inApp` construction, token/constant-time compare helpers, unit-testable.
- `Sources/DewApp/Agents/InAppAgentService.swift` — spawn/stop pi/dsh processes, run registry wiring, MCP endpoint
  lifecycle, `AgentPresence.stopObservers`, interrupt/kill, chat state callbacks (per-chat pi RPC runtime and/or shared
  dsh ACP runtime per `pi-dsh` notes; this may be owned by task-2's runtime layer, which the bridge calls).
- `Sources/DewApp/Agents/InAppMCPBridge.swift` — loopback Streamable HTTP MCP listener (NWListener) and/or per-run
  `DewMCPServer` backend; peer PID/ancestry check; token auth; task cancellation; progress/notice forwarding.
- `Sources/DewApp/Shell/...` / `Sources/DewApp/Agents/...` — new chat panel/hub views through `AppExtras.shell`
  (`ShellExtras.askDewPanel`, `agentPage`), if not already created by task-1; bridge only provides `DewCommands` context
  and event sinks (`stream`/`notice`, run state) to it.
- `Sources/DewCore/Control/InAppAgentMCPTransport.swift` (optional) — pure HTTP/JSON-RPC transport helpers if desirable for
  testability; or fold into bridge.
- `Sources/DewCLI/InAppMCP.swift` (only if fallback stdio proxy is chosen instead of HTTP) — `dew in-app-mcp` helper.
- Tests: `Tests/DewCoreTests/Commands/InAppAgentRunTests.swift`, `Tests/DewCoreTests/Commands/InAppAgentPermissionTests.swift`,
  HTTP/JSON-RPC transport tests, E2E suite under `Sources/DewApp/Testing/Suites/` (real app, pi/dsh test fixtures).

**Modified**
- `Sources/DewCore/Control/AgentIdentity.swift` — in-app key prefix/flag/constructor; docs; any enum/policy helpers.
- `Sources/DewCore/Control/AgentGrants.swift` (only if chat-stable "this session" is needed) — optional new scope; otherwise
  reuse session/once scopes.
- `Sources/DewApp/Control/DewCommands.swift` — in-app entry point/task-local context, `threadPages`, `forAgentTool`/
  `isDewAgentCall` classification, `getsAutomaticSession` behavior.
- `Sources/DewApp/Control/DewCommands+AgentHooks.swift` — in-app presence/Stop/color hooks if needed; `markedRun` color.
- `Sources/DewApp/Control/AgentPermissions.swift` — `isInAppAgent`, no wait limit, close questions on run stop, question
  routing/thread hooks.
- `Sources/DewApp/Control/DewCommands+Permissions.swift` — in-app policy decisions, ask routing, copies, page refusals.
- `Sources/DewApp/Control/DewCommands+Catalog.swift` — `DewMCPServer` catalog for in-app may reuse `catalog()`; ensure
  `saveCatalog`/catalog availability for in-app bridge (in-memory catalog doesn't need `AppExtras.commandLine`).
- `Sources/DewApp/Agents/AgentDialog.swift`, `Sources/DewApp/Shell/NeedsYouCards.swift` — in-app asker/session text/allow
  title/tooltip/icon/color (keep words short and plain per AGENTS.md; no em dash/ellipsis on labels).
- `Sources/DewApp/Control/DewCaller.swift` — in-app color/label; `getsAutomaticSession` exclusion; `isDewAgent` remains
  Dew Agent only.
- `Sources/DewApp/AppDelegate.swift` — instantiate `InAppAgentService`; wire `permissions.present`/`withdraw`/`threadIsKept`;
  if fallback shared-socket, exempt in-app runs from switch and ensure listener; if in-app chat is new public surface, wire
  its workspace/thread context.
- `Sources/DewApp/App/Extras/ShellExtras.swift` (existing protocol) / new `InAppChat` views — if the fork adds the chat
  surface through `AppExtras.shell` (`askDewPanel`, `agentPage`), bridge exposes run/thread context and tool callbacks to
  it; `AgentThreads.swift`/`BrowserActions+AgentThreads.swift` for thread creation/placement/lifecycle.
- `Sources/DewApp/Control/DewCommands+Switch.swift` — only if shared-socket fallback: bypass switch for in-app.
- `project.yml` — no new target needed if files added to existing `Sources/DewApp`/`DewCore`/`DewShared`; new DewCLI
  subcommand automatically included.
- `AgentThread.Kind`/hub code (`Sources/DewCore/Model/AgentThread.swift`, `Sources/DewCore/Services/BrowserActions+AgentThreads.swift`,
  etc.) — likely task-1/task-2 additions for new chat threads; bridge consumes thread/workspace IDs.

**Do not need (primary HTTP design)**: new `DewRequest` fields, `dew` token, changes to `DewControlServer`/`DewWire`,
`DewMCP` CLI, or pi/dsh skill. The existing outside-agent flow stays untouched.

---

## 7. Verification / testability

- Unit tests (pure): identity construction/key/run fields; grant mapping (always/session/once, per-agent separation, session
  expiry by isAlive, every-site, deny/ask-again); token/constant-time; process-ancestry matching; `AgentPermissions.wait`
  in-app no-limit; `AgentDialog` strings for in-app; `ThreadPages` routing with a fake app/delegate.
- Existing tests to extend/reuse: `Tests/DewCoreTests/Commands/DewMCPTests.swift` (tool schema/argv/result/cancel),
  `DewControlTests.swift`, `AgentPermissionTests.swift`, `AgentTakeoverTests.swift`, `DewAgentChatCommandsTests.swift`;
  E2E `UIDewAgentPermissionTests.swift`, `UIDewAgentSwitchTests.swift`, `UIDewMCPTests.swift`, `AgentDialogE2E.swift`.
- Model-layer constraints: `make lint` rules (no private types in public files; unique basenames; copy rules; no em dash/
  ellipsis labels); prefer extending existing tests; don't test incidental copy/constants; keep privacy/data guards.
- POC validation with pi/dsh (coordinate with `poc-e2e`/`pi-dsh`): HTTP Streamable MCP handshake + `tools/call` including
  image result, cancellation, progress; config injection for MCP server; turn interrupt semantics; whether one process per
  chat is feasible.

---

## 8. Open questions / uncertainty flags

1. **[WIP/POC]** Does pi 1.10 + dsh 0.3.0-rc.2 interoperate cleanly with our Streamable HTTP MCP endpoint (Accept/SSE,
   session headers, `notifications/cancelled`, `initialize` vs 2026-07-28 stateless, tool results with images)? Teammate
   `pi-dsh` verified pi MCP wiring over stdio and supports HTTP in its config schema; dsh uses the MCP SDK's
   `StreamableHTTPClientTransport` and ACP advertises `mcpCapabilities.http: true`; HTTP not yet validated end-to-end.
   Fallback = per-run stdio proxy helper or `dew mcp` + registry mapping.
2. **Process model**: pi = one RPC process per chat; dsh = one shared ACP process per permission tier hosting multiple
   chats (teammate recommendation) or per-chat processes. This directly determines "this session" grant scope: per-pid
   works for pi, but dsh needs chat/run-scoped grants (or per-chat dsh processes) so two chats don't share "this session"
   and closing one chat expires its grant while the shared process lives. Also affects Stop/cancel (ACP `session/cancel`
   vs process kill), chat archival, crash recovery, token endpoint lifetime, and conversation resume.
3. **Switch/policy**: Should in-app agents bypass "Let agents control Dew" (recommend yes: user started them in Dew, like
   Dew Agent) and should they require Full access for settings/prompts/cert warnings (recommend yes, agent-level)?
   Does "Allow every site" apply to them? Does the in-app chat use the existing "Allow agents" switch or its own toggle?
4. **Grant key/product**: separate "pi"/"dsh" keys vs shared in-app family vs Dew Agent key? Recommended separate
   `inapp:pi`/`inapp:dsh`; confirm Settings wording and whether "Agent access" should have a product-specific group.
5. **In-chat questions**: page-banner `ask-human`/needs-you vs rendering cards in the new chat. The public `AgentPermissions.
   present`/`threadID`/`AgentAsk` thread support exists; decide whether to route into chat (better UX) and how to handle
   page's own permission prompts (`dialog ask`).
6. **Thread/page placement**: right-panel chat pages in current workspace vs chat folder; Agent hub thread folder rules;
   whether `navigate` should consult `threadPages`; whether in-app agents should default `tabs` to the chat's pages or see
   all workspace pages; how "real tabs" and thread folder coexist.
7. **Impersonation/transport**: whether to implement loopback TCP→PID lookup in public code (private app has
   `LoopbackPeer`; public has no helper) or use a Unix-domain socket + stdio proxy with peer UID (simpler peer check,
   but still needs ancestry/token to avoid same-user impersonation). Token in env/config is readable by same-user processes;
   ancestry check is mandatory.
8. **HTTP MCP implementation details**: `DewMCPServer` is designed for stdio/synchronous backend; main-actor command
   dispatch needs careful async bridging/cancellation; notifications/progress over HTTP; session IDs. Could instead run
   the MCP loop in a per-run helper process or a background actor; decide after POC.
9. **Copy semantics**: confirm in-app runs act directly on the person's real tabs (no `AgentPageCopy` copies even if fork
   reimplements copies), and `--in-place` behavior.
10. **Analytics/settings**: how in-app usage counts (`DewCommands.swift:151` `.agentActiveDay`), whether `isDewAgent`-based
    purple styling/`AgentPageOverlay` should apply to pi/dsh, and how Settings shows in-app agents vs outside agents.
11. **Installed-app prior art**: symbol-derived findings (AgentRun, LoopbackPeer, OutsideBindingEvidence) are read-only
    observations of `/Applications/Dew.app` v0.0.277; source is private and may not match the fork. Do not depend on these
    symbols; mirror only the concepts.
12. **Thread kind/model**: public `AgentThread.Kind` only has `.dewAgent` and `.outside`; adding `.pi`/`.dsh`/`.inApp`
    touches persistence/sync/tests; task-1 owns the chat/thread model decision.

---

## 9. Key file index (for fast lookup)

- Wire/socket/control: `Sources/DewShared/DewWire.swift`, `Sources/DewApp/Control/DewControlServer.swift`,
  `Sources/DewApp/Control/DewCaller.swift`, `Sources/DewApp/Control/DewCommands.swift`,
  `Sources/DewApp/Control/DewCommands+AgentHooks.swift`, `Sources/DewApp/Control/DewCommands+Catalog.swift`,
  `Sources/DewApp/Control/DewCommands+Permissions.swift`, `Sources/DewApp/Control/DewCommands+Switch.swift`,
  `Sources/DewApp/Control/DewCommands+AskHuman.swift`, `Sources/DewApp/Control/DewCommands+PermissionPrompts.swift`.
- CLI/MCP: `Sources/DewCLI/main.swift`, `Sources/DewCLI/DewTarget.swift`, `Sources/DewCLI/MCP.swift`,
  `Sources/DewShared/DewMCP.swift`, `Sources/DewShared/DewCatalog.swift`, `Sources/DewShared/DewInstaller.swift`,
  `Sources/DewCore/Control/DewAgentGuide.swift`.
- Identity/policy: `Sources/DewCore/Control/AgentIdentity.swift`, `AgentGrants.swift`, `AgentSwitchGate.swift`,
  `AgentInput.swift`, `AgentCallerKey.swift`, `DewAgentPolicy.swift`, `ScopedCDPPolicy.swift`,
  `LiveProcessTable.swift`, `AgentTakeover.swift`, `AgentPageCopy.swift`.
- App presence/permissions/UI: `Sources/DewApp/Control/AgentPermissions.swift`, `AgentPresence.swift`,
  `AgentPresence+Takeover.swift`, `AgentPresence+Pointing.swift`, `AgentPageOverlay`/`AgentEdgeGlows`/`NeedsYouCards`,
  `Sources/DewApp/Agents/AgentDialog.swift`, `AgentAskIcon.swift`, `AgentStatusItem.swift`,
  `Sources/DewApp/Settings/AgentsSettings.swift`, `Sources/DewCore/UI/Preferences/AgentAccessText.swift`.
- Hooks/prior art: `Sources/DewApp/App/Extras/CommandLineExtras.swift`, `CommandLineStartExtras.swift`,
  `AppChatExtras.swift`, `Sources/DewApp/Scripting/DewScripting.swift`, `Sources/DewApp/AppDelegate.swift:2354-2425`,
  `Sources/DewCore/Model/AgentThread.swift`.
- Installed private prior art (read-only): `/Applications/Dew.app` symbols (`AgentRun`, `AgentBridgeKind`, `JSONRPCPeer`,
  `AgentTranscript`, `LoopbackPeer`, `OutsideBindingEvidence`), files `DewCore/AgentRun.swift`, `ClaudeBridge.swift`,
  `CodexBridge.swift` (not in checkout).
- Teammate WIP probes: `/tmp/dew-research/pi-tools.json`, `dew-bridge.mjs`, `pi-rpc-smoke.py`, `dsh-acp-config.txt`;
  pi package `/opt/homebrew/Cellar/pi-coding-agent/1.10.0/...` (`mcp-config-schema.d.ts`, `mcp-servers.d.ts`);
  dsh package `/Users/tomcat/.bun/install/global/node_modules/@deepseek-ai/dsh-mcp-client` (`lib/types/transport.js`,
  `lib/types/config.d.ts`).
