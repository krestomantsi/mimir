package mimir

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

// Pi-compatible compaction defaults.
DEFAULT_COMPACTION_ENABLED :: true
DEFAULT_COMPACTION_RESERVE_TOKENS :: i64(16384)
DEFAULT_COMPACTION_KEEP_RECENT_TOKENS :: i64(20000)

COMPACTION_TOOL_RESULT_MAX_CHARS :: 2000

COMPACTION_SUMMARY_PREFIX :: "The conversation history before this point was compacted into the following summary:\n\n<summary>\n"
COMPACTION_SUMMARY_SUFFIX :: "\n</summary>"

COMPACTION_SYSTEM_PROMPT :: `You are a context summarization assistant. Your task is to read a conversation between a user and an AI assistant, then produce a structured summary following the exact format specified.

Do NOT continue the conversation. Do NOT respond to any questions in the conversation. ONLY output the structured summary.`

COMPACTION_INITIAL_PROMPT :: `The messages above are a conversation to summarize. Create a structured context checkpoint summary that another LLM will use to continue the work.

Use this EXACT format:

## Goal
[What is the user trying to accomplish? Can be multiple items if the session covers different tasks.]

## Constraints & Preferences
- [Any constraints, preferences, or requirements mentioned by user]
- [Or "(none)" if none were mentioned]

## Progress
### Done
- [x] [Completed tasks/changes]

### In Progress
- [ ] [Current work]

### Blocked
- [Issues preventing progress, if any]

## Key Decisions
- **[Decision]**: [Brief rationale]

## Next Steps
1. [Ordered list of what should happen next]

## Critical Context
- [Any data, examples, or references needed to continue]
- [Or "(none)" if not applicable]

Keep each section concise. Preserve exact file paths, function names, and error messages.`

COMPACTION_UPDATE_PROMPT :: `The messages above are NEW conversation messages to incorporate into the existing summary provided in <previous-summary> tags.

Update the existing structured summary with new information. RULES:
- PRESERVE all existing information from the previous summary
- ADD new progress, decisions, and context from the new messages
- UPDATE the Progress section: move items from "In Progress" to "Done" when completed
- UPDATE "Next Steps" based on what was accomplished
- PRESERVE exact file paths, function names, and error messages
- If something is no longer relevant, you may remove it

Use this EXACT format:

## Goal
[Preserve existing goals, add new ones if the task expanded]

## Constraints & Preferences
- [Preserve existing, add new ones discovered]

## Progress
### Done
- [x] [Include previously done items AND newly completed items]

### In Progress
- [ ] [Current work - update based on progress]

### Blocked
- [Current blockers - remove if resolved]

## Key Decisions
- **[Decision]**: [Brief rationale] (preserve all previous, add new)

## Next Steps
1. [Update based on current state]

## Critical Context
- [Preserve important context, add new if needed]

Keep each section concise. Preserve exact file paths, function names, and error messages.`

COMPACTION_TURN_PREFIX_PROMPT :: `The messages above are earlier context from an ongoing conversation. Later messages are stored separately and do not need to be reconstructed.

Create a concise checkpoint of the user's request and the progress shown above. This checkpoint will be placed before the later messages so the conversation can continue with the necessary context.

## Original Request
[What did the user ask for?]

## Progress So Far
- [Key decisions and work completed in these messages]

## Context Needed to Continue
- [Information from these messages needed to understand the later work]

Only summarize information explicitly present above. Do not infer or recreate later messages.`

Compaction_Config :: struct {
	enabled:            bool,
	reserve_tokens:     i64,
	keep_recent_tokens: i64,
}

Compaction_Result :: struct {
	summary:            string,
	tokens_before:      i64,
	tokens_after:       i64,
	summarized_turns:   int,
	kept_turns:         int,
	is_split_turn:      bool,
}

