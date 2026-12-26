package mimir

import "base:runtime"
import "core:bufio"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:thread"
import "core:sync"
import "core:time"
import curl "vendor:curl"

DEFAULT_MODEL :: "gpt-6-luna"
DEFAULT_MAX_TURNS :: 0 // 0 = unbounded (pi default)
DEFAULT_TIMEOUT_SECS :: c.long(180)
DEFAULT_SYSTEM_PROMPT :: "" // Empty = dynamically build pi-style default system prompt for active tools & cwd
MAX_PROJECT_INSTRUCTIONS_BYTES :: 32 * 1024

Project_Instruction_File :: struct {
	path:    string,
	content: string,
}

// Pi-aligned candidate priority within a single directory.
PROJECT_INSTRUCTION_CANDIDATES :: [5]string{
	"AGENTS.override.md",
	"AGENTS.md",
	"AGENTS.MD",
	"CLAUDE.md",
	"CLAUDE.MD",
}

@(private = "file")
mimir_config_dir :: proc(allocator := context.temp_allocator) -> (dir: string, ok: bool) {
	if cfg_dir, err := os.user_config_dir(context.temp_allocator); err == nil {
		joined, jerr := filepath.join({cfg_dir, "mimir"}, allocator)
		return joined, jerr == nil
	}
	home, herr := os.user_home_dir(context.temp_allocator)
	if herr != nil {
		return "", false
	}
	joined, jerr := filepath.join({home, ".config", "mimir"}, allocator)
	return joined, jerr == nil
}

@(private = "file")
append_instruction_from_dir :: proc(
	dir: string,
	files: ^[dynamic]Project_Instruction_File,
	seen: ^map[string]bool,
	total_bytes: ^int,
	allocator: runtime.Allocator,
) {
	for name in PROJECT_INSTRUCTION_CANDIDATES {
		fpath, jerr := filepath.join({dir, name}, context.temp_allocator)
		if jerr != nil || !os.exists(fpath) {
			continue
		}
		info, serr := os.stat(fpath, context.temp_allocator)
		if serr != nil || info.type != .Regular || info.size <= 0 {
			continue
		}
		norm_key, _ := strings.replace_all(fpath, "\\", "/", context.temp_allocator)
		if seen[norm_key] {
			break
		}
		data, rerr := os.read_entire_file(fpath, context.temp_allocator)
		if rerr != nil {
			continue
		}
		raw := string(data)
		// Strip UTF-8 BOM if present (matching pi's stripBom).
		raw = strings.trim_prefix(raw, "\xef\xbb\xbf")
		text := strings.trim_space(raw)
		if len(text) == 0 {
			continue
		}
		rem := MAX_PROJECT_INSTRUCTIONS_BYTES - total_bytes^
		if rem <= 0 {
			break
		}
		if len(text) > rem {
			text = fmt.tprintf("%s\n...[truncated]", text[:rem])
		}
		total_bytes^ += len(text)
		seen[norm_key] = true
		append(files, Project_Instruction_File{
			path    = strings.clone(norm_key, allocator),
			content = strings.clone(text, allocator),
		})
		break // Only load highest-priority instruction file per directory.
	}
}

// Discovers global (~/.config/mimir/) and ancestor (git root -> cwd) instruction files
// using pi's candidate order (AGENTS.override.md, AGENTS.md, AGENTS.MD, CLAUDE.md, CLAUDE.MD),
// deduplicated and capped at MAX_PROJECT_INSTRUCTIONS_BYTES.
discover_project_instructions :: proc(
	cwd: string,
	allocator := context.temp_allocator,
	include_global := true,
) -> []Project_Instruction_File {
	start := cwd if len(cwd) > 0 else "."
	abs_start, abs_err := filepath.abs(start, context.temp_allocator)
	if abs_err == nil && len(abs_start) > 0 {
		start = abs_start
	}

	// Collect ancestor directories up to git root (or just start if no .git found).
	dirs := make([dynamic]string, 0, 8, context.temp_allocator)
	cur := start
	found_git := false
	for _ in 0 ..< 32 {
		append(&dirs, cur)
		git_path, jerr := filepath.join({cur, ".git"}, context.temp_allocator)
		if jerr == nil && os.exists(git_path) {
			found_git = true
			break
		}
		parent := filepath.dir(cur)
		if len(parent) == 0 || parent == cur {
			break
		}
		cur = parent
	}
	if !found_git && len(dirs) > 1 {
		resize(&dirs, 1)
	}

	files := make([dynamic]Project_Instruction_File, 0, 4, allocator)
	seen := make(map[string]bool, 8, context.temp_allocator)
	total_bytes := 0

	if include_global {
		if cfg_dir, ok := mimir_config_dir(context.temp_allocator); ok {
			append_instruction_from_dir(cfg_dir, &files, &seen, &total_bytes, allocator)
		}
	}

	// Iterate outermost (repo root) -> innermost (cwd) so nearer instructions override.
	for i := len(dirs) - 1; i >= 0; i -= 1 {
		append_instruction_from_dir(dirs[i], &files, &seen, &total_bytes, allocator)
	}
	return files[:]
}

build_default_system_prompt :: proc(app: ^App, allocator := context.temp_allocator, include_tools := true) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(
		&b,
		"You are a coding assistant running inside mimir, a coding agent harness. Help users inspect files, run commands, and modify code.",
	)

	active_tools := app.tools if include_tools else nil

	// <tools>
	strings.write_string(&b, "\n\n<tools>\n")
	if len(active_tools) == 0 {
		strings.write_string(&b, "(none)\n</tools>")
	} else {
		for t, i in active_tools {
			if i > 0 {
				strings.write_byte(&b, '\n')
			}
			snippet := t.description
			switch t.name {
			case "read":
				snippet = "Read file or directory (path:50-120, comma lists, :-60, :raw; 2-level dir tree; defaults to 300 lines)"
			case "write":
				snippet = "Create, overwrite, or append (append=true) files"
			case "edit":
				snippet = "Make precise file edits with exact text replacement"
			case "list_dir":
				snippet = "List directory entries (built-in, no external ls needed)"
			case "find_files":
				snippet = "Find files recursively by glob pattern (built-in, no external find needed)"
			case "grep":
				snippet = "Search file contents by regex (default) or literal; supports ';'-separated paths, '!glob' exclusions, skip pagination, grouped by file"
			case "bash":
				snippet = fmt.tprintf("Execute shell commands via %s", platform_shell_name())
			case "subagent":
				snippet = "Spawn an isolated sub-agent (mode='explore' read-only/parallel-safe, or 'worker' for edits)"
			case "subagents":
				snippet = "Run a batch of isolated sub-agents in parallel (explore tasks concurrent, worker tasks sequential)"
			}
			fmt.sbprintf(&b, "- %s: %s", t.name, snippet)
		}
		strings.write_string(&b, "\n\nAdditional tools may be available.\n</tools>")
	}

	// <rules>
	has_read, has_bash, has_edit, has_write, has_list, has_find, has_grep, has_subagent: bool
	for t in active_tools {
		switch t.name {
		case "read":                has_read = true
		case "bash":                has_bash = true
		case "edit":                has_edit = true
		case "write":               has_write = true
		case "list_dir":            has_list = true
		case "find_files":          has_find = true
		case "grep":                has_grep = true
		case "subagent", "subagents": has_subagent = true
		}
	}
	strings.write_string(&b, "\n\n<rules>")
	if len(active_tools) > 0 {
		strings.write_string(
			&b,
			"\n- Every turn costs seconds and tokens: batch independent read-only tool calls (read, grep, list_dir, find_files) in the same turn so they execute in parallel.",
		)
		strings.write_string(
			&b,
			"\n- Direct entry: if the request names a file or directory, read it on turn 1; if it names a symbol or concept, grep for it on turn 1. Avoid exploratory ls/find/cat turns.",
		)
		if has_list || has_find || has_grep {
			strings.write_string(
				&b,
				"\n- Prefer built-in grep (regex alternation like 'a|b', ';'-separated paths, '!glob' exclusions), read (files or dirs), list_dir, and find_files over bash.",
			)
		} else if has_bash {
			strings.write_string(&b, "\n- Use bash for file operations like ls, rg, find")
		}
		if has_read {
			strings.write_string(&b, "\n- File/directory reads: use read (a directory path returns a compact 2-level tree) instead of cat/sed or recursive list_dir. Read small files whole; ranges only for large files. NEVER open guessed files or re-read content already in context.")
		}
		strings.write_string(&b, "\n- Question or investigation: read and answer; the output is the proof; execute nothing.")
		if has_edit {
			strings.write_string(&b, "\n- Use edit for targeted changes.")
			strings.write_string(
				&b,
				"\n- old_text must exactly and uniquely match the original file. Keep matches short without including large unchanged regions.",
			)
		}
		if has_write {
			strings.write_string(&b, "\n- Use write only for new files or complete rewrites. For very large files (>400 lines or multi-page documents), write the first part and extend it in chunks with write(append=true) rather than one giant tool call.")
		}
		if has_bash {
			fmt.sbprintf(
				&b,
				"\n- When using bash, emit commands valid for os=%s shell=%s.",
				platform_os_name(),
				platform_shell_name(),
			)
		}
		if has_subagent {
			strings.write_string(
				&b,
				"\n- Use subagent/subagents for parallelizable research across multiple areas or isolated subtasks; prefer mode='explore' for read-only parallel investigation and mode='worker' for targeted code changes.",
			)
		}
	}
	strings.write_string(&b, "\n- Be concise in your responses")
	strings.write_string(&b, "\n- Show file paths clearly when working with files")
	strings.write_string(&b, "\n</rules>")

	// <env> & <cwd>
	cwd := app.cwd if len(app.cwd) > 0 else "."
	cwd_norm, _ := strings.replace_all(cwd, "\\", "/", context.temp_allocator)
	fmt.sbprintf(&b, "\n\n<env>\nos: %s\nshell: %s\n</env>", platform_os_name(), platform_shell_name())
	fmt.sbprintf(&b, "\n\n<cwd>\n%s\n</cwd>", cwd_norm)

	// <project_instructions> (auto-discovered AGENTS.md / CLAUDE.md)
	instrs := discover_project_instructions(cwd, context.temp_allocator)
	if len(instrs) > 0 {
		strings.write_string(&b, "\n\n<project_instructions>")
		for f in instrs {
			fmt.sbprintf(&b, "\n# %s\n%s\n", f.path, f.content)
		}
		strings.write_string(&b, "</project_instructions>")
	}

	return strings.to_string(b)
}

