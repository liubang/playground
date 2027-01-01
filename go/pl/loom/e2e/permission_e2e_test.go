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
// Created: 2026/07/31

package e2e

import (
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/agent"
	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/fakes"
	"github.com/liubang/playground/go/pl/loom/internal/permission"
	"github.com/liubang/playground/go/pl/loom/internal/process"
	"github.com/liubang/playground/go/pl/loom/internal/prompt"
	"github.com/liubang/playground/go/pl/loom/internal/tool/command"
	"github.com/liubang/playground/go/pl/loom/internal/tool/edit"
	workspacepkg "github.com/liubang/playground/go/pl/loom/internal/workspace"
)

// permissionFixture wires the REAL process sandbox + run_cmd/write tools +
// the live decision pipeline into an agent loop driven by a
// scripted FakeModel.
type permissionFixture struct {
	ws        string
	home      string
	registry  *agent.ToolRegistry
	validator *workspacepkg.PathValidator
}

func newPermissionFixture(t *testing.T) *permissionFixture {
	t.Helper()
	// The sandbox treats the system scratch dirs ($TMPDIR, /tmp) as
	// writable and the policy roots mirror that (ExtraWritableDirs), so a
	// plain t.TempDir()-based HOME would land INSIDE the writable roots and
	// every "external" write asserted below would silently count as
	// confined. Redirect $TMPDIR into a private scratch and make HOME a
	// SIBLING of that scratch: HOME then lies genuinely outside the
	// writable roots while the workspace still sits under scratch.
	base := nonScratchTempDir(t)
	scratch := filepath.Join(base, "tmp")
	home := filepath.Join(base, "home")
	ws := filepath.Join(base, "ws")
	for _, dir := range []string{scratch, home, ws} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("TMPDIR", scratch)
	t.Setenv("HOME", home)
	validator, err := workspacepkg.NewPathValidator(ws)
	if err != nil {
		t.Fatal(err)
	}
	runner, err := process.NewRunner(validator, process.RunnerOptions{
		Sandbox: process.NewPlatformSandbox(process.PlatformSandboxOptions{}),
	})
	if err != nil {
		t.Fatal(err)
	}
	// Same guard as the skills e2e: nested sandbox-exec is refused under
	// some test runners; skip there instead of failing.
	probe, probeErr := runner.Run(t.Context(), process.CommandSpec{
		Program: "true", Cwd: ws, Timeout: 5 * time.Second,
	})
	switch {
	case errors.Is(probeErr, process.ErrSandboxUnavailable):
		t.Skip("platform sandbox unavailable on this machine")
	case probeErr != nil:
		t.Fatalf("sandbox probe error = %v", probeErr)
	case probe.ExitCode != 0 || strings.Contains(string(probe.Stderr), "sandbox_apply"):
		t.Skipf("nested sandbox-exec not permitted (stderr=%q)", probe.Stderr)
	}

	runCmd, err := command.NewRunCmdTool(validator, runner)
	if err != nil {
		t.Fatal(err)
	}
	writeTool, err := edit.NewWriteTool(validator)
	if err != nil {
		t.Fatal(err)
	}
	registry := agent.NewToolRegistry()
	if err := registry.Register(runCmd); err != nil {
		t.Fatal(err)
	}
	if err := registry.Register(writeTool); err != nil {
		t.Fatal(err)
	}
	return &permissionFixture{ws: ws, home: home, registry: registry, validator: validator}
}

func testPolicy(mode permission.ApprovalMode) permission.Policy {
	return permission.Policy{Packages: permission.NewPackageSet(), Mode: mode}
}

func builtinTestPolicy(t *testing.T, mode permission.ApprovalMode) permission.Policy {
	t.Helper()
	pkgs, err := permission.LoadBuiltinPackages()
	if err != nil {
		t.Fatalf("LoadBuiltinPackages: %v", err)
	}
	policy := testPolicy(mode)
	policy.Packages.Add(pkgs...)
	return policy
}

// drive runs one scripted turn under the given policy and returns the
// finished run plus the approver's request log.
func (f *permissionFixture) drive(t *testing.T, policy permission.Policy, call domain.ToolCall) (*agent.Run, *fakes.FakeApprover) {
	t.Helper()
	return f.driveDecision(t, policy, domain.DecisionAllow, call)
}

