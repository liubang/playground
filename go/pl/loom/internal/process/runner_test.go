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

package process

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/workspace"
)

func TestRunnerExecutesProgramAndCapturesStreams(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	executable := writePythonScript(t, python, root, "capture.py", []string{
		"import os, sys",
		"print('cwd=' + os.getcwd())",
		"print('args=' + ','.join(sys.argv[1:]))",
		"sys.stderr.write('stderr-line\\n')",
	})
	runner := newRunner(t, validator, RunnerOptions{
		Sandbox:      ExplicitTestSandbox{},
		EnvAllowlist: []string{"PATH", "LANG", "TMPDIR"},
		LookPath:     fixedLookPath(executable),
	})

	result, err := runner.Run(context.Background(), CommandSpec{
		Program: "capture",
		Args:    []string{"alpha", "beta"},
		Cwd:     root,
	})
	if err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	if result.ExitCode != 0 {
		t.Fatalf("ExitCode = %d, want 0", result.ExitCode)
	}
	if result.Isolation != ProcessGroupIsolation.Name() {
		t.Fatalf("Isolation = %q, want %q", result.Isolation, ProcessGroupIsolation.Name())
	}
	if got, want := result.ExecutablePath, executable; got != want {
		t.Fatalf("ExecutablePath = %q, want %q", got, want)
	}
	if got, want := result.ExecutableHash, fileSHA256(t, executable); got != want {
		t.Fatalf("ExecutableHash = %q, want %q", got, want)
	}
	stdout := string(result.Stdout)
	if !strings.Contains(stdout, "cwd="+realPath(t, root)) || !strings.Contains(stdout, "args=alpha,beta") {
		t.Fatalf("stdout = %q, want cwd and args", stdout)
	}
	if got := string(result.Stderr); got != "stderr-line\n" {
		t.Fatalf("stderr = %q, want stderr-line", got)
	}
	if result.Truncated {
		t.Fatal("Truncated = true, want false")
	}
	if result.StdoutBytes != int64(len(result.Stdout)) || result.StderrBytes != int64(len(result.Stderr)) {
		t.Fatalf("stream byte counts = %d/%d, previews=%d/%d", result.StdoutBytes, result.StderrBytes, len(result.Stdout), len(result.Stderr))
	}
}

func TestRunnerTruncatesCombinedOutput(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	executable := writePythonScript(t, python, root, "truncate.py", []string{
		"import sys",
		"sys.stdout.write('A' * 80)",
		"sys.stderr.write('B' * 80)",
	})
	runner := newRunner(t, validator, RunnerOptions{
		Sandbox:  ExplicitTestSandbox{},
		LookPath: fixedLookPath(executable),
	})

	result, err := runner.Run(context.Background(), CommandSpec{
		Program:     "truncate",
		Cwd:         root,
		OutputLimit: 64,
	})
	if err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	if !result.Truncated {
		t.Fatal("Truncated = false, want true")
	}
	if got := len(result.Stdout) + len(result.Stderr); got != 128 {
		t.Fatalf("captured bytes = %d, want 128 (64 per stream)", got)
	}
	if result.StdoutBytes != 80 || result.StderrBytes != 80 || !result.StdoutTruncated || !result.StderrTruncated {
		t.Fatalf("unexpected stream metadata: %+v", result)
	}
	if string(result.Stdout[:24]) != strings.Repeat("A", 24) || string(result.Stdout[len(result.Stdout)-40:]) != strings.Repeat("A", 40) {
		t.Fatalf("stdout is not head/tail preview: %q", result.Stdout)
	}
}

// slowSink delays every write, simulating a downstream consumer slower
// than the child process — exactly the situation where output is still
// sitting in the kernel pipe buffer when the process exits.
type slowSink struct {
	mu    sync.Mutex
	buf   []byte
	delay time.Duration
}

func (s *slowSink) Write(p []byte) (int, error) {
	time.Sleep(s.delay)
	s.mu.Lock()
	s.buf = append(s.buf, p...)
	s.mu.Unlock()
	return len(p), nil
}

func (s *slowSink) Len() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.buf)
}

