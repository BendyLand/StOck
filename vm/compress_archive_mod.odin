package vm

import "core:compress"
import "core:compress/deflate"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Built-in Compression & Archive Modules (`std.compress` & `std.archive`)
//   • `Gzip`    — RFC 1952 GZIP compressor, decompressor & `.gz` file helpers
//   • `Zlib`    — RFC 1950 ZLIB compressor & decompressor
//   • `Deflate` — RFC 1951 raw DEFLATE compressor & decompressor
//   • `Tar`     — USTAR / PAX / GNU-LongLink `.tar` & `.tar.gz` reader/writer
//   • `Zip`     — PKZIP (`STORE` & `DEFLATE`) `.zip` reader/writer
// ============================================================================

is_compress_or_archive_module_tag :: proc(tag: string) -> bool {
	switch tag {
	case "Gzip#Module", "Zlib#Module", "Deflate#Module",
	     "Tar#Module", "TarEntry#Module",
	     "Zip#Module", "ZipEntry#Module":
		return true
	}
	return false
}

@(private = "file")
extract_compress_input_bytes :: proc(vm: ^VM, d: types.Data, label: string, allocator: mem.Allocator) -> ([]u8, bool) {
	if d.kind == string {
		s := d.value.(string)
		return transmute([]u8)s, true
	}
	if d.kind == types.ref {
		if obj, exists := heap_lookup(vm, i64(d.value.(types.ref))); exists {
			if b, is_b := obj.(^heap.Bytes); is_b {
				return b[:], true
			}
		}
	}
	emsg := fmt.aprintf("%s expects Bytes or String", label, allocator = allocator)
	if comptime_abort(vm, emsg) {
		return nil, false
	}
	assert_msg(false, emsg, vm, allocator)
	return nil, false
}

@(private = "file")
extract_strict_bytes_arg :: proc(vm: ^VM, d: types.Data, label: string, allocator: mem.Allocator) -> ([]u8, bool) {
	if d.kind == types.ref {
		if obj, exists := heap_lookup(vm, i64(d.value.(types.ref))); exists {
			if b, is_b := obj.(^heap.Bytes); is_b {
				return b[:], true
			}
		}
	}
	if d.kind == string {
		s := d.value.(string)
		return transmute([]u8)s, true
	}
	emsg := fmt.aprintf("%s expects Bytes", label, allocator = allocator)
	if comptime_abort(vm, emsg) {
		return nil, false
	}
	assert_msg(false, emsg, vm, allocator)
	return nil, false
}

@(private = "file")
resolve_deflate_level :: proc(level_in: i64) -> deflate.Deflate_Level {
	clamped := clamp(int(level_in), 0, 10)
	return deflate.Deflate_Level(clamped)
}

@(private = "file")
format_compress_err :: proc(prefix: string, err: compress.Error, allocator: mem.Allocator) -> string {
	return fmt.aprintf("%s: %v", prefix, err, allocator = allocator)
}

// ============================================================================
// 1. Raw GZIP / ZLIB / DEFLATE Primitives (Shared with `std.http` Client/Server)
// ============================================================================

compress_gzip_raw :: proc(input: []u8, level: int, allocator: mem.Allocator) -> ([]u8, string, bool) {
	out := make([dynamic]u8, 0, max(64, len(input) / 2 + 32), allocator)
	err := deflate.compress_gzip_to_dynamic(&out, input, resolve_deflate_level(i64(level)), {}, allocator)
	if err != nil {
		return nil, format_compress_err("Gzip.compress failed", err, allocator), false
	}
	return out[:], "", true
}

decompress_gzip_raw :: proc(input: []u8, allocator: mem.Allocator) -> ([]u8, string, bool) {
	if len(input) < 10 {
		return nil, "Gzip.decompress failed: truncated gzip header", false
	}
	out := make([dynamic]u8, 0, max(64, len(input) * 2), allocator)
	err := deflate.decompress_gzip_from_bytes(&out, input, -1, {}, allocator)
	if err != nil {
		return nil, format_compress_err("Gzip.decompress failed", err, allocator), false
	}
	return out[:], "", true
}

compress_zlib_raw :: proc(input: []u8, level: int, allocator: mem.Allocator) -> ([]u8, string, bool) {
	out := make([dynamic]u8, 0, max(64, len(input) / 2 + 16), allocator)
	err := deflate.compress_zlib_to_dynamic(&out, input, resolve_deflate_level(i64(level)), {}, allocator)
	if err != nil {
		return nil, format_compress_err("Zlib.compress failed", err, allocator), false
	}
	return out[:], "", true
}

decompress_zlib_raw :: proc(input: []u8, allocator: mem.Allocator) -> ([]u8, string, bool) {
	if len(input) < 6 {
		return nil, "Zlib.decompress failed: truncated zlib stream", false
	}
	out := make([dynamic]u8, 0, max(64, len(input) * 2), allocator)
	err := deflate.decompress_zlib_from_bytes(&out, input, -1, {}, allocator)
	if err != nil {
		return nil, format_compress_err("Zlib.decompress failed", err, allocator), false
	}
	return out[:], "", true
}

compress_deflate_raw :: proc(input: []u8, level: int, allocator: mem.Allocator) -> ([]u8, string, bool) {
	out := make([dynamic]u8, 0, max(64, len(input) / 2 + 16), allocator)
	err := deflate.compress_raw_to_dynamic(&out, input, resolve_deflate_level(i64(level)), {}, allocator)
	if err != nil {
		return nil, format_compress_err("Deflate.compress failed", err, allocator), false
	}
	return out[:], "", true
}

decompress_deflate_raw :: proc(input: []u8, allocator: mem.Allocator) -> ([]u8, string, bool) {
	out := make([dynamic]u8, 0, max(64, len(input) * 2), allocator)
	err := deflate.decompress_raw_from_bytes(&out, input, -1, {}, allocator)
	if err != nil {
		return nil, format_compress_err("Deflate.decompress failed", err, allocator), false
	}
	return out[:], "", true
}

// Per RFC 9110 §8.4.1.2, HTTP `Content-Encoding: deflate` is formally a ZLIB (RFC 1950)
// stream, though non-conformant servers occasionally send raw RFC 1951 DEFLATE bytes.
decompress_zlib_or_deflate_raw :: proc(input: []u8, allocator: mem.Allocator) -> ([]u8, string, bool) {
	if len(input) >= 2 && (input[0] & 0x0F) == 8 && ((u16(input[0]) << 8 | u16(input[1])) % 31) == 0 {
		if out, _, ok := decompress_zlib_raw(input, allocator); ok {
			return out, "", true
		}
	}
	return decompress_deflate_raw(input, allocator)
}

@(private = "file")
has_gzip_magic :: #force_inline proc(raw: []u8) -> bool {
	return len(raw) >= 2 && raw[0] == 0x1F && raw[1] == 0x8B
}

// ============================================================================
// 2. Archive Path Safety (Zip-Slip / Tar-Slip Traversal Prevention)
// ============================================================================

@(private = "file")
sanitize_archive_rel_path :: proc(raw_name: string, allocator: mem.Allocator) -> (clean_rel: string, is_dir: bool, err_msg: string, ok: bool) {
	if strings.index_byte(raw_name, 0) >= 0 {
		return "", false, "Archive entry path contains NUL byte", false
	}
	norm_b := strings.builder_make(allocator)
	for i in 0 ..< len(raw_name) {
		ch := raw_name[i]
		strings.write_byte(&norm_b, '/' if ch == '\\' else ch)
	}
	norm := strings.to_string(norm_b)
	had_trailing_slash := strings.has_suffix(norm, "/")

	// Reject absolute POSIX paths or Windows drive-letter paths
	if strings.has_prefix(norm, "/") {
		return "", false, fmt.aprintf("Unsafe absolute archive path '%s'", raw_name, allocator = allocator), false
	}
	if len(norm) >= 2 && norm[1] == ':' && ((norm[0] >= 'a' && norm[0] <= 'z') || (norm[0] >= 'A' && norm[0] <= 'Z')) {
		return "", false, fmt.aprintf("Unsafe drive-prefixed archive path '%s'", raw_name, allocator = allocator), false
	}

	segs := make([dynamic]string, 0, 8, allocator)
	start := 0
	for i := 0; i <= len(norm); i += 1 {
		if i == len(norm) || norm[i] == '/' {
			seg := norm[start:i]
			start = i + 1
			if len(seg) == 0 || seg == "." {
				continue
			}
			if seg == ".." {
				return "", false, fmt.aprintf("Unsafe path traversal '..' in archive entry '%s'", raw_name, allocator = allocator), false
			}
			append(&segs, seg)
		}
	}
	if len(segs) == 0 {
		return "", had_trailing_slash, "", true // Root `.` or `./` directory marker (skip safely)
	}
	joined := strings.join(segs[:], "/", allocator)
	return joined, had_trailing_slash, "", true
}

