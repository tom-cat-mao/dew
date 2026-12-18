# POC: embedding pi + dsh in Dew's in-app chat (per-run MCP bridge, events, lifecycle, config)

Author: `poc-e2e` (task-7). Date: 2026-12-14 (Asia/Shanghai).
Scope: standalone POC under `/tmp/dew-research/poc` only. `/Users/tomcat/dew`, `~/.pi`, `~/.dsh`,
`~/.pi-browser-use` were **not modified** (verified mtimes). No real LLM API calls were made.
All evidence is under `/tmp/dew-research/poc/evidence/` (per-test `*.txt` plus raw JSONL logs).
Re-run everything with `/tmp/dew-research/poc/run-evidence.sh` (~90 s).

## 0. Bottom line

**The proposed architecture works.** Both agents accept a per-run MCP server, call it at startup
(`initialize` → `tools/list`), execute Dew tools, and surface tool calls, reasoning, text, approvals,
usage and turn end on structured streams that a native AppKit chat can render:

- **pi**: `pi --mode rpc -e dew-extension.mjs`; the extension calls
  `pi.registerMcpServer("dew", { url, headers, exposure: "direct" })`. MCP tools become
  `mcp__dew__<tool>` and are declared directly to the model. **Verified 2 full turns end-to-end**
  (approve + deny) with a scripted local model, plus session resume, steer/follow-up, abort, RSS and
  clean shutdown.
- **dsh**: `dsh --profile acp` (node) over JSON-RPC/ACP; `session/new { cwd, mcpServers: [{type:"http",
  name:"dew", url, headers:[{name,value}]}] }`. MCP tools become `mcp__dew__<tool>`. **Verified full
  turn, approval escalation (`session/request_permission`), reject, danger mode, concurrent sessions,
  in-flight rejection/cancel, `session/list`, `session/resume`, RSS and clean shutdown.**
- **Approval bridge**: pi has no built-in approval for MCP tools; a `tool_call` hook calling
  `ctx.ui.confirm()` becomes `extension_ui_request {method:"confirm"}` over RPC, answered with
  `extension_ui_response {confirmed:bool}`. dsh routes sandbox escalations to
  `session/request_permission`; stock MCP tools do **not** ask approval (only wider-sandbox bash/fs
  calls do).
- **Biggest config gotcha**: `dsh --profile acp` does **not** inherit the user's web profile
  configuration. The user's providers, permission default (`danger-full-access`), agent preset, etc.
  live in `~/.dsh/profiles/web/cordis.patch.yml`; the ACP bundle defaults to
  `deepseek-official/deepseek-v4-flash` + `workspace-write`. Passing the user's web patch as
  an earlier `--patch` **does work** (verified: providers appear, initial preset became
  `danger-full-access`) — then a per-run overlay last pins model/permission.
- **Path/runtime gotcha**: `pi` works from a minimal PATH because its launcher pins
  `/opt/homebrew/opt/node/bin/node`; `dsh` is `#!/usr/bin/env node`, so it needs `node` on PATH
  or must be launched as `<abs node> .../@deepseek-ai/dsh/lib/bin.js`.
- **Prior art already in the public repo**: `dew mcp` is a stdio MCP bridge to the running app
  (`Sources/DewShared/DewMCP.swift`, `Sources/DewCLI/MCP.swift`). It can be reused for v1, but it has
  no per-run/thread identity; an in-app HTTP server (or a run-id-aware extension of `dew mcp`) is the
  clean design.

## 1. What the POC contains

All under `/tmp/dew-research/poc/`:

| File | Purpose |
|---|---|
| `mock-dew-mcp.mjs` | Mock "Dew MCP server": Streamable HTTP (`/runs/<runId>/mcp`, optional bearer token) and stdio; tools `dew_open`, `dew_elements`, `dew_screenshot` (screenshot returns a PNG image block); logs every request/identity to JSONL. |
| `mock-llm.mjs` | Local OpenAI-compatible scripted model server (streaming + non-streaming, tool calls, reasoning_content, usage, delay). **No external calls.** Scenarios: `mcp_tool`, `mcp_plus_bash`, `mcp_screenshot`, `text_only`. |
| `pi-dew-extension.mjs` | pi extension: per-run `pi.registerMcpServer("dew", …)` from env; optional `tool_call` approval gate via `ctx.ui.confirm`; event logging; `/dew-tools`, `/dew-confirm`; `/dew-events`. |
| `pi_poc.py`, `pi_extra.py`, `transports.py` | pi RPC drivers: turn (approve+deny), resume, lifecycle, user-config coexistence, steer/follow-up, abort, defaults, stdio MCP + auth headers. |
| `dsh_poc.py`, `dsh_extra.py`, `dsh_minenv.py`, `dsh_stdio_lifecycle.py` | dsh ACP drivers: smoke, turn, approval, reject, danger mode, resume, concurrent sessions, in-flight/cancel, config options, min-env, stdio child lifecycle. |
| `start-servers.sh`, `stop-servers.sh`, `run-evidence.sh` | Orchestration (all servers are 127.0.0.1, ports in `logs/`). |
| `pi-agent-min/`, `pi-agent-user/`, `dsh-home/` | Temp agent/DSH homes (DSH credentials **not** copied; only `profiles/acp` + `.env` with `LOCAL_LLM_API_KEY=local`). |
| `evidence/` | Regenerated outputs + logs of every test (`*.txt`, per-test folder). |

To rerun: `cd /tmp/dew-research/poc && ./run-evidence.sh`; individual tests: `./start-servers.sh mcp_tool`
then `python3 pi_poc.py turn` / `python3 dsh_poc.py approval`, etc.

## 2. The per-run Dew MCP bridge (what the app should implement)

### 2.1 Observed client behaviour (both agents)

Both clients are MCP SDK clients and speak **Streamable HTTP** to a per-run URL. They connect eagerly at
startup (pi: during extension/session start; dsh: inside `session/new`, before it returns), then call
`initialize`, `notifications/initialized`, `tools/list`. Per-run identity is carried in the URL path
(`/runs/<runId>/mcp`) and/or custom headers; both clients send headers faithfully.

Evidence:
- pi: `evidence/pi_turn/mcp.jsonl`, `evidence/transports/` (`run-pi-auth-*` headers include
  `Authorization: Bearer <redacted>`, `xDewRun`). clientInfo `{name:"pi",version:"1.10.0"}`,
  `protocolVersion:"2025-11-25"`, UA `undici`.
- dsh: `evidence/dsh_lifecycle/`, `evidence/dsh_turn/mcp.jsonl`, `evidence/transports/`.
  clientInfo `{name:"dsh-mcp-client",version:"0.0.1"}`, `protocolVersion:"2025-11-25"`, UA `node`.

