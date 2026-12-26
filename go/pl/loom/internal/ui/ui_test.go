// Copyright (c) 2026 The Authors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.

package ui

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/charmbracelet/bubbles/spinner"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/lipgloss"
	"github.com/liubang/playground/go/pl/loom/internal/agent"
	"github.com/liubang/playground/go/pl/loom/internal/app"
	"github.com/liubang/playground/go/pl/loom/internal/client"
	"github.com/liubang/playground/go/pl/loom/internal/config"
	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/fakes"
	"github.com/liubang/playground/go/pl/loom/internal/process"
	"github.com/liubang/playground/go/pl/loom/internal/runtimeevent"
	"github.com/liubang/playground/go/pl/loom/internal/session"
)

// newTestController starts a real session service with an in-proc client
// bound to a fresh session. The bootstrap carries one fake provider with
// two models so /model switching works in tests.
func newTestController(t *testing.T) client.Client {
	t.Helper()
	return newTestRuntime(t, fakes.NewFakeModel(), fakes.NewFakeStore())
}

func newTestRuntime(t *testing.T, model domain.Model, store domain.SessionStore) client.Client {
	t.Helper()
	resolved := &config.ResolvedConfig{
		Providers: []config.ResolvedProvider{{
			Name:  "test",
			Model: model,
			Models: []config.Model{
				{Name: "model-a", ContextWindow: 128000},
				{Name: "model-b", ContextWindow: 64000},
			},
		}},
		Default: config.ProviderModelRef{Provider: "test", Model: "model-a"},
		Limits:  domain.DefaultLimits(),
		Context: domain.DefaultContextConfig(),
	}
	broker := runtimeevent.NewBroker()
	t.Cleanup(broker.Close)
	proc := &app.ProcessRuntime{
		Current: resolved.Default,
		Store:   store,
	}
	proc.SwapResolved(resolved)
	svc := app.NewSingletonWorkspaceService(&app.Bootstrap{
		ProcessRuntime: proc,
		Registry:       agent.NewToolRegistry(),
	}, broker, app.SessionServiceConfig{})
	t.Cleanup(func() { _ = svc.Shutdown(context.Background()) })
	ctrl := client.NewInProc(svc)
	if err := ctrl.NewSession(t.Context()); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for ctrl.State() != app.ControllerStateIdle {
		if time.Now().After(deadline) {
			t.Fatal("controller did not become idle")
		}
		time.Sleep(5 * time.Millisecond)
	}
	return ctrl
}

func mustPayload(t *testing.T, v any) json.RawMessage {
	t.Helper()
	payload, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return payload
}

func isQuitCmd(cmd tea.Cmd) bool {
	if cmd == nil {
		return false
	}
	_, ok := cmd().(tea.QuitMsg)
	return ok
}

func TestApplyRuntimeEventCoalescesDeltasByTurn(t *testing.T) {
	idx := NewBlockIndex()
	for _, delta := range []string{"hello", " world"} {
		payload := mustPayload(t, runtimeevent.ModelTextDeltaPayload{Delta: delta})
		ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Turn: 7, Kind: runtimeevent.KindModelTextDelta, Payload: payload})
	}
	if len(idx.Order) != 1 {
		t.Fatalf("block count = %d, want 1", len(idx.Order))
	}
	block, ok := idx.Get("stream-7-1")
	if !ok || block.Content != "hello world" {
		t.Fatalf("stream block = %#v, exists=%v", block, ok)
	}
}

// Each model response gets its own assistant block, so text, tool calls,
// and the final answer interleave chronologically (Claude Code style)
// instead of the final answer overwriting the lead-in text.
func TestStreamBlocksInterleaveWithToolCalls(t *testing.T) {
	idx := NewBlockIndex()
	delta1 := mustPayload(t, runtimeevent.ModelTextDeltaPayload{Delta: "我来查询天气，先抓取数据。"})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Turn: 1, Kind: runtimeevent.KindModelTextDelta, Payload: delta1})
	completed1 := mustPayload(t, runtimeevent.ModelResponseCompletedPayload{Text: "我来查询天气，先抓取数据。"})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Turn: 1, Kind: runtimeevent.KindModelResponseCompleted, Payload: completed1})

	callID := domain.NewToolCallID()
	prepared := mustPayload(t, runtimeevent.ToolPreparedPayload{CallID: callID, ToolName: "web_fetch", Risk: domain.R3, Target: "https://x"})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Turn: 1, Kind: runtimeevent.KindToolPrepared, Payload: prepared})

	delta2 := mustPayload(t, runtimeevent.ModelTextDeltaPayload{Delta: "北京未来一周天气如下：..."})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Turn: 1, Kind: runtimeevent.KindModelTextDelta, Payload: delta2})
	completed2 := mustPayload(t, runtimeevent.ModelResponseCompletedPayload{Text: "北京未来一周天气如下：..."})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Turn: 1, Kind: runtimeevent.KindModelResponseCompleted, Payload: completed2})

	if len(idx.Order) != 3 {
		t.Fatalf("block count = %d, want 3 (text, tool, text): %v", len(idx.Order), idx.Order)
	}
	leadIn := idx.ByID[idx.Order[0]]
	tool := idx.ByID[idx.Order[1]]
	answer := idx.ByID[idx.Order[2]]
	if leadIn.Kind != BlockKindAssistant || tool.Kind != BlockKindTool || answer.Kind != BlockKindAssistant {
		t.Fatalf("interleaving broken: %v", idx.Order)
	}
	if leadIn.Content != "我来查询天气，先抓取数据。" {
		t.Fatalf("lead-in text was overwritten by the final answer: %q", leadIn.Content)
	}
	if answer.Content != "北京未来一周天气如下：..." || leadIn.ID == answer.ID {
		t.Fatalf("final answer must be its own block: %q id=%q", answer.Content, answer.ID)
	}
}

func TestPendingUserBlockDisplaysImmediatelyAndIsConfirmed(t *testing.T) {
	idx := NewBlockIndex()
	id := idx.AddPendingUserBlock("first prompt")
	block, ok := idx.Get(id)
	if !ok || block.Content != "first prompt" || block.Status != "pending" {
		t.Fatalf("pending block = %#v, exists=%v", block, ok)
	}

	payload := mustPayload(t, runtimeevent.TurnStartedPayload{TurnIndex: 1, Prompt: "first prompt"})
	confirmedID := ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 1, Kind: runtimeevent.KindTurnStarted, Payload: payload})
	if confirmedID != id || len(idx.Order) != 1 {
		t.Fatalf("confirmed ID = %q, block count = %d", confirmedID, len(idx.Order))
	}
	if block.Status != "success" {
		t.Fatalf("confirmed block status = %q, want success", block.Status)
	}
}

func TestApplyRuntimeEventShowsCollapsibleReasoning(t *testing.T) {
	idx := NewBlockIndex()
	payload := mustPayload(t, runtimeevent.ModelReasoningDeltaPayload{Delta: "inspect the request"})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Turn: 7, Kind: runtimeevent.KindModelReasoningDelta, Payload: payload})

	block, ok := idx.Get("stream-7-1")
	if !ok || block.StreamReasoning != "inspect the request" {
		t.Fatalf("reasoning block = %#v, exists=%v", block, ok)
	}
	m := Model{theme: NoColorTheme()}
	if view := m.renderBlock(block); !strings.Contains(view, "Thinking... (click or Ctrl+R to expand)") {
		t.Fatalf("collapsed reasoning view = %q", view)
	}
	if !idx.ToggleLatestReasoning() {
		t.Fatal("ToggleLatestReasoning() = false")
	}
	if view := m.renderBlock(block); !strings.Contains(view, "Thinking:") || !strings.Contains(view, "inspect the request") {
		t.Fatalf("expanded reasoning view = %q", view)
	}
}

func TestApplyRuntimeEventShowsPreparingTool(t *testing.T) {
	idx := NewBlockIndex()
	payload := mustPayload(t, runtimeevent.ModelToolCallDeltaPayload{ToolName: "run_cmd", DeltaBytes: 12})

	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Turn: 7, Kind: runtimeevent.KindModelToolCallDelta, Payload: payload})
	block, ok := idx.Get("stream-7-1")
	if !ok {
		t.Fatal("missing streaming block")
	}
	if block.PreparingTool != "run_cmd" || block.Done {
		t.Fatalf("stream block = %#v", block)
	}

	view := Model{theme: NoColorTheme()}.renderBlock(block)
	if !strings.Contains(view, "Preparing tool: run_cmd...") {
		t.Fatalf("renderBlock() = %q", view)
	}
}

func TestLifecycleEventsDoNotSpamTranscript(t *testing.T) {
	idx := NewBlockIndex()
	if got := ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 1, Kind: runtimeevent.KindRunCancelRequested}); got != "" {
		t.Fatalf("cancel request produced block %q", got)
	}
	if got := ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 2, Kind: runtimeevent.KindRunCompleted}); got != "" {
		t.Fatalf("run completed produced block %q", got)
	}
	if len(idx.Order) != 0 {
		t.Fatalf("lifecycle events added blocks: %v", idx.Order)
	}
}

func TestRunCancelledMarksBlocksAndAddsSingleNotice(t *testing.T) {
	idx := NewBlockIndex()
	delta := mustPayload(t, runtimeevent.ModelTextDeltaPayload{Delta: "partial"})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 1, Turn: 3, Kind: runtimeevent.KindModelTextDelta, Payload: delta})

	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 2, Kind: runtimeevent.KindRunCancelled})
	stream, ok := idx.Get("stream-3-1")
	if !ok || !stream.Done || stream.Status != "cancelled" {
		t.Fatalf("stream block after cancel = %#v, exists=%v", stream, ok)
	}
	notice, ok := idx.Get("notice-2")
	if !ok || notice.Content != "Turn cancelled" || notice.Status != "cancelled" {
		t.Fatalf("cancel notice = %#v, exists=%v", notice, ok)
	}
}

func TestTurnFinishedWithErrorAddsNotice(t *testing.T) {
	idx := NewBlockIndex()
	payload := mustPayload(t, runtimeevent.TurnFinishedPayload{Error: "persist user message: disk full"})
	if got := ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 9, Kind: runtimeevent.KindTurnFinished, Payload: payload}); got != "notice-9" {
		t.Fatalf("turn finished error block = %q", got)
	}
	notice := idx.ByID["notice-9"]
	if notice.Status != "error" || !strings.Contains(notice.Content, "disk full") {
		t.Fatalf("error notice = %#v", notice)
	}

	// A clean finish adds nothing.
	if got := ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 10, Kind: runtimeevent.KindTurnFinished}); got != "" {
		t.Fatalf("clean turn finish produced block %q", got)
	}
}

func TestToolCompletedMergesErrorAndDuration(t *testing.T) {
	idx := NewBlockIndex()
	callID := domain.NewToolCallID()
	prepared := mustPayload(t, runtimeevent.ToolPreparedPayload{CallID: callID, ToolName: "run_cmd", Risk: domain.R2})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Kind: runtimeevent.KindToolPrepared, Payload: prepared})

	finishedAt := time.Date(2026, 7, 24, 12, 0, 0, 0, time.UTC)
	completed := mustPayload(t, runtimeevent.ToolCompletedPayload{
		CallID: callID, ToolName: "run_cmd", Status: domain.ToolStatusError,
		Error: "exit_code_1", DurationMs: 42, FinishedAt: finishedAt,
	})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Kind: runtimeevent.KindToolCompleted, Payload: completed})

	block, ok := idx.Get("tool-" + callID.String())
	if !ok {
		t.Fatal("missing tool block")
	}
	if block.Status != "error" {
		t.Fatalf("status = %q, want error", block.Status)
	}
	if !strings.Contains(block.Detail, "exit_code_1") || !strings.Contains(block.Detail, "42ms") {
		t.Fatalf("detail = %q, want error code and duration", block.Detail)
	}
	if !block.FinishedAt.Equal(finishedAt) {
		t.Fatalf("FinishedAt = %v, want %v", block.FinishedAt, finishedAt)
	}
}

func TestModelResponseCompletedCorrectsDraftWithCanonicalText(t *testing.T) {
	idx := NewBlockIndex()
	// Simulate a lost delta: the draft is missing the tail of the message.
	delta := mustPayload(t, runtimeevent.ModelTextDeltaPayload{Delta: "The answer is 4"})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 1, Turn: 1, Kind: runtimeevent.KindModelTextDelta, Payload: delta})

	completed := mustPayload(t, runtimeevent.ModelResponseCompletedPayload{Text: "The answer is 42."})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 2, Turn: 1, Kind: runtimeevent.KindModelResponseCompleted, Payload: completed})

	block, ok := idx.Get("stream-1-1")
	if !ok || !block.Done {
		t.Fatalf("stream block = %#v, exists=%v", block, ok)
	}
	if block.Content != "The answer is 42." {
		t.Fatalf("content = %q, want canonical correction", block.Content)
	}
}

func TestModelResponseCompletedCreatesBlockWhenAllDeltasLost(t *testing.T) {
	idx := NewBlockIndex()
	completed := mustPayload(t, runtimeevent.ModelResponseCompletedPayload{Text: "recovered from store"})
	if got := ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 5, Turn: 1, Kind: runtimeevent.KindModelResponseCompleted, Payload: completed}); got != "final-5" {
		t.Fatalf("final block ID = %q", got)
	}
	block, ok := idx.Get("final-5")
	if !ok || !block.Done || block.Content != "recovered from store" {
		t.Fatalf("final block = %#v, exists=%v", block, ok)
	}
}

func TestApplyRuntimeEventContextCompacted(t *testing.T) {
	idx := NewBlockIndex()
	payload := mustPayload(t, runtimeevent.ContextCompactedPayload{
		MaskedOutputs:   3,
		MaskedBytes:     48_000,
		EstTokensBefore: 182_000,
		EstTokensAfter:  41_000,
	})
	id := ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 7, Kind: runtimeevent.KindContextCompacted, Payload: payload})
	if id == "" {
		t.Fatal("expected a notice block for context compaction")
	}
	block, ok := idx.Get(id)
	if !ok || block.Kind != BlockKindNotice {
		t.Fatalf("block = %#v, want notice", block)
	}
	want := "Context compacted: ~182k → ~41k tokens (3 outputs externalized) — long sessions with repeated compactions can reduce accuracy; consider a fresh session for new topics"
	if block.Content != want {
		t.Fatalf("content = %q, want %q", block.Content, want)
	}
}

func TestApplyRuntimeEventBudgetNotice(t *testing.T) {
	idx := NewBlockIndex()
	payload := mustPayload(t, runtimeevent.BudgetNoticePayload{
		Text:   "run budget exhausted (wall_time); the model is wrapping up with a final summary",
		WrapUp: true, Dimension: "wall_time",
	})
	id := ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 9, Kind: runtimeevent.KindBudgetNotice, Payload: payload})
	if id == "" {
		t.Fatal("expected a notice block for the wrap-up notice")
	}
	block, ok := idx.Get(id)
	if !ok || block.Kind != BlockKindNotice {
		t.Fatalf("block = %#v, want notice", block)
	}
	if block.Status != "error" {
		t.Fatalf("wrap-up notice status = %q, want error", block.Status)
	}
	if !strings.Contains(block.Content, "wrapping up") {
		t.Fatalf("content = %q", block.Content)
	}
}

func TestPlanPanelRendersBlockedStep(t *testing.T) {
	m := Model{theme: NoColorTheme(), width: 100, plan: domain.Plan{Title: "Query", Items: []domain.PlanItem{
		{Goal: "draft", Status: domain.PlanItemCompleted},
		{Index: 1, Goal: "preflight", Status: domain.PlanItemBlocked, Blocker: "Sign in via the official client"},
	}}}
	panel := m.renderPlanPanel()
	if !strings.Contains(panel, "Waiting for user · Query · "+domain.ResumeTaskCommand) || !strings.Contains(panel, "! preflight — Sign in via the official client") {
		t.Fatalf("panel did not show the actionable blocker:\n%s", panel)
	}
}

func TestBlockedPlanSurvivesTurnAndSnapshot(t *testing.T) {
	m := NewModel(newTestController(t), "model", "/ws")
	blocked := domain.Plan{Title: "Query", Items: []domain.PlanItem{{Goal: "Preflight", Status: domain.PlanItemBlocked, Blocker: "Sign in"}}}
	updated, _ := m.handleSnapshot(snapshotMsg{snapshot: app.Snapshot{EventSeq: 10, Plan: &blocked}})
	m = updated.(Model)
	m, _ = m.handleRuntimeEvent(runtimeevent.RuntimeEvent{Sequence: 11, Kind: runtimeevent.KindTurnStarted})
	m, _ = m.handleRuntimeEvent(runtimeevent.RuntimeEvent{Sequence: 9, Kind: runtimeevent.KindPlanUpdated, Payload: mustPayload(t, domain.Plan{})})
	updated, _ = m.handleSnapshot(snapshotMsg{snapshot: app.Snapshot{EventSeq: 9}})
	m = updated.(Model)
	if got := m.plan.FirstBlocked(); got == nil || got.Blocker != "Sign in" {
		t.Fatalf("expected the restored plan to remain blocked, got %+v", m.plan)
	}
	updated, _ = m.handleSnapshot(snapshotMsg{snapshot: app.Snapshot{EventSeq: 12}})
	m = updated.(Model)
	if len(m.plan.Items) != 0 {
		t.Fatal("newer snapshot did not clear the plan")
	}
}

func TestPlanPanelRendersChecklistAndHides(t *testing.T) {
	m := Model{theme: NoColorTheme(), width: 100}
	m.plan = domain.Plan{Items: []domain.PlanItem{
		{Index: 0, Goal: "read code", Status: domain.PlanItemCompleted},
		{Index: 1, Goal: "implement feature", Status: domain.PlanItemInProgress},
		{Index: 2, Goal: "add tests", Status: domain.PlanItemPending},
	}}

	panel := m.renderPlanPanel()
	// The default glyph set is Nerd Font (see icons_test.go); the plain set
	// is covered below.
	for _, want := range []string{"\uf046 read code", "\uf0c8 implement feature", "\uf096 add tests"} {
		if !strings.Contains(panel, want) {
			t.Fatalf("panel missing %q:\n%s", want, panel)
		}
	}
	m.SetIcons(PlainIcons())
	plainPanel := m.renderPlanPanel()
	for _, want := range []string{"[x] read code", "[>] implement feature", "[ ] add tests"} {
		if !strings.Contains(plainPanel, want) {
			t.Fatalf("plain panel missing %q:\n%s", want, plainPanel)
		}
	}
	m.SetIcons(NerdIcons())
	// Without a plan title the title row falls back to the progress summary.
	if !strings.Contains(panel, "plan · 1/3 done") {
		t.Fatalf("title row must show the progress summary:\n%s", panel)
	}
	// Steps indent two columns under the title, the first row carries the
	// tree stub, and every mark glyph lands on the same column.
	if !strings.Contains(panel, "└ \uf046 read code") || !strings.Contains(panel, "\n  \uf0c8 implement feature") {
		t.Fatalf("steps must indent under the title:\n%s", panel)
	}
	// The panel has a trailing blank row (separator to the next element);
	// the leading blank is the global spacer row, not the panel's.
	if !strings.HasSuffix(panel, "\n") {
		t.Fatalf("panel must end with a trailing blank row: %q", panel)
	}
	if h := m.planPanelHeight(); h != 5 {
		t.Fatalf("planPanelHeight = %d, want 5 (title + 3 items + trailing blank)", h)
	}

	// A model-authored plan title replaces the progress summary — even while
	// the agent is busy (the title names the whole plan, not the activity).
	m.phase = "tools"
	m.activityLabel = "Reading plan.go"
	m.lastActivityAt = time.Now()
	m.plan.Title = "loom 架构梳理"
	titledPanel := m.renderPlanPanel()
	if !strings.Contains(titledPanel, "loom 架构梳理") {
		t.Fatalf("title row must carry the plan title:\n%s", titledPanel)
	}
	if strings.Contains(titledPanel, "plan · 1/3 done") || strings.Contains(titledPanel, "Reading plan.go") {
		t.Fatalf("title row must show only the plan title:\n%s", titledPanel)
	}

	// ctrl+t collapses the panel; the status bar segment keeps the progress.
	m.planHidden = true
	if panel := m.renderPlanPanel(); panel != "" {
		t.Fatalf("hidden panel rendered: %q", panel)
	}
	if h := m.planPanelHeight(); h != 0 {
		t.Fatalf("hidden planPanelHeight = %d, want 0", h)
	}
	bar := m.renderStatusBar()
	if !strings.Contains(bar, "plan:1/3") {
		t.Fatalf("status bar must keep plan progress while the panel is hidden: %q", bar)
	}
}

// Regression (REVIEW M14): every tea.Msg used to trigger a full
// transcript rebuild — keystrokes and spinner ticks included, each an
// O(transcript) string rebuild + viewport reset. Idle messages must not
// rebuild; block-mutating events still must.
func TestUpdateSkipsTranscriptRebuildWhenNothingChanged(t *testing.T) {
	m := NewModel(newTestController(t), "test-model", "/ws")

	updated, _ := m.Update(tea.WindowSizeMsg{Width: 100, Height: 30})
	m = updated.(Model)
	baseline := m.transcriptBuilds
	if baseline == 0 {
		t.Fatal("initial layout must build the transcript once")
	}

	// Keystrokes only touch the composer, never the transcript.
	for range 8 {
		updated, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'x'}})
		m = updated.(Model)
	}
	if m.transcriptBuilds != baseline {
		t.Fatalf("idle keystrokes rebuilt the transcript: builds = %d, want %d", m.transcriptBuilds, baseline)
	}

	// A runtime event that adds a block must still trigger a rebuild.
	updated, _ = m.Update(runtimeEventMsg{event: runtimeevent.RuntimeEvent{
		Kind:    runtimeevent.KindTurnStarted,
		Payload: []byte(`{"prompt":"hello"}`),
	}})
	m = updated.(Model)
	if m.transcriptBuilds <= baseline {
		t.Fatalf("block-mutating event did not rebuild: builds = %d, baseline %d", m.transcriptBuilds, baseline)
	}
}

