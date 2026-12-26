package mimir

import "base:intrinsics"
import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:text/regex"
import "core:time"

Tool_Exec_Proc :: #type proc(args_json: string, allocator: runtime.Allocator) -> (output: string, is_error: bool)

Tool :: struct {
	name:        string,
	description: string,
	schema_json: string, // Raw JSON Schema object for parameters / input_schema
	exec:        Tool_Exec_Proc,
}

// oh-my-pi aligned truncation & paging limits.
MAX_TOOL_OUTPUT_BYTES :: 50 * 1024
MAX_BASH_OUTPUT_BYTES :: 50 * 1024
DEFAULT_READ_LINES :: 300
DEFAULT_READ_MAX_LINES :: 3000
DEFAULT_READ_MAX_COLUMNS :: 768
RANGE_LEADING_CONTEXT_LINES :: 1
RANGE_TRAILING_CONTEXT_LINES :: 3
DEFAULT_READ_DIR_CHILD_LIMIT :: 12
MAX_GREP_LINE_LENGTH :: 512
MAX_GREP_FILE_BYTES :: 4 * 1024 * 1024
DEFAULT_LIST_LIMIT :: 200
DEFAULT_FIND_LIMIT :: 200
DEFAULT_GREP_FILE_LIMIT :: 20
DEFAULT_GREP_LIMIT :: 200
DEFAULT_GREP_PER_FILE_MULTI :: 10
DEFAULT_GREP_PER_FILE_SINGLE :: 50
DEFAULT_BASH_TIMEOUT_SECS :: 120
MAX_BASH_TIMEOUT_SECS :: 600
MAX_BASH_CAPTURE_BYTES :: 256 * 1024

// Thread-local active App pointer set while dispatching tools so long-running tools
// (like bash and subagent) can honor Ctrl-C cancellation and access parent config safely
// even when multiple tools or sub-agents execute in parallel threads.
@(private = "file", thread_local)
g_tool_active_app: ^App

tool_active_app :: proc() -> ^App {
	return g_tool_active_app
}

default_tools :: proc() -> []Tool {
	@(static) tools := [?]Tool{
		{
			name        = "read",
			description = "Read a text file or list a directory (2-level tree, children capped at 12). Put line selectors inline on path: 'file:50-120', 'file:50-', 'file:50+100', 'file:-60', comma lists 'file:10-30,90-110', or ':raw' verbatim. Single non-raw range adds 1 line before and 3 after. Bare file reads default to 300 lines (50KB max). Also accepts offset, limit, hashline.",
			schema_json = `{"type":"object","properties":{"path":{"type":"string"},"offset":{"type":"integer"},"limit":{"type":"integer"},"hashline":{"type":"boolean"}},"required":["path"]}`,
			exec        = tool_read,
		},
		{
			name        = "write",
			description = "Create or overwrite a file atomically with the given content (or pass append=true to append a chunk to an existing file).",
			schema_json = `{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"},"append":{"type":"boolean"}},"required":["path","content"]}`,
			exec        = tool_write,
		},
		{
			name        = "edit",
			description = "Replace text in a file atomically. Supports either exact substring replacement (old_text/new_text, optional replace_all) or hash-verified line range replacement (start_line/start_hash, optional end_line/end_hash, new_text) using anchors from read(hashline=true).",
			schema_json = `{"type":"object","properties":{"path":{"type":"string"},"old_text":{"type":"string"},"new_text":{"type":"string"},"replace_all":{"type":"boolean"},"start_line":{"type":"integer"},"start_hash":{"type":"string"},"end_line":{"type":"integer"},"end_hash":{"type":"string"}},"required":["path","new_text"]}`,
			exec        = tool_edit,
		},
		{
			name        = "list_dir",
			description = "List files and subdirectories in a directory (works without external shell utilities). Optional path (default '.'), recursive (bool), max_depth (int), limit (int).",
			schema_json = `{"type":"object","properties":{"path":{"type":"string"},"recursive":{"type":"boolean"},"max_depth":{"type":"integer"},"limit":{"type":"integer"}}}`,
			exec        = tool_list_dir,
		},
		{
			name        = "find_files",
			description = "Recursively find files matching a glob pattern (e.g. '*.odin', 'src/**/*.ts'). Optional path (default '.'), pattern (default '*'), limit (int).",
			schema_json = `{"type":"object","properties":{"path":{"type":"string"},"pattern":{"type":"string"},"limit":{"type":"integer"}}}`,
			exec        = tool_find_files,
		},
		{
			name        = "grep",
			description = "Search file contents by regex (default) or literal (literal=true). Supports ';'-separated paths in path (file, dir, or file:N-M), '!glob' exclusions, glob filter, ignore_case, context, files_only, skip (file pagination, 20 files/page), limit. Groups by file (10 matches/file across multiple files, 50 for one file).",
			schema_json = `{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"},"glob":{"type":"string"},"regex":{"type":"boolean"},"literal":{"type":"boolean"},"ignore_case":{"type":"boolean"},"context":{"type":"integer"},"files_only":{"type":"boolean"},"skip":{"type":"integer"},"limit":{"type":"integer"}},"required":["pattern"]}`,
			exec        = tool_grep,
		},
		{
			name        = "bash",
			description = "Execute a shell command using the OS shell (/bin/sh on POSIX, pwsh/powershell/cmd on Windows) and return stdout/stderr. Optional cwd (working directory), timeout in seconds (default 120, max 600), and sudo (boolean, POSIX only: run elevated via sudo with user confirmation instead of typing 'sudo' in command).",
			schema_json = `{"type":"object","properties":{"command":{"type":"string"},"cwd":{"type":"string"},"timeout":{"type":"integer"},"sudo":{"type":"boolean"}},"required":["command"]}`,
			exec        = tool_bash,
		},
		{
			name        = "subagent",
			description = "Spawn an isolated sub-agent for a focused subtask. mode='explore' (default, read-only, runs in parallel when called multiple times) or mode='worker' (full coding tools, runs sequentially, optional worktree=true for git worktree isolation). Optional label, model, max_turns (default 15, max 40).",
			schema_json = `{"type":"object","properties":{"prompt":{"type":"string"},"mode":{"type":"string","enum":["explore","worker"]},"label":{"type":"string"},"model":{"type":"string"},"max_turns":{"type":"integer"},"worktree":{"type":"boolean"}},"required":["prompt"]}`,
			exec        = tool_subagent,
		},
		{
			name        = "subagents",
			description = "Run a batch of isolated sub-agent tasks. Read-only 'explore' tasks execute concurrently (up to max_parallel, default 4); 'worker' tasks execute sequentially unless worktree=true (git worktree isolation allows safe parallel worker execution).",
			schema_json = `{"type":"object","properties":{"tasks":{"type":"array","items":{"type":"object","properties":{"prompt":{"type":"string"},"mode":{"type":"string","enum":["explore","worker"]},"label":{"type":"string"},"model":{"type":"string"},"max_turns":{"type":"integer"},"worktree":{"type":"boolean"}},"required":["prompt"]}},"max_parallel":{"type":"integer"}},"required":["tasks"]}`,
			exec        = tool_subagents,
		},
	}
	return tools[:]
}

// Read-only tool slice for explore sub-agents (never includes subagent/subagents to avoid recursion).
subagent_explore_tools :: proc() -> []Tool {
	@(static) tools := [?]Tool{
		{
			name        = "read",
			description = "Read a text file or list a directory (2-level tree, children capped at 12). Inline selectors: 'file:50-120', 'file:10-30,90-110', 'file:-60', ':raw'. Bare reads default to 300 lines (50KB max). Also accepts offset, limit, hashline.",
			schema_json = `{"type":"object","properties":{"path":{"type":"string"},"offset":{"type":"integer"},"limit":{"type":"integer"},"hashline":{"type":"boolean"}},"required":["path"]}`,
			exec        = tool_read,
		},
		{
			name        = "list_dir",
			description = "List files and subdirectories in a directory (works without external shell utilities). Optional path (default '.'), recursive (bool), max_depth (int), limit (int).",
			schema_json = `{"type":"object","properties":{"path":{"type":"string"},"recursive":{"type":"boolean"},"max_depth":{"type":"integer"},"limit":{"type":"integer"}}}`,
			exec        = tool_list_dir,
		},
		{
			name        = "find_files",
			description = "Recursively find files matching a glob pattern (e.g. '*.odin', 'src/**/*.ts'). Optional path (default '.'), pattern (default '*'), limit (int).",
			schema_json = `{"type":"object","properties":{"path":{"type":"string"},"pattern":{"type":"string"},"limit":{"type":"integer"}}}`,
			exec        = tool_find_files,
		},
		{
			name        = "grep",
			description = "Search file contents by regex (default) or literal (literal=true). Supports ';'-separated paths, '!glob' exclusions, glob, ignore_case, context, files_only, skip (20 files/page), limit. Groups by file (10/file multi-file, 50 single-file).",
			schema_json = `{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"},"glob":{"type":"string"},"regex":{"type":"boolean"},"literal":{"type":"boolean"},"ignore_case":{"type":"boolean"},"context":{"type":"integer"},"files_only":{"type":"boolean"},"skip":{"type":"integer"},"limit":{"type":"integer"}},"required":["pattern"]}`,
			exec        = tool_grep,
		},
	}
	return tools[:]
}

