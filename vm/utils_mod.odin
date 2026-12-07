package vm

import "base:builtin"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:text/regex"
import regex_vm "core:text/regex/virtual_machine"
import "core:unicode/utf8"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Module Tag Helpers (Deque, PriorityQueue, StringBuilder, Regex)
// ============================================================================

is_utils_module_tag :: proc(tag: string) -> bool {
	return tag == "Deque#Module" ||
	       tag == "PriorityQueue#Module" ||
	       tag == "StringBuilder#Module" ||
	       tag == "Regex#Module"
}

handle_utils_module_get_member :: proc(vm: ^VM, tag: string, member: string, allocator: mem.Allocator) -> bool {
	if member == "toString" {
		name := tag[:strings.index_byte(tag, '#')]
		push(vm, types.Data{kind = string, value = name})
		return false
	}
	switch tag {
	case "Deque#Module":
		if member == "empty" {
			_, r := alloc_deque_obj(vm, 0)
			push(vm, r)
			return false
		}
	case "PriorityQueue#Module":
		if member == "empty" || member == "min" {
			_, r := alloc_priority_queue_obj(vm, {}, false, false)
			push(vm, r)
			return false
		}
		if member == "max" {
			_, r := alloc_priority_queue_obj(vm, {}, false, true)
			push(vm, r)
			return false
		}
	case "StringBuilder#Module":
		if member == "empty" {
			_, r := alloc_string_builder_obj(vm, 64)
			push(vm, r)
			return false
		}
	}
	fmt.eprintfln("Unknown %s member '%s'", tag, member)
	vm_fatal_exit(vm)
}

