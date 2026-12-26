package mimir

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:terminal"
import "core:time"
import "core:unicode/utf8"

ANSI_RESET     :: "\x1b[0m"
ANSI_DIM       :: "\x1b[2m"
ANSI_ITALIC    :: "\x1b[3m"
ANSI_BOLD      :: "\x1b[1m"
ANSI_UNDERLINE :: "\x1b[4m"
ANSI_STRIKE    :: "\x1b[9m"
ANSI_CLR_LN    :: "\x1b[2K\r"

ANSI_DEFAULT_CYAN    :: "\x1b[36m"
ANSI_DEFAULT_BLUE    :: "\x1b[34m"
ANSI_DEFAULT_MAGENTA :: "\x1b[35m"
ANSI_DEFAULT_GREEN   :: "\x1b[32m"
ANSI_DEFAULT_YELLOW  :: "\x1b[33m"
ANSI_DEFAULT_RED     :: "\x1b[31m"
ANSI_DEFAULT_ORANGE  :: "\x1b[38;5;215m"
ANSI_DEFAULT_PURPLE  :: "\x1b[38;5;141m"
ANSI_DEFAULT_SKY     :: "\x1b[38;5;117m"
ANSI_DEFAULT_BG_DARK :: "\x1b[48;5;236m"
ANSI_DEFAULT_BG_CODE :: "\x1b[48;5;237m"
ANSI_DEFAULT_FG_GRAY :: "\x1b[38;5;250m"
ANSI_DEFAULT_MUTED   :: "\x1b[2m"

ANSI_CYAN:    string = ANSI_DEFAULT_CYAN
ANSI_BLUE:    string = ANSI_DEFAULT_BLUE
ANSI_MAGENTA: string = ANSI_DEFAULT_MAGENTA
ANSI_GREEN:   string = ANSI_DEFAULT_GREEN
ANSI_YELLOW:  string = ANSI_DEFAULT_YELLOW
ANSI_RED:     string = ANSI_DEFAULT_RED
ANSI_ORANGE:  string = ANSI_DEFAULT_ORANGE
ANSI_PURPLE:  string = ANSI_DEFAULT_PURPLE
ANSI_SKY:     string = ANSI_DEFAULT_SKY
ANSI_BG_DARK: string = ANSI_DEFAULT_BG_DARK
ANSI_BG_CODE: string = ANSI_DEFAULT_BG_CODE
ANSI_FG_GRAY: string = ANSI_DEFAULT_FG_GRAY
ANSI_MUTED:   string = ANSI_DEFAULT_MUTED

// Blinking block cursor drawn while streaming / waiting for tokens.
UI_CURSOR_GLYPH :: "▌"

UI_SPINNER_FRAMES :: [?]string{"⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"}

UI_Phase :: enum {
	Idle,
	Waiting,
	Thinking,
	Text,
}

UI_State :: struct {
	mu:                sync.Mutex,
	is_tty:            bool,
	term_env:          Term_Env,
	phase:             UI_Phase,
	cursor_drawn:      bool,
	cursor_on:         bool,
	last_blink_ns:     i64,
	wait_start_tick:   time.Tick,
	footer_active:           bool,
	footer_suspended:        bool,
	footer_rows:             int,
	footer_cols:             int,
	footer_last_frame:       string,
	inline_draft_shown:      bool,
	inline_draft_last_frame: string,
	thinking_col:            int,
	task_running:            bool,
	task_start_tick:   time.Tick,
	active_tool:       string,
	live_tool_shown:   bool,
	md_line_buf:           strings.Builder,
	md_in_code:            bool,
	md_code_lang:          string,
	md_table_rows:         [dynamic]string,
	md_table_status_shown: bool,
	md_in_math:            bool,
	md_math_delim:         string,
	md_math_indent:        string,
	md_math_lines:         [dynamic]string,
	md_math_status_shown:  bool,
}

ui_init :: proc() -> UI_State {
	is_term := terminal.is_terminal(os.stdout)
	if is_term {
		if nc, found := os.lookup_env_alloc("NO_COLOR", context.temp_allocator); found && len(nc) > 0 {
			is_term = false
		}
	}
	if is_term {
		is_term = platform_console_init()
	}
	return UI_State{
		is_tty        = is_term,
		term_env      = detect_term_env(),
		md_line_buf   = strings.builder_make(context.allocator),
		md_table_rows = make([dynamic]string, 0, 16, context.allocator),
		md_math_lines = make([dynamic]string, 0, 8, context.allocator),
	}
}

ui_destroy :: proc(ui: ^UI_State) {
	strings.builder_destroy(&ui.md_line_buf)
	for row in ui.md_table_rows {
		delete(row, context.allocator)
	}
	delete(ui.md_table_rows)
	for line in ui.md_math_lines {
		delete(line, context.allocator)
	}
	delete(ui.md_math_lines)
	if len(ui.md_math_indent) > 0 {
		delete(ui.md_math_indent, context.allocator)
		ui.md_math_indent = ""
	}
	if len(ui.md_code_lang) > 0 {
		delete(ui.md_code_lang, context.allocator)
		ui.md_code_lang = ""
	}
	if len(ui.footer_last_frame) > 0 {
		delete(ui.footer_last_frame, context.allocator)
		ui.footer_last_frame = ""
	}
	if len(ui.inline_draft_last_frame) > 0 {
		delete(ui.inline_draft_last_frame, context.allocator)
		ui.inline_draft_last_frame = ""
	}
	if len(ui.active_tool) > 0 {
		delete(ui.active_tool, context.allocator)
		ui.active_tool = ""
	}
}

ui_spinner_frame :: proc(elapsed: time.Duration) -> string {
	frames := UI_SPINNER_FRAMES
	idx := 0
	if elapsed > 0 {
		idx = int(elapsed / (100 * time.Millisecond)) % len(frames)
	}
	return frames[idx]
}

ui_set_active_tool :: proc(app: ^App, name: string) {
	if app == nil {
		return
	}
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	if len(app.ui.active_tool) > 0 {
		delete(app.ui.active_tool, context.allocator)
		app.ui.active_tool = ""
	}
	if len(name) > 0 {
		app.ui.active_tool = strings.clone(name, context.allocator)
	}
	if app.ui.footer_active {
		ui_render_task_footer_locked(app, skip_if_unchanged = true)
	}
}

@(private = "file")
ui_erase_cursor :: proc(ui: ^UI_State) {
	if !ui.cursor_drawn {
		return
	}
	// Move back 1 column, print space, move back 1 column (works for single-cell glyph ▌).
	fmt.print("\x1b[1D \x1b[1D")
	ui.cursor_drawn = false
}

@(private = "file")
ui_draw_cursor :: proc(ui: ^UI_State, visible: bool) {
	if !ui.is_tty {
		return
	}
	ui_erase_cursor(ui)
	if visible {
		fmt.printf("%s%s%s", ANSI_CYAN, UI_CURSOR_GLYPH, ANSI_RESET)
		ui.cursor_drawn = true
	}
	_ = os.flush(os.stdout)
}

@(private = "file")
ui_draw_waiting_spinner :: proc(ui: ^UI_State) {
	if !ui.is_tty {
		return
	}
	elapsed := time.tick_since(ui.wait_start_tick)
	spin := ui_spinner_frame(elapsed)
	if elapsed >= time.Second {
		fmt.printf(
			"%s%s%s%s %swaiting… %s%s",
			ANSI_CLR_LN, ANSI_CYAN, spin, ANSI_RESET,
			ANSI_MUTED, format_elapsed_live(elapsed, context.temp_allocator), ANSI_RESET,
		)
	} else {
		fmt.printf("%s%s%s%s %swaiting…%s", ANSI_CLR_LN, ANSI_CYAN, spin, ANSI_RESET, ANSI_MUTED, ANSI_RESET)
	}
	ui.cursor_drawn = false
	_ = os.flush(os.stdout)
}

ui_stream_begin :: proc(app: ^App) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	ui := &app.ui
	was_inline := ui_inline_draft_hide_locked(ui)
	ui.phase = .Waiting
	ui.cursor_drawn = false
	ui.cursor_on = true
	ui.last_blink_ns = time.now()._nsec
	ui.wait_start_tick = time.tick_now()
	ui.thinking_col = 0
	strings.builder_reset(&ui.md_line_buf)
	for row in ui.md_table_rows {
		delete(row, context.allocator)
	}
	clear(&ui.md_table_rows)
	ui.md_table_status_shown = false
	for line in ui.md_math_lines {
		delete(line, context.allocator)
	}
	clear(&ui.md_math_lines)
	ui.md_in_math = false
	ui.md_math_delim = ""
	ui.md_math_status_shown = false
	if len(ui.md_math_indent) > 0 {
		delete(ui.md_math_indent, context.allocator)
		ui.md_math_indent = ""
	}
	ui.md_in_code = false
	if len(ui.md_code_lang) > 0 {
		delete(ui.md_code_lang, context.allocator)
		ui.md_code_lang = ""
	}
	if ui.is_tty {
		ui_draw_waiting_spinner(ui)
	}
	if was_inline {
		ui_render_inline_draft_locked(app)
	}
}

ui_tick_cursor :: proc(app: ^App) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	ui := &app.ui
	if !ui.is_tty || ui.phase == .Idle {
		return
	}
	now := time.now()._nsec
	if ui.phase == .Waiting {
		if now - ui.last_blink_ns < 100 * i64(time.Millisecond) {
			return
		}
		ui.last_blink_ns = now
		was_inline := ui_inline_draft_hide_locked(ui)
		ui_draw_waiting_spinner(ui)
		if was_inline {
			ui_render_inline_draft_locked(app)
		}
		return
	}
	if ui.inline_draft_shown {
		return
	}
	if now - ui.last_blink_ns < 350 * i64(time.Millisecond) {
		return
	}
	ui.last_blink_ns = now
	ui.cursor_on = !ui.cursor_on
	ui_draw_cursor(ui, ui.cursor_on)
}

ui_stream_thinking :: proc(app: ^App, delta: string) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	ui := &app.ui
	was_inline := ui_inline_draft_hide_locked(ui)
	defer if was_inline {
		ui_render_inline_draft_locked(app)
	}
	if ui.phase == .Waiting && ui.is_tty {
		fmt.print(ANSI_CLR_LN)
		ui.cursor_drawn = false
	} else {
		ui_erase_cursor(ui)
	}
	if ui.phase != .Thinking {
		ui.phase = .Thinking
		ui.thinking_col = 2
		if ui.is_tty {
			fmt.printf("%s╭─ thinking%s\n%s│ %s", ANSI_MUTED, ANSI_RESET, ANSI_MUTED, ANSI_RESET)
		} else {
			fmt.print("[thinking] ")
		}
	}
	if ui.is_tty {
		rest := delta
		for len(rest) > 0 {
			if nl := strings.index_byte(rest, '\n'); nl >= 0 {
				if nl > 0 {
					fmt.printf("%s%s%s%s", ANSI_MUTED, ANSI_ITALIC, rest[:nl], ANSI_RESET)
				}
				fmt.printf("\n%s│ %s", ANSI_MUTED, ANSI_RESET)
				ui.thinking_col = 2
				rest = rest[nl + 1:]
			} else {
				fmt.printf("%s%s%s%s", ANSI_MUTED, ANSI_ITALIC, rest, ANSI_RESET)
				ui.thinking_col += utf8_rune_count(transmute([]byte)rest)
				break
			}
		}
		if !was_inline {
			ui_draw_cursor(ui, true)
		}
	} else {
		fmt.print(delta)
	}
	ui.cursor_on = true
	ui.last_blink_ns = time.now()._nsec
}

@(private = "file")
is_ident_start :: proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}

@(private = "file")
is_ident_char :: proc(c: byte) -> bool {
	return is_ident_start(c) || (c >= '0' && c <= '9')
}

@(private = "file")
is_code_keyword :: proc(word: string, lang: string) -> bool {
	switch lang {
	case "odin":
		switch word {
		case "package", "import", "foreign", "proc", "struct", "enum", "union", "bit_set", "bit_field",
		     "map", "dynamic", "distinct", "typeid", "any", "if", "else", "for", "in", "switch", "case",
		     "defer", "return", "break", "continue", "fallthrough", "when", "using", "context", "cast",
		     "transmute", "auto_cast", "nil", "true", "false", "or_else", "or_return", "or_break",
		     "or_continue", "where", "do", "matrix", "rawptr", "string", "cstring", "bool", "byte", "rune",
		     "int", "uint", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "f32", "f64", "uintptr":
			return true
		}
	case "py", "python":
		switch word {
		case "def", "class", "import", "from", "as", "return", "yield", "if", "elif", "else", "for",
		     "while", "in", "not", "and", "or", "is", "try", "except", "finally", "with", "raise",
		     "pass", "break", "continue", "lambda", "async", "await", "None", "True", "False", "self":
			return true
		}
	case "go", "golang":
		switch word {
		case "package", "import", "func", "type", "struct", "interface", "map", "chan", "var", "const",
		     "if", "else", "for", "range", "switch", "case", "default", "select", "go", "defer", "return",
		     "break", "continue", "nil", "true", "false", "make", "new", "len", "cap", "append", "error":
			return true
		}
	case "rs", "rust":
		switch word {
		case "fn", "let", "mut", "const", "pub", "struct", "enum", "trait", "impl", "for", "while",
		     "loop", "if", "else", "match", "return", "break", "continue", "use", "mod", "crate",
		     "self", "Self", "super", "where", "async", "await", "move", "ref", "true", "false", "unsafe":
			return true
		}
	case "js", "ts", "jsx", "tsx", "javascript", "typescript":
		switch word {
		case "function", "const", "let", "var", "return", "if", "else", "for", "while", "do", "switch",
		     "case", "default", "break", "continue", "class", "extends", "new", "this", "super", "import",
		     "export", "from", "async", "await", "try", "catch", "finally", "throw", "typeof", "instanceof",
		     "interface", "type", "enum", "null", "undefined", "true", "false":
			return true
		}
	case "c", "h", "cpp", "cc", "cxx", "hpp":
		switch word {
		case "if", "else", "for", "while", "do", "switch", "case", "default", "break", "continue",
		     "return", "struct", "enum", "union", "typedef", "const", "static", "extern", "volatile",
		     "inline", "sizeof", "void", "char", "short", "int", "long", "float", "double", "unsigned",
		     "signed", "bool", "true", "false", "NULL", "nullptr", "class", "template", "typename",
		     "namespace", "public", "private", "protected", "auto", "virtual", "override":
			return true
		}
	case "sh", "bash", "zsh", "shell":
		switch word {
		case "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until", "case",
		     "esac", "function", "return", "exit", "export", "local", "set", "unset", "true", "false":
			return true
		}
	case "json":
		switch word {
		case "true", "false", "null":
			return true
		}
	case:
		switch word {
		case "if", "else", "for", "while", "return", "func", "function", "def", "proc", "class",
		     "struct", "enum", "import", "package", "const", "let", "var", "true", "false", "null", "nil":
			return true
		}
	}
	return false
}

