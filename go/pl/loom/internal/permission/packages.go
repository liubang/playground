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

// Package files are the declarative policy layer. One file holds any
// number of explicit rules:
//
//	{"packages": [{
//	  "bind": {"host": "webhook.site"},
//	  "decision": "deny",
//	  "justification": "request capture service"
//	}]}
//
// Bindings: argv_prefix (categorical command family) | argv_exact |
// host (exact or "*.suffix") | path (writable directory) | tool.
// Validation rules:
//
//   - match/not_match examples self-test AT LOAD (argv_prefix bindings);
//     a file that fails parsing, validation, or self-testing is rejected
//     whole.
//   - Only explicit deny/ask rules (all bindings) and host allow/deny
//     rules are supported. Non-host allow rules are ignored on load, and
//     project-layer allow rules are always ignored — an untrusted
//     checkout may only tighten, never loosen.
//   - Legacy grant objects are rejected strictly (unknown JSON fields):
//     old files must not resurrect capability grants.
package permission

import (
	"bytes"
	_ "embed"
	"encoding/json"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
	workspacepkg "github.com/liubang/playground/go/pl/loom/internal/workspace"
)

// packageFile is the on-disk shape of one *.json package file.
type packageFile struct {
	Packages []packageJSON `json:"packages"`
}

// packageJSON is the serialized form of one Package.
type packageJSON struct {
	Bind          bindingJSON   `json:"bind"`
	Decision      string        `json:"decision"`
	Consequence   string        `json:"consequence,omitempty"`
	Justification string        `json:"justification,omitempty"`
	Match         []ArgvExample `json:"match,omitempty"`
	NotMatch      []ArgvExample `json:"not_match,omitempty"`
}

// bindingJSON selects the binding kind by which field is present.
type bindingJSON struct {
	ArgvPrefix []string `json:"argv_prefix,omitempty"`
	ArgvExact  []string `json:"argv_exact,omitempty"`
	Host       string   `json:"host,omitempty"`
	Path       string   `json:"path,omitempty"`
	Tool       string   `json:"tool,omitempty"`
}

// ArgvExample is one self-test invocation: a token array or a bare string.
type ArgvExample []string

// UnmarshalJSON accepts both ["go","test"] and "go test".
func (e *ArgvExample) UnmarshalJSON(data []byte) error {
	var tokens []string
	if err := json.Unmarshal(data, &tokens); err == nil {
		*e = tokens
		return nil
	}
	var s string
	if err := json.Unmarshal(data, &s); err != nil {
		return fmt.Errorf("example must be a string or a string array")
	}
	*e = strings.Fields(s)
	return nil
}

// builtinJSON is the curated host allow/deny set used by the egress proxy.
//
//go:embed builtin.json
var builtinJSON []byte

// builtinSource marks packages that came from the embedded set.
const builtinSource = "builtin"

// LoadBuiltinPackages parses and self-tests the embedded host policy. A
// broken embedded package is a build-time bug, so the error is fatal to
// the caller.
func LoadBuiltinPackages() ([]Package, error) {
	pkgs, err := parsePackageFile(builtinJSON, builtinSource)
	if err != nil {
		return nil, fmt.Errorf("parse embedded builtin packages: %w", err)
	}
	for i := range pkgs {
		pkgs[i].Scope = ScopeBuiltin
		if pkgs[i].Bind.Kind != BindHost {
			return nil, fmt.Errorf("embedded builtin packages: %v must bind a host", pkgs[i].Bind)
		}
		switch pkgs[i].Decision {
		case domain.DecisionAllow, domain.DecisionDeny:
		default:
			return nil, fmt.Errorf("embedded builtin packages: %v must be allow or deny", pkgs[i].Bind)
		}
	}
	return pkgs, nil
}

