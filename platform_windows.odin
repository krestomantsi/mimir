#+build windows
package mimir

import "base:intrinsics"
import "core:c"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:unicode/utf8"

Platform_Term_State :: struct {
	stdin_mode: win.DWORD,
	valid:      bool,
}

@(private = "file")
g_platform_sigint_app: rawptr

@(private = "file")
g_platform_resized: bool

platform_consume_resize :: proc() -> bool {
	return intrinsics.atomic_exchange(&g_platform_resized, false)
}

platform_has_resize :: proc() -> bool {
	return intrinsics.atomic_load(&g_platform_resized)
}

@(private = "file")
g_win_orig_out_mode: win.DWORD
@(private = "file")
g_win_orig_out_valid: bool
@(private = "file")
g_win_orig_in_cp: win.CODEPAGE
@(private = "file")
g_win_orig_out_cp: win.CODEPAGE
@(private = "file")
g_win_cp_saved: bool
@(private = "file")
g_win_vt_enabled: bool

// Byte queue for synthesized VT sequences / multi-byte UTF-8 decoded from ReadConsoleInputW.
@(private = "file")
g_win_key_mu: sync.Mutex
@(private = "file")
g_win_key_buf: [64]byte
@(private = "file")
g_win_key_head: int
@(private = "file")
g_win_key_tail: int
@(private = "file")
g_win_high_surrogate: u16

@(private = "file")
win_key_push :: proc(bytes: ..byte) {
	for b in bytes {
		next := (g_win_key_tail + 1) % len(g_win_key_buf)
		if next == g_win_key_head {
			break
		}
		g_win_key_buf[g_win_key_tail] = b
		g_win_key_tail = next
	}
}

@(private = "file")
win_key_pop :: proc() -> (b: byte, ok: bool) {
	if g_win_key_head == g_win_key_tail {
		return 0, false
	}
	b = g_win_key_buf[g_win_key_head]
	g_win_key_head = (g_win_key_head + 1) % len(g_win_key_buf)
	return b, true
}

@(private = "file")
win_key_has_buffered :: proc() -> bool {
	return g_win_key_head != g_win_key_tail
}

@(private = "file")
win_key_clear :: proc() {
	g_win_key_head = 0
	g_win_key_tail = 0
	g_win_high_surrogate = 0
}

@(private = "file")
win_ctrl_handler :: proc "system" (ctrl_type: win.DWORD) -> win.BOOL {
	if ctrl_type != win.CTRL_C_EVENT && ctrl_type != win.CTRL_BREAK_EVENT {
		return win.FALSE
	}
	app := (^App)(g_platform_sigint_app)
	if app != nil && (app.is_streaming || app.is_running_tool) {
		app.cancel = true
		return win.TRUE
	}
	if app != nil && app.task_capture.active {
		out_h := win.GetStdHandle(win.STD_OUTPUT_HANDLE)
		if out_h != nil && out_h != win.INVALID_HANDLE_VALUE {
			rst := "\x1b[?2004l\x1b[r\n" if app.ui.footer_active else "\x1b[?2004l"
			written: win.DWORD
			_ = win.WriteFile(out_h, raw_data(rst), win.DWORD(len(rst)), &written, nil)
		}
		if app.task_capture.orig_term.valid {
			in_h := win.GetStdHandle(win.STD_INPUT_HANDLE)
			if in_h != nil && in_h != win.INVALID_HANDLE_VALUE {
				_ = win.SetConsoleMode(in_h, app.task_capture.orig_term.stdin_mode)
			}
		}
	}
	if g_win_orig_out_valid {
		out_h := win.GetStdHandle(win.STD_OUTPUT_HANDLE)
		if out_h != nil && out_h != win.INVALID_HANDLE_VALUE {
			_ = win.SetConsoleMode(out_h, g_win_orig_out_mode)
		}
	}
	if g_win_cp_saved {
		_ = win.SetConsoleOutputCP(g_win_orig_out_cp)
		_ = win.SetConsoleCP(g_win_orig_in_cp)
	}
	win.ExitProcess(130)
}

