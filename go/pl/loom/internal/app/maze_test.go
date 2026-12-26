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

package app

import (
	"context"
	"encoding/json"
	"strconv"
	"testing"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/fakes"
	"github.com/liubang/playground/go/pl/loom/internal/runtimeevent"
)

var mazeBase = time.Date(2026, 8, 21, 10, 0, 0, 0, time.UTC)

func mazeEvent(t *testing.T, seq int64, typ domain.EventType, payload any, at time.Time) domain.Event {
	t.Helper()
	raw, err := domain.MarshalPayload(payload)
	if err != nil {
		t.Fatalf("marshal payload: %v", err)
	}
	return domain.Event{
		ID: domain.NewEventID(), Sequence: seq,
		SessionID: domain.NewSessionID(), Type: typ,
		Timestamp: at, Payload: raw,
	}
}

func mazeUserMsg(text string) domain.MessageEventPayload {
	return domain.MessageEventPayload{Message: domain.Message{
		ID: domain.NewMessageID(), Sequence: 1, Role: domain.RoleUser,
		Status: domain.MessageStatusFinal, Revision: 1,
		Parts: []domain.ContentPart{{Kind: domain.PartText, Text: text}},
	}}
}

func mazeAssistantMsg(t *testing.T, seq int64, requestID domain.EventID, reasoning string, calls ...domain.ToolCall) domain.ResponseCompletedPayload {
	t.Helper()
	parts := []domain.ContentPart{}
	if reasoning != "" {
		parts = append(parts, domain.ContentPart{Kind: domain.PartReasoning, Reasoning: &domain.ReasoningContent{Text: reasoning}})
	}
	for i := range calls {
		parts = append(parts, domain.ContentPart{Kind: domain.PartToolCall, ToolCall: &calls[i]})
	}
	return domain.ResponseCompletedPayload{
		MessageEventPayload: domain.MessageEventPayload{Message: domain.Message{
			ID: domain.NewMessageID(), Sequence: seq, Role: domain.RoleAssistant,
			Status: domain.MessageStatusFinal, Revision: 1, Parts: parts,
			Metadata: map[string]string{"request_id": requestID.String()},
		}},
		Usage: &domain.RequestUsage{InputTokens: 1000, OutputTokens: 50, ReasoningTokens: 20},
	}
}

func mazeToolCall(t *testing.T, name, args string) domain.ToolCall {
	t.Helper()
	return domain.ToolCall{ID: domain.NewToolCallID(), Name: name, Arguments: json.RawMessage(args)}
}

func mazeToolResultMsg(callID domain.ToolCallID, status domain.ToolStatus, text string) domain.MessageEventPayload {
	return domain.MessageEventPayload{Message: domain.Message{
		ID: domain.NewMessageID(), Sequence: 99, Role: domain.RoleUser,
		Status: domain.MessageStatusFinal, Revision: 1,
		Parts: []domain.ContentPart{{Kind: domain.PartToolResult, ToolResult: &domain.ToolResult{
			CallID:  callID,
			Status:  status,
			Content: []domain.ContentPart{{Kind: domain.PartText, Text: text}},
		}}},
	}}
}

