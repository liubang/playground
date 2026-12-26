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

// Effects come from the signed Prepare contracts. Command analysis can
// raise the review requirement, never grant privileges by itself.
package permission

import (
	"path/filepath"
	"slices"
	"strings"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/process"
	workspacepkg "github.com/liubang/playground/go/pl/loom/internal/workspace"
)

// DeriveEnv carries the environment facts derivation needs: the
// canonical roots the default sandbox already confines (workspace roots
// plus scratch/toolchain dirs), so absolute write targets can be
// classified confined vs boundary-crossing. Both layers draw from the
// same source (workspace.Canonicalize), so run_cmd and the file tools
// never disagree.
type DeriveEnv struct {
	Roots []string
}

// Derivation is the full policy-relevant account of one prepared call:
// the derived effect plus the normalized shapes binding and memory
// matching consume.
type Derivation struct {
	Effect Effect
	// Plan is the normalized execution shape (exec calls only).
	Plan ExecPlan
	// Argvs are the statically-resolved command argvs (binding input).
	Argvs [][]string
	// StepEffects are the per-step effects of an exec call (same length
	// and order as Plan.Steps; empty for non-exec shapes). The joined
	// Effect is their union; per-step coverage checks consult these.
	StepEffects []Effect
	// StaticPlan reports that every execution step resolved statically
	// with no dynamic writes: categorical allow bindings may only match
	// when this holds (one dynamic step must never hide inside an
	// approved prefix).
	StaticPlan bool
	// Host is the URL contract's canonical host (web_fetch, browser).
	Host string
	// WritePath is the write contract's canonical target (write, edit).
	WritePath string
	// DeclaredWritePaths retains the original exec scope for explicit path
	// rules, including paths that do not need an additional sandbox grant.
	DeclaredWritePaths []string
	// ToolName is the call's tool name (tool bindings, MCP handling).
	ToolName string
	// ForcedAsk explains additional context for calls requiring approval,
	// including effects or costs outside the command sandbox.
	ForcedAsk string
}

// DeriveEffect accounts for every contract on the call. A download, for
// example, can both contact a host and write outside the workspace.
func DeriveEffect(call domain.PreparedCall, env DeriveEnv) Derivation {
	d := Derivation{ToolName: call.Call.Name}
	var effects []Effect
	if call.ExecRequest != nil {
		d.deriveExec(call.ExecRequest, env)
		effects = append(effects, d.Effect)
	}
	if call.URLRequest != nil {
		d.deriveURL(call.URLRequest)
		effects = append(effects, d.Effect)
	}
	if call.WriteRequest != nil {
		d.deriveWrite(call.WriteRequest)
		effects = append(effects, d.Effect)
	}
	if call.Definition.Source == domain.ToolSourceMCP {
		d.ForcedAsk = "third-party (MCP) tools run outside the Loom sandbox"
		// No sandbox grant can bound what the server does with the request.
		effects = append(effects, Effect{Reason: "第三方 MCP 服务的实际副作用无法由 Loom 验证"})
	} else if len(effects) == 0 && call.Risk > domain.R2 {
		d.ForcedAsk = "R3+ builtin operation requires approval"
	}
	d.Effect = joinEffects(effects)
	return d
}

// deriveExec lowers an exec-shape call: model-declared needs are merged
// as a FLOOR (they are requests, not evidence), the plan's steps are
// semantically derived, and plan-level indicators are attached.
func (d *Derivation) deriveExec(req *domain.ExecRequest, env DeriveEnv) {
	argv := append([]string(nil), req.Argv...)
	d.Plan = NormalizeExec(argv)
	d.Argvs = d.Plan.Argvs()
	d.StaticPlan = d.Plan.Unanalyzable == "" && !d.Plan.DynamicWrites &&
		len(d.Argvs) == len(d.Plan.Steps)

	steps := make([]Effect, 0, len(d.Plan.Steps)+1)
	for _, step := range d.Plan.Steps {
		steps = append(steps, deriveStep(step, env))
	}
	d.StepEffects = steps
	e := joinEffects(steps)
	if d.Plan.Unanalyzable != "" {
		e.Proven = false
		if e.Reason == "" {
			e.Reason = d.Plan.Unanalyzable
		}
	}

	// Write redirects are effects of the plan itself.
	e = joinEffects([]Effect{e, redirectEffect(d.Plan, env)})

	// Cross-command indicators (pipe into interpreter, etc.).
	e.Indicators = unionStrings(e.Indicators, planIndicators(d.Plan))

	// The model's declared needs are a floor, never a ceiling.
	if req.Escalated {
		e.Unsandboxed = true
	}
	if req.NeedsNetwork {
		// A declared network need the semantics could not enumerate
		// widens the requirement to Any.
		e.NamedHosts = unionStrings(e.NamedHosts, e.Network.Hosts)
		e.Network = HostSet{Any: true}
	}
	if req.NeedsGUIOpen {
		e.GUIOpen = true
	}
	d.DeclaredWritePaths = slices.Clone(req.WritablePaths)
	for _, w := range req.WritablePaths {
		// A request for an ordinary path already writable by the sandbox
		// is not a capability gap. Keep protected targets on the existing
		// review path, and retain every declaration for explicit rules.
		if pathUnderRoots(env.Roots, w) && !workspacepkg.CoversSensitiveLocation(w) && sensitiveRedirectTarget(w) == "" {
			continue
		}
		e.Writes.Paths = unionStrings(e.Writes.Paths, []string{w})
	}
	if e.Reason == "" && e.Proven && len(argv) != 0 {
		e.Reason = programBase(argv[0])
	}
	d.Effect = e
}

