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
# Created: 2023/06/11 01:28

load(
    "//cpp:copts/copts.bzl",
    "ASAN_FLAGS",
    "ASAN_LINKOPTS",
    "GCC_FLAGS",
    "GCC_TEST_FLAGS",
    "LLVM_FLAGS",
    "LLVM_TEST_FLAGS",
)

COPTS = select({
    "//cpp:clang_compiler": LLVM_FLAGS,
    "//cpp:gcc_compiler": GCC_FLAGS,
    "//conditions:default": GCC_FLAGS,
}) + select({
    "//cpp:asan_enabled": ASAN_FLAGS,
    "//conditions:default": [],
})

LINKOPTS = select({
    "//cpp:asan_enabled": ASAN_LINKOPTS,
    "//conditions:default": [],
})

TEST_COPTS = select({
    "//cpp:clang_compiler": LLVM_TEST_FLAGS,
    "//cpp:gcc_compiler": GCC_TEST_FLAGS,
    "//conditions:default": GCC_TEST_FLAGS,
}) + select({
    "//cpp:asan_enabled": ASAN_FLAGS,
    "//conditions:default": [],
})

# brpc CPU/heap profiler support (enabled by `--config=profiler`, which also
# turns ASan off). brpc requires BRPC_ENABLE_CPU_PROFILER in the translation
# units that include brpc/server.h or brpc/channel.h; tcmalloc and the
# gperftools cpu profiler are linked together (brpc docs/cn/{cpu,heap}_profiler.md).
PROFILER_DEFINES = select({
    "//cpp:profiler_enabled": ["BRPC_ENABLE_CPU_PROFILER"],
    "//conditions:default": [],
})

# Frame pointers keep profiler stack traces complete in optimized builds.
PROFILER_COPTS = select({
    "//cpp:profiler_enabled": ["-fno-omit-frame-pointer"],
    "//conditions:default": [],
})

PROFILER_DEPS = select({
    "//cpp:profiler_enabled": [
        "@gperftools//:tcmalloc",
        "@gperftools//:cpu_profiler",
    ],
    "//conditions:default": [],
})