handle_utils_module_invoke :: proc(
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

	if arity == 0 && method_name == "toString" {
		name := tag[:strings.index_byte(tag, '#')]
		push(vm, types.Data{kind = string, value = name})
		return false
	}

	switch tag {
	case "Deque#Module":
		switch method_name {
		case "empty":
			assert_msg(arity == 0, "Deque.empty takes 0 arguments", vm, allocator)
			_, r := alloc_deque_obj(vm, 0)
			push(vm, r)
			return false
		case "of", "apply":
			dq, r := alloc_deque_obj(vm, len(args))
			for a in args {
				deque_push_back(dq, a)
			}
			push(vm, r)
			return false
		case "fromSeq", "fromList":
			assert_msg(arity == 1, "Deque.fromSeq expects 1 sequence argument", vm, allocator)
			elems := extract_seq_slice(vm, args[0], allocator)
			dq, r := alloc_deque_obj(vm, len(elems))
			for el in elems {
				deque_push_back(dq, el)
			}
			push(vm, r)
			return false
		case "fill":
			assert_msg(arity == 2, "Deque.fill expects (count, value)", vm, allocator)
			cnt := max(0, int(utils.to_int(args[0].value)))
			dq, r := alloc_deque_obj(vm, cnt)
			for _ in 0 ..< cnt {
				deque_push_back(dq, args[1])
			}
			push(vm, r)
			return false
		}

	case "PriorityQueue#Module":
		switch method_name {
		case "empty":
			assert_msg(arity == 0, "PriorityQueue.empty takes 0 arguments", vm, allocator)
			_, r := alloc_priority_queue_obj(vm, {}, false, false)
			push(vm, r)
			return false
		case "of", "apply", "min":
			pq, r := alloc_priority_queue_obj(vm, {}, false, false)
			for a in args {
				if !pq_push(vm, pq, a, allocator) do return false
			}
			push(vm, r)
			return false
		case "max":
			pq, r := alloc_priority_queue_obj(vm, {}, false, true)
			for a in args {
				if !pq_push(vm, pq, a, allocator) do return false
			}
			push(vm, r)
			return false
		case "by", "withComparator":
			assert_msg(arity == 1, "PriorityQueue.withComparator expects 1 comparator function (T, T) => Int", vm, allocator)
			_, r := alloc_priority_queue_obj(vm, args[0], true, false)
			push(vm, r)
			return false
		case "fromSeq", "fromList":
			assert_msg(arity == 1, "PriorityQueue.fromSeq expects 1 sequence argument", vm, allocator)
			elems := extract_seq_slice(vm, args[0], allocator)
			pq, r := alloc_priority_queue_obj(vm, {}, false, false)
			for el in elems {
				if !pq_push(vm, pq, el, allocator) do return false
			}
			push(vm, r)
			return false
		}

	case "StringBuilder#Module":
		switch method_name {
		case "empty":
			assert_msg(arity == 0, "StringBuilder.empty takes 0 arguments", vm, allocator)
			_, r := alloc_string_builder_obj(vm, 64)
			push(vm, r)
			return false
		case "of", "apply", "new":
			if arity == 0 {
				_, r := alloc_string_builder_obj(vm, 64)
				push(vm, r)
				return false
			}
			assert_msg(arity == 1, "StringBuilder expects 0 or 1 initial argument", vm, allocator)
			s := format_data(vm, args[0], allocator)
			sb, r := alloc_string_builder_obj(vm, max(64, len(s)))
			append(&sb.buf, ..transmute([]u8)s)
			push(vm, r)
			return false
		case "withCapacity":
			assert_msg(arity == 1, "StringBuilder.withCapacity expects 1 Int argument", vm, allocator)
			cap_n := max(0, int(utils.to_int(args[0].value)))
			_, r := alloc_string_builder_obj(vm, cap_n)
			push(vm, r)
			return false
		}

	case "Regex#Module":
		switch method_name {
		case "compile":
			assert_msg(arity == 1 || arity == 2, "Regex.compile expects (pattern[, flags])", vm, allocator)
			pat := utils.to_string(args[0].value)
			fl := utils.to_string(args[1].value) if arity == 2 else ""
			re_ref, err_msg, ok_re := compile_regex_obj(vm, pat, fl, allocator)
			if !ok_re {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
				return false
			}
			push(vm, alloc_ok_variant(vm, re_ref))
			return false
		case "of", "apply", "mustCompile":
			assert_msg(arity == 1 || arity == 2, "Regex expects (pattern[, flags])", vm, allocator)
			pat := utils.to_string(args[0].value)
			fl := utils.to_string(args[1].value) if arity == 2 else ""
			re_ref, err_msg, ok_re := compile_regex_obj(vm, pat, fl, allocator)
			assert_msg(ok_re, err_msg, vm, allocator)
			push(vm, re_ref)
			return false
		case "escape":
			assert_msg(arity == 1, "Regex.escape expects 1 String argument", vm, allocator)
			raw := utils.to_string(args[0].value)
			b := strings.builder_make(allocator)
			for i in 0 ..< len(raw) {
				ch := raw[i]
				switch ch {
				case '\\', '.', '+', '*', '?', '^', '$', '(', ')', '[', ']', '{', '}', '|':
					strings.write_byte(&b, '\\')
				}
				strings.write_byte(&b, ch)
			}
			push(vm, types.Data{kind = string, value = strings.to_string(b)})
			return false
		}
	}

	fmt.eprintfln("Unknown %s method: %s/%d", tag, method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 1. Deque[T] — Ring-Buffer Double-Ended Queue
// ============================================================================

alloc_deque_obj :: proc(vm: ^VM, min_cap: int) -> (^heap.Deque, types.Data) {
	dq := new(heap.Deque)
	cap_pow2 := 0
	if min_cap > 0 {
		cap_pow2 = 8
		for cap_pow2 < min_cap {
			cap_pow2 *= 2
		}
		dq.buf = make([dynamic]types.Data, cap_pow2)
	}
	id := alloc_heap_obj(vm, dq)
	return dq, types.data(types.ref(id), nil)
}

deque_ensure_cap :: proc(dq: ^heap.Deque, needed: int) {
	old_cap := len(dq.buf)
	if old_cap >= needed {
		return
	}
	new_cap := 8 if old_cap == 0 else old_cap * 2
	for new_cap < needed {
		new_cap *= 2
	}
	new_buf := make([dynamic]types.Data, new_cap)
	if old_cap > 0 {
		for i in 0 ..< dq.count {
			new_buf[i] = dq.buf[(dq.head + i) % old_cap]
		}
		delete(dq.buf)
	}
	dq.buf = new_buf
	dq.head = 0
}

deque_get :: proc(dq: ^heap.Deque, idx: int) -> types.Data {
	return dq.buf[(dq.head + idx) % len(dq.buf)]
}

deque_set :: proc(dq: ^heap.Deque, idx: int, val: types.Data) {
	dq.buf[(dq.head + idx) % len(dq.buf)] = val
}

deque_push_back :: proc(dq: ^heap.Deque, val: types.Data) {
	deque_ensure_cap(dq, dq.count + 1)
	dq.buf[(dq.head + dq.count) % len(dq.buf)] = val
	dq.count += 1
}

deque_push_front :: proc(dq: ^heap.Deque, val: types.Data) {
	deque_ensure_cap(dq, dq.count + 1)
	cap_n := len(dq.buf)
	dq.head = (dq.head - 1 + cap_n) % cap_n
	dq.buf[dq.head] = val
	dq.count += 1
}

deque_pop_front :: proc(dq: ^heap.Deque) -> (types.Data, bool) {
	if dq.count == 0 {
		return types.Data{}, false
	}
	cap_n := len(dq.buf)
	val := dq.buf[dq.head]
	dq.buf[dq.head] = types.data(nil, nil)
	dq.head = (dq.head + 1) % cap_n
	dq.count -= 1
	return val, true
}

deque_pop_back :: proc(dq: ^heap.Deque) -> (types.Data, bool) {
	if dq.count == 0 {
		return types.Data{}, false
	}
	cap_n := len(dq.buf)
	tail_idx := (dq.head + dq.count - 1) % cap_n
	val := dq.buf[tail_idx]
	dq.buf[tail_idx] = types.data(nil, nil)
	dq.count -= 1
	return val, true
}

deque_to_slice :: proc(dq: ^heap.Deque, allocator: mem.Allocator) -> []types.Data {
	if dq.count == 0 {
		return nil
	}
	out := make([]types.Data, dq.count, allocator)
	cap_n := len(dq.buf)
	for i in 0 ..< dq.count {
		out[i] = dq.buf[(dq.head + i) % cap_n]
	}
	return out
}

deques_equal :: proc(vm: ^VM, a, b: ^heap.Deque) -> bool {
	if a.count != b.count {
		return false
	}
	for i in 0 ..< a.count {
		if !data_equals(vm, deque_get(a, i), deque_get(b, i)) {
			return false
		}
	}
	return true
}

eval_deque_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	dq: ^heap.Deque,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "size", "length":
		return types.data(i64(dq.count), nil), true
	case "isEmpty":
		return types.data(dq.count == 0, nil), true
	case "nonEmpty":
		return types.data(dq.count > 0, nil), true
	case "peekFront", "head", "front":
		assert_msg(dq.count > 0, "Deque.peekFront on empty Deque", vm, allocator)
		return deque_get(dq, 0), true
	case "peekFrontOpt", "headOption", "frontOpt":
		if dq.count == 0 do return alloc_none_variant(vm), true
		return alloc_some_variant(vm, deque_get(dq, 0)), true
	case "peekBack", "last", "back":
		assert_msg(dq.count > 0, "Deque.peekBack on empty Deque", vm, allocator)
		return deque_get(dq, dq.count - 1), true
	case "peekBackOpt", "lastOption", "backOpt":
		if dq.count == 0 do return alloc_none_variant(vm), true
		return alloc_some_variant(vm, deque_get(dq, dq.count - 1)), true
	case "toList":
		return make_list_from_slice(vm, deque_to_slice(dq, allocator)), true
	case "toArray":
		return make_array_from_slice(vm, deque_to_slice(dq, allocator)), true
	case "toArrayBuffer":
		return make_array_buffer_from_slice(vm, deque_to_slice(dq, allocator)), true
	case "reverse":
		out_dq, out_r := alloc_deque_obj(vm, dq.count)
		for i := dq.count - 1; i >= 0; i -= 1 {
			deque_push_back(out_dq, deque_get(dq, i))
		}
		return out_r, true
	case "toString":
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	return types.Data{}, false
}

handle_deque_invoke_method :: proc(
	vm: ^VM,
	receiver: types.Data,
	dq: ^heap.Deque,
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
		if prop, ok_p := eval_deque_property(vm, receiver, dq, method_name, allocator); ok_p {
			push(vm, prop)
			return false
		}
		switch method_name {
		case "popFront", "removeFirst":
			v, ok := deque_pop_front(dq)
			assert_msg(ok, "Deque.popFront on empty Deque", vm, allocator)
			push(vm, v)
			return false
		case "popFrontOpt":
			if v, ok := deque_pop_front(dq); ok {
				push(vm, alloc_some_variant(vm, v))
			} else {
				push(vm, alloc_none_variant(vm))
			}
			return false
		case "popBack", "removeLast":
			v, ok := deque_pop_back(dq)
			assert_msg(ok, "Deque.popBack on empty Deque", vm, allocator)
			push(vm, v)
			return false
		case "popBackOpt":
			if v, ok := deque_pop_back(dq); ok {
				push(vm, alloc_some_variant(vm, v))
			} else {
				push(vm, alloc_none_variant(vm))
			}
			return false
		case "clear":
			for i in 0 ..< len(dq.buf) {
				dq.buf[i] = types.data(nil, nil)
			}
			dq.head = 0
			dq.count = 0
			push(vm, types.data(nil, nil))
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "pushFront", "prepend", "addFirst":
			deque_push_front(dq, args[0])
			push(vm, receiver)
			return false
		case "pushBack", "append", "push", "addLast":
			deque_push_back(dq, args[0])
			push(vm, receiver)
			return false
		case "apply", "get":
			idx := int(utils.to_int(args[0].value))
			assert_msg(idx >= 0 && idx < dq.count, "Deque index out of bounds", vm, allocator)
			push(vm, deque_get(dq, idx))
			return false
		case "rotate":
			if dq.count > 1 {
				steps := int(utils.to_int(args[0].value)) % dq.count
				if steps < 0 {
					steps += dq.count
				}
				for _ in 0 ..< steps {
					if v, ok := deque_pop_front(dq); ok {
						deque_push_back(dq, v)
					}
				}
			}
			push(vm, receiver)
			return false
		}
	}

	snap := deque_to_slice(dq, allocator)
	if extra, ok_e := invoke_extra_seq_method(vm, snap, .List, method_name, arity, args, allocator); ok_e {
		push(vm, extra)
		return false
	}
	if vm.comptime_aborted || vm.test_failed do return false

	if res, ok_s := invoke_seq_method(vm, snap, false, method_name, arity, args, allocator); ok_s {
		push(vm, res)
		return false
	}
	if vm.comptime_aborted || vm.test_failed do return false

	fmt.eprintfln("Unknown Deque method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 2. PriorityQueue[T] — Binary Heap
// ============================================================================

alloc_priority_queue_obj :: proc(
	vm: ^VM,
	comparator: types.Data,
	has_comparator: bool,
	reverse_ord: bool,
) -> (^heap.PriorityQueue, types.Data) {
	pq := new(heap.PriorityQueue)
	pq.elems = make([dynamic]types.Data, 0)
	pq.comparator = comparator
	pq.has_comparator = has_comparator
	pq.reverse_ord = reverse_ord
	id := alloc_heap_obj(vm, pq)
	return pq, types.data(types.ref(id), nil)
}

pq_compare :: proc(vm: ^VM, pq: ^heap.PriorityQueue, a, b: types.Data, allocator: mem.Allocator) -> (int, bool) {
	if pq.has_comparator {
		call_args := [2]types.Data{a, b}
		res, ok_c := eval_callable_sync(vm, pq.comparator, call_args[:], allocator)
		if !ok_c do return 0, false
		return int(utils.to_int(res.value)), true
	}
	c := compare_data_natural(vm, a, b, allocator)
	if pq.reverse_ord {
		c = -c
	}
	return c, true
}

pq_sift_up :: proc(vm: ^VM, pq: ^heap.PriorityQueue, start_idx: int, allocator: mem.Allocator) -> bool {
	idx := start_idx
	for idx > 0 {
		parent := (idx - 1) / 2
		cmp, ok := pq_compare(vm, pq, pq.elems[idx], pq.elems[parent], allocator)
		if !ok do return false
		if cmp < 0 {
			pq.elems[idx], pq.elems[parent] = pq.elems[parent], pq.elems[idx]
			idx = parent
		} else {
			break
		}
	}
	return true
}

pq_sift_down :: proc(vm: ^VM, pq: ^heap.PriorityQueue, start_idx: int, allocator: mem.Allocator) -> bool {
	n := len(pq.elems)
	idx := start_idx
	for {
		left := 2 * idx + 1
		right := 2 * idx + 2
		smallest := idx

		if left < n {
			cmp_l, ok_l := pq_compare(vm, pq, pq.elems[left], pq.elems[smallest], allocator)
			if !ok_l do return false
			if cmp_l < 0 {
				smallest = left
			}
		}
		if right < n {
			cmp_r, ok_r := pq_compare(vm, pq, pq.elems[right], pq.elems[smallest], allocator)
			if !ok_r do return false
			if cmp_r < 0 {
				smallest = right
			}
		}
		if smallest == idx {
			break
		}
		pq.elems[idx], pq.elems[smallest] = pq.elems[smallest], pq.elems[idx]
		idx = smallest
	}
	return true
}

pq_push :: proc(vm: ^VM, pq: ^heap.PriorityQueue, val: types.Data, allocator: mem.Allocator) -> bool {
	append(&pq.elems, val)
	return pq_sift_up(vm, pq, len(pq.elems) - 1, allocator)
}

pq_pop :: proc(vm: ^VM, pq: ^heap.PriorityQueue, allocator: mem.Allocator) -> (types.Data, bool, bool) {
	if len(pq.elems) == 0 {
		return types.Data{}, false, true
	}
	top := pq.elems[0]
	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)
	gc_push_root(vm, top)
	last := builtin.pop(&pq.elems)
	if len(pq.elems) > 0 {
		pq.elems[0] = last
		if !pq_sift_down(vm, pq, 0, allocator) {
			return types.Data{}, false, false
		}
	}
	return top, true, true
}

pq_snapshot_sorted :: proc(vm: ^VM, pq: ^heap.PriorityQueue, allocator: mem.Allocator) -> ([]types.Data, bool) {
	if len(pq.elems) == 0 {
		return nil, true
	}
	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)
	if pq.has_comparator {
		gc_push_root(vm, pq.comparator)
	}
	gc_push_roots(vm, pq.elems[:])

	tmp_pq := heap.PriorityQueue{
		elems          = make([dynamic]types.Data, len(pq.elems), allocator),
		comparator     = pq.comparator,
		has_comparator = pq.has_comparator,
		reverse_ord    = pq.reverse_ord,
	}
	copy(tmp_pq.elems[:], pq.elems[:])

	out := make([]types.Data, len(pq.elems), allocator)
	for i in 0 ..< len(out) {
		val, _, ok := pq_pop(vm, &tmp_pq, allocator)
		if !ok do return nil, false
		out[i] = val
	}
	return out, true
}

