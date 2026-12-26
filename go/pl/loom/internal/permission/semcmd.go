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

// Semantic command understanding: for the command families that dominate
// real usage, the effect is derived from the command's SEMANTICS — its
// subcommand, normalized options, and target shape — not from matching
// text patterns. A deriver only answers for the forms it fully
// understands (whitelist-shaped parsing); anything else returns ok=false
// and the step degrades to unprovable, which is a bookkeeping state, not
// a verdict: unprovable + sandbox-confined still runs silently, while
// unprovable + boundary-crossing asks with the unprovability disclosed.
package permission

import (
	"strings"

	"github.com/liubang/playground/go/pl/loom/internal/process"
)

// semDeriveFunc derives one statically-resolved step's effect. ok=false
// means the invocation uses a form the table cannot fully explain.
// env carries the sandbox roots for boundary judgments (rm's
// outside-the-roots targets); most derivers ignore it.
type semDeriveFunc func(argv []string, env DeriveEnv) (Effect, bool)

// semTable maps program basenames to their semantic deriver. Programs
// NOT listed here derive to the generic unprovable-confined effect:
// the sandbox bounds them, and any declared boundary crossing is judged
// on the declaration alone.
//
// The map is populated in init: several derivers recurse through
// deriveStepRec (find -exec, xargs), which would otherwise form an
// initialization cycle (table → deriver → deriveStepRec → table).
var semTable map[string]semDeriveFunc

func init() {
	semTable = map[string]semDeriveFunc{
		// git family (subcommand semantics, full option grammar)
		"git": semDeriveGit,
		// read-only file viewers (credential-path read indicator)
		"cat": semDeriveFileRead, "head": semDeriveFileRead,
		"tail": semDeriveFileRead, "nl": semDeriveFileRead,
		"od": semDeriveFileRead,
		// destructive-at-target filesystem programs
		"rm": semDeriveRm, "rmdir": semDeriveRm, "unlink": semDeriveRm,
		"chmod": semDeriveChmod, "chown": semDeriveChmod, "chgrp": semDeriveChmod,
		// destructive-at-any-target programs
		"dd": semDeriveAlwaysDestructive, "mkfs": semDeriveAlwaysDestructive,
		"shred": semDeriveAlwaysDestructive, "fdisk": semDeriveAlwaysDestructive,
		"diskutil": semDeriveAlwaysDestructive, "newfs_hfs": semDeriveAlwaysDestructive,
		"hdiutil": semDeriveAlwaysDestructive,
		// privilege escalation
		"sudo": semDerivePrivilegeEscalation, "su": semDerivePrivilegeEscalation,
		"doas": semDerivePrivilegeEscalation,
		// network tools
		"curl": semDeriveCurl, "wget": semDeriveWget,
		"nc": semDeriveNetcat, "ncat": semDeriveNetcat, "netcat": semDeriveNetcat,
		"scp": semDeriveScp, "rsync": semDeriveRsync, "ssh": semDeriveSSH,
		// interpreters (eval forms, script files, stdin programs)
		"python": semDeriveInterpreter, "python3": semDeriveInterpreter,
		"node": semDeriveInterpreter, "ruby": semDeriveInterpreter, "perl": semDeriveInterpreter,
		// indirect executors
		"find": semDeriveFind, "xargs": semDeriveXargs,
		// macOS automation / persistence surfaces
		"osascript": semDeriveOsascript, "launchctl": semDeriveLaunchctl,
		"crontab": semDeriveCrontab,
		// package managers / build entry points with shared-state forms
		"npm": semDeriveNpm, "pnpm": semDeriveNpm, "yarn": semDeriveNpm,
		"go": semDeriveGo, "docker": semDeriveDocker, "kubectl": semDeriveKubectl,
	}
}

// maxDeriveDepth bounds recursive derivation (find -exec find ...,
// wrapper chains) so a pathological command cannot recurse forever.
const maxDeriveDepth = 8

// deriveStep computes one plan step's effect.
func deriveStep(step ExecStep, env DeriveEnv) Effect {
	return deriveStepRec(step, 0, env)
}

