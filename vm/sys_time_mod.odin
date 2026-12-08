package vm

import "core:c/libc"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"
import dt "core:time/datetime"

import "../heap"
import "../types"
import "../utils"

// Monotonic origin captured at process startup for `Time.monoNanos` / `Time.monoMillis`
process_mono_origin := time.tick_now()

is_sys_process_time_module_tag :: proc(tag: string) -> bool {
	return tag == "Sys#Module" ||
	       tag == "Process#Module" ||
	       tag == "Time#Module" ||
	       tag == "DateTime#Module"
}

// ============================================================================
// 1. Sys#Module (`std.os`) — Host Info, CLI Args, & Environment
// ============================================================================

host_os_name :: proc() -> string {
	when ODIN_OS == .Linux {
		return "linux"
	} else when ODIN_OS == .Darwin {
		return "macos"
	} else when ODIN_OS == .Windows {
		return "windows"
	} else when ODIN_OS == .FreeBSD {
		return "freebsd"
	} else when ODIN_OS == .OpenBSD {
		return "openbsd"
	} else {
		return "unknown"
	}
}

host_arch_name :: proc() -> string {
	when ODIN_ARCH == .amd64 {
		return "x86_64"
	} else when ODIN_ARCH == .arm64 {
		return "arm64"
	} else when ODIN_ARCH == .i386 {
		return "x86"
	} else when ODIN_ARCH == .riscv64 {
		return "riscv64"
	} else when ODIN_ARCH == .wasm32 || ODIN_ARCH == .wasm64p32 {
		return "wasm32"
	} else {
		return "unknown"
	}
}

build_program_args_list :: proc(vm: ^VM, allocator: mem.Allocator) -> types.Data {
	elems := make([]types.Data, len(vm.program_args), allocator)
	for a, idx in vm.program_args {
		elems[idx] = types.Data{kind = string, value = strings.clone(a, allocator)}
	}
	return make_list_from_slice(vm, elems)
}

eval_sys_property :: proc(vm: ^VM, member: string, allocator: mem.Allocator) -> (types.Data, bool) {
	if member == "toString" {
		return types.Data{kind = string, value = "Sys"}, true
	}
	// Pure target constants safe even in comptime if needed, though Sys is primarily runtime
	switch member {
	case "os":
		return types.Data{kind = string, value = host_os_name()}, true
	case "arch":
		return types.Data{kind = string, value = host_arch_name()}, true
	}

	if vm.comptime_mode {
		vm.comptime_aborted = true
		return types.Data{}, true
	}

	switch member {
	case "args":
		return build_program_args_list(vm, allocator), true
	case "cpuCount":
		return types.data(i64(os.get_processor_core_count()), nil), true
	case "pid":
		return types.data(i64(os.get_pid()), nil), true
	case "ppid":
		return types.data(i64(os.get_ppid()), nil), true
	case "cwd":
		dir, err := os.get_working_directory(allocator)
		if err != nil {
			return alloc_err_variant(vm, os_err_to_io_error(vm, err, "cwd", allocator)), true
		}
		return alloc_ok_variant(vm, types.Data{kind = string, value = dir}), true
	case "homeDir":
		hdir, err := os.user_home_dir(allocator)
		if err != nil || hdir == "" {
			return alloc_none_variant(vm), true
		}
		return alloc_some_variant(vm, types.Data{kind = string, value = hdir}), true
	case "tempDir":
		tdir, err := os.temp_directory(allocator)
		if err != nil || tdir == "" {
			return types.Data{kind = string, value = "/tmp"}, true
		}
		return types.Data{kind = string, value = tdir}, true
	case "exePath":
		ep, err := os.get_executable_path(allocator)
		if err != nil {
			return alloc_err_variant(vm, os_err_to_io_error(vm, err, "exePath", allocator)), true
		}
		return alloc_ok_variant(vm, types.Data{kind = string, value = ep}), true
	case "envMap":
		envs, err := os.environ(allocator)
		m, r := alloc_map_obj(vm, false)
		if err == nil {
			for kv in envs {
				if eq := strings.index_byte(kv, '='); eq > 0 {
					k := types.Data{kind = string, value = strings.clone(kv[:eq], allocator)}
					v := types.Data{kind = string, value = strings.clone(kv[eq + 1:], allocator)}
					_, _ = map_put_internal(vm, m, k, v)
				}
			}
		}
		return r, true
	}
	return types.Data{}, false
}

