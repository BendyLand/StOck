package vm

import "core:mem"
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
		if e.str_name == "DateTime" || e.str_name == "Duration" || e.str_name == "RegexMatch" ||
		   e.str_name == "ParsedUrl" || e.str_name == "ParsedArgs" || e.str_name == "CliSpec" ||
		   e.str_name == "HttpResponse" || e.str_name == "TarEntry" || e.str_name == "ZipEntry" ||
		   strings.has_prefix(e.str_name, "object$") {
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
	materialized := make(map[int]types.Data)
	defer delete(materialized)
	return materialize_const_rec(vm, const_idx, &materialized, allocator)
}

materialize_const_rec :: proc(
	vm: ^VM,
	const_idx: int,
	materialized: ^map[int]types.Data,
	allocator: mem.Allocator,
) -> types.Data {
	e := vm.const_pool[const_idx]
	if e.kind == .Primitive {
		return e.prim
	}

	if existing_val, ok := materialized[const_idx]; ok {
		return existing_val
	}

	switch e.kind {
	case .Primitive:
		return e.prim
	case .Array:
		arr := new(heap.Array)
		arr^ = make(heap.Array, len(e.elems))
		id := alloc_heap_obj(vm, arr)
		res := types.data(types.ref(id), nil)
		materialized[const_idx] = res
		for child_idx, i in e.elems {
			arr[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return res

	case .List:
		lst := new(heap.List)
		lst^ = make(heap.List, len(e.elems))
		id := alloc_heap_obj(vm, lst)
		res := types.data(types.ref(id), nil)
		materialized[const_idx] = res
		for child_idx, i in e.elems {
			lst[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return res

	case .Struct:
		s := alloc_struct_raw(vm, e.str_name)
		id := alloc_heap_obj(vm, s)
		res := types.data(types.ref(id), nil)
		materialized[const_idx] = res
		for cf in e.fields {
			fv := materialize_const_rec(vm, cf.const_idx, materialized, allocator)
			if types.has_heap_ref(fv) do s.has_refs = true
			heap.struct_set(s, cf.name, fv)
		}
		return res

	case .Variant:
		if len(e.elems) == 0 && e.str_name == "Option#None" {
			res := alloc_none_variant(vm)
			materialized[const_idx] = res
			return res
		}
		if len(e.elems) == 1 && (e.str_name == "Option#Some" || e.str_name == "Result#Ok" || e.str_name == "Result#Err") {
			child := materialize_const_rec(vm, e.elems[0], materialized, allocator)
			res: types.Data
			switch e.str_name {
			case "Option#Some": res = alloc_some_variant(vm, child)
			case "Result#Ok":   res = alloc_ok_variant(vm, child)
			case "Result#Err":  res = alloc_err_variant(vm, child)
			}
			materialized[const_idx] = res
			return res
		}
		v := alloc_variant_raw(vm, e.str_name, len(e.elems))
		id := alloc_heap_obj(vm, v)
		res := types.data(types.ref(id), nil)
		materialized[const_idx] = res
		for child_idx, i in e.elems {
			v.fields[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return res

	case .Closure:
		c := new(heap.Closure)
		c.func_pc = e.func_pc
		c.captures = make([dynamic]types.Data, len(e.elems))
		id := alloc_heap_obj(vm, c)
		res := types.data(types.ref(id), nil)
		materialized[const_idx] = res
		for child_idx, i in e.elems {
			c.captures[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return res

	case .Cell:
		cell := new(heap.Cell)
		id := alloc_heap_obj(vm, cell)
		res := types.data(types.ref(id), nil)
		materialized[const_idx] = res
		if len(e.elems) > 0 {
			cell.value = materialize_const_rec(vm, e.elems[0], materialized, allocator)
		}
		return res

	case .Bytes:
		res := make_bytes_from_slice(vm, transmute([]u8)e.str_name)
		materialized[const_idx] = res
		return res

	case .Map:
		m, r := alloc_map_obj(vm, false)
		materialized[const_idx] = r
		pair_count := len(e.elems) / 2
		for p in 0 ..< pair_count {
			kv := materialize_const_rec(vm, e.elems[p * 2], materialized, allocator)
			vv := materialize_const_rec(vm, e.elems[p * 2 + 1], materialized, allocator)
			_, _ = map_put_internal(vm, m, kv, vv)
		}
		return r

	case .Set:
		s, r := alloc_set_obj(vm, false)
		materialized[const_idx] = r
		for child_idx in e.elems {
			ev := materialize_const_rec(vm, child_idx, materialized, allocator)
			_ = set_add_internal(vm, s, ev)
		}
		return r

	case .Regex:
		fl_str := utils.to_string(e.prim.value) if e.prim.kind == string else ""
		re_ref, err_msg, ok_re := compile_regex_obj(vm, e.str_name, fl_str, allocator)
		if !ok_re {
			if comptime_abort(vm, err_msg) do return types.Data{}
			assert_msg(false, err_msg, vm, allocator)
		}
		materialized[const_idx] = re_ref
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
	if full_tag, _, payload, has_p, is_u := unbox_adt_full(val); is_u {
		my_idx := len(pool^)
		append(pool, heap.ConstEntry{})
		elems: []int
		if has_p {
			elems = make([]int, 1, arena)
			cidx, ok := serialize_value_rec(vm, payload, pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			elems[0] = cidx
		} else {
			elems = make([]int, 0, arena)
		}
		pool[my_idx] = heap.ConstEntry{
			kind     = .Variant,
			str_name = strings.clone(full_tag, arena),
			elems    = elems,
		}
		return my_idx, true
	}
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
		// Preserve exact `0 ..< x.count` inline field slot order so compile-time
		// static field indices match runtime-constructed instances; sort overflow keys
		// (if any) for deterministic `.star` serialization.
		keys := make([dynamic]string, 0, heap.struct_total_fields(x), arena)
		for i in 0 ..< x.count {
			append(&keys, x.inline[i].name)
		}
		if len(x.overflow) > 0 {
			ov_start := len(keys)
			for k in x.overflow {
				append(&keys, k)
			}
			slice.sort(keys[ov_start:])
		}
		fields := make([]heap.ConstField, len(keys), arena)
		for k, i in keys {
			fv, _ := heap.struct_get(x, k)
			cidx, ok := serialize_value_rec(vm, fv, pc_to_label, pool, visited, arena)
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

	case ^heap.ArrayBuffer, ^heap.Deque, ^heap.PriorityQueue, ^heap.StringBuilder, ^heap.FileHandle, ^heap.ChildProcess, ^heap.Iterator, ^heap.NetSocket, ^heap.ConcurrentHandle, ^heap.FfiHandle:
		return -1, false
	}
	return -1, false
}
