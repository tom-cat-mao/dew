# Native in-app chat UI/UX + data spec for pi and dsh in the public Dew fork

Date: 2026-12-14. Author: `ui-chat` (task-5). Read-only research on `/Users/tomcat/dew`
(public `computer-agent-labs/dew`, no `Private/`, macOS AppKit/Swift 6). No repo or user
config files were modified. Runtime protocol facts cross-checked against
`/tmp/dew-research/pidsh.md` (task-2); integration notes cross-checked against
`/tmp/dew-research/arch.md` (task-1).

Legend used throughout:

- **[V]** verified in the public checkout (file:line cited).
- **[P]** proposed design / copy / value (not in the repo yet).
- **[R]** taken from teammate research notes, not re-verified here.

---

## 0. Bottom line and decisions

1. **Assistant output is a reading column, not a bubble.** User messages reuse
   `DewAgentPersonBubble` (accent, trailing, copy/edit/attachments); assistant turns render
   as leading, selectable blocks in a reading column (720 pt max in the hub, panel width in
   Ask Dew): agent caption, markdown text, code blocks, thinking disclosure, tool cards,
   inline approval/ask cards, errors. Reuse public AppKit atoms instead of inventing a new
   look. [P]
2. **Build a public `LocalAgent` module** in `Sources/DewApp/Agents/Local/` plus small
   `DewCore` additions (new `AgentThread.Kind.local`, transcript model/codec, preferences).
   Share one `LocalAgentChatView` + `LocalAgentSessions` store between the right-panel chat
   and the Agent-hub page. [P]
3. **Right-panel MVP needs no private hooks if we mount the chat in public code** (replace
   the `.assistant` fallback path in `SideViews.swift:96-99` or replace `AskDewPanel`'s
   contents). If the team prefers hooks, one hook (`ShellExtras.askDewPanel`) is enough for
   the panel; the hub later needs the hook set in §3.3. **Do not** create
   `DewCorePrivateExtras`/`DewExtras.core`; **be careful** with `AppExtras.isPresent`
   (`AppServices.swift:509-510` creates the Agent hub workspace and turns on other
   private-assuming code paths). [V]+[P]
4. **Add `.local` as the thread kind**, not `.dewAgent` or `.outside` (rationale and exact
   predicates to update in §3.4). Exclude local threads from live sync; store the chat as
   versioned JSON in `AgentThread.transcript` (existing column, opaque to public code);
   mirror `sessionId` in `AgentThread.sessionID`. Do **not** make `AgentThreadEvent` the
   canonical transcript (4 KB cap and lossy event kinds make it unsuitable for code
   output). [P]
5. **Approvals reuse the existing inline card system** (`AgentDialogCard(inline: true)` +
   `PromptCard.Button` split + `AgentDialogDecline`/`AgentDialogDropdown`). Local tool
   approvals offer Allow once / Allow for this chat / Always allow <tool> / Don't allow,
   defaulting to **Allow once**. Browser per-site access stays Dew's existing
   permission cards (not duplicated in chat); "Let agents control Dew" remains the single
   switch. [P]
6. **Settings**: one new `Local agents` group on Settings › Advanced in the public build
   (where `Outside agents` already lives, `PreferencesView.swift:1231-1236`), with default
   agent/model/thinking, working folder, file access, "Ask before running commands", "Show
   thinking", and "Reset always allowed tools". Browser control is not duplicated; the
   group footer points at `Let agents control Dew` in `Outside agents` (`AgentSwitchText`,
   `AgentAccessText.swift:101-105`). [P]
7. **Ship in slices**: transcript + kind + fake runtime + panel UI first; real pi/dsh
   adapters in parallel behind a `LocalAgentRuntime` protocol; then rich rows, approvals,
   settings/picker, hub pages/history, E2E/a11y/perf. Rough total 12–18 working days for
   the full experience; 4–7 days for a usable right-panel MVP (details §7). [P]

---

## 1. What exists today (verified) and what is missing

### 1.1 Chat UI atoms to reuse [V]

| Concern | Existing code and behaviour | Citation |
|---|---|---|
| Chat metrics | side inset 15, bubble corner radius = folder card, bubble max width 75% of column, copy gap 4, hub reading width 720, column margin 16, exchange spacing 26 | `Sources/DewApp/UI/ChatPersonBubble.swift:4-19` |
| Person bubble | trailing bubble on accent 18% / 20% dark, embossed, 13×9 padding, 14 pt text with 2 pt line spacing, 56 pt picture tiles (shrink when narrow), file lines via `PersonBubbleLine`, Copy on hover (always laid out), Edit for last question, marks (`fromCard/fromJob/fromWorker/fromDew/restarted`), caption, `byAgent`, `note`, `status`, `accessory`; `height(width:)`; VoiceOver “Copy message”/“Edit message”; scenario hover | `ChatPersonBubble.swift:5-19, 23-35, 45-60, 99-240, 347-464` |
| Selectable text | `SelectableText: NSTextView` sized to text, selectable, links clickable via `openLink`, `height(width:)`, `firstBaseline`, `scrollsIntoView` (turn off in lazy lists), `resizing` guard avoids auto-scroll | `Sources/DewApp/UI/SelectableText.swift:4-85` |
| Markdown | Only inline markdown: `PromptCard.markdown` (bold/italic/links, centered 13 pt) and Foundation `AttributedString(markdown:)` in tooltips; no chat markdown/code block renderer | `Sources/DewApp/Modals/PromptCard.swift:425-463`; `Sources/DewApp/UI/ToolTip.swift:661` |
| Composer | `ChatFieldBox` embossed card, placeholder that fits whole, focus ring hook, `controlsBeforeSend`, `rowEnds`, `topRoom`/`placeTop`, `boxDidLayOut`, `height(width:)`; Send is `ComposerSendButton`; default ids `dewAgent.chat.send/stop` | `Sources/DewApp/UI/ChatFieldBox.swift:4-13, 33-34, 40-67, 92-105, 147-165` |
| Field keys | Enter sends, Shift+Enter / ⌥Enter newline, Esc gives up keyboard or owner `onEscape`, ↑ when empty hook, IME-safe, click-away, picture paste/drop hooks (`onPictures`, `takesPictures`), `answersAskDewKeys` for ⌘A/⌥⌘A panel toggle, undo cleanup | `Sources/DewApp/UI/ChatFieldTextView.swift:4-7, 55-69, 71-96, 136-141, 153-177, 179-239` |
| Send / Stop | 28 pt squircle: Send (accent arrow), Stop in its place while working with nothing typed, mic while recording; `update(stops:enabled:tip:recording:)`; ids switch Send/Stop | `Sources/DewApp/UI/ComposerSendButton.swift:24-30, 42-49, 75-89, 96-117` |
| Attachments | `DewAgentChip` picture/file chips (`init(app:picture:name:onRemove:)`, `tile:name:detail:spoken:onRemove:`), choice chip (`title:on`), `size(maxWidth:)`; `DewAgentFileLook.Tile`; `DewAgentPicturePasteboard` sources/drag types/hasPictures; `AgentAttachment` model (picture/pdf/text, relative paths, thumbnail) | `Sources/DewApp/UI/DewAgentChip.swift:20-90, 127, 163`; `DewAgentFileLook.swift:8-59`; `DewAgentPicturePasteboard.swift:16-108`; `Sources/DewCore/Model/AgentAttachment.swift:7-46` |
| Inline cards | `AgentDialogCard(inline: true)`: chat cards' embossed glass r10, full column, 14 pt in, 14 pt title/text, 14 pt down to buttons, clicks only (no Return/Esc), `height(width:)`; `PromptCard.Button` supports split `more` list; `AgentDialogDecline`; `AgentDialogDropdown`; wording helpers (`Allow once` / `Allow this session` / `Always allow` / `Don't allow`) | `Sources/DewApp/Agents/AgentDialog.swift:17-56, 212-263, 296-305, 305-714, 716-1043`; `Sources/DewApp/Modals/PromptCard.swift:18-56` |
| Card wells | `AgentInsetCardWell`: carved-in card inside another card (r = tab row radius) | `Sources/DewApp/UI/AgentInsetCardWell.swift:1-77` |
| Header | `SidePanelHeader`: 17 pt bold title tracking Text size, two-row geometry, close frame centered on title capitals, `allChatsButton`, `gearButton`, `listIconsHeight` | `Sources/DewApp/Shell/SidePanelHeader.swift:4-47` |
| Panel fallback | `AskDewPanel`: close ✕ at left (K25), centered “Ask Dew”, transcript list, `ChatFieldBox` at bottom; Enter appends a person bubble only, no answer/error; transcript kept per window (`AskDewTranscript`) | `Sources/DewApp/Shell/AskDewPanel.swift:11-158` |
| Side panel mount | `SideViews.prepare()`: `.assistant` → `ShellExtras.askDewPanel ?? AskDewPanel`; panel view stays made across shows; `SidePanelExtrasHolder.closeExtras()` hook; `SideHome` Ask Dew row calls `ShellExtras.openAskDew ?? show(.assistant)` | `Sources/DewApp/Shell/SideViews.swift:52-116, 122-129`; `Sources/DewApp/Shell/SideHome.swift:250-259`; `ShellExtras.swift:34-37, 106-112` |
| Toggle / keys | `.toggleAssistant` → `performAIAction`: with no `AppChatExtras` calls `toggleAskDewPanel()` (opens `.assistant`); field `answersAskDewKeys` lets ⌘A close the panel while typing | `Sources/DewApp/App/AppState+Backend.swift:66-85`; `Sources/DewApp/Keyboard/KeyboardMonitor.swift:54`; `Sources/DewCore/Commands/Keyboard/KeyEventPipeline.swift:407-410` |
| Hub page shell | `PageCard.showDewPage`: agent page maker from `ShellExtras.agentPage`; identity change rebuilds; `DewPageView` (`setTopInset`, `cut`); frosted backdrop for `.agentThread`; band inset | `Sources/DewApp/Shell/PageCard.swift:1335-1402`; `Sources/DewApp/Content/AcknowledgementsPage.swift:45-150, 957-965`; `Sources/DewCore/Model/DewPages.swift:25-26`; `Sources/DewApp/Shell/NewPage.swift:126-132` |
| Lazy list precedent | `AcknowledgementsPage`: measured heights, cached frames, `realizeVisible` with ±overscan, 3-pass layout, legacy-scroller width correction | `Sources/DewApp/Content/AcknowledgementsPage.swift:219-330` |
| Hover/glass | `EmbossedCard` has `liveGlass` for a control floating over chat words (“Jump to the latest”), `onCard` for the composer's chip/squircle, `onFrostedPicture` | `Sources/DewApp/Sidebar/UpdateReadyCard.swift:4-46` |
| Icons | `AgentAskIcon` (known agent mark or `apple.terminal.fill`), `AgentThreadIconLook`/`SidebarExtras.threadIcon`, `AgentThreadTitle` prefix drawing, `TitlePill` thread prefix | `Sources/DewApp/Agents/AgentAskIcon.swift:7-25`; `Sources/DewApp/Sidebar/AgentThreadIconLook.swift:4-23`; `Sources/DewApp/Sidebar/AgentThreadTitle.swift:4-35`; `Sources/DewApp/TopBar/TitlePill.swift:1742-1748` |
| Text size | `DewType.font/size/height/icon/track/observe`; `agentTextSizeRelayout`, `agentRefontOnTextSize`; chat text base 14 scales from one recipe | `Sources/DewCore/UI/TextSize.swift:55-115`; `Sources/DewApp/DewAgent/AgentTextSize.swift:16-56`; `SelectableText.swift:7-10` |
| Motion | `AnimationPolicy`, `LayerMotion`, `ShimmerBand`, `Pulse`; lint rule 16 requires animation lengths through `Motion` or `// motion: why` | `Sources/DewApp/UI/ShimmerBand.swift`; `scripts/lint.py:77-80` |
| Hidden from agents | All `dew://agents*`, thread chats, recovery code are hidden from `dew` UI/text/screenshot commands via `HiddenFromAgentsProbe` | `Sources/DewApp/Agents/HiddenFromAgents.swift:3-12, 30-40, 98-105` |
| Toast avoid | Register composer frame in `app.toastAvoids` (`ToastPlacement.Avoid(frame:group:centers:)`) so toasts never cover the field | `Sources/DewApp/Shell/Toasts.swift:61-65, 200-220, 297-300`; `Sources/DewCore/UI/Content/ContentFeedbackMath.swift:173-218`; `Sources/DewApp/App/AppState.swift:155-156` |

### 1.2 What is missing for a real assistant chat [V]

- **No runtime/streaming in public code**: no pi/dsh adapter, no token deltas, no stop/cancel,
  no approvals. `AskDewPanel` only echoes the person's bubble (`AskDewPanel.swift:92-123`).
- **No assistant view**: `DewAgentPersonBubble` is the person's bubble (it can render
  another agent's words in a bubble via `byAgent`, `ChatPersonBubble.swift:48-49, 145`, but
  nothing renders markdown/code/tool steps).
- **No markdown block renderer / code blocks / tables**; `SelectableText` shows plain
  attributed text; only inline markdown helpers exist (see table).
- **No streaming text update path**; `SelectableText` builds one `NSTextStorage`; appending
  and re-measuring one row must be built.
- **No tool-step rows/cards, no thinking rows, no usage footer, no error/retry rows, no
  ask-human rows, no screenshot strip, no “Open page” chip.**
- **No inline local approval/ask flow**; `AgentDialogCard(inline:)` exists and its docs say
  it is for an outside agent's ask in its chat, but no public code creates or answers one
  for a Dew-hosted process.
- **No composer owner**: pictures above field, attach button, agent/model chip, Stop
  behaviour while a run is active, toasts avoidance, focus ring. `ChatFieldBox` has the
  hooks; `ChatFieldExtras` is nil in public builds so picture drag/paste/drop via
  `ChatFieldTextView` is off (`ChatFieldTextView.swift:100-119`).
- **No chat list with scroll pinning / jump-to-latest / lazy rows.** `AskDewPanel` uses a
  plain `NSScrollView` over a `Column`; no streaming pin or virtualization.
- **No panel list/history UI**: `AgentPanelMemory` rules and
  `RightPanelState.agentPanel`/`agentPanelDraft` exist (`AgentPanelMemory.swift:4-45`,
  `RightPanelState.swift:160-198`), but public code never constructs `AgentPanelMemory` or
  draws the list (`grep` empty).
- **Agent hub in a public build is effectively blank**: `AppExtras.sidebar?.hubRow` is nil
  → New chat/live wall/section rows are empty (`TabListRows.swift:140-143`), thread icon is
  nil when `threadIcon` is nil (`Favicon.swift:186-200`), thread mark nil, `newHubChat` nil,
  and agent-thread pages have no `DewPageView` (`PageCard.showDewPage` produces nothing when
  `ShellExtras.agentPage` is nil, `PageCard.swift:1353, 1385`). The Agents workspace itself
  is only ensured at launch when `AppExtras.isPresent` (`AppServices.swift:509-510`).
