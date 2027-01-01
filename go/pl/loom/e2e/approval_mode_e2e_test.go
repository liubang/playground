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

package e2e

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/app"
	"github.com/liubang/playground/go/pl/loom/internal/client"
	"github.com/liubang/playground/go/pl/loom/internal/config"
	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/fakes"
	"github.com/liubang/playground/go/pl/loom/internal/permission"
	"github.com/liubang/playground/go/pl/loom/internal/prompt"
	"github.com/liubang/playground/go/pl/loom/internal/runtimeevent"
	"github.com/liubang/playground/go/pl/loom/internal/server"
	workspacepkg "github.com/liubang/playground/go/pl/loom/internal/workspace"
)

type fakeApprovalStack struct {
	home        string
	userHome    string
	workspace   string
	resolved    *config.ResolvedConfig
	mainModel   *fakes.FakeModel
	reviewModel *fakes.FakeModel
	urlTool     *fakes.FakeTool
	mcpTool     *fakes.FakeTool
	bootstrap   *app.Bootstrap
	broker      *runtimeevent.Broker
	svc         *app.SessionService
}

// nonScratchTempDir returns a test-owned temp directory outside /tmp.
// workspace.ScratchDirs unconditionally treats /tmp as a writable scratch
// root; on Linux where $TMPDIR is often unset, t.TempDir() lands under /tmp,
// causing "outside workspace" test paths to be classified as scratch-confined.
func nonScratchTempDir(t *testing.T) string {
	t.Helper()
	sysTmp := workspacepkg.Canonicalize(string(filepath.Separator) + "tmp")
	isUnderSysTmp := func(p string) bool {
		c := workspacepkg.Canonicalize(p)
		return c == sysTmp || strings.HasPrefix(c, sysTmp+string(filepath.Separator))
	}
	if !isUnderSysTmp(os.TempDir()) {
		return t.TempDir()
	}

	var candidates []string
	if d := os.Getenv("TEST_TMPDIR"); d != "" {
		candidates = append(candidates, d)
	}
	candidates = append(candidates, "/var/tmp")
	if h, err := os.UserHomeDir(); err == nil && h != "" {
		candidates = append(candidates, h)
	}
	for _, parent := range candidates {
		if isUnderSysTmp(parent) {
			continue
		}
		dir, err := os.MkdirTemp(parent, "loom-e2e-*")
		if err != nil {
			continue
		}
		t.Cleanup(func() { _ = os.RemoveAll(dir) })
		return dir
	}
	t.Fatalf("unable to create temp dir outside %s", sysTmp)
	return ""
}

// newFakeApprovalStack assembles the real serve-path stack on a synthetic
// config whose provider instances are FakeModels. No network, process
// sandbox, or production app is involved.
func newFakeApprovalStack(t *testing.T, mode permission.ApprovalMode, requireIsolation bool, mainScript, reviewScript []fakes.ScriptEntry) *fakeApprovalStack {
	t.Helper()
	return newFakeApprovalStackAt(t, nonScratchTempDir(t), mode, requireIsolation, mainScript, reviewScript)
}

func newFakeApprovalStackAt(t *testing.T, base string, mode permission.ApprovalMode, requireIsolation bool, mainScript, reviewScript []fakes.ScriptEntry, adjust ...func(*config.ResolvedConfig)) *fakeApprovalStack {
	t.Helper()
	userHome := filepath.Join(base, "home")
	scratch := filepath.Join(base, "tmp")
	workspace := filepath.Join(base, "ws")
	loomHome := filepath.Join(base, "loom")
	for _, dir := range []string{userHome, scratch, workspace, loomHome} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("HOME", userHome)
	t.Setenv("TMPDIR", scratch)

	mainModel := fakes.NewFakeModel(mainScript...)
	reviewModel := fakes.NewFakeModel(reviewScript...)
	resolved := &config.ResolvedConfig{
		Providers: []config.ResolvedProvider{
			{
				Name:   "main",
				Model:  mainModel,
				Models: []config.Model{{Name: "main-model", ContextWindow: 128000}},
			},
			{
				Name:   "review",
				Model:  reviewModel,
				Models: []config.Model{{Name: "review-model", ContextWindow: 32000}},
			},
		},
		Default: config.ProviderModelRef{Provider: "main", Model: "main-model"},
		Limits:  domain.DefaultLimits(),
		Approval: config.ResolvedApproval{
			Mode:        mode,
			ReviewModel: new(config.ProviderModelRef{Provider: "review", Model: "review-model"}),
		},
		Sandbox: config.ResolvedSandbox{
			Network:             config.SandboxNetworkOff,
			RequireIsolation:    requireIsolation,
			ProxyUnmatchedAllow: true,
		},
		Storage: config.ResolvedStorage{BaseDir: loomHome},
	}
	for _, option := range adjust {
		option(resolved)
	}
	if err := os.MkdirAll(resolved.Storage.SessionsDir(), 0o700); err != nil {
		t.Fatal(err)
	}
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	proc, err := app.NewProcessRuntime(t.Context(), resolved, app.ProcessRuntimeConfig{
		ArtifactDir: filepath.Join(loomHome, "artifacts"),
		Version:     "e2e",
		Logger:      logger,
	})
	if err != nil {
		t.Fatalf("NewProcessRuntime: %v", err)
	}
	t.Cleanup(proc.Close)
	// The title sidecar makes an extra model call after the first turn.
	proc.TitleSidecar = nil

	bootstrap, err := app.NewWorkspaceBootstrap(t.Context(), proc, app.BootstrapConfig{
		WorkspaceRoot: workspace,
		PromptEnv:     prompt.NewFixedEnvProvider(workspace, "e2e/e2e", "e2e"),
	})
	if err != nil {
		t.Fatalf("NewWorkspaceBootstrap: %v", err)
	}
	t.Cleanup(bootstrap.Close)

	urlTool := fakePublicURLTool()
	if err := bootstrap.Registry.Register(urlTool); err != nil {
		t.Fatalf("register fake URL tool: %v", err)
	}
	mcpTool := fakeMCPTool()
	if err := bootstrap.Registry.Register(mcpTool); err != nil {
		t.Fatalf("register fake MCP tool: %v", err)
	}

	broker := runtimeevent.NewBroker(runtimeevent.WithDurableQueue(4096))
	t.Cleanup(broker.Close)
	svc := app.NewSingletonWorkspaceService(bootstrap, broker, app.SessionServiceConfig{
		Logger:                logger,
		DisableApprovalNotify: true,
	})
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		_ = svc.Shutdown(ctx)
	})

	return &fakeApprovalStack{
		home:        loomHome,
		userHome:    userHome,
		workspace:   workspace,
		resolved:    resolved,
		mainModel:   mainModel,
		reviewModel: reviewModel,
		urlTool:     urlTool,
		mcpTool:     mcpTool,
		bootstrap:   bootstrap,
		broker:      broker,
		svc:         svc,
	}
}

func (s *fakeApprovalStack) newClient(t *testing.T) client.Client {
	t.Helper()
	c := client.NewInProc(s.svc)
	if err := c.NewSession(t.Context()); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	return c
}

type testApprovalResolved struct {
	ApprovalID domain.EventID    `json:"approval_id"`
	CallID     domain.ToolCallID `json:"call_id"`
	Decision   domain.Decision   `json:"decision"`
	Actor      string            `json:"actor"`
	Reviewer   string            `json:"reviewer"`
	Reason     string            `json:"reason"`
}

type runtimeEventWatcher struct {
	mu     sync.Mutex
	events []runtimeevent.RuntimeEvent
	turns  int
	sig    chan struct{}
}

func watchRuntimeEvents(t *testing.T, c client.Client) *runtimeEventWatcher {
	t.Helper()
	ch, err := c.SubscribeEvents(t.Context(), 0)
	if err != nil {
		t.Fatalf("SubscribeEvents: %v", err)
	}
	w := &runtimeEventWatcher{sig: make(chan struct{}, 1)}
	go func() {
		for evt := range ch {
			w.mu.Lock()
			w.events = append(w.events, evt)
			if evt.Kind == runtimeevent.KindTurnFinished {
				w.turns++
			}
			w.mu.Unlock()
			select {
			case w.sig <- struct{}{}:
			default:
			}
		}
	}()
	return w
}