eval_priority_queue_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	pq: ^heap.PriorityQueue,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "size", "length":
		return types.data(i64(len(pq.elems)), nil), true
	case "isEmpty":
		return types.data(len(pq.elems) == 0, nil), true
	case "nonEmpty":
		return types.data(len(pq.elems) > 0, nil), true
	case "peek", "head":
		assert_msg(len(pq.elems) > 0, "PriorityQueue.peek on empty queue", vm, allocator)
		return pq.elems[0], true
	case "peekOpt", "headOption":
		if len(pq.elems) == 0 do return alloc_none_variant(vm), true
		return alloc_some_variant(vm, pq.elems[0]), true
	case "toList":
		sorted_elems, ok := pq_snapshot_sorted(vm, pq, allocator)
		if !ok do return types.Data{}, true
		return make_list_from_slice(vm, sorted_elems), true
	case "toArray":
		sorted_elems, ok := pq_snapshot_sorted(vm, pq, allocator)
		if !ok do return types.Data{}, true
		return make_array_from_slice(vm, sorted_elems), true
	case "toString":
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	return types.Data{}, false
}

handle_priority_queue_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	pq: ^heap.PriorityQueue,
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
		if prop, ok_p := eval_priority_queue_property(vm, receiver, pq, method_name, allocator); ok_p {
			if vm.comptime_aborted || vm.test_failed do return false
			push(vm, prop)
			return false
		}
		switch method_name {
		case "pop", "dequeue":
			assert_msg(len(pq.elems) > 0, "PriorityQueue.pop on empty queue", vm, allocator)
			v, _, ok := pq_pop(vm, pq, allocator)
			if !ok do return false
			push(vm, v)
			return false
		case "popOpt", "dequeueOpt":
			if len(pq.elems) == 0 {
				push(vm, alloc_none_variant(vm))
				return false
			}
			v, _, ok := pq_pop(vm, pq, allocator)
			if !ok do return false
			push(vm, alloc_some_variant(vm, v))
			return false
		case "drainToList", "dequeueAll", "popAll":
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			out := make([]types.Data, len(pq.elems), allocator)
			for i in 0 ..< len(out) {
				v, _, ok := pq_pop(vm, pq, allocator)
				if !ok do return false
				out[i] = v
				gc_push_root(vm, v)
			}
			push(vm, make_list_from_slice(vm, out))
			return false
		case "clear":
			clear(&pq.elems)
			push(vm, types.data(nil, nil))
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "push", "enqueue", "add", "offer":
			if !pq_push(vm, pq, args[0], allocator) do return false
			push(vm, receiver)
			return false
		case "pushAll", "addAll":
			elems := extract_seq_slice(vm, args[0], allocator)
			snap := make([]types.Data, len(elems), allocator)
			copy(snap, elems)
			for el in snap {
				if !pq_push(vm, pq, el, allocator) do return false
			}
			push(vm, receiver)
			return false
		}
	}

	fmt.eprintfln("Unknown PriorityQueue method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 3. StringBuilder — Mutable UTF-8 Builder
// ============================================================================

alloc_string_builder_obj :: proc(vm: ^VM, cap_hint: int) -> (^heap.StringBuilder, types.Data) {
	sb := new(heap.StringBuilder)
	sb.buf = make([dynamic]u8, 0, max(16, cap_hint))
	id := alloc_heap_obj(vm, sb)
	return sb, types.data(types.ref(id), nil)
}

eval_string_builder_property :: proc(
	vm: ^VM,
	sb: ^heap.StringBuilder,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "length", "size", "byteLength":
		return types.data(i64(len(sb.buf)), nil), true
	case "runeCount":
		return types.data(i64(utf8.rune_count_in_bytes(sb.buf[:])), nil), true
	case "isEmpty":
		return types.data(len(sb.buf) == 0, nil), true
	case "nonEmpty":
		return types.data(len(sb.buf) > 0, nil), true
	case "toBytes", "bytes":
		return make_bytes_from_slice(vm, sb.buf[:]), true
	case "toString", "result":
		return types.Data{kind = string, value = strings.clone_from_bytes(sb.buf[:], allocator)}, true
	}
	return types.Data{}, false
}

