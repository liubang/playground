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

package openai

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
)

func TestProviderStreamRequestAdaptationAndAuthorization(t *testing.T) {
	t.Parallel()

	toolCallID := domain.NewToolCallID()
	var sawRequest atomic.Bool

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sawRequest.Store(true)

		if got := r.Header.Get("Authorization"); got != "Bearer secret-key" {
			t.Fatalf("unexpected Authorization header: %q", got)
		}
		if got := r.Header.Get("Accept"); got != "text/event-stream" {
			t.Fatalf("unexpected Accept header: %q", got)
		}
		if got := r.URL.Path; got != "/v1/chat/completions" {
			t.Fatalf("unexpected request path: %q", got)
		}

		body, err := io.ReadAll(r.Body)
		if err != nil {
			t.Fatalf("ReadAll: %v", err)
		}
		if strings.Contains(string(body), "secret-key") {
			t.Fatal("API key leaked into request body")
		}

		var payload struct {
			Model         string  `json:"model"`
			Stream        bool    `json:"stream"`
			MaxTokens     int64   `json:"max_tokens"`
			Temperature   float64 `json:"temperature"`
			StreamOptions struct {
				IncludeUsage bool `json:"include_usage"`
			} `json:"stream_options"`
			Messages []struct {
				Role       string `json:"role"`
				Content    any    `json:"content"`
				ToolCallID string `json:"tool_call_id"`
				ToolCalls  []struct {
					ID       string `json:"id"`
					Type     string `json:"type"`
					Function struct {
						Name      string `json:"name"`
						Arguments string `json:"arguments"`
					} `json:"function"`
				} `json:"tool_calls"`
			} `json:"messages"`
			Tools []struct {
				Type     string `json:"type"`
				Function struct {
					Name        string         `json:"name"`
					Description string         `json:"description"`
					Parameters  map[string]any `json:"parameters"`
				} `json:"function"`
			} `json:"tools"`
		}
		if err := json.Unmarshal(body, &payload); err != nil {
			t.Fatalf("json.Unmarshal: %v", err)
		}

		if payload.Model != "gpt-test" {
			t.Fatalf("unexpected model: %q", payload.Model)
		}
		if !payload.Stream {
			t.Fatal("expected stream=true")
		}
		if !payload.StreamOptions.IncludeUsage {
			t.Fatal("expected stream_options.include_usage=true")
		}
		if payload.MaxTokens != 128 {
			t.Fatalf("unexpected max_tokens: %d", payload.MaxTokens)
		}
		if payload.Temperature != 0.5 {
			t.Fatalf("unexpected temperature: %v", payload.Temperature)
		}
		if len(payload.Messages) != 4 {
			t.Fatalf("unexpected message count: %d", len(payload.Messages))
		}
		if payload.Messages[0].Role != "system" || payload.Messages[0].Content != "sys" {
			t.Fatalf("unexpected system message: %+v", payload.Messages[0])
		}
		if payload.Messages[1].Role != "user" || payload.Messages[1].Content != "question" {
			t.Fatalf("unexpected user message: %+v", payload.Messages[1])
		}
		if payload.Messages[2].Role != "assistant" || payload.Messages[2].Content != "working" {
			t.Fatalf("unexpected assistant message: %+v", payload.Messages[2])
		}
		if len(payload.Messages[2].ToolCalls) != 1 {
			t.Fatalf("unexpected assistant tool call count: %d", len(payload.Messages[2].ToolCalls))
		}
		if payload.Messages[2].ToolCalls[0].ID != toolCallID.String() {
			t.Fatalf("unexpected tool call id: %q", payload.Messages[2].ToolCalls[0].ID)
		}
		if payload.Messages[2].ToolCalls[0].Function.Name != "read_file" {
			t.Fatalf("unexpected tool call name: %q", payload.Messages[2].ToolCalls[0].Function.Name)
		}
		if payload.Messages[3].Role != "tool" || payload.Messages[3].ToolCallID != toolCallID.String() {
			t.Fatalf("unexpected tool result message: %+v", payload.Messages[3])
		}
		if payload.Messages[3].Content != "file-body" {
			t.Fatalf("unexpected tool result content: %v", payload.Messages[3].Content)
		}
		if len(payload.Tools) != 1 {
			t.Fatalf("unexpected tool definition count: %d", len(payload.Tools))
		}
		if payload.Tools[0].Type != "function" || payload.Tools[0].Function.Name != "read_file" {
			t.Fatalf("unexpected tool definition: %+v", payload.Tools[0])
		}

		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done\"}}]}\n\n")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n")
		fmt.Fprint(w, "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":3}}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	provider := newTestProvider(t, server, server.Client(), 0)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName:   "gpt-test",
		MaxTokens:   128,
		Temperature: 0.5,
		Messages: []domain.Message{
			textMessage(domain.RoleSystem, "sys"),
			textMessage(domain.RoleUser, "question"),
			assistantMessageWithToolCall("working", domain.ToolCall{
				ID:        toolCallID,
				Name:      "read_file",
				Arguments: json.RawMessage(`{"path":"a.txt"}`),
			}),
			toolResultMessageForRequest(domain.ToolResult{
				CallID: toolCallID,
				Status: domain.ToolStatusSuccess,
				Content: []domain.ContentPart{{
					Kind: domain.PartText,
					Text: "file-body",
				}},
			}),
		},
		Tools: []domain.ToolDefinition{{
			Name:        "read_file",
			Description: "Read a file",
			InputSchema: json.RawMessage(`{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}`),
		}},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	if !sawRequest.Load() {
		t.Fatal("expected server to receive request")
	}

	assertEventKinds(
		t, events,
		domain.ModelEventResponseStart,
		domain.ModelEventTextStart,
		domain.ModelEventTextDelta,
		domain.ModelEventTextEnd,
		domain.ModelEventUsage,
		domain.ModelEventResponseEnd,
	)
	if got := events[2].TextDelta; got != "done" {
		t.Fatalf("unexpected text delta: %q", got)
	}
	if got := events[4].InputTokens; got != 11 {
		t.Fatalf("unexpected input tokens: %d", got)
	}
	if got := events[4].OutputTokens; got != 3 {
		t.Fatalf("unexpected output tokens: %d", got)
	}
	if got := events[5].StopReason; got != domain.StopEndTurn {
		t.Fatalf("unexpected stop reason: %s", got)
	}
}

// Some compatible gateways close the connection right after the final
// finish_reason chunk without sending [DONE]; the completed reply must
// survive instead of being reported as a provider error (REVIEW H9).
func TestStreamChatCompletionsToleratesMissingDoneAfterFinishReason(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done\"}}]}\n\n")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n")
	}))
	defer server.Close()

	provider := newTestProvider(t, server, server.Client(), 0)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		MaxTokens: 128,
		Messages:  []domain.Message{textMessage(domain.RoleUser, "question")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	for _, evt := range events {
		if evt.Kind == domain.ModelEventStreamError {
			t.Fatalf("unexpected stream error: %+v", evt)
		}
	}
	assertEventKinds(
		t, events,
		domain.ModelEventResponseStart,
		domain.ModelEventTextStart,
		domain.ModelEventTextDelta,
		domain.ModelEventTextEnd,
		domain.ModelEventResponseEnd,
	)
	if got := events[2].TextDelta; got != "done" {
		t.Fatalf("unexpected text delta: %q", got)
	}
	if got := events[4].StopReason; got != domain.StopEndTurn {
		t.Fatalf("unexpected stop reason: %s", got)
	}
}

