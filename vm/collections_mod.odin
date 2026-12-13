package vm

import "core:fmt"
import "core:mem"
import "core:strings"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Collection Module Dispatch (Map, MutableMap, Set, MutableSet, ArrayBuffer)
// ============================================================================

is_collection_module_tag :: proc(tag: string) -> bool {
	return tag == "List#Module" || tag == "Array#Module" ||
	       tag == "Map#Module" || tag == "MutableMap#Module" ||
	       tag == "Set#Module" || tag == "MutableSet#Module" ||
	       tag == "ArrayBuffer#Module"
}


handle_collection_module_get_member :: proc(vm: ^VM, tag: string, member: string) -> bool {
	if member == "empty" {
		switch tag {
		case "Map#Module":
			_, r := alloc_map_obj(vm, false)
			push(vm, r)
			return false
		case "MutableMap#Module":
			_, r := alloc_map_obj(vm, true)
			push(vm, r)
			return false
		case "Set#Module":
			_, r := alloc_set_obj(vm, false)
			push(vm, r)
			return false
		case "MutableSet#Module":
			_, r := alloc_set_obj(vm, true)
			push(vm, r)
			return false
		case "ArrayBuffer#Module":
			push(vm, make_array_buffer_from_slice(vm, nil))
			return false
		case "List#Module":
			push(vm, make_list_from_slice(vm, nil))
			return false
		case "Array#Module":
			push(vm, make_array_from_slice(vm, nil))
			return false
		}
	}
	if member == "toString" {
		name := tag[:strings.index_byte(tag, '#')]
		push(vm, types.Data{kind = string, value = name})
		return false
	}
	fmt.eprintfln("Unknown %s member '%s'", tag, member)
	vm_fatal_exit(vm)
}

handle_collection_module_invoke :: proc(
	vm: ^VM,
	tag: string,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	args := args_buf[:arity] if arity <= len(args_buf) else make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator)

	if arity == 0 && method_name == "empty" {
		return handle_collection_module_get_member(vm, tag, "empty")
	}

	switch tag {
	case "Map#Module", "MutableMap#Module":
		is_mut := tag == "MutableMap#Module"
		if method_name == "of" || method_name == "apply" {
			m, r := alloc_map_obj(vm, is_mut, len(args))
			for a in args {
				k, v := extract_tuple2(vm, a, allocator)
				_, _ = map_put_internal(vm, m, k, v)
			}
			push(vm, r)
			return false
		}
		if arity == 1 && (method_name == "fromList" || method_name == "fromSeq") {
			pairs := extract_seq_slice(vm, args[0], allocator)
			m, r := alloc_map_obj(vm, is_mut, len(pairs))
			for p in pairs {
				k, v := extract_tuple2(vm, p, allocator)
				_, _ = map_put_internal(vm, m, k, v)
			}
			push(vm, r)
			return false
		}

	case "Set#Module", "MutableSet#Module":
		is_mut := tag == "MutableSet#Module"
		if method_name == "of" || method_name == "apply" {
			s, r := alloc_set_obj(vm, is_mut, len(args))
			for a in args {
				_ = set_add_internal(vm, s, a)
			}
			push(vm, r)
			return false
		}
		if arity == 1 && (method_name == "fromList" || method_name == "fromSeq") {
			elems := extract_seq_slice(vm, args[0], allocator)
			s, r := alloc_set_obj(vm, is_mut, len(elems))
			for el in elems {
				_ = set_add_internal(vm, s, el)
			}
			push(vm, r)
			return false
		}

	case "ArrayBuffer#Module":
		if method_name == "of" || method_name == "apply" {
			push(vm, make_array_buffer_from_slice(vm, args))
			return false
		}
		if arity == 1 && (method_name == "fromList" || method_name == "fromSeq") {
			elems := extract_seq_slice(vm, args[0], allocator)
			push(vm, make_array_buffer_from_slice(vm, elems))
			return false
		}
		if arity == 2 && method_name == "fill" {
			cnt := int(utils.to_int(args[0].value))
			assert_msg(cnt >= 0, "ArrayBuffer.fill requires non-negative size", vm, allocator)
			ab := new(heap.ArrayBuffer)
			ab.elems = make([dynamic]types.Data, cnt)
			for idx in 0 ..< cnt {
				ab.elems[idx] = args[1]
			}
			id := alloc_heap_obj(vm, ab)
			push(vm, types.data(types.ref(id), nil))
			return false
		}

	case "List#Module", "Array#Module":
		is_arr := tag == "Array#Module"
		if method_name == "of" || method_name == "apply" {
			push(vm, make_array_from_slice(vm, args) if is_arr else make_list_from_slice(vm, args))
			return false
		}
		if arity == 1 && (method_name == "fromSeq" || method_name == "fromList") {
			elems := extract_seq_slice(vm, args[0], allocator)
			push(vm, make_array_from_slice(vm, elems) if is_arr else make_list_from_slice(vm, elems))
			return false
		}
		if arity == 2 && method_name == "fill" {
			cnt := max(0, int(utils.to_int(args[0].value)))
			out := make([]types.Data, cnt, allocator)
			for idx in 0 ..< cnt {
				out[idx] = args[1]
			}
			push(vm, make_array_from_slice(vm, out) if is_arr else make_list_from_slice(vm, out))
			return false
		}
		if arity == 2 && method_name == "range" {
			lo := utils.to_int(args[0].value)
			hi := utils.to_int(args[1].value)
			cnt := max(i64(0), hi - lo)
			out := make([]types.Data, int(cnt), allocator)
			for idx in 0 ..< int(cnt) {
				out[idx] = types.data(lo + i64(idx), nil)
			}
			push(vm, make_array_from_slice(vm, out) if is_arr else make_list_from_slice(vm, out))
			return false
		}
	}

	fmt.eprintfln("Unknown %s method: %s/%d", tag, method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// Instance Dispatch for Map, Set, and ArrayBuffer + Extra Seq Combinators
// ============================================================================

eval_map_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	m: ^heap.Map,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "size", "length":
		return types.data(i64(m.live_count), nil), true
	case "isEmpty":
		return types.data(m.live_count == 0, nil), true
	case "nonEmpty":
		return types.data(m.live_count > 0, nil), true
	case "keys":
		out := make([dynamic]types.Data, 0, m.live_count, allocator)
		for e in m.entries {
			if e.active do append(&out, e.key)
		}
		return make_list_from_slice(vm, out[:]), true
	case "values":
		out := make([dynamic]types.Data, 0, m.live_count, allocator)
		for e in m.entries {
			if e.active do append(&out, e.value)
		}
		return make_list_from_slice(vm, out[:]), true
	case "entries", "toList":
		out := make([dynamic]types.Data, 0, m.live_count, allocator)
		for e in m.entries {
			if e.active do append(&out, alloc_tuple2(vm, e.key, e.value))
		}
		return make_list_from_slice(vm, out[:]), true
	case "toMap":
		if !m.is_mutable do return receiver, true
		_, r := clone_map_obj(vm, m, false)
		return r, true
	case "toMutableMap":
		_, r := clone_map_obj(vm, m, true)
		return r, true
	case "toString":
		return types.Data{kind = string, value = format_map(vm, m, allocator)}, true
	}
	return types.Data{}, false
}