// Full coding tool slice for worker sub-agents (never includes subagent/subagents to bound depth).
subagent_worker_tools :: proc() -> []Tool {
	@(static) tools := [?]Tool{
		{
			name        = "read",
			description = "Read a text file or list a directory (2-level tree, children capped at 12). Inline selectors: 'file:50-120', 'file:10-30,90-110', 'file:-60', ':raw'. Bare reads default to 300 lines (50KB max). Also accepts offset, limit, hashline.",
			schema_json = `{"type":"object","properties":{"path":{"type":"string"},"offset":{"type":"integer"},"limit":{"type":"integer"},"hashline":{"type":"boolean"}},"required":["path"]}`,
			exec        = tool_read,
		},
		{
			name        = "write",
			description = "Create or overwrite a file atomically with the given content (or pass append=true to append a chunk to an existing file).",
			schema_json = `{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"},"append":{"type":"boolean"}},"required":["path","content"]}`,
			exec        = tool_write,
		},
		{
			name        = "edit",
			description = "Replace text in a file atomically (old_text/new_text with optional replace_all, or hash-verified start_line/start_hash/end_line/end_hash).",
			schema_json = `{"type":"object","properties":{"path":{"type":"string"},"old_text":{"type":"string"},"new_text":{"type":"string"},"replace_all":{"type":"boolean"},"start_line":{"type":"integer"},"start_hash":{"type":"string"},"end_line":{"type":"integer"},"end_hash":{"type":"string"}},"required":["path","new_text"]}`,
			exec        = tool_edit,
		},
		{
			name        = "list_dir",
			description = "List files and subdirectories in a directory (works without external shell utilities). Optional path (default '.'), recursive (bool), max_depth (int), limit (int).",
			schema_json = `{"type":"object","properties":{"path":{"type":"string"},"recursive":{"type":"boolean"},"max_depth":{"type":"integer"},"limit":{"type":"integer"}}}`,
			exec        = tool_list_dir,
		},
		{
			name        = "find_files",
			description = "Recursively find files matching a glob pattern (e.g. '*.odin', 'src/**/*.ts'). Optional path (default '.'), pattern (default '*'), limit (int).",
			schema_json = `{"type":"object","properties":{"path":{"type":"string"},"pattern":{"type":"string"},"limit":{"type":"integer"}}}`,
			exec        = tool_find_files,
		},
		{
			name        = "grep",
			description = "Search file contents by regex (default) or literal (literal=true). Supports ';'-separated paths, '!glob' exclusions, glob, ignore_case, context, files_only, skip (20 files/page), limit. Groups by file (10/file multi-file, 50 single-file).",
			schema_json = `{"type":"object","properties":{"pattern":{"type":"string"},"path":{"type":"string"},"glob":{"type":"string"},"regex":{"type":"boolean"},"literal":{"type":"boolean"},"ignore_case":{"type":"boolean"},"context":{"type":"integer"},"files_only":{"type":"boolean"},"skip":{"type":"integer"},"limit":{"type":"integer"}},"required":["pattern"]}`,
			exec        = tool_grep,
		},
		{
			name        = "bash",
			description = "Execute a shell command using the OS shell (/bin/sh on POSIX, pwsh/powershell/cmd on Windows) and return stdout/stderr. Optional cwd and timeout (default 120, max 600).",
			schema_json = `{"type":"object","properties":{"command":{"type":"string"},"cwd":{"type":"string"},"timeout":{"type":"integer"}},"required":["command"]}`,
			exec        = tool_bash,
		},
	}
	return tools[:]
}

dispatch_tool :: proc(
	tools: []Tool,
	call: Tool_Call,
	allocator := context.allocator,
	app: ^App = nil,
) -> (output: string, is_error: bool) {
	for t in tools {
		if t.name == call.name {
			prev_app := g_tool_active_app
			g_tool_active_app = app
			manage_root_flags := app != nil && app.parent_app == nil && !app.is_running_tool
			if manage_root_flags {
				app.cancel = false
				app.is_running_tool = true
			}
			defer {
				if manage_root_flags {
					app.is_running_tool = false
				}
				g_tool_active_app = prev_app
			}
			out, err := t.exec(call.arguments, allocator)
			if t.name == "bash" {
				return truncate_tool_output_tail(out, allocator), err
			}
			return truncate_tool_output(out, allocator), err
		}
	}
	return fmt.aprintf("unknown tool: %s", call.name, allocator = allocator), true
}

@(private = "file")
truncate_tool_output :: proc(s: string, allocator: runtime.Allocator) -> string {
	if len(s) <= MAX_TOOL_OUTPUT_BYTES {
		return s
	}
	return fmt.aprintf("%s\n...[truncated %d bytes]", s[:MAX_TOOL_OUTPUT_BYTES], len(s) - MAX_TOOL_OUTPUT_BYTES, allocator = allocator)
}

// Tail truncation for bash output (matching pi: keep the end of build/test logs).
@(private = "file")
truncate_tool_output_tail :: proc(s: string, allocator: runtime.Allocator) -> string {
	if len(s) <= MAX_BASH_OUTPUT_BYTES {
		return s
	}
	dropped := len(s) - MAX_BASH_OUTPUT_BYTES
	tail := s[dropped:]
	if nl := strings.index_byte(tail, '\n'); nl >= 0 && nl + 1 < len(tail) {
		dropped += nl + 1
		tail = tail[nl + 1:]
	}
	return fmt.aprintf("...[truncated %d bytes from start]\n%s", dropped, tail, allocator = allocator)
}

@(private = "file")
normalize_slashes :: proc(p: string, allocator := context.temp_allocator) -> string {
	out, _ := strings.replace_all(p, "\\", "/", allocator)
	return out
}

@(private = "file")
is_default_ignored_dir :: proc(name: string) -> bool {
	switch name {
	case ".git", ".hg", ".svn", "node_modules", "target", "__pycache__", ".venv", "venv", ".zig-cache", "zig-out":
		return true
	}
	return false
}

// --- Lightweight .gitignore parser using glob_match ---

Gitignore_Rule :: struct {
	pattern:         string,
	negated:         bool,
	dir_only:        bool,
	has_slash:       bool,
	base_rel:        string, // directory containing the .gitignore relative to search root ("" for root)
	ancestor_prefix: string, // path from ancestor .gitignore dir down to search root ("" when not ancestor)
}

Gitignore_Matcher :: struct {
	rules:       [dynamic]Gitignore_Rule,
	loaded_dirs: map[string]bool,
}

@(private = "file")
gitignore_init :: proc(root: string, allocator := context.temp_allocator) -> Gitignore_Matcher {
	m := Gitignore_Matcher{
		rules       = make([dynamic]Gitignore_Rule, 0, 32, allocator),
		loaded_dirs = make(map[string]bool, 8, allocator),
	}
	// Load ancestor .gitignore files up to git root (if any) so subdir searches still honor repo .gitignore.
	abs_root, aerr := filepath.abs(root, allocator)
	if aerr == nil {
		ancestors := make([dynamic]string, 0, 8, allocator)
		cur := abs_root
		for {
			append(&ancestors, cur)
			git_marker, jerr := filepath.join({cur, ".git"}, allocator)
			if jerr == nil && os.exists(git_marker) {
				break
			}
			parent := filepath.dir(cur)
			if len(parent) == 0 || parent == cur {
				break
			}
			cur = parent
		}
		// Load from outermost ancestor down to root (skip root itself; loaded below with base_rel="").
		for i := len(ancestors) - 1; i >= 1; i -= 1 {
			anc_prefix := relative_display_path(ancestors[i], abs_root, allocator)
			gitignore_load_file(&m, ancestors[i], "", anc_prefix, allocator)
		}
	}
	gitignore_load_dir(&m, root, "", allocator)
	return m
}

@(private = "file")
gitignore_load_dir :: proc(m: ^Gitignore_Matcher, dir_path: string, base_rel: string, allocator := context.temp_allocator) {
	if m.loaded_dirs[base_rel] {
		return
	}
	m.loaded_dirs[base_rel] = true
	gitignore_load_file(m, dir_path, base_rel, "", allocator)
}

@(private = "file")
gitignore_load_file :: proc(m: ^Gitignore_Matcher, dir_path: string, base_rel: string, ancestor_prefix := "", allocator := context.temp_allocator) {
	gi_path, jerr := filepath.join({dir_path, ".gitignore"}, allocator)
	if jerr != nil {
		return
	}
	data, rerr := os.read_entire_file(gi_path, allocator)
	if rerr != nil || len(data) == 0 {
		return
	}
	text := string(data)
	for raw_line in strings.split_lines_iterator(&text) {
		line := strings.trim_right(raw_line, " \t\r")
		if len(line) == 0 || line[0] == '#' {
			continue
		}
		negated := false
		if line[0] == '!' {
			negated = true
			line = line[1:]
		}
		if len(line) == 0 {
			continue
		}
		dir_only := false
		if strings.has_suffix(line, "/") {
			dir_only = true
			line = strings.trim_right(line, "/")
		}
		if len(line) == 0 {
			continue
		}
		anchored := false
		if strings.has_prefix(line, "/") {
			anchored = true
			line = line[1:]
		}
		has_slash := anchored || strings.index_byte(line, '/') >= 0
		append(&m.rules, Gitignore_Rule{
			pattern         = strings.clone(line, allocator),
			negated         = negated,
			dir_only        = dir_only,
			has_slash       = has_slash,
			base_rel        = base_rel,
			ancestor_prefix = ancestor_prefix,
		})
	}
}

@(private = "file")
gitignore_is_ignored :: proc(m: ^Gitignore_Matcher, rel_path: string, is_dir: bool) -> bool {
	if len(m.rules) == 0 {
		return false
	}
	ignored := false
	for rule in m.rules {
		if rule.dir_only && !is_dir {
			continue
		}
		sub_rel := rel_path
		if len(rule.ancestor_prefix) > 0 {
			sub_rel = fmt.tprintf("%s/%s", rule.ancestor_prefix, rel_path)
		} else if len(rule.base_rel) > 0 {
			prefix := fmt.tprintf("%s/", rule.base_rel)
			if !strings.has_prefix(rel_path, prefix) {
				continue
			}
			sub_rel = rel_path[len(prefix):]
		}
		matched := false
		if rule.has_slash {
			matched = glob_match(rule.pattern, sub_rel)
		} else {
			base := sub_rel
			if slash := strings.last_index_byte(sub_rel, '/'); slash >= 0 {
				base = sub_rel[slash + 1:]
			}
			matched = glob_match(rule.pattern, base) || glob_match(rule.pattern, sub_rel)
		}
		if matched {
			ignored = !rule.negated
		}
	}
	return ignored
}

// Glob matcher supporting '*', '?', and '**' across '/'-normalized paths.
glob_match :: proc(pattern, text: string) -> bool {
	return glob_match_bytes(transmute([]byte)pattern, transmute([]byte)text)
}

@(private = "file")
glob_match_bytes :: proc(pat, txt: []byte) -> bool {
	pi, ti := 0, 0
	for pi < len(pat) {
		if pat[pi] == '*' {
			// Check for '**'
			if pi + 1 < len(pat) && pat[pi + 1] == '*' {
				pi += 2
				// Skip optional '/' after '**'
				has_slash := false
				if pi < len(pat) && pat[pi] == '/' {
					pi += 1
					has_slash = true
				}
				if pi == len(pat) {
					return true
				}
				for k := ti; k <= len(txt); k += 1 {
					if has_slash && k > ti && txt[k - 1] != '/' {
						continue
					}
					if glob_match_bytes(pat[pi:], txt[k:]) {
						return true
					}
				}
				return false
			}
			// Single '*' matches anything except '/'
			pi += 1
			for k := ti; k <= len(txt); k += 1 {
				if glob_match_bytes(pat[pi:], txt[k:]) {
					return true
				}
				if k < len(txt) && txt[k] == '/' {
					break
				}
			}
			return false
		}
		if ti >= len(txt) {
			return false
		}
		if pat[pi] == '?' {
			if txt[ti] == '/' {
				return false
			}
			pi += 1
			ti += 1
			continue
		}
		if pat[pi] != txt[ti] {
			return false
		}
		pi += 1
		ti += 1
	}
	return ti == len(txt)
}