func TestProviderStreamResponsesTextContract(t *testing.T) {
	t.Parallel()

	toolCallID := domain.NewToolCallID()
	var sawRequest atomic.Bool

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sawRequest.Store(true)

		if got := r.Header.Get("Authorization"); got != "Bearer secret-key" {
			t.Fatalf("unexpected Authorization header: %q", got)
		}
		if got := r.URL.Path; got != "/v1/responses" {
			t.Fatalf("unexpected request path: %q", got)
		}

		body, err := io.ReadAll(r.Body)
		if err != nil {
			t.Fatalf("ReadAll: %v", err)
		}
		if strings.Contains(string(body), "secret-key") {
			t.Fatal("API key leaked into request body")
		}

		var payload struct {
			Model           string `json:"model"`
			Stream          bool   `json:"stream"`
			MaxOutputTokens int64  `json:"max_output_tokens"`
			Input           []struct {
				Type    string `json:"type"`
				Role    string `json:"role"`
				CallID  string `json:"call_id"`
				Name    string `json:"name"`
				Output  string `json:"output"`
				Content []struct {
					Type string `json:"type"`
					Text string `json:"text"`
				} `json:"content"`
				Arguments string `json:"arguments"`
			} `json:"input"`
			Tools []struct {
				Type        string         `json:"type"`
				Name        string         `json:"name"`
				Description string         `json:"description"`
				Parameters  map[string]any `json:"parameters"`
			} `json:"tools"`
		}
		if err := json.Unmarshal(body, &payload); err != nil {
			t.Fatalf("json.Unmarshal: %v", err)
		}

		if payload.Model != "glm-5.2" {
			t.Fatalf("unexpected model: %q", payload.Model)
		}
		if !payload.Stream {
			t.Fatal("expected stream=true")
		}
		if payload.MaxOutputTokens != 256 {
			t.Fatalf("unexpected max_output_tokens: %d", payload.MaxOutputTokens)
		}
		if len(payload.Input) != 5 {
			t.Fatalf("unexpected input length: %d", len(payload.Input))
		}
		if payload.Input[0].Type != "message" || payload.Input[0].Role != "system" || payload.Input[0].Content[0].Type != "input_text" || payload.Input[0].Content[0].Text != "sys" {
			t.Fatalf("unexpected system input item: %+v", payload.Input[0])
		}
		if payload.Input[1].Type != "message" || payload.Input[1].Role != "user" || payload.Input[1].Content[0].Text != "question" {
			t.Fatalf("unexpected user input item: %+v", payload.Input[1])
		}
		if payload.Input[2].Type != "message" || payload.Input[2].Role != "assistant" || payload.Input[2].Content[0].Type != "output_text" || payload.Input[2].Content[0].Text != "working" {
			t.Fatalf("unexpected assistant text item: %+v", payload.Input[2])
		}
		if payload.Input[3].Type != "function_call" || payload.Input[3].CallID != toolCallID.String() || payload.Input[3].Name != "read_file" || payload.Input[3].Arguments != `{"path":"a.txt"}` {
			t.Fatalf("unexpected assistant function_call item: %+v", payload.Input[3])
		}
		if payload.Input[4].Type != "function_call_output" || payload.Input[4].CallID != toolCallID.String() || payload.Input[4].Output != "file-body" {
			t.Fatalf("unexpected function_call_output item: %+v", payload.Input[4])
		}
		if len(payload.Tools) != 1 || payload.Tools[0].Type != "function" || payload.Tools[0].Name != "read_file" {
			t.Fatalf("unexpected tool definitions: %+v", payload.Tools)
		}

		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "event: response.created\n")
		fmt.Fprint(w, "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\",\"status\":\"in_progress\"}}\n\n")
		fmt.Fprint(w, "event: response.reasoning_summary_text.delta\n")
		fmt.Fprint(w, "data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"should-not-leak\"}\n\n")
		fmt.Fprint(w, "event: response.output_text.delta\n")
		fmt.Fprint(w, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Hel\"}\n\n")
		fmt.Fprint(w, "event: response.output_text.delta\n")
		fmt.Fprint(w, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"lo\"}\n\n")
		fmt.Fprint(w, "event: response.output_text.done\n")
		fmt.Fprint(w, "data: {\"type\":\"response.output_text.done\"}\n\n")
		fmt.Fprint(w, "event: response.completed\n")
		fmt.Fprint(w, "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":21,\"output_tokens\":7}}}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	provider := newTestProviderWithWireAPI(t, server.URL+"/v1", server.Client(), 0, WireAPIResponses)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "glm-5.2",
		MaxTokens: 256,
		Messages: []domain.Message{
			textMessage(domain.RoleSystem, "sys"),
			textMessage(domain.RoleUser, "question"),
			assistantMessageWithToolCall("working", domain.ToolCall{
				ID:        toolCallID,
				Name:      "read_file",
				Arguments: json.RawMessage(`{"path":"a.txt"}`),
			}),
			toolResultMessageForRequest(domain.ToolResult{
				CallID: toolCallID,
				Status: domain.ToolStatusSuccess,
				Content: []domain.ContentPart{{
					Kind: domain.PartText,
					Text: "file-body",
				}},
			}),
		},
		Tools: []domain.ToolDefinition{{
			Name:        "read_file",
			Description: "Read a file",
			InputSchema: json.RawMessage(`{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}`),
		}},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	if !sawRequest.Load() {
		t.Fatal("expected server to receive request")
	}

	assertEventKinds(
		t, events,
		domain.ModelEventResponseStart,
		domain.ModelEventReasoningStart,
		domain.ModelEventReasoningDelta,
		domain.ModelEventTextStart,
		domain.ModelEventTextDelta,
		domain.ModelEventTextDelta,
		domain.ModelEventTextEnd,
		domain.ModelEventReasoningEnd,
		domain.ModelEventUsage,
		domain.ModelEventResponseEnd,
	)
	if events[2].ReasoningDelta != "should-not-leak" {
		t.Fatalf("unexpected reasoning delta: %+v", events[2])
	}
	if events[4].TextDelta != "Hel" || events[5].TextDelta != "lo" {
		t.Fatalf("unexpected text deltas: %+v", events)
	}
	for _, evt := range events {
		if strings.Contains(evt.TextDelta, "should-not-leak") {
			t.Fatalf("reasoning text leaked into visible output: %+v", events)
		}
	}
	if events[8].InputTokens != 21 || events[8].OutputTokens != 7 {
		t.Fatalf("unexpected usage: %+v", events[8])
	}
	if events[9].StopReason != domain.StopEndTurn {
		t.Fatalf("unexpected stop reason: %s", events[9].StopReason)
	}
}

