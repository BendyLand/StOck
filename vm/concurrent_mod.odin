package vm

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../heap"
import inst "../instructions"
import "../types"
import "../utils"

// ============================================================================
// Built-in `Task` / `Future`, `Channel`, `Mutex`, `AtomicInt` & `Poll`
// Multi-Core Isolated Worker-VM Execution + Lock-Free / Condvar Synchronization
// ============================================================================

// ============================================================================
// 1. Deep Cross-VM Value Marshaling (`SharedGraph` & `SharedEnvSnapshot`)
// ============================================================================

SharedNodeKind :: enum u8 {
	Primitive,
	OptNone,
	OptSome,
	ResOk,
	ResErr,
	List,
	Array,
	ArrayBuffer,
	Deque,
	Bytes,
	StringBuilder,
	Struct,
	Variant,
	Map,
	Set,
	Closure,
	Cell,
	Regex,
	Concurrent,
}

SharedField :: struct {
	name:     string,
	node_idx: int,
}

SharedNode :: struct {
	kind:         SharedNodeKind,
	prim:         types.Data,
	str_val:      string,
	str_aux:      string,
	raw_bytes:    []u8,
	children:     []int,
	fields:       []SharedField,
	func_pc:      i64,
	cached_arity: i32,
	bool_flag:    bool,
	conc_kind:    heap.ConcurrentKind,
	conc_ptr:     rawptr,
	retain_fn:    proc(ptr: rawptr),
	release_fn:   proc(ptr: rawptr),
	format_fn:    proc(ptr: rawptr, b: ^strings.Builder),
}

SharedGraph :: struct {
	alloc:    mem.Allocator,
	root_idx: int,
	nodes:    [dynamic]SharedNode,
}

free_shared_graph :: proc(g: ^SharedGraph) {
	if g == nil {
		return
	}
	alloc := g.alloc
	for &n in g.nodes {
		if n.prim.kind == string {
			delete(n.prim.value.(string), alloc)
		}
		if len(n.str_val) > 0 {
			delete(n.str_val, alloc)
		}
		if len(n.str_aux) > 0 {
			delete(n.str_aux, alloc)
		}
		if n.raw_bytes != nil {
			delete(n.raw_bytes, alloc)
		}
		if n.children != nil {
			delete(n.children, alloc)
		}
		if n.fields != nil {
			for &f in n.fields {
				delete(f.name, alloc)
			}
			delete(n.fields, alloc)
		}
		if n.kind == .Concurrent && n.release_fn != nil && n.conc_ptr != nil {
			n.release_fn(n.conc_ptr)
			n.conc_ptr = nil
		}
	}
	delete(g.nodes)
	free(g, alloc)
}

marshal_shared_value :: proc(
	vm: ^VM,
	val: types.Data,
	alloc: mem.Allocator,
	allow_unshareable_skip := false,
) -> (graph: ^SharedGraph, err_msg: string, ok: bool) {
	g := new(SharedGraph, alloc)
	g.alloc = alloc
	g.nodes = make([dynamic]SharedNode, 0, 8, alloc)

	visited := make(map[i64]int, allocator = context.temp_allocator)
	ridx, merr, mok := marshal_shared_node_rec(vm, val, g, &visited, allow_unshareable_skip)
	if !mok {
		free_shared_graph(g)
		return nil, merr, false
	}
	g.root_idx = ridx
	return g, "", true
}

marshal_shared_node_rec :: proc(
	vm: ^VM,
	val: types.Data,
	g: ^SharedGraph,
	visited: ^map[i64]int,
	allow_unshareable_skip: bool,
) -> (node_idx: int, err_msg: string, ok: bool) {
	alloc := g.alloc

	// 1. Unboxed Option / Result ADTs
	if is_opt, is_some, opt_payload := inspect_option_data(vm, val); is_opt && val.kind != types.ref {
		if !is_some {
			idx := len(g.nodes)
			append(&g.nodes, SharedNode{kind = .OptNone})
			return idx, "", true
		}
		cidx, cerr, cok := marshal_shared_node_rec(vm, opt_payload, g, visited, allow_unshareable_skip)
		if !cok do return -1, cerr, false
		ch := make([]int, 1, alloc)
		ch[0] = cidx
		idx := len(g.nodes)
		append(&g.nodes, SharedNode{kind = .OptSome, children = ch})
		return idx, "", true
	}
	if is_res, is_ok, res_payload := inspect_result_data(vm, val); is_res && val.kind != types.ref {
		cidx, cerr, cok := marshal_shared_node_rec(vm, res_payload, g, visited, allow_unshareable_skip)
		if !cok do return -1, cerr, false
		ch := make([]int, 1, alloc)
		ch[0] = cidx
		idx := len(g.nodes)
		append(&g.nodes, SharedNode{kind = .ResOk if is_ok else .ResErr, children = ch})
		return idx, "", true
	}

	// 2. Primitives & Strings
	if val.kind != types.ref {
		cloned := val
		if val.kind == string {
			s := utils.to_string(val.value)
			cloned = types.Data{kind = string, value = strings.clone(s, alloc)}
		}
		idx := len(g.nodes)
		append(&g.nodes, SharedNode{kind = .Primitive, prim = cloned})
		return idx, "", true
	}

	// 3. Heap Objects (with DAG / cycle preservation)
	heap_id := i64(val.value.(types.ref))
	if existing, has_ex := visited[heap_id]; has_ex {
		return existing, "", true
	}
	obj, exists := heap_lookup(vm, heap_id)
	if !exists {
		idx := len(g.nodes)
		append(&g.nodes, SharedNode{kind = .Primitive, prim = types.data(nil, nil)})
		return idx, "", true
	}

	my_idx := len(g.nodes)
	append(&g.nodes, SharedNode{})
	visited[heap_id] = my_idx

	switch x in obj {
	case ^heap.List:
		ch := make([]int, len(x), alloc)
		for el, i in x {
			cidx, cerr, cok := marshal_shared_node_rec(vm, el, g, visited, allow_unshareable_skip)
			if !cok do return -1, cerr, false
			ch[i] = cidx
		}
		g.nodes[my_idx] = SharedNode{kind = .List, children = ch}
		return my_idx, "", true

	case ^heap.Array:
		ch := make([]int, len(x), alloc)
		for el, i in x {
			cidx, cerr, cok := marshal_shared_node_rec(vm, el, g, visited, allow_unshareable_skip)
			if !cok do return -1, cerr, false
			ch[i] = cidx
		}
		g.nodes[my_idx] = SharedNode{kind = .Array, children = ch}
		return my_idx, "", true

	case ^heap.ArrayBuffer:
		ch := make([]int, len(x.elems), alloc)
		for el, i in x.elems {
			cidx, cerr, cok := marshal_shared_node_rec(vm, el, g, visited, allow_unshareable_skip)
			if !cok do return -1, cerr, false
			ch[i] = cidx
		}
		g.nodes[my_idx] = SharedNode{kind = .ArrayBuffer, children = ch}
		return my_idx, "", true

	case ^heap.Deque:
		ch := make([]int, x.count, alloc)
		for i in 0 ..< x.count {
			cidx, cerr, cok := marshal_shared_node_rec(vm, deque_get(x, i), g, visited, allow_unshareable_skip)
			if !cok do return -1, cerr, false
			ch[i] = cidx
		}
		g.nodes[my_idx] = SharedNode{kind = .Deque, children = ch}
		return my_idx, "", true

	case ^heap.Bytes:
		raw := make([]u8, len(x), alloc)
		copy(raw, x[:])
		g.nodes[my_idx] = SharedNode{kind = .Bytes, raw_bytes = raw}
		return my_idx, "", true

	case ^heap.StringBuilder:
		raw := make([]u8, len(x.buf), alloc)
		copy(raw, x.buf[:])
		g.nodes[my_idx] = SharedNode{kind = .StringBuilder, raw_bytes = raw}
		return my_idx, "", true

	case ^heap.Struct:
		// Preserve exact `0 ..< x.count` inline field slot indices!
		total := heap.struct_total_fields(x)
		fields := make([]SharedField, total, alloc)
		pos := 0
		for i in 0 ..< x.count {
			cidx, cerr, cok := marshal_shared_node_rec(vm, x.inline[i].val, g, visited, allow_unshareable_skip)
			if !cok do return -1, cerr, false
			fields[pos] = SharedField{
				name     = strings.clone(x.inline[i].name, alloc),
				node_idx = cidx,
			}
			pos += 1
		}
		if len(x.overflow) > 0 {
			for k, fv in x.overflow {
				cidx, cerr, cok := marshal_shared_node_rec(vm, fv, g, visited, allow_unshareable_skip)
				if !cok do return -1, cerr, false
				fields[pos] = SharedField{
					name     = strings.clone(k, alloc),
					node_idx = cidx,
				}
				pos += 1
			}
		}
		g.nodes[my_idx] = SharedNode{
			kind    = .Struct,
			str_val = strings.clone(x.type_name, alloc),
			fields  = fields,
		}
		return my_idx, "", true

	case ^heap.Variant:
		ch := make([]int, len(x.fields), alloc)
		for fv, i in x.fields {
			cidx, cerr, cok := marshal_shared_node_rec(vm, fv, g, visited, allow_unshareable_skip)
			if !cok do return -1, cerr, false
			ch[i] = cidx
		}
		g.nodes[my_idx] = SharedNode{
			kind     = .Variant,
			str_val  = strings.clone(x.tag, alloc),
			children = ch,
		}
		return my_idx, "", true

	case ^heap.Map:
		ch := make([dynamic]int, 0, x.live_count * 2, context.temp_allocator)
		for entry in x.entries {
			if !entry.active do continue
			ki, kerr, kok := marshal_shared_node_rec(vm, entry.key, g, visited, allow_unshareable_skip)
			if !kok do return -1, kerr, false
			vi, verr, vok := marshal_shared_node_rec(vm, entry.value, g, visited, allow_unshareable_skip)
			if !vok do return -1, verr, false
			append(&ch, ki, vi)
		}
		owned_ch := make([]int, len(ch), alloc)
		copy(owned_ch, ch[:])
		g.nodes[my_idx] = SharedNode{
			kind      = .Map,
			bool_flag = x.is_mutable,
			children  = owned_ch,
		}
		return my_idx, "", true

	case ^heap.Set:
		ch := make([dynamic]int, 0, x.live_count, context.temp_allocator)
		for entry in x.elems {
			if !entry.active do continue
			ei, eerr, eok := marshal_shared_node_rec(vm, entry.elem, g, visited, allow_unshareable_skip)
			if !eok do return -1, eerr, false
			append(&ch, ei)
		}
		owned_ch := make([]int, len(ch), alloc)
		copy(owned_ch, ch[:])
		g.nodes[my_idx] = SharedNode{
			kind      = .Set,
			bool_flag = x.is_mutable,
			children  = owned_ch,
		}
		return my_idx, "", true

	case ^heap.Closure:
		ch := make([]int, len(x.captures), alloc)
		for cv, i in x.captures {
			cidx, cerr, cok := marshal_shared_node_rec(vm, cv, g, visited, allow_unshareable_skip)
			if !cok do return -1, cerr, false
			ch[i] = cidx
		}
		g.nodes[my_idx] = SharedNode{
			kind         = .Closure,
			func_pc      = x.func_pc,
			cached_arity = x.cached_arity,
			children     = ch,
		}
		return my_idx, "", true

	case ^heap.Cell:
		cidx, cerr, cok := marshal_shared_node_rec(vm, x.value, g, visited, allow_unshareable_skip)
		if !cok do return -1, cerr, false
		ch := make([]int, 1, alloc)
		ch[0] = cidx
		g.nodes[my_idx] = SharedNode{kind = .Cell, children = ch}
		return my_idx, "", true

	case ^heap.Regex:
		g.nodes[my_idx] = SharedNode{
			kind    = .Regex,
			str_val = strings.clone(x.pattern, alloc),
			str_aux = strings.clone(x.flags, alloc),
		}
		return my_idx, "", true

	case ^heap.ConcurrentHandle:
		if x.retain_fn != nil && x.ptr != nil {
			x.retain_fn(x.ptr)
		}
		g.nodes[my_idx] = SharedNode{
			kind       = .Concurrent,
			conc_kind  = x.kind,
			conc_ptr   = x.ptr,
			retain_fn  = x.retain_fn,
			release_fn = x.release_fn,
			format_fn  = x.format_fn,
		}
		return my_idx, "", true

	case ^heap.FileHandle, ^heap.ChildProcess, ^heap.NetSocket, ^heap.Iterator, ^heap.PriorityQueue, ^heap.FfiHandle:
		if allow_unshareable_skip {
			g.nodes[my_idx] = SharedNode{kind = .Primitive, prim = types.data(nil, nil)}
			return my_idx, "", true
		}
		return -1, "OS I/O handles and stateful iterators cannot be sent across threads (pass paths, data, or Channels instead)", false
	}
	return -1, "Unsupported value for cross-thread marshaling", false
}

