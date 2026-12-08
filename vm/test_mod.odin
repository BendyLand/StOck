package vm

import "core:fmt"
import "core:math"
import "core:mem"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Built-in `std.test` / `Assert` Module
// ============================================================================

test_values_equal :: proc(vm: ^VM, lhs, rhs: types.Data) -> bool {
	if data_equals(vm, lhs, rhs) {
		return true
	}
	if lhs.kind != types.ref || rhs.kind != types.ref {
		return false
	}
	obj_a, ok_a := heap_lookup(vm, i64(lhs.value.(types.ref)))
	obj_b, ok_b := heap_lookup(vm, i64(rhs.value.(types.ref)))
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
	vm_fatal_exit(vm)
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
		if is_opt, is_some, payload := inspect_option_data(vm, args[0]); is_opt && is_some {
			push(vm, payload)
			return false
		}
		suf := format_opt_suffix(vm, args, 1, allocator)
		msg := fmt.aprintf("assertSome failed: expected Some(_), got %s%s", format_data(vm, args[0], allocator), suf, allocator = allocator)
		record_user_assertion_failure(vm, msg, allocator)
		return false

	case "assertNone", "isNone":
		assert_msg(arity == 1 || arity == 2, "assertNone expects (opt[, msg])", vm, allocator)
		if is_opt, is_some, _ := inspect_option_data(vm, args[0]); is_opt && !is_some {
			push(vm, types.data(nil, nil))
			return false
		}
		suf := format_opt_suffix(vm, args, 1, allocator)
		msg := fmt.aprintf("assertNone failed: expected None, got %s%s", format_data(vm, args[0], allocator), suf, allocator = allocator)
		record_user_assertion_failure(vm, msg, allocator)
		return false

	case "assertOk", "isOk":
		assert_msg(arity == 1 || arity == 2, "assertOk expects (res[, msg])", vm, allocator)
		if is_res, is_ok, payload := inspect_result_data(vm, args[0]); is_res && is_ok {
			push(vm, payload)
			return false
		}
		suf := format_opt_suffix(vm, args, 1, allocator)
		msg := fmt.aprintf("assertOk failed: expected Ok(_), got %s%s", format_data(vm, args[0], allocator), suf, allocator = allocator)
		record_user_assertion_failure(vm, msg, allocator)
		return false

	case "assertErr", "isErr":
		assert_msg(arity == 1 || arity == 2, "assertErr expects (res[, msg])", vm, allocator)
		if is_res, is_ok, payload := inspect_result_data(vm, args[0]); is_res && !is_ok {
			push(vm, payload)
			return false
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
	vm_fatal_exit(vm)
}
