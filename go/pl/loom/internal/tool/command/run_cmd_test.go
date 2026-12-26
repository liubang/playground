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

package command

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/artifact"
	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/process"
	"github.com/liubang/playground/go/pl/loom/internal/tool/toolkit"
	workspacepkg "github.com/liubang/playground/go/pl/loom/internal/workspace"
)

func TestRunCmdToolExternalizesLargeOutput(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	artifactStore, err := artifact.Open(filepath.Join(t.TempDir(), "artifacts"), 4096)
	if err != nil {
		t.Fatalf("artifact.Open() error = %v", err)
	}
	tool, err := NewRunCmdToolWithArtifacts(validator, runner, artifactStore, 2048)
	if err != nil {
		t.Fatalf("NewRunCmdToolWithArtifacts() error = %v", err)
	}
	prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:         stringPtr(pyCmd(python, "import sys; sys.stdout.write('o' * 600); sys.stderr.write('e' * 400)")),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{},
		TimeoutMs:       int64Ptr(2000),
		MaxOutputTokens: int64Ptr(256),
	}))
	if err != nil {
		t.Fatalf("Prepare() error = %v", err)
	}
	result := tool.Execute(context.Background(), prepared)
	if result.Status != domain.ToolStatusSuccess {
		t.Fatalf("status = %q, error = %+v", result.Status, result.Error)
	}
	if len(result.Content) != 3 || result.Content[1].Kind != domain.PartArtifact || result.Content[1].Artifact == nil ||
		result.Content[2].Kind != domain.PartArtifact || result.Content[2].Artifact == nil {
		t.Fatalf("content = %+v, want preview and stdout/stderr artifacts", result.Content)
	}
	// stdout/stderr artifacts are process output (text), not images: the
	// declared media type keeps renderers from treating them as pictures.
	if result.Content[1].Artifact.MediaType != "text/plain" || result.Content[2].Artifact.MediaType != "text/plain" {
		t.Fatalf("artifact media types = %q/%q, want text/plain",
			result.Content[1].Artifact.MediaType, result.Content[2].Artifact.MediaType)
	}
	var preview runCmdOutput
	if err := json.Unmarshal([]byte(result.Content[0].Text), &preview); err != nil {
		t.Fatalf("decode preview: %v", err)
	}
	if !preview.Truncated || !preview.StdoutPreviewTruncated || preview.StderrPreviewTruncated ||
		preview.StdoutBytes != 600 || preview.StderrBytes != 400 || len(result.Content[0].Text) > 2048 {
		t.Fatalf("unexpected preview metadata (encoded=%d): %+v", len(result.Content[0].Text), preview)
	}
	stdout, err := artifactStore.ReadAll(context.Background(), *result.Content[1].Artifact)
	if err != nil {
		t.Fatalf("ReadAll stdout artifact: %v", err)
	}
	stderr, err := artifactStore.ReadAll(context.Background(), *result.Content[2].Artifact)
	if err != nil {
		t.Fatalf("ReadAll stderr artifact: %v", err)
	}
	if len(stdout) != 600 || len(stderr) != 400 || strings.Trim(string(stdout), "o") != "" || strings.Trim(string(stderr), "e") != "" {
		t.Fatalf("unexpected complete artifacts: stdout=%d stderr=%d", len(stdout), len(stderr))
	}
	if result.Metadata["stdout_artifact_id"] != result.Content[1].Artifact.ID.String() ||
		result.Metadata["stderr_artifact_id"] != result.Content[2].Artifact.ID.String() {
		t.Fatalf("artifact metadata = %+v", result.Metadata)
	}
}

func TestBoundCommandOutputPreservesHeadAndTailWithinEncodedLimit(t *testing.T) {
	payload := runCmdOutput{
		Stdout: strings.Repeat("h", 200) + "STDOUT_TAIL",
		Stderr: strings.Repeat("e", 200) + "STDERR_TAIL",
	}
	if err := boundCommandOutput(&payload, 1024); err != nil {
		t.Fatalf("boundCommandOutput: %v", err)
	}
	encoded, err := json.Marshal(payload)
	if err != nil {
		t.Fatalf("Marshal: %v", err)
	}
	if len(encoded) > 1024 || !strings.Contains(payload.Stdout, "STDOUT_TAIL") || !strings.Contains(payload.Stderr, "STDERR_TAIL") {
		t.Fatalf("bounded output lost tail or exceeded limit: encoded=%d payload=%+v", len(encoded), payload)
	}
}

func TestRunCmdToolMarksArtifactTruncationAndDrainsProcessOutput(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	artifactStore, err := artifact.Open(filepath.Join(t.TempDir(), "artifacts"), 64)
	if err != nil {
		t.Fatalf("artifact.Open() error = %v", err)
	}
	tool, err := NewRunCmdToolWithArtifacts(validator, runner, artifactStore, 2048)
	if err != nil {
		t.Fatalf("NewRunCmdToolWithArtifacts() error = %v", err)
	}
	prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:    stringPtr(pyCmd(python, "import sys; sys.stdout.write('x' * 500); sys.stderr.write('y' * 300)")),
		WorkingDir: stringPtr(root), Env: &map[string]string{}, TimeoutMs: int64Ptr(2000), MaxOutputTokens: int64Ptr(256),
	}))
	if err != nil {
		t.Fatalf("Prepare: %v", err)
	}
	result := tool.Execute(context.Background(), prepared)
	if result.Status != domain.ToolStatusSuccess {
		t.Fatalf("Execute result = %+v", result)
	}
	var output runCmdOutput
	if err := json.Unmarshal([]byte(result.Content[0].Text), &output); err != nil {
		t.Fatalf("decode output: %v", err)
	}
	if !output.StdoutArtifactTruncated || !output.StderrArtifactTruncated || output.StdoutBytes != 500 || output.StderrBytes != 300 {
		t.Fatalf("unexpected truncation metadata: %+v", output)
	}
	stdout, err := artifactStore.ReadAll(context.Background(), *output.StdoutArtifact)
	if err != nil || len(stdout) != 64 {
		t.Fatalf("stdout artifact = %d bytes, %v", len(stdout), err)
	}
}

func TestRunCmdToolArtifactFailureDoesNotEmbedLargeOutput(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	tool, err := NewRunCmdToolWithArtifacts(validator, runner, failingArtifactWriter{}, 2048)
	if err != nil {
		t.Fatalf("NewRunCmdToolWithArtifacts() error = %v", err)
	}
	prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:         stringPtr(pyCmd(python, "print('x' * 1000)")),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{},
		TimeoutMs:       int64Ptr(2000),
		MaxOutputTokens: int64Ptr(256),
	}))
	if err != nil {
		t.Fatalf("Prepare() error = %v", err)
	}
	result := tool.Execute(context.Background(), prepared)
	if result.Status != domain.ToolStatusError || result.Error == nil || result.Error.Code != string(domain.ErrUnavailable) {
		t.Fatalf("result = %+v, want unavailable error", result)
	}
	if len(result.Content) != 0 {
		t.Fatalf("failure leaked command output: %+v", result.Content)
	}
}

type failingArtifactWriter struct{}

func (failingArtifactWriter) Begin(context.Context) (domain.StagedArtifact, error) {
	return nil, errors.New("injected artifact failure")
}

func (failingArtifactWriter) Read(_ context.Context, _ domain.ArtifactRef) ([]byte, error) {
	return nil, errors.New("injected artifact failure")
}