handle_string_builder_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	sb: ^heap.StringBuilder,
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
		if prop, ok_p := eval_string_builder_property(vm, sb, method_name, allocator); ok_p {
			push(vm, prop)
			return false
		}
		switch method_name {
		case "appendLine":
			append(&sb.buf, '\n')
			push(vm, receiver)
			return false
		case "clear":
			clear(&sb.buf)
			push(vm, types.data(nil, nil))
			return false
		case "reverse":
			runes := utf8.string_to_runes(string(sb.buf[:]), allocator)
			clear(&sb.buf)
			for i := len(runes) - 1; i >= 0; i -= 1 {
				enc, w := utf8.encode_rune(runes[i])
				append(&sb.buf, ..enc[:w])
			}
			push(vm, receiver)
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "append":
			s := format_data(vm, args[0], allocator)
			append(&sb.buf, ..transmute([]u8)s)
			push(vm, receiver)
			return false
		case "appendLine":
			s := format_data(vm, args[0], allocator)
			append(&sb.buf, ..transmute([]u8)s)
			append(&sb.buf, '\n')
			push(vm, receiver)
			return false
		case "appendChar":
			r := utils.to_char(args[0].value)
			enc, w := utf8.encode_rune(r)
			append(&sb.buf, ..enc[:w])
			push(vm, receiver)
			return false
		case "appendByte":
			append(&sb.buf, coerce_byte_val(args[0]))
			push(vm, receiver)
			return false
		case "appendBytes":
			assert_msg(args[0].kind == types.ref, "StringBuilder.appendBytes expects Bytes", vm, allocator)
			bobj, is_b := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Bytes)
			assert_msg(is_b, "StringBuilder.appendBytes expects Bytes", vm, allocator)
			append(&sb.buf, ..bobj[:])
			push(vm, receiver)
			return false
		}
	}

	fmt.eprintfln("Unknown StringBuilder method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 4. Regex & RegexMatch (`core:text/regex`)
// ============================================================================

parse_regex_flags :: proc(pattern: string, flags_str: string, allocator: mem.Allocator) -> (regex.Flags, string, bool) {
	flags: regex.Flags
	for r in flags_str {
		switch r {
		case 'i':
			flags += {.Case_Insensitive}
		case 'm':
			flags += {.Multiline}
		case 'x':
			flags += {.Ignore_Whitespace}
		case 'u':
			flags += {.Unicode}
		case 'n':
			// Keep group 0 capture active so start/end positions remain populated
		case:
			return {}, fmt.aprintf("Unknown regex flag '%r'", r, allocator = allocator), false
		}
	}
	for i in 0 ..< len(pattern) {
		if pattern[i] >= 0x80 {
			flags += {.Unicode}
			break
		}
	}
	return flags, "", true
}

compile_regex_obj :: proc(
	vm: ^VM,
	pattern: string,
	flags_str: string,
	allocator: mem.Allocator,
) -> (types.Data, string, bool) {
	parsed_flags, flag_err, ok_f := parse_regex_flags(pattern, flags_str, allocator)
	if !ok_f {
		return types.Data{}, flag_err, false
	}

	heap_alloc := context.allocator
	compiled, err := regex.create(pattern, parsed_flags, heap_alloc, allocator)
	if err != nil {
		msg := fmt.aprintf("Invalid regex '%s': %v", pattern, err, allocator = allocator)
		return types.Data{}, msg, false
	}

	re_obj := new(heap.Regex)
	re_obj.pattern = strings.clone(pattern, heap_alloc)
	re_obj.flags = strings.clone(flags_str, heap_alloc)
	re_obj.parsed_flags = parsed_flags
	re_obj.compiled = compiled
	re_obj.cached_it = regex.Match_Iterator {
		regex   = compiled,
		capture = regex.preallocate_capture(heap_alloc),
		temp    = context.temp_allocator,
		vm      = regex_vm.create(compiled.program, "", heap_alloc),
	}
	re_obj.cached_it.vm.class_data = compiled.class_data
	re_obj.cached_it.threads = max(1, regex_vm.opcode_count(re_obj.cached_it.vm.code) - 1)
	re_obj.has_cached_it = true

	id := alloc_heap_obj(vm, re_obj)
	return types.data(types.ref(id), nil), "", true
}

alloc_regex_match_struct :: proc(
	vm: ^VM,
	cap_res: regex.Capture,
	allocator: mem.Allocator,
) -> types.Data {
	s := new(heap.Struct)
	s.type_name = "RegexMatch"
	s.fields = make(map[string]types.Data, 8)
	s.fields["$fields"] = types.Data{kind = string, value = "matched,start,end,groups"}

	matched := ""
	start_i: i64 = 0
	end_i: i64 = 0
	if len(cap_res.groups) > 0 {
		matched = cap_res.groups[0]
		start_i = i64(cap_res.pos[0][0])
		end_i = i64(cap_res.pos[0][1])
	}

	sub_count := max(0, len(cap_res.groups) - 1)
	subs := make([]types.Data, sub_count, allocator)
	for i in 0 ..< sub_count {
		subs[i] = types.Data{kind = string, value = cap_res.groups[i + 1]}
	}

	s.has_refs = true
	s.fields["matched"] = types.Data{kind = string, value = matched}
	s.fields["start"] = types.data(start_i, nil)
	s.fields["end"] = types.data(end_i, nil)
	s.fields["groups"] = make_list_from_slice(vm, subs)

	id := alloc_heap_obj(vm, s)
	return types.data(types.ref(id), nil)
}

expand_regex_replacement :: proc(b: ^strings.Builder, repl: string, cap_res: regex.Capture) {
	i := 0
	for i < len(repl) {
		if repl[i] == '$' && i + 1 < len(repl) {
			next_c := repl[i + 1]
			if next_c == '$' {
				strings.write_byte(b, '$')
				i += 2
				continue
			}
			if next_c >= '0' && next_c <= '9' {
				gidx := int(next_c - '0')
				if gidx < len(cap_res.groups) {
					strings.write_string(b, cap_res.groups[gidx])
				}
				i += 2
				continue
			}
		}
		strings.write_byte(b, repl[i])
		i += 1
	}
}

regex_effective_flags_for_input :: proc(re: ^heap.Regex, s: string) -> regex.Flags {
	fl := re.parsed_flags
	if .Unicode not_in fl {
		for i in 0 ..< len(s) {
			if s[i] >= 0x80 {
				fl += {.Unicode}
				break
			}
		}
	}
	return fl
}

eval_regex_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	re: ^heap.Regex,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "pattern":
		return types.Data{kind = string, value = strings.clone(re.pattern, allocator)}, true
	case "flags":
		return types.Data{kind = string, value = strings.clone(re.flags, allocator)}, true
	case "toString":
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	return types.Data{}, false
}