compaction_default_config :: proc() -> Compaction_Config {
	return Compaction_Config{
		enabled            = DEFAULT_COMPACTION_ENABLED,
		reserve_tokens     = DEFAULT_COMPACTION_RESERVE_TOKENS,
		keep_recent_tokens = DEFAULT_COMPACTION_KEEP_RECENT_TOKENS,
	}
}

// Conservative chars/4 heuristic matching pi's estimateTokens.
estimate_turn_tokens :: proc(t: Turn) -> i64 {
	chars := len(t.text)
	switch t.role {
	case .User, .Tool_Result:
		// text only
	case .Assistant:
		chars += len(t.thinking)
		for c in t.tool_calls {
			chars += len(c.name) + len(c.arguments)
		}
	}
	if chars == 0 {
		return 0
	}
	return i64((chars + 3) / 4)
}

// Estimate current context tokens across system prompt + turns.
// Uses actual reported context_tokens if available and adds estimated tokens for any trailing turns
// appended since the last assistant response (e.g. tool results or a new user prompt).
compaction_estimate_context_tokens :: proc(app: ^App) -> i64 {
	// Find index of last assistant turn.
	last_asst := -1
	for i := len(app.turns) - 1; i >= 0; i -= 1 {
		if app.turns[i].role == .Assistant {
			last_asst = i
			break
		}
	}

	if last_asst >= 0 && app.stats.context_tokens > 0 {
		trailing := i64(0)
		for i := last_asst + 1; i < len(app.turns); i += 1 {
			trailing += estimate_turn_tokens(app.turns[i])
		}
		return app.stats.context_tokens + trailing
	}

	total := i64(0)
	sys_prompt := effective_system_prompt(app, context.temp_allocator)
	if len(sys_prompt) > 0 {
		total += i64((len(sys_prompt) + 3) / 4)
	}
	for t in app.turns {
		total += estimate_turn_tokens(t)
	}
	return total
}

// Returns true when auto-compaction should trigger (matching pi: contextTokens > contextWindow - reserveTokens).
compaction_should_auto_compact :: proc(app: ^App) -> bool {
	if !app.compaction.enabled || len(app.turns) == 0 {
		return false
	}
	ctx_window := copilot_model_max_context(app)
	if ctx_window <= 0 {
		return false
	}
	reserve := app.compaction.reserve_tokens
	if reserve <= 0 {
		reserve = DEFAULT_COMPACTION_RESERVE_TOKENS
	}
	if ctx_window <= reserve {
		return false
	}
	ctx_tokens := compaction_estimate_context_tokens(app)
	return ctx_tokens > ctx_window - reserve
}

// Detect provider context overflow errors so we can auto-compact and retry once (like pi).
is_context_overflow_error :: proc(err: string) -> bool {
	if len(err) == 0 {
		return false
	}
	lower := strings.to_lower(err, context.temp_allocator)
	patterns := [?]string{
		"context_length_exceeded",
		"context length exceeded",
		"maximum context length",
		"prompt is too long",
		"input is too long",
		"too many tokens",
		"token limit",
		"exceeds the context window",
		"exceeds maximum context",
		"request too large",
		"413",
	}
	for p in patterns {
		if strings.contains(lower, p) {
			return true
		}
	}
	return false
}

// Check if turn[0] is a previous compaction summary message and extract its inner summary.
@(private = "file")
extract_previous_compaction_summary :: proc(turns: []Turn) -> (summary: string, has_prev: bool) {
	if len(turns) == 0 || turns[0].role != .User {
		return "", false
	}
	text := turns[0].text
	if !strings.has_prefix(text, COMPACTION_SUMMARY_PREFIX) {
		return "", false
	}
	rest := text[len(COMPACTION_SUMMARY_PREFIX):]
	if end := strings.last_index(rest, COMPACTION_SUMMARY_SUFFIX); end >= 0 {
		return rest[:end], true
	}
	return rest, true
}

@(private = "file")
Cut_Point :: struct {
	first_kept_index: int,
	turn_start_index: int,
	is_split_turn:    bool,
}