Exact requests observed (first is dsh's extra probe):

```
pi  : POST /runs/R/mcp initialize(id=1) → notifications/initialized → GET (SSE stream) → POST tools/list(id=2)
dsh : POST /runs/R/mcp server/discover(id="server-discover-probe-1") → POST initialize(id=0) →
      notifications/initialized → GET (SSE stream) → POST tools/list(id=1)
```

Protocol quirks to support in the real bridge:

1. **`server/discover`** (MCP 2026 stateless discovery): dsh sends it first and expects JSON-RPC; if it
   fails with `-32601` dsh falls back to `initialize` (verified). A real server can ignore it (our mock
   answered "method not found" and everything worked) or implement it.
2. **GET SSE stream**: both clients issue `GET /mcp` with `Accept: text/event-stream`. Our mock returned
   `405 Method Not Allowed`; both tolerated it. Implement GET SSE only if server→client notifications or
   cancellation are wanted; `405` is acceptable.
3. **`DELETE`** on shutdown: pi sends `DELETE` with `Mcp-Session-Id` when it exits (observed). dsh did
   **not** send `DELETE` on `session/close` or stdin EOF (observed; `evidence/dsh_lifecycle` tail has no
   DELETE). Therefore the app must clean up MCP sessions by run/process lifetime and expiry, not rely on
   DELETE.
4. **Resources**: our mock advertised `resources`; both then also exposed `list_mcp_resources`,
   `list_mcp_resource_templates`, `read_mcp_resource` to the model (extra prompt/tool surface). Do not
   advertise `resources` unless the bridge implements them.
5. **stdio transport**: also works on both, with different shapes:
   - pi: `{ command, args:[…], env:{K:V}, exposure }`; child observed and cleanly killed on shutdown
     (`evidence/transports.txt` + `evidence/transports/`: `initialize/tools/list` over stdio, `stdin_close`, child gone).
   - dsh: ACP `mcpServers` stdio entry requires an **absolute `command`** (relative paths are rejected
     by `dsh-acp/src/mcp.ts`), `args`, `env:[{name,value}]`. dsh probes `server/discover` by spawning
     the command once, closing stdin, then spawning it again for `initialize` (observed) — stdio
     servers must tolerate repeated launch. stdio adds a node child (~50 MB RSS in our mock) and extra
     launch latency; **prefer HTTP** for the in-app bridge.
6. **HTTP error/fallback behaviour**: `tools/list` in our mock returned the 3 tools; tool names are
   `mcp__dew__dew_open`, `mcp__dew__dew_elements`, `mcp__dew__dew_screenshot` on both agents.
   Annotations (`readOnlyHint`, etc.) are forwarded by pi (`pi.getAllTools()`); dsh MCP client may use
   them for on-demand/approval policy (not exercised).

### 2.2 Recommended bridge shape

A tiny local HTTP server owned by Dew (or a Dew helper process) at `127.0.0.1:<port>`:

- Per run: `http://127.0.0.1:<port>/runs/<runId>/mcp` plus a random bearer token (header
  `Authorization: Bearer <token>`, optional `X-Dew-Run: <runId>`); reject unknown tokens with 401.
- Map `runId` → browser controller/thread; log `initialize.clientInfo` and headers to attribute calls;
  tool calls are marshalled to the main actor and return MCP `content` (text and image blocks).
- Implement: `initialize` (echo/accept `2025-11-25`), `notifications/initialized`, `ping`,
  `tools/list`, `tools/call`, optionally `server/discover`; `GET` → 405 or SSE; `DELETE` → drop session;
  do not advertise `resources` unless implemented.
- Cleanup: remove run's MCP session when the agent process exits/session closes, on app quit, and by
  idle TTL. Because pi sends DELETE and dsh does not, lifetime tracking on the app side is required.
- Capture tool result images: pi kept the image block verbatim (`tool_execution_end.result.content`
  text+`image/png`; see `evidence/pi_screenshot.txt`). dsh converts tool-result images through its
  attachment store: with a text-only model it replaces the image with
  `"[image unavailable: image/png; model ... does not declare image input; raw image data remains
  available to programmatic callers]"`; with a model declaring image input it delivers inline
  `{type:"image", data, mimeType:"image/webp"}` inside `tool_call_update.content` (PNG was transcoded to
  webp; `evidence/screenshot/`). So screenshot rendering in the native chat either decodes the
  block directly (pi) or uses a vision-capable model / renders the dsh placeholder (dsh), and should not
  assume the mime type stays PNG.

### 2.3 Reuse of existing `dew mcp`

The public repo already ships a stdio MCP bridge: `Sources/DewShared/DewMCP.swift` (`DewMCPServer`),
`Sources/DewCLI/MCP.swift` (`dew mcp`), catalog built from `dew commands`, calls go over the existing
Unix socket (`DewWire.swift`), one tool per Dew command. `dew mcp --config` prints the client configs.
It has no per-run identity (identity is resolved from the socket peer's process tree in
`DewControlServer`/`AgentIdentity`; pi/dsh are not in `KnownAgent`) and requires the outside-agents
switch. For the native chat, per-run attribution and thread association need either:
(a) a small in-app HTTP MCP server (recommended; matches the proven bridge above), or
(b) an extension of `dew mcp` with `--run/--thread` identity + Dew-side plumbing.
Option (a) also avoids the "is `dew mcp` allowed to drive Dew" gate when the caller is Dew itself.

## 3. pi integration (verified)

### 3.1 Wiring

Extension (see `/tmp/dew-research/poc/pi-dew-extension.mjs`):

```js
export default function (pi) {
  pi.registerMcpServer('dew', {
    url: process.env.DEW_MCP_URL,                       // e.g. http://127.0.0.1:PORT/runs/<runId>/mcp
    headers: JSON.parse(process.env.DEW_MCP_HEADERS || '{}'),
    exposure: 'direct',                                 // declared to model; default is 'codemode'
    description: 'Dew browser tools for this run',
    timeout: 30,
  });
  pi.on('tool_call', async (event, ctx) => {            // approval gate (pi has none built in)
    if (!event.toolName.startsWith('mcp__dew__')) return;
    const ok = await ctx.ui.confirm('Allow tool call?', `${event.toolName}: ${JSON.stringify(event.input)}`);
    if (!ok) return { block: true, reason: `${event.toolName} was not approved by the user` };
  });
}
```

Exact commands that worked:

```sh
# Isolated (no user extensions/skills), minimal deterministic surface:
/opt/homebrew/bin/pi --mode rpc \
  --agent-dir <tmp-agent-dir> --session-dir <sessions> --no-session \
  --no-extensions -e builtin:mcp -e /path/pi-dew-extension.mjs \
  --no-skills --no-prompt-templates --no-themes --no-context-files \
  --model dewmock/mock-1
#   `--no-extensions` also disables built-in extensions, so `-e builtin:mcp` is required.
#   Without `--no-extensions`, the built-in MCP extension loads automatically.

# User-config mode (keep user extensions, skills, models, auth, sessions; inject only our ext):
/opt/homebrew/bin/pi --mode rpc --session-dir <sessions> -e /path/pi-dew-extension.mjs
#   (omit --session-dir to share the user's default ~/.pi/agent/sessions and let their pi UI see chats)
```

Env for the extension: `DEW_RUN_ID`, `DEW_MCP_MODE=http|stdio`, `DEW_MCP_URL`, `DEW_MCP_HEADERS` (JSON),
`DEW_MCP_COMMAND`/`DEW_MCP_ARGS`/`DEW_MCP_ENV` (stdio), `DEW_MCP_EXPOSURE` (default `direct`),
`DEW_APPROVAL=allow|ask|deny`, `DEW_APPROVAL_PATTERN` (default `^mcp__dew__`), `DEW_PI_EVENT_LOG`,
`DEW_TOOLS_FILE`. Set `PI_OFFLINE=1` / `PI_SKIP_VERSION_CHECK=1` to avoid pi.dev startup traffic.

### 3.2 What the model sees

- Minimal isolated run (our mock advertises resources): 10 tools — `read, bash, edit, write`,
  `mcp__dew__dew_open`, `mcp__dew__dew_elements`, `mcp__dew__dew_screenshot`, plus the 3 MCP resource
  tools. Without resources it is 7.
- Real user config + `-e` only: **49 tools / 36 active**, including user extensions/packages
  `pi-browseruse-playwriter`, `pi-external-agent`, `@aliou/pi-processes`, SoL-Pi, `smart-web-tools`,
  `fast-context`, plus our 3 `mcp__dew__*` tools (`evidence/pi_realconfig.txt`). No config edits were
  needed; **user extensions/skills/sessions stay enabled alongside the injection**.
- Product decision: with user config loaded the model has duplicate browser tools (user's
  `browser_*`/`browser_use`), and 49 tools inflate the prompt. Use `--tools` to scope (e.g.
  `--tools read,bash,mcp__dew__*`; note MCP tools are kept by default unless a `--tools` entry starts
  with `mcp__`; `--no-mcp` disables MCP), or isolate with `--no-extensions -e builtin:mcp -e ext`.
- `--tools` does not by itself disable MCP tools; `--exclude-tools 'mcp__*'` or `--no-mcp` does.

### 3.3 Events / RPC protocol (source + observed)

Source: `/opt/homebrew/Cellar/pi-coding-agent/1.10.0/libexec/lib/node_modules/@earendil-works/pi-coding-agent/docs/{rpc.md,rpc-commands.md,rpc-extension-ui.md,json.md,extensions.md,mcp.md}`.
RPC is **not** JSON-RPC: commands and events share one JSONL stream on stdin/stdout; commands get
`{"type":"response","command":…,"success":…,"data":…}`. stdout is protocol-only; stderr is diagnostics.
Wait for `agent_settled` (not `agent_end`): retries/compaction/steer/follow-up can continue after
`agent_end` (`agent_end.willRetry`).

Observed turn (`evidence/pi_turn.txt`, raw `evidence/pi_turn/pi-turn-min-stdout.jsonl`):

| UI need | pi RPC record / field |
|---|---|
| user prompt | `prompt` cmd `{message, images?, streamingBehavior?}` → response `data.disposition: "started"\|"queued"\|"handled"`; user message echoed as `message_start/message_end` role `user` |
| text deltas | `message_update` with `assistantMessageEvent.type`: `text_start` → `text_delta` (`contentIndex`,`delta`) → `text_end` (`content`) |
| reasoning | `thinking_start` → `thinking_delta` → `thinking_end`; final `message_end.message.content` has `{type:"thinking", thinking, thinkingSignature:"reasoning_content"}` (observed) |
| tool call start/args | `toolcall_start` (`id`,`toolName`) → `toolcall_delta` (`delta` JSON fragments) → `toolcall_end` (`toolCall:{id,name,arguments}`); then `tool_execution_start {toolCallId,toolName,args}` |
| tool result | `tool_execution_end {toolCallId,toolName,result:{content:[…],details},isError,durationMs}`; then `message_start/end` role `toolResult`; `tool_result` extension hook runs before this |
| approval | `extension_ui_request {id, method:"confirm", title, message}` → reply `{"type":"extension_ui_response","id":…,"confirmed":true|false}`; denial yields `tool_execution_end … isError:true` + `toolResult` `"… was not approved by the user"` |
| approval events | `ui_prompt_start` / `ui_prompt_end` extension events (source; `blockedKind: "permission"`/`"question"`) |
| usage | `message_end.message.usage` (input/output/cacheRead/cacheWrite/reasoning/totalTokens/cost); `turn_end.message.usage`; top-level `usage` on every `message_update` |
| turn end / settle | `turn_end {message, toolResults}`; `agent_end {messages, willRetry}`; `agent_settled {aborted}`. `aborted:true` observed after `abort` |
| errors | provider failure: `message_end` assistant `stopReason:"error"`, `errorMessage:"Connection error.: connect ECONNREFUSED …"`; pi retried with backoff (new `turn_start`/`agent_start` at 2 s/4 s/8 s) until `agent_settled`. Treat `stopReason:"error"` + settle as the failure to render |
| queue/steer | `queue_update {steering:[…], followUp:[…]}` (complete current queues). `steer`/`follow_up` responses `data.disposition:"queued"`; `prompt` while streaming needs `streamingBehavior:"steer"\|"followUp"` |
| other | `compaction_start/end`, `session_info_changed`, `thinking_level_changed`, `entry_appended`, `bash_execution_update`; extension UI fire-and-forget `setStatus`/`setWidget`/`notify` (user extensions emit these; ignore/accept) |

Exact approval request observed:

```json
{"type":"extension_ui_request","id":"0996f418-…","method":"confirm","title":"Allow tool call?","message":"mcp__dew__dew_open: {\"url\":\"https://example.com/\",\"wait\":true}"}
```

Exact tool events observed:

```json
{"type":"tool_execution_start","toolCallId":"call_mcp__dew__dew_open_…","toolName":"mcp__dew__dew_open","args":{"url":"https://example.com/","wait":true}}
{"type":"tool_execution_end","toolCallId":"call_mcp__dew__dew_open_…","toolName":"mcp__dew__dew_open","result":{"content":[{"type":"text","text":"{\"mock\":true,\"run_id\":\"run-pi-turn-1797261131\",…}"}],"details":{}},"isError":false}
{"type":"tool_execution_end","toolCallId":"call_mcp__dew__dew_open_…","toolName":"mcp__dew__dew_open","result":{"content":[{"type":"text","text":"mcp__dew__dew_open was not approved by the user"}],"details":{}},"isError":true}
```

Verified behaviour:
- **Approve then deny in one process**: prompt 1 settled 1.26 s, prompt 2 settled 1.28 s; approve → MCP
  `tool_call` logged with `runId=run-pi-turn-…`, final text; deny → no MCP call, error tool result,
  model still answered.
- **Steering/follow-up** (`evidence/pi_steer.txt`): `steer` queued at 1.46 s; `follow_up` queued at
  1.71 s; steering delivered before the next model step (`queue_update steering:[]` + new
  `turn_start` at 2.15 s); follow-up delivered after the run's natural end (`queue_update` cleared at
  3.98 s); `agent_settled` only at 5.81 s after follow-up finished. No new process is needed.