func TestRunCmdToolSuccessAndNonZeroExit(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:      process.ExplicitTestSandbox{},
		EnvAllowlist: []string{"PATH", "SAFE_VALUE", "MY_SECRET_TOKEN", "LANG", "TMPDIR"},
		LookPath:     exec.LookPath,
	})
	tool := newTool(t, validator, runner)

	workingDir := mustMkdirAllPath(t, filepath.Join(root, "subdir"))
	// The command uses the bare interpreter name (not the absolute path)
	// to keep the approval description within its display budget — the
	// PATH allowlist entry below makes the lookup work inside the sandbox.
	prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:         stringPtr("python3 -c \"import json, os, sys; print(json.dumps({'argv': sys.argv[1:], 'cwd': os.getcwd(), 'safe': os.environ.get('SAFE_VALUE', ''), 'secret': os.environ.get('MY_SECRET_TOKEN', '')}, sort_keys=True)); sys.stderr.buffer.write(b'bad\\xfferr')\" alpha beta"),
		WorkingDir:      stringPtr(workingDir),
		Env:             &map[string]string{"SAFE_VALUE": "kept", "MY_SECRET_TOKEN": "drop-me"},
		TimeoutMs:       int64Ptr(2000),
		MaxOutputTokens: int64Ptr(1024),
	}))
	if err != nil {
		t.Fatalf("Prepare() error = %v", err)
	}
	if got, want := prepared.Definition.Capabilities, []domain.Capability{domain.CapProcessExec}; len(got) != len(want) || got[0] != want[0] {
		t.Fatalf("capabilities = %v, want %v", got, want)
	}
	if prepared.Risk != domain.R2 {
		t.Fatalf("prepared.Risk = %v, want R2", prepared.Risk)
	}
	if !strings.Contains(prepared.ApprovalDesc, "python3 -c ") {
		t.Fatalf("approval desc missing the command line: %q", prepared.ApprovalDesc)
	}
	if !strings.Contains(prepared.ApprovalDesc, "env[MY_SECRET_TOKEN, SAFE_VALUE]") {
		t.Fatalf("approval desc missing env keys: %q", prepared.ApprovalDesc)
	}
	if strings.Contains(prepared.ApprovalDesc, "kept") || strings.Contains(prepared.ApprovalDesc, "drop-me") {
		t.Fatalf("approval desc leaked env value: %q", prepared.ApprovalDesc)
	}
	if !strings.Contains(prepared.ApprovalDesc, "cwd='subdir'") || !strings.Contains(prepared.ApprovalDesc, "timeout=2000ms") || !strings.Contains(prepared.ApprovalDesc, "network=loopback-only") {
		t.Fatalf("approval desc missing execution context: %q", prepared.ApprovalDesc)
	}
	if !strings.Contains(prepared.ApprovalDesc, "args_hash=") {
		t.Fatalf("approval desc missing args hash: %q", prepared.ApprovalDesc)
	}
	assertWorkspaceRootBindings(t, prepared, validator.Root())

	// Regression (REVIEW M9): the description was previously built before
	// ArgsHash was signed, so the displayed args_hash came from a different
	// (sha256-of-arguments) fallback and could never be correlated with the
	// ArgsHash recorded in permission events.
	if prepared.ArgsHash == "" {
		t.Fatal("prepared.ArgsHash must be signed")
	}
	if want := "args_hash=" + prepared.ArgsHash[:approvalDescHashPrefixBytes]; !strings.Contains(prepared.ApprovalDesc, want) {
		t.Fatalf("approval desc %q must carry the signed args hash prefix %q", prepared.ApprovalDesc, want)
	}

	result := tool.Execute(context.Background(), prepared)
	if result.Status != domain.ToolStatusSuccess {
		t.Fatalf("Execute() status = %s, want success: %+v", result.Status, result.Error)
	}
	var output runCmdOutput
	decodeToolResult(t, result, &output)
	// Regression (REVIEW M10): MY_SECRET_TOKEN does not survive the sandbox
	// env filter; the drop must be surfaced in the output note so the model
	// learns the constraint instead of retrying blindly.
	if !strings.Contains(output.Note, "MY_SECRET_TOKEN") {
		t.Fatalf("output note must report the dropped env key: %q", output.Note)
	}
	if output.ExitCode != 0 || output.Signal != "" {
		t.Fatalf("unexpected process exit: %+v", output)
	}
	if output.Isolation != process.ProcessGroupIsolation.Name() {
		t.Fatalf("output.Isolation = %q, want %q", output.Isolation, process.ProcessGroupIsolation.Name())
	}
	// The executed program is the shell; the launcher reports the path it
	// resolved via LookPath (/bin/sh may itself be a symlink, so both
	// sides are canonicalized).
	wantSh, err := exec.LookPath("sh")
	if err != nil {
		t.Fatalf("exec.LookPath(sh) error = %v", err)
	}
	if realPath(t, output.ExecutablePath) != realPath(t, wantSh) {
		t.Fatalf("ExecutablePath = %q, want %q", output.ExecutablePath, realPath(t, wantSh))
	}
	if output.Hash == "" {
		t.Fatal("expected executable hash")
	}
	if output.Stderr != "bad?err" {
		t.Fatalf("stderr = %q, want bad?err", output.Stderr)
	}
	var stdout map[string]any
	if err := json.Unmarshal([]byte(output.Stdout), &stdout); err != nil {
		t.Fatalf("json.Unmarshal(stdout) error = %v, stdout=%q", err, output.Stdout)
	}
	if got := stdout["cwd"]; got != realPath(t, workingDir) {
		t.Fatalf("stdout cwd = %v, want %q", got, realPath(t, workingDir))
	}
	if got := stdout["safe"]; got != "kept" {
		t.Fatalf("stdout safe = %v, want kept", got)
	}
	if got := stdout["secret"]; got != "" {
		t.Fatalf("stdout secret = %v, want empty", got)
	}
	argv, ok := stdout["argv"].([]any)
	if !ok || len(argv) != 2 || argv[0] != "alpha" || argv[1] != "beta" {
		t.Fatalf("stdout argv = %#v, want [alpha beta]", stdout["argv"])
	}

	nonZeroPrepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:         stringPtr(pyCmd(python, "import sys; sys.stderr.write('boom\\n'); sys.exit(7)")),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{},
		TimeoutMs:       int64Ptr(2000),
		MaxOutputTokens: int64Ptr(1024),
	}))
	if err != nil {
		t.Fatalf("Prepare(non-zero) error = %v", err)
	}
	nonZero := tool.Execute(context.Background(), nonZeroPrepared)
	if nonZero.Status != domain.ToolStatusError || nonZero.Error == nil || nonZero.Error.Code != domain.ToolErrorProcessExit || nonZero.Error.Retryable {
		t.Fatalf("Execute(non-zero) status = %s, want non-retryable process_exit: %+v", nonZero.Status, nonZero.Error)
	}
	decodeToolResult(t, nonZero, &output)
	if output.ExitCode != 7 || output.Stderr != "boom\n" {
		t.Fatalf("unexpected non-zero output: %+v", output)
	}
}

func TestRunCmdSuccessfulStderrDoesNotSuggestEscalation(t *testing.T) {
	validator, _ := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{Sandbox: process.ExplicitTestSandbox{}})
	tool := newTool(t, validator, runner)
	prepared, err := tool.Prepare(t.Context(), newToolCall(t, rawRunCmdArgs{
		Command: new("printf '%s\\n' 'warning: historical log says permission denied' >&2"),
	}))
	if err != nil {
		t.Fatal(err)
	}
	var out runCmdOutput
	decodeToolResult(t, tool.Execute(t.Context(), prepared), &out)
	if out.ExitCode != 0 || !strings.Contains(out.Stderr, "permission denied") || out.Note != "" {
		t.Fatalf("successful warning = %+v, want stderr preserved with no permission guidance", out)
	}
}

func TestRunCmdReportsListenerConflictWithMaskedExit(t *testing.T) {
	validator, _ := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{Sandbox: process.ExplicitTestSandbox{}})
	tool := newTool(t, validator, runner)
	const failure = `(printf '%s\n' 'listen tcp 127.0.0.1:5173: bind: address already in use' >&2; exit 7)`
	for _, tc := range []struct {
		name string
		cmd  string
		exit int
	}{
		{"command exit retained", failure, 7},
		{"later shell step masks the failure", failure + `; echo "exit=$?"`, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			prepared, err := tool.Prepare(t.Context(), newToolCall(t, rawRunCmdArgs{Command: new(tc.cmd)}))
			if err != nil {
				t.Fatal(err)
			}
			result := tool.Execute(t.Context(), prepared)
			var out runCmdOutput
			decodeToolResult(t, result, &out)
			if out.ExitCode != tc.exit || !strings.Contains(out.Stderr, "address already in use") ||
				!strings.Contains(out.Note, "local listener conflict") || !strings.Contains(out.Note, "Do not repeat the command or request more permissions") {
				t.Fatalf("output = %+v, want shell exit %d and a port-conflict hint without escalation", out, tc.exit)
			}
		})
	}
}

func TestRunCmdToolTimeoutAndCancelled(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)

	timeoutPrepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:         stringPtr(pyCmd(python, "import time; print('start', flush=True); time.sleep(30)")),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{},
		TimeoutMs:       int64Ptr(100),
		MaxOutputTokens: int64Ptr(1024),
	}))
	if err != nil {
		t.Fatalf("Prepare(timeout) error = %v", err)
	}
	timeoutResult := tool.Execute(context.Background(), timeoutPrepared)
	if timeoutResult.Status != domain.ToolStatusTimeout {
		t.Fatalf("timeout status = %s, want timeout: %+v", timeoutResult.Status, timeoutResult.Error)
	}
	var timeoutOutput runCmdOutput
	decodeToolResult(t, timeoutResult, &timeoutOutput)
	if !timeoutOutput.TimedOut || timeoutOutput.Cancelled {
		t.Fatalf("timeout output = %+v, want timed_out only", timeoutOutput)
	}

	cancelPrepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:         stringPtr(pyCmd(python, "import time; time.sleep(30)")),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{},
		TimeoutMs:       int64Ptr(2000),
		MaxOutputTokens: int64Ptr(1024),
	}))
	if err != nil {
		t.Fatalf("Prepare(cancel) error = %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		time.Sleep(100 * time.Millisecond)
		cancel()
	}()
	cancelResult := tool.Execute(ctx, cancelPrepared)
	if cancelResult.Status != domain.ToolStatusCancelled {
		t.Fatalf("cancel status = %s, want cancelled: %+v", cancelResult.Status, cancelResult.Error)
	}
	var cancelOutput runCmdOutput
	decodeToolResult(t, cancelResult, &cancelOutput)
	if cancelOutput.TimedOut || !cancelOutput.Cancelled {
		t.Fatalf("cancel output = %+v, want cancelled only", cancelOutput)
	}
}

