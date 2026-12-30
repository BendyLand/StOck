package vm

import "core:c/libc"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../types"
import tok "../tokens"

// ============================================================================
// Call-Depth Limits & Stack Overflow Diagnostics
// ============================================================================

// Default maximum number of live StOck call frames. Frames live on the VM heap
// (not the host stack), so this is a policy limit rather than a hard ceiling.
// Override per process with the `STOCK_MAX_CALL_DEPTH` environment variable.
DEFAULT_MAX_CALL_DEPTH :: 200_000
MIN_MAX_CALL_DEPTH :: 64
MAX_BACKTRACE_ENTRIES :: 12

// Resolves (and caches) the effective call-depth and operand-stack limits.
effective_call_depth_limit :: proc(vm: ^VM) -> int {
	if vm.max_call_depth > 0 {
		return vm.max_call_depth
	}
	limit := DEFAULT_MAX_CALL_DEPTH
	if raw, found := os.lookup_env_alloc("STOCK_MAX_CALL_DEPTH", context.temp_allocator); found {
		if n, ok := strconv.parse_int(strings.trim_space(raw)); ok && n > 0 {
			limit = max(n, MIN_MAX_CALL_DEPTH)
		}
	}
	vm.max_call_depth = limit
	// Every frame may legitimately keep a handful of pending operands
	// (e.g. `1 + f(n - 1)`), so the operand stack scales with call depth.
	vm.max_operand_depth = max(limit * 16, 1 << 16)
	return limit
}

// Called at the top of every `step_vm`. Returns true when execution must halt.
check_stack_limits :: proc(vm: ^VM, allocator: mem.Allocator) -> bool {
	limit := effective_call_depth_limit(vm)
	depth := len(vm.frames) - 1 // exclude the synthetic root frame
	if depth <= limit && vm.sp <= vm.max_operand_depth {
		return false
	}
	kind := "call depth" if depth > limit else "operand stack depth"
	return raise_stack_overflow(vm, kind, limit, allocator)
}

raise_stack_overflow :: proc(vm: ^VM, kind: string, limit: int, allocator: mem.Allocator) -> bool {
	if vm != nil && vm.comptime_mode {
		_ = comptime_abort(vm, "maximum comptime call depth exceeded")
		if vm.comptime_jmp_buf != nil {
			libc.longjmp(vm.comptime_jmp_buf, 1)
		}
		return true
	}
	header: string
	if kind == "call depth" {
		header = fmt.aprintf(
			"StackOverflowError: maximum call depth of %d frames exceeded (set STOCK_MAX_CALL_DEPTH to raise it)",
			limit,
			allocator = allocator,
		)
	} else if kind == "native callback nesting" {
		header = fmt.aprintf(
			"StackOverflowError: too many nested callbacks through native built-ins (e.g. recursion inside List.map / foldLeft / sortWith); %d live frames",
			len(vm.frames) - 1,
			allocator = allocator,
		)
	} else if kind == "value nesting" {
		header = strings.clone(
			"StackOverflowError: value is nested too deeply to format, compare, or hash (consider an iterative toString / equals)",
			allocator,
		)
	} else {
		header = fmt.aprintf(
			"StackOverflowError: operand stack exceeded %d values",
			vm.max_operand_depth,
			allocator = allocator,
		)
	}
	trace := format_stock_backtrace(vm, allocator)
	if vm.test_mode {
		record_user_assertion_failure(vm, fmt.aprintf("%s\n%s", header, trace, allocator = allocator), allocator)
		return true
	}
	flush_all_vm_outputs(vm)
	fmt.eprintln(header)
	fmt.eprint(trace)
	os.exit(1)
}

FuncSpan :: struct {
	pc:   int,
	name: string,
}

