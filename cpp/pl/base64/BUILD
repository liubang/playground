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

load("//cpp:copts/defs.bzl", "pl_cc_binary", "pl_cc_library", "pl_cc_test")

pl_cc_library(
    name = "base64",
    srcs = ["base64.cpp"],
    hdrs = ["base64.h"],
    copts = [
        "-Wno-sign-conversion",
        "-Wno-undef",
    ],
    visibility = ["//visibility:public"],
    deps = ["@simdutf"],
)

pl_cc_binary(
    name = "demo",
    srcs = ["demo.cpp"],
    deps = [":base64"],
)

pl_cc_test(
    name = "base64_test",
    srcs = ["base64_test.cpp"],
    deps = [
        ":base64",
        "@googletest//:gtest_main",
    ],
)