platform_console_init :: proc() -> (vt_ok: bool) {
	if !g_win_cp_saved {
		g_win_orig_in_cp = win.GetConsoleCP()
		g_win_orig_out_cp = win.GetConsoleOutputCP()
		g_win_cp_saved = true
		_ = win.SetConsoleOutputCP(.UTF8)
		_ = win.SetConsoleCP(.UTF8)
	}

	out_h := win.GetStdHandle(win.STD_OUTPUT_HANDLE)
	if out_h == nil || out_h == win.INVALID_HANDLE_VALUE {
		return false
	}
	mode: win.DWORD
	if !win.GetConsoleMode(out_h, &mode) {
		return false
	}
	if !g_win_orig_out_valid {
		g_win_orig_out_mode = mode
		g_win_orig_out_valid = true
	}
	want := mode | win.ENABLE_VIRTUAL_TERMINAL_PROCESSING | win.ENABLE_PROCESSED_OUTPUT
	if win.SetConsoleMode(out_h, want) {
		g_win_vt_enabled = true
		return true
	}
	g_win_vt_enabled = (mode & win.ENABLE_VIRTUAL_TERMINAL_PROCESSING) != 0
	return g_win_vt_enabled
}

platform_console_restore :: proc() {
	if g_win_orig_out_valid {
		out_h := win.GetStdHandle(win.STD_OUTPUT_HANDLE)
		if out_h != nil && out_h != win.INVALID_HANDLE_VALUE {
			_ = win.SetConsoleMode(out_h, g_win_orig_out_mode)
		}
	}
	if g_win_cp_saved {
		_ = win.SetConsoleOutputCP(g_win_orig_out_cp)
		_ = win.SetConsoleCP(g_win_orig_in_cp)
	}
}

// Windows Terminal (WT_SESSION), mintty/ConEmu/VS Code support DECSTBM scroll regions reliably;
// legacy conhost.exe can misrender DECSTBM so fall back to inline queue notices there.
platform_supports_footer :: proc() -> bool {
	if !g_win_vt_enabled {
		return false
	}
	if wt, ok := os.lookup_env_alloc("WT_SESSION", context.temp_allocator); ok && len(wt) > 0 {
		return true
	}
	if tp, ok := os.lookup_env_alloc("TERM_PROGRAM", context.temp_allocator); ok && len(tp) > 0 {
		return true
	}
	if ce, ok := os.lookup_env_alloc("ConEmuPID", context.temp_allocator); ok && len(ce) > 0 {
		return true
	}
	return false
}

platform_install_sigint :: proc(app: ^App) {
	g_platform_sigint_app = rawptr(app)
	_ = win.SetConsoleCtrlHandler(win_ctrl_handler, win.TRUE)
}

platform_clear_sigint :: proc() {
	_ = win.SetConsoleCtrlHandler(win_ctrl_handler, win.FALSE)
	g_platform_sigint_app = nil
}

platform_terminal_size :: proc() -> (rows, cols: int) {
	out_h := win.GetStdHandle(win.STD_OUTPUT_HANDLE)
	if out_h != nil && out_h != win.INVALID_HANDLE_VALUE {
		csbi: win.CONSOLE_SCREEN_BUFFER_INFO
		if win.GetConsoleScreenBufferInfo(out_h, &csbi) {
			w := int(csbi.srWindow.Right - csbi.srWindow.Left) + 1
			h := int(csbi.srWindow.Bottom - csbi.srWindow.Top) + 1
			if w > 0 && h > 0 {
				return h, w
			}
		}
	}
	return 24, 100
}

platform_terminal_columns :: proc() -> int {
	_, cols := platform_terminal_size()
	return cols
}

