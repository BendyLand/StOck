package vm

import "base:builtin"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import "../heap"
import inst "../instructions"
import "../ops"
import "../types"
import "../utils"

STACK_LIMIT :: 4096
VariantObj :: heap.Variant
StructObj :: heap.Struct

CallFrame :: struct {
	return_pc:   int,
	ret_sp:      int,
	locals_base: int,
	locals_len:  int,
	hoc_idx:     int,
	env:         ^heap.Closure,
	env_ref:     i64,
	// pc + 1 of the instruction in the caller frame that re-entered the
	// interpreter from native code (0 = not a native re-entry). Used for backtraces.
	native_caller_pc: int,
}

VM :: struct {
	program:               ^[dynamic]^inst.Instruction,
	methods:               map[string]int,
	const_pool:            []heap.ConstEntry,
	comptime_mode:         bool,
	comptime_aborted:      bool,
	comptime_step_limit:   int,
	executed_steps:        int,
	effective_step_limit:  int,
	keep_alive_after_halt: bool,
	pc:                    int,
	sp:                    int,
	stack:                 [dynamic]types.Data,
	frames:                [dynamic]CallFrame,
	memory:                [dynamic]types.Data,
	heap:                  heap.Heap,
	gc_threshold:          int,
	gc_inhibit:            int,
	temp_roots:            [dynamic]types.Data,
	symbols:               map[string]int,
	next_slot:             int,
	stdin_override:        Maybe(string),
	capture_stdout:        bool,
	captured_stdout:       [dynamic]u8,
	in_streams:            [dynamic]InputStream,
	out_streams:           [dynamic]OutputStream,
	program_args:          []string,
	rng_state:             u64,
	rng_seeded:            bool,
	test_mode:             bool,
	test_failed:           bool,
	test_failure_msg:      string,
	max_call_depth:        int, // 0 = resolve lazily (DEFAULT_MAX_CALL_DEPTH / STOCK_MAX_CALL_DEPTH)
	max_operand_depth:     int,
	const_cache:           []types.Data,
	const_cached:          []bool,
	const_cacheable:       []u8, // 0 = unknown, 1 = cacheable, 2 = non-cacheable
	locals:                [dynamic]types.Data,
	locals_top:            int,
	hoc_stack:             [dynamic]HocState,
	pinned_refs:           [dynamic]i64,
	variant_pool:          [dynamic]^VariantObj,
	struct_pool:           [dynamic]^StructObj,
	gc_marked:             [dynamic]bool,
	gc_worklist:           [dynamic]i64,
	decoded:               []DecodedInst,
	profile_vm:            bool,
	gc_runs:               i64,
	gc_ns:                 i64,
	op_counts:             [82]i64,
}

push_call_frame :: #force_inline proc(
	vm: ^VM,
	return_pc: int,
	env: ^heap.Closure = nil,
	env_ref: i64 = 0,
	native_caller_pc: int = 0,
	hoc_idx: int = 0,
) {
	append(&vm.frames, CallFrame{
		return_pc        = return_pc,
		ret_sp           = -1,
		locals_base      = vm.locals_top,
		locals_len       = 0,
		hoc_idx          = hoc_idx,
		env              = env,
		env_ref          = env_ref,
		native_caller_pc = native_caller_pc,
	})
}

pop_call_frame :: #force_inline proc(vm: ^VM) -> CallFrame {
	f := builtin.pop(&vm.frames)
	vm.locals_top = f.locals_base
	return f
}

frame_store_local :: #force_inline proc(vm: ^VM, slot: int, val: types.Data) {
	frame := &vm.frames[len(vm.frames) - 1]
	idx := frame.locals_base + slot
	if slot < frame.locals_len {
		vm.locals[idx] = val
		return
	}
	needed_top := idx + 1
	old_top := vm.locals_top
	if needed_top > len(vm.locals) {
		resize(&vm.locals, max(needed_top, max(256, len(vm.locals) * 2)))
	}
	for k in old_top ..< idx {
		vm.locals[k] = types.Data{}
	}
	vm.locals[idx] = val
	frame.locals_len = slot + 1
	vm.locals_top = needed_top
}