// A full happy-path step: request → response (with a tool call) → result.
func TestBuildMazeBasicFlow(t *testing.T) {
	reqID := domain.NewEventID()
	call := mazeToolCall(t, "read_file", `{"path":"a.go"}`)
	ts := mazeBase
	events := []domain.Event{
		mazeEvent(t, 1, domain.EventUserMessageAdded, mazeUserMsg("修个 bug"), ts),
		mazeEvent(t, 2, domain.EventModelRequestStarted, mazeRequestStartedDTO{RequestID: reqID, ModelName: "glm-5.3", Turn: 1}, ts.Add(time.Second)),
		mazeEvent(t, 3, domain.EventModelResponseCompleted, mazeAssistantMsg(t, 2, reqID, "先看看代码", call), ts.Add(3*time.Second)),
		mazeEvent(t, 4, domain.EventToolResultAdded, mazeToolResultMsg(call.ID, domain.ToolStatusSuccess, "package main"), ts.Add(4*time.Second)),
	}
	data := BuildMaze(domain.NewSessionID(), "测试", events, nil, ts.Add(10*time.Second), false)
	if len(data.Lanes) != 1 {
		t.Fatalf("lanes = %d, want 1", len(data.Lanes))
	}
	lane := data.Lanes[0]
	if lane.Model != "glm-5.3" {
		t.Fatalf("model = %q, want glm-5.3", lane.Model)
	}
	if len(lane.Main) != 1 || len(lane.Detours) != 0 {
		t.Fatalf("main/detours = %d/%d, want 1/0", len(lane.Main), len(lane.Detours))
	}
	step := lane.Main[0]
	if step.Turn != 1 || step.V != "ok" {
		t.Fatalf("step turn/v = %d/%q, want 1/ok", step.Turn, step.V)
	}
	if len(step.Tools) != 1 || step.Tools[0].Name != "read_file" || step.Tools[0].V != "ok" {
		t.Fatalf("tool = %+v", step.Tools)
	}
	if step.Tools[0].Args != "a.go" {
		t.Fatalf("args summary = %q, want a.go", step.Tools[0].Args)
	}
	if step.Rz != 1 || step.RzTxt == "" {
		t.Fatalf("reasoning = %d/%q", step.Rz, step.RzTxt)
	}
	if step.InTok == nil || *step.InTok != 1000 || step.OutTok == nil || *step.OutTok != 50 {
		t.Fatalf("per-request usage missing: %+v", step)
	}
	if step.RzTok == nil || *step.RzTok != 20 {
		t.Fatalf("reasoning tokens missing: %+v", step)
	}
	// The axis anchors at the first user message: the step starts at +1s.
	if step.S != 1 || step.E != 4 {
		t.Fatalf("step span = %v~%v, want 1~4", step.S, step.E)
	}
}

// A failed tool sends its step into a detour; a tool-less answer stays
// on the main path.
func TestBuildMazeErrorDetourAndAnswer(t *testing.T) {
	req1, req2 := domain.NewEventID(), domain.NewEventID()
	call1 := mazeToolCall(t, "run_cmd", `{"command":"go build"}`)
	ts := mazeBase
	events := []domain.Event{
		mazeEvent(t, 1, domain.EventUserMessageAdded, mazeUserMsg("构建一下"), ts),
		mazeEvent(t, 2, domain.EventModelRequestStarted, mazeRequestStartedDTO{RequestID: req1, ModelName: "m", Turn: 1}, ts.Add(time.Second)),
		mazeEvent(t, 3, domain.EventModelResponseCompleted, mazeAssistantMsg(t, 2, req1, "", call1), ts.Add(2*time.Second)),
		mazeEvent(t, 4, domain.EventToolResultAdded, mazeToolResultMsg(call1.ID, domain.ToolStatusError, "exit code 1"), ts.Add(3*time.Second)),
		mazeEvent(t, 5, domain.EventModelRequestStarted, mazeRequestStartedDTO{RequestID: req2, ModelName: "m", Turn: 1}, ts.Add(4*time.Second)),
		mazeEvent(t, 6, domain.EventModelResponseCompleted, mazeAssistantMsg(t, 4, req2, "修复完毕"), ts.Add(6*time.Second)),
	}
	data := BuildMaze(domain.NewSessionID(), "", events, nil, ts.Add(10*time.Second), false)
	lane := data.Lanes[0]
	if len(lane.Detours) != 1 || lane.Detours[0].V != "error" {
		t.Fatalf("detours = %+v", lane.Detours)
	}
	if len(lane.Main) != 1 || lane.Main[0].V != "answer" {
		t.Fatalf("main = %+v", lane.Main)
	}
	// The detour attaches to the nearest main step before the failure;
	// none exists yet, so attach = 0.
	if lane.Detours[0].Attach != 0 {
		t.Fatalf("attach = %d, want 0", lane.Detours[0].Attach)
	}
}

