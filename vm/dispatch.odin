package vm

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Centralized Built-in `#Module` Singleton Dispatch, Member & Method Routing
// ============================================================================

dispatch_builtin_module_call_value :: proc(
	vm: ^VM,
	tag: string,
	arity: int,
	allocator: mem.Allocator,
) -> (jumped: bool, handled: bool) {
	switch tag {
	case "Bytes#Module":
		return handle_bytes_module_invoke(vm, "of", arity, allocator), true
	case "List#Module", "Array#Module", "Map#Module", "MutableMap#Module", "Set#Module", "MutableSet#Module", "ArrayBuffer#Module":
		return handle_collection_module_invoke(vm, tag, "apply", arity, allocator), true
	case "Deque#Module", "PriorityQueue#Module":
		return handle_queues_module_invoke(vm, tag, "apply", arity, allocator), true
	case "Iterator#Module":
		return handle_iterator_module_invoke(vm, "apply", arity, allocator), true
	case "Ordering#Module":
		return handle_ordering_module_invoke(vm, "apply", arity, allocator), true
	case "File#Module":
		return handle_fs_module_invoke(vm, "open", arity, allocator), true
	case "CliSpec#Module":
		return handle_cli_module_invoke(vm, tag, "apply", arity, allocator), true
	case "CPtr#Module":
		return handle_cptr_module_invoke(vm, "apply", arity, allocator), true
	case "StringBuilder#Module":
		return handle_string_builder_module_invoke(vm, "apply", arity, allocator), true
	case "Regex#Module":
		return handle_regex_module_invoke(vm, "apply", arity, allocator), true
	case "DateTime#Module", "Duration#Module":
		return handle_time_or_datetime_invoke(vm, tag, "apply", arity, allocator), true
	case "ULong#Module":
		return handle_ulong_module_invoke(vm, "apply", arity, allocator), true
	case "Json#Module":
		return handle_json_module_invoke(vm, "from", arity, allocator), true
	case "Task#Module", "Future#Module":
		return handle_task_or_future_module_invoke(vm, tag, "apply", arity, allocator), true
	case "Channel#Module":
		return handle_channel_module_invoke(vm, "apply", arity, allocator), true
	case "Mutex#Module":
		return handle_mutex_module_invoke(vm, "apply", arity, allocator), true
	case "AtomicInt#Module":
		return handle_atomic_int_module_invoke(vm, "apply", arity, allocator), true
	case "HttpResponse#Module":
		return handle_http_response_module_invoke(vm, "apply", arity, allocator), true
	case "TarEntry#Module":
		return handle_tar_entry_module_invoke(vm, "apply", arity, allocator), true
	case "ZipEntry#Module":
		return handle_zip_entry_module_invoke(vm, "apply", arity, allocator), true
	}
	return false, false
}

dispatch_builtin_module_get_member :: proc(
	vm: ^VM,
	tag: string,
	member: string,
	allocator: mem.Allocator,
) -> (jumped: bool, handled: bool) {
	switch tag {
	case "Math#Module":
		return handle_math_get_member(vm, member, allocator), true
	case "Bytes#Module":
		return handle_bytes_module_get_member(vm, member, allocator), true
	case "List#Module", "Array#Module", "Map#Module", "MutableMap#Module", "Set#Module", "MutableSet#Module", "ArrayBuffer#Module":
		return handle_collection_module_get_member(vm, tag, member), true
	case "Deque#Module", "PriorityQueue#Module":
		return handle_queues_module_get_member(vm, tag, member), true
	case "Iterator#Module":
		return handle_iterator_module_get_member(vm, member), true
	case "Ordering#Module":
		return handle_ordering_module_get_member(vm, member), true
	case "StringBuilder#Module":
		return handle_string_builder_module_get_member(vm, member), true
	case "Regex#Module":
		return handle_regex_module_get_member(vm, member), true
	case "Path#Module", "Fs#Module", "File#Module", "SeekFrom#Module":
		return handle_path_or_fs_module_get_member(vm, tag, member, allocator), true
	case "Sys#Module":
		if sval, ok_sys := eval_sys_property(vm, member, allocator); ok_sys {
			if vm.comptime_aborted do return false, true
			push(vm, sval)
			return false, true
		}
		vm_fatal_error(vm, "Unknown Sys member '%s'", member)
	case "Process#Module":
		if member == "toString" {
			push(vm, types.Data{kind = string, value = "Process"})
			return false, true
		}
		vm_fatal_error(vm, "Unknown Process member '%s'", member)
	case "Time#Module", "DateTime#Module", "Duration#Module":
		return handle_time_or_datetime_get_member(vm, tag, member, allocator), true
	case "ULong#Module":
		return handle_ulong_module_get_member(vm, member), true
	case "Crypto#Module":
		return handle_crypto_module_get_member(vm, member, allocator), true
	case "Base64#Module":
		return handle_base64_module_get_member(vm, member), true
	case "Url#Module":
		return handle_url_module_get_member(vm, member), true
	case "Json#Module":
		return handle_json_module_get_member(vm, member), true
	case "Csv#Module":
		return handle_csv_module_get_member(vm, member), true
	case "Toml#Module":
		return handle_toml_module_get_member(vm, member), true
	case "Args#Module", "Cli#Module", "CliSpec#Module":
		return handle_cli_module_get_member(vm, tag, member, allocator), true
	case "Net#Module":
		return handle_net_module_get_member(vm, member), true
	case "Http#Module":
		return handle_http_module_get_member(vm, member), true
	case "HttpResponse#Module":
		return handle_http_response_module_get_member(vm, member), true
	case "Gzip#Module", "Zlib#Module", "Deflate#Module", "Tar#Module", "TarEntry#Module", "Zip#Module", "ZipEntry#Module":
		return handle_compress_archive_module_get_member(vm, tag, member), true
	case "Task#Module", "Future#Module", "Channel#Module", "Mutex#Module", "AtomicInt#Module", "Poll#Module":
		return handle_concurrent_module_get_member(vm, tag, member), true
	case "Signal#Module":
		return handle_signal_module_get_member(vm, member, allocator), true
	case "Ffi#Module":
		return handle_ffi_module_get_member(vm, member, allocator), true
	case "CPtr#Module":
		return handle_cptr_module_get_member(vm, member, allocator), true
	case "Assert#Module":
		return handle_assert_module_get_member(vm, member), true
	case "IoError#Module", "NetError#Module":
		err_prefix := tag[:strings.index_byte(tag, '#')]
		if member == "toString" {
			push(vm, types.Data{kind = string, value = err_prefix})
			return false, true
		}
		push(vm, alloc_std_error_case(vm, err_prefix, member, nil, allocator))
		return false, true
	}
	return false, false
}

