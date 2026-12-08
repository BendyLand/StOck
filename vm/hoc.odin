package vm

import "base:builtin"
import "core:mem"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Flat VM-Native Higher-Order Loop Continuations (Zero Host-Stack Re-Entry)
// ============================================================================

MAX_HOC_NESTING :: 8192

HocOp :: enum u8 {
	SeqMap,
	SeqFilter,
	SeqFlatMap,
	SeqForeach,
	SeqFoldLeft,
	SeqFoldRight,
	SeqReduce,
	SeqExists,
	SeqForall,
	SeqCount,
	SeqFind,
	SeqTakeWhile,
	SeqDropWhile,
	SeqPartition,
	OptMap,
	OptFlatMap,
	OptFilter,
	OptBool,
	OptForeach,
	ResMap,
	ResMapErr,
	ResPassthrough,
	ResForeach,
	ResBool,
}

HocState :: struct {
	op:          HocOp,
	seq_kind:    SeqKind,
	resume_pc:   int,
	caller_pc:   int,
	closure:     ^heap.Closure,
	closure_ref: i64,
	param_arity: int,
	elems:       []types.Data,
	out_slice:   []types.Data,
	out_dyn:     [dynamic]types.Data,
	out_dyn2:    [dynamic]types.Data,
	acc:         types.Data,
	count:       i64,
	idx:         int,
}

get_closure_arity_cached :: #force_inline proc(vm: ^VM, cl: ^heap.Closure) -> int {
	if cl.cached_arity != 0 {
		return -1 if cl.cached_arity < 0 else int(cl.cached_arity) - 1
	}
	ar := closure_param_arity(vm, int(cl.func_pc))
	cl.cached_arity = -1 if ar < 0 else i32(ar + 1)
	return ar
}

resolve_hoc_callable :: #force_inline proc(vm: ^VM, fn_val: types.Data, allocator: mem.Allocator) -> (^heap.Closure, i64) {
	assert_msg(fn_val.kind == types.ref, "Higher-order function argument is not callable", vm, allocator)
	ref := i64(fn_val.value.(types.ref))
	obj, exists := heap_lookup(vm, ref)
	assert_msg(exists, "Invalid closure reference", vm, allocator)
	closure, is_cl := obj.(^heap.Closure)
	assert_msg(is_cl && closure != nil, "Higher-order function argument is not a closure", vm, allocator)
	return closure, ref
}

push_hoc_arg1 :: #force_inline proc(vm: ^VM, arg: types.Data, param_arity: int) {
	if param_arity > 1 && arg.kind == types.ref {
		if tv, is_tv := heap_at(vm, i64(arg.value.(types.ref))).(^heap.Variant); is_tv && tv.tag == "$Tuple" && len(tv.fields) == param_arity {
			for f in tv.fields {
				push(vm, f)
			}
			return
		}
	}
	push(vm, arg)
}

check_hoc_depth :: #force_inline proc(vm: ^VM, allocator: mem.Allocator) -> bool {
	limit := min(MAX_HOC_NESTING, max(64, effective_call_depth_limit(vm) / 2))
	if len(vm.hoc_stack) >= limit {
		_ = raise_stack_overflow(vm, "native callback nesting", effective_call_depth_limit(vm), allocator)
		return false
	}
	return true
}

// Dispatches a single-shot higher-order callback (`Option` / `Result` combinators)
// onto the VM frame stack without re-entering `exec_vm_until` on the Odin host stack.
start_single_hoc :: proc(
	vm: ^VM,
	op: HocOp,
	fn_val: types.Data,
	arg: types.Data,
	saved_acc: types.Data,
	allocator: mem.Allocator,
) -> bool {
	if !check_hoc_depth(vm, allocator) {
		return true
	}
	cl, cl_ref := resolve_hoc_callable(vm, fn_val, allocator)
	par := get_closure_arity_cached(vm, cl)
	caller_next_pc := vm.pc + 1
	append(&vm.hoc_stack, HocState{
		op          = op,
		resume_pc   = caller_next_pc,
		caller_pc   = caller_next_pc,
		closure     = cl,
		closure_ref = cl_ref,
		param_arity = par,
		acc         = saved_acc,
	})
	hoc_idx := len(vm.hoc_stack)
	push_hoc_arg1(vm, arg, par)
	push_call_frame(vm, len(vm.program), cl, cl_ref, caller_next_pc, hoc_idx)
	vm.pc = int(cl.func_pc)
	return true
}