// ============================================================================
// 3. Pure-Odin USTAR / PAX / GNU-LongLink TAR Reader & Writer
// ============================================================================

@(private = "file")
RawTarItem :: struct {
	name:   string,
	data:   []u8,
	mode:   i64,
	mtime:  i64,
	is_dir: bool,
}

alloc_tar_entry_struct :: proc(
	vm: ^VM,
	name: string,
	data_raw: []u8,
	mode: i64,
	mtime: i64,
	is_dir: bool,
	allocator: mem.Allocator,
) -> types.Data {
	st := alloc_struct_raw(vm, "TarEntry")
	st.has_refs = true
	st.inline[0] = {"$fields", types.Data{kind = string, value = "path,data,size,mode,mtime,isDir"}}
	st.inline[1] = {"path", types.Data{kind = string, value = strings.clone(name, allocator)}}
	st.inline[2] = {"data", make_bytes_from_slice(vm, data_raw)}
	st.inline[3] = {"size", types.data(i64(len(data_raw)), nil)}
	st.inline[4] = {"mode", types.data(mode, nil)}
	st.inline[5] = {"mtime", types.data(mtime, nil)}
	st.inline[6] = {"isDir", types.data(is_dir, nil)}
	st.count = 7
	id := alloc_heap_obj(vm, st)
	return types.data(types.ref(id), nil)
}

@(private = "file")
tar_trim_nul :: proc(field: []u8) -> string {
	end := len(field)
	for i in 0 ..< len(field) {
		if field[i] == 0 {
			end = i
			break
		}
	}
	return string(field[:end])
}

@(private = "file")
tar_parse_octal_or_binary :: proc(field: []u8) -> (i64, bool) {
	if len(field) == 0 {
		return 0, true
	}
	// GNU base-256 big-endian binary extension (leading bit set)
	if (field[0] & 0x80) != 0 {
		acc: u64 = u64(field[0] & 0x7F)
		for i in 1 ..< len(field) {
			acc = (acc << 8) | u64(field[i])
		}
		return i64(acc), true
	}
	s := strings.trim(tar_trim_nul(field), " \t\r\n")
	if len(s) == 0 {
		return 0, true
	}
	v, ok := strconv.parse_i64_of_base(s, 8)
	return v, ok
}

@(private = "file")
tar_block_is_zero :: proc(blk: []u8) -> bool {
	for b in blk {
		if b != 0 do return false
	}
	return true
}

@(private = "file")
tar_verify_checksum :: proc(hdr: []u8) -> bool {
	expected, ok := tar_parse_octal_or_binary(hdr[148:156])
	if !ok do return false
	unsigned_sum: i64 = 0
	signed_sum: i64 = 0
	for i in 0 ..< 512 {
		b: u8 = ' ' if (i >= 148 && i < 156) else hdr[i]
		unsigned_sum += i64(b)
		signed_sum += i64(i8(b))
	}
	return expected == unsigned_sum || expected == signed_sum
}

@(private = "file")
parse_pax_records :: proc(payload: []u8) -> (pax_path: string, has_path: bool, pax_size: i64, has_size: bool) {
	pos := 0
	for pos < len(payload) {
		sp := -1
		for i in pos ..< len(payload) {
			if payload[i] == ' ' {
				sp = i
				break
			}
		}
		if sp <= pos do break
		rec_len, ok_l := strconv.parse_int(string(payload[pos:sp]), 10)
		if !ok_l || rec_len <= (sp - pos + 1) || pos + rec_len > len(payload) {
			break
		}
		kv_end := pos + rec_len
		if kv_end > sp + 1 && payload[kv_end - 1] == '\n' {
			kv_end -= 1
		}
		kv := string(payload[sp + 1 : kv_end])
		if eq := strings.index_byte(kv, '='); eq > 0 {
			k := kv[:eq]
			v := kv[eq + 1:]
			if k == "path" {
				pax_path = v
				has_path = true
			} else if k == "size" {
				if sz, ok_s := strconv.parse_i64_of_base(v, 10); ok_s && sz >= 0 {
					pax_size = sz
					has_size = true
				}
			}
		}
		pos += rec_len
	}
	return
}

@(private = "file")
parse_tar_entries_raw :: proc(tar_bytes: []u8, allocator: mem.Allocator) -> ([]RawTarItem, string, bool) {
	items := make([dynamic]RawTarItem, 0, 16, allocator)
	pos := 0
	pending_long_name := ""
	has_long_name := false
	pending_pax_path := ""
	has_pax_path := false
	pending_pax_size: i64 = 0
	has_pax_size := false

	for pos + 512 <= len(tar_bytes) {
		hdr := tar_bytes[pos : pos + 512]
		pos += 512
		if tar_block_is_zero(hdr) {
			break
		}
		if !tar_verify_checksum(hdr) {
			return nil, fmt.aprintf("Invalid TAR header checksum at byte offset %d", pos - 512, allocator = allocator), false
		}

		size, ok_sz := tar_parse_octal_or_binary(hdr[124:136])
		if !ok_sz || size < 0 {
			return nil, "Invalid entry size in TAR header", false
		}
		if has_pax_size {
			size = pending_pax_size
			has_pax_size = false
		}
		if pos + int(size) > len(tar_bytes) {
			return nil, "Truncated TAR archive payload", false
		}
		payload := tar_bytes[pos : pos + int(size)]
		padded := int(((size + 511) / 512) * 512)
		if pos + padded > len(tar_bytes) {
			pos = len(tar_bytes)
		} else {
			pos += padded
		}

		typeflag := hdr[156]
		if typeflag == 'L' {
			pending_long_name = strings.clone(tar_trim_nul(payload), allocator)
			has_long_name = true
			continue
		}
		if typeflag == 'x' || typeflag == 'g' {
			pp, hp, ps, hs := parse_pax_records(payload)
			if typeflag == 'x' {
				if hp {
					pending_pax_path = strings.clone(pp, allocator)
					has_pax_path = true
				}
				if hs {
					pending_pax_size = ps
					has_pax_size = true
				}
			}
			continue
		}

		name := ""
		if has_pax_path {
			name = pending_pax_path
			has_pax_path = false
			has_long_name = false
		} else if has_long_name {
			name = pending_long_name
			has_long_name = false
		} else {
			base_name := tar_trim_nul(hdr[0:100])
			magic := string(hdr[257:262])
			prefix := tar_trim_nul(hdr[345:500]) if magic == "ustar" else ""
			if len(prefix) > 0 {
				name = fmt.aprintf("%s/%s", prefix, base_name, allocator = allocator)
			} else {
				name = strings.clone(base_name, allocator)
			}
		}

		mode_val, _ := tar_parse_octal_or_binary(hdr[100:108])
		mtime_val, _ := tar_parse_octal_or_binary(hdr[136:148])
		is_dir := typeflag == '5' || strings.has_suffix(name, "/")
		if mode_val == 0 {
			mode_val = 0o755 if is_dir else 0o644
		}

		// Keep regular files (`0`, `'0'`, `'7'`) and directories (`'5'`)
		if typeflag == 0 || typeflag == '0' || typeflag == '7' || typeflag == '5' {
			append(&items, RawTarItem{
				name   = name,
				data   = payload,
				mode   = mode_val & 0o7777,
				mtime  = mtime_val,
				is_dir = is_dir,
			})
		}
	}
	return items[:], "", true
}

