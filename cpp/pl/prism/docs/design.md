# Prism 设计文档

Prism 是一个基于 C++20、面向 Trino 兼容 SQL 的 OLAP 查询引擎。项目以高性能 SQL Frontend 为起点，目标是逐步形成包含语义分析、逻辑与物理优化、向量化执行、Connector 扩展和分布式调度的完整查询系统。

一期交付单机查询能力，但计划表示、执行模型和数据分布抽象从一开始就为分布式扩展保留边界，避免在单机完成后再整体重写执行器。

本文同时描述目标架构和当前实现。目标目录或模块的存在不代表对应功能已经实现。

## 1. 项目定位

Prism 主要解决以下问题：

1. 兼容 Trino SQL，并保留高性能多方言解析与输出能力。
2. 将 SQL 转换为经过名称绑定和类型检查的逻辑计划。
3. 通过规则优化和代价优化生成高效的物理计划。
4. 使用列式、批处理执行模型完成单机 OLAP 查询。
5. 将同一物理执行内核扩展到多 Worker 的分布式查询。
6. 通过 Catalog 和 Connector SPI 接入不同数据源，而不是绑定单一存储格式。

SQL 方言改写仍是项目能力之一，但它不再是项目的最终边界。Parser、AST 和 Unparser 共同构成查询引擎的 Frontend。

## 2. 目标与阶段非目标

### 2.1 总体目标

- SQL 兼容：以 Trino 476 的 SqlBase.g4 为初始语法基线，逐步覆盖查询、DML、DDL、DCL 和会话管理。
- 正确语义：建立独立的作用域、Symbol、类型推导、函数解析、隐式转换和 NULL 语义。
- 高性能 Frontend：使用零拷贝 Token、Arena AST、NodeKind 标签和静态类型转换，避免节点级引用计数和虚函数热点。
- 可优化计划：区分未绑定计划、绑定逻辑计划、物理计划和 PlanFragment。
- 向量化执行：以 Page 和 ColumnVector 为数据单位，支持并行 Scan、Join、Aggregation、Sort 和 Window。
- 单机先行：先完成可验证的单机端到端查询，再增加 RPC 和集群调度。
- 分布式可扩展：物理计划显式描述 Partitioning、Ordering 和 Distribution，Exchange 是一等物理算子。
- 数据源可扩展：核心引擎通过 opaque handle 和 Connector SPI 使用外部元数据及数据。
- 可观测和可验证：提供分阶段 EXPLAIN、算子指标、计划不变量检查和端到端正确性测试。

### 2.2 一期非目标

一期聚焦单机 OLAP 最小闭环，不追求一次性对齐完整 Trino：

- 不实现 OLTP、高并发点更新或通用事务存储引擎。
- 不自研新的表格式和文件格式，优先通过 Connector 使用现有数据源。
- 不要求立即覆盖全部 Trino 语法、内置函数和复杂类型。
- 不引入分布式 RPC、服务发现和远程任务容错。
- 不优先实现 Codegen、Spill、自适应执行和完整 Cascades。
- 不以计划能够打印代替查询能够正确执行。

这些能力可以在核心语义、IR 和执行模型稳定后逐步加入。

## 3. 当前实现状态

| 能力 | 当前状态 |
| ---- | -------- |
| Ragel Lexer、零拷贝 Token、关键字识别 | 已实现 |
| 递归下降 Parser、Arena AST、源起始位置 | 已实现，语法覆盖持续完善 |
| AST dump、Trino/Spark SQL 输出 | 已实现 |
| 不依赖 Catalog 的结构化 AstToPlan | 已实现，表达式仍借用 AST |
| Parser 和 Printer 性能基准 | 已实现 |
| 查询引擎目标目录和 Bazel package 骨架 | 已建立 |
| 独立类型系统、Catalog 和绑定计划 IR | 待实现 |
| 语义分析和优化器 | 待实现 |
| 向量化执行器和 Connector | 待实现 |
| 分布式 Coordinator、Worker 和 RPC Exchange | 待实现 |