@(private = "file")
matches_file_pattern :: proc(pattern, rel_path, base_name: string) -> bool {
	if len(pattern) == 0 || pattern == "*" || pattern == "**" || pattern == "**/*" {
		return true
	}
	p := normalize_slashes(pattern, context.temp_allocator)
	if strings.index_byte(p, '/') >= 0 {
		if glob_match(p, rel_path) {
			return true
		}
		// Allow leading "**/" convenience when pattern starts with "**/"
		if strings.has_prefix(p, "**/") && glob_match(p[3:], rel_path) {
			return true
		}
		return false
	}
	return glob_match(p, base_name)
}

@(private = "file")
relative_display_path :: proc(root, fullpath: string, allocator := context.temp_allocator) -> string {
	base := root
	target := fullpath
	if !filepath.is_abs(base) && filepath.is_abs(target) {
		if abs_base, aerr := filepath.abs(base, context.temp_allocator); aerr == nil {
			base = abs_base
		}
	} else if filepath.is_abs(base) && !filepath.is_abs(target) {
		if abs_target, aerr := filepath.abs(target, context.temp_allocator); aerr == nil {
			target = abs_target
		}
	}
	rel, err := filepath.rel(base, target, context.temp_allocator)
	if err == nil && len(rel) > 0 && !strings.has_prefix(rel, "..") {
		return normalize_slashes(rel, allocator)
	}
	return normalize_slashes(fullpath, allocator)
}

@(private = "file")
is_binary_bytes :: proc(data: []byte) -> bool {
	n := min(len(data), 8192)
	for i in 0 ..< n {
		if data[i] == 0 {
			return true
		}
	}
	return false
}

@(private = "file")
resolve_tool_path :: proc(raw_path: string, allocator := context.temp_allocator) -> string {
	p := strings.trim_space(raw_path)
	if len(p) == 0 {
		p = "."
	}
	if p == "~" || strings.has_prefix(p, "~/") || strings.has_prefix(p, "~\\") {
		if home, herr := os.user_home_dir(context.temp_allocator); herr == nil && len(home) > 0 {
			if len(p) == 1 {
				return strings.clone(home, allocator)
			}
			if joined, jerr := filepath.join({home, p[2:]}, allocator); jerr == nil {
				return joined
			}
		}
	}
	if filepath.is_abs(p) {
		return strings.clone(p, allocator)
	}
	if g_tool_active_app != nil && g_tool_active_app.parent_app != nil && len(g_tool_active_app.cwd) > 0 && g_tool_active_app.cwd != g_tool_active_app.parent_app.cwd {
		if joined, jerr := filepath.join({g_tool_active_app.cwd, p}, allocator); jerr == nil {
			return joined
		}
	}
	return strings.clone(p, allocator)
}

// Deterministic 3-hex-char content hash for a single line (used by read hashline=true and hash-verified edit).
line_content_hash :: proc(line: string, allocator := context.temp_allocator) -> string {
	h: u32 = 2166136261 // FNV-1a 32-bit offset basis
	for i := 0; i < len(line); i += 1 {
		h ~= u32(line[i])
		h *= 16777619
	}
	h12 := (h ~ (h >> 12) ~ (h >> 24)) & 0xfff
	return fmt.aprintf("%03x", h12, allocator = allocator)
}

@(private = "file")
Line_Range_Spec :: struct {
	start:     int, // 1-indexed; if from_tail is true, count from end
	end:       int, // 1-indexed inclusive; 0 means EOF
	from_tail: bool,
}

@(private = "file")
parse_uint_ascii :: proc(s: string) -> (val: int, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	v := 0
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + int(c - '0')
		if v > 100_000_000 {
			return 0, false
		}
	}
	return v, true
}

// Splits optional inline line selector suffix from path (e.g. "foo.odin:10-40,90-120", "foo.odin:-50", "foo.odin:50+30", "foo.odin:raw", "foo.odin:2-4:raw").
@(private = "file")
split_path_line_selector :: proc(raw_path: string, allocator := context.temp_allocator) -> (clean_path: string, specs: []Line_Range_Spec, is_raw: bool) {
	work := raw_path
	// Check trailing ":raw" first
	if strings.has_suffix(work, ":raw") && len(work) > 4 {
		is_raw = true
		work = work[:len(work) - 4]
	}

	colon := strings.last_index_byte(work, ':')
	// Index <= 1 avoids splitting Windows drive letters like "C:\foo".
	if colon <= 1 || colon + 1 >= len(work) {
		if is_raw {
			return work, nil, true
		}
		return raw_path, nil, false
	}
	suffix := work[colon + 1:]
	base := work[:colon]
	// Also support ":raw:2-4"
	if strings.has_suffix(base, ":raw") && len(base) > 4 {
		is_raw = true
		base = base[:len(base) - 4]
	}
	parts := strings.split(suffix, ",", allocator)
	parsed := make([dynamic]Line_Range_Spec, 0, len(parts), allocator)
	for part in parts {
		if len(part) == 0 {
			if is_raw {
				return work, nil, true
			}
			return raw_path, nil, false
		}
		if strings.has_prefix(part, "-") {
			n, ok := parse_uint_ascii(part[1:])
			if !ok || n <= 0 {
				if is_raw {
					return work, nil, true
				}
				return raw_path, nil, false
			}
			append(&parsed, Line_Range_Spec{start = n, from_tail = true})
		} else if plus := strings.index_byte(part, '+'); plus >= 0 {
			s, ok1 := parse_uint_ascii(part[:plus])
			c, ok2 := parse_uint_ascii(part[plus + 1:])
			if !ok1 || !ok2 || s <= 0 || c <= 0 {
				if is_raw {
					return work, nil, true
				}
				return raw_path, nil, false
			}
			append(&parsed, Line_Range_Spec{start = s, end = s + c - 1})
		} else if dash := strings.index_byte(part, '-'); dash >= 0 {
			s, ok1 := parse_uint_ascii(part[:dash])
			if !ok1 || s <= 0 {
				if is_raw {
					return work, nil, true
				}
				return raw_path, nil, false
			}
			rest := part[dash + 1:]
			if len(rest) == 0 {
				append(&parsed, Line_Range_Spec{start = s, end = 0})
			} else {
				e, ok2 := parse_uint_ascii(rest)
				if !ok2 || e < s {
					if is_raw {
						return work, nil, true
					}
					return raw_path, nil, false
				}
				append(&parsed, Line_Range_Spec{start = s, end = e})
			}
		} else {
			n, ok := parse_uint_ascii(part)
			if !ok || n <= 0 {
				if is_raw {
					return work, nil, true
				}
				return raw_path, nil, false
			}
			append(&parsed, Line_Range_Spec{start = n, end = n})
		}
	}
	if len(parsed) == 0 {
		if is_raw {
			return work, nil, true
		}
		return raw_path, nil, false
	}
	return base, parsed[:], is_raw
}

@(private = "file")
utf8_truncate_bytes :: proc(s: string, max_bytes: int) -> string {
	if len(s) <= max_bytes {
		return s
	}
	end := max_bytes
	for end > 0 && (s[end] & 0xC0) == 0x80 {
		end -= 1
	}
	return s[:end]
}

@(private = "file")
read_format_line :: proc(line: string, is_raw: bool) -> string {
	if !is_raw && len(line) > DEFAULT_READ_MAX_COLUMNS {
		return fmt.tprintf("%s...", utf8_truncate_bytes(line, DEFAULT_READ_MAX_COLUMNS))
	}
	return line
}

@(private = "file")
read_directory_tree :: proc(root: string, limit: int, allocator: runtime.Allocator) -> (string, bool) {
	infos, err := os.read_all_directory_by_path(root, context.temp_allocator)
	if err != nil {
		return fmt.aprintf("failed to list directory %s: %v", root, err, allocator = allocator), true
	}
	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {
		if (a.type == .Directory) != (b.type == .Directory) {
			return a.type == .Directory
		}
		return a.name < b.name
	})
	if len(infos) == 0 {
		return strings.clone("(empty directory)", allocator), false
	}
	max_entries := limit if limit > 0 else DEFAULT_LIST_LIMIT
	b := strings.builder_make(allocator)
	shown := 0
	for info in infos {
		if shown >= max_entries {
			fmt.sbprintf(&b, "... (%d more entries)\n", len(infos) - shown)
			break
		}
		shown += 1
		if info.type == .Directory {
			fmt.sbprintf(&b, "%s/\n", info.name)
			if is_default_ignored_dir(info.name) {
				continue
			}
			sub_infos, sub_err := os.read_all_directory_by_path(info.fullpath, context.temp_allocator)
			if sub_err != nil || len(sub_infos) == 0 {
				continue
			}
			slice.sort_by(sub_infos, proc(a, b: os.File_Info) -> bool {
				if (a.type == .Directory) != (b.type == .Directory) {
					return a.type == .Directory
				}
				return a.name < b.name
			})
			child_shown := 0
			for ci in sub_infos {
				if child_shown >= DEFAULT_READ_DIR_CHILD_LIMIT {
					fmt.sbprintf(&b, "  ... (%d more)\n", len(sub_infos) - child_shown)
					break
				}
				child_shown += 1
				if ci.type == .Directory {
					fmt.sbprintf(&b, "  %s/\n", ci.name)
				} else {
					fmt.sbprintf(&b, "  %s\n", ci.name)
				}
			}
		} else {
			fmt.sbprintf(&b, "%s\n", info.name)
		}
	}
	out := strings.trim_right(strings.to_string(b), "\n")
	return strings.clone(out, allocator), false
}

