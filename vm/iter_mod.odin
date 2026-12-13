package vm

import "base:builtin"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Lazy Iterators (`Iterator[T]` / `View[T]`), `Ordering` & Universal `++`
// ============================================================================

alloc_iterator_obj :: proc(vm: ^VM, kind: heap.IteratorKind) -> (^heap.Iterator, types.Data) {
	it := new(heap.Iterator)
	it.kind = kind
	id := alloc_heap_obj(vm, it)
	return it, types.Data{kind = types.ref, value = types.ref(id)}
}

make_string_chars_iterator :: proc(vm: ^VM, s_data: types.Data) -> types.Data {
	s := utils.to_string(s_data.value)
	if len(s) == 0 {
		_, r := alloc_iterator_obj(vm, .Empty)
		return r
	}
	it, r := alloc_iterator_obj(vm, .StringChars)
	it.src = types.Data{kind = string, value = s}
	it.idx = 0
	return r
}

make_string_lines_iterator :: proc(vm: ^VM, s_data: types.Data) -> types.Data {
	s := utils.to_string(s_data.value)
	if len(s) == 0 {
		_, r := alloc_iterator_obj(vm, .Empty)
		return r
	}
	it, r := alloc_iterator_obj(vm, .StringLines)
	it.src = types.Data{kind = string, value = s}
	it.idx = 0
	return r
}

make_file_lines_iterator :: proc(vm: ^VM, fh_ref: types.Data, auto_close: bool) -> types.Data {
	it, r := alloc_iterator_obj(vm, .FileLines)
	it.src = fh_ref
	it.auto_close = auto_close
	return r
}

open_fs_lines_iterator :: proc(vm: ^VM, path: string, allocator: mem.Allocator) -> types.Data {
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return types.Data{}
	}
	f, err := os.open(path, {.Read})
	if err != nil {
		return alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator))
	}
	_, fref := alloc_file_handle_obj(vm, f, path, "r")
	return alloc_ok_variant(vm, make_file_lines_iterator(vm, fref, true))
}

open_fs_walk_dir_iterator :: proc(vm: ^VM, path: string, allocator: mem.Allocator) -> types.Data {
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return types.Data{}
	}
	fi, err := os.stat(path, allocator)
	if err != nil {
		return alloc_err_variant(vm, os_err_to_io_error(vm, err, path, allocator))
	}
	if fi.type != .Directory {
		return alloc_err_variant(vm, io_custom_error(vm, "NotADirectory", fmt.aprintf("%s: not a directory", path, allocator = allocator), allocator))
	}
	it, r := alloc_iterator_obj(vm, .WalkDir)
	it.dir_queue = make([dynamic]string, 0, 8)
	it.pending_paths = make([dynamic]string, 0, 4)
	append(&it.dir_queue, fmt.aprintf("R:%s", path))
	return alloc_ok_variant(vm, r)
}

// Converts any iterable runtime value (`Iterator`, `List`, `Array`, `ArrayBuffer`, `Deque`,
// `Set`, `Map`, `Bytes`, `String`, `Option`, or user `Iterable` struct) into a `^heap.Iterator` ref.
to_iterator_data :: proc(vm: ^VM, src: types.Data, allocator: mem.Allocator) -> (types.Data, bool) {
	if is_opt, is_some, payload := inspect_option_data(vm, src); is_opt {
		if !is_some {
			_, r := alloc_iterator_obj(vm, .Empty)
			return r, true
		}
		it, r := alloc_iterator_obj(vm, .OptionVal)
		it.src = payload
		return r, true
	}
	if is_res, is_ok, rpayload := inspect_result_data(vm, src); is_res {
		if !is_ok {
			_, r := alloc_iterator_obj(vm, .Empty)
			return r, true
		}
		it, r := alloc_iterator_obj(vm, .OptionVal)
		it.src = rpayload
		return r, true
	}
	if src.kind == string {
		return make_string_chars_iterator(vm, src), true
	}
	if src.kind != types.ref {
		return types.Data{}, false
	}
	obj, exists := heap_lookup(vm, i64(src.value.(types.ref)))
	if !exists do return types.Data{}, false

	#partial switch x in obj {
	case ^heap.Iterator:
		return src, true
	case ^heap.List, ^heap.Array, ^heap.ArrayBuffer, ^heap.Deque, ^heap.Bytes:
		it, r := alloc_iterator_obj(vm, .SeqIndex)
		it.src = src
		it.idx = 0
		return r, true
	case ^heap.Map:
		it, r := alloc_iterator_obj(vm, .MapEntries)
		it.src = src
		it.idx = 0
		return r, true
	case ^heap.Set:
		it, r := alloc_iterator_obj(vm, .SetElems)
		it.src = src
		it.idx = 0
		return r, true
	case ^heap.ConcurrentHandle:
		if x.kind == .Channel {
			it, r := alloc_iterator_obj(vm, .ChannelRecv)
			it.src = src
			return r, true
		}
	case ^heap.Variant:
		if is_res, is_ok := is_result_variant(x.tag); is_res {
			if !is_ok || len(x.fields) == 0 {
				_, r := alloc_iterator_obj(vm, .Empty)
				return r, true
			}
			it, r := alloc_iterator_obj(vm, .OptionVal)
			it.src = x.fields[0]
			return r, true
		}
	case ^heap.Struct:
		if pc_it, has_it := lookup_method_pc(vm, x.type_name, ".iterator", ""); has_it {
			res, ok_c := eval_method_sync(vm, pc_it, src, allocator)
			if !ok_c do return types.Data{}, false
			if res.kind == types.ref {
				if _, is_it := heap_at(vm, i64(res.value.(types.ref))).(^heap.Iterator); is_it {
					return res, true
				}
			}
			it, r := alloc_iterator_obj(vm, .CustomStruct)
			it.src = res
			return r, true
		}
		if pc_itp, has_itp := lookup_method_pc(vm, x.type_name, ".$get$iterator", ""); has_itp {
			res, ok_c := eval_method_sync(vm, pc_itp, src, allocator)
			if !ok_c do return types.Data{}, false
			if res.kind == types.ref {
				if _, is_it := heap_at(vm, i64(res.value.(types.ref))).(^heap.Iterator); is_it {
					return res, true
				}
			}
			it, r := alloc_iterator_obj(vm, .CustomStruct)
			it.src = res
			return r, true
		}
		_, has_hn1 := lookup_method_pc(vm, x.type_name, ".hasNext", "")
		_, has_hn2 := lookup_method_pc(vm, x.type_name, ".$get$hasNext", "")
		_, has_nx1 := lookup_method_pc(vm, x.type_name, ".next", "")
		_, has_nx2 := lookup_method_pc(vm, x.type_name, ".$get$next", "")
		if (has_hn1 || has_hn2) && (has_nx1 || has_nx2) {
			it, r := alloc_iterator_obj(vm, .CustomStruct)
			it.src = src
			return r, true
		}
	}
	return types.Data{}, false
}