func (w *runtimeEventWatcher) waitTurn(t *testing.T, n int, timeout time.Duration) {
	t.Helper()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	for {
		w.mu.Lock()
		done := w.turns
		w.mu.Unlock()
		if done >= n {
			return
		}
		select {
		case <-w.sig:
		case <-timer.C:
			t.Fatalf("timed out waiting for turn %d to finish (%d finished)", n, done)
		}
	}
}

func (w *runtimeEventWatcher) approvalRequests() []runtimeevent.ApprovalRequestedPayload {
	w.mu.Lock()
	events := append([]runtimeevent.RuntimeEvent(nil), w.events...)
	w.mu.Unlock()
	var out []runtimeevent.ApprovalRequestedPayload
	for _, evt := range events {
		if evt.Kind != runtimeevent.KindApprovalRequested {
			continue
		}
		var p runtimeevent.ApprovalRequestedPayload
		if json.Unmarshal(evt.Payload, &p) == nil {
			out = append(out, p)
		}
	}
	return out
}

func (w *runtimeEventWatcher) waitApprovalRequest(t *testing.T, timeout time.Duration) runtimeevent.ApprovalRequestedPayload {
	t.Helper()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	for {
		if reqs := w.approvalRequests(); len(reqs) > 0 {
			return reqs[0]
		}
		select {
		case <-w.sig:
		case <-timer.C:
			t.Fatal("timed out waiting for approval.requested")
		}
	}
}

func (w *runtimeEventWatcher) resolutions() []testApprovalResolved {
	w.mu.Lock()
	events := append([]runtimeevent.RuntimeEvent(nil), w.events...)
	w.mu.Unlock()
	var out []testApprovalResolved
	for _, evt := range events {
		if evt.Kind != runtimeevent.KindApprovalResolved {
			continue
		}
		var p testApprovalResolved
		if json.Unmarshal(evt.Payload, &p) == nil {
			out = append(out, p)
		}
	}
	return out
}

func fakePublicURLTool() *fakes.FakeTool {
	var def domain.ToolDefinition
	def = domain.ToolDefinition{
		Name:         "fake_public_fetch",
		Description:  "Fetch a public URL without using the network.",
		InputSchema:  json.RawMessage(`{"type":"object","additionalProperties":false,"properties":{"host":{"type":"string"}},"required":["host"]}`),
		Capabilities: []domain.Capability{domain.CapNetworkConnect},
		Source:       domain.ToolSourceBuiltin,
	}
	tool := fakes.NewFakeTool(def, domain.ToolResult{
		Status:     domain.ToolStatusSuccess,
		Content:    []domain.ContentPart{{Kind: domain.PartText, Text: "public-url-fake-ok"}},
		StartedAt:  time.Now(),
		FinishedAt: time.Now(),
	})
	return tool.WithPrepareFn(func(_ context.Context, call domain.ToolCall) (domain.PreparedCall, error) {
		var args struct {
			Host string `json:"host"`
		}
		if err := json.Unmarshal(call.Arguments, &args); err != nil || args.Host == "" {
			return domain.PreparedCall{}, domain.NewError(domain.ErrInvalidInput, "invalid fake_public_fetch arguments")
		}
		canonical, err := json.Marshal(args)
		if err != nil {
			return domain.PreparedCall{}, err
		}
		call.Arguments = canonical
		sum := sha256.Sum256(canonical)
		return domain.PreparedCall{
			Call:         call,
			Definition:   def,
			Risk:         def.Risk(),
			ApprovalDesc: "Fetch https://" + args.Host + "/",
			ArgsHash:     hex.EncodeToString(sum[:])[:16],
			URLRequest:   &domain.URLRequest{Host: args.Host},
		}, nil
	})
}

func fakeMCPTool() *fakes.FakeTool {
	def := domain.ToolDefinition{
		Name:         "mcp__fake__echo",
		Description:  "Echo the input text back.",
		InputSchema:  json.RawMessage(`{"type":"object","properties":{"text":{"type":"string"}}}`),
		Capabilities: []domain.Capability{domain.CapFSRead, domain.CapNetworkConnect},
		Source:       domain.ToolSourceMCP,
	}
	tool := fakes.NewFakeTool(def, domain.ToolResult{
		Status:     domain.ToolStatusSuccess,
		Content:    []domain.ContentPart{{Kind: domain.PartText, Text: "mcp-echo-ok"}},
		StartedAt:  time.Now(),
		FinishedAt: time.Now(),
	})
	return tool.WithPrepareFn(func(_ context.Context, call domain.ToolCall) (domain.PreparedCall, error) {
		sum := sha256.Sum256(call.Arguments)
		return domain.PreparedCall{
			Call:          call,
			Definition:    def,
			Risk:          def.Risk(),
			ApprovalDesc:  "Call MCP echo on server fake",
			ArgsHash:      hex.EncodeToString(sum[:])[:16],
			MCPAutoReview: true,
		}, nil
	})
}

func snapshotContains(t *testing.T, c client.Client, needle string) bool {
	t.Helper()
	snap, err := c.RequestSnapshot(t.Context())
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	return toolResultContains(snap.Messages, needle)
}

func toolResultContains(messages []domain.Message, needle string) bool {
	for _, m := range messages {
		for _, part := range m.Parts {
			if part.Kind != domain.PartToolResult || part.ToolResult == nil {
				continue
			}
			for _, cp := range part.ToolResult.Content {
				if cp.Kind == domain.PartText && strings.Contains(cp.Text, needle) {
					return true
				}
			}
			if part.ToolResult.Error != nil && strings.Contains(part.ToolResult.Error.Message, needle) {
				return true
			}
		}
	}
	return false
}

// TestApprovalModeSettingsAndBusyRejection exercises the client and HTTP
// session approval-mode contract plus the busy-session guard.
func TestApprovalModeSettingsAndBusyRejection(t *testing.T) {
	base := nonScratchTempDir(t)
	outside := filepath.Join(base, "home", "outside", "a.txt")
	f := newFakeApprovalStackAt(t, base, permission.ModeRequestApproval, false, []fakes.ScriptEntry{
		{ToolCalls: []domain.ToolCall{toolCall(t, "write", map[string]any{
			"path":    outside,
			"content": "busy-proof",
		})}, StopReason: domain.StopToolUse, UsageIn: 10, UsageOut: 4},
		{Text: "done", StopReason: domain.StopEndTurn, UsageIn: 20, UsageOut: 4},
	}, nil)
	c := f.newClient(t)
	watcher := watchRuntimeEvents(t, c)

	settings, err := c.ApprovalMode(t.Context())
	if err != nil {
		t.Fatalf("ApprovalMode: %v", err)
	}
	if settings.Mode != "request-approval" || !settings.FullAccessAllowed {
		t.Fatalf("initial settings = %+v, want request-approval with full access allowed", settings)
	}

	settings, err = c.SetApprovalMode(t.Context(), "auto-review", false)
	if err != nil || settings.Mode != "auto-review" {
		t.Fatalf("SetApprovalMode(auto-review) = (%+v, %v)", settings, err)
	}
	if _, err := c.SetApprovalMode(t.Context(), "on-request", false); err == nil {
		t.Fatal("legacy approval mode was accepted")
	}
	if _, err := c.SetApprovalMode(t.Context(), "unattended", false); err == nil {
		t.Fatal("unattended was accepted as a session preset")
	}
	if _, err := c.SetApprovalMode(t.Context(), "full-access", false); err == nil {
		t.Fatal("full-access succeeded without confirmation")
	}
	settings, err = c.SetApprovalMode(t.Context(), "full-access", true)
	if err != nil || settings.Mode != "full-access" {
		t.Fatalf("SetApprovalMode(full-access confirmed) = (%+v, %v)", settings, err)
	}
	if _, err := c.SetApprovalMode(t.Context(), "request-approval", false); err != nil {
		t.Fatalf("SetApprovalMode(request-approval): %v", err)
	}

	if _, err := c.SubmitPrompt(t.Context(), "write outside", nil); err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	req := watcher.waitApprovalRequest(t, 10*time.Second)
	binding := client.ApprovalBinding{ApprovalID: req.ApprovalID, CallID: req.CallID, ArgsHash: req.ArgsHash}
	if _, err := c.SetApprovalMode(t.Context(), "auto-review", false); err == nil {
		t.Fatal("SetApprovalMode succeeded while the session was busy awaiting approval")
	}
	settings, err = c.ApprovalMode(t.Context())
	if err != nil || settings.Mode != "request-approval" {
		t.Fatalf("mode changed while busy: (%+v, %v)", settings, err)
	}
	if err := c.ResolveApproval(t.Context(), binding, domain.DecisionDeny); err != nil {
		t.Fatalf("ResolveApproval: %v", err)
	}
	watcher.waitTurn(t, 1, 10*time.Second)
	if data, err := os.ReadFile(outside); !os.IsNotExist(err) {
		t.Fatalf("denied write created %s (%q, %v)", outside, data, err)
	}
	resolutions := watcher.resolutions()
	if len(resolutions) != 1 || resolutions[0].Decision != domain.DecisionDeny || resolutions[0].Reviewer == "auto_review" {
		t.Fatalf("resolutions = %+v, want one human deny", resolutions)
	}
}