func TestProviderStreamResponsesToolCallsAndToolResultRoundTrip(t *testing.T) {
	t.Parallel()

	toolCallID := domain.NewToolCallID()
	var sawRequest atomic.Bool

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sawRequest.Store(true)
		if got := r.URL.Path; got != "/v1/responses" {
			t.Fatalf("unexpected request path: %q", got)
		}

		body, err := io.ReadAll(r.Body)
		if err != nil {
			t.Fatalf("ReadAll: %v", err)
		}

		var payload struct {
			Input []struct {
				Type      string `json:"type"`
				CallID    string `json:"call_id"`
				Name      string `json:"name"`
				Arguments string `json:"arguments"`
				Output    string `json:"output"`
			} `json:"input"`
		}
		if err := json.Unmarshal(body, &payload); err != nil {
			t.Fatalf("json.Unmarshal: %v", err)
		}
		if len(payload.Input) != 3 {
			t.Fatalf("unexpected input length: %d", len(payload.Input))
		}
		if payload.Input[1].Type != "function_call" || payload.Input[1].CallID != toolCallID.String() || payload.Input[1].Name != "read_file" || payload.Input[1].Arguments != `{"path":"a.txt"}` {
			t.Fatalf("unexpected function_call item: %+v", payload.Input[1])
		}
		if payload.Input[2].Type != "function_call_output" || payload.Input[2].CallID != toolCallID.String() || payload.Input[2].Output != "file-body" {
			t.Fatalf("unexpected function_call_output item: %+v", payload.Input[2])
		}

		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "event: response.created\n")
		fmt.Fprint(w, "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_tool\",\"status\":\"in_progress\"}}\n\n")
		fmt.Fprint(w, "event: response.output_item.added\n")
		fmt.Fprint(w, "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"call_stream\",\"name\":\"read_file\"}}\n\n")
		fmt.Fprint(w, "event: response.reasoning.delta\n")
		fmt.Fprint(w, "data: {\"type\":\"response.reasoning.delta\",\"delta\":\"ignore\"}\n\n")
		fmt.Fprint(w, "event: response.function_call_arguments.delta\n")
		fmt.Fprint(w, "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{\"}\n\n")
		fmt.Fprint(w, "event: response.function_call_arguments.delta\n")
		fmt.Fprint(w, "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"\\\"path\\\":\\\"b.txt\\\"}\"}\n\n")
		fmt.Fprint(w, "event: response.function_call_arguments.done\n")
		fmt.Fprint(w, "data: {\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"arguments\":\"{\\\"path\\\":\\\"b.txt\\\"}\"}\n\n")
		fmt.Fprint(w, "event: response.output_item.done\n")
		fmt.Fprint(w, "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"call_stream\",\"name\":\"read_file\"}}\n\n")
		fmt.Fprint(w, "event: response.completed\n")
		fmt.Fprint(w, "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_tool\",\"status\":\"completed\",\"usage\":{\"input_tokens\":10,\"output_tokens\":4}}}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	provider := newTestProviderWithWireAPI(t, server.URL+"/v1", server.Client(), 0, WireAPIResponses)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "glm-5.2",
		Messages: []domain.Message{
			textMessage(domain.RoleUser, "use a tool"),
			assistantMessageWithToolCall("", domain.ToolCall{
				ID:        toolCallID,
				Name:      "read_file",
				Arguments: json.RawMessage(`{"path":"a.txt"}`),
			}),
			toolResultMessageForRequest(domain.ToolResult{
				CallID: toolCallID,
				Status: domain.ToolStatusSuccess,
				Content: []domain.ContentPart{{
					Kind: domain.PartText,
					Text: "file-body",
				}},
			}),
		},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	if !sawRequest.Load() {
		t.Fatal("expected server to receive request")
	}

	assertEventKinds(
		t, events,
		domain.ModelEventResponseStart,
		domain.ModelEventToolCallStart,
		domain.ModelEventReasoningStart,
		domain.ModelEventReasoningDelta,
		domain.ModelEventToolArgsDelta,
		domain.ModelEventToolArgsDelta,
		domain.ModelEventToolCallEnd,
		domain.ModelEventReasoningEnd,
		domain.ModelEventUsage,
		domain.ModelEventResponseEnd,
	)
	if events[1].ToolID != "call_stream" || events[1].ToolName != "read_file" {
		t.Fatalf("unexpected tool call start: %+v", events[1])
	}
	if events[3].ReasoningDelta != "ignore" {
		t.Fatalf("unexpected reasoning delta: %+v", events[3])
	}
	if events[4].ToolArgs != "{" || events[5].ToolArgs != `"path":"b.txt"}` {
		t.Fatalf("unexpected tool arg deltas: %+v", events)
	}
	if events[6].ToolID != "call_stream" {
		t.Fatalf("unexpected tool call end: %+v", events[6])
	}
	if events[8].InputTokens != 10 || events[8].OutputTokens != 4 {
		t.Fatalf("unexpected usage: %+v", events[8])
	}
	if events[9].StopReason != domain.StopToolUse {
		t.Fatalf("unexpected stop reason: %s", events[9].StopReason)
	}
}

func TestProviderStreamMapsToolCallsAndUsage(t *testing.T) {
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\"}}]}}]}\n\n")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"path\\\":\\\"a.txt\\\"}\"}}]}}]}\n\n")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n")
		fmt.Fprint(w, "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":4}}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	provider := newTestProvider(t, server, server.Client(), 0)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "use a tool")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	assertEventKinds(
		t, events,
		domain.ModelEventResponseStart,
		domain.ModelEventToolCallStart,
		domain.ModelEventToolArgsDelta,
		domain.ModelEventToolArgsDelta,
		domain.ModelEventToolCallEnd,
		domain.ModelEventUsage,
		domain.ModelEventResponseEnd,
	)
	if events[1].ToolName != "read_file" {
		t.Fatalf("unexpected tool name: %q", events[1].ToolName)
	}
	if events[1].ToolID != "call_1" {
		t.Fatalf("unexpected tool id: %q", events[1].ToolID)
	}
	if events[2].ToolArgs != "{" || events[3].ToolArgs != `"path":"a.txt"}` {
		t.Fatalf("unexpected tool arg chunks: %q %q", events[2].ToolArgs, events[3].ToolArgs)
	}
	if events[6].StopReason != domain.StopToolUse {
		t.Fatalf("unexpected stop reason: %s", events[6].StopReason)
	}
}

func TestProviderStreamBuffersToolArgumentsUntilIDAndNameArrive(t *testing.T) {
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"read_file\",\"arguments\":\"{\"}}]}}]}\n\n")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_late\",\"function\":{\"arguments\":\"\\\"path\\\":\\\"a.txt\\\"}\"}}]}}]}\n\n")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	provider := newTestProvider(t, server, server.Client(), 0)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "use tool")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	assertEventKinds(
		t, events,
		domain.ModelEventResponseStart,
		domain.ModelEventToolCallStart,
		domain.ModelEventToolArgsDelta,
		domain.ModelEventToolArgsDelta,
		domain.ModelEventToolCallEnd,
		domain.ModelEventResponseEnd,
	)
	if events[1].ToolID != "call_late" || events[2].ToolArgs != "{" {
		t.Fatalf("unexpected buffered tool events: %+v", events)
	}
}