// ============================================================================
// Core O(1)-Memory Pull Engine (`iter_pull_next` / `iter_has_next`)
// ============================================================================

iter_pull_next :: proc(vm: ^VM, it_ref: types.Data, allocator: mem.Allocator) -> (types.Data, bool) {
	if host_stack_exhausted() {
		_ = raise_stack_overflow(vm, "native callback nesting", effective_call_depth_limit(vm), allocator)
		return types.Data{}, false
	}
	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)
	gc_push_root(vm, it_ref)

	it, is_it := heap_at(vm, i64(it_ref.value.(types.ref))).(^heap.Iterator)
	if !is_it || it == nil {
		return types.Data{}, false
	}
	if it.has_peek {
		val := it.peek_val
		it.has_peek = false
		it.peek_val = types.Data{}
		return val, true
	}
	if it.done {
		return types.Data{}, false
	}

	switch it.kind {
	case .Empty:
		it.done = true
		return types.Data{}, false

	case .SeqIndex:
		if it.src.kind != types.ref {
			it.done = true
			return types.Data{}, false
		}
		sobj, ok := heap_lookup(vm, i64(it.src.value.(types.ref)))
		if !ok {
			it.done = true
			return types.Data{}, false
		}
		idx := int(it.idx)
		#partial switch sx in sobj {
		case ^heap.List:
			if idx < len(sx) {
				it.idx += 1
				return sx[idx], true
			}
		case ^heap.Array:
			if idx < len(sx) {
				it.idx += 1
				return sx[idx], true
			}
		case ^heap.ArrayBuffer:
			if idx < len(sx.elems) {
				it.idx += 1
				return sx.elems[idx], true
			}
		case ^heap.Deque:
			if idx < sx.count {
				it.idx += 1
				return deque_get(sx, idx), true
			}
		case ^heap.Bytes:
			if idx < len(sx) {
				it.idx += 1
				return types.data(i64(sx[idx]), nil), true
			}
		}
		it.done = true
		it.src = types.Data{}
		return types.Data{}, false

	case .MapEntries:
		if it.src.kind == types.ref {
			if m, is_m := heap_at(vm, i64(it.src.value.(types.ref))).(^heap.Map); is_m {
				for int(it.idx) < len(m.entries) {
					i := int(it.idx)
					it.idx += 1
					if m.entries[i].active {
						return alloc_tuple2(vm, m.entries[i].key, m.entries[i].value), true
					}
				}
			}
		}
		it.done = true
		it.src = types.Data{}
		return types.Data{}, false

	case .SetElems:
		if it.src.kind == types.ref {
			if s, is_s := heap_at(vm, i64(it.src.value.(types.ref))).(^heap.Set); is_s {
				for int(it.idx) < len(s.elems) {
					i := int(it.idx)
					it.idx += 1
					if s.elems[i].active {
						return s.elems[i].elem, true
					}
				}
			}
		}
		it.done = true
		it.src = types.Data{}
		return types.Data{}, false

	case .OptionVal:
		val := it.src
		it.done = true
		it.src = types.Data{}
		return val, true

	case .StringChars:
		s := utils.to_string(it.src.value)
		pos := int(it.idx)
		if pos >= len(s) {
			it.done = true
			it.src = types.Data{}
			return types.Data{}, false
		}
		r, w := utf8.decode_rune_in_string(s[pos:])
		if w <= 0 {
			w = 1
			r = rune(s[pos])
		}
		it.idx = i64(pos + w)
		return types.data(r, nil), true

	case .StringLines:
		s := utils.to_string(it.src.value)
		pos := int(it.idx)
		if pos >= len(s) {
			it.done = true
			it.src = types.Data{}
			return types.Data{}, false
		}
		end := pos
		for end < len(s) && s[end] != '\n' {
			end += 1
		}
		line := s[pos:end]
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		if end < len(s) && s[end] == '\n' {
			it.idx = i64(end + 1)
			if int(it.idx) == len(s) {
				it.done = true
				it.src = types.Data{}
			}
		} else {
			it.idx = i64(len(s))
			it.done = true
			it.src = types.Data{}
		}
		return types.Data{kind = string, value = line}, true

	case .Range:
		in_bounds := false
		if it.step > 0 {
			in_bounds = (it.cur <= it.limit) if it.inclusive else (it.cur < it.limit)
		} else if it.step < 0 {
			in_bounds = (it.cur >= it.limit) if it.inclusive else (it.cur > it.limit)
		}
		if !in_bounds {
			it.done = true
			return types.Data{}, false
		}
		v := it.cur
		it.cur += it.step
		return types.data(v, nil), true

	case .From:
		v := it.cur
		it.cur += it.step
		return types.data(v, nil), true

	case .Iterate:
		if !it.started {
			it.started = true
			return it.acc, true
		}
		arg := [1]types.Data{it.acc}
		nxt, ok_c := eval_callable_sync(vm, it.fn, arg[:], allocator)
		if !ok_c {
			it.done = true
			return types.Data{}, false
		}
		it.acc = nxt
		return nxt, true

	case .Continually:
		if it.limit >= 0 {
			if it.cur >= it.limit {
				it.done = true
				it.fn = types.Data{}
				return types.Data{}, false
			}
			it.cur += 1
		}
		if it.fn.kind == types.ref {
			if _, is_cl := heap_at(vm, i64(it.fn.value.(types.ref))).(^heap.Closure); is_cl {
				val, ok_c := eval_callable_sync(vm, it.fn, nil, allocator)
				if !ok_c {
					it.done = true
					return types.Data{}, false
				}
				return val, true
			}
		}
		return it.fn, true

	case .Unfold:
		arg := [1]types.Data{it.acc}
		res, ok_c := eval_callable_sync(vm, it.fn, arg[:], allocator)
		if !ok_c {
			it.done = true
			return types.Data{}, false
		}
		is_opt, is_some, payload := inspect_option_data(vm, res)
		assert_msg(is_opt, "Iterator.unfold function must return Option[(Elem, State)]", vm, allocator)
		if !is_some {
			it.done = true
			it.fn = types.Data{}
			it.acc = types.Data{}
			return types.Data{}, false
		}
		elem, next_state := extract_tuple2(vm, payload, allocator)
		it.acc = next_state
		return elem, true

	case .FromNext:
		res, ok_c := eval_callable_sync(vm, it.fn, nil, allocator)
		if !ok_c {
			it.done = true
			return types.Data{}, false
		}
		is_opt, is_some, payload := inspect_option_data(vm, res)
		assert_msg(is_opt, "Iterator.fromNext function must return Option[Elem]", vm, allocator)
		if !is_some {
			it.done = true
			it.fn = types.Data{}
			return types.Data{}, false
		}
		return payload, true

	case .FileLines:
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return types.Data{}, false
		}
		if it.src.kind != types.ref {
			it.done = true
			return types.Data{}, false
		}
		fh, is_fh := heap_at(vm, i64(it.src.value.(types.ref))).(^heap.FileHandle)
		if !is_fh || fh == nil || fh.closed {
			it.done = true
			it.src = types.Data{}
			return types.Data{}, false
		}
		line, has_line, rerr := file_read_line_opt(fh, allocator)
		if rerr != nil || !has_line {
			if it.auto_close {
				_ = file_handle_close_internal(fh)
			}
			it.done = true
			it.src = types.Data{}
			if rerr != nil {
				assert_msg(false, fmt.aprintf("I/O error while streaming lines from '%s': %s", fh.path, os.error_string(rerr), allocator = allocator), vm, allocator)
			}
			return types.Data{}, false
		}
		return types.Data{kind = string, value = line}, true

	case .ChannelRecv:
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return types.Data{}, false
		}
		val, ok_ch := channel_recv_for_iter(vm, it.src, allocator)
		if !ok_ch {
			it.done = true
			it.src = types.Data{}
			return types.Data{}, false
		}
		return val, true

	case .WalkDir:
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return types.Data{}, false
		}
		for len(it.dir_queue) > 0 {
			top_item := builtin.pop(&it.dir_queue)
			if strings.has_prefix(top_item, "F:") {
				out_s := strings.clone(top_item[2:], allocator)
				delete(top_item)
				return types.Data{kind = string, value = out_s}, true
			}
			if strings.has_prefix(top_item, "D:") || strings.has_prefix(top_item, "R:") {
				is_root := top_item[0] == 'R'
				dir_p := top_item[2:]
				entries, err := os.read_all_directory_by_path(dir_p, allocator)
				if err == nil {
					slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
						return a.name < b.name
					})
					for ei := len(entries) - 1; ei >= 0; ei -= 1 {
						fi := entries[ei]
						child_p, _ := filepath.join({dir_p, fi.name}, allocator)
						if fi.type == .Directory {
							append(&it.dir_queue, fmt.aprintf("D:%s", child_p))
						} else {
							append(&it.dir_queue, fmt.aprintf("F:%s", child_p))
						}
					}
				}
				if !is_root {
					out_s := strings.clone(dir_p, allocator)
					delete(top_item)
					return types.Data{kind = string, value = out_s}, true
				}
				delete(top_item)
				continue
			}
			delete(top_item)
		}
		it.done = true
		return types.Data{}, false

	case .CustomStruct:
		if it.src.kind == types.ref {
			if st, is_st := heap_at(vm, i64(it.src.value.(types.ref))).(^heap.Struct); is_st {
				hn_val: types.Data
				hn_ok := false
				if pc_hn, ok1 := lookup_method_pc(vm, st.type_name, ".hasNext", ""); ok1 {
					hn_val, hn_ok = eval_method_sync(vm, pc_hn, it.src, allocator)
				} else if pc_hnp, ok2 := lookup_method_pc(vm, st.type_name, ".$get$hasNext", ""); ok2 {
					hn_val, hn_ok = eval_method_sync(vm, pc_hnp, it.src, allocator)
				}
				if !hn_ok || !utils.to_bool(hn_val.value) {
					it.done = true
					it.src = types.Data{}
					return types.Data{}, false
				}
				if pc_nx, ok3 := lookup_method_pc(vm, st.type_name, ".next", ""); ok3 {
					return eval_method_sync(vm, pc_nx, it.src, allocator)
				}
				if pc_nxp, ok4 := lookup_method_pc(vm, st.type_name, ".$get$next", ""); ok4 {
					return eval_method_sync(vm, pc_nxp, it.src, allocator)
				}
			}
		}
		it.done = true
		return types.Data{}, false

	case .Map:
		item, ok := iter_pull_next(vm, it.src, allocator)
		if !ok {
			it.done = true
			it.src = types.Data{}
			it.fn = types.Data{}
			return types.Data{}, false
		}
		arg := [1]types.Data{item}
		return eval_callable_sync(vm, it.fn, arg[:], allocator)

	case .Filter:
		arg := [1]types.Data{}
		for {
			item, ok := iter_pull_next(vm, it.src, allocator)
			if !ok {
				it.done = true
				it.src = types.Data{}
				it.fn = types.Data{}
				return types.Data{}, false
			}
			gc_push_root(vm, item)
			arg[0] = item
			keep_d, ok_c := eval_callable_sync(vm, it.fn, arg[:], allocator)
			if !ok_c {
				it.done = true
				return types.Data{}, false
			}
			keep := utils.to_bool(keep_d.value)
			if it.aux_bool {
				keep = !keep
			}
			if keep {
				return item, true
			}
		}

	case .FlatMap:
		arg := [1]types.Data{}
		for {
			if it.aux.kind == types.ref {
				if inner_val, ok_in := iter_pull_next(vm, it.aux, allocator); ok_in {
					return inner_val, true
				}
				it.aux = types.Data{}
			}
			outer_item, ok_out := iter_pull_next(vm, it.src, allocator)
			if !ok_out {
				it.done = true
				it.src = types.Data{}
				it.fn = types.Data{}
				return types.Data{}, false
			}
			arg[0] = outer_item
			mapped, ok_c := eval_callable_sync(vm, it.fn, arg[:], allocator)
			if !ok_c {
				it.done = true
				return types.Data{}, false
			}
			inner_it, ok_it := to_iterator_data(vm, mapped, allocator)
			assert_msg(ok_it, "Iterator.flatMap function must return an Iterable or Iterator", vm, allocator)
			it.aux = inner_it
		}

	case .Take:
		if it.cur >= it.limit {
			it.done = true
			it.src = types.Data{}
			return types.Data{}, false
		}
		item, ok := iter_pull_next(vm, it.src, allocator)
		if !ok {
			it.done = true
			it.src = types.Data{}
			return types.Data{}, false
		}
		it.cur += 1
		if it.cur >= it.limit {
			it.done = true
			it.src = types.Data{}
		}
		return item, true

	case .Drop:
		if !it.started {
			it.started = true
			for _ in 0 ..< it.limit {
				if _, ok := iter_pull_next(vm, it.src, allocator); !ok {
					it.done = true
					it.src = types.Data{}
					return types.Data{}, false
				}
			}
		}
		item, ok := iter_pull_next(vm, it.src, allocator)
		if !ok {
			it.done = true
			it.src = types.Data{}
			return types.Data{}, false
		}
		return item, true

	case .TakeWhile:
		item, ok := iter_pull_next(vm, it.src, allocator)
		if !ok {
			it.done = true
			it.src = types.Data{}
			it.fn = types.Data{}
			return types.Data{}, false
		}
		gc_push_root(vm, item)
		arg := [1]types.Data{item}
		keep_d, ok_c := eval_callable_sync(vm, it.fn, arg[:], allocator)
		if !ok_c || !utils.to_bool(keep_d.value) {
			it.done = true
			it.src = types.Data{}
			it.fn = types.Data{}
			return types.Data{}, false
		}
		return item, true

	case .DropWhile:
		if !it.started {
			it.started = true
			arg := [1]types.Data{}
			for {
				item, ok := iter_pull_next(vm, it.src, allocator)
				if !ok {
					it.done = true
					it.src = types.Data{}
					it.fn = types.Data{}
					return types.Data{}, false
				}
				gc_push_root(vm, item)
				arg[0] = item
				keep_d, ok_c := eval_callable_sync(vm, it.fn, arg[:], allocator)
				if !ok_c {
					it.done = true
					return types.Data{}, false
				}
				if !utils.to_bool(keep_d.value) {
					return item, true
				}
			}
		}
		item, ok := iter_pull_next(vm, it.src, allocator)
		if !ok {
			it.done = true
			it.src = types.Data{}
			return types.Data{}, false
		}
		return item, true

	case .Zip:
		a, oka := iter_pull_next(vm, it.src, allocator)
		if !oka {
			it.done = true
			it.src = types.Data{}
			it.aux = types.Data{}
			return types.Data{}, false
		}
		gc_push_root(vm, a)
		b, okb := iter_pull_next(vm, it.aux, allocator)
		if !okb {
			it.done = true
			it.src = types.Data{}
			it.aux = types.Data{}
			return types.Data{}, false
		}
		return alloc_tuple2(vm, a, b), true

	case .ZipWithIndex:
		a, oka := iter_pull_next(vm, it.src, allocator)
		if !oka {
			it.done = true
			it.src = types.Data{}
			return types.Data{}, false
		}
		idx_v := it.cur
		it.cur += 1
		return alloc_tuple2(vm, a, types.data(idx_v, nil)), true

	case .Concat:
		if !it.started {
			if a, oka := iter_pull_next(vm, it.src, allocator); oka {
				return a, true
			}
			it.started = true
			it.src = types.Data{}
		}
		b, okb := iter_pull_next(vm, it.aux, allocator)
		if !okb {
			it.done = true
			it.aux = types.Data{}
			return types.Data{}, false
		}
		return b, true

	case .TapEach:
		item, ok := iter_pull_next(vm, it.src, allocator)
		if !ok {
			it.done = true
			it.src = types.Data{}
			it.fn = types.Data{}
			return types.Data{}, false
		}
		gc_push_root(vm, item)
		arg := [1]types.Data{item}
		_, ok_c := eval_callable_sync(vm, it.fn, arg[:], allocator)
		if !ok_c {
			it.done = true
			return types.Data{}, false
		}
		return item, true

	case .Distinct:
		seen_set, is_s := heap_at(vm, i64(it.aux.value.(types.ref))).(^heap.Set)
		if !is_s {
			it.done = true
			return types.Data{}, false
		}
		for {
			item, ok := iter_pull_next(vm, it.src, allocator)
			if !ok {
				it.done = true
				it.src = types.Data{}
				it.aux = types.Data{}
				return types.Data{}, false
			}
			if set_add_internal(vm, seen_set, item) {
				return item, true
			}
		}
	}
	return types.Data{}, false
}

