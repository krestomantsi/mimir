package mimir

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"

terminal_columns :: proc() -> int {
	return platform_terminal_columns()
}

terminal_size :: proc() -> (rows, cols: int) {
	return platform_terminal_size()
}

Slash_Command_Spec :: struct {
	name:      string,
	usage:     string,
	takes_arg: bool,
}

SLASH_COMMANDS :: [?]Slash_Command_Spec{
	{"/help", "/help", false},
	{"/model", "/model <id>", true},
	{"/think", "/think off|low|medium|high", true},
	{"/theme", "/theme [name]", true},
	{"/models", "/models", false},
	{"/sudo", "/sudo [ask|auto|off|nopasswd]", true},
	{"/notify", "/notify [auto|on|off|test]", true},
	{"/settings", "/settings", false},
	{"/save-settings", "/save-settings", false},
	{"/system-prompt", "/system-prompt", false},
	{"/login", "/login [copilot|gemini|sierra|ollama] [--enterprise <domain>] [--url <url>]", true},
	{"/provider", "/provider [copilot|gemini|sierra|ollama]", true},
	{"/sessions", "/sessions [query]", true},
	{"/save", "/save [id]", true},
	{"/restore", "/restore [id|#|last]", true},
	{"/fork", "/fork [turn#] [id]", true},
	{"/rewind", "/rewind [turn#]", true},
	{"/export", "/export [path.md|path.html]", true},
	{"/subagent", "/subagent [--worker|--worktree|--model <id>] <prompt>", true},
	{"/parallel", "/parallel [--model <id>|--worktree] <t1> ;; <t2>", true},
	{"/compact", "/compact [instructions|on|off]", true},
	{"/queue", "/queue [clear]", true},
	{"/clear", "/clear", false},
	{"/quit", "/quit", false},
}

THINK_LEVEL_OPTIONS :: [?]string{"off", "low", "medium", "high", "xhigh", "max"}

MAX_HISTORY_ENTRIES :: 500

Line_Editor :: struct {
	history:      [dynamic]string,
	history_path: string,
}

@(private = "file")
history_file_path :: proc(allocator := context.allocator) -> (path: string, ok: bool) {
	if cfg_dir, err := os.user_config_dir(context.temp_allocator); err == nil {
		joined, jerr := filepath.join({cfg_dir, "mimir", "history"}, allocator)
		return joined, jerr == nil
	}
	home, herr := os.user_home_dir(context.temp_allocator)
	if herr != nil {
		return "", false
	}
	joined, jerr := filepath.join({home, ".config", "mimir", "history"}, allocator)
	return joined, jerr == nil
}

line_editor_load_history_from :: proc(ed: ^Line_Editor, path: string) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) == 0 {
		return
	}
	text := string(data)
	for raw_line in strings.split_lines_iterator(&text) {
		line := strings.trim_right(raw_line, "\r")
		if len(line) == 0 {
			continue
		}
		// Unescape literal "\n" back to real newlines for multi-line history entries.
		unescaped, _ := strings.replace_all(line, "\\n", "\n", context.temp_allocator)
		unescaped, _ = strings.replace_all(unescaped, "\\\\", "\\", context.temp_allocator)
		if len(ed.history) > 0 && ed.history[len(ed.history) - 1] == unescaped {
			continue
		}
		append(&ed.history, strings.clone(unescaped, context.allocator))
	}
	if len(ed.history) > MAX_HISTORY_ENTRIES {
		drop := len(ed.history) - MAX_HISTORY_ENTRIES
		for i := 0; i < drop; i += 1 {
			delete(ed.history[i])
		}
		copy(ed.history[:], ed.history[drop:])
		resize(&ed.history, MAX_HISTORY_ENTRIES)
	}
}

line_editor_save_history_to :: proc(ed: ^Line_Editor, path: string) {
	if len(path) == 0 {
		return
	}
	dir := filepath.dir(path)
	if len(dir) > 0 && dir != "." {
		_ = os.make_directory_all(dir)
	}
	start := 0
	if len(ed.history) > MAX_HISTORY_ENTRIES {
		start = len(ed.history) - MAX_HISTORY_ENTRIES
	}
	b := strings.builder_make(context.temp_allocator)
	for i := start; i < len(ed.history); i += 1 {
		esc, _ := strings.replace_all(ed.history[i], "\\", "\\\\", context.temp_allocator)
		esc, _ = strings.replace_all(esc, "\n", "\\n", context.temp_allocator)
		strings.write_string(&b, esc)
		strings.write_byte(&b, '\n')
	}
	_ = atomic_write_file(path, transmute([]byte)strings.to_string(b), {.Read_User, .Write_User})
}

line_editor_init :: proc(ed: ^Line_Editor) {
	ed.history = make([dynamic]string, 0, 64, context.allocator)
	if hpath, ok := history_file_path(context.allocator); ok {
		ed.history_path = hpath
		line_editor_load_history_from(ed, hpath)
	}
}

line_editor_destroy :: proc(ed: ^Line_Editor) {
	if len(ed.history_path) > 0 {
		line_editor_save_history_to(ed, ed.history_path)
		delete(ed.history_path)
		ed.history_path = ""
	}
	for h in ed.history {
		delete(h)
	}
	delete(ed.history)
}

line_editor_push_history :: proc(ed: ^Line_Editor, line: string) {
	trimmed := strings.trim_space(line)
	if len(trimmed) == 0 {
		return
	}
	if len(ed.history) > 0 && ed.history[len(ed.history) - 1] == trimmed {
		return
	}
	if len(ed.history) >= MAX_HISTORY_ENTRIES {
		delete(ed.history[0])
		ordered_remove(&ed.history, 0)
	}
	append(&ed.history, strings.clone(trimmed, context.allocator))
	if len(ed.history_path) > 0 {
		line_editor_save_history_to(ed, ed.history_path)
	}
}

// 1-byte lookahead buffer so paste-continuation and burst-drain checks can inspect
// actual decoded bytes (via read_nonblock_byte) without being fooled by CRLF pairs
// or non-key console events (like key-up / focus events on Windows).
@(private = "file")
g_stdin_unget_has: bool
@(private = "file")
g_stdin_unget_byte: byte

@(private = "file")
stdin_unget :: proc(b: byte) {
	g_stdin_unget_byte = b
	g_stdin_unget_has = true
}

@(private = "file")
read_stdin_byte :: proc() -> (b: byte, ok: bool) {
	if g_stdin_unget_has {
		g_stdin_unget_has = false
		return g_stdin_unget_byte, true
	}
	return platform_read_byte_blocking()
}

@(private = "file")
read_stdin_byte_or_resize :: proc() -> (b: byte, ok: bool, resized: bool) {
	if g_stdin_unget_has {
		g_stdin_unget_has = false
		return g_stdin_unget_byte, true, false
	}
	return platform_read_byte_or_resize()
}

@(private = "file")
read_nonblock_byte :: proc(timeout_ms: int = 0) -> (b: byte, ok: bool) {
	if g_stdin_unget_has {
		g_stdin_unget_has = false
		return g_stdin_unget_byte, true
	}
	return platform_read_byte_nonblock(timeout_ms)
}

// Checks if another real input byte follows immediately after a newline (indicating
// an unbracketed multi-line paste rather than a normal Enter keypress).
// Consumes the '\n' partner of a CRLF pair before checking for further bytes.
@(private = "file")
newline_has_pasted_continuation :: proc(nl_byte: byte, timeout_ms: int = 15) -> bool {
	next_b, ok := read_nonblock_byte(timeout_ms)
	if !ok {
		return false
	}
	if nl_byte == '\r' && next_b == '\n' {
		after_b, ok2 := read_nonblock_byte(timeout_ms)
		if !ok2 {
			return false
		}
		stdin_unget(after_b)
		return true
	}
	stdin_unget(next_b)
	return true
}

