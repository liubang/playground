<div align="center">

# Playground

**个人技术实验 Monorepo** · 基于 [Bazel](https://bazel.build/) 统一构建与测试 C++ · Go · Java · Python · Swift

涵盖查询引擎、存储引擎、分布式系统、Coding Agent、本地 LLM 推理与 macOS 原生应用。

[![C++][badge-cpp]][cov-cpp] [![Go][badge-go]][cov-go] [![Java][badge-java]][cov-java] [![Python][badge-python]][ci-python] [![Swift][badge-swift]][ci-swift]

[![Bazel][badge-bazel]][bazel-site] [![License][badge-license]][license-file]

[主要项目](#主要项目) · [仓库结构](#仓库结构) · [快速开始](#快速开始) · [CI 与覆盖率](#ci-与覆盖率) · [设计理念](#为什么是-monorepo--bazel)

</div>

## 主要项目

### AI、Agent 与检索

| 项目                                 | 说明                                                                                                                                                           | 技术栈                                             |
| ------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------- |
| **[Loom](go/pl/loom/)**              | 生产级 Coding Agent：交互式 TUI、WebUI 与 [SwiftUI 原生客户端](swift/pl/loom/)，事件溯源会话与崩溃恢复、工具沙箱与分级审批、Skills 扩展、OTel/Langfuse 观测。 | Go · SwiftUI · Bubble Tea · SQLite · OpenTelemetry |
| **[mllm](cpp/pl/mllm/)**             | Apple Silicon 本地多模态 LLM 推理引擎：GGUF 加载、Metal/CPU 双后端、滑动窗口 KV cache、PaddleOCR-VL 视觉塔，内置 OpenAI 兼容 brpc 服务与 CLI/bench/parity 验证。 | C++20 · Metal · brpc · GGUF                        |
| **[MiniSearch](cpp/pl/minisearch/)** | 通用混合检索服务：FAISS 向量召回 + jieba 中文倒排 + BM25 + RRF 融合 + Rerank，多 Collection，附带 Apple Silicon 本地 MLX embedding server。                    | C++20 · FAISS · jieba · brpc · MLX                 |

### 查询引擎、存储与分布式

| 项目                               | 说明                                                                                                                                                                           | 技术栈                                     |
| ---------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------ |
| **[Prism](cpp/pl/prism/)**         | 面向 Trino 兼容 SQL 的 C++20 向量化 OLAP 查询引擎：多方言解析、语义分析、规则/代价优化、列式向量化执行与分布式调度架构（[设计文档](cpp/pl/prism/docs/design.md) · [基准](cpp/pl/prism/docs/benchmark.md)）。 | C++20 · ANTLR4 · Vectorized Execution      |
| **[Flux](cpp/pl/flux/)**           | Flux 查询语言子集解释器：词法/语法分析、AST、语义分析、规则与代价优化、物理执行、SQLite/MySQL Connector，并提供 LSP 和 REPL。                                                  | C++20 · Abseil · simdjson · SQLite · MySQL |
| **[SSTable](cpp/pl/sst/)**         | LSM-Tree 存储引擎组件：Block 编解码、布隆过滤器、zstd/snappy 压缩、迭代器、版本管理与 CLI 工具。                                                                               | C++20 · zstd · snappy                      |
| **[Braft Counter](cpp/pl/braft/)** | 基于 braft 的 Raft 状态机示例，演示日志复制、快照、Leader 选举与集群部署。                                                                                                     | C++20 · braft · brpc · protobuf            |

### macOS 原生应用

| 项目                               | 说明                                                                                                      | 技术栈                    |
| ---------------------------------- | --------------------------------------------------------------------------------------------------------- | ------------------------- |
| **[Loom.app](swift/pl/loom/)**     | Loom 的纯 SwiftUI 原生 macOS 客户端，通过 Bazel 内嵌 Go `loom` CLI，以 WebSocket/SSE 协议驱动本地服务端。 | Swift 6 · SwiftUI · Bazel |
| **[AuraShot](swift/pl/aurashot/)** | 菜单栏截图工具：区域截取、标注与马赛克、输出取景，内置本地 OCR（捆绑 `mllm` PaddleOCR-VL 服务）。         | Swift 6 · AppKit · mllm   |
| **[AuraBar](swift/pl/aurabar/)**   | 菜单栏系统监控：日历、磁盘、GPU、系统统计与天气模块，AppKit 多状态项。                                    | Swift 6 · AppKit · Bazel  |

### 多语言与大数据实验

| 项目                                | 说明                                                                                                                                                   | 技术栈                                                       |
| ----------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------ |
| **[Big Data Lab](docker/bigdata/)** | HDFS、Hive、Spark、Trino、Iceberg、Paimon 与 MySQL 集群；支持从 Java 扩展源码构建到 Docker SQL 断言的一体化 E2E，并可与 Doris 打通 Hive/Paimon 外表查询。 | Spark 4.0.2 · Trino 468 · Hive 4 · Iceberg · Paimon · Docker |
| **[Echo Service](proto/echo/)**     | 多语言 gRPC Echo 服务示例：共享 proto 定义，C++ / Go / Java / Python 四语言各自实现 server + client 并跨语言互操作。                                   | gRPC · protobuf · C++20 · Go · Java 21 · Python 3.13         |
| **[Meta](cpp/meta/)**               | C++20 模板元编程实验：Type List、Expression Template、Pattern Matching 与 Tuple Iteration。                                                            | C++20                                                        |

> 其他小型组件与专题实现：[Skip List](cpp/pl/skiplist/) · [Bloom Filter](cpp/pl/bloom/) · [Arena](cpp/pl/arena/) · [Thread Pool](cpp/pl/thread/) · [Geohash](cpp/pl/geohash/) · [Brainfuck](cpp/pl/bf/) · [HTTP Server](cpp/pl/http/) · [InfluxQL](cpp/pl/influxql/) · [Z3](cpp/pl/z3/) · [MemComparable 编码](docs/memcomparable.md)

## 仓库结构

```text
playground/
├── cpp/        # C++20：Prism、mllm、MiniSearch、Flux、SSTable、Braft、Meta 及基础组件
├── go/         # Go：Loom Coding Agent（CLI/TUI/WebUI）、工具库、cgo 与 gRPC Echo
├── swift/      # Swift 6：macOS 原生应用（Loom.app、AuraShot、AuraBar）
├── java/       # Java 21：Spark/Trino 扩展、Spring Boot 与 gRPC Echo（Bazel + Maven）
├── python/     # Python 3.13：pybind11 绑定、Manim 动画与 gRPC Echo
├── proto/      # 跨语言共享的 Protobuf 定义
├── docker/     # 本地实验集群：Big Data、Doris、FoundationDB、Kerberos、Hermes、监控与 MySQL
├── bazel/      # 自定义 Bazel 规则、跨语言 transition 与补丁
├── registry/   # Bazel 本地模块注册表（OpenBLAS、ISA-L 等）
├── tools/      # 统一格式化工具链（aspect_rules_lint）等开发脚本
├── docs/       # 构建手册与设计文档（BUILDING.md、memcomparable.md）
└── ...         # tla/（TLA+ 规约）、latex/（TikZ）、php/（Router）、bash/
```

## 快速开始

仅需安装 [Bazelisk](https://github.com/bazelbuild/bazelisk)（`.bazelversion` 锁定 Bazel 9.4.0）和 C++20 编译器，其余语言工具链（Go / JDK / Python / Swift）与第三方依赖均由 Bazel 自动拉取。

```bash
# 1. 安装基础依赖（按平台二选一）
brew install bazelisk llvm libomp pkg-config                 # macOS 14.0+
sudo apt-get install -y gcc-14 g++-14 nasm libomp-dev        # Ubuntu/Debian

# 2. 构建、测试与格式化
bazel build //...                                            # 全量构建
bazel test //...                                             # 全量测试
bazel test //cpp/pl/sst/ut:block_test                        # 单包测试
bazel build //cpp/... --config=release                       # 优化构建（关闭 ASan）
bazel run :refresh_compile_commands                          # 生成 clangd compile_commands.json
bazel run //:format                                          # 全语言统一格式化
```

完整前置依赖、构建配置（`--config` 列表）、Maven / Docker E2E 与工具链清单见 [docs/BUILDING.md](docs/BUILDING.md)。

## CI 与覆盖率

| 语言   | CI 矩阵                                      | 报告 / 状态                                                                             |
| ------ | -------------------------------------------- | --------------------------------------------------------------------------------------- |
| C++    | Linux (GCC-14 / Clang-18) · macOS (LLVM)     | [覆盖率报告](https://liubang.github.io/playground/cpp/)                                 |
| Go     | Linux (Ubuntu) · macOS (`loom-desktop`)      | [覆盖率报告](https://liubang.github.io/playground/go/)                                  |
| Java   | Linux (Ubuntu)                               | [覆盖率报告](https://liubang.github.io/playground/java/)                                |
| Python | Linux (Ubuntu)                               | [build_python](https://github.com/liubang/playground/actions/workflows/build_python.yml) |
| Swift  | macOS 26                                     | [build_swift](https://github.com/liubang/playground/actions/workflows/build_swift.yml)  |
| Format | Linux (`bazel run --config=ci //:format.check`) | [format](https://github.com/liubang/playground/actions/workflows/format.yml)            |

## 为什么是 Monorepo + Bazel

- **统一入口**：一条 `bazel build/test //...` 覆盖 C++、Go、Java、Python 与 Swift，无需维护多套构建脚本。
- **原生跨语言构建**：不仅共享 Protobuf 定义，还能在同一构建图里将 Go CLI 打进 Swift `Loom.app`、将 C++/Metal `mllm` 捆绑进 `AuraShot.app`，彻底消除接口与版本漂移。
- **确定性与增量构建**：内容哈希缓存 + 沙箱执行 + 自动拉取工具链，文件级依赖图保证改一处只编受影响目标。
- **多平台与格式门禁**：Linux (GCC-14 / Clang-18) + macOS 多矩阵测试配合 `aspect_rules_lint` 全语言统一格式化检查。

> "Almost every new project benefits from incorporating an artifact-based build system like Bazel right from the start."
>
> "The monorepo approach has some inherent benefits, and chief among them is that adhering to One Version is trivial."
>
> — _Software Engineering at Google_, [Chapter 16](https://abseil.io/resources/swe-book/html/ch16.html) & [Chapter 18](https://abseil.io/resources/swe-book/html/ch18.html)

## 许可证

本项目使用 [Apache License 2.0](./LICENSE)。

[badge-cpp]: https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/liubang/playground/coverage/cpp/badge.json&style=flat&labelColor=24292f&logo=cplusplus&logoColor=white
[badge-go]: https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/liubang/playground/coverage/go/badge.json&style=flat&labelColor=24292f&logo=go&logoColor=white
[badge-java]: https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/liubang/playground/coverage/java/badge.json&style=flat&labelColor=24292f&logo=data:image/svg%2Bxml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAyNCAyNCI+PHBhdGggZmlsbD0id2hpdGUiIGQ9Ik04Ljg1MSAxOC41NnMtLjkxNy41MzQuNjUzLjcxNGMxLjkwMi4yMTggMi44NzQuMTg3IDQuOTY5LS4yMTEgMCAwIC41NTIuMzQ2IDEuMzIxLjY0Ni00LjY5OSAyLjAxMy0xMC42MzMtLjExOC02Ljk0My0xLjE0OW0tLjU3NS0yLjYyN3MtMS4wMjguNzYyLjU0My45MjRjMi4wMzIuMjEgMy42MzYuMjI3IDYuNDEzLS4zMDggMCAwIC4zODQuMzg5Ljk4Ny42MDItNS42NzkgMS42NjEtMTIuMDA3LjEzLTcuOTQzLTEuMjE4bTQuODQtNC40NThjMS4xNTggMS4zMzMtLjMwNCAyLjUzMy0uMzA0IDIuNTMzczIuOTM5LTEuNTIgMS41ODktMy40MThjLTEuMjYxLTEuNzcyLTIuMjI4LTIuNjUyIDMuMDA3LTUuNjg4LS4wMDEgMC04LjIxNiAyLjA1MS00LjI5MiA2LjU3M00xOS4xMTYgMjAuOTU4cy42NzkuNTU5LS43NDcuOTkyYy0yLjcxMi44MjItMTEuMjg4IDEuMDY5LTEzLjY2OS4wMzMtLjg1Ni0uMzczLjc1LS44OSAxLjI1NC0uOTk5LjUyNy0uMTE0LjgyOC0uMDkzLjgyOC0uMDkzLS45NTMtLjY3MS02LjE1NiAxLjMxNy0yLjY0MyAxLjg4NyA5LjU4IDEuNTUzIDE3LjQ2Mi0uNyAxNC45NzctMS44Mk05LjI5MiAxMy4yMXMtNC4zNjIgMS4wMzYtMS41NDQgMS40MTJjMS4xODkuMTU5IDMuNTYxLjEyMyA1Ljc3LS4wNjMgMS44MDYtLjE1MiAzLjYxOC0uNDc3IDMuNjE4LS40NzdzLS42MzcuMjcyLTEuMDk4LjU4N2MtNC40MjkgMS4xNjUtMTIuOTg2LjYyMy0xMC41MjItLjU2OSAyLjA4Mi0xLjAwNSAzLjc3Ni0uODkgMy43NzYtLjg5bTcuODI0IDQuMzc0YzQuNTAzLTIuMzQgMi40MjEtNC41ODkuOTY4LTQuMjg1LS4zNTUuMDc0LS41MTUuMTM4LS41MTUuMTM4cy4xMzItLjIwNy4zODUtLjI5N2MyLjg3NS0xLjAxMSA1LjA4NiAyLjk4MS0uOTI4IDQuNTYyIDAgMCAuMDctLjA2Mi4wOS0uMTE4TTE0LjQwMS4yOXMyLjQ5NCAyLjQ5NC0yLjM2NSA2LjMzYy0zLjg5NiAzLjA3Ny0uODg5IDQuODMyIDAgNi44MzYtMi4yNzQtMi4wNTMtMy45NDMtMy44NTgtMi44MjQtNS41NCAxLjY0NC0yLjQ2OCA2LjE5Ny0zLjY2NSA1LjE4OS03LjYyNk05LjczNCAyMy45MjRjNC4zMjIuMjc3IDEwLjk1OS0uMTU0IDExLjExNi0yLjE5OCAwIDAtLjMwMi43NzUtMy41NzIgMS4zOTEtMy42ODguNjk0LTguMjM5LjYxMy0xMC45MzcuMTY4IDAgMCAuNTUzLjQ1NyAzLjM5My42MzkiLz48L3N2Zz4=&logoColor=white
[badge-python]: https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/liubang/playground/coverage/python/badge.json&style=flat&labelColor=24292f&logo=python&logoColor=white
[badge-swift]: https://img.shields.io/github/actions/workflow/status/liubang/playground/build_swift.yml?branch=main&style=flat&label=Swift&labelColor=24292f&logo=swift&logoColor=white
[badge-bazel]: https://img.shields.io/badge/Bazel-9.4.0-43A047?style=flat&labelColor=24292f&logo=bazel&logoColor=white
[badge-license]: https://img.shields.io/badge/License-Apache%202.0-0969da?style=flat&labelColor=24292f
[cov-cpp]: https://liubang.github.io/playground/cpp/
[cov-go]: https://liubang.github.io/playground/go/
[cov-java]: https://liubang.github.io/playground/java/
[ci-python]: https://github.com/liubang/playground/actions/workflows/build_python.yml
[ci-swift]: https://github.com/liubang/playground/actions/workflows/build_swift.yml
[bazel-site]: https://bazel.build/
[license-file]: ./LICENSE