- **Settings** only has the outside-agent group (in public build: Settings › Advanced ›
  Outside agents, `PreferencesView.swift:1231-1236`, `AgentsSettings.swift:16-137`). There
  is no local-agent default/agent folder/file-access/thinking setting.

---

## 2. Proposed UI architecture and new views

### 2.1 File plan (all new public files; names indicative) [P]

`Sources/DewCore`:
- `Model/LocalAgentTranscript.swift` — transcript v1 Codable model, caps, trimming, codec
  result (`ok`/`unreadable`), metadata.
- `Model/AgentThread.swift` — add `Kind.local`; update `isEmpty`/`isUnstartedHubChat`.
- `Model/BrowserLibrary+LocalAgentThreads.swift` — draft/new-chat helpers, panel listing
  filters, `.local` sync exclusion/cleanup hook (or extend existing files).
- `Model/LocalAgentPreferences.swift` — defaults-backed settings model (§4.2).
- `Shell/AgentPanelMemory.swift` — include `.local` in `isListed` (line 104).

`Sources/DewApp/Agents/Local`:
- `LocalAgentRuntime.swift` — protocol + normalized events + install/discovery, provider
  enum (`pi`, `dsh`), model/effort choices, approval/ask request types.
- `LocalAgentPiRuntime.swift`, `LocalAgentDshRuntime.swift` — adapters (task-7/task-2 work).
- `LocalAgentSessions.swift` — app-level per-thread session registry/controller: thread
  state, run state, transcript model, queue, approval map, persistence throttle; views
  observe sessions.
- `LocalAgentChatView.swift` — shared transcript+composer view (panel and hub variants).
- `LocalAgentChatPanel.swift` — right-panel wrapper: `SidePanelHeader`, `.assistant` side
  view; implements `SidePanelExtrasHolder` if per-showing state needed.
- `LocalAgentChatPage.swift` — hub page: `DewPageView`, `HiddenFromAgentsProbe`, reading
  column, frosted backdrop.
- `LocalChatList.swift` — scroll view, lazy row realization, pinning, jump-to-latest,
  scroll anchor, empty states.
- Rows: `LocalAssistantRow.swift` (caption + markdown/code/thinking/tool/approval/ask/
  error blocks), `LocalReasoningRow.swift`, `LocalToolStepRow.swift`,
  `LocalApprovalRow.swift`, `LocalAskRow.swift`, `LocalErrorRow.swift`/`LocalNoticeRow.swift`,
  `LocalMarkdownView.swift` + `LocalCodeBlockView.swift`, `LocalImageStrip.swift`,
  `LocalPageChip.swift`, `LocalAttachmentLine.swift` (`PersonBubbleLine`).
- `LocalAgentComposer.swift` — `ChatFieldBox` subclass (§2.3).
- `LocalAgentPicker.swift` — agent/model/thinking/folder/access menu chip (§4.1).
- `LocalAgentPanelList.swift` — right-panel chat list/history (§3.4).
- `LocalAgentHubRows.swift` — `SidebarExtras.hubRow` views (New chat, Agents at work,
  section headers), `LocalThreadMark` (`ThreadRowMark`), thread icon drawing.
- `LocalAgentLiveWallPage.swift` — minimal `dew://agents` / `dew://agents/live` page
  (option for hub slice; lists working/recent local threads).
- `LocalAgentExtras.swift` — optional extras object if the team goes hook-first (§3.3).

`Sources/DewApp/Settings`:
- `LocalAgentsSettings.swift` — the `Settings.Group` built in the AI/Advanced page.

### 2.2 Visual and layout spec [P]

**Shared layout**

- Panel: width from `rightPanel` (SideViewType.assistant max 40% of window,
  `SideViewType.swift:95`); 15 pt side inset (`DewAgentChatMetrics.sideInset`), 15 pt under
  composer; composer at bottom; transcript scroll between header and composer; header per
  `SidePanelHeader` (close left, title centered, icons right). Title: `Ask Dew` in list /
  empty; in a thread `AgentThreadTitle.attributed` with quiet `pi · ` prefix + thread words;
  unstarted thread: `New chat`. Body font `DewType.font(17, weight: .bold)` scaled by Text
  size (track/rebuild on `DewType.observe`).
- Hub page: `LocalAgentChatPage: NSView, DewPageView`, transparent over the page card's
  frosted backdrop (`.agentThread` is already frosted, `DewPages.swift:25-26`); implement
  `setTopInset`/`cut` exactly like `AcknowledgementsPage.swift:120-145`; reading column
  `min(720, availableWidth - 2*16)` centered (`DewAgentChatMetrics.readingWidth`/
  `columnMargin`); composer in the same column, 15 pt from column sides and bottom; no
  in-page title (the page band/`TitlePill` shows `pi · <words>` with quiet prefix,
  `TitlePill.swift:1742-1748`). Content must sit in a `HiddenFromAgentsProbe`-backed view
  (`HiddenFromAgents.swift:98-105`) so `dew` cannot read or drive it.
- Both skip drawing on card edges; use `PaletteColors`/`StateObservation` for accent and
  palette changes, `DewType.observe` for Text size, rebuild rows at size changes (pattern
  in `AcknowledgementsPage.swift:98-107`).

**Rows, top to bottom within the scroll**

1. **User message** — reuse `DewAgentPersonBubble(app:text:attachments:...)`:
   - Attachments: pictures as 56 pt tiles (`PersonBubbleAttachment.picture`), files as
     `LocalAttachmentLine` implementing `PersonBubbleLine` with
     `DewAgentFileLook.Tile` + name/detail (reuse the chip layout conventions from
     `ReportMediaViews.swift:201-330`).
   - `copyID` per message (e.g. `localAgent.message.<n>.copy`) for Copy on hover;
     VoiceOver label “Copy message”.
   - Optional `status` (`Queued`, `Not sent`) and `accessory` (e.g. “Send now”/“Remove”)
     while a follow-up waits; extend `DewAgentPersonBubble` with a small
     `setStatus(_:)`/accessory update instead of rebuilding the row, or rebuild only that
     row.
   - A small page-context chip above the bubble if a page was attached to the question
     (phase 2, see §5.2 `PageContext`).
2. **Assistant turn** — leading, column-width, 14 pt text (`SelectableText.chatFontSize`),
   spacing 8 pt between blocks, 14 pt from the user bubble above; caption row at start:
   `agent icon (16) + pi (12 medium secondary) + optional model/effort (11 secondary)`; a
   copy-answer icon button appears at the end of the turn on hover (or beside the caption
   on hover), `TabActionIconButton(symbol: "doc.on.doc")` + `ToolTip`, copying the whole
   assistant text. Copy buttons are quiet, 85% on hover (pattern `ChatPersonBubble.swift:
   206-224, 450-463`), always laid out, no height change.
   - **Markdown text block**: rendered by `LocalMarkdownView` (see §2.4) into
     `SelectableText`; links call `openLink` (opens pages in Dew, §6.3); VoiceOver reads it
     as static/selectable text. Multiple text blocks per turn are separated by 8 pt.
   - **Code block**: `LocalCodeBlockView`: full column width, fill primary 5% light / 9%
     dark (well, like `AgentDialogList`), r8, 10×12 pt padding, monospaced 12 pt
     (`DewType.font(12, design: .monospaced)`), selectable, no background blur; header row
     with language label (optional) and Copy button; horizontal scroll inside for long
     lines (or wrap; propose horizontal scroll to preserve code); max height ~320 pt with
     inner vertical scroll, or full height for <= 30 lines; “Show all” not needed if
     inner scrolling. No syntax highlighting in v1 (phase 2).
   - **Thinking row**: quiet disclosure above the text: `chevron.right` + `Thinking` while
     streaming (animated dots drawn as layers, not text ellipsis) or `Thought for 4s` when
     done; collapsed by default; expanded shows 13 pt secondary reasoning text, indented
     12 pt with a 1 pt primary 10% leading rule, selectable; hidden when setting `Show
     thinking` is off; VoiceOver label “Thinking, 4 seconds” with expanded state.
   - **Tool step**: `LocalToolStepRow`, 6–8 pt between steps, collapses to one line:
     icon (16, tool-dependent) + title 13 medium (`Run command`, `Read file`, `Edit file`,
     `Write file`, `Open page`, `Search`, `Take a screenshot`, fallback `Use <name>`) +
     detail (12 secondary, one line, monotonically clipped: command line or file path) +
     status (small spinner while running, quiet check when done, red `exclamationmark.triangle.fill`
     on error/deny, `Stop` square on stopped) + duration 11 secondary; chevron for
     expand. Expanded: `AgentInsetCardWell`-style carved well (r8) with monospaced 12 pt
     selectable args and result previews, error result in red-ink left bar, screenshot
     strip, “Open page” chip, and Copy buttons for command/output. Max preview height
     ~180–240 pt with inner scroll; full output beyond store cap available through a
     “Show full output” action if `resultPath` exists (phase 2) or a note that it was
     clipped. For parallel tools, order by `startedAt`.
     - Live update: while running, partial output appended in the same row (no full list
       relayout). Approval appears as its own block immediately after the tool call (pi
       emits approval after `tool_execution_start` [R]).
   - **Inline approval card**: pending → `AgentDialogCard(inline: true)` inside an
     `LocalApprovalRow` (full column, `height(width:)`); answered → same row replaced by a
     compact one-line record (`Allowed once` / `Allowed for this chat` / `Always allowed` /
     `Denied` / `Stopped` / `Expired when Dew closed`) with tool icon and title; no dead
     buttons. For pending browser per-site asks: do not render here; they use Dew's
     existing permission cards/needs-you corner (§6.2).
   - **Ask-human card** (pi `select`/`input`/`editor` [R]): inline card with question as
     title, optional context text, choice buttons (select) or a growing text field /
     small text view (input/editor) plus `Send` and `Cancel`; answered record as above.
     No such channel for dsh ACP [R]; skip.
   - **Error block**: `LocalErrorRow`: small warning icon + title (`pi stopped with an
     error`, `dsh couldn't start`, `Couldn't reach the model`, etc.) + detail (selectable
     stderr tail/message, 12 pt, max 6 lines with disclosure) + actions `Retry` and `Copy
     Details`; retry re-runs the turn (§6.4). Non-fatal info (`Stopped`, `Resumed session`,
     `Started a new session`) uses `LocalNoticeRow` (11–12 pt secondary, no card).
   - **Usage footer** (optional, phase 2): under a settled turn, 11 pt secondary:
     `12.4k tokens · 38s` (only when runtime supplies usage; no ellipsis).
3. **Exchange spacing**: 26 pt between a finished exchange and the next user bubble
   (`DewAgentChatMetrics.exchangeSpacing`); 12 pt between a user bubble and its assistant
   turn; 8 pt between assistant blocks; 6–8 pt between tool steps; 12 pt around approval
   cards. No rules/dividers.

**Empty / first-run states**

- Hub New chat (unstarted): centered in the reading column above the composer:
  title 17 bold `What should pi do?` (agent name dynamic); subtitle 13 secondary
  `It can read and change files in your working folder, and use pages in Dew.`; no
  illustration (Dew has no chat empty-state art; keep short/plain per AGENTS.md).
- Panel with no thread / new chat: same content under the `Ask Dew` header; if no page is
  open, omit “and use pages in Dew” (or keep general).
- No agent installed: title `No local agents found`; subtitle `Install pi or dsh, then
  check again.`; button `Check again` (reuses the “Check again” pattern in
  `AgentsSettings.swift:28-44`).
- Agent installed but not signed in: error row with `pi isn't signed in` / `dsh isn't
  signed in.`, `Run <agent> in Terminal to sign in, then try again.`, and `Retry`; no
  credential UI in Dew (reuses local sign-in, [R]).
- All strings plain: no em dash, no trailing ellipsis on labels/buttons/menu items
  (`scripts/lint.py:63-68`). Status lines with in-progress words use ternary/status
  (“Running”, “Thinking”) and animated dots, never a label ending in `…`.

**Composer**

- `LocalAgentComposer: ChatFieldBox`:
  - `placeholderOptions`: panel/hub draft: `["Message pi", "Ask pi anything"]`; if page
    context is wired later add `"Ask about this page"` first (longest fits whole, pattern
    `ChatFieldBox.swift:169-180`); existing thread: `["Message pi"]`. Agent name dynamic.
  - `topRoom`/`placeTop`: attachment preview row when attachments exist (chips wrap using
    `DewAgentChip.size(maxWidth:)` + `DewAgentChip.pictureGap`; 8 pt gap above field), and
    optionally a queued/working status line; height 0 when none.
  - `controlsBeforeSend`: `[LocalAgentPicker]`, optionally `Attach` (`TabActionIconButton`
    with `paperclip`, opens `NSOpenPanel` for images/files) and `Stop` while running with
    text typed. Keep to 2 visible controls on the narrow panel: picker + attach.
  - `showsFocusRing = true`, `focusRingColor = accent` with 2 pt ring (as `ChatFieldBox`
    outline expects, `ChatFieldBox.swift:18-19, 189-192`).
  - `send` ids: panel keeps `dewAgent.chat.send`/`dewAgent.chat.stop`; hub uses
    `localAgent.chat.send`/`stop` (or `agents.composer.send/stop` defaults; pick one and
    keep tests consistent). `send.update(stops: running && trimmed.isEmpty, enabled:
    !trimmed.isEmpty || running, tip: running && trimmed.isEmpty ? "Stop" : "Send")`.
  - Submit: Return or Send. If running: queue as follow-up (status `Queued`), clear field;
    when field empties the button becomes Stop again. If not running: start turn.
    Esc in field: if running, stop run (keeping partial transcript); else default (release
    keyboard). Esc never answers an approval card (cards are clicks/VoiceOver only,
    matching `AgentDialog.swift:300-304`).
  - `clickRegion = composer` so clicks elsewhere release the keyboard as Esc does
    (`ChatFieldTextView.swift:208-234`, `AskDewPanel.swift:56-58`).
  - Register its frame (and preview row, grouped) in `app.toastAvoids` so toasts lift
    above it and center on it (`ToastPlacement`, `AppState.swift:155-156`); remove on
    `viewWillMove(toWindow:nil)`.
  - For panel: `field.answersAskDewKeys = true` so ⌘A/⌥⌘A closes the panel while typing;
    hub page: false (`ChatFieldTextView.swift:56-58`).
  - Drag/paste/drop: implement `ChatFieldExtras` in the extras object (return
    `DewAgentPicturePasteboard.dragTypes`, `hasPictures`) **or** subclass
    `DewAgentFieldTextView`/override `acceptableDragTypes` in the composer to register
    `DewAgentPicturePasteboard.dragTypes`; set `field.onPictures` to accept
    `DewAgentPicturePasteboard.sources(pasteboard, limit:)` (async load with
    `DewAgentPicturePasteboard` + reduce to JPEG/thumbnail via ImageIO or
    `DewReportMediaPrep` patterns); set `takesPictures` accordingly. See §5.3 attachment
    limits.
  - Focus: the panel takes the field's keyboard on first show and when the side view is
    shown again (`AskDewPanel.swift:63-83` pattern); hub page focuses the field when the
    page becomes front (or on click into it); don't steal focus when merely backgrounded.