// Regression (REVIEW M12a): the resubscribe counter never reset, so a
// long-lived session that recovered from three disconnects DAYS apart was
// locked out forever. A delivered event proves the stream is healthy and
// must re-arm the recovery budget.
func TestRuntimeEventResetsResubscribeBudget(t *testing.T) {
	m := NewModel(newTestController(t), "test-model", "/ws")
	m.resubscribes = maxEventResubscribes - 1

	updated, _ := m.handleRuntimeEvent(runtimeevent.RuntimeEvent{Kind: runtimeevent.KindTurnStarted})
	m = updated
	if m.resubscribes != 0 {
		t.Fatalf("resubscribes = %d, want 0 after a delivered event", m.resubscribes)
	}
}

// Regression (REVIEW M12b): resubscribing used to drop the unsubscribe
// handle, leaking every recovered broker subscription until process exit.
func TestHandleEventsClosedReleasesOldSubscription(t *testing.T) {
	m := NewModel(newTestController(t), "test-model", "/ws")
	released := 0
	m.unsubscribeEvents = func() { released++ }

	next, _ := m.handleEventsClosed(runtimeEventsClosedMsg{gen: m.eventsGen})
	if released != 1 {
		t.Fatalf("old subscription released %d times, want 1", released)
	}
	nm, ok := next.(Model)
	if !ok {
		t.Fatalf("handleEventsClosed returned %T, want Model", next)
	}
	if nm.unsubscribeEvents == nil {
		t.Fatal("new subscription's unsubscribe must be stored")
	}
	if nm.resubscribes != 1 {
		t.Fatalf("resubscribes = %d, want 1", nm.resubscribes)
	}
}

// Regression: a session switch cancels the old event subscription while
// its waitForEvent is still in flight; that close report used to be
// indistinguishable from a genuine stream loss, so the UI "recovered"
// from a self-inflicted close — killing the fresh subscription it had
// just installed — and the cascade burned the resubscribe budget until
// input locked with "Runtime event stream lost" on every /resume and
// /new. Close reports now carry the subscription generation, and stale
// ones must be ignored without touching the live subscription.
func TestStaleEventsClosedReportIsIgnored(t *testing.T) {
	m := NewModel(newTestController(t), "test-model", "/ws")
	released := 0
	m.adoptEvents(make(chan runtimeevent.RuntimeEvent), func() { released++ })

	// Every generation below the current one is stale; even a burst of
	// them must not consume the recovery budget or lock input.
	for range maxEventResubscribes + 2 {
		updated, cmd := m.Update(runtimeEventsClosedMsg{gen: m.eventsGen - 1})
		m = updated.(Model)
		if cmd != nil {
			t.Fatal("stale close scheduled a recovery command")
		}
	}
	if released != 0 {
		t.Fatalf("stale closes released the live subscription %d times", released)
	}
	if m.resubscribes != 0 || m.eventsDead {
		t.Fatalf("stale closes consumed recovery state: resubscribes = %d, eventsDead = %v",
			m.resubscribes, m.eventsDead)
	}

	// A close report for the CURRENT generation still recovers.
	updated, cmd := m.Update(runtimeEventsClosedMsg{gen: m.eventsGen})
	m = updated.(Model)
	if released != 1 {
		t.Fatalf("current close released %d subscriptions, want 1", released)
	}
	if m.resubscribes != 1 {
		t.Fatalf("resubscribes = %d, want 1", m.resubscribes)
	}
	if cmd == nil {
		t.Fatal("current close must schedule recovery")
	}
}

func TestReplacedSubscriptionCannotMutateQueue(t *testing.T) {
	m := NewModel(newTestController(t), "test-model", "/ws")
	m.adoptEvents(make(chan runtimeevent.RuntimeEvent), func() {})
	oldGen := m.eventsGen
	m.adoptEvents(make(chan runtimeevent.RuntimeEvent), func() {})
	stale := runtimeEventMsg{gen: oldGen, event: runtimeevent.RuntimeEvent{
		Sequence: 100,
		Kind:     runtimeevent.KindSteerQueued,
		Payload:  mustPayload(t, runtimeevent.SteerQueuedPayload{ID: domain.NewMessageID(), Revision: 5, Text: "stale"}),
	}}
	updated, cmd := m.Update(stale)
	m = updated.(Model)
	if cmd != nil || m.queueRevision != 0 || m.lastEventSeq != 0 || len(m.pendingSteers) != 0 {
		t.Fatal("replaced subscription mutated the queue or restarted its reader")
	}

	if m.requestSnapshot(false) == nil {
		t.Fatal("current generation must be able to request a snapshot")
	}
	updated, cmd = m.Update(snapshotMsg{gen: oldGen, snapshot: app.Snapshot{QueueRevision: 5}})
	m = updated.(Model)
	if cmd != nil || m.queueRevision != 0 || !m.snapshotInFlight {
		t.Fatal("replaced subscription's snapshot changed the current queue or its request")
	}
}

// The session-switch path itself must keep the event stream alive: the
// re-attached subscription gets a new generation, and the cancelled old
// subscription's in-flight close report is ignored.
func TestSessionSwitchIgnoresReplacedSubscriptionClose(t *testing.T) {
	m := NewModel(newTestController(t), "test-model", "/ws")
	m.adoptEvents(make(chan runtimeevent.RuntimeEvent), func() {})
	genBefore := m.eventsGen

	updated, cmd := m.handleSessionSwitched(sessionSwitchedMsg{
		action: sessionAction{name: "Resume", success: "Session resumed"},
	})
	m = updated.(Model)
	if cmd == nil {
		t.Fatal("session switch must reattach the event stream")
	}
	if m.eventsGen <= genBefore {
		t.Fatalf("session switch must bump the stream generation: %d -> %d", genBefore, m.eventsGen)
	}

	updated, cmd = m.Update(runtimeEventsClosedMsg{gen: genBefore})
	m = updated.(Model)
	if cmd != nil {
		t.Fatal("replaced subscription's close scheduled a recovery")
	}
	if m.resubscribes != 0 || m.eventsDead {
		t.Fatalf("replaced subscription's close consumed recovery state: resubscribes = %d, eventsDead = %v",
			m.resubscribes, m.eventsDead)
	}
}

// Regression: a dead-stream lockout (eventsDead after three failed
// resubscribes) used to survive a session switch. The fresh session's
// subscription was healthy, but submitUserInput still refused every
// prompt with "runtime event stream is down" until the process
// restarted. The switch must re-arm the recovery state.
func TestSessionSwitchResetsEventStreamLockout(t *testing.T) {
	m := NewModel(newTestController(t), "test-model", "/ws")
	m.resubscribes = maxEventResubscribes
	m.eventsDead = true

	updated, cmd := m.handleSessionSwitched(sessionSwitchedMsg{
		action: sessionAction{name: "New", success: "New session"},
	})
	m = updated.(Model)
	if cmd == nil {
		t.Fatal("session switch must reattach the event stream")
	}
	if m.eventsDead || m.resubscribes != 0 {
		t.Fatalf("session switch kept stale stream state: eventsDead = %v, resubscribes = %d",
			m.eventsDead, m.resubscribes)
	}
}

func TestTurnStartedClearsCompletedPlanPanel(t *testing.T) {
	m := NewModel(newTestController(t), "test-model", "/ws")
	m.plan = domain.Plan{Items: []domain.PlanItem{
		{Index: 0, Goal: "read code", Status: domain.PlanItemCompleted},
		{Index: 1, Goal: "implement feature", Status: domain.PlanItemCompleted},
	}}
	m.width = 100
	if m.renderPlanPanel() == "" {
		t.Fatal("panel must render while a plan is present")
	}

	// Older servers do not emit plan.updated when archiving a completed
	// plan; it should still disappear at the next turn boundary.
	updated, _ := m.handleRuntimeEvent(runtimeevent.RuntimeEvent{Kind: runtimeevent.KindTurnStarted})
	m = updated
	if len(m.plan.Items) != 0 {
		t.Fatalf("plan must clear on turn start: %+v", m.plan)
	}
	if m.renderPlanPanel() != "" {
		t.Fatal("panel must hide on turn start")
	}
}

func TestPlanPanelCollapsesLongPlans(t *testing.T) {
	m := Model{theme: NoColorTheme(), width: 100}
	items := make([]domain.PlanItem, 0, 9)
	for i := 0; i < 9; i++ {
		items = append(items, domain.PlanItem{Index: i, Goal: fmt.Sprintf("step %d", i+1), Status: domain.PlanItemPending})
	}
	m.plan = domain.Plan{Items: items}

	panel := m.renderPlanPanel()
	if !strings.Contains(panel, "… +3 more") {
		t.Fatalf("long plan must collapse into a +N line:\n%s", panel)
	}
	if h, want := m.planPanelHeight(), planPanelMaxItems+1+2; h != want {
		t.Fatalf("planPanelHeight = %d, want %d", h, want)
	}
}

func TestApprovalDecisionGuardIgnoresEarlyKeys(t *testing.T) {
	m := Model{theme: NoColorTheme(), width: 100, mode: ModeApproval}
	m.pendingApproval = &runtimeevent.ApprovalRequestedPayload{
		ApprovalID: domain.NewEventID(),
		CallID:     domain.NewToolCallID(),
		ToolName:   "web_fetch",
		Risk:       domain.R3,
	}
	m.approvalShownAt = time.Now()

	// A key-repeat or double tap right after the overlay appears must not
	// resolve the approval: no decision command, overlay stays up.
	for _, key := range []tea.KeyMsg{
		{Type: tea.KeyRunes, Runes: []rune{'y'}},
		{Type: tea.KeyEnter},
		{Type: tea.KeyRunes, Runes: []rune{'n'}},
	} {
		updated, cmd := m.handleApprovalKey(key)
		m = updated.(Model)
		if cmd != nil || m.pendingApproval == nil || m.mode != ModeApproval {
			t.Fatalf("early key %v resolved the approval; guard should ignore it", key.Type)
		}
	}

	// Navigation stays responsive during the guard window.
	updated, _ := m.handleApprovalKey(tea.KeyMsg{Type: tea.KeyRight})
	m = updated.(Model)
	if m.approvalCursor != 1 {
		t.Fatalf("navigation key blocked by guard: cursor = %d, want 1", m.approvalCursor)
	}

	// After the guard window the same key resolves normally.
	m.approvalShownAt = time.Now().Add(-2 * approvalDecisionGuard)
	updated, cmd := m.handleApprovalKey(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'y'}})
	m = updated.(Model)
	if cmd == nil || m.mode != ModeChat {
		t.Fatal("decision key after the guard window must submit the approval and hide the card")
	}
}

func TestFormatContext(t *testing.T) {
	tests := []struct {
		name      string
		occupancy int64
		window    int
		wantLabel string
		wantWarn  bool
	}{
		{name: "occupancy without window", occupancy: 41_000, wantLabel: "ctx:~41k"},
		{name: "occupancy with window", occupancy: 41_000, window: 128_000, wantLabel: "ctx:~41k/128k"},
		{name: "warning at 80 percent", occupancy: 103_000, window: 128_000, wantLabel: "ctx:~103k/128k", wantWarn: true},
		{name: "nothing known", wantLabel: ""},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			label, warn := formatContext(tt.occupancy, tt.window)
			if label != tt.wantLabel || warn != tt.wantWarn {
				t.Fatalf("formatContext(%d, %d) = (%q, %v), want (%q, %v)",
					tt.occupancy, tt.window, label, warn, tt.wantLabel, tt.wantWarn)
			}
		})
	}
}

func TestContextUsageEventDrivesStatusBar(t *testing.T) {
	m := NewModel(newTestController(t), "test-model", "/ws")
	m.theme = NoColorTheme()
	m.width = 140
	m.SetContextWindow(128_000)

	payload := mustPayload(t, runtimeevent.ContextUsagePayload{OccupancyTokens: 41_000})
	updated, _ := m.Update(runtimeEventMsg{event: runtimeevent.RuntimeEvent{Sequence: 1, Kind: runtimeevent.KindContextUsage, Payload: payload}})
	m = updated.(Model)

	if m.contextOccupancy != 41_000 {
		t.Fatalf("context occupancy = %d, want 41000", m.contextOccupancy)
	}
	if bar := m.renderStatusBar(); !strings.Contains(bar, "ctx:~41k/128k") {
		t.Fatalf("status bar missing ctx segment: %q", bar)
	}

	opened := mustPayload(t, runtimeevent.SessionOpenedPayload{Model: "test-model", Workspace: "/ws"})
	updated, _ = m.Update(runtimeEventMsg{event: runtimeevent.RuntimeEvent{Sequence: 2, Kind: runtimeevent.KindSessionOpened, Payload: opened}})
	m = updated.(Model)
	if m.contextOccupancy != 0 {
		t.Fatalf("session open must reset context occupancy: %d", m.contextOccupancy)
	}
}

func TestCompactionCounterAndStatusBar(t *testing.T) {
	m := NewModel(newTestController(t), "test-model", "/ws")
	m.theme = NoColorTheme()
	m.width = 120

	payload := mustPayload(t, runtimeevent.ContextCompactedPayload{
		MaskedOutputs:    3,
		MaskedBytes:      48_000,
		ArchivedMessages: 27,
		EstTokensBefore:  182_000,
		EstTokensAfter:   41_000,
	})
	updated, _ := m.Update(runtimeEventMsg{event: runtimeevent.RuntimeEvent{Sequence: 1, Kind: runtimeevent.KindContextCompacted, Payload: payload}})
	m = updated.(Model)

	if m.compactions != 1 {
		t.Fatalf("compactions = %d, want 1", m.compactions)
	}
	if !strings.Contains(m.statusMessage, "Context compacted ~182k → ~41k tokens") {
		t.Fatalf("statusMessage = %q, want compaction summary", m.statusMessage)
	}
	if bar := m.renderStatusBar(); !strings.Contains(bar, "compact:1") {
		t.Fatalf("status bar missing compaction tally: %q", bar)
	}

	// A new session view resets the tally.
	opened := mustPayload(t, runtimeevent.SessionOpenedPayload{Model: "test-model", Workspace: "/ws"})
	updated, _ = m.Update(runtimeEventMsg{event: runtimeevent.RuntimeEvent{Sequence: 2, Kind: runtimeevent.KindSessionOpened, Payload: opened}})
	m = updated.(Model)
	if m.compactions != 0 {
		t.Fatalf("compactions after session open = %d, want 0", m.compactions)
	}
}

func TestRenderStatusBarShowsActivityAndToolUsage(t *testing.T) {
	m := Model{
		theme:          NoColorTheme(),
		phase:          "tool",
		usage:          domain.Usage{Turns: 2, InputTokens: 11, OutputTokens: 22, ToolCalls: 3},
		activityLabel:  "Running tool: bazel",
		lastActivityAt: time.Now(),
	}
	status := m.renderStatusBar()
	for _, expected := range []string{"[tool]", "tools:3", "Running tool: bazel"} {
		if !strings.Contains(status, expected) {
			t.Fatalf("renderStatusBar() = %q, missing %q", status, expected)
		}
	}
}

func TestRenderStatusBarDropsSegmentsOnNarrowScreens(t *testing.T) {
	m := Model{
		theme:          NoColorTheme(),
		width:          20,
		phase:          "tool",
		usage:          domain.Usage{Turns: 2, InputTokens: 11, OutputTokens: 22, ToolCalls: 3},
		activityLabel:  "Running tool: bazel",
		lastActivityAt: time.Now(),
		statusMessage:  "some very long status message",
	}
	status := m.renderStatusBar()
	if utf8.RuneCountInString(status) > 40 {
		t.Fatalf("narrow status bar = %q (too long)", status)
	}
	if !strings.Contains(status, "[tool]") {
		t.Fatalf("narrow status bar lost phase: %q", status)
	}
}

func TestFormatUsage(t *testing.T) {
	tests := []struct {
		name  string
		usage domain.Usage
		want  string
	}{
		{
			name:  "counters without budget denominators",
			usage: domain.Usage{Turns: 17, InputTokens: 212456, OutputTokens: 6095, ToolCalls: 34},
			want:  "turns:17 in:212k out:6.1k tools:34",
		},
		{
			name:  "zero usage",
			usage: domain.Usage{Turns: 1, InputTokens: 500, OutputTokens: 50},
			want:  "turns:1 in:500 out:50 tools:0",
		},
		{
			name:  "million scale",
			usage: domain.Usage{InputTokens: 2_500_000, OutputTokens: 999},
			want:  "turns:0 in:2.5M out:999 tools:0",
		},
		{
			name:  "cache hit ratio once metered",
			usage: domain.Usage{Turns: 2, InputTokens: 32369, OutputTokens: 54, CachedInputTokens: 16128, ContextTokens: 32369},
			want:  "turns:2 in:32k out:54 tools:0 cache:50%",
		},
		{
			name:  "cache ratio clamped for pre-tracking sessions",
			usage: domain.Usage{InputTokens: 1000, CachedInputTokens: 52_000, ContextTokens: 16_000},
			want:  "turns:0 in:1.0k out:0 tools:0 cache:100%",
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := formatUsage(tt.usage); got != tt.want {
				t.Fatalf("formatUsage() = %q, want %q", got, tt.want)
			}
		})
	}
}

func TestBudgetUsageRatio(t *testing.T) {
	if got := budgetUsageRatio(domain.Usage{InputTokens: 1 << 40}, domain.Limits{}); got != 0 {
		t.Fatalf("ratio with zero budgets = %v, want 0", got)
	}
	// Session tokens dominate; per-prompt wall time never factors in.
	limits := domain.Limits{MaxTokens: 100_000, MaxEstimatedCostUSD: 5.0}
	usage := domain.Usage{InputTokens: 80_000, OutputTokens: 10_000, CostUSD: 1.0, WallTime: 999 * time.Hour}
	if got := budgetUsageRatio(usage, limits); got < 0.89 || got > 0.91 {
		t.Fatalf("ratio = %v, want ~0.9 (tokens), got %v", got, usage)
	}
	// Cost dominates when closer to its limit.
	usage.CostUSD = 4.9
	if got := budgetUsageRatio(usage, limits); got < 0.97 {
		t.Fatalf("ratio = %v, want ~0.98 (cost)", got)
	}
}

func TestHumanizeTokens(t *testing.T) {
	tests := []struct {
		n    int64
		want string
	}{
		{0, "0"},
		{999, "999"},
		{1000, "1.0k"},
		{6095, "6.1k"},
		{10000, "10k"},
		{212456, "212k"},
		{999999, "999k"},
		{1_000_000, "1.0M"},
		{2_500_000, "2.5M"},
	}
	for _, tt := range tests {
		if got := humanizeTokens(tt.n); got != tt.want {
			t.Errorf("humanizeTokens(%d) = %q, want %q", tt.n, got, tt.want)
		}
	}
}

func TestInitialSnapshotDoesNotDiscardCompletedRealtimeTurn(t *testing.T) {
	idx := NewBlockIndex()
	pendingID := idx.AddPendingUserBlock("hello")
	turnPayload := mustPayload(t, runtimeevent.TurnStartedPayload{TurnIndex: 1, Prompt: "hello"})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 1, Turn: 1, Kind: runtimeevent.KindTurnStarted, Payload: turnPayload})
	textPayload := mustPayload(t, runtimeevent.ModelTextDeltaPayload{Delta: "Hi there"})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 2, Turn: 1, Kind: runtimeevent.KindModelTextDelta, Payload: textPayload})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 3, Turn: 1, Kind: runtimeevent.KindModelResponseCompleted})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 4, Turn: 1, Kind: runtimeevent.KindRunCompleted})

	persistedUser := domain.Message{
		ID:    domain.NewMessageID(),
		Role:  domain.RoleUser,
		Parts: []domain.ContentPart{{Kind: domain.PartText, Text: "hello"}},
	}
	m := Model{blocks: idx, initialSnapshotPending: true}
	updated, _ := m.handleSnapshot(snapshotMsg{snapshot: app.Snapshot{Messages: []domain.Message{persistedUser}}})
	m = updated.(Model)

	for _, id := range []string{pendingID, "stream-1-1"} {
		if _, ok := m.blocks.Get(id); !ok {
			t.Fatalf("snapshot discarded realtime block %q; order=%v", id, m.blocks.Order)
		}
	}
}

func TestHandleSnapshotPreservesRealtimeFirstPrompt(t *testing.T) {
	idx := NewBlockIndex()
	payload := mustPayload(t, runtimeevent.TurnStartedPayload{TurnIndex: 1, Prompt: "first prompt"})
	id := ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 1, Kind: runtimeevent.KindTurnStarted, Payload: payload})
	m := Model{blocks: idx, initialSnapshotPending: true}
	updated, _ := m.handleSnapshot(snapshotMsg{snapshot: app.Snapshot{}})
	m = updated.(Model)
	if block, ok := m.blocks.Get(id); !ok || block.Content != "first prompt" {
		t.Fatalf("first prompt block = %#v, exists=%v", block, ok)
	}
}

func TestHandleSnapshotMergesRealtimePromptWithPersistedTranscript(t *testing.T) {
	idx := NewBlockIndex()
	payload := mustPayload(t, runtimeevent.TurnStartedPayload{TurnIndex: 2, Prompt: "second prompt"})
	id := ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Sequence: 2, Kind: runtimeevent.KindTurnStarted, Payload: payload})
	persisted := domain.Message{
		ID:    domain.NewMessageID(),
		Role:  domain.RoleUser,
		Parts: []domain.ContentPart{{Kind: domain.PartText, Text: "first prompt"}},
	}
	m := Model{blocks: idx}
	updated, _ := m.handleSnapshot(snapshotMsg{snapshot: app.Snapshot{Messages: []domain.Message{persisted}}})
	m = updated.(Model)
	if len(m.blocks.Order) != 2 {
		t.Fatalf("block count = %d, want 2", len(m.blocks.Order))
	}
	if block, ok := m.blocks.Get(id); !ok || block.Content != "second prompt" {
		t.Fatalf("second prompt block = %#v, exists=%v", block, ok)
	}
}

