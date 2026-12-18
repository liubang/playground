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
// Created: 2026/08/04

package client

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/app"
	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/model/sse"
	"github.com/liubang/playground/go/pl/loom/internal/runtimeevent"
)

// ErrUnsupported reports a Client method the wire protocol does not cover
// yet (checkpoint/rewind/subagent/skills/MCP endpoints land with the
// web SPA milestone, docs/SERVE_DESIGN.md §16.3 D2).
var ErrUnsupported = errors.New("operation is not supported by the http transport yet")

// errBindingMismatch is the wire's 409 binding_mismatch: the targeted
// approval/question was already resolved or superseded. Matched with
// errors.Is — never by sniffing message text, which the server is free
// to reword.
var errBindingMismatch = errors.New("binding mismatch")

// httpClient implements Client over the REST+SSE wire protocol
// (docs/SERVE_DESIGN.md §5). It is one of the two reference
// implementations; the contract test suite runs against both this and the
// inproc one.
type httpClient struct {
	base   string
	token  string
	client *http.Client

	mu        sync.Mutex
	sessionID domain.SessionID
	// lastState caches the most recent successfully fetched snapshot state,
	// so State() can stay honest on transient network failures (M19).
	lastState ControllerState

	// closeCtx is cancelled by Close, so in-flight and future State calls
	// unwind immediately instead of riding out their timeout.
	closeCtx    context.Context
	closeCancel context.CancelFunc

	done     chan struct{}
	doneOnce sync.Once
}

// NewHTTP returns a Client talking to a loom serve endpoint
// (e.g. "http://127.0.0.1:7680") with the given bearer token.
func NewHTTP(baseURL, token string) Client {
	closeCtx, closeCancel := context.WithCancel(context.Background())
	return &httpClient{
		base:  strings.TrimRight(baseURL, "/"),
		token: token,
		client: &http.Client{
			// No Client.Timeout: it would clip long-lived SSE streams
			// (SubscribeEvents). Ordinary requests are bounded by caller
			// contexts; these transport timeouts guard against a wedged
			// peer (dial/TLS/response-header stalls).
			Transport: &http.Transport{
				Proxy: http.ProxyFromEnvironment,
				DialContext: (&net.Dialer{
					Timeout:   10 * time.Second,
					KeepAlive: 30 * time.Second,
				}).DialContext,
				// Custom DialContext disables the automatic HTTP/2
				// upgrade; restore it so remote https endpoints keep
				// the default transport's behavior.
				ForceAttemptHTTP2:     true,
				TLSHandshakeTimeout:   10 * time.Second,
				ResponseHeaderTimeout: 30 * time.Second,
				IdleConnTimeout:       90 * time.Second,
			},
		},
		lastState:   ControllerStateBooting,
		closeCtx:    closeCtx,
		closeCancel: closeCancel,
		done:        make(chan struct{}),
	}
}

// Close releases the client: Done() closes and in-flight streams unwind.
func (c *httpClient) Close() {
	c.doneOnce.Do(func() {
		c.closeCancel()
		close(c.done)
	})
}

// --- wire helpers ---

type wireError struct {
	Error struct {
		Code    string `json:"code"`
		Message string `json:"message"`
	} `json:"error"`
}

func (c *httpClient) newRequest(ctx context.Context, method, path string, body any) (*http.Request, error) {
	var reader io.Reader
	if body != nil {
		data, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		reader = bytes.NewReader(data)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.base+path, reader)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	return req, nil
}

// do executes a JSON request and decodes the response, mapping the unified
// wire error model back into application-layer errors.
func (c *httpClient) do(ctx context.Context, method, path string, body, out any) error {
	req, err := c.newRequest(ctx, method, path, body)
	if err != nil {
		return err
	}
	resp, err := c.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 400 {
		return decodeWireError(resp)
	}
	if out != nil {
		if err := json.NewDecoder(resp.Body).Decode(out); err != nil {
			return fmt.Errorf("decode %s %s response: %w", method, path, err)
		}
	}
	return nil
}

