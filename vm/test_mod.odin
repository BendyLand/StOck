package vm

import "base:builtin"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import "../heap"
import inst "../instructions"
import "../types"
import "../utils"

// ============================================================================
// Built-in `std.test` / `Assert` Module & Native `@test` Execution Engine
// ============================================================================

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
	os.exit(1)
}

test_values_equal :: proc(vm: ^VM, lhs, rhs: types.Data) -> bool {
	if data_equals(vm, lhs, rhs) {
		return true
	}
	if lhs.kind != types.ref || rhs.kind != types.ref {
		return false
	}
	obj_a, ok_a := vm.heap.objects[i64(lhs.value.(types.ref))]
	obj_b, ok_b := vm.heap.objects[i64(rhs.value.(types.ref))]
	if !ok_a || !ok_b {
		return false
	}
	if aa, is_aa := obj_a.(^heap.Array); is_aa {
		if ab, is_ab := obj_b.(^heap.Array); is_ab {
			if len(aa) != len(ab) {
				return false
			}
			for i in 0 ..< len(aa) {
				if !test_values_equal(vm, aa[i], ab[i]) {
					return false
				}
			}
			return true
		}
	}
	if ba, is_ba := obj_a.(^heap.ArrayBuffer); is_ba {
		if bb, is_bb := obj_b.(^heap.ArrayBuffer); is_bb {
			if len(ba.elems) != len(bb.elems) {
				return false
			}
			for i in 0 ..< len(ba.elems) {
				if !test_values_equal(vm, ba.elems[i], bb.elems[i]) {
					return false
				}
			}
			return true
		}
	}
	return false
}

format_opt_suffix :: proc(vm: ^VM, args: []types.Data, msg_idx: int, allocator: mem.Allocator) -> string {
	if msg_idx < len(args) {
		custom := format_data(vm, args[msg_idx], allocator)
		if len(custom) > 0 {
			return fmt.aprintf(" (%s)", custom, allocator = allocator)
		}
	}
	return ""
}

handle_assert_module_get_member :: proc(vm: ^VM, member: string) -> bool {
	if member == "toString" {
		push(vm, types.Data{kind = string, value = "Assert"})
		return false
	}
	fmt.eprintfln("Unknown Assert member '%s'", member)
	os.exit(1)
}

