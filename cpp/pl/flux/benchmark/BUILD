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

load("//cpp:copts/defs.bzl", "pl_cc_binary")

package(default_visibility = ["//cpp/pl/flux:__subpackages__"])

pl_cc_binary(
    name = "sqlite_scan_benchmark",
    srcs = [
        "sqlite_scan_benchmark.cpp",
    ],
    deps = [
        "//cpp/pl/flux/execution",
        "//cpp/pl/flux/plan",
        "@abseil-cpp//absl/status",
        "@sqlite3",
    ],
)

pl_cc_binary(
    name = "mysql_scan_benchmark",
    srcs = [
        "mysql_scan_benchmark.cpp",
    ],
    deps = [
        "//cpp/pl/flux/execution",
        "//cpp/pl/flux/plan",
        "@abseil-cpp//absl/status",
    ],
)