func deriveStepRec(step ExecStep, depth int, env DeriveEnv) Effect {
	if depth > maxDeriveDepth {
		return Effect{Proven: false, Reason: "command nesting too deep to analyze"}
	}
	if len(step.Argv) == 0 {
		return Effect{Proven: false, Reason: "command words contain dynamic expansions"}
	}
	argv := step.Argv
	base := programBase(argv[0])

	// A program that executes its stdin gets that checked first: the
	// stdin content is the program, and it is not in the argv.
	if step.Stdin != process.StdinNone {
		if e, handled := deriveStdinProgram(base, step); handled {
			return e
		}
	}

	// A nested shell -c invocation (inside a pipe, a substitution, or
	// after a wrapper): analyze the inner script recursively instead
	// of treating the shell as an opaque program.
	if process.IsShellProgram(argv[0]) {
		if script, ok := process.ShellScriptForm(argv); ok {
			sub := normalizeShellScript(script, argv, depth)
			return derivePlan(sub, depth+1, env)
		}
		return Effect{
			Proven: false,
			Reason: base + " invocation is not an analyzable -c form (script file or unrecognized options)",
		}
	}

	// Strip wrappers that will execute an operand. Keep the stdin shape:
	// `curl x | env sh` still feeds sh's stdin.
	if rest, ok := stripWrapper(base, argv[1:]); ok {
		return deriveStepRec(ExecStep{
			Argv:          rest,
			Stdin:         step.Stdin,
			Heredoc:       step.Heredoc,
			HeredocStatic: step.HeredocStatic,
		}, depth+1, env)
	}

	if derive, ok := semTable[base]; ok {
		e, explained := derive(argv, env)
		if !explained {
			return Effect{
				Proven: false,
				Reason: base + " invocation uses an option form the semantic table cannot fully explain",
			}
		}
		return e
	}
	return Effect{
		Proven: false,
		Reason: "unrecognized program " + base + " — effects not provable from argv",
	}
}

// deriveStdinProgram handles commands whose stdin IS the program: a pipe,
// heredoc, or here-string feeding an interpreter. Shell consumers with a
// static heredoc never reach here — NormalizeExec already inlined the
// body. ok=false means stdin is data for this command (a script file was
// given), and derivation continues normally.
func deriveStdinProgram(base string, step ExecStep) (Effect, bool) {
	if _, interpreter := stdinExecPrograms[base]; !interpreter {
		return Effect{}, false
	}
	if consumerUsesArgvProgram(base, step.Argv) {
		return Effect{}, false
	}
	reason := base + " executes a program arriving on stdin — content not statically analyzable"
	switch step.Stdin {
	case process.StdinHeredoc:
		reason = base + " executes a heredoc-fed program whose content is not statically analyzable"
	case process.StdinWord:
		reason = base + " executes a here-string program whose content is not statically analyzable"
	}
	if step.Stdin == process.StdinHeredoc && step.HeredocStatic {
		// A static heredoc is part of the full command seen by the
		// reviewer, like -c inline code. The analyzer cannot prove what
		// it does, but the program is not opaque like runtime stdin.
		return Effect{Proven: false, Reason: reason}, true
	}
	return Effect{
		Proven:        false,
		Reason:        reason,
		OpaquePayload: true,
		Indicators:    []string{base + " executes program text from its stdin (pipe/heredoc) — the code cannot be screened"},
	}, true
}

// stdinExecPrograms are shells and interpreters that execute their stdin
// when invoked without a script file.
var stdinExecPrograms = map[string]struct{}{
	"sh": {}, "bash": {}, "zsh": {}, "dash": {}, "ksh": {}, "fish": {},
	"python": {}, "python3": {}, "node": {}, "perl": {}, "ruby": {},
}

// consumerUsesArgvProgram reports whether the command selects its program
// from argv (inline code, a module, or a script file) or only prints info.
// A bare "-" is a stdin marker, and a shell's -s flag forces stdin
// execution even when arguments follow.
func consumerUsesArgvProgram(program string, argv []string) bool {
	if len(argv) < 2 {
		return false
	}
	if isPythonProgram(program) {
		return pythonUsesArgvProgram(argv[1:])
	}
	isShell := process.IsShellProgram(program)
	for _, arg := range argv[1:] {
		if arg == "-" {
			return false // explicit stdin marker
		}
		if strings.HasPrefix(arg, "-") {
			if arg == "--eval" {
				return true
			}
			if !strings.HasPrefix(arg, "--") {
				letters := arg[1:]
				if strings.ContainsRune(letters, 'c') || strings.ContainsRune(letters, 'e') {
					return true // inline eval: the program is in argv
				}
				if isShell && strings.ContainsRune(letters, 's') {
					return false // -s forces stdin execution
				}
			}
			continue
		}
		if isShell {
			return true // first positional is the script file
		}
		return scriptFileToken(arg)
	}
	return false
}

