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
// Created: 2026/08/03

package app

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/agent"
	"github.com/liubang/playground/go/pl/loom/internal/config"
	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/fakes"
	"github.com/liubang/playground/go/pl/loom/internal/prompt"
	"github.com/liubang/playground/go/pl/loom/internal/runtimeevent"
	"github.com/liubang/playground/go/pl/loom/internal/session"
	"github.com/liubang/playground/go/pl/loom/internal/tool/subagent"
)

func newTestService(t *testing.T, model domain.Model) (*SessionService, *runtimeevent.Broker) {
	t.Helper()
	ctx := context.Background()
	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	t.Cleanup(func() { store.Close() })
	broker := runtimeevent.NewBroker(runtimeevent.WithDurableQueue(4096))
	t.Cleanup(broker.Close)
	svc := NewSingletonWorkspaceService(testBootstrap(store, model), broker, SessionServiceConfig{})
	t.Cleanup(func() { _ = svc.Shutdown(context.Background()) })
	return svc, broker
}

func nextEvent(t *testing.T, ch <-chan runtimeevent.RuntimeEvent) runtimeevent.RuntimeEvent {
	t.Helper()
	select {
	case evt, ok := <-ch:
		if !ok {
			t.Fatalf("event channel closed unexpectedly")
		}
		return evt
	case <-time.After(2 * time.Second):
		t.Fatalf("timed out waiting for event")
		return runtimeevent.RuntimeEvent{}
	}
}

// TestSessionServicePreferenceInheritance: a manual model/reasoning switch
// becomes the process-level preference — sessions created afterwards start
// from it, and the model catalog's default follows.
func TestSessionServicePreferenceInheritance(t *testing.T) {
	svc, _ := newTestService(t, fakes.NewFakeModel())
	ctx := context.Background()

	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	snap, err := svc.Snapshot(ctx, h.ID)
	if err != nil {
		t.Fatalf("Snapshot: %v", err)
	}
	if snap.ModelName != "test-model" {
		t.Fatalf("initial model = %q, want configured default test-model", snap.ModelName)
	}

	if _, err := svc.SetModel(ctx, h.ID, "test/new-model"); err != nil {
		t.Fatalf("SetModel: %v", err)
	}
	if _, err := svc.SetReasoning(ctx, h.ID, "high"); err != nil {
		t.Fatalf("SetReasoning: %v", err)
	}

	h2, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession 2: %v", err)
	}
	snap2, err := svc.Snapshot(ctx, h2.ID)
	if err != nil {
		t.Fatalf("Snapshot 2: %v", err)
	}
	if snap2.ModelName != "new-model" {
		t.Fatalf("new session model = %q, want inherited new-model", snap2.ModelName)
	}
	if snap2.ReasoningEffort != "high" || !snap2.ReasoningOverridden {
		t.Fatalf("new session reasoning = %q overridden=%v, want high/true",
			snap2.ReasoningEffort, snap2.ReasoningOverridden)
	}
	if cat := svc.ModelCatalog(); cat.Default != "test/new-model" {
		t.Fatalf("catalog default = %q, want test/new-model", cat.Default)
	}
}

// TestSessionServiceArchivedSessionRejectsPrompts: an archived session is
// read-only — SubmitPrompt is rejected synchronously with
// ErrSessionArchived — until the session is explicitly unarchived.
func TestSessionServiceArchivedSessionRejectsPrompts(t *testing.T) {
	svc, _ := newTestService(t, fakes.NewFakeModel())
	ctx := context.Background()

	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	if changed, err := svc.SetSessionArchived(ctx, h.ID, true); err != nil || !changed {
		t.Fatalf("SetSessionArchived: changed=%v err=%v, want changed=true", changed, err)
	}
	_, _, err = svc.SubmitPrompt(ctx, h.ID, "hello", nil, "", false)
	var agentErr *domain.AgentError
	if !errors.As(err, &agentErr) || agentErr.Code != domain.ErrSessionArchived {
		t.Fatalf("SubmitPrompt on archived session: err = %v, want code %s", err, domain.ErrSessionArchived)
	}
	if changed, err := svc.SetSessionArchived(ctx, h.ID, false); err != nil || !changed {
		t.Fatalf("SetSessionArchived(false): changed=%v err=%v, want changed=true", changed, err)
	}
	if _, _, err := svc.SubmitPrompt(ctx, h.ID, "hello", nil, "", false); err != nil {
		t.Fatalf("SubmitPrompt after unarchive: %v", err)
	}
}

// TestModelCatalogModalities: the picker wire shape carries each model's
// declared modalities so the frontend can badge vision-capable models and
// gate image attachments; undeclared models stay empty (text-only).
func TestModelCatalogModalities(t *testing.T) {
	svc, _ := newTestService(t, fakes.NewFakeModel())
	cat := svc.ModelCatalog()
	got := map[string][]string{}
	for _, m := range cat.Models {
		got[m.Provider+"/"+m.Name] = m.Modalities
	}
	if mods := got["test/new-model"]; len(mods) != 2 || mods[0] != "text" || mods[1] != "image" {
		t.Fatalf("new-model modalities = %v, want [text image]", mods)
	}
	if mods := got["test/test-model"]; len(mods) != 0 {
		t.Fatalf("test-model modalities = %v, want empty (text-only)", mods)
	}
}