effective_system_prompt :: proc(app: ^App, allocator := context.temp_allocator, include_tools := true) -> string {
	if len(app.system_prompt) > 0 {
		return app.system_prompt
	}
	return build_default_system_prompt(app, allocator, include_tools = include_tools)
}

Command :: enum {
	Chat,
	Run,
	Models,
	Sessions,
	Settings,
	Theme,
	System_Prompt,
	Login,
	Help,
}

Slash_Command :: enum {
	None,
	Help,
	Model,
	Think,
	Theme,
	Models,
	Sudo,
	Notify,
	Settings,
	Save_Settings,
	System_Prompt,
	Login,
	Provider,
	Sessions,
	Save,
	Restore,
	Fork,
	Rewind,
	Export,
	Subagent,
	Parallel,
	Compact,
	Queue,
	Clear,
	Quit,
}

App :: struct {
	// CLI / config
	cmd:                Command,
	preferred_provider: string, // "", "copilot", "sierra"
	auth:               Copilot_Auth,
	base_url:           string,
	model:              string,
	api:                API_Mode,
	thinking_level:     string, // "", "low", "medium", "high"
	theme:              string, // "default" or theme name
	system_prompt:      string,
	cwd:                string,
	max_turns:          int,
	timeout_secs:       c.long,
	idle_timeout_secs:  c.long,
	compaction:         Compaction_Config,
	sudo_mode:          Sudo_Mode,
	notify_mode:        Notify_Mode,

	// Cached catalogue & runtime resources
	models:         []Copilot_Model,
	tools:          []Tool,
	curl:           ^curl.CURL,
	auth_mu:        sync.Mutex, // Protects concurrent Copilot token refresh from parallel sub-agents
	stats_mu:       sync.Mutex, // Protects concurrent usage/cost aggregation from parallel sub-agents
	parent_app:     ^App,       // Non-nil when this App is an isolated sub-agent child
	subagent_depth: int,
	subagent_label: string,

	// Conversation state (allocated in session_arena)
	turns:              [dynamic]Turn,
	total_tokens:       i64,
	stats:              Session_Stats,
	session_id:         string,
	session_created_at: i64,

	// Message queue captured while a task is running
	queue_mu:        sync.Mutex,
	queued_messages: [dynamic]string,
	queued_draft:    [dynamic]byte,
	task_capture:    Task_Input_Capture,

	// In-flight streaming / tool execution & UI state
	is_streaming:        bool,
	is_running_tool:     bool,
	cancel:              bool,
	force_fresh_connect: bool,
	stream_think:        strings.Builder,
	stream_text:         strings.Builder,
	ui:                  UI_State,

	// Session arena (cleared on /clear; temp_allocator is the per-turn arena)
	session_arena:  mem.Dynamic_Arena,
}

app_session_allocator :: proc(app: ^App) -> runtime.Allocator {
	return mem.dynamic_arena_allocator(&app.session_arena)
}

app_init :: proc(app: ^App) {
	mem.dynamic_arena_init(&app.session_arena)
	cwd, err := os.get_working_directory(context.allocator)
	app.cmd = .Chat
	app.model = DEFAULT_MODEL
	app.api = .Auto
	app.thinking_level = "high"
	app.system_prompt = DEFAULT_SYSTEM_PROMPT
	app.theme = "default"
	app.cwd = cwd if err == nil else "."
	app.max_turns = DEFAULT_MAX_TURNS
	app.timeout_secs = DEFAULT_TIMEOUT_SECS
	app.idle_timeout_secs = DEFAULT_STREAM_IDLE_TIMEOUT_SECS
	app.compaction = compaction_default_config()
	app.sudo_mode = .Ask
	app.notify_mode = .Auto
	app.tools = default_tools()
	settings_load(app)
	app.curl = curl.easy_init()
	app.turns = make([dynamic]Turn, 0, 16, app_session_allocator(app))
	app.queued_messages = make([dynamic]string, 0, 8, context.allocator)
	app.queued_draft = make([dynamic]byte, 0, 128, context.allocator)
	app.stream_think = strings.builder_make(context.allocator)
	app.stream_text = strings.builder_make(context.allocator)
	app.ui = ui_init()

	platform_install_sigint(app)
}

app_destroy :: proc(app: ^App) {
	task_input_end(&app.task_capture)
	platform_clear_sigint()
	platform_console_restore()
	if app.curl != nil {
		curl.easy_cleanup(app.curl)
	}
	app_clear_queued_messages(app)
	delete(app.queued_messages)
	delete(app.queued_draft)
	strings.builder_destroy(&app.stream_think)
	strings.builder_destroy(&app.stream_text)
	ui_destroy(&app.ui)
	mem.dynamic_arena_destroy(&app.session_arena)
}

app_clear_session :: proc(app: ^App) {
	mem.dynamic_arena_free_all(&app.session_arena)
	app.turns = make([dynamic]Turn, 0, 16, app_session_allocator(app))
	app.total_tokens = 0
	app.stats = {}
	app.session_id = ""
	app.session_created_at = 0
}

app_ensure_auth :: proc(app: ^App) -> bool {
	auth, err := copilot_resolve_auth(app.preferred_provider, context.allocator)
	if len(err) > 0 {
		ui_error(app, err)
		return false
	}
	app.auth = auth
	app.base_url = copilot_base_url(auth, context.allocator)
	return true
}

app_sync_default_model_for_provider :: proc(app: ^App, announce := false) {
	if len(app.models) == 0 {
		return
	}
	for m in app.models {
		if m.id == app.model {
			return
		}
		if auth_provider(app.auth) == .Ollama && !strings.contains_rune(app.model, ':') && m.id == fmt.tprintf("%s:latest", app.model) {
			return
		}
	}
	prov := auth_provider(app.auth)
	if prov == .Gemini {
		picked := app.models[0].id
		for m in app.models {
			if m.id == "gemini-2.5-flash" {
				picked = m.id
				break
			}
		}
		app.model = strings.clone(picked, context.allocator)
		if announce {
			ui_info(app, "default model set to %s (use /models to see all %s models)", app.model, provider_name(prov))
		}
		return
	}
	if prov == .Sierra || prov == .Ollama {
		app.model = strings.clone(app.models[0].id, context.allocator)
		if announce {
			ui_info(app, "default model set to %s (use /models to see all %s models)", app.model, provider_name(prov))
		}
	}
}

app_preload_models :: proc(app: ^App) {
	if len(app.models) > 0 || !auth_has_credentials(app.auth) {
		return
	}
	if models, _, err := copilot_fetch_models(app, context.allocator); len(err) == 0 {
		app.models = models
		app_sync_default_model_for_provider(app)
	}
}

// --- Agent Loop ---

@(private = "file")
maybe_auto_compact :: proc(app: ^App, reason: string) -> bool {
	if !compaction_should_auto_compact(app) {
		return false
	}
	return run_auto_compact(app, reason)
}

@(private = "file")
run_auto_compact :: proc(app: ^App, reason: string) -> bool {
	ctx_now := compaction_estimate_context_tokens(app)
	ctx_max := copilot_model_max_context(app)
	ui_info(
		app,
		"auto-compacting context (%s: %s/%s tokens)...",
		reason,
		format_tokens_short(ctx_now, context.temp_allocator),
		format_tokens_short(ctx_max, context.temp_allocator),
	)
	res, cerr := compaction_run(app, manual = false)
	if len(cerr) > 0 {
		// If auto-compact hit keep_recent_tokens boundary on an overflow, retry forcing cut.
		if reason == "context overflow" {
			res, cerr = compaction_run(app, manual = true)
		}
	}
	if len(cerr) > 0 {
		ui_info(app, "auto-compaction skipped: %s", cerr)
		return false
	}
	ui_info(
		app,
		"compacted %d turn(s), kept %d (%s → %s tokens)",
		res.summarized_turns,
		res.kept_turns,
		format_tokens_short(res.tokens_before, context.temp_allocator),
		format_tokens_short(res.tokens_after, context.temp_allocator),
	)
	return true
}

@(private = "file")
is_parallel_safe_call :: proc(call: Tool_Call) -> bool {
	switch call.name {
	case "read", "list_dir", "find_files", "grep":
		return true
	case "subagent":
		return subagent_call_is_parallel_safe(call)
	}
	return false
}

@(private = "file")
Parallel_Tool_Job :: struct {
	app:     ^App,
	tools:   []Tool,
	call:    Tool_Call,
	alloc:   runtime.Allocator,
	output:  string,
	is_err:  bool,
	elapsed: time.Duration,
}

@(private = "file")
parallel_tool_worker :: proc(t: ^thread.Thread) {
	defer free_all(context.temp_allocator)
	job := (^Parallel_Tool_Job)(t.data)
	t0 := time.tick_now()
	job.output, job.is_err = dispatch_tool(job.tools, job.call, job.alloc, job.app)
	job.elapsed = time.tick_since(t0)
}

@(private = "file")
append_cancelled_tool_results :: proc(app: ^App, calls: []Tool_Call, from_idx: int, alloc: runtime.Allocator) {
	for i := from_idx; i < len(calls); i += 1 {
		c := calls[i]
		append(
			&app.turns,
			Turn {
				role      = .Tool_Result,
				call_id   = c.id,
				tool_name = c.name,
				text      = strings.clone("(tool execution cancelled by user)", alloc),
				is_error  = true,
			},
		)
	}
}