func TestRunCmdToolRejectsTamperingAndWorkspaceEscape(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)

	_, err := tool.Prepare(context.Background(), domain.ToolCall{
		ID:        domain.NewToolCallID(),
		Name:      "run_cmd",
		Arguments: json.RawMessage(`{"command":"echo hi","working_dir":".","env":{},"timeout_ms":1,"max_output_bytes":1,"extra":true}`),
	})
	assertAgentErrorCode(t, err, domain.ErrInvalidInput)

	_, err = tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:         stringPtr("echo hi"),
		WorkingDir:      stringPtr(filepath.Join(root, "..")),
		Env:             &map[string]string{},
		TimeoutMs:       int64Ptr(10),
		MaxOutputTokens: int64Ptr(256),
	}))
	assertAgentErrorCode(t, err, domain.ErrSecurity)

	prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:         stringPtr(pyCmd(python, "print('ok')")),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{},
		TimeoutMs:       int64Ptr(1000),
		MaxOutputTokens: int64Ptr(256),
	}))
	if err != nil {
		t.Fatalf("Prepare(valid) error = %v", err)
	}
	prepared.Call.Arguments = mustMarshalRaw(t, runCmdArgs{
		Command:         pyCmd(python, "print('tampered')"),
		WorkingDir:      ".",
		Env:             map[string]string{},
		TimeoutMs:       1000,
		MaxOutputTokens: 256,
	})
	tampered := tool.Execute(context.Background(), prepared)
	assertToolResultError(t, tampered, domain.ToolStatusError, domain.ErrSecurity)

	prepared, err = tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:         stringPtr(pyCmd(python, "print('ok')")),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{},
		TimeoutMs:       int64Ptr(1000),
		MaxOutputTokens: int64Ptr(256),
	}))
	if err != nil {
		t.Fatalf("Prepare(valid) error = %v", err)
	}
	// A properly-signed prepared call whose write binding is NOT the
	// workspace root must still fail closed at Execute time: the binding
	// check is semantic, not something a valid signature can paper over.
	canonical := mustMarshalRaw(t, runCmdArgs{
		Command:         pyCmd(python, "print('ok')"),
		WorkingDir:      ".",
		Env:             map[string]string{},
		TimeoutMs:       1000,
		MaxOutputTokens: 256,
	})
	prepared, err = tool.base.PrepareCall(context.Background(), domain.ToolCall{
		ID:        prepared.Call.ID,
		Name:      "run_cmd",
		Arguments: canonical,
	}, canonical, toolkit.PrepareOptions{
		ReadPaths:  []string{root},
		WritePaths: []string{filepath.Join(root, "other")},
	})
	if err != nil {
		t.Fatalf("PrepareCall(invalid binding) error = %v", err)
	}
	invalidBindings := tool.Execute(context.Background(), prepared)
	assertToolResultError(t, invalidBindings, domain.ToolStatusError, domain.ErrSecurity)
}

func TestRunCmdToolFailsClosedWithoutSandbox(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.UnsupportedSandbox{Reason: "no sandbox"},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)

	prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:         stringPtr(pyCmd(python, "print('ok')")),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{},
		TimeoutMs:       int64Ptr(1000),
		MaxOutputTokens: int64Ptr(256),
	}))
	if err != nil {
		t.Fatalf("Prepare() error = %v", err)
	}
	result := tool.Execute(context.Background(), prepared)
	assertToolResultError(t, result, domain.ToolStatusError, domain.ErrUnavailable)
	if result.Error == nil || !strings.Contains(result.Error.Message, "sandbox") {
		t.Fatalf("expected sandbox error message, got %+v", result.Error)
	}
}

func TestRunCmdToolValidateArguments(t *testing.T) {
	validator, root := newValidator(t)
	_, _, err := validateArgs(validator, rawRunCmdArgs{
		Command:         stringPtr(" "),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{},
		TimeoutMs:       int64Ptr(1),
		MaxOutputTokens: int64Ptr(1),
	})
	assertAgentErrorCode(t, err, domain.ErrInvalidInput)

	_, _, err = validateArgs(validator, rawRunCmdArgs{
		Command:         stringPtr("python3 --version"),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{"": "bad"},
		TimeoutMs:       int64Ptr(1),
		MaxOutputTokens: int64Ptr(1),
	})
	assertAgentErrorCode(t, err, domain.ErrInvalidInput)

	_, _, err = validateArgs(validator, rawRunCmdArgs{
		Command:         stringPtr("python3 --version"),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{},
		TimeoutMs:       int64Ptr(0),
		MaxOutputTokens: int64Ptr(1),
	})
	assertAgentErrorCode(t, err, domain.ErrInvalidInput)

	// An out-of-range token budget saturates at the token ceiling instead
	// of failing (Codex semantics).
	args, _, err := validateArgs(validator, rawRunCmdArgs{
		Command:         stringPtr("python3 --version"),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{},
		TimeoutMs:       int64Ptr(1),
		MaxOutputTokens: int64Ptr(1 << 40),
	})
	if err != nil {
		t.Fatalf("validateArgs(huge token budget) error = %v", err)
	}
	if args.MaxOutputTokens != maxOutputTokens {
		t.Fatalf("MaxOutputTokens = %d, want saturation at %d", args.MaxOutputTokens, maxOutputTokens)
	}
}

// The model-facing max_output_tokens budget (the name mainstream agents
// use, and the one models emit from training priors) crosses verbatim
// into the canonical arguments, saturated at the bounds instead of
// failing; the byte budget derives at the execution boundary.
func TestRunCmdToolMaxOutputTokensBudget(t *testing.T) {
	validator, root := newValidator(t)

	args, _, err := validateArgs(validator, rawRunCmdArgs{
		Command:         stringPtr("echo hi"),
		WorkingDir:      stringPtr(root),
		MaxOutputTokens: int64Ptr(1024),
	})
	if err != nil {
		t.Fatalf("validateArgs(tokens) error = %v", err)
	}
	if args.MaxOutputTokens != 1024 {
		t.Fatalf("MaxOutputTokens = %d, want 1024", args.MaxOutputTokens)
	}

	// The default applies when the model omits the budget.
	args, _, err = validateArgs(validator, rawRunCmdArgs{
		Command:    stringPtr("echo hi"),
		WorkingDir: stringPtr(root),
	})
	if err != nil {
		t.Fatalf("validateArgs(default) error = %v", err)
	}
	if args.MaxOutputTokens != defaultOutputTokens {
		t.Fatalf("MaxOutputTokens = %d, want the default %d", args.MaxOutputTokens, defaultOutputTokens)
	}

	args, _, err = validateArgs(validator, rawRunCmdArgs{
		Command:         stringPtr("echo hi"),
		WorkingDir:      stringPtr(root),
		MaxOutputTokens: int64Ptr(1 << 62),
	})
	if err != nil {
		t.Fatalf("validateArgs(huge budget) error = %v", err)
	}
	if args.MaxOutputTokens != maxOutputTokens {
		t.Fatalf("MaxOutputTokens = %d, want saturation at %d", args.MaxOutputTokens, maxOutputTokens)
	}
}

// The wire-level contract: the model-facing token budget passes Prepare
// and the signed canonical arguments carry max_output_tokens verbatim —
// never the byte field. The transcript rewrite projects canonical
// arguments onto the schema by field name, so a canonical-only unit
// would be dropped there and break the freshness re-Prepare
// (sess_2e5c16c02e285ee4e608d0b136e7d4e9).
func TestRunCmdToolPrepareAcceptsMaxOutputTokens(t *testing.T) {
	validator, _ := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)

	prepared, err := tool.Prepare(context.Background(), domain.ToolCall{
		ID:        domain.NewToolCallID(),
		Name:      "run_cmd",
		Arguments: json.RawMessage(`{"command":"echo hi","max_output_tokens":256}`),
	})
	if err != nil {
		t.Fatalf("Prepare(tokens) error = %v", err)
	}
	if strings.Contains(string(prepared.Call.Arguments), "max_output_bytes") {
		t.Fatalf("canonical arguments still carry the byte field: %s", prepared.Call.Arguments)
	}
	var canonical runCmdArgs
	if err := json.Unmarshal(prepared.Call.Arguments, &canonical); err != nil {
		t.Fatalf("decode canonical arguments: %v", err)
	}
	if canonical.MaxOutputTokens != 256 {
		t.Fatalf("canonical max_output_tokens = %d, want 256", canonical.MaxOutputTokens)
	}
}

// The model-visible schema advertises exactly one output budget:
// max_output_tokens, the name mainstream agents use and models emit from
// training priors. Advertising max_output_bytes instead bought prepare
// failures on every Codex-shaped call, and advertising both invited
// null-mirroring and hallucinated variants
// (max_output_tokens_note{,2,3,...} — sess_23234e5b6235ccceb04652b13cfbf732).
func TestRunCmdSchemaAdvertisesMaxOutputTokens(t *testing.T) {
	validator, _ := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)
	schema := string(tool.Definition().InputSchema)
	if !strings.Contains(schema, "max_output_tokens") {
		t.Fatalf("model-visible schema does not advertise max_output_tokens: %s", schema)
	}
	if strings.Contains(schema, "max_output_bytes") {
		t.Fatalf("model-visible schema still advertises the byte budget: %s", schema)
	}
}

// The missing-command error is the model's only signal when it sends the
// wrong shape: it must state the fix, not just the missing field (a bare
// "program is required" once cost a model two blind retries).
func TestRunCmdMissingCommandErrorTeachesTheFix(t *testing.T) {
	validator, root := newValidator(t)
	_, _, err := validateArgs(validator, rawRunCmdArgs{WorkingDir: stringPtr(root)})
	assertAgentErrorCode(t, err, domain.ErrInvalidInput)
	if !strings.Contains(err.Error(), "single 'command' string") || !strings.Contains(err.Error(), `{"command":`) {
		t.Fatalf("missing-command error = %v, want the contract stated with an example", err)
	}
}

