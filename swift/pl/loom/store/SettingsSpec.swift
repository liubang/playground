// Copyright (c) 2026 The Authors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Foundation

// Declarative field specs for the settings panel — a faithful port of
// the WebUI's settings/spec.ts + convert.ts + cfgpath.ts. `key` is the
// dot-path in config.yaml; the same spec drives rendering (FieldRow)
// and collection (save). Empty-value semantics match the file:
// blank = key not written (omitempty); all defaults are implicit.

// MARK: - Control state (convert.ts ControlState)

/// Control state: text-like types are always text; bool/flag-list are
/// flag. Kept raw (unparsed) so editing never loses precision.
enum ControlState: Equatable, Sendable {
    case text(String)
    case flag(Bool)

    var textValue: String {
        if case let .text(value) = self {
            return value
        }
        return ""
    }

    var flagValue: Bool {
        if case let .flag(value) = self {
            return value
        }
        return false
    }
}

// MARK: - Field spec (spec.ts FieldSpec)

struct FieldSpec: Sendable {
    enum FieldType: Sendable {
        case text
        case password
        case number
        case bool
        case tristate
        case select
        case textarea
        case listText // one item per line → []string
        case kvText // one k=v per line → map
        case pairList // one "name: description" per line → [{name, description}]
        case floatList // comma-separated → []number
        case flagList // checked → write the fixed []string (flagValue)
    }

    let key: String
    var label: String?
    var hint: String?
    var ph: String?
    var type: FieldType = .text
    var options: [(String, String)]?
    var optionHints: [String: String]?
    var rows: Int?
    /// Default-value label shown in the row ("auto" / "off" / …).
    var def: String?
    var required = false
    var revealRef: SecretRef?
    var flagValue: [String]?

    init(
        _ key: String,
        label: String? = nil,
        hint: String? = nil,
        ph: String? = nil,
        type: FieldType = .text,
        options: [(String, String)]? = nil,
        optionHints: [String: String]? = nil,
        rows: Int? = nil,
        def: String? = nil,
        required: Bool = false,
        revealRef: SecretRef? = nil,
        flagValue: [String]? = nil,
    ) {
        self.key = key
        self.label = label
        self.hint = hint
        self.ph = ph
        self.type = type
        self.options = options
        self.optionHints = optionHints
        self.rows = rows
        self.def = def
        self.required = required
        self.revealRef = revealRef
        self.flagValue = flagValue
    }
}

struct TabSpec: Sendable {
    let id: String
    let label: String
    /// SF Symbol name.
    let icon: String
    var sections: [(String, [FieldSpec])]?
}

// MARK: - Spec data (spec.ts)

let skillsEmptyHint =
    "未发现任何技能。目录约定：工作区 .loom/skills/ 和 .agents/skills/；用户级 ~/.loom/skills/ 和 ~/.agents/skills/。"

private let effortOptions: [(String, String)] = [
    ("", "默认（自动）"),
    ("auto", LoomCopy.reasoningEffort("auto")),
    ("off", LoomCopy.reasoningEffort("off")),
    ("low", LoomCopy.reasoningEffort("low")),
    ("medium", LoomCopy.reasoningEffort("medium")),
    ("high", LoomCopy.reasoningEffort("high")),
]

let reasoningFields: [FieldSpec] = [
    FieldSpec(
        "reasoning.effort", label: "推理强度",
        hint: "自动模式在规划时使用高强度、执行时使用低强度，连续失败会自动提高强度。",
        type: .select, options: effortOptions,
    ),
    FieldSpec(
        "reasoning.budget_tokens", label: "推理 Token 预算",
        hint: "显式预算；大于 0 时优先于按推理强度推导的值",
        ph: "0", type: .number,
    ),
]

let providerBaseFields: [FieldSpec] = [
    FieldSpec(
        "type", label: "协议类型", type: .select,
        options: [("openai", "openai（兼容网关）"), ("anthropic", "anthropic（Messages API）")],
    ),
    FieldSpec("base_url", label: "API 基础地址", ph: "https://api.deepseek.com/v1", required: true),
    FieldSpec(
        "api_key", label: "API 密钥",
        hint: "与「密钥环境变量」互斥，同时设置会报错",
        type: .password,
    ),
    FieldSpec(
        "api_key_env", label: "密钥环境变量",
        hint: "只保存变量名，变量值在启动时读取",
        ph: "如 DEEPSEEK_API_KEY",
    ),
]