// A search tool that succeeds with an empty result is a dead-end detour;
// a write tool's short confirmation must not be framed as one.
func TestMazeVerdictDeadendVsWriteOk(t *testing.T) {
	grepCall := mazeToolCall(t, "grep", `{"pattern":"foo"}`)
	writeCall := mazeToolCall(t, "write", `{"path":"b.go"}`)
	reqID := domain.NewEventID()
	ts := mazeBase
	events := []domain.Event{
		mazeEvent(t, 1, domain.EventUserMessageAdded, mazeUserMsg("找一下"), ts),
		mazeEvent(t, 2, domain.EventModelRequestStarted, mazeRequestStartedDTO{RequestID: reqID, ModelName: "m", Turn: 1}, ts.Add(time.Second)),
		mazeEvent(t, 3, domain.EventModelResponseCompleted, mazeAssistantMsg(t, 2, reqID, "", grepCall, writeCall), ts.Add(2*time.Second)),
		mazeEvent(t, 4, domain.EventToolResultAdded, mazeToolResultMsg(grepCall.ID, domain.ToolStatusSuccess, "no matches found"), ts.Add(3*time.Second)),
		mazeEvent(t, 5, domain.EventToolResultAdded, mazeToolResultMsg(writeCall.ID, domain.ToolStatusSuccess, "ok"), ts.Add(4*time.Second)),
	}
	data := BuildMaze(domain.NewSessionID(), "", events, nil, ts.Add(10*time.Second), false)
	lane := data.Lanes[0]
	if len(lane.Detours) != 1 || lane.Detours[0].V != "deadend" {
		t.Fatalf("step verdict = %+v, want deadend detour", lane.Detours)
	}
	step := lane.Detours[0]
	var grepTool, writeTool *MazeTool
	for i := range step.Tools {
		switch step.Tools[i].Name {
		case "grep":
			grepTool = &step.Tools[i]
		case "write":
			writeTool = &step.Tools[i]
		}
	}
	if grepTool == nil || grepTool.V != "deadend" {
		t.Fatalf("grep verdict = %+v", grepTool)
	}
	if writeTool == nil || writeTool.V != "ok" {
		t.Fatalf("write verdict = %+v (a short success confirmation must stay ok)", writeTool)
	}
}

// Blind retry: a consecutive same-tool cluster with similar arguments and
// a failure inside re-marks its non-failed members as retries.
func TestMazeRetryCluster(t *testing.T) {
	ts := mazeBase
	var events []domain.Event
	seq := int64(1)
	events = append(events, mazeEvent(t, seq, domain.EventUserMessageAdded, mazeUserMsg("跑起来"), ts))
	seq++
	// Three consecutive near-identical run_cmd calls; the first fails.
	statuses := []domain.ToolStatus{domain.ToolStatusError, domain.ToolStatusSuccess, domain.ToolStatusSuccess}
	for i, status := range statuses {
		reqID := domain.NewEventID()
		call := mazeToolCall(t, "run_cmd", `{"command":"npm run build"}`)
		at := ts.Add(time.Duration(1+i*3) * time.Second)
		events = append(
			events,
			mazeEvent(t, seq, domain.EventModelRequestStarted, mazeRequestStartedDTO{RequestID: reqID, ModelName: "m", Turn: 1}, at),
			mazeEvent(t, seq+1, domain.EventModelResponseCompleted, mazeAssistantMsg(t, seq+1, reqID, "", call), at.Add(time.Second)),
			mazeEvent(t, seq+2, domain.EventToolResultAdded, mazeToolResultMsg(call.ID, status, "output"), at.Add(2*time.Second)),
		)
		seq += 3
	}
	data := BuildMaze(domain.NewSessionID(), "", events, nil, ts.Add(30*time.Second), false)
	lane := data.Lanes[0]
	// All three steps become detours: error + retry + retry.
	if len(lane.Detours) != 3 {
		t.Fatalf("detours = %d, want 3 (main=%d)", len(lane.Detours), len(lane.Main))
	}
	want := []string{"error", "retry", "retry"}
	for i, d := range lane.Detours {
		if d.V != want[i] {
			t.Fatalf("detour %d v = %q, want %q", i, d.V, want[i])
		}
	}
}

