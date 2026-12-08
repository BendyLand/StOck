package vm

import "base:builtin"
import "core:fmt"
import "core:mem"
import "core:strings"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Unified Sequence Operations (`List`, `Array`, `ArrayBuffer`) & Stable Sort
// ============================================================================

SeqKind :: enum {
	List,
	Array,
	ArrayBuffer,
}

make_list_from_slice :: proc(vm: ^VM, elems: []types.Data) -> types.Data {
	lst := new(heap.List)
	lst^ = make(heap.List, len(elems))
	for el, idx in elems {
		lst[idx] = el
	}
	id := alloc_heap_obj(vm, lst)
	return types.data(types.ref(id), nil)
}

make_array_from_slice :: proc(vm: ^VM, elems: []types.Data) -> types.Data {
	arr := new(heap.Array)
	arr^ = make(heap.Array, len(elems))
	for el, idx in elems {
		arr[idx] = el
	}
	id := alloc_heap_obj(vm, arr)
	return types.data(types.ref(id), nil)
}


make_array_buffer_from_slice :: proc(vm: ^VM, elems: []types.Data) -> types.Data {
	ab := new(heap.ArrayBuffer)
	ab.elems = make([dynamic]types.Data, len(elems))
	if len(elems) > 0 {
		copy(ab.elems[:], elems)
	}
	id := alloc_heap_obj(vm, ab)
	return types.data(types.ref(id), nil)
}


wrap_seq_slice :: proc(vm: ^VM, elems: []types.Data, kind: SeqKind) -> types.Data {
	switch kind {
	case .List:
		return make_list_from_slice(vm, elems)
	case .Array:
		return make_array_from_slice(vm, elems)
	case .ArrayBuffer:
		return make_array_buffer_from_slice(vm, elems)
	}
	return make_list_from_slice(vm, elems)
}


extract_seq_slice :: proc(vm: ^VM, d: types.Data, allocator: mem.Allocator) -> []types.Data {
	assert_msg(d.kind == types.ref, "Expected List or Array", vm, allocator)
	obj, exists := heap_lookup(vm, i64(d.value.(types.ref)))
	assert_msg(exists, "Invalid sequence heap reference", vm, allocator)
	#partial switch x in obj {
	case ^heap.List:
		return x[:]
	case ^heap.Array:
		return x[:]
	case ^heap.ArrayBuffer:
		return x.elems[:]
	case ^heap.Deque:
		return deque_to_slice(x, allocator)
	}
	assert_msg(false, "Expected List or Array argument", vm, allocator)
	return nil
}



handle_seq_property :: proc(vm: ^VM, elems: []types.Data, kind: SeqKind, member: string) -> (types.Data, bool) {
	n := len(elems)
	switch member {
	case "length", "size":
		return types.data(i64(n), nil), true
	case "isEmpty":
		return types.data(n == 0, nil), true
	case "nonEmpty":
		return types.data(n > 0, nil), true
	case "head":
		if n == 0 {
			fmt.eprintln("head on empty sequence")
			vm_fatal_exit(vm)
		}
		return elems[0], true
	case "last":
		if n == 0 {
			fmt.eprintln("last on empty sequence")
			vm_fatal_exit(vm)
		}
		return elems[n - 1], true
	case "tail":
		if n == 0 {
			fmt.eprintln("tail on empty sequence")
			vm_fatal_exit(vm)
		}
		return wrap_seq_slice(vm, elems[1:], kind), true
	case "reverse":
		rev := make([]types.Data, n, context.temp_allocator)
		for i in 0 ..< n {
			rev[i] = elems[n - 1 - i]
		}
		return wrap_seq_slice(vm, rev, kind), true
	case "toList":
		return make_list_from_slice(vm, elems), true
	case "toArray":
		return make_array_from_slice(vm, elems), true
	case "headOption":
		return alloc_some_variant(vm, elems[0]) if n > 0 else alloc_none_variant(vm), true
	case "lastOption":
		return alloc_some_variant(vm, elems[n - 1]) if n > 0 else alloc_none_variant(vm), true
	case "init":
		if n == 0 {
			fmt.eprintln("init on empty sequence")
			vm_fatal_exit(vm)
		}
		return wrap_seq_slice(vm, elems[:n - 1], kind), true
	}
	return types.Data{}, false
}

