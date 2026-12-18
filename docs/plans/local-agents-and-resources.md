# Dew fork 规划：把 pi / dsh 变成内置 agent，并降低资源占用

Status: Accepted（P0–P3 已实现，P4 引擎项保留）
Updated: 2026-12-18

> 调研与规划文档 · 2026-12-14
> 仓库：`/Users/tomcat/dew`，HEAD `46c51ef0f`（`computer-agent-labs/dew` 的公开仓库，fork 为 `tom-cat-mao/dew`）
> 本机：Apple M5 Pro / 64 GiB / macOS 27.2.1 / Xcode 27.2；已安装官方 `/Applications/Dew.app 0.0.277`、pi 1.10.0、dsh 0.3.0-rc.2
>
> 状态：**方案规划与决策记录；尚未修改业务代码、未提交；实施等你 review 后开始**。为验证可行性，做了只读调研、原型（`/tmp/dew-research/poc`）、本机构建验证（`build/`、`ThirdParty/` 为 git-ignored 产物）以及 pi/dsh 各一轮真实模型调用；stock Debug 构建成功、App 可运行、完整单元测试通过（见附录 A）。
> 详细技术证据见文末「附录 C」的研究笔记；每节的结论都能在代码或原型里找到依据。

---

## 0. 结论速览

**能做到。** 但需要先纠正一个前提：**官方安装的 Dew.app 里那套「内置 agent」（Ask Dew / Dew Agent）来自私有 `Private/` 代码树，不在这个公开仓库里**；公开仓库构建出来的 App 里，聊天面板只是一个只会回显的空壳，Agent hub 也只在私有 AI 存在时才会创建。因此「在内置聊天里换用 pi / dsh」不能在官方 App 上完成，只能在这个 fork 自构建的 App 里**新增一个「本地 agent 宿主」**。

好消息是，公开仓库已经具备大部分难做的骨架：

- 线程/会话模型、Agent hub 行与文件夹、归档/改名/删除、`dew://agent-thread/<id>` 路由、聊天 UI 基础组件；
- 完整的权限体系（按站点授权、Always/会话/一次、Agent access、密码管理器/扩展页保护）、agent 标记/接管/Stop、`ask-human` 提问、菜单栏 Agents 面板；
- 完整的工具层：Unix socket 控制协议、`dew` CLI、`dew mcp`（把 52 个公开命令自动变成 MCP 工具）、`dew connect` 安装 skill；
- 成熟的资源机制：后台页自动卸载/原地丢弃（patch 0009）、内存压力释放、内存预算、后台节流、历史索引按需等。

缺的是「真正让聊天跑起来」的那一层：**原生聊天渲染与状态、agent 运行时适配器、工具桥、进程内 agent 身份与授权映射、Agent hub 的本地线程入口**。本方案把这些补齐，并复用 pi / dsh 自己的配置、模型登录与工具生态。

**推荐方案（核心机制已用原型验证；真实 LLM 轮与 Dew 内联调待 P0）**

1. **Dew 作为宿主**，按聊天懒启动 pi / dsh 子进程；Dew 自己保存对话（不依赖 pi/dsh 的会话文件做回放）。
2. **两个运行时适配器 + 一套共享 JSONL 进程层**：
   - pi：`pi --mode rpc`（JSONL，一个聊天一个进程，空闲回收，可从 pi session 恢复）；
   - dsh：`dsh --profile acp`（ACP v1 JSON-RPC，一个进程承载多个聊天会话、按权限档位分进程）。
   - pi 没有 ACP 模式，所以「统一 ACP」不可行；两者都支持 MCP，这是最佳公共接口。
3. **工具桥用「Dew 进程内的每运行 MCP 服务」**：绑定 `127.0.0.1` 随机端口、256-bit 每运行 token、并校验回环连接的 peer PID 必须是该 agent 或其后代；工具调用在进程内走 `DewCommands.handle`，复用现有权限卡片、Stop、标记、接管、ask-human 与页面归属逻辑。pi 通过一个随包扩展调用 `pi.registerMcpServer` 接入；dsh 通过 ACP `session/new` 的 `mcpServers` 接入。
4. **in-app agent 身份**：`pi` / `dsh` 作为一等 agent 名称与独立授权键（`inapp:pi` / `inapp:dsh`），每次聊天一个 run（`run` = 聊天 UUID）。「本次会话」= 这个聊天；「始终允许」= 该 agent 的该站点；不复用 Dew Agent 的 `dewAgent` 键。
5. **原生聊天 UI**：按你的选择，**直接做 Agent hub 一体**（New chat、线程页、历史/恢复、页面归属、picker/设置）；右栏 Ask Dew 作为后续可选入口。复用现有 AppKit 组件，新增流式 Markdown、工具步骤、授权卡片等少量视图；不引入新的 WebView 渲染器。
6. **资源优化分两条线**：  
   - 先量再调：本机 64 GiB 上现有「低内存策略」几乎不生效（≤8 GiB 才启用），预算为 RAM/3≈21 GiB、`Unload after` 默认 12 小时、最近 10 个隐藏页不回收、收藏页永不自动卸载；
   - 按「设置/策略 → 应用层结构 → 渲染进程共享 → 引擎 patch」推进；另外，**fork 默认用 stock CEF，缺少 75 个 Dew 补丁**（含页丢弃、空闲泵、隐藏 GPU 等），这既影响资源也影响日常可用性。你已选择**先用 stock、引擎以后再说**：所以 P3 先做应用层和 Chromium 侧特性（预算/休眠/渲染进程共享/BFCache 等）；页丢弃等补丁收益后置。以后若要再降一档，有一条很有希望的捷径：用本机官方 App 里同版本（158.0.7）的已打补丁引擎做本地混合构建（版本/导出已核对，尚未启动验证；仅个人自用），否则需要本地源码构建引擎（~100 GB / 数小时）。

**关于可行性已经验证了什么**（原型 `/tmp/dew-research/poc`，用本地脚本化模型 + mock Dew MCP，**没有调用真实 LLM、没有花你的 token**；证据在 `poc/evidence/`，可 `./run-evidence.sh` 约 90 秒重跑）

- **每运行 HTTP MCP 桥**：回环 Streamable HTTP `/runs/<runId>/mcp` + 可选 Bearer token 是两端都认可的最干净接入方式。两端都会在启动时 eager 连接并 `tools/list`，工具变成 `mcp__dew__<tool>`；按 URL/header 能区分 run；pi 退出会发 `DELETE`，dsh 不发（应用要按 run 生命周期清理）；两端都会发 GET SSE 探测，`405` 可接受；**不要宣告未实现的 resources**（否则两端会多出 3 个资源工具）。
- **pi**：`pi --mode rpc -e pi-dew-extension.mjs`，扩展里 `pi.registerMcpServer("dew", {url, headers, exposure:"direct"})`。已用脚本化模型跑通**完整两轮**（批准 + 拒绝）、session 恢复（`--session-id` + 临时 session 目录，跨进程恢复 5 条消息）、`steer`/`follow_up`、`abort`、RSS 与干净退出。真实 `~/.pi/agent` 下工具数为 **49 个 / 36 个激活**（含我们的 3 个；你的扩展里已有重复的浏览器工具——所以要做「保留我的配置」vs「干净模式」选择）。MCP 就绪约 0.21 s；空闲 RSS **125 MB**（隔离）/ **163 MB**（真实配置）；无子进程；stdin EOF 约 0.01 s 退出。审批：pi 没有内置 MCP 审批；扩展 `tool_call` 钩子 + `ctx.ui.confirm()` 会变成 `extension_ui_request {method:"confirm"}`，Dew 回 `extension_ui_response {confirmed}`（注意 `tool_execution_start` 先于审批提示到达）。
- **dsh**：`dsh --profile acp`，`session/new {cwd, mcpServers:[{type:"http", name:"dew", url, headers:[{name,value}]}]}`。已跑通完整轮、审批升级（`session/request_permission`）、拒绝、danger 模式、同一进程并发两个会话、在途取消、`session/list`、`session/resume`（恢复历史 11→13→15 条消息；`session/load` 不支持；恢复要求同一 canonical cwd，活动会话拒绝恢复）、干净退出。初始化约 0.53 s，`session/new` 约 0.58 s，空闲 RSS **230 MB**，无子进程。**注意：dsh ACP 没有逐 token 流**，只在整段消息/思考提交时通知；每个会话同时一个 prompt，无 steer，无 `session/set_mode`，权限档位启动时粘滞。**dsh 的 stock MCP 工具不弹审批**（只有更宽沙箱的 bash/fs 升级才弹 `request_permission`）；而 pi 的 MCP 工具审批也需我们在扩展里加。因此「浏览器工具」的授权主要靠 Dew 现有的每站点卡片 + 我们可选的「每次工具前询问」。
- **配置复用（关键）**：两端都必须继承**登录 shell 环境**（否则 pi 只有 8 个模型/2 个 provider，而不是 38 个/5 个）。`dsh --profile acp` **不继承用户 web profile** 的 provider/权限/预设；把 `~/.dsh/profiles/web/cordis.patch.yml` 作为较早的 `--patch` 传入是有效的（provider 出现，模型可用），但**它会带入 `danger-full-access` 默认权限**——必须在最后追加 Dew 的 overlay，把权限与模型**显式钉死**（权限默认跟随你的 web 配置，当前即 `danger-full-access`；可在 Local agents 设置里降档），并用 `DSH_PERMISSION_MODE` 兜底，避免传 patch 的顺序或未来变更让权限漂移。`dsh` 启动脚本是 `#!/usr/bin/env node`，最小 PATH 下需用 `<绝对 node> …/@deepseek-ai/dsh/lib/bin.js` 或登录环境；pi 的启动脚本已固定 node 路径。
- **图片**：pi 的工具结果保留 `image/png` 块；dsh 在模型声明支持图片时会把图片重编码成 `image/webp`，否则换成文本占位。不要假设 MIME；默认 dsh 模型 `deepseek-v4-flash` 是 `image:false`，截图要选 vision 模型或在 acp profile 覆盖默认模型。
- **真实模型轮（已获你同意并跑通）**：  
  - pi：`tomcat-openai/ds/deepseek-flash`（登录环境；干净工具集）**5.85 s**，真实调用 `mcp__dew__dew_open`，`extension_ui_request confirm` 批准后执行，111 条流式事件、237 in / 94 out / 2432 cache read / 66 reasoning tokens、最终文本正常；provider 不回报 cost（$0 显示）。  
  - dsh：`kimi-coding/kimi-for-coding`（`session/set_config_option` 切模型 + effort low，在复制的 `~/.dsh` 上；`--patch` web provider 配置 + app overlay）**4.36 s**，真实调用 `mcp__dew__dew_open`，返回 `agent_message_chunk`/`agent_thought_chunk`/`tool_call`/`tool_call_update`/`usage_update`，上下文 8,323/1,048,576，最终文本正常；MCP 工具无审批（符合预期）。  
  - **发现**：你环境里的 `deepseek` 官方 provider key 当前返回 401（pi 和 dsh 都报），所以默认模型不能硬编码 `deepseek/...`；`tomcat-openai/ds/deepseek-flash` 与 `kimi-coding/kimi-for-coding` 可用。设置里必须能选 provider/model，认证错误要在聊天里可读地提示。两轮合计远低于 $0.1（provider 未回报精确 cost）。
- **工具桥/身份/权限**：方案已对齐公开代码的扩展点（桥接分析 + 进程内先例 AppleScript `runAsDew`）；「Dew 自己托管的 HTTP MCP + 真实工具调用」仍需在 P0 里以真实 Dew 进程联调。
- **尚未验证**：真实 Dew 进程内的 MCP 端点/回环 peer PID 校验、真实 dsh 审批审计行（本轮 MCP 工具未触发审批）、混合引擎启动（用户选择先用 stock，故后置）、真实图片/截图轮。

**工作量（粗估，假设 1 名熟悉 Swift/AppKit 的开发者 + AI 辅助，含测试；按你确认的「Agent hub 一体、完整使用 pi/dsh 配置、先用 stock 引擎」）**

- P0 验证与基线：约 **3–5 个工作日**（构建与真实两小轮已完成；余下真实 Dew 的 HTTP MCP 联调、运行时/桥接骨架、基线测量）。
- **Agent hub 一体**（线程/New chat/聊天页/流式与工具步骤/授权、pi+dsh 适配器与桥接、身份与聊天级授权、picker/设置、transcript/恢复、页面归属、E2E）：约 **15–25 个工作日**（若先做右栏 MVP 再扩 hub，约 5–8 + 7–12 天；hub 一体会把两者的接缝一次处理）。  
- 右栏 Ask Dew 入口（若也要）：约 3–5 个工作日；通知/菜单栏/ask-human 等打磨另计 3–5 天。
- 资源优化（stock 上可做的应用层/Chromium 特性）：**1–2 周**（含测量）；引擎（混合或源码 + 补丁调优）按你的选择后置，另计。
- 所以 hub 一体「可用」约 **3–5 周**，资源改善再 **1–2 周**；如果并行/用 AI 辅助可压缩，但测试与联调要留余量。

---

## 1. 目标与边界（已与你确认）

| 项目 | 已确认的选择 |
|---|---|
| 改哪个 Dew | **用这个仓库自己构建的 fork**（不是改官方闭源 App） |
| 交互形态 | **原生聊天面板**，选 pi / dsh 作为后端（不是嵌入终端 TUI） |
| 资源关注点 | **内存（多标签/多窗口）、CPU/发热/耗电、pi/dsh 子进程占用、启动速度与磁盘缓存**，四项都关注 |
| 复用 | 复用你现有的 `~/.pi`、`~/.dsh` 配置、模型与登录；不要求重新登录 |
| agent 工具权限 | 默认**完整使用你现有的 pi/dsh 配置与工具（少限制）**；浏览器工具仍按站点卡片授权；严格档位作为可选项保留（见 3.4/7） |
| 引擎 | **先用 stock CEF**，混合/源码引擎以后再说（见 4.7；stock 的限制已写明） |
| 首期入口 | **直接做 Agent hub 一体**；右栏 Ask Dew 作为之后可选入口 |
| dsh 进程 | **共享一个 dsh 进程，不按聊天多起**（会话级授权按聊天记）；pi 仍按官方方式每聊天一个 RPC 进程，空闲回收（若也要 pi 严格单进程，P2 可换 pi SDK 宿主，见 7.2） |
| 本地 agent 开关 | 设置里新增 **Local agents** 总开关（默认开）+ 每站点卡片；**不依赖**外面 `Let agents control Dew`（那是外部 agent 用的） |
| pi 配置模式 | 两个模式：默认保留你现有的 pi 配置；另有干净模式（`--no-extensions` + 内置 MCP + 我们的扩展） |
| 会话与生命周期 | 聊天存 Dew 自己的 profile（不混入 `~/.pi`/`~/.dsh` 日常会话）；项目目录默认不自动信任；退出/删除聊天立即杀进程，空闲 10 分钟回收，dsh 共享进程在所有聊天空闲后退出 |
| 真实模型验证 | 允许（已各跑一轮真实 pi/dsh，结果见附录 A） |
| 不做 | 修改官方 App 的闭源内置 agent；重写 pi/dsh 的 agent 能力；把 TUI 塞进面板作为主路径（可作为调试用备选） |