lookup_method_pc :: #force_inline proc(vm: ^VM, p1, p2, p3: string) -> (int, bool) {
	total := len(p1) + len(p2) + len(p3)
	buf: [256]u8
	if total <= len(buf) {
		copy(buf[:len(p1)], p1)
		copy(buf[len(p1) : len(p1) + len(p2)], p2)
		copy(buf[len(p1) + len(p2) : total], p3)
		pc, ok := vm.methods[string(buf[:total])]
		return pc, ok
	}
	pc, ok := vm.methods[fmt.tprintf("%s%s%s", p1, p2, p3)]
	return pc, ok
}

parse_invoke_spec :: #force_inline proc(spec: string) -> (string, int, bool) {
	n := len(spec)
	// Fast path for single-digit arity ("name:0" .. "name:9") — >99% of calls
	if n >= 3 && spec[n - 2] == ':' {
		d := spec[n - 1]
		if d >= '0' && d <= '9' {
			return spec[:n - 2], int(d - '0'), true
		}
	}
	colon := strings.last_index_byte(spec, ':')
	if colon <= 0 {
		return "", 0, false
	}
	arity, ok := strconv.parse_int(spec[colon + 1:])
	return spec[:colon], arity, ok
}


push :: #force_inline proc(vm: ^VM, val: types.Data) {
	// Operand-stack overflow is detected (with a backtrace) by `check_stack_limits` at the next step.
	if vm.sp >= len(vm.stack) {
		append(&vm.stack, val)
	} else {
		vm.stack[vm.sp] = val
	}
	vm.sp += 1
}

pop :: proc(vm: ^VM, arena: mem.Allocator) -> types.Data {
	assert_msg(vm.sp > 0, "Nothing to pop.", vm, arena)
	vm.sp -= 1
	return vm.stack[vm.sp]
}

pop_call_args :: #force_inline proc(
	vm: ^VM,
	arity: int,
	buf: ^[8]types.Data,
	allocator: mem.Allocator,
) -> (receiver: types.Data, args: []types.Data) {
	args = buf[:arity] if arity <= len(buf^) else make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	receiver = pop(vm, allocator)
	return receiver, args
}

alloc_struct_raw :: #force_inline proc(vm: ^VM, type_name: string) -> ^heap.Struct {
	s: ^heap.Struct
	if len(vm.struct_pool) > 0 {
		s = builtin.pop(&vm.struct_pool)
	} else {
		s = new(heap.Struct)
	}
	s.type_name = type_name
	s.has_refs = false
	s.count = 0
	return s
}

alloc_variant_raw :: #force_inline proc(vm: ^VM, tag: string, arity: int) -> ^heap.Variant {
	v: ^heap.Variant
	if n := len(vm.variant_pool); n > 0 {
		v = builtin.pop(&vm.variant_pool)
	} else {
		v = new(heap.Variant)
	}
	v.tag = tag
	if arity <= 2 {
		v.fields = v.inline[:arity]
		v.owns_fields = false
	} else {
		v.fields = make([]types.Data, arity)
		v.owns_fields = true
	}
	return v
}

alloc_heap_obj :: #force_inline proc(vm: ^VM, obj: heap.Object) -> i64 {
	if n_free := len(vm.heap.free_ids); n_free > 0 {
		id := vm.heap.free_ids[n_free - 1]
		resize(&vm.heap.free_ids, n_free - 1)
		vm.heap.slots[id] = obj
		vm.heap.live_count += 1
		return id
	}
	if len(vm.heap.slots) == 0 {
		append(&vm.heap.slots, nil)
	}
	id := i64(len(vm.heap.slots))
	append(&vm.heap.slots, obj)
	vm.heap.live_count += 1
	return id
}

heap_lookup :: #force_inline proc(vm: ^VM, id: i64) -> (heap.Object, bool) {
	if id <= 0 || id >= i64(len(vm.heap.slots)) {
		return nil, false
	}
	obj := vm.heap.slots[id]
	return obj, obj != nil
}

heap_at :: #force_inline proc(vm: ^VM, id: i64) -> heap.Object {
	if id <= 0 || id >= i64(len(vm.heap.slots)) {
		return nil
	}
	return vm.heap.slots[id]
}

