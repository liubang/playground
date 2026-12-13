# Prism Frontend 性能基准

本文记录 Prism SQL Frontend 的 lex、parse、parse+print 和 parse+plan 基准。当前执行器、优化器和分布式查询尚未实现，因此本文不是 OLAP 查询执行性能报告。

文档区分 2026 年 9 月 14 日的历史基线和 2026 年 12 月 13 日的当前代码复验。两组数据的 Parser 代码、操作系统和编译器不同，不能直接拼接成一条性能回归曲线。

## 1. 测量范围

C++ 基准程序位于 cpp/pl/prism/benchmark/parser_benchmark.cpp，使用 nanobench 4.3.11。

四个阶段分别测量：

| 阶段 | 包含的工作 | 不包含的工作 |
| ---- | ---------- | ------------ |
| lex | 扫描 SQL 并枚举 Token | AST 构造 |
| parse | Parser 构造、完整 Token 物化、递归下降解析和 Arena AST | 语义分析 |
| parse+print | parse 的全部工作，加 AST 线性 SQL 输出 | Catalog、类型检查 |
| parse+plan | parse 的全部工作，加当前 AstToPlan 结构转换 | Binder、Optimizer、Physical Planner |

当前 parse+plan 中的 Plan 仍借用 AST Expression。它不代表未来的绑定逻辑计划、优化计划或物理计划，相关数字不能用于推导查询优化成本。

## 2. 数据时效性

| 数据 | 代码与环境 | 用途 |
| ---- | ---------- | ---- |
| 2026-09-14 历史基线 | macOS 26.6.2、Homebrew clang 23.1.1、当时的 Parser | 保留原始测量记录 |
| 2026-12-13 当前复验 | 代码版本 83e90d10a、macOS 27.2.1、Homebrew clang 23.1.7、Apple M4 Pro | 确认命令、工作负载和性能量级仍适用 |

2026 年 12 月 11 日至 12 日，Parser 增加了 Trino 语法、quoted identifier、CTE plan、Hive 兼容、Script、复数 INTERVAL 和 UTF-8 identifier 等能力。因此 9 月数据不应继续标记为当前代码的精确性能。

12 月复验只重新运行了 Prism C++ 基准，没有重新运行 Trino 对比。所有 Trino 倍数仍是 9 月历史结果。

## 3. 工作负载

所有 workload 都由固定种子 20260914 确定性生成，是完全合成的 SQL。它们模拟报表和看板查询的结构形态，不包含真实业务 Schema 或数据。

表名为 fact_f0 到 fact_f3、dim_d0 到 dim_d7；列名为 k0 到 k15、m0 到 m15、s0 到 s7 和 ts0。

| workload | bytes | 形态 |
| -------- | -----:| ---- |
| dashboard_s | 1,232 | 12 个 Select Item、2 个额外 Join、内联聚合派生表、GROUP BY/HAVING 和窗口 |
| dashboard_m | 4,174 | 60 个 Select Item、4 个额外 Join，其余形态类似 |
| dashboard_l | 14,326 | 260 个 Select Item、6 个额外 Join |
| union_report_m | 18,395 | 40 个聚合块 UNION ALL |
| union_report_l | 85,834 | 160 个聚合块 UNION ALL |
| expr_deep | 208,132 | 24 列深度嵌套表达式，生成深度参数为 11 |
| subquery_nest | 1,932 | 生成深度参数为 10 的 IN/EXISTS 嵌套子查询 |

12 月复验输出的七个字节数与上表完全一致，说明工作负载生成结果没有变化。

这里的深度是生成器参数，不应直接等同于 AST 的实际最大深度。

## 4. 复现方法

构建并运行当前 Prism 基准：

```bash
bazel build //cpp/pl/prism/benchmark:parser_benchmark --config=release
bazel-bin/cpp/pl/prism/benchmark/parser_benchmark
```

也可以通过 Bazel 直接运行：

```bash
bazel run //cpp/pl/prism/benchmark:parser_benchmark --config=release
```

如需重新生成与 Java 对照程序共用的 SQL 文件，可以运行：

```bash
bazel-bin/cpp/pl/prism/benchmark/parser_benchmark --dump /tmp/prism-workloads
```

性能测量要求：

