#+build !windows
package mimir

import "base:intrinsics"
import "core:c"
import "core:os"
import "core:sys/posix"
import "core:time"

when ODIN_OS == .Darwin {
	foreign import libc_ioctl "system:System"
	TIOCGWINSZ_CMD :: c.ulong(0x40087468)
} else {
	foreign import libc_ioctl "system:c"
	TIOCGWINSZ_CMD :: c.ulong(0x5413)
}

foreign libc_ioctl {
	@(link_name = "ioctl")
	c_ioctl :: proc(fd: c.int, request: c.ulong, argp: rawptr) -> c.int ---
}

@(private = "file")
Win_Size :: struct {
	row:    u16,
	col:    u16,
	xpixel: u16,
	ypixel: u16,
}

Platform_Term_State :: struct {
	termios: posix.termios,
}

@(private = "file")
g_platform_sigint_app: rawptr

@(private = "file")
g_platform_resized: bool

@(private = "file")
on_sigwinch_posix :: proc "c" (_: posix.Signal) {
	intrinsics.atomic_store(&g_platform_resized, true)
}

platform_consume_resize :: proc() -> bool {
	return intrinsics.atomic_exchange(&g_platform_resized, false)
}

platform_has_resize :: proc() -> bool {
	return intrinsics.atomic_load(&g_platform_resized)
}

@(private = "file")
on_sigint_posix :: proc "c" (_: posix.Signal) {
	app := (^App)(g_platform_sigint_app)
	if app != nil && (app.is_streaming || app.is_running_tool) {
		app.cancel = true
	} else {
		if app != nil && app.task_capture.active {
			if app.ui.footer_active {
				// Disable bracketed paste and reset scroll region on abrupt exit.
				rst := "\x1b[?2004l\x1b[r\n"
				_ = posix.write(posix.FD(1), raw_data(rst), len(rst))
			} else {
				rst := "\x1b[?2004l"
				_ = posix.write(posix.FD(1), raw_data(rst), len(rst))
			}
			_ = posix.tcsetattr(posix.FD(0), .TCSANOW, &app.task_capture.orig_term.termios)
		}
		posix._exit(130)
	}
}

platform_console_init :: proc() -> (vt_ok: bool) {
	return true
}

platform_console_restore :: proc() {}

platform_supports_footer :: proc() -> bool {
	return true
}

platform_install_sigint :: proc(app: ^App) {
	g_platform_sigint_app = rawptr(app)
	sa: posix.sigaction_t
	sa.sa_handler = on_sigint_posix
	posix.sigaction(.SIGINT, &sa, nil)

	sa_winch: posix.sigaction_t
	sa_winch.sa_handler = on_sigwinch_posix
	// SIGWINCH is 28 on Linux and macOS/BSD (not in Odin's strict POSIX.1 Signal enum).
	posix.sigaction(posix.Signal(28), &sa_winch, nil)
}

platform_clear_sigint :: proc() {
	g_platform_sigint_app = nil
}

platform_terminal_size :: proc() -> (rows, cols: int) {
	ws: Win_Size
	if c_ioctl(1, TIOCGWINSZ_CMD, &ws) == 0 && ws.col > 0 && ws.row > 0 {
		return int(ws.row), int(ws.col)
	}
	return 24, 100
}

platform_terminal_columns :: proc() -> int {
	ws: Win_Size
	if c_ioctl(1, TIOCGWINSZ_CMD, &ws) == 0 && ws.col > 0 {
		return int(ws.col)
	}
	return 100
}

platform_raw_begin :: proc(keep_isig: bool, nonblocking: bool) -> (saved: Platform_Term_State, ok: bool) {
	if posix.tcgetattr(posix.FD(0), &saved.termios) != .OK {
		return {}, false
	}
	raw := saved.termios
	raw.c_iflag -= {.ICRNL, .IXON}
	if keep_isig {
		raw.c_lflag -= {.ECHO, .ICANON, .IEXTEN}
	} else {
		raw.c_lflag -= {.ECHO, .ICANON, .IEXTEN, .ISIG}
	}
	raw.c_cc[.VMIN] = 0 if nonblocking else 1
	raw.c_cc[.VTIME] = 0
	if posix.tcsetattr(posix.FD(0), .TCSANOW, &raw) != .OK {
		return {}, false
	}
	return saved, true
}

platform_raw_end :: proc(saved: ^Platform_Term_State) {
	_ = posix.tcsetattr(posix.FD(0), .TCSANOW, &saved.termios)
}

platform_read_byte_blocking :: proc() -> (b: byte, ok: bool) {
	buf: [1]byte
	for {
		n := posix.read(posix.FD(0), &buf[0], 1)
		if n == 1 {
			return buf[0], true
		}
		if n == 0 {
			return 0, false
		}
		if posix.get_errno() == .EINTR {
			continue
		}
		return 0, false
	}
}

platform_read_byte_or_resize :: proc() -> (b: byte, ok: bool, resized: bool) {
	if platform_consume_resize() {
		return 0, false, true
	}
	buf: [1]byte
	for {
		n := posix.read(posix.FD(0), &buf[0], 1)
		if n == 1 {
			return buf[0], true, false
		}
		if n == 0 {
			return 0, false, false
		}
		if posix.get_errno() == .EINTR {
			if platform_consume_resize() {
				return 0, false, true
			}
			continue
		}
		return 0, false, false
	}
}

