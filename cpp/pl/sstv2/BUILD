# Copyright (c) 2027 The Authors. All rights reserved.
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

load("//cpp:copts/defs.bzl", "pl_cc_library")

package(default_visibility = ["//visibility:public"])

pl_cc_library(
    name = "sstv2",
    srcs = [
        "block.cpp",
        "block_cache.cpp",
        "bloom_filter.cpp",
        "compression.cpp",
        "encoding.cpp",
        "file_system.cpp",
        "metadata.cpp",
        "pattern.cpp",
        "prefix_compress.cpp",
        "reader.cpp",
        "schema.cpp",
        "types.cpp",
        "value_file.cpp",
        "writer.cpp",
    ],
    hdrs = [
        "block.h",
        "block_cache.h",
        "bloom_filter.h",
        "compression.h",
        "encoding.h",
        "file_system.h",
        "metadata.h",
        "pattern.h",
        "prefix_compress.h",
        "reader.h",
        "schema.h",
        "types.h",
        "value_file.h",
        "writer.h",
    ],
    deps = [
        "//cpp/pl/status",
        "@isa-l",
        "@snappy",
        "@xxhash",
        "@zstd",
    ],
)