// decodeWireError reads the unified wire error envelope off an error
// response and maps it back to application-layer errors (R15, shared by
// do and SubscribeEvents). A body that is not the envelope (a proxy
// error page, a truncated stream) degrades to a plain status error.
func decodeWireError(resp *http.Response) error {
	var we wireError
	if err := json.NewDecoder(resp.Body).Decode(&we); err != nil || we.Error.Code == "" {
		return fmt.Errorf("%s %s: status %d", resp.Request.Method, resp.Request.URL.Path, resp.StatusCode)
	}
	return mapWireError(we.Error.Code, we.Error.Message)
}

// mapWireError converts wire error codes back to application-layer typed
// errors where they exist.
func mapWireError(code, message string) error {
	switch code {
	case "not_found":
		return app.ErrSessionNotFound
	case "workspace_not_found":
		return app.ErrWorkspaceNotFound
	case "workspace_unavailable":
		return app.ErrWorkspaceUnavailable
	case "workspace_in_use":
		return app.ErrWorkspaceInUse
	case "draining":
		return app.ErrDraining
	case "cursor_invalid":
		return app.ErrCursorInvalid
	case "rate_limited":
		return app.ErrTooManyTurns
	case "binding_mismatch":
		return errBindingMismatch
	case "turn_changed":
		return app.ErrStopTurnChanged
	case "prompt_not_pending":
		return app.ErrPromptNotPending
	}
	return fmt.Errorf("%s: %s", code, message)
}

// --- session lifecycle ---

func (c *httpClient) NewSession(ctx context.Context) error {
	return c.NewSessionIn(ctx, domain.WorkspaceID{})
}

func (c *httpClient) NewSessionIn(ctx context.Context, workspaceID domain.WorkspaceID) error {
	var out struct {
		SessionID domain.SessionID `json:"session_id"`
	}
	body := map[string]any{}
	if !workspaceID.IsZero() {
		body["workspace_id"] = workspaceID.String()
	}
	if err := c.do(ctx, http.MethodPost, "/v1/sessions", body, &out); err != nil {
		return err
	}
	c.mu.Lock()
	c.sessionID = out.SessionID
	c.mu.Unlock()
	return nil
}

func (c *httpClient) ResumeSession(ctx context.Context, id domain.SessionID) error {
	var out struct {
		SessionID domain.SessionID `json:"session_id"`
	}
	if err := c.do(ctx, http.MethodPost, "/v1/sessions", map[string]string{"resume": id.String()}, &out); err != nil {
		return err
	}
	// Resuming is an explicit intent to continue the conversation, so an
	// archived (read-only) session is restored to active. Read-only
	// viewing goes through the snapshot/transcript APIs, never Resume.
	if err := c.do(ctx, http.MethodPost, "/v1/sessions/"+out.SessionID.String()+"/archive", map[string]bool{"archived": false}, nil); err != nil {
		return fmt.Errorf("unarchive session: %w", err)
	}
	c.mu.Lock()
	c.sessionID = out.SessionID
	c.mu.Unlock()
	return nil
}

func (c *httpClient) SessionID() domain.SessionID {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.sessionID
}

func (c *httpClient) sessionPath() (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.sessionID.IsZero() {
		return "", app.ErrSessionNotFound
	}
	return "/v1/sessions/" + c.sessionID.String(), nil
}

