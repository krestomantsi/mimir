package mimir

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

SESSION_SCHEMA_VERSION :: 1

Session_Tool_Call :: struct {
	id:          string `json:"id"`,
	name:        string `json:"name"`,
	arguments:   string `json:"arguments"`,
	thought_sig: string `json:"thought_sig,omitempty"`,
}

Session_Turn :: struct {
	role:         string              `json:"role"`,
	text:         string              `json:"text,omitempty"`,
	thinking:     string              `json:"thinking,omitempty"`,
	thinking_sig: string              `json:"thinking_sig,omitempty"`,
	tool_calls:   []Session_Tool_Call `json:"tool_calls,omitempty"`,
	call_id:      string              `json:"call_id,omitempty"`,
	tool_name:    string              `json:"tool_name,omitempty"`,
	is_error:     bool                `json:"is_error,omitempty"`,
}

Session_File :: struct {
	version:             int            `json:"version"`,
	id:                  string         `json:"id"`,
	created_at:          i64            `json:"created_at"`,
	updated_at:          i64            `json:"updated_at"`,
	cwd:                 string         `json:"cwd"`,
	model:               string         `json:"model"`,
	thinking_level:      string         `json:"thinking_level"`,
	api:                 string         `json:"api"`,
	system_prompt:       string         `json:"system_prompt,omitempty"`,
	total_input_tokens:  i64            `json:"total_input_tokens"`,
	total_output_tokens: i64            `json:"total_output_tokens"`,
	total_cached_tokens: i64            `json:"total_cached_tokens"`,
	total_tokens:        i64            `json:"total_tokens"`,
	context_tokens:      i64            `json:"context_tokens"`,
	total_cost_usd:      f64            `json:"total_cost_usd"`,
	turns:               []Session_Turn `json:"turns"`,
}

Session_Summary :: struct {
	id:             string,
	path:           string,
	updated_at:     i64,
	model:          string,
	cwd:            string,
	turn_count:     int,
	context_tokens: i64,
	total_cost_usd: f64,
	preview:        string,
}

sessions_dir_path :: proc(allocator := context.allocator) -> (path: string, ok: bool) {
	if cfg_dir, err := os.user_config_dir(context.temp_allocator); err == nil {
		joined, jerr := filepath.join({cfg_dir, "mimir", "sessions"}, allocator)
		return joined, jerr == nil
	}
	home, herr := os.user_home_dir(context.temp_allocator)
	if herr != nil {
		return "", false
	}
	joined, jerr := filepath.join({home, ".config", "mimir", "sessions"}, allocator)
	return joined, jerr == nil
}

session_generate_id :: proc(allocator := context.allocator) -> string {
	now := time.now()
	y, mon, d := time.date(now)
	h, m, s := time.clock_from_time(now)
	ms := (now._nsec / i64(time.Millisecond)) % 1000
	if ms < 0 { ms = 0 }
	return fmt.aprintf("%04d%02d%02d-%02d%02d%02d-%03d", y, int(mon), d, h, m, s, ms, allocator = allocator)
}

session_sanitize_id :: proc(raw: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for i := 0; i < len(raw); i += 1 {
		c := raw[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' {
			strings.write_byte(&b, c)
		} else {
			strings.write_byte(&b, '_')
		}
	}
	out := strings.to_string(b)
	if len(out) == 0 || out == "." || out == ".." {
		return session_generate_id(allocator)
	}
	return out
}

session_file_path :: proc(id: string, allocator := context.allocator) -> (path: string, ok: bool) {
	dir, dir_ok := sessions_dir_path(context.temp_allocator)
	if !dir_ok {
		return "", false
	}
	clean := session_sanitize_id(id, context.temp_allocator)
	name := clean if strings.has_suffix(clean, ".json") else fmt.tprintf("%s.json", clean)
	joined, jerr := filepath.join({dir, name}, allocator)
	return joined, jerr == nil
}

@(private = "file")
role_to_string :: proc(r: Role) -> string {
	switch r {
	case .User:        return "user"
	case .Assistant:   return "assistant"
	case .Tool_Result: return "tool_result"
	}
	return "user"
}

@(private = "file")
string_to_role :: proc(s: string) -> Role {
	switch s {
	case "assistant":   return .Assistant
	case "tool_result": return .Tool_Result
	case:               return .User
	}
}