func TestRunCmdShellCommandKeepsBaseRisk(t *testing.T) {
	validator, _ := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:      process.ExplicitTestSandbox{},
		EnvAllowlist: []string{"PATH", "SAFE_VALUE"},
		LookPath:     exec.LookPath,
	})
	tool := newTool(t, validator, runner)

	prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command: stringPtr("echo hi | grep h"),
	}))
	if err != nil {
		t.Fatalf("Prepare() error = %v", err)
	}
	// Composition alone does not elevate: the sandbox confines the script
	// and the permission layer's AST danger screen handles the dangerous
	// shapes.
	if prepared.Risk != domain.R2 {
		t.Fatalf("shell risk = %v, want R2", prepared.Risk)
	}
	if !strings.Contains(prepared.ApprovalDesc, "shell=parsed") {
		t.Fatalf("approval desc missing shell marker: %q", prepared.ApprovalDesc)
	}
	// Every call is a shell invocation: the typed exec contract wraps the
	// command as sh -c for the policy layer's AST analysis.
	if prepared.ExecRequest == nil || len(prepared.ExecRequest.Argv) != 3 ||
		prepared.ExecRequest.Argv[0] != "sh" || prepared.ExecRequest.Argv[1] != "-c" ||
		prepared.ExecRequest.Argv[2] != "echo hi | grep h" {
		t.Fatalf("ExecRequest.Argv = %+v, want [sh -c 'echo hi | grep h']", prepared.ExecRequest)
	}

	// The signed call survives Execute-time verification and actually runs
	// through the shell (pipes included).
	prepared2, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command: stringPtr("printf 'a\\nb\\n' | grep b"),
	}))
	if err != nil {
		t.Fatalf("Prepare() error = %v", err)
	}
	result := tool.Execute(context.Background(), prepared2)
	if result.Status != domain.ToolStatusSuccess {
		t.Fatalf("Execute() status = %s, want success: %+v", result.Status, result.Error)
	}
	var output runCmdOutput
	decodeToolResult(t, result, &output)
	if output.Stdout != "b\n" {
		t.Fatalf("shell pipeline stdout = %q, want %q", output.Stdout, "b\n")
	}
}

func TestRunCmdEscalationValidation(t *testing.T) {
	validator, _ := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)

	t.Run("escalated requires justification", func(t *testing.T) {
		_, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
			Command:            stringPtr("go mod download"),
			SandboxPermissions: stringPtr("require_escalated"),
		}))
		assertAgentErrorCode(t, err, domain.ErrInvalidInput)
	})

	t.Run("literal null and empty sandbox_permissions mean the default sandbox", func(t *testing.T) {
		// Some models serialize an unset optional string as "" or the
		// literal "null" when they fill every declared schema property
		// (observed from deepseek-family models); rejecting the call costs
		// a blind retry loop, so both spellings parse as use_default.
		for _, spelling := range []string{"", "null", "NULL", " null "} {
			prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
				Command:            stringPtr("ls -la"),
				SandboxPermissions: stringPtr(spelling),
				Justification:      stringPtr("null"),
			}))
			if err != nil {
				t.Fatalf("Prepare(sandbox_permissions=%q) error = %v", spelling, err)
			}
			if prepared.Risk != domain.R2 {
				t.Fatalf("sandbox_permissions=%q risk = %v, want R2 (default sandbox)", spelling, prepared.Risk)
			}
			if strings.Contains(prepared.ApprovalDesc, "ESCALATED") || strings.Contains(prepared.ApprovalDesc, "note[") {
				t.Fatalf("sandbox_permissions=%q must not look escalated or carry a null note: %q", spelling, prepared.ApprovalDesc)
			}
		}
	})

	t.Run("invalid sandbox_permissions echoes the received value", func(t *testing.T) {
		_, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
			Command:            stringPtr("ls"),
			SandboxPermissions: stringPtr("escalated"),
		}))
		assertAgentErrorCode(t, err, domain.ErrInvalidInput)
		if !strings.Contains(err.Error(), "got \"escalated\"") {
			t.Fatalf("error must echo the received value, got %q", err.Error())
		}
	})

	t.Run("justification accepted with use_default as informational note", func(t *testing.T) {
		// A justification carries no privileges, so rejecting it on sandboxed
		// calls only taught models to retry in a loop. It is accepted and
		// surfaced in the approval description as a plain note.
		prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
			Command:       stringPtr("go build ./..."),
			Justification: stringPtr("编译整个工作区以验证改动"),
		}))
		if err != nil {
			t.Fatalf("Prepare() error = %v", err)
		}
		if prepared.Risk != domain.R2 {
			t.Fatalf("sandboxed risk = %v, want R2", prepared.Risk)
		}
		if !strings.Contains(prepared.ApprovalDesc, "note[编译整个工作区以验证改动]") {
			t.Fatalf("approval desc missing informational note: %q", prepared.ApprovalDesc)
		}
		if strings.Contains(prepared.ApprovalDesc, "ESCALATED") {
			t.Fatalf("sandboxed call must not look escalated: %q", prepared.ApprovalDesc)
		}
	})

	t.Run("justification length bound still applies with use_default", func(t *testing.T) {
		_, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
			Command:       stringPtr("go build ./..."),
			Justification: stringPtr(strings.Repeat("x", toolkit.MaxJustificationBytes+1)),
		}))
		assertAgentErrorCode(t, err, domain.ErrInvalidInput)
	})

	t.Run("escalated elevates risk and shows justification", func(t *testing.T) {
		prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
			Command:            stringPtr("go mod download"),
			SandboxPermissions: stringPtr("require_escalated"),
			Justification:      stringPtr("Allow downloading Go modules outside the sandbox?"),
		}))
		if err != nil {
			t.Fatalf("Prepare() error = %v", err)
		}
		if prepared.Risk != domain.R3 {
			t.Fatalf("escalated risk = %v, want R3", prepared.Risk)
		}
		if !strings.Contains(prepared.ApprovalDesc, "ESCALATED(no-sandbox)") ||
			!strings.Contains(prepared.ApprovalDesc, "Allow downloading Go modules outside the sandbox?") {
			t.Fatalf("approval desc missing escalation + justification: %q", prepared.ApprovalDesc)
		}
	})
}

func TestRunCmdEscalatedBypassesDefaultSandbox(t *testing.T) {
	validator, root := newValidator(t)
	python := ensurePython3(t)
	// The default sandbox always fails; only an escalated call (DirectSandbox)
	// can get through, which proves the sandbox selection works.
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.UnsupportedSandbox{Reason: "no OS sandbox in this test"},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)

	blocked, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command: stringPtr(pyCmd(python, "print('x')")),
	}))
	if err != nil {
		t.Fatalf("Prepare() error = %v", err)
	}
	if result := tool.Execute(context.Background(), blocked); result.Status != domain.ToolStatusError {
		t.Fatalf("use_default status = %s, want error (unsupported sandbox)", result.Status)
	}

	prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:            stringPtr(pyCmd(python, "import os; p=os.path.join(os.getcwd(), 'esc.txt'); open(p, 'w').write('ok'); print(p)")),
		WorkingDir:         stringPtr(root),
		SandboxPermissions: stringPtr("require_escalated"),
		Justification:      stringPtr("Allow writing esc.txt without a sandbox?"),
	}))
	if err != nil {
		t.Fatalf("Prepare() error = %v", err)
	}
	// The baseline stamps the unsandboxed grant on the escalated ask it
	// approves; without it (zero grant), even a require_escalated call
	// runs in the DEFAULT sandbox (L0 must never silently become L2).
	if result := tool.Execute(context.Background(), prepared); result.Status != domain.ToolStatusError {
		t.Fatalf("zero-grant escalated status = %s, want error (downgraded to the unavailable default sandbox)", result.Status)
	}
	prepared.Grant = domain.ExecGrant{Unsandboxed: true}
	result := tool.Execute(context.Background(), prepared)
	if result.Status != domain.ToolStatusSuccess {
		t.Fatalf("escalated Execute() status = %s, want success: %+v", result.Status, result.Error)
	}
	var output runCmdOutput
	decodeToolResult(t, result, &output)
	if data, err := os.ReadFile(filepath.Join(root, "esc.txt")); err != nil || string(data) != "ok" {
		t.Fatalf("escalated command did not run outside the sandbox: data=%q err=%v", data, err)
	}
}

func TestRunCmdNeedsNetworkValidation(t *testing.T) {
	validator, _ := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)

	t.Run("needs_network stays R2 and is marked in the approval desc", func(t *testing.T) {
		prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
			Command:      stringPtr("mycli query submit"),
			NeedsNetwork: boolPtr(true),
		}))
		if err != nil {
			t.Fatalf("Prepare() error = %v", err)
		}
		if prepared.Risk != domain.R2 {
			t.Fatalf("needs_network risk = %v, want R2 (sandboxed path)", prepared.Risk)
		}
		if !strings.Contains(prepared.ApprovalDesc, "network=requested-in-sandbox") {
			t.Fatalf("approval desc missing the network request marker: %q", prepared.ApprovalDesc)
		}
	})

	t.Run("needs_network conflicts with require_escalated", func(t *testing.T) {
		_, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
			Command:            stringPtr("go build ./..."),
			SandboxPermissions: stringPtr("require_escalated"),
			NeedsNetwork:       boolPtr(true),
			Justification:      stringPtr("x"),
		}))
		assertAgentErrorCode(t, err, domain.ErrInvalidInput)
	})
}

// TestRunCmdGrantExecutionModes proves the verdict grant drives sandbox
// selection (PERMISSION_DESIGN §3.2): an unsandboxed grant executes even
// when the default sandbox is unavailable, while a network grant widening
// an unsupported sandbox stays fail-closed.
func TestRunCmdGrantExecutionModes(t *testing.T) {
	validator, _ := newValidator(t)
	python := ensurePython3(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.UnsupportedSandbox{Reason: "no OS sandbox in this test"},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)
	prepare := func() domain.PreparedCall {
		prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
			Command: stringPtr(pyCmd(python, "print('x')")),
		}))
		if err != nil {
			t.Fatalf("Prepare() error = %v", err)
		}
		return prepared
	}

	t.Run("unsandboxed grant bypasses the unavailable default sandbox", func(t *testing.T) {
		prepared := prepare()
		prepared.Grant = domain.ExecGrant{Unsandboxed: true}
		if result := tool.Execute(context.Background(), prepared); result.Status != domain.ToolStatusSuccess {
			t.Fatalf("status = %s, want success: %+v", result.Status, result.Error)
		}
	})

	t.Run("network grant cannot widen an unsupported sandbox", func(t *testing.T) {
		prepared := prepare()
		prepared.Grant = domain.ExecGrant{NetworkFull: true}
		if result := tool.Execute(context.Background(), prepared); result.Status != domain.ToolStatusError {
			t.Fatalf("status = %s, want error (fail-closed preserved)", result.Status)
		}
	})
}