iter_has_next :: proc(vm: ^VM, it_ref: types.Data, allocator: mem.Allocator) -> bool {
	it, is_it := heap_at(vm, i64(it_ref.value.(types.ref))).(^heap.Iterator)
	if !is_it || it == nil {
		return false
	}
	if it.has_peek {
		return true
	}
	if it.done {
		return false
	}
	val, ok := iter_pull_next(vm, it_ref, allocator)
	if !ok {
		return false
	}
	it.has_peek = true
	it.peek_val = val
	return true
}

drain_iterator_to_dynamic :: proc(vm: ^VM, it_ref: types.Data, allocator: mem.Allocator) -> ([dynamic]types.Data, bool) {
	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)
	gc_push_root(vm, it_ref)

	out := make([dynamic]types.Data, 0, allocator)
	for {
		val, ok := iter_pull_next(vm, it_ref, allocator)
		if vm.comptime_aborted || vm.test_failed {
			return nil, false
		}
		if !ok do break
		append(&out, val)
		gc_push_root(vm, val)
	}
	return out, true
}

// ============================================================================
// `Iterator#Module` Factory & `^heap.Iterator` Member/Method Dispatch
// ============================================================================

handle_iterator_module_get_member :: proc(vm: ^VM, member: string) -> bool {
	switch member {
	case "empty":
		_, r := alloc_iterator_obj(vm, .Empty)
		push(vm, r)
		return false
	case "toString":
		push(vm, types.Data{kind = string, value = "Iterator"})
		return false
	}
	fmt.eprintfln("Unknown Iterator member '%s'", member)
	vm_fatal_exit(vm)
}