platform_raw_begin :: proc(keep_isig: bool, nonblocking: bool) -> (saved: Platform_Term_State, ok: bool) {
	_ = nonblocking
	in_h := win.GetStdHandle(win.STD_INPUT_HANDLE)
	if in_h == nil || in_h == win.INVALID_HANDLE_VALUE {
		return {}, false
	}
	mode: win.DWORD
	if !win.GetConsoleMode(in_h, &mode) {
		return {}, false
	}
	saved.stdin_mode = mode
	saved.valid = true

	raw := (mode & ~(win.ENABLE_ECHO_INPUT | win.ENABLE_LINE_INPUT | win.ENABLE_VIRTUAL_TERMINAL_INPUT)) | win.ENABLE_WINDOW_INPUT
	if keep_isig {
		raw |= win.ENABLE_PROCESSED_INPUT
	} else {
		raw &~= win.ENABLE_PROCESSED_INPUT
	}
	if !win.SetConsoleMode(in_h, raw) {
		return {}, false
	}
	sync.mutex_lock(&g_win_key_mu)
	win_key_clear()
	sync.mutex_unlock(&g_win_key_mu)
	return saved, true
}

platform_raw_end :: proc(saved: ^Platform_Term_State) {
	if !saved.valid {
		return
	}
	in_h := win.GetStdHandle(win.STD_INPUT_HANDLE)
	if in_h != nil && in_h != win.INVALID_HANDLE_VALUE {
		_ = win.SetConsoleMode(in_h, saved.stdin_mode)
	}
	saved.valid = false
}

// Translate a Windows KEY_EVENT_RECORD into UTF-8 / VT escape bytes expected by input.odin.
@(private = "file")
win_translate_key_event :: proc(ke: win.KEY_EVENT_RECORD) {
	if !ke.bKeyDown {
		return
	}
	repeat := max(int(ke.wRepeatCount), 1)
	for _ in 0 ..< repeat {
		switch ke.wVirtualKeyCode {
		case win.VK_UP:
			win_key_push(27, '[', 'A')
			continue
		case win.VK_DOWN:
			win_key_push(27, '[', 'B')
			continue
		case win.VK_RIGHT:
			win_key_push(27, '[', 'C')
			continue
		case win.VK_LEFT:
			win_key_push(27, '[', 'D')
			continue
		case win.VK_HOME:
			win_key_push(27, '[', 'H')
			continue
		case win.VK_END:
			win_key_push(27, '[', 'F')
			continue
		case win.VK_DELETE:
			win_key_push(27, '[', '3', '~')
			continue
		case win.VK_BACK:
			win_key_push(127)
			continue
		case win.VK_TAB:
			win_key_push('\t')
			continue
		case win.VK_RETURN:
			win_key_push('\r')
			continue
		case win.VK_ESCAPE:
			win_key_push(27)
			continue
		}

		ch := u16(ke.uChar.UnicodeChar)
		if ch == 0 {
			continue
		}
		// Handle UTF-16 surrogate pairs for non-BMP Unicode characters.
		if ch >= 0xD800 && ch <= 0xDBFF {
			g_win_high_surrogate = ch
			continue
		}
		r: rune
		if ch >= 0xDC00 && ch <= 0xDFFF && g_win_high_surrogate != 0 {
			r = rune(0x10000 + ((u32(g_win_high_surrogate) - 0xD800) << 10) + (u32(ch) - 0xDC00))
			g_win_high_surrogate = 0
		} else {
			g_win_high_surrogate = 0
			r = rune(ch)
		}
		encoded, n := utf8.encode_rune(r)
		for i in 0 ..< n {
			win_key_push(encoded[i])
		}
	}
}

@(private = "file")
win_read_next_byte :: proc(blocking: bool, timeout_ms: int, stop_on_resize: bool) -> (b: byte, ok: bool, resized: bool) {
	sync.mutex_lock(&g_win_key_mu)
	defer sync.mutex_unlock(&g_win_key_mu)

	if b, ok = win_key_pop(); ok {
		return b, true, false
	}

	in_h := win.GetStdHandle(win.STD_INPUT_HANDLE)
	if in_h == nil || in_h == win.INVALID_HANDLE_VALUE {
		return 0, false, false
	}

	first_wait := true
	for {
		if !blocking {
			wait_ms := win.DWORD(max(timeout_ms, 0)) if first_wait else win.DWORD(0)
			first_wait = false
			if win.WaitForSingleObject(in_h, wait_ms) != win.WAIT_OBJECT_0 {
				return 0, false, false
			}
		}

		rec: win.INPUT_RECORD
		read_count: win.DWORD
		if !win.ReadConsoleInputW(in_h, &rec, 1, &read_count) || read_count == 0 {
			return 0, false, false
		}
		if rec.EventType == .KEY_EVENT {
			win_translate_key_event(rec.Event.KeyEvent)
			if b, ok = win_key_pop(); ok {
				return b, true, false
			}
		} else if rec.EventType == .WINDOW_BUFFER_SIZE_EVENT {
			if stop_on_resize {
				return 0, false, true
			}
			intrinsics.atomic_store(&g_platform_resized, true)
		}
		if !blocking {
			// Check if more queued console events are immediately ready.
			num_events: win.DWORD
			if !win.GetNumberOfConsoleInputEvents(in_h, &num_events) || num_events == 0 {
				return 0, false, false
			}
		}
	}
}

