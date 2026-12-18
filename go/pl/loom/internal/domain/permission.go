// Copyright (c) 2026 The Authors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// Authors: liubang (it.liubang@gmail.com)
// Created: 2026/07/27

package domain

// ExecGrant describes the execution capabilities a policy verdict grants to
// one tool call (docs/PERMISSION_DESIGN.md §3.2). It is the single contract
// between the policy layer and the execution layer: the zero value is the
// default sandbox (loopback-only network, workspace+tmp writes), and grants
// only ever widen it, never narrow it.
type ExecGrant struct {
	// Unsandboxed runs a process without the Loom sandbox. The remaining
	// fields are unused for that process.
	Unsandboxed bool `json:"unsandboxed,omitempty"`
	// NetworkFull allows outbound network and DNS in the sandbox.
	NetworkFull bool `json:"network_full,omitempty"`
	// WritablePaths are additional absolute paths writable inside the
	// sandbox. Protected subpaths (.git/hooks, .loom) stay excluded.
	WritablePaths []string `json:"writable_paths,omitempty"`
	// GUIOpen lets sandboxed commands drive macOS GUI applications via
	// LaunchServices and Apple Events.
	GUIOpen bool `json:"gui_open,omitempty"`
}

// IsZero reports whether the grant is the default sandbox (no widenings).
func (g ExecGrant) IsZero() bool {
	return !g.Unsandboxed && !g.NetworkFull && len(g.WritablePaths) == 0 && !g.GUIOpen
}

// Summary renders the grant for approval prompts and audit logs, e.g.
// "+网络, +写 ~/.myapp" or "出沙箱". Empty for the zero grant.
func (g ExecGrant) Summary() string {
	if g.Unsandboxed {
		return "出沙箱（完整权限）"
	}
	out := ""
	if g.NetworkFull {
		out += "+网络"
	}
	if g.GUIOpen {
		if out != "" {
			out += ", "
		}
		out += "+GUI 打开"
	}
	for _, p := range g.WritablePaths {
		if out != "" {
			out += ", "
		}
		out += "+写 " + p
	}
	return out
}

// ExecSandboxNetwork describes the default network reach before any per-call
// grant. Configured outbound access may be filtered by a proxy.
type ExecSandboxNetwork string

const (
	ExecSandboxNetworkLoopback   ExecSandboxNetwork = "loopback-only"
	ExecSandboxNetworkConfigured ExecSandboxNetwork = "configured-outbound"
)

// Verdict is the policy layer's judgment on a prepared call; a resolved
// verdict always carries a valid Decision.
type Verdict struct {
	Decision Decision
	// Grant is the execution capability authorized by an allow or offered
	// for one call on ask. It is never taken from a reviewer's response.
	Grant       ExecGrant
	Source      string
	Reason      string
	Consequence string
	// BaselineNetwork is reviewer evidence, not an execution grant.
	BaselineNetwork ExecSandboxNetwork
	// HumanOnly marks requests that an automatic reviewer cannot approve.
	HumanOnly bool
}
