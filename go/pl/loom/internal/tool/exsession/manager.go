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

// Package exsession implements the exec_session tool: long-running
// interactive process sessions that the model can start, poll, feed input
// to, and kill across multiple tool calls (dev servers, REPLs, watch-mode
// runners) — the asynchronous counterpart of run_cmd.
package exsession

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"sync"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/process"
)

// DefaultIdleTTL is how long a session may sit untouched (no start, write,
// or read) before the reaper kills it. The cap exists so a forgotten dev
// server cannot outlive the conversation that spawned it.
const DefaultIdleTTL = 30 * time.Minute

const reapInterval = 30 * time.Second

// sessionEntry tracks one live or recently-finished session. The commit
// fields latch the artifact refs once the process exits and the staged
// output is committed.
type sessionEntry struct {
	id      string
	session *process.Session
	argv    string
	// owner is the Loom session identifier that started this entry; it is
	// empty only for legacy context-less default-sandbox sessions. Every
	// entry is owned by exactly one session, and drive/kill require a match.
	owner string
	// grant records the widening the session was started with. Non-default
	// grants are revoked when the owning session changes authority or closes.
	grant process.Grant

	lastTouch time.Time

	stdoutStage domain.StagedArtifact
	stderrStage domain.StagedArtifact

	commitMu  sync.Mutex
	committed bool
	stdoutRef *domain.ArtifactRef
	stderrRef *domain.ArtifactRef
}

// commitArtifacts commits the staged stdout/stderr exactly once, after the
// process has exited. It is a no-op while the session is still running.
func (e *sessionEntry) commitArtifacts(ctx context.Context) error {
	e.commitMu.Lock()
	defer e.commitMu.Unlock()
	if e.committed {
		return nil
	}
	if e.session.Running() {
		return nil
	}
	commitCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	if e.stdoutStage != nil && e.stdoutStage.TotalBytes() > 0 {
		ref, err := e.stdoutStage.Commit(commitCtx)
		if err != nil {
			// Leave the staging area and the committed flag untouched so a
			// later drain can retry — latching early here used to destroy the
			// staged output via the deferred Abort and lose it silently
			// (REVIEW H13).
			return fmt.Errorf("commit stdout artifact: %w", err)
		}
		e.stdoutRef = &ref
	}
	if e.stderrStage != nil && e.stderrStage.TotalBytes() > 0 {
		ref, err := e.stderrStage.Commit(commitCtx)
		if err != nil {
			return fmt.Errorf("commit stderr artifact: %w", err)
		}
		e.stderrRef = &ref
	}
	e.committed = true
	if e.stdoutStage != nil {
		defer e.stdoutStage.Abort()
	}
	if e.stderrStage != nil {
		defer e.stderrStage.Abort()
	}
	return nil
}

// Manager owns every exec session in the process. It backs the
// exec_session tool's actions and must be Closed on shutdown to
// reclaim surviving process groups.
type Manager struct {
	runner    *process.Runner
	artifacts domain.ArtifactStore
	idleTTL   time.Duration

	mu        sync.Mutex
	sessions  map[string]*sessionEntry
	closeOnce sync.Once
	done      chan struct{}
}

// NewManager creates a session manager and starts its idle reaper. A nil
// artifact store disables output externalization (tests).
func NewManager(runner *process.Runner, artifacts domain.ArtifactStore, idleTTL time.Duration) (*Manager, error) {
	if runner == nil {
		return nil, domain.NewError(domain.ErrInvalidInput, "process runner is required")
	}
	if idleTTL <= 0 {
		idleTTL = DefaultIdleTTL
	}
	m := &Manager{
		runner:    runner,
		artifacts: artifacts,
		idleTTL:   idleTTL,
		sessions:  map[string]*sessionEntry{},
		done:      make(chan struct{}),
	}
	go m.reapLoop()
	return m, nil
}

