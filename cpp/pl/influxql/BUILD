# Copyright (c) 2024 The Authors. All rights reserved.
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
# Created: 2024/03/06 17:01

load("//bazel:ragel.bzl", "ragel")
load("//cpp:copts/defs.bzl", "pl_cc_binary", "pl_cc_library")

package(default_visibility = ["//visibility:public"])

ragel(
    name = "scanner_generated",
    src = "scanner.rl",
    out = "scanner_generated.cc",
    data = ["unicode.rl"],
)

pl_cc_library(
    name = "scanner",
    srcs = [
        "scanner.cpp",
        ":scanner_generated",
    ],
    hdrs = [
        "scanner.h",
        "token.h",
    ],
)

pl_cc_binary(
    name = "scanner_test",
    srcs = [
        "scanner_test.cpp",
    ],
    deps = [
        ":scanner",
    ],
)