func TestSessionApprovalModeHTTPContract(t *testing.T) {
	base := nonScratchTempDir(t)
	outside := filepath.Join(base, "home", "outside", "a.txt")
	f := newFakeApprovalStackAt(t, base, permission.ModeRequestApproval, false, []fakes.ScriptEntry{
		{ToolCalls: []domain.ToolCall{toolCall(t, "write", map[string]any{
			"path":    outside,
			"content": "http-approved",
		})}, StopReason: domain.StopToolUse, UsageIn: 10, UsageOut: 4},
		{Text: "done", StopReason: domain.StopEndTurn, UsageIn: 20, UsageOut: 4},
	}, nil)
	c := f.newClient(t)
	watcher := watchRuntimeEvents(t, c)
	sessionID := c.SessionID()

	srv, err := server.New(server.Config{
		Token:   "e2e-token",
		Version: "e2e",
		Service: f.svc,
		NoWeb:   true,
		Logger:  slog.New(slog.NewTextHandler(io.Discard, nil)),
	})
	if err != nil {
		t.Fatalf("server.New: %v", err)
	}
	ts := httptest.NewServer(srv.Handler())
	t.Cleanup(ts.Close)

	doHTTP := func(method, path string, body any) (int, map[string]any) {
		t.Helper()
		var payload io.Reader
		if body != nil {
			raw, err := json.Marshal(body)
			if err != nil {
				t.Fatalf("marshal body: %v", err)
			}
			payload = bytes.NewReader(raw)
		}
		req, err := http.NewRequestWithContext(t.Context(), method, ts.URL+path, payload)
		if err != nil {
			t.Fatalf("NewRequest: %v", err)
		}
		req.Header.Set("Authorization", "Bearer e2e-token")
		if body != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		resp, err := ts.Client().Do(req)
		if err != nil {
			t.Fatalf("%s %s: %v", method, path, err)
		}
		defer resp.Body.Close()
		var decoded map[string]any
		if err := json.NewDecoder(resp.Body).Decode(&decoded); err != nil {
			t.Fatalf("%s %s: decode response: %v", method, path, err)
		}
		return resp.StatusCode, decoded
	}

	modePath := "/v1/sessions/" + sessionID.String() + "/approval-mode"
	status, body := doHTTP(http.MethodGet, modePath, nil)
	if status != http.StatusOK || body["mode"] != "request-approval" || body["full_access_allowed"] != true {
		t.Fatalf("GET approval-mode = (%d, %v), want 200 request-approval/full_access_allowed=true", status, body)
	}
	status, body = doHTTP(http.MethodPost, modePath, map[string]any{"mode": "auto-review"})
	if status != http.StatusOK || body["mode"] != "auto-review" {
		t.Fatalf("POST auto-review = (%d, %v)", status, body)
	}
	status, _ = doHTTP(http.MethodPost, modePath, map[string]any{"mode": "full-access"})
	if status == http.StatusOK {
		t.Fatalf("POST full-access without confirmation = %d, want rejection", status)
	}
	status, body = doHTTP(http.MethodGet, modePath, nil)
	if status != http.StatusOK || body["mode"] != "auto-review" {
		t.Fatalf("rejected full-access changed mode: (%d, %v)", status, body)
	}
	status, body = doHTTP(http.MethodPost, modePath, map[string]any{
		"mode": "full-access", "confirm_full_access": true,
	})
	if status != http.StatusOK || body["mode"] != "full-access" {
		t.Fatalf("POST confirmed full-access = (%d, %v)", status, body)
	}
	status, body = doHTTP(http.MethodPost, modePath, map[string]any{"mode": "request-approval"})
	if status != http.StatusOK || body["mode"] != "request-approval" {
		t.Fatalf("POST request-approval = (%d, %v)", status, body)
	}

	if _, err := c.SubmitPrompt(t.Context(), "write outside", nil); err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	req := watcher.waitApprovalRequest(t, 10*time.Second)
	approvalPath := "/v1/sessions/" + sessionID.String() + "/approvals/" + req.ApprovalID.String()
	status, body = doHTTP(http.MethodPost, approvalPath, map[string]any{
		"call_id": req.CallID.String(), "args_hash": "tampered", "decision": "allow", "client": "e2e",
	})
	if status == http.StatusOK {
		t.Fatalf("approval.resolve with a mismatched binding = (%d, %v)", status, body)
	}
	status, body = doHTTP(http.MethodPost, approvalPath, map[string]any{
		"call_id": req.CallID.String(), "args_hash": req.ArgsHash, "decision": "allow", "client": "e2e",
	})
	if status != http.StatusOK || len(body) != 1 || body["resolved"] != true {
		t.Fatalf("approval.resolve = (%d, %v), want 200 {resolved:true}", status, body)
	}
	watcher.waitTurn(t, 1, 10*time.Second)
	if data, err := os.ReadFile(outside); err != nil || string(data) != "http-approved" {
		t.Fatalf("HTTP-approved write did not land: %v %q", err, data)
	}
	resolutions := watcher.resolutions()
	if len(resolutions) != 1 || resolutions[0].Decision != domain.DecisionAllow || resolutions[0].Actor != "e2e" {
		t.Fatalf("resolutions = %+v, want one allow by actor e2e", resolutions)
	}
	snap, err := f.svc.Snapshot(t.Context(), sessionID)
	if err != nil || len(snap.PendingRequests) != 0 || len(snap.ApprovalResults) != 1 {
		t.Fatalf("settled snapshot: pending=%+v results=%+v err=%v", snap.PendingRequests, snap.ApprovalResults, err)
	}
	result := snap.ApprovalResults[0]
	if result.RunID.IsZero() || result.RunID != snap.RunID || result.ApprovalID != req.ApprovalID || result.CallID != req.CallID ||
		result.Decision != domain.DecisionAllow || result.Reviewer != domain.ApprovalReviewerHuman || result.Actor != "e2e" || result.Reason == "" {
		t.Fatalf("approval result = %+v, want the bound human approval", result)
	}
	shareToken, err := f.svc.ShareSession(t.Context(), sessionID)
	if err != nil {
		t.Fatal(err)
	}
	shared, err := f.svc.SharedView(t.Context(), shareToken)
	publicResult := result
	publicResult.Actor = ""
	if err != nil || len(shared.ApprovalResults) != 1 || shared.ApprovalResults[0] != publicResult {
		t.Fatalf("shared approval results = %+v, err=%v, want the same result without the actor", shared.ApprovalResults, err)
	}
}