当前 AstToPlan 是纯结构转换，不执行名称绑定、类型推导或代价优化，因此不能视为最终查询优化器或可执行计划。

## 4. 总体架构

### 4.1 编译链路

```
SQL
  │
  ▼
syntax：Lexer / Parser / AST
  │
  ▼
planner/logical_builder
  │  Unresolved LogicalPlan
  ▼
semantic：Scope / Binder / Type Analysis
  │  Bound LogicalPlan
  ▼
optimizer：Rules / Stats / Cost / Memo
  │  Optimized LogicalPlan
  ▼
planner/physical_planner
  │  PhysicalPlan
  ▼
planner/distributed_planner
  │  PlanFragment 集合
  ▼
Coordinator / Scheduler
```

AST 同时可以进入 dialect 和 printer，用于 Trino 规范化输出和 Spark 等目标方言改写。方言输出不经过执行计划。

### 4.2 执行链路

```
PlanFragment
  │
  ▼
Stage / Task / Split 调度
  │
  ▼
execution：Driver / Pipeline / Operator
  │                         │
  ▼                         ▼
vector：Page / Block     connector：PageSource
  │
  ▼
LocalExchange 或 RemoteExchange
  │
  ▼
QueryResult
```

Worker 只理解物理计划、PlanFragment、向量化数据和 Connector SPI，不依赖 AST、Parser 或逻辑优化器。Exchange 按并行和分区需要出现，简单单机查询可以直接输出结果，不强制经过 Exchange。

### 4.3 单机与分布式共用执行模型

一期允许 Coordinator、Scheduler 和 Worker 在同一进程中运行：

- 使用本地 Scheduler 创建 Task。
- 使用 LocalExchange 和内存队列传输 Page。
- Connector 返回本地 Split。
- 物理执行器按照 Pipeline 和 Driver 运行。

分布式阶段优先替换外围实现：

- 本地服务发现替换为集群 Discovery。
- 本地 Scheduler 扩展为集群 Scheduler。
- 内存 Exchange 扩展为 RPC Exchange。
- 单进程 Worker 扩展为独立 Worker 进程。

核心执行器不维护两套完全独立的单机和分布式算子逻辑。

## 5. 目录结构与模块职责

目标目录如下，现有 Frontend 代码在对应 IR 落地时分阶段迁移，不在模块骨架阶段集中搬动。

```
cpp/pl/prism/
├── api/                    # Session、QueryEngine、QueryResult
├── common/                 # Source、Error、通用内存设施
├── syntax/                 # Token、Lexer、AST、Parser
├── dialect/                # 方言配置和函数映射
├── printer/                # AST SQL 输出
├── type/                   # 类型、值、Coercion、函数签名
├── catalog/                # Catalog、Table、Column、统计和布局
├── plan/
│   ├── expr/               # 与 AST 分离的绑定表达式 IR
│   ├── logical/            # 逻辑关系算子
│   ├── physical/           # 物理执行算子
│   └── explain/            # 各阶段计划输出
├── semantic/               # Scope、Binder、名称和函数解析
├── optimizer/              # Rule、Memo、Stats、Cost、Property
├── planner/
│   ├── logical_builder/    # AST 到未绑定逻辑计划
│   ├── physical_planner/   # 逻辑计划到物理计划
│   └── distributed_planner/# 物理计划到 PlanFragment
├── vector/                 # Block、Page、Builder、Encoding
├── connector/              # Connector SPI 和具体实现
├── execution/              # Operator、Pipeline、Memory、LocalExchange
├── distributed/            # Fragment、Scheduler、Coordinator、Worker、RPC
├── server/                 # 常驻查询服务
├── cli/                    # parse、ast、print、plan、execute
├── testing/                # 计划和执行测试设施
├── benchmark/              # Frontend 与后续执行基准
├── testdata/               # SQL 黄金语料
├── docs/                   # 设计与性能文档
└── ut/                     # 单元测试
```

