package vm

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Structural Equality, Structural Hashing, Natural Ordering & Value Formatting
// ============================================================================

RefVisitNode :: struct {
	id:   i64,
	prev: ^RefVisitNode,
}

RefPairVisitNode :: struct {
	a:    i64,
	b:    i64,
	prev: ^RefPairVisitNode,
}

has_visited_ref :: #force_inline proc(active: ^RefVisitNode, id: i64) -> bool {
	for cur := active; cur != nil; cur = cur.prev {
		if cur.id == id {
			return true
		}
	}
	return false
}

has_visited_ref_pair :: #force_inline proc(active: ^RefPairVisitNode, a, b: i64) -> bool {
	for cur := active; cur != nil; cur = cur.prev {
		if (cur.a == a && cur.b == b) || (cur.a == b && cur.b == a) {
			return true
		}
	}
	return false
}

fnv1a_bytes :: proc(raw: []u8) -> u64 {
	h: u64 = 0xcbf29ce484222325
	for b in raw {
		h = (h ~ u64(b)) * 0x100000001b3
	}
	return h
}

hash_data :: proc(vm: ^VM, d: types.Data) -> u64 {
	return hash_data_visited(vm, d, nil)
}

hash_data_visited :: proc(vm: ^VM, d: types.Data, active: ^RefVisitNode) -> u64 {
	if host_stack_exhausted() {
		_ = raise_stack_overflow(vm, "value nesting", effective_call_depth_limit(vm), context.temp_allocator)
		return 0
	}
	if _, short_tag, payload, has_p, is_u := unbox_adt_full(d); is_u {
		h := fnv1a_bytes(transmute([]u8)short_tag)
		if has_p {
			h = mix_u64(h ~ hash_data_visited(vm, payload, active))
		}
		return h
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
		if has_visited_ref(active, id) {
			return 0xc1c1e000c1c1e001
		}
		visit_node := RefVisitNode{id = id, prev = active}
		obj, exists := heap_lookup(vm, id)
		if !exists {
			return mix_u64(transmute(u64)id)
		}
		switch x in obj {
		case ^heap.Bytes:
			return mix_u64(fnv1a_bytes(x[:]) ~ 0x44)
		case ^heap.List:
			h: u64 = 0x5555555555555555
			for el in x.elems {
				h = mix_u64(h ~ hash_data_visited(vm, el, &visit_node))
			}
			return h
		case ^heap.Variant:
			short := variant_short_tag(x.tag)
			tag_key := short if (short == "Some" || short == "None" || short == "Ok" || short == "Err") else x.tag
			h := fnv1a_bytes(transmute([]u8)tag_key)
			for f in x.fields {
				h = mix_u64(h ~ hash_data_visited(vm, f, &visit_node))
			}
			return h
		case ^heap.Struct:
			if pc_p, has_p := lookup_method_pc(vm, x.type_name, ".$get$hashCode", ""); has_p {
				if hv, ok_h := eval_method_sync(vm, pc_p, d, context.temp_allocator); ok_h && hv.kind == i64 {
					return mix_u64(transmute(u64)hv.value.(i64) ~ 0x66)
				}
			}
			if pc_m, has_m := lookup_method_pc(vm, x.type_name, ".hashCode", ""); has_m {
				if hv, ok_h := eval_method_sync(vm, pc_m, d, context.temp_allocator); ok_h && hv.kind == i64 {
					return mix_u64(transmute(u64)hv.value.(i64) ~ 0x66)
				}
			}
			if fcsv_d, is_case := heap.struct_get(x, "$fields"); is_case {
				h := fnv1a_bytes(transmute([]u8)x.type_name)
				fcsv := utils.to_string(fcsv_d.value)
				if fcsv != "" {
					start := 0
					for idx := 0; idx <= len(fcsv); idx += 1 {
						if idx == len(fcsv) || fcsv[idx] == ',' {
							fname := fcsv[start:idx]
							if fv, has_f := heap.struct_get(x, fname); has_f {
								h = mix_u64(h ~ hash_data_visited(vm, fv, &visit_node))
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
						acc ~= mix_u64(hash_data_visited(vm, entry.key, &visit_node) * 31 + hash_data_visited(vm, entry.value, &visit_node))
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
						acc ~= mix_u64(hash_data_visited(vm, entry.elem, &visit_node))
					}
				}
				return acc
			}
			return mix_u64(transmute(u64)id)
		case ^heap.ConcurrentHandle:
			return mix_u64(u64(uintptr(x.ptr)))
		case ^heap.FfiHandle:
			return mix_u64(u64(x.addr) ~ u64(uintptr(x.ptr)) ~ u64(x.kind))
		case ^heap.Array, ^heap.ArrayBuffer, ^heap.Deque, ^heap.PriorityQueue,
		     ^heap.StringBuilder, ^heap.Regex, ^heap.FileHandle, ^heap.ChildProcess,
		     ^heap.Closure, ^heap.Cell, ^heap.Iterator, ^heap.NetSocket:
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
			if isa && isb {
				if va.tag == "$Tuple" && vb.tag == "$Tuple" {
					n := min(len(va.fields), len(vb.fields))
					for i in 0 ..< n {
						c := compare_data_natural(vm, va.fields[i], vb.fields[i], allocator)
						if c != 0 do return c
					}
					return len(va.fields) - len(vb.fields)
				}
				if enum_owner, has_en := variant_enum_owner(va.tag); has_en {
					if pc_cmp, has_c := lookup_method_pc4(vm, "enum$", enum_owner, ".", "compareTo"); has_c {
						pair := [2]types.Data{a, b}
						if res, ok_c := invoke_pc_sync(vm, pc_cmp, nil, 0, pair[:], allocator); ok_c && res.kind == i64 {
							return int(res.value.(i64))
						}
					}
					if pc_cmp2, has_c2 := lookup_method_pc4(vm, "enum$", enum_owner, ".", "compare"); has_c2 {
						pair := [2]types.Data{a, b}
						if res, ok_c := invoke_pc_sync(vm, pc_cmp2, nil, 0, pair[:], allocator); ok_c && res.kind == i64 {
							return int(res.value.(i64))
						}
					}
				}
			}
			sa_st, is_sa := oa.(^heap.Struct)
			sb_st, is_sb := ob.(^heap.Struct)
			if is_sa && is_sb {
				if sa_st.type_name == "Duration" && sb_st.type_name == "Duration" {
					na_d, oka_n := heap.struct_get(sa_st, "nanos")
					nb_d, okb_n := heap.struct_get(sb_st, "nanos")
					if oka_n && okb_n {
						na := utils.to_int(na_d.value)
						nb := utils.to_int(nb_d.value)
						return -1 if na < nb else (1 if na > nb else 0)
					}
				}
				if sa_st.type_name == "DateTime" && sb_st.type_name == "DateTime" {
					ta_d, oka_t := heap.struct_get(sa_st, "unixMillis")
					tb_d, okb_t := heap.struct_get(sb_st, "unixMillis")
					if oka_t && okb_t {
						ta := utils.to_int(ta_d.value)
						tb := utils.to_int(tb_d.value)
						return -1 if ta < tb else (1 if ta > tb else 0)
					}
				}
				if pc_cmp, has_c := lookup_method_pc(vm, sa_st.type_name, ".compareTo", ""); has_c {
					pair := [2]types.Data{a, b}
					if res, ok_c := invoke_pc_sync(vm, pc_cmp, nil, 0, pair[:], allocator); ok_c && res.kind == i64 {
						return int(res.value.(i64))
					}
				}
				if pc_cmp2, has_c2 := lookup_method_pc(vm, sa_st.type_name, ".compare", ""); has_c2 {
					pair := [2]types.Data{a, b}
					if res, ok_c := invoke_pc_sync(vm, pc_cmp2, nil, 0, pair[:], allocator); ok_c && res.kind == i64 {
						return int(res.value.(i64))
					}
				}
			}
		}
	}
	sa := format_data(vm, a, allocator)
	sb := format_data(vm, b, allocator)
	return -1 if sa < sb else (1 if sa > sb else 0)
}

eval_ordering_compare :: proc(vm: ^VM, ord: types.Data, a, b: types.Data, allocator: mem.Allocator) -> (int, bool) {
	if ord.kind == types.ref {
		if obj, exists := heap_lookup(vm, i64(ord.value.(types.ref))); exists {
			if v, is_v := obj.(^heap.Variant); is_v {
				switch v.tag {
				case "Ordering#Natural":
					c := compare_data_natural(vm, a, b, allocator)
					return c, !(vm.comptime_aborted || vm.test_failed)
				case "Ordering#ULong":
					ua := transmute(u64)utils.to_int(a.value)
					ub := transmute(u64)utils.to_int(b.value)
					return -1 if ua < ub else (1 if ua > ub else 0), true
				case "Ordering#Reverse":
					if len(v.fields) == 0 {
						c := compare_data_natural(vm, a, b, allocator)
						return -c, !(vm.comptime_aborted || vm.test_failed)
					}
					c, ok := eval_ordering_compare(vm, v.fields[0], a, b, allocator)
					return -c, ok
				case "Ordering#By":
					rm := gc_mark_root_point(vm)
					defer gc_restore_roots(vm, rm)
					gc_push_root(vm, ord)
					gc_push_root(vm, b)
					arg1 := [1]types.Data{a}
					ka, ok1 := eval_callable_sync(vm, v.fields[0], arg1[:], allocator)
					if !ok1 do return 0, false
					gc_push_root(vm, ka)
					arg2 := [1]types.Data{b}
					kb, ok2 := eval_callable_sync(vm, v.fields[0], arg2[:], allocator)
					if !ok2 do return 0, false
					if len(v.fields) >= 2 {
						return eval_ordering_compare(vm, v.fields[1], ka, kb, allocator)
					}
					c := compare_data_natural(vm, ka, kb, allocator)
					return c, !(vm.comptime_aborted || vm.test_failed)
				case "Ordering#Then":
					c1, ok1 := eval_ordering_compare(vm, v.fields[0], a, b, allocator)
					if !ok1 || c1 != 0 do return c1, ok1
					return eval_ordering_compare(vm, v.fields[1], a, b, allocator)
				case "Ordering#FromLess":
					pair1 := [2]types.Data{a, b}
					lt1, ok1 := eval_callable_sync(vm, v.fields[0], pair1[:], allocator)
					if !ok1 do return 0, false
					if utils.to_bool(lt1.value) do return -1, true
					pair2 := [2]types.Data{b, a}
					lt2, ok2 := eval_callable_sync(vm, v.fields[0], pair2[:], allocator)
					if !ok2 do return 0, false
					if utils.to_bool(lt2.value) do return 1, true
					return 0, true
				}
			}
			if st, is_st := obj.(^heap.Struct); is_st {
				if pc_cmp, has_c := lookup_method_pc(vm, st.type_name, ".compare", ""); has_c {
					args := [3]types.Data{ord, a, b}
					res, ok_c := invoke_pc_sync(vm, pc_cmp, nil, 0, args[:], allocator)
					if !ok_c do return 0, false
					return int(utils.to_int(res.value)), true
				}
			}
		}
	}
	call_args := [2]types.Data{a, b}
	res, ok_c := eval_callable_sync(vm, ord, call_args[:], allocator)
	if !ok_c do return 0, false
	if res.kind == bool {
		if res.value.(bool) do return -1, true
		rev_args := [2]types.Data{b, a}
		res2, ok2 := eval_callable_sync(vm, ord, rev_args[:], allocator)
		if !ok2 do return 0, false
		return (1 if utils.to_bool(res2.value) else 0), true
	}
	return int(utils.to_int(res.value)), true
}

data_equals :: proc(vm: ^VM, lhs, rhs: types.Data) -> bool {
	return data_equals_visited(vm, lhs, rhs, nil)
}

data_equals_visited :: proc(vm: ^VM, lhs, rhs: types.Data, active: ^RefPairVisitNode) -> bool {
	if host_stack_exhausted() {
		_ = raise_stack_overflow(vm, "value nesting", effective_call_depth_limit(vm), context.temp_allocator)
		return false
	}
	if types.is_unboxed_adt(lhs.kind) || types.is_unboxed_adt(rhs.kind) {
		if types.is_unboxed_option(lhs.kind) || types.is_unboxed_option(rhs.kind) {
			oa, sa, pa := inspect_option_data(vm, lhs)
			ob, sb, pb := inspect_option_data(vm, rhs)
			if !oa || !ob || sa != sb do return false
			return !sa || data_equals_visited(vm, pa, pb, active)
		}
		ra, oka, pa := inspect_result_data(vm, lhs)
		rb, okb, pb := inspect_result_data(vm, rhs)
		if !ra || !rb || oka != okb do return false
		return data_equals_visited(vm, pa, pb, active)
	}
	if lhs.kind != rhs.kind {
		return false
	}
	switch a in lhs.value {
	case nil:
		return rhs.value == nil
	case i64:
		return a == rhs.value.(i64)
	case f64:
		return a == rhs.value.(f64)
	case bool:
		return a == rhs.value.(bool)
	case rune:
		return a == rhs.value.(rune)
	case string:
		return a == rhs.value.(string)
	case types.ref:
		b := rhs.value.(types.ref)
		if a == b {
			return true
		}
		if has_visited_ref_pair(active, i64(a), i64(b)) {
			return true
		}
		pair_node := RefPairVisitNode{a = i64(a), b = i64(b), prev = active}
		obj_a, ok_a := heap_lookup(vm, i64(a))
		obj_b, ok_b := heap_lookup(vm, i64(b))
		if !ok_a || !ok_b {
			return false
		}
		va, is_va := obj_a.(^heap.Variant)
		vb, is_vb := obj_b.(^heap.Variant)
		if is_va && is_vb {
			if va.tag != vb.tag {
				// Allow built-in `Option#Some` and user `Option#Some` / unqualified `Some` to compare equal if same short Option tag
				sa := variant_short_tag(va.tag)
				sb := variant_short_tag(vb.tag)
				if !((sa == "Some" || sa == "None" || sa == "Ok" || sa == "Err") && sa == sb) {
					return false
				}
			}
			if len(va.fields) != len(vb.fields) {
				return false
			}
			for i in 0 ..< len(va.fields) {
				if !data_equals_visited(vm, va.fields[i], vb.fields[i], &pair_node) {
					return false
				}
			}
			return true
		}
		sa, is_sa := obj_a.(^heap.Struct)
		sb, is_sb := obj_b.(^heap.Struct)
		if is_sa && is_sb {
			if pc_eq, has_eq := lookup_method_pc(vm, sa.type_name, ".equals", ""); has_eq {
				pair := [2]types.Data{lhs, rhs}
				if eq_v, ok_eq := invoke_pc_sync(vm, pc_eq, nil, 0, pair[:], context.temp_allocator); ok_eq && eq_v.kind == bool {
					return eq_v.value.(bool)
				}
			}
			// `case class` instances store `"$fields"` metadata and use structural equality!
			_, case_a := heap.struct_get(sa, "$fields")
			_, case_b := heap.struct_get(sb, "$fields")
			if case_a && case_b && sa.type_name == sb.type_name && heap.struct_total_fields(sa) == heap.struct_total_fields(sb) {
				for i in 0 ..< sa.count {
					fvb, has_k := heap.struct_get(sb, sa.inline[i].name)
					if !has_k || !data_equals_visited(vm, sa.inline[i].val, fvb, &pair_node) {
						return false
					}
				}
				if len(sa.overflow) > 0 {
					for k, fva in sa.overflow {
						fvb, has_k := heap.struct_get(sb, k)
						if !has_k || !data_equals_visited(vm, fva, fvb, &pair_node) {
							return false
						}
					}
				}
				return true
			}
			return false
		}
		la, is_la := obj_a.(^heap.List)
		lb, is_lb := obj_b.(^heap.List)
		if is_la && is_lb {
			if len(la.elems) != len(lb.elems) {
				return false
			}
			for i in 0 ..< len(la.elems) {
				if !data_equals_visited(vm, la.elems[i], lb.elems[i], &pair_node) {
					return false
				}
			}
			return true
		}
		ba, is_ba := obj_a.(^heap.Bytes)
		bb, is_bb := obj_b.(^heap.Bytes)
		ca, is_ca := obj_a.(^heap.ConcurrentHandle)
		cb, is_cb := obj_b.(^heap.ConcurrentHandle)
		if is_ca && is_cb {
			return ca.kind == cb.kind && ca.ptr == cb.ptr
		}
		fa, is_fa := obj_a.(^heap.FfiHandle)
		fb, is_fb := obj_b.(^heap.FfiHandle)
		if is_fa && is_fb {
			return fa.kind == fb.kind && fa.addr == fb.addr && fa.ptr == fb.ptr
		}
		if is_ba && is_bb {
			if len(ba) != len(bb) {
				return false
			}
			for i in 0 ..< len(ba) {
				if ba[i] != bb[i] {
					return false
				}
			}
			return true
		}
		ma, is_ma := obj_a.(^heap.Map)
		mb, is_mb := obj_b.(^heap.Map)
		if is_ma && is_mb {
			return maps_equal_visited(vm, ma, mb, &pair_node)
		}
		sta, is_sta := obj_a.(^heap.Set)
		stb, is_stb := obj_b.(^heap.Set)
		if is_sta && is_stb {
			return sets_equal(vm, sta, stb)
		}
		dqa, is_dqa := obj_a.(^heap.Deque)
		dqb, is_dqb := obj_b.(^heap.Deque)
		if is_dqa && is_dqb {
			return deques_equal_visited(vm, dqa, dqb, &pair_node)
		}
		rea, is_rea := obj_a.(^heap.Regex)
		reb, is_reb := obj_b.(^heap.Regex)
		if is_rea && is_reb {
			return rea.pattern == reb.pattern && rea.flags == reb.flags
		}
		return false
	}
	return false
}

format_duration_human_into :: proc(b: ^strings.Builder, nanos: i64) {
	if nanos == 0 {
		strings.write_string(b, "0s")
		return
	}
	u: u64
	if nanos < 0 {
		strings.write_byte(b, '-')
		u = ~transmute(u64)nanos + 1
	} else {
		u = transmute(u64)nanos
	}
	if u < 1_000 {
		fmt.sbprintf(b, "%dns", u)
		return
	}
	if u < 1_000_000 {
		us := u / 1_000
		rem := u % 1_000
		if rem == 0 {
			fmt.sbprintf(b, "%dus", us)
		} else {
			frac := fmt.tprintf("%03d", rem)
			for len(frac) > 0 && frac[len(frac) - 1] == '0' do frac = frac[:len(frac) - 1]
			fmt.sbprintf(b, "%d.%sus", us, frac)
		}
		return
	}
	if u < 1_000_000_000 {
		ms := u / 1_000_000
		rem := u % 1_000_000
		if rem == 0 {
			fmt.sbprintf(b, "%dms", ms)
		} else {
			frac := fmt.tprintf("%06d", rem)
			for len(frac) > 0 && frac[len(frac) - 1] == '0' do frac = frac[:len(frac) - 1]
			fmt.sbprintf(b, "%d.%sms", ms, frac)
		}
		return
	}
	days := u / 86_400_000_000_000
	u %= 86_400_000_000_000
	hours := u / 3_600_000_000_000
	u %= 3_600_000_000_000
	mins := u / 60_000_000_000
	u %= 60_000_000_000
	secs := u / 1_000_000_000
	sub_ns := u % 1_000_000_000

	if days > 0 do fmt.sbprintf(b, "%dd", days)
	if hours > 0 do fmt.sbprintf(b, "%dh", hours)
	if mins > 0 do fmt.sbprintf(b, "%dm", mins)
	if secs > 0 || sub_ns > 0 || (days == 0 && hours == 0 && mins == 0) {
		if sub_ns == 0 {
			fmt.sbprintf(b, "%ds", secs)
		} else {
			frac := fmt.tprintf("%09d", sub_ns)
			for len(frac) > 0 && frac[len(frac) - 1] == '0' do frac = frac[:len(frac) - 1]
			fmt.sbprintf(b, "%d.%ss", secs, frac)
		}
	}
}

format_i64_into_buf :: #force_inline proc(buf: ^[24]u8, v: i64) -> string {
	if v == 0 {
		buf[23] = '0'
		return string(buf[23:24])
	}
	neg := v < 0
	u: u64 = (~transmute(u64)v + 1) if neg else transmute(u64)v
	pos := 24
	for u > 0 {
		pos -= 1
		buf[pos] = u8('0' + (u % 10))
		u /= 10
	}
	if neg {
		pos -= 1
		buf[pos] = '-'
	}
	return string(buf[pos:24])
}

SMALL_INT_DIGITS_1 :: "0123456789"
SMALL_INT_DIGITS_2 :: "101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899"

format_i64_fast :: #force_inline proc(v: i64, allocator: mem.Allocator) -> string {
	if v >= 0 && v < 10 {
		d1 := SMALL_INT_DIGITS_1
		return d1[v : v + 1]
	}
	if v >= 10 && v < 100 {
		d2 := SMALL_INT_DIGITS_2
		off := (v - 10) * 2
		return d2[off : off + 2]
	}
	buf: [24]u8
	s := format_i64_into_buf(&buf, v)
	out := make([]u8, len(s), allocator)
	copy(out, s)
	return string(out)
}