handle_sys_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args := make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator)

	if arity == 0 {
		if prop, ok_p := eval_sys_property(vm, method_name, allocator); ok_p {
			if vm.comptime_aborted do return false
			push(vm, prop)
			return false
		}
		if method_name == "exit" {
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return false
			}
			flush_all_vm_outputs(vm)
			os.exit(0)
		}
	}

	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}

	if arity == 1 {
		switch method_name {
		case "exit":
			code := int(utils.to_int(args[0].value))
			flush_all_vm_outputs(vm)
			os.exit(code)
		case "env":
			key := utils.to_string(args[0].value)
			val, found := os.lookup_env_alloc(key, allocator)
			if !found {
				push(vm, alloc_none_variant(vm))
			} else {
				push(vm, alloc_some_variant(vm, types.Data{kind = string, value = val}))
			}
			return false
		case "unsetEnv":
			key := utils.to_string(args[0].value)
			push(vm, types.data(os.unset_env(key), nil))
			return false
		case "chdir":
			dir := utils.to_string(args[0].value)
			err := os.set_working_directory(dir)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, dir, allocator)))
			} else {
				push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			}
			return false
		}
	}

	if arity == 2 {
		switch method_name {
		case "envOrElse":
			key := utils.to_string(args[0].value)
			fallback := utils.to_string(args[1].value)
			val, found := os.lookup_env_alloc(key, allocator)
			if !found {
				push(vm, types.Data{kind = string, value = strings.clone(fallback, allocator)})
			} else {
				push(vm, types.Data{kind = string, value = val})
			}
			return false
		case "setEnv":
			key := utils.to_string(args[0].value)
			val := utils.to_string(args[1].value)
			err := os.set_env(key, val)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, key, allocator)))
			} else {
				push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			}
			return false
		}
	}

	fmt.eprintfln("Unknown Sys method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 2. Process#Module (`std.process`) & ChildProcess
// ============================================================================

extract_optional_cwd :: proc(vm: ^VM, d: types.Data) -> string {
	if d.kind == string {
		return d.value.(string)
	}
	if is_opt, is_some, payload := inspect_option_data(vm, d); is_opt && is_some {
		return utils.to_string(payload.value)
	}
	return ""
}

build_merged_process_env :: proc(vm: ^VM, env_arg: types.Data, allocator: mem.Allocator) -> []string {
	if env_arg.kind != types.ref {
		return nil
	}
	m, is_m := heap_at(vm, i64(env_arg.value.(types.ref))).(^heap.Map)
	if !is_m || m.live_count == 0 {
		return nil
	}

	merged := make(map[string]string, allocator = allocator)
	if base_envs, err := os.environ(allocator); err == nil {
		for kv in base_envs {
			if eq := strings.index_byte(kv, '='); eq > 0 {
				merged[kv[:eq]] = kv[eq + 1:]
			}
		}
	}
	for entry in m.entries {
		if entry.active {
			k := format_data(vm, entry.key, allocator)
			v := format_data(vm, entry.value, allocator)
			merged[k] = v
		}
	}

	out := make([dynamic]string, 0, len(merged), allocator)
	for k, v in merged {
		append(&out, fmt.aprintf("%s=%s", k, v, allocator = allocator))
	}
	return out[:]
}

alloc_process_result_struct :: proc(
	vm: ^VM,
	exit_code: int,
	stdout_raw: []u8,
	stderr_raw: []u8,
	allocator: mem.Allocator,
) -> types.Data {
	s := alloc_struct_raw(vm, "ProcessResult")
	s.has_refs = true
	s.inline[0] = {"$fields", types.Data{kind = string, value = "exitCode,stdout,stderr"}}
	s.inline[1] = {"exitCode", types.data(i64(exit_code), nil)}
	s.inline[2] = {"stdout", types.Data{kind = string, value = strings.clone_from_bytes(stdout_raw, allocator)}}
	s.inline[3] = {"stderr", types.Data{kind = string, value = strings.clone_from_bytes(stderr_raw, allocator)}}
	s.inline[4] = {"stdoutBytes", make_bytes_from_slice(vm, stdout_raw)}
	s.inline[5] = {"stderrBytes", make_bytes_from_slice(vm, stderr_raw)}
	s.inline[6] = {"success", types.data(exit_code == 0, nil)}
	s.count = 7

	id := alloc_heap_obj(vm, s)
	return types.data(types.ref(id), nil)
}

exec_process_with_stdin :: proc(
	desc: os.Process_Desc,
	stdin_bytes: []u8,
	allocator: mem.Allocator,
) -> (state: os.Process_State, stdout: []u8, stderr: []u8, err: os.Error) {
	if len(stdin_bytes) == 0 {
		return os.process_exec(desc, allocator)
	}

	stdin_r, stdin_w := os.pipe() or_return
	stdout_r, stdout_w := os.pipe() or_return
	defer os.close(stdout_r)
	stderr_r, stderr_w := os.pipe() or_return
	defer os.close(stderr_r)

	proc_handle: os.Process
	{
		defer os.close(stdin_r)
		defer os.close(stdout_w)
		defer os.close(stderr_w)
		d := desc
		d.stdin = stdin_r
		d.stdout = stdout_w
		d.stderr = stderr_w
		proc_handle, err = os.process_start(d)
		if err != nil {
			_ = os.close(stdin_w)
			return {}, nil, nil, err
		}
	}

	// Write stdin in chunks while draining all ready stdout/stderr pipe bytes to avoid >64 KiB deadlock
	stdout_b := make([dynamic]u8, 0, allocator)
	stderr_b := make([dynamic]u8, 0, allocator)
	in_off := 0
	stdin_closed := false
	stdout_done := false
	stderr_done := false
	buf: [8192]u8

	for !stdin_closed || !stdout_done || !stderr_done {
		did_io := false

		// Drain all currently available stdout bytes first so child never blocks writing stdout
		for !stdout_done {
			has_d, perr := os.pipe_has_data(stdout_r)
			if has_d || perr == .Broken_Pipe {
				n, rerr := os.read(stdout_r, buf[:])
				if n > 0 {
					append(&stdout_b, ..buf[:n])
					did_io = true
				}
				if rerr == .EOF || rerr == .Broken_Pipe || (perr == .Broken_Pipe && n == 0) {
					stdout_done = true
					break
				} else if rerr != nil {
					err = rerr
					break
				}
				if !has_d {
					break
				}
			} else if perr != nil {
				stdout_done = true
				break
			} else {
				break
			}
		}
		if err != nil do break

		// Drain all currently available stderr bytes
		for !stderr_done {
			has_d, perr := os.pipe_has_data(stderr_r)
			if has_d || perr == .Broken_Pipe {
				n, rerr := os.read(stderr_r, buf[:])
				if n > 0 {
					append(&stderr_b, ..buf[:n])
					did_io = true
				}
				if rerr == .EOF || rerr == .Broken_Pipe || (perr == .Broken_Pipe && n == 0) {
					stderr_done = true
					break
				} else if rerr != nil {
					err = rerr
					break
				}
				if !has_d {
					break
				}
			} else if perr != nil {
				stderr_done = true
				break
			} else {
				break
			}
		}
		if err != nil do break

		if !stdin_closed {
			chunk_end := min(len(stdin_bytes), in_off + 4096)
			if in_off < chunk_end {
				nw, werr := os.write(stdin_w, stdin_bytes[in_off:chunk_end])
				if nw > 0 {
					in_off += nw
					did_io = true
				}
				if werr != nil || in_off >= len(stdin_bytes) {
					_ = os.close(stdin_w)
					stdin_closed = true
				}
			} else {
				_ = os.close(stdin_w)
				stdin_closed = true
			}
		} else if !did_io && (!stdout_done || !stderr_done) {
			time.sleep(50 * time.Microsecond)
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

handle_process_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if arity == 0 && method_name == "toString" {
		_ = pop(vm, allocator)
		push(vm, types.Data{kind = string, value = "Process"})
		return false
	}

	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}

	args := make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator)

	if method_name == "shell" && (arity >= 1 && arity <= 2) {
		cmd_str := utils.to_string(args[0].value)
		cwd := extract_optional_cwd(vm, args[1]) if arity >= 2 else ""
		shell_cmd: []string
		when ODIN_OS == .Windows {
			shell_cmd = []string{"cmd", "/C", cmd_str}
		} else {
			shell_cmd = []string{"sh", "-c", cmd_str}
		}
		desc := os.Process_Desc{
			working_dir = cwd,
			command     = shell_cmd,
		}
		st, out_b, err_b, perr := os.process_exec(desc, allocator)
		if perr != nil {
			push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, perr, cmd_str, allocator)))
			return false
		}
		push(vm, alloc_ok_variant(vm, alloc_process_result_struct(vm, st.exit_code, out_b, err_b, allocator)))
		return false
	}

	if method_name == "run" && arity >= 1 && arity <= 4 {
		seq := extract_seq_slice(vm, args[0], allocator)
		if len(seq) == 0 {
			push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", "Process.run requires a non-empty command list", allocator)))
			return false
		}
		cmd_strs := make([]string, len(seq), allocator)
		for el, idx in seq {
			cmd_strs[idx] = format_data(vm, el, allocator)
		}
		cwd := extract_optional_cwd(vm, args[1]) if arity >= 2 else ""
		env_slice := build_merged_process_env(vm, args[2], allocator) if arity >= 3 else nil
		stdin_bytes: []u8 = nil
		if arity >= 4 {
			if args[3].kind == types.ref {
				if bobj, is_b := heap_at(vm, i64(args[3].value.(types.ref))).(^heap.Bytes); is_b {
					stdin_bytes = bobj[:]
				}
			} else {
				s_in := utils.to_string(args[3].value)
				stdin_bytes = transmute([]u8)s_in
			}
		}

		desc := os.Process_Desc{
			working_dir = cwd,
			command     = cmd_strs,
			env         = env_slice,
		}
		st, out_b, err_b, perr := exec_process_with_stdin(desc, stdin_bytes, allocator)
		if perr != nil {
			push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, perr, cmd_strs[0], allocator)))
			return false
		}
		push(vm, alloc_ok_variant(vm, alloc_process_result_struct(vm, st.exit_code, out_b, err_b, allocator)))
		return false
	}

	if method_name == "spawn" && arity >= 1 && arity <= 3 {
		seq := extract_seq_slice(vm, args[0], allocator)
		if len(seq) == 0 {
			push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", "Process.spawn requires a non-empty command list", allocator)))
			return false
		}
		cmd_strs := make([]string, len(seq), allocator)
		for el, idx in seq {
			cmd_strs[idx] = format_data(vm, el, allocator)
		}
		cwd := extract_optional_cwd(vm, args[1]) if arity >= 2 else ""
		env_slice := build_merged_process_env(vm, args[2], allocator) if arity >= 3 else nil

		stdin_r, stdin_w, perr1 := os.pipe()
		if perr1 != nil {
			push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, perr1, "pipe(stdin)", allocator)))
			return false
		}
		stdout_r, stdout_w, perr2 := os.pipe()
		if perr2 != nil {
			_ = os.close(stdin_r)
			_ = os.close(stdin_w)
			push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, perr2, "pipe(stdout)", allocator)))
			return false
		}
		stderr_r, stderr_w, perr3 := os.pipe()
		if perr3 != nil {
			_ = os.close(stdin_r)
			_ = os.close(stdin_w)
			_ = os.close(stdout_r)
			_ = os.close(stdout_w)
			push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, perr3, "pipe(stderr)", allocator)))
			return false
		}

		desc := os.Process_Desc{
			working_dir = cwd,
			command     = cmd_strs,
			env         = env_slice,
			stdin       = stdin_r,
			stdout      = stdout_w,
			stderr      = stderr_w,
		}
		proc_h, serr := os.process_start(desc)
		_ = os.close(stdin_r)
		_ = os.close(stdout_w)
		_ = os.close(stderr_w)

		if serr != nil {
			_ = os.close(stdin_w)
			_ = os.close(stdout_r)
			_ = os.close(stderr_r)
			push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, serr, cmd_strs[0], allocator)))
			return false
		}

		_, in_ref := alloc_file_handle_obj(vm, stdin_w, "<child:stdin>", "w")
		_, out_ref := alloc_file_handle_obj(vm, stdout_r, "<child:stdout>", "r")
		_, err_ref := alloc_file_handle_obj(vm, stderr_r, "<child:stderr>", "r")

		cp := new(heap.ChildProcess)
		cp.proc_handle = proc_h
		cp.pid = proc_h.pid
		cp.stdin_ref = in_ref
		cp.stdout_ref = out_ref
		cp.stderr_ref = err_ref
		cp.exited = false
		cp.exit_code = 0

		id := alloc_heap_obj(vm, cp)
		push(vm, alloc_ok_variant(vm, types.data(types.ref(id), nil)))
		return false
	}

	fmt.eprintfln("Unknown Process method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

eval_child_process_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	cp: ^heap.ChildProcess,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "pid":
		return types.data(i64(cp.pid), nil), true
	case "stdin":
		return cp.stdin_ref, true
	case "stdout":
		return cp.stdout_ref, true
	case "stderr":
		return cp.stderr_ref, true
	case "toString":
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	return types.Data{}, false
}

