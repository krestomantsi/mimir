package mimir

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import curl "vendor:curl"

SUBAGENT_MAX_DEPTH :: 1
SUBAGENT_DEFAULT_MAX_TURNS :: 15
SUBAGENT_HARD_MAX_TURNS :: 40
SUBAGENT_MAX_PARALLEL :: 4

Subagent_Mode :: enum {
	Explore, // Read-only tools (read, list_dir, find_files, grep); safe to run in parallel
	Worker,  // Full coding tools (read, write, edit, list_dir, find_files, grep, bash); runs sequentially unless worktree=true
}

Subagent_Task_Spec :: struct {
	prompt:    string `json:"prompt"`,
	mode:      string `json:"mode"`,      // "explore" (default) or "worker"
	label:     string `json:"label"`,     // Optional short label shown in progress UI
	model:     string `json:"model"`,     // Optional model override
	max_turns: int    `json:"max_turns"`, // Optional turn limit (default 15, max 40)
	worktree:  bool   `json:"worktree"`,  // Optional git worktree isolation for worker subagents
}

Subagent_Batch_Args :: struct {
	tasks:        []Subagent_Task_Spec `json:"tasks"`,
	max_parallel: int                  `json:"max_parallel"`, // Optional concurrency cap (1..4, default 4)
}

parse_subagent_mode :: proc(s: string) -> (mode: Subagent_Mode, ok: bool) {
	trimmed := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	switch trimmed {
	case "", "explore", "readonly", "read-only", "research":
		return .Explore, true
	case "worker", "edit", "write", "full":
		return .Worker, true
	}
	return .Explore, false
}

subagent_mode_name :: proc(mode: Subagent_Mode) -> string {
	return "worker" if mode == .Worker else "explore"
}

// Inspects a tool call's arguments to determine if a subagent call is safe to run in parallel.
// Explore subagents and worktree-isolated worker subagents are parallel-safe.
subagent_call_is_parallel_safe :: proc(call: Tool_Call) -> bool {
	if call.name == "subagent" {
		spec: Subagent_Task_Spec
		if json.unmarshal_string(call.arguments, &spec, allocator = context.temp_allocator) != nil {
			return false
		}
		mode, ok := parse_subagent_mode(spec.mode)
		if !ok {
			return false
		}
		return mode == .Explore || (mode == .Worker && spec.worktree)
	}
	return false
}

// --- Optional git worktree isolation for worker sub-agents ---

@(private = "file")
g_worktree_mu: sync.Mutex

@(private = "file")
g_worktree_seq: i64

@(private = "file")
run_git_capture :: proc(cwd: string, args: []string, allocator := context.temp_allocator) -> (stdout_str: string, stderr_str: string, exit_code: int, ok: bool) {
	cmd := make([]string, len(args) + 1, context.temp_allocator)
	cmd[0] = "git"
	for a, i in args {
		cmd[i + 1] = a
	}
	state, out, err_b, perr := os.process_exec({
		command     = cmd,
		working_dir = cwd,
	}, allocator)
	if perr != nil {
		return "", fmt.aprintf("%v", perr, allocator = allocator), -1, false
	}
	return string(out), string(err_b), state.exit_code, state.exit_code == 0
}

subagent_create_worktree :: proc(repo_cwd: string, allocator := context.allocator) -> (wt_path: string, err_msg: string) {
	sync.mutex_lock(&g_worktree_mu)
	defer sync.mutex_unlock(&g_worktree_mu)

	// Verify we are inside a git repository and get top-level dir.
	top_out, top_err, _, top_ok := run_git_capture(repo_cwd, {"rev-parse", "--show-toplevel"}, context.temp_allocator)
	if !top_ok {
		return "", fmt.aprintf("worktree requested, but %s is not a git repository (%s)", repo_cwd, strings.trim_space(top_err), allocator = allocator)
	}
	top_dir := strings.trim_space(top_out)
	if len(top_dir) == 0 {
		return "", strings.clone("failed to determine git repository root for worktree", allocator)
	}

	g_worktree_seq += 1
	seq := g_worktree_seq
	ts := time.now()._nsec / i64(time.Millisecond)
	name := fmt.tprintf("mimir-wt-%d-%d-%d", os.get_pid(), ts, seq)
	tmp_base, tmp_err := os.temp_dir(context.temp_allocator)
	if tmp_err != nil || len(tmp_base) == 0 {
		tmp_base = "/tmp"
	}
	wt_dir, jerr := filepath.join({tmp_base, name}, context.temp_allocator)
	if jerr != nil {
		return "", fmt.aprintf("failed to construct worktree path: %v", jerr, allocator = allocator)
	}

	_, add_err, _, add_ok := run_git_capture(top_dir, {"worktree", "add", "--detach", wt_dir, "HEAD"}, context.temp_allocator)
	if !add_ok {
		return "", fmt.aprintf("git worktree add failed: %s", strings.trim_space(add_err), allocator = allocator)
	}
	return strings.clone(wt_dir, allocator), ""
}