dispatch_builtin_module_invoke :: proc(
	vm: ^VM,
	tag: string,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> (jumped: bool, handled: bool) {
	switch tag {
	case "Math#Module":
		return handle_math_invoke_method(vm, method_name, arity, allocator), true
	case "Bytes#Module":
		return handle_bytes_module_invoke(vm, method_name, arity, allocator), true
	case "List#Module", "Array#Module", "Map#Module", "MutableMap#Module", "Set#Module", "MutableSet#Module", "ArrayBuffer#Module":
		return handle_collection_module_invoke(vm, tag, method_name, arity, allocator), true
	case "Deque#Module", "PriorityQueue#Module":
		return handle_queues_module_invoke(vm, tag, method_name, arity, allocator), true
	case "Iterator#Module":
		return handle_iterator_module_invoke(vm, method_name, arity, allocator), true
	case "Ordering#Module":
		return handle_ordering_module_invoke(vm, method_name, arity, allocator), true
	case "StringBuilder#Module":
		return handle_string_builder_module_invoke(vm, method_name, arity, allocator), true
	case "Regex#Module":
		return handle_regex_module_invoke(vm, method_name, arity, allocator), true
	case "Path#Module":
		return handle_path_module_invoke(vm, method_name, arity, allocator), true
	case "SeekFrom#Module":
		if arity == 0 && (method_name == "Start" || method_name == "Current" || method_name == "End" || method_name == "toString") {
			_ = pop_value(vm, allocator)
			return handle_path_or_fs_module_get_member(vm, tag, method_name, allocator), true
		}
		if arity == 1 && (method_name == "Start" || method_name == "Current" || method_name == "End") {
			pos_arg := pop_value(vm, allocator)
			_ = pop_value(vm, allocator)
			push(vm, alloc_variant_1(vm, fmt.aprintf("SeekFrom#%s", method_name, allocator = allocator), pos_arg))
			return false, true
		}
		emsg := fmt.aprintf("Unknown SeekFrom constructor: %s/%d", method_name, arity, allocator = allocator)
		if comptime_abort(vm, emsg) do return false, true
		assert_msg(false, emsg, vm, allocator)
		return false, true
	case "File#Module":
		mname := "open" if (method_name == "apply" || method_name == "of") else method_name
		if mname == "open" || mname == "openRead" || mname == "withFile" {
			return handle_fs_module_invoke(vm, mname, arity, allocator), true
		}
		if arity == 0 && mname == "toString" {
			_ = pop_value(vm, allocator)
			return handle_path_or_fs_module_get_member(vm, tag, mname, allocator), true
		}
		emsg := fmt.aprintf("Unknown File companion method: %s/%d", method_name, arity, allocator = allocator)
		if comptime_abort(vm, emsg) do return false, true
		assert_msg(false, emsg, vm, allocator)
		return false, true
	case "Fs#Module":
		if arity == 1 && (method_name == "lines" || method_name == "walkDirIter") {
			path_arg := pop_value(vm, allocator)
			_ = pop_value(vm, allocator)
			pstr := utils.to_string(path_arg.value)
			res := open_fs_lines_iterator(vm, pstr, allocator) if method_name == "lines" else open_fs_walk_dir_iterator(vm, pstr, allocator)
			if !vm.comptime_aborted {
				push(vm, res)
			}
			return false, true
		}
		return handle_fs_module_invoke(vm, method_name, arity, allocator), true
	case "Sys#Module":
		return handle_sys_module_invoke(vm, method_name, arity, allocator), true
	case "Process#Module":
		return handle_process_module_invoke(vm, method_name, arity, allocator), true
	case "Time#Module", "DateTime#Module", "Duration#Module":
		return handle_time_or_datetime_invoke(vm, tag, method_name, arity, allocator), true
	case "ULong#Module":
		return handle_ulong_module_invoke(vm, method_name, arity, allocator), true
	case "Crypto#Module":
		return handle_crypto_module_invoke(vm, method_name, arity, allocator), true
	case "Base64#Module":
		return handle_base64_module_invoke(vm, method_name, arity, allocator), true
	case "Url#Module":
		return handle_url_module_invoke(vm, method_name, arity, allocator), true
	case "Json#Module":
		return handle_json_module_invoke(vm, method_name, arity, allocator), true
	case "Csv#Module":
		return handle_csv_module_invoke(vm, method_name, arity, allocator), true
	case "Toml#Module":
		return handle_toml_module_invoke(vm, method_name, arity, allocator), true
	case "Args#Module", "Cli#Module", "CliSpec#Module":
		return handle_cli_module_invoke(vm, tag, method_name, arity, allocator), true
	case "Net#Module":
		return handle_net_module_invoke(vm, method_name, arity, allocator), true
	case "Http#Module":
		if try_handle_http_server_module_invoke(vm, method_name, arity, allocator) {
			return false, true
		}
		return handle_http_module_invoke(vm, method_name, arity, allocator), true
	case "HttpResponse#Module":
		return handle_http_response_module_invoke(vm, method_name, arity, allocator), true
	case "Gzip#Module", "Zlib#Module", "Deflate#Module":
		return handle_compress_module_invoke(vm, tag, method_name, arity, allocator), true
	case "Tar#Module":
		return handle_tar_module_invoke(vm, method_name, arity, allocator), true
	case "TarEntry#Module":
		return handle_tar_entry_module_invoke(vm, method_name, arity, allocator), true
	case "Zip#Module":
		return handle_zip_module_invoke(vm, method_name, arity, allocator), true
	case "ZipEntry#Module":
		return handle_zip_entry_module_invoke(vm, method_name, arity, allocator), true
	case "Task#Module", "Future#Module":
		return handle_task_or_future_module_invoke(vm, tag, method_name, arity, allocator), true
	case "Channel#Module":
		return handle_channel_module_invoke(vm, method_name, arity, allocator), true
	case "Mutex#Module":
		return handle_mutex_module_invoke(vm, method_name, arity, allocator), true
	case "AtomicInt#Module":
		return handle_atomic_int_module_invoke(vm, method_name, arity, allocator), true
	case "Poll#Module":
		return handle_poll_module_invoke(vm, method_name, arity, allocator), true
	case "Signal#Module":
		return handle_signal_module_invoke(vm, method_name, arity, allocator), true
	case "Ffi#Module":
		return handle_ffi_module_invoke(vm, method_name, arity, allocator), true
	case "CPtr#Module":
		return handle_cptr_module_invoke(vm, method_name, arity, allocator), true
	case "Assert#Module":
		return handle_assert_module_invoke(vm, method_name, arity, allocator), true
	case "IoError#Module", "NetError#Module":
		err_prefix := tag[:strings.index_byte(tag, '#')]
		args_buf: [8]types.Data
		_, args := pop_call_args(vm, arity, &args_buf, allocator)
		if arity == 0 && method_name == "toString" {
			push(vm, types.Data{kind = string, value = err_prefix})
			return false, true
		}
		push(vm, alloc_std_error_case(vm, err_prefix, method_name, args, allocator))
		return false, true
	}
	return false, false
}

dispatch_call_value :: proc(vm: ^VM, arity: int, allocator: mem.Allocator) -> bool {
	assert_msg(vm.sp >= arity + 1, "CallValue stack underflow", vm, allocator)
	base := vm.sp - 1 - arity
	callee := vm.stack[base]
	assert_msg(callee.kind == types.ref, "CallValue target is not callable/indexable", vm, allocator)
	ref := i64(callee.value.(types.ref))
	obj, exists := heap_lookup(vm, ref)
	assert_msg(exists, "CallValue invalid heap reference", vm, allocator)
	#partial switch x in obj {
	case ^heap.Closure:
		for j in 0 ..< arity {
			vm.stack[base + j] = vm.stack[base + j + 1]
		}
		vm.sp -= 1
		push_call_frame(vm, vm.pc + 1, x, ref)
		vm.pc = int(x.func_pc)
		return true
	case ^heap.FfiHandle:
		return handle_ffi_handle_call_value(vm, x, arity, allocator)
	case ^heap.Struct:
		// Support `obj(args...)` -> `obj.apply(args...)`!
		if pc_addr, has_apply := lookup_method_pc(vm, x.type_name, ".apply", ""); has_apply {
			push_call_frame(vm, vm.pc + 1)
			vm.pc = pc_addr
			return true
		}
		emsg := fmt.aprintf("Struct %s does not define 'apply'", x.type_name, allocator = allocator)
		if comptime_abort(vm, emsg) do return false
		vm_fatal_error(vm, "%s", emsg)
	case ^heap.Array:
		if arity != 1 && comptime_abort(vm, "Array indexing expects 1 argument") do return false
		assert_msg(arity == 1, "Array indexing expects 1 argument", vm, allocator)
		idx := int(utils.to_int(pop_value(vm, allocator).value))
		_ = pop_value(vm, allocator)
		if idx < 0 || idx >= len(x) {
			emsg := fmt.aprintf("Array index out of bounds: %d", idx, allocator = allocator)
			if comptime_abort(vm, emsg) do return false
			vm_fatal_error(vm, "%s", emsg)
		}
		push(vm, x[idx])
		return false
	case ^heap.List:
		if arity != 1 && comptime_abort(vm, "List indexing expects 1 argument") do return false
		assert_msg(arity == 1, "List indexing expects 1 argument", vm, allocator)
		idx := int(utils.to_int(pop_value(vm, allocator).value))
		_ = pop_value(vm, allocator)
		if idx < 0 || idx >= len(x.elems) {
			emsg := fmt.aprintf("List index out of bounds: %d", idx, allocator = allocator)
			if comptime_abort(vm, emsg) do return false
			vm_fatal_error(vm, "%s", emsg)
		}
		push(vm, x.elems[idx])
		return false
	case ^heap.Bytes:
		if arity != 1 && comptime_abort(vm, "Bytes indexing expects 1 argument") do return false
		assert_msg(arity == 1, "Bytes indexing expects 1 argument", vm, allocator)
		idx := int(utils.to_int(pop_value(vm, allocator).value))
		_ = pop_value(vm, allocator)
		if idx < 0 || idx >= len(x) {
			emsg := fmt.aprintf("Bytes index out of bounds: %d", idx, allocator = allocator)
			if comptime_abort(vm, emsg) do return false
			vm_fatal_error(vm, "%s", emsg)
		}
		push(vm, types.data(i64(x[idx]), nil))
		return false
	case ^heap.ArrayBuffer:
		if arity != 1 && comptime_abort(vm, "ArrayBuffer indexing expects 1 argument") do return false
		assert_msg(arity == 1, "ArrayBuffer indexing expects 1 argument", vm, allocator)
		idx := int(utils.to_int(pop_value(vm, allocator).value))
		_ = pop_value(vm, allocator)
		if idx < 0 || idx >= len(x.elems) {
			emsg := fmt.aprintf("ArrayBuffer index out of bounds: %d", idx, allocator = allocator)
			if comptime_abort(vm, emsg) do return false
			vm_fatal_error(vm, "%s", emsg)
		}
		push(vm, x.elems[idx])
		return false
	case ^heap.Map:
		if arity != 1 && comptime_abort(vm, "Map lookup expects 1 key argument") do return false
		assert_msg(arity == 1, "Map lookup expects 1 key argument", vm, allocator)
		k := pop_value(vm, allocator)
		_ = pop_value(vm, allocator)
		val, found := map_get_opt(vm, x, k)
		if !found && comptime_abort(vm, "Map key not found") do return false
		assert_msg(found, "Map key not found", vm, allocator)
		push(vm, val)
		return false
	case ^heap.Set:
		if arity != 1 && comptime_abort(vm, "Set lookup expects 1 element argument") do return false
		assert_msg(arity == 1, "Set lookup expects 1 element argument", vm, allocator)
		el := pop_value(vm, allocator)
		_ = pop_value(vm, allocator)
		push(vm, types.data(set_contains(vm, x, el), nil))
		return false
	case ^heap.Deque:
		if arity != 1 && comptime_abort(vm, "Deque indexing expects 1 argument") do return false
		assert_msg(arity == 1, "Deque indexing expects 1 argument", vm, allocator)
		idx := int(utils.to_int(pop_value(vm, allocator).value))
		_ = pop_value(vm, allocator)
		if idx < 0 || idx >= x.count {
			emsg := fmt.aprintf("Deque index out of bounds: %d", idx, allocator = allocator)
			if comptime_abort(vm, emsg) do return false
			vm_fatal_error(vm, "%s", emsg)
		}
		push(vm, deque_get(x, idx))
		return false
	case ^heap.Variant:
		if is_ordering_instance_tag(x.tag) {
			return handle_ordering_instance_invoke(vm, callee, "apply", arity, allocator)
		}
		if is_json_variant_tag(x.tag) {
			return handle_json_variant_invoke(vm, callee, x, "apply", arity, allocator)
		}
		if jumped, handled := dispatch_builtin_module_call_value(vm, x.tag, arity, allocator); handled {
			return jumped
		}
		vm_fatal_error(vm, "CallValue unsupported variant object")
	case:
		vm_fatal_error(vm, "CallValue unsupported heap object")
	}
	return false
}

