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

"""Outgoing edge transition wrapper for Go binaries needing specific build tags or stamping.

Keeps repo-wide Go builds free of global `--@rules_go//go/config:tags=...` and
global `--stamp` (preserving build cache hits across commits), while ensuring
packaged desktop/app binaries always compile with the required Go build tags
and workspace-status version stamping.
"""

def _go_configured_transition_impl(settings, attr):
    return {
        "//command_line_option:stamp": attr.stamp,
        "@rules_go//go/config:tags": attr.tags_override if attr.tags_override else settings["@rules_go//go/config:tags"],
    }

_go_configured_transition = transition(
    implementation = _go_configured_transition_impl,
    inputs = [
        "@rules_go//go/config:tags",
    ],
    outputs = [
        "//command_line_option:stamp",
        "@rules_go//go/config:tags",
    ],
)

def _go_configured_binary_impl(ctx):
    files = ctx.files.target
    if len(files) != 1:
        fail("go_configured_binary: expected exactly one executable output from %s, got %d" %
             (ctx.attr.target.label, len(files)))

    out_name = ctx.attr.output_name if ctx.attr.output_name else files[0].basename
    out = ctx.actions.declare_file(out_name)
    ctx.actions.symlink(output = out, target_file = files[0], is_executable = True)
    return [DefaultInfo(
        files = depset([out]),
        executable = out,
    )]

go_configured_binary = rule(
    implementation = _go_configured_binary_impl,
    executable = True,
    attrs = {
        "target": attr.label(
            cfg = _go_configured_transition,
            executable = True,
            mandatory = True,
            doc = "The go_binary target to build under the configured transition.",
        ),
        "output_name": attr.string(
            default = "",
            doc = "Optional output filename; defaults to the wrapped binary's basename.",
        ),
        "stamp": attr.bool(
            default = True,
            doc = "Whether to enable --stamp for the wrapped binary.",
        ),
        "tags_override": attr.string_list(
            default = [],
            doc = "Go build tags passed to @rules_go//go/config:tags (e.g. ['production']).",
        ),
    },
    doc = "Wraps a go_binary with an outgoing transition for stamping and/or Go build tags.",
)