destroy_vm_state :: proc(vm: ^VM) {
	destroy_vm_io(vm)
	if !vm.keep_alive_after_halt {
		delete(vm.captured_stdout)
		vm.captured_stdout = {}
	}
	delete(vm.frames)
	delete(vm.locals)
	delete(vm.hoc_stack)
	delete(vm.pinned_refs)
	delete(vm.const_cache)
	delete(vm.const_cached)
	delete(vm.const_cacheable)
	delete(vm.decoded)
	delete(vm.gc_marked)
	delete(vm.gc_worklist)
	delete(vm.symbols)
	free_all_vm_heap_objects(vm)
	for v in vm.variant_pool {
		free(v)
	}
	delete(vm.variant_pool)
	for s in vm.struct_pool {
		free(s)
	}
	delete(vm.struct_pool)
	delete(vm.heap.slots)
	delete(vm.heap.free_ids)
	delete(vm.temp_roots)
	delete(vm.memory)
	delete(vm.stack)
	vm.frames = {}
	vm.locals = {}
	vm.locals_top = 0
	vm.hoc_stack = {}
	vm.pinned_refs = {}
	vm.const_cache = nil
	vm.const_cached = nil
	vm.const_cacheable = nil
	vm.decoded = nil
	vm.gc_marked = {}
	vm.gc_worklist = {}
	vm.variant_pool = {}
	vm.struct_pool = {}
	vm.symbols = {}
	vm.heap.slots = {}
	vm.heap.free_ids = {}
	vm.heap.live_count = 0
	vm.temp_roots = {}
	vm.memory = {}
	vm.stack = {}
}

closure_param_arity :: proc(vm: ^VM, func_pc: int) -> int {
	arity := 0
	pc := func_pc
	for pc >= 0 && pc < len(vm.program) {
		op := vm.program[pc].opcode
		if op == .MarkFrameBase {
			return arity
		} else if op == .StoreLocal {
			arity += 1
			pc += 1
		} else if op == .MakeCell {
			pc += 1
		} else {
			return -1
		}
	}
	return -1
}


// Unified synchronous bytecode re-entry helper used by higher-order callbacks,
// custom `.toString` formatting, and `.SetIndex` `update` dispatch.
invoke_pc_sync :: proc(
	vm: ^VM,
	target_pc: int,
	env: ^heap.Closure,
	env_ref: i64,
	args: []types.Data,
	allocator: mem.Allocator,
	extra_root: Maybe(types.Data) = nil,
) -> (types.Data, bool) {
	if host_stack_exhausted() {
		_ = raise_stack_overflow(vm, "native callback nesting", effective_call_depth_limit(vm), allocator)
		return types.Data{}, false
	}

	root_mark := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, root_mark)
	if r, has_r := extra_root.?; has_r {
		gc_push_root(vm, r)
	}
	gc_push_roots(vm, args)

	saved_pc := vm.pc
	target_depth := len(vm.frames)
	sentinel_pc := len(vm.program)

	for a in args {
		push(vm, a)
	}
	push_call_frame(vm, sentinel_pc, env, env_ref, saved_pc + 1)
	vm.pc = target_pc
	exec_vm_until(vm, target_depth, sentinel_pc, allocator)
	vm.pc = saved_pc
	if vm.comptime_aborted || vm.test_failed {
		return types.Data{}, false
	}
	return pop(vm, allocator), true
}

eval_callable_sync :: proc(
	vm: ^VM,
	fn_val: types.Data,
	args: []types.Data,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	ref, ok := utils.to_ref(fn_val.value)
	assert_msg(ok, "Higher-order function argument is not callable", vm, allocator)
	obj, exists := heap_lookup(vm, ref)
	assert_msg(exists, "Invalid closure reference", vm, allocator)
	closure, is_cl := obj.(^heap.Closure)
	assert_msg(is_cl && closure != nil, "Higher-order function argument is not a closure", vm, allocator)

	effective_args := args
	if len(args) == 1 && args[0].kind == types.ref {
		expected_arity := get_closure_arity_cached(vm, closure)
		if expected_arity > 1 {
			if tv, is_tv := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Variant); is_tv && tv.tag == "$Tuple" && len(tv.fields) == expected_arity {
				effective_args = tv.fields[:]
			}
		}
	}
	return invoke_pc_sync(vm, int(closure.func_pc), closure, ref, effective_args, allocator, fn_val)
}

eval_method_sync :: proc(
	vm: ^VM,
	target_pc: int,
	receiver: types.Data,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	rec_arg := [1]types.Data{receiver}
	return invoke_pc_sync(vm, target_pc, nil, 0, rec_arg[:], allocator)
}