subagent_worktree_status :: proc(wt_path: string, allocator := context.temp_allocator) -> (has_changes: bool, summary: string) {
	st_out, _, _, ok := run_git_capture(wt_path, {"status", "--short"}, context.temp_allocator)
	if !ok {
		return false, ""
	}
	trimmed := strings.trim_space(st_out)
	if len(trimmed) == 0 {
		return false, ""
	}
	diff_stat, _, _, _ := run_git_capture(wt_path, {"diff", "--stat"}, context.temp_allocator)
	b := strings.builder_make(allocator)
	strings.write_string(&b, trimmed)
	if len(strings.trim_space(diff_stat)) > 0 {
		strings.write_string(&b, "\n")
		strings.write_string(&b, strings.trim_space(diff_stat))
	}
	return true, strings.to_string(b)
}

subagent_remove_worktree :: proc(repo_cwd: string, wt_path: string) {
	sync.mutex_lock(&g_worktree_mu)
	defer sync.mutex_unlock(&g_worktree_mu)
	_, _, _, _ = run_git_capture(repo_cwd, {"worktree", "remove", "--force", wt_path}, context.temp_allocator)
	if os.exists(wt_path) {
		_ = os.remove_all(wt_path)
	}
}

@(private = "file")
build_subagent_system_prompt :: proc(child: ^App, mode: Subagent_Mode, worktree_active := false, allocator := context.temp_allocator) -> string {
	base := build_default_system_prompt(child, context.temp_allocator)
	b := strings.builder_make(allocator)
	strings.write_string(&b, base)
	strings.write_string(&b, "\n\n<subagent>\n")
	if mode == .Explore {
		strings.write_string(
			&b,
			"You are a focused read-only sub-agent spawned by a parent coding agent.\n" +
			"- Inspect only what is needed to answer the assigned task thoroughly and accurately.\n" +
			"- Cite exact file paths, symbol names, and line numbers.\n" +
			"- Budget your tool calls cleanly and return a concise, self-contained final report for the parent agent.",
		)
	} else {
		strings.write_string(
			&b,
			"You are a focused worker sub-agent spawned by a parent coding agent.\n" +
			"- Complete the assigned task cleanly, verify your edits, and avoid unrelated changes.\n" +
			"- Return a concise summary of changes made, files touched, and any verification results.",
		)
		if worktree_active {
			fmt.sbprintf(
				&b,
				"\n- You are running inside an isolated git worktree at %s; relative file tools and bash commands operate in this worktree.",
				child.cwd,
			)
		}
	}
	strings.write_string(&b, "\n</subagent>")
	return strings.to_string(b)
}

@(private = "file")
subagent_label_for :: proc(spec: Subagent_Task_Spec, idx := -1, allocator := context.temp_allocator) -> string {
	if len(strings.trim_space(spec.label)) > 0 {
		return strings.clone(strings.trim_space(spec.label), allocator)
	}
	preview := strings.trim_space(spec.prompt)
	if nl := strings.index_byte(preview, '\n'); nl >= 0 {
		preview = preview[:nl]
	}
	if len(preview) > 36 {
		preview = fmt.tprintf("%s…", preview[:36])
	}
	if idx >= 0 {
		return fmt.aprintf("#%d %s", idx + 1, preview, allocator = allocator)
	}
	return strings.clone(preview, allocator)
}

