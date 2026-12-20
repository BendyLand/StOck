package vm

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// OS Error -> Structured IoError Variant Mapping
// ============================================================================

os_err_to_io_error :: proc(vm: ^VM, err: os.Error, ctx_path: string, allocator: mem.Allocator) -> types.Data {
	raw_msg := os.error_string(err)
	full_msg := fmt.aprintf("%s: %s", ctx_path, raw_msg, allocator = allocator) if ctx_path != "" else strings.clone(raw_msg, allocator)

	kind := "Other"
	switch e in err {
	case os.General_Error:
		#partial switch e {
		case .Not_Exist:
			kind = "NotFound"
		case .Exist:
			kind = "AlreadyExists"
		case .Is_Dir:
			kind = "IsDirectory"
		case .Invalid_File, .Invalid_Dir, .Invalid_Path, .Pattern_Has_Separator, .Pattern_Syntax_Error, .Invalid_Command:
			kind = "InvalidInput"
		case .Broken_Pipe:
			kind = "BrokenPipe"
		case .Timeout:
			kind = "TimedOut"
		}
	case io.Error:
		#partial switch e {
		case .Permission_Denied:
			kind = "PermissionDenied"
		case .EOF, .Unexpected_EOF:
			kind = "UnexpectedEof"
		case .Closed, .Invalid_Offset, .Invalid_Whence:
			kind = "InvalidInput"
		}
	case runtime.Allocator_Error:
		kind = "OutOfMemory"
	case os.Platform_Error:
		lower := strings.to_lower(raw_msg, allocator)
		if strings.contains(lower, "no such file") || strings.contains(lower, "not exist") || strings.contains(lower, "not found") {
			kind = "NotFound"
		} else if strings.contains(lower, "permission denied") || strings.contains(lower, "not permitted") || strings.contains(lower, "access is denied") {
			kind = "PermissionDenied"
		} else if strings.contains(lower, "file exists") || strings.contains(lower, "already exists") {
			kind = "AlreadyExists"
		} else if strings.contains(lower, "is a directory") {
			kind = "IsDirectory"
		} else if strings.contains(lower, "not a directory") {
			kind = "NotADirectory"
		} else if strings.contains(lower, "broken pipe") {
			kind = "BrokenPipe"
		} else if strings.contains(lower, "timed out") || strings.contains(lower, "timeout") {
			kind = "TimedOut"
		} else if strings.contains(lower, "invalid") {
			kind = "InvalidInput"
		}
	}

	arg := [1]types.Data{types.Data{kind = string, value = full_msg}}
	return alloc_std_error_case(vm, "IoError", kind, arg[:], allocator)
}

io_custom_error :: proc(vm: ^VM, kind: string, msg: string, allocator: mem.Allocator) -> types.Data {
	arg := [1]types.Data{types.Data{kind = string, value = strings.clone(msg, allocator)}}
	return alloc_std_error_case(vm, "IoError", kind, arg[:], allocator)
}

// ============================================================================
// 1. Path#Module (`std.path`) — Pure Lexical Path Operations (Comptime-Safe)
// ============================================================================

is_path_or_fs_module_tag :: proc(tag: string) -> bool {
	return tag == "Path#Module" || tag == "Fs#Module" || tag == "File#Module" || tag == "SeekFrom#Module"
}

handle_path_or_fs_module_get_member :: proc(vm: ^VM, tag: string, member: string, allocator: mem.Allocator) -> bool {
	if member == "toString" {
		name := tag[:strings.index_byte(tag, '#')]
		push(vm, types.Data{kind = string, value = name})
		return false
	}
	switch tag {
	case "Path#Module":
		switch member {
		case "separator":
			push(vm, types.data(rune(os.Path_Separator), nil))
			return false
		case "separatorStr":
			push(vm, types.Data{kind = string, value = strings.clone(os.Path_Separator_String, allocator)})
			return false
		case "listSeparator":
			push(vm, types.data(rune(os.Path_List_Separator), nil))
			return false
		}
	case "SeekFrom#Module":
		switch member {
		case "Start", "Current", "End":
			v := alloc_variant_raw(vm, fmt.aprintf("SeekFrom#%s", member, allocator = allocator), 0)
			id := alloc_heap_obj(vm, v)
			push(vm, types.data(types.ref(id), nil))
			return false
		}
	}
	fmt.eprintfln("Unknown %s member '%s'", tag, member)
	vm_fatal_exit(vm)
}

