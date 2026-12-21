package vm

import "core:c/libc"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import dt "core:time/datetime"

import "../heap"
import "../ops"
import "../types"
import "../utils"

// Monotonic origin captured at process startup for `Time.monoNanos` / `Time.monoMillis`
process_mono_origin := time.tick_now()

is_sys_process_time_module_tag :: proc(tag: string) -> bool {
	return tag == "Sys#Module" ||
	       tag == "Process#Module" ||
	       tag == "Time#Module" ||
	       tag == "DateTime#Module" ||
	       tag == "Duration#Module"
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
	case "isInterrupted":
		if sval, ok_s := try_handle_sys_signal_invoke(vm, "isInterrupted", nil, allocator); ok_s {
			return sval, true
		}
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

	if sig_res, ok_sig := try_handle_sys_signal_invoke(vm, method_name, args, allocator); ok_sig {
		push(vm, sig_res)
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
	s.inline[7] = {"ok", types.data(exit_code == 0, nil)}
	s.count = 8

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

@(private = "file")
is_safe_unquoted_shell_byte :: #force_inline proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
	       c == '_' || c == '-' || c == '.' || c == '/' || c == ':' || c == '@' ||
	       c == '%' || c == '+' || c == '=' || c == ','
}

shell_quote_arg :: proc(arg: string, allocator: mem.Allocator) -> string {
	if len(arg) == 0 {
		return "''"
	}
	all_safe := true
	for i in 0 ..< len(arg) {
		if !is_safe_unquoted_shell_byte(arg[i]) {
			all_safe = false
			break
		}
	}
	if all_safe {
		return strings.clone(arg, allocator)
	}
	b := strings.builder_make(allocator)
	strings.write_byte(&b, '\'')
	for i in 0 ..< len(arg) {
		if arg[i] == '\'' {
			strings.write_string(&b, "'\\''")
		} else {
			strings.write_byte(&b, arg[i])
		}
	}
	strings.write_byte(&b, '\'')
	return strings.to_string(b)
}

shell_split_command :: proc(cmd: string, allocator: mem.Allocator) -> ([]types.Data, string, bool) {
	tokens := make([dynamic]types.Data, 0, 8, allocator)
	cur := strings.builder_make(allocator)
	has_tok := false
	in_single := false
	in_double := false

	i := 0
	for i < len(cmd) {
		ch := cmd[i]
		if in_single {
			if ch == '\'' {
				in_single = false
			} else {
				strings.write_byte(&cur, ch)
			}
			i += 1
			continue
		}
		if in_double {
			if ch == '"' {
				in_double = false
				i += 1
				continue
			}
			if ch == '\\' {
				if i + 1 >= len(cmd) {
					return nil, "Trailing backslash escape inside double-quoted command string", false
				}
				nxt := cmd[i + 1]
				if nxt == '\n' {
					i += 2
					continue
				}
				if nxt == '"' || nxt == '\\' || nxt == '$' || nxt == '`' {
					strings.write_byte(&cur, nxt)
					i += 2
					continue
				}
				strings.write_byte(&cur, '\\')
				strings.write_byte(&cur, nxt)
				i += 2
				continue
			}
			strings.write_byte(&cur, ch)
			i += 1
			continue
		}

		// Outside quotes
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
			if has_tok {
				append(&tokens, types.Data{kind = string, value = strings.clone(strings.to_string(cur), allocator)})
				strings.builder_reset(&cur)
				has_tok = false
			}
			i += 1
			continue
		}
		if ch == '#' && !has_tok {
			for i < len(cmd) && cmd[i] != '\n' {
				i += 1
			}
			continue
		}
		if ch == '\'' {
			in_single = true
			has_tok = true
			i += 1
			continue
		}
		if ch == '"' {
			in_double = true
			has_tok = true
			i += 1
			continue
		}
		if ch == '\\' {
			if i + 1 >= len(cmd) {
				return nil, "Trailing backslash escape in command string", false
			}
			nxt := cmd[i + 1]
			if nxt == '\n' {
				i += 2
				continue
			}
			has_tok = true
			strings.write_byte(&cur, nxt)
			i += 2
			continue
		}
		has_tok = true
		strings.write_byte(&cur, ch)
		i += 1
	}

	if in_single {
		return nil, "Unterminated single quote in command string", false
	}
	if in_double {
		return nil, "Unterminated double quote in command string", false
	}
	if has_tok {
		append(&tokens, types.Data{kind = string, value = strings.clone(strings.to_string(cur), allocator)})
	}
	return tokens[:], "", true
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

	// Pure comptime-safe shell escaping & splitting helpers
	if arity == 1 && (method_name == "quote" || method_name == "quoteArgs" || method_name == "splitCmd") {
		arg0 := pop(vm, allocator)
		_ = pop(vm, allocator)
		switch method_name {
		case "quote":
			push(vm, types.Data{kind = string, value = shell_quote_arg(utils.to_string(arg0.value), allocator)})
			return false
		case "quoteArgs":
			seq := extract_seq_slice(vm, arg0, allocator)
			b := strings.builder_make(allocator)
			for el, idx in seq {
				if idx > 0 do strings.write_byte(&b, ' ')
				strings.write_string(&b, shell_quote_arg(format_data(vm, el, allocator), allocator))
			}
			push(vm, types.Data{kind = string, value = strings.to_string(b)})
			return false
		case "splitCmd":
			parts, serr, ok_s := shell_split_command(utils.to_string(arg0.value), allocator)
			if !ok_s {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = serr}))
			} else {
				push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, parts)))
			}
			return false
		}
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
	case "hasExited":
		if !cp.exited {
			if st, werr := os.process_wait(cp.proc_handle, 0); werr == nil && st.exited {
				cp.exited = true
				cp.exit_code = st.exit_code
			}
		}
		return types.data(cp.exited, nil), true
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

	if (method_name == "sendSignal" || method_name == "signal") && arity == 1 {
		if cp.exited {
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		}
		push(vm, signal_send_to_pid(vm, cp.pid, args[0], allocator))
		return false
	}

	if method_name == "poll" && (arity == 0 || arity == 1) {
		timeout_ms := int(utils.to_int(args[0].value)) if arity == 1 else 0
		out_fh: ^heap.FileHandle
		err_fh: ^heap.FileHandle
		if cp.stdout_ref.kind == types.ref {
			out_fh, _ = heap_at(vm, i64(cp.stdout_ref.value.(types.ref))).(^heap.FileHandle)
		}
		if cp.stderr_ref.kind == types.ref {
			err_fh, _ = heap_at(vm, i64(cp.stderr_ref.value.(types.ref))).(^heap.FileHandle)
		}
		ready := make([dynamic]types.Data, 0, 2, allocator)
		out_buf_ready := out_fh != nil && !out_fh.closed && out_fh.chunk_pos < len(out_fh.chunk)
		err_buf_ready := err_fh != nil && !err_fh.closed && err_fh.chunk_pos < len(err_fh.chunk)
		eff_timeout := 0 if (out_buf_ready || err_buf_ready) else timeout_ms

		entries := [2]OsPollEntry{
			{
				is_socket  = false,
				is_closed  = out_fh == nil || out_fh.closed || out_fh.file == nil,
				file       = out_fh.file if out_fh != nil else nil,
				want_write = false,
			},
			{
				is_socket  = false,
				is_closed  = err_fh == nil || err_fh.closed || err_fh.file == nil,
				file       = err_fh.file if err_fh != nil else nil,
				want_write = false,
			},
		}
		_, _, _, _ = os_poll_entries(entries[:], eff_timeout)
		if out_buf_ready || entries[0].rev_ready || entries[0].rev_hup {
			append(&ready, types.Data{kind = string, value = "stdout"})
		}
		if err_buf_ready || entries[1].rev_ready || entries[1].rev_hup {
			append(&ready, types.Data{kind = string, value = "stderr"})
		}
		push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, ready[:])))
		return false
	}

	if method_name == "communicate" && arity >= 0 && arity <= 2 {
		stdin_bytes: []u8 = nil
		if arity >= 1 && args[0].kind != nil {
			if args[0].kind == types.ref {
				if bobj, is_b := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Bytes); is_b {
					stdin_bytes = bobj[:]
				} else if is_opt, is_some, payload := inspect_option_data(vm, args[0]); is_opt {
					if is_some {
						s_in := format_data(vm, payload, allocator)
						stdin_bytes = transmute([]u8)s_in
					}
				}
			} else {
				s_in := utils.to_string(args[0].value)
				stdin_bytes = transmute([]u8)s_in
			}
		}
		timeout_ms := int(utils.to_int(args[1].value)) if arity == 2 else -1

		in_fh: ^heap.FileHandle
		out_fh: ^heap.FileHandle
		err_fh: ^heap.FileHandle
		if cp.stdin_ref.kind == types.ref {
			in_fh, _ = heap_at(vm, i64(cp.stdin_ref.value.(types.ref))).(^heap.FileHandle)
		}
		if cp.stdout_ref.kind == types.ref {
			out_fh, _ = heap_at(vm, i64(cp.stdout_ref.value.(types.ref))).(^heap.FileHandle)
		}
		if cp.stderr_ref.kind == types.ref {
			err_fh, _ = heap_at(vm, i64(cp.stderr_ref.value.(types.ref))).(^heap.FileHandle)
		}

		stdout_b := make([dynamic]u8, 0, 256, allocator)
		stderr_b := make([dynamic]u8, 0, 256, allocator)
		if out_fh != nil && out_fh.chunk_pos < len(out_fh.chunk) {
			append(&stdout_b, ..out_fh.chunk[out_fh.chunk_pos:])
			out_fh.chunk = nil
			out_fh.chunk_pos = 0
		}
		if err_fh != nil && err_fh.chunk_pos < len(err_fh.chunk) {
			append(&stderr_b, ..err_fh.chunk[err_fh.chunk_pos:])
			err_fh.chunk = nil
			err_fh.chunk_pos = 0
		}

		in_off := 0
		stdin_closed := in_fh == nil || in_fh.closed || in_fh.file == nil
		if !stdin_closed && len(stdin_bytes) == 0 {
			_ = file_handle_close_internal(in_fh)
			stdin_closed = true
		}
		stdout_done := out_fh == nil || out_fh.closed || out_fh.file == nil
		stderr_done := err_fh == nil || err_fh.closed || err_fh.file == nil

		start_tick := time.tick_now()
		limit_ns := i64(timeout_ms) * 1_000_000
		buf: [8192]u8
		io_err: os.Error = nil

		for !stdin_closed || !stdout_done || !stderr_done {
			if timeout_ms >= 0 && i64(time.duration_nanoseconds(time.tick_since(start_tick))) >= limit_ns {
				push(vm, alloc_err_variant(vm, io_custom_error(vm, "TimedOut", "ChildProcess.communicate timed out", allocator)))
				return false
			}
			did_io := false

			for !stdout_done {
				hd, hhup, perr := file_poll_readiness(out_fh, 0)
				if perr != nil {
					stdout_done = true
					break
				}
				if hd || hhup {
					n, rerr := os.read(out_fh.file, buf[:])
					if n > 0 {
						append(&stdout_b, ..buf[:n])
						did_io = true
					}
					if rerr == .EOF || rerr == .Broken_Pipe || (n == 0 && (hhup || rerr == nil)) {
						_ = file_handle_close_internal(out_fh)
						stdout_done = true
						break
					} else if rerr != nil {
						io_err = rerr
						break
					}
					if !hd {
						break
					}
				} else {
					break
				}
			}
			if io_err != nil do break

			for !stderr_done {
				hd, hhup, perr := file_poll_readiness(err_fh, 0)
				if perr != nil {
					stderr_done = true
					break
				}
				if hd || hhup {
					n, rerr := os.read(err_fh.file, buf[:])
					if n > 0 {
						append(&stderr_b, ..buf[:n])
						did_io = true
					}
					if rerr == .EOF || rerr == .Broken_Pipe || (n == 0 && (hhup || rerr == nil)) {
						_ = file_handle_close_internal(err_fh)
						stderr_done = true
						break
					} else if rerr != nil {
						io_err = rerr
						break
					}
					if !hd {
						break
					}
				} else {
					break
				}
			}
			if io_err != nil do break

			if !stdin_closed {
				wr_ready, wr_hup, _, _ := os_poll_single_file(in_fh.file, true, 0)
				if wr_ready || wr_hup {
					chunk_end := min(len(stdin_bytes), in_off + 4096)
					if in_off < chunk_end {
						nw, werr := os.write(in_fh.file, stdin_bytes[in_off:chunk_end])
						if nw > 0 {
							in_off += nw
							did_io = true
						}
						if werr != nil || in_off >= len(stdin_bytes) {
							_ = file_handle_close_internal(in_fh)
							stdin_closed = true
						}
					} else {
						_ = file_handle_close_internal(in_fh)
						stdin_closed = true
					}
				}
			}

			if !did_io && (!stdin_closed || !stdout_done || !stderr_done) {
				wait_ms := 2
				if timeout_ms >= 0 {
					rem_ms := max(0, timeout_ms - int(time.duration_milliseconds(time.tick_since(start_tick))))
					wait_ms = min(2, rem_ms)
				}
				entries := [3]OsPollEntry{
					{
						is_closed  = stdout_done,
						file       = out_fh.file if (!stdout_done && out_fh != nil) else nil,
						want_write = false,
					},
					{
						is_closed  = stderr_done,
						file       = err_fh.file if (!stderr_done && err_fh != nil) else nil,
						want_write = false,
					},
					{
						is_closed  = stdin_closed,
						file       = in_fh.file if (!stdin_closed && in_fh != nil) else nil,
						want_write = true,
					},
				}
				_, _, _, _ = os_poll_entries(entries[:], wait_ms)
			}
		}

		if !stdin_closed && in_fh != nil {
			_ = file_handle_close_internal(in_fh)
		}
		if io_err != nil {
			push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, io_err, "ChildProcess.communicate", allocator)))
			return false
		}

		if !cp.exited {
			if timeout_ms >= 0 {
				elapsed_ns := i64(time.duration_nanoseconds(time.tick_since(start_tick)))
				rem_ns := max(i64(0), limit_ns - elapsed_ns)
				st, werr := os.process_wait(cp.proc_handle, time.Duration(rem_ns))
				if werr == .Timeout || (werr == nil && !st.exited) {
					push(vm, alloc_err_variant(vm, io_custom_error(vm, "TimedOut", "ChildProcess.communicate timed out waiting for exit", allocator)))
					return false
				}
				if werr != nil {
					push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, werr, "ChildProcess.communicate", allocator)))
					return false
				}
				cp.exited = true
				cp.exit_code = st.exit_code
			} else {
				st, werr := os.process_wait(cp.proc_handle)
				if werr != nil {
					push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, werr, "ChildProcess.communicate", allocator)))
					return false
				}
				cp.exited = true
				cp.exit_code = st.exit_code
			}
		}

		push(vm, alloc_ok_variant(vm, alloc_process_result_struct(vm, cp.exit_code, stdout_b[:], stderr_b[:], allocator)))
		return false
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
	if tag == "Duration#Module" {
		switch member {
		case "zero", "Zero", "ZERO":
			push(vm, alloc_duration_struct(vm, 0))
			return false
		}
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

	if tag == "Duration#Module" {
		return handle_duration_module_invoke_args(vm, method_name, args, allocator)
	}

	// Pure DateTime constructors & ISO-8601 / custom-format parsing (safe in comptime too!)
	if (method_name == "fromUnixMillis" || method_name == "fromUnixSeconds") && (arity == 1 || arity == 2) {
		raw_t := utils.to_int(args[0].value)
		unix_ms := raw_t * 1000 if method_name == "fromUnixSeconds" else raw_t
		off_min := utils.to_int(args[1].value) if arity == 2 else 0
		push(vm, datetime_from_unix_ms_utc(vm, unix_ms, off_min, allocator))
		return false
	}
	if (method_name == "parseIso8601" || method_name == "parse") && arity == 1 {
		dt_val, err_msg, ok := parse_iso8601_datetime(vm, utils.to_string(args[0].value), allocator)
		if !ok {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
		} else {
			push(vm, alloc_ok_variant(vm, dt_val))
		}
		return false
	}
	if tag == "DateTime#Module" && method_name == "parseFormat" && arity == 2 {
		dt_val, err_msg, ok := parse_formatted_datetime(vm, utils.to_string(args[0].value), utils.to_string(args[1].value), allocator)
		if !ok {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
		} else {
			push(vm, alloc_ok_variant(vm, dt_val))
		}
		return false
	}
	if tag == "DateTime#Module" && method_name == "between" && arity == 2 {
		t1, ok1 := extract_datetime_unix_ms(vm, args[0])
		t2, ok2 := extract_datetime_unix_ms(vm, args[1])
		assert_msg(ok1 && ok2, "DateTime.between expects two DateTime arguments", vm, allocator)
		push(vm, alloc_duration_struct(vm, (t2 - t1) * 1_000_000))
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

		dt_res, ok_dt := make_datetime_from_civil(vm, yr, mo, dy, hr, mn, sc, ms, off_min, false, allocator)
		if !ok_dt {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = "Invalid calendar DateTime components"}))
			return false
		}
		push(vm, alloc_ok_variant(vm, dt_res))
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
				if dur_ns, is_dur := extract_duration_nanos(vm, args[0]); is_dur {
					signal_aware_sleep(vm, max(i64(0), dur_ns), allocator)
				} else {
					ms := max(0, utils.to_int(args[0].value))
					signal_aware_sleep(vm, ms * 1_000_000, allocator)
				}
				push(vm, types.data(nil, nil))
				return false
			case "sleepNanos":
				ns := max(0, utils.to_int(args[0].value))
				signal_aware_sleep(vm, ns, allocator)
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
			case "measureDuration":
				t0 := time.tick_now()
				empty_args: [0]types.Data
				res, ok_c := eval_callable_sync(vm, args[0], empty_args[:], allocator)
				if !ok_c do return false
				elapsed_ns := time.duration_nanoseconds(time.tick_since(t0))
				push(vm, alloc_tuple2(vm, res, alloc_duration_struct(vm, elapsed_ns)))
				return false
			}
		}
	}

	fmt.eprintfln("Unknown %s method: %s/%d", tag, method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 4. Duration & DateTime Calendar Arithmetic + Custom Pattern Formatting
// ============================================================================

alloc_duration_struct :: proc(vm: ^VM, nanos: i64) -> types.Data {
	s := alloc_struct_raw(vm, "Duration")
	s.inline[0] = {"$fields", types.Data{kind = string, value = "nanos"}}
	s.inline[1] = {"nanos", types.data(nanos, nil)}
	s.count = 2
	id := alloc_heap_obj(vm, s)
	return types.data(types.ref(id), nil)
}

extract_duration_nanos :: proc(vm: ^VM, d: types.Data) -> (i64, bool) {
	if d.kind != types.ref do return 0, false
	obj, exists := heap_lookup(vm, i64(d.value.(types.ref)))
	if !exists do return 0, false
	st, is_st := obj.(^heap.Struct)
	if !is_st || st.type_name != "Duration" do return 0, false
	nd, ok_n := heap.struct_get(st, "nanos")
	if !ok_n do return 0, false
	return utils.to_int(nd.value), true
}

extract_datetime_unix_ms :: proc(vm: ^VM, d: types.Data) -> (i64, bool) {
	if d.kind != types.ref do return 0, false
	obj, exists := heap_lookup(vm, i64(d.value.(types.ref)))
	if !exists do return 0, false
	st, is_st := obj.(^heap.Struct)
	if !is_st || st.type_name != "DateTime" do return 0, false
	md, ok_m := heap.struct_get(st, "unixMillis")
	if !ok_m do return 0, false
	return utils.to_int(md.value), true
}

format_duration_iso8601 :: proc(nanos: i64, allocator: mem.Allocator) -> string {
	if nanos == 0 {
		return "PT0S"
	}
	b := strings.builder_make(allocator)
	u: u64
	if nanos < 0 {
		strings.write_string(&b, "-PT")
		u = ~transmute(u64)nanos + 1
	} else {
		strings.write_string(&b, "PT")
		u = transmute(u64)nanos
	}
	hours := u / 3_600_000_000_000
	u %= 3_600_000_000_000
	mins := u / 60_000_000_000
	u %= 60_000_000_000
	secs := u / 1_000_000_000
	sub_ns := u % 1_000_000_000

	if hours > 0 do fmt.sbprintf(&b, "%dH", hours)
	if mins > 0 do fmt.sbprintf(&b, "%dM", mins)
	if secs > 0 || sub_ns > 0 || (hours == 0 && mins == 0) {
		if sub_ns == 0 {
			fmt.sbprintf(&b, "%dS", secs)
		} else {
			frac := fmt.aprintf("%09d", sub_ns, allocator = allocator)
			for len(frac) > 0 && frac[len(frac) - 1] == '0' do frac = frac[:len(frac) - 1]
			fmt.sbprintf(&b, "%d.%sS", secs, frac)
		}
	}
	return strings.to_string(b)
}

parse_duration_string :: proc(raw: string) -> (i64, string, bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 {
		return 0, "Empty duration string", false
	}
	sign: i64 = 1
	pos := 0
	if s[pos] == '-' {
		sign = -1
		pos += 1
	} else if s[pos] == '+' {
		pos += 1
	}
	if pos >= len(s) {
		return 0, "Invalid duration string", false
	}

	// 1. ISO-8601 duration: `P[nD][T[nH][nM][n[.f]S]]`
	if s[pos] == 'P' || s[pos] == 'p' {
		pos += 1
		in_time := false
		saw_any := false
		total_ns: i64 = 0
		for pos < len(s) {
			if s[pos] == 'T' || s[pos] == 't' {
				if in_time do return 0, "Duplicate 'T' in ISO-8601 duration", false
				in_time = true
				pos += 1
				if pos >= len(s) do return 0, "Trailing 'T' in ISO-8601 duration", false
				continue
			}
			num_start := pos
			for pos < len(s) && ((s[pos] >= '0' && s[pos] <= '9') || s[pos] == '.') {
				pos += 1
			}
			if pos == num_start || pos >= len(s) {
				return 0, "Invalid component in ISO-8601 duration", false
			}
			num_str := s[num_start:pos]
			unit_ch := s[pos]
			pos += 1
			val, ok_f := strconv.parse_f64(num_str)
			if !ok_f do return 0, "Invalid number in ISO-8601 duration", false
			saw_any = true
			if !in_time {
				switch unit_ch {
				case 'D', 'd': total_ns += i64(math.round_f64(val * 86_400_000_000_000.0))
				case 'W', 'w': total_ns += i64(math.round_f64(val * 7.0 * 86_400_000_000_000.0))
				case:
					return 0, "Unsupported date unit in ISO-8601 duration (use D/W or T...)", false
				}
			} else {
				switch unit_ch {
				case 'H', 'h': total_ns += i64(math.round_f64(val * 3_600_000_000_000.0))
				case 'M', 'm': total_ns += i64(math.round_f64(val * 60_000_000_000.0))
				case 'S', 's': total_ns += i64(math.round_f64(val * 1_000_000_000.0))
				case:
					return 0, "Unsupported time unit in ISO-8601 duration", false
				}
			}
		}
		if !saw_any do return 0, "Empty ISO-8601 duration", false
		return sign * total_ns, "", true
	}

	// 2. Human duration: `2h30m`, `500ms`, `1.5s`, `250us`, `100ns`, `1d12h`, `0`
	if s[pos:] == "0" {
		return 0, "", true
	}
	total_ns: i64 = 0
	saw_seg := false
	for pos < len(s) {
		for pos < len(s) && (s[pos] == ' ' || s[pos] == '_') do pos += 1
		if pos >= len(s) do break
		num_start := pos
		saw_dot := false
		for pos < len(s) && ((s[pos] >= '0' && s[pos] <= '9') || (s[pos] == '.' && !saw_dot)) {
			if s[pos] == '.' do saw_dot = true
			pos += 1
		}
		if pos == num_start do return 0, "Expected numeric value in duration", false
		num_str := s[num_start:pos]
		unit_start := pos
		for pos < len(s) && ((s[pos] >= 'a' && s[pos] <= 'z') || (s[pos] >= 'A' && s[pos] <= 'Z') || s[pos] >= 0x80) {
			pos += 1
		}
		unit_str := s[unit_start:pos]
		if len(unit_str) == 0 do return 0, "Missing unit suffix in duration (expected ns, us, ms, s, m, h, d)", false

		mult: i64 = 0
		switch unit_str {
		case "ns":           mult = 1
		case "us", "µs":     mult = 1_000
		case "ms":           mult = 1_000_000
		case "s", "sec":     mult = 1_000_000_000
		case "m", "min":     mult = 60_000_000_000
		case "h", "hr":      mult = 3_600_000_000_000
		case "d", "day":     mult = 86_400_000_000_000
		case "w", "wk":      mult = 7 * 86_400_000_000_000
		case:
			return 0, "Unknown duration unit", false
		}
		if !saw_dot {
			iv, ok_i := strconv.parse_i64_of_base(num_str, 10)
			if !ok_i do return 0, "Invalid integer in duration", false
			total_ns += iv * mult
		} else {
			fv, ok_f := strconv.parse_f64(num_str)
			if !ok_f do return 0, "Invalid number in duration", false
			total_ns += i64(math.round_f64(fv * f64(mult)))
		}
		saw_seg = true
	}
	if !saw_seg do return 0, "Invalid duration string", false
	return sign * total_ns, "", true
}

scaled_duration_nanos :: proc(arg: types.Data, unit_ns: i64) -> i64 {
	if arg.kind == f64 {
		return i64(math.round_f64(arg.value.(f64) * f64(unit_ns)))
	}
	return utils.to_int(arg.value) * unit_ns
}

handle_duration_module_invoke_args :: proc(
	vm: ^VM,
	method_name: string,
	args: []types.Data,
	allocator: mem.Allocator,
) -> bool {
	arity := len(args)
	if arity == 0 && (method_name == "zero" || method_name == "Zero" || method_name == "ZERO" || method_name == "of" || method_name == "apply") {
		push(vm, alloc_duration_struct(vm, 0))
		return false
	}
	if arity == 1 {
		switch method_name {
		case "ofNanos", "nanos", "of", "apply":
			push(vm, alloc_duration_struct(vm, scaled_duration_nanos(args[0], 1)))
			return false
		case "ofMicros", "micros":
			push(vm, alloc_duration_struct(vm, scaled_duration_nanos(args[0], 1_000)))
			return false
		case "ofMillis", "millis":
			push(vm, alloc_duration_struct(vm, scaled_duration_nanos(args[0], 1_000_000)))
			return false
		case "ofSeconds", "seconds":
			push(vm, alloc_duration_struct(vm, scaled_duration_nanos(args[0], 1_000_000_000)))
			return false
		case "ofMinutes", "minutes":
			push(vm, alloc_duration_struct(vm, scaled_duration_nanos(args[0], 60_000_000_000)))
			return false
		case "ofHours", "hours":
			push(vm, alloc_duration_struct(vm, scaled_duration_nanos(args[0], 3_600_000_000_000)))
			return false
		case "ofDays", "days":
			push(vm, alloc_duration_struct(vm, scaled_duration_nanos(args[0], 86_400_000_000_000)))
			return false
		case "parse":
			ns, err_msg, ok := parse_duration_string(utils.to_string(args[0].value))
			if !ok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
			} else {
				push(vm, alloc_ok_variant(vm, alloc_duration_struct(vm, ns)))
			}
			return false
		}
	}
	if arity == 2 && method_name == "between" {
		t1, ok1 := extract_datetime_unix_ms(vm, args[0])
		t2, ok2 := extract_datetime_unix_ms(vm, args[1])
		assert_msg(ok1 && ok2, "Duration.between expects (start: DateTime, end: DateTime)", vm, allocator)
		push(vm, alloc_duration_struct(vm, (t2 - t1) * 1_000_000))
		return false
	}
	fmt.eprintfln("Unknown Duration method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

eval_duration_property :: proc(
	vm: ^VM,
	st: ^heap.Struct,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	nd, has_n := heap.struct_get(st, "nanos")
	if !has_n do return types.Data{}, false
	ns := utils.to_int(nd.value)
	switch member {
	case "nanos", "toNanos":
		return types.data(ns, nil), true
	case "toMicros":
		return types.data(ns / 1_000, nil), true
	case "toMillis":
		return types.data(ns / 1_000_000, nil), true
	case "toSeconds":
		return types.data(ns / 1_000_000_000, nil), true
	case "toSecondsDouble":
		return types.data(f64(ns) / 1_000_000_000.0, nil), true
	case "toMinutes":
		return types.data(ns / 60_000_000_000, nil), true
	case "toHours":
		return types.data(ns / 3_600_000_000_000, nil), true
	case "toDays":
		return types.data(ns / 86_400_000_000_000, nil), true
	case "isZero":
		return types.data(ns == 0, nil), true
	case "isNegative":
		return types.data(ns < 0, nil), true
	case "isPositive":
		return types.data(ns > 0, nil), true
	case "abs":
		return alloc_duration_struct(vm, -ns if ns < 0 else ns), true
	case "negated":
		return alloc_duration_struct(vm, -ns), true
	case "toIso8601":
		return types.Data{kind = string, value = format_duration_iso8601(ns, allocator)}, true
	case "formatHuman", "toString":
		b := strings.builder_make(allocator)
		format_duration_human_into(&b, ns)
		return types.Data{kind = string, value = strings.to_string(b)}, true
	}
	return types.Data{}, false
}

handle_duration_instance_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	st: ^heap.Struct,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		if prop, ok_p := eval_duration_property(vm, st, method_name, allocator); ok_p {
			push(vm, prop)
			return false
		}
	}
	nd, _ := heap.struct_get(st, "nanos")
	ns := utils.to_int(nd.value)

	if arity == 1 {
		switch method_name {
		case "plus", "+":
			other_ns, ok := extract_duration_nanos(vm, args[0])
			assert_msg(ok, "Duration.plus expects a Duration", vm, allocator)
			push(vm, alloc_duration_struct(vm, ns + other_ns))
			return false
		case "minus", "-":
			other_ns, ok := extract_duration_nanos(vm, args[0])
			assert_msg(ok, "Duration.minus expects a Duration", vm, allocator)
			push(vm, alloc_duration_struct(vm, ns - other_ns))
			return false
		case "plusNanos":
			push(vm, alloc_duration_struct(vm, ns + scaled_duration_nanos(args[0], 1)))
			return false
		case "plusMicros":
			push(vm, alloc_duration_struct(vm, ns + scaled_duration_nanos(args[0], 1_000)))
			return false
		case "plusMillis":
			push(vm, alloc_duration_struct(vm, ns + scaled_duration_nanos(args[0], 1_000_000)))
			return false
		case "plusSeconds":
			push(vm, alloc_duration_struct(vm, ns + scaled_duration_nanos(args[0], 1_000_000_000)))
			return false
		case "plusMinutes":
			push(vm, alloc_duration_struct(vm, ns + scaled_duration_nanos(args[0], 60_000_000_000)))
			return false
		case "plusHours":
			push(vm, alloc_duration_struct(vm, ns + scaled_duration_nanos(args[0], 3_600_000_000_000)))
			return false
		case "plusDays":
			push(vm, alloc_duration_struct(vm, ns + scaled_duration_nanos(args[0], 86_400_000_000_000)))
			return false
		case "minusNanos":
			push(vm, alloc_duration_struct(vm, ns - scaled_duration_nanos(args[0], 1)))
			return false
		case "minusMicros":
			push(vm, alloc_duration_struct(vm, ns - scaled_duration_nanos(args[0], 1_000)))
			return false
		case "minusMillis":
			push(vm, alloc_duration_struct(vm, ns - scaled_duration_nanos(args[0], 1_000_000)))
			return false
		case "minusSeconds":
			push(vm, alloc_duration_struct(vm, ns - scaled_duration_nanos(args[0], 1_000_000_000)))
			return false
		case "minusMinutes":
			push(vm, alloc_duration_struct(vm, ns - scaled_duration_nanos(args[0], 60_000_000_000)))
			return false
		case "minusHours":
			push(vm, alloc_duration_struct(vm, ns - scaled_duration_nanos(args[0], 3_600_000_000_000)))
			return false
		case "minusDays":
			push(vm, alloc_duration_struct(vm, ns - scaled_duration_nanos(args[0], 86_400_000_000_000)))
			return false
		case "multipliedBy", "*":
			if args[0].kind == f64 {
				push(vm, alloc_duration_struct(vm, i64(math.round_f64(f64(ns) * args[0].value.(f64)))))
			} else {
				push(vm, alloc_duration_struct(vm, ns * utils.to_int(args[0].value)))
			}
			return false
		case "dividedBy", "/":
			if other_ns, is_dur := extract_duration_nanos(vm, args[0]); is_dur {
				assert_msg(other_ns != 0, "Duration division by zero", vm, allocator)
				push(vm, types.data(f64(ns) / f64(other_ns), nil))
			} else if args[0].kind == f64 {
				div := args[0].value.(f64)
				assert_msg(div != 0.0, "Duration division by zero", vm, allocator)
				push(vm, alloc_duration_struct(vm, i64(math.round_f64(f64(ns) / div))))
			} else {
				div := utils.to_int(args[0].value)
				assert_msg(div != 0, "Duration division by zero", vm, allocator)
				push(vm, alloc_duration_struct(vm, ns / div))
			}
			return false
		case "compareTo":
			other_ns, ok := extract_duration_nanos(vm, args[0])
			assert_msg(ok, "Duration.compareTo expects a Duration", vm, allocator)
			cmp: i64 = -1 if ns < other_ns else (1 if ns > other_ns else 0)
			push(vm, types.data(cmp, nil))
			return false
		}
	}

	fmt.eprintfln("Unknown Duration method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

is_gregorian_leap_year :: #force_inline proc(yr: i64) -> bool {
	return (yr % 4 == 0 && yr % 100 != 0) || (yr % 400 == 0)
}

days_in_gregorian_month :: proc(yr, mo: i64) -> i64 {
	switch mo {
	case 2:
		return 29 if is_gregorian_leap_year(yr) else 28
	case 4, 6, 9, 11:
		return 30
	case:
		return 31
	}
}

day_of_gregorian_year :: proc(yr, mo, dy: i64) -> i64 {
	cum := [12]i64{0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334}
	if mo < 1 || mo > 12 do return dy
	doy := cum[mo - 1] + dy
	if mo > 2 && is_gregorian_leap_year(yr) {
		doy += 1
	}
	return doy
}

extract_datetime_components :: proc(st: ^heap.Struct) -> (yr, mo, dy, hr, mn, sc, ms, off_min, unix_ms: i64) {
	get_i :: proc(s: ^heap.Struct, k: string) -> i64 {
		if d, ok := heap.struct_get(s, k); ok do return utils.to_int(d.value)
		return 0
	}
	yr = get_i(st, "year")
	mo = get_i(st, "month")
	dy = get_i(st, "day")
	hr = get_i(st, "hour")
	mn = get_i(st, "minute")
	sc = get_i(st, "second")
	ms = get_i(st, "millis")
	off_min = get_i(st, "offsetMinutes")
	unix_ms = get_i(st, "unixMillis")
	return
}

make_datetime_from_civil :: proc(
	vm: ^VM,
	yr, mo, dy_in, hr, mn, sc, ms, off_min: i64,
	clamp_day: bool,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	if mo < 1 || mo > 12 || hr < 0 || hr > 23 || mn < 0 || mn > 59 || sc < 0 || sc > 59 || ms < 0 || ms > 999 {
		return types.Data{}, false
	}
	max_d := days_in_gregorian_month(yr, mo)
	dy := min(max(i64(1), dy_in), max_d) if clamp_day else dy_in
	if dy < 1 || dy > max_d {
		return types.Data{}, false
	}
	if fast_ms, fast_ok, handled := fast_civil_to_unix_ms(yr, mo, dy, hr, mn, sc, ms, off_min); handled {
		if !fast_ok do return types.Data{}, false
		return alloc_datetime_struct(vm, yr, mo, dy, hr, mn, sc, ms, off_min, fast_ms, allocator), true
	}
	if _, dt_err := dt.components_to_datetime(yr, mo, dy, hr, mn, sc, ms * 1_000_000); dt_err != .None {
		return types.Data{}, false
	}
	t_comp, ok_tc := time.components_to_time(yr, mo, dy, hr, mn, sc, 0)
	if !ok_tc do return types.Data{}, false
	utc_ms := time.to_unix_seconds(t_comp) * 1000 + ms - off_min * 60_000
	return alloc_datetime_struct(vm, yr, mo, dy, hr, mn, sc, ms, off_min, utc_ms, allocator), true
}

@(rodata)
MONTH_NAMES_SHORT := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
@(rodata)
MONTH_NAMES_LONG := [12]string{
	"January", "February", "March", "April", "May", "June",
	"July", "August", "September", "October", "November", "December",
}
@(rodata)
WEEKDAY_NAMES_SHORT := [7]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
@(rodata)
WEEKDAY_NAMES_LONG := [7]string{"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"}

local_weekday_0_sun :: proc(yr, mo, dy: i64) -> int {
	// Sakamoto's algorithm for civil date day-of-week (`0=Sun..6=Sat`)
	t := [12]i64{0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4}
	y := yr - (1 if mo < 3 else 0)
	if mo < 1 || mo > 12 do return 0
	w := (y + floor_div_i64(y, 4) - floor_div_i64(y, 100) + floor_div_i64(y, 400) + t[mo - 1] + dy) % 7
	return int((w + 7) % 7)
}

format_datetime_pattern :: proc(st: ^heap.Struct, pattern: string, allocator: mem.Allocator) -> string {
	yr, mo, dy, hr, mn, sc, ms, off_min, _ := extract_datetime_components(st)
	wday := local_weekday_0_sun(yr, mo, dy)
	doy := day_of_gregorian_year(yr, mo, dy)
	b := strings.builder_make(allocator)

	i := 0
	for i < len(pattern) {
		ch := pattern[i]
		// Single-quoted literal `'...'` (with `''` -> `'`)
		if ch == '\'' {
			i += 1
			if i < len(pattern) && pattern[i] == '\'' {
				strings.write_byte(&b, '\'')
				i += 1
				continue
			}
			for i < len(pattern) {
				if pattern[i] == '\'' {
					i += 1
					if i < len(pattern) && pattern[i] == '\'' {
						strings.write_byte(&b, '\'')
						i += 1
						continue
					}
					break
				}
				strings.write_byte(&b, pattern[i])
				i += 1
			}
			continue
		}
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') {
			run_start := i
			for i < len(pattern) && pattern[i] == ch {
				i += 1
			}
			run_len := i - run_start
			switch ch {
			case 'y', 'Y':
				if run_len == 2 {
					fmt.sbprintf(&b, "%02d", ((yr % 100) + 100) % 100)
				} else {
					fmt.sbprintf(&b, "%04d", yr)
				}
			case 'M':
				if run_len >= 4 && mo >= 1 && mo <= 12 {
					strings.write_string(&b, MONTH_NAMES_LONG[mo - 1])
				} else if run_len == 3 && mo >= 1 && mo <= 12 {
					strings.write_string(&b, MONTH_NAMES_SHORT[mo - 1])
				} else if run_len == 2 {
					fmt.sbprintf(&b, "%02d", mo)
				} else {
					fmt.sbprintf(&b, "%d", mo)
				}
			case 'd':
				if run_len >= 2 { fmt.sbprintf(&b, "%02d", dy) } else { fmt.sbprintf(&b, "%d", dy) }
			case 'D':
				if run_len >= 3 { fmt.sbprintf(&b, "%03d", doy) } else { fmt.sbprintf(&b, "%d", doy) }
			case 'E':
				if run_len >= 4 {
					strings.write_string(&b, WEEKDAY_NAMES_LONG[wday])
				} else {
					strings.write_string(&b, WEEKDAY_NAMES_SHORT[wday])
				}
			case 'H':
				if run_len >= 2 { fmt.sbprintf(&b, "%02d", hr) } else { fmt.sbprintf(&b, "%d", hr) }
			case 'h':
				h12 := hr % 12
				if h12 == 0 do h12 = 12
				if run_len >= 2 { fmt.sbprintf(&b, "%02d", h12) } else { fmt.sbprintf(&b, "%d", h12) }
			case 'a':
				strings.write_string(&b, "AM" if hr < 12 else "PM")
			case 'm':
				if run_len >= 2 { fmt.sbprintf(&b, "%02d", mn) } else { fmt.sbprintf(&b, "%d", mn) }
			case 's':
				if run_len >= 2 { fmt.sbprintf(&b, "%02d", sc) } else { fmt.sbprintf(&b, "%d", sc) }
			case 'S':
				if run_len == 1 {
					fmt.sbprintf(&b, "%d", ms / 100)
				} else if run_len == 2 {
					fmt.sbprintf(&b, "%02d", ms / 10)
				} else {
					fmt.sbprintf(&b, "%03d", ms)
				}
			case 'Z':
				sign := '+' if off_min >= 0 else '-'
				ao := off_min if off_min >= 0 else -off_min
				fmt.sbprintf(&b, "%c%02d%02d", sign, ao / 60, ao % 60)
			case 'X':
				if off_min == 0 {
					strings.write_byte(&b, 'Z')
				} else {
					sign := '+' if off_min >= 0 else '-'
					ao := off_min if off_min >= 0 else -off_min
					if run_len >= 3 {
						fmt.sbprintf(&b, "%c%02d:%02d", sign, ao / 60, ao % 60)
					} else if run_len == 2 {
						fmt.sbprintf(&b, "%c%02d%02d", sign, ao / 60, ao % 60)
					} else {
						fmt.sbprintf(&b, "%c%02d", sign, ao / 60)
					}
				}
			case:
				strings.write_string(&b, pattern[run_start:i])
			}
		} else {
			strings.write_byte(&b, ch)
			i += 1
		}
	}
	return strings.to_string(b)
}

