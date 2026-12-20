#+build windows
package vm

import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import win "core:sys/windows"

// ============================================================================
// Layer-1 Windows Terminal & Unix Domain Socket Stubs
// (0 intra-package dependencies; 0 project imports)
// ============================================================================

os_stream_is_tty :: proc(kind: int) -> bool {
	switch kind {
	case 0: return os.is_tty(os.stdin)
	case 1: return os.is_tty(os.stdout)
	case 2: return os.is_tty(os.stderr)
	}
	return false
}

os_term_colors_enabled :: proc(is_stderr: bool) -> bool {
	if !os_stream_is_tty(2 if is_stderr else 1) {
		return false
	}
	if val, found := os.lookup_env_alloc("NO_COLOR", context.temp_allocator); found && len(val) > 0 {
		return false
	}
	if term_val, found := os.lookup_env_alloc("TERM", context.temp_allocator); found && term_val == "dumb" {
		return false
	}
	return true
}

os_term_get_size :: proc() -> (cols: int, rows: int, is_tty: bool) {
	handles := [2]win.DWORD{win.STD_OUTPUT_HANDLE, win.STD_ERROR_HANDLE}
	for hid in handles {
		h := win.GetStdHandle(hid)
		if h != nil && h != win.INVALID_HANDLE_VALUE {
			info: win.CONSOLE_SCREEN_BUFFER_INFO
			if win.GetConsoleScreenBufferInfo(h, &info) {
				w := int(info.srWindow.Right - info.srWindow.Left + 1)
				ht := int(info.srWindow.Bottom - info.srWindow.Top + 1)
				if w > 0 && ht > 0 {
					return w, ht, true
				}
			}
		}
	}
	c_out := 80
	r_out := 24
	if c_env, ok_c := os.lookup_env_alloc("COLUMNS", context.temp_allocator); ok_c {
		if parsed_c, ok_pc := strconv.parse_int(strings.trim_space(c_env)); ok_pc && parsed_c > 0 {
			c_out = parsed_c
		}
	}
	if r_env, ok_r := os.lookup_env_alloc("LINES", context.temp_allocator); ok_r {
		if parsed_r, ok_pr := strconv.parse_int(strings.trim_space(r_env)); ok_pr && parsed_r > 0 {
			r_out = parsed_r
		}
	}
	return c_out, r_out, false
}

os_term_read_password :: proc(allocator: mem.Allocator) -> (pwd: string, eof: bool, used_tty: bool) {
	if !os.is_tty(os.stdin) {
		return "", false, false
	}
	h_in := win.GetStdHandle(win.STD_INPUT_HANDLE)
	if h_in == nil || h_in == win.INVALID_HANDLE_VALUE {
		return "", false, false
	}
	orig_mode: win.DWORD
	if !win.GetConsoleMode(h_in, &orig_mode) {
		return "", false, false
	}
	no_echo := (orig_mode & ~win.ENABLE_ECHO_INPUT) | win.ENABLE_LINE_INPUT | win.ENABLE_PROCESSED_INPUT
	if !win.SetConsoleMode(h_in, no_echo) {
		return "", false, false
	}
	defer {
		_ = win.SetConsoleMode(h_in, orig_mode)
		if os.is_tty(os.stderr) {
			_, _ = os.write_string(os.stderr, "\n")
		} else if os.is_tty(os.stdout) {
			_, _ = os.write_string(os.stdout, "\n")
		}
	}

	buf := make([dynamic]u8, 0, 64, allocator)
	ch: [1]u8
	saw_any := false
	for {
		n, rerr := os.read(os.stdin, ch[:])
		if rerr != nil || n <= 0 {
			break
		}
		saw_any = true
		if ch[0] == '\n' {
			break
		}
		if ch[0] != '\r' {
			append(&buf, ch[0])
		}
	}
	if !saw_any && len(buf) == 0 {
		return "", true, true
	}
	return string(buf[:]), false, true
}

os_unix_set_timeout_ms :: proc(fd: i64, ms: i64) -> (err_kind: string, err_msg: string, ok: bool) {
	return "Other", "Unix domain sockets are not supported on Windows", false
}

os_unix_connect :: proc(path: string, timeout_ms: int) -> (fd: i64, err_kind: string, err_msg: string, ok: bool) {
	return 0, "Other", "Unix domain sockets are not supported on Windows", false
}

os_unix_listen :: proc(path: string, backlog: int) -> (fd: i64, err_kind: string, err_msg: string, ok: bool) {
	return 0, "Other", "Unix domain sockets are not supported on Windows", false
}

os_unix_accept :: proc(listen_fd: i64) -> (client_fd: i64, err_kind: string, err_msg: string, ok: bool) {
	return 0, "Other", "Unix domain sockets are not supported on Windows", false
}

os_unix_recv :: proc(fd: i64, dst: []u8) -> (n: int, err_kind: string, err_msg: string, ok: bool) {
	return 0, "Other", "Unix domain sockets are not supported on Windows", false
}

os_unix_send :: proc(fd: i64, src: []u8) -> (n: int, err_kind: string, err_msg: string, ok: bool) {
	return 0, "Other", "Unix domain sockets are not supported on Windows", false
}

os_unix_shutdown_write :: proc(fd: i64) -> (err_kind: string, err_msg: string, ok: bool) {
	return "Other", "Unix domain sockets are not supported on Windows", false
}

os_unix_close :: proc(fd: i64) {
}