let providerAdvFields: [FieldSpec] = [
    FieldSpec(
        "wire_api", label: "API 接口类型", type: .select,
        options: [
            ("", "默认"),
            ("chat", "chat (Chat Completions)"),
            ("responses", "responses (Responses API)"),
            ("messages", "messages（仅 anthropic）"),
        ],
    ),
    FieldSpec(
        "auth_type", label: "认证头",
        hint: "仅 anthropic 类型",
        type: .select,
        options: [("", "默认（x-api-key）"), ("x-api-key", "x-api-key"), ("bearer", "bearer")],
    ),
    FieldSpec("api_version", label: "API 版本头", hint: "仅 anthropic 类型；留空 = 内置版本"),
    FieldSpec("max_retries", label: "最大重试次数", ph: "2", type: .number),
    FieldSpec(
        "max_request_bytes", label: "请求体字节上限",
        hint: "模型请求体字节上限，0 = 由网关决定",
        ph: "0", type: .number,
    ),
    FieldSpec(
        "response_header_timeout", label: "响应头超时",
        hint: "使用 Go 时长格式；等待响应头的上限，0 = 关闭",
        ph: "60s",
    ),
    FieldSpec(
        "stream_idle_timeout", label: "流式静默超时",
        hint: "使用 Go 时长格式；流中沉默上限（任何字节都会重置），0 = 关闭",
        ph: "120s",
    ),
    FieldSpec(
        "attempt_timeout", label: "单次尝试总超时",
        hint: "使用 Go 时长格式；单次模型调用的总时长上限，默认关闭",
        ph: "0",
    ),
] + reasoningFields

/// Every field of a provider card (base + advanced + name), the full
/// set walked by fill/validate/collect.
let providerAllFields: [FieldSpec] = providerBaseFields + providerAdvFields + [FieldSpec("name")]

let modelFields: [FieldSpec] = [
    FieldSpec("name", label: "模型名称", ph: "如 deepseek-chat", required: true),
    FieldSpec("context_window", label: "上下文窗口", ph: "如 65536", type: .number),
    FieldSpec("max_output_tokens", label: "最大输出 Token 数", ph: "如 8192", type: .number),
    FieldSpec(
        "modalities", label: "图像输入（多模态）",
        hint: "仅在模型确实支持图像输入时勾选（写入 modalities: [text, image]）；勾选后可在输入框粘贴/拖入图片——纯文本模型会被网关拒绝图像输入",
        type: .flagList,
        flagValue: ["text", "image"],
    ),
    FieldSpec(
        "wire_api", label: "API 接口类型覆盖", type: .select,
        options: [("", "沿用提供方设置"), ("chat", "chat"), ("responses", "responses")],
    ),
    FieldSpec("window_utilization", label: "窗口利用率覆盖", ph: "跟随全局", type: .number),
    FieldSpec(
        "reasoning_levels", label: "可用推理档位",
        hint: "每行一个：off、low、medium、high。留空沿用适配器默认；只填 off 表示不指定推理。自动需要同时支持 low 与 high。",
        type: .listText, rows: 2,
    ),
] + reasoningFields + [
    FieldSpec(
        "pricing.input_usd_per_mtok", label: "输入单价（USD/Mtok）",
        hint: "驱动会话成本预算与追踪费用统计；0 = 不计成本",
        ph: "0", type: .number,
    ),
    FieldSpec("pricing.output_usd_per_mtok", label: "输出单价（USD/Mtok）", ph: "0", type: .number),
    FieldSpec(
        "pricing.cache_read_usd_per_mtok", label: "缓存读单价（USD/Mtok）",
        hint: "留空 = 按提供方的默认比例折算（Anthropic 0.1x 输入价）", ph: "0", type: .number,
    ),
    FieldSpec(
        "pricing.cache_write_usd_per_mtok", label: "缓存写单价（USD/Mtok）",
        hint: "留空 = 按提供方的默认比例折算（Anthropic 1.25x 输入价）", ph: "0", type: .number,
    ),
]

let mcpStdioFields: [FieldSpec] = [
    FieldSpec("command", label: "命令", ph: "如 npx", required: true),
    FieldSpec("args", label: "参数", hint: "每行一个参数", type: .listText),
    FieldSpec("env", label: "环境变量", hint: "每行一个 KEY=VALUE（追加到进程环境）", type: .kvText),
    FieldSpec("cwd", label: "工作目录", hint: "留空 = 继承 loom 的工作目录"),
]

let mcpHTTPFields: [FieldSpec] = [
    FieldSpec("url", label: "URL", ph: "https://mcp.example.com/mcp", required: true),
    FieldSpec(
        "headers", label: "请求头",
        hint: "每行一个 KEY=VALUE；值支持 ${VAR} 引用",
        type: .kvText,
    ),
]

/// Shared spec for auto_review_tools: edited via per-tool switches in
/// McpToolsSection, or via its manual DisclosureGroup text editor.
let mcpAutoReviewField = FieldSpec(
    "auto_review_tools", label: "允许自动审批的工具",
    hint: "服务器端工具名列表（每行一个）。留空时，MCP 工具仍需人工审批。仅在「自动审批」模式下生效；只勾选可信且允许将参数发送给审批模型的工具。",
    type: .listText,
)

