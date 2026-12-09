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

STAR_MAGIC          :: "STAR"
STAR_META_MAGIC     :: "SMET"
STAR_VERSION        :: u32(1)
BUNDLE_FOOTER_MAGIC :: "STKBUNDL"
BUNDLE_FOOTER_SIZE  :: 16 // u64_le(star_payload_len) + 8-byte "STKBUNDL"

StarConstBinding :: struct {
	name:      string,
	const_idx: int,
}

StarPackageEntry :: struct {
	orig_pkg_id:         string,
	declared_pkg:        string,
	is_exported:         bool,
	stub_files:          []string,
	pure_objects:        []StarConstBinding,
	comptime_obj_fields: []StarConstBinding,
	comptime_vars:       []StarConstBinding,
}

StarArchiveMeta :: struct {
	version:    u32,
	has_meta:   bool,
	is_library: bool,
	main_func:  string,
	packages:   []StarPackageEntry,
}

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

default_bundle_output_path :: proc(input_path: string, host_exe_path: string, arena: mem.Allocator) -> string {
	trimmed := strings.trim_right(input_path, "/\\")
	stem := trimmed
	if stem == "" || stem == "." {
		if cwd, err := os.get_working_directory(arena); err == nil && len(cwd) > 0 {
			c := strings.trim_right(cwd, "/\\")
			if slash := strings.last_index_any(c, "/\\"); slash >= 0 && slash + 1 < len(c) {
				stem = c[slash + 1:]
			} else if len(c) > 0 {
				stem = c
			} else {
				stem = "app"
			}
		} else {
			stem = "app"
		}
	} else if strings.has_suffix(stem, ".st") {
		stem = stem[:len(stem) - 3]
	} else if strings.has_suffix(stem, ".star") {
		stem = stem[:len(stem) - 5]
	}
	want_exe := ODIN_OS == .Windows || strings.has_suffix(strings.to_lower(host_exe_path, arena), ".exe")
	if want_exe && !strings.has_suffix(strings.to_lower(stem, arena), ".exe") {
		return fmt.aprintf("%s.exe", stem, allocator = arena)
	}
	return strings.clone(stem, arena)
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
	data:    []u8,
	pos:     int,
	path:    string,
	err_msg: string,
	failed:  bool,
	arena:   mem.Allocator,
}

fail_star :: proc(r: ^StarReader, detail: string) {
	if !r.failed {
		r.failed = true
		r.err_msg = fmt.aprintf("Invalid or corrupted .star bytecode file '%s': %s", r.path, detail, allocator = r.arena)
	}
}

read_u8 :: proc(r: ^StarReader) -> u8 {
	if r.failed || r.pos + 1 > len(r.data) {
		fail_star(r, "unexpected end of file")
		return 0
	}
	v := r.data[r.pos]
	r.pos += 1
	return v
}

read_u32 :: proc(r: ^StarReader) -> u32 {
	if r.failed || r.pos + 4 > len(r.data) {
		fail_star(r, "unexpected end of file reading u32")
		return 0
	}
	b0 := u32(r.data[r.pos])
	b1 := u32(r.data[r.pos + 1]) << 8
	b2 := u32(r.data[r.pos + 2]) << 16
	b3 := u32(r.data[r.pos + 3]) << 24
	r.pos += 4
	return b0 | b1 | b2 | b3
}

