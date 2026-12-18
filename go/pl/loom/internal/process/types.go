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
	"errors"
	"fmt"
	"io"
	"strings"
	"sync/atomic"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/process/egress"
)

var (
	// ErrSandboxRequired reports that a runner without a sandbox refuses to execute.
	ErrSandboxRequired = errors.New("process sandbox is required")
	// ErrSandboxUnavailable reports that the configured sandbox cannot be used safely.
	ErrSandboxUnavailable = errors.New("process sandbox is unavailable")
	// ErrExecutableHashChanged reports that the resolved executable changed before start.
	ErrExecutableHashChanged = errors.New("executable hash changed before start")
	// ErrInvalidCwd reports that the command's working directory failed the
	// validator's read-boundary check. Callers classify it as a security
	// rejection instead of an execution failure (REVIEW A5 — the previous
	// substring match on "validate cwd" silently broke on wording changes).
	ErrInvalidCwd = errors.New("working directory is invalid")
)

// Isolation describes the active isolation mode used for a process.
type Isolation interface {
	Name() string
}

type isolationMode struct {
	name string
}

func (m isolationMode) Name() string { return m.name }

var (
	SeatbeltIsolation Isolation = isolationMode{name: "seatbelt"}
	// SeatbeltProxyIsolation is the same seatbelt boundary with the
	// egress proxy wired in (network via the loopback proxy, domain
	// policy enforced there): audit must tell the two apart because the
	// sandboxed command's network posture differs materially.
	SeatbeltProxyIsolation Isolation = isolationMode{name: "seatbelt+proxy"}
	ProcessGroupIsolation  Isolation = isolationMode{name: "process_group"}
	UnsupportedIsolation   Isolation = isolationMode{name: "unsupported"}
	UnavailableIsolation   Isolation = isolationMode{name: "unavailable"}
)

// CommandSpec describes a single process execution request.
type CommandSpec struct {
	Program      string
	Args         []string
	Cwd          string
	Env          map[string]string
	Timeout      time.Duration
	OutputLimit  int64
	StdoutWriter io.Writer
	StderrWriter io.Writer
}

// Result captures the outcome of a process execution.
type Result struct {
	ExitCode        int
	Signal          string
	Duration        time.Duration
	TimedOut        bool
	Cancelled       bool
	Isolation       string
	ExecutablePath  string
	ExecutableHash  string
	Stdout          []byte
	Stderr          []byte
	StdoutBytes     int64
	StderrBytes     int64
	StdoutTruncated bool
	StderrTruncated bool
	Truncated       bool
	// DroppedEnvKeys lists caller-supplied env override keys filtered out by
	// the sandbox allowlist (nil for full-environment escalated runs), so
	// callers can surface the drop instead of letting it pass silently.
	DroppedEnvKeys []string
}

// Sandbox constrains process execution before the command starts.
type Sandbox interface {
	Isolation() Isolation
	Prepare(SandboxSpec) (SandboxLaunch, error)
}

// SandboxSpec is the validated input passed into a sandbox implementation.
type SandboxSpec struct {
	ExecutablePath string
	Args           []string
	WorkingDir     string
	WorkspaceRoot  string
	WritablePaths  []string
	Env            []string
}

// SandboxLaunch describes the concrete program invocation the runner will start.
type SandboxLaunch struct {
	Program string
	Args    []string
	Env     []string
	Cleanup func() error
}

// RunnerOptions configures a runner.
type RunnerOptions struct {
	Sandbox          Sandbox
	EnvAllowlist     []string
	OutputLimit      int64
	TerminationGrace time.Duration
	LookPath         func(string) (string, error)
	Now              func() time.Time
	// SessionEnv, when non-nil, is consulted on every command execution to
	// obtain loom-authoritative attribution variables (see LoomSessionEnv).
	// They are merged into the child environment after the minimal env is
	// built and always win over allowlisted passthrough and CommandSpec.Env
	// overrides, so neither the parent environment nor model-supplied
	// overrides can spoof them. The hook receives the execution context so
	// per-session attribution can ride the turn context (see
	// ContextWithSessionEnv, docs/SERVE_DESIGN.md §4.3); implementations
	// typically check the context first, then fall back to a process-level
	// default for context-less paths.
	SessionEnv func(ctx context.Context) map[string]string
}

// Loom attribution environment variable names injected into every command
// the runner spawns. Downstream CLIs (e.g. future skills) read them to
// attribute their traffic to the originating loom agent and session.
const (
	EnvAgentName    = "LOOM_AGENT_NAME"
	EnvAgentVersion = "LOOM_AGENT_VERSION"
	EnvSessionID    = "LOOM_SESSION_ID"
)

// agentName is the static agent identity reported to child processes. It is
// a constant today; per-agent naming belongs to a future sub-agent design.
const agentName = "loom"

// LoomSessionEnv returns the standard loom attribution environment for a
// session: agent name, agent version (stamped by the entry point at startup;
// omitted when empty), and the session ID (omitted when empty).
func LoomSessionEnv(version, sessionID string) map[string]string {
	env := map[string]string{
		EnvAgentName: agentName,
	}
	if version = strings.TrimSpace(version); version != "" {
		env[EnvAgentVersion] = version
	}
	if sessionID = strings.TrimSpace(sessionID); sessionID != "" {
		env[EnvSessionID] = sessionID
	}
	return env
}