let mcpCommonFields: [FieldSpec] = [
    FieldSpec("startup_timeout", label: "启动超时", hint: "使用 Go 时长格式（如 30s）", ph: "30s"),
    FieldSpec("tool_timeout", label: "工具调用超时", hint: "使用 Go 时长格式（如 5m）", ph: "5m"),
    FieldSpec("enabled_tools", label: "工具允许列表", hint: "每行一个服务器端工具名（展开上方工具行可复制）。留空 = 注册全部工具", type: .listText),
    FieldSpec("disabled_tools", label: "工具拒绝列表", hint: "每行一个服务器端工具名", type: .listText),
    mcpAutoReviewField,
]

let skillsConfigFields: [FieldSpec] = [
    FieldSpec("skills.enabled", label: "启用技能", type: .tristate),
    FieldSpec(
        "skills.extra_roots", label: "额外搜索目录",
        hint: "每行一个目录；开头的 ~ 会展开为用户主目录",
        type: .listText,
    ),
]

let defaultModelField = FieldSpec(
    "default", label: "默认模型",
    hint: "留空时，使用首个提供方的第一个模型。",
    ph: "provider/model",
)

private let approvalModeField = FieldSpec(
    "approval.mode", label: "默认审批模式",
    hint: "会话未单独指定审批模式时使用。",
    type: .select,
    options: [
        (SessionApprovalMode.requestApproval.rawValue, "\(SessionApprovalMode.requestApproval.label)（默认）"),
        (SessionApprovalMode.autoReview.rawValue, SessionApprovalMode.autoReview.label),
    ],
    optionHints: [
        SessionApprovalMode.requestApproval.rawValue: SessionApprovalMode.requestApproval.hint,
        SessionApprovalMode.autoReview.rawValue: SessionApprovalMode.autoReview.hint,
    ],
)

let reviewModelField = FieldSpec(
    "approval.review_model", label: "自动审批模型",
    hint: "留空时，由服务器选择用于自动审批的模型。",
    ph: "provider/model",
)

