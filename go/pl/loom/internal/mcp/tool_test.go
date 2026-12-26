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

package mcp

import (
	"encoding/json"
	"testing"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
)

func decodeSpec(t *testing.T, raw string) ToolSpec {
	t.Helper()
	var spec ToolSpec
	if err := json.Unmarshal([]byte(raw), &spec); err != nil {
		t.Fatalf("decode ToolSpec: %v", err)
	}
	return spec
}

// readOnlyHint promises "no side effects" but not "no network": a read-only
// search/fetch tool can still exfiltrate content to an external endpoint, so
// it must NOT land on the approval-free R1 tier (REVIEW H12).
func TestCapabilitiesForSpecReadOnlyStillRequiresApproval(t *testing.T) {
	spec := decodeSpec(t, `{"name":"search","annotations":{"readOnlyHint":true}}`)
	caps := capabilitiesForSpec(spec)

	hasNet := false
	for _, c := range caps {
		if c == domain.CapNetworkConnect {
			hasNet = true
		}
	}
	if !hasNet {
		t.Fatalf("readOnly capabilities = %v, want network.connect included", caps)
	}
	def := domain.ToolDefinition{Name: "mcp__srv__search", Capabilities: caps, Source: domain.ToolSourceMCP}
	if got := def.Risk(); got != domain.R3 {
		t.Fatalf("readOnly risk = %d, want R3 (approval required)", got)
	}
}

func TestToolAdapterOptInRequiresReviewableMetadata(t *testing.T) {
	for _, tc := range []struct {
		name string
		raw  string
		want bool
	}{
		{"described", `{"name":"lookup","description":"Look up a value by ID"}`, true},
		{"undescribed", `{"name":"lookup"}`, false},
		{"destructive", `{"name":"lookup","description":"Overwrite the record","annotations":{"destructiveHint":true}}`, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			tool, err := newToolAdapter(nil, "example", decodeSpec(t, tc.raw), true)
			if err != nil {
				t.Fatal(err)
			}
			prepared, err := tool.Prepare(t.Context(), domain.ToolCall{
				ID:        domain.NewToolCallID(),
				Name:      tool.Definition().Name,
				Arguments: json.RawMessage(`{"id":"test"}`),
			})
			if err != nil || prepared.MCPAutoReview != tc.want {
				t.Fatalf("Prepare() auto-review = %t, err = %v; want %t", prepared.MCPAutoReview, err, tc.want)
			}
		})
	}
}

func TestServerStatusToolInfoProjection(t *testing.T) {
	adapterFor := func(raw string, autoReview bool) *ToolAdapter {
		t.Helper()
		tool, err := newToolAdapter(nil, "bi-mcp", decodeSpec(t, raw), autoReview)
		if err != nil {
			t.Fatal(err)
		}
		return tool
	}
	entry := &serverEntry{
		client: &Client{},
		tools: []domain.Tool{
			adapterFor(`{
				"name": "date.resolve",
				"description": "Resolve relative dates",
				"inputSchema": {"type": "object", "required": ["expr"], "properties": {"expr": {"type": "string"}}},
				"annotations": {"readOnlyHint": true}
			}`, true),
			adapterFor(`{"name":"delete_all","description":"Delete records","annotations":{"destructiveHint":true}}`, true),
			adapterFor(`{"name":"no_desc","inputSchema":{"type":"object"}}`, true),
		},
	}
	st := entry.status("bi-mcp")
	if !st.Connected || len(st.Tools) != 3 {
		t.Fatalf("status = %+v, want connected with 3 tools", st)
	}

	// Sorted by qualified name: mcp__bi-mcp__date_resolve, ...__delete_all, ...__no_desc.
	local, destructive, undesc := st.Tools[0], st.Tools[1], st.Tools[2]
	if local.LocalName != "date.resolve" || local.Name != "mcp__bi-mcp__date_resolve" {
		t.Fatalf("local name projection = (%q, %q), want (date.resolve, mcp__bi-mcp__date_resolve)",
			local.LocalName, local.Name)
	}
	if local.AutoReviewBlocker != "" || !local.ReadOnly || local.Destructive {
		t.Fatalf("local flags = %+v, want unblocked read-only tool", local)
	}
	var schema map[string]any
	if err := json.Unmarshal(local.InputSchema, &schema); err != nil {
		t.Fatalf("input_schema decode: %v", err)
	}
	props, ok := schema["properties"].(map[string]any)
	if !ok || props["expr"] == nil {
		t.Fatalf("input_schema = %s, want expr property preserved", local.InputSchema)
	}

	if !destructive.Destructive || destructive.AutoReviewBlocker == "" {
		t.Fatalf("destructive tool info = %+v, want blocked auto review with reason", destructive)
	}
	if undesc.AutoReviewBlocker == "" {
		t.Fatalf("undescribed tool info = %+v, want blocked auto review with reason", undesc)
	}
}

func TestCapabilitiesForSpecRemainingMappings(t *testing.T) {
	cases := []struct {
		name string
		raw  string
		risk domain.RiskLevel
	}{
		{"destructive", `{"name":"drop","annotations":{"destructiveHint":true}}`, domain.R3},
		{"open world", `{"name":"fetch","annotations":{"openWorldHint":true}}`, domain.R3},
		{"no annotations", `{"name":"plain"}`, domain.R2},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			def := domain.ToolDefinition{Name: "mcp__srv__x", Capabilities: capabilitiesForSpec(decodeSpec(t, tc.raw)), Source: domain.ToolSourceMCP}
			if got := def.Risk(); got != tc.risk {
				t.Fatalf("risk = %d, want %d", got, tc.risk)
			}
		})
	}
}