materialize_shared_graph :: proc(vm: ^VM, g: ^SharedGraph, dst_alloc: mem.Allocator) -> types.Data {
	if g == nil || len(g.nodes) == 0 {
		return types.data(nil, nil)
	}
	cache := make(map[int]types.Data, allocator = context.temp_allocator)
	return materialize_shared_node_rec(vm, g, g.root_idx, &cache, dst_alloc)
}

materialize_shared_node_rec :: proc(
	vm: ^VM,
	g: ^SharedGraph,
	idx: int,
	cache: ^map[int]types.Data,
	dst_alloc: mem.Allocator,
) -> types.Data {
	if idx < 0 || idx >= len(g.nodes) {
		return types.data(nil, nil)
	}
	if existing, ok := cache[idx]; ok {
		return existing
	}
	n := &g.nodes[idx]
	switch n.kind {
	case .Primitive:
		if n.prim.kind == string {
			return types.Data{kind = string, value = strings.clone(n.prim.value.(string), dst_alloc)}
		}
		return n.prim

	case .OptNone:
		return alloc_none_variant(vm)

	case .OptSome:
		inner := materialize_shared_node_rec(vm, g, n.children[0], cache, dst_alloc) if len(n.children) > 0 else types.data(nil, nil)
		return alloc_some_variant(vm, inner)

	case .ResOk:
		inner := materialize_shared_node_rec(vm, g, n.children[0], cache, dst_alloc) if len(n.children) > 0 else types.data(nil, nil)
		return alloc_ok_variant(vm, inner)

	case .ResErr:
		inner := materialize_shared_node_rec(vm, g, n.children[0], cache, dst_alloc) if len(n.children) > 0 else types.data(nil, nil)
		return alloc_err_variant(vm, inner)

	case .List:
		lst := new(heap.List)
		lst^ = make(heap.List, len(n.children))
		id := alloc_heap_obj(vm, lst)
		res := types.data(types.ref(id), nil)
		cache[idx] = res
		for cidx, i in n.children {
			lst[i] = materialize_shared_node_rec(vm, g, cidx, cache, dst_alloc)
		}
		return res

	case .Array:
		arr := new(heap.Array)
		arr^ = make(heap.Array, len(n.children))
		id := alloc_heap_obj(vm, arr)
		res := types.data(types.ref(id), nil)
		cache[idx] = res
		for cidx, i in n.children {
			arr[i] = materialize_shared_node_rec(vm, g, cidx, cache, dst_alloc)
		}
		return res

	case .ArrayBuffer:
		ab := new(heap.ArrayBuffer)
		ab.elems = make([dynamic]types.Data, len(n.children))
		id := alloc_heap_obj(vm, ab)
		res := types.data(types.ref(id), nil)
		cache[idx] = res
		for cidx, i in n.children {
			ab.elems[i] = materialize_shared_node_rec(vm, g, cidx, cache, dst_alloc)
		}
		return res

	case .Deque:
		dq, res := alloc_deque_obj(vm, max(8, len(n.children)))
		cache[idx] = res
		for cidx in n.children {
			deque_push_back(dq, materialize_shared_node_rec(vm, g, cidx, cache, dst_alloc))
		}
		return res

	case .Bytes:
		res := make_bytes_from_slice(vm, n.raw_bytes)
		cache[idx] = res
		return res

	case .StringBuilder:
		sb := new(heap.StringBuilder)
		sb.buf = make([dynamic]u8, len(n.raw_bytes))
		copy(sb.buf[:], n.raw_bytes)
		id := alloc_heap_obj(vm, sb)
		res := types.data(types.ref(id), nil)
		cache[idx] = res
		return res

	case .Struct:
		s := alloc_struct_raw(vm, strings.clone(n.str_val, dst_alloc))
		id := alloc_heap_obj(vm, s)
		res := types.data(types.ref(id), nil)
		cache[idx] = res
		for sf in n.fields {
			fv := materialize_shared_node_rec(vm, g, sf.node_idx, cache, dst_alloc)
			if types.has_heap_ref(fv) {
				s.has_refs = true
			}
			heap.struct_set(s, strings.clone(sf.name, dst_alloc), fv)
		}
		return res

	case .Variant:
		tag_s := strings.clone(n.str_val, dst_alloc)
		if len(n.children) == 0 && tag_s == "Option#None" {
			return alloc_none_variant(vm)
		}
		if len(n.children) == 1 && (tag_s == "Option#Some" || tag_s == "Result#Ok" || tag_s == "Result#Err") {
			child := materialize_shared_node_rec(vm, g, n.children[0], cache, dst_alloc)
			switch tag_s {
			case "Option#Some": return alloc_some_variant(vm, child)
			case "Result#Ok":   return alloc_ok_variant(vm, child)
			case "Result#Err":  return alloc_err_variant(vm, child)
			}
		}
		v := alloc_variant_raw(vm, tag_s, len(n.children))
		id := alloc_heap_obj(vm, v)
		res := types.data(types.ref(id), nil)
		cache[idx] = res
		for cidx, i in n.children {
			v.fields[i] = materialize_shared_node_rec(vm, g, cidx, cache, dst_alloc)
		}
		return res

	case .Map:
		m, res := alloc_map_obj(vm, n.bool_flag, len(n.children) / 2)
		cache[idx] = res
		pairs := len(n.children) / 2
		for p in 0 ..< pairs {
			kv := materialize_shared_node_rec(vm, g, n.children[p * 2], cache, dst_alloc)
			vv := materialize_shared_node_rec(vm, g, n.children[p * 2 + 1], cache, dst_alloc)
			_, _ = map_put_internal(vm, m, kv, vv)
		}
		return res

	case .Set:
		s, res := alloc_set_obj(vm, n.bool_flag, len(n.children))
		cache[idx] = res
		for cidx in n.children {
			ev := materialize_shared_node_rec(vm, g, cidx, cache, dst_alloc)
			_ = set_add_internal(vm, s, ev)
		}
		return res

	case .Closure:
		c := new(heap.Closure)
		c.func_pc = n.func_pc
		c.cached_arity = n.cached_arity
		if len(n.children) > 0 {
			c.captures = make([dynamic]types.Data, len(n.children))
		}
		id := alloc_heap_obj(vm, c)
		res := types.data(types.ref(id), nil)
		cache[idx] = res
		for cidx, i in n.children {
			c.captures[i] = materialize_shared_node_rec(vm, g, cidx, cache, dst_alloc)
		}
		return res

	case .Cell:
		cell := new(heap.Cell)
		id := alloc_heap_obj(vm, cell)
		res := types.data(types.ref(id), nil)
		cache[idx] = res
		if len(n.children) > 0 {
			cell.value = materialize_shared_node_rec(vm, g, n.children[0], cache, dst_alloc)
		}
		return res

	case .Regex:
		re_ref, _, ok_re := compile_regex_obj(vm, n.str_val, n.str_aux, dst_alloc)
		if !ok_re {
			return types.data(nil, nil)
		}
		cache[idx] = re_ref
		return re_ref

	case .Concurrent:
		if n.retain_fn != nil && n.conc_ptr != nil {
			n.retain_fn(n.conc_ptr)
		}
		ch := new(heap.ConcurrentHandle)
		ch.kind = n.conc_kind
		ch.ptr = n.conc_ptr
		ch.retain_fn = n.retain_fn
		ch.release_fn = n.release_fn
		ch.format_fn = n.format_fn
		id := alloc_heap_obj(vm, ch)
		res := types.data(types.ref(id), nil)
		cache[idx] = res
		return res
	}
	return types.data(nil, nil)
}

// ============================================================================
// 2. Worker-VM Environment Snapshot (`Task.spawn` & `Task.parMap`)
// ============================================================================