@(private = "file")
common_prefix :: proc(items: []string) -> string {
	if len(items) == 0 {
		return ""
	}
	prefix := items[0]
	for item in items[1:] {
		n := min(len(prefix), len(item))
		i := 0
		for i < n && prefix[i] == item[i] {
			i += 1
		}
		prefix = prefix[:i]
		if len(prefix) == 0 {
			break
		}
	}
	return prefix
}

collect_completions :: proc(
	app: ^App,
	line: string,
	allocator: runtime.Allocator,
) -> (replace_start: int, candidates: []string, append_space: bool) {
	if !strings.has_prefix(line, "/") {
		return 0, nil, false
	}

	space_idx := strings.index_byte(line, ' ')
	if space_idx < 0 {
		// Completing the slash command name itself.
		matches := make([dynamic]string, 0, len(SLASH_COMMANDS), allocator)
		for spec in SLASH_COMMANDS {
			if strings.has_prefix(spec.name, line) {
				append(&matches, spec.name)
			}
		}
		return 0, matches[:], true
	}

	cmd_tok := line[:space_idx]
	// Find start of argument token (first non-space after command).
	arg_start := space_idx + 1
	for arg_start < len(line) && line[arg_start] == ' ' {
		arg_start += 1
	}
	prefix := line[arg_start:]
	// Only complete first argument.
	if strings.index_byte(prefix, ' ') >= 0 {
		return arg_start, nil, false
	}

	matches := make([dynamic]string, 0, 16, allocator)
	switch parse_slash_command(cmd_tok) {
	case .Think:
		for opt in THINK_LEVEL_OPTIONS {
			if strings.has_prefix(opt, prefix) {
				append(&matches, opt)
			}
		}
	case .Model:
		// Ensure models catalogue is cached if possible so Tab completes model IDs.
		if len(app.models) == 0 && auth_has_credentials(app.auth) {
			if models, _, err := copilot_fetch_models(app, context.allocator); len(err) == 0 {
				app.models = models
			}
		}
		for m in app.models {
			if !m.model_picker_enabled || m.policy.state == "disabled" {
				continue
			}
			if strings.has_prefix(m.id, prefix) {
				append(&matches, m.id)
			}
		}
	case .Restore, .Save:
		if strings.has_prefix("last", prefix) {
			append(&matches, "last")
		}
		sessions := session_list(allocator)
		for s in sessions {
			if strings.has_prefix(s.id, prefix) {
				append(&matches, s.id)
			}
		}
	case .Compact:
		for opt in ([?]string{"on", "off"}) {
			if strings.has_prefix(opt, prefix) {
				append(&matches, opt)
			}
		}
	case .Sudo:
		for opt in ([?]string{"ask", "auto", "off", "nopasswd"}) {
			if strings.has_prefix(opt, prefix) {
				append(&matches, opt)
			}
		}
	case .Notify:
		for opt in ([?]string{"auto", "on", "off", "test"}) {
			if strings.has_prefix(opt, prefix) {
				append(&matches, opt)
			}
		}
	case .Queue:
		for opt in ([?]string{"clear", "pop"}) {
			if strings.has_prefix(opt, prefix) {
				append(&matches, opt)
			}
		}
	case .Login:
		for opt in ([?]string{"copilot", "gemini", "sierra", "ollama"}) {
			if strings.has_prefix(opt, prefix) {
				append(&matches, opt)
			}
		}
	case .Provider:
		for opt in ([?]string{"copilot", "gemini", "sierra", "ollama"}) {
			if strings.has_prefix(opt, prefix) {
				append(&matches, opt)
			}
		}
	case .Subagent:
		for opt in ([?]string{"--worker", "--explore", "--worktree", "--model", "--max-turns", "--label"}) {
			if strings.has_prefix(opt, prefix) {
				append(&matches, opt)
			}
		}
	case .Parallel:
		for opt in ([?]string{"--worker", "--explore", "--worktree", "--model", "--max-turns"}) {
			if strings.has_prefix(opt, prefix) {
				append(&matches, opt)
			}
		}
	case .Fork, .Rewind:
		u_indices := session_user_turn_indices(app, context.temp_allocator)
		for _, idx in u_indices {
			num := fmt.aprintf("%d", idx + 1, allocator = allocator)
			if strings.has_prefix(num, prefix) {
				append(&matches, num)
			}
		}
	case .Export:
		for opt in ([?]string{"session.md", "session.html"}) {
			if strings.has_prefix(opt, prefix) {
				append(&matches, opt)
			}
		}
	case .Theme:
		for t in THEMES {
			if strings.has_prefix(t.name, prefix) {
				append(&matches, t.name)
			}
		}
	case .None, .Help, .Models, .Settings, .Save_Settings, .System_Prompt, .Sessions, .Clear, .Quit:
	}

	return arg_start, matches[:], false
}

@(private = "file")
command_takes_arg :: proc(cmd: string) -> bool {
	for spec in SLASH_COMMANDS {
		if spec.name == cmd {
			return spec.takes_arg
		}
	}
	return false
}

@(private = "file")
utf8_prev_char_start :: proc(buf: []byte, pos: int) -> int {
	if pos <= 0 {
		return 0
	}
	i := pos - 1
	for i > 0 && (buf[i] & 0xC0) == 0x80 {
		i -= 1
	}
	return i
}

@(private = "file")
utf8_next_char_end :: proc(buf: []byte, pos: int) -> int {
	if pos >= len(buf) {
		return len(buf)
	}
	_, w := utf8.decode_rune(buf[pos:])
	if w <= 0 {
		return pos + 1
	}
	return min(pos + w, len(buf))
}

utf8_rune_count :: proc(buf: []byte) -> int {
	return utf8.rune_count(buf)
}

@(private = "file")
Editor_Render_State :: struct {
	cursor_row: int, // 0-indexed visual row of cursor relative to prompt start row
	total_rows: int, // total visual rows currently rendered (including prompt/buffer and optional hint)
	last_cols:  int, // terminal column count used for the previous render
}

@(private = "file")
bracketed_paste_enable :: proc() {
	fmt.print("\x1b[?2004h")
	_ = os.flush(os.stdout)
}

@(private = "file")
bracketed_paste_disable :: proc() {
	fmt.print("\x1b[?2004l")
	_ = os.flush(os.stdout)
}

// Compute visual (row, col) position after rendering a buffer with prompt_len prefix
// and explicit '\n' line breaks (with optional cont_len continuation prefix), wrapping at `cols`.
measure_multiline_layout :: proc(
	buf: []byte,
	cursor: int,
	prompt_len: int,
	cols: int,
	cont_len: int = 0,
) -> (end_row, end_col, cursor_row, cursor_col: int, end_pending_wrap: bool) {
	row := 0
	col := prompt_len
	if col >= cols {
		row += col / cols
		col = col % cols
	}
	cursor_row = row
	cursor_col = col
	pending_wrap := false

	i := 0
	for i < len(buf) {
		if i == cursor {
			cursor_row = row
			cursor_col = col
			if pending_wrap {
				cursor_row += 1
				cursor_col = 0
			}
		}
		b := buf[i]
		if b == '\n' {
			row += 1
			col = cont_len
			if col >= cols {
				row += col / cols
				col = col % cols
			}
			pending_wrap = false
			i += 1
			continue
		}
		if b == '\r' {
			i += 1
			continue
		}
		_, w := utf8.decode_rune(buf[i:])
		if w <= 0 {
			w = 1
		}
		cell_w := 4 if b == '\t' else 1
		for _ in 0 ..< cell_w {
			if pending_wrap {
				row += 1
				col = 0
				pending_wrap = false
			}
			col += 1
			if col >= cols {
				col = cols
				pending_wrap = true
			}
		}
		i += w
	}
	if cursor >= len(buf) {
		cursor_row = row
		cursor_col = col
		if pending_wrap {
			cursor_row += 1
			cursor_col = 0
		}
	}
	return row, col, cursor_row, cursor_col, pending_wrap
}