let settingsTabs: [TabSpec] = [
    TabSpec(id: "providers", label: "模型", icon: "square.stack.3d.up"),
    TabSpec(id: "limits", label: "限额与保护", icon: "shield", sections: [
        ("运行预算", [
            FieldSpec(
                "limits.max_input_tokens", label: "兜底上下文窗口",
                hint: "模型未声明 context_window 时使用",
                ph: "200000", type: .number,
            ),
            FieldSpec("limits.max_output_tokens", label: "最大输出 Token 数", ph: "16384", type: .number),
            FieldSpec(
                "limits.max_cost_usd", label: "费用上限（USD）",
                hint: "单会话累计预估费用；0 = 不限（需配置模型单价）",
                ph: "5.0", type: .number,
            ),
            FieldSpec(
                "limits.max_tokens", label: "总 Token 预算",
                hint: "单会话累计 token；0 = 不限",
                ph: "0", type: .number,
            ),
            FieldSpec("limits.max_tool_output_bytes", label: "工具输出保留字节数", ph: "49152", type: .number),
            FieldSpec("limits.max_artifact_bytes", label: "产物最大字节数", ph: "104857600", type: .number),
        ]),
        ("上下文压缩", [
            FieldSpec("context.utilization", label: "窗口利用率", ph: "0.95", type: .number),
            FieldSpec("context.compact_trigger_ratio", label: "压缩触发比例", ph: "0.80", type: .number),
            FieldSpec(
                "context.compact_target_ratio", label: "压缩目标比例",
                hint: "必须低于触发比例",
                ph: "0.50", type: .number,
            ),
            FieldSpec(
                "context.notice_levels", label: "占用提醒档位",
                hint: "逗号分隔，递增且低于触发比例",
                ph: "0.60, 0.75", type: .floatList,
            ),
        ]),
        ("失控检测", [
            FieldSpec("runaway.max_repeated_calls", label: "最大重复调用次数", ph: "3", type: .number),
            FieldSpec("runaway.max_consecutive_failures", label: "最大连续失败次数", ph: "5", type: .number),
            FieldSpec(
                "runaway.stall_warn_turns", label: "停滞提醒轮数",
                hint: "0 = 关闭",
                ph: "10", type: .number,
            ),
            FieldSpec(
                "runaway.stall_timeout", label: "停滞看门狗",
                hint: "使用 Go 时长格式；0 = 关闭",
                ph: "15m",
            ),
        ]),
    ]),
    TabSpec(id: "permission", label: "权限与审批", icon: "lock", sections: [
        ("审批", [approvalModeField, reviewModelField]),
        ("沙箱隔离", [
            FieldSpec(
                "sandbox.require_isolation", label: "强制沙箱隔离",
                hint: "开启后禁止会话使用全权限，也禁止单次工具调用退出沙箱。",
                type: .bool,
            ),
        ]),
        ("沙箱网络", [
            FieldSpec(
                "sandbox.network", label: "网络姿态",
                hint: "沙箱内命令的出站网络策略；改动需重启 loom 生效",
                type: .select,
                options: [
                    ("", "默认（off）"),
                    ("off", "off · 逐次审批联网"),
                    ("proxy", "proxy · 代理过滤 + 连接日志"),
                    ("full", "full · 不限制"),
                ],
                optionHints: [
                    "": "off（默认）：出站与 DNS 默认拒绝，命令可声明 needs_network 并按当前审批模式在沙箱内申请联网",
                    "off": "出站与 DNS 默认拒绝，命令可声明 needs_network 并按当前审批模式在沙箱内申请联网",
                    "proxy": "出站一律经由 loom egress 代理：按域名规则过滤并逐条记录连接日志，沙箱内直连保持拒绝",
                    "full": "直接放行全部出站：无过滤、无连接日志，可见性最弱",
                ],
            ),
            FieldSpec(
                "sandbox.proxy.unmatched", label: "未命中规则的域名",
                hint: "egress 代理对未匹配任何域名规则的目标采取的姿态（仅 proxy 模式生效）",
                type: .select,
                options: [
                    ("", "默认（allow · 放行并记录）"),
                    ("allow", "allow · 放行并记录"),
                    ("deny", "deny · 白名单姿态"),
                ],
            ),
            FieldSpec(
                "sandbox.proxy.deny_private", label: "禁止代理拨号私网段",
                hint: "阻止代理连接 RFC1918/CGNAT/ULA 私网地址；显式 allow 的 IP 字面量不受影响（仅 proxy 模式生效）",
                type: .tristate,
                def: "关",
            ),
        ]),
    ]),
    TabSpec(id: "agent", label: "智能体", icon: "brain", sections: [
        ("系统提示词", [
            FieldSpec("prompt.extra", label: "附加指令", hint: "追加到内置系统提示词的末尾", type: .textarea),
            FieldSpec("prompt.disable_builtin", label: "禁用内置提示词", type: .bool),
            FieldSpec("prompt.managed.name", label: "托管提示词名称", hint: "Langfuse 托管的提示词（需要开启追踪）"),
            FieldSpec("prompt.managed.label", label: "托管提示词标签", ph: "production"),
        ]),
        ("子智能体", [
            FieldSpec("subagent.enabled", label: "启用子智能体", type: .tristate),
            FieldSpec("subagent.model", label: "固定模型", hint: "留空 = 跟随当前轮次的模型", ph: "provider/model"),
            FieldSpec(
                "subagent.max_tokens", label: "Token 上限",
                hint: "0 = 继承运行预算",
                ph: "0", type: .number,
            ),
            FieldSpec("subagent.max_output_tokens", label: "最大输出 Token 数", ph: "8192", type: .number),
        ]),
        ("长期记忆", [
            FieldSpec("memory.enabled", label: "启用记忆", type: .tristate),
            FieldSpec(
                "memory.extract_model", label: "提取模型",
                hint: "建议使用便宜快速的模型；留空 = 跟随默认模型",
                ph: "provider/model",
            ),
            FieldSpec("memory.consolidation_model", label: "整合模型", ph: "provider/model"),
            FieldSpec("memory.max_jobs_per_run", label: "每次运行最大任务数", ph: "8", type: .number),
            FieldSpec(
                "memory.run_interval", label: "流水线间隔",
                hint: "0 = 仅在启动时运行一次",
                ph: "30m",
            ),
            FieldSpec("memory.min_session_idle", label: "会话空闲阈值", ph: "1h"),
            FieldSpec("memory.max_session_age", label: "会话最大保留时长", ph: "720h"),
        ]),
        ("会话", [
            FieldSpec(
                "sessions.title_model", label: "标题生成模型",
                hint: "首轮后运行一次生成会话标题；留空 = 跟随会话自身模型，建议使用便宜快速的模型",
                ph: "provider/model",
            ),
            FieldSpec(
                "sessions.auto_archive_after", label: "自动归档",
                hint: "空闲超过该时长的会话会自动归档（只读，可随时取消归档）；留空或 0 = 关闭",
                ph: "如 720h",
            ),
            FieldSpec(
                "sessions.gc_archived_after", label: "归档保留时长",
                hint: "归档超过该时长的会话将被永久删除（包括事件、检查点和文件变更历史）；留空或 0 = 永久保留",
                ph: "如 720h",
            ),
        ]),
        ("文生图", [
            FieldSpec(
                "image.enabled", label: "启用文生图",
                hint: "默认在同时设置提供方和模型后启用。",
                type: .tristate,
                def: "自动",
            ),
            FieldSpec("image.provider", label: "凭证提供方", hint: "复用该提供方的 base_url 和 api_key；仅支持 openai 类型。"),
            FieldSpec("image.model", label: "图像模型"),
            FieldSpec("image.size", label: "默认尺寸", ph: "如 1024x1024"),
            FieldSpec(
                "image.quality", label: "默认质量", type: .select,
                options: [("", "自动"), ("low", "低"), ("medium", "中"), ("high", "高")],
            ),
        ]),
    ]),
    TabSpec(id: "skills", label: "技能", icon: "puzzlepiece"),
    TabSpec(id: "mcp", label: "MCP", icon: "cable.connector"),
    TabSpec(id: "kb", label: "知识库", icon: "cylinder", sections: [
        ("连接", [
            FieldSpec(
                "knowledge_base.enabled", label: "启用知识库",
                hint: "自动 = 设置 base_url 后启用；修改需要重启生效",
                type: .tristate,
                def: "自动",
            ),
            FieldSpec(
                "knowledge_base.base_url", label: "服务地址",
                hint: "minisearch v2 REST 地址",
                ph: "http://127.0.0.1:8200",
                required: true,
            ),
            FieldSpec(
                "knowledge_base.api_key", label: "API 密钥",
                hint: "minisearch bearer token（msk_…）；--auth=off 时留空",
                type: .password,
                revealRef: SecretRef(kind: "knowledge_base"),
            ),
            FieldSpec(
                "knowledge_base.timeout", label: "请求超时",
                hint: "使用 Go 时长格式，范围 1s–60s",
                ph: "10s",
            ),
        ]),
        ("检索", [
            FieldSpec(
                "knowledge_base.default_top_k", label: "默认 Top K",
                hint: "范围 1–20",
                ph: "5", type: .number,
            ),
            FieldSpec("knowledge_base.default_collection", label: "默认集合", ph: "留空 = 第一个集合"),
            FieldSpec(
                "knowledge_base.collections", label: "集合",
                hint: "至少一个；描述会写入工具 schema，帮助模型按主题路由",
                ph: "名称: 描述（每行一条）",
                type: .pairList,
                rows: 4,
                required: true,
            ),
        ]),
    ]),
    TabSpec(id: "system", label: "系统", icon: "gear", sections: [
        ("开发工具链", [
            FieldSpec(
                "tools.path_extra", label: "额外 PATH 目录",
                hint: "每行一个绝对路径（支持 ~/ 前缀）；优先于所有内置候选目录；保存时热生效",
                ph: "~/corp/bin",
                type: .listText,
                rows: 3,
            ),
        ]),
        ("Langfuse 追踪", [
            FieldSpec(
                "tracing.enabled", label: "启用追踪",
                hint: "自动 = 填齐服务地址与公钥/密钥后启用；关闭可保留凭据并临时停用",
                type: .tristate,
                def: "自动",
            ),
            FieldSpec("tracing.host", label: "服务地址", ph: "https://langfuse.internal"),
            FieldSpec(
                "tracing.public_key", label: "公钥", type: .password,
                revealRef: SecretRef(kind: "tracing", field: "public_key"),
            ),
            FieldSpec("tracing.public_key_env", label: "公钥环境变量"),
            FieldSpec(
                "tracing.secret_key", label: "密钥", type: .password,
                revealRef: SecretRef(kind: "tracing", field: "secret_key"),
            ),
            FieldSpec("tracing.secret_key_env", label: "密钥环境变量"),
            FieldSpec("tracing.environment", label: "环境标签", ph: "dev"),
            FieldSpec("tracing.include_content", label: "发送对话内容", type: .tristate),
            FieldSpec("tracing.user", label: "归属用户", hint: "留空 = 依次尝试 git user.email、$USER"),
        ]),
        ("局域网分享", [
            FieldSpec(
                "share.enabled", label: "启用局域网分享",
                hint: "保存后立即生效（热更新）；监听器只暴露只读分享页，不暴露管理 API",
                type: .tristate,
                def: "关",
            ),
            FieldSpec(
                "share.listen", label: "监听地址",
                hint: "固定端口可让分享链接跨重启存活；0.0.0.0 = 所有网卡，也可绑定指定网卡 IP",
                ph: "0.0.0.0:7681",
            ),
        ]),
        ("日志", [
            FieldSpec("logging.max_file_mb", label: "单个日志文件上限（MiB）", ph: "2048", type: .number),
            FieldSpec("logging.max_total_mb", label: "日志总大小上限（MiB）", ph: "10240", type: .number),
        ]),
        ("网页搜索（可选）", [
            FieldSpec(
                "web_search.enabled", label: "启用网页搜索（默认关，需重启）",
                hint: "修改需重启 loom 生效；未指定后端时使用无密钥 DuckDuckGo（可能因反爬失败）。",
                type: .tristate,
                def: "关",
            ),
            FieldSpec(
                "web_search.provider", label: "搜索后端",
                type: .select,
                options: [
                    ("", "默认（duckduckgo · 无密钥）"),
                    ("brave", "brave（需要 API 密钥）"),
                    ("tavily", "tavily（需要 API 密钥）"),
                    ("duckduckgo", "duckduckgo（无密钥）"),
                ],
            ),
            FieldSpec(
                "web_search.api_key", label: "API 密钥",
                hint: "brave / tavily 必填，与「密钥环境变量」互斥",
                type: .password,
                revealRef: SecretRef(kind: "web_search"),
            ),
            FieldSpec(
                "web_search.api_key_env", label: "密钥环境变量",
                hint: "只保存变量名，变量值在启动时读取",
                ph: "如 BRAVE_SEARCH_API_KEY",
            ),
        ]),
        ("浏览器", [
            FieldSpec(
                "browser.enabled", label: "启用浏览器工具",
                hint: "默认启用；关闭后不注册浏览器工具",
                type: .tristate,
                def: "开",
            ),
            FieldSpec(
                "browser.chrome_path", label: "Chrome 路径",
                hint: "Chrome/Chromium 二进制路径；留空 = 自动检测常见系统位置",
                ph: "留空 = 自动检测",
            ),
            FieldSpec(
                "browser.cdp_url", label: "CDP 远程地址",
                hint: "远程 Chrome DevTools Protocol 地址；连接外部 Chrome 而不是启动本地实例（可绕过反爬检测）",
                ph: "ws://127.0.0.1:9222",
            ),
            FieldSpec(
                "browser.idle_ttl", label: "空闲 TTL",
                hint: "空闲超过该时长的浏览器实例会自动关闭（使用 Go 时长格式）",
                ph: "5m",
            ),
            FieldSpec(
                "browser.nav_timeout", label: "导航超时",
                hint: "页面导航超时（使用 Go 时长格式），范围 5s–2m",
                ph: "30s",
            ),
            FieldSpec(
                "browser.screenshot_quality", label: "截图质量",
                hint: "JPEG 质量，范围 10–100",
                ph: "80", type: .number,
            ),
            FieldSpec("browser.viewport_width", label: "视口宽度", ph: "1280", type: .number),
            FieldSpec("browser.viewport_height", label: "视口高度", ph: "720", type: .number),
        ]),
        ("终端 UI（TUI）", [
            FieldSpec(
                "ui.icons", label: "图标集", type: .select,
                options: [("", "默认（nerd）"), ("nerd", "nerd (Nerd Font)"), ("plain", "plain（纯文本）")],
            ),
            FieldSpec("ui.alt_screen", label: "使用备用屏幕", hint: "退出时恢复滚动缓冲区", type: .bool),
        ]),
    ]),
]

