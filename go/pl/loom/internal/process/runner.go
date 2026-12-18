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
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/workspace"
)

const (
	defaultOutputLimit      int64         = 128 * 1024
	defaultTerminationGrace time.Duration = 100 * time.Millisecond
	defaultDrainWaitLimit   time.Duration = 100 * time.Millisecond
	defaultPATH                           = "/usr/bin:/bin:/usr/sbin:/sbin"
)

// defaultEnvAllowlist is the minimal environment a sandboxed command
// sees. NODE_OPTIONS is included so skill CLIs can inject loader hooks
// (e.g. log-path redirects) into node child processes — inside the
// sandbox this cannot escape isolation, it only affects the command's
// own process tree. The GIT_* entries are the git tool's security
// hardening: git tools run through the runner (REVIEW A6) and must keep
// disarming repo/global configuration injection (GIT_CONFIG_NOSYSTEM,
// GIT_CONFIG_GLOBAL=/dev/null) and interactive credential prompts
// (GIT_TERMINAL_PROMPT=0). Allowing the model to set them in run_cmd is
// harmless: inside the sandbox they only alter git's behavior, never the
// sandbox boundary itself.
var defaultEnvAllowlist = []string{
	"PATH", "LANG", "LC_ALL", "TMPDIR", "HOME", "NODE_OPTIONS",
	"GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_GLOBAL", "GIT_TERMINAL_PROMPT",
}

// allowedEnvPrefixes pass the allowlist by prefix: skill frameworks
// namespace their settings (SKILL_REGION, SKILL_SCENE, ...), and the
// deny-list (KEY/TOKEN/SECRET/...) still filters anything sensitive out
// of that namespace.
var allowedEnvPrefixes = []string{"SKILL_"}

// shellInterpreters identifies POSIX-style shell interpreters. They are
// allowed to execute (the seatbelt sandbox provides the actual isolation),
// and run_cmd elevates their approval risk to R3.
var shellInterpreters = map[string]struct{}{
	"sh":   {},
	"bash": {},
	"dash": {},
	"ksh":  {},
	"zsh":  {},
	"fish": {},
}

// IsShellProgram reports whether program names a shell interpreter (by path
// or bare name). run_cmd uses it to elevate approval risk for shell syntax.
func IsShellProgram(program string) bool {
	base := strings.ToLower(filepath.Base(strings.TrimSpace(program)))
	_, ok := shellInterpreters[base]
	return ok
}

// Runner executes validated commands under sandbox control.
type Runner struct {
	validator        *workspace.PathValidator
	sandbox          Sandbox
	envAllowlist     map[string]struct{}
	outputLimit      int64
	terminationGrace time.Duration
	lookPath         func(string) (string, error)
	now              func() time.Time
	sessionEnv       func(ctx context.Context) map[string]string
}

// NewRunner creates a process runner bound to a workspace validator.
func NewRunner(validator *workspace.PathValidator, opts RunnerOptions) (*Runner, error) {
	if validator == nil {
		return nil, fmt.Errorf("path validator is required")
	}
	outputLimit := opts.OutputLimit
	if outputLimit <= 0 {
		outputLimit = defaultOutputLimit
	}
	terminationGrace := opts.TerminationGrace
	if terminationGrace <= 0 {
		terminationGrace = defaultTerminationGrace
	}
	lookPath := opts.LookPath
	if lookPath == nil {
		lookPath = exec.LookPath
	}
	now := opts.Now
	if now == nil {
		now = time.Now
	}
	return &Runner{
		validator:        validator,
		sandbox:          opts.Sandbox,
		envAllowlist:     makeEnvAllowlist(opts.EnvAllowlist),
		outputLimit:      outputLimit,
		terminationGrace: terminationGrace,
		lookPath:         lookPath,
		now:              now,
		sessionEnv:       opts.SessionEnv,
	}, nil
}

