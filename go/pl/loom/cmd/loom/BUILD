# Copyright (c) 2026 The Authors. All rights reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Authors: liubang (it.liubang@gmail.com)
# Created: 2026/07/22 21:10

load("@rules_go//go:def.bzl", "go_binary", "go_cross_binary", "go_library", "go_test")
load("@rules_shell//shell:sh_binary.bzl", "sh_binary")
load("//bazel:go_transition.bzl", "go_configured_binary")

go_library(
    name = "loom_lib",
    srcs = [
        "agent.go",
        "approver.go",
        "chat.go",
        "main.go",
        "offline.go",
        "serve.go",
    ],
    importpath = "github.com/liubang/playground/go/pl/loom/cmd/loom",
    visibility = ["//visibility:private"],
    deps = [
        "//go/pl/loom/internal/agent:agent_lib",
        "//go/pl/loom/internal/app",
        "//go/pl/loom/internal/artifact:artifact_lib",
        "//go/pl/loom/internal/client",
        "//go/pl/loom/internal/config:config_lib",
        "//go/pl/loom/internal/domain:domain_lib",
        "//go/pl/loom/internal/logging",
        "//go/pl/loom/internal/permission:permission_lib",
        "//go/pl/loom/internal/process:process_lib",
        "//go/pl/loom/internal/runtimeevent",
        "//go/pl/loom/internal/server",
        "//go/pl/loom/internal/session:session_lib",
        "//go/pl/loom/internal/ui",
        "//go/pl/loom/internal/version",
        "@org_golang_x_term//:term",
    ],
)

go_binary(
    name = "loom",
    embed = [":loom_lib"],
    visibility = ["//visibility:public"],
    # Version stamping: {STABLE_LOOM_VERSION} = "<yyyymmdd>.<git-short-hash>"
    # from tools/workspace_status.sh, substituted under --stamp (enabled by
    # --config=release, --config=desktop, or the //swift/pl/loom transition).
    x_defs = {
        "github.com/liubang/playground/go/pl/loom/internal/version.Version": "{STABLE_LOOM_VERSION}",
    },
)

# Stripped pure-Go release binary base for cross-platform CLI packaging.
go_binary(
    name = "loom_release",
    embed = [":loom_lib"],
    gc_linkopts = [
        "-s",
        "-w",
    ],
    pure = "on",
    tags = ["manual"],
    visibility = ["//visibility:private"],
    x_defs = {
        "github.com/liubang/playground/go/pl/loom/internal/version.Version": "{STABLE_LOOM_VERSION}",
    },
)

[
    (
        go_cross_binary(
            name = "loom_%s_%s_raw" % (goos, goarch),
            platform = "@rules_go//go/toolchain:%s_%s" % (goos, goarch),
            tags = ["manual"],
            target = ":loom_release",
            visibility = ["//visibility:private"],
        ),
        go_configured_binary(
            name = "loom_%s_%s" % (goos, goarch),
            output_name = "loom_%s_%s" % (goos, goarch),
            stamp = True,
            tags = ["manual"],
            target = ":loom_%s_%s_raw" % (goos, goarch),
            visibility = ["//visibility:public"],
        ),
    )
    for goos, goarch in [
        ("darwin", "arm64"),
        ("darwin", "amd64"),
        ("linux", "arm64"),
        ("linux", "amd64"),
    ]
]

# Installs the built loom binary into GOBIN (default: $(go env GOPATH)/bin).
# Usage: bazel run //go/pl/loom/cmd/loom:install
sh_binary(
    name = "install",
    srcs = ["install.sh"],
    data = [":loom"],
)

go_test(
    name = "loom_test",
    srcs = ["main_test.go"],
    embed = [":loom_lib"],
    deps = [
        "//go/pl/loom/internal/app",
        "//go/pl/loom/internal/artifact:artifact_lib",
        "//go/pl/loom/internal/config:config_lib",
        "//go/pl/loom/internal/permission:permission_lib",
    ],
)