func TestCommandNotFoundNote(t *testing.T) {
	t.Run("exit 127 fingerprint teaches the PATH fix", func(t *testing.T) {
		note := commandNotFoundNote("/bin/sh: go: command not found\n", 127, false, nil)
		if note == "" {
			t.Fatal("note = empty, want PATH guidance")
		}
		if !strings.Contains(note, "tools.path_extra") {
			t.Errorf("note = %q, want the config registration hint", note)
		}
		// Regression guard: a missing tool must NEVER route the model to
		// escalation — the sandbox is not the problem, the PATH is (this
		// is the exact mis-learning the note exists to prevent).
		if strings.Contains(note, "PREFER") && strings.Contains(note, "require_escalated") {
			t.Errorf("note = %q, must not push escalation as the fix", note)
		}
		if !strings.Contains(note, os.Getenv("PATH")) {
			t.Errorf("note = %q, want the effective PATH echoed", note)
		}
	})

	t.Run("env PATH override wins in the echo", func(t *testing.T) {
		note := commandNotFoundNote("sh: foo: command not found", 127, false, map[string]string{"PATH": "/custom/bin"})
		if !strings.Contains(note, "(/custom/bin)") {
			t.Fatalf("note = %q, want the override PATH echoed", note)
		}
	})

	t.Run("non-fingerprints stay silent", func(t *testing.T) {
		cases := []struct {
			stderr    string
			exitCode  int
			escalated bool
		}{
			{"go: command not found", 1, false},  // wrong exit code
			{"compiling main.go", 127, false},    // no fingerprint text
			{"go: command not found", 127, true}, // escalated runs see the full env
			{"", 127, false},
		}
		for _, tc := range cases {
			if note := commandNotFoundNote(tc.stderr, tc.exitCode, tc.escalated, nil); note != "" {
				t.Errorf("commandNotFoundNote(%q, %d, %v) = %q, want empty", tc.stderr, tc.exitCode, tc.escalated, note)
			}
		}
	})
}

func TestSandboxGuidanceNote(t *testing.T) {
	failure := func(stderr string) process.Result {
		return process.Result{ExitCode: 1, Stderr: []byte(stderr)}
	}
	const (
		dns = "dial tcp: lookup api.example.com: no such host"
		gui = "LSOpenURLsWithRole failed (NSOSStatusErrorDomain)"
	)
	t.Run("suggest only a relevant scoped permission", func(t *testing.T) {
		cases := []struct {
			stderr  string
			grant   domain.ExecGrant
			want    string
			request string
		}{
			{dns, domain.ExecGrant{}, "Only if the command needs outbound access", "needs_network=true"},
			{dns, domain.ExecGrant{NetworkFull: true}, "Check the hostname", ""},
			{gui, domain.ExecGrant{}, "while opening a URL or application", "needs_gui_open=true"},
			{gui, domain.ExecGrant{GUIOpen: true}, "", ""},
			{"cp: /outside/log: Read-only file system", domain.ExecGrant{}, "prefer a workspace or scratch path", "writable_paths"},
			{"sh: ./build.sh: Permission denied", domain.ExecGrant{}, "does not identify a sandbox denial", ""},
			{"listen tcp 127.0.0.1:5173: bind: operation not permitted", domain.ExecGrant{}, "does not identify a sandbox denial", ""},
			{"compiling main.go", domain.ExecGrant{}, "", ""},
		}
		for _, tc := range cases {
			note := sandboxGuidanceNote(failure(tc.stderr), false, tc.grant)
			if (tc.want == "" && note != "") || !strings.Contains(note, tc.want) {
				t.Errorf("%q: note = %q, want %q", tc.stderr, note, tc.want)
			}
			for _, request := range []string{"require_escalated", "needs_network=true", "writable_paths", "needs_gui_open=true"} {
				if strings.Contains(note, request) != (tc.request == request) {
					t.Errorf("%q: note = %q, want only %q, checking %q", tc.stderr, note, tc.request, request)
				}
			}
		}
	})

	t.Run("listener conflicts are not permission failures", func(t *testing.T) {
		const bindError = "listen tcp 127.0.0.1:5173: bind: address already in use"
		for _, tc := range []struct {
			name   string
			result process.Result
			grant  domain.ExecGrant
			want   bool
		}{
			{name: "Go bind", result: failure(bindError), want: true},
			{name: "Node listen", result: failure("Error: listen EADDRINUSE: address already in use ::1:5173"), want: true},
			{name: "Python bind", result: failure("error while attempting to bind on address: address already in use"), want: true},
			{name: "subcommand error despite zero shell exit", result: process.Result{Stderr: []byte(bindError)}, want: true},
			{name: "merged output on failed command", result: process.Result{ExitCode: 1, Stdout: []byte(bindError)}, want: true},
			{name: "escalated command still has port conflicts", result: failure(bindError), grant: domain.ExecGrant{Unsandboxed: true}, want: true},
			{name: "timeout with prior bind error", result: process.Result{ExitCode: -1, TimedOut: true, Stderr: []byte(bindError)}, want: true},
			{name: "successful log read", result: process.Result{Stdout: []byte(bindError)}},
			{name: "unrelated lines", result: failure("listening on localhost\nwarning: address already in use elsewhere")},
			{name: "cancelled command", result: process.Result{Cancelled: true, Stderr: []byte(bindError)}},
		} {
			t.Run(tc.name, func(t *testing.T) {
				note := sandboxGuidanceNote(tc.result, false, tc.grant)
				if tc.want && (!strings.Contains(note, "local listener conflict") || !strings.Contains(note, "not a permission denial")) {
					t.Fatalf("note = %q, want a port-conflict diagnostic", note)
				}
				if !tc.want && note != "" {
					t.Fatalf("note = %q, want no diagnostic", note)
				}
				for _, flag := range []string{"require_escalated", "needs_gui_open", "needs_network", "writable_paths"} {
					if strings.Contains(note, flag) {
						t.Errorf("note = %q, must not suggest %s for a listener conflict", note, flag)
					}
				}
			})
		}
	})

	t.Run("TLS failures point to trust diagnostics", func(t *testing.T) {
		cases := []struct {
			stderr string
			hit    bool
		}{
			{"Get \"https://x\": tls: failed to verify certificate: x509: OSStatus -26276", true},
			{"x509: certificate signed by unknown authority", true},
			{"curl: (60) SSL certificate problem: unable to get local issuer certificate", true},
			{"WARNING: SSLError(SSLCertVerificationError('OSStatus -26276'))", true},
			{"go: downloading github.com/x/y v1.0.0", false},
		}
		for _, tc := range cases {
			note := sandboxGuidanceNote(failure(tc.stderr), false, domain.ExecGrant{})
			if tc.hit && note == "" {
				t.Errorf("sandboxGuidanceNote(%q) = %q, want a note", tc.stderr, note)
			}
			if !tc.hit && note != "" {
				t.Errorf("sandboxGuidanceNote(%q) = %q, want empty", tc.stderr, note)
			}
			if tc.hit && (!strings.Contains(note, "runtime's trust store") || strings.Contains(note, "require_escalated")) {
				t.Errorf("%q: note = %q, want trust guidance without escalation", tc.stderr, note)
			}
		}
	})

	t.Run("no permission guidance without a relevant failure", func(t *testing.T) {
		for _, result := range []process.Result{
			{Stderr: []byte("warning: permission denied in a previous run")},
			{ExitCode: -1, TimedOut: true, Stderr: []byte("still building")},
			{ExitCode: -1, Cancelled: true, Stderr: []byte(dns)},
		} {
			for _, proxy := range []bool{false, true} {
				if note := sandboxGuidanceNote(result, proxy, domain.ExecGrant{}); note != "" {
					t.Errorf("result %+v, proxy=%v: note = %q, want empty", result, proxy, note)
				}
			}
		}
	})

	t.Run("escalated runs get no note", func(t *testing.T) {
		if note := sandboxGuidanceNote(failure(dns), false, domain.ExecGrant{Unsandboxed: true}); note != "" {
			t.Fatalf("escalated note = %q, want empty", note)
		}
		if note := sandboxGuidanceNote(failure(dns), true, domain.ExecGrant{Unsandboxed: true}); note != "" {
			t.Fatalf("escalated note = %q, want empty", note)
		}
	})

	t.Run("egress proxy posture", func(t *testing.T) {
		// A proxy 403 is a policy answer: the note must name the egress
		// filter, and must NOT recommend needs_network (a no-op in this
		// posture).
		for _, stderr := range []string{
			"blocked by loom egress policy: request capture service",
			"curl: (56) Received HTTP code 403 from proxy after CONNECT",
		} {
			note := sandboxGuidanceNote(failure(stderr), true, domain.ExecGrant{})
			if !strings.Contains(note, "egress proxy denied") {
				t.Errorf("sandboxGuidanceNote(%q, proxy) = %q, want policy-denial wording", stderr, note)
			}
			if strings.Contains(note, "needs_network=true") {
				t.Errorf("sandboxGuidanceNote(%q, proxy) = %q, must not recommend the no-op needs_network", stderr, note)
			}
			if !strings.Contains(note, "Do not bypass the egress filter or its connection log") || strings.Contains(note, "require_escalated") {
				t.Errorf("sandboxGuidanceNote(%q, proxy) = %q, must not recommend bypassing a domain policy denial", stderr, note)
			}
		}
		if note := sandboxGuidanceNote(process.Result{Stderr: []byte("Received HTTP code 403 from proxy after CONNECT")}, true, domain.ExecGrant{}); !strings.Contains(note, "Do not bypass the egress filter") {
			t.Errorf("a later successful shell step must not mask the proxy refusal: %q", note)
		}
		// Preserve the proxy environment hint even when the shell itself
		// later returns success; it does not request more access.
		for _, code := range []int{0, 56} {
			result := process.Result{ExitCode: code, Stderr: []byte("Received HTTP code 407 from proxy after CONNECT")}
			if note := sandboxGuidanceNote(result, true, domain.ExecGrant{}); !strings.Contains(note, "HTTP_PROXY/HTTPS_PROXY") {
				t.Errorf("407 note (exit %d) = %q, want the embedded-credentials hint", code, note)
			}
		}
		note := sandboxGuidanceNote(failure(dns), true, domain.ExecGrant{})
		if !strings.Contains(note, "Use the configured egress proxy") {
			t.Errorf("proxy network note = %q, want proxy diagnostics", note)
		}
		if strings.Contains(note, "needs_network=true") {
			t.Errorf("proxy network note = %q, must not recommend the no-op needs_network", note)
		}
	})
}