func TestSnapshotDismissesStaleApproval(t *testing.T) {
	m := Model{blocks: NewBlockIndex(), mode: ModeApproval}
	m.pendingApproval = &runtimeevent.ApprovalRequestedPayload{
		ApprovalID: domain.NewEventID(),
		CallID:     domain.NewToolCallID(),
	}
	updated, _ := m.handleSnapshot(snapshotMsg{snapshot: app.Snapshot{}})
	m = updated.(Model)
	if m.pendingApproval != nil || m.mode != ModeChat {
		t.Fatalf("stale approval survived snapshot: pending=%v mode=%s", m.pendingApproval, m.mode)
	}
}

// A frontend that (re)attaches to a session already awaiting approval
// never sees the approval.requested event (a session switch re-subscribes
// at the global cursor, which other sessions advance past the request):
// the snapshot must rebuild the overlay or the run blocks forever.
func TestSnapshotRestoresPendingApproval(t *testing.T) {
	approvalID := domain.NewEventID()
	m := Model{blocks: NewBlockIndex(), mode: ModeChat}
	updated, _ := m.handleSnapshot(snapshotMsg{snapshot: app.Snapshot{
		PendingRequests: []app.PendingRequest{{
			Kind: app.PendingRequestApproval,
			ID:   approvalID,
			Approval: &runtimeevent.ApprovalRequestedPayload{
				ApprovalID: approvalID,
				CallID:     domain.NewToolCallID(),
				ToolName:   "run_cmd",
			},
		}},
	}})
	m = updated.(Model)
	if m.pendingApproval == nil || m.pendingApproval.ApprovalID != approvalID {
		t.Fatalf("pending approval not restored: %+v", m.pendingApproval)
	}
	if m.mode != ModeApproval {
		t.Fatalf("mode = %s, want %s", m.mode, ModeApproval)
	}
	if m.approvalShownAt.IsZero() {
		t.Fatal("approvalShownAt not set: the decision guard window is disabled")
	}
}

// question.asked is published as an EPHEMERAL event, so a missed one is
// never replayed; the snapshot's pending_requests are the only recovery.
func TestSnapshotRestoresPendingQuestion(t *testing.T) {
	questionID := domain.NewEventID()
	m := Model{blocks: NewBlockIndex(), mode: ModeChat}
	updated, _ := m.handleSnapshot(snapshotMsg{snapshot: app.Snapshot{
		PendingRequests: []app.PendingRequest{{
			Kind: app.PendingRequestQuestion,
			ID:   questionID,
			Question: &domain.Question{
				ID:      questionID,
				Text:    "which one?",
				Options: []domain.QuestionOption{{Label: "a"}, {Label: "b"}},
			},
		}},
	}})
	m = updated.(Model)
	if m.pendingQuestion == nil || m.pendingQuestion.QuestionID != questionID {
		t.Fatalf("pending question not restored: %+v", m.pendingQuestion)
	}
	if m.choiceList == nil {
		t.Fatal("choice list not built for restored question")
	}
	if m.mode != ModeQuestion {
		t.Fatalf("mode = %s, want %s", m.mode, ModeQuestion)
	}
}

func TestSnapshotDismissesStaleQuestion(t *testing.T) {
	m := Model{blocks: NewBlockIndex(), mode: ModeQuestion}
	m.pendingQuestion = &runtimeevent.QuestionAskedPayload{QuestionID: domain.NewEventID()}
	m.choiceList = NewChoiceList(ChoiceListConfig{Title: "q", Items: []ChoiceItem{{Label: "a"}}})
	updated, _ := m.handleSnapshot(snapshotMsg{snapshot: app.Snapshot{}})
	m = updated.(Model)
	if m.pendingQuestion != nil || m.choiceList != nil || m.mode != ModeChat {
		t.Fatalf("stale question survived snapshot: pending=%v mode=%s", m.pendingQuestion, m.mode)
	}
}

// An overlay for a request the runtime no longer holds is replaced by the
// one the runtime is actually waiting on (e.g. the old one was resolved
// while this frontend was detached).
func TestSnapshotReplacesSupersededApproval(t *testing.T) {
	oldID, newID := domain.NewEventID(), domain.NewEventID()
	m := Model{blocks: NewBlockIndex(), mode: ModeApproval}
	m.pendingApproval = &runtimeevent.ApprovalRequestedPayload{
		ApprovalID: oldID,
		CallID:     domain.NewToolCallID(),
	}
	updated, _ := m.handleSnapshot(snapshotMsg{snapshot: app.Snapshot{
		PendingRequests: []app.PendingRequest{{
			Kind: app.PendingRequestApproval,
			ID:   newID,
			Approval: &runtimeevent.ApprovalRequestedPayload{
				ApprovalID: newID,
				CallID:     domain.NewToolCallID(),
				ToolName:   "run_cmd",
			},
		}},
	}})
	m = updated.(Model)
	if m.pendingApproval == nil || m.pendingApproval.ApprovalID != newID {
		t.Fatalf("superseded approval not replaced: %+v", m.pendingApproval)
	}
	if m.mode != ModeApproval {
		t.Fatalf("mode = %s, want %s", m.mode, ModeApproval)
	}
}

// An overlay still pending at the runtime must survive the snapshot
// untouched — in particular its shown-at timestamp, which arms the
// decision guard against leaked keypresses.
func TestSnapshotKeepsLiveApproval(t *testing.T) {
	approvalID := domain.NewEventID()
	shownAt := time.Now().Add(-time.Minute)
	m := Model{blocks: NewBlockIndex(), mode: ModeApproval}
	m.pendingApproval = &runtimeevent.ApprovalRequestedPayload{
		ApprovalID: approvalID,
		CallID:     domain.NewToolCallID(),
	}
	m.approvalShownAt = shownAt
	updated, _ := m.handleSnapshot(snapshotMsg{snapshot: app.Snapshot{
		PendingRequests: []app.PendingRequest{{
			Kind: app.PendingRequestApproval,
			ID:   approvalID,
			Approval: &runtimeevent.ApprovalRequestedPayload{
				ApprovalID: approvalID,
				CallID:     domain.NewToolCallID(),
			},
		}},
	}})
	m = updated.(Model)
	if m.pendingApproval == nil || m.pendingApproval.ApprovalID != approvalID {
		t.Fatalf("live approval dismissed: %+v", m.pendingApproval)
	}
	if !m.approvalShownAt.Equal(shownAt) {
		t.Fatal("live approval overlay was reset")
	}
	if m.mode != ModeApproval {
		t.Fatalf("mode = %s, want %s", m.mode, ModeApproval)
	}
}

func TestRebuildTranscript(t *testing.T) {
	messages := []domain.Message{
		{ID: domain.NewMessageID(), Role: domain.RoleUser, Parts: []domain.ContentPart{{Kind: domain.PartText, Text: "question"}}},
		{ID: domain.NewMessageID(), Role: domain.RoleAssistant, Status: domain.MessageStatusInterrupted, Parts: []domain.ContentPart{{Kind: domain.PartText, Text: "partial"}}},
	}
	idx := RebuildTranscript(messages)
	if len(idx.Order) != 2 {
		t.Fatalf("block count = %d, want 2", len(idx.Order))
	}
	if got := idx.ByID[idx.Order[0]]; got.Kind != BlockKindUser || got.Content != "question" {
		t.Fatalf("user block = %#v", got)
	}
	if got := idx.ByID[idx.Order[1]]; got.Kind != BlockKindInterrupted || got.Content != "partial" {
		t.Fatalf("assistant block = %#v", got)
	}
}

func TestRebuildTranscriptRestoresToolHistory(t *testing.T) {
	callID := domain.NewToolCallID()
	orphanCallID := domain.NewToolCallID()
	startedAt := time.Unix(1000, 0).UTC()
	messages := []domain.Message{
		{ID: domain.NewMessageID(), Role: domain.RoleUser, Parts: []domain.ContentPart{{Kind: domain.PartText, Text: "run it"}}},
		{ID: domain.NewMessageID(), Role: domain.RoleAssistant, Parts: []domain.ContentPart{
			{Kind: domain.PartText, Text: "running"},
			{Kind: domain.PartToolCall, ToolCall: &domain.ToolCall{ID: callID, Name: "run_cmd", Arguments: []byte(`{}`)}},
			{Kind: domain.PartToolCall, ToolCall: &domain.ToolCall{ID: orphanCallID, Name: "apply_patch", Arguments: []byte(`{}`)}},
		}},
		{ID: domain.NewMessageID(), Role: domain.RoleAssistant, Parts: []domain.ContentPart{
			{Kind: domain.PartToolResult, ToolResult: &domain.ToolResult{
				CallID: callID, Status: domain.ToolStatusSuccess,
				StartedAt: startedAt, FinishedAt: startedAt.Add(5 * time.Millisecond),
			}},
		}},
	}
	idx := RebuildTranscript(messages)

	done, ok := idx.Get("tool-" + callID.String())
	if !ok {
		t.Fatalf("missing restored tool block; order=%v", idx.Order)
	}
	if done.Status != "success" || !strings.Contains(done.Detail, "5ms") {
		t.Fatalf("restored tool block = %#v", done)
	}

	orphan, ok := idx.Get("tool-" + orphanCallID.String())
	if !ok {
		t.Fatal("missing orphan tool block")
	}
	if orphan.Status != "cancelled" || !strings.Contains(orphan.Detail, "verify side effects") {
		t.Fatalf("orphan tool block = %#v", orphan)
	}
}

func TestTruncateDisplayWidthPreservesUTF8(t *testing.T) {
	got := truncateDisplayWidth("你好世界", 5)
	if got != "你..." {
		t.Fatalf("truncateDisplayWidth() = %q, want %q", got, "你...")
	}
	if !utf8.ValidString(got) {
		t.Fatalf("truncateDisplayWidth() returned invalid UTF-8: %q", got)
	}
}

func TestShortenPath(t *testing.T) {
	cases := map[string]string{
		"~/workspace/github/liubang/playground": "~/w/g/l/playground",
		"/usr/local/bin":                        "/u/l/bin",
		"relative/path/here":                    "r/p/here",
		"~/.config/loom/state":                  "~/.c/l/state",
		"/":                                     "/",
		"~":                                     "~",
		"playground":                            "playground",
		"":                                      "",
	}
	for in, want := range cases {
		if got := shortenPath(in); got != want {
			t.Errorf("shortenPath(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestAbbreviateHome(t *testing.T) {
	home := string(filepath.Separator) + filepath.Join("home", "tester")
	t.Setenv("HOME", home)
	cases := map[string]string{
		home:                    "~",
		home + "/ws/playground": "~/ws/playground",
		"/other/place":          "/other/place",
		home + "ish/sibling":    home + "ish/sibling", // prefix must match a whole component
		"relative/path":         "relative/path",
	}
	for in, want := range cases {
		if got := abbreviateHome(in); got != want {
			t.Errorf("abbreviateHome(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestSessionFinderSelection(t *testing.T) {
	first, second := domain.NewSessionID(), domain.NewSessionID()
	host := Model{theme: NoColorTheme()}
	finder := host.NewSessionFinder()
	finder.Load(sessionFinderItems([]app.SessionSummary{{ID: first}, {ID: second}}), nil)
	finder.MoveDown()
	if got := finder.Selected(); got == nil || got.ID != second {
		t.Fatalf("Selected() = %+v, want %s", got, second)
	}
}

func TestSessionFinderModalNavigation(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "test/model-a", "/ws")
	m.mode = ModeSessionPicker
	m.sessionFinder = m.NewSessionFinder()
	first, second := domain.NewSessionID(), domain.NewSessionID()
	m.sessionFinder.Load(sessionFinderItems([]app.SessionSummary{{ID: first}, {ID: second}}), nil)

	// Insert mode (the default): j types into the fuzzy filter instead of
	// navigating.
	updatedModel, cmd := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'j'}})
	m = updatedModel.(Model)
	if cmd != nil {
		t.Fatal("typing should not spawn a command")
	}
	if got := m.sessionFinder.Query(); got != "j" {
		t.Fatalf("query = %q, want j (insert mode types into the filter)", got)
	}

	// Esc enters normal mode; j/k navigate there.
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	m = updatedModel.(Model)
	if !m.sessionFinder.Normal() {
		t.Fatal("Esc should enter normal mode")
	}
	// The filter is still active; clear it so both rows are visible.
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'i'}})
	m = updatedModel.(Model)
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyBackspace})
	m = updatedModel.(Model)
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	m = updatedModel.(Model)

	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'j'}})
	m = updatedModel.(Model)
	if got := m.sessionFinder.Selected(); got == nil || got.ID != second {
		t.Fatalf("Selected() after j = %+v, want %s", got, second)
	}
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'k'}})
	m = updatedModel.(Model)
	if got := m.sessionFinder.Selected(); got == nil || got.ID != first {
		t.Fatalf("Selected() after k = %+v, want %s", got, first)
	}

	// q closes the picker from normal mode.
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'q'}})
	m = updatedModel.(Model)
	if m.mode != ModeChat {
		t.Fatalf("mode after q = %s, want chat", m.mode)
	}
}

func TestSessionFinderWindowsLongLists(t *testing.T) {
	host := Model{theme: NoColorTheme()}
	finder := host.NewSessionFinder()
	var summaries []app.SessionSummary
	for i := 0; i < 20; i++ {
		summaries = append(summaries, app.SessionSummary{ID: domain.NewSessionID(), UpdatedAt: time.Now()})
	}
	finder.Load(sessionFinderItems(summaries), nil)
	for i := 0; i < 15; i++ {
		finder.MoveDown()
	}
	rendered := finder.Render(80, 8)
	if !strings.Contains(rendered, "↑ more") {
		t.Fatalf("windowed finder missing upward hint:\n%s", rendered)
	}
	if strings.Count(rendered, "sess_") > 10 {
		t.Fatalf("windowed finder rendered too many rows:\n%s", rendered)
	}
}

func TestComposerTypingIsNotHijackedByShortcuts(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")
	// Seed a reasoning block: previously this made plain "r" untypable.
	reasoning := mustPayload(t, runtimeevent.ModelReasoningDeltaPayload{Delta: "thinking"})
	ApplyRuntimeEvent(m.blocks, runtimeevent.RuntimeEvent{Turn: 1, Kind: runtimeevent.KindModelReasoningDelta, Payload: reasoning})

	for _, runes := range []string{"G", "r"} {
		updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune(runes)})
		m = updated.(Model)
	}
	if got := m.textArea.Value(); got != "Gr" {
		t.Fatalf("composer value = %q, want %q (shortcut keys must type normally)", got, "Gr")
	}
}

func TestEnterSubmitsAndAltEnterInsertsNewline(t *testing.T) {
	ctrl := newTestController(t)

	m := NewModel(ctrl, "model", "/ws")
	m.textArea.SetValue("hello loom")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(Model)
	if cmd == nil {
		t.Fatal("Enter did not issue a submit command")
	}
	if got := m.textArea.Value(); got != "" {
		t.Fatalf("composer not cleared after submit: %q", got)
	}
	if len(m.blocks.Order) != 1 {
		t.Fatalf("optimistic user block missing: %v", m.blocks.Order)
	}

	// Alt+Enter must not submit; it inserts a newline through the composer keymap.
	m2 := NewModel(ctrl, "model", "/ws")
	updated, _ = m2.Update(tea.KeyMsg{Type: tea.KeyEnter, Alt: true})
	m2 = updated.(Model)
	if !strings.Contains(m2.textArea.Value(), "\n") {
		t.Fatalf("Alt+Enter did not insert a newline: %q", m2.textArea.Value())
	}
	if len(m2.blocks.Order) != 0 {
		t.Fatalf("Alt+Enter must not submit; blocks=%v", m2.blocks.Order)
	}
}

func TestCtrlCStateTable(t *testing.T) {
	// booting/fatal/closed: Ctrl+C quits immediately. An unbound client
	// reports the booting state.
	bootingBroker := runtimeevent.NewBroker()
	defer bootingBroker.Close()
	bootingSvc := app.NewSingletonWorkspaceService(&app.Bootstrap{ProcessRuntime: &app.ProcessRuntime{}}, bootingBroker, app.SessionServiceConfig{})
	defer func() { _ = bootingSvc.Shutdown(context.Background()) }()
	m := NewModel(client.NewInProc(bootingSvc), "model", "/ws")
	if _, cmd := m.Update(tea.KeyMsg{Type: tea.KeyCtrlC}); !isQuitCmd(cmd) {
		t.Fatal("Ctrl+C in booting state did not quit")
	}

	// idle with empty input: first Ctrl+C arms the confirm, second quits.
	ctrl := newTestController(t)
	m = NewModel(ctrl, "model", "/ws")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyCtrlC})
	m = updated.(Model)
	if cmd != nil || !m.quitConfirm {
		t.Fatalf("first idle Ctrl+C should arm quit confirm, cmd=%v confirm=%v", cmd, m.quitConfirm)
	}
	if _, cmd := m.Update(tea.KeyMsg{Type: tea.KeyCtrlC}); !isQuitCmd(cmd) {
		t.Fatal("second idle Ctrl+C did not quit")
	}

	// idle with a draft: Ctrl+C clears the draft instead of quitting.
	m = NewModel(ctrl, "model", "/ws")
	m.textArea.SetValue("draft")
	updated, cmd = m.Update(tea.KeyMsg{Type: tea.KeyCtrlC})
	m = updated.(Model)
	if cmd != nil || m.textArea.Value() != "" {
		t.Fatalf("Ctrl+C with draft should clear input, value=%q cmd=%v", m.textArea.Value(), cmd)
	}
}

func TestSlashCommandFailurePreservesInput(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")
	m.textArea.SetValue("/frobnicate")
	updated, _ := m.handleSlashCommand("/frobnicate")
	m = updated.(Model)
	if got := m.textArea.Value(); got != "/frobnicate" {
		t.Fatalf("unknown command should keep the draft, got %q", got)
	}
	if !m.statusIsError {
		t.Fatal("unknown command should be flagged as an error status")
	}
}

func TestSlashCommandDoctor(t *testing.T) {
	// Populate the cached report: the test process never runs
	// NewProcessRuntime, so augment explicitly (idempotent).
	process.AugmentProcessPATH(nil)

	ctrl := newTestController(t)
	m := NewModel(ctrl, "model-a", "/ws")

	updated, cmd := m.handleSlashCommand("/doctor")
	m = updated.(Model)
	if cmd == nil {
		t.Fatal("/doctor should spawn a command")
	}
	if got := m.textArea.Value(); got != "" {
		t.Fatalf("/doctor should clear the draft, got %q", got)
	}
	msg, ok := cmd().(envLoadedMsg)
	if !ok {
		t.Fatalf("cmd returned %T, want envLoadedMsg", msg)
	}
	if msg.err != nil || msg.report == nil {
		t.Fatalf("envLoadedMsg = %+v, want a report", msg)
	}
	updatedModel, _ := m.Update(msg)
	m = updatedModel.(Model)
	if m.listing.kind != listingEnv {
		t.Fatalf("listing kind = %v, want listingEnv", m.listing.kind)
	}
	rows := m.listingEnvRows(100)
	if len(rows) == 0 {
		t.Fatal("listingEnvRows = empty, want report rows")
	}

	// Extra arguments: usage error, draft preserved.
	m.textArea.SetValue("/doctor x")
	updated, cmd = m.handleSlashCommand("/doctor x")
	m = updated.(Model)
	if cmd != nil {
		t.Fatal("usage error should not spawn a command")
	}
	if got := m.textArea.Value(); got != "/doctor x" {
		t.Fatalf("usage error should keep the draft, got %q", got)
	}
}

func TestSlashCommandModel(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model-a", "/ws")

	// No argument: report the current model and clear the draft.
	m.textArea.SetValue("/model")
	updated, cmd := m.handleSlashCommand("/model")
	m = updated.(Model)
	if cmd != nil {
		t.Fatal("bare /model should not spawn a command")
	}
	if got := m.textArea.Value(); got != "" {
		t.Fatalf("bare /model should clear the draft, got %q", got)
	}
	if !strings.Contains(m.statusMessage, "model-a") || m.statusIsError {
		t.Fatalf("status = %q (error=%v), want current model name", m.statusMessage, m.statusIsError)
	}

	// Switch: the ack arrives as a modelChangedMsg and updates the status bar.
	m.textArea.SetValue("/model model-b")
	updated, cmd = m.handleSlashCommand("/model model-b")
	m = updated.(Model)
	if cmd == nil {
		t.Fatal("/model <name> should spawn a command")
	}
	if got := m.textArea.Value(); got != "" {
		t.Fatalf("/model <name> should clear the draft, got %q", got)
	}
	msg, ok := cmd().(modelChangedMsg)
	if !ok {
		t.Fatalf("cmd returned %T, want modelChangedMsg", msg)
	}
	if msg.err != nil {
		t.Fatalf("modelChangedMsg err = %v", msg.err)
	}
	updatedModel, _ := m.Update(msg)
	m = updatedModel.(Model)
	if got := m.modelName; got != "test/model-b" {
		t.Fatalf("modelName = %q, want test/model-b", got)
	}
	// The ctx denominator is the server-derived effective window (nominal ×
	// utilization), matching the compaction thresholds the loop will use.
	if got := m.contextWindow; got != 60800 {
		t.Fatalf("contextWindow = %d, want 60800 (effective window from server)", got)
	}
	if !strings.Contains(m.statusMessage, "test/model-b") || m.statusIsError {
		t.Fatalf("status = %q (error=%v), want switch confirmation", m.statusMessage, m.statusIsError)
	}

	// Extra arguments: usage error, draft preserved.
	m.textArea.SetValue("/model a b")
	updated, cmd = m.handleSlashCommand("/model a b")
	m = updated.(Model)
	if cmd != nil {
		t.Fatal("usage error should not spawn a command")
	}
	if got := m.textArea.Value(); got != "/model a b" {
		t.Fatalf("usage error should keep the draft, got %q", got)
	}
	if !m.statusIsError {
		t.Fatal("usage error should be flagged as an error status")
	}
}