// An in-flight step (request_started without a response) renders as a
// live main-path step and the axis extends to now.
func TestMazeLiveStep(t *testing.T) {
	reqID := domain.NewEventID()
	ts := mazeBase
	now := ts.Add(90 * time.Second)
	events := []domain.Event{
		mazeEvent(t, 1, domain.EventUserMessageAdded, mazeUserMsg("hi"), ts),
		mazeEvent(t, 2, domain.EventModelRequestStarted, mazeRequestStartedDTO{RequestID: reqID, ModelName: "m", Turn: 1}, ts.Add(80*time.Second)),
	}
	data := BuildMaze(domain.NewSessionID(), "", events, nil, now, true)
	lane := data.Lanes[0]
	if len(lane.Main) != 1 || !lane.Main[0].Live {
		t.Fatalf("main = %+v, want one live step", lane.Main)
	}
	if lane.Main[0].E != 90 {
		t.Fatalf("live step e = %v, want 90 (now)", lane.Main[0].E)
	}
}

type gatedMazeTool struct {
	*fakes.FakeTool
	entered chan domain.ToolCallID
	gates   map[domain.ToolCallID]chan struct{}
}

func (*gatedMazeTool) ConcurrentSafe() bool { return true }

func (t *gatedMazeTool) Execute(ctx context.Context, p domain.PreparedCall) domain.ToolResult {
	started := time.Now()
	t.entered <- p.Call.ID
	select {
	case <-ctx.Done():
	case <-t.gates[p.Call.ID]:
	}
	res := t.FakeTool.Execute(ctx, p)
	res.StartedAt = started
	res.FinishedAt = time.Now()
	return res
}

func TestSessionMazeParallelActivityBeforeCommit(t *testing.T) {
	const slots = 4
	var calls []domain.ToolCall
	tool := &gatedMazeTool{
		FakeTool: fakes.ReadFileTool(),
		entered:  make(chan domain.ToolCallID, slots+1),
		gates:    make(map[domain.ToolCallID]chan struct{}),
	}
	for i := range slots + 1 {
		call := mazeToolCall(t, "read_file", `{"path":"file`+strconv.Itoa(i)+`.go"}`)
		calls = append(calls, call)
		tool.gates[call.ID] = make(chan struct{})
	}
	svc, _ := newTestService(t, fakes.NewFakeModel(
		fakes.ScriptEntry{ToolCalls: calls, StopReason: domain.StopToolUse},
		fakes.ScriptEntry{Text: "done", StopReason: domain.StopEndTurn},
	))
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatal(err)
	}
	if err := h.Runtime.Registry.Register(tool); err != nil {
		t.Fatal(err)
	}
	if _, _, err := svc.SubmitPrompt(ctx, h.ID, "Read those files", nil, "", false); err != nil {
		t.Fatal(err)
	}
	entered := func() domain.ToolCallID {
		t.Helper()
		select {
		case id := <-tool.entered:
			return id
		case <-ctx.Done():
			t.Fatal("timed out waiting for a worker to execute")
			return domain.ToolCallID{}
		}
	}
	initial := make(map[domain.ToolCallID]bool)
	var first domain.ToolCallID
	for range slots {
		id := entered()
		if first.IsZero() {
			first = id
		}
		initial[id] = true
	}
	readTools := func() map[string]MazeTool {
		t.Helper()
		data, err := svc.Maze(ctx, h.ID)
		if err != nil {
			t.Fatal(err)
		}
		main := data.Lanes[0].Main
		if len(main) == 0 || len(main[0].Tools) != len(calls) {
			t.Fatalf("maze did not show the full batch: %+v", main)
		}
		byID := make(map[string]MazeTool)
		for _, item := range main[0].Tools {
			byID[item.CallID] = item
		}
		return byID
	}
	before := readTools()
	for _, call := range calls {
		want := mazeToolQueued
		if initial[call.ID] {
			want = mazeToolRunning
		}
		if item := before[call.ID.String()]; item.Phase != want || item.E != nil {
			t.Errorf("before slot release: phase = %q, want %q with no end: %+v", item.Phase, want, item)
		}
	}
	close(tool.gates[first])
	last := entered() // the last worker acquires the slot released by first
	if initial[last] {
		t.Fatalf("worker %s entered twice", last)
	}
	after := readTools()
	if item := after[first.String()]; item.Phase != mazeToolAwaitingResult || item.E == nil || item.Status != "" || item.V != "pending" {
		t.Errorf("exited worker should have a finite span but no committed verdict: %+v", item)
	}
	if item := after[last.String()]; item.Phase != mazeToolRunning || item.E != nil {
		t.Errorf("worker that left the queue should be running: %+v", item)
	}
	for id, gate := range tool.gates {
		if id != first {
			close(gate)
		}
	}
	waitForIdle(t, h.Controller)
	for _, item := range readTools() {
		if item.Phase != "" || item.E == nil || item.Status != string(domain.ToolStatusSuccess) || item.V != "ok" {
			t.Errorf("committed result should have a final span and verdict: %+v", item)
		}
	}
}

