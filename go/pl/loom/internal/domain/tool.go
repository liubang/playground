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

package domain

import (
	"encoding/json"
	"fmt"
	"time"
)

// Capability represents a permission capability required by a tool.
type Capability string

const (
	CapFSRead          Capability = "fs.read"
	CapFSWrite         Capability = "fs.write"
	CapFSDelete        Capability = "fs.delete"
	CapProcessExec     Capability = "process.exec"
	CapProcessBg       Capability = "process.background"
	CapProcessInteract Capability = "process.interactive"
	CapNetworkConnect  Capability = "network.connect"
	CapGitRead         Capability = "git.read"
	CapGitWrite        Capability = "git.write"
	CapGitRemoteWrite  Capability = "git.remote_write"
	CapSecretUse       Capability = "secret.use"
	CapWorkspaceOut    Capability = "workspace.outside"
	CapAgentDelegate   Capability = "agent.delegate"
	// CapUserInteract marks tools whose purpose is asking the user (never
	// a side effect on the workspace); without it such tools would fall
	// into the R2 default and absurdly require approval to ask a question.
	CapUserInteract Capability = "user.interact"
)

// ToolSource identifies where a tool originates.
type ToolSource string

const (
	ToolSourceBuiltin  ToolSource = "builtin"
	ToolSourceMCP      ToolSource = "mcp"
	ToolSourceSubAgent ToolSource = "subagent"
)

// RiskLevel classifies the risk of a tool operation.
type RiskLevel int

const (
	R0 RiskLevel = iota // pure computation
	R1                  // workspace read + git read
	R2                  // workspace write, normal build/test
	R3                  // delete, outside workspace, network write, interactive
	R4                  // remote git write, deploy, credential, irreversible
)

// ToolStatus represents the result status of a tool execution.
type ToolStatus string

const (
	ToolStatusSuccess   ToolStatus = "success"
	ToolStatusError     ToolStatus = "error"
	ToolStatusTimeout   ToolStatus = "timeout"
	ToolStatusCancelled ToolStatus = "cancelled"
)

// ToolDefinition describes a tool's schema and metadata. Output contracts
// are deliberately NOT part of the definition (P1-9): no code validates
// results against an output schema and no provider serializes one to the
// model, so an OutputSchema field would be dead JSON. Result shapes live in
// each tool's own Go types, and the Description carries anything the model
// must know to parse a result.
type ToolDefinition struct {
	Name         string          `json:"name"`
	Description  string          `json:"description"`
	InputSchema  json.RawMessage `json:"input_schema"`
	Capabilities []Capability    `json:"capabilities"`
	Source       ToolSource      `json:"source"`
}

// Validate checks the tool definition.
func (d ToolDefinition) Validate() error {
	if d.Name == "" {
		return fmt.Errorf("tool name required")
	}
	if !json.Valid(d.InputSchema) {
		return fmt.Errorf("invalid input_schema JSON")
	}
	// Fail loud on capabilities that have no risk mapping: a new
	// Capability forgotten in capabilityRiskTable would otherwise default
	// to an arbitrary level silently (REVIEW N3). Every registry
	// registration runs Validate, so the miss surfaces at startup, and
	// MCP/config tool definitions with a stray capability are rejected
	// instead of silently graded.
	for _, cap := range d.Capabilities {
		if _, ok := capabilityRiskTable[cap]; !ok {
			return fmt.Errorf("capability %q has no risk mapping; add it to capabilityRiskTable in domain/tool.go", cap)
		}
	}
	return nil
}

// Risk returns the maximum risk level across capabilities.
func (d ToolDefinition) Risk() RiskLevel {
	max := R0
	for _, cap := range d.Capabilities {
		if r := capabilityRisk(cap); r > max {
			max = r
		}
	}
	return max
}

