// Copyright (c) 2026 The Authors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.

package app

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/agent"
	"github.com/liubang/playground/go/pl/loom/internal/artifact"
	"github.com/liubang/playground/go/pl/loom/internal/config"
	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/fakes"
	"github.com/liubang/playground/go/pl/loom/internal/permission"
	"github.com/liubang/playground/go/pl/loom/internal/process"
	"github.com/liubang/playground/go/pl/loom/internal/runtimeevent"
	"github.com/liubang/playground/go/pl/loom/internal/session"
)

type terminalRejectingStore struct{ *fakes.FakeStore }

func (s terminalRejectingStore) AppendEventsAndCheckpoint(ctx context.Context, id domain.SessionID, version int64, events []domain.Event, checkpoint domain.Checkpoint) error {
	for _, evt := range events {
		if evt.Type == domain.EventRunCompleted {
			return fmt.Errorf("terminal disk failure")
		}
	}
	return s.FakeStore.AppendEventsAndCheckpoint(ctx, id, version, events, checkpoint)
}

func TestCommittedTurnClosureProjectionAndFailure(t *testing.T) {
	for _, reject := range []bool{false, true} {
		t.Run(fmt.Sprintf("reject=%v", reject), func(t *testing.T) {
			base := fakes.NewFakeStore()
			var store domain.SessionStore = base
			if reject {
				store = terminalRejectingStore{base}
			}
			broker := runtimeevent.NewBroker()
			clock := domain.NewFakeClock(time.Unix(1, 0))
			controller := NewController(ControllerConfig{Bootstrap: testBootstrap(store, nil), Broker: broker, Approver: NewChannelApprover(), Clock: clock})
			run := agent.NewRun(domain.NewSessionID(), domain.DefaultLimits(), clock)
			if err := store.CreateSession(t.Context(), run.SessionID, domain.WorkspaceID{}); err != nil {
				t.Fatal(err)
			}
			turnID := domain.NewTurnID()
			controller.sessionID, controller.runID, controller.activeTurn = run.SessionID, run.ID, turnID
			msg := domain.Message{ID: domain.NewMessageID(), Role: domain.RoleAssistant, Status: domain.MessageStatusFinal, Parts: []domain.ContentPart{{Kind: domain.PartText, Text: "answer"}}}
			run.AddAssistantMessage(msg)
			clock.Advance(126 * time.Second)
			if _, err := run.Terminate(domain.OutcomeSucceeded, msg.ID); err != nil {
				t.Fatal(err)
			}
			events := run.PendingEvents()
			checkpoint := domain.Checkpoint{SessionID: run.SessionID, Sequence: int64(len(events)), State: run.State, Messages: run.Messages}
			ps := &publishingStore{inner: store, broker: broker, controller: controller, runID: run.ID}
			ch, unsubscribe := broker.Subscribe()
			defer unsubscribe()
			err := ps.AppendEventsAndCheckpoint(t.Context(), run.SessionID, 0, events, checkpoint)
			if (err != nil) != reject {
				t.Fatalf("append err=%v reject=%v", err, reject)
			}
			controller.onTurnFinished(turnID, 1, err)
			if reject {
				if len(controller.turnClosures) != 0 {
					t.Fatal("uncommitted success closure")
				}
				select {
				case evt := <-ch:
					if evt.Kind != runtimeevent.KindTurnFinished {
						t.Fatalf("published uncommitted event: %+v", evt)
					}
					var finished runtimeevent.TurnFinishedPayload
					if err := json.Unmarshal(evt.Payload, &finished); err != nil || finished.Closure != nil || finished.Error == "" {
						t.Fatalf("finished=%+v err=%v", finished, err)
					}
				default:
					t.Fatal("missing failure finish")
				}
				return
			}
			committed, err := base.LoadEvents(t.Context(), run.SessionID, 0)
			if err != nil {
				t.Fatal(err)
			}
			live, _ := json.Marshal(controller.turnClosures)
			replayed, _ := json.Marshal(turnClosuresFromEvents(committed))
			if string(live) != string(replayed) || len(controller.messages) != 1 || len(controller.turnClosures) != 1 ||
				controller.turnClosures[0].DurationMs != 126_000 {
				t.Fatalf("live=%s replay=%s messages=%d", live, replayed, len(controller.messages))
			}
			for {
				select {
				case evt := <-ch:
					if evt.Kind == runtimeevent.KindModelResponseCompleted {
						var p runtimeevent.ModelResponseCompletedPayload
						if err := json.Unmarshal(evt.Payload, &p); err != nil || p.MessageID != msg.ID {
							t.Fatalf("response=%+v err=%v", p, err)
						}
					}
					if evt.Kind == runtimeevent.KindTurnFinished {
						var p runtimeevent.TurnFinishedPayload
						if err := json.Unmarshal(evt.Payload, &p); err != nil || p.Closure == nil || p.Closure.RunID != run.ID ||
							len(p.Closure.FinalAnswerMessageIDs) != 1 || p.Closure.DurationMs != 126_000 {
							t.Fatalf("finish=%+v err=%v", p, err)
						}
						return
					}
				default:
					t.Fatal("missing committed finish")
				}
			}
		})
	}
}

func TestTurnClosureConflictingTerminalsFailClosed(t *testing.T) {
	runID := domain.NewRunID()
	first := runtimeevent.TurnClosure{RunID: runID, Outcome: domain.OutcomeSucceeded, FinalAnswerMessageIDs: []domain.MessageID{domain.NewMessageID()}, DurationMs: 1234}
	for _, conflicting := range []runtimeevent.TurnClosure{
		{RunID: runID, Outcome: domain.OutcomeSucceeded, FinalAnswerMessageIDs: []domain.MessageID{domain.NewMessageID()}, DurationMs: 1234},
		{RunID: runID, Outcome: domain.OutcomeFailed},
		{RunID: runID, Outcome: domain.OutcomeSucceeded, FinalAnswerMessageIDs: first.FinalAnswerMessageIDs, DurationMs: 5678},
	} {
		var events []domain.Event
		for _, closure := range []runtimeevent.TurnClosure{first, first, conflicting, first} {
			payload, err := json.Marshal(domain.RunTerminalPayload{
				RunState: domain.RunState{Lifecycle: domain.LifecycleTerminal, Outcome: closure.Outcome},
				RunID:    runID, FinalAnswerMessageIDs: closure.FinalAnswerMessageIDs, DurationMs: closure.DurationMs,
			})
			if err != nil {
				t.Fatal(err)
			}
			typ := domain.EventRunCompleted
			if closure.Outcome == domain.OutcomeFailed {
				typ = domain.EventRunFailed
			}
			events = append(events, domain.Event{Type: typ, Payload: payload})
		}
		identical := turnClosuresFromEvents(events[:2])
		if len(identical) != 1 || identical[0].Outcome != domain.OutcomeSucceeded || identical[0].DurationMs != first.DurationMs ||
			!slices.Equal(identical[0].FinalAnswerMessageIDs, first.FinalAnswerMessageIDs) {
			t.Fatalf("identical replay changed closure: %+v", identical)
		}
		replayed := turnClosuresFromEvents(events)
		if len(replayed) != 1 || replayed[0].Outcome != domain.OutcomeCompletedUnverified ||
			len(replayed[0].FinalAnswerMessageIDs) != 0 || replayed[0].DurationMs != 0 {
			t.Fatalf("conflicting terminals retained fold references: %+v", replayed)
		}
		controller := &Controller{}
		for _, evt := range events {
			controller.recordCommittedClosuresLocked([]domain.Event{evt})
		}
		liveJSON, _ := json.Marshal(controller.turnClosures)
		replayJSON, _ := json.Marshal(replayed)
		if string(liveJSON) != string(replayJSON) {
			t.Fatalf("live=%s replay=%s", liveJSON, replayJSON)
		}
	}
}

func TestTurnClosureLegacyInvalidAndBounded(t *testing.T) {
	terminal := domain.RunState{Lifecycle: domain.LifecycleTerminal, Outcome: domain.OutcomeSucceeded}
	legacy, _ := json.Marshal(terminal)
	if got := turnClosuresFromEvents([]domain.Event{{Type: domain.EventRunCompleted, Payload: legacy}}); len(got) != 0 {
		t.Fatalf("legacy inferred closure: %+v", got)
	}
	invalid, _ := json.Marshal(domain.RunTerminalPayload{RunState: terminal, RunID: domain.NewRunID(), FinalAnswerMessageIDs: []domain.MessageID{{}}})
	closure, ok := closureFromEvent(domain.Event{Type: domain.EventRunCompleted, Payload: invalid})
	if !ok || len(closure.FinalAnswerMessageIDs) != 0 || closure.DurationMs != 0 {
		t.Fatalf("invalid references or inferred duration: %+v", closure)
	}
	var events []domain.Event
	for range turnSummariesCap + 5 {
		p, _ := json.Marshal(domain.RunTerminalPayload{RunState: terminal, RunID: domain.NewRunID()})
		events = append(events, domain.Event{Type: domain.EventRunCompleted, Payload: p})
	}
	if got := turnClosuresFromEvents(events); len(got) != turnSummariesCap {
		t.Fatalf("cap=%d", len(got))
	}
}

// testResolvedConfig builds a resolved config with a single "test" provider
// backed by the given (fake) model and two selectable models, so /model
// switching has somewhere to go.
func testResolvedConfig(model domain.Model) *config.ResolvedConfig {
	return &config.ResolvedConfig{
		Providers: []config.ResolvedProvider{{
			Name:  "test",
			Model: model,
			Models: []config.Model{
				{Name: "test-model", ContextWindow: 128000},
				{Name: "new-model", ContextWindow: 64000, Modalities: []string{"text", "image"}},
				{Name: "third-model"},
			},
		}},
		Default: config.ProviderModelRef{Provider: "test", Model: "test-model"},
		Limits:  domain.DefaultLimits(),
	}
}

// testBootstrap assembles the minimal Bootstrap a controller test needs.
func testBootstrap(store domain.SessionStore, model domain.Model) *Bootstrap {
	resolved := testResolvedConfig(model)
	proc := &ProcessRuntime{
		Current: resolved.Default,
		Store:   store,
	}
	proc.SwapResolved(resolved)
	return &Bootstrap{
		ProcessRuntime: proc,
		Registry:       agent.NewToolRegistry(),
		SteerCell:      agent.NewSteerCell(),
	}
}