session_save :: proc(app: ^App, explicit_id := "") -> (path: string, err_msg: string) {
	if len(explicit_id) > 0 {
		app.session_id = session_sanitize_id(explicit_id, context.allocator)
	}
	if len(app.session_id) == 0 {
		app.session_id = session_generate_id(context.allocator)
	}
	now := time.to_unix_seconds(time.now())
	if app.session_created_at == 0 {
		app.session_created_at = now
	}

	fpath, ok := session_file_path(app.session_id, context.temp_allocator)
	if !ok {
		return "", "failed to determine sessions directory"
	}
	dir := filepath.dir(fpath)
	if err := os.make_directory_all(dir); err != nil && err != .Exist {
		return "", fmt.aprintf("failed to create sessions directory %s: %v", dir, err)
	}

	sturns := make([]Session_Turn, len(app.turns), context.temp_allocator)
	for t, i in app.turns {
		calls: []Session_Tool_Call
		if len(t.tool_calls) > 0 {
			calls = make([]Session_Tool_Call, len(t.tool_calls), context.temp_allocator)
			for c, ci in t.tool_calls {
				calls[ci] = Session_Tool_Call{
					id          = c.id,
					name        = c.name,
					arguments   = c.arguments,
					thought_sig = c.thought_sig,
				}
			}
		}
		sturns[i] = Session_Turn{
			role         = role_to_string(t.role),
			text         = t.text,
			thinking     = t.thinking,
			thinking_sig = t.thinking_sig,
			tool_calls   = calls,
			call_id      = t.call_id,
			tool_name    = t.tool_name,
			is_error     = t.is_error,
		}
	}

	sf := Session_File{
		version             = SESSION_SCHEMA_VERSION,
		id                  = app.session_id,
		created_at          = app.session_created_at,
		updated_at          = now,
		cwd                 = app.cwd,
		model               = app.model,
		thinking_level      = app.thinking_level,
		api                 = api_mode_name(app.api),
		system_prompt       = app.system_prompt,
		total_input_tokens  = app.stats.total_input_tokens,
		total_output_tokens = app.stats.total_output_tokens,
		total_cached_tokens = app.stats.total_cached_tokens,
		total_tokens        = app.total_tokens,
		context_tokens      = app.stats.context_tokens,
		total_cost_usd      = app.stats.total_cost_usd,
		turns               = sturns,
	}

	data, merr := json.marshal(sf, {pretty = true}, context.temp_allocator)
	if merr != nil {
		return "", fmt.aprintf("failed to encode session: %v", merr)
	}
	if werr := atomic_write_file(fpath, data, {.Read_User, .Write_User}); werr != nil {
		return "", fmt.aprintf("failed to write session %s: %v", fpath, werr)
	}
	return fpath, ""
}

session_list :: proc(allocator := context.allocator) -> []Session_Summary {
	dir, ok := sessions_dir_path(context.temp_allocator)
	if !ok {
		return nil
	}
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {
		return nil
	}

	out := make([dynamic]Session_Summary, 0, len(entries), allocator)
	for entry in entries {
		if entry.type == .Directory || !strings.has_suffix(entry.name, ".json") {
			continue
		}
		data, rerr := os.read_entire_file(entry.fullpath, context.temp_allocator)
		if rerr != nil {
			continue
		}
		sf: Session_File
		if json.unmarshal(data, &sf, allocator = context.temp_allocator) != nil {
			continue
		}
		id := sf.id
		if len(id) == 0 {
			id = strings.trim_suffix(entry.name, ".json")
		}
		preview := ""
		for t in sf.turns {
			if t.role == "user" && len(t.text) > 0 {
				preview = t.text
				break
			}
		}
		if nl := strings.index_byte(preview, '\n'); nl >= 0 {
			preview = preview[:nl]
		}
		preview = strings.trim_space(preview)
		if len(preview) > 56 {
			preview = fmt.tprintf("%s…", preview[:56])
		}
		updated := sf.updated_at if sf.updated_at > 0 else time.to_unix_seconds(entry.modification_time)
		append(&out, Session_Summary{
			id             = strings.clone(id, allocator),
			path           = strings.clone(entry.fullpath, allocator),
			updated_at     = updated,
			model          = strings.clone(sf.model, allocator),
			cwd            = strings.clone(sf.cwd, allocator),
			turn_count     = len(sf.turns),
			context_tokens = sf.context_tokens,
			total_cost_usd = sf.total_cost_usd,
			preview        = strings.clone(preview, allocator),
		})
	}

	slice.sort_by(out[:], proc(a, b: Session_Summary) -> bool {
		if a.updated_at != b.updated_at {
			return a.updated_at > b.updated_at
		}
		return a.id > b.id
	})
	return out[:]
}