### 5.1 plan、planner 和 optimizer 的边界

| 模块 | 核心职责 | 典型内容 |
| ---- | -------- | -------- |
| plan | 定义计划是什么 | 节点、表达式、Schema、Symbol、PlanStore、遍历和校验 |
| planner | 在不同计划表示之间转换 | AST 到逻辑、逻辑到物理、物理到 Fragment |
| optimizer | 在同一计划阶段内做等价优化 | 谓词下推、列裁剪、表达式简化、Join Reorder |

plan 是优化器、规划器和执行器共享的数据契约，不负责决定应该生成哪种计划。例如，plan 只定义 HashJoin 的输入、连接键和输出 Schema；是否选择 HashJoin 由物理规划器结合代价模型决定。

planner 负责跨阶段转换：

- logical_builder 将 AST 转换为未绑定逻辑计划。
- physical_planner 将优化后的逻辑计划转换为物理计划，选择 HashJoin、TopN、Partial/Final Aggregation 等执行算法和拆分方式。
- distributed_planner 插入 Exchange、确定数据分区并切分 PlanFragment。

optimizer 接收逻辑计划并返回语义等价的逻辑计划。物理规划器可以使用 optimizer/cost 和 optimizer/property，但不承担谓词下推和列裁剪等逻辑改写。

代码归属采用以下规则：

- 新增节点、表达式或计划属性，放在 plan。
- 将一种计划表示转换为另一种计划表示，放在 planner。
- 对同一层计划进行语义等价改写，放在 optimizer。

### 5.2 依赖规则

```
syntax ──────────不依赖任何查询上层模块
plan ────────────不依赖 AST 和 execution
optimizer ───────依赖 plan、catalog、type
planner ─────────依赖 syntax、semantic、plan、optimizer
vector ──────────独立于 execution 和具体 Connector
connector/api ───依赖 catalog、type、vector
execution ───────依赖 plan/physical、vector、connector/api
worker ──────────依赖 execution 和 distributed/fragment
```

其他约束：

- execution 不依赖 Parser、Binder 和 Optimizer。
- optimizer 不依赖 RPC 和具体 Connector。
- 具体 Connector 不反向依赖 Coordinator。
- 只有 API 和 Coordinator 组装完整编译链路。
- 不建立所有模块共同依赖的巨型 util 包。

## 6. SQL Frontend

### 6.1 Lexer 和 Token

Lexer 当前使用 Ragel 生成 scanner，关键字识别采用排序表和二分查找。Token 只保存源文本区间，不复制标识符或字面量内容。

```cpp
struct Token {
    TokenType type;
    uint32_t offset;
    uint32_t length;
    uint32_t line;
    uint32_t column;

    std::string_view text(std::string_view source) const;
};
```

设计约束：

- Token 文本零拷贝，但 Token 数组本身仍有内存分配。
- 原始 SQL 必须比 Token 和所有引用它的 AST 节点活得更久。
- 保留字由 Lexer 识别，非保留字由 Parser 根据语法位置解释。
- 注释和空白不属于普通 Token 的语义输出；未来如需无损格式保留，应单独设计 trivia，而不是混入 AST 节点。

### 6.2 Parser

Parser 使用递归下降和 precedence climbing。构造时物化完整 Token 数组，以支持 lookahead 和局部 speculative parse。

主要设计点：

- 表达式按照运算符优先级分层解析。
- Lambda、NEAREST 等少数歧义位置使用局部推测解析和回溯。
- 查询、表达式和关系可以递归嵌套。
- 当前语法错误通过内部 ParseAbort 中止本次解析，不是 statement 级 panic recovery。
- 完整 Trino 语法覆盖是持续目标，不能仅根据关键字或 NodeKind 数量推断已支持全部语句。