handle_child_process_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	cp: ^heap.ChildProcess,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}

	args := make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator)

	if arity == 0 {
		if prop, ok_p := eval_child_process_property(vm, receiver, cp, method_name, allocator); ok_p {
			push(vm, prop)
			return false
		}
		switch method_name {
		case "wait":
			if cp.exited {
				push(vm, alloc_ok_variant(vm, types.data(i64(cp.exit_code), nil)))
				return false
			}
			// Close stdin pipe before blocking wait if still open so EOF-reading children don't hang
			if cp.stdin_ref.kind == types.ref {
				if fh, is_fh := heap_at(vm, i64(cp.stdin_ref.value.(types.ref))).(^heap.FileHandle); is_fh && !fh.closed {
					_ = file_handle_close_internal(fh)
				}
			}
			st, werr := os.process_wait(cp.proc_handle)
			if werr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, werr, "ChildProcess.wait", allocator)))
				return false
			}
			cp.exited = true
			cp.exit_code = st.exit_code
			push(vm, alloc_ok_variant(vm, types.data(i64(cp.exit_code), nil)))
			return false
		case "tryWait":
			if cp.exited {
				push(vm, alloc_ok_variant(vm, alloc_some_variant(vm, types.data(i64(cp.exit_code), nil))))
				return false
			}
			st, werr := os.process_wait(cp.proc_handle, 0)
			if werr == .Timeout || (werr == nil && !st.exited) {
				push(vm, alloc_ok_variant(vm, alloc_none_variant(vm)))
				return false
			}
			if werr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, werr, "ChildProcess.tryWait", allocator)))
				return false
			}
			cp.exited = true
			cp.exit_code = st.exit_code
			push(vm, alloc_ok_variant(vm, alloc_some_variant(vm, types.data(i64(cp.exit_code), nil))))
			return false
		case "kill", "terminate":
			if cp.exited {
				push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
				return false
			}
			kerr := os.process_kill(cp.proc_handle) if method_name == "kill" else os.process_terminate(cp.proc_handle)
			if kerr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, kerr, "ChildProcess.kill", allocator)))
				return false
			}
			st, werr := os.process_wait(cp.proc_handle)
			if werr == nil {
				cp.exited = true
				cp.exit_code = st.exit_code
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		}
	}

	fmt.eprintfln("Unknown ChildProcess method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 3. Time#Module & DateTime (`std.time`)
// ============================================================================

floor_div_i64 :: proc(a, b: i64) -> i64 {
	q := a / b
	r := a % b
	if r != 0 && ((r < 0) != (b < 0)) {
		q -= 1
	}
	return q
}

write_digits :: #force_inline proc(buf: []u8, off: int, val: i64, width: int) {
	v := val if val >= 0 else -val
	for i := width - 1; i >= 0; i -= 1 {
		buf[off + i] = u8('0' + (v % 10))
		v /= 10
	}
}