func TestProviderStreamHTTPStatusError(t *testing.T) {
	t.Parallel()

	var hits atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		hits.Add(1)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusUnauthorized)
		fmt.Fprint(w, `{"error":{"message":"bad key"}}`)
	}))
	defer server.Close()

	provider := newTestProvider(t, server, server.Client(), 2)
	_, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
	})
	if err == nil {
		t.Fatal("expected status error")
	}
	if hits.Load() != 1 {
		t.Fatalf("expected 1 request, got %d", hits.Load())
	}
	if !strings.Contains(err.Error(), "bad key") {
		t.Fatalf("unexpected error: %v", err)
	}
	if strings.Contains(err.Error(), "secret-key") {
		t.Fatalf("API key leaked into error: %v", err)
	}
}

func TestProviderStreamRetriesHTTP429BeforeStream(t *testing.T) {
	t.Parallel()

	var hits atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if hits.Add(1) == 1 {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusTooManyRequests)
			fmt.Fprint(w, `{"error":{"message":"rate limited"}}`)
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"}}]}\n\n")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	provider := newTestProvider(t, server, server.Client(), 1)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	if hits.Load() != 2 {
		t.Fatalf("expected 2 requests, got %d", hits.Load())
	}
	assertEventKinds(
		t, events,
		domain.ModelEventResponseStart,
		domain.ModelEventTextStart,
		domain.ModelEventTextDelta,
		domain.ModelEventTextEnd,
		domain.ModelEventResponseEnd,
	)
}

// TestProviderStreamClassifiesExhaustedRateLimit pins the terminal error
// contract: once the bounded establishment retries are exhausted, the 429
// surfaces as a retryable domain.ErrRateLimited (not an opaque internal
// error), so the agent loop can wait out the gateway's rate window.
func TestProviderStreamClassifiesExhaustedRateLimit(t *testing.T) {
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusTooManyRequests)
		fmt.Fprint(w, `{"error":{"message":"rate limited"}}`)
	}))
	defer server.Close()

	provider := newTestProvider(t, server, server.Client(), 0)
	_, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
	})
	var ae *domain.AgentError
	if !errors.As(err, &ae) {
		t.Fatalf("err = %v, want *domain.AgentError", err)
	}
	if ae.Code != domain.ErrRateLimited || !ae.Retryable {
		t.Fatalf("err = [%s] retryable=%v, want [rate_limited] retryable=true", ae.Code, ae.Retryable)
	}
	if !strings.Contains(err.Error(), "rate limited") {
		t.Fatalf("err = %v, want the provider message preserved", err)
	}
}

func TestProviderStreamRetriesRequestFailureBeforeResponse(t *testing.T) {
	t.Parallel()

	var serverHits atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		serverHits.Add(1)
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"retry-ok\"}}]}\n\n")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	flaky := &flakyRoundTripper{
		base: server.Client().Transport,
		fail: 1,
	}
	client := &http.Client{Transport: flaky}
	provider := newTestProvider(t, server, client, 1)

	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	if flaky.calls.Load() != 2 {
		t.Fatalf("expected 2 transport attempts, got %d", flaky.calls.Load())
	}
	if serverHits.Load() != 1 {
		t.Fatalf("expected 1 server hit, got %d", serverHits.Load())
	}
	assertEventKinds(
		t, events,
		domain.ModelEventResponseStart,
		domain.ModelEventTextStart,
		domain.ModelEventTextDelta,
		domain.ModelEventTextEnd,
		domain.ModelEventResponseEnd,
	)
}

func TestProviderStreamDoesNotRetryAfterPartialStreamDisconnect(t *testing.T) {
	t.Parallel()

	var hits atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		hits.Add(1)
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"half\"}}]}\n\n")
		if flusher, ok := w.(http.Flusher); ok {
			flusher.Flush()
		}
	}))
	defer server.Close()

	provider := newTestProvider(t, server, server.Client(), 3)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	if hits.Load() != 1 {
		t.Fatalf("expected 1 request, got %d", hits.Load())
	}
	assertEventKinds(
		t, events,
		domain.ModelEventResponseStart,
		domain.ModelEventTextStart,
		domain.ModelEventTextDelta,
		domain.ModelEventTextEnd,
		domain.ModelEventStreamError,
		domain.ModelEventResponseEnd,
	)
	if events[5].StopReason != domain.StopProviderError {
		t.Fatalf("unexpected stop reason: %s", events[5].StopReason)
	}
	if !strings.Contains(events[4].Error, "[DONE]") {
		t.Fatalf("unexpected stream error: %q", events[4].Error)
	}
}

func TestProviderStreamMalformedJSONYieldsStreamError(t *testing.T) {
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {bad-json\n\n")
	}))
	defer server.Close()

	provider := newTestProvider(t, server, server.Client(), 0)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	assertEventKinds(
		t, events,
		domain.ModelEventResponseStart,
		domain.ModelEventStreamError,
		domain.ModelEventResponseEnd,
	)
	if !strings.Contains(events[1].Error, "malformed chunk JSON") {
		t.Fatalf("unexpected stream error: %q", events[1].Error)
	}
	if events[2].StopReason != domain.StopProviderError {
		t.Fatalf("unexpected stop reason: %s", events[2].StopReason)
	}
}

func TestProviderStreamContextCancelYieldsCancelled(t *testing.T) {
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		if flusher, ok := w.(http.Flusher); ok {
			flusher.Flush()
		}
		<-r.Context().Done()
	}))
	defer server.Close()

	provider := newTestProvider(t, server, server.Client(), 0)
	ctx, cancel := context.WithCancel(context.Background())
	stream, err := provider.Stream(ctx, domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	cancel()
	events := collectEvents(t, stream)
	assertEventKinds(
		t, events,
		domain.ModelEventResponseStart,
		domain.ModelEventStreamError,
		domain.ModelEventResponseEnd,
	)
	if !strings.Contains(events[1].Error, context.Canceled.Error()) {
		t.Fatalf("unexpected stream error: %q", events[1].Error)
	}
	if events[2].StopReason != domain.StopCancelled {
		t.Fatalf("unexpected stop reason: %s", events[2].StopReason)
	}
}

func newTestProvider(t *testing.T, server *httptest.Server, client *http.Client, maxRetries int) *Provider {
	t.Helper()
	return newTestProviderWithWireAPI(t, server.URL, client, maxRetries, WireAPIChatCompletions)
}

