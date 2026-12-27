# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Build System

This is a Bazel monorepo. Bazel 9.3.3 is locked via `.bazelversion`. Use `bazel` (not `cmake`/`make`/bazelisk directly — `bazel` invokes the version manager).

```bash
# Full build and test
bazel build //...
bazel test //...

# Per-language
bazel build //cpp/...       # C++ (default: C++20 + ASan, debug mode)
bazel build //java/...      # Java 21 / Spring Boot
bazel build //go/...        # Go 1.27
bazel build //python/...    # Python 3.13

# C++ configs
bazel build //cpp/... --config=release   # -c opt, no ASan
bazel build //cpp/... --config=llvm      # Custom LLVM at /opt/app/llvm

# Single test (Bazel label pattern)
bazel test //cpp/pl/bloom:bloom_filter_test
bazel test //cpp/pl/sst/ut:block_test --test_output=all
bazel test //cpp/pl/sst/...              # all tests under a package

# CI: cached test results, errors-only output
bazel test //cpp/... --config=release --config=ci

# Compile commands (for clangd/LSP)
bazel run :refresh_compile_commands

# Java Maven dependency lock
REPIN=1 bazel run @maven//:pin

# Format all code (C++/Go/Java/Python/JS/CSS/HTML/Shell/Starlark/YAML)
bazel run //:format              # fix in place; pass paths to limit scope
bazel run //:format.check        # check only (CI gate: .github/workflows/format.yml)

# Sync Go BUILD files with go.mod
bazel run //:gazelle
```

`bazel build` and `bazel test` share `-c fastbuild` with ASan enabled by default (so local build and test reuse the same output tree); use `--config=release` for `-c opt`, ASan off, and `--stamp`. Locally, tests re-run every time (`--nocache_test_results`); CI caches test results (`--config=ci`).

## macOS App Discipline (swift/pl/*)

Hard rule, learned the expensive way (AuraBar, then AuraClip's `cc.liubang.auraclip` — both bundle IDs permanently ruined):

**Never launch an LSUIElement / menu-bar app as a host child process.** That means no direct execution of the product binary from a terminal, no `swift script.swift` runtime probes of our own apps, no running the app from inside another IDE session. Acceptable launch paths are `bazel run //swift/pl/<app>:install` followed by `open /Applications/<app>.app` (LaunchServices-owned launch) — and end-to-end verification should be done by the user, not by the agent.

Why: macOS Tahoe attributes a menu-bar app's status-item registration to the process chain that spawned it; an IDE/terminal-spawned instance gets its icon grouped under the host app in Control Center, and if the user ever hides that group, the app's bundle ID is unrecoverably marked hidden (the binding lives in SIP-protected secure prefs and is re-added on every launch — plist surgery does not survive).

If runtime instrumentation is unavoidable, build a throwaway **DEBUG bundle ID** (e.g. `cc.liubang.aurashot.dbg`) whose poisoning would be harmless, never the production ID.

## Architecture

### Language layout
```
cpp/pl/          C++ projects — distributed systems, storage engines, query languages
cpp/meta/        Template metaprogramming (type lists, expression templates, pattern matching)
cpp/features/    C++17/20 language feature experiments
cpp/algo/        Algorithms
java/pl/         Spring Boot services
go/              Go utilities, cgo examples
go/pl/loom/      Loom — AI coding agent (TUI + WebUI; agent loop, sessions, memory, skills, permissions)
python/          pybind11 bindings, Manim animations, crawlers
proto/           Shared Protobuf definitions
tla/             TLA+ formal specifications
registry/        Bazel local module registry for patched BCR modules
bazel/           Build patches for third-party deps (brpc, braft, faiss)
```

### C++ conventions
- **Standard:** C++20
- **Build macros:** C++ targets use `pl_cc_library` / `pl_cc_binary` / `pl_cc_test` from `//cpp:copts/defs.bzl`, which wrap `@rules_cc` and automatically inject compiler-specific warning flags (`COPTS`/`TEST_COPTS`) and ASan flags (`//cpp:asan`, default: True) from `//cpp:copts/configure_copts.bzl`.
- **Headers-only libs:** Libraries like `cpp/meta` expose `hdrs` only via `pl_cc_library(name = "meta", hdrs = glob(["*.h"]), ...)`.
- **Test libs:** Tests use `pl_cc_test` with deps on `@googletest//:gtest_main`. Tests live alongside sources or under `ut/` subdirs.
- **Format:** clang-format via `.clang-format` (4-space indent, 100-char column limit, C++20).
- **clangd:** Configured in `.clangd` — strict unused includes, modernize+performance clang-tidy checks. Run `bazel run :refresh_compile_commands` to regenerate `compile_commands.json`. If the editor shows nonsense diagnostics on correct code (`unknown type name 'size_t'` / `std::string_view (aka 'int')`), run `tools/clangd_doctor.sh [源文件]` (or `bazel run //tools:clangd_doctor`) to check the CDB, the SDK/bazel-out paths clangd actually resolves, and the clangd configs. Never hard-code versioned paths (`-resource-dir=…/lib/clang/<N>`, `-isysroot`, `Compiler:`) in clangd configs — a `brew upgrade llvm` silently invalidates them.

### Key C++ subprojects
| Path | Description |
|------|-------------|
| `cpp/pl/flux/` | Flux query language interpreter (lex/parse/optimize/execute) |
| `cpp/pl/sst/` | LSM-Tree SSTable — block codec, bloom, compression, iterators |
| `cpp/pl/braft/` | Raft state machine example using braft |
| `cpp/pl/minisearch/` | MiniSearch — hybrid search service (FAISS + inverted index + BM25 + RRF, brpc HTTP) |
| `cpp/meta/` | Template metaprogramming: type lists, expression templates, pattern matching, tuple iteration |

### Third-party deps
All deps declared in `MODULE.bazel` via bzlmod. Key deps: Abseil, brpc/braft, protobuf/grpc, folly, FAISS, Boost (modular), zstd/snappy, GoogleTest, fmt, simdjson. Some deps (brpc, braft, faiss, s2geometry) carry patches in `bazel/` for Bazel 9 compatibility.

### CI
GitHub Actions in `.github/workflows/`:
- `build_cpp.yml` — macOS (Homebrew LLVM) + Linux (`--config=linux-clang`, `--config=linux-gcc`), `--config=release`
- `build_java.yml`, `build_go.yml`, `build_python.yml`, `build_swift.yml` — per-language

### Bazel registry
`registry/` holds `MODULE.bazel` stubs for modules not in BCR: `colm`, `croaring`, `darts_clone`, `duckdb`, `isa-l`, `jieba_cpp`, `lemon`, `leveldb`, `nanobench`, `openblas`, `ragel`. Referenced via `--registry=file://%workspace%/registry` in `.bazelrc`.

### Documentation conventions
- Avoid inline code blocks (backticks) in prose, headings, lists, and tables; write identifiers, file paths, flags, types, and short terms directly in plain text.
- Use fenced code blocks (行间代码块) for commands, code snippets, schemas, byte layouts, and multi-line examples.
- Keep prose direct, concrete, and technically precise; avoid AI boilerplate, filler transitions, decorative emojis, and repetitive bold lead-ins. Reference style: `docs/memcomparable.md` and `cpp/pl/prism/docs/design.md`.