### 2.3 Agent/model/context chip [P]

`LocalAgentPicker: NSView` (in composer `controlsBeforeSend`), 28 pt high, composed of
agent icon (16; pi/dsh glyph or `apple.terminal.fill` fallback via `AgentAskIcon` pattern)
+ agent name 12 medium + `chevron.down` 10 semibold; opens a `DewMenuList` popover
(`DewMenuList.swift:86-110`) anchored at the chip; hover/fill like `AgentDialogDropdown`
(`AgentDialog.swift:879-1043`) or `BasicButton`. Accessibility role `.popUpButton`, label
`Agent: pi`, value `pi, <model>, <thinking>`, id `localAgent.picker` (tag); menu label
`Local agent`.

Menu items (flat `DewMenuItem` sections; `DewMenuList` renders sections inline):
- Section `Agent` (only while the chat is a draft / no transcript): `pi` (checked),
  `dsh` (checked). Once a turn exists, omit this section (agent is fixed per chat).
- Section `Model`: `Agent's default` + runtime-advertised model titles (from pi
  `get_available_models` / dsh `configOptions`, [R]); checked current; disabled while a
  run is active. Refresh when the runtime connects.
- Section `Thinking`: `Agent's default`, `Off`, `Low`, `Medium`, `High` (map to pi
  `thinkingLevel` values / dsh `reasoning_effort` advertised choices, [R]); checked
  current; disabled while running.
- Section `Working folder`: display current path as a header; `Choose Working Folder`
  (`NSOpenPanel`, directories only), `Use Home Folder`; only enabled before the first
  turn (dsh/pi sessions are tied to cwd [R]); after start it is shown as a non-actionable
  item or in tooltip.
- Section `File access`: `Workspace files` (default), `Read only`, `No sandbox`; only
  before the first turn for dsh (permission tier sticky per session [R]); pi can also
  apply per turn via bridge gating, but keep same rule for predictability.
- Section `Browser access`: a status row (`Browser access: On` or `Off`); when off, an
  item `Open Outside Agents Settings` (opens Settings › Advanced; see §4.3). Not a toggle
  here; the switch lives in Settings.
- Divider, `Local agent settings` (opens Settings › Advanced).
When a run is active, Model/Thinking items are disabled with the menu still openable to
inspect choices (or omit disabled rows and show current values). Use
`DewMenuItem.button(_:checked:enabled:action:)`.

### 2.4 Markdown rendering [P]

No public chat markdown renderer exists. Propose `LocalMarkdown`:

