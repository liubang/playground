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

// Package ui implements the Bubble Tea-based terminal UI for Loom.
// It consumes RuntimeEvents from the app.Controller and renders them
// as a transcript with composer, status bar, and approval overlay.
package ui

import (
	"context"
	"io"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"

	"github.com/charmbracelet/bubbles/spinner"
	"github.com/charmbracelet/bubbles/textarea"
	tea "github.com/charmbracelet/bubbletea"
	"github.com/liubang/playground/go/pl/loom/internal/app"
	"github.com/liubang/playground/go/pl/loom/internal/client"
	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/permission"
	"github.com/liubang/playground/go/pl/loom/internal/runtimeevent"
	"github.com/liubang/playground/go/pl/loom/internal/ui/termimage"
	"golang.org/x/term"
)

// lockedTermWriter serializes the two writers that share the terminal fd:
// bubbletea's frame renderer and kitty image transmissions. Frame bytes
// interleaved into a multi-chunk graphics escape sequence would corrupt it
// (the terminal silently drops the broken APC), so a transmission holds the
// lock across all its chunks. The embedded *os.File keeps the term.File
// interface (Read/Close/Fd) that bubbletea asserts on for TTY detection.
type lockedTermWriter struct {
	*os.File
	mu sync.Mutex
}

func newLockedTermWriter(w *os.File) *lockedTermWriter { return &lockedTermWriter{File: w} }

func (l *lockedTermWriter) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.File.Write(p)
}

// Lock/Unlock satisfy sync.Locker so long-lived sequences (kitty chunked
// transmissions) can exclude frame writes entirely.
func (l *lockedTermWriter) Lock()   { l.mu.Lock() }
func (l *lockedTermWriter) Unlock() { l.mu.Unlock() }

// UnlockedWriter exposes the raw file for writers holding the lock (kitty
// transmissions) so they don't re-enter the mutex on every chunk.
func (l *lockedTermWriter) UnlockedWriter() io.Writer { return l.File }

// Mode represents the top-level UI mode.
type Mode string

const (
	ModeChat            Mode = "chat"
	ModeApproval        Mode = "approval"
	ModeSessionPicker   Mode = "session_picker"
	ModeModelPicker     Mode = "model_picker"
	ModeReasoningPicker Mode = "reasoning_picker"
	ModeQuestion        Mode = "question"
	ModeHelp            Mode = "help"
	// ModeListing is the read-only scrollable dialog used by informational
	// commands (/skill, /mcp): a floating window in alt-screen mode, the
	// composer-area panel inline, like the help overlay.
	ModeListing  Mode = "listing"
	ModeSearch   Mode = "search"
	ModeSubagent Mode = "subagent"
	ModeRules    Mode = "rules"
)

