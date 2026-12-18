# pi + dsh embedding surfaces, protocols and adapter recommendation for Dew

Read-only research on the user's installed pi 1.10.0 and dsh 0.3.0-rc.2, plus the
prior integration at `~/pi-work/pi-external-agent`, done 2026-12-14. No LLM calls
were made; no user config was modified. Scratch scripts used for the measurements
are in `/tmp/dew-research/` (`pi-*.py`, `dsh-*.py`, `dew-bridge*.mjs`,
`mcp-server.mjs`, `providers-overlay.yml`; `dsh-home/` is a temporary DSH_HOME
with profiles copied from `~/.dsh/profiles` and `.credentials.yaml`/`.env`
symlinked read-only for one model-catalog probe).

Path shorthands used below:

- `PI` = `/opt/homebrew/Cellar/pi-coding-agent/1.10.0/libexec/lib/node_modules/@earendil-works/pi-coding-agent`
- `DSHA` = `/Users/tomcat/.bun/install/global/node_modules/@deepseek-ai`
- `PEA` = `/Users/tomcat/pi-work/pi-external-agent`
- `DEW` = `/Users/tomcat/dew`

## 0. Bottom line

- **pi has no ACP server mode** (verified: only `--mode text|json|rpc`, plus the
  Node/Bun SDK; no ACP doc/flag anywhere in the 1.10.0 package). A uniform ACP
  client is not available for both runtimes without writing a shim.
- **pi's best embedding surface is `pi --mode rpc`**: long-lived JSONL on
  stdin/stdout, token-level text/thinking deltas, tool lifecycle, extension UI
  dialogs (`confirm`/`select`), steer/abort, session commands. It is one process
  per session. A Dew extension loaded with `-e` can (a) register the `dew` MCP
  server with `pi.registerMcpServer` and (b) gate `tool_call` with
  `ctx.ui.confirm/select` → `extension_ui_request`, verified end to end without
  an LLM.
- **dsh's best embedding surface is its ACP profile** (`dsh --profile acp`):
  standard ACP v1 over stdio, one process can host many independent sessions,
  model/reasoning config per session, per-session MCP mounts, `session/cancel`,
  `session/list|resume|close`, approvals via `session/request_permission`.
  Limitations: **no token-level deltas** (only committed messages/thoughts and
  tool lifecycle), no mid-session permission-tier switch, no `session/load`
  history replay, no slash commands, no ask-user/plan-review channel.
- **Recommendation for the Swift app: two small native adapters over one shared
  JSONL/process layer** — `PiRpcRuntime` (one process per live chat, idle-reaped)
  and `DshAcpRuntime` (one shared process per permission tier, one ACP session
  per chat). Do not add a Node sidecar for v1. The shared layer can reuse
  Dew's existing login-environment and process-group code (`LoginEnvironment`,
  `DevServerProcess`, `ProcessTree`) and its existing `dew mcp` server for
  browser tools.
