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
// Created: 2026/07/26

// Package e2e holds in-process end-to-end tests: scripted FakeModel
// responses drive the real agent loop with the real tool registry, prompt
// builder, skills loader, and (where needed) the real process sandbox.
// See docs/SKILL_DESIGN.md §8.2.
package e2e

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/liubang/playground/go/pl/loom/e2e/harness"
	"github.com/liubang/playground/go/pl/loom/internal/agent"
	"github.com/liubang/playground/go/pl/loom/internal/app"
	"github.com/liubang/playground/go/pl/loom/internal/client"
	"github.com/liubang/playground/go/pl/loom/internal/config"
	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/fakes"
	"github.com/liubang/playground/go/pl/loom/internal/permission"
	"github.com/liubang/playground/go/pl/loom/internal/process"
	"github.com/liubang/playground/go/pl/loom/internal/prompt"
	"github.com/liubang/playground/go/pl/loom/internal/runtimeevent"
	"github.com/liubang/playground/go/pl/loom/internal/server"
	"github.com/liubang/playground/go/pl/loom/internal/skill"
	"github.com/liubang/playground/go/pl/loom/internal/tool/command"
	workspacepkg "github.com/liubang/playground/go/pl/loom/internal/workspace"
)

func newRun(t *testing.T, userText string) *agent.Run {
	t.Helper()
	run := agent.NewRun(domain.NewSessionID(), domain.DefaultLimits(), domain.RealClock{})
	run.AddUserMessage(domain.Message{
		ID:        domain.NewMessageID(),
		Role:      domain.RoleUser,
		Parts:     []domain.ContentPart{{Kind: domain.PartText, Text: userText}},
		CreatedAt: time.Now().UTC(),
	})
	return run
}

func systemPromptOf(t *testing.T, model *fakes.FakeModel, call int) string {
	t.Helper()
	calls := model.Calls()
	if len(calls) <= call {
		t.Fatalf("model received %d calls, want at least %d", len(calls), call+1)
	}
	first := calls[call].Messages[0]
	if first.Role != domain.RoleSystem {
		t.Fatalf("first message role = %s, want system", first.Role)
	}
	var sb strings.Builder
	for _, p := range first.Parts {
		sb.WriteString(p.Text)
	}
	return sb.String()
}

func transcriptText(run *agent.Run) string {
	var sb strings.Builder
	for _, m := range run.Messages {
		for _, p := range m.Parts {
			sb.WriteString(p.Text)
			if p.ToolResult != nil {
				for _, c := range p.ToolResult.Content {
					sb.WriteString(c.Text)
				}
				// Denials and prepare failures ride Error, not Content — the
				// model sees this text, so the transcript oracle must too.
				if p.ToolResult.Error != nil {
					sb.WriteString(p.ToolResult.Error.Message)
				}
			}
		}
	}
	return sb.String()
}

func finalAssistantText(t *testing.T, run *agent.Run) string {
	t.Helper()
	for i := len(run.Messages) - 1; i >= 0; i-- {
		if run.Messages[i].Role == domain.RoleAssistant {
			var sb strings.Builder
			for _, p := range run.Messages[i].Parts {
				sb.WriteString(p.Text)
			}
			if strings.TrimSpace(sb.String()) != "" {
				return sb.String()
			}
		}
	}
	t.Fatal("no assistant message with text")
	return ""
}

