# BROWSER_DESIGN — loom 浏览器能力：GUI 打开通道与 agent 自主网页浏览

> 状态：已实现（browser 工具与 run_cmd / exec_session 的 needs_gui_open 通道已落地；原 Draft v3 起移除 open_in_browser 工具，通道收敛为两条）
> 关联：PERMISSION_DESIGN.md（三层信任梯度、grant 机制、域名规则）、DESKTOP_DESIGN.md、SERVE_DESIGN.md
> 变更：v2 修复独立审查发现的 2 个 Blocker 与 8 个 Major；v3 按 review 决策砍掉 open_in_browser（原 M2），模型展示页面的诉求由 M1 的 needs_gui_open 通道覆盖。详见 §9 审查记录。

## 1. 背景与问题

当前存在两个真实痛点，对应两类不同的能力缺口：

1. 沙箱内 open 不可用（隐式调用）。大量 CLI 会在内部调用 open 打开 URL（如 gh browse、npm docs、dev server 的 "open in browser"、OAuth 回调引导等）。这些命令经 run_cmd / exec_session 在 Seatbelt 沙箱内执行，profile 为 (deny default) 且未放行任何 mach-lookup 或 appleevent，open 必然失败。实测（macOS，2026-08-10，对照实验见 §4.1）：基线 profile 下执行 open -g https://example.com 报 kLSExecutableIncorrectFormat。当前的绕行方式是通过 require_escalated 将整条命令移出沙箱（R3 逐次审批），爆炸半径远大于“打开一个 URL”。
2. agent 无法“看”网页（显式浏览）。web_fetch 只获取静态 HTML，web_search 只做检索；面对 JS 渲染的页面或需要感知样式与布局的场景（前端联调、“看看这个页面样式对不对”、对本地 dev server 做视觉验证），agent 完全失明。agent 需要一条能提供截图（视觉）与结构快照（可操作）的浏览通道。

两个问题的共同点是：浏览器是用户机器上最重要的外部能力之一，而 loom 目前既没有展示通道，也没有感知通道。

## 2. 设计目标 / 非目标

### 2.1 目标

- G1 两条通道各管一段，语义互补不重叠：
  - 沙箱 GUI 开口：命令隐式内部调用 open 时能正常工作（兼容场景）；模型显式向用户展示页面时也走这条通道（run_cmd open \<url\> + needs_gui_open），不单设展示工具。
  - browser 工具：agent 自主浏览网页（自动化场景），提供截图与结构快照双通道感知。
- G2 复用权限体系的机制与语义：能力授予走 ExecGrant / RuleGrant 扩展（与 NetworkFull / WritablePaths 同构），URL 门控复用域名规则语义（PERMISSION_DESIGN M3-lite）。（v2 修正）“复用”并非零改动：域名评估目前按工具名 web_fetch 硬编码分发，需要一次小重构把 URL 评估泛化（§5.3），工作量如实计入。
- G3 能力最小化：GUI 开口只在命令声明或规则授予时开启，不进默认 profile；browser 工具使用临时 profile，与用户浏览器登录态完全隔离；browser 的 URL 入口强制限制为 http/https（§5.2）。
- G4 平台现实：GUI 开口仅在 darwin 落地（open 是 macOS 机制）；browser 工具跨平台（依赖外部 Chrome）；Linux 沙箱维持 fail-closed 现状。

### 2.2 非目标

- 不单设“打开 URL 给用户看”的内置工具（v3 决策）：open_in_browser 类工具的展示诉求由 M1 的声明式开口覆盖（模型调用 run_cmd 执行 open 并附带 needs_gui_open 声明），少维护一个工具面。
- 不内置或下发 Chromium 二进制（控制 bazel external 体积与缓存成本），M3 依赖系统 Chrome 探测；自带二进制的可行性留待后续评估。
- browser 工具初版不含 evaluate（页面上下文执行任意 JS），不含多 tab 管理，不含文件下载与上传。
- 不改动 web_fetch / web_search 的既有语义；readability 正文提取不属于本设计（纯内容获取有更轻的路径，本设计解决的是感知与操作）。
- Linux / Windows 的 GUI 打开（xdg-open 等）仅保留接口形状，不承诺实现。