// Regression (REVIEW H7): the runner used to close the output pipes
// immediately after Wait returned, racing the collector's drain of the
// kernel pipe buffer — tail output was silently discarded with
// Truncated=false. The slow sink makes the race deterministic: at process
// exit up to a full pipe buffer is still undrained, and every byte of it
// must still reach the writer.
func TestRunnerDrainsOutputAfterProcessExit(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	const total = 256 << 10
	executable := writePythonScript(t, python, root, "spew.py", []string{
		"import sys",
		"sys.stdout.write('o' * 256 * 1024)",
	})
	runner := newRunner(t, validator, RunnerOptions{Sandbox: ExplicitTestSandbox{}, LookPath: fixedLookPath(executable)})

	sink := &slowSink{delay: 2 * time.Millisecond}
	result, err := runner.Run(context.Background(), CommandSpec{
		Program: "spew", Cwd: root, OutputLimit: 1 << 20,
		StdoutWriter: sink,
	})
	if err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	if sink.Len() != total {
		t.Fatalf("writer received %d bytes, want %d (tail output lost)", sink.Len(), total)
	}
	if result.StdoutBytes != total {
		t.Fatalf("StdoutBytes = %d, want %d", result.StdoutBytes, total)
	}
	if result.Truncated {
		t.Fatal("a complete drain must not be marked truncated")
	}
}

func TestRunnerStreamsCompleteOutputToWriters(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	executable := writePythonScript(t, python, root, "stream.py", []string{
		"import sys",
		"sys.stdout.write('H' * 200)",
		"sys.stderr.write('E' * 150)",
	})
	runner := newRunner(t, validator, RunnerOptions{Sandbox: ExplicitTestSandbox{}, LookPath: fixedLookPath(executable)})
	var stdout, stderr strings.Builder
	result, err := runner.Run(context.Background(), CommandSpec{
		Program: "stream", Cwd: root, OutputLimit: 32,
		StdoutWriter: &stdout, StderrWriter: &stderr,
	})
	if err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	if stdout.Len() != 200 || stderr.Len() != 150 {
		t.Fatalf("streamed lengths = %d/%d", stdout.Len(), stderr.Len())
	}
	if len(result.Stdout) != 32 || len(result.Stderr) != 32 || result.StdoutBytes != 200 || result.StderrBytes != 150 {
		t.Fatalf("unexpected bounded result: %+v", result)
	}
}

func TestRunnerStripsSecretEnvironmentVariables(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	executable := writePythonScript(t, python, root, "env.py", []string{
		"import json, os",
		"keys = ['SAFE_VALUE', 'OPENAI_API_KEY', 'MY_SECRET_TOKEN', 'AWS_REGION', 'PATH']",
		"print(json.dumps({key: os.environ.get(key, '') for key in keys}, sort_keys=True))",
	})
	t.Setenv("SAFE_VALUE", "from-parent")
	t.Setenv("OPENAI_API_KEY", "blocked-openai")
	t.Setenv("MY_SECRET_TOKEN", "blocked-secret")
	t.Setenv("AWS_REGION", "blocked-aws")
	runner := newRunner(t, validator, RunnerOptions{
		Sandbox:      ExplicitTestSandbox{},
		EnvAllowlist: []string{"PATH", "SAFE_VALUE", "OPENAI_API_KEY", "MY_SECRET_TOKEN", "AWS_REGION"},
		LookPath:     fixedLookPath(executable),
	})

	result, err := runner.Run(context.Background(), CommandSpec{
		Program: "env",
		Cwd:     root,
		Env: map[string]string{
			"SAFE_VALUE":      "override-safe",
			"OPENAI_API_KEY":  "override-openai",
			"MY_SECRET_TOKEN": "override-secret",
			"AWS_REGION":      "override-aws",
		},
	})
	if err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	var values map[string]string
	if err := json.Unmarshal(bytesTrimSpace(result.Stdout), &values); err != nil {
		t.Fatalf("json.Unmarshal(stdout) error = %v, stdout=%q", err, string(result.Stdout))
	}
	if got := values["SAFE_VALUE"]; got != "override-safe" {
		t.Fatalf("SAFE_VALUE = %q, want override-safe", got)
	}
	for _, key := range []string{"OPENAI_API_KEY", "MY_SECRET_TOKEN", "AWS_REGION"} {
		if got := values[key]; got != "" {
			t.Fatalf("%s = %q, want empty", key, got)
		}
	}
	if got := values["PATH"]; strings.TrimSpace(got) == "" {
		t.Fatal("PATH is empty, want minimal allowlisted path")
	}
	// Regression (REVIEW M10): the dropped override keys must be reported,
	// not silently discarded.
	wantDropped := []string{"AWS_REGION", "MY_SECRET_TOKEN", "OPENAI_API_KEY"}
	if !slices.Equal(result.DroppedEnvKeys, wantDropped) {
		t.Fatalf("DroppedEnvKeys = %v, want %v", result.DroppedEnvKeys, wantDropped)
	}
}