@(private = "file")
lang_uses_hash_comments :: proc(lang: string) -> bool {
	switch lang {
	case "py", "python", "sh", "bash", "zsh", "shell", "yaml", "yml", "toml", "rb", "ruby", "perl", "r", "makefile", "dockerfile":
		return true
	}
	return false
}

@(private = "file")
ui_highlight_code_line :: proc(line: string, lang: string, b: ^strings.Builder) {
	if lang == "diff" || lang == "patch" {
		if strings.has_prefix(line, "@@") {
			strings.write_string(b, ANSI_CYAN)
			strings.write_string(b, line)
			strings.write_string(b, ANSI_RESET)
		} else if strings.has_prefix(line, "+") && !strings.has_prefix(line, "+++") {
			strings.write_string(b, ANSI_GREEN)
			strings.write_string(b, line)
			strings.write_string(b, ANSI_RESET)
		} else if strings.has_prefix(line, "-") && !strings.has_prefix(line, "---") {
			strings.write_string(b, ANSI_RED)
			strings.write_string(b, line)
			strings.write_string(b, ANSI_RESET)
		} else {
			strings.write_string(b, ANSI_FG_GRAY)
			strings.write_string(b, line)
			strings.write_string(b, ANSI_RESET)
		}
		return
	}

	hash_comments := lang_uses_hash_comments(lang)
	is_json := lang == "json"
	strings.write_string(b, ANSI_FG_GRAY)
	i := 0
	n := len(line)
	for i < n {
		c := line[i]

		// Line comments: // ... or # ...
		if (c == '/' && i + 1 < n && line[i + 1] == '/') || (hash_comments && c == '#') {
			strings.write_string(b, ANSI_DIM)
			strings.write_string(b, ANSI_ITALIC)
			strings.write_string(b, line[i:])
			strings.write_string(b, ANSI_RESET)
			return
		}
		// Block comment fragment /* ... */
		if c == '/' && i + 1 < n && line[i + 1] == '*' {
			end := strings.index(line[i + 2:], "*/")
			stop := (i + 2 + end + 2) if end >= 0 else n
			strings.write_string(b, ANSI_DIM)
			strings.write_string(b, ANSI_ITALIC)
			strings.write_string(b, line[i:stop])
			strings.write_string(b, ANSI_RESET)
			strings.write_string(b, ANSI_FG_GRAY)
			i = stop
			continue
		}
		// Quoted strings: "...", '...', `...`
		if c == '"' || c == '\'' || c == '`' {
			quote := c
			j := i + 1
			for j < n {
				if line[j] == '\\' && quote != '`' && j + 1 < n {
					j += 2
					continue
				}
				if line[j] == quote {
					j += 1
					break
				}
				j += 1
			}
			// In JSON, keys ("foo":) look distinct in sky blue vs string values in green.
			col := ANSI_GREEN
			if is_json && quote == '"' {
				k := j
				for k < n && (line[k] == ' ' || line[k] == '\t') {
					k += 1
				}
				if k < n && line[k] == ':' {
					col = ANSI_SKY
				}
			}
			strings.write_string(b, col)
			strings.write_string(b, line[i:j])
			strings.write_string(b, ANSI_RESET)
			strings.write_string(b, ANSI_FG_GRAY)
			i = j
			continue
		}
		// Numbers
		if c >= '0' && c <= '9' && (i == 0 || !is_ident_char(line[i - 1])) {
			j := i + 1
			for j < n && ((line[j] >= '0' && line[j] <= '9') || (line[j] >= 'a' && line[j] <= 'f') || (line[j] >= 'A' && line[j] <= 'F') || line[j] == '.' || line[j] == '_' || line[j] == 'x' || line[j] == 'X') {
				j += 1
			}
			strings.write_string(b, ANSI_ORANGE)
			strings.write_string(b, line[i:j])
			strings.write_string(b, ANSI_RESET)
			strings.write_string(b, ANSI_FG_GRAY)
			i = j
			continue
		}
		// Identifiers & keywords
		if is_ident_start(c) {
			j := i + 1
			for j < n && is_ident_char(line[j]) {
				j += 1
			}
			word := line[i:j]
			if is_code_keyword(word, lang) {
				strings.write_string(b, ANSI_PURPLE)
				strings.write_string(b, word)
				strings.write_string(b, ANSI_RESET)
				strings.write_string(b, ANSI_FG_GRAY)
			} else if j < n && line[j] == '(' {
				strings.write_string(b, ANSI_SKY)
				strings.write_string(b, word)
				strings.write_string(b, ANSI_RESET)
				strings.write_string(b, ANSI_FG_GRAY)
			} else {
				strings.write_string(b, word)
			}
			i = j
			continue
		}
		// Directives / annotations (@foo, #foo in Odin/C)
		if (c == '@' || (!hash_comments && c == '#')) && i + 1 < n && is_ident_start(line[i + 1]) {
			j := i + 2
			for j < n && is_ident_char(line[j]) {
				j += 1
			}
			strings.write_string(b, ANSI_YELLOW)
			strings.write_string(b, line[i:j])
			strings.write_string(b, ANSI_RESET)
			strings.write_string(b, ANSI_FG_GRAY)
			i = j
			continue
		}

		strings.write_byte(b, c)
		i += 1
	}
	strings.write_string(b, ANSI_RESET)
}

@(private = "file")
find_inline_dollar_math :: proc(line: string, start: int) -> (close_idx: int, ok: bool) {
	n := len(line)
	if start >= n || line[start] != '$' {
		return 0, false
	}
	// Avoid $$ display delimiters or $ followed by whitespace
	if start + 1 >= n || line[start + 1] == '$' || line[start + 1] == ' ' || line[start + 1] == '\t' {
		return 0, false
	}
	// Avoid matching inside identifiers or escaped \$
	if start > 0 && (is_ident_char(line[start - 1]) || line[start - 1] == '\\') {
		return 0, false
	}
	j := start + 1
	for j < n {
		if line[j] == '\\' && j + 1 < n {
			j += 2
			continue
		}
		if line[j] == '$' {
			// Closing $ must not be preceded by whitespace or followed by $ or digit (e.g. $5,$10)
			if j == start + 1 || line[j - 1] == ' ' || line[j - 1] == '\t' {
				return 0, false
			}
			if j + 1 < n && (line[j + 1] == '$' || (line[j + 1] >= '0' && line[j + 1] <= '9')) {
				return 0, false
			}
			return j, true
		}
		j += 1
	}
	return 0, false
}

@(private = "file")
find_inline_delim_close :: proc(line: string, start: int, delim: string) -> (rel_close: int, ok: bool) {
	n := len(line)
	dlen := len(delim)
	j := start
	for j < n {
		// Skip inline code spans
		if line[j] == '`' {
			if c := strings.index_byte(line[j + 1:], '`'); c >= 0 {
				j += c + 2
				continue
			}
		}
		// Skip inline \( ... \) math spans
		if line[j] == '\\' && j + 1 < n && line[j + 1] == '(' {
			if c := strings.index(line[j + 2:], `\)`); c > 0 {
				j += c + 4
				continue
			}
		}
		// Skip inline $...$ math spans
		if line[j] == '$' {
			if cidx, mok := find_inline_dollar_math(line, j); mok {
				j = cidx + 1
				continue
			}
		}
		// Skip escaped characters
		if line[j] == '\\' && j + 1 < n {
			j += 2
			continue
		}
		if j + dlen <= n && line[j : j + dlen] == delim {
			if dlen == 1 && delim == "*" && j + 1 < n && line[j + 1] == '*' {
				// Skip ** when looking for single *
				j += 2
				continue
			}
			return j - start, true
		}
		j += 1
	}
	return 0, false
}

@(private = "file")
ui_render_inline_markdown :: proc(line: string, b: ^strings.Builder, base_style := "", depth := 0) {
	if len(base_style) > 0 {
		strings.write_string(b, base_style)
	}
	if depth >= 8 {
		strings.write_string(b, line)
		if len(base_style) > 0 {
			strings.write_string(b, ANSI_RESET)
		}
		return
	}
	i := 0
	n := len(line)
	for i < n {
		// Escaped dollar sign: \$ -> $
		if line[i] == '\\' && i + 1 < n && line[i + 1] == '$' {
			strings.write_byte(b, '$')
			i += 2
			continue
		}
		// Inline code: `...`
		if line[i] == '`' {
			if close := strings.index_byte(line[i + 1:], '`'); close >= 0 {
				strings.write_string(b, ANSI_BG_CODE)
				strings.write_string(b, ANSI_CYAN)
				strings.write_string(b, line[i + 1 : i + 1 + close])
				strings.write_string(b, ANSI_RESET)
				if len(base_style) > 0 {
					strings.write_string(b, base_style)
				}
				i += close + 2
				continue
			}
		}
		// Inline LaTeX math: \( ... \)
		if line[i] == '\\' && i + 1 < n && line[i + 1] == '(' {
			if close := strings.index(line[i + 2:], `\)`); close > 0 {
				expr := line[i + 2 : i + 2 + close]
				rendered := math_render_inline(expr, context.temp_allocator)
				strings.write_string(b, ANSI_SKY)
				strings.write_string(b, rendered)
				strings.write_string(b, ANSI_RESET)
				if len(base_style) > 0 {
					strings.write_string(b, base_style)
				}
				i += close + 4
				continue
			}
		}
		// Inline dollar math: $...$
		if line[i] == '$' {
			if close_idx, ok := find_inline_dollar_math(line, i); ok {
				expr := line[i + 1 : close_idx]
				rendered := math_render_inline(expr, context.temp_allocator)
				strings.write_string(b, ANSI_SKY)
				strings.write_string(b, rendered)
				strings.write_string(b, ANSI_RESET)
				if len(base_style) > 0 {
					strings.write_string(b, base_style)
				}
				i = close_idx + 1
				continue
			}
		}
		// Links: [label](url) with OSC 8 clickable terminal hyperlink
		if line[i] == '[' {
			if close_br := strings.index_byte(line[i + 1:], ']'); close_br > 0 {
				after_br := i + 1 + close_br + 1
				if after_br < n && line[after_br] == '(' {
					if close_par := strings.index_byte(line[after_br + 1:], ')'); close_par > 0 {
						label := line[i + 1 : i + 1 + close_br]
						url := line[after_br + 1 : after_br + 1 + close_par]
						strings.write_string(b, "\x1b]8;;")
						strings.write_string(b, url)
						strings.write_string(b, "\x1b\\")
						link_style := strings.concatenate({ANSI_UNDERLINE, ANSI_SKY}, context.temp_allocator)
						ui_render_inline_markdown(label, b, link_style, depth + 1)
						strings.write_string(b, "\x1b]8;;\x1b\\")
						strings.write_string(b, ANSI_MUTED)
						strings.write_string(b, " (")
						strings.write_string(b, url)
						strings.write_string(b, ")")
						strings.write_string(b, ANSI_RESET)
						if len(base_style) > 0 {
							strings.write_string(b, base_style)
						}
						i = after_br + 1 + close_par + 1
						continue
					}
				}
			}
		}
		// Bold: **...**
		if i + 1 < n && line[i] == '*' && line[i + 1] == '*' {
			if close, ok := find_inline_delim_close(line, i + 2, "**"); ok && close > 0 {
				inner_style := strings.concatenate({base_style, ANSI_BOLD}, context.temp_allocator)
				ui_render_inline_markdown(line[i + 2 : i + 2 + close], b, inner_style, depth + 1)
				if len(base_style) > 0 {
					strings.write_string(b, base_style)
				}
				i += close + 4
				continue
			}
		}
		// Strikethrough: ~~...~~
		if i + 1 < n && line[i] == '~' && line[i + 1] == '~' {
			if close, ok := find_inline_delim_close(line, i + 2, "~~"); ok && close > 0 {
				inner_style := strings.concatenate({base_style, ANSI_MUTED, ANSI_STRIKE}, context.temp_allocator)
				ui_render_inline_markdown(line[i + 2 : i + 2 + close], b, inner_style, depth + 1)
				if len(base_style) > 0 {
					strings.write_string(b, base_style)
				}
				i += close + 4
				continue
			}
		}
		// Italic: *...* (avoid matching list markers or spaces next to *)
		if line[i] == '*' && i + 1 < n && line[i + 1] != ' ' && line[i + 1] != '*' {
			if close, ok := find_inline_delim_close(line, i + 1, "*"); ok && close > 0 && line[i + close] != ' ' {
				inner_style := strings.concatenate({base_style, ANSI_ITALIC}, context.temp_allocator)
				ui_render_inline_markdown(line[i + 1 : i + 1 + close], b, inner_style, depth + 1)
				if len(base_style) > 0 {
					strings.write_string(b, base_style)
				}
				i += close + 2
				continue
			}
		}
		strings.write_byte(b, line[i])
		i += 1
	}
	if len(base_style) > 0 {
		strings.write_string(b, ANSI_RESET)
	}
}

@(private = "file")
is_markdown_hr :: proc(trimmed: string) -> bool {
	if len(trimmed) < 3 {
		return false
	}
	ch := trimmed[0]
	if ch != '-' && ch != '*' && ch != '_' {
		return false
	}
	count := 0
	for i := 0; i < len(trimmed); i += 1 {
		if trimmed[i] == ch {
			count += 1
		} else if trimmed[i] != ' ' {
			return false
		}
	}
	return count >= 3
}

@(private = "file")
is_markdown_table_sep :: proc(trimmed: string) -> bool {
	if !strings.has_prefix(trimmed, "|") || len(trimmed) < 3 {
		return false
	}
	has_dash := false
	for i := 0; i < len(trimmed); i += 1 {
		switch trimmed[i] {
		case '-':
			has_dash = true
		case '|', ':', ' ', '\t':
		case:
			return false
		}
	}
	return has_dash
}