## 3. 核心概念：两条通道的分工

| 通道 | 触发方 | 执行位置 | 感知能力 | 权限语义 |
| --- | --- | --- | --- | --- |
| 沙箱 GUI 开口（M1） | 命令内部隐式调用 open；或模型显式 run_cmd open \<url\> + needs_gui_open | 沙箱内，profile 按需放行 | 无——内容对 agent 不可见 | grant gui_open（L1），声明式，任何模式都需审批（§4.2） |
| browser（M3） | 模型显式调用 | 主进程管理 headless Chrome 子进程（不经 Runner） | 截图（视觉）+ AX 快照（结构） | 按 action 分级风险 + 域名规则（导航入口，§5.2 / §5.3） |

分工即语义边界：M1 驱动**用户的**浏览器（用于展示与兼容，agent 无法读取内容），browser 是 **agent 的**浏览器（用于操作与感知）。工具 description 与 run_cmd 引导语各自强化这一区分。

## 4. M1：沙箱 GUI 开口（darwin）

### 4.1 实测规则集（2026-08-10 对照实验）

在 loom 现行 profile 基础上逐步放宽，执行 open -g https://example.com 的结果如下：

| 实验 | 增量规则 | 结果 |
| --- | --- | --- |
| 基线 | 无 | 失败：kLSExecutableIncorrectFormat（LaunchServices 查询不到 URL 绑定） |
| +LS 三件套 | mach-lookup：com.apple.coreservices.launchservicesd、com.apple.lsd.mapdb、com.apple.lsd.modifydb | 失败：procNotFound（能解析目标应用，Apple Event 发不出） |
| +AE 两件套 | 再加 mach-lookup：com.apple.coreservices.appleevents + (allow appleevent-send) | 成功打开 |
| 收窄验证 | 去掉 com.apple.dock.server | 成功（不需要该服务） |

最小规则集共 5 条：

```
(allow mach-lookup (global-name "com.apple.coreservices.launchservicesd"))
(allow mach-lookup (global-name "com.apple.lsd.mapdb"))
(allow mach-lookup (global-name "com.apple.lsd.modifydb"))
(allow mach-lookup (global-name "com.apple.coreservices.appleevents"))
(allow appleevent-send)
```

### 4.2 授予模型：声明式，但比 needs_network 更保守

GUI 开口不默认进 profile（appleevent-send 的攻击面见 §6.1），沿用既有能力授予链路，但在审批模式语义上刻意与 needs_network 区分（v2 修正，审查 M5）：

- ExecGrant 扩展：domain 层 ExecGrant 新增 GUIOpen bool；permission 层 RuleGrant（rules.go）新增 gui_open。（v2 修正命名，审查 M12：permission 层实际类型名是 RuleGrant，代码库中无 CapabilityGrant。）
- 规则 schema：grant 新增 "gui_open": true，校验与层级约束和 network / write 完全一致（仅用户层可携带；项目层剥离；builtin 层视为构建期 bug）。
- run_cmd 参数：新增可选参数 needs_gui_open: bool。模型在沙箱内调用 open 失败重试时声明所需能力，而非直接提权；模型主动向用户展示页面时同样走此通道（run_cmd + open + needs_gui_open）。
- 审批模式语义（关键差异）：needs_network 在 danger-only / never 模式下静默放网，理由是“凭证路径仍不可读、无 exfiltration 增量”；该论证对 appleevent-send 不成立（见 §6.1 的 TCC 归因分析）。因此 gui_open 声明在 on-request 下触发 ask（never 模式 deny 并附绕行指引；danger-only 按声明放行——该模式只拦明确危险操作），用户层规则文件是其余模式的免审批途径。模型声明本身绝不直接换取能力，§6.3 的“模型无法自授”不变量在所有模式下均成立。
- exec_session 同步覆盖（v2 新增，审查 M7）：dev server（vite / webpack / react-scripts 启动时自动调用 open）是 M1 最有价值的场景，而这类长驻进程跑在 exec_session 里——exec_session 的 schema 目前连 needs_network 都没有。M1 范围显式包含为 exec_session 增加 needs_gui_open 参数（其 grant 映射点已有先例，改动小），避免长驻进程只能靠手写规则文件。
- 执行层：SeatbeltSandbox 新增 allowGUIOpen 选项，widenSandbox 克隆时并入；grant.GUIOpen 为真时在 profile 中追加 §4.1 五条规则。Linux 上 widenSandbox 对非 Seatbelt 沙箱本就走“加宽为空操作”路径，保持 fail-closed。
- 失败引导：run_cmd 的沙箱失败 Note 增加 GUI 签名识别——stderr 含 \_LS / NSOSStatusErrorDomain / AppleEvent 字样时提示“GUI 打开类失败 → needs_gui_open 重试”。（v2 注意，审查 N14）新签名必须排在既有 "operation not permitted" 网络签名之前，否则 AE 发送被拒的 errAEEventNotPermitted 会被误分类为网络引导。