- **Parser**: line-oriented block parser: paragraphs, ATX headings (`#`–`####`), fenced
  code (` ``` `), bullet lists (`-`, `*`), numbered lists, blockquotes, horizontal rule;
  tables rendered as plain monospaced text in v1 (or phase 2 `NSTextTable`). Inline spans:
  bold, italic, inline code, links `[text](url)`, bare URLs (autolink), escapes.
  Prefer Foundation `AttributedString(markdown:options:)` for inline spans (already used
  in `ToolTip.swift:661`) and keep block parsing ours so code fences/headings get their
  own views; cache parsed blocks per block text+width.
- **Rendering**: each text block -> `SelectableText(NSAttributedString, openLink:)` built at
  `SelectableText.chatFontSize` (14) with `DewType.font` at use; headings size/weight
  relative to the recipe; code blocks -> `LocalCodeBlockView`; inline code -> monospaced
  12.5 within primary 7% rounded 4 pt run background (or plain monospaced + color if
  simpler; propose a soft background per run is not trivial in TextKit; fallback:
  monospaced text in secondary ink). Link attributes use `.link` + `DewType` colors and
  `openLink`; `SelectableText.textView(_:clickedOnLink:at:)` already routes them
  (`SelectableText.swift:57-60`). Paragraph style: 2 pt line spacing (as bubble, 14 pt
  text), standard line-break strategy, `.byWordWrapping`.
- **Streaming**: for the active text block, re-render at most every 33–50 ms (see §6.1);
  at completion, final render. If markdown re-parse during streaming is too costly for a
  very large block, render the incomplete tail as plain text and parse once at block end
  (preserves stable output).
- **Text size**: build fonts from `DewType.font` at render time; on `DewType.didChange`
  rebuild visible/active rows (pattern `AcknowledgementsPage.swift:98-107`) instead of
  flattening runs.
- **Selection**: settle-time `SelectableText` selection works as today; during streaming,
  selection/caret inside the active block may reset on each re-render (acceptable; note in
  spec). `scrollsIntoView = false` for all chat rows (so resizing/streaming doesn't yank
  the list; `SelectableText.swift:66-84` already designed for this).
- **Accessibility**: `SelectableText` is an NSTextView; set role/label where needed; don't
  repost announcements per delta (see §6.5).

### 2.5 Scroll list, pinning and performance [P]

`LocalChatList: NSView` (or `LocalChatScroll`):

- Structure: `NSScrollView` (no background, vertical scroller autohide, border none) over
  a flipped `NSView` document; row models are a flat list of `LocalChatRow`
  (`.user`, `.assistantHeader`, `.assistantText`, `.code`, `.reasoning`, `.tool`,
  `.approval`, `.ask`, `.error`, `.notice`, `.usage`) derived from the transcript; a
  streaming turn updates only its tail rows.
- Lazy realization: copy `AcknowledgementsPage`'s approach (`AcknowledgementsPage.swift:
  219-330`): measure each row's height at column width, cache in a dictionary keyed by
  row id+width (invalidate on width/Text size change/row data change), realize only rows
  intersecting visible rect ± overscan (approximately one screen), release far rows (keep
  heights), 3-pass layout while new heights are measured; strip to estimate for unmeasured
  rows. For ≤ ~80 rows a simple all-realized path is acceptable, but design the lazy path
  from the start for big transcripts.
- Column width: full width − 2×15 (panel) or centered 720 within available width minus
  2×16 (hub); with legacy scrollers, use `NSScroller.preferredScrollerStyle`/`contentWidth`
  correction so the column does not jump (`AcknowledgementsPage.swift:231-240`).
- Pinning: maintain `pinnedToBottom` (initial true; content top within 24 pt of bottom).
  User scroll (wheel/scrollbar/drag/keys) updates it; if `!pinned`, do not auto-scroll on
  stream growth. On a new user message or a user-initiated Send, force pin + scroll to
  bottom. When `!pinned` and new content (or a pending approval) arrives, show a floating
  `Jump to the latest` pill above the composer: `EmbossedCard` with `liveGlass = true`,
  `onCard = true`, 28 pt high, accent label, click scrolls to bottom and pins
  (`EmbossedCard.swift:38-45` is explicitly for this control); respect Reduce Motion
  (`AnimationPolicy`) and keep the pill out of the transcript layout (overlay). No unread
  count needed in v1.
- Width changes (panel divider, window resize, split screen): preserve the top visible
  row and its offset; re-measure lazily (don't jump to bottom unless pinned). Use
  `NSScrollView` bounds-change notifications; avoid layout in `layout()` that reads
  observed state (observe into stored values first, as the codebase does).
- Streaming: only the active row updates; re-measure that row, adjust document height,
  and keep bottom pinned by shifting scroll to bottom; use `LayerMotion`/no animation for
  scroll offset (instant) and reduce motion for the pill. Coalesce delta updates to
  ~20–30 Hz; never re-layout the whole list per token.
- Large transcripts: cap realized rows; tool result previews are clipped; markdown cache;
  do not rebuild attributed strings for settled rows; drop offscreen row views and
  re-create from transcript on scroll-back (cheap parse). Target: 2,000 rows / 1 MB
  transcript scroll without main-thread stalls (measure with existing E2E metrics).
- Empty states inside the list area when no rows.

### 2.6 Accessibility, lint and design-rule checklist [V]+[P]

- Every new click/drag/hover/menu handler carries a `// Pointer action: ...` mark
  (`lint.py` rule 2). Plain buttons use `// Pointer action: none — a button`; hover looks
  use `// Pointer action: none — the hover look`; drag/drop use existing
  `dew-agent-attach-drop`; contextual menu on list rows use existing
  `dew-agent-chat-menu` (`DewPointerActions.swift:147-152`). New semantic pointer actions
  only if a genuinely new gesture is added, and then add to `DewPointerActions.all`.
- No system tooltips: use `ToolTip` (`lint.py` rule 1).
- No SwiftUI (`lint.py` rule 8).
- Labels/buttons/menu items/placeholders never end in `…`/`...` (`lint.py` rule 14);
  status words (“Thinking”, “Running”) may animate dots drawn in layers.
- Every animation length goes through `Motion`/`AnimationPolicy` or carries
  `// motion: <why>` (`lint.py` rule 16). Use existing hover/transition patterns.
- Text follows `DewType` size: labels `DewType.track` or rebuilt on change; text views
  `agentRefontOnTextSize`; `SelectableText` recipe 14 scales once (`SelectableText.swift:
  7-10`). Avoid fixed `NSFont.systemFont(ofSize:)` (`lint.py` text-size rule).
- No `overDesktop`/clear-glass choices added; reuse `EmbossedCard` defaults, `liveGlass`
  where needed (`lint.py` rule 15).
- VoiceOver: set identifiers/labels for controls (`Copy answer`, `Stop`, `Send`,
  `Jump to latest`, `Agent: pi`, `Show details`, `Hide details`, `Allow once`, ...); row
  containers as groups with meaningful labels; announcements via
  `NSAccessibility.post(.announcementRequested)` as in `SharedNames.swift:18-27` and
  `LazySearchAnswerAboveBar.swift:205-214` for approval requests (high priority), errors
  and answer completion (medium) — never per token. Approval card buttons are real
  `PromptCard.ActionButton`s with `accessibilityPerformPress`
  (`PromptCard.swift:1232-1237`); note existing inline cards are clicks-only and not in
  the key loop (`AgentDialog.swift:300-304`). For keyboard-only users, propose adding an
  axe/keyboard path: when a request is pending, expose custom accessibility actions on
  the pending row (Allow once / Don't allow) and/or make the split button key views when
  Full Keyboard Access is on; never bind Return to Allow. Track as an explicit
  accessibility improvement in the approvals slice.
- Light/dark: all colors from `app.palette`/semantic label colors; embossed cards and
  wells handle dark themselves; captures in both appearances for E2E/PR.

---

## 3. Agent hub + AgentThread integration

### 3.1 What public `AgentThread` machinery already supports [V]

- **Model**: `AgentThread` fields (`id`, `kind`, `agentName`, `title`, `sourceWorkspaceID`,
  `sourceProfileID`, `surface`, `tabID`, `folderID`, `sessionID`, `transcript`, `state`,
  `runID`, `pendingRequest`, times, `titleSource`, `leadID`) and helpers (`displayTitle`,
  `isEmpty`, `isUnstartedHubChat`, `isDueForArchive`, `isUnread`, `hubSection`,
  `provisionalTitle`) — `Sources/DewCore/Model/AgentThread.swift:10-27, 39-105, 180-262`.
  `Kind` is raw-string stored; unknown kinds read as `.outside` (`:10-27`, `SessionStore.
  swift:542-557`). `Surface` is `.panel/.hub/.outside` (`:30-35`).
- **Persistence**: one `agentThread` row with `transcript` TEXT and `sessionId`, plus
  `agentThreadEvent` rows (`AppDatabase.swift:352-378, 406-420`; `Records.swift:184-215`;
  `SessionStore.swift:508-525, 542-557`). `SessionStore` debounces flushes (150 ms) and
  batches dirty rows (`SessionStore.swift:90-97, 145-165, 347-355`). No size cap on
  transcript in public code; it is treated as opaque owner JSON.
- **Hub workspace and sidebar**: `ensureAgents()` (Dew-owned, always after Junk drawer,
  Personal) (`BrowserLibrary.swift:294-323`); `AgentHubRows` builds live wall, New chat,
  Chats, Working, Archived + thread rows/cards (`AgentHubRows.swift:14-65, 68-160`);
  `AgentHub` helpers (`isNewChat`, `showsNewChat`, `wantsNewChat`, `chatRow`,
  `isFolded`, `card`, `threads`) (`:70-160`); rows are ordinary `TabRow`s, so titles,
  folders, cards, unread/thread icon slots already exist.
- **Actions**: create/open thread + hub tab (`openAgentThread`, `:10-27`), promote to
  folder (`:28-46`), place/open page in thread (`:47-63`), open in hub (`:89-113`), open
  chat (`:115-155`), live wall (`:157-180`), note use (`:182-191`), archive/unarchive/
  sweep/done (`:230-333`), confirm/delete (`:334-375`), remove empty hub chats (`:388-400`),
  titles (`:423-459`), read marks (`:460-463`).
- **Hub chat menu**: `AgentHubChatMenu.items` already provides Rename, Show/Hide Pages,
  New Page in Chat, Paste Link into Chat, Copy All Links, Archive/Unarchive, Delete Chat
  (`AgentHubChatMenu.swift:11-49`); used before `Menus.items`/`threadMenuItems`
  (`Menus.swift:213-218`). `SidebarCreateMenu` turns `+`/New Page into New Chat in Agents
  and calls `SidebarExtras.newHubChat` (`SidebarCreateMenu.swift:390-397, 478, 492`);
  `hubEnteredAfterAway` is called by `BrowserActions.goToWorkspace` when
  `AgentHub.wantsNewChat` (`BrowserActions.swift:1970`; `ActionEffects.swift:158-160,
  293-303`).
- **Titles/icons**: `AgentThreadTitle.attributed` draws `<agent> · ` quiet prefix; `TitlePill`
  uses it for agent-thread tabs (`TitlePill.swift:1742-1748`); `Favicon` asks
  `SidebarExtras.threadIcon` for agent-thread rows (`Favicon.swift:186-200`);
  `TabRow` asks `SidebarExtras.threadMark` and lays it at the title's end
  (`TabRow.swift:2236-2247`); `AgentThreadIconLook` currently has
  `outside/agentName/working/lit/mark` (`AgentThreadIconLook.swift:4-23`).
- **Panel state**: `AgentPanelView` (`.list`/`.thread(UUID)`), `AgentPanelShown`,
  `AgentPanelPointer`, `AgentPanelMemory` (8 h resume, needs-you priority, recent list,
  age labels, account-scoped defaults key), `RightPanelState.agentPanel`,
  `assistantEntry`, `onAssistantEntry`, `agentPanelDraft` (`AgentPanelMemory.swift:4-148,
  163-198`; `RightPanelState.swift:160-198`; `AppState.swift:360-365`).
- **Hidden from agents**: all agents pages and threads are hidden via probes
  (`HiddenFromAgents.swift:3-40, 98-105`); hub pages are already treated this way.

### 3.2 What is nil in the public build and what each hook blocks [V]

| Hook (protocol) | Public caller | Effect when nil |
|---|---|---|
| `ShellExtras.askDewPanel(app:)` | `SideViews.swift:96-99` | Ask Dew panel is echo-only `AskDewPanel` |
| `ShellExtras.openAskDew(app:)` | `SideHome.swift:255-259` | Side-home Ask Dew falls back to `show(.assistant)` (still opens `.assistant` → our panel if mounted) |
| `ShellExtras.agentPage(app:tab:page:liveChat:)` | `PageCard.swift:1353, 1385` | agent-thread/agents pages render nothing (blank over backdrop) |
| `ShellExtras.agentPageRoute(app:tab:)` | `PageCard.swift:1338-1340, 1374` | thread/kind changes not part of card identity → wrong page kept |
| `ShellExtras.agentChat(containing:)` | `PageCards` (click focus) | clicks in chat field don't focus its pane (minor for hub) |
| `ShellExtras.hubLiveChat(_:over:)` | `PageCard.swift:571, 931`, `PageCard` | nil is fine for local agents (no setup live chat) |
| `ShellExtras` other members (`reportLayer`, `pageOverlays`, `pageOverlay`, `agentNotice`, `isPicking`) | overlays / AgentOverlays | no-ops if stubbed |
| `SidebarExtras.hubRow` / `isHubRow` | `TabListRows.swift:140-143` | New chat, Agents at work, section headers are empty rows |
| `SidebarExtras.threadIcon` | `Favicon.swift:186-200` | thread rows have no icon (nil image) |
| `SidebarExtras.threadMark` | `TabRow.swift:2236-2247` | no ✋/unread dot on hub thread rows |
| `SidebarExtras.newHubChat` | `SidebarCreateMenu.swift:395` | `+`/New Chat in hub does nothing |
| `AppChatExtras.hubEnteredAfterAway` | `AppEffects.swift:760`, `BrowserActions.swift:1970` | entering hub after 12 h does not open New chat |
| `AppChatExtras.windowStarted` | `AppState.swift:440` | window opening on hub gets no New chat |
| `AppChatExtras.assistantEntry` | `AppState.swift:364` | panel must observe `rightPanel.assistantEntry`/`agentPanel` itself; no resume/list decision |
| `AppChatExtras.threadMenuItems` | `Menus.swift:216` | only non-hub-chat thread page menu; hub chats use `AgentHubChatMenu` already |
| `AppChatExtras.countAtRestart` | `AppState+Backend.swift:110-115` | quit/restart warning doesn't count local runs |
| `AppChatExtras.holdsAskDewPanelOpen` / `askDewPanelCollapsed` | `AppState.swift:928`, `AppState.swift:983` | auto-collapse preference may close panel; our own panel can manage/ignore |
| `AppChatExtras.panesLeft`, `perform`, `reword`, … | quit/close/AI actions | no-op; local chat opens via `.toggleAssistant`, not `perform` |
| `ChatFieldExtras` | `ChatFieldTextView.swift:100-119` | drag/paste/drop of pictures treated as text/path |
| `AppCoreExtras` (quit/account hooks) | `AppServices`/`AppDelegate` | our runtimes need another lifecycle hook or public patch |
| `AppExtras.isPresent` | `AppServices.swift:509-510` (ensureAgents), `AgentDialog.swift:193-198`, `HindsightSettings.swift:205`, `OnboardingSystem.swift:979`, `BackendWiring.swift:157` | Agents workspace not ensured; some copy differs |
| `DewExtras.core` / `DewExtras.hasPrivateFeatures` | `BrowserActions+AgentThreads.swift:366` (`removeChatFiles`), `Modal.swift:198-201` (settings host), `BrowserLibrary+AgentThreads.swift:145` (settle) | no private cleanup; public settings hosts on Advanced; avoid implementing `DewCorePrivateExtras` (would flip `hasPrivateFeatures` and move agent settings host to a hidden AI tab) |

Note: if we create an extras object implementing `ShellExtras`/`SidebarExtras`/`AppChatExtras`/
`AppCoreExtras`, those protocols have **no default implementations** in public code
(`ShellExtras.swift:12-38` = 17 members; `SidebarExtras.swift:12-34` = 10;
`AppChatExtras.swift:11-61` = 24; `AppCoreExtras.swift:5-45` = 16). Either implement all
requirements as no-ops or add public protocol extension defaults in the fork (recommended
if hook-first; private conformer is unaffected).

### 3.3 Minimum hooks [P]

**(a) Right-panel chat only (MVP)** — easiest path: **no hook at all**; mount a public
`LocalAgentChatPanel` in `SideViews.swift:96-99` (choose it when local chat is enabled,
else keep `AppExtras.shell?.askDewPanel ?? AskDewPanel`) and reuse the existing
`.assistant` side view, `SideHome` Ask Dew row, `.toggleAssistant` fallback
(`AppState+Backend.swift:66-85`), `RightPanelState` entry counters, and `SideViews`
lifecycle. Do not create `DewAppPrivateExtras` yet → no `AppExtras.isPresent` side effects
(no empty Agent hub workspace). **If hook-first is required**, minimal set:
`ShellExtras.askDewPanel(app:)` (return `LocalAgentChatPanel`), optionally
`ShellExtras.openAskDew` (return true after opening `.assistant`; not required),
`ChatFieldExtras` for picture drag/drop (or subclass the field), and possibly
`AppChatExtras.assistantEntry` if the panel list/resume is in MVP. Be aware implementing
the extras object sets `AppExtras.isPresent` true → `ensureAgents()` at start
(`AppServices.swift:509-510`), leaving an empty Agents workspace unless `hubRow` is also
implemented or the gate is changed; either implement minimal `hubRow` (New chat/header/
live wall) or patch `AppServices.start` to `ensureAgents()` only when local+hub are enabled.

**(b) Full hub threads + New chat + history** — hook set (if hook-first):
- `SidebarExtras`: `hubRow` (`.newChat`, `.liveWall`, `.hubHeader(section,count)`),
  `isHubRow`, `threadIcon`, `threadMark`, `newHubChat`.
- `ShellExtras`: `agentPage` (thread chat page; also `.agents`/live wall if implemented),
  `agentPageRoute` (identity = thread id + kind/local marker; plus agents/live page),
  `agentChat(containing:)` (optional), `hubLiveChat` can stay nil.
- `AppChatExtras`: `hubEnteredAfterAway`, `windowStarted`, `assistantEntry` (panel entry/
  resume/list), `countAtRestart`, `holdsAskDewPanelOpen`/`askDewPanelCollapsed` (if panel
  history), optionally `threadMenuItems` (panel list menu); others no-op.
- `AppCoreExtras`: quit/account lifecycle (`savingRunningChats`, `savingRunsForQuit`,
  `terminating`, `accountClosing`, `accountOpened`, `letGo`), or public patches in
  `AppDelegate`/`AppServices` to stop/flush local runtimes.
- Model closures/patches: `actions.onAgentThreadsStopping`, `library.agentThreadIsLive`/
  `actions.agentThreadIsLive`, `library.onAgentThreadsLeft`, delete cleanup
  (public `deleteAgentThread` calls only `DewExtras.core?.removeChatFiles` at
  `BrowserActions+AgentThreads.swift:366` → add a public local cleanup call there or
  observe thread removal); `AppServices.start` ensureAgents (via `isPresent` or patch).
- Direct-public alternative (recommended for a fork, less ceremony): edit
  `SideViews.swift`, `PageCard.showDewPage`, `TabListRows.swift:140-143` (fallback rows),
  `Favicon.swift:196` (fallback icon), `TabRow.swift:2236` (fallback mark),
  `SidebarCreateMenu.swift`/`AppEffects`/`AppServices` for New chat/ensureAgents; keep
  existing private hooks checked first so a future private overlay still wins. This
  avoids implementing four large protocols and avoids the `AppExtras.isPresent` side
  effects. Pick one path early and record it in the task notes.

### 3.4 Thread kind: add `.local` [P]

Recommend a new case `AgentThread.Kind.local` (raw value `"local"`), `agentName` `"pi"` or
`"dsh"`, `surface` `.panel` or `.hub`. Rejected alternatives:

- **`.dewAgent`** works with `isEmpty`/`isUnstartedHubChat`/`AgentPanelMemory.isListed`
  and `workingAgentThreadCount` with zero model edits, but mislabels pi/dsh chats as Dew
  Agent: private/DewExtras builds would try Dew Agent's run-journal recovery, turn
  mirroring (`BrowserLibrary+AgentThreadSync.swift:84-85`), cloud sync as Dew Agent, and
  the icon defaults to the Dew mark. It would also collide with real Dew Agent threads in
  the user's data if they ever use the official build. Not recommended.
- **`.outside`** is closest semantically ("another agent's session"), and works in hub/
  title/icon code, but is excluded from `AgentPanelMemory.isListed` (`:104`),
  `isEmpty`/`isUnstartedHubChat` (`AgentThread.swift:193, 203`), so New chat/live-row
  rules, empty-chat cleanup and list/resume must be reinvented in our own draft model;
  private/older builds would treat it as a `dew replies` outside-agent session. Not
  recommended.
- **`.local`** needs a short, bounded set of predicate updates (below) and gives correct
  semantics. Older builds read unknown kind as `.outside`
  (`SessionStore.swift:542-557` comment) — they can still show the thread as an outside
  agent's chat; the transcript is ignored (not corrupted). No DB migration is needed
  (kind is a string column, `AppDatabase.swift:355`). Private merge compatibility is
  unverified [R]/assumption; exclude local threads from sync so private Macs don't
  receive them.

Exact updates for `.local` [V lines, P change]:

1. `AgentThread.swift:10-27`: add `case local = "local"` and init switch.
2. `AgentThread.isEmpty` (`:191-195`) and `isUnstartedHubChat` (`:202-206`): accept
   `kind == .dewAgent || kind == .local` (New chat semantics and empty-chat cleanup).
3. `AgentPanelMemory.isListed` (`:103-105`): accept `.dewAgent || .local`.
4. `AgentThreadIconLook` (`src/DewApp/Sidebar/AgentThreadIconLook.swift:17-23`): expose
   enough to distinguish local (e.g., add `local` bool or `kind` string) so our
   `threadIcon` hook can draw pi/dsh marks; `outside` stays false for local; `mark` should
   not default to the Dew mark for local (set `mark = thread?.kind == .dewAgent ? ... : ""`),
   or let the hook ignore it.
5. `BrowserLibrary+AgentThreadSync.agentThreadSyncs` (`:26-31`): return `false` for
   `.local` (keep local chats on this Mac; avoids sending a kind older/private builds read
   as `.outside` and avoids `LiveSyncService` delivery switch default at
   `LiveSyncService.swift:727`). `LiveAgentThreads` sends raw kind/agentName if ever
   synced; no transcript (fields at `LiveAgentThreads.swift:38-66`), so sync would be
   lossy anyway.
6. `BrowserLibrary+AgentThreads.settleInterruptedAgentThreads` (`:139-152`): ensure
   `.local` always settles after relaunch even if `dewAgentRecovers` is true:
   `let recovers = dewAgentRecovers && thread.kind == .dewAgent; let settles = { !$0.isRemote && ($0.kind == .local || !recovers) }` (or equivalent).
7. `BrowserLibrary.dewAgentRunningThreadCount` (`:90-93`): leave as `.dewAgent` only (it
   drives Dew Agent's own quit/recovery); `workingAgentThreadCount` (`:90`) already counts
   all kinds and drives hub tile gray/✋ (`Workspace.swift:416-421`). For quit warnings use
   `AppChatExtras.countAtRestart` (`.stop` count) or a public addition.
8. `BrowserLibrary.renameFormerOwnAgentTitles` (`:328`) and `AgentThread.agentName(_:kind:)`
   (`:134-136`) only affect Dew Agent; leave.
9. `DewPage.agentThread.title` (`DewPages.swift:33`) returns "Dew Agent"; tabs normally
   carry the thread title. Optionally change fallback to "Chat" for a local-only fork
   (low risk; check tests that assert "Dew Agent" fallback).
10. `AgentThreadEvent` mapping: no new event kinds. Do not write events for `.local`
    (transcript is canonical). If cross-Mac/sync is desired later, mirror concise
    `say`/`step` events (4 KB cap, `AgentThreadEvent.swift:33-35, 88-101`) or design a
    blob channel; do not shrink assistant output to 4 KB.

Fields to set for local threads [P]:

- `kind: .local`; `agentName: "pi"` or `"dsh"`; `surface: .panel` (panel) or `.hub` (hub
  New chat); `title: nil` until first question, then `AgentThread.provisionalTitle(question)`
  with `titleSource = .provisional` (later user rename → `.person` through
  `setAgentThreadTitle`); no auto LLM naming in v1 (`wantsDewAgentName` irrelevant for
  `.local`; leave rename menu working).
- `sourceWorkspaceID`: panel = current workspace at start; hub New chat = `nil` (matches
  public test fixture in `AgentHubRowsTests.swift:65-72`, Personal); `sourceProfileID` =
  source workspace profile or `BrowserProfile.personalID`; `surface`: `.panel`/`.hub`;
  `sourceIsPrivate` = source workspace's `isPrivate` (for panel; false for hub).
- `sessionID`: runtime resume handle (pi session file/id from `get_state` [R]; dsh ACP
  session id [R]); `externalConversationID` nil; `executionMacID` nil; `isRemote` false;
  `runID` = fresh UUID per active run; `pendingRequest` = approval/ask while waiting
  (`id` = runtime request id, `runID`, `title` short like `Run a command`/`Edit file`),
  cleared on answer/stop/relaunch.
- `state`: `.working` while starting/running, `.needsYou` while a pending approval/ask
  awaits the person, `.idle` after settle/stop/error. `lastActivityAt` on every event;
  `lastMessageAt` on user send and assistant settle; `readAt` via `markAgentThreadRead`
  when shown/visible answer; `usedAt` via `noteAgentThreadUse` on human open.
- `transcript`: JSON v1 (§5); encoded/persisted per §5.3.

New chat / draft / live rules [P]:

- **Hub New chat**: create `AgentThread(kind: .local, agentName: defaultAgent,
  sourceWorkspaceID: nil, sourceProfileID: BrowserProfile.personalID, surface: .hub,
  sourceIsPrivate: false)`, `actions.openAgentThread(thread)` then
  `actions.openAgentThreadChat(thread.id)`. While the chat is open with nothing asked,
  `agentThreadIsLive` stays false → `AgentHub.showsNewChat` is true and the chat has no
  row (`AgentHubRows.swift:92-104`); once the first question/run starts, mark it live
  until the first transcript persists (and keep true while a run is active/unsaved), then
  `isUnstartedHubChat` becomes false because transcript/lastMessage exist → row appears
  under Working/Chats. This matches `AgentHubRowsTests.testNewChatsChatHasNoRowUntilItsFirstQuestion`
  (`AgentHubRowsTests.swift:74-108`) and `AgentHubRows.swift:89-96`.
- Reuse the hub's current New chat if the hub's primary tab is an unstarted local New chat
  (`AgentHub.isNewChat`), instead of stacking multiple drafts; otherwise create one.
- **Hub entry**: `hubEnteredAfterAway`/`windowStarted` should create/open New chat when
  `AgentHub.wantsNewChat`/the hub opens; if direct-public, equivalent code in
  `AppEffects`/`AppState`.
- **Panel**: `rightPanel.agentPanelDraft: UUID?` holds a draft thread for the field; a
  draft is an in-memory selection (agent/model/effort/folder) until the first Send creates
  the thread (`surface: .panel`), opens its hub tab via `openAgentThread`, sets
  `agentThreadIsLive`, and routes the first transcript save. For a panel draft with no
  thread yet, an in-memory `LocalAgentDraft` (per window, e.g. in `app.extras`) is enough;
  when a thread is created, set `rightPanel.agentPanel = AgentPanelShown(workspaceID:
  current, view: .thread(id), entry: assistantEntry)` and `agentPanelDraft = nil`.
- **Panel history/list** (`LocalAgentPanelList`): on entry observe `rightPanel.
  assistantEntry`/`assistantEntryOrigin` and `agentPanel`; construct
  `AgentPanelMemory(defaults: app.defaults, accountID: { signed-in account id })`;
  follow `AgentPanelMemory.decide` (`:86-101`): needs-you single → thread, pointer
  within 8 h → thread, else list. `noteUse` on human open/resume; `clear` on New chat/back
  to list; `forget` on archive/delete; `markAgentThreadRead` + `noteAgentThreadUse` when a
  thread opens. New chat either opens a draft or creates an unstarted panel thread; list
  rows show agent icon, `AgentThreadTitle.attributed` (quiet `pi · `), age
  (`AgentPanelMemory.age`), ✋/unread dot, hover primary 8%, 44 pt; header title `Ask Dew`
  with close left, `+` (New chat) and list/gear icons right; menu: Rename, Archive,
  Delete Chat (reuse `threadMenuItems` or build with `DewMenuItem`; existing
  `dew-agent-chat-menu` pointer mark). Empty list: New chat row + text `No chats yet`.

### 3.5 Hub rows / live wall design [P]

- `.liveWall` row: title `Agents at work`, live-wall icon (e.g. drawn special glyph or
  `cursorarrow.rays`/`rectangle.stack`), 40 pt class (public row height is assigned at
  `TabListTable.swift:1989-1990`); action `actions.openLiveWall()`; `dew://agents/live`.
  If `agentPage` also implements `.agents`/live, draw a simple `LocalAgentLiveWallPage`:
  frosted reading column listing local threads with `isWorking`/`needsYou`, each row
  opens its chat; plus a New chat button. Could be simply a redirect/list to the hub
  threads; keep minimal.
- `.newChat` row: `plus`/bubble icon + `New chat`; lit when `AgentHub.showsNewChat(in:)`
  (accent-tinted fill/ink like the selected row) via observation; action creates/opens
  local New chat; disabled when no agent installed (hover tooltip `No local agents
  found`); accessibility label `New chat`; height public `RowSize.pitch`.
- `.hubHeader(section, count)`: match existing section-label rows: Chats, Working,
  Archived (with count; archived row click toggles `toggleArchivedThreads(in:)` as public
  row does — check how headers handle click; our view can mirror `SidebarRows`/existing
  section divider style; height from `TabListRowMetrics.dividerHeight(atTop: false)`).
- Row chrome: use existing `TabRow`-like metrics (`RowSize.pitch`, horizontal inset,
  hover primary 8%, title 13 medium, icon 15/16). Keep clean and quiet; no new bubbles.
- Thread icon (`threadIcon`): draw 16–18 pt mark: pi and dsh glyphs if we add tiny
  template assets; fallback to a monogram tile (`P`/`D` on primary 9% plate) or SF symbol
  (`apple.terminal.fill`) — use `AgentThreadIconLook.agentName`/`working`/`lit`/`accent`
  and cache by key like `Favicon.swift:191-199`. Working threads should show a small
  accent/live cue (existing private likely animates); keep static lit accent ring/dot in
  v1 to avoid background animation cost; ✋ comes from `threadMark` when `needsYou`.
- Thread mark (`threadMark`): implement `LocalThreadMark: NSView, ThreadRowMark`:
  `show(tabID:folderID:)` reads `library.agentThread(tab: tabID)`; draw `hand.raised.fill`
  (✋) in accent/secondary when `needsYou`, else a small accent unread dot when
  `isUnread`; width 16–18 + gap, sharedRoom adjusting; `markWidth` 0 when nothing; hidden
  otherwise. Use `TabRow`'s placement (`TabRow.swift:2236-2247`).

---

## 4. Agent picker and settings UX

### 4.1 Where controls live [P]

| Control | Chat composer menu | Chat header | Settings › Local agents | Notes |
|---|---|---|---|---|
| Agent (pi/dsh) | yes, draft only; fixed once a turn exists | reflected in title/chip | `Default agent` | agent is fixed per chat (session/context) |
| Model | yes, idle only; runtime-advertised | not shown (in menu) | `Default model` | choices from runtime; cache observed models for Settings; "Agent's default" first |
| Thinking/effort | yes, idle only | not shown | `Thinking` | pi thinking levels / dsh reasoning effort; runtime-advertised values; default Medium |
| Working folder (cwd) | yes, draft only; `Choose Working Folder`/`Use Home Folder` | not shown | `Working folder` | session tied to cwd; change requires new chat |
| File access | yes, draft only | not shown | `File access` | Workspace files / Read only / No sandbox; dsh tier sticky per session [R] |
| Ask before commands | — | — | `Ask before running commands` | pi extension confirm / bridge gating; dsh escalations only by default [R] |
| Browser access | status row + link to Settings | — | footer pointer to Outside agents | single switch “Let agents control Dew” in Outside agents; per-site cards unchanged |
| Always allowed tools | — | — | `Reset always allowed tools` | per-agent tool allow list from "Always allow" decisions |
| Show thinking | — | — | `Show thinking` | display preference (default on) |

The composer chip (§2.3) is the single compact place for per-chat controls, which keeps
the narrow Ask Dew panel clean and avoids duplicating controls in the header. The panel
header carries close, title, New chat (+), list (`SidePanelHeader.allChatsButton`) and
gear (`SidePanelHeader.gearButton` → Settings). Hub pages have no in-page header; the
composer chip and page band cover the same.

### 4.2 Settings group: exact rows and copy [P]

Place a new group on Settings › Advanced (public build) after/around Outside agents,
built in `GeneralPreferences.advanced` (`PreferencesView.swift:1210-1300`; groups order
Performance, Experimental, `agents()`, `history()`, Developer → add `localAgents()` before
`agents()`). In a build with private AI (not this fork), optionally host it on the AI page
through `SettingsExtras`; keep Advanced in the fork. Group shape: `Settings.Group(title:
"Local agents", footer: ..., rows: [...])`.

Rows (titles plain, no em dash/ellipsis; use `Settings.Row` controls from
`SettingsKit.swift:253-348`):

1. **`Default agent`** — subtitle: `Used for new chats.` — `.picker(id: "localAgents.agent",
   titles: ["pi", "dsh"], selected: ..., pick: ...)`. Default: `pi` if installed, else
   `dsh`; if neither, still `pi` (the empty state handles missing binaries).
2. **`Default model`** — subtitle: `Agent's default unless you pick one.` — `.picker`
   titles `["Agent's default"] + cachedModels`; populated from the last observed model
   list per agent; disabled/omitted until known? Keep row with only "Agent's default" and
   refresh when models are discovered. (Optional in MVP; per-chat picker covers models.)
3. **`Thinking`** — subtitle: `How long pi and dsh think before answering.` (or omit for
   dsh-only). `.picker(id: "localAgents.thinking", titles: ["Default", "Off", "Low",
   "Medium", "High"], ...)`; default `Medium`; map to pi values
   (`off|minimal|low|medium|high|xhigh|max`, [R]) and dsh advertised `reasoning_effort`
   values (off/low/high/max per model, [R]).
4. **`Working folder`** — subtitle: current abbreviated path (`~/Projects`) or `Home
   folder`; control `.button(title: "Choose", prominent: false, id: "localAgents.folder")
   { open NSOpenPanel for directories }` with `buttonValue` showing the path; add a
   `Reset` side button when non-default. Default `NSHomeDirectory()`.
5. **`File access`** — subtitle: `Applies to new chats. No sandbox lets commands change
   any file on this Mac.` — `.picker(id: "localAgents.fileAccess", titles: ["Workspace
   files", "Read only", "No sandbox"], ...)`; default `Workspace files`; maps to dsh
   permission presets (`workspace-write`, `read-only`, `danger-full-access`) and pi/bridge
   gating.
6. **`Ask before running commands`** — subtitle: `Commands ask first unless you choose
   Always allow.` — `.toggle(id: "localAgents.askCommands", ...)`; default true. (For dsh,
   note this applies where dsh's permission tier asks; a bridge-level gate is needed for
   full parity [R]. Implementation-dependent; keep the row but document mapping in code.)
7. **`Show thinking`** — subtitle: `Show what the agent thought before it answered.` —
   `.toggle(id: "localAgents.showThinking", ...)`; default true.
8. **`Always allowed tools`** — subtitle: `Commands and tools you chose Always allow.`
   (or `None yet.`), control `.button(title: "Reset", prominent: false, id:
   "localAgents.resetAllowed")` clearing `alwaysAllowed` for all agents; `controlDisabled`
   when empty.

Footer (12 pt gray): `Local agents run on this Mac with your own sign-ins. They use the
same browser permissions as outside agents: turn on Let agents control Dew in Outside
agents to let them use pages.` Keep plain and short; no em dash. (If the row becomes too
long, split into two sentences.)

- **SettingsSearch obligations** [V]: every new `Settings.Row(title: "…")` must appear in
  `SettingsSearch` (`Tests/DewCoreTests/UI/SettingsSearchTests.swift:204-236`), or in
  `SettingsSearch.unsearched` with a reason. Add `SettingsSearchEntry(anchor:
  "preferences.find.local-agents-…", label: <exact row title>, tab: .advanced, group:
  "Local agents", subtitle: <exact subtitle if searchable>, keywords: ...)` entries, or
  skip searching rows added to `unsearched` (not recommended). `testEverySearchedWordIsOn
  Screen` requires the label/subtitle strings to appear in sources (they will, as row
  literals; use static string constants for shared copy). Anchors/IDs: row frames
  (`frameID: "preferences.localAgents.…"`), control ids for E2E; no `UIAnchors` catalog
  entry needed unless the row is registered in `DewSettings` (we do **not** register these
  in `DewSettings`/`AppPreference` in v1; they stay UI/defaults-only, avoiding sync/parity/
  anchor obligations). Do not use `ViewAnchors.anchor` for these unless adding catalog
  entries; use `ViewAnchors.tag` (E2E only).
- **Storage** [P]: `LocalAgentPreferences` wrapping `UserDefaults` (`app.defaults`, i.e.
  account-scoped like other preferences). Keys:
  - `localAgents.agent` = `"pi"`/`"dsh"` (default `"pi"` if installed else `"dsh"`)
  - `localAgents.model.pi`, `localAgents.model.dsh` = `String?` (nil = agent default)
  - `localAgents.thinking` = `"default"|"off"|"low"|"medium"|"high"` (default `"medium"`)
  - `localAgents.workingFolder` = path string (default `NSHomeDirectory()`; validate
    directory exists on read, fall back to home)
  - `localAgents.fileAccess` = `"workspace"|"readOnly"|"noSandbox"` (default `"workspace"`)
  - `localAgents.askCommands` = Bool (default true)
  - `localAgents.showThinking` = Bool (default true)
  - `localAgents.alwaysAllowed` = JSON dictionary `[String: [String]]` agent → tool names
    (default empty); reset clears it; "Always allow" updates it.
  - No sealed switches; these are ordinary local prefs, not agent-control permissions.
  - Cache (non-authoritative): `localAgents.models.<agent>` cached model titles for the
    Settings picker.
- **Per-thread overrides**: stored in transcript `meta` (agent/model/effort/cwd/file
  access), plus `AgentThread.sessionID`/`agentName`; never add DB columns. When a thread
  is opened, its meta wins over current defaults; new chats use defaults. Changing model/
  effort in a chat updates meta and sends runtime config commands (`set_model`/
  `set_thinking_level` for pi; `session/set_config_option` for dsh, [R]); changing
  cwd/file access/agent requires a new chat (disable those menu items once a turn exists,
  with a tooltip like `Start a new chat to change this`).

### 4.3 “Let agents control Dew” semantics [V]+[P]

- The switch remains `Preferences.allowCommandLineControl` (label `AgentSwitchText.title`
  = “Let agents control Dew”, `AgentAccessText.swift:101-105`) in the `Outside agents`
  group; its `Pause`/`Allow` row and sealed storage are existing behavior
  (`AgentsSettings.swift:84-98`; `Preferences.swift:339-400`). **Do not add a second
  switch** for local agents.
- Local coding agents (pi/dsh) get browser tools through the same `dew` CLI/MCP bridge as
  outside agents (task-3). Therefore:
  - Switch **on**: local agents can call browser tools; each site still uses Dew's
    existing per-site permission card/answer store (`AgentGrantStore`/`AgentPermissions`);
    "Full access" (`agentsFullAccess`, `Preferences.swift:357-363`) still governs
    settings/prompt/cookie powers.
  - Switch **off**: local chats still run and can use their own file/shell tools in the
    working folder; browser tool calls fail and the bridge error is shown as an in-chat
    error block naming where to turn it on: use `AgentSwitchText.place` →
    `Settings › Advanced › Outside agents` in the public build (or `Settings › AI ›
    Outside agents` if private AI is present). Example error copy: `Let agents control Dew
    is off. Turn it on in Settings › Advanced › Outside agents.` No auto-turn-on prompt
    inside chat; Settings/dialog flows remain the permission surface.
  - The `Local agents` footer names the dependency; an optional read-only row in the
    group could show `Browser access: On` / `Off` with a button to open Outside agents,
    but avoid duplicating the toggle.
- Browser per-site prompts during a local run stay Dew's existing cards (page/corner),
  not new chat cards; the chat may show a quiet notice if a run is waiting on a browser
  ask or pause (`needsYou` on the thread from bridge, if wired later). The approval card
  in chat is only for the agent's **own** tools (shell/files/extension `confirm`/`select`),
  not browser site access.

---

## 5. Transcript schema (proposed, v1)

Store as a JSON object in `AgentThread.transcript` (TEXT; opaque to public code;
not synced). This mirrors the private chat's "transcript as the person saw it" comment
(`AgentThread.swift:95-96`) and avoids the 4 KB event cap. Namespaced format/version so
corruption/forward-version handling is explicit.

### 5.1 Format and JSON example [P]

```json
{
  "format": "dew.localChat",
  "version": 1,
  "meta": {
    "agent": "pi",
    "agentVersion": "1.10.0",
    "sessionId": "019a... or session file path",
    "cwd": "/Users/me/Projects/app",
    "model": { "provider": "deepseek", "id": "deepseek-v4-flash", "label": "DeepSeek V4 Flash" },
    "thinking": "medium",
    "fileAccess": "workspace",
    "permissionMode": "ask",
    "createdAt": "2026-12-14T15:02:11Z",
    "updatedAt": "2026-12-14T15:04:09Z"
  },
  "turns": [
    {
      "id": "0E8B...",
      "askedAt": "2026-12-14T15:02:11Z",
      "question": {
        "id": "A1...",
        "text": "Fix the failing test in AuthTests",
        "attachments": [],
        "page": null
      },
      "answer": {
        "id": "B2...",
        "startedAt": "2026-12-14T15:02:11Z",
        "endedAt": "2026-12-14T15:03:40Z",
        "status": "complete",
        "stopReason": "end_turn",
        "blocks": [
          { "kind": "reasoning", "text": "Look at AuthTests...", "durationMs": 4200 },
          { "kind": "text", "text": "I'll run the tests first." },
          {
            "kind": "tool",
            "callId": "call_1",
            "name": "bash",
            "title": "Run command",
            "args": "{\"command\":\"swift test --filter AuthTests\"}",
            "argsSummary": "swift test --filter AuthTests",
            "status": "done",
            "result": "Test Case 'AuthTests.testLogin' passed...",
            "resultPreview": "Test Case 'AuthTests.testLogin' passed...",
            "truncated": false,
            "isError": false,
            "durationMs": 1830,
            "exitCode": 0,
            "startedAt": "2026-12-14T15:02:15Z",
            "endedAt": "2026-12-14T15:02:17Z",
            "images": [],
            "page": null
          },
          {
            "kind": "approval",
            "requestId": "req-9",
            "toolCallId": "call_2",
            "title": "pi wants to edit AuthTests.swift",
            "detail": "AuthTests.swift",
            "toolName": "edit",
            "decision": "allow_once",
            "decidedAt": "2026-12-14T15:02:20Z"
          },
          {
            "kind": "tool",
            "callId": "call_2",
            "name": "edit",
            "title": "Edit file",
            "argsSummary": "AuthTests.swift",
            "status": "done",
            "isError": false,
            "resultPreview": "Updated AuthTests.swift (+2 -1)"
          },
          { "kind": "text", "text": "Fixed the stale expectation in `AuthTests.swift`." }
        ],
        "usage": { "inputTokens": 18234, "outputTokens": 912, "totalTokens": 19146 },
        "error": null
      }
    }
  ],
  "trimmed": { "turns": 0, "bytes": 0 }
}
```

### 5.2 Field rules [P]

- **Dates**: ISO 8601 UTC strings with fractional seconds or seconds; decode with one
  shared `JSONDecoder` strategy; be tolerant of missing/extra keys where noted.
- **`meta.agent`** required (`"pi"`/`"dsh"`); `agentName` on thread mirrors it.
  `meta.model` optional `{provider, id, label}`; **choices are opaque** (store both raw
  value and display label; dsh config values can change with model [R]).
- **`meta.sessionId`** mirrors `AgentThread.sessionID` (source of truth for resume;
  adapter-specific: pi session file/id, dsh ACP session ID). `meta.cwd`, `fileAccess`,
  `thinking` are the session's pinned settings. `meta.permissionMode` optional.
- **`turns`** ordered; each has a user `question` (required) and optional `answer`.
  A queued follow-up is a turn with `answer: null` and `outcome: "queued"` (or
  `question.status`); in-memory only until sent. A stopped/failed answer has
  `status: "stopped"|"error"` and `error` info. `status` values: `streaming`, `complete`,
  `stopped`, `error`, `interrupted`. On load, `streaming` normalizes to `interrupted` or
  `stopped`; `interrupted` displays “Dew closed while this turn was running.”
- **`question.attachments`**: `[AgentAttachment]` (reuse public type; pictures/files;
  relative paths under `AgentAttachment.root`; picture thumbnails small JPEG).
  `question.page`: optional `PageContext { tabID?, url, title }` if a page was attached
  to the question (phase 2).
- **`answer.blocks`** ordered; kinds:
  - `text`: `{kind, text, format?: "markdown"}`; text is final/streamed markdown; appended
    into the current text block while streaming; new text block started after a tool or
    reasoning block.
  - `reasoning`: `{kind, text, durationMs?}`; capped (e.g. 32 KB); collapsed in UI
    unless `Show thinking`; optional.
  - `tool`: `{kind, callId, name, title?, args?, argsSummary?, status, result?,
    resultPreview?, resultPath?, truncated?, isError?, durationMs?, exitCode?,
    startedAt?, endedAt?, images?: [ImageRef], page?: PageRef, approvalRequestId?,
    approvalDecision?}`. `status`: `running|done|error|denied|cancelled`. `args` raw JSON
    string; `argsSummary` one-line display. `result`/`resultPreview`: capped text;
    `resultPath` optional relative file for full output. `images`: screenshot refs
    `{path, thumbPath?, width?, height?, caption?}` relative to thread folder (never
    base64 in transcript). `page`: `{tabID?, url, title?}` for “Open page” chip.
  - `approval`: `{kind, requestId, toolCallId?, title, detail?, toolName?, scope?,
    decision?: allow_once|allow_chat|allow_always|deny|cancelled|expired,
    decidedAt?}`. Pending has `decision: null`; any pending untouched on load becomes
    `expired` (and runtime is not resumed). If a request is for `ask` (pi select/input/
    editor), use `ask`: `{kind, requestId, prompt, inputKind: choice|text|editor,
    choices?: [String], answer?: String, answeredAt?}`.
  - `error`: `{kind, title, message, detail?, retryable?, code?, at}`; or answer-level
    `error` object for a failed turn. Runtime process exit/crash, auth failure, malformed
    output, and bridge refusal map here.
  - `notice`: `{kind, text, style?: info|stopped}` for non-error transient notes
    (`Stopped`, `Resumed session`, `Started a new session`).
  - `image`? Agent-produced images live under tool `images`; if an assistant message
    directly emits an image block (dsh ACP supports image content [R]), allow
    `{kind:"image", ref: ImageRef, caption?}`.
  - `usage`: top-level `answer.usage {inputTokens?, outputTokens?, cacheRead?,
    cacheWrite?, totalTokens?, contextWindow?, cost?}`; dsh `usage_update {used, size}`
    maps to `contextWindow`/`used` [R]. Extra blocks of unknown kind are ignored by
    readers.
- **Forward compatibility**: unknown `format` or `version > 1` → treat as unreadable
  (read-only notice; never overwrite); unknown block kinds within v1 → skip and keep
  rendering known blocks; unknown JSON keys dropped by Codable (acceptable for v1).
- **`trimmed`**: bookkeeping when caps apply (`turns` dropped, `bytes` current); UI can
  show “Earlier turns were removed to keep this chat small.” only if `turns > 0`.

### 5.3 Caps, trimming, corruption and lazy rendering [P]

Proposed caps (constants in `LocalAgentTranscript`; tune after measurement):

- Transcript JSON hard cap **4 MB**; soft target 2 MB. On overflow, trim in this order:
  1. drop full `tool.result` bodies (keep `resultPreview`/`resultPath`, set
     `truncated: true`); 2. truncate `reasoning` to 8 KB; 3. drop the oldest turns
     (increment `trimmed.turns`), keeping at least the last 3 turns; 4. as a last resort
     truncate the oldest kept turn's text to 64 KB and mark truncated. Never split JSON
     invalidly; trim before encoding at each persist snapshot.
- Tool result: `resultPreview` ≤ 8 KB (UTF-8, cut at character edge; note truncation),
  raw `result` ≤ 128 KB; beyond that spill full text to
  `<threadFolder>/tools/<callId>.log` and store relative `resultPath`; UI shows preview
  with `Show full output` action (phase 2) or “Output clipped” note. Tool args raw ≤ 32 KB.
- Text blocks: keep up to 256 KB each; assistant text normally below; if exceeded, store
  full in `<threadFolder>/messages/<id>.md`? (optional; simpler: truncate with note).
- Reasoning: keep ≤ 32 KB per block; optional; hidden if `showThinking` off.
- Images: screenshots stored as files in `<threadFolder>/shots/<id>.jpg/png` + thumbnail
  JPEG (≤ 240 px, ~0.8 quality); transcript stores relative paths/sizes. User
  attachments: ≤ 5 per message; pictures JPEG long side ≤ 2048, thumbnail ≤ 240 (reuse
  `AgentAttachment`; cap file bytes e.g. 20 MB picture / 5 MB text/PDF like report limits
  in `ReportMedia.swift:59-64`). Thumbnails embedded in `AgentAttachment.thumbnail` are
  bounded by the 240 px cap; if transcript size becomes a concern, strip thumbnails and
  regenerate from path.
- **Corruption/versioning**: `LocalTranscriptCodec.decode(raw)` → `.ok(transcript)` /
  `.unreadable(raw, reason)`. On unreadable: UI shows a read-only notice row (`This chat's
  saved history couldn't be read.` + `Copy` raw), keep the thread; do not overwrite
  `AgentThread.transcript` until the user explicitly sends; before first overwrite, write
  raw to `<threadFolder>/unreadable-<timestamp>.json` for recovery and log a fault. Never
  crash on bad JSON; `SessionStore` already drops unreadable event rows, but transcripts
  are our responsibility.
- **Lazy rendering**: transcript → flat row models on load (do not create views for
  all); markdown parsed/attributed built on demand for rows near viewport; cache by
  block text hash+width; tool result expanded views built only when expanded; images
  loaded from files lazily on realization (thumbnails cached in memory keyed by path).
  `SelectableText.scrollsIntoView = false`; update only active row during streaming.
- **Persistence batching**: do not write per delta. Controller keeps live model; persists
  `transcript` + `sessionID` + `state` + timestamps via `library.updateAgentThread`
  (single change batch; `SessionStore` debounce 150 ms, `SessionStore.swift:90-97, 145-165`)
  at most every ~1.5–2 s while streaming, and immediately on user send, turn end, stop,
  approval decision, archive/delete, and quit/account switch. Encode on main actor or a
  small utility queue; avoid encoding > 2 MB more than once per interval. On relaunch,
  `settleInterruptedAgentThreads` clears state/run/pending (`BrowserLibrary+AgentThreads.
  swift:139-152`); UI also normalizes `streaming` → `interrupted` and pending approvals →
  `expired`.
- **Sync**: local threads excluded from `agentThreadSyncs`; `LiveAgentThreads` would omit
  transcript anyway (`LiveAgentThreads.swift:38-66`). If cross-Mac support is wanted
  later, use events for short steps (`say`/`step`, 4 KB cap, `AgentThreadEvent.swift:33-35,
  88-101`) or a new blob channel; don't shrink code outputs.
- **Mapping to `AgentThreadEvent`**: no events written for local threads; `say`/`step`/
  `ask`/`answer`/`reply`/`prompt` remain for outside agents and sync. Browser bridge
  prompts handled outside chat (existing Dew cards) are not duplicated as transcript
  events. A `LocalAgentRun` may write `step` events only if sync/backfill is added later.
- **File layout** [P]: `AgentAttachment.root` / local thread folder under the app data
  root, e.g. `<appData>/local-agents/<threadID>/` with `attachments/`, `shots/`, `tools/`;
  cleanup on thread delete (patch `deleteAgentThread` next to `removeChatFiles`
  (`BrowserActions+AgentThreads.swift:366`) or add a public hook); keep files for
  archived threads.

### 5.4 Tests for persistence/data [P]

- Unit: round-trip encode/decode; version/format rejection; unknown block skip; corrupt
  JSON returns `.unreadable`; trimming determinism and invariants (valid JSON, ≤ cap,
  last turns kept); attachment paths/relative roots; unknown future fields; streaming
  → interrupted normalization.
- Model: `.local` listed, New chat/no row until first question, live flag, archive/
  sweep/delete, settle at load, sync exclusion, title/displayTitle; extend existing
  `AgentHubRowsTests`, `AgentPanelMemoryTests`, `AgentsWorkspaceTests`,
  `AgentThreadArchiveTests`, `AgentThreadPersistenceTests`.
- Session store: transcript round-trips in same batch as tab; interrupted thread settle;
  deletion cleanup (no orphan files).

---

## 6. Interaction details

### 6.1 Send, streaming, throttle, Stop, follow-up [P]

- **Send**: `LocalAgentComposer` trims; if empty return; append user turn & bubble
  immediately (optimistic), pin to bottom, clear field; if draft, create thread/ensure
  runtime; send prompt to runtime. If acceptance fails (`prompt` response failure/error),
  mark the user turn `Not sent` with Retry/Remove, show error notice. `prompt` success
  means accepted/queued/handled only, not completion [R].
- **Streaming**: runtime events → model on main actor; coalesce UI updates at ~20–30 Hz
  (e.g. a main-run-loop `Timer` at 1/30 s that drains pending deltas; no Core Animation
  per token). Append text/thinking deltas to active blocks; tool start creates/updates
  the tool row; tool update appends partial preview; end finalizes status/duration.
  Re-render the active text row (markdown) at a lower rate (15–20 Hz) or append plain
  then parse at block end. Keep scroll pinned if it was pinned. `composer.send` shows
  Stop while running and field empty; when text is typed it shows Send; sending while
  running queues a follow-up (follow-up bubble with `Queued` status, clear field so Stop
  returns). `Stop` calls adapter abort (`agent_settled.aborted` / dsh `session/cancel`
  [R]); mark current answer `stopped`, keep partial text/tool results, deny/cancel any
  pending request, clear queue/keep queued? Proposal: queued follow-ups stay queued and
  send after stop? Safer: Stop clears the whole run queue and marks queued messages
  `Not sent` with Send again/Remove actions. Document this. Disable/enable input while
  waiting on approval (allowed to type/send a follow-up).
- **Steer**: pi supports `streamingBehavior: "steer"|"followUp"`/`steer`/`follow_up` [R];
  dsh has no mid-turn steering [R]. v1: running messages default to **follow-up** (queued
  in app and sent after settle, using pi `followUp` or normal `prompt` after settle);
  do not expose a Steer control in v1. Phase 2: a `Send now` action on a queued bubble for
  pi (steer) with clear copy (`Send now`), disabled for dsh.
- **Stop while approval pending**: cancels the request, answers deny/cancel to runtime,
  sets answer stopped; card becomes `Stopped`. `needsYou` clears.
- **Background**: runs are app-level and keep running when the panel closes or the user
  switches pages/workspaces; hub Working + sidebar/tile indicators show it. Idle runtimes
  are reaped after e.g. 3–5 minutes with no run (process exit recorded as idle restart on
  next send; resume session if available). Set a cap on concurrent active runs (e.g. 3; a
  4th waits or prompts) in controller; resource research may refine. Quitting Dew stops
  runtimes; no auto-resume on launch (next send resumes session or starts new).
- **UI state mapping**: `starting`→`.working` (before run id); `running`→`.working`;
  pending approval/ask → `.needsYou` + `pendingRequest`; settle/stop/error → `.idle`.
  `settleAgentThreads` on relaunch clears.

### 6.2 Approvals (local tools) [P]

- **Source**: pi extension `ctx.ui.confirm/select` → `extension_ui_request`; dsh ACP
  `session/request_permission` (for sandbox escalations; ordinary workspace-write edits
  don't prompt by default [R]).
- **Card**: inline `AgentDialogCard(inline: true)`, icon = pi/dsh glyph, title
  `"\(agentName) wants to run a command"` / `"\(agentName) wants to change a file"` /
  `"\(agentName) wants to use \(title)"`; `text`: short description; `list`: command or
  path lines in the card's well (`AgentDialogList`); `footnote`: `Only you can allow
  this.` (mirrors `onlyYou`, `AgentDialog.swift:43`); buttons: main `Allow once` with
  `more` (`Allow once` ticked, `Allow for this chat`, divider, `Always allow \(title)`),
  cancel `Don't allow` (`PromptCard.Button` `role:.mainAction`/`.cancelAction`,
  `shortcutEnabled: false` inline; `morePersonOnly` not needed for local-only chat but
  keep for consistency). No Return/Esc shortcut; clicks/VoiceOver only (existing inline
  card contract, `AgentDialog.swift:300-304`).
  - If dsh gives only allow-once/reject-once options, map: `Allow once` → selected
    `allow-once`; `Don't allow` → `reject-once`; `Allow for this chat`/`Always allow` can
    be implemented as Dew-level persistent approvals for the same tool (resolving future
    requests automatically without asking runtime) only if safe; v1 for dsh: show only
    Allow once / Don't allow (honest to runtime options); always-allow only where adapter
    supports persistent approvals (pi extension gating or bridge). [P; coordinate with
    task-3/task-7.]
- **Ask** (pi select/input/editor): inline card; `select` choices as vertical buttons if
  ≤ 4, otherwise a `DewMenuList`/dropdown + Send? Propose buttons for select (common
  confirm/choice), input/editor with an inline `NSTextField`/small `NSTextView` + `Send`/
  `Cancel`; record answer string. Must return correct response shape (`value`, `confirmed`,
  `cancelled`, [R]).
- **Persistence/state**: request appears in transcript as pending block; `state =
  .needsYou`, `pendingRequest`; VoiceOver announces the request (high priority); hub row
  mark ✋; workspace `agentsNeedYou` lights; archive/delete/stop cancels (deny) and records
  `cancelled`; relaunch expires pending and removes buttons (`Expired when Dew closed`).
- **Always allowed**: store `[agent: [toolName]]`; future matching tool calls are
  auto-approved by the controller before asking (and if runtime still emits a request,
  answer allow automatically and record `allow_always`); reset in Settings. "Allow for
  this chat" is in-memory per thread/session; cleared when thread closes/relaunches.
- **Browser cards**: unchanged existing Dew permission prompts. If a bridge ask needs
  the person while the chat is open, the existing page/corner card handles it; chat can
  show a quiet notice if it surfaces. Do not render browser site cards in transcript in
  v1.

### 6.3 Links, pages, screenshots [P]

- **Links** in assistant markdown/tool output: `SelectableText.openLink` → if `http/https`,
  open as a page in Dew: in a hub thread, `actions.openInAgentThread(url, thread:
  thread.id)` (adds to the thread's folder; public `BrowserActions+AgentThreads.swift:
  55-63`); if that fails (profile missing/thread unkept) or in panel, open in the
  current workspace (public page-open action) or system browser only for non-web schemes.
  Never silently hand web links to Safari. For `mailto:`/other schemes, `NSWorkspace.
  shared.open` after a hover tooltip/accessibility hint.
- **Open page chip**: tool/page blocks with `page.tabID`/`url` render a small button
  (`Open page` + page title, globe/doc icon) under the tool row; click focuses the tab if
  it exists (`goToTab`/`openInHub`), else opens URL in the thread/current workspace.
  A recorded page opened by `dew`/bridge should be placed in the thread folder via
  `promoteAgentThread`/`placeInAgentThread` where possible (coordinate with bridge);
  otherwise still link by URL.
- **Screenshots**: tool `images` render as a horizontal strip of tiles (96–120 pt, r8,
  `DewAgentFileLook.Tile`-like, thumbnail from disk); click opens Quick Look
  (`QLPreviewPanel` pattern, `ReportMediaViews.swift:178-198`); keyboard/AX label
  `Screenshot, <caption>, <size>`; loading spinners until thumbnail ready; missing file
  shows a quiet failed tile. Also user-attached pictures in the person's bubble use the
  existing 56 pt tiles and open Quick Look on click (new action; keeps bubble parity).
- **No page opens automatically from a tool result** unless the bridge does so; UI chips
  reflect actual pages. If a tool opens a page in the background, show it in the
  hub/sidebar as public actions do.

### 6.4 Errors, retry, crash and relaunch [P]

- **Start failures** (binary missing, login env missing, spawn error): error row with
  title `Couldn't start pi` / `Couldn't start dsh`, detail from stderr/spawn; buttons
  `Retry` and `Copy Details`; if missing binary, subtitle points to Settings/install
  (`Install pi or dsh, then check again.`); panel empty state updated after check.
- **Model/auth/runtime errors**: pass runtime message; if it identifies auth, title
  `pi isn't signed in` / `dsh isn't signed in` with guidance to sign in in Terminal
  ([R] local auth reuse) and `Retry`; no LLM credentials UI in Dew v1.
- **Process crash/exit while running**: mark active answer `error`/`interrupted` with
  `pi stopped unexpectedly` (or `dsh`), stderr tail in detail, `Retry`. If exit while idle:
  next send auto-restarts; if resume fails, show `Started a new session` notice and
  `The earlier session couldn't be resumed.` (via error/notice) and continue.
- **Retry semantics**: for a failed turn, Retry resumes the session if available and
  re-sends the question (or `Continue from where you left off.` if partial output exists
  and no new user message came after); create a new run/turn or reuse same turn with
  blocks cleared and status `streaming`. Avoid duplicate user bubbles: update the existing
  turn's answer; if the failure was start-before-accept, re-send. Disable Retry while a
  run for that thread is active.
- **Relaunch**: no auto-run. Load transcript from `AgentThread.transcript`; streaming
  turns become `interrupted` (notice `Dew closed while this turn was running.` with
  `Retry` if retryable); pending approvals/asks become `expired`; state idle (public
  `settleInterruptedAgentThreads` also clears state/run/pending). Session ID remains for
  next-send resume. If transcript unreadable, show read-only notice (§5.3). Panel restores
  per `RightPanelState`/memory; hub pages restore tabs as usual; no process spawn until
  send/retry.
- **Quit**: close stdin / SIGTERM with grace, then kill; flush transcript snapshot; mark
  running turns interrupted; stop pending requests with cancel/deny; count running local
  chats in quit/restart warning (`countAtRestart` `.stop`). On account switch, same stop
  + flush; on logout/account close, clear runtime registry. Window close/panel close does
  not stop background runs (except idle reap).
- **Archiving/deleting**: `onAgentThreadsStopping` stops run, clears pending (deny/expire),
  flushes transcript. Archive keeps transcript/files; delete removes files. Unarchive
  allows next send to resume session (if still valid) or new session with notice.

### 6.5 Empty state, keyboard, focus, accessibility [P]

- Empty/first-run copy per §2.2; no agent found handled; sign-in error row.
- Keyboard: Return send; Shift+Return/⌥Return newline; IME Enter confirms composition
  (existing field handles); Esc while running stops; Esc otherwise releases keyboard;
  ⌘A/⌥⌘A toggles panel while field focused in panel (`answersAskDewKeys`); Enter never
  answers an approval card; Tab (Full Keyboard Access) should reach picker, attach, send,
  approval buttons (add key views where feasible; `DewAgentChip` already supports FKA
  keyboard for chips, `DewAgentChip.swift:261-290`), tool disclosure headers; ↑ in empty
  field: optional Edit last question only if runtime supports truncating/rewinding
  (pi `fork`/`get_entries` [R], dsh no); v1: leave `onUpWhenEmpty` unset (no misleading
  edit), or hide.
- Focus: panel focuses field on show/re-show (`AskDewPanel.swift:63-83`); hub page
  focuses field on click or when its tab becomes front (avoid stealing focus from page
  content unexpectedly; use pane focus conventions); after Send, field keeps focus;
  clicking a tool row/copy/approval button does not move focus away from the field if
  possible (click-away region excludes the whole chat view? `clickRegion` currently set
  to composer so clicking transcript releases keyboard, as Esc does; that's existing
  behavior in AskDewPanel; decide: keep field keyboard after clicking transcript row?
  Chat apps usually keep focus in field when clicking transcript controls; we can set
  `clickRegion` to the chat body + composer, or only composer to match existing. Propose:
  `clickRegion = chat view` so clicking transcript/copy/approval cards keeps the
  composer active, while clicking outside the chat ends typing; test this. Approval card
  buttons take clicks without stealing focus if possible).
- VoiceOver: rows as groups/elements; live answer value updates but no token spam;
  high-priority announcement for approval/ask/error, medium for answer completion; labels
  for all controls; disclosure expanded state; pending-row custom actions for keyboard/AX
  fallback; `HiddenFromAgents` probes keep `dew` out.
- Light/dark: semantic palette/EmbossedCard/wells; verify light and dark captures.
- Text size: all rows and composer scale via `DewType`; test Default/Largest.
- Reduce Motion: pill/scroll transitions respect `AnimationPolicy`; streaming text itself
  is not animated (no flicker effects), thinking dots static or reduced.

### 6.6 Big transcripts and performance [P]

- Lazy rows + measured height cache + overscan; only tail rows update while streaming;
  markdown rebuild only active row; tool output clipped; images lazy; no full transcript
  re-encode per token; row views released offscreen; avoid full-list `needsLayout` on
  each delta; keep `SelectableText.scrollsIntoView = false`; debounce width changes.
- Performance targets to measure with the E2E perf harness: open a 2,000-row/1 MB
  transcript under 250 ms on a test Mac; streaming update main-thread work < ~4 ms per
  tick; scroll hitch none beyond existing list metrics; memory does not grow with
  offscreen rows (views released); idle runtimes reaped.
- Verify `AcknowledgementsPage`-style lazy codepath with a stress fixture; add a perf
  test/log metric (not a hard CI gate unless stable).

---

## 7. Implementation slices, effort, dependencies [P]

Effort rough ranges for one experienced AppKit/Swift dev; runtime adapters are task-7's
POC + implementation and can proceed in parallel behind the protocol.

| Slice | Scope | Outputs / files | Rough effort | Depends |
|---|---|---|---|---|
| S0. Data foundation | `.local` kind + predicates; transcript model/codec/caps/corruption; `LocalAgentPreferences` keys; thread lifecycle closures/cleanup hook; unit tests | `DewCore` model/prefs; `AgentThread`, `AgentPanelMemory`, sync/settle updates; `LocalAgentTranscriptTests`, extended existing tests | 0.5–1 day | none |
| S1. Shared chat shell + panel + fake runtime | `LocalAgentChatView`/`LocalChatList` (basic user/assistant text/error rows, scroll pin), `LocalAgentComposer`, `LocalAgentPicker` (simple menu), `LocalAgentChatPanel` mounted in `SideViews` fallback; `LocalAgentRuntime` protocol + `LocalAgentSessions` persistence/state; fake runtime for tests; panel empty/new-chat/close/send/stop | `DewApp/Agents/Local/*`; 1-line `SideViews` mount or hook; fake runtime behind `TestLaunch` | 2–3 days | S0 |
| S2. Runtime adapters | pi RPC and dsh ACP adapters (process lifecycle, login env, streaming/tool/approval/usage/error events, session resume, stop/cancel), idle reap, quit/account stop; no UI changes | `LocalAgentPiRuntime`, `LocalAgentDshRuntime`, shared process helper; integration tests with fakes/process smoke | 3–5 days | S1, task-7 findings |
| S3. Rich rendering | markdown/code/links, thinking, tool cards (expand/copy/screenshots/Open page), attachments/composer chips/paste/drop, copy answer, jump-to-latest, errors/retry, empty states, accessibility labels | rows + markdown + image strip; `ChatFieldExtras` or field override; tests/captures | 2–4 days | S1 (parallel with S2) |
| S4. Approvals, ask-human, state | inline `AgentDialogCard` approval/ask rows, scopes/always-allowed, pending/expired, needsYou/pendingRequest, Stop/queue/follow-up, crash/relaunch notices, quit warning | approval/ask rows; controller; settings always-allowed reset; tests | 2–3 days | S2, S3 |
| S5. Picker + Settings | full composer picker (model/thinking/folder/file access/browser status), `LocalAgentsSettings` group in Advanced, `SettingsSearch` entries, model cache, folder picker, defaults/validation; agent icons; thread icon/mark hooks or public fallbacks | picker, settings, search, icons/marks; unit + settings E2E | 1–2 days | S1, S2 |
| S6. Hub + history | hub rows (New chat/live wall/headers), `LocalAgentChatPage` (`DewPageView`), `newHubChat`, hub entry/windowStart, `AgentHub` live row rules, `AgentPanelMemory` panel list/history, thread menu Stop/cleanup, `.agents`/live page minimal, archive/sweep/delete/launch cleanup | hub rows, chat page, list, extras or public edits; model/E2E tests | 2–3 days | S1, S3, S5 |
| S7. E2E, a11y, polish, perf | fake-runtime E2E suites (panel, rendering, approvals, hub, persistence/relaunch, settings, perf), light/dark captures, VoiceOver/AX checks, text-size checks, lint/build, PR verification notes | `Testing/Suites/UILocalAgent*`, fixtures/fake runtime, captures; fixes | 2–3 days | S1–S6 |

**Totals**: right-panel MVP with real pi/dsh and basic rendering/runtime ≈ **5–8 working
days** (S0+S1+S2 basic + S3 core); full hub + history + settings + approvals + E2E ≈
**12–18 working days**. Biggest risks: pi/dsh protocol/session/approval accuracy (S2/S4,
coordinate with `pi-dsh`/`poc-e2e`/`bridge`), transcript size/trimming policy under real
coding output (S0/S3), and the hook-vs-public-edit decision + `AppExtras.isPresent` side
effects (S1/S6).

Recommended order: S0 → S1 (fake runtime) → S2 in parallel → S3 → S4/S5 → S6 → S7.
Build S1 against a scripted fake so all UI/E2E work is independent of model calls and
installed binaries; never call LLM APIs in tests.

---

## 8. Test and E2E plan

### 8.1 Existing harness facts [V]

- Commands: `make lint`, `make test` (runs lint; `UNIT_ALL=1` for all), `make build`
  (`HACKING.md:140-152`); E2E: `scripts/run-e2e.sh "<suite>/<name glob>*"` (e.g.
  `scripts/run-e2e.sh "ui/local-agent*"`), `--no-build`, `DEW_E2E_BACKGROUND=1`, results
  in `artifacts/e2e/` (`HACKING.md:174-185`; `scripts/run-e2e.sh:1-45`). Relaunch specs
  exist (`relaunch`, `window-relaunch`, etc.) and pattern `persist-write`/`persist-verify`
  / `quit-clean`; a new local-agent relaunch spec can be added to `scripts/run-e2e.sh` or
  reuse `relaunch` patterns.
- UI suites live in `Sources/DewApp/Testing/Suites`, conform to `E2ESuiteProvider`; tests
  registered in `UISuite.swift` (`addDewAgentPageTests` at `:2107`, `addRightPanelClipTests`
  at `:2313`); `ctx.shell()` / `ctx.workspace` / `ctx.clickRow` / `ctx.step` /
  `ctx.waitUntil` / `ctx.expect` / `ctx.capture` / `ctx.visibleControl(id,in:_:)` /
  `ctx.fixture` are the normal tools (`E2EContext.swift:65-330`).
- Controls are found via `ViewAnchors.tag`/`UIAnchors` anchors and accessibility
  identifiers; tests drive posted NSEvents (`E2EInput`), not direct calls, for user
  behavior; model snapshots via `E2EDrivers.shell`/`AppState` for fast setup/assertions
  (`UISuite.swift:1-22`; `UIRightPanelClipTests.swift:36+`).
- Existing tests touching Ask Dew: `UIDownloadsPanelTests` waits for `dewAgent.chat.close`
  or `askDew.close` on the `.assistant` panel and closes to home
  (`UIDownloadsPanelTests.swift:148-166`); it constructs the public `AskDewPanel`
  directly for a header capture (`:273-286`). If we mount our panel, it must carry
  `dewAgent.chat.close` (or `askDew.close`) and closing via our ✕ must call
  `closeSideViewToHome` so this test passes unchanged. `UIRightPanelClipTests` uses
  `E2EDew.showAskDew` for panel open/close rhythm (`:459-466`). `UIHintsTests` expect Ask
  Dew to open the panel; our panel should still take the field's keyboard.
- Rules that bite new code: no SwiftUI, pointer action marks, no trailing ellipsis on
  labels/buttons/menu items/placeholders/tooltips, animation lengths via `Motion`,
  no system tooltips, no private-only names in public files, and Testing files must stay
  at `Sources/DewApp/Testing/*/*` with no function-body type declarations (`scripts/lint.py:
  1-20, 30-90`).

### 8.2 Fake runtime seam [P]

- Put `LocalAgentRuntime` behind the protocol and inject a **scripted fake** for tests/E2E
  selected via `TestLaunch.isE2E()` (the supported way to read launch switches; lint
  rule 5, `TestLaunch` in DewCore). The fake must not require pi/dsh installed, network,
  or credentials; scripts emit: start state/models, text/thinking deltas, tool start/
  update/end (with args/results/screenshots/page refs), approval/ask requests awaiting
  the controller's answers, usage, settle/error/crash/exit, abort behaviour, resume
  success/failure. Record prompts/answers for assertions (e.g., “prompt received”,
  “allow-once answered”). Also script “missing binary”, “not signed in”, “slow stream”
  for error/Stop tests. Unit tests construct the fake directly; E2E tests select it
  through a test hook/env managed by the harness (`TestLaunch`/E2E suite option), not by
  spawning real agents. A separate opt-in live smoke (not in default E2E) may run real
  pi/dsh on a machine with credentials, gated off in CI.

### 8.3 E2E suites to write [P]

Each suite uses `requires: [.shellDriver, .foreground, ...]` as appropriate; avoid
`.foreground` where not needed so background runs pass. Suggested tests:

1. **`ui/local-agent-panel*`** — open Ask Dew via side-home row and ⌥⌘A/.toggleAssistant;
   panel/header/close anchors; empty state; type + Return sends (fake); Shift+Return
   newline; streaming text appears and settles; Copy answer copies to pasteboard; Stop
   turns Send→Stop while running and stops (fake abort recorded); Esc stop/release;
   close returns to home; reopen restores last chat/transcript. Checks model state
   (`thread.kind == .local`, `state`, `sessionID`, transcript JSON).
2. **`ui/local-agent-render*`** — fake emits thinking + markdown (headings/lists/bold/
   inline code/link) + fenced code + tool calls (bash/file/page/screenshot) + error;
   assert anchors/accessibility labels, expand tool details, copy tool output, screenshot
   tile opens Quick Look (or accessible action), link/Open page chip opens a page in Dew
   (thread folder for hub), error/Retry, light/dark `ctx.capture` frames, no clipped
   layout at panel min width and hub wide; Text size Largest check.
3. **`ui/local-agent-approval*`** — fake requests approval; card appears, workspace/hub
   shows needsYou/✋ (model + anchors); Allow once answers fake and continues; Don't
   allow denies; `Allow for this chat` answers future same-tool without card; `Always
   allow` persists across threads/relaunch and Reset clears; pending card survives rows
   reorder; Stop/archive/launch expires/cancels; Return/Esc do not answer; VoiceOver/AX
   press reaches buttons (AX action or click). Ask-human select/input round-trip (pi
   fake).
4. **`ui/local-agent-hub*`** — ensure hub visible (ensure via E2E setup if needed); New
   chat row, Agents at work row, empty hub; click New chat → draft in hub; no row until
   first question, New chat lit; send → row appears under Working (`pi · …`), icon and
   working indicator; after settle → Chats; unread dot/readAt; archive + Undo; delete
   confirm removes rows/files; open thread page: title `pi · …`, reading column, composer;
   thread menu `Stop`/Rename/Archive; page opened by tool appears in thread folder;
   panel list/history: resume within 8 h, list after, needs-you opens thread; hub entry
   after away opens New chat (if implemented).
5. **`ui/local-agent-persist*` / relaunch** — seed saved transcript + sessionID;
   relaunch: transcript rows restored, streaming turn shows interrupted notice/Retry,
   pending approval expired, state idle, no auto-run/no orphan process; next send resumes
   session (fake reports resume), failure shows new-session notice; unreadable transcript
   shows read-only notice; quit warning counts running chat; delete cleans folder.
6. **`ui/local-agent-settings*`** — Settings › Advanced › Local agents rows exist,
   pickers/toggles/folder chooser/Default agent model/thinking/file access/Show thinking/
   Reset always allowed; search finds rows; “Let agents control Dew” off → fake browser
   tool returns refusal and chat shows error naming Settings › Advanced › Outside agents;
   on → bridge tool allowed (fake); gear from panel opens Settings; light/dark captures;
   Text size.
7. **`ui/local-agent-perf*`** — generate a big transcript (e.g. 2,000 rows/1 MB) via
   fake/seed; measure open/scroll/stream updates using existing `ctx.measure`/metrics;
   assert realized row count bounded (internal counter/hook) and no main-thread long
   tasks; optional external `perf` run.

Also extend unit tests for `.local` in existing classes and the transcript codec/prefs;
run `make lint`, `make test UNIT_ALL=1`, relevant E2E (`ui/local-agent*`,
`ui/downloads-panel*`/`ui/right-panel*` affected by panel anchors), and
`DEW_E2E_BACKGROUND=1` where possible. For visual changes, capture light/dark frames
(AGENTS.md PR expectations) and update any affected baselines. Do not add tests that
call real LLM APIs or depend on user credentials. Check `make build PUBLIC=1` / public
checks to ensure no private type names sneak in.

### 8.4 Existing tests likely to need updates [V]

- `UIDownloadsPanelTests` (Ask Dew close/header flow) — keep anchors/close behavior or
  update if the public `AskDewPanel` remains as fallback; our panel's close must call
  `closeSideViewToHome` (`AskDewPanel.swift:38`; `AppState+CommandContext.swift:619-622`).
- `UIRightPanelClipTests` (uses `E2EDew.showAskDew`), `UIHintsTests` (Ask Dew field/keys),
  `UIEditUndoMenuTests` (uses `DewAgentFieldTextView` directly; unaffected if we don't
  change field undo).
- `UIAnchorCatalogTests`/`SettingsSearchTests` if we add `Settings.Row` titles or
  `ViewAnchors.anchor`; avoid catalog changes unless adding guide-pointable anchors.
- `AgentHubRowsTests`, `AgentPanelMemoryTests`, `AgentsWorkspaceTests`,
  `AgentThreadArchiveTests`, `AgentThreadPersistenceTests`, sync tests: new `.local` cases.
- `PreferencesParityTests` only if we touch `Preferences` (we don't; `LocalAgentPreferences`
  separate).

---

## 9. Risks, open questions, and verification status

- **Runtime protocol uncertainty**: pi RPC/dsh ACP details come from `/tmp/dew-research/pidsh.md`
  [R]; approval shapes/ask-user availability (dsh none), session resume semantics, and
  model/effort option vocabularies must be confirmed by the runtime adapters before
  freezing settings copy (especially `Thinking` and `File access` mappings). The UI spec
  keeps these as opaque runtime-driven choices with safe defaults.
- **File-access / ask-before-commands mapping**: for dsh, permission tier is sticky per
  session and only some operations prompt [R]; a bridge-level gate is required for parity;
  the settings rows should be truthful for each adapter (possibly label/subtitle per
  adapter) once S2 lands.
- **Approval scope for dsh**: dsh ACP options may be only allow-once/reject-once; our
  persisted “Allow for this chat/Always allow” may be a Dew-level auto-approach rather than
  runtime-granted scope. Decide with bridge/runtime; card options must not overpromise.
- **`.local` kind compatibility**: older/private builds read it as `.outside`; our build
  excludes from sync. If cross-Mac local chats are required, a separate sync design is
  needed. Confidence high on public behavior; private merge compatibility unverified [R].
- **Hook vs public edit**: hook-first preserves the private seams but requires implementing
  large protocols and triggers `AppExtras.isPresent` side effects; direct public edits are
  simpler for a fork but diverge more from upstream. Recommend deciding in S0/S1; this
  spec supports both with the file map in §3.3.
- **Transcript storage limits**: exact caps/policy need measurement with real outputs;
  4 MB cap/trimming and file spills are proposals. Transcript never syncs.
- **Accessibility of inline cards**: existing inline card is clicks-only; adding a
  keyboard path is proposed as an improvement in S4, not assumed from existing code.
- **Performance**: lazy list/markdown caching/streaming throttle targets are proposals;
  measure in S7 with the E2E perf harness, and reconcile with resource-audit levers
  (idle runtime reap, max concurrent runs).
- **`AppExtras` object lifetime/threading**: `AppExtras.object` is created on first access
  (`AppExtras.swift:9-13`); if used, initializer must be cheap and main-actor safe; avoid
  starting runtimes or reading user files in init.
- **No repo changes made**; all citations reflect the current public checkout.

---

## 10. Quick file/line index (for implementation)

- Reusable UI: `Sources/DewApp/UI/ChatPersonBubble.swift:4-19, 48-240, 347-464`;
  `ChatFieldBox.swift:4-13, 33-34, 40-67, 92-105, 147-165`; `ChatFieldTextView.swift:4-7,
  55-69, 71-96, 100-141, 153-239`; `ComposerSendButton.swift:24-30, 42-49, 75-89`;
  `SelectableText.swift:4-85`; `DewAgentChip.swift:20-90, 127, 163`; `DewAgentFileLook.swift:
  8-59`; `DewAgentPicturePasteboard.swift:16-108`; `AgentInsetCardWell.swift:1-77`;
  `AgentDialog.swift:17-56, 212-263, 296-305, 305-714, 716-1043`; `PromptCard.swift:18-56,
  425-463`; `DewAgent/AgentTextSize.swift:16-56`; `Sidebar/UpdateReadyCard.swift:4-46`;
  `SidePanelHeader.swift:4-47`; `AskDewPanel.swift:11-158`; `SideViews.swift:52-116`;
  `SideHome.swift:250-259`; `Content/AcknowledgementsPage.swift:45-150, 219-330, 957-965`.
- Hub/thread model: `Sources/DewCore/Model/AgentThread.swift:10-27, 39-105, 180-262`;
  `AgentThreadEvent.swift:8-20, 33-35, 56-58, 88-101`; `AgentAttachment.swift:7-46`;
  `Sidebar/AgentHubRows.swift:14-65, 68-160`; `Services/BrowserActions+AgentThreads.swift:
  10-27, 28-46, 47-63, 89-113, 115-155, 157-180, 182-191, 230-333, 334-375, 388-400,
  423-463`; `Model/BrowserLibrary+AgentThreads.swift:90-93, 139-152, 180-187`;
  `Model/BrowserLibrary+AgentThreadSync.swift:26-31, 84-85`; `Persistence/SessionStore.swift:
  90-97, 145-165, 508-525, 542-557`; `Persistence/Records.swift:184-215`;
  `Persistence/AppDatabase.swift:352-378, 406-420`; `Backend/LiveSync/LiveAgentThreads.swift:
  17, 26-66`; `Shell/AgentPanelMemory.swift:4-148, 163-198`;
  `Shell/RightPanelState.swift:160-198`; `Sidebar/AgentHubRows.swift:70-160, 157-160`;
  `Model/DewPages.swift:25-26, 33, 39-61`; `Model/NativePages.swift:6-33`.
- Hooks/public wiring: `Sources/DewApp/App/Extras/ShellExtras.swift:12-38, 88-112`;
  `SidebarExtras.swift:12-51`; `AppChatExtras.swift:11-61`; `ChatFieldExtras.swift:11-16`;
  `AppCoreExtras.swift:5-45`; `AppExtras.swift:9-13`; `AppServices.swift:509-510`;
  `DewCore/Extras/DewExtras.swift:53-57`; `Sidebar/TabListRows.swift:140-143`;
  `Sidebar/Favicon.swift:186-200`; `Sidebar/TabRow.swift:2236-2247`;
  `Sidebar/SidebarCreateMenu.swift:390-397, 478, 492`; `Shell/PageCard.swift:1335-1402`;
  `App/AppState+Backend.swift:66-85`; `App/AppState.swift:360-365, 928, 983`.
- Settings: `Sources/DewApp/Settings/AgentsSettings.swift:16-137`;
  `Settings/PreferencesView.swift:1210-1300, 1231-1236`; `Settings/SettingsKit.swift:240-390`;
  `DewCore/Commands/Modals/Modal.swift:168-202`; `DewCore/UI/Preferences/AgentAccessText.swift:
  101-105`; `DewCore/Model/Preferences.swift:339-400`; `DewCore/UI/Preferences/SettingsSearch.swift:
  130-165, 268-286`; `Tests/DewCoreTests/UI/SettingsSearchTests.swift:204-236`.
- Lint/design: `scripts/lint.py:1-90`; `Sources/DewCore/Help/DewPointerActions.swift:1-11,
  147-152`; `docs/app-ui.md`; `AGENTS.md`.
- Tests: `Sources/DewApp/Testing/Suites/UIDownloadsPanelTests.swift:148-166, 273-286`;
  `UIRightPanelClipTests.swift:36+`; `UISuite.swift:16-22, 2107, 2313`;
  `Tests/DewCoreTests/Sidebar/AgentHubRowsTests.swift:1-140`;
  `Tests/DewCoreTests/Shell/AgentPanelMemoryTests.swift:1-80`;
  `Tests/DewCoreTests/Model/AgentsWorkspaceTests.swift:1-190`;
  `Tests/DewCoreTests/Persistence/AgentThreadPersistenceTests.swift`;
  `scripts/run-e2e.sh`; `HACKING.md:140-185`.

---

*End of spec. Verified items are from the public checkout as of 2026-12-14; runtime
protocol notes are credited to `/tmp/dew-research/pidsh.md`. Proposed items are
recommendations for the fork and have not been built or tested.*
