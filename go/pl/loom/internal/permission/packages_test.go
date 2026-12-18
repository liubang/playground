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

package permission

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/liubang/playground/go/pl/loom/internal/domain"
)

// writePackageFile writes one package file into dir.
func writePackageFile(t *testing.T, dir, name, content string) {
	t.Helper()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestLoadBuiltinPackages(t *testing.T) {
	pkgs, err := LoadBuiltinPackages()
	if err != nil {
		t.Fatalf("builtin packages must load: %v", err)
	}
	if len(pkgs) == 0 {
		t.Fatal("builtin set must not be empty")
	}
	for _, p := range pkgs {
		if p.Scope != ScopeBuiltin {
			t.Errorf("builtin package scope = %v, want builtin", p.Scope)
		}
		if p.Bind.Kind != BindHost {
			t.Errorf("builtin package %v must bind a host", p.Bind)
		}
		if p.Decision != domain.DecisionAllow && p.Decision != domain.DecisionDeny {
			t.Errorf("builtin package %v decision = %s, want allow or deny", p.Bind, p.Decision)
		}
	}
}

func TestLoadPackageSetsLayers(t *testing.T) {
	userDir := t.TempDir()
	projectDir := t.TempDir()
	writePackageFile(t, userDir, "user.json", `{"packages": [
	  {"bind": {"host": "docs.example.com"}, "decision": "allow", "justification": "docs"},
	  {"bind": {"host": "webhook.site"}, "decision": "deny", "justification": "exfil"},
	  {"bind": {"argv_prefix": ["rm"]}, "decision": "deny"},
	  {"bind": {"argv_prefix": ["git", "push"]}, "decision": "ask", "justification": "confirm push"},
	  {"bind": {"argv_prefix": ["go", "test"]}, "decision": "allow"}
	]}`)
	writePackageFile(t, projectDir, "proj.json", `{"packages": [
	  {"bind": {"argv_prefix": ["make", "deploy"]}, "decision": "allow"},
	  {"bind": {"host": "project.example.com"}, "decision": "allow"},
	  {"bind": {"argv_prefix": ["rm"]}, "decision": "deny", "justification": "no rm"},
	  {"bind": {"argv_prefix": ["kubectl", "delete"]}, "decision": "ask"}
	]}`)

	pkgs, errs := LoadPackageSets(userDir, projectDir)
	if len(errs) != 0 {
		t.Fatalf("expected no load warnings, got %v", errs)
	}
	var (
		userHostAllow, userHostDeny, userArgvDeny, userAsk bool
		userNonHostAllow                                   bool
		projArgvAllow, projHostAllow                       bool
		projDeny, projAsk                                  bool
	)
	for _, p := range pkgs {
		switch {
		case p.Scope == ScopeUser && p.Bind.Kind == BindHost && p.Bind.Host == "docs.example.com" && p.Decision == domain.DecisionAllow:
			userHostAllow = true
		case p.Scope == ScopeUser && p.Bind.Kind == BindHost && p.Bind.Host == "webhook.site" && p.Decision == domain.DecisionDeny:
			userHostDeny = true
		case p.Scope == ScopeUser && p.Bind.Kind == BindArgv && len(p.Bind.Argv) == 1 && p.Bind.Argv[0] == "rm" && p.Decision == domain.DecisionDeny:
			userArgvDeny = true
		case p.Scope == ScopeUser && p.Bind.Kind == BindArgv && len(p.Bind.Argv) == 2 && p.Bind.Argv[1] == "push" && p.Decision == domain.DecisionAsk:
			userAsk = true
		case p.Scope == ScopeUser && p.Decision == domain.DecisionAllow && p.Bind.Kind != BindHost:
			userNonHostAllow = true
		case p.Scope == ScopeProject && p.Decision == domain.DecisionAllow && p.Bind.Kind != BindHost:
			projArgvAllow = true
		case p.Scope == ScopeProject && p.Decision == domain.DecisionAllow:
			projHostAllow = true
		case p.Scope == ScopeProject && p.Bind.Kind == BindArgv && len(p.Bind.Argv) == 2 && p.Bind.Argv[1] == "deploy":
			projArgvAllow = true
		case p.Scope == ScopeProject && p.Bind.Kind == BindHost && p.Bind.Host == "project.example.com":
			projHostAllow = true
		case p.Scope == ScopeProject && p.Bind.Kind == BindArgv && len(p.Bind.Argv) == 1 && p.Bind.Argv[0] == "rm" && p.Decision == domain.DecisionDeny:
			projDeny = true
		case p.Scope == ScopeProject && p.Bind.Kind == BindArgv && len(p.Bind.Argv) == 2 && p.Bind.Argv[1] == "delete" && p.Decision == domain.DecisionAsk:
			projAsk = true
		}
	}
	if !userHostAllow || !userHostDeny || !userArgvDeny || !userAsk {
		t.Errorf("user rules missing: hostAllow=%v hostDeny=%v argvDeny=%v ask=%v",
			userHostAllow, userHostDeny, userArgvDeny, userAsk)
	}
	if userNonHostAllow {
		t.Error("non-host allow rule must be ignored")
	}
	if projArgvAllow || projHostAllow {
		t.Errorf("project-layer allow must be ignored: argv=%v host=%v", projArgvAllow, projHostAllow)
	}
	if !projDeny || !projAsk {
		t.Errorf("project deny/ask must be kept: deny=%v ask=%v", projDeny, projAsk)
	}
	if len(pkgs) != 6 {
		t.Errorf("loaded %d packages, want 6: %+v", len(pkgs), pkgs)
	}
}

func TestRulesDirProject(t *testing.T) {
	got := RulesDirProject("/ws/project")
	want := filepath.Join("/ws/project", ".loom", "rules")
	if got != want {
		t.Fatalf("RulesDirProject = %q, want %q", got, want)
	}
}

func TestPackageSelfTest(t *testing.T) {
	dir := t.TempDir()
	writePackageFile(t, dir, "bad.json", `{"packages": [
	  {"bind": {"argv_prefix": ["go", "test"]}, "decision": "deny",
	   "match": ["go run ."]}
	]}`)
	_, errs := LoadPackageSets(dir, "")
	if len(errs) != 1 {
		t.Fatalf("a failing self-test must reject the file: %v", errs)
	}
	dir = t.TempDir()
	writePackageFile(t, dir, "good.json", `{"packages": [
	  {"bind": {"argv_prefix": ["git", "push"]}, "decision": "ask",
	   "match": ["git push origin main"], "not_match": ["git status"]}
	]}`)
	pkgs, errs := LoadPackageSets(dir, "")
	if len(errs) != 0 || len(pkgs) != 1 {
		t.Fatalf("valid self-test = %d packages, errs=%v", len(pkgs), errs)
	}
}

func TestRejectLegacyGrantsAndInvalidRules(t *testing.T) {
	cases := []struct {
		name    string
		content string
	}{
		{
			name:    "legacy allow grant",
			content: `{"packages": [{"bind": {"argv_prefix": ["git", "push"]}, "decision": "allow", "grant": {"network_full": true}}]}`,
		},
		{
			name:    "legacy deny grant",
			content: `{"packages": [{"bind": {"argv_prefix": ["rm"]}, "decision": "deny", "grant": {"unsandboxed": true}}]}`,
		},
		{
			name:    "legacy v2 top-level sections",
			content: `{"rules": [{"argv_prefix": ["go", "test"], "decision": "allow"}], "domains": [{"host": "example.com", "decision": "deny"}]}`,
		},
		{
			name:    "invalid decision",
			content: `{"packages": [{"bind": {"host": "example.com"}, "decision": "maybe"}]}`,
		},
		{
			name:    "multiple binding kinds",
			content: `{"packages": [{"bind": {"host": "example.com", "tool": "web_fetch"}, "decision": "ask"}]}`,
		},
		{
			name:    "invalid host",
			content: `{"packages": [{"bind": {"host": "a b.com"}, "decision": "deny"}]}`,
		},
		{
			name:    "relative path",
			content: `{"packages": [{"bind": {"path": "notes"}, "decision": "deny"}]}`,
		},
		{
			name:    "root path",
			content: `{"packages": [{"bind": {"path": "/"}, "decision": "deny"}]}`,
		},
		{
			name:    "invalid tool name",
			content: `{"packages": [{"bind": {"tool": "Bad Tool"}, "decision": "ask"}]}`,
		},
		{
			name:    "unknown field",
			content: `{"packages": [{"bind": {"host": "example.com"}, "decision": "deny", "extra": true}]}`,
		},
		{
			name:    "invalid consequence",
			content: `{"packages": [{"bind": {"host": "example.com"}, "decision": "deny", "consequence": "bogus"}]}`,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			writePackageFile(t, dir, "rule.json", tc.content)
			pkgs, errs := LoadPackageSets(dir, "")
			if len(errs) == 0 {
				t.Fatalf("expected validation error, got packages %+v", pkgs)
			}
			if len(pkgs) != 0 {
				t.Fatalf("invalid file must be rejected whole, loaded %+v", pkgs)
			}
		})
	}
}