// Find cut point walking backwards from newest until keep_recent_tokens is reached.
// Valid cut points are .User and .Assistant turns (never .Tool_Result, so tool calls stay paired with results).
@(private = "file")
find_cut_point :: proc(turns: []Turn, start_idx: int, keep_recent_tokens: i64, force_manual: bool) -> (cp: Cut_Point, ok: bool) {
	if start_idx >= len(turns) {
		return {}, false
	}
	cut_points := make([dynamic]int, 0, len(turns), context.temp_allocator)
	for i := start_idx; i < len(turns); i += 1 {
		if turns[i].role == .User || turns[i].role == .Assistant {
			append(&cut_points, i)
		}
	}
	if len(cut_points) == 0 {
		return {}, false
	}

	accum := i64(0)
	cut_idx := cut_points[0]
	exceeded := false
	for i := len(turns) - 1; i >= start_idx; i -= 1 {
		toks := estimate_turn_tokens(turns[i])
		if toks == 0 {
			continue
		}
		accum += toks
		if accum >= keep_recent_tokens {
			exceeded = true
			// Pick closest valid cut point at or after i.
			found := cut_points[len(cut_points) - 1]
			for cand in cut_points {
				if cand >= i {
					found = cand
					break
				}
			}
			cut_idx = found
			break
		}
	}

	// On manual /compact, if the entire conversation is smaller than keep_recent_tokens,
	// still compact everything before the most recent user turn (or everything if only one user turn).
	if !exceeded && force_manual {
		// Find last user turn strictly after start_idx; if none, compact all turns (first_kept = len(turns)).
		last_user := -1
		for i := len(turns) - 1; i > start_idx; i -= 1 {
			if turns[i].role == .User {
				last_user = i
				break
			}
		}
		if last_user > start_idx {
			cut_idx = last_user
		} else {
			// Compact all turns from start_idx..len(turns) into a single checkpoint.
			return Cut_Point{
				first_kept_index = len(turns),
				turn_start_index = -1,
				is_split_turn    = false,
			}, true
		}
	}

	if cut_idx <= start_idx {
		return {}, false
	}

	starts_turn := turns[cut_idx].role == .User
	turn_start := -1
	if !starts_turn {
		for i := cut_idx; i >= start_idx; i -= 1 {
			if turns[i].role == .User {
				turn_start = i
				break
			}
		}
	}
	return Cut_Point{
		first_kept_index = cut_idx,
		turn_start_index = turn_start,
		is_split_turn    = !starts_turn && turn_start >= 0,
	}, true
}

// --- File operation tracking (matching pi's <read-files> / <modified-files>) ---

@(private = "file")
File_Ops :: struct {
	read:     map[string]bool,
	modified: map[string]bool,
}

@(private = "file")
extract_xml_tag_lines :: proc(text, open_tag, close_tag: string, target: ^map[string]bool) {
	start := strings.index(text, open_tag)
	if start < 0 {
		return
	}
	rest := text[start + len(open_tag):]
	end := strings.index(rest, close_tag)
	if end < 0 {
		return
	}
	body := rest[:end]
	for line in strings.split_lines_iterator(&body) {
		trimmed := strings.trim_space(line)
		if len(trimmed) > 0 {
			target[trimmed] = true
		}
	}
}

