#+build !windows
package vm

import "base:intrinsics"
import "core:c"
import "core:os"
import "core:sys/posix"

// ============================================================================
// Layer-1 POSIX Non-Blocking Poll & Async-Signal-Safe OS Signal Primitives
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
	ev: posix.Poll_Event = {.OUT, .HUP} if want_write else {.IN, .HUP}
	pfd := [1]posix.pollfd{
		{
			fd      = posix.FD(os.fd(f)),
			events  = ev,
			revents = {},
		},
	}
	t_c: c.int = -1 if timeout_ms < 0 else c.int(min(timeout_ms, int(max(c.int))))
	rc := posix.poll(raw_data(pfd[:]), 1, t_c)
	if rc < 0 {
		if posix.errno() == .EINTR {
			return false, false, true, true
		}
		return false, false, false, false
	}
	if rc == 0 {
		return false, false, false, true
	}
	rev := pfd[0].revents
	if want_write {
		return (.OUT in rev) || (.WRNORM in rev), (.HUP in rev) || (.ERR in rev), false, true
	}
	return (.IN in rev) || (.RDNORM in rev), (.HUP in rev) || (.ERR in rev), false, true
}

os_poll_entries :: proc(entries: []OsPollEntry, timeout_ms: int) -> (ready_count: int, interrupted: bool, err_str: string, ok: bool) {
	n := len(entries)
	if n == 0 {
		return 0, false, "", true
	}
	pfds := make([]posix.pollfd, n, context.temp_allocator)
	any_valid := false
	for &e, i in entries {
		e.rev_ready = false
		e.rev_hup = false
		fd_v: posix.FD = -1
		if !e.is_closed {
			if e.is_socket {
				if e.sock_fd != 0 {
					fd_v = posix.FD(e.sock_fd)
				}
			} else if e.file != nil {
				fd_v = posix.FD(os.fd(e.file))
			}
		}
		if fd_v >= 0 {
			any_valid = true
		}
		ev: posix.Poll_Event = {.OUT, .HUP} if e.want_write else {.IN, .HUP}
		pfds[i] = posix.pollfd{
			fd      = fd_v,
			events  = ev,
			revents = {},
		}
	}
	if !any_valid {
		return 0, false, "", true
	}
	t_c: c.int = -1 if timeout_ms < 0 else c.int(min(timeout_ms, int(max(c.int))))
	rc := posix.poll(raw_data(pfds), posix.nfds_t(n), t_c)
	if rc < 0 {
		if posix.errno() == .EINTR {
			return 0, true, "", true
		}
		return 0, false, string(posix.strerror(posix.errno())), false
	}
	cnt := 0
	for &e, i in entries {
		if pfds[i].fd < 0 do continue
		rev := pfds[i].revents
		if e.want_write {
			e.rev_ready = (.OUT in rev) || (.WRNORM in rev)
		} else {
			e.rev_ready = (.IN in rev) || (.RDNORM in rev)
		}
		e.rev_hup = (.HUP in rev) || (.ERR in rev)
		if e.rev_ready || e.rev_hup {
			cnt += 1
		}
	}
	return cnt, false, "", true
}

posix_c_signal_handler :: proc "c" (sig: posix.Signal) {
	s := int(c.int(sig))
	if s <= 0 || s >= MAX_TRACKED_SIGNALS {
		return
	}
	_ = intrinsics.atomic_add_explicit(&g_sig_total_counts[s], 1, .Relaxed)
	_ = intrinsics.atomic_add_explicit(&g_sig_unread_counts[s], 1, .Relaxed)
	if s == int(c.int(posix.Signal.SIGINT)) || s == int(c.int(posix.Signal.SIGTERM)) {
		intrinsics.atomic_store_explicit(&g_sig_interrupted_flag, 1, .Release)
	}
	_ = intrinsics.atomic_or_explicit(&g_sig_pending_mask, u64(1) << u64(s), .Release)
}

os_sig_parse_upper :: proc(upper: string) -> (signum: int, canon_name: string, trappable: bool, ok: bool) {
	switch upper {
	case "SIGINT":   return int(c.int(posix.Signal.SIGINT)),   "SIGINT",   true,  true
	case "SIGTERM":  return int(c.int(posix.Signal.SIGTERM)),  "SIGTERM",  true,  true
	case "SIGHUP":   return int(c.int(posix.Signal.SIGHUP)),   "SIGHUP",   true,  true
	case "SIGQUIT":  return int(c.int(posix.Signal.SIGQUIT)),  "SIGQUIT",  true,  true
	case "SIGUSR1":  return int(c.int(posix.Signal.SIGUSR1)),  "SIGUSR1",  true,  true
	case "SIGUSR2":  return int(c.int(posix.Signal.SIGUSR2)),  "SIGUSR2",  true,  true
	case "SIGALRM":  return int(c.int(posix.Signal.SIGALRM)),  "SIGALRM",  true,  true
	case "SIGPIPE":  return int(c.int(posix.Signal.SIGPIPE)),  "SIGPIPE",  true,  true
	case "SIGCHLD":  return int(c.int(posix.Signal.SIGCHLD)),  "SIGCHLD",  true,  true
	case "SIGCONT":  return int(c.int(posix.Signal.SIGCONT)),  "SIGCONT",  true,  true
	case "SIGTSTP":  return int(c.int(posix.Signal.SIGTSTP)),  "SIGTSTP",  true,  true
	case "SIGABRT":  return int(c.int(posix.Signal.SIGABRT)),  "SIGABRT",  true,  true
	case "SIGWINCH": return int(posix.SIGWINCH),               "SIGWINCH", true,  true
	case "SIGKILL":  return int(c.int(posix.Signal.SIGKILL)),  "SIGKILL",  false, true
	case "SIGSTOP":  return int(c.int(posix.Signal.SIGSTOP)),  "SIGSTOP",  false, true
	}
	return 0, "", false, false
}