shift_capture_offsets :: proc(cap_res: ^regex.Capture, byte_offset: int) {
	if byte_offset == 0 do return
	for i in 0 ..< len(cap_res.pos) {
		cap_res.pos[i][0] += byte_offset
		cap_res.pos[i][1] += byte_offset
	}
}

normalize_multiline_capture :: proc(re: ^heap.Regex, run_re: regex.Regular_Expression, cap_res: ^regex.Capture) {
	if .Multiline not_in run_re.flags || len(cap_res.groups) == 0 || len(cap_res.pos) == 0 {
		return
	}
	pat := strings.trim_right_space(re.pattern) if (.Ignore_Whitespace in run_re.flags) else re.pattern
	if strings.has_suffix(pat, "$") && !strings.has_suffix(pat, "\\$") && !strings.has_suffix(pat, "\n$") {
		g0 := cap_res.groups[0]
		if strings.has_suffix(g0, "\r\n") {
			cap_res.groups[0] = g0[:len(g0) - 2]
			cap_res.pos[0][1] -= 2
		} else if strings.has_suffix(g0, "\n") {
			cap_res.groups[0] = g0[:len(g0) - 1]
			cap_res.pos[0][1] -= 1
		}
	}
}

prepare_regex_iterator :: proc(it: ^regex.Match_Iterator, flags: regex.Flags, s: string) {
	it.regex.flags = flags
	it.vm.memory = s
	it.vm.next_rune = 0
	it.vm.next_rune_size = 0
	slice.zero(it.vm.busy_map[:])
	regex.reset(it)
}