// TestProcessRuntimeLoadPrefs: persisted preferences are restored over the
// configured defaults; unresolvable values (e.g. a model removed from the
// config) are ignored without breaking startup.
func TestProcessRuntimeLoadPrefs(t *testing.T) {
	ctx := context.Background()
	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	t.Cleanup(func() { store.Close() })
	resolved := testResolvedConfig(fakes.NewFakeModel())

	proc := &ProcessRuntime{Current: resolved.Default, Store: store}
	proc.SwapResolved(resolved)
	if got := proc.CurrentModel(); got != resolved.Default {
		t.Fatalf("CurrentModel before prefs = %v, want configured default", got)
	}

	if err := store.SetPref(ctx, "model", "test/third-model"); err != nil {
		t.Fatalf("SetPref model: %v", err)
	}
	if err := store.SetPref(ctx, "reasoning", "low"); err != nil {
		t.Fatalf("SetPref reasoning: %v", err)
	}
	proc.loadPrefs(ctx)
	if got := proc.CurrentModel(); got.String() != "test/third-model" {
		t.Fatalf("CurrentModel after load = %v, want test/third-model", got)
	}
	if got := proc.ReasoningPreference(); got != "low" {
		t.Fatalf("ReasoningPreference after load = %q, want low", got)
	}

	// An unresolvable persisted model leaves the configured default intact.
	if err := store.SetPref(ctx, "model", "ghost/removed-model"); err != nil {
		t.Fatalf("SetPref ghost: %v", err)
	}
	proc2 := &ProcessRuntime{Current: resolved.Default, Store: store}
	proc2.SwapResolved(resolved)
	proc2.loadPrefs(ctx)
	if got := proc2.CurrentModel(); got != resolved.Default {
		t.Fatalf("CurrentModel with ghost pref = %v, want configured default", got)
	}
}

// countReapLoopGoroutines reports how many exsession reaper goroutines
// are currently running. The reaper exits only via Manager.Close, so its
// presence is the observable signal for the M22 failure-cleanup path.
func countReapLoopGoroutines() int {
	buf := make([]byte, 4<<20)
	n := runtime.Stack(buf, true)
	return bytes.Count(buf[:n], []byte("exsession.(*Manager).reapLoop"))
}

// TestNewWorkspaceBootstrapFailureClosesSessionManager is the M22
// regression lock: a sub-agent assembly failure must release the
// already-created exec-session manager — before the fix those paths
// returned without Close, leaking the manager's reaper goroutine for the
// process lifetime.
func TestNewWorkspaceBootstrapFailureClosesSessionManager(t *testing.T) {
	ctx := context.Background()
	resolved := testResolvedConfig(fakes.NewFakeModel())
	resolved.Storage = config.ResolvedStorage{BaseDir: t.TempDir()}
	resolved.Subagent.Enabled = true
	if err := os.MkdirAll(resolved.Storage.SessionsDir(), 0o755); err != nil {
		t.Fatalf("mkdir sessions dir: %v", err)
	}
	proc, err := NewProcessRuntime(ctx, resolved, ProcessRuntimeConfig{ArtifactDir: filepath.Join(t.TempDir(), "artifacts")})
	if err != nil {
		t.Fatalf("NewProcessRuntime: %v", err)
	}
	t.Cleanup(proc.Close)

	baseline := countReapLoopGoroutines()
	bootstrapSubagentFailpoint = func() error { return errors.New("injected sub-agent failure") }
	t.Cleanup(func() { bootstrapSubagentFailpoint = nil })

	if _, err := NewWorkspaceBootstrap(ctx, proc, BootstrapConfig{WorkspaceRoot: t.TempDir()}); err == nil ||
		!strings.Contains(err.Error(), "injected sub-agent failure") {
		t.Fatalf("NewWorkspaceBootstrap error = %v, want injected failure", err)
	}

	// The reaper exits asynchronously once Close lands; give it a moment.
	deadline := time.Now().Add(2 * time.Second)
	for countReapLoopGoroutines() != baseline && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if got := countReapLoopGoroutines(); got != baseline {
		t.Fatalf("reaper goroutines = %d, want baseline %d (session manager leaked)", got, baseline)
	}
}

func TestSessionServiceCreateAndSingleton(t *testing.T) {
	svc, _ := newTestService(t, fakes.NewFakeModel())
	ctx := context.Background()

	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	if h.ID.IsZero() {
		t.Fatalf("handle ID is zero after CreateSession")
	}
	if got, ok := svc.Get(h.ID); !ok || got != h {
		t.Fatalf("Get(%s) = (%p, %v), want the same handle", h.ID, got, ok)
	}
	// Resuming a live session returns the same handle (one Controller per
	// SessionID process-wide).
	again, err := svc.ResumeSession(ctx, h.ID)
	if err != nil {
		t.Fatalf("ResumeSession(live): %v", err)
	}
	if again != h {
		t.Fatalf("ResumeSession(live) returned a different handle")
	}
}