// Model is the root Bubble Tea model for the Loom TUI.
type Model struct {
	// Config
	theme    *Theme
	icons    Icons
	markdown *markdownRenderer
	width    int
	height   int
	// altScreen mirrors InitOptions.AltScreen: floating windows
	// (docs/VIM_UI_DESIGN.md §7.1) compose over the base frame only
	// under the alt-screen renderer; inline mode keeps the in-flow
	// overlay layout.
	altScreen bool

	// Session control client (internal/client.Client): the TUI is a pure
	// rendering peer of the runtime and never touches app.Controller
	// directly (docs/SERVE_DESIGN.md §10). Named `controller` because it
	// is the model's control handle for the bound session.
	controller client.Client
	eventsCh   <-chan runtimeevent.RuntimeEvent
	// lastEventSeq is the highest applied event sequence; re-subscriptions
	// resume from it so a reconnect never replays already-applied deltas.
	lastEventSeq uint64
	// images renders inline images (kitty graphics protocol). Nil when the
	// terminal does not support it — image blocks then degrade to text.
	images *termimage.Kitty
	// termOut is the shared, lock-serialized terminal output (frames +
	// kitty transmissions). Nil in unit-test models.
	termOut *lockedTermWriter

	// UI state
	mode      Mode
	sessionID domain.SessionID
	modelName string
	workspace string
	gitBranch string
	phase     string
	usage     domain.Usage
	limits    domain.Limits
	// reasoningEffort is the effective reasoning dial shown in the header
	// ("" = provider decides); reasoningOverridden marks a session-level
	// /reasoning override (rendered with a trailing *).
	reasoningEffort     string
	reasoningOverridden bool
	// compactions counts context compaction passes observed in this session
	// view (shown in the status bar once non-zero).
	compactions int
	// plan is the latest task plan published via plan.updated (empty when the
	// model never called update_task). planHidden is the ctrl+t toggle that
	// collapses the pinned plan panel above the composer.
	plan       domain.Plan
	planHidden bool
	// contextOccupancy is the calibrated token occupancy of the next model
	// request (context.usage events: the provider-metered footprint of the
	// last call plus estimated growth, or a full request estimate before
	// the first call). contextWindow is the model's effective context
	// window used as the denominator in the status bar.
	contextOccupancy int64
	contextWindow    int

	// Transcript
	blocks                 *BlockIndex
	initialSnapshotPending bool
	followTail             bool
	newEvents              int // count of new events while not following tail
	// lastResizeAt records the last WindowSizeMsg; resizeDragging marks a
	// live resize drag (sizes arriving faster than resizeSettleDelay).
	// syncTranscript defers width-triggered re-renders while dragging so
	// a drag re-renders once (at settle time) instead of once per
	// intermediate size.
	lastResizeAt   time.Time
	resizeDragging bool

	// renderCache memoizes renderBlock output per block ID so syncTranscript
	// only re-renders blocks whose inputs changed. Entries are keyed by a
	// fingerprint of every render input (content, status, width, ...).
	renderCache map[string]cachedRender

	// blockOffsets maps block IDs to their line offset in the composed
	// transcript content, used by search to jump to a match.
	blockOffsets map[string]int

	// lastOrder is the block ID order from the previous syncTranscript;
	// the incremental rebuild keeps the longest positionally-stable,
	// cache-valid prefix and only re-renders the changed suffix.
	lastOrder []string

	// transcriptBuilds counts syncTranscript executions that did work
	// (test instrumentation for REVIEW M14); lastSyncRendered counts the
	// blocks actually re-rendered in the most recent sync (incremental
	// rebuild instrumentation).
	transcriptBuilds int
	lastSyncRendered int

	// Transcript sync memo (REVIEW M14): syncTranscript rebuilds the
	// viewport content only when the block index, width, or theme changed
	// since the last build — keystrokes and idle spinner ticks no longer
	// trigger an O(transcript) rebuild.
	lastSyncIdx     *BlockIndex
	lastSyncVersion uint64
	lastSyncWidth   int
	lastSyncNoColor bool

	// Transcript search state (ModeSearch).
	searchQuery   string
	searchMatches []string // matching block IDs in document order
	searchIndex   int
	// searchGen guards the debounced search: every keystroke bumps it and
	// schedules a tick; a tick whose generation fell behind (or whose search
	// mode was exited) is dropped instead of rescanning the blocks.
	searchGen int

	// Composer
	textArea textarea.Model

	// attachedImages tracks image files the user has referenced in the
	// composer draft. They are loaded and attached when the prompt is
	// submitted, then cleared. The slice is nil when no images are
	// pending.
	attachedImages []domain.ImageContent
	attachedPaths  []string // original file paths for display

	// pendingSubmitDraft holds the draft text while image attachments are
	// loading asynchronously; once all loads complete the prompt is submitted.
	pendingSubmitDraft       string
	pendingSubmitAttachDone  int
	pendingSubmitAttachTotal int

	// Slash command completion popup. completionDismissedFor ties a dismissal
	// to the draft it was made on; any draft change re-arms the popup.
	completionCursor       int
	completionDismissedFor string

	// The turn ID is projected with its lifecycle, independently of the
	// transcript cursor and queue revision. Keep the last ID at the idle
	// boundary so stop-and-clear can still race safely with a queue relay.
	turnID          domain.TurnID
	turnEventSeq    uint64
	controllerState app.ControllerState

	// Status
	statusMessage  string
	statusIsError  bool
	activityLabel  string
	lastActivityAt time.Time

	// Question overlay (ask_user): the pending model question and its
	// generic choice-list state while ModeQuestion is active.
	pendingQuestion *runtimeevent.QuestionAskedPayload
	choiceList      *ChoiceList
	questionShownAt time.Time

	// Approval overlay
	pendingApproval *runtimeevent.ApprovalRequestedPayload
	approvalCursor  int // 0 = allow once, 1 = deny
	// approvalLinesCache is the band's rendered lines, rebuilt by layout()
	// after every Update while an approval is pending; both the height
	// reservation and the renderer consume it (see approvalBandLines).
	approvalLinesCache []string
	// approvalShownAt marks when the overlay appeared; decision keys are
	// ignored briefly so a held/double-tapped key from the previous overlay
	// cannot spill into a fresh approval the user has not read yet.
	approvalShownAt time.Time

	// Finders (snacks.picker-style selectors, docs/VIM_UI_DESIGN.md §6)
	// for the three picker modes; nil unless the corresponding mode is
	// active. The session finder is created on /sessions and filled
	// asynchronously via sessionsLoadedMsg.
	sessionFinder   *Finder[app.SessionSummary]
	modelFinder     *Finder[ModelOption]
	reasoningFinder *Finder[ReasoningLevel]
	rulesFinder     *Finder[RuleEntry]

	// Rules picker delete confirmation: when non-nil, the input line
	// shows a y/n prompt and all other keys are ignored.
	rulesDeletePending *RuleEntry

	// Model picker (/model): the static catalog resolved at startup.
	models []ModelOption

	// keymap resolves keys to actions per context (VIM_UI_DESIGN.md §5);
	// defaults match the historical hardcoded bindings.
	keymap Keymap

	// spinner animates in-progress activity while a turn is busy
	spinner  spinner.Model
	spinning bool

	// Idle Ctrl+C quit confirmation, not shared with turn stops.
	quitConfirmAt time.Time

	// viewport for the transcript: a line-sliced scroll window (scroll.go)
	// rather than bubbles/viewport, whose per-frame lipgloss reflow was
	// the dominant render cost on long sessions.
	viewport lineView

	// Quit confirmation
	quitConfirm bool

	// pendingSubmit tracks the optimistic user echo until the controller acks
	// the prompt; a failure restores the draft and drops the echo.
	pendingSubmitID     string
	pendingSubmitPrompt string

	// The queue has its own watermark: a snapshot can include queue changes
	// ahead of its event_seq. Legacy servers leave revision and prompt IDs zero.
	queueRevision    uint64
	queueGapRevision uint64 // highest rejected revision a snapshot must cover
	pendingSteers    []domain.QueuedPrompt
	pendingFollowups []domain.QueuedPrompt

	// resubscribes bounds CONSECUTIVE event-stream recovery attempts (any
	// successfully received event resets it); eventsDead locks prompt
	// submission once the stream cannot be recovered. unsubscribeEvents
	// releases the current broker subscription; handleEventsClosed calls it
	// before resubscribing so old subscriptions do not leak. eventsGen
	// identifies the current subscription generation: late events, close
	// reports and snapshots from a replaced generation are ignored.
	resubscribes           int
	eventsDead             bool
	unsubscribeEvents      func()
	eventsGen              uint64
	snapshotInFlight       bool
	snapshotRefreshPending bool // a full refresh must supersede the in-flight snapshot

	// subOverlay is the read-only sub-agent drill-in view (Ctrl+G), nil
	// unless ModeSubagent is active.
	subOverlay *subagentOverlay

	// Listing overlay (/skill, /mcp): the read-only scrollable dialog
	// active under ModeListing. listing holds the raw payload;
	// renderListingOverlay lays it out for the current width, and
	// listingScroll is the top visible content row.
	listing       listingContent
	listingScroll int

	// Help overlay (ModeHelp): the top visible content row of the
	// scrollable help dialog. Scrolling replaced the old "press any key
	// to close" behavior so the full help stays reachable on short
	// terminals instead of being silently clipped. helpOverlayCache is the
	// inline dialog's rendered lines, rebuilt by layout() after every
	// Update while help is open inline; both the height reservation and
	// the renderer consume it (see helpBandLines).
	helpScroll       int
	helpOverlayCache []string
}