clone_regex_capture :: proc(cap_res: regex.Capture, allocator: mem.Allocator) -> regex.Capture {
	pos_copy := make([][2]int, len(cap_res.pos), allocator)
	copy(pos_copy, cap_res.pos)
	grp_copy := make([]string, len(cap_res.groups), allocator)
	copy(grp_copy, cap_res.groups)
	return regex.Capture{pos = pos_copy, groups = grp_copy}
}

regex_match_once :: proc(
	re: ^heap.Regex,
	run_re: regex.Regular_Expression,
	s: string,
	allocator: mem.Allocator,
) -> (regex.Capture, bool) {
	if re.has_cached_it && !re.it_busy {
		re.it_busy = true
		defer re.it_busy = false
		prepare_regex_iterator(&re.cached_it, run_re.flags, s)
		cap_res, _, ok := regex.match_iterator(&re.cached_it)
		if !ok {
			return {}, false
		}
		return clone_regex_capture(cap_res, allocator), true
	}
	return regex.match_and_allocate_capture(run_re, s, allocator, context.temp_allocator)
}

regex_find_first_capture :: proc(
	re: ^heap.Regex,
	run_re: regex.Regular_Expression,
	s: string,
	allocator: mem.Allocator,
) -> (regex.Capture, bool) {
	if cap_res, ok := regex_match_once(re, run_re, s, allocator); ok {
		normalize_multiline_capture(re, run_re, &cap_res)
		return cap_res, true
	}
	if .Multiline in run_re.flags {
		off := 0
		for off < len(s) {
			nl := strings.index_byte(s[off:], '\n')
			if nl < 0 do break
			line_start := off + nl + 1
			if cap_res, ok := regex_match_once(re, run_re, s[line_start:], allocator); ok {
				normalize_multiline_capture(re, run_re, &cap_res)
				shift_capture_offsets(&cap_res, line_start)
				return cap_res, true
			}
			off = line_start
		}
	}
	return {}, false
}