@(private = "file")
is_markdown_table_line :: proc(line: string) -> bool {
	trimmed := strings.trim_space(line)
	return len(trimmed) >= 2 && strings.has_prefix(trimmed, "|") && strings.has_suffix(trimmed, "|")
}

Table_Align :: enum {
	Left,
	Center,
	Right,
}

@(private = "file")
parse_table_cells :: proc(line: string, allocator := context.temp_allocator) -> []string {
	trimmed := strings.trim_space(line)
	if strings.has_prefix(trimmed, "|") {
		trimmed = trimmed[1:]
	}
	if strings.has_suffix(trimmed, "|") && (len(trimmed) < 2 || trimmed[len(trimmed) - 2] != '\\') {
		trimmed = trimmed[:len(trimmed) - 1]
	}
	cells := make([dynamic]string, 0, 8, allocator)
	cur := strings.builder_make(allocator)
	for i := 0; i < len(trimmed); i += 1 {
		if trimmed[i] == '\\' && i + 1 < len(trimmed) && trimmed[i + 1] == '|' {
			strings.write_byte(&cur, '|')
			i += 1
			continue
		}
		if trimmed[i] == '|' {
			append(&cells, strings.trim_space(strings.to_string(cur)))
			cur = strings.builder_make(allocator)
			continue
		}
		strings.write_byte(&cur, trimmed[i])
	}
	append(&cells, strings.trim_space(strings.to_string(cur)))
	return cells[:]
}

@(private = "file")
parse_table_alignments :: proc(sep_line: string, num_cols: int, allocator := context.temp_allocator) -> []Table_Align {
	aligns := make([]Table_Align, num_cols, allocator)
	cells := parse_table_cells(sep_line, context.temp_allocator)
	for c, i in cells {
		if i >= num_cols {
			break
		}
		left_colon := strings.has_prefix(c, ":")
		right_colon := strings.has_suffix(c, ":")
		if left_colon && right_colon {
			aligns[i] = .Center
		} else if right_colon {
			aligns[i] = .Right
		} else {
			aligns[i] = .Left
		}
	}
	return aligns
}

@(private = "file")
rune_display_width :: proc(r: rune) -> int {
	if r == 0x200D || (r >= 0xFE00 && r <= 0xFE0F) || (r >= 0x0300 && r <= 0x036F) || (r >= 0x200B && r <= 0x200F) {
		return 0
	}
	if (r >= 0x1100 && r <= 0x115F) ||
	   (r >= 0x2329 && r <= 0x232A) ||
	   (r >= 0x2600 && r <= 0x27BF) ||
	   (r >= 0x2E80 && r <= 0x303E) ||
	   (r >= 0x3041 && r <= 0x33FF) ||
	   (r >= 0x3400 && r <= 0x4DBF) ||
	   (r >= 0x4E00 && r <= 0x9FFF) ||
	   (r >= 0xAC00 && r <= 0xD7A3) ||
	   (r >= 0xF900 && r <= 0xFAFF) ||
	   (r >= 0xFE10 && r <= 0xFE19) ||
	   (r >= 0xFE30 && r <= 0xFE6F) ||
	   (r >= 0xFF01 && r <= 0xFF60) ||
	   (r >= 0xFFE0 && r <= 0xFFE6) ||
	   (r >= 0x1F300 && r <= 0x1FAFF) ||
	   (r >= 0x20000 && r <= 0x2FFFD) ||
	   (r >= 0x30000 && r <= 0x3FFFD) {
		return 2
	}
	return 1
}

@(private = "file")
ansi_sequence_len :: proc(s: string, i: int) -> int {
	if i >= len(s) || s[i] != '\x1b' {
		return 0
	}
	if i + 1 < len(s) && s[i + 1] == '[' {
		j := i + 2
		for j < len(s) {
			if s[j] >= 0x40 && s[j] <= 0x7E {
				return j + 1 - i
			}
			j += 1
		}
		return len(s) - i
	}
	if i + 1 < len(s) && s[i + 1] == ']' {
		j := i + 2
		for j < len(s) {
			if s[j] == '\x07' {
				return j + 1 - i
			}
			if s[j] == '\x1b' && j + 1 < len(s) && s[j + 1] == '\\' {
				return j + 2 - i
			}
			j += 1
		}
		return len(s) - i
	}
	return min(2, len(s) - i)
}

visible_display_width :: proc(s: string) -> int {
	width := 0
	i := 0
	for i < len(s) {
		if s[i] == '\x1b' {
			i += ansi_sequence_len(s, i)
			continue
		}
		r, w := utf8.decode_rune_in_string(s[i:])
		if w <= 0 {
			w = 1
		}
		width += rune_display_width(r)
		i += w
	}
	return width
}

@(private = "file")
wrap_rendered_cell :: proc(
	rendered: string,
	max_col_w: int,
	base_style := "",
	allocator := context.temp_allocator,
) -> []string {
	if max_col_w <= 0 || visible_display_width(rendered) <= max_col_w {
		res := make([]string, 1, allocator)
		res[0] = rendered
		return res
	}
	lines := make([dynamic]string, 0, 4, allocator)
	cur_line := strings.builder_make(allocator)
	active_sgr := strings.builder_make(context.temp_allocator)
	cur_w := 0
	last_space_out_len := -1
	last_space_in_idx := -1
	last_space_sgr := ""
	line_start_idx := 0

	i := 0
	for i < len(rendered) {
		if rendered[i] == '\x1b' {
			seq_len := ansi_sequence_len(rendered, i)
			seq := rendered[i : i + seq_len]
			strings.write_string(&cur_line, seq)
			if len(seq) >= 3 && seq[1] == '[' && seq[len(seq) - 1] == 'm' {
				if seq == ANSI_RESET {
					strings.builder_reset(&active_sgr)
				} else {
					strings.write_string(&active_sgr, seq)
				}
			}
			i += seq_len
			continue
		}

		r, rw := utf8.decode_rune_in_string(rendered[i:])
		if rw <= 0 {
			rw = 1
		}
		cw := rune_display_width(r)

		if cur_w + cw > max_col_w && cur_w > 0 {
			if last_space_out_len >= 0 && last_space_in_idx > line_start_idx {
				line_bytes := strings.to_string(cur_line)[:last_space_out_len]
				finished := strings.builder_make(allocator)
				strings.write_string(&finished, line_bytes)
				if len(last_space_sgr) > 0 || len(base_style) > 0 {
					strings.write_string(&finished, ANSI_RESET)
				}
				append(&lines, strings.to_string(finished))

				cur_line = strings.builder_make(allocator)
				if len(base_style) > 0 {
					strings.write_string(&cur_line, base_style)
				}
				if len(last_space_sgr) > 0 {
					strings.write_string(&cur_line, last_space_sgr)
				}
				strings.builder_reset(&active_sgr)
				if len(last_space_sgr) > 0 {
					strings.write_string(&active_sgr, last_space_sgr)
				}
				i = last_space_in_idx
				for i < len(rendered) && rendered[i] == ' ' {
					i += 1
				}
				line_start_idx = i
				cur_w = 0
				last_space_out_len = -1
				last_space_in_idx = -1
				last_space_sgr = ""
				continue
			}

			if strings.builder_len(active_sgr) > 0 || len(base_style) > 0 {
				strings.write_string(&cur_line, ANSI_RESET)
			}
			append(&lines, strings.to_string(cur_line))
			cur_line = strings.builder_make(allocator)
			if len(base_style) > 0 {
				strings.write_string(&cur_line, base_style)
			}
			if strings.builder_len(active_sgr) > 0 {
				strings.write_string(&cur_line, strings.to_string(active_sgr))
			}
			line_start_idx = i
			cur_w = 0
			last_space_out_len = -1
			last_space_in_idx = -1
			last_space_sgr = ""
		}

		strings.write_string(&cur_line, rendered[i : i + rw])
		cur_w += cw
		if r == ' ' {
			last_space_out_len = strings.builder_len(cur_line) - rw
			last_space_in_idx = i + rw
			last_space_sgr = strings.clone(strings.to_string(active_sgr), context.temp_allocator)
		}
		i += rw
	}

	if strings.builder_len(cur_line) > 0 || len(lines) == 0 {
		append(&lines, strings.to_string(cur_line))
	}
	return lines[:]
}

@(private = "file")
write_table_border :: proc(
	b: ^strings.Builder,
	indent: string,
	left_ch, mid_ch, right_ch: string,
	col_widths: []int,
) {
	strings.write_string(b, indent)
	strings.write_string(b, ANSI_MUTED)
	strings.write_string(b, left_ch)
	for w, ci in col_widths {
		if ci > 0 {
			strings.write_string(b, mid_ch)
		}
		for _ in 0 ..< (w + 2) {
			strings.write_string(b, "─")
		}
	}
	strings.write_string(b, right_ch)
	strings.write_string(b, ANSI_RESET)
}

ui_format_markdown_table :: proc(
	raw_rows: []string,
	max_width := 0,
	allocator := context.temp_allocator,
) -> string {
	if len(raw_rows) == 0 {
		return ""
	}
	first_trimmed := strings.trim_left(raw_rows[0], " \t")
	indent_len := len(raw_rows[0]) - len(first_trimmed)
	indent := raw_rows[0][:indent_len]

	has_sep := len(raw_rows) >= 2 && is_markdown_table_sep(strings.trim_space(raw_rows[1]))

	Table_Row_Kind :: enum {
		Header,
		Body,
		Divider,
	}
	Parsed_Row :: struct {
		kind:  Table_Row_Kind,
		cells: []string,
	}

	parsed_rows := make([dynamic]Parsed_Row, 0, len(raw_rows), context.temp_allocator)
	num_cols := 0
	for raw, ri in raw_rows {
		trimmed := strings.trim_space(raw)
		if is_markdown_table_sep(trimmed) {
			if ri == 1 && has_sep {
				continue
			}
			append(&parsed_rows, Parsed_Row{kind = .Divider})
			continue
		}
		cells := parse_table_cells(trimmed, context.temp_allocator)
		if len(cells) > num_cols {
			num_cols = len(cells)
		}
		kind: Table_Row_Kind = .Header if (ri == 0 && has_sep) else .Body
		append(&parsed_rows, Parsed_Row{kind = kind, cells = cells})
	}

	if num_cols == 0 {
		return strings.join(raw_rows, "\n", allocator)
	}

	aligns := parse_table_alignments(raw_rows[1], num_cols, context.temp_allocator) if has_sep else make([]Table_Align, num_cols, context.temp_allocator)

	header_style := "\x1b[1;36m"
	rendered_rows := make([][][]string, len(parsed_rows), context.temp_allocator)
	col_widths := make([]int, num_cols, context.temp_allocator)
	for c in 0 ..< num_cols {
		col_widths[c] = 1
	}

	// Render inline markdown for every cell and measure natural column widths.
	rendered_single := make([][]string, len(parsed_rows), context.temp_allocator)
	for row, ri in parsed_rows {
		if row.kind == .Divider {
			continue
		}
		rendered_single[ri] = make([]string, num_cols, context.temp_allocator)
		base_style := header_style if row.kind == .Header else ""
		for c in 0 ..< num_cols {
			cell_raw := row.cells[c] if c < len(row.cells) else ""
			cb := strings.builder_make(context.temp_allocator)
			ui_render_inline_markdown(cell_raw, &cb, base_style)
			cell_str := strings.to_string(cb)
			rendered_single[ri][c] = cell_str
			w := visible_display_width(cell_str)
			if w > col_widths[c] {
				col_widths[c] = w
			}
		}
	}

	// Fit table within terminal width if needed by shrinking widest columns first.
	term_w := max_width if max_width > 0 else terminal_columns()
	if term_w > 0 {
		overhead := indent_len + (num_cols + 1) + 2 * num_cols
		avail := term_w - overhead
		if avail >= num_cols * 3 {
			total_w := 0
			for w in col_widths {
				total_w += w
			}
			for total_w > avail {
				best_c := -1
				best_w := 3
				for w, c in col_widths {
					if w > best_w {
						best_w = w
						best_c = c
					}
				}
				if best_c < 0 {
					break
				}
				col_widths[best_c] -= 1
				total_w -= 1
			}
		}
	}

	// Wrap cells to their final column widths.
	for row, ri in parsed_rows {
		if row.kind == .Divider {
			continue
		}
		rendered_rows[ri] = make([][]string, num_cols, context.temp_allocator)
		base_style := header_style if row.kind == .Header else ""
		for c in 0 ..< num_cols {
			rendered_rows[ri][c] = wrap_rendered_cell(rendered_single[ri][c], col_widths[c], base_style, context.temp_allocator)
		}
	}

	b := strings.builder_make(allocator)
	write_table_border(&b, indent, "╭", "┬", "╮", col_widths)
	strings.write_byte(&b, '\n')

	for row, ri in parsed_rows {
		if row.kind == .Divider {
			write_table_border(&b, indent, "├", "┼", "┤", col_widths)
			strings.write_byte(&b, '\n')
			continue
		}
		row_h := 1
		for c in 0 ..< num_cols {
			if len(rendered_rows[ri][c]) > row_h {
				row_h = len(rendered_rows[ri][c])
			}
		}
		for vl in 0 ..< row_h {
			strings.write_string(&b, indent)
			for c in 0 ..< num_cols {
				strings.write_string(&b, ANSI_MUTED)
				strings.write_string(&b, "│ ")
				strings.write_string(&b, ANSI_RESET)
				cell_line := rendered_rows[ri][c][vl] if vl < len(rendered_rows[ri][c]) else ""
				vis_w := visible_display_width(cell_line)
				pad := max(col_widths[c] - vis_w, 0)
				switch aligns[c] {
				case .Left:
					strings.write_string(&b, cell_line)
					for _ in 0 ..< pad {
						strings.write_byte(&b, ' ')
					}
				case .Right:
					for _ in 0 ..< pad {
						strings.write_byte(&b, ' ')
					}
					strings.write_string(&b, cell_line)
				case .Center:
					lpad := pad / 2
					rpad := pad - lpad
					for _ in 0 ..< lpad {
						strings.write_byte(&b, ' ')
					}
					strings.write_string(&b, cell_line)
					for _ in 0 ..< rpad {
						strings.write_byte(&b, ' ')
					}
				}
				strings.write_byte(&b, ' ')
			}
			strings.write_string(&b, ANSI_MUTED)
			strings.write_string(&b, "│")
			strings.write_string(&b, ANSI_RESET)
			strings.write_byte(&b, '\n')
		}
		if row.kind == .Header && has_sep {
			write_table_border(&b, indent, "├", "┼", "┤", col_widths)
			strings.write_byte(&b, '\n')
		}
	}

	write_table_border(&b, indent, "╰", "┴", "╯", col_widths)
	return strings.to_string(b)
}