func TestSessionMazeSeparatesApprovalWaitFromExecution(t *testing.T) {
	read := mazeToolCall(t, "read_file", `{"path":"a.go"}`)
	write := mazeToolCall(t, "write_file", `{"path":"b.go"}`)
	svc, _ := newTestService(t, fakes.NewFakeModel(
		fakes.ScriptEntry{ToolCalls: []domain.ToolCall{read, write}, StopReason: domain.StopToolUse},
		fakes.ScriptEntry{Text: "done", StopReason: domain.StopEndTurn},
	))
	svc.disableApprovalNotify = true
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	h, err := svc.CreateSession(ctx, domain.WorkspaceID{})
	if err != nil {
		t.Fatal(err)
	}
	readTool := fakes.ReadFileTool()
	def := readTool.Definition()
	def.Name = write.Name
	def.Capabilities = []domain.Capability{domain.CapFSWrite}
	writeTool := fakes.NewFakeTool(def, domain.ToolResult{Status: domain.ToolStatusSuccess})
	for _, tool := range []*fakes.FakeTool{readTool, writeTool} {
		if err := h.Runtime.Registry.Register(tool); err != nil {
			t.Fatal(err)
		}
	}
	events, err := svc.SubscribeLatest(ctx, h.ID)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := svc.SubmitPrompt(ctx, h.ID, "Read then write", nil, "", false); err != nil {
		t.Fatal(err)
	}
	var card runtimeevent.ApprovalRequestedPayload
	for card.ApprovalID.IsZero() {
		evt := nextEvent(t, events)
		if evt.Kind == runtimeevent.KindApprovalRequested {
			if err := json.Unmarshal(evt.Payload, &card); err != nil {
				t.Fatal(err)
			}
		}
	}
	if card.CallID != write.ID {
		t.Fatalf("unexpected approval: %+v", card)
	}
	data, err := svc.Maze(ctx, h.ID)
	if err != nil {
		t.Fatal(err)
	}
	main := data.Lanes[0].Main
	if len(main) != 1 || len(main[0].Tools) != 2 || !main[0].Live {
		t.Fatalf("expected one unfinished batch: %+v", main)
	}
	for i, phase := range []mazeToolPhase{mazeToolPending, mazeToolAwaitingApproval} {
		if item := main[0].Tools[i]; item.Phase != phase || item.E != nil {
			t.Errorf("expected %s without an execution span: %+v", phase, item)
		}
	}
	if len(readTool.ExecutedCalls()) != 0 || len(writeTool.ExecutedCalls()) != 0 {
		t.Fatal("the batch ran before the approval barrier resolved")
	}
	token, err := svc.ShareSession(ctx, h.ID)
	if err != nil {
		t.Fatal(err)
	}
	shared, err := svc.SharedMaze(ctx, token)
	if err != nil {
		t.Fatal(err)
	}
	sharedStep := shared.Lanes[0].Main[0]
	if sharedStep.Live || sharedStep.Tools[1].Phase != "" {
		t.Fatalf("shared maze exposed the live approval phase: %+v", sharedStep)
	}

	binding := ApprovalBinding{ApprovalID: card.ApprovalID, CallID: card.CallID, ArgsHash: card.ArgsHash}
	if err := svc.ResolveApproval(ctx, h.ID, binding, domain.DecisionDeny, "test"); err != nil {
		t.Fatal(err)
	}
	waitForIdle(t, h.Controller)
	if len(readTool.ExecutedCalls()) != 1 || len(writeTool.ExecutedCalls()) != 0 {
		t.Fatal("the read should execute once after approval resolves; the denied write must not execute")
	}
}

