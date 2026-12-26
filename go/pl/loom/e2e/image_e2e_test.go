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
// Created: 2026/08/12

package e2e

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	jsonv2 "encoding/json/v2"
	"fmt"
	"image"
	"image/color"
	"image/draw"
	"image/png"
	"io"
	"log/slog"
	randv2 "math/rand/v2"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"gopkg.in/yaml.v3"

	"github.com/liubang/playground/go/pl/loom/e2e/harness"
	"github.com/liubang/playground/go/pl/loom/internal/app"
	"github.com/liubang/playground/go/pl/loom/internal/artifact"
	"github.com/liubang/playground/go/pl/loom/internal/client"
	"github.com/liubang/playground/go/pl/loom/internal/config"
	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/fakes"
	"github.com/liubang/playground/go/pl/loom/internal/permission"
	"github.com/liubang/playground/go/pl/loom/internal/runtimeevent"
	"github.com/liubang/playground/go/pl/loom/internal/server"
	"github.com/liubang/playground/go/pl/loom/internal/session"
)

// TestPresentImageShareE2E exercises the real display tool and HTTP transport
// without using a provider or the user's Loom home. LOOM_E2E_IMAGE_BROWSER=1
// keeps the verified fixture available briefly for manual browser checks.
func TestPresentImageShareE2E(t *testing.T) {
	ctx := t.Context()
	base := t.TempDir()
	t.Setenv(config.HomeEnv, filepath.Join(base, "loom"))

	// Compute expected IDs in a separate store: the real tool must write its
	// own blobs, not merely refer to ones already in the test server's store.
	fixtureStore, err := artifact.Open(filepath.Join(base, "fixtures"), domain.DefaultLimits().MaxArtifactBytes)
	if err != nil {
		t.Fatal(err)
	}
	previews := []struct {
		name string
		data []byte
	}{
		{"overview.png", solidPNG(t, 192, 112, color.RGBA{R: 0x19, G: 0xA9, B: 0x82, A: 0xFF})},
		{"trend.png", solidPNG(t, 320, 144, color.RGBA{R: 0x37, G: 0x67, B: 0xD8, A: 0xFF})},
	}
	toolCalls := make([]domain.ToolCall, 0, len(previews))
	wantRefs := make(map[domain.ToolCallID]domain.ArtifactRef, len(previews))
	for _, preview := range previews {
		ref, err := fixtureStore.PutBytes(ctx, preview.data)
		if err != nil {
			t.Fatalf("put fixture %s: %v", preview.name, err)
		}
		cfg, err := png.DecodeConfig(bytes.NewReader(preview.data))
		if err != nil {
			t.Fatalf("decode fixture %s: %v", preview.name, err)
		}
		ref.MediaType = "image/png"
		ref.ImageWidth, ref.ImageHeight = cfg.Width, cfg.Height
		call := toolCall(t, "present_image", map[string]any{"path": preview.name})
		toolCalls = append(toolCalls, call)
		wantRefs[call.ID] = ref
	}
	finalText := fmt.Sprintf("The trend is the final result.\n\n![Final trend chart](loom-image:%s)\n\nSource: image E2E fixture.",
		wantRefs[toolCalls[1].ID].ID)
	f := newFakeApprovalStackAt(t, base, permission.ModeRequestApproval, false, []fakes.ScriptEntry{
		{ToolCalls: toolCalls, StopReason: domain.StopToolUse, UsageIn: 10, UsageOut: 4},
		{Text: finalText, StopReason: domain.StopEndTurn, UsageIn: 20, UsageOut: 4},
	}, nil)

	// Use a vision-capable fake so accidentally dropping present_only would
	// materialize the pixels rather than having the text-only gate hide them.
	resolved := *f.resolved
	resolved.Providers = slices.Clone(resolved.Providers)
	provider := resolved.ProviderByName(resolved.Default.Provider)
	provider.Models = slices.Clone(provider.Models)
	for i := range provider.Models {
		provider.Models[i].Modalities = []string{"text", "image"}
	}
	f.bootstrap.SwapResolved(&resolved)

	workspace := filepath.Join(f.workspace, "previews")
	if err := os.Mkdir(workspace, 0o700); err != nil {
		t.Fatal(err)
	}
	for _, preview := range previews {
		if err := os.WriteFile(filepath.Join(workspace, preview.name), preview.data, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	baseURL, token := startImageShareServer(t, f.svc)
	c := client.NewHTTP(baseURL, token)
	// The stack's implicit workspace has no persisted row for the sidebar.
	ws, err := c.RegisterWorkspace(ctx, workspace, "Image preview E2E")
	if err != nil {
		t.Fatalf("RegisterWorkspace: %v", err)
	}
	if err := c.NewSessionIn(ctx, ws.ID); err != nil {
		t.Fatalf("NewSessionIn: %v", err)
	}
	sessionID := c.SessionID()
	watcher := watchRuntimeEvents(t, c)

	const prompt = "Present overview.png and trend.png, then show only the final trend chart."
	if _, err := c.SubmitPrompt(ctx, prompt, nil); err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	watcher.waitTurn(t, 1, 10*time.Second)

	snap, err := c.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	if snap.State != app.ControllerStateIdle || snap.TurnCount != 1 || snap.LastError != nil {
		t.Fatalf("snapshot did not settle successfully: state=%s turns=%d lastError=%+v", snap.State, snap.TurnCount, snap.LastError)
	}
	finalID, _ := assertPresentImageTranscript(t, "snapshot", snap.Messages, wantRefs, finalText)
	assertPresentImageClosure(t, "snapshot", snap.TurnClosures, snap.RunID, finalID)

	calls := f.mainModel.Calls()
	if len(calls) != 2 {
		t.Fatalf("model requests = %d, want initial and continuation", len(calls))
	}
	for id, result := range presentImageResults(t, "model continuation", calls[1].Messages, wantRefs) {
		link := "loom-image:" + wantRefs[id].ID.String()
		if !slices.ContainsFunc(result.Content, func(part domain.ContentPart) bool {
			return part.Kind == domain.PartText && strings.Contains(part.Text, link)
		}) {
			t.Errorf("model continuation: result %s did not carry %q in text: %+v", id, link, result.Content)
		}
	}
	modelJSON, err := json.Marshal(calls[1].Messages)
	if err != nil {
		t.Fatal(err)
	}
	for _, preview := range previews {
		if bytes.Contains(modelJSON, []byte(base64.StdEncoding.EncodeToString(preview.data))) {
			t.Errorf("model continuation: %s bytes leaked into the request", preview.name)
		}
	}

	watcher.mu.Lock()
	events := slices.Clone(watcher.events)
	watcher.mu.Unlock()
	assertPresentImageEvents(t, events, snap.RunID, finalID, wantRefs)

	// A fresh SQLite connection distinguishes the persisted checkpoint from
	// the live controller's projection.
	store, err := session.OpenSQLiteStoreReadOnly(ctx, resolved.Storage.SessionDBPath())
	if err != nil {
		t.Fatalf("open session database read-only: %v", err)
	}
	t.Cleanup(func() { _ = store.Close() })
	checkpoint, err := store.LoadLatestCheckpoint(ctx, sessionID)
	if err != nil {
		t.Fatalf("load checkpoint: %v", err)
	}
	if checkpoint.State.Lifecycle != domain.LifecycleTerminal || checkpoint.State.Outcome != domain.OutcomeSucceeded {
		t.Fatalf("checkpoint state = %+v, want terminal success", checkpoint.State)
	}
	if id, _ := assertPresentImageTranscript(t, "checkpoint", checkpoint.Messages, wantRefs, finalText); id != finalID {
		t.Fatalf("checkpoint final message ID = %s, want %s", id, finalID)
	}

	// Remove the workspace files to prove that a public view is backed by the
	// committed artifact bytes, not by the original paths or inline images.
	for _, preview := range previews {
		if err := os.Remove(filepath.Join(workspace, preview.name)); err != nil {
			t.Fatal(err)
		}
	}
	httpClient := &http.Client{Timeout: 10 * time.Second}
	t.Cleanup(httpClient.CloseIdleConnections)
	sharePath, publicURL, view := loadImageShare(t, httpClient, baseURL, token, sessionID)
	sharedFinalID, sharedRefs := assertPresentImageTranscript(t, "share view", view.Messages, wantRefs, finalText)
	if sharedFinalID != finalID {
		t.Fatalf("share final message ID = %s, want %s", sharedFinalID, finalID)
	}
	assertPresentImageClosure(t, "share view", view.TurnClosures, snap.RunID, finalID)
	for i, preview := range previews {
		ref := sharedRefs[toolCalls[i].ID]
		header, data := imagePreviewHTTP(t, httpClient, http.MethodGet, imagePreviewArtifactURL(publicURL, ref), "", http.StatusOK)
		if header.Get("Content-Type") != "image/png" || int64(len(data)) != ref.Size || !bytes.Equal(data, preview.data) {
			t.Errorf("shared %s = %s, %d bytes, fixture match=%t; want image/png, %d original bytes",
				preview.name, header.Get("Content-Type"), len(data), bytes.Equal(data, preview.data), ref.Size)
		}
	}

	// An actual blob in the same store is not public unless this session
	// referenced it; distinguish missing authorization from a missing blob.
	foreign := solidPNG(t, 16, 16, color.RGBA{R: 0xF2, G: 0x83, B: 0x28, A: 0xFF})
	artifacts, err := artifact.Open(filepath.Join(f.home, "artifacts"), resolved.Limits.MaxArtifactBytes)
	if err != nil {
		t.Fatal(err)
	}
	foreignRef, err := artifacts.PutBytes(ctx, foreign)
	if err != nil {
		t.Fatalf("put unreferenced fixture: %v", err)
	}
	if data, err := c.ReadArtifact(ctx, foreignRef); err != nil || !bytes.Equal(data, foreign) {
		t.Fatalf("owner endpoint did not return the unreferenced fixture: %d bytes, err=%v", len(data), err)
	}
	imagePreviewHTTP(t, httpClient, http.MethodGet, imagePreviewArtifactURL(publicURL, foreignRef), "", http.StatusNotFound)
	holdImageShareForBrowser(t, baseURL, sharePath, token, sessionID)
}

// TestLegacyPresentImageShareE2E feeds an old-style tool result through the
// real runtime and store. The read-only view must preserve the wire shape so
// clients can place the historical image without rewriting the answer.
func TestLegacyPresentImageShareE2E(t *testing.T) {
	ctx := t.Context()
	base := t.TempDir()
	t.Setenv(config.HomeEnv, filepath.Join(base, "loom"))
	call := toolCall(t, "present_image", map[string]any{"path": "weekly.png"})
	const finalText = "The weekly trend is stable.\n\n| Day | AQI |\n| --- | --- |\n| Friday | 100 |\n\nSource: historical fixture."
	f := newFakeApprovalStackAt(t, base, permission.ModeRequestApproval, false, []fakes.ScriptEntry{
		{ToolCalls: []domain.ToolCall{call}, StopReason: domain.StopToolUse},
		{Text: finalText, StopReason: domain.StopEndTurn},
	}, nil)

	png := solidPNG(t, 1200, 560, color.RGBA{R: 0x19, G: 0xA9, B: 0x82, A: 0xFF})
	artifacts, err := artifact.Open(filepath.Join(f.home, "artifacts"), f.resolved.Limits.MaxArtifactBytes)
	if err != nil {
		t.Fatalf("open historical artifact store: %v", err)
	}
	ref, err := artifacts.PutBytes(ctx, png)
	if err != nil {
		t.Fatalf("put historical chart: %v", err)
	}
	ref.MediaType = "image/png"
	tool, ok := f.bootstrap.Registry.Lookup(call.Name)
	if !ok {
		t.Fatal("present_image missing from default workspace")
	}
	legacy := fakes.NewFakeTool(tool.Definition(), domain.ToolResult{
		Status: domain.ToolStatusSuccess,
		Content: []domain.ContentPart{
			{Kind: domain.PartText, Text: "The image is displayed to the user."},
			{Kind: domain.PartArtifact, Artifact: &ref, PresentOnly: true},
		},
	})
	if err := f.bootstrap.Registry.Replace(legacy); err != nil {
		t.Fatalf("install historical tool response: %v", err)
	}

	baseURL, token := startImageShareServer(t, f.svc)
	c := client.NewHTTP(baseURL, token)
	if err := c.NewSession(ctx); err != nil {
		t.Fatalf("NewSession: %v", err)
	}
	watcher := watchRuntimeEvents(t, c)
	if _, err := c.SubmitPrompt(ctx, "Present the weekly AQI chart.", nil); err != nil {
		t.Fatalf("SubmitPrompt: %v", err)
	}
	watcher.waitTurn(t, 1, 10*time.Second)

	httpClient := &http.Client{Timeout: 10 * time.Second}
	t.Cleanup(httpClient.CloseIdleConnections)
	sharePath, publicURL, view := loadImageShare(t, httpClient, baseURL, token, c.SessionID())
	label := "legacy share view"
	results := presentImageResults(t, label, view.Messages, map[domain.ToolCallID]domain.ArtifactRef{call.ID: ref})
	result := results[call.ID]
	_, modern := result.Metadata[domain.ToolMetaImageReference]
	if len(result.Content) != 2 || !result.Content[1].PresentOnly || result.Content[1].Artifact == nil || *result.Content[1].Artifact != ref || modern {
		t.Fatalf("expected an unmarked historical image, got %+v", result)
	}
	finalID := assertImageShareFinalText(t, label, view.Messages, finalText)
	runID, err := domain.ParseRunID(view.Messages[len(view.Messages)-1].Metadata["run_id"])
	if err != nil {
		t.Fatalf("parse historical run ID: %v", err)
	}
	assertPresentImageClosure(t, label, view.TurnClosures, runID, finalID)
	header, data := imagePreviewHTTP(t, httpClient, http.MethodGet, imagePreviewArtifactURL(publicURL, ref), "", http.StatusOK)
	if header.Get("Content-Type") != ref.MediaType || !bytes.Equal(data, png) {
		t.Fatalf("historical chart: type %q, fixture match=%t", header.Get("Content-Type"), bytes.Equal(data, png))
	}
	holdImageShareForBrowser(t, baseURL, sharePath, token, c.SessionID())
}

func startImageShareServer(t *testing.T, service *app.SessionService) (baseURL, token string) {
	t.Helper()
	token = rand.Text()
	srv, err := server.New(server.Config{
		Listen:  "127.0.0.1:0",
		Token:   token,
		Version: "image-e2e",
		Service: service,
		Logger:  slog.New(slog.NewTextHandler(io.Discard, nil)),
	})
	if err != nil {
		t.Fatalf("server.New: %v", err)
	}
	if err := srv.Listen(); err != nil {
		t.Fatalf("listen on loopback: %v", err)
	}
	served := make(chan error, 1)
	go func() { served <- srv.Serve() }()
	t.Cleanup(func() {
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err := srv.Shutdown(shutdownCtx); err != nil {
			t.Errorf("shut down HTTP server: %v", err)
		}
		if err := <-served; err != nil {
			t.Errorf("serve HTTP: %v", err)
		}
	})
	return "http://" + srv.Addr(), token
}

func loadImageShare(t *testing.T, httpClient *http.Client, baseURL, token string, sessionID domain.SessionID) (sharePath, publicURL string, view app.SharedSessionView) {
	t.Helper()
	_, shareBody := imagePreviewHTTP(t, httpClient, http.MethodPost, baseURL+"/v1/sessions/"+sessionID.String()+"/share", token, http.StatusOK)
	var share struct {
		Token string `json:"token"`
		Path  string `json:"path"`
	}
	if err := json.Unmarshal(shareBody, &share); err != nil || share.Token == "" || share.Path != "/share/"+share.Token {
		t.Fatalf("invalid share response: %s (decode error: %v)", shareBody, err)
	}
	publicURL = baseURL + "/v1/shared/" + share.Token
	_, viewBody := imagePreviewHTTP(t, httpClient, http.MethodGet, publicURL, "", http.StatusOK)
	if err := json.Unmarshal(viewBody, &view); err != nil {
		t.Fatalf("decode public share view: %v", err)
	}
	if view.SessionID != sessionID {
		t.Fatalf("shared session ID = %s, want %s", view.SessionID, sessionID)
	}
	return share.Path, publicURL, view
}

func holdImageShareForBrowser(t *testing.T, baseURL, sharePath, token string, sessionID domain.SessionID) {
	t.Helper()
	if os.Getenv("LOOM_E2E_IMAGE_BROWSER") != "1" || t.Failed() {
		return
	}
	const browserWindow = 2 * time.Minute
	interruptCtx, stop := signal.NotifyContext(t.Context(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	browserCtx, cancel := context.WithTimeout(interruptCtx, browserWindow)
	defer cancel()
	fmt.Printf("Share: %s%s\nOwner: %s/#token=%s\n", baseURL, sharePath, baseURL, token)
	fmt.Printf("Session: %s; available for up to %s or until interrupted.\n", sessionID, browserWindow)
	<-browserCtx.Done()
}

func presentImageResults(t *testing.T, source string, messages []domain.Message, want map[domain.ToolCallID]domain.ArtifactRef) map[domain.ToolCallID]*domain.ToolResult {
	t.Helper()
	assertNoInlineImages(t, messages)
	results := make(map[domain.ToolCallID]*domain.ToolResult, len(want))
	for _, message := range messages {
		for _, part := range message.Parts {
			result := part.ToolResult
			if result == nil {
				continue
			}
			if _, ok := want[result.CallID]; !ok || results[result.CallID] != nil {
				t.Fatalf("%s: unexpected or duplicate tool result %s", source, result.CallID)
			}
			if result.Status != domain.ToolStatusSuccess || result.Error != nil {
				t.Fatalf("%s: present_image %s: %s, error=%+v", source, result.CallID, result.Status, result.Error)
			}
			results[result.CallID] = result
		}
	}
	if len(results) != len(want) {
		t.Fatalf("%s: got %d tool results, want %d", source, len(results), len(want))
	}
	return results
}

func assertPresentImageTranscript(t *testing.T, source string, messages []domain.Message, want map[domain.ToolCallID]domain.ArtifactRef, finalText string) (domain.MessageID, map[domain.ToolCallID]domain.ArtifactRef) {
	t.Helper()
	refs := make(map[domain.ToolCallID]domain.ArtifactRef, len(want))
	for id, result := range presentImageResults(t, source, messages, want) {
		for _, part := range result.Content {
			if part.Kind != domain.PartArtifact {
				continue
			}
			if part.Artifact == nil || !part.PresentOnly || part.ModelOnly || *part.Artifact != want[id] || !refs[id].ID.IsZero() {
				t.Fatalf("%s: %s has invalid display artifact %+v (present_only=%t, model_only=%t), want one %+v",
					source, id, part.Artifact, part.PresentOnly, part.ModelOnly, want[id])
			}
			refs[id] = *part.Artifact
		}
		if imageReference := result.Metadata[domain.ToolMetaImageReference]; refs[id].ID.IsZero() || imageReference != refs[id].ID.String() {
			t.Errorf("%s: %s artifact=%+v image_reference=%q, want artifact and metadata for %s",
				source, id, refs[id], imageReference, want[id].ID)
		}
	}
	return assertImageShareFinalText(t, source, messages, finalText), refs
}

func assertImageShareFinalText(t *testing.T, source string, messages []domain.Message, finalText string) domain.MessageID {
	t.Helper()
	if len(messages) == 0 {
		t.Fatalf("%s: missing final message", source)
	}
	last := messages[len(messages)-1]
	if last.ID.IsZero() || last.Role != domain.RoleAssistant || last.Status != domain.MessageStatusFinal ||
		len(last.Parts) != 1 || last.Parts[0].Kind != domain.PartText {
		t.Fatalf("%s: final message = %+v, want a finalized assistant message with one Markdown text part", source, last)
	}
	if got := last.Parts[0].Text; got != finalText {
		t.Fatalf("%s: final Markdown = %q, want %q", source, got, finalText)
	}
	return last.ID
}

func assertPresentImageEvents(t *testing.T, events []runtimeevent.RuntimeEvent, runID domain.RunID, finalID domain.MessageID, want map[domain.ToolCallID]domain.ArtifactRef) {
	t.Helper()
	completed := make(map[domain.ToolCallID]bool, len(want))
	var closures []runtimeevent.TurnClosure
	for _, event := range events {
		switch event.Kind {
		case runtimeevent.KindToolCompleted:
			var payload runtimeevent.ToolCompletedPayload
			if err := json.Unmarshal(event.Payload, &payload); err != nil {
				t.Fatalf("decode tool.completed: %v", err)
			}
			ref, ok := want[payload.CallID]
			if !ok || completed[payload.CallID] {
				t.Errorf("tool.completed: unexpected or duplicate call ID %s", payload.CallID)
				continue
			}
			if payload.ToolName != "present_image" || payload.Status != domain.ToolStatusSuccess ||
				!slices.Equal(payload.Artifacts, []domain.ArtifactRef{ref}) || payload.ImageReference != ref.ID.String() || event.RunID != runID || !event.Durable {
				t.Errorf("tool.completed %s: tool_name=%q status=%s artifacts=%+v image_reference=%q run=%s durable=%t; want successful, durable present_image for %+v in run %s",
					payload.CallID, payload.ToolName, payload.Status, payload.Artifacts, payload.ImageReference, event.RunID, event.Durable, ref, runID)
			}
			completed[payload.CallID] = true
		case runtimeevent.KindTurnFinished:
			var payload runtimeevent.TurnFinishedPayload
			if err := json.Unmarshal(event.Payload, &payload); err != nil {
				t.Fatalf("decode turn.finished: %v", err)
			}
			if payload.Error != "" || payload.Cancelled || payload.Closure == nil || event.RunID != runID || !event.Durable {
				t.Fatalf("turn.finished: got %s, want durable, successful closure for run %s", event.Payload, runID)
			}
			closures = append(closures, *payload.Closure)
		}
	}
	if len(completed) != len(want) {
		t.Errorf("got %d tool.completed events, want %d", len(completed), len(want))
	}
	assertPresentImageClosure(t, "turn.finished", closures, runID, finalID)
}

func assertPresentImageClosure(t *testing.T, source string, closures []runtimeevent.TurnClosure, runID domain.RunID, finalID domain.MessageID) {
	t.Helper()
	if len(closures) != 1 || runID.IsZero() || closures[0].RunID != runID || closures[0].Outcome != domain.OutcomeSucceeded ||
		!slices.Equal(closures[0].FinalAnswerMessageIDs, []domain.MessageID{finalID}) {
		t.Fatalf("%s: closures = %+v, want one successful closure for run %s and final message %s", source, closures, runID, finalID)
	}
}

func imagePreviewHTTP(t *testing.T, httpClient *http.Client, method, url, token string, wantStatus int) (http.Header, []byte) {
	t.Helper()
	req, err := http.NewRequestWithContext(t.Context(), method, url, nil)
	if err != nil {
		t.Fatal(err)
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := httpClient.Do(req)
	if err != nil {
		t.Fatalf("%s %s: %v", method, url, err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil || resp.StatusCode != wantStatus {
		t.Fatalf("%s %s: status=%d, want %d, readErr=%v, body=%.250q", method, url, resp.StatusCode, wantStatus, err, body)
	}
	return resp.Header, body
}

func imagePreviewArtifactURL(base string, ref domain.ArtifactRef) string {
	return fmt.Sprintf("%s/artifacts/%s?size=%d", base, ref.ID, ref.Size)
}

// TestServeRealModelImageE2E is the acceptance suite for the artifact-based
// image architecture, run against a REAL LLM provider (the user's own
// ~/.loom/config.yaml). It is skipped unless LOOM_E2E_LLM=1.
//
// The suite needs a vision-capable chat model. The gateway catalog declares
// no modalities, so the test patches an isolated config copy to mark the
// probe model "text+image" (LOOM_E2E_VISION_MODEL overrides the default
// aigc-anthropic/kimi-k3, probed to accept image input and answer
// correctly).
//
// Acceptance coverage:
//  1. attachment ingress: a base64 image submitted with the prompt is
//     persisted as an artifact and the vision model actually SEES it
//     (answers the color of a solid-red PNG — impossible without pixels);
//  2. the canonical transcript and the durable event log carry artifact
//     references only — no inline image parts, no base64 blobs;
//  3. the artifact bytes round-trip through the on-disk store;
//  4. tool ingress: view_image output reaches the model through the same
//     reference → materialize-at-egress path;
//  5. modality gating: after switching to a text-only model the same
//     history (with image references) completes a turn — the gateway
//     hard-rejects image parts (glm-5.2 answers 1210), so a finished turn
//     proves media.StripImages sanitized the wire;
//  6. text-only models reject NEW image attachments with an actionable
//     error instead of failing deep inside the provider call.
func TestServeRealModelImageE2E(t *testing.T) {
	ctx := context.Background()
	// Gate BEFORE reading the user's config: the modality patch below
	// fails hard when the probe model is absent from the catalog, and
	// without the gate an ungated `go test ./...` would surface that as a
	// FAILURE (leaking real-config details) instead of a clean skip.
	harness.SkipUnlessRealModel(t)
	configRaw := harness.ReadRealUserConfig(t)

	visionRef := os.Getenv("LOOM_E2E_VISION_MODEL")
	if visionRef == "" {
		visionRef = "aigc-anthropic/kimi-k3"
	}
	patched := patchConfigModalities(t, configRaw, visionRef)

	env := harness.NewEnv(t, harness.WithConfigRaw(patched))
	workspace := env.Workspace
	artifactDir := env.ArtifactDir

	c := env.NewClient(t)
	sessionID := c.SessionID()

	collector := harness.NewCollector(t.Context(), c, env.Subscribe(t, c))
	go collector.Run()

	// Switch to the vision model; the patched modalities must be visible.
	modelResult, err := c.SetModel(ctx, visionRef)
	if err != nil {
		t.Fatalf("SetModel(%q): %v", visionRef, err)
	}
	if !modelResult.Meta.SupportsImages() {
		t.Fatalf("SetModel(%q): patched modalities not in effect (SupportsImages=false)", visionRef)
	}

	pngBytes := solidRedPNG(t)
	b64 := base64.StdEncoding.EncodeToString(pngBytes)

	// --- 1. attachment ingress: the model must actually see the image ---
	turns := collector.TurnsDone()
	if _, err := c.SubmitPrompt(ctx,
		"这张图片是纯色的。它是什么颜色？只回答一个中文颜色词，不要解释。",
		[]domain.ImageContent{{MediaType: "image/png", Data: b64}}); err != nil {
		t.Fatalf("SubmitPrompt(image turn): %v", err)
	}
	collector.WaitTurn(t, turns+1, 3*time.Minute)

	snap, err := c.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot: %v", err)
	}
	finalText := lastAssistantText(snap.Messages)
	if !strings.Contains(finalText, "红") {
		dumpImageTurnFailure(t, snap, collector)
		t.Fatalf("vision model answer %q does not name red (materialize-at-egress broken?)", finalText)
	}
	t.Logf("attachment ingress ok: model saw the image, answered %q", strings.TrimSpace(finalText))

	// --- 2. transcript + durable log hold references, never bytes ---
	attachRef := findUserImageArtifact(t, snap.Messages)
	assertNoInlineImages(t, snap.Messages)

	store := env.OpenStoreReadOnly(t)
	persisted, err := store.LoadEvents(ctx, sessionID, 0)
	if err != nil {
		t.Fatalf("LoadEvents: %v", err)
	}
	sawArtifactRef := false
	for _, evt := range persisted {
		payload := string(evt.Payload)
		if strings.Contains(payload, b64) || strings.Contains(payload, "data:image/") {
			t.Fatalf("base64 blob leaked into durable event %s: %.200s...", evt.Type, payload)
		}
		if strings.Contains(payload, attachRef.ID.String()) {
			sawArtifactRef = true
		}
	}
	if !sawArtifactRef {
		t.Fatalf("no durable event references the attachment artifact %s", attachRef.ID)
	}
	t.Logf("durable log ok: %d events, references only (no base64)", len(persisted))

	// --- 3. artifact bytes round-trip through the on-disk store ---
	astore, err := artifact.Open(artifactDir, 100<<20)
	if err != nil {
		t.Fatalf("artifact.Open: %v", err)
	}
	raw, err := astore.Read(ctx, attachRef)
	if err != nil {
		t.Fatalf("artifact read: %v", err)
	}
	if !bytes.Equal(raw, pngBytes) {
		t.Fatalf("artifact bytes mismatch: got %d bytes, want %d", len(raw), len(pngBytes))
	}
	t.Logf("artifact round-trip ok: %s (%d bytes, %s)", attachRef.ID, attachRef.Size, attachRef.MediaType)

	// --- 4. tool ingress: view_image output reaches the model ---
	swatch := filepath.Join(workspace, "swatch.png")
	if err := os.WriteFile(swatch, pngBytes, 0o600); err != nil {
		t.Fatalf("write swatch: %v", err)
	}
	turns = collector.TurnsDone()
	if _, err := c.SubmitPrompt(ctx, fmt.Sprintf(
		"调用 view_image 工具查看图片 %s，然后只回答一个中文颜色词，不要解释。", swatch,
	), nil); err != nil {
		t.Fatalf("SubmitPrompt(view_image turn): %v", err)
	}
	collector.WaitTurn(t, turns+1, 3*time.Minute)

	snap, err = c.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot(after view_image): %v", err)
	}
	finalText = lastAssistantText(snap.Messages)
	if !strings.Contains(finalText, "红") {
		dumpImageTurnFailure(t, snap, collector)
		t.Fatalf("view_image answer %q does not name red (tool-ingress materialize broken?)", finalText)
	}
	assertToolResultImageArtifact(t, snap.Messages)
	assertNoInlineImages(t, snap.Messages)
	t.Logf("tool ingress ok: view_image artifact materialized, answered %q", strings.TrimSpace(finalText))

	// --- 5. modality gating: a text-only model gets gaps, not 1210s ---
	if _, err := c.SetModel(ctx, "aigc-openai/glm-5.2"); err != nil {
		t.Fatalf("SetModel(glm-5.2): %v", err)
	}
	turns = collector.TurnsDone()
	if _, err := c.SubmitPrompt(ctx,
		"直接回答：你现在能看到我们对话里的图片吗？一句话。", nil); err != nil {
		t.Fatalf("SubmitPrompt(gated turn): %v", err)
	}
	collector.WaitTurn(t, turns+1, 3*time.Minute)
	snap, err = c.RequestSnapshot(ctx)
	if err != nil {
		t.Fatalf("RequestSnapshot(after gating): %v", err)
	}
	if snap.State != app.ControllerStateIdle || lastAssistantText(snap.Messages) == "" {
		dumpImageTurnFailure(t, snap, collector)
		t.Fatalf("gated turn did not complete cleanly (state=%s) — image parts must have leaked onto the wire", snap.State)
	}
	t.Logf("modality gating ok: text-only model completed a turn over image history, answered %q",
		strings.TrimSpace(lastAssistantText(snap.Messages)))

	// --- 6. text-only models reject new attachments up front ---
	if _, err := c.SubmitPrompt(ctx, "带图消息",
		[]domain.ImageContent{{MediaType: "image/png", Data: b64}}); err == nil {
		t.Fatal("image submission to a text-only model must be rejected")
	} else if !strings.Contains(err.Error(), "does not support image input") {
		t.Fatalf("rejection error = %v, want an actionable modalities message", err)
	}
	t.Log("attachment rejection ok")

	t.Log("ACCEPTANCE PASS: artifact-based image architecture verified against a real provider")
}

// patchConfigModalities returns the config with modalities ["text","image"]
// injected into the model named by ref ("provider/model", or a bare model
// name matched across providers). Everything else is preserved verbatim.
func patchConfigModalities(t *testing.T, raw []byte, ref string) []byte {
	t.Helper()
	provider, model, hasSlash := strings.Cut(ref, "/")
	if !hasSlash {
		provider, model = "", provider // bare form: the whole ref is the model name
	}

	var doc map[string]any
	if err := yaml.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("parse loom config: %v", err)
	}
	providers, _ := doc["providers"].([]any)
	patched := false
	for _, p := range providers {
		pm, _ := p.(map[string]any)
		if provider != "" && pm["name"] != provider {
			continue
		}
		models, _ := pm["models"].([]any)
		for _, m := range models {
			mm, _ := m.(map[string]any)
			if mm["name"] == model {
				mm["modalities"] = []any{"text", "image"}
				patched = true
			}
		}
	}
	if !patched {
		t.Fatalf("vision model %q not found in the config catalog "+
			"(set LOOM_E2E_VISION_MODEL to a vision-capable model declared in your config)", ref)
	}
	out, err := yaml.Marshal(doc)
	if err != nil {
		t.Fatalf("re-marshal config: %v", err)
	}
	return out
}

// TestServeRealChatImageToolUsageE2E measures a large synthetic tool image
// against the selected live Chat Completions route. Only that provider and
// model are copied from the user's config; all session state stays isolated.
func TestServeRealChatImageToolUsageE2E(t *testing.T) {
	harness.SkipUnlessRealModel(t)
	const compactAt = 171_000
	ref := os.Getenv("LOOM_E2E_VISION_MODEL")
	providerName, modelName, ok := strings.Cut(ref, "/")
	if !ok || providerName == "" || modelName == "" {
		t.Skip("set LOOM_E2E_VISION_MODEL to a Chat Completions provider/model with image input")
	}
	var catalog struct {
		Providers []config.Provider `yaml:"providers"`
	}
	if err := yaml.Unmarshal(harness.ReadRealUserConfig(t), &catalog); err != nil {
		t.Fatal("cannot read provider catalog from Loom config")
	}
	index := slices.IndexFunc(catalog.Providers, func(p config.Provider) bool { return p.Name == providerName })
	if index < 0 {
		t.Fatalf("provider %q is not configured", providerName)
	}
	provider := catalog.Providers[index]
	index = slices.IndexFunc(provider.Models, func(m config.Model) bool { return m.Name == modelName })
	if index < 0 {
		t.Fatalf("model %q is not configured", ref)
	}
	model := provider.Models[index]
	if !model.SupportsImages() {
		t.Fatalf("model %q must declare image input", ref)
	}
	// Hold the incident's budget fixed: neither a larger window nor an
	// artificially high trigger can hide a regression.
	model.ContextWindow = 0
	model.WindowUtilization = nil
	provider.Models = []config.Model{model}
	raw, err := yaml.Marshal(config.File{
		Default:   ref,
		Providers: []config.Provider{provider},
		Limits:    config.Limits{MaxInputTokens: new(int64(200_000)), MaxOutputTokens: new(int64(1024))},
		Context:   config.Context{Utilization: new(0.95), CompactTriggerRatio: new(0.90)},
		Memory:    config.Memory{Enabled: new(false)},
		Skills:    config.Skills{Enabled: new(false)},
		Browser:   config.Browser{Enabled: new(false)},
		Subagent:  config.Subagent{Enabled: new(false)},
	})
	if err != nil {
		t.Fatal("cannot build isolated provider config")
	}
	env := harness.NewEnv(t, harness.WithConfigRaw(raw))
	if env.Resolved.Providers[0].WireAPIFor(modelName) != "chat" {
		t.Skipf("model %q must use Chat Completions", ref)
	}
	if err := os.WriteFile(filepath.Join(env.Workspace, "swatch.png"), largeRedPNG(t, image.Pt(1536, 1024)), 0o600); err != nil {
		t.Fatal(err)
	}
	ctx := t.Context()
	baseURL, token := startImageShareServer(t, env.Svc)
	c := client.NewHTTP(baseURL, token)
	if err := c.NewSession(ctx); err != nil {
		t.Fatal(err)
	}
	collector := harness.NewCollector(ctx, c, env.Subscribe(t, c))
	go collector.Run()
	for i, prompt := range []string{
		"只调用一次 view_image，参数 path 为 swatch.png。观察图像下半部分的大色块，只回答一个中文颜色词。不要调用其他工具。",
		"不用再调用工具，只用一个中文颜色词复述上一轮图像下半部分的颜色。",
	} {
		if _, err := c.SubmitPrompt(ctx, prompt, nil); err != nil {
			t.Fatal(err)
		}
		collector.WaitTurn(t, i+1, 90*time.Second)
		snap, err := c.RequestSnapshot(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if snap.LastError != nil || !strings.Contains(lastAssistantText(snap.Messages), "红") {
			dumpImageTurnFailure(t, snap, collector)
			t.Fatalf("turn %d did not identify the image color", i+1)
		}
		if snap.Window == nil || snap.Window.CompactTrigger != compactAt {
			t.Fatalf("window = %+v, want the incident's %d-token trigger", snap.Window, compactAt)
		}
		assertNoInlineImages(t, snap.Messages)
		assertToolResultImageArtifact(t, snap.Messages)
	}
	collector.AssertClean(t)

	events, err := env.OpenStoreReadOnly(t).LoadEvents(ctx, c.SessionID(), 0)
	if err != nil {
		t.Fatal(err)
	}
	var input []int64
	for _, event := range events {
		switch event.Type {
		case domain.EventModelResponseCompleted:
			var response domain.ResponseCompletedPayload
			if err := jsonv2.Unmarshal(event.Payload, &response); err != nil || response.Usage == nil || response.Usage.ContextTokens <= 0 {
				t.Fatalf("missing provider occupancy for event %d: %v", event.Sequence, err)
			}
			input = append(input, response.Usage.ContextTokens)
		case domain.EventContextCompacted, domain.EventModelRequestRetrying:
			t.Errorf("unexpected %s at event %d", event.Type, event.Sequence)
		}
	}
	t.Logf("%s input context tokens (initial, tool continuation, follow-up): %v", ref, input)
	if len(input) != 3 {
		t.Fatalf("got %d model responses, want exactly three", len(input))
	}
	for i, got := range input {
		if got >= compactAt || got-input[0] > 16_000 {
			t.Errorf("request %d occupied %d tokens (baseline %d); the synthetic image must not add text-sized base64 usage", i+1, got, input[0])
		}
	}
}

// solidRedPNG renders a 128x128 pure-red PNG: a vision question with one
// unambiguous answer, cheap to send and to verify.
func solidRedPNG(t *testing.T) []byte {
	t.Helper()
	return solidPNG(t, 128, 128, color.RGBA{R: 0xFF, A: 0xFF})
}

// largeRedPNG approximates the incident's large source PNG with a red swatch
// and a deterministic noisy band to exercise both the token and byte limits.
func largeRedPNG(t *testing.T, size image.Point) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rectangle{Max: size})
	draw.Draw(img, img.Bounds(), image.NewUniform(color.RGBA{R: 0xff, A: 0xff}), image.Point{}, draw.Src)
	rng := randv2.New(randv2.NewPCG(1, 2))
	for y := range size.Y * 2 / 9 {
		for x := range size.X {
			rgb := rng.Uint32()
			img.SetRGBA(x, y, color.RGBA{R: uint8(rgb), G: uint8(rgb >> 8), B: uint8(rgb >> 16), A: 0xff})
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func solidPNG(t *testing.T, width, height int, fill color.Color) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, width, height))
	draw.Draw(img, img.Bounds(), image.NewUniform(fill), image.Point{}, draw.Src)
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatalf("png.Encode: %v", err)
	}
	return buf.Bytes()
}

// findUserImageArtifact locates the image artifact reference on the user
// attachment message, failing the test when the transcript lost it.
func findUserImageArtifact(t *testing.T, messages []domain.Message) domain.ArtifactRef {
	t.Helper()
	for _, msg := range messages {
		if msg.Role != domain.RoleUser {
			continue
		}
		for _, part := range msg.Parts {
			if part.Kind == domain.PartArtifact && part.Artifact != nil &&
				strings.HasPrefix(part.Artifact.MediaType, "image/") {
				return *part.Artifact
			}
		}
	}
	t.Fatal("no image artifact reference on any user message")
	return domain.ArtifactRef{}
}

// assertNoInlineImages fails when any transcript message carries an inline
// base64 image part — the canonical history must hold references only.
func assertNoInlineImages(t *testing.T, messages []domain.Message) {
	t.Helper()
	for i, msg := range messages {
		for _, part := range msg.Parts {
			if part.Kind == domain.PartImage {
				t.Fatalf("message %d carries an inline image part (base64 in the transcript)", i)
			}
			if part.ToolResult != nil {
				for _, cp := range part.ToolResult.Content {
					if cp.Kind == domain.PartImage {
						t.Fatalf("message %d tool result carries an inline image part", i)
					}
				}
			}
		}
	}
}

// assertToolResultImageArtifact fails when no tool result carries an image
// artifact reference (view_image must persist its output as an artifact).
func assertToolResultImageArtifact(t *testing.T, messages []domain.Message) {
	t.Helper()
	for _, msg := range messages {
		for _, part := range msg.Parts {
			if part.ToolResult == nil {
				continue
			}
			for _, cp := range part.ToolResult.Content {
				if cp.Kind == domain.PartArtifact && cp.Artifact != nil &&
					strings.HasPrefix(cp.Artifact.MediaType, "image/") {
					return
				}
			}
		}
	}
	t.Fatal("no image artifact reference in any tool result (view_image output missing)")
}

// dumpImageTurnFailure prints the diagnostics that matter when a vision
// turn comes back empty: the controller state, the turn error observed on
// the event stream, and a shape summary of every transcript message.
func dumpImageTurnFailure(t *testing.T, snap client.Snapshot, collector *harness.Collector) {
	t.Helper()
	t.Logf("state=%s turns=%d lastTurnError=%q", snap.State, snap.TurnCount, collector.LastTurnError())
	for i, msg := range snap.Messages {
		kinds := make([]string, 0, len(msg.Parts))
		for _, part := range msg.Parts {
			kind := string(part.Kind)
			if part.Kind == domain.PartText && part.Text != "" {
				text := part.Text
				if len(text) > 120 {
					text = text[:120] + "..."
				}
				kind += "(" + text + ")"
			}
			if part.ToolResult != nil && part.ToolResult.Error != nil {
				kind += "[tool-error: " + part.ToolResult.Error.Message + "]"
			}
			kinds = append(kinds, kind)
		}
		t.Logf("  msg[%d] role=%s parts=%v", i, msg.Role, kinds)
	}
}
