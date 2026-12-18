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
// Created: 2026/07/22 21:10

package permission

import (
	"log/slog"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/workspace"
)

// Policy holds the workspace sandbox boundary and explicit restrictions. Make
// a copy with the session's mode at turn start. Approver selection is separate.
type Policy struct {
	Packages         *PackageSet
	Env              DeriveEnv
	Mode             ApprovalMode
	Workspace        string
	RequireIsolation bool
	// SandboxNetwork indicates that commands can already use the configured
	// proxy or ambient network. Native URL tools are not covered by it.
	SandboxNetwork bool
}

func (p Policy) Evaluate(call domain.PreparedCall) domain.Verdict {
	d := DeriveEffect(call, p.Env)
	if p.SandboxNetwork && call.ExecRequest != nil {
		// Keep named destinations for explicit deny rules; the network is
		// already available within the configured sandbox, not a new grant.
		d.Effect.NamedHosts = unionStrings(d.Effect.NamedHosts, d.Effect.Network.Hosts)
		d.Effect.Network = HostSet{}
	}
	v := p.decide(d, call)
	if v.Decision == domain.DecisionAsk && call.ExecRequest != nil {
		v.BaselineNetwork = domain.ExecSandboxNetworkLoopback
		if p.SandboxNetwork {
			v.BaselineNetwork = domain.ExecSandboxNetworkConfigured
		}
	}
	return v
}

// AttachPackages replaces the builtin/user restrictions and the supplied
// workspace's project restrictions. Host allows are used only by the proxy.
func AttachPackages(set *PackageSet, workspaceRoot, userDir string, logger *slog.Logger) {
	if set == nil {
		return
	}
	root := workspace.Canonicalize(workspaceRoot)
	loaded, err := LoadBuiltinPackages()
	if err != nil {
		logger.Error("invalid built-in policy", "error", err)
	}
	filePackages, errs := LoadPackageSets(userDir, RulesDirProject(workspaceRoot))
	for _, err := range errs {
		logger.Warn("loom policy: skipped a rule file", "error", err)
	}
	for i := range filePackages {
		if filePackages[i].Scope == ScopeProject {
			filePackages[i].Workspace = root
		}
	}
	set.replaceLayers(root, append(loaded, filePackages...))
}

func (s *PackageSet) replaceLayers(root string, packages []Package) {
	s.mu.Lock()
	defer s.mu.Unlock()
	kept := s.packages[:0]
	for _, p := range s.packages {
		if p.Scope == ScopeProject && p.Workspace != root {
			kept = append(kept, p)
		}
	}
	clear(s.packages[len(kept):])
	s.packages = append(kept, packages...)
}
