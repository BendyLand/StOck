package vm

import "core:fmt"
import "core:mem"
import "core:strings"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Re-Entrant Bytecode Callbacks & ADT / Tuple / Sequence / Deque Primitives
// ============================================================================

invoke_pc_sync :: proc(
	vm: ^VM,
	target_pc: int,
	env: ^heap.Closure,
	env_ref: i64,
	args: []types.Data,
	allocator: mem.Allocator,
	extra_root: Maybe(types.Data) = nil,
) -> (types.Data, bool) {
	assert_msg(vm.exec_until_fn != nil, "VM execution loop not initialized", vm, allocator)
	if host_stack_exhausted() {
		_ = raise_stack_overflow(vm, "native callback nesting", effective_call_depth_limit(vm), allocator)
		return types.Data{}, false
	}

	root_mark := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, root_mark)
	if r, has_r := extra_root.?; has_r {
		gc_push_root(vm, r)
	}
	gc_push_roots(vm, args)

	saved_pc := vm.pc
	target_depth := len(vm.frames)
	sentinel_pc := len(vm.program)

	for a in args {
		push(vm, a)
	}
	push_call_frame(vm, sentinel_pc, env, env_ref, saved_pc + 1)
	vm.pc = target_pc
	vm.exec_until_fn(vm, target_depth, sentinel_pc, allocator)
	vm.pc = saved_pc
	if vm.comptime_aborted || vm.test_failed {
		return types.Data{}, false
	}
	return pop_value(vm, allocator), true
}

eval_callable_sync :: proc(
	vm: ^VM,
	fn_val: types.Data,
	args: []types.Data,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	ref, ok := utils.to_ref(fn_val.value)
	assert_msg(ok, "Higher-order function argument is not callable", vm, allocator)
	obj, exists := heap_lookup(vm, ref)
	assert_msg(exists, "Invalid closure reference", vm, allocator)
	closure, is_cl := obj.(^heap.Closure)
	assert_msg(is_cl && closure != nil, "Higher-order function argument is not a closure", vm, allocator)

	effective_args := args
	if len(args) == 1 && args[0].kind == types.ref {
		expected_arity := get_closure_arity_cached(vm, closure)
		if expected_arity > 1 {
			if tv, is_tv := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Variant); is_tv && tv.tag == "$Tuple" && len(tv.fields) == expected_arity {
				effective_args = tv.fields[:]
			}
		}
	}
	return invoke_pc_sync(vm, int(closure.func_pc), closure, ref, effective_args, allocator, fn_val)
}

eval_method_sync :: proc(
	vm: ^VM,
	target_pc: int,
	receiver: types.Data,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	rec_arg := [1]types.Data{receiver}
	return invoke_pc_sync(vm, target_pc, nil, 0, rec_arg[:], allocator)
}

// ============================================================================
// Option, Result & Standard Error Constructors / Inspectors

alloc_variant_0 :: #force_inline proc(vm: ^VM, tag: string) -> types.Data {
	v := alloc_variant_raw(vm, tag, 0)
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
}

alloc_variant_1 :: #force_inline proc(vm: ^VM, tag: string, f0: types.Data) -> types.Data {
	v := alloc_variant_raw(vm, tag, 1)
	v.fields[0] = f0
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
}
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

is_option_variant :: #force_inline proc(tag: string) -> (is_opt: bool, is_some: bool) {
	if tag == "Option#Some" || tag == "Some" {
		return true, true
	}
	if tag == "Option#None" || tag == "None" {
		return true, false
	}
	return false, false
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

alloc_std_error_case :: proc(vm: ^VM, prefix: string, case_name: string, args: []types.Data, allocator: mem.Allocator) -> types.Data {
	v := alloc_variant_raw(vm, fmt.aprintf("%s#%s", prefix, case_name, allocator = allocator), len(args))
	for a, idx in args {
		v.fields[idx] = a
	}
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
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

// ============================================================================
// 2-Tuple, Sequence (`List`, `Array`, `ArrayBuffer`) & `Deque` Ring-Buffer Primitives
// ============================================================================

alloc_tuple2 :: #force_inline proc(vm: ^VM, first: types.Data, second: types.Data) -> types.Data {
	v := alloc_variant_raw(vm, "$Tuple", 2)
	v.fields[0] = first
	v.fields[1] = second
	id := alloc_heap_obj(vm, v)
	return types.Data{kind = types.ref, value = types.ref(id)}
}

extract_tuple2 :: proc(vm: ^VM, d: types.Data, allocator: mem.Allocator) -> (types.Data, types.Data) {
	assert_msg(d.kind == types.ref, "Expected (key, value) 2-tuple", vm, allocator)
	obj, exists := heap_lookup(vm, i64(d.value.(types.ref)))
	assert_msg(exists, "Invalid tuple reference", vm, allocator)
	v, is_v := obj.(^heap.Variant)
	assert_msg(is_v && v.tag == "$Tuple" && len(v.fields) == 2, "Expected (key, value) 2-tuple", vm, allocator)
	return v.fields[0], v.fields[1]
}

list_offset_in_backing :: #force_inline proc(lst: ^heap.List) -> int {
	return int((uintptr(raw_data(lst.elems)) - uintptr(raw_data(lst.backing.buf))) / size_of(types.Data))
}

list_slice_view :: #force_inline proc(vm: ^VM, src: ^heap.List, lo_in: int, hi_in: int) -> types.Data {
	n := len(src.elems)
	lo := clamp(lo_in, 0, n)
	hi := clamp(hi_in, lo, n)
	l := alloc_list_raw(vm)
	if hi > lo && src.backing != nil {
		src.backing.rc += 1
		l.backing = src.backing
		l.elems = src.elems[lo:hi]
	}
	id := alloc_heap_obj(vm, l)
	return types.data(types.ref(id), nil)
}

