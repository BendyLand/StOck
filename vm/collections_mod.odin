package vm

import "base:builtin"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Structural Value Hashing & Natural Ordering
// ============================================================================

mix_u64 :: proc(x: u64) -> u64 {
	z := x + 0x9E3779B97F4A7C15
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return z ~ (z >> 31)
}

fnv1a_bytes :: proc(raw: []u8) -> u64 {
	h: u64 = 0xcbf29ce484222325
	for b in raw {
		h = (h ~ u64(b)) * 0x100000001b3
	}
	return h
}

hash_data :: proc(vm: ^VM, d: types.Data) -> u64 {
	if host_stack_exhausted() {
		_ = raise_stack_overflow(vm, "value nesting", effective_call_depth_limit(vm), context.temp_allocator)
		return 0
	}
	switch v in d.value {
	case nil:
		return 0x517cc1b727220a95
	case i64:
		return mix_u64(transmute(u64)v ~ 0x11)
	case f64:
		if math.is_nan(v) {
			return 0x7ff8000000000001
		}
		if v == 0.0 {
			return mix_u64(0x22)
		}
		return mix_u64(transmute(u64)v ~ 0x22)
	case bool:
		return 0x9e3779b97f4a7c15 if v else 0xbf58476d1ce4e5b9
	case rune:
		return mix_u64(u64(u32(v)) ~ 0x33)
	case string:
		return fnv1a_bytes(transmute([]u8)v)
	case types.ref:
		id := i64(v)
		obj, exists := heap_lookup(vm, id)
		if !exists {
			return mix_u64(transmute(u64)id)
		}
		switch x in obj {
		case ^heap.Bytes:
			return mix_u64(fnv1a_bytes(x[:]) ~ 0x44)
		case ^heap.List:
			h: u64 = 0x5555555555555555
			for el in x {
				h = mix_u64(h ~ hash_data(vm, el))
			}
			return h
		case ^heap.Variant:
			short := variant_short_tag(x.tag)
			tag_key := short if (short == "Some" || short == "None" || short == "Ok" || short == "Err") else x.tag
			h := fnv1a_bytes(transmute([]u8)tag_key)
			for f in x.fields {
				h = mix_u64(h ~ hash_data(vm, f))
			}
			return h
		case ^heap.Struct:
			if fcsv_d, is_case := x.fields["$fields"]; is_case {
				h := fnv1a_bytes(transmute([]u8)x.type_name)
				fcsv := utils.to_string(fcsv_d.value)
				if fcsv != "" {
					start := 0
					for idx := 0; idx <= len(fcsv); idx += 1 {
						if idx == len(fcsv) || fcsv[idx] == ',' {
							fname := fcsv[start:idx]
							if fv, has_f := x.fields[fname]; has_f {
								h = mix_u64(h ~ hash_data(vm, fv))
							}
							start = idx + 1
						}
					}
				}
				return h
			}
			return mix_u64(transmute(u64)id)
		case ^heap.Map:
			if !x.is_mutable {
				acc: u64 = 0x7777777777777777
				for entry in x.entries {
					if entry.active {
						acc ~= mix_u64(hash_data(vm, entry.key) * 31 + hash_data(vm, entry.value))
					}
				}
				return acc
			}
			return mix_u64(transmute(u64)id)
		case ^heap.Set:
			if !x.is_mutable {
				acc: u64 = 0x8888888888888888
				for entry in x.elems {
					if entry.active {
						acc ~= mix_u64(hash_data(vm, entry.elem))
					}
				}
				return acc
			}
			return mix_u64(transmute(u64)id)
		case ^heap.Array, ^heap.ArrayBuffer, ^heap.Deque, ^heap.PriorityQueue,
		     ^heap.StringBuilder, ^heap.Regex, ^heap.FileHandle, ^heap.ChildProcess,
		     ^heap.Closure, ^heap.Cell:
			return mix_u64(transmute(u64)id)
		}
	}
	return 0
}