execute_turn_tool_calls :: proc(app: ^App, calls: []Tool_Call, alloc: runtime.Allocator, quiet := false) -> (cancelled: bool) {
	is_root := app.parent_app == nil
	idx := 0
	for idx < len(calls) {
		if app.cancel || (app.parent_app != nil && app.parent_app.cancel) {
			if is_root {
				app.cancel = false
			}
			append_cancelled_tool_results(app, calls, idx, alloc)
			return true
		}

		// Batch consecutive parallel-safe tool calls (read-only tools & explore subagents) when 2+ appear together.
		run_end := idx
		for run_end < len(calls) && is_parallel_safe_call(calls[run_end]) {
			run_end += 1
		}
		batch_len := run_end - idx
		if batch_len >= 2 {
			if !quiet {
				for j := idx; j < run_end; j += 1 {
					ui_tool_call(app, calls[j])
				}
			}
			jobs := make([]Parallel_Tool_Job, batch_len, context.temp_allocator)
			threads := make([]^thread.Thread, batch_len, context.temp_allocator)
			if is_root {
				app.is_running_tool = true
				ui_set_active_tool(app, fmt.tprintf("%d tools", batch_len))
			}
			// Run parallel batch in bounded waves (e.g. max 4 concurrent sub-agents) so we don't overload APIs/threads.
			wave_limit := SUBAGENT_MAX_PARALLEL if calls[idx].name == "subagent" else batch_len
			for k := 0; k < batch_len; k += 1 {
				if calls[idx + k].name == "subagent" {
					wave_limit = SUBAGENT_MAX_PARALLEL
					break
				}
			}
			for wave_start := 0; wave_start < batch_len; wave_start += wave_limit {
				wave_end := min(wave_start + wave_limit, batch_len)
				for k := wave_start; k < wave_end; k += 1 {
					job_app: ^App = app if calls[idx + k].name == "subagent" else nil
					jobs[k] = Parallel_Tool_Job{app = job_app, tools = app.tools, call = calls[idx + k], alloc = context.allocator}
					if th := thread.create(parallel_tool_worker); th != nil {
						th.data = &jobs[k]
						threads[k] = th
						thread.start(th)
					} else {
						t0 := time.tick_now()
						jobs[k].output, jobs[k].is_err = dispatch_tool(app.tools, calls[idx + k], context.allocator, job_app)
						jobs[k].elapsed = time.tick_since(t0)
					}
				}
				for k := wave_start; k < wave_end; k += 1 {
					if threads[k] != nil {
						thread.join(threads[k])
						thread.destroy(threads[k])
						threads[k] = nil
					}
				}
			}
			if is_root {
				ui_set_active_tool(app, "")
				app.is_running_tool = false
				task_input_poll(app)
			}

			for k := 0; k < batch_len; k += 1 {
				c := calls[idx + k]
				out := strings.clone(jobs[k].output, alloc)
				delete(jobs[k].output, jobs[k].alloc)
				if !quiet {
					ui_tool_result(app, c.name, out, jobs[k].is_err, jobs[k].elapsed)
				}
				append(
					&app.turns,
					Turn {
						role      = .Tool_Result,
						call_id   = c.id,
						tool_name = c.name,
						text      = out,
						is_error  = jobs[k].is_err,
					},
				)
			}
			idx = run_end
			if app.cancel || (app.parent_app != nil && app.parent_app.cancel) {
				if is_root {
					app.cancel = false
				}
				append_cancelled_tool_results(app, calls, idx, alloc)
				return true
			}
			continue
		}

		call := calls[idx]
		if is_root {
			task_input_poll(app)
			ui_set_active_tool(app, call.name)
		}
		if !quiet {
			ui_tool_call(app, call)
		}
		t0 := time.tick_now()
		out, is_err := dispatch_tool(app.tools, call, alloc, app)
		tool_elapsed := time.tick_since(t0)
		if is_root {
			ui_set_active_tool(app, "")
			task_input_poll(app)
		}
		if !quiet {
			ui_tool_result(app, call.name, out, is_err, tool_elapsed)
		}
		append(
			&app.turns,
			Turn {
				role      = .Tool_Result,
				call_id   = call.id,
				tool_name = call.name,
				text      = out,
				is_error  = is_err,
			},
		)
		idx += 1
		if app.cancel || (app.parent_app != nil && app.parent_app.cancel) {
			if is_root {
				app.cancel = false
			}
			append_cancelled_tool_results(app, calls, idx, alloc)
			return true
		}
	}
	return false
}

agent_run_prompt :: proc(app: ^App, prompt: string, autosave := true) -> (ok: bool) {
	start_tick := time.tick_now()
	sync.mutex_lock(&app.ui.mu)
	app.ui.task_start_tick = start_tick
	app.ui.task_running = true
	sync.mutex_unlock(&app.ui.mu)
	notify_response_started(app)
	defer {
		elapsed := time.tick_since(start_tick)
		sync.mutex_lock(&app.ui.mu)
		app.ui.task_running = false
		sync.mutex_unlock(&app.ui.mu)
		if app.parent_app == nil {
			sync.mutex_lock(&app.stats_mu)
			app.stats.last_response_duration = elapsed
			sync.mutex_unlock(&app.stats_mu)
		}
		notify_response_done(app, ok, app_is_cancelled(app), elapsed)
	}

	task_input_start(app)
	defer task_input_end(&app.task_capture)

	// Ensure no dangling tool_calls from an interrupted turn precede the new user turn.
	session_repair_tool_turns(app)

	// Pre-prompt auto-compaction check (matching pi's _prepareRun check).
	_ = maybe_auto_compact(app, "threshold exceeded")

	alloc := app_session_allocator(app)
	user_turn_idx := len(app.turns)
	append(&app.turns, Turn{role = .User, text = strings.clone(prompt, alloc)})
	defer if autosave && len(app.turns) > 0 {
		_, _ = session_save(app)
	}

	overflow_retried := false
	stall_continuations := 0

	for step := 0; app.max_turns <= 0 || step < app.max_turns; step += 1 {
		defer free_all(context.temp_allocator)

		// Between-turn auto-compaction check before next assistant response (matching pi).
		if step > 0 {
			_ = maybe_auto_compact(app, "threshold exceeded")
		}

		task_input_poll(app)
		initiator := "user" if step == 0 else "agent"
		turn, err, interrupted := copilot_stream_turn(app, initiator)
		task_input_poll(app)
		if interrupted {
			// Preserve the partial assistant text already streamed to the user and continue
			// automatically on mid-stream disconnects (bounded to MAX_STALL_CONTINUATIONS).
			append(&app.turns, turn)
			if autosave {
				_, _ = session_save(app)
			}
			if stall_continuations < MAX_STALL_CONTINUATIONS && !app_is_cancelled(app) {
				stall_continuations += 1
				wait_ms := retry_backoff_jittered_ms(stall_continuations - 1, 0)
				ui_info(
					app,
					"stream interrupted (%s); continuing in %.1fs (%d/%d)...",
					err,
					f64(wait_ms) / 1000.0,
					stall_continuations,
					MAX_STALL_CONTINUATIONS,
				)
				if !sleep_cancelable(app, wait_ms) {
					ui_info(app, "cancelled")
					return false
				}
				append(
					&app.turns,
					Turn{
						role = .User,
						text = strings.clone(
							"The provider connection dropped mid-response. Continue directly from where you stopped without repeating or summarizing what you already wrote.",
							alloc,
						),
					},
				)
				step -= 1
				continue
			}
			ui_error(app, err)
			return false
		}
		if len(err) > 0 {
			// Single compact-and-retry recovery attempt on provider context overflow error.
			if !overflow_retried && app.compaction.enabled && is_context_overflow_error(err) {
				overflow_retried = true
				if run_auto_compact(app, "context overflow") {
					step -= 1
					continue
				}
			}
			// Roll back orphan .User turn if the initial request failed before any assistant turn was appended.
			if step == 0 && len(app.turns) == user_turn_idx + 1 && app.turns[user_turn_idx].role == .User {
				pop(&app.turns)
			}
			ui_error(app, err)
			return false
		}
		overflow_retried = false
		stall_continuations = 0
		append(&app.turns, turn)
		if autosave {
			_, _ = session_save(app)
		}

		if len(turn.tool_calls) == 0 {
			return true
		}

		cancelled := execute_turn_tool_calls(app, turn.tool_calls, alloc)
		if autosave {
			_, _ = session_save(app)
		}
		if cancelled {
			ui_info(app, "cancelled")
			return false
		}

		// Mid-turn steering: drain any queued follow-up messages typed while tools/streaming ran
		// directly into the conversation so the user can steer the agent without pressing Ctrl-C.
		if app.parent_app == nil {
			task_input_poll(app)
			steered := drain_steering_messages(app, alloc)
			if steered && autosave {
				_, _ = session_save(app)
			}
		}
	}
	ui_error(app, fmt.tprintf("reached max turns (%d)", app.max_turns))
	return false
}

// Pops any queued live-input messages (excluding slash commands) and injects them into app.turns
// as a mid-turn user steering message. Returns true if one or more messages were injected.
drain_steering_messages :: proc(app: ^App, alloc: runtime.Allocator) -> bool {
	b := strings.builder_make(context.temp_allocator)
	count := 0
	for {
		sync.mutex_lock(&app.queue_mu)
		if len(app.queued_messages) == 0 {
			sync.mutex_unlock(&app.queue_mu)
			break
		}
		// Leave slash commands in the queue for the outer REPL loop to execute.
		if strings.has_prefix(app.queued_messages[0], "/") {
			sync.mutex_unlock(&app.queue_mu)
			break
		}
		first := app.queued_messages[0]
		ordered_remove(&app.queued_messages, 0)
		msg := strings.clone(first, context.temp_allocator)
		delete(first)
		sync.mutex_unlock(&app.queue_mu)

		if count > 0 {
			strings.write_string(&b, "\n\n")
		}
		strings.write_string(&b, msg)
		count += 1
	}
	if count == 0 {
		return false
	}
	combined := strings.to_string(b)
	append(&app.turns, Turn{role = .User, text = strings.clone(combined, alloc)})
	ui_refresh_task_footer(app)
	preview := combined
	if nl := strings.index_byte(preview, '\n'); nl >= 0 {
		preview = fmt.tprintf("%s…", preview[:nl])
	}
	if len(preview) > 90 {
		preview = fmt.tprintf("%s…", preview[:90])
	}
	ui_info(app, "[steering injected] %s", preview)
	return true
}

