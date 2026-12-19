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
// Created: 2026/07/23

package ui

import (
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/liubang/playground/go/pl/loom/internal/app"
	"github.com/liubang/playground/go/pl/loom/internal/client"
	"github.com/liubang/playground/go/pl/loom/internal/domain"
)

// This file wires the three picker modes onto the generic Finder
// component (docs/VIM_UI_DESIGN.md §6.4): each picker is a Finder with a
// source-specific item mapping and preview pane. The Finder itself lives
// in finder.go; only the data shaping lives here.

// finderStyles derives the picker styling from the active theme.
func (m Model) finderStyles() FinderStyles {
	return FinderStyles{
		Cursor: m.theme.UserLabel,
		Hint:   m.theme.Dim,
		Badge:  m.theme.UserLabel,
		Input:  m.theme.DialogLabel,
		Footer: m.theme.Dim,
	}
}

// --- sessions ---

// NewSessionFinder creates the /sessions picker in its loading state;
// the items arrive via sessionsLoadedMsg → Load.
func (m Model) NewSessionFinder() *Finder[app.SessionSummary] {
	return NewLoadingFinder[app.SessionSummary]("Sessions", sessionPreview, m.finderStyles())
}

// sessionFinderItems maps session summaries onto finder rows: the short
// ID filters and displays, version and age ride along as the hint. Live
// states are surfaced so a session blocked on a human is discoverable
// from the picker (mirroring the WebUI sidebar's status dots): a session
// awaiting approval gets a loud badge and hint, a running one a quiet
// hint prefix.
func sessionFinderItems(summaries []app.SessionSummary) []FinderItem[app.SessionSummary] {
	items := make([]FinderItem[app.SessionSummary], 0, len(summaries))
	for _, s := range summaries {
		hint := fmt.Sprintf("v%d · %s", s.Version, formatTimeAgo(s.UpdatedAt))
		badge := ""
		switch s.State {
		case app.ControllerStateAwaitingApproval:
			badge = "!"
			hint = "awaiting approval · " + hint
		case app.ControllerStateRunning, app.ControllerStateCancelling:
			hint = "running · " + hint
		}
		items = append(items, FinderItem[app.SessionSummary]{
			Value: s,
			Text:  s.ID.String(),
			Hint:  hint,
			Badge: badge,
		})
	}
	return items
}

func sessionPreview(s app.SessionSummary) string {
	state := string(s.State)
	if state == "" {
		state = "closed"
	}
	return fmt.Sprintf("ID:       %s\nVersion:  %d\nState:    %s\nCreated:  %s\nUpdated:  %s",
		s.ID, s.Version, state,
		s.CreatedAt.Format("2006-01-02 15:04:05"),
		s.UpdatedAt.Format("2006-01-02 15:04:05"))
}

// --- models ---

// ModelOption is one selectable provider/model entry in the /model picker.
// The catalog is static for the process lifetime (the config file loads
// once at startup), so it is handed to the TUI via InitOptions.
type ModelOption struct {
	Provider        string
	Name            string
	ContextWindow   int64
	WireAPI         string
	ReasoningLevels []domain.ReasoningEffort
}

// Ref returns the canonical "provider/model" reference accepted by /model.
func (o ModelOption) Ref() string { return o.Provider + "/" + o.Name }

// NewModelFinder creates the /model picker with the cursor on the active
// model, so the common "open and confirm" flow costs zero keystrokes.
func (m Model) NewModelFinder(options []ModelOption, currentRef string) *Finder[ModelOption] {
	items := make([]FinderItem[ModelOption], 0, len(options))
	cursorAt := 0
	for i, o := range options {
		badge := ""
		if o.Ref() == currentRef {
			badge = "●"
			cursorAt = i
		}
		items = append(items, FinderItem[ModelOption]{
			Value: o,
			Text:  o.Ref(),
			Hint:  modelOptionMeta(o),
			Badge: badge,
		})
	}
	return NewFinder(FinderConfig[ModelOption]{
		Title:    "Models",
		Items:    items,
		Preview:  modelPreview,
		CursorAt: cursorAt,
		Styles:   m.finderStyles(),
	})
}

func modelPreview(o ModelOption) string {
	lines := []string{
		"Provider: " + o.Provider,
		"Model:    " + o.Name,
	}
	if o.ContextWindow > 0 {
		lines = append(lines, fmt.Sprintf("Context:  %s tokens", formatTokens(o.ContextWindow)))
	}
	if o.WireAPI != "" {
		lines = append(lines, "Wire API: "+o.WireAPI)
	}
	return strings.Join(lines, "\n")
}

// modelOptionMeta renders the trailing metadata column: "200k ctx ·
// responses", with absent parts omitted.
func modelOptionMeta(o ModelOption) string {
	var parts []string
	if o.ContextWindow > 0 {
		parts = append(parts, formatTokens(o.ContextWindow)+" ctx")
	}
	if o.WireAPI != "" {
		parts = append(parts, o.WireAPI)
	}
	return strings.Join(parts, " · ")
}

// --- reasoning ---

// ReasoningLevel is one selectable dial in the /reasoning picker. Arg is
// the SetReasoning argument.
type ReasoningLevel struct {
	Arg   string
	Label string
	Desc  string
}

