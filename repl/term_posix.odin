#+build !windows
package repl

import "core:c"
import "core:os"
import "core:sys/posix"

// ============================================================================
// Layer-1 POSIX Terminal Raw Mode & Window Width Primitives
// (0 intra-package dependencies)
// ============================================================================

TermRawState :: struct {
	orig:   posix.termios,
	fd:     posix.FD,
	active: bool,
}

when ODIN_OS == .Linux {
	TIOCGWINSZ_CMD :: c.ulong(0x5413)
} else when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD {
	TIOCGWINSZ_CMD :: c.ulong(0x40087468)
} else {
	TIOCGWINSZ_CMD :: c.ulong(0)
}

PosixWinsize :: struct {
	ws_row:    c.ushort,
	ws_col:    c.ushort,
	ws_xpixel: c.ushort,
	ws_ypixel: c.ushort,
}

foreign import libc_ioctl "system:c"
@(default_calling_convention = "c")
foreign libc_ioctl {
	ioctl :: proc(fd: c.int, request: c.ulong, #c_vararg args: ..any) -> c.int ---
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
	if term_val, found := os.lookup_env("TERM", context.temp_allocator); found && term_val == "dumb" {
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
	fd := posix.FD(os.fd(os.stdin))
	if posix.tcgetattr(fd, &state.orig) != .OK {
		return false
	}
	raw := state.orig
	raw.c_iflag -= {.BRKINT, .ICRNL, .INPCK, .ISTRIP, .IXON}
	raw.c_cflag += {.CS8}
	raw.c_lflag -= {.ECHO, .ICANON, .IEXTEN, .ISIG}
	raw.c_cc[.VMIN] = 1
	raw.c_cc[.VTIME] = 0
	if posix.tcsetattr(fd, .TCSADRAIN, &raw) != .OK {
		return false
	}
	state.fd = fd
	state.active = true
	return true
}

term_disable_raw :: proc(state: ^TermRawState) {
	if !state.active {
		return
	}
	_ = posix.tcsetattr(state.fd, .TCSADRAIN, &state.orig)
	state.active = false
}

term_get_columns :: proc() -> int {
	if TIOCGWINSZ_CMD != 0 {
		ws: PosixWinsize
		if term_stdout_is_tty() {
			out_fd := c.int(os.fd(os.stdout))
			if ioctl(out_fd, TIOCGWINSZ_CMD, &ws) == 0 && ws.ws_col > 0 {
				return int(ws.ws_col)
			}
		}
		if term_stdin_is_tty() {
			in_fd := c.int(os.fd(os.stdin))
			if ioctl(in_fd, TIOCGWINSZ_CMD, &ws) == 0 && ws.ws_col > 0 {
				return int(ws.ws_col)
			}
		}
	}
	return 80
}
