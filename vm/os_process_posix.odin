#+build !windows
package vm

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:io"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"

// ============================================================================
// POSIX Subprocess Spawning via `posix_spawn` & Event-Driven Pipe Capture
// Avoids `fork()` page-table duplication on large VM heaps and busy-spin polls.
// ============================================================================

@(private = "file")
PosixSpawnFileActions :: struct #align(16) {
	_opaque: [128]u8,
}

when ODIN_OS == .Darwin {
	foreign import libc_spawn "system:System"
} else {
	foreign import libc_spawn "system:c"
}

@(default_calling_convention = "c")
foreign libc_spawn {
	@(private = "file")
	posix_spawn_file_actions_init :: proc(actions: ^PosixSpawnFileActions) -> c.int ---
	@(private = "file")
	posix_spawn_file_actions_destroy :: proc(actions: ^PosixSpawnFileActions) -> c.int ---
	@(private = "file")
	posix_spawn_file_actions_adddup2 :: proc(actions: ^PosixSpawnFileActions, fildes: c.int, newfildes: c.int) -> c.int ---
	@(private = "file")
	posix_spawn_file_actions_addopen :: proc(actions: ^PosixSpawnFileActions, fildes: c.int, path: cstring, oflag: c.int, mode: c.uint) -> c.int ---
	@(private = "file")
	access :: proc(path: cstring, amode: c.int) -> c.int ---
}

@(private = "file")
AddChdirFn :: #type proc "c" (actions: ^PosixSpawnFileActions, path: cstring) -> c.int

@(private = "file")
ADDCHDIR_UNRESOLVED :: uintptr(0)
@(private = "file")
ADDCHDIR_UNAVAILABLE :: ~uintptr(0)
@(private = "file")
g_addchdir_sym: uintptr

// Dynamically resolves `posix_spawn_file_actions_addchdir_np` (or POSIX.1-2024
// `posix_spawn_file_actions_addchdir`) at runtime so cross-linked release binaries
// targeting baseline glibc (< 2.29) link cleanly while still avoiding `fork()` on modern hosts.
@(private = "file")
get_posix_spawn_addchdir :: proc() -> AddChdirFn {
	cached := intrinsics.atomic_load_explicit(&g_addchdir_sym, .Acquire)
	if cached == ADDCHDIR_UNRESOLVED {
		fn_ptr: rawptr = nil
		if self_h := posix.dlopen(nil, {.LAZY}); self_h != nil {
			fn_ptr = posix.dlsym(self_h, "posix_spawn_file_actions_addchdir_np")
			if fn_ptr == nil {
				fn_ptr = posix.dlsym(self_h, "posix_spawn_file_actions_addchdir")
			}
		}
		cached = ADDCHDIR_UNAVAILABLE if fn_ptr == nil else uintptr(fn_ptr)
		intrinsics.atomic_store_explicit(&g_addchdir_sym, cached, .Release)
	}
	if cached == ADDCHDIR_UNAVAILABLE {
		return nil
	}
	return AddChdirFn(rawptr(cached))
}

@(private = "file")
POSIX_X_OK :: c.int(1)

@(private = "file")
posix_errno_to_os_error :: proc(e: posix.Errno) -> os.Error {
	#partial switch e {
	case .NONE:
		return nil
	case .ENOENT, .ENOTDIR:
		return os.General_Error.Not_Exist
	case .EACCES, .EPERM:
		return io.Error.Permission_Denied
	case .EEXIST:
		return os.General_Error.Exist
	case .EISDIR:
		return os.General_Error.Is_Dir
	case .EPIPE:
		return os.General_Error.Broken_Pipe
	case .ETIMEDOUT:
		return os.General_Error.Timeout
	case .ENOMEM:
		return runtime.Allocator_Error.Out_Of_Memory
	case:
		return os.General_Error.Invalid_Command
	}
}