func TestRunnerDirectSandboxInheritsFullEnvironment(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	executable := writePythonScript(t, python, root, "env.py", []string{
		"import json, os",
		"keys = ['PARENT_ONLY_VALUE', 'MY_SECRET_TOKEN', 'OVERRIDE_ME', 'PATH']",
		"print(json.dumps({key: os.environ.get(key, '') for key in keys}, sort_keys=True))",
	})
	t.Setenv("PARENT_ONLY_VALUE", "from-parent")
	t.Setenv("MY_SECRET_TOKEN", "parent-secret")
	t.Setenv("OVERRIDE_ME", "from-parent")
	runner := newRunner(t, validator, RunnerOptions{
		Sandbox:  ExplicitTestSandbox{},
		LookPath: fixedLookPath(executable),
	})

	// The default sandbox keeps the minimal allowlisted environment.
	sandboxed, err := runner.Run(context.Background(), CommandSpec{Program: "env", Cwd: root})
	if err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	var sandboxedValues map[string]string
	if err := json.Unmarshal(bytesTrimSpace(sandboxed.Stdout), &sandboxedValues); err != nil {
		t.Fatalf("json.Unmarshal(sandboxed stdout) error = %v, stdout=%q", err, string(sandboxed.Stdout))
	}
	if got := sandboxedValues["PARENT_ONLY_VALUE"]; got != "" {
		t.Fatalf("sandboxed PARENT_ONLY_VALUE = %q, want empty (minimal env)", got)
	}

	// A user-approved DirectSandbox run inherits the full parent environment
	// — including credential-like variables the sandbox strips — with
	// CommandSpec.Env overrides winning on top.
	escalated, err := runner.RunWithSandbox(context.Background(), CommandSpec{
		Program: "env",
		Cwd:     root,
		Env:     map[string]string{"OVERRIDE_ME": "from-override"},
	}, DirectSandbox{})
	if err != nil {
		t.Fatalf("RunWithSandbox() error = %v", err)
	}
	var escalatedValues map[string]string
	if err := json.Unmarshal(bytesTrimSpace(escalated.Stdout), &escalatedValues); err != nil {
		t.Fatalf("json.Unmarshal(escalated stdout) error = %v, stdout=%q", err, string(escalated.Stdout))
	}
	if got := escalatedValues["PARENT_ONLY_VALUE"]; got != "from-parent" {
		t.Fatalf("escalated PARENT_ONLY_VALUE = %q, want from-parent", got)
	}
	if got := escalatedValues["MY_SECRET_TOKEN"]; got != "parent-secret" {
		t.Fatalf("escalated MY_SECRET_TOKEN = %q, want parent-secret (full env inheritance)", got)
	}
	if got := escalatedValues["OVERRIDE_ME"]; got != "from-override" {
		t.Fatalf("escalated OVERRIDE_ME = %q, want from-override", got)
	}
}

func TestRunnerTimeoutKillsProcessGroup(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	pidFile := filepath.Join(root, "grandchild.pid")
	executable := writePythonScript(t, python, root, "timeout.py", []string{
		"import pathlib, subprocess, sys, time",
		"pidfile = pathlib.Path(sys.argv[1])",
		"child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'])",
		"pidfile.write_text(str(child.pid), encoding='utf-8')",
		"print('spawned', flush=True)",
		"time.sleep(30)",
	})
	runner := newRunner(t, validator, RunnerOptions{
		Sandbox:  ExplicitTestSandbox{},
		LookPath: fixedLookPath(executable),
	})

	result, err := runner.Run(context.Background(), CommandSpec{
		Program: "timeout",
		Args:    []string{pidFile},
		Cwd:     root,
		// The window must be long enough for python to start, spawn the
		// grandchild and write its pid file BEFORE the timeout fires —
		// otherwise the process group has no grandchild to kill and the
		// test proves nothing. 300ms was flaky under bazel's sandbox
		// where interpreter startup is slower (REVIEW: known flaky).
		Timeout: 2 * time.Second,
	})
	if err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	if !result.TimedOut || result.Cancelled {
		t.Fatalf("TimedOut/Cancelled = %v/%v, want true/false", result.TimedOut, result.Cancelled)
	}
	pid := readPID(t, pidFile)
	waitForProcessExit(t, pid, 3*time.Second)
}

