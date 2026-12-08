package vm

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../types"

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
	if vm.comptime_mode {
		vm.comptime_aborted = true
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

function_name_at_pc :: proc(index: []FuncSpan, pc: int) -> string {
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
	return index[best].name if best >= 0 else "<unknown>"
}

// Innermost-first backtrace with consecutive recursive frames collapsed.
format_stock_backtrace :: proc(vm: ^VM, allocator: mem.Allocator) -> string {
	index := build_function_index(vm, allocator)
	b := strings.builder_make(allocator)
	n := len(vm.frames)
	strings.write_string(&b, "Backtrace (most recent call first):\n")

	// 1. Resolve one function name per live frame (innermost first).
	names := make([]string, n, allocator)
	for i := n - 1; i >= 0; i -= 1 {
		name: string
		if i == n - 1 {
			name = function_name_at_pc(index, vm.pc)
		} else if ret := vm.frames[i + 1].return_pc; ret > 0 && ret < len(vm.program) {
			name = function_name_at_pc(index, ret - 1)
		} else if caller := vm.frames[i + 1].native_caller_pc; caller > 0 {
			name = function_name_at_pc(index, caller - 1)
		} else {
			name = "<native callback>"
		}
		names[n - 1 - i] = name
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
			fmt.sbprintfln(&b, "  at %s", names[i])
		} else if best_period == 1 {
			fmt.sbprintfln(&b, "  at %s (recursed %d times)", names[i], best_reps)
		} else {
			strings.write_string(&b, "  at ")
			for k in 0 ..< best_period {
				if k > 0 do strings.write_string(&b, " -> ")
				strings.write_string(&b, names[i + k])
			}
			fmt.sbprintfln(&b, " (cycle repeated %d times)", best_reps)
		}
		emitted += 1
		i += consumed
	}
	if omitted_frames > 0 {
		fmt.sbprintfln(&b, "  ... %d more frame(s)", omitted_frames)
	}
	return strings.to_string(b)
}

// Terminates after a fatal runtime error: flushes buffered program output, then prints a
// StOck backtrace (the error message itself has already been written to stderr).
vm_fatal_exit :: proc(vm: ^VM) -> ! {
	if vm != nil && len(vm.frames) > 0 && len(vm.program) > 0 {
		flush_all_vm_outputs(vm)
		fmt.eprint(format_stock_backtrace(vm, context.temp_allocator))
	}
	os.exit(1)
}

record_user_assertion_failure :: proc(vm: ^VM, msg: string, allocator: mem.Allocator) {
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
	if vm.comptime_mode {
		vm.comptime_aborted = true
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

pop :: proc(vm: ^VM, arena: mem.Allocator) -> types.Data {
	assert_msg(vm.sp > 0, "Nothing to pop.", vm, arena)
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
		args[i] = pop(vm, allocator)
	}
	receiver = pop(vm, allocator)
	return receiver, args
}