@(private = "file")
tar_write_octal :: proc(dst: []u8, val: i64) {
	for i in 0 ..< len(dst) {
		dst[i] = 0
	}
	if len(dst) <= 1 do return
	digits := len(dst) - 1
	u := u64(max(i64(0), val))
	for idx := digits - 1; idx >= 0; idx -= 1 {
		dst[idx] = u8('0' + (u & 7))
		u >>= 3
	}
}

@(private = "file")
tar_finalize_header_checksum :: proc(hdr: ^[512]u8) {
	for i in 148 ..< 156 {
		hdr[i] = ' '
	}
	sum: i64 = 0
	for b in hdr^ {
		sum += i64(b)
	}
	// Standard 6-digit octal + NUL + space
	tar_write_octal(hdr[148:155], sum)
	hdr[155] = ' '
}

@(private = "file")
tar_append_raw_record :: proc(out: ^[dynamic]u8, name: string, prefix: string, mode: i64, mtime: i64, typeflag: u8, payload: []u8) {
	hdr: [512]u8
	copy(hdr[0:100], transmute([]u8)name[:min(len(name), 100)])
	tar_write_octal(hdr[100:108], mode & 0o7777)
	tar_write_octal(hdr[108:116], 0)
	tar_write_octal(hdr[116:124], 0)
	tar_write_octal(hdr[124:136], i64(len(payload)))
	tar_write_octal(hdr[136:148], mtime)
	hdr[156] = typeflag
	copy(hdr[257:263], "ustar\x00")
	copy(hdr[263:265], "00")
	if len(prefix) > 0 {
		copy(hdr[345:500], transmute([]u8)prefix[:min(len(prefix), 155)])
	}
	tar_finalize_header_checksum(&hdr)
	append(out, ..hdr[:])
	if len(payload) > 0 {
		append(out, ..payload)
		rem := len(payload) % 512
		if rem != 0 {
			zeros: [512]u8
			append(out, ..zeros[:512 - rem])
		}
	}
}

@(private = "file")
build_pax_path_record :: proc(path: string, allocator: mem.Allocator) -> []u8 {
	// Format: `<len> path=<path>\n` where `<len>` includes itself
	body_len := len(" path=") + len(path) + 1
	digits := 1
	total := digits + body_len
	for {
		d_str := fmt.aprintf("%d", total, allocator = allocator)
		if len(d_str) == digits {
			rec := fmt.aprintf("%d path=%s\n", total, path, allocator = allocator)
			return transmute([]u8)rec
		}
		digits = len(d_str)
		total = digits + body_len
	}
}

@(private = "file")
write_tar_entries_raw :: proc(items: []RawTarItem, allocator: mem.Allocator) -> ([]u8, string, bool) {
	out := make([dynamic]u8, 0, max(1024, len(items) * 1024), allocator)
	for item in items {
		clean_name := strings.trim_left(item.name, "/")
		if len(clean_name) == 0 {
			continue
		}
		if item.is_dir && !strings.has_suffix(clean_name, "/") {
			clean_name = fmt.aprintf("%s/", clean_name, allocator = allocator)
		}
		eff_mode := item.mode if item.mode > 0 else (0o755 if item.is_dir else 0o644)
		eff_data: []u8 = nil if item.is_dir else item.data
		tf: u8 = '5' if item.is_dir else '0'

		short_name := clean_name
		prefix := ""
		need_pax := false
		if len(clean_name) > 100 {
			// Try USTAR 155-byte prefix + 100-byte name split on `/`
			split_ok := false
			for i := len(clean_name) - 1; i > 0; i -= 1 {
				if clean_name[i] == '/' && i <= 155 && (len(clean_name) - i - 1) <= 100 && (len(clean_name) - i - 1) > 0 {
					prefix = clean_name[:i]
					short_name = clean_name[i + 1:]
					split_ok = true
					break
				}
			}
			if !split_ok {
				need_pax = true
				short_name = clean_name[:100]
			}
		}

		if need_pax {
			pax_payload := build_pax_path_record(clean_name, allocator)
			tar_append_raw_record(&out, "PaxHeader/entry", "", 0o644, item.mtime, 'x', pax_payload)
		}
		tar_append_raw_record(&out, short_name, prefix, eff_mode, item.mtime, tf, eff_data)
	}
	// Two 512-byte zero trailer blocks per USTAR specification
	trailer: [1024]u8
	append(&out, ..trailer[:])
	return out[:], "", true
}

@(private = "file")
collect_archive_input_items :: proc(
	vm: ^VM,
	entries_arg: types.Data,
	label: string,
	allocator: mem.Allocator,
) -> ([]RawTarItem, string, bool) {
	items := make([dynamic]RawTarItem, 0, 8, allocator)
	if entries_arg.kind == types.ref {
		if m, is_m := heap_at(vm, i64(entries_arg.value.(types.ref))).(^heap.Map); is_m {
			for e in m.entries {
				if !e.active do continue
				k_str := e.key.value.(string) if e.key.kind == string else format_data(vm, e.key, allocator)
				raw_b, ok_b := extract_compress_input_bytes(vm, e.value, label, allocator)
				if !ok_b do return nil, "Archive map values must be Bytes or String", false
				append(&items, RawTarItem{
					name   = k_str,
					data   = raw_b,
					mode   = 0o644,
					mtime  = 0,
					is_dir = strings.has_suffix(k_str, "/"),
				})
			}
			return items[:], "", true
		}
	}

	seq := extract_seq_slice(vm, entries_arg, allocator)
	for el in seq {
		if el.kind == types.ref {
			obj := heap_at(vm, i64(el.value.(types.ref)))
			if st, is_st := obj.(^heap.Struct); is_st && (st.type_name == "TarEntry" || st.type_name == "ZipEntry") {
				nd, has_nd := heap.struct_get(st, "path")
				if !has_nd {
					nd, _ = heap.struct_get(st, "name")
				}
				dd, _ := heap.struct_get(st, "data")
				is_d_val, has_id := heap.struct_get(st, "isDir")
				md, has_m := heap.struct_get(st, "mode")
				mtd, has_mt := heap.struct_get(st, "mtime")
				raw_b, ok_b := extract_compress_input_bytes(vm, dd, label, allocator)
				if !ok_b do return nil, "Invalid entry data", false
				is_d := utils.to_bool(is_d_val.value) if has_id else false
				append(&items, RawTarItem{
					name   = utils.to_string(nd.value),
					data   = raw_b,
					mode   = utils.to_int(md.value) if has_m else (0o755 if is_d else 0o644),
					mtime  = utils.to_int(mtd.value) if has_mt else 0,
					is_dir = is_d,
				})
				continue
			}
			if tv, is_tv := obj.(^heap.Variant); is_tv && tv.tag == "$Tuple" && len(tv.fields) >= 2 {
				entry_name := utils.to_string(tv.fields[0].value)
				raw_b, ok_b := extract_compress_input_bytes(vm, tv.fields[1], label, allocator)
				if !ok_b do return nil, "Tuple entry payload must be Bytes or String", false
				mode_v: i64 = utils.to_int(tv.fields[2].value) if len(tv.fields) >= 3 else 0o644
				append(&items, RawTarItem{
					name   = entry_name,
					data   = raw_b,
					mode   = mode_v,
					mtime  = 0,
					is_dir = strings.has_suffix(entry_name, "/"),
				})
				continue
			}
		}
		return nil, fmt.aprintf("%s expects Map[String, Bytes|String], Seq[(String, Bytes|String)], or Seq[TarEntry|ZipEntry]", label, allocator = allocator), false
	}
	return items[:], "", true
}