func TestMazeSeparatesAutomaticReviewFromHumanApproval(t *testing.T) {
	reqID, runID := domain.NewEventID(), domain.NewRunID()
	call := mazeToolCall(t, "run_cmd", `{"command":"report status"}`)
	response := mazeAssistantMsg(t, 2, reqID, "", call)
	response.Message.Metadata["run_id"] = runID.String()
	ts := mazeBase
	at := func(seconds int) time.Time { return ts.Add(time.Duration(seconds) * time.Second) }
	base := []domain.Event{
		mazeEvent(t, 1, domain.EventUserMessageAdded, mazeUserMsg("Read the report"), ts),
		mazeEvent(t, 2, domain.EventModelRequestStarted, mazeRequestStartedDTO{RequestID: reqID}, at(1)),
		mazeEvent(t, 3, domain.EventModelResponseCompleted, response, at(2)),
	}
	clk := mazeClock{now: at(5), live: true, runID: runID.String()}
	for _, tc := range []struct {
		name     string
		reviewer domain.ApprovalReviewerKind
		phase    mazeToolPhase
	}{
		{"automatic", domain.ApprovalReviewerAuto, mazeToolAutoReviewing},
		{"human", domain.ApprovalReviewerHuman, mazeToolAwaitingApproval},
		{"legacy", "", mazeToolAwaitingApproval},
	} {
		t.Run(tc.name, func(t *testing.T) {
			payload := mazeCallDTO{CallID: call.ID, Reviewer: tc.reviewer}
			events := append(base, mazeEvent(t, 4, domain.EventPermissionRequested, payload, at(3)))
			check := func(events []domain.Event, want mazeToolPhase) {
				t.Helper()
				data := buildMaze(domain.NewSessionID(), "", events, nil, clk)
				if len(data.Lanes) != 1 || len(data.Lanes[0].Main) != 1 || len(data.Lanes[0].Main[0].Tools) != 1 {
					t.Fatalf("expected one live tool, got %+v", data)
				}
				item := data.Lanes[0].Main[0].Tools[0]
				if item.Phase != want || item.E != nil {
					t.Errorf("tool = %+v, want phase %q without an execution span", item, want)
				}
			}
			check(events, tc.phase)
			check(append(events, mazeEvent(t, 5, domain.EventPermissionResolved, payload, at(4))), mazeToolPending)
		})
	}
}