- **Measured footprint** (details §1.7/§2.9): pi RPC 114 MB RSS without user
  extensions, 148 MB with them; first `get_state` in 0.23 s / 0.43 s. dsh ACP
  233 MB RSS; `initialize` 0.49 s, `session/new` 0.56 s. One Node process each
  at idle, no children. Both need the login-shell env (verified: pi exposed 7
  models from a bare shell vs 38 models across 5 providers under the login
  shell; dsh's node comes from the login PATH).

---

## 1. pi 1.10.0

### 1.1 Install, process and auth/config

- `pi --version` → `1.10.0`. `/opt/homebrew/bin/pi` and
  `/opt/homebrew/Cellar/pi-coding-agent/1.10.0/bin/pi` are tiny wrappers:
  `PI_SKIP_VERSION_CHECK=1 exec .../libexec/bin/pi "$@"`.
- `libexec/bin/pi` is a Node ESM entry with an absolute shebang
  `#!/opt/homebrew/opt/node/bin/node` (that node: v26.15.0), loading
  `dist/bundle/cli-runtime.js`. At runtime `ps` shows one process `pi`; no
  children at idle.
- Config/agent dir: `~/.pi/agent` (override `--agent-dir` or
  `PI_CODING_AGENT_DIR`; `PI` docs/configuration.md:7-35,
  docs/environment-variables.md:75-101). Contents: `settings.json`,
  `auth.json`, `models.json`, `mcp.json`, `extensions/`, `skills/`, `sessions/`,
  `trust.json`, `AGENTS*.md`, `APPEND_SYSTEM.md`. In this install,
  `packages` in settings loads 12 pi packages (pi-external-agent,
  pi-browseruse-playwriter, SoL-Pi, statusline/tps/btw/processes, project-docs,
  lazy-agents, etc.), `extensions/` has 3 local extensions and `fast-context`.
- Auth/model reuse (verified): `auth.json` holds provider `kimi-coding`.
  `models.json` defines `deepseek` (`apiKey: $DEEPSEEK_API_KEY`), `tomcat-openai`
  and `tomcat-anthropic` (`$TOMCAT_API_KEY`, custom base URLs), and `local-8080`
  (`apiKey: !cat ...file`). Precedence documented at docs/models.md:19-25,65:
  `--api-key` → `auth.json` → `models.json` → provider env. Credential
  resolution is at request/availability time; **env vars must be present in the
  pi process** (docs/models.md:240).
  - Bare shell (no `DEEPSEEK_API_KEY`/`TOMCAT_API_KEY`): RPC
    `get_available_models` returned 7 models, providers `kimi-coding` +
    `local-8080`.
  - Login shell (`/bin/zsh -lic`, where `DEEPSEEK_API_KEY` and
    `TOMCAT_API_KEY` are set): same command returned **38 models** across
    `deepseek`, `kimi-coding`, `local-8080`, `tomcat-anthropic`,
    `tomcat-openai`.
  - Conclusion: spawn pi with the login-shell environment, not Dew's minimal
    Finder env. Do not override `PI_CODING_AGENT_DIR`; that is how the user's
    logins/models are reused without re-login.
- `PI_SKIP_VERSION_CHECK=1` only stops the pi.dev latest-version check;
  `PI_OFFLINE=1` also disables model-catalog refresh (docs/environment-variables.md:84-85).
  Dew should set `PI_SKIP_VERSION_CHECK=1` (Homebrew wrapper already does) and
  leave `PI_OFFLINE` unset. pi sets `AI_AGENT=pi` and `PI_CODING_AGENT=true` for
  its children (lines 11-18).

### 1.2 Modes; ACP absent; SDK present

- `--mode` = `text` (default; TUI if TTY, print otherwise), `json`, `rpc`
  (docs/cli.md:48-50; docs/cli-integration.md:11-16). `--print` is one-shot text
  only.
- **No ACP**: `pi --help` and all docs list only text/json/rpc; grep for ACP in
  docs/examples/help found nothing. ACP would have to be a separate shim.
- **Typed SDK exists**: `@earendil-works/pi-coding-agent` exports
  `createAgentSession` etc. for **in-process Node/Bun** hosts only; also exports
  `RpcClient` (typed subprocess client) and `./rpc-entry` (docs/sdk.md:1-20;
  docs/cli-integration.md:7,72-80). The CLI itself is Node ESM.
- `--mode json` (`pi --mode json "..."`): session header + the same JSONL events
  as RPC, one invocation, then exit; `message_update` carries deltas (not
  cumulative snapshots); `agent_settled` ends automatic work. `-p` exposes only
  final text (docs/cli-integration.md:20-52). JSON mode is a good per-turn
  one-shot transport (resume with `--session <file>`), but there is no way to
  answer extension dialogs in print/JSON mode and abort means killing the
  process.

### 1.3 `--mode rpc` protocol (verified from docs + live probes)

Start: `pi --mode rpc` (add `--no-session` for ephemeral, `--session-dir <dir>`,
`--session <path|id>`, `--continue`, `--model`, `--thinking`, `--tools`,
`--no-extensions`, `--approve`, etc.). The argv prompt is **not** executed in
RPC mode; send `prompt` on stdin.

Records (docs/rpc.md:22-48):

- stdin commands: one JSON object per line; optional string `id`.
- stdout `response`: `{"id":"req-1","type":"response","command":"get_state","success":true,"data":{...}}`
  or `success:false,error:"..."`. Malformed JSON yields an id-less parse
  response.
- stdout session events (no id), same shapes as JSON mode (docs/json.md).
- stdout/bidirectional `extension_ui_request` / stdin `extension_ui_response`.

Framing: strict JSONL, split on `\n` only (strip `\r`), **not** `readline`
(U+2028/U+2029 are legal inside JSON strings); keep reading stdout or backpressure
stalls pi; stdout is protocol only, stderr is diagnostics (docs/rpc.md:50-56).
Commands are asynchronous; correlate by `id` (docs/rpc.md:35-48).

Commands needed by Dew (docs/rpc-commands.md):
`prompt` (:5), `steer` (:46), `follow_up` (:70), `abort` (:94), `clear_queue`
(:107), `new_session` (:130), `get_state` (:155), `get_messages` (:188),
`set_model` (:210, `{provider, modelId}`), `get_available_models` (:252),
`set_thinking_level` (:274, `off|minimal|low|medium|high|xhigh|max`),
`switch_session` (:592, `{sessionPath}`), `fork`/`clone`/`get_entries`/`get_tree`
(:610-746), `get_session_stats` (:526), `compact` (:367), `bash`/`abort_bash`
(:449/:511), `get_commands` (:788; extension commands, prompt templates,
skills; built-in TUI commands are *not* included).

`prompt` response semantics (important for the UI; docs/rpc.md:58-69;
docs/rpc-commands.md:7-45):

- `{"id":"req-2","type":"prompt","message":"..."}` →
  `{"id":"req-2","type":"response","command":"prompt","success":true,"data":{"disposition":"started"|"queued"|"handled"}}`.
- `success:true` means accepted/queued/handled immediately, not done.
  `disposition:"handled"` = an extension command consumed it, no run.
- While streaming, a second `prompt` without `streamingBehavior` errors; use
  `{"type":"prompt","message":...,"streamingBehavior":"steer"|"followUp"}` or
  the `steer`/`follow_up` commands. `follow_up` only drains while a run is
  active; after settle, send a normal `prompt` (this is what PEA does,
  `PEA/src/drivers/pi-rpc.ts:73-81`).
- `abort` waits until the session is idle before responding; `clear_queue`
  first + `abort` reproduces Esc and returns queued texts (:107-128).
- Prompts accept `images: [{type:"image",data:<b64>,mimeType:"image/png"}]`.

Events Dew must handle (docs/json.md; docs/rpc.md:58-69):

- lifecycle: `agent_start`, `turn_start`, `message_start`, `message_update`
  (`assistantMessageEvent`: `text_delta`, `thinking_delta`, `toolcall_start/
  delta/end`, `text_start/end`, `thinking_start/end`, `done`, `error`),
  `message_end` (authoritative message), `turn_end`,
  `agent_end {messages, willRetry}`, `agent_settled {aborted}`.
  **Settle on `agent_settled`**, with a fallback for builds that only send
  `agent_end`: PEA settles on `agent_end` + 1 s grace and re-arms on
  `agent_start`/`turn_start`/`willRetry` (`PEA/src/drivers/pi-rpc.ts:166-183`).
- tools: `tool_execution_start {toolCallId,toolName,args}`,
  `tool_execution_update {…,partialResult}`, `tool_execution_end {…,result,
  isError,durationMs}` (docs/json.md:101-116). Note the extension `tool_call`
  hook fires **after** `tool_execution_start`, before execution
  (docs/extensions.md:973-975), so an approval prompt arrives after the UI has
  seen the call start.
- queue/state: `queue_update`, `entry_appended`, `session_info_changed`,
  `thinking_level_changed`; compaction: `compaction_start/end`; retries:
  `auto_retry_start/end`, `summarization_retry_*`; RPC-only `extension_error`,
  `bash_execution_update` (docs/json.md:117-198).
- `get_state` observed fields: `model` (full object), `thinkingLevel`,
  `isStreaming`, `isCompacting`, `steeringMode`, `followUpMode`, `sessionFile`,
  `sessionId`, `autoCompactionEnabled`, `messageCount`, `pendingMessageCount`
  (no tool list).

Extension UI over RPC (docs/rpc-extension-ui.md:1-130; **verified live**):

- Dialog methods emit `{"type":"extension_ui_request","id":"uuid","method":
  "confirm|select|input|editor", ...}` and block until
  `{"type":"extension_ui_response","id":"uuid","confirmed":true}` /
  `{"value":"..."}` / `{"cancelled":true}`.
- Fire-and-forget: `notify`, `setStatus`, `setWidget`, `setTitle`,
  `set_editor_text` (the user's installed extensions emit setStatus/setWidget on
  startup; Dew should ignore or show minimally).
- Verified with a temporary extension registering `/dewask` that calls
  `await ctx.ui.confirm("Allow bash?", "Command: rm -rf build")`: request arrived
  at 0.18 s with `method:"confirm"`, Dew-style response `confirmed:true` was
  accepted and the command finished at 0.22 s (`/tmp/dew-research/pi-confirm-smoke.py`).
- `custom()` etc. are unavailable/degraded in RPC (docs/rpc-extension-ui.md
  "Limitations"); `ctx.mode === "rpc"`, `ctx.hasUI === true`.

Shutdown: close stdin (or SIGTERM/SIGHUP) for orderly disposal; wait before
killing; second signal exits at once (docs/rpc.md:91-97).

### 1.4 Sessions, resume, cwd (verified + docs)

- Session files are JSONL under `~/.pi/agent/sessions` by default; `--session-dir`
  overrides; `--no-session` ephemeral. `get_state.sessionFile` gives the absolute
  path. In a probe with `--session-dir /tmp/dew-research/pi-sessions`, `get_state`
  returned a path immediately; `new_session` changed the path/id; **no file was
  written until a prompt/message** (empty sessions are not materialized).
- Resume: `pi --mode rpc --session <path|id>` at spawn, or RPC `switch_session
  {sessionPath}`; `get_messages` returns the full transcript; `fork`/`clone` /
  `get_entries` / `get_tree` support branching (docs/rpc-commands.md:188-207,
  592-746).
- `cwd`: process cwd only (no RPC cwd setter). Spawn pi with the chat workspace
  as its cwd. `--session-dir` lets Dew keep its own session files separate from
  the user's `~/.pi` history if desired; resuming from Dew's stored path works.
- Project trust: print/JSON/RPC cannot show the built-in trust prompt; saved
  `trust.json` decisions or `defaultProjectTrust` apply, else project resources
  are skipped; use `--approve`/`--no-approve` for an explicit decision
  (docs/security.md:59-82).
- pi depends on `proper-lockfile` (likely session locking; not live-verified);
  as a precaution, do not open one pi session file from two pi processes.

### 1.5 Extension/skill loading, MCP injection, approvals

- Discovery: user agent dir + trusted project `.pi` + packages in settings
  (docs/configuration.md:7-35; docs/extensions.md:120-160). CLI `-e/--extension
  <path|builtin:name>`, `--skill`, `--prompt-template`, `--no-extensions`,
  `--no-skills`, `--no-prompt-templates`, `--no-context-files`, `--no-mcp`
  (docs/cli.md:196-202, 232-246). Explicit `-e` paths still load with
  `--no-extensions`.
- **MCP config for a per-run injected server**: pi reads `mcp.json` from
  `<agent-dir>/mcp.json` and, if trusted, `<cwd>/.pi/mcp.json` (docs/mcp.md:30-35;
  `PI/dist/extensions/mcp/config.js:106-107`). There is no inline MCP config CLI
  flag/env. Two injection paths:
  1. **Extension registration (recommended, verified)**: a Dew extension does
     `pi.registerMcpServer("dew", {command: "/abs/dew", args:["mcp"], exposure:"direct", description:"..."})`
     (docs/extensions.md:2831-2842). Launch with `--no-extensions -e
     /path/dew-bridge.mjs -e builtin:mcp` for a deterministic setup. Verified:
     with `-e builtin:mcp`, after ~3 s the tool `mcp__dew__echo` appeared (9
     tools total, active list included it); **without** `-e builtin:mcp` the
     server-registered tool never appeared (8 tools). With the user's normal
     extensions + explicit `-e builtin:mcp` + bridge, 43 tools loaded (including
     user packages) and no error.
  2. a shadow `--agent-dir` with a generated `mcp.json` (then auth/models must
     be symlinked; more moving parts, not recommended).
  MCP exposure modes: `codemode` (default; not declared, callable from codemode
  scripts), `deferred` (tool_search), `direct` (declared like built-in; first
  prompt waits up to 10 s for such servers), `hidden` (docs/mcp.md:218-229).
- **Approval gate (verified mechanism, not yet triggered by an LLM)**: an
  extension can register `pi.on("tool_call", async (event, ctx) => { ... })`,
  inspect `event.toolName/toolCallId/input`, ask `ctx.ui.select/confirm`, and
  return `{block:true, reason, terminate}` (docs/extensions.md:973-1005,
  2803-2812). With RPC mode, that becomes an `extension_ui_request`; Dew renders
  an approval card and answers. For richer choices use `ctx.ui.select(title,
  ["Allow once","Always allow","Deny"])`, and keep the "always" memory in the
  extension per session. There is **no built-in core-tool approval**:
  docs/security.md:3 says pi "does not ask for approval before every tool call";
  pi has no sandbox, and cwd does not confine tools (security.md:19,33).
  Restrictions are `--tools`/`--exclude-tools`/`--no-tools` (cli.md:123-142) and
  OS-level isolation (container/VM, security.md:9-23). For a read-only tier,
  pass `--tools read,grep,find,ls` like PEA; note `--tools` keeps MCP tools
  callable depending on exposure (cli.md:136-142) — include `mcp__dew__*` or use
  codemode.
- Extension API verified live from a plain `.mjs` file:
  `export default function (pi) { pi.registerMcpServer(...);
  pi.registerCommand("dewprobe", {handler: async (args, ctx) => {...}});
  pi.on("tool_call", ...); }`; `pi.getAllTools()`, `pi.getActiveTools()`,
  `ctx.ui.notify/confirm` all worked. No build step needed.
- Loading the user's real extensions works over RPC (43 tools, 0.43 s startup,
  extra setStatus/setWidget requests) but increases tool surface/prompt cost and
  side-effect risk. A Dew option should choose between "use my pi setup"
  (default, for "usual agent" fidelity) and "clean" (`--no-extensions -e
  builtin:mcp -e dew-bridge`, keeping auth/models/AGENTS via agent dir). If the
  user's config replaces built-in MCP, `registerMcpServer` may not connect; the
  bridge can check `pi.getMcpServers()`/`mcp_servers_change` and fall back.
