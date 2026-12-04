package mimir

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:terminal"
import "core:time"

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

// Blinking block cursor drawn while streaming / waiting for tokens.
UI_CURSOR_GLYPH :: "▌"

UI_Phase :: enum {
	Idle,
	Waiting,
	Thinking,
	Text,
}

UI_State :: struct {
	mu:              sync.Mutex,
	is_tty:          bool,
	phase:           UI_Phase,
	cursor_drawn:    bool,
	cursor_on:       bool,
	last_blink_ns:   i64,
	footer_active:     bool,
	footer_suspended:  bool,
	footer_rows:       int,
	footer_cols:       int,
	footer_last_frame: string,
	task_running:    bool,
	task_start_tick: time.Tick,
	live_tool_shown: bool,
	md_line_buf:     strings.Builder,
	md_in_code:      bool,
	md_code_lang:    string,
}

ui_init :: proc() -> UI_State {
	is_term := terminal.is_terminal(os.stdout)
	if is_term {
		is_term = platform_console_init()
	}
	return UI_State{
		is_tty      = is_term,
		md_line_buf = strings.builder_make(context.allocator),
	}
}

ui_destroy :: proc(ui: ^UI_State) {
	strings.builder_destroy(&ui.md_line_buf)
	if len(ui.md_code_lang) > 0 {
		delete(ui.md_code_lang, context.allocator)
		ui.md_code_lang = ""
	}
	if len(ui.footer_last_frame) > 0 {
		delete(ui.footer_last_frame, context.allocator)
		ui.footer_last_frame = ""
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

ui_stream_begin :: proc(app: ^App) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	ui := &app.ui
	ui.phase = .Waiting
	ui.cursor_drawn = false
	ui.cursor_on = true
	ui.last_blink_ns = time.now()._nsec
	strings.builder_reset(&ui.md_line_buf)
	ui.md_in_code = false
	if len(ui.md_code_lang) > 0 {
		delete(ui.md_code_lang, context.allocator)
		ui.md_code_lang = ""
	}
	if ui.is_tty {
		fmt.printf("%s… %s", ANSI_DIM, ANSI_RESET)
		ui_draw_cursor(ui, true)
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
	if ui.phase == .Waiting && ui.is_tty {
		fmt.print(ANSI_CLR_LN)
		ui.cursor_drawn = false
	} else {
		ui_erase_cursor(ui)
	}
	if ui.phase != .Thinking {
		ui.phase = .Thinking
		if ui.is_tty {
			fmt.printf("%s%s[thinking] ", ANSI_DIM, ANSI_ITALIC)
		} else {
			fmt.print("[thinking] ")
		}
	}
	if ui.is_tty {
		fmt.printf("%s%s%s%s", ANSI_DIM, ANSI_ITALIC, delta, ANSI_RESET)
		ui_draw_cursor(ui, true)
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
ui_render_inline_markdown :: proc(line: string, b: ^strings.Builder) {
	i := 0
	n := len(line)
	for i < n {
		// Inline code: `...`
		if line[i] == '`' {
			if close := strings.index_byte(line[i + 1:], '`'); close >= 0 {
				strings.write_string(b, ANSI_BG_CODE)
				strings.write_string(b, ANSI_CYAN)
				strings.write_string(b, line[i + 1 : i + 1 + close])
				strings.write_string(b, ANSI_RESET)
				i += close + 2
				continue
			}
		}
		// Links: [label](url)
		if line[i] == '[' {
			if close_br := strings.index_byte(line[i + 1:], ']'); close_br > 0 {
				after_br := i + 1 + close_br + 1
				if after_br < n && line[after_br] == '(' {
					if close_par := strings.index_byte(line[after_br + 1:], ')'); close_par > 0 {
						label := line[i + 1 : i + 1 + close_br]
						url := line[after_br + 1 : after_br + 1 + close_par]
						strings.write_string(b, ANSI_UNDERLINE)
						strings.write_string(b, ANSI_SKY)
						strings.write_string(b, label)
						strings.write_string(b, ANSI_RESET)
						strings.write_string(b, ANSI_DIM)
						strings.write_string(b, " (")
						strings.write_string(b, url)
						strings.write_string(b, ")")
						strings.write_string(b, ANSI_RESET)
						i = after_br + 1 + close_par + 1
						continue
					}
				}
			}
		}
		// Bold: **...**
		if i + 1 < n && line[i] == '*' && line[i + 1] == '*' {
			if close := strings.index(line[i + 2:], "**"); close > 0 {
				strings.write_string(b, ANSI_BOLD)
				strings.write_string(b, line[i + 2 : i + 2 + close])
				strings.write_string(b, ANSI_RESET)
				i += close + 4
				continue
			}
		}
		// Strikethrough: ~~...~~
		if i + 1 < n && line[i] == '~' && line[i + 1] == '~' {
			if close := strings.index(line[i + 2:], "~~"); close > 0 {
				strings.write_string(b, ANSI_DIM)
				strings.write_string(b, ANSI_STRIKE)
				strings.write_string(b, line[i + 2 : i + 2 + close])
				strings.write_string(b, ANSI_RESET)
				i += close + 4
				continue
			}
		}
		// Italic: *...* (avoid matching list markers or spaces next to *)
		if line[i] == '*' && i + 1 < n && line[i + 1] != ' ' && line[i + 1] != '*' {
			if close := strings.index_byte(line[i + 1:], '*'); close > 0 && line[i + close] != ' ' {
				strings.write_string(b, ANSI_ITALIC)
				strings.write_string(b, line[i + 1 : i + 1 + close])
				strings.write_string(b, ANSI_RESET)
				i += close + 2
				continue
			}
		}
		strings.write_byte(b, line[i])
		i += 1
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
		if in_code^ {
			lang_label := strings.trim_space(trimmed[3:])
			if len(lang_label) > 0 {
				return fmt.aprintf("%s%s─── %s%s%s %s───%s", indent, ANSI_DIM, ANSI_YELLOW, lang_label, ANSI_RESET, ANSI_DIM, ANSI_RESET, allocator = allocator)
			}
			return fmt.aprintf("%s%s──────────%s", indent, ANSI_DIM, ANSI_RESET, allocator = allocator)
		}
		return fmt.aprintf("%s%s──────────%s", indent, ANSI_DIM, ANSI_RESET, allocator = allocator)
	}
	if in_code^ {
		b := strings.builder_make(allocator)
		lang := code_lang^ if code_lang != nil else ""
		ui_highlight_code_line(line, lang, &b)
		return strings.to_string(b)
	}
	// Horizontal rules: --- / *** / ___
	if is_markdown_hr(trimmed) {
		return fmt.aprintf("%s%s────────────────────────────────────%s", indent, ANSI_DIM, ANSI_RESET, allocator = allocator)
	}
	// ATX headings: # .. ###### with tiered colors
	if len(trimmed) > 1 && trimmed[0] == '#' {
		hashes := 0
		for hashes < len(trimmed) && hashes < 6 && trimmed[hashes] == '#' {
			hashes += 1
		}
		if hashes < len(trimmed) && trimmed[hashes] == ' ' {
			h_col := ANSI_CYAN
			switch hashes {
			case 1:
				h_col = ANSI_MAGENTA
			case 2:
				h_col = ANSI_CYAN
			case 3:
				h_col = ANSI_YELLOW
			case:
				h_col = ANSI_GREEN
			}
			return fmt.aprintf("%s%s%s%s", ANSI_BOLD, h_col, line, ANSI_RESET, allocator = allocator)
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
		strings.write_string(&b, ANSI_ITALIC)
		ui_render_inline_markdown(rest, &b)
		strings.write_string(&b, ANSI_RESET)
		return strings.to_string(b)
	}
	// Markdown tables
	if strings.has_prefix(trimmed, "|") && strings.has_suffix(strings.trim_right(trimmed, " \t"), "|") {
		if is_markdown_table_sep(trimmed) {
			return fmt.aprintf("%s%s%s%s", indent, ANSI_DIM, trimmed, ANSI_RESET, allocator = allocator)
		}
		b := strings.builder_make(allocator)
		strings.write_string(&b, indent)
		parts := strings.split(trimmed, "|", context.temp_allocator)
		for part, pi in parts {
			if pi > 0 {
				strings.write_string(&b, ANSI_DIM)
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

ui_stream_text :: proc(app: ^App, delta: string) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	ui := &app.ui
	if ui.phase == .Waiting && ui.is_tty {
		fmt.print(ANSI_CLR_LN)
		ui.cursor_drawn = false
	} else {
		ui_erase_cursor(ui)
	}
	if ui.phase == .Thinking {
		fmt.println()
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
			ui_clear_streamed_line(already_printed)
			strings.write_string(&ui.md_line_buf, rest[:nl])
			full_line := strings.to_string(ui.md_line_buf)
			formatted := ui_format_markdown_line(full_line, &ui.md_in_code, context.temp_allocator, &ui.md_code_lang)
			fmt.printf("%s\n", formatted)
			strings.builder_reset(&ui.md_line_buf)
			rest = rest[nl + 1:]
		} else {
			strings.write_string(&ui.md_line_buf, rest)
			if ui.md_in_code {
				fmt.printf("%s%s%s", ANSI_FG_GRAY, rest, ANSI_RESET)
			} else {
				fmt.print(rest)
			}
			break
		}
	}
	ui_draw_cursor(ui, true)
	ui.cursor_on = true
	ui.last_blink_ns = time.now()._nsec
}

ui_stream_end :: proc(app: ^App) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	ui := &app.ui
	if ui.phase == .Waiting && ui.is_tty {
		fmt.print(ANSI_CLR_LN)
		ui.cursor_drawn = false
	} else {
		ui_erase_cursor(ui)
		if ui.phase == .Text && ui.is_tty && strings.builder_len(ui.md_line_buf) > 0 {
			full_line := strings.to_string(ui.md_line_buf)
			ui_clear_streamed_line(full_line)
			formatted := ui_format_markdown_line(full_line, &ui.md_in_code, context.temp_allocator, &ui.md_code_lang)
			fmt.printf("%s\n", formatted)
			strings.builder_reset(&ui.md_line_buf)
		} else if ui.phase == .Thinking || ui.phase == .Text {
			fmt.println()
		}
	}
	ui.md_in_code = false
	if len(ui.md_code_lang) > 0 {
		delete(ui.md_code_lang, context.allocator)
		ui.md_code_lang = ""
	}
	ui.phase = .Idle
	_ = os.flush(os.stdout)
}

ui_tool_call :: proc(app: ^App, call: Tool_Call) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	preview := call.arguments
	if len(preview) > 120 {
		preview = fmt.tprintf("%s…", preview[:120])
	}
	if app.ui.is_tty {
		fmt.printf("%s%s⚙ %s%s %s%s%s\n", ANSI_YELLOW, ANSI_BOLD, call.name, ANSI_RESET, ANSI_DIM, preview, ANSI_RESET)
	} else {
		fmt.printf("[tool] %s %s\n", call.name, preview)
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
	fmt.printf("%s  %s⋯ %s%s", ANSI_CLR_LN, ANSI_DIM, preview, ANSI_RESET)
	app.ui.live_tool_shown = true
	_ = os.flush(os.stdout)
}

ui_tool_live_clear :: proc(app: ^App) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	if app.ui.is_tty && app.ui.live_tool_shown {
		fmt.print(ANSI_CLR_LN)
		app.ui.live_tool_shown = false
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
	rest := text
	for raw_line in strings.split_lines_iterator(&rest) {
		line := strings.trim_suffix(raw_line, "\r")
		formatted := ui_format_markdown_line(line, &in_code, context.temp_allocator, &code_lang)
		fmt.println(formatted)
	}
	_ = os.flush(os.stdout)
}

ui_subagent_event :: proc(app: ^App, label: string, status: string, is_error := false) {
	if app == nil {
		return
	}
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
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
		fmt.printf("  %s↳ [%s]%s %s%s%s\n", col, clean_label, ANSI_RESET, ANSI_DIM, clean_status, ANSI_RESET)
	} else {
		fmt.printf("  [subagent:%s] %s\n", clean_label, clean_status)
	}
	_ = os.flush(os.stdout)
}

ui_tool_result :: proc(app: ^App, name, output: string, is_error: bool) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	if app.ui.is_tty && app.ui.live_tool_shown {
		fmt.print(ANSI_CLR_LN)
		app.ui.live_tool_shown = false
	}
	first_line := output
	if nl := strings.index_byte(output, '\n'); nl >= 0 {
		first_line = output[:nl]
	}
	if len(first_line) > 100 {
		first_line = fmt.tprintf("%s…", first_line[:100])
	}
	line_count := strings.count(output, "\n") + 1
	if app.ui.is_tty {
		color := ANSI_RED if is_error else ANSI_GREEN
		icon := "✗" if is_error else "✓"
		fmt.printf("  %s%s %s%s %s(%d lines: %s)%s\n", color, icon, name, ANSI_RESET, ANSI_DIM, line_count, first_line, ANSI_RESET)
		if name == "edit" && !is_error && strings.contains(output, "\n@@ ") {
			diff_lines := strings.split_lines(output, context.temp_allocator)
			for dl, idx in diff_lines {
				if idx == 0 {
					continue
				}
				if idx > 16 {
					fmt.printf("    %s… (%d more diff lines)%s\n", ANSI_DIM, len(diff_lines) - idx, ANSI_RESET)
					break
				}
				if strings.has_prefix(dl, "@@") {
					fmt.printf("    %s%s%s\n", ANSI_CYAN, dl, ANSI_RESET)
				} else if strings.has_prefix(dl, "+") {
					fmt.printf("    %s%s%s\n", ANSI_GREEN, dl, ANSI_RESET)
				} else if strings.has_prefix(dl, "-") {
					fmt.printf("    %s%s%s\n", ANSI_RED, dl, ANSI_RESET)
				} else {
					fmt.printf("    %s%s%s\n", ANSI_DIM, dl, ANSI_RESET)
				}
			}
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

	// Row H-1: queue header / separator bar
	elapsed_str := ""
	if ui.task_running {
		elapsed_str = format_elapsed_live(time.tick_since(ui.task_start_tick), context.temp_allocator)
	}
	header_text: string
	if qcount > 0 {
		preview := ui_single_line_preview(next_q, context.temp_allocator)
		max_prev := max(cols - 48, 12)
		if len(preview) > max_prev {
			preview = fmt.tprintf("%s…", preview[:max_prev])
		}
		if len(elapsed_str) > 0 {
			header_text = fmt.tprintf(" %s │ queued (%d) │ next: %s │ Enter=queue Esc/↑=edit ", elapsed_str, qcount, preview)
		} else {
			header_text = fmt.tprintf(" queued (%d) │ next: %s │ Enter=queue Esc/↑=edit ", qcount, preview)
		}
	} else {
		if len(elapsed_str) > 0 {
			header_text = fmt.tprintf(" working… %s │ type below & press Enter to steer/queue (Ctrl-C cancels) ", elapsed_str)
		} else {
			header_text = " working… type below & press Enter to steer/queue (Ctrl-C cancels) "
		}
	}
	header_cells := utf8_rune_count(transmute([]byte)header_text)
	if header_cells > cols && cols > 4 {
		b := strings.builder_make(context.temp_allocator)
		cnt := 0
		for r in header_text {
			if cnt + 1 >= cols {
				strings.write_rune(&b, '…')
				break
			}
			strings.write_rune(&b, r)
			cnt += 1
		}
		header_text = strings.to_string(b)
	}

	// Row H: live input prompt "> " + scrollable window around cursor so long drafts never wrap footer
	prefix :: "queue> "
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
	fmt.sbprintf(&body, "\x1b[%d;1H%s%s%s\x1b[K%s", rows - 1, ANSI_BG_DARK, ANSI_FG_GRAY, header_text, ANSI_RESET)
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
		fmt.sbprintf(&body, "%s%s%s%s", ANSI_DIM, ANSI_ITALIC, placeholder, ANSI_RESET)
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

ui_refresh_task_footer :: proc(app: ^App, skip_if_unchanged := false) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	ui_render_task_footer_locked(app, skip_if_unchanged)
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
	preview := ui_single_line_preview(msg, context.temp_allocator)
	if len(preview) > 60 {
		preview = fmt.tprintf("%s…", preview[:60])
	}
	fmt.printf("  %s[queued #%d]%s %s%s%s\n", ANSI_CYAN, queue_len, ANSI_RESET, ANSI_DIM, preview, ANSI_RESET)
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

ui_status_bar :: proc(app: ^App) {
	if !app.ui.is_tty {
		return
	}
	think := app.thinking_level if len(app.thinking_level) > 0 else "off"
	ctx_used := app.stats.context_tokens
	ctx_max := copilot_model_max_context(app)

	ctx_str: string
	if ctx_max > 0 {
		pct := f64(ctx_used) * 100.0 / f64(ctx_max)
		ctx_str = fmt.tprintf(
			"ctx %s/%s (%.1f%%)",
			format_tokens_short(ctx_used, context.temp_allocator),
			format_tokens_short(ctx_max, context.temp_allocator),
			pct,
		)
	} else {
		ctx_str = fmt.tprintf("ctx %s", format_tokens_short(ctx_used, context.temp_allocator))
	}

	cost_str := fmt.tprintf("$%.4f", app.stats.total_cost_usd)
	time_part := ""
	if app.stats.last_response_duration > 0 {
		time_part = fmt.tprintf(" │ %s", format_duration_short(app.stats.last_response_duration, context.temp_allocator))
	}
	queue_part := ""
	qcount := app_queued_count(app)
	if qcount > 0 {
		queue_part = fmt.tprintf(" │ queued:%d", qcount)
	}
	sess_part := ""
	if len(app.session_id) > 0 {
		sid := app.session_id
		if len(sid) > 15 {
			sid = sid[:15]
		}
		sess_part = fmt.tprintf(" │ sess:%s", sid)
	}

	prov_tag := provider_name(auth_provider(app.auth)) if auth_has_credentials(app.auth) else (app.preferred_provider if len(app.preferred_provider) > 0 else "copilot")
	raw_text := fmt.tprintf(
		" %s:%s │ think:%s │ %s │ %s │ turns:%d%s%s%s ",
		prov_tag,
		app.model,
		think,
		ctx_str,
		cost_str,
		len(app.turns),
		time_part,
		queue_part,
		sess_part,
	)

	cols := terminal_columns()
	// Count visual cells (UTF-8 rune count for single-width chars like │).
	text_cells := utf8_rune_count(transmute([]byte)raw_text)
	if text_cells > cols && cols > 4 {
		// Truncate gracefully on rune boundary if terminal is narrow.
		b := strings.builder_make(context.temp_allocator)
		count := 0
		for r in raw_text {
			if count + 1 >= cols {
				strings.write_rune(&b, '…')
				break
			}
			strings.write_rune(&b, r)
			count += 1
		}
		raw_text = strings.to_string(b)
		text_cells = count + 1
	}

	pad := max(cols - text_cells, 0)
	padding := strings.repeat(" ", pad, context.temp_allocator)
	fmt.printf("\n%s%s%s%s%s\n", ANSI_BG_DARK, ANSI_FG_GRAY, raw_text, padding, ANSI_RESET)
	_ = os.flush(os.stdout)
}

ui_banner :: proc(app: ^App) {
	if app.ui.is_tty {
		think := app.thinking_level if len(app.thinking_level) > 0 else "off"
		prov := provider_name(auth_provider(app.auth)) if auth_has_credentials(app.auth) else (app.preferred_provider if len(app.preferred_provider) > 0 else "copilot")
		fmt.printf(
			"%s%smimir%s %sprovider=%s  model=%s  thinking=%s  cwd=%s  (/help for commands, Tab to autocomplete)%s\n",
			ANSI_CYAN, ANSI_BOLD, ANSI_RESET,
			ANSI_DIM, prov, app.model, think, app.cwd, ANSI_RESET,
		)
	}
}

ui_prompt :: proc(app: ^App) {
	if app.ui.is_tty {
		fmt.printf("%s%s>%s ", ANSI_CYAN, ANSI_BOLD, ANSI_RESET)
		_ = os.flush(os.stdout)
	}
}

ui_error :: proc(app: ^App, msg: string) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	if app.ui.is_tty {
		fmt.eprintf("%serror:%s %s\n", ANSI_RED, ANSI_RESET, msg)
	} else {
		fmt.eprintln("error:", msg)
	}
}

ui_info :: proc(app: ^App, format: string, args: ..any) {
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	if app.ui.is_tty {
		fmt.print(ANSI_DIM)
		fmt.printf(format, ..args)
		fmt.println(ANSI_RESET)
	} else {
		fmt.printf(format, ..args)
		fmt.println()
	}
}