// listingKind identifies which payload listingContent carries.
type listingKind int

const (
	listingNone listingKind = iota
	listingSkills
	listingMCP
	listingEnv
)

// listingContent is the raw payload of the read-only listing dialog
// (/skill, /mcp, /doctor); the view lays it out at render time so resizing
// the terminal re-flows the content.
type listingContent struct {
	kind    listingKind
	title   string
	skills  app.SkillsListing
	servers []app.MCPServerInfo
	env     *app.ToolchainReport
}

// sparkleSpinner returns the activity indicator: a blooming sparkle that
// grows from a middle dot into a dense star and collapses back
// (· ✢ ✳ ✶ ✻ ✽), rather than a rotating glyph. The frames are Zapf
// Dingbats — single-width, text-presentation, and safe in any terminal
// font. Ghostty mis-renders the final ✽ (U+273D), so under
// TERM=xterm-ghostty the sequence peaks on ✻ twice instead, matching the
// workaround other agent TUIs use for the same glyph.
func sparkleSpinner() spinner.Spinner {
	frames := []string{"·", "✢", "✳", "✶", "✻", "✽"}
	if os.Getenv("TERM") == "xterm-ghostty" {
		frames[5] = "✻"
	}
	return spinner.Spinner{Frames: frames, FPS: 120 * time.Millisecond}
}