@(private = "file")
collect_dir_items_recursive :: proc(root_dir: string, cur_dir: string, rel_prefix: string, out: ^[dynamic]RawTarItem, allocator: mem.Allocator) -> os.Error {
	entries, rerr := os.read_all_directory_by_path(cur_dir, allocator)
	if rerr != nil {
		return rerr
	}
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})
	for fi in entries {
		child_disk, _ := filepath.join({cur_dir, fi.name}, allocator)
		child_rel := fmt.aprintf("%s/%s", rel_prefix, fi.name, allocator = allocator) if len(rel_prefix) > 0 else strings.clone(fi.name, allocator)
		mtime_sec := time.to_unix_seconds(fi.modification_time)
		mode_bits := i64(transmute(u32)fi.mode) & 0o7777
		if fi.type == .Directory {
			append(out, RawTarItem{
				name   = fmt.aprintf("%s/", child_rel, allocator = allocator),
				data   = nil,
				mode   = mode_bits if mode_bits > 0 else 0o755,
				mtime  = mtime_sec,
				is_dir = true,
			})
			if werr := collect_dir_items_recursive(root_dir, child_disk, child_rel, out, allocator); werr != nil {
				return werr
			}
		} else if fi.type == .Regular {
			raw, ferr := os.read_entire_file_from_path(child_disk, allocator)
			if ferr != nil {
				return ferr
			}
			append(out, RawTarItem{
				name   = child_rel,
				data   = raw,
				mode   = mode_bits if mode_bits > 0 else 0o644,
				mtime  = mtime_sec,
				is_dir = false,
			})
		}
	}
	return nil
}

@(private = "file")
ensure_dir_exists :: proc(dir_path: string) -> os.Error {
	if len(dir_path) == 0 || dir_path == "." || os.is_dir(dir_path) {
		return nil
	}
	if err := os.make_directory_all(dir_path); err != nil && !os.is_dir(dir_path) {
		return err
	}
	return nil
}

@(private = "file")
extract_items_to_disk :: proc(vm: ^VM, items: []RawTarItem, dest_dir: string, apply_modes: bool, allocator: mem.Allocator) -> (types.Data, types.Data, bool) {
	if merr := ensure_dir_exists(dest_dir); merr != nil {
		return types.Data{}, os_err_to_io_error(vm, merr, dest_dir, allocator), false
	}
	written_paths := make([dynamic]types.Data, 0, len(items), allocator)
	for item in items {
		clean_rel, is_dir_name, serr, ok_s := sanitize_archive_rel_path(item.name, allocator)
		if !ok_s {
			return types.Data{}, io_custom_error(vm, "InvalidInput", serr, allocator), false
		}
		if len(clean_rel) == 0 {
			continue
		}
		out_path, _ := filepath.join({dest_dir, clean_rel}, allocator)
		if item.is_dir || is_dir_name {
			if derr := ensure_dir_exists(out_path); derr != nil {
				return types.Data{}, os_err_to_io_error(vm, derr, out_path, allocator), false
			}
			if apply_modes && item.mode > 0 {
				_ = os.chmod(out_path, transmute(os.Permissions)u32(item.mode & 0o7777))
			}
			append(&written_paths, types.Data{kind = string, value = out_path})
			continue
		}
		parent_dir := os.dir(out_path)
		if perr := ensure_dir_exists(parent_dir); perr != nil {
			return types.Data{}, os_err_to_io_error(vm, perr, parent_dir, allocator), false
		}
		perm := transmute(os.Permissions)u32((item.mode & 0o7777) if (apply_modes && item.mode > 0) else 0o644)
		if werr := os.write_entire_file_from_bytes(out_path, item.data, perm); werr != nil {
			return types.Data{}, os_err_to_io_error(vm, werr, out_path, allocator), false
		}
		if apply_modes && item.mode > 0 {
			_ = os.chmod(out_path, perm)
		}
		append(&written_paths, types.Data{kind = string, value = out_path})
	}
	return make_list_from_slice(vm, written_paths[:]), types.Data{}, true
}

// ============================================================================
// 4. Pure-Odin PKZIP (`STORE` & `DEFLATE`) Reader & Writer
// ============================================================================

@(private = "file")
RawZipItem :: struct {
	name:      string,
	data:      []u8,
	comp_size: i64,
	crc32_val: u32,
	mode:      i64,
	is_dir:    bool,
}

alloc_zip_entry_struct :: proc(
	vm: ^VM,
	name: string,
	data_raw: []u8,
	comp_size: i64,
	crc32_val: u32,
	mode: i64,
	is_dir: bool,
	allocator: mem.Allocator,
) -> types.Data {
	st := alloc_struct_raw(vm, "ZipEntry")
	st.has_refs = true
	st.inline[0] = {"$fields", types.Data{kind = string, value = "path,data,size,compressedSize,crc32,mode,isDir"}}
	st.inline[1] = {"path", types.Data{kind = string, value = strings.clone(name, allocator)}}
	st.inline[2] = {"data", make_bytes_from_slice(vm, data_raw)}
	st.inline[3] = {"size", types.data(i64(len(data_raw)), nil)}
	st.inline[4] = {"compressedSize", types.data(comp_size, nil)}
	st.inline[5] = {"crc32", types.data(i64(u64(crc32_val)), nil)}
	st.inline[6] = {"mode", types.data(mode, nil)}
	st.inline[7] = {"isDir", types.data(is_dir, nil)}
	st.count = 8
	id := alloc_heap_obj(vm, st)
	return types.data(types.ref(id), nil)
}

@(private = "file")
zip_read_u16_le :: #force_inline proc(b: []u8, off: int) -> u16 {
	return u16(b[off]) | (u16(b[off + 1]) << 8)
}

@(private = "file")
zip_read_u32_le :: #force_inline proc(b: []u8, off: int) -> u32 {
	return u32(b[off]) | (u32(b[off + 1]) << 8) | (u32(b[off + 2]) << 16) | (u32(b[off + 3]) << 24)
}

@(private = "file")
zip_append_u16_le :: #force_inline proc(out: ^[dynamic]u8, v: u16) {
	append(out, u8(v), u8(v >> 8))
}

@(private = "file")
zip_append_u32_le :: #force_inline proc(out: ^[dynamic]u8, v: u32) {
	append(out, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
}

@(private = "file")
find_zip_eocd_offset :: proc(zip_bytes: []u8) -> (int, bool) {
	if len(zip_bytes) < 22 {
		return -1, false
	}
	min_off := max(0, len(zip_bytes) - (22 + 65535))
	for off := len(zip_bytes) - 22; off >= min_off; off -= 1 {
		if zip_read_u32_le(zip_bytes, off) == 0x06054B50 {
			comment_len := int(zip_read_u16_le(zip_bytes, off + 20))
			if off + 22 + comment_len <= len(zip_bytes) {
				return off, true
			}
		}
	}
	return -1, false
}

