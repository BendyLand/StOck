#+build windows
package vm

import "base:intrinsics"
import "core:c"
import "core:c/libc"
import "core:os"
import win "core:sys/windows"
import "core:time"

// ============================================================================
// Layer-1 Windows Non-Blocking Poll & Async-Signal-Safe OS Signal Primitives
// (0 intra-package dependencies)
// ============================================================================

MAX_TRACKED_SIGNALS :: 64

g_sig_trapped_mask:     u64
g_sig_callback_mask:    u64
g_sig_pending_mask:     u64
g_sig_interrupted_flag: u32
g_sig_unread_counts:    [MAX_TRACKED_SIGNALS]u32
g_sig_total_counts:     [MAX_TRACKED_SIGNALS]u32

OsPollEntry :: struct {
	is_socket:  bool,
	is_closed:  bool,
	file:       ^os.File,
	sock_fd:    i64,
	want_write: bool,
	rev_ready:  bool,
	rev_hup:    bool,
}

os_poll_single_file :: proc(f: ^os.File, want_write: bool, timeout_ms: int) -> (has_ready: bool, has_hup: bool, interrupted: bool, ok: bool) {
	if f == nil {
		return false, true, false, true
	}
	if want_write {
		return true, false, false, true
	}
	deadline := time.tick_now()
	wait_ns := i64(timeout_ms) * 1_000_000
	for {
		hd, perr := os.pipe_has_data(f)
		if hd {
			return true, false, false, true
		}
		if perr == .Broken_Pipe {
			return false, true, false, true
		}
		if perr != nil {
			// Regular disk files on Windows do not support PeekNamedPipe; treat as readable.
			return true, false, false, true
		}
		if timeout_ms == 0 {
			return false, false, false, true
		}
		if intrinsics.atomic_load_explicit(&g_sig_pending_mask, .Acquire) != 0 {
			return false, false, true, true
		}
		if timeout_ms > 0 && i64(time.duration_nanoseconds(time.tick_since(deadline))) >= wait_ns {
			return false, false, false, true
		}
		time.sleep(1 * time.Millisecond)
	}
}

os_poll_entries :: proc(entries: []OsPollEntry, timeout_ms: int) -> (ready_count: int, interrupted: bool, err_str: string, ok: bool) {
	n := len(entries)
	if n == 0 {
		return 0, false, "", true
	}
	start := time.tick_now()
	limit_ns := i64(timeout_ms) * 1_000_000
	for {
		cnt := 0
		any_valid := false
		for &e in entries {
			e.rev_ready = false
			e.rev_hup = false
			if e.is_closed do continue
			if e.is_socket {
				if e.sock_fd == 0 do continue
				any_valid = true
				fds: win.fd_set
				fds.fd_count = 1
				fds.fd_array[0] = win.SOCKET(e.sock_fd)
				tv := win.timeval{tv_sec = 0, tv_usec = 0}
				rc: c.int
				if e.want_write {
					rc = win.select(0, nil, &fds, nil, &tv)
				} else {
					rc = win.select(0, &fds, nil, nil, &tv)
				}
				if rc > 0 {
					e.rev_ready = true
					cnt += 1
				}
			} else if e.file != nil {
				any_valid = true
				if e.want_write {
					e.rev_ready = true
					cnt += 1
				} else {
					hd, perr := os.pipe_has_data(e.file)
					if hd {
						e.rev_ready = true
						cnt += 1
					} else if perr == .Broken_Pipe {
						e.rev_hup = true
						cnt += 1
					} else if perr != nil {
						e.rev_ready = true
						cnt += 1
					}
				}
			}
		}
		if !any_valid || cnt > 0 || timeout_ms == 0 {
			return cnt, false, "", true
		}
		if intrinsics.atomic_load_explicit(&g_sig_pending_mask, .Acquire) != 0 {
			return 0, true, "", true
		}
		if timeout_ms > 0 && i64(time.duration_nanoseconds(time.tick_since(start))) >= limit_ns {
			return 0, false, "", true
		}
		time.sleep(1 * time.Millisecond)
	}
}

win_c_signal_handler :: proc "c" (sig: c.int) {
	s := int(sig)
	if s <= 0 || s >= MAX_TRACKED_SIGNALS {
		return
	}
	_ = libc.signal(sig, win_c_signal_handler)
	_ = intrinsics.atomic_add_explicit(&g_sig_total_counts[s], 1, .Relaxed)
	_ = intrinsics.atomic_add_explicit(&g_sig_unread_counts[s], 1, .Relaxed)
	if s == int(libc.SIGINT) || s == int(libc.SIGTERM) {
		intrinsics.atomic_store_explicit(&g_sig_interrupted_flag, 1, .Release)
	}
	_ = intrinsics.atomic_or_explicit(&g_sig_pending_mask, u64(1) << u64(s), .Release)
}

os_sig_parse_upper :: proc(upper: string) -> (signum: int, canon_name: string, trappable: bool, ok: bool) {
	switch upper {
	case "SIGINT":  return int(libc.SIGINT),  "SIGINT",  true, true
	case "SIGTERM": return int(libc.SIGTERM), "SIGTERM", true, true
	case "SIGABRT": return int(libc.SIGABRT), "SIGABRT", true, true
	}
	return 0, "", false, false
}

os_sig_is_trappable :: proc(signum: int) -> bool {
	return signum == int(libc.SIGINT) || signum == int(libc.SIGTERM) || signum == int(libc.SIGABRT)
}

os_sig_number_to_name :: proc(signum: int) -> (string, bool) {
	switch signum {
	case int(libc.SIGINT):  return "SIGINT", true
	case int(libc.SIGTERM): return "SIGTERM", true
	case int(libc.SIGABRT): return "SIGABRT", true
	}
	return "", false
}

os_sig_int_term_mask :: proc() -> u64 {
	return (u64(1) << u64(int(libc.SIGINT))) | (u64(1) << u64(int(libc.SIGTERM)))
}

os_sig_install_trap :: proc(signum: int) -> bool {
	if !os_sig_is_trappable(signum) do return false
	prev := libc.signal(c.int(signum), win_c_signal_handler)
	return rawptr(prev) != libc.SIG_ERR
}

os_sig_install_ignore :: proc(signum: int) -> bool {
	if !os_sig_is_trappable(signum) do return false
	prev := libc.signal(c.int(signum), auto_cast libc.SIG_IGN)
	return rawptr(prev) != libc.SIG_ERR
}

os_sig_install_default :: proc(signum: int) -> bool {
	if !os_sig_is_trappable(signum) do return false
	prev := libc.signal(c.int(signum), auto_cast libc.SIG_DFL)
	return rawptr(prev) != libc.SIG_ERR
}

os_sig_kill_pid :: proc(pid: int, signum: int, self_thread: bool) -> (err_kind: string, err_detail: string, ok: bool) {
	if pid == os.get_pid() {
		if libc.raise(c.int(signum)) != 0 {
			return "Other", "raise() failed", false
		}
		return "", "", true
	}
	return "Other", "Cross-process Signal.send is only supported on POSIX", false
}