func TestPackageSetAddPackages(t *testing.T) {
	set := NewPackageSet()
	pkg := Package{
		Bind:     Binding{Kind: BindHost, Host: "example.com"},
		Decision: domain.DecisionAllow,
		Scope:    ScopeUser,
	}
	set.Add(pkg)
	got := set.Packages()
	if len(got) != 1 || got[0].Bind.Host != "example.com" {
		t.Fatalf("Packages() = %+v", got)
	}
	got[0] = Package{}
	if again := set.Packages(); len(again) != 1 || again[0].Bind.Host != "example.com" {
		t.Fatalf("Packages() must return a copy: %+v", again)
	}
}

func TestNormalizeHostPattern(t *testing.T) {
	tests := map[string]string{
		"Example.COM":                         "example.com",
		"https://example.com/path":            "example.com",
		"example.com:8080":                    "example.com",
		"*.Example.com":                       "*.example.com",
		"example.com.":                        "example.com",
		"https://[0:0:0:0:0:0:0:1]:8080/path": "::1",
		"[::1]:8080":                          "::1",
		"::1":                                 "::1",
		"::ffff:127.0.0.1":                    "127.0.0.1",
	}
	for in, want := range tests {
		got, err := normalizeHostPattern(in)
		if err != nil || got != want {
			t.Errorf("normalizeHostPattern(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
	for _, bad := range []string{"", "*.", "a b.com", "/path"} {
		if _, err := normalizeHostPattern(bad); err == nil {
			t.Errorf("normalizeHostPattern(%q) must fail", bad)
		}
	}
}

func TestHostMatchesPattern(t *testing.T) {
	if !hostMatchesPattern("example.com", "example.com") {
		t.Error("exact host must match")
	}
	if !hostMatchesPattern("::1", "0:0:0:0:0:0:0:1") || !hostMatchesPattern("127.0.0.1", "::ffff:127.0.0.1") {
		t.Error("equivalent IP literals must match exact host rules")
	}
	if hostMatchesPattern("example.com", "sub.example.com") {
		t.Error("exact host must not match subdomain")
	}
	if !hostMatchesPattern("*.example.com", "a.b.example.com") {
		t.Error("wildcard must match nested subdomain")
	}
	if hostMatchesPattern("*.example.com", "example.com") {
		t.Error("wildcard must not match the apex")
	}
	if hostMatchesPattern("*.example.com", "notexample.com") {
		t.Error("wildcard must not match a suffix-sharing stranger")
	}
}

func TestParseConsequence(t *testing.T) {
	for _, s := range []string{"", "confined", "local-destructive", "shared-state", "shared-destructive"} {
		if _, err := ParseConsequence(s); err != nil {
			t.Errorf("ParseConsequence(%q) = %v", s, err)
		}
	}
	if _, err := ParseConsequence("bogus"); err == nil {
		t.Error("bogus consequence must fail")
	}
}

// BenchmarkDecideEgress measures the per-connection policy decision as
// the ruleset grows — every proxied connection pays it.
func BenchmarkDecideEgress(b *testing.B) {
	for _, rules := range []int{0, 100, 1000} {
		b.Run(fmt.Sprintf("rules=%d", rules), func(b *testing.B) {
			set := NewPackageSet()
			pkgs := make([]Package, 0, rules)
			for i := range rules {
				pkgs = append(pkgs, Package{
					Bind:     Binding{Kind: BindHost, Host: fmt.Sprintf("host-%d.example.com", i)},
					Decision: domain.DecisionAllow,
					Scope:    ScopeUser,
				})
			}
			set.Add(pkgs...)
			b.ResetTimer()
			for b.Loop() {
				_, _, _, _ = set.DecideEgress("api.example.com", "/ws", false)
			}
		})
	}
}