// Sanitize pasted text: normalize CRLF/CR to LF, expand tabs to spaces, strip control chars.
sanitize_pasted_bytes :: proc(raw: []byte, allocator := context.temp_allocator) -> []byte {
	out := make([dynamic]byte, 0, len(raw), allocator)
	i := 0
	for i < len(raw) {
		b := raw[i]
		switch b {
		case '\r':
			append(&out, '\n')
			if i + 1 < len(raw) && raw[i + 1] == '\n' {
				i += 1
			}
		case '\n':
			append(&out, '\n')
		case '\t':
			append(&out, ' ', ' ')
		case:
			if b >= 0x20 && b != 0x7F {
				append(&out, b)
			}
		}
		i += 1
	}
	return out[:]
}

@(private = "file")
write_styled_completion_hint :: proc(out: ^strings.Builder, hint: string) {
	// `hint` has the plain form: "  tok1 · tok2 · tok3  (+N more)"
	trimmed := strings.trim_prefix(hint, "  ")
	if len(trimmed) < len(hint) {
		strings.write_string(out, "  ")
	}
	more_suffix := ""
	if idx := strings.index(trimmed, "  (+"); idx >= 0 {
		more_suffix = trimmed[idx:]
		trimmed = trimmed[:idx]
	}
	parts := strings.split(trimmed, " · ", context.temp_allocator)
	for p, pi in parts {
		if pi > 0 {
			strings.write_string(out, ANSI_MUTED)
			strings.write_string(out, " · ")
			strings.write_string(out, ANSI_RESET)
		}
		strings.write_string(out, ANSI_SKY)
		strings.write_string(out, p)
		strings.write_string(out, ANSI_RESET)
	}
	if len(more_suffix) > 0 {
		strings.write_string(out, ANSI_MUTED)
		strings.write_string(out, more_suffix)
		strings.write_string(out, ANSI_RESET)
	}
}

@(private = "file")
render_editor_line :: proc(buf: []byte, cursor: int, hint: string, state: ^Editor_Render_State) {
	cols := max(terminal_columns(), 1)
	prompt_len :: 2 // "❯ "
	cont_len :: 2   // "┆ "
	end_row, _, cursor_row, cursor_col, pending_wrap := measure_multiline_layout(buf, cursor, prompt_len, cols, cont_len)

	out := strings.builder_make(context.temp_allocator)
	// Synchronized update + hide cursor during redraw to eliminate flicker.
	strings.write_string(&out, "\x1b[?2026h\x1b[?25l")

	// Move cursor back up to the prompt start row, column 0.
	// If the terminal width changed since the last render, modern terminals reflowed
	// the prompt to `cols`, so use the reflowed cursor_row instead of the stale count.
	move_up := cursor_row if (state.last_cols > 0 && state.last_cols != cols) else state.cursor_row
	if move_up > 0 {
		fmt.sbprintf(&out, "\x1b[%dA", move_up)
	}
	strings.write_string(&out, "\r")

	// Print prompt + buffer in bulk chunks, clearing each line's tail before '\n'
	// instead of wiping the whole area upfront with \x1b[J.
	fmt.sbprintf(&out, "%s%s❯%s ", ANSI_CYAN, ANSI_BOLD, ANSI_RESET)
	chunk_start := 0
	for i := 0; i < len(buf); i += 1 {
		b := buf[i]
		if b == '\r' || b == '\t' || b == '\n' {
			if i > chunk_start {
				strings.write_bytes(&out, buf[chunk_start:i])
			}
			if b == '\t' {
				strings.write_string(&out, "    ")
			} else if b == '\n' {
				fmt.sbprintf(&out, "\x1b[K\n%s┆ %s", ANSI_MUTED, ANSI_RESET)
			}
			chunk_start = i + 1
		}
	}
	if len(buf) > chunk_start {
		strings.write_bytes(&out, buf[chunk_start:])
	}

	buf_rows := end_row + 1

	if cursor >= len(buf) && pending_wrap {
		// Force terminal out of pending-wrap onto column 0 of the next row.
		strings.write_string(&out, " \b")
		end_row += 1
		buf_rows = end_row + 1
	}

	cur_phys_row := end_row
	total_rows := buf_rows

	if len(hint) > 0 {
		hint_cells := utf8_rune_count(transmute([]byte)hint)
		hint_rows := max((hint_cells + cols - 1) / cols, 1)
		strings.write_string(&out, "\x1b[K\n")
		write_styled_completion_hint(&out, hint)
		cur_phys_row = end_row + hint_rows
		total_rows = buf_rows + hint_rows
	}

	// Clear from end of new content to end of screen (handles both line tail and any
	// leftover rows from a previously taller buffer or dismissed completion hint).
	strings.write_string(&out, "\x1b[J")

	// Move from cur_phys_row up to cursor_row, then to 1-indexed column (cursor_col + 1).
	if cur_phys_row > cursor_row {
		fmt.sbprintf(&out, "\x1b[%dA", cur_phys_row - cursor_row)
	} else if cur_phys_row < cursor_row {
		fmt.sbprintf(&out, "\x1b[%dB", cursor_row - cur_phys_row)
	}
	fmt.sbprintf(&out, "\r\x1b[%dG", cursor_col + 1)
	strings.write_string(&out, "\x1b[?25h\x1b[?2026l")

	state.cursor_row = cursor_row
	state.total_rows = total_rows
	state.last_cols = cols
	fmt.print(strings.to_string(out))
	_ = os.flush(os.stdout)
}

@(private = "file")
finish_editor_render :: proc(buf: []byte, state: ^Editor_Render_State) {
	// Re-render without hint and move cursor to the bottom of the buffer before printing newline.
	render_editor_line(buf, len(buf), "", state)
	rows_below := max(state.total_rows - 1 - state.cursor_row, 0)
	if rows_below > 0 {
		fmt.printf("\x1b[%dB", rows_below)
	}
	fmt.println()
	state^ = {}
	_ = os.flush(os.stdout)
}

@(private = "file")
format_completion_hint :: proc(matches: []string, max_cols: int, allocator: runtime.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "  ")
	used := 2
	for m, i in matches {
		need := len(m) + (3 if i > 0 else 0)
		if used + need + 12 > max_cols && i > 0 {
			fmt.sbprintf(&b, "  (+%d more)", len(matches) - i)
			break
		}
		if i > 0 {
			strings.write_string(&b, " · ")
			used += 3
		}
		strings.write_string(&b, m)
		used += len(m)
	}
	return strings.to_string(b)
}

@(private = "file")
set_buf_from_string :: proc(buf: ^[dynamic]byte, cursor: ^int, s: string) {
	clear(buf)
	append(buf, ..transmute([]byte)s)
	cursor^ = len(buf)
}