func TestRunnerCancelKillsProcessGroup(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	executable := writePythonScript(t, python, root, "cancel.py", []string{
		"import time",
		"time.sleep(30)",
	})
	runner := newRunner(t, validator, RunnerOptions{
		Sandbox:  ExplicitTestSandbox{},
		LookPath: fixedLookPath(executable),
	})

	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		time.Sleep(150 * time.Millisecond)
		cancel()
	}()
	result, err := runner.Run(ctx, CommandSpec{
		Program: "cancel",
		Cwd:     root,
	})
	if err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	if result.TimedOut || !result.Cancelled {
		t.Fatalf("TimedOut/Cancelled = %v/%v, want false/true", result.TimedOut, result.Cancelled)
	}
}

func TestRunnerReturnsAfterLeaderExitWithDetachedStdIOChild(t *testing.T) {
	executable, err := os.Executable()
	if err != nil {
		t.Fatalf("os.Executable() error = %v", err)
	}
	validator, root := newValidator(t)
	pidFile := filepath.Join(root, "detached.pid")
	runner := newRunner(t, validator, RunnerOptions{
		Sandbox:      ExplicitTestSandbox{},
		LookPath:     fixedLookPath(executable),
		EnvAllowlist: []string{"PATH", "PIPE_LEAK_HELPER", "PIPE_LEAK_GRANDCHILD"},
	})

	startedAt := time.Now()
	result, err := runner.Run(context.Background(), CommandSpec{
		Program: "runner-helper",
		Args: []string{
			"-test.run=^TestRunnerDetachedStdIOHelper$",
			"--",
			pidFile,
		},
		Cwd:         root,
		Timeout:     5 * time.Second,
		OutputLimit: 16 * 1024,
		Env: map[string]string{
			"PIPE_LEAK_HELPER": "1",
		},
	})
	elapsed := time.Since(startedAt)
	if err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	if elapsed >= 1500*time.Millisecond {
		t.Fatalf("Run() took %s, want detached stdio child not to block", elapsed)
	}
	if result.TimedOut || result.Cancelled {
		t.Fatalf("unexpected timeout/cancel result: %+v", result)
	}
	if result.Truncated {
		t.Fatalf("Truncated = true, want false: stdout=%q stderr=%q", string(result.Stdout), string(result.Stderr))
	}

	pid := readPID(t, pidFile)
	if err := syscall.Kill(pid, 0); err != nil {
		t.Fatalf("detached child pid %d not running: %v", pid, err)
	}
	_ = syscall.Kill(pid, syscall.SIGKILL)
	waitForProcessExit(t, pid, 3*time.Second)
}

func TestRunnerRejectsMissingSandbox(t *testing.T) {
	validator, root := newValidator(t)
	runner := newRunner(t, validator, RunnerOptions{})

	result, err := runner.Run(context.Background(), CommandSpec{
		Program: "ignored",
		Cwd:     root,
	})
	if !errors.Is(err, ErrSandboxRequired) {
		t.Fatalf("Run() error = %v, want ErrSandboxRequired", err)
	}
	if result.Isolation != UnavailableIsolation.Name() {
		t.Fatalf("Isolation = %q, want %q", result.Isolation, UnavailableIsolation.Name())
	}
}

// The runner's cwd follows the read boundary (ValidateRead): read-only
// subprocesses spawned by read tools (rg for search/glob) legitimately run
// with a working directory outside the workspace. Writes stay confined by
// the sandbox profile's WritablePaths, which never include the cwd.
func TestRunnerAllowsCwdOutsideWorkspace(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	executable := writePythonScript(t, python, root, "noop.py", []string{"print('ok')"})
	runner := newRunner(t, validator, RunnerOptions{
		Sandbox:  ExplicitTestSandbox{},
		LookPath: fixedLookPath(executable),
	})
	outside := t.TempDir()

	result, err := runner.Run(context.Background(), CommandSpec{
		Program: "noop",
		Cwd:     outside,
	})
	if err != nil {
		t.Fatalf("Run() error = %v, want cwd outside workspace allowed", err)
	}
	if result.ExitCode != 0 || string(result.Stdout) != "ok\n" {
		t.Fatalf("unexpected result: exit=%d stdout=%q", result.ExitCode, string(result.Stdout))
	}
}