- Skills/prompt templates: `get_commands` returns extension commands, prompt
  templates and skills (`/skill:name`); RPC `prompt` can run them.

### 1.6 pi-external-agent driver (what to reuse)

- `PEA/src/drivers/pi-rpc.ts`: spawns `pi --mode rpc --no-session
  --no-extensions` (plus `--tools read,grep,find,ls` for readonly, `--model`,
  `--thinking`); task goes over stdin as `prompt`; correlates responses by `id`;
  settles on `agent_settled`, or `agent_end` + `PI_SETTLE_GRACE_MS` (1 s) and
  `willRetry` re-arm; marks active on `agent_start`/`turn_start`; abort command
  with 5 s cap; follows up with `prompt`, falling back to `follow_up`
  (lines 53-61, 63-71, 73-81, 91-94, 114-131, 147-189).
- `PEA/src/drivers/base.ts`: posix-style `spawn` with pipes, **strict LF
  framing** (not readline), 8 KB stderr cap, JSON-RPC pending map, kill =
  SIGTERM then SIGKILL after 3 s, waiter rejection on exit (lines 1-240).
- `PEA/src/adapters.ts` pi adapter: one-shot JSON parse for `role=assistant` /
  tool calls and message events; mode→`--tools` mapping; dsh adapter's model
  matching (`resolveModelChoice`, lines ~1000-1130). PEA treats pi `write` and
  `yolo` identically because pi has no sandbox.

### 1.7 pi footprint measurements (same host, Node 26)

| run | args | RSS | time to first response | notes |
|---|---|---|---|---|
| clean RPC | `pi --mode rpc --no-session --no-extensions --no-skills --no-prompt-templates --no-themes --no-context-files --no-mcp` | 114,512 KB (~112 MiB), pid 20645 | 0.23 s to `get_state` | 1 process, no children; 7 models in bare shell |
| user extensions | `pi --mode rpc --no-session` | 148,448 KB (~145 MiB), pid 23604 | 0.43 s to `get_state` | 1 process; 5 fire-and-forget UI requests; 43 tools in a companion run |
| bridge + MCP | clean RPC + `-e dew-bridge.mjs -e builtin:mcp` | 115,360 KB (confirm run, pid 25284) | confirm round-trip 0.18→0.22 s | MCP tool appears after connection (~<3 s) |

Homebrew pi package is large on disk (node_modules), but runtime is one Node
process. `bun` is only used by pi's package manager (`settings.npmCommand:
["bun"]`), not by RPC runs. Add ~30-50 MB and ~0.2 s if the user's extensions
load; page/screenshot memory is on top and lives in the browser, not pi.

---

## 2. dsh 0.3.0-rc.2

### 2.1 Install, launcher, home, profiles

- `dsh --version` → `0.3.0-rc.2`. `~/.bun/bin/dsh` is a symlink to
  `~/.bun/install/global/node_modules/@deepseek-ai/dsh/lib/bin.js`, shebang
  `#!/usr/bin/env node` — **node must be on PATH** (login shell resolves node
  v26.13.1 from fnm; bare shell may resolve a different/no node). Entry package
  deps include base bundles, acp-app, sdk-app, mcp-client, etc.
- `dsh HOME` = `~/.dsh` by default (`DSH_HOME` env; login shell sets
  `DSH_HOME=/Users/tomcat/.dsh`). Layout: `profiles/{acp,headless,web}`,
  `sessions/<slugified-cwd>/<sessionId>/session.v4.jsonl.zstd`,
  `storages/` (`workspace.json`, session projection cache),
  `.credentials.yaml`, `.env`, `cordis.patch.yml` (home-layer patch),
  `llm-deepseek/files-v3.json` (DeepSeek model catalog cache), `sol-pi/`.
- Profile composition (verified via `--dump-config` and sources): base bundle →
  profile patch (`~/.dsh/profiles/<name>/cordis.patch.yml`) → home patch
  (`~/.dsh/cordis.patch.yml`) → `--patch` overlays, last write wins per row
  (`PEA/src/dsh-launch.ts:5-25`; `DSHA/dsh-base/cordis.patch.yml` header).
  The `acp` profile's `package.json` bundles `@deepseek-ai/dsh-base` +
  `@deepseek-ai/dsh-acp-app`; its profile patch is empty (`[]`). Home patch
  disables `session-telemetry-otel`.
- `dsh --profile acp` stdout is ACP protocol only; stdin EOF / SIGINT/SIGTERM
  drain and exit; `--help` exits without taking stdio
  (`DSHA/dsh-acp-app/README.md`, `src/index.ts`).
- `dsh --profile web` (the user's GUI) has extra provider rows in its profile
  patch (`llm-pi-ai`: local, kimi-coding, tomcat-openai; `agent-preset-registry`;
  `permission.defaultPreset: danger-full-access`; sol-pi plugin). **The `acp`
  profile does NOT inherit those profile rows** — see §2.2.

### 2.2 ACP boot, env, models/providers, auth reuse

- Boot: `dsh --profile acp` (optional `--patch <yaml>` repeatable). No model or
  effort flags (`dsh --profile acp --help` is only `-h`).
- Env that matters (verified in dump-config and runs):
  - `DSH_HOME`: keep the user's value (default `~/.dsh`) to reuse credentials,
    sessions and storages. (`PEA` deliberately strips inherited `DSH_HOME`
    because it owns an overlay in the shared home; Dew should resolve one home
    and use it consistently.)
  - `DSH_PERMISSION_MODE` = `read-only|workspace-write|danger-full-access`.
    Base rows read it at boot: `sandbox-policy.mode`,
    `approval.policy` (`danger-full-access` → `never`, else `ask`), and the
    `permission` presets + inferred `defaultPreset`
    (`DSHA/dsh-base/cordis.patch.yml:262-295`; dump-config rows
    `id: sandbox-policy`, `id: approval`, `id: permission`).
  - `DSH_TELEMETRY_MODE`: `DISABLED` turns telemetry off. The user's home patch
    already disables the telemetry row; a temp home needed the env. Leave the
    user's choice unless Dew wants to guarantee no telemetry for its chats.
  - Credentials/refs: `~/.dsh/.credentials.yaml` `refs` include
    `DEEPSEEK_API_KEY`, `KIMI_CODING_API_KEY`, `LOCAL_LLM_API_KEY`; `~/.dsh/.env`
    has `LOCAL_LLM_API_KEY`; login env has `DEEPSEEK_API_KEY`/`TOMCAT_API_KEY`.
    Base adapters: `deepseek-official` (`llm-deepseek-api-key` +
    `llm-deepseek-account`), `llm-pi-ai` (configured only when a profile/home
    patch supplies `providers`).
- **Model catalog gotcha (verified)**: with a fresh temp `DSH_HOME` (no
  credentials, no provider patch), `session/new` advertised only
  `deepseek-official`: `deepseek-v4-flash`; `reasoning_effort`: off/low/high/max.
  With a `--patch` overlay supplying the web profile's `llm-pi-ai` provider rows,
  the catalog grew to deepseek-official (3: v4-flash, flash, v4-pro), local (2),
  kimi-coding (6), tomcat-openai (4) — **but only once the apiKey env refs
  resolved** (with login env + `.credentials.yaml` symlink). When credentials
  were missing, those groups existed but had zero options or failed listing.
  - ACP config options are built from `llm.listProviders()`/`listModels()` at
    `session/new`; `model` values are opaque strings
    `JSON.stringify([provider, model])`, e.g. `["deepseek-official","deepseek-v4-flash"]`;
    `reasoning_effort` values are exact-model tokens (observed `off`, `low`,
    `high`, `max`, with per-model variants; provider-default is `""`)
    (`DSHA/dsh-acp/src/model-control.ts`; `PEA/src/adapters.ts:1000-1130`).
  - **Implication for Dew**: to reuse the user's "usual models" inside dsh, the
    `acp` profile needs the same `llm-pi-ai` provider rows as the `web` profile.
    Options: generate a Dew-owned overlay at runtime (extract/copy provider rows
    or maintain them in Dew settings), or ask the user to add them to
    `~/.dsh/cordis.patch.yml` / the `acp` profile patch once. Do NOT pass the
    web profile's whole patch (it contains UI/client rows and
    `permission.defaultPreset: danger-full-access`).
  - `deepseek-official` model listing made a network call to
    `api.deepseek.com/models`; with the temp-home credential symlink it logged
    HTTP 401 and fell back to the bundled catalog (models still advertised).
    Startup can emit such stderr diagnostics; treat stderr as logs, not protocol.