SharedEnvSnapshot :: struct {
	alloc:             mem.Allocator,
	graph:             ^SharedGraph,
	fn_node_idx:       int,
	mem_node_indices:  []int,
	item_node_indices: []int,
	sym_names:         []string,
	sym_slots:         []int,
	next_slot:         int,
	program:           ^[dynamic]^inst.Instruction,
	methods:           map[string]int,
	const_pool:        []heap.ConstEntry,
	capture_stdout:    bool,
	init_worker_fn:    InitWorkerProc,
	exec_until_fn:     ExecUntilProc,
	destroy_worker_fn: DestroyWorkerProc,
}

capture_worker_env_snapshot :: proc(
	parent_vm: ^VM,
	fn_val: types.Data,
	extra_items: []types.Data,
	alloc: mem.Allocator,
) -> (^SharedEnvSnapshot, string, bool) {
	assert_msg(fn_val.kind == types.ref, "Task function argument is not callable", parent_vm, alloc)
	_, is_cl := heap_at(parent_vm, i64(fn_val.value.(types.ref))).(^heap.Closure)
	assert_msg(is_cl, "Task function argument is not a closure", parent_vm, alloc)

	g := new(SharedGraph, alloc)
	g.alloc = alloc
	g.nodes = make([dynamic]SharedNode, 0, 16 + len(parent_vm.memory) + len(extra_items), alloc)

	visited := make(map[i64]int, allocator = context.temp_allocator)
	fn_idx, ferr, fok := marshal_shared_node_rec(parent_vm, fn_val, g, &visited, false)
	if !fok {
		free_shared_graph(g)
		return nil, ferr, false
	}
	g.root_idx = fn_idx

	mem_indices := make([]int, len(parent_vm.memory), alloc)
	for mval, i in parent_vm.memory {
		midx, _, mok := marshal_shared_node_rec(parent_vm, mval, g, &visited, true)
		mem_indices[i] = midx if mok else -1
	}

	var_item_indices: []int = nil
	if len(extra_items) > 0 {
		var_item_indices = make([]int, len(extra_items), alloc)
		for item, i in extra_items {
			iidx, ierr, iok := marshal_shared_node_rec(parent_vm, item, g, &visited, false)
			if !iok {
				delete(var_item_indices, alloc)
				delete(mem_indices, alloc)
				free_shared_graph(g)
				return nil, ierr, false
			}
			var_item_indices[i] = iidx
		}
	}

	sym_count := len(parent_vm.symbols)
	sym_names := make([]string, sym_count, alloc)
	sym_slots := make([]int, sym_count, alloc)
	si := 0
	for k, slot in parent_vm.symbols {
		sym_names[si] = strings.clone(k, alloc)
		sym_slots[si] = slot
		si += 1
	}

	snap := new(SharedEnvSnapshot, alloc)
	snap.alloc = alloc
	snap.graph = g
	snap.fn_node_idx = fn_idx
	snap.mem_node_indices = mem_indices
	snap.item_node_indices = var_item_indices
	snap.sym_names = sym_names
	snap.sym_slots = sym_slots
	snap.next_slot = parent_vm.next_slot
	snap.program = parent_vm.program
	snap.methods = parent_vm.methods
	snap.const_pool = parent_vm.const_pool
	snap.capture_stdout = parent_vm.capture_stdout
	snap.init_worker_fn = parent_vm.init_worker_fn
	snap.exec_until_fn = parent_vm.exec_until_fn
	snap.destroy_worker_fn = parent_vm.destroy_worker_fn
	return snap, "", true
}

free_worker_env_snapshot :: proc(snap: ^SharedEnvSnapshot) {
	if snap == nil {
		return
	}
	alloc := snap.alloc
	for s in snap.sym_names {
		delete(s, alloc)
	}
	delete(snap.sym_names, alloc)
	delete(snap.sym_slots, alloc)
	if snap.item_node_indices != nil {
		delete(snap.item_node_indices, alloc)
	}
	delete(snap.mem_node_indices, alloc)
	free_shared_graph(snap.graph)
	free(snap, alloc)
}

hydrate_worker_vm_from_snapshot :: proc(
	worker: ^VM,
	snap: ^SharedEnvSnapshot,
	cache: ^map[int]types.Data,
	worker_alloc: mem.Allocator,
) -> types.Data {
	worker.program = snap.program
	worker.methods = snap.methods
	worker.const_pool = snap.const_pool
	worker.is_worker = true
	worker.test_mode = true
	worker.capture_stdout = snap.capture_stdout
	snap.init_worker_fn(worker, nil)

	worker.next_slot = snap.next_slot
	for i in 0 ..< len(snap.sym_names) {
		worker.symbols[strings.clone(snap.sym_names[i], worker_alloc)] = snap.sym_slots[i]
	}
	resize(&worker.memory, len(snap.mem_node_indices))
	for nidx, slot in snap.mem_node_indices {
		if nidx >= 0 {
			worker.memory[slot] = materialize_shared_node_rec(worker, snap.graph, nidx, cache, worker_alloc)
		} else {
			worker.memory[slot] = types.Data{}
		}
	}
	fn_val := materialize_shared_node_rec(worker, snap.graph, snap.fn_node_idx, cache, worker_alloc)
	gc_push_root(worker, fn_val)
	return fn_val
}

// ============================================================================
// 3. `Future[T]` / `Task` (`std.concurrent`)
// ============================================================================

FutureWaiter :: struct {
	futex: sync.Futex,
}

FutureCore :: struct {
	ref_count:   i64,
	alloc:       mem.Allocator,
	mu:          sync.Mutex,
	cond:        sync.Cond,
	th:          ^thread.Thread,
	snap:        ^SharedEnvSnapshot,
	result:      ^SharedGraph,
	err_msg:     string,
	done:        bool,
	failed:      bool,
	joined:      bool,
	race_waiter: [dynamic]^FutureWaiter,
}

retain_future_raw :: proc(ptr: rawptr) {
	if ptr == nil do return
	fc := (^FutureCore)(ptr)
	_ = intrinsics.atomic_add_explicit(&fc.ref_count, 1, .Relaxed)
}

join_future_thread_once :: proc(fc: ^FutureCore) {
	if fc == nil do return
	sync.mutex_lock(&fc.mu)
	if fc.joined || fc.th == nil {
		sync.mutex_unlock(&fc.mu)
		return
	}
	th := fc.th
	fc.th = nil
	fc.joined = true
	sync.mutex_unlock(&fc.mu)

	thread.destroy(th)
}

release_future_with_join_opt :: proc(ptr: rawptr, join_before_release: bool) {
	if ptr == nil do return
	fc := (^FutureCore)(ptr)
	if join_before_release {
		join_future_thread_once(fc)
	}
	prev := intrinsics.atomic_sub_explicit(&fc.ref_count, 1, .Acq_Rel)
	if prev == 1 {
		join_future_thread_once(fc)
		alloc := fc.alloc
		if fc.snap != nil {
			free_worker_env_snapshot(fc.snap)
			fc.snap = nil
		}
		if fc.result != nil {
			free_shared_graph(fc.result)
			fc.result = nil
		}
		if len(fc.err_msg) > 0 {
			delete(fc.err_msg, alloc)
		}
		delete(fc.race_waiter)
		free(fc, alloc)
	}
}

release_future_raw :: proc(ptr: rawptr) {
	release_future_with_join_opt(ptr, false)
}

format_future_raw :: proc(ptr: rawptr, b: ^strings.Builder) {
	fc := (^FutureCore)(ptr)
	sync.mutex_lock(&fc.mu)
	is_done := fc.done
	is_failed := fc.failed
	sync.mutex_unlock(&fc.mu)
	if !is_done {
		strings.write_string(b, "Future(pending)")
	} else if is_failed {
		strings.write_string(b, "Future(failed)")
	} else {
		strings.write_string(b, "Future(completed)")
	}
}

wrap_future_handle :: proc(vm: ^VM, fc: ^FutureCore) -> types.Data {
	ch := new(heap.ConcurrentHandle)
	ch.kind = .Future
	ch.ptr = rawptr(fc)
	ch.retain_fn = retain_future_raw
	ch.release_fn = release_future_raw
	ch.format_fn = format_future_raw
	id := alloc_heap_obj(vm, ch)
	return types.data(types.ref(id), nil)
}

future_worker_thread_proc :: proc(t: ^thread.Thread) {
	defer if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
		runtime.default_temp_allocator_destroy(auto_cast context.temp_allocator.data)
	}

	fc := (^FutureCore)(t.data)
	snap := fc.snap

	worker_arena := utils.make_arena()
	defer utils.destroy_arena(worker_arena)
	worker_alloc := virtual.arena_allocator(worker_arena)

	worker_vm: VM
	mat_cache := make(map[int]types.Data, allocator = worker_alloc)
	fn_val := hydrate_worker_vm_from_snapshot(&worker_vm, snap, &mat_cache, worker_alloc)

	empty_args: [0]types.Data
	res_val, ok_c := eval_callable_sync(&worker_vm, fn_val, empty_args[:], worker_alloc)

	res_graph: ^SharedGraph = nil
	err_s := ""
	failed := false
	if !ok_c || worker_vm.test_failed {
		failed = true
		msg := worker_vm.test_failure_msg if len(worker_vm.test_failure_msg) > 0 else "Task execution failed"
		err_s = strings.clone(msg, fc.alloc)
	} else {
		mg, merr, mok := marshal_shared_value(&worker_vm, res_val, fc.alloc, false)
		if !mok {
			failed = true
			err_s = strings.clone(merr, fc.alloc)
		} else {
			res_graph = mg
		}
	}

	snap.destroy_worker_fn(&worker_vm)

	sync.mutex_lock(&fc.mu)
	fc.result = res_graph
	fc.err_msg = err_s
	fc.failed = failed
	fc.done = true
	if fc.snap != nil {
		free_worker_env_snapshot(fc.snap)
		fc.snap = nil
	}
	sync.cond_broadcast(&fc.cond)
	for w in fc.race_waiter {
		intrinsics.atomic_store_explicit(&w.futex, 1, .Release)
		sync.futex_broadcast(&w.futex)
	}
	sync.mutex_unlock(&fc.mu)
}

