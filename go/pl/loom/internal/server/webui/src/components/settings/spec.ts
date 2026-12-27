// spec.ts — Declarative field specs for the settings panel (key is the config.yaml key path).
// The same set of specs drives rendering and collection — adding a config item is just one more spec line.
// Data corresponds one-to-one with the TABS/field definitions of the old settings.js.

import type { SecretRef } from '../../protocol/types'
import type { IconName } from '../../lib/icons'

export type FieldType =
  | 'text'
  | 'password'
  | 'number'
  | 'bool'
  | 'tristate'
  | 'select'
  | 'textarea'
  | 'list-text' // one item per line → []string
  | 'kv-text' // one k=v per line → map
  | 'pair-list' // one "name: description" per line → [{name, description}]
  | 'float-list' // comma-separated → []number
  | 'flag-list' // checked → write the fixed []string (spec.flagValue); unchecked = omitted

export interface FieldSpec {
  key: string
  label?: string // synthetic specs (e.g. inline name input in card headers) may omit label
  hint?: string
  ph?: string
  type?: FieldType
  options?: [string, string][]
  selectDefault?: string // use this option when unset; only listed options can be saved
  optionHints?: Record<string, string>
  step?: number
  rows?: number
  def?: string
  required?: boolean
  revealRef?: SecretRef
  flagValue?: string[]
}

export interface TabSpec {
  id: string
  label: string
  icon: IconName
  sections?: [string, FieldSpec[]][]
}

// Keep in sync with SecretMask in internal/config/edit.go.
export const SECRET_MASK = '••••••••••'

// Directory-convention hint when no skills are found (shared by empty scan results and after deleting the last one)
export const SKILLS_EMPTY_HINT =
  '未发现任何 skill。目录约定：工作区 .loom/skills/、.agents/skills/，用户级 ~/.loom/skills/、~/.agents/skills/。'

const EFFORT_OPTS: [string, string][] = [
  ['', '默认（auto：规划 high / 执行 low）'],
  ['auto', 'auto（规划 high / 执行 low，连败自动升级）'],
  ['off', 'off'],
  ['low', 'low（固定）'],
  ['medium', 'medium（固定）'],
  ['high', 'high（固定）'],
]

export const REASONING_FIELDS: FieldSpec[] = [
  {
    key: 'reasoning.effort',
    label: '推理强度',
    type: 'select',
    options: EFFORT_OPTS,
  },
  {
    key: 'reasoning.budget_tokens',
    label: '推理 token 预算',
    type: 'number',
    ph: '0',
    hint: '显式预算，>0 时优先于强度推导值',
  },
]

export const PROVIDER_BASE_FIELDS: FieldSpec[] = [
  {
    key: 'type',
    label: '协议类型',
    type: 'select',
    options: [
      ['openai', 'openai（兼容网关）'],
      ['anthropic', 'anthropic（Messages API）'],
    ],
  },
  {
    key: 'base_url',
    label: 'Base URL',
    required: true,
    ph: 'https://api.deepseek.com/v1',
  },
  {
    key: 'api_key',
    label: 'API Key',
    type: 'password',
    hint: '与「Key 环境变量」二选一；同时填写会报错',
  },
  {
    key: 'api_key_env',
    label: 'Key 环境变量',
    ph: '如 DEEPSEEK_API_KEY',
    hint: '只存变量名，启动时读取值',
  },
]