compare_data_natural :: proc(vm: ^VM, a, b: types.Data, allocator: mem.Allocator) -> int {
	if a.kind == i64 && b.kind == i64 {
		ia := a.value.(i64)
		ib := b.value.(i64)
		return -1 if ia < ib else (1 if ia > ib else 0)
	}
	if (a.kind == f64 || a.kind == i64) && (b.kind == f64 || b.kind == i64) {
		fa := to_math_f64(a)
		fb := to_math_f64(b)
		return -1 if fa < fb else (1 if fa > fb else 0)
	}
	if a.kind == rune && b.kind == rune {
		ra := a.value.(rune)
		rb := b.value.(rune)
		return -1 if ra < rb else (1 if ra > rb else 0)
	}
	if a.kind == string && b.kind == string {
		sa := a.value.(string)
		sb := b.value.(string)
		return -1 if sa < sb else (1 if sa > sb else 0)
	}
	if a.kind == bool && b.kind == bool {
		ba := 1 if a.value.(bool) else 0
		bb := 1 if b.value.(bool) else 0
		return ba - bb
	}
	if a.kind == types.ref && b.kind == types.ref {
		oa, oka := heap_lookup(vm, i64(a.value.(types.ref)))
		ob, okb := heap_lookup(vm, i64(b.value.(types.ref)))
		if oka && okb {
			va, isa := oa.(^heap.Variant)
			vb, isb := ob.(^heap.Variant)
			if isa && isb && va.tag == "$Tuple" && vb.tag == "$Tuple" {
				n := min(len(va.fields), len(vb.fields))
				for i in 0 ..< n {
					c := compare_data_natural(vm, va.fields[i], vb.fields[i], allocator)
					if c != 0 do return c
				}
				return len(va.fields) - len(vb.fields)
			}
		}
	}
	sa := format_data(vm, a, allocator)
	sb := format_data(vm, b, allocator)
	return -1 if sa < sb else (1 if sa > sb else 0)
}

alloc_tuple2 :: proc(vm: ^VM, first: types.Data, second: types.Data) -> types.Data {
	v := new(heap.Variant)
	v.tag = "$Tuple"
	v.fields = make([dynamic]types.Data, 2)
	v.fields[0] = first
	v.fields[1] = second
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
}

extract_tuple2 :: proc(vm: ^VM, d: types.Data, allocator: mem.Allocator) -> (types.Data, types.Data) {
	assert_msg(d.kind == types.ref, "Expected (key, value) 2-tuple", vm, allocator)
	obj, exists := heap_lookup(vm, i64(d.value.(types.ref)))
	assert_msg(exists, "Invalid tuple reference", vm, allocator)
	v, is_v := obj.(^heap.Variant)
	assert_msg(is_v && v.tag == "$Tuple" && len(v.fields) == 2, "Expected (key, value) 2-tuple", vm, allocator)
	return v.fields[0], v.fields[1]
}

// ============================================================================
// Map & MutableMap Operations
// ============================================================================

alloc_map_obj :: proc(vm: ^VM, is_mutable: bool, cap_hint: int = 0) -> (^heap.Map, types.Data) {
	m := new(heap.Map)
	m.is_mutable = is_mutable
	m.live_count = 0
	if cap_hint > 0 {
		m.buckets = make(map[u64]int, cap_hint * 2)
		m.entries = make([dynamic]heap.MapEntry, 0, cap_hint)
	} else {
		m.buckets = make(map[u64]int)
	}
	id := alloc_heap_obj(vm, m)
	return m, types.data(types.ref(id), nil)
}

map_find_idx :: proc(vm: ^VM, m: ^heap.Map, key: types.Data) -> (u64, int) {
	h := hash_data(vm, key)
	if head_idx, ok := m.buckets[h]; ok {
		for entry_idx := head_idx; entry_idx >= 0; entry_idx = m.entries[entry_idx].next_in_bucket {
			if m.entries[entry_idx].active && data_equals(vm, m.entries[entry_idx].key, key) {
				return h, entry_idx
			}
		}
	}
	return h, -1
}

map_get_opt :: proc(vm: ^VM, m: ^heap.Map, key: types.Data) -> (types.Data, bool) {
	_, idx := map_find_idx(vm, m, key)
	if idx >= 0 {
		return m.entries[idx].value, true
	}
	return types.Data{}, false
}

map_put_internal :: proc(vm: ^VM, m: ^heap.Map, key: types.Data, val: types.Data) -> (types.Data, bool) {
	if key.kind == types.ref || val.kind == types.ref {
		m.has_refs = true
	}
	h, idx := map_find_idx(vm, m, key)
	if idx >= 0 {
		old := m.entries[idx].value
		m.entries[idx].value = val
		return old, true
	}
	prev_head, has_head := m.buckets[h]
	new_idx := len(m.entries)
	append(&m.entries, heap.MapEntry{
		key            = key,
		value          = val,
		next_in_bucket = prev_head if has_head else -1,
		active         = true,
	})
	m.buckets[h] = new_idx
	m.live_count += 1
	return types.Data{}, false
}

map_ensure_dense :: proc(vm: ^VM, m: ^heap.Map) {
	if len(m.entries) == m.live_count {
		return
	}
	clear(&m.buckets)

	write_i := 0
	for read_i in 0 ..< len(m.entries) {
		e := m.entries[read_i]
		if !e.active do continue
		h := hash_data(vm, e.key)
		prev_head, has_head := m.buckets[h]
		e.next_in_bucket = prev_head if has_head else -1
		m.entries[write_i] = e
		m.buckets[h] = write_i
		write_i += 1
	}
	resize(&m.entries, write_i)
}