### 6.3 AST 内存模型

AST 节点由 Parser 内部的 Arena 分配，节点之间使用非 owning 裸指针。列表使用连续 Arena 数组：

```cpp
template <typename T>
struct AstList {
    T* data;
    uint32_t size;
};
```

节点通过 NodeKind 和静态类型转换分派，不在热点路径使用虚函数或每节点 shared_ptr。节点析构后由 Arena 批量回收内存。

文本字段采用按需零拷贝：

- Identifier、NamePart 和字面量使用 string_view 引用原始 SQL。
- 多单词类型等少量字段引用连续源文本切片。
- 复合节点通常只保存子节点和语义字段，不为每个节点复制 raw SQL。
- 当前 Node 只保存起始 SourceLocation，没有通用的结束位置。

当前生命周期约束：

- AST 依赖 Parser 对象和原始 SQL 存活。
- 当前 AstToPlan 结果依赖 AstToPlan、原 AST 和原始 SQL 存活。
- ParseResult 或 PlanResult 中的 root 不是独立 owning 句柄。

### 6.4 Source Document 演进

Frontend 下一阶段引入 AstDocument，集中持有：

- 不可变原始 SQL。
- AST Arena。
- root 和解析错误。
- 可选的行首索引及 SourceSpan 信息。

需要任意节点原始 SQL 时，优先保存开始和结束 offset，再统一从 AstDocument 取 string_view，而不是在每个节点重复保存字符串或完整 string_view。

SourceSpan 表示节点在原始输入中的来源，不是节点被改写后的权威文本。新建或改写节点必须允许无来源区间。

### 6.5 AST 与方言输出

AST 支持结构 dump 和 SQL 输出。Trino 输出用于规范化及 round-trip 测试，Spark 等方言通过配置和结构改写处理差异。

已知结构性差异包括：

| Trino | Spark SQL |
| ----- | --------- |
| UNNEST(arr) | LATERAL VIEW explode(arr) |
| approx_distinct(x) | approx_count_distinct(x) |
| VARCHAR | STRING |
| ASC 默认 NULLS LAST | ASC 默认 NULLS FIRST |
| regexp_extract(x, p) 默认 group 0 | regexp_extract 需要显式 group |

当前 round-trip 目标是语义和结构等价，不保证逐字节保留原始空白与注释。

## 7. 类型、Catalog 与语义分析

### 7.1 类型系统

类型系统独立于 AST 和执行向量，负责描述：

- BOOLEAN、整数、浮点、DECIMAL、VARCHAR 等基础类型。
- DATE、TIMESTAMP、时区间隔等时间类型。
- ARRAY、MAP、ROW 等复杂类型。
- 函数签名和返回值推导。
- 通用类型比较与显式、隐式 Coercion。

执行向量是类型的物理编码，不反向定义 SQL 类型语义。表达式 nullability 由语义分析根据输入列和表达式规则推导，不作为物理类型的固有属性。

### 7.2 Catalog

Catalog 提供编译期元数据，不读取实际行数据：

- Catalog、Schema、Table 和 Column 解析。
- TableHandle 和 ColumnHandle。
- 表与列统计信息。
- 分区、分桶、排序等布局属性。
- 后续的事务句柄和权限检查入口。

核心计划只保存 opaque handle，不依赖某个具体文件格式或远端 Catalog 实现。Catalog 是 Binder 和 Optimizer 使用的引擎侧 facade，ConnectorMetadata 是对应的数据源 SPI；前者负责统一会话、解析和错误语义，后者提供实际元数据，两者不是两套独立维护的元数据存储。

### 7.3 Semantic Analyzer

Binder 将未绑定计划转换为 Bound LogicalPlan，负责：

