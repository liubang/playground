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
# Created: 2026/05/10 23:13

load("//cpp:copts/defs.bzl", "pl_cc_library", "pl_cc_test")

package(default_visibility = ["//cpp/pl/flux:__subpackages__"])

pl_cc_library(
    name = "execution",
    srcs = [
        "accumulator.cpp",
        "execution_profile.cpp",
        "materializer.cpp",
        "physical_executor.cpp",
        "physical_planner.cpp",
        "query_memory_context.cpp",
        "scheduler.cpp",
        "task_executor.cpp",
    ],
    hdrs = [
        "accumulator.h",
        "materializer.h",
        "page_budget.h",
        "physical_executor.h",
        "physical_executor_internal.h",
        "task_executor.h",
    ],
    deps = [
        "//cpp/pl/flux/connector",
        "//cpp/pl/flux/optimizer",
        "//cpp/pl/flux/runtime:runtime_builtin_aggregate_helpers",
        "//cpp/pl/flux/runtime:runtime_builtin_table_helpers",
        "//cpp/pl/flux/runtime:runtime_value",
        "@abseil-cpp//absl/status",
        "@abseil-cpp//absl/status:statusor",
        "@abseil-cpp//absl/strings",
    ],
)

pl_cc_test(
    name = "execution_unit_test",
    srcs = ["tests/execution_unit_test.cpp"],
    deps = [
        ":execution",
        "//cpp/pl/flux/connector",
        "//cpp/pl/flux/runtime:runtime_value",
        "@googletest//:gtest_main",
    ],
)