@(private = "file")
resolve_session_path :: proc(target: string, allocator := context.temp_allocator) -> (path: string, err_msg: string) {
	if target == "" || target == "last" || target == "latest" {
		items := session_list(context.temp_allocator)
		if len(items) == 0 {
			return "", "no saved sessions found"
		}
		return strings.clone(items[0].path, allocator), ""
	}

	// Exact ID in sessions directory.
	if exact, ok := session_file_path(target, context.temp_allocator); ok && os.exists(exact) {
		return strings.clone(exact, allocator), ""
	}

	// Direct file path if it exists.
	if os.is_file(target) {
		return strings.clone(target, allocator), ""
	}

	// Numeric 1-based index into session_list, or prefix match on session ID.
	items := session_list(context.temp_allocator)
	if len(items) == 0 {
		return "", fmt.aprintf("session not found: %s (no saved sessions)", target)
	}

	// Check 1-based index.
	all_digits := true
	idx := 0
	for i := 0; i < len(target); i += 1 {
		c := target[i]
		if c < '0' || c > '9' {
			all_digits = false
			break
		}
		idx = idx * 10 + int(c - '0')
	}
	if all_digits && idx >= 1 && idx <= len(items) {
		return strings.clone(items[idx - 1].path, allocator), ""
	}

	// Prefix match.
	matched := -1
	match_count := 0
	for item, i in items {
		if strings.has_prefix(item.id, target) {
			matched = i
			match_count += 1
		}
	}
	if match_count == 1 {
		return strings.clone(items[matched].path, allocator), ""
	}
	if match_count > 1 {
		return "", fmt.aprintf("ambiguous session prefix %q (%d matches)", target, match_count)
	}
	return "", fmt.aprintf("session not found: %s", target)
}

session_load :: proc(app: ^App, target := "last") -> (summary: Session_Summary, err_msg: string) {
	fpath, rerr := resolve_session_path(target, context.temp_allocator)
	if len(rerr) > 0 {
		return {}, rerr
	}
	data, ferr := os.read_entire_file(fpath, context.temp_allocator)
	if ferr != nil {
		return {}, fmt.aprintf("failed to read session %s: %v", fpath, ferr)
	}
	sf: Session_File
	if uerr := json.unmarshal(data, &sf, allocator = context.temp_allocator); uerr != nil {
		return {}, fmt.aprintf("failed to parse session %s: %v", fpath, uerr)
	}

	app_clear_session(app)
	alloc := app_session_allocator(app)

	for st in sf.turns {
		calls: []Tool_Call
		if len(st.tool_calls) > 0 {
			calls = make([]Tool_Call, len(st.tool_calls), alloc)
			for sc, ci in st.tool_calls {
				calls[ci] = Tool_Call{
					id          = strings.clone(sc.id, alloc),
					name        = strings.clone(sc.name, alloc),
					arguments   = strings.clone(sc.arguments, alloc),
					thought_sig = strings.clone(sc.thought_sig, alloc),
				}
			}
		}
		append(&app.turns, Turn{
			role         = string_to_role(st.role),
			text         = strings.clone(st.text, alloc),
			thinking     = strings.clone(st.thinking, alloc),
			thinking_sig = strings.clone(st.thinking_sig, alloc),
			tool_calls   = calls,
			call_id      = strings.clone(st.call_id, alloc),
			tool_name    = strings.clone(st.tool_name, alloc),
			is_error     = st.is_error,
		})
	}

	session_repair_tool_turns(app)
	app.session_id = strings.clone(sf.id if len(sf.id) > 0 else session_generate_id(context.temp_allocator), context.allocator)
	app.session_created_at = sf.created_at
	if len(sf.model) > 0 {
		app.model = strings.clone(sf.model, context.allocator)
	}
	app.thinking_level = strings.clone(sf.thinking_level, context.allocator)
	if len(sf.api) > 0 {
		settings_apply_api(app, sf.api)
	}
	if len(sf.system_prompt) > 0 {
		app.system_prompt = strings.clone(sf.system_prompt, context.allocator)
	}
	app.total_tokens = sf.total_tokens
	app.stats.total_input_tokens = sf.total_input_tokens
	app.stats.total_output_tokens = sf.total_output_tokens
	app.stats.total_cached_tokens = sf.total_cached_tokens
	app.stats.context_tokens = sf.context_tokens
	app.stats.total_cost_usd = sf.total_cost_usd

	summary = Session_Summary{
		id             = app.session_id,
		path           = strings.clone(fpath, context.temp_allocator),
		updated_at     = sf.updated_at,
		model          = app.model,
		cwd            = strings.clone(sf.cwd, context.temp_allocator),
		turn_count     = len(app.turns),
		context_tokens = app.stats.context_tokens,
		total_cost_usd = app.stats.total_cost_usd,
	}
	return summary, ""
}