func TestReadonlyTurnClosureSnapshotReplayAndShare(t *testing.T) {
	svc, _ := newTestService(t, fakes.NewFakeModel(fakes.ScriptEntry{Text: "readonly answer", StopReason: domain.StopEndTurn}))
	ctx := t.Context()
	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := svc.SubmitPrompt(ctx, h.ID, "question", nil, "closure", false); err != nil {
		t.Fatal(err)
	}
	waitForIdle(t, h.Controller)
	snapshot, err := svc.Snapshot(ctx, h.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(snapshot.TurnClosures) != 1 || len(snapshot.TurnSummaries) != 0 {
		t.Fatalf("readonly closures=%+v summaries=%+v", snapshot.TurnClosures, snapshot.TurnSummaries)
	}
	closure := snapshot.TurnClosures[0]
	if closure.Outcome != domain.OutcomeSucceeded || len(closure.FinalAnswerMessageIDs) != 1 || closure.DurationMs <= 0 {
		t.Fatalf("closure=%+v", closure)
	}
	found := false
	for _, msg := range snapshot.Messages {
		if msg.ID == closure.FinalAnswerMessageIDs[0] {
			found = msg.Metadata["run_id"] == closure.RunID.String()
		}
	}
	if !found {
		t.Fatal("final identity missing from snapshot")
	}
	token, err := svc.ShareSession(ctx, h.ID)
	if err != nil {
		t.Fatal(err)
	}
	shared, err := svc.SharedView(ctx, token)
	if err != nil {
		t.Fatal(err)
	}
	live, _ := json.Marshal(snapshot.TurnClosures)
	share, _ := json.Marshal(shared.TurnClosures)
	if string(live) != string(share) {
		t.Fatalf("snapshot=%s share=%s", live, share)
	}
	inspection, err := h.Controller.bootstrap.Store.InspectSession(ctx, h.ID)
	if err != nil {
		t.Fatal(err)
	}
	replay, _ := json.Marshal(turnClosuresFromEvents(inspection.Events))
	if string(live) != string(replay) {
		t.Fatalf("snapshot=%s replay=%s", live, replay)
	}
	// Rebuild the controller through the same path used after reconnect.
	if err := h.Controller.ResumeSession(ctx, h.ID); err != nil {
		t.Fatal(err)
	}
	restored, err := svc.Snapshot(ctx, h.ID)
	if err != nil {
		t.Fatal(err)
	}
	resume, _ := json.Marshal(restored.TurnClosures)
	if string(live) != string(resume) {
		t.Fatalf("snapshot=%s resume=%s", live, resume)
	}
}

func TestSessionServiceSubmitPromptAndIdempotency(t *testing.T) {
	model := fakes.NewFakeModel(fakes.ScriptEntry{Text: "answer", StopReason: domain.StopEndTurn})
	svc, _ := newTestService(t, model)
	ctx := context.Background()

	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	result, dedup, err := svc.SubmitPrompt(ctx, h.ID, "question", nil, "key-1", false)
	if err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	if dedup {
		t.Fatalf("first submit deduplicated = true, want false")
	}
	if result.Turn != 1 || result.Steered {
		t.Fatalf("SubmitResult = %+v, want {Turn:1}", result)
	}
	waitForIdle(t, h.Controller)

	again, dedup, err := svc.SubmitPrompt(ctx, h.ID, "question", nil, "key-1", false)
	if err != nil {
		t.Fatalf("SubmitPrompt(repeat): %v", err)
	}
	if !dedup {
		t.Fatalf("repeat submit deduplicated = false, want true")
	}
	if again != result {
		t.Fatalf("deduplicated result = %+v, want %+v", again, result)
	}
	if calls := len(model.Calls()); calls != 1 {
		t.Fatalf("model calls = %d, want 1 (idempotent retry did not re-run the turn)", calls)
	}
}

func TestSessionServiceIsolatesSessionState(t *testing.T) {
	svc, _ := newTestService(t, fakes.NewFakeModel())
	ctx := context.Background()

	h1, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession(1): %v", err)
	}
	h2, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession(2): %v", err)
	}
	if h1.Runtime.GoalCell == h2.Runtime.GoalCell ||
		h1.Runtime.PlanCell == h2.Runtime.PlanCell ||
		h1.Runtime.SteerCell == h2.Runtime.SteerCell ||
		h1.Runtime.Questioner == h2.Runtime.Questioner {
		t.Fatalf("sessions share mutable state cells/questioner")
	}
	if h1.Runtime.Registry == h2.Runtime.Registry {
		t.Fatalf("sessions share the same overlay registry")
	}
}

func TestSessionServiceSubscribeEventsReplayAndLive(t *testing.T) {
	model := fakes.NewFakeModel(fakes.ScriptEntry{Text: "answer", StopReason: domain.StopEndTurn})
	svc, _ := newTestService(t, model)
	ctx := context.Background()

	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	if _, _, err := svc.SubmitPrompt(ctx, h.ID, "question", nil, "", false); err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	waitForIdle(t, h.Controller)

	// Subscribe from the beginning: the replayed tail must contain
	// turn.started for this session.
	ch, err := svc.SubscribeEvents(ctx, h.ID, 0)
	if err != nil {
		t.Fatalf("SubscribeEvents: %v", err)
	}
	var sawTurnStarted bool
	var lastSeq uint64
	for i := 0; i < 16; i++ {
		select {
		case evt, ok := <-ch:
			if !ok {
				i = 16
				continue
			}
			if evt.SessionID != h.ID {
				t.Fatalf("event for foreign session %s leaked into subscription", evt.SessionID)
			}
			if evt.Kind == runtimeevent.KindTurnStarted {
				sawTurnStarted = true
			}
			lastSeq = evt.Sequence
		case <-time.After(500 * time.Millisecond):
			i = 16
		}
	}
	if !sawTurnStarted {
		t.Fatalf("replayed events did not contain turn.started")
	}
	// A cursor at the last seen sequence is honorably served (no dup/loss).
	if _, err := svc.SubscribeEvents(ctx, h.ID, lastSeq); err != nil {
		t.Fatalf("SubscribeEvents(after=%d): %v", lastSeq, err)
	}
}

