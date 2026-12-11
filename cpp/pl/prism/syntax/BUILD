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
# Created: 2026/09/13 13:24

load("@rules_cc//cc:defs.bzl", "cc_library")
load("//bazel:ragel.bzl", "ragel")
load(
    "//cpp:copts/configure_copts.bzl",
    "COPTS",
    "LINKOPTS",
)

package(default_visibility = ["//visibility:public"])

cc_library(
    name = "token",
    hdrs = ["token.h"],
)

cc_library(
    name = "keywords",
    srcs = ["keywords.cpp"],
    hdrs = ["keywords.h"],
    copts = COPTS,
    linkopts = LINKOPTS,
    deps = [":token"],
)

ragel(
    name = "lexer_generated",
    src = "ragel_lexer.rl",
    out = "lexer_generated.cpp",
    ragel_options = ["-G2"],
)

cc_library(
    name = "syntax",
    srcs = [
        "ast_dump.cpp",
        "parser.cpp",
        "parser_expression.cpp",
        "parser_function.cpp",
        "parser_json.cpp",
        "parser_match_recognize.cpp",
        "parser_query.cpp",
        "parser_relation.cpp",
        "parser_special_form.cpp",
        "parser_table_function.cpp",
        ":lexer_generated",
    ],
    hdrs = [
        "ast.h",
        "ast_dump.h",
        "lexer.h",
        "parser.h",
    ],
    copts = COPTS,
    linkopts = LINKOPTS,
    deps = [
        ":keywords",
        ":token",
        "//cpp/pl/arena",
    ],
)