// The read boundary still denies sensitive locations (e.g. .ssh), wherever
// they live — the component check is lexical, so the path need not exist.
func TestRunnerRejectsSensitiveCwd(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	executable := writePythonScript(t, python, root, "noop.py", []string{"print('ok')"})
	runner := newRunner(t, validator, RunnerOptions{
		Sandbox:  ExplicitTestSandbox{},
		LookPath: fixedLookPath(executable),
	})

	_, err := runner.Run(context.Background(), CommandSpec{
		Program: "noop",
		Cwd:     filepath.Join(t.TempDir(), ".ssh"),
	})
	// Assert the sentinel, not the wording: the runner wraps ErrInvalidCwd
	// so callers classify cwd rejections structurally (REVIEW A5).
	if err == nil || !errors.Is(err, ErrInvalidCwd) {
		t.Fatalf("Run() error = %v, want ErrInvalidCwd", err)
	}
}

func TestRunnerAllowsShellProgram(t *testing.T) {
	if _, err := exec.LookPath("sh"); err != nil {
		t.Skip("sh not available")
	}
	validator, root := newValidator(t)
	runner := newRunner(t, validator, RunnerOptions{Sandbox: ExplicitTestSandbox{}})

	result, err := runner.Run(context.Background(), CommandSpec{
		Program: "sh",
		Args:    []string{"-c", "printf hello"},
		Cwd:     root,
	})
	if err != nil {
		t.Fatalf("Run() error = %v, want shell execution allowed", err)
	}
	if string(result.Stdout) != "hello" || result.ExitCode != 0 {
		t.Fatalf("unexpected result: stdout=%q exit=%d", result.Stdout, result.ExitCode)
	}
}

// Seatbelt tests live in runner_seatbelt_test.go (//go:build darwin):
// SeatbeltSandbox and sandboxExecPath only compile on macOS.

func TestIsShellProgram(t *testing.T) {
	for _, name := range []string{"sh", "bash", "/bin/zsh", "fish"} {
		if !IsShellProgram(name) {
			t.Errorf("IsShellProgram(%q) = false, want true", name)
		}
	}
	for _, name := range []string{"rg", "go", "python3", "/usr/bin/grep"} {
		if IsShellProgram(name) {
			t.Errorf("IsShellProgram(%q) = true, want false", name)
		}
	}
}

func TestRunnerRevalidatesExecutableHashBeforeStart(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	executable := writePythonScript(t, python, root, "mutate.py", []string{"print('before')"})
	runner := newRunner(t, validator, RunnerOptions{
		Sandbox: ExplicitTestSandbox{
			PrepareFunc: func(spec SandboxSpec) (SandboxLaunch, error) {
				mutated := scriptContent(python, []string{"print('after')"})
				if err := os.WriteFile(executable, []byte(mutated), 0o755); err != nil {
					return SandboxLaunch{}, err
				}
				return SandboxLaunch{
					Program: spec.ExecutablePath,
					Args:    append([]string(nil), spec.Args...),
					Env:     append([]string(nil), spec.Env...),
				}, nil
			},
		},
		LookPath: fixedLookPath(executable),
	})

	result, err := runner.Run(context.Background(), CommandSpec{
		Program: "mutate",
		Cwd:     root,
	})
	if !errors.Is(err, ErrExecutableHashChanged) {
		t.Fatalf("Run() error = %v, want ErrExecutableHashChanged", err)
	}
	if result.ExecutablePath != executable {
		t.Fatalf("ExecutablePath = %q, want %q", result.ExecutablePath, executable)
	}
}

// TestRunnerKeepsShimSymlinkAsExecutablePath pins the shim contract: the
// looked-up executable path is executed as-is, never symlink-resolved.
// Version-manager shims (mise, asdf, ...) are symlinks to the manager
// binary and dispatch on argv[0]'s basename — resolving the symlink and
// launching the target runs the manager as "mise", whose CLI parser
// rejects the tool's arguments (rg's "--files" died this way). The hash
// must still pin the symlink target's content.
func TestRunnerKeepsShimSymlinkAsExecutablePath(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	target := writePythonScript(t, python, root, "target.py", []string{
		"print('ran-through-shim')",
	})
	shim := filepath.Join(root, "rg")
	if err := os.Symlink(target, shim); err != nil {
		t.Fatalf("os.Symlink(%q, %q) error = %v", target, shim, err)
	}
	runner := newRunner(t, validator, RunnerOptions{
		Sandbox:      ExplicitTestSandbox{},
		EnvAllowlist: []string{"PATH", "LANG", "TMPDIR"},
		LookPath:     fixedLookPath(shim),
	})

	result, err := runner.Run(context.Background(), CommandSpec{
		Program: "rg",
		Cwd:     root,
	})
	if err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	if result.ExitCode != 0 {
		t.Fatalf("ExitCode = %d, want 0 (stderr: %q)", result.ExitCode, string(result.Stderr))
	}
	if got, want := result.ExecutablePath, shim; got != want {
		t.Fatalf("ExecutablePath = %q, want unresolved shim path %q", got, want)
	}
	if got, want := result.ExecutableHash, fileSHA256(t, target); got != want {
		t.Fatalf("ExecutableHash = %q, want target content hash %q", got, want)
	}
	if !strings.Contains(string(result.Stdout), "ran-through-shim") {
		t.Fatalf("stdout = %q, want script output", string(result.Stdout))
	}
}