// capabilityRiskTable is the single source of truth mapping every known
// capability to its risk level. Validate rejects capabilities missing
// from this table, and capabilityRisk panics on them as a defensive
// path — the two cannot drift apart.
var capabilityRiskTable = map[Capability]RiskLevel{
	CapUserInteract:    R0,
	CapFSRead:          R1,
	CapGitRead:         R1,
	CapFSWrite:         R2,
	CapProcessExec:     R2,
	CapFSDelete:        R3,
	CapWorkspaceOut:    R3,
	CapNetworkConnect:  R3,
	CapProcessBg:       R3,
	CapProcessInteract: R3,
	CapGitRemoteWrite:  R4,
	CapSecretUse:       R4,
	CapAgentDelegate:   R4,
}

func capabilityRisk(c Capability) RiskLevel {
	if r, ok := capabilityRiskTable[c]; ok {
		return r
	}
	panic("capability " + string(c) + " has no risk mapping; add it to capabilityRiskTable in domain/tool.go")
}

// ToolCall represents a model's invocation of a tool.
type ToolCall struct {
	ID        ToolCallID      `json:"id"`
	Name      string          `json:"name"`
	Arguments json.RawMessage `json:"arguments"`
}

// Validate checks the tool call.
func (c ToolCall) Validate() error {
	if c.ID.IsZero() {
		return fmt.Errorf("tool call ID required")
	}
	if c.Name == "" {
		return fmt.Errorf("tool name required")
	}
	if !json.Valid(c.Arguments) {
		return fmt.Errorf("invalid arguments JSON")
	}
	return nil
}

// ToolErrorProcessExit distinguishes an observed nonzero process exit from a
// failure to start or observe the process. The result retains its output.
const ToolErrorProcessExit = "process_exit"

// ToolError represents an error from tool execution.
type ToolError struct {
	Code      string `json:"code"`
	Message   string `json:"message"`
	Retryable bool   `json:"retryable"`
	LogRef    string `json:"log_ref,omitempty"`
}

// ToolResult metadata keys for externally-metered token usage: a tool
// whose execution consumed model tokens outside the run's own model
// calls (delegate_task's sub-agent run) reports them here, and the
// agent loop folds them into the run's budget counters so delegated
// work stays budget-transparent (docs/SUBAGENT_DESIGN.md §5.2). The
// cached-input split and the context-window footprint ride along so
// the session cache-hit ratio (CachedInputTokens/ContextTokens) stays
// exact across delegated work for both provider metering families.
//
// The values are the external run's CUMULATIVE totals keyed by
// ToolMetaChildSessionID, not per-result deltas: the loop folds only
// the increment over what it already folded for that child, so a
// repeated wait/cancel on the same sub-agent (or a cancel→resume→wait
// sequence) can never double-count its consumption.
const (
	ToolMetaExternalInputTokens       = "external_input_tokens"
	ToolMetaExternalOutputTokens      = "external_output_tokens"
	ToolMetaExternalCachedInputTokens = "external_cached_input_tokens"
	ToolMetaExternalContextTokens     = "external_context_tokens"
	ToolMetaExternalReasoningTokens   = "external_reasoning_tokens"
	// ToolMetaChildSessionID names the external run the usage belongs
	// to; it is the fold ledger's dedup key.
	ToolMetaChildSessionID = "child_session_id"
	// ToolMetaImageReference marks a present_image result that supports explicit
	// final-answer references. Older results have only a display artifact.
	ToolMetaImageReference = "image_reference"
)

// ToolResult represents the outcome of a tool execution.
type ToolResult struct {
	CallID     ToolCallID        `json:"call_id"`
	Status     ToolStatus        `json:"status"`
	Content    []ContentPart     `json:"content,omitempty"`
	Error      *ToolError        `json:"error,omitempty"`
	StartedAt  time.Time         `json:"started_at"`
	FinishedAt time.Time         `json:"finished_at"`
	Metadata   map[string]string `json:"metadata,omitempty"`
}