- Image prompts: `initialize` advertises `promptCapabilities.image` by resolving
  the **acp row's configured default provider/model** (`acp` row:
  `deepseek-official/deepseek-v4-flash`; observed `image:false`), and prompt
  admission re-checks the current route (`DSHA/dsh-acp/src/content.ts:62-104,
  123-160`). To support image attachments in dsh chats, override the `acp` row
  in a Dew overlay to an image-capable model; otherwise send text only.

### 2.3 ACP protocol (source + live handshake/session probes)

`dsh --profile acp` implements ACP v1 (`protocolVersion: 1`). Method matrix
(`DSHA/dsh-acp/README.md:57-90`; handlers `src/index.ts:379-390`):

- `initialize`: returns
  `{"protocolVersion":1,"agentInfo":{"name":"deepseek-harness-acp","version":"0.0.1"},"agentCapabilities":{"mcpCapabilities":{"http":true},"promptCapabilities":{"image":false,"audio":false,"embeddedContext":false},"sessionCapabilities":{"close":{},"list":{},"resume":{}}},"authMethods":[]}`.
  `authenticate` is immediate success. (`agentInfo.version` is hard-coded, not
  the dsh version; use `dsh --version` for capability gating.)
- `session/new {cwd: <absolute>, mcpServers?: [...]}` → `{sessionId,
  configOptions}`. `cwd` must be absolute; canonicalized via realpath; session
  persisted/materialized at `session/new` (observed
  `$DSH_HOME/sessions/--private-tmp-dew-research-workspace--/<uuid>/session.v4.jsonl.zstd`).
  `additionalDirectories` is rejected (`src/index.ts:509-518`).
  cwd identity is physical: we sent `/tmp/dew-research/workspace` and later saw
  `cwd: "/private/tmp/dew-research/workspace"` in `session/list` and the
  `--private-tmp...` session folder; `session/resume` with the original `/tmp`
  spelling succeeded because the bridge compares real paths.
- `session/list {cwd?, cursor?}` → `{sessions:[{sessionId,cwd}], nextCursor?}`
  (newest-first; excludes active/subagent; no title/timestamp — observed
  `[{sessionId,cwd}]`; `src/index.ts:293-331`).
- `session/resume {sessionId, cwd, mcpServers?}` → `{configOptions}` (no
  sessionId echoed; cwd must match physical directory; restored log, **no
  replay of old updates**; MCP servers are freshly mounted from the resume
  request; `src/index.ts:241-291`). Resume preserves the session's recorded
  model selection and its pinned permission preset.
- `session/close {sessionId}` → `{}`; quiescent teardown, persistence flush,
  persisted state remains resumable (`src/index.ts:347-359`;
  `src/session.ts:445-500`).
- `session/set_config_option {sessionId, configId, value}` → `{configOptions}`
  for `configId` `model` or `reasoning_effort`; rejects unknown values; a model
  change applies from the next model step (within the same turn it continues on
  the new route) (`src/index.ts:333-345`; model-control.ts).
- `session/prompt {sessionId, prompt:[{type:"text",text}|{type:"resource_link",
  ...}|{type:"image",data,mimeType}]}` → `{stopReason}` after the turn and
  descendants settle. One prompt per session; a concurrent prompt is rejected
  `invalidParams("a prompt is already in flight for this session")`
  (`src/session.ts:225-310`). Stop reasons map `completed→end_turn`,
  `max-tokens→max_tokens`, `interrupted→cancelled`, errors/blocked→`end_turn`
  with prompt rejection for failures (`src/codec.ts`, `src/session.ts`).
- `session/cancel {sessionId}` notification (no id) → cancels the in-flight
  prompt and autonomous work; the prompt settles `stopReason:"cancelled"`;
  `$/cancel_request` also supported (`src/index.ts:367-370`; README:60-80).
- `session/update` notifications: `{sessionId, update}` where `update` is:
  - `agent_message_chunk {messageId, content:{type:"text", text} | image}` —
    **one update per committed content block of a completed assistant message**,
    not token deltas. `messageId` groups blocks of one message
    (`src/updates.ts:12-49`).
  - `agent_thought_chunk {messageId, content:{type:"text",...}}` for reasoning.
  - `tool_call {toolCallId, title:<tool name>, kind:"other",
    status:"in_progress", rawInput:<parsed args or raw string>}`
    (`src/updates.ts:53-64`).
  - `tool_call_update {toolCallId, status:"completed"|"failed", content:[...]}`
    from the committed tool result; no partial tool output
    (`src/updates.ts:68-88`).
  - `usage_update {used, size}` when token meter + context window exist.
  - `config_option_update {configOptions}` when the provider topology changes.
  - There is **no raw provider delta, retry, or presentation data** on the wire
    (README:100; "raw provider deltas ... stay off the wire").
- Permissions: the bridge answers `approval/request` by sending a server→client
  request
  `{"method":"session/request_permission","params":{"sessionId":…,
  "toolCall":{"toolCallId":<callId>},
  "options":[{"optionId":"allow-once","name":"Allow once","kind":"allow_once"},
             {"optionId":"reject-once","name":"Reject","kind":"reject_once"}]}}`
  and maps the reply: `selected allow-once`→`allowed-once`; any other selected →
  `rejected`; `cancelled`→`cancelled` (`src/index.ts:155-177`, `src/session.ts`
  approval listener). The request carries only the toolCallId; Dew correlates it
  with the prior `tool_call` update. Approval policy `ask` delegates to this
  channel; `never` deterministically rejects before any answerer
  (docs/subsystems/approval.md). In `danger-full-access` the policy is `never`
  and the sandbox is bypassed.
- No `session/load`, delete, fork, modes, commands/plans/terminals, client
  filesystem ops, or elicitation (`README.md:106-120,170-175`). `plan-mode`'s
  `exit_plan_mode` has no review channel here and fails closed (dsh-plan-mode
  README); the `tool-ask-user` row is not even mounted in the base/acp profile
  (`--dump-config` has no `tool-ask-user`), so `ask_user_question` is not
  available to the model in ACP sessions.

### 2.4 Permissions, tiers, and why the overlay still matters

- Base `permission` preset table has read-only (`sandbox: read-only,
  approval: ask`), workspace-write (`workspace-write`, `ask`), danger-full-access
  (`danger-full-access`, `never`). `defaultPreset` is inferred from the
  composition defaults when omitted (`DSHA/dsh-permission-presets/README.md:47-64`,
  `src/index.ts:526-566`); fresh sessions pin it and record `permission/preset`;
  resumed sessions preserve their recorded knobs.
- So on 0.3.0-rc.2, `DSH_PERMISSION_MODE` + the base rows already pin the tier
  for ACP-created agents; the PEA overlay
  (`~/.dsh/cordis.patch.pi-external-agent.yml`: replaces the `permission` row
  with the same presets plus `defaultPreset: !!js process.env.DSH_PERMISSION_MODE
  ?? 'workspace-write'`) is still useful insurance against a profile/home patch
  (`web` sets `danger-full-access`) or future base changes. PEA also runs an
  offline `dsh --profile acp --patch <overlay> --dump-config` probe with the same
  env and fails closed for readonly/write when the composition disagrees
  (`PEA/src/dsh-launch.ts:192-260`; `PEA/src/drivers/index.ts:300-316`). Reusing
  that pattern (Dew-owned overlay + one-shot probe per dsh version) is cheap and
  recommended.
