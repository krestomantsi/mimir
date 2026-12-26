package mimir

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

Notify_Mode :: enum {
	Auto,
	On,
	Off,
}

notify_mode_name :: proc(mode: Notify_Mode) -> string {
	switch mode {
	case .Auto: return "auto"
	case .On:   return "on"
	case .Off:  return "off"
	}
	return "auto"
}

parse_notify_mode :: proc(s: string) -> (mode: Notify_Mode, ok: bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "auto", "default":
		return .Auto, true
	case "on", "true", "yes", "enabled", "always":
		return .On, true
	case "off", "false", "no", "disabled", "none":
		return .Off, true
	}
	return .Auto, false
}

// Terminal multiplexer / host app detected at launch.
// Flags are independent because Zellij can run nested inside herdr-app or herdr.
Term_Env :: struct {
	in_zellij:    bool,
	in_herdr_app: bool, // herdr-app / herdr-core (hc) — sets HC_TERMINAL_ID, supports OSC 7501
	in_herdr_tui: bool, // standalone herdr TUI — sets HERDR_ENV=1 / HERDR_PANE_ID
}

term_env_from_values :: proc(
	zellij, zellij_session, zellij_pane: string,
	hc_terminal_id: string,
	herdr_env, herdr_pane: string,
) -> Term_Env {
	return Term_Env{
		in_zellij    = len(zellij) > 0 || len(zellij_session) > 0 || len(zellij_pane) > 0,
		in_herdr_app = len(hc_terminal_id) > 0,
		in_herdr_tui = herdr_env == "1" || len(herdr_pane) > 0,
	}
}

detect_term_env :: proc() -> Term_Env {
	return term_env_from_values(
		zellij         = os.get_env("ZELLIJ", context.temp_allocator),
		zellij_session = os.get_env("ZELLIJ_SESSION_NAME", context.temp_allocator),
		zellij_pane    = os.get_env("ZELLIJ_PANE_ID", context.temp_allocator),
		hc_terminal_id = os.get_env("HC_TERMINAL_ID", context.temp_allocator),
		herdr_env      = os.get_env("HERDR_ENV", context.temp_allocator),
		herdr_pane     = os.get_env("HERDR_PANE_ID", context.temp_allocator),
	)
}

term_env_has_host :: proc(env: Term_Env) -> bool {
	return env.in_zellij || env.in_herdr_app || env.in_herdr_tui
}

term_env_describe :: proc(env: Term_Env, allocator := context.temp_allocator) -> string {
	parts := make([dynamic]string, 0, 3, context.temp_allocator)
	if env.in_zellij {
		append(&parts, "zellij")
	}
	if env.in_herdr_app {
		append(&parts, "herdr-app")
	}
	if env.in_herdr_tui {
		append(&parts, "herdr")
	}
	if len(parts) == 0 {
		return "none"
	}
	return strings.join(parts[:], ", ", allocator)
}

Herdr_Status :: enum {
	Idle,
	Working,
	Done,
	Blocked,
	Error,
}

herdr_status_name :: proc(status: Herdr_Status) -> string {
	switch status {
	case .Idle:    return "idle"
	case .Working: return "working"
	case .Done:    return "done"
	case .Blocked: return "blocked"
	case .Error:   return "error"
	}
	return "idle"
}

// Formats an OSC 7501 agent status report understood by herdr-core / herdr-app.
format_osc_7501 :: proc(status: Herdr_Status, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("\x1b]7501;state=%s\x1b\\", herdr_status_name(status), allocator = allocator)
}

// Formats a standard OSC 9 terminal notification with control characters stripped.
format_osc_9 :: proc(message: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "\x1b]9;")
	for i := 0; i < len(message); i += 1 {
		ch := message[i]
		if ch == '\r' || ch == '\n' || ch == '\t' {
			strings.write_byte(&b, ' ')
		} else if ch >= 0x20 && ch != 0x7f {
			strings.write_byte(&b, ch)
		}
	}
	strings.write_string(&b, "\x1b\\")
	return strings.to_string(b)
}

format_notify_summary :: proc(ok, cancelled: bool, elapsed: time.Duration, allocator := context.temp_allocator) -> string {
	base := "Cancelled" if cancelled else ("Response ready" if ok else "Response failed")
	if elapsed >= time.Second {
		dur := format_duration_short(elapsed, context.temp_allocator)
		return fmt.aprintf("%s (%s)", base, dur, allocator = allocator)
	}
	return strings.clone(base, allocator)
}

notify_should_emit :: proc(app: ^App) -> bool {
	if app == nil || app.parent_app != nil || !app.ui.is_tty {
		return false
	}
	switch app.notify_mode {
	case .Off:
		return false
	case .On:
		return true
	case .Auto:
		return term_env_has_host(app.ui.term_env)
	}
	return false
}

@(private = "file")
notify_emit_osc :: proc(app: ^App, seq: string) {
	if app == nil || !app.ui.is_tty || len(seq) == 0 {
		return
	}
	sync.mutex_lock(&app.ui.mu)
	defer sync.mutex_unlock(&app.ui.mu)
	fmt.print(seq)
	_ = os.flush(os.stdout)
}

