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
// Created: 2026/08/23

// Packages are explicit policy rules: deny/ask restrictions on any binding,
// plus host allow/deny entries consumed by the egress proxy. The approval
// mode and the baseline sandbox supply execution capabilities; packages never
// grant capabilities.
package permission

import (
	"net/netip"
	"path/filepath"
	"slices"
	"strings"
	"sync"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
	"github.com/liubang/playground/go/pl/loom/internal/process"
)

// BindKind identifies which call shape a package binds.
type BindKind int

const (
	// BindArgv is a categorical argv prefix (["go", "test"]): it binds
	// the family of commands sharing the prefix.
	BindArgv BindKind = iota
	// BindArgvExact is a full exact argv.
	BindArgvExact
	// BindHost binds a canonical host ("example.com" or "*.example.com").
	BindHost
	// BindPath binds a writable directory (covers writes under it).
	BindPath
	// BindTool binds a tool name (MCP tools, fixed-blast-radius builtins).
	BindTool
)

// Binding is the call-shape a package applies to. Exactly one field is
// meaningful per Kind.
type Binding struct {
	Kind BindKind
	Argv []string // BindArgv: prefix; BindArgvExact: full argv
	Host string   // BindHost: canonical host, optional "*." suffix wildcard
	Path string   // BindPath: canonical absolute directory
	Tool string   // BindTool: canonical tool name
}

// Scope is the trust layer a package lives in.
type Scope int

const (
	ScopeBuiltin Scope = iota // embedded host allow/deny set
	ScopeProject              // <workspace>/.loom/rules — untrusted, deny/ask only
	ScopeUser                 // <loom home>/rules — the user's own policy
)

// String renders the scope for audits.
func (s Scope) String() string {
	switch s {
	case ScopeBuiltin:
		return "builtin"
	case ScopeProject:
		return "project"
	case ScopeUser:
		return "user"
	}
	return "unknown"
}

// Package is one explicit policy rule: a binding, a decision, and an
// optional human-readable justification.
type Package struct {
	Bind     Binding
	Decision domain.Decision `json:"decision"`
	Scope    Scope           `json:"-"`
	// Workspace tags packages that belong to one workspace (project
	// layer): the package set is process-shared, and without the tag
	// one workspace's project rules would decide another workspace's
	// calls. Empty means global (builtin / user layers).
	Workspace string `json:"-"`
	// Justification is the human-readable rationale (approval prompts,
	// audit trails).
	Justification string `json:"justification,omitempty"`
	// Source is the file the package came from (diagnostics).
	Source string `json:"-"`
}

// writablePathCovered reports whether the requested path equals or sits
// under one of the bound paths. Both sides are canonical absolute paths,
// so a clean+prefix check is sound.
func writablePathCovered(granted []string, requested string) bool {
	clean := filepath.Clean(requested)
	for _, g := range granted {
		root := filepath.Clean(g)
		if clean == root || strings.HasPrefix(clean, root+string(filepath.Separator)) {
			return true
		}
	}
	return false
}

// hostMatchesPattern implements the domain-rule matching contract: exact
// host (case-insensitive, no port), plus the "*." suffix wildcard which
// matches any subdomain but NOT the apex itself.
func hostMatchesPattern(pattern, host string) bool {
	pattern, host = strings.ToLower(pattern), strings.ToLower(host)
	if strings.HasPrefix(pattern, "*.") {
		suffix := pattern[1:] // ".example.com"
		return strings.HasSuffix(host, suffix) && len(host) > len(suffix)
	}
	if pattern == host {
		return true
	}
	// Proxy callers may supply an unnormalized IP literal. Keep exact-IP
	// rules consistent with the URL contract (including mapped IPv4).
	ip, err := netip.ParseAddr(host)
	return err == nil && ip.Unmap().String() == pattern
}

// PackageSet is the evaluated rule set: every package from every layer.
// It is safe for concurrent use.
type PackageSet struct {
	mu       sync.RWMutex
	packages []Package
}

// NewPackageSet creates an empty set.
func NewPackageSet() *PackageSet { return &PackageSet{} }

// Add appends packages (load-time assembly).
func (s *PackageSet) Add(pkgs ...Package) {
	if s == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.packages = append(s.packages, pkgs...)
}