1. Catalog、Schema、Table 和 Column 解析。
2. CTE、子查询、Join、Lambda 的作用域管理。
3. 字段引用、别名和歧义检查。
4. 函数重载与隐式类型转换。
5. SELECT 星号展开和输出 Schema 构造。
6. 聚合、窗口和 GROUP BY 合法性检查。
7. 表达式确定性、nullability 等属性分析。
8. SQL NULL 三值逻辑、时间类型和 DECIMAL 等语义检查。

绑定后的字段引用使用查询内唯一 Symbol，而不是继续依赖名称字符串。执行阶段只使用 Symbol 对应的列下标和类型。

## 8. 查询计划 IR

### 8.1 计划阶段

| 表示 | 含义 | 下游消费者 |
| ---- | ---- | ---------- |
| AST | 用户写下的 SQL 结构 | logical_builder、dialect、printer |
| Unresolved LogicalPlan | 已转换成关系算子，但名称和类型未绑定 | Semantic Analyzer |
| Bound LogicalPlan | 名称、Symbol、函数和类型已明确 | Optimizer |
| Optimized LogicalPlan | 完成逻辑等价改写和逻辑层代价选择 | Physical Planner |
| PhysicalPlan | 已确定 Join、Aggregate、Sort 等算法 | 本地执行器或 Distributed Planner |
| PlanFragment | 按 Exchange 和分区边界切分的物理计划 | Scheduler 和 Worker |

### 8.2 与 AST 解耦

现有 AstToPlan 借用 AST Expression，适合轻量结构计划。真正的 Bound Plan 不再持有 AST 指针，而是使用独立表达式 IR：

```
VariableRef { Symbol, Type }
Literal     { Type, Value }
Call        { FunctionId, Args, Type }
Cast        { Input, TargetType }
Logical     { AND, OR, NOT }
```

这样优化器不需要反复处理引号、别名、大小写和语法优先级。若后续诊断只需要结构化错误，AST Document 可以在绑定完成后释放；若仍需展示原始 SQL，则由 QueryContext 保留 AstDocument 或不可变 SourceText，不能只保留失去文本的 SourceSpan。

### 8.3 节点存储和所有权

AST 保留 Arena 加裸指针。优化器 IR 可以使用查询级 PlanStore、ExprStore 和类型化 NodeRef、ExprRef：

- ID 稳定，便于关系统计、类型、规则和来源信息。
- 节点内存由查询级存储统一管理。
- 不保存 parent 指针，避免循环引用和失效。
- 分析结果放在 Store 的 side table，而不是无限膨胀节点基类。
- 优化中间代必须受 Memo、迭代上限和查询生命周期约束，并通过回收不可达节点或复制存活子图等方式避免无界积累。

最终 PhysicalPlan 可以固定为紧凑、不可变的查询级计划表示，供 Worker 使用。

## 9. Optimizer

### 9.1 规则优化

一期优先实现收益稳定且容易验证的规则：

- 常量折叠和表达式规范化。
- 布尔表达式简化。
- 连续 Filter 合并和无用 Project 消除。
- 谓词下推和列裁剪。
- Limit、TopN 下推。
- 简单 Projection 内联。
- 基础子查询展开和 IN 到 SemiJoin 转换。

规则必须声明适用条件，并具备收敛策略。优化器设置最大迭代次数，避免两个规则反复生成对方可继续改写的形态。

### 9.2 代价优化

统计信息至少包括：

- 表行数。
- 列 NULL 比例。
- NDV。
- 最小值、最大值和平均宽度。
- 后续增加直方图和数据倾斜信息。

代价模型逐步覆盖：

- Filter 选择率。
- Join 和 Aggregation 输出行数。
- Hash 表内存需求。
- Sort 和 TopN 成本。
- Shuffle 数据量和网络成本。
- Connector 提供的 Scan 成本。

Join Reorder 先支持 Inner Join 的贪心或小规模动态规划，再扩展外连接和更复杂图搜索。Memo 和完整 Cascades 在规则数量及等价计划规模确有需要时引入。