func TestControllerMemoryLoopPersistsExecutionSourceAcrossSessions(t *testing.T) {
	ctx := t.Context()
	cfg := testResolvedConfig(nil)
	cfg.Storage.BaseDir = t.TempDir()
	cfg.Memory.Enabled = true
	cfg.Approval.Mode = permission.ModeRequestApproval
	if err := os.MkdirAll(cfg.Storage.SessionsDir(), 0o700); err != nil {
		t.Fatal(err)
	}
	// Initialize explicit memory with no model, so no background extraction
	// or title generation can consume the fake model's tool-call script.
	proc, err := NewProcessRuntime(ctx, cfg, ProcessRuntimeConfig{ArtifactDir: filepath.Join(t.TempDir(), "artifacts")})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(proc.Close)
	proc.TitleSidecar = nil
	workspaceCall := domain.ToolCall{ID: domain.NewToolCallID(), Name: "memory", Arguments: json.RawMessage(`{"action":"remember","content":"project uses cobalt conventions","scope":"workspace"}`)}
	globalCall := domain.ToolCall{ID: domain.NewToolCallID(), Name: "memory", Arguments: json.RawMessage(`{"action":"remember","content":"user prefers amber answers","scope":"global"}`)}
	model := fakes.NewFakeModel(
		fakes.ScriptEntry{ToolCalls: []domain.ToolCall{workspaceCall, globalCall}, StopReason: domain.StopToolUse},
		fakes.ScriptEntry{Text: "saved", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "I can see your preferences", StopReason: domain.StopEndTurn},
	)
	cfg.Providers[0].Model = model
	root := t.TempDir()
	newBootstrap := func() *Bootstrap {
		t.Helper()
		b, err := NewWorkspaceBootstrap(ctx, proc, BootstrapConfig{WorkspaceRoot: root})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(b.Close)
		return b
	}
	newController := func(b *Bootstrap) *Controller {
		t.Helper()
		broker := runtimeevent.NewBroker()
		t.Cleanup(broker.Close)
		c := NewController(ControllerConfig{Bootstrap: b, Broker: broker, Approver: NewChannelApprover(), Clock: domain.RealClock{}})
		go c.Run(ctx)
		t.Cleanup(func() { _ = c.Shutdown(context.Background()) })
		if err := c.NewSession(ctx); err != nil {
			t.Fatal(err)
		}
		return c
	}
	submitAndWait := func(c *Controller, prompt string) {
		t.Helper()
		events, unsubscribe := c.broker.Subscribe()
		defer unsubscribe()
		deadline, cancel := context.WithTimeout(ctx, 10*time.Second)
		defer cancel()
		submitted, err := c.SubmitPrompt(deadline, prompt)
		if err != nil {
			t.Fatal(err)
		}
		for {
			select {
			case evt, ok := <-events:
				if !ok {
					t.Fatal("event stream closed before turn.finished")
				}
				if evt.Kind == runtimeevent.KindTurnFinished && evt.Turn == submitted.Turn {
					return
				}
			case <-deadline.Done():
				t.Fatalf("no turn.finished for turn %d: %v (state %s)", submitted.Turn, deadline.Err(), c.State())
			}
		}
	}
	first := newController(newBootstrap())
	submitAndWait(first, "Remember both my project and personal preferences")
	repo := proc.Store.(*session.SQLiteStore)
	inspection, err := repo.InspectSession(ctx, first.sessionID)
	if err != nil {
		t.Fatal(err)
	}
	var sourceVersion int64
	started := make(map[domain.ToolCallID]int64)
	for _, event := range inspection.Events {
		if event.Type != domain.EventToolExecutionStarted {
			continue
		}
		var payload struct {
			CallID domain.ToolCallID `json:"call_id"`
			Tool   string            `json:"tool"`
		}
		if err := json.Unmarshal(event.Payload, &payload); err != nil {
			t.Fatal(err)
		}
		if payload.Tool == "memory" {
			started[payload.CallID] = event.Sequence
			sourceVersion = max(sourceVersion, event.Sequence)
		}
	}
	if len(started) != 2 || started[workspaceCall.ID] == 0 || started[globalCall.ID] == 0 {
		t.Fatalf("missing actual memory execution starts: %+v", started)
	}
	for _, scope := range []string{root, ""} {
		snapshot, err := repo.MemorySnapshot(ctx, scope)
		if err != nil || len(snapshot.Records) != 1 {
			t.Fatalf("real memory tool failed to persist scope %q: %+v, %v", scope, snapshot, err)
		}
		record := snapshot.Records[0]
		if record.SessionID != first.sessionID || record.SourceVersion != sourceVersion {
			t.Fatalf("record source %+v does not match flushed execution-start version %d", record, sourceVersion)
		}
	}
	var succeeded int
	for _, message := range inspection.Transcript.Messages {
		for _, part := range message.Parts {
			if part.ToolResult != nil && (part.ToolResult.CallID == workspaceCall.ID || part.ToolResult.CallID == globalCall.ID) {
				if part.ToolResult.Status != domain.ToolStatusSuccess {
					t.Fatalf("actual memory tool failed: %+v", part.ToolResult)
				}
				succeeded++
			}
		}
	}
	if succeeded != 2 {
		t.Fatalf("successful memory results = %d, want 2", succeeded)
	}
	if err := first.Shutdown(ctx); err != nil {
		t.Fatal(err)
	}
	secondBootstrap := newBootstrap()
	second := newController(secondBootstrap)
	if second.sessionID == first.sessionID {
		t.Fatal("test must use separate sessions")
	}
	submitAndWait(second, "What preferences did I ask you to remember?")
	calls := model.Calls()
	if len(calls) != 3 {
		t.Fatalf("model requests = %d, want 3", len(calls))
	}
	var system strings.Builder
	for _, message := range calls[2].Messages {
		if message.Role == domain.RoleSystem {
			for _, part := range message.Parts {
				system.WriteString(part.Text)
			}
		}
	}
	if !strings.Contains(system.String(), "project uses cobalt conventions") || !strings.Contains(system.String(), "user prefers amber answers") {
		t.Fatalf("new session model prompt missed durable memory: %s", system.String())
	}
}

type observingMemoryQueue struct {
	*session.SQLiteStore
	controller *Controller
	versions   chan int64
}

func (q *observingMemoryQueue) EnqueueMemoryJob(ctx context.Context, id domain.SessionID, root string) error {
	// Re-enter a controller read to detect enqueue inside its mutex.
	if !q.controller.mu.TryLock() {
		return fmt.Errorf("memory enqueue ran while controller mutex was locked")
	}
	q.controller.mu.Unlock()
	if err := q.SQLiteStore.EnqueueMemoryJob(ctx, id, root); err != nil {
		return err
	}
	inspection, err := q.SQLiteStore.InspectSession(ctx, id)
	if err == nil {
		q.versions <- inspection.Session.Version
	}
	return err
}

func TestControllerEnqueuesMemoryEachTurnAndShutdown(t *testing.T) {
	ctx := t.Context()
	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	model := fakes.NewFakeModel(
		fakes.ScriptEntry{Text: "first", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "second", StopReason: domain.StopEndTurn},
	)
	b := testBootstrap(store, model)
	b.WorkspaceRoot = t.TempDir()
	queue := &observingMemoryQueue{SQLiteStore: store, versions: make(chan int64, 8)}
	b.MemoryJobQueue = queue
	broker := runtimeevent.NewBroker()
	t.Cleanup(broker.Close)
	c := NewController(ControllerConfig{Bootstrap: b, Broker: broker, Approver: NewChannelApprover(), Clock: domain.RealClock{}})
	queue.controller = c
	go c.Run(ctx)
	t.Cleanup(func() { _ = c.Shutdown(context.Background()) })
	if err := c.NewSession(ctx); err != nil {
		t.Fatal(err)
	}
	nextVersion := func() int64 {
		t.Helper()
		select {
		case version := <-queue.versions:
			return version
		case <-time.After(3 * time.Second):
			t.Fatal("no durable memory enqueue after turn/shutdown")
			return 0
		}
	}
	var previous int64
	for _, question := range []string{"first question", "second question"} {
		if _, err := c.SubmitPrompt(ctx, question); err != nil {
			t.Fatal(err)
		}
		version := nextVersion()
		if version <= previous {
			t.Fatalf("enqueue version = %d, previous = %d", version, previous)
		}
		previous = version
		waitForIdle(t, c)
	}
	jobs, err := store.ClaimMemoryJobs(ctx, 1, 0, time.Hour, time.Minute, 3)
	if err != nil || len(jobs) != 1 || jobs[0].SessionVersion != previous || jobs[0].WorkspaceRoot != b.WorkspaceRoot {
		t.Fatalf("durable job = %+v, %v", jobs, err)
	}
	// Delegated sessions and empty identities never invoke the queue.
	c.enqueueMemoryJob(c.sessionID, true)
	c.enqueueMemoryJob(domain.SessionID{}, false)
	select {
	case <-queue.versions:
		t.Fatal("delegated/empty session enqueued")
	default:
	}
	if err := c.Shutdown(ctx); err != nil {
		t.Fatal(err)
	}
	if version := nextVersion(); version != previous {
		t.Fatalf("shutdown fallback version = %d, want %d", version, previous)
	}
}

// TestControllerNewSessionReSeedsPreference: a controller is reused across
// /new; if another session moved the global preference in between, the new
// session must start from the CURRENT preference, not the stale value the
// controller was constructed (or previously diverged) with.
func TestControllerNewSessionReSeedsPreference(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	bs := testBootstrap(store, fakes.NewFakeModel())
	controller := NewController(ControllerConfig{
		Bootstrap: bs,
		Broker:    runtimeevent.NewBroker(),
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	snap, err := controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if snap.ModelName != "test-model" {
		t.Fatalf("initial model = %q, want configured default test-model", snap.ModelName)
	}

	// Another session moves the global preference mid-flight.
	bs.SetModelPreference(ctx, config.ProviderModelRef{Provider: "test", Model: "new-model"})
	bs.SetReasoningPreference(ctx, "low")

	// Reusing the same controller for /new must re-seed from the preference.
	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession 2: %v", err)
	}
	snap2, err := controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot 2: %v", err)
	}
	if snap2.ModelName != "new-model" {
		t.Fatalf("reused controller model = %q, want re-seeded new-model", snap2.ModelName)
	}
	if snap2.ReasoningEffort != "low" || !snap2.ReasoningOverridden {
		t.Fatalf("reused controller reasoning = %q overridden=%v, want low/true",
			snap2.ReasoningEffort, snap2.ReasoningOverridden)
	}
}

