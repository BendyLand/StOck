package vm

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

import "../heap"
import "../types"
import "../utils"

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

@(rodata)
B64_STD_LUT := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
@(rodata)
B64_URL_LUT := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

encode_base64_bytes :: proc(raw: []u8, url_safe: bool, padded: bool, allocator: mem.Allocator) -> string {
	if len(raw) == 0 {
		return ""
	}
	lut := B64_URL_LUT if url_safe else B64_STD_LUT
	full_groups := len(raw) / 3
	rem := len(raw) % 3
	out_cap := full_groups * 4 + (4 if (rem > 0 && padded) else (rem + 1 if rem > 0 else 0))
	out := make([]u8, out_cap, allocator)
	wi := 0
	ri := 0
	for _ in 0 ..< full_groups {
		b0 := u32(raw[ri])
		b1 := u32(raw[ri + 1])
		b2 := u32(raw[ri + 2])
		v := (b0 << 16) | (b1 << 8) | b2
		out[wi] = lut[(v >> 18) & 0x3F]
		out[wi + 1] = lut[(v >> 12) & 0x3F]
		out[wi + 2] = lut[(v >> 6) & 0x3F]
		out[wi + 3] = lut[v & 0x3F]
		ri += 3
		wi += 4
	}
	if rem == 1 {
		b0 := u32(raw[ri])
		out[wi] = lut[(b0 >> 2) & 0x3F]
		out[wi + 1] = lut[(b0 << 4) & 0x3F]
		wi += 2
		if padded {
			out[wi] = '='
			out[wi + 1] = '='
			wi += 2
		}
	} else if rem == 2 {
		b0 := u32(raw[ri])
		b1 := u32(raw[ri + 1])
		v := (b0 << 8) | b1
		out[wi] = lut[(v >> 10) & 0x3F]
		out[wi + 1] = lut[(v >> 4) & 0x3F]
		out[wi + 2] = lut[(v << 2) & 0x3F]
		wi += 3
		if padded {
			out[wi] = '='
			wi += 1
		}
	}
	return string(out[:wi])
}

b64_sextet :: #force_inline proc(ch: u8) -> (u32, bool) {
	if ch >= 'A' && ch <= 'Z' do return u32(ch - 'A'), true
	if ch >= 'a' && ch <= 'z' do return u32(ch - 'a' + 26), true
	if ch >= '0' && ch <= '9' do return u32(ch - '0' + 52), true
	if ch == '+' || ch == '-' do return 62, true
	if ch == '/' || ch == '_' do return 63, true
	return 0, false
}

decode_base64_raw :: proc(input: string, allocator: mem.Allocator) -> ([]u8, string, bool) {
	// Strip ASCII whitespace (`\r`, `\n`, `' '`, `'\t'`)
	clean := make([dynamic]u8, 0, len(input), allocator)
	for i in 0 ..< len(input) {
		ch := input[i]
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
			continue
		}
		append(&clean, ch)
	}
	n := len(clean)
	if n == 0 {
		return nil, "", true
	}
	pad := 0
	for n > 0 && clean[n - 1] == '=' {
		pad += 1
		n -= 1
	}
	if pad > 2 {
		return nil, "Invalid Base64 padding", false
	}
	if pad > 0 && ((n + pad) % 4 != 0) {
		return nil, "Invalid padded Base64 length", false
	}
	rem := n % 4
	if rem == 1 {
		return nil, "Invalid Base64 input length", false
	}

	out_len := (n / 4) * 3 + (1 if rem == 2 else (2 if rem == 3 else 0))
	out := make([]u8, out_len, allocator)
	wi := 0
	ri := 0
	for ri + 4 <= n {
		s0, ok0 := b64_sextet(clean[ri])
		s1, ok1 := b64_sextet(clean[ri + 1])
		s2, ok2 := b64_sextet(clean[ri + 2])
		s3, ok3 := b64_sextet(clean[ri + 3])
		if !ok0 || !ok1 || !ok2 || !ok3 {
			return nil, "Invalid character in Base64 string", false
		}
		v := (s0 << 18) | (s1 << 12) | (s2 << 6) | s3
		out[wi] = u8((v >> 16) & 0xFF)
		out[wi + 1] = u8((v >> 8) & 0xFF)
		out[wi + 2] = u8(v & 0xFF)
		ri += 4
		wi += 3
	}
	if rem == 2 {
		s0, ok0 := b64_sextet(clean[ri])
		s1, ok1 := b64_sextet(clean[ri + 1])
		if !ok0 || !ok1 {
			return nil, "Invalid character in Base64 string", false
		}
		v := (s0 << 6) | s1
		out[wi] = u8((v >> 4) & 0xFF)
	} else if rem == 3 {
		s0, ok0 := b64_sextet(clean[ri])
		s1, ok1 := b64_sextet(clean[ri + 1])
		s2, ok2 := b64_sextet(clean[ri + 2])
		if !ok0 || !ok1 || !ok2 {
			return nil, "Invalid character in Base64 string", false
		}
		v := (s0 << 12) | (s1 << 6) | s2
		out[wi] = u8((v >> 10) & 0xFF)
		out[wi + 1] = u8((v >> 2) & 0xFF)
	}
	return out, "", true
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
		case "fromString", "fromUtf8":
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
		case "fromBase64":
			decoded, err_msg, ok_b := decode_base64_raw(utils.to_string(args[0].value), allocator)
			if !ok_b {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
			} else {
				push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, decoded)))
			}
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
	case "toBase64":
		return types.Data{kind = string, value = encode_base64_bytes(b[:], false, true, allocator)}, true
	case "toBase64Url":
		return types.Data{kind = string, value = encode_base64_bytes(b[:], true, false, allocator)}, true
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