check_runtime_type :: proc(vm: ^VM, target: types.Data, expected: string, allocator: mem.Allocator) -> bool {
	if expected == "Any" {
		return true
	}
	if _, short_tag, _, _, is_u := unbox_adt_full(target); is_u {
		if types.is_unboxed_option(target.kind) && expected == "Option" {
			return true
		}
		if types.is_unboxed_result(target.kind) && expected == "Result" {
			return true
		}
		return short_tag == expected
	}
	switch v in target.value {
	case nil:
		return expected == "Unit" || expected == "Null"
	case i64:
		return expected == "Int" || expected == "Long" || expected == "Short" || expected == "Byte" || expected == "UInt" || expected == "ULong"
	case f64:
		return expected == "Double" || expected == "Float"
	case bool:
		return expected == "Boolean" || expected == "Bool"
	case rune:
		return expected == "Char"
	case string:
		return expected == "String"
	case types.ref:
		obj, exists := heap_lookup(vm, i64(v))
		if !exists do return false
		#partial switch x in obj {
		case ^heap.List:
			return expected == "List" || expected == "Seq"
		case ^heap.Array:
			return expected == "Array" || expected == "Seq"
		case ^heap.Bytes:
			return expected == "Bytes"
		case ^heap.ArrayBuffer:
			return expected == "ArrayBuffer" || expected == "Seq"
		case ^heap.Deque:
			return expected == "Deque" || expected == "Seq"
		case ^heap.PriorityQueue:
			return expected == "PriorityQueue"
		case ^heap.StringBuilder:
			return expected == "StringBuilder"
		case ^heap.Regex:
			return expected == "Regex"
		case ^heap.FileHandle:
			return expected == "File" || expected == "FileHandle"
		case ^heap.ChildProcess:
			return expected == "ChildProcess"
		case ^heap.NetSocket:
			switch x.kind {
			case .TcpStream, .TlsStream:
				return expected == "TcpStream"
			case .TcpListener:
				return expected == "TcpListener"
			case .UdpSocket:
				return expected == "UdpSocket"
			case .UnixStream:
				return expected == "UnixStream"
			case .UnixListener:
				return expected == "UnixListener"
			}
			return false
		case ^heap.Iterator:
			return expected == "Iterator" || expected == "View"
		case ^heap.ConcurrentHandle:
			switch x.kind {
			case .Future:     return expected == "Future" || expected == "Task"
			case .Channel:    return expected == "Channel"
			case .Mutex:      return expected == "Mutex"
			case .AtomicInt:  return expected == "AtomicInt"
			case .HttpServer: return expected == "HttpServer"
			}
			return false
		case ^heap.FfiHandle:
			switch x.kind {
			case .DynLib: return expected == "DynLib"
			case .FfiFn:  return expected == "FfiFn"
			case .CPtr:   return expected == "CPtr"
			}
			return false
		case ^heap.Map:
			if expected == "MutableMap" do return x.is_mutable
			return expected == "Map"
		case ^heap.Set:
			if expected == "MutableSet" do return x.is_mutable
			return expected == "Set"
		case ^heap.Struct:
			if x.type_name == expected || short_type_name(x.type_name) == expected {
				return true
			}
			impl_key := fmt.aprintf("$impl$%s$%s", x.type_name, expected, allocator = allocator)
			if _, ok := vm.methods[impl_key]; ok {
				return true
			}
			impl_short := fmt.aprintf("$impl$%s$%s", x.type_name, short_type_name(expected), allocator = allocator)
			_, ok_s := vm.methods[impl_short]
			return ok_s
		case ^heap.Variant:
			if is_ordering_instance_tag(x.tag) {
				return expected == "Ordering"
			}
			if is_json_variant_tag(x.tag) {
				return expected == "Json" || variant_short_tag(x.tag) == expected
			}
			if x.tag == "$Tuple" {
				return expected == "Tuple"
			}
			if strings.has_suffix(x.tag, "#Module") {
				return expected == x.tag[:len(x.tag) - 7]
			}
			if strings.has_prefix(x.tag, "IO#") {
				io_short := x.tag[3:]
				if expected == io_short || (io_short == "StdErr" && expected == "StdOut") {
					return true
				}
			}
			if is_res, _ := is_result_variant(x.tag); is_res && expected == "Result" {
				return true
			}
			if (variant_short_tag(x.tag) == "Some" || variant_short_tag(x.tag) == "None") && expected == "Option" {
				return true
			}
			if enum_owner, ok := variant_enum_owner(x.tag); ok {
				if enum_owner == expected || short_type_name(enum_owner) == expected {
					return true
				}
				impl_key := fmt.aprintf("$impl$enum$%s$%s", enum_owner, expected, allocator = allocator)
				if _, ok_i := vm.methods[impl_key]; ok_i {
					return true
				}
				impl_short := fmt.aprintf("$impl$enum$%s$%s", enum_owner, short_type_name(expected), allocator = allocator)
				if _, ok_s := vm.methods[impl_short]; ok_s {
					return true
				}
			}
			return variant_short_tag(x.tag) == expected
		}
	}
	return false
}