// Dispatches a sequence higher-order loop (`List`, `Array`, `ArrayBuffer`) onto
// the flat VM continuation stack if `method_name`/`arity` is a supported combinator.
// Returns `(jumped, handled)`.
try_start_seq_hoc :: proc(
	vm: ^VM,
	elems_in: []types.Data,
	kind: SeqKind,
	method_name: string,
	arity: int,
	args: []types.Data,
	allocator: mem.Allocator,
) -> (jumped: bool, handled: bool) {
	n := len(elems_in)

	if arity == 1 {
		op: HocOp
		switch method_name {
		case "map":       op = .SeqMap
		case "filter":    op = .SeqFilter
		case "flatMap":   op = .SeqFlatMap
		case "foreach":   op = .SeqForeach
		case "reduce":    op = .SeqReduce
		case "exists":    op = .SeqExists
		case "forall":    op = .SeqForall
		case "count":     op = .SeqCount
		case "find":      op = .SeqFind
		case "takeWhile": op = .SeqTakeWhile
		case "dropWhile": op = .SeqDropWhile
		case "partition": op = .SeqPartition
		case:
			return false, false
		}

		// Validate callable upfront even on empty sequences
		if op == .SeqReduce {
			assert_msg(n > 0, "reduce on empty sequence", vm, allocator)
			if n == 1 {
				_, _ = resolve_hoc_callable(vm, args[0], allocator)
				push(vm, elems_in[0])
				return false, true
			}
		}

		if n == 0 {
			_, _ = resolve_hoc_callable(vm, args[0], allocator)
			switch op {
			case .SeqMap, .SeqFilter, .SeqFlatMap, .SeqTakeWhile, .SeqDropWhile:
				push(vm, wrap_seq_slice(vm, nil, kind))
			case .SeqPartition:
				push(vm, alloc_tuple2(vm, wrap_seq_slice(vm, nil, kind), wrap_seq_slice(vm, nil, kind)))
			case .SeqForeach:
				push(vm, types.data(nil, nil))
			case .SeqExists:
				push(vm, types.data(false, nil))
			case .SeqForall:
				push(vm, types.data(true, nil))
			case .SeqCount:
				push(vm, types.data(i64(0), nil))
			case .SeqFind:
				push(vm, alloc_none_variant(vm))
			case .SeqReduce, .SeqFoldLeft, .SeqFoldRight,
			     .OptMap, .OptFlatMap, .OptFilter, .OptBool, .OptForeach,
			     .ResMap, .ResMapErr, .ResPassthrough, .ResForeach, .ResBool:
			}
			return false, true
		}

		if !check_hoc_depth(vm, allocator) {
			return true, true
		}
		cl, cl_ref := resolve_hoc_callable(vm, args[0], allocator)
		par := get_closure_arity_cached(vm, cl)

		elems := make([]types.Data, n, allocator)
		copy(elems, elems_in)

		caller_next_pc := vm.pc + 1
		hs := HocState{
			op          = op,
			seq_kind    = kind,
			resume_pc   = caller_next_pc,
			caller_pc   = caller_next_pc,
			closure     = cl,
			closure_ref = cl_ref,
			param_arity = par,
			elems       = elems,
			idx         = 0,
		}

		#partial switch op {
		case .SeqMap:
			hs.out_slice = make([]types.Data, n, allocator)
		case .SeqFilter, .SeqFlatMap, .SeqTakeWhile:
			hs.out_dyn = make([dynamic]types.Data, 0, n, allocator)
		case .SeqPartition:
			hs.out_dyn = make([dynamic]types.Data, 0, n, allocator)
			hs.out_dyn2 = make([dynamic]types.Data, 0, n, allocator)
		case .SeqReduce:
			hs.acc = elems[0]
			hs.idx = 1
		}

		append(&vm.hoc_stack, hs)
		hoc_idx := len(vm.hoc_stack)

		if op == .SeqReduce {
			push(vm, elems[0])
			push(vm, elems[1])
		} else {
			push_hoc_arg1(vm, elems[0], par)
		}
		push_call_frame(vm, len(vm.program), cl, cl_ref, caller_next_pc, hoc_idx)
		vm.pc = int(cl.func_pc)
		return true, true
	}

	if arity == 2 && (method_name == "fold" || method_name == "foldLeft" || method_name == "foldRight") {
		cl, cl_ref := resolve_hoc_callable(vm, args[1], allocator)
		if n == 0 {
			push(vm, args[0])
			return false, true
		}
		if !check_hoc_depth(vm, allocator) {
			return true, true
		}
		elems := make([]types.Data, n, allocator)
		copy(elems, elems_in)

		is_right := method_name == "foldRight"
		caller_next_pc := vm.pc + 1
		start_idx := n - 1 if is_right else 0
		append(&vm.hoc_stack, HocState{
			op          = .SeqFoldRight if is_right else .SeqFoldLeft,
			seq_kind    = kind,
			resume_pc   = caller_next_pc,
			caller_pc   = caller_next_pc,
			closure     = cl,
			closure_ref = cl_ref,
			elems       = elems,
			acc         = args[0],
			idx         = start_idx,
		})
		hoc_idx := len(vm.hoc_stack)
		if is_right {
			push(vm, elems[start_idx])
			push(vm, args[0])
		} else {
			push(vm, args[0])
			push(vm, elems[0])
		}
		push_call_frame(vm, len(vm.program), cl, cl_ref, caller_next_pc, hoc_idx)
		vm.pc = int(cl.func_pc)
		return true, true
	}

	return false, false
}