init_vm_core :: proc(vm: ^VM) {
	vm.stack = make([dynamic]types.Data, 0, 64)
	vm.memory = make([dynamic]types.Data, 0, 64)
	vm.symbols = make(map[string]int)
	vm.heap.slots = make([dynamic]heap.Object, 1, 256)
	vm.heap.free_ids = make([dynamic]i64, 0, 128)
	vm.heap.live_count = 0
	vm.temp_roots = make([dynamic]types.Data, 0, 32)
	vm.gc_threshold = INITIAL_GC_THRESHOLD
	vm.frames = make([dynamic]CallFrame, 0, 64)
	vm.locals = make([dynamic]types.Data, 256)
	vm.locals_top = 0
	vm.hoc_stack = make([dynamic]HocState, 0, 16)
	vm.pinned_refs = make([dynamic]i64, 0, 16)
	vm.variant_pool = make([dynamic]^heap.Variant, 0, 64)
	vm.struct_pool = make([dynamic]^heap.Struct, 0, 64)
	if len(vm.const_pool) > 0 {
		vm.const_cache = make([]types.Data, len(vm.const_pool))
		vm.const_cached = make([]bool, len(vm.const_pool))
		vm.const_cacheable = make([]u8, len(vm.const_pool))
	}
	decode_program(vm)
	push_call_frame(vm, -1)
	if prof, found := os.lookup_env_alloc("STOCK_PROFILE_VM", context.temp_allocator); found && prof != "" && prof != "0" {
		vm.profile_vm = true
	}
	init_vm_io(vm)
}

dump_vm_profile :: proc(vm: ^VM, wall_ns: i64) {
	total_ops: i64 = 0
	for c in vm.op_counts do total_ops += c
	fmt.eprintfln(
		"[profile] wall=%.2f ms | gc=%.2f ms (%d sweeps, peak_slots=%d, live=%d) | ops=%d",
		f64(wall_ns) / 1e6,
		f64(vm.gc_ns) / 1e6,
		vm.gc_runs,
		len(vm.heap.slots),
		vm.heap.live_count,
		total_ops,
	)
	for rank in 0 ..< 10 {
		best_i := -1
		best_c: i64 = 0
		for c, idx in vm.op_counts {
			if c > best_c {
				best_c = c
				best_i = idx
			}
		}
		if best_i < 0 do break
		fmt.eprintfln("  %-18v %10d (%.1f%%)", ops.OpCode(best_i), best_c, f64(best_c) * 100.0 / f64(max(1, total_ops)))
		vm.op_counts[best_i] = -best_c
	}
}

run_vm :: proc(vm: ^VM, allocator: mem.Allocator) {
	t_run := time.tick_now()
	init_vm_core(vm)
	defer if !vm.keep_alive_after_halt {
		destroy_vm_state(vm)
	}
	defer if vm.profile_vm {
		dump_vm_profile(vm, i64(time.duration_nanoseconds(time.tick_since(t_run))))
	}
	defer flush_all_vm_outputs(vm)

	vm.executed_steps = 0
	vm.effective_step_limit = vm.comptime_step_limit if vm.comptime_step_limit > 0 else 2_000_000

	exec_vm_until(vm, 0, len(vm.program), allocator)
}

assert_msg :: proc(cond: bool, msg: string, vm: ^VM, arena: mem.Allocator) {
	if cond {
		return
	}
	if vm.comptime_mode {
		vm.comptime_aborted = true
	}
	flush_all_vm_outputs(vm)
	fmt.eprintfln("RuntimeError: %s", msg)
	// Internal VM state dump for interpreter debugging (`STOCK_DEBUG_VM=1`).
	if dbg, found := os.lookup_env_alloc("STOCK_DEBUG_VM", context.temp_allocator); found && dbg != "" && dbg != "0" {
		fmt.eprintfln("pc:    %d", vm.pc)
		fmt.eprintfln("sp:    %d", vm.sp)
		for i in 0 ..< vm.sp {
			fmt.eprintfln("  [%d]: %v", i, vm.stack[i])
		}
		fmt.eprintln("memory:")
		for name, index in vm.symbols {
			if index < len(vm.memory) {
				fmt.eprintfln("  %q -> [%d] = %v", name, index, vm.memory[index])
			}
		}
	}
	vm_fatal_exit(vm)
}