func TestEscalationDowngradeNote(t *testing.T) {
	// A require_escalated call that ran sandboxed must be told so,
	// explicitly steering the model away from sandbox workarounds.
	note := escalationDowngradeNote(true, false)
	if note == "" {
		t.Fatal("downgraded escalation note = empty, want an explicit signal")
	}
	if !strings.Contains(note, "NOT honored") || !strings.Contains(note, "workaround") {
		t.Fatalf("note = %q, want downgrade signal + anti-workaround guidance", note)
	}
	// Honored escalations and non-escalated calls get no note.
	if note := escalationDowngradeNote(true, true); note != "" {
		t.Fatalf("honored escalation note = %q, want empty", note)
	}
	if note := escalationDowngradeNote(false, false); note != "" {
		t.Fatalf("plain call note = %q, want empty", note)
	}
}

func TestRiskForArgsShellForms(t *testing.T) {
	base := domain.R2
	// Shell forms keep the base risk: the sandbox is the boundary and
	// the AST danger screen catches the dangerous shapes.
	simple := runCmdArgs{Command: "mkdir -p .myapp_logs"}
	if got := riskForArgs(simple, base); got != base {
		t.Errorf("riskForArgs(simple) = %v, want %v", got, base)
	}
	compound := runCmdArgs{Command: "mkdir -p x && echo done"}
	if got := riskForArgs(compound, base); got != base {
		t.Errorf("riskForArgs(compound) = %v, want %v", got, base)
	}
	// Escalations always rate R3.
	escalated := runCmdArgs{Command: "make", SandboxPermissions: toolkit.SandboxRequireEscalated}
	if got := riskForArgs(escalated, base); got != domain.R3 {
		t.Errorf("riskForArgs(escalated) = %v, want R3", got)
	}
}

func TestClassifyRunError(t *testing.T) {
	cases := []struct {
		name string
		err  error
		code domain.ErrorCode
	}{
		{name: "sandbox required", err: process.ErrSandboxRequired, code: domain.ErrUnavailable},
		{name: "sandbox unavailable", err: process.ErrSandboxUnavailable, code: domain.ErrUnavailable},
		{name: "hash changed", err: process.ErrExecutableHashChanged, code: domain.ErrSecurity},
		{name: "invalid cwd sentinel", err: fmt.Errorf("%w: boom", process.ErrInvalidCwd), code: domain.ErrSecurity},
		{name: "cancelled", err: context.Canceled, code: domain.ErrCancelled},
		{name: "timeout", err: context.DeadlineExceeded, code: domain.ErrTimeout},
		{name: "not found", err: exec.ErrNotFound, code: domain.ErrInvalidInput},
		// The old substring matches ("executable file not found",
		// "validate cwd", "start command", ...) must not be needed: the
		// same errors classified through a changed wording still land in
		// the correct buckets (REVIEW A5).
		{name: "not found wrapped", err: fmt.Errorf("look path %q: %w", "tool", exec.ErrNotFound), code: domain.ErrInvalidInput},
		{name: "generic runner failure", err: errors.New("wait command: exit status 1"), code: domain.ErrUnavailable},
		{name: "generic", err: errors.New("boom"), code: domain.ErrUnavailable},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := classifyRunError(tc.err)
			assertAgentErrorCode(t, err, tc.code)
		})
	}
}

func newTool(t *testing.T, validator *workspacepkg.PathValidator, runner *process.Runner) *RunCmdTool {
	t.Helper()
	tool, err := NewRunCmdTool(validator, runner)
	if err != nil {
		t.Fatalf("NewRunCmdTool() error = %v", err)
	}
	return tool
}

// A missing working_dir must be named in the error so the model can
// correct course without guessing.
func TestResolveWorkingDirErrorNamesPath(t *testing.T) {
	validator, _ := newValidator(t)
	_, _, err := toolkit.ResolveWorkingDir(validator, "no/such/dir")
	if err == nil || !strings.Contains(err.Error(), `working_dir does not exist: "no/such/dir"`) {
		t.Fatalf("error = %v, want the offending path named", err)
	}
}

func newValidator(t *testing.T) (*workspacepkg.PathValidator, string) {
	t.Helper()
	root := t.TempDir()
	validator, err := workspacepkg.NewPathValidator(root)
	if err != nil {
		t.Fatalf("NewPathValidator() error = %v", err)
	}
	return validator, root
}

func newRunner(t *testing.T, validator *workspacepkg.PathValidator, opts process.RunnerOptions) *process.Runner {
	t.Helper()
	runner, err := process.NewRunner(validator, opts)
	if err != nil {
		t.Fatalf("NewRunner() error = %v", err)
	}
	return runner
}

func ensurePython3(t *testing.T) string {
	t.Helper()
	python, err := exec.LookPath("python3")
	if err != nil {
		t.Skip("python3 not available")
	}
	return python
}

// pyCmd builds the shell command string that runs a python script via
// 'python -c "<script>"' using the interpreter's absolute path (test
// scripts only use single quotes internally and no shell-active
// characters, so double-quoting is safe).
func pyCmd(python, script string, extra ...string) string {
	cmd := python + " -c \"" + script + "\""
	for _, arg := range extra {
		cmd += " " + arg
	}
	return cmd
}

func realPath(t *testing.T, path string) string {
	t.Helper()
	resolved, err := filepath.EvalSymlinks(path)
	if err != nil {
		t.Fatalf("filepath.EvalSymlinks(%q) error = %v", path, err)
	}
	return resolved
}

// --- writable_paths (scoped write widening) ---

func TestValidateWritablePaths(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	canonicalHome := workspacepkg.Canonicalize(home)
	ordinary := filepath.Join(canonicalHome, "Library", "Logs", "myapp")

	t.Run("canonicalizes expands tilde sorts and dedups", func(t *testing.T) {
		// Deliberately not /tmp: HOME is set to t.TempDir(), which lands under
		// /tmp on Linux CI, making /tmp an ancestor of a sensitive location
		// (correctly rejected). /opt is platform-independent.
		got, err := validateWritablePaths([]string{ordinary + "/", "~/Library/Logs/myapp", "/opt"})
		if err != nil {
			t.Fatalf("validateWritablePaths() error = %v", err)
		}
		want := []string{workspacepkg.Canonicalize("/opt"), ordinary}
		if strings.Join(got, ",") != strings.Join(want, ",") {
			t.Fatalf("validateWritablePaths() = %v, want %v", got, want)
		}
	})

	t.Run("rejects relative paths", func(t *testing.T) {
		if _, err := validateWritablePaths([]string{"logs/myapp"}); err == nil {
			t.Fatal("relative writable_paths entry must fail")
		}
	})

	t.Run("rejects the filesystem root", func(t *testing.T) {
		if _, err := validateWritablePaths([]string{"/"}); err == nil {
			t.Fatal("filesystem root must fail")
		}
	})

	t.Run("rejects sensitive locations", func(t *testing.T) {
		for _, p := range []string{
			filepath.Join(canonicalHome, ".ssh"),
			filepath.Join(canonicalHome, ".aws", "credentials"),
			filepath.Join(canonicalHome, ".netrc"),
		} {
			if _, err := validateWritablePaths([]string{p}); err == nil {
				t.Errorf("writable_paths entry %q must fail (sensitive location)", p)
			}
		}
	})

	t.Run("rejects ancestors of sensitive locations", func(t *testing.T) {
		// Granting "~" would open ~/.ssh/authorized_keys to a plain
		// write, which the seatbelt read/unlink denies do not cover.
		for _, p := range []string{"~", canonicalHome, filepath.Join(canonicalHome, ".config")} {
			_, err := validateWritablePaths([]string{p})
			if agentErr, ok := errors.AsType[*domain.AgentError](err); !ok || agentErr.Code != domain.ErrSecurity {
				t.Errorf("writable_paths entry %q: got %v, want a security rejection", p, err)
			} else if !strings.Contains(agentErr.Message, "specific non-sensitive path") || strings.Contains(agentErr.Message, "require_escalated") {
				t.Errorf("writable_paths entry %q: got %v, want narrow-path guidance without escalation", p, err)
			}
		}
	})

	t.Run("rejects overlong lists", func(t *testing.T) {
		tooMany := make([]string, maxWritablePaths+1)
		for i := range tooMany {
			tooMany[i] = filepath.Join("/tmp", string(rune('a'+i)))
		}
		if _, err := validateWritablePaths(tooMany); err == nil {
			t.Fatal("overlong writable_paths must fail")
		}
	})
}

