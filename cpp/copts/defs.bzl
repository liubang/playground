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

"""Repository-standard C++ rule macros.

Automatically applies the repo's compiler warning flags and ASan configuration
from //cpp:copts/configure_copts.bzl so individual BUILD files do not repeat
`copts = COPTS` / `copts = TEST_COPTS` / `linkopts = LINKOPTS` or accidentally
omit ASan flags.
"""

load("@rules_cc//cc:cc_binary.bzl", "cc_binary")
load("@rules_cc//cc:cc_library.bzl", "cc_library")
load("@rules_cc//cc:cc_test.bzl", "cc_test")
load(
    "//cpp:copts/configure_copts.bzl",
    "COPTS",
    "LINKOPTS",
    "TEST_COPTS",
)

def pl_cc_library(name, copts = None, linkopts = None, **kwargs):
    """cc_library with repository-standard COPTS and LINKOPTS."""
    merged_copts = COPTS + copts if copts else COPTS
    merged_linkopts = LINKOPTS + linkopts if linkopts else LINKOPTS
    cc_library(
        name = name,
        copts = merged_copts,
        linkopts = merged_linkopts,
        **kwargs,
    )

def pl_cc_binary(name, copts = None, linkopts = None, **kwargs):
    """cc_binary with repository-standard COPTS and LINKOPTS."""
    merged_copts = COPTS + copts if copts else COPTS
    merged_linkopts = LINKOPTS + linkopts if linkopts else LINKOPTS
    cc_binary(
        name = name,
        copts = merged_copts,
        linkopts = merged_linkopts,
        **kwargs,
    )

def pl_cc_test(name, copts = None, linkopts = None, **kwargs):
    """cc_test with repository-standard TEST_COPTS and LINKOPTS."""
    merged_copts = TEST_COPTS + copts if copts else TEST_COPTS
    merged_linkopts = LINKOPTS + linkopts if linkopts else LINKOPTS
    cc_test(
        name = name,
        copts = merged_copts,
        linkopts = merged_linkopts,
        **kwargs,
    )