@(private = "file")
notify_run_quiet :: proc(argv: []string) -> bool {
	if len(argv) == 0 {
		return false
	}
	null_path := "NUL" when ODIN_OS == .Windows else "/dev/null"
	null_r, rerr := os.open(null_path, {.Read})
	defer if rerr == nil {
		_ = os.close(null_r)
	}
	null_w, werr := os.open(null_path, {.Write})
	defer if werr == nil {
		_ = os.close(null_w)
	}
	p, serr := os.process_start({
		command = argv,
		stdin   = null_r if rerr == nil else nil,
		stdout  = null_w if werr == nil else nil,
		stderr  = null_w if werr == nil else nil,
	})
	if serr != nil {
		return false
	}
	state, werr2 := os.process_wait(p, timeout = 2 * time.Second)
	if werr2 != nil {
		_ = os.process_kill(p)
		_, _ = os.process_wait(p, timeout = 1 * time.Second)
		return false
	}
	return state.exited && state.exit_code == 0
}

notify_herdr_status :: proc(app: ^App, status: Herdr_Status) {
	if app == nil || app.parent_app != nil || !app.ui.is_tty || app.notify_mode == .Off {
		return
	}
	if !app.ui.term_env.in_herdr_app {
		return
	}
	notify_emit_osc(app, format_osc_7501(status, context.temp_allocator))
}

SUDO_NOTIFY_CMD_MAX_LEN :: 80

format_sudo_notify_summary :: proc(command: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(context.temp_allocator)
	prev_space := false
	trimmed := strings.trim_space(command)
	for r in trimmed {
		if r == '\r' || r == '\n' || r == '\t' || r == ' ' {
			if !prev_space && strings.builder_len(b) > 0 {
				strings.write_byte(&b, ' ')
				prev_space = true
			}
		} else if r >= 0x20 && r != 0x7f {
			strings.write_rune(&b, r)
			prev_space = false
		}
	}
	clean := strings.trim_space(strings.to_string(b))
	if len(clean) == 0 {
		return strings.clone("Sudo approval needed", allocator)
	}
	if len(clean) > SUDO_NOTIFY_CMD_MAX_LEN {
		cut := SUDO_NOTIFY_CMD_MAX_LEN - 3
		for cut > 0 && (clean[cut] & 0xC0) == 0x80 {
			cut -= 1
		}
		return fmt.aprintf("Sudo approval needed: %s...", clean[:cut], allocator = allocator)
	}
	return fmt.aprintf("Sudo approval needed: %s", clean, allocator = allocator)
}

notify_response_started :: proc(app: ^App) {
	notify_herdr_status(app, .Working)
}

notify_sudo_requested :: proc(app: ^App, command: string) {
	if !notify_should_emit(app) {
		return
	}
	env := app.ui.term_env
	summary := format_sudo_notify_summary(command, context.temp_allocator)

	if env.in_herdr_app {
		notify_emit_osc(app, format_osc_7501(.Blocked, context.temp_allocator))
	}
	if env.in_zellij {
		_ = notify_run_quiet({"zellij", "prompt", "notify", summary, "--title", "mimir", "--timeout", "10s"})
	}
	if env.in_herdr_tui {
		_ = notify_run_quiet({"herdr", "notification", "show", "mimir", "--body", summary, "--sound", "request"})
	}
	if !term_env_has_host(env) && app.notify_mode == .On {
		notify_emit_osc(app, format_osc_9(fmt.tprintf("mimir: %s", summary), context.temp_allocator))
	}
}

notify_response_done :: proc(app: ^App, ok: bool, cancelled: bool, elapsed: time.Duration) {
	if !notify_should_emit(app) {
		return
	}
	env := app.ui.term_env
	summary := format_notify_summary(ok, cancelled, elapsed, context.temp_allocator)

	if env.in_herdr_app {
		st := Herdr_Status.Idle if cancelled else (Herdr_Status.Done if ok else Herdr_Status.Error)
		notify_emit_osc(app, format_osc_7501(st, context.temp_allocator))
	}
	if cancelled {
		return
	}
	if env.in_zellij {
		_ = notify_run_quiet({"zellij", "prompt", "notify", summary, "--title", "mimir", "--timeout", "5s"})
	}
	if env.in_herdr_tui {
		sound := "done" if ok else "request"
		_ = notify_run_quiet({"herdr", "notification", "show", "mimir", "--body", summary, "--sound", sound})
	}
	if !term_env_has_host(env) && app.notify_mode == .On {
		notify_emit_osc(app, format_osc_9(fmt.tprintf("mimir: %s", summary), context.temp_allocator))
	}
}

notify_send_test :: proc(app: ^App, allocator := context.temp_allocator) -> string {
	if app == nil || !app.ui.is_tty {
		return "skipped (stdout is not a TTY)"
	}
	env := app.ui.term_env
	sent := make([dynamic]string, 0, 3, context.temp_allocator)
	if env.in_herdr_app {
		notify_emit_osc(app, format_osc_7501(.Done, context.temp_allocator))
		append(&sent, "herdr-app (OSC 7501 done)")
	}
	if env.in_zellij {
		if notify_run_quiet({"zellij", "prompt", "notify", "Test notification from mimir", "--title", "mimir", "--timeout", "5s"}) {
			append(&sent, "zellij (zellij prompt notify)")
		} else {
			append(&sent, "zellij (failed: zellij CLI unavailable or unsupported)")
		}
	}
	if env.in_herdr_tui {
		if notify_run_quiet({"herdr", "notification", "show", "mimir", "--body", "Test notification from mimir", "--sound", "done"}) {
			append(&sent, "herdr (herdr notification show)")
		} else {
			append(&sent, "herdr (failed: herdr CLI unavailable)")
		}
	}
	if len(sent) == 0 {
		notify_emit_osc(app, format_osc_9("mimir: Test notification", context.temp_allocator))
		append(&sent, "terminal (OSC 9)")
	}
	return strings.join(sent[:], ", ", allocator)
}
