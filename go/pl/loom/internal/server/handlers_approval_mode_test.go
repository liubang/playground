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
// Created: 2026/12/17

package server

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/agent"
	"github.com/liubang/playground/go/pl/loom/internal/app"
	"github.com/liubang/playground/go/pl/loom/internal/artifact"
	"github.com/liubang/playground/go/pl/loom/internal/config"
	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/fakes"
	"github.com/liubang/playground/go/pl/loom/internal/permission"
	"github.com/liubang/playground/go/pl/loom/internal/runtimeevent"
	"github.com/liubang/playground/go/pl/loom/internal/session"
)

func doStatus(t *testing.T, client *http.Client, method, url, body string) int {
	t.Helper()
	req, err := http.NewRequest(method, url, strings.NewReader(body))
	if err != nil {
		t.Fatalf("NewRequest: %v", err)
	}
	authed(t, req)
	if body != "" {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("%s %s: %v", method, url, err)
	}
	resp.Body.Close()
	return resp.StatusCode
}

func approvalModeBody(t *testing.T, body map[string]any) (string, bool) {
	t.Helper()
	mode, ok := body["mode"].(string)
	if !ok {
		t.Fatalf("mode missing in %v", body)
	}
	allowed, ok := body["full_access_allowed"].(bool)
	if !ok {
		t.Fatalf("full_access_allowed missing in %v", body)
	}
	return mode, allowed
}

func TestSessionApprovalModeIsolationAndConfirmation(t *testing.T) {
	ts, _ := newTestServer(t, fakes.NewFakeModel())
	a := createTestSession(t, ts)
	b := createTestSession(t, ts)
	pathA := ts.URL + "/v1/sessions/" + a + "/approval-mode"
	pathB := ts.URL + "/v1/sessions/" + b + "/approval-mode"

	status, body := doJSON(t, ts.Client(), http.MethodGet, pathA, "")
	if status != http.StatusOK {
		t.Fatalf("GET approval mode = (%d, %v), want 200", status, body)
	}
	mode, allowed := approvalModeBody(t, body)
	if mode != "request-approval" || !allowed {
		t.Fatalf("default approval settings = (%q, %v), want (request-approval, true)", mode, allowed)
	}

	status, body = doJSON(t, ts.Client(), http.MethodPost, pathA, `{"mode":"auto-review"}`)
	if status != http.StatusOK {
		t.Fatalf("POST auto-review = (%d, %v), want 200", status, body)
	}
	if mode, _ := approvalModeBody(t, body); mode != "auto-review" {
		t.Fatalf("mode after auto-review = %q", mode)
	}
	// The mode is session-scoped: the sibling session stays untouched.
	_, body = doJSON(t, ts.Client(), http.MethodGet, pathB, "")
	if mode, _ := approvalModeBody(t, body); mode != "request-approval" {
		t.Fatalf("sibling session mode = %q, want request-approval", mode)
	}

	// Full access requires explicit confirmation.
	status, body = doJSON(t, ts.Client(), http.MethodPost, pathA, `{"mode":"full-access"}`)
	if status == http.StatusOK {
		t.Fatalf("full-access without confirmation succeeded: %v", body)
	}
	if errObj, _ := body["error"].(map[string]any); errObj == nil {
		t.Fatalf("full-access rejection missing error envelope: %v", body)
	}
	_, body = doJSON(t, ts.Client(), http.MethodGet, pathA, "")
	if mode, _ := approvalModeBody(t, body); mode != "auto-review" {
		t.Fatalf("rejected full-access changed mode to %q", mode)
	}

	status, body = doJSON(t, ts.Client(), http.MethodPost, pathA,
		`{"mode":"full-access","confirm_full_access":true}`)
	if status != http.StatusOK {
		t.Fatalf("confirmed full-access = (%d, %v), want 200", status, body)
	}
	if mode, allowed := approvalModeBody(t, body); mode != "full-access" || !allowed {
		t.Fatalf("confirmed full-access settings = (%q, %v)", mode, allowed)
	}
	_, body = doJSON(t, ts.Client(), http.MethodGet, pathB, "")
	if mode, _ := approvalModeBody(t, body); mode != "request-approval" {
		t.Fatalf("full-access leaked to sibling session: %q", mode)
	}

	// Invalid and empty modes are rejected without changing state.
	for _, want := range []string{`{"mode":"yolo"}`, `{"mode":""}`, `{"mode":"unattended"}`} {
		status, body = doJSON(t, ts.Client(), http.MethodPost, pathB, want)
		if status != http.StatusBadRequest {
			t.Fatalf("invalid mode %s = (%d, %v), want 400", want, status, body)
		}
	}
}