invoke_seq_method :: proc(
	vm: ^VM,
	elems_in: []types.Data,
	kind: SeqKind,
	method_name: string,
	arity: int,
	args: []types.Data,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	// Snapshot input slice on arena in case closure mutates or reallocates
	elems := make([]types.Data, len(elems_in), allocator)
	copy(elems, elems_in)

	if arity == 0 {
		if val, ok_p := handle_seq_property(vm, elems, kind, method_name); ok_p {
			return val, true
		}
		if method_name == "mkString" {
			b := strings.builder_make(allocator)
			for el in elems {
				fmt.sbprint(&b, format_data(vm, el, allocator))
			}
			return types.Data{kind = string, value = strings.to_string(b)}, true
		}
	}
	if arity == 1 {
		switch method_name {
		case "apply":
			idx := int(utils.to_int(args[0].value))
			assert_msg(idx >= 0 && idx < len(elems), "Sequence index out of bounds", vm, allocator)
			return elems[idx], true
		case "contains":
			for el in elems {
				if data_equals(vm, el, args[0]) {
					return types.data(true, nil), true
				}
			}
			return types.data(false, nil), true
		case "mkString":
			sep := utils.to_string(args[0].value)
			b := strings.builder_make(allocator)
			for el, idx in elems {
				if idx > 0 {
					fmt.sbprint(&b, sep)
				}
				fmt.sbprint(&b, format_data(vm, el, allocator))
			}
			return types.Data{kind = string, value = strings.to_string(b)}, true
		case "take":
			k := int(utils.to_int(args[0].value))
			if k < 0 do k = 0
			if k > len(elems) do k = len(elems)
			return wrap_seq_slice(vm, elems[:k], kind), true
		case "drop":
			k := int(utils.to_int(args[0].value))
			if k < 0 do k = 0
			if k > len(elems) do k = len(elems)
			return wrap_seq_slice(vm, elems[k:], kind), true
		case "appended":
			out := make([]types.Data, len(elems) + 1, allocator)
			copy(out, elems)
			out[len(elems)] = args[0]
			return wrap_seq_slice(vm, out, kind), true
		case "prepended":
			out := make([]types.Data, len(elems) + 1, allocator)
			out[0] = args[0]
			copy(out[1:], elems)
			return wrap_seq_slice(vm, out, kind), true
		case "map":
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			out := make([]types.Data, len(elems), allocator)
			call_arg := [1]types.Data{}
			for el, idx in elems {
				call_arg[0] = el
				mapped, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
				out[idx] = mapped
				gc_push_root(vm, mapped)
			}
			return wrap_seq_slice(vm, out, kind), true
		case "flatMap":
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			out := make([dynamic]types.Data, 0, len(elems), allocator)
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				sub_val, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
				if is_opt, is_some, payload := inspect_option_data(vm, sub_val); is_opt {
					if is_some {
						append(&out, payload)
						gc_push_root(vm, payload)
					}
				} else if sub_val.kind == types.ref {
					if sobj, ex := heap_lookup(vm, i64(sub_val.value.(types.ref))); ex {
						#partial switch sx in sobj {
						case ^heap.List:
							for item in sx {
								append(&out, item)
								gc_push_root(vm, item)
							}
						case ^heap.Array:
							for item in sx {
								append(&out, item)
								gc_push_root(vm, item)
							}
						}
					}
				}
			}
			return wrap_seq_slice(vm, out[:], kind), true
		case "filter":
			out := make([dynamic]types.Data, 0, len(elems), allocator)
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				keep, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
				if utils.to_bool(keep.value) {
					append(&out, el)
				}
			}
			return wrap_seq_slice(vm, out[:], kind), true
		case "foreach":
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				_, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
			}
			return types.data(nil, nil), true
		case "reduce":
			assert_msg(len(elems) > 0, "reduce on empty sequence", vm, allocator)
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			acc := elems[0]
			gc_push_root(vm, acc)
			call_args := [2]types.Data{}
			for i in 1 ..< len(elems) {
				call_args[0] = acc
				call_args[1] = elems[i]
				next_acc, ok := eval_callable_sync(vm, args[0], call_args[:], allocator)
				if !ok do return types.Data{}, false
				acc = next_acc
				gc_restore_roots(vm, rm)
				gc_push_root(vm, acc)
			}
			return acc, true
		case "exists":
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				matched, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
				if utils.to_bool(matched.value) {
					return types.data(true, nil), true
				}
			}
			return types.data(false, nil), true
		case "forall":
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				matched, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
				if !utils.to_bool(matched.value) {
					return types.data(false, nil), true
				}
			}
			return types.data(true, nil), true
		case "count":
			cnt: i64 = 0
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				matched, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
				if utils.to_bool(matched.value) {
					cnt += 1
				}
			}
			return types.data(cnt, nil), true
		case "find":
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				matched, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
				if utils.to_bool(matched.value) {
					return alloc_some_variant(vm, el), true
				}
			}
			return alloc_none_variant(vm), true
		}
	}
	if arity == 2 {
		switch method_name {
		case "fold", "foldLeft":
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			acc := args[0]
			gc_push_root(vm, acc)
			call_args := [2]types.Data{}
			for el in elems {
				call_args[0] = acc
				call_args[1] = el
				next_acc, ok := eval_callable_sync(vm, args[1], call_args[:], allocator)
				if !ok do return types.Data{}, false
				acc = next_acc
				gc_restore_roots(vm, rm)
				gc_push_root(vm, acc)
			}
			return acc, true
		case "foldRight":
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			acc := args[0]
			gc_push_root(vm, acc)
			call_args := [2]types.Data{}
			for i := len(elems) - 1; i >= 0; i -= 1 {
				call_args[0] = elems[i]
				call_args[1] = acc
				next_acc, ok := eval_callable_sync(vm, args[1], call_args[:], allocator)
				if !ok do return types.Data{}, false
				acc = next_acc
				gc_restore_roots(vm, rm)
				gc_push_root(vm, acc)
			}
			return acc, true
		}
	}
	return invoke_extra_seq_method(vm, elems, kind, method_name, arity, args, allocator)
}

