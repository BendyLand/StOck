package vm

import "base:intrinsics"
import "core:c/libc"
import "core:dynlib"
import "core:fmt"
import "core:mem"
import "core:strings"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Built-in `std.ffi` Module (`Ffi`, `DynLib`, `FfiFn`, `CPtr`)
// Cross-platform C dynamic library loader & pure-Odin C-ABI call trampoline.
// ============================================================================

FfiCType :: enum u8 {
	Void,
	Bool,
	I8,
	U8,
	I16,
	U16,
	I32,
	U32,
	I64,
	U64,
	ISize,
	USize,
	F32,
	F64,
	Ptr,
	CString,
}

SharedDynLib :: struct {
	ref_count: int,
	lib:       dynlib.Library,
	path:      string,
	closed:    bool,
}

BoundFfiFn :: struct {
	ref_count: int,
	owner:     ^SharedDynLib,
	sym_name:  string,
	ret_label: string,
	addr:      rawptr,
	params:    []FfiCType,
	ret:       FfiCType,
}

retain_shared_dynlib :: proc(ptr: rawptr) {
	if ptr == nil do return
	s := (^SharedDynLib)(ptr)
	_ = intrinsics.atomic_add(&s.ref_count, 1)
}

release_shared_dynlib :: proc(ptr: rawptr) {
	if ptr == nil do return
	s := (^SharedDynLib)(ptr)
	prev := intrinsics.atomic_sub(&s.ref_count, 1)
	if prev <= 1 {
		if !s.closed {
			_ = dynlib.unload_library(s.lib)
			s.closed = true
		}
		delete(s.path)
		free(s)
	}
}

retain_bound_ffi_fn :: proc(ptr: rawptr) {
	if ptr == nil do return
	fn := (^BoundFfiFn)(ptr)
	_ = intrinsics.atomic_add(&fn.ref_count, 1)
}

release_bound_ffi_fn :: proc(ptr: rawptr) {
	if ptr == nil do return
	fn := (^BoundFfiFn)(ptr)
	prev := intrinsics.atomic_sub(&fn.ref_count, 1)
	if prev <= 1 {
		if fn.owner != nil {
			release_shared_dynlib(fn.owner)
			fn.owner = nil
		}
		delete(fn.sym_name)
		delete(fn.ret_label)
		delete(fn.params)
		free(fn)
	}
}

format_dynlib_handle :: proc(h: ^heap.FfiHandle, b: ^strings.Builder) {
	if h.ptr == nil {
		strings.write_string(b, "DynLib(closed)")
		return
	}
	s := (^SharedDynLib)(h.ptr)
	state := "closed" if s.closed else "open"
	fmt.sbprintf(b, "DynLib(%s, %s)", s.path, state)
}

format_ffifn_handle :: proc(h: ^heap.FfiHandle, b: ^strings.Builder) {
	if h.ptr == nil {
		strings.write_string(b, "FfiFn(<unbound>)")
		return
	}
	fn := (^BoundFfiFn)(h.ptr)
	fmt.sbprintf(b, "FfiFn(%s/%d -> %s)", fn.sym_name, len(fn.params), fn.ret_label)
}

format_cptr_handle :: proc(h: ^heap.FfiHandle, b: ^strings.Builder) {
	if h.addr == 0 {
		strings.write_string(b, "CPtr(null)")
	} else {
		fmt.sbprintf(b, "CPtr(0x%x)", u64(h.addr))
	}
}

alloc_cptr_data :: proc(vm: ^VM, addr: uintptr) -> types.Data {
	h := new(heap.FfiHandle)
	h.kind = .CPtr
	h.addr = addr
	h.format_fn = format_cptr_handle
	id := alloc_heap_obj(vm, h)
	return types.data(types.ref(id), nil)
}

alloc_dynlib_data :: proc(vm: ^VM, lib: dynlib.Library, label: string) -> types.Data {
	s := new(SharedDynLib)
	s.ref_count = 1
	s.lib = lib
	s.path = strings.clone(label)
	s.closed = false

	h := new(heap.FfiHandle)
	h.kind = .DynLib
	h.ptr = s
	h.retain_fn = retain_shared_dynlib
	h.release_fn = release_shared_dynlib
	h.format_fn = format_dynlib_handle
	id := alloc_heap_obj(vm, h)
	return types.data(types.ref(id), nil)
}

alloc_ffifn_data :: proc(
	vm: ^VM,
	owner: ^SharedDynLib,
	sym_name: string,
	ret_label: string,
	addr: rawptr,
	params: []FfiCType,
	ret: FfiCType,
) -> types.Data {
	retain_shared_dynlib(owner)
	p_copy := make([]FfiCType, len(params))
	copy(p_copy, params)

	fn := new(BoundFfiFn)
	fn.ref_count = 1
	fn.owner = owner
	fn.sym_name = strings.clone(sym_name)
	fn.ret_label = strings.clone(ret_label)
	fn.addr = addr
	fn.params = p_copy
	fn.ret = ret

	h := new(heap.FfiHandle)
	h.kind = .FfiFn
	h.addr = uintptr(addr)
	h.ptr = fn
	h.retain_fn = retain_bound_ffi_fn
	h.release_fn = release_bound_ffi_fn
	h.format_fn = format_ffifn_handle
	id := alloc_heap_obj(vm, h)
	return types.data(types.ref(id), nil)
}

ffi_io_err :: proc(vm: ^VM, kind: string, msg: string, allocator: mem.Allocator) -> types.Data {
	arg := [1]types.Data{types.Data{kind = string, value = strings.clone(msg, allocator)}}
	return alloc_err_variant(vm, alloc_std_error_case(vm, "IoError", kind, arg[:], allocator))
}

ffi_str_err :: proc(vm: ^VM, msg: string, allocator: mem.Allocator) -> types.Data {
	return alloc_err_variant(vm, types.Data{kind = string, value = strings.clone(msg, allocator)})
}

