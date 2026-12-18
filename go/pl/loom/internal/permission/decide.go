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
	"strings"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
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

// Can be used by either approver without changing which operations require
// approval or what a successful decision grants.
func (p Policy) decide(d Derivation, call domain.PreparedCall) domain.Verdict {
	if rule, ok := p.Packages.matchDecision(d, domain.DecisionDeny, p.Workspace); ok {
		return denied("rule", ruleReason(rule, "explicit deny rule"))
	}
	e := d.Effect
	if p.RequireIsolation && (e.Unsandboxed || p.Mode == ModeFullAccess) {
		return denied("sandbox", "configuration requires sandbox isolation")
	}
	if rule, ok := p.Packages.matchDecision(d, domain.DecisionAsk, p.Workspace); ok {
		// Explicit ask rules require a person. The no-prompt modes cannot
		// satisfy that constraint, even with ambient execution capabilities.
		return p.ask(e, "rule", ruleReason(rule, "explicit approval rule"), true)
	}
	if p.Mode == ModeFullAccess {
		grant := e.GapGrant()
		if call.ExecRequest != nil {
			grant = domain.ExecGrant{Unsandboxed: true}
		}
		return domain.Verdict{Decision: domain.DecisionAllow, Grant: grant, Source: "full-access"}
	}
	switch {
	case d.ForcedAsk != "":
		return p.ask(e, "baseline", d.ForcedAsk, call.Definition.Source == domain.ToolSourceMCP)
	case len(e.Indicators) != 0:
		return p.ask(e, "indicator", strings.Join(e.Indicators, "; "), true)
	case e.Consequence > ConsequenceConfined || e.CrossesBoundary():
		// Do not delegate authorization for wide or opaque execution to a
		// model. Only a person can lift isolation or authorize opaque effects
		// with extra capabilities, GUI access, or destructive remote changes.
		manual := e.Unsandboxed || e.GUIOpen || e.OpaquePayload || e.Consequence >= ConsequenceSharedDestructive ||
			(!e.Proven && e.CrossesBoundary())
		return p.ask(e, "baseline", e.Describe(), manual)
	default:
		// Unknown commands can try to run with the baseline OS sandbox;
		// uncertainty by itself is not a capability grant.
		return domain.Verdict{Decision: domain.DecisionAllow, Source: "baseline", Reason: "confined to the default sandbox"}
	}
}

func (p Policy) ask(e Effect, source, reason string, manual bool) domain.Verdict {
	if p.Mode == ModeUnattended || p.Mode == ModeFullAccess {
		return denied(source, reason+" — this operation requires an approval that is not available in this mode")
	}
	return domain.Verdict{
		Decision: domain.DecisionAsk, Grant: e.GapGrant(), Source: source, Reason: reason,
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