handle_iterator_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if method_name == "of" || method_name == "apply" {
		if arity == 0 {
			_, r := alloc_iterator_obj(vm, .Empty)
			push(vm, r)
			return false
		}
		list_ref := make_list_from_slice(vm, args)
		it, r := alloc_iterator_obj(vm, .SeqIndex)
		it.src = list_ref
		it.idx = 0
		push(vm, r)
		return false
	}

	if arity == 0 {
		switch method_name {
		case "empty":
			_, r := alloc_iterator_obj(vm, .Empty)
			push(vm, r)
			return false
		case "toString":
			push(vm, types.Data{kind = string, value = "Iterator"})
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "from":
			it, r := alloc_iterator_obj(vm, .From)
			it.cur = utils.to_int(args[0].value)
			it.step = 1
			push(vm, r)
			return false
		case "continually":
			it, r := alloc_iterator_obj(vm, .Continually)
			it.fn = args[0]
			it.limit = -1
			push(vm, r)
			return false
		case "fromNext":
			it, r := alloc_iterator_obj(vm, .FromNext)
			it.fn = args[0]
			push(vm, r)
			return false
		case "fromSeq", "fromList":
			it_ref, ok := to_iterator_data(vm, args[0], allocator)
			assert_msg(ok, "Iterator.fromSeq expects an Iterable or Iterator", vm, allocator)
			push(vm, it_ref)
			return false
		}
	}

	if arity == 2 {
		switch method_name {
		case "range", "rangeInclusive":
			it, r := alloc_iterator_obj(vm, .Range)
			it.cur = utils.to_int(args[0].value)
			it.limit = utils.to_int(args[1].value)
			it.step = 1
			it.inclusive = method_name == "rangeInclusive"
			push(vm, r)
			return false
		case "from":
			it, r := alloc_iterator_obj(vm, .From)
			it.cur = utils.to_int(args[0].value)
			it.step = utils.to_int(args[1].value)
			push(vm, r)
			return false
		case "iterate":
			it, r := alloc_iterator_obj(vm, .Iterate)
			it.acc = args[0]
			it.fn = args[1]
			push(vm, r)
			return false
		case "fill":
			it, r := alloc_iterator_obj(vm, .Continually)
			it.limit = max(0, utils.to_int(args[0].value))
			it.fn = args[1]
			push(vm, r)
			return false
		case "unfold":
			it, r := alloc_iterator_obj(vm, .Unfold)
			it.acc = args[0]
			it.fn = args[1]
			push(vm, r)
			return false
		}
	}

	if arity == 3 && (method_name == "range" || method_name == "rangeInclusive") {
		it, r := alloc_iterator_obj(vm, .Range)
		it.cur = utils.to_int(args[0].value)
		it.limit = utils.to_int(args[1].value)
		it.step = utils.to_int(args[2].value)
		it.inclusive = method_name == "rangeInclusive"
		if it.step == 0 {
			it.done = true
		}
		push(vm, r)
		return false
	}

	fmt.eprintfln("Unknown Iterator factory method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

eval_iterator_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "iterator", "view":
		return receiver, true
	case "hasNext", "nonEmpty":
		return types.data(iter_has_next(vm, receiver, allocator), nil), true
	case "isEmpty":
		return types.data(!iter_has_next(vm, receiver, allocator), nil), true
	case "next":
		val, ok := iter_pull_next(vm, receiver, allocator)
		assert_msg(ok, "Iterator.next on exhausted iterator", vm, allocator)
		return val, true
	case "nextOpt":
		val, ok := iter_pull_next(vm, receiver, allocator)
		if !ok do return alloc_none_variant(vm), true
		return alloc_some_variant(vm, val), true
	case "toList":
		elems, ok := drain_iterator_to_dynamic(vm, receiver, allocator)
		if !ok do return types.Data{}, true
		return make_list_from_slice(vm, elems[:]), true
	case "toArray":
		elems, ok := drain_iterator_to_dynamic(vm, receiver, allocator)
		if !ok do return types.Data{}, true
		return make_array_from_slice(vm, elems[:]), true
	case "toArrayBuffer":
		elems, ok := drain_iterator_to_dynamic(vm, receiver, allocator)
		if !ok do return types.Data{}, true
		return make_array_buffer_from_slice(vm, elems[:]), true
	case "toSet":
		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)
		gc_push_root(vm, receiver)
		s, sr := alloc_set_obj(vm, false)
		gc_push_root(vm, sr)
		for {
			val, ok := iter_pull_next(vm, receiver, allocator)
			if vm.comptime_aborted || vm.test_failed do return types.Data{}, true
			if !ok do break
			_ = set_add_internal(vm, s, val)
		}
		return sr, true
	case "toMap":
		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)
		gc_push_root(vm, receiver)
		m, mr := alloc_map_obj(vm, false)
		gc_push_root(vm, mr)
		for {
			val, ok := iter_pull_next(vm, receiver, allocator)
			if vm.comptime_aborted || vm.test_failed do return types.Data{}, true
			if !ok do break
			k, v := extract_tuple2(vm, val, allocator)
			_, _ = map_put_internal(vm, m, k, v)
		}
		return mr, true
	case "zipWithIndex":
		it, r := alloc_iterator_obj(vm, .ZipWithIndex)
		it.src = receiver
		it.cur = 0
		return r, true
	case "distinct":
		seen, seen_r := alloc_set_obj(vm, true)
		_ = seen
		it, r := alloc_iterator_obj(vm, .Distinct)
		it.src = receiver
		it.aux = seen_r
		return r, true
	case "count", "size", "length":
		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)
		gc_push_root(vm, receiver)
		cnt: i64 = 0
		for {
			_, ok := iter_pull_next(vm, receiver, allocator)
			if vm.comptime_aborted || vm.test_failed do return types.Data{}, true
			if !ok do break
			cnt += 1
		}
		return types.data(cnt, nil), true
	case "sum":
		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)
		gc_push_root(vm, receiver)
		has_float := false
		acc_i: i64 = 0
		acc_f: f64 = 0.0
		for {
			val, ok := iter_pull_next(vm, receiver, allocator)
			if vm.comptime_aborted || vm.test_failed do return types.Data{}, true
			if !ok do break
			if val.kind == f64 {
				if !has_float {
					has_float = true
					acc_f = f64(acc_i)
				}
				acc_f += val.value.(f64)
			} else if has_float {
				acc_f += to_math_f64(val)
			} else {
				acc_i += utils.to_int(val.value)
			}
		}
		return (types.data(acc_f, nil) if has_float else types.data(acc_i, nil)), true
	case "min", "max", "minOpt", "maxOpt":
		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)
		gc_push_root(vm, receiver)
		is_min := member == "min" || member == "minOpt"
		is_opt_ret := member == "minOpt" || member == "maxOpt"
		first, has_first := iter_pull_next(vm, receiver, allocator)
		if vm.comptime_aborted || vm.test_failed do return types.Data{}, true
		if !has_first {
			if is_opt_ret do return alloc_none_variant(vm), true
			assert_msg(false, fmt.aprintf("Iterator.%s on empty iterator", member, allocator = allocator), vm, allocator)
			return types.Data{}, true
		}
		best := first
		for {
			gc_restore_roots(vm, rm)
			gc_push_root(vm, receiver)
			gc_push_root(vm, best)
			val, ok := iter_pull_next(vm, receiver, allocator)
			if vm.comptime_aborted || vm.test_failed do return types.Data{}, true
			if !ok do break
			cmp := compare_data_natural(vm, val, best, allocator)
			if (is_min && cmp < 0) || (!is_min && cmp > 0) {
				best = val
			}
		}
		return (alloc_some_variant(vm, best) if is_opt_ret else best), true
	case "mkString":
		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)
		gc_push_root(vm, receiver)
		b := strings.builder_make(allocator)
		for {
			val, ok := iter_pull_next(vm, receiver, allocator)
			if vm.comptime_aborted || vm.test_failed do return types.Data{}, true
			if !ok do break
			format_data_into(vm, &b, val, allocator)
		}
		return types.Data{kind = string, value = strings.to_string(b)}, true
	case "toString":
		return types.Data{kind = string, value = "<iterator>"}, true
	}
	return types.Data{}, false
}