parse_ffi_ctype :: proc(raw: string, allow_void: bool) -> (FfiCType, bool) {
	t := strings.trim_space(raw)
	// Fast case-insensitive matching without heap allocation
	if strings.equal_fold(t, "void") || strings.equal_fold(t, "unit") {
		return .Void, allow_void
	}
	if strings.equal_fold(t, "bool") || strings.equal_fold(t, "boolean") {
		return .Bool, true
	}
	if strings.equal_fold(t, "i8") || strings.equal_fold(t, "int8") || strings.equal_fold(t, "int8_t") || strings.equal_fold(t, "char") || strings.equal_fold(t, "byte") {
		return .I8, true
	}
	if strings.equal_fold(t, "u8") || strings.equal_fold(t, "uint8") || strings.equal_fold(t, "uint8_t") || strings.equal_fold(t, "uchar") {
		return .U8, true
	}
	if strings.equal_fold(t, "i16") || strings.equal_fold(t, "int16") || strings.equal_fold(t, "int16_t") || strings.equal_fold(t, "short") {
		return .I16, true
	}
	if strings.equal_fold(t, "u16") || strings.equal_fold(t, "uint16") || strings.equal_fold(t, "uint16_t") || strings.equal_fold(t, "ushort") {
		return .U16, true
	}
	if strings.equal_fold(t, "i32") || strings.equal_fold(t, "int32") || strings.equal_fold(t, "int32_t") || strings.equal_fold(t, "int") || strings.equal_fold(t, "c_int") {
		return .I32, true
	}
	if strings.equal_fold(t, "u32") || strings.equal_fold(t, "uint32") || strings.equal_fold(t, "uint32_t") || strings.equal_fold(t, "uint") || strings.equal_fold(t, "c_uint") {
		return .U32, true
	}
	if strings.equal_fold(t, "i64") || strings.equal_fold(t, "int64") || strings.equal_fold(t, "int64_t") || strings.equal_fold(t, "long") || strings.equal_fold(t, "llong") {
		return .I64, true
	}
	if strings.equal_fold(t, "u64") || strings.equal_fold(t, "uint64") || strings.equal_fold(t, "uint64_t") || strings.equal_fold(t, "ulong") || strings.equal_fold(t, "ullong") {
		return .U64, true
	}
	if strings.equal_fold(t, "isize") || strings.equal_fold(t, "ssize_t") || strings.equal_fold(t, "intptr_t") {
		return .ISize, true
	}
	if strings.equal_fold(t, "usize") || strings.equal_fold(t, "size_t") || strings.equal_fold(t, "uintptr_t") {
		return .USize, true
	}
	if strings.equal_fold(t, "f32") || strings.equal_fold(t, "float") {
		return .F32, true
	}
	if strings.equal_fold(t, "f64") || strings.equal_fold(t, "double") {
		return .F64, true
	}
	if strings.equal_fold(t, "ptr") || strings.equal_fold(t, "pointer") || strings.equal_fold(t, "cptr") || strings.equal_fold(t, "void*") || strings.equal_fold(t, "rawptr") {
		return .Ptr, true
	}
	if strings.equal_fold(t, "cstring") || strings.equal_fold(t, "char*") || strings.equal_fold(t, "const char*") || strings.equal_fold(t, "str") || strings.equal_fold(t, "string") {
		return .CString, true
	}
	return .Void, false
}

is_fp_ctype :: #force_inline proc(t: FfiCType) -> bool {
	return t == .F32 || t == .F64
}

extract_c_string_from_ptr :: proc(p: rawptr, alloc: mem.Allocator) -> string {
	if p == nil {
		return ""
	}
	bytes_ptr := ([^]u8)(p)
	n := 0
	for bytes_ptr[n] != 0 {
		n += 1
	}
	if n == 0 {
		return ""
	}
	return strings.clone(string(bytes_ptr[:n]), alloc)
}

alloc_raw_cstring :: proc(s: string) -> rawptr {
	buf := libc.calloc(1, uint(len(s) + 1))
	if buf == nil {
		return nil
	}
	if len(s) > 0 {
		mem.copy(buf, raw_data(s), len(s))
	}
	return buf
}

// ============================================================================
// Pure-Odin Cross-Platform C-ABI Call Trampoline
// ============================================================================

marshal_gp_arg :: proc(
	vm: ^VM,
	pt: FfiCType,
	arg: types.Data,
	temp_cstrings: ^[dynamic]rawptr,
	allocator: mem.Allocator,
) -> (val: uintptr, err_msg: string, ok: bool) {
	#partial switch pt {
	case .Bool:
		if arg.kind == bool {
			return uintptr(1 if arg.value.(bool) else 0), "", true
		}
		if arg.kind == i64 {
			return uintptr(1 if arg.value.(i64) != 0 else 0), "", true
		}
		return 0, "Expected Boolean for C 'bool' argument", false

	case .I8:
		if arg.kind == rune {
			return transmute(uintptr)i64(i8(arg.value.(rune))), "", true
		}
		if arg.kind != i64 do return 0, "Expected Int/Char for C 'i8' argument", false
		return transmute(uintptr)i64(i8(arg.value.(i64))), "", true

	case .U8:
		if arg.kind == rune {
			return uintptr(u8(arg.value.(rune))), "", true
		}
		if arg.kind != i64 do return 0, "Expected Int/Char for C 'u8' argument", false
		return uintptr(u8(arg.value.(i64))), "", true

	case .I16:
		if arg.kind != i64 do return 0, "Expected Int for C 'i16' argument", false
		return transmute(uintptr)i64(i16(arg.value.(i64))), "", true

	case .U16:
		if arg.kind != i64 do return 0, "Expected Int for C 'u16' argument", false
		return uintptr(u16(arg.value.(i64))), "", true

	case .I32:
		if arg.kind != i64 do return 0, "Expected Int for C 'i32' argument", false
		return transmute(uintptr)i64(i32(arg.value.(i64))), "", true

	case .U32:
		if arg.kind != i64 do return 0, "Expected Int for C 'u32' argument", false
		return uintptr(u32(arg.value.(i64))), "", true

	case .I64, .ISize:
		if arg.kind != i64 do return 0, "Expected Int/Long for C 64-bit integer argument", false
		return transmute(uintptr)arg.value.(i64), "", true

	case .U64, .USize:
		if arg.kind != i64 do return 0, "Expected Int/ULong for C unsigned integer argument", false
		return uintptr(transmute(u64)arg.value.(i64)), "", true

	case .Ptr:
		if arg.value == nil {
			return 0, "", true
		}
		if arg.kind == i64 {
			return uintptr(transmute(u64)arg.value.(i64)), "", true
		}
		if arg.kind == types.ref {
			obj := heap_at(vm, i64(arg.value.(types.ref)))
			if fh, is_fh := obj.(^heap.FfiHandle); is_fh && (fh.kind == .CPtr || fh.kind == .FfiFn) {
				return fh.addr, "", true
			}
			if bobj, is_b := obj.(^heap.Bytes); is_b {
				if len(bobj^) == 0 {
					return 0, "", true
				}
				return uintptr(raw_data(bobj^)), "", true
			}
		}
		return 0, "Expected CPtr, Bytes, or null/0 for C 'ptr' argument", false

	case .CString:
		if arg.value == nil {
			return 0, "", true
		}
		if arg.kind == string {
			s := utils.to_string(arg.value)
			cptr := alloc_raw_cstring(s)
			append(temp_cstrings, cptr)
			return uintptr(cptr), "", true
		}
		if arg.kind == types.ref {
			if fh, is_fh := heap_at(vm, i64(arg.value.(types.ref))).(^heap.FfiHandle); is_fh && fh.kind == .CPtr {
				return fh.addr, "", true
			}
		}
		return 0, fmt.aprintf("Expected String or CPtr for C 'cstring' argument", allocator = allocator), false
	}
	return 0, "Unsupported GP FFI parameter type", false
}