map_remove_internal :: proc(vm: ^VM, m: ^heap.Map, key: types.Data) -> (types.Data, bool) {
	h, idx := map_find_idx(vm, m, key)
	if idx < 0 {
		return types.Data{}, false
	}
	old := m.entries[idx].value
	m.entries[idx].active = false
	m.live_count -= 1

	// Unlink `idx` from its hash chain
	if head_idx, ok := m.buckets[h]; ok {
		if head_idx == idx {
			next_i := m.entries[idx].next_in_bucket
			if next_i >= 0 {
				m.buckets[h] = next_i
			} else {
				delete_key(&m.buckets, h)
			}
		} else {
			prev := head_idx
			for prev >= 0 {
				nxt := m.entries[prev].next_in_bucket
				if nxt == idx {
					m.entries[prev].next_in_bucket = m.entries[idx].next_in_bucket
					break
				}
				prev = nxt
			}
		}
	}
	if len(m.entries) > 16 && m.live_count * 2 < len(m.entries) {
		map_ensure_dense(vm, m)
	}
	return old, true
}

clone_map_obj :: proc(vm: ^VM, src: ^heap.Map, as_mutable: bool) -> (^heap.Map, types.Data) {
	dst, dst_ref := alloc_map_obj(vm, as_mutable, src.live_count)
	for e in src.entries {
		if e.active {
			_, _ = map_put_internal(vm, dst, e.key, e.value)
		}
	}
	return dst, dst_ref
}

maps_equal :: proc(vm: ^VM, a, b: ^heap.Map) -> bool {
	if a.live_count != b.live_count {
		return false
	}
	for e in a.entries {
		if !e.active do continue
		bv, found := map_get_opt(vm, b, e.key)
		if !found || !data_equals(vm, e.value, bv) {
			return false
		}
	}
	return true
}

format_map :: proc(vm: ^VM, m: ^heap.Map, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprint(&b, "MutableMap(" if m.is_mutable else "Map(")
	first := true
	for e in m.entries {
		if !e.active do continue
		if !first {
			fmt.sbprint(&b, ", ")
		}
		first = false
		format_data_into(vm, &b, e.key, allocator)
		fmt.sbprint(&b, " -> ")
		format_data_into(vm, &b, e.value, allocator)
	}
	fmt.sbprint(&b, ")")
	return strings.to_string(b)
}

// ============================================================================
// Set & MutableSet Operations
// ============================================================================

alloc_set_obj :: proc(vm: ^VM, is_mutable: bool, cap_hint: int = 0) -> (^heap.Set, types.Data) {
	s := new(heap.Set)
	s.is_mutable = is_mutable
	s.live_count = 0
	if cap_hint > 0 {
		s.buckets = make(map[u64]int, cap_hint * 2)
		s.elems = make([dynamic]heap.SetEntry, 0, cap_hint)
	} else {
		s.buckets = make(map[u64]int)
	}
	id := alloc_heap_obj(vm, s)
	return s, types.data(types.ref(id), nil)
}

set_find_idx :: proc(vm: ^VM, s: ^heap.Set, elem: types.Data) -> (u64, int) {
	h := hash_data(vm, elem)
	if head_idx, ok := s.buckets[h]; ok {
		for idx := head_idx; idx >= 0; idx = s.elems[idx].next_in_bucket {
			if s.elems[idx].active && data_equals(vm, s.elems[idx].elem, elem) {
				return h, idx
			}
		}
	}
	return h, -1
}

set_contains :: proc(vm: ^VM, s: ^heap.Set, elem: types.Data) -> bool {
	_, idx := set_find_idx(vm, s, elem)
	return idx >= 0
}

set_add_internal :: proc(vm: ^VM, s: ^heap.Set, elem: types.Data) -> bool {
	if elem.kind == types.ref {
		s.has_refs = true
	}
	h, idx := set_find_idx(vm, s, elem)
	if idx >= 0 {
		return false
	}
	prev_head, has_head := s.buckets[h]
	new_idx := len(s.elems)
	append(&s.elems, heap.SetEntry{
		elem           = elem,
		next_in_bucket = prev_head if has_head else -1,
		active         = true,
	})
	s.buckets[h] = new_idx
	s.live_count += 1
	return true
}

set_ensure_dense :: proc(vm: ^VM, s: ^heap.Set) {
	if len(s.elems) == s.live_count {
		return
	}
	clear(&s.buckets)

	write_i := 0
	for read_i in 0 ..< len(s.elems) {
		e := s.elems[read_i]
		if !e.active do continue
		h := hash_data(vm, e.elem)
		prev_head, has_head := s.buckets[h]
		e.next_in_bucket = prev_head if has_head else -1
		s.elems[write_i] = e
		s.buckets[h] = write_i
		write_i += 1
	}
	resize(&s.elems, write_i)
}