// State returns the bound session's runtime state (M19). The http client
// has no local controller, so this getter performs a synchronous snapshot
// fetch with a 5s timeout — callers on hot UI paths should prefer the
// state carried by events/snapshots. Error mapping is deliberately honest:
// a dead or unreachable session must never masquerade as "booting".
func (c *httpClient) State() ControllerState {
	path, err := c.sessionPath()
	if err != nil {
		// No session bound yet: the frontend state machine starts at
		// booting (same convention as the inproc client).
		return ControllerStateBooting
	}
	// An explicitly closed client must not ride out the timeout: the
	// session is unreachable by definition.
	select {
	case <-c.done:
		return ControllerStateClosed
	default:
	}
	ctx, cancel := context.WithTimeout(c.closeCtx, 5*time.Second)
	defer cancel()
	var snap Snapshot
	if err := c.do(ctx, http.MethodGet, path+"/snapshot", nil, &snap); err != nil {
		if errors.Is(err, app.ErrSessionNotFound) {
			// The server no longer knows the session — it is gone for
			// good, so the honest terminal state is Closed.
			c.setLastState(ControllerStateClosed)
		}
		// Network errors and 5xx are transient: keep the last known
		// state (Booting only if no snapshot ever succeeded) instead of
		// reporting a dead session as "booting".
		return c.getLastState()
	}
	c.setLastState(snap.State)
	return snap.State
}

func (c *httpClient) setLastState(s ControllerState) {
	c.mu.Lock()
	c.lastState = s
	c.mu.Unlock()
}

func (c *httpClient) getLastState() ControllerState {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.lastState
}

// Done closes when the client is closed explicitly, or when the server
// signals server.draining on the event stream (the process is going
// away, so the bound session's runtime is effectively over). Difference
// from the inproc client (M19): inproc Done tracks the controller's own
// lifecycle, so a session that ends server-side WITHOUT a draining frame
// (idle reclaim, fatal controller error) does not close this channel —
// detect it via State() mapping to Closed or the event stream closing.
func (c *httpClient) Done() <-chan struct{} { return c.done }

// --- turn control ---

func (c *httpClient) SubmitPrompt(ctx context.Context, prompt string, images []domain.ImageContent) (SubmitResult, error) {
	return c.submitPrompt(ctx, prompt, images, false)
}

func (c *httpClient) SubmitFollowup(ctx context.Context, prompt string) (SubmitResult, error) {
	return c.submitPrompt(ctx, prompt, nil, true)
}

func (c *httpClient) submitPrompt(ctx context.Context, prompt string, images []domain.ImageContent, followup bool) (SubmitResult, error) {
	path, err := c.sessionPath()
	if err != nil {
		return SubmitResult{}, err
	}
	var out struct {
		Turn          int              `json:"turn"`
		Steered       bool             `json:"steered"`
		Followup      bool             `json:"followup"`
		QueueLen      int              `json:"queue_len"`
		QueueID       domain.MessageID `json:"queue_id"`
		QueueRevision uint64           `json:"queue_revision"`
	}
	body := map[string]any{"prompt": prompt, "images": images}
	if followup {
		body["followup"] = true
	}
	if err := c.do(ctx, http.MethodPost, path+"/prompts", body, &out); err != nil {
		return SubmitResult{}, err
	}
	return SubmitResult{
		Turn:          out.Turn,
		Steered:       out.Steered,
		Followup:      out.Followup,
		QueueLen:      out.QueueLen,
		QueueID:       out.QueueID,
		QueueRevision: out.QueueRevision,
	}, nil
}

func (c *httpClient) CancelTurn(ctx context.Context) error {
	path, err := c.sessionPath()
	if err != nil {
		return err
	}
	return c.do(ctx, http.MethodPost, path+"/cancel", struct{}{}, nil)
}

func (c *httpClient) StopTurn(ctx context.Context, expectedTurn domain.TurnID, clearQueue bool) (StopResult, error) {
	path, err := c.sessionPath()
	if err != nil {
		return StopResult{}, err
	}
	if !domain.HasPrefix(expectedTurn, "turn_") {
		return StopResult{}, domain.NewError(domain.ErrInvalidInput, "invalid turn ID")
	}
	body := struct {
		TurnID     string `json:"turn_id"`
		ClearQueue bool   `json:"clear_queue,omitzero"`
	}{TurnID: expectedTurn.String(), ClearQueue: clearQueue}
	var out StopResult
	if err := c.do(ctx, http.MethodPost, path+"/stop", body, &out); err != nil {
		return StopResult{}, err
	}
	return out, nil
}