func newTestProviderWithWireAPI(t *testing.T, baseURL string, client *http.Client, maxRetries int, wireAPI WireAPI) *Provider {
	t.Helper()

	provider, err := New(Config{
		BaseURL:        baseURL,
		APIKey:         "secret-key",
		HTTPClient:     client,
		WireAPI:        wireAPI,
		MaxRetries:     maxRetries,
		InitialBackoff: time.Millisecond,
		MaxBackoff:     2 * time.Millisecond,
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	return provider
}

func collectEvents(t *testing.T, stream domain.ModelStream) []domain.ModelEvent {
	t.Helper()

	var events []domain.ModelEvent
	for {
		evt, err := stream.Recv()
		if errors.Is(err, io.EOF) {
			return events
		}
		if err != nil {
			t.Fatalf("Recv: %v", err)
		}
		events = append(events, evt)
	}
}

func assertEventKinds(t *testing.T, events []domain.ModelEvent, want ...domain.ModelEventKind) {
	t.Helper()

	if len(events) != len(want) {
		t.Fatalf("unexpected event count: got=%d want=%d events=%+v", len(events), len(want), events)
	}
	for i, kind := range want {
		if events[i].Kind != kind {
			t.Fatalf("unexpected event kind at %d: got=%s want=%s", i, events[i].Kind, kind)
		}
	}
}

// Regression (REVIEW M6): the Responses wire API silently dropped
// temperature even though the API supports it — the same configuration
// behaved differently across wire APIs.
func TestMarshalResponsesRequestIncludesTemperature(t *testing.T) {
	body, err := marshalResponsesRequest(domain.ModelRequest{
		ModelName:   "gpt-test",
		Temperature: 0.7,
		Messages:    []domain.Message{textMessage(domain.RoleUser, "hi")},
	})
	if err != nil {
		t.Fatalf("marshalResponsesRequest: %v", err)
	}
	var payload map[string]any
	if err := json.Unmarshal(body, &payload); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}
	if payload["temperature"] != 0.7 {
		t.Fatalf("temperature = %v, want 0.7", payload["temperature"])
	}
}

// ResponseFormat wiring (P4): both wire APIs must carry the JSON schema
// constraint in their respective shapes.
func TestMarshalChatCompletionsRequestIncludesResponseFormat(t *testing.T) {
	body, err := marshalChatCompletionsRequest(domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
		ResponseFormat: &domain.ResponseFormat{
			Name:   "memory_extraction",
			Schema: map[string]any{"type": "object"},
			Strict: true,
		},
	})
	if err != nil {
		t.Fatalf("marshalChatCompletionsRequest: %v", err)
	}
	var payload map[string]any
	if err := json.Unmarshal(body, &payload); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}
	rf, ok := payload["response_format"].(map[string]any)
	if !ok {
		t.Fatalf("response_format missing: %v", payload)
	}
	if rf["type"] != "json_schema" {
		t.Fatalf("response_format.type = %v, want json_schema", rf["type"])
	}
	js, ok := rf["json_schema"].(map[string]any)
	if !ok || js["name"] != "memory_extraction" || js["strict"] != true {
		t.Fatalf("json_schema = %v", rf["json_schema"])
	}
}

func TestMarshalResponsesRequestIncludesResponseFormat(t *testing.T) {
	body, err := marshalResponsesRequest(domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
		ResponseFormat: &domain.ResponseFormat{
			Name:   "memory_extraction",
			Schema: map[string]any{"type": "object"},
			Strict: true,
		},
	})
	if err != nil {
		t.Fatalf("marshalResponsesRequest: %v", err)
	}
	var payload map[string]any
	if err := json.Unmarshal(body, &payload); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}
	text, ok := payload["text"].(map[string]any)
	if !ok {
		t.Fatalf("text missing: %v", payload)
	}
	format, ok := text["format"].(map[string]any)
	if !ok || format["type"] != "json_schema" || format["name"] != "memory_extraction" || format["strict"] != true {
		t.Fatalf("text.format = %v", text["format"])
	}
}

func textMessage(role domain.Role, text string) domain.Message {
	return domain.Message{
		ID:        domain.NewMessageID(),
		Role:      role,
		CreatedAt: time.Unix(0, 0).UTC(),
		Parts: []domain.ContentPart{{
			Kind: domain.PartText,
			Text: text,
		}},
	}
}

func assistantMessageWithToolCall(text string, call domain.ToolCall) domain.Message {
	parts := make([]domain.ContentPart, 0, 2)
	if text != "" {
		parts = append(parts, domain.ContentPart{
			Kind: domain.PartText,
			Text: text,
		})
	}
	parts = append(parts, domain.ContentPart{
		Kind:     domain.PartToolCall,
		ToolCall: &call,
	})
	return domain.Message{
		ID:        domain.NewMessageID(),
		Role:      domain.RoleAssistant,
		CreatedAt: time.Unix(0, 0).UTC(),
		Parts:     parts,
	}
}

func toolResultMessageForRequest(result domain.ToolResult) domain.Message {
	return domain.Message{
		ID:        domain.NewMessageID(),
		Role:      domain.RoleAssistant,
		CreatedAt: time.Unix(0, 0).UTC(),
		Parts: []domain.ContentPart{{
			Kind:       domain.PartToolResult,
			ToolResult: &result,
		}},
	}
}

// Regression: a mid-transcript system message (compaction archive marker)
// must not reach the vendor as role=system — GLM rejects it with error 1214
// ("messages 格式有误") because only one leading system message is allowed.
func TestToOpenAIMessagesDowngradesMidTranscriptSystem(t *testing.T) {
	systemPrompt := domain.Message{
		ID: domain.NewMessageID(), Role: domain.RoleSystem, CreatedAt: time.Unix(0, 0).UTC(),
		Parts: []domain.ContentPart{{Kind: domain.PartText, Text: "you are loom"}},
	}
	marker := domain.Message{
		ID: domain.NewMessageID(), Role: domain.RoleSystem, CreatedAt: time.Unix(0, 0).UTC(),
		Parts: []domain.ContentPart{{Kind: domain.PartText, Text: "[earlier messages archived] 71 messages"}},
	}
	user := domain.Message{
		ID: domain.NewMessageID(), Role: domain.RoleUser, CreatedAt: time.Unix(0, 0).UTC(),
		Parts: []domain.ContentPart{{Kind: domain.PartText, Text: "continue"}},
	}

	out, err := toOpenAIMessages([]domain.Message{systemPrompt, marker, user})
	if err != nil {
		t.Fatalf("toOpenAIMessages() error = %v", err)
	}
	if len(out) != 3 {
		t.Fatalf("messages = %d, want 3", len(out))
	}
	if out[0]["role"] != "system" {
		t.Fatalf("head role = %v, want system", out[0]["role"])
	}
	if out[1]["role"] != "user" {
		t.Fatalf("mid system role = %v, want downgraded to user", out[1]["role"])
	}
	if out[1]["content"] != "[earlier messages archived] 71 messages" {
		t.Fatalf("marker content lost: %v", out[1]["content"])
	}

	resp, err := toResponsesInput([]domain.Message{systemPrompt, marker, user})
	if err != nil {
		t.Fatalf("toResponsesInput() error = %v", err)
	}
	if resp[0]["role"] != "system" {
		t.Fatalf("responses head role = %v, want system", resp[0]["role"])
	}
	if resp[1]["role"] != "user" {
		t.Fatalf("responses mid system role = %v, want user", resp[1]["role"])
	}
}