- 使用 release 配置。默认配置包含 debug 和 ASan，数字不能与 release 比较。
- 构建完成后重复运行同一个二进制，避免把构建和 Bazel 启动算入测量环境差异。
- 尽量在空闲主机上运行，并至少重复两次。
- 保留 nanobench 的 err% 和 unstable 提示，不能只摘录看起来最好的单次结果。
- 不同代码版本、编译器或操作系统的数据应分表记录。
- 更新对比倍数时，Prism 和 Trino 必须在同一轮、同一环境下重新测量。

## 5. 当前代码复验：2026-12-13

复验环境：

- CPU：Apple M4 Pro。
- OS：macOS 27.2.1。
- 编译器：Homebrew clang 23.1.7。
- 代码版本：83e90d10a。
- 构建：release，关闭 ASan。
- 方法：构建一次后完整运行两轮，每轮覆盖全部七组 workload 和四个阶段。

两轮合并后的观察范围如下。这里的最小值和最大值只用于描述这两次运行，不是统计置信区间。

| 阶段 | 两轮观察范围 | 换算吞吐范围 |
| ---- | ------------ | ------------ |
| lex | 6.05–7.87 ns/B | 约 127–165 MB/s |
| parse | 14.18–16.84 ns/B | 约 59–71 MB/s |
| parse+print | 14.78–19.41 ns/B | 约 52–68 MB/s |
| parse+plan | 14.30–17.97 ns/B | 约 56–70 MB/s |

第二轮多个 lex、print 和 plan 条目出现 nanobench unstable 提示，部分 print/plan 波动明显。因此：

- 可以确认当前 Frontend 仍处于每字节十几纳秒的量级。
- 不能用本轮 print/plan 范围宣称精确平均值或回归比例。
- 9 月与 12 月之间同时发生代码、OS 和编译器变化，不能把差值归因于某一个 Parser 功能。
- 若需要建立新的精确基线，应在空闲环境中增加迭代并重新采集完整表格。

## 6. 历史 Prism 基线：2026-09-14

### 6.1 环境与方法

- CPU：Apple M4 Pro，arm64。
- OS：macOS 26.6.2。
- 编译器：Homebrew clang 23.1.1。
- 构建：release，关闭 ASan。
- 测量：nanobench 按字节归一化，每个条目自动收敛。
- 当时两次完整运行的结果偏差约为 5% 以内。

### 6.2 原始结果

| workload | lex (ns/B) | parse (ns/B) | parse+print (ns/B) | parse+plan (ns/B) |
| -------- | ----------:| ------------:| ------------------:| -----------------:|
| dashboard_s | 5.69 | 12.67 | 14.50 | 13.32 |
| dashboard_m | 6.60 | 13.69 | 15.37 | 14.10 |
| dashboard_l | 7.00 | 14.15 | 15.90 | 14.56 |
| union_report_m | 6.84 | 13.66 | 15.36 | 14.20 |
| union_report_l | 7.01 | 13.98 | 15.94 | 14.41 |
| expr_deep | 6.23 | 13.65 | 15.38 | 14.04 |
| subquery_nest | 5.47 | 13.20 | 14.56 | 13.38 |

历史 parse 吞吐和单条耗时换算：

| workload | parse 吞吐 | 单条 parse 耗时 |
| -------- | ----------:| ---------------:|
| dashboard_s，1.2 KB | 约 79 MB/s | 约 15.6 µs |
| dashboard_m，4.2 KB | 约 73 MB/s | 约 57 µs |
| dashboard_l，14 KB | 约 71 MB/s | 约 203 µs |
| union_report_l，86 KB | 约 72 MB/s | 约 1.2 ms |
| expr_deep，208 KB | 约 73 MB/s | 约 2.8 ms |

### 6.3 对历史数据的解释

- 在这七组 workload 上，parse 落在 13.20–14.15 ns/B 的窄带内。该结论只覆盖这些输入，不能推广为所有 SQL 形态都与查询结构无关。
- lex 约为 parse 的两倍速，符合单次扫描加关键字查找比 AST 构造更轻量的预期。
- print 增量约为每字节一至二纳秒，而不是零开销。
- parse+plan 增量较小的重要原因是当前 Plan 仅做结构转换并浅引用 AST，不包含语义分析和优化。
- 小查询没有稳定达到早期设想的小于 10 µs。Token 数组和 Arena 首个 block 是合理的固定开销来源，但当前基准没有分别 profile 这些贡献。