### 4.3 grant 管道完整 touch-point 清单（v2 新增，审查 M8a）

GUIOpen 字段不是加进 struct 就能生效——grant 的联合、比较与摘要点散落各处，漏掉任何一处 union 点，组合命令的 gui_open 就会被静默丢弃。实现清单：

- ExecGrant.IsZero / ExecGrant.Summary（domain/permission.go——审批 UI 的 grant 展示消费 Summary）
- RuleGrant 加载校验（rules.go：仅用户层、与 unsandboxed 互斥等）
- execGrantsEqual（规则匹配相等性）、MatchAll 的 grant 并集、shell 脚本逐子命令 grant union（decider.go）
- AllowGrantCovers（声明能力与规则 grant 的覆盖判定）
- DeriveRememberGrant（"allow always" 记忆的 grant 推导，rule_approver.go）
- widenSandbox + SeatbeltSandbox.profile（执行层开口）
- （v2 新增，审查 M9）DangerDecider 的 ask 盖章：现有实现对命中危险清单的调用只在 Escalated 时盖 Unsandboxed grant——needs_network 命令被危险屏拦下、用户批准 ask 后仍在无网络的沙箱里执行，形成“批了但没给能力”的失败循环。这是既有缝隙，M1 顺手修复：DangerDecider 对声明能力（network / gui_open）统一盖章，避免 needs_gui_open 复制同一个 bug。

### 4.4 已知边界（明示）

- TCC 自动化授权：沙箱内进程首次向某应用发 Apple Event，macOS 会弹出“允许 X 控制 Y”系统授权框，这是系统行为，无法也不应绕过；用户拒绝后 open 报错原样回传。（v2 补充，审查 M5）TCC 按 responsible process 归因：沙箱子进程的 Apple Event 大概率归到 **loom 本体**——用户给 loom 授权一次“控制 Safari”后，后续获得 gui_open 的命令驱动该 App 不再弹系统级提示。这正是 §4.2 要求审批的原因：loom 层面的审批是 TCC 之后的第二道闸。
- global-name 属于私有接口：四个 mach 服务名无 ABI 承诺，macOS 大版本升级可能改名或拆分。失败兜底链不变（提示 escalate），并在 runner_seatbelt_test.go 增加实测用例（调用 open 探测一个 URL，失败即报），升级 macOS 后运行测试即可发现。
- 不做自动检测：M1 不在 shell_analyze 里自动识别“命令会调 open”（第三方 CLI 常把 open 藏在二进制内部，静态分析看不到）。声明式授予配合失败引导已经够用；自动检测列为 M4 评估项。

## 5. M3：browser 工具（headless Chrome）

### 5.0 前置决策：为什么自研而不是挂 playwright-mcp（v2 新增，审查意见）

loom 已有完整的 MCP 管理面，playwright-mcp 现成提供 browser 能力，且 §8 将其列为 ref 交互范式的参照实现——必须正面回答为什么不直接接入它。自研的增量价值有三点：

