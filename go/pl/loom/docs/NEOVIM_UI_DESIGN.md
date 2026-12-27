# Loom Neovim UI 设计

> 状态：Draft（Phase 1 已实现：渲染分层 + 编辑器联动 + Nerd Font 图标体系）  
> 日期：2026-09-05  
> 前置文档：SERVE_DESIGN.md（REST+SSE 协议权威规范）、VIM_UI_DESIGN.md（TUI vim 化交互语义；本文复用其决策，但两者属于不同前端：VIM_UI_DESIGN 改造 Bubble Tea TUI 内部交互，本文是独立的 Neovim 插件客户端）

## 1. 背景与动机

SERVE_DESIGN.md §3.1 确立了多端架构：loom 的所有前端（TUI / Web SPA / desktop / curl）都是 /v1/* REST+SSE 协议的**平权纯渲染客户端**，协议语义全部下沉在应用层（SessionService）。WebUI（internal/server/webui）走 HTTP+SSE；desktop（cmd/loom-desktop）把 server.Handler() 嵌进 webview。

本文定义第 4 个平权客户端：纯 Lua 编写的 Neovim 插件，直接对接 loom serve 的 REST+SSE 协议，不修改任何 Go 代码。

Neovim UI 不是第二个 WebUI，而是面向代码开发的前端。WebUI 面向通用聊天，Neovim UI 面向正在写代码的开发者，重点在于与编辑器的联动：把选区或文件上下文直接交给 agent、从 transcript 中的路径跳回编辑窗口、在编辑器内完成审批，全程停留在编辑态。动机如下：

1. 编辑态融合：vim 用户在编辑器内完成对话、审批和查看 diff，上下文切换成本最低；
2. 复用原生导航：gg / G / Ctrl+D / Ctrl+U、/、n / N、buffer 搜索全是 vim 原生能力——VIM_UI_DESIGN.md Phase 4/5 在 TUI 里模拟的浏览态，在 Neovim 里直接可用；
3. 原生 markdown 高亮：transcript buffer 设置 filetype=markdown 和 conceallevel=2 即可获得完整语法渲染，无需再维护 glamour 缓存。

## 2. 目标与非目标

### 2.1 目标

1. 纯 Lua 客户端：实现 REST（curl 一次性调用）+ SSE（curl -N 流式 job）两个传输层，完整复刻 webui/src/protocol/sse.ts 的重连、watchdog 与 resync 语义；
2. 协议正确性优先：首屏 "snapshot → SSE attach" 不重不漏；resync 只由 server.resync 帧或 instance 变化触发（客户端不查 sequence 连续性，见 §4.2）；model.response_completed 用 canonical 文本校正 lossy delta 草稿；
3. serve 生命周期托管：插件自动探测 127.0.0.1:7680 的 healthz，未存活则以子进程拉起 loom serve（可选保持常驻）；
4. vim 原生交互：transcript、composer、approval、sessions 四个 UI 单元全部以 buffer 和浮窗组织，复用 vim.ui.select，不引入重型依赖；
5. 零外部依赖：仅依赖 curl 与 nvim >= 0.10（vim.system、vim.json），不需要 plenary / telescope / nui；用户安装了 fzf-lua 或 telescope 时自动接管 vim.ui.select。

### 2.2 非目标

- 不实现 RPC 双向通道：approval 与 question 决议走 REST POST（与 WebUI 一致），不引入标准 SSE 之外的回传通道；
- 不内嵌 serve 进程内 Go 逻辑：与 desktop 的宿主托管 handler 模式不同，插件只走网络协议；单实例 flock（loom.lock）防止插件拉起的 serve 与已有 instance 冲突；
- Composer 不做 modal 编辑：延续 VIM_UI_DESIGN.md §2.2 的决策，输入域保持 insert-first，按 Esc 即退出回 transcript（normal 模式不再作为聊天输入的常规状态）；
- Phase 1 不做 workspace 文件树、@ 补全、git diff 面板、subagent 钻取、多 session 并存（见 §8 路线图）。

## 3. 总体架构

### 3.1 进程拓扑

```text
Neovim                                     loom serve（127.0.0.1:7680）
┌──────────────────────────────┐           ┌───────────────────────────┐
│ lua/loom/init.lua（setup）    │           │ internal/server（适配器#1） │
│  ├─ server.lua（探测/拉起）   │ ──job──▶  │  loom serve               │
│  ├─ http.lua（curl oneshot）  │ ──REST──▶ │  GET/POST /v1/*           │
│  ├─ sse.lua（curl -N 流）     │ ──SSE───▶ │  GET /v1/sessions/{id}/   │
│  ├─ events.lua（kind 分发）   │           │      events?after=<seq>   │
│  ├─ state.lua（会话状态机）   │           └───────────────────────────┘
│  └─ ui/*.lua（buffer/浮窗）   │
└──────────────────────────────┘
```

### 3.2 关键技术决策

| 决策点 | 选择 | 理由 |
|--------|------|------|
| HTTP 客户端 | vim.system / jobstart + curl | Neovim 无原生 streaming HTTP；curl -N --no-buffer 配合 stdout 回调是社区通用方案（CopilotChat / avante 同构），零 Lua 依赖 |
| SSE 解析 | 增量子字符串切分（\n 行缓冲 + 空行边界） | curl stdout 按 chunk 到达，必须容忍半包；按 id / event / data 字段组帧，注释行（: connected、: hb）走单独通道 |
| JSON | vim.json.decode（nvim >= 0.9），容忍空 body | 无第三方 JSON 库 |
| 认证 | 自动读 ~/.loom/sessions/serve.token（按 LOOM_HOME 定位），也可通过 config.server.token 显式覆盖 | 与 server 生成的 0600 文件语义一致，无需用户额外配置 |
| 布局 | 右侧 vsplit 承载 transcript，composer 是其底部 split（prompt buffer） | 与常见代码助手插件保持一致 |
| picker 承载 | vim.ui.select 承载 sessions / model / reasoning picker | 未装插件时使用原生 UI；装了 fzf-lua / telescope / dressing 自动切换为对应 picker，兼顾零依赖与扩展性 |
| 渲染分层 | blocks.lua（纯函数：状态 → lines + deco）→ transcript.lua（block 区间管理） | 渲染逻辑可单测；样式与 buffer 操作解耦 |
| markdown 渲染 | 助手正文保留原始 markdown，靠 filetype=markdown + conceallevel=2；reasoning 默认折叠为一行提示 | 不做 ANSI 转义 |
| 工具输出 | │ 前缀 + dim 行级高亮；run_cmd 风格 JSON 负载（stdout / stderr / exit_code）结构化拆分 | 避免代码围栏残留孤儿高亮与 JSON 原文糊屏 |
| 图标体系 | Nerd Font Font Awesome 段（hl.lua 集中维护 M.icons 表，可覆盖） | 角色/动作/状态语义清晰；不用 emoji（渲染宽度不稳定在代码编辑器里容易错位） |
| 事件分发 | events.lua 按 kind 分发，未知 kind 忽略（对齐 wire 协议契约 clause 2） | 保证协议平滑演进 |
| 等待反馈 | spinner.lua 用 uv timer 驱动帧动画 + 已耗时，tick 即重绘信号 | 区分卡死与正常推理 |

### 3.3 与 avante.nvim 的差距与定位

avante 是成熟的单端插件，Loom Neovim UI 是多端平权客户端——形态不同，但用户体感的可比项按现状对照如下：

| 能力 | avante | 本插件现状 | 计划 |
|------|--------|-----------|------|
| 选区上下文发送 | 支持 | 支持（:'<,'>LoomSend，含路径/行号/语言围栏） | - |
| 编辑器内 diff | 支持（inline suggestion） | 支持双入口：审批时刻 proposed 预览 + 自动批准后事后 before/after 铺屏（vim diffmode，任意端决议或手动 q 收敛） | 决议粒度细化到 hunk（Phase 3） |
| 代码块快速取用 | 支持 | 支持（gy 复制 / gi 插入编辑窗） | - |
| 历史消息渲染 | 支持 | 支持（history.lua 重放 snapshot.messages；仅限 idle 快照） | - |
| @ 文件提及补全 | 支持 | 支持（search API 补全 + 提交时展开 fenced 内容，winbar ctx 用量） | - |
| 会话内 token / 模式切换 | 支持 | 支持 token（occupancy / context_window）；暂不支持模式切换 | Phase 2 剩余 |
| 多客户端平权 / 断线续挂 / 审批多端先入 | 不支持（单端架构） | 协议级支持（与 TUI / WebUI 共享会话视图） | - |
| serve 托管与协议演进容忍 | N/A | 支持（auto_start / readyz / SSE reconnect / resync） | - |

## 4. 协议接入契约

客户端严格按 SERVE_DESIGN.md §5 执行，语义以该文档为准，本节只列接入序列与必须遵守的约束。

### 4.1 启动与首屏协议

```text
1. GET /healthz（免认证）               # server.lua
   └─ 失败且 auto_start → jobstart("loom serve --listen 127.0.0.1:7680")
      轮询 /readyz 至 startup_timeout_ms（默认 10s）
2. GET /v1/meta/version                 # 协议协商；protocol ≠ 1 → report error 并中止
3. POST /v1/sessions（{resume?} 或 {}）  # LoomNew / LoomSessions 恢复
4. GET /v1/sessions/{id}/snapshot       # 拿 event_seq 作为 cursor，重建 pending_requests 卡片
5. GET /v1/sessions/{id}/events?after={event_seq}   # 打开 SSE
```

第 4→5 步"补拉-订阅原子衔接"由 server 的 ReplayLog 保证（SERVE_DESIGN.md §4.5），客户端只需保证两步顺序。

### 4.2 断线重连与 resync

- 重连：curl job 终止（exit != 0 或 EOF）后按 1s→15s 指数退避重挂 SSE，cursor 取已应用的最大 sequence（after = max(seen)）；
- 客户端不做 sequence +1 连续性检查：sequence 是全局 broker 序号（跨会话共享、稀疏递增），+1 检查会把其他会话推进的序号误判成本会话丢帧而刷屏 resync。gap 判定是服务端 Replay.Since 的职责，不可挽回时服务端发送 server.resync 帧；
- chunk 解析：jobstart 每 chunk 的首个元素要接续上个 partial line（拼接后本 chunk 就要处理，丢弃它会丢行——尤其丢弃空分隔行会导致相邻帧合并）；最后一个元素是新的 partial，留待下次处理；
- instance 变化：首帧 : connected, instance=\<id\> 与上次不同 → 触发 resync（loomd 已重启）；
- server.resync / server.draining 事件：关闭 SSE，走 resync；帧 data 携带 reason（cursor_invalid / shutdown），通知文案透传真实原因；
- resync：GET snapshot → 清空动态块（pending 卡片、steer 徽标、流式草稿）→ 以新 event_seq 重挂 SSE。数据终态以 snapshot 为准（幂等）。

### 4.3 协议实现注意事项

1. model.text_delta 是 lossy 的：可见流式草稿仅作辅助渲染，model.response_completed.payload.text 到达时必须用 canonical 文本**整体替换**（SERVE_DESIGN.md §5.4）；
2. approval.requested / question.asked 是 ephemeral 的：断开重连后必须从 snapshot.pending_requests 重建卡片；
3. broker 对慢订阅者直接断连：心跳注释（: hb \<unix\>，15s）之外超过 30s 无数据且连接仍存活时，主动断开重连；
4. busy 时提交 prompt：server 返回 {steered:true, queue_len}（SSE 随后会收到 steer.queued / steer.injected）；UI 不得误报"已发送"，Phase 1 以 notify 提示；
5. turn.started.payload.prompt 是用户消息唯一权威来源（包含 steer 注入）；**用户消息块在 turn.started 时渲染，不在提交回执时本地 echo**，否则会在 steer/followup 场景下产生重复块。

### 4.4 API 最小面（Phase 1）

| 用途 | 端点 |
|------|------|
| 探测 / 协商 | GET /healthz、GET /readyz、GET /v1/meta/version |
| 会话 | GET /v1/sessions、POST /v1/sessions（新建/resume）、GET /v1/sessions/{id}/snapshot |
| turn | POST /v1/sessions/{id}/prompts、POST /v1/sessions/{id}/cancel |
| 审批 / 问答 | POST /v1/sessions/{id}/approvals/{approval_id}、POST /v1/sessions/{id}/questions/{question_id} |
| 事件 | GET /v1/sessions/{id}/events?after=（SSE） |

Phase 2 追加：/v1/meta/models、POST /v1/sessions/{id}/model、/reasoning、/compact。Phase 3 追加：/v1/workspaces/*（文件树、@ 补全、git diff）、/v1/artifacts、/maze、/feedback。

## 5. 插件结构

```text
go/pl/loom/neovim/
├── plugin/
│   └── loom.lua                # :Loom* 命令注册（guard vim.g.loaded_loom）
├── lua/loom/
│   ├── init.lua                # setup / 命令注册 / 客户端主入口
│   ├── config.lua              # 默认值合并（vim.tbl_deep_extend）
│   ├── server.lua              # healthz 探测、serve job 生命周期、token 解析
│   ├── http.lua                # curl 一次性请求 helper
│   ├── api.lua                 # typed REST 方法（§4.4 最小面）
│   ├── sse.lua                 # SSE job：帧解析、心跳、重连、resync 上报
│   ├── events.lua              # RuntimeEvent kind → state/ui 动作（分发层）
│   ├── state.lua               # 会话状态机：run 草稿、pending、事件水位
│   ├── util.lua                # notify / json / time helpers
│   ├── health.lua              # :checkhealth loom
│   └── ui/
│       ├── init.lua            # 布局编排（transcript + composer）
│       ├── hl.lua              # 高亮组统一定义（全 default，主题可覆盖）
│       ├── blocks.lua          # 纯函数渲染器：状态 → lines+deco（不触 buffer，可单测）
│       ├── transcript.lua      # 通用 block 管理（buffer/deco/follow/winbar/欢迎页）
│       ├── spinner.lua         # uv timer 驱动的等待动画（帧 + 已耗时）
│       ├── composer.lua        # prompt buffer 输入条（❯ 提示，<CR> 发送）
│       ├── approval.lua        # 审批卡 + 问答决议（vim.ui.select）
│       └── sessions.lua        # 会话列表 picker（vim.ui.select）
└── specs/                      # 单元测试（plenary.nvim，Phase 1 骨架后续补）
```

配置默认值位于 config.lua，用户通过 require("loom").setup({...}) 深合并：

```lua
{
  server = {
    url = "http://127.0.0.1:7680",
    auto_start = true,           -- 探测失败时自动 jobstart loom serve
    startup_timeout_ms = 10000,  -- 轮询 /readyz 上限
    loom_bin = "loom",           -- PATH 内可执行；可为绝对路径
    token = nil,                 -- 显式覆盖；nil 则从 token file 读取
    token_file = nil,            -- 默认 <LOOM_HOME|~/.loom>/sessions/serve.token
  },
  ui = {
    position = "right",          -- right | left（vsplit）
    width_ratio = 0.40,          -- transcript 占编辑器宽度比
    composer_height = 3,         -- prompt buffer 输入条
    max_tool_preview_lines = 20,
    max_tool_diff_lines = 40,
    reasoning_style = "hint",    -- hint（一行折叠提示）| full | hide
  },
  keymaps = {
    -- composer 是 prompt buffer：Insert/Normal 下 <CR> 发送，无需 submit 键位
    cancel = "<C-c>",            -- composer normal：取消当前 turn
    approve = "y",               -- 审批卡（transcript buffer-local）
    deny = "n",
  },
}
```

## 6. UI 设计

### 6.1 布局

```text
┌────────────────────────────────────┬──────────────────────────┐
│                                    │ ◐ loom · running · model │  winbar（pill 状态）
│   用户编辑区（原 buffer）           │ 🧑 你（pill bar）         │
│                                    │ ……                       │
│                                    │ 🤖 loom · model   ⠹ 3.2s │  run 头部（spinner）
│                                    │ 助手流式 markdown…       │
│                                    │ ● run_cmd  ls · 0.4s     │  工具条（区间级着色）
│                                    │ │ stdout 行（dim）       │
│                                    │ ⚠ 需要批准 — write_file  │  审批卡
│                                    ├──────────────────────────┤
│                                    │ loom · <CR> 发送 · <C-c> │  composer winbar（dim）
│                                    │ ❯ 输入（prompt buffer）   │
└────────────────────────────────────┴──────────────────────────┘
```

- :Loom 打开/聚焦；:LoomHide 收起（状态保留）；:LoomClose 关停会话 UI（serve 根据配置决定是否保持）。
- Transcript buffer：buftype=nofile filetype=markdown conceallevel=2（隐藏语法标记符）；modifiable 只在渲染时短暂置真。首启显示欢迎页，首个 turn.started 到来时经 clear_kind("welcome") 清除。
- Composer buffer：buftype=prompt，❯ 提示符；Insert/Normal 下 \<CR\> 发送，Normal 下 \<Esc\> 回到 transcript。

### 6.2 Transcript 渲染分层（blocks.lua / transcript.lua / spinner.lua）

- blocks.lua（纯函数渲染器）：状态 → lines + deco，不操作 buffer、可单测。deco 有两种形态：
  - 行级 {row, group, eol}：pill bar（hl_eol=true 整行填充）或 dim 整行；
  - 区间级 {row, col0, col1, group}：字节区间着色（工具图标、工具名、target、耗时各自上色）。
- transcript.lua（通用 block 管理）：只管 buffer 生命周期、block 行区间（extmark，right_gravity=false）、deco 区间铺设/清理、跟随滚动和 winbar；内容细节全部委托给 blocks。所有写操作经 with_modifiable 单点收口。
- spinner.lua（动画）：uv timer（100ms）驱动 braille 帧与已耗时；current() 对渲染层只读采样，tick 回调作为重绘信号。起停收敛在 events.lua 的 finish()（turn.finished / run.cancelled / runtime.fatal / request_failed 共用）。
- run block 重渲染策略：每个 turn 对应一个 run block，内容为 头部（spinner）+ reasoning（hint / full）+ canonical / draft 文本 + 该 turn 全部 tool 条目（按 call_id 索引）。任意事件（delta / tool.* / spinner tick / response_completed）都会触发 **run range 整段 set_lines 重渲染**：
  - 正确性直接：canonical 文本替换与 tool 交错都由整段覆盖处理；
  - 性能可控：只修改 run range，nvim 做增量重绘；preview 行数上限兜住极端尺寸。
- 工具正文不使用 markdown 代码围栏（反复重渲会留下孤儿围栏高亮）；run_cmd 风格的 JSON preview（{stdout, stderr, exit_code}）做结构化拆分呈现。
- Approval 卡片是**独立 block**（不参与 run range），决议后改为收敛行；approval.resolved payload 不带 tool_name，从请求阶段回放。
- turn.started：清欢迎页 → 追加 user block（payload.prompt）+ 新 run block + 启动 spinner；turn.finished：停 spinner、补 error 尾注。

### 6.3 审批与问答（approval.lua）

- approval.requested → 追加 approval block：warn pill 头 + target / risk / description / arguments（dim）；同时 vim.notify 提示，winbar 转为 awaiting_approval。
- 决议：transcript buffer-local 的 y / n → POST /v1/sessions/{id}/approvals/{approval_id}，负载为 {call_id, args_hash, decision, client:"nvim"}；server 广播 approval.resolved 后所有端卡片收敛（多客户端先到先得，语义见 SERVE_DESIGN.md §4.6）。
- 快照恢复：snapshot.pending_requests 中 kind=="approval" 重建卡片；kind=="question" 以 vim.ui.select(options) 答复，选定后发送 POST .../questions/{id} {selected}，按 Esc 发送 {skipped=true}。
- Question 互动性强，暂不做独立卡片，直接用 vim.ui.select；Phase 2 再落专用卡片。

### 6.4 Composer（composer.lua）

- prompt buffer（prompt_setprompt("❯ ") + prompt_setcallback）；Insert/Normal 下 \<CR\> 发送；Normal 下 \<Esc\> 切回 transcript；Normal 下 \<C-c\> 触发 POST /cancel。
- @ 文件提及：输入 @ 后由 TextChangedI 触发 GET /v1/workspaces/{id}/files/search?q=，通过 vim.fn.complete 弹出补全浮窗（用代际号防乱序）；@ 紧邻前一个字符为路径或字母字符（如 pwd@host）时不触发。提交时扫描 @path token、逐个 GET /file 读取，以带语言标记的代码围栏附在 prompt 末尾的"引用文件："段落中，原文 @path 保留不变。无 workspace_id 时静默降级。
- 提交动作：trim(全文) → 展开提及 → POST /prompts；buffer 由 prompt 语义自动清空。steered 时 notify 提示"已入队"；失败时按 error.code notify 文案。
- 用户消息渲染由 turn.started 事件权威完成（§4.3 第 5 条）。

### 6.5 Sessions picker（sessions.lua）

:LoomSessions → GET /v1/sessions?limit=50 → vim.ui.select({id, title, state, updated_at, turn_count}) → POST /v1/sessions {resume:id} → 回到 §4.1 第 4 步挂接。vim.ui.select 作为扩展点，安装 fzf-lua 或 telescope 后自动升级交互体验。

### 6.6 编辑器联动（context.lua / diffview.lua）

对应 §1 的编辑器联动设计：

- :'<,'>LoomSend [说明]（usercommand，range=true）：visual 选区拼装为"说明 + 上下文 path:l1-l2 + 对应语言的代码围栏"作为 prompt；没有活跃会话时暂存并在 attach 完成后自动发送（pending_send）。不带范围时等同普通提问。
- 编辑器内 diff（diffview.lua）：真实 buffer + loom-diff:// scratch 成对打开 vim 原生 diffmode（复用 vim 自带的同步滚动与折叠），scratch 侧按 q 关闭，任意时刻 resync 全部清理（易失态）。两个入口共享同一 open_pair 引擎：
  - 审批时刻：approval.requested 且工具为 write / edit 且带 arguments → 左侧 :edit 现状 / 右侧 proposed scratch（新文本由客户端按 arguments 构造：write 取 content，edit 做 old_string→new_string 替换）。任意端收到 approval.resolved 时自动收敛。
  - 事后时刻（自动批准路径的主反馈）：tool.prepared 为 write / edit 时快照旧文本（执行前磁盘未动），tool.completed 成功后 → 左侧 before 快照 scratch / 右侧最新文件（:edit 触发 reload），同一 path 只保留最新一组视图。受 ui.diff_after_edit（默认 true）开关控制。
  - 旧文本优先读已加载 buffer（反映用户当前编辑态）；相对路径以 snapshot.workspace_root 为准（getcwd() 兜底）；目标 buffer 有未保存修改时跳过展示并告警（E37 前置检查，不动用户未保存数据）。
- transcript \<CR\>：打开光标下的文件——优先 expand("\<cfile\>")（绝对/相对路径），退化解析行内 path:line；目标窗口为 tab 中第一个 buftype=="" 的编辑窗口。
- gy / gi（代码块取回）：光标位于 markdown 代码围栏内时，gy 复制块体到无名寄存器，gi 沿行插入编辑窗口光标下方；围栏判定采用"上方最近围栏之前的围栏成对闭合"奇偶法，嵌套围栏不会误剖。
- 后续方向（Phase 2/3 深化）：@ 文件补全走 workspace API、diagnostics 上下文、code action 类快捷指令（explain / fix / test）、hunk 粒度审批。

### 6.7 历史重放与用量（history.lua）

- attach / resync 拿到 snapshot 后：state == "idle" 时将 snap.messages 全量重放为 transcript 块（user → 普通 user 块；assistant → blocks.history_assistant：pill 头标注"· 历史"、reasoning 折叠 hint、正文、tool_call / result 按 call_id 配对的状态行、interrupted 尾注）。
- 渲染纪律：idle 快照的水位处于 turn 边界，SSE after=event_seq 续传不会重播这些事件，历史块与后续 live 块严格衔接；running 态不重放（交由 live 事件流补齐），避免双写。
- winbar 追加 ctx {occupancy}/{context_window}（attach / resync 时刷新）。

## 7. serve 进程管理与健康检查

### 7.1 生命周期（server.lua / init.lua）

- M.attach() 是主入口：healthz 通过则直接连接；未通过且 auto_start 开启时执行 vim.fn.jobstart("loom serve --listen <host:port>")，每 300ms 轮询 readyz 直至超时；超时则 notify 报错。
- VimLeavePre autocmd：由插件拉起的 serve 在退出时调用 jobstop()，除非 config.server.keep_alive = true（desktop 或其他客户端可能共用）。
- token 解析优先级：config.server.token > \<loom_home\>/sessions/serve.token（0600 文件，readfile 第一行 trim）。

### 7.2 :checkhealth loom（health.lua）

- nvim 版本 >= 0.10（vim.system、vim.json）；
- curl 可执行（支持 -sS -N）；
- server 可达（healthz）、token 可读、协议版本 = 1；
- loom 二进制可执行（仅当 auto_start 开启）。检测结果以 vim.health.ok / warn / error 结构输出。

## 8. 阶段路线图

| Phase | 目标 | 依赖 | 状态 |
|-------|------|------|------|
| 1（MVP） | 骨架：§4 全协议接入；渲染分层（blocks / spinner / transcript）；prompt composer；approval / question；sessions picker；checkhealth；欢迎页；编辑器联动（选区发送、\<CR\> 文件跳转、diffmode 审批、代码块取回）；Nerd Font 图标体系 | 无 | 已实现 |
| 2 | ~~transcript 历史渲染~~（已提前：history.lua）；~~token 用量~~（已提前：winbar ctx）；~~@ 文件提及~~（已提前自 Phase 3：composer search 补全 + 提交展开）；模型/推理档切换；question 专用卡；ask_user / plan.updated 渲染；steer / followup 徽标队列；UDS 支持 | Phase 1 | 部分已实现 |
| 3 | workspace 文件树、@ 文件补全、git diff 面板；subagent 钻取视图；artifact 图片查看（vim.ui.open 拉流）；多 session 并存（每 session 一个 tab） | Phase 2 | 方向已定 |

非路线图：主题化（跟随 colorscheme 即可）、鼠标交互专属设计、移动端等。

## 9. 测试策略

- lua 单元测试（specs/，busted 风格，依赖 plenary.nvim 运行）：
  - sse.lua 帧解析：半包、多帧、id / event / data、注释行、心跳；gap 检测、instance 变化；
  - api.lua：curl 参数构造、错误模型（401 / 409 typed error）映射；**空 body 必须编码为 {} 而非 []**（规避 vim.json.encode({}) 陷阱，使用 vim.empty_dict()）；
  - blocks.lua：各构造器的 lines / deco 快照断言；run_cmd JSON preview 拆分；截断逻辑；区间级 deco 的 byte 偏移；
  - state.lua：事件序列应用（text_delta → response_completed 校正、tool.* 配对、pending 卡片生命周期）；
  - transcript.lua：block 增删、run range 重渲染、follow 滚动、clear_kind("welcome")。
- headless 冒烟：nvim --headless -S \<script\> 驱动一轮完整事件流（已验证欢迎页 / spinner / tool JSON 拆分 / 审批卡 / winbar / deco 结构）。注意 headless 下大量 print 到 TTY 会触发内置分页器挂起，**测试输出一律落盘读回**。
- e2e 集成测试（Go 侧，与 e2e/harness 同构）：启动 Go 实现的 fake SSE/REST server（或真实 loom serve + internal/fakes provider），由 nvim --headless 驱动完整流程（连接 → submit → streaming → approval → resync），以 Bazel sh_test 封装。
- 协议正确性由单测锁死：instance 变化与 server.resync 两条 resync 路径、稀疏序号不误报、chunk 跨断行完整重组，每次重刷后 transcript 与 snapshot 严格一致。

## 10. 开放问题

1. Composer 多行 / 图片粘贴：prompt buffer 仅支持单行提交（Enter 即提交）；多行需要改键位或退回普通 buffer 方案；图片经 POST /prompts {images:[artifact refs]} 发送需要先具备 artifact 上传通道。均不在本期范围内。
2. 多 session 并存（Phase 3）：当前骨架为单 session 状态机，需要按 session 隔离 messages / blocks 并以 tab 承载。在此之前如需并行，可开多个 Neovim 实例。
3. ~~审批卡 diff 预览~~（已实现）：diffview.lua 用 vim diffmode 在编辑窗口分 proposed / before scratch（审批 + 事后双入口），见 §6.6。下一个开放点是 hunk 粒度决议。
4. serve 不在本地（UDS、远程）：curl 对 UDS 支持良好（--unix-socket），Phase 2 顺带支持；远程（TLS 真鉴权）沿用 SERVE_DESIGN.md §1.1 的遗留决策，不在本期。
5. nvim 版本底线：锁定 >= 0.10（vim.system）；若要向下兼容 0.9，需回退到 jobstart 逐块拼接 stdout 的 REST 封装，Phase 1 不投入。