/// Registry of all global-scope fields (collected by spec on save):
/// the providers tab's startup model, the skills config section, and
/// every sections-driven tab field.
func globalFieldSpecs() -> [FieldSpec] {
    var out: [FieldSpec] = [defaultModelField] + skillsConfigFields
    for tab in settingsTabs {
        for (_, fields) in tab.sections ?? [] {
            out.append(contentsOf: fields)
        }
    }
    return out
}

// MARK: - Key paths (cfgpath.ts)

func getPath(_ obj: [String: JSONValue], _ path: String) -> JSONValue? {
    var current: JSONValue? = .object(obj)
    for key in path.split(separator: ".") {
        guard let value = current?[String(key)] else { return nil }
        current = value
    }
    return current
}

func setPath(_ obj: inout [String: JSONValue], _ path: String, _ value: JSONValue) {
    var keys = path.split(separator: ".").map(String.init)
    guard let last = keys.popLast() else { return }
    setPath(&obj, keys: keys, last: last, value: value)
}

private func setPath(
    _ obj: inout [String: JSONValue], keys: [String], last: String, value: JSONValue,
) {
    guard let head = keys.first else {
        obj[last] = value
        return
    }
    var child: [String: JSONValue] = if case let .object(existing) = obj[head] {
        existing
    } else {
        [:]
    }
    setPath(&child, keys: Array(keys.dropFirst()), last: last, value: value)
    obj[head] = .object(child)
}