## 7. 历史 Trino Parser 对比：2026-09-14

### 7.1 对照范围

对照组是 io.trino:trino-parser:468，使用 ANTLR4 生成的 Parser，读取相同七组已导出的 SQL 文件。

Prism 的语法兼容基线是 Trino 476，而性能对照程序使用 Trino Parser 468。两者的版本差异必须保留在结果解释中；该实验不是 Trino 476 正确性或兼容性验证。

Trino 不暴露独立 Lexer，trino-parser 也没有 Prism 当前的 AstToPlan 层，因此只比较 parse 和 parse+print/format。

Java 基准程序位于 java/pl/prism/TrinoParserBenchmark.java。运行命令为：

```bash
bazel run //java/pl/prism:trino_parser_benchmark --java_runtime_version=remotejdk_25
```

trino-parser 468 的 class file 需要 JDK 23 以上，因此使用该命令覆盖默认 JDK 21 运行时。历史环境为 OpenJDK 25 Temurin。

Java 方法为 JIT 预热 1 秒，随后测量 5 个约 200 ms 的 epoch 并取中位数。它不是 JMH 基准，与 C++ nanobench 的统计方法不同，倍数应视为端到端参考，而不是严格受控的微架构结论。

### 7.2 历史结果

| workload | Prism parse | Trino parse | 倍数 | Prism parse+print | Trino parse+format | 倍数 |
| -------- | -----------:| -----------:| ----:| -----------------:| ------------------:| ----:|
| dashboard_s | 12.67 ns/B | 120.37 ns/B | 9.5x | 14.50 ns/B | 216.57 ns/B | 14.9x |
| dashboard_m | 13.69 ns/B | 118.54 ns/B | 8.7x | 15.37 ns/B | 212.07 ns/B | 13.8x |
| dashboard_l | 14.15 ns/B | 117.34 ns/B | 8.3x | 15.90 ns/B | 215.67 ns/B | 13.6x |
| union_report_m | 13.66 ns/B | 117.15 ns/B | 8.6x | 15.36 ns/B | 222.41 ns/B | 14.5x |
| union_report_l | 13.98 ns/B | 119.56 ns/B | 8.6x | 15.94 ns/B | 226.36 ns/B | 14.2x |
| expr_deep | 13.65 ns/B | 340.17 ns/B | 24.9x | 15.38 ns/B | 392.83 ns/B | 25.5x |
| subquery_nest | 13.20 ns/B | 125.11 ns/B | 9.5x | 14.56 ns/B | 206.19 ns/B | 14.2x |

按该轮数据换算，Trino parse 常规 workload 约为 8.0–8.5 MB/s，expr_deep 约为 2.9 MB/s；Prism parse 约为 70–79 MB/s。

### 7.3 对比限制

- 常规 workload 的历史 parse 倍数约为 8.3–9.5 倍，expr_deep 为 24.9 倍；这些数字不是当前代码的复验结果。
- Trino SqlFormatter 做完整格式化，Prism Printer 做优先级最小括号化的线性输出，两者工作量不同，print/format 倍数不适合作为核心性能指标。
- Prism 使用内存中不带末尾换行的 SQL，Java 读取的 dump 文件带一个末尾换行。当前 workload 全是 ASCII，因此 Java 字符数等于字节数，末尾换行只带来一个字节的归一化差异。
- JVM 已预热，但 GC 使用默认配置；C++ 与 Java 的内存分配和统计方法不同。
- 没有分别 profile ANTLR 预测、堆分配、GC、AST 布局和 Printer，因此不能把差距确定归因于其中任何单一因素。
- 深表达式上的历史差距可以说明该输入形态下存在明显端到端差异，但不能证明 Prism 对所有嵌套深度都具有常数级或线性保证。

## 8. 后续更新规则

1. 保留历史基线，不用新一轮数字直接覆盖旧环境记录。
2. 新的精确 Prism 基线必须记录日期、代码版本、OS、编译器、完整表格和稳定性信息。
3. 更新 Trino 倍数时必须同轮重跑 Prism 与 Java，并明确 Trino 版本。
4. 若需要严格控制 JVM 测量，应优先引入 JMH，而不是继续扩大自定义 Java 计时器的结论。
5. 执行器实现后另建 Scan、Join、Aggregation、Exchange 和 TPC-H 基准，不把执行性能混入本文的 Frontend 表格。