// Ensures every Assistant turn with tool_calls is immediately followed by 1-to-1 matching
// Tool_Result turns, and drops any orphan Tool_Result turns. Prevents provider 400 errors
// (e.g. Gemini's function response count mismatch) when restoring interrupted sessions.
session_repair_tool_turns :: proc(app: ^App) -> (repaired_count: int) {
	if len(app.turns) == 0 {
		return 0
	}
	alloc := app_session_allocator(app)
	repaired := make([dynamic]Turn, 0, len(app.turns), alloc)

	i := 0
	for i < len(app.turns) {
		t := app.turns[i]
		switch t.role {
		case .User:
			append(&repaired, t)
			i += 1
		case .Tool_Result:
			// Orphan tool result without a preceding Assistant tool-call turn.
			repaired_count += 1
			i += 1
		case .Assistant:
			append(&repaired, t)
			i += 1
			if len(t.tool_calls) == 0 {
				continue
			}
			run_start := i
			for i < len(app.turns) && app.turns[i].role == .Tool_Result {
				i += 1
			}
			results := app.turns[run_start:i]
			used := make([]bool, len(results), context.temp_allocator)
			matched_in_order := 0

			for call in t.tool_calls {
				found := -1
				for r, ri in results {
					if !used[ri] && r.call_id == call.id {
						found = ri
						break
					}
				}
				if found >= 0 {
					used[found] = true
					if found != matched_in_order {
						repaired_count += 1
					}
					matched_in_order += 1
					append(&repaired, results[found])
				} else {
					repaired_count += 1
					append(&repaired, Turn{
						role      = .Tool_Result,
						call_id   = strings.clone(call.id, alloc),
						tool_name = strings.clone(call.name, alloc),
						text      = strings.clone("(tool execution did not complete before session ended)", alloc),
						is_error  = true,
					})
				}
			}
			for was_used in used {
				if !was_used {
					repaired_count += 1
				}
			}
		}
	}

	if repaired_count > 0 {
		app.turns = repaired
	}
	return repaired_count
}