// Run resolves, validates, and executes a command under the configured sandbox.
func (r *Runner) Run(ctx context.Context, spec CommandSpec) (Result, error) {
	return r.RunWithSandbox(ctx, spec, r.sandbox)
}

// RunWithSandbox executes like Run but with an explicit sandbox, letting
// callers escalate individual approved commands out of the default sandbox
// (e.g. run_cmd with sandbox_permissions=require_escalated uses DirectSandbox).
// A nil sandbox falls back to the runner's configured default.
func (r *Runner) RunWithSandbox(ctx context.Context, spec CommandSpec, sandbox Sandbox) (Result, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if sandbox == nil {
		sandbox = r.sandbox
	}
	if sandbox == nil {
		return Result{Isolation: UnavailableIsolation.Name()}, ErrSandboxRequired
	}
	validated, err := r.validateSpec(spec)
	if err != nil {
		return Result{}, err
	}
	env, droppedEnv := r.envForSandbox(spec.Env, sandbox)
	validated.env = r.applySessionEnv(ctx, env)
	launch, cleanup, isolation, err := r.prepareLaunch(validated, sandbox)
	result := Result{
		Isolation:      isolation.Name(),
		ExecutablePath: validated.executablePath,
		ExecutableHash: validated.executableHash,
		DroppedEnvKeys: droppedEnv,
	}
	if err != nil {
		return result, err
	}
	if cleanup != nil {
		defer func() { _ = cleanup() }()
	}
	if err := verifyExecutable(validated.executablePath, validated.executableHash); err != nil {
		return result, err
	}

	execCtx, cancel := withOptionalTimeout(ctx, spec.Timeout)
	defer cancel()
	if execCtx.Err() != nil {
		result.TimedOut = errors.Is(execCtx.Err(), context.DeadlineExceeded)
		result.Cancelled = !result.TimedOut
		return result, nil
	}

	devNull, err := os.Open(os.DevNull)
	if err != nil {
		return result, fmt.Errorf("open %s: %w", os.DevNull, err)
	}
	defer func() { _ = devNull.Close() }()

	cmd := exec.Command(launch.Program, launch.Args...)
	cmd.Dir = validated.cwd
	cmd.Env = append([]string(nil), launch.Env...)
	cmd.Stdin = devNull
	configureUnixProcessGroup(cmd)

	// Create the output pipes ourselves instead of StdoutPipe/StderrPipe:
	// exec.Cmd.Wait closes a StdoutPipe's read end as soon as the process
	// exits, racing the drain of whatever the kernel buffer still holds —
	// that race silently discarded tail output with Truncated=false
	// (REVIEW H7). With our own pipes we control when the read ends close.
	stdoutPipe, stdoutW, err := os.Pipe()
	if err != nil {
		return result, fmt.Errorf("stdout pipe: %w", err)
	}
	stderrPipe, stderrW, err := os.Pipe()
	if err != nil {
		_ = stdoutPipe.Close()
		_ = stdoutW.Close()
		return result, fmt.Errorf("stderr pipe: %w", err)
	}
	cmd.Stdout = stdoutW
	cmd.Stderr = stderrW

	stdoutCollector := newStreamCollector(validated.outputLimit, spec.StdoutWriter)
	stderrCollector := newStreamCollector(validated.outputLimit, spec.StderrWriter)
	var copyWG sync.WaitGroup
	copyWG.Add(2)
	go func() {
		defer copyWG.Done()
		stdoutCollector.collect(stdoutPipe)
	}()
	go func() {
		defer copyWG.Done()
		stderrCollector.collect(stderrPipe)
	}()

	startedAt := r.now()
	if err := cmd.Start(); err != nil {
		_ = stdoutW.Close()
		_ = stderrW.Close()
		closeReadPipe(stdoutPipe)
		closeReadPipe(stderrPipe)
		if !waitForCopyWG(&copyWG, defaultDrainWaitLimit) {
			return result, fmt.Errorf("start command: output readers did not stop")
		}
		return result, fmt.Errorf("start command: %w", err)
	}
	// The parent must drop its own write ends, or the readers never see EOF.
	// (exec already closed its copies of the child descriptors at Start.)
	_ = stdoutW.Close()
	_ = stderrW.Close()

	waitErrCh := make(chan error, 1)
	go func() {
		waitErrCh <- cmd.Wait()
	}()

	waitErr, timedOut, cancelled := r.waitAndReap(execCtx, cmd, waitErrCh)
	// Once the process (group) is dead, every write end is closed, so the
	// readers drain whatever the kernel buffer still holds and finish on
	// EOF. Only a detached descendant holding a write end open can stall
	// the drain — force-close then, and report truncation honestly based
	// on whether undrained bytes remained.
	if !waitForCopyWG(&copyWG, defaultDrainWaitLimit) {
		stdoutLost := pipePendingBytes(stdoutPipe) != 0
		stderrLost := pipePendingBytes(stderrPipe) != 0
		closeReadPipe(stdoutPipe)
		closeReadPipe(stderrPipe)
		if !waitForCopyWG(&copyWG, defaultDrainWaitLimit) {
			return result, fmt.Errorf("wait command: output readers did not stop")
		}
		if stdoutLost {
			stdoutCollector.markTruncated()
		}
		if stderrLost {
			stderrCollector.markTruncated()
		}
	}

	result.Duration = r.now().Sub(startedAt)
	result.Stdout = stdoutCollector.preview()
	result.Stderr = stderrCollector.preview()
	result.StdoutBytes = stdoutCollector.totalBytes()
	result.StderrBytes = stderrCollector.totalBytes()
	result.StdoutTruncated = stdoutCollector.truncated()
	result.StderrTruncated = stderrCollector.truncated()
	result.Truncated = result.StdoutTruncated || result.StderrTruncated
	if captureErr := errors.Join(stdoutCollector.err(), stderrCollector.err()); captureErr != nil {
		return result, fmt.Errorf("capture command output: %w", captureErr)
	}
	result.TimedOut = timedOut
	result.Cancelled = cancelled
	fillExitStatus(&result, cmd.ProcessState)
	if err := interpretWaitError(waitErr); err != nil {
		return result, fmt.Errorf("wait command: %w", err)
	}
	return result, nil
}