handle_iterator_invoke_method :: proc(
	vm: ^VM,
	receiver: types.Data,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)
	if handle_iterator_invoke_inner(vm, receiver, method_name, arity, args, allocator) {
		return false
	}
	fmt.eprintfln("Unknown Iterator method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

handle_iterator_invoke_inner :: proc(
	vm: ^VM,
	receiver: types.Data,
	method_name: string,
	arity: int,
	args: []types.Data,
	allocator: mem.Allocator,
) -> bool {
	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)
	gc_push_root(vm, receiver)
	gc_push_roots(vm, args)

	if arity == 0 {
		if val, ok := eval_iterator_property(vm, receiver, method_name, allocator); ok {
			if vm.comptime_aborted || vm.test_failed do return true
			push(vm, val)
			return true
		}
	}

	if arity == 1 {
		switch method_name {
		case "map":
			it, r := alloc_iterator_obj(vm, .Map)
			it.src = receiver
			it.fn = args[0]
			push(vm, r)
			return true
		case "filter", "withFilter", "filterNot":
			it, r := alloc_iterator_obj(vm, .Filter)
			it.src = receiver
			it.fn = args[0]
			it.aux_bool = method_name == "filterNot"
			push(vm, r)
			return true
		case "flatMap":
			it, r := alloc_iterator_obj(vm, .FlatMap)
			it.src = receiver
			it.fn = args[0]
			push(vm, r)
			return true
		case "take":
			n := max(0, utils.to_int(args[0].value))
			if n == 0 {
				_, r := alloc_iterator_obj(vm, .Empty)
				push(vm, r)
				return true
			}
			it, r := alloc_iterator_obj(vm, .Take)
			it.src = receiver
			it.limit = n
			it.cur = 0
			push(vm, r)
			return true
		case "drop":
			n := max(0, utils.to_int(args[0].value))
			if n == 0 {
				push(vm, receiver)
				return true
			}
			it, r := alloc_iterator_obj(vm, .Drop)
			it.src = receiver
			it.limit = n
			push(vm, r)
			return true
		case "takeWhile":
			it, r := alloc_iterator_obj(vm, .TakeWhile)
			it.src = receiver
			it.fn = args[0]
			push(vm, r)
			return true
		case "dropWhile":
			it, r := alloc_iterator_obj(vm, .DropWhile)
			it.src = receiver
			it.fn = args[0]
			push(vm, r)
			return true
		case "zip":
			rhs_it, ok := to_iterator_data(vm, args[0], allocator)
			assert_msg(ok, "Iterator.zip expects an Iterable or Iterator", vm, allocator)
			it, r := alloc_iterator_obj(vm, .Zip)
			it.src = receiver
			it.aux = rhs_it
			push(vm, r)
			return true
		case "concat":
			rhs_it, ok := to_iterator_data(vm, args[0], allocator)
			assert_msg(ok, "Iterator.concat expects an Iterable or Iterator", vm, allocator)
			it, r := alloc_iterator_obj(vm, .Concat)
			it.src = receiver
			it.aux = rhs_it
			push(vm, r)
			return true
		case "tapEach":
			it, r := alloc_iterator_obj(vm, .TapEach)
			it.src = receiver
			it.fn = args[0]
			push(vm, r)
			return true
		case "foreach":
			call_arg := [1]types.Data{}
			for {
				val, ok := iter_pull_next(vm, receiver, allocator)
				if vm.comptime_aborted || vm.test_failed do return true
				if !ok do break
				call_arg[0] = val
				_, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return true
			}
			push(vm, types.data(nil, nil))
			return true
		case "reduce", "reduceOpt":
			is_opt_ret := method_name == "reduceOpt"
			first, has_first := iter_pull_next(vm, receiver, allocator)
			if vm.comptime_aborted || vm.test_failed do return true
			if !has_first {
				if is_opt_ret {
					push(vm, alloc_none_variant(vm))
					return true
				}
				assert_msg(false, "Iterator.reduce on empty iterator", vm, allocator)
				return true
			}
			acc := first
			pair := [2]types.Data{}
			step_mark := gc_mark_root_point(vm)
			for {
				gc_restore_roots(vm, step_mark)
				gc_push_root(vm, acc)
				val, ok := iter_pull_next(vm, receiver, allocator)
				if vm.comptime_aborted || vm.test_failed do return true
				if !ok do break
				pair[0] = acc
				pair[1] = val
				next_acc, ok_c := eval_callable_sync(vm, args[0], pair[:], allocator)
				if !ok_c do return true
				acc = next_acc
			}
			push(vm, alloc_some_variant(vm, acc) if is_opt_ret else acc)
			return true
		case "count":
			cnt: i64 = 0
			call_arg := [1]types.Data{}
			for {
				val, ok := iter_pull_next(vm, receiver, allocator)
				if vm.comptime_aborted || vm.test_failed do return true
				if !ok do break
				call_arg[0] = val
				keep, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return true
				if utils.to_bool(keep.value) {
					cnt += 1
				}
			}
			push(vm, types.data(cnt, nil))
			return true
		case "exists":
			call_arg := [1]types.Data{}
			for {
				val, ok := iter_pull_next(vm, receiver, allocator)
				if vm.comptime_aborted || vm.test_failed do return true
				if !ok do break
				call_arg[0] = val
				hit, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return true
				if utils.to_bool(hit.value) {
					push(vm, types.data(true, nil))
					return true
				}
			}
			push(vm, types.data(false, nil))
			return true
		case "forall":
			call_arg := [1]types.Data{}
			for {
				val, ok := iter_pull_next(vm, receiver, allocator)
				if vm.comptime_aborted || vm.test_failed do return true
				if !ok do break
				call_arg[0] = val
				ok_v, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return true
				if !utils.to_bool(ok_v.value) {
					push(vm, types.data(false, nil))
					return true
				}
			}
			push(vm, types.data(true, nil))
			return true
		case "find":
			call_arg := [1]types.Data{}
			for {
				val, ok := iter_pull_next(vm, receiver, allocator)
				if vm.comptime_aborted || vm.test_failed do return true
				if !ok do break
				gc_push_root(vm, val)
				call_arg[0] = val
				hit, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok_c do return true
				if utils.to_bool(hit.value) {
					push(vm, alloc_some_variant(vm, val))
					return true
				}
			}
			push(vm, alloc_none_variant(vm))
			return true
		case "contains":
			for {
				val, ok := iter_pull_next(vm, receiver, allocator)
				if vm.comptime_aborted || vm.test_failed do return true
				if !ok do break
				if data_equals(vm, val, args[0]) {
					push(vm, types.data(true, nil))
					return true
				}
			}
			push(vm, types.data(false, nil))
			return true
		case "mkString":
			sep := utils.to_string(args[0].value)
			b := strings.builder_make(allocator)
			first := true
			for {
				val, ok := iter_pull_next(vm, receiver, allocator)
				if vm.comptime_aborted || vm.test_failed do return true
				if !ok do break
				if !first do strings.write_string(&b, sep)
				first = false
				format_data_into(vm, &b, val, allocator)
			}
			push(vm, types.Data{kind = string, value = strings.to_string(b)})
			return true
		}
	}

	if arity == 2 && (method_name == "foldLeft" || method_name == "fold") {
		acc := args[0]
		pair := [2]types.Data{}
		step_mark := gc_mark_root_point(vm)
		for {
			gc_restore_roots(vm, step_mark)
			gc_push_root(vm, acc)
			val, ok := iter_pull_next(vm, receiver, allocator)
			if vm.comptime_aborted || vm.test_failed do return true
			if !ok do break
			pair[0] = acc
			pair[1] = val
			next_acc, ok_c := eval_callable_sync(vm, args[1], pair[:], allocator)
			if !ok_c do return true
			acc = next_acc
		}
		push(vm, acc)
		return true
	}

	if arity == 3 && method_name == "mkString" {
		prefix := utils.to_string(args[0].value)
		sep := utils.to_string(args[1].value)
		suffix := utils.to_string(args[2].value)
		b := strings.builder_make(allocator)
		strings.write_string(&b, prefix)
		first := true
		for {
			val, ok := iter_pull_next(vm, receiver, allocator)
			if vm.comptime_aborted || vm.test_failed do return true
			if !ok do break
			if !first do strings.write_string(&b, sep)
			first = false
			format_data_into(vm, &b, val, allocator)
		}
		strings.write_string(&b, suffix)
		push(vm, types.Data{kind = string, value = strings.to_string(b)})
		return true
	}

	return false
}

