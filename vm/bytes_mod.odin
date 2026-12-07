package vm

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:unicode/utf8"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Built-in Result[T, E], IoError, and NetError Runtime Support
// ============================================================================

alloc_ok_variant :: proc(vm: ^VM, inner: types.Data) -> types.Data {
	v := new(heap.Variant)
	v.tag = "Result#Ok"
	v.fields = make([dynamic]types.Data, 1)
	v.fields[0] = inner
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
}

alloc_err_variant :: proc(vm: ^VM, err_val: types.Data) -> types.Data {
	v := new(heap.Variant)
	v.tag = "Result#Err"
	v.fields = make([dynamic]types.Data, 1)
	v.fields[0] = err_val
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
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

eval_result_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	v: ^heap.Variant,
	is_ok: bool,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "isOk", "isSuccess":
		return types.data(is_ok, nil), true
	case "isErr", "isFailure":
		return types.data(!is_ok, nil), true
	case "get", "unwrap":
		assert_msg(is_ok && len(v.fields) == 1, "Result.unwrap called on Err", vm, allocator)
		return v.fields[0], true
	case "unwrapErr":
		assert_msg(!is_ok && len(v.fields) == 1, "Result.unwrapErr called on Ok", vm, allocator)
		return v.fields[0], true
	case "toOption":
		if is_ok && len(v.fields) == 1 {
			return alloc_some_variant(vm, v.fields[0]), true
		}
		return alloc_none_variant(vm), true
	case "errOption":
		if !is_ok && len(v.fields) == 1 {
			return alloc_some_variant(vm, v.fields[0]), true
		}
		return alloc_none_variant(vm), true
	case "toString":
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	return types.Data{}, false
}