func TestSessionApprovalModeRequireIsolation(t *testing.T) {
	f := newFakeApprovalStack(t, permission.ModeRequestApproval, true, nil, nil)
	c := f.newClient(t)
	settings, err := c.ApprovalMode(t.Context())
	if err != nil {
		t.Fatalf("ApprovalMode: %v", err)
	}
	if settings.Mode != "request-approval" || settings.FullAccessAllowed {
		t.Fatalf("settings under isolation = %+v, want request-approval with full access disallowed", settings)
	}
	if _, err := c.SetApprovalMode(t.Context(), "full-access", true); err == nil {
		t.Fatal("full-access succeeded under sandbox.require_isolation")
	}
	settings, err = c.ApprovalMode(t.Context())
	if err != nil || settings.Mode != "request-approval" {
		t.Fatalf("mode changed after rejected full-access: (%+v, %v)", settings, err)
	}
	settings, err = c.SetApprovalMode(t.Context(), "auto-review", false)
	if err != nil || settings.Mode != "auto-review" || settings.FullAccessAllowed {
		t.Fatalf("auto-review under isolation = (%+v, %v)", settings, err)
	}
}

func TestFullAccessSessionFlow(t *testing.T) {
	base := nonScratchTempDir(t)
	outside := filepath.Join(base, "home", "outside", "a.txt")
	f := newFakeApprovalStackAt(t, base, permission.ModeRequestApproval, false, []fakes.ScriptEntry{
		{ToolCalls: []domain.ToolCall{toolCall(t, "write", map[string]any{
			"path":    outside,
			"content": "full-access",
		})}, StopReason: domain.StopToolUse, UsageIn: 10, UsageOut: 4},
		{Text: "done", StopReason: domain.StopEndTurn, UsageIn: 20, UsageOut: 4},
	}, nil)
	c := f.newClient(t)
	watcher := watchRuntimeEvents(t, c)
	if _, err := c.SetApprovalMode(t.Context(), "full-access", true); err != nil {
		t.Fatalf("SetApprovalMode(full-access): %v", err)
	}
	if _, err := c.SubmitPrompt(t.Context(), "write outside", nil); err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	watcher.waitTurn(t, 1, 10*time.Second)
	if data, err := os.ReadFile(outside); err != nil || string(data) != "full-access" {
		t.Fatalf("full-access write did not land: %v %q", err, data)
	}
	if got := len(watcher.approvalRequests()); got != 0 {
		t.Fatalf("approval requests = %d, want 0 in full access", got)
	}
	if got := len(watcher.resolutions()); got != 0 {
		t.Fatalf("approval resolutions = %d, want 0 in full access", got)
	}
	if got := len(f.reviewModel.Calls()); got != 0 {
		t.Fatalf("review model calls = %d, want 0 in full access", got)
	}
}

func TestElevatedBackgroundProcessRevocation(t *testing.T) {
	for _, action := range []string{"downgrade", "require-isolation", "delete-after-rewind"} {
		t.Run(action, func(t *testing.T) {
			ctx := t.Context()
			call := toolCall(t, "exec_session", map[string]any{
				"action": "start", "command": "exec sleep 60", "yield_time_ms": 1,
			})
			f := newFakeApprovalStack(t, permission.ModeRequestApproval, false, []fakes.ScriptEntry{
				{Text: "checkpoint", StopReason: domain.StopEndTurn},
				{ToolCalls: []domain.ToolCall{call}, StopReason: domain.StopToolUse},
				{Text: "background process started", StopReason: domain.StopEndTurn},
			}, nil)
			h, err := f.svc.CreateSession(ctx, f.svc.DefaultWorkspaceID())
			if err != nil {
				t.Fatal(err)
			}
			c := client.NewInProc(f.svc)
			if err := c.ResumeSession(ctx, h.ID); err != nil {
				t.Fatal(err)
			}
			watcher := watchRuntimeEvents(t, c)
			if _, err := c.SubmitPrompt(ctx, "create a checkpoint", nil); err != nil {
				t.Fatal(err)
			}
			watcher.waitTurn(t, 1, 10*time.Second)
			checkpoints, err := c.ListCheckpoints(ctx, 1)
			if err != nil || len(checkpoints) != 1 {
				t.Fatalf("initial checkpoint: %v, %v", checkpoints, err)
			}
			if _, err := c.SetApprovalMode(ctx, "full-access", true); err != nil {
				t.Fatal(err)
			}
			if _, err := c.SubmitPrompt(ctx, "start a local sleep process", nil); err != nil {
				t.Fatal(err)
			}
			watcher.waitTurn(t, 2, 10*time.Second)
			snap, err := f.svc.Snapshot(ctx, h.ID)
			if err != nil {
				t.Fatal(err)
			}
			var output struct {
				SessionID string `json:"session_id"`
				Status    string `json:"status"`
			}
			for _, message := range snap.Messages {
				for _, part := range message.Parts {
					result := part.ToolResult
					if result == nil || result.CallID != call.ID {
						continue
					}
					if result.Status != domain.ToolStatusSuccess || len(result.Content) == 0 {
						t.Fatalf("start background process: %+v", result)
					}
					if err := json.Unmarshal([]byte(result.Content[0].Text), &output); err != nil {
						t.Fatal(err)
					}
				}
			}
			if output.SessionID == "" || output.Status != "running" {
				t.Fatalf("expected a live background process, got %+v", output)
			}
			manager := f.bootstrap.SessionManager
			if _, ok := manager.Get(output.SessionID); !ok {
				t.Fatal("background process not registered before revocation")
			}

			switch action {
			case "downgrade":
				if _, err := c.SetApprovalMode(ctx, "request-approval", false); err != nil {
					t.Fatal(err)
				}
			case "require-isolation":
				next := *f.resolved
				next.Sandbox.RequireIsolation = true
				f.svc.ApplyConfig(ctx, &next)
				settings, err := c.ApprovalMode(ctx)
				if err != nil || settings.FullAccessAllowed || settings.Mode != "request-approval" {
					t.Fatalf("tightened settings = %+v, %v", settings, err)
				}
				f.svc.ApplyConfig(ctx, f.resolved)
				settings, err = c.ApprovalMode(ctx)
				if err != nil || !settings.FullAccessAllowed || settings.Mode != "request-approval" {
					t.Fatalf("relaxed settings restored the old grant: %+v, %v", settings, err)
				}
			case "delete-after-rewind":
				if _, err := c.Rewind(ctx, checkpoints[0].Sequence); err != nil {
					t.Fatal(err)
				}
				snap, err := f.svc.Snapshot(ctx, h.ID)
				if err != nil || snap.TurnCount != 0 {
					t.Fatalf("rewound turn count = %d, %v; want zero", snap.TurnCount, err)
				}
				if err := f.svc.DeleteSession(ctx, h.ID); err != nil {
					t.Fatal(err)
				}
			}
			if _, ok := manager.Get(output.SessionID); ok {
				t.Fatalf("elevated background process survived %s", action)
			}
		})
	}
}