// Runs a single isolated sub-agent loop to completion and returns its final text response.
run_subagent_task :: proc(
	parent: ^App,
	spec: Subagent_Task_Spec,
	allocator := context.allocator,
	batch_idx := -1,
) -> (output: string, is_error: bool) {
	if parent == nil {
		return strings.clone("subagent requires an active parent session", allocator), true
	}
	if parent.subagent_depth >= SUBAGENT_MAX_DEPTH {
		return strings.clone("subagent recursion limit reached (nested sub-agents are disabled)", allocator), true
	}
	prompt := strings.trim_space(spec.prompt)
	if len(prompt) == 0 {
		return strings.clone("subagent requires a non-empty prompt", allocator), true
	}
	mode, mode_ok := parse_subagent_mode(spec.mode)
	if !mode_ok {
		return fmt.aprintf("invalid subagent mode %q (expected \"explore\" or \"worker\")", spec.mode, allocator = allocator), true
	}

	max_turns := spec.max_turns
	if max_turns <= 0 {
		max_turns = SUBAGENT_DEFAULT_MAX_TURNS
	} else if max_turns > SUBAGENT_HARD_MAX_TURNS {
		max_turns = SUBAGENT_HARD_MAX_TURNS
	}

	label := subagent_label_for(spec, batch_idx, context.allocator)
	defer delete(label, context.allocator)

	// Snapshot parent auth/base_url under auth_mu so parallel threads never race on refresh.
	sync.mutex_lock(&parent.auth_mu)
	auth_snap := parent.auth
	base_url_snap := strings.clone(parent.base_url, context.allocator)
	sync.mutex_unlock(&parent.auth_mu)
	defer delete(base_url_snap, context.allocator)

	if !auth_has_credentials(auth_snap) {
		return strings.clone("subagent cannot run: provider is not authenticated", allocator), true
	}

	wt_path := ""
	use_worktree := mode == .Worker && spec.worktree
	if use_worktree {
		wt_dir, werr := subagent_create_worktree(parent.cwd, context.allocator)
		if len(werr) > 0 {
			defer delete(werr, context.allocator)
			ui_subagent_event(parent, label, fmt.tprintf("worktree failed: %s", werr), is_error = true)
			return strings.clone(werr, allocator), true
		}
		wt_path = wt_dir
	}
	defer if len(wt_path) > 0 {
		delete(wt_path, context.allocator)
	}

	child: App
	mem.dynamic_arena_init(&child.session_arena)
	defer mem.dynamic_arena_destroy(&child.session_arena)

	child.parent_app = parent
	child.subagent_depth = parent.subagent_depth + 1
	child.subagent_label = label
	child.preferred_provider = parent.preferred_provider
	child.auth = auth_snap
	child.base_url = base_url_snap
	spec_model := strings.trim_space(spec.model)
	child.model = strings.clone(spec_model, app_session_allocator(&child)) if len(spec_model) > 0 else parent.model
	child.api = parent.api
	child.thinking_level = parent.thinking_level
	child.cwd = wt_path if use_worktree else parent.cwd
	child.max_turns = max_turns
	child.timeout_secs = parent.timeout_secs
	child.idle_timeout_secs = parent.idle_timeout_secs
	child.models = parent.models
	child.tools = subagent_worker_tools() if mode == .Worker else subagent_explore_tools()
	child.curl = curl.easy_init()
	defer if child.curl != nil {
		curl.easy_cleanup(child.curl)
	}
	child.stream_think = strings.builder_make(context.allocator)
	defer strings.builder_destroy(&child.stream_think)
	child.stream_text = strings.builder_make(context.allocator)
	defer strings.builder_destroy(&child.stream_text)
	child.turns = make([dynamic]Turn, 0, 16, app_session_allocator(&child))
	child.system_prompt = build_subagent_system_prompt(&child, mode, use_worktree, app_session_allocator(&child))

	wt_note := fmt.tprintf(", worktree=%s", wt_path) if use_worktree else ""
	ui_subagent_event(parent, label, fmt.tprintf("started (%s, model=%s, max_turns=%d%s)", subagent_mode_name(mode), child.model, max_turns, wt_note))

	child_alloc := app_session_allocator(&child)
	append(&child.turns, Turn{role = .User, text = strings.clone(prompt, child_alloc)})

	tool_calls_run := 0
	stall_continuations := 0
	last_text := ""
	final_out := ""
	final_err := false
	completed := false

	for step := 0; step < max_turns; step += 1 {
		defer free_all(context.temp_allocator)

		if sync.atomic_load_explicit(&parent.cancel, .Relaxed) || sync.atomic_load_explicit(&child.cancel, .Relaxed) {
			ui_subagent_event(parent, label, "cancelled", is_error = true)
			final_out = strings.clone("(subagent cancelled by user)", allocator)
			final_err = true
			completed = true
			break
		}

		// Final-turn wrap-up guard: on the last allowed turn (when max_turns > 1 and tools have been called),
		// disable further tool calls and instruct the child to synthesize its final answer from gathered info.
		is_wrapup_step := max_turns > 1 && step == max_turns - 1 && tool_calls_run > 0
		if is_wrapup_step {
			child.tools = nil
			append(
				&child.turns,
				Turn{
					role = .User,
					text = strings.clone(
						"You have reached your tool-call budget. Do not call any more tools; immediately synthesize a concise, complete final report based on what you have already inspected.",
						child_alloc,
					),
				},
			)
			ui_subagent_event(parent, label, fmt.tprintf("turn %d: wrapping up final answer", step + 1))
		}

		turn, err, interrupted := copilot_stream_turn(&child, "agent", silent = true)
		if interrupted {
			append(&child.turns, turn)
			if len(strings.trim_space(turn.text)) > 0 {
				last_text = turn.text
			}
			if stall_continuations < MAX_STALL_CONTINUATIONS && !sync.atomic_load_explicit(&parent.cancel, .Relaxed) && !sync.atomic_load_explicit(&child.cancel, .Relaxed) {
				stall_continuations += 1
				wait_ms := retry_backoff_jittered_ms(stall_continuations - 1, 0)
				ui_subagent_event(
					parent,
					label,
					fmt.tprintf("stream interrupted (%s); continuing in %.1fs (%d/%d)", err, f64(wait_ms) / 1000.0, stall_continuations, MAX_STALL_CONTINUATIONS),
				)
				delete(err, context.allocator)
				if !sleep_cancelable(&child, wait_ms) {
					ui_subagent_event(parent, label, "cancelled", is_error = true)
					final_out = strings.clone("(subagent cancelled by user)", allocator)
					final_err = true
					completed = true
					break
				}
				append(
					&child.turns,
					Turn{
						role = .User,
						text = strings.clone(
							"The provider connection dropped mid-response. Continue directly from where you stopped without repeating or summarizing what you already wrote.",
							child_alloc,
						),
					},
				)
				step -= 1
				continue
			}
			ui_subagent_event(parent, label, fmt.tprintf("failed: %s", err), is_error = true)
			final_out = fmt.aprintf("subagent error: %s", err, allocator = allocator)
			delete(err, context.allocator)
			final_err = true
			completed = true
			break
		}
		if len(err) > 0 {
			ui_subagent_event(parent, label, fmt.tprintf("failed: %s", err), is_error = true)
			final_out = fmt.aprintf("subagent error: %s", err, allocator = allocator)
			delete(err, context.allocator)
			final_err = true
			completed = true
			break
		}
		stall_continuations = 0
		append(&child.turns, turn)
		if len(strings.trim_space(turn.text)) > 0 {
			last_text = turn.text
		}

		if len(turn.tool_calls) == 0 || is_wrapup_step {
			ui_subagent_event(
				parent,
				label,
				fmt.tprintf("done (%d turn%s, %d tool call%s)", step + 1, "" if step == 0 else "s", tool_calls_run, "" if tool_calls_run == 1 else "s"),
			)
			final_text := strings.trim_space(turn.text)
			if len(final_text) == 0 {
				final_text = strings.trim_space(last_text)
			}
			if len(final_text) == 0 {
				final_text = "(subagent returned empty response)"
			}
			final_out = strings.clone(final_text, allocator)
			final_err = false
			completed = true
			break
		}

		// Execute child's tool calls quietly (parallelizing read-only tools inside the child as well).
		call_names := strings.builder_make(context.temp_allocator)
		for tc, ti in turn.tool_calls {
			if ti > 0 {
				strings.write_string(&call_names, ", ")
			}
			strings.write_string(&call_names, tc.name)
		}
		ui_subagent_event(parent, label, fmt.tprintf("turn %d: %s", step + 1, strings.to_string(call_names)))
		tool_calls_run += len(turn.tool_calls)

		cancelled := execute_turn_tool_calls(&child, turn.tool_calls, child_alloc, quiet = true)
		if cancelled || sync.atomic_load_explicit(&parent.cancel, .Relaxed) {
			ui_subagent_event(parent, label, "cancelled", is_error = true)
			final_out = strings.clone("(subagent cancelled by user)", allocator)
			final_err = true
			completed = true
			break
		}
	}

	if !completed {
		ui_subagent_event(parent, label, fmt.tprintf("reached max_turns (%d)", max_turns), is_error = true)
		if len(strings.trim_space(last_text)) > 0 {
			final_out = fmt.aprintf("%s\n\n[subagent stopped after reaching max_turns=%d]", strings.trim_space(last_text), max_turns, allocator = allocator)
			final_err = false
		} else {
			final_out = fmt.aprintf("subagent reached max_turns (%d) without a final answer", max_turns, allocator = allocator)
			final_err = true
		}
	}

	// Handle worktree teardown/reporting: keep worktree on disk if changes were made, clean up if untouched.
	if use_worktree && len(wt_path) > 0 {
		has_changes, wt_summary := subagent_worktree_status(wt_path, context.temp_allocator)
		if has_changes {
			combined := fmt.aprintf("%s\n\n[worktree kept at %s]\n%s", final_out, wt_path, wt_summary, allocator = allocator)
			delete(final_out, allocator)
			final_out = combined
		} else {
			subagent_remove_worktree(parent.cwd, wt_path)
		}
	}

	return final_out, final_err
}

