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
// Created: 2026/09/05

// Package wireutil holds the provider-neutral wire helpers shared by the
// anthropic and openai providers (REVIEW R5): SSE stream bootstrap,
// tool-result rendering, input-schema decoding, and read-error
// classification. Wire-protocol semantics (event mapping, role
// normalization, stop reasons) stay in the providers.
package wireutil

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"time"

	"golang.org/x/net/http2"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/model/httpc"
	"github.com/liubang/playground/go/pl/loom/internal/model/stream"
)

// NewHTTPClient builds the shared retrying HTTP client, prefixing config
// errors with the provider name.
func NewHTTPClient(provider string, cfg httpc.Config) (*httpc.Client, error) {
	client, err := httpc.New(cfg)
	if err != nil {
		return nil, fmt.Errorf("%s provider: %w", provider, err)
	}
	return client, nil
}

// StreamHeaders returns the shared SSE request headers; authentication is
// provider-specific and set by the caller.
func StreamHeaders() http.Header {
	return http.Header{
		"Content-Type":  {"application/json"},
		"Accept":        {"text/event-stream"},
		"Cache-Control": {"no-cache"},
	}
}

// Establishment-phase transport defaults for NewStreamingHTTPClient.
// They bound dial/TLS and — via responseHeaderTimeout — the wait for
// response headers; everything after the headers is the stream's own
// liveness domain (stream.Options), where fixed timeouts cannot express
// "no progress" semantics.
const (
	defaultDialTimeout         = 10 * time.Second
	defaultTLSHandshakeTimeout = 10 * time.Second
	// HTTP/2 keepalive: with no frames for ReadIdleTimeout the transport
	// pings the peer and tears the connection down unless the ACK lands
	// within PingTimeout — a half-open connection through an LB (peer
	// gone, TCP still ESTABLISHED) fails fast instead of wedging reads.
	defaultH2ReadIdleTimeout = 30 * time.Second
	defaultH2PingTimeout     = 15 * time.Second
)

// NewStreamingHTTPClient builds the dedicated HTTP client for streaming
// model calls. It deliberately sets no Client.Timeout — that would clip
// legitimately long streams — and instead bounds every phase that can
// wedge silently: dial, TLS handshake, the wait for response headers
// (responseHeaderTimeout; 0 disables), and half-open HTTP/2 connections.
// The returned client is safe to share across a provider's instances.
func NewStreamingHTTPClient(responseHeaderTimeout time.Duration) *http.Client {
	transport := &http.Transport{
		Proxy: http.ProxyFromEnvironment,
		DialContext: (&net.Dialer{
			Timeout:   defaultDialTimeout,
			KeepAlive: 30 * time.Second,
		}).DialContext,
		TLSHandshakeTimeout:   defaultTLSHandshakeTimeout,
		ResponseHeaderTimeout: responseHeaderTimeout,
		MaxIdleConns:          16,
		IdleConnTimeout:       90 * time.Second,
	}
	// ConfigureTransports registers x/net's HTTP/2 handler, which —
	// unlike the stdlib's implicit h2 — exposes keepalive pings. Setting
	// TLSNextProto disables the stdlib's automatic h2, so
	// ForceAttemptHTTP2 stays off; the error is only reachable for an
	// already-configured transport, impossible for this fresh one.
	if h2, err := http2.ConfigureTransports(transport); err == nil {
		h2.ReadIdleTimeout = defaultH2ReadIdleTimeout
		h2.PingTimeout = defaultH2PingTimeout
	}
	return &http.Client{Transport: transport}
}

// StartStream posts one streaming request and launches the shared pump
// runner with the given liveness bounds. provider is the error/log
// prefix ("anthropic", "openai").
func StartStream(ctx context.Context, client *httpc.Client, endpoint string, body []byte, headers http.Header, provider string, pump stream.Pump, opts stream.Options) (domain.ModelStream, error) {
	resp, err := client.Post(ctx, endpoint, body, headers)
	if err != nil {
		// Classify the failure (rate limit / permission / transient) so the
		// agent loop can wait out retryable ones instead of killing the run.
		return nil, httpc.ToDomainError(provider+" provider", err)
	}
	if err := httpc.RequireEventStream(resp); err != nil {
		_ = resp.Body.Close()
		return nil, fmt.Errorf("%s provider: %w", provider, err)
	}
	return stream.StartWithOptions(ctx, resp.Body, pump, opts), nil
}