// --- Commands & REPL ---

parse_command :: proc(s: string) -> (cmd: Command, ok: bool) {
	switch s {
	case "chat":
		return .Chat, true
	case "run", "ask":
		return .Run, true
	case "models":
		return .Models, true
	case "sessions":
		return .Sessions, true
	case "settings":
		return .Settings, true
	case "theme", "themes":
		return .Theme, true
	case "system-prompt", "system":
		return .System_Prompt, true
	case "login":
		return .Login, true
	case "help", "-h", "--help":
		return .Help, true
	}
	return .Chat, false
}

parse_slash_command :: proc(s: string) -> Slash_Command {
	switch s {
	case "/help", "/h":
		return .Help
	case "/model", "/m":
		return .Model
	case "/think", "/t":
		return .Think
	case "/theme", "/themes":
		return .Theme
	case "/models":
		return .Models
	case "/sudo":
		return .Sudo
	case "/notify":
		return .Notify
	case "/settings":
		return .Settings
	case "/save-settings":
		return .Save_Settings
	case "/system-prompt", "/system":
		return .System_Prompt
	case "/login":
		return .Login
	case "/provider":
		return .Provider
	case "/sessions":
		return .Sessions
	case "/save":
		return .Save
	case "/restore", "/resume":
		return .Restore
	case "/fork":
		return .Fork
	case "/rewind":
		return .Rewind
	case "/export":
		return .Export
	case "/subagent", "/agent":
		return .Subagent
	case "/parallel":
		return .Parallel
	case "/compact":
		return .Compact
	case "/queue":
		return .Queue
	case "/clear":
		return .Clear
	case "/quit", "/exit", "/q":
		return .Quit
	}
	return .None
}

usage :: proc() {
	fmt.eprintln(
		`mimir - minimal GitHub Copilot & ABS SIERRA agent harness in Odin

Usage:
  mimir [chat] [flags]                     Start interactive agent session (default)
  mimir run [flags] <prompt...>            Run one agent task and exit (alias: ask)
  mimir models [--all] [--json]            List models available to your active provider
  mimir sessions                           List saved sessions
  mimir settings [flags] [--save]          Show or save persistent settings
  mimir theme [name] [--save]              List or set color theme
  mimir system-prompt [flags]              Print the effective system prompt to stdout
  mimir login [copilot] [--enterprise <d>] Authenticate with GitHub Copilot OAuth device flow
  mimir login gemini [--key <key>] [--url <url>]
                                           Authenticate with Google Gemini API key
  mimir login sierra [--key <key>] [--url <url>]
                                           Authenticate with ABS SIERRA API key
  mimir login ollama [--url <url>]         Connect to a local or remote Ollama server (default: http://127.0.0.1:11434)
  mimir help                               Show this help

Interactive commands (Tab to autocomplete):
  /model <id>                             Switch active model
  /think off|low|medium|high              Set reasoning/thinking level
  /theme [name]                           List or switch color theme
  /models                                 List available models
  /provider [copilot|gemini|sierra|ollama] Show or switch active provider
  /sessions [query]                       List saved sessions (grouped by project, optional filter)
  /save [id]                              Save current session (auto-saved after each turn)
  /restore [id|#|last]                    Restore a saved session (default: last)
  /fork [turn#] [id]                      Fork current session into a new session (optionally at turn#)
  /rewind [turn#]                         List user turns or rewind session to user turn #
  /export [path.md|path.html]             Export current session transcript to Markdown or HTML
  /subagent [--worker|--worktree|--model <id>] <prompt>
                                          Spawn a single isolated sub-agent manually
  /parallel [--model <id>|--worktree] <t1> ;; <t2> [;; ...]
                                          Run multiple sub-agents concurrently
  /compact [instructions]                 Compact conversation history into a summary checkpoint
  /queue [clear]                          Show or clear queued steering/follow-up messages
  /sudo [ask|auto|off|nopasswd]           Configure bash tool sudo mode (POSIX)
  /notify [auto|on|off|test]              Configure or test completion alerts (Zellij / Herdr)
  /settings                               Show active settings
  /save-settings                          Save current settings to settings.json
  /system-prompt                          Print the effective system prompt to stdout
  /login [copilot|gemini|sierra|ollama] [opts]
                                          Authenticate/connect with Copilot, Gemini, SIERRA, or Ollama
  /clear                                  Start a fresh session
  /quit                                   Exit

Flags:
  -p, --provider copilot|gemini|sierra|ollama
                                          Select provider (default: active login)
  -m, --model <id>                        Model ID (default: gpt-6-luna for Copilot, gemini-2.5-flash for Gemini)
  --api auto|chat|responses|messages      Force wire protocol (default: auto)
  -t, --think off|low|medium|high         Enable model reasoning/thinking display
  --theme <name>                          Select color theme (default, deepwhite, tokyonight, ...)
  -s, --system <prompt>                   Override system prompt
  -r, --resume [id|#|last]                Restore a saved session on startup (alias: --restore)
  --tools / --no-tools                    Enable or disable coding tools
  --sudo ask|auto|off|nopasswd            Configure bash tool sudo mode (default: ask)
  --max-turns <n>                         Max tool-loop turns per prompt (0 = unbounded, default: 0)
  --timeout <secs>                        First-event request timeout in seconds (default: 180)
  --idle-timeout <secs>                   Stream idle timeout in seconds (0 = disabled, default: 300)
  --auto-compact / --no-auto-compact      Enable or disable auto-compaction (default: enabled)
  --save-settings                         Persist flag values to settings.json

Auth resolution order:
  1. SIERRA_API_KEY / GEMINI_API_KEY (or GOOGLE_API_KEY) / COPILOT_GITHUB_TOKEN environment variables
  2. ~/.config/mimir/auth.json (created by 'mimir login', 'mimir login gemini', or 'mimir login sierra')
  3. ~/.pi/agent/auth.json (fallback if already authenticated in pi)`,
	)
}

Login_Args :: struct {
	provider:   Provider,
	enterprise: string,
	api_key:    string,
	base_url:   string,
}

parse_login_args :: proc(args: []string) -> (out: Login_Args, err_msg: string) {
	out.provider = .Copilot
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case a == "sierra" || a == "abs" || a == "abs-sierra" || a == "--sierra":
			out.provider = .Sierra
		case a == "ollama" || a == "local" || a == "--ollama":
			out.provider = .Ollama
		case a == "gemini" || a == "google" || a == "google-gemini" || a == "--gemini":
			out.provider = .Gemini
		case a == "copilot" || a == "github" || a == "github-copilot" || a == "--copilot":
			out.provider = .Copilot
		case a == "--enterprise":
			if i + 1 >= len(args) {
				return {}, "missing value for --enterprise"
			}
			out.enterprise = args[i + 1]
			i += 1
		case a == "--key" || a == "--api-key":
			if i + 1 >= len(args) {
				return {}, "missing value for --key"
			}
			out.api_key = args[i + 1]
			if out.provider != .Gemini {
				out.provider = .Sierra
			}
			i += 1
		case a == "--url" || a == "--base-url":
			if i + 1 >= len(args) {
				return {}, "missing value for --url"
			}
			out.base_url = args[i + 1]
			i += 1
		case !strings.has_prefix(a, "-"):
			if (out.provider == .Sierra || out.provider == .Gemini) && len(out.api_key) == 0 {
				out.api_key = a
			} else if out.provider == .Ollama && len(out.base_url) == 0 {
				out.base_url = a
			} else if out.provider == .Copilot && len(out.enterprise) == 0 {
				out.enterprise = a
			} else {
				return {}, fmt.tprintf("unexpected login argument: %s", a)
			}
		case:
			return {}, fmt.tprintf("unknown login option: %s", a)
		}
	}
	return out, ""
}

