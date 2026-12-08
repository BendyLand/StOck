package vm

import "core:fmt"
import "core:mem"
import "core:strings"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Built-in `Option[T]`, `Result[T, E]`, `IoError`, & `NetError` Runtime Support
// ============================================================================

alloc_some_variant :: proc(vm: ^VM, inner: types.Data) -> types.Data {
	v := new(heap.Variant)
	v.tag = "Option#Some"
	v.fields = make([dynamic]types.Data, 1)
	v.fields[0] = inner
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
}

alloc_none_variant :: #force_inline proc(vm: ^VM) -> types.Data {
	if vm.has_none_singleton {
		return vm.none_singleton
	}
	v := new(heap.Variant)
	v.tag = "Option#None"
	id := alloc_heap_obj(vm, v)
	res := types.data(types.ref(id), nil)
	vm.none_singleton = res
	vm.has_none_singleton = true
	return res
}

is_option_variant :: #force_inline proc(tag: string) -> (is_opt: bool, is_some: bool) {
	if tag == "Option#Some" || tag == "Some" {
		return true, true
	}
	if tag == "Option#None" || tag == "None" {
		return true, false
	}
	return false, false
}

eval_option_property :: proc(
	vm: ^VM,
	v: ^heap.Variant,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	is_opt, is_some := is_option_variant(v.tag)
	if !is_opt {
		return types.Data{}, false
	}
	switch member {
	case "isDefined", "nonEmpty":
		return types.data(is_some, nil), true
	case "isEmpty":
		return types.data(!is_some, nil), true
	case "get":
		assert_msg(is_some && len(v.fields) == 1, "Option.get on None", vm, allocator)
		return v.fields[0], true
	case "toList":
		return make_list_from_slice(vm, v.fields[:1] if is_some && len(v.fields) == 1 else nil), true
	}
	return types.Data{}, false
}