handle_map_invoke_method :: proc(
	vm: ^VM,
	receiver: types.Data,
	m: ^heap.Map,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	args := args_buf[:arity] if arity <= len(args_buf) else make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator)

	if arity == 0 {
		if method_name == "clear" {
			assert_msg(m.is_mutable, "Map.clear requires MutableMap", vm, allocator)
			clear(&m.buckets)
			clear(&m.entries)
			m.live_count = 0
			push(vm, types.data(nil, nil))
			return false
		}
		if prop_val, ok_p := eval_map_property(vm, receiver, m, method_name, allocator); ok_p {
			push(vm, prop_val)
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "apply":
			v, found := map_get_opt(vm, m, args[0])
			if !found {
				if comptime_abort(vm, "Map key not found") do return false
				assert_msg(false, "Map key not found", vm, allocator)
			}
			push(vm, v)
			return false
		case "get":
			v, found := map_get_opt(vm, m, args[0])
			push(vm, alloc_some_variant(vm, v) if found else alloc_none_variant(vm))
			return false
		case "contains":
			_, found := map_get_opt(vm, m, args[0])
			push(vm, types.data(found, nil))
			return false
		case "removed":
			cloned, r := clone_map_obj(vm, m, false)
			_, _ = map_remove_internal(vm, cloned, args[0])
			push(vm, r)
			return false
		case "remove":
			assert_msg(m.is_mutable, "Map.remove requires MutableMap (use .removed on immutable Map)", vm, allocator)
			old, existed := map_remove_internal(vm, m, args[0])
			push(vm, alloc_some_variant(vm, old) if existed else alloc_none_variant(vm))
			return false
		case "concat", "merge":
			assert_msg(args[0].kind == types.ref, "Map.merge expects Map", vm, allocator)
			other, is_m := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Map)
			assert_msg(is_m, "Map.merge expects Map", vm, allocator)
			cloned, r := clone_map_obj(vm, m, false)
			for e in other.entries {
				if e.active {
					_, _ = map_put_internal(vm, cloned, e.key, e.value)
				}
			}
			push(vm, r)
			return false
		case "mapValues":
			snap := make([dynamic]heap.MapEntry, 0, m.live_count, allocator)
			for e in m.entries {
				if e.active do append(&snap, e)
			}
			out_m, out_r := alloc_map_obj(vm, m.is_mutable)
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			gc_push_root(vm, out_r)
			call_arg := [1]types.Data{}
			for e in snap {
				call_arg[0] = e.value
				nv, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return false
				_, _ = map_put_internal(vm, out_m, e.key, nv)
			}
			push(vm, out_r)
			return false
		case "map":
			snap := make([dynamic]heap.MapEntry, 0, m.live_count, allocator)
			for e in m.entries {
				if e.active do append(&snap, e)
			}
			out_m, out_r := alloc_map_obj(vm, m.is_mutable)
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			gc_push_root(vm, out_r)
			call_arg := [1]types.Data{}
			for e in snap {
				call_arg[0] = alloc_tuple2(vm, e.key, e.value)
				pair, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return false
				nk, nv := extract_tuple2(vm, pair, allocator)
				_, _ = map_put_internal(vm, out_m, nk, nv)
			}
			push(vm, out_r)
			return false
		case "filter":
			snap := make([dynamic]heap.MapEntry, 0, m.live_count, allocator)
			for e in m.entries {
				if e.active do append(&snap, e)
			}
			out_m, out_r := alloc_map_obj(vm, m.is_mutable)
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			gc_push_root(vm, out_r)
			call_arg := [1]types.Data{}
			for e in snap {
				call_arg[0] = alloc_tuple2(vm, e.key, e.value)
				keep, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return false
				if utils.to_bool(keep.value) {
					_, _ = map_put_internal(vm, out_m, e.key, e.value)
				}
			}
			push(vm, out_r)
			return false
		case "foreach":
			snap := make([dynamic]heap.MapEntry, 0, m.live_count, allocator)
			for e in m.entries {
				if e.active do append(&snap, e)
			}
			call_arg := [1]types.Data{}
			for e in snap {
				call_arg[0] = alloc_tuple2(vm, e.key, e.value)
				_, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return false
			}
			push(vm, types.data(nil, nil))
			return false
		}
	}

	if arity == 2 {
		switch method_name {
		case "getOrElse":
			v, found := map_get_opt(vm, m, args[0])
			push(vm, v if found else args[1])
			return false
		case "updated":
			cloned, r := clone_map_obj(vm, m, false)
			_, _ = map_put_internal(vm, cloned, args[0], args[1])
			push(vm, r)
			return false
		case "put":
			assert_msg(m.is_mutable, "Map.put requires MutableMap (use .updated on immutable Map)", vm, allocator)
			old, existed := map_put_internal(vm, m, args[0], args[1])
			push(vm, alloc_some_variant(vm, old) if existed else alloc_none_variant(vm))
			return false
		case "getOrUpdate":
			assert_msg(m.is_mutable, "Map.getOrUpdate requires MutableMap", vm, allocator)
			if existing, found := map_get_opt(vm, m, args[0]); found {
				push(vm, existing)
				return false
			}
			empty_args := [0]types.Data{}
			computed, ok_c := eval_callable_sync(vm, args[1], empty_args[:], allocator)
			if !ok_c do return false
			_, _ = map_put_internal(vm, m, args[0], computed)
			push(vm, computed)
			return false
		}
	}

	fmt.eprintfln("Unknown Map method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

eval_set_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	s: ^heap.Set,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "size", "length":
		return types.data(i64(s.live_count), nil), true
	case "isEmpty":
		return types.data(s.live_count == 0, nil), true
	case "nonEmpty":
		return types.data(s.live_count > 0, nil), true
	case "toList":
		out := make([dynamic]types.Data, 0, s.live_count, allocator)
		for e in s.elems {
			if e.active do append(&out, e.elem)
		}
		return make_list_from_slice(vm, out[:]), true
	case "toArray":
		out := make([dynamic]types.Data, 0, s.live_count, allocator)
		for e in s.elems {
			if e.active do append(&out, e.elem)
		}
		return make_array_from_slice(vm, out[:]), true
	case "toSet":
		if !s.is_mutable do return receiver, true
		_, r := clone_set_obj(vm, s, false)
		return r, true
	case "toMutableSet":
		_, r := clone_set_obj(vm, s, true)
		return r, true
	case "toString":
		return types.Data{kind = string, value = format_set(vm, s, allocator)}, true
	}
	return types.Data{}, false
}