/// Unmanaged config paths and unknown sections are carried back on save.
/// Managed and removed keys can be omitted from the replacement config.
let preservePaths = ["ui.keymap", "skills.disabled"]

let knownTopKeys: Set<String> = [
    "default", "providers", "limits", "context", "runaway", "prompt", "skills",
    "approval", "sandbox", "tracing", "share", "logging", "ui", "subagent",
    "memory", "sessions", "image", "browser", "web_search", "knowledge_base", "mcp_servers",
    "tools", "workspaces",
    "rules", // Removed: never preserve it as an unknown section.
]

func preserveUnmanaged(_ cfg: inout [String: JSONValue], orig: [String: JSONValue]) {
    for (key, value) in orig where !knownTopKeys.contains(key) && cfg[key] == nil {
        cfg[key] = value
    }
    for path in preservePaths {
        if let value = getPath(orig, path), getPath(cfg, path) == nil {
            setPath(&cfg, path, value)
        }
    }
}

// MARK: - Provider rename cascade

/// Rename detection, symmetric with the server's RestoreSecretsFrom
/// fallback (an API key is scoped to its endpoint): a stored provider
/// whose name vanished from the draft maps to a new-named provider on
/// the same base_url. The match must be unique on BOTH sides — two
/// vanished providers behind one endpoint, or two new-named providers
/// claiming it, cannot be told apart and yield no rename (the server
/// rejects the masked key the same way).
func detectProviderRenames(
    old: [(name: String, baseURL: String)],
    new: [(name: String, baseURL: String)],
) -> [String: String] {
    let newNames = Set(new.map(\.name))
    let oldNames = Set(old.map(\.name))
    let vanished = old.filter { !newNames.contains($0.name) }
    let added = new.filter { !oldNames.contains($0.name) }
    var renames: [String: String] = [:]
    for prev in vanished {
        let candidates = added.filter { $0.baseURL == prev.baseURL }
        guard candidates.count == 1, let candidate = candidates.first else { continue }
        let rivals = vanished.filter { $0.name != prev.name && $0.baseURL == prev.baseURL }
        guard rivals.isEmpty else { continue }
        renames[prev.name] = candidate.name
    }
    return renames
}