func TestSessionServiceSubscribeCursorInvalid(t *testing.T) {
	svc, _ := newTestService(t, fakes.NewFakeModel())
	ctx := context.Background()

	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	if _, err := svc.SubscribeEvents(ctx, h.ID, 1<<40); !errors.Is(err, ErrCursorInvalid) {
		t.Fatalf("SubscribeEvents(future cursor) error = %v, want ErrCursorInvalid", err)
	}
	if _, err := svc.SubscribeEvents(ctx, domain.NewSessionID(), 0); !errors.Is(err, ErrSessionNotFound) {
		t.Fatalf("SubscribeEvents(unknown session) error = %v, want ErrSessionNotFound", err)
	}
}

func TestSessionServiceResumeFromStore(t *testing.T) {
	ctx := t.Context()
	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	t.Cleanup(func() { store.Close() })
	model := fakes.NewFakeModel(
		fakes.ScriptEntry{Text: "answer", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "follow-up answer", StopReason: domain.StopEndTurn},
	)
	newService := func() *SessionService {
		t.Helper()
		bootstrap := testBootstrap(store, model)
		bootstrap.Resolved().Providers[0].Models[1].ReasoningLevels = []domain.ReasoningEffort{"off"}
		bootstrap.loadPrefs(ctx)
		broker := runtimeevent.NewBroker()
		t.Cleanup(broker.Close)
		svc := NewSingletonWorkspaceService(bootstrap, broker, SessionServiceConfig{})
		t.Cleanup(func() { _ = svc.Shutdown(context.Background()) })
		return svc
	}
	createSession := func(svc *SessionService) *SessionHandle {
		t.Helper()
		h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
		if err != nil {
			t.Fatalf("CreateSession: %v", err)
		}
		return h
	}
	snapshot := func(svc *SessionService, id domain.SessionID) Snapshot {
		t.Helper()
		snap, err := svc.Snapshot(ctx, id)
		if err != nil {
			t.Fatalf("Snapshot(%s): %v", id, err)
		}
		return snap
	}

	svc := newService()
	h := createSession(svc)
	if _, err := svc.SetReasoning(ctx, h.ID, "low"); err != nil {
		t.Fatalf("SetReasoning(low): %v", err)
	}
	if _, _, err := svc.SubmitPrompt(ctx, h.ID, "question", nil, "", false); err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	waitForIdle(t, h.Controller)

	// Another live session moves the global preferences. Reattaching to
	// the older live session must not overwrite its local selection.
	other := createSession(svc)
	if _, err := svc.SetReasoning(ctx, other.ID, "high"); err != nil {
		t.Fatalf("SetReasoning(high): %v", err)
	}
	if _, err := svc.SetModel(ctx, other.ID, "test/new-model"); err != nil {
		t.Fatalf("SetModel(new-model): %v", err)
	}
	if _, err := svc.SetReasoning(ctx, other.ID, "medium"); err == nil {
		t.Fatal("SetReasoning(medium) accepted by an off-only model")
	}
	if resumed, err := svc.ResumeSession(ctx, h.ID); err != nil || resumed != h {
		t.Fatalf("ResumeSession(live) = %p, %v; want existing handle %p", resumed, err, h)
	}
	live := snapshot(svc, h.ID)
	assertReasoningSnapshot(t, live, "test/test-model", "low", true, "")
	if live.TurnCount != 1 || len(live.Messages) != 2 || messageText(live.Messages[1]) != "answer" {
		t.Fatalf("live snapshot has %d turns and transcript %+v, want one completed exchange", live.TurnCount, live.Messages)
	}

	// A first attachment after restart restores the transcript but seeds
	// next-turn settings from the persisted process preferences. Neither
	// the fallback nor a rejected edit should replace the saved high.
	if err := svc.Shutdown(ctx); err != nil {
		t.Fatalf("Shutdown: %v", err)
	}
	restarted := newService()
	resumed, err := restarted.ResumeSession(ctx, h.ID)
	if err != nil || resumed == nil || resumed == h {
		t.Fatalf("ResumeSession(from store) = %p, %v; want a new handle", resumed, err)
	}
	restored := snapshot(restarted, h.ID)
	if restored.SessionID != h.ID || !reflect.DeepEqual(restored.Messages, live.Messages) {
		t.Fatalf("restored session %s transcript = %+v, want %s transcript %+v", restored.SessionID, restored.Messages, h.ID, live.Messages)
	}
	assertReasoningSnapshot(t, restored, "test/new-model", "off", false, "high")
	if _, _, err := restarted.SubmitPrompt(ctx, h.ID, "follow-up question", nil, "", false); err != nil {
		t.Fatalf("SubmitPrompt after restore: %v", err)
	}
	waitForIdle(t, resumed.Controller)
	if calls := model.Calls(); len(calls) != 2 || calls[1].ModelName != "new-model" || calls[1].Reasoning.Effort != "off" {
		t.Fatalf("first model request after restore did not use new-model/off: %+v", calls)
	}
	if _, err := restarted.SetModel(ctx, h.ID, "test/test-model"); err != nil {
		t.Fatalf("SetModel(test-model) after restore: %v", err)
	}
	assertReasoningSnapshot(t, snapshot(restarted, h.ID), "test/test-model", "high", true, "")
}