export const PROVIDER_ADV_FIELDS: FieldSpec[] = [
  {
    key: 'wire_api',
    label: '请求协议',
    type: 'select',
    options: [
      ['', '默认'],
      ['chat', 'chat（Chat Completions）'],
      ['responses', 'responses（Responses API）'],
      ['messages', 'messages（仅 anthropic）'],
    ],
  },
  {
    key: 'auth_type',
    label: '认证头方式',
    type: 'select',
    options: [
      ['', '默认（x-api-key）'],
      ['x-api-key', 'x-api-key'],
      ['bearer', 'bearer'],
    ],
    hint: '仅 anthropic 类型有意义',
  },
  {
    key: 'api_version',
    label: '协议版本头',
    hint: '仅 anthropic 类型；留空取内置版本',
  },
  { key: 'max_retries', label: '失败重试次数', type: 'number', ph: '2' },
  {
    key: 'max_request_bytes',
    label: '请求体字节上限',
    type: 'number',
    ph: '0',
    hint: '模型请求体字节上限，0 = 由网关决定',
  },
  {
    key: 'response_header_timeout',
    label: '响应头超时',
    ph: '60s',
    hint: 'Go duration 语法；等待响应头的上限，0 = 关闭',
  },
  {
    key: 'stream_idle_timeout',
    label: '流式静默超时',
    ph: '120s',
    hint: 'Go duration 语法；流中沉默上限（任何字节都会重置），0 = 关闭',
  },
  {
    key: 'attempt_timeout',
    label: '单次尝试总超时',
    ph: '0',
    hint: 'Go duration 语法；单次模型调用的总时长上限，默认关闭',
  },
  ...REASONING_FIELDS,
]

export const MODEL_FIELDS: FieldSpec[] = [
  { key: 'name', label: '模型名', required: true, ph: '如 deepseek-chat' },
  {
    key: 'context_window',
    label: '上下文窗口',
    type: 'number',
    ph: '如 65536',
  },
  {
    key: 'max_output_tokens',
    label: '单次输出上限',
    type: 'number',
    ph: '如 8192',
  },
  {
    key: 'modalities',
    label: '图片输入（多模态）',
    type: 'flag-list',
    flagValue: ['text', 'image'],
    hint: '仅当模型确实支持图片输入时勾选（写入 modalities: [text, image]）；勾选后输入框可粘贴/拖入图片，纯文本模型勾选会被网关报错',
  },
  {
    key: 'wire_api',
    label: '协议覆盖',
    type: 'select',
    options: [
      ['', '跟随 provider'],
      ['chat', 'chat'],
      ['responses', 'responses'],
    ],
  },
  {
    key: 'window_utilization',
    label: '窗口利用率覆盖',
    type: 'number',
    step: 0.01,
    ph: '跟随全局',
  },
  {
    key: 'reasoning_levels',
    label: '可用推理档位',
    type: 'list-text',
    rows: 2,
    hint: '每行一个：off、low、medium、high。留空沿用适配器默认；只填 off 表示不指定推理。自动需要同时支持 low 与 high。',
  },
  ...REASONING_FIELDS,
  {
    key: 'pricing.input_usd_per_mtok',
    label: '输入单价 (USD/Mtok)',
    type: 'number',
    step: 0.01,
    ph: '0',
    hint: '驱动会话成本预算与追踪费用统计；0 = 不计成本',
  },
  {
    key: 'pricing.output_usd_per_mtok',
    label: '输出单价 (USD/Mtok)',
    type: 'number',
    step: 0.01,
    ph: '0',
  },
  {
    key: 'pricing.cache_read_usd_per_mtok',
    label: '缓存读单价 (USD/Mtok)',
    type: 'number',
    step: 0.01,
    ph: '0',
    hint: '留空按 provider 默认比例折算（Anthropic 0.1x 输入价）',
  },
  {
    key: 'pricing.cache_write_usd_per_mtok',
    label: '缓存写单价 (USD/Mtok)',
    type: 'number',
    step: 0.01,
    ph: '0',
    hint: '留空按 provider 默认比例折算（Anthropic 1.25x 输入价）',
  },
]

export const MCP_STDIO_FIELDS: FieldSpec[] = [
  { key: 'command', label: '命令', required: true, ph: '如 npx' },
  { key: 'args', label: '参数', type: 'list-text', hint: '每行一个参数' },
  {
    key: 'env',
    label: '环境变量',
    type: 'kv-text',
    hint: '每行一个 KEY=VALUE（追加到进程环境）',
  },
  { key: 'cwd', label: '工作目录', hint: '留空继承 loom 的工作目录' },
]

