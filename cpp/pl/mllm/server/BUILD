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
# Created: 2026/09/12

load("@protobuf//bazel:cc_proto_library.bzl", "cc_proto_library")
load("@protobuf//bazel:proto_library.bzl", "proto_library")
load("//cpp:copts/configure_copts.bzl", "PROFILER_COPTS", "PROFILER_DEFINES", "PROFILER_DEPS")
load("//cpp:copts/defs.bzl", "pl_cc_binary", "pl_cc_library", "pl_cc_test")

package(default_visibility = ["//cpp/pl/mllm:__subpackages__"])

proto_library(
    name = "mllm_proto",
    srcs = ["mllm.proto"],
)

cc_proto_library(
    name = "mllm_cc_proto",
    deps = [":mllm_proto"],
)

pl_cc_library(
    name = "server_config",
    hdrs = ["server_config.h"],
)

pl_cc_library(
    name = "http_util",
    srcs = ["http_util.cpp"],
    hdrs = ["http_util.h"],
    deps = [
        ":server_config",
        "//cpp/pl/mllm/core",
        "//cpp/pl/mllm/engine",
        "@simdjson",
    ],
)

pl_cc_library(
    name = "http_service",
    srcs = ["http_service.cpp"],
    hdrs = ["http_service.h"],
    deps = [
        ":http_util",
        ":mllm_cc_proto",
        ":server_config",
        "//cpp/pl/mllm/engine",
        "//cpp/pl/mllm/media:image_io",
        "@brpc",
        "@simdjson",
    ],
)

pl_cc_library(
    name = "log_sink",
    srcs = ["log_sink.cpp"],
    hdrs = ["log_sink.h"],
    deps = [
        "@brpc",
    ],
)

pl_cc_binary(
    name = "mllm_server",
    srcs = ["server_main.cpp"],
    copts = PROFILER_COPTS,
    defines = PROFILER_DEFINES,
    visibility = ["//visibility:public"],
    deps = [
        ":http_service",
        ":log_sink",
        "//cpp/pl/mllm/engine",
        "@brpc",
        "@gflags",
    ] + PROFILER_DEPS,
)

pl_cc_test(
    name = "http_util_test",
    srcs = ["ut/http_util_test.cpp"],
    deps = [
        ":http_util",
        "//cpp/pl/mllm/core",
        "@googletest//:gtest_main",
        "@simdjson",
    ],
)

pl_cc_test(
    name = "log_sink_test",
    srcs = ["ut/log_sink_test.cpp"],
    deps = [
        ":log_sink",
        "@googletest//:gtest_main",
    ],
)

# End-to-end: tiny hermetic GGUF model + real brpc server + HTTP channel.
pl_cc_test(
    name = "http_service_test",
    srcs = ["ut/http_service_test.cpp"],
    deps = [
        ":http_service",
        ":http_util",
        ":server_config",
        "//cpp/pl/mllm/engine",
        "//cpp/pl/mllm/ut/testdata:gguf_writer",
        "@brpc",
        "@googletest//:gtest_main",
        "@simdjson",
    ],
)