// NewModel creates a new UI model with the given session control client.
func NewModel(controller client.Client, modelName, workspace string) Model {
	ta := textarea.New()
	ta.Placeholder = "Type your message... (Enter to send, Alt+Enter for newline)"
	ta.CharLimit = MaxPasteBytes
	// A chat composer is not a code editor: no line numbers.
	ta.ShowLineNumbers = false
	ta.Focus()
	ta.SetHeight(1)
	// Match the initial 80-column geometry used before the first WindowSizeMsg.
	ta.SetWidth(76)
	// Plain Enter submits (handled by the root model); newlines only come from
	// Alt+Enter or Ctrl+J, per the TUI design.
	ta.KeyMap.InsertNewline.SetKeys("alt+enter", "ctrl+j")

	// Match the initial 80-column geometry used before the first
	// WindowSizeMsg.
	vp := lineView{Width: 80, Height: 20}

	theme := DetectTheme()
	sp := spinner.New(
		spinner.WithSpinner(sparkleSpinner()),
		spinner.WithStyle(theme.SpinnerStyle),
	)

	// Inline image rendering is opt-in per terminal: detect once at
	// startup; unsupported terminals simply never see image blocks.
	termOut := newLockedTermWriter(os.Stdout)
	var images *termimage.Kitty
	if termimage.DetectEnv() == termimage.ProtocolKitty {
		images = termimage.NewKitty(termOut)
		images.SetDebugLogger(imageDebugLog)
	}

	return Model{
		theme:                  theme,
		icons:                  NerdIcons(),
		markdown:               newMarkdownRenderer(),
		spinner:                sp,
		controller:             controller,
		images:                 images,
		termOut:                termOut,
		mode:                   ModeChat,
		modelName:              modelName,
		workspace:              workspace,
		blocks:                 NewBlockIndex(),
		initialSnapshotPending: true,
		followTail:             true,
		textArea:               ta,
		phase:                  "idle",
		controllerState:        controller.State(),
		viewport:               vp,
		statusMessage:          "Ready",
		activityLabel:          "Ready",
		lastActivityAt:         time.Now(),
		keymap:                 DefaultKeymap(),
	}
}

// SetLimits records the active run budget for the status bar display.
func (m *Model) SetLimits(limits domain.Limits) {
	m.limits = limits
}

// SetModels records the selectable model catalog for the /model picker.
func (m *Model) SetModels(models []ModelOption) {
	m.models = models
}

// SetContextWindow records the model context-window size used as the
// denominator of the ctx status segment; zero hides the denominator.
func (m *Model) SetContextWindow(tokens int) {
	m.contextWindow = tokens
}

// SetTheme sets the active theme.
func (m *Model) SetTheme(theme *Theme) {
	m.theme = theme
	m.spinner.Style = theme.SpinnerStyle
	// Styles are baked into cached renders; start fresh.
	m.renderCache = nil
}

// SetIcons sets the glyph set (Nerd Font or plain text).
func (m *Model) SetIcons(icons Icons) {
	m.icons = icons
	m.renderCache = nil
}

// iconSet returns the active glyph set, defaulting to Nerd Font glyphs for
// zero-value models constructed directly in tests.
func (m Model) iconSet() Icons {
	if m.icons == (Icons{}) {
		return NerdIcons()
	}
	return m.icons
}