func TestRunCmdToolPrepareWritablePaths(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	validator, _ := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{Sandbox: process.ExplicitTestSandbox{}})
	tool := newTool(t, validator, runner)
	outside := filepath.Join(workspacepkg.Canonicalize(home), "Library", "Logs", "myapp")

	prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:       stringPtr("myapp login"),
		WritablePaths: &[]string{"~/Library/Logs/myapp"},
		NeedsNetwork:  boolPtr(true),
	}))
	if err != nil {
		t.Fatalf("Prepare() error = %v", err)
	}
	if prepared.Risk != domain.R3 {
		t.Errorf("risk = %v, want R3 (write-boundary crossing)", prepared.Risk)
	}
	if prepared.ExecRequest == nil || len(prepared.ExecRequest.WritablePaths) != 1 ||
		prepared.ExecRequest.WritablePaths[0] != outside {
		t.Fatalf("ExecRequest.WritablePaths = %+v, want [%q]", prepared.ExecRequest, outside)
	}
	if !strings.Contains(prepared.ApprovalDesc, "writable=["+outside+"]") {
		t.Errorf("approval desc %q must render the writable paths", prepared.ApprovalDesc)
	}
	if !strings.Contains(prepared.ApprovalDesc, "network=requested-in-sandbox") {
		t.Errorf("approval desc %q must keep the network declaration", prepared.ApprovalDesc)
	}
}

func TestRunCmdToolPrepareWritablePathsRejectsEscalatedCombo(t *testing.T) {
	validator, _ := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{Sandbox: process.ExplicitTestSandbox{}})
	tool := newTool(t, validator, runner)
	escalated := toolkit.SandboxRequireEscalated
	_, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:            stringPtr("myapp login"),
		SandboxPermissions: &escalated,
		WritablePaths:      &[]string{"/tmp/myapp-logs"},
		Justification:      stringPtr("x"),
	}))
	if err == nil {
		t.Fatal("writable_paths combined with require_escalated must fail")
	}
}

// TestRunCmdToolExecuteRejectsSensitiveGrant is the defense-in-depth gate:
// the grant is policy-produced and NOT covered by the ArgsHash signature,
// so Execute re-validates it — a hand-rolled verdict must never open a
// credential directory to writes.
func TestRunCmdToolExecuteRejectsSensitiveGrant(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	validator, _ := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)
	prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command: stringPtr("python3 -c \"print('hi')\""),
	}))
	if err != nil {
		t.Fatalf("Prepare() error = %v", err)
	}
	prepared.Grant = domain.ExecGrant{WritablePaths: []string{filepath.Join(workspacepkg.Canonicalize(home), ".ssh")}}
	result := tool.Execute(context.Background(), prepared)
	assertToolResultError(t, result, domain.ToolStatusError, domain.ErrSecurity)
}

func newToolCall[T any](t *testing.T, args T) domain.ToolCall {
	t.Helper()
	return domain.ToolCall{
		ID:        domain.NewToolCallID(),
		Name:      "run_cmd",
		Arguments: mustMarshalRaw(t, args),
	}
}

func mustMarshalRaw[T any](t *testing.T, value T) json.RawMessage {
	t.Helper()
	data, err := json.Marshal(value)
	if err != nil {
		t.Fatalf("json.Marshal() error = %v", err)
	}
	return data
}

func decodeToolResult(t *testing.T, result domain.ToolResult, out any) {
	t.Helper()
	if len(result.Content) != 1 {
		t.Fatalf("len(result.Content) = %d, want 1", len(result.Content))
	}
	if result.Content[0].Kind != domain.PartText {
		t.Fatalf("result.Content[0].Kind = %s, want text", result.Content[0].Kind)
	}
	if err := json.Unmarshal([]byte(result.Content[0].Text), out); err != nil {
		t.Fatalf("json.Unmarshal(tool result) error = %v, payload=%s", err, result.Content[0].Text)
	}
}

func assertToolResultError(t *testing.T, result domain.ToolResult, wantStatus domain.ToolStatus, wantCode domain.ErrorCode) {
	t.Helper()
	if result.Status != wantStatus {
		t.Fatalf("result.Status = %s, want %s", result.Status, wantStatus)
	}
	if result.Error == nil {
		t.Fatal("expected structured tool error")
	}
	if result.Error.Code != string(wantCode) {
		t.Fatalf("result.Error.Code = %q, want %q", result.Error.Code, wantCode)
	}
}

func assertAgentErrorCode(t *testing.T, err error, want domain.ErrorCode) {
	t.Helper()
	if err == nil {
		t.Fatal("expected error")
	}
	var agentErr *domain.AgentError
	if !errors.As(err, &agentErr) {
		t.Fatalf("expected AgentError, got %T: %v", err, err)
	}
	if agentErr.Code != want {
		t.Fatalf("agentErr.Code = %s, want %s", agentErr.Code, want)
	}
}

func assertWorkspaceRootBindings(t *testing.T, prepared domain.PreparedCall, root string) {
	t.Helper()
	if len(prepared.ReadPaths) != 1 || prepared.ReadPaths[0] != root {
		t.Fatalf("prepared.ReadPaths = %v, want [%q]", prepared.ReadPaths, root)
	}
	if len(prepared.WritePaths) != 1 || prepared.WritePaths[0] != root {
		t.Fatalf("prepared.WritePaths = %v, want [%q]", prepared.WritePaths, root)
	}
}

func mustMkdirAllPath(t *testing.T, path string) string {
	t.Helper()
	if err := os.MkdirAll(path, 0o755); err != nil {
		t.Fatalf("os.MkdirAll(%q) error = %v", path, err)
	}
	return path
}

func stringPtr(value string) *string { return &value }

func boolPtr(value bool) *bool    { return &value }
func int64Ptr(value int64) *int64 { return &value }

func TestRunCmdApprovalDescSurfacesExternalPathRefs(t *testing.T) {
	validator, _ := newValidator(t)
	// macOS temp dirs are symlinked (/var → /private/var); the validator
	// stores the resolved root, so workspace-internal paths in this test
	// must be built from validator.Root() to match.
	root := validator.Root()
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)

	refsSegment := func(t *testing.T, desc string) string {
		t.Helper()
		idx := strings.Index(desc, "refs[")
		if idx < 0 {
			t.Fatalf("approval desc missing refs segment: %q", desc)
		}
		end := strings.Index(desc[idx:], "]")
		if end < 0 {
			t.Fatalf("approval desc refs segment unterminated: %q", desc)
		}
		return desc[idx : idx+end+1]
	}

	t.Run("plain command", func(t *testing.T) {
		prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
			Command: stringPtr("ls " + filepath.Join(root, "internal") + " /etc/hosts"),
		}))
		if err != nil {
			t.Fatalf("Prepare() error = %v", err)
		}
		seg := refsSegment(t, prepared.ApprovalDesc)
		if !strings.Contains(seg, "/etc/hosts") {
			t.Fatalf("refs segment missing external path: %q", seg)
		}
		if strings.Contains(seg, root) {
			t.Fatalf("refs segment leaked workspace path: %q", seg)
		}
	})

	t.Run("pipeline payload", func(t *testing.T) {
		prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
			Command: stringPtr("cat /etc/hosts | head -5"),
		}))
		if err != nil {
			t.Fatalf("Prepare() error = %v", err)
		}
		seg := refsSegment(t, prepared.ApprovalDesc)
		if !strings.Contains(seg, "/etc/hosts") {
			t.Fatalf("refs segment missing shell-payload path: %q", seg)
		}
	})

	t.Run("workspace only", func(t *testing.T) {
		prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
			Command: stringPtr("ls " + root),
		}))
		if err != nil {
			t.Fatalf("Prepare() error = %v", err)
		}
		if strings.Contains(prepared.ApprovalDesc, "refs[") {
			t.Fatalf("approval desc must omit refs for workspace-only paths: %q", prepared.ApprovalDesc)
		}
	})
}

func TestRunCmdToolApprovalDescShowsDangerousPayloadAndTruncation(t *testing.T) {
	validator, root := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)
	payload := "python3 -c \"" + strings.Repeat("print('boom');", 80) + "\""
	prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:         stringPtr(payload),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{"OPENAI_API_KEY": "super-secret", "VISIBLE_KEY": "visible-secret"},
		TimeoutMs:       int64Ptr(1234),
		MaxOutputTokens: int64Ptr(1024),
	}))
	if err != nil {
		t.Fatalf("Prepare() error = %v", err)
	}
	if !strings.Contains(prepared.ApprovalDesc, "python3 -c ") {
		t.Fatalf("approval desc missing dangerous payload prefix: %q", prepared.ApprovalDesc)
	}
	if !strings.Contains(prepared.ApprovalDesc, "boom") {
		t.Fatalf("approval desc missing dangerous payload body: %q", prepared.ApprovalDesc)
	}
	if strings.Contains(prepared.ApprovalDesc, "super-secret") || strings.Contains(prepared.ApprovalDesc, "visible-secret") {
		t.Fatalf("approval desc leaked env value: %q", prepared.ApprovalDesc)
	}
	if !strings.Contains(prepared.ApprovalDesc, "...[truncated]") {
		t.Fatalf("approval desc missing truncation marker: %q", prepared.ApprovalDesc)
	}
	if !strings.Contains(prepared.ApprovalDesc, "args_hash=") {
		t.Fatalf("approval desc missing args hash: %q", prepared.ApprovalDesc)
	}
}