type validatedSpec struct {
	executablePath string
	executableHash string
	args           []string
	cwd            string
	env            []string
	outputLimit    int64
}

func (r *Runner) validateSpec(spec CommandSpec) (validatedSpec, error) {
	program := strings.TrimSpace(spec.Program)
	if program == "" {
		return validatedSpec{}, fmt.Errorf("program is required")
	}
	if strings.ContainsRune(program, 0) {
		return validatedSpec{}, fmt.Errorf("program contains null byte")
	}
	for _, arg := range spec.Args {
		if strings.ContainsRune(arg, 0) {
			return validatedSpec{}, fmt.Errorf("argument contains null byte")
		}
	}
	if strings.ContainsRune(spec.Cwd, 0) {
		return validatedSpec{}, fmt.Errorf("cwd contains null byte")
	}
	if spec.Timeout < 0 {
		return validatedSpec{}, fmt.Errorf("timeout must be non-negative")
	}

	executablePath, executableHash, err := r.resolveExecutable(program)
	if err != nil {
		return validatedSpec{}, err
	}
	// The cwd follows the READ boundary, not the write boundary: a working
	// directory grants no write access by itself — writes are enforced by
	// the sandbox profile's WritablePaths (workspace root plus granted
	// paths), which prepareLaunch derives from the validator root, never
	// from the cwd. Read tools legitimately spawn read-only subprocesses
	// (rg) rooted outside the workspace; rejecting those here surfaced as
	// opaque "internal tool error" failures. Sensitive locations stay
	// denied, and callers that need a stricter cwd (run_cmd) validate with
	// the write boundary themselves before reaching the runner.
	cwd, err := r.validator.ValidateRead(spec.Cwd)
	if err != nil {
		return validatedSpec{}, fmt.Errorf("%w: %w", ErrInvalidCwd, err)
	}
	outputLimit := spec.OutputLimit
	if outputLimit <= 0 {
		outputLimit = r.outputLimit
	}
	return validatedSpec{
		executablePath: executablePath,
		executableHash: executableHash,
		args:           append([]string(nil), spec.Args...),
		cwd:            cwd,
		outputLimit:    outputLimit,
	}, nil
}

