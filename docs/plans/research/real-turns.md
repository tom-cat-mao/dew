# Real-model POC turns (user-approved, 2026-12-14)

Two minimal real turns were run with the user's own provider credentials after their approval. Run from a login-shell
environment (`zsh -lic`), under `/tmp/dew-research/poc`; scripts `real_pi.py` and `real_dsh.py`; raw logs in
`/tmp/dew-research/poc/logs/real-*`. No user config was modified: pi used a temp `--session-dir`; dsh ran from a temp
copy of `~/.dsh` (profiles + credentials) that was deleted afterwards. No real Dew app was involved: the "Dew MCP"
server was the POC loopback mock (`mock-dew-mcp.mjs`), so the tool returned a mock page (`Mock: https://example.com/`).

Prompt for both: "Use the Dew browser tool mcp__dew__dew_open to open https://example.com/ and then report the page title in one sentence."

## pi (`--mode rpc`, clean toolset, real provider)

- Command shape: `pi --mode rpc --session-dir <tmp> --no-extensions -e builtin:mcp -e pi-dew-extension.mjs --no-skills --no-prompt-templates --no-themes --no-context-files --model <model> --thinking low` with per-run env (`DEW_RUN_ID`, `DEW_MCP_MODE=http`, `DEW_MCP_URL`, `DEW_APPROVAL=ask`, ...).
- First attempt `deepseek/deepseek-flash`: **failed with 401** — `Authentication Fails, Your api key: ****52fc is invalid`; the turn settled in 1.34 s with `stopReason: error`, no tool call, zero usage.
- Second attempt `tomcat-openai/ds/deepseek-flash`: **succeeded**, settled in 5.85 s (after approval).
  - MCP: `initialize` + `tools/list` at ~startup; real `tools/call` `dew_open` `{url: "https://example.com/"}` with run id; result returned.
  - Events: `agent_start`, `turn_start` x2, `message_start` x5, `message_update` x111 (`text_delta`, `thinking_delta`, `toolcall_*`), `tool_execution_start/end`, `extension_ui_request confirm` (answered `confirmed: true`), `message_end`, `turn_end` x2, `agent_end`, `agent_settled{aborted:false}`.
  - Usage (last assistant message): input 237, output 94, cacheRead 2432, reasoning 66, total 2763; provider did not report cost (`$0`).
  - Final text: `The Dew tool returned a mock page whose reported title is "Mock: https://example.com/" rather than the real example.com title.` (reasoning 298 chars; model correctly noticed the mock).
  - Exit 0; no children; no stderr.

## dsh (`--profile acp`, temp DSH home, web provider patch + app overlay, real provider)

- Temp `DSH_HOME`: copy of `~/.dsh/profiles`, `.credentials.yaml`, `.env`, `cordis.patch.yml`, `cordis.patch.pi-external-agent.yml`; deleted afterwards.
- Command shape: `<abs node> @deepseek-ai/dsh/lib/bin.js --profile acp --patch <web/cordis.patch.yml> --patch dsh-app-overlay.yml`, env `DSH_HOME=<tmp>`, `DSH_TELEMETRY_MODE=DISABLED`, `DSH_PERMISSION_MODE=workspace-write`, login-shell env.
- `initialize` 0.81 s; `session/new {cwd, mcpServers:[{type:"http", name:"dew", url, headers:[{name:"X-Dew-Run", value:<run>}]}]}` 0.92 s. Model groups advertised: local (2), kimi-coding (6), tomcat-openai (4), deepseek-official (3).
- `session/set_config_option` model → `["kimi-coding","kimi-for-coding"]` (0.92 s) and reasoning_effort → `low` (0.92 s) both succeeded.
- Prompt settled in 4.36 s: `session/prompt` → `stopReason: end_turn`.
  - Updates (7): `agent_message_chunk`, `agent_thought_chunk`, `tool_call` (`mcp__dew__dew_open`, rawInput `{url, wait:true}`), `tool_call_update` (completed), `usage_update`.
  - MCP log: `tools/list`; real `tools/call` `dew_open` with `{url, wait:true}`; result returned.
  - No `session/request_permission` (stock MCP tools do not prompt; only sandbox escalations do).
  - Usage: context `used: 8323 / 1048576`; no token/cost detail in `usage_update`.
  - Thinking chars: 418. Final text: `The page title is "Mock: https://example.com/".`
  - stderr noted `deepseek` API key 401 for model listing, then loaded bundled catalog — same invalid `deepseek` key as pi; `kimi-coding` worked.
  - Exit 0; no permission request; temp home removed.

## Takeaways

1. Both agents really call the per-run `mcp__dew__<tool>` tool over loopback HTTP MCP and surface structured tool steps; pi streams token deltas, dsh sends committed chunks.
2. Approval: pi's extension `tool_call` confirm round-trip works with a real model; dsh's MCP tools do not ask (by design) and no sandbox escalation happened for this prompt.
3. Auth: the `deepseek` provider key in the environment is currently invalid (401) for both; `tomcat-openai/ds/deepseek-flash` (pi) and `kimi-coding/kimi-for-coding` (dsh) work. Default model selection must not hard-code `deepseek/...`; surface auth errors clearly and let the user pick provider/model.
4. Real turns cost is small (pi ~2.8k tokens; dsh ~8.3k context); provider did not report dollar cost. Total well under $0.1.
5. Still not validated with real models: full user pi config (49 tools/36 active), image/screenshot results, dsh sandbox approval escalation, error/retry paths, and the real Dew in-process MCP bridge.