// Reads a secret line (e.g. API key) from stdin. On a TTY, disables echo and prints '*'.
// Returns (secret, ok). ok == false on EOF or Ctrl-C.
read_secret_line :: proc(prompt: string, allocator := context.temp_allocator) -> (secret: string, ok: bool) {
	if os.is_tty(os.stdin) {
		fmt.print(prompt)
		_ = os.flush(os.stdout)
		orig_term, raw_ok := platform_raw_begin(keep_isig = false, nonblocking = false)
		if raw_ok {
			defer platform_raw_end(&orig_term)
			buf := make([dynamic]byte, 0, 128, context.temp_allocator)
			for {
				b, rok := read_stdin_byte()
				if !rok {
					fmt.println()
					return "", false
				}
				switch b {
				case '\r', '\n':
					fmt.println()
					return strings.clone(strings.trim_space(string(buf[:])), allocator), true
				case 3: // Ctrl-C
					fmt.println("^C")
					return "", false
				case 4: // Ctrl-D
					if len(buf) == 0 {
						fmt.println()
						return "", false
					}
				case 127, 8: // Backspace
					if len(buf) > 0 {
						pop(&buf)
						fmt.print("\b \b")
						_ = os.flush(os.stdout)
					}
				case 21: // Ctrl-U
					for len(buf) > 0 {
						pop(&buf)
						fmt.print("\b \b")
					}
					_ = os.flush(os.stdout)
				case 27: // Esc cancels on standalone Esc, or consume CSI escape sequence (e.g. bracketed paste/arrows)
					b1, ok1 := read_nonblock_byte(15)
					if !ok1 {
						fmt.println()
						return "", false
					}
					if b1 == '[' {
						for {
							bn, okn := read_stdin_byte()
							if !okn || (bn >= 0x40 && bn <= 0x7E) {
								break
							}
						}
					}
				case:
					if b >= 0x20 {
						append(&buf, b)
						fmt.print("*")
						_ = os.flush(os.stdout)
					}
				}
			}
		}
	}

	// Non-TTY / piped fallback.
	if os.is_tty(os.stderr) && !os.is_tty(os.stdin) {
		// Piped stdin: read one line without echoing prompt noise.
	} else {
		fmt.print(prompt)
		_ = os.flush(os.stdout)
	}
	buf := make([dynamic]byte, 0, 128, context.temp_allocator)
	tmp: [1]byte
	for {
		n, err := os.read(os.stdin, tmp[:])
		if n <= 0 || err != nil {
			if len(buf) == 0 {
				return "", false
			}
			break
		}
		if tmp[0] == '\n' {
			break
		}
		if tmp[0] != '\r' {
			append(&buf, tmp[0])
		}
	}
	return strings.clone(strings.trim_space(string(buf[:])), allocator), true
}

// Reads a yes/no confirmation from stdin (defaults to No on Enter, Esc, Ctrl-C, or EOF).
prompt_yes_no :: proc(prompt: string) -> bool {
	fmt.print(prompt)
	_ = os.flush(os.stdout)
	if os.is_tty(os.stdin) {
		orig_term, raw_ok := platform_raw_begin(keep_isig = false, nonblocking = false)
		if raw_ok {
			defer platform_raw_end(&orig_term)
			for {
				b, rok := read_stdin_byte()
				if !rok {
					fmt.println()
					return false
				}
				switch b {
				case 'y', 'Y':
					fmt.println("y")
					return true
				case 'n', 'N', '\r', '\n':
					fmt.println("n")
					return false
				case 3: // Ctrl-C
					fmt.println("^C")
					return false
				case 4, 27: // Ctrl-D / Esc
					fmt.println()
					return false
				}
			}
		}
	}
	buf: [16]byte
	n := 0
	tmp: [1]byte
	for {
		r, err := os.read(os.stdin, tmp[:])
		if r <= 0 || err != nil || tmp[0] == '\n' {
			break
		}
		if tmp[0] != '\r' && n < len(buf) {
			buf[n] = tmp[0]
			n += 1
		}
	}
	ans := strings.to_lower(strings.trim_space(string(buf[:n])), context.temp_allocator)
	return ans == "y" || ans == "yes"
}

// Reads a password into a caller-supplied buffer without echoing characters or trimming spaces.
// Caller is responsible for zeroing out_buf after use.
read_password_into :: proc(prompt: string, out_buf: []byte) -> (n: int, ok: bool) {
	if !os.is_tty(os.stdin) {
		return 0, false
	}
	fmt.print(prompt)
	_ = os.flush(os.stdout)
	orig_term, raw_ok := platform_raw_begin(keep_isig = false, nonblocking = false)
	if !raw_ok {
		return 0, false
	}
	defer platform_raw_end(&orig_term)

	for {
		b, rok := read_stdin_byte()
		if !rok {
			fmt.println()
			return 0, false
		}
		switch b {
		case '\r', '\n':
			fmt.println()
			return n, true
		case 3: // Ctrl-C
			fmt.println("^C")
			return 0, false
		case 4: // Ctrl-D
			if n == 0 {
				fmt.println()
				return 0, false
			}
		case 127, 8: // Backspace
			if n > 0 {
				n -= 1
				out_buf[n] = 0
			}
		case 21: // Ctrl-U
			for n > 0 {
				n -= 1
				out_buf[n] = 0
			}
		case 27: // Esc cancels on standalone Esc, or consume CSI sequence
			b1, ok1 := read_nonblock_byte(15)
			if !ok1 {
				fmt.println()
				return 0, false
			}
			if b1 == '[' {
				for {
					bn, okn := read_stdin_byte()
					if !okn || (bn >= 0x40 && bn <= 0x7E) {
						break
					}
				}
			}
		case:
			if b >= 0x20 && n < len(out_buf) {
				out_buf[n] = b
				n += 1
			}
		}
	}
}

// Reads a CSI parameter + final byte after "\x1b[" has already been consumed.
// Returns (param_str, final_byte, ok).
@(private = "file")
read_csi_sequence_blocking :: proc(buf: ^[16]byte) -> (params: string, final: byte, ok: bool) {
	n := 0
	for {
		b, rok := read_stdin_byte()
		if !rok {
			return "", 0, false
		}
		if b >= 0x40 && b <= 0x7E {
			return string(buf[:n]), b, true
		}
		if n < len(buf) {
			buf[n] = b
			n += 1
		}
	}
}

@(private = "file")
read_csi_sequence_nonblock :: proc(buf: ^[16]byte, timeout_ms: int) -> (params: string, final: byte, ok: bool) {
	n := 0
	for {
		b, rok := read_nonblock_byte(timeout_ms)
		if !rok {
			return "", 0, false
		}
		if b >= 0x40 && b <= 0x7E {
			return string(buf[:n]), b, true
		}
		if n < len(buf) {
			buf[n] = b
			n += 1
		}
	}
}

// Reads bytes until bracketed-paste end sequence ("\x1b[201~") and returns sanitized payload.
@(private = "file")
read_bracketed_paste_blocking :: proc(allocator := context.temp_allocator) -> []byte {
	END_SEQ :: "\x1b[201~"
	raw := make([dynamic]byte, 0, 512, context.temp_allocator)
	for {
		b, rok := read_stdin_byte()
		if !rok {
			break
		}
		append(&raw, b)
		if len(raw) >= len(END_SEQ) && string(raw[len(raw) - len(END_SEQ):]) == END_SEQ {
			resize(&raw, len(raw) - len(END_SEQ))
			break
		}
	}
	return sanitize_pasted_bytes(raw[:], allocator)
}