set_remove_internal :: proc(vm: ^VM, s: ^heap.Set, elem: types.Data) -> bool {
	h, idx := set_find_idx(vm, s, elem)
	if idx < 0 {
		return false
	}
	s.elems[idx].active = false
	s.live_count -= 1

	if head_idx, ok := s.buckets[h]; ok {
		if head_idx == idx {
			next_i := s.elems[idx].next_in_bucket
			if next_i >= 0 {
				s.buckets[h] = next_i
			} else {
				delete_key(&s.buckets, h)
			}
		} else {
			prev := head_idx
			for prev >= 0 {
				nxt := s.elems[prev].next_in_bucket
				if nxt == idx {
					s.elems[prev].next_in_bucket = s.elems[idx].next_in_bucket
					break
				}
				prev = nxt
			}
		}
	}
	if len(s.elems) > 16 && s.live_count * 2 < len(s.elems) {
		set_ensure_dense(vm, s)
	}
	return true
}

clone_set_obj :: proc(vm: ^VM, src: ^heap.Set, as_mutable: bool) -> (^heap.Set, types.Data) {
	dst, dst_ref := alloc_set_obj(vm, as_mutable, src.live_count)
	for e in src.elems {
		if e.active {
			_ = set_add_internal(vm, dst, e.elem)
		}
	}
	return dst, dst_ref
}

sets_equal :: proc(vm: ^VM, a, b: ^heap.Set) -> bool {
	if a.live_count != b.live_count {
		return false
	}
	for e in a.elems {
		if e.active && !set_contains(vm, b, e.elem) {
			return false
		}
	}
	return true
}

format_set :: proc(vm: ^VM, s: ^heap.Set, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprint(&b, "MutableSet(" if s.is_mutable else "Set(")
	first := true
	for e in s.elems {
		if !e.active do continue
		if !first {
			fmt.sbprint(&b, ", ")
		}
		first = false
		format_data_into(vm, &b, e.elem, allocator)
	}
	fmt.sbprint(&b, ")")
	return strings.to_string(b)
}

// ============================================================================
// Collection Module Dispatch (Map, MutableMap, Set, MutableSet, ArrayBuffer)
// ============================================================================

is_collection_module_tag :: proc(tag: string) -> bool {
	return tag == "List#Module" || tag == "Array#Module" ||
	       tag == "Map#Module" || tag == "MutableMap#Module" ||
	       tag == "Set#Module" || tag == "MutableSet#Module" ||
	       tag == "ArrayBuffer#Module"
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
			assert_msg(found, "Map key not found", vm, allocator)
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

// ============================================================================
// Extra Sequence Combinators (List, Array, ArrayBuffer) & ArrayBuffer Mutations
// ============================================================================

SeqKind :: enum {
	List,
	Array,
	ArrayBuffer,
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
				if el.kind == types.ref {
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
						case ^heap.Variant:
							if variant_short_tag(sx.tag) == "Some" && len(sx.fields) == 1 {
								append(&out, sx.fields[0])
							}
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
	args := args_buf[:arity] if arity <= len(args_buf) else make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator)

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
		case "reverse":
			n := len(ab.elems)
			out := make([]types.Data, n, allocator)
			for i in 0 ..< n do out[i] = ab.elems[n - 1 - i]
			push(vm, make_array_buffer_from_slice(vm, out))
			return false
		case "tail":
			assert_msg(len(ab.elems) > 0, "tail on empty ArrayBuffer", vm, allocator)
			push(vm, make_array_buffer_from_slice(vm, ab.elems[1:]))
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

	// Snapshot for pure sequence methods & higher-order combinators
	snap := make([]types.Data, len(ab.elems), allocator)
	copy(snap, ab.elems[:])

	if extra, ok_e := invoke_extra_seq_method(vm, snap, .ArrayBuffer, method_name, arity, args, allocator); ok_e {
		push(vm, extra)
		return false
	}
	if vm.comptime_aborted || vm.test_failed do return false

	if res, ok_s := invoke_seq_method(vm, snap, false, method_name, arity, args, allocator); ok_s {
		// Convert List-wrapped sequence outputs back to ArrayBuffer when appropriate
		if res.kind == types.ref && (method_name == "take" || method_name == "drop" || method_name == "appended" ||
		   method_name == "prepended" || method_name == "map" || method_name == "flatMap" || method_name == "filter") {
			if lst, is_l := heap_at(vm, i64(res.value.(types.ref))).(^heap.List); is_l {
				push(vm, make_array_buffer_from_slice(vm, lst[:]))
				return false
			}
		}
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
