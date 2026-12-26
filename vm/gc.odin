package vm

import "base:builtin"
import "core:os"
import "core:slice"
import "core:text/regex"
import regex_vm "core:text/regex/virtual_machine"
import "core:time"

import "../heap"
import "../types"

INITIAL_GC_THRESHOLD :: 4096

free_heap_object :: proc(obj: heap.Object) {
	switch x in obj {
	case ^heap.Array:
		delete(x^)
		free(x)
	case ^heap.List:
		heap.release_list_backing(x)
		free(x)
	case ^heap.Bytes:
		delete(x^)
		free(x)
	case ^heap.ArrayBuffer:
		delete(x.elems)
		free(x)
	case ^heap.Deque:
		delete(x.buf)
		free(x)
	case ^heap.PriorityQueue:
		delete(x.elems)
		free(x)
	case ^heap.StringBuilder:
		delete(x.buf)
		free(x)
	case ^heap.Regex:
		if x.has_cached_it {
			regex.destroy(x.cached_it.capture)
			regex_vm.destroy(x.cached_it.vm)
			x.has_cached_it = false
		}
		regex.destroy(x.compiled)
		delete(x.pattern)
		delete(x.flags)
		free(x)
	case ^heap.FileHandle:
		if !x.closed && x.file != nil {
			_ = os.close(x.file)
			x.closed = true
		}
		delete(x.path)
		delete(x.mode)
		free(x)
	case ^heap.ChildProcess:
		if !x.exited {
			if st, err := os.process_wait(x.proc_handle, 0); err == nil && st.exited {
				x.exited = true
				x.exit_code = st.exit_code
			}
		}
		free(x)
	case ^heap.Map:
		delete(x.buckets)
		delete(x.entries)
		free(x)
	case ^heap.Set:
		delete(x.buckets)
		delete(x.elems)
		free(x)
	case ^heap.Struct:
		delete(x.overflow)
		free(x)
	case ^heap.Variant:
		if x.owns_fields {
			delete(x.fields)
		}
		free(x)
	case ^heap.Closure:
		delete(x.captures)
		free(x)
	case ^heap.Cell:
		free(x)
	case ^heap.Iterator:
		for s in x.dir_queue {
			delete(s)
		}
		delete(x.dir_queue)
		for s in x.pending_paths {
			delete(s)
		}
		delete(x.pending_paths)
		free(x)
	case ^heap.NetSocket:
		if x.cleanup_fn != nil {
			x.cleanup_fn(x)
		}
		delete(x.local_addr)
		delete(x.peer_addr)
		delete(x.rx_buf)
		free(x)
	case ^heap.ConcurrentHandle:
		if x.release_fn != nil && x.ptr != nil {
			x.release_fn(x.ptr)
			x.ptr = nil
		}
		free(x)
	case ^heap.FfiHandle:
		if x.release_fn != nil && x.ptr != nil {
			x.release_fn(x.ptr)
			x.ptr = nil
		}
		free(x)
	}
}

free_all_vm_heap_objects :: proc(vm: ^VM) {
	for idx in 1 ..< len(vm.heap.slots) {
		if obj := vm.heap.slots[idx]; obj != nil {
			free_heap_object(obj)
			vm.heap.slots[idx] = nil
		}
	}
	clear(&vm.heap.slots)
	clear(&vm.heap.free_ids)
	vm.heap.live_count = 0
}

mark_data :: #force_inline proc(vm: ^VM, d: types.Data, marked: []bool, worklist: ^[dynamic]i64) {
	id, has_ref := types.heap_ref_id(d)
	if !has_ref {
		return
	}
	if id <= 0 || id >= i64(len(marked)) || marked[id] {
		return
	}
	if vm.heap.slots[id] == nil {
		return
	}
	marked[id] = true
	append(worklist, id)
}

mark_heap_id :: #force_inline proc(vm: ^VM, id: i64, marked: []bool, worklist: ^[dynamic]i64) {
	if id <= 0 || id >= i64(len(marked)) || marked[id] {
		return
	}
	if vm.heap.slots[id] == nil {
		return
	}
	marked[id] = true
	append(worklist, id)
}