@(private = "file")
insert_bytes_at_cursor :: proc(buf: ^[dynamic]byte, cursor: ^int, data: []byte) {
	if len(data) == 0 {
		return
	}
	cur := clamp(cursor^, 0, len(buf))
	tail_len := len(buf) - cur
	if tail_len == 0 {
		append(buf, ..data)
		cursor^ = len(buf)
		return
	}
	tail := make([]byte, tail_len, context.temp_allocator)
	copy(tail, buf[cur:])
	resize(buf, cur)
	append(buf, ..data)
	new_cur := len(buf)
	append(buf, ..tail)
	cursor^ = new_cur
}

// Reads one line in raw mode with Tab completion, arrow-key editing, bracketed paste, and command history.
// Returns (line, ok). ok == false on EOF (Ctrl-D on empty line) or Ctrl-C abort-exit.
line_editor_read_line :: proc(app: ^App, ed: ^Line_Editor, allocator := context.temp_allocator) -> (line: string, ok: bool) {
	orig_term, raw_ok := platform_raw_begin(keep_isig = false, nonblocking = false)
	if !raw_ok {
		return "", false
	}
	bracketed_paste_enable()
	defer {
		bracketed_paste_disable()
		platform_raw_end(&orig_term)
	}

	buf := make([dynamic]byte, 0, 256, context.temp_allocator)
	cursor := 0
	sync.mutex_lock(&app.queue_mu)
	if len(app.queued_draft) > 0 {
		append(&buf, ..app.queued_draft[:])
		cursor = len(buf)
		clear(&app.queued_draft)
	}
	sync.mutex_unlock(&app.queue_mu)
	hist_idx := len(ed.history)
	saved_draft := ""
	hint := ""
	render_state: Editor_Render_State
	last_was_cr := false

	render_editor_line(buf[:], cursor, hint, &render_state)

	for {
		b, rok, resized := read_stdin_byte_or_resize()
		if resized {
			render_editor_line(buf[:], cursor, hint, &render_state)
			continue
		}
		if !rok {
			finish_editor_render(buf[:], &render_state)
			return "", false
		}

		// Collapse CRLF from unbracketed pastes so '\r' followed immediately by '\n' counts once.
		if b == '\n' && last_was_cr {
			last_was_cr = false
			continue
		}
		last_was_cr = false

		// Reset completion hint on any non-Tab key.
		if b != '\t' {
			hint = ""
		}

		switch b {
		case '\r', '\n':
			// Fallback for terminals without bracketed paste: if another actual byte
			// (beyond a CRLF partner '\n') is immediately buffered behind this newline,
			// treat it as an unbracketed multi-line paste rather than submitting early.
			if newline_has_pasted_continuation(b, 15) {
				inject_at(&buf, cursor, '\n')
				cursor += 1
				// Drain immediately available burst bytes so pasting large emails doesn't
				// trigger an O(N^2) terminal redraw per byte.
				burst := make([dynamic]byte, 0, 256, context.temp_allocator)
				for {
					nb, nok := read_nonblock_byte(0)
					if !nok {
						break
					}
					if nb == 27 {
						// Could be bracketed paste or escape sequence; leave minimal handling.
						if nb1, ok1 := read_nonblock_byte(5); ok1 && nb1 == '[' {
							csi_buf: [16]byte
							if params, final, ok_csi := read_csi_sequence_nonblock(&csi_buf, 5); ok_csi {
								if params == "200" && final == '~' {
									// Switch cleanly into bracketed paste mode.
									if len(burst) > 0 {
										clean := sanitize_pasted_bytes(burst[:], context.temp_allocator)
										insert_bytes_at_cursor(&buf, &cursor, clean)
										clear(&burst)
									}
									pasted := read_bracketed_paste_blocking(context.temp_allocator)
									insert_bytes_at_cursor(&buf, &cursor, pasted)
								}
							}
						}
						break
					}
					if nb == '\n' && last_was_cr {
						last_was_cr = false
						continue
					}
					last_was_cr = (nb == '\r')
					append(&burst, nb)
				}
				if len(burst) > 0 {
					clean := sanitize_pasted_bytes(burst[:], context.temp_allocator)
					insert_bytes_at_cursor(&buf, &cursor, clean)
				}
				render_editor_line(buf[:], cursor, hint, &render_state)
				continue
			}

			finish_editor_render(buf[:], &render_state)
			out := strings.clone(string(buf[:]), allocator)
			line_editor_push_history(ed, out)
			return out, true

		case 3: // Ctrl-C
			if len(buf) > 0 {
				// Clear hint and move to end before printing ^C
				render_editor_line(buf[:], len(buf), "", &render_state)
				fmt.print("^C\n")
				clear(&buf)
				cursor = 0
				hist_idx = len(ed.history)
				render_state = {}
				render_editor_line(buf[:], cursor, "", &render_state)
				continue
			}
			render_editor_line(buf[:], len(buf), "", &render_state)
			fmt.println("^C")
			return "", false

		case 4: // Ctrl-D
			if len(buf) == 0 {
				finish_editor_render(buf[:], &render_state)
				return "", false
			}
			if cursor < len(buf) {
				next := utf8_next_char_end(buf[:], cursor)
				remove_range(&buf, cursor, next)
				render_editor_line(buf[:], cursor, hint, &render_state)
			}

		case '\t': // Tab autocomplete
			cur_str := string(buf[:cursor])
			rep_start, matches, is_cmd := collect_completions(app, cur_str, context.temp_allocator)
			if len(matches) == 1 {
				m := matches[0]
				suffix := " " if (is_cmd && command_takes_arg(m)) else ""
				// Replace [rep_start : cursor] with m + suffix.
				tail := strings.clone(string(buf[cursor:]), context.temp_allocator)
				resize(&buf, rep_start)
				append(&buf, ..transmute([]byte)m)
				if len(suffix) > 0 && (len(tail) == 0 || tail[0] != ' ') {
					append(&buf, ' ')
				}
				new_cursor := len(buf)
				append(&buf, ..transmute([]byte)tail)
				cursor = new_cursor
				hint = ""
			} else if len(matches) > 1 {
				cp := common_prefix(matches)
				typed := cur_str[rep_start:]
				if len(cp) > len(typed) {
					tail := strings.clone(string(buf[cursor:]), context.temp_allocator)
					resize(&buf, rep_start)
					append(&buf, ..transmute([]byte)cp)
					new_cursor := len(buf)
					append(&buf, ..transmute([]byte)tail)
					cursor = new_cursor
				}
				hint = format_completion_hint(matches, terminal_columns(), context.temp_allocator)
			} else {
				hint = ""
			}
			render_editor_line(buf[:], cursor, hint, &render_state)

		case 127, 8: // Backspace / Ctrl-H
			if cursor > 0 {
				prev := utf8_prev_char_start(buf[:], cursor)
				remove_range(&buf, prev, cursor)
				cursor = prev
				render_editor_line(buf[:], cursor, hint, &render_state)
			}

		case 1: // Ctrl-A (Home)
			cursor = 0
			render_editor_line(buf[:], cursor, hint, &render_state)

		case 5: // Ctrl-E (End)
			cursor = len(buf)
			render_editor_line(buf[:], cursor, hint, &render_state)

		case 11: // Ctrl-K (kill to end of line)
			resize(&buf, cursor)
			render_editor_line(buf[:], cursor, hint, &render_state)

		case 21: // Ctrl-U (kill to start of line)
			if cursor > 0 {
				remove_range(&buf, 0, cursor)
				cursor = 0
				render_editor_line(buf[:], cursor, hint, &render_state)
			}

		case 23: // Ctrl-W (delete previous word)
			if cursor > 0 {
				p := cursor
				for p > 0 && buf[p - 1] == ' ' { p -= 1 }
				for p > 0 && buf[p - 1] != ' ' { p -= 1 }
				remove_range(&buf, p, cursor)
				cursor = p
				render_editor_line(buf[:], cursor, hint, &render_state)
			}

		case 27: // Escape sequence (arrows, Home/End, Delete, Bracketed Paste, Alt+Enter)
			b1, ok1 := read_nonblock_byte(15)
			if !ok1 { continue }
			if b1 == '\r' || b1 == '\n' {
				// Alt+Enter inserts a literal newline.
				inject_at(&buf, cursor, '\n')
				cursor += 1
				render_editor_line(buf[:], cursor, hint, &render_state)
				continue
			}
			if b1 == '[' {
				csi_buf: [16]byte
				params, final, ok_csi := read_csi_sequence_blocking(&csi_buf)
				if !ok_csi { continue }
				switch final {
				case 'A': // Up arrow -> older history
					if len(ed.history) > 0 && hist_idx > 0 {
						if hist_idx == len(ed.history) {
							saved_draft = strings.clone(string(buf[:]), context.temp_allocator)
						}
						hist_idx -= 1
						set_buf_from_string(&buf, &cursor, ed.history[hist_idx])
						render_editor_line(buf[:], cursor, hint, &render_state)
					}
				case 'B': // Down arrow -> newer history
					if hist_idx < len(ed.history) {
						hist_idx += 1
						if hist_idx == len(ed.history) {
							set_buf_from_string(&buf, &cursor, saved_draft)
						} else {
							set_buf_from_string(&buf, &cursor, ed.history[hist_idx])
						}
						render_editor_line(buf[:], cursor, hint, &render_state)
					}
				case 'C': // Right arrow
					if cursor < len(buf) {
						cursor = utf8_next_char_end(buf[:], cursor)
						render_editor_line(buf[:], cursor, hint, &render_state)
					}
				case 'D': // Left arrow
					if cursor > 0 {
						cursor = utf8_prev_char_start(buf[:], cursor)
						render_editor_line(buf[:], cursor, hint, &render_state)
					}
				case 'H': // Home
					cursor = 0
					render_editor_line(buf[:], cursor, hint, &render_state)
				case 'F': // End
					cursor = len(buf)
					render_editor_line(buf[:], cursor, hint, &render_state)
				case '~':
					switch params {
					case "200": // Bracketed paste start (\x1b[200~ ... \x1b[201~)
						pasted := read_bracketed_paste_blocking(context.temp_allocator)
						insert_bytes_at_cursor(&buf, &cursor, pasted)
						render_editor_line(buf[:], cursor, hint, &render_state)
					case "3": // Delete (\x1b[3~)
						if cursor < len(buf) {
							next := utf8_next_char_end(buf[:], cursor)
							remove_range(&buf, cursor, next)
							render_editor_line(buf[:], cursor, hint, &render_state)
						}
					case "1", "7": // Home
						cursor = 0
						render_editor_line(buf[:], cursor, hint, &render_state)
					case "4", "8": // End
						cursor = len(buf)
						render_editor_line(buf[:], cursor, hint, &render_state)
					}
				}
			}

		case:
			// Printable ASCII or UTF-8 bytes (>= 0x20).
			if b >= 0x20 {
				inject_at(&buf, cursor, b)
				cursor += 1
				// Coalesce any immediately buffered printable bytes (e.g. fast paste chunk)
				// so large pastes render smoothly in one pass.
				burst := make([dynamic]byte, 0, 128, context.temp_allocator)
				saw_burst_newline := false
				for {
					nb, nok := read_nonblock_byte(0)
					if !nok {
						break
					}
					if nb == '\n' && last_was_cr {
						last_was_cr = false
						continue
					}
					if nb == '\r' || nb == '\n' {
						// Unbracketed multi-line paste: keep newlines inside the single prompt
						// while more bytes follow, or if we already absorbed an earlier newline
						// in this paste burst (so a trailing newline at the end of a pasted email
						// doesn't auto-submit before the user presses Enter).
						if newline_has_pasted_continuation(nb, 15) {
							saw_burst_newline = true
							append(&burst, '\n')
							continue
						}
						last_was_cr = false
						if saw_burst_newline {
							append(&burst, '\n')
							break
						}
						if len(burst) > 0 {
							clean := sanitize_pasted_bytes(burst[:], context.temp_allocator)
							insert_bytes_at_cursor(&buf, &cursor, clean)
							clear(&burst)
						}
						finish_editor_render(buf[:], &render_state)
						out := strings.clone(string(buf[:]), allocator)
						line_editor_push_history(ed, out)
						return out, true
					}
					last_was_cr = false
					if nb == 27 {
						if len(burst) > 0 {
							clean := sanitize_pasted_bytes(burst[:], context.temp_allocator)
							insert_bytes_at_cursor(&buf, &cursor, clean)
							clear(&burst)
						}
						if nb1, ok1 := read_nonblock_byte(5); ok1 && nb1 == '[' {
							csi_buf: [16]byte
							if params, final, ok_csi := read_csi_sequence_nonblock(&csi_buf, 5); ok_csi {
								if params == "200" && final == '~' {
									pasted := read_bracketed_paste_blocking(context.temp_allocator)
									insert_bytes_at_cursor(&buf, &cursor, pasted)
								}
							}
						}
						break
					}
					if nb >= 0x20 && nb != 0x7F {
						append(&burst, nb)
					} else {
						// Preserve control keys (e.g. Tab, Backspace, Ctrl-C) for the main loop.
						stdin_unget(nb)
						break
					}
				}
				if len(burst) > 0 {
					clean := sanitize_pasted_bytes(burst[:], context.temp_allocator)
					insert_bytes_at_cursor(&buf, &cursor, clean)
				}
				render_editor_line(buf[:], cursor, hint, &render_state)
			}
		}
	}
}