spawn_future_task :: proc(vm: ^VM, fn_val: types.Data, allocator: mem.Allocator) -> types.Data {
	snap, serr, sok := capture_worker_env_snapshot(vm, fn_val, nil, context.allocator)
	assert_msg(sok, serr, vm, allocator)

	fc := new(FutureCore, context.allocator)
	fc.ref_count = 1
	fc.alloc = context.allocator
	fc.snap = snap
	fc.race_waiter = make([dynamic]^FutureWaiter, 0, 2, context.allocator)

	th := thread.create(future_worker_thread_proc)
	assert_msg(th != nil, "Failed to spawn OS worker thread", vm, allocator)
	th.data = rawptr(fc)
	th.init_context = context
	fc.th = th

	// Retain a reference in `vm.spawned_futures` so VM teardown always joins live worker threads
	// before freeing bytecode/arena memory.
	retain_future_raw(rawptr(fc))
	vm.release_future_fn = release_future_with_join_opt
	append(&vm.spawned_futures, rawptr(fc))

	thread.start(th)
	return wrap_future_handle(vm, fc)
}

make_resolved_future :: proc(vm: ^VM, val: types.Data, allocator: mem.Allocator) -> types.Data {
	mg, merr, mok := marshal_shared_value(vm, val, context.allocator, false)
	assert_msg(mok, merr, vm, allocator)

	fc := new(FutureCore, context.allocator)
	fc.ref_count = 1
	fc.alloc = context.allocator
	fc.result = mg
	fc.done = true
	fc.joined = true
	fc.race_waiter = make([dynamic]^FutureWaiter, 0, 0, context.allocator)
	return wrap_future_handle(vm, fc)
}

await_future_internal :: proc(
	vm: ^VM,
	fc: ^FutureCore,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (val: types.Data, timed_out: bool, failed: bool, err_msg: string) {
	sync.mutex_lock(&fc.mu)
	if !fc.done {
		if timeout_ms == 0 {
			sync.mutex_unlock(&fc.mu)
			return types.Data{}, true, false, ""
		}
		if timeout_ms < 0 {
			for !fc.done {
				sync.cond_wait(&fc.cond, &fc.mu)
			}
		} else {
			start := time.tick_now()
			limit_ns := i64(timeout_ms) * 1_000_000
			for !fc.done {
				rem_ns := limit_ns - i64(time.duration_nanoseconds(time.tick_since(start)))
				if rem_ns <= 0 {
					break
				}
				_ = sync.cond_wait_with_timeout(&fc.cond, &fc.mu, time.Duration(rem_ns))
			}
			if !fc.done {
				sync.mutex_unlock(&fc.mu)
				return types.Data{}, true, false, ""
			}
		}
	}
	is_failed := fc.failed
	emsg := strings.clone(fc.err_msg, allocator) if is_failed else ""
	res_g := fc.result
	sync.mutex_unlock(&fc.mu)

	join_future_thread_once(fc)

	if is_failed {
		return types.Data{}, false, true, emsg
	}
	return materialize_shared_graph(vm, res_g, allocator), false, false, ""
}

// Parallel work-stealing `Task.parMap` / `Task.parForeach`
ParMapJob :: struct {
	alloc:       mem.Allocator,
	snap:        ^SharedEnvSnapshot,
	total_items: int,
	next_idx:    int,
	discard_res: bool,
	results:     []^SharedGraph,
	mu:          sync.Mutex,
	failed:      bool,
	err_msg:     string,
}

par_map_worker_proc :: proc(t: ^thread.Thread) {
	defer if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
		runtime.default_temp_allocator_destroy(auto_cast context.temp_allocator.data)
	}

	job := (^ParMapJob)(t.data)
	snap := job.snap

	worker_arena := utils.make_arena()
	defer utils.destroy_arena(worker_arena)
	worker_alloc := virtual.arena_allocator(worker_arena)

	worker_vm: VM
	base_cache := make(map[int]types.Data, allocator = worker_alloc)
	fn_val := hydrate_worker_vm_from_snapshot(&worker_vm, snap, &base_cache, worker_alloc)

	for {
		if intrinsics.atomic_load_explicit(&job.failed, .Acquire) {
			break
		}
		idx := intrinsics.atomic_add_explicit(&job.next_idx, 1, .Relaxed)
		if idx >= job.total_items {
			break
		}
		item_cache := make(map[int]types.Data, allocator = worker_alloc)
		item_val := materialize_shared_node_rec(&worker_vm, snap.graph, snap.item_node_indices[idx], &item_cache, worker_alloc)
		call_arg := [1]types.Data{item_val}
		res_val, ok_c := eval_callable_sync(&worker_vm, fn_val, call_arg[:], worker_alloc)
		if !ok_c || worker_vm.test_failed {
			sync.mutex_lock(&job.mu)
			if !job.failed {
				job.failed = true
				msg := worker_vm.test_failure_msg if len(worker_vm.test_failure_msg) > 0 else "Task.parMap worker failed"
				job.err_msg = strings.clone(msg, job.alloc)
			}
			sync.mutex_unlock(&job.mu)
			break
		}
		if !job.discard_res {
			mg, merr, mok := marshal_shared_value(&worker_vm, res_val, job.alloc, false)
			if !mok {
				sync.mutex_lock(&job.mu)
				if !job.failed {
					job.failed = true
					job.err_msg = strings.clone(merr, job.alloc)
				}
				sync.mutex_unlock(&job.mu)
				break
			}
			job.results[idx] = mg
		}
		if worker_vm.gc_inhibit == 0 && worker_vm.heap.live_count >= worker_vm.gc_threshold {
			collect_garbage(&worker_vm)
		}
	}

	snap.destroy_worker_fn(&worker_vm)
}

run_par_map_internal :: proc(
	vm: ^VM,
	items: []types.Data,
	fn_val: types.Data,
	requested_workers: int,
	discard_res: bool,
	allocator: mem.Allocator,
) -> types.Data {
	n := len(items)
	if n == 0 {
		// Still validate callable
		assert_msg(fn_val.kind == types.ref, "Task.parMap expects a function", vm, allocator)
		_, is_cl := heap_at(vm, i64(fn_val.value.(types.ref))).(^heap.Closure)
		assert_msg(is_cl, "Task.parMap expects a function", vm, allocator)
		return types.data(nil, nil) if discard_res else make_list_from_slice(vm, nil)
	}

	cpu_cores := max(1, os.get_processor_core_count())
	num_workers := requested_workers if requested_workers > 0 else cpu_cores
	num_workers = min(n, max(1, min(num_workers, 64)))

	snap, serr, sok := capture_worker_env_snapshot(vm, fn_val, items, context.allocator)
	assert_msg(sok, serr, vm, allocator)
	defer free_worker_env_snapshot(snap)

	results: []^SharedGraph = nil
	if !discard_res {
		results = make([]^SharedGraph, n, context.allocator)
	}
	defer if results != nil {
		for g in results {
			if g != nil {
				free_shared_graph(g)
			}
		}
		delete(results, context.allocator)
	}

	job := ParMapJob{
		alloc       = context.allocator,
		snap        = snap,
		total_items = n,
		next_idx    = 0,
		discard_res = discard_res,
		results     = results,
	}

	threads := make([]^thread.Thread, num_workers, context.allocator)
	defer delete(threads, context.allocator)

	started := 0
	for i in 0 ..< num_workers {
		th := thread.create(par_map_worker_proc)
		if th == nil do break
		th.data = rawptr(&job)
		th.init_context = context
		threads[started] = th
		thread.start(th)
		started += 1
	}
	for i in 0 ..< started {
		thread.destroy(threads[i])
	}

	if job.failed {
		emsg := strings.clone(job.err_msg, allocator)
		delete(job.err_msg, context.allocator)
		if vm.test_mode {
			record_user_assertion_failure(vm, emsg, allocator)
			return types.data(nil, nil)
		}
		assert_msg(false, emsg, vm, allocator)
	}

	if discard_res {
		return types.data(nil, nil)
	}
	out := make([]types.Data, n, allocator)
	for i in 0 ..< n {
		out[i] = materialize_shared_graph(vm, results[i], allocator)
	}
	return make_list_from_slice(vm, out)
}

// ============================================================================
// 4. `Channel[T]` (`std.concurrent`) — Unbounded, Bounded & Rendezvous MPMC
// ============================================================================

SelectWaiter :: struct {
	futex: sync.Futex,
}

RendezvousOffer :: struct {
	graph:        ^SharedGraph,
	taken:        bool,
	closed_abort: bool,
	cond:         sync.Cond,
}

RendezvousRecvSlot :: struct {
	graph:        ^SharedGraph,
	filled:       bool,
	closed_abort: bool,
	cond:         sync.Cond,
}

ChannelCore :: struct {
	ref_count:          i64,
	alloc:              mem.Allocator,
	capacity:           int, // < 0 = unbounded, 0 = rendezvous, > 0 = bounded
	mu:                 sync.Mutex,
	not_empty:          sync.Cond,
	not_full:           sync.Cond,
	closed:             bool,
	queue:              [dynamic]^SharedGraph,
	q_head:             int,
	rendezvous_senders: [dynamic]^RendezvousOffer,
	rendezvous_recvs:   [dynamic]^RendezvousRecvSlot,
	select_waiters:     [dynamic]^SelectWaiter,
}

retain_channel_raw :: proc(ptr: rawptr) {
	if ptr == nil do return
	cc := (^ChannelCore)(ptr)
	_ = intrinsics.atomic_add_explicit(&cc.ref_count, 1, .Relaxed)
}

release_channel_raw :: proc(ptr: rawptr) {
	if ptr == nil do return
	cc := (^ChannelCore)(ptr)
	prev := intrinsics.atomic_sub_explicit(&cc.ref_count, 1, .Acq_Rel)
	if prev == 1 {
		alloc := cc.alloc
		for i in cc.q_head ..< len(cc.queue) {
			if cc.queue[i] != nil {
				free_shared_graph(cc.queue[i])
			}
		}
		delete(cc.queue)
		delete(cc.rendezvous_senders)
		delete(cc.rendezvous_recvs)
		delete(cc.select_waiters)
		free(cc, alloc)
	}
}