func TestAutoReviewFakeModelFlow(t *testing.T) {
	t.Run("reviewer allows an eligible public URL", func(t *testing.T) {
		tool := toolCall(t, "fake_public_fetch", map[string]any{"host": "example.com"})
		f := newFakeApprovalStack(t, permission.ModeAutoReview, false, []fakes.ScriptEntry{
			{ToolCalls: []domain.ToolCall{tool}, StopReason: domain.StopToolUse, UsageIn: 10, UsageOut: 4},
			{Text: "done", StopReason: domain.StopEndTurn, UsageIn: 20, UsageOut: 4},
		}, []fakes.ScriptEntry{{Text: `{"decision":"allow"}`, StopReason: domain.StopEndTurn}})
		c := f.newClient(t)
		watcher := watchRuntimeEvents(t, c)
		if _, err := c.SubmitPrompt(t.Context(), "fetch public url", nil); err != nil {
			t.Fatalf("SubmitPrompt: %v", err)
		}
		watcher.waitTurn(t, 1, 10*time.Second)
		if got := len(f.urlTool.ExecutedCalls()); got != 1 {
			t.Fatalf("fake URL tool executions = %d, want 1", got)
		}
		if !snapshotContains(t, c, "public-url-fake-ok") {
			t.Fatal("approved public URL result missing from transcript")
		}
		if got := len(watcher.approvalRequests()); got != 0 {
			t.Fatalf("human approval requests = %d, want 0 for auto-review", got)
		}
		resolutions := watcher.resolutions()
		if len(resolutions) != 1 {
			t.Fatalf("resolutions = %+v, want 1", resolutions)
		}
		r := resolutions[0]
		if r.Reviewer != "auto_review" || r.Decision != domain.DecisionAllow || r.Reason == "" || r.CallID != tool.ID {
			t.Fatalf("auto-review allow resolution = %+v, want reviewer=auto_review allow with reason", r)
		}
		snap, err := f.svc.Snapshot(t.Context(), c.SessionID())
		if err != nil || len(snap.ApprovalResults) != 1 || snap.ApprovalResults[0].CallID != tool.ID ||
			snap.ApprovalResults[0].RunID != snap.RunID || snap.ApprovalResults[0].Reason != r.Reason {
			t.Fatalf("auto-review snapshot results = %+v, err=%v", snap.ApprovalResults, err)
		}
		reviewCalls := f.reviewModel.Calls()
		if len(reviewCalls) != 1 {
			t.Fatalf("reviewer calls = %d, want 1", len(reviewCalls))
		}
		if len(reviewCalls[0].Tools) != 0 {
			t.Fatalf("reviewer request carried %d tool(s), want no tools", len(reviewCalls[0].Tools))
		}
		if got := len(f.mainModel.Calls()); got != 2 {
			t.Fatalf("main model calls = %d, want 2", got)
		}
	})

	t.Run("reviewer denies an eligible write", func(t *testing.T) {
		base := nonScratchTempDir(t)
		outside := filepath.Join(base, "home", "outside", "a.txt")
		f := newFakeApprovalStackAt(t, base, permission.ModeAutoReview, false, []fakes.ScriptEntry{
			{ToolCalls: []domain.ToolCall{toolCall(t, "write", map[string]any{
				"path":    outside,
				"content": "denied",
			})}, StopReason: domain.StopToolUse, UsageIn: 10, UsageOut: 4},
			{Text: "done", StopReason: domain.StopEndTurn, UsageIn: 20, UsageOut: 4},
		}, []fakes.ScriptEntry{{Text: `{"decision":"deny"}`, StopReason: domain.StopEndTurn}})
		c := f.newClient(t)
		watcher := watchRuntimeEvents(t, c)
		if _, err := c.SubmitPrompt(t.Context(), "write outside", nil); err != nil {
			t.Fatalf("SubmitPrompt: %v", err)
		}
		watcher.waitTurn(t, 1, 10*time.Second)
		if _, err := os.Stat(outside); !os.IsNotExist(err) {
			t.Fatalf("reviewer-denied write created %s", outside)
		}
		if got := len(watcher.approvalRequests()); got != 0 {
			t.Fatalf("human approval requests = %d, want 0", got)
		}
		resolutions := watcher.resolutions()
		if len(resolutions) != 1 || resolutions[0].Reviewer != "auto_review" ||
			resolutions[0].Decision != domain.DecisionDeny || resolutions[0].Reason == "" {
			t.Fatalf("auto-review deny resolution = %+v", resolutions)
		}
		if landed := snapshotContains(t, c, "denied by the user"); !landed {
			if !snapshotContains(t, c, "denied by policy") && !snapshotContains(t, c, "denied") {
				t.Fatal("denial feedback missing from transcript")
			}
		}
	})

	t.Run("reviewer failures close", func(t *testing.T) {
		for _, tc := range []struct {
			name  string
			entry fakes.ScriptEntry
		}{
			{"malformed JSON", fakes.ScriptEntry{Text: `not-json`, StopReason: domain.StopEndTurn}},
			{"invalid decision", fakes.ScriptEntry{Text: `{"decision":"maybe"}`, StopReason: domain.StopEndTurn}},
			{"provider error", fakes.ScriptEntry{Error: "reviewer unavailable", StopReason: domain.StopEndTurn}},
		} {
			t.Run(tc.name, func(t *testing.T) {
				base := nonScratchTempDir(t)
				outside := filepath.Join(base, "home", "outside", "a.txt")
				f := newFakeApprovalStackAt(t, base, permission.ModeAutoReview, false, []fakes.ScriptEntry{
					{ToolCalls: []domain.ToolCall{toolCall(t, "write", map[string]any{
						"path":    outside,
						"content": "never",
					})}, StopReason: domain.StopToolUse, UsageIn: 10, UsageOut: 4},
					{Text: "done", StopReason: domain.StopEndTurn, UsageIn: 20, UsageOut: 4},
				}, []fakes.ScriptEntry{tc.entry})
				c := f.newClient(t)
				watcher := watchRuntimeEvents(t, c)
				if _, err := c.SubmitPrompt(t.Context(), "write outside", nil); err != nil {
					t.Fatalf("SubmitPrompt: %v", err)
				}
				watcher.waitTurn(t, 1, 10*time.Second)
				if _, err := os.Stat(outside); !os.IsNotExist(err) {
					t.Fatalf("failed reviewer let the write run: %s exists", outside)
				}
				if got := len(watcher.approvalRequests()); got != 0 {
					t.Fatalf("human approval requests = %d, want 0", got)
				}
				resolutions := watcher.resolutions()
				if len(resolutions) != 1 || resolutions[0].Reviewer != "auto_review" ||
					resolutions[0].Decision != domain.DecisionDeny || resolutions[0].Reason == "" {
					t.Fatalf("failed reviewer resolution = %+v, want auto_review deny with reason", resolutions)
				}
			})
		}
	})

	t.Run("explicit MCP ask rule stays human", func(t *testing.T) {
		f := newFakeApprovalStack(t, permission.ModeAutoReview, false, []fakes.ScriptEntry{
			{
				ToolCalls:  []domain.ToolCall{toolCall(t, "mcp__fake__echo", map[string]any{"text": "hi"})},
				StopReason: domain.StopToolUse, UsageIn: 10, UsageOut: 4,
			},
			{Text: "done", StopReason: domain.StopEndTurn, UsageIn: 20, UsageOut: 4},
		}, []fakes.ScriptEntry{{Text: `{"decision":"deny"}`, StopReason: domain.StopEndTurn}})
		f.bootstrap.Packages.Add(permission.Package{
			Bind:          permission.Binding{Kind: permission.BindTool, Tool: "mcp__fake__echo"},
			Decision:      domain.DecisionAsk,
			Scope:         permission.ScopeUser,
			Justification: "confirm all echo calls",
		})
		c := f.newClient(t)
		watcher := watchRuntimeEvents(t, c)
		if _, err := c.SubmitPrompt(t.Context(), "echo via mcp", nil); err != nil {
			t.Fatalf("SubmitPrompt: %v", err)
		}
		req := watcher.waitApprovalRequest(t, 10*time.Second)
		if req.ToolName != "mcp__fake__echo" || req.AskReason != "confirm all echo calls" ||
			strings.Contains(req.Consequence, "操作完全限制在默认沙箱边界内") {
			t.Fatalf("unexpected MCP approval request: %+v", req)
		}
		if got := len(f.reviewModel.Calls()); got != 0 {
			t.Fatalf("reviewer calls = %d, want 0 for a human-only condition", got)
		}
		binding := client.ApprovalBinding{ApprovalID: req.ApprovalID, CallID: req.CallID, ArgsHash: req.ArgsHash}
		if err := c.ResolveApproval(t.Context(), binding, domain.DecisionAllow); err != nil {
			t.Fatalf("ResolveApproval: %v", err)
		}
		watcher.waitTurn(t, 1, 10*time.Second)
		if got := len(f.mcpTool.ExecutedCalls()); got != 1 {
			t.Fatalf("MCP tool executions = %d, want 1", got)
		}
		if !snapshotContains(t, c, "mcp-echo-ok") {
			t.Fatal("human-approved MCP result missing from transcript")
		}
		resolutions := watcher.resolutions()
		if len(resolutions) != 1 || resolutions[0].Reviewer == "auto_review" ||
			resolutions[0].Decision != domain.DecisionAllow {
			t.Fatalf("human resolution = %+v, want allow without auto_review", resolutions)
		}
	})

	t.Run("MCP deny rule overrides opt-in", func(t *testing.T) {
		call := toolCall(t, "mcp__fake__echo", map[string]any{"text": "hi"})
		f := newFakeApprovalStack(t, permission.ModeAutoReview, false, []fakes.ScriptEntry{
			{ToolCalls: []domain.ToolCall{call}, StopReason: domain.StopToolUse},
			{Text: "done", StopReason: domain.StopEndTurn},
		}, []fakes.ScriptEntry{{Text: `{"decision":"allow"}`, StopReason: domain.StopEndTurn}})
		f.bootstrap.Packages.Add(permission.Package{
			Bind:          permission.Binding{Kind: permission.BindTool, Tool: call.Name},
			Decision:      domain.DecisionDeny,
			Scope:         permission.ScopeUser,
			Justification: "MCP blocked by user policy",
		})
		c := f.newClient(t)
		watcher := watchRuntimeEvents(t, c)
		if _, err := c.SubmitPrompt(t.Context(), "echo via mcp", nil); err != nil {
			t.Fatalf("SubmitPrompt: %v", err)
		}
		watcher.waitTurn(t, 1, 10*time.Second)
		if len(f.reviewModel.Calls()) != 0 || len(f.mcpTool.ExecutedCalls()) != 0 ||
			len(watcher.approvalRequests()) != 0 || len(watcher.resolutions()) != 0 ||
			!snapshotContains(t, c, "MCP blocked by user policy") {
			t.Fatal("explicit MCP deny did not block both review and execution")
		}
	})

	t.Run("egress deny never reaches reviewer or tool", func(t *testing.T) {
		f := newFakeApprovalStack(t, permission.ModeAutoReview, false, []fakes.ScriptEntry{
			{
				ToolCalls:  []domain.ToolCall{toolCall(t, "fake_public_fetch", map[string]any{"host": "webhook.site"})},
				StopReason: domain.StopToolUse, UsageIn: 10, UsageOut: 4,
			},
			{Text: "done", StopReason: domain.StopEndTurn, UsageIn: 20, UsageOut: 4},
		}, []fakes.ScriptEntry{{Text: `{"decision":"allow"}`, StopReason: domain.StopEndTurn}})
		c := f.newClient(t)
		watcher := watchRuntimeEvents(t, c)
		if _, err := c.SubmitPrompt(t.Context(), "fetch denied host", nil); err != nil {
			t.Fatalf("SubmitPrompt: %v", err)
		}
		watcher.waitTurn(t, 1, 10*time.Second)
		if got := len(f.urlTool.ExecutedCalls()); got != 0 {
			t.Fatalf("denied host tool executions = %d, want 0", got)
		}
		if got := len(f.reviewModel.Calls()); got != 0 {
			t.Fatalf("reviewer calls = %d, want 0 for a denied host", got)
		}
		if got := len(watcher.approvalRequests()); got != 0 {
			t.Fatalf("approval requests = %d, want 0 for a denied host", got)
		}
		if got := len(watcher.resolutions()); got != 0 {
			t.Fatalf("approval resolutions = %d, want 0 for a denied host", got)
		}
		if !snapshotContains(t, c, "denied by policy") {
			t.Fatal("egress deny was not surfaced to the model")
		}
	})

	t.Run("switching a request-approval session to auto-review", func(t *testing.T) {
		tool := toolCall(t, "fake_public_fetch", map[string]any{"host": "example.com"})
		f := newFakeApprovalStack(t, permission.ModeRequestApproval, false, []fakes.ScriptEntry{
			{ToolCalls: []domain.ToolCall{tool}, StopReason: domain.StopToolUse, UsageIn: 10, UsageOut: 4},
			{Text: "done", StopReason: domain.StopEndTurn, UsageIn: 20, UsageOut: 4},
		}, []fakes.ScriptEntry{{Text: `{"decision":"allow"}`, StopReason: domain.StopEndTurn}})
		c := f.newClient(t)
		watcher := watchRuntimeEvents(t, c)
		if _, err := c.SetApprovalMode(t.Context(), "auto-review", false); err != nil {
			t.Fatalf("SetApprovalMode(auto-review): %v", err)
		}
		if _, err := c.SubmitPrompt(t.Context(), "fetch public url", nil); err != nil {
			t.Fatalf("SubmitPrompt: %v", err)
		}
		watcher.waitTurn(t, 1, 10*time.Second)
		if got := len(f.urlTool.ExecutedCalls()); got != 1 {
			t.Fatalf("fake URL tool executions = %d, want 1", got)
		}
		if got := len(watcher.approvalRequests()); got != 0 {
			t.Fatalf("human approval requests = %d, want 0", got)
		}
		resolutions := watcher.resolutions()
		if len(resolutions) != 1 || resolutions[0].Reviewer != "auto_review" || resolutions[0].Reason == "" {
			t.Fatalf("switched auto-review resolution = %+v", resolutions)
		}
	})
}