print_sessions_table :: proc(items: []Session_Summary, filter_query := "", current_cwd := "", is_tty := false, active_id := "") {
	filtered := make([dynamic]Session_Summary, 0, len(items), context.temp_allocator)
	q_lower := strings.to_lower(strings.trim_space(filter_query), context.temp_allocator)
	norm_cwd, _ := strings.replace_all(current_cwd, "\\", "/", context.temp_allocator)

	for s in items {
		if len(q_lower) > 0 {
			id_l := strings.to_lower(s.id, context.temp_allocator)
			mod_l := strings.to_lower(s.model, context.temp_allocator)
			prev_l := strings.to_lower(s.preview, context.temp_allocator)
			cwd_l := strings.to_lower(s.cwd, context.temp_allocator)
			if !strings.contains(id_l, q_lower) && !strings.contains(mod_l, q_lower) && !strings.contains(prev_l, q_lower) && !strings.contains(cwd_l, q_lower) {
				continue
			}
		}
		append(&filtered, s)
	}

	if len(filtered) == 0 {
		if len(q_lower) > 0 {
			fmt.printf("No saved sessions matching %q.\n", filter_query)
		} else {
			fmt.println("No saved sessions.")
		}
		return
	}

	// Group current-project sessions first when current_cwd is provided.
	cur_group := make([dynamic]int, 0, len(filtered), context.temp_allocator)
	other_group := make([dynamic]int, 0, len(filtered), context.temp_allocator)
	for s, i in filtered {
		s_cwd, _ := strings.replace_all(s.cwd, "\\", "/", context.temp_allocator)
		if len(norm_cwd) > 0 && s_cwd == norm_cwd {
			append(&cur_group, i)
		} else {
			append(&other_group, i)
		}
	}

	print_row :: proc(orig_idx: int, s: Session_Summary, is_tty: bool, active_id: string) {
		ctx_str := format_tokens_short(s.context_tokens, context.temp_allocator)
		cost_str := fmt.tprintf("$%.4f", s.total_cost_usd)
		if is_tty {
			is_active := len(active_id) > 0 && s.id == active_id
			mark := fmt.tprintf("%s●%s", ANSI_GREEN, ANSI_RESET) if is_active else " "
			id_col := fmt.tprintf("%s%s", ANSI_BOLD, ANSI_CYAN) if is_active else ANSI_SKY
			fmt.printf(
				"%s %-3d %s%-21s%s %s%-22s%s %-6d %s%-9s%s %s%-8s%s %s%s%s\n",
				mark,
				orig_idx,
				id_col, s.id, ANSI_RESET,
				ANSI_FG_GRAY, s.model, ANSI_RESET,
				s.turn_count,
				ANSI_MUTED, ctx_str, ANSI_RESET,
				ANSI_MUTED, cost_str, ANSI_RESET,
				ANSI_MUTED, s.preview, ANSI_RESET,
			)
		} else {
			fmt.printf(
				"%-3d %-21s %-22s %-6d %-9s %-8s %s\n",
				orig_idx,
				s.id,
				s.model,
				s.turn_count,
				ctx_str,
				cost_str,
				s.preview,
			)
		}
	}

	if is_tty {
		fmt.printf(
			"%s%s  %-3s %-21s %-22s %-6s %-9s %-8s %s%s\n",
			ANSI_BOLD, ANSI_CYAN, "#", "ID", "MODEL", "TURNS", "CONTEXT", "COST", "FIRST PROMPT", ANSI_RESET,
		)
		ui_divider(104, true)
	} else {
		fmt.printf("%-3s %-21s %-22s %-6s %-9s %-8s %s\n", "#", "ID", "MODEL", "TURNS", "CONTEXT", "COST", "FIRST PROMPT")
		fmt.println(strings.repeat("-", 104, context.temp_allocator))
	}

	if len(cur_group) > 0 && len(other_group) > 0 {
		if is_tty {
			fmt.printf("  %s▸ current project:%s %s%s%s\n", ANSI_YELLOW, ANSI_RESET, ANSI_MUTED, norm_cwd, ANSI_RESET)
		} else {
			fmt.printf("  [current project: %s]\n", norm_cwd)
		}
		for fi in cur_group {
			print_row(fi + 1, filtered[fi], is_tty, active_id)
		}
		if is_tty {
			fmt.printf("  %s▸ other projects%s\n", ANSI_MUTED, ANSI_RESET)
		} else {
			fmt.println("  [other projects]")
		}
		for fi in other_group {
			print_row(fi + 1, filtered[fi], is_tty, active_id)
		}
	} else {
		for s, i in filtered {
			print_row(i + 1, s, is_tty, active_id)
		}
	}
	if is_tty {
		fmt.printf("\n%sRestore with:%s %s/restore <id|#|last>%s  %sor%s  %smimir --resume [id|#|last]%s\n",
			ANSI_MUTED, ANSI_RESET, ANSI_SKY, ANSI_RESET, ANSI_MUTED, ANSI_RESET, ANSI_SKY, ANSI_RESET)
	} else {
		fmt.println("\nRestore with: /restore <id|#|last>  or  mimir --resume [id|#|last]")
	}
}

// Rewind conversation turns to the N-th user turn (1-indexed).
// When keep_inclusive=false (default for rewind), drops turn N and everything after it;
// when keep_inclusive=true (fork at turn N), keeps turn N and its assistant/tool responses up to the next user turn.
session_user_turn_indices :: proc(app: ^App, allocator := context.temp_allocator) -> []int {
	out := make([dynamic]int, 0, len(app.turns), allocator)
	for t, i in app.turns {
		if t.role == .User {
			append(&out, i)
		}
	}
	return out[:]
}