@(private = "file")
collect_file_ops :: proc(turns: []Turn, prev_summary: string, allocator := context.temp_allocator) -> (read_files: []string, modified_files: []string) {
	ops := File_Ops{
		read     = make(map[string]bool, 16, allocator),
		modified = make(map[string]bool, 16, allocator),
	}

	if len(prev_summary) > 0 {
		extract_xml_tag_lines(prev_summary, "<read-files>", "</read-files>", &ops.read)
		extract_xml_tag_lines(prev_summary, "<modified-files>", "</modified-files>", &ops.modified)
	}

	for t in turns {
		if t.role != .Assistant {
			continue
		}
		for call in t.tool_calls {
			if call.name != "read" && call.name != "write" && call.name != "edit" {
				continue
			}
			args: struct {
				path: string `json:"path"`,
			}
			if json.unmarshal_string(call.arguments, &args, allocator = allocator) != nil || len(args.path) == 0 {
				continue
			}
			switch call.name {
			case "read":
				ops.read[args.path] = true
			case "write", "edit":
				ops.modified[args.path] = true
			}
		}
	}

	reads := make([dynamic]string, 0, len(ops.read), allocator)
	for path in ops.read {
		if !(path in ops.modified) {
			append(&reads, path)
		}
	}
	mods := make([dynamic]string, 0, len(ops.modified), allocator)
	for path in ops.modified {
		append(&mods, path)
	}
	slice.sort(reads[:])
	slice.sort(mods[:])
	return reads[:], mods[:]
}

@(private = "file")
format_file_ops :: proc(read_files, modified_files: []string, allocator := context.temp_allocator) -> string {
	if len(read_files) == 0 && len(modified_files) == 0 {
		return ""
	}
	b := strings.builder_make(allocator)
	if len(read_files) > 0 {
		strings.write_string(&b, "\n\n<read-files>\n")
		strings.write_string(&b, strings.join(read_files, "\n", allocator))
		strings.write_string(&b, "\n</read-files>")
	}
	if len(modified_files) > 0 {
		strings.write_string(&b, "\n\n<modified-files>\n")
		strings.write_string(&b, strings.join(modified_files, "\n", allocator))
		strings.write_string(&b, "\n</modified-files>")
	}
	return strings.to_string(b)
}

// Serialize turns into plain text (omitting thinking and truncating long tool results, matching pi).
@(private = "file")
serialize_turns_for_summary :: proc(turns: []Turn, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	first := true
	write_part :: proc(b: ^strings.Builder, first: ^bool, prefix, body: string) {
		if !first^ {
			strings.write_string(b, "\n\n")
		}
		first^ = false
		strings.write_string(b, prefix)
		strings.write_string(b, body)
	}

	for t in turns {
		switch t.role {
		case .User:
			if len(t.text) > 0 {
				write_part(&b, &first, "[User]: ", t.text)
			}
		case .Assistant:
			if len(t.text) > 0 {
				write_part(&b, &first, "[Assistant]: ", t.text)
			}
			if len(t.tool_calls) > 0 {
				cb := strings.builder_make(allocator)
				for call, ci in t.tool_calls {
					if ci > 0 {
						strings.write_string(&cb, "; ")
					}
					fmt.sbprintf(&cb, "%s(%s)", call.name, call.arguments)
				}
				write_part(&b, &first, "[Assistant tool calls]: ", strings.to_string(cb))
			}
		case .Tool_Result:
			if len(t.text) > 0 {
				body := t.text
				if len(body) > COMPACTION_TOOL_RESULT_MAX_CHARS {
					cut := COMPACTION_TOOL_RESULT_MAX_CHARS
					// Back up to avoid splitting a UTF-8 continuation byte.
					for cut > 0 && (body[cut] & 0xC0) == 0x80 {
						cut -= 1
					}
					body = fmt.tprintf(
						"%s\n\n[... %d more characters truncated]",
						body[:cut],
						len(t.text) - cut,
					)
				}
				label := fmt.tprintf("[Tool result (%s)]: ", t.tool_name) if len(t.tool_name) > 0 else "[Tool result]: "
				write_part(&b, &first, label, body)
			}
		}
	}
	return strings.to_string(b)
}