// Validate checks the tool result.
func (r ToolResult) Validate() error {
	if r.CallID.IsZero() {
		return fmt.Errorf("call_id required")
	}
	switch r.Status {
	case ToolStatusSuccess, ToolStatusError, ToolStatusTimeout, ToolStatusCancelled:
	default:
		return fmt.Errorf("invalid tool status %q", r.Status)
	}
	if r.Status == ToolStatusError && r.Error == nil {
		return fmt.Errorf("error status requires ToolError")
	}
	return nil
}

// IsRetryable reports whether a failed tool call can be retried.
func (r ToolResult) IsRetryable() bool {
	return r.Error != nil && r.Error.Retryable
}

// PreparedCall is a validated, risk-assessed tool call ready for approval and execution.
// It is produced by Tool.Prepare and consumed by Tool.Execute.
type PreparedCall struct {
	Call         ToolCall
	Definition   ToolDefinition
	Risk         RiskLevel
	ApprovalDesc string   // human-readable description for approval
	ReadPaths    []string // paths this call will read
	WritePaths   []string // paths this call will write
	ArgsHash     string   // hash of arguments for approval binding
	Recovery     *RecoverySpec
	// IgnoredFields records model-supplied fields Prepare deliberately
	// dropped during normalization (update_task's cross-action strays),
	// for disclosure in the tool result. Like Grant, it is deliberately
	// outside the signed fingerprint and the canonical arguments: an
	// internal field riding the canonical form is dropped by the
	// transcript rewrite's schema projection (modelFacingCanonicalArgs),
	// and the freshness re-Prepare then produces a different canonical
	// form than the signed one (sess_eb40ddfc64b734371efe224695f6beeb).
	IgnoredFields []string
	// Grant carries the execution capabilities the policy layer granted
	// this call (docs/PERMISSION_DESIGN.md). It is assigned by the agent
	// loop AFTER Prepare and HMAC signing (policy evaluation happens
	// between the two), so it is deliberately outside the signed
	// fingerprint: grants are decided by the policy, never by the model.
	// Zero value = the default sandbox.
	Grant ExecGrant `json:"grant,omitempty"`
	// MCPAutoReview records that the user opted this tool into model review
	// and allowed its call evidence to be shared with the review provider.
	// It is set by the MCP adapter, not supplied in tool arguments.
	MCPAutoReview bool `json:"-"`
	// ExecRequest is the typed execution contract of process-spawning
	// tools (run_cmd, exec_session). The producing tool fills it during
	// Prepare and covers it by its signature, so the policy layer
	// classifies a typed field instead of re-parsing tool-specific
	// argument JSON (REVIEW M17/A2): any tool that sets it is eligible
	// for argv-prefix rules, the danger screen, and session memory
	// without the policy layer knowing its name.
	ExecRequest *ExecRequest `json:"exec_request,omitempty"`
	// URLRequest is the typed URL contract of URL-fetching tools
	// (web_fetch, browser navigate). The producing tool fills it during
	// Prepare and covers it by its signature, so the policy layer
	// classifies a typed field instead of re-parsing tool-specific
	// argument JSON (docs/BROWSER_DESIGN.md §5.3): any tool that sets
	// it is eligible for domain rules, session domain memory, and the
	// URL baseline without the policy layer knowing its name.
	URLRequest *URLRequest `json:"url_request,omitempty"`
	// WriteRequest is the typed write contract of file-writing tools
	// (write, edit). The producing tool fills it during Prepare and
	// covers it by its signature, so the policy layer classifies a typed
	// field instead of re-parsing tool-specific argument JSON: any tool
	// that sets it is eligible for writable-path rules, session path
	// memory, and the boundary-crossing write baseline without the
	// policy layer knowing its name.
	WriteRequest *WriteRequest `json:"write_request,omitempty"`
}