@(private = "file")
parse_zip_entries_raw :: proc(zip_bytes: []u8, inflate_data: bool, only_name: string, allocator: mem.Allocator) -> ([]RawZipItem, string, bool) {
	eocd_off, ok_e := find_zip_eocd_offset(zip_bytes)
	if !ok_e {
		return nil, "Invalid ZIP archive: End of Central Directory signature not found", false
	}
	total_entries := int(zip_read_u16_le(zip_bytes, eocd_off + 10))
	cd_size := int(zip_read_u32_le(zip_bytes, eocd_off + 12))
	cd_off := int(zip_read_u32_le(zip_bytes, eocd_off + 16))
	if cd_off < 0 || cd_size < 0 || cd_off + cd_size > len(zip_bytes) {
		return nil, "Invalid ZIP archive: Central Directory offset out of bounds", false
	}

	items := make([dynamic]RawZipItem, 0, total_entries, allocator)
	pos := cd_off
	for _ in 0 ..< total_entries {
		if pos + 46 > len(zip_bytes) || zip_read_u32_le(zip_bytes, pos) != 0x02014B50 {
			return nil, "Invalid ZIP archive: malformed Central Directory file header", false
		}
		version_made_by := zip_read_u16_le(zip_bytes, pos + 4)
		method := zip_read_u16_le(zip_bytes, pos + 10)
		crc_expected := zip_read_u32_le(zip_bytes, pos + 16)
		comp_size := int(zip_read_u32_le(zip_bytes, pos + 20))
		uncomp_size := int(zip_read_u32_le(zip_bytes, pos + 24))
		fname_len := int(zip_read_u16_le(zip_bytes, pos + 28))
		extra_len := int(zip_read_u16_le(zip_bytes, pos + 30))
		comment_len := int(zip_read_u16_le(zip_bytes, pos + 32))
		ext_attr := zip_read_u32_le(zip_bytes, pos + 38)
		local_off := int(zip_read_u32_le(zip_bytes, pos + 42))

		hdr_end := pos + 46 + fname_len + extra_len + comment_len
		if hdr_end > len(zip_bytes) {
			return nil, "Invalid ZIP archive: truncated Central Directory entry", false
		}
		name := strings.clone(string(zip_bytes[pos + 46 : pos + 46 + fname_len]), allocator)
		pos = hdr_end

		if len(only_name) > 0 && name != only_name {
			continue
		}

		is_dir := strings.has_suffix(name, "/")
		unix_mode: i64 = 0
		// Host OS 3 = UNIX in upper byte of `version_made_by`
		if (version_made_by >> 8) == 3 {
			unix_mode = i64((ext_attr >> 16) & 0o7777)
			if ((ext_attr >> 16) & 0o170000) == 0o040000 {
				is_dir = true
			}
		}

		uncomp_data: []u8 = nil
		if inflate_data && !is_dir {
			if local_off < 0 || local_off + 30 > len(zip_bytes) || zip_read_u32_le(zip_bytes, local_off) != 0x04034B50 {
				return nil, fmt.aprintf("Invalid ZIP local file header for '%s'", name, allocator = allocator), false
			}
			l_fname_len := int(zip_read_u16_le(zip_bytes, local_off + 26))
			l_extra_len := int(zip_read_u16_le(zip_bytes, local_off + 28))
			data_off := local_off + 30 + l_fname_len + l_extra_len
			if data_off < 0 || comp_size < 0 || data_off + comp_size > len(zip_bytes) {
				return nil, fmt.aprintf("Truncated ZIP entry payload for '%s'", name, allocator = allocator), false
			}
			comp_slice := zip_bytes[data_off : data_off + comp_size]
			switch method {
			case 0: // STORE
				uncomp_data = comp_slice
			case 8: // DEFLATE
				out := make([dynamic]u8, 0, max(16, uncomp_size), allocator)
				derr := deflate.decompress_raw_from_bytes(&out, comp_slice, uncomp_size if uncomp_size >= 0 else -1, {}, allocator)
				if derr != nil {
					return nil, fmt.aprintf("Failed inflating ZIP entry '%s': %v", name, derr, allocator = allocator), false
				}
				uncomp_data = out[:]
			case:
				return nil, fmt.aprintf("Unsupported ZIP compression method %d for '%s' (supported: 0=STORE, 8=DEFLATE)", method, name, allocator = allocator), false
			}

			if len(uncomp_data) != uncomp_size {
				return nil, fmt.aprintf("ZIP entry '%s' size mismatch (expected %d, got %d)", name, uncomp_size, len(uncomp_data), allocator = allocator), false
			}
			actual_crc := hash.crc32(uncomp_data)
			if actual_crc != crc_expected {
				return nil, fmt.aprintf("ZIP entry '%s' CRC-32 mismatch (expected %08x, got %08x)", name, crc_expected, actual_crc, allocator = allocator), false
			}
		}

		append(&items, RawZipItem{
			name      = name,
			data      = uncomp_data,
			comp_size = i64(comp_size),
			crc32_val = crc_expected,
			mode      = unix_mode,
			is_dir    = is_dir,
		})
	}
	return items[:], "", true
}

@(private = "file")
ZipCentralRecord :: struct {
	name:        string,
	method:      u16,
	crc32_val:   u32,
	comp_size:   u32,
	uncomp_size: u32,
	local_off:   u32,
	ext_attr:    u32,
}

@(private = "file")
write_zip_entries_raw :: proc(items: []RawTarItem, level: int, allocator: mem.Allocator) -> ([]u8, string, bool) {
	if len(items) > 65535 {
		return nil, "Zip.create supports up to 65535 entries in standard ZIP32 format", false
	}
	out := make([dynamic]u8, 0, max(512, len(items) * 256), allocator)
	cd_recs := make([dynamic]ZipCentralRecord, 0, len(items), allocator)

	for item in items {
		clean_name := strings.trim_left(item.name, "/")
		if len(clean_name) == 0 {
			continue
		}
		if item.is_dir && !strings.has_suffix(clean_name, "/") {
			clean_name = fmt.aprintf("%s/", clean_name, allocator = allocator)
		}
		raw_payload: []u8 = nil if item.is_dir else item.data
		crc_v := hash.crc32(raw_payload)
		method: u16 = 0
		comp_payload := raw_payload

		if !item.is_dir && level > 0 && len(raw_payload) > 0 {
			deflated, derr, ok_d := compress_deflate_raw(raw_payload, level, allocator)
			if !ok_d {
				return nil, derr, false
			}
			if len(deflated) < len(raw_payload) {
				method = 8
				comp_payload = deflated
			}
		}

		local_off := u32(len(out))
		flags: u16 = 0x0800 // UTF-8 filename bit 11
		ver_needed: u16 = 20 if method == 8 else 10

		// Local File Header (`0x04034B50`)
		zip_append_u32_le(&out, 0x04034B50)
		zip_append_u16_le(&out, ver_needed)
		zip_append_u16_le(&out, flags)
		zip_append_u16_le(&out, method)
		zip_append_u16_le(&out, 0) // mod time
		zip_append_u16_le(&out, 0x0021) // 1980-01-01 valid MS-DOS date
		zip_append_u32_le(&out, crc_v)
		zip_append_u32_le(&out, u32(len(comp_payload)))
		zip_append_u32_le(&out, u32(len(raw_payload)))
		zip_append_u16_le(&out, u16(len(clean_name)))
		zip_append_u16_le(&out, 0) // extra len
		append(&out, ..(transmute([]u8)clean_name))
		if len(comp_payload) > 0 {
			append(&out, ..comp_payload)
		}

		unix_perm := u32(item.mode & 0o7777) if item.mode > 0 else u32(0o755 if item.is_dir else 0o644)
		unix_type := u32(0o040000 if item.is_dir else 0o100000)
		ext_attr := ((unix_type | unix_perm) << 16) | (0x10 if item.is_dir else 0)

		append(&cd_recs, ZipCentralRecord{
			name        = clean_name,
			method      = method,
			crc32_val   = crc_v,
			comp_size   = u32(len(comp_payload)),
			uncomp_size = u32(len(raw_payload)),
			local_off   = local_off,
			ext_attr    = ext_attr,
		})
	}

	cd_start := u32(len(out))
	for rec in cd_recs {
		ver_needed: u16 = 20 if rec.method == 8 else 10
		ver_made_by: u16 = (3 << 8) | 20 // UNIX (3), ZIP 2.0
		zip_append_u32_le(&out, 0x02014B50)
		zip_append_u16_le(&out, ver_made_by)
		zip_append_u16_le(&out, ver_needed)
		zip_append_u16_le(&out, 0x0800)
		zip_append_u16_le(&out, rec.method)
		zip_append_u16_le(&out, 0)
		zip_append_u16_le(&out, 0x0021)
		zip_append_u32_le(&out, rec.crc32_val)
		zip_append_u32_le(&out, rec.comp_size)
		zip_append_u32_le(&out, rec.uncomp_size)
		zip_append_u16_le(&out, u16(len(rec.name)))
		zip_append_u16_le(&out, 0) // extra len
		zip_append_u16_le(&out, 0) // comment len
		zip_append_u16_le(&out, 0) // disk start
		zip_append_u16_le(&out, 0) // internal attr
		zip_append_u32_le(&out, rec.ext_attr)
		zip_append_u32_le(&out, rec.local_off)
		append(&out, ..(transmute([]u8)rec.name))
	}
	cd_size := u32(len(out)) - cd_start

	// End of Central Directory (`0x06054B50`)
	zip_append_u32_le(&out, 0x06054B50)
	zip_append_u16_le(&out, 0)
	zip_append_u16_le(&out, 0)
	zip_append_u16_le(&out, u16(len(cd_recs)))
	zip_append_u16_le(&out, u16(len(cd_recs)))
	zip_append_u32_le(&out, cd_size)
	zip_append_u32_le(&out, cd_start)
	zip_append_u16_le(&out, 0)

	return out[:], "", true
}