func TestSessionServiceDoesNotResumeWhileClosing(t *testing.T) {
	svc, _ := newTestService(t, fakes.NewFakeModel())
	ctx := t.Context()
	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatal(err)
	}
	// Hold the controller open after cancellation, as would happen while a
	// turn drains. Canceling the delete request must not release ownership.
	turnDone := make(chan struct{})
	closeTurn := sync.OnceFunc(func() { close(turnDone) })
	t.Cleanup(closeTurn)
	h.Controller.mu.Lock()
	h.Controller.turnDone = turnDone
	h.Controller.mu.Unlock()

	deleteCtx, cancel := context.WithCancel(ctx)
	cancel()
	if err := svc.DeleteSession(deleteCtx, h.ID); !errors.Is(err, context.Canceled) {
		t.Fatalf("DeleteSession: %v, want context cancellation", err)
	}
	if _, ok := svc.Get(h.ID); ok {
		t.Fatal("closing session is still discoverable")
	}
	if resumed, err := svc.ResumeSession(ctx, h.ID); resumed != nil || !errors.Is(err, errSessionRetiring) {
		t.Fatalf("ResumeSession during shutdown = %v, %v", resumed, err)
	}
	closeTurn()
	deadline, stop := context.WithTimeout(ctx, 5*time.Second)
	defer stop()
	tick := time.NewTicker(time.Millisecond)
	defer tick.Stop()
	for {
		resumed, err := svc.ResumeSession(deadline, h.ID)
		if err == nil {
			if resumed == h {
				t.Fatal("resumed the canceled controller instead of a new one")
			}
			return
		}
		if !errors.Is(err, errSessionRetiring) {
			t.Fatalf("ResumeSession after shutdown: %v", err)
		}
		select {
		case <-tick.C:
		case <-deadline.Done():
			t.Fatal("session could not be resumed after the controller stopped")
		}
	}
}

func TestSessionServiceRejectsResumeCandidateAfterDeletion(t *testing.T) {
	svc, _ := newTestService(t, fakes.NewFakeModel())
	ctx := t.Context()
	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatal(err)
	}
	candidate, err := svc.newHandle(h.Controller.bootstrap)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = candidate.Controller.Shutdown(context.Background()) })
	if err := candidate.Controller.ResumeSession(ctx, h.ID); err != nil {
		t.Fatal(err)
	}
	candidate.ID = h.ID
	if err := svc.DeleteSession(ctx, h.ID); err != nil {
		t.Fatal(err)
	}
	if resumed, err := svc.registerResumedHandle(ctx, candidate); resumed != nil || !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("registerResumedHandle after deletion = %v, %v", resumed, err)
	}
	if _, ok := svc.Get(h.ID); ok {
		t.Fatal("deleted session was published again")
	}
}

// TestSessionServiceSnapshotWatermarkHandoff is the H2 regression lock:
// Snapshot.EventSeq is a GLOBAL watermark that routinely exceeds a quiet
// session's own replay max — subscribing with it must succeed.
func TestSessionServiceSnapshotWatermarkHandoff(t *testing.T) {
	model := fakes.NewFakeModel(
		fakes.ScriptEntry{Text: "busy done", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "quiet done", StopReason: domain.StopEndTurn},
	)
	svc, broker := newTestService(t, model)
	ctx := context.Background()

	busy, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession(busy): %v", err)
	}
	quiet, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession(quiet): %v", err)
	}
	// The busy session pushes the global sequence forward; the quiet
	// session's replay ring stays empty (it has no events of its own).
	if _, _, err := svc.SubmitPrompt(ctx, busy.ID, "work", nil, "", false); err != nil {
		t.Fatalf("SubmitPrompt(busy): %v", err)
	}
	waitForIdle(t, busy.Controller)

	// Simulate a legitimate interleaving: the quiet controller samples its
	// projection watermark AFTER the busy session's events were published —
	// the watermark then exceeds everything in the quiet ring.
	quiet.Controller.mu.Lock()
	quiet.Controller.appliedSeq = broker.Sequence()
	quiet.Controller.mu.Unlock()

	snap, err := svc.Snapshot(ctx, quiet.ID)
	if err != nil {
		t.Fatalf("Snapshot(quiet): %v", err)
	}
	if snap.EventSeq <= quiet.Replay.MaxSeen() {
		t.Fatalf("test setup: watermark %d does not exceed quiet replay max %d", snap.EventSeq, quiet.Replay.MaxSeen())
	}
	ch, err := svc.SubscribeEvents(ctx, quiet.ID, snap.EventSeq)
	if err != nil {
		t.Fatalf("SubscribeEvents(quiet, watermark=%d): %v (must accept global watermarks)", snap.EventSeq, err)
	}
	// Live events still flow after the watermark handoff.
	if _, _, err := svc.SubmitPrompt(ctx, quiet.ID, "hello", nil, "", false); err != nil {
		t.Fatalf("SubmitPrompt(quiet): %v", err)
	}
	evt := nextEvent(t, ch)
	if evt.SessionID != quiet.ID {
		t.Fatalf("live event session = %s, want %s", evt.SessionID, quiet.ID)
	}
	waitForIdle(t, quiet.Controller)
}