func TestSlashCommandReasoning(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "test/model-a", "/ws")

	// No argument: open the picker with the cursor on the active dial
	// ("default" while following the model's configuration).
	m.textArea.SetValue("/reasoning")
	updated, cmd := m.handleSlashCommand("/reasoning")
	m = updated.(Model)
	if cmd != nil {
		t.Fatal("bare /reasoning should not spawn a command")
	}
	if m.mode != ModeReasoningPicker {
		t.Fatalf("mode = %s, want reasoning_picker", m.mode)
	}
	if got := m.textArea.Value(); got != "" {
		t.Fatalf("bare /reasoning should clear the draft, got %q", got)
	}
	if m.reasoningFinder == nil {
		t.Fatal("missing reasoning picker")
	}
	if selected := m.reasoningFinder.Selected(); selected == nil || selected.Arg != "default" {
		t.Fatalf("picker cursor = %+v, want default", selected)
	}

	// Set an override: the ack arrives as a reasoningChangedMsg and the
	// header dial updates with the override marker.
	m.textArea.SetValue("/reasoning high")
	updated, cmd = m.handleSlashCommand("/reasoning high")
	m = updated.(Model)
	if cmd == nil {
		t.Fatal("/reasoning <level> should spawn a command")
	}
	if got := m.textArea.Value(); got != "" {
		t.Fatalf("/reasoning <level> should clear the draft, got %q", got)
	}
	msg, ok := cmd().(reasoningChangedMsg)
	if !ok {
		t.Fatalf("cmd returned %T, want reasoningChangedMsg", msg)
	}
	if msg.err != nil {
		t.Fatalf("reasoningChangedMsg err = %v", msg.err)
	}
	updatedModel, _ := m.Update(msg)
	m = updatedModel.(Model)
	if got := m.reasoningEffort; got != "high" {
		t.Fatalf("reasoningEffort = %q, want high", got)
	}
	if !m.reasoningOverridden {
		t.Fatal("reasoningOverridden = false, want true after /reasoning high")
	}

	// Clearing the override follows the model's implicit auto policy.
	m.textArea.SetValue("/reasoning default")
	updated, cmd = m.handleSlashCommand("/reasoning default")
	m = updated.(Model)
	if cmd == nil {
		t.Fatal("/reasoning default should spawn a command")
	}
	msg, ok = cmd().(reasoningChangedMsg)
	if !ok || msg.err != nil {
		t.Fatalf("default cmd = %+v (ok=%v, err=%v)", msg, ok, msg.err)
	}
	updatedModel, _ = m.Update(msg)
	m = updatedModel.(Model)
	if m.reasoningEffort != "auto" || m.reasoningOverridden || m.reasoningFallbackFrom != "" {
		t.Fatalf("dial = %q (overridden=%v, fallback=%q), want auto/config", m.reasoningEffort, m.reasoningOverridden, m.reasoningFallbackFrom)
	}
	if got := m.currentReasoningArg(); got != "default" {
		t.Errorf("active picker arg = %q, want default (not a pinned auto override)", got)
	}

	// Unknown level: the controller rejects and the draft is restored.
	m.textArea.SetValue("/reasoning extreme")
	updated, cmd = m.handleSlashCommand("/reasoning extreme")
	m = updated.(Model)
	msg, ok = cmd().(reasoningChangedMsg)
	if !ok {
		t.Fatalf("cmd returned %T, want reasoningChangedMsg", msg)
	}
	if msg.err == nil {
		t.Fatal("unknown level should be rejected by the controller")
	}
	updatedModel, _ = m.Update(msg)
	m = updatedModel.(Model)
	if got := m.textArea.Value(); got != "/reasoning extreme" {
		t.Fatalf("rejected command should restore the draft, got %q", got)
	}
	if !m.statusIsError {
		t.Fatal("rejected command should be flagged as an error status")
	}
	if m.reasoningEffort != "auto" || m.reasoningOverridden || m.reasoningFallbackFrom != "" || m.modelSettingPending {
		t.Fatalf("rejected command changed the dial: effort=%q overridden=%v fallback=%q pending=%v",
			m.reasoningEffort, m.reasoningOverridden, m.reasoningFallbackFrom, m.modelSettingPending)
	}

	// Extra arguments: usage error, no command spawned.
	m.textArea.SetValue("/reasoning high low")
	updated, cmd = m.handleSlashCommand("/reasoning high low")
	m = updated.(Model)
	if cmd != nil {
		t.Fatal("usage error should not spawn a command")
	}
	if got := m.textArea.Value(); got != "/reasoning high low" {
		t.Fatalf("usage error should keep the draft, got %q", got)
	}
}

func TestReasoningChangedEventKeepsNewerModelSetting(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "test/model-a", "/ws")
	m.SetModels([]ModelOption{
		{Provider: "test", Name: "model-a"},
		{Provider: "test", Name: "model-b", ReasoningLevels: []domain.ReasoningEffort{"off"}},
	})
	updateUI(&m, runtimeEventMsg{event: runtimeevent.RuntimeEvent{
		SessionID: ctrl.SessionID(), Sequence: 2, Kind: runtimeevent.KindReasoningChanged,
		Payload: mustPayload(t, runtimeevent.ReasoningChangedPayload{
			Effective:    domain.ReasoningSpec{Effort: "off"},
			FallbackFrom: "high",
			Model:        &runtimeevent.ModelSelection{Provider: "test", Name: "model-b", ContextWindow: 64000},
		}),
	}})
	assertFallback := func() {
		t.Helper()
		if m.modelName != "test/model-b" || m.contextWindow != 64000 || m.reasoningEffort != "off" ||
			m.reasoningOverridden || m.reasoningFallbackFrom != "high" {
			t.Fatalf("model=%q window=%d dial=%q overridden=%v fallback=%q; want test/model-b/64000 with off/config falling back from high",
				m.modelName, m.contextWindow, m.reasoningEffort, m.reasoningOverridden, m.reasoningFallbackFrom)
		}
	}
	assertFallback()

	// A delayed acknowledgement from the previous selection cannot restore
	// that model or override after the newer event was applied.
	updateUI(&m, reasoningChangedMsg{result: app.SetReasoningResult{
		Effective: domain.ReasoningSpec{Effort: "high"}, Overridden: true, EventSeq: 1,
		Model: &runtimeevent.ModelSelection{Provider: "test", Name: "model-a", ContextWindow: 128000},
	}})
	assertFallback()

	updated, _ := m.handleSlashCommand("/reasoning")
	picker := updated.(Model).reasoningFinder
	if picker == nil || picker.Selected() == nil || picker.Selected().Arg != "default" {
		t.Fatal("the fallback should select default, not a pinned off")
	}
	var choices []string
	for _, item := range picker.items {
		choices = append(choices, item.Value.Arg)
	}
	if !slices.Equal(choices, []string{"default", "off"}) {
		t.Fatalf("off-only model choices = %v, want [default off]", choices)
	}
}

func TestSlashCommandCompact(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "test/model-a", "/ws")

	// Schedule: the ack confirms with the current context estimate.
	m.contextOccupancy = 45200
	updated, cmd := m.handleSlashCommand("/compact")
	m = updated.(Model)
	if cmd == nil {
		t.Fatal("/compact should spawn a command")
	}
	if got := m.textArea.Value(); got != "" {
		t.Fatalf("/compact should clear the draft, got %q", got)
	}
	msg, ok := cmd().(compactRequestedMsg)
	if !ok || msg.err != nil {
		t.Fatalf("cmd = %+v (ok=%v, err=%v)", msg, ok, msg.err)
	}
	updatedModel, _ := m.Update(msg)
	m = updatedModel.(Model)
	if !strings.Contains(m.statusMessage, "Will compact") || !strings.Contains(m.statusMessage, "45k") {
		t.Fatalf("status = %q, want scheduling confirmation with estimate", m.statusMessage)
	}

	// Duplicate: reported as already pending.
	updated, cmd = m.handleSlashCommand("/compact")
	m = updated.(Model)
	msg, ok = cmd().(compactRequestedMsg)
	if !ok || msg.err != nil {
		t.Fatalf("cmd = %+v (ok=%v, err=%v)", msg, ok, msg.err)
	}
	if !msg.result.AlreadyPending {
		t.Fatal("duplicate /compact should report AlreadyPending")
	}
	updatedModel, _ = m.Update(msg)
	m = updatedModel.(Model)
	if !strings.Contains(m.statusMessage, "already scheduled") {
		t.Fatalf("status = %q, want already-pending notice", m.statusMessage)
	}

	// Arguments: usage error, draft preserved.
	m.textArea.SetValue("/compact now")
	updated, cmd = m.handleSlashCommand("/compact now")
	m = updated.(Model)
	if cmd != nil {
		t.Fatal("usage error should not spawn a command")
	}
	if got := m.textArea.Value(); got != "/compact now" {
		t.Fatalf("usage error should keep the draft, got %q", got)
	}
}

func TestQuestionOverlayFlow(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "test/model-a", "/ws")

	// A model question arrives: the overlay opens with the generic choice
	// list (checkbox mode, free-text row appended).
	questionID := domain.NewEventID()
	evt := runtimeevent.RuntimeEvent{
		Kind: runtimeevent.KindQuestionAsked,
		Payload: mustPayload(t, runtimeevent.QuestionAskedPayload{
			QuestionID: questionID,
			Text:       "which modules should the refactor cover?",
			Options: []domain.QuestionOption{
				{Label: "codec", Description: "most of the change"},
				{Label: "index", Description: "depends on codec"},
				{Label: "merge", Description: "can follow later"},
			},
			AllowMultiple: true,
		}),
	}
	updatedModel, _ := m.Update(runtimeEventMsg{event: evt})
	m = updatedModel.(Model)
	if m.mode != ModeQuestion {
		t.Fatalf("mode = %s, want question", m.mode)
	}
	if m.choiceList == nil || m.pendingQuestion == nil {
		t.Fatal("choice list not initialized")
	}
	// Skip the anti-fat-finger guard window so the keys below take effect.
	m.questionShownAt = time.Now().Add(-time.Second)

	// Toggle two options, then confirm: the answer goes to the controller.
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeySpace})
	m = updatedModel.(Model)
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyDown})
	m = updatedModel.(Model)
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyDown})
	m = updatedModel.(Model)
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeySpace})
	m = updatedModel.(Model)
	updatedModel, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updatedModel.(Model)
	if m.mode != ModeChat {
		t.Fatalf("mode = %s, want chat after confirm", m.mode)
	}
	if cmd == nil {
		t.Fatal("confirm should spawn the answer command")
	}
	msg, ok := cmd().(questionAnsweredMsg)
	if !ok {
		t.Fatalf("cmd returned %T, want questionAnsweredMsg", msg)
	}
	if msg.err != nil {
		t.Fatalf("answer delivery = %v", msg.err)
	}

	// A second question: Esc skips without touching the composer.
	evt.Payload = mustPayload(t, runtimeevent.QuestionAskedPayload{
		QuestionID: domain.NewEventID(),
		Text:       "proceed with the risky migration?",
		Options:    []domain.QuestionOption{{Label: "yes"}, {Label: "no"}},
	})
	updatedModel, _ = m.Update(runtimeEventMsg{event: evt})
	m = updatedModel.(Model)
	if m.mode != ModeQuestion {
		t.Fatalf("mode = %s, want question", m.mode)
	}
	m.questionShownAt = time.Now().Add(-time.Second)
	updatedModel, cmd = m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	m = updatedModel.(Model)
	if m.mode != ModeChat {
		t.Fatalf("mode = %s, want chat after skip", m.mode)
	}
	if cmd == nil {
		t.Fatal("skip should still answer the questioner")
	}
	if !strings.Contains(m.statusMessage, "skipped") {
		t.Fatalf("status = %q, want skip ack", m.statusMessage)
	}
}

func TestReasoningPickerFlow(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "test/model-a", "/ws")

	// Open the picker and move the cursor from "default" down to "high"
	// (default → auto → off → low → medium → high).
	updated, _ := m.handleSlashCommand("/reasoning")
	m = updated.(Model)
	for range 5 {
		updatedModel, _ := m.Update(tea.KeyMsg{Type: tea.KeyDown})
		m = updatedModel.(Model)
	}
	if got := m.reasoningFinder.Selected().Arg; got != "high" {
		t.Fatalf("cursor = %q, want high", got)
	}

	// Enter applies the selection through the controller; the header dial
	// picks up the override marker.
	updatedModel, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updatedModel.(Model)
	if m.mode != ModeChat {
		t.Fatalf("mode = %s, want chat after selection", m.mode)
	}
	if cmd == nil {
		t.Fatal("picker Enter should spawn the SetReasoning command")
	}
	msg, ok := cmd().(reasoningChangedMsg)
	if !ok || msg.err != nil {
		t.Fatalf("cmd = %+v (ok=%v, err=%v)", msg, ok, msg.err)
	}
	updatedModel, _ = m.Update(msg)
	m = updatedModel.(Model)
	if m.reasoningEffort != "high" || !m.reasoningOverridden {
		t.Fatalf("dial = %q (overridden=%v), want high/override", m.reasoningEffort, m.reasoningOverridden)
	}

	// Reopening puts the cursor on the override level; confirming the
	// active dial is a no-op ack instead of a controller round-trip.
	updated, _ = m.handleSlashCommand("/reasoning")
	m = updated.(Model)
	if got := m.reasoningFinder.Selected().Arg; got != "high" {
		t.Fatalf("reopened cursor = %q, want high", got)
	}
	updatedModel, cmd = m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updatedModel.(Model)
	if cmd != nil {
		t.Fatal("confirming the active dial should not spawn a command")
	}
	if !strings.Contains(m.statusMessage, "unchanged") {
		t.Fatalf("status = %q, want unchanged ack", m.statusMessage)
	}
	if m.reasoningEffort != "high" {
		t.Fatalf("dial = %q after unchanged ack, want high", m.reasoningEffort)
	}

	// Esc steps out one level at a time (insert → normal → closed) and
	// never touches the dial.
	updated, _ = m.handleSlashCommand("/reasoning")
	m = updated.(Model)
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	m = updatedModel.(Model)
	if m.mode != ModeReasoningPicker || !m.reasoningFinder.Normal() {
		t.Fatalf("first Esc should enter normal mode, mode = %s", m.mode)
	}
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	m = updatedModel.(Model)
	if m.mode != ModeChat {
		t.Fatalf("mode = %s, want chat after second Esc", m.mode)
	}
	if m.reasoningEffort != "high" {
		t.Fatalf("dial = %q after Esc, want high", m.reasoningEffort)
	}
}

func TestSlashCommandModelOpensPicker(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "test/model-a", "/ws")
	m.SetModels([]ModelOption{
		{Provider: "test", Name: "model-a", ContextWindow: 128000, WireAPI: "chat"},
		{Provider: "test", Name: "model-b", ContextWindow: 64000, WireAPI: "responses"},
	})

	// Bare /model opens the picker with the cursor on the active model.
	updated, cmd := m.handleSlashCommand("/model")
	m = updated.(Model)
	if cmd != nil {
		t.Fatal("opening the picker should not spawn a command")
	}
	if m.mode != ModeModelPicker {
		t.Fatalf("mode = %q, want model_picker", m.mode)
	}
	if m.modelFinder == nil || m.modelFinder.Selected() == nil ||
		m.modelFinder.Selected().Ref() != "test/model-a" {
		t.Fatalf("picker cursor = %+v, want the active model", m.modelFinder.Selected())
	}

	// j/k navigate in normal mode (Esc enters it from insert mode).
	updatedModel, _ := m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	m = updatedModel.(Model)
	if !m.modelFinder.Normal() {
		t.Fatal("Esc should enter normal mode")
	}
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'j'}})
	m = updatedModel.(Model)
	if got := m.modelFinder.Selected().Ref(); got != "test/model-b" {
		t.Fatalf("selected after j = %q, want test/model-b", got)
	}
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'k'}})
	m = updatedModel.(Model)
	if got := m.modelFinder.Selected().Ref(); got != "test/model-a" {
		t.Fatalf("selected after k = %q, want test/model-a", got)
	}

	// Enter on the second row switches the model.
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'j'}})
	m = updatedModel.(Model)
	updatedModel, cmd = m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updatedModel.(Model)
	if m.mode != ModeChat {
		t.Fatalf("mode after Enter = %q, want chat", m.mode)
	}
	if cmd == nil {
		t.Fatal("Enter should spawn the switch command")
	}
	msg, ok := cmd().(modelChangedMsg)
	if !ok {
		t.Fatalf("cmd returned %T, want modelChangedMsg", msg)
	}
	if msg.err != nil {
		t.Fatalf("modelChangedMsg err = %v", msg.err)
	}
	updatedModel, _ = m.Update(msg)
	m = updatedModel.(Model)
	if got := m.modelName; got != "test/model-b" {
		t.Fatalf("modelName = %q, want test/model-b", got)
	}
	if got := m.contextWindow; got != 60800 {
		t.Fatalf("contextWindow = %d, want 60800 (effective window from server)", got)
	}
}

func TestModelPickerEscCancels(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "test/model-a", "/ws")
	m.SetModels([]ModelOption{
		{Provider: "test", Name: "model-a", ContextWindow: 128000},
		{Provider: "test", Name: "model-b", ContextWindow: 64000},
	})
	updated, _ := m.handleSlashCommand("/model")
	m = updated.(Model)
	// Esc steps out one level at a time: insert → normal → closed.
	updatedModel, _ := m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	m = updatedModel.(Model)
	updatedModel, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	m = updatedModel.(Model)
	if cmd != nil {
		t.Fatal("Esc should not spawn a command")
	}
	if m.mode != ModeChat {
		t.Fatalf("mode after Esc = %q, want chat", m.mode)
	}
	if got := m.modelName; got != "test/model-a" {
		t.Fatalf("modelName = %q, want unchanged test/model-a", got)
	}
}

func TestSteerAckRemovesOptimisticEcho(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "test/model-a", "/ws")

	// Simulate a submitted prompt whose optimistic echo is visible.
	m.pendingSubmitID = m.blocks.AddPendingUserBlock("follow up")
	m.pendingSubmitPrompt = "follow up"

	updatedModel, _ := m.Update(promptSubmittedMsg{
		prompt: "follow up",
		result: app.SubmitResult{Steered: true, QueueLen: 2},
	})
	m = updatedModel.(Model)

	if m.pendingSubmitID != "" || m.pendingSubmitPrompt != "" {
		t.Fatal("steer ack must clear the pending submit tracking")
	}
	for _, id := range m.blocks.Order {
		if m.blocks.ByID[id].Content == "follow up" {
			t.Fatal("steered message must not stay in the transcript as a user block")
		}
	}
	if !strings.Contains(m.statusMessage, "Queued") || m.statusIsError {
		t.Fatalf("status = %q (error=%v), want queued hint", m.statusMessage, m.statusIsError)
	}
}

func TestFollowupAckRemovesOptimisticEcho(t *testing.T) {
	m := NewModel(newTestController(t), "test/model-a", "/ws")
	m.pendingSubmitID = m.blocks.AddPendingUserBlock("after this turn")

	// A client locally thought the session was idle, but the server queued
	// the followup after another client started a turn.
	updated, _ := m.Update(promptSubmittedMsg{
		prompt: "after this turn",
		result: app.SubmitResult{Followup: true, QueueLen: 1},
	})
	m = updated.(Model)
	if len(m.blocks.Order) != 0 {
		t.Fatalf("queued followup must not leave a transcript echo, got %v", m.blocks.Order)
	}
}

func TestSteerPanelLifecycle(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "test/model-a", "/ws")
	m.width = 100

	// steer.queued feeds the panel in order.
	for _, text := range []string{"first note", "second note"} {
		updatedModel, _ := m.handleRuntimeEvent(runtimeevent.RuntimeEvent{
			Sequence: 1,
			Kind:     runtimeevent.KindSteerQueued,
			Payload:  mustPayload(t, runtimeevent.SteerQueuedPayload{Text: text, QueueLen: len(m.pendingSteers) + 1}),
		})
		m = updatedModel
	}
	if len(m.pendingSteers) != 2 || m.pendingSteers[0].Text != "first note" {
		t.Fatalf("pendingSteers = %v", m.pendingSteers)
	}
	panel := m.renderSteerPanel()
	for _, want := range []string{"Steering (2 queued", "↳ first note", "↳ second note"} {
		if !strings.Contains(panel, want) {
			t.Fatalf("steer panel missing %q:\n%s", want, panel)
		}
	}

	// steer.injected drains head-first and appends the transcript block.
	updatedModel, _ := m.handleRuntimeEvent(runtimeevent.RuntimeEvent{
		Sequence: 2,
		Kind:     runtimeevent.KindSteerInjected,
		Payload:  mustPayload(t, runtimeevent.SteerInjectedPayload{Text: "first note"}),
	})
	m = updatedModel
	if len(m.pendingSteers) != 1 || m.pendingSteers[0].Text != "second note" {
		t.Fatalf("pendingSteers after inject = %v, want [second note]", m.pendingSteers)
	}
	found := false
	for _, id := range m.blocks.Order {
		if m.blocks.ByID[id].Content == "first note" && m.blocks.ByID[id].Kind == BlockKindUser {
			found = true
		}
	}
	if !found {
		t.Fatal("injected steer must append a user block to the transcript")
	}
}