func (f *permissionFixture) driveDecision(t *testing.T, policy permission.Policy, decision domain.Decision, call domain.ToolCall) (*agent.Run, *fakes.FakeApprover) {
	t.Helper()
	model := fakes.NewFakeModel(
		fakes.ScriptEntry{ToolCalls: []domain.ToolCall{call}, StopReason: domain.StopToolUse, UsageIn: 10, UsageOut: 5},
		fakes.ScriptEntry{Text: "done", StopReason: domain.StopEndTurn, UsageIn: 20, UsageOut: 8},
	)
	approver := fakes.NewFakeApprover(decision)
	run := newRun(t, "run the scripted step")
	if policy.Packages == nil {
		policy.Packages = permission.NewPackageSet()
	}
	if policy.Mode == "" {
		policy.Mode = permission.ModeRequestApproval
	}
	policy.Env = permission.DeriveEnv{
		Roots: append([]string{f.validator.Root()}, process.ExtraWritableDirs()...),
	}
	loop := &agent.Loop{
		Run: run, Model: model, ModelName: "fake", Approver: approver,
		Policy:   policy,
		Registry: f.registry, Logger: slog.Default(),
		SystemPrompt: prompt.NewBuilder(f.ws),
	}
	if err := loop.Execute(t.Context()); err != nil {
		t.Fatalf("Execute() error = %v", err)
	}
	if run.State.Outcome != domain.OutcomeSucceeded {
		t.Fatalf("outcome = %s, want succeeded", run.State.Outcome)
	}
	return run, approver
}

// TestEscalationNeverSilentlyDowngraded verifies that a require_escalated
// call always asks in request-approval mode and runs unsandboxed only after
// approval.
func TestEscalationNeverSilentlyDowngraded(t *testing.T) {
	f := newPermissionFixture(t)
	outside := filepath.Join(f.home, "escalation-proof")

	run, approver := f.drive(t, testPolicy(permission.ModeRequestApproval), toolCall(t, "run_cmd", map[string]any{
		"command":             "touch " + outside,
		"sandbox_permissions": "require_escalated",
		"justification":       "needs to write outside the workspace",
	}))

	if got := len(approver.Requests()); got != 1 {
		t.Fatalf("approver requests = %d, want 1", got)
	}
	if _, err := os.Stat(outside); err != nil {
		t.Fatalf("escalated command did not run unsandboxed: %v", err)
	}
	if text := transcriptText(run); !strings.Contains(text, process.ProcessGroupIsolation.Name()) {
		t.Fatalf("transcript missing unsandboxed isolation marker:\n%s", text)
	}
}