func TestSessionApprovalModeRequiresIsolation(t *testing.T) {
	svc, _ := buildTestService(t, fakes.NewFakeModel(), nil, app.SessionServiceConfig{}, false,
		func(resolved *config.ResolvedConfig) {
			resolved.Sandbox.RequireIsolation = true
		})
	srv, err := New(Config{Token: testToken, Version: "test", Service: svc})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	ts := httptest.NewServer(srv.Handler())
	t.Cleanup(ts.Close)
	id := createTestSession(t, ts)
	path := ts.URL + "/v1/sessions/" + id + "/approval-mode"

	status, body := doJSON(t, ts.Client(), http.MethodGet, path, "")
	if status != http.StatusOK {
		t.Fatalf("GET approval mode = (%d, %v), want 200", status, body)
	}
	mode, allowed := approvalModeBody(t, body)
	if mode != "request-approval" || allowed {
		t.Fatalf("isolated approval settings = (%q, %v), want (request-approval, false)", mode, allowed)
	}

	status, body = doJSON(t, ts.Client(), http.MethodPost, path,
		`{"mode":"full-access","confirm_full_access":true}`)
	if status == http.StatusOK {
		t.Fatalf("full-access succeeded under required isolation: %v", body)
	}
	_, body = doJSON(t, ts.Client(), http.MethodGet, path, "")
	if mode, _ := approvalModeBody(t, body); mode != "request-approval" {
		t.Fatalf("mode changed under required isolation: %q", mode)
	}

	// auto-review does not escape the sandbox and stays available.
	status, body = doJSON(t, ts.Client(), http.MethodPost, path, `{"mode":"auto-review"}`)
	if status != http.StatusOK {
		t.Fatalf("auto-review under isolation = (%d, %v), want 200", status, body)
	}
}