platform_read_byte_blocking :: proc() -> (b: byte, ok: bool) {
	b, ok, _ = win_read_next_byte(true, 0, false)
	return
}

platform_read_byte_or_resize :: proc() -> (b: byte, ok: bool, resized: bool) {
	if platform_consume_resize() {
		return 0, false, true
	}
	return win_read_next_byte(true, 0, true)
}

platform_poll_stdin :: proc(timeout_ms: int) -> bool {
	sync.mutex_lock(&g_win_key_mu)
	has_buf := win_key_has_buffered()
	sync.mutex_unlock(&g_win_key_mu)
	if has_buf {
		return true
	}
	in_h := win.GetStdHandle(win.STD_INPUT_HANDLE)
	if in_h == nil || in_h == win.INVALID_HANDLE_VALUE {
		return false
	}
	return win.WaitForSingleObject(in_h, win.DWORD(max(timeout_ms, 0))) == win.WAIT_OBJECT_0
}

platform_read_byte_nonblock :: proc(timeout_ms: int = 0) -> (b: byte, ok: bool) {
	b, ok, _ = win_read_next_byte(false, timeout_ms, false)
	return
}

@(private = "file")
win_find_on_path :: proc(exe_name: string, allocator := context.temp_allocator) -> (fullpath: string, found: bool) {
	path_env, ok := os.lookup_env_alloc("PATH", context.temp_allocator)
	if !ok || len(path_env) == 0 {
		return "", false
	}
	for dir in strings.split(path_env, ";", context.temp_allocator) {
		trimmed := strings.trim(dir, " \"")
		if len(trimmed) == 0 {
			continue
		}
		cand, jerr := filepath.join({trimmed, exe_name}, allocator)
		if jerr == nil && os.exists(cand) {
			return cand, true
		}
	}
	return "", false
}

// Resolves the best available Windows shell: pwsh.exe -> powershell.exe -> cmd.exe.
platform_shell_command :: proc(command: string, allocator := context.temp_allocator) -> (argv: []string, shell_name: string) {
	if _, ok := win_find_on_path("pwsh.exe"); ok {
		out := make([]string, 4, allocator)
		out[0] = "pwsh.exe"
		out[1] = "-NoProfile"
		out[2] = "-Command"
		out[3] = command
		return out, "pwsh"
	}
	if _, ok := win_find_on_path("powershell.exe"); ok {
		out := make([]string, 4, allocator)
		out[0] = "powershell.exe"
		out[1] = "-NoProfile"
		out[2] = "-Command"
		out[3] = command
		return out, "powershell"
	}
	comspec, ok := os.lookup_env_alloc("ComSpec", allocator)
	if !ok || len(comspec) == 0 {
		comspec = "cmd.exe"
	}
	out := make([]string, 4, allocator)
	out[0] = comspec
	out[1] = "/d"
	out[2] = "/c"
	out[3] = command
	return out, "cmd"
}

foreign import win_job_kernel32 "system:kernel32.lib"
foreign import win_advapi32 "system:advapi32.lib"

@(private = "file")
Win_Token_Elevation :: struct {
	token_is_elevated: win.DWORD,
}

@(private = "file")
@(default_calling_convention = "system")
foreign win_advapi32 {
	OpenProcessToken :: proc(ProcessHandle: win.HANDLE, DesiredAccess: win.DWORD, TokenHandle: ^win.HANDLE) -> win.BOOL ---
	GetTokenInformation :: proc(TokenHandle: win.HANDLE, TokenInformationClass: win.DWORD, TokenInformation: rawptr, TokenInformationLength: win.DWORD, ReturnLength: ^win.DWORD) -> win.BOOL ---
}

