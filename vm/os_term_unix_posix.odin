#+build !windows
package vm

import "core:c"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

// ============================================================================
// Layer-1 POSIX Terminal & Unix Domain Socket Primitives
// (0 intra-package dependencies; 0 project imports)
// ============================================================================

when ODIN_OS == .Linux {
	@(private = "file")
	VM_TIOCGWINSZ_CMD :: c.ulong(0x5413)
} else when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD {
	@(private = "file")
	VM_TIOCGWINSZ_CMD :: c.ulong(0x40087468)
} else {
	@(private = "file")
	VM_TIOCGWINSZ_CMD :: c.ulong(0)
}

@(private = "file")
PosixTermWinsize :: struct {
	ws_row:    c.ushort,
	ws_col:    c.ushort,
	ws_xpixel: c.ushort,
	ws_ypixel: c.ushort,
}

foreign import libc_term_ioctl "system:c"
@(default_calling_convention = "c")
foreign libc_term_ioctl {
	@(private = "file")
	@(link_name = "ioctl")
	vm_posix_ioctl :: proc(fd: c.int, request: c.ulong, #c_vararg args: ..any) -> c.int ---
}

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
	if VM_TIOCGWINSZ_CMD != 0 {
		fds := [3]^os.File{os.stdout, os.stderr, os.stdin}
		for f in fds {
			if f != nil && os.is_tty(f) {
				ws: PosixTermWinsize
				if vm_posix_ioctl(c.int(os.fd(f)), VM_TIOCGWINSZ_CMD, &ws) == 0 && ws.ws_col > 0 && ws.ws_row > 0 {
					return int(ws.ws_col), int(ws.ws_row), true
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
	fd := posix.FD(os.fd(os.stdin))
	orig: posix.termios
	if posix.tcgetattr(fd, &orig) != .OK {
		return "", false, false
	}
	no_echo := orig
	no_echo.c_lflag -= {.ECHO}
	no_echo.c_lflag += {.ICANON}
	if posix.tcsetattr(fd, .TCSADRAIN, &no_echo) != .OK {
		return "", false, false
	}
	defer {
		_ = posix.tcsetattr(fd, .TCSADRAIN, &orig)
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
		n := posix.read(fd, raw_data(ch[:]), 1)
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		if n == 0 {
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

// ============================================================================
// POSIX Unix Domain Sockets (`AF_UNIX` / `SOCK_STREAM`)
// ============================================================================

@(private = "file")
map_posix_unix_errno :: proc(en: posix.Errno) -> (kind: string, detail: string) {
	msg := string(posix.strerror(en))
	#partial switch en {
	case .ECONNREFUSED, .ENOENT:
		return "ConnectionRefused", msg
	case .ECONNRESET, .EPIPE, .ECONNABORTED:
		return "ConnectionReset", msg
	case .EACCES, .EPERM:
		return "PermissionDenied", msg
	case .EADDRINUSE:
		return "AddressInUse", msg
	case .ETIMEDOUT, .EAGAIN:
		return "TimedOut", msg
	case .ENOTCONN, .EBADF:
		return "Closed", msg
	case .EINVAL, .ENAMETOOLONG, .ENOTDIR, .ELOOP:
		return "InvalidAddress", msg
	}
	return "Other", msg
}

@(private = "file")
fill_posix_sockaddr_un :: proc(path: string, out: ^posix.sockaddr_un) -> (posix.socklen_t, string, bool) {
	out^ = {}
	max_len := len(out.sun_path) - 1
	if len(path) == 0 {
		return 0, "Unix socket path cannot be empty", false
	}
	if len(path) > max_len {
		return 0, "Unix socket path exceeds maximum sockaddr_un length", false
	}
	out.sun_family = posix.sa_family_t(posix.AF.UNIX)
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		out.sun_len = c.uchar(size_of(posix.sockaddr_un))
	}
	for i in 0 ..< len(path) {
		out.sun_path[i] = c.char(path[i])
	}
	out.sun_path[len(path)] = 0
	return posix.socklen_t(size_of(posix.sockaddr_un)), "", true
}

@(private = "file")
configure_posix_unix_socket :: proc(fd: posix.FD) {
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		SO_NOSIGPIPE_OPT :: posix.Sock_Option(0x1022)
		one: c.int = 1
		_ = posix.setsockopt(fd, posix.SOL_SOCKET, SO_NOSIGPIPE_OPT, &one, posix.socklen_t(size_of(one)))
	}
}

os_unix_set_timeout_ms :: proc(fd: i64, ms: i64) -> (err_kind: string, err_msg: string, ok: bool) {
	if fd <= 0 {
		return "Closed", "Socket is closed", false
	}
	clamped := max(i64(0), ms)
	tv := posix.timeval{
		tv_sec  = posix.time_t(clamped / 1000),
		tv_usec = posix.suseconds_t((clamped % 1000) * 1000),
	}
	pfd := posix.FD(fd)
	if posix.setsockopt(pfd, posix.SOL_SOCKET, .RCVTIMEO, &tv, posix.socklen_t(size_of(tv))) != .OK {
		k, d := map_posix_unix_errno(posix.errno())
		return k, d, false
	}
	_ = posix.setsockopt(pfd, posix.SOL_SOCKET, .SNDTIMEO, &tv, posix.socklen_t(size_of(tv)))
	return "", "", true
}

os_unix_connect :: proc(path: string, timeout_ms: int) -> (fd: i64, err_kind: string, err_msg: string, ok: bool) {
	addr: posix.sockaddr_un
	alen, aerr, ok_a := fill_posix_sockaddr_un(path, &addr)
	if !ok_a {
		return 0, "InvalidAddress", aerr, false
	}
	sfd := posix.socket(.UNIX, .STREAM)
	if sfd < 0 {
		k, d := map_posix_unix_errno(posix.errno())
		return 0, k, d, false
	}
	configure_posix_unix_socket(sfd)
	if timeout_ms > 0 {
		_, _, _ = os_unix_set_timeout_ms(i64(sfd), i64(timeout_ms))
	}
	for {
		if posix.connect(sfd, (^posix.sockaddr)(&addr), alen) == .OK {
			return i64(sfd), "", "", true
		}
		en := posix.errno()
		if en == .EINTR {
			continue
		}
		_ = posix.close(sfd)
		k, d := map_posix_unix_errno(en)
		return 0, k, d, false
	}
}

os_unix_listen :: proc(path: string, backlog: int) -> (fd: i64, err_kind: string, err_msg: string, ok: bool) {
	addr: posix.sockaddr_un
	alen, aerr, ok_a := fill_posix_sockaddr_un(path, &addr)
	if !ok_a {
		return 0, "InvalidAddress", aerr, false
	}
	sfd := posix.socket(.UNIX, .STREAM)
	if sfd < 0 {
		k, d := map_posix_unix_errno(posix.errno())
		return 0, k, d, false
	}
	configure_posix_unix_socket(sfd)
	if posix.bind(sfd, (^posix.sockaddr)(&addr), alen) != .OK {
		en := posix.errno()
		_ = posix.close(sfd)
		k, d := map_posix_unix_errno(en)
		return 0, k, d, false
	}
	eff_backlog := c.int(backlog if backlog > 0 else 128)
	if posix.listen(sfd, eff_backlog) != .OK {
		en := posix.errno()
		_ = posix.close(sfd)
		k, d := map_posix_unix_errno(en)
		return 0, k, d, false
	}
	return i64(sfd), "", "", true
}

os_unix_accept :: proc(listen_fd: i64) -> (client_fd: i64, err_kind: string, err_msg: string, ok: bool) {
	if listen_fd <= 0 {
		return 0, "Closed", "UnixListener is closed", false
	}
	for {
		peer_addr: posix.sockaddr_un
		peer_len := posix.socklen_t(size_of(peer_addr))
		cfd := posix.accept(posix.FD(listen_fd), (^posix.sockaddr)(&peer_addr), &peer_len)
		if cfd >= 0 {
			configure_posix_unix_socket(cfd)
			return i64(cfd), "", "", true
		}
		en := posix.errno()
		if en == .EINTR {
			continue
		}
		k, d := map_posix_unix_errno(en)
		return 0, k, d, false
	}
}

os_unix_recv :: proc(fd: i64, dst: []u8) -> (n: int, err_kind: string, err_msg: string, ok: bool) {
	if fd <= 0 {
		return 0, "Closed", "UnixStream is closed", false
	}
	if len(dst) == 0 {
		return 0, "", "", true
	}
	for {
		rc := posix.recv(posix.FD(fd), raw_data(dst), c.size_t(len(dst)), {})
		if rc >= 0 {
			return int(rc), "", "", true
		}
		en := posix.errno()
		if en == .EINTR {
			continue
		}
		k, d := map_posix_unix_errno(en)
		return 0, k, d, false
	}
}

os_unix_send :: proc(fd: i64, src: []u8) -> (n: int, err_kind: string, err_msg: string, ok: bool) {
	if fd <= 0 {
		return 0, "Closed", "UnixStream is closed", false
	}
	if len(src) == 0 {
		return 0, "", "", true
	}
	flags: posix.Msg_Flags = {}
	when ODIN_OS == .Linux {
		flags = {.NOSIGNAL}
	}
	written := 0
	for written < len(src) {
		rem := src[written:]
		rc := posix.send(posix.FD(fd), raw_data(rem), c.size_t(len(rem)), flags)
		if rc > 0 {
			written += int(rc)
			continue
		}
		if rc == 0 {
			break
		}
		en := posix.errno()
		if en == .EINTR {
			continue
		}
		k, d := map_posix_unix_errno(en)
		return written, k, d, false
	}
	return written, "", "", true
}

os_unix_shutdown_write :: proc(fd: i64) -> (err_kind: string, err_msg: string, ok: bool) {
	if fd <= 0 {
		return "Closed", "UnixStream is closed", false
	}
	if posix.shutdown(posix.FD(fd), .WR) != .OK {
		k, d := map_posix_unix_errno(posix.errno())
		return k, d, false
	}
	return "", "", true
}

os_unix_close :: proc(fd: i64) {
	if fd > 0 {
		_ = posix.close(posix.FD(fd))
	}
}