1. 域名级门控：MCP 工具的审批粒度是工具名整体（allow 一次 browser_navigate 即全网放行）；自研可以把导航入口接进域名规则集，与 web_fetch 共用同一套审批与记忆语义。这是安全模型的实质差异。
2. artifact / inline 截图集成：截图走 ArtifactStore + 内联图像部分（§5.4），用户可见、模型可复审；MCP 通道回传图像没有这一约定。
3. 生命周期与回收可控：浏览器进程、临时 profile 与超时治理均在自有代码中可控管理（§5.5），而 MCP server 的进程生命周期不受 loom 控制。

代价是 snapshot ref 交互层需要自研（chromedp 只暴露裸 CDP Accessibility API，playwright-mcp 该层有数千行代码）——因此 M3 拆成两个子里程碑（§7）。若评审认为域名门控的价值不足以抵回自研成本，M3 整体可降级为“文档化推荐 playwright-mcp MCP 配置”，本设计其余部分不受影响。

### 5.1 选型

chromedp（纯 Go、无 cgo、CDP 直连、bazel / gazelle 友好）+ 系统 Chrome 探测。探测序列：darwin 按 /Applications/Google Chrome.app → Chromium → Edge 顺序查找；linux 按 google-chrome → chromium → chromium-browser 查找。找不到时工具返回明确指引（“未检测到 Chrome，安装后重试”），不静默降级。playwright-go 依赖 node 驱动，rod 与 chromedp 能力等价但社区生态略薄——初版选择 chromedp。

（v3 修正，2026-08）CDP 客户端由 chromedp 迁移至 go-rod：chromedp 的 context 即执行器模型（首次 Run 的 ctx 绑定进程生死、超时需手工包裹）在实践中带来持续维护负担；go-rod 的显式 Browser / Page 对象、链式 Timeout、launcher 内建浏览器探测与 leakless 进程回收在同等 CDP 能力下显著降低了生命周期代码复杂度。对外行为（工具 schema、ref 交互、stealth 硬化、远程 cdp_url 模式）保持不变，e2e 套件原样通过。

浏览器不进 Runner / Seatbelt：Chrome 的 helper 进程群（GPU / renderer / network service）在 (deny default) 下无法启动，且 CDP 本身依赖 loopback WebSocket。浏览器由主进程直接管理子进程，与 M1 的 Runner 路径无关。启动参数包括 --headless=new、--disable-gpu、--user-data-dir=\<os.MkdirTemp\>（临时 profile，与用户浏览器的 cookie 和登录态完全隔离）、--no-first-run、窗口 1280×800（可配）。

### 5.2 工具形态

单工具 browser，由 action 枚举驱动：

| action | 参数 | 风险级 | 返回 | 说明 |
| --- | --- | --- | --- | --- |
| navigate | url | **R3** | 最终 URL（含 redirect 后 host）、标题、状态码 | 强制 http/https + host 过域名规则 |
| snapshot | — | R2 | AX 树文本序列化，交互元素带 ref 编号 | token 友好的结构视图，截断策略见 §5.4 |
| screenshot | full_page? | R2 | artifact ref + inline 图像（复用 maxInlineImageBytes 约定） | 视觉与样式感知主通道 |
| click | ref | R2 | 新页面摘要 | ref 来自最近一次 snapshot |
| type | ref, text, submit? | **R3** | 新页面摘要 | 向页面注入数据，与 navigate 同级 |
| scroll | direction, amount? | R2 | 新页面摘要 | |
| close | — | R2 | — | 显式回收；idle 超时自动回收（§5.5） |

设计决策：