platform_is_elevated :: proc() -> bool {
	TOKEN_QUERY :: win.DWORD(0x0008)
	TOKEN_INFORMATION_CLASS_ELEVATION :: win.DWORD(20)
	token: win.HANDLE
	if !OpenProcessToken(win.GetCurrentProcess(), TOKEN_QUERY, &token) {
		return false
	}
	defer win.CloseHandle(token)
	elev: Win_Token_Elevation
	ret_len: win.DWORD
	if !GetTokenInformation(token, TOKEN_INFORMATION_CLASS_ELEVATION, &elev, size_of(elev), &ret_len) {
		return false
	}
	return elev.token_is_elevated != 0
}

platform_shell_sudo_command :: proc(
	command: string,
	use_stdin_pw: bool,
	allocator := context.temp_allocator,
) -> (argv: []string, shell_name: string) {
	_ = use_stdin_pw
	return platform_shell_command(command, allocator)
}

platform_sudo_check_cached :: proc() -> bool {
	return platform_is_elevated()
}

platform_sudo_validate :: proc(password: []byte) -> bool {
	_ = password
	return false
}

@(private = "file")
@(default_calling_convention = "system")
foreign win_job_kernel32 {
	CreateJobObjectW :: proc(lpJobAttributes: rawptr, lpName: win.LPCWSTR) -> win.HANDLE ---
	AssignProcessToJobObject :: proc(hJob: win.HANDLE, hProcess: win.HANDLE) -> win.BOOL ---
	TerminateJobObject :: proc(hJob: win.HANDLE, uExitCode: win.UINT) -> win.BOOL ---
}

Platform_Shell_Process :: struct {
	proc_handle: os.Process,
	job:         win.HANDLE,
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
	job := CreateJobObjectW(nil, nil)
	if job != nil {
		if !AssignProcessToJobObject(job, win.HANDLE(p.handle)) {
			win.CloseHandle(job)
			job = nil
		}
	}
	return Platform_Shell_Process{proc_handle = p, job = job}, nil
}

platform_shell_kill :: proc(sp: ^Platform_Shell_Process) {
	if sp.job != nil {
		_ = TerminateJobObject(sp.job, 1)
	}
	_ = os.process_kill(sp.proc_handle)
}

platform_shell_cleanup :: proc(sp: ^Platform_Shell_Process) {
	if sp.job != nil {
		win.CloseHandle(sp.job)
		sp.job = nil
	}
}

platform_os_name :: proc() -> string {
	return "windows"
}

platform_shell_name :: proc() -> string {
	_, name := platform_shell_command("")
	return name
}

platform_is_stdin_tty :: proc() -> bool {
	return os.is_tty(os.stdin)
}

// Odin's bundled vendor:curl libcurl.lib was built with Windows SDK 10.0.26100+,
// which embeds /DEFAULTLIB:volatileaccessu.lib and calls RtlSetVolatileMemory from
// SecureZeroMemory (curlx_memzero / curlx_strzero). Older Windows SDKs (e.g. 10.0.22621)
// do not ship volatileaccessu.lib, so suppress that defaultlib and provide the routine
// directly (which also avoids duplicate symbols on newer SDKs).
@(require, extra_linker_flags = "/NODEFAULTLIB:volatileaccessu.lib")
foreign import win_volatile_compat "system:kernel32.lib"

@(link_name = "RtlSetVolatileMemory", linkage = "strong", require)
_rtl_set_volatile_memory :: proc "c" (dst: rawptr, val: c.int, size: c.size_t) {
	if dst == nil || size == 0 {
		return
	}
	b := byte(val)
	if b == 0 && size <= c.size_t(max(int)) {
		intrinsics.mem_zero_volatile(dst, int(size))
		return
	}
	p := ([^]byte)(dst)
	for i in 0 ..< uint(size) {
		intrinsics.volatile_store(&p[i], b)
	}
}