你本轮确认的决策、以及两个你问到的「是什么」的解释，见第 7 节。

---

## 2. 调研发现

### 2.1 公开仓库 vs 私有部分

- 公开仓库是完整浏览器，但没有 AI 功能、账单和服务器（`docs/public-repo.md`）。
- Dew 的自家构建会在根目录加 `Private/`，通过运行时按类名查找的「extras」对象接入（`AppExtras.object = NSClassFromString("DewAppPrivateExtras")`，`Sources/DewApp/App/AppExtras.swift:8-15`）。公开构建里这些对象为 `nil`，各调用点按「没有这个功能」处理。
- 因此公开构建里：
  - Agent hub 只有 `AppExtras.isPresent == true` 时才创建（`Sources/DewApp/App/AppServices.swift:509-510`）；
  - hub 的 New chat / Agents at work / 分组标题行由 `SidebarExtras.hubRow` 提供，公开构建为空（`Sources/DewApp/Sidebar/TabListRows.swift:140-143`）；
  - `dew://agent-thread/<id>` 页面由 `ShellExtras.agentPage` 绘制，公开构建什么也不画（`Sources/DewApp/Shell/PageCard.swift:1353-1388`）；
  - Ask Dew 只是回显面板（`Sources/DewApp/Shell/AskDewPanel.swift:11-15`，`Sources/DewApp/Shell/SideViews.swift:96-99`）；
  - 除 `.toggleAssistant` 外的 AI 动作在公开构建中为空操作（`Sources/DewApp/App/AppState+Backend.swift:66-72`）。
- **结论：在公开 fork 里要「在 Dew 内部用 pi/dsh」，就是新增一层公开的本地 agent 功能。** 不需要、也不应该冒充 `DewAppPrivateExtras`（与私有树合并或未来升级时会冲突）。

### 2.2 已有能力与缺口

| 层 | 公开仓库已有 | 缺口（fork 需补） |
|---|---|---|
| 线程/会话数据 | `AgentThread`（kind/agentName/surface/tabID/folderID/transcript/sessionID/state…）、`AgentThreadEvent`、`AgentAttachment`、DB 迁移、归档/重命名/删除、页签与文件夹归属（`AgentThread.swift`、`BrowserActions+AgentThreads.swift`、`AgentHubRows.swift`、`AgentHubChatMenu.swift`） | 本地 agent 的线程类型（建议新增 `.local`）、本地聊天 transcript 结构、本地线程的列表/未读/中断恢复规则 |
| Hub UI | 线程行（普通 `TabRow`）、线程菜单、标题/图标规则、新增页面/粘贴链接等公共动作 | `SidebarExtras` 的 hub 行（New chat、Agents at work、header）、线程图标/标记、`newHubChat`；线程页 `DewPageView` |
| 权限与安全 | 按站点授权卡片（一次/本会话/始终）、Agent access 设置、`AgentGrants`、特殊站点保护、提示/接管/Stop、`ask-human`、菜单栏 Agents 面板 | 给进程内本地 agent 用的身份（`inapp:pi/dsh`）、聊天级「本会话」授权、把 Stop 接到 pi `abort` / dsh `session/cancel`、文案与等待时限 |
| 工具层 | Unix socket 控制协议、`dew` CLI（~52 个公开命令）、`dew mcp`（stdio MCP，工具由命令自动生成）、`dew connect` skill、`DewMCPServer`（`Sources/DewShared/DewMCP.swift`） | 进程内/回环 HTTP 的每次运行 MCP 端点、token/peer 校验、页面进线程归属、`ask-human` 路由 |
| 内置聊天 | 设计原子：`DewAgentPersonBubble`、`ChatFieldBox`、`ComposerSendButton`、`DewAgentChip`、`AgentInsetCardWell`、`SelectableText`、`AgentDialog` 的卡片部件、`DewMenuList` 等 | 流式助手视图（Markdown/代码块）、工具步骤行、授权/提问行、推理折叠行、附件条、错误/重试、列表滚动与跳转、聊天控制器与持久化 |
| 外部 agent | `DewConnect` 支持 Claude Code、Codex、Cursor、Gemini CLI、OpenCode、Devin、VS Code、Claude Desktop；`dew connect` 安装 `dew` 与 skill/MCP 条目 | pi / dsh 不在其中；且这条路径要求 agent 在终端里运行、通过 `dew` CLI/skill 驱动浏览器——正是你不想要的「外部方式」 |
| 运行时 | 没有 agent 子进程；有 `DevServerProcess`/`LoginEnvironment` 等可复用的进程/环境模式 | pi RPC 与 dsh ACP 适配器、共享 JSONL 进程层、生命周期/空闲回收/崩溃处理 |

### 2.3 为什么现有的「外部 agent」不满足你

- `dew connect` 的 agent 列表是写死的（`Sources/DewCore/Control/DewConnect.swift:13-56`），没有 pi / dsh；它只负责安装 skill/MCP 配置并给外部终端用。
- 即使把 pi / dsh 加进去，形态仍然是：你在终端里运行 pi/dsh，它们通过 `dew` 工具操作 Dew；Dew 里没有「选 pi 聊天」的原生入口，也没有把 pi/dsh 的对话、工具步骤、授权、会话历史纳入 Dew 的 Agent hub。
- 你明确要的是**直接在里面用**，所以主路径必须是 in-app 原生聊天 + 让 pi/dsh 由 Dew 托管运行。外部方式可以保留（不冲突），作为兼容/过渡。

### 2.4 你的本机环境（调研时）

- `/Applications/Dew.app`：0.0.277（官方，带私有 AI 能力与已打 75 个补丁的 CEF 158.0.7 引擎）。
- 仓库：公开 HEAD `46c51ef0f`，工作树干净；`Config/public-engine` 为空，因此 `make` 默认下载 **stock CEF 158.0.7**（无 Dew 补丁、无 H.264/AAC）。
- pi 1.10.0（Homebrew，`/opt/homebrew/bin/pi`，包内自带完整 docs/examples）；dsh 0.3.0-rc.2（bun 全局，`~/.bun/bin/dsh`）；你有 `~/.pi`、`~/.dsh`（含 `acp` / `headless` / `web` profile）、`~/pi-work/pi-external-agent`（已经实现了 pi RPC 与 dsh ACP 的对话驱动，是重要参考）。
- 仓库尚未 bootstrap 过 CEF（无 `ThirdParty/`、`build/`）；Xcode 27.2 已装，xcodegen、ninja 缺失（`make` 不会自动补 ninja，见 2.5）。

### 2.5 构建验证（本机实测）

- **stock Debug 构建成功**：`make` 退出码 0，墙钟 **14m04s**（其中约 11 分钟是首次 SPM 依赖解析：GitHub clone + 二进制下载 Sparkle/SQLCipher/ConvexMobileCoreRS，本机网络很慢；实际编译+嵌入+签名约 2.5 分钟；wrapper 216 个对象约 30 秒）。产物 `build/DerivedData/Build/Products/Debug/Dew.app`（666 MB，bundle id `com.dewbrowser.macos.dev`，ad-hoc 签名），`build/DerivedData` 3.5 GB，`ThirdParty` 1.9 GB。首次构建后增量构建会快很多。
- **App 可运行**：用 `scripts/dev-app.sh --name buildverify` 以独立 profile + mock 后端启动，`CefInitialize ok in 112.2 ms`，1 个窗口、已登录，打开本地 fixture 页、用自带 `dew` CLI 读文本、截图渲染正常；之后已停止。日志/截图在 `build/dev-app/buildverify/`（git-ignored）。
- **stock 引擎缺补丁（实测日志）**：`Chromium patches in the CEF framework: none (stock CEF: a second Chrome-created tab can crash)`、`engine: patch exports none`、`page discard: no patch 0009 exports; hidden pages are freed by closing their browser`、无 0016 扩展租约/0027 主帧满帧/0041/0036/0083/0022 等；`0027` 缺省、`native form signal: no export`。页面仍能正常显示；stock 上只有纯 Chromium 侧的低内存特性可用。
- **环境坑**：
  - `make` 首次失败于 CEF 下载：`scripts/bootstrap-cef.sh` 单连接 curl 实测 ~68 KB/s，4 分钟后 `curl: (18) partial file`（317 MB 只下 10 MB）。用 `aria2c -x16 -s16` 预下载到 `ThirdParty/downloads/`（~5–8 MiB/s，35 秒，校验/CRC 通过）后重跑成功；建议在脚本/文档里加 aria2c/断点重试。
  - `make lint` 需要 **Python 3.12+**（`scripts/lint.py:1516` 用了 3.12 的 f-string 语法）；系统 `/usr/bin/python3` 为 3.9.6，会 SyntaxError；用 `/opt/homebrew/bin/python3.12` 时通过（1648 文件，0 findings）。
  - `ninja` 缺失：`scripts/bootstrap-cef.sh` 只在 `cmake` 不存在时才 `brew install cmake ninja`；本机已有 cmake，所以不会补 ninja，需手动 `brew install ninja`。
  - 首次 SPM 解析（11 分钟）依赖 GitHub 网络；若卡住可预拉/重试。
- **混合引擎（已准备，按你的选择后置）**：官方 App 的 CEF framework 与仓库要求的引擎版本完全一致（`158.0.7+g8900448+chromium-158.0.8127.108`），带 75 个补丁、106 个公开代码引用的导出符号齐全。已准备 `ThirdParty/cef/hybrid/cef_binary_..._hybrid`（stock dist 的 APFS clone，替换为压平的官方 framework；未触碰 `/Applications`），但本轮**未切换/未启动验证**；方法留在 `/tmp/dew-research/make-hybrid.sh` 与 `build.md`。以后若要做，见 4.7。
- **`make test`（完整单元测试）通过**：exit 0，墙钟约 8 分钟（lint 19.6s、`check-configs` 通过、`xcodebuild test` 约 451s；在 Debug 构建 + Python 3.12 下）；`docs/plans/` 加入后 lint 仍为 0 findings。E2E（`scripts/run-e2e.sh`）本轮未跑。

---

## 3. 推荐方案

### 3.1 总览

```
┌──────────────────────────── Dew.app（fork，自构建）────────────────────────────┐
│  AppKit 原生 UI                                                                │
│   ├─ 右栏聊天（Ask Dew 位置；LocalAgentChatPanel）                              │
│   ├─ Agent hub（首期）：线程页 / New chat / 本地线程行                           │
│   └─ Settings › Local agents / 现有 Agent access 与站点授权卡片                 │
│              │ 聊天状态、流式渲染、工具步骤、授权、错误                          │
│              ▼                                                                 │
│  LocalAgentController（每个聊天一个 run；transcript；审批/取消）                │
│              │                                                                 │
│              ▼                                                                 │
│  LocalAgentHost（懒启动、空闲回收、并发上限、进程清理、计入内存预算）            │
│     ├─ PiRpcRuntime  ── JSONL over stdio ──►  pi --mode rpc   （每聊天一进程）  │
│     └─ DshAcpRuntime ── JSON-RPC/ACP stdio ─►  dsh --profile acp（共享进程，多会话）│
│              │                                         ▲                        │
│              │ 工具调用（HTTP MCP）/ 审批/取消         │ 事件流                 │
│              ▼                                         │                        │
│  InApp MCP Bridge（每运行：127.0.0.1 随机端口 + token + peer PID 校验）         │
│     └─ 复用 DewMCPServer（工具定义/参数/结果/取消/图片缩放）                    │
│              │ DewCommands.handle(..., caller: in-app run)                     │
│              ▼                                                                 │
│  BrowserActions / AgentPermissions / AgentGrants / AgentPresence / Agent hub   │
│  （站点卡片、标记、Stop、接管、ask-human、线程文件夹、页面路由）                 │
└────────────────────────────────────────────────────────────────────────────────┘
```

一次工具调用的路径：

1. 用户在聊天里发话 → `LocalAgentController` 把 prompt 交给 run（pi RPC `prompt` / dsh ACP `session/prompt`）。
2. agent 通过其 MCP 客户端连到 Dew 的每运行 MCP 端点（HTTP，Bearer token）。
3. 端点校验 token + 回环 peer PID 是该 run 的进程或后代 → 以该 run 的身份调用 `DewCommands.handle`。
4. 命令层照常走每站点权限卡片（显示 `pi` / `dsh`、聊天标题）、标记/接管、Stop；需要时 `ask-human` 会进入聊天/页面提示。
5. 工具结果（文本/截图文件/页面状态）经 MCP 返回给 agent；同时 run 的事件流把「工具步骤」画进聊天。
6. agent 的文本/思考/工具/授权事件归一化后推给 UI；结束/空闲/退出时清理进程，必要时保留可恢复的会话句柄。

### 3.2 运行时适配器（pi / dsh）

**公共部分（新代码）**：`JSONLineProcess`（进程组、stdin/stdout pipe、按字节 LF 拆行、stderr 环形缓冲、请求-响应 id 关联、超时、SIGTERM→SIGKILL、退出清理）、`LoginEnvironment` 登录 shell 环境（**必须**，否则 pi 只能看到 7 个模型而不是 38 个）、可执行文件解析（设置覆盖 → 登录 PATH → `/opt/homebrew/bin`、`~/.bun/bin`、`~/.local/bin` 等；找不到时给出安装/登录指引）、事件归一化模型、会话句柄（`runtime`, `cwd`, pi session file / dsh session ID, model, effort, 权限档位）。

#### pi（`PiRpcRuntime`）