parse_formatted_datetime :: proc(
	vm: ^VM,
	input: string,
	pattern: string,
	allocator: mem.Allocator,
) -> (types.Data, string, bool) {
	yr: i64 = 1970
	mo: i64 = 1
	dy: i64 = 1
	hr: i64 = 0
	mn: i64 = 0
	sc: i64 = 0
	ms: i64 = 0
	off_min: i64 = 0
	is_12h := false
	is_pm := false

	pi := 0
	si := 0

	read_var_digits :: proc(src: string, idx: ^int, min_d, max_d: int) -> (i64, bool) {
		start := idx^
		count := 0
		acc: i64 = 0
		for idx^ < len(src) && count < max_d && src[idx^] >= '0' && src[idx^] <= '9' {
			acc = acc * 10 + i64(src[idx^] - '0')
			idx^ += 1
			count += 1
		}
		if count < min_d do return 0, false
		_ = start
		return acc, true
	}

	for pi < len(pattern) {
		ch := pattern[pi]
		if ch == '\'' {
			pi += 1
			if pi < len(pattern) && pattern[pi] == '\'' {
				if si >= len(input) || input[si] != '\'' do return types.Data{}, "Literal ''' mismatch", false
				pi += 1
				si += 1
				continue
			}
			for pi < len(pattern) {
				if pattern[pi] == '\'' {
					pi += 1
					if pi < len(pattern) && pattern[pi] == '\'' {
						if si >= len(input) || input[si] != '\'' do return types.Data{}, "Literal ''' mismatch", false
						pi += 1
						si += 1
						continue
					}
					break
				}
				if si >= len(input) || input[si] != pattern[pi] {
					return types.Data{}, "DateTime format literal mismatch", false
				}
				pi += 1
				si += 1
			}
			continue
		}
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') {
			run_start := pi
			for pi < len(pattern) && pattern[pi] == ch do pi += 1
			run_len := pi - run_start

			switch ch {
			case 'y', 'Y':
				v, ok := read_var_digits(input, &si, 2 if run_len == 2 else 4, 2 if run_len == 2 else 4)
				if !ok do return types.Data{}, "Expected year digits", false
				yr = (2000 + v if v < 70 else 1900 + v) if run_len == 2 else v
			case 'M':
				if run_len >= 3 {
					matched_m := false
					for m_idx in 0 ..< 12 {
						mname := MONTH_NAMES_LONG[m_idx] if run_len >= 4 else MONTH_NAMES_SHORT[m_idx]
						if si + len(mname) <= len(input) && strings.equal_fold(input[si : si + len(mname)], mname) {
							mo = i64(m_idx + 1)
							si += len(mname)
							matched_m = true
							break
						}
					}
					if !matched_m do return types.Data{}, "Expected month name", false
				} else {
					v, ok := read_var_digits(input, &si, run_len, 2)
					if !ok do return types.Data{}, "Expected month digits", false
					mo = v
				}
			case 'd':
				v, ok := read_var_digits(input, &si, run_len if run_len <= 2 else 2, 2)
				if !ok do return types.Data{}, "Expected day digits", false
				dy = v
			case 'E':
				matched_w := false
				for w_idx in 0 ..< 7 {
					wname := WEEKDAY_NAMES_LONG[w_idx] if run_len >= 4 else WEEKDAY_NAMES_SHORT[w_idx]
					if si + len(wname) <= len(input) && strings.equal_fold(input[si : si + len(wname)], wname) {
						si += len(wname)
						matched_w = true
						break
					}
				}
				if !matched_w do return types.Data{}, "Expected weekday name", false
			case 'H':
				v, ok := read_var_digits(input, &si, min(run_len, 2), 2)
				if !ok do return types.Data{}, "Expected hour digits", false
				hr = v
			case 'h':
				v, ok := read_var_digits(input, &si, min(run_len, 2), 2)
				if !ok || v < 1 || v > 12 do return types.Data{}, "Expected 12-hour clock digits (1..12)", false
				hr = v
				is_12h = true
			case 'a':
				if si + 2 > len(input) do return types.Data{}, "Expected AM/PM", false
				tok := input[si : si + 2]
				if strings.equal_fold(tok, "AM") {
					is_pm = false
				} else if strings.equal_fold(tok, "PM") {
					is_pm = true
				} else {
					return types.Data{}, "Expected AM or PM", false
				}
				si += 2
			case 'm':
				v, ok := read_var_digits(input, &si, min(run_len, 2), 2)
				if !ok do return types.Data{}, "Expected minute digits", false
				mn = v
			case 's':
				v, ok := read_var_digits(input, &si, min(run_len, 2), 2)
				if !ok do return types.Data{}, "Expected second digits", false
				sc = v
			case 'S':
				v, ok := read_var_digits(input, &si, 1, 3)
				if !ok do return types.Data{}, "Expected fractional millisecond digits", false
				if run_len == 1 {
					ms = v * 100
				} else if run_len == 2 {
					ms = v * 10
				} else {
					ms = v
				}
			case 'Z', 'X':
				if si < len(input) && (input[si] == 'Z' || input[si] == 'z') {
					off_min = 0
					si += 1
				} else if si < len(input) && (input[si] == '+' || input[si] == '-') {
					sgn: i64 = 1 if input[si] == '+' else -1
					si += 1
					oh, ok_h := read_var_digits(input, &si, 2, 2)
					if !ok_h do return types.Data{}, "Expected timezone offset hours", false
					if si < len(input) && input[si] == ':' do si += 1
					om: i64 = 0
					if si + 2 <= len(input) && input[si] >= '0' && input[si] <= '9' && input[si + 1] >= '0' && input[si + 1] <= '9' {
						om, _ = read_var_digits(input, &si, 2, 2)
					}
					off_min = sgn * (oh * 60 + om)
				} else {
					return types.Data{}, "Expected timezone offset", false
				}
			case:
				lit := pattern[run_start:pi]
				if si + len(lit) > len(input) || input[si : si + len(lit)] != lit {
					return types.Data{}, "Pattern mismatch", false
				}
				si += len(lit)
			}
		} else {
			if si >= len(input) || input[si] != ch {
				return types.Data{}, "Delimiter mismatch in DateTime string", false
			}
			pi += 1
			si += 1
		}
	}
	if si != len(input) {
		return types.Data{}, "Trailing unparsed characters in DateTime string", false
	}
	if is_12h {
		if is_pm {
			if hr < 12 do hr += 12
		} else {
			if hr == 12 do hr = 0
		}
	}
	res, ok_dt := make_datetime_from_civil(vm, yr, mo, dy, hr, mn, sc, ms, off_min, false, allocator)
	if !ok_dt {
		return types.Data{}, "Calendar values out of valid range", false
	}
	return res, "", true
}

