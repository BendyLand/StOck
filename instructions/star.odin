package instructions

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"

import "../heap"
import "../ops"
import "../types"

// ============================================================================
// .star (StOck Archive) Portable Binary Bytecode Format
//
// Platform-independent wire specification:
// - All multi-byte integers (`u32`, `u64`, two's-complement `i64`) are encoded
//   explicitly in little-endian byte order via arithmetic bit shifts (never
//   host-endian struct memory dumps).
// - Floating-point numbers (`f64`) are IEEE-754 binary64 bit patterns in
//   little-endian byte order.
// - Characters (`rune`) are 32-bit Unicode scalar values (`u32` LE).
// - Strings are `u32` byte-length prefixed UTF-8 byte sequences (no NUL or
//   host pointer representation).
// - Jump targets, closure PCs, and constant-pool references are logical indices
//   (`i64`), never host virtual memory addresses.
// - Method dispatch keys are sorted lexicographically for deterministic output.
// ============================================================================

STAR_MAGIC   :: "STAR"
STAR_VERSION :: u32(1)

DataTag :: enum u8 {
	Nil    = 0,
	Int    = 1,
	Float  = 2,
	Bool   = 3,
	Rune   = 4,
	String = 5,
	Ref    = 6,
}

has_star_magic :: proc(data: []u8) -> bool {
	return len(data) >= 4 && string(data[:4]) == STAR_MAGIC
}

is_star_filepath :: proc(path: string) -> bool {
	return strings.has_suffix(path, ".star")
}

default_star_output_path :: proc(input_path: string, arena: mem.Allocator) -> string {
	trimmed := strings.trim_right(input_path, "/\\")
	if strings.has_suffix(trimmed, ".st") {
		return fmt.aprintf("%s.star", trimmed[:len(trimmed) - 3], allocator = arena)
	}
	if strings.has_suffix(trimmed, ".star") {
		return strings.clone(trimmed, arena)
	}
	return fmt.aprintf("%s.star", trimmed, allocator = arena)
}

// ============================================================================
// Binary Writer Helpers (Little-Endian, Arena-Allocated)
// ============================================================================

write_u8 :: proc(buf: ^[dynamic]u8, v: u8) {
	append(buf, v)
}

write_u32 :: proc(buf: ^[dynamic]u8, v: u32) {
	append(buf, u8(v & 0xFF), u8((v >> 8) & 0xFF), u8((v >> 16) & 0xFF), u8((v >> 24) & 0xFF))
}

write_u64 :: proc(buf: ^[dynamic]u8, v: u64) {
	for shift in 0 ..< 8 {
		append(buf, u8((v >> uint(shift * 8)) & 0xFF))
	}
}

write_i64 :: proc(buf: ^[dynamic]u8, v: i64) {
	write_u64(buf, transmute(u64)v)
}

write_f64 :: proc(buf: ^[dynamic]u8, v: f64) {
	write_u64(buf, transmute(u64)v)
}

write_str :: proc(buf: ^[dynamic]u8, s: string) {
	write_u32(buf, u32(len(s)))
	for i in 0 ..< len(s) {
		append(buf, s[i])
	}
}

write_data :: proc(buf: ^[dynamic]u8, d: types.Data) {
	switch v in d.value {
	case nil:
		write_u8(buf, u8(DataTag.Nil))
	case i64:
		write_u8(buf, u8(DataTag.Int))
		write_i64(buf, v)
	case f64:
		write_u8(buf, u8(DataTag.Float))
		write_f64(buf, v)
	case bool:
		write_u8(buf, u8(DataTag.Bool))
		write_u8(buf, 1 if v else 0)
	case rune:
		write_u8(buf, u8(DataTag.Rune))
		write_u32(buf, transmute(u32)i32(v))
	case string:
		write_u8(buf, u8(DataTag.String))
		write_str(buf, v)
	case types.ref:
		write_u8(buf, u8(DataTag.Ref))
		write_i64(buf, i64(v))
	}
}

// ============================================================================
// Binary Reader Helpers
// ============================================================================

StarReader :: struct {
	data: []u8,
	pos:  int,
	path: string,
}

corrupt_star :: proc(r: ^StarReader, detail: string) -> ! {
	fmt.eprintfln("Invalid or corrupted .star bytecode file '%s': %s", r.path, detail)
	os.exit(1)
}