- **Abort** (`evidence/pi_abort.txt`): `abort` while streaming → `agent_settled {aborted:true}` in
  1.42 s, abort response `success:true`, state `isStreaming:false`.
- **Sessions** (`evidence/pi_resume.txt`): run 0 with `--session-id dew-poc-resume-1 --session-dir …`
  created `…/<timestamp>_dew-poc-resume-1.jsonl` (session JSONL v3, header
  `{"type":"session","version":3,"id":…,"cwd":…}`); run 1 (new process, same flags) loaded 5 messages
  (`get_messages` roles `system,user,assistant,toolResult,assistant`) and completed in 1.07 s. First
  creation prints on stderr: `Warning: No project session found with id '…'; creating a new session with
  that id.` Other session commands exist (`--continue`, `--session <path|id>`, `--fork`, RPC
  `new_session`/`switch_session`/`fork`/`clone`; not exercised).
- **Model/effort**: user defaults are respected when not overridden — real config reported
  `kimi-coding/k3.1-pro-highspeed`, `thinkingLevel:"high"`, `steeringMode/followUpMode:"one-at-a-time"`
  (`evidence/pi_defaults.txt`; `pi --list-models` works offline; see login-shell note below). Override per run with
  `--model provider/id` or `--model id:high`, `--thinking off|minimal|low|medium|high|xhigh|max`;
  mid-session RPC: `set_model {provider, modelId}`, `set_thinking_level {level}`,
  `get_available_models`, `get_available_thinking_levels`. A minimal agent dir with no
  `defaultThinkingLevel` reported `medium`.