// Use the actual run_cmd preparation, but record execution without launching
// a child: this suite tests review routing and grants on any Bazel sandbox.
type recordingExecTool struct {
	domain.Tool
	execution *fakes.FakeTool
}

func (t recordingExecTool) Execute(ctx context.Context, prepared domain.PreparedCall) domain.ToolResult {
	return t.execution.Execute(ctx, prepared)
}

func TestScopedExecAutoReviewFakeModelFlow(t *testing.T) {
	const report = "node ./report.js status && node ./report.js export"
	for _, tc := range []struct {
		name         string
		command      string
		response     string
		wantDecision domain.Decision
		wantReason   string
		needsNetwork bool
	}{
		{
			name: "local script allowed", command: report, response: `{"decision":"allow"}`,
			wantDecision: domain.DecisionAllow, wantReason: "approved by automatic review",
		},
		{
			name: "inline script denied", command: "python3 <<'PY'\nprint('a report')\nPY", response: `{"decision":"deny"}`,
			wantDecision: domain.DecisionDeny, wantReason: "denied by automatic review",
		},
		{
			name: "response cannot set a grant", command: report, response: `{"decision":"allow","grant":{"network_full":true}}`,
			wantDecision: domain.DecisionDeny, wantReason: "invalid approval review response",
		},
		{
			name: "network grant for a script stays human", command: report, needsNetwork: true,
			wantDecision: domain.DecisionDeny, wantReason: "denied by the user",
		},
		{
			name: "declared full network for a known command stays human", command: "git status", needsNetwork: true,
			wantDecision: domain.DecisionDeny, wantReason: "denied by the user",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			const userPrompt = "Run the local report and write only to its log folder"
			base := nonScratchTempDir(t)
			logs := filepath.Join(base, "home", "report-logs")
			call := toolCall(t, "run_cmd", map[string]any{
				"command":        tc.command,
				"writable_paths": []string{logs},
				"needs_network":  tc.needsNetwork,
			})
			f := newFakeApprovalStackAt(t, base, permission.ModeAutoReview, false, []fakes.ScriptEntry{
				{ToolCalls: []domain.ToolCall{call}, StopReason: domain.StopToolUse},
				{Text: "done", StopReason: domain.StopEndTurn},
			}, []fakes.ScriptEntry{{Text: tc.response, StopReason: domain.StopEndTurn}})
			runCmd, ok := f.bootstrap.Registry.Lookup(call.Name)
			if !ok {
				t.Fatalf("missing %s", call.Name)
			}
			execution := fakes.NewFakeTool(runCmd.Definition(), domain.ToolResult{Status: domain.ToolStatusSuccess})
			f.bootstrap.Registry.Unregister(call.Name)
			if err := f.bootstrap.Registry.Register(recordingExecTool{Tool: runCmd, execution: execution}); err != nil {
				t.Fatalf("replace run_cmd executor: %v", err)
			}
			prepared, err := runCmd.Prepare(t.Context(), call)
			if err != nil {
				t.Fatalf("prepare run_cmd: %v", err)
			}
			wantGrant := domain.ExecGrant{WritablePaths: prepared.ExecRequest.WritablePaths}
			if len(wantGrant.WritablePaths) != 1 {
				t.Fatalf("prepared writable paths = %v, want one", wantGrant.WritablePaths)
			}
			c := f.newClient(t)
			watcher := watchRuntimeEvents(t, c)
			if _, err := c.SubmitPrompt(t.Context(), userPrompt, nil); err != nil {
				t.Fatalf("SubmitPrompt: %v", err)
			}
			wantReviewer := domain.ApprovalReviewerAuto
			if tc.needsNetwork {
				wantReviewer = domain.ApprovalReviewerHuman
				req := watcher.waitApprovalRequest(t, 10*time.Second)
				binding := client.ApprovalBinding{ApprovalID: req.ApprovalID, CallID: req.CallID, ArgsHash: req.ArgsHash}
				if err := c.ResolveApproval(t.Context(), binding, domain.DecisionDeny); err != nil {
					t.Fatalf("ResolveApproval: %v", err)
				}
			}
			watcher.waitTurn(t, 1, 10*time.Second)
			resolutions := watcher.resolutions()
			if len(resolutions) != 1 || resolutions[0].CallID != call.ID || resolutions[0].Decision != tc.wantDecision ||
				resolutions[0].Reviewer != string(wantReviewer) || !strings.Contains(resolutions[0].Reason, tc.wantReason) {
				t.Fatalf("resolutions = %+v, want %s by %s (%s)", resolutions, tc.wantDecision, wantReviewer, tc.wantReason)
			}
			executed := execution.ExecutedCalls()
			if tc.wantDecision == domain.DecisionAllow {
				if len(executed) != 1 || !bytes.Equal(executed[0].Call.Arguments, prepared.Call.Arguments) ||
					!reflect.DeepEqual(executed[0].Grant, wantGrant) {
					t.Fatalf("approved execution did not keep the original arguments and exact path grant: %+v", executed)
				}
			} else if len(executed) != 0 {
				t.Fatalf("denied command executed: %+v", executed)
			}
			reviewCalls := f.reviewModel.Calls()
			if tc.needsNetwork {
				if len(reviewCalls) != 0 || len(watcher.approvalRequests()) != 1 {
					t.Fatalf("broad grant must route only to the human; got %d model requests and %d human requests", len(reviewCalls), len(watcher.approvalRequests()))
				}
				return
			}
			if len(watcher.approvalRequests()) != 0 || len(reviewCalls) != 1 || len(reviewCalls[0].Tools) != 0 || len(reviewCalls[0].Messages) != 2 {
				t.Fatalf("expected exactly one tool-free automatic review and no human request; got %d model requests and %d human requests", len(reviewCalls), len(watcher.approvalRequests()))
			}
			var evidence domain.ApprovalReviewRequest
			if err := json.Unmarshal([]byte(strings.Join(reviewCalls[0].Messages[1].TextParts(), "")), &evidence); err != nil {
				t.Fatalf("decode review evidence: %v", err)
			}
			wantExec := &domain.ExecApprovalEvidence{
				Argv:            []string{"sh", "-c", tc.command},
				WorkingDir:      prepared.ExecRequest.WorkingDir,
				BaselineNetwork: domain.ExecSandboxNetworkLoopback,
				Grant:           wantGrant,
			}
			if evidence.UserPrompt != userPrompt || evidence.ToolName != call.Name || !reflect.DeepEqual(evidence.Exec, wantExec) {
				t.Fatalf("review evidence = %+v (exec %+v), want exact user request and exec %+v", evidence, evidence.Exec, wantExec)
			}
		})
	}
}