// TestSessionServiceSubscribeLatestAfterInvalidate is the M6 regression
// lock: after a pump-resync invalidation, pre-gap cursors fail loudly and
// the snapshot+SubscribeLatest resync path works.
func TestSessionServiceSubscribeLatestAfterInvalidate(t *testing.T) {
	model := fakes.NewFakeModel(fakes.ScriptEntry{Text: "answer", StopReason: domain.StopEndTurn})
	svc, broker := newTestService(t, model)
	ctx := t.Context()

	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	if _, _, err := svc.SubmitPrompt(ctx, h.ID, "question", nil, "", false); err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	waitForIdle(t, h.Controller)

	snap, err := svc.Snapshot(ctx, h.ID)
	if err != nil {
		t.Fatalf("Snapshot: %v", err)
	}
	// Simulate a gap beyond the snapshot watermark. An event with no live
	// owner advances the broker without being added to any replay ring.
	if err := broker.PublishEphemeral(domain.NewSessionID(), domain.RunID{}, 0, runtimeevent.KindRuntimeWarning, nil); err != nil {
		t.Fatalf("publish gap event: %v", err)
	}
	svc.invalidateAll()
	if _, err := svc.SubscribeEvents(ctx, h.ID, snap.EventSeq); !errors.Is(err, ErrCursorInvalid) {
		t.Fatalf("SubscribeEvents(pre-gap cursor) error = %v, want ErrCursorInvalid", err)
	}
	// Resync path: snapshot is complete, live-only re-attach succeeds.
	ch, err := svc.SubscribeLatest(ctx, h.ID)
	if err != nil {
		t.Fatalf("SubscribeLatest: %v", err)
	}
	select {
	case evt, ok := <-ch:
		t.Fatalf("live-only subscription delivered unexpected event %v (ok=%v)", evt.Kind, ok)
	case <-time.After(200 * time.Millisecond):
	}
}

// TestSessionServiceConcurrentIdempotentSubmit is the M7 regression lock:
// concurrent retries with the same idempotency key share one execution.
func TestSessionServiceConcurrentIdempotentSubmit(t *testing.T) {
	model := fakes.NewFakeModel(fakes.ScriptEntry{Text: "answer", StopReason: domain.StopEndTurn})
	svc, _ := newTestService(t, model)
	ctx := context.Background()

	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	const retries = 8
	results := make(chan SubmitResult, retries)
	dedups := make(chan bool, retries)
	errs := make(chan error, retries)
	var wg sync.WaitGroup
	for i := 0; i < retries; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			res, dedup, err := svc.SubmitPrompt(ctx, h.ID, "question", nil, "same-key", false)
			results <- res
			dedups <- dedup
			errs <- err
		}()
	}
	wg.Wait()
	waitForIdle(t, h.Controller)
	first := <-results
	for i := 1; i < retries; i++ {
		if got := <-results; got != first {
			t.Fatalf("concurrent retry result = %+v, want %+v", got, first)
		}
	}
	if calls := len(model.Calls()); calls != 1 {
		t.Fatalf("model calls = %d, want 1 (single-flight)", calls)
	}
	if err := <-errs; err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
}

func TestSessionServiceDraining(t *testing.T) {
	svc, _ := newTestService(t, fakes.NewFakeModel())
	ctx := context.Background()

	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	if err := svc.Shutdown(ctx); err != nil {
		t.Fatalf("Shutdown: %v", err)
	}
	if _, err := svc.CreateSession(ctx, domain.WorkspaceID{}); !errors.Is(err, ErrDraining) {
		t.Fatalf("CreateSession after shutdown error = %v, want ErrDraining", err)
	}
	if _, _, err := svc.SubmitPrompt(ctx, h.ID, "q", nil, "", false); !errors.Is(err, ErrDraining) {
		t.Fatalf("SubmitPrompt after shutdown error = %v, want ErrDraining", err)
	}
}

// TestSessionServiceSubscribeAfterShutdownDrains is the M20 regression
// lock: subscriptions registered while the service is draining are
// rejected, not attached to a forward goroutine with no lifecycle
// guarantee.
func TestSessionServiceSubscribeAfterShutdownDrains(t *testing.T) {
	svc, _ := newTestService(t, fakes.NewFakeModel())
	ctx := context.Background()

	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	if err := svc.Shutdown(ctx); err != nil {
		t.Fatalf("Shutdown: %v", err)
	}
	if _, err := svc.SubscribeEvents(ctx, h.ID, 0); !errors.Is(err, ErrDraining) {
		t.Fatalf("SubscribeEvents after shutdown error = %v, want ErrDraining", err)
	}
	if _, err := svc.SubscribeLatest(ctx, h.ID); !errors.Is(err, ErrDraining) {
		t.Fatalf("SubscribeLatest after shutdown error = %v, want ErrDraining", err)
	}
}

// TestSessionServiceSubscribeShutdownRace hammers subscriptions against
// Shutdown. Before M20 the wg.Add in subscribeLocked could land after
// Shutdown's wg.Wait began (WaitGroup misuse, a fatal panic) — with the
// fix every subscription either wins a tracked goroutine (its channel
// closes when the service goes down) or is rejected with ErrDraining.
func TestSessionServiceSubscribeShutdownRace(t *testing.T) {
	for i := 0; i < 20; i++ {
		svc, _ := newTestService(t, fakes.NewFakeModel())
		ctx := context.Background()
		h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
		if err != nil {
			t.Fatalf("CreateSession: %v", err)
		}
		var wg sync.WaitGroup
		for j := 0; j < 8; j++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				ch, err := svc.SubscribeLatest(ctx, h.ID)
				if errors.Is(err, ErrDraining) {
					return
				}
				if err != nil {
					t.Errorf("SubscribeLatest: %v", err)
					return
				}
				// A successful subscription must terminate: Shutdown
				// cancels the service context and drops live subscribers.
				for range ch {
				}
			}()
		}
		// Shutdown may report "controller is closed": s.cancel() stops the
		// controller's Run loop before the per-handle shutdown command
		// arrives — immaterial here, the subscriptions are what matters.
		_ = svc.Shutdown(ctx)
		wg.Wait()
	}
}