// LoadPackageSets loads packages from the user layer (trusted) and the
// project layer (untrusted). Every file is validated; a file that fails
// is rejected whole and reported in the returned error slice — loading
// continues with the remaining files.
//
// Deny/ask rules from both layers are kept. Host allow/deny rules from
// the user layer are kept for the egress proxy. Non-host allows are
// ignored, and every project-layer allow is ignored so an untrusted
// checkout can only tighten policy.
func LoadPackageSets(userDir, projectDir string) ([]Package, []error) {
	var out []Package
	var errs []error
	load := func(dir string, scope Scope) {
		if dir == "" {
			return
		}
		entries, err := os.ReadDir(dir)
		if err != nil {
			if !os.IsNotExist(err) {
				errs = append(errs, fmt.Errorf("read packages dir %s: %w", dir, err))
			}
			return
		}
		var names []string
		for _, e := range entries {
			if !e.IsDir() && strings.HasSuffix(e.Name(), ".json") {
				names = append(names, e.Name())
			}
		}
		sort.Strings(names)
		for _, name := range names {
			path := filepath.Join(dir, name)
			data, err := os.ReadFile(path)
			if err != nil {
				errs = append(errs, fmt.Errorf("read package file %s: %w", path, err))
				continue
			}
			pkgs, err := parsePackageFile(data, path)
			if err != nil {
				errs = append(errs, err)
				continue
			}
			for _, p := range pkgs {
				if p.Decision == domain.DecisionAllow {
					if scope == ScopeProject {
						continue // untrusted layer: tighten-only
					}
					if p.Bind.Kind != BindHost {
						continue // only host allows are consumed, by the egress proxy
					}
				}
				p.Scope = scope
				out = append(out, p)
			}
		}
	}
	load(userDir, ScopeUser)
	load(projectDir, ScopeProject)
	return out, errs
}

// RulesDirProject is the project-layer rule directory of a workspace.
func RulesDirProject(workspaceRoot string) string {
	return filepath.Join(workspaceRoot, ".loom", "rules")
}

// parsePackageFile parses and validates one package file strictly. Unknown
// fields (notably legacy "grant" objects) are rejected.
func parsePackageFile(data []byte, source string) ([]Package, error) {
	var f packageFile
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&f); err != nil {
		return nil, fmt.Errorf("parse package file %s: %w", source, err)
	}
	out := make([]Package, 0, len(f.Packages))
	for i, pj := range f.Packages {
		p, err := pj.materialize(source)
		if err != nil {
			return nil, fmt.Errorf("package file %s: package #%d: %w", source, i+1, err)
		}
		out = append(out, p)
	}
	return out, nil
}

// materialize validates one serialized package and normalizes its
// binding (host lowercase, path canonicalized and sensitive-checked).
func (pj packageJSON) materialize(source string) (Package, error) {
	bind, err := pj.Bind.materialize()
	if err != nil {
		return Package{}, err
	}
	p := Package{
		Bind:          bind,
		Decision:      domain.Decision(pj.Decision),
		Justification: pj.Justification,
		Source:        source,
	}
	switch p.Decision {
	case domain.DecisionAllow, domain.DecisionAsk, domain.DecisionDeny:
	default:
		return Package{}, fmt.Errorf("decision must be allow|ask|deny, got %q", pj.Decision)
	}
	if _, err := ParseConsequence(pj.Consequence); err != nil {
		return Package{}, err
	}
	if err := p.selfTest(pj.Match, pj.NotMatch); err != nil {
		return Package{}, err
	}
	return p, nil
}

// materialize normalizes the binding, enforcing exactly-one-kind.
func (bj bindingJSON) materialize() (Binding, error) {
	set := 0
	for _, present := range []bool{
		len(bj.ArgvPrefix) > 0, len(bj.ArgvExact) > 0,
		bj.Host != "", bj.Path != "", bj.Tool != "",
	} {
		if present {
			set++
		}
	}
	if set != 1 {
		return Binding{}, fmt.Errorf("bind must set exactly one of argv_prefix, argv_exact, host, path, tool")
	}
	switch {
	case len(bj.ArgvPrefix) > 0:
		return Binding{Kind: BindArgv, Argv: append([]string(nil), bj.ArgvPrefix...)}, nil
	case len(bj.ArgvExact) > 0:
		return Binding{Kind: BindArgvExact, Argv: append([]string(nil), bj.ArgvExact...)}, nil
	case bj.Host != "":
		host, err := normalizeHostPattern(bj.Host)
		if err != nil {
			return Binding{}, err
		}
		return Binding{Kind: BindHost, Host: host}, nil
	case bj.Path != "":
		path, err := normalizePackagePath(bj.Path)
		if err != nil {
			return Binding{}, err
		}
		return Binding{Kind: BindPath, Path: path}, nil
	default:
		tool, err := normalizeToolName(bj.Tool)
		if err != nil {
			return Binding{}, err
		}
		return Binding{Kind: BindTool, Tool: tool}, nil
	}
}