session_rewind_to_user_turn :: proc(app: ^App, user_turn_1based: int) -> (removed_turns: int, err_msg: string) {
	u_indices := session_user_turn_indices(app, context.temp_allocator)
	if len(u_indices) == 0 {
		return 0, "no user turns in current session"
	}
	if user_turn_1based < 1 || user_turn_1based > len(u_indices) {
		return 0, fmt.tprintf("turn #%d out of range (1..%d)", user_turn_1based, len(u_indices))
	}
	// Keep up to the end of user turn #user_turn_1based (i.e. right before user turn #(user_turn_1based+1)).
	cut_idx := len(app.turns)
	if user_turn_1based < len(u_indices) {
		cut_idx = u_indices[user_turn_1based]
	}
	removed := len(app.turns) - cut_idx
	if removed <= 0 {
		return 0, ""
	}
	resize(&app.turns, cut_idx)
	// Re-estimate context tokens after rewinding.
	est: i64 = 0
	for t in app.turns {
		est += estimate_turn_tokens(t)
	}
	app.stats.context_tokens = est
	return removed, ""
}

// Fork current session into a new session ID (optionally rewinding to a 1-based user turn #).
session_fork :: proc(app: ^App, user_turn_1based := 0, explicit_id := "") -> (path: string, new_id: string, removed_turns: int, err_msg: string) {
	if len(app.turns) == 0 {
		return "", "", 0, "cannot fork an empty session"
	}
	// Save the current session first so the original branch is preserved on disk.
	_, _ = session_save(app)

	if user_turn_1based > 0 {
		rem, rerr := session_rewind_to_user_turn(app, user_turn_1based)
		if len(rerr) > 0 {
			return "", "", 0, rerr
		}
		removed_turns = rem
	}

	next_id := session_sanitize_id(explicit_id, context.allocator) if len(explicit_id) > 0 else session_generate_id(context.allocator)
	app.session_id = next_id
	app.session_created_at = time.to_unix_seconds(time.now())
	fpath, serr := session_save(app)
	if len(serr) > 0 {
		return "", "", removed_turns, serr
	}
	return fpath, app.session_id, removed_turns, ""
}

@(private = "file")
html_escape_write :: proc(b: ^strings.Builder, s: string) {
	for i := 0; i < len(s); i += 1 {
		switch s[i] {
		case '&':  strings.write_string(b, "&amp;")
		case '<':  strings.write_string(b, "&lt;")
		case '>':  strings.write_string(b, "&gt;")
		case '"':  strings.write_string(b, "&quot;")
		case '\'': strings.write_string(b, "&#39;")
		case:      strings.write_byte(b, s[i])
		}
	}
}

session_export_markdown :: proc(app: ^App, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	sid := app.session_id if len(app.session_id) > 0 else "unsaved"
	fmt.sbprintf(&b, "# mimir Session `%s`\n\n", sid)
	fmt.sbprintf(&b, "- **Model:** `%s`\n", app.model)
	fmt.sbprintf(&b, "- **CWD:** `%s`\n", app.cwd)
	fmt.sbprintf(&b, "- **Turns:** %d\n", len(app.turns))
	fmt.sbprintf(&b, "- **Tokens:** %d (cost $%.4f)\n\n---\n\n", app.total_tokens, app.stats.total_cost_usd)

	for t, i in app.turns {
		switch t.role {
		case .User:
			fmt.sbprintf(&b, "## User (Turn %d)\n\n%s\n\n", i + 1, t.text)
		case .Assistant:
			fmt.sbprintf(&b, "## Assistant (Turn %d)\n\n", i + 1)
			if len(strings.trim_space(t.thinking)) > 0 {
				fmt.sbprintf(&b, "<details><summary>Thinking</summary>\n\n```\n%s\n```\n\n</details>\n\n", t.thinking)
			}
			if len(strings.trim_space(t.text)) > 0 {
				fmt.sbprintf(&b, "%s\n\n", t.text)
			}
			for tc in t.tool_calls {
				fmt.sbprintf(&b, "- **Tool Call:** `%s` `%s`\n", tc.name, tc.arguments)
			}
			if len(t.tool_calls) > 0 {
				strings.write_byte(&b, '\n')
			}
		case .Tool_Result:
			status := "error" if t.is_error else "ok"
			fmt.sbprintf(&b, "### Tool Result: `%s` (%s)\n\n```\n%s\n```\n\n", t.tool_name, status, t.text)
		}
	}
	return strings.to_string(b)
}