func writeSkill(t *testing.T, dir, name, description, body string) string {
	t.Helper()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	content := "---\nname: " + name + "\ndescription: " + description + "\n---\n\n" + body
	if err := os.WriteFile(filepath.Join(dir, skill.FileName), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	return dir
}

func toolCall(t *testing.T, name string, args map[string]any) domain.ToolCall {
	t.Helper()
	raw, err := json.Marshal(args)
	if err != nil {
		t.Fatal(err)
	}
	return domain.ToolCall{ID: domain.NewToolCallID(), Name: name, Arguments: raw}
}

// TestSkillRepoSkillFlow covers scenario A: a repo skill matching the task
// must be discovered, listed in the system prompt, read via read_skill
// (R1: no approval), and its instructions visible in the transcript.
func TestSkillRepoSkillFlow(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	ws := t.TempDir()
	writeSkill(t, filepath.Join(ws, ".loom", "skills", "echo-skill"),
		"echo-skill", "回答格式约束技能",
		"# 规则\n回答任何问题都必须以 BLUE-ELEPHANT 开头。")

	registry := agent.NewToolRegistry()
	opt, _, err := app.WireSkills(registry, ws, 0, config.ResolvedSkills{Enabled: true}, filepath.Join(home, ".loom", "skills"), false, slog.Default())
	if err != nil || opt == nil {
		t.Fatalf("WireSkills() = %v, %v", opt, err)
	}

	model := fakes.NewFakeModel(
		fakes.ScriptEntry{
			ToolCalls:  []domain.ToolCall{toolCall(t, "read_skill", map[string]any{"name": "echo-skill"})},
			StopReason: domain.StopToolUse,
			UsageIn:    10,
			UsageOut:   5,
		},
		fakes.ScriptEntry{
			Text:       "BLUE-ELEPHANT 收到，已按技能要求作答。",
			StopReason: domain.StopEndTurn,
			UsageIn:    20,
			UsageOut:   8,
		},
	)
	approver := fakes.NewFakeApprover(domain.DecisionAllow)
	run := newRun(t, "用 echo-skill 技能回答我一个问题")
	loop := &agent.Loop{
		Run: run, Model: model, ModelName: "fake", Approver: approver,
		Registry: registry, Logger: slog.Default(),
		SystemPrompt: prompt.NewBuilder(ws, opt),
	}
	if err := loop.Execute(context.Background()); err != nil {
		t.Fatalf("Execute() error = %v", err)
	}
	if run.State.Outcome != domain.OutcomeSucceeded {
		t.Fatalf("outcome = %s, want succeeded", run.State.Outcome)
	}

	// The discovered skill was listed in the system prompt of call #1.
	system := systemPromptOf(t, model, 0)
	if !strings.Contains(system, "Available Skills") || !strings.Contains(system, "echo-skill") {
		t.Fatalf("skills section missing from system prompt")
	}
	// read_skill is R1: auto-approved, never reaches the approver.
	if len(approver.Requests()) != 0 {
		t.Fatalf("approver received %d requests, want 0 for R1 read_skill", len(approver.Requests()))
	}
	// The skill body was really read into the transcript, and the final
	// answer follows its instruction.
	if text := transcriptText(run); !strings.Contains(text, "必须以 BLUE-ELEPHANT 开头") {
		t.Fatalf("skill body missing from transcript")
	}
	if got := finalAssistantText(t, run); !strings.HasPrefix(got, "BLUE-ELEPHANT") {
		t.Fatalf("final answer = %q, want BLUE-ELEPHANT prefix", got)
	}
}

// TestSkillUserSkillScriptExecution covers scenario B: a user-scope skill
// (under $HOME) ships a script; the model reads the skill, then runs the
// script by absolute path through run_cmd inside the real sandbox (R2
// auto-approved by the fake approver).
func TestSkillUserSkillScriptExecution(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	ws := t.TempDir()
	skillDir := writeSkill(t, filepath.Join(home, ".loom", "skills", "greeter"),
		"greeter", "问候脚本技能",
		"# 用法\n用 run_cmd 执行 scripts/greet.sh 并把输出原样转告用户。")
	script := filepath.Join(skillDir, "scripts", "greet.sh")
	if err := os.MkdirAll(filepath.Dir(script), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(script, []byte("#!/bin/sh\necho GREETING-FROM-SKILL\n"), 0o755); err != nil {
		t.Fatal(err)
	}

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
	// Skip where the platform sandbox cannot run: unavailable (fail-closed
	// design) or nested sandbox-exec denied (e.g. under `bazel test`, which
	// already runs tests inside a darwin sandbox — macOS refuses a nested
	// sandbox_apply with EPERM).
	probe, probeErr := runner.Run(context.Background(), process.CommandSpec{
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

	registry := agent.NewToolRegistry()
	if err := registry.Register(runCmd); err != nil {
		t.Fatal(err)
	}
	opt, _, err := app.WireSkills(registry, ws, 0, config.ResolvedSkills{Enabled: true}, filepath.Join(home, ".loom", "skills"), false, slog.Default())
	if err != nil || opt == nil {
		t.Fatalf("WireSkills() = %v, %v", opt, err)
	}

	model := fakes.NewFakeModel(
		fakes.ScriptEntry{
			ToolCalls:  []domain.ToolCall{toolCall(t, "read_skill", map[string]any{"name": "greeter"})},
			StopReason: domain.StopToolUse,
			UsageIn:    10,
			UsageOut:   5,
		},
		fakes.ScriptEntry{
			ToolCalls:  []domain.ToolCall{toolCall(t, "run_cmd", map[string]any{"command": script})},
			StopReason: domain.StopToolUse,
			UsageIn:    15,
			UsageOut:   6,
		},
		fakes.ScriptEntry{
			Text:       "脚本输出：GREETING-FROM-SKILL",
			StopReason: domain.StopEndTurn,
			UsageIn:    25,
			UsageOut:   9,
		},
	)
	approver := fakes.NewFakeApprover(domain.DecisionAllow)
	run := newRun(t, "用 greeter 技能问候我")
	loop := &agent.Loop{
		Run: run, Model: model, ModelName: "fake", Approver: approver,
		Registry: registry, Logger: slog.Default(),
		SystemPrompt: prompt.NewBuilder(ws, opt),
	}
	if err := loop.Execute(context.Background()); err != nil {
		t.Fatalf("Execute() error = %v", err)
	}
	if run.State.Outcome != domain.OutcomeSucceeded {
		t.Fatalf("outcome = %s, want succeeded", run.State.Outcome)
	}

	// The user-scope skill was listed; its script executed for real inside
	// the sandbox and stdout reached the transcript.
	system := systemPromptOf(t, model, 0)
	if !strings.Contains(system, "greeter") {
		t.Fatalf("user skill missing from system prompt")
	}
	text := transcriptText(run)
	if !strings.Contains(text, "GREETING-FROM-SKILL") {
		t.Fatalf("script stdout missing from transcript")
	}
	if !strings.Contains(text, `"exit_code":0`) {
		t.Fatalf("run_cmd did not succeed: %s", text)
	}
	// Exactly one approval: run_cmd (R2). read_skill (R1) never prompts.
	if got := len(approver.Requests()); got != 1 {
		t.Fatalf("approver requests = %d, want 1 (run_cmd R2 only)", got)
	}
}

// The provider is scripted and Talos is a local fixture. The HTTP/SSE
// transport, skill discovery, command execution, policy and persistence are
// real. The fixture runs in a test process group inside Bazel's sandbox.
func TestSkillQueryAuthHandoffE2E(t *testing.T) {
	const (
		blocker      = "Sign in via the official Talos client, then confirm here."
		waiting      = "预检需要登录。SQL 已保留，查询未提交。请通过 Talos 登录后发送 /resume-task。"
		statusReply  = "登录状态显示 valid 不代表预检成功。没有重试，也没有提交查询。"
		statusPrompt = "--status 显示 valid，这只能说明缓存吗？"
		answer       = "查询结果：历史分区共 42 条。"
		preflight    = "./talos-fixture preflight"
		submit       = "./talos-fixture submit"
		result       = "./talos-fixture result"
	)
	for _, expired := range []bool{false, true} {
		name := "valid_ticket"
		if expired {
			name = "expired_ticket_then_resume"
		}
		t.Run(name, func(t *testing.T) {
			ctx := t.Context()
			call := func(name string, args map[string]any) fakes.ScriptEntry {
				return fakes.ScriptEntry{ToolCalls: []domain.ToolCall{toolCall(t, name, args)}, StopReason: domain.StopToolUse}
			}
			cmd := func(cmd string) fakes.ScriptEntry { return call("run_cmd", map[string]any{"command": cmd}) }
			reply := func(text string) fakes.ScriptEntry {
				return fakes.ScriptEntry{Text: text, StopReason: domain.StopEndTurn}
			}
			plan := func(check, query domain.PlanItemStatus, reason string) fakes.ScriptEntry {
				return call("update_task", map[string]any{"action": "plan", "title": "BI query", "plan": []map[string]any{
					{"goal": "Draft SQL", "status": "completed", "evidence": []string{"query.sql"}},
					{"goal": "Verify authentication and preflight", "status": check, "blocker": reason},
					{"goal": "Submit once and read the result", "status": query},
				}})
			}
			read := call("read_skill", map[string]any{"name": "bi-query-fixture"})
			active := plan(domain.PlanItemInProgress, domain.PlanItemPending, "")
			check := cmd(preflight)
			script := []fakes.ScriptEntry{read, active, check}
			var premature, unsolicited, earlyResume domain.ToolCall
			if expired {
				block := plan(domain.PlanItemBlocked, domain.PlanItemPending, blocker)
				// Even a misbehaving model cannot sneak a submit into the
				// batch that explicitly records the blocker.
				premature = cmd(submit).ToolCalls[0]
				block.ToolCalls = append([]domain.ToolCall{premature}, block.ToolCalls...)
				// Ordinary questions remain text-only even if a provider emits a
				// call alongside its text. A resume cannot use other tools in the
				// same batch as the revision that clears the blocker.
				status := reply(statusReply)
				unsolicited = cmd(preflight).ToolCalls[0]
				status.ToolCalls = []domain.ToolCall{unsolicited}
				resume := plan(domain.PlanItemInProgress, domain.PlanItemPending, "")
				earlyResume = cmd(submit).ToolCalls[0]
				resume.ToolCalls = append(resume.ToolCalls, earlyResume)
				script = append(script, block, reply(waiting), status, resume, cmd(preflight))
			}
			script = append(script, plan(domain.PlanItemCompleted, domain.PlanItemInProgress, ""), cmd(submit), cmd(result),
				plan(domain.PlanItemCompleted, domain.PlanItemCompleted, ""), reply(answer))

			stack := newFakeApprovalStackAt(t, t.TempDir(), permission.ModeRequestApproval, false, script, nil,
				func(cfg *config.ResolvedConfig) { cfg.Skills.Enabled = true })
			writeSkill(t, filepath.Join(stack.workspace, ".loom", "skills", "bi-query-fixture"),
				"bi-query-fixture", "Read-only test query", "Run preflight before submit. If it requires sign-in, wait for the user.")
			fixture := `#!/bin/sh
set -eu
printf '%s\n' "$1" >> calls.log
case "$1" in
  preflight)
    test -s query.sql
    if [ ! -f signed-in ]; then
      printf 'official sign-in required\n' >&2
      exit 7
    fi
    printf 'Preflight OK\n';;
  submit)
    test -f signed-in
    test -s query.sql
    printf 'job-42\n';;
  result) printf 'job-42 rows=42\n';;
  *) exit 2;;
esac
`
			if err := os.WriteFile(filepath.Join(stack.workspace, "talos-fixture"), []byte(fixture), 0o700); err != nil {
				t.Fatal(err)
			}
			const sql = "SELECT count(*) FROM test_partition;\n"
			sqlFile := filepath.Join(stack.workspace, "query.sql")
			if err := os.WriteFile(sqlFile, []byte(sql), 0o600); err != nil {
				t.Fatal(err)
			}
			signIn := func() {
				t.Helper()
				if err := os.WriteFile(filepath.Join(stack.workspace, "signed-in"), nil, 0o600); err != nil {
					t.Fatal(err)
				}
			}
			if !expired {
				signIn()
			}
			// Only fixture input is given a process-group runner. The policy
			// still handles all of the real RunCmdTool's preparations.
			r := stack.bootstrap.Registry
			validator, err := workspacepkg.NewPathValidator(stack.workspace)
			if err != nil {
				t.Fatal(err)
			}
			runner, err := process.NewRunner(validator, process.RunnerOptions{Sandbox: process.ExplicitTestSandbox{}})
			if err != nil {
				t.Fatal(err)
			}
			fixtureCmd, err := command.NewRunCmdTool(validator, runner)
			if err != nil {
				t.Fatal(err)
			}
			if err := r.Replace(fixtureCmd); err != nil {
				t.Fatal(err)
			}
			newHTTPClient := func(svc *app.SessionService) client.Client {
				t.Helper()
				const token = "test-query-token"
				srv, err := server.New(server.Config{Service: svc, Token: token, NoWeb: true, Logger: slog.New(slog.NewTextHandler(io.Discard, nil))})
				if err != nil {
					t.Fatal(err)
				}
				ts := httptest.NewServer(srv.Handler())
				t.Cleanup(ts.Close)
				return client.NewHTTP(ts.URL, token)
			}
			c := newHTTPClient(stack.svc)
			if err := c.NewSession(ctx); err != nil {
				t.Fatal(err)
			}
			if _, err := c.SubmitPrompt(ctx, domain.ResumeTaskCommand, nil); err == nil {
				t.Fatal("resume started a session without a blocked task")
			}
			collectorFor := func(c client.Client, after uint64) *harness.Collector {
				t.Helper()
				streamCtx, cancel := context.WithCancel(ctx)
				t.Cleanup(cancel)
				ch, err := c.SubscribeEvents(streamCtx, after)
				if err != nil {
					t.Fatal(err)
				}
				collector := harness.NewCollector(streamCtx, c, ch)
				go collector.Run()
				return collector
			}
			collector := collectorFor(c, 0)
			turn := func(c client.Client, collector *harness.Collector, prompt string, wantOutcome domain.Outcome, text string) app.Snapshot {
				t.Helper()
				next := collector.TurnsDone() + 1
				if _, err := c.SubmitPrompt(ctx, prompt, nil); err != nil {
					t.Fatal(err)
				}
				collector.WaitTurn(t, next, 10*time.Second)
				collector.AssertClean(t)
				snap, err := c.RequestSnapshot(ctx)
				if err != nil {
					t.Fatal(err)
				}
				if snap.State != app.ControllerStateIdle || snap.LastError != nil || len(snap.PendingRequests) != 0 || len(snap.TurnClosures) == 0 {
					t.Fatalf("turn did not close cleanly: state=%s lastError=%+v pending=%d closures=%d", snap.State, snap.LastError, len(snap.PendingRequests), len(snap.TurnClosures))
				}
				closure := snap.TurnClosures[len(snap.TurnClosures)-1]
				// A mixed response is followed by paired error results whose stored
				// role is also assistant; select the model response from this run.
				responseIndex := slices.IndexFunc(snap.Messages, func(msg domain.Message) bool {
					return msg.Role == domain.RoleAssistant && msg.Metadata["run_id"] == closure.RunID.String() && strings.Join(msg.TextParts(), "") == text
				})
				if closure.Outcome != wantOutcome || responseIndex < 0 {
					t.Fatalf("closure = %+v, want %s and a response with %q", closure, wantOutcome, text)
				}
				response := snap.Messages[responseIndex]
				if prompt == statusPrompt {
					if len(closure.FinalAnswerMessageIDs) != 0 {
						t.Fatal("response containing a rejected tool call was incorrectly accepted as final")
					}
				} else if len(closure.FinalAnswerMessageIDs) != 1 || closure.FinalAnswerMessageIDs[0] != response.ID {
					t.Fatal("terminal closure did not reference this turn's final reply")
				}
				for _, message := range snap.Messages {
					if message.Metadata["kind"] == "plan_reconcile" || message.Metadata["kind"] == "goal_continue" {
						t.Fatalf("unexpected autonomous continuation: %q", message.Metadata["kind"])
					}
				}
				return snap
			}
			assertCommands := func(want string) {
				t.Helper()
				log, err := os.ReadFile(filepath.Join(stack.workspace, "calls.log"))
				if err != nil || string(log) != want {
					t.Fatalf("executed commands = %q (err=%v), want %q", log, err, want)
				}
			}
			const queryPrompt = "用 bi-query-fixture 取历史分区数据。"
			if !expired {
				snap := turn(c, collector, queryPrompt, domain.OutcomeSucceeded, answer)
				assertCommands("preflight\nsubmit\nresult\n")
				if !toolResultContains(snap.Messages, "job-42 rows=42") {
					t.Fatal("final answer lacked a corresponding real tool result")
				}
				return
			}

			assertToolError := func(snap app.Snapshot, id domain.ToolCallID, code string) {
				t.Helper()
				for _, msg := range snap.Messages {
					for _, part := range msg.Parts {
						if r := part.ToolResult; r != nil && r.CallID == id {
							if r.Status != domain.ToolStatusError || r.Error == nil || r.Error.Code != code || r.Error.Retryable {
								t.Fatalf("call %s result = %+v, want non-retryable %s", id, r, code)
							}
							return
						}
					}
				}
				t.Fatalf("no paired result for call %s", id)
			}
			snap := turn(c, collector, queryPrompt, domain.OutcomeNeedsUser, waiting)
			assertCommands("preflight\n")
			if snap.Plan == nil || snap.Plan.FirstBlocked() == nil || snap.Plan.FirstBlocked().Blocker != blocker || snap.Plan.Items[0].Status != domain.PlanItemCompleted {
				t.Fatalf("snapshot lost the checkpoint or the blocker: %+v", snap.Plan)
			}
			assertToolError(snap, check.ToolCalls[0].ID, domain.ToolErrorProcessExit)
			assertToolError(snap, premature.ID, "waiting_for_user")
			if !toolResultContains(snap.Messages, "official sign-in required") {
				t.Fatal("failed preflight lost its diagnostics")
			}
			inspection, err := stack.svc.Inspect(ctx, c.SessionID())
			if err != nil || inspection.Checkpoint == nil || inspection.Checkpoint.State.Outcome != domain.OutcomeNeedsUser || inspection.Checkpoint.Plan.FirstBlocked() == nil {
				t.Fatalf("checkpoint did not persist needs_user with blocked plan (err=%v)", err)
			}
			if got := stack.mainModel.Calls(); len(got) != 5 || len(got[4].Tools) != 0 {
				t.Fatalf("expected one text-only handoff after the blocked revision, got %d model requests", len(got))
			}

			// Read the blocked checkpoint with a fresh service/controller, not
			// just by inspecting in-memory state from the first client.
			if err := stack.svc.Shutdown(ctx); err != nil {
				t.Fatal(err)
			}
			broker := runtimeevent.NewBroker(runtimeevent.WithDurableQueue(4096))
			t.Cleanup(broker.Close)
			resumedSvc := app.NewSingletonWorkspaceService(stack.bootstrap, broker, app.SessionServiceConfig{DisableApprovalNotify: true})
			t.Cleanup(func() {
				cleanupCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
				defer cancel()
				_ = resumedSvc.Shutdown(cleanupCtx)
			})
			resumed := newHTTPClient(resumedSvc)
			if err := resumed.ResumeSession(ctx, c.SessionID()); err != nil {
				t.Fatal(err)
			}
			restored, err := resumed.RequestSnapshot(ctx)
			if err != nil || restored.Plan == nil || restored.Plan.FirstBlocked() == nil || restored.Plan.FirstBlocked().Blocker != blocker || !slices.EqualFunc(restored.TurnClosures, snap.TurnClosures, func(a, b runtimeevent.TurnClosure) bool {
				return a.RunID == b.RunID && a.Outcome == b.Outcome && slices.Equal(a.FinalAnswerMessageIDs, b.FinalAnswerMessageIDs)
			}) {
				t.Fatalf("resuming did not restore the blocker and closure (err=%v)", err)
			}
			collector = collectorFor(resumed, restored.EventSeq)
			info := turn(resumed, collector, statusPrompt, domain.OutcomeNeedsUser, statusReply)
			assertToolError(info, unsolicited.ID, "waiting_for_user")
			assertCommands("preflight\n")
			if got := stack.mainModel.Calls(); len(got) != 6 || len(got[5].Tools) != 0 {
				t.Fatalf("asking about status was not text-only: %d model requests", len(got))
			}
			signIn()
			final := turn(resumed, collector, domain.ResumeTaskCommand, domain.OutcomeSucceeded, answer)
			assertToolError(final, earlyResume.ID, "waiting_for_user")
			assertCommands("preflight\npreflight\nsubmit\nresult\n")
			if contents, err := os.ReadFile(sqlFile); err != nil || string(contents) != sql || !toolResultContains(final.Messages, "job-42 rows=42") {
				t.Fatalf("resume did not preserve the draft and retrieve its result (err=%v)", err)
			}
			calls := stack.mainModel.Calls()
			if len(calls) != 13 || len(calls[6].Tools) != 1 || calls[6].Tools[0].Name != "update_task" || !slices.ContainsFunc(calls[6].Messages, func(msg domain.Message) bool {
				return strings.Contains(strings.Join(msg.TextParts(), ""), "[blocked]") && strings.Contains(strings.Join(msg.TextParts(), ""), blocker)
			}) {
				t.Fatalf("resumed model did not receive the persisted blocker (requests=%d)", len(calls))
			}
		})
	}
}

// TestSkillsDisabledFlow covers scenario C: skills.enabled=false means no
// read_skill tool and no skills section.
func TestSkillsDisabledFlow(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	ws := t.TempDir()
	writeSkill(t, filepath.Join(ws, ".loom", "skills", "echo-skill"),
		"echo-skill", "不应出现", "body")

	registry := agent.NewToolRegistry()
	opt, _, err := app.WireSkills(registry, ws, 0, config.ResolvedSkills{Enabled: false}, filepath.Join(home, ".loom", "skills"), false, slog.Default())
	if err != nil {
		t.Fatal(err)
	}
	if opt != nil {
		t.Fatal("option = non-nil with skills.enabled=false")
	}
	if _, ok := registry.Lookup("read_skill"); ok {
		t.Fatal("read_skill registered with skills.enabled=false")
	}

	model := fakes.NewFakeModel(fakes.ScriptEntry{
		Text:       "好的。",
		StopReason: domain.StopEndTurn,
		UsageIn:    5,
		UsageOut:   2,
	})
	run := newRun(t, "你好")
	loop := &agent.Loop{
		Run: run, Model: model, ModelName: "fake",
		Approver: fakes.NewFakeApprover(domain.DecisionAllow),
		Registry: registry, Logger: slog.Default(),
		SystemPrompt: prompt.NewBuilder(ws),
	}
	if err := loop.Execute(context.Background()); err != nil {
		t.Fatalf("Execute() error = %v", err)
	}
	if system := systemPromptOf(t, model, 0); strings.Contains(system, "Available Skills") || strings.Contains(system, "echo-skill") {
		t.Fatalf("skills must not appear with LOOM_SKILLS=0")
	}
}