regex_find_all_captures :: proc(
	re: ^heap.Regex,
	run_re: regex.Regular_Expression,
	s: string,
	allocator: mem.Allocator,
) -> []regex.Capture {
	out := make([dynamic]regex.Capture, 0, 8, allocator)
	if .Multiline in run_re.flags && strings.contains_rune(re.pattern, '^') {
		off := 0
		for off <= len(s) {
			if cap_res, ok := regex_match_once(re, run_re, s[off:], allocator); ok && len(cap_res.pos) > 0 {
				normalize_multiline_capture(re, run_re, &cap_res)
				shift_capture_offsets(&cap_res, off)
				append(&out, cap_res)
				next_off := cap_res.pos[0][1]
				if next_off <= off {
					next_off = off + 1
				}
				if nl := strings.index_byte(s[off:], '\n'); nl >= 0 && off + nl + 1 >= next_off {
					off = off + nl + 1
				} else if next_off <= len(s) {
					if nl2 := strings.index_byte(s[next_off - 1:], '\n'); nl2 >= 0 {
						off = (next_off - 1) + nl2 + 1
					} else {
						break
					}
				} else {
					break
				}
				continue
			}
			nl := strings.index_byte(s[off:], '\n')
			if nl < 0 do break
			off = off + nl + 1
		}
		return out[:]
	}

	if re.has_cached_it && !re.it_busy {
		re.it_busy = true
		defer re.it_busy = false
		prepare_regex_iterator(&re.cached_it, run_re.flags, s)
		for cap_res in regex.match_iterator(&re.cached_it) {
			cloned := clone_regex_capture(cap_res, allocator)
			normalize_multiline_capture(re, run_re, &cloned)
			append(&out, cloned)
		}
		return out[:]
	}

	// Re-entrant fallback using pre-compiled `run_re` without recompiling `re.pattern`
	fallback_it := regex.Match_Iterator {
		regex   = run_re,
		capture = regex.preallocate_capture(allocator),
		temp    = context.temp_allocator,
		vm      = regex_vm.create(run_re.program, s, allocator),
	}
	fallback_it.vm.class_data = run_re.class_data
	fallback_it.threads = max(1, regex_vm.opcode_count(fallback_it.vm.code) - 1)
	for cap_res in regex.match_iterator(&fallback_it) {
		cloned := clone_regex_capture(cap_res, allocator)
		normalize_multiline_capture(re, run_re, &cloned)
		append(&out, cloned)
	}
	return out[:]
}