func isPythonProgram(program string) bool {
	return program == "python" || program == "python3"
}

// pythonUsesArgvProgram follows Python's option parsing up to the program
// selector. -W and -X consume a value, which must not be mistaken for a
// selector; -i can read code from stdin after running a program.
func pythonUsesArgvProgram(args []string) bool {
nextArg:
	for i := 0; i < len(args); i++ {
		arg := args[i]
		switch arg {
		case "-":
			return false
		case "--":
			return i+1 < len(args) && args[i+1] != "-"
		case "--help", "--help-env", "--help-xoptions", "--help-all", "--version":
			return true
		case "--check-hash-based-pycs":
			i++
			continue
		}
		if !strings.HasPrefix(arg, "-") {
			return true // Python script filenames need not have an extension.
		}
		for j, opt := range arg[1:] {
			switch opt {
			case 'c', 'm':
				return j+2 < len(arg) || i+1 < len(args)
			case 'W', 'X':
				if j+2 == len(arg) {
					i++
				}
				continue nextArg
			case 'h', '?', 'V':
				return true
			case 'b', 'B', 'd', 'E', 'I', 'O', 'P', 'q', 's', 'S', 'u', 'v', 'x':
				// Ordinary interpreter flags, no value.
			default:
				return false // Includes -i and options we cannot classify.
			}
		}
	}
	return false
}

// stripWrapper peels one wrapper program (env, nice, nohup, timeout,
// stdbuf, time, command, builtin) off argv, returning the wrapped
// command. ok=false when argv is not a wrapper invocation. Unknown flag
// forms fail closed (ok=false → the wrapper itself is unrecognized →
// unprovable), never guessed.
func stripWrapper(base string, args []string) ([]string, bool) {
	switch base {
	case "env":
		// env [-i] [-u NAME]... [NAME=value]... cmd args...
		for i := 0; i < len(args); i++ {
			arg := args[i]
			switch {
			case arg == "-i" || arg == "--ignore-environment" || arg == "-0" || arg == "--null":
				continue
			case arg == "-u" || arg == "--unset":
				i++ // consumes the next token
			case strings.HasPrefix(arg, "--unset="):
				continue
			case strings.HasPrefix(arg, "-"):
				return nil, false // unknown env flag: do not guess
			case strings.Contains(arg, "="):
				continue // NAME=value assignment
			default:
				return args[i:], true
			}
		}
		return nil, false
	case "command":
		for i, arg := range args {
			if arg == "--" {
				return args[i+1:], i+1 < len(args)
			}
			if !strings.HasPrefix(arg, "-") || arg == "-" {
				return args[i:], true
			}
			for _, opt := range arg[1:] {
				if opt != 'p' {
					return nil, false // -v and -V look up operands, rather than running them.
				}
			}
		}
	case "nice", "nohup", "stdbuf", "timeout", "time", "builtin":
		skipPositional := base == "timeout"
		for i := 0; i < len(args); i++ {
			arg := args[i]
			if !strings.HasPrefix(arg, "-") {
				if skipPositional {
					skipPositional = false
					continue
				}
				return args[i:], true
			}
			switch base {
			case "nice":
				if arg == "-n" || arg == "--adjustment" {
					i++
				}
			case "stdbuf":
				if arg == "-i" || arg == "-o" || arg == "-e" {
					i++
				}
			case "timeout":
				if arg == "-k" || arg == "--kill-after" || arg == "-s" || arg == "--signal" {
					i++
				}
			}
		}
		return nil, false
	}
	return nil, false
}

// programBase renders a program token as its lowercase basename.
func programBase(program string) string {
	if idx := strings.LastIndexAny(program, `/\`); idx >= 0 {
		program = program[idx+1:]
	}
	return strings.ToLower(program)
}