read_u64 :: proc(r: ^StarReader) -> u64 {
	if r.failed || r.pos + 8 > len(r.data) {
		fail_star(r, "unexpected end of file reading u64")
		return 0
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
	if r.failed {
		return 0
	}
	if u64(raw) > u64(max(int)) {
		fail_star(r, "section count exceeds host addressable range")
		return 0
	}
	return int(raw)
}

read_index :: proc(r: ^StarReader) -> int {
	raw := read_i64(r)
	if r.failed {
		return 0
	}
	if raw < i64(min(int)) || raw > i64(max(int)) {
		fail_star(r, "index exceeds host addressable range")
		return 0
	}
	return int(raw)
}

read_str :: proc(r: ^StarReader, arena: mem.Allocator) -> string {
	slen := read_count(r)
	if r.failed {
		return ""
	}
	if slen < 0 || r.pos + slen > len(r.data) {
		fail_star(r, "string length out of bounds")
		return ""
	}
	raw := string(r.data[r.pos : r.pos + slen])
	r.pos += slen
	return strings.clone(raw, arena)
}

read_data :: proc(r: ^StarReader, arena: mem.Allocator) -> types.Data {
	raw_tag := read_u8(r)
	if r.failed {
		return types.data(nil, nil)
	}
	if raw_tag > u8(max(DataTag)) {
		fail_star(r, "unknown data tag")
		return types.data(nil, nil)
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
			fail_star(r, "invalid boolean byte")
			return types.data(false, nil)
		}
		return types.data(b != 0, nil)
	case .Rune:
		return types.data(rune(transmute(i32)read_u32(r)), nil)
	case .String:
		return types.Data{kind = string, value = read_str(r, arena)}
	case .Ref:
		return types.data(types.ref(read_i64(r)), nil)
	}
	fail_star(r, "unknown data tag")
	return types.data(nil, nil)
}

write_const_bindings :: proc(buf: ^[dynamic]u8, bindings: []StarConstBinding) {
	write_u32(buf, u32(len(bindings)))
	for b in bindings {
		write_str(buf, b.name)
		write_i64(buf, i64(b.const_idx))
	}
}

read_const_bindings :: proc(r: ^StarReader, arena: mem.Allocator) -> []StarConstBinding {
	cnt := read_count(r)
	if r.failed || cnt == 0 {
		return nil
	}
	out := make([]StarConstBinding, cnt, arena)
	for i in 0 ..< cnt {
		name := read_str(r, arena)
		cidx := read_index(r)
		if r.failed {
			return nil
		}
		out[i] = StarConstBinding{name = name, const_idx = cidx}
	}
	return out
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
	write_star_file_with_meta(out_path, bytecode, methods, consts, StarArchiveMeta{}, arena)
}

encode_star_bytes_with_meta :: proc(
	bytecode: []^Instruction,
	methods: map[string]int,
	consts: []heap.ConstEntry,
	meta: StarArchiveMeta,
	arena: mem.Allocator,
) -> []u8 {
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

	// 5. Optional Module Interface & Library Metadata Trailer ("SMET")
	if meta.has_meta {
		append(&buf, 'S', 'M', 'E', 'T')
		write_u8(&buf, 1 if meta.is_library else 0)
		write_str(&buf, meta.main_func)
		write_u32(&buf, u32(len(meta.packages)))
		for pkg in meta.packages {
			write_str(&buf, pkg.orig_pkg_id)
			write_str(&buf, pkg.declared_pkg)
			write_u8(&buf, 1 if pkg.is_exported else 0)
			write_u32(&buf, u32(len(pkg.stub_files)))
			for sf in pkg.stub_files {
				write_str(&buf, sf)
			}
			write_const_bindings(&buf, pkg.pure_objects)
			write_const_bindings(&buf, pkg.comptime_obj_fields)
			write_const_bindings(&buf, pkg.comptime_vars)
		}
	}

	return buf[:]
}

write_star_file_with_meta :: proc(
	out_path: string,
	bytecode: []^Instruction,
	methods: map[string]int,
	consts: []heap.ConstEntry,
	meta: StarArchiveMeta,
	arena: mem.Allocator,
) {
	encoded := encode_star_bytes_with_meta(bytecode, methods, consts, meta, arena)
	err := os.write_entire_file(out_path, encoded)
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
	bc, m, c, _ := read_star_file_with_meta(filepath, arena)
	return bc, m, c
}

read_star_file_with_meta :: proc(
	filepath: string,
	arena: mem.Allocator,
) -> (
	bytecode: ^[dynamic]^Instruction,
	methods: map[string]int,
	consts: []heap.ConstEntry,
	meta: StarArchiveMeta,
) {
	bc, m, c, mt, err_msg, ok := try_read_star_file_with_meta(filepath, arena)
	if !ok {
		fmt.eprintln(err_msg)
		os.exit(1)
	}
	return bc, m, c, mt
}