eval_datetime_extra_property :: proc(
	vm: ^VM,
	st: ^heap.Struct,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	yr, mo, dy, _, _, _, _, off_min, unix_ms := extract_datetime_components(st)
	switch member {
	case "dayOfWeek", "isoDayOfWeek":
		w0 := local_weekday_0_sun(yr, mo, dy)
		iso_w: i64 = 7 if w0 == 0 else i64(w0)
		return types.data(iso_w, nil), true
	case "dayOfYear":
		return types.data(day_of_gregorian_year(yr, mo, dy), nil), true
	case "isLeapYear":
		return types.data(is_gregorian_leap_year(yr), nil), true
	case "toUtc":
		return datetime_from_unix_ms_utc(vm, unix_ms, 0, allocator), true
	case "toRfc2822":
		return types.Data{kind = string, value = format_datetime_pattern(st, "EEE, dd MMM yyyy HH:mm:ss Z", allocator)}, true
	}
	return types.Data{}, false
}

handle_datetime_instance_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	st: ^heap.Struct,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> (bool, bool) {
	if arity == 0 {
		if method_name == "toUtc" {
			_ = pop(vm, allocator)
			_, _, _, _, _, _, _, _, unix_ms := extract_datetime_components(st)
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms, 0, allocator))
			return false, true
		}
		if prop, ok_p := eval_datetime_extra_property(vm, st, method_name, allocator); ok_p {
			_ = pop(vm, allocator)
			push(vm, prop)
			return false, true
		}
		return false, false
	}

	if arity == 1 {
		arg := pop(vm, allocator)
		_ = pop(vm, allocator)
		yr, mo, dy, hr, mn, sc, ms, off_min, unix_ms := extract_datetime_components(st)

		switch method_name {
		case "plus", "+":
			dur_ns, ok := extract_duration_nanos(vm, arg)
			assert_msg(ok, "DateTime.plus expects a Duration", vm, allocator)
			delta_ms := floor_div_i64(dur_ns, 1_000_000)
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms + delta_ms, off_min, allocator))
			return false, true
		case "minus", "-":
			if dur_ns, is_dur := extract_duration_nanos(vm, arg); is_dur {
				delta_ms := floor_div_i64(dur_ns, 1_000_000)
				push(vm, datetime_from_unix_ms_utc(vm, unix_ms - delta_ms, off_min, allocator))
				return false, true
			}
			other_ms, is_dt := extract_datetime_unix_ms(vm, arg)
			assert_msg(is_dt, "DateTime.minus expects a Duration or DateTime", vm, allocator)
			push(vm, alloc_duration_struct(vm, (unix_ms - other_ms) * 1_000_000))
			return false, true
		case "diff":
			other_ms, is_dt := extract_datetime_unix_ms(vm, arg)
			assert_msg(is_dt, "DateTime.diff expects a DateTime", vm, allocator)
			push(vm, alloc_duration_struct(vm, (unix_ms - other_ms) * 1_000_000))
			return false, true
		case "until":
			other_ms, is_dt := extract_datetime_unix_ms(vm, arg)
			assert_msg(is_dt, "DateTime.until expects a DateTime", vm, allocator)
			push(vm, alloc_duration_struct(vm, (other_ms - unix_ms) * 1_000_000))
			return false, true
		case "plusMillis", "addMillis":
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms + utils.to_int(arg.value), off_min, allocator))
			return false, true
		case "minusMillis":
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms - utils.to_int(arg.value), off_min, allocator))
			return false, true
		case "plusSeconds", "addSeconds":
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms + utils.to_int(arg.value) * 1_000, off_min, allocator))
			return false, true
		case "minusSeconds":
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms - utils.to_int(arg.value) * 1_000, off_min, allocator))
			return false, true
		case "plusMinutes", "addMinutes":
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms + utils.to_int(arg.value) * 60_000, off_min, allocator))
			return false, true
		case "minusMinutes":
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms - utils.to_int(arg.value) * 60_000, off_min, allocator))
			return false, true
		case "plusHours", "addHours":
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms + utils.to_int(arg.value) * 3_600_000, off_min, allocator))
			return false, true
		case "minusHours":
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms - utils.to_int(arg.value) * 3_600_000, off_min, allocator))
			return false, true
		case "plusDays", "addDays":
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms + utils.to_int(arg.value) * 86_400_000, off_min, allocator))
			return false, true
		case "minusDays":
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms - utils.to_int(arg.value) * 86_400_000, off_min, allocator))
			return false, true
		case "plusWeeks", "addWeeks":
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms + utils.to_int(arg.value) * 7 * 86_400_000, off_min, allocator))
			return false, true
		case "minusWeeks":
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms - utils.to_int(arg.value) * 7 * 86_400_000, off_min, allocator))
			return false, true
		case "plusMonths", "addMonths", "minusMonths":
			delta := utils.to_int(arg.value)
			if method_name == "minusMonths" do delta = -delta
			total_m := yr * 12 + (mo - 1) + delta
			ny := floor_div_i64(total_m, 12)
			nm := (total_m - ny * 12) + 1
			res, ok := make_datetime_from_civil(vm, ny, nm, dy, hr, mn, sc, ms, off_min, true, allocator)
			assert_msg(ok, "DateTime month shift overflowed representable range", vm, allocator)
			push(vm, res)
			return false, true
		case "plusYears", "addYears", "minusYears":
			delta := utils.to_int(arg.value)
			if method_name == "minusYears" do delta = -delta
			res, ok := make_datetime_from_civil(vm, yr + delta, mo, dy, hr, mn, sc, ms, off_min, true, allocator)
			assert_msg(ok, "DateTime year shift overflowed representable range", vm, allocator)
			push(vm, res)
			return false, true
		case "withOffsetMinutes":
			push(vm, datetime_from_unix_ms_utc(vm, unix_ms, utils.to_int(arg.value), allocator))
			return false, true
		case "withYear":
			res, ok := make_datetime_from_civil(vm, utils.to_int(arg.value), mo, dy, hr, mn, sc, ms, off_min, true, allocator)
			assert_msg(ok, "Invalid year in DateTime.withYear", vm, allocator)
			push(vm, res)
			return false, true
		case "withMonth":
			res, ok := make_datetime_from_civil(vm, yr, utils.to_int(arg.value), dy, hr, mn, sc, ms, off_min, true, allocator)
			assert_msg(ok, "Invalid month in DateTime.withMonth", vm, allocator)
			push(vm, res)
			return false, true
		case "withDay":
			res, ok := make_datetime_from_civil(vm, yr, mo, utils.to_int(arg.value), hr, mn, sc, ms, off_min, false, allocator)
			assert_msg(ok, "Invalid day in DateTime.withDay", vm, allocator)
			push(vm, res)
			return false, true
		case "withHour":
			res, ok := make_datetime_from_civil(vm, yr, mo, dy, utils.to_int(arg.value), mn, sc, ms, off_min, false, allocator)
			assert_msg(ok, "Invalid hour in DateTime.withHour", vm, allocator)
			push(vm, res)
			return false, true
		case "withMinute":
			res, ok := make_datetime_from_civil(vm, yr, mo, dy, hr, utils.to_int(arg.value), sc, ms, off_min, false, allocator)
			assert_msg(ok, "Invalid minute in DateTime.withMinute", vm, allocator)
			push(vm, res)
			return false, true
		case "withSecond":
			res, ok := make_datetime_from_civil(vm, yr, mo, dy, hr, mn, utils.to_int(arg.value), ms, off_min, false, allocator)
			assert_msg(ok, "Invalid second in DateTime.withSecond", vm, allocator)
			push(vm, res)
			return false, true
		case "withMillis":
			res, ok := make_datetime_from_civil(vm, yr, mo, dy, hr, mn, sc, utils.to_int(arg.value), off_min, false, allocator)
			assert_msg(ok, "Invalid millis in DateTime.withMillis", vm, allocator)
			push(vm, res)
			return false, true
		case "isBefore":
			other_ms, is_dt := extract_datetime_unix_ms(vm, arg)
			assert_msg(is_dt, "DateTime.isBefore expects a DateTime", vm, allocator)
			push(vm, types.data(unix_ms < other_ms, nil))
			return false, true
		case "isAfter":
			other_ms, is_dt := extract_datetime_unix_ms(vm, arg)
			assert_msg(is_dt, "DateTime.isAfter expects a DateTime", vm, allocator)
			push(vm, types.data(unix_ms > other_ms, nil))
			return false, true
		case "compareTo":
			other_ms, is_dt := extract_datetime_unix_ms(vm, arg)
			assert_msg(is_dt, "DateTime.compareTo expects a DateTime", vm, allocator)
			cmp: i64 = -1 if unix_ms < other_ms else (1 if unix_ms > other_ms else 0)
			push(vm, types.data(cmp, nil))
			return false, true
		case "format":
			pat := utils.to_string(arg.value)
			push(vm, types.Data{kind = string, value = format_datetime_pattern(st, pat, allocator)})
			return false, true
		}

		// Not matched — restore stack shouldn't happen since DateTime is a closed builtin struct
		fmt.eprintfln("Unknown DateTime method: %s/1", method_name)
		vm_fatal_exit(vm)
	}

	return false, false
}

