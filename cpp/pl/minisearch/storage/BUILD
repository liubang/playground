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
# Created: 2026/08/17

load("//cpp:copts/defs.bzl", "pl_cc_library", "pl_cc_test")

package(default_visibility = ["//cpp/pl/minisearch:__subpackages__"])

pl_cc_library(
    name = "checkpoint",
    srcs = ["checkpoint.cpp"],
    hdrs = ["checkpoint.h"],
    deps = [
        "//cpp/pl/minisearch:faiss_index",
        "//cpp/pl/minisearch/core",
        "//cpp/pl/minisearch/proto:minisearch_cc_proto",
        "//cpp/pl/minisearch/server:codec",
        "@brpc",
    ],
)

pl_cc_test(
    name = "checkpoint_test",
    srcs = ["ut/checkpoint_test.cc"],
    env = {"ASAN_OPTIONS": "detect_container_overflow=0"},
    deps = [
        ":checkpoint",
        "//cpp/pl/minisearch:faiss_index",
        "//cpp/pl/minisearch/core",
        "//cpp/pl/minisearch/proto:minisearch_cc_proto",
        "//cpp/pl/minisearch/server",
        "@brpc",
        "@googletest//:gtest_main",
    ],
)