// An output-cap truncation on the responses wire API must NOT surface as
// a stream error: the buffered text survives, usage is accounted, and the
// stream ends with StopMaxOutput so the loop can continue or salvage
// (docs/SUBAGENT_DESIGN.md §12).
func TestResponsesIncompleteMaxOutputYieldsStopMaxOutput(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "event: response.created\n")
		fmt.Fprint(w, "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\",\"status\":\"in_progress\"}}\n\n")
		fmt.Fprint(w, "event: response.output_text.delta\n")
		fmt.Fprint(w, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial findings\"}\n\n")
		fmt.Fprint(w, "event: response.incomplete\n")
		fmt.Fprint(w, "data: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_1\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"usage\":{\"input_tokens\":50,\"output_tokens\":256}}}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	provider := newTestProviderWithWireAPI(t, server.URL+"/v1", server.Client(), 0, WireAPIResponses)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "glm-5.2",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "research")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	for _, evt := range events {
		if evt.Kind == domain.ModelEventStreamError {
			t.Fatalf("max_output truncation surfaced as stream error: %+v", evt)
		}
	}
	assertEventKinds(
		t, events,
		domain.ModelEventResponseStart,
		domain.ModelEventTextStart,
		domain.ModelEventTextDelta,
		domain.ModelEventTextEnd,
		domain.ModelEventUsage,
		domain.ModelEventResponseEnd,
	)
	last := events[len(events)-1]
	if last.StopReason != domain.StopMaxOutput {
		t.Fatalf("final stop = %s, want max_output", last.StopReason)
	}
	var text string
	var usage domain.ModelEvent
	for _, evt := range events {
		text += evt.TextDelta
		if evt.Kind == domain.ModelEventUsage {
			usage = evt
		}
	}
	if text != "partial findings" {
		t.Fatalf("buffered text = %q, want the truncated text preserved", text)
	}
	if usage.InputTokens != 50 || usage.OutputTokens != 256 {
		t.Fatalf("usage = %+v, want 50/256 accounted", usage)
	}
}

// Non-output-cap incompletions keep the error path.
func TestResponsesIncompleteOtherReasonStillFails(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "event: response.created\n")
		fmt.Fprint(w, "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\",\"status\":\"in_progress\"}}\n\n")
		fmt.Fprint(w, "event: response.incomplete\n")
		fmt.Fprint(w, "data: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"resp_1\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"}}}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	provider := newTestProviderWithWireAPI(t, server.URL+"/v1", server.Client(), 0, WireAPIResponses)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "glm-5.2",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "research")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	var sawStreamError bool
	for _, evt := range events {
		if evt.Kind == domain.ModelEventStreamError {
			sawStreamError = true
		}
	}
	if !sawStreamError {
		t.Fatalf("content_filter incompletion must surface as a stream error: %+v", events)
	}
}

func TestChatUserContentWithImage(t *testing.T) {
	msg := domain.Message{
		Role: domain.RoleUser,
		Parts: []domain.ContentPart{
			{Kind: domain.PartText, Text: "what is this?"},
			{Kind: domain.PartImage, Image: &domain.ImageContent{MediaType: "image/png", Data: "aGVsbG8="}},
		},
	}
	content, err := chatUserContent(msg)
	if err != nil {
		t.Fatalf("chatUserContent() error = %v", err)
	}
	parts, ok := content.([]map[string]any)
	if !ok {
		t.Fatalf("content type = %T, want []map[string]any", content)
	}
	if len(parts) != 2 || parts[0]["type"] != "text" || parts[1]["type"] != "image_url" {
		t.Fatalf("parts = %+v", parts)
	}
	url, _ := parts[1]["image_url"].(map[string]any)["url"].(string)
	if url != "data:image/png;base64,aGVsbG8=" {
		t.Fatalf("image url = %q", url)
	}

	// Pure-text messages keep the legacy string form.
	textContent, err := chatUserContent(domain.Message{Role: domain.RoleUser, Parts: []domain.ContentPart{{Kind: domain.PartText, Text: "hi"}}})
	if err != nil {
		t.Fatalf("chatUserContent() error = %v", err)
	}
	if s, ok := textContent.(string); !ok || s != "hi" {
		t.Fatalf("text content = %v (%T), want string", textContent, textContent)
	}
}

func TestToolResultImageMessageRehomesImages(t *testing.T) {
	plain := domain.ToolResult{Content: []domain.ContentPart{{Kind: domain.PartText, Text: "ok"}}}
	if got := toolResultImageMessage(plain); got != nil {
		t.Fatalf("toolResultImageMessage(text-only) = %v, want nil", got)
	}

	withImage := domain.ToolResult{Content: []domain.ContentPart{
		{Kind: domain.PartText, Text: "image: shot.png"},
		{Kind: domain.PartImage, Image: &domain.ImageContent{MediaType: "image/jpeg", Data: "anBlZw=="}},
	}}
	msg := toolResultImageMessage(withImage)
	if msg == nil {
		t.Fatal("toolResultImageMessage() = nil, want user message")
	}
	if msg["role"] != "user" {
		t.Fatalf("role = %v, want user", msg["role"])
	}
	parts, _ := msg["content"].([]map[string]any)
	if len(parts) != 2 || parts[0]["type"] != "text" || parts[1]["type"] != "image_url" {
		t.Fatalf("parts = %+v", parts)
	}
}

func TestChatToolResultImagesFollowAllPairedResults(t *testing.T) {
	t.Parallel()

	view := domain.ToolCall{ID: domain.NewToolCallID(), Name: "view_image", Arguments: json.RawMessage(`{"path":"view.png"}`)}
	other := domain.ToolCall{ID: domain.NewToolCallID(), Name: "read_file", Arguments: json.RawMessage(`{"path":"notes.txt"}`)}
	img := domain.ImageContent{MediaType: "image/png", Data: "c3ludGhldGljIHBpeGVscw=="}
	viewed := domain.ToolResult{CallID: view.ID, Status: domain.ToolStatusSuccess, Content: []domain.ContentPart{
		{Kind: domain.PartText, Text: "view.png is available"},
		{Kind: domain.PartImage, Image: &img},
	}}
	notes := domain.ToolResult{CallID: other.ID, Status: domain.ToolStatusSuccess, Content: []domain.ContentPart{
		{Kind: domain.PartText, Text: "notes are available"},
	}}
	messages := []domain.Message{
		{Role: domain.RoleAssistant, Parts: []domain.ContentPart{
			{Kind: domain.PartToolCall, ToolCall: &view},
			{Kind: domain.PartToolCall, ToolCall: &other},
		}},
		{Role: domain.RoleAssistant, Parts: []domain.ContentPart{{Kind: domain.PartToolResult, ToolResult: &viewed}}},
		{Role: domain.RoleAssistant, Parts: []domain.ContentPart{{Kind: domain.PartToolResult, ToolResult: &notes}}},
		{Role: domain.RoleUser, Parts: []domain.ContentPart{{Kind: domain.PartText, Text: "Continue."}}},
	}
	wire, err := toOpenAIMessages(messages)
	if err != nil {
		t.Fatal(err)
	}
	wantRoles := []string{"assistant", "tool", "tool", "user", "user"}
	if len(wire) != len(wantRoles) {
		t.Fatalf("got %d messages, want %d", len(wire), len(wantRoles))
	}
	for i, role := range wantRoles {
		if got := wire[i]["role"]; got != role {
			t.Errorf("message %d role = %v, want %s", i, got, role)
		}
	}
	for i, result := range []domain.ToolResult{viewed, notes} {
		msg := wire[i+1]
		if msg["tool_call_id"] != result.CallID.String() || msg["content"] != result.Content[0].Text {
			t.Errorf("tool result %d does not contain just the matching call ID and original text", i)
		}
	}
	body, err := marshalChatCompletionsRequest(domain.ModelRequest{Messages: messages})
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Count(string(body), img.Data); got != 1 || !strings.Contains(string(body), "data:image/png;base64,"+img.Data) {
		t.Errorf("image payload occurs %d times, want one image URL and no copy in text", got)
	}
}