### 9.3 物理属性

优化和物理规划显式处理：

- DistributionProperty。
- PartitioningProperty。
- OrderingProperty。
- GroupingProperty。

当子计划不能满足父算子的要求时，通过 Enforcer 插入 Exchange、LocalExchange、Sort 或 Gather。分布式 Shuffle 不是计划完成后的额外补丁。

## 10. 向量化执行器

### 10.1 数据表示

执行器以 Page 为批次、以 ColumnVector 为列，避免在热点路径中逐行创建通用 Value 对象。

```
Page
 ├── ColumnVector 0
 ├── ColumnVector 1
 ├── ...
 └── rowCount
```

列编码逐步支持：

- 定长和变长普通列。
- NULL bitmap。
- Dictionary。
- Constant 和 RLE。
- ARRAY、MAP、ROW 的嵌套列。

Connector、ExpressionEvaluator、Operator 和 Exchange 共用 vector 模块，避免数据进入执行器后重复转换。

### 10.2 算子与 Pipeline

单机最小算子集合：

- TableScan 和 Values。
- Filter 和 Project。
- HashAggregation。
- HashJoin。
- Sort、TopN 和 Limit。
- Union。
- LocalExchange。

Driver 执行一条 Pipeline，Pipeline 由 Source、Transform 和 Sink 组成。HashJoin 等阻塞算子必须明确 build 和 probe 的依赖关系，避免调度死锁。

执行器从一开始提供：

- 有界队列和 backpressure。
- 查询取消和错误传播。
- 输入输出 Page 数和行数统计。
- CPU、Wall Time 和峰值内存指标。
- Query、Task、Operator 分层内存统计。

### 10.3 表达式求值

ExpressionEvaluator 消费绑定后的表达式 IR，对整列执行操作：

- 常量表达式在编译期或批次级折叠。
- 基础表达式先采用向量化解释执行。
- 明确处理 NULL 传播和三值逻辑。
- 常用函数可以按类型和编码提供专用 kernel。
- Codegen 只作为后续性能优化，不作为一期正确性的前提。

### 10.4 内存管理

编译期 Arena 与执行期内存池分离：

- Arena 管理 AST 或计划节点。
- QueryMemoryPool 管理查询总预算。
- TaskMemoryPool 管理单个 Task。
- Operator 内存用于 Hash 表、Sort buffer 和 Exchange queue。

一期可以只统计并限制内存，后续再实现 Spill，但接口不能把内存视为无限资源。

## 11. Connector

Connector 将数据源能力拆成三类接口：

| 接口 | 职责 |
| ---- | ---- |
| ConnectorMetadata | 表、列、统计和布局元数据 |
| ConnectorSplitManager | 将表拆成可并行调度的 Split |
| ConnectorPageSource | 读取一个 Split 并产生 Page |

核心引擎使用 CatalogHandle、TableHandle、ColumnHandle 和 ConnectorSplit，不直接依赖 Parquet、Iceberg、JDBC 或本地文件实现。

推荐实现顺序：

1. MemoryConnector，用于语义、优化器和执行器测试。
2. 本地文件 Connector，用于真实 Scan 和性能测试。
3. Parquet、Iceberg、JDBC 等独立 Connector。

谓词和列裁剪通过标准 SPI 传递；数据源不支持下推时由通用执行算子完成，部分下推时必须返回并执行 residual predicate 或剩余 Projection，保证结果不依赖 Connector 的下推能力。

## 12. 分布式执行

### 12.1 核心概念

| 概念 | 含义 |
| ---- | ---- |
| PhysicalPlan | 完整物理计划 |
| PlanFragment | 由 Exchange 边界切分的一段计划 |
| Stage | 一个 Fragment 的一组执行实例 |
| Task | Stage 在某个 Worker 和分区上的执行实例 |
| Split | Connector 提供的一份可调度输入 |
| Driver | Task 内的一条执行 Pipeline |