@(private = "file")
tool_read :: proc(args_json: string, allocator: runtime.Allocator) -> (string, bool) {
	args: struct {
		path:     string `json:"path"`,
		offset:   int    `json:"offset"`,
		limit:    int    `json:"limit"`,
		hashline: bool   `json:"hashline"`,
	}
	if err := json.unmarshal_string(args_json, &args, allocator = context.temp_allocator); err != nil {
		return fmt.aprintf("invalid read arguments: %v", err, allocator = allocator), true
	}

	raw_path := args.path
	if len(strings.trim_space(raw_path)) == 0 {
		return strings.clone("read requires a non-empty path", allocator), true
	}
	target_path := resolve_tool_path(raw_path, context.temp_allocator)
	specs: []Line_Range_Spec
	is_raw := false

	info, serr := os.stat(target_path, context.temp_allocator)
	if serr != nil {
		clean_raw, parsed, raw_flag := split_path_line_selector(raw_path, context.temp_allocator)
		if len(parsed) > 0 || raw_flag {
			alt_path := resolve_tool_path(clean_raw, context.temp_allocator)
			if alt_info, alt_err := os.stat(alt_path, context.temp_allocator); alt_err == nil {
				target_path = alt_path
				info = alt_info
				serr = nil
				specs = parsed
				is_raw = raw_flag
			}
		}
	}
	if serr != nil {
		return fmt.aprintf("failed to read %s: %v", args.path, serr, allocator = allocator), true
	}
	if info.type == .Directory {
		return read_directory_tree(target_path, args.limit, allocator)
	}

	data, rerr := os.read_entire_file(target_path, context.temp_allocator)
	if rerr != nil {
		return fmt.aprintf("failed to read %s: %v", args.path, rerr, allocator = allocator), true
	}
	if is_binary_bytes(data) {
		return fmt.aprintf("cannot read binary file %s (%d bytes)", args.path, len(data), allocator = allocator), true
	}
	text := string(data)
	if len(text) == 0 {
		return fmt.aprintf("[empty file: %s]", args.path, allocator = allocator), false
	}
	// Strip single trailing newline before splitting so line count matches editor line count.
	trimmed_text := text
	if strings.has_suffix(trimmed_text, "\r\n") {
		trimmed_text = trimmed_text[:len(trimmed_text) - 2]
	} else if strings.has_suffix(trimmed_text, "\n") {
		trimmed_text = trimmed_text[:len(trimmed_text) - 1]
	}
	lines := strings.split_lines(trimmed_text, context.temp_allocator)
	total := len(lines)

	b := strings.builder_make(allocator)
	emit_read_line := proc(b: ^strings.Builder, line_num: int, raw_line: string, is_raw: bool, hashline: bool) {
		untruncated := strings.trim_suffix(raw_line, "\r")
		line := read_format_line(untruncated, is_raw)
		if is_raw {
			fmt.sbprintf(b, "%s\n", line)
		} else if hashline {
			h := line_content_hash(untruncated, context.temp_allocator)
			fmt.sbprintf(b, "%d:%s|%s\n", line_num, h, line)
		} else {
			fmt.sbprintf(b, "%d: %s\n", line_num, line)
		}
	}

	// Inline selector path (e.g. file:10-30,90-110, file:-50, file:50-80, file:2-4:raw)
	if len(specs) > 0 {
		// oh-my-pi behavior: a single non-raw bounded range expands by 1 line before and 3 after.
		single_range := len(specs) == 1 && !is_raw && !specs[0].from_tail
		prev_end := -1
		for sp, si in specs {
			s0, e0: int
			if sp.from_tail {
				s0 = max(total - sp.start, 0)
				e0 = total
			} else {
				s0 = clamp(sp.start - 1, 0, total)
				e0 = total if sp.end <= 0 else clamp(sp.end, s0, total)
				if single_range {
					if s0 > 0 {
						s0 = max(s0 - RANGE_LEADING_CONTEXT_LINES, 0)
					}
					if sp.end > 0 {
						e0 = min(e0 + RANGE_TRAILING_CONTEXT_LINES, total)
					}
				}
			}
			if e0 - s0 > DEFAULT_READ_MAX_LINES {
				e0 = s0 + DEFAULT_READ_MAX_LINES
			}
			if si > 0 && prev_end >= 0 && s0 > prev_end {
				strings.write_string(&b, "...\n")
			}
			for i := s0; i < e0; i += 1 {
				if i > s0 && strings.builder_len(b) >= MAX_TOOL_OUTPUT_BYTES {
					break
				}
				emit_read_line(&b, i + 1, lines[i], is_raw, args.hashline)
			}
			prev_end = e0
		}
		if !is_raw {
			fmt.sbprintf(&b, "[%d total lines]", total)
		}
		return strings.to_string(b), false
	}

	// Standard offset/limit or bounded default read (oh-my-pi defaultLimit = 300 lines, 50KB byte cap)
	unbounded := args.offset <= 0 && args.limit <= 0
	start := clamp(args.offset - 1, 0, total) if args.offset > 0 else 0
	end := total
	if args.limit > 0 {
		req := min(args.limit, DEFAULT_READ_MAX_LINES)
		if start + req < end {
			end = start + req
		}
	} else if unbounded && start + DEFAULT_READ_LINES < end {
		end = start + DEFAULT_READ_LINES
	} else if end - start > DEFAULT_READ_MAX_LINES {
		end = start + DEFAULT_READ_MAX_LINES
	}

	actual_end := start
	for i := start; i < end; i += 1 {
		if i > start && strings.builder_len(b) >= MAX_TOOL_OUTPUT_BYTES {
			break
		}
		emit_read_line(&b, i + 1, lines[i], is_raw, args.hashline)
		actual_end = i + 1
	}
	if !is_raw {
		if start > 0 || actual_end < total {
			if actual_end < total {
				fmt.sbprintf(&b, "[showing lines %d-%d of %d; use :%d- to continue]", start + 1, actual_end, total, actual_end + 1)
			} else {
				fmt.sbprintf(&b, "[showing lines %d-%d of %d]", start + 1, actual_end, total)
			}
		} else {
			fmt.sbprintf(&b, "[%d lines]", total)
		}
	}
	return strings.to_string(b), false
}

@(private = "file")
tool_write :: proc(args_json: string, allocator: runtime.Allocator) -> (string, bool) {
	args: struct {
		path:    string `json:"path"`,
		content: string `json:"content"`,
		append:  bool   `json:"append"`,
	}
	if err := json.unmarshal_string(args_json, &args, allocator = context.temp_allocator); err != nil {
		return fmt.aprintf("invalid write arguments: %v", err, allocator = allocator), true
	}
	if len(strings.trim_space(args.path)) == 0 {
		return strings.clone("write requires a non-empty path", allocator), true
	}
	target_path := resolve_tool_path(args.path, context.temp_allocator)
	dir := filepath.dir(target_path)
	if len(dir) > 0 && dir != "." {
		_ = os.make_directory_all(dir)
	}
	perm: os.Permissions = {.Read_User, .Write_User, .Read_Group, .Read_Other}
	exists := false
	if info, serr := os.stat(target_path, context.temp_allocator); serr == nil {
		perm = info.mode
		exists = true
	}
	if args.append && exists {
		existing, rerr := os.read_entire_file(target_path, context.temp_allocator)
		if rerr != nil {
			return fmt.aprintf("failed to read %s for append: %v", args.path, rerr, allocator = allocator), true
		}
		combined := make([]byte, len(existing) + len(args.content), context.temp_allocator)
		copy(combined[:len(existing)], existing)
		copy(combined[len(existing):], args.content)
		if werr := atomic_write_file(target_path, combined, perm); werr != nil {
			return fmt.aprintf("failed to append to %s: %v", args.path, werr, allocator = allocator), true
		}
		return fmt.aprintf("appended %d bytes to %s (total %d bytes)", len(args.content), args.path, len(combined), allocator = allocator), false
	}
	if werr := atomic_write_file(target_path, transmute([]byte)args.content, perm); werr != nil {
		return fmt.aprintf("failed to write %s: %v", args.path, werr, allocator = allocator), true
	}
	return fmt.aprintf("wrote %d bytes to %s", len(args.content), args.path, allocator = allocator), false
}

@(private = "file")
find_closest_line_hint :: proc(content, needle: string, allocator := context.temp_allocator) -> string {
	first_line := needle
	if nl := strings.index_byte(needle, '\n'); nl >= 0 {
		first_line = needle[:nl]
	}
	trimmed_needle := strings.trim_space(first_line)
	if len(trimmed_needle) == 0 {
		return ""
	}
	lines := strings.split_lines(content, allocator)
	for ln, idx in lines {
		if strings.contains(ln, trimmed_needle) {
			preview := strings.trim_space(ln)
			if len(preview) > 100 {
				preview = fmt.tprintf("%s...", utf8_truncate_bytes(preview, 100))
			}
			return fmt.aprintf(" (closest match at line %d: %q — check indentation/whitespace)", idx + 1, preview, allocator = allocator)
		}
	}
	return ""
}

@(private = "file")
format_edit_diff_at :: proc(path: string, start_line: int, old_text, new_text: string, suffix := "", allocator := context.temp_allocator) -> string {
	old_lines := strings.split_lines(old_text, context.temp_allocator) if len(old_text) > 0 else nil
	new_lines := strings.split_lines(new_text, context.temp_allocator) if len(new_text) > 0 else nil

	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "edited %s (around line %d%s)\n@@ -%d,%d +%d,%d @@", path, start_line, suffix, start_line, len(old_lines), start_line, len(new_lines))
	max_preview := 12
	for ln, i in old_lines {
		if i >= max_preview {
			fmt.sbprintf(&b, "\n- ... (%d more removed lines)", len(old_lines) - i)
			break
		}
		fmt.sbprintf(&b, "\n-%s", strings.trim_suffix(ln, "\r"))
	}
	for ln, i in new_lines {
		if i >= max_preview {
			fmt.sbprintf(&b, "\n+ ... (%d more added lines)", len(new_lines) - i)
			break
		}
		fmt.sbprintf(&b, "\n+%s", strings.trim_suffix(ln, "\r"))
	}
	return strings.to_string(b)
}

@(private = "file")
format_edit_diff :: proc(path, before, old_text, new_text: string, suffix := "", allocator := context.temp_allocator) -> string {
	match_pos := strings.index(before, old_text)
	start_line := 1
	if match_pos > 0 {
		start_line += strings.count(before[:match_pos], "\n")
	}
	return format_edit_diff_at(path, start_line, old_text, new_text, suffix, allocator)
}