func TestResponseFunctionCallOutputWithImage(t *testing.T) {
	result := domain.ToolResult{Content: []domain.ContentPart{
		{Kind: domain.PartText, Text: "image: shot.png"},
		{Kind: domain.PartImage, Image: &domain.ImageContent{MediaType: "image/png", Data: "cG5n"}},
	}}
	out := responseFunctionCallOutput(result)
	parts, ok := out.([]map[string]any)
	if !ok {
		t.Fatalf("output type = %T, want []map[string]any", out)
	}
	if len(parts) != 2 || parts[0]["type"] != "input_text" || parts[1]["type"] != "input_image" {
		t.Fatalf("parts = %+v", parts)
	}
	if parts[1]["image_url"] != "data:image/png;base64,cG5n" {
		t.Fatalf("image_url = %v", parts[1]["image_url"])
	}

	textOnly := responseFunctionCallOutput(domain.ToolResult{Content: []domain.ContentPart{{Kind: domain.PartText, Text: "ok"}}})
	if s, ok := textOnly.(string); !ok || s != "ok" {
		t.Fatalf("text-only output = %v (%T), want string", textOnly, textOnly)
	}

	result.Status = domain.ToolStatusError
	result.Error = &domain.ToolError{Code: "unavailable", Message: "image could not be loaded"}
	failed := responseFunctionCallOutput(result)
	if s, ok := failed.(string); !ok || !strings.Contains(s, result.Error.Message) || strings.Contains(s, "cG5n") {
		t.Error("failed image result must preserve the error envelope, not emit a successful-looking image output")
	}
}

func TestResponseUserImageItem(t *testing.T) {
	msg := domain.Message{
		Role: domain.RoleUser,
		Parts: []domain.ContentPart{
			{Kind: domain.PartText, Text: "see"},
			{Kind: domain.PartImage, Image: &domain.ImageContent{MediaType: "image/gif", Data: "Z2lm"}},
		},
	}
	item, err := responseUserImageItem(domain.RoleUser, msg)
	if err != nil {
		t.Fatalf("responseUserImageItem() error = %v", err)
	}
	if item["type"] != "message" || item["role"] != "user" {
		t.Fatalf("item = %+v", item)
	}
	parts, _ := item["content"].([]map[string]any)
	if len(parts) != 2 || parts[0]["type"] != "input_text" || parts[1]["type"] != "input_image" {
		t.Fatalf("parts = %+v", parts)
	}
}

type flakyRoundTripper struct {
	base  http.RoundTripper
	fail  int32
	calls atomic.Int32
}

func (rt *flakyRoundTripper) RoundTrip(req *http.Request) (*http.Response, error) {
	call := rt.calls.Add(1)
	if call <= rt.fail {
		return nil, errors.New("synthetic dial error")
	}
	return rt.base.RoundTrip(req)
}

func TestProviderStreamReportsCachedInputTokens(t *testing.T) {
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done\"}}]}\n\n")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n")
		fmt.Fprint(w, "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":3,\"prompt_tokens_details\":{\"cached_tokens\":64}}}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	provider := newTestProvider(t, server, server.Client(), 0)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()
	var usage *domain.ModelEvent
	for {
		evt, err := stream.Recv()
		if err != nil {
			break
		}
		if evt.Kind == domain.ModelEventUsage {
			e := evt
			usage = &e
		}
	}
	if usage == nil {
		t.Fatal("usage event missing")
	}
	if usage.InputTokens != 100 || usage.CachedInputTokens != 64 {
		t.Fatalf("usage = %+v, want input=100 cached=64", usage)
	}
	// prompt_tokens is already cache-inclusive, so it is the exact
	// context-window footprint of the request.
	if usage.ContextTokens != 100 {
		t.Fatalf("ContextTokens = %d, want 100 (prompt_tokens)", usage.ContextTokens)
	}
}

func TestIsTransientProviderError(t *testing.T) {
	t.Parallel()

	cases := []struct {
		name    string
		code    string
		message string
		want    bool
	}{
		{"scheduler unavailable message", "", "Scheduler unavailable", true},
		{"internal code", "internal", "Scheduler unavailable", true},
		{"server error code", "server_error", "the server had an error", true},
		{"overloaded message", "", "The model is overloaded right now", true},
		{"rate limit message", "", "Rate limit reached, please try again later", true},
		{"timeout message", "", "upstream request timed out", true},
		{"case-insensitive code", "INTERNAL_ERROR", "boom", true},
		{"quota exhaustion wins over transient hint", "", "quota exhausted, try again after topping up", false},
		{"invalid request", "invalid_request_error", "messages: unexpected role", false},
		{"auth failure", "", "invalid api key provided", false},
		{"context overflow stays non-retryable", "", "maximum context length exceeded", false},
		{"unknown code and message", "weird_code", "something strange happened", false},
		{"empty frame", "", "", false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := isTransientProviderError(tc.code, tc.message); got != tc.want {
				t.Fatalf("isTransientProviderError(%q, %q) = %v, want %v", tc.code, tc.message, got, tc.want)
			}
		})
	}
}

// Regression: a response.failed frame carrying a transient server-side
// failure ("Scheduler unavailable") used to surface as a non-retryable
// stream error, killing the whole run on a recoverable capacity hiccup.
func TestStreamResponsesTransientFailureFrameIsRetryable(t *testing.T) {
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "event: response.failed\ndata: {\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"internal\",\"message\":\"Scheduler unavailable\"}}}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	provider := newTestProviderWithWireAPI(t, server.URL+"/v1", server.Client(), 0, WireAPIResponses)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	assertEventKinds(t, events, domain.ModelEventStreamError, domain.ModelEventResponseEnd)
	if got := events[0].Error; got != "Scheduler unavailable" {
		t.Fatalf("stream error = %q, want the provider message", got)
	}
	if !events[0].Retryable {
		t.Fatalf("transient failure frame must be retryable: %+v", events[0])
	}
	if got := events[1].StopReason; got != domain.StopProviderError {
		t.Fatalf("stop = %q, want provider_error", got)
	}
}