func TestSessionApprovalModeRejectsWorkspaceAndSharedWrites(t *testing.T) {
	svc := newTestService(t, fakes.NewFakeModel())
	srv, err := New(Config{Token: testToken, Version: "test", Service: svc, NoWeb: true})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	ts := httptest.NewServer(srv.Handler())
	t.Cleanup(ts.Close)

	root := canonicalTempDir(t)
	status, registered := doJSON(t, ts.Client(), http.MethodPost, ts.URL+"/v1/workspaces",
		fmt.Sprintf(`{"root_path":%q,"name":"mode-test"}`, root))
	if status != http.StatusOK {
		t.Fatalf("register workspace = (%d, %v)", status, registered)
	}
	wsID := registered["workspace"].(map[string]any)["id"].(string)
	status, created := doJSON(t, ts.Client(), http.MethodPost, ts.URL+"/v1/sessions",
		fmt.Sprintf(`{"workspace_id":%q}`, wsID))
	if status != http.StatusCreated {
		t.Fatalf("create session = (%d, %v)", status, created)
	}
	id := created["session_id"].(string)
	sessionPath := ts.URL + "/v1/sessions/" + id + "/approval-mode"

	// The removed workspace-scoped permission endpoint cannot mutate a
	// session's approval mode.
	workspacePath := ts.URL + "/v1/workspaces/" + wsID + "/approval-mode"
	if status := doStatus(t, ts.Client(), http.MethodPost, workspacePath, `{"mode":"auto-review"}`); status != http.StatusNotFound {
		t.Fatalf("POST workspace approval mode = %d, want 404", status)
	}
	if status := doStatus(t, ts.Client(), http.MethodGet, workspacePath, ""); status != http.StatusNotFound {
		t.Fatalf("GET workspace approval mode = %d, want 404", status)
	}
	_, body := doJSON(t, ts.Client(), http.MethodGet, sessionPath, "")
	if mode, _ := approvalModeBody(t, body); mode != "request-approval" {
		t.Fatalf("workspace endpoint changed session mode to %q", mode)
	}

	// Removed rule-pack routes are no longer mounted.
	for _, tc := range []struct {
		method string
		path   string
		body   string
	}{
		{http.MethodGet, "/v1/rules/packs", ""},
		{http.MethodPut, "/v1/rules/packs/go-toolchain/install", "{}"},
		{http.MethodDelete, "/v1/rules/packs/go-toolchain", ""},
	} {
		if status := doStatus(t, ts.Client(), tc.method, ts.URL+tc.path, tc.body); status != http.StatusNotFound {
			t.Fatalf("%s %s = %d, want 404", tc.method, tc.path, status)
		}
	}

	// Normal authentication is required on the session permission routes.
	for _, tc := range []struct {
		method string
		body   string
	}{
		{http.MethodGet, ""},
		{http.MethodPost, `{"mode":"auto-review"}`},
	} {
		req, err := http.NewRequest(tc.method, sessionPath, strings.NewReader(tc.body))
		if err != nil {
			t.Fatalf("NewRequest: %v", err)
		}
		if tc.body != "" {
			req.Header.Set("Content-Type", "application/json")
		}
		resp, err := ts.Client().Do(req)
		if err != nil {
			t.Fatalf("%s approval mode (anon): %v", tc.method, err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("%s approval mode without token = %d, want 401", tc.method, resp.StatusCode)
		}
	}

	// The public share surface is read-only: it cannot change permissions.
	_, share := doJSON(t, ts.Client(), http.MethodPost, ts.URL+"/v1/sessions/"+id+"/share", "")
	token, _ := share["token"].(string)
	if token == "" {
		t.Fatalf("share token missing in %v", share)
	}
	req, err := http.NewRequest(http.MethodPost, ts.URL+"/v1/shared/"+token+"/approval-mode",
		strings.NewReader(`{"mode":"full-access","confirm_full_access":true}`))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatalf("POST shared approval mode: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("POST shared approval mode status = %d, want 404", resp.StatusCode)
	}
	_, body = doJSON(t, ts.Client(), http.MethodGet, sessionPath, "")
	if mode, _ := approvalModeBody(t, body); mode != "request-approval" {
		t.Fatalf("shared endpoint changed session mode to %q", mode)
	}

	// The legacy rule_hint payload is rejected instead of silently kept.
	status, body = doJSON(t, ts.Client(), http.MethodPost,
		ts.URL+"/v1/sessions/"+id+"/approvals/"+domain.NewEventID().String(),
		`{"call_id":"tc_00000000000000000000000000000000","args_hash":"x","decision":"allow","rule_hint":{"trust":""}}`)
	if status != http.StatusBadRequest {
		t.Fatalf("resolve approval with rule_hint = (%d, %v), want 400", status, body)
	}
}

func newApprovalBindingServer(t *testing.T, model domain.Model, tool *fakes.FakeTool) *httptest.Server {
	t.Helper()
	ctx := t.Context()
	store, err := session.OpenSQLiteStore(ctx, filepath.Join(t.TempDir(), "sessions.db"))
	if err != nil {
		t.Fatalf("OpenSQLiteStore: %v", err)
	}
	t.Cleanup(func() { store.Close() })
	resolved := &config.ResolvedConfig{
		Providers: []config.ResolvedProvider{{
			Name:   "test",
			Model:  model,
			Models: []config.Model{{Name: "model-a", ContextWindow: 128000}},
		}},
		Default:  config.ProviderModelRef{Provider: "test", Model: "model-a"},
		Limits:   domain.DefaultLimits(),
		Approval: config.ResolvedApproval{Mode: permission.ModeRequestApproval},
	}
	artStore, err := artifact.Open(filepath.Join(t.TempDir(), "artifacts"), resolved.Limits.MaxArtifactBytes)
	if err != nil {
		t.Fatalf("open artifact store: %v", err)
	}
	proc := &app.ProcessRuntime{
		Current:    resolved.Default,
		Store:      store,
		Artifact:   artStore,
		Questioner: domain.AutonomousQuestioner{},
	}
	proc.SwapResolved(resolved)
	registry := agent.NewToolRegistry()
	if err := registry.Register(tool); err != nil {
		t.Fatalf("register tool: %v", err)
	}
	broker := runtimeevent.NewBroker(runtimeevent.WithDurableQueue(4096))
	t.Cleanup(broker.Close)
	svc := app.NewSingletonWorkspaceService(&app.Bootstrap{
		ProcessRuntime: proc,
		Registry:       registry,
		Policy:         agent.DefaultPolicy{},
	}, broker, app.SessionServiceConfig{})
	t.Cleanup(func() { _ = svc.Shutdown(context.Background()) })
	srv, err := New(Config{Token: testToken, Version: "test", Service: svc})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	ts := httptest.NewServer(srv.Handler())
	t.Cleanup(ts.Close)
	return ts
}

func TestResolveApprovalBindingMismatchRejectsTamperedHash(t *testing.T) {
	call := domain.ToolCall{
		ID:        domain.NewToolCallID(),
		Name:      "dangerous",
		Arguments: json.RawMessage(`{"path":"x"}`),
	}
	model := fakes.NewFakeModel(
		fakes.ScriptEntry{ToolCalls: []domain.ToolCall{call}, StopReason: domain.StopToolUse},
		fakes.ScriptEntry{Text: "done", StopReason: domain.StopEndTurn},
	)
	tool := fakes.NewFakeTool(domain.ToolDefinition{
		Name:         "dangerous",
		Description:  "dangerous operation",
		InputSchema:  json.RawMessage(`{"type":"object"}`),
		Capabilities: []domain.Capability{domain.CapWorkspaceOut},
		Source:       domain.ToolSourceBuiltin,
	}, domain.ToolResult{
		Status:  domain.ToolStatusSuccess,
		Content: []domain.ContentPart{{Kind: domain.PartText, Text: "ok"}},
	})
	ts := newApprovalBindingServer(t, model, tool)
	id := createTestSession(t, ts)
	status, body := doJSON(t, ts.Client(), http.MethodPost, ts.URL+"/v1/sessions/"+id+"/prompts", `{"prompt":"go"}`)
	if status != http.StatusAccepted {
		t.Fatalf("submit prompt = (%d, %v)", status, body)
	}

	var approval map[string]any
	deadline := time.Now().Add(5 * time.Second)
	for approval == nil && time.Now().Before(deadline) {
		_, snap := doJSON(t, ts.Client(), http.MethodGet, ts.URL+"/v1/sessions/"+id+"/snapshot", "")
		requests, _ := snap["pending_requests"].([]any)
		for _, raw := range requests {
			req := raw.(map[string]any)
			if req["kind"] == "approval" {
				approval, _ = req["approval"].(map[string]any)
				break
			}
		}
		if approval == nil {
			time.Sleep(20 * time.Millisecond)
		}
	}
	if approval == nil {
		t.Fatal("timed out waiting for a pending approval")
	}
	approvalID, _ := approval["approval_id"].(string)
	callID, _ := approval["call_id"].(string)
	argsHash, _ := approval["args_hash"].(string)
	if approvalID == "" || callID == "" || argsHash == "" {
		t.Fatalf("approval binding incomplete: %v", approval)
	}

	path := ts.URL + "/v1/sessions/" + id + "/approvals/" + approvalID
	status, body = doJSON(t, ts.Client(), http.MethodPost, path,
		fmt.Sprintf(`{"call_id":%q,"args_hash":"tampered","decision":"allow"}`, callID))
	if status != http.StatusConflict {
		t.Fatalf("tampered binding = (%d, %v), want 409", status, body)
	}
	if errObj, _ := body["error"].(map[string]any); errObj["code"] != "binding_mismatch" {
		t.Fatalf("tampered binding error = %v, want binding_mismatch", body)
	}

	status, body = doJSON(t, ts.Client(), http.MethodPost, path,
		fmt.Sprintf(`{"call_id":%q,"args_hash":%q,"decision":"allow","client":"test"}`, callID, argsHash))
	if status != http.StatusOK || body["resolved"] != true {
		t.Fatalf("matching binding = (%d, %v), want 200 with resolved=true", status, body)
	}
	waitIdle(t, ts, id)
}