// selfTest runs the match/not_match examples (argv_prefix bindings only).
func (p Package) selfTest(match, notMatch []ArgvExample) error {
	if p.Bind.Kind != BindArgv {
		if len(match) > 0 || len(notMatch) > 0 {
			return fmt.Errorf("match/not_match self-tests only apply to argv_prefix bindings")
		}
		return nil
	}
	for _, ex := range match {
		if !argvBindsPrefix(ex, p.Bind.Argv) {
			return fmt.Errorf("self-test: match example %v does not hit %v", []string(ex), p.Bind.Argv)
		}
	}
	for _, ex := range notMatch {
		if argvBindsPrefix(ex, p.Bind.Argv) {
			return fmt.Errorf("self-test: not_match example %v hits %v", []string(ex), p.Bind.Argv)
		}
	}
	return nil
}

// normalizeHostPattern canonicalizes a host or "*.suffix" pattern:
// scheme and port are stripped, everything lowercased.
func normalizeHostPattern(raw string) (string, error) {
	h := strings.TrimSpace(strings.ToLower(raw))
	if h == "" {
		return "", fmt.Errorf("host pattern is empty")
	}
	wildcard := strings.HasPrefix(h, "*.")
	if wildcard {
		h = h[2:]
	}
	if strings.Contains(h, "://") {
		u, err := url.Parse(h)
		if err != nil || u.Hostname() == "" {
			return "", fmt.Errorf("host pattern %q is not a valid host or URL", raw)
		}
		h = u.Hostname()
	} else if host, _, err := net.SplitHostPort(h); err == nil {
		h = host
	} else if inner, ok := strings.CutPrefix(h, "["); ok && strings.HasSuffix(inner, "]") {
		h = strings.TrimSuffix(inner, "]")
	}
	host, err := domain.CanonicalHost(h)
	if err != nil || strings.ContainsAny(host, "?# \t\r\n") {
		return "", fmt.Errorf("host pattern %q is not a valid host", raw)
	}
	if wildcard {
		return "*." + host, nil
	}
	return host, nil
}

// normalizePackagePath canonicalizes a binding path: "~" expands, the result
// must be absolute and non-root, symlinks resolve, and any path that IS
// sensitive or COVERS a sensitive location is refused — a path rule must
// never reopen what the sensitive list closes.
func normalizePackagePath(p string) (string, error) {
	expanded := expandTilde(p)
	if !filepath.IsAbs(expanded) {
		return "", fmt.Errorf("path %q is not absolute", p)
	}
	canonical := workspacepkg.Canonicalize(expanded)
	if filepath.Dir(canonical) == canonical {
		return "", fmt.Errorf("path %q must not be the filesystem root", p)
	}
	if workspacepkg.CoversSensitiveLocation(canonical) {
		return "", fmt.Errorf("path %q is or covers a sensitive location", p)
	}
	return canonical, nil
}

// toolNameToken is the canonical tool-name shape (snake_case).
var toolNameToken = regexp.MustCompile(`^[a-z][a-z0-9_]*$`)

// normalizeToolName validates and canonicalizes a tool name.
func normalizeToolName(name string) (string, error) {
	n := strings.ToLower(strings.TrimSpace(name))
	if !toolNameToken.MatchString(n) {
		return "", fmt.Errorf("tool name %q is not a valid snake_case tool name", name)
	}
	return n, nil
}