| 项 | 方案与已验证事实 |
|---|---|
| 启动 | `pi --mode rpc`；JSONL（**只按 LF 拆**），命令与事件同一流，`response` 按 `id` 关联。一个聊天一个进程，首条消息前不启动，空闲约 10 分钟回收，并发上限 2–3 个（LRU 淘汰）。 |
| 命令 | `prompt`（`streamingBehavior: steer/followUp`）、`steer`、`follow_up`、`abort`、`clear_queue`、`get_state`、`get_messages`、`set_model`、`get_available_models`、`set_thinking_level`、`switch_session`、`get_commands`、`new_session`、`get_session_stats` 等。 |
| 事件 | `agent_start`/`turn_start`/`message_start`；`message_update`（`assistantMessageEvent`: `text_delta`、`thinking_delta`、`toolcall_*`，**逐 token**）；`message_end`；`tool_execution_start/update/end`；`turn_end`；`agent_end`、`agent_settled`（settle 信号；旧版回退 `agent_end` + 1 s）。 |
| 工具/MCP | 用随包的小扩展（`-e dew-pi-bridge.mjs`）在启动时 `pi.registerMcpServer("dew", {url, headers, exposure:"direct"})`。默认（不传 `--no-extensions`）内置 MCP 扩展会自动加载；干净模式传 `--no-extensions` 时必须补 `-e builtin:mcp`。已用 HTTP MCP 验证 `mcp__dew__dew_open` 出现在工具列表并被调用。**不覆盖**你的 `~/.pi/agent`。 |
| 审批 | pi 没有沙箱/核心工具审批；`--tools` 白名单是唯一内置限制。桥接扩展可加 `pi.on("tool_call", …)` + `ctx.ui.confirm/select`；在 RPC 模式表现为 `extension_ui_request`，Dew 回 `extension_ui_response`。已实测批准/拒绝往返；注意 `tool_execution_start` 先到、审批提示后到。pi 没有内置 MCP 工具审批，所以「每次浏览器工具前确认」要在扩展里加（可选）。 |
| 模型/配置 | 必须继承登录 shell 环境（模型 8/2 provider → 38/5 provider）；`PI_SKIP_VERSION_CHECK=1`；不改 `~/.pi`。真实配置下工具 **49 个 / 36 个激活**，其中包含你现有扩展提供的重复浏览器工具——所以设置里提供「保留我的 pi 配置」与「干净模式」（`--no-extensions` + `-e builtin:mcp`）两种；前者体验一致但提示词/token 更大。 |
| 会话/恢复 | `--session-dir <Dew>/AgentSessions/pi`（或共享你默认的 `~/.pi/agent/sessions`，见第 7 节）；`--session <file>` / `--session-id` 恢复。原型已验证跨进程恢复 5 条消息。Dew 自己的 transcript 负责历史显示。 |
| 资源 | 隔离配置 ~125 MB RSS，MCP 就绪 0.21 s；真实配置 ~163 MB（另有较小样本 114–148 MB）；一个进程，无子进程；stdin EOF ~0.01 s 退出。 |

#### dsh（`DshAcpRuntime`）

| 项 | 方案与已验证事实 |
|---|---|
| 启动 | `dsh --profile acp`，ACP v1（JSON-RPC over stdio）。**一个共享进程按权限档位**承载多个聊天会话；首条消息前不启动，空闲退出。 |
| 协议 | `initialize` → `session/new {cwd, mcpServers}`（返回 sessionId + configOptions：model / reasoning_effort）→ `session/set_config_option` → `session/prompt`；`session/cancel`、`session/list`、`session/resume`、`session/close`。每个会话同时只能一个 prompt。已验证同一进程并发两个会话（new 0.53/0.56 s，mock 对话 ~2.06 s）。 |
| 事件 | `session/update`：`agent_message_chunk`、`agent_thought_chunk`、`tool_call`、`tool_call_update`、`usage_update`、`config_option_update` 等。**没有逐 token 流**：只发送已提交的文本/思考块；原生 UI 表现为「状态/工具先出现，文字成段出现」。若要逐字流，需要后续写一个 dsh Cordis 扩展走自定义通道（P3 可选）。 |
| 权限 | 权限档位是**启动时环境变量** `DSH_PERMISSION_MODE`（readonly / workspace-write / danger-full-access），会话内粘滞；没有 `session/set_mode`，不能中途切档。`session/request_permission` 只给 `allow-once` / `reject-once`（按 `toolCallId` 关联）；**stock MCP 工具不弹审批**，只有更宽沙箱的 bash/fs 升级会弹。**安全重点**：`--profile acp` 不继承用户 web profile；若要复用其 provider/模型，需要把 `~/.dsh/profiles/web/cordis.patch.yml` 作为较早的 `--patch` 传入——该 patch 的默认权限是 `danger-full-access`，会把 ACP 初始档位带成 dangerous。**必须在最后追加 Dew 的 overlay 显式钉死权限与模型（默认权限跟随你的 web 配置，当前 danger-full-access；可降档），并用 `DSH_PERMISSION_MODE` 兜底。** |
| 工具/MCP | ACP `session/new` / `session/resume` 原生接受 `mcpServers`（stdio 或 HTTP）；HTTP 配置形如 `{type:"http", name:"dew", url, headers:[{name,value}]}`，已验证 `tools/list`。stdio 需绝对 command，且 dsh 会先做一次 discovery 探测再连接（等于起两次）。默认 eager 加载全部 MCP 工具；Dew 工具目录较大，后续可考虑 `on-demand` 加载（dsh-mcp-client 的 `toolLoading`）。dsh 关闭时**不发 MCP `DELETE`**，应用要按 run 生命周期清理；会发 GET SSE 探测（`405` 可接受）；不要宣告未实现的 resources。 |
| 会话/恢复 | `session/resume` 恢复上下文/模型/权限/历史消息（原型 11→13→15 条），但 **ACP 不重放历史事件**；历史只能由 Dew 自己的 transcript 渲染。`session/load` 不支持；恢复要求同一 canonical cwd，活动会话拒绝恢复。会话文件在 `$DSH_HOME/sessions/--<cwd>--/<id>/session.v4.jsonl.zstd`。 |
| 图片 | 默认 `deepseek-v4-flash` 的 `image:false`；模型声明支持图片时 dsh 会重编码成 `image/webp` 再交给模型，否则换成文本占位。截图要作为图像给 dsh 看，需要选 image-capable 模型或在 acp profile 覆盖默认模型。**截图能力要作为能力探测/设置项处理**（不支持时退化为文本/元素列表，或提示换模型）。 |
| 资源 | 单 Node 进程 ~230 MB RSS；initialize ~0.53 s，session/new ~0.58 s；空闲无子进程；stdin EOF 干净退出；清理 in-flight 约 2.6 s 内结束。**额外会话的内存增量未测**（P0 补测 2–3 会话）。 |

> 为什么不用「统一 ACP」：pi 没有 ACP 模式（只有 text/json/rpc + Node/Bun SDK）；给 pi 套 ACP 需要额外的 Node shim 进程。为什么不用 SDK sidecar：可以少几个 pi 进程（P3 可选优化），但 v1 不引入额外运行时。为什么不嵌 TUI：解析全屏终端既脆弱又无法结构化展示工具/审批/权限。

### 3.3 工具桥：每次运行的进程内 MCP 服务

三个选项对比（结论：选 A）：

| 方案 | 做法 | 优点 | 缺点 |
|---|---|---|---|
| **A. 推荐：in-app HTTP MCP** | Dew 进程内监听 `127.0.0.1` 随机端口，每 run 一个 URL + 256-bit token；复用 `DewMCPServer` 生成工具/解析参数/取消/截图缩放；调用经 `DewCommands.handle` 以明确 caller 身份进程内执行 | 不需要外部「Let agents control Dew」开关；无额外 helper 进程；身份确定、可做聊天级 grant、可路由线程页面；低延迟；token/peer 双重校验 | 需要实现回环 HTTP 传输与 peer PID 校验（以及 MCP streamable-http 兼容细节）；工具执行要适配进程内调用 |
| B. 每 run stdio helper / `dew mcp` | agent 的 MCP 配置里启动 `dew mcp`（可加 token/run 环境变量） | 复用现成 stdio MCP 与全部命令；改动小 | 每 agent 多一个 `dew` 子进程；需要 token/身份注入与映射；仍受外部 socket 身份/开关逻辑影响；线程归属需另加 |
| C. 仅 skill + `dew` CLI | 像外部 agent 一样给 skill，让 agent 用 bash 调 `dew` | 最少桥接代码；兼容外部方式 | 依赖 agent 的 bash 工具；工具调用不是结构化 MCP 步骤；身份/线程/授权体验弱；不满足「直接在里面」的体验 |

**A 的关键设计**（详细见 `bridge.md`）：

- 复用 `DewMCPServer`（`Sources/DewShared/DewMCP.swift`）：`handle(message)` 与 `Backend(catalog, run)` 已与传输解耦；`run` 在进程内改为调用 `DewCommands.handle(request, caller:)`（公开先例：AppleScript `runAsDew`，`Sources/DewApp/Scripting/DewScripting.swift:121-180`），不走 socket。
- 鉴权：token 只在该 run 的进程环境/配置中出现，不写日志；HTTP 仅绑定 loopback，`acceptLocalOnly`；每个连接用回环四元组找到 peer PID，要求 peer 等于 run 子进程或其后代；token 或 peer 任一不符即拒绝；run 结束立即失效。**身份永远来自「run 注册表」，不信客户端自报的 session/argv/env/body**。
- 工具集：来自当前 app 的 catalog（公开约 52 个命令自动成为工具），并可按需要加 in-app 专属工具或行为：
  - `open`/页面操作：当 caller 是某聊天的 run 且聊天在 hub 中时，把打开的页面放进该线程的文件夹（`BrowserActions.openInAgentThread` / `placeInAgentThread` / `inheritAgentThread` 已有公开实现）；右栏聊天则放在当前 workspace（待定，见 7）。
  - `ask-human`：沿用现有页面问题/ask-human 链路；把 `AgentAsk` 的 `threadID`/展示路由到聊天（见 3.4）。
  - 截图/附件：`DewMCPServer` 已有图片缩放（`imageMaxSide = 1568`）与文件输出；聊天 transcript 里只存路径/小预览，不内嵌大 base64。
  - 取消/超时：沿用 `DewMCP` 的取消句柄与命令层取消；Stop 时同时取消在途工具。
- **两端实测行为（POC）**：两端都会在启动后立即连接并 `tools/list`（pi 约 0.21 s 就绪），工具名为 `mcp__dew__<tool>`；pi 退出时发 MCP `DELETE`，dsh **不发**，所以应用必须在 run 结束时主动清理该端点；两端都会发 `GET` SSE 探测，返回 `405` 可接受；**不要宣告未实现的 resources/prompts**（否则两端会多出资源工具）；dsh 的 HTTP MCP 声明格式为 `{type:"http", name:"dew", url, headers:[{name,value}]}`，stdio 则要求绝对 command 且会先做一次 discovery 探测（会起两次）。
- 复用 `dew mcp`（公开 stdio 桥）是现成的：`DewMCPServer` + `DewCLI/MCP.swift` 可直接用；但它按 socket 做外部开关与进程祖先身份，**没有每 run / 线程身份**，会落入「outside agent」语义。所以它只作为退路（方案 B），不是主路径。
- 如果 HTTP MCP 与真实 Dew 端出现兼容问题（POC 已用 mock 服务验证两端，真实 Dew 端待联调）：退路是 per-run stdio helper 或 `dew mcp` + run 注册表，身份/线程逻辑不变。

### 3.4 身份、权限与「这次会话」的语义

新增纯数据模型（放 `DewCore`，可单测）：

```swift
struct InAppAgentRun: Sendable {
  var runID: UUID          // = 聊天/线程 ID；一个聊天一个 run
  var chatID: UUID
  var title: String
  var agent: InAppAgentKind   // .pi / .dsh
  var grantKey: String        // "inapp:pi" / "inapp:dsh"
  var token: String           // 256-bit；不落盘/不写日志
  var pid: pid_t?; var started: TimeInterval?
  var placement: Placement    // 当前 workspace / hub 线程文件夹
  var session: SessionHandle  // pi session file / dsh session id, cwd, model, effort, tier
}
```

- **身份**：`AgentIdentity.name = "pi" / "dsh"`，`kind = .agent`，`key = inapp:pi / inapp:dsh`，`session` = 该 run 的进程（或聊天级 run），`sessionKind = .own`，`run = 聊天 UUID`，`runTitle = 聊天标题`，`signer = nil`，并加一个 `isInApp` 标记。**不要复用 `dewAgent` 键**（会共享 Dew Agent 的授权、紫色样式和 Settings 行）。`KnownAgent` 增加 pi/dsh 条目（图标/名称/授权键稳定性），或至少让 `asker` 正确显示它们。
- **权限与授权**：
  - 每站点卡片沿用现有 `AgentDialog`：`pi wants to control example.com`，答案 Once / 本次会话 / Always（Every site 视设置）。`Always` 存在 `agent-grants.json`，对 pi/dsh 分别生效；`This session` = **这个聊天**；`Once` = 下一次调用。
  - dsh 采用**共享一个 ACP 进程**（你已确认，不按聊天多起）：进程 pid 不能代表聊天，所以 session/once 授权必须加 **run（聊天）维度**（或按聊天记录授权作用域）；pi 每聊天一进程，天然匹配。
  - 特殊站点（密码管理器、可访问其他站点的扩展页）沿用现有保护；`DewAgentPolicy` 的「需要 Full access 的命令（改设置、回答提示、证书警告、cookies 等）」同样适用于 in-app agent；person-only 操作被拒绝。
  - **agent 自己的工具/文件权限（按你的选择）**：默认**完整使用你现有的 pi/dsh 配置与工具（少限制）**——pi 的扩展/技能/内置工具按你的 pi 配置；dsh 的 profile/工具/权限档按你的配置（你 web profile 当前默认 `danger-full-access`，所以默认跟随它；可在 Local agents 设置里降到 workspace-write/readonly）。浏览器工具仍由 Dew 的每站点卡片把关。工作目录可配置（建议默认专用文件夹，但你可以选项目目录或任意目录）。注意：pi 没有 OS 沙箱，dsh 默认满权限，少限制意味着被页面内容诱导时风险更高；Stop/接管/站点卡片/工具步骤展示仍然生效。
  - **开关（按你的疑问重新说明，默认已定）**：Dew 原本有一个 `Let agents control Dew` 开关（在 Settings › Advanced 的 Outside agents 组），那是给**外部 agent**（终端里的 Claude Code/pi 等通过 `dew` 命令操作浏览器）用的，默认关闭。本地 agent 不让你去开它：在 Settings › Advanced 新增 **Local agents** 区，带一个**默认开启**的总开关；本地 agent 的浏览器工具由这个总开关 + 现有每站点授权卡片把关。外部 agent 的旧开关保持原样。这样你新建 pi/dsh 聊天时，第一次操作某站点只需处理授权卡片，不用找别的设置。