func TestRunnerDetachedStdIOHelper(t *testing.T) {
	if os.Getenv("PIPE_LEAK_HELPER") != "1" && os.Getenv("PIPE_LEAK_GRANDCHILD") != "1" {
		return
	}
	if os.Getenv("PIPE_LEAK_GRANDCHILD") == "1" {
		if len(os.Args) == 0 {
			os.Exit(2)
		}
		pidFile := os.Args[len(os.Args)-1]
		if err := os.WriteFile(pidFile, []byte(strconv.Itoa(os.Getpid())), 0o644); err != nil {
			os.Exit(3)
		}
		time.Sleep(5 * time.Second)
		os.Exit(0)
	}

	if len(os.Args) == 0 {
		os.Exit(2)
	}
	pidFile := os.Args[len(os.Args)-1]
	cmd := exec.Command(os.Args[0], "-test.run=^TestRunnerDetachedStdIOHelper$", "--", pidFile)
	cmd.Env = append(os.Environ(), "PIPE_LEAK_GRANDCHILD=1")
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		os.Exit(4)
	}
	deadline := time.Now().Add(2 * time.Second)
	for {
		if _, err := os.Stat(pidFile); err == nil {
			os.Exit(0)
		}
		if time.Now().After(deadline) {
			os.Exit(5)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestUnsupportedSandboxFailsClosed(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	executable := writePythonScript(t, python, root, "unsupported.py", []string{"print('ok')"})
	runner := newRunner(t, validator, RunnerOptions{
		Sandbox:  UnsupportedSandbox{Reason: "no sandbox"},
		LookPath: fixedLookPath(executable),
	})

	result, err := runner.Run(context.Background(), CommandSpec{
		Program: "unsupported",
		Cwd:     root,
	})
	if !errors.Is(err, ErrSandboxUnavailable) {
		t.Fatalf("Run() error = %v, want ErrSandboxUnavailable", err)
	}
	if result.Isolation != UnsupportedIsolation.Name() {
		t.Fatalf("Isolation = %q, want %q", result.Isolation, UnsupportedIsolation.Name())
	}
}

func TestRunnerInjectsSessionEnv(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	executable := writePythonScript(t, python, root, "session_env.py", []string{
		"import json, os",
		"keys = ['LOOM_AGENT_NAME', 'LOOM_AGENT_VERSION', 'LOOM_SESSION_ID', 'SAFE_VALUE']",
		"print(json.dumps({key: os.environ.get(key, '') for key in keys}, sort_keys=True))",
	})
	t.Setenv("SAFE_VALUE", "from-parent")
	t.Setenv("LOOM_SESSION_ID", "sess_parent_leak")
	sessionEnv := &AtomicSessionEnv{}
	sessionEnv.Store(map[string]string{
		EnvAgentName:    "loom",
		EnvAgentVersion: "0.2.0-dev",
		EnvSessionID:    "sess_injected",
		"SAFE_VALUE":    "from-session",
	})
	runner := newRunner(t, validator, RunnerOptions{
		Sandbox:      ExplicitTestSandbox{},
		EnvAllowlist: []string{"PATH", "SAFE_VALUE", "LOOM_SESSION_ID"},
		LookPath:     fixedLookPath(executable),
		SessionEnv:   func(context.Context) map[string]string { return sessionEnv.Get() },
	})

	// The model attempts to spoof the attribution variables; the allowlist
	// would pass SAFE_VALUE through from the parent. Injected session values
	// must win in every case.
	result, err := runner.Run(context.Background(), CommandSpec{
		Program: "session-env",
		Cwd:     root,
		Env: map[string]string{
			"SAFE_VALUE":      "override-spoof",
			"LOOM_SESSION_ID": "sess_spoofed",
		},
	})
	if err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	var values map[string]string
	if err := json.Unmarshal(bytesTrimSpace(result.Stdout), &values); err != nil {
		t.Fatalf("json.Unmarshal(stdout) error = %v, stdout=%q", err, string(result.Stdout))
	}
	want := map[string]string{
		"LOOM_AGENT_NAME":    "loom",
		"LOOM_AGENT_VERSION": "0.2.0-dev",
		"LOOM_SESSION_ID":    "sess_injected",
		"SAFE_VALUE":         "from-session",
	}
	for key, wantValue := range want {
		if got := values[key]; got != wantValue {
			t.Fatalf("%s = %q, want %q", key, got, wantValue)
		}
	}

	// The hook is re-evaluated per execution: a session switch mid-process
	// (TUI new/resume) is observed by the next command.
	sessionEnv.Store(map[string]string{EnvSessionID: "sess_switched"})
	result, err = runner.Run(context.Background(), CommandSpec{Program: "session-env", Cwd: root})
	if err != nil {
		t.Fatalf("Run() after switch error = %v", err)
	}
	if err := json.Unmarshal(bytesTrimSpace(result.Stdout), &values); err != nil {
		t.Fatalf("json.Unmarshal(stdout) after switch error = %v", err)
	}
	if got := values["LOOM_SESSION_ID"]; got != "sess_switched" {
		t.Fatalf("LOOM_SESSION_ID after switch = %q, want sess_switched", got)
	}
	if got := values["LOOM_AGENT_NAME"]; got != "" {
		t.Fatalf("LOOM_AGENT_NAME after switch = %q, want empty (cleared)", got)
	}
}

func TestRunnerSessionEnvSkipsMalformedEntries(t *testing.T) {
	python := ensurePython3(t)
	validator, root := newValidator(t)
	executable := writePythonScript(t, python, root, "session_env_bad.py", []string{
		"import json, os",
		"keys = ['LOOM_SESSION_ID', 'LOOM_AGENT_NAME']",
		"print(json.dumps({key: os.environ.get(key, '') for key in keys}, sort_keys=True))",
	})
	runner := newRunner(t, validator, RunnerOptions{
		Sandbox:  ExplicitTestSandbox{},
		LookPath: fixedLookPath(executable),
		SessionEnv: func(context.Context) map[string]string {
			return map[string]string{
				"":           "empty-key",
				"BAD=KEY":    "has-equals",
				"BAD\x00KEY": "has-nul",
				EnvAgentName: "bad\x00value",
				EnvSessionID: "sess_ok",
			}
		},
	})

	result, err := runner.Run(context.Background(), CommandSpec{Program: "session-env-bad", Cwd: root})
	if err != nil {
		t.Fatalf("Run() error = %v", err)
	}
	var values map[string]string
	if err := json.Unmarshal(bytesTrimSpace(result.Stdout), &values); err != nil {
		t.Fatalf("json.Unmarshal(stdout) error = %v, stdout=%q", err, string(result.Stdout))
	}
	if got := values["LOOM_SESSION_ID"]; got != "sess_ok" {
		t.Fatalf("LOOM_SESSION_ID = %q, want sess_ok", got)
	}
	if got := values["LOOM_AGENT_NAME"]; got != "" {
		t.Fatalf("LOOM_AGENT_NAME = %q, want empty (nul value skipped)", got)
	}
}

func TestLoomSessionEnv(t *testing.T) {
	env := LoomSessionEnv("0.2.0-dev", "sess_abc")
	if got := env[EnvAgentName]; got != "loom" {
		t.Fatalf("EnvAgentName = %q, want loom", got)
	}
	if got := env[EnvAgentVersion]; got != "0.2.0-dev" {
		t.Fatalf("EnvAgentVersion = %q, want 0.2.0-dev", got)
	}
	if got := env[EnvSessionID]; got != "sess_abc" {
		t.Fatalf("EnvSessionID = %q, want sess_abc", got)
	}

	if env := LoomSessionEnv("0.2.0-dev", "  "); envHasKey(env, EnvSessionID) {
		t.Fatalf("blank session ID should be omitted, got %v", env)
	}

	env = LoomSessionEnv("", "sess_abc")
	if envHasKey(env, EnvAgentVersion) {
		t.Fatalf("empty version should omit EnvAgentVersion, got %v", env)
	}
}

func TestSessionIDFromContext(t *testing.T) {
	if got := SessionIDFromContext(nil); got != "" {
		t.Fatalf("SessionIDFromContext(nil) = %q, want empty", got)
	}
	if got := SessionIDFromContext(t.Context()); got != "" {
		t.Fatalf("SessionIDFromContext(background) = %q, want empty", got)
	}
	ctx := ContextWithSessionEnv(t.Context(), LoomSessionEnv("0.2.0-dev", " sess_ctx "))
	if got := SessionIDFromContext(ctx); got != "sess_ctx" {
		t.Fatalf("SessionIDFromContext(ctx) = %q, want sess_ctx", got)
	}
}

func TestRunnerSessionID(t *testing.T) {
	r := &Runner{sessionEnv: func(context.Context) map[string]string {
		return map[string]string{EnvSessionID: "sess_process"}
	}}
	if got := r.SessionID(t.Context()); got != "sess_process" {
		t.Fatalf("SessionID(fallback) = %q, want sess_process", got)
	}
	ctx := ContextWithSessionEnv(t.Context(), LoomSessionEnv("0.2.0-dev", "sess_ctx"))
	if got := r.SessionID(ctx); got != "sess_ctx" {
		t.Fatalf("SessionID(ctx) = %q, want sess_ctx (context wins)", got)
	}
	if got := (&Runner{}).SessionID(t.Context()); got != "" {
		t.Fatalf("SessionID(no hook) = %q, want empty", got)
	}
}

func TestAtomicSessionEnv(t *testing.T) {
	holder := &AtomicSessionEnv{}
	if got := holder.Get(); got == nil || len(got) != 0 {
		t.Fatalf("zero-value Get() = %v, want empty non-nil map", got)
	}

	source := map[string]string{EnvSessionID: "sess_1"}
	holder.Store(source)
	source[EnvSessionID] = "sess_mutated"
	if got := holder.Get()[EnvSessionID]; got != "sess_1" {
		t.Fatalf("Get() after caller mutation = %q, want sess_1 (stored map is cloned)", got)
	}

	holder.Store(nil)
	if got := holder.Get(); len(got) != 0 {
		t.Fatalf("Get() after Store(nil) = %v, want empty", got)
	}
}

func envHasKey(env map[string]string, key string) bool {
	_, ok := env[key]
	return ok
}

func newValidator(t *testing.T) (*workspace.PathValidator, string) {
	t.Helper()
	root := t.TempDir()
	validator, err := workspace.NewPathValidator(root)
	if err != nil {
		t.Fatalf("NewPathValidator() error = %v", err)
	}
	return validator, root
}

func newRunner(t *testing.T, validator *workspace.PathValidator, opts RunnerOptions) *Runner {
	t.Helper()
	runner, err := NewRunner(validator, opts)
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

func fixedLookPath(path string) func(string) (string, error) {
	return func(string) (string, error) { return path, nil }
}

func writePythonScript(t *testing.T, python, dir, name string, body []string) string {
	t.Helper()
	path := filepath.Join(dir, name)
	if err := os.WriteFile(path, []byte(scriptContent(python, body)), 0o755); err != nil {
		t.Fatalf("os.WriteFile(%q) error = %v", path, err)
	}
	return path
}

func scriptContent(python string, body []string) string {
	return fmt.Sprintf("#!%s\n%s\n", python, strings.Join(body, "\n"))
}

func realPath(t *testing.T, path string) string {
	t.Helper()
	resolved, err := filepath.EvalSymlinks(path)
	if err != nil {
		t.Fatalf("filepath.EvalSymlinks(%q) error = %v", path, err)
	}
	return resolved
}

func fileSHA256(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("os.ReadFile(%q) error = %v", path, err)
	}
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func bytesTrimSpace(data []byte) []byte {
	return []byte(strings.TrimSpace(string(data)))
}

func readPID(t *testing.T, path string) int {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for {
		data, err := os.ReadFile(path)
		if err == nil {
			pid, convErr := strconv.Atoi(strings.TrimSpace(string(data)))
			if convErr != nil {
				t.Fatalf("Atoi(%q) error = %v", string(data), convErr)
			}
			return pid
		}
		if time.Now().After(deadline) {
			t.Fatalf("os.ReadFile(%q) error = %v", path, err)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func waitForProcessExit(t *testing.T, pid int, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for {
		err := syscall.Kill(pid, 0)
		if errors.Is(err, syscall.ESRCH) {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("process %d still exists after %s", pid, timeout)
		}
		time.Sleep(20 * time.Millisecond)
	}
}