func (c *httpClient) WithdrawQueuedPrompt(ctx context.Context, promptID domain.MessageID) error {
	path, err := c.sessionPath()
	if err != nil {
		return err
	}
	if !domain.HasPrefix(promptID, "msg_") {
		return domain.NewError(domain.ErrInvalidInput, "invalid queued prompt ID")
	}
	return c.do(ctx, http.MethodDelete, path+"/prompts/"+url.PathEscape(promptID.String()), nil, nil)
}

// --- approvals & questions ---

func (c *httpClient) ResolveApproval(ctx context.Context, binding ApprovalBinding, decision domain.Decision) error {
	path, err := c.sessionPath()
	if err != nil {
		return err
	}
	body := map[string]any{
		"call_id":   binding.CallID.String(),
		"args_hash": binding.ArgsHash,
		"decision":  string(decision),
	}
	var out struct {
		Resolved bool `json:"resolved"`
	}
	if err := c.do(ctx, http.MethodPost, path+"/approvals/"+binding.ApprovalID.String(), body, &out); err != nil {
		return err
	}
	if !out.Resolved {
		return fmt.Errorf("approval %s was not resolved", binding.ApprovalID)
	}
	return nil
}

func (c *httpClient) AnswerQuestion(ctx context.Context, id domain.EventID, answer domain.QuestionAnswer) (AnswerQuestionResult, error) {
	path, err := c.sessionPath()
	if err != nil {
		return AnswerQuestionResult{}, err
	}
	if err := c.do(ctx, http.MethodPost, path+"/questions/"+id.String(), answer, nil); err != nil {
		// The wire reports an unknown/already-resolved question as a 409
		// binding_mismatch — the one-shot semantic maps to Resolved=false.
		if errors.Is(err, errBindingMismatch) {
			return AnswerQuestionResult{Resolved: false}, nil
		}
		return AnswerQuestionResult{}, err
	}
	return AnswerQuestionResult{Resolved: true}, nil
}

// --- state & events ---

func (c *httpClient) RequestSnapshot(ctx context.Context) (Snapshot, error) {
	path, err := c.sessionPath()
	if err != nil {
		return Snapshot{}, err
	}
	var snap Snapshot
	if err := c.do(ctx, http.MethodGet, path+"/snapshot", nil, &snap); err != nil {
		return Snapshot{}, err
	}
	return snap, nil
}

func (c *httpClient) SubscribeEvents(ctx context.Context, afterSeq uint64) (<-chan runtimeevent.RuntimeEvent, error) {
	path, err := c.sessionPath()
	if err != nil {
		return nil, err
	}
	req, err := c.newRequest(ctx, http.MethodGet, fmt.Sprintf("%s/events?after=%d", path, afterSeq), nil)
	if err != nil {
		return nil, err
	}
	resp, err := c.client.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode >= 400 {
		defer resp.Body.Close()
		return nil, decodeWireError(resp)
	}
	out := make(chan runtimeevent.RuntimeEvent, 64)
	go c.pumpSSE(ctx, resp.Body, out)
	return out, nil
}