handle_assert_module_invoke :: proc(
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

	if arity == 0 && method_name == "toString" {
		push(vm, types.Data{kind = string, value = "Assert"})
		return false
	}

	switch method_name {
	case "assertTrue", "isTrue":
		assert_msg(arity == 1 || arity == 2, "assertTrue expects (cond[, msg])", vm, allocator)
		if !utils.to_bool(args[0].value) {
			msg := format_data(vm, args[1], allocator) if arity == 2 else "assertTrue failed: expected true, got false"
			record_user_assertion_failure(vm, msg, allocator)
			return false
		}
		push(vm, types.data(nil, nil))
		return false

	case "assertFalse", "isFalse":
		assert_msg(arity == 1 || arity == 2, "assertFalse expects (cond[, msg])", vm, allocator)
		if utils.to_bool(args[0].value) {
			msg := format_data(vm, args[1], allocator) if arity == 2 else "assertFalse failed: expected false, got true"
			record_user_assertion_failure(vm, msg, allocator)
			return false
		}
		push(vm, types.data(nil, nil))
		return false

	case "assertEq", "eq":
		assert_msg(arity == 2 || arity == 3, "assertEq expects (actual, expected[, msg])", vm, allocator)
		if !test_values_equal(vm, args[0], args[1]) {
			act_s := format_data(vm, args[0], allocator)
			exp_s := format_data(vm, args[1], allocator)
			suf := format_opt_suffix(vm, args, 2, allocator)
			msg := fmt.aprintf("assertEq failed: actual = %s, expected = %s%s", act_s, exp_s, suf, allocator = allocator)
			record_user_assertion_failure(vm, msg, allocator)
			return false
		}
		push(vm, types.data(nil, nil))
		return false

	case "assertNe", "ne":
		assert_msg(arity == 2 || arity == 3, "assertNe expects (actual, unexpected[, msg])", vm, allocator)
		if test_values_equal(vm, args[0], args[1]) {
			act_s := format_data(vm, args[0], allocator)
			suf := format_opt_suffix(vm, args, 2, allocator)
			msg := fmt.aprintf("assertNe failed: value unexpectedly equaled %s%s", act_s, suf, allocator = allocator)
			record_user_assertion_failure(vm, msg, allocator)
			return false
		}
		push(vm, types.data(nil, nil))
		return false

	case "assertApprox", "approx":
		assert_msg(arity >= 2 && arity <= 4, "assertApprox expects (actual, expected[, eps, msg])", vm, allocator)
		act := utils.to_float(args[0].value)
		exp := utils.to_float(args[1].value)
		eps: f64 = 1e-9
		suf := ""
		if arity == 3 {
			if args[2].kind == string {
				suf = format_opt_suffix(vm, args, 2, allocator)
			} else {
				eps = utils.to_float(args[2].value)
			}
		} else if arity == 4 {
			eps = utils.to_float(args[2].value)
			suf = format_opt_suffix(vm, args, 3, allocator)
		}
		ok := !math.is_nan(act) && !math.is_nan(exp) && math.abs(act - exp) <= eps
		if !ok {
			msg := fmt.aprintf("assertApprox failed: actual = %v, expected = %v (tolerance = %v)%s", act, exp, eps, suf, allocator = allocator)
			record_user_assertion_failure(vm, msg, allocator)
			return false
		}
		push(vm, types.data(nil, nil))
		return false

	case "assertSome", "isSome":
		assert_msg(arity == 1 || arity == 2, "assertSome expects (opt[, msg])", vm, allocator)
		if args[0].kind == types.ref {
			if v, is_v := vm.heap.objects[i64(args[0].value.(types.ref))].(^heap.Variant); is_v {
				if variant_short_tag(v.tag) == "Some" && len(v.fields) == 1 {
					push(vm, v.fields[0])
					return false
				}
			}
		}
		suf := format_opt_suffix(vm, args, 1, allocator)
		msg := fmt.aprintf("assertSome failed: expected Some(_), got %s%s", format_data(vm, args[0], allocator), suf, allocator = allocator)
		record_user_assertion_failure(vm, msg, allocator)
		return false

	case "assertNone", "isNone":
		assert_msg(arity == 1 || arity == 2, "assertNone expects (opt[, msg])", vm, allocator)
		if args[0].kind == types.ref {
			if v, is_v := vm.heap.objects[i64(args[0].value.(types.ref))].(^heap.Variant); is_v {
				if variant_short_tag(v.tag) == "None" {
					push(vm, types.data(nil, nil))
					return false
				}
			}
		}
		suf := format_opt_suffix(vm, args, 1, allocator)
		msg := fmt.aprintf("assertNone failed: expected None, got %s%s", format_data(vm, args[0], allocator), suf, allocator = allocator)
		record_user_assertion_failure(vm, msg, allocator)
		return false

	case "assertOk", "isOk":
		assert_msg(arity == 1 || arity == 2, "assertOk expects (res[, msg])", vm, allocator)
		if args[0].kind == types.ref {
			if v, is_v := vm.heap.objects[i64(args[0].value.(types.ref))].(^heap.Variant); is_v {
				if is_res, is_ok := is_result_variant(v.tag); is_res && is_ok && len(v.fields) == 1 {
					push(vm, v.fields[0])
					return false
				}
			}
		}
		suf := format_opt_suffix(vm, args, 1, allocator)
		msg := fmt.aprintf("assertOk failed: expected Ok(_), got %s%s", format_data(vm, args[0], allocator), suf, allocator = allocator)
		record_user_assertion_failure(vm, msg, allocator)
		return false

	case "assertErr", "isErr":
		assert_msg(arity == 1 || arity == 2, "assertErr expects (res[, msg])", vm, allocator)
		if args[0].kind == types.ref {
			if v, is_v := vm.heap.objects[i64(args[0].value.(types.ref))].(^heap.Variant); is_v {
				if is_res, is_ok := is_result_variant(v.tag); is_res && !is_ok && len(v.fields) == 1 {
					push(vm, v.fields[0])
					return false
				}
			}
		}
		suf := format_opt_suffix(vm, args, 1, allocator)
		msg := fmt.aprintf("assertErr failed: expected Err(_), got %s%s", format_data(vm, args[0], allocator), suf, allocator = allocator)
		record_user_assertion_failure(vm, msg, allocator)
		return false

	case "fail":
		assert_msg(arity == 0 || arity == 1, "fail expects ([msg])", vm, allocator)
		msg := format_data(vm, args[0], allocator) if arity == 1 else "Explicit test failure via fail()"
		record_user_assertion_failure(vm, msg, allocator)
		return false
	}

	fmt.eprintfln("Unknown Assert method: %s/%d", method_name, arity)
	os.exit(1)
}

// ============================================================================
// `@test` Discovery & Isolated Execution
// ============================================================================

DiscoveredTest :: struct {
	label_key: string,
	name:      string,
	pc:        int,
}