QueryId、StageId、TaskId 和 PlanNodeId 在编译、调度、执行和指标中保持稳定，便于诊断。

### 12.2 Exchange 和分区

RemoteExchange 传输 Page，而不是逐行 RPC。常见分区方式包括：

- Hash partitioning，用于 Join 和 Aggregation Shuffle。
- Broadcast，用于小表复制。
- Single partition，用于最终汇总。
- Arbitrary 或 Connector 提供的特殊布局。

Partitioned Join 和 Broadcast Join 由代价模型选择。分布式 Aggregation 通常采用 Local Partial、Exchange 和 Final Aggregation。分布式 TopN 采用局部 TopN 后合并，而不是先汇总全部数据。

### 12.3 容错边界

一期只要求本地错误传播和查询取消。分布式后续依次加入：

- Worker 心跳和故障检测。
- Task 失败传播和有限重试。
- Exchange 数据生命周期管理。
- 查询级资源清理。
- 更完整的 Stage 重试和容错策略。

容错语义必须明确，不能通过静默重放非确定性任务制造重复或错误结果。

## 13. API、EXPLAIN 与可观测性

对外 API 逐步提供：

- Session：默认 Catalog、Schema、时区和查询配置。
- QueryEngine：编译、执行、取消和结果读取。
- QueryResult：以 Page 或批次形式返回数据。
- QueryContext：查询级资源、错误和指标。
- 分阶段错误：语法、语义、优化、调度和执行错误分别报告。

EXPLAIN 至少支持：

```
LOGICAL       绑定后的未优化逻辑计划
OPTIMIZED     优化后的逻辑计划
PHYSICAL      物理算子和属性
FRAGMENTED    PlanFragment、Exchange 和 Stage 依赖
```

执行指标按 Query、Stage、Task、Pipeline 和 Operator 分层聚合。优化器调试还应支持查看规则命中、计划估算行数和实际行数对比。

## 14. 性能设计与基准

### 14.1 Frontend 基准与时效性

2026 年 9 月 14 日在 Apple M4 Pro、release 构建下采集的历史基线为：

| 阶段 | 历史基线 |
| ---- | -------- |
| Lex | 约 140 到 183 MB/s |
| Parse | 约 70 到 79 MB/s |
| Parse 加 Print | 约 63 到 69 MB/s |
| Plan 增量 | 约 0.4 ns/B |

该基线中，1.2 KB 查询的单次 Parse 约 15.6 µs。小查询固定开销包括 Token 数组和首个 Arena block，不能继续沿用早期小于 10 µs 的已实现结论。

2026 年 12 月 13 日在更新后的 Parser、macOS 27.2.1 和 Homebrew clang 23.1.7 下进行了两次复验，Parse 大致为 59 到 71 MB/s。部分 Print 和 Plan 批次出现 nanobench 不稳定提示，因此这组数字只用于确认量级，不用于宣称精确回归幅度。历史环境、当前复验范围和对比限制见 docs/benchmark.md。

上述数字只代表 Frontend，不代表查询执行吞吐，也不代表 Optimizer 或分布式执行性能。

### 14.2 后续性能工作

Frontend 仍有明确优化空间：

- Token 数组预分配和内存占用。
- 临时 vector 到 Arena AstList 的二次复制。
- SourceLocation 和 SourceSpan 的紧凑表示。
- 节点字段、枚举和布尔值的布局。
- 关键字和表达式热点路径。

执行器建立独立基准：

- Page 扫描、Filter、Project 和表达式 kernel。
- HashJoin 和 HashAggregation 的吞吐及内存。
- LocalExchange 并行扩展性。
- TPC-H 的端到端延迟和 CPU。
- 分布式 Shuffle 吞吐和网络放大。

所有优化优先依据 release 基准和 profile，不以牺牲语义正确性换取局部数字。

## 15. 测试策略

### 15.1 已有测试