convert_primitive_member :: proc(vm: ^VM, receiver: types.Data, member: string, allocator: mem.Allocator) -> (types.Data, bool) {
	if types.is_unboxed_adt(receiver.kind) {
		return types.Data{}, false
	}
	switch member {
	case "toInt", "toLong":
		switch v in receiver.value {
		case i64:    return types.data(v, nil), true
		case f64:    return types.data(i64(v), nil), true
		case rune:   return types.data(i64(v), nil), true
		case bool:   return types.data(i64(1 if v else 0), nil), true
		case string:
			parsed, ok := strconv.parse_i64(strings.trim_space(v))
			assert_msg(ok, "Invalid integer in toInt/toLong", vm, allocator)
			return types.data(parsed, nil), true
		case nil, types.ref:
			return types.Data{}, false
		}
	case "toByte":
		switch v in receiver.value {
		case i64:  return types.data(i64(i8(v)), nil), true
		case f64:  return types.data(i64(i8(i64(v))), nil), true
		case rune: return types.data(i64(i8(v)), nil), true
		case nil, bool, string, types.ref:
			return types.Data{}, false
		}
	case "toUInt":
		switch v in receiver.value {
		case i64:  return types.data(i64(u32(transmute(u64)v)), nil), true
		case f64:  return types.data(i64(u32(v)), nil), true
		case rune: return types.data(i64(u32(v)), nil), true
		case nil, bool, string, types.ref:
			return types.Data{}, false
		}
	case "toULong":
		if u, ok := coerce_to_u64(vm, receiver, allocator); ok {
			return types.data(transmute(i64)u, nil), true
		}
		if receiver.kind == string || receiver.kind == f64 {
			assert_msg(false, "Invalid or out-of-range value in toULong", vm, allocator)
		}
		return types.Data{}, false
	case "toUnsignedString":
		if v, is_i := receiver.value.(i64); is_i {
			return types.Data{kind = string, value = format_u64_radix(transmute(u64)v, 10, allocator)}, true
		}
		return types.Data{}, false
	case "toHexString":
		if v, is_i := receiver.value.(i64); is_i {
			return types.Data{kind = string, value = format_u64_radix(transmute(u64)v, 16, allocator)}, true
		}
		return types.Data{}, false
	case "toBinaryString":
		if v, is_i := receiver.value.(i64); is_i {
			return types.Data{kind = string, value = format_u64_radix(transmute(u64)v, 2, allocator)}, true
		}
		return types.Data{}, false
	case "toDouble":
		switch v in receiver.value {
		case i64:    return types.data(f64(v), nil), true
		case f64:    return types.data(v, nil), true
		case rune:   return types.data(f64(v), nil), true
		case string:
			parsed, ok := strconv.parse_f64(strings.trim_space(v))
			assert_msg(ok, "Invalid float in toDouble", vm, allocator)
			return types.data(parsed, nil), true
		case nil, bool, types.ref:
			return types.Data{}, false
		}
	case "toChar":
		switch v in receiver.value {
		case i64:  return types.data(rune(v), nil), true
		case rune: return types.data(v, nil), true
		case nil, f64, bool, string, types.ref:
			return types.Data{}, false
		}
	case "abs":
		switch v in receiver.value {
		case i64:  return types.data(-v if v < 0 else v, nil), true
		case f64:  return types.data(-v if v < 0.0 else v, nil), true
		case nil, rune, bool, string, types.ref:
			return types.Data{}, false
		}
	case "sign", "signum":
		switch v in receiver.value {
		case i64:
			s: i64 = -1 if v < 0 else (1 if v > 0 else 0)
			return types.data(s, nil), true
		case f64:
			s: f64 = -1.0 if v < 0.0 else (1.0 if v > 0.0 else 0.0)
			return types.data(s, nil), true
		case nil, rune, bool, string, types.ref:
			return types.Data{}, false
		}
	}
	return types.Data{}, false
}