- **Presence / Stop / 接管 / 提问**：
  - 工具调用通过公开的 `markedRun` 路径，自动获得：页面标记（名称 `pi · 聊天标题`）、菜单栏 Agents 面板行、按 run 的 Stop、用户接管页面时 agent 等待/让出。
  - 注册 `AgentPresence.stopObservers`：Stop 时 pi 发 `abort`、dsh 发 `session/cancel`（不杀共享进程）；同时结束在途工具、撤回问题、退出接管。
  - `ask-human`：页面上的提示/问题走现有链路；聊天里的提问卡片通过 `AgentAsk` 的 thread 路由（需把新 run 的 thread 映射接进 `AgentAsk.threadID`/展示闭包）。
  - 线程生命周期：接入 `onAgentThreadsStopping`、`agentThreadIsLive`、`onAgentThreadsLeft` 与 `AppCoreExtras` 的退出清理；launch/quit 时停进程、刷新 transcript。
- **页面归属**：`DewCommands.threadPages` / `sessionWorkspace` 决定 `open`/导航的落点（公开代码已有 `threadPages` 与 `openInAgentThread`/`placeInAgentThread`）；in-app run 可在命令执行时注入线程上下文，让页面进聊天文件夹。需要补一个提供者钩子（目前部分上下文由私有侧提供）。首期做 Agent hub，所以 `open`/导航的页面进聊天文件夹；以后做右栏 Ask Dew 时再决定落在当前 workspace 还是也进线程（可复用同一上下文）。
- **安全/隐私**：loopback + token + peer PID；不信任客户端声明；token 不进日志/transcript；agent 退出/聊天删除即失效；incognito/私有 workspace 沿用现有隐私规则（待 P0 验证：in-app agent 不应读到私有 workspace 页面）；截图/附件按现有临时文件策略并清理；prompt injection 仍由站点卡片、Full access 策略、工具参数展示与 Stop 兜底。

### 3.5 聊天 UI、线程与持久化

**落地顺序建议**：

- **首期（Agent hub 一体，按你的选择）**：新增 `AgentThread.Kind.local`（raw `"local"`），agentName `pi`/`dsh`，surface `.hub`（以及可选 `.panel`），sessionID 存运行时恢复句柄；New chat 创建线程、聊天页是 `DewPageView`，右栏 Ask Dew 之后可选。需要更新：
  - `AgentThread.isEmpty` / `isUnstartedHubChat`（`AgentThread.swift:193,203`）；
  - `AgentPanelMemory.isListed`（`AgentPanelMemory.swift:104`）、图标/标题（`AgentThreadIconLook.swift:17-23`、`AgentThreadTitle`）；
  - `settleInterruptedAgentThreads`（本地线程总是 settle，`BrowserLibrary+AgentThreads.swift:145`）、`agentThreadSyncs`（本地线程不同步，`BrowserLibrary+AgentThreadSync.swift:26-31`）；
  - hub 行：`SidebarExtras.hubRow`/`isHubRow`/`newHubChat`/`threadIcon`/`threadMark`，或直接改公开渲染路径；线程页 `ShellExtras.agentPage`/`agentPageRoute`/`agentChat` 或等价的公开渲染。
  - 另外：删除聊天要清 transcript/附件/进程——公开 `deleteAgentThread` 目前只调私有 `removeChatFiles`（`BrowserActions+AgentThreads.swift:366`），需要挂本地清理；退出时 flush/stop 进程；线程菜单加 Stop；隐藏 agent 页的探针（`HiddenFromAgentsProbe`）与 `DewPageView` 一并处理。
  - 旧版本 Dew 把未知 kind 读作 `.outside`（`SessionStore.swift:542-545`），无需迁移；私有树不要读这些线程。
  - **`AppExtras.isPresent` 与 hub 创建**：公开构建本来不会 `ensureAgents()`（`AppServices.swift:509-510`）；hub 一体必须让 Agent hub 在本地 agent 启用时存在，同时避免触发 onboarding 的 `aiOn`/Hindsight/AI 文案。建议拆成 `privateAI` / `localAgents` 两个存在标志（`AppServices`、`OnboardingSystem`、Settings 入口相应调整），或直接改公开的 hub 创建条件/渲染路径。**不要**实现 `DewCorePrivateExtras`/`DewExtras.core`，也不要用私有类名冒充。  
  - 若走 hook 路线（`SidebarExtras`/`ShellExtras`），注意这些协议在公开代码里**没有默认实现**，要一次实现全部成员；`AppExtras.object` 非 nil 还会影响其它按 `isPresent` 判断的地方。若直接改公开渲染路径（hub 行/线程页/New chat 由公开代码画），需要改的调用点更多但语义更干净；二者选一，P0 先做决定。  
- **之后可选（右栏 Ask Dew）**：在 `SideViews.swift:96-99` 的 `.assistant` 回退处挂载同一个 `LocalAgentChatPanel`（或实现 `ShellExtras.askDewPanel`），复用 `.toggleAssistant` → `toggleAskDewPanel()`、`SideHome` 的 Ask Dew 行、`RightPanelState`（`AppState+Backend.swift:66-85`、`SideHome.swift:255-259`）。这条路径不需要 `AppExtras.isPresent == true`，但 hub 一体已经需要处理该标志，届时可统一。

**Transcript（建议 schema，versioned JSON，存 `AgentThread.transcript`）**

```json
{
  "format": "dew.localChat", "version": 1,
  "meta": { "agent": "pi", "model": "…", "thinking": "medium", "cwd": "…",
            "fileAccess": "agent-default", "sessionId": "…", "createdAt": "…" },
  "turns": [
    { "question": { "text": "…", "attachments": [], "page": {"url": "…", "title": "…"} },
      "answer": {
        "status": "done",
        "blocks": [
          { "kind": "reasoning", "text": "…" },
          { "kind": "text", "text": "…" },
          { "kind": "tool", "toolCallId": "…", "name": "dew_open", "input": {…},
            "status": "done", "resultPreview": "…", "isError": false, "durationMs": 123 },
          { "kind": "approval", "requestId": "…", "title": "…", "decision": "allow-once" },
          { "kind": "ask", "requestId": "…", "question": "…", "answer": "…" },
          { "kind": "error", "message": "…", "retryable": true }
        ],
        "usage": { "input": 0, "output": 0 }, "error": null
      } }
  ],
  "trimmed": { "turns": 0, "toolResults": 0 }
}
```

- 流式文本是 UI 临时状态；在 `message_end`/块提交或 settle 时写入正式块。工具调用按 `toolCallId` 合并（pi 的 `tool_execution_*`、dsh 的 `tool_call`/`tool_call_update`），审批挂到对应工具步骤。
- 体积上限建议：transcript ≤ 4 MB；单个工具结果预览 ≤ 8 KB（完整结果落临时文件，按需读）；推理 ≤ 32 KB；超限时优先裁剪旧工具正文与旧轮次，保留文本对话；加载到未知版本/损坏时只读提示 + 备份原串，不崩不覆盖。
- 持久化：流式期间节流（约 1.5–2 s），settle/Stop/退出时立即刷；沿用 `SessionStore` 的防抖批量写。
- 不把 `AgentThreadEvent` 当 canonical：它是 4 KB 截断、面向外部 agent 的同步/通知事件，不适合完整聊天；本地线程不写它。未读/状态/归档/重命名可复用 `AgentThread.state`、`lastMessageAt`、`readAt`。
- 恢复：会话元数据（pi session file / dsh session ID、cwd、model、effort、文件权限）随线程保存；重启后先渲染 Dew transcript，再按需恢复运行时（dsh `session/resume` 不重放历史；pi `--session` 恢复）。恢复失败时保留历史并允许「继续」（接着旧上下文）或「新会话」。

**UI 复用与新增**

- 复用：`DewAgentPersonBubble`（用户气泡 + 附件/复制/编辑）、`ChatFieldBox`/`DewAgentFieldTextView`/`ComposerSendButton`（输入、Send/Stop、附件、chips）、`SelectableText`、`AgentDialogCard(inline: true)` + `PromptCard.Button`（授权与提问：Allow once / Allow for this chat / Always allow）、`DewAgentChip`/`DewAgentFileLook`、`AgentInsetCardWell`、`DewMenuList`/`AgentDialogDropdown`（agent/model/thinking 菜单）、`SidePanelHeader`、`EmbossedCard(liveGlass:)`（跳到最新）、`AgentThreadTitle`/`TitlePill`/favicon。
- 新增（建议放 `Sources/DewApp/Agents/Local/`）：`LocalAgentChatView`（共享内容）、`LocalAgentChatPage`（`DewPageView`，首期 Agent hub 聊天页）、`LocalChatList`（懒加载行、吸底/跳到最新、滚动锚点）、`LocalAssistantRow` + 轻量 Markdown/代码块渲染、`LocalReasoningRow`（折叠）、`LocalToolStepRow`（可展开参数/结果/截图/Open page）、`LocalApprovalRow`、`LocalAskRow`、`LocalErrorRow`/通知 + Retry、`LocalImageStrip`、`LocalAgentComposer`（附件、agent chip、Stop）、`LocalAgentPicker`、`LocalAgentSettingsView`、`LocalAgentChatPanel`（右栏入口，之后可选）。
- 交互：Return 发送、Shift+Return 换行、Esc 取消/关闭；发送后滚动跟随，用户上滚时出现「跳到最新」；Stop 在生成中显示；工具步骤可折叠；授权可用键盘；VoiceOver 标签；深浅色；长对话性能（行懒加载 + 增量追加，不重建整表）。
- 设置（Settings › Advanced 的公开构建里新增 `Local agents` 组，就在现有 `Outside agents` 组旁，`PreferencesView.swift:1231-1236`；或独立分组）：
  - 默认 agent（pi / dsh）、默认模型（缓存下拉）、思考强度（默认/Off/Low/Medium/High）；
  - 工作目录（选择文件夹；建议默认专用文件夹，可改任意目录）、工具权限：默认**跟随你的 pi/dsh 配置（少限制）**，可切「仅浏览器 / 只读文件 / 工作区文件 / 不限制」（映射到 dsh 的权限档位与 pi 的 `--tools` 白名单/审批）；
  - 「保留我的 pi 扩展/技能」开关（干净模式 vs 完整模式）；dsh 的 provider overlay 来源（复用 web profile 的模型配置）；
  - 命令前询问；显示思考；重置已允许的工具；空闲回收时长；清理会话/缓存；
  - 键放在 `app.defaults` 的 `localAgents.*`（如 `localAgents.agent`、`model.pi/dsh`、`thinking`、`workingFolder`、`fileAccess`、`askCommands`、`showThinking`、`alwaysAllowed`），不放进 `DewSettings`/不同步；每个新增 `Settings.Row` 要在 `SettingsSearch` 有条目或加入 `unsearched`（`SettingsSearchTests.swift:204-236`）。
  - 现有 `Settings › Agent access` 继续管理站点级长期授权；详细键/默认值见 `chatui.md`。
- 聊天内控制：composer 的 chip 菜单里放 agent/model/thinking/folder/file access；agent/cwd/file access 在首轮后固定，聊天草案阶段可改。右栏头部保留 close/title/新建/历史/设置；审批卡片默认聚焦「Allow once」，待处理请求映射为 `state = .needsYou` + `pendingRequest`，重启后过期。
- 提示/错误：二进制缺失、未登录、模型不支持图片/工具、dsh provider 未配置、MCP 连接失败、进程崩溃、审批超时等，都要在聊天里用可操作的话术给出下一步（安装/登录/切换模型/重试），不要静默认失败。
- E2E：用 `TestLaunch.isE2E()` 注入脚本化的 `LocalAgentRuntime`（不跑真 pi/dsh/LLM），覆盖面板、渲染、审批、hub、重启持久化、设置、性能；保留现有 `UIDownloadsPanelTests` 依赖的面板关闭锚点 `dewAgent.chat.close`/`askDew.close` 与 `closeSideViewToHome`（`UIDownloadsPanelTests.swift:148-166`）。

### 3.6 备选方案与取舍

| 方案 | 内容 | 优点 | 缺点 | 结论 |
|---|---|---|---|---|
| **A（推荐）** | 进程内 HTTP MCP + 双运行时适配器 + 原生聊天 + hub 线程 | 最接近「内置」体验；复用最多；无额外 helper 进程；身份/授权/Stop 一致 | 工作量中高（尤其 UI/hub）；需 UI 渲染新组件 | 分阶段实施 |
| B | 只做右栏原生聊天（不做 hub/线程） | 最快落地（5–8 天）；验证 pi/dsh 全链路 | 无 Agent hub/历史/页面归属；线程只存在右栏内存/简单存储 | 快速验证/备选（你已选 hub 一体） |
| C | 用 `dew mcp` stdio + skill（近似外部方式，但由 Dew 启动） | 改动最少，工具现成 | 多 helper 进程；身份/线程/开关复杂；体验仍偏外部 | 仅作为 A 的桥接退路 |
| D | 在 Dew 里嵌终端 TUI | 实现简单 | 终端式交互；无法结构化展示工具/审批/权限；窗口内终端渲染与资源开销 | 不推荐（可作调试） |
| E | 只把 pi/dsh 加入 Connected agents | 很小改动 | 仍是外部方式；不满足目标 | 可作为并行的小增强，但非答案 |
| F | 改官方 App 的内置 agent | 无需自建 UI | 私有源码不可得；不可行 | 排除 |

### 3.7 不建议的做法

- 不要通过环境变量/argv/客户端自报的 `session`/`DEW_SESSION` 来认身份；只用 run 注册表 + token + peer。
- 不要把 Dew Agent 的 `dewAgent` 键/样式/授权复用给 pi/dsh；会混淆审计、授权与 UI。
- 不要用 `#if` 或伪造 `DewAppPrivateExtras` 类名；fork 应走公开扩展点或直接修改公开代码，保持未来合并私有树/上游升级的可能。
- 不要默认在 `$HOME` 或随机目录运行编码 agent；你选择了少限制，所以默认权限跟随你的 pi/dsh 配置（dsh 当前 web 默认即 `danger-full-access`，pi 没有沙箱）；界面上要**写明当前权限档位并允许降档**，不要静默改高或改低；不要让 agent 的 bash 工具绕过站点卡片访问浏览器数据。
- 不要把「每次运行」的 token、截图 base64、完整工具输出都塞进 transcript/日志。

---

## 4. 资源占用优化

> 先说明：Dew 在内存管理上已经做了大量工作，很多直觉上的「优化点」已经存在。下面的清单只列**还没做或不够的**。基线数据来自你本机官方 App 的历史 flight recorder 记录（2026-12-07，非 fork 构建）与代码审计；fork 构建后的实测需要按 4.5 重新采集。

### 4.1 已经做了的（不要重复造）