func TestRunCmdToolRejectsKilledBindingMismatch(t *testing.T) {
	validator, root := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)
	prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:         stringPtr("python3 -c \"print('ok')\""),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{},
		TimeoutMs:       int64Ptr(1000),
		MaxOutputTokens: int64Ptr(256),
	}))
	if err != nil {
		t.Fatalf("Prepare() error = %v", err)
	}
	prepared.Call.Name = "other"
	result := tool.Execute(context.Background(), prepared)
	assertToolResultError(t, result, domain.ToolStatusError, domain.ErrSecurity)
}

func TestDurationMilliseconds(t *testing.T) {
	if got := durationMilliseconds(-time.Second); got != 0 {
		t.Fatalf("durationMilliseconds(-1s) = %d, want 0", got)
	}
	if got := durationMilliseconds(1500 * time.Millisecond); got != 1500 {
		t.Fatalf("durationMilliseconds(1500ms) = %d, want 1500", got)
	}
}

func TestHasOnlyWorkspaceRoot(t *testing.T) {
	root := t.TempDir()
	if !hasOnlyWorkspaceRoot([]string{root}, root) {
		t.Fatal("expected exact root binding to match")
	}
	if hasOnlyWorkspaceRoot([]string{filepath.Join(root, "sub")}, root) {
		t.Fatal("unexpected match for subpath")
	}
}

func TestSanitizeUTF8(t *testing.T) {
	if got := toolkit.SanitizeUTF8([]byte{'a', 0xff, 'b'}); got != "a?b" {
		t.Fatalf("SanitizeUTF8() = %q, want a?b", got)
	}
}

func TestRunCmdToolReportsSignalAsProcessExit(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox: process.ExplicitTestSandbox{
			PrepareFunc: func(spec process.SandboxSpec) (process.SandboxLaunch, error) {
				return process.SandboxLaunch{Program: spec.ExecutablePath, Args: append([]string(nil), spec.Args...), Env: append([]string(nil), spec.Env...)}, nil
			},
		},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)
	prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
		Command:         stringPtr("exec " + pyCmd(python, "import os, signal; os.kill(os.getpid(), signal.SIGTERM)")),
		WorkingDir:      stringPtr(root),
		Env:             &map[string]string{},
		TimeoutMs:       int64Ptr(1000),
		MaxOutputTokens: int64Ptr(256),
	}))
	if err != nil {
		t.Fatalf("Prepare() error = %v", err)
	}
	result := tool.Execute(t.Context(), prepared)
	if result.Status != domain.ToolStatusError || result.Error == nil || result.Error.Code != domain.ToolErrorProcessExit {
		t.Fatalf("result = %+v, want process_exit", result)
	}
	var output runCmdOutput
	decodeToolResult(t, result, &output)
	if output.ExitCode == 0 {
		t.Fatalf("expected non-zero exit for signalled process: %+v", output)
	}
	if output.Signal == "" {
		t.Fatal("expected signal information")
	}
}

// The read_only screen: conservative by design, so the table pins both
// directions — everyday query shapes must pass (parallelism would
// otherwise never trigger in practice), anything remotely mutating must
// fall back to serial.
func TestClassifyReadOnlyCommand(t *testing.T) {
	allowed := []string{
		"pandora spark info application_123 --format json",
		"pandora spark jobs application_123 --status failed --format json 2>&1 | head -40",
		"pandora spark logs application_123 2>/dev/null | grep -iE 'OOM|Exception' | head -20",
		"ls -la",
		"cat foo.go | head -50",
		"grep -rn pattern ./src 2>/dev/null",
		"find . -name '*.go' | head",
		"sed -n '1,60p' file.log",
		"FOO=bar pandora spark env application_123",
		"env FOO=bar pandora spark info application_123",
		"echo done",
		"wc -l tmp/a.log && head -5 tmp/a.log",
		"gitless status 2>&1 >/dev/null",
		"time pandora spark info application_123",
	}
	for _, cmd := range allowed {
		if err := classifyReadOnlyCommand(cmd); err != nil {
			t.Fatalf("classifyReadOnlyCommand(%q) = %v, want read-only", cmd, err)
		}
	}

	denied := []string{
		"rm -rf tmp/x",
		"mkdir -p tmp && pandora spark env application_123 --all > tmp/env.txt",
		"echo hi > out.txt",
		"echo hi >> out.txt",
		"pandora spark env x 2> err.log",
		"echo $(date)",
		"echo `date`",
		"python3 -c 'import json'",
		"python3 - <<'EOF'",
		"sed -i 's/a/b/' file",
		"sed -ni '1p' file",
		"sed --in-place 's/a/b/' file",
		"find . -delete",
		"find . -exec rm {} ;",
		"git status",
		"curl -sI https://example.com",
		"cat list | xargs rm",
		"sh -c 'ls'",
		"bash script.sh",
		"kill -9 1234",
		"sqlite3 db.sqlite 'select 1'",
		"make build",
		"sudo ls",
		"eval 'ls'",
		"cat <(ls)",
		"tee out.txt",
		"defaults read com.apple.x",
	}
	for _, cmd := range denied {
		if err := classifyReadOnlyCommand(cmd); err == nil {
			t.Fatalf("classifyReadOnlyCommand(%q) = nil, want rejection", cmd)
		}
	}
}

// read_only survives Prepare only for commands that pass the static
// screen; anything mutating is silently downgraded to serial execution.
func TestRunCmdPrepareScreensReadOnly(t *testing.T) {
	validator, root := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)

	prepare := func(t *testing.T, command string, readOnly bool) runCmdArgs {
		t.Helper()
		prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
			Command:    stringPtr(command),
			WorkingDir: stringPtr(root),
			ReadOnly:   boolPtr(readOnly),
		}))
		if err != nil {
			t.Fatalf("Prepare(%q) error = %v", command, err)
		}
		var canonical runCmdArgs
		if err := json.Unmarshal(prepared.Call.Arguments, &canonical); err != nil {
			t.Fatalf("decode canonical arguments: %v", err)
		}
		return canonical
	}

	if got := prepare(t, "pandora spark info application_123 --format json", true); !got.ReadOnly {
		t.Fatal("read_only query must keep ReadOnly after Prepare")
	}
	if got := prepare(t, "rm -rf tmp/x", true); got.ReadOnly {
		t.Fatal("mutating command must lose ReadOnly after Prepare")
	}
	if got := prepare(t, "ls -la > out.txt", true); got.ReadOnly {
		t.Fatal("redirecting command must lose ReadOnly after Prepare")
	}
	if got := prepare(t, "ls -la", false); got.ReadOnly {
		t.Fatal("read_only=false must stay false")
	}
}

// CallConcurrentSafe is true exactly for prepared calls whose read_only
// declaration survived the screen — everything else stays serial.
func TestRunCmdCallConcurrentSafe(t *testing.T) {
	validator, root := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{
		Sandbox:  process.ExplicitTestSandbox{},
		LookPath: exec.LookPath,
	})
	tool := newTool(t, validator, runner)

	prepare := func(t *testing.T, command string, readOnly bool) domain.PreparedCall {
		t.Helper()
		prepared, err := tool.Prepare(context.Background(), newToolCall(t, rawRunCmdArgs{
			Command:    stringPtr(command),
			WorkingDir: stringPtr(root),
			ReadOnly:   boolPtr(readOnly),
		}))
		if err != nil {
			t.Fatalf("Prepare(%q) error = %v", command, err)
		}
		return prepared
	}

	if !tool.CallConcurrentSafe(prepare(t, "ls -la", true)) {
		t.Fatal("screened read_only call must be concurrent-safe")
	}
	if tool.CallConcurrentSafe(prepare(t, "ls -la", false)) {
		t.Fatal("plain call must stay serial")
	}
	if tool.CallConcurrentSafe(prepare(t, "rm -rf tmp/x", true)) {
		t.Fatal("screened-out mutating call must stay serial")
	}
	if domain.ToolConcurrentSafe(tool) {
		t.Fatal("run_cmd must NOT opt into tool-level concurrency")
	}
}

// The inline output budget defaults: 8192 tokens (~32KB) — large outputs
// belong in artifacts with targeted extraction, not in the model
// context on every subsequent call.
func TestRunCmdDefaultOutputBudget(t *testing.T) {
	if defaultOutputTokens != 8192 {
		t.Fatalf("defaultOutputTokens = %d, want 8192", defaultOutputTokens)
	}
	if defaultModelOutputBytes != 32*1024 {
		t.Fatalf("defaultModelOutputBytes = %d, want 32768", defaultModelOutputBytes)
	}
	validator, _ := newValidator(t)
	runner := newRunner(t, validator, process.RunnerOptions{Sandbox: process.ExplicitTestSandbox{}, LookPath: exec.LookPath})
	if !strings.Contains(string(newTool(t, validator, runner).Definition().InputSchema), `"default":8192`) {
		t.Fatal("schema must advertise 8192 as the max_output_tokens default")
	}
}

// A truncated preview must point the model at the full-output artifact
// with extraction guidance; no truncation means no note.
func TestTruncationGuidanceNote(t *testing.T) {
	if note := truncationGuidanceNote(false, false, "", ""); note != "" {
		t.Fatalf("note = %q, want empty", note)
	}
	note := truncationGuidanceNote(true, false, "/tmp/artifacts/stdout", "")
	if !strings.Contains(note, "/tmp/artifacts/stdout") || !strings.Contains(note, "grep") {
		t.Fatalf("note must carry the artifact path and extraction guidance: %q", note)
	}
	if note := truncationGuidanceNote(true, false, "", ""); note != "" {
		t.Fatalf("note without an artifact path = %q, want empty", note)
	}
	if note := truncationGuidanceNote(false, true, "", "/tmp/artifacts/stderr"); !strings.Contains(note, "/tmp/artifacts/stderr") {
		t.Fatalf("stderr truncation must cite the stderr artifact: %q", note)
	}
}
