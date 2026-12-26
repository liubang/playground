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

"""Outgoing transition wrapper for java_binary targets needing a non-default JDK runtime."""

def _java_runtime_transition_impl(settings, attr):
    _ = settings
    return {
        "//command_line_option:java_runtime_version": attr.java_runtime_version,
    }

_java_runtime_transition = transition(
    implementation = _java_runtime_transition_impl,
    inputs = [],
    outputs = [
        "//command_line_option:java_runtime_version",
    ],
)

def _java_runtime_binary_impl(ctx):
    target = ctx.attr.target[0]
    target_exe = target[DefaultInfo].files_to_run.executable
    out = ctx.actions.declare_file(ctx.label.name)
    ctx.actions.symlink(output = out, target_file = target_exe, is_executable = True)
    return [DefaultInfo(
        executable = out,
        files = depset([out]),
        runfiles = target[DefaultInfo].default_runfiles,
    )]

java_runtime_binary = rule(
    implementation = _java_runtime_binary_impl,
    executable = True,
    attrs = {
        "target": attr.label(
            cfg = _java_runtime_transition,
            executable = True,
            mandatory = True,
            doc = "The java_binary target to run under the specified Java runtime.",
        ),
        "java_runtime_version": attr.string(
            mandatory = True,
            doc = "Target --java_runtime_version (e.g. 'remotejdk_25').",
        ),
    },
    doc = "Wraps a java_binary with an outgoing transition that selects a specific Java runtime.",
)