tool_subagent :: proc(args_json: string, allocator: runtime.Allocator) -> (output: string, is_error: bool) {
	spec: Subagent_Task_Spec
	if err := json.unmarshal_string(args_json, &spec, allocator = context.temp_allocator); err != nil {
		return fmt.aprintf("invalid arguments: %v", err, allocator = allocator), true
	}
	return run_subagent_task(tool_active_app(), spec, allocator)
}

@(private = "file")
Subagent_Batch_Job :: struct {
	parent: ^App,
	spec:   Subagent_Task_Spec,
	idx:    int,
	label:  string,
	mode:   Subagent_Mode,
	output: string,
	is_err: bool,
}

@(private = "file")
subagent_batch_worker :: proc(t: ^thread.Thread) {
	defer free_all(context.temp_allocator)
	job := (^Subagent_Batch_Job)(t.data)
	job.output, job.is_err = run_subagent_task(job.parent, job.spec, context.allocator, batch_idx = job.idx)
}

// Runs a batch of sub-agent tasks: read-only ("explore") tasks and worktree-isolated ("worker"+worktree)
// tasks run concurrently up to max_parallel, while shared-cwd worker tasks run sequentially.
run_subagent_batch :: proc(parent: ^App, args: Subagent_Batch_Args, allocator: runtime.Allocator) -> (output: string, is_error: bool) {
	if parent == nil {
		return strings.clone("subagents requires an active parent session", allocator), true
	}
	if parent.subagent_depth >= SUBAGENT_MAX_DEPTH {
		return strings.clone("subagent recursion limit reached (nested sub-agents are disabled)", allocator), true
	}
	if len(args.tasks) == 0 {
		return strings.clone("subagents requires a non-empty tasks array", allocator), true
	}

	max_par := args.max_parallel
	if max_par <= 0 {
		max_par = SUBAGENT_MAX_PARALLEL
	} else if max_par > SUBAGENT_MAX_PARALLEL {
		max_par = SUBAGENT_MAX_PARALLEL
	}

	jobs := make([]Subagent_Batch_Job, len(args.tasks), context.temp_allocator)
	parallel_indices := make([dynamic]int, 0, len(args.tasks), context.temp_allocator)
	serial_indices := make([dynamic]int, 0, len(args.tasks), context.temp_allocator)

	for spec, i in args.tasks {
		mode, ok := parse_subagent_mode(spec.mode)
		if !ok {
			return fmt.aprintf("task #%d has invalid mode %q (expected \"explore\" or \"worker\")", i + 1, spec.mode, allocator = allocator), true
		}
		if len(strings.trim_space(spec.prompt)) == 0 {
			return fmt.aprintf("task #%d has an empty prompt", i + 1, allocator = allocator), true
		}
		jobs[i] = Subagent_Batch_Job{
			parent = parent,
			spec   = spec,
			idx    = i,
			label  = subagent_label_for(spec, i, context.temp_allocator),
			mode   = mode,
		}
		if mode == .Explore || (mode == .Worker && spec.worktree) {
			append(&parallel_indices, i)
		} else {
			append(&serial_indices, i)
		}
	}

	// 1. Run parallel-safe tasks (explore + worktree-isolated workers) in bounded waves of size max_par.
	for start := 0; start < len(parallel_indices); start += max_par {
		if sync.atomic_load_explicit(&parent.cancel, .Relaxed) {
			for k := start; k < len(parallel_indices); k += 1 {
				ji := parallel_indices[k]
				jobs[ji].output = strings.clone("(subagent cancelled by user)", context.allocator)
				jobs[ji].is_err = true
			}
			break
		}
		end := min(start + max_par, len(parallel_indices))
		wave := parallel_indices[start:end]
		if len(wave) == 1 {
			ji := wave[0]
			jobs[ji].output, jobs[ji].is_err = run_subagent_task(parent, jobs[ji].spec, context.allocator, batch_idx = ji)
		} else {
			threads := make([]^thread.Thread, len(wave), context.temp_allocator)
			for ji, wi in wave {
				if th := thread.create(subagent_batch_worker); th != nil {
					th.data = &jobs[ji]
					threads[wi] = th
					thread.start(th)
				} else {
					jobs[ji].output, jobs[ji].is_err = run_subagent_task(parent, jobs[ji].spec, context.allocator, batch_idx = ji)
				}
			}
			for th in threads {
				if th != nil {
					thread.join(th)
					thread.destroy(th)
				}
			}
		}
	}

	// 2. Run shared-cwd worker tasks sequentially to prevent conflicting file writes.
	for ji in serial_indices {
		if sync.atomic_load_explicit(&parent.cancel, .Relaxed) {
			jobs[ji].output = strings.clone("(subagent cancelled by user)", context.allocator)
			jobs[ji].is_err = true
			continue
		}
		jobs[ji].output, jobs[ji].is_err = run_subagent_task(parent, jobs[ji].spec, context.allocator, batch_idx = ji)
	}

	// 3. Assemble combined report in original task order.
	b := strings.builder_make(allocator)
	err_count := 0
	for &job, i in jobs {
		if i > 0 {
			strings.write_string(&b, "\n\n")
		}
		status := "error" if job.is_err else "ok"
		if job.is_err {
			err_count += 1
		}
		fmt.sbprintf(&b, "=== Task %d [%s | %s | %s] ===\n%s", i + 1, job.label, subagent_mode_name(job.mode), status, job.output)
		delete(job.output, context.allocator)
	}
	return strings.to_string(b), err_count == len(jobs)
}