- **Lifecycle** (`evidence/pi_lifecycle.txt`, `evidence/pi_userlife.txt`, `evidence/pi_realconfig.txt`):
  - isolated: MCP `tools/list` **0.21 s** after spawn; idle RSS **125.2 MB**; no child processes;
    closing stdin → exit 0 in **0.01 s**, no orphans; pi sends MCP `DELETE` on exit.
  - user-config copy (33 tools): tools/list 0.32 s; RSS 162.3 MB; no children; clean exit.
  - real user config (49 tools): RSS 163.2 MB; no children; commands worked; no user files changed.
- **Minimal PATH**: with `PATH=/usr/bin:/bin:/usr/sbin:/sbin`, `/opt/homebrew/bin/pi` still works
  (`libexec/bin/pi` shebang is `#!/opt/homebrew/opt/node/bin/node`, Node v26.15.0); no `node` needed on
  PATH. Requires Homebrew's `node` at that absolute path (README: Node ≥22.19).
- **Login-shell env matters for providers**: our agent shell had no provider env vars; pi listed 8
  models in 2 providers (`kimi-coding` 6 + `local-8080` 1) via `auth.json`/`models.json`. Under the
  user's login shell (`zsh -lic`) the same `pi --list-models` listed **38 models across 5 providers**
  (`deepseek`, `kimi-coding`, `local-8080`, `tomcat-anthropic`, `tomcat-openai`) because the login shell
  exports `DEEPSEEK_API_KEY`, `TOMCAT_API_KEY`, `TOMCATBLOG_API_KEY` used by `models.json` `$VAR`
  interpolation / provider auth (also measured by teammate pidsh: 7 vs 38). **Spawn pi with
  `LoginEnvironment.read`** (as Dew already does for dev servers) or merge the login env, otherwise
  env-keyed providers silently disappear from the model picker while `auth.json` providers still work.
- **Gotcha**: extension commands (`/dew-tools`, user `/commands`) were not recognized when sent very
  early with a stdio MCP server (recognized after ~4 s; HTTP after ~2 s; normal prompts work immediately
  and wait up to 10 s for `direct` servers). For the native chat, always send **normal prompts**, not
  extension commands, and wait for a ready signal (e.g., first `get_commands`/tools snapshot or short
  delay).
- Pi approval and MCP tool calls: `tool_execution_start` is emitted **before** the `tool_call` hook
  (hence before the confirm UI); render the tool as "awaiting approval" when the confirm arrives.

## 4. dsh integration (verified)

### 4.1 Wiring

```sh
# What worked (absolute node avoids `#!/usr/bin/env node` PATH issues):
/opt/homebrew/opt/node/bin/node \
  /Users/tomcat/.bun/install/global/node_modules/@deepseek-ai/dsh/lib/bin.js \
  --profile acp \
  --patch /path/to/user-web-profile-copy-or-models-overlay.yml \
  --patch /path/to/run-overlay.yml
```

Env: `DSH_HOME` (temp copy for POC; default `~/.dsh`), `DSH_TELEMETRY_MODE=DISABLED` (user's home
patch already disables `session-telemetry-otel`), `DSH_PERMISSION_MODE=workspace-write|read-only|danger-full-access`,
`DEWMOCK_API_KEY=…` for the mock provider. `dsh` is a bun global install at
`/Users/tomcat/.bun/bin/dsh` → `../install/global/node_modules/@deepseek-ai/dsh/lib/bin.js`; runtime is
Node (`#!/usr/bin/env node`), **not** bun.

ACP handshake:

```json
→ {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{},"clientInfo":{"name":"Dew","version":"…"}}}
← {"result":{"protocolVersion":1,"agentInfo":{"name":"deepseek-harness-acp","version":"0.0.1"},
   "agentCapabilities":{"mcpCapabilities":{"http":true},
     "promptCapabilities":{"image":false,"audio":false,"embeddedContext":false},
     "sessionCapabilities":{"close":{},"list":{},"resume":{}}},"authMethods":[]}}
→ {"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":"/abs/workspace",
   "mcpServers":[{"type":"http","name":"dew","url":"http://127.0.0.1:PORT/runs/R/mcp",
                  "headers":[{"name":"Authorization","value":"Bearer …"},{"name":"X-Dew-Run","value":"R"}]}]}}
← {"result":{"sessionId":"<uuid>","configOptions":[…]}}
```

- `mcpServers` entry shapes (`dsh-acp/src/mcp.ts` + ACP SDK): HTTP
  `{type:"http", name, url, headers:[{name,value}]}`; stdio `{name, command:"<absolute path>", args:[…],
  env:[{name,value}]}`. `additionalDirectories` must be omitted/empty (non-empty is rejected). `cwd`
  must be absolute. Duplicate/invalid names are rejected (`[A-Za-z0-9_-]{1,32}`, else slug+hash).
- Server name `dew` yields tool names `mcp__dew__<tool>` (verified in model requests).

### 4.2 What the model sees

With the stock `dsh-base` + `dsh-acp-app` bundles and our temp home, **29 tools** were declared:
`apply_patch, bash, create_goal, edit, get_goal, glob, grep, job_kill, job_list, job_output, list_agents,
list_mcp_resource_templates, list_mcp_resources, mcp__dew__dew_elements, mcp__dew__dew_open,
mcp__dew__dew_screenshot, read, read_image, read_mcp_resource, send_message, skill, subagent,
subagent_fork, todo_write, update_goal, wait_agent, web_fetch, workflow, write` (alphabetical; 3 MCP +
3 resource tools; 23 native). Note the broad coding-harness surface (subagent, workflow, web, jobs).
A native browser chat may want a per-run overlay disabling rows it does not want
(`tool-subagent`, `tool-workflow`, `web`, etc.) — not exercised. DSH also injects context as additional
`user` messages (system prompt + system-reminders for skills/cwd; observed roles
`system,user,user,user`). Those are not ACP updates; the client must render **its own** user prompt and
never reconstruct chat turns from model requests. DSH loads user skills from `~/.agents/skills`
regardless of `DSH_HOME` (observed in temp home) and project instructions from cwd `AGENTS.md`.

### 4.3 Events and config over ACP (source + observed)

Source: `/Users/tomcat/.bun/install/global/node_modules/@deepseek-ai/dsh-acp/src/{index.ts,session.ts,updates.ts,mcp.ts,model-control.ts,codec.ts,content.ts}`.
Notifications are `session/update {sessionId, update}`. Only five variants are emitted by this bridge:

| UI need | dsh ACP record / field |
|---|---|
| text deltas / final text | `sessionUpdate:"agent_message_chunk"`, `messageId`, `content:{type:"text",text}` |
| reasoning | `sessionUpdate:"agent_thought_chunk"`, `messageId`, `content:{type:"text",text}` (observed from `reasoning_content`) |
| tool call start/args | `sessionUpdate:"tool_call"`, `toolCallId`, `title` (raw tool name), `kind:"other"`, `status:"in_progress"`, `rawInput` (parsed args object) |
| tool result/end | `sessionUpdate:"tool_call_update"`, `toolCallId`, `status:"completed"\|"failed"`, `content:[{type:"content",content:{type:"text"\|"image",…}}]` |
| approval | server→client request `session/request_permission {sessionId, toolCall:{toolCallId}, options:[allow-once, reject-once]}`; answer `{outcome:{outcome:"selected",optionId:"allow-once"\|"reject-once"}}` or `{outcome:{outcome:"cancelled"}}` |
| usage | `sessionUpdate:"usage_update"`, `used` (tokens), `size` (context window), emitted before/after each assistant message |
| config change | `sessionUpdate:"config_option_update"`, `configOptions` (on provider topology change; source) |
| turn end | `session/prompt` response `{"stopReason":"end_turn"\|"max_tokens"\|"cancelled"}`; **no** explicit turn-end notification |
| errors | `session/prompt` JSON-RPC error `-32603 "Internal error: turn failed: <message>"` (observed with ECONNREFUSED); `max_tokens` stop reason; `interrupted`/cancel → `cancelled`; a turn aborted by a hook maps to `end_turn` (`codec.ts`) |
| cancellation | notification `session/cancel {sessionId}`; in-flight prompt resolves `{stopReason:"cancelled"}` |
| in-flight / no steer | second `session/prompt` for the same session while one is in flight → `-32602 "Invalid params: a prompt is already in flight for this session"`. Follow-up = new `session/prompt` after the first response. No steer. |
| queue | none exposed in ACP; the client queues locally |