func TestClassifyStreamError(t *testing.T) {
	t.Parallel()

	cases := []struct {
		name      string
		code      string
		message   string
		wantCode  domain.ErrorCode
		wantRetry bool
	}{
		{"rate limit code", "rate_limit_exceeded", "slow down", domain.ErrRateLimited, true},
		{"per-minute window in Chinese", "rate_limit_exceeded", "每分钟请求次数超过限制", domain.ErrRateLimited, true},
		{"gateway concurrency window", "request_rate_limited", "Too many concurrent responses create requests; global concurrency limit reached (96/96)", domain.ErrRateLimited, true},
		{"rate limit message without code", "", "Rate limit reached, please try again later", domain.ErrRateLimited, true},
		{"scheduler capacity stays unavailable", "", "Scheduler unavailable", domain.ErrUnavailable, true},
		{"internal code stays unavailable", "internal", "boom", domain.ErrUnavailable, true},
		{"quota exhaustion stays terminal", "", "quota exhausted, try again after topping up", "", false},
		{"invalid request stays terminal", "invalid_request_error", "messages: unexpected role", "", false},
		{"unknown frame stays terminal", "weird_code", "something strange happened", "", false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			code, retryable := classifyStreamError(tc.code, tc.message)
			if code != tc.wantCode || retryable != tc.wantRetry {
				t.Fatalf("classifyStreamError(%q, %q) = (%q, %v), want (%q, %v)",
					tc.code, tc.message, code, retryable, tc.wantCode, tc.wantRetry)
			}
		})
	}
}

// Regression: an in-band rate-limit frame (a compatible gateway rejecting
// with HTTP 200 + a response.failed frame) must surface as rate_limited so
// the agent loop waits out the per-minute window instead of treating it as
// generic unavailability.
func TestStreamResponsesRateLimitFrameIsClassified(t *testing.T) {
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "event: response.failed\ndata: {\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"每分钟请求次数超过限制\"}}}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	provider := newTestProviderWithWireAPI(t, server.URL+"/v1", server.Client(), 0, WireAPIResponses)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	assertEventKinds(t, events, domain.ModelEventStreamError, domain.ModelEventResponseEnd)
	if !events[0].Retryable {
		t.Fatalf("rate-limit frame must be retryable: %+v", events[0])
	}
	if events[0].ErrorCode != domain.ErrRateLimited {
		t.Fatalf("ErrorCode = %q, want %q", events[0].ErrorCode, domain.ErrRateLimited)
	}
}

// A request-shaped failure frame (auth, invalid input, quota) must stay
// non-retryable so the loop surfaces it instead of burning retry budget.
func TestStreamResponsesNonTransientFailureFrameStaysTerminal(t *testing.T) {
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "event: error\ndata: {\"type\":\"error\",\"error\":{\"code\":\"invalid_api_key\",\"message\":\"invalid api key provided\"}}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	provider := newTestProviderWithWireAPI(t, server.URL+"/v1", server.Client(), 0, WireAPIResponses)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	assertEventKinds(t, events, domain.ModelEventStreamError, domain.ModelEventResponseEnd)
	if got := events[0].Error; got != "invalid api key provided" {
		t.Fatalf("stream error = %q, want the provider message", got)
	}
	if events[0].Retryable {
		t.Fatalf("invalid api key must stay non-retryable: %+v", events[0])
	}
}

// Some compatible gateways report failures as an in-band error frame on the
// chat-completions wire (HTTP 200, then {"error": {...}}): it must surface as
// a classified stream error — not be silently dropped until EOF.
func TestStreamChatCompletionsInBandErrorFrame(t *testing.T) {
	t.Parallel()

	cases := []struct {
		name          string
		frame         string
		wantMessage   string
		wantRetryable bool
	}{
		{
			name:          "transient scheduler capacity",
			frame:         "{\"error\":{\"code\":\"scheduler_unavailable\",\"message\":\"Scheduler unavailable\"}}",
			wantMessage:   "Scheduler unavailable",
			wantRetryable: true,
		},
		{
			name:          "non-transient invalid request",
			frame:         "{\"error\":{\"code\":\"invalid_request_error\",\"message\":\"invalid model name\"}}",
			wantMessage:   "invalid model name",
			wantRetryable: false,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "text/event-stream")
				fmt.Fprintf(w, "data: %s\n\n", tc.frame)
				fmt.Fprint(w, "data: [DONE]\n\n")
			}))
			defer server.Close()

			provider := newTestProvider(t, server, server.Client(), 0)
			stream, err := provider.Stream(context.Background(), domain.ModelRequest{
				ModelName: "gpt-test",
				Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
			})
			if err != nil {
				t.Fatalf("Stream: %v", err)
			}
			defer stream.Close()

			events := collectEvents(t, stream)
			assertEventKinds(
				t, events,
				domain.ModelEventResponseStart,
				domain.ModelEventStreamError,
				domain.ModelEventResponseEnd,
			)
			if got := events[1].Error; got != tc.wantMessage {
				t.Fatalf("stream error = %q, want %q", got, tc.wantMessage)
			}
			if events[1].Retryable != tc.wantRetryable {
				t.Fatalf("retryable = %v, want %v", events[1].Retryable, tc.wantRetryable)
			}
			if got := events[2].StopReason; got != domain.StopProviderError {
				t.Fatalf("stop = %q, want provider_error", got)
			}
		})
	}
}

// A trailing error frame after finish_reason must not poison an already
// completed (and paid-for) generation — the reply finishes gracefully.
func TestStreamChatCompletionsIgnoresErrorFrameAfterFinishReason(t *testing.T) {
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"done\"}}]}\n\n")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n")
		fmt.Fprint(w, "data: {\"error\":{\"code\":\"internal\",\"message\":\"Scheduler unavailable\"}}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	provider := newTestProvider(t, server, server.Client(), 0)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	for _, evt := range events {
		if evt.Kind == domain.ModelEventStreamError {
			t.Fatalf("trailing error frame poisoned a completed generation: %+v", evt)
		}
	}
	assertEventKinds(
		t, events,
		domain.ModelEventResponseStart,
		domain.ModelEventTextStart,
		domain.ModelEventTextDelta,
		domain.ModelEventTextEnd,
		domain.ModelEventResponseEnd,
	)
	if got := events[4].StopReason; got != domain.StopEndTurn {
		t.Fatalf("stop = %q, want end_turn", got)
	}
}

// The responses "error" event carries code/message at the envelope top level
// (no nested error object); classification must still see them.
func TestStreamResponsesTopLevelErrorEventIsClassified(t *testing.T) {
	t.Parallel()

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "event: error\ndata: {\"type\":\"error\",\"code\":\"server_error\",\"message\":\"backend capacity full\"}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer server.Close()

	provider := newTestProviderWithWireAPI(t, server.URL+"/v1", server.Client(), 0, WireAPIResponses)
	stream, err := provider.Stream(context.Background(), domain.ModelRequest{
		ModelName: "gpt-test",
		Messages:  []domain.Message{textMessage(domain.RoleUser, "hi")},
	})
	if err != nil {
		t.Fatalf("Stream: %v", err)
	}
	defer stream.Close()

	events := collectEvents(t, stream)
	assertEventKinds(t, events, domain.ModelEventStreamError, domain.ModelEventResponseEnd)
	if got := events[0].Error; got != "backend capacity full" {
		t.Fatalf("stream error = %q, want the top-level message", got)
	}
	if !events[0].Retryable {
		t.Fatalf("server_error capacity failure must be retryable: %+v", events[0])
	}
}