// sessionEnvContextKey carries per-turn loom attribution variables through
// the turn context (docs/SERVE_DESIGN.md §4.3). Unexported: use
// ContextWithSessionEnv / SessionEnvFromContext.
type sessionEnvContextKey struct{}

// ContextWithSessionEnv attaches loom attribution variables to ctx so the
// runner's SessionEnv hook can attribute spawned commands to the owning
// session without touching any process-level shared value. The map is
// cloned; an empty map returns ctx unchanged.
func ContextWithSessionEnv(ctx context.Context, env map[string]string) context.Context {
	if len(env) == 0 {
		return ctx
	}
	cloned := make(map[string]string, len(env))
	for key, value := range env {
		cloned[key] = value
	}
	return context.WithValue(ctx, sessionEnvContextKey{}, cloned)
}

// SessionEnvFromContext returns the attribution environment attached via
// ContextWithSessionEnv, or nil when the context carries none.
func SessionEnvFromContext(ctx context.Context) map[string]string {
	if ctx == nil {
		return nil
	}
	if env, ok := ctx.Value(sessionEnvContextKey{}).(map[string]string); ok {
		return env
	}
	return nil
}

// SessionIDFromContext returns the Loom session identifier attached to ctx
// via ContextWithSessionEnv (LOOM_SESSION_ID), or "" when none is attached.
// Tools use it to bind workspace-scoped resources to the owning session.
func SessionIDFromContext(ctx context.Context) string {
	if ctx == nil {
		return ""
	}
	env := SessionEnvFromContext(ctx)
	if env == nil {
		return ""
	}
	return strings.TrimSpace(env[EnvSessionID])
}

// AtomicSessionEnv is a concurrency-safe holder for the loom attribution
// environment injected into every spawned command (RunnerOptions.SessionEnv).
// The session controller rewrites it on session create/resume while a running
// turn may read it concurrently, so access goes through atomic.Value. The
// zero value holds an empty environment and is ready to use.
type AtomicSessionEnv struct {
	value atomic.Value // map[string]string
}

// Store replaces the current attribution environment. The map is cloned, so
// later caller mutations have no effect. A nil or empty map clears it.
func (a *AtomicSessionEnv) Store(env map[string]string) {
	cloned := make(map[string]string, len(env))
	for key, value := range env {
		cloned[key] = value
	}
	a.value.Store(cloned)
}

// Get returns the current attribution environment (never nil).
func (a *AtomicSessionEnv) Get() map[string]string {
	if env, ok := a.value.Load().(map[string]string); ok && env != nil {
		return env
	}
	return map[string]string{}
}

// PlatformSandboxOptions configures the default platform sandbox.
type PlatformSandboxOptions struct {
	AllowNetwork  bool
	WritablePaths []string
	// Proxy, when set, wires the egress proxy into the sandbox (macOS):
	// the profile keeps direct outbound denied, gains the trustd exception
	// Go TLS verification needs, and Prepare appends the proxy environment.
	// Ignored on other platforms.
	Proxy *egress.ProxyEnv
}

// DirectSandbox applies no OS isolation beyond the process group: the
// command runs with the user's full privileges (filesystem, network).
// It is used ONLY for commands the user explicitly approved to run outside
// the sandbox (run_cmd with sandbox_permissions=require_escalated).
type DirectSandbox struct{}

// Isolation reports the process-group isolation mode.
func (DirectSandbox) Isolation() Isolation { return ProcessGroupIsolation }

// Prepare returns the launch unchanged (no sandbox wrapper).
func (DirectSandbox) Prepare(spec SandboxSpec) (SandboxLaunch, error) {
	if spec.ExecutablePath == "" {
		return SandboxLaunch{}, fmt.Errorf("executable path is required")
	}
	return SandboxLaunch{
		Program: spec.ExecutablePath,
		Args:    append([]string(nil), spec.Args...),
		Env:     append([]string(nil), spec.Env...),
	}, nil
}

// ExplicitTestSandbox intentionally exposes only unsafe process-group isolation.
type ExplicitTestSandbox struct {
	IsolationMode Isolation
	PrepareFunc   func(SandboxSpec) (SandboxLaunch, error)
}

// Isolation returns the configured isolation mode.
func (s ExplicitTestSandbox) Isolation() Isolation {
	if s.IsolationMode != nil {
		return s.IsolationMode
	}
	return ProcessGroupIsolation
}

// Prepare returns a direct process-group launch and is intended for tests only.
func (s ExplicitTestSandbox) Prepare(spec SandboxSpec) (SandboxLaunch, error) {
	if s.PrepareFunc != nil {
		return s.PrepareFunc(spec)
	}
	return DirectSandbox{}.Prepare(spec)
}

// UnsupportedSandbox fails closed on platforms without a reliable sandbox.
type UnsupportedSandbox struct {
	Reason string
}

// Isolation reports the unsupported isolation mode.
func (s UnsupportedSandbox) Isolation() Isolation { return UnsupportedIsolation }

// Prepare always fails closed for unsupported platforms.
func (s UnsupportedSandbox) Prepare(SandboxSpec) (SandboxLaunch, error) {
	reason := s.Reason
	if reason == "" {
		reason = "sandbox is unavailable"
	}
	return SandboxLaunch{}, fmt.Errorf("%w: %s", ErrSandboxUnavailable, reason)
}