// Init implements tea.Model.
func (m Model) Init() tea.Cmd {
	// StartTUI subscribes before creating the program. For a directly
	// constructed model, keep fallback messages on the caller's generation:
	// Init receives a copy, so a generation bump here would not persist.
	if m.eventsCh == nil {
		m.eventsCh, _ = subscribeEvents(m.controller, m.lastEventSeq)
	}

	// Start the snapshot through Update so the reducer owns its in-flight flag.
	// The spinner is started lazily once a turn becomes busy.
	return tea.Batch(
		m.waitForEvent(),
		func() tea.Msg { return initialSnapshotMsg{gen: m.eventsGen} },
		textarea.Blink,
	)
}

// adoptEvents installs a freshly opened subscription and invalidates any
// in-flight read or snapshot from the previous generation.
func (m *Model) adoptEvents(ch <-chan runtimeevent.RuntimeEvent, unsubscribe func()) {
	m.eventsGen++
	m.eventsCh = ch
	m.unsubscribeEvents = unsubscribe
	m.snapshotInFlight = false
	m.snapshotRefreshPending = false
}

// waitForEvent returns a command that waits for the next runtime event.
func (m Model) waitForEvent() tea.Cmd {
	ch := m.eventsCh
	gen := m.eventsGen
	return func() tea.Msg {
		evt, ok := <-ch
		if !ok {
			return runtimeEventsClosedMsg{gen: gen}
		}
		return runtimeEventMsg{gen: gen, event: evt}
	}
}

func (m *Model) requestSnapshot(queueOnly bool) tea.Cmd {
	if m.snapshotInFlight {
		return nil
	}
	m.snapshotInFlight = true
	controller, gen := m.controller, m.eventsGen
	queueFloor, turnFloor := max(m.queueRevision, m.queueGapRevision), m.turnEventSeq
	return func() tea.Msg {
		snapshot, err := controller.RequestSnapshot(context.Background())
		return snapshotMsg{gen: gen, snapshot: snapshot, err: err, queueOnly: queueOnly, queueFloor: queueFloor, turnFloor: turnFloor}
	}
}

func (m Model) requestSessions() tea.Cmd {
	return func() tea.Msg {
		sessions, err := m.controller.ListSessions(context.Background(), 100)
		return sessionsLoadedMsg{sessions: sessions, err: err}
	}
}

func (m Model) requestRules() tea.Cmd {
	return func() tea.Msg {
		packages, err := m.controller.ListPackages(context.Background())
		return rulesLoadedMsg{packages: packages, err: err}
	}
}

func (m Model) forgetRuleCmd(entry RuleEntry) tea.Cmd {
	return func() tea.Msg {
		err := m.controller.ForgetPackage(context.Background(), entry.Bind)
		return ruleForgottenMsg{entry: entry, err: err}
	}
}

type runtimeEventMsg struct {
	gen   uint64
	event runtimeevent.RuntimeEvent
}

// runtimeEventsClosedMsg reports that the event channel captured by a
// waitForEvent command closed. gen identifies the subscription
// generation the wait belonged to: a session switch replaces the channel
// while the old wait is still in flight, and that stale report must be
// ignored — treating it as a loss killed the freshly installed healthy
// subscription, and the cascade burned the resubscribe budget until
// input locked ("Runtime event stream lost") on every /resume and /new.
type runtimeEventsClosedMsg struct{ gen uint64 }

type initialSnapshotMsg struct{ gen uint64 }

type snapshotMsg struct {
	gen        uint64
	snapshot   app.Snapshot
	err        error
	queueOnly  bool
	queueFloor uint64 // highest observed queue revision when the request started
	turnFloor  uint64 // latest applied lifecycle event when the request started
}

type sessionsLoadedMsg struct {
	sessions []app.SessionSummary
	err      error
}

type rulesLoadedMsg struct {
	packages []permission.Package
	err      error
}

type ruleForgottenMsg struct {
	entry RuleEntry
	err   error
}

// InitOptions configures the TUI at startup.
type InitOptions struct {
	NoColor   bool
	AltScreen bool
	// Icons is the LOOM_ICONS preference: "nerd" (default) or "plain".
	Icons string
	// Limits is the active run budget shown by the status bar; a zero value
	// renders usage without the budget denominator.
	Limits domain.Limits
	// ContextWindow is the startup model's context-window size in tokens
	// (from its config metadata); zero renders the ctx segment without it.
	ContextWindow int
	// Models is the selectable provider/model catalog for the /model picker
	// (static for the process lifetime).
	Models []ModelOption
	// Keymap carries the user's ui.keymap overrides (context → action →
	// key) from the config file; unknown entries are ignored with a
	// warning shown in the status bar.
	Keymap map[string]map[string]string
}

