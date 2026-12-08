package vm

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Constant Pool Serialization & Materialization (for Compile-Time VM Values)
// ============================================================================

is_const_cacheable :: proc(vm: ^VM, const_idx: int) -> bool {
	if const_idx < 0 || const_idx >= len(vm.const_pool) || len(vm.const_cacheable) == 0 {
		return false
	}
	state := vm.const_cacheable[const_idx]
	if state == 1 do return true
	if state == 2 do return false

	// Optimistically mark 1 to handle cyclic constant graphs safely
	vm.const_cacheable[const_idx] = 1
	e := vm.const_pool[const_idx]
	ok := false
	switch e.kind {
	case .Primitive, .Regex:
		ok = true
	case .Array, .Cell, .Bytes:
		ok = false
	case .List, .Variant, .Closure, .Map, .Set:
		ok = true
		for child_idx in e.elems {
			if !is_const_cacheable(vm, child_idx) {
				ok = false
				break
			}
		}
	case .Struct:
		if e.str_name == "DateTime" || e.str_name == "RegexMatch" || strings.has_prefix(e.str_name, "object$") {
			ok = true
			for cf in e.fields {
				if !is_const_cacheable(vm, cf.const_idx) {
					ok = false
					break
				}
			}
		}
	}
	vm.const_cacheable[const_idx] = 1 if ok else 2
	return ok
}

materialize_const :: proc(vm: ^VM, const_idx: int, allocator: mem.Allocator) -> types.Data {
	if vm.const_pool[const_idx].kind == .Primitive {
		return vm.const_pool[const_idx].prim
	}
	materialized := make(map[int]i64)
	defer delete(materialized)
	return materialize_const_rec(vm, const_idx, &materialized, allocator)
}