format_iso8601 :: proc(
	year, month, day, hour, minute, second, millis, offset_minutes: i64,
	allocator: mem.Allocator,
) -> string {
	if year >= 0 && year <= 9999 {
		n := 24 if offset_minutes == 0 else 29
		buf := make([]u8, n, allocator)
		write_digits(buf, 0, year, 4)
		buf[4] = '-'
		write_digits(buf, 5, month, 2)
		buf[7] = '-'
		write_digits(buf, 8, day, 2)
		buf[10] = 'T'
		write_digits(buf, 11, hour, 2)
		buf[13] = ':'
		write_digits(buf, 14, minute, 2)
		buf[16] = ':'
		write_digits(buf, 17, second, 2)
		buf[19] = '.'
		write_digits(buf, 20, millis, 3)
		if offset_minutes == 0 {
			buf[23] = 'Z'
		} else {
			buf[23] = '+' if offset_minutes >= 0 else '-'
			abs_off := offset_minutes if offset_minutes >= 0 else -offset_minutes
			write_digits(buf, 24, abs_off / 60, 2)
			buf[26] = ':'
			write_digits(buf, 27, abs_off % 60, 2)
		}
		return string(buf)
	}
	if offset_minutes == 0 {
		return fmt.aprintf(
			"%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
			year, month, day, hour, minute, second, millis,
			allocator = allocator,
		)
	}
	sign := '+' if offset_minutes >= 0 else '-'
	abs_off := offset_minutes if offset_minutes >= 0 else -offset_minutes
	off_h := abs_off / 60
	off_m := abs_off % 60
	return fmt.aprintf(
		"%04d-%02d-%02dT%02d:%02d:%02d.%03d%c%02d:%02d",
		year, month, day, hour, minute, second, millis, sign, off_h, off_m,
		allocator = allocator,
	)
}