TestCaseOutcome :: struct {
	name:         string,
	passed:       bool,
	failure_msg:  string,
	captured_out: string,
	elapsed_ns:   i64,
}

contains_case_insensitive :: proc(haystack: string, needle: string, alloc: mem.Allocator) -> bool {
	if len(needle) == 0 {
		return true
	}
	h_low := strings.to_lower(haystack, alloc)
	n_low := strings.to_lower(needle, alloc)
	return strings.contains(h_low, n_low)
}

discover_tests_in_methods :: proc(
	methods: map[string]int,
	suite_label: string,
	filter: string,
	alloc: mem.Allocator,
) -> []DiscoveredTest {
	keys := make([dynamic]string, 0, alloc)
	for k in methods {
		if strings.has_prefix(k, "test$") {
			append(&keys, k)
		}
	}
	slice.sort(keys[:])

	out := make([dynamic]DiscoveredTest, 0, len(keys), alloc)
	for k in keys {
		rest := k[5:] // strip "test$"
		sep := strings.index_byte(rest, '$')
		display_name := rest[sep + 1:] if sep >= 0 else rest
		if len(filter) > 0 {
			full_label := fmt.aprintf("%s :: %s", suite_label, display_name, allocator = alloc)
			if !contains_case_insensitive(full_label, filter, alloc) {
				continue
			}
		}
		append(&out, DiscoveredTest{
			label_key = k,
			name      = display_name,
			pc        = methods[k],
		})
	}
	return out[:]
}

run_single_discovered_test :: proc(
	bytecode: ^[dynamic]^inst.Instruction,
	methods: map[string]int,
	consts: []heap.ConstEntry,
	tc: DiscoveredTest,
	alloc: mem.Allocator,
) -> TestCaseOutcome {
	t0 := time.tick_now()

	state := VM {
		program               = bytecode,
		methods               = methods,
		const_pool            = consts,
		capture_stdout        = true,
		keep_alive_after_halt = true,
		test_mode             = true,
	}

	state.stack = make([dynamic]types.Data, 0, 64)
	state.memory = make([dynamic]types.Data, 0, 64)
	state.symbols = make(map[string]int)
	state.heap.next_id = 1
	state.heap.objects = make(map[i64]heap.Object)
	state.temp_roots = make([dynamic]types.Data, 0, 32)
	state.gc_threshold = INITIAL_GC_THRESHOLD
	state.frames = make([dynamic]CallFrame, 0)
	append(&state.frames, CallFrame{return_pc = -1, ret_sp = -1, slots = make([dynamic]types.Data, 0)})
	init_vm_io(&state)

	defer {
		state.keep_alive_after_halt = false
		destroy_vm_state(&state)
	}

	// 1. Run module/object/top-level initialization, stopping before `@main` if present
	stop_init_pc, has_entry_main := methods["__entry_main"]
	for state.pc < len(state.program) {
		if has_entry_main && state.pc == stop_init_pc {
			break
		}
		if step_vm(&state, alloc) {
			break
		}
		if state.test_failed {
			break
		}
	}

	if state.test_failed {
		flush_all_vm_outputs(&state)
		elapsed := i64(time.duration_nanoseconds(time.tick_since(t0)))
		return TestCaseOutcome {
			name         = tc.name,
			passed       = false,
			failure_msg  = fmt.aprintf("(top-level init) %s", state.test_failure_msg, allocator = alloc),
			captured_out = strings.clone(string(state.captured_stdout[:]), alloc),
			elapsed_ns   = elapsed,
		}
	}

	// 2. Invoke `@test` target PC in a dedicated call frame
	target_depth := len(state.frames)
	sentinel_pc := len(state.program)
	append(&state.frames, CallFrame{
		return_pc = sentinel_pc,
		ret_sp    = -1,
		slots     = make([dynamic]types.Data, 0),
	})
	state.pc = tc.pc

	for len(state.frames) > target_depth && state.pc < sentinel_pc && !state.test_failed {
		if step_vm(&state, alloc) {
			break
		}
	}

	// Unwind any leftover call frames cleanly if aborted mid-call
	for len(state.frames) > target_depth {
		f := builtin.pop(&state.frames)
		delete(f.slots)
	}
	state.sp = 0
	state.gc_inhibit = 0
	flush_all_vm_outputs(&state)

	elapsed := i64(time.duration_nanoseconds(time.tick_since(t0)))
	return TestCaseOutcome {
		name         = tc.name,
		passed       = !state.test_failed,
		failure_msg  = state.test_failure_msg,
		captured_out = strings.clone(string(state.captured_stdout[:]), alloc),
		elapsed_ns   = elapsed,
	}
}