handle_get_member :: proc(vm: ^VM, receiver: types.Data, member: string, allocator: mem.Allocator) -> bool {
	if types.is_unboxed_option(receiver.kind) {
		if member == "iterator" || member == "view" {
			it_r, _ := to_iterator_data(vm, receiver, allocator)
			push(vm, it_r)
			return false
		}
		_, is_some, payload := inspect_option_data(vm, receiver)
		if oval, ok_o := eval_option_property(vm, is_some, payload, member, allocator); ok_o {
			push(vm, oval)
			return false
		}
		if member == "toString" {
			push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
			return false
		}
		emsg := fmt.aprintf("Unknown Variant member '%s' on Option", member, allocator = allocator)
		if comptime_abort(vm, emsg) do return false
		vm_fatal_error(vm, "%s", emsg)
	}
	if types.is_unboxed_result(receiver.kind) {
		if member == "iterator" || member == "view" {
			it_r, _ := to_iterator_data(vm, receiver, allocator)
			push(vm, it_r)
			return false
		}
		_, is_ok, payload := inspect_result_data(vm, receiver)
		if rval, ok_r := eval_result_property(vm, receiver, is_ok, payload, member, allocator); ok_r {
			push(vm, rval)
			return false
		}
		emsg := fmt.aprintf("Unknown Result member '%s'", member, allocator = allocator)
		if comptime_abort(vm, emsg) do return false
		vm_fatal_error(vm, "%s", emsg)
	}
	if conv, ok := convert_primitive_member(vm, receiver, member, allocator); ok {
		push(vm, conv)
		return false
	}
	if receiver.kind == rune {
		if cprop, ok_cp := eval_char_property(vm, receiver.value.(rune), member); ok_cp {
			push(vm, cprop)
			return false
		}
		if member == "toString" {
			push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
			return false
		}
		vm_fatal_error(vm, "Unknown Char member: %s", member)
	}
	if receiver.kind == string {
		s := utils.to_string(receiver.value)
		switch member {
		case "length", "size", "byteLength":
			push(vm, types.data(i64(len(s)), nil))
			return false
		case "isEmpty":
			push(vm, types.data(len(s) == 0, nil))
			return false
		case "nonEmpty":
			push(vm, types.data(len(s) > 0, nil))
			return false
		case "trim":
			push(vm, types.Data{kind = string, value = strings.trim_space(s)})
			return false
		case "toString":
			push(vm, receiver)
			return false
		case "iterator", "view", "charsIter":
			push(vm, make_string_chars_iterator(vm, receiver))
			return false
		case "linesIter":
			push(vm, make_string_lines_iterator(vm, receiver))
			return false
		}
		if sprop, ok_sp := eval_string_extra_property(vm, s, member, allocator); ok_sp {
			push(vm, sprop)
			return false
		}
		emsg := fmt.aprintf("Unknown String member: %s", member, allocator = allocator)
		if comptime_abort(vm, emsg) do return false
		vm_fatal_error(vm, "%s", emsg)
	}
	if receiver.kind == types.ref {
		ref := i64(receiver.value.(types.ref))
		obj, exists := heap_lookup(vm, ref)
		assert_msg(exists, "GetMember invalid heap reference", vm, allocator)
		if (member == "iterator" || member == "view") {
			if _, is_st := obj.(^heap.Struct); !is_st {
				if it_r, ok_it := to_iterator_data(vm, receiver, allocator); ok_it {
					push(vm, it_r)
					return false
				}
			}
		}
		#partial switch x in obj {
		case ^heap.Iterator:
			if val_it, ok_it := eval_iterator_property(vm, receiver, member, allocator); ok_it {
				if !vm.comptime_aborted && !vm.test_failed {
					push(vm, val_it)
				}
				return false
			}
			vm_fatal_error(vm, "Unknown Iterator member: %s", member)
		case ^heap.List:
			if member == "toString" {
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			if val, ok_s := invoke_seq_method(vm, x.elems, .List, member, 0, nil, allocator, receiver, x); ok_s {
				push(vm, val)
				return false
			}
			vm_fatal_error(vm, "Unknown List member: %s", member)
		case ^heap.Array:
			if member == "toString" {
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			if val, ok_s := invoke_seq_method(vm, x[:], .Array, member, 0, nil, allocator); ok_s {
				push(vm, val)
				return false
			}
			vm_fatal_error(vm, "Unknown Array member: %s", member)
		case ^heap.Bytes:
			if val_b, ok_b := eval_bytes_property(vm, receiver, x, member, allocator); ok_b {
				push(vm, val_b)
				return false
			}
			vm_fatal_error(vm, "Unknown Bytes member: %s", member)
		case ^heap.ArrayBuffer:
			if member == "toString" {
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			if val, ok_s := invoke_seq_method(vm, x.elems[:], .ArrayBuffer, member, 0, nil, allocator); ok_s {
				push(vm, val)
				return false
			}
			vm_fatal_error(vm, "Unknown ArrayBuffer member: %s", member)
		case ^heap.Map:
			if val_m, ok_m := eval_map_property(vm, receiver, x, member, allocator); ok_m {
				push(vm, val_m)
				return false
			}
			k := types.Data{kind = string, value = member}
			val, found := map_get_opt(vm, x, k)
			push(vm, val if found else types.data(nil, nil))
			return false
		case ^heap.Set:
			if val_s, ok_s := eval_set_property(vm, receiver, x, member, allocator); ok_s {
				push(vm, val_s)
				return false
			}
			vm_fatal_error(vm, "Unknown Set member: %s", member)
		case ^heap.Deque:
			if val_dq, ok_dq := eval_deque_property(vm, receiver, x, member, allocator); ok_dq {
				push(vm, val_dq)
				return false
			}
			snap := deque_to_slice(x, allocator)
			if val_s, ok_s := invoke_seq_method(vm, snap, .List, member, 0, nil, allocator); ok_s {
				push(vm, val_s)
				return false
			}
			vm_fatal_error(vm, "Unknown Deque member: %s", member)
		case ^heap.PriorityQueue:
			if val_pq, ok_pq := eval_priority_queue_property(vm, receiver, x, member, allocator); ok_pq {
				if vm.comptime_aborted do return false
				push(vm, val_pq)
				return false
			}
			vm_fatal_error(vm, "Unknown PriorityQueue member: %s", member)
		case ^heap.StringBuilder:
			if val_sb, ok_sb := eval_string_builder_property(vm, x, member, allocator); ok_sb {
				push(vm, val_sb)
				return false
			}
			vm_fatal_error(vm, "Unknown StringBuilder member: %s", member)
		case ^heap.Regex:
			if val_re, ok_re := eval_regex_property(vm, receiver, x, member, allocator); ok_re {
				push(vm, val_re)
				return false
			}
			vm_fatal_error(vm, "Unknown Regex member: %s", member)
		case ^heap.FileHandle:
			if member == "lines" || member == "linesIterator" {
				push(vm, make_file_lines_iterator(vm, receiver, false))
				return false
			}
			if val_fh, ok_fh := eval_file_property(vm, receiver, x, member, allocator); ok_fh {
				push(vm, val_fh)
				return false
			}
			vm_fatal_error(vm, "Unknown File member: %s", member)
		case ^heap.ChildProcess:
			if val_cp, ok_cp := eval_child_process_property(vm, receiver, x, member, allocator); ok_cp {
				push(vm, val_cp)
				return false
			}
			vm_fatal_error(vm, "Unknown ChildProcess member: %s", member)
		case ^heap.NetSocket:
			if val_ns, ok_ns := eval_net_socket_property(vm, receiver, x, member, allocator); ok_ns {
				push(vm, val_ns)
				return false
			}
			vm_fatal_error(vm, "Unknown NetSocket member: %s", member)
		case ^heap.ConcurrentHandle:
			if x.kind == .HttpServer {
				if val_hs, ok_hs := eval_http_server_property(vm, receiver, x, member, allocator); ok_hs {
					push(vm, val_hs)
					return false
				}
			} else if val_ch, ok_ch := eval_concurrent_handle_property(vm, receiver, x, member, allocator); ok_ch {
				push(vm, val_ch)
				return false
			}
			vm_fatal_error(vm, "Unknown %v member: %s", x.kind, member)
		case ^heap.FfiHandle:
			if val_fh, ok_fh := eval_ffi_handle_property(vm, receiver, x, member, allocator); ok_fh {
				push(vm, val_fh)
				return false
			}
			vm_fatal_error(vm, "Unknown %v member: %s", x.kind, member)
		case ^heap.Struct:
			if x.type_name == "Duration" {
				if dval, ok_d := eval_duration_property(vm, x, member, allocator); ok_d {
					push(vm, dval)
					return false
				}
			}
			if val, has_field := heap.struct_get(x, member); has_field {
				push(vm, val)
				return false
			}
			if x.type_name == "DateTime" {
				if dtval, ok_dt := eval_datetime_extra_property(vm, x, member, allocator); ok_dt {
					push(vm, dtval)
					return false
				}
			}
			if x.type_name == "CliSpec" {
				if csval, ok_cs := eval_cli_spec_property(vm, x, member, allocator); ok_cs {
					push(vm, csval)
					return false
				}
			}
			if (x.type_name == "HttpResponse" || x.type_name == "HttpRequest") && member == "json" {
				bd, _ := heap.struct_get(x, "body")
				jval, err_m, ok_j := parse_json_document(vm, utils.to_string(bd.value), allocator)
				if !ok_j {
					push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_m}))
				} else {
					push(vm, alloc_ok_variant(vm, jval))
				}
				return false
			}
			if x.type_name == "TarEntry" || x.type_name == "ZipEntry" {
				if aval, ok_a := eval_archive_entry_extra_property(vm, x, member, allocator); ok_a {
					push(vm, aval)
					return false
				}
			}
			if pc_addr, has_prop := lookup_method_pc(vm, x.type_name, ".$get$", member); has_prop {
				push(vm, receiver)
				push_call_frame(vm, vm.pc + 1)
				vm.pc = pc_addr
				return true
			}
			if member == "toString" {
				if pc_addr, has_m := lookup_method_pc(vm, x.type_name, ".toString", ""); has_m {
					push(vm, receiver)
					push_call_frame(vm, vm.pc + 1)
					vm.pc = pc_addr
					return true
				}
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			emsg := fmt.aprintf("Unknown member '%s' on %s", member, x.type_name, allocator = allocator)
			if comptime_abort(vm, emsg) do return false
			vm_fatal_error(vm, "%s", emsg)
		case ^heap.Variant:
			if is_ordering_instance_tag(x.tag) {
				return handle_ordering_instance_get_member(vm, receiver, member)
			}
			if is_json_variant_tag(x.tag) {
				if jval, ok_j := eval_json_variant_property(vm, receiver, x, member, allocator); ok_j {
					push(vm, jval)
					return false
				}
				vm_fatal_error(vm, "Unknown Json member '%s' on %s", member, x.tag)
			}
			if len(x.tag) > 7 && x.tag[len(x.tag) - 1] == 'e' && strings.has_suffix(x.tag, "#Module") {
				if jumped, handled := dispatch_builtin_module_get_member(vm, x.tag, member, allocator); handled {
					return jumped
				}
			}
			if len(x.tag) > 3 && x.tag[0] == 'I' && is_io_variant_tag(x.tag) {
				return handle_io_get_member(vm, receiver, x, member, allocator)
			}
			if is_std_error_variant(x.tag) {
				if ev, ok_ev := handle_error_variant_member(vm, receiver, x, member, allocator); ok_ev {
					push(vm, ev)
					return false
				}
			}
			if is_res, is_ok := is_result_variant(x.tag); is_res {
				payload := x.fields[0] if len(x.fields) == 1 else types.Data{}
				if rval, ok_r := eval_result_property(vm, receiver, is_ok, payload, member, allocator); ok_r {
					push(vm, rval)
					return false
				}
				emsg := fmt.aprintf("Unknown Result member '%s'", member, allocator = allocator)
				if comptime_abort(vm, emsg) do return false
				vm_fatal_error(vm, "%s", emsg)
			}
			// 1. Tuple `._1`, `._2`, ...
			if x.tag == "$Tuple" {
				if len(member) >= 2 && member[0] == '_' {
					if idx_1based, ok_i := strconv.parse_int(member[1:]); ok_i {
						idx := idx_1based - 1
						if (idx < 0 || idx >= len(x.fields)) && comptime_abort(vm, "Tuple element index out of bounds") {
							return false
						}
						assert_msg(idx >= 0 && idx < len(x.fields), "Tuple element index out of bounds", vm, allocator)
						push(vm, x.fields[idx])
						return false
					}
				}
				if member == "size" || member == "length" {
					push(vm, types.data(i64(len(x.fields)), nil))
					return false
				}
				if member == "toString" {
					push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
					return false
				}
			}
			// 2. User-defined enum property `def prop: T = ...`
			if enum_owner, has_enum := variant_enum_owner(x.tag); has_enum && enum_owner != "Option" {
				if pc_addr, has_prop := lookup_method_pc4(vm, "enum$", enum_owner, ".$get$", member); has_prop {
					push(vm, receiver)
					push_call_frame(vm, vm.pc + 1)
					vm.pc = pc_addr
					return true
				}
				if member == "toString" {
					if pc_addr, has_m := lookup_method_pc(vm, "enum$", enum_owner, ".toString"); has_m {
						push(vm, receiver)
						push_call_frame(vm, vm.pc + 1)
						vm.pc = pc_addr
						return true
					}
				}
			}
			// 3. Built-in `Option` properties (`Some` / `None`)
			if is_opt, is_some := is_option_variant(x.tag); is_opt {
				payload := x.fields[0] if is_some && len(x.fields) == 1 else types.Data{}
				if oval, ok_o := eval_option_property(vm, is_some, payload, member, allocator); ok_o {
					push(vm, oval)
					return false
				}
			}
			if member == "toString" {
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			emsg := fmt.aprintf("Unknown Variant member '%s' on %s", member, x.tag, allocator = allocator)
			if comptime_abort(vm, emsg) do return false
			vm_fatal_error(vm, "%s", emsg)
		case:
			if member == "toString" {
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			emsg := fmt.aprintf("Unsupported GetMember '%s'", member, allocator = allocator)
			if comptime_abort(vm, emsg) do return false
			vm_fatal_error(vm, "%s", emsg)
		}
	}
	if member == "toString" {
		push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
		return false
	}
	emsg := fmt.aprintf("Cannot access member '%s' on '%v'", member, receiver.kind, allocator = allocator)
	if comptime_abort(vm, emsg) do return false
	vm_fatal_error(vm, "%s", emsg)
}

handle_invoke_method :: proc(vm: ^VM, method_name: string, arity: int, allocator: mem.Allocator) -> bool {
	rec_idx := vm.sp - 1 - arity
	receiver := vm.stack[rec_idx]

	if types.is_unboxed_option(receiver.kind) {
		if arity == 0 && (method_name == "iterator" || method_name == "view") {
			_ = pop_value(vm, allocator)
			it_r, _ := to_iterator_data(vm, receiver, allocator)
			push(vm, it_r)
			return false
		}
		_, is_some, payload := inspect_option_data(vm, receiver)
		return handle_option_invoke_method(vm, receiver, is_some, payload, method_name, arity, allocator)
	}
	if types.is_unboxed_result(receiver.kind) {
		if arity == 0 && (method_name == "iterator" || method_name == "view") {
			_ = pop_value(vm, allocator)
			it_r, _ := to_iterator_data(vm, receiver, allocator)
			push(vm, it_r)
			return false
		}
		_, is_ok, payload := inspect_result_data(vm, receiver)
		return handle_result_invoke_method(vm, receiver, is_ok, payload, method_name, arity, allocator)
	}

	// 1. Struct / Object / Enum user methods take priority (including custom `override def toString`)
	if receiver.kind == types.ref {
		ref := i64(receiver.value.(types.ref))
		obj, exists := heap_lookup(vm, ref)
		assert_msg(exists, "InvokeMethod invalid heap reference", vm, allocator)
		#partial switch x in obj {
		case ^heap.Struct:
			if pc_addr, has_m := lookup_method_pc(vm, x.type_name, ".", method_name); has_m {
				push_call_frame(vm, vm.pc + 1)
				vm.pc = pc_addr
				return true
			}
			if x.type_name == "Duration" {
				return handle_duration_instance_invoke(vm, receiver, x, method_name, arity, allocator)
			}
			if x.type_name == "DateTime" {
				if jumped_dt, handled_dt := handle_datetime_instance_invoke(vm, receiver, x, method_name, arity, allocator); handled_dt {
					return jumped_dt
				}
			}
			if x.type_name == "CliSpec" {
				if jumped_cs, handled_cs := handle_cli_spec_invoke(vm, receiver, x, method_name, arity, allocator); handled_cs {
					return jumped_cs
				}
			}
			if x.type_name == "ParsedArgs" {
				if jumped_pa, handled_pa := handle_parsed_args_invoke(vm, receiver, x, method_name, arity, allocator); handled_pa {
					return jumped_pa
				}
			}
			if x.type_name == "HttpResponse" {
				if jumped_hb, handled_hb := try_handle_http_response_builder_invoke(vm, x, method_name, arity, allocator); handled_hb {
					return jumped_hb
				}
				if jumped_hr, handled_hr := handle_http_response_invoke(vm, receiver, x, method_name, arity, allocator); handled_hr {
					return jumped_hr
				}
			}
			if x.type_name == "HttpRequest" {
				if jumped_rq, handled_rq := handle_http_request_invoke(vm, receiver, x, method_name, arity, allocator); handled_rq {
					return jumped_rq
				}
			}
			if x.type_name == "TarEntry" || x.type_name == "ZipEntry" {
				if jumped_ae, handled_ae := handle_archive_entry_invoke(vm, receiver, x, method_name, arity, allocator); handled_ae {
					return jumped_ae
				}
			}
			if x.type_name == "RegexMatch" {
				if jumped_rm, handled_rm := handle_regex_match_invoke(vm, receiver, x, method_name, arity, allocator); handled_rm {
					return jumped_rm
				}
			}
			if arity == 0 {
				if pc_addr, has_p := lookup_method_pc(vm, x.type_name, ".$get$", method_name); has_p {
					push_call_frame(vm, vm.pc + 1)
					vm.pc = pc_addr
					return true
				}
				if method_name == "iterator" || method_name == "view" {
					if it_r, ok_it := to_iterator_data(vm, receiver, allocator); ok_it {
						_ = pop_value(vm, allocator)
						push(vm, it_r)
						return false
					}
				}
				if method_name == "toString" {
					_ = pop_value(vm, allocator)
					push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
					return false
				}
				if x.type_name == "DateTime" || x.type_name == "Duration" || x.type_name == "ParsedUrl" ||
				   x.type_name == "ParsedArgs" || x.type_name == "CliSpec" || x.type_name == "HttpResponse" || x.type_name == "HttpRequest" ||
				   x.type_name == "TarEntry" || x.type_name == "ZipEntry" ||
				   x.type_name == "ProcessResult" || x.type_name == "FileStat" || x.type_name == "DirEntry" || x.type_name == "RegexMatch" {
					if fval, has_f := heap.struct_get(x, method_name); has_f {
						_ = pop_value(vm, allocator)
						push(vm, fval)
						return false
					}
				}
			}
			if fn_val, has_field := heap.struct_get(x, method_name); has_field {
				vm.stack[rec_idx] = fn_val
				return dispatch_call_value(vm, arity, allocator)
			}
			vm_fatal_error(vm, "Unknown method '%s' on %s", method_name, x.type_name)

		case ^heap.Variant:
			if is_ordering_instance_tag(x.tag) {
				return handle_ordering_instance_invoke(vm, receiver, method_name, arity, allocator)
			}
			if is_json_variant_tag(x.tag) {
				return handle_json_variant_invoke(vm, receiver, x, method_name, arity, allocator)
			}
			// Fast-path `#Module` / `IO#` singletons with a 1-byte suffix/prefix check
			if len(x.tag) > 7 && x.tag[len(x.tag) - 1] == 'e' && strings.has_suffix(x.tag, "#Module") {
				if jumped, handled := dispatch_builtin_module_invoke(vm, x.tag, method_name, arity, allocator); handled {
					return jumped
				}
			}
			if len(x.tag) > 3 && x.tag[0] == 'I' && is_io_variant_tag(x.tag) {
				return handle_io_invoke_method(vm, x, method_name, arity, allocator)
			}
			if is_res, is_ok := is_result_variant(x.tag); is_res {
				if arity == 0 && (method_name == "iterator" || method_name == "view") {
					_ = pop_value(vm, allocator)
					it_r, _ := to_iterator_data(vm, receiver, allocator)
					push(vm, it_r)
					return false
				}
				payload := x.fields[0] if len(x.fields) == 1 else types.Data{}
				return handle_result_invoke_method(vm, receiver, is_ok, payload, method_name, arity, allocator)
			}
			if is_opt, is_some := is_option_variant(x.tag); is_opt {
				if arity == 0 && (method_name == "iterator" || method_name == "view") {
					_ = pop_value(vm, allocator)
					it_r, _ := to_iterator_data(vm, receiver, allocator)
					push(vm, it_r)
					return false
				}
				payload := x.fields[0] if is_some && len(x.fields) == 1 else types.Data{}
				return handle_option_invoke_method(vm, receiver, is_some, payload, method_name, arity, allocator)
			}
			if is_std_error_variant(x.tag) && arity == 0 {
				if ev, ok_ev := handle_error_variant_member(vm, receiver, x, method_name, allocator); ok_ev {
					_ = pop_value(vm, allocator)
					push(vm, ev)
					return false
				}
			}
			if enum_owner, has_enum := variant_enum_owner(x.tag); has_enum {
				if pc_addr, has_m := lookup_method_pc4(vm, "enum$", enum_owner, ".", method_name); has_m {
					push_call_frame(vm, vm.pc + 1)
					vm.pc = pc_addr
					return true
				}
				if arity == 0 {
					if pc_addr, has_p := lookup_method_pc4(vm, "enum$", enum_owner, ".$get$", method_name); has_p {
						push_call_frame(vm, vm.pc + 1)
						vm.pc = pc_addr
						return true
					}
				}
			}
			if arity == 0 && method_name == "toString" {
				_ = pop_value(vm, allocator)
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			vm_fatal_error(vm, "Unknown Variant method '%s' on %s", method_name, x.tag)

		case ^heap.Iterator:
			return handle_iterator_invoke_method(vm, receiver, method_name, arity, allocator)

		case ^heap.List, ^heap.Array, ^heap.Bytes, ^heap.ArrayBuffer, ^heap.Map, ^heap.Set, ^heap.Deque:
			if arity == 0 && (method_name == "iterator" || method_name == "view") {
				_ = pop_value(vm, allocator)
				it_r, _ := to_iterator_data(vm, receiver, allocator)
				push(vm, it_r)
				return false
			}
			if arity == 1 && method_name == "concat" {
				rhs_arg := pop_value(vm, allocator)
				_ = pop_value(vm, allocator)
				if cres, ok_c := try_eval_universal_concat(vm, receiver, rhs_arg, allocator); ok_c {
					if !vm.comptime_aborted && !vm.test_failed {
						push(vm, cres)
					}
					return false
				}
			}
		}

		#partial switch x in obj {
		case ^heap.List:
			args_buf: [8]types.Data
			_, args := pop_call_args(vm, arity, &args_buf, allocator)
			if arity == 0 && method_name == "toString" {
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			if jumped_h, ok_h := try_start_seq_hoc(vm, x.elems, .List, method_name, arity, args, allocator, receiver); ok_h {
				return jumped_h
			}
			if res, ok_s := invoke_seq_method(vm, x.elems, .List, method_name, arity, args, allocator, receiver, x); ok_s {
				push(vm, res)
				return false
			}
			if vm.comptime_aborted || vm.test_failed do return false
			vm_fatal_error(vm, "Unknown List method: %s/%d", method_name, arity)

		case ^heap.Array:
			args_buf: [8]types.Data
			_, args := pop_call_args(vm, arity, &args_buf, allocator)
			if arity == 0 && method_name == "toString" {
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			if jumped_h, ok_h := try_start_seq_hoc(vm, x[:], .Array, method_name, arity, args, allocator); ok_h {
				return jumped_h
			}
			if res, ok_s := invoke_seq_method(vm, x[:], .Array, method_name, arity, args, allocator); ok_s {
				push(vm, res)
				return false
			}
			if vm.comptime_aborted || vm.test_failed do return false
			vm_fatal_error(vm, "Unknown Array method: %s/%d", method_name, arity)

		case ^heap.Bytes:
			return handle_bytes_invoke_method(vm, receiver, x, method_name, arity, allocator)

		case ^heap.ArrayBuffer:
			return handle_array_buffer_invoke(vm, receiver, x, method_name, arity, allocator)

		case ^heap.Map:
			return handle_map_invoke_method(vm, receiver, x, method_name, arity, allocator)

		case ^heap.Set:
			return handle_set_invoke_method(vm, receiver, x, method_name, arity, allocator)

		case ^heap.Deque:
			return handle_deque_invoke_method(vm, receiver, x, method_name, arity, allocator)

		case ^heap.PriorityQueue:
			return handle_priority_queue_invoke(vm, receiver, x, method_name, arity, allocator)

		case ^heap.StringBuilder:
			return handle_string_builder_invoke(vm, receiver, x, method_name, arity, allocator)

		case ^heap.Regex:
			return handle_regex_invoke_method(vm, receiver, x, method_name, arity, allocator)

		case ^heap.FileHandle:
			if arity == 0 && (method_name == "lines" || method_name == "linesIterator") {
				_ = pop_value(vm, allocator)
				push(vm, make_file_lines_iterator(vm, receiver, false))
				return false
			}
			return handle_file_invoke_method(vm, receiver, x, method_name, arity, allocator)

		case ^heap.ChildProcess:
			return handle_child_process_invoke(vm, receiver, x, method_name, arity, allocator)

		case ^heap.NetSocket:
			return handle_net_socket_invoke(vm, receiver, x, method_name, arity, allocator)

		case ^heap.ConcurrentHandle:
			if x.kind == .HttpServer {
				return handle_http_server_invoke(vm, receiver, x, method_name, arity, allocator)
			}
			if x.kind == .Channel && arity == 0 && (method_name == "iterator" || method_name == "view") {
				_ = pop_value(vm, allocator)
				it_r, _ := to_iterator_data(vm, receiver, allocator)
				push(vm, it_r)
				return false
			}
			return handle_concurrent_handle_invoke(vm, receiver, x, method_name, arity, allocator)

		case ^heap.FfiHandle:
			return handle_ffi_handle_invoke(vm, receiver, x, method_name, arity, allocator)

		case ^heap.Closure:
			if arity == 0 && method_name == "toString" {
				_ = pop_value(vm, allocator)
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			if method_name == "apply" {
				return dispatch_call_value(vm, arity, allocator)
			}
		}
	}

	// 2. Primitive / String / Char methods
	args_buf: [8]types.Data
	args := args_buf[:arity] if arity <= len(args_buf) else make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop_value(vm, allocator)
	}
	rec := pop_value(vm, allocator)

	if arity == 0 {
		if method_name == "toString" {
			push(vm, types.Data{kind = string, value = format_data(vm, rec, allocator)})
			return false
		}
		if conv, ok_c := convert_primitive_member(vm, rec, method_name, allocator); ok_c {
			push(vm, conv)
			return false
		}
		if rec.kind == rune {
			if cprop, ok_cp := eval_char_property(vm, rec.value.(rune), method_name); ok_cp {
				push(vm, cprop)
				return false
			}
		}
	}

	if rec.kind == string {
		if arity == 0 && (method_name == "iterator" || method_name == "view" || method_name == "charsIter") {
			push(vm, make_string_chars_iterator(vm, rec))
			return false
		}
		if arity == 0 && method_name == "linesIter" {
			push(vm, make_string_lines_iterator(vm, rec))
			return false
		}
		if arity == 1 && method_name == "concat" {
			cres, _ := try_eval_universal_concat(vm, rec, args[0], allocator)
			push(vm, cres)
			return false
		}
		s := utils.to_string(rec.value)
		if method_name == "charAt" && arity == 1 {
			idx := int(utils.to_int(args[0].value))
			if idx < 0 || idx >= len(s) {
				vm_fatal_error(vm, "String.charAt out of bounds: %d", idx)
			}
			push(vm, types.data(rune(s[idx]), nil))
			return false
		} else if (method_name == "substring" || method_name == "slice") && (arity == 1 || arity == 2) {
			start_idx := int(utils.to_int(args[0].value))
			end_idx := int(utils.to_int(args[1].value)) if arity == 2 else len(s)
			if start_idx < 0 || end_idx < start_idx || end_idx > len(s) {
				emsg := fmt.aprintf("String.%s out of bounds: [%d:%d] (length %d)", method_name, start_idx, end_idx, len(s), allocator = allocator)
				if comptime_abort(vm, emsg) do return false
				vm_fatal_error(vm, "%s", emsg)
			}
			push(vm, types.Data{kind = string, value = s[start_idx:end_idx]})
			return false
		} else if (method_name == "length" || method_name == "size" || method_name == "byteLength") && arity == 0 {
			push(vm, types.data(i64(len(s)), nil))
			return false
		} else if method_name == "isEmpty" && arity == 0 {
			push(vm, types.data(len(s) == 0, nil))
			return false
		} else if method_name == "nonEmpty" && arity == 0 {
			push(vm, types.data(len(s) > 0, nil))
			return false
		} else if method_name == "trim" && arity == 0 {
			push(vm, types.Data{kind = string, value = strings.trim_space(s)})
			return false
		} else if method_name == "contains" && arity == 1 {
			sub := utils.to_string(args[0].value)
			push(vm, types.data(strings.contains(s, sub), nil))
			return false
		} else if method_name == "startsWith" && arity == 1 {
			prefix := utils.to_string(args[0].value)
			push(vm, types.data(strings.has_prefix(s, prefix), nil))
			return false
		} else if method_name == "endsWith" && arity == 1 {
			suffix := utils.to_string(args[0].value)
			push(vm, types.data(strings.has_suffix(s, suffix), nil))
			return false
		}
		if sres, ok_sr := invoke_string_extra_method(vm, s, method_name, arity, args, allocator); ok_sr {
			push(vm, sres)
			return false
		}
		emsg := fmt.aprintf("Unknown String method: %s/%d", method_name, arity, allocator = allocator)
		if comptime_abort(vm, emsg) do return false
		vm_fatal_error(vm, "%s", emsg)
	}

	if rec.kind == i64 && arity == 1 && (method_name == "until" || method_name == "to") {
		start_v := utils.to_int(rec.value)
		end_v := utils.to_int(args[0].value)
		cnt: i64 = 0
		if method_name == "to" {
			if end_v >= start_v {
				cnt = (end_v - start_v) + 1
			}
		} else {
			if end_v > start_v {
				cnt = end_v - start_v
			}
		}
		if vm.comptime_mode {
			if cnt > i64(vm.effective_step_limit) {
				_ = comptime_abort(vm, "comptime step limit exceeded")
				return false
			}
			vm.executed_steps += int(cnt)
			if vm.executed_steps > vm.effective_step_limit {
				_ = comptime_abort(vm, "comptime step limit exceeded")
				return false
			}
		}
		lst := alloc_list_uninit(vm, int(cnt))
		for idx in 0 ..< int(cnt) {
			lst.elems[idx] = types.data(start_v + i64(idx), nil)
		}
		id := alloc_heap_obj(vm, lst)
		push(vm, types.data(types.ref(id), nil))
		return false
	}

	emsg := fmt.aprintf("Cannot invoke method '%s'/%d on '%v'", method_name, arity, rec.kind, allocator = allocator)
	if comptime_abort(vm, emsg) do return false
	vm_fatal_error(vm, "%s", emsg)
}