func TestSteerPanelFlushesOnTurnStarted(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "test/model-a", "/ws")
	m.pendingSteers = []domain.QueuedPrompt{{Text: "leftover"}}
	m.pendingFollowups = []domain.QueuedPrompt{{Text: "leftover", Followup: true}, {Text: "later", Followup: true}}

	// The relayed leftovers come back as the new turn's prompt: the panel
	// must flush instead of double-showing them alongside the user block.
	updatedModel, _ := m.handleRuntimeEvent(runtimeevent.RuntimeEvent{
		Sequence: 3,
		Kind:     runtimeevent.KindTurnStarted,
		Payload:  mustPayload(t, runtimeevent.TurnStartedPayload{TurnIndex: 2, Prompt: "leftover"}),
	})
	m = updatedModel
	if len(m.pendingSteers) != 0 {
		t.Fatalf("pendingSteers after turn start = %v, want flushed", m.pendingSteers)
	}
	if len(m.pendingFollowups) != 1 || m.pendingFollowups[0].Text != "later" {
		t.Fatalf("legacy followups after turn start = %v, want [later]", m.pendingFollowups)
	}
}

func TestSteerPanelRebuildsFromSnapshot(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "test/model-a", "/ws")
	updatedModel, _ := m.handleSnapshot(snapshotMsg{snapshot: app.Snapshot{
		State:         app.ControllerStateRunning,
		PendingSteers: []string{"kept"},
	}})
	m = updatedModel.(Model)
	if len(m.pendingSteers) != 1 || m.pendingSteers[0].Text != "kept" {
		t.Fatalf("pendingSteers from snapshot = %v", m.pendingSteers)
	}
}

func TestVersionedSteerPanel(t *testing.T) {
	m := NewModel(newTestController(t), "test/model-a", "/ws")
	first := domain.QueuedPrompt{ID: domain.NewMessageID(), Text: "same"}
	second := domain.QueuedPrompt{ID: domain.NewMessageID(), Text: first.Text}
	followup := domain.QueuedPrompt{ID: domain.NewMessageID(), Text: first.Text, Followup: true}
	later := domain.QueuedPrompt{ID: domain.NewMessageID(), Text: first.Text, Followup: true}

	applySnapshot := func(snap app.Snapshot) {
		t.Helper()
		updated, _ := m.handleSnapshot(snapshotMsg{snapshot: snap})
		m = updated.(Model)
	}
	applyEvent := func(seq uint64, kind runtimeevent.RuntimeEventKind, payload any) {
		t.Helper()
		m, _ = m.handleRuntimeEvent(runtimeevent.RuntimeEvent{
			Sequence: seq, Kind: kind, Payload: mustPayload(t, payload),
		})
	}
	assertQueue := func(steers, followups []domain.QueuedPrompt) {
		t.Helper()
		if !slices.Equal(m.pendingSteers, steers) || !slices.Equal(m.pendingFollowups, followups) {
			t.Fatalf("pending queues = %v / %v, want %v / %v", m.pendingSteers, m.pendingFollowups, steers, followups)
		}
	}

	snap := app.Snapshot{
		State:            app.ControllerStateRunning,
		EventSeq:         100,
		QueueRevision:    5,
		PendingPrompts:   []domain.QueuedPrompt{first, second, followup, later},
		PendingSteers:    []string{"legacy mirror"},
		PendingFollowups: []string{"legacy mirror"},
	}
	applySnapshot(snap)
	assertQueue([]domain.QueuedPrompt{first, second}, []domain.QueuedPrompt{followup, later})
	if m.lastEventSeq != 0 {
		t.Fatalf("snapshot advanced the event cursor to %d", m.lastEventSeq)
	}

	// Queue changes covered by the snapshot can replay above event_seq.
	applyEvent(101, runtimeevent.KindSteerQueued, runtimeevent.SteerQueuedPayload{ID: later.ID, Revision: 5, Text: later.Text, Queue: "followup"})
	applyEvent(102, runtimeevent.KindSteerDequeued, runtimeevent.SteerDequeuedPayload{IDs: []domain.MessageID{first.ID}, Revision: 5, Reason: runtimeevent.SteerCleared})
	assertQueue([]domain.QueuedPrompt{first, second}, []domain.QueuedPrompt{followup, later})

	// A different client withdraws one of two same-text steers, then one
	// followup is relayed. A turn start with matching text removes nothing else.
	applyEvent(103, runtimeevent.KindSteerDequeued, runtimeevent.SteerDequeuedPayload{IDs: []domain.MessageID{second.ID}, Revision: 6, Reason: runtimeevent.SteerWithdrawn})
	applyEvent(104, runtimeevent.KindSteerDequeued, runtimeevent.SteerDequeuedPayload{IDs: []domain.MessageID{followup.ID}, Revision: 7, Reason: runtimeevent.SteerRelayed})
	applyEvent(105, runtimeevent.KindTurnStarted, runtimeevent.TurnStartedPayload{Prompt: followup.Text})
	applySnapshot(snap) // a slower snapshot must not resurrect withdrawals
	assertQueue([]domain.QueuedPrompt{first}, []domain.QueuedPrompt{later})

	applyEvent(106, runtimeevent.KindSteerDequeued, runtimeevent.SteerDequeuedPayload{IDs: []domain.MessageID{first.ID}, Revision: 8, Reason: runtimeevent.SteerClaimedForModel})
	newSteer := domain.QueuedPrompt{ID: domain.NewMessageID(), Text: first.Text}
	queued := runtimeevent.SteerQueuedPayload{ID: newSteer.ID, Revision: 9, Text: newSteer.Text}
	applyEvent(107, runtimeevent.KindSteerQueued, queued)
	applyEvent(108, runtimeevent.KindSteerQueued, queued)
	injected := runtimeevent.SteerInjectedPayload{MessageID: first.ID, Text: first.Text}
	applyEvent(109, runtimeevent.KindSteerInjected, injected)
	applyEvent(110, runtimeevent.KindSteerInjected, injected)
	assertQueue([]domain.QueuedPrompt{newSteer}, []domain.QueuedPrompt{later})
	if len(m.blocks.Order) != 2 {
		t.Fatalf("expected the relayed turn and one injected transcript block, got %v", m.blocks.Order)
	}

	applyEvent(111, runtimeevent.KindSteerDequeued, runtimeevent.SteerDequeuedPayload{IDs: []domain.MessageID{newSteer.ID, later.ID}, Revision: 10, Reason: runtimeevent.SteerCleared})
	applySnapshot(app.Snapshot{QueueRevision: 10, PendingSteers: []string{"legacy mirror"}})
	applyEvent(112, runtimeevent.KindSteerQueued, queued)
	assertQueue(nil, nil)
}

func newQueueTestClient(t *testing.T, model domain.Model) client.Client {
	t.Helper()
	// The controller reconstructs the continued run from SQLite at a relay.
	store, err := session.OpenSQLiteStore(t.Context(), filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	return newTestRuntime(t, model, store)
}

// Each model call either finishes normally when released or stays active
// until stopped. This makes the finish/relay races deterministic.
type queueTestModel struct {
	inner   domain.Model
	started chan chan struct{}
}

func (g queueTestModel) Stream(ctx context.Context, req domain.ModelRequest) (domain.ModelStream, error) {
	finish := make(chan struct{})
	select {
	case g.started <- finish:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	select {
	case <-finish:
		return g.inner.Stream(ctx, req)
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func receiveQueueTest[T any](t *testing.T, ctx context.Context, ch <-chan T) T {
	t.Helper()
	select {
	case value, ok := <-ch:
		if !ok {
			t.Fatal("runtime channel closed")
		}
		return value
	case <-ctx.Done():
		t.Fatal(ctx.Err())
		var zero T
		return zero
	}
}

func TestTUIStopAcrossRelayTurn(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	gate := queueTestModel{started: make(chan chan struct{})}
	c := newQueueTestClient(t, gate)
	m := NewModel(c, "test/model-a", "/ws")
	events, err := c.SubscribeEvents(ctx, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.SubmitPrompt(ctx, "first turn", nil); err != nil {
		t.Fatal(err)
	}
	_ = receiveQueueTest(t, ctx, gate.started)
	queued, err := c.SubmitFollowup(ctx, "relay turn")
	if err != nil || !queued.Followup {
		t.Fatalf("followup = %+v, %v", queued, err)
	}
	first, err := c.RequestSnapshot(ctx)
	if err != nil || first.TurnID.IsZero() {
		t.Fatalf("initial snapshot = %+v, %v", first, err)
	}
	updated, _ := m.Update(snapshotMsg{snapshot: first})
	m = updated.(Model)
	wantQueue := []domain.QueuedPrompt{{ID: queued.QueueID, Text: "relay turn", Followup: true}}
	if !slices.Equal(m.pendingFollowups, wantQueue) {
		t.Fatalf("initial followup queue = %v", m.pendingFollowups)
	}

	// Capture two actions against the first turn. Run only plain Ctrl+C;
	// its retained followup starts a new, still-blocked turn.
	m.textArea.SetValue("/stop --clear-queue")
	updated, lateClear := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(Model)
	updated, stop := m.Update(tea.KeyMsg{Type: tea.KeyCtrlC})
	m = updated.(Model)
	if stop == nil || lateClear == nil {
		t.Fatal("stop actions must dispatch CAS commands")
	}
	ack, ok := stop().(turnStoppedMsg)
	if !ok || ack.err != nil || ack.clearQueue || ack.turnID != first.TurnID || len(ack.result.ClearedIDs) != 0 {
		t.Fatalf("plain stop = %+v", ack)
	}
	updated, _ = m.Update(ack)
	m = updated.(Model)
	if !slices.Equal(m.pendingFollowups, wantQueue) || m.queueRevision != queued.QueueRevision {
		t.Fatal("stop acknowledgement changed the pending projection")
	}
	_ = receiveQueueTest(t, ctx, gate.started)
	for m.turnID == first.TurnID {
		evt := receiveQueueTest(t, ctx, events)
		updated, _ = m.Update(runtimeEventMsg{event: evt})
		m = updated.(Model)
	}
	newTurn := m.turnID
	if newTurn.IsZero() || m.controllerState != app.ControllerStateRunning || len(m.pendingFollowups) != 0 {
		t.Fatalf("relay projection = %s %s, pending %v", newTurn, m.controllerState, m.pendingFollowups)
	}
	kept, err := c.SubmitFollowup(ctx, "keep this for the new turn")
	if err != nil || !kept.Followup {
		t.Fatalf("new-turn followup = %+v, %v", kept, err)
	}

	late, ok := lateClear().(turnStoppedMsg)
	if !ok || late.turnID != first.TurnID || !errors.Is(late.err, app.ErrStopTurnChanged) {
		t.Fatalf("late stop-and-clear = %+v", late)
	}
	updated, _ = m.Update(late)
	m = updated.(Model)
	if m.turnID != newTurn || !strings.Contains(m.statusMessage, "no stop or queue clear was applied") {
		t.Fatalf("late stop feedback = %q, turn %s", m.statusMessage, m.turnID)
	}
	actual, err := c.RequestSnapshot(ctx)
	if err != nil || actual.TurnID != newTurn || actual.State != app.ControllerStateRunning ||
		len(actual.PendingPrompts) != 1 || actual.PendingPrompts[0].ID != kept.QueueID {
		t.Fatalf("late stop touched the new turn or queue: %+v, %v", actual, err)
	}
}

func TestTUIWithdrawAndClearPendingPrompts(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	gate := queueTestModel{started: make(chan chan struct{})}
	c := newQueueTestClient(t, gate)
	m := NewModel(c, "test/model-a", "/ws")
	m.width = 100
	events, err := c.SubscribeEvents(ctx, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.SubmitPrompt(ctx, "start", nil); err != nil {
		t.Fatal(err)
	}
	_ = receiveQueueTest(t, ctx, gate.started)
	steer, err := c.SubmitPrompt(ctx, "same text", nil)
	if err != nil {
		t.Fatal(err)
	}
	withdrawn, err := c.SubmitPrompt(ctx, "same text", nil)
	if err != nil {
		t.Fatal(err)
	}
	followup, err := c.SubmitFollowup(ctx, "same text")
	if err != nil {
		t.Fatal(err)
	}
	snap, err := c.RequestSnapshot(ctx)
	if err != nil {
		t.Fatal(err)
	}
	updated, _ := m.Update(snapshotMsg{snapshot: snap})
	m = updated.(Model)
	panel := m.renderSteerPanel()
	for _, id := range []domain.MessageID{steer.QueueID, withdrawn.QueueID, followup.QueueID} {
		if id.IsZero() || !strings.Contains(panel, id.String()) {
			t.Fatalf("queue misses ID %s: %s", id, panel)
		}
	}
	submit := func(text string) tea.Cmd {
		m.textArea.SetValue(text)
		updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
		m = updated.(Model)
		return cmd
	}
	for _, invalid := range []string{"/withdraw", "/withdraw same text", "/withdraw 2", "/stop --clear"} {
		if cmd := submit(invalid); cmd != nil || !m.statusIsError || m.textArea.Value() != invalid {
			t.Fatalf("invalid command %q dispatched or did not show usage", invalid)
		}
	}
	applyDequeue := func(revision uint64, reason runtimeevent.SteerDequeueReason) {
		t.Helper()
		for {
			evt := receiveQueueTest(t, ctx, events)
			updated, _ := m.Update(runtimeEventMsg{event: evt})
			m = updated.(Model)
			if evt.Kind != runtimeevent.KindSteerDequeued {
				continue
			}
			var payload runtimeevent.SteerDequeuedPayload
			if err := json.Unmarshal(evt.Payload, &payload); err != nil || payload.Revision != revision || payload.Reason != reason {
				t.Fatalf("dequeue = %+v, %v; want %s at %d", payload, err, reason, revision)
			}
			return
		}
	}
	withdraw := submit("/withdraw " + withdrawn.QueueID.String())
	if withdraw == nil {
		t.Fatal("/withdraw did not dispatch")
	}
	ack, ok := withdraw().(promptWithdrawnMsg)
	if !ok || ack.err != nil {
		t.Fatalf("withdrawal = %+v", ack)
	}
	updated, _ = m.Update(ack)
	m = updated.(Model)
	if m.queueRevision != snap.QueueRevision || len(m.pendingSteers) != 2 || len(m.pendingFollowups) != 1 {
		t.Fatal("withdrawal ack applied an optimistic queue mutation")
	}
	applyDequeue(snap.QueueRevision+1, runtimeevent.SteerWithdrawn)
	if len(m.pendingSteers) != 1 || m.pendingSteers[0].ID != steer.QueueID || len(m.pendingFollowups) != 1 {
		t.Fatalf("withdrawal touched a different same-text prompt: %v / %v", m.pendingSteers, m.pendingFollowups)
	}

	clearQueue := submit("/stop --clear-queue")
	if clearQueue == nil {
		t.Fatal("/stop --clear-queue did not dispatch")
	}
	stopped, ok := clearQueue().(turnStoppedMsg)
	if !ok || stopped.err != nil || !stopped.clearQueue || stopped.turnID != snap.TurnID ||
		!slices.Equal(stopped.result.ClearedIDs, []domain.MessageID{steer.QueueID, followup.QueueID}) {
		t.Fatalf("stop-and-clear = %+v", stopped)
	}
	updated, _ = m.Update(stopped)
	m = updated.(Model)
	if m.queueRevision != snap.QueueRevision+1 || len(m.pendingSteers) != 1 || len(m.pendingFollowups) != 1 ||
		!strings.Contains(m.statusMessage, "Cleared 2 queued prompts") {
		t.Fatalf("clear ack = queue %d %v / %v, status %q", m.queueRevision, m.pendingSteers, m.pendingFollowups, m.statusMessage)
	}
	applyDequeue(snap.QueueRevision+2, runtimeevent.SteerCleared)
	if len(m.pendingSteers) != 0 || len(m.pendingFollowups) != 0 {
		t.Fatal("authoritative clear did not empty both queues")
	}
	for m.controllerState != app.ControllerStateIdle {
		updated, _ = m.Update(runtimeEventMsg{event: receiveQueueTest(t, ctx, events)})
		m = updated.(Model)
	}
	final, err := c.RequestSnapshot(ctx)
	if err != nil || final.State != app.ControllerStateIdle || final.TurnID != snap.TurnID || len(final.PendingPrompts) != 0 {
		t.Fatalf("clear unexpectedly relayed a prompt: %+v, %v", final, err)
	}
}

func TestTUIWithdrawalLosesToRelay(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	gate := queueTestModel{
		inner:   fakes.NewFakeModel(fakes.ScriptEntry{Text: "done", StopReason: domain.StopEndTurn}),
		started: make(chan chan struct{}),
	}
	c := newQueueTestClient(t, gate)
	m := NewModel(c, "test/model-a", "/ws")
	if _, err := c.SubmitPrompt(ctx, "first turn", nil); err != nil {
		t.Fatal(err)
	}
	finish := receiveQueueTest(t, ctx, gate.started)
	queued, err := c.SubmitFollowup(ctx, "already being delivered")
	if err != nil || !queued.Followup {
		t.Fatalf("followup = %+v, %v", queued, err)
	}
	snap, err := c.RequestSnapshot(ctx)
	if err != nil {
		t.Fatal(err)
	}
	updated, _ := m.Update(snapshotMsg{snapshot: snap})
	m = updated.(Model)
	m.textArea.SetValue("/withdraw " + queued.QueueID.String())
	updated, withdraw := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(Model)
	if withdraw == nil {
		t.Fatal("/withdraw did not dispatch")
	}
	close(finish)
	_ = receiveQueueTest(t, ctx, gate.started)

	ack, ok := withdraw().(promptWithdrawnMsg)
	if !ok || !errors.Is(ack.err, app.ErrPromptNotPending) {
		t.Fatalf("late withdrawal = %+v", ack)
	}
	updated, refresh := m.Update(ack)
	m = updated.(Model)
	if refresh == nil || !strings.Contains(m.statusMessage, "no longer pending") || m.textArea.Value() != "" ||
		m.queueRevision != queued.QueueRevision || len(m.pendingFollowups) != 1 {
		t.Fatalf("late withdrawal = status %q, draft %q, queue %v at %d", m.statusMessage, m.textArea.Value(), m.pendingFollowups, m.queueRevision)
	}
	updated, _ = m.Update(refresh())
	m = updated.(Model)
	if m.queueRevision != queued.QueueRevision+1 || len(m.pendingFollowups) != 0 || m.turnID != snap.TurnID {
		t.Fatalf("queue-only recovery did not respect the separate projections: queue %v at %d, turn %s", m.pendingFollowups, m.queueRevision, m.turnID)
	}
}

type queueSnapshotClient struct {
	client.Client
	snapshot app.Snapshot
	requests int
}

func (c *queueSnapshotClient) RequestSnapshot(context.Context) (client.Snapshot, error) {
	c.requests++
	return c.snapshot, nil
}

func TestQueueRevisionGapRecoversFromSnapshot(t *testing.T) {
	ctrl := &queueSnapshotClient{Client: newTestController(t)}
	sid := ctrl.SessionID()
	m := NewModel(ctrl, "test/model-a", "/ws")
	events := make(chan runtimeevent.RuntimeEvent)
	close(events) // waitForEvent commands can be inspected without blocking.
	m.eventsCh = events
	update := func(msg tea.Msg) tea.Cmd {
		updated, cmd := m.Update(msg)
		m = updated.(Model)
		return cmd
	}
	event := func(seq uint64, kind runtimeevent.RuntimeEventKind, payload any) tea.Cmd {
		return update(runtimeEventMsg{gen: m.eventsGen, event: runtimeevent.RuntimeEvent{
			SessionID: sid, Sequence: seq, Kind: kind, Payload: mustPayload(t, payload),
		}})
	}
	snapshotFromBatch := func(cmd tea.Cmd) tea.Msg {
		t.Helper()
		if cmd == nil {
			t.Fatal("gap did not schedule a command")
		}
		batch, ok := cmd().(tea.BatchMsg)
		if !ok || len(batch) != 2 {
			t.Fatalf("expected one event read and one snapshot, got %v", batch)
		}
		if _, ok := batch[0]().(runtimeEventsClosedMsg); !ok {
			t.Fatal("gap stopped the live event reader")
		}
		return batch[1]()
	}
	assertQueue := func(rev uint64, want ...domain.QueuedPrompt) {
		t.Helper()
		if m.queueRevision != rev || !slices.Equal(m.pendingSteers, want) || len(m.pendingFollowups) != 0 {
			t.Fatalf("queue at revision %d = %v / %v, want revision %d with %v",
				m.queueRevision, m.pendingSteers, m.pendingFollowups, rev, want)
		}
	}

	old := domain.QueuedPrompt{ID: domain.NewMessageID(), Text: "old"}
	kept := domain.QueuedPrompt{ID: domain.NewMessageID(), Text: "kept"}
	ctrl.snapshot = app.Snapshot{
		SessionID: sid, ModelName: "model-a", QueueRevision: 5, PendingPrompts: []domain.QueuedPrompt{old},
	}
	initial := update(initialSnapshotMsg{gen: m.eventsGen})
	if initial == nil {
		t.Fatal("initial snapshot was not scheduled")
	}
	initialReply := initial()
	cmd := event(101, runtimeevent.KindSteerQueued, runtimeevent.SteerQueuedPayload{
		Revision: 5, ID: old.ID, Text: old.Text,
	})
	if cmd == nil {
		t.Fatal("gap during startup stopped the live event reader")
	}
	if _, ok := cmd().(runtimeEventsClosedMsg); !ok {
		t.Fatal("gap during startup did not reuse the in-flight snapshot")
	}
	assertQueue(0)
	update(initialReply)

	// The dequeue at 7 cannot be applied without 6. Capture its snapshot
	// before delivering another gap, as if the reply was delayed in transit.
	ctrl.snapshot = app.Snapshot{SessionID: sid, QueueRevision: 7}
	first := snapshotFromBatch(event(102, runtimeevent.KindSteerDequeued, runtimeevent.SteerDequeuedPayload{
		Revision: 7, IDs: []domain.MessageID{old.ID}, Reason: runtimeevent.SteerCleared,
	}))
	assertQueue(5, old)
	cmd = event(103, runtimeevent.KindSteerQueued, runtimeevent.SteerQueuedPayload{
		Revision: 8, ID: kept.ID, Text: kept.Text,
	})
	if cmd == nil {
		t.Fatal("a second gap stopped the live event reader")
	}
	if _, ok := cmd().(runtimeEventsClosedMsg); !ok || ctrl.requests != 2 {
		t.Fatal("a second gap scheduled a concurrent snapshot")
	}
	assertQueue(5, old)

	liveModel := m.modelName
	retry := update(first)
	assertQueue(5, old)
	if retry == nil {
		t.Fatal("snapshot that did not cover the second gap must schedule one follow-up")
	}
	ctrl.snapshot = app.Snapshot{
		SessionID: sid, EventSeq: 200, ModelName: "do not replace live metadata",
		QueueRevision: 8, PendingPrompts: []domain.QueuedPrompt{kept},
	}
	if cmd := update(retry()); cmd != nil || m.snapshotInFlight || ctrl.requests != 3 {
		t.Fatal("fresh snapshot did not finish recovery")
	}
	assertQueue(8, kept)
	if m.lastEventSeq != 103 || m.modelName != liveModel {
		t.Fatal("queue recovery replaced live state or advanced the event cursor")
	}

	for seq, rev := range []uint64{8, 9} {
		cmd := event(104+uint64(seq), runtimeevent.KindSteerDequeued, runtimeevent.SteerDequeuedPayload{
			Revision: rev, IDs: []domain.MessageID{kept.ID}, Reason: runtimeevent.SteerCleared,
		})
		if _, ok := cmd().(runtimeEventsClosedMsg); !ok {
			t.Fatalf("replay or contiguous dequeue at revision %d requested a snapshot", rev)
		}
		if rev == 8 {
			assertQueue(8, kept)
		}
	}
	assertQueue(9)

	// If the backend returned an old snapshot even though the request was
	// started after the gap, do not resurrect old entries or retry in a loop.
	stale := snapshotFromBatch(event(107, runtimeevent.KindSteerQueued, runtimeevent.SteerQueuedPayload{
		Revision: 11, ID: old.ID, Text: old.Text,
	}))
	if cmd := update(stale); cmd != nil || m.snapshotInFlight {
		t.Fatal("a stale snapshot without a new gap caused another request")
	}
	assertQueue(9)
}

func TestSlashCommandModelFailureRestoresDraft(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "test/model-a", "/ws")

	updatedModel, _ := m.Update(modelChangedMsg{command: "/model oops", err: fmt.Errorf("boom")})
	m = updatedModel.(Model)
	if got := m.textArea.Value(); got != "/model oops" {
		t.Fatalf("failure should restore the draft, got %q", got)
	}
	if !m.statusIsError {
		t.Fatal("failure should be flagged as an error status")
	}
	if got := m.modelName; got != "test/model-a" {
		t.Fatalf("modelName = %q, want unchanged test/model-a", got)
	}
}

func TestApprovalResolvedEventClearsOnlyMatchingOverlay(t *testing.T) {
	m := NewModel(newTestController(t), "model", "/ws")
	pending := runtimeevent.ApprovalRequestedPayload{ApprovalID: domain.NewEventID(), CallID: domain.NewToolCallID()}
	m.showApprovalOverlay(pending)
	m.controllerState = app.ControllerStateAwaitingApproval
	m.turnEventSeq = 10
	resolve := func(sequence uint64, approvalID domain.EventID, callID domain.ToolCallID, reviewer string) {
		evt := toolEvent(t, runtimeevent.KindApprovalResolved, map[string]any{
			"approval_id": approvalID, "call_id": callID, "decision": domain.DecisionAllow,
			"reviewer": reviewer, "reason": "approval decision",
		})
		evt.Sequence = sequence
		updateUI(&m, runtimeEventMsg{event: evt})
	}

	resolve(11, domain.NewEventID(), pending.CallID, "auto_review")
	resolve(12, pending.ApprovalID, domain.NewToolCallID(), "human")
	resolve(9, pending.ApprovalID, pending.CallID, "human")
	if m.pendingApproval == nil || m.mode != ModeApproval || m.controllerState != app.ControllerStateAwaitingApproval || m.turnEventSeq != 10 {
		t.Fatalf("unrelated or stale resolution changed the pending approval: mode=%s state=%s seq=%d", m.mode, m.controllerState, m.turnEventSeq)
	}

	resolve(13, pending.ApprovalID, pending.CallID, "human")
	if m.pendingApproval != nil || m.mode != ModeChat || m.controllerState != app.ControllerStateRunning {
		t.Fatalf("matching resolution did not clear the pending approval: mode=%s state=%s", m.mode, m.controllerState)
	}
	resolve(14, domain.NewEventID(), domain.NewToolCallID(), "auto_review")
	if m.mode != ModeChat || m.pendingApproval != nil || m.turnEventSeq != 13 {
		t.Fatal("an auto-review without a pending request must not open an approval overlay or advance its watermark")
	}
}

// TestApprovalRequestedPinsViewportToTail locks in the fix for the
// invisible-approval bug: the overlay renders at the bottom (composer
// area), so a user who scrolled up to read earlier output must be pulled
// back to the tail when the approval arrives — otherwise the decision
// prompt stays below the fold until a manual scroll.
func TestApprovalRequestedPinsViewportToTail(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")
	m.width, m.height = 80, 20
	// Fill a long transcript and scroll away from the tail.
	m = fillTranscript(t, m, 50)
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyPgUp})
	m = updated.(Model)
	if m.followTail {
		t.Fatal("PgUp should have paused follow-tail")
	}
	scrolledOffset := m.viewport.YOffset

	payload := mustPayload(t, runtimeevent.ApprovalRequestedPayload{
		ApprovalID: domain.NewEventID(),
		CallID:     domain.NewToolCallID(),
		ToolName:   "run_cmd",
		Risk:       domain.R2,
	})
	updated, _ = m.handleRuntimeEvent(runtimeevent.RuntimeEvent{Sequence: m.lastEventSeq + 1, Kind: runtimeevent.KindApprovalRequested, Payload: payload})
	m = updated.(Model)
	if m.mode != ModeApproval || m.pendingApproval == nil {
		t.Fatalf("approval overlay not armed: mode=%s pending=%v", m.mode, m.pendingApproval)
	}
	if !m.followTail {
		t.Fatal("approval request must resume follow-tail")
	}
	if m.viewport.YOffset <= scrolledOffset {
		t.Fatalf("viewport not pinned to tail: YOffset=%d (scrolled=%d)", m.viewport.YOffset, scrolledOffset)
	}
	maxOffset := max(0, m.viewport.TotalLineCount()-m.viewport.Height)
	if m.viewport.YOffset != maxOffset {
		t.Fatalf("viewport YOffset=%d, want bottom %d", m.viewport.YOffset, maxOffset)
	}
}

// TestQuestionAskedPinsViewportToTail is the ask_user counterpart of the
// approval pin: the question panel also replaces the composer at the
// bottom and must pull a scrolled-up user back to the tail.
func TestQuestionAskedPinsViewportToTail(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")
	m.width, m.height = 80, 20
	m = fillTranscript(t, m, 50)
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyPgUp})
	m = updated.(Model)
	if m.followTail {
		t.Fatal("PgUp should have paused follow-tail")
	}
	scrolledOffset := m.viewport.YOffset

	payload := mustPayload(t, runtimeevent.QuestionAskedPayload{
		QuestionID: domain.NewEventID(),
		Text:       "Which option?",
		Options: []domain.QuestionOption{
			{Label: "A", Description: "first"},
			{Label: "B", Description: "second"},
		},
	})
	updated, _ = m.handleRuntimeEvent(runtimeevent.RuntimeEvent{Sequence: m.lastEventSeq + 1, Kind: runtimeevent.KindQuestionAsked, Payload: payload})
	m = updated.(Model)
	if m.mode != ModeQuestion || m.pendingQuestion == nil {
		t.Fatalf("question overlay not armed: mode=%s pending=%v", m.mode, m.pendingQuestion)
	}
	if !m.followTail {
		t.Fatal("question request must resume follow-tail")
	}
	if m.viewport.YOffset <= scrolledOffset {
		t.Fatalf("viewport not pinned to tail: YOffset=%d (scrolled=%d)", m.viewport.YOffset, scrolledOffset)
	}
}

func TestApprovalOverlayNavigation(t *testing.T) {
	m := Model{theme: NoColorTheme(), blocks: NewBlockIndex()}
	m.showApprovalOverlay(runtimeevent.ApprovalRequestedPayload{ApprovalID: domain.NewEventID()})
	for _, step := range []struct {
		key  tea.KeyMsg
		want int
	}{
		{tea.KeyMsg{Type: tea.KeyRight}, 1},
		{tea.KeyMsg{Type: tea.KeyTab}, 1},
		{tea.KeyMsg{Type: tea.KeyShiftTab}, 0},
		{tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'j'}}, 1},
		{tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'k'}}, 0},
		{tea.KeyMsg{Type: tea.KeyUp}, 0},
	} {
		if cmd := updateUI(&m, step.key); cmd != nil || m.approvalCursor != step.want || m.mode != ModeApproval {
			t.Fatalf("%s: cursor=%d, want %d; mode=%s, want approval", step.key, m.approvalCursor, step.want, m.mode)
		}
	}
}