@(private = "file")
check_posix_executable :: proc(path_str: string, alloc: mem.Allocator) -> (cstring, os.Error) {
	fi, serr := os.stat(path_str, alloc)
	if serr != nil {
		return nil, serr
	}
	if fi.type == .Directory {
		return nil, io.Error.Permission_Denied
	}
	cpath, aerr := strings.clone_to_cstring(path_str, alloc)
	if aerr != nil {
		return nil, aerr
	}
	if access(cpath, POSIX_X_OK) != 0 {
		return nil, posix_errno_to_os_error(posix.errno())
	}
	return cpath, nil
}

@(private = "file")
make_posix_abs_path :: proc(p: string, base_dir: string, alloc: mem.Allocator) -> string {
	if len(p) > 0 && p[0] == '/' {
		return p
	}
	if len(base_dir) > 0 {
		abs_base := base_dir
		if abs_base[0] != '/' {
			if cwd, cerr := os.get_working_directory(alloc); cerr == nil && len(cwd) > 0 {
				abs_base = strings.concatenate({cwd, "/", abs_base}, alloc)
			}
		}
		return strings.concatenate({abs_base, "/", p}, alloc)
	}
	if cwd, cerr := os.get_working_directory(alloc); cerr == nil && len(cwd) > 0 {
		return strings.concatenate({cwd, "/", p}, alloc)
	}
	return p
}

@(private = "file")
resolve_posix_spawn_executable :: proc(desc: os.Process_Desc, alloc: mem.Allocator) -> (cstring, os.Error) {
	exe_name := desc.command[0]
	if len(exe_name) == 0 {
		return nil, os.General_Error.Invalid_Command
	}

	if strings.index_byte(exe_name, '/') >= 0 {
		cand := exe_name
		if desc.working_dir != "" && exe_name[0] != '/' {
			cand = make_posix_abs_path(exe_name, desc.working_dir, alloc)
		}
		return check_posix_executable(cand, alloc)
	}

	path_val := ""
	found_path := false
	if desc.env != nil {
		for kv in desc.env {
			if strings.has_prefix(kv, "PATH=") {
				path_val = kv[5:]
				found_path = true
				break
			}
		}
	}
	if !found_path {
		path_val, _ = os.lookup_env_alloc("PATH", alloc)
	}

	rem := path_val
	for len(rem) > 0 {
		colon := strings.index_byte(rem, ':')
		dir := rem
		if colon >= 0 {
			dir = rem[:colon]
			rem = rem[colon + 1:]
		} else {
			rem = ""
		}
		if len(dir) == 0 {
			dir = "."
		}
		cand := strings.concatenate({dir, "/", exe_name}, alloc)
		if desc.working_dir != "" && cand[0] != '/' {
			cand = make_posix_abs_path(cand, "", alloc)
		}
		if cpath, err := check_posix_executable(cand, alloc); err == nil {
			return cpath, nil
		}
	}

	// Fallback to working_dir / current directory to match Odin `core:os` semantics
	local_cand := make_posix_abs_path(exe_name, desc.working_dir, alloc) if desc.working_dir != "" else strings.concatenate({"./", exe_name}, alloc)
	return check_posix_executable(local_cand, alloc)
}