func TestMazeWorkerSnapshotDoesNotOverrideDurableResult(t *testing.T) {
	call := mazeToolCall(t, "read_file", `{"path":"a.go"}`)
	reqID, runID := domain.NewEventID(), domain.NewRunID()
	response := mazeAssistantMsg(t, 2, reqID, "", call)
	response.Message.Metadata["run_id"] = runID.String()
	ts := mazeBase
	at := func(seconds int) time.Time { return ts.Add(time.Duration(seconds) * time.Second) }
	events := []domain.Event{
		mazeEvent(t, 1, domain.EventUserMessageAdded, mazeUserMsg("hi"), ts),
		mazeEvent(t, 2, domain.EventModelRequestStarted, mazeRequestStartedDTO{RequestID: reqID}, at(1)),
		mazeEvent(t, 3, domain.EventModelResponseCompleted, response, at(2)),
		mazeEvent(t, 4, domain.EventToolExecutionStarted, mazeCallDTO{CallID: call.ID}, at(3)),
	}
	clk := mazeClock{anchor: ts, now: at(12), live: true, runID: runID.String(), toolActivity: map[domain.ToolCallID]mazeToolActivity{
		call.ID: {startedAt: at(5), finishedAt: at(7)},
	}}
	steps := scanSteps(events, clk)
	settleVerdicts(steps)
	if step, tool := steps[0].node, steps[0].node.Tools[0]; !step.Live || tool.Phase != mazeToolAwaitingResult || tool.V != "pending" || tool.S != 5 || tool.E == nil || *tool.E != 7 || tool.Dur != 2 {
		t.Fatalf("worker span must exclude the queue and the commit wait: %+v", step)
	}
	for _, boundary := range []domain.EventType{domain.EventUserMessageAdded, domain.EventRunCancelled} {
		step := scanSteps(append(events, mazeEvent(t, 5, boundary, nil, at(9))), clk)[0].node
		if step.Live || step.Tools[0].Phase != "" || step.Tools[0].E != nil {
			t.Errorf("%s must end the live projection: %+v", boundary, step)
		}
	}
	events = append(events,
		mazeEvent(t, 5, domain.EventToolExecutionCompleted, mazeExecCompletedDTO{
			CallID: call.ID, Status: domain.ToolStatusSuccess, StartedAt: at(6), FinishedAt: at(8),
		}, at(10)),
		mazeEvent(t, 6, domain.EventToolResultAdded, mazeToolResultMsg(call.ID, domain.ToolStatusSuccess, "package main"), at(10)),
	)
	steps = scanSteps(events, clk)
	settleVerdicts(steps)
	if step, tool := steps[0].node, steps[0].node.Tools[0]; step.Live || tool.Phase != "" || tool.V != "ok" || tool.S != 6 || tool.E == nil || *tool.E != 8 {
		t.Fatalf("committed timings and outcome must override the in-memory sample: %+v", step)
	}
}

// A dead session's unanswered request must not smear across the axis:
// without a live controller the step keeps its last known end.
func TestMazeDeadSessionNoLiveExtension(t *testing.T) {
	reqID := domain.NewEventID()
	ts := mazeBase
	events := []domain.Event{
		mazeEvent(t, 1, domain.EventUserMessageAdded, mazeUserMsg("hi"), ts),
		mazeEvent(t, 2, domain.EventModelRequestStarted, mazeRequestStartedDTO{RequestID: reqID, ModelName: "m", Turn: 1}, ts.Add(80*time.Second)),
	}
	data := BuildMaze(domain.NewSessionID(), "", events, nil, ts.Add(90*time.Second), false)
	lane := data.Lanes[0]
	if len(lane.Main) != 1 {
		t.Fatalf("main = %+v, want one step", lane.Main)
	}
	if lane.Main[0].Live {
		t.Fatalf("dead session step must not be live")
	}
	if lane.Main[0].V != "pending" {
		t.Fatalf("dead step v = %q, want pending (not a fake answer)", lane.Main[0].V)
	}
	if lane.Main[0].E != 80 {
		t.Fatalf("dead step e = %v, want 80 (request time, not now)", lane.Main[0].E)
	}
}