@(private = "file")
tool_edit :: proc(args_json: string, allocator: runtime.Allocator) -> (string, bool) {
	args: struct {
		path:        string `json:"path"`,
		old_text:    string `json:"old_text"`,
		new_text:    string `json:"new_text"`,
		replace_all: bool   `json:"replace_all"`,
		start_line:  int    `json:"start_line"`,
		start_hash:  string `json:"start_hash"`,
		end_line:    int    `json:"end_line"`,
		end_hash:    string `json:"end_hash"`,
	}
	if err := json.unmarshal_string(args_json, &args, allocator = context.temp_allocator); err != nil {
		return fmt.aprintf("invalid edit arguments: %v", err, allocator = allocator), true
	}
	if len(strings.trim_space(args.path)) == 0 {
		return strings.clone("edit requires a non-empty path", allocator), true
	}
	target_path := resolve_tool_path(args.path, context.temp_allocator)
	data, rerr := os.read_entire_file(target_path, context.temp_allocator)
	if rerr != nil {
		return fmt.aprintf("failed to read %s: %v", args.path, rerr, allocator = allocator), true
	}
	perm: os.Permissions = {.Read_User, .Write_User, .Read_Group, .Read_Other}
	if info, serr := os.stat(target_path, context.temp_allocator); serr == nil {
		perm = info.mode
	}
	content := string(data)

	// Mode 1: Hashline-verified line-range edit (start_line + start_hash, optional end_line + end_hash).
	if args.start_line > 0 || len(args.start_hash) > 0 {
		if args.start_line <= 0 || len(strings.trim_space(args.start_hash)) == 0 {
			return strings.clone("hashline edit requires both start_line (1-indexed) and start_hash", allocator), true
		}
		eol := "\r\n" if strings.contains(content, "\r\n") else "\n"
		has_trailing_nl := strings.has_suffix(content, "\n")
		trimmed_text := content
		if strings.has_suffix(trimmed_text, "\r\n") {
			trimmed_text = trimmed_text[:len(trimmed_text) - 2]
		} else if strings.has_suffix(trimmed_text, "\n") {
			trimmed_text = trimmed_text[:len(trimmed_text) - 1]
		}
		raw_lines := strings.split_lines(trimmed_text, context.temp_allocator)
		total := len(raw_lines)
		end_line := args.end_line if args.end_line > 0 else args.start_line
		if args.start_line < 1 || args.start_line > total || end_line < args.start_line || end_line > total {
			return fmt.aprintf("line range %d-%d out of bounds for %s (%d lines)", args.start_line, end_line, args.path, total, allocator = allocator), true
		}

		start_actual := strings.trim_suffix(raw_lines[args.start_line - 1], "\r")
		start_actual_hash := line_content_hash(start_actual, context.temp_allocator)
		if !strings.equal_fold(strings.trim_space(args.start_hash), start_actual_hash) {
			return fmt.aprintf(
				"stale anchor at %s:%d (expected hash %s, actual %s: %q) — re-read with hashline=true",
				args.path, args.start_line, args.start_hash, start_actual_hash, start_actual,
				allocator = allocator,
			), true
		}
		if end_line != args.start_line || len(strings.trim_space(args.end_hash)) > 0 {
			end_actual := strings.trim_suffix(raw_lines[end_line - 1], "\r")
			end_actual_hash := line_content_hash(end_actual, context.temp_allocator)
			if len(strings.trim_space(args.end_hash)) > 0 && !strings.equal_fold(strings.trim_space(args.end_hash), end_actual_hash) {
				return fmt.aprintf(
					"stale anchor at %s:%d (expected hash %s, actual %s: %q) — re-read with hashline=true",
					args.path, end_line, args.end_hash, end_actual_hash, end_actual,
					allocator = allocator,
				), true
			}
		}

		// Collect replaced lines for diff preview.
		old_b := strings.builder_make(context.temp_allocator)
		for i := args.start_line - 1; i < end_line; i += 1 {
			if i > args.start_line - 1 {
				strings.write_byte(&old_b, '\n')
			}
			strings.write_string(&old_b, strings.trim_suffix(raw_lines[i], "\r"))
		}
		old_block := strings.to_string(old_b)

		// Normalize replacement lines (strip a single trailing newline if present).
		rep_text := args.new_text
		if strings.has_suffix(rep_text, "\r\n") {
			rep_text = rep_text[:len(rep_text) - 2]
		} else if strings.has_suffix(rep_text, "\n") {
			rep_text = rep_text[:len(rep_text) - 1]
		}

		out_lines := make([dynamic]string, 0, total + 8, context.temp_allocator)
		for i := 0; i < args.start_line - 1; i += 1 {
			append(&out_lines, strings.trim_suffix(raw_lines[i], "\r"))
		}
		if len(args.new_text) > 0 {
			rep_lines := strings.split_lines(rep_text, context.temp_allocator)
			for rl in rep_lines {
				append(&out_lines, strings.trim_suffix(rl, "\r"))
			}
		}
		for i := end_line; i < total; i += 1 {
			append(&out_lines, strings.trim_suffix(raw_lines[i], "\r"))
		}

		ub := strings.builder_make(context.temp_allocator)
		for ln, idx in out_lines {
			if idx > 0 {
				strings.write_string(&ub, eol)
			}
			strings.write_string(&ub, ln)
		}
		if has_trailing_nl && len(out_lines) > 0 {
			strings.write_string(&ub, eol)
		}
		updated := strings.to_string(ub)
		if werr := atomic_write_file(target_path, transmute([]byte)updated, perm); werr != nil {
			return fmt.aprintf("failed to write %s: %v", args.path, werr, allocator = allocator), true
		}
		return format_edit_diff_at(args.path, args.start_line, old_block, rep_text, ", hashline", allocator), false
	}

	// Mode 2: Exact substring replacement (unique by default, or all when replace_all=true).
	if len(args.old_text) == 0 {
		return strings.clone("old_text must not be empty (or provide start_line and start_hash for hashline edit)", allocator), true
	}
	count := strings.count(content, args.old_text)
	if count == 0 {
		hint := find_closest_line_hint(content, args.old_text, context.temp_allocator)
		return fmt.aprintf("old_text not found in %s%s", args.path, hint, allocator = allocator), true
	}
	if count > 1 && !args.replace_all {
		return fmt.aprintf("old_text matched %d times in %s; must be unique (or set replace_all=true)", count, args.path, allocator = allocator), true
	}
	updated: string
	if args.replace_all {
		updated, _ = strings.replace_all(content, args.old_text, args.new_text, context.temp_allocator)
	} else {
		updated, _ = strings.replace(content, args.old_text, args.new_text, 1, context.temp_allocator)
	}
	if werr := atomic_write_file(target_path, transmute([]byte)updated, perm); werr != nil {
		return fmt.aprintf("failed to write %s: %v", args.path, werr, allocator = allocator), true
	}
	suffix := fmt.tprintf(", %d replacements", count) if (args.replace_all && count > 1) else ""
	return format_edit_diff(args.path, content, args.old_text, args.new_text, suffix, allocator), false
}

@(private = "file")
list_dir_recursive :: proc(
	root: string,
	dir: string,
	depth: int,
	max_depth: int,
	limit: int,
	entries: ^[dynamic]string,
	truncated: ^bool,
) {
	infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {
		return
	}
	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})
	for info in infos {
		if len(entries) >= limit {
			truncated^ = true
			return
		}
		is_dir := info.type == .Directory
		if is_dir && is_default_ignored_dir(info.name) {
			continue
		}
		rel := relative_display_path(root, info.fullpath, context.temp_allocator)
		if is_dir {
			append(entries, fmt.tprintf("%s/", rel))
			if max_depth <= 0 || depth < max_depth {
				list_dir_recursive(root, info.fullpath, depth + 1, max_depth, limit, entries, truncated)
				if truncated^ {
					return
				}
			}
		} else {
			append(entries, rel)
		}
	}
}

@(private = "file")
tool_list_dir :: proc(args_json: string, allocator: runtime.Allocator) -> (string, bool) {
	args: struct {
		path:      string `json:"path"`,
		recursive: bool   `json:"recursive"`,
		max_depth: int    `json:"max_depth"`,
		limit:     int    `json:"limit"`,
	}
	if len(strings.trim_space(args_json)) > 0 {
		if err := json.unmarshal_string(args_json, &args, allocator = context.temp_allocator); err != nil {
			return fmt.aprintf("invalid list_dir arguments: %v", err, allocator = allocator), true
		}
	}
	root := resolve_tool_path(args.path, context.temp_allocator)
	limit := args.limit if args.limit > 0 else DEFAULT_LIST_LIMIT

	entries := make([dynamic]string, 0, min(limit, 64), context.temp_allocator)
	truncated := false

	if args.recursive {
		info, serr := os.stat(root, context.temp_allocator)
		if serr != nil {
			return fmt.aprintf("failed to list directory %s: %v", root, serr, allocator = allocator), true
		}
		if info.type != .Directory {
			return fmt.aprintf("failed to list directory %s: not a directory", root, allocator = allocator), true
		}
		abs_root := root
		if !filepath.is_abs(abs_root) {
			if a, aerr := filepath.abs(abs_root, context.temp_allocator); aerr == nil {
				abs_root = a
			}
		}
		list_dir_recursive(abs_root, root, 1, args.max_depth, limit, &entries, &truncated)
	} else {
		infos, err := os.read_all_directory_by_path(root, context.temp_allocator)
		if err != nil {
			return fmt.aprintf("failed to list directory %s: %v", root, err, allocator = allocator), true
		}
		slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {
			return a.name < b.name
		})
		for info in infos {
			if len(entries) >= limit {
				truncated = true
				break
			}
			if info.type == .Directory {
				append(&entries, fmt.tprintf("%s/", info.name))
			} else {
				append(&entries, info.name)
			}
		}
	}

	if len(entries) == 0 {
		return strings.clone("(empty directory)", allocator), false
	}
	b := strings.builder_make(allocator)
	for e, i in entries {
		if i > 0 {
			strings.write_byte(&b, '\n')
		}
		strings.write_string(&b, e)
	}
	if truncated {
		fmt.sbprintf(&b, "\n... (truncated at %d entries)", limit)
	}
	return strings.to_string(b), false
}

@(private = "file")
tool_find_files :: proc(args_json: string, allocator: runtime.Allocator) -> (string, bool) {
	args: struct {
		path:    string `json:"path"`,
		pattern: string `json:"pattern"`,
		limit:   int    `json:"limit"`,
	}
	if len(strings.trim_space(args_json)) > 0 {
		if err := json.unmarshal_string(args_json, &args, allocator = context.temp_allocator); err != nil {
			return fmt.aprintf("invalid find_files arguments: %v", err, allocator = allocator), true
		}
	}
	root := resolve_tool_path(args.path, context.temp_allocator)
	limit := args.limit if args.limit > 0 else DEFAULT_FIND_LIMIT

	info, serr := os.stat(root, context.temp_allocator)
	if serr != nil {
		return fmt.aprintf("path not found: %s (%v)", root, serr, allocator = allocator), true
	}
	if info.type != .Directory {
		return fmt.aprintf("path is not a directory: %s", root, allocator = allocator), true
	}

	results := make([dynamic]string, 0, min(limit, 64), context.temp_allocator)
	truncated := false

	gi := gitignore_init(root, context.temp_allocator)
	abs_root := root
	if !filepath.is_abs(abs_root) {
		if a, aerr := filepath.abs(abs_root, context.temp_allocator); aerr == nil {
			abs_root = a
		}
	}

	w := os.walker_create(root)
	defer os.walker_destroy(&w)

	for info in os.walker_walk(&w) {
		if _, werr := os.walker_error(&w); werr != nil {
			continue
		}
		rel := relative_display_path(abs_root, info.fullpath, context.temp_allocator)
		if info.type == .Directory {
			if is_default_ignored_dir(info.name) || gitignore_is_ignored(&gi, rel, is_dir = true) {
				os.walker_skip_dir(&w)
				continue
			}
			gitignore_load_dir(&gi, info.fullpath, rel, context.temp_allocator)
			continue
		}
		if gitignore_is_ignored(&gi, rel, is_dir = false) {
			continue
		}
		if matches_file_pattern(args.pattern, rel, info.name) {
			if len(results) >= limit {
				truncated = true
				break
			}
			append(&results, rel)
		}
	}

	slice.sort(results[:])
	if len(results) == 0 {
		return strings.clone("(no matching files)", allocator), false
	}
	b := strings.builder_make(allocator)
	for r, i in results {
		if i > 0 {
			strings.write_byte(&b, '\n')
		}
		strings.write_string(&b, r)
	}
	if truncated {
		fmt.sbprintf(&b, "\n... (truncated at %d files)", limit)
	}
	return strings.to_string(b), false
}