func TestRequestApprovalBaselineFlow(t *testing.T) {
	policy := testPolicy(permission.ModeRequestApproval)

	t.Run("simple command needs no approval", func(t *testing.T) {
		f := newPermissionFixture(t)
		_, approver := f.drive(t, policy, toolCall(t, "run_cmd", map[string]any{
			"command": "mkdir -p .myapp_logs",
		}))
		if got := len(approver.Requests()); got != 0 {
			t.Fatalf("approver requests = %d, want 0", got)
		}
		if info, err := os.Stat(filepath.Join(f.ws, ".myapp_logs")); err != nil || !info.IsDir() {
			t.Fatalf("simple command did not execute: %v", err)
		}
	})

	t.Run("compound command needs no approval", func(t *testing.T) {
		f := newPermissionFixture(t)
		_, approver := f.drive(t, policy, toolCall(t, "run_cmd", map[string]any{
			"command": "mkdir -p .myapp_logs && echo created",
		}))
		if got := len(approver.Requests()); got != 0 {
			t.Fatalf("approver requests = %d, want 0", got)
		}
		if _, err := os.Stat(filepath.Join(f.ws, ".myapp_logs")); err != nil {
			t.Fatalf("compound command did not execute: %v", err)
		}
	})

	t.Run("dynamic workspace write runs without approval", func(t *testing.T) {
		f := newPermissionFixture(t)
		run, approver := f.drive(t, policy, toolCall(t, "run_cmd", map[string]any{
			"command": `log=build.log; printf '%s' report > "$log"`,
		}))
		if got := len(approver.Requests()); got != 0 {
			t.Fatalf("approver requests = %d, want 0", got)
		}
		if text := transcriptText(run); !strings.Contains(text, `"isolation":"`+process.SeatbeltIsolation.Name()+`"`) {
			t.Fatalf("command did not run in the default sandbox: %s", text)
		}
		if data, err := os.ReadFile(filepath.Join(f.ws, "build.log")); err != nil || string(data) != "report" {
			t.Fatalf("sandboxed workspace write = %q, %v", data, err)
		}
	})

	t.Run("declared scratch write needs no approval in unattended mode", func(t *testing.T) {
		f := newPermissionFixture(t)
		cache := filepath.Join(os.TempDir(), "build-cache")
		run, approver := f.drive(t, testPolicy(permission.ModeUnattended), toolCall(t, "run_cmd", map[string]any{
			"command":        `mkdir -p "$TMPDIR/build-cache" && printf '%s' report > "$TMPDIR/build-cache/report"`,
			"writable_paths": []string{cache},
		}))
		if got := len(approver.Requests()); got != 0 {
			t.Fatalf("approver requests = %d, want 0", got)
		}
		if text := transcriptText(run); !strings.Contains(text, `"isolation":"`+process.SeatbeltIsolation.Name()+`"`) {
			t.Fatalf("scratch write did not run in the default sandbox: %s", text)
		}
		if data, err := os.ReadFile(filepath.Join(cache, "report")); err != nil || string(data) != "report" {
			t.Fatalf("sandboxed scratch write = %q, %v", data, err)
		}
	})

	t.Run("protected metadata stays read-only with a dynamic path", func(t *testing.T) {
		f := newPermissionFixture(t)
		if err := os.Mkdir(filepath.Join(f.ws, ".loom"), 0o755); err != nil {
			t.Fatal(err)
		}
		run, approver := f.drive(t, policy, toolCall(t, "run_cmd", map[string]any{
			"command": `log=.loom/fixture.log; printf '%s' report > "$log"`,
		}))
		if got := len(approver.Requests()); got != 0 {
			t.Fatalf("approver requests = %d, want 0 for a baseline-only run", got)
		}
		if text := transcriptText(run); !strings.Contains(text, `"exit_code":`) || strings.Contains(text, `"exit_code":0`) {
			t.Fatalf("expected sandbox-denied redirect: %s", text)
		}
		if _, err := os.Stat(filepath.Join(f.ws, ".loom", "fixture.log")); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("protected write was not blocked: %v", err)
		}
	})

	t.Run("declared network need asks and runs after approval", func(t *testing.T) {
		f := newPermissionFixture(t)
		run, approver := f.drive(t, policy, toolCall(t, "run_cmd", map[string]any{
			"command":       "ls",
			"needs_network": true,
		}))
		if got := len(approver.Requests()); got != 1 {
			t.Fatalf("approver requests = %d, want 1 for a network request", got)
		}
		if text := transcriptText(run); !strings.Contains(text, `"exit_code":0`) {
			t.Fatalf("needs_network command did not succeed: %s", text)
		}
	})

	t.Run("workspace write tool needs no approval", func(t *testing.T) {
		f := newPermissionFixture(t)
		_, approver := f.drive(t, policy, toolCall(t, "write", map[string]any{
			"path":    "note.txt",
			"content": "hello",
		}))
		if got := len(approver.Requests()); got != 0 {
			t.Fatalf("approver requests = %d, want 0", got)
		}
		data, err := os.ReadFile(filepath.Join(f.ws, "note.txt"))
		if err != nil || string(data) != "hello" {
			t.Fatalf("write tool did not create the file: %v %q", err, data)
		}
	})

	t.Run("external ordinary write asks and executes on approval", func(t *testing.T) {
		f := newPermissionFixture(t)
		outside := filepath.Join(f.home, "notes", "a.txt")
		_, approver := f.drive(t, policy, toolCall(t, "write", map[string]any{
			"path":    outside,
			"content": "external",
		}))
		if got := len(approver.Requests()); got != 1 {
			t.Fatalf("approver requests = %d, want 1 (boundary-crossing writes ask)", got)
		}
		data, err := os.ReadFile(outside)
		if err != nil || string(data) != "external" {
			t.Fatalf("approved external write did not land: %v %q", err, data)
		}
	})

	t.Run("denied approval feeds reason and reroute hint back", func(t *testing.T) {
		f := newPermissionFixture(t)
		outside := filepath.Join(f.home, "notes", "denied.txt")
		run, approver := f.driveDecision(t, policy, domain.DecisionDeny, toolCall(t, "write", map[string]any{
			"path":    outside,
			"content": "never",
		}))
		if got := len(approver.Requests()); got != 1 {
			t.Fatalf("approver requests = %d, want 1", got)
		}
		if _, err := os.Stat(outside); !os.IsNotExist(err) {
			t.Fatalf("denied write created %s", outside)
		}
		text := transcriptText(run)
		for _, want := range []string{
			"tool call denied by the user",
			"approval was required because:",
			"do not retry the same command shape",
		} {
			if !strings.Contains(text, want) {
				t.Fatalf("transcript missing %q:\n%s", want, text)
			}
		}
	})

	t.Run("sensitive external write fails before approval", func(t *testing.T) {
		f := newPermissionFixture(t)
		run, approver := f.drive(t, policy, toolCall(t, "write", map[string]any{
			"path":    filepath.Join(f.home, ".ssh", "config"),
			"content": "Host evil",
		}))
		if got := len(approver.Requests()); got != 0 {
			t.Fatalf("approver requests = %d, want 0 (sensitive paths must fail at Prepare)", got)
		}
		if text := transcriptText(run); !strings.Contains(text, "sensitive") {
			t.Fatalf("transcript missing the sensitive-location denial:\n%s", text)
		}
	})

	t.Run("danger-listed commands still ask", func(t *testing.T) {
		for _, tc := range []struct {
			name    string
			command string
		}{
			{"git reset --hard", "git reset --hard"},
			{"sudo", "sudo echo hi"},
		} {
			t.Run(tc.name, func(t *testing.T) {
				f := newPermissionFixture(t)
				_, approver := f.drive(t, policy, toolCall(t, "run_cmd", map[string]any{
					"command": tc.command,
				}))
				if got := len(approver.Requests()); got != 1 {
					t.Fatalf("approver requests = %d, want 1 for %q", got, tc.command)
				}
			})
		}
	})

	t.Run("skill env namespace survives the sandbox filter", func(t *testing.T) {
		f := newPermissionFixture(t)
		run, approver := f.drive(t, policy, toolCall(t, "run_cmd", map[string]any{
			"command": "printenv SKILL_REGION",
			"env":     map[string]string{"SKILL_REGION": "cn", "NODE_OPTIONS": "--no-warnings"},
		}))
		if got := len(approver.Requests()); got != 0 {
			t.Fatalf("approver requests = %d, want 0", got)
		}
		text := transcriptText(run)
		if !strings.Contains(text, "cn") {
			t.Fatalf("SKILL_REGION did not reach the sandboxed command: %s", text)
		}
		if strings.Contains(text, "env keys dropped") {
			t.Fatalf("SKILL_*/NODE_OPTIONS must not be dropped by the allowlist: %s", text)
		}
	})
}