// Renders a single completed markdown line for TTY output, updating fenced code-block state.
ui_format_markdown_line :: proc(
	line: string,
	in_code: ^bool,
	allocator := context.temp_allocator,
	code_lang: ^string = nil,
) -> string {
	trimmed := strings.trim_left(line, " \t")
	indent_len := len(line) - len(trimmed)
	indent := line[:indent_len]

	if strings.has_prefix(trimmed, "```") {
		in_code^ = !in_code^
		if code_lang != nil {
			if in_code^ {
				lang_raw := strings.trim_space(trimmed[3:])
				if sp := strings.index_any(lang_raw, " \t"); sp >= 0 {
					lang_raw = lang_raw[:sp]
				}
				lang_lower := strings.to_lower(lang_raw, context.temp_allocator)
				if len(code_lang^) > 0 {
					delete(code_lang^, context.allocator)
				}
				code_lang^ = strings.clone(lang_lower, context.allocator) if len(lang_lower) > 0 else ""
			} else if len(code_lang^) > 0 {
				delete(code_lang^, context.allocator)
				code_lang^ = ""
			}
		}
		bar_w := clamp(terminal_columns() - indent_len - 4, 24, 60)
		if in_code^ {
			lang_label := strings.trim_space(trimmed[3:])
			if len(lang_label) > 0 {
				tail_w := max(bar_w - utf8_rune_count(transmute([]byte)lang_label) - 4, 4)
				return fmt.aprintf(
					"%s%s╭─ %s%s%s%s %s%s%s",
					indent, ANSI_MUTED, ANSI_BOLD, ANSI_YELLOW, lang_label, ANSI_RESET,
					ANSI_MUTED, strings.repeat("─", tail_w, context.temp_allocator), ANSI_RESET,
					allocator = allocator,
				)
			}
			return fmt.aprintf("%s%s╭%s%s", indent, ANSI_MUTED, strings.repeat("─", bar_w, context.temp_allocator), ANSI_RESET, allocator = allocator)
		}
		return fmt.aprintf("%s%s╰%s%s", indent, ANSI_MUTED, strings.repeat("─", bar_w, context.temp_allocator), ANSI_RESET, allocator = allocator)
	}
	if in_code^ {
		b := strings.builder_make(allocator)
		lang := code_lang^ if code_lang != nil else ""
		strings.write_string(&b, ANSI_MUTED)
		strings.write_string(&b, "│ ")
		strings.write_string(&b, ANSI_RESET)
		ui_highlight_code_line(line, lang, &b)
		return strings.to_string(b)
	}
	// Single-line display math: $$ ... $$ or \[ ... \]
	trimmed_both := strings.trim_right(trimmed, " \t")
	if len(trimmed_both) > 4 && strings.has_prefix(trimmed_both, "$$") && strings.has_suffix(trimmed_both, "$$") {
		inner := trimmed_both[2 : len(trimmed_both) - 2]
		return ui_format_display_math(inner, indent, 0, allocator)
	}
	if len(trimmed_both) > 4 && strings.has_prefix(trimmed_both, `\[`) && strings.has_suffix(trimmed_both, `\]`) {
		inner := trimmed_both[2 : len(trimmed_both) - 2]
		return ui_format_display_math(inner, indent, 0, allocator)
	}
	// Horizontal rules: --- / *** / ___
	if is_markdown_hr(trimmed) {
		hr_w := clamp(terminal_columns() - indent_len - 4, 20, 64)
		return fmt.aprintf("%s%s%s%s", indent, ANSI_MUTED, strings.repeat("─", hr_w, context.temp_allocator), ANSI_RESET, allocator = allocator)
	}
	// ATX headings: # .. ###### with tiered colors and accent bars
	if len(trimmed) > 1 && trimmed[0] == '#' {
		hashes := 0
		for hashes < len(trimmed) && hashes < 6 && trimmed[hashes] == '#' {
			hashes += 1
		}
		if hashes < len(trimmed) && trimmed[hashes] == ' ' {
			b := strings.builder_make(allocator)
			heading_style: string
			switch hashes {
			case 1:
				heading_style = strings.concatenate({ANSI_BOLD, ANSI_MAGENTA, ANSI_UNDERLINE}, context.temp_allocator)
				strings.write_string(&b, ANSI_BOLD)
				strings.write_string(&b, ANSI_MAGENTA)
				strings.write_string(&b, "▍ ")
				strings.write_string(&b, ANSI_RESET)
			case 2:
				heading_style = strings.concatenate({ANSI_BOLD, ANSI_CYAN}, context.temp_allocator)
				strings.write_string(&b, ANSI_BOLD)
				strings.write_string(&b, ANSI_CYAN)
				strings.write_string(&b, "▍ ")
				strings.write_string(&b, ANSI_RESET)
			case 3:
				heading_style = strings.concatenate({ANSI_BOLD, ANSI_YELLOW}, context.temp_allocator)
			case:
				heading_style = strings.concatenate({ANSI_BOLD, ANSI_GREEN}, context.temp_allocator)
			}
			ui_render_inline_markdown(line, &b, heading_style)
			return strings.to_string(b)
		}
	}
	// Blockquotes: > ...
	if strings.has_prefix(trimmed, ">") && (len(trimmed) == 1 || trimmed[1] == ' ') {
		rest := trimmed[1:]
		if strings.has_prefix(rest, " ") {
			rest = rest[1:]
		}
		b := strings.builder_make(allocator)
		strings.write_string(&b, indent)
		strings.write_string(&b, ANSI_BLUE)
		strings.write_string(&b, "│ ")
		strings.write_string(&b, ANSI_RESET)
		ui_render_inline_markdown(rest, &b, ANSI_ITALIC)
		return strings.to_string(b)
	}
	// Markdown tables
	if strings.has_prefix(trimmed, "|") && strings.has_suffix(strings.trim_right(trimmed, " \t"), "|") {
		if is_markdown_table_sep(trimmed) {
			b := strings.builder_make(allocator)
			strings.write_string(&b, indent)
			strings.write_string(&b, ANSI_MUTED)
			clean_sep := strings.trim_right(trimmed, " \t")
			for i := 0; i < len(clean_sep); i += 1 {
				switch clean_sep[i] {
				case '|':
					if i == 0 {
						strings.write_string(&b, "├")
					} else if i == len(clean_sep) - 1 {
						strings.write_string(&b, "┤")
					} else {
						strings.write_string(&b, "┼")
					}
				case '-':
					strings.write_string(&b, "─")
				case ':':
					strings.write_string(&b, "─")
				case:
					strings.write_byte(&b, clean_sep[i])
				}
			}
			strings.write_string(&b, ANSI_RESET)
			return strings.to_string(b)
		}
		b := strings.builder_make(allocator)
		strings.write_string(&b, indent)
		parts := strings.split(trimmed, "|", context.temp_allocator)
		for part, pi in parts {
			if pi > 0 {
				strings.write_string(&b, ANSI_MUTED)
				strings.write_string(&b, "│")
				strings.write_string(&b, ANSI_RESET)
			}
			ui_render_inline_markdown(part, &b)
		}
		return strings.to_string(b)
	}
	// Unordered list items: - item, * item, + item (plus task checkboxes [ ] / [x])
	if len(trimmed) >= 2 && (trimmed[0] == '-' || trimmed[0] == '*' || trimmed[0] == '+') && trimmed[1] == ' ' {
		b := strings.builder_make(allocator)
		strings.write_string(&b, indent)
		rest := trimmed[2:]
		if strings.has_prefix(rest, "[x] ") || strings.has_prefix(rest, "[X] ") {
			strings.write_string(&b, ANSI_GREEN)
			strings.write_string(&b, "☑ ")
			strings.write_string(&b, ANSI_RESET)
			ui_render_inline_markdown(rest[4:], &b)
		} else if strings.has_prefix(rest, "[ ] ") {
			strings.write_string(&b, ANSI_YELLOW)
			strings.write_string(&b, "☐ ")
			strings.write_string(&b, ANSI_RESET)
			ui_render_inline_markdown(rest[4:], &b)
		} else {
			strings.write_string(&b, ANSI_CYAN)
			strings.write_string(&b, "• ")
			strings.write_string(&b, ANSI_RESET)
			ui_render_inline_markdown(rest, &b)
		}
		return strings.to_string(b)
	}
	// Ordered list items: 1. item
	if len(trimmed) >= 3 && trimmed[0] >= '0' && trimmed[0] <= '9' {
		d := 0
		for d < len(trimmed) && trimmed[d] >= '0' && trimmed[d] <= '9' {
			d += 1
		}
		if d > 0 && d + 1 < len(trimmed) && (trimmed[d] == '.' || trimmed[d] == ')') && trimmed[d + 1] == ' ' {
			b := strings.builder_make(allocator)
			strings.write_string(&b, indent)
			strings.write_string(&b, ANSI_YELLOW)
			strings.write_string(&b, trimmed[:d + 1])
			strings.write_string(&b, ANSI_RESET)
			strings.write_byte(&b, ' ')
			ui_render_inline_markdown(trimmed[d + 2:], &b)
			return strings.to_string(b)
		}
	}

	b := strings.builder_make(allocator)
	ui_render_inline_markdown(line, &b)
	return strings.to_string(b)
}

// Renders a complete multi-line markdown block (fenced code, tables, display math, inline styles)
// for TTY output — used when replaying restored sessions.
ui_render_markdown_block :: proc(text: string, allocator := context.temp_allocator) -> string {
	lines := strings.split_lines(text, context.temp_allocator)
	out := strings.builder_make(allocator)
	in_code := false
	code_lang := ""
	defer if len(code_lang) > 0 {
		delete(code_lang, context.allocator)
	}

	table_rows := make([dynamic]string, 0, 8, context.temp_allocator)
	in_math := false
	math_delim := ""
	math_indent := ""
	math_lines := make([dynamic]string, 0, 8, context.temp_allocator)

	write_line := proc(out: ^strings.Builder, s: string) {
		if strings.builder_len(out^) > 0 {
			strings.write_byte(out, '\n')
		}
		strings.write_string(out, s)
	}

	flush_table := proc(out: ^strings.Builder, rows: ^[dynamic]string, in_code: ^bool, code_lang: ^string) {
		if len(rows^) == 0 {
			return
		}
		if len(rows^) >= 2 {
			formatted := ui_format_markdown_table(rows^[:], 0, context.temp_allocator)
			if strings.builder_len(out^) > 0 {
				strings.write_byte(out, '\n')
			}
			strings.write_string(out, formatted)
		} else {
			formatted := ui_format_markdown_line(rows^[0], in_code, context.temp_allocator, code_lang)
			if strings.builder_len(out^) > 0 {
				strings.write_byte(out, '\n')
			}
			strings.write_string(out, formatted)
		}
		clear(rows)
	}

	flush_math := proc(out: ^strings.Builder, mlines: ^[dynamic]string, indent: string) {
		if len(mlines^) > 0 {
			joined := strings.join(mlines^[:], "\n", context.temp_allocator)
			formatted := ui_format_display_math(joined, indent, 0, context.temp_allocator)
			if len(formatted) > 0 {
				if strings.builder_len(out^) > 0 {
					strings.write_byte(out, '\n')
				}
				strings.write_string(out, formatted)
			}
		}
		clear(mlines)
	}

	for line in lines {
		if !in_code {
			if in_math {
				trimmed := strings.trim_space(line)
				if len(math_delim) > 0 && strings.has_suffix(trimmed, math_delim) {
					before := strings.trim_space(trimmed[:len(trimmed) - len(math_delim)])
					if len(before) > 0 {
						append(&math_lines, before)
					}
					flush_math(&out, &math_lines, math_indent)
					in_math = false
					math_delim = ""
					math_indent = ""
				} else {
					append(&math_lines, line)
				}
				continue
			}
			if indent, close_delim, rest_after, ok := ui_is_display_math_open(line); ok {
				flush_table(&out, &table_rows, &in_code, &code_lang)
				in_math = true
				math_delim = close_delim
				math_indent = indent
				if len(rest_after) > 0 {
					append(&math_lines, rest_after)
				}
				continue
			}
			if is_markdown_table_line(line) {
				append(&table_rows, line)
				continue
			}
		}
		flush_table(&out, &table_rows, &in_code, &code_lang)
		write_line(&out, ui_format_markdown_line(line, &in_code, context.temp_allocator, &code_lang))
	}

	if in_math || len(math_lines) > 0 {
		flush_math(&out, &math_lines, math_indent)
	}
	flush_table(&out, &table_rows, &in_code, &code_lang)
	return strings.to_string(out)
}

// Clear a streamed line that may have wrapped across multiple terminal rows before rewriting it styled.
@(private = "file")
ui_clear_streamed_line :: proc(raw_line: string) {
	cols := max(terminal_columns(), 1)
	cells := utf8_rune_count(transmute([]byte)raw_line)
	extra_rows := (cells - 1) / cols if cells > 0 else 0
	for _ in 0 ..< extra_rows {
		fmt.print("\x1b[2K\x1b[1A")
	}
	fmt.print(ANSI_CLR_LN)
}

@(private = "file")
ui_flush_stream_table_locked :: proc(ui: ^UI_State) {
	if ui.md_table_status_shown {
		fmt.print(ANSI_CLR_LN)
		ui.md_table_status_shown = false
	}
	if len(ui.md_table_rows) == 0 {
		return
	}
	if len(ui.md_table_rows) >= 2 {
		formatted := ui_format_markdown_table(ui.md_table_rows[:], 0, context.temp_allocator)
		fmt.printf("%s\n", formatted)
	} else {
		formatted := ui_format_markdown_line(ui.md_table_rows[0], &ui.md_in_code, context.temp_allocator, &ui.md_code_lang)
		fmt.printf("%s\n", formatted)
	}
	for row in ui.md_table_rows {
		delete(row, context.allocator)
	}
	clear(&ui.md_table_rows)
}