// ============================================================================
// 5. VM Module & Struct Dispatch (`Gzip`, `Zlib`, `Deflate`, `Tar`, `Zip`)
// ============================================================================

handle_compress_archive_module_get_member :: proc(vm: ^VM, tag: string, member: string) -> bool {
	if member == "toString" {
		name := tag[:strings.index_byte(tag, '#')]
		push(vm, types.Data{kind = string, value = name})
		return false
	}
	fmt.eprintfln("Unknown %s member '%s'", tag[:strings.index_byte(tag, '#')], member)
	vm_fatal_exit(vm)
}

handle_compress_module_invoke :: proc(
	vm: ^VM,
	tag: string,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	mod_name := tag[:strings.index_byte(tag, '#')]
	if arity == 0 && method_name == "toString" {
		push(vm, types.Data{kind = string, value = mod_name})
		return false
	}

	// `compress(data, level = 6)`
	if method_name == "compress" && (arity == 1 || arity == 2) {
		raw, ok_in := extract_compress_input_bytes(vm, args[0], fmt.aprintf("%s.compress", mod_name, allocator = allocator), allocator)
		if !ok_in || vm.comptime_aborted || vm.test_failed do return false
		lvl := clamp(int(utils.to_int(args[1].value)), 0, 9) if arity == 2 else 6
		out: []u8
		err_m: string
		ok: bool
		switch tag {
		case "Gzip#Module":    out, err_m, ok = compress_gzip_raw(raw, lvl, allocator)
		case "Zlib#Module":    out, err_m, ok = compress_zlib_raw(raw, lvl, allocator)
		case "Deflate#Module": out, err_m, ok = compress_deflate_raw(raw, lvl, allocator)
		}
		if !ok {
			if comptime_abort(vm, err_m) do return false
			assert_msg(false, err_m, vm, allocator)
			return false
		}
		push(vm, make_bytes_from_slice(vm, out))
		return false
	}

	// `decompress(bytes)` & `decompressString(bytes)`
	if (method_name == "decompress" || method_name == "decompressString") && arity == 1 {
		raw, ok_in := extract_strict_bytes_arg(vm, args[0], fmt.aprintf("%s.%s", mod_name, method_name, allocator = allocator), allocator)
		if !ok_in || vm.comptime_aborted || vm.test_failed do return false
		out: []u8
		err_m: string
		ok: bool
		switch tag {
		case "Gzip#Module":    out, err_m, ok = decompress_gzip_raw(raw, allocator)
		case "Zlib#Module":    out, err_m, ok = decompress_zlib_raw(raw, allocator)
		case "Deflate#Module": out, err_m, ok = decompress_deflate_raw(raw, allocator)
		}
		if !ok {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_m}))
			return false
		}
		if method_name == "decompressString" {
			s := string(out)
			if !utf8.valid_string(s) {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = fmt.aprintf("%s.decompressString: decompressed payload is not valid UTF-8", mod_name, allocator = allocator)}))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = strings.clone(s, allocator)}))
			return false
		}
		push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, out)))
		return false
	}

	// `Gzip.readFile(path)` / `Gzip.readText(path)` / `Gzip.writeFile(path, data, level = 6)`
	if tag == "Gzip#Module" {
		if (method_name == "readFile" || method_name == "readText") && arity == 1 {
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return false
			}
			p := utils.to_string(args[0].value)
			raw, rerr := os.read_entire_file_from_path(p, allocator)
			if rerr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, rerr, p, allocator)))
				return false
			}
			out, derr, ok_d := decompress_gzip_raw(raw, allocator)
			if !ok_d {
				push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidData", derr, allocator)))
				return false
			}
			if method_name == "readText" {
				s := string(out)
				if !utf8.valid_string(s) {
					push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidData", "Decompressed gzip file is not valid UTF-8", allocator)))
					return false
				}
				push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = strings.clone(s, allocator)}))
				return false
			}
			push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, out)))
			return false
		}
		if method_name == "writeFile" && (arity == 2 || arity == 3) {
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return false
			}
			p := utils.to_string(args[0].value)
			raw, ok_in := extract_compress_input_bytes(vm, args[1], "Gzip.writeFile", allocator)
			if !ok_in || vm.test_failed do return false
			lvl := int(utils.to_int(args[2].value)) if arity == 3 else 6
			gz_out, cerr, ok_c := compress_gzip_raw(raw, lvl, allocator)
			if !ok_c {
				push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidData", cerr, allocator)))
				return false
			}
			if werr := os.write_entire_file_from_bytes(p, gz_out); werr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, werr, p, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		}
	}

	fmt.eprintfln("Unknown %s method: %s/%d", mod_name, method_name, arity)
	vm_fatal_exit(vm)
}

handle_tar_entry_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)
	if arity == 0 && method_name == "toString" {
		push(vm, types.Data{kind = string, value = "TarEntry"})
		return false
	}
	if (method_name == "apply" || method_name == "of") && (arity >= 1 && arity <= 5) {
		name := utils.to_string(args[0].value)
		raw_b: []u8 = nil
		if arity >= 2 {
			ok_b: bool
			raw_b, ok_b = extract_compress_input_bytes(vm, args[1], "TarEntry", allocator)
			if !ok_b || vm.comptime_aborted || vm.test_failed do return false
		}
		is_dir := utils.to_bool(args[4].value) if arity >= 5 else strings.has_suffix(name, "/")
		mode := utils.to_int(args[2].value) if arity >= 3 else (0o755 if is_dir else 0o644)
		mtime := utils.to_int(args[3].value) if arity >= 4 else 0
		push(vm, alloc_tar_entry_struct(vm, name, raw_b, mode, mtime, is_dir, allocator))
		return false
	}
	if method_name == "file" && (arity >= 2 && arity <= 4) {
		name := utils.to_string(args[0].value)
		raw_b, ok_b := extract_compress_input_bytes(vm, args[1], "TarEntry.file", allocator)
		if !ok_b || vm.comptime_aborted || vm.test_failed do return false
		mode := utils.to_int(args[2].value) if arity >= 3 else 0o644
		mtime := utils.to_int(args[3].value) if arity >= 4 else 0
		push(vm, alloc_tar_entry_struct(vm, name, raw_b, mode, mtime, false, allocator))
		return false
	}
	if method_name == "dir" && (arity >= 1 && arity <= 3) {
		name := utils.to_string(args[0].value)
		if !strings.has_suffix(name, "/") {
			name = fmt.aprintf("%s/", name, allocator = allocator)
		}
		mode := utils.to_int(args[1].value) if arity >= 2 else 0o755
		mtime := utils.to_int(args[2].value) if arity >= 3 else 0
		push(vm, alloc_tar_entry_struct(vm, name, nil, mode, mtime, true, allocator))
		return false
	}
	fmt.eprintfln("Unknown TarEntry companion method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

handle_zip_entry_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)
	if arity == 0 && method_name == "toString" {
		push(vm, types.Data{kind = string, value = "ZipEntry"})
		return false
	}
	if (method_name == "apply" || method_name == "of") && (arity >= 1 && arity <= 4) {
		name := utils.to_string(args[0].value)
		raw_b: []u8 = nil
		if arity >= 2 {
			ok_b: bool
			raw_b, ok_b = extract_compress_input_bytes(vm, args[1], "ZipEntry", allocator)
			if !ok_b || vm.comptime_aborted || vm.test_failed do return false
		}
		is_dir := utils.to_bool(args[3].value) if arity >= 4 else strings.has_suffix(name, "/")
		mode := utils.to_int(args[2].value) if arity >= 3 else (0o755 if is_dir else 0o644)
		crc_v := hash.crc32(raw_b)
		push(vm, alloc_zip_entry_struct(vm, name, raw_b, i64(len(raw_b)), crc_v, mode, is_dir, allocator))
		return false
	}
	if method_name == "file" && (arity >= 2 && arity <= 3) {
		name := utils.to_string(args[0].value)
		raw_b, ok_b := extract_compress_input_bytes(vm, args[1], "ZipEntry.file", allocator)
		if !ok_b || vm.comptime_aborted || vm.test_failed do return false
		mode := utils.to_int(args[2].value) if arity >= 3 else 0o644
		crc_v := hash.crc32(raw_b)
		push(vm, alloc_zip_entry_struct(vm, name, raw_b, i64(len(raw_b)), crc_v, mode, false, allocator))
		return false
	}
	if method_name == "dir" && (arity >= 1 && arity <= 2) {
		name := utils.to_string(args[0].value)
		if !strings.has_suffix(name, "/") {
			name = fmt.aprintf("%s/", name, allocator = allocator)
		}
		mode := utils.to_int(args[1].value) if arity >= 2 else 0o755
		push(vm, alloc_zip_entry_struct(vm, name, nil, 0, 0, mode, true, allocator))
		return false
	}
	fmt.eprintfln("Unknown ZipEntry companion method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

eval_archive_entry_extra_property :: proc(
	vm: ^VM,
	st: ^heap.Struct,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "name":
		if pd, ok := heap.struct_get(st, "path"); ok {
			return pd, true
		}
	case "isFile":
		if id, ok := heap.struct_get(st, "isDir"); ok {
			return types.data(!utils.to_bool(id.value), nil), true
		}
	case "text":
		dd, has_d := heap.struct_get(st, "data")
		if has_d && dd.kind == types.ref {
			if b, is_b := heap_at(vm, i64(dd.value.(types.ref))).(^heap.Bytes); is_b {
				return types.Data{kind = string, value = strings.clone(string(b[:]), allocator)}, true
			}
		}
	case "decodeUtf8":
		dd, has_d := heap.struct_get(st, "data")
		if has_d && dd.kind == types.ref {
			if b, is_b := heap_at(vm, i64(dd.value.(types.ref))).(^heap.Bytes); is_b {
				s := string(b[:])
				if !utf8.valid_string(s) {
					return alloc_err_variant(vm, types.Data{kind = string, value = "Archive entry data is not valid UTF-8"}), true
				}
				return alloc_ok_variant(vm, types.Data{kind = string, value = strings.clone(s, allocator)}), true
			}
		}
	}
	return types.Data{}, false
}