os_sig_is_trappable :: proc(signum: int) -> bool {
	if signum <= 0 || signum >= MAX_TRACKED_SIGNALS {
		return false
	}
	if signum == int(c.int(posix.Signal.SIGKILL)) || signum == int(c.int(posix.Signal.SIGSTOP)) {
		return false
	}
	return true
}

os_sig_number_to_name :: proc(signum: int) -> (string, bool) {
	switch signum {
	case int(c.int(posix.Signal.SIGINT)):   return "SIGINT", true
	case int(c.int(posix.Signal.SIGTERM)):  return "SIGTERM", true
	case int(c.int(posix.Signal.SIGHUP)):   return "SIGHUP", true
	case int(c.int(posix.Signal.SIGQUIT)):  return "SIGQUIT", true
	case int(c.int(posix.Signal.SIGUSR1)):  return "SIGUSR1", true
	case int(c.int(posix.Signal.SIGUSR2)):  return "SIGUSR2", true
	case int(c.int(posix.Signal.SIGALRM)):  return "SIGALRM", true
	case int(c.int(posix.Signal.SIGPIPE)):  return "SIGPIPE", true
	case int(c.int(posix.Signal.SIGCHLD)):  return "SIGCHLD", true
	case int(c.int(posix.Signal.SIGCONT)):  return "SIGCONT", true
	case int(c.int(posix.Signal.SIGTSTP)):  return "SIGTSTP", true
	case int(c.int(posix.Signal.SIGABRT)):  return "SIGABRT", true
	case int(posix.SIGWINCH):               return "SIGWINCH", true
	case int(c.int(posix.Signal.SIGKILL)):  return "SIGKILL", true
	case int(c.int(posix.Signal.SIGSTOP)):  return "SIGSTOP", true
	}
	return "", false
}

os_sig_int_term_mask :: proc() -> u64 {
	return (u64(1) << u64(int(c.int(posix.Signal.SIGINT)))) | (u64(1) << u64(int(c.int(posix.Signal.SIGTERM))))
}

os_sig_install_trap :: proc(signum: int) -> bool {
	if !os_sig_is_trappable(signum) {
		return false
	}
	sig := posix.Signal(c.int(signum))
	act: posix.sigaction_t
	posix.sigemptyset(&act.sa_mask)
	act.sa_flags = {}
	act.sa_handler = posix_c_signal_handler
	if posix.sigaction(sig, &act, nil) != .OK {
		return false
	}
	// Ensure `sig` is unblocked on the trapping thread even if inherited `sigprocmask`
	// from a parent daemon / container / service runner had masked it.
	uset: posix.sigset_t
	posix.sigemptyset(&uset)
	_ = posix.sigaddset(&uset, sig)
	_ = posix.pthread_sigmask(.UNBLOCK, &uset, nil)
	return true
}

os_sig_install_ignore :: proc(signum: int) -> bool {
	if !os_sig_is_trappable(signum) {
		return false
	}
	act: posix.sigaction_t
	posix.sigemptyset(&act.sa_mask)
	act.sa_flags = {}
	act.sa_handler = auto_cast posix.SIG_IGN
	return posix.sigaction(posix.Signal(c.int(signum)), &act, nil) == .OK
}

os_sig_install_default :: proc(signum: int) -> bool {
	if !os_sig_is_trappable(signum) {
		return false
	}
	act: posix.sigaction_t
	posix.sigemptyset(&act.sa_mask)
	act.sa_flags = {}
	act.sa_handler = auto_cast posix.SIG_DFL
	return posix.sigaction(posix.Signal(c.int(signum)), &act, nil) == .OK
}

os_sig_kill_pid :: proc(pid: int, signum: int, self_thread: bool) -> (err_kind: string, err_detail: string, ok: bool) {
	sig := posix.Signal(c.int(signum))
	if self_thread && pid == os.get_pid() {
		if posix.raise(sig) != .OK {
			en := posix.errno()
			return "Other", string(posix.strerror(en)), false
		}
		return "", "", true
	}
	if posix.kill(posix.pid_t(pid), sig) != .OK {
		en := posix.errno()
		kind := "PermissionDenied" if en == .EPERM else ("NotFound" if en == .ESRCH else "Other")
		return kind, string(posix.strerror(en)), false
	}
	return "", "", true
}