@(private = "file")
ui_is_display_math_open :: proc(line: string) -> (indent: string, close_delim: string, rest: string, ok: bool) {
	trimmed_l := strings.trim_left(line, " \t")
	indent = line[:len(line) - len(trimmed_l)]
	trimmed := strings.trim_right(trimmed_l, " \t")
	if strings.has_prefix(trimmed, "$$") {
		if len(trimmed) > 4 && strings.has_suffix(trimmed, "$$") {
			return "", "", "", false // single-line display math handled by ui_format_markdown_line
		}
		return indent, "$$", strings.trim_space(trimmed[2:]), true
	}
	if strings.has_prefix(trimmed, `\[`) {
		if len(trimmed) > 4 && strings.has_suffix(trimmed, `\]`) {
			return "", "", "", false // single-line display math handled by ui_format_markdown_line
		}
		return indent, `\]`, strings.trim_space(trimmed[2:]), true
	}
	return "", "", "", false
}

@(private = "file")
ui_flush_stream_math_locked :: proc(ui: ^UI_State) {
	if ui.md_math_status_shown {
		fmt.print(ANSI_CLR_LN)
		ui.md_math_status_shown = false
	}
	if len(ui.md_math_lines) > 0 {
		joined := strings.join(ui.md_math_lines[:], "\n", context.temp_allocator)
		formatted := ui_format_display_math(joined, ui.md_math_indent, 0, context.temp_allocator)
		if len(formatted) > 0 {
			fmt.printf("%s\n", formatted)
		}
	}
	for line in ui.md_math_lines {
		delete(line, context.allocator)
	}
	clear(&ui.md_math_lines)
	ui.md_in_math = false
	ui.md_math_delim = ""
	if len(ui.md_math_indent) > 0 {
		delete(ui.md_math_indent, context.allocator)
		ui.md_math_indent = ""
	}
}

@(private = "file")
ui_handle_stream_math_line_locked :: proc(ui: ^UI_State, full_line: string) -> bool {
	if ui.md_in_code {
		return false
	}
	if ui.md_in_math {
		trimmed := strings.trim_space(full_line)
		if len(ui.md_math_delim) > 0 && strings.has_suffix(trimmed, ui.md_math_delim) {
			before := strings.trim_space(trimmed[:len(trimmed) - len(ui.md_math_delim)])
			if len(before) > 0 {
				append(&ui.md_math_lines, strings.clone(before, context.allocator))
			}
			ui_flush_stream_math_locked(ui)
			return true
		}
		append(&ui.md_math_lines, strings.clone(full_line, context.allocator))
		n_lines := len(ui.md_math_lines)
		suffix := "s" if n_lines != 1 else ""
		fmt.printf("%s│ math (%d line%s)…%s", ANSI_MUTED, n_lines, suffix, ANSI_RESET)
		ui.md_math_status_shown = true
		return true
	}
	if indent, close_delim, rest_after, ok := ui_is_display_math_open(full_line); ok {
		ui_flush_stream_table_locked(ui)
		ui.md_in_math = true
		ui.md_math_delim = close_delim
		if len(ui.md_math_indent) > 0 {
			delete(ui.md_math_indent, context.allocator)
		}
		ui.md_math_indent = strings.clone(indent, context.allocator) if len(indent) > 0 else ""
		if len(rest_after) > 0 {
			append(&ui.md_math_lines, strings.clone(rest_after, context.allocator))
		}
		n_lines := len(ui.md_math_lines)
		suffix := "s" if n_lines != 1 else ""
		fmt.printf("%s│ math (%d line%s)…%s", ANSI_MUTED, n_lines, suffix, ANSI_RESET)
		ui.md_math_status_shown = true
		return true
	}
	return false
}

ui_stream_text :: proc(app: ^App, delta: string) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	ui := &app.ui
	was_inline := ui_inline_draft_hide_locked(ui)
	defer if was_inline {
		ui_render_inline_draft_locked(app)
	}
	if ui.phase == .Waiting && ui.is_tty {
		fmt.print(ANSI_CLR_LN)
		ui.cursor_drawn = false
	} else {
		ui_erase_cursor(ui)
	}
	if ui.phase == .Thinking {
		if ui.is_tty {
			fmt.printf("\n%s╰─%s\n", ANSI_MUTED, ANSI_RESET)
		} else {
			fmt.println()
		}
		ui.thinking_col = 0
	}
	ui.phase = .Text
	if !ui.is_tty {
		fmt.print(delta)
		_ = os.flush(os.stdout)
		return
	}

	// Line-buffered markdown styling: render completed lines with ANSI styling,
	// while keeping the active incomplete line responsive on screen.
	rest := delta
	for len(rest) > 0 {
		if nl := strings.index_byte(rest, '\n'); nl >= 0 {
			already_printed := strings.to_string(ui.md_line_buf)
			if (ui.md_table_status_shown || ui.md_math_status_shown) && len(already_printed) == 0 {
				fmt.print(ANSI_CLR_LN)
				ui.md_table_status_shown = false
				ui.md_math_status_shown = false
			} else {
				ui_clear_streamed_line(already_printed)
			}
			strings.write_string(&ui.md_line_buf, rest[:nl])
			full_line := strings.to_string(ui.md_line_buf)
			if ui_handle_stream_math_line_locked(ui, full_line) {
				// handled by display math block buffering
			} else if !ui.md_in_code && is_markdown_table_line(full_line) {
				append(&ui.md_table_rows, strings.clone(full_line, context.allocator))
				n_rows := len(ui.md_table_rows)
				suffix := "s" if n_rows != 1 else ""
				fmt.printf("%s│ table (%d row%s)…%s", ANSI_MUTED, n_rows, suffix, ANSI_RESET)
				ui.md_table_status_shown = true
			} else {
				ui_flush_stream_table_locked(ui)
				formatted := ui_format_markdown_line(full_line, &ui.md_in_code, context.temp_allocator, &ui.md_code_lang)
				fmt.printf("%s\n", formatted)
			}
			strings.builder_reset(&ui.md_line_buf)
			rest = rest[nl + 1:]
		} else {
			if ui.md_table_status_shown || ui.md_math_status_shown {
				fmt.print(ANSI_CLR_LN)
				ui.md_table_status_shown = false
				ui.md_math_status_shown = false
			}
			strings.write_string(&ui.md_line_buf, rest)
			if ui.md_in_code {
				fmt.printf("%s%s%s", ANSI_FG_GRAY, rest, ANSI_RESET)
			} else {
				fmt.print(rest)
			}
			break
		}
	}
	if !was_inline {
		ui_draw_cursor(ui, true)
	}
	ui.cursor_on = true
	ui.last_blink_ns = time.now()._nsec
}

ui_stream_end :: proc(app: ^App) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	ui := &app.ui
	was_inline := ui_inline_draft_hide_locked(ui)
	if ui.phase == .Waiting && ui.is_tty {
		fmt.print(ANSI_CLR_LN)
		ui.cursor_drawn = false
	} else {
		ui_erase_cursor(ui)
		if ui.phase == .Text && ui.is_tty && strings.builder_len(ui.md_line_buf) > 0 {
			full_line := strings.to_string(ui.md_line_buf)
			ui_clear_streamed_line(full_line)
			if ui_handle_stream_math_line_locked(ui, full_line) {
				if ui.md_in_math {
					ui_flush_stream_math_locked(ui)
				}
			} else if !ui.md_in_code && is_markdown_table_line(full_line) {
				append(&ui.md_table_rows, strings.clone(full_line, context.allocator))
				ui_flush_stream_table_locked(ui)
			} else {
				ui_flush_stream_table_locked(ui)
				formatted := ui_format_markdown_line(full_line, &ui.md_in_code, context.temp_allocator, &ui.md_code_lang)
				fmt.printf("%s\n", formatted)
			}
			strings.builder_reset(&ui.md_line_buf)
		} else if ui.phase == .Text && ui.is_tty && (ui.md_in_math || len(ui.md_math_lines) > 0) {
			ui_flush_stream_math_locked(ui)
		} else if ui.phase == .Text && ui.is_tty && len(ui.md_table_rows) > 0 {
			ui_flush_stream_table_locked(ui)
		} else if ui.phase == .Thinking {
			if ui.is_tty {
				fmt.printf("\n%s╰─%s\n", ANSI_MUTED, ANSI_RESET)
			} else {
				fmt.println()
			}
		} else if ui.phase == .Text {
			fmt.println()
		}
	}
	for row in ui.md_table_rows {
		delete(row, context.allocator)
	}
	clear(&ui.md_table_rows)
	ui.md_table_status_shown = false
	for line in ui.md_math_lines {
		delete(line, context.allocator)
	}
	clear(&ui.md_math_lines)
	ui.md_in_math = false
	ui.md_math_delim = ""
	ui.md_math_status_shown = false
	if len(ui.md_math_indent) > 0 {
		delete(ui.md_math_indent, context.allocator)
		ui.md_math_indent = ""
	}
	ui.md_in_code = false
	ui.thinking_col = 0
	if len(ui.md_code_lang) > 0 {
		delete(ui.md_code_lang, context.allocator)
		ui.md_code_lang = ""
	}
	ui.phase = .Idle
	if was_inline {
		ui_render_inline_draft_locked(app)
	}
	_ = os.flush(os.stdout)
}

@(private = "file")
json_obj_str :: proc(obj: json.Object, key: string) -> (val: string, ok: bool) {
	v, found := obj[key]
	if !found {
		return "", false
	}
	s, is_s := v.(json.String)
	return s, is_s && len(s) > 0
}

@(private = "file")
json_obj_int :: proc(obj: json.Object, key: string) -> (val: i64, ok: bool) {
	v, found := obj[key]
	if !found {
		return 0, false
	}
	#partial switch n in v {
	case json.Integer:
		return n, true
	case json.Float:
		return i64(n), true
	}
	return 0, false
}

@(private = "file")
json_obj_bool :: proc(obj: json.Object, key: string) -> bool {
	v, found := obj[key]
	if !found {
		return false
	}
	b, is_b := v.(json.Boolean)
	return is_b && b
}

// Extracts a concise, human-readable summary of a tool call's JSON arguments.
ui_format_tool_summary :: proc(name: string, args_json: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(args_json)
	if len(trimmed) == 0 {
		return ""
	}
	summary := ""
	if parsed, err := json.parse(transmute([]byte)trimmed, allocator = context.temp_allocator); err == .None {
		if obj, is_obj := parsed.(json.Object); is_obj {
			switch name {
			case "read":
				if p, ok := json_obj_str(obj, "path"); ok {
					off, has_off := json_obj_int(obj, "offset")
					lim, has_lim := json_obj_int(obj, "limit")
					if has_off && has_lim {
						summary = fmt.tprintf("%s:%d+%d", p, off, lim)
					} else if has_off {
						summary = fmt.tprintf("%s:%d-", p, off)
					} else {
						summary = p
					}
				}
			case "write", "edit":
				if p, ok := json_obj_str(obj, "path"); ok {
					summary = p
				}
			case "list_dir":
				p, ok := json_obj_str(obj, "path")
				summary = p if ok else "."
			case "find_files":
				pat, has_pat := json_obj_str(obj, "pattern")
				p, has_p := json_obj_str(obj, "path")
				if has_pat && has_p {
					summary = fmt.tprintf("%s  in %s", pat, p)
				} else if has_pat {
					summary = pat
				} else if has_p {
					summary = p
				}
			case "grep":
				pat, has_pat := json_obj_str(obj, "pattern")
				p, has_p := json_obj_str(obj, "path")
				gl, has_gl := json_obj_str(obj, "glob")
				if has_pat {
					b := strings.builder_make(context.temp_allocator)
					fmt.sbprintf(&b, "%q", pat)
					if has_p {
						fmt.sbprintf(&b, "  in %s", p)
					}
					if has_gl {
						fmt.sbprintf(&b, "  (%s)", gl)
					}
					summary = strings.to_string(b)
				}
			case "bash":
				if cmd, ok := json_obj_str(obj, "command"); ok {
					prefix := "[sudo] " if json_obj_bool(obj, "sudo") else ""
					if cwd, has_cwd := json_obj_str(obj, "cwd"); has_cwd {
						summary = fmt.tprintf("%s%s  (in %s)", prefix, cmd, cwd)
					} else {
						summary = fmt.tprintf("%s%s", prefix, cmd)
					}
				}
			case "subagent":
				mode, has_mode := json_obj_str(obj, "mode")
				if !has_mode {
					mode = "explore"
				}
				label, has_label := json_obj_str(obj, "label")
				prompt, _ := json_obj_str(obj, "prompt")
				wt := " +worktree" if json_obj_bool(obj, "worktree") else ""
				desc := label if has_label else prompt
				summary = fmt.tprintf("[%s%s] %s", mode, wt, desc)
			case "subagents":
				if tasks_v, ok := obj["tasks"]; ok {
					if arr, is_arr := tasks_v.(json.Array); is_arr {
						summary = fmt.tprintf("%d parallel task(s)", len(arr))
					}
				}
			}
		}
	}
	if len(summary) == 0 {
		summary = trimmed
	}
	clean := ui_single_line_preview(summary, context.temp_allocator)
	max_len :: 110
	if utf8_rune_count(transmute([]byte)clean) > max_len {
		b := strings.builder_make(allocator)
		cnt := 0
		for r in clean {
			if cnt >= max_len {
				strings.write_rune(&b, '…')
				break
			}
			strings.write_rune(&b, r)
			cnt += 1
		}
		return strings.to_string(b)
	}
	return strings.clone(clean, allocator)
}

ui_tool_call :: proc(app: ^App, call: Tool_Call) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	was_inline := ui_inline_draft_hide_locked(&app.ui)
	preview := ui_format_tool_summary(call.name, call.arguments, context.temp_allocator)
	if app.ui.is_tty {
		if len(preview) > 0 {
			fmt.printf("%s┌%s %s%s▸ %s%s  %s%s%s\n", ANSI_MUTED, ANSI_RESET, ANSI_YELLOW, ANSI_BOLD, call.name, ANSI_RESET, ANSI_FG_GRAY, preview, ANSI_RESET)
		} else {
			fmt.printf("%s┌%s %s%s▸ %s%s\n", ANSI_MUTED, ANSI_RESET, ANSI_YELLOW, ANSI_BOLD, call.name, ANSI_RESET)
		}
	} else {
		fmt.printf("[tool] %s %s\n", call.name, preview)
	}
	if was_inline {
		ui_render_inline_draft_locked(app)
	}
	_ = os.flush(os.stdout)
}