func TestApprovalOverlayRendersFieldsAndOptions(t *testing.T) {
	m := Model{theme: NoColorTheme(), width: 80}
	m.pendingApproval = &runtimeevent.ApprovalRequestedPayload{
		ApprovalID:  domain.NewEventID(),
		CallID:      domain.NewToolCallID(),
		ToolName:    "run_cmd",
		Risk:        domain.R2,
		Description: "Run `make test`",
		AskReason:   "Writes outside the workspace",
		Consequence: "Can modify local files",
		ArgsHash:    "0123456789abcdef",
		ReadPaths:   []string{"./src"},
		WritePaths:  []string{"./out"},
	}
	view := m.renderApprovalOverlay()
	for _, want := range []string{
		"Approval Required", "R2 (write)", "run_cmd", "make test",
		"./src", "./out", "1. Allow once", "2. Deny", "Ctrl+C", "y/n",
		"Reason: Writes outside the workspace", "Can modify local files", "▍",
	} {
		if !strings.Contains(view, want) {
			t.Fatalf("approval overlay missing %q:\n%s", want, view)
		}
	}
	for _, unexpected := range []string{"3.", "Always", "0123456789ab"} {
		if strings.Contains(view, unexpected) {
			t.Fatalf("overlay must not display %q:\n%s", unexpected, view)
		}
	}
}

func TestApprovalOverlayStructuresRunCmdDescription(t *testing.T) {
	m := Model{theme: NoColorTheme(), width: 100, workspace: "/ws"}
	m.pendingApproval = &runtimeevent.ApprovalRequestedPayload{
		ApprovalID: domain.NewEventID(),
		CallID:     domain.NewToolCallID(),
		ToolName:   "run_cmd",
		Risk:       domain.R3,
		Description: "Run; 'sh' '-c' 'which mycli'; env[none]; cwd='.'; timeout=120000ms; " +
			"network=loopback-only; shell=R3; note[检查 mycli 是否安装]; args_hash=a47946448cfa",
		ReadPaths:  []string{"/ws"},
		WritePaths: []string{"/ws"},
	}
	view := m.renderApprovalOverlay()
	// Action keeps the command, metadata folds into one dim row, the note
	// stands alone, and the workspace root collapses to a relative label.
	for _, want := range []string{
		"Run 'sh' '-c' 'which mycli'",
		"cwd=. · timeout=120000ms · network=loopback-only",
		"检查 mycli 是否安装",
		"workspace (.)",
	} {
		if !strings.Contains(view, want) {
			t.Fatalf("structured overlay missing %q:\n%s", want, view)
		}
	}
	if strings.Contains(view, "args_hash") {
		t.Fatalf("overlay must drop the args_hash segment:\n%s", view)
	}
}

type approvalTestClient struct {
	client.Client
	id         domain.SessionID
	settings   client.ApprovalSettings
	setErr     error
	resolveErr error
	changes    []testPermissionChange
	binding    client.ApprovalBinding
	decision   domain.Decision
}

type testPermissionChange struct {
	sessionID domain.SessionID
	mode      string
	confirmed bool
}

func (c *approvalTestClient) SessionID() domain.SessionID { return c.id }
func (c *approvalTestClient) State() app.ControllerState  { return app.ControllerStateIdle }

func (c *approvalTestClient) ApprovalMode(context.Context) (client.ApprovalSettings, error) {
	return c.settings, nil
}

func (c *approvalTestClient) SetApprovalMode(_ context.Context, mode string, confirmed bool) (client.ApprovalSettings, error) {
	c.changes = append(c.changes, testPermissionChange{sessionID: c.id, mode: mode, confirmed: confirmed})
	if c.setErr != nil {
		return client.ApprovalSettings{}, c.setErr
	}
	c.settings.Mode = mode
	return c.settings, nil
}

func (c *approvalTestClient) ResolveApproval(_ context.Context, binding client.ApprovalBinding, decision domain.Decision) error {
	c.binding, c.decision = binding, decision
	return c.resolveErr
}

func updateUI(m *Model, msg tea.Msg) tea.Cmd {
	updated, cmd := m.Update(msg)
	*m = updated.(Model)
	return cmd
}

func submitUISlash(m *Model, draft string) tea.Cmd {
	m.textArea.SetValue(draft)
	return updateUI(m, tea.KeyMsg{Type: tea.KeyEnter})
}

func applyUICommand(t *testing.T, m *Model, cmd tea.Cmd) {
	t.Helper()
	if cmd == nil {
		t.Fatal("expected a UI command")
	}
	updateUI(m, cmd())
}

func TestPermissionsCommandSwitchesSessionPresets(t *testing.T) {
	c := &approvalTestClient{
		id:       domain.NewSessionID(),
		settings: client.ApprovalSettings{Mode: "request-approval", FullAccessAllowed: true},
	}
	m := NewModel(c, "model", "/ws")
	m.width, m.height = 100, 24
	m.SetTheme(NoColorTheme())

	applyUICommand(t, &m, submitUISlash(&m, "/permissions"))
	for _, want := range []string{"Session permissions: request-approval", "auto-review", "full-access"} {
		if !strings.Contains(m.View(), want) {
			t.Fatalf("missing %q in permissions menu:\n%s", want, m.View())
		}
	}
	if got := frameLines(m.View()); got != m.height {
		t.Fatalf("permissions menu frame = %d lines, want %d", got, m.height)
	}
	updateUI(&m, tea.KeyMsg{Type: tea.KeyDown})
	applyUICommand(t, &m, updateUI(&m, tea.KeyMsg{Type: tea.KeyEnter}))
	if m.statusIsError || !strings.Contains(m.statusMessage, "auto-review") {
		t.Fatalf("menu change feedback = %q (error=%t)", m.statusMessage, m.statusIsError)
	}
	applyUICommand(t, &m, submitUISlash(&m, "/permissions request-approval"))
	want := []testPermissionChange{
		{sessionID: c.id, mode: "auto-review"},
		{sessionID: c.id, mode: "request-approval"},
	}
	if !slices.Equal(c.changes, want) {
		t.Fatalf("SetApprovalMode calls = %+v, want %+v", c.changes, want)
	}
}

func TestPermissionsFullAccessRequiresSeparateConfirmation(t *testing.T) {
	for _, arg := range []string{"", " full-access"} {
		t.Run("/permissions"+arg, func(t *testing.T) {
			c := &approvalTestClient{
				id:       domain.NewSessionID(),
				settings: client.ApprovalSettings{Mode: "auto-review", FullAccessAllowed: true},
			}
			m := NewModel(c, "model", "/ws")
			m.width, m.height = 90, 24
			m.altScreen = arg == ""
			applyUICommand(t, &m, submitUISlash(&m, "/permissions"+arg))
			if arg == "" {
				updateUI(&m, tea.KeyMsg{Type: tea.KeyDown})
				if cmd := updateUI(&m, tea.KeyMsg{Type: tea.KeyEnter}); cmd != nil {
					t.Fatal("selecting full-access must only open the warning")
				}
			}
			for _, want := range []string{"Enable full-access", "without sandboxing or approval", "Y = confirm"} {
				if !strings.Contains(m.View(), want) {
					t.Fatalf("missing %q in confirmation:\n%s", want, m.View())
				}
			}
			for _, key := range []tea.KeyMsg{
				{Type: tea.KeyEnter},
				{Type: tea.KeyRunes, Runes: []rune{'y'}, Paste: true},
			} {
				if cmd := updateUI(&m, key); cmd != nil || len(c.changes) != 0 {
					t.Fatalf("%s must not confirm full-access", key)
				}
			}
			key := tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'y'}}
			applyUICommand(t, &m, updateUI(&m, key))
			want := []testPermissionChange{{sessionID: c.id, mode: "full-access", confirmed: true}}
			if !slices.Equal(c.changes, want) || m.mode != ModeChat || m.statusIsError {
				t.Fatalf("confirmed full-access: calls=%+v mode=%s status=%q", c.changes, m.mode, m.statusMessage)
			}
		})
	}
}

func TestPermissionsSessionBinding(t *testing.T) {
	for _, rebindAfterConfirm := range []bool{false, true} {
		t.Run(fmt.Sprintf("after-confirm=%t", rebindAfterConfirm), func(t *testing.T) {
			c := &approvalTestClient{
				id:       domain.NewSessionID(),
				settings: client.ApprovalSettings{Mode: "request-approval", FullAccessAllowed: true},
			}
			m := NewModel(c, "model", "/ws")
			m.sessionID = c.id
			applyUICommand(t, &m, submitUISlash(&m, "/permissions full-access"))
			confirm := tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'y'}}
			if rebindAfterConfirm {
				write := updateUI(&m, confirm)
				if cmd := submitUISlash(&m, "/new"); cmd != nil {
					t.Fatal("TUI would rebind its client while a permissions write was pending")
				}
				m.textArea.SetValue("next prompt")
				if cmd := updateUI(&m, tea.KeyMsg{Type: tea.KeyEnter}); cmd != nil || m.textArea.Value() != "next prompt" {
					t.Fatal("a prompt raced with the permissions write or the draft was lost")
				}
				c.id = domain.NewSessionID()
				applyUICommand(t, &m, write)
			} else {
				c.id = domain.NewSessionID()
				if cmd := updateUI(&m, confirm); cmd != nil || m.mode != ModeChat {
					t.Fatal("confirmation survived a client rebind")
				}
			}
			if len(c.changes) != 0 {
				t.Fatalf("stale confirmation reached SetApprovalMode: %+v", c.changes)
			}
		})
	}
}

func TestPermissionsOpenDuringSessionSwitchDoesNotLoad(t *testing.T) {
	c := &approvalTestClient{id: domain.NewSessionID()}
	m := NewModel(c, "model", "/ws")
	if cmd := submitUISlash(&m, "/new"); cmd == nil {
		t.Fatal("/new did not schedule a session switch")
	}
	if cmd := submitUISlash(&m, "/permissions full-access"); cmd != nil || m.mode != ModeChat || !m.statusIsError {
		t.Fatal("permissions opened while /new could still rebind the client")
	}
}

func TestPermissionsRejectUnavailableOrBusy(t *testing.T) {
	c := &approvalTestClient{id: domain.NewSessionID(), settings: client.ApprovalSettings{Mode: "request-approval"}}
	m := NewModel(c, "model", "/ws")
	applyUICommand(t, &m, submitUISlash(&m, "/permissions full-access"))
	if !m.statusIsError || m.mode != ModeChat || len(c.changes) != 0 {
		t.Fatalf("unavailable full-access opened or wrote: mode=%s calls=%+v", m.mode, c.changes)
	}
	if cmd := submitUISlash(&m, "/permissions full-access --yes"); cmd != nil || !m.statusIsError {
		t.Fatal("the command accepted a confirmation override")
	}
	c.setErr = errors.New("session is busy")
	applyUICommand(t, &m, submitUISlash(&m, "/permissions auto-review"))
	if !m.statusIsError || !strings.Contains(m.statusMessage, "session is busy") || c.settings.Mode != "request-approval" {
		t.Fatalf("busy rejection not surfaced: status=%q mode=%s", m.statusMessage, c.settings.Mode)
	}
}

func TestPermissionsLateLoadDoesNotReopenConfirmation(t *testing.T) {
	c := &approvalTestClient{
		id:       domain.NewSessionID(),
		settings: client.ApprovalSettings{Mode: "request-approval", FullAccessAllowed: true},
	}
	m := NewModel(c, "model", "/ws")
	stale := submitUISlash(&m, "/permissions full-access")
	updateUI(&m, tea.KeyMsg{Type: tea.KeyEsc})
	menu := submitUISlash(&m, "/permissions")
	applyUICommand(t, &m, stale)
	if cmd := updateUI(&m, tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'y'}}); cmd != nil {
		t.Fatal("a cancelled full-access load armed the new dialog")
	}
	applyUICommand(t, &m, menu)
	if m.mode != ModePermissions || m.permissionsDialog.menu == nil || len(c.changes) != 0 {
		t.Fatal("the latest permissions menu was not shown")
	}
}