- 引擎：ANGLE 内存 trim（`ANGLEPurgeableBufferPool` / `ANGLETrimMemoryOnIdle`）；≤8 GiB 的 BFCache 限制、spare renderer 回收、子帧 PartitionAlloc 缓存（patch 0083）；Chromium 158 性能包；后台页节流/内存 purge；隐藏帧逐出/隐藏自动播放阻断（patched）；页丢弃（patch 0009）；patch 0041 的标签关闭/后台内存回收；高刷新率省电（电池 60 Hz、Low Power 30 FPS）。
- 应用：自动页面卸载（`Unload unused pages`）、`Unload after`（默认 12 h，≤8 GiB 为 1 h）、最近 10 个隐藏页保留、收藏页豁免、`Keep loaded`、关闭窗口页清理、按自身 renderer footprint 排序的内存压力释放、应用内存预算（RAM/3）、30 s census、空闲回收 spare/loaded-ahead、`PagePictures` 图片落盘、favicon LRU、Hindsight 仅活动页、启动时只加载一个页面、首次交互前不预加载（load ahead）。
- 测量：`PerfSuite`、`RealWorldSuite`（1131 页大 profile）、`RealProfileMemoryProbe` + `mem-sampler.sh`、`UIMemoryPressureTests`、`UIClosedWindowMemoryTests`、`scripts/run-perf.sh`、flight recorder/HealthSample。

### 4.2 实测基线（官方 0.0.277，本机 64 GiB；flight.jsonl 123 个样本）

| 场景 | 数据 |
|---|---|
| 空闲（5 个页面，2 个已加载） | 总 footprint ≈ **1,065 MB**：GPU **409 MB**、browser 组 204 MB（3 进程）、renderers 357 MB（4 进程，其中两个图片重的页面 166+150 MB，另含 ~28 MB spare）、extension 78 MB、utility 17 MB；CPU ≈ 0.2%，**~9 wakeups/s** |
| 活跃 | 总 footprint 最高 ≈ **1,896 MB**；browser 最高 466 MB；renderers 最高 650 MB（6 进程）；GPU 最高 **1,082 MB**（4 个页面、无音频媒体时曾持续 ~4 分钟占 35–38% 一个核、~320 wakeups/s——页面驱动的视频/画布/动画循环） |
| 磁盘 | App 460 MB（CEF 361 MB）；profile 310 MB（Extensions 151 MB、component_crx_cache 64 MB、WasmTts 23 MB、Widevine 19 MB、CRL 9.2 MB、HeadSuggest 7.6 MB 等）；`~/Library/Caches/Dew` 70 MB（Code Cache 45、HTTP Cache 25） |
| agent 进程 | 审计时本机有 6 个 `pi`（Node，118–215 MB RSS/个）+ 2 个 DSH web（212 与 344–373 MB）+ 1 个 MCP 子进程（41 MB），合计约 1.5–1.6 GB（其中部分是已有会话/工具进程，不是 Dew 启动的） |

注：footprint 口径是每进程 `ri_phys_footprint`，跨进程相加会高估 Activity Monitor 的「内存」；趋势与相对比较有效。

### 4.3 为什么你会觉得占用高

1. **低内存策略在 64 GiB 上不生效**：`AppendChromiumMemoryFeatures` 在 `physicalMemoryBytes > 8 GiB` 时直接返回（`Sources/DewEngine/Internal/DewFeatureSwitches.h:1497-1502`），所以 BFCache 仍是 Chromium 默认（6 项/600 s），spare renderer 回收、隐藏页 moderate-pressure 逐出、子帧缓存都不启用；只有 ANGLE trim 生效。
2. **内存预算对 64 GiB 太高**：`budget = 内存/3`（`Sources/DewCore/Runtime/MemoryPressure.swift:180-185`），64 GiB → **21.3 GiB**，压力释放几乎不会触发。`Unload after` 默认 12 h；隐藏页保留最近 10 个；**收藏页永不自动卸载**（当桌面应用对待）。
3. **渲染进程模型**：默认 process-per-site-instance；没有 `--process-per-site` / `--renderer-process-limit` / `ProcessPerSiteUpToMainFrameThreshold`。同站多标签各自一个 renderer（每个 30–100 MB 的固定开销 + 页面内容）。跨站 iframe 在 Site Isolation 下也各占 renderer。
4. **GPU 是最大单进程**：空闲 409 MB、活跃峰值 1.08 GB；页面里的视频/画布/动画是主要来源（不是 Dew UI 本身）。
5. **fork 的 stock CEF 缺少补丁（本机已确认全部缺失）**：页丢弃（0009）、空闲消息泵（0022/0044/0047）、隐藏 GPU 回收（0036）、隐藏自动播放（0042）、扩展租约（0016）、内存回收（0041）、子帧缓存（0083）等都需要引擎补丁；stock 构建不但享受不到资源收益，空闲 CPU/耗电可能更差（且缺少 0001 的崩溃修复，扩展创建标签等场景有崩溃风险）。**stock 上页丢弃不可用还会改变自动卸载的实际效果**：`runSuspensionPass` 只对没有前进/后退历史的页面关浏览器（有历史的页面不会被自动卸载，否则会丢历史）；内存压力/关闭窗口释放则直接关浏览器（重开回 URL，丢历史/状态）。你已选择先用 stock，所以 P3 的应用层优化要按这个前提设计，页丢弃带来的收益留到以后换引擎。
6. **agent 子进程**：pi 每聊天一个 Node 进程（~115–150 MB），dsh 共享进程 ~230 MB；如果每个聊天都常驻或重复启动，开销会显著。本机已有多个 pi/dsh 进程说明「孤儿/多实例」需要防。

### 4.4 优化杠杆（按优先级）

> 收益是假设/方向，需按 4.5 实测；「成本」为相对工作量；「归属」指改动位置。阶段列用资源线 **R0–R4**（与第 5 节路线图分开）：R0 立即可做、R1/R2 在路线图 **P3** 交付、R4 在 **P4**（引擎，后置）。

| # | 杠杆 | 预期收益 | 风险/代价 | 成本 | 归属 | 阶段 |
|---|---|---|---|---|---|---|
| 1 | **应用内存预算档位**：把默认从 RAM/3 改为 `min(RAM/3, 6–8 GiB)` 或提供「省内存/平衡/大内存」档；`DEW_MEMORY_BUDGET_MIB` 已存在，可先做 A/B 和设置 | 高：10+ 个重页面时更早释放隐藏页，限制常驻内存 | 后台页可能重新加载（保留历史时体验可接受）；stock 下压力释放会关页面丢历史；需避免在重要操作/收藏应用上误伤 | S–M | App（`MemoryPressure.swift` + 设置） | R1 |
| 2 | **休眠策略调优**：`Unload after` 默认对高内存 Mac 也降到 2–4 h（或电池/低电量 1 h）；`keepRecent` 10 → 6；允许收藏页参与卸载（可选，默认关或仅在压力时）；Low Power/电池档联动 | 中–高：常见 10 个隐藏页的场景能省 0.3–1 GB | 收藏页重载/状态丢失；stock 下只释放无历史页面；需用户可配 | S–M | App（`SuspensionPolicy`、`TabRuntime`、设置） | R1 |
| 3 | **同站渲染进程共享**：A/B `--process-per-site` 或 `ProcessPerSiteUpToMainFrameThreshold`；作为「省内存模式」设置或仅低压/低电量启用 | 高（同站多标签场景）：renderer 数可减 25–50%，每个省 30–100 MB 固定开销 | 崩溃域/优先级混合/扩展兼容/隔离性弱化；需全面回归；Site Isolation 不要整体关 | M | Engine 参数（stock 即可先试） | R2 |
| 4 | **BFCache 策略搬到 >8 GiB**：`BackForwardCacheSize:2`、TTL 120 s、moderate-pressure hidden=1（可先 opt-in 开关） | 中–高（导航多/多标签）：隐藏页内存可降；Back 可能重载 | 返回速度/状态保留变小；可做设置/电池档 | S | Engine wrapper（`DewFeatureSwitches.h`），无需重编 CEF | R1 |
| 5 | **空闲唤醒削减**：实测 ~9 wakeups/s；A/B 扩展开关（关扩展 1/s + 省 78 MB）、30 s census/flight 间隔、`rendererLabels` 主线程开销、stock vs patched pump | 中：电池/发热；待定位主导定时器 | 影响健康采样/响应性 | S–M | App + Engine | R2 |
| 6 | **应用非前台 / 低电量档**：不在前台或 Low Power 时更早释放、停止预加载/load-ahead、降低采样频率、`Unload after` 缩短；现有 60 Hz/30 FPS 可复用 | 中：后台停留/电池时收益 | 切回时重载/略慢；stock 下释放会丢历史 | M | App | R2 |
| 7 | **启动/常驻内存**：延迟 Lazy Search 历史预热（`CommandSystem.swift:346-350`）到首次打开命令栏/空闲；测历史索引预热；启动时只加载必要页面 | 中：大 profile 启动时间/峰值内存 | 首次命令栏搜索略慢；需实测 | S–M | App | R1 |
| 8 | **agent 运行时低占用设计**（见 4.6）：懒启动、dsh 共享进程/权限档、pi 空闲回收+并发上限、截图落文件、transcript 上限、进程组清理、计入预算/flight、agent 页面保护 | 高：避免 0.5–1.6 GB 常驻；活动聊天可控 | 需正确回收/恢复；dsh 共享需聊天级授权 | M–L | App（新代码） | R1（随 P1） |
| 9 | **引擎补丁调优**（需 patched/混合或源码引擎）：0041 内存回收/parking A/B（`DEW_ENGINE_PARK_COMPOSITOR`）、0036 隐藏 GPU 逐出参数、0042 隐藏自动播放、0016 扩展租约、0022/0044/0047 空闲泵、0083 子帧缓存；GPU 是最大进程 | 中–高：GPU 空闲/后台/电池；隐藏页行为 | 需要构建/混合引擎；有兼容性回归风险 | L | Engine | R4（后置） |
| 10 | **磁盘/缓存**：清理未用 Chromium components（WasmTts/Widevine/CRL 等，注意 DRM/TTS 依赖）、截图/agent 附件临时文件清理、日志轮转、agent 会话保留策略；Code Cache 不要激进关 | 30–130 MB 磁盘；少量启动提升 | 可能破坏 DRM/语音；收益有限 | S | App/设置 | R2 |
| 11 | **扩展管理**：关闭未用扩展；扩展进程 78–152 MB，可能还有 service worker 定时器；利用现有 lease/voter | 中：内存 + 唤醒 | 需用户决策哪些扩展保留 | S | 用户/设置 | R0（立即可做） |
| 12 | **边际项**：V8 heap cap（`--js-flags=--max-old-space-size`）、`--renderer-process-limit`（仅低内存档）、图片缓存限制、158-perf GPU cache A/B（`DEW_ENGINE_NO_158_PERF=1`） | 视负载，低–中 | 可能影响性能/稳定性 | S–M | Engine 参数 | R4（后置） |

**建议的落地顺序（资源线 R0–R4；R1/R2 在路线图 P3，R4 在 P4）**

- **R0（不改代码）**：设置 `Unload after` 为 15–30 分钟或 1 小时（若你常回来重载可接受）；保持自动卸载开启；减少同时加载的收藏页；关闭不用的扩展；清理不用的 profile 缓存；确认你实际用哪个构建（官方 App vs fork）——两者引擎差异会影响所有资源结论。
- **R1（fork 应用层，stock 可用）**：内存预算档位/默认值；`Unload after`/`keepRecent`/收藏页策略（注意 stock 只释放无历史页面）；启动预热延迟；BFCache 档扩到 >8 GiB（纯 Chromium 特性）；agent 运行时生命周期（随 P1）；每项做成设置并 A/B 测量。
- **R2（实验/结构，stock 可用）**：同站 renderer 共享；应用非前台/电池档；空闲唤醒削减；缓存/附件清理。
- **R3（P4 引擎，后置）**：若以后切换混合/源码引擎，再做页丢弃、GPU/空闲泵/自动播放/租约等补丁调优与第二轮资源收益。

### 4.5 测量方案与验收

**原则**：先基线与 A/B；每个杠杆单独开关、成对跑、交换顺序；同一引擎、同一机器、AC 电源、关闭重负载应用；不要用用户的每日 profile 直接跑（用关闭后的私有副本或 `--realworld` 种子）；GUI 锁/后台模式下的时间不可信。测量结果只记录计数/大小/站点，不记录页面内容（现有 flight recorder/mem-sampler 已遵守）。

- **用 ReleaseE2E/Release 测，不用 Debug 测资源**：Debug 是 `-Onone`，CPU/内存/启动时延都不代表日常；本机已验证 stock Debug 构建与运行，资源基线需另建 ReleaseE2E（`make CONFIG=ReleaseE2E build`，或让 `scripts/run-perf.sh` 构建）后用 `--no-build`/`--app` 复用。功能/UI 开发用 Debug + `scripts/dev-app.sh` 即可。
- **工具**：`scripts/run-perf.sh --runs 3`（冷启动、200 次切换、1/10/50 页内存、空闲 CPU、命令栏延迟）；`--realworld`（大 profile + 22 个重站）；`--realworld --profile <私有副本> --steps perf-real-memory:mem --app-args --mem-wait-sampler` + `scripts/mem-sampler.sh`（footprint/vmmap/heap）；app 的 flight recorder/HealthSample（空闲 CPU/wakeups/per-renderer/energy）。
- **场景**：1/3/5/8/20 个标签；两个窗口；收藏页多/少；扩展开/关；agent 空闲/活动/多聊天；冷启动与恢复；空闲 10 分钟后；重图片/视频/画布页面；大 profile（1131 页种子或真实副本）。
- **指标**：总与分进程物理 footprint、renderer 数、CPU%、wakeups/s、能量、swap、冷启动到首屏/可交互、页切换/返回 p95、profile/缓存/附件磁盘、agent 子进程 RSS/CPU/启动时延、退出后孤儿进程数。
- **建议验收阈值**（初始目标，按基线校准）：空闲 footprint −15%；空闲 wakeups ≤6/s；同站场景 renderer 数 −25%；warm tab switch p95 ≤ +10%；launch p95 ≤ +5%；受保护页面（播放/编辑/采集/收藏按设置）从不被误释放；退出后 0 个残留 CEF/agent 子进程；agent 未使用时 0 个常驻进程；长聊天 transcript 不超上限。

### 4.6 agent 运行时的资源设计