ui_tool_live_update :: proc(app: ^App, output_so_far: string) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	if !app.ui.is_tty {
		return
	}
	trimmed := strings.trim_right(output_so_far, "\r\n")
	if len(trimmed) == 0 {
		return
	}
	was_inline := ui_inline_draft_hide_locked(&app.ui)
	last_line := trimmed
	if nl := strings.last_index_byte(trimmed, '\n'); nl >= 0 {
		last_line = trimmed[nl + 1:]
	}
	preview := ui_single_line_preview(last_line, context.temp_allocator)
	cols := terminal_columns()
	max_len := max(cols - 10, 20)
	if len(preview) > max_len {
		preview = fmt.tprintf("%s…", preview[:max_len])
	}
	fmt.printf("%s%s│%s %s⋯ %s%s", ANSI_CLR_LN, ANSI_MUTED, ANSI_RESET, ANSI_MUTED, preview, ANSI_RESET)
	app.ui.live_tool_shown = true
	if was_inline {
		ui_render_inline_draft_locked(app)
	}
	_ = os.flush(os.stdout)
}

ui_tool_live_clear :: proc(app: ^App) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	if app.ui.is_tty && app.ui.live_tool_shown {
		was_inline := ui_inline_draft_hide_locked(&app.ui)
		fmt.print(ANSI_CLR_LN)
		app.ui.live_tool_shown = false
		if was_inline {
			ui_render_inline_draft_locked(app)
		}
		_ = os.flush(os.stdout)
	}
}

ui_print_markdown_block :: proc(app: ^App, text: string) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	if !app.ui.is_tty {
		fmt.println(text)
		_ = os.flush(os.stdout)
		return
	}
	in_code := false
	code_lang := ""
	defer if len(code_lang) > 0 {
		delete(code_lang, context.allocator)
	}
	table_rows := make([dynamic]string, 0, 16, context.temp_allocator)
	flush_table :: proc(rows: ^[dynamic]string, in_code: ^bool, code_lang: ^string) {
		if len(rows) == 0 {
			return
		}
		if len(rows) >= 2 {
			fmt.println(ui_format_markdown_table(rows[:], 0, context.temp_allocator))
		} else {
			fmt.println(ui_format_markdown_line(rows[0], in_code, context.temp_allocator, code_lang))
		}
		clear(rows)
	}
	rest := text
	for raw_line in strings.split_lines_iterator(&rest) {
		line := strings.trim_suffix(raw_line, "\r")
		if !in_code && is_markdown_table_line(line) {
			append(&table_rows, line)
			continue
		}
		flush_table(&table_rows, &in_code, &code_lang)
		formatted := ui_format_markdown_line(line, &in_code, context.temp_allocator, &code_lang)
		fmt.println(formatted)
	}
	flush_table(&table_rows, &in_code, &code_lang)
	_ = os.flush(os.stdout)
}

ui_subagent_event :: proc(app: ^App, label: string, status: string, is_error := false) {
	if app == nil {
		return
	}
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	was_inline := ui_inline_draft_hide_locked(&app.ui)
	clean_label := ui_single_line_preview(label, context.temp_allocator)
	if len(clean_label) > 48 {
		clean_label = fmt.tprintf("%s…", clean_label[:48])
	}
	clean_status := ui_single_line_preview(status, context.temp_allocator)
	if len(clean_status) > 96 {
		clean_status = fmt.tprintf("%s…", clean_status[:96])
	}
	if app.ui.is_tty {
		if app.ui.live_tool_shown {
			fmt.print(ANSI_CLR_LN)
			app.ui.live_tool_shown = false
		}
		col := ANSI_RED if is_error else ANSI_MAGENTA
		fmt.printf("%s│%s %s↳ [%s]%s %s%s%s\n", ANSI_MUTED, ANSI_RESET, col, clean_label, ANSI_RESET, ANSI_MUTED, clean_status, ANSI_RESET)
	} else {
		fmt.printf("  [subagent:%s] %s\n", clean_label, clean_status)
	}
	if was_inline {
		ui_render_inline_draft_locked(app)
	}
	_ = os.flush(os.stdout)
}

ui_tool_result :: proc(app: ^App, name, output: string, is_error: bool, elapsed: time.Duration = 0) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	was_inline := ui_inline_draft_hide_locked(&app.ui)
	defer if was_inline {
		ui_render_inline_draft_locked(app)
	}
	if app.ui.is_tty && app.ui.live_tool_shown {
		fmt.print(ANSI_CLR_LN)
		app.ui.live_tool_shown = false
	}
	first_line := output
	if nl := strings.index_byte(output, '\n'); nl >= 0 {
		first_line = output[:nl]
	}
	if len(first_line) > 96 {
		first_line = fmt.tprintf("%s…", first_line[:96])
	}
	line_count := strings.count(output, "\n") + 1
	if app.ui.is_tty {
		color := ANSI_RED if is_error else ANSI_GREEN
		icon := "✗" if is_error else "✓"
		dur_part := fmt.tprintf(" · %s", format_duration_short(elapsed, context.temp_allocator)) if elapsed > 0 else ""

		has_edit_diff := name == "edit" && !is_error && strings.contains(output, "\n@@ ")
		if has_edit_diff {
			diff_lines := strings.split_lines(output, context.temp_allocator)
			added, removed := 0, 0
			for dl, idx in diff_lines {
				if idx == 0 {
					continue
				}
				if strings.has_prefix(dl, "+") && !strings.has_prefix(dl, "+++") {
					added += 1
				} else if strings.has_prefix(dl, "-") && !strings.has_prefix(dl, "---") {
					removed += 1
				}
			}
			fmt.printf(
				"%s└%s %s%s %s%s %s+%d%s %s-%d%s %s(%s%s)%s\n",
				ANSI_MUTED, ANSI_RESET, color, icon, name, ANSI_RESET,
				ANSI_GREEN, added, ANSI_RESET, ANSI_RED, removed, ANSI_RESET,
				ANSI_MUTED, first_line, dur_part, ANSI_RESET,
			)
			for dl, idx in diff_lines {
				if idx == 0 {
					continue
				}
				if idx > 16 {
					fmt.printf("  %s│ … (%d more diff lines)%s\n", ANSI_MUTED, len(diff_lines) - idx, ANSI_RESET)
					break
				}
				if strings.has_prefix(dl, "@@") {
					fmt.printf("  %s│%s %s%s%s\n", ANSI_MUTED, ANSI_RESET, ANSI_CYAN, dl, ANSI_RESET)
				} else if strings.has_prefix(dl, "+") {
					fmt.printf("  %s│%s %s%s%s\n", ANSI_GREEN, ANSI_RESET, ANSI_GREEN, dl, ANSI_RESET)
				} else if strings.has_prefix(dl, "-") {
					fmt.printf("  %s│%s %s%s%s\n", ANSI_RED, ANSI_RESET, ANSI_RED, dl, ANSI_RESET)
				} else {
					fmt.printf("  %s│ %s%s\n", ANSI_MUTED, dl, ANSI_RESET)
				}
			}
		} else {
			fmt.printf(
				"%s└%s %s%s %s%s %s(%d lines%s: %s)%s\n",
				ANSI_MUTED, ANSI_RESET, color, icon, name, ANSI_RESET,
				ANSI_MUTED, line_count, dur_part, first_line, ANSI_RESET,
			)
		}
	} else {
		status := "err" if is_error else "ok"
		fmt.printf("  [%s] %s (%d lines)\n", status, name, line_count)
	}
	_ = os.flush(os.stdout)
}

// Sanitize a string for single-line UI display (e.g. footer bar / queue notices) by collapsing newlines/tabs.
@(private = "file")
ui_single_line_preview :: proc(s: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	prev_space := false
	for r in s {
		if r == '\r' || r == '\n' || r == '\t' {
			if !prev_space {
				strings.write_byte(&b, ' ')
				prev_space = true
			}
			continue
		}
		if r == ' ' {
			prev_space = true
		} else {
			prev_space = false
		}
		strings.write_rune(&b, r)
	}
	return strings.to_string(b)
}

// Render the pinned 2-row live input footer at the bottom of the terminal while a task runs.
// Caller must hold app.ui.mu.
ui_render_task_footer_locked :: proc(app: ^App, skip_if_unchanged := false) {
	ui := &app.ui
	if !ui.footer_active || !ui.is_tty {
		return
	}
	cur_rows, cur_cols := terminal_size()
	resized := platform_consume_resize()
	old_rows := ui.footer_rows
	size_changed := resized || cur_rows != ui.footer_rows || cur_cols != ui.footer_cols

	if cur_rows < 6 || cur_cols < 20 {
		if !ui.footer_suspended {
			out := strings.builder_make(context.temp_allocator)
			strings.write_string(&out, "\x1b[?2026h\x1b[?25l\x1b7")
			if old_rows >= 2 {
				for r in ([2]int{old_rows - 1, old_rows}) {
					if r >= 1 && r <= cur_rows {
						fmt.sbprintf(&out, "\x1b[%d;1H\x1b[2K", r)
					}
				}
			}
			strings.write_string(&out, "\x1b[r\x1b8\x1b[?25h\x1b[?2026l")
			fmt.print(strings.to_string(out))
			_ = os.flush(os.stdout)
			ui.footer_suspended = true
		}
		ui.footer_rows = cur_rows
		ui.footer_cols = cur_cols
		if len(ui.footer_last_frame) > 0 {
			delete(ui.footer_last_frame, context.allocator)
			ui.footer_last_frame = ""
		}
		return
	}

	needs_relayout := size_changed || ui.footer_suspended
	rows := cur_rows
	cols := cur_cols

	// Snapshot queue state under queue_mu (always lock ui.mu -> queue_mu to prevent deadlock).
	sync.mutex_lock(&app.queue_mu)
	qcount := len(app.queued_messages)
	next_q := strings.clone(app.queued_messages[0], context.temp_allocator) if qcount > 0 else ""
	draft := strings.clone(string(app.queued_draft[:]), context.temp_allocator)
	cursor := clamp(app.task_capture.cursor, 0, len(draft))
	sync.mutex_unlock(&app.queue_mu)

	// Row H-1: queue header / separator bar with animated Braille spinner & current activity
	elapsed := time.tick_since(ui.task_start_tick) if ui.task_running else time.Duration(0)
	elapsed_str := format_elapsed_live(elapsed, context.temp_allocator) if ui.task_running else ""
	spin := ui_spinner_frame(elapsed) if ui.task_running else "·"
	activity := "working"
	if len(ui.active_tool) > 0 {
		activity = fmt.tprintf("running %s", ui.active_tool)
	} else {
		#partial switch ui.phase {
		case .Thinking:
			activity = "thinking"
		case .Text:
			activity = "responding"
		}
	}

	header_rest: string
	if qcount > 0 {
		preview := ui_single_line_preview(next_q, context.temp_allocator)
		max_prev := max(cols - 56, 10)
		if len(preview) > max_prev {
			preview = fmt.tprintf("%s…", preview[:max_prev])
		}
		if len(elapsed_str) > 0 {
			header_rest = fmt.tprintf(" %s · %s │ queued (%d) │ next: %s │ Enter=queue Esc/↑=edit ", activity, elapsed_str, qcount, preview)
		} else {
			header_rest = fmt.tprintf(" %s │ queued (%d) │ next: %s │ Enter=queue Esc/↑=edit ", activity, qcount, preview)
		}
	} else {
		if len(elapsed_str) > 0 {
			header_rest = fmt.tprintf(" %s · %s │ type below & Enter to steer/queue (Ctrl-C cancels) ", activity, elapsed_str)
		} else {
			header_rest = fmt.tprintf(" %s │ type below & Enter to steer/queue (Ctrl-C cancels) ", activity)
		}
	}
	// Prefix is " <spin>" = 2 cells; truncate header_rest cleanly to fit remaining columns.
	avail_hdr := max(cols - 2, 4)
	if utf8_rune_count(transmute([]byte)header_rest) > avail_hdr {
		b := strings.builder_make(context.temp_allocator)
		cnt := 0
		for r in header_rest {
			if cnt + 1 >= avail_hdr {
				strings.write_rune(&b, '…')
				break
			}
			strings.write_rune(&b, r)
			cnt += 1
		}
		header_rest = strings.to_string(b)
	}

	// Row H: live input prompt "queue❯ " + scrollable window around cursor so long drafts never wrap footer
	prefix :: "queue❯ "
	prefix_len :: 7
	avail := max(cols - prefix_len - 1, 4)

	// Render control chars like '\n' or '\t' in draft as visible single-cell placeholders so footer stays 1 row.
	before_runes := utf8_rune_count(transmute([]byte)draft[:cursor])
	total_runes := utf8_rune_count(transmute([]byte)draft)
	win_start := 0
	if before_runes >= avail {
		win_start = before_runes - avail + 1
	}
	win_end := min(win_start + avail, total_runes)

	vb := strings.builder_make(context.temp_allocator)
	ridx := 0
	for r in draft {
		if ridx >= win_start && ridx < win_end {
			switch r {
			case '\n', '\r':
				strings.write_rune(&vb, '↵')
			case '\t':
				strings.write_byte(&vb, ' ')
			case:
				strings.write_rune(&vb, r)
			}
		}
		ridx += 1
	}
	visible_draft := strings.to_string(vb)
	cursor_in_win := clamp(before_runes - win_start, 0, avail)

	// Build footer content into a single buffer so we can skip unchanged timer ticks
	// and emit the entire frame atomically.
	body := strings.builder_make(context.temp_allocator)
	// Use \x1b[K while ANSI_BG_DARK is active so the background fills to the right margin
	// without writing a character into the last column (which can wrap on narrow/resize races).
	fmt.sbprintf(&body, "\x1b[%d;1H%s %s%s%s%s\x1b[K%s", rows - 1, ANSI_BG_DARK, ANSI_CYAN, spin, ANSI_FG_GRAY, header_rest, ANSI_RESET)
	fmt.sbprintf(&body, "\x1b[%d;1H%s%s%s%s", rows, ANSI_CYAN, ANSI_BOLD, prefix, ANSI_RESET)
	if len(visible_draft) == 0 {
		placeholder := "(type to queue…)"
		if utf8_rune_count(transmute([]byte)placeholder) > avail {
			pb := strings.builder_make(context.temp_allocator)
			cnt := 0
			for r in placeholder {
				if cnt >= avail {
					break
				}
				strings.write_rune(&pb, r)
				cnt += 1
			}
			placeholder = strings.to_string(pb)
		}
		fmt.sbprintf(&body, "%s%s%s%s", ANSI_MUTED, ANSI_ITALIC, placeholder, ANSI_RESET)
	} else {
		// Split visible_draft at cursor_in_win rune to highlight cursor position in bulk slices.
		caret_byte := -1
		caret_end := len(visible_draft)
		ri := 0
		for _, byte_off in visible_draft {
			if ri == cursor_in_win {
				caret_byte = byte_off
			} else if ri == cursor_in_win + 1 {
				caret_end = byte_off
				break
			}
			ri += 1
		}
		if caret_byte >= 0 {
			if caret_byte > 0 {
				strings.write_string(&body, visible_draft[:caret_byte])
			}
			fmt.sbprintf(&body, "\x1b[7m%s\x1b[27m", visible_draft[caret_byte:caret_end])
			if caret_end < len(visible_draft) {
				strings.write_string(&body, visible_draft[caret_end:])
			}
		} else {
			strings.write_string(&body, visible_draft)
			strings.write_string(&body, "\x1b[7m \x1b[27m")
		}
	}
	strings.write_string(&body, "\x1b[K")

	frame_body := strings.to_string(body)
	if !needs_relayout && skip_if_unchanged && frame_body == ui.footer_last_frame {
		return
	}
	if len(ui.footer_last_frame) > 0 {
		delete(ui.footer_last_frame, context.allocator)
	}
	ui.footer_last_frame = strings.clone(frame_body, context.allocator)

	// Draw footer in a single synchronized write with auto-wrap disabled (\x1b[?7l)
	// so a mid-drag shrink race can never wrap a footer row and scroll the terminal.
	out := strings.builder_make(context.temp_allocator)
	strings.write_string(&out, "\x1b[?2026h\x1b[?25l\x1b7\x1b[?7l")
	if needs_relayout {
		if !ui.footer_suspended && old_rows >= 2 {
			for r in ([2]int{old_rows - 1, old_rows}) {
				if r >= 1 && r <= rows && r != rows - 1 && r != rows {
					fmt.sbprintf(&out, "\x1b[%d;1H\x1b[2K", r)
				}
			}
		}
		fmt.sbprintf(&out, "\x1b[1;%dr", rows - 2)
		ui.footer_rows = rows
		ui.footer_cols = cols
		ui.footer_suspended = false
	}
	strings.write_string(&out, frame_body)
	strings.write_string(&out, "\x1b[?7h\x1b8\x1b[?25h\x1b[?2026l")
	fmt.print(strings.to_string(out))
	_ = os.flush(os.stdout)
}