func TestApprovalKeyboardSendsBoundDecision(t *testing.T) {
	for _, tt := range []struct {
		key    tea.KeyMsg
		cursor int
		want   domain.Decision
	}{
		{key: tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'1'}}, want: domain.DecisionAllow},
		{key: tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'2'}}, want: domain.DecisionDeny},
		{key: tea.KeyMsg{Type: tea.KeyEsc}, want: domain.DecisionDeny},
		{key: tea.KeyMsg{Type: tea.KeyEnter}, cursor: 1, want: domain.DecisionDeny},
	} {
		t.Run(tt.key.String(), func(t *testing.T) {
			c := &approvalTestClient{id: domain.NewSessionID()}
			m := NewModel(c, "model", "/ws")
			m.sessionID = c.id
			binding := client.ApprovalBinding{ApprovalID: domain.NewEventID(), CallID: domain.NewToolCallID(), ArgsHash: "call-hash"}
			m.pendingApproval = &runtimeevent.ApprovalRequestedPayload{ApprovalID: binding.ApprovalID, CallID: binding.CallID, ArgsHash: binding.ArgsHash}
			m.mode = ModeApproval
			m.approvalCursor = tt.cursor

			for _, retired := range []rune{'a', 't', '3', '4'} {
				if cmd := updateUI(&m, tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{retired}}); cmd != nil || m.mode != ModeApproval {
					t.Fatalf("retired key %q acted on the pending request", retired)
				}
			}
			cmd := updateUI(&m, tt.key)
			if cmd == nil || m.mode != ModeChat {
				t.Fatalf("decision did not issue the RPC and hide the card: mode=%s", m.mode)
			}
			updateUI(&m, cmd())
			if c.binding != binding || c.decision != tt.want {
				t.Fatalf("ResolveApproval = (%+v, %q), want (%+v, %q)", c.binding, c.decision, binding, tt.want)
			}
		})
	}
}

func TestApprovalResolutionErrorRestoresPendingCard(t *testing.T) {
	c := &approvalTestClient{id: domain.NewSessionID(), resolveErr: errors.New("approval rejected")}
	m := NewModel(c, "model", "/ws")
	m.sessionID = c.id
	pending := runtimeevent.ApprovalRequestedPayload{ApprovalID: domain.NewEventID(), CallID: domain.NewToolCallID(), ArgsHash: "hash"}
	m.showApprovalOverlay(pending)
	m.approvalShownAt = time.Now().Add(-2 * approvalDecisionGuard)
	decision := updateUI(&m, tea.KeyMsg{Type: tea.KeyEsc})
	if decision == nil {
		t.Fatal("deny did not issue the RPC")
	}
	if refresh := updateUI(&m, decision()); refresh == nil || !m.statusIsError || m.mode != ModeApproval ||
		m.pendingApproval == nil || m.pendingApproval.ApprovalID != pending.ApprovalID {
		t.Fatalf("failed approval resolution did not restore the decision and refresh the snapshot: mode=%s status=%q", m.mode, m.statusMessage)
	}
}

func TestSpinnerRunsOnlyWhileBusy(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")

	// While idle a stray tick must not start a chain.
	updated, cmd := m.Update(spinner.TickMsg{Time: time.Now(), ID: m.spinner.ID()})
	m = updated.(Model)
	if cmd != nil || m.spinning {
		t.Fatal("spinner should not tick while idle")
	}

	// A busy event starts the chain.
	updated, cmd = m.Update(runtimeEventMsg{event: runtimeevent.RuntimeEvent{Kind: runtimeevent.KindModelRequestStarted}})
	m = updated.(Model)
	if !m.spinning || cmd == nil {
		t.Fatal("busy turn did not start the spinner")
	}

	// Ticks keep flowing while busy.
	updated, cmd = m.Update(spinner.TickMsg{Time: time.Now(), ID: m.spinner.ID()})
	m = updated.(Model)
	if cmd == nil {
		t.Fatal("spinner chain stopped while busy")
	}

	// Once the turn idles, the next tick stops the chain.
	updated, _ = m.Update(runtimeEventMsg{event: runtimeevent.RuntimeEvent{Kind: runtimeevent.KindTurnFinished}})
	m = updated.(Model)
	updated, cmd = m.Update(spinner.TickMsg{Time: time.Now(), ID: m.spinner.ID()})
	m = updated.(Model)
	if cmd != nil || m.spinning {
		t.Fatal("spinner chain did not stop after idle")
	}
}

func TestToolRunningSummaryShowsSpinnerAndElapsed(t *testing.T) {
	m := Model{theme: NoColorTheme(), spinner: spinner.New(spinner.WithSpinner(spinner.MiniDot))}
	m.SetIcons(PlainIcons())
	block := &TranscriptBlock{
		Kind:      BlockKindTool,
		Title:     "run_cmd",
		Status:    "running",
		StartedAt: time.Now().Add(-2 * time.Second),
	}
	summary := m.renderToolSummary(block)
	if !strings.Contains(summary, "run_cmd") || !strings.Contains(summary, "2s") {
		t.Fatalf("running summary = %q, want tool name and elapsed time", summary)
	}

	block.Status = "success"
	block.Detail = "42ms"
	summary = m.renderToolSummary(block)
	if !strings.Contains(summary, "✓") || !strings.Contains(summary, "42ms") {
		t.Fatalf("success summary = %q, want ✓ and duration", summary)
	}
}

func TestStreamingBlockShowsCaret(t *testing.T) {
	idx := NewBlockIndex()
	payload := mustPayload(t, runtimeevent.ModelTextDeltaPayload{Delta: "half"})
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Turn: 2, Kind: runtimeevent.KindModelTextDelta, Payload: payload})
	block, ok := idx.Get("stream-2-1")
	if !ok {
		t.Fatal("missing stream block")
	}
	view := Model{theme: NoColorTheme()}.renderBlock(block)
	if !strings.Contains(view, "▌") {
		t.Fatalf("streaming block missing caret: %q", view)
	}

	// Finalized blocks lose the caret.
	ApplyRuntimeEvent(idx, runtimeevent.RuntimeEvent{Turn: 2, Kind: runtimeevent.KindModelResponseCompleted})
	view = Model{theme: NoColorTheme()}.renderBlock(block)
	if strings.Contains(view, "▌") {
		t.Fatalf("finalized block still has caret: %q", view)
	}
}

func TestCompletionCandidatesFiltering(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")

	m.textArea.SetValue("/")
	if got, want := len(m.completionCandidates()), len(slashCommands)-1; got != want {
		t.Fatalf("\"/\" candidates = %d, want %d (without resume-task)", got, want)
	}
	if !m.completionVisible() {
		t.Fatal("completion should be visible for \"/\"")
	}

	m.textArea.SetValue("/re")
	names := []string{}
	for _, c := range m.completionCandidates() {
		names = append(names, c.name)
	}
	if len(names) != 3 || names[0] != "/resume" || names[1] != "/rewind" || names[2] != "/reasoning" {
		t.Fatalf("\"/re\" candidates = %v, want [/resume /rewind /reasoning]", names)
	}

	m.textArea.SetValue("/resu")
	names = []string{}
	for _, c := range m.completionCandidates() {
		names = append(names, c.name)
	}
	if len(names) != 1 || names[0] != "/resume" {
		t.Fatalf("\"/resu\" candidates = %v, want [/resume]", names)
	}

	m.textArea.SetValue("/x")
	if got := m.completionCandidates(); got != nil {
		t.Fatalf("\"/x\" candidates = %v, want nil", got)
	}

	m.textArea.SetValue("/per")
	if cmd, ok := m.currentCompletion(); !ok || cmd.name != "/permissions" || m.isExecutableCommand("/rules") {
		t.Fatalf("completion = %q, want /permissions and no /rules command", cmd.name)
	}

	// Completion ends once the command name is finished typing.
	m.textArea.SetValue("/resume sess_abc")
	if got := m.completionCandidates(); got != nil {
		t.Fatalf("candidates after space = %v, want nil", got)
	}
}

func TestCompletionNavigationAndTabApply(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")
	m.textArea.SetValue("/")

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyDown})
	m = updated.(Model)
	if m.completionCursor != 1 {
		t.Fatalf("cursor after Down = %d, want 1", m.completionCursor)
	}
	updated, _ = m.Update(tea.KeyMsg{Type: tea.KeyUp})
	m = updated.(Model)
	if m.completionCursor != 0 {
		t.Fatalf("cursor after Up = %d, want 0", m.completionCursor)
	}
	// Wrap around upwards.
	updated, _ = m.Update(tea.KeyMsg{Type: tea.KeyUp})
	m = updated.(Model)
	if want := len(m.completionCandidates()) - 1; m.completionCursor != want {
		t.Fatalf("cursor wrap = %d, want %d", m.completionCursor, want)
	}

	// Tab applies the selected command without submitting.
	m.textArea.SetValue("/ses")
	updated, _ = m.Update(tea.KeyMsg{Type: tea.KeyTab})
	m = updated.(Model)
	if got := m.textArea.Value(); got != "/sessions" {
		t.Fatalf("Tab applied %q, want /sessions", got)
	}
	if len(m.blocks.Order) != 0 {
		t.Fatal("Tab must not submit")
	}

	// Argument-taking commands get a trailing space.
	m.textArea.SetValue("/res")
	updated, _ = m.Update(tea.KeyMsg{Type: tea.KeyTab})
	m = updated.(Model)
	if got := m.textArea.Value(); got != "/resume " {
		t.Fatalf("Tab applied %q, want \"/resume \"", got)
	}
}

func TestEnterCompletesPartialCommandBeforeSubmit(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")
	m.textArea.SetValue("/he")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(Model)
	if cmd != nil {
		t.Fatal("Enter on a partial command must not submit")
	}
	if got := m.textArea.Value(); got != "/help" {
		t.Fatalf("Enter completed to %q, want /help", got)
	}

	// A full command name submits and opens help.
	updated, _ = m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(Model)
	if m.mode != ModeHelp {
		t.Fatalf("submitting /help should open help, mode=%s", m.mode)
	}
}

func TestResumeTaskCompletionAndSubmission(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")
	m.plan = domain.Plan{Items: []domain.PlanItem{{Goal: "Verify", Status: domain.PlanItemBlocked, Blocker: "Sign in"}}}
	m.textArea.SetValue("/resume-t")
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(Model)
	if cmd != nil || m.textArea.Value() != domain.ResumeTaskCommand {
		t.Fatalf("completion = %q, want %q without submitting", m.textArea.Value(), domain.ResumeTaskCommand)
	}
	_, cmd = m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	if cmd == nil {
		t.Fatal("resume did not dispatch a prompt")
	}
	// The real controller is not blocked (only the view is). It must
	// reject the prompt, proving the view sent it through to the server.
	result, ok := cmd().(promptSubmittedMsg)
	if !ok || result.prompt != domain.ResumeTaskCommand || result.err == nil {
		t.Fatalf("resume submission = %+v, want server rejection for an unblocked session", result)
	}
}

func TestEscDismissesCompletionUntilDraftChanges(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")
	m.textArea.SetValue("/")

	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	m = updated.(Model)
	if m.completionVisible() {
		t.Fatal("Esc did not dismiss completion")
	}

	// Typing again re-arms the popup.
	updated, _ = m.Update(tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune{'h'}})
	m = updated.(Model)
	if !m.completionVisible() {
		t.Fatal("completion did not re-arm after typing")
	}
}

func TestHelpOverlayListsAllCommands(t *testing.T) {
	m := Model{theme: NoColorTheme(), width: 100}
	// The full content is the source of truth; the overlay windows it.
	content := strings.Join(m.helpContentLines(), "\n")
	for _, want := range []string{"Loom TUI Help", "Keyboard", "Commands", "Enter", "Ctrl+R", "Ctrl+N"} {
		if !strings.Contains(content, want) {
			t.Fatalf("help content missing %q:\n%s", want, content)
		}
	}
	for _, c := range slashCommands {
		if !strings.Contains(content, c.usage) {
			t.Fatalf("help content missing command %q:\n%s", c.usage, content)
		}
	}
}

// The keyboard section renders key names from the live keymap, so a user
// override can never leave the help text documenting the wrong binding.
func TestHelpOverlayReflectsKeymapOverrides(t *testing.T) {
	m := Model{theme: NoColorTheme(), width: 100}
	overrides := map[string]map[string]string{
		string(ContextChat): {string(ActionSearchTranscript): "ctrl+s"},
	}
	var warnings []string
	m.keymap, warnings = DefaultKeymap().WithOverrides(overrides)
	if len(warnings) != 0 {
		t.Fatalf("unexpected keymap warnings: %v", warnings)
	}
	content := strings.Join(m.helpContentLines(), "\n")
	if !strings.Contains(content, "Ctrl+S") {
		t.Fatalf("help does not reflect the overridden binding:\n%s", content)
	}
	if strings.Contains(content, "Ctrl+F") {
		t.Fatalf("help still shows the overridden default binding:\n%s", content)
	}
}

// Scrolling makes the off-screen tail of the help reachable; the frame
// stays windowed at the reserved height while scrolling.
func TestHelpOverlayWindowedAndScrollable(t *testing.T) {
	m := Model{theme: NoColorTheme(), width: 100, height: 24}
	total := len(m.helpContentLines())
	if total <= m.helpVisibleRows() {
		t.Fatalf("total rows %d must exceed the window %d for this test", total, m.helpVisibleRows())
	}
	top := m.renderHelpOverlay()
	if strings.Contains(top, "/doctor") {
		t.Fatal("/doctor should be off-screen at the top of the help window")
	}
	// Scroll to the bottom via the key handler.
	for i := 0; i < total; i++ {
		updated, _ := m.handleHelpKey(tea.KeyMsg{Type: tea.KeyPgDown})
		m = updated.(Model)
	}
	bottom := m.renderHelpOverlay()
	if !strings.Contains(bottom, "/doctor") {
		t.Fatalf("scrolled help window missing command tail:\n%s", bottom)
	}
	// The reservation consumes the very lines the renderer emits — the
	// inline frame can never over- or under-reserve.
	if got, want := lipgloss.Height(bottom), len(m.helpBandLines()); got != want {
		t.Fatalf("rendered help height = %d, reserved lines %d", got, want)
	}
	// Closing keys still dismiss the dialog.
	updated, _ := m.handleHelpKey(tea.KeyMsg{Type: tea.KeyEsc})
	m = updated.(Model)
	if m.mode != ModeChat {
		t.Fatal("Esc did not close the help dialog")
	}
	// Reopening starts at the top, matching how listings reset their scroll.
	ctrl := newTestController(t)
	m = NewModel(ctrl, "model", "/ws")
	m.helpScroll = 4 // stale scroll left over from the previous open
	updatedModel, _ := m.handleSlashCommand("/help")
	m = updatedModel.(Model)
	if m.mode != ModeHelp {
		t.Fatal("/help did not reopen the dialog")
	}
	if m.helpScroll != 0 {
		t.Fatalf("reopened help keeps stale scroll %d", m.helpScroll)
	}
}

func TestRuntimeEventsFromOtherSessionsAreIgnored(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")

	first := domain.NewSessionID()
	payload := mustPayload(t, runtimeevent.TurnStartedPayload{TurnIndex: 1, Prompt: "hello"})
	updated, _ := m.Update(runtimeEventMsg{event: runtimeevent.RuntimeEvent{SessionID: first, Sequence: 1, Kind: runtimeevent.KindTurnStarted, Payload: payload}})
	m = updated.(Model)
	if m.sessionID != first {
		t.Fatalf("unbound UI did not adopt session %s", first)
	}
	if len(m.blocks.Order) != 1 {
		t.Fatalf("block count = %d, want 1", len(m.blocks.Order))
	}

	other := domain.NewSessionID()
	updated, _ = m.Update(runtimeEventMsg{event: runtimeevent.RuntimeEvent{SessionID: other, Sequence: 2, Kind: runtimeevent.KindTurnStarted, Payload: payload}})
	m = updated.(Model)
	if m.sessionID != first {
		t.Fatalf("session hijacked by foreign event: %s", m.sessionID)
	}
	if len(m.blocks.Order) != 1 {
		t.Fatalf("foreign session event added blocks: %v", m.blocks.Order)
	}
}

func TestToggleReasoningAtClick(t *testing.T) {
	m := Model{theme: NoColorTheme(), width: 80, height: 24, mode: ModeChat}
	m.blocks = NewBlockIndex()
	m.viewport = lineView{Width: 80, Height: 10}
	m.blocks.Add(&TranscriptBlock{ID: "u1", Kind: BlockKindUser, Title: "You", Content: "hello", Done: true})
	m.blocks.Add(&TranscriptBlock{ID: "a1", Kind: BlockKindAssistant, Title: "Assistant", Content: "answer one", StreamReasoning: "chain of thought", Done: true})
	m.blocks.Add(&TranscriptBlock{ID: "a2", Kind: BlockKindAssistant, Title: "Assistant", Content: "answer two", Done: true})
	m.syncTranscript()

	assistant, _ := m.blocks.Get("a1")
	rowOf := func(id string) int { return m.blockOffsets[id] + 1 } // +1: header row

	// Clicking the assistant block with reasoning expands it; clicking again collapses.
	updated, _ := m.handleMouse(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, Y: rowOf("a1")})
	m = updated.(Model)
	if !assistant.ReasoningExpanded {
		t.Fatal("click on reasoning block should expand the reasoning")
	}
	updated, _ = m.handleMouse(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, Y: rowOf("a1")})
	m = updated.(Model)
	if assistant.ReasoningExpanded {
		t.Fatal("second click should collapse the reasoning")
	}

	// Blocks without reasoning and rows above the transcript ignore clicks.
	updated, _ = m.handleMouse(tea.MouseMsg{Action: tea.MouseActionPress, Button: tea.MouseButtonLeft, Y: rowOf("a2")})
	m = updated.(Model)
	if assistant.ReasoningExpanded {
		t.Fatal("click on a block without reasoning must not toggle anything")
	}
	if m.toggleReasoningAt(0) {
		t.Fatal("click on the header row must not toggle anything")
	}
}

// Blocks get a blank separator row between logical sections; consecutive
// tool calls stay packed so a retry burst still reads as one list.
func TestSyncTranscriptSeparatesSectionsButPacksToolRuns(t *testing.T) {
	m := Model{theme: NoColorTheme(), width: 80, height: 30}
	m.blocks = NewBlockIndex()
	m.viewport = lineView{Width: 80, Height: 20}
	m.blocks.Add(&TranscriptBlock{ID: "u1", Kind: BlockKindUser, Title: "You", Content: "q", Done: true})
	m.blocks.Add(&TranscriptBlock{ID: "a1", Kind: BlockKindAssistant, Title: "Assistant", Content: "lead in", Done: true})
	m.blocks.Add(&TranscriptBlock{ID: "t1", Kind: BlockKindTool, Title: "run_cmd", Status: "success", Done: true})
	m.blocks.Add(&TranscriptBlock{ID: "t2", Kind: BlockKindTool, Title: "run_cmd", Status: "success", Done: true})
	m.blocks.Add(&TranscriptBlock{ID: "a2", Kind: BlockKindAssistant, Title: "Assistant", Content: "answer", Done: true})
	m.syncTranscript()

	// u1(1) + blank + a1(1) + blank + t1(1) t2(1) + blank + a2(1)
	wantOffsets := map[string]int{"u1": 0, "a1": 2, "t1": 4, "t2": 5, "a2": 7}
	for id, want := range wantOffsets {
		if got := m.blockOffsets[id]; got != want {
			t.Fatalf("blockOffsets[%s] = %d, want %d", id, got, want)
		}
	}
	if got := m.viewport.TotalLineCount(); got != 8 {
		t.Fatalf("transcript rows = %d, want 8 (2 blanks): offsets=%v", got, m.blockOffsets)
	}
}

func TestReasoningBlockThemeContrast(t *testing.T) {
	dark := DefaultTheme()
	light := LightTheme()
	if dark.ReasoningBlock.GetBackground() == light.ReasoningBlock.GetBackground() {
		t.Fatal("dark and light reasoning panels must use different background colors")
	}
	if dark.ReasoningBlock.GetBackground() == nil {
		t.Fatal("dark theme reasoning block must have a panel background")
	}
	if _, isNoColor := NoColorTheme().ReasoningBlock.GetBackground().(lipgloss.NoColor); !isNoColor {
		t.Fatalf("no-color reasoning block must not paint a background, got %v", NoColorTheme().ReasoningBlock.GetBackground())
	}
}

// Fragments of one escape sequence must come back as a single read, so the
// input parser never sees a lone ESC byte (which it would misread as the
// Escape key and turn the rest of the sequence into text). The reader
// understands sequence shape, so the inter-byte gap does not matter.
func TestAnsiSeqReaderReassemblesFragments(t *testing.T) {
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	defer w.Close()
	rd := newInputReader(r)

	seq := []byte("\x1b[<65;47;16M")
	go func() {
		for _, b := range seq {
			if _, err := w.Write([]byte{b}); err != nil {
				return
			}
			time.Sleep(time.Millisecond)
		}
	}()

	buf := make([]byte, 64)
	n, err := rd.Read(buf)
	if err != nil {
		t.Fatalf("Read: %v", err)
	}
	if got := string(buf[:n]); got != string(seq) {
		t.Fatalf("read = %q, want the whole sequence %q", got, seq)
	}
}

// A severed head/tail pair is reassembled even when the tail arrives much
// later than any debounce window would allow (as long as it beats the
// escape-hatch timeout).
func TestAnsiSeqReaderWaitsForSlowTail(t *testing.T) {
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	defer w.Close()
	rd := newInputReader(r)

	go func() {
		if _, err := w.Write([]byte("\x1b")); err != nil {
			return
		}
		time.Sleep(escapeKeyTimeout / 2)
		_, _ = w.Write([]byte("[<65;47;16M"))
	}()

	buf := make([]byte, 64)
	n, err := rd.Read(buf)
	if err != nil {
		t.Fatalf("Read: %v", err)
	}
	if got := string(buf[:n]); got != "\x1b[<65;47;16M" {
		t.Fatalf("read = %q, want the whole sequence", got)
	}
}

// Plain text passes through immediately, and a manual ESC keypress is
// delivered after the escape-hatch timeout rather than being stuck.
func TestAnsiSeqReaderPassthroughAndLoneEsc(t *testing.T) {
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	defer w.Close()
	rd := newInputReader(r)

	if _, err := w.Write([]byte("ab")); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 64)
	n, err := rd.Read(buf)
	if err != nil {
		t.Fatalf("Read: %v", err)
	}
	if got := string(buf[:n]); got != "ab" {
		t.Fatalf("read = %q, want %q", got, "ab")
	}

	// A lone ESC is forwarded after the timeout (parser maps it to the
	// Escape key).
	if _, err := w.Write([]byte("\x1b")); err != nil {
		t.Fatal(err)
	}
	n, err = rd.Read(buf)
	if err != nil {
		t.Fatalf("Read: %v", err)
	}
	if got := string(buf[:n]); got != "\x1b" {
		t.Fatalf("lone ESC read = %q, want ESC byte", got)
	}
}

