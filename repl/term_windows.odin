#+build windows
package repl

import "core:os"
import win "core:sys/windows"

// ============================================================================
// Layer-1 Windows Virtual-Terminal Raw Mode & Console Width Primitives
// (0 intra-package dependencies)
// ============================================================================

TermRawState :: struct {
	h_in:          win.HANDLE,
	h_out:         win.HANDLE,
	orig_in_mode:  win.DWORD,
	orig_out_mode: win.DWORD,
	has_out_mode:  bool,
	active:        bool,
}

term_stdin_is_tty :: proc() -> bool {
	return os.is_tty(os.stdin)
}

term_stdout_is_tty :: proc() -> bool {
	return os.is_tty(os.stdout)
}

term_colors_enabled :: proc() -> bool {
	if !term_stdout_is_tty() {
		return false
	}
	if val, found := os.lookup_env("NO_COLOR", context.temp_allocator); found && len(val) > 0 {
		return false
	}
	return true
}

term_enable_raw :: proc(state: ^TermRawState) -> bool {
	if state.active {
		return true
	}
	if !term_stdin_is_tty() {
		return false
	}
	h_in := win.GetStdHandle(win.STD_INPUT_HANDLE)
	if h_in == nil || h_in == win.INVALID_HANDLE_VALUE {
		return false
	}
	var_in_mode: win.DWORD
	if !win.GetConsoleMode(h_in, &var_in_mode) {
		return false
	}

	raw_in := (var_in_mode & ~(win.ENABLE_LINE_INPUT | win.ENABLE_ECHO_INPUT | win.ENABLE_PROCESSED_INPUT)) | win.ENABLE_VIRTUAL_TERMINAL_INPUT
	if !win.SetConsoleMode(h_in, raw_in) {
		return false
	}

	state.h_in = h_in
	state.orig_in_mode = var_in_mode
	state.has_out_mode = false

	h_out := win.GetStdHandle(win.STD_OUTPUT_HANDLE)
	if h_out != nil && h_out != win.INVALID_HANDLE_VALUE {
		var_out_mode: win.DWORD
		if win.GetConsoleMode(h_out, &var_out_mode) {
			state.h_out = h_out
			state.orig_out_mode = var_out_mode
			state.has_out_mode = true
			_ = win.SetConsoleMode(h_out, var_out_mode | win.ENABLE_VIRTUAL_TERMINAL_PROCESSING)
		}
	}

	state.active = true
	return true
}

term_disable_raw :: proc(state: ^TermRawState) {
	if !state.active {
		return
	}
	_ = win.SetConsoleMode(state.h_in, state.orig_in_mode)
	if state.has_out_mode {
		_ = win.SetConsoleMode(state.h_out, state.orig_out_mode)
	}
	state.active = false
}

term_get_columns :: proc() -> int {
	h_out := win.GetStdHandle(win.STD_OUTPUT_HANDLE)
	if h_out != nil && h_out != win.INVALID_HANDLE_VALUE {
		info: win.CONSOLE_SCREEN_BUFFER_INFO
		if win.GetConsoleScreenBufferInfo(h_out, &info) {
			w := int(info.srWindow.Right - info.srWindow.Left + 1)
			if w > 0 {
				return w
			}
		}
	}
	return 80
}
