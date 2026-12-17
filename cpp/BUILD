# Copyright (c) 2020 The Authors. All rights reserved.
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
# Created: 2020/07/20 00:32

load("@bazel_skylib//rules:common_settings.bzl", "bool_flag")

bool_flag(
    name = "asan",
    build_setting_default = False,
    visibility = [":__subpackages__"],
)

config_setting(
    name = "asan_enabled",
    flag_values = {":asan": "True"},
    visibility = [":__subpackages__"],
)

# Links gperftools tcmalloc + cpu profiler and defines BRPC_ENABLE_CPU_PROFILER
# so brpc's /pprof/profile and /pprof/heap builtin services work. tcmalloc
# replaces malloc, so it cannot be combined with ASan.
bool_flag(
    name = "profiler",
    build_setting_default = False,
    visibility = [":__subpackages__"],
)

config_setting(
    name = "profiler_enabled",
    flag_values = {
        ":profiler": "True",
        ":asan": "False",
    },
    visibility = [":__subpackages__"],
)

config_setting(
    name = "clang_compiler",
    flag_values = {
        "@bazel_tools//tools/cpp:compiler": "clang",
    },
    visibility = [":__subpackages__"],
)

config_setting(
    name = "gcc_compiler",
    flag_values = {
        "@bazel_tools//tools/cpp:compiler": "gcc",
    },
    visibility = [":__subpackages__"],
)