Exact observed tool/thought/result updates (`evidence/dsh_approval/dsh-approval-acp.jsonl`):

```json
{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"…","update":{"sessionUpdate":"agent_thought_chunk","messageId":"…","content":{"type":"text","text":"Mock reasoning: plan the call first."}}}}
{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"…","update":{"sessionUpdate":"tool_call","toolCallId":"call_mcp__dew__dew_open_…","title":"mcp__dew__dew_open","kind":"other","status":"in_progress","rawInput":{"url":"https://example.com/","wait":true}}}}
{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"…","update":{"sessionUpdate":"tool_call_update","toolCallId":"call_mcp__dew__dew_open_…","status":"completed","content":[{"type":"content","content":{"type":"text","text":"{\"mock\":true,\"run_id\":\"run-dsh-approval-…\",…}"}}]}}}
{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"…","update":{"sessionUpdate":"agent_message_chunk","messageId":"…","content":{"type":"text","text":"POC mock final answer: opened the page with Dew tools."}}}}
{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"…","update":{"sessionUpdate":"usage_update","used":8204,"size":128000}}}
```

Exact permission request observed:

```json
{"jsonrpc":"2.0","id":0,"method":"session/request_permission","params":{
  "sessionId":"0b6b2a43-…",
  "toolCall":{"toolCallId":"call_bash_ab05be92"},
  "options":[{"optionId":"allow-once","name":"Allow once","kind":"allow_once"},
             {"optionId":"reject-once","name":"Reject","kind":"reject_once"}]}}
```

Verified behaviour:
- **Full turn** (`evidence/dsh_turn.txt`): `initialize` 0.55 s, `session/new` 0.61 s, prompt response
  `stopReason:"end_turn"` 0.11 s after acceptance; updates: thought → usage → tool_call → tool_call_update
  → thought → message → usage. MCP call logged with `runId=run-dsh-turn-…`.
- **Approval + reject + danger**:
  - `workspace-write` + bash `sandbox_permissions:"danger-full-access"` + justification → one
    `session/request_permission`; `allow-once` → bash runs (`dew-approval-ok`), `tool_call_update
    status:"completed"` (`evidence/dsh_approval.txt`). `reject-once` → `tool_call_update status:"failed"`
    with `"Error: the user rejected escalating this command to \"danger-full-access\"; it stays
    denied, so stop and explain instead of working around it"` (`evidence/dsh_reject.txt`).
  - `DSH_PERMISSION_MODE=danger-full-access` (or web patch `defaultPreset: danger-full-access`):
    escalation runs without any permission request (`evidence/dsh_danger.txt`); session file records
    `permission/preset danger-full-access`, `sandbox/mode danger-full-access`, `approval/policy never`.
  - Stock MCP tool calls (`mcp__dew__*`) did **not** trigger approval in workspace-write (approval is
    a sandbox-escalation gate, not a generic tool gate). If the app wants per-tool confirmation for
    Dew browser actions in dsh, it needs a policy plugin/overlay or acceptance that MCP tools are
    unguarded.
- **Concurrent sessions** (`evidence/dsh_concurrent.txt`): two `session/new` on one process (0.57 s /
  0.59 s); two prompts ran concurrently and both completed in ~1.76 s (with a 500 ms model delay per
  step); 7 updates each; MCP tool calls carried distinct `runId`s (`run-dsh-concA-…`,
  `run-dsh-concB-…`). One ACP process can host multiple concurrent sessions.
- **In-flight/cancel/follow-up** (`evidence/dsh_inflight.txt`): second prompt → `-32602`; `session/cancel`
  → first prompt resolved `{stopReason:"cancelled"}` at 0.92 s; a new prompt afterwards completed
  `end_turn`. No error update was emitted for the cancelled prompt.
- **Sessions/resume** (`evidence/dsh_resume.txt`): run 0 creates session; `session/list {cwd}` after
  close lists it (active sessions are excluded, newest first; `cwd` reported canonically as
  `/private/tmp/…`). Restart → `session/resume {sessionId, cwd, mcpServers}` succeeds in 0.56 s and
  returns `configOptions`; the follow-up model request had 11 messages including run 0's turns
  (`evidence/dsh_resume/mock-llm.jsonl`: `msgCount: 11 → 13 → 15`), proving history restore.
  - `session/load` → `-32601 "Method not found: session/load"`; use **`session/resume`**.
  - `session/resume` on an already-active session → `-32602 "Invalid params: session is already
    active: …"`.
  - `session/resume` requires the same canonical `cwd`; missing/other cwd → invalid params.
  - Session files: `$DSH_HOME/sessions/--<encoded-cwd>--/<sessionId>/session.v4.jsonl.zstd` (+
    `session.lock`), zstd-compressed JSONL v4; header `{"type":"session","version":4,"id":…,"cwd":…}`;
    contains `permission/preset`, `sandbox/mode`, `approval/policy`, turns, etc. Marker verified via
    `zstd -dc` (`DEW-DSH-MARKER-777` present).
  - `session/close {sessionId}` closes a session; stdin EOF tears down all sessions and exits 0.
- **Model/effort config**:
  - `session/new` returns `configOptions`: `model` (type `select`, grouped by provider; `currentValue`
    is an **opaque JSON string** like `"[\"dewmock\",\"mock-1\"]"`, options values identical form) and
    `reasoning_effort` (category `thought_level`, values e.g. `off/low/medium/high`, or provider
    default `""`). With `deepseek-v4-flash` observed `currentValue:"high"`, values
    `off/low/high/max`.
  - `session/set_config_option {sessionId, configId:"model"|"reasoning_effort", value}` returns the full
    new `configOptions`; invalid/mismatched values → `-32602 "Invalid params: unknown model option: …"`
    (must use the exact opaque string). Verified reasoning_effort set `high`, model set with exact
    value; changes apply from the next model step (`model-control.ts`).
  - **`session/set_mode` is not supported** (→ `-32601 Method not found`): no ACP way to change the
    permission preset mid-session. Preset comes from `permission.defaultPreset` or inferred from
    `DSH_PERMISSION_MODE` at boot (`dsh-permission-presets/src/index.ts`).
  - `authMethods: []` — no ACP auth; credentials come from DSH config (`$DSH_HOME/.credentials.yaml`
    > inherited env > cwd `.env` > `$DSH_HOME/.env`, per `dsh-credentials-local/src/index.ts`).