invoke_extra_seq_method :: proc(
	vm: ^VM,
	elems: []types.Data,
	kind: SeqKind,
	method_name: string,
	arity: int,
	args: []types.Data,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	if arity == 0 {
		switch method_name {
		case "toArrayBuffer":
			return make_array_buffer_from_slice(vm, elems), true
		case "toDeque":
			dq, r := alloc_deque_obj(vm, len(elems))
			for el in elems do deque_push_back(dq, el)
			return r, true
		case "toSet":
			s, r := alloc_set_obj(vm, false)
			for el in elems do _ = set_add_internal(vm, s, el)
			return r, true
		case "toMap":
			m, r := alloc_map_obj(vm, false)
			for el in elems {
				k, v := extract_tuple2(vm, el, allocator)
				_, _ = map_put_internal(vm, m, k, v)
			}
			return r, true
		case "zipWithIndex":
			out := make([]types.Data, len(elems), allocator)
			for el, idx in elems {
				out[idx] = alloc_tuple2(vm, el, types.data(i64(idx), nil))
			}
			return wrap_seq_slice(vm, out, kind), true
		case "distinct":
			seen, _ := alloc_set_obj(vm, true)
			out := make([dynamic]types.Data, 0, len(elems), allocator)
			for el in elems {
				if set_add_internal(vm, seen, el) {
					append(&out, el)
				}
			}
			return wrap_seq_slice(vm, out[:], kind), true
		case "flatten":
			out := make([dynamic]types.Data, 0, len(elems), allocator)
			for el in elems {
				if is_opt, is_some, payload := inspect_option_data(vm, el); is_opt {
					if is_some {
						append(&out, payload)
					}
				} else if el.kind == types.ref {
					if sobj, ex := heap_lookup(vm, i64(el.value.(types.ref))); ex {
						#partial switch sx in sobj {
						case ^heap.List:
							for item in sx do append(&out, item)
						case ^heap.Array:
							for item in sx do append(&out, item)
						case ^heap.ArrayBuffer:
							for item in sx.elems do append(&out, item)
						case ^heap.Deque:
							for di in 0 ..< sx.count do append(&out, deque_get(sx, di))
						}
					}
				}
			}
			return wrap_seq_slice(vm, out[:], kind), true
		case "sorted":
			ctx := SortCtx{vm = vm, allocator = allocator, elems = elems}
			perm := stable_sort_indices(&ctx)
			return wrap_seq_slice(vm, permute_elems(elems, perm, allocator), kind), true
		case "min", "max":
			if len(elems) == 0 {
				fmt.eprintfln("%s on empty sequence", method_name)
				vm_fatal_exit(vm)
			}
			best := elems[0]
			for i in 1 ..< len(elems) {
				c := compare_data_natural(vm, elems[i], best, allocator)
				if (method_name == "min" && c < 0) || (method_name == "max" && c > 0) do best = elems[i]
			}
			return best, true
		case "sum":
			if len(elems) == 0 {
				return types.data(i64(0), nil), true
			}
			has_float := false
			for el in elems {
				if el.kind == f64 do has_float = true
			}
			if has_float {
				acc: f64 = 0.0
				for el in elems do acc += to_math_f64(el)
				return types.data(acc, nil), true
			}
			acc_i: i64 = 0
			for el in elems do acc_i += utils.to_int(el.value)
			return types.data(acc_i, nil), true
		case "minOpt":
			if len(elems) == 0 do return alloc_none_variant(vm), true
			best := elems[0]
			for i in 1 ..< len(elems) {
				if compare_data_natural(vm, elems[i], best, allocator) < 0 {
					best = elems[i]
				}
			}
			return alloc_some_variant(vm, best), true
		case "maxOpt":
			if len(elems) == 0 do return alloc_none_variant(vm), true
			best := elems[0]
			for i in 1 ..< len(elems) {
				if compare_data_natural(vm, elems[i], best, allocator) > 0 {
					best = elems[i]
				}
			}
			return alloc_some_variant(vm, best), true
		}
	}

	if arity == 1 {
		switch method_name {
		case "concat":
			rhs := extract_seq_slice(vm, args[0], allocator)
			out := make([]types.Data, len(elems) + len(rhs), allocator)
			copy(out[:len(elems)], elems)
			copy(out[len(elems):], rhs)
			return wrap_seq_slice(vm, out, kind), true
		case "indexOf":
			for el, idx in elems {
				if data_equals(vm, el, args[0]) {
					return types.data(i64(idx), nil), true
				}
			}
			return types.data(i64(-1), nil), true
		case "takeWhile":
			out := make([dynamic]types.Data, 0, len(elems), allocator)
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				keep, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return types.Data{}, false
				if !utils.to_bool(keep.value) do break
				append(&out, el)
			}
			return wrap_seq_slice(vm, out[:], kind), true
		case "dropWhile":
			drop_idx := 0
			call_arg := [1]types.Data{}
			for el, idx in elems {
				call_arg[0] = el
				keep, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return types.Data{}, false
				if !utils.to_bool(keep.value) {
					drop_idx = idx
					return wrap_seq_slice(vm, elems[drop_idx:], kind), true
				}
			}
			return wrap_seq_slice(vm, nil, kind), true
		case "zip":
			rhs := extract_seq_slice(vm, args[0], allocator)
			n := min(len(elems), len(rhs))
			out := make([]types.Data, n, allocator)
			for idx in 0 ..< n {
				out[idx] = alloc_tuple2(vm, elems[idx], rhs[idx])
			}
			return wrap_seq_slice(vm, out, kind), true
		case "partition":
			yes := make([dynamic]types.Data, 0, len(elems), allocator)
			no := make([dynamic]types.Data, 0, len(elems), allocator)
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				keep, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return types.Data{}, false
				if utils.to_bool(keep.value) {
					append(&yes, el)
				} else {
					append(&no, el)
				}
			}
			return alloc_tuple2(vm, wrap_seq_slice(vm, yes[:], kind), wrap_seq_slice(vm, no[:], kind)), true
		case "groupBy":
			groups_m, groups_r := alloc_map_obj(vm, false)
			buckets_tmp := make([dynamic][dynamic]types.Data, 0, allocator)
			key_to_bidx, key_to_bidx_r := alloc_map_obj(vm, true)
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			gc_push_root(vm, groups_r)
			gc_push_root(vm, key_to_bidx_r)
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				k, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return types.Data{}, false
				if bidx_d, found := map_get_opt(vm, key_to_bidx, k); found {
					bi := int(bidx_d.value.(i64))
					append(&buckets_tmp[bi], el)
				} else {
					bi := len(buckets_tmp)
					new_b := make([dynamic]types.Data, 1, allocator)
					new_b[0] = el
					append(&buckets_tmp, new_b)
					_, _ = map_put_internal(vm, key_to_bidx, k, types.data(i64(bi), nil))
				}
			}
			for e in key_to_bidx.entries {
				if e.active {
					bi := int(e.value.value.(i64))
					_, _ = map_put_internal(vm, groups_m, e.key, make_list_from_slice(vm, buckets_tmp[bi][:]))
				}
			}
			return groups_r, true
		case "sortBy", "minBy", "maxBy":
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			keys := make([]types.Data, len(elems), allocator)
			call_arg := [1]types.Data{}
			for el, idx in elems {
				call_arg[0] = el
				kv, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return types.Data{}, false
				keys[idx] = kv
				gc_push_root(vm, kv)
			}
			if method_name != "sortBy" {
				if len(elems) == 0 {
					fmt.eprintfln("%s on empty sequence", method_name)
					vm_fatal_exit(vm)
				}
				best := 0
				for i in 1 ..< len(elems) {
					c := compare_data_natural(vm, keys[i], keys[best], allocator)
					if (method_name == "minBy" && c < 0) || (method_name == "maxBy" && c > 0) do best = i
				}
				return elems[best], true
			}
			ctx := SortCtx{vm = vm, allocator = allocator, elems = elems, keys = keys}
			perm := stable_sort_indices(&ctx)
			return wrap_seq_slice(vm, permute_elems(elems, perm, allocator), kind), true
		case "sortWith":
			ctx := SortCtx{vm = vm, allocator = allocator, elems = elems, less_fn = args[0], use_fn = true}
			perm := stable_sort_indices(&ctx)
			if ctx.failed do return types.Data{}, false
			return wrap_seq_slice(vm, permute_elems(elems, perm, allocator), kind), true
		case "takeRight":
			n := clamp(int(utils.to_int(args[0].value)), 0, len(elems))
			return wrap_seq_slice(vm, elems[len(elems) - n:], kind), true
		case "dropRight":
			n := clamp(int(utils.to_int(args[0].value)), 0, len(elems))
			return wrap_seq_slice(vm, elems[:len(elems) - n], kind), true
		}
	}

	if arity == 2 && method_name == "slice" {
		from_i := max(0, int(utils.to_int(args[0].value)))
		until_i := min(len(elems), int(utils.to_int(args[1].value)))
		if until_i < from_i do until_i = from_i
		if from_i > len(elems) do from_i = len(elems)
		return wrap_seq_slice(vm, elems[from_i:until_i], kind), true
	}

	if arity == 3 && method_name == "mkString" {
		prefix := utils.to_string(args[0].value)
		sep := utils.to_string(args[1].value)
		suffix := utils.to_string(args[2].value)
		b := strings.builder_make(allocator)
		fmt.sbprint(&b, prefix)
		for el, idx in elems {
			if idx > 0 do fmt.sbprint(&b, sep)
			fmt.sbprint(&b, format_data(vm, el, allocator))
		}
		fmt.sbprint(&b, suffix)
		return types.Data{kind = string, value = strings.to_string(b)}, true
	}

	return types.Data{}, false
}