marshal_fp_arg :: proc(arg: types.Data) -> (f64, bool) {
	if arg.kind == f64 {
		return arg.value.(f64), true
	}
	if arg.kind == i64 {
		return f64(arg.value.(i64)), true
	}
	return 0.0, false
}

unmarshal_gp_ret :: proc(vm: ^VM, rt: FfiCType, raw: uintptr, allocator: mem.Allocator) -> types.Data {
	#partial switch rt {
	case .Void:
		return types.data(nil, nil)
	case .Bool:
		return types.data((raw & 0xFF) != 0, nil)
	case .I8:
		return types.data(i64(i8(u8(raw & 0xFF))), nil)
	case .U8:
		return types.data(i64(u8(raw & 0xFF)), nil)
	case .I16:
		return types.data(i64(i16(u16(raw & 0xFFFF))), nil)
	case .U16:
		return types.data(i64(u16(raw & 0xFFFF)), nil)
	case .I32:
		return types.data(i64(i32(u32(raw & 0xFFFF_FFFF))), nil)
	case .U32:
		return types.data(i64(u32(raw & 0xFFFF_FFFF)), nil)
	case .I64, .ISize:
		return types.data(transmute(i64)u64(raw), nil)
	case .U64, .USize:
		return types.data(transmute(i64)u64(raw), nil)
	case .Ptr:
		return alloc_cptr_data(vm, raw)
	case .CString:
		return types.Data{kind = string, value = extract_c_string_from_ptr(rawptr(raw), allocator)}
	}
	return types.data(nil, nil)
}

call_gp_only :: proc(addr: rawptr, n: int, g: [8]uintptr, ret: FfiCType) -> (gp_res: uintptr, f64_res: f64, ok: bool) {
	if ret == .Void {
		switch n {
		case 0: ((proc "c" ())(addr))()
		case 1: ((proc "c" (uintptr))(addr))(g[0])
		case 2: ((proc "c" (uintptr, uintptr))(addr))(g[0], g[1])
		case 3: ((proc "c" (uintptr, uintptr, uintptr))(addr))(g[0], g[1], g[2])
		case 4: ((proc "c" (uintptr, uintptr, uintptr, uintptr))(addr))(g[0], g[1], g[2], g[3])
		case 5: ((proc "c" (uintptr, uintptr, uintptr, uintptr, uintptr))(addr))(g[0], g[1], g[2], g[3], g[4])
		case 6: ((proc "c" (uintptr, uintptr, uintptr, uintptr, uintptr, uintptr))(addr))(g[0], g[1], g[2], g[3], g[4], g[5])
		case 7: ((proc "c" (uintptr, uintptr, uintptr, uintptr, uintptr, uintptr, uintptr))(addr))(g[0], g[1], g[2], g[3], g[4], g[5], g[6])
		case 8: ((proc "c" (uintptr, uintptr, uintptr, uintptr, uintptr, uintptr, uintptr, uintptr))(addr))(g[0], g[1], g[2], g[3], g[4], g[5], g[6], g[7])
		case: return 0, 0, false
		}
		return 0, 0, true
	}
	if ret == .F64 {
		r: f64
		switch n {
		case 0: r = ((proc "c" () -> f64)(addr))()
		case 1: r = ((proc "c" (uintptr) -> f64)(addr))(g[0])
		case 2: r = ((proc "c" (uintptr, uintptr) -> f64)(addr))(g[0], g[1])
		case 3: r = ((proc "c" (uintptr, uintptr, uintptr) -> f64)(addr))(g[0], g[1], g[2])
		case 4: r = ((proc "c" (uintptr, uintptr, uintptr, uintptr) -> f64)(addr))(g[0], g[1], g[2], g[3])
		case: return 0, 0, false
		}
		return 0, r, true
	}
	if ret == .F32 {
		r: f32
		switch n {
		case 0: r = ((proc "c" () -> f32)(addr))()
		case 1: r = ((proc "c" (uintptr) -> f32)(addr))(g[0])
		case 2: r = ((proc "c" (uintptr, uintptr) -> f32)(addr))(g[0], g[1])
		case 3: r = ((proc "c" (uintptr, uintptr, uintptr) -> f32)(addr))(g[0], g[1], g[2])
		case 4: r = ((proc "c" (uintptr, uintptr, uintptr, uintptr) -> f32)(addr))(g[0], g[1], g[2], g[3])
		case: return 0, 0, false
		}
		return 0, f64(r), true
	}
	// GP return
	r: uintptr
	switch n {
	case 0: r = ((proc "c" () -> uintptr)(addr))()
	case 1: r = ((proc "c" (uintptr) -> uintptr)(addr))(g[0])
	case 2: r = ((proc "c" (uintptr, uintptr) -> uintptr)(addr))(g[0], g[1])
	case 3: r = ((proc "c" (uintptr, uintptr, uintptr) -> uintptr)(addr))(g[0], g[1], g[2])
	case 4: r = ((proc "c" (uintptr, uintptr, uintptr, uintptr) -> uintptr)(addr))(g[0], g[1], g[2], g[3])
	case 5: r = ((proc "c" (uintptr, uintptr, uintptr, uintptr, uintptr) -> uintptr)(addr))(g[0], g[1], g[2], g[3], g[4])
	case 6: r = ((proc "c" (uintptr, uintptr, uintptr, uintptr, uintptr, uintptr) -> uintptr)(addr))(g[0], g[1], g[2], g[3], g[4], g[5])
	case 7: r = ((proc "c" (uintptr, uintptr, uintptr, uintptr, uintptr, uintptr, uintptr) -> uintptr)(addr))(g[0], g[1], g[2], g[3], g[4], g[5], g[6])
	case 8: r = ((proc "c" (uintptr, uintptr, uintptr, uintptr, uintptr, uintptr, uintptr, uintptr) -> uintptr)(addr))(g[0], g[1], g[2], g[3], g[4], g[5], g[6], g[7])
	case: return 0, 0, false
	}
	return r, 0, true
}