// redirectEffect classifies the plan's file-writing redirects: targets
// under the sandbox roots are confined; absolute targets outside them
// are boundary-crossing writes; sensitive targets (shell startup files,
// credential locations, git metadata, loom state) additionally carry a
// persistence indicator.
func redirectEffect(plan ExecPlan, env DeriveEnv) Effect {
	e := Effect{Proven: true}
	for _, target := range plan.WriteRedirects {
		// ~-prefixed targets are home-relative by construction — never
		// workspace-confined, even when the home directory cannot be
		// resolved (test sandboxes may scrub HOME).
		homeRelative := target == "~" || strings.HasPrefix(target, "~/")
		expanded := expandTilde(target)
		if !filepath.IsAbs(expanded) && !homeRelative {
			// Relative targets write into the sandboxed cwd — but a
			// relative target can still be a persistence vector
			// (.git/hooks, .loom inside the workspace), so the
			// sensitive check runs against the workspace-joined path.
			if len(env.Roots) > 0 {
				joined := filepath.Join(env.Roots[0], filepath.Clean(target))
				if reason := sensitiveRedirectTarget(joined); reason != "" {
					e.Indicators = append(e.Indicators, reason)
				}
			}
			continue
		}
		// Canonicalize, not just Clean: the roots are canonical (macOS
		// /tmp and /var are symlinks into /private), so a literal /tmp
		// target must resolve before the prefix check or every scratch
		// write looks boundary-crossing.
		clean := workspacepkg.Canonicalize(expanded)
		// The sensitive check runs BEFORE the confined check: a redirect
		// into the workspace's own .git/hooks is sandbox-blocked, but it
		// is a persistence ATTEMPT and must be surfaced, not just
		// confined.
		if reason := sensitiveRedirectTarget(clean); reason != "" {
			e.Indicators = append(e.Indicators, reason)
		}
		if slices.Contains(process.SandboxWritableLiterals, clean) {
			continue // device sinks the sandbox always allows (2>/dev/null)
		}
		if pathUnderRoots(env.Roots, clean) {
			continue
		}
		e.Writes.Paths = unionStrings(e.Writes.Paths, []string{clean})
	}
	if plan.DynamicWrites {
		e.Writes.Dynamic = true
		e.Proven = false
		e.Reason = "a write redirect has a dynamic target"
	}
	return e
}

// A native URL tool is outside the command sandbox, even for loopback.
func (d *Derivation) deriveURL(req *domain.URLRequest) {
	d.Host = req.Host
	e := Effect{
		Proven:      true,
		Consequence: ConsequenceConfined,
		Reason:      "fetch " + req.Host,
	}
	e.Network = HostSet{Hosts: []string{req.Host}}
	loopback := domain.IsLoopbackHost(req.Host)
	switch {
	case loopback && req.AllowPrivate && req.LoopbackOnly && !req.RealIdentity:
		// A local GET is not blanket private-network access. The tool binds
		// the request and any redirects to one anonymous loopback origin.
		d.ForcedAsk = "anonymous GET to a loopback service; redirects stay on the same origin"
	case loopback || req.AllowPrivate:
		e.Indicators = append(e.Indicators, "URL access to private or local services")
	}
	if req.RealIdentity {
		e.Indicators = append(e.Indicators, realIdentityIndicator)
	}
	d.Effect = e
}

// The file tool's signed boundary classification is authoritative. Its
// writable roots need not be the same as those of a process sandbox.
func (d *Derivation) deriveWrite(req *domain.WriteRequest) {
	clean := req.Path
	d.WritePath = clean
	if !req.OutsideRoots {
		d.Effect = ZeroEffect
		return
	}
	e := Effect{
		Proven: true,
		Writes: PathSet{Paths: []string{clean}},
		Reason: "writes outside the workspace roots: " + clean,
	}
	// A direct write to a sensitive target carries the same persistence
	// indicator as a shell redirect into one: the attempt is surfaced,
	// never silently coverable by a categorical package.
	if reason := sensitiveRedirectTarget(clean); reason != "" {
		e.Indicators = append(e.Indicators, reason)
	}
	d.Effect = e
}

// derivePlan computes a nested plan's effect (recursive sh -c analysis).
func derivePlan(plan ExecPlan, depth int, env DeriveEnv) Effect {
	if depth > maxDeriveDepth {
		return Effect{Proven: false, Reason: "command nesting too deep to analyze"}
	}
	steps := make([]Effect, 0, len(plan.Steps))
	for _, step := range plan.Steps {
		steps = append(steps, deriveStepRec(step, depth, env))
	}
	e := joinEffects(steps)
	if plan.Unanalyzable != "" {
		e.Proven = false
		if e.Reason == "" {
			e.Reason = plan.Unanalyzable
		}
	}
	e = joinEffects([]Effect{e, redirectEffect(plan, env)})
	e.Indicators = unionStrings(e.Indicators, planIndicators(plan))
	return e
}

// pathUnderRoots reports whether path sits under one of the canonical
// roots (workspace + scratch + toolchain caches).
func pathUnderRoots(roots []string, path string) bool {
	clean := filepath.Clean(path)
	for _, root := range roots {
		r := filepath.Clean(root)
		if clean == r || len(clean) > len(r) && clean[len(r)] == filepath.Separator &&
			clean[:len(r)] == r {
			return true
		}
	}
	return false
}

// expandTilde resolves a leading ~ against the user's home directory.
func expandTilde(p string) string {
	if p == "~" || len(p) > 1 && p[:2] == "~/" {
		if home, err := homeDir(); err == nil {
			return filepath.Join(home, p[1:])
		}
	}
	return p
}