@(private = "file")
grep_format_preview :: proc(line: string) -> string {
	if len(line) > MAX_GREP_LINE_LENGTH {
		end := MAX_GREP_LINE_LENGTH
		for end > 0 && (line[end] & 0xC0) == 0x80 {
			end -= 1
		}
		return fmt.tprintf("%s...", line[:end])
	}
	return line
}

@(private = "file")
Grep_Line :: struct {
	text:        string,
	is_match:    bool,
	owner_match: int, // 1-based match index within the file that owns this output line
}

@(private = "file")
Grep_File_Result :: struct {
	display_path: string,
	lines:        [dynamic]Grep_Line,
	capped:       bool,
	total_hits:   int,
}

@(private = "file")
grep_search_file_collect :: proc(
	fullpath: string,
	display_path: string,
	pattern: string,
	lower_pattern: string,
	use_regex: bool,
	re: ^regex.Regular_Expression,
	ignore_case: bool,
	context_lines: int,
	files_only: bool,
	per_file_limit: int,
	line_start: int, // 1-indexed inclusive; 0 = unbounded
	line_end: int,   // 1-indexed inclusive; 0 = unbounded
) -> (res: Grep_File_Result, has_match: bool) {
	info, serr := os.stat(fullpath, context.temp_allocator)
	if serr != nil || info.type != .Regular || info.size > MAX_GREP_FILE_BYTES {
		return res, false
	}
	data, rerr := os.read_entire_file(fullpath, context.temp_allocator)
	if rerr != nil || len(data) == 0 || is_binary_bytes(data) {
		return res, false
	}

	res.display_path = display_path
	res.lines = make([dynamic]Grep_Line, 0, min(per_file_limit, 16), context.temp_allocator)
	text := string(data)

	// Fast path when no surrounding context lines are needed.
	if context_lines <= 0 {
		line_no := 0
		kept_hits := 0
		for raw_line in strings.split_lines_iterator(&text) {
			line_no += 1
			if line_start > 0 && line_no < line_start {
				continue
			}
			if line_end > 0 && line_no > line_end {
				break
			}
			line := strings.trim_suffix(raw_line, "\r")
			matched := false
			if use_regex {
				if cap, ok := regex.match_and_allocate_capture(re^, line, context.temp_allocator); ok {
					matched = true
					regex.destroy_capture(cap, context.temp_allocator)
				}
			} else if ignore_case {
				lower_line := strings.to_lower(line, context.temp_allocator)
				matched = strings.contains(lower_line, lower_pattern)
			} else {
				matched = strings.contains(line, pattern)
			}

			if matched {
				res.total_hits += 1
				has_match = true
				if files_only {
					return res, true
				}
				if per_file_limit > 0 && kept_hits >= per_file_limit {
					res.capped = true
					return res, true
				}
				kept_hits += 1
				append(&res.lines, Grep_Line{
					text        = fmt.tprintf("%d:%s", line_no, grep_format_preview(line)),
					is_match    = true,
					owner_match = kept_hits,
				})
			}
		}
		return res, has_match
	}

	// Context-line mode
	trimmed_text := text
	if strings.has_suffix(trimmed_text, "\r\n") {
		trimmed_text = trimmed_text[:len(trimmed_text) - 2]
	} else if strings.has_suffix(trimmed_text, "\n") {
		trimmed_text = trimmed_text[:len(trimmed_text) - 1]
	}
	lines := strings.split_lines(trimmed_text, context.temp_allocator)
	matched_flags := make([]bool, len(lines), context.temp_allocator)
	for raw_line, idx in lines {
		line_no := idx + 1
		if line_start > 0 && line_no < line_start {
			continue
		}
		if line_end > 0 && line_no > line_end {
			break
		}
		line := strings.trim_suffix(raw_line, "\r")
		matched := false
		if use_regex {
			if cap, ok := regex.match_and_allocate_capture(re^, line, context.temp_allocator); ok {
				matched = true
				regex.destroy_capture(cap, context.temp_allocator)
			}
		} else if ignore_case {
			lower_line := strings.to_lower(line, context.temp_allocator)
			matched = strings.contains(lower_line, lower_pattern)
		} else {
			matched = strings.contains(line, pattern)
		}
		if matched {
			matched_flags[idx] = true
			res.total_hits += 1
			has_match = true
			if files_only {
				return res, true
			}
		}
	}
	if !has_match {
		return res, false
	}

	// Assign each included line to the 1-based match rank that owns it so outer match limits
	// never chop trailing context of an included match or leak leading context of an omitted one.
	include_owner := make([]int, len(lines), context.temp_allocator)
	kept_match_indices := make([dynamic]int, 0, min(res.total_hits, 16), context.temp_allocator)
	for m, idx in matched_flags {
		if !m {
			continue
		}
		if per_file_limit > 0 && len(kept_match_indices) >= per_file_limit {
			res.capped = true
			break
		}
		append(&kept_match_indices, idx)
		include_owner[idx] = len(kept_match_indices)
	}
	for idx, mi in kept_match_indices {
		rank := mi + 1
		lo := max(idx - context_lines, 0)
		hi := min(idx + context_lines, len(lines) - 1)
		for k := lo; k <= hi; k += 1 {
			if include_owner[k] == 0 {
				include_owner[k] = rank
			}
		}
	}

	prev_emitted := -2
	for owner, idx in include_owner {
		if owner == 0 {
			continue
		}
		if prev_emitted >= 0 && idx > prev_emitted + 1 {
			append(&res.lines, Grep_Line{text = "--", is_match = false, owner_match = owner})
		}
		is_m := matched_flags[idx]
		sep := ":" if is_m else "-"
		line := strings.trim_suffix(lines[idx], "\r")
		append(&res.lines, Grep_Line{
			text        = fmt.tprintf("%d%s%s", idx + 1, sep, grep_format_preview(line)),
			is_match    = is_m,
			owner_match = owner,
		})
		prev_emitted = idx
	}
	return res, true
}

@(private = "file")
Grep_File_Entry :: struct {
	fullpath:   string,
	display:    string,
	line_start: int,
	line_end:   int,
}