format_data :: proc(vm: ^VM, val: types.Data, allocator: mem.Allocator) -> string {
	if !types.is_unboxed_adt(val.kind) {
		switch v in val.value {
		case string:
			return v
		case i64:
			return format_i64_fast(v, allocator)
		case bool:
			return "true" if v else "false"
		case nil:
			return "()"
		case f64, rune, types.ref:
		}
	}
	b := strings.builder_make(allocator)
	format_data_into(vm, &b, val, allocator)
	return strings.to_string(b)
}

// Streams `val`'s display form into `b` (no intermediate per-level strings, so deep
// structures format in linear time). Fails with a clean StackOverflowError instead
// of exhausting the host stack on pathologically deep values.
format_data_into :: proc(vm: ^VM, b: ^strings.Builder, val: types.Data, allocator: mem.Allocator) {
	format_data_into_visited(vm, b, val, allocator, nil)
}

format_data_into_visited :: proc(vm: ^VM, b: ^strings.Builder, val: types.Data, allocator: mem.Allocator, active: ^RefVisitNode) {
	if host_stack_exhausted() {
		_ = raise_stack_overflow(vm, "value nesting", effective_call_depth_limit(vm), allocator)
		strings.write_string(b, "...")
		return
	}
	if _, short_tag, payload, has_p, is_u := unbox_adt_full(val); is_u {
		if !has_p {
			strings.write_string(b, short_tag)
			return
		}
		strings.write_string(b, short_tag)
		strings.write_byte(b, '(')
		format_data_into_visited(vm, b, payload, allocator, active)
		strings.write_byte(b, ')')
		return
	}
	switch v in val.value {
	case nil:
		strings.write_string(b, "()")
		return
	case string:
		strings.write_string(b, v)
		return
	case i64:
		ibuf: [24]u8
		strings.write_string(b, format_i64_into_buf(&ibuf, v))
		return
	case f64:
		if math.is_nan(v) {
			strings.write_string(b, "NaN")
			return
		}
		if math.is_inf(v, 1) {
			strings.write_string(b, "Infinity")
			return
		}
		if math.is_inf(v, -1) {
			strings.write_string(b, "-Infinity")
			return
		}
		raw := fmt.aprintf("%v", v, allocator = allocator)
		if !strings.contains_any(raw, ".eE") {
			strings.write_string(b, raw)
			strings.write_string(b, ".0")
			return
		}
		strings.write_string(b, raw)
		return
	case bool:
		strings.write_string(b, "true" if v else "false")
		return
	case rune:
		buf := [1]rune{v}
		strings.write_string(b, utf8.runes_to_string(buf[:], allocator))
		return
	case types.ref:
		ref_id := i64(v)
		if has_visited_ref(active, ref_id) {
			strings.write_string(b, "<...>")
			return
		}
		visit_node := RefVisitNode{id = ref_id, prev = active}
		obj, ok := heap_lookup(vm, ref_id)
		if !ok {
			strings.write_string(b, fmt.aprintf("<ref:%d>", ref_id, allocator = allocator))
			return
		}
		switch x in obj {
		case ^heap.Variant:
			if is_io_variant_tag(x.tag) {
				strings.write_string(b, strings.clone(format_io_variant(vm, x), allocator))
				return
			}
			if strings.has_suffix(x.tag, "#Module") {
				strings.write_string(b, strings.clone(x.tag[:len(x.tag) - 7], allocator))
				return
			}
			if x.tag == "$Tuple" {
				fmt.sbprint(b, "(")
				for i in 0 ..< len(x.fields) {
					if i > 0 {
						fmt.sbprint(b, ", ")
					}
					format_data_into_visited(vm, b, x.fields[i], allocator, &visit_node)
				}
				fmt.sbprint(b, ")")
				return
			}
			if enum_owner, has_enum := variant_enum_owner(x.tag); has_enum {
				p_key := fmt.aprintf("enum$%s.$get$toString", enum_owner, allocator = allocator)
				if pc_addr, has_p := vm.methods[p_key]; has_p {
					if custom, ok_c := eval_method_sync(vm, pc_addr, val, allocator); ok_c && custom.kind == string {
						strings.write_string(b, utils.to_string(custom.value))
						return
					}
				}
				m_key := fmt.aprintf("enum$%s.toString", enum_owner, allocator = allocator)
				if pc_addr, has_m := vm.methods[m_key]; has_m {
					if custom, ok_c := eval_method_sync(vm, pc_addr, val, allocator); ok_c && custom.kind == string {
						strings.write_string(b, utils.to_string(custom.value))
						return
					}
				}
			}
			disp_tag := variant_short_tag(x.tag)
			if len(x.fields) == 0 {
				strings.write_string(b, strings.clone(disp_tag, allocator))
				return
			}
			fmt.sbprintf(b, "%s(", disp_tag)
			for i in 0 ..< len(x.fields) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into_visited(vm, b, x.fields[i], allocator, &visit_node)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.Struct:
			if x.type_name == "Duration" {
				if nd, has_n := heap.struct_get(x, "nanos"); has_n {
					format_duration_human_into(b, utils.to_int(nd.value))
					return
				}
			}
			if pc_addr, has_p := lookup_method_pc(vm, x.type_name, ".$get$toString", ""); has_p {
				if custom, ok_c := eval_method_sync(vm, pc_addr, val, allocator); ok_c && custom.kind == string {
					strings.write_string(b, utils.to_string(custom.value))
					return
				}
			}
			if pc_addr, has_m := lookup_method_pc(vm, x.type_name, ".toString", ""); has_m {
				if custom, ok_c := eval_method_sync(vm, pc_addr, val, allocator); ok_c && custom.kind == string {
					strings.write_string(b, utils.to_string(custom.value))
					return
				}
			}
			if fcsv_data, is_case := heap.struct_get(x, "$fields"); is_case {
				fcsv := utils.to_string(fcsv_data.value)
				strings.write_string(b, short_type_name(x.type_name))
				strings.write_byte(b, '(')
				if fcsv != "" {
					start := 0
					idx := 0
					for pos := 0; pos <= len(fcsv); pos += 1 {
						if pos == len(fcsv) || fcsv[pos] == ',' {
							fname := fcsv[start:pos]
							if idx > 0 {
								strings.write_string(b, ", ")
							}
							if fv, has_f := heap.struct_get(x, fname); has_f {
								format_data_into_visited(vm, b, fv, allocator, &visit_node)
							}
							idx += 1
							start = pos + 1
						}
					}
				}
				strings.write_byte(b, ')')
				return
			}
			strings.write_string(b, short_type_name(x.type_name))
			strings.write_string(b, "(...)")
			return
		case ^heap.List:
			fmt.sbprint(b, "List(")
			for i in 0 ..< len(x.elems) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into_visited(vm, b, x.elems[i], allocator, &visit_node)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.Array:
			fmt.sbprint(b, "Array(")
			for i in 0 ..< len(x) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into_visited(vm, b, x[i], allocator, &visit_node)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.Bytes:
			fmt.sbprint(b, "Bytes(")
			for i in 0 ..< len(x) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				fmt.sbprintf(b, "%d", x[i])
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.ArrayBuffer:
			fmt.sbprint(b, "ArrayBuffer(")
			for i in 0 ..< len(x.elems) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into_visited(vm, b, x.elems[i], allocator, &visit_node)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.Map:
			format_map_into_visited(vm, b, x, allocator, &visit_node)
			return
		case ^heap.Set:
			format_set_into_visited(vm, b, x, allocator, &visit_node)
			return
		case ^heap.Deque:
			fmt.sbprint(b, "Deque(")
			for i in 0 ..< x.count {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into_visited(vm, b, deque_get(x, i), allocator, &visit_node)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.PriorityQueue:
			fmt.sbprint(b, "PriorityQueue(")
			for i in 0 ..< len(x.elems) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into_visited(vm, b, x.elems[i], allocator, &visit_node)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.StringBuilder:
			strings.write_string(b, strings.clone_from_bytes(x.buf[:], allocator))
			return
		case ^heap.Regex:
			strings.write_string(b, fmt.aprintf("Regex(/%s/%s)", x.pattern, x.flags, allocator = allocator))
			return
		case ^heap.FileHandle:
			state_s := "closed" if x.closed else "open"
			strings.write_string(b, fmt.aprintf("File(%s, %s)", x.path, state_s, allocator = allocator))
			return
		case ^heap.ChildProcess:
			strings.write_string(b, fmt.aprintf("ChildProcess(pid=%d)", x.pid, allocator = allocator))
			return
		case ^heap.Closure:
			strings.write_string(b, strings.clone("<closure>", allocator))
			return
		case ^heap.Cell:
			format_data_into_visited(vm, b, x.value, allocator, &visit_node)
			return
		case ^heap.Iterator:
			strings.write_string(b, "<iterator>")
			return
		case ^heap.NetSocket:
			state_s := "closed" if x.closed else "open"
			switch x.kind {
			case .UnixStream:
				fmt.sbprintf(b, "UnixStream(%s, %s)", x.local_addr, state_s)
				return
			case .UnixListener:
				fmt.sbprintf(b, "UnixListener(%s, %s)", x.local_addr, state_s)
				return
			case .TcpStream, .TcpListener, .UdpSocket, .TlsStream:
				label := "TcpStream"
				switch x.kind {
				case .TcpStream:   label = "TcpStream"
				case .TcpListener: label = "TcpListener"
				case .UdpSocket:   label = "UdpSocket"
				case .TlsStream:   label = "TcpStream(TLS)"
				case .UnixStream, .UnixListener:
				}
				fmt.sbprintf(b, "%s(%s:%d, %s)", label, x.local_addr, x.local_port, state_s)
				return
			}
		case ^heap.ConcurrentHandle:
			if x.format_fn != nil && x.ptr != nil {
				x.format_fn(x.ptr, b)
				return
			}
			switch x.kind {
			case .Future:     strings.write_string(b, "Future(...)")
			case .Channel:    strings.write_string(b, "Channel(...)")
			case .Mutex:      strings.write_string(b, "Mutex")
			case .AtomicInt:  strings.write_string(b, "AtomicInt(...)")
			case .HttpServer: strings.write_string(b, "HttpServer(...)")
			}
			return
		case ^heap.FfiHandle:
			if x.format_fn != nil {
				x.format_fn(x, b)
				return
			}
			switch x.kind {
			case .DynLib: strings.write_string(b, "DynLib(...)")
			case .FfiFn:  strings.write_string(b, "FfiFn(...)")
			case .CPtr:
				if x.addr == 0 {
					strings.write_string(b, "CPtr(null)")
				} else {
					fmt.sbprintf(b, "CPtr(0x%x)", u64(x.addr))
				}
			}
			return
		}
	}
	strings.write_string(b, strings.clone("", allocator))
	return
}

deques_equal :: proc(vm: ^VM, a, b: ^heap.Deque) -> bool {
	return deques_equal_visited(vm, a, b, nil)
}

deques_equal_visited :: proc(vm: ^VM, a, b: ^heap.Deque, active: ^RefPairVisitNode) -> bool {
	if a.count != b.count {
		return false
	}
	for i in 0 ..< a.count {
		if !data_equals_visited(vm, deque_get(a, i), deque_get(b, i), active) {
			return false
		}
	}
	return true
}

// ============================================================================
// Structural Hash-Table Primitives (`Map` & `Set` Buckets, Equality & Formatting)
// ============================================================================

SMALL_MAP_LINEAR_LIMIT :: 8

alloc_map_obj :: proc(vm: ^VM, is_mutable: bool, cap_hint: int = 0) -> (^heap.Map, types.Data) {
	m := new(heap.Map)
	m.is_mutable = is_mutable
	m.live_count = 0
	if cap_hint > SMALL_MAP_LINEAR_LIMIT {
		m.buckets = make(map[u64]int, cap_hint * 2)
		m.has_buckets = true
		m.entries = make([dynamic]heap.MapEntry, 0, cap_hint)
	} else if cap_hint > 0 {
		m.entries = make([dynamic]heap.MapEntry, 0, cap_hint)
	}
	id := alloc_heap_obj(vm, m)
	return m, types.data(types.ref(id), nil)
}

map_upgrade_to_buckets :: proc(vm: ^VM, m: ^heap.Map) {
	if m.has_buckets {
		return
	}
	m.buckets = make(map[u64]int, max(32, len(m.entries) * 2))
	m.has_buckets = true
	for i in 0 ..< len(m.entries) {
		if !m.entries[i].active do continue
		h := hash_data(vm, m.entries[i].key)
		prev_head, has_head := m.buckets[h]
		m.entries[i].next_in_bucket = prev_head if has_head else -1
		m.buckets[h] = i
	}
}

map_find_idx :: proc(vm: ^VM, m: ^heap.Map, key: types.Data) -> (u64, int) {
	if !m.has_buckets {
		if key.kind == string {
			ks := key.value.(string)
			for i in 0 ..< len(m.entries) {
				if m.entries[i].active && m.entries[i].key.kind == string && m.entries[i].key.value.(string) == ks {
					return 0, i
				}
			}
			return 0, -1
		}
		for i in 0 ..< len(m.entries) {
			if m.entries[i].active && data_equals(vm, m.entries[i].key, key) {
				return 0, i
			}
		}
		return 0, -1
	}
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
	if types.has_heap_ref(key) || types.has_heap_ref(val) {
		m.has_refs = true
	}
	if !m.has_buckets {
		_, idx := map_find_idx(vm, m, key)
		if idx >= 0 {
			old := m.entries[idx].value
			m.entries[idx].value = val
			return old, true
		}
		if len(m.entries) < SMALL_MAP_LINEAR_LIMIT {
			append(&m.entries, heap.MapEntry{
				key            = key,
				value          = val,
				next_in_bucket = -1,
				active         = true,
			})
			m.live_count += 1
			return types.Data{}, false
		}
		map_upgrade_to_buckets(vm, m)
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
	if !m.has_buckets {
		write_i := 0
		for read_i in 0 ..< len(m.entries) {
			if m.entries[read_i].active {
				m.entries[write_i] = m.entries[read_i]
				write_i += 1
			}
		}
		resize(&m.entries, write_i)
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

	if m.has_buckets {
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
	return maps_equal_visited(vm, a, b, nil)
}

maps_equal_visited :: proc(vm: ^VM, a, b: ^heap.Map, active: ^RefPairVisitNode) -> bool {
	if a.live_count != b.live_count {
		return false
	}
	for e in a.entries {
		if !e.active do continue
		bv, found := map_get_opt(vm, b, e.key)
		if !found || !data_equals_visited(vm, e.value, bv, active) {
			return false
		}
	}
	return true
}

format_map :: proc(vm: ^VM, m: ^heap.Map, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	format_map_into_visited(vm, &b, m, allocator, nil)
	return strings.to_string(b)
}

format_map_into_visited :: proc(vm: ^VM, b: ^strings.Builder, m: ^heap.Map, allocator: mem.Allocator, active: ^RefVisitNode) {
	fmt.sbprint(b, "MutableMap(" if m.is_mutable else "Map(")
	first := true
	for e in m.entries {
		if !e.active do continue
		if !first {
			fmt.sbprint(b, ", ")
		}
		first = false
		format_data_into_visited(vm, b, e.key, allocator, active)
		fmt.sbprint(b, " -> ")
		format_data_into_visited(vm, b, e.value, allocator, active)
	}
	fmt.sbprint(b, ")")
}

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
	if types.has_heap_ref(elem) {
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
	format_set_into_visited(vm, &b, s, allocator, nil)
	return strings.to_string(b)
}

format_set_into_visited :: proc(vm: ^VM, b: ^strings.Builder, s: ^heap.Set, allocator: mem.Allocator, active: ^RefVisitNode) {
	fmt.sbprint(b, "MutableSet(" if s.is_mutable else "Set(")
	first := true
	for e in s.elems {
		if !e.active do continue
		if !first {
			fmt.sbprint(b, ", ")
		}
		first = false
		format_data_into_visited(vm, b, e.elem, allocator, active)
	}
	fmt.sbprint(b, ")")
}