session_export_html :: proc(app: ^App, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	sid := app.session_id if len(app.session_id) > 0 else "unsaved"
	strings.write_string(&b, "<!DOCTYPE html>\n<html lang=\"en\"><head><meta charset=\"utf-8\">\n<title>mimir session ")
	html_escape_write(&b, sid)
	strings.write_string(&b, "</title>\n<style>\nbody{font-family:system-ui,-apple-system,sans-serif;max-width:960px;margin:2rem auto;padding:0 1rem;background:#111318;color:#e5e7eb;line-height:1.5}\nheader{border-bottom:1px solid #2b303b;padding-bottom:1rem;margin-bottom:1.5rem}\n.meta{color:#9ca3af;font-size:.9rem}\n.turn{border:1px solid #2b303b;border-radius:8px;padding:1rem;margin-bottom:1rem;background:#181b22}\n.turn.user{border-left:4px solid #22d3ee}\n.turn.assistant{border-left:4px solid #a78bfa}\n.turn.tool{border-left:4px solid #f59e0b;background:#14171d}\n.turn.tool.err{border-left-color:#ef4444}\n.role{font-weight:700;font-size:.85rem;text-transform:uppercase;color:#9ca3af;margin-bottom:.5rem}\npre{white-space:pre-wrap;word-break:break-word;background:#0d1015;padding:.75rem;border-radius:6px;overflow:auto;font-family:ui-monospace,SFMono-Regular,monospace;font-size:.88rem}\ndetails summary{cursor:pointer;color:#9ca3af;font-size:.9rem;margin-bottom:.5rem}\n</style>\n</head><body>\n<header><h1>mimir session ")
	html_escape_write(&b, sid)
	fmt.sbprintf(&b, "</h1><div class=\"meta\">model: %s &middot; turns: %d &middot; tokens: %d &middot; cost: $%.4f</div></header>\n", app.model, len(app.turns), app.total_tokens, app.stats.total_cost_usd)

	for t, i in app.turns {
		switch t.role {
		case .User:
			fmt.sbprintf(&b, "<section class=\"turn user\"><div class=\"role\">User &middot; #%d</div><pre>", i + 1)
			html_escape_write(&b, t.text)
			strings.write_string(&b, "</pre></section>\n")
		case .Assistant:
			fmt.sbprintf(&b, "<section class=\"turn assistant\"><div class=\"role\">Assistant &middot; #%d</div>", i + 1)
			if len(strings.trim_space(t.thinking)) > 0 {
				strings.write_string(&b, "<details><summary>Thinking</summary><pre>")
				html_escape_write(&b, t.thinking)
				strings.write_string(&b, "</pre></details>")
			}
			if len(strings.trim_space(t.text)) > 0 {
				strings.write_string(&b, "<pre>")
				html_escape_write(&b, t.text)
				strings.write_string(&b, "</pre>")
			}
			for tc in t.tool_calls {
				strings.write_string(&b, "<pre>⚙ ")
				html_escape_write(&b, tc.name)
				strings.write_byte(&b, ' ')
				html_escape_write(&b, tc.arguments)
				strings.write_string(&b, "</pre>")
			}
			strings.write_string(&b, "</section>\n")
		case .Tool_Result:
			cls := "turn tool err" if t.is_error else "turn tool"
			fmt.sbprintf(&b, "<section class=\"%s\"><div class=\"role\">Tool Result: ", cls)
			html_escape_write(&b, t.tool_name)
			strings.write_string(&b, "</div><pre>")
			html_escape_write(&b, t.text)
			strings.write_string(&b, "</pre></section>\n")
		}
	}
	strings.write_string(&b, "</body></html>\n")
	return strings.to_string(b)
}

