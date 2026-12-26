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
# Created: 2024/06/22 00:42

load("//cpp:copts/defs.bzl", "pl_cc_library", "pl_cc_test")

pl_cc_library(
    name = "status",
    srcs = [
        "status_code.cpp",
    ],
    hdrs = [
        "result.h",
        "status.h",
        "status_code.h",
        "status_code_detail.h",
    ],
    visibility = ["//visibility:public"],
    deps = [
        "@folly//folly:expected",
        "@folly//folly:unit",
    ],
)

pl_cc_test(
    name = "status_test",
    srcs = ["status_test.cpp"],
    deps = [
        ":status",
        "@googletest//:gtest_main",
    ],
)