format_channel_raw :: proc(ptr: rawptr, b: ^strings.Builder) {
	cc := (^ChannelCore)(ptr)
	sync.mutex_lock(&cc.mu)
	sz := (len(cc.queue) - cc.q_head) + len(cc.rendezvous_senders)
	cl := cc.closed
	cap_v := cc.capacity
	sync.mutex_unlock(&cc.mu)
	state := "closed" if cl else "open"
	if cap_v < 0 {
		fmt.sbprintf(b, "Channel(unbounded, size=%d, %s)", sz, state)
	} else {
		fmt.sbprintf(b, "Channel(cap=%d, size=%d, %s)", cap_v, sz, state)
	}
}

alloc_channel_handle :: proc(vm: ^VM, capacity: int) -> types.Data {
	cc := new(ChannelCore, context.allocator)
	cc.ref_count = 1
	cc.alloc = context.allocator
	cc.capacity = capacity
	if capacity != 0 {
		init_cap := 16 if capacity < 0 else min(capacity, 64)
		cc.queue = make([dynamic]^SharedGraph, 0, init_cap, context.allocator)
	}
	cc.rendezvous_senders = make([dynamic]^RendezvousOffer, 0, 2, context.allocator)
	cc.rendezvous_recvs = make([dynamic]^RendezvousRecvSlot, 0, 2, context.allocator)
	cc.select_waiters = make([dynamic]^SelectWaiter, 0, 2, context.allocator)

	ch := new(heap.ConcurrentHandle)
	ch.kind = .Channel
	ch.ptr = rawptr(cc)
	ch.retain_fn = retain_channel_raw
	ch.release_fn = release_channel_raw
	ch.format_fn = format_channel_raw
	id := alloc_heap_obj(vm, ch)
	return types.data(types.ref(id), nil)
}

notify_channel_select_waiters_locked :: proc(cc: ^ChannelCore) {
	for w in cc.select_waiters {
		intrinsics.atomic_store_explicit(&w.futex, 1, .Release)
		sync.futex_broadcast(&w.futex)
	}
}

channel_compact_queue_locked :: proc(cc: ^ChannelCore) {
	if cc.q_head >= 64 && cc.q_head * 2 >= len(cc.queue) {
		rem := len(cc.queue) - cc.q_head
		if rem > 0 {
			copy(cc.queue[:rem], cc.queue[cc.q_head:])
		}
		resize(&cc.queue, rem)
		cc.q_head = 0
	}
}

channel_close_internal :: proc(cc: ^ChannelCore) {
	sync.mutex_lock(&cc.mu)
	if !cc.closed {
		cc.closed = true
		for offer in cc.rendezvous_senders {
			offer.closed_abort = true
			sync.cond_signal(&offer.cond)
		}
		clear(&cc.rendezvous_senders)
		for rslot in cc.rendezvous_recvs {
			rslot.closed_abort = true
			sync.cond_signal(&rslot.cond)
		}
		clear(&cc.rendezvous_recvs)
		sync.cond_broadcast(&cc.not_empty)
		sync.cond_broadcast(&cc.not_full)
		notify_channel_select_waiters_locked(cc)
	}
	sync.mutex_unlock(&cc.mu)
}