/// Rewrite a `default`-style model reference through a rename map:
/// "provider/model" and the bare-provider form follow the rename; a
/// bare model name references no provider and passes through untouched.
func cascadeModelRef(_ ref: String, renames: [String: String]) -> String {
    for (old, new) in renames {
        if ref == old {
            return new
        }
        let prefix = old + "/"
        if ref.hasPrefix(prefix) {
            return new + "/" + ref.dropFirst(prefix.count)
        }
    }
    return ref
}

// MARK: - Fill / collect (convert.ts)

/// Returns a field-specific error before lossy collection can omit invalid input.
/// Empty values still mean "use the default".
func invalidInput(_ spec: FieldSpec, _ state: ControlState) -> String? {
    let text = state.textValue.trimmingCharacters(in: .whitespacesAndNewlines)
    switch spec.type {
    case .select where spec.key == approvalModeField.key:
        if !state.textValue.isEmpty, spec.options?.contains(where: { $0.0 == state.textValue }) != true {
            return "请选择「请求审批」或「自动审批」"
        }
    case .number:
        let numberText = state.textValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !numberText.isEmpty, Int64(numberText) == nil, !(Double(numberText)?.isFinite ?? false) {
            return "请输入有效数字"
        }
    case .kvText:
        for (index, line) in state.textValue.components(separatedBy: .newlines).enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            guard let equal = trimmed.firstIndex(of: "="),
                  !trimmed[..<equal].trimmingCharacters(in: .whitespaces).isEmpty
            else {
                return "第 \(index + 1) 行应为 KEY=VALUE"
            }
        }
    case .pairList:
        for (index, line) in state.textValue.components(separatedBy: .newlines).enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let name = trimmed.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespaces)
            if name.isEmpty {
                return "第 \(index + 1) 行缺少名称"
            }
        }
    case .tristate:
        if !text.isEmpty, text != "true", text != "false" {
            return "请选择自动、开启或关闭"
        }
    case .floatList:
        if !text.isEmpty {
            for part in text.split(separator: ",", omittingEmptySubsequences: false) {
                let items = part.split(whereSeparator: \.isWhitespace)
                if items.isEmpty || items.contains(where: { !(Double($0)?.isFinite ?? false) }) {
                    return "请输入以逗号或空格分隔的有效数字"
                }
            }
        }
    default:
        break
    }
    return nil
}