read_u8 :: proc(r: ^StarReader) -> u8 {
	if r.pos + 1 > len(r.data) {
		corrupt_star(r, "unexpected end of file")
	}
	v := r.data[r.pos]
	r.pos += 1
	return v
}

read_u32 :: proc(r: ^StarReader) -> u32 {
	if r.pos + 4 > len(r.data) {
		corrupt_star(r, "unexpected end of file reading u32")
	}
	b0 := u32(r.data[r.pos])
	b1 := u32(r.data[r.pos + 1]) << 8
	b2 := u32(r.data[r.pos + 2]) << 16
	b3 := u32(r.data[r.pos + 3]) << 24
	r.pos += 4
	return b0 | b1 | b2 | b3
}

read_u64 :: proc(r: ^StarReader) -> u64 {
	if r.pos + 8 > len(r.data) {
		corrupt_star(r, "unexpected end of file reading u64")
	}
	res: u64 = 0
	for shift in 0 ..< 8 {
		res |= u64(r.data[r.pos + shift]) << uint(shift * 8)
	}
	r.pos += 8
	return res
}

read_i64 :: proc(r: ^StarReader) -> i64 {
	return transmute(i64)read_u64(r)
}

read_f64 :: proc(r: ^StarReader) -> f64 {
	return transmute(f64)read_u64(r)
}

read_count :: proc(r: ^StarReader) -> int {
	raw := read_u32(r)
	if u64(raw) > u64(max(int)) {
		corrupt_star(r, "section count exceeds host addressable range")
	}
	return int(raw)
}

read_index :: proc(r: ^StarReader) -> int {
	raw := read_i64(r)
	if raw < i64(min(int)) || raw > i64(max(int)) {
		corrupt_star(r, "index exceeds host addressable range")
	}
	return int(raw)
}

read_str :: proc(r: ^StarReader, arena: mem.Allocator) -> string {
	slen := read_count(r)
	if slen < 0 || r.pos + slen > len(r.data) {
		corrupt_star(r, "string length out of bounds")
	}
	raw := string(r.data[r.pos : r.pos + slen])
	r.pos += slen
	return strings.clone(raw, arena)
}

read_data :: proc(r: ^StarReader, arena: mem.Allocator) -> types.Data {
	raw_tag := read_u8(r)
	if raw_tag > u8(max(DataTag)) {
		corrupt_star(r, "unknown data tag")
	}
	switch DataTag(raw_tag) {
	case .Nil:
		return types.data(nil, nil)
	case .Int:
		return types.data(read_i64(r), nil)
	case .Float:
		return types.data(read_f64(r), nil)
	case .Bool:
		b := read_u8(r)
		if b > 1 {
			corrupt_star(r, "invalid boolean byte")
		}
		return types.data(b != 0, nil)
	case .Rune:
		return types.data(rune(transmute(i32)read_u32(r)), nil)
	case .String:
		return types.Data{kind = string, value = read_str(r, arena)}
	case .Ref:
		return types.data(types.ref(read_i64(r)), nil)
	}
	corrupt_star(r, "unknown data tag")
}

// ============================================================================
// Public .star Read / Write API
// ============================================================================

write_star_file :: proc(
	out_path: string,
	bytecode: []^Instruction,
	methods: map[string]int,
	consts: []heap.ConstEntry,
	arena: mem.Allocator,
) {
	buf := make([dynamic]u8, 0, 4096, arena)

	// 1. Magic + Version
	append(&buf, 'S', 'T', 'A', 'R')
	write_u32(&buf, STAR_VERSION)

	// 2. Constant Pool
	write_u32(&buf, u32(len(consts)))
	for ce in consts {
		write_u8(&buf, u8(ce.kind))
		write_data(&buf, ce.prim)
		write_str(&buf, ce.str_name)
		write_i64(&buf, ce.func_pc)

		write_u32(&buf, u32(len(ce.elems)))
		for el in ce.elems {
			write_i64(&buf, i64(el))
		}

		write_u32(&buf, u32(len(ce.fields)))
		for cf in ce.fields {
			write_str(&buf, cf.name)
			write_i64(&buf, i64(cf.const_idx))
		}
	}

	// 3. Method Dispatch Table (sorted for deterministic archives)
	mkeys := make([dynamic]string, 0, len(methods), arena)
	for k in methods {
		append(&mkeys, k)
	}
	slice.sort(mkeys[:])

	write_u32(&buf, u32(len(mkeys)))
	for k in mkeys {
		write_str(&buf, k)
		write_i64(&buf, i64(methods[k]))
	}

	// 4. Resolved Instructions
	write_u32(&buf, u32(len(bytecode)))
	for instr in bytecode {
		write_u8(&buf, u8(instr.opcode))
		if op_val, has_op := instr.operand.?; has_op {
			write_u8(&buf, 1)
			write_data(&buf, op_val)
		} else {
			write_u8(&buf, 0)
		}
	}

	err := os.write_entire_file(out_path, buf[:])
	if err != nil {
		fmt.eprintfln("Failed to write bytecode archive '%s': %v", out_path, err)
		os.exit(1)
	}
}