- **Tier is sticky per dsh session** (inferred from permission-presets
  `pinInitialPermission` and README:62-64; verified only for fresh sessions):
  changing `DSH_PERMISSION_MODE` and resuming an existing session will not
  change its recorded permission. Over ACP there is no modes/commands method, so
  Dew cannot switch a dsh chat's tier in place; a tier change needs a new
  session (or a Dew-specific Cordis plugin/custom method).
- Approval prompts are for **sandbox escalations** (bash/fs/pwsh tools asking
  `sandbox_permissions`, plugin-manager, etc. — `dsh-tool-bash/src/index.ts:285-330`,
  `dsh-tool-fs/src/sandbox.ts`; approval.md). Ordinary workspace-write edits do
  not prompt. In `read-only`/`workspace-write`, approval asks surface to ACP;
  `danger-full-access` has no confinement and no prompts. PEA rejects every
  escalation for readonly/write and allows it only in yolo
  (`PEA/src/drivers/index.ts:310-316`; `acp.ts:424-450`). For Dew, mapping
  allow-once/reject-once to an approval card is straightforward; decide per
  tier whether to allow escalation (e.g. workspace-write may allow once; the
  dsh sandbox still re-checks the retry under the approved wider mode).

### 2.5 MCP support in dsh

- ACP per-session mounts: `session/new`/`session/resume` `mcpServers` accept
  standard stdio `{name, command (must be absolute), args?, env?: [{name,value}]}`
  and HTTP `{type:"http", url, headers?}` declarations; validated and mounted on
  the unpublished Agent before publication; startup/discovery failure rolls the
  Agent back and fails `session/new` (`DSHA/dsh-acp/src/mcp.ts:1-140`; README
  method matrix; `mcpCapabilities.http: true`). Stdio servers run with
  `cwd = session cwd`; server names are normalized to `[A-Za-z0-9_-]{1,32}`;
  tools come from `dsh-mcp-client` (namespace `mcp__<server>__<tool>`-style
  names, pinned naming contract).
- ACP mounts use `failOnStartupError: true` and default (eager) tool loading, so
  a broken MCP declaration fails session creation and all server tools enter the
  model tool list. For a large server like Dew's catalog, consider a profile
  `dsh-mcp-client` row with `toolLoading: on-demand` instead of per-session
  `mcpServers` (needs a small overlay row), or accept the token cost.
- Profile-level MCP: `@deepseek-ai/dsh-mcp-client` is a Cordis plugin row that
  registers server tools on `ctx.tools`; `dsh-mcp-resources` is mounted in base;
  `dsh-sdk-minimal` docs and the mcp-memory guide show adding rows via a patch.
  `mcpServers` in ACP is the cleanest per-chat injection because it needs no
  profile edit and re-mounts on resume.
- No MCP resources/prompts consumer; MCP tools only (`dsh-acp` README
  limitations).

### 2.6 Session storage/resume, concurrency, errors

- Storage: `$DSH_HOME/sessions/<slug>/<sessionId>/session.v4.jsonl.zstd` +
  `session.lock`; `session/list` reads persisted root sessions (createdAt
  sorting, cwd filter); `session/resume` reopens an inactive persisted session;
  `session/close` flushes and disposes the live Agent but leaves state.
- **No transcript replay**: resume restores the agent context but emits no old
  updates. Dew must keep its own rendered transcript per chat and use
  `session/resume` only to continue the agent context; on resume it must
  re-supply `mcpServers`.
- Concurrency: one ACP connection hosts **several independent sessions** at once
  (`README.md:57-64`, observed `sessions` map + per-session Agent scopes). One
  in-flight prompt per session; different sessions run concurrently. One
  process-wide permission tier (env at boot); for different tiers spawn one
  process per tier. A process crash kills all its sessions; respawn and
  resume-by-id (with the same cwd + MCP) recovers context; an in-flight prompt
  is lost.
- Error modes: JSON-RPC errors (`-32602` invalid params for bad cwd/MCP/model/
  concurrent prompt; `-32603` internal for failed turn/output); failed prompt
  rejects; stopReason `cancelled` for explicit cancel; stderr carries
  diagnostics/logs; process exit → fail in-flight, settle. Closing the session
  drains descendants; sudden process death does not.
- `session/list` pagination cursor is opaque and must be echoed; page size 100.

### 2.7 dsh headless and SDK profiles (alternatives)

- `dsh --profile headless [--json] [--session-id <id>] [--permission-mode <preset>]
  [--approval-policy ask|never] [--add-dir <path>] [task...]` (`dsh --profile
  headless --help`; `DSHA/dsh-headless/README.md`). One task per invocation;
  final text on stdout or NDJSON events (`session`, `status`, `text`,
  `thinking`, `tool_call`, `tool_result`, `final`); events are written **at
  commit, not per token**, strings capped at 8 KiB (except `final`), and not a
  lossless session log; reasoning deltas are stderr-only in text mode. No
  interactive approval channel (policy `ask` has no GUI; tools may fail closed).
  Saved GUI credentials are ignored unless the profile is patched; use env or
  `$DSH_HOME/.env`. Resume with `--session-id` requires the same cwd (and was
  created under the same profile). Good for CI/one-shots, **not** a good primary
  chat transport (process startup per turn, no approvals/streaming, credential
  mismatch).
- `dsh --profile sdk` (`dsh-sdk-app` + `dsh-sdk-preset`, or `sdk-minimal`):
  a dsh-specific JSON-RPC protocol (`DSHA/dsh-sdk-protocol/README.md:36-84`)
  with `initialize`, `session/prompt`, `session/query` (slash commands),
  `session/resume` (+ `permissionMode`), `session/wait`,
  `session/working-directory/get|set`, `shutdown`; server→client
  `approval/request`, `user-question/ask`, `user-question.cancelled`,
  `session.event`/`session.status`, subagent notifications. It is richer for
  native interactions, but:
  - **no per-session close or prompt-cancel** — abandon a turn by killing the
    runtime process (`dsh-sdk-jsonrpc-server/README.md:237`; protocol README:145);
  - model/route selected at `initialize` for SDK-created agents (per-process,
    not per session), no per-session model switch; no `session/new` (sessions
    are created on first prompt or resumed by ID);
  - streaming is still committed `session.event` records, not raw token deltas;
  - requires an `sdk` profile that is not currently in `~/.dsh/profiles` (would
    be auto-created or supplied as a Dew profile), plus its own overlay/auth
    setup.
  Verdict: keep ACP for v1; consider the SDK protocol only if Dew later needs
  slash commands, native ask-user/plan approval, or mid-chat cwd changes, and
  can accept kill-to-cancel.

### 2.8 Cordis plugins / agent presets / Dew-facing plugin

- dsh is a Cordis plugin tree. A profile is bundles (each a package with a
  `cordis.patch.yml`) + profile/home patches + `--patch` overlays; a patch
  replaces the targeted row's whole `config`, disables a row, or inserts rows
  (`DSHA/dsh-base/cordis.patch.yml:1-12`; `dsh-acp-app/cordis.patch.yml`).
  `dsh-sol-pi` (`~/dsh-work/dsh-sol-pi`) is a worked example of a web-profile
  plugin bundle (Cordis patch + client UI + hooks), not an ACP/embedding adapter.
  `SoL-Pi-v2` and `SoL-Pi-learning` are pi-side efficiency extensions, also not
  embedding surfaces.
- In the ACP profile `agent-preset-registry` is disabled; `dsh-acp` creates
  agents with no preset composition (`src/index.ts:197-215`). A Dew-facing
  plugin could be inserted via `--patch` (e.g. to add tools/services, or a
  custom permission/user-question answerer, or a custom ACP extension), but then
  it is version-coupled to dsh internals. For v1, **no dsh plugin**: pass
  `mcpServers` per session and use the standard ACP surface. A later plugin could
  (a) bridge `ask_user_question`/plan review into ACP, (b) stream token deltas
  over a custom channel, (c) allow tier changes in place. The MCP route gives
  browser tools without touching dsh code.

### 2.9 dsh footprint measurements (same host, Node 26)

- ACP process: pid 22067, `node .../dsh --profile acp`, **232,912 KB RSS
  (~227 MiB)**, one process, no children at idle. `initialize` 0.49 s;
  `session/new` 0.56 s (temp home; overlay run similar 0.48/0.55 s).
- Existing user dsh web processes at the same moment: pid 13047 (`dsh web`,
  ~340 MB RSS) and pid 11434 (`dsh --profile web --port 0 --no-open`, ~212 MB
  RSS) — i.e. the user's DSH GUI already costs ~550 MB; the in-app ACP process
  is an additional ~230 MB unless Dew can share an existing runtime (it can't
  share the web process).
