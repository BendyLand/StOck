package vm

import "base:builtin"
import "core:fmt"
import "core:mem"
import "core:strings"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// `Deque[T]` & `PriorityQueue[T]` Companion Modules and Instance Operations
// ============================================================================

handle_queues_module_get_member :: proc(vm: ^VM, tag: string, member: string) -> bool {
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
	}
	fmt.eprintfln("Unknown %s member '%s'", tag, member)
	vm_fatal_exit(vm)
}

handle_queues_module_invoke :: proc(
	vm: ^VM,
	tag: string,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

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
	if res, ok_s := invoke_seq_method(vm, snap, .List, method_name, arity, args, allocator); ok_s {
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