list_cons_data :: proc(vm: ^VM, head: types.Data, tail: ^heap.List) -> types.Data {
	tail_len := len(tail.elems)
	if tail_len == 0 {
		cap_n := 8
		b := new(heap.ListBacking)
		b.rc = 1
		b.buf = make([]types.Data, cap_n)
		b.front_used = cap_n - 1
		b.back_used = cap_n
		b.buf[cap_n - 1] = head
		l := alloc_list_raw(vm)
		l.backing = b
		l.elems = b.buf[cap_n - 1 : cap_n]
		id := alloc_heap_obj(vm, l)
		return types.data(types.ref(id), nil)
	}
	if b := tail.backing; b != nil {
		lo := list_offset_in_backing(tail)
		if lo > 0 && lo == b.front_used {
			new_lo := lo - 1
			hi := lo + tail_len
			b.front_used = new_lo
			b.buf[new_lo] = head
			b.rc += 1
			l := alloc_list_raw(vm)
			l.backing = b
			l.elems = b.buf[new_lo:hi]
			id := alloc_heap_obj(vm, l)
			return types.data(types.ref(id), nil)
		}
	}
	new_len := tail_len + 1
	cap_n := max(8, new_len * 2)
	start := cap_n - new_len
	b := new(heap.ListBacking)
	b.rc = 1
	b.buf = make([]types.Data, cap_n)
	b.front_used = start
	b.back_used = cap_n
	b.buf[start] = head
	copy(b.buf[start + 1 : cap_n], tail.elems)
	l := alloc_list_raw(vm)
	l.backing = b
	l.elems = b.buf[start:cap_n]
	id := alloc_heap_obj(vm, l)
	return types.data(types.ref(id), nil)
}

list_appended_data :: proc(vm: ^VM, src: ^heap.List, elem: types.Data) -> types.Data {
	src_len := len(src.elems)
	if src_len == 0 {
		cap_n := 8
		b := new(heap.ListBacking)
		b.rc = 1
		b.buf = make([]types.Data, cap_n)
		b.front_used = 0
		b.back_used = 1
		b.buf[0] = elem
		l := alloc_list_raw(vm)
		l.backing = b
		l.elems = b.buf[0:1]
		id := alloc_heap_obj(vm, l)
		return types.data(types.ref(id), nil)
	}
	if b := src.backing; b != nil {
		lo := list_offset_in_backing(src)
		hi := lo + src_len
		if hi < len(b.buf) && hi == b.back_used {
			b.back_used = hi + 1
			b.buf[hi] = elem
			b.rc += 1
			l := alloc_list_raw(vm)
			l.backing = b
			l.elems = b.buf[lo : hi + 1]
			id := alloc_heap_obj(vm, l)
			return types.data(types.ref(id), nil)
		}
	}
	new_len := src_len + 1
	cap_n := max(8, new_len * 2)
	b := new(heap.ListBacking)
	b.rc = 1
	b.buf = make([]types.Data, cap_n)
	b.front_used = 0
	b.back_used = new_len
	copy(b.buf[0:src_len], src.elems)
	b.buf[src_len] = elem
	l := alloc_list_raw(vm)
	l.backing = b
	l.elems = b.buf[0:new_len]
	id := alloc_heap_obj(vm, l)
	return types.data(types.ref(id), nil)
}

list_append_exclusive_mut :: proc(lst: ^heap.List, elem: types.Data) {
	if lst.backing == nil {
		cap_n := 4
		b := new(heap.ListBacking)
		b.rc = 1
		b.buf = make([]types.Data, cap_n)
		b.front_used = 0
		b.back_used = 1
		b.buf[0] = elem
		lst.backing = b
		lst.elems = b.buf[0:1]
		return
	}
	b := lst.backing
	cur_len := len(lst.elems)
	lo := list_offset_in_backing(lst) if cur_len > 0 else b.front_used
	hi := lo + cur_len
	if b.rc == 1 && hi < len(b.buf) {
		b.buf[hi] = elem
		if hi + 1 > b.back_used {
			b.back_used = hi + 1
		}
		lst.elems = b.buf[lo : hi + 1]
		return
	}
	new_len := cur_len + 1
	new_cap := max(4, new_len * 2)
	if b.rc == 1 {
		new_buf := make([]types.Data, new_cap)
		copy(new_buf[:cur_len], lst.elems)
		new_buf[cur_len] = elem
		delete(b.buf)
		b.buf = new_buf
		b.front_used = 0
		b.back_used = new_len
		lst.elems = b.buf[:new_len]
		return
	}
	b.rc -= 1
	nb := new(heap.ListBacking)
	nb.rc = 1
	nb.buf = make([]types.Data, new_cap)
	copy(nb.buf[:cur_len], lst.elems)
	nb.buf[cur_len] = elem
	nb.front_used = 0
	nb.back_used = new_len
	lst.backing = nb
	lst.elems = nb.buf[:new_len]
}

make_list_from_slice :: proc(vm: ^VM, elems: []types.Data) -> types.Data {
	lst := alloc_list_uninit(vm, len(elems))
	if len(elems) > 0 {
		copy(lst.elems, elems)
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

extract_seq_slice :: proc(vm: ^VM, d: types.Data, allocator: mem.Allocator) -> []types.Data {
	assert_msg(d.kind == types.ref, "Expected List or Array", vm, allocator)
	obj, exists := heap_lookup(vm, i64(d.value.(types.ref)))
	assert_msg(exists, "Invalid sequence heap reference", vm, allocator)
	#partial switch x in obj {
	case ^heap.List:
		return x.elems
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