- **懒启动**：Dew 启动/打开面板不启动任何 agent 进程；首次发送消息才启动；每个聊天一个 run。
- **dsh**：一个共享 ACP 进程按权限档位（最多 2–3 档），承载多个聊天会话；所有聊天空闲后进程退出；权限档位切换才新起进程。
- **pi**：每聊天一个 RPC 进程；空闲 10 分钟回收；并发上限 2–3 个（LRU 淘汰最旧空闲）；恢复时从 session 续接。若未来想进一步省内存，可用 pi SDK 做一个共享 Node 宿主（P3 可选，v1 不引入）。
- **不捆绑运行时**：复用系统已安装的 pi/dsh；只在设置里存路径/检测，不复制 Node/Bun 与包。
- **截图/附件**：写临时文件，MCP 回传按需缩放的小图（`imageMaxSide 1568`）；聊天只存路径 + 缩略图；定时/退出清理；不要让 base64 大图进入 transcript。
- **transcript**：体积上限 + 旧工具正文裁剪 + 流式节流落盘；图片/文件外置；长聊天行懒加载。
- **进程清理**：独立进程组/会话；退出/崩溃/删除聊天/取消时 SIGTERM→SIGKILL；捕获 stderr 到环形缓冲（便于报错，不无限增长）；避免孤儿（当前本机多个 pi 进程值得排查来源）。
- **计入预算**：agent 子进程是 Dew 的后代，现有 `ProcessCensus.current()` 会计入；把它们算入内存预算/flight，并给在运行的 agent 页面加「不可自动丢弃」的 keep reason（目前公开 `SuspensionPolicy` 没有 running-agent 保护；私有 Dew Agent 可能有）。同时避免 agent 子进程让页面被误释放：可以设明确预算或给页面保护。
- **原生 UI**：聊天为 AppKit 视图，不新增 CEF 渲染器；避免为每个聊天开一个 WebView。

### 4.7 fork 构建的引擎策略（重要）

fork 默认 `make bootstrap` 拿 **stock CEF 158.0.7**；`Config/public-engine` 为空。本机已验证 stock Debug 构建与启动成功，但启动日志确认 75 个 Dew 补丁全部缺失（`Chromium patches ... none`、`engine: patch exports none`、`page discard: no patch 0009 exports`）。影响包括：页丢弃（0009）不可用（自动卸载只能关掉浏览器、重开回到 URL，丢历史/状态）、空闲消息泵（0022/0044/0047）缺失、隐藏 GPU/自动播放/扩展租约/内存回收/子帧缓存缺失、无 H.264/AAC，以及 0001 缺失导致的崩溃风险。因此：

| 选项 | 做法 | 适用 | 代价/风险 |
|---|---|---|---|
| **A. 混合引擎（后置；你选了先用 stock）** | 用 bootstrap 的 stock 158.0.7 头文件 + wrapper，复制官方 App 的 `Chromium Embedded Framework.framework`（同版本、75 补丁、导出齐全）到本地 dist，按 `embed-cef.sh` 重新嵌入/签名；本机已准备 `ThirdParty/cef/hybrid/...` 与 `/tmp/dew-research/make-hybrid.sh` | 个人自用/开发环境；想立刻拥有与官方 App 接近的功能与资源特性 | 仅本机自用，**不要分发**（官方二进制不是公开发布物）；需实测 ABI/启动/签名/补丁日志（本轮未验证）；官方 App 升级后需重新对齐；不改变仓库公开状态 |
| B. 源码构建引擎 | `scripts/build-codec-cef.sh`（约 100 GB 磁盘、首次数小时；后续增量） | 想分发、想改补丁/调参、或混合失败 | 资源成本高；需要 Metal 工具链；第一次构建耗时 |
| C. 继续 stock | 不做处理 | 快速做 agent 功能、UI 开发；可接受部分功能缺失 | 资源目标打折扣；空闲/耗电可能更差；有崩溃风险；不适合作为每日主浏览器 |

**建议（按你的选择）**：**先用 stock** 推进 agent 功能与 stock 上可做的资源优化（预算、休眠、启动、渲染进程共享、BFCache 档、应用非前台/电池档）；页丢弃、空闲泵、GPU/自动播放/租约等引擎补丁收益后置。资源测量必须注明所用引擎（stock/混合/源码），不能拿官方 App 的基线直接当 fork 的结果。若以后想把资源再降一档，最低成本路径是混合引擎（已验证版本/导出匹配，但尚未启动验证）；源码构建只在需要分发或深度改补丁时值得。

### 4.8 资源方面的即期建议（你现在就能做）

- Settings › Advanced：确认 **Unload unused pages** 开着；把 **Unload after** 从默认 12 小时改成 15 分钟/1 小时（按你的重载容忍度）。**注意 stock 引擎**：带前进/后退历史的页面不会被自动卸载；只有无历史页面会被关闭并在下次打开时重载。内存压力/低电量触发的释放会关闭页面、丢历史，改预算前先在副本上测。
- 收藏页：它们是常驻豁免的；如果打开了很多收藏页，它们不会自动卸载——减少常驻收藏页或接受手动关闭。
- 扩展：关掉不用的扩展（审计时扩展进程约 78 MB；profile 的 Extensions 占 151 MB 磁盘）。
- 重图片/视频/画布页面是 GPU 峰值的来源；浏览器本身无法把页面内容变轻，但可以通过少开/及时卸载控制。
- 等 fork 构建可用后按 4.5 做一次真实基线，再决定预算/共享进程等改动；不要凭 Activity Monitor 的单次数字拍板。

---

## 5. 实施路线图

> 估算是区间，假设 1 名熟悉 Swift/AppKit 的开发者 + AI 辅助；如果你自己用 AI agent 实现，可能更快，但测试与联调时间要预留。每个阶段都以可验收的行为结束。

| 阶段 | 范围 | 交付/验收 | 粗估 |
|---|---|---|---|
| **P0 验证与基线** | ① stock Debug 构建（已完成）；② 真实 pi/dsh 各一轮（已完成）；③ 真实 Dew 进程内 HTTP MCP 联调（token/peer/权限卡片/Stop/ask-human）；④ 运行时/桥接骨架与设置结构；⑤ fork 基线测量（1/3/5/8 标签、空闲 CPU/wakeups、启动、磁盘）；⑥ 已定决策落地：dsh 共享进程、Local agents 总开关、会话目录隔离 | 构建记录；真实轮记录；MCP 联调记录；资源基线 | 3–5 天（构建与真实轮已花约 1 天） |
| **P1 Agent hub 一体** | `AgentThread.Kind.local` 与谓词；`AppExtras.isPresent` 拆分/公开渲染路径；`InAppAgentRun` + 身份/授权/聊天级 grant；`LocalAgentHost` + pi/dsh 适配器 + 共享 JSONL 层；in-app HTTP MCP 桥；hub 行/New chat/线程页（`DewPageView`）/标题/图标/菜单；原生聊天（流式/工具步骤/授权/推理/错误/Stop/附件）；agent/model/folder/权限 picker + 设置；transcript/恢复；页面进线程文件夹；`ask-human`/问题卡片；通知/菜单栏；进程清理；unit + E2E（fake runtime + mock LLM） | 在 Agent hub 新建 pi/dsh 聊天；真实工具调用（开页/读页/点按/输入/截图）；每站点卡片；标记/Stop/接管/ask-human；历史与重启续聊；页面归属正确；归档/重命名/删除；退出无孤儿；未用不启动 | 15–25 天 |
| **P2 右栏与打磨（可选）** | 右栏 Ask Dew 入口（复用同一 chat view）；通知/菜单栏/线程菜单 Stop 打磨；严格权限档位；模型/思考选择器完善；dsh 逐 token 流（可选 Cordis 扩展）；pi SDK 宿主（可选）；文档/迁移说明 | 右栏可用；UI/键盘/VoiceOver/深浅色；测试全绿 | 5–8 天 |
| **P3 资源优化（stock 上可做）** | 预算档位/默认值；`Unload after`/keepRecent/收藏页策略；启动预热延迟；空闲唤醒削减；同站 renderer 共享 A/B；BFCache 策略扩到 >8 GiB（纯 Chromium 特性，无需重编 CEF）；应用非前台/电池档；缓存/附件清理；agent 周期与预算/保护；每项配测量 | 每项 A/B 数据；达到 4.5 阈值或不劣于基线；现有 pressure/closed-window/perf 套件通过；注明 stock 下页丢弃不可用（见 4.7） | 5–10 天 |
| **P4 引擎（按你的选择后置）** | 混合/源码引擎；BFCache/GPU/空闲泵/自动播放/租约/页丢弃等补丁特性；再测一轮资源 | 引擎替换后可用的页丢弃/空闲/GPU 收益；stock/patched 差异文档化 | 混合验证 0.5–1 天；源码构建数小时 + 补丁调优 3–5 天 |

**建议的切入点（第一刀）**：P0 里先完成「真实 Dew 的 HTTP MCP 联调 + 基线」，同时用 fake runtime 把 Agent hub 的聊天页与线程流程立起来；两者并行，确认没有死路后再投入 P1 全量。

已确认的决策与默认见第 7 节；它们不改变整体架构，只影响 P1 的实现细节。

### 5.1 工程约束与测试约定（fork 内）

- **上游规则 vs fork**：`AGENTS.md` 说上游只收 bug fix、不加功能/不改可见行为；本工作属于你的 fork，可以有意改行为/加功能，但要作为明确决策记录，不伪装成上游 bug fix；如果以后想回馈上游，先走 Discussions。
- **代码风格**：AppKit，无 SwiftUI；新 Swift 文件放进 `Sources/` 会被 `xcodegen` 自动收录（basename 在整个 target 唯一）；UI 文案短、平实、无 em dash、标签/按钮不带省略号；`make lint` 有源码文本规则（pointer-action 注释、美式拼写等）。
- **构建环境**：`make lint` 用 Python 3.12+（本机 `/opt/homebrew/bin/python3.12`）；需要 xcodegen、ninja；CEF 下载慢时用 `aria2c` 预下载；`make` 默认 stock 引擎；混合/源码引擎见 4.7。
- **开发/日常构建**：功能开发用 Debug + `scripts/dev-app.sh --name <name>`（独立 profile、mock 后端、bundle id `com.dewbrowser.macos.dev`，不会碰官方 App 的数据）；日常使用可 `make CONFIG=Release build`（或 `CONFIG=ReleaseE2E` 保留 harness），建议配自己的 bundle id（`Config/identity.local.xcconfig`）与签名（`Config/signing.local`，减少重建后的权限重问）。官方 `/Applications/Dew.app` 可保留共存；fork 构建没有服务器/账号/更新，除非自己配 `Config/backend.local.xcconfig`。
- **测试**：协议/身份/授权/transcript 用单元测试（`Tests/DewCoreTests`）；聊天 UI/权限/Stop/hub 用 E2E（`Sources/DewApp/Testing`，`scripts/run-e2e.sh`）；agent 运行时用可注入的 fake + 脚本化本地模型/mock MCP（不依赖真实网络/LLM；原型脚本可作参考）；资源改动跑现有 response/pressure/closed-window/perf 套件并加新测试；改动共享代码时 `make test UNIT_ALL=1`。
- **隐私**：测量/日志只留计数/大小/站点，不留页面内容；不要用每日 profile 做破坏性测试；不要提交凭证、token、`auth.json`、`.credentials.yaml` 内容；截图/附件走临时文件并清理。
- **不要做的事**：不要实现私有类名/`DewExtras.core` 来「借壳」；不要在公开代码里命名私有类型（`make build PUBLIC=1` / lint 检查）；不要让自有扩展/脚本修改用户 `~/.pi`、`~/.dsh`（只读/临时副本）。

---

## 6. 风险与未验证项