perform_login :: proc(app: ^App, args: []string, interactive: bool) -> (ok: bool) {
	parsed, perr := parse_login_args(args)
	if len(perr) > 0 {
		ui_error(app, fmt.tprintf("%s (usage: login [copilot [--enterprise <domain>] | gemini [--key <key>] [--url <url>] | sierra [--key <key>] [--url <url>] | ollama [--url <url>]])", perr))
		return false
	}

	if parsed.provider == .Gemini {
		key := parsed.api_key
		if len(key) == 0 {
			prompt := "Paste your Gemini API key: "
			entered, rok := read_secret_line(prompt, context.temp_allocator)
			if !rok {
				ui_error(app, "Gemini login cancelled")
				return false
			}
			key = entered
			if len(key) == 0 {
				ui_error(app, "Gemini login cancelled (empty API key)")
				return false
			}
		}
		auth, err := gemini_login_api_key(key, parsed.base_url, context.allocator)
		if len(err) > 0 {
			ui_error(app, err)
			return false
		}
		app.auth = auth
		app.preferred_provider = strings.clone("gemini", context.allocator)
		app.base_url = copilot_base_url(auth, context.allocator)
		app.models = nil
		app_preload_models(app)
		path, _ := copilot_auth_file_path(context.temp_allocator)
		if interactive {
			ui_info(app, "logged in to Gemini (%d models available, endpoint: %s, saved to: %s)", len(app.models), app.base_url, path)
			if len(app.models) > 0 {
				ui_info(app, "active model: %s (use /models to list or /model <id> to switch)", app.model)
			}
		} else {
			fmt.printf(
				"Logged in to Gemini (%d models available).\nEndpoint: %s\nSaved credentials to: %s\n",
				len(app.models),
				app.base_url,
				path,
			)
		}
		return true
	}

	if parsed.provider == .Ollama {
		auth, err := ollama_login(parsed.base_url, context.allocator)
		if len(err) > 0 {
			ui_error(app, err)
			return false
		}
		app.auth = auth
		app.preferred_provider = strings.clone("ollama", context.allocator)
		app.base_url = copilot_base_url(auth, context.allocator)
		app.models = nil
		app_preload_models(app)
		path, _ := copilot_auth_file_path(context.temp_allocator)
		if interactive {
			ui_info(app, "connected to Ollama (%d models available, endpoint: %s, saved to: %s)", len(app.models), app.base_url, path)
			if len(app.models) > 0 {
				ui_info(app, "active model: %s (use /models to list or /model <id> to switch)", app.model)
			}
		} else {
			fmt.printf(
				"Connected to Ollama (%d models available).\nEndpoint: %s\nSaved config to: %s\n",
				len(app.models),
				app.base_url,
				path,
			)
		}
		return true
	}

	if parsed.provider == .Sierra {
		key := parsed.api_key
		if len(key) == 0 {
			prompt := "Paste your SIERRA API key: "
			entered, rok := read_secret_line(prompt, context.temp_allocator)
			if !rok {
				ui_error(app, "SIERRA login cancelled")
				return false
			}
			key = entered
			if len(key) == 0 {
				ui_error(app, "SIERRA login cancelled (empty API key)")
				return false
			}
		}
		auth, err := sierra_login_api_key(key, parsed.base_url, context.allocator)
		if len(err) > 0 {
			ui_error(app, err)
			return false
		}
		app.auth = auth
		app.preferred_provider = strings.clone("sierra", context.allocator)
		app.base_url = copilot_base_url(auth, context.allocator)
		app.models = nil
		app_preload_models(app)
		path, _ := copilot_auth_file_path(context.temp_allocator)
		if interactive {
			ui_info(app, "logged in to SIERRA (%d models available, endpoint: %s, saved to: %s)", len(app.models), app.base_url, path)
			if len(app.models) > 0 {
				ui_info(app, "active model: %s (use /models to list or /model <id> to switch)", app.model)
			}
		} else {
			fmt.printf(
				"Logged in to SIERRA (%d models available).\nEndpoint: %s\nSaved credentials to: %s\n",
				len(app.models),
				app.base_url,
				path,
			)
		}
		return true
	}

	auth, err := copilot_login_device_flow(parsed.enterprise)
	if len(err) > 0 {
		ui_error(app, err)
		return false
	}
	app.auth = auth
	app.preferred_provider = strings.clone("copilot", context.allocator)
	app.base_url = copilot_base_url(auth, context.allocator)
	app.models = nil
	app_preload_models(app)
	path, _ := copilot_auth_file_path(context.temp_allocator)
	if interactive {
		ui_info(app, "logged in to Copilot (endpoint: %s, saved to: %s)", app.base_url, path)
	} else {
		fmt.printf(
			"Logged in to Copilot.\nEndpoint: %s\nSaved credentials to: %s\n",
			app.base_url,
			path,
		)
	}
	return true
}

cmd_login :: proc(app: ^App, args: []string) -> int {
	return 0 if perform_login(app, args, interactive = false) else 1
}

cmd_system_prompt :: proc(app: ^App, args: []string) -> int {
	_, ok := parse_agent_flags(app, args)
	if !ok {
		return 1
	}
	fmt.println(effective_system_prompt(app, context.temp_allocator))
	return 0
}

cmd_models :: proc(app: ^App, args: []string) -> int {
	show_all, raw_json_out: bool
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		if a == "--all" {show_all = true}
		if a == "--json" {raw_json_out = true}
		if (a == "--provider" || a == "-p") && i + 1 < len(args) {
			p, pok := parse_provider(args[i + 1])
			if !pok {
				ui_error(app, fmt.tprintf("invalid --provider %q (copilot|gemini|sierra|ollama)", args[i + 1]))
				return 1
			}
			app.preferred_provider = strings.clone(provider_name(p), context.allocator)
			i += 1
		}
	}
	if !app_ensure_auth(app) {
		return 1
	}
	models, raw_json, err := copilot_fetch_models(app)
	if len(err) > 0 {
		ui_error(app, err)
		return 1
	}
	if raw_json_out {
		fmt.println(raw_json)
		return 0
	}
	print_models_table(models, show_all, auth_provider(app.auth), active_model = app.model, is_tty = app.ui.is_tty)
	return 0
}

print_models_table :: proc(models: []Copilot_Model, show_all: bool, prov: Provider = .Copilot, active_model := "", is_tty := false) {
	if prov == .Sierra {
		if is_tty {
			fmt.printf(
				"%s%s  %-34s %-12s %-10s %-12s %s%s\n",
				ANSI_BOLD, ANSI_CYAN, "ID", "PROVIDER", "TYPE", "MAX_TOKENS", "ENDPOINT", ANSI_RESET,
			)
			ui_divider(94, true)
		} else {
			fmt.printf("%-34s %-12s %-10s %-12s %s\n", "ID", "PROVIDER", "TYPE", "MAX_TOKENS", "ENDPOINT")
			fmt.println(strings.repeat("-", 92, context.temp_allocator))
		}
		for m in models {
			endpoints := strings.join(m.supported_endpoints, ",", context.temp_allocator)
			if len(endpoints) == 0 {
				endpoints = "/v1/chat/completions"
			}
			if is_tty {
				is_active := len(active_model) > 0 && m.id == active_model
				mark := fmt.tprintf("%s●%s", ANSI_GREEN, ANSI_RESET) if is_active else " "
				id_col := fmt.tprintf("%s%s", ANSI_BOLD, ANSI_CYAN) if is_active else ""
				fmt.printf(
					"%s %s%-34s%s %s%-12s%s %s%-10s%s %-12d %s%s%s\n",
					mark, id_col, m.id, ANSI_RESET,
					ANSI_SKY, m.vendor, ANSI_RESET,
					ANSI_MUTED, m.capabilities.type, ANSI_RESET,
					m.capabilities.limits.max_output_tokens,
					ANSI_MUTED, endpoints, ANSI_RESET,
				)
			} else {
				fmt.printf(
					"%-34s %-12s %-10s %-12d %s\n",
					m.id,
					m.vendor,
					m.capabilities.type,
					m.capabilities.limits.max_output_tokens,
					endpoints,
				)
			}
		}
		if is_tty {
			fmt.printf("\n%sShowing %d SIERRA models (pass --json for raw response)%s\n", ANSI_MUTED, len(models), ANSI_RESET)
		} else {
			fmt.printf("\nShowing %d SIERRA models (pass --json for raw response)\n", len(models))
		}
		return
	}

	if is_tty {
		fmt.printf(
			"%s%s  %-34s %-12s %-10s %-10s %-7s %s%s\n",
			ANSI_BOLD, ANSI_CYAN, "ID", "VENDOR", "TYPE", "CONTEXT", "TOOLS", "ENDPOINTS", ANSI_RESET,
		)
		ui_divider(102, true)
	} else {
		fmt.printf("%-34s %-12s %-10s %-10s %-8s %s\n", "ID", "VENDOR", "TYPE", "CONTEXT", "TOOLS", "ENDPOINTS")
		fmt.println(strings.repeat("-", 100, context.temp_allocator))
	}
	shown := 0
	for m in models {
		if !show_all && (!m.model_picker_enabled || m.policy.state == "disabled") {
			continue
		}
		endpoints := strings.join(m.supported_endpoints, ",", context.temp_allocator)
		if len(endpoints) == 0 {
			endpoints = "-"
		}
		if is_tty {
			is_active := len(active_model) > 0 && m.id == active_model
			mark := fmt.tprintf("%s●%s", ANSI_GREEN, ANSI_RESET) if is_active else " "
			id_col := fmt.tprintf("%s%s", ANSI_BOLD, ANSI_CYAN) if is_active else ""
			ctx_str := format_tokens_short(i64(m.capabilities.limits.max_context_window_tokens), context.temp_allocator)
			tools_str := fmt.tprintf("%s✓%s      ", ANSI_GREEN, ANSI_RESET) if m.capabilities.supports.tool_calls else fmt.tprintf("%s✗%s      ", ANSI_MUTED, ANSI_RESET)
			fmt.printf(
				"%s %s%-34s%s %s%-12s%s %s%-10s%s %-10s %s %s%s%s\n",
				mark, id_col, m.id, ANSI_RESET,
				ANSI_SKY, m.vendor, ANSI_RESET,
				ANSI_MUTED, m.capabilities.type, ANSI_RESET,
				ctx_str,
				tools_str,
				ANSI_MUTED, endpoints, ANSI_RESET,
			)
		} else {
			fmt.printf(
				"%-34s %-12s %-10s %-10d %-8v %s\n",
				m.id,
				m.vendor,
				m.capabilities.type,
				m.capabilities.limits.max_context_window_tokens,
				m.capabilities.supports.tool_calls,
				endpoints,
			)
		}
		shown += 1
	}
	if is_tty {
		fmt.printf(
			"\n%sShowing %d of %d models (pass --all for full catalogue, --json for raw response)%s\n",
			ANSI_MUTED, shown, len(models), ANSI_RESET,
		)
	} else {
		fmt.printf(
			"\nShowing %d of %d models (pass --all for full catalogue, --json for raw response)\n",
			shown,
			len(models),
		)
	}
}