// envForSandbox builds the child environment for the effective sandbox.
// Sandboxed runs get the minimal allowlisted environment. DirectSandbox runs
// — the user explicitly approved escaping the sandbox — inherit the full
// parent environment like a local terminal would, so CLIs that rely on
// proxy, locale, or credential variables behave exactly as when the user
// runs them; anything less would keep breaking the very commands the
// approval was meant to unblock. Session attribution variables are merged
// afterwards (applySessionEnv) and always win.
func (r *Runner) envForSandbox(overrides map[string]string, sandbox Sandbox) ([]string, []string) {
	if _, ok := sandbox.(DirectSandbox); ok {
		return buildFullEnv(overrides), nil
	}
	return buildMinimalEnv(overrides, r.envAllowlist)
}

func (r *Runner) prepareLaunch(spec validatedSpec, sandbox Sandbox) (SandboxLaunch, func() error, Isolation, error) {
	isolation := UnavailableIsolation
	if sandbox != nil && sandbox.Isolation() != nil {
		isolation = sandbox.Isolation()
	}
	launch, err := sandbox.Prepare(SandboxSpec{
		ExecutablePath: spec.executablePath,
		Args:           append([]string(nil), spec.args...),
		WorkingDir:     spec.cwd,
		WorkspaceRoot:  r.validator.Root(),
		WritablePaths:  []string{r.validator.Root()},
		Env:            append([]string(nil), spec.env...),
	})
	if err != nil {
		return SandboxLaunch{}, nil, isolation, err
	}
	if strings.TrimSpace(launch.Program) == "" {
		return SandboxLaunch{}, nil, isolation, fmt.Errorf("sandbox returned empty program")
	}
	if len(launch.Env) == 0 {
		launch.Env = append([]string(nil), spec.env...)
	}
	return launch, launch.Cleanup, isolation, nil
}

func (r *Runner) waitAndReap(ctx context.Context, cmd *exec.Cmd, waitErrCh <-chan error) (error, bool, bool) {
	select {
	case err := <-waitErrCh:
		return err, false, false
	case <-ctx.Done():
		timedOut := errors.Is(ctx.Err(), context.DeadlineExceeded)
		cancelled := !timedOut
		signalUnixProcessGroup(cmd.Process.Pid, syscall.SIGTERM)
		timer := time.NewTimer(r.terminationGrace)
		defer timer.Stop()
		select {
		case err := <-waitErrCh:
			return err, timedOut, cancelled
		case <-timer.C:
		}
		signalUnixProcessGroup(cmd.Process.Pid, syscall.SIGKILL)
		return <-waitErrCh, timedOut, cancelled
	}
}

// resolveExecutable locates program and hashes its content. The returned
// path is the looked-up path itself, deliberately NOT symlink-resolved:
// version-manager shims (mise, asdf, ...) are symlinks to the manager
// binary and dispatch on argv[0]'s basename — executing the resolved
// target launches the manager as "mise", whose CLI parser then rejects
// the tool's arguments. hashExecutable follows symlinks (os.Stat/os.Open),
// so the hash still pins the real target's content, and verifyExecutable
// re-checks it immediately before start.
func (r *Runner) resolveExecutable(program string) (string, string, error) {
	path, err := r.lookPath(program)
	if err != nil {
		return "", "", fmt.Errorf("look path %q: %w", program, err)
	}
	absolutePath, err := filepath.Abs(path)
	if err != nil {
		return "", "", fmt.Errorf("absolute executable path: %w", err)
	}
	hash, err := hashExecutable(absolutePath)
	if err != nil {
		return "", "", err
	}
	return absolutePath, hash, nil
}

