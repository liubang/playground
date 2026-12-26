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
# Created: 2026/05/14 10:44

load("//cpp:copts/defs.bzl", "pl_cc_binary", "pl_cc_library")

package(default_visibility = ["//cpp/pl/minisearch:__subpackages__"])

pl_cc_library(
    name = "faiss_index",
    srcs = ["faiss_index.cpp"],
    hdrs = ["faiss_index.h"],
    deps = [
        "@faiss",
    ],
)

pl_cc_library(
    name = "embedding_client",
    srcs = ["embedding_client.cpp"],
    hdrs = ["embedding_client.h"],
    deps = [
        "@brpc",
    ],
)

pl_cc_library(
    name = "rerank_client",
    srcs = ["rerank_client.cpp"],
    hdrs = ["rerank_client.h"],
    deps = [
        "@brpc",
    ],
)

pl_cc_binary(
    name = "minisearch_server",
    srcs = ["minisearch_server.cpp"],
    data = glob(["web/**"]),
    visibility = ["//visibility:public"],
    deps = [
        ":rerank_client",
        "//cpp/pl/minisearch/server",
        "@brpc",
        "@gflags",
    ],
)

pl_cc_binary(
    name = "minisearch_client",
    srcs = ["minisearch_client.cpp"],
    visibility = ["//visibility:public"],
    deps = [
        "@brpc",
        "@gflags",
    ],
)