// Invoked directly inside `.Return` when a callback frame (`frame.hoc_idx > 0`) finishes.
step_hoc_continuation :: proc(vm: ^VM, hoc_idx: int, allocator: mem.Allocator) {
	ret_val := pop(vm, allocator)
	st := &vm.hoc_stack[hoc_idx - 1]

	switch st.op {
	case .OptMap:
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, alloc_some_variant(vm, ret_val))
		vm.pc = resume
		return

	case .OptFlatMap, .ResPassthrough:
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, ret_val)
		vm.pc = resume
		return

	case .OptFilter:
		resume := st.resume_pc
		rec := st.acc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, rec if utils.to_bool(ret_val.value) else alloc_none_variant(vm))
		vm.pc = resume
		return

	case .OptBool, .ResBool:
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, types.data(utils.to_bool(ret_val.value), nil))
		vm.pc = resume
		return

	case .OptForeach, .ResForeach:
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, types.data(nil, nil))
		vm.pc = resume
		return

	case .ResMap:
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, alloc_ok_variant(vm, ret_val))
		vm.pc = resume
		return

	case .ResMapErr:
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, alloc_err_variant(vm, ret_val))
		vm.pc = resume
		return

	case .SeqMap:
		st.out_slice[st.idx] = ret_val
		st.idx += 1
		if st.idx < len(st.elems) {
			push_hoc_arg1(vm, st.elems[st.idx], st.param_arity)
			push_call_frame(vm, len(vm.program), st.closure, st.closure_ref, st.caller_pc, hoc_idx)
			vm.pc = int(st.closure.func_pc)
			return
		}
		out := st.out_slice
		kind := st.seq_kind
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, wrap_seq_slice(vm, out, kind))
		vm.pc = resume
		return

	case .SeqFilter:
		if utils.to_bool(ret_val.value) {
			append(&st.out_dyn, st.elems[st.idx])
		}
		st.idx += 1
		if st.idx < len(st.elems) {
			push_hoc_arg1(vm, st.elems[st.idx], st.param_arity)
			push_call_frame(vm, len(vm.program), st.closure, st.closure_ref, st.caller_pc, hoc_idx)
			vm.pc = int(st.closure.func_pc)
			return
		}
		out := st.out_dyn[:]
		kind := st.seq_kind
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, wrap_seq_slice(vm, out, kind))
		vm.pc = resume
		return

	case .SeqFlatMap:
		if is_opt, is_some, payload := inspect_option_data(vm, ret_val); is_opt {
			if is_some {
				append(&st.out_dyn, payload)
			}
		} else if ret_val.kind == types.ref {
			if sobj, ex := heap_lookup(vm, i64(ret_val.value.(types.ref))); ex {
				#partial switch sx in sobj {
				case ^heap.List:
					append(&st.out_dyn, ..sx[:])
				case ^heap.Array:
					append(&st.out_dyn, ..sx[:])
				case ^heap.ArrayBuffer:
					append(&st.out_dyn, ..sx.elems[:])
				}
			}
		}
		st.idx += 1
		if st.idx < len(st.elems) {
			push_hoc_arg1(vm, st.elems[st.idx], st.param_arity)
			push_call_frame(vm, len(vm.program), st.closure, st.closure_ref, st.caller_pc, hoc_idx)
			vm.pc = int(st.closure.func_pc)
			return
		}
		out := st.out_dyn[:]
		kind := st.seq_kind
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, wrap_seq_slice(vm, out, kind))
		vm.pc = resume
		return

	case .SeqForeach:
		st.idx += 1
		if st.idx < len(st.elems) {
			push_hoc_arg1(vm, st.elems[st.idx], st.param_arity)
			push_call_frame(vm, len(vm.program), st.closure, st.closure_ref, st.caller_pc, hoc_idx)
			vm.pc = int(st.closure.func_pc)
			return
		}
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, types.data(nil, nil))
		vm.pc = resume
		return

	case .SeqFoldLeft, .SeqReduce:
		st.acc = ret_val
		st.idx += 1
		if st.idx < len(st.elems) {
			push(vm, st.acc)
			push(vm, st.elems[st.idx])
			push_call_frame(vm, len(vm.program), st.closure, st.closure_ref, st.caller_pc, hoc_idx)
			vm.pc = int(st.closure.func_pc)
			return
		}
		final_acc := st.acc
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, final_acc)
		vm.pc = resume
		return

	case .SeqFoldRight:
		st.acc = ret_val
		st.idx -= 1
		if st.idx >= 0 {
			push(vm, st.elems[st.idx])
			push(vm, st.acc)
			push_call_frame(vm, len(vm.program), st.closure, st.closure_ref, st.caller_pc, hoc_idx)
			vm.pc = int(st.closure.func_pc)
			return
		}
		final_acc := st.acc
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, final_acc)
		vm.pc = resume
		return

	case .SeqExists:
		if utils.to_bool(ret_val.value) {
			resume := st.resume_pc
			_ = builtin.pop(&vm.hoc_stack)
			push(vm, types.data(true, nil))
			vm.pc = resume
			return
		}
		st.idx += 1
		if st.idx < len(st.elems) {
			push_hoc_arg1(vm, st.elems[st.idx], st.param_arity)
			push_call_frame(vm, len(vm.program), st.closure, st.closure_ref, st.caller_pc, hoc_idx)
			vm.pc = int(st.closure.func_pc)
			return
		}
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, types.data(false, nil))
		vm.pc = resume
		return

	case .SeqForall:
		if !utils.to_bool(ret_val.value) {
			resume := st.resume_pc
			_ = builtin.pop(&vm.hoc_stack)
			push(vm, types.data(false, nil))
			vm.pc = resume
			return
		}
		st.idx += 1
		if st.idx < len(st.elems) {
			push_hoc_arg1(vm, st.elems[st.idx], st.param_arity)
			push_call_frame(vm, len(vm.program), st.closure, st.closure_ref, st.caller_pc, hoc_idx)
			vm.pc = int(st.closure.func_pc)
			return
		}
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, types.data(true, nil))
		vm.pc = resume
		return

	case .SeqCount:
		if utils.to_bool(ret_val.value) {
			st.count += 1
		}
		st.idx += 1
		if st.idx < len(st.elems) {
			push_hoc_arg1(vm, st.elems[st.idx], st.param_arity)
			push_call_frame(vm, len(vm.program), st.closure, st.closure_ref, st.caller_pc, hoc_idx)
			vm.pc = int(st.closure.func_pc)
			return
		}
		cnt := st.count
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, types.data(cnt, nil))
		vm.pc = resume
		return

	case .SeqFind:
		if utils.to_bool(ret_val.value) {
			found := st.elems[st.idx]
			resume := st.resume_pc
			_ = builtin.pop(&vm.hoc_stack)
			push(vm, alloc_some_variant(vm, found))
			vm.pc = resume
			return
		}
		st.idx += 1
		if st.idx < len(st.elems) {
			push_hoc_arg1(vm, st.elems[st.idx], st.param_arity)
			push_call_frame(vm, len(vm.program), st.closure, st.closure_ref, st.caller_pc, hoc_idx)
			vm.pc = int(st.closure.func_pc)
			return
		}
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, alloc_none_variant(vm))
		vm.pc = resume
		return

	case .SeqTakeWhile:
		if !utils.to_bool(ret_val.value) {
			out := st.out_dyn[:]
			kind := st.seq_kind
			resume := st.resume_pc
			_ = builtin.pop(&vm.hoc_stack)
			push(vm, wrap_seq_slice(vm, out, kind))
			vm.pc = resume
			return
		}
		append(&st.out_dyn, st.elems[st.idx])
		st.idx += 1
		if st.idx < len(st.elems) {
			push_hoc_arg1(vm, st.elems[st.idx], st.param_arity)
			push_call_frame(vm, len(vm.program), st.closure, st.closure_ref, st.caller_pc, hoc_idx)
			vm.pc = int(st.closure.func_pc)
			return
		}
		out := st.out_dyn[:]
		kind := st.seq_kind
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, wrap_seq_slice(vm, out, kind))
		vm.pc = resume
		return

	case .SeqDropWhile:
		if !utils.to_bool(ret_val.value) {
			rem := st.elems[st.idx:]
			kind := st.seq_kind
			resume := st.resume_pc
			_ = builtin.pop(&vm.hoc_stack)
			push(vm, wrap_seq_slice(vm, rem, kind))
			vm.pc = resume
			return
		}
		st.idx += 1
		if st.idx < len(st.elems) {
			push_hoc_arg1(vm, st.elems[st.idx], st.param_arity)
			push_call_frame(vm, len(vm.program), st.closure, st.closure_ref, st.caller_pc, hoc_idx)
			vm.pc = int(st.closure.func_pc)
			return
		}
		kind := st.seq_kind
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, wrap_seq_slice(vm, nil, kind))
		vm.pc = resume
		return

	case .SeqPartition:
		if utils.to_bool(ret_val.value) {
			append(&st.out_dyn, st.elems[st.idx])
		} else {
			append(&st.out_dyn2, st.elems[st.idx])
		}
		st.idx += 1
		if st.idx < len(st.elems) {
			push_hoc_arg1(vm, st.elems[st.idx], st.param_arity)
			push_call_frame(vm, len(vm.program), st.closure, st.closure_ref, st.caller_pc, hoc_idx)
			vm.pc = int(st.closure.func_pc)
			return
		}
		yes := st.out_dyn[:]
		no := st.out_dyn2[:]
		kind := st.seq_kind
		resume := st.resume_pc
		_ = builtin.pop(&vm.hoc_stack)
		push(vm, alloc_tuple2(vm, wrap_seq_slice(vm, yes, kind), wrap_seq_slice(vm, no, kind)))
		vm.pc = resume
		return
	}
}