// Caller must `delete(methods)` when finished, matching `resolve_labels_with_map`.
read_star_file :: proc(
	filepath: string,
	arena: mem.Allocator,
) -> (
	bytecode: ^[dynamic]^Instruction,
	methods: map[string]int,
	consts: []heap.ConstEntry,
) {
	raw, err := os.read_entire_file(filepath, arena)
	if err != nil {
		fmt.eprintfln("Failed to read bytecode archive '%s': %v", filepath, err)
		os.exit(1)
	}

	r := StarReader{data = raw, pos = 0, path = filepath}
	if !has_star_magic(raw) {
		corrupt_star(&r, "missing 'STAR' magic header")
	}
	r.pos = 4

	ver := read_u32(&r)
	if ver != STAR_VERSION {
		corrupt_star(&r, fmt.aprintf("unsupported .star version %d (expected %d)", ver, STAR_VERSION, allocator = arena))
	}

	// 1. Constant Pool
	const_count := read_count(&r)
	const_slice := make([]heap.ConstEntry, const_count, arena)
	for i in 0 ..< const_count {
		raw_kind := read_u8(&r)
		if raw_kind > u8(max(heap.ConstEntryKind)) {
			corrupt_star(&r, "unknown constant entry kind")
		}
		kind := heap.ConstEntryKind(raw_kind)
		prim := read_data(&r, arena)
		str_name := read_str(&r, arena)
		func_pc := read_i64(&r)

		elem_count := read_count(&r)
		elems := make([]int, elem_count, arena)
		for j in 0 ..< elem_count {
			elems[j] = read_index(&r)
		}

		field_count := read_count(&r)
		fields := make([]heap.ConstField, field_count, arena)
		for j in 0 ..< field_count {
			fname := read_str(&r, arena)
			fidx := read_index(&r)
			fields[j] = heap.ConstField{name = fname, const_idx = fidx}
		}

		const_slice[i] = heap.ConstEntry {
			kind     = kind,
			prim     = prim,
			str_name = str_name,
			func_pc  = func_pc,
			elems    = elems,
			fields   = fields,
		}
	}

	// 2. Method Dispatch Table
	method_count := read_count(&r)
	methods = make(map[string]int)
	for _ in 0 ..< method_count {
		k := read_str(&r, arena)
		pc := read_index(&r)
		methods[k] = pc
	}

	// 3. Resolved Instructions
	inst_count := read_count(&r)
	resolved := new([dynamic]^Instruction)
	resolved^ = make([dynamic]^Instruction, 0, inst_count)
	append(&allocated_instr_arrs, resolved)

	for _ in 0 ..< inst_count {
		raw_op := read_u8(&r)
		if raw_op > u8(max(ops.OpCode)) {
			corrupt_star(&r, "unknown opcode")
		}
		op := ops.OpCode(raw_op)
		has_op_byte := read_u8(&r)
		if has_op_byte > 1 {
			corrupt_star(&r, "invalid operand presence flag")
		}
		instr := new(Instruction, arena)
		instr.opcode = op
		if has_op_byte == 1 {
			instr.operand = read_data(&r, arena)
		} else {
			instr.operand = nil
		}
		append(resolved, instr)
	}

	if r.pos != len(r.data) {
		corrupt_star(&r, "unexpected trailing bytes at end of archive")
	}

	return resolved, methods, const_slice
}