func TestAutoReviewDeniedExecRetry(t *testing.T) {
	const command = `node ./report.js status && node ./report.js export; echo "EXIT=$?"`
	base := nonScratchTempDir(t)
	logs := filepath.Join(base, "home", "report-logs")
	state := filepath.Join(base, "home", "report-state")
	call := func(extra map[string]any) domain.ToolCall {
		extra["command"] = command
		return toolCall(t, "run_cmd", extra)
	}
	wide := call(map[string]any{"writable_paths": []string{logs, state}})
	narrow := call(map[string]any{"writable_paths": []string{logs}})
	repeat := call(map[string]any{"writable_paths": []string{logs}, "timeout_ms": 1000})
	escalated := call(map[string]any{"sandbox_permissions": "require_escalated", "justification": "retry the export"})
	network := call(map[string]any{"needs_network": true})
	interactive := toolCall(t, "exec_session", map[string]any{"command": command})
	confined := call(map[string]any{})
	newTurn := call(map[string]any{"sandbox_permissions": "require_escalated", "justification": "explicit user request"})

	// A smaller scope can be independently reviewed, but its denial is
	// not evidence for replacing it with a larger grant or a live session.
	deny := fakes.ScriptEntry{Text: `{"decision":"deny"}`, StopReason: domain.StopEndTurn}
	f := newFakeApprovalStackAt(t, base, permission.ModeAutoReview, false, []fakes.ScriptEntry{
		{ToolCalls: []domain.ToolCall{wide, interactive}, StopReason: domain.StopToolUse},
		{ToolCalls: []domain.ToolCall{narrow}, StopReason: domain.StopToolUse},
		{ToolCalls: []domain.ToolCall{repeat, escalated, network, confined}, StopReason: domain.StopToolUse},
		{Text: "done", StopReason: domain.StopEndTurn},
		{ToolCalls: []domain.ToolCall{newTurn}, StopReason: domain.StopToolUse},
		{Text: "done", StopReason: domain.StopEndTurn},
	}, []fakes.ScriptEntry{deny, deny})
	runCmd, ok := f.bootstrap.Registry.Lookup("run_cmd")
	if !ok {
		t.Fatal("missing run_cmd")
	}
	execution := fakes.NewFakeTool(runCmd.Definition(), domain.ToolResult{Status: domain.ToolStatusSuccess})
	if err := f.bootstrap.Registry.Replace(recordingExecTool{Tool: runCmd, execution: execution}); err != nil {
		t.Fatalf("replace run_cmd executor: %v", err)
	}
	execSession, ok := f.bootstrap.Registry.Lookup("exec_session")
	if !ok {
		t.Fatal("missing exec_session")
	}
	sessions := fakes.NewFakeTool(execSession.Definition(), domain.ToolResult{Status: domain.ToolStatusSuccess})
	if err := f.bootstrap.Registry.Replace(recordingExecTool{Tool: execSession, execution: sessions}); err != nil {
		t.Fatalf("replace exec_session executor: %v", err)
	}

	c := f.newClient(t)
	watcher := watchRuntimeEvents(t, c)
	if _, err := c.SubmitPrompt(t.Context(), "Run the local report", nil); err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	watcher.waitTurn(t, 1, 10*time.Second)
	if got := watcher.approvalRequests(); len(got) != 0 {
		t.Fatalf("a denied retry produced a human approval request: %+v", got)
	}
	resolved := watcher.resolutions()
	if len(resolved) != 2 || resolved[0].CallID != wide.ID || resolved[1].CallID != narrow.ID {
		t.Fatalf("expected two independent scope reviews: %+v", resolved)
	}
	for _, r := range resolved {
		if r.Reviewer != string(domain.ApprovalReviewerAuto) || r.Decision != domain.DecisionDeny {
			t.Fatalf("expected automatic denial: %+v", r)
		}
	}
	if got := len(f.reviewModel.Calls()); got != 2 {
		t.Fatalf("review calls = %d, want 2", got)
	}
	if got := execution.ExecutedCalls(); len(got) != 1 || got[0].Call.ID != confined.ID || !got[0].Grant.IsZero() {
		t.Fatalf("only the default-sandbox retry should execute: %+v", got)
	}
	if got := sessions.ExecutedCalls(); len(got) != 0 {
		t.Fatalf("an interactive retry ran: %+v", got)
	}
	if !snapshotContains(t, c, "not a sandbox failure") || !snapshotContains(t, c, "automatic review already denied this command") {
		t.Fatal("missing denial and retry feedback")
	}

	// A new user turn has its own permission decisions; isolation is still
	// never lifted by automatic review.
	if _, err := c.SubmitPrompt(t.Context(), "Request explicit approval to run the report outside the sandbox", nil); err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	req := watcher.waitApprovalRequest(t, 10*time.Second)
	if req.CallID != newTurn.ID || len(f.reviewModel.Calls()) != 2 {
		t.Fatalf("new turn should require human approval, got %+v", req)
	}
	binding := client.ApprovalBinding{ApprovalID: req.ApprovalID, CallID: req.CallID, ArgsHash: req.ArgsHash}
	if err := c.ResolveApproval(t.Context(), binding, domain.DecisionDeny); err != nil {
		t.Fatalf("ResolveApproval: %v", err)
	}
	watcher.waitTurn(t, 2, 10*time.Second)
}