call_mixed_f64 :: proc(addr: rawptr, n: int, fp_mask: u32, g: [8]uintptr, f: [8]f64, ret: FfiCType) -> (gp_res: uintptr, f64_res: f64, ok: bool) {
	// `fp_mask` bit `i` == 1 iff parameter `i` is `f64` (0 iff GP `uintptr`).
	if ret == .F64 {
		switch n {
		case 1:
			if fp_mask == 0b1 do return 0, ((proc "c" (f64) -> f64)(addr))(f[0]), true
		case 2:
			switch fp_mask {
			case 0b01: return 0, ((proc "c" (f64, uintptr) -> f64)(addr))(f[0], g[1]), true
			case 0b10: return 0, ((proc "c" (uintptr, f64) -> f64)(addr))(g[0], f[1]), true
			case 0b11: return 0, ((proc "c" (f64, f64) -> f64)(addr))(f[0], f[1]), true
			}
		case 3:
			switch fp_mask {
			case 0b001: return 0, ((proc "c" (f64, uintptr, uintptr) -> f64)(addr))(f[0], g[1], g[2]), true
			case 0b010: return 0, ((proc "c" (uintptr, f64, uintptr) -> f64)(addr))(g[0], f[1], g[2]), true
			case 0b011: return 0, ((proc "c" (f64, f64, uintptr) -> f64)(addr))(f[0], f[1], g[2]), true
			case 0b100: return 0, ((proc "c" (uintptr, uintptr, f64) -> f64)(addr))(g[0], g[1], f[2]), true
			case 0b101: return 0, ((proc "c" (f64, uintptr, f64) -> f64)(addr))(f[0], g[1], f[2]), true
			case 0b110: return 0, ((proc "c" (uintptr, f64, f64) -> f64)(addr))(g[0], f[1], f[2]), true
			case 0b111: return 0, ((proc "c" (f64, f64, f64) -> f64)(addr))(f[0], f[1], f[2]), true
			}
		case 4:
			switch fp_mask {
			case 0b1111: return 0, ((proc "c" (f64, f64, f64, f64) -> f64)(addr))(f[0], f[1], f[2], f[3]), true
			case 0b1110: return 0, ((proc "c" (uintptr, f64, f64, f64) -> f64)(addr))(g[0], f[1], f[2], f[3]), true
			case 0b1100: return 0, ((proc "c" (uintptr, uintptr, f64, f64) -> f64)(addr))(g[0], g[1], f[2], f[3]), true
			case 0b1000: return 0, ((proc "c" (uintptr, uintptr, uintptr, f64) -> f64)(addr))(g[0], g[1], g[2], f[3]), true
			case 0b0111: return 0, ((proc "c" (f64, f64, f64, uintptr) -> f64)(addr))(f[0], f[1], f[2], g[3]), true
			}
		}
		return 0, 0, false
	}
	if ret == .Void {
		switch n {
		case 1:
			if fp_mask == 0b1 { ((proc "c" (f64))(addr))(f[0]); return 0, 0, true }
		case 2:
			switch fp_mask {
			case 0b01: ((proc "c" (f64, uintptr))(addr))(f[0], g[1]); return 0, 0, true
			case 0b10: ((proc "c" (uintptr, f64))(addr))(g[0], f[1]); return 0, 0, true
			case 0b11: ((proc "c" (f64, f64))(addr))(f[0], f[1]); return 0, 0, true
			}
		case 3:
			switch fp_mask {
			case 0b110: ((proc "c" (uintptr, f64, f64))(addr))(g[0], f[1], f[2]); return 0, 0, true
			case 0b111: ((proc "c" (f64, f64, f64))(addr))(f[0], f[1], f[2]); return 0, 0, true
			}
		case 4:
			switch fp_mask {
			case 0b1110: ((proc "c" (uintptr, f64, f64, f64))(addr))(g[0], f[1], f[2], f[3]); return 0, 0, true
			case 0b1111: ((proc "c" (f64, f64, f64, f64))(addr))(f[0], f[1], f[2], f[3]); return 0, 0, true
			}
		}
		return 0, 0, false
	}
	if ret != .F32 {
		switch n {
		case 1:
			if fp_mask == 0b1 do return ((proc "c" (f64) -> uintptr)(addr))(f[0]), 0, true
		case 2:
			switch fp_mask {
			case 0b01: return ((proc "c" (f64, uintptr) -> uintptr)(addr))(f[0], g[1]), 0, true
			case 0b10: return ((proc "c" (uintptr, f64) -> uintptr)(addr))(g[0], f[1]), 0, true
			case 0b11: return ((proc "c" (f64, f64) -> uintptr)(addr))(f[0], f[1]), 0, true
			}
		case 3:
			switch fp_mask {
			case 0b110: return ((proc "c" (uintptr, f64, f64) -> uintptr)(addr))(g[0], f[1], f[2]), 0, true
			case 0b111: return ((proc "c" (f64, f64, f64) -> uintptr)(addr))(f[0], f[1], f[2]), 0, true
			case 0b100: return ((proc "c" (uintptr, uintptr, f64) -> uintptr)(addr))(g[0], g[1], f[2]), 0, true
			}
		}
	}
	return 0, 0, false
}

call_f32_sigs :: proc(addr: rawptr, params: []FfiCType, g: [8]uintptr, f: [8]f64, ret: FfiCType) -> (gp_res: uintptr, f64_res: f64, ok: bool) {
	n := len(params)
	if n == 1 && params[0] == .F32 {
		if ret == .F32 do return 0, f64(((proc "c" (f32) -> f32)(addr))(f32(f[0]))), true
		if ret == .Void { ((proc "c" (f32))(addr))(f32(f[0])); return 0, 0, true }
		if !is_fp_ctype(ret) do return ((proc "c" (f32) -> uintptr)(addr))(f32(f[0])), 0, true
	}
	if n == 2 && params[0] == .F32 && params[1] == .F32 {
		if ret == .F32 do return 0, f64(((proc "c" (f32, f32) -> f32)(addr))(f32(f[0]), f32(f[1]))), true
		if ret == .Void { ((proc "c" (f32, f32))(addr))(f32(f[0]), f32(f[1])); return 0, 0, true }
	}
	if n == 2 && !is_fp_ctype(params[0]) && params[1] == .F32 {
		if ret == .Void { ((proc "c" (uintptr, f32))(addr))(g[0], f32(f[1])); return 0, 0, true }
		if ret == .F32 do return 0, f64(((proc "c" (uintptr, f32) -> f32)(addr))(g[0], f32(f[1]))), true
	}
	if n == 3 && params[0] == .F32 && params[1] == .F32 && params[2] == .F32 && ret == .F32 {
		return 0, f64(((proc "c" (f32, f32, f32) -> f32)(addr))(f32(f[0]), f32(f[1]), f32(f[2]))), true
	}
	return 0, 0, false
}