// Converts an internal bytecode label into a user-facing function name.
// Returns "" for labels that are jump targets rather than function entries.
pretty_function_label :: proc(lbl: string, allocator: mem.Allocator) -> string {
	if len(lbl) == 0 {
		return ""
	}
	if lbl[0] == 'L' && len(lbl) > 1 {
		all_digits := true
		for c in lbl[1:] {
			if c < '0' || c > '9' {
				all_digits = false
				break
			}
		}
		if all_digits {
			return ""
		}
	}
	if strings.has_prefix(lbl, "test$") {
		return "" // alias label; the real `top$`/method label shares its pc
	}
	switch lbl {
	case "__start_main":
		return "<top-level>"
	case "__entry_main":
		return "<main>"
	case "__comptime_entry":
		return "<comptime>"
	}
	if strings.has_prefix(lbl, "__lambda_") {
		return "<lambda>"
	}
	if strings.has_prefix(lbl, "__init_obj$") {
		return fmt.aprintf("%s.<init>", strip_pkg_prefix(lbl[len("__init_obj$"):], allocator), allocator = allocator)
	}
	if strings.has_prefix(lbl, "object$") {
		return pretty_function_label(lbl[len("object$"):], allocator)
	}
	if strings.has_prefix(lbl, "top$") {
		return strip_pkg_prefix(lbl[4:], allocator)
	}
	if strings.has_prefix(lbl, "ctor$") || strings.has_prefix(lbl, "init$") {
		body := lbl[5:]
		if colon := strings.last_index_byte(body, ':'); colon >= 0 {
			body = body[:colon]
		}
		return fmt.aprintf("%s.<init>", strip_pkg_prefix(body, allocator), allocator = allocator)
	}
	if strings.has_prefix(lbl, "$impl$") {
		return ""
	}
	if strings.contains_rune(lbl, '.') {
		name, _ := strings.replace_all(lbl, ".$get$", ".", allocator)
		return strip_pkg_prefix(name, allocator)
	}
	return ""
}

// `pkg$3$geometry/Vec.len` -> `geometry.Vec.len`
strip_pkg_prefix :: proc(s: string, allocator: mem.Allocator) -> string {
	if !strings.has_prefix(s, "pkg$") {
		return s
	}
	rest := s[4:]
	dollar := strings.index_byte(rest, '$')
	if dollar < 0 {
		return s
	}
	rest = rest[dollar + 1:]
	out, _ := strings.replace_all(rest, "/", ".", allocator)
	return out
}

build_function_index :: proc(vm: ^VM, allocator: mem.Allocator) -> []FuncSpan {
	spans := make([dynamic]FuncSpan, 0, len(vm.methods), allocator)
	for lbl, pc in vm.methods {
		if name := pretty_function_label(lbl, allocator); name != "" {
			append(&spans, FuncSpan{pc = pc, name = name})
		}
	}
	slice.sort_by(spans[:], proc(a, b: FuncSpan) -> bool {
		if a.pc != b.pc do return a.pc < b.pc
		return a.name < b.name
	})
	return spans[:]
}