// Sequence-boundary detection: CSI, SS3, X10 mouse, OSC and Alt+char.
func TestSeqComplete(t *testing.T) {
	cases := []struct {
		in   string
		want bool
	}{
		{"\x1b", false},
		{"\x1b[", false},
		{"\x1b[<", false},
		{"\x1b[<65;47;16", false},
		{"\x1b[<65;47;16M", true},
		{"\x1b[<65;47;16m", true},
		{"\x1b[A", true},
		{"\x1b[200~", true},
		{"\x1b[M", false},
		{"\x1b[MaO0", true},
		{"\x1bO", false},
		{"\x1bOA", true},
		{"\x1b]", false},
		{"\x1b]11;rgb:0000/0000/0000\x07", true},
		{"\x1b]11;rgb:0000\x1b\\", true},
		{"\x1bx", true},
	}
	for _, tt := range cases {
		if got := seqComplete([]byte(tt.in)); got != tt.want {
			t.Errorf("seqComplete(%q) = %v, want %v", tt.in, got, tt.want)
		}
	}
}

func TestSparkleSpinner(t *testing.T) {
	t.Setenv("TERM", "xterm-256color")
	sp := sparkleSpinner()
	want := []string{"·", "✢", "✳", "✶", "✻", "✽"}
	if strings.Join(sp.Frames, "") != strings.Join(want, "") {
		t.Fatalf("frames = %q, want %q", sp.Frames, want)
	}
	// Every frame must stay single-width so the indicator never shifts the
	// label that follows it.
	for _, f := range sp.Frames {
		if lipgloss.Width(f) != 1 {
			t.Fatalf("frame %q width = %d, want 1", f, lipgloss.Width(f))
		}
	}
	if sp.FPS <= 0 {
		t.Fatalf("FPS = %v, want a positive interval", sp.FPS)
	}
}

func TestSparkleSpinnerGhosttyDegrades(t *testing.T) {
	t.Setenv("TERM", "xterm-ghostty")
	sp := sparkleSpinner()
	if got := sp.Frames[len(sp.Frames)-1]; got != "✻" {
		t.Fatalf("ghostty peak frame = %q, want ✻ (U+273D mis-renders there)", got)
	}
}

func TestGradientColors(t *testing.T) {
	colors := gradientColors("#e69875", "#dbbc7f", 6)
	if len(colors) != 6 {
		t.Fatalf("gradient length = %d, want 6", len(colors))
	}
	if colors[0] != "#e69875" || colors[5] != "#dbbc7f" {
		t.Fatalf("gradient endpoints = %v, want exact endpoints", colors)
	}
	// Midpoint at t=0.6: r=230+(219-230)*0.6≈223, g=152+(188-152)*0.6≈174, b=117+(127-117)*0.6=123.
	if colors[3] != "#dfae7b" {
		t.Fatalf("gradient midpoint = %s, want #dfae7b", colors[3])
	}
	if gradientColors("", "#dbbc7f", 3) != nil {
		t.Fatal("non-hex endpoint must yield nil so callers can fall back")
	}
	if got := gradientColors("#e69875", "#dbbc7f", 1); len(got) != 1 || got[0] != "#e69875" {
		t.Fatalf("single-step gradient = %v, want the start color", got)
	}
}

// --- image attachments: paste path → deferred load → PartImage submission ---

func writeTestImage(t *testing.T, dir, name string) string {
	t.Helper()
	path := filepath.Join(dir, name)
	if err := os.WriteFile(path, []byte("\x89PNG\r\n\x1a\n"), 0o644); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	return path
}

func TestExtractImagePaths(t *testing.T) {
	dir := t.TempDir()
	img := writeTestImage(t, dir, "shot.png")
	upper := writeTestImage(t, dir, "upper.PNG")
	withSpace := writeTestImage(t, dir, "my shot.png")

	cases := []struct {
		name string
		text string
		want []string
	}{
		{"bare absolute path", img, []string{img}},
		{"path in prose", "look at " + img + " please", []string{img}},
		{"quoted path", `see "` + img + `"`, []string{img}},
		{"quoted path with trailing period", `check "` + img + `".`, []string{img}},
		{"path in parens", "(" + img + ")", []string{img}},
		{"trailing punctuation", img + ",", []string{img}},
		{"uppercase extension", upper, []string{upper}},
		{"relative path ignored", "open shot.png", nil},
		{"missing file ignored", filepath.Join(dir, "missing.png"), nil},
		{"unsupported extension ignored", filepath.Join(dir, "doc.pdf"), nil},
		// Dragging a file with spaces into a terminal yields an escaped path.
		{"escaped spaces", strings.ReplaceAll(withSpace, " ", `\ `), []string{withSpace}},
		{"quoted spaces", `"` + withSpace + `"`, []string{withSpace}},
	}
	for _, tc := range cases {
		got := extractImagePaths(tc.text)
		if len(got) != len(tc.want) {
			t.Errorf("%s: extractImagePaths(%q) = %v, want %v", tc.name, tc.text, got, tc.want)
			continue
		}
		for i := range got {
			if got[i] != tc.want[i] {
				t.Errorf("%s: extractImagePaths(%q)[%d] = %q, want %q", tc.name, tc.text, i, got[i], tc.want[i])
			}
		}
	}

	// At most maxImageAttachments paths are collected.
	var b strings.Builder
	for i := 0; i < maxImageAttachments+2; i++ {
		b.WriteString(writeTestImage(t, dir, fmt.Sprintf("bulk%d.png", i)))
		b.WriteString(" ")
	}
	if got := extractImagePaths(b.String()); len(got) != maxImageAttachments {
		t.Fatalf("cap: got %d paths, want %d", len(got), maxImageAttachments)
	}
}

func TestImagePathSubmitDefersUntilLoaded(t *testing.T) {
	ctrl := newTestController(t)
	img := writeTestImage(t, t.TempDir(), "shot.png")

	m := NewModel(ctrl, "model", "/ws")
	m.textArea.SetValue("describe " + img)
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(Model)
	if cmd == nil {
		t.Fatal("expected async image load command")
	}
	if m.pendingSubmitAttachTotal != 1 || m.pendingSubmitAttachDone != 0 {
		t.Fatalf("pending counters = %d/%d, want 0/1", m.pendingSubmitAttachDone, m.pendingSubmitAttachTotal)
	}
	if got := m.textArea.Value(); got == "" {
		t.Fatal("composer cleared before image load finished")
	}
	if len(m.blocks.Order) != 0 {
		t.Fatal("optimistic user block added before loads finished")
	}

	// A second Enter while loads are in flight must be ignored, not start
	// a duplicate batch.
	updated, cmd = m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(Model)
	if cmd != nil {
		t.Fatal("re-submit during image loading must not issue a command")
	}
	if !m.statusIsError {
		t.Fatal("re-submit during image loading should post a warning status")
	}
	if m.pendingSubmitAttachTotal != 1 {
		t.Fatalf("pending total disturbed: %d", m.pendingSubmitAttachTotal)
	}

	// Deliver the load result: the deferred submission fires.
	updated, cmd = m.handleImageAttached(imageAttachedMsg{
		path:    img,
		content: domain.ImageContent{MediaType: "image/png", Data: "aGVsbG8="},
	})
	m = updated.(Model)
	if cmd == nil {
		t.Fatal("expected deferred submit command after load finished")
	}
	if got := m.textArea.Value(); got != "" {
		t.Fatalf("composer not cleared after deferred submit: %q", got)
	}
	if len(m.blocks.Order) != 1 {
		t.Fatalf("optimistic user block missing after deferred submit: %v", m.blocks.Order)
	}
	if len(m.attachedImages) != 0 || len(m.attachedPaths) != 0 {
		t.Fatal("attachments not cleared after submit")
	}
	if m.pendingSubmitAttachTotal != 0 || m.pendingSubmitDraft != "" {
		t.Fatal("pending submit state not reset")
	}
}

func TestImagePathSubmitLoadFailureStillSubmitsText(t *testing.T) {
	ctrl := newTestController(t)
	img := writeTestImage(t, t.TempDir(), "shot.png")

	m := NewModel(ctrl, "model", "/ws")
	m.textArea.SetValue("describe " + img)
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(Model)

	updated, cmd := m.handleImageAttached(imageAttachedMsg{path: img, err: fmt.Errorf("boom")})
	m = updated.(Model)
	if cmd == nil {
		t.Fatal("text prompt should still be submitted when the image fails to load")
	}
	if len(m.attachedImages) != 0 {
		t.Fatal("failed load must not attach an image")
	}
	if len(m.blocks.Order) != 1 {
		t.Fatalf("optimistic user block missing: %v", m.blocks.Order)
	}
}

func TestImagePathDedupWithAlreadyAttached(t *testing.T) {
	ctrl := newTestController(t)
	img := writeTestImage(t, t.TempDir(), "shot.png")

	m := NewModel(ctrl, "model", "/ws")
	m.attachedImages = []domain.ImageContent{{MediaType: "image/png", Data: "aGVsbG8="}}
	m.attachedPaths = []string{img}
	m.textArea.SetValue("describe " + img)
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(Model)
	if cmd == nil {
		t.Fatal("expected immediate submit command")
	}
	if m.pendingSubmitAttachTotal != 0 {
		t.Fatal("already-attached path must not be reloaded")
	}
	if len(m.blocks.Order) != 1 {
		t.Fatalf("optimistic user block missing: %v", m.blocks.Order)
	}
}

func TestBusyImageSubmissionKeepsDraft(t *testing.T) {
	m := NewModel(newTestController(t), "model", "/ws")
	m.phase = "model"
	images := []domain.ImageContent{{MediaType: "image/png", Data: "aGVsbG8="}}
	paths := []string{"clipboard.png"}
	m.attachedImages, m.attachedPaths = images, paths
	m.textArea.SetValue("look at this")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(Model)
	if cmd != nil || len(m.blocks.Order) != 0 || !m.statusIsError {
		t.Fatal("a busy turn must not accept a prompt with images")
	}
	if m.textArea.Value() != "look at this" || !slices.Equal(m.attachedImages, images) || !slices.Equal(m.attachedPaths, paths) {
		t.Fatal("the blocked submission must leave the draft and attachments intact")
	}
}

func TestRejectedImageSubmissionRestoresDraft(t *testing.T) {
	m := NewModel(newTestController(t), "model", "/ws")
	m.pendingSubmitID = m.blocks.AddPendingUserBlock("look at this")
	m.textArea.SetValue("new text")
	images := []domain.ImageContent{{MediaType: "image/png", Data: "aGVsbG8="}}
	paths := []string{"clipboard.png"}
	m = m.handlePromptSubmitted(promptSubmittedMsg{
		prompt: "look at this",
		err:    errors.New("image attachments cannot be queued"),
		images: images,
		paths:  paths,
	}).(Model)
	if m.textArea.Value() != "look at this\nnew text" || !slices.Equal(m.attachedImages, images) || !slices.Equal(m.attachedPaths, paths) {
		t.Fatal("a failed submission must restore attachments and text without overwriting newer edits")
	}
	if len(m.blocks.Order) != 0 || !m.statusIsError {
		t.Fatal("a failed submission must remove its optimistic echo and report the error")
	}
}

func TestLegacySteeredSubmissionKeepsImages(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")
	m.pendingSubmitID = m.blocks.AddPendingUserBlock("queued with image")
	images := []domain.ImageContent{{MediaType: "image/png", Data: "aGVsbG8="}}
	paths := []string{"clipboard.png"}
	m = m.handlePromptSubmitted(promptSubmittedMsg{
		prompt: "queued with image",
		result: app.SubmitResult{Steered: true, QueueLen: 1},
		images: images,
		paths:  paths,
	}).(Model)
	if !slices.Equal(m.attachedImages, images) || !slices.Equal(m.attachedPaths, paths) {
		t.Fatal("the legacy server accepted only the text: keep the images attached")
	}
	if !strings.Contains(m.statusMessage, "images are kept in the draft") || !m.statusIsError || len(m.blocks.Order) != 0 {
		t.Fatalf("steered submission must warn and remove the optimistic echo: %q, %v", m.statusMessage, m.blocks.Order)
	}

	// Without images the queued status stays informational.
	m = NewModel(ctrl, "model", "/ws")
	m.pendingSubmitID = m.blocks.AddPendingUserBlock("plain queued")
	m = m.handlePromptSubmitted(promptSubmittedMsg{
		prompt: "plain queued",
		result: app.SubmitResult{Steered: true, QueueLen: 1},
	}).(Model)
	if m.statusMessage != "Queued for steering" || m.statusIsError {
		t.Fatalf("text-only steer should not warn: %q err=%v", m.statusMessage, m.statusIsError)
	}
}

// --- regression tests for the 2026/09 UI review fixes ---

// /doctor's env listing must report its true content height; without the
// listingEnv case the dialog rendered a single (useless) window row and
// could not scroll.
func TestDoctorListingContentRowsAndScrolls(t *testing.T) {
	process.AugmentProcessPATH(nil)
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model-a", "/ws")
	updated, cmd := m.handleSlashCommand("/doctor")
	m = updated.(Model)
	msg, ok := cmd().(envLoadedMsg)
	if !ok {
		t.Fatalf("cmd returned %T, want envLoadedMsg", msg)
	}
	updatedModel, _ := m.Update(msg)
	m = updatedModel.(Model)
	if m.listing.kind != listingEnv {
		t.Fatalf("listing kind = %v, want listingEnv", m.listing.kind)
	}
	rows := m.listingContentRows()
	want := len(m.listingEnvRows(72))
	if rows != want {
		t.Fatalf("listingContentRows = %d, want %d (rendered env rows)", rows, want)
	}
	if rows <= listingMaxVisibleRows {
		t.Fatalf("env listing has only %d rows; the scroll behavior is untestable", rows)
	}
	updatedModel, _ = m.Update(tea.KeyMsg{Type: tea.KeyPgDown})
	m = updatedModel.(Model)
	if m.listingScroll == 0 {
		t.Fatal("PgDown did not scroll the env listing (the old one-row bug)")
	}
}

// The idle Ctrl+C quit confirm expires after quitConfirmWindow; a stale
// confirm must re-arm, never quit.
func TestQuitConfirmWindowExpires(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")

	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyCtrlC})
	m = updated.(Model)
	if isQuitCmd(cmd) {
		t.Fatal("first Ctrl+C must not quit")
	}
	if !m.quitConfirm {
		t.Fatal("first Ctrl+C should arm the quit confirm")
	}
	if !strings.Contains(m.statusMessage, "2s") {
		t.Fatalf("confirm hint must state the window, got %q", m.statusMessage)
	}

	m.quitConfirmAt = time.Now().Add(-quitConfirmWindow - time.Second)
	updated, cmd = m.Update(tea.KeyMsg{Type: tea.KeyCtrlC})
	m = updated.(Model)
	if isQuitCmd(cmd) {
		t.Fatal("stale confirm must not quit")
	}
	if !m.quitConfirm {
		t.Fatal("stale confirm should re-arm instead of quitting")
	}

	m.quitConfirmAt = time.Now()
	_, cmd = m.Update(tea.KeyMsg{Type: tea.KeyCtrlC})
	if !isQuitCmd(cmd) {
		t.Fatal("second Ctrl+C within the window must quit")
	}
}

// Esc dismisses an armed quit confirm instead of quitting: the hint never
// advertised Esc as an exit key, and "close/cancel" reflexes must not kill
// the session.
func TestEscDismissesQuitConfirm(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")
	updated, _ := m.Update(tea.KeyMsg{Type: tea.KeyCtrlC})
	m = updated.(Model)
	if !m.quitConfirm {
		t.Fatal("confirm should be armed for this test")
	}
	updated, cmd := m.Update(tea.KeyMsg{Type: tea.KeyEsc})
	m = updated.(Model)
	if isQuitCmd(cmd) {
		t.Fatal("Esc must not quit")
	}
	if m.quitConfirm {
		t.Fatal("Esc should dismiss the armed confirm")
	}
}

// The status message (errors, acks) joins the bar right after the phase
// badge, so narrow terminals drop usage/context/plan segments first.
func TestStatusBarKeepsStatusMessageOnNarrowTerminals(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")
	m.width = 26
	m.setStatus("boom", true)
	bar := stripANSI(m.renderStatusBar())
	if !strings.Contains(bar, "boom") {
		t.Fatalf("narrow status bar dropped the error message: %q", bar)
	}
	if !strings.Contains(bar, "[idle]") {
		t.Fatalf("narrow status bar missing the phase badge: %q", bar)
	}
}

// The completion popup is height-capped; it used to reserve one row per
// command and squish the transcript to a single line.
func TestCompletionPopupCapped(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")
	m.textArea.SetValue("/")
	if !m.completionVisible() {
		t.Fatal("completion should be visible after typing /")
	}
	want := min(len(m.completionCandidates()), maxCompletionVisibleRows) + 2
	if got := m.completionHeight(); got != want {
		t.Fatalf("completionHeight = %d, want %d", got, want)
	}
	if got := lipgloss.Height(m.renderCompletion()); got != want {
		t.Fatalf("rendered completion height = %d, reserved %d", got, want)
	}
}

// Search mode: Shift+Tab retreats to the previous match (wrapping), and
// the arrows scroll the transcript instead of being dead keys.
func TestSearchPrevMatchAndScrolling(t *testing.T) {
	m := newSyncTestModel(30) // tall enough to exceed the viewport height
	m.mode = ModeSearch
	m.searchQuery = "answer"
	m.updateSearch()
	matches := len(m.searchMatches)
	if matches != 29 {
		t.Fatalf("matches = %d, want 29 (the tool block has no content)", matches)
	}

	updated, _ := m.handleSearchKey(tea.KeyMsg{Type: tea.KeyShiftTab})
	m = updated.(Model)
	if m.searchIndex != matches-1 {
		t.Fatalf("Shift+Tab at match 0 should wrap to match %d, got %d", matches-1, m.searchIndex)
	}
	updated, _ = m.handleSearchKey(tea.KeyMsg{Type: tea.KeyEnter})
	m = updated.(Model)
	if m.searchIndex != 0 {
		t.Fatalf("Enter at the last match should wrap to 0, got %d", m.searchIndex)
	}

	y0 := m.viewport.YOffset
	updated, _ = m.handleSearchKey(tea.KeyMsg{Type: tea.KeyUp})
	m = updated.(Model)
	if m.followTail {
		t.Fatal("scrolling in search must detach from the tail")
	}
	if m.viewport.YOffset != max(0, y0-1) {
		t.Fatalf("YOffset = %d, want %d after one scroll-up", m.viewport.YOffset, max(0, y0-1))
	}
	updated, _ = m.handleSearchKey(tea.KeyMsg{Type: tea.KeyPgDown})
	m = updated.(Model)
	if m.viewport.YOffset <= 0 {
		t.Fatalf("PgDown should advance the view, YOffset = %d", m.viewport.YOffset)
	}
}

// The wheel scrolls picker overlays, matching arrow-key navigation.
func TestPickerWheelScrolls(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "test/model-a", "/ws")
	var models []ModelOption
	for _, name := range []string{"model-a", "model-b", "model-c", "model-d", "model-e", "model-f"} {
		models = append(models, ModelOption{Provider: "test", Name: name, ContextWindow: 128000})
	}
	m.SetModels(models)

	updated, _ := m.handleSlashCommand("/model")
	m = updated.(Model)
	if m.mode != ModeModelPicker || m.modelFinder == nil {
		t.Fatalf("model picker did not open (mode=%s)", m.mode)
	}
	before := m.modelFinder.Selected().Ref()
	wheel := func(button tea.MouseButton) {
		updated, _ = m.Update(tea.MouseMsg{Action: tea.MouseActionPress, Button: button})
		m = updated.(Model)
	}
	wheel(tea.MouseButtonWheelDown)
	afterDown := m.modelFinder.Selected().Ref()
	if afterDown == before {
		t.Fatal("wheel-down did not move the picker cursor")
	}
	wheel(tea.MouseButtonWheelUp)
	if got := m.modelFinder.Selected().Ref(); got != before {
		t.Fatalf("wheel-up should return the cursor to %q, got %q", before, got)
	}
}

// An isolated resize re-renders immediately; a drag storm defers the
// transcript re-render until the settle tick.
func TestResizeDebouncesTranscriptReRender(t *testing.T) {
	ctrl := newTestController(t)
	m := NewModel(ctrl, "model", "/ws")
	m.blocks.Add(&TranscriptBlock{ID: "b1", Kind: BlockKindAssistant, Title: "Assistant", Content: "hi", Done: true})

	updated, _ := m.Update(tea.WindowSizeMsg{Width: 100, Height: 40})
	m = updated.(Model)
	if m.lastSyncWidth != 100 {
		t.Fatalf("isolated resize should re-render at once, lastSyncWidth = %d", m.lastSyncWidth)
	}

	// A second size inside the settle window marks the drag: the expensive
	// transcript sync is deferred.
	updated, _ = m.Update(tea.WindowSizeMsg{Width: 90, Height: 40})
	m = updated.(Model)
	if !m.resizeDragging {
		t.Fatal("rapid consecutive resize should be marked dragging")
	}
	if m.lastSyncWidth != 100 {
		t.Fatalf("mid-drag sync width = %d, want deferred at 100", m.lastSyncWidth)
	}

	// Settled: the tick clears the drag and the deferred re-render runs.
	m.lastResizeAt = time.Now().Add(-2 * resizeSettleDelay)
	updated, _ = m.Update(resizeTickMsg{})
	m = updated.(Model)
	if m.resizeDragging {
		t.Fatal("settled tick must clear the dragging flag")
	}
	if m.lastSyncWidth != 90 {
		t.Fatalf("settled resize should re-render, lastSyncWidth = %d", m.lastSyncWidth)
	}
}