// pumpSSE parses an SSE body into runtime events (M18). It reuses the
// shared sse.Parser (internal/model/sse), so both `data: x` and the
// spec-legal tight prefix `data:x` parse, comment/heartbeat lines are
// skipped, and a final frame flushed by EOF is not lost. The frame `id:`
// field is intentionally not tracked: it duplicates the Sequence carried
// inside every runtime event's data payload (and Snapshot.EventSeq for
// the watermark handoff), which is what re-subscription cursors use.
//
// Termination is explicit, never reliant on the peer closing the
// connection: a server.resync frame closes the stream (callers resync
// via snapshot and re-subscribe, the same contract as the inproc
// fallback); a server.draining frame additionally closes the client's
// Done channel — the process is going away, so callers must NOT
// reconnect (the same distinction the web SPA makes via its drained
// flag, internal/server/web/static/js/sse.js). Read/parse failures
// surface via slog and close the stream: a silently truncated stream
// would look like a clean end and mask gaps. Writes select on ctx so a
// stalled consumer cannot wedge the goroutine past cancellation.
func (c *httpClient) pumpSSE(ctx context.Context, body io.ReadCloser, out chan<- runtimeevent.RuntimeEvent) {
	defer body.Close()
	defer close(out)
	parser := sse.NewParser(body)
	for {
		frame, err := parser.Next()
		if err != nil {
			// io.EOF is the clean end; anything else is a truncated or
			// failed stream. Context cancellation unwinds the body read
			// through the http transport and is not an error worth
			// logging.
			if !errors.Is(err, io.EOF) && ctx.Err() == nil {
				slog.Warn("loom client: SSE event stream ended abnormally", "error", err)
			}
			return
		}
		switch frame.Name {
		case "server.resync":
			// Replay gap or invalid cursor: the caller must rebuild
			// from a snapshot before re-subscribing.
			return
		case "server.draining":
			// The server process is shutting down: close Done so
			// callers stop reconnecting instead of hammering a dying
			// server.
			c.Close()
			return
		}
		var evt runtimeevent.RuntimeEvent
		if err := json.Unmarshal([]byte(frame.Data), &evt); err != nil {
			continue
		}
		select {
		case out <- evt:
		case <-ctx.Done():
			return
		}
	}
}

// --- session configuration ---

func (c *httpClient) ApprovalMode(ctx context.Context) (ApprovalSettings, error) {
	path, err := c.sessionPath()
	if err != nil {
		return ApprovalSettings{}, err
	}
	var out ApprovalSettings
	if err := c.do(ctx, http.MethodGet, path+"/approval-mode", nil, &out); err != nil {
		return ApprovalSettings{}, err
	}
	return out, nil
}

func (c *httpClient) SetApprovalMode(ctx context.Context, mode string, confirmFullAccess bool) (ApprovalSettings, error) {
	path, err := c.sessionPath()
	if err != nil {
		return ApprovalSettings{}, err
	}
	body := map[string]any{"mode": mode}
	if confirmFullAccess {
		body["confirm_full_access"] = true
	}
	var out ApprovalSettings
	if err := c.do(ctx, http.MethodPost, path+"/approval-mode", body, &out); err != nil {
		return ApprovalSettings{}, err
	}
	return out, nil
}

func (c *httpClient) SetModel(ctx context.Context, ref string) (SetModelResult, error) {
	path, err := c.sessionPath()
	if err != nil {
		return SetModelResult{}, err
	}
	provider, model, _ := strings.Cut(ref, "/")
	var out SetModelResult
	if err := c.do(ctx, http.MethodPost, path+"/model", map[string]string{"provider": provider, "model": model}, &out); err != nil {
		return SetModelResult{}, err
	}
	return out, nil
}

func (c *httpClient) SetReasoning(ctx context.Context, arg string) (SetReasoningResult, error) {
	path, err := c.sessionPath()
	if err != nil {
		return SetReasoningResult{}, err
	}
	var out SetReasoningResult
	if err := c.do(ctx, http.MethodPost, path+"/reasoning", map[string]string{"effort": arg}, &out); err != nil {
		return SetReasoningResult{}, err
	}
	return out, nil
}

func (c *httpClient) RequestCompaction(ctx context.Context) (RequestCompactionResult, error) {
	path, err := c.sessionPath()
	if err != nil {
		return RequestCompactionResult{}, err
	}
	var out RequestCompactionResult
	if err := c.do(ctx, http.MethodPost, path+"/compact", struct{}{}, &out); err != nil {
		return RequestCompactionResult{}, err
	}
	return out, nil
}

// --- history ---

func (c *httpClient) ListSessions(ctx context.Context, limit int) ([]SessionSummary, error) {
	// The bare /v1/sessions endpoint defaults to the process's default
	// workspace — matching the inproc client (single-workspace frontend view).
	var out struct {
		Sessions []SessionSummary `json:"sessions"`
	}
	if err := c.do(ctx, http.MethodGet, fmt.Sprintf("/v1/sessions?limit=%d", limit), nil, &out); err != nil {
		return nil, err
	}
	return out.Sessions, nil
}