// ReasoningLevels is the fixed dial catalog in display order: the config
// fallback first, then the adaptive policy, then the four pinned levels
// from least to most thinking.
var ReasoningLevels = []ReasoningLevel{
	{Arg: "default", Label: "default", Desc: "follow the model's configured reasoning"},
	{Arg: "auto", Label: "auto", Desc: "plan at high, act at low; failure streaks escalate"},
	{Arg: "off", Label: "off", Desc: "do not request a reasoning effort"},
	{Arg: "low", Label: "low", Desc: "pinned light thinking (≈1/8 of the output budget on Anthropic)"},
	{Arg: "medium", Label: "medium", Desc: "pinned moderate thinking (≈1/3 of the output budget)"},
	{Arg: "high", Label: "high", Desc: "pinned deep thinking (≈2/3 of the output budget)"},
}

// NewReasoningFinder creates the /reasoning picker with the cursor on the
// active dial: the session-override level when one is set, "default"
// otherwise.
func (m Model) NewReasoningFinder(effort string, overridden bool) *Finder[ReasoningLevel] {
	current := "default"
	if overridden && effort != "" {
		current = effort
	}
	var model ModelOption
	if i := slices.IndexFunc(m.models, func(option ModelOption) bool { return option.Ref() == m.modelName }); i >= 0 {
		model = m.models[i]
	}
	disablesThinking := model.WireAPI == "messages"
	if m.modelReasoning != nil {
		model.ReasoningLevels = m.modelReasoning.Levels
		disablesThinking = m.modelReasoning.DisablesThinking
	}
	items := make([]FinderItem[ReasoningLevel], 0, len(ReasoningLevels))
	cursorAt := 0
	for _, l := range ReasoningLevels {
		if !model.allowsReasoning(l.Arg) {
			continue
		}
		switch {
		case l.Arg == "off" && disablesThinking:
			l.Desc = "do not enable extended thinking"
		case l.Arg == "default" && m.reasoningFallbackFrom != "":
			l.Desc = fmt.Sprintf("%s is unavailable here; confirm to clear the saved override", m.reasoningFallbackFrom)
		}
		badge := ""
		if l.Arg == current {
			badge = "●"
			cursorAt = len(items)
		}
		items = append(items, FinderItem[ReasoningLevel]{
			Value: l,
			Text:  l.Label,
			Hint:  l.Desc,
			Badge: badge,
		})
	}
	return NewFinder(FinderConfig[ReasoningLevel]{
		Title:    "Reasoning",
		Items:    items,
		Preview:  func(l ReasoningLevel) string { return l.Label + "\n" + l.Desc },
		CursorAt: cursorAt,
		Styles:   m.finderStyles(),
	})
}

func (o ModelOption) allowsReasoning(arg string) bool {
	if arg == "default" || len(o.ReasoningLevels) == 0 {
		return true
	}
	if arg == "auto" {
		return slices.Contains(o.ReasoningLevels, domain.ReasoningEffortLow) &&
			slices.Contains(o.ReasoningLevels, domain.ReasoningEffortHigh)
	}
	return slices.Contains(o.ReasoningLevels, domain.ReasoningEffort(arg))
}

// --- permissions ---

const (
	approvalModeRequest = "request-approval"
	approvalModeReview  = "auto-review"
	approvalModeFull    = "full-access"
	permissionsUsage    = "/permissions [request-approval|auto-review|full-access]"
)

var approvalPresets = [...]ChoiceItem{
	{Label: approvalModeRequest, Desc: "Ask you when approval is required"},
	{Label: approvalModeReview, Desc: "Review eligible calls automatically (MCP tools need opt-in)"},
	{Label: approvalModeFull, Desc: "Run tools without the sandbox or approval prompts"},
}

type permissionsDialog struct {
	sessionID         domain.SessionID
	menu              *ChoiceList // nil while loading or for the direct full-access command
	fullAccessAllowed bool
	confirmFullAccess bool
}

func newPermissionsMenu(settings client.ApprovalSettings) *ChoiceList {
	items := slices.Clone(approvalPresets[:])
	cursor := 0
	for i := range items {
		if items[i].Label == settings.Mode {
			cursor = i
		}
		if items[i].Label == approvalModeFull && !settings.FullAccessAllowed {
			items[i].Desc = "Unavailable for this session"
		}
	}
	menu := NewChoiceList(ChoiceListConfig{
		Title: "Session permissions: " + settings.Mode,
		Items: items,
		Style: ChoiceStyle{
			Footer: "Up/Down or j/k = move · Enter = select · Esc = cancel",
		},
	})
	menu.cursor = cursor
	return menu
}

// formatTokens renders a token count in compact decimal form (200k, 1.0M).
// Delegates to humanizeTokens — the single implementation (REVIEW R8).
func formatTokens(n int64) string {
	return humanizeTokens(n)
}

// formatTimeAgo returns a short relative time description.
func formatTimeAgo(t time.Time) string {
	d := time.Since(t)
	if d < time.Minute {
		return "just now"
	}
	if d < time.Hour {
		return fmt.Sprintf("%dm ago", int(d.Minutes()))
	}
	if d < 24*time.Hour {
		return fmt.Sprintf("%dh ago", int(d.Hours()))
	}
	if d < 30*24*time.Hour {
		return fmt.Sprintf("%dd ago", int(d.Hours()/24))
	}
	return t.Format("2006-01-02")
}
