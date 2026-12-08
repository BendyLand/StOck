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

data_equals :: proc(vm: ^VM, lhs, rhs: types.Data) -> bool {
	if host_stack_exhausted() {
		_ = raise_stack_overflow(vm, "value nesting", effective_call_depth_limit(vm), context.temp_allocator)
		return false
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
				if !data_equals(vm, va.fields[i], vb.fields[i]) {
					return false
				}
			}
			return true
		}
		sa, is_sa := obj_a.(^heap.Struct)
		sb, is_sb := obj_b.(^heap.Struct)
		if is_sa && is_sb {
			// `case class` instances store `"$fields"` metadata and use structural equality!
			_, case_a := sa.fields["$fields"]
			_, case_b := sb.fields["$fields"]
			if case_a && case_b && sa.type_name == sb.type_name && len(sa.fields) == len(sb.fields) {
				for k, fva in sa.fields {
					fvb, has_k := sb.fields[k]
					if !has_k || !data_equals(vm, fva, fvb) {
						return false
					}
				}
				return true
			}
			return false
		}
		la, is_la := obj_a.(^heap.List)
		lb, is_lb := obj_b.(^heap.List)
		if is_la && is_lb {
			if len(la) != len(lb) {
				return false
			}
			for i in 0 ..< len(la) {
				if !data_equals(vm, la[i], lb[i]) {
					return false
				}
			}
			return true
		}
		ba, is_ba := obj_a.(^heap.Bytes)
		bb, is_bb := obj_b.(^heap.Bytes)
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
			return maps_equal(vm, ma, mb)
		}
		sta, is_sta := obj_a.(^heap.Set)
		stb, is_stb := obj_b.(^heap.Set)
		if is_sta && is_stb {
			return sets_equal(vm, sta, stb)
		}
		dqa, is_dqa := obj_a.(^heap.Deque)
		dqb, is_dqb := obj_b.(^heap.Deque)
		if is_dqa && is_dqb {
			return deques_equal(vm, dqa, dqb)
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

format_data :: proc(vm: ^VM, val: types.Data, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	format_data_into(vm, &b, val, allocator)
	return strings.to_string(b)
}

// Streams `val`'s display form into `b` (no intermediate per-level strings, so deep
// structures format in linear time). Fails with a clean StackOverflowError instead
// of exhausting the host stack on pathologically deep values.
format_data_into :: proc(vm: ^VM, b: ^strings.Builder, val: types.Data, allocator: mem.Allocator) {
	if host_stack_exhausted() {
		_ = raise_stack_overflow(vm, "value nesting", effective_call_depth_limit(vm), allocator)
		strings.write_string(b, "...")
		return
	}
	switch v in val.value {
	case nil:
		strings.write_string(b, strings.clone("()", allocator))
		return
	case string:
		strings.write_string(b, strings.clone(v, allocator))
		return
	case i64:
		strings.write_string(b, fmt.aprintf("%d", v, allocator = allocator))
		return
	case f64:
		if math.is_nan(v) {
			strings.write_string(b, strings.clone("NaN", allocator))
			return
		}
		if math.is_inf(v, 1) {
			strings.write_string(b, strings.clone("Infinity", allocator))
			return
		}
		if math.is_inf(v, -1) {
			strings.write_string(b, strings.clone("-Infinity", allocator))
			return
		}
		raw := fmt.aprintf("%v", v, allocator = allocator)
		if !strings.contains_any(raw, ".eE") {
			strings.write_string(b, fmt.aprintf("%s.0", raw, allocator = allocator))
			return
		}
		strings.write_string(b, raw)
		return
	case bool:
		strings.write_string(b, strings.clone("true" if v else "false", allocator))
		return
	case rune:
		buf := [1]rune{v}
		strings.write_string(b, utf8.runes_to_string(buf[:], allocator))
		return
	case types.ref:
		obj, ok := heap_lookup(vm, i64(v))
		if !ok {
			strings.write_string(b, fmt.aprintf("<ref:%d>", i64(v), allocator = allocator))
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
					format_data_into(vm, b, x.fields[i], allocator)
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
				format_data_into(vm, b, x.fields[i], allocator)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.Struct:
			p_key := fmt.aprintf("%s.$get$toString", x.type_name, allocator = allocator)
			if pc_addr, has_p := vm.methods[p_key]; has_p {
				if custom, ok_c := eval_method_sync(vm, pc_addr, val, allocator); ok_c && custom.kind == string {
					strings.write_string(b, utils.to_string(custom.value))
					return
				}
			}
			m_key := fmt.aprintf("%s.toString", x.type_name, allocator = allocator)
			if pc_addr, has_m := vm.methods[m_key]; has_m {
				if custom, ok_c := eval_method_sync(vm, pc_addr, val, allocator); ok_c && custom.kind == string {
					strings.write_string(b, utils.to_string(custom.value))
					return
				}
			}
			if fcsv_data, is_case := x.fields["$fields"]; is_case {
				fcsv := utils.to_string(fcsv_data.value)
				fmt.sbprintf(b, "%s(", short_type_name(x.type_name))
				if fcsv != "" {
					fnames := strings.split(fcsv, ",", allocator)
					for fname, idx in fnames {
						if idx > 0 {
							fmt.sbprint(b, ", ")
						}
						if fv, has_f := x.fields[fname]; has_f {
							format_data_into(vm, b, fv, allocator)
						}
					}
				}
				fmt.sbprint(b, ")")
				return
			}
			strings.write_string(b, fmt.aprintf("%s(...)", short_type_name(x.type_name), allocator = allocator))
			return
		case ^heap.List:
			fmt.sbprint(b, "List(")
			for i in 0 ..< len(x) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into(vm, b, x[i], allocator)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.Array:
			fmt.sbprint(b, "Array(")
			for i in 0 ..< len(x) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into(vm, b, x[i], allocator)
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
				format_data_into(vm, b, x.elems[i], allocator)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.Map:
			strings.write_string(b, format_map(vm, x, allocator))
			return
		case ^heap.Set:
			strings.write_string(b, format_set(vm, x, allocator))
			return
		case ^heap.Deque:
			fmt.sbprint(b, "Deque(")
			for i in 0 ..< x.count {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into(vm, b, deque_get(x, i), allocator)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.PriorityQueue:
			fmt.sbprint(b, "PriorityQueue(")
			for i in 0 ..< len(x.elems) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into(vm, b, x.elems[i], allocator)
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
			format_data_into(vm, b, x.value, allocator)
			return
		}
	}
	strings.write_string(b, strings.clone("", allocator))
	return
}