alloc_datetime_struct :: proc(
	vm: ^VM,
	year, month, day, hour, minute, second, millis, offset_minutes: i64,
	unix_ms: i64,
	allocator: mem.Allocator,
) -> types.Data {
	s := alloc_struct_raw(vm, "DateTime")
	iso_str := format_iso8601(year, month, day, hour, minute, second, millis, offset_minutes, allocator)
	utc_sec := floor_div_i64(unix_ms, 1000)
	utc_days := floor_div_i64(utc_sec, 86400)
	wday := ((utc_days + 4) % 7 + 7) % 7

	s.inline[0] = {"$fields", types.Data{kind = string, value = "year,month,day,hour,minute,second,millis,offsetMinutes"}}
	s.inline[1] = {"year", types.data(year, nil)}
	s.inline[2] = {"month", types.data(month, nil)}
	s.inline[3] = {"day", types.data(day, nil)}
	s.inline[4] = {"hour", types.data(hour, nil)}
	s.inline[5] = {"minute", types.data(minute, nil)}
	s.inline[6] = {"second", types.data(second, nil)}
	s.inline[7] = {"millis", types.data(millis, nil)}
	s.inline[8] = {"offsetMinutes", types.data(offset_minutes, nil)}
	s.inline[9] = {"unixMillis", types.data(unix_ms, nil)}
	s.inline[10] = {"unixSeconds", types.data(utc_sec, nil)}
	s.inline[11] = {"weekday", types.data(wday, nil)}
	s.inline[12] = {"toIso8601", types.Data{kind = string, value = iso_str}}
	s.count = 13

	id := alloc_heap_obj(vm, s)
	return types.data(types.ref(id), nil)
}