// Start launches a new session under the granted sandbox mode and registers
// it. displayArgv feeds approval and result rendering. The entry is bound to
// the session identity carried by ctx (via process.ContextWithSessionEnv or
// the runner's SessionEnv fallback). A non-default grant requires an owning
// session identity so privileged background processes can never be shared
// across sessions or driven without attribution.
func (m *Manager) Start(ctx context.Context, spec process.CommandSpec, grant process.Grant, displayArgv string) (*sessionEntry, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	owner := m.ownerFromContext(ctx)
	if owner == "" && !grant.IsZero() {
		return nil, domain.NewError(domain.ErrSecurity, "exec_session with a non-default grant requires an owning session")
	}
	var stdoutStage, stderrStage domain.StagedArtifact
	if m.artifacts != nil {
		var err error
		stdoutStage, err = m.artifacts.Begin(ctx)
		if err != nil {
			return nil, domain.NewError(domain.ErrUnavailable, "begin stdout artifact", domain.WithCause(err))
		}
		stderrStage, err = m.artifacts.Begin(ctx)
		if err != nil {
			_ = stdoutStage.Abort()
			return nil, domain.NewError(domain.ErrUnavailable, "begin stderr artifact", domain.WithCause(err))
		}
	}
	entry := &sessionEntry{
		id:          newSessionID(),
		argv:        displayArgv,
		owner:       owner,
		grant:       grant,
		stdoutStage: stdoutStage,
		stderrStage: stderrStage,
	}
	spec.StdoutWriter = stdoutStage
	spec.StderrWriter = stderrStage
	if err := m.launch(ctx, spec, entry); err != nil {
		if stdoutStage != nil {
			_ = stdoutStage.Abort()
		}
		if stderrStage != nil {
			_ = stderrStage.Abort()
		}
		return nil, err
	}

	return entry, nil
}

func (m *Manager) launch(ctx context.Context, spec process.CommandSpec, entry *sessionEntry) error {
	// Serialize launch and registration with revocation. A controller
	// cancels a closing turn before revoking, so a start racing with it
	// either gets registered in time to be killed or never launches.
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := ctx.Err(); err != nil {
		return err
	}
	select {
	case <-m.done:
		return domain.NewError(domain.ErrUnavailable, "exec_session manager is closed")
	default:
	}
	session, err := m.runner.StartSessionWithGrant(ctx, spec, entry.grant)
	if err != nil {
		return err
	}
	entry.session = session
	entry.lastTouch = time.Now()
	m.sessions[entry.id] = entry
	return nil
}

// ownerFromContext resolves the owning Loom session for a tool call. The
// context-attached attribution wins; the runner's SessionEnv hook is the
// fallback for context-less headless runs that publish a process-level
// identity.
func (m *Manager) ownerFromContext(ctx context.Context) string {
	if id := process.SessionIDFromContext(ctx); id != "" {
		return id
	}
	if m.runner != nil {
		return m.runner.SessionID(ctx)
	}
	return ""
}

// lookupOwned returns the entry for id and whether it belongs to owner.
// found distinguishes an unknown id from an ownership mismatch; the idle
// timer refreshes only on an authorized access.
func (m *Manager) lookupOwned(owner, id string) (entry *sessionEntry, found, owned bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	entry, found = m.sessions[id]
	if !found {
		return nil, false, false
	}
	if entry.owner != owner {
		return nil, true, false
	}
	entry.lastTouch = time.Now()
	return entry, true, true
}

// GetOwned returns the entry for id when the caller's context identifies its
// owning session. Unknown and foreign session ids are rejected separately so
// callers can surface the right error without exposing control.
func (m *Manager) GetOwned(ctx context.Context, id string) (*sessionEntry, bool, bool) {
	return m.lookupOwned(m.ownerFromContext(ctx), id)
}

// KillOwned terminates the named session's process group only when the
// caller's context identifies the owning session. The entry stays registered
// (its output remains drainable) until the idle reaper collects it.
func (m *Manager) KillOwned(ctx context.Context, id string) (*sessionEntry, bool, bool) {
	entry, found, owned := m.lookupOwned(m.ownerFromContext(ctx), id)
	if !owned {
		return nil, found, false
	}
	if entry.session.Running() {
		entry.session.Kill()
	}
	return entry, true, true
}

