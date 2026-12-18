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
// Created: 2026/08/23

package permission

import (
	"fmt"
	"path/filepath"
	"strings"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/workspace"
)

// ApprovalMode is a user-facing preset, not a sandbox grant.
type ApprovalMode string

const (
	ModeRequestApproval ApprovalMode = "request-approval"
	ModeAutoReview      ApprovalMode = "auto-review"
	ModeFullAccess      ApprovalMode = "full-access"
	// ModeUnattended is an execution policy for non-interactive callers, not
	// a session preset. It uses the same sandbox and never waits for input.
	ModeUnattended ApprovalMode = "unattended"
)

// ParseApprovalMode validates an explicit session preset. There are no aliases.
func ParseApprovalMode(s string) (ApprovalMode, error) {
	switch mode := ApprovalMode(s); mode {
	case ModeRequestApproval, ModeAutoReview, ModeFullAccess:
		return mode, nil
	default:
		return "", fmt.Errorf("approval mode must be %q, %q, or %q, got %q",
			ModeRequestApproval, ModeAutoReview, ModeFullAccess, s)
	}
}

// decide is shared by both approvers: the mode does not change which
// operations need approval or what a successful approval grants.
func (p Policy) decide(d Derivation, call domain.PreparedCall) domain.Verdict {
	if rule, ok := p.Packages.matchDecision(d, domain.DecisionDeny, p.Workspace); ok {
		return denied("rule", ruleReason(rule, "explicit deny rule"))
	}
	e := d.Effect
	if p.RequireIsolation && (e.Unsandboxed || p.Mode == ModeFullAccess) {
		return denied("sandbox", "configuration requires sandbox isolation")
	}
	grant := e.GapGrant()
	if call.ExecRequest == nil {
		// A native URL tool uses its own network policy. Its requirement
		// to contact a host does not grant a child process outbound access.
		grant.NetworkFull = false
	}
	if rule, ok := p.Packages.matchDecision(d, domain.DecisionAsk, p.Workspace); ok {
		// Explicit ask rules require a person. The no-prompt modes cannot
		// satisfy that constraint, even with ambient execution capabilities.
		return p.ask(e, grant, "rule", ruleReason(rule, "explicit approval rule"), true)
	}
	if p.Mode == ModeFullAccess {
		if call.ExecRequest != nil {
			grant = domain.ExecGrant{Unsandboxed: true}
		}
		return domain.Verdict{Decision: domain.DecisionAllow, Grant: grant, Source: "full-access"}
	}
	switch {
	case len(e.Indicators) != 0:
		return p.ask(e, grant, "indicator", strings.Join(e.Indicators, "; "), true)
	case d.ForcedAsk != "" || e.Consequence > ConsequenceConfined || e.CrossesBoundary():
		// Missing static proof is not itself a reason to require a person
		// for bounded writes. But don't grant new outbound access when its
		// use is unproven or the targets are unknown, and don't let review
		// of a session's initial command authorize its future input.
		unreviewableNetwork := grant.NetworkFull && (e.Network.Any || !e.Proven)
		manual := e.Unsandboxed || e.GUIOpen || e.OpaquePayload || e.Consequence >= ConsequenceSharedDestructive ||
			call.Call.Name == "exec_session" || unreviewableNetwork ||
			(call.ExecRequest == nil && !e.Proven && e.CrossesBoundary()) ||
			(call.ExecRequest != nil && !e.Writes.IsZero() && !reviewableWriteScope(e.Writes, call))
		reason := d.ForcedAsk
		if reason == "" {
			reason = e.Describe()
		}
		if call.Definition.Source == domain.ToolSourceMCP {
			manual = manual || p.RequireIsolation || !call.MCPAutoReview
			if !call.MCPAutoReview {
				reason += "; automatic review requires an eligible tool in the server's auto_review_tools list"
			}
		}
		return p.ask(e, grant, "baseline", reason, manual)
	default:
		// Unknown commands can try to run with the baseline OS sandbox;
		// uncertainty by itself is not a capability grant.
		return domain.Verdict{Decision: domain.DecisionAllow, Source: "baseline", Reason: "confined to the default sandbox"}
	}
}

// reviewableWriteScope checks the scope, not what the command does with it.
// Interactive exec sessions can receive new input after review, so only
// one-shot commands are eligible for automatic approval of extra writes.
func reviewableWriteScope(writes PathSet, call domain.PreparedCall) bool {
	if call.Call.Name != "run_cmd" || call.Definition.Source != domain.ToolSourceBuiltin ||
		call.URLRequest != nil || call.WriteRequest != nil || writes.Any || len(writes.Paths) == 0 {
		return false
	}
	for _, path := range writes.Paths {
		if !filepath.IsAbs(path) || strings.ContainsRune(path, 0) || workspace.Canonicalize(path) != path ||
			workspace.CoversSensitiveLocation(path) || sensitiveRedirectTarget(path) != "" {
			return false
		}
	}
	return true
}

func (p Policy) ask(e Effect, grant domain.ExecGrant, source, reason string, manual bool) domain.Verdict {
	if p.Mode == ModeUnattended || p.Mode == ModeFullAccess {
		return denied(source, reason+" — this operation requires an approval that is not available in this mode")
	}
	return domain.Verdict{
		Decision: domain.DecisionAsk, Grant: grant, Source: source, Reason: reason,
		Consequence: e.Describe(), HumanOnly: manual,
	}
}

func denied(source, reason string) domain.Verdict {
	return domain.Verdict{Decision: domain.DecisionDeny, Source: source, Reason: reason}
}

func ruleReason(rule Package, fallback string) string {
	if rule.Justification != "" {
		return rule.Justification
	}
	return fallback
}