handle_path_module_invoke :: proc(
	vm: ^VM,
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
		if method_name == "toString" {
			push(vm, types.Data{kind = string, value = "Path"})
			return false
		}
		if method_name == "separator" {
			push(vm, types.data(rune(os.Path_Separator), nil))
			return false
		}
		if method_name == "listSeparator" {
			push(vm, types.data(rune(os.Path_List_Separator), nil))
			return false
		}
		if method_name == "join" {
			push(vm, types.Data{kind = string, value = "."})
			return false
		}
	}

	if method_name == "join" {
		parts := make([dynamic]string, 0, arity, allocator)
		if arity == 1 && args[0].kind == types.ref {
			seq := extract_seq_slice(vm, args[0], allocator)
			for el in seq {
				append(&parts, utils.to_string(el.value))
			}
		} else {
			for a in args {
				append(&parts, utils.to_string(a.value))
			}
		}
		joined, _ := filepath.join(parts[:], allocator)
		if joined == "" {
			joined = "."
		}
		push(vm, types.Data{kind = string, value = joined})
		return false
	}

	if arity == 1 {
		p := utils.to_string(args[0].value)
		switch method_name {
		case "clean", "normalize":
			cleaned, _ := filepath.clean(p, allocator)
			push(vm, types.Data{kind = string, value = cleaned})
			return false
		case "dir", "parent":
			cleaned, _ := filepath.clean(p, allocator)
			if cleaned == "/" || cleaned == "." {
				push(vm, types.Data{kind = string, value = cleaned})
				return false
			}
			d := os.dir(cleaned)
			if d == "" {
				d = "."
			}
			push(vm, types.Data{kind = string, value = strings.clone(d, allocator)})
			return false
		case "base", "fileName":
			cleaned, _ := filepath.clean(p, allocator)
			push(vm, types.Data{kind = string, value = strings.clone(os.base(cleaned), allocator)})
			return false
		case "stem":
			push(vm, types.Data{kind = string, value = strings.clone(os.stem(p), allocator)})
			return false
		case "ext", "extension":
			push(vm, types.Data{kind = string, value = strings.clone(os.ext(p), allocator)})
			return false
		case "split":
			cleaned, _ := filepath.clean(p, allocator)
			d := os.dir(cleaned)
			if d == "" {
				d = "."
			}
			b := os.base(cleaned)
			push(vm, alloc_tuple2(
				vm,
				types.Data{kind = string, value = strings.clone(d, allocator)},
				types.Data{kind = string, value = strings.clone(b, allocator)},
			))
			return false
		case "isAbsolute", "isAbs":
			push(vm, types.data(os.is_absolute_path(p), nil))
			return false
		}
	}

	if arity == 2 {
		switch method_name {
		case "withExt":
			p := utils.to_string(args[0].value)
			new_ext := utils.to_string(args[1].value)
			cur_ext := os.ext(p)
			prefix := p[:len(p) - len(cur_ext)]
			if new_ext == "" {
				push(vm, types.Data{kind = string, value = strings.clone(prefix, allocator)})
				return false
			}
			if strings.has_prefix(new_ext, ".") {
				push(vm, types.Data{kind = string, value = fmt.aprintf("%s%s", prefix, new_ext, allocator = allocator)})
			} else {
				push(vm, types.Data{kind = string, value = fmt.aprintf("%s.%s", prefix, new_ext, allocator = allocator)})
			}
			return false
		case "rel", "relative":
			base_p := utils.to_string(args[0].value)
			target_p := utils.to_string(args[1].value)
			rel_p, rel_err := filepath.rel(base_p, target_p, allocator)
			if rel_err != .None {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = "Cannot compute relative path"}))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = rel_p}))
			return false
		case "match":
			pat := utils.to_string(args[0].value)
			name := utils.to_string(args[1].value)
			matched, merr := os.match(pat, name)
			push(vm, types.data(merr == nil && matched, nil))
			return false
		}
	}

	fmt.eprintfln("Unknown Path method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 2. Streaming FileHandle (`File`) & Metadata Structs
// ============================================================================

alloc_file_handle_obj :: proc(vm: ^VM, f: ^os.File, path: string, mode: string) -> (^heap.FileHandle, types.Data) {
	heap_alloc := context.allocator
	fh := new(heap.FileHandle)
	fh.file = f
	fh.path = strings.clone(path, heap_alloc)
	fh.mode = strings.clone(mode, heap_alloc)
	fh.closed = false
	fh.chunk = nil
	fh.chunk_pos = 0
	id := alloc_heap_obj(vm, fh)
	return fh, types.data(types.ref(id), nil)
}

file_handle_close_internal :: proc(fh: ^heap.FileHandle) -> os.Error {
	if fh.closed || fh.file == nil {
		fh.closed = true
		return nil
	}
	err := os.close(fh.file)
	fh.file = nil
	fh.closed = true
	fh.chunk = nil
	fh.chunk_pos = 0
	return err
}

parse_open_mode_flags :: proc(mode: string) -> (os.File_Flags, bool) {
	switch mode {
	case "r", "rb":
		return {.Read}, true
	case "w", "wb":
		return {.Write, .Create, .Trunc}, true
	case "wx", "wxb":
		return {.Write, .Create, .Excl}, true
	case "a", "ab":
		return {.Write, .Append, .Create}, true
	case "r+", "rb+", "r+b":
		return {.Read, .Write}, true
	case "w+", "wb+", "w+b":
		return {.Read, .Write, .Create, .Trunc}, true
	case "a+", "ab+", "a+b":
		return {.Read, .Write, .Append, .Create}, true
	}
	return {}, false
}

parse_seek_whence :: proc(vm: ^VM, d: types.Data) -> (io.Seek_From, bool) {
	if d.kind == i64 {
		switch d.value.(i64) {
		case 0: return .Start, true
		case 1: return .Current, true
		case 2: return .End, true
		}
		return .Start, false
	}
	if d.kind == string {
		switch strings.to_lower(d.value.(string), context.temp_allocator) {
		case "start", "set", "begin": return .Start, true
		case "current", "cur":        return .Current, true
		case "end":                   return .End, true
		}
		return .Start, false
	}
	if d.kind == types.ref {
		if v, is_v := heap_at(vm, i64(d.value.(types.ref))).(^heap.Variant); is_v {
			switch variant_short_tag(v.tag) {
			case "Start":   return .Start, true
			case "Current": return .Current, true
			case "End":     return .End, true
			}
		}
	}
	return .Start, false
}

// Allocates a fresh 64 KiB read chunk directly in the VM's persistent arena so
// lines inside the chunk can be returned as zero-copy `{ptr, len}` string views.
file_refill_chunk :: proc(fh: ^heap.FileHandle, allocator: mem.Allocator) -> (bool, os.Error) {
	buf := make([]u8, 65536, allocator)
	n, rerr := os.read(fh.file, buf)
	if n > 0 {
		fh.chunk = buf[:n]
		fh.chunk_pos = 0
		return true, nil
	}
	fh.chunk = nil
	fh.chunk_pos = 0
	if rerr != nil && rerr != .EOF && rerr != .Broken_Pipe {
		return false, rerr
	}
	return false, nil
}

file_read_line_opt :: proc(fh: ^heap.FileHandle, allocator: mem.Allocator) -> (string, bool, os.Error) {
	if fh.chunk_pos >= len(fh.chunk) {
		has_b, err := file_refill_chunk(fh, allocator)
		if err != nil {
			return "", false, err
		}
		if !has_b {
			return "", false, nil
		}
	}

	// Zero-copy fast path: newline lies within the current 64 KiB arena chunk.
	rem := fh.chunk[fh.chunk_pos:]
	if nl := strings.index_byte(string(rem), '\n'); nl >= 0 {
		end := fh.chunk_pos + nl
		if end > fh.chunk_pos && fh.chunk[end - 1] == '\r' {
			end -= 1
		}
		line := string(fh.chunk[fh.chunk_pos:end])
		fh.chunk_pos += nl + 1
		return line, true, nil
	}

	// Slow path: line straddles a 64 KiB chunk boundary (or reaches EOF without `\n`).
	acc := make([dynamic]u8, 0, len(rem) + 128, allocator)
	append(&acc, ..rem)
	fh.chunk_pos = len(fh.chunk)
	for {
		more, merr := file_refill_chunk(fh, allocator)
		if merr != nil {
			return "", false, merr
		}
		if !more {
			if len(acc) > 0 && acc[len(acc) - 1] == '\r' {
				resize(&acc, len(acc) - 1)
			}
			return string(acc[:]), true, nil
		}
		if nl := strings.index_byte(string(fh.chunk), '\n'); nl >= 0 {
			append(&acc, ..fh.chunk[:nl])
			fh.chunk_pos = nl + 1
			if len(acc) > 0 && acc[len(acc) - 1] == '\r' {
				resize(&acc, len(acc) - 1)
			}
			return string(acc[:]), true, nil
		}
		append(&acc, ..fh.chunk)
		fh.chunk_pos = len(fh.chunk)
	}
}

file_read_all_bytes :: proc(fh: ^heap.FileHandle, allocator: mem.Allocator) -> ([]u8, os.Error) {
	out := make([dynamic]u8, 0, 256, allocator)
	if fh.chunk_pos < len(fh.chunk) {
		append(&out, ..fh.chunk[fh.chunk_pos:])
		fh.chunk = nil
		fh.chunk_pos = 0
	}
	tmp: [16384]u8
	for {
		n, rerr := os.read(fh.file, tmp[:])
		if n > 0 {
			append(&out, ..tmp[:n])
		}
		if rerr != nil {
			if rerr == .EOF || rerr == .Broken_Pipe {
				break
			}
			return nil, rerr
		}
		if n == 0 {
			break
		}
	}
	return out[:], nil
}

// Polls whether `fh` has buffered or OS-ready readable bytes (`has_data`) or peer hangup/EOF (`has_hup`).
// Never blocks longer than `timeout_ms` (`0` = immediate poll, `< 0` = infinite wait).
file_poll_readiness :: proc(fh: ^heap.FileHandle, timeout_ms: int) -> (has_data: bool, has_hup: bool, err: os.Error) {
	if fh == nil || fh.closed || fh.file == nil {
		return false, true, nil
	}
	if fh.chunk_pos < len(fh.chunk) {
		return true, false, nil
	}
	hd, hhup, _, ok := os_poll_single_file(fh.file, false, timeout_ms)
	if !ok {
		return false, false, os.General_Error.Invalid_File
	}
	return hd, hhup, nil
}

// Reads up to `max_n` immediately available bytes without blocking if no bytes are currently ready.
file_read_available_bytes :: proc(fh: ^heap.FileHandle, max_n: int, allocator: mem.Allocator) -> ([]u8, os.Error) {
	if max_n <= 0 || fh == nil || fh.closed || fh.file == nil {
		return nil, nil
	}
	avail := len(fh.chunk) - fh.chunk_pos
	if avail > 0 {
		take := min(max_n, avail)
		out := make([]u8, take, allocator)
		copy(out, fh.chunk[fh.chunk_pos : fh.chunk_pos + take])
		fh.chunk_pos += take
		return out, nil
	}
	has_d, has_hup, perr := file_poll_readiness(fh, 0)
	if perr != nil {
		return nil, perr
	}
	if !has_d && !has_hup {
		return nil, nil
	}
	out := make([]u8, max_n, allocator)
	n, rerr := os.read(fh.file, out)
	if n > 0 {
		return out[:n], nil
	}
	if rerr == nil || rerr == .EOF || rerr == .Broken_Pipe {
		return nil, nil
	}
	return nil, rerr
}

eval_file_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	fh: ^heap.FileHandle,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "path", "name":
		return types.Data{kind = string, value = strings.clone(fh.path, allocator)}, true
	case "mode":
		return types.Data{kind = string, value = strings.clone(fh.mode, allocator)}, true
	case "isClosed":
		return types.data(fh.closed, nil), true
	case "isOpen":
		return types.data(!fh.closed, nil), true
	case "isEof":
		if fh.closed || fh.file == nil {
			return types.data(true, nil), true
		}
		if fh.chunk_pos < len(fh.chunk) {
			return types.data(false, nil), true
		}
		hd, hhup, _ := file_poll_readiness(fh, 0)
		return types.data(!hd && hhup, nil), true
	case "toString":
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	return types.Data{}, false
}