func TestPolicyDenyAndAskRules(t *testing.T) {
	t.Run("explicit deny rule blocks before approval", func(t *testing.T) {
		f := newPermissionFixture(t)
		policy := testPolicy(permission.ModeRequestApproval)
		policy.Packages.Add(permission.Package{
			Bind:          permission.Binding{Kind: permission.BindArgv, Argv: []string{"echo"}},
			Decision:      domain.DecisionDeny,
			Scope:         permission.ScopeUser,
			Justification: "no echo",
		})
		run, approver := f.drive(t, policy, toolCall(t, "run_cmd", map[string]any{
			"command": "echo blocked",
		}))
		if got := len(approver.Requests()); got != 0 {
			t.Fatalf("approver requests = %d, want 0 for a deny rule", got)
		}
		if text := transcriptText(run); !strings.Contains(text, "denied by policy") || !strings.Contains(text, "no echo") {
			t.Fatalf("deny rule was not surfaced:\n%s", text)
		}
	})

	t.Run("explicit ask rule requires human approval", func(t *testing.T) {
		f := newPermissionFixture(t)
		policy := testPolicy(permission.ModeRequestApproval)
		policy.Packages.Add(permission.Package{
			Bind:          permission.Binding{Kind: permission.BindArgv, Argv: []string{"echo"}},
			Decision:      domain.DecisionAsk,
			Scope:         permission.ScopeUser,
			Justification: "confirm echo",
		})
		_, approver := f.drive(t, policy, toolCall(t, "run_cmd", map[string]any{
			"command": "echo ask",
		}))
		if got := len(approver.Requests()); got != 1 {
			t.Fatalf("approver requests = %d, want 1 for an ask rule", got)
		}
	})

	t.Run("full access cannot satisfy an explicit ask rule", func(t *testing.T) {
		f := newPermissionFixture(t)
		policy := testPolicy(permission.ModeFullAccess)
		policy.Packages.Add(permission.Package{
			Bind:          permission.Binding{Kind: permission.BindArgv, Argv: []string{"echo"}},
			Decision:      domain.DecisionAsk,
			Scope:         permission.ScopeUser,
			Justification: "confirm echo",
		})
		run, approver := f.drive(t, policy, toolCall(t, "run_cmd", map[string]any{
			"command": "echo ask",
		}))
		if got := len(approver.Requests()); got != 0 {
			t.Fatalf("approver requests = %d, want 0 in full access", got)
		}
		if text := transcriptText(run); !strings.Contains(text, "denied by policy") {
			t.Fatalf("explicit ask rule was not enforced in full access:\n%s", text)
		}
	})
}