// --- Live input & message queue capture while the agent is working ---
//
// While a task runs in a TTY, we reserve the bottom 2 rows of the terminal as a
// pinned live input footer (using a DECSTBM scroll region on rows 1..H-2 so streaming
// text and tool output scroll cleanly above it) and run a dedicated background reader
// thread on stdin. Users can type, edit (arrows/Home/End/Backspace/Delete/Ctrl-U/W/K),
// see what they are typing in real time, press Enter to queue follow-up prompts, or
// press Escape to drop the last queued message.

Task_Input_Capture :: struct {
	active:          bool,
	orig_term:       Platform_Term_State,
	stop:            bool,
	reader:          ^thread.Thread,
	app:             ^App,
	cursor:          int,  // byte offset inside app.queued_draft
	in_paste:        bool, // true while inside \x1b[200~ ... \x1b[201~ bracketed paste
	paste_last_cr:   bool, // collapse CRLF inside paste
	paste_end_match: int,  // matched prefix length of "\x1b[201~"
}

@(private = "file")
task_footer_begin :: proc(app: ^App) {
	if !platform_supports_footer() {
		return
	}
	// Zellij discards lines scrolled off the top of a partial-screen DECSTBM region
	// instead of pushing them to scrollback, which breaks Zellij scroll mode.
	if app.ui.term_env.in_zellij {
		return
	}
	_ = platform_consume_resize()
	rows, cols := terminal_size()
	if rows < 6 || cols < 20 {
		return
	}
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	app.ui.footer_active = true
	app.ui.footer_suspended = false
	app.ui.footer_rows = rows
	app.ui.footer_cols = cols
	// Reserve 2 bottom rows via DECSTBM scroll region (1..H-2).
	// Note: setting DECSTBM moves cursor to (1,1) on VT100 terminals, so we scroll 2 lines
	// to ensure room, save cursor, set scroll region, then restore cursor cleanly.
	fmt.print("\n\n\x1b[2A")
	fmt.print("\x1b7") // DECSC save cursor in scrolling region
	fmt.printf("\x1b[1;%dr", rows - 2)
	fmt.print("\x1b8") // DECRC restore cursor
	ui_render_task_footer_locked(app)
	_ = os.flush(os.stdout)
}