datetime_from_unix_ms_utc :: proc(vm: ^VM, unix_ms: i64, offset_minutes: i64, allocator: mem.Allocator) -> types.Data {
	shifted_ms := unix_ms + offset_minutes * 60_000
	sec := floor_div_i64(shifted_ms, 1000)
	millis := shifted_ms - sec * 1000
	t := time.unix(sec, 0)
	yr, mo, dy := time.date(t)
	hr, mn, sc := time.clock_from_time(t)
	return alloc_datetime_struct(
		vm,
		i64(yr), i64(int(mo)), i64(dy),
		i64(hr), i64(mn), i64(sc), millis,
		offset_minutes,
		unix_ms,
		allocator,
	)
}

datetime_from_unix_ms_local :: proc(vm: ^VM, unix_ms: i64, allocator: mem.Allocator) -> types.Data {
	sec := floor_div_i64(unix_ms, 1000)
	millis := unix_ms - sec * 1000
	tt := libc.time_t(sec)
	ltm := libc.localtime(&tt)
	if ltm == nil {
		return datetime_from_unix_ms_utc(vm, unix_ms, 0, allocator)
	}
	yr := i64(ltm.tm_year) + 1900
	mo := i64(ltm.tm_mon) + 1
	dy := i64(ltm.tm_mday)
	hr := i64(ltm.tm_hour)
	mn := i64(ltm.tm_min)
	sc := i64(ltm.tm_sec)

	off_min: i64 = 0
	if local_t, ok_t := time.components_to_time(yr, mo, dy, hr, mn, sc, 0); ok_t {
		local_as_utc_sec := time.to_unix_seconds(local_t)
		off_min = (local_as_utc_sec - sec) / 60
	}
	return alloc_datetime_struct(vm, yr, mo, dy, hr, mn, sc, millis, off_min, unix_ms, allocator)
}

// Pure-arithmetic Gregorian calendar check + Unix epoch millisecond conversion
// for years in 1678..2261, matching `core:time/datetime` + `core:time`.
fast_civil_to_unix_ms :: #force_inline proc(yr, mo, dy, hr, mn, sc, ms, off_min: i64) -> (utc_ms: i64, ok: bool, handled: bool) {
	if yr < 1679 || yr > 2260 {
		return 0, false, false
	}
	if mo < 1 || mo > 12 || hr < 0 || hr > 23 || mn < 0 || mn > 59 || sc < 0 || sc > 59 || ms < 0 || ms > 999 {
		return 0, false, true
	}
	is_leap := (yr % 4 == 0 && yr % 100 != 0) || (yr % 400 == 0)
	max_d: i64 = 31
	switch mo {
	case 2:
		max_d = 29 if is_leap else 28
	case 4, 6, 9, 11:
		max_d = 30
	}
	if dy < 1 || dy > max_d {
		return 0, false, true
	}
	y_adj := yr - (1 if mo <= 2 else 0)
	era := y_adj / 400
	yoe := y_adj - era * 400
	mp := mo - 3 if mo > 2 else mo + 9
	doy := (153 * mp + 2) / 5 + dy - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	days := era * 146097 + doe - 719468
	utc_sec := days * 86400 + hr * 3600 + mn * 60 + sc
	return utc_sec * 1000 + ms - off_min * 60_000, true, true
}

parse_fixed_digits :: #force_inline proc(s: string, count: int) -> (i64, bool) {
	if len(s) != count do return 0, false
	acc: i64 = 0
	for i in 0 ..< count {
		c := s[i]
		if c < '0' || c > '9' do return 0, false
		acc = acc * 10 + i64(c - '0')
	}
	return acc, true
}

