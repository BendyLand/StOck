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

alloc_none_variant :: #force_inline proc(vm: ^VM) -> types.Data {
	return types.Data{kind = types.OptNone}
}

alloc_some_variant :: #force_inline proc(vm: ^VM, inner: types.Data) -> types.Data {
	if !types.is_unboxed_adt(inner.kind) {
		return types.Data{kind = types.OptSome, value = inner.value}
	}
	v := alloc_variant_raw(vm, "Option#Some", 1)
	v.fields[0] = inner
	id := alloc_heap_obj(vm, v)
	return types.Data{kind = types.ref, value = types.ref(id)}
}

alloc_ok_variant :: #force_inline proc(vm: ^VM, inner: types.Data) -> types.Data {
	if inner.kind == types.OptNone {
		return types.Data{kind = types.ResOkOptNone}
	}
	if inner.kind == types.OptSome {
		return types.Data{kind = types.ResOkOptSome, value = inner.value}
	}
	if !types.is_unboxed_adt(inner.kind) {
		return types.Data{kind = types.ResOk, value = inner.value}
	}
	v := alloc_variant_raw(vm, "Result#Ok", 1)
	v.fields[0] = inner
	id := alloc_heap_obj(vm, v)
	return types.Data{kind = types.ref, value = types.ref(id)}
}

alloc_err_variant :: #force_inline proc(vm: ^VM, err_val: types.Data) -> types.Data {
	if !types.is_unboxed_adt(err_val.kind) {
		return types.Data{kind = types.ResErr, value = err_val.value}
	}
	v := alloc_variant_raw(vm, "Result#Err", 1)
	v.fields[0] = err_val
	id := alloc_heap_obj(vm, v)
	return types.Data{kind = types.ref, value = types.ref(id)}
}

// Decodes an unboxed `Option` or `Result` `types.Data` into its canonical tag and single payload.
unbox_adt_full :: #force_inline proc(d: types.Data) -> (full_tag: string, short_tag: string, payload: types.Data, has_payload: bool, ok: bool) {
	switch d.kind {
	case types.OptNone:
		return "Option#None", "None", types.Data{}, false, true
	case types.OptSome:
		return "Option#Some", "Some", types.payload_from_value(d.value), true, true
	case types.ResOk:
		return "Result#Ok", "Ok", types.payload_from_value(d.value), true, true
	case types.ResErr:
		return "Result#Err", "Err", types.payload_from_value(d.value), true, true
	case types.ResOkOptNone:
		return "Result#Ok", "Ok", types.Data{kind = types.OptNone}, true, true
	case types.ResOkOptSome:
		return "Result#Ok", "Ok", types.Data{kind = types.OptSome, value = d.value}, true, true
	}
	return "", "", types.Data{}, false, false
}

inspect_option_data :: #force_inline proc(vm: ^VM, d: types.Data) -> (is_opt: bool, is_some: bool, payload: types.Data) {
	if d.kind == types.OptNone {
		return true, false, types.Data{}
	}
	if d.kind == types.OptSome {
		return true, true, types.payload_from_value(d.value)
	}
	if d.kind == types.ref {
		if v, is_v := heap_at(vm, i64(d.value.(types.ref))).(^heap.Variant); is_v {
			if io, is_s := is_option_variant(v.tag); io {
				if is_s && len(v.fields) == 1 {
					return true, true, v.fields[0]
				}
				return true, false, types.Data{}
			}
		}
	}
	return false, false, types.Data{}
}

inspect_result_data :: #force_inline proc(vm: ^VM, d: types.Data) -> (is_res: bool, is_ok: bool, payload: types.Data) {
	switch d.kind {
	case types.ResOk:
		return true, true, types.payload_from_value(d.value)
	case types.ResErr:
		return true, false, types.payload_from_value(d.value)
	case types.ResOkOptNone:
		return true, true, types.Data{kind = types.OptNone}
	case types.ResOkOptSome:
		return true, true, types.Data{kind = types.OptSome, value = d.value}
	case types.ref:
		if v, is_v := heap_at(vm, i64(d.value.(types.ref))).(^heap.Variant); is_v {
			if ir, iok := is_result_variant(v.tag); ir && len(v.fields) == 1 {
				return true, iok, v.fields[0]
			}
		}
	}
	return false, false, types.Data{}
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
	case "get":
		assert_msg(is_some, "Option.get on None", vm, allocator)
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
	fmt.eprintfln("Unknown Option method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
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
		assert_msg(is_ok, "Result.unwrap called on Err", vm, allocator)
		return payload, true
	case "unwrapErr":
		assert_msg(!is_ok, "Result.unwrapErr called on Ok", vm, allocator)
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
		case "getOrElse":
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
		case "flatMap":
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

alloc_std_error_case :: proc(vm: ^VM, prefix: string, case_name: string, args: []types.Data, allocator: mem.Allocator) -> types.Data {
	v := alloc_variant_raw(vm, fmt.aprintf("%s#%s", prefix, case_name, allocator = allocator), len(args))
	for a, idx in args {
		v.fields[idx] = a
	}
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
}