check_bytes_span :: proc(b: ^heap.Bytes, offset: int, width: int, vm: ^VM, allocator: mem.Allocator) -> bool {
	if offset < 0 || offset + width > len(b) {
		if comptime_abort(vm, "Bytes binary read/write out of bounds") do return false
		assert_msg(false, "Bytes binary read/write out of bounds", vm, allocator)
	}
	return true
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
		case "apply", "get":
			idx := int(utils.to_int(args[0].value))
			if idx < 0 || idx >= len(b) {
				if comptime_abort(vm, "Bytes index out of bounds") do return false
				assert_msg(false, "Bytes index out of bounds", vm, allocator)
			}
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
			other, is_b := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Bytes)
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
			other, is_b := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Bytes)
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
			if !check_bytes_span(b, off, 1, vm, allocator) do return false
			push(vm, types.data(i64(b[off]), nil))
			return false
		case "readI8":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 1, vm, allocator) do return false
			push(vm, types.data(i64(transmute(i8)b[off]), nil))
			return false
		case "readU16LE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 2, vm, allocator) do return false
			push(vm, types.data(i64(read_u16_le(b[off : off + 2])), nil))
			return false
		case "readU16BE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 2, vm, allocator) do return false
			push(vm, types.data(i64(read_u16_be(b[off : off + 2])), nil))
			return false
		case "readI16LE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 2, vm, allocator) do return false
			push(vm, types.data(i64(transmute(i16)read_u16_le(b[off : off + 2])), nil))
			return false
		case "readI16BE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 2, vm, allocator) do return false
			push(vm, types.data(i64(transmute(i16)read_u16_be(b[off : off + 2])), nil))
			return false
		case "readU32LE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 4, vm, allocator) do return false
			push(vm, types.data(i64(read_u32_le(b[off : off + 4])), nil))
			return false
		case "readU32BE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 4, vm, allocator) do return false
			push(vm, types.data(i64(read_u32_be(b[off : off + 4])), nil))
			return false
		case "readI32LE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 4, vm, allocator) do return false
			push(vm, types.data(i64(transmute(i32)read_u32_le(b[off : off + 4])), nil))
			return false
		case "readI32BE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 4, vm, allocator) do return false
			push(vm, types.data(i64(transmute(i32)read_u32_be(b[off : off + 4])), nil))
			return false
		case "readI64LE", "readU64LE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 8, vm, allocator) do return false
			push(vm, types.data(transmute(i64)read_u64_le(b[off : off + 8]), nil))
			return false
		case "readI64BE", "readU64BE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 8, vm, allocator) do return false
			push(vm, types.data(transmute(i64)read_u64_be(b[off : off + 8]), nil))
			return false
		case "readF32LE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 4, vm, allocator) do return false
			push(vm, types.data(f64(transmute(f32)read_u32_le(b[off : off + 4])), nil))
			return false
		case "readF32BE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 4, vm, allocator) do return false
			push(vm, types.data(f64(transmute(f32)read_u32_be(b[off : off + 4])), nil))
			return false
		case "readF64LE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 8, vm, allocator) do return false
			push(vm, types.data(transmute(f64)read_u64_le(b[off : off + 8]), nil))
			return false
		case "readF64BE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 8, vm, allocator) do return false
			push(vm, types.data(transmute(f64)read_u64_be(b[off : off + 8]), nil))
			return false
		}
	}

	if arity == 2 {
		switch method_name {
		case "slice":
			start_i := int(utils.to_int(args[0].value))
			end_i := int(utils.to_int(args[1].value))
			if start_i < 0 || end_i < start_i || end_i > len(b) {
				if comptime_abort(vm, "Bytes.slice out of bounds") do return false
				assert_msg(false, "Bytes.slice out of bounds", vm, allocator)
			}
			push(vm, make_bytes_from_slice(vm, b[start_i:end_i]))
			return false
		case "writeU8", "writeI8", "set", "update":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 1, vm, allocator) do return false
			b[off] = coerce_byte_val(args[1])
			push(vm, types.data(nil, nil))
			return false
		case "writeU16LE", "writeI16LE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 2, vm, allocator) do return false
			write_u16_le(b[off : off + 2], u16(utils.to_int(args[1].value) & 0xFFFF))
			push(vm, types.data(nil, nil))
			return false
		case "writeU16BE", "writeI16BE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 2, vm, allocator) do return false
			write_u16_be(b[off : off + 2], u16(utils.to_int(args[1].value) & 0xFFFF))
			push(vm, types.data(nil, nil))
			return false
		case "writeU32LE", "writeI32LE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 4, vm, allocator) do return false
			write_u32_le(b[off : off + 4], u32(transmute(u64)utils.to_int(args[1].value) & 0xFFFFFFFF))
			push(vm, types.data(nil, nil))
			return false
		case "writeU32BE", "writeI32BE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 4, vm, allocator) do return false
			write_u32_be(b[off : off + 4], u32(transmute(u64)utils.to_int(args[1].value) & 0xFFFFFFFF))
			push(vm, types.data(nil, nil))
			return false
		case "writeI64LE", "writeU64LE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 8, vm, allocator) do return false
			write_u64_le(b[off : off + 8], transmute(u64)utils.to_int(args[1].value))
			push(vm, types.data(nil, nil))
			return false
		case "writeI64BE", "writeU64BE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 8, vm, allocator) do return false
			write_u64_be(b[off : off + 8], transmute(u64)utils.to_int(args[1].value))
			push(vm, types.data(nil, nil))
			return false
		case "writeF32LE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 4, vm, allocator) do return false
			write_u32_le(b[off : off + 4], transmute(u32)f32(to_math_f64(args[1])))
			push(vm, types.data(nil, nil))
			return false
		case "writeF32BE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 4, vm, allocator) do return false
			write_u32_be(b[off : off + 4], transmute(u32)f32(to_math_f64(args[1])))
			push(vm, types.data(nil, nil))
			return false
		case "writeF64LE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 8, vm, allocator) do return false
			write_u64_le(b[off : off + 8], transmute(u64)to_math_f64(args[1]))
			push(vm, types.data(nil, nil))
			return false
		case "writeF64BE":
			off := int(utils.to_int(args[0].value))
			if !check_bytes_span(b, off, 8, vm, allocator) do return false
			write_u64_be(b[off : off + 8], transmute(u64)to_math_f64(args[1]))
			push(vm, types.data(nil, nil))
			return false
		}
	}

	fmt.eprintfln("Unknown Bytes method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// Unsigned 64-Bit `ULong` (`u64`) Companion Module & Helpers
// ============================================================================

format_u64_radix :: proc(v: u64, radix: int, allocator: mem.Allocator) -> string {
	digits := "0123456789abcdefghijklmnopqrstuvwxyz"
	base := u64(clamp(radix, 2, 36))
	if v == 0 {
		return "0"
	}
	buf: [68]u8
	pos := len(buf)
	cur := v
	for cur > 0 {
		pos -= 1
		buf[pos] = digits[cur % base]
		cur /= base
	}
	return strings.clone(string(buf[pos:]), allocator)
}

parse_u64_string :: proc(raw: string, radix: int) -> (u64, bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 || s[0] == '-' {
		return 0, false
	}
	if s[0] == '+' {
		s = s[1:]
	}
	if len(s) >= 2 && s[len(s) - 1] == 'L' || (len(s) >= 2 && s[len(s) - 1] == 'l') {
		s = s[:len(s) - 1]
	}
	if len(s) >= 2 && (s[len(s) - 1] == 'u' || s[len(s) - 1] == 'U') {
		s = s[:len(s) - 1]
	}
	eff_base := radix
	if radix == 10 && len(s) > 2 && s[0] == '0' {
		if s[1] == 'x' || s[1] == 'X' {
			eff_base = 16
			s = s[2:]
		} else if s[1] == 'b' || s[1] == 'B' {
			eff_base = 2
			s = s[2:]
		}
	}
	if len(s) == 0 {
		return 0, false
	}
	return strconv.parse_u64_of_base(s, eff_base)
}

coerce_to_u64 :: proc(vm: ^VM, d: types.Data, allocator: mem.Allocator) -> (u64, bool) {
	switch v in d.value {
	case i64:
		return transmute(u64)v, true
	case f64:
		if v < 0.0 || v >= 18446744073709551616.0 {
			return 0, false
		}
		return u64(v), true
	case rune:
		if v < 0 do return 0, false
		return u64(v), true
	case string:
		return parse_u64_string(v, 10)
	case nil, bool, types.ref:
		return 0, false
	}
	return 0, false
}

handle_ulong_module_get_member :: proc(vm: ^VM, member: string) -> bool {
	switch member {
	case "MaxValue", "MAX_VALUE":
		push(vm, types.data(transmute(i64)u64(0xFFFF_FFFF_FFFF_FFFF), nil))
		return false
	case "MinValue", "MIN_VALUE":
		push(vm, types.data(i64(0), nil))
		return false
	case "ordering":
		push(vm, alloc_variant_0(vm, "Ordering#ULong"))
		return false
	case "toString":
		push(vm, types.Data{kind = string, value = "ULong"})
		return false
	}
	fmt.eprintfln("Unknown ULong member '%s'", member)
	vm_fatal_exit(vm)
}

handle_ulong_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		return handle_ulong_module_get_member(vm, method_name)
	}
	if arity == 1 {
		switch method_name {
		case "of", "apply", "fromBits":
			push(vm, types.data(utils.to_int(args[0].value), nil))
			return false
		case "toString":
			u := transmute(u64)utils.to_int(args[0].value)
			push(vm, types.Data{kind = string, value = format_u64_radix(u, 10, allocator)})
			return false
		case "toHex", "toHexString":
			u := transmute(u64)utils.to_int(args[0].value)
			push(vm, types.Data{kind = string, value = format_u64_radix(u, 16, allocator)})
			return false
		case "toDouble":
			u := transmute(u64)utils.to_int(args[0].value)
			push(vm, types.data(f64(u), nil))
			return false
		case "parse":
			u, ok := parse_u64_string(utils.to_string(args[0].value), 10)
			if !ok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = "Invalid ULong string"}))
			} else {
				push(vm, alloc_ok_variant(vm, types.data(transmute(i64)u, nil)))
			}
			return false
		case "parseOpt":
			u, ok := parse_u64_string(utils.to_string(args[0].value), 10)
			if !ok {
				push(vm, alloc_none_variant(vm))
			} else {
				push(vm, alloc_some_variant(vm, types.data(transmute(i64)u, nil)))
			}
			return false
		}
	}
	if arity == 2 {
		switch method_name {
		case "compare":
			ua := transmute(u64)utils.to_int(args[0].value)
			ub := transmute(u64)utils.to_int(args[1].value)
			cmp: i64 = -1 if ua < ub else (1 if ua > ub else 0)
			push(vm, types.data(cmp, nil))
			return false
		case "lt":
			ua := transmute(u64)utils.to_int(args[0].value)
			ub := transmute(u64)utils.to_int(args[1].value)
			push(vm, types.data(ua < ub, nil))
			return false
		case "le":
			ua := transmute(u64)utils.to_int(args[0].value)
			ub := transmute(u64)utils.to_int(args[1].value)
			push(vm, types.data(ua <= ub, nil))
			return false
		case "gt":
			ua := transmute(u64)utils.to_int(args[0].value)
			ub := transmute(u64)utils.to_int(args[1].value)
			push(vm, types.data(ua > ub, nil))
			return false
		case "ge":
			ua := transmute(u64)utils.to_int(args[0].value)
			ub := transmute(u64)utils.to_int(args[1].value)
			push(vm, types.data(ua >= ub, nil))
			return false
		case "divide", "div":
			ua := transmute(u64)utils.to_int(args[0].value)
			ub := transmute(u64)utils.to_int(args[1].value)
			if ub == 0 {
				if comptime_abort(vm, "ULong division by zero") do return false
				assert_msg(false, "ULong division by zero", vm, allocator)
			}
			push(vm, types.data(transmute(i64)(ua / ub), nil))
			return false
		case "remainder", "rem", "mod":
			ua := transmute(u64)utils.to_int(args[0].value)
			ub := transmute(u64)utils.to_int(args[1].value)
			if ub == 0 {
				if comptime_abort(vm, "ULong remainder by zero") do return false
				assert_msg(false, "ULong remainder by zero", vm, allocator)
			}
			push(vm, types.data(transmute(i64)(ua % ub), nil))
			return false
		case "toString":
			u := transmute(u64)utils.to_int(args[0].value)
			radix := int(utils.to_int(args[1].value))
			assert_msg(radix >= 2 && radix <= 36, "ULong.toString radix must be between 2 and 36", vm, allocator)
			push(vm, types.Data{kind = string, value = format_u64_radix(u, radix, allocator)})
			return false
		case "parse":
			radix := int(utils.to_int(args[1].value))
			assert_msg(radix >= 2 && radix <= 36, "ULong.parse radix must be between 2 and 36", vm, allocator)
			u, ok := parse_u64_string(utils.to_string(args[0].value), radix)
			if !ok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = "Invalid ULong string"}))
			} else {
				push(vm, alloc_ok_variant(vm, types.data(transmute(i64)u, nil)))
			}
			return false
		}
	}

	fmt.eprintfln("Unknown ULong method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}