parse_iso8601_datetime :: proc(vm: ^VM, raw: string, allocator: mem.Allocator) -> (types.Data, string, bool) {
	s := strings.trim_space(raw)
	// Minimum "YYYY-MM-DD" (10 chars) or full "YYYY-MM-DDTHH:MM:SS..."
	if len(s) < 10 || s[4] != '-' || s[7] != '-' {
		return types.Data{}, "Expected ISO-8601 date prefix YYYY-MM-DD", false
	}
	yr, ok_y := parse_fixed_digits(s[0:4], 4)
	mo, ok_m := parse_fixed_digits(s[5:7], 2)
	dy, ok_d := parse_fixed_digits(s[8:10], 2)
	if !ok_y || !ok_m || !ok_d {
		return types.Data{}, "Invalid numeric date in ISO-8601 string", false
	}

	hr: i64 = 0
	mn: i64 = 0
	sc: i64 = 0
	ms: i64 = 0
	off_min: i64 = 0

	if len(s) > 10 {
		sep := s[10]
		if sep != 'T' && sep != 't' && sep != ' ' {
			return types.Data{}, "Expected 'T' or space between date and time", false
		}
		rest := s[11:]
		if len(rest) < 5 || rest[2] != ':' {
			return types.Data{}, "Expected HH:MM[:SS] time component", false
		}
		ok_h, ok_mi: bool
		hr, ok_h = parse_fixed_digits(rest[0:2], 2)
		mn, ok_mi = parse_fixed_digits(rest[3:5], 2)
		if !ok_h || !ok_mi {
			return types.Data{}, "Invalid hour or minute in ISO-8601 string", false
		}
		pos := 5
		if pos < len(rest) && rest[pos] == ':' {
			if pos + 3 > len(rest) {
				return types.Data{}, "Invalid seconds in ISO-8601 string", false
			}
			ok_s: bool
			sc, ok_s = parse_fixed_digits(rest[pos + 1 : pos + 3], 2)
			if !ok_s {
				return types.Data{}, "Invalid seconds in ISO-8601 string", false
			}
			pos += 3
		}
		if pos < len(rest) && rest[pos] == '.' {
			pos += 1
			frac_start := pos
			for pos < len(rest) && rest[pos] >= '0' && rest[pos] <= '9' {
				pos += 1
			}
			frac := rest[frac_start:pos]
			if len(frac) == 0 {
				return types.Data{}, "Expected digits after decimal point in ISO-8601 string", false
			}
			// Take up to 3 digits for millisecond precision
			d0 := i64(frac[0] - '0')
			d1 := i64(frac[1] - '0') if len(frac) >= 2 else 0
			d2 := i64(frac[2] - '0') if len(frac) >= 3 else 0
			ms = d0 * 100 + d1 * 10 + d2
		}
		if pos < len(rest) {
			tz := rest[pos:]
			if tz == "Z" || tz == "z" {
				off_min = 0
			} else if tz[0] == '+' || tz[0] == '-' {
				sign: i64 = 1 if tz[0] == '+' else -1
				tz_body := tz[1:]
				tz_h, tz_m: i64
				ok_th, ok_tm: bool
				if len(tz_body) == 5 && tz_body[2] == ':' {
					tz_h, ok_th = parse_fixed_digits(tz_body[0:2], 2)
					tz_m, ok_tm = parse_fixed_digits(tz_body[3:5], 2)
				} else if len(tz_body) == 4 {
					tz_h, ok_th = parse_fixed_digits(tz_body[0:2], 2)
					tz_m, ok_tm = parse_fixed_digits(tz_body[2:4], 2)
				} else if len(tz_body) == 2 {
					tz_h, ok_th = parse_fixed_digits(tz_body[0:2], 2)
					tz_m, ok_tm = 0, true
				}
				if !ok_th || !ok_tm || tz_h > 23 || tz_m > 59 {
					return types.Data{}, "Invalid timezone offset in ISO-8601 string", false
				}
				off_min = sign * (tz_h * 60 + tz_m)
			} else {
				return types.Data{}, "Unexpected trailing characters in ISO-8601 string", false
			}
		}
	}

	if fast_ms, fast_ok, handled := fast_civil_to_unix_ms(yr, mo, dy, hr, mn, sc, ms, off_min); handled {
		if !fast_ok {
			return types.Data{}, "Out-of-range calendar component in ISO-8601 string", false
		}
		return alloc_datetime_struct(vm, yr, mo, dy, hr, mn, sc, ms, off_min, fast_ms, allocator), "", true
	}
	if _, dt_err := dt.components_to_datetime(yr, mo, dy, hr, mn, sc, ms * 1_000_000); dt_err != .None {
		return types.Data{}, "Out-of-range calendar component in ISO-8601 string", false
	}
	t_comp, ok_tc := time.components_to_time(yr, mo, dy, hr, mn, sc, 0)
	if !ok_tc {
		return types.Data{}, "Timestamp outside representable DateTime range", false
	}
	utc_ms := time.to_unix_seconds(t_comp) * 1000 + ms - off_min * 60_000
	return alloc_datetime_struct(vm, yr, mo, dy, hr, mn, sc, ms, off_min, utc_ms, allocator), "", true
}