platform_poll_stdin :: proc(timeout_ms: int) -> bool {
	pfd := posix.pollfd{fd = posix.FD(0), events = {.IN}}
	ready := posix.poll(&pfd, 1, c.int(timeout_ms))
	return ready > 0 && .IN in pfd.revents
}

platform_read_byte_nonblock :: proc(timeout_ms: int = 0) -> (b: byte, ok: bool) {
	if !platform_poll_stdin(timeout_ms) {
		return 0, false
	}
	buf: [1]byte
	if posix.read(posix.FD(0), &buf[0], 1) <= 0 {
		return 0, false
	}
	return buf[0], true
}

platform_shell_command :: proc(command: string, allocator := context.temp_allocator) -> (argv: []string, shell_name: string) {
	out := make([]string, 3, allocator)
	out[0] = "/bin/sh"
	out[1] = "-c"
	out[2] = command
	return out, "/bin/sh"
}

platform_is_elevated :: proc() -> bool {
	return posix.geteuid() == 0
}

platform_shell_sudo_command :: proc(
	command: string,
	use_stdin_pw: bool,
	allocator := context.temp_allocator,
) -> (argv: []string, shell_name: string) {
	if use_stdin_pw {
		out := make([]string, 8, allocator)
		out[0] = "sudo"
		out[1] = "-S"
		out[2] = "-p"
		out[3] = ""
		out[4] = "--"
		out[5] = "/bin/sh"
		out[6] = "-c"
		out[7] = command
		return out, "sudo /bin/sh"
	}
	out := make([]string, 6, allocator)
	out[0] = "sudo"
	out[1] = "-n"
	out[2] = "--"
	out[3] = "/bin/sh"
	out[4] = "-c"
	out[5] = command
	return out, "sudo /bin/sh"
}

platform_sudo_check_cached :: proc() -> bool {
	if posix.geteuid() == 0 {
		return true
	}
	devnull, nerr := os.open("/dev/null", {.Read, .Write})
	if nerr != nil {
		return false
	}
	defer os.close(devnull)
	p, serr := os.process_start({
		command = {"sudo", "-n", "true"},
		stdin   = devnull,
		stdout  = devnull,
		stderr  = devnull,
	})
	if serr != nil {
		return false
	}
	state, werr := os.process_wait(p, timeout = 5 * time.Second)
	if werr != nil || !state.exited {
		_ = os.process_kill(p)
		_, _ = os.process_wait(p, timeout = 1 * time.Second)
		return false
	}
	return state.exit_code == 0
}

platform_sudo_validate :: proc(password: []byte) -> bool {
	if posix.geteuid() == 0 {
		return true
	}
	in_r, in_w, perr := os.pipe()
	if perr != nil {
		return false
	}
	devnull, nerr := os.open("/dev/null", {.Read, .Write})
	if nerr != nil {
		os.close(in_r)
		os.close(in_w)
		return false
	}
	defer os.close(devnull)

	p, serr := os.process_start({
		command = {"sudo", "-S", "-p", "", "-v"},
		stdin   = in_r,
		stdout  = devnull,
		stderr  = devnull,
	})
	os.close(in_r)
	if serr != nil {
		os.close(in_w)
		return false
	}
	if len(password) > 0 {
		_, _ = os.write(in_w, password)
	}
	nl := [1]byte{'\n'}
	_, _ = os.write(in_w, nl[:])
	os.close(in_w)

	state, werr := os.process_wait(p, timeout = 15 * time.Second)
	if werr != nil || !state.exited {
		_ = os.process_kill(p)
		_, _ = os.process_wait(p, timeout = 1 * time.Second)
		return false
	}
	return state.exit_code == 0
}

// Start a shell process in its own process group so timeouts/cancels can terminate the whole tree.
Platform_Shell_Process :: struct {
	proc_handle: os.Process,
	pgid:        posix.pid_t,
}

platform_shell_start :: proc(
	argv: []string,
	stdout_w: ^os.File,
	stderr_w: ^os.File,
	working_dir := "",
	stdin_r: ^os.File = nil,
) -> (sp: Platform_Shell_Process, err: os.Error) {
	p, serr := os.process_start({
		command     = argv,
		working_dir = working_dir,
		stdin       = stdin_r,
		stdout      = stdout_w,
		stderr      = stderr_w,
	})
	if serr != nil {
		return {}, serr
	}
	// Place child into its own process group (pgid == child pid).
	// If the child already exec'd before setpgid, fall back to killing the child pid directly.
	pgid := posix.pid_t(p.pid)
	if posix.setpgid(pgid, pgid) != .OK {
		pgid = 0
	}
	return Platform_Shell_Process{proc_handle = p, pgid = pgid}, nil
}

platform_shell_kill :: proc(sp: ^Platform_Shell_Process) {
	if sp.pgid > 0 {
		_ = posix.killpg(sp.pgid, .SIGKILL)
	}
	_ = os.process_kill(sp.proc_handle)
}

platform_shell_cleanup :: proc(sp: ^Platform_Shell_Process) {
	sp.pgid = 0
}

platform_os_name :: proc() -> string {
	when ODIN_OS == .Darwin {
		return "macos"
	} else when ODIN_OS == .Linux {
		return "linux"
	} else {
		return "posix"
	}
}

platform_shell_name :: proc() -> string {
	return "/bin/sh"
}

platform_is_stdin_tty :: proc() -> bool {
	return os.is_tty(os.stdin)
}