export const MCP_HTTP_FIELDS: FieldSpec[] = [
  {
    key: 'url',
    label: 'URL',
    required: true,
    ph: 'https://mcp.example.com/mcp',
  },
  {
    key: 'headers',
    label: '请求头',
    type: 'kv-text',
    hint: '每行一个 KEY=VALUE；值支持 ${VAR} 引用',
  },
]

export const MCP_COMMON_FIELDS: FieldSpec[] = [
  {
    key: 'startup_timeout',
    label: '启动超时',
    ph: '30s',
    hint: 'Go duration 语法（如 30s）',
  },
  {
    key: 'tool_timeout',
    label: '工具调用超时',
    ph: '5m',
    hint: 'Go duration 语法（如 5m）',
  },
  {
    key: 'enabled_tools',
    label: '工具白名单',
    type: 'list-text',
    hint: '留空注册全部工具',
  },
  { key: 'disabled_tools', label: '工具黑名单', type: 'list-text' },
  {
    key: 'auto_review_tools',
    label: '自动审查工具',
    type: 'list-text',
    hint: '每行一个服务端工具名，如 date_resolve。留空 = MCP 需人工审批。只填写可信且参数可发送给审查模型的工具。',
  },
]

export const TABS: TabSpec[] = [
  { id: 'providers', label: '模型', icon: 'layer-group' }, // custom rendering (overview → detail, two levels)
  {
    id: 'limits',
    label: '限额与保护',
    icon: 'shield-halved',
    sections: [
      [
        '运行预算',
        [
          {
            key: 'limits.max_input_tokens',
            label: '回退上下文窗口',
            type: 'number',
            ph: '200000',
            hint: '模型未声明 context_window 时使用',
          },
          {
            key: 'limits.max_output_tokens',
            label: '单次输出上限',
            type: 'number',
            ph: '16384',
          },
          {
            key: 'limits.max_cost_usd',
            label: '成本上限 (USD)',
            type: 'number',
            step: 0.01,
            ph: '5.0',
            hint: '会话级累计估算成本，0 = 不限（需配置模型单价）',
          },
          {
            key: 'limits.max_tokens',
            label: 'Token 总预算',
            type: 'number',
            ph: '0',
            hint: '会话级累计 token，0 = 不限',
          },
          {
            key: 'limits.max_tool_output_bytes',
            label: '工具输出保留字节',
            type: 'number',
            ph: '49152',
          },
          {
            key: 'limits.max_artifact_bytes',
            label: 'Artifact 最大字节',
            type: 'number',
            ph: '104857600',
          },
        ],
      ],
      [
        '上下文压缩',
        [
          {
            key: 'context.utilization',
            label: '窗口利用率',
            type: 'number',
            step: 0.01,
            ph: '0.95',
          },
          {
            key: 'context.compact_trigger_ratio',
            label: '压缩触发线',
            type: 'number',
            step: 0.01,
            ph: '0.80',
          },
          {
            key: 'context.compact_target_ratio',
            label: '压缩目标',
            type: 'number',
            step: 0.01,
            ph: '0.50',
            hint: '必须小于触发线',
          },
          {
            key: 'context.notice_levels',
            label: '占用提醒档位',
            type: 'float-list',
            ph: '0.60, 0.75',
            hint: '逗号分隔，升序且小于触发线',
          },
        ],
      ],
      [
        '失控检测',
        [
          {
            key: 'runaway.max_repeated_calls',
            label: '重复调用上限',
            type: 'number',
            ph: '3',
          },
          {
            key: 'runaway.max_consecutive_failures',
            label: '连续失败上限',
            type: 'number',
            ph: '5',
          },
          {
            key: 'runaway.stall_warn_turns',
            label: '停滞提醒回合数',
            type: 'number',
            ph: '10',
            hint: '0 = 关闭',
          },
          {
            key: 'runaway.stall_timeout',
            label: '停滞看门狗',
            ph: '15m',
            hint: 'Go duration 语法；0 = 关闭',
          },
        ],
      ],
    ],
  },
  {
    id: 'permission',
    label: '权限与审批',
    icon: 'lock',
    sections: [
      [
        '审批',
        [
          {
            key: 'approval.mode',
            label: '默认审批模式',
            type: 'select',
            selectDefault: 'request-approval',
            options: [
              ['request-approval', 'Request approval（默认）'],
              ['auto-review', 'Approve for me'],
            ],
            optionHints: {
              'request-approval': '需要审批的工具调用会询问你。Full access 只能在会话中单独开启。',
              'auto-review': '符合条件的调用由模型审查；MCP 工具需单独加入自动审查列表。',
            },
          },
          {
            key: 'approval.review_model',
            label: '自动审查模型',
            ph: 'provider/model',
            hint: '可选，留空由服务端选择审查模型。',
          },
        ],
      ],
      [
        '沙箱隔离',
        [
          {
            key: 'sandbox.require_isolation',
            label: '强制沙箱隔离',
            type: 'bool',
            hint: '开启后禁止使用 Full access，也禁止单次工具调用退出沙箱。',
          },
        ],
      ],
      // Keep in sync with the Swift SettingsSpec.swift permission tab
      // and the sandbox section of internal/config/schema.go.
      [
        '沙箱网络',
        [
          {
            key: 'sandbox.network',
            label: '网络姿态',
            type: 'select',
            options: [
              ['', '默认（off）'],
              ['off', 'off · 按需申请联网'],
              ['proxy', 'proxy · 代理过滤 + 连接日志'],
              ['full', 'full · 不限制'],
            ],
            hint: '沙箱内命令的出站网络策略；改动需重启 loom 生效',
            optionHints: {
              '': 'off（默认）：出站与 DNS 默认拒绝，命令可声明 needs_network 并按当前审批模式在沙箱内申请联网',
              off: '出站与 DNS 默认拒绝，命令可声明 needs_network 并按当前审批模式在沙箱内申请联网',
              proxy:
                '出站一律经由 loom egress 代理：按域名规则过滤并逐条记录连接日志，沙箱内直连保持拒绝',
              full: '直接放行全部出站：无过滤、无连接日志，可见性最弱',
            },
          },
          {
            key: 'sandbox.proxy.unmatched',
            label: '未命中规则的域名',
            type: 'select',
            options: [
              ['', '默认（allow · 放行并记录）'],
              ['allow', 'allow · 放行并记录'],
              ['deny', 'deny · 白名单姿态'],
            ],
            hint: 'egress 代理对未匹配任何域名规则的目标采取的姿态（仅 proxy 模式生效）',
          },
          {
            key: 'sandbox.proxy.deny_private',
            label: '禁止代理拨号私网段',
            type: 'tristate',
            def: '关',
            hint: '阻止代理连接 RFC1918/CGNAT/ULA 私网地址；显式 allow 的 IP 字面量不受影响（仅 proxy 模式生效）',
          },
        ],
      ],
    ],
  },
  {
    id: 'agent',
    label: '智能体',
    icon: 'robot',
    sections: [
      [
        '系统提示词',
        [
          {
            key: 'prompt.extra',
            label: '附加指令',
            type: 'textarea',
            hint: '追加到内置系统提示词末尾',
          },
          {
            key: 'prompt.disable_builtin',
            label: '禁用内置提示词',
            type: 'bool',
          },
          {
            key: 'prompt.managed.name',
            label: '托管提示词名',
            hint: 'Langfuse 托管提示词（需配置追踪）',
          },
          {
            key: 'prompt.managed.label',
            label: '托管提示词标签',
            ph: 'production',
          },
        ],
      ],
      [
        '子智能体',
        [
          { key: 'subagent.enabled', label: '启用子智能体', type: 'tristate' },
          {
            key: 'subagent.model',
            label: '固定模型',
            ph: 'provider/model',
            hint: '留空跟随当前轮次模型',
          },
          {
            key: 'subagent.max_tokens',
            label: 'Token 上限',
            type: 'number',
            ph: '0',
            hint: '0 = 继承运行预算',
          },
          {
            key: 'subagent.max_output_tokens',
            label: '单次输出上限',
            type: 'number',
            ph: '8192',
          },
        ],
      ],
      [
        '长期记忆',
        [
          { key: 'memory.enabled', label: '启用记忆', type: 'tristate' },
          {
            key: 'memory.extract_model',
            label: '提取模型',
            ph: 'provider/model',
            hint: '建议用便宜快速的模型；留空跟随默认模型',
          },
          {
            key: 'memory.consolidation_model',
            label: '归纳模型',
            ph: 'provider/model',
          },
          {
            key: 'memory.max_jobs_per_run',
            label: '每轮任务上限',
            type: 'number',
            ph: '8',
          },
          {
            key: 'memory.run_interval',
            label: '流水线周期',
            ph: '30m',
            hint: '0 = 只在启动时运行一次',
          },
          { key: 'memory.min_session_idle', label: '会话静默阈值', ph: '1h' },
          { key: 'memory.max_session_age', label: '会话最大年龄', ph: '720h' },
        ],
      ],
      [
        '会话',
        [
          {
            key: 'sessions.title_model',
            label: '标题生成模型',
            ph: 'provider/model',
            hint: '首轮后运行一次生成会话标题；留空跟随会话自身模型，建议用便宜快速模型',
          },
          {
            key: 'sessions.auto_archive_after',
            label: '自动归档阈值',
            ph: '如 720h',
            hint: '超过该时长未活跃的会话自动归档（只读，可随时取消归档）；留空或 0 = 关闭',
          },
          {
            key: 'sessions.gc_archived_after',
            label: '归档保留时长',
            ph: '如 720h',
            hint: '归档超过该时长的会话被永久删除（含事件、检查点与文件变更历史）；留空或 0 = 永久保留',
          },
        ],
      ],
      [
        '文生图',
        [
          {
            key: 'image.enabled',
            label: '启用文生图',
            type: 'tristate',
            def: '自动',
            hint: '缺省：provider 与 model 都设置时启用',
          },
          {
            key: 'image.provider',
            label: '凭据 provider',
            hint: '复用其 base_url/api_key（须为 openai 类型）',
          },
          { key: 'image.model', label: '生图模型' },
          { key: 'image.size', label: '默认尺寸', ph: '如 1024x1024' },
          {
            key: 'image.quality',
            label: '默认质量',
            type: 'select',
            options: [
              ['', '自动'],
              ['low', 'low'],
              ['medium', 'medium'],
              ['high', 'high'],
            ],
          },
        ],
      ],
    ],
  },
  { id: 'skills', label: 'Skills', icon: 'puzzle-piece' }, // custom rendering (config + runtime discovery views)
  { id: 'mcp', label: 'MCP', icon: 'plug' }, // custom rendering (overview → detail, two levels)
  {
    id: 'kb',
    label: '知识库',
    icon: 'database',
    sections: [
      [
        '连接',
        [
          {
            key: 'knowledge_base.enabled',
            label: '启用知识库',
            type: 'tristate',
            def: '自动',
            hint: '自动 = 有 base_url 即启用；修改需重启生效',
          },
          {
            key: 'knowledge_base.base_url',
            label: '服务地址',
            ph: 'http://127.0.0.1:8200',
            hint: 'minisearch v2 REST 地址',
            required: true,
          },
          {
            key: 'knowledge_base.api_key',
            label: 'API 密钥',
            type: 'password',
            revealRef: { kind: 'knowledge_base' },
            hint: 'minisearch bearer token（msk_…）；--auth=off 时留空',
          },
          {
            key: 'knowledge_base.timeout',
            label: '请求超时',
            ph: '10s',
            hint: 'Go duration 语法，范围 1s–60s',
          },
        ],
      ],
      [
        '检索',
        [
          {
            key: 'knowledge_base.default_top_k',
            label: '默认返回数',
            type: 'number',
            ph: '5',
            hint: '范围 1–20',
          },
          {
            key: 'knowledge_base.default_collection',
            label: '默认集合',
            ph: '留空取第一个',
          },
          {
            key: 'knowledge_base.collections',
            label: '集合列表',
            type: 'pair-list',
            rows: 4,
            ph: 'name: 描述（每行一个）',
            hint: '至少一个；描述会写入工具 schema 帮助模型按主题路由',
            required: true,
          },
        ],
      ],
    ],
  },
  {
    id: 'system',
    label: '系统',
    icon: 'gear',
    sections: [
      [
        '开发工具链',
        [
          {
            key: 'tools.path_extra',
            label: '额外 PATH 目录',
            type: 'list-text',
            rows: 3,
            ph: '~/corp/bin',
            hint: '每行一个绝对路径（支持 ~/ 前缀）；优先于所有内置候选目录，保存即热应用',
          },
        ],
      ],
      [
        'Langfuse 追踪',
        [
          {
            key: 'tracing.enabled',
            label: '启用追踪',
            type: 'tristate',
            def: '自动',
            hint: '自动 = 填齐服务地址与公钥/密钥后启用；关闭可保留凭据并临时停用',
          },
          {
            key: 'tracing.host',
            label: '服务地址',
            ph: 'https://langfuse.internal',
          },
          {
            key: 'tracing.public_key',
            label: '公钥',
            type: 'password',
            revealRef: { kind: 'tracing', field: 'public_key' },
          },
          { key: 'tracing.public_key_env', label: '公钥环境变量' },
          {
            key: 'tracing.secret_key',
            label: '密钥',
            type: 'password',
            revealRef: { kind: 'tracing', field: 'secret_key' },
          },
          { key: 'tracing.secret_key_env', label: '密钥环境变量' },
          { key: 'tracing.environment', label: '环境标签', ph: 'dev' },
          {
            key: 'tracing.include_content',
            label: '上送对话原文',
            type: 'tristate',
          },
          {
            key: 'tracing.user',
            label: '归属用户',
            hint: '留空依次取 git user.email、$USER',
          },
        ],
      ],
      [
        '局域网分享',
        [
          {
            key: 'share.enabled',
            label: '开启局域网分享',
            type: 'tristate',
            def: '关闭',
            hint: '保存后立即生效（热应用）；监听仅暴露只读分享页，不挂管理 API',
          },
          {
            key: 'share.listen',
            label: '监听地址',
            ph: '0.0.0.0:7681',
            hint: '固定端口使分享链接跨重启存活；0.0.0.0 = 所有接口，也可绑特定接口 IP',
          },
        ],
      ],
      [
        '日志',
        [
          {
            key: 'logging.max_file_mb',
            label: '单日志文件上限 (MiB)',
            type: 'number',
            ph: '2048',
          },
          {
            key: 'logging.max_total_mb',
            label: '日志总量上限 (MiB)',
            type: 'number',
            ph: '10240',
          },
        ],
      ],
      [
        '网页搜索（可选）',
        [
          {
            key: 'web_search.enabled',
            label: '启用网页搜索（默认关，需重启）',
            type: 'tristate',
            def: '关',
            hint: '修改需重启 loom 生效；未指定后端时使用无密钥 DuckDuckGo（可能被反爬拦截）',
          },
          {
            key: 'web_search.provider',
            label: '搜索后端',
            type: 'select',
            options: [
              ['', '默认（duckduckgo · 无密钥）'],
              ['brave', 'brave（需要 API Key）'],
              ['tavily', 'tavily（需要 API Key）'],
              ['duckduckgo', 'duckduckgo（无密钥）'],
            ],
          },
          {
            key: 'web_search.api_key',
            label: 'API 密钥',
            type: 'password',
            revealRef: { kind: 'web_search' },
            hint: 'brave / tavily 必填，与「密钥环境变量」互斥',
          },
          {
            key: 'web_search.api_key_env',
            label: '密钥环境变量',
            ph: '如 BRAVE_SEARCH_API_KEY',
            hint: '只存变量名，启动时读取值',
          },
        ],
      ],
      [
        '浏览器',
        [
          {
            key: 'browser.enabled',
            label: '启用浏览器工具',
            type: 'tristate',
            def: '开',
            hint: '默认启用；关闭后浏览器工具不再注册',
          },
          {
            key: 'browser.chrome_path',
            label: 'Chrome 路径',
            ph: '留空自动探测',
            hint: 'Chrome/Chromium 二进制路径；留空时自动探测系统常见位置',
          },
          {
            key: 'browser.cdp_url',
            label: 'CDP 远程地址',
            ph: 'ws://127.0.0.1:9222',
            hint: '远程 Chrome DevTools Protocol 地址；设置后连接外部 Chrome 而非本地启动（可绕过反爬验证）',
          },
          {
            key: 'browser.idle_ttl',
            label: '空闲回收时间',
            ph: '5m',
            hint: '浏览器实例空闲超过此时间后自动关闭（Go 时长语法）',
          },
          {
            key: 'browser.nav_timeout',
            label: '导航超时',
            ph: '30s',
            hint: 'Go duration 语法，范围 5s–2m',
          },
          {
            key: 'browser.screenshot_quality',
            label: '截图质量',
            type: 'number',
            ph: '80',
            hint: 'JPEG 质量，范围 10–100',
          },
          {
            key: 'browser.viewport_width',
            label: '视口宽度',
            type: 'number',
            ph: '1280',
          },
          {
            key: 'browser.viewport_height',
            label: '视口高度',
            type: 'number',
            ph: '720',
          },
        ],
      ],
      [
        '终端界面（TUI）',
        [
          {
            key: 'ui.icons',
            label: '图标集',
            type: 'select',
            options: [
              ['', '默认（nerd）'],
              ['nerd', 'nerd（Nerd Font）'],
              ['plain', 'plain（纯文本）'],
            ],
          },
          {
            key: 'ui.alt_screen',
            label: '使用备用屏幕',
            type: 'bool',
            hint: '退出后恢复滚屏',
          },
        ],
      ],
    ], // workspaces appended as a custom section (SystemExtras)
  },
]

// Config sections of the skills tab (assigned to the global scope)
export const SKILLS_CONFIG_FIELDS: FieldSpec[] = [
  { key: 'skills.enabled', label: '启用技能', type: 'tristate' },
  {
    key: 'skills.extra_roots',
    label: '额外搜索目录',
    type: 'list-text',
    hint: '每行一个目录；支持 ~ 开头自动展开为家目录',
  },
]

// The "startup model" field at the top of the providers tab (assigned to the global scope)
export const DEFAULT_MODEL_FIELD: FieldSpec = {
  key: 'default',
  label: '默认模型',
  ph: 'provider/model',
  hint: '留空取第一个 provider 的默认模型',
}

// Registry of all global-scope fields (collected by spec on save)
export function globalFieldSpecs(): FieldSpec[] {
  const out: FieldSpec[] = [DEFAULT_MODEL_FIELD, ...SKILLS_CONFIG_FIELDS]
  for (const tab of TABS) {
    for (const [, fields] of tab.sections || []) out.push(...fields)
  }
  return out
}