invoke_c_abi_function :: proc(
	vm: ^VM,
	addr: rawptr,
	params: []FfiCType,
	ret: FfiCType,
	args: []types.Data,
	allocator: mem.Allocator,
) -> (res: types.Data, err_msg: string, ok: bool) {
	if addr == nil {
		return {}, "Cannot invoke null C function pointer", false
	}
	if len(args) != len(params) {
		return {}, fmt.aprintf("FFI arity mismatch: expected %d argument(s), got %d", len(params), len(args), allocator = allocator), false
	}
	if len(params) > 8 {
		return {}, fmt.aprintf("FFI supports at most 8 parameters (got %d)", len(params), allocator = allocator), false
	}

	temp_cstrings := make([dynamic]rawptr, 0, 4, allocator)
	defer {
		for cp in temp_cstrings {
			if cp != nil do libc.free(cp)
		}
	}

	g: [8]uintptr
	f: [8]f64
	fp_mask: u32 = 0
	has_f32 := false

	for pt, i in params {
		if is_fp_ctype(pt) {
			fv, fok := marshal_fp_arg(args[i])
			if !fok {
				return {}, fmt.aprintf("Argument %d: expected Double/Float/Int for floating-point C parameter", i + 1, allocator = allocator), false
			}
			f[i] = fv
			fp_mask |= (u32(1) << uint(i))
			if pt == .F32 do has_f32 = true
		} else {
			gv, gerr, gok := marshal_gp_arg(vm, pt, args[i], &temp_cstrings, allocator)
			if !gok {
				return {}, fmt.aprintf("Argument %d: %s", i + 1, gerr, allocator = allocator), false
			}
			g[i] = gv
		}
	}

	gp_out: uintptr
	f64_out: f64
	dispatched := false

	if fp_mask == 0 {
		gp_out, f64_out, dispatched = call_gp_only(addr, len(params), g, ret)
	} else if has_f32 {
		gp_out, f64_out, dispatched = call_f32_sigs(addr, params, g, f, ret)
	} else {
		gp_out, f64_out, dispatched = call_mixed_f64(addr, len(params), fp_mask, g, f, ret)
	}

	if !dispatched {
		return {}, "Unsupported C FFI parameter/return register combination", false
	}

	if ret == .F64 || ret == .F32 {
		return types.data(f64_out, nil), "", true
	}
	return unmarshal_gp_ret(vm, ret, gp_out, allocator), "", true
}

// ============================================================================
// `Ffi#Module` Dispatch (`Ffi.open`, `Ffi.libc`, `Ffi.libm`, `Ffi.alloc`, ...)
// ============================================================================

open_first_available_dynlib :: proc(vm: ^VM, candidates: []string, fallback_label: string, allocator: mem.Allocator) -> types.Data {
	last_err := ""
	for cand in candidates {
		if lib, ok := dynlib.load_library(cand); ok {
			return alloc_ok_variant(vm, alloc_dynlib_data(vm, lib, cand))
		}
		last_err = dynlib.last_error()
	}
	msg := fmt.aprintf("Failed to open %s: %s", fallback_label, last_err if last_err != "" else "library not found", allocator = allocator)
	return ffi_io_err(vm, "NotFound", msg, allocator)
}

handle_ffi_module_get_member :: proc(vm: ^VM, member: string, allocator: mem.Allocator) -> bool {
	if member == "toString" {
		push(vm, types.Data{kind = string, value = "Ffi"})
		return false
	}
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}

	switch member {
	case "nullPtr", "null":
		push(vm, alloc_cptr_data(vm, 0))
		return false
	case "sizeofPtr":
		push(vm, types.data(i64(size_of(rawptr)), nil))
		return false
	case "ext":
		push(vm, types.Data{kind = string, value = strings.clone(dynlib.LIBRARY_FILE_EXTENSION, allocator)})
		return false
	case "libc":
		when ODIN_OS == .Darwin {
			cands := []string{"libSystem.B.dylib", "/usr/lib/libSystem.B.dylib"}
		} else when ODIN_OS == .Windows {
			cands := []string{"ucrtbase.dll", "msvcrt.dll"}
		} else {
			cands := []string{"libc.so.6", "libc.so", "libc.musl-x86_64.so.1", "libc.musl-aarch64.so.1"}
		}
		push(vm, open_first_available_dynlib(vm, cands, "libc", allocator))
		return false
	case "libm":
		when ODIN_OS == .Darwin {
			cands := []string{"libSystem.B.dylib", "/usr/lib/libSystem.B.dylib"}
		} else when ODIN_OS == .Windows {
			cands := []string{"ucrtbase.dll", "msvcrt.dll"}
		} else {
			cands := []string{"libm.so.6", "libm.so", "libc.so.6"}
		}
		push(vm, open_first_available_dynlib(vm, cands, "libm", allocator))
		return false
	}

	assert_msg(false, fmt.aprintf("Unknown Ffi member '%s'", member, allocator = allocator), vm, allocator)
	return false
}

handle_cptr_module_get_member :: proc(vm: ^VM, member: string, allocator: mem.Allocator) -> bool {
	switch member {
	case "toString":
		push(vm, types.Data{kind = string, value = "CPtr"})
		return false
	case "nullPtr", "null", "zero", "apply", "of":
		if comptime_abort(vm, "CPtr cannot be constructed at comptime") do return false
		push(vm, alloc_cptr_data(vm, 0))
		return false
	}
	assert_msg(false, fmt.aprintf("Unknown CPtr member '%s'", member, allocator = allocator), vm, allocator)
	return false
}

handle_cptr_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if comptime_abort(vm, "CPtr cannot be constructed at comptime") {
		return false
	}
	if arity == 0 {
		return handle_cptr_module_get_member(vm, method_name, allocator)
	}
	if arity == 1 && (method_name == "apply" || method_name == "of" || method_name == "fromAddress") {
		addr := uintptr(transmute(u64)utils.to_int(args[0].value))
		push(vm, alloc_cptr_data(vm, addr))
		return false
	}
	assert_msg(false, fmt.aprintf("Unknown CPtr method '%s' with %d argument(s)", method_name, arity, allocator = allocator), vm, allocator)
	return false
}