print_settings :: proc(app: ^App) {
	path, _ := settings_file_path(context.temp_allocator)
	think := app.thinking_level if len(app.thinking_level) > 0 else "off"
	prov := app.preferred_provider
	if len(prov) == 0 {
		prov = provider_name(auth_provider(app.auth)) if auth_has_credentials(app.auth) else "auto"
	}
	theme := app.theme if len(app.theme) > 0 else "default"

	if !app.ui.is_tty {
		fmt.printf("settings file:  %s\n", path)
		if proj_path, pok := project_settings_file_path(app.cwd, context.temp_allocator); pok && os.exists(proj_path) {
			fmt.printf("project config: %s (active override)\n", proj_path)
		}
		fmt.printf("provider:       %s\n", prov)
		fmt.printf("model:          %s\n", app.model)
		fmt.printf("api:            %s\n", api_mode_name(app.api))
		fmt.printf("thinking_level: %s\n", think)
		fmt.printf("theme:          %s\n", theme)
		if app.max_turns <= 0 {
			fmt.println("max_turns:      unbounded (0)")
		} else {
			fmt.printf("max_turns:      %d\n", app.max_turns)
		}
		fmt.printf("timeout_secs:   %d (first-event)\n", app.timeout_secs)
		if app.idle_timeout_secs <= 0 {
			fmt.println("idle_timeout:   disabled (0)")
		} else {
			fmt.printf("idle_timeout:   %ds\n", app.idle_timeout_secs)
		}
		fmt.printf("tools_enabled:  %v\n", len(app.tools) > 0)
		fmt.printf("sudo_mode:      %s\n", sudo_mode_name(app.sudo_mode))
		fmt.printf(
			"notify:         %s (host: %s)\n",
			notify_mode_name(app.notify_mode),
			term_env_describe(app.ui.term_env, context.temp_allocator),
		)
		fmt.printf(
			"auto_compact:   %v (reserve=%d, keep_recent=%d)\n",
			app.compaction.enabled,
			app.compaction.reserve_tokens,
			app.compaction.keep_recent_tokens,
		)
		if len(app.system_prompt) > 0 {
			fmt.printf("system_prompt:  %s\n", app.system_prompt)
		} else {
			fmt.printf("system_prompt:  (default)\n%s\n", effective_system_prompt(app, context.temp_allocator))
		}
		return
	}

	kv :: proc(k, v: string, val_col := "") {
		if len(val_col) > 0 {
			fmt.printf("  %s%-16s%s %s%s%s\n", ANSI_MUTED, k, ANSI_RESET, val_col, v, ANSI_RESET)
		} else {
			fmt.printf("  %s%-16s%s %s\n", ANSI_MUTED, k, ANSI_RESET, v)
		}
	}

	fmt.printf("%s%sSettings%s\n", ANSI_BOLD, ANSI_CYAN, ANSI_RESET)
	ui_divider(64, true)
	kv("settings file", path, ANSI_FG_GRAY)
	if proj_path, pok := project_settings_file_path(app.cwd, context.temp_allocator); pok && os.exists(proj_path) {
		kv("project config", fmt.tprintf("%s (active override)", proj_path), ANSI_YELLOW)
	}
	kv("provider", prov, ANSI_SKY)
	kv("model", app.model, fmt.tprintf("%s%s", ANSI_BOLD, ANSI_CYAN))
	kv("api", api_mode_name(app.api))
	kv("thinking_level", think, ANSI_PURPLE if think != "off" else ANSI_MUTED)
	kv("theme", theme, ANSI_SKY)
	if app.max_turns <= 0 {
		kv("max_turns", "unbounded (0)", ANSI_MUTED)
	} else {
		kv("max_turns", fmt.tprintf("%d", app.max_turns))
	}
	kv("timeout_secs", fmt.tprintf("%d (first-event)", app.timeout_secs))
	if app.idle_timeout_secs <= 0 {
		kv("idle_timeout", "disabled (0)", ANSI_MUTED)
	} else {
		kv("idle_timeout", fmt.tprintf("%ds", app.idle_timeout_secs))
	}
	tools_on := len(app.tools) > 0
	kv("tools_enabled", "true" if tools_on else "false", ANSI_GREEN if tools_on else ANSI_MUTED)
	sudo_col := ANSI_MUTED if app.sudo_mode == .Off else ANSI_YELLOW
	kv("sudo_mode", sudo_mode_name(app.sudo_mode), sudo_col)
	notify_col := ANSI_MUTED if app.notify_mode == .Off else ANSI_GREEN
	kv(
		"notify",
		fmt.tprintf("%s (host: %s)", notify_mode_name(app.notify_mode), term_env_describe(app.ui.term_env, context.temp_allocator)),
		notify_col,
	)
	compact_col := ANSI_GREEN if app.compaction.enabled else ANSI_MUTED
	kv(
		"auto_compact",
		fmt.tprintf("%v (reserve=%d, keep_recent=%d)", app.compaction.enabled, app.compaction.reserve_tokens, app.compaction.keep_recent_tokens),
		compact_col,
	)
	if len(app.system_prompt) > 0 {
		kv("system_prompt", app.system_prompt)
	} else {
		kv("system_prompt", "(default)", ANSI_MUTED)
		fmt.printf("%s%s%s\n", ANSI_MUTED, effective_system_prompt(app, context.temp_allocator), ANSI_RESET)
	}
}

cmd_sessions :: proc(app: ^App, args: []string) -> int {
	query := strings.join(args, " ", context.temp_allocator) if len(args) > 0 else ""
	items := session_list(context.temp_allocator)
	print_sessions_table(items, filter_query = query, current_cwd = app.cwd, is_tty = app.ui.is_tty, active_id = app.session_id)
	return 0
}

cmd_settings :: proc(app: ^App, args: []string) -> int {
	flags, ok := parse_agent_flags(app, args)
	if !ok {
		return 1
	}
	if flags.save {
		path, err := settings_save(app)
		if len(err) > 0 {
			ui_error(app, err)
			return 1
		}
		ui_info(app, "settings saved to %s", path)
	}
	print_settings(app)
	return 0
}

Agent_Flags :: struct {
	prompt:         string,
	save:           bool,
	resume:         bool,
	resume_target:  string,
	provider_set:   bool,
	model_set:      bool,
	think_set:      bool,
	api_set:        bool,
	system_set:     bool,
}

parse_agent_flags :: proc(app: ^App, args: []string) -> (flags: Agent_Flags, ok: bool) {
	parts := make([dynamic]string, 0, len(args), context.temp_allocator)
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case (a == "--provider" || a == "-p") && i + 1 < len(args):
			v := args[i + 1]; i += 1
			p, pok := parse_provider(v)
			if !pok {
				ui_error(app, fmt.tprintf("invalid --provider %q (copilot|gemini|sierra|ollama)", v))
				return {}, false
			}
			app.preferred_provider = strings.clone(provider_name(p), context.allocator)
			flags.provider_set = true
		case (a == "--model" || a == "-m") && i + 1 < len(args):
			app.model = args[i + 1]; i += 1; flags.model_set = true
		case (a == "--think" || a == "-t") && i + 1 < len(args):
			v := args[i + 1]; i += 1; flags.think_set = true
			app.thinking_level = "" if v == "off" || v == "none" else v
		case a == "--theme" && i + 1 < len(args):
			v := args[i + 1]; i += 1
			if applied_name, tok := theme_apply(v); tok {
				app.theme = strings.clone(applied_name, context.allocator)
			} else {
				ui_error(app, fmt.tprintf("unknown theme %q (run 'mimir theme' to list themes)", v))
				return {}, false
			}
		case (a == "--system" || a == "-s") && i + 1 < len(args):
			app.system_prompt = args[i + 1]; i += 1; flags.system_set = true
		case a == "--api" && i + 1 < len(args):
			v := args[i + 1]; i += 1; flags.api_set = true
			switch v {
			case "auto":
				app.api = .Auto
			case "chat":
				app.api = .Chat
			case "responses":
				app.api = .Responses
			case "messages":
				app.api = .Messages
			case:
				ui_error(app, fmt.tprintf("invalid --api %q (auto|chat|responses|messages)", v))
				return {}, false
			}
		case a == "--resume" || a == "--restore" || a == "-r":
			flags.resume = true
			if i + 1 < len(args) && !strings.has_prefix(args[i + 1], "-") {
				flags.resume_target = args[i + 1]
				i += 1
			} else {
				flags.resume_target = "last"
			}
		case a == "--tools":
			app.tools = default_tools()
		case a == "--no-tools":
			app.tools = nil
		case a == "--sudo" && i + 1 < len(args):
			v := args[i + 1]; i += 1
			if sm, sok := parse_sudo_mode(v); sok {
				app.sudo_mode = sm
			} else {
				ui_error(app, fmt.tprintf("invalid --sudo %q (ask|auto|off|nopasswd)", v))
				return {}, false
			}
		case a == "--auto-compact":
			app.compaction.enabled = true
		case a == "--no-auto-compact":
			app.compaction.enabled = false
		case a == "--save-settings" || a == "--save":
			flags.save = true
		case a == "--max-turns" && i + 1 < len(args):
			i += 1
			v := args[i]
			if v == "0" || v == "unbounded" || v == "unlimited" || v == "none" {
				app.max_turns = 0
			} else {
				n := 0
				has_digit := false
				for r in v {
					if r >= '0' && r <= '9' {
						n = n * 10 + int(r - '0')
						has_digit = true
					}
				}
				if has_digit {app.max_turns = n}
			}
		case a == "--timeout" && i + 1 < len(args):
			i += 1
			v := args[i]
			n: i64 = 0
			has_digit := false
			valid := len(v) > 0
			for r in v {
				if r >= '0' && r <= '9' {
					n = n * 10 + i64(r - '0')
					has_digit = true
				} else {
					valid = false
					break
				}
			}
			if !valid || !has_digit || n <= 0 {
				ui_error(app, fmt.tprintf("invalid --timeout %q (expected positive integer seconds)", v))
				return {}, false
			}
			app.timeout_secs = c.long(n)
		case a == "--idle-timeout" && i + 1 < len(args):
			i += 1
			v := args[i]
			if v == "0" || v == "off" || v == "none" || v == "disabled" {
				app.idle_timeout_secs = 0
			} else {
				n: i64 = 0
				has_digit := false
				valid := len(v) > 0
				for r in v {
					if r >= '0' && r <= '9' {
						n = n * 10 + i64(r - '0')
						has_digit = true
					} else {
						valid = false
						break
					}
				}
				if !valid || !has_digit {
					ui_error(app, fmt.tprintf("invalid --idle-timeout %q (expected integer seconds or 0/off)", v))
					return {}, false
				}
				app.idle_timeout_secs = c.long(n)
			}
		case:
			append(&parts, a)
		}
	}
	flags.prompt = strings.join(parts[:], " ", context.temp_allocator)
	return flags, true
}