@(private = "file")
tool_grep :: proc(args_json: string, allocator: runtime.Allocator) -> (string, bool) {
	args: struct {
		pattern:       string      `json:"pattern"`,
		path:          string      `json:"path"`,
		glob:          string      `json:"glob"`,
		use_regex:     Maybe(bool) `json:"regex"`,
		literal:       bool        `json:"literal"`,
		ignore_case:   bool        `json:"ignore_case"`,
		context_lines: int         `json:"context"`,
		files_only:    bool        `json:"files_only"`,
		skip:          int         `json:"skip"`,
		limit:         int         `json:"limit"`,
	}
	if err := json.unmarshal_string(args_json, &args, allocator = context.temp_allocator); err != nil {
		return fmt.aprintf("invalid grep arguments: %v", err, allocator = allocator), true
	}
	if len(args.pattern) == 0 {
		return strings.clone("pattern must not be empty", allocator), true
	}
	ctx_n := clamp(args.context_lines, 0, 20)
	skip_files := max(args.skip, 0)

	// Default to regex mode unless literal=true or regex=false.
	regex_val, explicit_regex := args.use_regex.?
	use_regex := !args.literal
	if explicit_regex {
		use_regex = regex_val
	}

	re: regex.Regular_Expression
	if use_regex {
		flags := regex.Flags{.No_Capture}
		if args.ignore_case {
			flags += {.Case_Insensitive}
		}
		compiled, rerr := regex.create(args.pattern, flags, context.temp_allocator, context.temp_allocator)
		if rerr != nil {
			if explicit_regex {
				return fmt.aprintf("invalid regex %q: %v", args.pattern, rerr, allocator = allocator), true
			}
			use_regex = false
		} else {
			re = compiled
		}
	}
	lower_pattern := strings.to_lower(args.pattern, context.temp_allocator) if (args.ignore_case && !use_regex) else ""

	// Support ';'-separated paths and '!glob' exclusions in args.path.
	raw_segments := strings.split(args.path, ";", context.temp_allocator) if len(strings.trim_space(args.path)) > 0 else []string{"."}
	targets := make([dynamic]string, 0, len(raw_segments), context.temp_allocator)
	exclusions := make([dynamic]string, 0, 4, context.temp_allocator)
	for seg in raw_segments {
		trimmed := strings.trim_space(seg)
		if len(trimmed) == 0 {
			continue
		}
		if strings.has_prefix(trimmed, "!") && len(trimmed) > 1 {
			append(&exclusions, normalize_slashes(trimmed[1:], context.temp_allocator))
		} else {
			append(&targets, trimmed)
		}
	}
	if len(targets) == 0 {
		append(&targets, ".")
	}

	entries := make([dynamic]Grep_File_Entry, 0, 128, context.temp_allocator)
	seen_paths := make(map[string]bool, 64, context.temp_allocator)
	multi_target := len(targets) > 1
	any_dir := false

	for raw_t in targets {
		root := resolve_tool_path(raw_t, context.temp_allocator)
		info, serr := os.stat(root, context.temp_allocator)
		if serr != nil {
			clean_raw, specs, _ := split_path_line_selector(raw_t, context.temp_allocator)
			if len(specs) > 0 {
				alt_root := resolve_tool_path(clean_raw, context.temp_allocator)
				if alt_info, alt_err := os.stat(alt_root, context.temp_allocator); alt_err == nil && alt_info.type != .Directory {
					all_valid := true
					for sp in specs {
						if sp.from_tail {
							all_valid = false
							break
						}
					}
					if all_valid {
						abs_alt := alt_root
						if !filepath.is_abs(abs_alt) {
							if a, aerr := filepath.abs(abs_alt, context.temp_allocator); aerr == nil {
								abs_alt = a
							}
						}
						base_disp := normalize_slashes(clean_raw if len(clean_raw) > 0 else alt_root, context.temp_allocator)
						alt_base := filepath.base(alt_root)
						alt_excluded := false
						for ex in exclusions {
							if strings.has_suffix(ex, "/") {
								continue
							}
							if matches_file_pattern(ex, base_disp, alt_base) {
								alt_excluded = true
								break
							}
						}
						if alt_excluded {
							continue
						}
						for sp in specs {
							key := fmt.tprintf("%s:%d-%d", abs_alt, sp.start, sp.end)
							if seen_paths[key] {
								continue
							}
							seen_paths[key] = true
							disp := fmt.tprintf("%s:%d-%d", base_disp, sp.start, sp.end) if sp.end > 0 else fmt.tprintf("%s:%d-", base_disp, sp.start)
							append(&entries, Grep_File_Entry{fullpath = alt_root, display = disp, line_start = sp.start, line_end = sp.end})
						}
						continue
					}
				}
			}
		}
		if serr != nil {
			return fmt.aprintf("path not found: %s (%v)", root, serr, allocator = allocator), true
		}
		if info.type != .Directory {
			disp := normalize_slashes(raw_t if len(raw_t) > 0 else root, context.temp_allocator)
			file_base := filepath.base(root)
			file_excluded := false
			for ex in exclusions {
				if strings.has_suffix(ex, "/") {
					continue
				}
				if matches_file_pattern(ex, disp, file_base) {
					file_excluded = true
					break
				}
			}
			if file_excluded {
				continue
			}
			abs_file := root
			if !filepath.is_abs(abs_file) {
				if a, aerr := filepath.abs(abs_file, context.temp_allocator); aerr == nil {
					abs_file = a
				}
			}
			key := fmt.tprintf("%s:0-0", abs_file)
			if seen_paths[key] {
				continue
			}
			seen_paths[key] = true
			append(&entries, Grep_File_Entry{fullpath = root, display = disp})
		} else {
			any_dir = true
			dir_files := make([dynamic]Grep_File_Entry, 0, 64, context.temp_allocator)
			gi := gitignore_init(root, context.temp_allocator)
			abs_root := root
			if !filepath.is_abs(abs_root) {
				if a, aerr := filepath.abs(abs_root, context.temp_allocator); aerr == nil {
					abs_root = a
				}
			}
			w := os.walker_create(root)
			defer os.walker_destroy(&w)

			prefix := normalize_slashes(strings.trim_right(raw_t, "/\\"), context.temp_allocator)
			for finfo in os.walker_walk(&w) {
				if _, werr := os.walker_error(&w); werr != nil {
					continue
				}
				rel := relative_display_path(abs_root, finfo.fullpath, context.temp_allocator)
				if finfo.type == .Directory {
					if is_default_ignored_dir(finfo.name) || gitignore_is_ignored(&gi, rel, is_dir = true) {
						os.walker_skip_dir(&w)
						continue
					}
					dir_excluded := false
					for ex in exclusions {
						ex_clean := strings.trim_right(ex, "/")
						if len(ex_clean) > 0 && matches_file_pattern(ex_clean, rel, finfo.name) {
							dir_excluded = true
							break
						}
					}
					if dir_excluded {
						os.walker_skip_dir(&w)
						continue
					}
					gitignore_load_dir(&gi, finfo.fullpath, rel, context.temp_allocator)
					continue
				}
				if finfo.type != .Regular {
					continue
				}
				if gitignore_is_ignored(&gi, rel, is_dir = false) {
					continue
				}
				if len(args.glob) > 0 && !matches_file_pattern(args.glob, rel, finfo.name) {
					continue
				}
				excluded := false
				for ex in exclusions {
					if strings.has_suffix(ex, "/") {
						continue
					}
					if matches_file_pattern(ex, rel, finfo.name) {
						excluded = true
						break
					}
				}
				if excluded {
					continue
				}
				abs_walk_file := finfo.fullpath
				if !filepath.is_abs(abs_walk_file) {
					if a, aerr := filepath.abs(abs_walk_file, context.temp_allocator); aerr == nil {
						abs_walk_file = a
					}
				}
				key := fmt.tprintf("%s:0-0", abs_walk_file)
				if seen_paths[key] {
					continue
				}
				seen_paths[key] = true
				disp := rel
				if multi_target && len(prefix) > 0 && prefix != "." {
					disp = fmt.tprintf("%s/%s", prefix, rel)
				}
				append(&dir_files, Grep_File_Entry{
					fullpath = strings.clone(finfo.fullpath, context.temp_allocator),
					display  = strings.clone(disp, context.temp_allocator),
				})
			}
			slice.sort_by(dir_files[:], proc(a, b: Grep_File_Entry) -> bool {
				return a.display < b.display
			})
			for df in dir_files {
				append(&entries, df)
			}
		}
	}

	is_multi_scope := any_dir || multi_target || len(entries) > 1
	per_file_limit := DEFAULT_GREP_PER_FILE_MULTI if is_multi_scope else DEFAULT_GREP_PER_FILE_SINGLE
	if !is_multi_scope && args.limit > per_file_limit {
		per_file_limit = args.limit
	}
	file_window := DEFAULT_GREP_FILE_LIMIT
	total_match_limit := args.limit if args.limit > 0 else DEFAULT_GREP_LIMIT

	matched_files := make([dynamic]Grep_File_Result, 0, 32, context.temp_allocator)
	for e in entries {
		res, ok := grep_search_file_collect(
			e.fullpath,
			e.display,
			args.pattern,
			lower_pattern,
			use_regex,
			&re,
			args.ignore_case,
			ctx_n,
			args.files_only,
			per_file_limit,
			e.line_start,
			e.line_end,
		)
		if ok {
			append(&matched_files, res)
		}
	}

	if len(matched_files) == 0 {
		return strings.clone("(no matches)", allocator), false
	}

	total_files := len(matched_files)
	win_start := min(skip_files, total_files) if is_multi_scope else 0
	if is_multi_scope && win_start >= total_files {
		return fmt.aprintf("Showing 0 of %d matched file(s) (skip=%d exceeds total).", total_files, skip_files, allocator = allocator), false
	}
	win_end := min(win_start + file_window, total_files) if is_multi_scope else total_files
	if args.files_only {
		win_end = min(win_start + total_match_limit, total_files)
	}

	b := strings.builder_make(allocator)
	emitted := 0
	hit_total_limit := false
	capped_names := make([dynamic]string, 0, 8, context.temp_allocator)

	for fi := win_start; fi < win_end; fi += 1 {
		mf := matched_files[fi]
		if args.files_only {
			if emitted > 0 {
				strings.write_byte(&b, '\n')
			}
			strings.write_string(&b, mf.display_path)
			emitted += 1
			continue
		}
		if emitted >= total_match_limit {
			hit_total_limit = true
			break
		}
		if strings.builder_len(b) > 0 {
			strings.write_byte(&b, '\n')
		}
		fmt.sbprintf(&b, "## %s", mf.display_path)
		allowed_in_file := total_match_limit - emitted
		for ln in mf.lines {
			if ln.owner_match > allowed_in_file {
				hit_total_limit = true
				break
			}
			strings.write_byte(&b, '\n')
			strings.write_string(&b, ln.text)
			if ln.is_match {
				emitted += 1
			}
		}
		if mf.capped && !hit_total_limit {
			append(&capped_names, mf.display_path)
		}
	}

	if is_multi_scope && win_end < total_files {
		fmt.sbprintf(&b, "\n\nShowing files %d-%d of %d. Use skip=%d for the next page, or narrow paths/pattern.", win_start + 1, win_end, total_files, win_end)
	} else if hit_total_limit {
		fmt.sbprintf(&b, "\n\n... (truncated at %d matches)", total_match_limit)
	}
	if len(capped_names) > 0 {
		if is_multi_scope {
			shown_list := strings.join(capped_names[:min(len(capped_names), 4)], ", ", context.temp_allocator)
			if len(capped_names) > 4 {
				fmt.sbprintf(&b, "\n\nMore than %d matches in %s and %d more; grep keeps the first %d per file when searching several. Search one file alone for up to %d.", per_file_limit, shown_list, len(capped_names) - 4, per_file_limit, DEFAULT_GREP_PER_FILE_SINGLE)
			} else {
				fmt.sbprintf(&b, "\n\nMore than %d matches in %s; grep keeps the first %d per file when searching several. Search one file alone for up to %d.", per_file_limit, shown_list, per_file_limit, DEFAULT_GREP_PER_FILE_SINGLE)
			}
		} else {
			fmt.sbprintf(&b, "\n\nMore than %d matches; grep keeps the first %d in a file. Add a line range (`path:N-M`) or narrow the pattern for the rest.", per_file_limit, per_file_limit)
		}
	}
	return strings.to_string(b), false
}

@(private = "file")
drain_pipe_available :: proc(r: ^os.File, dst: ^[dynamic]byte, buf: []byte, done: ^bool) -> bool {
	if done^ {
		return false
	}
	did_read := false
	for {
		has_data, perr := os.pipe_has_data(r)
		if perr != nil {
			if perr == .EOF || perr == .Broken_Pipe {
				done^ = true
			}
			break
		}
		if !has_data {
			break
		}
		n, rerr := os.read(r, buf)
		if n > 0 {
			did_read = true
			if len(dst) < MAX_BASH_CAPTURE_BYTES {
				keep := min(n, MAX_BASH_CAPTURE_BYTES - len(dst))
				append(dst, ..buf[:keep])
			}
		}
		if rerr == .EOF || rerr == .Broken_Pipe || n == 0 {
			done^ = true
			break
		}
		if rerr != nil {
			done^ = true
			break
		}
	}
	return did_read
}

command_has_leading_sudo :: proc(cmd: string) -> bool {
	t := strings.trim_space(cmd)
	return t == "sudo" || strings.has_prefix(t, "sudo ") || strings.has_prefix(t, "sudo\t")
}

@(private = "file")
tool_bash_approve_sudo :: proc(
	app: ^App,
	command: string,
	work_dir: string,
	fallback_pw_buf: []byte,
	skip_confirm := false,
) -> (approved: bool, fallback_pw_len: int, err_msg: string) {
	was_capturing := app.task_capture.active
	if was_capturing {
		task_input_end(&app.task_capture)
	}
	defer if was_capturing {
		task_input_start(app)
	}

	if skip_confirm {
		fmt.printf("%s%s[sudo]%s %s\n", ANSI_BOLD, ANSI_YELLOW, ANSI_RESET, command)
		if platform_sudo_check_cached() {
			return true, 0, ""
		}
		if !app.ui.is_tty || !platform_is_stdin_tty() {
			return false, 0, "sudo requires an interactive TTY to prompt for password (no cached credentials). Use --sudo nopasswd for non-interactive runs with NOPASSWD sudoers."
		}
		notify_sudo_requested(app, command)
		defer notify_herdr_status(app, .Working)
	} else {
		fmt.printf("%s%s[sudo]%s Run command as root?\n", ANSI_BOLD, ANSI_YELLOW, ANSI_RESET)
		fmt.printf("  %scmd:%s %s\n", ANSI_MUTED, ANSI_RESET, command)
		if len(work_dir) > 0 {
			fmt.printf("  %scwd:%s %s\n", ANSI_MUTED, ANSI_RESET, work_dir)
		}
		notify_sudo_requested(app, command)
		defer notify_herdr_status(app, .Working)
		if !prompt_yes_no("Approve? [y/N]: ") {
			return false, 0, "sudo command denied by user"
		}

		if platform_sudo_check_cached() {
			return true, 0, ""
		}
	}

	for attempt in 0 ..< 3 {
		pw_buf: [256]byte
		defer intrinsics.mem_zero_volatile(&pw_buf[0], len(pw_buf))

		n, ok := read_password_into("[sudo] password: ", pw_buf[:])
		if !ok {
			return false, 0, "sudo authentication cancelled"
		}
		if platform_sudo_validate(pw_buf[:n]) {
			if platform_sudo_check_cached() {
				return true, 0, ""
			}
			// Fallback when sudoers has timestamp_timeout=0 (no credential caching).
			copy_n := min(n, len(fallback_pw_buf))
			copy(fallback_pw_buf[:copy_n], pw_buf[:copy_n])
			return true, copy_n, ""
		}
		if attempt < 2 {
			fmt.println("Sorry, try again.")
		}
	}
	return false, 0, "sudo authentication failed (3 incorrect password attempts)"
}