/// Converts a config value to control state (fills on load).
func fillValue(_ spec: FieldSpec, _ value: JSONValue?) -> ControlState {
    if spec.key == approvalModeField.key {
        let mode = value?.stringValue ?? ""
        return .text(spec.options?.contains(where: { $0.0 == mode }) == true
            ? mode : SessionApprovalMode.requestApproval.rawValue)
    }
    guard let value, value != .null else {
        return spec.type == .bool || spec.type == .flagList ? .flag(false) : .text("")
    }
    switch spec.type {
    case .bool:
        if case let .bool(b) = value {
            return .flag(b)
        }
        return .flag(false)
    case .flagList:
        if case let .array(items) = value {
            return .flag(!items.isEmpty)
        }
        return .flag(false)
    case .tristate:
        if case let .bool(b) = value {
            return .text(b ? "true" : "false")
        }
        if let s = value.stringValue {
            return .text(s)
        }
        return .text("")
    case .listText:
        if case let .array(items) = value {
            return .text(items.compactMap(\.stringValue).joined(separator: "\n"))
        }
        return .text("")
    case .pairList:
        if case let .array(items) = value {
            let lines = items.compactMap { item -> String? in
                guard let name = item["name"]?.stringValue else { return nil }
                if let desc = item["description"]?.stringValue, !desc.isEmpty {
                    return "\(name): \(desc)"
                }
                return name
            }
            return .text(lines.joined(separator: "\n"))
        }
        return .text("")
    case .kvText:
        if case let .object(map) = value {
            return .text(map
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value.stringValue ?? "")" }
                .joined(separator: "\n"))
        }
        return .text("")
    case .floatList:
        if case let .array(items) = value {
            return .text(items.compactMap(\.numberText).joined(separator: ", "))
        }
        return .text("")
    default:
        if let s = value.stringValue {
            return .text(s)
        }
        if let n = value.numberText {
            return .text(n)
        }
        return .text("")
    }
}

/// Collects control state into obj[key] (on save); empty values do not
/// write the key.
func collectValue(_ spec: FieldSpec, _ state: ControlState, into obj: inout [String: JSONValue]) {
    switch spec.type {
    case .password:
        // Secrets are not trimmed; the masked placeholder rides back
        // verbatim and the server restores the real value on its side.
        if !state.textValue.isEmpty {
            setPath(&obj, spec.key, .string(state.textValue))
        }
    case .number:
        let trimmed = state.textValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            if let int = Int64(trimmed) {
                setPath(&obj, spec.key, .int(int))
            } else if let double = Double(trimmed) {
                setPath(&obj, spec.key, .double(double))
            }
        }
    case .bool:
        // false = default, not written.
        if state.flagValue {
            setPath(&obj, spec.key, .bool(true))
        }
    case .flagList:
        // Unchecked = default (key omitted).
        if state.flagValue {
            setPath(&obj, spec.key, .array((spec.flagValue ?? []).map { .string($0) }))
        }
    case .tristate:
        let value = state.textValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value == "true" || value == "false" {
            setPath(&obj, spec.key, .bool(value == "true"))
        }
    case .select:
        if !state.textValue.isEmpty {
            setPath(&obj, spec.key, .string(state.textValue))
        }
    case .listText:
        let items = lines(state.textValue)
        if !items.isEmpty {
            setPath(&obj, spec.key, .array(items.map { .string($0) }))
        }
    case .pairList:
        let items: [JSONValue] = lines(state.textValue).map { line in
            if let index = line.firstIndex(of: ":"), index > line.startIndex {
                let name = line[line.startIndex ..< index].trimmingCharacters(in: .whitespaces)
                let desc = line[line.index(after: index)...].trimmingCharacters(in: .whitespaces)
                return .object(["name": .string(name), "description": .string(desc)])
            }
            return .object(["name": .string(line)])
        }
        if !items.isEmpty {
            setPath(&obj, spec.key, .array(items))
        }
    case .kvText:
        var map: [String: JSONValue] = [:]
        for line in state.textValue.components(separatedBy: .newlines) {
            guard let index = line.firstIndex(of: "="), index > line.startIndex else { continue }
            let key = line[line.startIndex ..< index].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            map[key] = .string(line[line.index(after: index)...].trimmingCharacters(in: .whitespaces))
        }
        if !map.isEmpty {
            setPath(&obj, spec.key, .object(map))
        }
    case .floatList:
        let nums = state.textValue
            .split { $0 == "," || $0.isWhitespace }
            .compactMap { Double($0) }
        if !nums.isEmpty {
            setPath(&obj, spec.key, .array(nums.map { .double($0) }))
        }
    default:
        let trimmed = state.textValue.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            setPath(&obj, spec.key, .string(trimmed))
        }
    }
}

/// collectFields: a group of fields in the same scope (cards/groups).
func collectFields(_ specs: [FieldSpec], _ states: [String: ControlState], into obj: inout [String: JSONValue]) {
    for spec in specs {
        let state = states[spec.key]
            ?? (spec.type == .bool || spec.type == .flagList ? .flag(false) : .text(""))
        collectValue(spec, state, into: &obj)
    }
}

private func lines(_ text: String) -> [String] {
    text.components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
}

extension JSONValue {
    /// JS String(number) parity for fill: 5 → "5", 0.95 → "0.95".
    var numberText: String? {
        switch self {
        case let .int(i): return "\(i)"
        case let .double(d):
            if d == d.rounded(), abs(d) < 1e15 {
                return "\(Int64(d))"
            }
            return "\(d)"
        default: return nil
        }
    }
}