ui_write_queue_input_line :: proc(
	body: ^strings.Builder,
	draft: string,
	cursor: int,
	cols: int,
	prefix: string,
	prefix_len: int,
	placeholder: string,
) {
	avail := max(cols - prefix_len - 1, 4)

	// Render control chars like '\n' or '\t' in draft as visible single-cell placeholders so footer stays 1 row.
	before_runes := utf8_rune_count(transmute([]byte)draft[:cursor])
	total_runes := utf8_rune_count(transmute([]byte)draft)
	win_start := 0
	if before_runes >= avail {
		win_start = before_runes - avail + 1
	}
	win_end := min(win_start + avail, total_runes)

	vb := strings.builder_make(context.temp_allocator)
	ridx := 0
	for r in draft {
		if ridx >= win_start && ridx < win_end {
			switch r {
			case '\n', '\r':
				strings.write_rune(&vb, '↵')
			case '\t':
				strings.write_byte(&vb, ' ')
			case:
				strings.write_rune(&vb, r)
			}
		}
		ridx += 1
	}
	visible_draft := strings.to_string(vb)
	cursor_in_win := clamp(before_runes - win_start, 0, avail)

	fmt.sbprintf(body, "%s%s%s%s", ANSI_CYAN, ANSI_BOLD, prefix, ANSI_RESET)
	if len(visible_draft) == 0 {
		ph := placeholder
		if utf8_rune_count(transmute([]byte)ph) > avail {
			pb := strings.builder_make(context.temp_allocator)
			cnt := 0
			for r in ph {
				if cnt >= avail {
					break
				}
				strings.write_rune(&pb, r)
				cnt += 1
			}
			ph = strings.to_string(pb)
		}
		fmt.sbprintf(body, "%s%s%s%s", ANSI_MUTED, ANSI_ITALIC, ph, ANSI_RESET)
	} else {
		// Split visible_draft at cursor_in_win rune to highlight cursor position in bulk slices.
		caret_byte := -1
		caret_end := len(visible_draft)
		ri := 0
		for _, byte_off in visible_draft {
			if ri == cursor_in_win {
				caret_byte = byte_off
			} else if ri == cursor_in_win + 1 {
				caret_end = byte_off
				break
			}
			ri += 1
		}
		if caret_byte >= 0 {
			if caret_byte > 0 {
				strings.write_string(body, visible_draft[:caret_byte])
			}
			fmt.sbprintf(body, "\x1b[7m%s\x1b[27m", visible_draft[caret_byte:caret_end])
			if caret_end < len(visible_draft) {
				strings.write_string(body, visible_draft[caret_end:])
			}
		} else {
			strings.write_string(body, visible_draft)
			strings.write_string(body, "\x1b[7m \x1b[27m")
		}
	}
	strings.write_string(body, "\x1b[K")
}

// Erase the transient inline draft line (used when DECSTBM footer is disabled, e.g. Zellij/conhost)
// and restore the cursor to the active output line above it. Caller must hold app.ui.mu.
ui_inline_draft_hide_locked :: proc(ui: ^UI_State) -> bool {
	if !ui.inline_draft_shown || !ui.is_tty {
		return false
	}
	cols := max(terminal_columns(), 1)
	col := 0
	if ui.phase == .Text {
		cells := utf8_rune_count(transmute([]byte)strings.to_string(ui.md_line_buf))
		col = cells % cols
	} else if ui.phase == .Thinking {
		col = ui.thinking_col % cols
	}
	if col > 0 {
		fmt.printf("\r\x1b[2K\x1b[1A\r\x1b[%dC", col)
	} else {
		fmt.print("\r\x1b[2K\x1b[1A\r")
	}
	ui.inline_draft_shown = false
	_ = os.flush(os.stdout)
	return true
}

// Render a transient single-line queue input bar below the current output line when the
// pinned DECSTBM footer is unavailable (e.g. inside Zellij or legacy conhost).
// Caller must hold app.ui.mu.
ui_render_inline_draft_locked :: proc(app: ^App, skip_if_unchanged := false) {
	ui := &app.ui
	if ui.footer_active || !ui.is_tty || !app.task_capture.active {
		return
	}
	sync.mutex_lock(&app.queue_mu)
	qcount := len(app.queued_messages)
	draft := strings.clone(string(app.queued_draft[:]), context.temp_allocator)
	cursor := clamp(app.task_capture.cursor, 0, len(draft))
	sync.mutex_unlock(&app.queue_mu)

	if len(draft) == 0 && qcount == 0 {
		_ = ui_inline_draft_hide_locked(ui)
		if len(ui.inline_draft_last_frame) > 0 {
			delete(ui.inline_draft_last_frame, context.allocator)
			ui.inline_draft_last_frame = ""
		}
		return
	}

	cols := max(terminal_columns(), 20)
	prefix := "queue❯ "
	if qcount > 0 {
		prefix = fmt.tprintf("queue(%d)❯ ", qcount)
	}
	prefix_len := utf8_rune_count(transmute([]byte)prefix)
	placeholder := "(Enter=queue, Esc/↑=edit)" if qcount > 0 else "(type to queue…)"

	body := strings.builder_make(context.temp_allocator)
	ui_write_queue_input_line(&body, draft, cursor, cols, prefix, prefix_len, placeholder)
	frame_body := strings.to_string(body)

	if ui.inline_draft_shown && skip_if_unchanged && frame_body == ui.inline_draft_last_frame {
		return
	}
	if len(ui.inline_draft_last_frame) > 0 {
		delete(ui.inline_draft_last_frame, context.allocator)
	}
	ui.inline_draft_last_frame = strings.clone(frame_body, context.allocator)

	out := strings.builder_make(context.temp_allocator)
	strings.write_string(&out, "\x1b[?2026h\x1b[?7l")
	if ui.inline_draft_shown {
		strings.write_byte(&out, '\r')
	} else {
		if ui.cursor_drawn {
			ui_erase_cursor(ui)
		}
		strings.write_string(&out, "\r\n")
		ui.inline_draft_shown = true
	}
	strings.write_string(&out, frame_body)
	strings.write_string(&out, "\x1b[?7h\x1b[?2026l")
	fmt.print(strings.to_string(out))
	_ = os.flush(os.stdout)
}

ui_inline_draft_clear :: proc(app: ^App) {
	if app == nil {
		return
	}
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	_ = ui_inline_draft_hide_locked(&app.ui)
	if len(app.ui.inline_draft_last_frame) > 0 {
		delete(app.ui.inline_draft_last_frame, context.allocator)
		app.ui.inline_draft_last_frame = ""
	}
}

ui_refresh_task_footer :: proc(app: ^App, skip_if_unchanged := false) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	if app.ui.footer_active {
		ui_render_task_footer_locked(app, skip_if_unchanged)
	} else if app.task_capture.active && app.ui.is_tty {
		ui_render_inline_draft_locked(app, skip_if_unchanged)
	}
}

ui_queue_notice :: proc(app: ^App, msg: string, queue_len: int) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	if !app.ui.is_tty {
		return
	}
	if app.ui.footer_active {
		ui_render_task_footer_locked(app)
		return
	}
	_ = ui_inline_draft_hide_locked(&app.ui)
	preview := ui_single_line_preview(msg, context.temp_allocator)
	if len(preview) > 60 {
		preview = fmt.tprintf("%s…", preview[:60])
	}
	fmt.printf("  %s[queued #%d]%s %s%s%s\n", ANSI_CYAN, queue_len, ANSI_RESET, ANSI_MUTED, preview, ANSI_RESET)
	_ = os.flush(os.stdout)
}

format_tokens_short :: proc(n: i64, allocator := context.temp_allocator) -> string {
	if n >= 1_000_000 {
		return fmt.aprintf("%.2fM", f64(n) / 1_000_000.0, allocator = allocator)
	}
	if n >= 1_000 {
		return fmt.aprintf("%.1fk", f64(n) / 1_000.0, allocator = allocator)
	}
	return fmt.aprintf("%d", n, allocator = allocator)
}

format_duration_short :: proc(d: time.Duration, allocator := context.temp_allocator) -> string {
	if d <= 0 {
		return fmt.aprintf("0ms", allocator = allocator)
	}
	if d < time.Second {
		ms := int(d / time.Millisecond)
		return fmt.aprintf("%dms", ms, allocator = allocator)
	}
	if d < time.Minute {
		return fmt.aprintf("%.1fs", time.duration_seconds(d), allocator = allocator)
	}
	if d < time.Hour {
		mins := int(d / time.Minute)
		secs := int((d % time.Minute) / time.Second)
		return fmt.aprintf("%dm %02ds", mins, secs, allocator = allocator)
	}
	hours := int(d / time.Hour)
	mins := int((d % time.Hour) / time.Minute)
	secs := int((d % time.Minute) / time.Second)
	return fmt.aprintf("%dh %02dm %02ds", hours, mins, secs, allocator = allocator)
}

format_elapsed_live :: proc(d: time.Duration, allocator := context.temp_allocator) -> string {
	if d < 0 {
		d_clamped := time.Duration(0)
		return fmt.aprintf("%.1fs", time.duration_seconds(d_clamped), allocator = allocator)
	}
	if d < time.Minute {
		return fmt.aprintf("%.1fs", time.duration_seconds(d), allocator = allocator)
	}
	return format_duration_short(d, allocator)
}

// Render an 8-cell context usage gauge with semantic green/yellow/red threshold coloring.
ui_format_context_bar :: proc(pct: f64, width := 8, allocator := context.temp_allocator) -> (bar: string, color: string) {
	clamped := clamp(pct, 0.0, 100.0)
	w := max(width, 1)
	filled := int((clamped * f64(w) + 50.0) / 100.0)
	if clamped > 0.0 && filled == 0 {
		filled = 1
	}
	filled = clamp(filled, 0, w)

	b := strings.builder_make(allocator)
	for _ in 0 ..< filled {
		strings.write_string(&b, "▰")
	}
	for _ in filled ..< w {
		strings.write_string(&b, "▱")
	}
	if clamped >= 85.0 {
		color = ANSI_RED
	} else if clamped >= 60.0 {
		color = ANSI_YELLOW
	} else {
		color = ANSI_GREEN
	}
	return strings.to_string(b), color
}

@(private = "file")
ui_shorten_path :: proc(path: string, allocator := context.temp_allocator) -> string {
	if len(path) == 0 {
		return ""
	}
	norm, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	if home, herr := os.user_home_dir(context.temp_allocator); herr == nil && len(home) > 0 {
		norm_home, _ := strings.replace_all(home, "\\", "/", context.temp_allocator)
		norm_home = strings.trim_right(norm_home, "/")
		if len(norm_home) > 0 {
			if norm == norm_home {
				return strings.clone("~", allocator)
			}
			if strings.has_prefix(norm, norm_home) && len(norm) > len(norm_home) && norm[len(norm_home)] == '/' {
				return fmt.aprintf("~%s", norm[len(norm_home):], allocator = allocator)
			}
		}
	}
	return strings.clone(norm, allocator)
}

@(private = "file")
Status_Seg :: struct {
	text:  string,
	style: string,
	bold:  bool,
}

@(private = "file")
write_status_segs :: proc(out: ^strings.Builder, segs: []Status_Seg, max_cells: int) -> int {
	written := 0
	for seg in segs {
		if len(seg.text) == 0 {
			continue
		}
		if written >= max_cells {
			break
		}
		if seg.bold {
			strings.write_string(out, ANSI_BOLD)
		}
		if len(seg.style) > 0 {
			strings.write_string(out, seg.style)
		} else {
			strings.write_string(out, ANSI_FG_GRAY)
		}
		seg_cells := utf8_rune_count(transmute([]byte)seg.text)
		if written + seg_cells <= max_cells {
			strings.write_string(out, seg.text)
			written += seg_cells
		} else {
			rem := max_cells - written
			cnt := 0
			for r in seg.text {
				if cnt + 1 >= rem {
					strings.write_rune(out, '…')
					cnt += 1
					break
				}
				strings.write_rune(out, r)
				cnt += 1
			}
			written += cnt
		}
		if seg.bold {
			strings.write_string(out, "\x1b[22m")
		}
	}
	return written
}