- Per-session memory grows within the shared ACP process; `session/close`
  disposes Agent scopes and frees it. Subagents/bash children add memory while
  active.
- Startup cost ~0.5 s to ready is good for a shared warm process; the RSS is
  the main reason to keep **one** dsh process warm rather than one per chat.

---

## 3. Existing Dew surfaces that matter for the adapter

(Other teammates' notes cover the UI/hook design; these are the integration
points the adapter touches.)

- Native agent chat currently lives in the private build; the public fork has
  the data model and hooks but no assistant chat view (`DEW/docs/public-repo.md`;
  `DEW/Sources/DewApp/App/Extras/ShellExtras.swift` `agentPage`/`agentChat`,
  `AppChatExtras.swift`; `DewCore/Model/AgentThread.swift`). `AgentThread.kind`
  is only `.dewAgent`/`.outside`; `transcript` is a JSON string; `state`
  idle/working/needsYou; `pendingRequest` is title/id-based. Adding a new chat
  runtime kind or a separate local-chat record is a data-model decision for the
  UI owner; adapters only need a per-chat `runtimeSessionRef` + cwd + tier +
  model + transcript.
- Spawn pattern: `DevServerProcess.spawn` uses `posix_spawn` with
  `POSIX_SPAWN_SETSID` and `ProcessTree`/group sweeps
  (`DEW/Sources/DewCore/LocalProjects/DevServerProcess.swift:1-180`);
  `LoginEnvironment.read` (lines 185-235) recovers the login-shell env;
  `LoginEnvironment.forServer` gives a fallback. `ProcessRun.run`
  (`LocalProject.swift:240-268`) is for short commands, not duplex streams.
  There is no existing duplex stdin/stdout long-lived runner; it is new but
  small (`Process`/`Pipe`/`FileHandle` + LF buffer + main-actor hop).
- `dew mcp` (`DEW/Sources/DewCLI/MCP.swift:1-110`;
  `DEW/Sources/DewShared/DewMCP.swift:1-30`) is a real stdio MCP server: one
  tool per running Dew catalog command, every call an ordinary `DewRequest` over
  the socket, so the existing "Let agents control Dew" switch, per-site cards and
  permission asks apply. `dew mcp --config` prints `command:
  /Users/tomcat/.local/bin/dew, args: ["mcp"]`. Probe result: `initialize` works
  even with Dew closed; `tools/list` failed with "Dew isn't open, and AI agents
  are off in it. Run `dew launch`..." (Dew is not currently running). So the
  adapter's MCP wiring depends on (a) Dew running and (b) the outside-agent
  switch on, unless Dew adds an internal MCP endpoint/identity for in-app chats.
  E2E `UIDewMCPTests` shows tool calls ask the person and are attributed to the
  process tree (currently `KnownAgent.all` has no pi/dsh entry —
  `DEW/Sources/DewCore/Control/AgentIdentity.swift:246-270`). Adding pi/dsh
  `KnownAgent` entries (or a dedicated local-chat identity) is advisable for
  attribution/grants once the adapter works.
- `dew mcp` is a separate small helper process per connection; pi MCP's stdio
  server and dsh ACP's stdio MCP both spawn it. A Dew-internal streamable-HTTP
  MCP endpoint (both clients support HTTP MCP) would avoid N helper processes and
  let approvals route into the chat; that is a v2 option.
- File/workspace cwd: coding tools in both runtimes operate on the cwd pi is
  spawned in / the dsh session cwd. Choose a project folder (e.g. a
  `LocalProjects` folder) or a Dew-managed chat workspace; for dsh it must be an
  absolute existing directory and the same physical path on resume.

---

## 4. Option comparison

| Option | pi | dsh | Verdict |
|---|---|---|---|
| (a) uniform ACP client | **not supported**; only RPC/JSON/SDK; a shim would be another Node process | ACP v1 supported | Rejected for v1 |
| (b) per-runtime drivers: pi RPC + dsh ACP | token streaming, tool steps, UI dialogs, steer, abort, sessions, MCP | committed-message streaming, tool steps, permissions, cancel, sessions, MCP, shared process | **Recommended** |
| (c) one-shot per turn: pi `--mode json` (+`--session`), dsh `--profile headless --json` (+`--session-id`) | 0 idle RSS, streaming events, resume; no approvals/steer; abort = kill | 0 idle RSS, JSON events, resume; no GUI credentials reuse by default, no approvals, 8 KiB caps, process per turn | Fallback / low-memory mode; not primary |
| (d) embedded SDKs | Node/Bun-only pi SDK; would need a Node sidecar; could host several pi sessions in one process and reuse `RpcClient`/types | dsh SDK protocol: rich ask-user/commands/cwd but no cancel/close, process-wide model, needs `sdk` profile, dsh-specific | pi SDK host is the best future answer to per-chat pi RSS; not v1 |
| (e) drive dsh web server | n/a | heavy HTTP/WS client protocol, auth/remote events, extra server; user already runs the web GUI | Rejected |
| (f) PTY/TUI scraping | fragile, large | fragile, large | Rejected |

Key comparison points: streaming granularity (pi token-level, dsh message-level),
steering (pi yes, dsh no), approval channel (pi extension dialogs, dsh native
request_permission), cancellation (pi `abort`, dsh `session/cancel`), session
resume (pi `--session <file>`, dsh `session/resume` no replay), per-session model
(pi yes, dsh ACP yes), process sharing (pi one per session, dsh many per process),
footprint (pi ~115-150 MB per chat; dsh ~230 MB shared), auth reuse (both reuse
their home configs; pi additionally needs provider env vars from the login shell;
dsh needs provider rows in the acp profile for non-DeepSeek models), and
isolation (pi has no sandbox; dsh has Seatbelt/sandbox + approval).

---

## 5. Recommended adapter architecture for Swift

### 5.1 Shared pieces

1. `AgentRuntime` protocol (main-actor or actor; events delivered to main):
   `start`, `send(text, attachments)`, `steer` (optional), `cancel`,
   `respondToApproval(id, decision)`, `selectModel`, `selectEffort`, `close`.
   Two implementations. Plus a `RuntimeRegistry` that lazy-starts, tracks
   processes/RSS, reaps idle runtimes, and cleans up on app quit/archive.
2. `JSONLineProcess`: posix_spawn/`Process` with own process group/session,
   stdin/stdout pipes, stderr ring buffer (cap ~8 KB), **byte-level LF splitter**
   (never `readline`-like Unicode splitting), write queue honoring stdin
   backpressure, deadline+response correlation helper, SIGTERM→SIGKILL backstop,
   orphan cleanup. Base env = login shell env from
   `LoginEnvironment.read()` (cache at launch, refresh on demand; fallback
   `PATH` including `/opt/homebrew/bin`, `~/.local/bin`, `~/.bun/bin`,
   `/usr/local/bin`), plus per-runtime env; do not pass a stripped env.
   Executable resolution: `dew` settings override → login PATH → known fallbacks
   (`/opt/homebrew/bin/pi`, `~/.local/bin/pi`, `~/.bun/bin/pi`;
   `~/.bun/bin/dsh`, `/opt/homebrew/bin/dsh`); verify executable and `--version`;
   surface install/auth guidance on failure. Remember dsh needs `node` on PATH.
3. Normalized event/chat model (persisted per chat in Dew, independent of
   runtime session files): turn user message, assistant message with ordered
   blocks (`text`, `reasoning`, `image`), tool steps keyed by `toolCallId`
   (`name`, `input`, `result?`, `isError?`, `approval?`, `status`), approval
   requests, usage, errors, stop reason. Streaming partial text is a UI-only
   overlay; commit on `message_end` (pi) or chunk assembly (dsh).
4. Runtime session handle stored with the chat: `runtime` (`pi`/`dsh`), `cwd`,
   `piSessionFile` or `dshSessionId`, chosen model/effort, permission tier,
   optional dsh process key/tier, title/dates.

### 5.2 Pi adapter (`PiRpcRuntime`)

- **Process model**: one `pi --mode rpc` process per live chat; start on first
  send; kill after idle timeout (e.g. 10 min) and on quit; cap concurrent live pi
  processes (2-3) and evict LRU. Resume from `sessionFile` by spawning
  `pi --mode rpc --session <file>`; rebuild UI from Dew's transcript (or
  `get_messages`).
- **Argv**: `pi --mode rpc --session-dir <Dew>/AgentSessions/pi [--session
  <file>] -e <Dew>/dew-pi-bridge.mjs -e builtin:mcp [--model ...] [--thinking
  ...] [--approve|--no-approve depending on trust]`. For "clean" mode add
  `--no-extensions` (before `-e` entries), optionally `--no-skills`; for "use my
  pi setup" omit them and keep `-e builtin:mcp` + bridge. `PI_SKIP_VERSION_CHECK=1`
  in env; cwd = chat workspace; `--no-session` only for ephemeral chats.