// `timeout_ms`: `< 0` = block indefinitely, `0` = non-blocking `trySend`, `> 0` = timed wait.
channel_send_internal :: proc(
	vm: ^VM,
	cc: ^ChannelCore,
	val: types.Data,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (sent: bool, closed_err: bool, err_msg: string) {
	mg, merr, mok := marshal_shared_value(vm, val, cc.alloc, false)
	if !mok {
		return false, false, strings.clone(merr, allocator)
	}

	sync.mutex_lock(&cc.mu)
	if cc.closed {
		sync.mutex_unlock(&cc.mu)
		free_shared_graph(mg)
		return false, true, "channel is closed"
	}

	// Rendezvous (`capacity == 0`)
	if cc.capacity == 0 {
		if len(cc.rendezvous_recvs) > 0 {
			rslot := cc.rendezvous_recvs[0]
			ordered_remove(&cc.rendezvous_recvs, 0)
			rslot.graph = mg
			rslot.filled = true
			sync.cond_signal(&rslot.cond)
			sync.mutex_unlock(&cc.mu)
			return true, false, ""
		}
		if timeout_ms == 0 {
			sync.mutex_unlock(&cc.mu)
			free_shared_graph(mg)
			return false, false, ""
		}
		offer := RendezvousOffer{graph = mg}
		append(&cc.rendezvous_senders, &offer)
		sync.cond_signal(&cc.not_empty)
		notify_channel_select_waiters_locked(cc)

		if timeout_ms < 0 {
			for !offer.taken && !offer.closed_abort {
				sync.cond_wait(&offer.cond, &cc.mu)
			}
		} else {
			start := time.tick_now()
			limit_ns := i64(timeout_ms) * 1_000_000
			for !offer.taken && !offer.closed_abort {
				rem_ns := limit_ns - i64(time.duration_nanoseconds(time.tick_since(start)))
				if rem_ns <= 0 do break
				_ = sync.cond_wait_with_timeout(&offer.cond, &cc.mu, time.Duration(rem_ns))
			}
		}

		if offer.taken {
			sync.mutex_unlock(&cc.mu)
			return true, false, ""
		}
		// Remove unconsumed offer on timeout / close
		for sptr, idx in cc.rendezvous_senders {
			if sptr == &offer {
				ordered_remove(&cc.rendezvous_senders, idx)
				break
			}
		}
		was_closed := offer.closed_abort || cc.closed
		sync.mutex_unlock(&cc.mu)
		free_shared_graph(mg)
		return false, was_closed, "channel is closed" if was_closed else ""
	}

	// Bounded (`capacity > 0`) or Unbounded (`capacity < 0`)
	if cc.capacity > 0 && (len(cc.queue) - cc.q_head) >= cc.capacity {
		if timeout_ms == 0 {
			sync.mutex_unlock(&cc.mu)
			free_shared_graph(mg)
			return false, false, ""
		}
		if timeout_ms < 0 {
			for !cc.closed && (len(cc.queue) - cc.q_head) >= cc.capacity {
				sync.cond_wait(&cc.not_full, &cc.mu)
			}
		} else {
			start := time.tick_now()
			limit_ns := i64(timeout_ms) * 1_000_000
			for !cc.closed && (len(cc.queue) - cc.q_head) >= cc.capacity {
				rem_ns := limit_ns - i64(time.duration_nanoseconds(time.tick_since(start)))
				if rem_ns <= 0 do break
				_ = sync.cond_wait_with_timeout(&cc.not_full, &cc.mu, time.Duration(rem_ns))
			}
		}
		if cc.closed {
			sync.mutex_unlock(&cc.mu)
			free_shared_graph(mg)
			return false, true, "channel is closed"
		}
		if (len(cc.queue) - cc.q_head) >= cc.capacity {
			sync.mutex_unlock(&cc.mu)
			free_shared_graph(mg)
			return false, false, ""
		}
	}

	append(&cc.queue, mg)
	sync.cond_signal(&cc.not_empty)
	notify_channel_select_waiters_locked(cc)
	sync.mutex_unlock(&cc.mu)
	return true, false, ""
}

channel_try_pop_locked :: proc(cc: ^ChannelCore) -> (^SharedGraph, bool) {
	if cc.capacity == 0 {
		if len(cc.rendezvous_senders) > 0 {
			offer := cc.rendezvous_senders[0]
			ordered_remove(&cc.rendezvous_senders, 0)
			g := offer.graph
			offer.graph = nil
			offer.taken = true
			sync.cond_signal(&offer.cond)
			return g, true
		}
		return nil, false
	}
	if cc.q_head < len(cc.queue) {
		g := cc.queue[cc.q_head]
		cc.queue[cc.q_head] = nil
		cc.q_head += 1
		channel_compact_queue_locked(cc)
		sync.cond_signal(&cc.not_full)
		return g, true
	}
	return nil, false
}

channel_recv_graph :: proc(cc: ^ChannelCore, timeout_ms: int) -> (^SharedGraph, bool) {
	sync.mutex_lock(&cc.mu)
	if g, ok := channel_try_pop_locked(cc); ok {
		sync.mutex_unlock(&cc.mu)
		return g, true
	}
	if cc.closed || timeout_ms == 0 {
		sync.mutex_unlock(&cc.mu)
		return nil, false
	}

	if cc.capacity == 0 {
		rslot := RendezvousRecvSlot{}
		append(&cc.rendezvous_recvs, &rslot)
		if timeout_ms < 0 {
			for !rslot.filled && !rslot.closed_abort {
				sync.cond_wait(&rslot.cond, &cc.mu)
			}
		} else {
			start := time.tick_now()
			limit_ns := i64(timeout_ms) * 1_000_000
			for !rslot.filled && !rslot.closed_abort {
				rem_ns := limit_ns - i64(time.duration_nanoseconds(time.tick_since(start)))
				if rem_ns <= 0 do break
				_ = sync.cond_wait_with_timeout(&rslot.cond, &cc.mu, time.Duration(rem_ns))
			}
		}
		if rslot.filled {
			sync.mutex_unlock(&cc.mu)
			return rslot.graph, true
		}
		for rptr, idx in cc.rendezvous_recvs {
			if rptr == &rslot {
				ordered_remove(&cc.rendezvous_recvs, idx)
				break
			}
		}
		sync.mutex_unlock(&cc.mu)
		return nil, false
	}

	if timeout_ms < 0 {
		for cc.q_head >= len(cc.queue) && !cc.closed {
			sync.cond_wait(&cc.not_empty, &cc.mu)
		}
	} else {
		start := time.tick_now()
		limit_ns := i64(timeout_ms) * 1_000_000
		for cc.q_head >= len(cc.queue) && !cc.closed {
			rem_ns := limit_ns - i64(time.duration_nanoseconds(time.tick_since(start)))
			if rem_ns <= 0 do break
			_ = sync.cond_wait_with_timeout(&cc.not_empty, &cc.mu, time.Duration(rem_ns))
		}
	}

	g, ok := channel_try_pop_locked(cc)
	sync.mutex_unlock(&cc.mu)
	return g, ok
}

// Invoked by `vm/iter_mod.odin` for `.ChannelRecv` iterators (`for msg <- ch do ...`).
channel_recv_for_iter :: proc(vm: ^VM, ch_data: types.Data, allocator: mem.Allocator) -> (types.Data, bool) {
	if ch_data.kind != types.ref {
		return types.Data{}, false
	}
	ch_obj, is_ch := heap_at(vm, i64(ch_data.value.(types.ref))).(^heap.ConcurrentHandle)
	if !is_ch || ch_obj == nil || ch_obj.kind != .Channel || ch_obj.ptr == nil {
		return types.Data{}, false
	}
	cc := (^ChannelCore)(ch_obj.ptr)
	g, ok := channel_recv_graph(cc, -1)
	if !ok || g == nil {
		return types.Data{}, false
	}
	defer free_shared_graph(g)
	return materialize_shared_graph(vm, g, allocator), true
}

// Multi-channel `Channel.select(channels, timeoutMs = -1): Option[(Int, Any)]`
g_select_rr_seed: u64

channel_select_internal :: proc(
	vm: ^VM,
	ch_items: []types.Data,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> types.Data {
	n := len(ch_items)
	if n == 0 {
		return alloc_none_variant(vm)
	}
	cores := make([]^ChannelCore, n, allocator)
	for item, i in ch_items {
		assert_msg(item.kind == types.ref, "Channel.select expects a sequence of Channels", vm, allocator)
		ch_h, is_ch := heap_at(vm, i64(item.value.(types.ref))).(^heap.ConcurrentHandle)
		assert_msg(is_ch && ch_h != nil && ch_h.kind == .Channel, "Channel.select expects a sequence of Channels", vm, allocator)
		cores[i] = (^ChannelCore)(ch_h.ptr)
	}

	start_tick := time.tick_now()
	limit_ns := i64(timeout_ms) * 1_000_000
	rr_offset := int(intrinsics.atomic_add_explicit(&g_select_rr_seed, 1, .Relaxed) % u64(n))

	waiter := SelectWaiter{}

	for {
		any_open := false
		for step in 0 ..< n {
			idx := (rr_offset + step) % n
			cc := cores[idx]
			sync.mutex_lock(&cc.mu)
			if g, ok := channel_try_pop_locked(cc); ok {
				sync.mutex_unlock(&cc.mu)
				val := materialize_shared_graph(vm, g, allocator)
				free_shared_graph(g)
				return alloc_some_variant(vm, alloc_tuple2(vm, types.data(i64(idx), nil), val))
			}
			if !cc.closed {
				any_open = true
			}
			sync.mutex_unlock(&cc.mu)
		}

		if !any_open || timeout_ms == 0 {
			return alloc_none_variant(vm)
		}
		if timeout_ms > 0 && i64(time.duration_nanoseconds(time.tick_since(start_tick))) >= limit_ns {
			return alloc_none_variant(vm)
		}

		// Register `waiter` on every unique open channel while re-checking for newly arrived messages.
		intrinsics.atomic_store_explicit(&waiter.futex, 0, .Release)
		registered_count := 0
		ready_idx := -1
		ready_g: ^SharedGraph = nil
		any_still_open := false

		for i in 0 ..< n {
			cc := cores[i]
			// Avoid duplicate registration if the same channel appears twice in `ch_items`
			dup := false
			for j in 0 ..< i {
				if cores[j] == cc {
					dup = true
					break
				}
			}
			sync.mutex_lock(&cc.mu)
			if ready_g == nil {
				if g, ok := channel_try_pop_locked(cc); ok {
					ready_idx = i
					ready_g = g
					sync.mutex_unlock(&cc.mu)
					break
				}
			}
			if !cc.closed {
				any_still_open = true
				if !dup {
					append(&cc.select_waiters, &waiter)
				}
			}
			sync.mutex_unlock(&cc.mu)
			registered_count = i + 1
		}

		if ready_g == nil && any_still_open {
			if timeout_ms < 0 {
				sync.futex_wait(&waiter.futex, 0)
			} else {
				rem_ns := limit_ns - i64(time.duration_nanoseconds(time.tick_since(start_tick)))
				if rem_ns > 0 {
					_ = sync.futex_wait_with_timeout(&waiter.futex, 0, time.Duration(rem_ns))
				}
			}
		}

		// Unregister `waiter` from all channels we attached to
		for i in 0 ..< registered_count {
			cc := cores[i]
			dup := false
			for j in 0 ..< i {
				if cores[j] == cc {
					dup = true
					break
				}
			}
			if dup do continue
			sync.mutex_lock(&cc.mu)
			for wptr, widx in cc.select_waiters {
				if wptr == &waiter {
					unordered_remove(&cc.select_waiters, widx)
					break
				}
			}
			sync.mutex_unlock(&cc.mu)
		}

		if ready_g != nil {
			val := materialize_shared_graph(vm, ready_g, allocator)
			free_shared_graph(ready_g)
			return alloc_some_variant(vm, alloc_tuple2(vm, types.data(i64(ready_idx), nil), val))
		}
		if !any_still_open {
			return alloc_none_variant(vm)
		}
	}
}

// ============================================================================
// 5. `Mutex` & `AtomicInt` (`std.sync`)
// ============================================================================

MutexCore :: struct {
	ref_count: i64,
	alloc:     mem.Allocator,
	mu:        sync.Mutex,
}

retain_mutex_raw :: proc(ptr: rawptr) {
	if ptr == nil do return
	mc := (^MutexCore)(ptr)
	_ = intrinsics.atomic_add_explicit(&mc.ref_count, 1, .Relaxed)
}

release_mutex_raw :: proc(ptr: rawptr) {
	if ptr == nil do return
	mc := (^MutexCore)(ptr)
	if intrinsics.atomic_sub_explicit(&mc.ref_count, 1, .Acq_Rel) == 1 {
		free(mc, mc.alloc)
	}
}

format_mutex_raw :: proc(ptr: rawptr, b: ^strings.Builder) {
	strings.write_string(b, "Mutex")
}

alloc_mutex_handle :: proc(vm: ^VM) -> types.Data {
	mc := new(MutexCore, context.allocator)
	mc.ref_count = 1
	mc.alloc = context.allocator

	ch := new(heap.ConcurrentHandle)
	ch.kind = .Mutex
	ch.ptr = rawptr(mc)
	ch.retain_fn = retain_mutex_raw
	ch.release_fn = release_mutex_raw
	ch.format_fn = format_mutex_raw
	id := alloc_heap_obj(vm, ch)
	return types.data(types.ref(id), nil)
}

AtomicIntCore :: struct {
	ref_count: i64,
	alloc:     mem.Allocator,
	val:       i64,
}

retain_atomic_int_raw :: proc(ptr: rawptr) {
	if ptr == nil do return
	ac := (^AtomicIntCore)(ptr)
	_ = intrinsics.atomic_add_explicit(&ac.ref_count, 1, .Relaxed)
}

release_atomic_int_raw :: proc(ptr: rawptr) {
	if ptr == nil do return
	ac := (^AtomicIntCore)(ptr)
	if intrinsics.atomic_sub_explicit(&ac.ref_count, 1, .Acq_Rel) == 1 {
		free(ac, ac.alloc)
	}
}

format_atomic_int_raw :: proc(ptr: rawptr, b: ^strings.Builder) {
	ac := (^AtomicIntCore)(ptr)
	cur := intrinsics.atomic_load_explicit(&ac.val, .Acquire)
	fmt.sbprintf(b, "AtomicInt(%d)", cur)
}

alloc_atomic_int_handle :: proc(vm: ^VM, initial: i64) -> types.Data {
	ac := new(AtomicIntCore, context.allocator)
	ac.ref_count = 1
	ac.alloc = context.allocator
	ac.val = initial

	ch := new(heap.ConcurrentHandle)
	ch.kind = .AtomicInt
	ch.ptr = rawptr(ac)
	ch.retain_fn = retain_atomic_int_raw
	ch.release_fn = release_atomic_int_raw
	ch.format_fn = format_atomic_int_raw
	id := alloc_heap_obj(vm, ch)
	return types.data(types.ref(id), nil)
}

// ============================================================================
// 6. `Poll` (`std.concurrent` / `std.io`) — Non-Blocking Pipe & Socket Multiplexing
// ============================================================================

poll_handles_internal :: proc(
	vm: ^VM,
	handles: []types.Data,
	check_writable: bool,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> types.Data {
	n := len(handles)
	if n == 0 {
		return alloc_ok_variant(vm, make_list_from_slice(vm, nil))
	}

	fhs := make([]^heap.FileHandle, n, allocator)
	nss := make([]^heap.NetSocket, n, allocator)
	pre_ready := make([]bool, n, allocator)
	any_pre_ready := false
	any_active := false

	for h, i in handles {
		if h.kind != types.ref {
			return alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", "Poll expects File, TcpStream, TcpListener, UdpSocket, UnixStream, or UnixListener handles", allocator))
		}
		obj := heap_at(vm, i64(h.value.(types.ref)))
		if fh, is_fh := obj.(^heap.FileHandle); is_fh {
			fhs[i] = fh
			if !fh.closed && fh.file != nil {
				any_active = true
				if !check_writable && fh.chunk_pos < len(fh.chunk) {
					pre_ready[i] = true
					any_pre_ready = true
				}
			}
		} else if ns, is_ns := obj.(^heap.NetSocket); is_ns {
			nss[i] = ns
			if !ns.closed && ns.sock_fd != 0 {
				any_active = true
				if !check_writable && ns.rx_pos < len(ns.rx_buf) {
					pre_ready[i] = true
					any_pre_ready = true
				}
			}
		} else {
			return alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", "Poll expects File, TcpStream, TcpListener, UdpSocket, UnixStream, or UnixListener handles", allocator))
		}
	}

	if !any_active {
		return alloc_ok_variant(vm, make_list_from_slice(vm, nil))
	}

	eff_timeout := 0 if any_pre_ready else timeout_ms
	ready_indices := make([dynamic]types.Data, 0, n, allocator)

	entries := make([]OsPollEntry, n, allocator)
	for i in 0 ..< n {
		if fh := fhs[i]; fh != nil {
			entries[i] = OsPollEntry{
				is_socket  = false,
				is_closed  = fh.closed || fh.file == nil,
				file       = fh.file,
				want_write = check_writable,
			}
		} else if ns := nss[i]; ns != nil {
			entries[i] = OsPollEntry{
				is_socket  = true,
				is_closed  = ns.closed || ns.sock_fd == 0,
				sock_fd    = ns.sock_fd,
				want_write = check_writable,
			}
		} else {
			entries[i] = OsPollEntry{is_closed = true}
		}
	}

	_, interrupted, err_s, ok_p := os_poll_entries(entries, eff_timeout)
	if !ok_p {
		return alloc_err_variant(vm, io_custom_error(vm, "Other", fmt.aprintf("poll() failed: %s", err_s, allocator = allocator), allocator))
	}
	if interrupted {
		dispatch_pending_vm_signals(vm, allocator)
	}
	for i in 0 ..< n {
		if pre_ready[i] || entries[i].rev_ready || entries[i].rev_hup {
			append(&ready_indices, types.data(i64(i), nil))
		}
	}

	dispatch_pending_vm_signals(vm, allocator)
	return alloc_ok_variant(vm, make_list_from_slice(vm, ready_indices[:]))
}

// ============================================================================
// 7. Module & Instance Dispatch (`Task`, `Future`, `Channel`, `Mutex`, `AtomicInt`, `Poll`)
// ============================================================================

handle_concurrent_module_get_member :: proc(vm: ^VM, tag: string, member: string) -> bool {
	if member == "toString" {
		name := tag[:strings.index_byte(tag, '#')]
		push(vm, types.Data{kind = string, value = name})
		return false
	}
	if (tag == "Task#Module" || tag == "Future#Module") && member == "yieldNow" {
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return false
		}
		thread.yield()
		push(vm, types.data(nil, nil))
		return false
	}
	fmt.eprintfln("Unknown %s member '%s'", tag, member)
	vm_fatal_exit(vm)
}

handle_task_or_future_module_invoke :: proc(
	vm: ^VM,
	tag: string,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if arity == 0 && method_name == "toString" {
		_ = pop(vm, allocator)
		name := tag[:strings.index_byte(tag, '#')]
		push(vm, types.Data{kind = string, value = name})
		return false
	}
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}

	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 && method_name == "yieldNow" {
		thread.yield()
		push(vm, types.data(nil, nil))
		return false
	}

	if arity == 1 {
		switch method_name {
		case "spawn", "apply":
			push(vm, spawn_future_task(vm, args[0], allocator))
			return false
		case "resolved", "successful":
			push(vm, make_resolved_future(vm, args[0], allocator))
			return false
		case "sleep":
			ms := max(0, utils.to_int(args[0].value))
			signal_aware_sleep(vm, ms * 1_000_000, allocator)
			push(vm, types.data(nil, nil))
			return false
		case "all":
			seq := extract_seq_slice(vm, args[0], allocator)
			out := make([]types.Data, len(seq), allocator)
			for fitem, i in seq {
				assert_msg(fitem.kind == types.ref, "Task.all expects a sequence of Futures", vm, allocator)
				fh, is_f := heap_at(vm, i64(fitem.value.(types.ref))).(^heap.ConcurrentHandle)
				assert_msg(is_f && fh != nil && fh.kind == .Future, "Task.all expects a sequence of Futures", vm, allocator)
				val, _, failed, emsg := await_future_internal(vm, (^FutureCore)(fh.ptr), -1, allocator)
				if failed {
					if vm.test_mode {
						record_user_assertion_failure(vm, emsg, allocator)
						return false
					}
					assert_msg(false, emsg, vm, allocator)
				}
				out[i] = val
			}
			push(vm, make_list_from_slice(vm, out))
			return false
		case "firstCompleted", "race":
			seq := extract_seq_slice(vm, args[0], allocator)
			res := wait_first_completed_future(vm, seq, -1, method_name == "race", allocator)
			if !vm.test_failed {
				push(vm, res)
			}
			return false
		}
	}

	if arity == 2 {
		switch method_name {
		case "parMap":
			seq := extract_seq_slice(vm, args[0], allocator)
			res := run_par_map_internal(vm, seq, args[1], 0, false, allocator)
			if !vm.test_failed {
				push(vm, res)
			}
			return false
		case "parForeach":
			seq := extract_seq_slice(vm, args[0], allocator)
			_ = run_par_map_internal(vm, seq, args[1], 0, true, allocator)
			if !vm.test_failed {
				push(vm, types.data(nil, nil))
			}
			return false
		case "firstCompleted":
			seq := extract_seq_slice(vm, args[0], allocator)
			tms := int(utils.to_int(args[1].value))
			res := wait_first_completed_future(vm, seq, tms, false, allocator)
			if !vm.test_failed {
				push(vm, res)
			}
			return false
		}
	}

	if arity == 3 {
		switch method_name {
		case "parMap":
			seq := extract_seq_slice(vm, args[0], allocator)
			workers := int(utils.to_int(args[2].value))
			res := run_par_map_internal(vm, seq, args[1], workers, false, allocator)
			if !vm.test_failed {
				push(vm, res)
			}
			return false
		case "parForeach":
			seq := extract_seq_slice(vm, args[0], allocator)
			workers := int(utils.to_int(args[2].value))
			_ = run_par_map_internal(vm, seq, args[1], workers, true, allocator)
			if !vm.test_failed {
				push(vm, types.data(nil, nil))
			}
			return false
		}
	}

	fmt.eprintfln("Unknown %s method: %s/%d", tag, method_name, arity)
	vm_fatal_exit(vm)
}

wait_first_completed_future :: proc(
	vm: ^VM,
	futures: []types.Data,
	timeout_ms: int,
	unwrap_value_only: bool,
	allocator: mem.Allocator,
) -> types.Data {
	n := len(futures)
	if n == 0 {
		assert_msg(!unwrap_value_only, "Future.race requires a non-empty sequence of Futures", vm, allocator)
		return alloc_none_variant(vm)
	}
	cores := make([]^FutureCore, n, allocator)
	for fitem, i in futures {
		assert_msg(fitem.kind == types.ref, "Expected a sequence of Futures", vm, allocator)
		fh, is_f := heap_at(vm, i64(fitem.value.(types.ref))).(^heap.ConcurrentHandle)
		assert_msg(is_f && fh != nil && fh.kind == .Future, "Expected a sequence of Futures", vm, allocator)
		cores[i] = (^FutureCore)(fh.ptr)
	}

	start_tick := time.tick_now()
	limit_ns := i64(timeout_ms) * 1_000_000
	waiter := FutureWaiter{}

	for {
		for fc, i in cores {
			sync.mutex_lock(&fc.mu)
			done := fc.done
			sync.mutex_unlock(&fc.mu)
			if done {
				val, _, failed, emsg := await_future_internal(vm, fc, 0, allocator)
				if failed {
					if vm.test_mode {
						record_user_assertion_failure(vm, emsg, allocator)
						return types.data(nil, nil)
					}
					assert_msg(false, emsg, vm, allocator)
				}
				if unwrap_value_only {
					return val
				}
				return alloc_some_variant(vm, alloc_tuple2(vm, types.data(i64(i), nil), val))
			}
		}

		if timeout_ms == 0 {
			return alloc_none_variant(vm)
		}
		if timeout_ms > 0 && i64(time.duration_nanoseconds(time.tick_since(start_tick))) >= limit_ns {
			return alloc_none_variant(vm)
		}

		intrinsics.atomic_store_explicit(&waiter.futex, 0, .Release)
		already_done := false
		for fc, i in cores {
			dup := false
			for j in 0 ..< i {
				if cores[j] == fc {
					dup = true
					break
				}
			}
			sync.mutex_lock(&fc.mu)
			if fc.done {
				already_done = true
			} else if !dup {
				append(&fc.race_waiter, &waiter)
			}
			sync.mutex_unlock(&fc.mu)
		}

		if !already_done {
			if timeout_ms < 0 {
				sync.futex_wait(&waiter.futex, 0)
			} else {
				rem_ns := limit_ns - i64(time.duration_nanoseconds(time.tick_since(start_tick)))
				if rem_ns > 0 {
					_ = sync.futex_wait_with_timeout(&waiter.futex, 0, time.Duration(rem_ns))
				}
			}
		}

		for fc, i in cores {
			dup := false
			for j in 0 ..< i {
				if cores[j] == fc {
					dup = true
					break
				}
			}
			if dup do continue
			sync.mutex_lock(&fc.mu)
			for wptr, widx in fc.race_waiter {
				if wptr == &waiter {
					unordered_remove(&fc.race_waiter, widx)
					break
				}
			}
			sync.mutex_unlock(&fc.mu)
		}
	}
}

handle_channel_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if arity == 0 && method_name == "toString" {
		_ = pop(vm, allocator)
		push(vm, types.Data{kind = string, value = "Channel"})
		return false
	}
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}

	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		switch method_name {
		case "apply", "unbounded", "new":
			push(vm, alloc_channel_handle(vm, -1))
			return false
		case "rendezvous":
			push(vm, alloc_channel_handle(vm, 0))
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "apply", "bounded":
			cap_v := int(utils.to_int(args[0].value))
			assert_msg(cap_v >= 0, "Channel capacity must be >= 0 (or use Channel.unbounded())", vm, allocator)
			push(vm, alloc_channel_handle(vm, cap_v))
			return false
		case "select":
			seq := extract_seq_slice(vm, args[0], allocator)
			push(vm, channel_select_internal(vm, seq, -1, allocator))
			return false
		}
	}

	if arity == 2 && method_name == "select" {
		seq := extract_seq_slice(vm, args[0], allocator)
		tms := int(utils.to_int(args[1].value))
		push(vm, channel_select_internal(vm, seq, tms, allocator))
		return false
	}

	fmt.eprintfln("Unknown Channel method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

handle_mutex_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if arity == 0 && method_name == "toString" {
		_ = pop(vm, allocator)
		push(vm, types.Data{kind = string, value = "Mutex"})
		return false
	}
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}
	args_buf: [8]types.Data
	_, _ = pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 && (method_name == "apply" || method_name == "new") {
		push(vm, alloc_mutex_handle(vm))
		return false
	}
	fmt.eprintfln("Unknown Mutex method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

handle_atomic_int_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if arity == 0 && method_name == "toString" {
		_ = pop(vm, allocator)
		push(vm, types.Data{kind = string, value = "AtomicInt"})
		return false
	}
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if (method_name == "apply" || method_name == "new") && (arity == 0 || arity == 1) {
		init_v: i64 = utils.to_int(args[0].value) if arity == 1 else 0
		push(vm, alloc_atomic_int_handle(vm, init_v))
		return false
	}
	fmt.eprintfln("Unknown AtomicInt method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

handle_poll_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if arity == 0 && method_name == "toString" {
		_ = pop(vm, allocator)
		push(vm, types.Data{kind = string, value = "Poll"})
		return false
	}
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if (method_name == "readable" || method_name == "writable") && (arity == 1 || arity == 2) {
		seq := extract_seq_slice(vm, args[0], allocator)
		tms := int(utils.to_int(args[1].value)) if arity == 2 else -1
		push(vm, poll_handles_internal(vm, seq, method_name == "writable", tms, allocator))
		return false
	}
	fmt.eprintfln("Unknown Poll method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

eval_concurrent_handle_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	ch: ^heap.ConcurrentHandle,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	if member == "toString" {
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	switch ch.kind {
	case .Future:
		fc := (^FutureCore)(ch.ptr)
		switch member {
		case "isDone", "isCompleted":
			sync.mutex_lock(&fc.mu)
			d := fc.done
			sync.mutex_unlock(&fc.mu)
			return types.data(d, nil), true
		case "isFailed":
			sync.mutex_lock(&fc.mu)
			f := fc.failed
			sync.mutex_unlock(&fc.mu)
			return types.data(f, nil), true
		}
	case .Channel:
		cc := (^ChannelCore)(ch.ptr)
		switch member {
		case "isClosed":
			sync.mutex_lock(&cc.mu)
			cl := cc.closed
			sync.mutex_unlock(&cc.mu)
			return types.data(cl, nil), true
		case "size", "length":
			sync.mutex_lock(&cc.mu)
			sz := (len(cc.queue) - cc.q_head) + len(cc.rendezvous_senders)
			sync.mutex_unlock(&cc.mu)
			return types.data(i64(sz), nil), true
		case "isEmpty":
			sync.mutex_lock(&cc.mu)
			emp := (len(cc.queue) - cc.q_head) == 0 && len(cc.rendezvous_senders) == 0
			sync.mutex_unlock(&cc.mu)
			return types.data(emp, nil), true
		case "nonEmpty":
			sync.mutex_lock(&cc.mu)
			ne := (len(cc.queue) - cc.q_head) > 0 || len(cc.rendezvous_senders) > 0
			sync.mutex_unlock(&cc.mu)
			return types.data(ne, nil), true
		case "capacity":
			return types.data(i64(cc.capacity), nil), true
		}
	case .Mutex:
		// No extra zero-arg properties besides `toString`
	case .AtomicInt:
		ac := (^AtomicIntCore)(ch.ptr)
		switch member {
		case "value", "get":
			return types.data(intrinsics.atomic_load_explicit(&ac.val, .Acquire), nil), true
		}
	case .HttpServer:
		// Handled by `http_server_mod.odin`
	}
	return types.Data{}, false
}

handle_concurrent_handle_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	ch: ^heap.ConcurrentHandle,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}

	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		if prop, ok_p := eval_concurrent_handle_property(vm, receiver, ch, method_name, allocator); ok_p {
			push(vm, prop)
			return false
		}
	}

	switch ch.kind {
	case .Future:
		fc := (^FutureCore)(ch.ptr)
		if arity == 0 {
			switch method_name {
			case "await", "get", "join":
				val, _, failed, emsg := await_future_internal(vm, fc, -1, allocator)
				if failed {
					if vm.test_mode {
						record_user_assertion_failure(vm, emsg, allocator)
						return false
					}
					assert_msg(false, emsg, vm, allocator)
				}
				push(vm, val)
				return false
			case "awaitResult":
				val, _, failed, emsg := await_future_internal(vm, fc, -1, allocator)
				if failed {
					push(vm, alloc_err_variant(vm, types.Data{kind = string, value = emsg}))
				} else {
					push(vm, alloc_ok_variant(vm, val))
				}
				return false
			case "poll":
				val, timed_out, failed, emsg := await_future_internal(vm, fc, 0, allocator)
				if timed_out {
					push(vm, alloc_none_variant(vm))
					return false
				}
				if failed {
					if vm.test_mode {
						record_user_assertion_failure(vm, emsg, allocator)
						return false
					}
					assert_msg(false, emsg, vm, allocator)
				}
				push(vm, alloc_some_variant(vm, val))
				return false
			}
		}
		if arity == 1 && method_name == "awaitTimeout" {
			tms := int(utils.to_int(args[0].value))
			val, timed_out, failed, emsg := await_future_internal(vm, fc, tms, allocator)
			if timed_out {
				push(vm, alloc_none_variant(vm))
				return false
			}
			if failed {
				if vm.test_mode {
					record_user_assertion_failure(vm, emsg, allocator)
					return false
				}
				assert_msg(false, emsg, vm, allocator)
			}
			push(vm, alloc_some_variant(vm, val))
			return false
		}

	case .Channel:
		cc := (^ChannelCore)(ch.ptr)
		if arity == 0 {
			switch method_name {
			case "recv", "receive":
				g, ok := channel_recv_graph(cc, -1)
				if !ok || g == nil {
					push(vm, alloc_none_variant(vm))
				} else {
					val := materialize_shared_graph(vm, g, allocator)
					free_shared_graph(g)
					push(vm, alloc_some_variant(vm, val))
				}
				return false
			case "tryRecv", "tryReceive":
				g, ok := channel_recv_graph(cc, 0)
				if !ok || g == nil {
					push(vm, alloc_none_variant(vm))
				} else {
					val := materialize_shared_graph(vm, g, allocator)
					free_shared_graph(g)
					push(vm, alloc_some_variant(vm, val))
				}
				return false
			case "close":
				channel_close_internal(cc)
				push(vm, types.data(nil, nil))
				return false
			case "drain":
				items := make([dynamic]types.Data, 0, 8, allocator)
				for {
					g, ok := channel_recv_graph(cc, 0)
					if !ok || g == nil do break
					append(&items, materialize_shared_graph(vm, g, allocator))
					free_shared_graph(g)
				}
				push(vm, make_list_from_slice(vm, items[:]))
				return false
			}
		}
		if arity == 1 {
			switch method_name {
			case "send":
				sent, _, emsg := channel_send_internal(vm, cc, args[0], -1, allocator)
				if !sent {
					push(vm, alloc_err_variant(vm, types.Data{kind = string, value = emsg}))
				} else {
					push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
				}
				return false
			case "trySend":
				sent, _, emsg := channel_send_internal(vm, cc, args[0], 0, allocator)
				if !sent && len(emsg) > 0 && emsg != "channel is closed" {
					assert_msg(false, emsg, vm, allocator)
				}
				push(vm, types.data(sent, nil))
				return false
			case "recvTimeout":
				tms := int(utils.to_int(args[0].value))
				g, ok := channel_recv_graph(cc, tms)
				if !ok || g == nil {
					push(vm, alloc_none_variant(vm))
				} else {
					val := materialize_shared_graph(vm, g, allocator)
					free_shared_graph(g)
					push(vm, alloc_some_variant(vm, val))
				}
				return false
			}
		}
		if arity == 2 && method_name == "sendTimeout" {
			tms := int(utils.to_int(args[1].value))
			sent, _, emsg := channel_send_internal(vm, cc, args[0], tms, allocator)
			if !sent && len(emsg) > 0 && emsg != "channel is closed" {
				assert_msg(false, emsg, vm, allocator)
			}
			push(vm, types.data(sent, nil))
			return false
		}

	case .Mutex:
		mc := (^MutexCore)(ch.ptr)
		if arity == 0 {
			switch method_name {
			case "lock":
				sync.mutex_lock(&mc.mu)
				push(vm, types.data(nil, nil))
				return false
			case "tryLock":
				push(vm, types.data(sync.mutex_try_lock(&mc.mu), nil))
				return false
			case "unlock":
				sync.mutex_unlock(&mc.mu)
				push(vm, types.data(nil, nil))
				return false
			}
		}
		if arity == 1 && method_name == "withLock" {
			sync.mutex_lock(&mc.mu)
			defer sync.mutex_unlock(&mc.mu)
			empty_args: [0]types.Data
			res, ok_c := eval_callable_sync(vm, args[0], empty_args[:], allocator)
			if !ok_c do return false
			push(vm, res)
			return false
		}

	case .AtomicInt:
		ac := (^AtomicIntCore)(ch.ptr)
		if arity == 0 {
			switch method_name {
			case "incrementAndGet":
				prev := intrinsics.atomic_add_explicit(&ac.val, 1, .Acq_Rel)
				push(vm, types.data(prev + 1, nil))
				return false
			case "decrementAndGet":
				prev := intrinsics.atomic_sub_explicit(&ac.val, 1, .Acq_Rel)
				push(vm, types.data(prev - 1, nil))
				return false
			case "getAndIncrement":
				prev := intrinsics.atomic_add_explicit(&ac.val, 1, .Acq_Rel)
				push(vm, types.data(prev, nil))
				return false
			case "getAndDecrement":
				prev := intrinsics.atomic_sub_explicit(&ac.val, 1, .Acq_Rel)
				push(vm, types.data(prev, nil))
				return false
			}
		}
		if arity == 1 {
			delta := utils.to_int(args[0].value)
			switch method_name {
			case "set":
				intrinsics.atomic_store_explicit(&ac.val, delta, .Release)
				push(vm, types.data(nil, nil))
				return false
			case "getAndSet":
				prev := intrinsics.atomic_exchange_explicit(&ac.val, delta, .Acq_Rel)
				push(vm, types.data(prev, nil))
				return false
			case "addAndGet":
				prev := intrinsics.atomic_add_explicit(&ac.val, delta, .Acq_Rel)
				push(vm, types.data(prev + delta, nil))
				return false
			case "getAndAdd":
				prev := intrinsics.atomic_add_explicit(&ac.val, delta, .Acq_Rel)
				push(vm, types.data(prev, nil))
				return false
			}
		}
		if arity == 2 && method_name == "compareAndSwap" {
			expected := utils.to_int(args[0].value)
			next_v := utils.to_int(args[1].value)
			_, swapped := intrinsics.atomic_compare_exchange_strong_explicit(&ac.val, expected, next_v, .Acq_Rel, .Acquire)
			push(vm, types.data(swapped, nil))
			return false
		}
	case .HttpServer:
		// Handled by `http_server_mod.odin`
	}

	fmt.eprintfln("Unknown %v method: %s/%d", ch.kind, method_name, arity)
	vm_fatal_exit(vm)
}