handle_result_invoke_method :: proc(
	vm: ^VM,
	receiver: types.Data,
	v: ^heap.Variant,
	is_ok: bool,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args := make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator)

	if arity == 0 {
		if prop_val, ok_p := eval_result_property(vm, receiver, v, is_ok, method_name, allocator); ok_p {
			push(vm, prop_val)
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "getOrElse":
			push(vm, v.fields[0] if is_ok && len(v.fields) == 1 else args[0])
			return false
		case "unwrapOrElse":
			if is_ok && len(v.fields) == 1 {
				push(vm, v.fields[0])
				return false
			}
			call_arg := [1]types.Data{v.fields[0]}
			fallback, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, fallback)
			return false
		case "orElse":
			push(vm, receiver if is_ok else args[0])
			return false
		case "map":
			if !is_ok {
				push(vm, receiver)
				return false
			}
			call_arg := [1]types.Data{v.fields[0]}
			mapped, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, alloc_ok_variant(vm, mapped))
			return false
		case "mapErr":
			if is_ok {
				push(vm, receiver)
				return false
			}
			call_arg := [1]types.Data{v.fields[0]}
			mapped_e, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, alloc_err_variant(vm, mapped_e))
			return false
		case "flatMap":
			if !is_ok {
				push(vm, receiver)
				return false
			}
			call_arg := [1]types.Data{v.fields[0]}
			res_next, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, res_next)
			return false
		case "foreach":
			if is_ok && len(v.fields) == 1 {
				call_arg := [1]types.Data{v.fields[0]}
				_, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return false
			}
			push(vm, types.data(nil, nil))
			return false
		case "contains":
			push(vm, types.data(is_ok && len(v.fields) == 1 && data_equals(vm, v.fields[0], args[0]), nil))
			return false
		case "exists":
			if !is_ok {
				push(vm, types.data(false, nil))
				return false
			}
			call_arg := [1]types.Data{v.fields[0]}
			matched, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, types.data(utils.to_bool(matched.value), nil))
			return false
		}
	}

	if arity == 2 && method_name == "fold" {
		if !is_ok {
			call_arg := [1]types.Data{v.fields[0]}
			out, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
			if !ok_c do return false
			push(vm, out)
			return false
		}
		call_arg := [1]types.Data{v.fields[0]}
		out, ok_c := eval_callable_sync(vm, args[1], call_arg[:], allocator)
		if !ok_c do return false
		push(vm, out)
		return false
	}

	fmt.eprintfln("Unknown Result method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

handle_error_variant_member :: proc(
	vm: ^VM,
	receiver: types.Data,
	v: ^heap.Variant,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	short := variant_short_tag(v.tag)
	switch member {
	case "kind":
		return types.Data{kind = string, value = strings.clone(short, allocator)}, true
	case "message":
		if len(v.fields) > 0 {
			return types.Data{kind = string, value = format_data(vm, v.fields[0], allocator)}, true
		}
		return types.Data{kind = string, value = strings.clone(short, allocator)}, true
	case "toString":
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	return types.Data{}, false
}

alloc_std_error_case :: proc(vm: ^VM, prefix: string, case_name: string, args: []types.Data, allocator: mem.Allocator) -> types.Data {
	v := new(heap.Variant)
	v.tag = fmt.aprintf("%s#%s", prefix, case_name, allocator = allocator)
	v.fields = make([dynamic]types.Data, len(args))
	for a, idx in args {
		v.fields[idx] = a
	}
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
}

// ============================================================================
// Native Bytes ([dynamic]u8) Heap Object & Bytes#Module Support
// ============================================================================

is_bytes_module_tag :: proc(tag: string) -> bool {
	return tag == "Bytes#Module"
}

make_bytes_from_slice :: proc(vm: ^VM, raw: []u8) -> types.Data {
	b := new(heap.Bytes)
	b^ = make(heap.Bytes, len(raw))
	if len(raw) > 0 {
		copy(b[:], raw)
	}
	id := alloc_heap_obj(vm, b)
	return types.data(types.ref(id), nil)
}

coerce_byte_val :: proc(d: types.Data) -> u8 {
	if d.kind == rune {
		return u8(i32(d.value.(rune)) & 0xFF)
	}
	return u8(utils.to_int(d.value) & 0xFF)
}

hex_nibble :: proc(ch: u8) -> (u8, bool) {
	if ch >= '0' && ch <= '9' do return ch - '0', true
	if ch >= 'a' && ch <= 'f' do return ch - 'a' + 10, true
	if ch >= 'A' && ch <= 'F' do return ch - 'A' + 10, true
	return 0, false
}

encode_bytes_hex :: proc(raw: []u8, allocator: mem.Allocator) -> string {
	if len(raw) == 0 {
		return ""
	}
	lut := "0123456789abcdef"
	out := make([]u8, len(raw) * 2, allocator)
	for b, idx in raw {
		out[idx * 2] = lut[b >> 4]
		out[idx * 2 + 1] = lut[b & 0x0F]
	}
	return string(out)
}

decode_hex_bytes :: proc(vm: ^VM, hex_in: string, allocator: mem.Allocator) -> types.Data {
	trimmed := strings.trim_space(hex_in)
	if len(trimmed) >= 2 && trimmed[0] == '0' && (trimmed[1] == 'x' || trimmed[1] == 'X') {
		trimmed = trimmed[2:]
	}
	if len(trimmed) % 2 != 0 {
		return alloc_err_variant(vm, types.data("Hex string must have even length", allocator))
	}
	n := len(trimmed) / 2
	raw := make([]u8, n, allocator)
	for i in 0 ..< n {
		hi, ok_hi := hex_nibble(trimmed[i * 2])
		lo, ok_lo := hex_nibble(trimmed[i * 2 + 1])
		if !ok_hi || !ok_lo {
			return alloc_err_variant(vm, types.data("Invalid hexadecimal character", allocator))
		}
		raw[i] = (hi << 4) | lo
	}
	return alloc_ok_variant(vm, make_bytes_from_slice(vm, raw))
}

handle_bytes_module_get_member :: proc(vm: ^VM, member: string, allocator: mem.Allocator) -> bool {
	switch member {
	case "empty":
		push(vm, make_bytes_from_slice(vm, nil))
		return false
	case "toString":
		push(vm, types.Data{kind = string, value = "Bytes"})
		return false
	}
	fmt.eprintfln("Unknown Bytes module member '%s'", member)
	vm_fatal_exit(vm)
}

handle_bytes_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args := make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator) // pop Bytes#Module receiver

	if method_name == "of" {
		raw := make([]u8, arity, allocator)
		for a, idx in args {
			raw[idx] = coerce_byte_val(a)
		}
		push(vm, make_bytes_from_slice(vm, raw))
		return false
	}

	if arity == 0 && method_name == "empty" {
		push(vm, make_bytes_from_slice(vm, nil))
		return false
	}

	if arity == 1 {
		switch method_name {
		case "alloc":
			sz := int(utils.to_int(args[0].value))
			assert_msg(sz >= 0, "Bytes.alloc requires non-negative size", vm, allocator)
			b := new(heap.Bytes)
			b^ = make(heap.Bytes, sz)
			id := alloc_heap_obj(vm, b)
			push(vm, types.data(types.ref(id), nil))
			return false
		case "fromString":
			s := utils.to_string(args[0].value)
			push(vm, make_bytes_from_slice(vm, transmute([]u8)s))
			return false
		case "fromSeq", "fromList", "fromArray":
			elems := extract_seq_slice(vm, args[0], allocator)
			raw := make([]u8, len(elems), allocator)
			for el, idx in elems {
				raw[idx] = coerce_byte_val(el)
			}
			push(vm, make_bytes_from_slice(vm, raw))
			return false
		case "fromHex":
			push(vm, decode_hex_bytes(vm, utils.to_string(args[0].value), allocator))
			return false
		}
	}

	if arity == 2 && method_name == "alloc" {
		sz := int(utils.to_int(args[0].value))
		fill_b := coerce_byte_val(args[1])
		assert_msg(sz >= 0, "Bytes.alloc requires non-negative size", vm, allocator)
		b := new(heap.Bytes)
		b^ = make(heap.Bytes, sz)
		for idx in 0 ..< sz {
			b[idx] = fill_b
		}
		id := alloc_heap_obj(vm, b)
		push(vm, types.data(types.ref(id), nil))
		return false
	}

	fmt.eprintfln("Unknown Bytes module method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

eval_bytes_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	b: ^heap.Bytes,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "length", "size":
		return types.data(i64(len(b)), nil), true
	case "isEmpty":
		return types.data(len(b) == 0, nil), true
	case "nonEmpty":
		return types.data(len(b) > 0, nil), true
	case "toHex":
		return types.Data{kind = string, value = encode_bytes_hex(b[:], allocator)}, true
	case "asString", "toUtf8":
		return types.Data{kind = string, value = strings.clone_from_bytes(b[:], allocator)}, true
	case "decodeUtf8":
		raw_view := string(b[:])
		if !utf8.valid_string(raw_view) {
			return alloc_err_variant(vm, types.data("Invalid UTF-8 byte sequence", allocator)), true
		}
		return alloc_ok_variant(vm, types.Data{kind = string, value = strings.clone_from_bytes(b[:], allocator)}), true
	case "toList":
		elems := make([]types.Data, len(b), allocator)
		for v, idx in b {
			elems[idx] = types.data(i64(v), nil)
		}
		return make_list_from_slice(vm, elems), true
	case "toArray":
		elems := make([]types.Data, len(b), allocator)
		for v, idx in b {
			elems[idx] = types.data(i64(v), nil)
		}
		return make_array_from_slice(vm, elems), true
	case "clone":
		return make_bytes_from_slice(vm, b[:]), true
	case "toString":
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	return types.Data{}, false
}

check_bytes_span :: proc(b: ^heap.Bytes, offset: int, width: int, vm: ^VM, allocator: mem.Allocator) {
	assert_msg(offset >= 0 && offset + width <= len(b), "Bytes binary read/write out of bounds", vm, allocator)
}

read_u16_le :: proc(raw: []u8) -> u16 {
	return u16(raw[0]) | (u16(raw[1]) << 8)
}

read_u16_be :: proc(raw: []u8) -> u16 {
	return (u16(raw[0]) << 8) | u16(raw[1])
}

read_u32_le :: proc(raw: []u8) -> u32 {
	return u32(raw[0]) | (u32(raw[1]) << 8) | (u32(raw[2]) << 16) | (u32(raw[3]) << 24)
}

read_u32_be :: proc(raw: []u8) -> u32 {
	return (u32(raw[0]) << 24) | (u32(raw[1]) << 16) | (u32(raw[2]) << 8) | u32(raw[3])
}

read_u64_le :: proc(raw: []u8) -> u64 {
	res: u64 = 0
	for s in 0 ..< 8 {
		res |= u64(raw[s]) << uint(s * 8)
	}
	return res
}

read_u64_be :: proc(raw: []u8) -> u64 {
	res: u64 = 0
	for s in 0 ..< 8 {
		res = (res << 8) | u64(raw[s])
	}
	return res
}

write_u16_le :: proc(raw: []u8, v: u16) {
	raw[0] = u8(v & 0xFF)
	raw[1] = u8((v >> 8) & 0xFF)
}

write_u16_be :: proc(raw: []u8, v: u16) {
	raw[0] = u8((v >> 8) & 0xFF)
	raw[1] = u8(v & 0xFF)
}

write_u32_le :: proc(raw: []u8, v: u32) {
	raw[0] = u8(v & 0xFF)
	raw[1] = u8((v >> 8) & 0xFF)
	raw[2] = u8((v >> 16) & 0xFF)
	raw[3] = u8((v >> 24) & 0xFF)
}

write_u32_be :: proc(raw: []u8, v: u32) {
	raw[0] = u8((v >> 24) & 0xFF)
	raw[1] = u8((v >> 16) & 0xFF)
	raw[2] = u8((v >> 8) & 0xFF)
	raw[3] = u8(v & 0xFF)
}

write_u64_le :: proc(raw: []u8, v: u64) {
	for s in 0 ..< 8 {
		raw[s] = u8((v >> uint(s * 8)) & 0xFF)
	}
}

write_u64_be :: proc(raw: []u8, v: u64) {
	for s in 0 ..< 8 {
		raw[7 - s] = u8((v >> uint(s * 8)) & 0xFF)
	}
}

handle_bytes_invoke_method :: proc(
	vm: ^VM,
	receiver: types.Data,
	b: ^heap.Bytes,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args := make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator)

	if arity == 0 {
		if method_name == "clear" {
			clear(b)
			push(vm, types.data(nil, nil))
			return false
		}
		if prop_val, ok_p := eval_bytes_property(vm, receiver, b, method_name, allocator); ok_p {
			push(vm, prop_val)
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "apply":
			idx := int(utils.to_int(args[0].value))
			assert_msg(idx >= 0 && idx < len(b), "Bytes index out of bounds", vm, allocator)
			push(vm, types.data(i64(b[idx]), nil))
			return false
		case "contains":
			needle := coerce_byte_val(args[0])
			found := false
			for item in b {
				if item == needle {
					found = true
					break
				}
			}
			push(vm, types.data(found, nil))
			return false
		case "append", "push":
			append(b, coerce_byte_val(args[0]))
			push(vm, types.data(nil, nil))
			return false
		case "appendBytes":
			assert_msg(args[0].kind == types.ref, "Bytes.appendBytes expects Bytes", vm, allocator)
			other, is_b := vm.heap.objects[i64(args[0].value.(types.ref))].(^heap.Bytes)
			assert_msg(is_b, "Bytes.appendBytes expects Bytes", vm, allocator)
			if b == other {
				snap := make([]u8, len(other), allocator)
				copy(snap, other[:])
				append(b, ..snap)
			} else {
				append(b, ..other[:])
			}
			push(vm, types.data(nil, nil))
			return false
		case "concat":
			assert_msg(args[0].kind == types.ref, "Bytes.concat expects Bytes", vm, allocator)
			other, is_b := vm.heap.objects[i64(args[0].value.(types.ref))].(^heap.Bytes)
			assert_msg(is_b, "Bytes.concat expects Bytes", vm, allocator)
			out := make([]u8, len(b) + len(other), allocator)
			copy(out[:len(b)], b[:])
			copy(out[len(b):], other[:])
			push(vm, make_bytes_from_slice(vm, out))
			return false
		case "resize":
			n := int(utils.to_int(args[0].value))
			assert_msg(n >= 0, "Bytes.resize requires non-negative length", vm, allocator)
			old_len := len(b)
			resize(b, n)
			for idx in old_len ..< n {
				b[idx] = 0
			}
			push(vm, types.data(nil, nil))
			return false
		case "fill":
			fv := coerce_byte_val(args[0])
			for idx in 0 ..< len(b) {
				b[idx] = fv
			}
			push(vm, types.data(nil, nil))
			return false
		case "readU8":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 1, vm, allocator)
			push(vm, types.data(i64(b[off]), nil))
			return false
		case "readI8":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 1, vm, allocator)
			push(vm, types.data(i64(transmute(i8)b[off]), nil))
			return false
		case "readU16LE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 2, vm, allocator)
			push(vm, types.data(i64(read_u16_le(b[off : off + 2])), nil))
			return false
		case "readU16BE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 2, vm, allocator)
			push(vm, types.data(i64(read_u16_be(b[off : off + 2])), nil))
			return false
		case "readI16LE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 2, vm, allocator)
			push(vm, types.data(i64(transmute(i16)read_u16_le(b[off : off + 2])), nil))
			return false
		case "readI16BE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 2, vm, allocator)
			push(vm, types.data(i64(transmute(i16)read_u16_be(b[off : off + 2])), nil))
			return false
		case "readU32LE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 4, vm, allocator)
			push(vm, types.data(i64(read_u32_le(b[off : off + 4])), nil))
			return false
		case "readU32BE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 4, vm, allocator)
			push(vm, types.data(i64(read_u32_be(b[off : off + 4])), nil))
			return false
		case "readI32LE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 4, vm, allocator)
			push(vm, types.data(i64(transmute(i32)read_u32_le(b[off : off + 4])), nil))
			return false
		case "readI32BE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 4, vm, allocator)
			push(vm, types.data(i64(transmute(i32)read_u32_be(b[off : off + 4])), nil))
			return false
		case "readI64LE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 8, vm, allocator)
			push(vm, types.data(transmute(i64)read_u64_le(b[off : off + 8]), nil))
			return false
		case "readI64BE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 8, vm, allocator)
			push(vm, types.data(transmute(i64)read_u64_be(b[off : off + 8]), nil))
			return false
		case "readF64LE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 8, vm, allocator)
			push(vm, types.data(transmute(f64)read_u64_le(b[off : off + 8]), nil))
			return false
		case "readF64BE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 8, vm, allocator)
			push(vm, types.data(transmute(f64)read_u64_be(b[off : off + 8]), nil))
			return false
		}
	}

	if arity == 2 {
		switch method_name {
		case "slice":
			start_i := int(utils.to_int(args[0].value))
			end_i := int(utils.to_int(args[1].value))
			assert_msg(start_i >= 0 && end_i >= start_i && end_i <= len(b), "Bytes.slice out of bounds", vm, allocator)
			push(vm, make_bytes_from_slice(vm, b[start_i:end_i]))
			return false
		case "writeU8":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 1, vm, allocator)
			b[off] = coerce_byte_val(args[1])
			push(vm, types.data(nil, nil))
			return false
		case "writeU16LE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 2, vm, allocator)
			write_u16_le(b[off : off + 2], u16(utils.to_int(args[1].value) & 0xFFFF))
			push(vm, types.data(nil, nil))
			return false
		case "writeU16BE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 2, vm, allocator)
			write_u16_be(b[off : off + 2], u16(utils.to_int(args[1].value) & 0xFFFF))
			push(vm, types.data(nil, nil))
			return false
		case "writeU32LE", "writeI32LE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 4, vm, allocator)
			write_u32_le(b[off : off + 4], u32(transmute(u64)utils.to_int(args[1].value) & 0xFFFFFFFF))
			push(vm, types.data(nil, nil))
			return false
		case "writeU32BE", "writeI32BE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 4, vm, allocator)
			write_u32_be(b[off : off + 4], u32(transmute(u64)utils.to_int(args[1].value) & 0xFFFFFFFF))
			push(vm, types.data(nil, nil))
			return false
		case "writeI64LE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 8, vm, allocator)
			write_u64_le(b[off : off + 8], transmute(u64)utils.to_int(args[1].value))
			push(vm, types.data(nil, nil))
			return false
		case "writeI64BE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 8, vm, allocator)
			write_u64_be(b[off : off + 8], transmute(u64)utils.to_int(args[1].value))
			push(vm, types.data(nil, nil))
			return false
		case "writeF64LE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 8, vm, allocator)
			write_u64_le(b[off : off + 8], transmute(u64)to_math_f64(args[1]))
			push(vm, types.data(nil, nil))
			return false
		case "writeF64BE":
			off := int(utils.to_int(args[0].value))
			check_bytes_span(b, off, 8, vm, allocator)
			write_u64_be(b[off : off + 8], transmute(u64)to_math_f64(args[1]))
			push(vm, types.data(nil, nil))
			return false
		}
	}

	fmt.eprintfln("Unknown Bytes method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}