gc_mark_root_point :: proc(vm: ^VM) -> int {
	return len(vm.temp_roots)
}

gc_push_root :: proc(vm: ^VM, d: types.Data) {
	if types.has_heap_ref(d) {
		append(&vm.temp_roots, d)
	}
}

gc_push_roots :: proc(vm: ^VM, ds: []types.Data) {
	for d in ds {
		if types.has_heap_ref(d) {
			append(&vm.temp_roots, d)
		}
	}
}

gc_restore_roots :: proc(vm: ^VM, mark: int) {
	if mark >= 0 && mark < len(vm.temp_roots) {
		resize(&vm.temp_roots, mark)
	}
}

collect_garbage :: proc(vm: ^VM) {
	if vm.gc_inhibit > 0 || vm.heap.live_count == 0 {
		return
	}
	t0: time.Tick
	if vm.profile_vm {
		t0 = time.tick_now()
		vm.gc_runs += 1
	}
	defer if vm.profile_vm {
		vm.gc_ns += i64(time.duration_nanoseconds(time.tick_since(t0)))
	}

	slot_cap := len(vm.heap.slots)
	if len(vm.gc_marked) < slot_cap {
		resize(&vm.gc_marked, slot_cap)
	}
	marked := vm.gc_marked[:slot_cap]
	slice.zero(marked)
	clear(&vm.gc_worklist)

	// 1. Roots: operand stack
	for i in 0 ..< vm.sp {
		mark_data(vm, vm.stack[i], marked, &vm.gc_worklist)
	}

	// 2. Roots: call frames (active closure environments + contiguous local slab)
	for &f in vm.frames {
		if f.env_ref > 0 {
			mark_heap_id(vm, f.env_ref, marked, &vm.gc_worklist)
		}
	}
	for slot_val in vm.locals[:vm.locals_top] {
		mark_data(vm, slot_val, marked, &vm.gc_worklist)
	}
	for id in vm.pinned_refs {
		mark_heap_id(vm, id, marked, &vm.gc_worklist)
	}
	for &hs in vm.hoc_stack {
		if hs.closure_ref > 0 {
			mark_heap_id(vm, hs.closure_ref, marked, &vm.gc_worklist)
		}
		mark_data(vm, hs.src_ref, marked, &vm.gc_worklist)
		mark_data(vm, hs.acc, marked, &vm.gc_worklist)
		for el in hs.elems {
			mark_data(vm, el, marked, &vm.gc_worklist)
		}
		for i in 0 ..< min(hs.idx, len(hs.out_slice)) {
			mark_data(vm, hs.out_slice[i], marked, &vm.gc_worklist)
		}
		for item in hs.out_dyn {
			mark_data(vm, item, marked, &vm.gc_worklist)
		}
		for item in hs.out_dyn2 {
			mark_data(vm, item, marked, &vm.gc_worklist)
		}
	}

	// 3. Roots: global memory slots & cached immutable constants
	for gval in vm.memory {
		mark_data(vm, gval, marked, &vm.gc_worklist)
	}
	for cval, idx in vm.const_cache {
		if vm.const_cached[idx] {
			mark_data(vm, cval, marked, &vm.gc_worklist)
		}
	}

	// 4. Roots: native temporary callback roots & registered OS signal handlers
	for tr in vm.temp_roots {
		mark_data(vm, tr, marked, &vm.gc_worklist)
	}
	for sh in vm.signal_handlers {
		mark_data(vm, sh, marked, &vm.gc_worklist)
	}

	// 5. Trace reachable object graph iteratively
	for len(vm.gc_worklist) > 0 {
		id := builtin.pop(&vm.gc_worklist)
		obj := vm.heap.slots[id]
		if obj == nil do continue

		switch x in obj {
		case ^heap.Array:
			for el in x {
				mark_data(vm, el, marked, &vm.gc_worklist)
			}
		case ^heap.List:
			for el in x.elems {
				mark_data(vm, el, marked, &vm.gc_worklist)
			}
		case ^heap.Bytes:
			// Leaf byte buffer
		case ^heap.ArrayBuffer:
			for el in x.elems {
				mark_data(vm, el, marked, &vm.gc_worklist)
			}
		case ^heap.Deque:
			cap_len := len(x.buf)
			if cap_len > 0 {
				for i in 0 ..< x.count {
					mark_data(vm, x.buf[(x.head + i) % cap_len], marked, &vm.gc_worklist)
				}
			}
		case ^heap.PriorityQueue:
			if x.has_comparator {
				mark_data(vm, x.comparator, marked, &vm.gc_worklist)
			}
			for el in x.elems {
				mark_data(vm, el, marked, &vm.gc_worklist)
			}
		case ^heap.StringBuilder, ^heap.Regex, ^heap.FileHandle, ^heap.NetSocket, ^heap.ConcurrentHandle, ^heap.FfiHandle:
			// Leaf native buffers / handles
		case ^heap.ChildProcess:
			mark_data(vm, x.stdin_ref, marked, &vm.gc_worklist)
			mark_data(vm, x.stdout_ref, marked, &vm.gc_worklist)
			mark_data(vm, x.stderr_ref, marked, &vm.gc_worklist)
		case ^heap.Iterator:
			mark_data(vm, x.src, marked, &vm.gc_worklist)
			mark_data(vm, x.aux, marked, &vm.gc_worklist)
			mark_data(vm, x.fn, marked, &vm.gc_worklist)
			mark_data(vm, x.acc, marked, &vm.gc_worklist)
			if x.has_peek {
				mark_data(vm, x.peek_val, marked, &vm.gc_worklist)
			}
		case ^heap.Map:
			if x.has_refs {
				for entry in x.entries {
					if entry.active {
						mark_data(vm, entry.key, marked, &vm.gc_worklist)
						mark_data(vm, entry.value, marked, &vm.gc_worklist)
					}
				}
			}
		case ^heap.Set:
			if x.has_refs {
				for entry in x.elems {
					if entry.active {
						mark_data(vm, entry.elem, marked, &vm.gc_worklist)
					}
				}
			}
		case ^heap.Struct:
			if x.has_refs {
				for i in 0 ..< x.count {
					mark_data(vm, x.inline[i].val, marked, &vm.gc_worklist)
				}
				if len(x.overflow) > 0 {
					for _, fv in x.overflow {
						mark_data(vm, fv, marked, &vm.gc_worklist)
					}
				}
			}
		case ^heap.Variant:
			for fv in x.fields {
				mark_data(vm, fv, marked, &vm.gc_worklist)
			}
		case ^heap.Closure:
			for cv in x.captures {
				mark_data(vm, cv, marked, &vm.gc_worklist)
			}
		case ^heap.Cell:
			mark_data(vm, x.value, marked, &vm.gc_worklist)
		}
	}

	// 6. Linear sweep & free-list recycling
	for id in 1 ..< slot_cap {
		obj := vm.heap.slots[id]
		if obj != nil && !marked[id] {
			if v, is_v := obj.(^heap.Variant); is_v {
				if v.owns_fields {
					delete(v.fields)
				}
				v^ = {}
				append(&vm.variant_pool, v)
			} else if st, is_st := obj.(^heap.Struct); is_st {
				if st.overflow != nil {
					delete(st.overflow)
					st.overflow = nil
				}
				st.type_name = ""
				st.has_refs = false
				st.count = 0
				append(&vm.struct_pool, st)
			} else if lst, is_l := obj.(^heap.List); is_l {
				heap.release_list_backing(lst)
				lst^ = {}
				append(&vm.list_pool, lst)
			} else {
				free_heap_object(obj)
			}
			vm.heap.slots[id] = nil
			vm.heap.live_count -= 1
			append(&vm.heap.free_ids, i64(id))
		}
	}

	live := vm.heap.live_count
	next_thresh := live * 3
	if next_thresh < INITIAL_GC_THRESHOLD * 2 {
		next_thresh = INITIAL_GC_THRESHOLD * 2
	}
	vm.gc_threshold = next_thresh
}