- 按 action 分级风险（v2 新增，审查 M4）：在 Prepare 阶段按 action 覆盖 risk，已有先例（run_cmd 的 riskForArgs 对 escalated 调用提级）。如果不分级，browser 整体为 R3，click / scroll / snapshot 每次调用都会在 on-request 模式下弹审批；域名记忆只覆盖 navigate，工具级 "allow always" 又不满足 tool-name 记忆的固定爆炸半径门槛——审批风暴会让工具难以使用。分级后，读与浏览操作（snapshot / screenshot / scroll / click）为 R2 免审批，写与导航操作（navigate / type）为 R3 走域名规则与审批。
- URL / scheme 门控（v2 修正，审查 B1，安全红线）：navigate 强制 http/https 白名单。file://、chrome://、data:、view-source: 一律拒绝——headless Chrome 以用户身份运行，navigate("file:///Users/x/.aws/credentials") 加 snapshot 会把沙箱 sensitiveReadDenies 重点防护的凭证文件直接读进模型上下文，绕过整个权限体系。本地静态页面预览需求（workspace 内的 file:// 页面）如确需支持，单列为独立能力后续评估，不进初版。
- 交互目标是 snapshot 分配的 ref 序号，而非 CSS selector（playwright-mcp 风格）：模型手写 selector 脆弱且易注入，ref 绑定“最近一次快照看到的页面”，陈旧 ref（页面已变）直接报错并要求重新 snapshot。
- evaluate 不进初版：在页面上下文执行模型生成的 JS 等价于把页面数据与同源请求能力完全交给模型，风险收益不成比例；列入 M4 评估。
- ConcurrentSafe() = false：单个 browser 实例有状态；跨 session 并发的处理见 §5.5。
- 注册策略：主 agent 独占（子代理注册表不含，同 generate_image）；通过配置节 browser.enabled 控制（默认 false——因引入外部进程依赖采用 opt-in；未启用时不注册，模型不可见）。（v2 补充，审查 M11）配置热重载参照 image 节先例归为 restart 级，classifyConfigChanges 需新增 browser 节条目，避免热改配置静默不生效。

### 5.3 域名评估泛化重构（v2 新增，审查 B2；v3 起归入 M3a）

v1 假设“URL 门控零新增机制”，审查证实不成立：域名评估目前按硬编码工具名 web_fetch 与顶层 {"url":...} 参数形状分发——RuleDecider / SessionDecider / BaselineDecider 的 web_fetch 特例、RuleApprover.RememberCall / ApprovalRulePreview、ParseWebFetchHost 都只解析顶层 url。browser 的参数是 {"action":"navigate","url":...}，在现状下根本不会进入域名评估。

修复方案（仿照 ExecRequest 的 M17 先例——该设计正是为了解除工具名耦合）：

- domain.PreparedCall 增加强类型字段 URLRequest{Host string}，由工具在 Prepare 期填充并纳入签名覆盖（与刻意留在签名外的 Grant 相反，URL 属于模型输入，必须防篡改）。
- web_fetch（顶层 url）与 browser（action=navigate 时的 url）各自填充该字段；decider 链与 approver 改判 URLRequest 字段，不再按工具名做 ad-hoc 参数解析。
- 无 URLRequest 的调用行为逐字节不变（G5 兼容）。

这是一次小重构（涉及 permission、app 审批层及两处工具），工作量计入 M3a。

### 5.4 输出预算与降级

- snapshot：AX 树序列化后按 rune 上限截断（初版 8K runes，超出部分省略并标注“已截断，用 scroll/缩小范围”）；巨型页面退化为可视视口部分。
- screenshot：PNG 超过 maxInlineImageBytes（3.5MB）时只落 artifact 不内联（与 generate_image 约定一致）。
- 每个 action 设独立超时（navigate 默认 30s，其余 10s），超时返回部分状态与明确错误，不留悬挂 goroutine。
- 无头渲染差异：少数站点对 headless 有反爬差异（返回不同 DOM），如实回传，初版不伪装 UA；反爬对抗不在目标范围内。

### 5.5 生命周期与回收（v2 重写，审查 M6 / M10）

v1 假设“per session 懒启动、session 关闭时 kill”，审查证实不成立：loom session 没有 close 事件（DeleteSession 只删持久化数据，TUI 里 session 只是被切换或搁置），且 serve 模式下同一 workspace 的多个 session 共享同一个工具实例。实际机制如下：