func withOptionalTimeout(ctx context.Context, timeout time.Duration) (context.Context, context.CancelFunc) {
	if timeout <= 0 {
		return context.WithCancel(ctx)
	}
	return context.WithTimeout(ctx, timeout)
}

func hashExecutable(path string) (string, error) {
	info, err := os.Stat(path)
	if err != nil {
		return "", fmt.Errorf("stat executable: %w", err)
	}
	if !info.Mode().IsRegular() {
		return "", fmt.Errorf("executable %q is not a regular file", path)
	}
	if info.Mode().Perm()&0o111 == 0 {
		return "", fmt.Errorf("executable %q is not executable", path)
	}
	file, err := os.Open(path)
	if err != nil {
		return "", fmt.Errorf("open executable: %w", err)
	}
	defer func() { _ = file.Close() }()
	checksum := sha256.New()
	if _, err := io.Copy(checksum, file); err != nil {
		return "", fmt.Errorf("hash executable: %w", err)
	}
	return hex.EncodeToString(checksum.Sum(nil)), nil
}

func verifyExecutable(path, expectedHash string) error {
	actualHash, err := hashExecutable(path)
	if err != nil {
		return err
	}
	if actualHash != expectedHash {
		return fmt.Errorf("%w: %s", ErrExecutableHashChanged, path)
	}
	return nil
}