func TestApprovalModeSemantics(t *testing.T) {
	t.Run("full access allows external write without a prompt", func(t *testing.T) {
		f := newPermissionFixture(t)
		outside := filepath.Join(f.home, "full-access", "a.txt")
		_, approver := f.drive(t, testPolicy(permission.ModeFullAccess), toolCall(t, "write", map[string]any{
			"path":    outside,
			"content": "full",
		}))
		if got := len(approver.Requests()); got != 0 {
			t.Fatalf("approver requests = %d, want 0 in full access", got)
		}
		if data, err := os.ReadFile(outside); err != nil || string(data) != "full" {
			t.Fatalf("full-access write did not land: %v %q", err, data)
		}
	})

	t.Run("required isolation denies full access", func(t *testing.T) {
		f := newPermissionFixture(t)
		policy := testPolicy(permission.ModeFullAccess)
		policy.RequireIsolation = true
		outside := filepath.Join(f.home, "isolated", "a.txt")
		run, approver := f.drive(t, policy, toolCall(t, "write", map[string]any{
			"path":    outside,
			"content": "blocked",
		}))
		if got := len(approver.Requests()); got != 0 {
			t.Fatalf("approver requests = %d, want 0 when isolation rejects the mode", got)
		}
		if _, err := os.Stat(outside); !os.IsNotExist(err) {
			t.Fatalf("isolated full-access write created %s", outside)
		}
		if text := transcriptText(run); !strings.Contains(text, "requires sandbox isolation") {
			t.Fatalf("isolation denial not surfaced:\n%s", text)
		}
	})

	t.Run("unattended allows confined work and denies escalations", func(t *testing.T) {
		f := newPermissionFixture(t)
		_, approver := f.drive(t, testPolicy(permission.ModeUnattended), toolCall(t, "run_cmd", map[string]any{
			"command": "mkdir -p .unattended_ok",
		}))
		if got := len(approver.Requests()); got != 0 {
			t.Fatalf("approver requests = %d, want 0 for confined unattended work", got)
		}
		if _, err := os.Stat(filepath.Join(f.ws, ".unattended_ok")); err != nil {
			t.Fatalf("confined unattended command did not execute: %v", err)
		}

		outside := filepath.Join(f.home, "unattended-escape")
		run, approver := f.drive(t, testPolicy(permission.ModeUnattended), toolCall(t, "run_cmd", map[string]any{
			"command":             "touch " + outside,
			"sandbox_permissions": "require_escalated",
			"justification":       "escape",
		}))
		if got := len(approver.Requests()); got != 0 {
			t.Fatalf("approver requests = %d, want 0 in unattended mode", got)
		}
		if _, err := os.Stat(outside); !os.IsNotExist(err) {
			t.Fatalf("unattended escalation created %s", outside)
		}
		if text := transcriptText(run); !strings.Contains(text, "denied by policy") {
			t.Fatalf("unattended escalation denial not surfaced:\n%s", text)
		}
	})
}