@(private = "file")
handle_slash_command :: proc(app: ^App, line: string) -> (should_quit: bool) {
	fields := strings.fields(line, context.temp_allocator)
	if len(fields) == 0 {
		return false
	}
	switch parse_slash_command(fields[0]) {
	case .Help:
		ui_help_print(app)
	case .Model:
		if len(fields) > 1 {
			if fields[1] != app.model {
				app.stats.total_cost_usd = 0
			}
			app.model = strings.clone(fields[1], context.allocator)
			ui_info(app, "model set to %s", app.model)
		} else {
			ui_info(app, "current model: %s", app.model)
		}
	case .Think:
		if len(fields) > 1 {
			v := fields[1]
			app.thinking_level =
				"" if v == "off" || v == "none" else strings.clone(v, context.allocator)
			ui_info(
				app,
				"thinking set to %s",
				app.thinking_level if len(app.thinking_level) > 0 else "off",
			)
		} else {
			ui_info(
				app,
				"thinking: %s",
				app.thinking_level if len(app.thinking_level) > 0 else "off",
			)
		}
	case .Theme:
		if len(fields) > 1 {
			target := fields[1]
			if applied_name, tok := theme_apply(target); tok {
				app.theme = strings.clone(applied_name, context.allocator)
				ui_info(app, "theme set to %s (use /save-settings to persist)", app.theme)
			} else {
				ui_error(app, fmt.tprintf("unknown theme %q (use /theme to list available themes)", target))
			}
		} else {
			theme_list_print(app.theme, app.ui.is_tty)
		}
	case .Models:
		if !auth_has_credentials(app.auth) && !app_ensure_auth(app) {
			return false
		}
		models, _, err := copilot_fetch_models(app, context.allocator)
		if len(err) > 0 {
			ui_error(app, err)
		} else {
			app.models = models
			print_models_table(models, false, auth_provider(app.auth), active_model = app.model, is_tty = app.ui.is_tty)
		}
	case .Sudo:
		if len(fields) > 1 {
			if sm, sok := parse_sudo_mode(fields[1]); sok {
				app.sudo_mode = sm
				ui_info(app, "sudo mode set to %s (use /save-settings to persist)", sudo_mode_name(app.sudo_mode))
			} else {
				ui_error(app, fmt.tprintf("invalid sudo mode %q (ask|auto|off|nopasswd)", fields[1]))
			}
		} else {
			ui_info(app, "sudo mode: %s (options: ask, auto, off, nopasswd)", sudo_mode_name(app.sudo_mode))
		}
	case .Notify:
		if len(fields) > 1 {
			arg := strings.to_lower(fields[1], context.temp_allocator)
			if arg == "test" {
				res := notify_send_test(app, context.temp_allocator)
				ui_info(app, "test notification sent via %s", res)
			} else if nm, nok := parse_notify_mode(arg); nok {
				app.notify_mode = nm
				ui_info(
					app,
					"notify mode set to %s (host: %s; use /save-settings to persist)",
					notify_mode_name(app.notify_mode),
					term_env_describe(app.ui.term_env, context.temp_allocator),
				)
			} else {
				ui_error(app, fmt.tprintf("invalid notify option %q (auto|on|off|test)", fields[1]))
			}
		} else {
			ui_info(
				app,
				"notify: %s (detected host: %s; options: auto, on, off, test)",
				notify_mode_name(app.notify_mode),
				term_env_describe(app.ui.term_env, context.temp_allocator),
			)
		}
	case .Settings:
		print_settings(app)
	case .Save_Settings:
		path, err := settings_save(app)
		if len(err) > 0 {
			ui_error(app, err)
		} else {
			ui_info(app, "settings saved to %s", path)
		}
	case .System_Prompt:
		fmt.println(effective_system_prompt(app, context.temp_allocator))
	case .Login:
		_ = perform_login(app, fields[1:], interactive = true)
	case .Provider:
		if len(fields) == 1 {
			if auth_has_credentials(app.auth) {
				ui_info(app, "active provider: %s (endpoint: %s)", provider_name(auth_provider(app.auth)), app.base_url)
			} else {
				ui_info(app, "active provider: %s (not authenticated)", app.preferred_provider if len(app.preferred_provider) > 0 else "none")
			}
		} else {
			p, pok := parse_provider(fields[1])
			if !pok {
				ui_error(app, fmt.tprintf("unknown provider %q (use copilot, gemini, sierra, or ollama)", fields[1]))
				return false
			}
			target_name := provider_name(p)
			auth, err := copilot_resolve_auth(target_name, context.allocator)
			if len(err) > 0 {
				ui_error(app, err)
				return false
			}
			app.auth = auth
			app.preferred_provider = strings.clone(target_name, context.allocator)
			app.base_url = copilot_base_url(auth, context.allocator)
			app.models = nil
			app.stats.total_cost_usd = 0
			// Persist active provider choice in auth.json if we have saved auth on disk.
			if saved, ok := copilot_load_saved_auth(context.temp_allocator); ok {
				saved.provider = target_name
				_ = copilot_save_auth(saved)
			}
			app_preload_models(app)
			ui_info(app, "switched provider to %s (endpoint: %s, model: %s)", target_name, app.base_url, app.model)
		}
	case .Sessions:
		query := ""
		if sp := strings.index_byte(line, ' '); sp >= 0 {
			query = strings.trim_space(line[sp + 1:])
		}
		items := session_list(context.temp_allocator)
		print_sessions_table(items, filter_query = query, current_cwd = app.cwd, is_tty = app.ui.is_tty, active_id = app.session_id)
	case .Save:
		explicit := fields[1] if len(fields) > 1 else ""
		path, err := session_save(app, explicit)
		if len(err) > 0 {
			ui_error(app, err)
		} else {
			ui_info(app, "session %s saved to %s", app.session_id, path)
		}
	case .Restore:
		target := fields[1] if len(fields) > 1 else "last"
		summary, err := session_load(app, target)
		if len(err) > 0 {
			ui_error(app, err)
		} else {
			ui_info(
				app,
				"restored session %s (%d turns, model=%s, cost=$%.4f)",
				summary.id,
				summary.turn_count,
				summary.model,
				summary.total_cost_usd,
			)
			print_restored_history(app)
		}
	case .Fork:
		turn_num := 0
		explicit_id := ""
		if len(fields) > 1 {
			n := 0
			all_digits := len(fields[1]) > 0
			for i := 0; i < len(fields[1]); i += 1 {
				c := fields[1][i]
				if c < '0' || c > '9' {
					all_digits = false
					break
				}
				n = n * 10 + int(c - '0')
			}
			if all_digits && n > 0 {
				turn_num = n
				if len(fields) > 2 {
					explicit_id = fields[2]
				}
			} else {
				explicit_id = fields[1]
			}
		}
		fpath, new_id, removed, ferr := session_fork(app, turn_num, explicit_id)
		if len(ferr) > 0 {
			ui_error(app, ferr)
		} else if removed > 0 {
			ui_info(app, "forked session -> %s (dropped %d later turn(s), saved to %s)", new_id, removed, fpath)
		} else {
			ui_info(app, "forked session -> %s (saved to %s)", new_id, fpath)
		}
	case .Rewind:
		if len(fields) == 1 {
			u_indices := session_user_turn_indices(app, context.temp_allocator)
			if len(u_indices) == 0 {
				ui_info(app, "no user turns in current session")
			} else {
				ui_info(app, "user turns (use /rewind <#> to rewind to after turn #, or /fork <#> to branch):")
				for tidx, ui_i in u_indices {
					preview := strings.trim_space(app.turns[tidx].text)
					if nl := strings.index_byte(preview, '\n'); nl >= 0 {
						preview = fmt.tprintf("%s…", preview[:nl])
					}
					if len(preview) > 84 {
						preview = fmt.tprintf("%s…", preview[:84])
					}
					fmt.printf("  %d. %s\n", ui_i + 1, preview)
				}
			}
		} else {
			n := 0
			ok := len(fields[1]) > 0
			for i := 0; i < len(fields[1]); i += 1 {
				c := fields[1][i]
				if c < '0' || c > '9' {
					ok = false
					break
				}
				n = n * 10 + int(c - '0')
			}
			if !ok || n <= 0 {
				ui_error(app, "usage: /rewind [turn#]")
			} else {
				removed, rerr := session_rewind_to_user_turn(app, n)
				if len(rerr) > 0 {
					ui_error(app, rerr)
				} else {
					_, _ = session_save(app)
					ui_info(app, "rewound session to user turn #%d (removed %d turn(s), %d remaining)", n, removed, len(app.turns))
				}
			}
		}
	case .Export:
		raw_path := ""
		if sp := strings.index_byte(line, ' '); sp >= 0 {
			raw_path = strings.trim_space(line[sp + 1:])
		}
		out_path, eerr := session_export_file(app, raw_path)
		if len(eerr) > 0 {
			ui_error(app, eerr)
		} else {
			ui_info(app, "exported session to %s", out_path)
		}
	case .Subagent:
		if !auth_has_credentials(app.auth) && !app_ensure_auth(app) {
			return false
		}
		raw_args := ""
		if sp := strings.index_byte(line, ' '); sp >= 0 {
			raw_args = strings.trim_space(line[sp + 1:])
		}
		spec, perr := parse_subagent_slash_args(raw_args, context.temp_allocator)
		if len(perr) > 0 {
			ui_error(app, perr)
			return false
		}
		app.cancel = false
		app.is_running_tool = true
		out, is_err := run_subagent_task(app, spec, context.temp_allocator)
		app.is_running_tool = false
		if is_err {
			ui_error(app, out)
		} else {
			ui_print_markdown_block(app, out)
		}
	case .Parallel:
		if !auth_has_credentials(app.auth) && !app_ensure_auth(app) {
			return false
		}
		raw_args := ""
		if sp := strings.index_byte(line, ' '); sp >= 0 {
			raw_args = strings.trim_space(line[sp + 1:])
		}
		batch, perr := parse_parallel_slash_args(raw_args, context.temp_allocator)
		if len(perr) > 0 {
			ui_error(app, perr)
			return false
		}
		app.cancel = false
		app.is_running_tool = true
		out, is_err := run_subagent_batch(app, batch, context.temp_allocator)
		app.is_running_tool = false
		if is_err {
			ui_error(app, out)
		} else {
			ui_print_markdown_block(app, out)
		}
	case .Compact:
		instructions := ""
		if sp := strings.index_byte(line, ' '); sp >= 0 {
			instructions = strings.trim_space(line[sp + 1:])
		}
		if instructions == "on" || instructions == "enable" {
			app.compaction.enabled = true
			ui_info(app, "auto-compaction enabled (reserve=%d, keep_recent=%d)", app.compaction.reserve_tokens, app.compaction.keep_recent_tokens)
		} else if instructions == "off" || instructions == "disable" {
			app.compaction.enabled = false
			ui_info(app, "auto-compaction disabled")
		} else {
			ui_info(app, "compacting conversation...")
			res, cerr := compaction_run(app, custom_instructions = instructions, manual = true)
			if len(cerr) > 0 {
				ui_error(app, cerr)
			} else {
				split_note := " (split turn)" if res.is_split_turn else ""
				ui_info(
					app,
					"compacted %d turn(s), kept %d%s (%s → %s tokens)",
					res.summarized_turns,
					res.kept_turns,
					split_note,
					format_tokens_short(res.tokens_before, context.temp_allocator),
					format_tokens_short(res.tokens_after, context.temp_allocator),
				)
			}
		}
	case .Queue:
		if len(fields) > 1 && fields[1] == "clear" {
			n := app_clear_queued_messages(app)
			ui_info(app, "cleared %d queued message(s)", n)
		} else if len(fields) > 1 && fields[1] == "pop" {
			if msg, ok := app_pop_last_queued_message(app, context.temp_allocator); ok {
				ui_info(app, "removed queued message: %s", msg)
			} else {
				ui_info(app, "message queue is empty")
			}
		} else {
			sync.mutex_lock(&app.queue_mu)
			count := len(app.queued_messages)
			snapshot := make([]string, count, context.temp_allocator)
			for m, i in app.queued_messages {
				snapshot[i] = strings.clone(m, context.temp_allocator)
			}
			sync.mutex_unlock(&app.queue_mu)
			if count == 0 {
				ui_info(app, "message queue is empty (type while mimir is working and press Enter to queue a message)")
			} else {
				ui_info(app, "queued messages (%d):", count)
				for m, i in snapshot {
					fmt.printf("  %d. %s\n", i + 1, m)
				}
			}
		}
	case .Clear:
		app_clear_session(app)
		ui_info(app, "session cleared")
	case .Quit:
		return true
	case .None:
		ui_error(app, fmt.tprintf("unknown command: %s (try /help)", fields[0]))
	}
	return false
}