// ============================================================================
// `Ordering#Module` & `Ordering#*` Composable Comparators
// ============================================================================

alloc_ordering_variant :: proc(vm: ^VM, tag: string, fields: []types.Data) -> types.Data {
	v := alloc_variant_raw(vm, tag, len(fields))
	for f, idx in fields {
		v.fields[idx] = f
	}
	id := alloc_heap_obj(vm, v)
	return types.Data{kind = types.ref, value = types.ref(id)}
}

is_ordering_instance_tag :: proc(tag: string) -> bool {
	return tag == "Ordering#Natural" || tag == "Ordering#Reverse" || tag == "Ordering#By" || tag == "Ordering#Then" || tag == "Ordering#FromLess"
}

handle_ordering_module_get_member :: proc(vm: ^VM, member: string) -> bool {
	switch member {
	case "natural", "apply", "of":
		push(vm, alloc_ordering_variant(vm, "Ordering#Natural", nil))
		return false
	case "reverse":
		push(vm, alloc_ordering_variant(vm, "Ordering#Reverse", nil))
		return false
	case "toString":
		push(vm, types.Data{kind = string, value = "Ordering"})
		return false
	}
	fmt.eprintfln("Unknown Ordering member '%s'", member)
	vm_fatal_exit(vm)
}

handle_ordering_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		return handle_ordering_module_get_member(vm, method_name)
	}
	if arity == 1 {
		switch method_name {
		case "by":
			push(vm, alloc_ordering_variant(vm, "Ordering#By", args[:1]))
			return false
		case "reverse":
			push(vm, alloc_ordering_variant(vm, "Ordering#Reverse", args[:1]))
			return false
		case "fromLessThan", "apply", "of":
			push(vm, alloc_ordering_variant(vm, "Ordering#FromLess", args[:1]))
			return false
		}
	}
	if arity == 2 {
		switch method_name {
		case "by":
			push(vm, alloc_ordering_variant(vm, "Ordering#By", args[:2]))
			return false
		case "compare":
			cmp := compare_data_natural(vm, args[0], args[1], allocator)
			push(vm, types.data(i64(cmp), nil))
			return false
		}
	}
	fmt.eprintfln("Unknown Ordering method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

handle_ordering_instance_get_member :: proc(vm: ^VM, receiver: types.Data, member: string) -> bool {
	switch member {
	case "reverse":
		fields := [1]types.Data{receiver}
		push(vm, alloc_ordering_variant(vm, "Ordering#Reverse", fields[:]))
		return false
	case "toString":
		push(vm, types.Data{kind = string, value = "Ordering"})
		return false
	}
	fmt.eprintfln("Unknown Ordering instance member '%s'", member)
	vm_fatal_exit(vm)
}

handle_ordering_instance_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		return handle_ordering_instance_get_member(vm, receiver, method_name)
	}
	if arity == 1 {
		switch method_name {
		case "thenBy":
			by_ord := alloc_ordering_variant(vm, "Ordering#By", args[:1])
			pair := [2]types.Data{receiver, by_ord}
			push(vm, alloc_ordering_variant(vm, "Ordering#Then", pair[:]))
			return false
		case "andThen":
			pair := [2]types.Data{receiver, args[0]}
			push(vm, alloc_ordering_variant(vm, "Ordering#Then", pair[:]))
			return false
		}
	}
	if arity == 2 {
		cmp, ok := eval_ordering_compare(vm, receiver, args[0], args[1], allocator)
		if !ok do return false
		switch method_name {
		case "compare", "apply":
			push(vm, types.data(i64(cmp), nil))
			return false
		case "lt":
			push(vm, types.data(cmp < 0, nil))
			return false
		case "lteq", "le":
			push(vm, types.data(cmp <= 0, nil))
			return false
		case "gt":
			push(vm, types.data(cmp > 0, nil))
			return false
		case "gteq", "ge":
			push(vm, types.data(cmp >= 0, nil))
			return false
		case "equiv", "eq":
			push(vm, types.data(cmp == 0, nil))
			return false
		case "min":
			push(vm, args[0] if cmp <= 0 else args[1])
			return false
		case "max":
			push(vm, args[0] if cmp >= 0 else args[1])
			return false
		}
	}
	fmt.eprintfln("Unknown Ordering instance method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// Universal `concat` (`++` operator) for Collections, Bytes, Strings & Iterators
// ============================================================================

extract_iterable_elems :: proc(vm: ^VM, d: types.Data, allocator: mem.Allocator) -> ([]types.Data, bool) {
	if d.kind == types.ref {
		if obj, exists := heap_lookup(vm, i64(d.value.(types.ref))); exists {
			#partial switch x in obj {
			case ^heap.List:
				return x[:], true
			case ^heap.Array:
				return x[:], true
			case ^heap.ArrayBuffer:
				return x.elems[:], true
			case ^heap.Deque:
				return deque_to_slice(x, allocator), true
			case ^heap.Iterator:
				dyn, ok := drain_iterator_to_dynamic(vm, d, allocator)
				if !ok do return nil, false
				return dyn[:], true
			}
		}
	}
	if it_ref, ok_it := to_iterator_data(vm, d, allocator); ok_it {
		dyn, ok := drain_iterator_to_dynamic(vm, it_ref, allocator)
		if !ok do return nil, false
		return dyn[:], true
	}
	return nil, false
}

