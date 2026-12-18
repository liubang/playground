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

// argv-level helpers shared by package binding and command derivation:
// exact-token prefix matching and trusted-directory basename normalization.
package permission

import (
	"os"
	"path/filepath"
	"strings"
)

// ArgvHasPrefix reports whether argv starts with prefix (exact tokens).
func ArgvHasPrefix(argv, prefix []string) bool {
	if len(prefix) == 0 || len(argv) < len(prefix) {
		return false
	}
	for i := range prefix {
		if argv[i] != prefix[i] {
			return false
		}
	}
	return true
}

// stringSliceEqual compares two token slices exactly.
func stringSliceEqual(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// trustedProgramDirs are candidate system directories whose executables
// may resolve through basename bindings (/bin/ls → ls) — but only after
// a runtime check proves the directory is trustworthy
// (isTrustedProgramDir). Anything else must match bindings by full
// path: an attacker-writable directory must never gain basename trust
// (an evil /tmp/ls is NOT ls).
var trustedProgramDirs = []string{
	"/bin", "/sbin", "/usr/bin", "/usr/sbin",
	"/usr/local/bin", "/usr/local/sbin", "/opt/homebrew/bin",
}

// isTrustedProgramDir reports whether dir is a candidate directory whose
// ownership and permissions actually justify basename trust: it must be
// root-owned and not writable by group or others. A static allowlist is
// not enough — /opt/homebrew/bin is owned by the daily login user (and
// group-writable) on any Homebrew machine, so a trojaned binary there
// would otherwise inherit the trust of bare-name bindings.
func isTrustedProgramDir(dir string) bool {
	listed := false
	for _, d := range trustedProgramDirs {
		if dir == d {
			listed = true
			break
		}
	}
	if !listed {
		return false
	}
	info, err := os.Stat(dir)
	if err != nil || !info.IsDir() {
		return false
	}
	return info.Mode().Perm()&0o022 == 0 && dirOwnedByRoot(info)
}

// normalizeTrustedArgv rewrites argv[0] to its basename when it lives in
// a verified trusted system directory, so bare-name bindings match
// absolute invocations. ok=false when no normalization applies.
func normalizeTrustedArgv(argv []string) ([]string, bool) {
	if len(argv) == 0 {
		return nil, false
	}
	dir := filepath.Dir(argv[0])
	base := filepath.Base(argv[0])
	if base == argv[0] {
		return nil, false // already bare
	}
	if isTrustedProgramDir(dir) {
		return append([]string{base}, argv[1:]...), true
	}
	return nil, false
}

// argvBindsPrefix reports whether argv matches a categorical prefix
// binding, honoring trusted-directory basename normalization on the
// first token.
func argvBindsPrefix(argv, prefix []string) bool {
	if ArgvHasPrefix(argv, prefix) {
		return true
	}
	if normalized, ok := normalizeTrustedArgv(argv); ok {
		return ArgvHasPrefix(normalized, prefix)
	}
	return false
}

// neverPersistPrograms are programs destructive at any target, used by
// indirect executors (find -exec/xargs) to keep the destructive
// consequence when the payload names one of them.
var neverPersistPrograms = map[string]struct{}{
	"rm": {}, "rmdir": {}, "unlink": {}, "sudo": {}, "su": {}, "doas": {},
	"dd": {}, "mkfs": {}, "shred": {}, "fdisk": {}, "diskutil": {},
	"newfs_hfs": {}, "hdiutil": {},
}

// scriptFileToken reports whether arg looks like a script path rather
// than inline code or a flag.
func scriptFileToken(arg string) bool {
	if strings.ContainsAny(arg, `/\`) {
		return true
	}
	for _, ext := range []string{".js", ".mjs", ".cjs", ".ts", ".py", ".rb", ".pl"} {
		if strings.HasSuffix(arg, ext) {
			return true
		}
	}
	return false
}