- **Lifecycle** (`evidence/dsh_lifecycle.txt`, `evidence/dsh_stdio_lifecycle.txt`):
  - `initialize` **0.53 s**, `session/new` (HTTP MCP + config options) **0.58 s**; idle RSS
    **230.3 MB**; **0 children**; stdin close → exit 0 (teardown <2.7 s including our sleeps); no
    orphans; MCP `tools/list` during `session/new`.
  - Stdio MCP: `session/new` 0.63 s; one node child while active (~50 MB RSS; 52.5 MB measured in
    smoke), gone after clean EOF; after `SIGKILL` of dsh the mock child exited because it honours stdin
    EOF. App should still spawn agents in their own process group and kill the group on force-quit.
  - `session/new` on a stdio session launches the stdio server **twice** (discovery probe then real
    connect); allow for that in the bridge (idempotent startup, no side effects on probe).
- **Minimal PATH** (`evidence/dsh_minenv.txt`): `dsh` symlink with `PATH=/usr/bin:/bin:/usr/sbin:/sbin`
  fails `rc=127 env: node: No such file or directory`; `<abs node> …/dsh/lib/bin.js` works with minimal
  PATH and even without `HOME` (with `DSH_HOME` set). With `/opt/homebrew/opt/node/bin` on PATH the
  `dsh` symlink works.

### 4.4 User configuration reuse for dsh (important)

- `dsh --profile acp` composes: `dsh-base` bundle → `dsh-acp-app` bundle → `$DSH_HOME/profiles/acp/cordis.patch.yml`
  → home patch `$DSH_HOME/cordis.patch.yml` → `--patch` overlays (last wins, whole-row config replacement;
  `~/pi-work/pi-external-agent/src/dsh-launch.ts` documents the same order).
- The user's real ACP profile patch is `[]`. Their models, permission default (`danger-full-access`),
  agent preset, session-log setting, etc. live in **`~/.dsh/profiles/web/cordis.patch.yml`**, which
  `--profile acp` does **not** read. Consequences:
  - Default ACP start is `provider: deepseek-official`, `model: deepseek-v4-flash` (from
    `dsh-acp-app/cordis.patch.yml`), not the user's web-selected model. `llm-pi-ai` is empty/dormant;
    permission row has presets but no `defaultPreset`, so `DSH_PERMISSION_MODE` (default
    `workspace-write`) drives initial mode.
  - **Passing the user's web patch as an earlier `--patch` works** (verified):
    `--patch ~/.dsh/profiles/web/cordis.patch.yml` gave ACP the `local` provider models from that patch
    and initial preset `danger-full-access` (`sandbox/mode danger-full-access`, `approval/policy never`);
    `kimi-coding`/`tomcat-openai` did not list in our temp home (no real credential refs there; the
    bridge silently drops provider groups whose model listing fails — verify them once with real
    `DSH_HOME`/credentials). All UI/agent-preset rows in the patch were accepted without error
    in this boot. A curated overlay (models + permission rows) is safer than passing the whole web patch.
  - Ordering matters for tiers: a web/profile patch's `permission.defaultPreset` can override
    `DSH_PERMISSION_MODE`; the pi-external-agent approach puts an app **permission overlay last**
    restating the three presets and `defaultPreset: !!js process.env.DSH_PERMISSION_MODE ?? 'workspace-write'`.
    Use the same pattern if the app offers its own tier switch.
  - Model selection for the native chat should either (a) overlay `- id: acp; config: {provider, model}`,
    or (b) let the app's model picker call `session/set_config_option` using values from `configOptions`
    (which will include user providers once the web/models overlay is passed).
  - Auth: with `DSH_HOME` unset it defaults to `~/.dsh` (credentials from `~/.dsh/.credentials.yaml`
    or env); for POC we used a temp `DSH_HOME` with no credentials and a mock provider, so real
    credential resolution per provider was not exercised (source/doc verified; needs one real turn).
  - `dsh --profile acp --dump-config` is an offline, side-effect-free way to inspect composition;
    `--dump-config` with real `DSH_HOME` showed `session-telemetry-otel` disabled by
    `~/.dsh/cordis.patch.yml`.

## 5. Recommended native chat event mapping (summary)

**pi RPC → chat**
- user bubble: from the app's own send + `message_start`/`message_end` role `user`.
- assistant text: accumulate `message_update.text_delta`; replace with `message_end.message` text content.
- thinking: `thinking_start/delta/end`; replace from `message_end.message` `{type:"thinking"}`; collapse
  after turn by default.
- tool cards: on `tool_execution_start`, create card keyed by `toolCallId` (name/args); if
  `extension_ui_request confirm` arrives, show approval sheet for that call; on
  `tool_execution_end`, set result/`isError` (and render image blocks); `tool_result` hook can patch.
- turn state: `agent_start`/`turn_start` → running; `turn_end` → step done; `agent_end` → low-level run
  ended (`willRetry`); `agent_settled {aborted}` → idle; then `get_state` for authoritative state.
- queue/steer: render `queue_update` chips; `steer` for "interrupt/redirect", `follow_up` for "send
  after"; `clear_queue`+`abort` for Esc (restore queue text to composer).
- errors: assistant `message_end` with `stopReason:"error"` and `errorMessage`; retry cycles until
  `agent_settled`.
- usage: `message_end.message.usage` / `turn_end.message.usage` (cost included when provider supplies).

**dsh ACP → chat**
- user bubble: the app's own prompt (no echo update).
- assistant text: append `agent_message_chunk.content.text`; group by `messageId`.
- thinking: `agent_thought_chunk` (group by `messageId`; not every message has one).
- tool cards: `tool_call` (id, title=tool name, rawInput) → `tool_call_update` (status, content); on
  `session/request_permission`, find card by `toolCall.toolCallId` and show allow-once/reject-once;
  reply with selected optionId or cancelled.
- run state: from `session/prompt` sent → running; response → idle (`stopReason`); `session/cancel` to
  stop; `session/request_permission` to block on approval; `session/update` may arrive before the
  prompt response (serialized).
- context usage: `usage_update {used,size}`; render as a context meter; no cost field.
- errors: JSON-RPC error from `session/prompt` (`-32603` turn failed, `-32602` invalid prompt, `-32601`
  unsupported method); `max_tokens` stop reason.
- multi-session: route updates by `params.sessionId`; `session/close` when a thread closes; snapshot via
  `session/list` and `session/resume`.

**Cross-agent invariants**
- Never infer user-visible turns from model-request messages (dsh adds hidden context user messages;
  pi system prompt is similar).
- Expect fire-and-forget extension UI noise from pi (user extensions `setStatus`/`setWidget`/`notify`).
- Both agents need app-side process/session lifetime management; keep process groups and kill on quit.

## 6. Timings / memory (measured on this machine, 2026-12-14)

| Scenario | Startup / handshake | Idle RSS | Children | Shutdown |
|---|---|---|---|---|
| pi, isolated (10 tools, HTTP MCP) | MCP `tools/list` 0.21 s after spawn; first prompt settled ~1.26 s incl. mock model | 125.2 MB | 0 | stdin EOF → exit 0 in 0.01 s; MCP DELETE |
| pi, temp user-config copy (33 tools) | tools/list 0.32 s | 162.3 MB | 0 | clean |
| pi, real `~/.pi/agent` (49 tools) | — (commands handled after ~2–4 s wait) | 163.2 MB | 0 | clean |
| pi, stdio MCP | child spawn + init + tools/list; commands needed ~4 s | +~50 MB child | 1 node child | child killed on EOF |
| dsh, HTTP MCP | `initialize` 0.53 s; `session/new` 0.58 s (includes MCP init + config options) | 230.3 MB | 0 | stdin EOF → exit 0; no MCP DELETE |
| dsh, stdio MCP | `session/new` 0.63 s | +~50 MB child | 1 node child | child gone on EOF; SIGKILL test left none (honours EOF) |
| mock servers | instant | ~53 MB each | — | — |