handle_file_invoke_method :: proc(
	vm: ^VM,
	receiver: types.Data,
	fh: ^heap.FileHandle,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}

	args_buf: [8]types.Data
	args := args_buf[:arity] if arity <= len(args_buf) else make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator)

	if arity == 0 {
		if prop, ok_p := eval_file_property(vm, receiver, fh, method_name, allocator); ok_p {
			push(vm, prop)
			return false
		}
		if method_name == "close" {
			err := file_handle_close_internal(fh)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, fh.path, allocator)))
			} else {
				push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			}
			return false
		}
		if method_name == "hasData" {
			if fh.closed || fh.file == nil {
				push(vm, alloc_ok_variant(vm, types.data(false, nil)))
				return false
			}
			hd, _, perr := file_poll_readiness(fh, 0)
			if perr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, perr, fh.path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(hd, nil)))
			return false
		}
	}

	if arity == 1 && method_name == "hasData" {
		if fh.closed || fh.file == nil {
			push(vm, alloc_ok_variant(vm, types.data(false, nil)))
			return false
		}
		timeout_ms := int(utils.to_int(args[0].value))
		hd, _, perr := file_poll_readiness(fh, timeout_ms)
		if perr != nil {
			push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, perr, fh.path, allocator)))
			return false
		}
		push(vm, alloc_ok_variant(vm, types.data(hd, nil)))
		return false
	}

	if fh.closed || fh.file == nil {
		push(vm, alloc_err_variant(vm, io_custom_error(vm, "Closed", fmt.aprintf("%s: file handle is closed", fh.path, allocator = allocator), allocator)))
		return false
	}

	if method_name == "printf" && arity >= 1 {
		formatted := format_printf(vm, utils.to_string(args[0].value), args[1:], allocator)
		n, werr := os.write_string(fh.file, formatted)
		if werr != nil {
			push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, werr, fh.path, allocator)))
			return false
		}
		push(vm, alloc_ok_variant(vm, types.data(i64(n), nil)))
		return false
	}

	if arity == 0 {
		switch method_name {
		case "readAll", "readBytes":
			raw, rerr := file_read_all_bytes(fh, allocator)
			if rerr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, rerr, fh.path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, raw)))
			return false
		case "readString", "readText":
			raw, rerr := file_read_all_bytes(fh, allocator)
			if rerr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, rerr, fh.path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = strings.clone_from_bytes(raw, allocator)}))
			return false
		case "readAvailable":
			raw, rerr := file_read_available_bytes(fh, 4096, allocator)
			if rerr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, rerr, fh.path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, raw)))
			return false
		case "readAvailableString":
			raw, rerr := file_read_available_bytes(fh, 4096, allocator)
			if rerr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, rerr, fh.path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = strings.clone_from_bytes(raw, allocator)}))
			return false
		case "readLineOpt", "readLine":
			line, has_line, rerr := file_read_line_opt(fh, allocator)
			if rerr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, rerr, fh.path, allocator)))
				return false
			}
			if !has_line {
				push(vm, alloc_ok_variant(vm, alloc_none_variant(vm)))
			} else {
				push(vm, alloc_ok_variant(vm, alloc_some_variant(vm, types.Data{kind = string, value = line})))
			}
			return false
		case "readLines":
			lines := make([dynamic]types.Data, 0, allocator)
			for {
				line, has_line, rerr := file_read_line_opt(fh, allocator)
				if rerr != nil {
					push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, rerr, fh.path, allocator)))
					return false
				}
				if !has_line do break
				append(&lines, types.Data{kind = string, value = line})
			}
			push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, lines[:])))
			return false
		case "tell":
			pos, serr := os.seek(fh.file, 0, .Current)
			if serr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, serr, fh.path, allocator)))
				return false
			}
			buffered := i64(len(fh.chunk) - fh.chunk_pos)
			push(vm, alloc_ok_variant(vm, types.data(pos - buffered, nil)))
			return false
		case "size":
			sz, serr := os.file_size(fh.file)
			if serr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, serr, fh.path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(sz, nil)))
			return false
		case "flush":
			ferr := os.flush(fh.file)
			if ferr != nil && ferr != .Unsupported {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, ferr, fh.path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "sync":
			serr := os.sync(fh.file)
			if serr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, serr, fh.path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "read", "readBytes":
			max_n := max(0, int(utils.to_int(args[0].value)))
			if max_n == 0 {
				push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, nil)))
				return false
			}
			out := make([]u8, max_n, allocator)
			copied := 0
			avail := len(fh.chunk) - fh.chunk_pos
			if avail > 0 {
				take := min(max_n, avail)
				copy(out[:take], fh.chunk[fh.chunk_pos : fh.chunk_pos + take])
				fh.chunk_pos += take
				copied += take
			}
			if copied < max_n {
				n, rerr := os.read(fh.file, out[copied:])
				if n > 0 {
					copied += n
				}
				if rerr != nil && rerr != .EOF && rerr != .Broken_Pipe && copied == 0 {
					push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, rerr, fh.path, allocator)))
					return false
				}
			}
			push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, out[:copied])))
			return false
		case "readAvailable":
			max_n := max(0, int(utils.to_int(args[0].value)))
			raw, rerr := file_read_available_bytes(fh, max_n, allocator)
			if rerr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, rerr, fh.path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, raw)))
			return false
		case "readAvailableString":
			max_n := max(0, int(utils.to_int(args[0].value)))
			raw, rerr := file_read_available_bytes(fh, max_n, allocator)
			if rerr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, rerr, fh.path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = strings.clone_from_bytes(raw, allocator)}))
			return false
		case "write", "writeString", "writeText", "writeBytes":
			raw: []u8
			if args[0].kind == types.ref {
				bobj, is_b := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Bytes)
				assert_msg(is_b, "File.write expects Bytes or String", vm, allocator)
				raw = bobj[:]
			} else {
				s := format_data(vm, args[0], allocator)
				raw = transmute([]u8)s
			}
			n, werr := os.write(fh.file, raw)
			if werr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, werr, fh.path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(i64(n), nil)))
			return false
		case "writeLine", "println":
			s := format_data(vm, args[0], allocator)
			line := fmt.aprintf("%s\n", s, allocator = allocator)
			n, werr := os.write_string(fh.file, line)
			if werr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, werr, fh.path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(i64(n), nil)))
			return false
		case "seek":
			off := i64(0)
			whence := io.Seek_From.Start
			if args[0].kind == types.ref {
				if v, is_v := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Variant); is_v {
					parsed_w, ok_w := parse_seek_whence(vm, args[0])
					if !ok_w {
						push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", "Invalid seek origin", allocator)))
						return false
					}
					whence = parsed_w
					if len(v.fields) >= 1 {
						off = utils.to_int(v.fields[0].value)
					}
				} else {
					off = utils.to_int(args[0].value)
				}
			} else {
				off = utils.to_int(args[0].value)
			}
			if whence == .Current {
				off -= i64(len(fh.chunk) - fh.chunk_pos)
			}
			fh.chunk = nil
			fh.chunk_pos = 0
			new_pos, serr := os.seek(fh.file, off, whence)
			if serr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, serr, fh.path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(new_pos, nil)))
			return false
		case "truncate":
			sz := utils.to_int(args[0].value)
			terr := os.truncate(fh.file, sz)
			if terr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, terr, fh.path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		}
	}

	if arity == 2 && method_name == "seek" {
		off := utils.to_int(args[0].value)
		whence, ok_w := parse_seek_whence(vm, args[1])
		if !ok_w {
			push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", "Invalid seek whence (expected 'start', 'current', or 'end')", allocator)))
			return false
		}
		if whence == .Current {
			off -= i64(len(fh.chunk) - fh.chunk_pos)
		}
		fh.chunk = nil
		fh.chunk_pos = 0
		new_pos, serr := os.seek(fh.file, off, whence)
		if serr != nil {
			push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, serr, fh.path, allocator)))
			return false
		}
		push(vm, alloc_ok_variant(vm, types.data(new_pos, nil)))
		return false
	}

	fmt.eprintfln("Unknown File method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 3. Fs#Module (`std.fs`) — Filesystem & Directory Operations
// ============================================================================

alloc_file_stat_struct :: proc(vm: ^VM, fi: os.File_Info, allocator: mem.Allocator) -> types.Data {
	s := alloc_struct_raw(vm, "FileStat")
	mod_ms := time.to_unix_nanoseconds(fi.modification_time) / 1_000_000
	s.inline[0] = {"$fields", types.Data{kind = string, value = "name,path,size,modifiedUnixMs,isDir,isFile,isSymlink,mode"}}
	s.inline[1] = {"name", types.Data{kind = string, value = strings.clone(fi.name, allocator)}}
	s.inline[2] = {"path", types.Data{kind = string, value = strings.clone(fi.fullpath, allocator)}}
	s.inline[3] = {"size", types.data(i64(fi.size), nil)}
	s.inline[4] = {"modifiedUnixMs", types.data(mod_ms, nil)}
	s.inline[5] = {"isDir", types.data(fi.type == .Directory, nil)}
	s.inline[6] = {"isFile", types.data(fi.type == .Regular, nil)}
	s.inline[7] = {"isSymlink", types.data(fi.type == .Symlink, nil)}
	s.inline[8] = {"mode", types.data(i64(transmute(u32)fi.mode), nil)}
	s.count = 9

	id := alloc_heap_obj(vm, s)
	return types.data(types.ref(id), nil)
}

alloc_dir_entry_struct :: proc(vm: ^VM, fi: os.File_Info, entry_path: string, allocator: mem.Allocator) -> types.Data {
	s := alloc_struct_raw(vm, "DirEntry")
	s.inline[0] = {"$fields", types.Data{kind = string, value = "name,path,isDir,isFile,isSymlink"}}
	s.inline[1] = {"name", types.Data{kind = string, value = strings.clone(fi.name, allocator)}}
	s.inline[2] = {"path", types.Data{kind = string, value = strings.clone(entry_path, allocator)}}
	s.inline[3] = {"isDir", types.data(fi.type == .Directory, nil)}
	s.inline[4] = {"isFile", types.data(fi.type == .Regular, nil)}
	s.inline[5] = {"isSymlink", types.data(fi.type == .Symlink, nil)}
	s.count = 6

	id := alloc_heap_obj(vm, s)
	return types.data(types.ref(id), nil)
}

walk_dir_recursive :: proc(dir_path: string, out: ^[dynamic]types.Data, allocator: mem.Allocator) -> os.Error {
	entries, err := os.read_all_directory_by_path(dir_path, allocator)
	if err != nil {
		return err
	}
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})
	for fi in entries {
		child_p, _ := filepath.join({dir_path, fi.name}, allocator)
		append(out, types.Data{kind = string, value = child_p})
		if fi.type == .Directory {
			werr := walk_dir_recursive(child_p, out, allocator)
			if werr != nil {
				return werr
			}
		}
	}
	return nil
}