ui_status_bar :: proc(app: ^App) {
	if !app.ui.is_tty {
		return
	}
	think := app.thinking_level if len(app.thinking_level) > 0 else "off"
	ctx_used := app.stats.context_tokens
	ctx_max := copilot_model_max_context(app)
	prov_tag := provider_name(auth_provider(app.auth)) if auth_has_credentials(app.auth) else (app.preferred_provider if len(app.preferred_provider) > 0 else "copilot")

	left := make([dynamic]Status_Seg, 0, 12, context.temp_allocator)
	append(&left, Status_Seg{text = " ", style = ANSI_FG_GRAY})
	append(&left, Status_Seg{text = fmt.tprintf("%s:", prov_tag), style = ANSI_MUTED})
	append(&left, Status_Seg{text = app.model, style = ANSI_CYAN, bold = true})
	append(&left, Status_Seg{text = " │ ", style = ANSI_MUTED})
	if think != "off" {
		append(&left, Status_Seg{text = fmt.tprintf("think:%s", think), style = ANSI_PURPLE})
	} else {
		append(&left, Status_Seg{text = "think:off", style = ANSI_MUTED})
	}
	append(&left, Status_Seg{text = " │ ", style = ANSI_MUTED})
	if ctx_max > 0 {
		pct := f64(ctx_used) * 100.0 / f64(ctx_max)
		bar, bar_col := ui_format_context_bar(pct, 8, context.temp_allocator)
		append(&left, Status_Seg{text = bar, style = bar_col})
		append(&left, Status_Seg{
			text  = fmt.tprintf(" %s/%s (%.0f%%)", format_tokens_short(ctx_used, context.temp_allocator), format_tokens_short(ctx_max, context.temp_allocator), pct),
			style = ANSI_FG_GRAY,
		})
	} else {
		append(&left, Status_Seg{
			text  = fmt.tprintf("ctx %s", format_tokens_short(ctx_used, context.temp_allocator)),
			style = ANSI_FG_GRAY,
		})
	}

	right := make([dynamic]Status_Seg, 0, 10, context.temp_allocator)
	append(&right, Status_Seg{text = fmt.tprintf("$%.4f", app.stats.total_cost_usd), style = ANSI_FG_GRAY})
	append(&right, Status_Seg{text = " │ ", style = ANSI_MUTED})
	append(&right, Status_Seg{text = fmt.tprintf("turns:%d", len(app.turns)), style = ANSI_FG_GRAY})
	if app.stats.last_response_duration > 0 {
		append(&right, Status_Seg{text = " │ ", style = ANSI_MUTED})
		append(&right, Status_Seg{text = format_duration_short(app.stats.last_response_duration, context.temp_allocator), style = ANSI_SKY})
	}
	qcount := app_queued_count(app)
	if qcount > 0 {
		append(&right, Status_Seg{text = " │ ", style = ANSI_MUTED})
		append(&right, Status_Seg{text = fmt.tprintf("queued:%d", qcount), style = ANSI_YELLOW, bold = true})
	}
	if len(app.session_id) > 0 {
		sid := app.session_id
		if len(sid) > 15 {
			sid = sid[:15]
		}
		append(&right, Status_Seg{text = " │ ", style = ANSI_MUTED})
		append(&right, Status_Seg{text = fmt.tprintf("sess:%s", sid), style = ANSI_MUTED})
	}
	append(&right, Status_Seg{text = " ", style = ANSI_FG_GRAY})

	left_cells := 0
	for s in left {
		left_cells += utf8_rune_count(transmute([]byte)s.text)
	}
	right_cells := 0
	for s in right {
		right_cells += utf8_rune_count(transmute([]byte)s.text)
	}

	cols := max(terminal_columns(), 10)
	out := strings.builder_make(context.temp_allocator)
	strings.write_byte(&out, '\n')
	strings.write_string(&out, ANSI_BG_DARK)
	if left_cells + right_cells + 2 <= cols {
		_ = write_status_segs(&out, left[:], cols)
		gap := cols - left_cells - right_cells
		for _ in 0 ..< gap {
			strings.write_byte(&out, ' ')
		}
		_ = write_status_segs(&out, right[:], cols)
	} else {
		// Narrow terminal: flow left + separator + right and truncate gracefully.
		combined := make([dynamic]Status_Seg, 0, len(left) + len(right) + 1, context.temp_allocator)
		append(&combined, ..left[:])
		append(&combined, Status_Seg{text = " │ ", style = ANSI_MUTED})
		append(&combined, ..right[:])
		used := write_status_segs(&out, combined[:], cols)
		for _ in used ..< cols {
			strings.write_byte(&out, ' ')
		}
	}
	strings.write_string(&out, ANSI_RESET)
	strings.write_byte(&out, '\n')
	fmt.print(strings.to_string(out))
	_ = os.flush(os.stdout)
}

ui_divider :: proc(width: int, is_tty: bool) {
	w := max(width, 4)
	if is_tty {
		fmt.printf("%s%s%s\n", ANSI_MUTED, strings.repeat("─", w, context.temp_allocator), ANSI_RESET)
	} else {
		fmt.println(strings.repeat("-", w, context.temp_allocator))
	}
}

ui_banner :: proc(app: ^App) {
	if !app.ui.is_tty {
		return
	}
	think := app.thinking_level if len(app.thinking_level) > 0 else "off"
	prov := provider_name(auth_provider(app.auth)) if auth_has_credentials(app.auth) else (app.preferred_provider if len(app.preferred_provider) > 0 else "copilot")
	theme := app.theme if len(app.theme) > 0 else "default"
	short_cwd := ui_shorten_path(app.cwd, context.temp_allocator)

	cols := terminal_columns()
	if cols < 48 {
		fmt.printf(
			"%s%s◈ mimir%s %s%s:%s  think=%s  %s%s\n",
			ANSI_CYAN, ANSI_BOLD, ANSI_RESET,
			ANSI_MUTED, prov, app.model, think, short_cwd, ANSI_RESET,
		)
		return
	}

	box_w := clamp(cols - 2, 48, 90)
	inner_w := box_w - 2 // space between │ and │

	// Top border: ╭─ ◈ mimir ───...─╮
	title_plain := "─ ◈ mimir "
	title_cells := utf8_rune_count(transmute([]byte)title_plain)
	top_fill := max(inner_w - title_cells, 1)
	fmt.printf(
		"%s╭─ %s%s◈ mimir%s %s%s╮%s\n",
		ANSI_MUTED, ANSI_CYAN, ANSI_BOLD, ANSI_RESET,
		ANSI_MUTED, strings.repeat("─", top_fill, context.temp_allocator), ANSI_RESET,
	)

	// Helper to print one padded card line with left & right segments
	print_card_row :: proc(inner_w: int, left_plain, left_styled, right_plain, right_styled: string) {
		lc := utf8_rune_count(transmute([]byte)left_plain)
		rc := utf8_rune_count(transmute([]byte)right_plain)
		if lc + rc + 4 <= inner_w {
			gap := inner_w - lc - rc - 4
			fmt.printf(
				"%s│%s  %s%s%s  %s│%s\n",
				ANSI_MUTED, ANSI_RESET,
				left_styled, strings.repeat(" ", gap, context.temp_allocator), right_styled,
				ANSI_MUTED, ANSI_RESET,
			)
		} else {
			// Truncate combined text if terminal is tight
			max_c := max(inner_w - 4, 4)
			trimmed := left_plain
			if lc > max_c {
				b := strings.builder_make(context.temp_allocator)
				cnt := 0
				for r in left_plain {
					if cnt + 1 >= max_c {
						strings.write_rune(&b, '…')
						break
					}
					strings.write_rune(&b, r)
					cnt += 1
				}
				trimmed = strings.to_string(b)
				lc = max_c
			}
			pad := max(inner_w - 4 - lc, 0)
			fmt.printf(
				"%s│%s  %s%s  %s│%s\n",
				ANSI_MUTED, ANSI_RESET,
				trimmed, strings.repeat(" ", pad, context.temp_allocator),
				ANSI_MUTED, ANSI_RESET,
			)
		}
	}

	// Row 1: provider · model  ...  think: X · theme: Y
	r1_left_plain := fmt.tprintf("%s · %s", prov, app.model)
	r1_left_styled := fmt.tprintf("%s%s%s %s·%s %s%s%s%s", ANSI_MUTED, prov, ANSI_RESET, ANSI_MUTED, ANSI_RESET, ANSI_BOLD, ANSI_CYAN, app.model, ANSI_RESET)
	think_col := ANSI_PURPLE if think != "off" else ANSI_MUTED
	r1_right_plain := fmt.tprintf("think:%s  theme:%s", think, theme)
	r1_right_styled := fmt.tprintf("%sthink:%s%s%s%s  %stheme:%s%s%s%s", ANSI_MUTED, ANSI_RESET, think_col, think, ANSI_RESET, ANSI_MUTED, ANSI_RESET, ANSI_SKY, theme, ANSI_RESET)
	print_card_row(inner_w, r1_left_plain, r1_left_styled, r1_right_plain, r1_right_styled)

	// Row 2: cwd  ...  /help · Tab · Ctrl-C
	r2_right_plain := "/help · Tab · Ctrl-C"
	r2_right_styled := fmt.tprintf("%s/help%s %s·%s %sTab%s %s·%s %sCtrl-C%s", ANSI_SKY, ANSI_RESET, ANSI_MUTED, ANSI_RESET, ANSI_SKY, ANSI_RESET, ANSI_MUTED, ANSI_RESET, ANSI_MUTED, ANSI_RESET)
	max_cwd := max(inner_w - utf8_rune_count(transmute([]byte)r2_right_plain) - 6, 12)
	cwd_display := short_cwd
	if utf8_rune_count(transmute([]byte)cwd_display) > max_cwd {
		// Keep trailing path segments so project folder stays visible.
		runes := make([dynamic]rune, 0, len(cwd_display), context.temp_allocator)
		for r in cwd_display {
			append(&runes, r)
		}
		if len(runes) > max_cwd && max_cwd > 2 {
			b := strings.builder_make(context.temp_allocator)
			strings.write_rune(&b, '…')
			for r in runes[len(runes) - (max_cwd - 1):] {
				strings.write_rune(&b, r)
			}
			cwd_display = strings.to_string(b)
		}
	}
	r2_left_styled := fmt.tprintf("%s%s%s", ANSI_FG_GRAY, cwd_display, ANSI_RESET)
	print_card_row(inner_w, cwd_display, r2_left_styled, r2_right_plain, r2_right_styled)

	// Bottom border: ╰───...─╯
	fmt.printf("%s╰%s╯%s\n", ANSI_MUTED, strings.repeat("─", inner_w, context.temp_allocator), ANSI_RESET)
}

ui_help_print :: proc(app: ^App) {
	Help_Item :: struct {
		cmd:  string,
		desc: string,
	}
	Help_Group :: struct {
		title: string,
		items: []Help_Item,
	}
	groups := [?]Help_Group{
		{
			title = "Model & Provider",
			items = {
				{"/model <id>", "Switch active model"},
				{"/models", "List available models"},
				{"/think <level>", "Set thinking effort (off|low|medium|high)"},
				{"/provider [name]", "Show or switch provider (copilot|gemini|sierra|ollama)"},
				{"/login [provider]", "Authenticate with a provider"},
			},
		},
		{
			title = "Session",
			items = {
				{"/sessions [query]", "List saved sessions"},
				{"/save [id]", "Save current session"},
				{"/restore [id|#|last]", "Restore a saved session"},
				{"/fork [turn#] [id]", "Fork session from a turn"},
				{"/rewind [turn#]", "Rewind conversation to a turn"},
				{"/export [file.md|html]", "Export conversation"},
				{"/compact [instr]", "Summarize older turns to free context"},
				{"/clear", "Clear current session"},
			},
		},
		{
			title = "Agents & Queue",
			items = {
				{"/subagent [opts] <prompt>", "Run an isolated sub-agent"},
				{"/parallel <t1> ;; <t2>", "Run multiple sub-agents in parallel"},
				{"/queue [clear|pop]", "Inspect or manage queued messages"},
			},
		},
		{
			title = "Appearance & Config",
			items = {
				{"/theme [name]", "List or switch color theme"},
				{"/sudo [ask|auto|off|nopasswd]", "Configure bash sudo mode"},
				{"/notify [auto|on|off|test]", "Configure or test completion alerts"},
				{"/settings", "Show active configuration"},
				{"/save-settings", "Persist current settings"},
				{"/system-prompt", "Print effective system prompt"},
				{"/quit", "Exit mimir"},
			},
		},
	}

	if !app.ui.is_tty {
		for g in groups {
			fmt.printf("%s:\n", g.title)
			for item in g.items {
				fmt.printf("  %-26s %s\n", item.cmd, item.desc)
			}
		}
		return
	}

	for g, gi in groups {
		if gi > 0 {
			fmt.println()
		}
		fmt.printf("%s%s%s%s\n", ANSI_BOLD, ANSI_CYAN, g.title, ANSI_RESET)
		for item in g.items {
			fmt.printf("  %s%-26s%s %s%s%s\n", ANSI_SKY, item.cmd, ANSI_RESET, ANSI_MUTED, item.desc, ANSI_RESET)
		}
	}
}

ui_prompt :: proc(app: ^App) {
	if app.ui.is_tty {
		fmt.printf("%s%s❯%s ", ANSI_CYAN, ANSI_BOLD, ANSI_RESET)
		_ = os.flush(os.stdout)
	}
}

ui_error :: proc(app: ^App, msg: string) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	_ = ui_inline_draft_hide_locked(&app.ui)
	if app.ui.is_tty {
		fmt.eprintf("%s%s✗ error:%s %s\n", ANSI_RED, ANSI_BOLD, ANSI_RESET, msg)
	} else {
		fmt.eprintln("error:", msg)
	}
}

ui_info :: proc(app: ^App, format: string, args: ..any) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	_ = ui_inline_draft_hide_locked(&app.ui)
	if app.ui.is_tty {
		fmt.print(ANSI_MUTED)
		fmt.printf(format, ..args)
		fmt.println(ANSI_RESET)
	} else {
		fmt.printf(format, ..args)
		fmt.println()
	}
}