// Legacy fallback: request_started events without a turn field split turns
// by user-message count.
func TestMazeTurnFallbackForLegacyLogs(t *testing.T) {
	ts := mazeBase
	var events []domain.Event
	seq := int64(1)
	for turn := 1; turn <= 2; turn++ {
		reqID := domain.NewEventID()
		at := ts.Add(time.Duration(turn*10) * time.Second)
		events = append(
			events,
			mazeEvent(t, seq, domain.EventUserMessageAdded, mazeUserMsg("第N轮"), at),
			mazeEvent(t, seq+1, domain.EventModelRequestStarted, mazeRequestStartedDTO{RequestID: reqID, ModelName: "m"}, at.Add(time.Second)),
			mazeEvent(t, seq+2, domain.EventModelResponseCompleted, mazeAssistantMsg(t, seq+2, reqID, "答"), at.Add(2*time.Second)),
		)
		seq += 3
	}
	data := BuildMaze(domain.NewSessionID(), "", events, nil, ts.Add(60*time.Second), false)
	lane := data.Lanes[0]
	if len(lane.Main) != 2 || lane.Main[0].Turn != 1 || lane.Main[1].Turn != 2 {
		t.Fatalf("turns = %+v, want 1/2", lane.Main)
	}
}

// A sub-agent session folds into one aggregated detour node sharing the
// parent's clock.
func TestMazeSubagentFold(t *testing.T) {
	ts := mazeBase
	childReq := domain.NewEventID()
	childEvents := []domain.Event{
		mazeEvent(t, 1, domain.EventUserMessageAdded, mazeUserMsg("子任务"), ts.Add(5*time.Second)),
		mazeEvent(t, 2, domain.EventModelRequestStarted, mazeRequestStartedDTO{RequestID: childReq, ModelName: "m", Turn: 1}, ts.Add(6*time.Second)),
		mazeEvent(t, 3, domain.EventModelResponseCompleted, mazeAssistantMsg(t, 2, childReq, "子代理完成"), ts.Add(20*time.Second)),
	}
	data := BuildMaze(domain.NewSessionID(), "", []domain.Event{
		mazeEvent(t, 1, domain.EventUserMessageAdded, mazeUserMsg("父任务"), ts),
	}, []mazeChild{{Label: "子任务摘要", Running: false, Events: childEvents}}, ts.Add(60*time.Second), false)
	lane := data.Lanes[0]
	if len(lane.Detours) != 1 || !lane.Detours[0].Sub {
		t.Fatalf("detours = %+v, want one sub node", lane.Detours)
	}
	sub := lane.Detours[0]
	// The sub node's span is the child's step-activity span (first request
	// through last response).
	if sub.Label != "子任务摘要" || sub.S != 6 || sub.E != 20 {
		t.Fatalf("sub node = label %q span %v~%v, want 6~20", sub.Label, sub.S, sub.E)
	}
	if sub.V != "ok" {
		t.Fatalf("sub verdict = %q, want ok", sub.V)
	}
}

// A step whose model request fails (unretryable) becomes a detour.
func TestMazeRequestFailed(t *testing.T) {
	reqID := domain.NewEventID()
	ts := mazeBase
	events := []domain.Event{
		mazeEvent(t, 1, domain.EventUserMessageAdded, mazeUserMsg("hi"), ts),
		mazeEvent(t, 2, domain.EventModelRequestStarted, mazeRequestStartedDTO{RequestID: reqID, ModelName: "m", Turn: 1}, ts.Add(time.Second)),
		mazeEvent(t, 3, domain.EventModelRequestFailed, mazeRequestFailedDTO{RequestID: reqID, Stage: "start", Code: "unavailable", Message: "connection refused"}, ts.Add(3*time.Second)),
	}
	data := BuildMaze(domain.NewSessionID(), "", events, nil, ts.Add(10*time.Second), false)
	lane := data.Lanes[0]
	if len(lane.Detours) != 1 || lane.Detours[0].V != "error" {
		t.Fatalf("detours = %+v, want one error detour", lane.Detours)
	}
	if lane.Detours[0].Why == "" {
		t.Fatalf("failed step should carry a reason")
	}
}