- 实例键控：browser 实例按 LOOM_SESSION_ID（turn ctx 已注入，工具可经 SessionEnvFromContext 读取）键控管理；每个实例一把互斥锁，跨 session 并发驱动不同实例，同 session 内串行执行。ConcurrentSafe()=false 管 turn 内批处理，实例锁管跨 session 并发。
- 回收：仿照 exsession.Manager 的 idle-TTL reaper 模式——browser 实例 30 分钟无活动自动 kill 并删除临时 profile；workspace 级 Bootstrap.Close 兜底全量回收。
- “父亡子随”修正（v2 修正，审查 M10）：macOS 没有 PR_SET_PDEATHSIG，loom 被 SIGKILL 时 chromedp 的 cancel 链无法触发，会残留 Chrome 孤儿进程与临时 profile。缓解手段：临时目录名带 loom 标记与时间戳，browser 工具初始化时清扫自己创建且对应进程已退出的陈旧目录；§6.3 不变量表相应改为“孤儿有界回收”，不承诺强父亡子随。（v3 补充）迁移 go-rod 后，其 launcher 的 leakless 守卫进程在父进程被 SIGKILL 时也能回收 Chrome，该问题在本地启动模式下已从结构上消除；远程 cdp_url 模式不涉及本机进程。

## 6. 安全分析

### 6.1 M1 GUI 开口的攻击面（明示）

(allow appleevent-send) 授予的不只是“打开 URL”：沙箱内进程可以向任意正在运行的应用发送 Apple Event（如 osascript -e 'tell app "Safari" to ...'）。现实缓解：macOS 对自动化事件有 TCC 逐应用授权（首次必弹窗）；浏览器的 do JavaScript 默认关闭。TCC 归因（v2 补充）：事件按 responsible process 大概率归到 loom 本体——用户授权一次“loom 控制 Safari”后，系统层面不再逐次提示，因此 loom 自己的审批（§4.2 要求审批）是必须保留的第二道闸，不能像 needs_network 那样静默放行。残余风险的接受依据：grant 仅来自用户规则文件或逐次交互批准，模型声明只触发审批、不直接获得能力。

### 6.2 browser 工具的威胁模型（明示）

1. 提示注入（最主要风险）：网页内容属于不可信输入，snapshot 与截图进入上下文后可能包含针对模型的注入指令，构成典型的 Lethal Trifecta（不可信内容 + 工具能力）。缓解手段：域名规则约束入口；工具输出 header 固定标注“以下为不可信网页内容”；不提供 evaluate 且强制 http/https 白名单，收窄页面到宿主的能力面。该风险无银弹，在此明示。
2. redirect / 点击逃逸：入口域名放行后，服务端 redirect 或模型 click 页面上的外链（v2 补充，审查 M13：click 驱动的跨域导航与 redirect 效果等同，且处于“已批准页面”语义内）都会把外站内容引入上下文。缓解手段：navigate / click 后输出标注最终 host 供模型与用户察觉；彻底收敛需要本地代理（PERMISSION_DESIGN M3），不在本期范围。
3. localhost 浏览：访问 loopback dev server 是核心场景，予以放行；副作用是恶意页面可经 browser 探测内网或本机服务（类似 CSRF）——临时 profile 无 cookie，爆炸半径限于无鉴权服务，接受并明示。
4. 凭证隔离：临时 profile 保证用户登录态不进入 agent 视野，这是与“驱动用户日常浏览器”方案的本质安全差异。

### 6.3 不变量汇总

| 不变量 | 机制 |
| --- | --- |
| 模型无法自授 GUI / 浏览能力 | gui_open 所有模式均审批（§4.2）；规则仅用户层；browser.enabled 属于部署配置 |
| 沙箱凭证防护不被 browser 旁路 | navigate 强制 http/https，拒绝 file://（§5.2） |
| 用户浏览器登录态不进 agent | browser 工具使用独立临时 profile；M1 通道只展示不读回 |
| 域名审批语义单一来源 | 两条 URL 通道共用 URLRequest + 域名规则集 + remembered.json domains 节（§5.3） |
| 浏览器进程回收有界 | idle-TTL reaper + Bootstrap.Close + 陈旧临时目录清扫（§5.5；macOS 无强父亡子随，不承诺） |