materialize_const_rec :: proc(
	vm: ^VM,
	const_idx: int,
	materialized: ^map[int]i64,
	allocator: mem.Allocator,
) -> types.Data {
	e := vm.const_pool[const_idx]
	if e.kind == .Primitive {
		return e.prim
	}

	if existing_id, ok := materialized[const_idx]; ok {
		return types.data(types.ref(existing_id), nil)
	}

	switch e.kind {
	case .Primitive:
		return e.prim
	case .Array:
		arr := new(heap.Array)
		arr^ = make(heap.Array, len(e.elems))
		id := alloc_heap_obj(vm, arr)
		materialized[const_idx] = id
		for child_idx, i in e.elems {
			arr[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .List:
		lst := new(heap.List)
		lst^ = make(heap.List, len(e.elems))
		id := alloc_heap_obj(vm, lst)
		materialized[const_idx] = id
		for child_idx, i in e.elems {
			lst[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .Struct:
		s := new(heap.Struct)
		s.type_name = e.str_name
		s.fields = make(map[string]types.Data)
		id := alloc_heap_obj(vm, s)
		materialized[const_idx] = id
		for cf in e.fields {
			fv := materialize_const_rec(vm, cf.const_idx, materialized, allocator)
			if fv.kind == types.ref do s.has_refs = true
			s.fields[cf.name] = fv
		}
		return types.data(types.ref(id), nil)

	case .Variant:
		v := new(heap.Variant)
		v.tag = e.str_name
		v.fields = make([dynamic]types.Data, len(e.elems))
		id := alloc_heap_obj(vm, v)
		materialized[const_idx] = id
		for child_idx, i in e.elems {
			v.fields[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .Closure:
		c := new(heap.Closure)
		c.func_pc = e.func_pc
		c.captures = make([dynamic]types.Data, len(e.elems))
		id := alloc_heap_obj(vm, c)
		materialized[const_idx] = id
		for child_idx, i in e.elems {
			c.captures[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .Cell:
		cell := new(heap.Cell)
		id := alloc_heap_obj(vm, cell)
		materialized[const_idx] = id
		if len(e.elems) > 0 {
			cell.value = materialize_const_rec(vm, e.elems[0], materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .Bytes:
		res := make_bytes_from_slice(vm, transmute([]u8)e.str_name)
		materialized[const_idx] = i64(res.value.(types.ref))
		return res

	case .Map:
		m, r := alloc_map_obj(vm, false)
		materialized[const_idx] = i64(r.value.(types.ref))
		pair_count := len(e.elems) / 2
		for p in 0 ..< pair_count {
			kv := materialize_const_rec(vm, e.elems[p * 2], materialized, allocator)
			vv := materialize_const_rec(vm, e.elems[p * 2 + 1], materialized, allocator)
			_, _ = map_put_internal(vm, m, kv, vv)
		}
		return r

	case .Set:
		s, r := alloc_set_obj(vm, false)
		materialized[const_idx] = i64(r.value.(types.ref))
		for child_idx in e.elems {
			ev := materialize_const_rec(vm, child_idx, materialized, allocator)
			_ = set_add_internal(vm, s, ev)
		}
		return r

	case .Regex:
		fl_str := utils.to_string(e.prim.value) if e.prim.kind == string else ""
		re_ref, err_msg, ok_re := compile_regex_obj(vm, e.str_name, fl_str, allocator)
		assert_msg(ok_re, err_msg, vm, allocator)
		materialized[const_idx] = i64(re_ref.value.(types.ref))
		return re_ref
	}
	return types.Data{}
}

serialize_value_to_pool :: proc(
	vm: ^VM,
	val: types.Data,
	pc_to_label: map[int]string,
	pool: ^[dynamic]heap.ConstEntry,
	arena: mem.Allocator,
) -> (int, bool) {
	visited := make(map[i64]int)
	defer delete(visited)
	return serialize_value_rec(vm, val, pc_to_label, pool, &visited, arena)
}

serialize_value_rec :: proc(
	vm: ^VM,
	val: types.Data,
	pc_to_label: map[int]string,
	pool: ^[dynamic]heap.ConstEntry,
	visited: ^map[i64]int,
	arena: mem.Allocator,
) -> (int, bool) {
	if val.kind != types.ref {
		cloned := val
		if val.kind == string {
			cloned = types.data(utils.to_string(val.value), arena)
		}
		idx := len(pool^)
		append(pool, heap.ConstEntry{kind = .Primitive, prim = cloned})
		return idx, true
	}

	heap_id := i64(val.value.(types.ref))
	if existing, ok := visited[heap_id]; ok {
		return existing, true
	}

	obj, exists := heap_lookup(vm, heap_id)
	if !exists {
		return -1, false
	}

	my_idx := len(pool^)
	append(pool, heap.ConstEntry{})
	visited[heap_id] = my_idx

	switch x in obj {
	case ^heap.Array:
		elems := make([]int, len(x), arena)
		for item, i in x {
			cidx, ok := serialize_value_rec(vm, item, pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			elems[i] = cidx
		}
		pool[my_idx] = heap.ConstEntry{kind = .Array, elems = elems}
		return my_idx, true

	case ^heap.List:
		elems := make([]int, len(x), arena)
		for item, i in x {
			cidx, ok := serialize_value_rec(vm, item, pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			elems[i] = cidx
		}
		pool[my_idx] = heap.ConstEntry{kind = .List, elems = elems}
		return my_idx, true

	case ^heap.Struct:
		keys := make([dynamic]string, 0, len(x.fields), arena)
		for k in x.fields {
			append(&keys, k)
		}
		slice.sort(keys[:])
		fields := make([]heap.ConstField, len(keys), arena)
		for k, i in keys {
			cidx, ok := serialize_value_rec(vm, x.fields[k], pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			fields[i] = heap.ConstField{name = strings.clone(k, arena), const_idx = cidx}
		}
		pool[my_idx] = heap.ConstEntry{
			kind     = .Struct,
			str_name = strings.clone(x.type_name, arena),
			fields   = fields,
		}
		return my_idx, true

	case ^heap.Variant:
		elems := make([]int, len(x.fields), arena)
		for item, i in x.fields {
			cidx, ok := serialize_value_rec(vm, item, pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			elems[i] = cidx
		}
		pool[my_idx] = heap.ConstEntry{
			kind     = .Variant,
			str_name = strings.clone(x.tag, arena),
			elems    = elems,
		}
		return my_idx, true

	case ^heap.Closure:
		lbl, has_lbl := pc_to_label[int(x.func_pc)]
		if !has_lbl {
			return -1, false
		}
		elems := make([]int, len(x.captures), arena)
		for item, i in x.captures {
			cidx, ok := serialize_value_rec(vm, item, pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			elems[i] = cidx
		}
		pool[my_idx] = heap.ConstEntry{
			kind     = .Closure,
			str_name = strings.clone(lbl, arena),
			elems    = elems,
		}
		return my_idx, true

	case ^heap.Cell:
		elems := make([]int, 1, arena)
		cidx, ok := serialize_value_rec(vm, x.value, pc_to_label, pool, visited, arena)
		if !ok do return -1, false
		elems[0] = cidx
		pool[my_idx] = heap.ConstEntry{kind = .Cell, elems = elems}
		return my_idx, true

	case ^heap.Bytes:
		pool[my_idx] = heap.ConstEntry{
			kind     = .Bytes,
			str_name = strings.clone_from_bytes(x[:], arena),
		}
		return my_idx, true

	case ^heap.Map:
		if x.is_mutable {
			return -1, false
		}
		elems := make([dynamic]int, 0, x.live_count * 2, arena)
		for entry in x.entries {
			if !entry.active do continue
			kc, ok_k := serialize_value_rec(vm, entry.key, pc_to_label, pool, visited, arena)
			if !ok_k do return -1, false
			vc, ok_v := serialize_value_rec(vm, entry.value, pc_to_label, pool, visited, arena)
			if !ok_v do return -1, false
			append(&elems, kc, vc)
		}
		pool[my_idx] = heap.ConstEntry{kind = .Map, elems = elems[:]}
		return my_idx, true

	case ^heap.Set:
		if x.is_mutable {
			return -1, false
		}
		elems := make([dynamic]int, 0, x.live_count, arena)
		for entry in x.elems {
			if !entry.active do continue
			ec, ok_e := serialize_value_rec(vm, entry.elem, pc_to_label, pool, visited, arena)
			if !ok_e do return -1, false
			append(&elems, ec)
		}
		pool[my_idx] = heap.ConstEntry{kind = .Set, elems = elems[:]}
		return my_idx, true

	case ^heap.Regex:
		pool[my_idx] = heap.ConstEntry{
			kind     = .Regex,
			prim     = types.Data{kind = string, value = strings.clone(x.flags, arena)},
			str_name = strings.clone(x.pattern, arena),
		}
		return my_idx, true

	case ^heap.ArrayBuffer, ^heap.Deque, ^heap.PriorityQueue, ^heap.StringBuilder, ^heap.FileHandle, ^heap.ChildProcess:
		return -1, false
	}
	return -1, false
}