func TestControllerContinuesSessionForFollowUpPrompt(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	model := fakes.NewFakeModel(
		fakes.ScriptEntry{Text: "first answer", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "follow-up answer", StopReason: domain.StopEndTurn},
	)
	controller := NewController(ControllerConfig{
		Bootstrap: testBootstrap(store, model),
		Broker:    runtimeevent.NewBroker(),
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	if _, err := controller.SubmitPrompt(ctx, "first question"); err != nil {
		t.Fatalf("SubmitPrompt(first): %v", err)
	}
	waitForIdle(t, controller)

	if _, err := controller.SubmitPrompt(ctx, "follow-up question"); err != nil {
		t.Fatalf("SubmitPrompt(follow-up): %v", err)
	}
	waitForIdle(t, controller)

	calls := model.Calls()
	if len(calls) != 2 {
		t.Fatalf("model calls = %d, want 2", len(calls))
	}
	if got := messageText(calls[1].Messages[0]); got != "first question" {
		t.Fatalf("first message in follow-up context = %q, want first question", got)
	}
	if got := messageText(calls[1].Messages[2]); got != "follow-up question" {
		t.Fatalf("follow-up message in context = %q, want follow-up question", got)
	}

	snapshot, err := controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if len(snapshot.Messages) != 4 {
		t.Fatalf("message count = %d, want 4", len(snapshot.Messages))
	}
}

// tinyPNG is a 1x1 PNG — big enough for the media sniffer, cheap to store.
const tinyPNGBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

// TestControllerTurnStartedCarriesImageRefs pins the realtime attachment
// contract: turn.started must carry the submitted image attachments as
// artifact references, so display channels can render them with the user
// message immediately instead of waiting for a snapshot replay. The
// payload reference must match the one persisted on the user message.
func TestControllerTurnStartedCarriesImageRefs(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	astore, err := artifact.Open(filepath.Join(t.TempDir(), "artifacts"), 100<<20)
	if err != nil {
		t.Fatalf("artifact.Open: %v", err)
	}

	model := fakes.NewFakeModel(
		fakes.ScriptEntry{Text: "seen", StopReason: domain.StopEndTurn},
	)
	bs := testBootstrap(store, model)
	bs.Artifact = astore

	broker := runtimeevent.NewBroker()
	defer broker.Close()
	controller := NewController(ControllerConfig{
		Bootstrap: bs,
		Broker:    broker,
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	// The default test-model declares no image modality; switch to the
	// vision-capable catalog entry so attachments pass the modality gate.
	if _, err := controller.SetModel(ctx, "new-model"); err != nil {
		t.Fatalf("SetModel(new-model): %v", err)
	}

	events, unsubscribe := broker.Subscribe()
	defer unsubscribe()
	if _, err := controller.SubmitPromptWithImages(ctx, "看图说话",
		[]domain.ImageContent{{MediaType: "image/png", Data: tinyPNGBase64}}); err != nil {
		t.Fatalf("SubmitPromptWithImages: %v", err)
	}

	// The first turn.started on the wire must carry the attachment refs.
	var started runtimeevent.TurnStartedPayload
	deadline := time.After(2 * time.Second)
	for {
		select {
		case evt := <-events:
			if evt.Kind != runtimeevent.KindTurnStarted {
				continue
			}
			if err := json.Unmarshal(evt.Payload, &started); err != nil {
				t.Fatalf("decode turn.started payload: %v", err)
			}
		case <-deadline:
			t.Fatal("timed out waiting for turn.started")
		}
		break
	}
	if started.Prompt != "看图说话" {
		t.Fatalf("turn.started prompt = %q, want 看图说话", started.Prompt)
	}
	if len(started.Images) != 1 {
		t.Fatalf("turn.started images = %d, want 1", len(started.Images))
	}
	ref := started.Images[0]
	if ref.ID.IsZero() || ref.Size <= 0 || !strings.HasPrefix(ref.MediaType, "image/") {
		t.Fatalf("turn.started image ref = %+v, want a sniffed image artifact reference", ref)
	}

	waitForIdle(t, controller)

	// The event payload and the persisted user message must reference the
	// same artifact — otherwise realtime and replay rendering would diverge.
	snap, err := controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	var persisted *domain.ArtifactRef
	for _, msg := range snap.Messages {
		if msg.Role != domain.RoleUser {
			continue
		}
		for _, part := range msg.Parts {
			if part.Kind == domain.PartArtifact && part.Artifact != nil {
				persisted = part.Artifact
			}
		}
	}
	if persisted == nil {
		t.Fatal("no artifact reference on any user message")
	}
	if *persisted != ref {
		t.Fatalf("persisted image ref = %+v, want the turn.started ref %+v", *persisted, ref)
	}
}

// TestControllerArchivesCompletedPlanOnNewTurn pins the turn-boundary plan
// lifecycle: a completed plan is inert for the runtime (never re-injected
// into model context), so a new prompt archives the projection — the
// snapshot drops it and live clients get an empty plan.updated BEFORE the
// turn.started, letting them hide the panel.
func TestControllerArchivesCompletedPlanOnNewTurn(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	model := fakes.NewFakeModel(
		fakes.ScriptEntry{ToolCalls: []domain.ToolCall{
			{ID: domain.NewToolCallID(), Name: "update_task", Arguments: json.RawMessage(`{"action":"plan","plan":[{"goal":"step one","status":"completed"},{"goal":"step two","status":"completed"}]}`)},
		}, StopReason: domain.StopToolUse},
		fakes.ScriptEntry{Text: "task done", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "follow-up answer", StopReason: domain.StopEndTurn},
	)
	broker := runtimeevent.NewBroker()
	defer broker.Close()
	controller := NewController(ControllerConfig{
		Bootstrap: testBootstrap(store, model),
		Broker:    broker,
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	if _, err := controller.SubmitPrompt(ctx, "task"); err != nil {
		t.Fatalf("SubmitPrompt(task): %v", err)
	}
	waitForIdle(t, controller)

	snap, err := controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if snap.Plan == nil || !snap.Plan.IsComplete() {
		t.Fatalf("snapshot plan after turn 1 = %+v, want a complete plan", snap.Plan)
	}

	events, unsubscribe := broker.Subscribe()
	defer unsubscribe()
	if _, err := controller.SubmitPrompt(ctx, "follow-up"); err != nil {
		t.Fatalf("SubmitPrompt(follow-up): %v", err)
	}

	// The archive is synchronous: the projection is gone before the
	// submission returns.
	snap, err = controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot after follow-up: %v", err)
	}
	if snap.Plan != nil {
		t.Fatalf("snapshot plan after follow-up = %+v, want archived (nil)", snap.Plan)
	}

	// Live clients see an empty plan.updated ahead of the turn.started.
	deadline := time.After(2 * time.Second)
	var kinds []runtimeevent.RuntimeEventKind
	for len(kinds) < 2 {
		select {
		case evt := <-events:
			kinds = append(kinds, evt.Kind)
			if evt.Kind == runtimeevent.KindPlanUpdated {
				var plan domain.Plan
				if err := json.Unmarshal(evt.Payload, &plan); err != nil {
					t.Fatalf("decode plan.updated payload: %v", err)
				}
				if len(plan.Items) != 0 {
					t.Fatalf("archived plan.updated items = %d, want 0", len(plan.Items))
				}
			}
		case <-deadline:
			t.Fatalf("timed out waiting for archive events; got %v", kinds)
		}
	}
	if kinds[0] != runtimeevent.KindPlanUpdated || kinds[1] != runtimeevent.KindTurnStarted {
		t.Fatalf("event order = %v, want [plan.updated turn.started]", kinds)
	}

	waitForIdle(t, controller)
	snap, err = controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot final: %v", err)
	}
	if snap.Plan != nil {
		t.Fatalf("snapshot plan after follow-up turn = %+v, want nil (no new plan)", snap.Plan)
	}
}

// TestControllerKeepsUnfinishedPlanOnNewTurn: an unfinished plan is still
// live state (re-injected into model context), so a new turn must NOT
// archive the projection — the panel stays until the next plan update.
func TestControllerKeepsUnfinishedPlanOnNewTurn(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	model := fakes.NewFakeModel(
		fakes.ScriptEntry{ToolCalls: []domain.ToolCall{
			{ID: domain.NewToolCallID(), Name: "update_task", Arguments: json.RawMessage(`{"action":"plan","plan":[{"goal":"step one","status":"completed"},{"goal":"step two","status":"in_progress"}]}`)},
		}, StopReason: domain.StopToolUse},
		fakes.ScriptEntry{Text: "answer", StopReason: domain.StopEndTurn},
		// The one-shot reconcile nudge burns one extra scripted call.
		fakes.ScriptEntry{Text: "reconciled", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "follow-up answer", StopReason: domain.StopEndTurn},
	)
	controller := NewController(ControllerConfig{
		Bootstrap: testBootstrap(store, model),
		Broker:    runtimeevent.NewBroker(),
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	if _, err := controller.SubmitPrompt(ctx, "task"); err != nil {
		t.Fatalf("SubmitPrompt(task): %v", err)
	}
	waitForIdle(t, controller)

	snap, err := controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if snap.Plan == nil || snap.Plan.IsComplete() {
		t.Fatalf("snapshot plan after turn 1 = %+v, want an unfinished plan", snap.Plan)
	}

	if _, err := controller.SubmitPrompt(ctx, "follow-up"); err != nil {
		t.Fatalf("SubmitPrompt(follow-up): %v", err)
	}
	snap, err = controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot after follow-up: %v", err)
	}
	if snap.Plan == nil || len(snap.Plan.Items) != 2 {
		t.Fatalf("snapshot plan after follow-up = %+v, want the unfinished plan kept", snap.Plan)
	}
	waitForIdle(t, controller)
}

// ctxCaptureModel records the loom attribution env attached to the turn
// context of its first Stream call (docs/SERVE_DESIGN.md §4.3).
type ctxCaptureModel struct {
	inner *fakes.FakeModel
	mu    sync.Mutex
	env   map[string]string
}

func (m *ctxCaptureModel) Stream(ctx context.Context, req domain.ModelRequest) (domain.ModelStream, error) {
	m.mu.Lock()
	if m.env == nil {
		m.env = process.SessionEnvFromContext(ctx)
	}
	m.mu.Unlock()
	return m.inner.Stream(ctx, req)
}

func (m *ctxCaptureModel) capturedEnv() map[string]string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.env
}

// TestControllerInjectsSessionEnvViaTurnContext pins the per-session
// attribution channel: the turn context carries the env (so concurrent
// sessions never share a process-level value), and the Controller path
// never writes the process-level AtomicSessionEnv.
func TestControllerInjectsSessionEnvViaTurnContext(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	sessionEnv := &process.AtomicSessionEnv{}
	model := &ctxCaptureModel{inner: fakes.NewFakeModel(fakes.ScriptEntry{Text: "answer", StopReason: domain.StopEndTurn})}
	bootstrap := testBootstrap(store, model)
	bootstrap.Version = "0.2.0-dev"
	bootstrap.SessionEnv = sessionEnv
	controller := NewController(ControllerConfig{
		Bootstrap: bootstrap,
		Broker:    runtimeevent.NewBroker(),
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	snapshot, err := controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if _, err := controller.SubmitPrompt(ctx, "question"); err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	waitForIdle(t, controller)

	env := model.capturedEnv()
	if env == nil {
		t.Fatalf("model was never called with a session-env context")
	}
	if got := env[process.EnvSessionID]; got != snapshot.SessionID.String() {
		t.Fatalf("LOOM_SESSION_ID = %q, want session %q", got, snapshot.SessionID)
	}
	if got := env[process.EnvAgentName]; got != "loom" {
		t.Fatalf("LOOM_AGENT_NAME = %q, want loom", got)
	}
	if got := env[process.EnvAgentVersion]; got != "0.2.0-dev" {
		t.Fatalf("LOOM_AGENT_VERSION = %q, want 0.2.0-dev", got)
	}
	// The process-level holder stays untouched on the Controller path —
	// the global write channel was removed in favor of ctx injection.
	if got := sessionEnv.Get(); len(got) != 0 {
		t.Fatalf("process-level session env = %v, want untouched", got)
	}
}

// gateModel blocks its first Stream call until Open is called or ctx is
// cancelled, giving tests a deterministic "turn is busy" window. Later
// calls (including relay turns) pass straight through after Open.
type gateModel struct {
	inner   *fakes.FakeModel
	started chan struct{}
	release chan struct{}
	once    sync.Once
}

func newGateModel(inner *fakes.FakeModel) *gateModel {
	return &gateModel{inner: inner, started: make(chan struct{}), release: make(chan struct{})}
}

func (m *gateModel) Stream(ctx context.Context, req domain.ModelRequest) (domain.ModelStream, error) {
	m.once.Do(func() { close(m.started) })
	select {
	case <-m.release:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	return m.inner.Stream(ctx, req)
}

// Open releases the gate; it must be called exactly once.
func (m *gateModel) Open() { close(m.release) }

func userTexts(messages []domain.Message) []string {
	var out []string
	for _, m := range messages {
		if m.Role == domain.RoleUser {
			out = append(out, strings.Join(m.TextParts(), ""))
		}
	}
	return out
}

// TestControllerSteerInjectsBeforeNextModelCall is the core steer
// acceptance: a message queued while a turn is starting is drained in
// prepare and reaches the very next model request as a regular user
// message, after the turn's prompt.
func TestControllerSteerInjectsBeforeNextModelCall(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	model := fakes.NewFakeModel(fakes.ScriptEntry{Text: "answer", StopReason: domain.StopEndTurn})
	bootstrap := testBootstrap(store, model)
	controller := NewController(ControllerConfig{
		Bootstrap: bootstrap,
		Broker:    runtimeevent.NewBroker(),
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	// Seed the mailbox only after NewSession, which intentionally discards
	// pending input from the previously selected session.
	if _, _, err := controller.steerCell().Enqueue("steer note", false); err != nil {
		t.Fatalf("SteerCell.Enqueue: %v", err)
	}
	if _, err := controller.SubmitPrompt(ctx, "question"); err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	waitForIdle(t, controller)

	calls := model.Calls()
	if len(calls) != 1 {
		t.Fatalf("model calls = %d, want 1", len(calls))
	}
	if got, want := userTexts(calls[0].Messages), []string{"question", "steer note"}; !slices.Equal(got, want) {
		t.Fatalf("request user messages = %v, want %v", got, want)
	}
	// The injection drained the cell: nothing relays after the turn.
	snapshot, err := controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if len(snapshot.PendingSteers) != 0 {
		t.Fatalf("PendingSteers = %v, want drained", snapshot.PendingSteers)
	}
}

// TestControllerSteerWhileBusyAndRelayAfterCancel covers the whole steer
// lifecycle: a busy submission is queued (SubmitResult.Steered), shows up
// in Snapshot.PendingSteers, and Ctrl+C relays it as the next turn's prompt.
func TestControllerSteerWhileBusyAndRelayAfterCancel(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	inner := fakes.NewFakeModel(
		fakes.ScriptEntry{Text: "first", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "second", StopReason: domain.StopEndTurn},
	)
	model := newGateModel(inner)
	controller := NewController(ControllerConfig{
		Bootstrap: testBootstrap(store, model),
		Broker:    runtimeevent.NewBroker(),
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	if _, err := controller.SubmitPrompt(ctx, "one"); err != nil {
		t.Fatalf("SubmitPrompt(one): %v", err)
	}
	<-model.started // the first model call is in flight: the turn is busy

	images := []domain.ImageContent{{MediaType: "image/png", Data: tinyPNGBase64}}
	for _, prompt := range []string{"", "with image"} {
		_, err := controller.SubmitPromptWithImages(ctx, prompt, images)
		if invalid, ok := errors.AsType[*domain.AgentError](err); !ok || invalid.Code != domain.ErrInvalidInput {
			t.Fatalf("busy image submission (%q) = %v, want invalid_input", prompt, err)
		}
	}

	result, err := controller.SubmitPrompt(ctx, "two")
	if err != nil {
		t.Fatalf("SubmitPrompt(two): %v", err)
	}
	if !result.Steered || result.QueueLen != 1 {
		t.Fatalf("SubmitResult = %+v, want steered with queue length 1", result)
	}
	snapshot, err := controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if !slices.Equal(snapshot.PendingSteers, []string{"two"}) {
		t.Fatalf("PendingSteers = %v, want [two]", snapshot.PendingSteers)
	}

	// Ctrl+C flushes: cancel the turn, then let the relay turn through.
	if err := controller.CancelTurn(ctx); err != nil {
		t.Fatalf("CancelTurn: %v", err)
	}
	model.Open()
	// The gate cancelled the first Stream at the select, so it never
	// reached the fake: inner's FIRST call is the relay turn's, and it
	// carries the continued transcript (turn 1's prompt + the steered one).
	waitForCalls(t, inner, 1)

	calls := inner.Calls()
	if got, want := userTexts(calls[0].Messages), []string{"one", "two"}; !slices.Equal(got, want) {
		t.Fatalf("relay turn user messages = %v, want %v", got, want)
	}
	snapshot, err = controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if len(snapshot.PendingSteers) != 0 {
		t.Fatalf("PendingSteers after relay = %v, want empty", snapshot.PendingSteers)
	}
}

func TestControllerStopAndClearPendingPrompts(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	inner := fakes.NewFakeModel(fakes.ScriptEntry{Text: "answer", StopReason: domain.StopEndTurn})
	model := newGateModel(inner)
	broker := runtimeevent.NewBroker()
	events, unsubscribe := broker.Subscribe()
	defer unsubscribe()
	c := NewController(ControllerConfig{Bootstrap: testBootstrap(store, model), Broker: broker, Approver: NewChannelApprover()})
	go c.Run(ctx)
	defer c.Shutdown(context.Background())
	if err := c.NewSession(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := c.SubmitPrompt(ctx, "start"); err != nil {
		t.Fatal(err)
	}
	select {
	case <-model.started:
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	first, err := c.SubmitPrompt(ctx, "identical")
	if err != nil {
		t.Fatal(err)
	}
	second, err := c.SubmitPrompt(ctx, "identical")
	if err != nil {
		t.Fatal(err)
	}
	followup, err := c.SubmitFollowup(ctx, "next turn")
	if err != nil {
		t.Fatal(err)
	}
	if err := c.WithdrawQueuedPrompt(ctx, second.QueueID); err != nil {
		t.Fatal(err)
	}
	if err := c.WithdrawQueuedPrompt(ctx, second.QueueID); !errors.Is(err, ErrPromptNotPending) {
		t.Fatalf("repeated withdrawal = %v", err)
	}
	snap, err := c.RequestSnapshot(ctx)
	if err != nil || !slices.Equal(queuedPromptIDs(snap.PendingPrompts), []domain.MessageID{first.QueueID, followup.QueueID}) || snap.TurnID.IsZero() {
		t.Fatalf("pending snapshot = %+v, %v", snap, err)
	}
	if _, err := c.StopTurn(ctx, domain.NewTurnID(), true); !errors.Is(err, ErrStopTurnChanged) {
		t.Fatalf("stop for a stale turn = %v", err)
	}
	result, err := c.StopTurn(ctx, snap.TurnID, true)
	if err != nil || result.Status != ControllerStateCancelling || !slices.Equal(result.ClearedIDs, queuedPromptIDs(snap.PendingPrompts)) {
		t.Fatalf("stop and clear = %+v, %v", result, err)
	}
	var sawClear bool
	for {
		select {
		case evt := <-events:
			switch evt.Kind {
			case runtimeevent.KindSteerDequeued:
				var payload runtimeevent.SteerDequeuedPayload
				if err := json.Unmarshal(evt.Payload, &payload); err != nil {
					t.Fatal(err)
				}
				if payload.Reason == runtimeevent.SteerCleared {
					sawClear = slices.Equal(payload.IDs, result.ClearedIDs) && payload.Revision == snap.QueueRevision+1
				}
			case runtimeevent.KindTurnFinished:
				if !sawClear {
					t.Fatal("turn finished before the queue-clear event")
				}
				got, err := c.RequestSnapshot(ctx)
				if err != nil || got.State != ControllerStateIdle || got.TurnCount != 1 || len(got.PendingPrompts) != 0 {
					t.Fatalf("snapshot after stop and clear = %+v, %v", got, err)
				}
				return
			}
		case <-ctx.Done():
			t.Fatal(ctx.Err())
		}
	}
}

// At the finish boundary the loop is done, but a stop command already in
// the mailbox must still be able to clear prompts before the relay starts.
func TestControllerStopAndClearOrdersBeforeRelay(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	c := NewController(ControllerConfig{Bootstrap: testBootstrap(fakes.NewFakeStore(), nil), Approver: NewChannelApprover()})
	turnID := domain.NewTurnID()
	c.sessionID, c.activeTurn, c.turnCounter = domain.NewSessionID(), turnID, 1
	item, _, err := c.steerCell().Enqueue("do not relay", true)
	if err != nil {
		t.Fatal(err)
	}
	stop := make(chan controllerResult, 1)
	c.cmdCh <- controllerCommand{Kind: cmdTurnFinished, TurnID: turnID, Turn: 1}
	c.cmdCh <- controllerCommand{Kind: cmdCancelTurn, ExpectedTurn: turnID, ClearQueue: true, ResultCh: stop}
	go c.Run(ctx)
	defer c.Shutdown(context.Background())
	select {
	case result := <-stop:
		got, _ := result.Value.(StopResult)
		if result.Err != nil || got.Status != ControllerStateIdle || !slices.Equal(got.ClearedIDs, []domain.MessageID{item.ID}) {
			t.Fatalf("boundary stop = %+v, %v", got, result.Err)
		}
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	snap, err := c.RequestSnapshot(ctx)
	if err != nil || snap.TurnCount != 1 || len(snap.PendingPrompts) != 0 {
		t.Fatalf("boundary snapshot = %+v, %v", snap, err)
	}
}

func TestControllerBlockedPlanParksQueuedPrompts(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	const blocked = `{"action":"plan","plan":[{"goal":"draft","status":"completed"},{"goal":"verify","status":"blocked","blocker":"Sign in"}]}`
	const completed = `{"action":"plan","plan":[{"goal":"draft","status":"completed"},{"goal":"verify","status":"completed"}]}`
	plan := func(args string) fakes.ScriptEntry {
		return fakes.ScriptEntry{ToolCalls: []domain.ToolCall{{ID: domain.NewToolCallID(), Name: "update_task", Arguments: json.RawMessage(args)}}, StopReason: domain.StopToolUse}
	}
	inner := fakes.NewFakeModel(plan(blocked),
		fakes.ScriptEntry{Text: "Waiting for sign-in", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "Still waiting", StopReason: domain.StopEndTurn},
		plan(completed), fakes.ScriptEntry{Text: "Done", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "Follow-up", StopReason: domain.StopEndTurn},
	)
	model := newGateModel(inner)
	broker := runtimeevent.NewBroker()
	defer broker.Close()
	c := NewController(ControllerConfig{Bootstrap: testBootstrap(store, model), Broker: broker, Approver: NewChannelApprover()})
	go c.Run(ctx)
	defer func() {
		shutdownCtx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		if err := c.Shutdown(shutdownCtx); err != nil {
			t.Errorf("shutdown: %v", err)
		}
	}()
	if err := c.NewSession(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := c.SubmitPrompt(ctx, "verify the draft"); err != nil {
		t.Fatal(err)
	}
	select {
	case <-model.started:
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	if _, err := c.SubmitFollowup(ctx, domain.ResumeTaskCommand); err == nil {
		t.Fatal("a busy turn accepted a queued resume")
	}
	steer, err := c.SubmitPrompt(ctx, "queued steer")
	if err != nil || !steer.Steered {
		t.Fatalf("steer = %+v, %v", steer, err)
	}
	followup, err := c.SubmitFollowup(ctx, "queued follow-up")
	if err != nil || !followup.Followup {
		t.Fatalf("follow-up = %+v, %v", followup, err)
	}
	model.Open()
	assertParked := func(turns, calls int) {
		t.Helper()
		waitForCalls(t, inner, calls)
		waitForIdle(t, c)
		snap, err := c.RequestSnapshot(ctx)
		if err != nil {
			t.Fatal(err)
		}
		wantIDs := []domain.MessageID{steer.QueueID, followup.QueueID}
		if snap.TurnCount != turns || snap.Plan == nil || snap.Plan.FirstBlocked() == nil ||
			!slices.Equal(queuedPromptIDs(snap.PendingPrompts), wantIDs) || len(inner.Calls()) != calls {
			t.Fatalf("expected parked prompts and a blocked plan after turn %d, got turns=%d pending=%+v plan=%+v calls=%d", turns, snap.TurnCount, snap.PendingPrompts, snap.Plan, len(inner.Calls()))
		}
	}
	assertParked(1, 2)
	if _, err := c.SubmitPrompt(ctx, "does the login status prove it worked?"); err != nil {
		t.Fatal(err)
	}
	assertParked(2, 3)
	if _, err := c.SubmitPrompt(ctx, domain.ResumeTaskCommand); err != nil {
		t.Fatal(err)
	}
	waitForCalls(t, inner, 6)
	waitForIdle(t, c)
	calls := inner.Calls()
	if slices.Contains(userTexts(calls[3].Messages), "queued steer") || !slices.Contains(userTexts(calls[4].Messages), "queued steer") ||
		!slices.Contains(userTexts(calls[5].Messages), "queued follow-up") {
		t.Fatal("queued prompts did not resume at their respective boundaries after the blocker cleared")
	}
}

// TestControllerFollowupWaitsForTurnBoundary pins next-turn delivery
// (deepseek-harness followup semantics): a followup queued while busy is
// NOT injected into the running turn; it relays as its own prompt once
// the turn ends, one per boundary, in FIFO order.
func TestControllerFollowupWaitsForTurnBoundary(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	inner := fakes.NewFakeModel(
		fakes.ScriptEntry{Text: "first", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "second", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "third", StopReason: domain.StopEndTurn},
	)
	model := newGateModel(inner)
	controller := NewController(ControllerConfig{
		Bootstrap: testBootstrap(store, model),
		Broker:    runtimeevent.NewBroker(),
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	if _, err := controller.SubmitPrompt(ctx, "one"); err != nil {
		t.Fatalf("SubmitPrompt(one): %v", err)
	}
	<-model.started // the first model call is in flight: the turn is busy

	res, err := controller.SubmitFollowup(ctx, "two")
	if err != nil {
		t.Fatalf("SubmitFollowup(two): %v", err)
	}
	if !res.Followup || res.Steered || res.QueueLen != 1 {
		t.Fatalf("SubmitResult = %+v, want followup with queue length 1", res)
	}
	if res, err = controller.SubmitFollowup(ctx, "three"); err != nil {
		t.Fatalf("SubmitFollowup(three): %v", err)
	} else if res.QueueLen != 2 {
		t.Fatalf("SubmitResult = %+v, want queue length 2", res)
	}
	snapshot, err := controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if !slices.Equal(snapshot.PendingFollowups, []string{"two", "three"}) {
		t.Fatalf("PendingFollowups = %v, want [two three]", snapshot.PendingFollowups)
	}
	if len(snapshot.PendingSteers) != 0 {
		t.Fatalf("PendingSteers = %v, want empty (followups are not steers)", snapshot.PendingSteers)
	}

	// Release the turn. The followups must NOT join turn 1's context;
	// each relays as its own prompt at a turn boundary, in order.
	model.Open()
	waitForCalls(t, inner, 3)
	waitForIdle(t, controller)

	calls := inner.Calls()
	if got := userTexts(calls[0].Messages); slices.Contains(got, "two") || slices.Contains(got, "three") {
		t.Fatalf("turn 1 user messages = %v, must not contain the queued followups", got)
	}
	if got, want := userTexts(calls[1].Messages), []string{"one", "two"}; !slices.Equal(got, want) {
		t.Fatalf("turn 2 user messages = %v, want %v (first followup relayed alone)", got, want)
	}
	if got := userTexts(calls[2].Messages); !slices.Contains(got, "three") {
		t.Fatalf("turn 3 user messages = %v, want one containing %q", got, "three")
	}

	snapshot, err = controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if len(snapshot.PendingFollowups) != 0 {
		t.Fatalf("PendingFollowups after relays = %v, want empty", snapshot.PendingFollowups)
	}
}

// slowModel delays each Stream call so the turn stays alive long enough
// for concurrent commands to overlap the turn goroutine, while still
// respecting cancellation.
type slowModel struct {
	inner *fakes.FakeModel
	delay time.Duration
}

func (m *slowModel) Stream(ctx context.Context, req domain.ModelRequest) (domain.ModelStream, error) {
	timer := time.NewTimer(m.delay)
	defer timer.Stop()
	select {
	case <-timer.C:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	return m.inner.Stream(ctx, req)
}

// Regression (REVIEW H3): runTurn writes c.runID under c.mu in the turn
// goroutine, while handleSteer/handleCancelTurn used to read it without the
// lock when publishing ephemeral events. Run with -race: the unsynchronized
// pair is flagged.
func TestControllerPublishPathsDoNotRaceRunID(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	script := make([]fakes.ScriptEntry, 64)
	for i := range script {
		script[i] = fakes.ScriptEntry{Text: "ok", StopReason: domain.StopEndTurn}
	}
	model := &slowModel{inner: fakes.NewFakeModel(script...), delay: 10 * time.Millisecond}
	bootstrap := testBootstrap(store, model)
	controller := NewController(ControllerConfig{
		Bootstrap: bootstrap,
		Broker:    runtimeevent.NewBroker(),
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	for i := 0; i < 30; i++ {
		if _, err := controller.SubmitPrompt(ctx, "question"); err != nil {
			t.Fatalf("SubmitPrompt #%d: %v", i, err)
		}
		// Spam steers and a cancel while the turn goroutine starts up and
		// publishes; each publish path used to read c.runID unsynchronized.
		for j := 0; j < 8; j++ {
			_, _ = controller.SubmitPrompt(ctx, "steer")
			time.Sleep(time.Millisecond)
		}
		_, _ = controller.StopTurn(ctx, domain.TurnID{}, true)
		waitForIdle(t, controller)
	}
}

// TestControllerSteerCellFullRejects checks the soft capacity: busy
// submissions past SteerCellCapacity are rejected so the UI can restore
// the draft.
func TestControllerSteerCellFullRejects(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	inner := fakes.NewFakeModel(fakes.ScriptEntry{Text: "answer", StopReason: domain.StopEndTurn})
	model := newGateModel(inner)
	controller := NewController(ControllerConfig{
		Bootstrap: testBootstrap(store, model),
		Broker:    runtimeevent.NewBroker(),
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	if _, err := controller.SubmitPrompt(ctx, "one"); err != nil {
		t.Fatalf("SubmitPrompt(one): %v", err)
	}
	<-model.started

	for i := range agent.SteerCellCapacity {
		if _, err := controller.SubmitPrompt(ctx, fmt.Sprintf("queued %d", i)); err != nil {
			t.Fatalf("SubmitPrompt #%d: %v", i, err)
		}
	}
	if _, err := controller.SubmitPrompt(ctx, "overflow"); err == nil {
		t.Fatal("SubmitPrompt past capacity should fail")
	}

	if err := controller.CancelTurn(ctx); err != nil {
		t.Fatalf("CancelTurn: %v", err)
	}
	model.Open()
	waitForIdle(t, controller)
}

// waitForCalls blocks until the fake model has received at least n
// requests (relay turns reach the model asynchronously via cmdCh).
func waitForCalls(t *testing.T, model *fakes.FakeModel, n int) {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if len(model.Calls()) >= n {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatalf("model calls = %d, want >= %d", len(model.Calls()), n)
}

func waitForIdle(t *testing.T, controller *Controller) {
	t.Helper()
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		if controller.State() == ControllerStateIdle {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatalf("controller state = %q, want idle", controller.State())
}

func messageText(message domain.Message) string {
	for _, part := range message.Parts {
		if part.Kind == domain.PartText {
			return part.Text
		}
	}
	return ""
}

func TestToolCallTargetPrefersWritePaths(t *testing.T) {
	if got := toolCallTarget(toolCallAuditDTO{WritePaths: []string{"w.go"}, ReadPaths: []string{"r.go"}}, nil); got != "w.go" {
		t.Fatalf("target = %q, want write path", got)
	}
	if got := toolCallTarget(toolCallAuditDTO{ReadPaths: []string{"r.go"}}, nil); got != "r.go" {
		t.Fatalf("target = %q, want read path", got)
	}
	if got := toolCallTarget(toolCallAuditDTO{ApprovalDesc: "run: go test ./..."}, nil); got != "run: go test ./..." {
		t.Fatalf("target = %q, want approval description", got)
	}
	if got := toolCallTarget(toolCallAuditDTO{}, nil); got != "" {
		t.Fatalf("target = %q, want empty", got)
	}
	// run_cmd always has workspace-root read/write paths; the display
	// target is the command string from the call arguments.
	if got := toolCallTarget(toolCallAuditDTO{
		Tool:       "run_cmd",
		WritePaths: []string{"/workspace"},
		ReadPaths:  []string{"/workspace"},
	}, json.RawMessage(`{"command":"go test ./...","working_dir":"."}`)); got != "go test ./..." {
		t.Fatalf("run_cmd target = %q, want the command string", got)
	}
	// Without arguments (pending-args cap overflow), fall back to the
	// approval description.
	if got := toolCallTarget(toolCallAuditDTO{
		Tool:         "run_cmd",
		WritePaths:   []string{"/workspace"},
		ReadPaths:    []string{"/workspace"},
		ApprovalDesc: "Run 'go' 'test' './...'; env[none]; cwd='.'; timeout=120000ms; network=loopback-only; args_hash=abc",
	}, nil); got != "Run 'go' 'test' './...'; env[none]; cwd='.'; timeout=120000ms; network=loopback-only; args_hash=abc" {
		t.Fatalf("run_cmd target = %q, want approval description fallback", got)
	}
}

func TestToolResultPreviewExtractsAndBounds(t *testing.T) {
	callID := domain.NewToolCallID()
	msg := domain.Message{
		ID: domain.NewMessageID(), Role: domain.RoleAssistant,
		Parts: []domain.ContentPart{{
			Kind: domain.PartToolResult,
			ToolResult: &domain.ToolResult{
				CallID:  callID,
				Status:  domain.ToolStatusSuccess,
				Content: []domain.ContentPart{{Kind: domain.PartText, Text: "line1\nline2"}},
			},
		}},
	}
	gotID, display := toolResultPreview(msg)
	if gotID != callID {
		t.Fatalf("call ID = %v, want %v", gotID, callID)
	}
	if display.preview != "line1\nline2" {
		t.Fatalf("preview = %q, want joined text", display.preview)
	}
	if len(display.artifacts) != 0 {
		t.Fatalf("artifacts = %v, want none for a text-only result", display.artifacts)
	}

	// A result carrying an artifact reference surfaces it for live rendering.
	ref := domain.ArtifactRef{ID: domain.NewArtifactID(), Size: 42}
	artMsg := domain.Message{
		ID: domain.NewMessageID(), Role: domain.RoleAssistant,
		Parts: []domain.ContentPart{{
			Kind: domain.PartToolResult,
			ToolResult: &domain.ToolResult{
				CallID: callID,
				Status: domain.ToolStatusSuccess,
				Content: []domain.ContentPart{
					{Kind: domain.PartText, Text: "header"},
					{Kind: domain.PartArtifact, Artifact: &ref},
				},
			},
		}},
	}
	gotID, display = toolResultPreview(artMsg)
	if gotID != callID || !slices.Equal(display.artifacts, []domain.ArtifactRef{ref}) || display.imageReference != "" {
		t.Fatalf("legacy artifact extraction: call ID = %v, artifacts = %v, image reference = %q; want %v, [%v], no image reference",
			gotID, display.artifacts, display.imageReference, callID, ref)
	}

	// Model-only artifacts (view_image) stay out of the live display channel:
	// clients render the text header as the audit reference, never the image.
	modelOnlyMsg := domain.Message{
		ID: domain.NewMessageID(), Role: domain.RoleAssistant,
		Parts: []domain.ContentPart{{
			Kind: domain.PartToolResult,
			ToolResult: &domain.ToolResult{
				CallID: callID,
				Status: domain.ToolStatusSuccess,
				Content: []domain.ContentPart{
					{Kind: domain.PartText, Text: "image: shot.png · image/png"},
					{Kind: domain.PartArtifact, Artifact: &ref, ModelOnly: true},
				},
			},
		}},
	}
	if _, display := toolResultPreview(modelOnlyMsg); len(display.artifacts) != 0 || display.imageReference != "" {
		t.Fatalf("model-only artifacts surfaced for display: %+v", display)
	}

	errMsg := domain.Message{
		ID: domain.NewMessageID(), Role: domain.RoleAssistant,
		Parts: []domain.ContentPart{{
			Kind: domain.PartToolResult,
			ToolResult: &domain.ToolResult{
				CallID: callID,
				Status: domain.ToolStatusError,
				Error:  &domain.ToolError{Code: "x", Message: "boom"},
			},
		}},
	}
	if _, display := toolResultPreview(errMsg); display.preview != "boom" {
		t.Fatalf("error preview = %q, want error message", display.preview)
	}
}

func TestBoundPreviewLinesTruncates(t *testing.T) {
	if got := boundPreviewLines("a\nb\nc\nd", 2, 100); got != "a\nb\n…" {
		t.Fatalf("line-bounded preview = %q", got)
	}
	if got := boundPreviewLines("abcdefgh", 10, 3); got != "abc\n…" {
		t.Fatalf("byte-bounded preview = %q", got)
	}
	if got := boundPreviewLines("  \n", 10, 10); got != "" {
		t.Fatalf("blank preview = %q, want empty", got)
	}
}

func TestControllerSetModel(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	controller := NewController(ControllerConfig{
		Bootstrap: testBootstrap(store, fakes.NewFakeModel()),
		Broker:    runtimeevent.NewBroker(),
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	// The bootstrap default is in effect before any switch.
	snapshot, err := controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if snapshot.ModelName != "test-model" || snapshot.ProviderName != "test" {
		t.Fatalf("snapshot = %q/%q, want bootstrap default", snapshot.ProviderName, snapshot.ModelName)
	}
	if snapshot.ContextWindow != 128000 {
		t.Fatalf("snapshot.ContextWindow = %d, want 128000", snapshot.ContextWindow)
	}

	result, err := controller.SetModel(ctx, "new-model")
	if err != nil {
		t.Fatalf("SetModel: %v", err)
	}
	if result.Prev != (config.ProviderModelRef{Provider: "test", Model: "test-model"}) {
		t.Fatalf("SetModel prev = %+v", result.Prev)
	}
	if result.Meta.ContextWindow != 64000 {
		t.Fatalf("SetModel meta.ContextWindow = %d, want 64000", result.Meta.ContextWindow)
	}
	snapshot, err = controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if snapshot.ModelName != "new-model" || snapshot.ContextWindow != 64000 {
		t.Fatalf("snapshot = %q (ctx %d), want new-model/64000", snapshot.ModelName, snapshot.ContextWindow)
	}

	result, err = controller.SetModel(ctx, "test/third-model")
	if err != nil {
		t.Fatalf("SetModel(second): %v", err)
	}
	if result.Prev.Model != "new-model" {
		t.Fatalf("SetModel(second) prev = %+v, want new-model", result.Prev)
	}

	// Unknown references are rejected and keep the current model.
	if _, err := controller.SetModel(ctx, "   "); err == nil {
		t.Fatal("SetModel with blank ref should fail")
	}
	if _, err := controller.SetModel(ctx, "nosuch-model"); err == nil {
		t.Fatal("SetModel with unknown model should fail")
	}
	snapshot, err = controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if snapshot.ModelName != "third-model" {
		t.Fatalf("ModelName = %q, want third-model after rejected switch", snapshot.ModelName)
	}
}

func TestControllerSetModelAppliesFromNextTurn(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	model := fakes.NewFakeModel(
		fakes.ScriptEntry{Text: "first answer", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "second answer", StopReason: domain.StopEndTurn},
	)
	controller := NewController(ControllerConfig{
		Bootstrap: testBootstrap(store, model),
		Broker:    runtimeevent.NewBroker(),
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	if _, err := controller.SubmitPrompt(ctx, "one"); err != nil {
		t.Fatalf("SubmitPrompt(one): %v", err)
	}
	waitForIdle(t, controller)

	if _, err := controller.SetModel(ctx, "new-model"); err != nil {
		t.Fatalf("SetModel: %v", err)
	}
	if _, err := controller.SubmitPrompt(ctx, "two"); err != nil {
		t.Fatalf("SubmitPrompt(two): %v", err)
	}
	waitForIdle(t, controller)

	calls := model.Calls()
	if len(calls) != 2 {
		t.Fatalf("model calls = %d, want 2", len(calls))
	}
	if calls[0].ModelName != "test-model" {
		t.Errorf("turn 1 model = %q, want test-model", calls[0].ModelName)
	}
	if calls[1].ModelName != "new-model" {
		t.Errorf("turn 2 model = %q, want new-model", calls[1].ModelName)
	}
}

func assertReasoningSnapshot(t *testing.T, snap Snapshot, model, effort string, overridden bool, fallback domain.ReasoningEffort) {
	t.Helper()
	if got := snap.ProviderName + "/" + snap.ModelName; got != model {
		t.Errorf("snapshot model = %q, want %q", got, model)
	}
	if snap.ReasoningEffort != effort || snap.ReasoningOverridden != overridden || snap.ReasoningFallbackFrom != fallback {
		t.Errorf("%s snapshot reasoning = %q (overridden=%v, fallback=%q), want %q (overridden=%v, fallback=%q)",
			model, snap.ReasoningEffort, snap.ReasoningOverridden, snap.ReasoningFallbackFrom, effort, overridden, fallback)
	}
}

// The live event and acknowledgement must describe the same setting, so a
// second frontend can observe the change without requesting a snapshot.
func waitReasoningChanged(t *testing.T, events <-chan runtimeevent.RuntimeEvent, id domain.SessionID, result SetReasoningResult) {
	t.Helper()
	for {
		evt := nextEvent(t, events)
		if evt.Kind != runtimeevent.KindReasoningChanged {
			continue
		}
		if !evt.Durable || evt.SessionID != id || evt.Sequence != result.EventSeq {
			t.Fatalf("reasoning.changed durable=%v session=%s seq=%d, want durable session=%s seq=%d",
				evt.Durable, evt.SessionID, evt.Sequence, id, result.EventSeq)
		}
		var got runtimeevent.ReasoningChangedPayload
		if err := json.Unmarshal(evt.Payload, &got); err != nil {
			t.Fatalf("unmarshal reasoning.changed payload: %v", err)
		}
		want := runtimeevent.ReasoningChangedPayload{
			Effective: result.Effective, Overridden: result.Overridden, FallbackFrom: result.FallbackFrom, Model: result.Model,
		}
		if !reflect.DeepEqual(got, want) {
			t.Errorf("reasoning.changed payload = %s, want %+v for model %+v", evt.Payload, want, want.Model)
		}
		return
	}
}

func TestControllerSetReasoning(t *testing.T) {
	ctx := t.Context()
	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	model := fakes.NewFakeModel(
		fakes.ScriptEntry{Text: "plain answer", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "reasoned answer", StopReason: domain.StopEndTurn},
	)
	bootstrap := testBootstrap(store, model)
	models := bootstrap.Resolved().Providers[0].Models
	models[0].Reasoning = config.Reasoning{Effort: "medium"}
	models[1].ReasoningLevels = []domain.ReasoningEffort{"off"}
	broker := runtimeevent.NewBroker()
	defer broker.Close()
	events, unsubscribe := broker.Subscribe()
	defer unsubscribe()
	controller := NewController(ControllerConfig{
		Bootstrap: bootstrap,
		Broker:    broker,
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())
	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}

	snapshot := func() Snapshot {
		t.Helper()
		snap, err := controller.RequestSnapshot(ctx)
		if err != nil {
			t.Fatalf("RequestSnapshot: %v", err)
		}
		return snap
	}
	assertChange := func(result SetReasoningResult, model string, effort domain.ReasoningEffort, overridden bool, fallback domain.ReasoningEffort) {
		t.Helper()
		if result.Effective != (domain.ReasoningSpec{Effort: effort}) || result.Overridden != overridden || result.FallbackFrom != fallback {
			t.Fatalf("%s acknowledgement = %+v, want %q (overridden=%v, fallback=%q)", model, result, effort, overridden, fallback)
		}
		snap := snapshot()
		assertReasoningSnapshot(t, snap, "test/"+model, string(effort), overridden, fallback)
		if result.Model == nil || result.Model.Provider != "test" || result.Model.Name != model ||
			result.Model.ContextWindow != snap.ContextWindow || !reflect.DeepEqual(result.Model.Window, snap.Window) ||
			result.Model.Reasoning == nil || !reflect.DeepEqual(result.Model.Reasoning, snap.ReasoningOptions) {
			t.Fatalf("acknowledgement model = %+v, want test/%s with snapshot window %+v and reasoning %+v", result.Model, model, snap.Window, snap.ReasoningOptions)
		}
		if result.EventSeq == 0 || snap.ModelSettingsSeq == nil || *snap.ModelSettingsSeq != result.EventSeq {
			t.Fatalf("acknowledgement seq = %d, snapshot settings seq = %v; want the same nonzero sequence", result.EventSeq, snap.ModelSettingsSeq)
		}
		waitReasoningChanged(t, events, snap.SessionID, result)
	}
	setReasoning := func(arg string) SetReasoningResult {
		t.Helper()
		result, err := controller.SetReasoning(ctx, arg)
		if err != nil {
			t.Fatalf("SetReasoning(%q): %v", arg, err)
		}
		return result
	}
	setModel := func(name string) SetReasoningResult {
		t.Helper()
		result, err := controller.SetModel(ctx, name)
		if err != nil {
			t.Fatalf("SetModel(%q): %v", name, err)
		}
		return result.Reasoning
	}
	submit := func(prompt string) {
		t.Helper()
		if _, err := controller.SubmitPrompt(ctx, prompt); err != nil {
			t.Fatalf("SubmitPrompt(%q): %v", prompt, err)
		}
		waitForIdle(t, controller)
	}

	assertReasoningSnapshot(t, snapshot(), "test/test-model", "medium", false, "")
	assertChange(setReasoning("high"), "test-model", "high", true, "")
	assertChange(setModel("new-model"), "new-model", "off", false, "high")

	seq := broker.Sequence()
	for _, arg := range []string{"high", "auto", "extreme"} {
		_, err := controller.SetReasoning(ctx, arg)
		if invalid, ok := errors.AsType[*domain.AgentError](err); !ok || invalid.Code != domain.ErrInvalidInput {
			t.Fatalf("SetReasoning(%q) = %v, want invalid_input", arg, err)
		}
		assertReasoningSnapshot(t, snapshot(), "test/new-model", "off", false, "high")
		if got := broker.Sequence(); got != seq {
			t.Errorf("SetReasoning(%q) published an event: sequence %d -> %d", arg, seq, got)
		}
	}

	// The effective value must also reach the next model request, not just
	// the projections. Switching back reactivates the saved override.
	submit("first question")
	assertChange(setModel("test-model"), "test-model", "high", true, "")
	submit("second question")
	calls := model.Calls()
	if len(calls) != 2 {
		t.Fatalf("model calls = %d, want 2", len(calls))
	}
	for i, want := range []struct {
		model  string
		effort domain.ReasoningEffort
	}{{"new-model", "off"}, {"test-model", "high"}} {
		if got := calls[i]; got.ModelName != want.model || got.Reasoning.Effort != want.effort {
			t.Errorf("call %d = %s/%+v, want model=%s effort=%q", i+1, got.ModelName, got.Reasoning, want.model, want.effort)
		}
	}

	// Clearing the override on a model with no configured dial projects auto.
	assertChange(setModel("third-model"), "third-model", "high", true, "")
	assertChange(setReasoning("default"), "third-model", "auto", false, "")
}

func TestControllerRequestCompaction(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	model := fakes.NewFakeModel(
		fakes.ScriptEntry{Text: "answer", StopReason: domain.StopEndTurn},
	)
	controller := NewController(ControllerConfig{
		Bootstrap: testBootstrap(store, model),
		Broker:    runtimeevent.NewBroker(),
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	// First request schedules; a duplicate only reports the pending state.
	result, err := controller.RequestCompaction(ctx)
	if err != nil {
		t.Fatalf("RequestCompaction: %v", err)
	}
	if result.AlreadyPending {
		t.Fatal("first request should not report AlreadyPending")
	}
	result, err = controller.RequestCompaction(ctx)
	if err != nil {
		t.Fatalf("RequestCompaction(duplicate): %v", err)
	}
	if !result.AlreadyPending {
		t.Fatal("duplicate request should report AlreadyPending")
	}

	// A pending request belongs to its transcript: starting a new session
	// drops it instead of compacting the wrong one.
	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	result, err = controller.RequestCompaction(ctx)
	if err != nil {
		t.Fatalf("RequestCompaction(after new session): %v", err)
	}
	if result.AlreadyPending {
		t.Fatal("the pending flag must not leak into the new session")
	}

	// The next turn consumes the one-shot flag: scheduling starts over.
	if _, err := controller.SubmitPrompt(ctx, "question"); err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	waitForIdle(t, controller)

	result, err = controller.RequestCompaction(ctx)
	if err != nil {
		t.Fatalf("RequestCompaction(after turn): %v", err)
	}
	if result.AlreadyPending {
		t.Fatal("the flag must have been consumed by the completed turn")
	}
}

func TestControllerAnswerQuestion(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	questioner := NewChannelQuestioner(nil)
	bootstrap := testBootstrap(store, fakes.NewFakeModel())
	controller := NewController(ControllerConfig{
		Bootstrap:  bootstrap,
		Broker:     runtimeevent.NewBroker(),
		Approver:   NewChannelApprover(),
		Questioner: questioner,
		Clock:      domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	// A real question is pending: the controller's answer unblocks it.
	question := domain.Question{Text: "pick one", Options: []domain.QuestionOption{{Label: "a"}, {Label: "b"}}}
	answerCh := make(chan domain.QuestionAnswer, 1)
	go func() {
		answer, _ := questioner.Ask(ctx, question)
		answerCh <- answer
	}()
	deadline := time.Now().Add(2 * time.Second)
	for len(questioner.PendingQuestions()) == 0 {
		if time.Now().After(deadline) {
			t.Fatal("question never became pending")
		}
		time.Sleep(5 * time.Millisecond)
	}
	pending := questioner.PendingQuestions()

	result, err := controller.AnswerQuestion(ctx, pending[0], domain.QuestionAnswer{Selected: []string{"b"}})
	if err != nil {
		t.Fatalf("AnswerQuestion: %v", err)
	}
	if !result.Resolved {
		t.Fatal("AnswerQuestion should resolve the pending question")
	}
	select {
	case answer := <-answerCh:
		if len(answer.Selected) != 1 || answer.Selected[0] != "b" {
			t.Fatalf("answer = %+v", answer)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Ask did not return after AnswerQuestion")
	}

	// Unknown or already-answered questions report Resolved=false.
	result, err = controller.AnswerQuestion(ctx, pending[0], domain.QuestionAnswer{Skipped: true})
	if err != nil {
		t.Fatalf("AnswerQuestion(stale): %v", err)
	}
	if result.Resolved {
		t.Fatal("stale question must not resolve twice")
	}
}

func TestControllerSetReasoningAppliesFromNextTurn(t *testing.T) {
	ctx := t.Context()
	model := fakes.NewFakeModel(
		fakes.ScriptEntry{Text: "first answer", StopReason: domain.StopEndTurn},
		fakes.ScriptEntry{Text: "second answer", StopReason: domain.StopEndTurn},
	)
	gate := newGateModel(model)
	svc, broker := newTestService(t, gate)
	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := svc.SubmitPrompt(ctx, h.ID, "one", nil, "", false); err != nil {
		t.Fatalf("SubmitPrompt(one): %v", err)
	}
	select {
	case <-gate.started:
	case <-time.After(2 * time.Second):
		t.Fatal("first turn did not start")
	}

	// Model deltas are not in the canonical transcript of an unfinished turn.
	delta := runtimeevent.ModelTextDeltaPayload{Delta: "partial first answer"}
	if err := broker.PublishEphemeral(h.ID, domain.RunID{}, 1, runtimeevent.KindModelTextDelta, delta); err != nil {
		t.Fatal(err)
	}
	deltaSeq := broker.Sequence()
	result, err := svc.SetReasoning(ctx, h.ID, "low")
	if err != nil {
		t.Fatalf("SetReasoning: %v", err)
	}
	snap, err := svc.Snapshot(ctx, h.ID)
	if err != nil {
		t.Fatal(err)
	}
	assertReasoningSnapshot(t, snap, "test/test-model", "low", true, "")
	if snap.State != ControllerStateRunning || snap.ModelSettingsSeq == nil ||
		*snap.ModelSettingsSeq != result.EventSeq || snap.EventSeq >= deltaSeq || deltaSeq >= result.EventSeq {
		t.Fatalf("running snapshot event cursor=%d, delta=%d, settings=%v, reply=%d",
			snap.EventSeq, deltaSeq, snap.ModelSettingsSeq, result.EventSeq)
	}
	events, err := svc.SubscribeEvents(ctx, h.ID, snap.EventSeq)
	if err != nil {
		t.Fatal(err)
	}
	for evt := nextEvent(t, events); ; evt = nextEvent(t, events) {
		if evt.Sequence >= deltaSeq {
			if evt.Sequence != deltaSeq || evt.Kind != runtimeevent.KindModelTextDelta {
				t.Fatalf("replay skipped the unfinished turn delta: %+v", evt)
			}
			break
		}
	}
	waitReasoningChanged(t, events, h.ID, result)

	gate.Open()
	waitForIdle(t, h.Controller)
	if _, _, err := svc.SubmitPrompt(ctx, h.ID, "two", nil, "", false); err != nil {
		t.Fatalf("SubmitPrompt(two): %v", err)
	}
	waitForIdle(t, h.Controller)

	calls := model.Calls()
	if len(calls) != 2 {
		t.Fatalf("model calls = %d, want 2", len(calls))
	}
	// No override: the model's unset effort falls to the auto policy,
	// which plans the turn's first call at high.
	if calls[0].Reasoning.Effort != domain.ReasoningEffortHigh {
		t.Errorf("turn 1 reasoning = %+v, want high (auto policy, no override yet)", calls[0].Reasoning)
	}
	if calls[1].Reasoning.Effort != domain.ReasoningEffortLow {
		t.Errorf("turn 2 reasoning = %+v, want low (override)", calls[1].Reasoning)
	}
}

// startPendingApproval registers a web_fetch approval request on approver,
// projects the matching approval card into the controller (as the
// publishing store would), and returns its binding once the slot is
// visible.
func startPendingApproval(t *testing.T, approver *ChannelApprover, controller *Controller, url, argsHash string) (ApprovalBinding, <-chan domain.Decision) {
	t.Helper()
	approvalID := domain.NewEventID()
	callID := domain.NewToolCallID()
	arguments := json.RawMessage(`{"url":` + strconv.Quote(url) + `}`)
	result := make(chan domain.Decision, 1)
	go func() {
		decision, _ := approver.RequestApproval(context.Background(), domain.ApprovalRequest{
			ID: approvalID,
			Call: domain.PreparedCall{
				Call:     domain.ToolCall{ID: callID, Name: "web_fetch", Arguments: arguments},
				ArgsHash: argsHash,
			},
		})
		result <- decision
	}()
	controller.mu.Lock()
	controller.pendingCards[approvalID] = runtimeevent.ApprovalRequestedPayload{
		ApprovalID: approvalID,
		CallID:     callID,
		ToolName:   "web_fetch",
		Source:     domain.ToolSourceBuiltin,
		ArgsHash:   argsHash,
		Arguments:  arguments,
	}
	controller.mu.Unlock()
	deadline := time.After(2 * time.Second)
	for {
		if _, ok := approver.PendingBinding(approvalID); ok {
			break
		}
		select {
		case <-deadline:
			t.Fatal("approval was not registered")
		default:
			time.Sleep(time.Millisecond)
		}
	}
	return ApprovalBinding{ApprovalID: approvalID, CallID: callID, ArgsHash: argsHash}, result
}

// forceAwaitingApproval puts the controller into awaiting_approval the way
// the publishing store would when a permission.requested event persists.
func forceAwaitingApproval(controller *Controller) {
	controller.mu.Lock()
	controller.state = ControllerStateAwaitingApproval
	controller.mu.Unlock()
}

// The approval card must preserve the facts emitted by Prepare and policy
// instead of re-deriving them from raw tool arguments.
func TestPublishingStoreApprovalPreservesActualRisk(t *testing.T) {
	ctx := t.Context()
	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	for _, tc := range []struct {
		name   string
		source domain.ToolSource
		risk   domain.RiskLevel
		args   json.RawMessage
	}{
		{"memory", domain.ToolSourceBuiltin, domain.R3, json.RawMessage(`{"action":"forget","id":"mem_test","revision":1}`)},
		{"memory", domain.ToolSourceBuiltin, domain.R2, json.RawMessage(`{"action":"forget","id":"mem_test","revision":1}`)},
		{"mcp__srv__mutate", domain.ToolSourceMCP, domain.R3, json.RawMessage(`{"command":"git push --force","path":"/outside/file"}`)},
		{"mcp__srv__mutate", domain.ToolSourceMCP, domain.R1, json.RawMessage(`{"command":"git push --force","path":"/outside/file"}`)},
	} {
		t.Run(fmt.Sprintf("%s/R%d", tc.name, tc.risk), func(t *testing.T) {
			broker := runtimeevent.NewBroker()
			t.Cleanup(broker.Close)
			b := testBootstrap(store, fakes.NewFakeModel())
			controller := NewController(ControllerConfig{Bootstrap: b, Broker: broker, Approver: NewChannelApprover(), Clock: domain.RealClock{}})
			callID, approvalID, sessionID := domain.NewToolCallID(), domain.NewEventID(), domain.NewSessionID()
			ps := &publishingStore{broker: broker, sessionID: sessionID, runID: domain.NewRunID(), clock: domain.RealClock{}, controller: controller, pendingArgs: map[domain.ToolCallID]json.RawMessage{callID: tc.args}}
			events, unsubscribe := broker.Subscribe()
			defer unsubscribe()
			const consequence = "changes state outside the workspace"
			raw, err := json.Marshal(toolCallAuditDTO{
				CallID: callID, Tool: tc.name, Source: tc.source, Risk: tc.risk,
				ApprovalDesc: "approve operation", Consequence: consequence,
			})
			if err != nil {
				t.Fatal(err)
			}
			ps.publishForEvent(sessionID, domain.Event{ID: approvalID, Type: domain.EventPermissionRequested, Payload: raw})
			controller.mu.Lock()
			card, ok := controller.pendingCards[approvalID]
			controller.mu.Unlock()
			if !ok || card.Risk != tc.risk || card.Source != tc.source || card.Consequence != consequence {
				t.Fatalf("pending card diverged from the audit event: %+v", card)
			}
			select {
			case event := <-events:
				if event.Kind != runtimeevent.KindApprovalRequested {
					t.Fatalf("unexpected frame: %s", event.Kind)
				}
				var broadcast runtimeevent.ApprovalRequestedPayload
				if err := json.Unmarshal(event.Payload, &broadcast); err != nil {
					t.Fatal(err)
				}
				if broadcast.Risk != card.Risk || broadcast.Source != card.Source || broadcast.Consequence != card.Consequence {
					t.Fatalf("broadcast diverged from pending card: %+v", broadcast)
				}
			case <-time.After(time.Second):
				t.Fatal("approval frame missing")
			}
		})
	}
}

// Regression: a permission.resolved domain event names its approval by the
// permission.requested event's ID in the PAYLOAD; the resolved event's own
// ID is a fresh, unrelated identifier. The publishing store must key every
// projection update by the payload's approval ID — keying by the resolved
// event's ID left zombie approval cards in snapshots (a session switch
// replayed every approval of the turn as still pending), pinned the
// session in awaiting_approval for the rest of the turn (the workspace
// badge overcounted), and broadcast an approval_id no frontend card
// matched.
func TestPublishingStoreApprovalResolvedKeysByApprovalID(t *testing.T) {
	store, err := session.OpenSQLiteStore(context.Background(), filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	broker := runtimeevent.NewBroker()
	defer broker.Close()
	controller := NewController(ControllerConfig{
		Bootstrap: testBootstrap(store, fakes.NewFakeModel()),
		Broker:    broker,
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	// The command loop is not started; the publishing store is driven
	// directly, so set the pre-approval run state by hand.
	controller.mu.Lock()
	controller.state = ControllerStateRunning
	controller.mu.Unlock()

	sessionID := domain.NewSessionID()
	ps := &publishingStore{
		broker:      broker,
		sessionID:   sessionID,
		runID:       domain.NewRunID(),
		clock:       domain.RealClock{},
		controller:  controller,
		pendingArgs: make(map[domain.ToolCallID]json.RawMessage),
	}
	events, unsubscribe := broker.Subscribe()
	defer unsubscribe()

	callID := domain.NewToolCallID()
	requestedID := domain.NewEventID()
	reqPayload, err := json.Marshal(toolCallAuditDTO{
		CallID: callID, Tool: "run_cmd", Risk: domain.R3, ArgsHash: "hash-1", ApprovalDesc: "run it",
	})
	if err != nil {
		t.Fatalf("marshal requested payload: %v", err)
	}
	ps.publishForEvent(sessionID, domain.Event{ID: requestedID, Type: domain.EventPermissionRequested, Payload: reqPayload})

	if got := controller.State(); got != ControllerStateAwaitingApproval {
		t.Fatalf("state after requested = %q, want awaiting_approval", got)
	}
	controller.mu.Lock()
	_, cardOK := controller.pendingCards[requestedID]
	// handleResolveApproval records the actor under the approval ID before
	// the loop persists the resolution.
	controller.approvalActors[requestedID] = "web"
	controller.mu.Unlock()
	if !cardOK {
		t.Fatal("requested event did not project a pending card")
	}

	// The resolved event gets its own fresh ID; the approval ID travels in
	// the payload (see agent.awaitApproval).
	resolvedID := domain.NewEventID()
	if resolvedID == requestedID {
		t.Fatal("test premise broken: resolved and requested IDs collide")
	}
	resPayload, err := json.Marshal(permissionResolvedDTO{
		ApprovalID: requestedID, CallID: callID, Decision: domain.DecisionAllow,
	})
	if err != nil {
		t.Fatalf("marshal resolved payload: %v", err)
	}
	ps.publishForEvent(sessionID, domain.Event{ID: resolvedID, Type: domain.EventPermissionResolved, Payload: resPayload})

	controller.mu.Lock()
	_, zombie := controller.pendingCards[requestedID]
	_, actorLeaked := controller.approvalActors[requestedID]
	state := controller.state
	controller.mu.Unlock()
	if zombie {
		t.Fatal("resolved approval card was not removed from the projection")
	}
	if actorLeaked {
		t.Fatal("approval actor was not consumed")
	}
	if state != ControllerStateRunning {
		t.Fatalf("state after last card resolved = %q, want running", state)
	}

	// The broadcast approval.resolved must carry the REQUESTED event's ID
	// (frontends key their cards by it) and the recorded actor.
	deadline := time.After(2 * time.Second)
	for {
		select {
		case evt := <-events:
			if evt.Kind != runtimeevent.KindApprovalResolved {
				continue
			}
			var payload runtimeevent.ApprovalResolvedPayload
			if err := json.Unmarshal(evt.Payload, &payload); err != nil {
				t.Fatalf("decode approval.resolved: %v", err)
			}
			if payload.ApprovalID != requestedID {
				t.Fatalf("broadcast approval_id = %s, want requested id %s", payload.ApprovalID, requestedID)
			}
			if payload.Actor != "web" {
				t.Fatalf("broadcast actor = %q, want web", payload.Actor)
			}
			return
		case <-deadline:
			t.Fatal("timed out waiting for approval.resolved frame")
		}
	}
}

// An allow applies to only the original request, even for an identical
// operation later in the same session.
func TestControllerResolveApprovalIsOneShot(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	approver := NewChannelApprover()
	controller := NewController(ControllerConfig{
		Bootstrap: testBootstrap(store, fakes.NewFakeModel()),
		Broker:    runtimeevent.NewBroker(),
		Approver:  approver,
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())
	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	forceAwaitingApproval(controller)

	binding, result := startPendingApproval(t, approver, controller, "https://example.com/a", "hash-a")
	if err := controller.ResolveApproval(ctx, binding, domain.DecisionAllow, ""); err != nil {
		t.Fatalf("ResolveApproval: %v", err)
	}
	select {
	case decision := <-result:
		if decision != domain.DecisionAllow {
			t.Fatalf("decision = %q, want allow", decision)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("pending approval was not resolved")
	}
	followUp, followUpResult := startPendingApproval(t, approver, controller, "https://example.com/a", "hash-a")
	if err := controller.ResolveApproval(ctx, binding, domain.DecisionAllow, ""); err == nil {
		t.Fatal("replayed approval was accepted")
	}
	if err := controller.ResolveApproval(ctx, followUp, domain.DecisionDeny, ""); err != nil {
		t.Fatalf("resolve follow-up: %v", err)
	}
	select {
	case decision := <-followUpResult:
		if decision != domain.DecisionDeny {
			t.Fatalf("follow-up decision = %q, want deny", decision)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("follow-up approval was not resolved")
	}
}

func TestControllerResolveApprovalMismatchedBindingLeavesRequestPending(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	approver := NewChannelApprover()
	controller := NewController(ControllerConfig{
		Bootstrap: testBootstrap(store, fakes.NewFakeModel()),
		Broker:    runtimeevent.NewBroker(),
		Approver:  approver,
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())
	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	forceAwaitingApproval(controller)

	binding, result := startPendingApproval(t, approver, controller, "https://example.com/a", "hash-a")
	tampered := binding
	tampered.ArgsHash = "tampered"
	if err := controller.ResolveApproval(ctx, tampered, domain.DecisionAllow, ""); err == nil {
		t.Fatal("mismatched binding was accepted")
	}
	if got := approver.PendingCount(); got != 1 {
		t.Fatalf("pending = %d, want 1 (the mismatched resolve must not consume the slot)", got)
	}

	// The genuine resolve still works afterwards.
	if err := controller.ResolveApproval(ctx, binding, domain.DecisionAllow, ""); err != nil {
		t.Fatalf("ResolveApproval: %v", err)
	}
	if decision := <-result; decision != domain.DecisionAllow {
		t.Fatalf("decision = %q, want allow", decision)
	}
}

// TestLastErrorFromEvents pins the resume-time rebuild of the failure
// projection: a request failure sticks across the timeline until a later
// successful response or a new run supersedes it.
func TestLastErrorFromEvents(t *testing.T) {
	sessionID := domain.NewSessionID()
	seq := int64(0)
	ev := func(typ domain.EventType, payload any) domain.Event {
		seq++
		var raw json.RawMessage
		if payload != nil {
			data, err := json.Marshal(payload)
			if err != nil {
				t.Fatalf("marshal payload: %v", err)
			}
			raw = data
		}
		return domain.Event{ID: domain.NewEventID(), Sequence: seq, SessionID: sessionID, Type: typ, Payload: raw}
	}
	failed := modelRequestFailedDTO{Stage: "start", Code: "rate_limited", Message: "HTTP 429 slow down"}

	if got := lastErrorFromEvents(nil); got != nil {
		t.Fatalf("empty timeline lastError = %+v, want nil", got)
	}
	// A terminal failure with no later recovery is projected.
	events := []domain.Event{
		ev(domain.EventRunCreated, nil),
		ev(domain.EventModelRequestFailed, failed),
		ev(domain.EventRunFailed, nil),
	}
	got := lastErrorFromEvents(events)
	if got == nil || got.Stage != "start" || got.Code != "rate_limited" || got.Message != "HTTP 429 slow down" {
		t.Fatalf("lastError = %+v, want the request failure", got)
	}
	// A successful response after the failure (a recovered retry) clears it.
	events = append(events, ev(domain.EventModelResponseCompleted, domain.MessageEventPayload{}))
	if got := lastErrorFromEvents(events); got != nil {
		t.Fatalf("lastError after recovery = %+v, want nil", got)
	}
	// A new turn supersedes the previous failure even without a response.
	events = []domain.Event{
		ev(domain.EventModelRequestFailed, failed),
		ev(domain.EventRunFailed, nil),
		ev(domain.EventRunCreated, nil),
	}
	if got := lastErrorFromEvents(events); got != nil {
		t.Fatalf("lastError after a new run = %+v, want nil", got)
	}
}

// TestLastErrorFromEventsProjectsOrphanedTurn: a log whose tail run
// never terminated (the process died mid-turn) projects an interruption
// notice instead of leaving the dead turn invisible; a genuine request
// failure still wins, and a terminal tail projects nothing.
func TestLastErrorFromEventsProjectsOrphanedTurn(t *testing.T) {
	sessionID := domain.NewSessionID()
	seq := int64(0)
	ev := func(typ domain.EventType, payload any) domain.Event {
		seq++
		var raw json.RawMessage
		if payload != nil {
			data, err := json.Marshal(payload)
			if err != nil {
				t.Fatalf("marshal payload: %v", err)
			}
			raw = data
		}
		return domain.Event{ID: domain.NewEventID(), Sequence: seq, SessionID: sessionID, Type: typ, Payload: raw}
	}
	created := func() domain.Event {
		return ev(domain.EventRunCreated, struct {
			RunID domain.RunID `json:"run_id"`
		}{RunID: domain.NewRunID()})
	}
	started := func() domain.Event {
		return ev(domain.EventModelRequestStarted, struct{}{})
	}

	// Crash mid-turn: the tail run never resolved.
	orphan := []domain.Event{created(), started()}
	got := lastErrorFromEvents(orphan)
	if got == nil || !strings.Contains(got.Message, "ended before completing") {
		t.Fatalf("orphan lastError = %+v, want the interruption notice", got)
	}

	// A terminal tail projects nothing.
	resolved := append(orphan, ev(domain.EventRunCompleted, struct{}{}))
	if got := lastErrorFromEvents(resolved); got != nil {
		t.Fatalf("resolved lastError = %+v, want nil", got)
	}

	// A genuine failure keeps its richer structured reason.
	failed := modelRequestFailedDTO{Stage: "start", Code: "quota_exhausted", Message: "HTTP 429 insufficient_quota"}
	withFailure := []domain.Event{created(), started(), ev(domain.EventModelRequestFailed, failed)}
	got = lastErrorFromEvents(withFailure)
	if got == nil || got.Code != "quota_exhausted" {
		t.Fatalf("failure lastError = %+v, want the quota_exhausted reason", got)
	}
}

// TestControllerSnapshotCarriesLastError pins the persistent-error
// contract: a turn that dies from a model failure leaves last_error in
// the snapshot (so a client switching sessions and back still sees the
// failure), and a later successful turn clears it.
func TestControllerSnapshotCarriesLastError(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	model := fakes.NewFakeModel(
		fakes.ScriptEntry{Error: "provider exploded: quota exhausted"},
		fakes.ScriptEntry{Text: "recovered answer", StopReason: domain.StopEndTurn},
	)
	controller := NewController(ControllerConfig{
		Bootstrap: testBootstrap(store, model),
		Broker:    runtimeevent.NewBroker(),
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(ctx)
	defer controller.Shutdown(context.Background())

	if err := controller.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	if _, err := controller.SubmitPrompt(ctx, "boom"); err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	waitForIdle(t, controller)

	snap, err := controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if snap.LastError == nil {
		t.Fatal("snapshot.last_error = nil after a failed turn, want the failure projected")
	}
	if snap.LastError.Stage != "start" || snap.LastError.Code != "internal" ||
		!strings.Contains(snap.LastError.Message, "quota exhausted") {
		t.Fatalf("snapshot.last_error = %+v, want stage=start code=internal with the provider message", snap.LastError)
	}

	// A successful follow-up turn clears the projection.
	if _, err := controller.SubmitPrompt(ctx, "again"); err != nil {
		t.Fatalf("SubmitPrompt(follow-up): %v", err)
	}
	waitForIdle(t, controller)
	snap, err = controller.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if snap.LastError != nil {
		t.Fatalf("snapshot.last_error = %+v after a successful turn, want nil", snap.LastError)
	}
}

// TestControllerShutdownAfterRunContextCancelIsNil locks the shutdown
// idempotency contract (the TestSessionServiceSubscribeAfterShutdownDrains
// flake): SessionService.Shutdown cancels the shared service context
// BEFORE shutting controllers down, so the controller's Run loop may exit
// via ctx.Done before the shutdown command is delivered. Shutdown must
// report success — the requested end state (a stopped controller)
// already holds.
func TestControllerShutdownAfterRunContextCancelIsNil(t *testing.T) {
	runCtx, cancel := context.WithCancel(context.Background())

	store, err := session.OpenSQLiteStore(context.Background(), filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	defer store.Close()

	controller := NewController(ControllerConfig{
		Bootstrap: testBootstrap(store, fakes.NewFakeModel()),
		Broker:    runtimeevent.NewBroker(),
		Approver:  NewChannelApprover(),
		Clock:     domain.RealClock{},
	})
	go controller.Run(runCtx)
	if err := controller.NewSession(context.Background()); err != nil {
		t.Fatalf("NewSession: %v", err)
	}

	// Cancel the Run context and wait for the loop to exit on its own —
	// the exact interleaving the service shutdown race produces.
	cancel()
	deadline := time.Now().Add(2 * time.Second)
	for controller.State() != ControllerStateClosed && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	if controller.State() != ControllerStateClosed {
		t.Fatalf("controller state = %q after Run context cancel, want closed", controller.State())
	}
	if err := controller.Shutdown(context.Background()); err != nil {
		t.Fatalf("Shutdown after Run context cancel = %v, want nil (idempotent close)", err)
	}
}

// The controller must stay in awaiting_approval until the LAST pending card
// resolves: a batch can hold several asks, and flipping back to running on
// the first resolved event makes the state gate reject the rest.
func TestControllerSetRunningWaitsForLastPendingCard(t *testing.T) {
	cardA, cardB := domain.NewEventID(), domain.NewEventID()
	controller := &Controller{
		state: ControllerStateAwaitingApproval,
		pendingCards: map[domain.EventID]runtimeevent.ApprovalRequestedPayload{
			cardA: {},
			cardB: {},
		},
	}

	// The persister deletes the card before calling SetRunning.
	delete(controller.pendingCards, cardA)
	controller.SetRunning()
	if controller.state != ControllerStateAwaitingApproval {
		t.Fatalf("state = %q with one card still pending, want awaiting_approval", controller.state)
	}

	delete(controller.pendingCards, cardB)
	controller.SetRunning()
	if controller.state != ControllerStateRunning {
		t.Fatalf("state = %q after the last card resolved, want running", controller.state)
	}
}