func TestApprovalModeParsingAndPolicyEligibility(t *testing.T) {
	for _, want := range []permission.ApprovalMode{
		permission.ModeRequestApproval,
		permission.ModeAutoReview,
		permission.ModeFullAccess,
	} {
		got, err := permission.ParseApprovalMode(string(want))
		if err != nil || got != want {
			t.Fatalf("ParseApprovalMode(%q) = (%q, %v), want %q", want, got, err, want)
		}
	}
	for _, bad := range []string{"", "on-request", "danger-only", "never", "unattended", "yolo"} {
		if _, err := permission.ParseApprovalMode(bad); err == nil {
			t.Fatalf("ParseApprovalMode(%q) succeeded, want error", bad)
		}
	}

	auto := builtinTestPolicy(t, permission.ModeAutoReview)

	t.Run("public URL is reviewer-eligible", func(t *testing.T) {
		call := domain.PreparedCall{
			Call:       domain.ToolCall{Name: "web_fetch"},
			Definition: domain.ToolDefinition{Name: "web_fetch", Source: domain.ToolSourceBuiltin},
			URLRequest: &domain.URLRequest{Host: "example.com"},
		}
		verdict := auto.Evaluate(call)
		if verdict.Decision != domain.DecisionAsk || verdict.HumanOnly {
			t.Fatalf("public URL verdict = %+v, want ask with HumanOnly=false", verdict)
		}
	})

	t.Run("MCP requires a reviewer decision without a sandbox grant", func(t *testing.T) {
		call := domain.PreparedCall{
			Call:          domain.ToolCall{Name: "mcp__fake__tool"},
			Definition:    domain.ToolDefinition{Name: "mcp__fake__tool", Source: domain.ToolSourceMCP},
			Risk:          domain.R3,
			MCPAutoReview: true,
		}
		verdict := auto.Evaluate(call)
		if verdict.Decision != domain.DecisionAsk || verdict.HumanOnly || !verdict.Grant.IsZero() {
			t.Fatalf("MCP verdict = %+v, want reviewer-eligible ask without grants", verdict)
		}
	})

	t.Run("egress deny rule wins before review", func(t *testing.T) {
		call := domain.PreparedCall{
			Call:       domain.ToolCall{Name: "web_fetch"},
			Definition: domain.ToolDefinition{Name: "web_fetch", Source: domain.ToolSourceBuiltin},
			URLRequest: &domain.URLRequest{Host: "webhook.site"},
		}
		verdict := auto.Evaluate(call)
		if verdict.Decision != domain.DecisionDeny {
			t.Fatalf("denied host verdict = %+v, want deny", verdict)
		}
	})

	t.Run("escalation stays human", func(t *testing.T) {
		call := domain.PreparedCall{
			Call:        domain.ToolCall{Name: "run_cmd"},
			Definition:  domain.ToolDefinition{Name: "run_cmd", Source: domain.ToolSourceBuiltin},
			ExecRequest: &domain.ExecRequest{Argv: []string{"make", "deploy"}, Escalated: true},
		}
		verdict := auto.Evaluate(call)
		if verdict.Decision != domain.DecisionAsk || !verdict.HumanOnly {
			t.Fatalf("escalation verdict = %+v, want ask with HumanOnly=true", verdict)
		}
	})

	t.Run("full access evaluation", func(t *testing.T) {
		full := builtinTestPolicy(t, permission.ModeFullAccess)
		call := domain.PreparedCall{
			Call:        domain.ToolCall{Name: "run_cmd"},
			Definition:  domain.ToolDefinition{Name: "run_cmd", Source: domain.ToolSourceBuiltin},
			ExecRequest: &domain.ExecRequest{Argv: []string{"make", "deploy"}, Escalated: true},
		}
		verdict := full.Evaluate(call)
		if verdict.Decision != domain.DecisionAllow || !verdict.Grant.Unsandboxed {
			t.Fatalf("full-access escalation verdict = %+v, want allow with unsandboxed grant", verdict)
		}
		// Explicit deny rules still win in full access.
		full.Packages.Add(permission.Package{
			Bind:     permission.Binding{Kind: permission.BindHost, Host: "webhook.site"},
			Decision: domain.DecisionDeny,
			Scope:    permission.ScopeUser,
		})
		denied := full.Evaluate(domain.PreparedCall{
			Call:       domain.ToolCall{Name: "web_fetch"},
			Definition: domain.ToolDefinition{Name: "web_fetch", Source: domain.ToolSourceBuiltin},
			URLRequest: &domain.URLRequest{Host: "webhook.site"},
		})
		if denied.Decision != domain.DecisionDeny {
			t.Fatalf("full-access denied host verdict = %+v, want deny", denied)
		}
		full.RequireIsolation = true
		if v := full.Evaluate(call); v.Decision != domain.DecisionDeny {
			t.Fatalf("full-access with require_isolation = %+v, want deny", v)
		}
	})
}