// RevokeSession terminates and forgets every background session owned by
// sessionID that was started with a non-default (widened) grant. Callers
// must stop or cancel any turns using the old authority before revoking it.
// Default-sandbox sessions are left running.
func (m *Manager) RevokeSession(sessionID string) {
	if sessionID == "" {
		return
	}
	revoked := m.removeSessions(func(entry *sessionEntry) bool {
		return entry.owner == sessionID && !entry.grant.IsZero()
	})
	for _, entry := range revoked {
		_ = entry.commitArtifacts(context.Background())
		abortStages(entry)
	}
}

// removeSessions waits for the matching groups to stop before releasing the
// registry lock. A concurrent revocation cannot miss a group because another
// cleanup already unregistered it but has yet to stop it.
func (m *Manager) removeSessions(match func(*sessionEntry) bool) []*sessionEntry {
	m.mu.Lock()
	defer m.mu.Unlock()
	var removed []*sessionEntry
	var stopped sync.WaitGroup
	for id, entry := range m.sessions {
		if match(entry) {
			delete(m.sessions, id)
			removed = append(removed, entry)
			stopped.Go(entry.session.Kill)
		}
	}
	stopped.Wait()
	return removed
}

// Get returns the entry for id, refreshing its idle timer. This is the raw
// manager lookup for introspection and tests; tool execution must use
// GetOwned so ownership is enforced.
func (m *Manager) Get(id string) (*sessionEntry, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	entry, ok := m.sessions[id]
	if ok {
		entry.lastTouch = time.Now()
	}
	return entry, ok
}

// Kill terminates the named session's process group and returns its
// entry so the caller can drain the final output. This is the raw manager
// operation for introspection and tests; tool execution must use KillOwned.
// The entry stays registered (its output remains drainable) until the idle
// reaper collects it. Killing an already-exited session is a no-op.
func (m *Manager) Kill(id string) (*sessionEntry, bool) {
	m.mu.Lock()
	entry, ok := m.sessions[id]
	if ok {
		entry.lastTouch = time.Now()
	}
	m.mu.Unlock()
	if !ok {
		return nil, false
	}
	if entry.session.Running() {
		entry.session.Kill()
	}
	return entry, true
}

// Close kills every remaining session and stops the reaper. Idempotent.
func (m *Manager) Close() {
	m.closeOnce.Do(func() {
		close(m.done)
		for _, entry := range m.removeSessions(func(*sessionEntry) bool { return true }) {
			abortStages(entry)
		}
	})
}

// reapLoop periodically kills sessions that have been idle past the TTL and
// drops their registry entries (committing staged output first, so the
// transcript keeps a durable reference to whatever the session produced).
func (m *Manager) reapLoop() {
	ticker := time.NewTicker(reapInterval)
	defer ticker.Stop()
	for {
		select {
		case <-m.done:
			return
		case now := <-ticker.C:
			expired := m.removeSessions(func(entry *sessionEntry) bool {
				return now.Sub(entry.lastTouch) > m.idleTTL
			})
			for _, entry := range expired {
				_ = entry.commitArtifacts(context.Background())
				abortStages(entry)
			}
		}
	}
}

// abortStages discards uncommitted staging areas (start failures and
// artifact-less managers); Commit-then-Abort is safe by contract.
func abortStages(entry *sessionEntry) {
	entry.commitMu.Lock()
	defer entry.commitMu.Unlock()
	if entry.stdoutStage != nil {
		_ = entry.stdoutStage.Abort()
	}
	if entry.stderrStage != nil {
		_ = entry.stderrStage.Abort()
	}
}

// newSessionID returns a short random session identifier.
func newSessionID() string {
	var buf [6]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return fmt.Sprintf("sess_%d", time.Now().UnixNano())
	}
	return "sess_" + hex.EncodeToString(buf[:])
}