handle_option_invoke_method :: proc(
	vm: ^VM,
	receiver: types.Data,
	x: ^heap.Variant,
	is_some: bool,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)
	if arity == 0 {
		if oval, ok_o := eval_option_property(vm, x, method_name, allocator); ok_o {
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
			call_arg := [1]types.Data{x.fields[0]}
			verdict, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, types.data(utils.to_bool(verdict.value), nil))
			return false
		case "foreach":
			if is_some {
				call_arg := [1]types.Data{x.fields[0]}
				_, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return false
			}
			push(vm, types.data(nil, nil))
			return false
		case "orElse":
			push(vm, receiver if is_some else args[0])
			return false
		case "getOrElse":
			push(vm, x.fields[0] if is_some && len(x.fields) == 1 else args[0])
			return false
		case "map":
			if !is_some {
				push(vm, alloc_none_variant(vm))
				return false
			}
			call_arg := [1]types.Data{x.fields[0]}
			mapped, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, alloc_some_variant(vm, mapped))
			return false
		case "flatMap":
			if !is_some {
				push(vm, alloc_none_variant(vm))
				return false
			}
			call_arg := [1]types.Data{x.fields[0]}
			res_opt, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, res_opt)
			return false
		case "filter":
			if !is_some {
				push(vm, alloc_none_variant(vm))
				return false
			}
			call_arg := [1]types.Data{x.fields[0]}
			keep, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, receiver if utils.to_bool(keep.value) else alloc_none_variant(vm))
			return false
		case "contains":
			push(vm, types.data(is_some && len(x.fields) == 1 && data_equals(vm, x.fields[0], args[0]), nil))
			return false
		}
	}
	fmt.eprintfln("Unknown Option method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

alloc_ok_variant :: proc(vm: ^VM, inner: types.Data) -> types.Data {
	v := new(heap.Variant)
	v.tag = "Result#Ok"
	v.fields = make([dynamic]types.Data, 1)
	v.fields[0] = inner
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
}

alloc_err_variant :: proc(vm: ^VM, err_val: types.Data) -> types.Data {
	v := new(heap.Variant)
	v.tag = "Result#Err"
	v.fields = make([dynamic]types.Data, 1)
	v.fields[0] = err_val
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
}

is_result_variant :: proc(tag: string) -> (is_res: bool, is_ok: bool) {
	short := variant_short_tag(tag)
	if tag == "Result#Ok" || short == "Ok" {
		return true, true
	}
	if tag == "Result#Err" || short == "Err" {
		return true, false
	}
	return false, false
}

is_std_error_variant :: proc(tag: string) -> bool {
	return strings.has_prefix(tag, "IoError#") || strings.has_prefix(tag, "NetError#")
}

is_error_module_tag :: proc(tag: string) -> (string, bool) {
	if tag == "IoError#Module" do return "IoError", true
	if tag == "NetError#Module" do return "NetError", true
	return "", false
}

eval_result_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	v: ^heap.Variant,
	is_ok: bool,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "isOk", "isSuccess":
		return types.data(is_ok, nil), true
	case "isErr", "isFailure":
		return types.data(!is_ok, nil), true
	case "get", "unwrap":
		assert_msg(is_ok && len(v.fields) == 1, "Result.unwrap called on Err", vm, allocator)
		return v.fields[0], true
	case "unwrapErr":
		assert_msg(!is_ok && len(v.fields) == 1, "Result.unwrapErr called on Ok", vm, allocator)
		return v.fields[0], true
	case "toOption":
		if is_ok && len(v.fields) == 1 {
			return alloc_some_variant(vm, v.fields[0]), true
		}
		return alloc_none_variant(vm), true
	case "errOption":
		if !is_ok && len(v.fields) == 1 {
			return alloc_some_variant(vm, v.fields[0]), true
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
	v: ^heap.Variant,
	is_ok: bool,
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
		if prop_val, ok_p := eval_result_property(vm, receiver, v, is_ok, method_name, allocator); ok_p {
			push(vm, prop_val)
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "getOrElse":
			push(vm, v.fields[0] if is_ok && len(v.fields) == 1 else args[0])
			return false
		case "unwrapOrElse":
			if is_ok && len(v.fields) == 1 {
				push(vm, v.fields[0])
				return false
			}
			call_arg := [1]types.Data{v.fields[0]}
			fallback, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, fallback)
			return false
		case "orElse":
			push(vm, receiver if is_ok else args[0])
			return false
		case "map":
			if !is_ok {
				push(vm, receiver)
				return false
			}
			call_arg := [1]types.Data{v.fields[0]}
			mapped, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, alloc_ok_variant(vm, mapped))
			return false
		case "mapErr":
			if is_ok {
				push(vm, receiver)
				return false
			}
			call_arg := [1]types.Data{v.fields[0]}
			mapped_e, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, alloc_err_variant(vm, mapped_e))
			return false
		case "flatMap":
			if !is_ok {
				push(vm, receiver)
				return false
			}
			call_arg := [1]types.Data{v.fields[0]}
			res_next, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, res_next)
			return false
		case "foreach":
			if is_ok && len(v.fields) == 1 {
				call_arg := [1]types.Data{v.fields[0]}
				_, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return false
			}
			push(vm, types.data(nil, nil))
			return false
		case "contains":
			push(vm, types.data(is_ok && len(v.fields) == 1 && data_equals(vm, v.fields[0], args[0]), nil))
			return false
		case "exists":
			if !is_ok {
				push(vm, types.data(false, nil))
				return false
			}
			call_arg := [1]types.Data{v.fields[0]}
			matched, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, types.data(utils.to_bool(matched.value), nil))
			return false
		}
	}

	if arity == 2 && method_name == "fold" {
		if !is_ok {
			call_arg := [1]types.Data{v.fields[0]}
			out, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, out)
			return false
		}
		call_arg := [1]types.Data{v.fields[0]}
		out, ok_c := eval_callable_sync(vm, args[1], call_arg[:], allocator)
		if !ok_c do return false
		push(vm, out)
		return false
	}

	fmt.eprintfln("Unknown Result method: %s/%d", method_name, arity)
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
		return types.Data{kind = string, value = strings.clone(short, allocator)}, true
	case "message":
		if len(v.fields) > 0 {
			return types.Data{kind = string, value = format_data(vm, v.fields[0], allocator)}, true
		}
		return types.Data{kind = string, value = strings.clone(short, allocator)}, true
	case "toString":
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	return types.Data{}, false
}

alloc_std_error_case :: proc(vm: ^VM, prefix: string, case_name: string, args: []types.Data, allocator: mem.Allocator) -> types.Data {
	v := new(heap.Variant)
	v.tag = fmt.aprintf("%s#%s", prefix, case_name, allocator = allocator)
	v.fields = make([dynamic]types.Data, len(args))
	for a, idx in args {
		v.fields[idx] = a
	}
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
}