os_process_start :: proc(desc: os.Process_Desc) -> (process: os.Process, err: os.Error) {
	if len(desc.command) == 0 {
		return {}, os.General_Error.Invalid_Command
	}

	addchdir_fn: AddChdirFn = nil
	if desc.working_dir != "" {
		addchdir_fn = get_posix_spawn_addchdir()
		if addchdir_fn == nil {
			return os.process_start(desc)
		}
	}

	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	talloc := context.temp_allocator

	cwd_cstr: cstring = nil
	if desc.working_dir != "" {
		fi, derr := os.stat(desc.working_dir, talloc)
		if derr != nil {
			return {}, derr
		}
		if fi.type != .Directory {
			return {}, os.General_Error.Invalid_Dir
		}
		cwd_cstr = strings.clone_to_cstring(desc.working_dir, talloc) or_return
	}

	exe_cstr := resolve_posix_spawn_executable(desc, talloc) or_return

	cargs := make([]cstring, len(desc.command) + 1, talloc) or_return
	for part, i in desc.command {
		cargs[i] = strings.clone_to_cstring(part, talloc) or_return
	}

	envp: [^]cstring
	if desc.env == nil {
		when !ODIN_NO_CRT {
			envp = posix.environ
		} else {
			cur_envs, eerr := os.environ(talloc)
			if eerr != nil {
				return {}, eerr
			}
			cenv := make([]cstring, len(cur_envs) + 1, talloc) or_return
			for kv, i in cur_envs {
				cenv[i] = strings.clone_to_cstring(kv, talloc) or_return
			}
			envp = raw_data(cenv)
		}
	} else {
		cenv := make([]cstring, len(desc.env) + 1, talloc) or_return
		for kv, i in desc.env {
			cenv[i] = strings.clone_to_cstring(kv, talloc) or_return
		}
		envp = raw_data(cenv)
	}

	actions: PosixSpawnFileActions
	if rc := posix_spawn_file_actions_init(&actions); rc != 0 {
		return {}, posix_errno_to_os_error(posix.Errno(rc))
	}
	defer _ = posix_spawn_file_actions_destroy(&actions)

	if desc.stdin != nil {
		if rc := posix_spawn_file_actions_adddup2(&actions, c.int(os.fd(desc.stdin)), 0); rc != 0 {
			return {}, posix_errno_to_os_error(posix.Errno(rc))
		}
	} else {
		if rc := posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", c.int(posix.O_RDONLY), 0); rc != 0 {
			return {}, posix_errno_to_os_error(posix.Errno(rc))
		}
	}

	if desc.stdout != nil {
		if rc := posix_spawn_file_actions_adddup2(&actions, c.int(os.fd(desc.stdout)), 1); rc != 0 {
			return {}, posix_errno_to_os_error(posix.Errno(rc))
		}
	} else {
		if rc := posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", c.int(posix.O_WRONLY), 0); rc != 0 {
			return {}, posix_errno_to_os_error(posix.Errno(rc))
		}
	}

	if desc.stderr != nil {
		if rc := posix_spawn_file_actions_adddup2(&actions, c.int(os.fd(desc.stderr)), 2); rc != 0 {
			return {}, posix_errno_to_os_error(posix.Errno(rc))
		}
	} else {
		if rc := posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", c.int(posix.O_WRONLY), 0); rc != 0 {
			return {}, posix_errno_to_os_error(posix.Errno(rc))
		}
	}

	if cwd_cstr != nil && addchdir_fn != nil {
		if rc := addchdir_fn(&actions, cwd_cstr); rc != 0 {
			return {}, posix_errno_to_os_error(posix.Errno(rc))
		}
	}

	child_pid: posix.pid_t
	spawn_errno := posix.posix_spawn(&child_pid, exe_cstr, &actions, nil, raw_data(cargs), envp)
	if spawn_errno != .NONE {
		return {}, posix_errno_to_os_error(spawn_errno)
	}

	process, _ = os.process_open(int(child_pid))
	if process.pid == 0 {
		process.pid = int(child_pid)
		process.handle = ~uintptr(0)
	}
	return process, nil
}