tool_subagents :: proc(args_json: string, allocator: runtime.Allocator) -> (output: string, is_error: bool) {
	args: Subagent_Batch_Args
	if err := json.unmarshal_string(args_json, &args, allocator = context.temp_allocator); err != nil {
		return fmt.aprintf("invalid arguments: %v", err, allocator = allocator), true
	}
	return run_subagent_batch(tool_active_app(), args, allocator)
}

// Parse manual REPL arguments for `/subagent [--worker] [--worktree] [--model <id>] [--max-turns <n>] [--label <lbl>] <prompt...>`.
parse_subagent_slash_args :: proc(
	raw_args: string,
	allocator := context.temp_allocator,
) -> (spec: Subagent_Task_Spec, err_msg: string) {
	spec.mode = "explore"
	s := strings.trim_space(raw_args)
	for len(s) > 0 && strings.has_prefix(s, "--") {
		sp := strings.index_any(s, " \t")
		flag := s if sp < 0 else s[:sp]
		rest := "" if sp < 0 else strings.trim_left(s[sp + 1:], " \t")
		switch flag {
		case "--worker", "--edit":
			spec.mode = "worker"
			s = rest
		case "--explore", "--readonly":
			spec.mode = "explore"
			s = rest
		case "--worktree", "--wt":
			spec.worktree = true
			spec.mode = "worker"
			s = rest
		case "--model", "--max-turns", "--label":
			if len(rest) == 0 {
				return {}, fmt.aprintf("missing value for %s", flag, allocator = allocator)
			}
			vsp := strings.index_any(rest, " \t")
			val := rest if vsp < 0 else rest[:vsp]
			after := "" if vsp < 0 else strings.trim_left(rest[vsp + 1:], " \t")
			switch flag {
			case "--model":
				spec.model = strings.clone(val, allocator)
			case "--label":
				spec.label = strings.clone(val, allocator)
			case "--max-turns":
				n := 0
				ok := len(val) > 0
				for i := 0; i < len(val); i += 1 {
					if val[i] < '0' || val[i] > '9' {
						ok = false
						break
					}
					n = n * 10 + int(val[i] - '0')
				}
				if !ok || n <= 0 {
					return {}, fmt.aprintf("invalid --max-turns value: %q", val, allocator = allocator)
				}
				spec.max_turns = n
			}
			s = after
		case "--":
			s = rest
			break
		case:
			return {}, fmt.aprintf("unknown /subagent flag %q (supported: --worker, --explore, --worktree, --model, --max-turns, --label)", flag, allocator = allocator)
		}
	}
	spec.prompt = strings.clone(strings.trim_space(s), allocator)
	if len(spec.prompt) == 0 {
		return {}, strings.clone("usage: /subagent [--worker] [--worktree] [--model <id>] [--max-turns <n>] <prompt>", allocator)
	}
	return spec, ""
}