- Lexer、Parser、Printer 和 AstToPlan 单元测试。
- Trino 官方语料导出的黄金测试。
- Parse 成功和 AST round-trip 结构等价检查。
- Trino 与 Spark 输出对拍语料。
- Parser 和 Printer 性能基准。

### 15.2 查询引擎新增测试

语义与类型：

- 作用域、别名、CTE 和关联子查询。
- 函数重载、Coercion 和错误位置。
- NULL 三值逻辑、时间类型和复杂类型。

计划与优化器：

- 每条规则的适用和不适用用例。
- 优化前后 Schema 与语义不变量。
- 规则迭代收敛和确定性输出。
- 统计估算和 Join Reorder 的代价用例。

执行器：

- 每个算子的空输入、单行、大批次和 NULL 用例。
- HashJoin build/probe 生命周期和取消测试。
- Page 编码、内存所有权和 Exchange backpressure。
- 与 DuckDB 或 Trino 的差分结果验证，逐条处理方言和语义差异。
- TPC-H 正确性优先，随后建立性能回归。

分布式：

- Fragment 切分和 Partitioning 属性测试。
- 本地与远程 Exchange 结果一致性。
- Worker 失败、取消和资源清理测试。
- 单机与多 Worker 的结果一致性。

Fuzz 继续用于 AST 输出再解析，并扩展到随机表达式和随机小计划的执行等价性检查。

## 16. 实施路线

阶段以可验证的出口条件划分，不以目录创建或接口数量作为完成标准。

| 阶段 | 主要内容 | 出口条件 |
| ---- | -------- | -------- |
| P0 | Frontend 加固 | AstDocument 明确所有权，SourceSpan 和生命周期测试完备，现有 Frontend 测试保持通过 |
| P1 | 类型、Catalog、绑定 IR | 简单 SELECT 完成名称绑定、类型检查和分阶段 EXPLAIN |
| P2 | 单机最小执行闭环 | MemoryConnector 上正确执行 Scan、Filter、Project、Aggregate、Join，跑通 TPC-H 子集 |
| P3 | 单机优化与并行 | 基础 RBO、初步 CBO、Join Reorder、LocalExchange 和内存统计可用 |
| P4 | 分布式骨架 | 多 Worker 执行 Fragment，支持 RPC Exchange、Shuffle、分布式 Join 和 Aggregation |
| P5 | 生产级增强 | Spill、Dynamic Filtering、自适应执行、任务重试和更完整资源隔离 |

Trino 全量语法、内置函数和复杂类型覆盖贯穿各阶段持续推进，不阻塞已经选定语句子集的端到端执行。

## 17. 版本兼容基线

- 初始语法基线为 Trino 476 的 SqlBase.g4。
- Parser 兼容不等于执行语义已经覆盖同一范围，文档和测试分别跟踪语法与语义支持矩阵。
- 升级 Trino 基线时同步更新 Token、AST、Printer、语义规则和相关语料。
- 函数和类型行为按独立兼容项验证，不能仅根据 SQL 能解析就声明兼容。
- 每次升级记录新增语法、行为差异、已知不支持项和回归测试结果。

## 18. 核心设计不变量

1. AST 描述语法，Bound Plan 描述语义，PhysicalPlan 描述算法，PlanFragment 描述分布式执行边界。
2. 优化器不直接处理未经绑定的 AST 名称和类型。
3. Worker 不依赖 Parser、AST 和逻辑优化器。
4. 执行热点以 Page 和 ColumnVector 为单位，不采用逐行通用对象模型。
5. Exchange、Partitioning 和 Ordering 是计划的一等属性。
6. AST、计划和执行内存在各自 Document 或 QueryContext 中具有明确所有权。
7. Connector 能力差异不能改变查询语义。
8. 单机和分布式尽量共享同一物理执行内核。
9. 新功能必须具备正确性测试；性能优化必须具备可复现基准。