// MessageText concatenates the text parts of a message; any non-text part
// is a protocol error for callers that use it.
func MessageText(provider string, msg domain.Message) (string, error) {
	var b strings.Builder
	for _, part := range msg.Parts {
		if part.Kind != domain.PartText {
			return "", fmt.Errorf("%s provider: role %q only supports text parts", provider, msg.Role)
		}
		b.WriteString(part.Text)
	}
	return b.String(), nil
}

// ToolInputSchema decodes a tool's input schema for the wire; an empty
// schema defaults to an unconstrained object.
func ToolInputSchema(provider string, def domain.ToolDefinition) (any, error) {
	if len(def.InputSchema) == 0 {
		return map[string]any{"type": "object"}, nil
	}
	var schema any
	if err := json.Unmarshal(def.InputSchema, &schema); err != nil {
		return nil, fmt.Errorf("%s provider: decode tool schema for %q: %w", provider, def.Name, err)
	}
	return schema, nil
}

// ToolResultHasImages reports whether a tool result carries image parts;
// wires that accept image blocks render them separately.
func ToolResultHasImages(result domain.ToolResult) bool {
	for _, part := range result.Content {
		if part.Kind == domain.PartImage {
			return true
		}
	}
	return false
}

// ToolResultText renders only the textual view of a tool result: an error
// envelope, concatenated text, or status and metadata if there is no text.
// Never marshal the content slice here: providers transport image parts in
// their image fields, and artifact references stay in the canonical result.
func ToolResultText(result domain.ToolResult) string {
	if result.Error != nil {
		envelope := map[string]any{"status": result.Status, "error": result.Error}
		if result.Error.Code == domain.ToolErrorProcessExit {
			// A captured exit is an error with useful structured diagnostics.
			// Keep refs/images out of the error envelope just as for success.
			for _, part := range result.Content {
				if part.Kind != domain.PartText || part.Text == "" {
					continue
				}
				if json.Valid([]byte(part.Text)) {
					envelope["output"] = json.RawMessage(part.Text)
				} else {
					// The ingestion cap can truncate a structured result into
					// an excerpt. Preserve that bounded text instead of losing it.
					envelope["output"] = part.Text
				}
				break
			}
		}
		payload, err := json.Marshal(envelope)
		if err == nil {
			return string(payload)
		}
		return result.Error.Message
	}

	var text strings.Builder
	for _, part := range result.Content {
		if part.Kind == domain.PartText {
			text.WriteString(part.Text)
		}
	}
	if text.Len() > 0 {
		return text.String()
	}

	payload, err := json.Marshal(map[string]any{
		"status": result.Status,
		"meta":   result.Metadata,
	})
	if err == nil {
		return string(payload)
	}
	return string(result.Status)
}

// EmitStreamFailure terminates the canonical event stream on a failure:
// any provider-open blocks are closed defensively (closeOpen, may be nil),
// then the StreamError + ResponseEnd pair is emitted. code is the
// provider's classification of the failure (domain.ErrRateLimited, ...) —
// empty leaves a retryable error unclassified (the aggregator falls back
// to ErrUnavailable).
func EmitStreamFailure(emit stream.Emitter, err error, stop domain.StopReason, code domain.ErrorCode, retryable bool, closeOpen func()) {
	if closeOpen != nil {
		closeOpen()
	}
	emit(domain.ModelEvent{Kind: domain.ModelEventStreamError, Error: err.Error(), Retryable: retryable, ErrorCode: code})
	emit(domain.ModelEvent{Kind: domain.ModelEventResponseEnd, StopReason: stop})
}

// FinishReadError routes a terminal read error from an SSE pump:
//   - context cancellation reports StopCancelled (non-retryable);
//   - io.EOF goes to handleEOF first — a gateway may close the connection
//     right after the terminal event instead of sending the sentinel, and a
//     completed generation must not turn into a failure; unclaimed EOFs are
//     transient "stream closed before <terminal>" errors;
//   - anything else is a transient "stream read failed" error.
//
// Each case is handed to finish, which providers bind to their own
// close-and-emit failure finisher (see EmitStreamFailure).
func FinishReadError(ctx context.Context, err error, provider, terminal string,
	handleEOF func() bool,
	finish func(err error, stop domain.StopReason, retryable bool),
) {
	switch {
	case ctx.Err() != nil:
		finish(ctx.Err(), domain.StopCancelled, false)
	case errors.Is(err, io.EOF):
		if handleEOF != nil && handleEOF() {
			return
		}
		finish(fmt.Errorf("%s provider: stream closed before %s", provider, terminal), domain.StopProviderError, true)
	default:
		finish(fmt.Errorf("%s provider: stream read failed: %w", provider, err), domain.StopProviderError, true)
	}
}