handle_time_or_datetime_get_member :: proc(vm: ^VM, tag: string, member: string, allocator: mem.Allocator) -> bool {
	if member == "toString" {
		name := tag[:strings.index_byte(tag, '#')]
		push(vm, types.Data{kind = string, value = name})
		return false
	}
	if tag == "Time#Module" {
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return false
		}
		switch member {
		case "monoNanos":
			ns := time.duration_nanoseconds(time.tick_since(process_mono_origin))
			push(vm, types.data(ns, nil))
			return false
		case "monoMillis":
			ms := time.duration_milliseconds(time.tick_since(process_mono_origin))
			push(vm, types.data(ms, nil))
			return false
		case "unixSeconds":
			push(vm, types.data(time.to_unix_seconds(time.now()), nil))
			return false
		case "unixMillis":
			push(vm, types.data(time.to_unix_nanoseconds(time.now()) / 1_000_000, nil))
			return false
		case "unixNanos":
			push(vm, types.data(time.to_unix_nanoseconds(time.now()), nil))
			return false
		case "nowUtc":
			ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
			push(vm, datetime_from_unix_ms_utc(vm, ms, 0, allocator))
			return false
		case "nowLocal":
			ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
			push(vm, datetime_from_unix_ms_local(vm, ms, allocator))
			return false
		}
	}
	fmt.eprintfln("Unknown %s member '%s'", tag, member)
	vm_fatal_exit(vm)
}

handle_time_or_datetime_invoke :: proc(
	vm: ^VM,
	tag: string,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args := make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator)

	if arity == 0 && method_name == "toString" {
		name := tag[:strings.index_byte(tag, '#')]
		push(vm, types.Data{kind = string, value = name})
		return false
	}

	// Pure DateTime constructors & ISO-8601 parsing (safe in comptime too!)
	if (method_name == "fromUnixMillis" || method_name == "fromUnixSeconds") && (arity == 1 || arity == 2) {
		raw_t := utils.to_int(args[0].value)
		unix_ms := raw_t * 1000 if method_name == "fromUnixSeconds" else raw_t
		off_min := utils.to_int(args[1].value) if arity == 2 else 0
		push(vm, datetime_from_unix_ms_utc(vm, unix_ms, off_min, allocator))
		return false
	}
	if method_name == "parseIso8601" && arity == 1 {
		dt_val, err_msg, ok := parse_iso8601_datetime(vm, utils.to_string(args[0].value), allocator)
		if !ok {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
		} else {
			push(vm, alloc_ok_variant(vm, dt_val))
		}
		return false
	}
	if tag == "DateTime#Module" && (method_name == "of" || method_name == "apply") && arity >= 3 && arity <= 8 {
		yr := utils.to_int(args[0].value)
		mo := utils.to_int(args[1].value)
		dy := utils.to_int(args[2].value)
		hr := utils.to_int(args[3].value) if arity >= 4 else 0
		mn := utils.to_int(args[4].value) if arity >= 5 else 0
		sc := utils.to_int(args[5].value) if arity >= 6 else 0
		ms := utils.to_int(args[6].value) if arity >= 7 else 0
		off_min := utils.to_int(args[7].value) if arity >= 8 else 0

		if _, dt_err := dt.components_to_datetime(yr, mo, dy, hr, mn, sc, ms * 1_000_000); dt_err != .None {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = "Invalid calendar DateTime components"}))
			return false
		}
		t_comp, ok_tc := time.components_to_time(yr, mo, dy, hr, mn, sc, 0)
		if !ok_tc {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = "Timestamp outside representable DateTime range"}))
			return false
		}
		utc_ms := time.to_unix_seconds(t_comp) * 1000 + ms - off_min * 60_000
		push(vm, alloc_ok_variant(vm, alloc_datetime_struct(vm, yr, mo, dy, hr, mn, sc, ms, off_min, utc_ms, allocator)))
		return false
	}

	if tag == "Time#Module" {
		if arity == 0 {
			return handle_time_or_datetime_get_member(vm, tag, method_name, allocator)
		}
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return false
		}
		if arity == 1 {
			switch method_name {
			case "sleepMs", "sleep":
				ms := max(0, utils.to_int(args[0].value))
				time.sleep(time.Duration(ms) * time.Millisecond)
				push(vm, types.data(nil, nil))
				return false
			case "sleepNanos":
				ns := max(0, utils.to_int(args[0].value))
				time.sleep(time.Duration(ns))
				push(vm, types.data(nil, nil))
				return false
			case "measure":
				t0 := time.tick_now()
				empty_args: [0]types.Data
				res, ok_c := eval_callable_sync(vm, args[0], empty_args[:], allocator)
				if !ok_c do return false
				elapsed_ms := time.duration_milliseconds(time.tick_since(t0))
				push(vm, alloc_tuple2(vm, res, types.data(elapsed_ms, nil)))
				return false
			}
		}
	}

	fmt.eprintfln("Unknown %s method: %s/%d", tag, method_name, arity)
	vm_fatal_exit(vm)
}