- **Bridge extension** (bundled `.mjs`, configured by env):
  - `pi.registerMcpServer("dew", {command: env.DEW_BIN, args:["mcp"], exposure:
    "direct"|"codemode", description:"Dew browser tools"})`.
  - `pi.on("tool_call", ...)`: for mutating built-in tools (bash/edit/write, and
    policy-dependent others), ask via `ctx.ui.select/confirm` with a structured
    title/message (tool name + input) and a per-session "always allow" cache;
    return `{block:true, reason}` on deny. Skip `mcp__*` if relying on `dew mcp`
    permission cards (avoid double prompts). For read-only chats also pass
    `--tools read,grep,find,ls` (and `mcp__dew__*` if direct) so the model cannot
    call mutators at all.
  - `pi.registerCommand` optional for slash commands Dew wants to expose.
  - Note approval arrives after `tool_execution_start`; UI should attach the
    prompt to the in-progress tool step.
- **Startup**: send `get_state` (session/model/thinking), `get_available_models`
  (populate picker; 38 models under login env), `get_commands` (optional) and
  `set_model`/`set_thinking_level` when the chat has stored choices. Correlate
  responses by id.
- **Turn**: send `prompt {message}`; stream events; assemble deltas by
  `contentIndex`/`messageId`; on `message_end` commit assistant blocks; render
  tool steps from `tool_execution_*`; answer `extension_ui_request` dialogs.
  Settle on `agent_settled` (fallback `agent_end` + 1 s grace). `disposition:
  "handled"` = extension command, no settle wait needed (but no model work).
- **Steer/queue**: while active, send `prompt` with
  `streamingBehavior:"steer"` or `steer`; follow-up after settle as a normal
  `prompt`. If a message arrives mid-turn and runtime doesn't support steering
  (clean mode doesn't change this), queue it.
- **Cancel**: `clear_queue` + `abort` (5 s cap), then SIGTERM if unresponsive.
  Mark cancelled from `agent_settled.aborted` or the abort response.
- **Errors**: `success:false` responses; `extension_error`; `auto_retry_*`;
  process exit mid-turn → failed; missing binary/auth/model → clear chat error;
  stderr appended to diagnostics, never parsed as protocol.
- **Tier mapping**: no sandbox. read-only = `--tools` allowlist; workspace-write
  = allow read tools + extension ask on mutating tools (not a true sandbox; say
  so in UI); yolo = allow. Changing tier requires respawn (session resumes).
- **Auth/models**: inherits user's `~/.pi/agent` (`--agent-dir`/`PI_CODING_AGENT_DIR`
  not overridden); login env required for `$DEEPSEEK_API_KEY`/`$TOMCAT_API_KEY`
  providers. Do not copy auth.json.

### 5.3 dsh adapter (`DshAcpRuntime`)

- **Process model**: one shared `dsh --profile acp --patch <dew-overlay.yml>`
  process per permission tier (usually one), started lazily on first dsh chat,
  reused for all dsh chats until idle exit (e.g. 15 min after last session
  closed) or quit. Each chat = one ACP session (`session/new`; resume existing
  via `session/resume`). Close idle sessions (`session/close`) after a shorter
  timeout to free Agent memory; process may stay warm. On process crash, mark
  in-flight chats failed, respawn on next use, resume others by ID.
- **Spawn env**: login env; `DSH_HOME` resolved consistently (user's `~/.dsh`
  unless overridden); `DSH_PERMISSION_MODE=<tier codex vocabulary>` (read-only /
  workspace-write / danger-full-access); optional `DSH_TELEMETRY_MODE=DISABLED`.
  cwd any existing dir (session cwd is passed per session; dsh sandbox root uses
  session cwd).
- **Dew overlay** (`~/Library/Application Support/Dew/agents/dsh-acp-overlay.yml`):
  - Pin the `permission` row (three presets + `defaultPreset: !!js
    process.env.DSH_PERMISSION_MODE ?? 'workspace-write'`) as PEA does; optionally
    the `sandbox-policy`/`approval` rows are already env-driven.
  - Supply `llm-pi-ai` provider rows (from Dew settings or mirrored from the web
    profile) so the model picker matches the user's usual models.
  - Optionally override the `acp` row provider/model to an image-capable default
    if image attachments are wanted.
  - Optionally add a `dsh-mcp-client` row with `toolLoading: on-demand` if using
    profile-level MCP instead of per-session `mcpServers`.
  - Validate once with `dsh --profile acp --patch <overlay> --dump-config`
    under the same env (fail closed for read-only/workspace-write, warn for
    danger-full-access), re-run after dsh version changes.
- **Startup**: `initialize {protocolVersion:1, clientCapabilities:{fs:{...},
  terminal:false}, clientInfo:{name:"Dew",version}}`; record capabilities.
  `session/new {cwd: <abs>, mcpServers:[{name:"dew", command:<abs dew path>,
  args:["mcp"], env:[...]}]}` → `sessionId`, `configOptions`. Apply stored model
  then effort via `session/set_config_option` in order (model options can change
  the effort vocabulary; use advertised values only). If `session/new` fails due
  to MCP startup, report it (ACP rolls back the Agent).
- **Turn**: `session/prompt {sessionId, prompt:[{type:"text",text}]}`; consume
  `session/update`s:
  - group `agent_message_chunk`/`agent_thought_chunk` by `messageId`; append
    text blocks to the assistant message; images as image blocks;
  - `tool_call`: create tool step (title=raw tool name, rawInput);
    `tool_call_update`: fill result/status;
  - `usage_update`: update context indicator;
  - `config_option_update`: refresh picker.
  - `session/request_permission`: look up the tool call by `toolCallId`, show
    approval card ("Allow once" / "Reject"); respond
    `{outcome:{outcome:"selected",optionId:"allow-once"|"reject-once"}}` or
    `{outcome:{outcome:"cancelled"}}`; also answer on chat cancel so no tool
    hangs. Optionally per-tier policy: auto-allow for yolo, reject for
    read-only (no escalation), ask for workspace-write.
  - Prompt response `stopReason` ends the turn (`end_turn`, `max_tokens`,
    `cancelled`, `refusal`, etc.).
- **Cancel**: send `session/cancel {sessionId}` notification; wait for prompt
  response `cancelled` (e.g. 10 s), then close/respawn as backstop. Since ACP
  permits one prompt, queue user messages typed mid-turn in Dew and send them
  after the prompt response (no steer; do not pretend steer works).
- **Session/close**: `session/close` on chat archive/delete, idle timeout, app
  quit. Close stdin for process shutdown; wait, then SIGTERM/SIGKILL.
- **Resume**: `session/resume {sessionId, cwd, mcpServers}`; no replay → render
  from Dew transcript; update configOptions; if cwd moved or session missing /
  incompatible, start a new session (tell the user).
- **Tier mapping**: read-only / workspace-write / danger-full-access via
  `DSH_PERMISSION_MODE` + overlay. dsh's Seatbelt sandbox enforces file effects;
  approval only on escalation. Tier is sticky per session; changing tier =
  new session (or later custom plugin).
- **Model/effort**: per-session via config options; values opaque; store the
  selected value + display label; refresh on `config_option_update`. Error if
  the advertised value is absent rather than silently defaulting (PEA behavior).
- **Auth/models**: inherit user's `~/.dsh` (credentials refs, `.env`, sessions,
  storages). For non-DeepSeek models, overlay provider rows are required; if
  missing, the picker only shows DeepSeek models (graceful).
- **UI limitations to surface**: no token streaming (render spinner then
  committed message blocks); no slash commands; ask-user/plan review unavailable;
  no mid-turn steering; MCP tools appear eagerly in the tool list.

### 5.4 Footprint policy

- Idle before first use: no runtime process. Lazy start on first send.
- dsh: one shared warm process per tier (~230 MB) for all chats; close idle
  sessions; exit the process after ~10-15 min with no open sessions (cold start
  ~0.6 s) or keep warm if RAM budget allows. Expected total for dsh + 1 light
  chat ≈ 250-400 MB.
- pi: one process per live chat (~115 MB clean, ~145-150 MB with user
  extensions). Cap live pi processes (2-3), reap idle chats and resume via
  session file. Expected for pi + 1 chat ≈ 120-180 MB. Do not keep N chats
  resident.
- Optional phase 2 for pi: a single Dew-managed Node/Bun host embedding the pi
  SDK (`createAgentSession`) for multiple sessions in one process — the only way
  to get "one runtime, many pi sessions" without adding a lower-level shim;
  costs a custom sidecar and SDK coupling, so defer until measurements on real
  chats justify it.
