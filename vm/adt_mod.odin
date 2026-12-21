package vm

import "core:fmt"
import "core:mem"

import "../heap"
import "../types"

// ============================================================================
// Built-in `Option[T]`, `Result[T, E]`, `IoError`, & `NetError` Method Dispatch
// ============================================================================

eval_option_property :: proc(
	vm: ^VM,
	is_some: bool,
	payload: types.Data,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "isDefined", "nonEmpty":
		return types.data(is_some, nil), true
	case "isEmpty":
		return types.data(!is_some, nil), true
	case "get", "unwrap":
		if !is_some {
			emsg := fmt.aprintf("Option.%s called on None", member, allocator = allocator)
			if comptime_abort(vm, emsg) {
				return types.Data{}, true
			}
			assert_msg(false, emsg, vm, allocator)
		}
		return payload, true
	case "toList":
		if is_some {
			one := [1]types.Data{payload}
			return make_list_from_slice(vm, one[:]), true
		}
		return make_list_from_slice(vm, nil), true
	}
	return types.Data{}, false
}

handle_option_invoke_method :: proc(
	vm: ^VM,
	receiver: types.Data,
	is_some: bool,
	payload: types.Data,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)
	if arity == 0 {
		if oval, ok_o := eval_option_property(vm, is_some, payload, method_name, allocator); ok_o {
			push(vm, oval)
			return false
		}
		if method_name == "toString" {
			push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
			return false
		}
	}
	if arity == 1 {
		switch method_name {
		case "forall", "exists":
			if !is_some {
				push(vm, types.data(method_name == "forall", nil))
				return false
			}
			return start_single_hoc(vm, .OptBool, args[0], payload, types.Data{}, allocator)
		case "foreach":
			if !is_some {
				push(vm, types.data(nil, nil))
				return false
			}
			return start_single_hoc(vm, .OptForeach, args[0], payload, types.Data{}, allocator)
		case "orElse":
			push(vm, receiver if is_some else args[0])
			return false
		case "getOrElse":
			push(vm, payload if is_some else args[0])
			return false
		case "map":
			if !is_some {
				push(vm, alloc_none_variant(vm))
				return false
			}
			return start_single_hoc(vm, .OptMap, args[0], payload, types.Data{}, allocator)
		case "flatMap":
			if !is_some {
				push(vm, alloc_none_variant(vm))
				return false
			}
			return start_single_hoc(vm, .OptFlatMap, args[0], payload, types.Data{}, allocator)
		case "filter":
			if !is_some {
				push(vm, alloc_none_variant(vm))
				return false
			}
			return start_single_hoc(vm, .OptFilter, args[0], payload, receiver, allocator)
		case "contains":
			push(vm, types.data(is_some && data_equals(vm, payload, args[0]), nil))
			return false
		}
	}
	emsg := fmt.aprintf("Unknown Option method: %s/%d", method_name, arity, allocator = allocator)
	if comptime_abort(vm, emsg) {
		return false
	}
	fmt.eprintln(emsg)
	vm_fatal_exit(vm)
}

eval_result_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	is_ok: bool,
	payload: types.Data,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "isOk", "isSuccess":
		return types.data(is_ok, nil), true
	case "isErr", "isFailure":
		return types.data(!is_ok, nil), true
	case "get", "unwrap":
		if !is_ok {
			p_str := format_data(vm, payload, allocator)
			emsg := fmt.aprintf("Result.%s called on Err(%s)", member, p_str, allocator = allocator)
			if comptime_abort(vm, emsg) {
				return types.Data{}, true
			}
			assert_msg(false, emsg, vm, allocator)
		}
		return payload, true
	case "unwrapErr":
		if is_ok {
			p_str := format_data(vm, payload, allocator)
			emsg := fmt.aprintf("Result.unwrapErr called on Ok(%s)", p_str, allocator = allocator)
			if comptime_abort(vm, emsg) {
				return types.Data{}, true
			}
			assert_msg(false, emsg, vm, allocator)
		}
		return payload, true
	case "toOption":
		if is_ok {
			return alloc_some_variant(vm, payload), true
		}
		return alloc_none_variant(vm), true
	case "errOption":
		if !is_ok {
			return alloc_some_variant(vm, payload), true
		}
		return alloc_none_variant(vm), true
	case "toString":
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	return types.Data{}, false
}

handle_result_invoke_method :: proc(
	vm: ^VM,
	receiver: types.Data,
	is_ok: bool,
	payload: types.Data,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		if prop_val, ok_p := eval_result_property(vm, receiver, is_ok, payload, method_name, allocator); ok_p {
			push(vm, prop_val)
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "getOrElse", "unwrapOr":
			push(vm, payload if is_ok else args[0])
			return false
		case "unwrapOrElse":
			if is_ok {
				push(vm, payload)
				return false
			}
			return start_single_hoc(vm, .ResPassthrough, args[0], payload, types.Data{}, allocator)
		case "orElse":
			push(vm, receiver if is_ok else args[0])
			return false
		case "map":
			if !is_ok {
				push(vm, receiver)
				return false
			}
			return start_single_hoc(vm, .ResMap, args[0], payload, types.Data{}, allocator)
		case "mapErr":
			if is_ok {
				push(vm, receiver)
				return false
			}
			return start_single_hoc(vm, .ResMapErr, args[0], payload, types.Data{}, allocator)
		case "flatMap", "andThen":
			if !is_ok {
				push(vm, receiver)
				return false
			}
			return start_single_hoc(vm, .ResPassthrough, args[0], payload, types.Data{}, allocator)
		case "foreach":
			if !is_ok {
				push(vm, types.data(nil, nil))
				return false
			}
			return start_single_hoc(vm, .ResForeach, args[0], payload, types.Data{}, allocator)
		case "contains":
			push(vm, types.data(is_ok && data_equals(vm, payload, args[0]), nil))
			return false
		case "exists":
			if !is_ok {
				push(vm, types.data(false, nil))
				return false
			}
			return start_single_hoc(vm, .ResBool, args[0], payload, types.Data{}, allocator)
		}
	}

	if arity == 2 && method_name == "fold" {
		return start_single_hoc(vm, .ResPassthrough, args[1 if is_ok else 0], payload, types.Data{}, allocator)
	}

	emsg := fmt.aprintf("Unknown Result method: %s/%d", method_name, arity, allocator = allocator)
	if comptime_abort(vm, emsg) {
		return false
	}
	fmt.eprintln(emsg)
	vm_fatal_exit(vm)
}

handle_error_variant_member :: proc(
	vm: ^VM,
	receiver: types.Data,
	v: ^heap.Variant,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	short := variant_short_tag(v.tag)
	switch member {
	case "kind":
		return types.Data{kind = string, value = short}, true
	case "message":
		if len(v.fields) > 0 {
			return types.Data{kind = string, value = format_data(vm, v.fields[0], allocator)}, true
		}
		return types.Data{kind = string, value = short}, true
	case "toString":
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	return types.Data{}, false
}