try_read_star_file_with_meta :: proc(
	filepath: string,
	arena: mem.Allocator,
) -> (
	bytecode: ^[dynamic]^Instruction,
	methods: map[string]int,
	consts: []heap.ConstEntry,
	meta: StarArchiveMeta,
	err_msg: string,
	ok: bool,
) {
	raw, err := os.read_entire_file(filepath, arena)
	if err != nil {
		return nil, nil, nil, StarArchiveMeta{}, fmt.aprintf("Failed to read bytecode archive '%s': %v", filepath, err, allocator = arena), false
	}
	return try_read_star_bytes_with_meta(raw, filepath, arena)
}

try_read_star_bytes_with_meta :: proc(
	raw: []u8,
	filepath: string,
	arena: mem.Allocator,
) -> (
	bytecode: ^[dynamic]^Instruction,
	methods: map[string]int,
	consts: []heap.ConstEntry,
	meta: StarArchiveMeta,
	err_msg: string,
	ok: bool,
) {
	r := StarReader{data = raw, pos = 0, path = filepath, arena = arena}
	if !has_star_magic(raw) {
		fail_star(&r, "missing 'STAR' magic header")
		return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
	}
	r.pos = 4

	ver := read_u32(&r)
	if r.failed {
		return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
	}
	if ver != STAR_VERSION {
		fail_star(&r, fmt.aprintf("unsupported .star version %d (expected %d)", ver, STAR_VERSION, allocator = arena))
		return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
	}
	meta.version = ver

	// 1. Constant Pool
	const_count := read_count(&r)
	if r.failed || const_count < 0 || const_count > len(raw) {
		fail_star(&r, "invalid constant pool count")
		return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
	}
	const_slice := make([]heap.ConstEntry, const_count, arena)
	for i in 0 ..< const_count {
		raw_kind := read_u8(&r)
		if r.failed {
			return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
		}
		if raw_kind > u8(max(heap.ConstEntryKind)) {
			fail_star(&r, "unknown constant entry kind")
			return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
		}
		kind := heap.ConstEntryKind(raw_kind)
		prim := read_data(&r, arena)
		str_name := read_str(&r, arena)
		func_pc := read_i64(&r)

		elem_count := read_count(&r)
		if r.failed || elem_count < 0 || elem_count > len(raw) {
			fail_star(&r, "invalid constant elem count")
			return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
		}
		elems := make([]int, elem_count, arena)
		for j in 0 ..< elem_count {
			elems[j] = read_index(&r)
		}

		field_count := read_count(&r)
		if r.failed || field_count < 0 || field_count > len(raw) {
			fail_star(&r, "invalid constant field count")
			return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
		}
		fields := make([]heap.ConstField, field_count, arena)
		for j in 0 ..< field_count {
			fname := read_str(&r, arena)
			fidx := read_index(&r)
			fields[j] = heap.ConstField{name = fname, const_idx = fidx}
		}
		if r.failed {
			return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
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
	if r.failed || method_count < 0 || method_count > len(raw) {
		fail_star(&r, "invalid method count")
		return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
	}
	methods = make(map[string]int)
	for _ in 0 ..< method_count {
		k := read_str(&r, arena)
		pc := read_index(&r)
		if r.failed {
			delete(methods)
			return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
		}
		methods[k] = pc
	}

	// 3. Resolved Instructions
	inst_count := read_count(&r)
	if r.failed || inst_count < 0 || inst_count > len(raw) {
		delete(methods)
		fail_star(&r, "invalid instruction count")
		return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
	}
	resolved := new([dynamic]^Instruction, arena)
	resolved^ = make([dynamic]^Instruction, 0, inst_count, arena)

	for _ in 0 ..< inst_count {
		raw_op := read_u8(&r)
		if r.failed || raw_op > u8(max(ops.OpCode)) {
			delete(methods)
			fail_star(&r, "unknown opcode")
			return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
		}
		op := ops.OpCode(raw_op)
		has_op_byte := read_u8(&r)
		if r.failed || has_op_byte > 1 {
			delete(methods)
			fail_star(&r, "invalid operand presence flag")
			return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
		}
		instr := new(Instruction, arena)
		instr.opcode = op
		if has_op_byte == 1 {
			instr.operand = read_data(&r, arena)
		} else {
			instr.operand = nil
		}
		if r.failed {
			delete(methods)
			return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
		}
		append(resolved, instr)
	}

	// 4. Optional Module Interface & Library Metadata Trailer ("SMET")
	if r.pos + 4 <= len(r.data) && string(r.data[r.pos : r.pos + 4]) == STAR_META_MAGIC {
		r.pos += 4
		meta.has_meta = true
		is_lib_byte := read_u8(&r)
		if r.failed || is_lib_byte > 1 {
			delete(methods)
			fail_star(&r, "invalid library flag")
			return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
		}
		meta.is_library = is_lib_byte == 1
		meta.main_func = read_str(&r, arena)
		pkg_count := read_count(&r)
		if r.failed || pkg_count < 0 || pkg_count > len(raw) {
			delete(methods)
			fail_star(&r, "invalid metadata package count")
			return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
		}
		pkgs := make([]StarPackageEntry, pkg_count, arena)
		for pi in 0 ..< pkg_count {
			orig_id := read_str(&r, arena)
			decl_pkg := read_str(&r, arena)
			exp_byte := read_u8(&r)
			if r.failed || exp_byte > 1 {
				delete(methods)
				fail_star(&r, "invalid package export flag")
				return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
			}
			stub_cnt := read_count(&r)
			if r.failed || stub_cnt < 0 || stub_cnt > len(raw) {
				delete(methods)
				fail_star(&r, "invalid stub file count")
				return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
			}
			stubs := make([]string, stub_cnt, arena)
			for si in 0 ..< stub_cnt {
				stubs[si] = read_str(&r, arena)
			}
			p_objs := read_const_bindings(&r, arena)
			c_fields := read_const_bindings(&r, arena)
			c_vars := read_const_bindings(&r, arena)
			if r.failed {
				delete(methods)
				return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
			}
			pkgs[pi] = StarPackageEntry {
				orig_pkg_id         = orig_id,
				declared_pkg        = decl_pkg,
				is_exported         = exp_byte == 1,
				stub_files          = stubs,
				pure_objects        = p_objs,
				comptime_obj_fields = c_fields,
				comptime_vars       = c_vars,
			}
		}
		meta.packages = pkgs
	}

	if r.pos != len(r.data) {
		delete(methods)
		fail_star(&r, "unexpected trailing bytes at end of archive")
		return nil, nil, nil, StarArchiveMeta{}, r.err_msg, false
	}

	return resolved, methods, const_slice, meta, "", true
}

// ============================================================================
// Single-File Native Executable Bundling (`stock bundle`)
//
// Wire layout:
//   [raw host `stock` binary] + [.star payload] + [u64_le(len(.star))] + ["STKBUNDL"]
// ============================================================================

decode_u64_le :: proc(b: []u8) -> u64 {
	v: u64 = 0
	for shift in 0 ..< 8 {
		v |= u64(b[shift]) << uint(shift * 8)
	}
	return v
}

strip_bundled_trailer_if_any :: proc(host_bytes: []u8) -> []u8 {
	if len(host_bytes) <= BUNDLE_FOOTER_SIZE + 8 {
		return host_bytes
	}
	footer := host_bytes[len(host_bytes) - BUNDLE_FOOTER_SIZE:]
	if string(footer[8:16]) != BUNDLE_FOOTER_MAGIC {
		return host_bytes
	}
	star_len := decode_u64_le(footer[0:8])
	if star_len >= 8 && star_len + u64(BUNDLE_FOOTER_SIZE) < u64(len(host_bytes)) {
		star_start := len(host_bytes) - BUNDLE_FOOTER_SIZE - int(star_len)
		if has_star_magic(host_bytes[star_start : star_start + 4]) {
			return host_bytes[:star_start]
		}
	}
	return host_bytes
}

write_bundled_executable :: proc(
	out_path: string,
	host_exe_override: string,
	star_bytes: []u8,
	arena: mem.Allocator,
) -> (err_msg: string, ok: bool) {
	host_path := host_exe_override
	if host_path == "" {
		ep, err := os.get_executable_path(arena)
		if err != nil || ep == "" {
			return fmt.aprintf("Failed to locate running stock executable: %v", err, allocator = arena), false
		}
		host_path = ep
	}
	raw_host, rerr := os.read_entire_file(host_path, arena)
	if rerr != nil {
		return fmt.aprintf("Failed to read host stock binary '%s': %v", host_path, rerr, allocator = arena), false
	}
	base_host := strip_bundled_trailer_if_any(raw_host)

	total := len(base_host) + len(star_bytes) + BUNDLE_FOOTER_SIZE
	out_buf := make([dynamic]u8, 0, total, arena)
	append(&out_buf, ..base_host)
	append(&out_buf, ..star_bytes)
	write_u64(&out_buf, u64(len(star_bytes)))
	append(&out_buf, 'S', 'T', 'K', 'B', 'U', 'N', 'D', 'L')

	// Unlink destination first so replacing an executable on disk sets fresh 0755 permissions
	// and avoids ETXTBSY if an older build is running.
	if os.exists(out_path) && !os.is_dir(out_path) {
		_ = os.remove(out_path)
	}
	exe_perms := os.Permissions_Default_File + {.Execute_User, .Execute_Group, .Execute_Other}
	f, oerr := os.open(out_path, {.Write, .Create, .Trunc}, exe_perms)
	if oerr != nil {
		return fmt.aprintf("Failed to create bundled executable '%s': %v", out_path, oerr, allocator = arena), false
	}
	defer os.close(f)

	written := 0
	data := out_buf[:]
	for written < len(data) {
		n, werr := os.write(f, data[written:])
		if werr != nil || n <= 0 {
			return fmt.aprintf("Failed while writing bundled executable '%s': %v", out_path, werr, allocator = arena), false
		}
		written += n
	}
	return "", true
}

read_exact_from_file :: proc(f: ^os.File, dst: []u8) -> bool {
	copied := 0
	for copied < len(dst) {
		n, rerr := os.read(f, dst[copied:])
		if n > 0 {
			copied += n
		}
		if rerr != nil || n <= 0 {
			break
		}
	}
	return copied == len(dst)
}

try_extract_bundled_star_from_file :: proc(exe_path: string, arena: mem.Allocator) -> (star_bytes: []u8, ok: bool) {
	if exe_path == "" {
		return nil, false
	}
	f, oerr := os.open(exe_path, {.Read})
	if oerr != nil {
		return nil, false
	}
	defer os.close(f)

	sz, serr := os.file_size(f)
	if serr != nil || sz <= i64(BUNDLE_FOOTER_SIZE + 8) {
		return nil, false
	}

	if _, seek_err := os.seek(f, sz - i64(BUNDLE_FOOTER_SIZE), .Start); seek_err != nil {
		return nil, false
	}
	var_footer: [BUNDLE_FOOTER_SIZE]u8
	if !read_exact_from_file(f, var_footer[:]) {
		return nil, false
	}
	if string(var_footer[8:16]) != BUNDLE_FOOTER_MAGIC {
		return nil, false
	}

	star_len := decode_u64_le(var_footer[0:8])
	if star_len < 8 || star_len > u64(max(i32)) || i64(star_len) + i64(BUNDLE_FOOTER_SIZE) >= sz {
		return nil, false
	}
	star_off := sz - i64(BUNDLE_FOOTER_SIZE) - i64(star_len)
	if _, seek_err2 := os.seek(f, star_off, .Start); seek_err2 != nil {
		return nil, false
	}
	payload := make([]u8, int(star_len), arena)
	if !read_exact_from_file(f, payload) {
		return nil, false
	}
	if !has_star_magic(payload) {
		return nil, false
	}
	return payload, true
}

try_extract_bundled_star_from_self :: proc(arena: mem.Allocator) -> (star_bytes: []u8, exe_path: string, ok: bool) {
	ep, err := os.get_executable_path(arena)
	if err != nil || ep == "" {
		return nil, "", false
	}
	payload, found := try_extract_bundled_star_from_file(ep, arena)
	return payload, ep, found
}