func (c *httpClient) ListSessionsIn(ctx context.Context, limit int, workspaceID domain.WorkspaceID) ([]SessionSummary, error) {
	var out struct {
		Sessions []SessionSummary `json:"sessions"`
	}
	path := fmt.Sprintf("/v1/sessions?limit=%d", limit)
	if workspaceID.IsZero() {
		path += "&workspace_id=all" // 零值 = 全部 workspace（树形视图）
	} else {
		path += "&workspace_id=" + workspaceID.String()
	}
	if err := c.do(ctx, http.MethodGet, path, nil, &out); err != nil {
		return nil, err
	}
	return out.Sessions, nil
}

func (c *httpClient) ListWorkspaces(ctx context.Context) ([]domain.Workspace, error) {
	var out struct {
		Workspaces []domain.Workspace `json:"workspaces"`
	}
	if err := c.do(ctx, http.MethodGet, "/v1/workspaces", nil, &out); err != nil {
		return nil, err
	}
	return out.Workspaces, nil
}

func (c *httpClient) RegisterWorkspace(ctx context.Context, root, name string) (domain.Workspace, error) {
	var out struct {
		Workspace domain.Workspace `json:"workspace"`
	}
	if err := c.do(ctx, http.MethodPost, "/v1/workspaces", map[string]string{"root_path": root, "name": name}, &out); err != nil {
		return domain.Workspace{}, err
	}
	return out.Workspace, nil
}

func (c *httpClient) DeleteWorkspace(ctx context.Context, id domain.WorkspaceID) error {
	return c.do(ctx, http.MethodDelete, "/v1/workspaces/"+id.String(), nil, nil)
}

func (c *httpClient) ListCheckpoints(ctx context.Context, limit int) ([]CheckpointInfo, error) {
	return nil, ErrUnsupported
}

func (c *httpClient) Rewind(ctx context.Context, checkpointSequence int64) (RewindOutcome, error) {
	return RewindOutcome{}, ErrUnsupported
}

func (c *httpClient) SubagentView(ctx context.Context, sessionID domain.SessionID) (SubagentView, error) {
	return SubagentView{}, ErrUnsupported
}

// --- environment ---

func (c *httpClient) ListSkills(ctx context.Context) (SkillsListing, error) {
	return SkillsListing{}, ErrUnsupported
}

func (c *httpClient) ListMCPServers(ctx context.Context) ([]MCPServerInfo, error) {
	return nil, ErrUnsupported
}

func (c *httpClient) ToolchainEnvironment(ctx context.Context) (*ToolchainReport, error) {
	var out ToolchainReport
	if err := c.do(ctx, http.MethodGet, "/v1/meta/environment", nil, &out); err != nil {
		return nil, err
	}
	return &out, nil
}

// ReadArtifact fetches a committed artifact blob (raw bytes, not JSON).
// Unlike the JSON endpoints the size is a required query parameter: the
// server verifies the content hash against the full reference.
func (c *httpClient) ReadArtifact(ctx context.Context, ref domain.ArtifactRef) ([]byte, error) {
	req, err := c.newRequest(ctx, http.MethodGet,
		"/v1/artifacts/"+ref.ID.String()+"?size="+strconv.FormatInt(ref.Size, 10), nil)
	if err != nil {
		return nil, err
	}
	resp, err := c.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 400 {
		return nil, decodeWireError(resp)
	}
	// Guard against an oversized (or lying) body: no image the TUI renders
	// exceeds 12MiB (termimage.maxImageBytes), so read one byte past that
	// and treat overflow as an error instead of silently truncating.
	const maxBody = 12 << 20
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxBody+1))
	if err != nil {
		return nil, err
	}
	if len(data) > maxBody {
		return nil, fmt.Errorf("artifact %s exceeds %d bytes", ref.ID, maxBody)
	}
	return data, nil
}