handle_set_invoke_method :: proc(
	vm: ^VM,
	receiver: types.Data,
	s: ^heap.Set,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	args := args_buf[:arity] if arity <= len(args_buf) else make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator)

	if arity == 0 {
		if method_name == "clear" {
			assert_msg(s.is_mutable, "Set.clear requires MutableSet", vm, allocator)
			clear(&s.buckets)
			clear(&s.elems)
			s.live_count = 0
			push(vm, types.data(nil, nil))
			return false
		}
		if prop_val, ok_p := eval_set_property(vm, receiver, s, method_name, allocator); ok_p {
			push(vm, prop_val)
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "contains", "apply":
			push(vm, types.data(set_contains(vm, s, args[0]), nil))
			return false
		case "incl":
			cloned, r := clone_set_obj(vm, s, false)
			_ = set_add_internal(vm, cloned, args[0])
			push(vm, r)
			return false
		case "excl":
			cloned, r := clone_set_obj(vm, s, false)
			_ = set_remove_internal(vm, cloned, args[0])
			push(vm, r)
			return false
		case "add":
			assert_msg(s.is_mutable, "Set.add requires MutableSet (use .incl on immutable Set)", vm, allocator)
			push(vm, types.data(set_add_internal(vm, s, args[0]), nil))
			return false
		case "remove":
			assert_msg(s.is_mutable, "Set.remove requires MutableSet (use .excl on immutable Set)", vm, allocator)
			push(vm, types.data(set_remove_internal(vm, s, args[0]), nil))
			return false
		case "union", "concat":
			assert_msg(args[0].kind == types.ref, "Set.union expects Set", vm, allocator)
			other, is_s := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Set)
			assert_msg(is_s, "Set.union expects Set", vm, allocator)
			cloned, r := clone_set_obj(vm, s, false)
			for e in other.elems {
				if e.active do _ = set_add_internal(vm, cloned, e.elem)
			}
			push(vm, r)
			return false
		case "intersect":
			assert_msg(args[0].kind == types.ref, "Set.intersect expects Set", vm, allocator)
			other, is_s := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Set)
			assert_msg(is_s, "Set.intersect expects Set", vm, allocator)
			out_s, out_r := alloc_set_obj(vm, false)
			for e in s.elems {
				if e.active && set_contains(vm, other, e.elem) {
					_ = set_add_internal(vm, out_s, e.elem)
				}
			}
			push(vm, out_r)
			return false
		case "diff":
			assert_msg(args[0].kind == types.ref, "Set.diff expects Set", vm, allocator)
			other, is_s := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Set)
			assert_msg(is_s, "Set.diff expects Set", vm, allocator)
			out_s, out_r := alloc_set_obj(vm, false)
			for e in s.elems {
				if e.active && !set_contains(vm, other, e.elem) {
					_ = set_add_internal(vm, out_s, e.elem)
				}
			}
			push(vm, out_r)
			return false
		case "subsetOf", "isSubsetOf":
			assert_msg(args[0].kind == types.ref, "Set.subsetOf expects Set", vm, allocator)
			other, is_s := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Set)
			assert_msg(is_s, "Set.subsetOf expects Set", vm, allocator)
			ok_sub := true
			for e in s.elems {
				if e.active && !set_contains(vm, other, e.elem) {
					ok_sub = false
					break
				}
			}
			push(vm, types.data(ok_sub, nil))
			return false
		case "map":
			snap := make([dynamic]types.Data, 0, s.live_count, allocator)
			for e in s.elems {
				if e.active do append(&snap, e.elem)
			}
			out_s, out_r := alloc_set_obj(vm, s.is_mutable)
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			gc_push_root(vm, out_r)
			call_arg := [1]types.Data{}
			for el in snap {
				call_arg[0] = el
				mapped, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return false
				_ = set_add_internal(vm, out_s, mapped)
			}
			push(vm, out_r)
			return false
		case "filter":
			snap := make([dynamic]types.Data, 0, s.live_count, allocator)
			for e in s.elems {
				if e.active do append(&snap, e.elem)
			}
			out_s, out_r := alloc_set_obj(vm, s.is_mutable)
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			gc_push_root(vm, out_r)
			call_arg := [1]types.Data{}
			for el in snap {
				call_arg[0] = el
				keep, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return false
				if utils.to_bool(keep.value) {
					_ = set_add_internal(vm, out_s, el)
				}
			}
			push(vm, out_r)
			return false
		case "foreach":
			snap := make([dynamic]types.Data, 0, s.live_count, allocator)
			for e in s.elems {
				if e.active do append(&snap, e.elem)
			}
			call_arg := [1]types.Data{}
			for el in snap {
				call_arg[0] = el
				_, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return false
			}
			push(vm, types.data(nil, nil))
			return false
		}
	}

	fmt.eprintfln("Unknown Set method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

