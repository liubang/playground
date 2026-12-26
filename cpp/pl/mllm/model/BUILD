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
# Created: 2026/08/29 22:15

load("//cpp:copts/defs.bzl", "pl_cc_library")

package(default_visibility = ["//cpp/pl/mllm:__subpackages__"])

# Architecture registry: supported families and their feature flags.
pl_cc_library(
    name = "architecture",
    hdrs = ["architecture.h"],
)

# Header-only hyperparameter set shared by loader and model runtime.
pl_cc_library(
    name = "config",
    hdrs = ["config.h"],
    deps = [
        "//cpp/pl/mllm/core",
        "//cpp/pl/mllm/model:architecture",
    ],
)

# Weight name patterns for dense decoder GGUF models.
pl_cc_library(
    name = "weight_names",
    hdrs = ["weight_names.h"],
    deps = ["//cpp/pl/mllm/core"],
)

# One transformer decoder layer.
pl_cc_library(
    name = "transformer_layer",
    srcs = ["transformer_layer.cpp"],
    hdrs = ["transformer_layer.h"],
    deps = [
        "//cpp/pl/mllm/backend",
        "//cpp/pl/mllm/core",
        "//cpp/pl/mllm/kv_cache",
        "//cpp/pl/mllm/model:config",
    ],
)

# Abstract Model interface (header-only; split out so concrete
# implementations can depend on it without a factory cycle).
pl_cc_library(
    name = "model_interface",
    hdrs = ["model.h"],
    deps = [
        "//cpp/pl/mllm/backend",
        "//cpp/pl/mllm/core",
        "//cpp/pl/mllm/kv_cache",
        "//cpp/pl/mllm/model:config",
    ],
)

# Model factory (CreateModel dispatches on architecture).
pl_cc_library(
    name = "model",
    srcs = ["model_factory.cpp"],
    deps = [
        "//cpp/pl/mllm/model:architecture",
        "//cpp/pl/mllm/model:dense_decoder",
        "//cpp/pl/mllm/model:model_interface",
    ],
)

# Dense decoder-only implementation shared by llama/qwen2/qwen3-style families.
pl_cc_library(
    name = "dense_decoder",
    srcs = ["dense_decoder.cpp"],
    hdrs = ["dense_decoder.h"],
    deps = [
        "//cpp/pl/mllm/backend",
        "//cpp/pl/mllm/core",
        "//cpp/pl/mllm/kv_cache",
        "//cpp/pl/mllm/model:config",
        "//cpp/pl/mllm/model:model_interface",
        "//cpp/pl/mllm/model:transformer_layer",
        "//cpp/pl/mllm/model:weight_names",
    ],
)