session_export_file :: proc(app: ^App, raw_path := "") -> (out_path: string, err_msg: string) {
	if len(app.turns) == 0 {
		return "", "cannot export an empty session"
	}
	sid := app.session_id if len(app.session_id) > 0 else session_generate_id(context.temp_allocator)
	target := strings.trim_space(raw_path)
	if len(target) == 0 {
		target = fmt.tprintf("mimir-session-%s.md", sid)
	}
	is_html := strings.has_suffix(strings.to_lower(target, context.temp_allocator), ".html") || strings.has_suffix(strings.to_lower(target, context.temp_allocator), ".htm")
	content := session_export_html(app, context.temp_allocator) if is_html else session_export_markdown(app, context.temp_allocator)
	dir := filepath.dir(target)
	if len(dir) > 0 && dir != "." {
		_ = os.make_directory_all(dir)
	}
	if werr := atomic_write_file(target, transmute([]byte)content, {.Read_User, .Write_User, .Read_Group, .Read_Other}); werr != nil {
		return "", fmt.aprintf("failed to export session to %s: %v", target, werr)
	}
	return strings.clone(target, context.temp_allocator), ""
}

print_restored_history :: proc(app: ^App) {
	if len(app.turns) == 0 {
		return
	}
	sid := app.session_id if len(app.session_id) > 0 else "session"
	if app.ui.is_tty {
		fmt.printf("\n%s── restored session %s (%d turns) ──%s\n", ANSI_MUTED, sid, len(app.turns), ANSI_RESET)
	} else {
		fmt.printf("--- restored session %s (%d turns) ---\n", sid, len(app.turns))
	}

	for t in app.turns {
		switch t.role {
		case .User:
			text := strings.trim_space(t.text)
			if len(text) == 0 {
				continue
			}
			if app.ui.is_tty {
				fmt.printf("\n%s%syou>%s %s\n", ANSI_CYAN, ANSI_BOLD, ANSI_RESET, text)
			} else {
				fmt.printf("\nyou> %s\n", text)
			}
		case .Assistant:
			think := strings.trim_space(t.thinking)
			text := strings.trim_space(t.text)
			if len(think) == 0 && len(text) == 0 && len(t.tool_calls) == 0 {
				continue
			}
			if len(think) > 0 {
				tlines := strings.count(think, "\n") + 1
				if app.ui.is_tty {
					fmt.printf("%s╭─ thinking (%d line%s)%s\n", ANSI_MUTED, tlines, "s" if tlines != 1 else "", ANSI_RESET)
				} else {
					fmt.printf("[thinking: %d lines]\n", tlines)
				}
			}
			if len(text) > 0 {
				if app.ui.is_tty {
					rendered := ui_render_markdown_block(text, context.temp_allocator)
					fmt.printf("\n%s\n", rendered)
				} else {
					fmt.printf("\n%s\n", text)
				}
			}
			for tc in t.tool_calls {
				args_preview := strings.trim_space(tc.arguments)
				if len(args_preview) > 100 {
					args_preview = fmt.tprintf("%s…", args_preview[:100])
				}
				if app.ui.is_tty {
					fmt.printf("  %s⚙ %s%s %s%s%s\n", ANSI_YELLOW, tc.name, ANSI_RESET, ANSI_MUTED, args_preview, ANSI_RESET)
				} else {
					fmt.printf("  [tool] %s %s\n", tc.name, args_preview)
				}
			}
		case .Tool_Result:
			out_text := strings.trim_space(t.text)
			n_lines := strings.count(out_text, "\n") + 1 if len(out_text) > 0 else 0
			if app.ui.is_tty {
				if t.is_error {
					first_ln := out_text
					if nl := strings.index_byte(first_ln, '\n'); nl >= 0 {
						first_ln = first_ln[:nl]
					}
					if len(first_ln) > 100 {
						first_ln = fmt.tprintf("%s…", first_ln[:100])
					}
					fmt.printf("  %s✗ %s%s %s%s%s\n", ANSI_RED, t.tool_name, ANSI_RESET, ANSI_MUTED, first_ln, ANSI_RESET)
				} else {
					fmt.printf("  %s✓ %s%s %s(%d line%s)%s\n", ANSI_GREEN, t.tool_name, ANSI_RESET, ANSI_MUTED, n_lines, "s" if n_lines != 1 else "", ANSI_RESET)
				}
			} else {
				status := "err" if t.is_error else "ok"
				fmt.printf("  [%s] %s (%d lines)\n", status, t.tool_name, n_lines)
			}
		}
	}

	if app.ui.is_tty {
		fmt.printf("\n%s── end of restored session ──%s\n\n", ANSI_MUTED, ANSI_RESET)
	} else {
		fmt.println("\n--- end of restored session ---")
	}
}