@(private = "file")
task_footer_end :: proc(app: ^App) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	if !app.ui.footer_active {
		return
	}
	old_rows := app.ui.footer_rows
	cur_rows, _ := terminal_size()
	// Save cursor, clear footer rows (current and any stale rows still in viewport),
	// reset scroll region to full screen, restore cursor.
	out := strings.builder_make(context.temp_allocator)
	strings.write_string(&out, "\x1b[?2026h\x1b[?25l\x1b7")
	if !app.ui.footer_suspended {
		if cur_rows >= 2 {
			fmt.sbprintf(&out, "\x1b[%d;1H\x1b[2K\x1b[%d;1H\x1b[2K", cur_rows - 1, cur_rows)
		}
		if old_rows != cur_rows && old_rows >= 2 {
			for r in ([2]int{old_rows - 1, old_rows}) {
				if r >= 1 && r <= cur_rows && r != cur_rows - 1 && r != cur_rows {
					fmt.sbprintf(&out, "\x1b[%d;1H\x1b[2K", r)
				}
			}
		}
	}
	strings.write_string(&out, "\x1b[r\x1b8\x1b[?25h\x1b[?2026l")
	fmt.print(strings.to_string(out))
	app.ui.footer_active = false
	app.ui.footer_suspended = false
	if len(app.ui.footer_last_frame) > 0 {
		delete(app.ui.footer_last_frame, context.allocator)
		app.ui.footer_last_frame = ""
	}
	_ = os.flush(os.stdout)
}

@(private = "file")
task_input_reader_proc :: proc(t: ^thread.Thread) {
	app := (^App)(t.data)
	last_timer_refresh := time.tick_now()
	for !sync.atomic_load(&app.task_capture.stop) {
		if !platform_poll_stdin(25) {
			if platform_has_resize() || time.tick_since(last_timer_refresh) >= 100 * time.Millisecond {
				last_timer_refresh = time.tick_now()
				if !sync.atomic_load(&app.task_capture.stop) {
					ui_refresh_task_footer(app, skip_if_unchanged = true)
					free_all(context.temp_allocator)
				}
			}
			continue
		}
		if sync.atomic_load(&app.task_capture.stop) {
			break
		}
		task_input_drain_stdin(app)
		if platform_has_resize() {
			ui_refresh_task_footer(app, skip_if_unchanged = false)
		}
		last_timer_refresh = time.tick_now()
		free_all(context.temp_allocator)
	}
}

task_input_begin :: proc(app: ^App) -> Task_Input_Capture {
	cap: Task_Input_Capture
	if !app.ui.is_tty || !platform_is_stdin_tty() {
		return cap
	}
	orig_term, ok := platform_raw_begin(keep_isig = true, nonblocking = true)
	if !ok {
		return cap
	}
	bracketed_paste_enable()
	cap.orig_term = orig_term
	cap.active = true
	cap.app = app
	sync.mutex_lock(&app.queue_mu)
	cap.cursor = len(app.queued_draft)
	sync.mutex_unlock(&app.queue_mu)
	return cap
}

task_input_start :: proc(app: ^App) {
	app.task_capture = task_input_begin(app)
	if !app.task_capture.active {
		return
	}
	task_footer_begin(app)
	sync.atomic_store(&app.task_capture.stop, false)
	if th := thread.create(task_input_reader_proc); th != nil {
		th.data = rawptr(app)
		app.task_capture.reader = th
		thread.start(th)
	}
}

task_input_end :: proc(cap: ^Task_Input_Capture) {
	if !cap.active {
		return
	}
	sync.atomic_store(&cap.stop, true)
	if cap.reader != nil {
		thread.join(cap.reader)
		thread.destroy(cap.reader)
		cap.reader = nil
	}
	if cap.app != nil {
		task_footer_end(cap.app)
		ui_inline_draft_clear(cap.app)
	}
	bracketed_paste_disable()
	platform_raw_end(&cap.orig_term)
	cap.active = false
}

app_enqueue_message :: proc(app: ^App, msg: string) -> int {
	trimmed := strings.trim_space(msg)
	if len(trimmed) == 0 {
		return 0
	}
	sync.mutex_lock(&app.queue_mu)
	defer sync.mutex_unlock(&app.queue_mu)
	append(&app.queued_messages, strings.clone(trimmed, context.allocator))
	return len(app.queued_messages)
}

app_pop_queued_message :: proc(app: ^App, allocator := context.temp_allocator) -> (msg: string, ok: bool) {
	sync.mutex_lock(&app.queue_mu)
	defer sync.mutex_unlock(&app.queue_mu)
	if len(app.queued_messages) == 0 {
		return "", false
	}
	first := app.queued_messages[0]
	ordered_remove(&app.queued_messages, 0)
	out := strings.clone(first, allocator)
	delete(first)
	return out, true
}

app_pop_last_queued_message :: proc(app: ^App, allocator := context.temp_allocator) -> (msg: string, ok: bool) {
	sync.mutex_lock(&app.queue_mu)
	defer sync.mutex_unlock(&app.queue_mu)
	if len(app.queued_messages) == 0 {
		return "", false
	}
	last := pop(&app.queued_messages)
	out := strings.clone(last, allocator)
	delete(last)
	return out, true
}

app_queued_count :: proc(app: ^App) -> int {
	sync.mutex_lock(&app.queue_mu)
	defer sync.mutex_unlock(&app.queue_mu)
	return len(app.queued_messages)
}

app_clear_queued_messages :: proc(app: ^App) -> int {
	sync.mutex_lock(&app.queue_mu)
	defer sync.mutex_unlock(&app.queue_mu)
	n := len(app.queued_messages)
	for m in app.queued_messages {
		delete(m)
	}
	clear(&app.queued_messages)
	return n
}