function_bounds_at_pc :: proc(index: []FuncSpan, pc: int, prog_len: int) -> (name: string, start_pc: int, end_pc: int) {
	lo, hi := 0, len(index) - 1
	best := -1
	for lo <= hi {
		mid := (lo + hi) / 2
		if index[mid].pc <= pc {
			best = mid
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	if best < 0 {
		next_pc := index[0].pc if len(index) > 0 else prog_len
		return "<unknown>", 0, next_pc
	}
	s_pc := index[best].pc
	e_pc := prog_len
	for k := best + 1; k < len(index); k += 1 {
		if index[k].pc > s_pc {
			e_pc = index[k].pc
			break
		}
	}
	return index[best].name, s_pc, e_pc
}

function_name_at_pc :: proc(index: []FuncSpan, pc: int) -> string {
	name, _, _ := function_bounds_at_pc(index, pc, max(int))
	return name
}

pc_source_location :: proc(vm: ^VM, index: []FuncSpan, pc: int) -> (string, int) {
	if vm == nil || vm.program == nil || pc < 0 || pc >= len(vm.program) {
		return "", 0
	}
	prog := vm.program^
	if prog[pc].src_file != "" && prog[pc].src_line > 0 {
		return prog[pc].src_file, prog[pc].src_line
	}
	_, start_pc, end_pc := function_bounds_at_pc(index, pc, len(prog))
	min_p := max(start_pc, pc - 48)
	for p := pc - 1; p >= min_p; p -= 1 {
		if prog[p].src_file != "" && prog[p].src_line > 0 {
			return prog[p].src_file, prog[p].src_line
		}
	}
	max_p := min(end_pc - 1, pc + 24)
	for p := pc + 1; p <= max_p; p += 1 {
		if prog[p].src_file != "" && prog[p].src_line > 0 {
			return prog[p].src_file, prog[p].src_line
		}
	}
	return "", 0
}

format_frame_loc_suffix :: proc(vm: ^VM, index: []FuncSpan, pc: int, allocator: mem.Allocator) -> string {
	file, line := pc_source_location(vm, index, pc)
	if file == "" || file == "<input>" || line <= 0 {
		return ""
	}
	return fmt.aprintf(" (%s:%d)", file, line, allocator = allocator)
}

// Innermost-first backtrace with consecutive recursive frames collapsed.
format_stock_backtrace :: proc(vm: ^VM, allocator: mem.Allocator) -> string {
	index := build_function_index(vm, allocator)
	b := strings.builder_make(allocator)
	n := len(vm.frames)
	strings.write_string(&b, "Backtrace (most recent call first):\n")

	// 1. Resolve one function name and source location per live frame (innermost first).
	names := make([]string, n, allocator)
	locs := make([]string, n, allocator)
	for i := n - 1; i >= 0; i -= 1 {
		name: string
		loc: string
		if i == n - 1 {
			name = function_name_at_pc(index, vm.pc)
			loc = format_frame_loc_suffix(vm, index, vm.pc, allocator)
		} else if ret := vm.frames[i + 1].return_pc; ret > 0 && ret < len(vm.program) {
			name = function_name_at_pc(index, ret - 1)
			loc = format_frame_loc_suffix(vm, index, ret - 1, allocator)
		} else if caller := vm.frames[i + 1].native_caller_pc; caller > 0 {
			name = function_name_at_pc(index, caller - 1)
			loc = format_frame_loc_suffix(vm, index, caller - 1, allocator)
		} else {
			name = "<native callback>"
		}
		// Omit redundant file:line on synthetic entry wrappers (`<top-level>`, `<main>`).
		if name == "<top-level>" || name == "<main>" {
			loc = ""
		}
		names[n - 1 - i] = name
		locs[n - 1 - i] = loc
	}

	// 2. Collapse direct recursion (period 1) and mutual-recursion cycles (period <= 4).
	emitted := 0
	omitted_frames := 0
	i := 0
	for i < len(names) {
		best_period, best_reps := 1, 1
		for period in 1 ..= 4 {
			if i + period * 2 > len(names) do break
			reps := 1
			for {
				start := i + reps * period
				if start + period > len(names) do break
				same := true
				for k in 0 ..< period {
					if names[start + k] != names[i + k] {
						same = false
						break
					}
				}
				if !same do break
				reps += 1
			}
			if reps >= 2 && reps * period > best_reps * best_period {
				best_period, best_reps = period, reps
			}
		}
		consumed := best_period * best_reps
		if emitted >= MAX_BACKTRACE_ENTRIES {
			omitted_frames += consumed
			i += consumed
			continue
		}
		if best_reps == 1 {
			fmt.sbprintfln(&b, "  at %s%s", names[i], locs[i])
		} else if best_period == 1 {
			fmt.sbprintfln(&b, "  at %s (recursed %d times)%s", names[i], best_reps, locs[i])
		} else {
			strings.write_string(&b, "  at ")
			for k in 0 ..< best_period {
				if k > 0 do strings.write_string(&b, " -> ")
				strings.write_string(&b, names[i + k])
			}
			fmt.sbprintfln(&b, " (cycle repeated %d times)%s", best_reps, locs[i])
		}
		emitted += 1
		i += consumed
	}
	if omitted_frames > 0 {
		fmt.sbprintfln(&b, "  ... %d more frame(s)", omitted_frames)
	}
	return strings.to_string(b)
}

comptime_abort :: proc(vm: ^VM, msg: string) -> bool {
	if vm == nil || !vm.comptime_mode {
		return false
	}
	vm.comptime_aborted = true
	if len(vm.comptime_abort_reason) == 0 && len(msg) > 0 {
		vm.comptime_abort_reason = strings.clone(msg)
	}
	return true
}

// Terminates after a fatal runtime error: flushes buffered program output, prints a source
// excerpt when available, then prints a StOck backtrace.
// In `comptime_mode`, records a clean comptime abort and unwinds back to `run_vm` without exiting.
vm_fatal_exit :: proc(vm: ^VM) -> ! {
	if comptime_abort(vm, "runtime error during comptime evaluation") {
		if vm.comptime_jmp_buf != nil {
			libc.longjmp(vm.comptime_jmp_buf, 1)
		}
	}
	if vm != nil && len(vm.frames) > 0 && vm.program != nil && len(vm.program) > 0 {
		flush_all_vm_outputs(vm)
		index := build_function_index(vm, context.temp_allocator)
		if file, line := pc_source_location(vm, index, vm.pc); file != "" && file != "<input>" && line > 0 {
			fmt.eprintfln("  --> %s:%d", file, line)
			tok.print_source_excerpt(file, line, 0)
		}
		fmt.eprint(format_stock_backtrace(vm, context.temp_allocator))
	}
	os.exit(1)
}

// Formats a runtime error message and aborts cleanly in `comptime_mode` (suppressing stderr)
// or prints to stderr + backtrace and exits in normal runtime mode.
vm_fatal_error :: proc(vm: ^VM, format: string, args: ..any) -> ! {
	msg := fmt.tprintf(format, ..args)
	if comptime_abort(vm, msg) {
		if vm.comptime_jmp_buf != nil {
			libc.longjmp(vm.comptime_jmp_buf, 1)
		}
	}
	flush_all_vm_outputs(vm)
	fmt.eprintln(msg)
	vm_fatal_exit(vm)
}

record_user_assertion_failure :: proc(vm: ^VM, msg: string, allocator: mem.Allocator) {
	if comptime_abort(vm, msg) {
		if vm.comptime_jmp_buf != nil {
			libc.longjmp(vm.comptime_jmp_buf, 1)
		}
		return
	}
	if vm.test_mode {
		if !vm.test_failed {
			vm.test_failed = true
			vm.test_failure_msg = strings.clone(msg, allocator)
		}
		return
	}
	flush_all_vm_outputs(vm)
	fmt.eprintfln("Assertion failed: %s", msg)
	vm_fatal_exit(vm)
}

assert_msg :: proc(cond: bool, msg: string, vm: ^VM, arena: mem.Allocator) {
	if cond {
		return
	}
	if comptime_abort(vm, msg) {
		if vm.comptime_jmp_buf != nil {
			libc.longjmp(vm.comptime_jmp_buf, 1)
		}
		return
	}
	flush_all_vm_outputs(vm)
	fmt.eprintfln("RuntimeError: %s", msg)
	if dbg, found := os.lookup_env_alloc("STOCK_DEBUG_VM", context.temp_allocator); found && dbg != "" && dbg != "0" {
		fmt.eprintfln("pc:    %d", vm.pc)
		fmt.eprintfln("sp:    %d", vm.sp)
		for i in 0 ..< vm.sp {
			fmt.eprintfln("  [%d]: %v", i, vm.stack[i])
		}
		fmt.eprintln("memory:")
		for name, index in vm.symbols {
			if index < len(vm.memory) {
				fmt.eprintfln("  %q -> [%d] = %v", name, index, vm.memory[index])
			}
		}
	}
	vm_fatal_exit(vm)
}

pop_value :: proc(vm: ^VM, arena: mem.Allocator) -> types.Data {
	if vm.sp <= 0 {
		if comptime_abort(vm, "Nothing to pop.") {
			return types.Data{}
		}
		assert_msg(false, "Nothing to pop.", vm, arena)
	}
	vm.sp -= 1
	return vm.stack[vm.sp]
}

pop_call_args :: #force_inline proc(
	vm: ^VM,
	arity: int,
	buf: ^[8]types.Data,
	allocator: mem.Allocator,
) -> (receiver: types.Data, args: []types.Data) {
	args = buf[:arity] if arity <= len(buf^) else make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop_value(vm, allocator)
	}
	receiver = pop_value(vm, allocator)
	return receiver, args
}