handle_archive_entry_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	st: ^heap.Struct,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> (bool, bool) {
	if arity == 0 {
		if prop, ok_p := eval_archive_entry_extra_property(vm, st, method_name, allocator); ok_p {
			_ = pop(vm, allocator)
			push(vm, prop)
			return false, true
		}
	}
	return false, false
}

@(private = "file")
read_archive_bytes_or_path :: proc(vm: ^VM, arg: types.Data, label: string, allocator: mem.Allocator) -> ([]u8, string, bool) {
	if arg.kind == string {
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return nil, "Cannot read filesystem archive path at comptime", false
		}
		p := utils.to_string(arg.value)
		raw, rerr := os.read_entire_file_from_path(p, allocator)
		if rerr != nil {
			return nil, fmt.aprintf("%s: failed to read '%s' (%v)", label, p, rerr, allocator = allocator), false
		}
		return raw, "", true
	}
	raw, ok_b := extract_strict_bytes_arg(vm, arg, label, allocator)
	if !ok_b {
		return nil, fmt.aprintf("%s: expected Bytes or file path String", label, allocator = allocator), false
	}
	return raw, "", true
}

handle_tar_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 && method_name == "toString" {
		push(vm, types.Data{kind = string, value = "Tar"})
		return false
	}

	// `Tar.read(bytesOrPath)` / `Tar.readGz(bytesOrPath)` / `Tar.list(bytesOrPath)`
	if (method_name == "read" || method_name == "readGz" || method_name == "list") && arity == 1 {
		raw, rerr_m, ok_in := read_archive_bytes_or_path(vm, args[0], fmt.aprintf("Tar.%s", method_name, allocator = allocator), allocator)
		if vm.comptime_aborted || vm.test_failed do return false
		if !ok_in {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = rerr_m}))
			return false
		}
		tar_data := raw
		if method_name == "readGz" || has_gzip_magic(raw) {
			unz, gerr, ok_g := decompress_gzip_raw(raw, allocator)
			if !ok_g {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = gerr}))
				return false
			}
			tar_data = unz
		}
		items, terr, ok_t := parse_tar_entries_raw(tar_data, allocator)
		if !ok_t {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = terr}))
			return false
		}
		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)
		if method_name == "list" {
			names := make([]types.Data, len(items), allocator)
			for it, idx in items {
				names[idx] = types.Data{kind = string, value = strings.clone(it.name, allocator)}
			}
			push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, names)))
			return false
		}
		entries := make([]types.Data, len(items), allocator)
		for it, idx in items {
			ev := alloc_tar_entry_struct(vm, it.name, it.data, it.mode, it.mtime, it.is_dir, allocator)
			gc_push_root(vm, ev)
			entries[idx] = ev
		}
		push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, entries)))
		return false
	}

	// `Tar.readEntry(bytesOrPath, name)`
	if method_name == "readEntry" && arity == 2 {
		raw, rerr_m, ok_in := read_archive_bytes_or_path(vm, args[0], "Tar.readEntry", allocator)
		if vm.comptime_aborted || vm.test_failed do return false
		if !ok_in {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = rerr_m}))
			return false
		}
		want := utils.to_string(args[1].value)
		tar_data := raw
		if has_gzip_magic(raw) {
			unz, gerr, ok_g := decompress_gzip_raw(raw, allocator)
			if !ok_g {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = gerr}))
				return false
			}
			tar_data = unz
		}
		items, terr, ok_t := parse_tar_entries_raw(tar_data, allocator)
		if !ok_t {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = terr}))
			return false
		}
		for it in items {
			if it.name == want {
				push(vm, alloc_ok_variant(vm, alloc_some_variant(vm, make_bytes_from_slice(vm, it.data))))
				return false
			}
		}
		push(vm, alloc_ok_variant(vm, alloc_none_variant(vm)))
		return false
	}

	// `Tar.create(entries)` / `Tar.createGz(entries, level = 6)`
	if (method_name == "create" && arity == 1) || (method_name == "createGz" && (arity == 1 || arity == 2)) {
		items, ierr, ok_i := collect_archive_input_items(vm, args[0], fmt.aprintf("Tar.%s", method_name, allocator = allocator), allocator)
		if vm.comptime_aborted || vm.test_failed do return false
		if !ok_i {
			if comptime_abort(vm, ierr) do return false
			assert_msg(false, ierr, vm, allocator)
			return false
		}
		tar_raw, terr, ok_t := write_tar_entries_raw(items, allocator)
		if !ok_t {
			if comptime_abort(vm, terr) do return false
			assert_msg(false, terr, vm, allocator)
			return false
		}
		if method_name == "createGz" {
			lvl := clamp(int(utils.to_int(args[1].value)), 0, 9) if arity == 2 else 6
			gz_raw, gerr, ok_g := compress_gzip_raw(tar_raw, lvl, allocator)
			if !ok_g {
				if comptime_abort(vm, gerr) do return false
				assert_msg(false, gerr, vm, allocator)
				return false
			}
			push(vm, make_bytes_from_slice(vm, gz_raw))
			return false
		}
		push(vm, make_bytes_from_slice(vm, tar_raw))
		return false
	}

	// `Tar.extract(tarOrTarGzPath, destDir)` & `Tar.extractBytes(tarOrTarGzBytes, destDir)`
	if (method_name == "extract" || method_name == "extractBytes") && arity == 2 {
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return false
		}
		dest_dir := utils.to_string(args[1].value)
		raw: []u8
		if method_name == "extract" {
			tar_path := utils.to_string(args[0].value)
			rerr: os.Error
			raw, rerr = os.read_entire_file_from_path(tar_path, allocator)
			if rerr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, rerr, tar_path, allocator)))
				return false
			}
		} else {
			ok_b: bool
			raw, ok_b = extract_strict_bytes_arg(vm, args[0], "Tar.extractBytes", allocator)
			if !ok_b || vm.test_failed do return false
		}
		tar_data := raw
		if has_gzip_magic(raw) {
			unz, gerr, ok_g := decompress_gzip_raw(raw, allocator)
			if !ok_g {
				push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidData", gerr, allocator)))
				return false
			}
			tar_data = unz
		}
		items, terr, ok_t := parse_tar_entries_raw(tar_data, allocator)
		if !ok_t {
			push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidData", terr, allocator)))
			return false
		}
		paths_list, io_err, ok_ex := extract_items_to_disk(vm, items, dest_dir, true, allocator)
		if !ok_ex {
			push(vm, alloc_err_variant(vm, io_err))
		} else {
			push(vm, alloc_ok_variant(vm, paths_list))
		}
		return false
	}

	// `Tar.packDir(srcDir, outPath = "", gzip = false)`
	if method_name == "packDir" && (arity >= 1 && arity <= 3) {
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return false
		}
		src_dir := utils.to_string(args[0].value)
		out_path := utils.to_string(args[1].value) if arity >= 2 else ""
		low_out := strings.to_lower(out_path, allocator)
		auto_gz := strings.has_suffix(low_out, ".tar.gz") || strings.has_suffix(low_out, ".tgz")
		use_gz := utils.to_bool(args[2].value) if arity == 3 else auto_gz

		items := make([dynamic]RawTarItem, 0, 16, allocator)
		if derr := collect_dir_items_recursive(src_dir, src_dir, "", &items, allocator); derr != nil {
			push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, derr, src_dir, allocator)))
			return false
		}
		tar_raw, terr, ok_t := write_tar_entries_raw(items[:], allocator)
		if !ok_t {
			push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidData", terr, allocator)))
			return false
		}
		final_raw := tar_raw
		if use_gz {
			gz_raw, gerr, ok_g := compress_gzip_raw(tar_raw, 6, allocator)
			if !ok_g {
				push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidData", gerr, allocator)))
				return false
			}
			final_raw = gz_raw
		}
		if len(out_path) > 0 {
			if werr := os.write_entire_file_from_bytes(out_path, final_raw); werr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, werr, out_path, allocator)))
				return false
			}
		}
		push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, final_raw)))
		return false
	}

	fmt.eprintfln("Unknown Tar method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

handle_zip_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 && method_name == "toString" {
		push(vm, types.Data{kind = string, value = "Zip"})
		return false
	}

	// `Zip.read(bytesOrPath)` & `Zip.list(bytesOrPath)`
	if (method_name == "read" || method_name == "list") && arity == 1 {
		raw, rerr_m, ok_in := read_archive_bytes_or_path(vm, args[0], fmt.aprintf("Zip.%s", method_name, allocator = allocator), allocator)
		if vm.comptime_aborted || vm.test_failed do return false
		if !ok_in {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = rerr_m}))
			return false
		}
		items, zerr, ok_z := parse_zip_entries_raw(raw, method_name == "read", "", allocator)
		if !ok_z {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = zerr}))
			return false
		}
		if method_name == "list" {
			names := make([]types.Data, len(items), allocator)
			for it, idx in items {
				names[idx] = types.Data{kind = string, value = strings.clone(it.name, allocator)}
			}
			push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, names)))
			return false
		}
		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)
		entries := make([]types.Data, len(items), allocator)
		for it, idx in items {
			ev := alloc_zip_entry_struct(vm, it.name, it.data, it.comp_size, it.crc32_val, it.mode, it.is_dir, allocator)
			gc_push_root(vm, ev)
			entries[idx] = ev
		}
		push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, entries)))
		return false
	}

	// `Zip.readEntry(bytesOrPath, name)`
	if method_name == "readEntry" && arity == 2 {
		raw, rerr_m, ok_in := read_archive_bytes_or_path(vm, args[0], "Zip.readEntry", allocator)
		if vm.comptime_aborted || vm.test_failed do return false
		if !ok_in {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = rerr_m}))
			return false
		}
		want := utils.to_string(args[1].value)
		items, zerr, ok_z := parse_zip_entries_raw(raw, true, want, allocator)
		if !ok_z {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = zerr}))
			return false
		}
		if len(items) == 0 {
			push(vm, alloc_ok_variant(vm, alloc_none_variant(vm)))
			return false
		}
		push(vm, alloc_ok_variant(vm, alloc_some_variant(vm, make_bytes_from_slice(vm, items[0].data))))
		return false
	}

	// `Zip.create(entries, level = 6)`
	if method_name == "create" && (arity == 1 || arity == 2) {
		items, ierr, ok_i := collect_archive_input_items(vm, args[0], "Zip.create", allocator)
		if vm.comptime_aborted || vm.test_failed do return false
		if !ok_i {
			if comptime_abort(vm, ierr) do return false
			assert_msg(false, ierr, vm, allocator)
			return false
		}
		lvl := clamp(int(utils.to_int(args[1].value)), 0, 9) if arity == 2 else 6
		zip_raw, zerr, ok_z := write_zip_entries_raw(items, lvl, allocator)
		if !ok_z {
			if comptime_abort(vm, zerr) do return false
			assert_msg(false, zerr, vm, allocator)
			return false
		}
		push(vm, make_bytes_from_slice(vm, zip_raw))
		return false
	}

	// `Zip.extract(zipPath, destDir)` & `Zip.extractBytes(zipBytes, destDir)`
	if (method_name == "extract" || method_name == "extractBytes") && arity == 2 {
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return false
		}
		dest_dir := utils.to_string(args[1].value)
		raw: []u8
		if method_name == "extract" {
			zip_path := utils.to_string(args[0].value)
			rerr: os.Error
			raw, rerr = os.read_entire_file_from_path(zip_path, allocator)
			if rerr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, rerr, zip_path, allocator)))
				return false
			}
		} else {
			ok_b: bool
			raw, ok_b = extract_strict_bytes_arg(vm, args[0], "Zip.extractBytes", allocator)
			if !ok_b || vm.test_failed do return false
		}
		zitems, zerr, ok_z := parse_zip_entries_raw(raw, true, "", allocator)
		if !ok_z {
			push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidData", zerr, allocator)))
			return false
		}
		tar_items := make([]RawTarItem, len(zitems), allocator)
		for zit, idx in zitems {
			tar_items[idx] = RawTarItem{
				name   = zit.name,
				data   = zit.data,
				mode   = zit.mode,
				mtime  = 0,
				is_dir = zit.is_dir,
			}
		}
		paths_list, io_err, ok_ex := extract_items_to_disk(vm, tar_items, dest_dir, true, allocator)
		if !ok_ex {
			push(vm, alloc_err_variant(vm, io_err))
		} else {
			push(vm, alloc_ok_variant(vm, paths_list))
		}
		return false
	}

	// `Zip.packDir(srcDir, outPath = "", level = 6)`
	if method_name == "packDir" && (arity >= 1 && arity <= 3) {
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return false
		}
		src_dir := utils.to_string(args[0].value)
		out_path := utils.to_string(args[1].value) if arity >= 2 else ""
		lvl := clamp(int(utils.to_int(args[2].value)), 0, 9) if arity == 3 else 6

		items := make([dynamic]RawTarItem, 0, 16, allocator)
		if derr := collect_dir_items_recursive(src_dir, src_dir, "", &items, allocator); derr != nil {
			push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, derr, src_dir, allocator)))
			return false
		}
		zip_raw, zerr, ok_z := write_zip_entries_raw(items[:], lvl, allocator)
		if !ok_z {
			push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidData", zerr, allocator)))
			return false
		}
		if len(out_path) > 0 {
			if werr := os.write_entire_file_from_bytes(out_path, zip_raw); werr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, werr, out_path, allocator)))
				return false
			}
		}
		push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, zip_raw)))
		return false
	}

	fmt.eprintfln("Unknown Zip method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}