// Packages returns a copy of all packages (display, tests).
func (s *PackageSet) Packages() []Package {
	if s == nil {
		return nil
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	return append([]Package(nil), s.packages...)
}

// matchDecision finds the first matching visible package with the given
// decision. Deny/ask bindings match on ANY visible argv (one matching step
// is enough — strictest-wins must bite).
func (s *PackageSet) matchDecision(d Derivation, decision domain.Decision, workspace string) (Package, bool) {
	if s == nil {
		return Package{}, false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, p := range s.packages {
		if p.Decision != decision || !p.visibleTo(workspace) {
			continue
		}
		if packageBinds(p, d, false) {
			return p, true
		}
	}
	return Package{}, false
}

// DecideEgress resolves host-bound packages for one proxied
// connection. Deny wins over allow regardless of order
// (strictest-wins), and the allow rules' IP literals are snapshotted for
// the resolved-address guard's exemption — everything under ONE read
// lock, so a ruleset mutation mid-connection (rules hot-reload) cannot
// make the guard disagree with the decision it accompanies.
//
// globalOnly restricts the evaluation to untagged (global-scope)
// packages: the SOCKS5 leg's conservative posture, since an
// unauthenticated client cannot be attributed to a workspace and must
// not ride another workspace's project rules.
//
// matched=false means no host-bound rule fired; the caller applies the
// configured unmatched posture. Ports are not matched: host rules carry
// no :port dimension.
func (s *PackageSet) DecideEgress(host, workspace string, globalOnly bool) (allow bool, pkg Package, literals []netip.Addr, matched bool) {
	if s == nil {
		return false, Package{}, nil, false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	var denyPkg *Package
	var allowPkg *Package
	for i := range s.packages {
		p := &s.packages[i]
		if p.Bind.Kind != BindHost || !hostMatchesPattern(p.Bind.Host, host) {
			continue
		}
		if globalOnly {
			if p.Workspace != "" {
				continue
			}
		} else if !p.visibleTo(workspace) {
			continue
		}
		switch p.Decision {
		case domain.DecisionDeny:
			if denyPkg == nil {
				denyPkg = p
			}
		case domain.DecisionAllow:
			if allowPkg == nil {
				allowPkg = p
			}
			// Allow-listed IP literals form the guard's exemption set.
			// Collection is host-scoped: only rules matching THIS host
			// contribute, so an exemption exists only for a connection
			// whose target is the literal itself (a domain resolving to
			// a denied-class address is never exempted — dev loopback is
			// reached directly via NO_PROXY + the seatbelt loopback
			// allow, not through the proxy). Patterns and names simply
			// fail to parse and contribute nothing.
			if literal, err := netip.ParseAddr(strings.Trim(p.Bind.Host, "[]")); err == nil {
				literals = append(literals, literal)
			}
		}
	}
	if denyPkg != nil {
		return false, *denyPkg, nil, true
	}
	if allowPkg != nil {
		return true, *allowPkg, literals, true
	}
	return false, Package{}, nil, false
}

// visibleTo reports whether the package participates in decisions for
// the given workspace: a package tagged with a workspace (project rules)
// only sees that workspace; untagged packages (builtin/user rule files)
// are global.
func (p Package) visibleTo(workspace string) bool {
	if p.Workspace != "" {
		return p.Workspace == workspace
	}
	return true
}

// packageBinds reports whether p's binding applies to the call. The
// caller filters workspace visibility (Package.visibleTo) first.
// Binding semantics per kind:
//
//   - BindArgv: a single-argv call matches on prefix; a composed shell
//     call matches when ANY step carries the prefix — strictest-wins
//     means a deny/ask anywhere must bite.
//   - BindArgvExact: the call is a single-argv invocation equal to the
//     bound argv token-for-token.
//   - BindHost / BindPath / BindTool: match the call's host / write
//     target's directory / tool name.
func packageBinds(p Package, d Derivation, allowRequiresAllSteps bool) bool {
	switch p.Bind.Kind {
	case BindArgv:
		if len(d.Argvs) == 0 || len(p.Bind.Argv) == 0 {
			return false
		}
		if p.Decision == domain.DecisionAllow && allowRequiresAllSteps {
			for _, argv := range d.Argvs {
				if !argvBindsPrefix(argv, p.Bind.Argv) {
					return false
				}
			}
			return true
		}
		for _, argv := range d.Argvs {
			if argvBindsPrefix(argv, p.Bind.Argv) {
				return true
			}
		}
		return false
	case BindArgvExact:
		// An exact binding covers the invocation ONLY when the whole
		// invocation is exactly this argv: a fully static, single-step
		// plan.
		if !d.StaticPlan || len(d.Plan.Steps) != 1 || len(d.Argvs) != 1 || len(p.Bind.Argv) == 0 {
			return false
		}
		// Symmetric with the creation side: the exact argv describes
		// the whole invocation only when nothing rides stdin and no
		// redirect writes a file (a heredoc body or redirect target
		// would differ without the argv changing).
		if d.Plan.Steps[0].Stdin != process.StdinNone || len(d.Plan.WriteRedirects) > 0 {
			return false
		}
		if stringSliceEqual(d.Argvs[0], p.Bind.Argv) {
			return true
		}
		if normalized, ok := normalizeTrustedArgv(d.Argvs[0]); ok {
			return stringSliceEqual(normalized, p.Bind.Argv)
		}
		return false
	case BindHost:
		if d.Host != "" && hostMatchesPattern(p.Bind.Host, d.Host) {
			return true
		}
		// An exec effect with enumerated hosts (curl's URL, wget's
		// targets) is bound by host policy too: a deny for an
		// exfiltration channel must bite regardless of which tool
		// speaks to it — even through a proxy (NamedHosts).
		for _, h := range d.Effect.Network.Hosts {
			if hostMatchesPattern(p.Bind.Host, h) {
				return true
			}
		}
		for _, h := range d.Effect.NamedHosts {
			if hostMatchesPattern(p.Bind.Host, h) {
				return true
			}
		}
		return false
	case BindPath:
		bound := []string{p.Bind.Path}
		if d.WritePath != "" && writablePathCovered(bound, d.WritePath) {
			return true
		}
		// An exec write scope is a subtree, not a single write target.
		// An ask/deny on any part still applies, even if the sandbox
		// already covers a path the caller declared explicitly.
		if p.Decision == domain.DecisionAsk || p.Decision == domain.DecisionDeny {
			overlaps := func(path string) bool {
				return writablePathCovered(bound, path) || writablePathCovered([]string{path}, p.Bind.Path)
			}
			return slices.ContainsFunc(d.Effect.Writes.Paths, overlaps) || slices.ContainsFunc(d.DeclaredWritePaths, overlaps)
		}
		return false
	case BindTool:
		return d.ToolName != "" && p.Bind.Tool == d.ToolName
	}
	return false
}