- Include runtime processes in Dew's memory census/quit cleanup; ensure no
  orphan pi/dsh/dew-mcp children after quit/archive (process groups + SIGTERM/
  SIGKILL backstop). Each stdio `dew mcp` child is small but counts; an internal
  HTTP MCP endpoint removes them later.
- CPU: idle RPC/ACP processes wait on pipes (should be ~0 CPU); avoid polling
  beyond a low-frequency liveness check. Model requests dominate.

### 5.5 Error/edge behaviours to implement

- Missing executable / wrong version / node missing / auth missing: distinct
  chat error cards with install hints, not silent failure.
- Spawn and handshake timeouts (5-10 s), response timeouts per command.
- Process death mid-turn: fail the turn, keep transcript, allow retry/resume.
- Session file/id missing or cwd changed: start fresh session with notice.
- dsh MCP start failure at `session/new`: show error; offer retry without MCP
  (or with a different command) if desired.
- dsh process crash affects all its chats: mark each failed, respawn, resume.
- User edits configs while running: next process start picks them up; existing
  sessions keep their pinned models/permissions.
- Quit while turn active: cancel, wait briefly, then kill process trees; persist
  transcript; on next start resume sessions or start fresh.

---

## 6. Verified vs inferred / risks

**Verified by running (no LLM):**
- pi RPC start/lifecycle: `get_state`, `get_available_models`,
  `get_commands`, `new_session`, extension command dispatch, extension
  `confirm` round-trip, MCP server registration via extension + `builtin:mcp`,
  user extensions loading, model count bare vs login env, RSS/startup.
- dsh ACP: `initialize`, `session/new`, configOptions shape, `session/list`,
  `session/close`, `session/resume`, model catalog with/without provider overlay
  and creds, image capability false, session files under temp DSH_HOME, RSS/
  startup; `--dump-config` composition rows; headless help; `dew mcp` initialize
  and tools/list failure when Dew closed; overlay acceptance by `--patch`.
- Source/doc reads: all protocol shapes and limitations cited above (pi RPC
  events/commands/UI, pi MCP/extension/security; dsh ACP bridge, permissions,
  MCP mounts, storage, headless, SDK protocol, Cordis composition).

**Not live-tested (no model turn allowed):** actual assistant streaming and tool
execution events, pi approval during a real `tool_call`, pi abort mid-turn, pi
resume from an existing session file, dsh prompt/update ordering with a real
model, dsh `request_permission` round-trip, dsh cancel, dsh resume with real
history, simultaneous dsh sessions under load, `dew mcp` tools/calls while the
Dew app and "Let agents control Dew" are on (POC teammate is validating MCP
wiring/resume/lifecycle).

**Risks / open questions to validate with a prototype:**
1. **dsh token streaming gap**: ACP only carries committed message blocks and
   tool lifecycle. For a chat UI promising streaming text, either accept
   spinner → whole message for dsh, or add a custom Cordis plugin/delta channel
   (version-coupled). Confirm product expectation.
2. **dsh "usual models"**: the acp profile lacks the web profile's provider
   rows. Decide how Dew sources provider config (own overlay/settings vs asking
   user to add rows to `~/.dsh/cordis.patch.yml`); validate model switching and
   errors for unavailable credentials.
3. **`dew mcp` gate/identity**: browser tools via `dew mcp` require running Dew
   + "Let agents control Dew"; calls are attributed by process tree. Decide
   whether in-app agents reuse this switch/permission cards or get an internal
   MCP endpoint/identity; add pi/dsh to `KnownAgent` if using the CLI path.
4. **pi approval UX details**: `ctx.ui.confirm/select` only carries
   title/message/options, not structured toolCallId; bridge must encode tool
   info. Decide whether user extensions stay enabled (fidelity vs safety/token
   cost); verify built-in MCP replacement cases (`pi.getMcpServers` /
   `mcp_servers_change`).
5. **pi tier semantics**: workspace-write is approval-only, not a sandbox.
   Validate whether approvals + `--tools` are acceptable or whether a macOS
   sandbox wrapper is required.
6. **dsh tier stickiness**: changing tier on an existing dsh session likely
   needs a new session (or plugin); validate with a real session.
7. **Process/runtime integration**: Swift duplex I/O + process-group cleanup is
   new code; test app quit, crashes, idle timers, multiple windows, no orphans;
   measure RSS under real chats (pi extensions/MCP, dsh sessions/subagents).
8. **Version churn**: dsh is 0.3.0-rc.2 pre-1.0; ACP surface has versioned
   limits; base rows/overlay shape can change. Keep the composition probe and
   pinned tested versions; pi RPC protocol evolves (`agent_settled` fallback
   already needed). `dsh-acp` `agentInfo.version` is not a real version.
9. **Image attachments**: dsh `initialize` image capability depends on the acp
   default model; pi requires an image-capable selected model. Confirm expected
   UX per runtime.
10. **Workspace/cwd choice**: coding agents need a folder; decide per-chat cwd
    (LocalProject folder, chosen folder, or Dew-managed workspace) and how
    AGENTS.md/project trust/project `.pi`/.dsh instructions apply.

---

## 7. Quick source index

- pi modes/RPC: `PI/docs/cli-integration.md`, `PI/docs/cli.md:48-50,92-101,123-142,196-246`,
  `PI/docs/rpc.md:22-134`, `PI/docs/rpc-commands.md`, `PI/docs/json.md`,
  `PI/docs/rpc-extension-ui.md`.
- pi extensions/MCP/security/auth: `PI/docs/extensions.md:973-1005,1925-1948,2801-2842`,
  `PI/docs/mcp.md:28-111,218-229`, `PI/docs/security.md:3-82`,
  `PI/docs/configuration.md:7-35`, `PI/docs/models.md:19-25,65,240`,
  `PI/docs/environment-variables.md:11-18,75-101`; sources
  `PI/dist/extensions/mcp/config.js:94-107`, `PI/dist/extensions/index.js`.
- pi prior driver: `PEA/src/drivers/pi-rpc.ts`, `PEA/src/drivers/base.ts`,
  `PEA/src/adapters.ts` (pi section ~760-900, dsh ~1000-1130),
  `PEA/src/drivers/index.ts:285-348`.
- dsh ACP: `DSHA/dsh-acp/README.md:45-120,170-175`, `src/index.ts` (initialize
  179-192, newSession 197-239, resume 241-291, list 293-331, setConfig 333-345,
  close 347-359, prompt 361-365, cancel 367-370, request_permission 155-177,
  agentOptions 444-449, workspace validation 509-518), `src/session.ts`
  (create 112-130, resume 141-151, prompt 225-310, cancel 312-317, onSessionEvent
  326-370, close 445-500), `src/updates.ts`, `src/codec.ts`,
  `src/model-control.ts`, `src/mcp.ts`, `src/content.ts`.
- dsh profiles/permissions/base: `DSHA/dsh-acp-app/cordis.patch.yml` + `README.md`,
  `DSHA/dsh-base/cordis.patch.yml:258-295,535-560`,
  `DSHA/dsh-permission-presets/README.md:47-64`, `src/index.ts:500-566`,
  `DSHA/dsh-user-approval`/`dsh/docs/subsystems/approval.md`,
  `dsh/docs/subsystems/sandbox.md`.
- dsh headless/SDK/plugins: `DSHA/dsh-headless/README.md`,
  `DSHA/dsh-sdk-protocol/README.md:36-84,145`,
  `DSHA/dsh-sdk-jsonrpc-server/README.md:237`,
  `DSHA/dsh-acp-app/README.md`, `~/dsh-work/dsh-sol-pi/README.md`,
  `DSHA/dsh-mcp-client/README.md`.
- prior dsh launch: `PEA/src/dsh-launch.ts` (composition, overlay, probe),
  `PEA/docs/dsh.md`, `PEA/docs/adapters.md`,
  `~/.dsh/cordis.patch.pi-external-agent.yml`.
- Dew integration points: `DEW/docs/public-repo.md`,
  `DEW/Sources/DewCore/LocalProjects/DevServerProcess.swift:1-250`,
  `DEW/Sources/DewCore/LocalProjects/LocalProject.swift:240-268`,
  `DEW/Sources/DewCLI/MCP.swift`, `DEW/Sources/DewShared/DewMCP.swift`,
  `DEW/Sources/DewCore/Control/AgentIdentity.swift:221-270`,
  `DEW/Sources/DewCore/Model/AgentThread.swift`,
  `DEW/Sources/DewCore/Model/AgentThreadEvent.swift`,
  `DEW/Sources/DewApp/App/Extras/{ShellExtras,AppChatExtras,ChatFieldExtras}.swift`.