try_eval_universal_concat :: proc(vm: ^VM, lhs: types.Data, rhs: types.Data, allocator: mem.Allocator) -> (types.Data, bool) {
	if lhs.kind == string {
		s1 := utils.to_string(lhs.value)
		s2 := format_data(vm, rhs, allocator)
		return types.Data{kind = string, value = strings.concatenate({s1, s2}, allocator)}, true
	}
	if lhs.kind != types.ref {
		return types.Data{}, false
	}
	obj, exists := heap_lookup(vm, i64(lhs.value.(types.ref)))
	if !exists do return types.Data{}, false

	#partial switch x in obj {
	case ^heap.Iterator:
		rhs_it, ok := to_iterator_data(vm, rhs, allocator)
		assert_msg(ok, "'++' on Iterator expects an Iterable or Iterator on the right-hand side", vm, allocator)
		it, r := alloc_iterator_obj(vm, .Concat)
		it.src = lhs
		it.aux = rhs_it
		return r, true

	case ^heap.List:
		rhs_elems, ok := extract_iterable_elems(vm, rhs, allocator)
		assert_msg(ok, "'++' on List expects an Iterable on the right-hand side", vm, allocator)
		out := make([]types.Data, len(x) + len(rhs_elems), allocator)
		copy(out[:len(x)], x[:])
		copy(out[len(x):], rhs_elems)
		return make_list_from_slice(vm, out), true

	case ^heap.Array:
		rhs_elems, ok := extract_iterable_elems(vm, rhs, allocator)
		assert_msg(ok, "'++' on Array expects an Iterable on the right-hand side", vm, allocator)
		out := make([]types.Data, len(x) + len(rhs_elems), allocator)
		copy(out[:len(x)], x[:])
		copy(out[len(x):], rhs_elems)
		return make_array_from_slice(vm, out), true

	case ^heap.ArrayBuffer:
		rhs_elems, ok := extract_iterable_elems(vm, rhs, allocator)
		assert_msg(ok, "'++' on ArrayBuffer expects an Iterable on the right-hand side", vm, allocator)
		out := make([]types.Data, len(x.elems) + len(rhs_elems), allocator)
		copy(out[:len(x.elems)], x.elems[:])
		copy(out[len(x.elems):], rhs_elems)
		return make_array_buffer_from_slice(vm, out), true

	case ^heap.Deque:
		rhs_elems, ok := extract_iterable_elems(vm, rhs, allocator)
		assert_msg(ok, "'++' on Deque expects an Iterable on the right-hand side", vm, allocator)
		dq, dr := alloc_deque_obj(vm, x.count + len(rhs_elems))
		for i in 0 ..< x.count {
			deque_push_back(dq, deque_get(x, i))
		}
		for el in rhs_elems {
			deque_push_back(dq, el)
		}
		return dr, true

	case ^heap.Set:
		_, dst_r := clone_set_obj(vm, x, x.is_mutable)
		dst_s := heap_at(vm, i64(dst_r.value.(types.ref))).(^heap.Set)
		rhs_elems, ok := extract_iterable_elems(vm, rhs, allocator)
		assert_msg(ok, "'++' on Set expects an Iterable on the right-hand side", vm, allocator)
		for el in rhs_elems {
			_ = set_add_internal(vm, dst_s, el)
		}
		return dst_r, true

	case ^heap.Map:
		_, dst_r := clone_map_obj(vm, x, x.is_mutable)
		dst_m := heap_at(vm, i64(dst_r.value.(types.ref))).(^heap.Map)
		if rhs.kind == types.ref {
			if rm, is_rm := heap_at(vm, i64(rhs.value.(types.ref))).(^heap.Map); is_rm {
				for e in rm.entries {
					if e.active {
						_, _ = map_put_internal(vm, dst_m, e.key, e.value)
					}
				}
				return dst_r, true
			}
		}
		rhs_elems, ok := extract_iterable_elems(vm, rhs, allocator)
		assert_msg(ok, "'++' on Map expects a Map or Iterable[(K, V)] on the right-hand side", vm, allocator)
		for el in rhs_elems {
			k, v := extract_tuple2(vm, el, allocator)
			_, _ = map_put_internal(vm, dst_m, k, v)
		}
		return dst_r, true

	case ^heap.Bytes:
		assert_msg(rhs.kind == types.ref, "'++' on Bytes expects Bytes", vm, allocator)
		rb, is_rb := heap_at(vm, i64(rhs.value.(types.ref))).(^heap.Bytes)
		assert_msg(is_rb, "'++' on Bytes expects Bytes", vm, allocator)
		out := make([]u8, len(x) + len(rb), allocator)
		copy(out[:len(x)], x[:])
		copy(out[len(x):], rb[:])
		return make_bytes_from_slice(vm, out), true
	}
	return types.Data{}, false
}