handle_ffi_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}

	if arity == 0 {
		return handle_ffi_module_get_member(vm, method_name, allocator)
	}

	if arity == 1 {
		switch method_name {
		case "open":
			path := utils.to_string(args[0].value)
			lib, ok := dynlib.load_library(path)
			if !ok {
				derr := dynlib.last_error()
				msg := fmt.aprintf("Failed to load dynamic library '%s': %s", path, derr if derr != "" else "open failed", allocator = allocator)
				push(vm, ffi_io_err(vm, "NotFound", msg, allocator))
				return false
			}
			push(vm, alloc_ok_variant(vm, alloc_dynlib_data(vm, lib, path)))
			return false

		case "fromAddress":
			addr := uintptr(transmute(u64)utils.to_int(args[0].value))
			push(vm, alloc_cptr_data(vm, addr))
			return false

		case "alloc":
			sz := utils.to_int(args[0].value)
			assert_msg(sz >= 0, "Ffi.alloc size must be non-negative", vm, allocator)
			raw := libc.calloc(1, uint(max(sz, 1)))
			push(vm, alloc_cptr_data(vm, uintptr(raw)))
			return false

		case "free":
			if args[0].kind == types.ref {
				if fh, is_fh := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.FfiHandle); is_fh && fh.kind == .CPtr {
					if fh.addr != 0 {
						libc.free(rawptr(fh.addr))
						fh.addr = 0
					}
					push(vm, types.data(nil, nil))
					return false
				}
			}
			assert_msg(false, "Ffi.free expects a CPtr", vm, allocator)

		case "cString":
			s := utils.to_string(args[0].value)
			raw := alloc_raw_cstring(s)
			push(vm, alloc_cptr_data(vm, uintptr(raw)))
			return false
		}
	}

	if arity == 2 {
		switch method_name {
		case "withBuffer":
			sz := utils.to_int(args[0].value)
			assert_msg(sz >= 0, "Ffi.withBuffer size must be non-negative", vm, allocator)
			raw := libc.calloc(1, uint(max(sz, 1)))
			cptr_data := alloc_cptr_data(vm, uintptr(raw))
			fh := heap_at(vm, i64(cptr_data.value.(types.ref))).(^heap.FfiHandle)
			call_arg := [1]types.Data{cptr_data}
			res, ok_c := eval_callable_sync(vm, args[1], call_arg[:], allocator)
			if fh.addr != 0 {
				libc.free(rawptr(fh.addr))
				fh.addr = 0
			}
			if !ok_c do return false
			push(vm, res)
			return false

		case "withCString":
			s := utils.to_string(args[0].value)
			raw := alloc_raw_cstring(s)
			cptr_data := alloc_cptr_data(vm, uintptr(raw))
			fh := heap_at(vm, i64(cptr_data.value.(types.ref))).(^heap.FfiHandle)
			call_arg := [1]types.Data{cptr_data}
			res, ok_c := eval_callable_sync(vm, args[1], call_arg[:], allocator)
			if fh.addr != 0 {
				libc.free(rawptr(fh.addr))
				fh.addr = 0
			}
			if !ok_c do return false
			push(vm, res)
			return false
		}
	}

	if arity == 3 && method_name == "memcpy" {
		assert_msg(args[0].kind == types.ref && args[1].kind == types.ref, "Ffi.memcpy expects (dst: CPtr, src: CPtr, len: Int)", vm, allocator)
		dst_h, ok_d := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.FfiHandle)
		src_h, ok_s := heap_at(vm, i64(args[1].value.(types.ref))).(^heap.FfiHandle)
		n := utils.to_int(args[2].value)
		assert_msg(ok_d && ok_s && dst_h.kind == .CPtr && src_h.kind == .CPtr && n >= 0, "Ffi.memcpy invalid arguments", vm, allocator)
		if n > 0 {
			assert_msg(dst_h.addr != 0 && src_h.addr != 0, "Ffi.memcpy cannot dereference null CPtr", vm, allocator)
			mem.copy(rawptr(dst_h.addr), rawptr(src_h.addr), int(n))
		}
		push(vm, types.data(nil, nil))
		return false
	}

	assert_msg(false, fmt.aprintf("Unknown Ffi method '%s' with %d argument(s)", method_name, arity, allocator = allocator), vm, allocator)
	return false
}

// ============================================================================
// `DynLib`, `FfiFn`, and `CPtr` Instance Properties & Methods
// ============================================================================

parse_param_types_list :: proc(vm: ^VM, list_data: types.Data, allocator: mem.Allocator) -> ([]FfiCType, string, bool) {
	if list_data.kind != types.ref {
		return nil, "Expected List[String] of C parameter types", false
	}
	obj := heap_at(vm, i64(list_data.value.(types.ref)))
	elems: []types.Data
	#partial switch x in obj {
	case ^heap.List:
		elems = x.elems
	case ^heap.Array:
		elems = x[:]
	case ^heap.ArrayBuffer:
		elems = x.elems[:]
	case:
		return nil, "Expected List[String] of C parameter types", false
	}
	out := make([]FfiCType, len(elems), allocator)
	for el, idx in elems {
		tname := utils.to_string(el.value)
		ct, ok := parse_ffi_ctype(tname, false)
		if !ok {
			return nil, fmt.aprintf("Unknown C FFI parameter type '%s' at index %d", tname, idx, allocator = allocator), false
		}
		out[idx] = ct
	}
	return out, "", true
}

extract_seq_args :: proc(vm: ^VM, seq_data: types.Data) -> ([]types.Data, bool) {
	if seq_data.kind != types.ref do return nil, false
	obj := heap_at(vm, i64(seq_data.value.(types.ref)))
	#partial switch x in obj {
	case ^heap.List:        return x.elems, true
	case ^heap.Array:       return x[:], true
	case ^heap.ArrayBuffer: return x.elems[:], true
	}
	return nil, false
}

eval_ffi_handle_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	h: ^heap.FfiHandle,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	_ = receiver
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return {}, true
	}

	if member == "toString" {
		b := strings.builder_make(allocator)
		if h.format_fn != nil {
			h.format_fn(h, &b)
		}
		return types.Data{kind = string, value = strings.to_string(b)}, true
	}

	switch h.kind {
	case .DynLib:
		s := (^SharedDynLib)(h.ptr)
		switch member {
		case "path":
			return types.Data{kind = string, value = strings.clone(s.path if s != nil else "", allocator)}, true
		case "isClosed":
			return types.data(s == nil || s.closed, nil), true
		case "close":
			if s != nil && !s.closed {
				_ = dynlib.unload_library(s.lib)
				s.closed = true
			}
			return types.data(nil, nil), true
		}

	case .FfiFn:
		fn := (^BoundFfiFn)(h.ptr)
		switch member {
		case "name":
			return types.Data{kind = string, value = strings.clone(fn.sym_name if fn != nil else "", allocator)}, true
		case "returnType":
			return types.Data{kind = string, value = strings.clone(fn.ret_label if fn != nil else "void", allocator)}, true
		case "arity":
			return types.data(i64(len(fn.params) if fn != nil else 0), nil), true
		case "address":
			return alloc_cptr_data(vm, h.addr), true
		}

	case .CPtr:
		switch member {
		case "address":
			return types.data(transmute(i64)u64(h.addr), nil), true
		case "isNull":
			return types.data(h.addr == 0, nil), true
		case "nonNull":
			return types.data(h.addr != 0, nil), true
		case "readI8", "readU8", "readI16", "readU16", "readI32", "readU32",
		     "readI64", "readU64", "readF32", "readF64", "readPtr", "readCString":
			return eval_cptr_read(vm, h, member, 0, allocator), true
		}
	}
	return {}, false
}