@(private = "file")
tool_bash :: proc(args_json: string, allocator: runtime.Allocator) -> (string, bool) {
	args: struct {
		command:      string `json:"command"`,
		cwd:          string `json:"cwd"`,
		timeout:      int    `json:"timeout"`,
		timeout_secs: int    `json:"timeout_secs"`,
		sudo:         bool   `json:"sudo"`,
	}
	if err := json.unmarshal_string(args_json, &args, allocator = context.temp_allocator); err != nil {
		return fmt.aprintf("invalid bash arguments: %v", err, allocator = allocator), true
	}
	if len(strings.trim_space(args.command)) == 0 {
		return strings.clone("bash requires a non-empty command", allocator), true
	}
	when ODIN_OS != .Windows {
		if !args.sudo && !platform_is_elevated() && command_has_leading_sudo(args.command) {
			return strings.clone(
				"Do not invoke 'sudo' directly inside the bash command (it can hang waiting for a password). Pass sudo=true and omit the leading 'sudo ' prefix.",
				allocator,
			), true
		}
	}
	req_timeout := args.timeout if args.timeout > 0 else args.timeout_secs
	timeout_secs := req_timeout if req_timeout > 0 else DEFAULT_BASH_TIMEOUT_SECS
	if timeout_secs > MAX_BASH_TIMEOUT_SECS {
		timeout_secs = MAX_BASH_TIMEOUT_SECS
	}
	work_dir := ""
	if len(strings.trim_space(args.cwd)) > 0 {
		work_dir = resolve_tool_path(strings.trim_space(args.cwd), context.temp_allocator)
		if info, serr := os.stat(work_dir, context.temp_allocator); serr != nil || info.type != .Directory {
			return fmt.aprintf("invalid cwd directory: %s", args.cwd, allocator = allocator), true
		}
	} else if g_tool_active_app != nil && g_tool_active_app.parent_app != nil && len(g_tool_active_app.cwd) > 0 && g_tool_active_app.cwd != g_tool_active_app.parent_app.cwd {
		work_dir = g_tool_active_app.cwd
	}

	argv: []string
	fallback_pw_buf: [256]byte
	fallback_pw_len := 0
	defer intrinsics.mem_zero_volatile(&fallback_pw_buf[0], len(fallback_pw_buf))

	if args.sudo {
		sudo_mode := g_tool_active_app.sudo_mode if g_tool_active_app != nil else Sudo_Mode.Off
		if sudo_mode == .Off {
			return strings.clone("sudo is disabled (sudo_mode=off). Use /sudo ask or /sudo nopasswd to enable.", allocator), true
		}
		if platform_is_elevated() {
			argv, _ = platform_shell_command(args.command, context.temp_allocator)
		} else {
			when ODIN_OS == .Windows {
				return strings.clone(
					"sudo=true requires Administrator privileges on Windows. Please run mimir from an elevated (Administrator) terminal.",
					allocator,
				), true
			} else {
				if sudo_mode == .NoPasswd {
					argv, _ = platform_shell_sudo_command(args.command, false, context.temp_allocator)
				} else {
					is_root := g_tool_active_app != nil && g_tool_active_app.parent_app == nil
					if !is_root {
						return strings.clone(
							"sudo is not allowed from sub-agents in sudo_mode=ask/auto. Ask the root agent to run the privileged command, or switch to /sudo nopasswd.",
							allocator,
						), true
					}
					if sudo_mode == .Ask && (!g_tool_active_app.ui.is_tty || !platform_is_stdin_tty()) {
						return strings.clone(
							"sudo requires an interactive TTY for confirmation (sudo_mode=ask). Use --sudo nopasswd for non-interactive runs with NOPASSWD sudoers.",
							allocator,
						), true
					}
					approved, pw_len, err_msg := tool_bash_approve_sudo(
						g_tool_active_app,
						args.command,
						work_dir,
						fallback_pw_buf[:],
						skip_confirm = sudo_mode == .Auto,
					)
					if !approved {
						return strings.clone(err_msg, allocator), true
					}
					fallback_pw_len = pw_len
					argv, _ = platform_shell_sudo_command(args.command, fallback_pw_len > 0, context.temp_allocator)
				}
			}
		}
	} else {
		argv, _ = platform_shell_command(args.command, context.temp_allocator)
	}

	stdout_r, stdout_w, perr1 := os.pipe()
	if perr1 != nil {
		return fmt.aprintf("failed to create stdout pipe: %v", perr1, allocator = allocator), true
	}
	defer os.close(stdout_r)

	stderr_r, stderr_w, perr2 := os.pipe()
	if perr2 != nil {
		os.close(stdout_w)
		return fmt.aprintf("failed to create stderr pipe: %v", perr2, allocator = allocator), true
	}
	defer os.close(stderr_r)

	stdin_r: ^os.File = nil
	stdin_w: ^os.File = nil
	if fallback_pw_len > 0 {
		var_r, var_w, perr3 := os.pipe()
		if perr3 != nil {
			os.close(stdout_w)
			os.close(stderr_w)
			return fmt.aprintf("failed to create stdin pipe: %v", perr3, allocator = allocator), true
		}
		stdin_r = var_r
		stdin_w = var_w
	}

	sp: Platform_Shell_Process
	start_err: os.Error
	{
		defer os.close(stdout_w)
		defer os.close(stderr_w)
		defer if stdin_r != nil {
			os.close(stdin_r)
		}
		sp, start_err = platform_shell_start(argv, stdout_w, stderr_w, work_dir, stdin_r)
	}
	if stdin_w != nil {
		if start_err == nil {
			_, _ = os.write(stdin_w, fallback_pw_buf[:fallback_pw_len])
			nl := [1]byte{'\n'}
			_, _ = os.write(stdin_w, nl[:])
		}
		intrinsics.mem_zero_volatile(&fallback_pw_buf[0], len(fallback_pw_buf))
		os.close(stdin_w)
	}
	if start_err != nil {
		return fmt.aprintf("failed to execute command: %v", start_err, allocator = allocator), true
	}
	defer platform_shell_cleanup(&sp)

	stdout_b := make([dynamic]byte, 0, 1024, context.temp_allocator)
	stderr_b := make([dynamic]byte, 0, 1024, context.temp_allocator)
	buf: [4096]byte
	stdout_done, stderr_done: bool
	state: os.Process_State
	exited := false
	timed_out := false
	cancelled := false
	deadline := time.now()._nsec + i64(timeout_secs) * i64(time.Second)
	last_live_ns := time.now()._nsec
	last_live_len := 0
	defer if g_tool_active_app != nil && g_tool_active_app.parent_app == nil {
		ui_tool_live_clear(g_tool_active_app)
	}

	for {
		r1 := drain_pipe_available(stdout_r, &stdout_b, buf[:], &stdout_done)
		r2 := drain_pipe_available(stderr_r, &stderr_b, buf[:], &stderr_done)

		if g_tool_active_app != nil {
			is_root := g_tool_active_app.parent_app == nil
			if is_root {
				task_input_poll(g_tool_active_app)
				now_ns := time.now()._nsec
				cur_len := len(stdout_b) + len(stderr_b)
				if cur_len > last_live_len && now_ns - last_live_ns >= 150 * i64(time.Millisecond) {
					last_live_ns = now_ns
					last_live_len = cur_len
					tail_src := stdout_b[:] if len(stdout_b) > 0 else stderr_b[:]
					if r2 && len(stderr_b) > 0 {
						tail_src = stderr_b[:]
					}
					ui_tool_live_update(g_tool_active_app, string(tail_src))
				}
			}
			is_cancelled := sync.atomic_load_explicit(&g_tool_active_app.cancel, .Relaxed) ||
				(g_tool_active_app.parent_app != nil && sync.atomic_load_explicit(&g_tool_active_app.parent_app.cancel, .Relaxed))
			if is_cancelled {
				cancelled = true
				platform_shell_kill(&sp)
				state, _ = os.process_wait(sp.proc_handle, timeout = 2 * time.Second)
				for drain_pipe_available(stdout_r, &stdout_b, buf[:], &stdout_done) {}
				for drain_pipe_available(stderr_r, &stderr_b, buf[:], &stderr_done) {}
				exited = true
				break
			}
		}

		if !exited {
			wstate, werr := os.process_wait(sp.proc_handle, timeout = 0)
			if werr == nil && wstate.exited {
				state = wstate
				exited = true
			}
		}

		if exited {
			// Final drain of buffered pipe bytes after child exit.
			for drain_pipe_available(stdout_r, &stdout_b, buf[:], &stdout_done) {}
			for drain_pipe_available(stderr_r, &stderr_b, buf[:], &stderr_done) {}
			break
		}

		if time.now()._nsec >= deadline {
			timed_out = true
			platform_shell_kill(&sp)
			state, _ = os.process_wait(sp.proc_handle, timeout = 2 * time.Second)
			for drain_pipe_available(stdout_r, &stdout_b, buf[:], &stdout_done) {}
			for drain_pipe_available(stderr_r, &stderr_b, buf[:], &stderr_done) {}
			break
		}

		if !r1 && !r2 {
			time.sleep(15 * time.Millisecond)
		}
	}

	b := strings.builder_make(allocator)
	if len(stdout_b) > 0 {
		strings.write_bytes(&b, stdout_b[:])
	}
	if len(stderr_b) > 0 {
		if strings.builder_len(b) > 0 && !strings.has_suffix(strings.to_string(b), "\n") {
			strings.write_byte(&b, '\n')
		}
		strings.write_bytes(&b, stderr_b[:])
	}
	if cancelled {
		if strings.builder_len(b) > 0 && !strings.has_suffix(strings.to_string(b), "\n") {
			strings.write_byte(&b, '\n')
		}
		strings.write_string(&b, "(command cancelled by user)")
		return strings.to_string(b), true
	}
	if timed_out {
		if strings.builder_len(b) > 0 && !strings.has_suffix(strings.to_string(b), "\n") {
			strings.write_byte(&b, '\n')
		}
		fmt.sbprintf(&b, "(command timed out after %ds)", timeout_secs)
		return strings.to_string(b), true
	}
	if strings.builder_len(b) == 0 {
		fmt.sbprintf(&b, "(exit %d)", state.exit_code)
	} else if state.exit_code != 0 {
		fmt.sbprintf(&b, "\n(exit %d)", state.exit_code)
	}
	return strings.to_string(b), state.exit_code != 0
}