os_process_exec :: proc(
	desc: os.Process_Desc,
	stdin_bytes: []u8,
	allocator: mem.Allocator,
) -> (state: os.Process_State, stdout: []u8, stderr: []u8, err: os.Error) {
	has_stdin := len(stdin_bytes) > 0
	stdin_r: ^os.File = nil
	stdin_w: ^os.File = nil
	if has_stdin {
		stdin_r, stdin_w = os.pipe() or_return
	}

	stdout_r, stdout_w, perr2 := os.pipe()
	if perr2 != nil {
		if has_stdin {
			_ = os.close(stdin_r)
			_ = os.close(stdin_w)
		}
		return {}, nil, nil, perr2
	}
	defer os.close(stdout_r)

	stderr_r, stderr_w, perr3 := os.pipe()
	if perr3 != nil {
		_ = os.close(stdout_w)
		if has_stdin {
			_ = os.close(stdin_r)
			_ = os.close(stdin_w)
		}
		return {}, nil, nil, perr3
	}
	defer os.close(stderr_r)

	proc_handle: os.Process
	{
		defer os.close(stdout_w)
		defer os.close(stderr_w)
		defer if has_stdin {
			_ = os.close(stdin_r)
		}

		d := desc
		d.stdin = stdin_r
		d.stdout = stdout_w
		d.stderr = stderr_w
		proc_handle, err = os_process_start(d)
		if err != nil {
			if has_stdin {
				_ = os.close(stdin_w)
			}
			return {}, nil, nil, err
		}
	}

	in_w_fd: posix.FD = -1
	stdin_closed := !has_stdin
	if has_stdin {
		in_w_fd = posix.FD(os.fd(stdin_w))
		fl := posix.fcntl(in_w_fd, .GETFL)
		if fl >= 0 {
			_ = posix.fcntl(in_w_fd, .SETFL, fl | c.int(posix.O_NONBLOCK))
		}
	}

	out_fd := posix.FD(os.fd(stdout_r))
	err_fd := posix.FD(os.fd(stderr_r))

	stdout_b := make([dynamic]u8, 0, allocator)
	stderr_b := make([dynamic]u8, 0, allocator)
	in_off := 0
	stdout_done := false
	stderr_done := false
	buf: [8192]u8

	for !stdin_closed || !stdout_done || !stderr_done {
		pfds := [3]posix.pollfd{
			{
				fd      = -1 if stdout_done else out_fd,
				events  = {.IN, .HUP},
				revents = {},
			},
			{
				fd      = -1 if stderr_done else err_fd,
				events  = {.IN, .HUP},
				revents = {},
			},
			{
				fd      = -1 if stdin_closed else in_w_fd,
				events  = {.OUT, .HUP},
				revents = {},
			},
		}

		rc := posix.poll(raw_data(pfds[:]), 3, -1)
		if rc < 0 {
			e := posix.errno()
			if e == .EINTR {
				continue
			}
			err = posix_errno_to_os_error(e)
			break
		}

		if !stdout_done && pfds[0].revents != {} {
			n, rerr := os.read(stdout_r, buf[:])
			if n > 0 {
				append(&stdout_b, ..buf[:n])
			}
			if n == 0 || rerr == .EOF || rerr == .Broken_Pipe {
				stdout_done = true
			} else if rerr != nil {
				err = rerr
				break
			}
		}

		if !stderr_done && pfds[1].revents != {} {
			n, rerr := os.read(stderr_r, buf[:])
			if n > 0 {
				append(&stderr_b, ..buf[:n])
			}
			if n == 0 || rerr == .EOF || rerr == .Broken_Pipe {
				stderr_done = true
			} else if rerr != nil {
				err = rerr
				break
			}
		}

		if !stdin_closed && pfds[2].revents != {} {
			rem := len(stdin_bytes) - in_off
			if rem <= 0 {
				_ = os.close(stdin_w)
				stdin_closed = true
			} else {
				nw := posix.write(in_w_fd, raw_data(stdin_bytes[in_off:]), uint(rem))
				if nw > 0 {
					in_off += int(nw)
					if in_off >= len(stdin_bytes) {
						_ = os.close(stdin_w)
						stdin_closed = true
					}
				} else if nw < 0 {
					we := posix.errno()
					if we == .EINTR || we == .EAGAIN || we == .EWOULDBLOCK {
						// Retry on next poll cycle
					} else {
						_ = os.close(stdin_w)
						stdin_closed = true
					}
				}
			}
		}
	}

	if !stdin_closed {
		_ = os.close(stdin_w)
	}

	if err != nil {
		st, _ := os.process_wait(proc_handle, 0)
		if !st.exited {
			_ = os.process_kill(proc_handle)
			_, _ = os.process_wait(proc_handle)
		}
		return {}, nil, nil, err
	}

	state, err = os.process_wait(proc_handle)
	return state, stdout_b[:], stderr_b[:], err
}