| 风险/未知 | 影响 | 应对/验证 | 阶段 |
|---|---|---|---|
| **dsh 无 token 流** | 聊天体验是「状态→成段文字」，不如 pi 顺滑 | 接受并做好工具/思考状态展示；后续可写 Cordis 扩展；先与 pi 对比再决定是否值得 | P1/P4 |
| **dsh provider overlay/模型/图片** | 默认只有 DeepSeek、默认模型不支持图片；本机 `deepseek` 官方 key 当前 401（pi/dsh 都报），`kimi-coding`、`tomcat-openai` 可用 | 复用 web profile 的 provider 配置（钉死权限）；模型/ provider 可选，默认选可用且便宜的（如 `tomcat-openai/ds/deepseek-flash` 或 `kimi-coding/kimi-for-coding`）；认证失败在聊天里给出可读原因与切换入口；图片能力探测/降级 | P1 |
| **dsh 共享进程的「本会话」授权** | session 授权可能跨聊天或失效 | 加聊天维度 grant 或先每聊天一进程；P0 定 | P1 |
| **真实模型验证的边界**（已跑通 pi + dsh 各一轮真实工具调用；协议/工具/审批/取消/恢复用脚本化模型跑通） | 真实轮只覆盖了干净/最小工具集和单个可用模型；用户完整配置（49 工具）、图片/截图、dsh 审批升级、错误/重试等仍可能与 mock 不同 | 保留 mock 用于自动化测试；P0/P1 用用户配置再跑少量真实轮；错误路径用 mock 覆盖 | P0/P1 |
| **HTTP MCP 与真实 Dew 端联调** | 两端行为已实测（eager 连接、tools/list、pi DELETE、dsh 不 DELETE、GET SSE 405、勿宣告 resources）；但真实 Dew 进程内端点 + 回环 peer PID 校验仍需联调 | P0 联调；退路是 per-run stdio helper / `dew mcp` + 注册表 | P0 |
| **回环 peer PID 校验在公开代码中需新实现** | 私有的 `LoopbackPeer` 不可用 | 用 `proc_pidinfo`/`getsockopt` 或私有先例实现；测试 token/peer 双校验与拒绝路径 | P1 |
| **pi 扩展/技能与干净模式** | 真实配置下 49 个工具/36 个激活，含你扩展里重复的浏览器工具；可能增加 token 成本、混淆工具选择（模型可能用你已有的 browser-use 工具而不是 Dew 的 `mcp__dew__*`）；`--no-extensions` 又失去个性化 | 设置里可选；按你的选择默认保留配置；在聊天说明/系统提示里明确「操作 Dew 里的页面用 `mcp__dew__*`」，必要时用 `--exclude-tools` 排除冲突工具或切干净模式；工具列表/用量显示；P0 对比两种模式 | P1 |
| **dsh web profile 的 `danger-full-access` 继承** | 为了复用用户 provider 而传 web patch，会把 ACP 初始权限带成 danger；你选择了少限制，默认跟随该档位，风险较高 | 永远在最后追加 Dew overlay 显式钉死（默认跟随你的 web 配置，当前 danger-full-access；可降档）+ `DSH_PERMISSION_MODE`；P0 验证实际初始预设/审批行为；界面显示当前档位 | P1 |
| **dsh 的模型/图片/审批** | 默认模型不支持图片；MCP 工具不弹审批；权限档位粘滞且无法中途切 | 模型 overlay + 能力探测；MCP 工具授权走 Dew 站点卡片（可选每次询问）；权限档位在聊天启动时固定；P0/P1 | P1 |
| **dsh 会话恢复约束** | 需同一 canonical cwd；活动会话拒绝恢复；`session/load` 不支持；不重放历史 | 固定 cwd、聊天结束时关闭会话、由 Dew transcript 重放历史；恢复失败回退新会话 | P2 |
| **登录 shell 环境** | 直接 spawn 时 pi 只有 8 模型/2 provider；dsh 缺 node；认证失败难排查 | 使用 `LoginEnvironment.read` 缓存登录环境；可执行文件绝对路径/`<node> bin.js`；错误提示指向登录/安装 | P1 |
| **dsh 无 DELETE / 资源宣告** | 端点残留在 MCP 服务端；额外的 resources 工具干扰模型 | 按 run 生命周期回收端点；不宣告 resources；GET SSE 405 容忍；P0 联调验证 | P1 |
| **pi/dsh 会话目录策略** | 共享默认会话目录可让原生 pi/dsh 看到 in-app 聊天，但混入用户会话/清理复杂；隔离更干净但用户看不到 | 设置项：共享用户 session 目录（默认？）还是 Dew profile 内隔离；P0/P1 定 | P1 |
| **pi 项目信任** | cwd 里若有 `.pi`/`.agents`，可能加载项目配置/提示词；`--approve` 会信任项目文件 | 默认不自动信任项目；工作目录选专用/项目目录时提示；P0 用真实 `.pi` 项目验证 | P1 |
| **pi 没有沙箱** | 你已选择「完整使用我的 pi/dsh 配置（少限制）」；文件/命令工具按你的 pi 配置执行，安全边界较弱 | 默认跟随你的配置；保留严格档位（仅浏览器/只读/工作区）；浏览器每站点卡片、Stop/接管、工具步骤展示仍在；文案说明风险 | P1（按你的选择） |
| **提示注入/恶意页面** | 少限制 + 浏览器页面内容可能诱导 agent 执行危险命令或访问敏感站点 | 每站点卡片、Full access 门控、工具参数展示、Stop/接管、不在 `$HOME` 默认跑、不自动信任项目；必要时切严格档位 | 持续 |
| **`AppExtras.isPresent` 的副作用**（hub、onboarding、AI 文案） | 首期就要 Agent hub：必须让 hub 创建，但不能误显示「AI 已开」/触发私有恢复行为 | 拆 `privateAI`/`localAgents` 标志，或直接改公开 hub 创建/渲染路径；不要实现私有类名/`DewExtras.core`；P1 第一天处理 | P1 |
| **新 `AgentThread.Kind.local` 与谓词/同步/旧版** | 列表/未读/归档/同步行为错乱 | 按 `chatui.md` 更新谓词；本地线程不同步；旧版读作 `.outside`；测试覆盖 | P2 |
| **Markdown/工具卡等 UI 工作量** | 易膨胀成一个小型聊天客户端 | MVP 先纯文本 + 简单格式 + 工具行；Markdown/代码块分期；复用组件；先做 fake runtime UI | P1 |
| **长对话/大 transcript 性能** | 滚动卡顿、内存增长 | 行懒加载、增量追加、体积上限、旧工具正文裁剪、外置附件；测 100+ 轮 | P1/P2 |
| **fork 的 stock CEF 缺补丁**（本机已确认全部缺失；你已选择先用 stock） | 页丢弃/空闲泵/GPU/租约等收益拿不到；自动卸载只释放无历史页面；压力释放会关页面丢历史；崩溃/功能缺失；空闲 CPU 可能更差 | 先用 stock 做 agent + 应用层优化；资源测量注明 stock；页丢弃等收益后置；P4 再做混合/源码引擎 | P3/P4 |
| **混合引擎只适合自用**；升级/签名/ABI | 官方 App 升级后不匹配；分发问题 | 本轮未验证（用户选择先用 stock）；保留脚本/笔记；以后再做；仅本机自用，不分发 | P4（后置） |
| **构建环境**（CEF CDN 慢/断流、ninja、Python 3.12、Xcode 版本、首次 SPM 解析 ~11 min） | 新人/日后复现困难；首次 14 分钟 | 已在附录 A 记录；建议补脚本/文档（aria2c 预下载、ninja、python3.12、预拉 SPM） | 已记录/可后补 |
| **测量混淆**（官方 App 私有 AI、后台应用、其他浏览器开发实例） | 数字不可比 | 固定环境、私有副本、同引擎对比、报告记录条件；不要用后台模式的时间 | P0/P3 |
| **上游/私有树演进** | fork 与上游分叉、合并成本；未来私有树更新 | 只改公开代码并沿用既有扩展点/命名；新增功能集中在新目录；不伪造私有类；记录分叉文档 | 持续 |
| **上游接受度** | AGENTS.md 规定上游只收 bug fix，不接受新功能/改行为 | 这是 fork 的功能，不按上游 PR 提交；若要回馈，先讨论；文档标注 fork-only | — |

**P0 还要回答的具体问题**

已在原型中回答：pi/dsh 的 MCP 接入、工具调用、文本/工具/审批/取消/恢复事件、session resume、dsh 多会话、RSS/启动时延，以及真实 pi / dsh 各一轮（见附录 A）。仍需 P0 回答：

1. 在**真实 Dew 进程**里托管 HTTP MCP：回环 peer PID 校验、token 拒绝路径、进程内 `DewCommands.handle` 的 caller/权限卡片/Stop/接管、`ask-human`；以及真实动态 MCP 工具目录（52 命令）而非 mock 3 工具。
2. dsh 共享进程承载 2–3 个聊天时的额外内存、切换/取消/恢复与聊天级授权；`session/resume` 后 MCP 重挂与授权。
3. pi 的 `tool_call` 审批（confirm/select）与工具步骤如何对齐：pi 的 UI 请求不直接携带 `toolCallId` 时，桥接扩展需把 tool 名称/参数/run 编码进去；以及 MCP 工具是否也要逐次确认。
4. 真实模型下的图片/截图能力与 token 用量（pi 保留 `image/png`，dsh 重编码 `image/webp` 或文本占位）；dsh image-capable 模型配置；用户完整 pi 配置 + 真实模型的少量轮。
5. in-app agent 与 incognito/私有 workspace、密码管理器页、扩展页的边界；项目信任（pi `.pi`/`.agents`）与 cwd 策略。
6. pi 真实配置模式 vs 干净模式；dsh web patch 的 provider 复用与权限钉死；会话目录共享 vs 隔离。
7. （P4，后置）混合引擎是否能启动、启动日志是否列出 75 个补丁、页面丢弃/空闲/GPU 行为是否与官方 App 一致；ABI/签名/辅助进程是否正常。

---

## 7. 决策记录（已与你确认；等你 review 后开始实施）

### 7.1 已按你的选择确定

1. **目标与入口**：用这个仓库自构建的 fork；**直接做 Agent hub 一体**（右栏 Ask Dew 之后可选）。  
2. **agent 工具权限**：默认**完整使用你的 pi/dsh 配置与工具（少限制）**；浏览器工具仍走 Dew 的每站点卡片；保留「仅浏览器 / 只读文件 / 工作区文件」严格档位作为可选项。工作目录可选（建议默认专用文件夹；你可改任意目录）。  
3. **引擎**：**先用 stock CEF**；混合/源码引擎以后再说（P4）。含义见 4.7：stock 上页丢弃不可用，自动卸载只对无历史页面生效，压力释放会关闭页面并丢历史；资源优化以应用层和 Chromium 特性为主。  
4. **真实模型验证**：已授权并完成（pi + dsh 各一轮；见附录 A）；两轮合计远低于 $0.1。

### 7.2 你本轮已确认

1. **dsh 进程模型**：按你的回复——**共享一个 dsh 进程，不按聊天多起**。所有 dsh 聊天共用一个后台进程（约 230–250 MB）；「本会话」授权按聊天记录；只有共享进程崩溃时才重启，不会为每个聊天另起进程。  
   - 补充：pi 你已确认**先按官方方式**——一聊天一个 RPC 进程（空闲 10 分钟回收，最多同时 2–3 个）；若以后想连 pi 也始终只一个进程，可在 P2 用 pi SDK 做共享宿主（多一个 Node 侧车进程，但只有一个），本次先不做。
2. **pi 配置模式**：你同意两个模式——默认保留你现有的 pi 配置；需要时切「干净模式」（`--no-extensions` + 内置 MCP + 我们的扩展）。
3. **会话目录与项目信任**：按你同意的做——in-app 聊天存 Dew 自己的 profile（不混入 `~/.pi`/`~/.dsh` 日常会话）；项目 cwd 默认不自动信任 `.pi`/`.agents`。
4. **生命周期**：按你同意的做——退出/删除聊天立即杀进程；普通空闲 10 分钟回收；dsh 共享进程在所有聊天空闲后退出。
5. **权限「本会话」**：按建议默认——`Once` = 下一次调用；`This session` = **这个聊天**；`Always` = 该 agent（pi 或 dsh）的该站点（Settings › Agent access 管理）。
6. **保留外部 agent 方式**（`dew connect`/`dew` CLI）与**命名/图标**（先用通用终端符号 + `pi`/`dsh` 文字，后续再做品牌图标）：按默认执行。
7. **本地 agent 开关**：新增 **Local agents** 总开关（Settings › Advanced），**默认开启** + 每站点授权卡片；**不动** Outside agents 里的旧开关 `Let agents control Dew`。
8. **dsh 的模型/权限/审批**：按默认——复用你 web profile 的 providers；默认选可用且便宜的模型；权限档默认跟随你的 dsh 配置（当前 web 默认 `danger-full-access`，可在 Local agents 降档）；dsh 自己的命令/文件升级弹允许/拒绝卡片；浏览器工具按站点卡片。
9. **实施时机**：你选择**先再看看计划**；在你确认开始前，我不修改业务代码。

### 7.3 你问的两个「是什么」（解释；已确认按默认）

1. **「本地 agent 开关」是什么？**  
   - Dew 里原本有一个开关 `Let agents control Dew`（在 Settings › Advanced › Outside agents 组里），那是给**外部 agent**用的：你在终端里跑 Claude Code / pi / dsh，让它们通过 `dew` 命令操作 Dew 的页面；默认关闭。你没见过很正常，它和 Dew 内部聊天不是一回事。  
   - 我原本在问：内部 pi/dsh 聊天要不要也受这个开关控制。既然你不认识它，就不该让它成为门槛。**已确认**：在 Settings › Advanced 新增 **Local agents** 区，里面一个总开关，**默认开启**；本地 agent 的浏览器工具由这个总开关 + 现有每站点授权卡片把关。你新建 pi/dsh 聊天、第一次操作某站点时，看到授权卡片点允许即可。外部 agent 的旧开关保持原样，不用动。
2. **「dsh 的模型/审批」是什么？**  
   - **模型**：dsh 平时在自己界面里有自己的 provider/模型列表；但通过 ACP 接入 Dew 时，它**不会自动读你 web profile 的那份**（默认只带 DeepSeek）。我会把你在 `~/.dsh/profiles/web` 里的 provider 列表带过去，并在聊天里让你选模型；默认用可用且便宜的（`tomcat-openai/ds/deepseek-flash` 或 `kimi-coding/kimi-for-coding`；你的 `deepseek` 官方 key 当前 401，不会选它）。换模型支持（`session/set_config_option` 已验证）。  
   - **审批**：dsh 要执行超出当前沙箱权限的命令（写文件、跑 bash 等）时，会向 Dew 请求允许；我把它变成聊天里的「允许一次 / 拒绝」卡片。浏览器操作（开页、点击、读页面）继续用 Dew 现有的每站点卡片，不会每次工具调用都弹一遍。  
   - **已确认的默认**：复用你的 providers；权限档默认跟随你的 dsh 配置（当前 web 默认 `danger-full-access`，因为你选了少限制；可在 Local agents 里降到 workspace-write / readonly）；dsh 自己的权限升级弹卡片；MCP 浏览器工具按站点卡片。你不需要提前配置。  
   - **补充**：dsh 的权限档在会话启动时定，聊天中途不能切档（换模型可以），所以聊天草案阶段选好 agent/权限档后锁定。

---

## 8. 附录

### 附录 A：本轮验证记录（截至撰写时）

**A.1 原型（`/tmp/dew-research/poc`，只用临时目录；未动仓库/用户配置）**

- **pi + HTTP MCP**：`pi --mode rpc -e pi-dew-extension.mjs`，扩展 `pi.registerMcpServer("dew", {url, headers, exposure:"direct"})` 接入 loopback mock Dew MCP；脚本化模型下完成**两轮完整对话**：审批→工具调用（`mcp__dew__dew_open`，带 runId）→结果→最终文本；拒绝→`isError:true` 且无 MCP 调用；`extension_ui_request`/`extension_ui_response` 往返；`steer`/`follow_up` 入队并在下一步/结束后送达；`abort` → `agent_settled{aborted:true}`；`--session-id` + 临时 session 目录跨进程恢复 5 条消息；`--model`/`--thinking` 与 RPC `set_model`/`set_thinking_level`；真实 `~/.pi/agent` 下 49 工具/36 激活（含我们 3 个）；RSS 125 MB（隔离）/163 MB（真实配置）；MCP 就绪 0.21 s；无子进程；stdin EOF ~0.01 s 退出。**没有调用真实 LLM/你的 token。**
- **dsh + ACP + HTTP MCP**：`dsh --profile acp` + `session/new {cwd, mcpServers:[{type:"http", name:"dew", url, headers}]}`；脚本化模型下完成完整轮、审批升级（`session/request_permission`）→允许→执行、拒绝→`tool_call_update failed`、`danger-full-access` 不弹审批、同一进程**两个会话并发**（各 ~1.76 s、runId 隔离、各 7 条 updates）、`session/cancel`、`session/list`、`session/resume`（消息数 11→13→15）、`configOptions`/`session/set_config_option`、stdin EOF 干净退出；RSS 230 MB；初始化 0.53 s、`session/new` 0.58 s。**注意：dsh 的 stock MCP 工具不弹审批；`session/load` 不支持；`session/resume` 需要同一 canonical cwd。**
- **MCP 客户端行为**：两端 eager 连接并 `tools/list`；工具名 `mcp__dew__<tool>`；pi 退出发 `DELETE`、dsh 不发；两端都发 `GET` SSE 探测（405 可接受）；宣告 resources 会让两端多出资源工具（别宣告未实现的）；dsh stdio 要求绝对 command 且 discovery 探测会起两次。
- **配置文件**：`dsh --profile acp` 不继承 web profile；传 `~/.dsh/profiles/web/cordis.patch.yml` 后 provider 出现，但初始权限变为 `danger-full-access`（必须在最后追加钉死权限/模型的 app overlay，并设 `DSH_PERMISSION_MODE`）；启动用登录 shell 环境（pi 8→38 模型；dsh 需 node 在 PATH 或用绝对 node + `lib/bin.js`）。
- **真实模型各一轮（已获同意并完成；脚本 `real_pi.py` / `real_dsh.py`；日志 `logs/real-*`）**：  
  - pi（干净工具集，`tomcat-openai/ds/deepseek-flash`，thinking low，登录环境）：5.85 s，真实调用 `mcp__dew__dew_open`，`extension_ui_request confirm` 批准后执行，111 条 `message_update` 流式事件、`tool_execution_start/end`、最终文本正常；usage：input 237 / output 94 / cacheRead 2432 / reasoning 66 / total 2763；provider 不回报 cost。  
  - pi 首次用 `deepseek/deepseek-flash` 报 **401：API key invalid**（`****52fc`）→ 说明 `deepseek` 官方 provider key 当前不可用；换 `tomcat-openai/ds/deepseek-flash` 成功。  
  - dsh（复制的 `~/.dsh` + `--patch` web provider + app overlay + HTTP MCP；`session/set_config_option` 切到 `kimi-coding/kimi-for-coding`、effort low）：4.36 s，真实调用 `mcp__dew__dew_open`；7 条 updates：`agent_message_chunk`、`agent_thought_chunk`、`tool_call`、`tool_call_update`、`usage_update`；上下文 8,323/1,048,576；最终文本正常；**无 `session/request_permission`**（MCP 工具不弹审批）；stderr 显示 `deepseek` key 401 后回退 bundled catalog（与 pi 一致）。  
  - 两轮均未修改 `~/.pi`/`~/.dsh`（dsh 用临时复制 home，结束后删除；pi session 在 `/tmp`）；合计远低于 $0.1（provider 未回报精确 cost）。