handle_fs_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if arity == 0 && method_name == "toString" {
		_ = pop(vm, allocator)
		push(vm, types.Data{kind = string, value = "Fs"})
		return false
	}

	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}

	args_buf: [8]types.Data
	args := args_buf[:arity] if arity <= len(args_buf) else make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator)

	// Temp file / dir with optional prefix (`0` or `1` arg)
	if (arity == 0 || arity == 1) && (method_name == "createTempFile" || method_name == "openTempFile" || method_name == "createTempDir" || method_name == "tempDir") {
		prefix := utils.to_string(args[0].value) if arity == 1 else "stock-"
		if method_name == "createTempDir" || method_name == "tempDir" {
			tdir, terr := os.make_directory_temp("", prefix, allocator)
			if terr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, terr, prefix, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = tdir}))
			return false
		}
		tf, ferr := os.create_temp_file("", prefix)
		if ferr != nil {
			push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, ferr, prefix, allocator)))
			return false
		}
		tpath := strings.clone(os.name(tf), allocator)
		if method_name == "createTempFile" {
			_ = os.close(tf)
			push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = tpath}))
			return false
		}
		_, fref := alloc_file_handle_obj(vm, tf, tpath, "w+")
		push(vm, alloc_ok_variant(vm, fref))
		return false
	}

	if arity == 1 {
		path := utils.to_string(args[0].value)
		switch method_name {
		case "readString", "readText":
			raw, err := os.read_entire_file_from_path(path, allocator)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = string(raw)}))
			return false
		case "readBytes":
			raw, err := os.read_entire_file_from_path(path, allocator)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, raw)))
			return false
		case "readLines":
			raw, err := os.read_entire_file_from_path(path, allocator)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, split_text_lines(string(raw), allocator))))
			return false
		case "open", "openRead":
			f, err := os.open(path, {.Read})
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			_, fref := alloc_file_handle_obj(vm, f, path, "r")
			push(vm, alloc_ok_variant(vm, fref))
			return false
		case "exists":
			push(vm, types.data(os.exists(path), nil))
			return false
		case "isFile":
			push(vm, types.data(os.is_file(path), nil))
			return false
		case "isDir", "isDirectory":
			push(vm, types.data(os.is_dir(path), nil))
			return false
		case "isSymlink":
			fi, err := os.lstat(path, allocator)
			push(vm, types.data(err == nil && fi.type == .Symlink, nil))
			return false
		case "stat":
			fi, err := os.stat(path, allocator)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, alloc_file_stat_struct(vm, fi, allocator)))
			return false
		case "lstat":
			fi, err := os.lstat(path, allocator)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, alloc_file_stat_struct(vm, fi, allocator)))
			return false
		case "listDir", "readDir":
			entries, err := os.read_all_directory_by_path(path, allocator)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
				return a.name < b.name
			})
			out := make([]types.Data, len(entries), allocator)
			for fi, idx in entries {
				ep, _ := filepath.join({path, fi.name}, allocator)
				out[idx] = alloc_dir_entry_struct(vm, fi, ep, allocator)
			}
			push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, out)))
			return false
		case "walkDir":
			out := make([dynamic]types.Data, 0, allocator)
			err := walk_dir_recursive(path, &out, allocator)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, out[:])))
			return false
		case "glob":
			matches, err := os.glob(path, allocator)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			out := make([]types.Data, len(matches), allocator)
			for m, idx in matches {
				out[idx] = types.Data{kind = string, value = m}
			}
			push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, out)))
			return false
		case "mkdir":
			err := os.make_directory(path)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "mkdirAll":
			err := os.make_directory_all(path)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "remove":
			err := os.remove(path)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "removeAll":
			err := os.remove_all(path)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "canonicalize", "absPath":
			abs_p, err := os.get_absolute_path(path, allocator)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = abs_p}))
			return false
		case "readLink":
			dest, err := os.read_link(path, allocator)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = dest}))
			return false
		}
	}

	if arity == 2 {
		path := utils.to_string(args[0].value)
		switch method_name {
		case "open":
			mode := utils.to_string(args[1].value)
			flags, ok_m := parse_open_mode_flags(mode)
			if !ok_m {
				push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", fmt.aprintf("Invalid file open mode '%s'", mode, allocator = allocator), allocator)))
				return false
			}
			f, err := os.open(path, flags, os.Permissions_Default_File)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			_, fref := alloc_file_handle_obj(vm, f, path, mode)
			push(vm, alloc_ok_variant(vm, fref))
			return false
		case "withFile":
			f, err := os.open(path, {.Read})
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			fh, fref := alloc_file_handle_obj(vm, f, path, "r")
			call_arg := [1]types.Data{fref}
			res, ok_c := eval_callable_sync(vm, args[1], call_arg[:], allocator)
			_ = file_handle_close_internal(fh)
			if !ok_c do return false
			push(vm, alloc_ok_variant(vm, res))
			return false
		case "writeString", "writeText":
			content := utils.to_string(args[1].value)
			err := os.write_entire_file_from_string(path, content)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "writeBytes":
			assert_msg(args[1].kind == types.ref, "Fs.writeBytes expects Bytes", vm, allocator)
			bobj, is_b := heap_at(vm, i64(args[1].value.(types.ref))).(^heap.Bytes)
			assert_msg(is_b, "Fs.writeBytes expects Bytes", vm, allocator)
			err := os.write_entire_file_from_bytes(path, bobj[:])
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "appendString", "appendText":
			content := utils.to_string(args[1].value)
			f, err := os.open(path, {.Write, .Append, .Create}, os.Permissions_Default_File)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			_, werr := os.write_string(f, content)
			cerr := os.close(f)
			if werr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, werr, path, allocator)))
				return false
			}
			if cerr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, cerr, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "appendBytes":
			assert_msg(args[1].kind == types.ref, "Fs.appendBytes expects Bytes", vm, allocator)
			bobj, is_b := heap_at(vm, i64(args[1].value.(types.ref))).(^heap.Bytes)
			assert_msg(is_b, "Fs.appendBytes expects Bytes", vm, allocator)
			f, err := os.open(path, {.Write, .Append, .Create}, os.Permissions_Default_File)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			_, werr := os.write(f, bobj[:])
			cerr := os.close(f)
			if werr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, werr, path, allocator)))
				return false
			}
			if cerr != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, cerr, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "rename", "move":
			dst := utils.to_string(args[1].value)
			err := os.rename(path, dst)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "copy", "copyFile":
			dst := utils.to_string(args[1].value)
			// Note: Odin's os.copy_file takes (dst_path, src_path)
			err := os.copy_file(dst, path)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "symlink":
			link_path := utils.to_string(args[1].value)
			err := os.symlink(path, link_path)
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "chmod":
			mode_bits := utils.to_int(args[1].value)
			if mode_bits < 0 || mode_bits > 0o7777 {
				push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", fmt.aprintf("Invalid permission mode 0o%o", mode_bits, allocator = allocator), allocator)))
				return false
			}
			err := os.chmod(path, transmute(os.Permissions)u32(mode_bits & 0o7777))
			if err != nil {
				push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		}
	}

	if arity == 3 && method_name == "withFile" {
		path := utils.to_string(args[0].value)
		mode := utils.to_string(args[1].value)
		flags, ok_m := parse_open_mode_flags(mode)
		if !ok_m {
			push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", fmt.aprintf("Invalid file open mode '%s'", mode, allocator = allocator), allocator)))
			return false
		}
		f, err := os.open(path, flags, os.Permissions_Default_File)
		if err != nil {
			push(vm, alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator)))
			return false
		}
		fh, fref := alloc_file_handle_obj(vm, f, path, mode)
		call_arg := [1]types.Data{fref}
		res, ok_c := eval_callable_sync(vm, args[2], call_arg[:], allocator)
		_ = file_handle_close_internal(fh)
		if !ok_c do return false
		push(vm, alloc_ok_variant(vm, res))
		return false
	}

	fmt.eprintfln("Unknown Fs method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}