## 7. 里程碑

### M1（darwin）
Seatbelt GUI 开口：ExecGrant.GUIOpen + RuleGrant.gui_open + run_cmd / exec_session 的 needs_gui_open + profile 五条规则 + 失败引导 Note（含签名排序）+ §4.3 全部 touch-point + DangerDecider 能力盖章修复 + seatbelt 实测用例。

### M3a
browser 工具最小可用集：chromedp + 系统 Chrome 探测、browser.enabled 配置（含热重载分类）、生命周期管理（§5.5）、URL 评估泛化重构（URLRequest，§5.3，web_fetch 同步迁移）、navigate（scheme 白名单 + 域名门控）+ screenshot（artifact / inline）+ scroll + close。此里程碑已具备视觉感知的核心能力。

### M3b
snapshot（AX 树序列化 + ref 分配 + 陈旧检测）+ click / type ref 交互。工作量主体在于自研 ref 交互层，独立交付。

### M4（评估项）
evaluate action；多 tab；workspace 内 file:// 预览能力；自动检测命令内的 open 调用；自带 Chromium 分发；Linux xdg-open 落地；反爬差异应对。

## 8. 参照实现索引

| 主题 | 位置 |
| --- | --- |
| seatbelt GUI 规则实测记录 | 本文 §4.1（2026-08-10 对照实验） |
| grant / widen 机制 | PERMISSION_DESIGN.md §3.2 / §6.3；internal/process/sandbox_darwin.go |
| 域名规则 | PERMISSION_DESIGN.md M3-lite；internal/permission/domain_rules.go |
| 图像内联 / artifact 约定 | internal/tool/imagegen/generate_image.go（maxInlineImageBytes、header+part 布局） |
| 按参数分级 risk 先例 | internal/tool/command/run_cmd.go（riskForArgs） |
| idle-TTL 回收先例 | internal/tool/exsession/manager.go |
| snapshot ref 交互范式 | playwright-mcp（Microsoft playwright MCP server） |
| CDP Go 客户端 | github.com/go-rod/rod（v3 起，原 chromedp） |

## 9. 审查记录

v1 草案经独立审查（对照代码逐项核验），结论为“骨架正确、不可原样实施”。v2 合入以下修改：

- Blocker：B1 navigate scheme 白名单（防止 file:// 旁路沙箱凭证防护）→ §5.2；B2 域名规则复用假设证伪（web_fetch 硬编码分发）→ §5.3 URLRequest 重构 + G2 措辞修正。
- Major：M3 展示工具 R2→R3（审批 UX 矛盾）→ v2 §5（v3 已随工具移除）；M4 per-action 风险分级 → §5.2；M5 gui_open 打破 needs_network 同构（所有模式审批 + TCC 归因）→ §4.2 / §6.1；M6 session 生命周期虚构 → §5.5 重写；M7 exec_session 缺口 → §4.2；M8 工作量重估（touch-point 清单 + M3 拆分）→ §4.3 / §7。
- Minor：M9 DangerDecider 盖章缝隙 → §4.3；M10 父亡子随过强 → §5.5 / §6.3；M11 热重载分类 → §5.2；M12 RuleGrant 命名 → §4.2；M13 click 逃逸 → §6.2；N14 失败签名排序 → §4.2。
- 设计批评：playwright-mcp 替代方案正面论证 → §5.0。

v3（review 决策）：移除 open_in_browser 工具（原 M2）——模型展示页面的诉求由 M1 的 run_cmd open + needs_gui_open 通道覆盖，通道收敛为两条；URLRequest 泛化重构随之归入 M3a（§5.3）；原 M2 的 R3 定级结论（审查 M3）不再适用，M1 通道的审批语义由 §4.2 独立规定。