eval_cptr_read :: proc(vm: ^VM, h: ^heap.FfiHandle, method: string, off: i64, allocator: mem.Allocator) -> types.Data {
	assert_msg(h.addr != 0, fmt.aprintf("Null CPtr dereference in CPtr.%s", method, allocator = allocator), vm, allocator)
	p := rawptr(uintptr(i64(h.addr) + off))
	switch method {
	case "readI8":
		v: i8
		mem.copy(&v, p, 1)
		return types.data(i64(v), nil)
	case "readU8":
		v: u8
		mem.copy(&v, p, 1)
		return types.data(i64(v), nil)
	case "readI16":
		v: i16
		mem.copy(&v, p, 2)
		return types.data(i64(v), nil)
	case "readU16":
		v: u16
		mem.copy(&v, p, 2)
		return types.data(i64(v), nil)
	case "readI32":
		v: i32
		mem.copy(&v, p, 4)
		return types.data(i64(v), nil)
	case "readU32":
		v: u32
		mem.copy(&v, p, 4)
		return types.data(i64(v), nil)
	case "readI64":
		v: i64
		mem.copy(&v, p, 8)
		return types.data(v, nil)
	case "readU64":
		v: u64
		mem.copy(&v, p, 8)
		return types.data(transmute(i64)v, nil)
	case "readF32":
		v: f32
		mem.copy(&v, p, 4)
		return types.data(f64(v), nil)
	case "readF64":
		v: f64
		mem.copy(&v, p, 8)
		return types.data(v, nil)
	case "readPtr":
		v: uintptr
		mem.copy(&v, p, size_of(uintptr))
		return alloc_cptr_data(vm, v)
	case "readCString":
		return types.Data{kind = string, value = extract_c_string_from_ptr(p, allocator)}
	}
	return types.data(nil, nil)
}

exec_cptr_write :: proc(vm: ^VM, h: ^heap.FfiHandle, method: string, off: i64, val: types.Data, allocator: mem.Allocator) {
	assert_msg(h.addr != 0, fmt.aprintf("Null CPtr dereference in CPtr.%s", method, allocator = allocator), vm, allocator)
	p := rawptr(uintptr(i64(h.addr) + off))
	switch method {
	case "writeI8", "writeU8":
		v := u8(utils.to_int(val.value) & 0xFF)
		mem.copy(p, &v, 1)
	case "writeI16", "writeU16":
		v := u16(utils.to_int(val.value) & 0xFFFF)
		mem.copy(p, &v, 2)
	case "writeI32", "writeU32":
		v := u32(utils.to_int(val.value) & 0xFFFF_FFFF)
		mem.copy(p, &v, 4)
	case "writeI64", "writeU64":
		v := utils.to_int(val.value)
		mem.copy(p, &v, 8)
	case "writeF32":
		fv, fok := marshal_fp_arg(val)
		assert_msg(fok, "CPtr.writeF32 expects Double/Float/Int", vm, allocator)
		v := f32(fv)
		mem.copy(p, &v, 4)
	case "writeF64":
		fv, fok := marshal_fp_arg(val)
		assert_msg(fok, "CPtr.writeF64 expects Double/Float/Int", vm, allocator)
		mem.copy(p, &fv, 8)
	case "writePtr":
		v: uintptr = 0
		if val.kind == i64 {
			v = uintptr(transmute(u64)val.value.(i64))
		} else if val.kind == types.ref {
			if fh, is_fh := heap_at(vm, i64(val.value.(types.ref))).(^heap.FfiHandle); is_fh {
				v = fh.addr
			}
		}
		mem.copy(p, &v, size_of(uintptr))
	case "writeBytes":
		assert_msg(val.kind == types.ref, "CPtr.writeBytes expects Bytes", vm, allocator)
		bobj, is_b := heap_at(vm, i64(val.value.(types.ref))).(^heap.Bytes)
		assert_msg(is_b, "CPtr.writeBytes expects Bytes", vm, allocator)
		if len(bobj^) > 0 {
			mem.copy(p, raw_data(bobj^), len(bobj^))
		}
	case "writeCString":
		s := utils.to_string(val.value)
		if len(s) > 0 {
			mem.copy(p, raw_data(s), len(s))
		}
		nul: u8 = 0
		mem.copy(rawptr(uintptr(p) + uintptr(len(s))), &nul, 1)
	}
}

invoke_bound_ffi_fn :: proc(vm: ^VM, h: ^heap.FfiHandle, args: []types.Data, allocator: mem.Allocator) -> types.Data {
	fn := (^BoundFfiFn)(h.ptr)
	if fn == nil || fn.owner == nil || fn.owner.closed {
		return ffi_str_err(vm, "Cannot invoke FfiFn: parent DynLib has been closed", allocator)
	}
	res, err_msg, ok := invoke_c_abi_function(vm, fn.addr, fn.params, fn.ret, args, allocator)
	if !ok {
		return ffi_str_err(vm, err_msg, allocator)
	}
	return alloc_ok_variant(vm, res)
}

handle_ffi_handle_call_value :: proc(vm: ^VM, h: ^heap.FfiHandle, arity: int, allocator: mem.Allocator) -> bool {
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)
	if h.kind != .FfiFn {
		assert_msg(false, fmt.aprintf("%v is not directly callable", h.kind, allocator = allocator), vm, allocator)
		return false
	}
	push(vm, invoke_bound_ffi_fn(vm, h, args, allocator))
	return false
}