// subscribeEvents opens an event subscription on the client's bound
// session at the given cursor, adapting ctx cancellation to the TUI's
// unsubscribe-func shape. On failure it returns a CLOSED channel (not
// nil): a closed channel surfaces as runtimeEventsClosedMsg and drives
// the bounded resubscribe path, whereas a nil channel would hang
// waitForEvent forever.
func subscribeEvents(c client.Client, afterSeq uint64) (<-chan runtimeevent.RuntimeEvent, func()) {
	ctx, cancel := context.WithCancel(context.Background())
	ch, err := c.SubscribeEvents(ctx, afterSeq)
	if err != nil {
		cancel()
		closed := make(chan runtimeevent.RuntimeEvent)
		close(closed)
		return closed, func() {}
	}
	return ch, cancel
}

// StartTUI starts the Bubble Tea program. Blocks until the TUI exits.
func StartTUI(controller client.Client, modelName, workspace string, opts InitOptions) error {
	m := NewModel(controller, modelName, workspace)
	// The header band shows the workspace's git branch. Detection is a
	// one-shot, bounded probe: a slow or missing git must never delay
	// startup, and branch switches mid-session are rare enough to ignore.
	m.gitBranch = detectGitBranch(workspace)
	eventsCh, unsubscribe := subscribeEvents(controller, 0)
	m.adoptEvents(eventsCh, unsubscribe)
	m.SetIcons(ResolveIcons(opts.Icons))
	m.SetLimits(opts.Limits)
	m.SetContextWindow(opts.ContextWindow)
	m.SetModels(opts.Models)
	if len(opts.Keymap) > 0 {
		resolved, warnings := m.keymap.WithOverrides(opts.Keymap)
		m.keymap = resolved
		if len(warnings) > 0 {
			m.statusMessage = "keymap: " + warnings[0]
			m.statusIsError = true
		}
	}
	if opts.NoColor {
		m.SetTheme(NoColorTheme())
	}
	m.altScreen = opts.AltScreen

	// The ANSI compressor shrinks the byte stream to the terminal,
	// narrowing the tearing window of the v1 line-diff renderer.
	programOptions := []tea.ProgramOption{tea.WithMouseCellMotion(), tea.WithANSICompressor()}
	// Route frames through the shared locked writer so they can never
	// interleave into a kitty image transmission.
	if m.termOut != nil {
		programOptions = append(programOptions, tea.WithOutput(m.termOut))
	}
	if opts.AltScreen {
		programOptions = append(programOptions, tea.WithAltScreen())
	}
	// Route input through the sequence-aware reader so fragmented escape
	// sequences (mouse reports delivered in small pieces) arrive at the
	// parser whole. Bubble Tea only puts the terminal into raw mode when it
	// owns the input file, so we must do it ourselves here.
	if isTerminalFd(os.Stdin) {
		if oldState, err := term.MakeRaw(int(os.Stdin.Fd())); err == nil {
			defer func() { _ = term.Restore(int(os.Stdin.Fd()), oldState) }()
			programOptions = append(programOptions, tea.WithInput(newInputReader(os.Stdin)))
		}
	}
	p := tea.NewProgram(m, programOptions...)

	finalModel, err := p.Run()
	// Release whichever subscription is live at exit (resubscribes swap it;
	// broker unsubscribe is idempotent).
	if fm, ok := finalModel.(Model); ok && fm.unsubscribeEvents != nil {
		fm.unsubscribeEvents()
	}
	return err
}

// detectGitBranch resolves the workspace's current git branch for the
// header band. An empty result simply hides the branch segment.
func detectGitBranch(workspace string) string {
	if workspace == "" {
		return ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "git", "-C", workspace, "rev-parse", "--abbrev-ref", "HEAD").Output()
	if err != nil {
		return ""
	}
	branch := strings.TrimSpace(string(out))
	// A detached HEAD reports "HEAD": that is a commit, not a branch name.
	if branch == "HEAD" {
		return ""
	}
	return branch
}

// isTerminalFd reports whether f is a character device (terminal).
func isTerminalFd(f *os.File) bool {
	info, err := f.Stat()
	if err != nil {
		return false
	}
	return info.Mode()&os.ModeCharDevice != 0
}