- **未完成/待 P0**：真实 Dew 进程的 HTTP MCP 桥与回环 peer PID 校验；真实 dsh 审批升级审计行；混合引擎启动/ABI（user 选择先用 stock，后置）；图片/截图真实轮；dsh 共享进程多会话额外内存与聊天级授权；用户完整 pi 配置（49 工具）下的真实轮。

**A.2 构建（详见 `docs/plans/research/build.md`、`/tmp/dew-research/make*.log`）**

- 首次 `make` 失败：CEF CDN 单连接下载 ~68 KB/s、4 分钟后 partial file（317 MB 只下了 10 MB）；改用 `aria2c -x16 -s16` 预下载（~35 秒，SHA-256 校验、bzip2 CRC 通过）后重跑 `make`。bootstrap 会跳过已存在的 archive。
- 环境缺口：xcodegen 2.49.1 与 ninja 1.13.2 缺失（`make` 只自动装 xcodegen，不补 ninja）；`make lint` 需 Python 3.12+；用 `/opt/homebrew/bin/python3.12` 通过（0 findings，1648 文件）。
- **stock Debug 构建成功**：退出码 0，墙钟 **14m04s**（首次 SPM 依赖解析约 11 分钟；编译+嵌入+签名约 2.5 分钟；wrapper 216 对象约 30 秒）。产物 `build/DerivedData/Build/Products/Debug/Dew.app`（666 MB，`com.dewbrowser.macos.dev`，ad-hoc 签名）；`ThirdParty` 1.9 GB（stock dist + 下载包 + hybrid 副本），`build/DerivedData` 3.5 GB。
- **App 启动验证**：`scripts/dev-app.sh --name buildverify`（独立 profile + mock 后端）成功：`CefInitialize ok in 112.2 ms`，1 窗口、已登录、打开本地 fixture、`dew` CLI 读文本、截图正常；已停止。日志/截图留在 `build/dev-app/buildverify/`。
- **stock 引擎日志**：`Chromium patches in the CEF framework: none (stock CEF: a second Chrome-created tab can crash)`；`engine: patch exports none`；`page discard: no patch 0009 exports; hidden pages are freed by closing their browser`；缺 0016/0027/0041/0036/0083/0022 等；页面仍正常。
- **混合引擎（已准备，按你的选择后置）**：官方 App 的 CEF 版本/commit 与仓库 `CEF_VERSION` 相同；75 个补丁、106 个公开代码引用的导出符号齐全；`embed-cef.sh` 可重新嵌入并 ad-hoc 签名；已准备 `ThirdParty/cef/hybrid/...`（APFS clone + 压平的官方 framework）。**本轮未切换、未启动验证**；方法留在 `/tmp/dew-research/make-hybrid.sh` 与 `build.md`。
- **`make test` 通过**：完整单元测试 exit 0，墙钟 **478.5 s**（lint 19.6s；`check-configs` 通过；`xcodebuild test` 451.2s；Python 3.12 shim；`docs/plans/` 在 lint 中 0 findings）；日志 `/tmp/dew-research/make-test.log`。E2E（`scripts/run-e2e.sh`）本轮未跑。

**A.3 资源基线**

- 数据源：`~/Library/Application Support/Dew/Accounts/.../Diagnostics/flight.jsonl`（官方构建 2026-12-07 的 123 个样本）；代码静态审计；profile/缓存大小；当时进程清单。详见 `resources.md`。fork 构建的实测待 P0。

### 附录 B：关键文件与类型索引

**复用/参考（公开仓库）**

- 公开/私有边界与 hooks：`docs/public-repo.md`；`Sources/DewApp/App/AppExtras.swift`；`Sources/DewApp/App/Extras/`；`Sources/DewCore/Extras/`；`Sources/DewApp/App/Extras/PrivateExpected.swift`。
- Hub 创建/行/路由：`Sources/DewApp/App/AppServices.swift:509-510`；`Sources/DewCore/Sidebar/AgentHubRows.swift`；`Sources/DewApp/Shell/PageCard.swift:1338-1388`；`Sources/DewApp/Shell/SideViews.swift:96-99`；`Sources/DewApp/Shell/SideHome.swift:255-259`；`Sources/DewApp/App/Extras/{Shell,AppChat,Sidebar}Extras.swift`。
- 线程/事件/附件：`Sources/DewCore/Model/AgentThread.swift`、`AgentThreadEvent.swift`、`AgentAttachment.swift`；`Sources/DewCore/Services/BrowserActions+AgentThreads.swift`；`Sources/DewCore/Model/BrowserLibrary+AgentThread*.swift`；`Sources/DewApp/Sidebar/Rows/AgentHubChatMenu.swift`。
- 权限/身份/存在：`Sources/DewCore/Control/{AgentIdentity,AgentGrants,AgentCallerKey,AgentInput,DewAgentPolicy,...}.swift`；`Sources/DewApp/Control/{AgentPermissions,AgentPresence*,AgentTakeover,NeedsYou*}.swift`；`Sources/DewApp/Agents/AgentDialog.swift`。
- 工具/控制层：`Sources/DewApp/Control/DewControlServer.swift`、`DewCommands*.swift`、`DewCaller.swift`；`Sources/DewCLI/{main,MCP,Connect,DewTarget}.swift`；`Sources/DewShared/DewMCP.swift`；`Sources/DewCore/Control/DewAgentGuide.swift`（skill/MCP 说明文本）。
- 进程/环境：`Sources/DewCore/LocalProjects/DevServerProcess.swift`、`LocalProject.swift`、`LoginEnvironment`；`Sources/DewApp/Scripting/DewScripting.swift`（进程内命令先例）。
- 设置：`Sources/DewApp/Settings/{AgentsSettings,PreferencesView}.swift`；`Sources/DewCore/UI/Preferences/`；`Sources/DewCore/UI/UIAnchorCatalog.swift`；`SettingsSearch`。
- 聊天组件：`Sources/DewApp/UI/{ChatFieldBox,ChatFieldTextView,ChatPersonBubble,ComposerSendButton,DewAgentChip,DewAgentFileLook,AgentInsetCardWell,SelectableText,DewMenuList}.swift`；`Sources/DewApp/Shell/AskDewPanel.swift`；`Sources/DewApp/Agents/AgentDialog.swift`。
- 资源：`Sources/DewEngine/Internal/{DewFeatureSwitches.h,DewEngineCore.mm}`；`Sources/DewCore/Runtime/{MemoryPressure.swift,TabRuntime.swift}`；`Sources/DewCore/Model/{PageUnloadDelay,Preferences}.swift`；`Sources/DewCore/Runtime/MemoryPressure.swift`；`Sources/DewCore/Diagnostics/`；`docs/low-ram-engine.md`；`scripts/{run-perf.sh,mem-sampler.sh,profile-snapshot.sh}`；`Sources/DewApp/Testing/Suites/{PerfSuite,RealWorldSuite,RealProfileMemoryProbe,UIMemoryPressureTests,UIClosedWindowMemoryTests}.swift`。
- 构建：`Makefile`；`scripts/{bootstrap-cef.sh,build-codec-cef.sh,embed-cef.sh,dev-app.sh}`；`HACKING.md`；`Config/public-engine`；`project.yml`。
- 你的工具/参考：`~/pi-work/pi-external-agent`（pi RPC / ACP 驱动实现与文档）；`~/.pi/agent`、`~/.dsh/profiles/{acp,headless,web}`、`~/.dsh/cordis.patch.pi-external-agent.yml`；pi 包内 `docs/{rpc,rpc-commands,json,rpc-extension-ui,mcp,extensions}.md`。

**计划新增（建议；具体命名可调整）**

- `Sources/DewCore/InAppAgent/`（暂名）：`InAppAgentRun.swift`、`InAppAgentKind.swift`、`InAppAgentTranscript.swift`（或 `LocalChatTranscript`）、`InAppGrantKey`/会话维度、测试。
- `Sources/DewApp/LocalAgent/`：`LocalAgentService.swift`、`JSONLineProcess.swift`、`PiRpcRuntime.swift`、`DshAcpRuntime.swift`、`InAppMCPBridge.swift`（HTTP 传输 + auth + 进程内 backend；可放 DewShared 的部分复用 `DewMCPServer`）、`LocalAgentChatView.swift`、`LocalChatList.swift`、`LocalAssistantRow.swift`、`LocalToolStepRow.swift`、`LocalApprovalRow.swift`、`LocalReasoningRow.swift`、`LocalAgentComposer.swift`、`LocalAgentPicker.swift`、`LocalAgentSessions.swift`、`LocalAgentSettings.swift`、`LocalAgentChatPage.swift`（首期 hub 页）、`LocalAgentChatPanel.swift`（之后右栏可选）、`Resources/pi-dew-bridge.mjs`。
- 修改：`SideViews.swift`（MVP 挂载）；`AppExtras`/`AppServices`/onboarding（如拆存在标志）；`AgentThread.swift` 与谓词；`AgentIdentity`/`KnownAgent`/`AgentGrants`/`AgentPermissions`/`DewCaller`/`AgentDialog`/`NeedsYou*`；`DewCommands`（进程内 caller、`threadPages`/页面归属）；`BrowserActions+AgentThreads`（本地线程）；设置与搜索；`project.yml`（若需打包 mjs 资源）；引擎 `DewFeatureSwitches.h`/`DewEngineCore.mm`（资源项）；`docs/low-ram-engine.md`。

**引擎/补丁相关**

- `docs/engine-cef-patches/`（75 个公开补丁；0001/0009/0016/0022/0036/0041/0042/0044/0047/0083 等与资源/稳定相关）；`Config/public-engine`；`scripts/build-codec-cef.sh`；官方 App `Contents/Frameworks/Chromium Embedded Framework.framework`（混合引擎来源，仅自用）。

### 附录 C：研究笔记（详细证据）

本轮并行调研的完整笔记已归档在 [`docs/plans/research/`](research/)（英文，含文件:行号、协议样例、实测数据、代码片段）：

- `arch.md`：公开/私有边界、hooks、hub/线程/聊天组件、集成设计 A/B/C、风险。
- `pidsh.md`：pi 1.10.0 / dsh 0.3.0-rc.2 的安装、RPC/ACP 协议、MCP、审批、认证/模型、会话、进程/内存实测、适配器设计。
- `bridge.md`：控制协议、身份解析、授权/存在/Stop/接管、工具桥方案对比、in-app HTTP MCP 详细设计、最小改动文件、测试。
- `resources.md`：已有资源机制、基线数据、杠杆全表、测量计划、源码索引。
- `chatui.md`：原生聊天 UI 规范、组件复用与缺失视图、线程类型/transcript schema、设置/交互细节、E2E 计划。
- `poc.md`：原型（每运行 HTTP MCP、pi/dsh 完整轮、审批/取消/恢复、RSS/时延）与证据清单。
- `real-turns.md`：真实模型两轮（pi：`tomcat-openai/ds/deepseek-flash`；dsh：`kimi-coding/kimi-for-coding`）的记录；含 `deepseek` key 401 的发现。
- `build.md`：构建验证（stock Debug 成功、App 启动验证、stock 引擎日志、环境缺口）与引擎/补丁/混合引擎分析。

原型的 mock MCP / 脚本化模型 / 驱动脚本与原始证据仍在 `/tmp/dew-research/poc`（约 5.6 MB，含 `run-evidence.sh`，可重跑）；如需长期保留可一并放进仓库（脚本目前写死了 `/tmp/dew-research/poc` 路径，搬迁需改几处 `DIR`）。

---

## 9. 实施状态

1. **P0/P1 已落地**：每运行 HTTP MCP、pi RPC/dsh ACP、原生 Hub/右栏聊天、流式 Markdown/思考/工具/审批/图片、持久线程与恢复均已接入；生产使用真实运行时，E2E 使用 fake runtime。
2. **P2 已落地**：Local agents 总开关、默认 agent/模型/思考/cwd/文件权限、审批与 pi 配置保留、Settings 搜索及 `dew settings` 的 `local-agents*` keys；会话隔离、私密工作区拒绝、取消/停止、删除清理与生命周期均已接线。
3. **P3 已落地安全子集**：内存压力采样、预算门控、内存档、休眠恢复、非关键启动延迟、首屏预算和关键页面保护已实现。渲染进程共享仅为显式 A/B 开关，默认关闭；无法保证进程级隔离的 SIGSTOP 方案没有启用。
4. **安全收尾**：审批按工具与参数身份匹配，配置变化才重建运行时，dsh 模型/思考通过 ACP session 设置，transcript 损坏保留只读备份，MCP close 后不能继续执行，agent 命令不能越过 private workspace/page 边界。
5. **保留到 P4**：页原地丢弃、隐藏 GPU/compositor、BFCache 档、Chromium idle pump/autoplay/extension lease/PA cache 调优，以及引擎内按页面 renderer 隔离与目标硬件 A/B 测量。
6. 原型的 mock 脚本与证据保留在 `/tmp/dew-research/poc`；详细研究笔记在 `docs/plans/research/`。