handle_ffi_handle_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	h: ^heap.FfiHandle,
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

	if arity == 0 && method_name != "call" && method_name != "apply" {
		if pval, pok := eval_ffi_handle_property(vm, receiver, h, method_name, allocator); pok {
			push(vm, pval)
			return false
		}
	}

	switch h.kind {
	case .DynLib:
		s := (^SharedDynLib)(h.ptr)
		if arity == 1 && method_name == "symbol" {
			sym := utils.to_string(args[0].value)
			if s == nil || s.closed {
				push(vm, ffi_io_err(vm, "InvalidInput", "DynLib is closed", allocator))
				return false
			}
			addr, ok := dynlib.symbol_address(s.lib, sym)
			if !ok || addr == nil {
				derr := dynlib.last_error()
				msg := fmt.aprintf("Symbol '%s' not found in '%s': %s", sym, s.path, derr if derr != "" else "dlsym failed", allocator = allocator)
				push(vm, ffi_io_err(vm, "NotFound", msg, allocator))
				return false
			}
			push(vm, alloc_ok_variant(vm, alloc_cptr_data(vm, uintptr(addr))))
			return false
		}

		if arity == 3 && method_name == "bind" {
			sym := utils.to_string(args[0].value)
			ret_name := utils.to_string(args[2].value)
			if s == nil || s.closed {
				push(vm, ffi_str_err(vm, "DynLib is closed", allocator))
				return false
			}
			ptypes, perr, pok := parse_param_types_list(vm, args[1], allocator)
			if !pok {
				push(vm, ffi_str_err(vm, perr, allocator))
				return false
			}
			rtype, rok := parse_ffi_ctype(ret_name, true)
			if !rok {
				push(vm, ffi_str_err(vm, fmt.aprintf("Unknown C FFI return type '%s'", ret_name, allocator = allocator), allocator))
				return false
			}
			addr, ok := dynlib.symbol_address(s.lib, sym)
			if !ok || addr == nil {
				derr := dynlib.last_error()
				push(vm, ffi_str_err(vm, fmt.aprintf("Symbol '%s' not found in '%s': %s", sym, s.path, derr if derr != "" else "dlsym failed", allocator = allocator), allocator))
				return false
			}
			push(vm, alloc_ok_variant(vm, alloc_ffifn_data(vm, s, sym, ret_name, addr, ptypes, rtype)))
			return false
		}

		if arity == 4 && method_name == "call" {
			sym := utils.to_string(args[0].value)
			ret_name := utils.to_string(args[2].value)
			if s == nil || s.closed {
				push(vm, ffi_str_err(vm, "DynLib is closed", allocator))
				return false
			}
			ptypes, perr, pok := parse_param_types_list(vm, args[1], allocator)
			if !pok {
				push(vm, ffi_str_err(vm, perr, allocator))
				return false
			}
			rtype, rok := parse_ffi_ctype(ret_name, true)
			if !rok {
				push(vm, ffi_str_err(vm, fmt.aprintf("Unknown C FFI return type '%s'", ret_name, allocator = allocator), allocator))
				return false
			}
			call_args, aok := extract_seq_args(vm, args[3])
			if !aok {
				push(vm, ffi_str_err(vm, "DynLib.call expects List of arguments as 4th parameter", allocator))
				return false
			}
			addr, ok := dynlib.symbol_address(s.lib, sym)
			if !ok || addr == nil {
				derr := dynlib.last_error()
				push(vm, ffi_str_err(vm, fmt.aprintf("Symbol '%s' not found in '%s': %s", sym, s.path, derr if derr != "" else "dlsym failed", allocator = allocator), allocator))
				return false
			}
			res, ierr, iok := invoke_c_abi_function(vm, addr, ptypes, rtype, call_args, allocator)
			if !iok {
				push(vm, ffi_str_err(vm, ierr, allocator))
				return false
			}
			push(vm, alloc_ok_variant(vm, res))
			return false
		}

	case .FfiFn:
		if method_name == "call" || method_name == "apply" {
			push(vm, invoke_bound_ffi_fn(vm, h, args, allocator))
			return false
		}
		if arity == 1 && method_name == "callList" {
			call_args, aok := extract_seq_args(vm, args[0])
			if !aok {
				push(vm, ffi_str_err(vm, "FfiFn.callList expects a List of arguments", allocator))
				return false
			}
			push(vm, invoke_bound_ffi_fn(vm, h, call_args, allocator))
			return false
		}

	case .CPtr:
		if arity == 1 {
			switch method_name {
			case "offset":
				delta := utils.to_int(args[0].value)
				push(vm, alloc_cptr_data(vm, uintptr(i64(h.addr) + delta)))
				return false
			case "readI8", "readU8", "readI16", "readU16", "readI32", "readU32",
			     "readI64", "readU64", "readF32", "readF64", "readPtr", "readCString":
				off := utils.to_int(args[0].value)
				push(vm, eval_cptr_read(vm, h, method_name, off, allocator))
				return false
			case "readBytes":
				n := utils.to_int(args[0].value)
				assert_msg(n >= 0, "CPtr.readBytes length must be non-negative", vm, allocator)
				out := new(heap.Bytes)
				out^ = make(heap.Bytes, int(n))
				if n > 0 {
					assert_msg(h.addr != 0, "Null CPtr dereference in CPtr.readBytes", vm, allocator)
					mem.copy(raw_data(out^), rawptr(h.addr), int(n))
				}
				id := alloc_heap_obj(vm, out)
				push(vm, types.data(types.ref(id), nil))
				return false
			case "writeI8", "writeU8", "writeI16", "writeU16", "writeI32", "writeU32",
			     "writeI64", "writeU64", "writeF32", "writeF64", "writePtr", "writeBytes", "writeCString":
				exec_cptr_write(vm, h, method_name, 0, args[0], allocator)
				push(vm, types.data(nil, nil))
				return false
			}
		}
		if arity == 2 {
			switch method_name {
			case "readBytes":
				off := utils.to_int(args[0].value)
				n := utils.to_int(args[1].value)
				assert_msg(n >= 0, "CPtr.readBytes length must be non-negative", vm, allocator)
				out := new(heap.Bytes)
				out^ = make(heap.Bytes, int(n))
				if n > 0 {
					assert_msg(h.addr != 0, "Null CPtr dereference in CPtr.readBytes", vm, allocator)
					mem.copy(raw_data(out^), rawptr(uintptr(i64(h.addr) + off)), int(n))
				}
				id := alloc_heap_obj(vm, out)
				push(vm, types.data(types.ref(id), nil))
				return false
			case "writeI8", "writeU8", "writeI16", "writeU16", "writeI32", "writeU32",
			     "writeI64", "writeU64", "writeF32", "writeF64", "writePtr", "writeBytes", "writeCString":
				off := utils.to_int(args[0].value)
				exec_cptr_write(vm, h, method_name, off, args[1], allocator)
				push(vm, types.data(nil, nil))
				return false
			}
		}
	}

	assert_msg(false, fmt.aprintf("Unknown %v method '%s' with %d argument(s)", h.kind, method_name, arity, allocator = allocator), vm, allocator)
	return false
}