cmd_chat :: proc(app: ^App, args: []string) -> int {
	flags, ok := parse_agent_flags(app, args)
	if !ok {
		return 1
	}
	// Preserve CLI overrides when resuming a session.
	cli_model := app.model
	cli_think := app.thinking_level
	cli_api := app.api
	cli_sys := app.system_prompt

	if flags.resume {
		summary, err := session_load(app, flags.resume_target)
		if len(err) > 0 {
			ui_error(app, err)
			return 1
		}
		if flags.model_set { app.model = cli_model }
		if flags.think_set { app.thinking_level = cli_think }
		if flags.api_set { app.api = cli_api }
		if flags.system_set { app.system_prompt = cli_sys }
		ui_info(
			app,
			"restored session %s (%d turns, model=%s, cost=$%.4f)",
			summary.id,
			summary.turn_count,
			app.model,
			summary.total_cost_usd,
		)
	}

	if flags.save {
		if path, err := settings_save(app); len(err) > 0 {
			ui_error(app, err)
			return 1
		} else {
			ui_info(app, "settings saved to %s", path)
		}
	}
	if !app_ensure_auth(app) {
		if len(flags.prompt) > 0 {
			return 1
		}
		ui_info(app, "not authenticated — run /login to sign in")
	} else {
		app_preload_models(app)
	}

	ui_banner(app)
	notify_herdr_status(app, .Idle)
	defer notify_herdr_status(app, .Idle)
	if flags.resume {
		print_restored_history(app)
	}
	if len(flags.prompt) > 0 {
		_ = agent_run_prompt(app, flags.prompt, autosave = true)
	}

	use_raw_editor := app.ui.is_tty && os.is_tty(os.stdin)
	ed: Line_Editor
	if use_raw_editor {
		line_editor_init(&ed)
	}
	defer if use_raw_editor {
		line_editor_destroy(&ed)
	}

	scanner: bufio.Scanner
	if !use_raw_editor {
		bufio.scanner_init(&scanner, os.to_stream(os.stdin))
	}
	defer if !use_raw_editor {
		bufio.scanner_destroy(&scanner)
	}

	for {
		line: string
		if queued, has_q := app_pop_queued_message(app, context.temp_allocator); has_q {
			ui_status_bar(app)
			if app.ui.is_tty {
				fmt.printf("%s%s[queued]>%s %s\n", ANSI_CYAN, ANSI_BOLD, ANSI_RESET, queued)
			} else {
				fmt.printf("[queued] %s\n", queued)
			}
			line = queued
			if use_raw_editor {
				line_editor_push_history(&ed, line)
			}
		} else {
			ui_status_bar(app)
			if use_raw_editor {
				raw_line, rok := line_editor_read_line(app, &ed, context.temp_allocator)
				if !rok {
					break
				}
				line = strings.trim_space(raw_line)
			} else {
				ui_prompt(app)
				if !bufio.scanner_scan(&scanner) {
					if app.ui.is_tty {fmt.println()}
					break
				}
				line = strings.trim_space(bufio.scanner_text(&scanner))
			}
		}

		if len(line) == 0 {
			free_all(context.temp_allocator)
			continue
		}

		if strings.has_prefix(line, "/") {
			quit := handle_slash_command(app, line)
			free_all(context.temp_allocator)
			if quit {
				return 0
			}
			continue
		}

		if !auth_has_credentials(app.auth) && !app_ensure_auth(app) {
			free_all(context.temp_allocator)
			continue
		}

		_ = agent_run_prompt(app, line, autosave = true)
		free_all(context.temp_allocator)
	}
	return 0
}

cmd_theme :: proc(app: ^App, args: []string) -> int {
	save := false
	theme_name := ""
	for a in args {
		if a == "--save" || a == "--save-settings" {
			save = true
		} else if !strings.has_prefix(a, "-") && len(theme_name) == 0 {
			theme_name = a
		}
	}
	if len(theme_name) == 0 {
		theme_list_print(app.theme, app.ui.is_tty)
		return 0
	}
	applied_name, ok := theme_apply(theme_name)
	if !ok {
		ui_error(app, fmt.tprintf("unknown theme %q (run 'mimir theme' to list themes)", theme_name))
		return 1
	}
	app.theme = strings.clone(applied_name, context.allocator)
	ui_info(app, "theme set to %s", app.theme)
	if save {
		if path, err := settings_save(app); len(err) > 0 {
			ui_error(app, err)
			return 1
		} else {
			ui_info(app, "settings saved to %s", path)
		}
	}
	return 0
}

cmd_run :: proc(app: ^App, args: []string) -> int {
	flags, ok := parse_agent_flags(app, args)
	if !ok {
		return 1
	}
	if flags.resume {
		if _, err := session_load(app, flags.resume_target); len(err) > 0 {
			ui_error(app, err)
			return 1
		}
	}
	if flags.save {
		if path, err := settings_save(app); len(err) > 0 {
			ui_error(app, err)
			return 1
		} else {
			ui_info(app, "settings saved to %s", path)
		}
	}
	if len(flags.prompt) == 0 {
		ui_error(app, "missing prompt (usage: mimir run [flags] <prompt...>)")
		return 1
	}
	if !app_ensure_auth(app) {
		return 1
	}
	app_preload_models(app)
	ok_run := agent_run_prompt(app, flags.prompt, autosave = true)
	if app.ui.is_tty && app.stats.last_response_duration > 0 {
		ui_info(app, "completed in %s", format_duration_short(app.stats.last_response_duration, context.temp_allocator))
	}
	return 0 if ok_run else 1
}

run :: proc() -> int {
	if !http_global_init() {
		fmt.eprintln("error: failed to initialize libcurl")
		return 1
	}
	defer http_global_cleanup()

	app: App
	app_init(&app)
	defer app_destroy(&app)

	rest := os.args[1:]
	if len(rest) > 0 {
		if cmd, ok := parse_command(rest[0]); ok {
			app.cmd = cmd
			rest = rest[1:]
		} else if !strings.has_prefix(rest[0], "-") {
			fmt.eprintf("unknown command: %s\n\n", rest[0])
			usage()
			return 1
		}
	}

	switch app.cmd {
	case .Chat:
		return cmd_chat(&app, rest)
	case .Run:
		return cmd_run(&app, rest)
	case .Models:
		return cmd_models(&app, rest)
	case .Sessions:
		return cmd_sessions(&app, rest)
	case .Settings:
		return cmd_settings(&app, rest)
	case .Theme:
		return cmd_theme(&app, rest)
	case .System_Prompt:
		return cmd_system_prompt(&app, rest)
	case .Login:
		return cmd_login(&app, rest)
	case .Help:
		usage()
		return 0
	}
	return 0
}

main :: proc() {
	os.exit(run())
}