@(private = "file")
generate_history_summary :: proc(
	app: ^App,
	turns: []Turn,
	prev_summary: string,
	custom_instructions: string,
	allocator := context.temp_allocator,
) -> (summary: string, err_msg: string) {
	conv := serialize_turns_for_summary(turns, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "<conversation>\n")
	strings.write_string(&b, conv)
	strings.write_string(&b, "\n</conversation>\n\n")
	if len(prev_summary) > 0 {
		strings.write_string(&b, "<previous-summary>\n")
		strings.write_string(&b, prev_summary)
		strings.write_string(&b, "\n</previous-summary>\n\n")
		strings.write_string(&b, COMPACTION_UPDATE_PROMPT)
	} else {
		strings.write_string(&b, COMPACTION_INITIAL_PROMPT)
	}
	if len(custom_instructions) > 0 {
		strings.write_string(&b, "\n\nAdditional focus: ")
		strings.write_string(&b, custom_instructions)
	}
	return copilot_complete_text(app, COMPACTION_SYSTEM_PROMPT, strings.to_string(b), "agent", allocator)
}

@(private = "file")
generate_turn_prefix_summary :: proc(
	app: ^App,
	turns: []Turn,
	custom_instructions: string,
	allocator := context.temp_allocator,
) -> (summary: string, err_msg: string) {
	conv := serialize_turns_for_summary(turns, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "# Conversation\n")
	strings.write_string(&b, conv)
	strings.write_string(&b, "\n\n# Instructions\n")
	strings.write_string(&b, COMPACTION_TURN_PREFIX_PROMPT)
	if len(custom_instructions) > 0 {
		strings.write_string(&b, "\n\nAdditional focus: ")
		strings.write_string(&b, custom_instructions)
	}
	return copilot_complete_text(app, COMPACTION_SYSTEM_PROMPT, strings.to_string(b), "agent", allocator)
}