// Drain available stdin bytes, updating queued_draft / queued_messages and redrawing the live footer.
task_input_drain_stdin :: proc(app: ^App) {
	if !app.ui.is_tty || !app.task_capture.active {
		return
	}
	paste_end := "\x1b[201~"
	dirty := false
	for {
		b, ok := read_nonblock_byte(0)
		if !ok {
			break
		}
		dirty = true
		sync.mutex_lock(&app.queue_mu)
		cur := clamp(app.task_capture.cursor, 0, len(app.queued_draft))

		// Inside bracketed paste (\x1b[200~ ... \x1b[201~): keep all pasted lines in
		// the single draft buffer instead of splitting each newline into a queued message.
		if app.task_capture.in_paste {
			if b == paste_end[app.task_capture.paste_end_match] {
				app.task_capture.paste_end_match += 1
				if app.task_capture.paste_end_match == len(paste_end) {
					app.task_capture.in_paste = false
					app.task_capture.paste_end_match = 0
					app.task_capture.paste_last_cr = false
				}
				app.task_capture.cursor = cur
				sync.mutex_unlock(&app.queue_mu)
				continue
			}
			// Flush any partial prefix of paste_end that turned out not to be the end marker.
			if app.task_capture.paste_end_match > 0 {
				prefix := transmute([]byte)paste_end[:app.task_capture.paste_end_match]
				clean_p := sanitize_pasted_bytes(prefix, context.temp_allocator)
				insert_bytes_at_cursor(&app.queued_draft, &cur, clean_p)
				app.task_capture.paste_end_match = 0
				if b == paste_end[0] {
					app.task_capture.paste_end_match = 1
					app.task_capture.cursor = cur
					sync.mutex_unlock(&app.queue_mu)
					continue
				}
			}
			if b == '\n' && app.task_capture.paste_last_cr {
				app.task_capture.paste_last_cr = false
			} else if b == '\r' {
				app.task_capture.paste_last_cr = true
				inject_at(&app.queued_draft, cur, '\n')
				cur += 1
			} else if b == '\n' {
				app.task_capture.paste_last_cr = false
				inject_at(&app.queued_draft, cur, '\n')
				cur += 1
			} else if b == '\t' {
				app.task_capture.paste_last_cr = false
				insert_bytes_at_cursor(&app.queued_draft, &cur, []byte{' ', ' '})
			} else if b >= 0x20 && b != 0x7F {
				app.task_capture.paste_last_cr = false
				inject_at(&app.queued_draft, cur, b)
				cur += 1
			}
			app.task_capture.cursor = cur
			sync.mutex_unlock(&app.queue_mu)
			continue
		}

		// Collapse trailing '\n' of a CRLF pair from unbracketed paste.
		if b == '\n' && app.task_capture.paste_last_cr {
			app.task_capture.paste_last_cr = false
			app.task_capture.cursor = cur
			sync.mutex_unlock(&app.queue_mu)
			continue
		}
		app.task_capture.paste_last_cr = false

		switch b {
		case '\r', '\n':
			// Unbracketed multi-line paste fallback: if another actual byte (beyond a
			// CRLF partner '\n') is immediately pending behind this newline, treat it as
			// an embedded newline in the draft rather than splitting into multiple queues.
			if newline_has_pasted_continuation(b, 15) {
				inject_at(&app.queued_draft, cur, '\n')
				cur += 1
				saw_burst_nl := true
				for {
					nb, nok := read_nonblock_byte(0)
					if !nok {
						break
					}
					if nb == '\n' && app.task_capture.paste_last_cr {
						app.task_capture.paste_last_cr = false
						continue
					}
					if nb == '\r' || nb == '\n' {
						if newline_has_pasted_continuation(nb, 15) {
							saw_burst_nl = true
							inject_at(&app.queued_draft, cur, '\n')
							cur += 1
							continue
						}
						app.task_capture.paste_last_cr = false
						if saw_burst_nl {
							inject_at(&app.queued_draft, cur, '\n')
							cur += 1
						}
						break
					}
					app.task_capture.paste_last_cr = false
					if nb == '\t' {
						insert_bytes_at_cursor(&app.queued_draft, &cur, []byte{' ', ' '})
					} else if nb >= 0x20 && nb != 0x7F {
						inject_at(&app.queued_draft, cur, nb)
						cur += 1
					} else {
						stdin_unget(nb)
						break
					}
				}
			} else if len(app.queued_draft) > 0 {
				msg := strings.trim_space(string(app.queued_draft[:]))
				if len(msg) > 0 {
					cloned := strings.clone(msg, context.allocator)
					append(&app.queued_messages, cloned)
					qlen := len(app.queued_messages)
					clear(&app.queued_draft)
					cur = 0
					app.task_capture.cursor = cur
					sync.mutex_unlock(&app.queue_mu)
					if !app.ui.footer_active {
						ui_queue_notice(app, cloned, qlen)
					}
					continue
				}
				clear(&app.queued_draft)
				cur = 0
			}
		case 127, 8: // Backspace
			if cur > 0 {
				prev := utf8_prev_char_start(app.queued_draft[:], cur)
				remove_range(&app.queued_draft, prev, cur)
				cur = prev
			}
		case 1: // Ctrl-A
			cur = 0
		case 5: // Ctrl-E
			cur = len(app.queued_draft)
		case 11: // Ctrl-K
			resize(&app.queued_draft, cur)
		case 21: // Ctrl-U clear draft
			clear(&app.queued_draft)
			cur = 0
		case 23: // Ctrl-W delete previous word
			if cur > 0 {
				p := cur
				for p > 0 && app.queued_draft[p - 1] == ' ' { p -= 1 }
				for p > 0 && app.queued_draft[p - 1] != ' ' { p -= 1 }
				remove_range(&app.queued_draft, p, cur)
				cur = p
			}
		case 27: // Escape or CSI arrow/edit/bracketed-paste sequence
			if b1, ok1 := read_nonblock_byte(10); ok1 {
				if b1 == '\r' || b1 == '\n' {
					inject_at(&app.queued_draft, cur, '\n')
					cur += 1
				} else if b1 == '[' {
					csi_buf: [16]byte
					if params, final, ok_csi := read_csi_sequence_nonblock(&csi_buf, 10); ok_csi {
						switch final {
						case 'C': // Right
							if cur < len(app.queued_draft) {
								cur = utf8_next_char_end(app.queued_draft[:], cur)
							}
						case 'D': // Left
							if cur > 0 {
								cur = utf8_prev_char_start(app.queued_draft[:], cur)
							}
						case 'H': // Home
							cur = 0
						case 'F': // End
							cur = len(app.queued_draft)
						case 'A': // Up arrow: if draft empty, recall last queued message into draft for editing!
							if len(app.queued_draft) == 0 && len(app.queued_messages) > 0 {
								last := pop(&app.queued_messages)
								append(&app.queued_draft, ..transmute([]byte)last)
								delete(last)
								cur = len(app.queued_draft)
							}
						case '~':
							switch params {
							case "200": // Bracketed paste start (\x1b[200~)
								app.task_capture.in_paste = true
								app.task_capture.paste_end_match = 0
								app.task_capture.paste_last_cr = false
							case "3": // Delete (\x1b[3~)
								if cur < len(app.queued_draft) {
									next := utf8_next_char_end(app.queued_draft[:], cur)
									remove_range(&app.queued_draft, cur, next)
								}
							case "1", "7":
								cur = 0
							case "4", "8":
								cur = len(app.queued_draft)
							}
						}
					}
				}
			} else {
				// Bare Escape: if draft non-empty clear draft, else pop last queued message into draft.
				if len(app.queued_draft) > 0 {
					clear(&app.queued_draft)
					cur = 0
				} else if len(app.queued_messages) > 0 {
					last := pop(&app.queued_messages)
					append(&app.queued_draft, ..transmute([]byte)last)
					delete(last)
					cur = len(app.queued_draft)
				}
			}
		case '\t':
			insert_bytes_at_cursor(&app.queued_draft, &cur, []byte{' ', ' '})
		case:
			if b >= 0x20 && b != 0x7F {
				inject_at(&app.queued_draft, cur, b)
				cur += 1
			}
		}
		app.task_capture.cursor = cur
		sync.mutex_unlock(&app.queue_mu)
	}
	if dirty {
		ui_refresh_task_footer(app)
	}
}

// Kept as a lightweight hook called from streaming progress / tool loop;
// when the background reader thread is active it handles input asynchronously,
// and this also refreshes the footer if terminal size changed.
task_input_poll :: proc(app: ^App) {
	if !app.ui.is_tty || !app.task_capture.active {
		return
	}
	if app.task_capture.reader == nil {
		task_input_drain_stdin(app)
	}
}