handle_array_buffer_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	ab: ^heap.ArrayBuffer,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		switch method_name {
		case "clear":
			clear(&ab.elems)
			push(vm, types.data(nil, nil))
			return false
		case "pop":
			if len(ab.elems) == 0 {
				push(vm, alloc_none_variant(vm))
			} else {
				v := builtin.pop(&ab.elems)
				push(vm, alloc_some_variant(vm, v))
			}
			return false
		case "toString":
			push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "append", "push", "addOne":
			append(&ab.elems, args[0])
			push(vm, types.data(nil, nil))
			return false
		case "prepend", "pushFront":
			inject_at(&ab.elems, 0, args[0])
			push(vm, types.data(nil, nil))
			return false
		case "appendAll":
			rhs := extract_seq_slice(vm, args[0], allocator)
			if len(rhs) > 0 {
				snap := make([]types.Data, len(rhs), allocator)
				copy(snap, rhs)
				append(&ab.elems, ..snap)
			}
			push(vm, types.data(nil, nil))
			return false
		case "removeAt", "remove":
			idx := int(utils.to_int(args[0].value))
			assert_msg(idx >= 0 && idx < len(ab.elems), "ArrayBuffer.removeAt out of bounds", vm, allocator)
			removed := ab.elems[idx]
			ordered_remove(&ab.elems, idx)
			push(vm, removed)
			return false
		}
	}

	if arity == 2 && method_name == "insert" {
		idx := int(utils.to_int(args[0].value))
		assert_msg(idx >= 0 && idx <= len(ab.elems), "ArrayBuffer.insert out of bounds", vm, allocator)
		inject_at(&ab.elems, idx, args[1])
		push(vm, types.data(nil, nil))
		return false
	}

	if jumped_h, ok_h := try_start_seq_hoc(vm, ab.elems[:], .ArrayBuffer, method_name, arity, args, allocator); ok_h {
		return jumped_h
	}
	if res, ok_s := invoke_seq_method(vm, ab.elems[:], .ArrayBuffer, method_name, arity, args, allocator); ok_s {
		push(vm, res)
		return false
	}
	if vm.comptime_aborted || vm.test_failed do return false

	fmt.eprintfln("Unknown ArrayBuffer method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// Stable O(n log n) merge sort shared by `sorted`, `sortBy`, and `sortWith`
// ============================================================================

SortCtx :: struct {
	vm:        ^VM,
	allocator: mem.Allocator,
	elems:     []types.Data,
	keys:      []types.Data, // `sortBy` keys (natural order); nil otherwise
	less_fn:   types.Data,   // `sortWith` comparator `(a, b) => a < b`
	use_fn:    bool,
	failed:    bool,
}

// True when element `a` must be ordered strictly before element `b`.
sort_ctx_less :: proc(ctx: ^SortCtx, a, b: int) -> bool {
	if ctx.failed do return false
	if ctx.use_fn {
		call_args := [2]types.Data{ctx.elems[a], ctx.elems[b]}
		res, ok := eval_callable_sync(ctx.vm, ctx.less_fn, call_args[:], ctx.allocator)
		if !ok {
			ctx.failed = true
			return false
		}
		return utils.to_bool(res.value)
	}
	if ctx.keys != nil {
		return compare_data_natural(ctx.vm, ctx.keys[a], ctx.keys[b], ctx.allocator) < 0
	}
	return compare_data_natural(ctx.vm, ctx.elems[a], ctx.elems[b], ctx.allocator) < 0
}

stable_sort_indices :: proc(ctx: ^SortCtx) -> []int {
	n := len(ctx.elems)
	src := make([]int, n, ctx.allocator)
	dst := make([]int, n, ctx.allocator)
	for i in 0 ..< n do src[i] = i
	for width := 1; width < n; width *= 2 {
		for lo := 0; lo < n; lo += 2 * width {
			mid := min(lo + width, n)
			hi := min(lo + 2 * width, n)
			i, j, k := lo, mid, lo
			for i < mid && j < hi {
				// Take from the right run only when strictly smaller (keeps the sort stable)
				if sort_ctx_less(ctx, src[j], src[i]) {
					dst[k] = src[j]
					j += 1
				} else {
					dst[k] = src[i]
					i += 1
				}
				k += 1
			}
			for i < mid {
				dst[k] = src[i]
				i += 1
				k += 1
			}
			for j < hi {
				dst[k] = src[j]
				j += 1
				k += 1
			}
		}
		src, dst = dst, src
		if ctx.failed do break
	}
	return src
}

permute_elems :: proc(elems: []types.Data, perm: []int, allocator: mem.Allocator) -> []types.Data {
	out := make([]types.Data, len(perm), allocator)
	for p, idx in perm do out[idx] = elems[p]
	return out
}