handle_regex_invoke_method :: proc(
	vm: ^VM,
	receiver: types.Data,
	re: ^heap.Regex,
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
		if prop, ok_p := eval_regex_property(vm, receiver, re, method_name, allocator); ok_p {
			push(vm, prop)
			return false
		}
	}

	if arity == 1 {
		s := utils.to_string(args[0].value)
		run_re := re.compiled
		run_re.flags = regex_effective_flags_for_input(re, s)

		switch method_name {
		case "isMatch", "test":
			_, ok := regex_find_first_capture(re, run_re, s, allocator)
			push(vm, types.data(ok, nil))
			return false
		case "isFullMatch", "matches":
			cap_res, ok := regex_match_once(re, run_re, s, allocator)
			full_ok := ok && len(cap_res.pos) > 0 && cap_res.pos[0][0] == 0 && cap_res.pos[0][1] == len(s)
			push(vm, types.data(full_ok, nil))
			return false
		case "findFirst":
			cap_res, ok := regex_find_first_capture(re, run_re, s, allocator)
			if !ok {
				push(vm, alloc_none_variant(vm))
				return false
			}
			push(vm, alloc_some_variant(vm, alloc_regex_match_struct(vm, cap_res, allocator)))
			return false
		case "findFirstStr":
			cap_res, ok := regex_find_first_capture(re, run_re, s, allocator)
			if !ok || len(cap_res.groups) == 0 {
				push(vm, alloc_none_variant(vm))
				return false
			}
			push(vm, alloc_some_variant(vm, types.Data{kind = string, value = strings.clone(cap_res.groups[0], allocator)}))
			return false
		case "findAll":
			caps := regex_find_all_captures(re, run_re, s, allocator)
			matches := make([dynamic]types.Data, 0, len(caps), allocator)
			for cap_res in caps {
				append(&matches, alloc_regex_match_struct(vm, cap_res, allocator))
			}
			push(vm, make_list_from_slice(vm, matches[:]))
			return false
		case "findAllStr":
			caps := regex_find_all_captures(re, run_re, s, allocator)
			matches := make([dynamic]types.Data, 0, len(caps), allocator)
			for cap_res in caps {
				if len(cap_res.groups) > 0 {
					append(&matches, types.Data{kind = string, value = strings.clone(cap_res.groups[0], allocator)})
				}
			}
			push(vm, make_list_from_slice(vm, matches[:]))
			return false
		case "split":
			caps := regex_find_all_captures(re, run_re, s, allocator)
			parts := make([dynamic]types.Data, 0, allocator)
			last_end := 0
			for cap_res in caps {
				if len(cap_res.pos) == 0 do continue
				m_start := cap_res.pos[0][0]
				m_end := cap_res.pos[0][1]
				if m_start == m_end && m_start == last_end {
					continue
				}
				append(&parts, types.Data{kind = string, value = strings.clone(s[last_end:m_start], allocator)})
				last_end = m_end
			}
			append(&parts, types.Data{kind = string, value = strings.clone(s[last_end:], allocator)})
			push(vm, make_list_from_slice(vm, parts[:]))
			return false
		}
	}

	if arity == 2 {
		s := utils.to_string(args[0].value)
		run_re := re.compiled
		run_re.flags = regex_effective_flags_for_input(re, s)

		switch method_name {
		case "replaceFirst":
			repl := utils.to_string(args[1].value)
			cap_res, ok := regex_find_first_capture(re, run_re, s, allocator)
			if !ok || len(cap_res.pos) == 0 {
				push(vm, types.Data{kind = string, value = strings.clone(s, allocator)})
				return false
			}
			m_start := cap_res.pos[0][0]
			m_end := cap_res.pos[0][1]
			b := strings.builder_make(allocator)
			strings.write_string(&b, s[:m_start])
			expand_regex_replacement(&b, repl, cap_res)
			strings.write_string(&b, s[m_end:])
			push(vm, types.Data{kind = string, value = strings.to_string(b)})
			return false
		case "replaceAll":
			repl := utils.to_string(args[1].value)
			caps := regex_find_all_captures(re, run_re, s, allocator)
			b := strings.builder_make(allocator)
			last_end := 0
			for cap_res in caps {
				if len(cap_res.pos) == 0 do continue
				m_start := cap_res.pos[0][0]
				m_end := cap_res.pos[0][1]
				strings.write_string(&b, s[last_end:m_start])
				expand_regex_replacement(&b, repl, cap_res)
				last_end = m_end
			}
			strings.write_string(&b, s[last_end:])
			push(vm, types.Data{kind = string, value = strings.to_string(b)})
			return false
		case "split":
			limit := int(utils.to_int(args[1].value))
			if limit == 1 {
				single := [1]types.Data{types.Data{kind = string, value = strings.clone(s, allocator)}}
				push(vm, make_list_from_slice(vm, single[:]))
				return false
			}
			caps := regex_find_all_captures(re, run_re, s, allocator)
			parts := make([dynamic]types.Data, 0, allocator)
			last_end := 0
			for cap_res in caps {
				if len(cap_res.pos) == 0 do continue
				if limit > 0 && len(parts) + 1 >= limit {
					break
				}
				m_start := cap_res.pos[0][0]
				m_end := cap_res.pos[0][1]
				if m_start == m_end && m_start == last_end {
					continue
				}
				append(&parts, types.Data{kind = string, value = strings.clone(s[last_end:m_start], allocator)})
				last_end = m_end
			}
			append(&parts, types.Data{kind = string, value = strings.clone(s[last_end:], allocator)})
			push(vm, make_list_from_slice(vm, parts[:]))
			return false
		}
	}

	fmt.eprintfln("Unknown Regex method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}