// Parse manual REPL arguments for `/parallel [--worker] [--worktree] [--model <id>] [--max-turns <n>] <task1> ;; <task2> [;; ...]`.
parse_parallel_slash_args :: proc(
	raw_args: string,
	allocator := context.temp_allocator,
) -> (batch: Subagent_Batch_Args, err_msg: string) {
	base_spec: Subagent_Task_Spec
	base_spec.mode = "explore"
	s := strings.trim_space(raw_args)
	for len(s) > 0 && strings.has_prefix(s, "--") {
		sp := strings.index_any(s, " \t")
		flag := s if sp < 0 else s[:sp]
		rest := "" if sp < 0 else strings.trim_left(s[sp + 1:], " \t")
		switch flag {
		case "--worker", "--edit":
			base_spec.mode = "worker"
			s = rest
		case "--explore", "--readonly":
			base_spec.mode = "explore"
			s = rest
		case "--worktree", "--wt":
			base_spec.worktree = true
			base_spec.mode = "worker"
			s = rest
		case "--model", "--max-turns":
			if len(rest) == 0 {
				return {}, fmt.aprintf("missing value for %s", flag, allocator = allocator)
			}
			vsp := strings.index_any(rest, " \t")
			val := rest if vsp < 0 else rest[:vsp]
			after := "" if vsp < 0 else strings.trim_left(rest[vsp + 1:], " \t")
			if flag == "--model" {
				base_spec.model = strings.clone(val, allocator)
			} else {
				n := 0
				ok := len(val) > 0
				for i := 0; i < len(val); i += 1 {
					if val[i] < '0' || val[i] > '9' {
						ok = false
						break
					}
					n = n * 10 + int(val[i] - '0')
				}
				if !ok || n <= 0 {
					return {}, fmt.aprintf("invalid --max-turns value: %q", val, allocator = allocator)
				}
				base_spec.max_turns = n
			}
			s = after
		case "--":
			s = rest
			break
		case:
			return {}, fmt.aprintf("unknown /parallel flag %q", flag, allocator = allocator)
		}
	}

	raw_parts := strings.split(s, ";;", context.temp_allocator)
	tasks := make([dynamic]Subagent_Task_Spec, 0, len(raw_parts), allocator)
	for part in raw_parts {
		p := strings.trim_space(part)
		if len(p) == 0 {
			continue
		}
		ts := base_spec
		ts.prompt = strings.clone(p, allocator)
		append(&tasks, ts)
	}
	if len(tasks) == 0 {
		return {}, strings.clone("usage: /parallel [--model <id>] [--worktree] <task 1> ;; <task 2> [;; ...]", allocator)
	}
	return Subagent_Batch_Args{tasks = tasks[:], max_parallel = SUBAGENT_MAX_PARALLEL}, ""
}