// syncLogBuffer collects concurrently written log output (the event pump
// logs from its own goroutine).
type syncLogBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncLogBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncLogBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// waitForLog polls buf until want appears. Timing-sensitive tests must key
// on the mechanism's own evidence rather than a wall-clock window: under a
// fully parallel bazel run the starved event pump can go seconds without a
// P while sysmon still fires test deadlines on time, so a fixed deadline
// fails without anything being broken (observed in the wild: the pump
// delivered 0 of 50 buffered events within 5s on a saturated machine).
func waitForLog(t *testing.T, buf *syncLogBuffer, want string) {
	t.Helper()
	deadline := time.Now().Add(60 * time.Second)
	for !strings.Contains(buf.String(), want) {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for log %q:\n%s", want, buf.String())
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// TestSessionServiceSlowSubscriberDropped locks the dispatch contract behind
// the desktop flicker incident: a subscriber that stops draining fills the
// bounded queue and is disconnected (it must resync via its cursor), losing
// the backlog rather than blocking the pump — and the drop is logged.
func TestSessionServiceSlowSubscriberDropped(t *testing.T) {
	var logBuf syncLogBuffer
	logger := slog.New(slog.NewTextHandler(&logBuf, nil))
	ctx := context.Background()
	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	t.Cleanup(func() { store.Close() })
	broker := runtimeevent.NewBroker(runtimeevent.WithDurableQueue(4096))
	t.Cleanup(broker.Close)
	svc := NewSingletonWorkspaceService(testBootstrap(store, fakes.NewFakeModel()), broker,
		SessionServiceConfig{SubscriberQueue: 4, Logger: logger})
	t.Cleanup(func() { _ = svc.Shutdown(context.Background()) })

	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	ch, err := svc.SubscribeEvents(ctx, h.ID, 0)
	if err != nil {
		t.Fatalf("SubscribeEvents: %v", err)
	}
	// The subscriber stalls completely (the OS-suspended desktop WebContent
	// equivalent): once the bounded queues fill, the pump must disconnect
	// this slow consumer instead of blocking behind it.
	const total = 50
	for i := 0; i < total; i++ {
		if err := broker.PublishDurable(h.ID, domain.RunID{}, 1, runtimeevent.KindModelTextDelta,
			runtimeevent.ModelTextDeltaPayload{Delta: "x"}); err != nil {
			t.Fatalf("PublishDurable: %v", err)
		}
	}
	// Wait for the drop's own evidence: the warning is logged inside
	// dispatch BEFORE the subscriber channels are closed, so once it
	// appears the close is a handful of instructions away (see waitForLog
	// for why a fixed window here flakes under load).
	waitForLog(t, &logBuf, "dropping slow event subscriber")
	// Reading resumes after the flood: only the small buffered head is
	// delivered, then the channel must be closed by the drop.
	received := 0
	deadline := time.After(30 * time.Second)
	for {
		select {
		case _, ok := <-ch:
			if !ok {
				goto closed
			}
			received++
		case <-deadline:
			t.Fatalf("subscriber channel not closed after the drop was logged (received %d events)", received)
		}
	}
closed:
	if received >= total {
		t.Fatalf("received %d/%d events; the drop must lose the backlog", received, total)
	}
}

// TestWorkspaceRegistryDeleteRePinsDefault verifies that deleting the default
// workspace automatically re-pins the default to the newest remaining
// workspace, and clears it when no workspaces remain.
func TestWorkspaceRegistryDeleteRePinsDefault(t *testing.T) {
	ctx := context.Background()

	resolved := testResolvedConfig(fakes.NewFakeModel())
	baseDir := t.TempDir()
	resolved.Storage = config.ResolvedStorage{BaseDir: baseDir}
	if err := os.MkdirAll(resolved.Storage.SessionsDir(), 0o700); err != nil {
		t.Fatalf("mkdir sessions: %v", err)
	}
	proc, err := NewProcessRuntime(ctx, resolved, ProcessRuntimeConfig{
		ArtifactDir: filepath.Join(baseDir, "artifacts"),
	})
	if err != nil {
		t.Fatalf("NewProcessRuntime: %v", err)
	}
	t.Cleanup(proc.Close)

	reg, err := NewWorkspaceRegistry(proc)
	if err != nil {
		t.Fatalf("NewWorkspaceRegistry: %v", err)
	}

	// Register three workspaces: A (oldest), B (middle), C (newest=default).
	dirA := t.TempDir()
	dirB := t.TempDir()
	dirC := t.TempDir()

	wsA, err := reg.Register(ctx, dirA, "alpha")
	if err != nil {
		t.Fatalf("Register A: %v", err)
	}
	wsB, err := reg.Register(ctx, dirB, "beta")
	if err != nil {
		t.Fatalf("Register B: %v", err)
	}
	wsC, err := reg.RegisterDefault(ctx, dirC)
	if err != nil {
		t.Fatalf("RegisterDefault C: %v", err)
	}

	if reg.DefaultID() != wsC.WorkspaceID {
		t.Fatalf("expected default=C, got %v", reg.DefaultID())
	}

	// Delete C (the default): should re-pin to B (newest remaining).
	if _, err := reg.Delete(ctx, wsC.WorkspaceID); err != nil {
		t.Fatalf("Delete C: %v", err)
	}
	if reg.DefaultID() != wsB.WorkspaceID {
		t.Fatalf("expected default=B after deleting C, got %v", reg.DefaultID())
	}

	// Delete B (now the default): should re-pin to A.
	if _, err := reg.Delete(ctx, wsB.WorkspaceID); err != nil {
		t.Fatalf("Delete B: %v", err)
	}
	if reg.DefaultID() != wsA.WorkspaceID {
		t.Fatalf("expected default=A after deleting B, got %v", reg.DefaultID())
	}

	// Delete A (the last one): should clear the default.
	if _, err := reg.Delete(ctx, wsA.WorkspaceID); err != nil {
		t.Fatalf("Delete A: %v", err)
	}
	if !reg.DefaultID().IsZero() {
		t.Fatalf("expected zero default after deleting all workspaces, got %v", reg.DefaultID())
	}
	if reg.Default() != nil {
		t.Fatal("expected nil Default() after deleting all workspaces")
	}
}

// A session purged by the maintenance sweep loses its live handle through
// the purge hook registered at service construction — no in-memory ghost
// outlives its persisted session.
func TestSessionServiceEvictsPurgedSessionHandles(t *testing.T) {
	ctx := context.Background()
	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	t.Cleanup(func() { store.Close() })
	broker := runtimeevent.NewBroker(runtimeevent.WithDurableQueue(4096))
	t.Cleanup(broker.Close)
	b := testBootstrap(store, fakes.NewFakeModel())
	svc := NewSingletonWorkspaceService(b, broker, SessionServiceConfig{})
	t.Cleanup(func() { _ = svc.Shutdown(context.Background()) })

	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	if _, ok := svc.Get(h.ID); !ok {
		t.Fatal("handle must be live after CreateSession")
	}
	b.ProcessRuntime.notifySessionsPurged(ctx, []domain.SessionID{h.ID})
	if _, ok := svc.Get(h.ID); ok {
		t.Fatal("purged session handle must be evicted")
	}
}

// Regression: the sub-agent manager is a workspace-scoped shared resource,
// but a session-scoped teardown used to call Manager.Shutdown on it —
// deleting one session (e.g. while bulk-cleaning old sessions in the UI)
// permanently closed the manager, and every other live session's
// delegate_task failed with "sub-agent manager is shut down". Deleting a
// session must drain only its own children and leave the manager open.
func TestDeleteSessionKeepsSharedSubagentManagerOpen(t *testing.T) {
	ctx := context.Background()
	model := fakes.NewFakeModel(fakes.ScriptEntry{Text: "done", StopReason: domain.StopEndTurn})
	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	t.Cleanup(func() { store.Close() })

	b := testBootstrap(store, model)
	models := &subagent.ModelSource{}
	models.Set(subagent.ModelSnapshot{Model: model, ModelName: "test-model"})
	researcherRegistry := agent.NewToolRegistry()
	if err := researcherRegistry.Register(fakes.ReadFileTool()); err != nil {
		t.Fatalf("register read_file: %v", err)
	}
	researcherPrompt := prompt.NewBuilder(t.TempDir())
	factory := &subagent.Factory{
		Store:    store,
		Registry: researcherRegistry,
		Prompt:   researcherPrompt,
		Limits:   domain.DefaultLimits(),
		Runaway:  domain.DefaultRunawayConfig(),
		Models:   models,
	}
	manager, err := subagent.NewManager(factory, map[subagent.Role]*subagent.RoleSpec{
		subagent.RoleResearcher: {Registry: researcherRegistry, Prompt: researcherPrompt, Risk: domain.R1},
	}, nil)
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	b.SubagentManager = manager

	broker := runtimeevent.NewBroker(runtimeevent.WithDurableQueue(4096))
	t.Cleanup(broker.Close)
	svc := NewSingletonWorkspaceService(b, broker, SessionServiceConfig{})
	t.Cleanup(func() { _ = svc.Shutdown(context.Background()) })

	victim, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession (victim): %v", err)
	}
	survivor, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatalf("CreateSession (survivor): %v", err)
	}

	// Deleting the sibling session shuts its controller down; that teardown
	// used to close the shared manager.
	if err := svc.DeleteSession(ctx, victim.ID); err != nil {
		t.Fatalf("DeleteSession: %v", err)
	}

	// The surviving session can still delegate.
	childID, err := manager.Spawn(subagent.SpawnSpec{
		Task:          "delegate after sibling delete",
		Role:          subagent.RoleResearcher,
		ParentSession: survivor.ID,
		ParentCall:    domain.NewToolCallID(),
	})
	if err != nil {
		t.Fatalf("Spawn after deleting sibling session: %v", err)
	}
	result, err := manager.Wait(ctx, childID, 10*time.Second)
	if err != nil {
		t.Fatalf("Wait: %v", err)
	}
	if result.Outcome != domain.OutcomeSucceeded {
		t.Fatalf("child outcome = %q, want succeeded", result.Outcome)
	}
}