// URLRequest describes a URL the policy layer can classify uniformly,
// independent of which tool produced it. It is the URL counterpart of
// ExecRequest: the producing tool extracts the canonical host from its
// arguments during Prepare and signs it, so domain rule evaluation and
// session domain memory match the typed field rather than tool-name +
// ad-hoc argument parsing (docs/BROWSER_DESIGN.md §5.3).
type URLRequest struct {
	// Host is the canonical hostname (lowercase, no port) of the URL.
	Host string `json:"host"`
	// RealIdentity marks a fetch that speaks with the user's real identity
	// (the browser tool drives the user's actual browser, cookies included)
	// as opposed to an anonymous credential-less GET (web_fetch). The
	// policy layer keeps per-call approval for real-identity fetches.
	RealIdentity bool `json:"real_identity,omitempty"`
	// AllowPrivate marks an HTTP request that can reach local services.
	AllowPrivate bool `json:"allow_private,omitempty"`
	// URL is the exact initial target when the tool has a concrete URL.
	URL string `json:"url,omitempty"`
	// LoopbackOnly marks an anonymous GET for which the tool enforces
	// loopback IPs and same-origin redirects (same scheme, host and port).
	LoopbackOnly bool `json:"loopback_only,omitzero"`
}

// WriteRequest describes a file write the policy layer can classify
// uniformly, independent of which tool produced it. It is the write
// counterpart of ExecRequest: the producing tool resolves its target
// during Prepare and signs the outcome, so writable-path rule evaluation
// and session path memory match the typed field rather than tool-name +
// ad-hoc argument parsing.
type WriteRequest struct {
	// Path is the canonical absolute write target.
	Path string `json:"path"`
	// OutsideRoots marks a target outside the workspace + scratch roots:
	// the write crosses the confinement boundary, so policy (writable-path
	// rules, session path memory, per-mode baseline) — not the path
	// validator — is the gate. The flag is explicit (rather than nil
	// meaning confined) so the policy layer can distinguish "confined
	// write" from "produced before this contract existed".
	OutsideRoots bool `json:"outside_roots,omitempty"`
}

// ExecRequest describes a process execution the policy layer can
// classify uniformly, independent of which tool produced it.
type ExecRequest struct {
	// Argv is [program, ...args] as executed (before shell unwrapping).
	Argv []string `json:"argv"`
	// WorkingDir is the resolved working directory. HasEnvOverrides marks
	// calls whose effects can depend on environment values not sent for review.
	WorkingDir      string `json:"working_dir,omitempty"`
	HasEnvOverrides bool   `json:"has_env_overrides,omitzero"`
	// Escalated marks a request to run outside the sandbox.
	Escalated bool `json:"escalated,omitempty"`
	// NeedsNetwork marks a declared need for outbound network inside the
	// sandbox.
	NeedsNetwork bool `json:"needs_network,omitempty"`
	// NeedsGUIOpen marks a declared need to drive macOS GUI applications
	// (open / Apple Events) from inside the sandbox
	// (docs/BROWSER_DESIGN.md §4).
	NeedsGUIOpen bool `json:"needs_gui_open,omitempty"`
	// WritablePaths are additional canonical absolute paths the model
	// declares the command needs to write INSIDE the sandbox (beyond the
	// workspace and temp dir) — the scoped alternative to escalation for
	// tools that drop logs/config/state outside the workspace. The
	// producing tool validates them (absolute, canonicalized, never a
	// sensitive location or its ancestor) and signs the outcome.
	WritablePaths []string `json:"writable_paths,omitempty"`
}

// RecoverySpec describes durable evidence that can reconcile an interrupted
// operation without replaying it. It must not contain secrets or raw arguments.
type RecoverySpec struct {
	Kind         string `json:"kind"`
	Path         string `json:"path,omitempty"`
	ExpectedHash string `json:"expected_hash,omitempty"`
	ResultHash   string `json:"result_hash,omitempty"`
	// BeforeContent holds the file content before mutation, for checkpoint
	// rewind support. It is not JSON-serialized (too large for the event
	// stream) and is populated only by file-writing tools (edit, write)
	// during Prepare, then consumed by the agent loop's recordToolOutcome.
	BeforeContent []byte `json:"-"`
}
