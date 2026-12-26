# Copyright (c) 2023 The Authors. All rights reserved.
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
# Created: 2023/05/21 02:32

load("//cpp:copts/defs.bzl", "pl_cc_library", "pl_cc_test")

pl_cc_library(
    name = "thread_pool",
    hdrs = ["thread_pool.h"],
    visibility = ["//visibility:public"],
)

pl_cc_library(
    name = "thread",
    srcs = ["thread.cpp"],
    hdrs = ["thread.h"],
    linkopts = ["-pthread"],
    visibility = ["//visibility:public"],
)

pl_cc_test(
    name = "thread_pool_test",
    srcs = ["thread_pool_test.cpp"],
    deps = [
        ":thread_pool",
        "@googletest//:gtest_main",
    ],
)