Two concurrent dsh sessions completed in parallel (~1.76 s each with 500 ms/step mock delay). pi is one
session per process over RPC (session switch/fork commands exist, not tested) — likely one pi process
per active chat thread; dsh can either share a process (multi-session verified) or use one process per
thread. Teammate `pidsh` measured 114 MB (bare) / 148 MB (user extensions) for pi and 233 MB for dsh
with their own probes; our numbers (125 MB / 162–163 MB / 230 MB) are the same order — differences come
from loaded extensions, env and measurement moment. For 1:1 resource parity, per-thread process on demand (start on first message, stop on idle)
fits both; dsh's ~230 MB baseline is the heavier one.

## 7. Packaging / paths / environment

- **pi**: `/opt/homebrew/bin/pi` → Cellar 1.10.0 `bin/pi` (bash wrapper) → `libexec/bin/pi` with
  `#!/opt/homebrew/opt/node/bin/node`; Homebrew dependency Node v26.15.0. No bundling required; spawn
  absolute. Settings/config: `~/.pi/agent` (`--agent-dir` / `PI_CODING_AGENT_DIR` override); sessions:
  `~/.pi/agent/sessions/<encoded-cwd>/<timestamp>_<id>.jsonl` (`--session-dir` /
  `PI_CODING_AGENT_SESSION_DIR` override); auth: `~/.pi/agent/auth.json` + provider env vars; models:
  `~/.pi/agent/models.json` (supports `$ENV` interpolation; we added a `dewmock` provider for the mock
  model); provider keys/interpolation resolved at request time. `PI_OFFLINE=1` avoids pi.dev startup
  traffic. `--no-approve` / `--approve` / `defaultProjectTrust` govern project-local `.pi` resources;
  in our RPC runs no trust prompt appeared (project-local `.pi` extension/settings in an untrusted temp
  cwd did not load even with `--approve` in one quick test — needs a proper project-dir test; the app
  should choose an explicit trust policy and pass `--approve`/`--no-approve`).
