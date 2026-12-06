package vm

import "base:builtin"
import "core:os"
import "core:text/regex"

import "../heap"
import "../types"

INITIAL_GC_THRESHOLD :: 4096

free_heap_object :: proc(obj: heap.Object) {
	switch x in obj {
	case ^heap.Array:
		delete(x^)
		free(x)
	case ^heap.List:
		delete(x^)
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
		delete(x.buf)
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
		for _, bucket in x.buckets {
			delete(bucket)
		}
		delete(x.buckets)
		delete(x.entries)
		free(x)
	case ^heap.Set:
		for _, bucket in x.buckets {
			delete(bucket)
		}
		delete(x.buckets)
		delete(x.elems)
		free(x)
	case ^heap.Struct:
		delete(x.fields)
		free(x)
	case ^heap.Variant:
		delete(x.fields)
		free(x)
	case ^heap.Closure:
		delete(x.captures)
		free(x)
	case ^heap.Cell:
		free(x)
	}
}

free_all_vm_heap_objects :: proc(vm: ^VM) {
	for _, obj in vm.heap.objects {
		free_heap_object(obj)
	}
	clear(&vm.heap.objects)
}

mark_data :: proc(vm: ^VM, d: types.Data, marked: ^map[i64]bool, worklist: ^[dynamic]i64) {
	if d.kind != types.ref {
		return
	}
	id := i64(d.value.(types.ref))
	if marked[id] {
		return
	}
	if _, exists := vm.heap.objects[id]; !exists {
		return
	}
	marked[id] = true
	append(worklist, id)
}

mark_heap_id :: proc(vm: ^VM, id: i64, marked: ^map[i64]bool, worklist: ^[dynamic]i64) {
	if id < 0 || marked[id] {
		return
	}
	if _, exists := vm.heap.objects[id]; !exists {
		return
	}
	marked[id] = true
	append(worklist, id)
}

gc_mark_root_point :: proc(vm: ^VM) -> int {
	return len(vm.temp_roots)
}

gc_push_root :: proc(vm: ^VM, d: types.Data) {
	if d.kind == types.ref {
		append(&vm.temp_roots, d)
	}
}

gc_push_roots :: proc(vm: ^VM, ds: []types.Data) {
	for d in ds {
		if d.kind == types.ref {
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
	if vm.gc_inhibit > 0 || len(vm.heap.objects) == 0 {
		return
	}

	marked := make(map[i64]bool, len(vm.heap.objects))
	defer delete(marked)

	worklist := make([dynamic]i64, 0, 256)
	defer delete(worklist)

	// 1. Roots: operand stack
	for i in 0 ..< vm.sp {
		mark_data(vm, vm.stack[i], &marked, &worklist)
	}

	// 2. Roots: call frames (local slots + active closure environment)
	for &f in vm.frames {
		if f.env_ref > 0 {
			mark_heap_id(vm, f.env_ref, &marked, &worklist)
		}
		for slot_val in f.slots {
			mark_data(vm, slot_val, &marked, &worklist)
		}
	}

	// 3. Roots: global memory slots
	for gval in vm.memory {
		mark_data(vm, gval, &marked, &worklist)
	}

	// 4. Roots: native temporary callback roots
	for tr in vm.temp_roots {
		mark_data(vm, tr, &marked, &worklist)
	}

	// 4. Trace reachable object graph iteratively
	for len(worklist) > 0 {
		id := builtin.pop(&worklist)
		obj, exists := vm.heap.objects[id]
		if !exists do continue

		switch x in obj {
		case ^heap.Array:
			for el in x {
				mark_data(vm, el, &marked, &worklist)
			}
		case ^heap.List:
			for el in x {
				mark_data(vm, el, &marked, &worklist)
			}
		case ^heap.Bytes:
			// Leaf byte buffer
		case ^heap.ArrayBuffer:
			for el in x.elems {
				mark_data(vm, el, &marked, &worklist)
			}
		case ^heap.Deque:
			cap_len := len(x.buf)
			if cap_len > 0 {
				for i in 0 ..< x.count {
					mark_data(vm, x.buf[(x.head + i) % cap_len], &marked, &worklist)
				}
			}
		case ^heap.PriorityQueue:
			if x.has_comparator {
				mark_data(vm, x.comparator, &marked, &worklist)
			}
			for el in x.elems {
				mark_data(vm, el, &marked, &worklist)
			}
		case ^heap.StringBuilder, ^heap.Regex, ^heap.FileHandle:
			// Leaf native buffers / handles
		case ^heap.ChildProcess:
			mark_data(vm, x.stdin_ref, &marked, &worklist)
			mark_data(vm, x.stdout_ref, &marked, &worklist)
			mark_data(vm, x.stderr_ref, &marked, &worklist)
		case ^heap.Map:
			for entry in x.entries {
				if entry.active {
					mark_data(vm, entry.key, &marked, &worklist)
					mark_data(vm, entry.value, &marked, &worklist)
				}
			}
		case ^heap.Set:
			for entry in x.elems {
				if entry.active {
					mark_data(vm, entry.elem, &marked, &worklist)
				}
			}
		case ^heap.Struct:
			for _, fv in x.fields {
				mark_data(vm, fv, &marked, &worklist)
			}
		case ^heap.Variant:
			for fv in x.fields {
				mark_data(vm, fv, &marked, &worklist)
			}
		case ^heap.Closure:
			for cv in x.captures {
				mark_data(vm, cv, &marked, &worklist)
			}
		case ^heap.Cell:
			mark_data(vm, x.value, &marked, &worklist)
		}
	}

	// 5. Sweep unreachable objects
	dead_ids := make([dynamic]i64, 0, len(vm.heap.objects))
	defer delete(dead_ids)

	for id in vm.heap.objects {
		if !marked[id] {
			append(&dead_ids, id)
		}
	}
	for id in dead_ids {
		if obj, ok := vm.heap.objects[id]; ok {
			free_heap_object(obj)
			delete_key(&vm.heap.objects, id)
		}
	}

	live := len(vm.heap.objects)
	next_thresh := live * 2
	if next_thresh < INITIAL_GC_THRESHOLD {
		next_thresh = INITIAL_GC_THRESHOLD
	}
	vm.gc_threshold = next_thresh
}