try_eval_time_neg_op :: proc(vm: ^VM, val: types.Data) -> (types.Data, bool) {
	if ns, is_dur := extract_duration_nanos(vm, val); is_dur {
		return alloc_duration_struct(vm, -ns), true
	}
	return types.Data{}, false
}

try_eval_time_binary_op :: proc(
	vm: ^VM,
	lhs, rhs: types.Data,
	op: ops.OpCode,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	if ns_a, is_dur_a := extract_duration_nanos(vm, lhs); is_dur_a {
		#partial switch op {
		case .Add:
			if ns_b, is_dur_b := extract_duration_nanos(vm, rhs); is_dur_b {
				return alloc_duration_struct(vm, ns_a + ns_b), true
			}
		case .Sub:
			if ns_b, is_dur_b := extract_duration_nanos(vm, rhs); is_dur_b {
				return alloc_duration_struct(vm, ns_a - ns_b), true
			}
		case .Mult:
			if rhs.kind == i64 {
				return alloc_duration_struct(vm, ns_a * rhs.value.(i64)), true
			}
			if rhs.kind == f64 {
				return alloc_duration_struct(vm, i64(math.round_f64(f64(ns_a) * rhs.value.(f64)))), true
			}
		case .Div:
			if ns_b, is_dur_b := extract_duration_nanos(vm, rhs); is_dur_b {
				assert_msg(ns_b != 0, "Duration division by zero", vm, allocator)
				return types.data(f64(ns_a) / f64(ns_b), nil), true
			}
			if rhs.kind == i64 {
				div := rhs.value.(i64)
				assert_msg(div != 0, "Duration division by zero", vm, allocator)
				return alloc_duration_struct(vm, ns_a / div), true
			}
			if rhs.kind == f64 {
				div := rhs.value.(f64)
				assert_msg(div != 0.0, "Duration division by zero", vm, allocator)
				return alloc_duration_struct(vm, i64(math.round_f64(f64(ns_a) / div))), true
			}
		}
	}
	if op == .Mult && (lhs.kind == i64 || lhs.kind == f64) {
		if ns_b, is_dur_b := extract_duration_nanos(vm, rhs); is_dur_b {
			if lhs.kind == i64 {
				return alloc_duration_struct(vm, lhs.value.(i64) * ns_b), true
			}
			return alloc_duration_struct(vm, i64(math.round_f64(lhs.value.(f64) * f64(ns_b)))), true
		}
	}
	if lhs.kind == types.ref {
		if obj_a, ex_a := heap_lookup(vm, i64(lhs.value.(types.ref))); ex_a {
			if st_a, is_st_a := obj_a.(^heap.Struct); is_st_a && st_a.type_name == "DateTime" {
				_, _, _, _, _, _, _, off_min, unix_ms := extract_datetime_components(st_a)
				#partial switch op {
				case .Add:
					if ns_b, is_dur_b := extract_duration_nanos(vm, rhs); is_dur_b {
						return datetime_from_unix_ms_utc(vm, unix_ms + floor_div_i64(ns_b, 1_000_000), off_min, allocator), true
					}
				case .Sub:
					if ns_b, is_dur_b := extract_duration_nanos(vm, rhs); is_dur_b {
						return datetime_from_unix_ms_utc(vm, unix_ms - floor_div_i64(ns_b, 1_000_000), off_min, allocator), true
					}
					if ms_b, is_dt_b := extract_datetime_unix_ms(vm, rhs); is_dt_b {
						return alloc_duration_struct(vm, (unix_ms - ms_b) * 1_000_000), true
					}
				}
			}
		}
	}
	return types.Data{}, false
}