- **dsh**: `/Users/tomcat/.bun/bin/dsh` → `~/.bun/install/global/node_modules/@deepseek-ai/dsh/lib/bin.js`
  with `#!/usr/bin/env node`; Node v26 works (v26.13/v26.15); bun not required at runtime. Profile dir:
  `$DSH_HOME/profiles/<name>` (default `~/.dsh`), bundles resolved from the global install; sessions:
  `$DSH_HOME/sessions/<encoded-cwd>/<sessionId>/session.v4.jsonl.zstd`; credentials:
  `$DSH_HOME/.credentials.yaml` (refs like `DEEPSEEK_API_KEY`, `KIMI_CODING_API_KEY`) > env > cwd `.env`
  > `$DSH_HOME/.env`; user skills/instructions come from `~/.agents/skills` and cwd `AGENTS.md`.
  `DSH_TELEMETRY_MODE=DISABLED`; user home patch disables the OTel row anyway. To pass real model/perms,
  overlay the user's `web` profile patch before a per-run overlay (see §4.4). `dsh --profile acp
  --dump-config` is useful at startup for an offline compatibility probe (prior art does this).
- **Dew app spawn**: no sandbox/hardened runtime on local builds; reuse `LoginEnvironment.read`
  (`DevServerProcess.swift`) to recover login-shell PATH/Homebrew/fnm, then spawn with absolute
  `/opt/homebrew/bin/pi` and `<node> <dsh bin.js>`. Minimal env is enough for pi; dsh needs absolute node
  or node on PATH. Set `HOME` (default inherited), `DSH_HOME` (if not default), `DEW_*` run vars,
  `PI_OFFLINE=1`/`PI_SKIP_VERSION_CHECK=1`, `DSH_TELEMETRY_MODE=DISABLED`, and ensure `Contents/Helpers`
  or absolute paths for any `dew` CLI/MCP use. cwd should be the selected project folder (sessions are
  cwd-keyed on both sides).
- **Existing `dew mcp` (public)**: `Sources/DewShared/DewMCP.swift`, `Sources/DewCLI/MCP.swift`,
  `Sources/DewShared/DewWire.swift`, `Sources/DewApp/Control/DewCommands+Connect.swift`;
  tests in `Sources/DewApp/Testing/Suites/UIDewMCPTests.swift`. It already gives both agents every Dew
  command as MCP tools over stdio; `dew mcp --config` prints configs. It exits silently (rc 0) when Dew
  isn't running; requires the outside-agents permission switch; no run/thread identity. A fork can add
  a run-scoped variant or, preferably, host the per-run HTTP server in-app.

## 8. Gotchas checklist

1. **dsh ACP ignores the web profile config** (models, permission default, presets, agent preset) —
   overlay `~/.dsh/profiles/web/cordis.patch.yml` or build a merge. Verify real providers list once
   credentials are present.
2. **Patch semantics**: a patch replaces a row's whole `config`; ordering is
   base → profile → home → `--patch` order. Put the app permission overlay last if the app's tier must
   win over a profile's `defaultPreset`.
3. **dsh needs `node` on PATH** (shebang) while pi pins Node absolutely. Use absolute node + `bin.js`
   or login-shell env.
4. **dsh `mcpServers` headers/env are arrays of `{name,value}`; pi headers/env are objects.** dsh stdio
   `command` must be absolute. dsh server names are normalized to `[A-Za-z0-9_-]{1,32}`.
5. **dsh probes `server/discover`** before MCP `initialize`, and launches stdio servers twice; tolerate
   `-32601` and idempotent startup. **GET SSE** may get 405. **dsh does not DELETE HTTP MCP sessions.**
6. **Screenshot/image blocks**: pi passes images through; dsh transcodes to webp when the model declares
   image input, otherwise replaces them with a text placeholder. MCP advertising `resources` adds three
   resource tools to both models — don't advertise unless implemented.
7. **pi has no built-in MCP approval**; add a `tool_call` handler using `ctx.ui.confirm` (RPC
   `extension_ui_request`/`extension_ui_response`), or a policy extension. Remember `tool_execution_start`
   precedes the approval dialog.
8. **dsh MCP tools are not approval-gated**; only wider-sandbox bash/fs escalations go through
   `session/request_permission` (`allow-once`/`reject-once`). `DSH_PERMISSION_MODE`/online preset
   controls this; `session/set_mode` doesn't exist over ACP.
9. **dsh has no steer**: one prompt in flight per session (`-32602`), cancel + follow-up only. pi has
   `steer`, `follow_up`, `streamingBehavior`, `clear_queue`, `abort`.
10. **Settlement**: pi → wait for `agent_settled`; dsh → wait for the `session/prompt` response (and
    `session/request_permission` answers). Don't treat pi's prompt response as completion.
11. **Session keys**: pi sessions are per cwd + `--session-dir`; dsh sessions are per canonical cwd and
    `session/resume` requires the same cwd; `session/list` excludes active sessions. Use `session/resume`
    (not `session/load`) and `session/close`/stdin-EOF cleanup.
12. **Config option values for dsh are opaque JSON strings** (`"[\"provider\",\"model\"]"`); use values
    verbatim from `configOptions`.
13. **pi user extensions add duplicate browser tools and UI requests**; decide isolated vs user-config
    mode per chat, and ignore/allow fire-and-forget `setStatus`/`setWidget`/`notify`.
14. **Early extension commands** aren't recognized until extensions finish binding (observed ~2 s HTTP,
    ~3-4 s stdio MCP); normal prompts are safe.
15. **App quit / EOF with pending prompts or approvals**: pi orderly shutdown waits for pending work;
    dsh tears down sessions on EOF. Kill the process group after a grace timeout; dsh's stdio MCP child
    and any shell tools should be reaped with it.
16. **No real-turn verification yet** of provider-specific reasoning signatures, tool-schema acceptance,
    real credential resolution and cost reporting (see §10).

## 9. Verdict

**Go.** The architecture (Dew owns per-run MCP HTTP bridge; spawns pi over RPC and dsh over ACP; renders
native chat from the structured streams; owns approvals/lifecycle) is proven for every mechanical
piece: MCP discovery/tool execution with per-run identity, streaming text/reasoning/tool/usage events,
approval round-trips for both, multi-session/cancel/resume, and clean process lifetimes without heavy
dependencies. pi is the lighter, simpler backend (125–167 MB, RPC JSONL, steer/follow-up, trivial
approval extension); dsh is heavier (230 MB, ACP, richer harness/tool surface, config isolation from the
web profile) but supports concurrent sessions in one process and its ACP protocol is clean and
well-documented.

Suggested shape for the fork:
1. In-app `DewMCPHTTPServer` (loopback, per-run URL + bearer token, tools per run, image blocks,
   optional SSE later) — or extend `dew mcp` with run identity if reusing the public CLI.
2. `PiBackend` (RPC): spawn absolute `/opt/homebrew/bin/pi` with `-e dew-extension.mjs`
   (run id/env), `--session-id`/`--session-dir`, model/thinking; extension also carries the approval
   gate; consume `agent_settled`, `message_update`, `tool_execution_*`, `extension_ui_request`,
   `queue_update`, `message_end.usage`.
3. `DshBackend` (ACP): spawn `<node> <dsh bin.js> --profile acp --patch <models overlay from user's web
   profile> --patch <app overlay>` with `DSH_HOME`/`DSH_TELEMETRY_MODE`; `session/new` with the per-run
   MCP server; consume `session/update`, `session/request_permission`, prompt response; choose model/effort
   from `configOptions`; `session/resume` on restart.
4. A small shared `AgentRun`/`ChatStream` model (thread id ↔ run id ↔ process/session ↔ queue/approval)
   and AppKit views for transcript/tool cards/approval sheet/context meter.

## 10. Remaining unknowns / what needs a real turn (ask lead)

No real external model calls were made. Scripted local model turns (`mock-llm.mjs`) proved the plumbing,
but these need one minimal real turn per backend (no code changes, user credentials only; ask lead to
approve spending):

1. **pi real turn** (~1 short turn, e.g. choose `kimi-coding/kimi-for-coding` or
   `deepseek/deepseek-flash`; at pi's listed `kimi-coding` K3.1 cost ($4/M in, $20/M out) a 2–5k-token
   turn is well under $0.05; pick the cheapest authed model). **Run it from the user's login-shell
   environment** (e.g. `zsh -lic '…'` or Dew's `LoginEnvironment`) so `DEEPSEEK_API_KEY`/
   `TOMCAT_API_KEY` are present and the full 5-provider catalog is available:
   ```sh
   DEW_RUN_ID=real-pi-1 DEW_MCP_MODE=http \
   DEW_MCP_URL=http://127.0.0.1:<mcp-port>/runs/real-pi-1/mcp \
   DEW_APPROVAL=ask DEW_PI_EVENT_LOG=/tmp/dew-research/poc/logs/real-pi-events.jsonl \
   /opt/homebrew/bin/pi --mode rpc --session-dir /tmp/dew-research/poc/pi-sessions-real \
     -e /tmp/dew-research/poc/pi-dew-extension.mjs \
     --model <cheapest-authed-model> --thinking low
   # stdin: {"id":"p1","type":"prompt","message":"Open https://example.com/ and report the title in one sentence."}
   # answer any extension_ui_request confirm with confirmed:true
   ```
   Expected: real text/thinking deltas, confirm dialog for `mcp__dew__dew_open`, MCP tool call with
   runId, tool result, final answer, `agent_settled`, usage/cost. Validates provider compatibility.
2. **dsh real turn** (~1 short turn on `deepseek-official/deepseek-v4-flash`; similarly small):
   ```sh
   DSH_HOME=$HOME/.dsh DSH_TELEMETRY_MODE=DISABLED DSH_PERMISSION_MODE=workspace-write \
   /opt/homebrew/opt/node/bin/node /Users/tomcat/.bun/install/global/node_modules/@deepseek-ai/dsh/lib/bin.js \
     --profile acp --patch $HOME/.dsh/profiles/web/cordis.patch.yml \
     --patch /tmp/dew-research/poc/dsh-app-overlay.yml   # e.g. only - id: acp; config: {provider: deepseek-official, model: deepseek-v4-flash}
   # initialize; session/new {cwd:/tmp/dew-research/poc/workspace, mcpServers:[{type:"http",name:"dew",url:<mcp>,headers:[...]}]};
   # session/prompt "Open https://example.com/ and report the title in one sentence."; answer request_permission if any.
   ```
   Expected: configOptions lists user's real providers (kimi-coding/tomcat-openai/local with real
   credentials; run in the login-shell env), real reasoning/tool/text updates, usage, MCP call
   attribution. Also optionally one
   bash-escalation turn to confirm `session/request_permission` with real dsh approval audit.
3. Open design questions for the plan (not POC blockers):
   - Isolation default for pi: user extensions vs `--no-extensions` (duplicate browser tools / prompt
     size vs user's own pi setup). Same for dsh: trim the 23 native harness tools for browser chat?
   - dsh model picker: overlay user's web models + app `session/set_config_option`, or embed the user's
     selected web model into the `acp` row.
   - Approval policy for **MCP** tools in dsh (stock has none); and pi's gate scope (MCP only vs all
     tools).
   - One process per thread vs shared dsh process (multi-session works; memory per extra session not
     measured); pi is one session per process.
   - Session dir strategy: let user's native pi/dsh UIs see in-app chats (share default session stores)
     or isolate them under the Dew profile.
   - Project trust handling for pi when cwd has `.pi`/`.agents`; and whether to expose pi's richer
     session commands (fork/clone/switch) or keep one thread = one pi process/session.
   - Image/vision path for dsh screenshots (choose vision model or render placeholder).
   - Cleanup of MCP sessions for dsh (no DELETE); token/URL rotation; loopback-only binding.
4. Not exercised in POC: real dsh approval audit rows, pi `--tools` scoping command line (docs only),
   pi `new_session`/`switch_session`/`fork` RPC, project trust with a real `.pi` project, dsh `config_option_update`
   notification, >2 concurrent sessions memory, and pi/dsh behavior when the app force-quits mid-approval.
   These are low-risk follow-ups after the real turns.

## 11. Constraints honoured

- No writes outside `/tmp/dew-research/poc`; user `~/.pi`, `~/.dsh`, `~/.pi-browser-use` mtimes unchanged;
  `~/.dsh/profiles/web/cordis.patch.yml` was only read/copied for testing.
- No external LLM requests: model endpoint was `127.0.0.1` mock; `PI_OFFLINE=1`;
  `DSH_TELEMETRY_MODE=DISABLED`; DSH temp home had no real creds; `pi --list-models`/`auth` only read
  local catalog.
- All POC processes cleaned up (`stop-servers.sh`, `run-evidence.sh`); no stale `/tmp/dew-research/poc`
  processes remained at hand-off.
- Scratch peer files in `/tmp/dew-research` were read but not overwritten; this report is
  `/tmp/dew-research/poc.md`.