// Perform compaction on app.turns, replacing summarized turns with a compaction checkpoint message
// while preserving recent turns (keeping ~keep_recent_tokens) and cloning into a fresh session arena.
compaction_run :: proc(
	app: ^App,
	custom_instructions := "",
	manual := false,
) -> (res: Compaction_Result, err_msg: string) {
	if len(app.turns) == 0 {
		return {}, "nothing to compact (conversation is empty)"
	}

	prev_summary, has_prev := extract_previous_compaction_summary(app.turns[:])
	boundary_start := 1 if has_prev else 0
	if boundary_start >= len(app.turns) {
		return {}, "nothing new to compact since last compaction"
	}

	keep_recent := app.compaction.keep_recent_tokens
	if keep_recent <= 0 {
		keep_recent = DEFAULT_COMPACTION_KEEP_RECENT_TOKENS
	}

	cp, cp_ok := find_cut_point(app.turns[:], boundary_start, keep_recent, force_manual = manual)
	if !cp_ok {
		return {}, "nothing to compact (conversation is within keep_recent_tokens budget)"
	}

	tokens_before := compaction_estimate_context_tokens(app)
	history_end := cp.turn_start_index if cp.is_split_turn else cp.first_kept_index
	history_turns := app.turns[boundary_start:history_end]
	prefix_turns := app.turns[cp.turn_start_index:cp.first_kept_index] if cp.is_split_turn else nil
	kept_turns := app.turns[cp.first_kept_index:]

	if len(history_turns) == 0 && len(prefix_turns) == 0 {
		return {}, "nothing to compact"
	}

	summary_text: string
	if cp.is_split_turn && len(prefix_turns) > 0 {
		hist_text := prev_summary if len(prev_summary) > 0 else "No prior history."
		if len(history_turns) > 0 {
			gen, gerr := generate_history_summary(app, history_turns, prev_summary, custom_instructions, context.temp_allocator)
			if len(gerr) > 0 {
				return {}, gerr
			}
			hist_text = gen
		}
		prefix_text, perr := generate_turn_prefix_summary(app, prefix_turns, custom_instructions, context.temp_allocator)
		if len(perr) > 0 {
			return {}, perr
		}
		summary_text = fmt.tprintf("%s\n\n---\n\n**Turn Context (split turn):**\n\n%s", hist_text, prefix_text)
	} else {
		gen, gerr := generate_history_summary(app, history_turns, prev_summary, custom_instructions, context.temp_allocator)
		if len(gerr) > 0 {
			return {}, gerr
		}
		summary_text = gen
	}

	summary_text = strings.trim_space(summary_text)
	if len(summary_text) == 0 {
		return {}, "compaction produced an empty summary"
	}

	// Track cumulative read/modified files across all summarized turns (history + split prefix).
	read_files, modified_files := collect_file_ops(app.turns[boundary_start:cp.first_kept_index], prev_summary, context.temp_allocator)
	file_ops_xml := format_file_ops(read_files, modified_files, context.temp_allocator)
	full_summary := fmt.tprintf("%s%s", summary_text, file_ops_xml)
	checkpoint_msg := fmt.tprintf("%s%s%s", COMPACTION_SUMMARY_PREFIX, full_summary, COMPACTION_SUMMARY_SUFFIX)

	// Stage kept turns into temp_allocator before resetting session_arena so we reclaim old turn memory cleanly.
	staged := make([]Turn, len(kept_turns), context.temp_allocator)
	for kt, i in kept_turns {
		calls: []Tool_Call
		if len(kt.tool_calls) > 0 {
			calls = make([]Tool_Call, len(kt.tool_calls), context.temp_allocator)
			for c, ci in kt.tool_calls {
				calls[ci] = Tool_Call{
					id          = strings.clone(c.id, context.temp_allocator),
					name        = strings.clone(c.name, context.temp_allocator),
					arguments   = strings.clone(c.arguments, context.temp_allocator),
					thought_sig = strings.clone(c.thought_sig, context.temp_allocator),
				}
			}
		}
		staged[i] = Turn{
			role         = kt.role,
			text         = strings.clone(kt.text, context.temp_allocator),
			thinking     = strings.clone(kt.thinking, context.temp_allocator),
			thinking_sig = strings.clone(kt.thinking_sig, context.temp_allocator),
			tool_calls   = calls,
			call_id      = strings.clone(kt.call_id, context.temp_allocator),
			tool_name    = strings.clone(kt.tool_name, context.temp_allocator),
			is_error     = kt.is_error,
		}
	}

	summarized_count := cp.first_kept_index - boundary_start

	// Rebuild app.turns inside a freshly freed session_arena.
	mem.dynamic_arena_free_all(&app.session_arena)
	alloc := app_session_allocator(app)
	app.turns = make([dynamic]Turn, 0, len(staged) + 1, alloc)
	append(&app.turns, Turn{
		role = .User,
		text = strings.clone(checkpoint_msg, alloc),
	})
	for st in staged {
		calls: []Tool_Call
		if len(st.tool_calls) > 0 {
			calls = make([]Tool_Call, len(st.tool_calls), alloc)
			for c, ci in st.tool_calls {
				calls[ci] = Tool_Call{
					id          = strings.clone(c.id, alloc),
					name        = strings.clone(c.name, alloc),
					arguments   = strings.clone(c.arguments, alloc),
					thought_sig = strings.clone(c.thought_sig, alloc),
				}
			}
		}
		append(&app.turns, Turn{
			role         = st.role,
			text         = strings.clone(st.text, alloc),
			thinking     = strings.clone(st.thinking, alloc),
			thinking_sig = strings.clone(st.thinking_sig, alloc),
			tool_calls   = calls,
			call_id      = strings.clone(st.call_id, alloc),
			tool_name    = strings.clone(st.tool_name, alloc),
			is_error     = st.is_error,
		})
	}

	// Recompute estimated context tokens after compaction (invalidates old provider usage).
	app.stats.context_tokens = 0
	tokens_after := compaction_estimate_context_tokens(app)
	app.stats.context_tokens = tokens_after

	// Persist compacted session immediately.
	_, _ = session_save(app)

	return Compaction_Result{
		summary          = full_summary,
		tokens_before    = tokens_before,
		tokens_after     = tokens_after,
		summarized_turns = summarized_count,
		kept_turns       = len(staged),
		is_split_turn    = cp.is_split_turn,
	}, ""
}