// buildFullEnv inherits the parent process environment and applies the
// caller's overrides on top. Entries with empty or malformed keys and values
// containing NUL bytes are skipped. Used only for user-approved unsandboxed
// execution (DirectSandbox); sandboxed runs use buildMinimalEnv instead.
func buildFullEnv(overrides map[string]string) []string {
	values := map[string]string{}
	for _, kv := range os.Environ() {
		key, value, ok := strings.Cut(kv, "=")
		if !ok || strings.TrimSpace(key) == "" {
			continue
		}
		values[key] = value
	}
	for key, value := range overrides {
		if strings.TrimSpace(key) == "" || strings.ContainsAny(key, "=\x00") || strings.ContainsRune(value, 0) {
			continue
		}
		values[key] = value
	}
	keys := make([]string, 0, len(values))
	for key := range values {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	result := make([]string, 0, len(keys))
	for _, key := range keys {
		result = append(result, key+"="+values[key])
	}
	return result
}

// buildMinimalEnv returns the allowlisted environment plus the sorted list
// of caller-supplied override keys that were dropped. Reporting the drops
// matters: a silent drop leaves the caller (e.g. the model behind run_cmd)
// retrying against an environment it believes exists.
func buildMinimalEnv(overrides map[string]string, allowlist map[string]struct{}) ([]string, []string) {
	values := map[string]string{}
	for key := range allowlist {
		if isDeniedEnvKey(key) {
			continue
		}
		if value, ok := os.LookupEnv(key); ok {
			values[key] = value
		}
	}
	if value, ok := values["PATH"]; !ok || strings.TrimSpace(value) == "" {
		values["PATH"] = defaultPATH
	}
	if _, ok := allowlist["LANG"]; ok {
		if value := strings.TrimSpace(values["LANG"]); value == "" {
			values["LANG"] = "C.UTF-8"
		}
	}
	if _, ok := allowlist["TMPDIR"]; ok {
		if value := strings.TrimSpace(values["TMPDIR"]); value == "" {
			values["TMPDIR"] = os.TempDir()
		}
	}
	var dropped []string
	for key, value := range overrides {
		if !allowedEnvKey(key, allowlist) {
			dropped = append(dropped, key)
			continue
		}
		values[key] = value
	}
	keys := make([]string, 0, len(values))
	for key := range values {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	sort.Strings(dropped)
	result := make([]string, 0, len(keys))
	for _, key := range keys {
		result = append(result, key+"="+values[key])
	}
	return result, dropped
}

// SessionID returns the Loom session identity associated with ctx: the
// context-attached attribution first, then the configured SessionEnv hook
// (which may fall back to a process-level default). It returns "" when no
// identity is available.
func (r *Runner) SessionID(ctx context.Context) string {
	if id := SessionIDFromContext(ctx); id != "" {
		return id
	}
	if r == nil || r.sessionEnv == nil {
		return ""
	}
	if ctx == nil {
		ctx = context.Background()
	}
	return strings.TrimSpace(r.sessionEnv(ctx)[EnvSessionID])
}

// applySessionEnv merges the loom-authoritative attribution variables from
// the SessionEnv hook into the minimal environment. Session values are
// applied last and always win: they identify the owning agent session to
// child processes for traffic attribution, so neither allowlisted
// passthrough nor model-supplied CommandSpec.Env overrides may shadow them.
// Malformed hook entries are skipped — attribution must never break command
// execution.
func (r *Runner) applySessionEnv(ctx context.Context, env []string) []string {
	if r.sessionEnv == nil {
		return env
	}
	extra := r.sessionEnv(ctx)
	if len(extra) == 0 {
		return env
	}
	values := make(map[string]string, len(env)+len(extra))
	for _, kv := range env {
		key, value, _ := strings.Cut(kv, "=")
		values[key] = value
	}
	for key, value := range extra {
		if !validSessionEnvEntry(key, value) {
			continue
		}
		values[key] = value
	}
	keys := make([]string, 0, len(values))
	for key := range values {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	merged := make([]string, 0, len(keys))
	for _, key := range keys {
		merged = append(merged, key+"="+values[key])
	}
	return merged
}

func validSessionEnvEntry(key, value string) bool {
	key = strings.TrimSpace(key)
	return key != "" && !strings.ContainsAny(key, "=\x00") && !strings.ContainsRune(value, 0)
}

func makeEnvAllowlist(keys []string) map[string]struct{} {
	if len(keys) == 0 {
		keys = defaultEnvAllowlist
	}
	allowlist := make(map[string]struct{}, len(keys)+1)
	allowlist["PATH"] = struct{}{}
	for _, key := range keys {
		key = strings.TrimSpace(key)
		if key == "" || strings.ContainsAny(key, "=\x00") {
			continue
		}
		allowlist[key] = struct{}{}
	}
	return allowlist
}

func allowedEnvKey(key string, allowlist map[string]struct{}) bool {
	key = strings.TrimSpace(key)
	if key == "" || strings.ContainsAny(key, "=\x00") || isDeniedEnvKey(key) {
		return false
	}
	if _, ok := allowlist[key]; ok {
		return true
	}
	for _, prefix := range allowedEnvPrefixes {
		if strings.HasPrefix(key, prefix) {
			return true
		}
	}
	return false
}

func isDeniedEnvKey(key string) bool {
	upper := strings.ToUpper(strings.TrimSpace(key))
	if upper == "" {
		return true
	}
	for _, needle := range []string{"KEY", "TOKEN", "SECRET", "PASSWORD", "CREDENTIAL", "LOOM", "OPENAI", "ANTHROPIC", "AWS", "GCP"} {
		if strings.Contains(upper, needle) {
			return true
		}
	}
	return false
}

func interpretWaitError(err error) error {
	if err == nil {
		return nil
	}
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) {
		return nil
	}
	return err
}

func fillExitStatus(result *Result, state *os.ProcessState) {
	if result == nil || state == nil {
		return
	}
	result.ExitCode = state.ExitCode()
	status, ok := state.Sys().(syscall.WaitStatus)
	if !ok {
		return
	}
	if status.Signaled() {
		result.Signal = status.Signal().String()
	}
}

type streamCollector struct {
	limit        int64
	headLimit    int64
	tailLimit    int64
	writer       io.Writer
	mu           sync.Mutex
	head         []byte
	tail         []byte
	total        int64
	wasTruncated bool
	captureErr   error
}

func newStreamCollector(limit int64, writer io.Writer) *streamCollector {
	if limit < 0 {
		limit = 0
	}
	headLimit := PreviewSeamOffset(limit)
	return &streamCollector{limit: limit, headLimit: headLimit, tailLimit: limit - headLimit, writer: writer}
}

// PreviewSeamOffset returns the byte offset within a truncated output
// preview (Result.Stdout/Stderr) where the head portion ends and the tail
// portion begins. Line-oriented consumers can use it to discard the partial
// lines straddling the seam instead of parsing a spliced line.
func PreviewSeamOffset(outputLimit int64) int64 {
	return outputLimit * 3 / 8
}

func (c *streamCollector) collect(r io.Reader) {
	buf := make([]byte, 32*1024)
	for {
		n, err := r.Read(buf)
		if n > 0 {
			c.append(buf[:n])
		}
		if err != nil {
			if !errors.Is(err, io.EOF) && !isBenignPipeReadError(err) {
				c.mu.Lock()
				c.captureErr = errors.Join(c.captureErr, err)
				c.wasTruncated = true
				c.mu.Unlock()
			}
			return
		}
	}
}

func (c *streamCollector) append(chunk []byte) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.total += int64(len(chunk))
	if c.writer != nil && c.captureErr == nil {
		if _, err := c.writer.Write(chunk); err != nil {
			c.captureErr = err
		}
	}
	if int64(len(c.head)) < c.headLimit {
		remaining := int(c.headLimit - int64(len(c.head)))
		if remaining > len(chunk) {
			remaining = len(chunk)
		}
		c.head = append(c.head, chunk[:remaining]...)
		chunk = chunk[remaining:]
	}
	if len(chunk) > 0 && c.tailLimit > 0 {
		c.tail = append(c.tail, chunk...)
		if int64(len(c.tail)) > c.tailLimit {
			c.tail = append([]byte(nil), c.tail[len(c.tail)-int(c.tailLimit):]...)
		}
	}
	c.wasTruncated = c.total > c.limit
}

func (c *streamCollector) preview() []byte {
	c.mu.Lock()
	defer c.mu.Unlock()
	out := make([]byte, 0, len(c.head)+len(c.tail))
	out = append(out, c.head...)
	out = append(out, c.tail...)
	return out
}

func (c *streamCollector) totalBytes() int64 {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.total
}

func (c *streamCollector) truncated() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.wasTruncated
}

// markTruncated records that captured output was forcibly cut short (the
// drain did not finish before the pipes were closed).
func (c *streamCollector) markTruncated() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.wasTruncated = true
}

func (c *streamCollector) err() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.captureErr
}

func closeReadPipe(pipe io.ReadCloser) {
	if pipe == nil {
		return
	}
	_ = pipe.Close()
}

func waitForCopyWG(wg *sync.WaitGroup, limit time.Duration) bool {
	if wg == nil {
		return true
	}
	if limit <= 0 {
		limit = defaultDrainWaitLimit
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		wg.Wait()
	}()
	select {
	case <-done:
		return true
	case <-time.After(limit):
		return false
	}
}

func isBenignPipeReadError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, os.ErrClosed) || errors.Is(err, syscall.EBADF) {
		return true
	}
	var pathErr *os.PathError
	if errors.As(err, &pathErr) {
		return errors.Is(pathErr.Err, os.ErrClosed) || errors.Is(pathErr.Err, syscall.EBADF)
	}
	return false
}
