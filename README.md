<div align="center">

# Playground

**个人技术实验 Monorepo** · 基于 [Bazel](https://bazel.build/) 统一构建与测试 C++ · Go · Java · Python · Swift

涵盖分布式系统、存储引擎、编译器与解释器、模板元编程、Coding Agent、本地 LLM 推理与 macOS 菜单栏应用。

[![C++][badge-cpp]][cov-cpp] [![Go][badge-go]][cov-go] [![Java][badge-java]][cov-java] [![Python][badge-python]][ci-python] [![Swift][badge-swift]][ci-swift]

[![Bazel][badge-bazel]][bazel-site] [![License][badge-license]][license-file]

[主要项目](#主要项目) · [仓库结构](#仓库结构) · [构建](#构建) · [设计理念](#为什么是-monorepo--bazel) · [覆盖率](#覆盖率)

</div>

## 主要项目

| 项目                                 | 说明                                                                                                                                                              | 技术栈                                                      |
| ------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------- |
| **[Loom](go/pl/loom/)**              | 生产级 Coding Agent：交互式 TUI、WebUI 与 desktop 客户端、事件溯源会话与崩溃恢复、工具沙箱与分级审批、Skills 扩展、OTel/Langfuse 观测。                           | Go · Bubble Tea · SQLite · OpenTelemetry                    |
| **[mllm](cpp/pl/mllm/)**             | Apple Silicon 本地多模态 LLM 推理引擎：GGUF 加载、Metal/CPU 双后端、滑动窗口 KV cache、PaddleOCR-VL 视觉塔，内置 OpenAI 兼容 brpc 服务与 CLI/bench/parity 验证。  | C++20 · Metal · brpc · GGUF                                 |
| **[MiniSearch](cpp/pl/minisearch/)** | 通用混合检索服务（原 Recall）：FAISS 向量召回 + jieba 中文倒排 + BM25 + RRF 融合 + Rerank，多 Collection，附带 Apple Silicon 本地 MLX embedding server。          | C++20 · FAISS · jieba · brpc · MLX                          |
| **[Flux](cpp/pl/flux/)**             | Flux 查询语言子集解释器，覆盖词法分析、语法分析、AST、语义分析、规则与代价优化、物理执行、SQLite/MySQL Connector，并提供 LSP 和 REPL。                            | C++20 · Abseil · simdjson · SQLite · MySQL                  |
| **[SSTable](cpp/pl/sst/)**           | LSM-Tree 存储引擎组件，包含 Block 编解码、布隆过滤器、zstd/snappy 压缩、迭代器、版本管理和 CLI 工具。                                                             | C++20 · zstd · snappy                                       |
| **[Braft Counter](cpp/pl/braft/)**   | 基于 braft 的 Raft 状态机示例，演示日志复制、快照、Leader 选举和集群部署。                                                                                        | C++20 · braft · brpc · protobuf                             |
| **[Meta](cpp/meta/)**                | C++20 模板元编程实验，包括 Type List、Expression Template、Pattern Matching 和 Tuple Iteration。                                                                  | C++20                                                       |
| **[AuraBar](swift/pl/aurabar/)**     | macOS 菜单栏系统监控：日历、磁盘、GPU、系统统计与天气模块，AppKit 多状态项。                                                                                      | Swift 6 · AppKit · Bazel                                    |
| **[AuraShot](swift/pl/aurashot/)**   | macOS 菜单栏截图工具：区域截取、标注与马赛克、输出取景，内置本地 OCR（捆绑 mllm PaddleOCR-VL 服务）。                                                             | Swift 6 · AppKit · mllm                                     |
| **[Echo Service](proto/echo/)**      | 多语言 gRPC Echo 服务示例。共享 proto 定义，C++ / Go / Java / Python 四语言各自实现 server + client，支持跨语言互操作。                                           | gRPC · protobuf · C++20 · Go · Java 21 · Python 3.13        |
| **[Big Data Lab](docker/bigdata/)**  | HDFS、Hive、Spark、Trino、Iceberg、Paimon 与 MySQL 集群；支持从 Java 扩展源码构建到 Docker SQL 断言的一体化 E2E，并可与 Doris 集群打通 Hive/Paimon 外表联邦查询。 | Spark 4.0.2 · Trino 468 · Hive 4 · Iceberg · Paimon · Docker |

> 此外，仓库还包含 [Skip List](cpp/pl/skiplist/)、[Bloom Filter](cpp/pl/bloom/)、[Arena Allocator](cpp/pl/arena/)、[Thread Pool](cpp/pl/thread/)、[Geohash](cpp/pl/geohash/)、[Brainfuck Interpreter](cpp/pl/bf/) 和 [HTTP Server](cpp/pl/http/) 等小型实现。

## 仓库结构

| 目录        | 说明                                                                         |
| ----------- | ---------------------------------------------------------------------------- |
| `cpp/`      | C++20 项目：分布式系统、存储引擎、查询语言、模板元编程（见主要项目表）。     |
| `go/`       | Go 项目：Loom Coding Agent、工具库、cgo 与 gRPC Echo 示例。                  |
| `java/`     | Java 项目：Spring Boot、gRPC Echo、Spark/Trino 扩展（Bazel + Maven）。       |
| `python/`   | Python 项目：pybind11 绑定、Manim 动画、gRPC Echo 服务。                     |
| `swift/`    | Swift 项目：macOS 菜单栏应用（AuraBar、AuraShot）。                          |
| `proto/`    | 跨语言共享的 Protobuf 定义。                                                 |
| `docker/`   | 本地实验集群：Big Data、Doris、FoundationDB、Kerberos、Hermes、监控与 MySQL。 |
| `registry/` | Bazel 本地模块注册表（OpenBLAS、ISA-L 等）。                                 |
| 其他        | `tla/`（TLA+ 形式化规约）、`latex/`（TikZ 示例）、`php/`（Router）、`bash/`。 |

## 构建

前置依赖：

- 全平台需要 [Bazelisk](https://github.com/bazelbuild/bazelisk)（仓库通过 `.bazelversion` 锁定 Bazel 9.4.0）和 C++20 编译器（Clang 16+ 或 GCC 13+）。
- Go SDK 1.27.1、JDK 21、Python 3.13、Swift 6.3 工具链及全部第三方依赖由 Bazel 在首次构建时自动下载。
- Docker 仅容器实验环境与 Big Data E2E 需要。

```bash
# macOS（最低 macOS 14.0）
brew install bazelisk llvm libomp pkg-config

# Ubuntu/Debian
sudo apt-get install -y gcc-14 g++-14 nasm libomp-dev
```

常用命令：

```bash
bazel build //...                        # 全量构建
bazel test //...                         # 全量测试
bazel test //cpp/pl/sst/ut:block_test    # 单包测试
bazel build //cpp/... --config=release   # 优化构建（关闭 ASan）
bazel run :refresh_compile_commands      # 生成 compile_commands.json（clangd）
bazel run //:format                      # 格式化全部代码（C++/Go/Java/Python/...）
```

平台配置、构建选项、Maven 与 Docker E2E、工具链版本清单等完整内容见 [docs/BUILDING.md](docs/BUILDING.md)。

## 为什么是 Monorepo + Bazel

将多语言项目放在同一个仓库中，配合 Bazel 构建系统，带来几个实际好处：

- **统一构建入口**：无论 C++、Go、Java、Python 还是 Swift，一条命令即可完成全量构建与测试，不需要为每种语言维护独立的构建脚本和工具链。
- **跨语言依赖管理**：共享的 Protobuf 定义可以一次编写，自动生成各语言代码；跨语言调用的接口变更在同一次提交中完成，不会出现版本漂移。
- **确定性与可复现**：Bazel 通过内容哈希缓存和沙箱执行保证构建过程可复现，同一份代码在 macOS 和 Linux CI 上行为一致。工具链（Go SDK、JDK、Python、Swift）由 Bazel 自动下载，开发者只需安装 Bazelisk 即可上手。
- **增量构建**：依赖图精确到文件级别，修改一个 proto 文件只会重新编译受影响的目标，大幅缩短开发迭代周期。
- **多平台 CI**：当前 CI 覆盖 Linux (GCC-14 / Clang-18) 和 macOS (Homebrew LLVM) 三个矩阵，确保代码在不同编译器和操作系统上行为一致。

> "Almost every new project benefits from incorporating an artifact-based build system like Bazel right from the start."
>
> "The monorepo approach has some inherent benefits, and chief among them is that adhering to One Version is trivial."
>
> — _Software Engineering at Google_, [Chapter 16](https://abseil.io/resources/swe-book/html/ch16.html) & [Chapter 18](https://abseil.io/resources/swe-book/html/ch18.html)

## 覆盖率

CI 自动生成覆盖率报告：

- [C++](https://liubang.github.io/playground/cpp/)
- [Go](https://liubang.github.io/playground/go/)
- [Java](https://liubang.github.io/playground/java/)

Python 与 Swift 无 HTML 覆盖率报告，其徽章反映对应 CI workflow（[build_python](https://github.com/liubang/playground/actions/workflows/build_python.yml) / [build_swift](https://github.com/liubang/playground/actions/workflows/build_swift.yml)）的通过/失败状态。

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