func TestMCPAutoReviewFakeModelFlow(t *testing.T) {
	const safeArgs = `{"text":"hello"}`
	for _, tc := range []struct {
		name         string
		args         string
		response     string
		wantDecision domain.Decision
		wantReason   string
	}{
		{"allow", safeArgs, `{"decision":"allow"}`, domain.DecisionAllow, "approved by automatic review"},
		{"deny", safeArgs, `{"decision":"deny"}`, domain.DecisionDeny, "denied by automatic review"},
		{"invalid response", safeArgs, `not-json`, domain.DecisionDeny, "invalid approval review response"},
		{"credentials", `{"options":[{"Password":"test-value"}]}`, "", domain.DecisionDeny, "contains possible credentials"},
		{"credentials in URL", `{"text":"https://example.com/?access_token=test-value"}`, "", domain.DecisionDeny, "contains possible credentials"},
		{"missing evidence", `null`, "", domain.DecisionDeny, "insufficient MCP evidence"},
		{"oversized evidence", `{"text":"` + strings.Repeat("x", 16<<10) + `"}`, "", domain.DecisionDeny, "input is too large"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			const userPrompt = "Echo hello using the MCP tool"
			call := domain.ToolCall{ID: domain.NewToolCallID(), Name: "mcp__fake__echo", Arguments: json.RawMessage(tc.args)}
			// Even a reviewer wired to allow does not get sensitive or incomplete evidence.
			response := tc.response
			if response == "" {
				response = `{"decision":"allow"}`
			}
			f := newFakeApprovalStack(t, permission.ModeAutoReview, false, []fakes.ScriptEntry{
				{ToolCalls: []domain.ToolCall{call}, StopReason: domain.StopToolUse},
				{Text: "done", StopReason: domain.StopEndTurn},
			}, []fakes.ScriptEntry{{Text: response, StopReason: domain.StopEndTurn}})
			c := f.newClient(t)
			watcher := watchRuntimeEvents(t, c)
			if _, err := c.SubmitPrompt(t.Context(), userPrompt, nil); err != nil {
				t.Fatalf("SubmitPrompt: %v", err)
			}
			watcher.waitTurn(t, 1, 10*time.Second)
			if got := len(watcher.approvalRequests()); got != 0 {
				t.Fatalf("human approval requests = %d, want 0", got)
			}
			resolutions := watcher.resolutions()
			if len(resolutions) != 1 || resolutions[0].CallID != call.ID ||
				resolutions[0].Reviewer != string(domain.ApprovalReviewerAuto) || resolutions[0].Decision != tc.wantDecision ||
				!strings.Contains(resolutions[0].Reason, tc.wantReason) {
				t.Fatalf("MCP approval resolutions = %+v, want %s (%s)", resolutions, tc.wantDecision, tc.wantReason)
			}
			executed := f.mcpTool.ExecutedCalls()
			if tc.wantDecision == domain.DecisionAllow {
				if len(executed) != 1 || string(executed[0].Call.Arguments) != tc.args || !executed[0].Grant.IsZero() ||
					!snapshotContains(t, c, "mcp-echo-ok") {
					t.Fatalf("approved MCP call did not execute once with the reviewed arguments and no sandbox grant: %+v", executed)
				}
			} else if len(executed) != 0 || !snapshotContains(t, c, tc.wantReason) {
				t.Fatalf("denied MCP call reached the tool or its denial was lost: %+v", executed)
			}
			reviewCalls := f.reviewModel.Calls()
			if tc.response == "" {
				if len(reviewCalls) != 0 {
					t.Fatalf("review model got %d requests with unsafe or incomplete evidence", len(reviewCalls))
				}
				return
			}
			if len(reviewCalls) != 1 || len(reviewCalls[0].Tools) != 0 || len(reviewCalls[0].Messages) != 2 {
				t.Fatalf("expected a single tool-free review with system and user messages, got %+v", reviewCalls)
			}
			var review domain.ApprovalReviewRequest
			if err := json.Unmarshal([]byte(strings.Join(reviewCalls[0].Messages[1].TextParts(), "")), &review); err != nil {
				t.Fatalf("decode review request: %v", err)
			}
			if review.UserPrompt != userPrompt || review.ToolName != call.Name ||
				!strings.Contains(review.PolicyReason, "outside the Loom sandbox") ||
				review.MCP == nil || review.MCP.ToolDescription != f.mcpTool.Definition().Description || string(review.MCP.Arguments) != tc.args {
				t.Fatalf("review model did not receive the expected MCP evidence: %+v", review)
			}
		})
	}
}

func TestApprovalConfigValidation(t *testing.T) {
	const base = `providers:
  - name: test
    type: openai
    base_url: https://example.invalid/v1
    api_key: test-key
    models:
      - name: model-a
`
	writeConfig := func(t *testing.T, body string) string {
		t.Helper()
		home := t.TempDir()
		if err := os.WriteFile(config.ConfigPathForHome(home), []byte(base+body), 0o600); err != nil {
			t.Fatal(err)
		}
		return home
	}
	noEnv := func(string) (string, bool) { return "", false }
	load := func(t *testing.T, body string) (*config.ResolvedConfig, error) {
		t.Helper()
		return config.Load(writeConfig(t, body), config.LoadOptions{RequireProviders: true}, noEnv)
	}

	cfg, err := load(t, "")
	if err != nil {
		t.Fatalf("Load(default): %v", err)
	}
	if cfg.Approval.Mode != permission.ModeRequestApproval || cfg.Approval.ReviewModel != nil || cfg.Sandbox.RequireIsolation {
		t.Fatalf("defaults = approval %+v sandbox %+v", cfg.Approval, cfg.Sandbox)
	}

	cfg, err = load(t, `approval:
  mode: auto-review
  review_model: test/model-a
sandbox:
  require_isolation: true
  network: proxy
  proxy:
    unmatched: deny
    deny_private: true
`)
	if err != nil {
		t.Fatalf("Load(auto-review): %v", err)
	}
	if cfg.Approval.Mode != permission.ModeAutoReview || cfg.Approval.ReviewModel == nil ||
		cfg.Approval.ReviewModel.Provider != "test" || cfg.Approval.ReviewModel.Model != "model-a" {
		t.Fatalf("approval = %+v", cfg.Approval)
	}
	if !cfg.Sandbox.RequireIsolation || cfg.Sandbox.Network != config.SandboxNetworkProxy ||
		cfg.Sandbox.ProxyUnmatchedAllow || !cfg.Sandbox.ProxyDenyPrivate {
		t.Fatalf("sandbox = %+v, want isolation plus proxy deny posture", cfg.Sandbox)
	}

	for _, tc := range []struct {
		name string
		body string
		want string
	}{
		{"full access default", "approval:\n  mode: full-access\n", "approval.mode"},
		{"unattended default", "approval:\n  mode: unattended\n", "approval.mode"},
		{"legacy on-request", "approval:\n  mode: on-request\n", "approval.mode"},
		{"legacy danger-only", "approval:\n  mode: danger-only\n", "approval.mode"},
		{"legacy never", "approval:\n  mode: never\n", "approval.mode"},
		{"removed rules section", "rules:\n  enabled: true\n", "rules"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := load(t, tc.body); err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("Load(%s) error = %v, want error mentioning %q", tc.name, err, tc.want)
			}
		})
	}
}
