package vm

import "base:builtin"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

import "../heap"
import inst "../instructions"
import "../ops"
import "../types"
import "../utils"

STACK_LIMIT :: 4096

CallFrame :: struct {
	return_pc: int,
	ret_sp:    int,
	slots:     [dynamic]types.Data,
	env:       ^heap.Closure,
	env_ref:   i64,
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
	slot_pool:             [dynamic][dynamic]types.Data,
	gc_marked:             [dynamic]bool,
	gc_worklist:           [dynamic]i64,
	none_singleton:        types.Data,
	has_none_singleton:    bool,
	decoded:               []DecodedInst,
	profile_vm:            bool,
	gc_runs:               i64,
	gc_ns:                 i64,
	op_counts:             [82]i64,
}

acquire_frame_slots :: #force_inline proc(vm: ^VM) -> [dynamic]types.Data {
	n := len(vm.slot_pool)
	if n > 0 {
		s := vm.slot_pool[n - 1]
		resize(&vm.slot_pool, n - 1)
		clear(&s)
		return s
	}
	return make([dynamic]types.Data, 0, 8)
}

release_frame_slots :: #force_inline proc(vm: ^VM, s: [dynamic]types.Data) {
	append(&vm.slot_pool, s)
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

push :: proc(vm: ^VM, val: types.Data) {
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

dispatch_call_value :: proc(vm: ^VM, arity: int, allocator: mem.Allocator) -> bool {
	assert_msg(vm.sp >= arity + 1, "CallValue stack underflow", vm, allocator)
	base := vm.sp - 1 - arity
	callee := vm.stack[base]
	ref, ok := utils.to_ref(callee.value)
	assert_msg(ok, "CallValue target is not callable/indexable", vm, allocator)
	obj, exists := heap_lookup(vm, ref)
	assert_msg(exists, "CallValue invalid heap reference", vm, allocator)
	#partial switch x in obj {
	case ^heap.Closure:
		for j in 0 ..< arity {
			vm.stack[base + j] = vm.stack[base + j + 1]
		}
		vm.sp -= 1
		append(&vm.frames, CallFrame{
			return_pc = vm.pc + 1,
			ret_sp    = -1,
			slots     = acquire_frame_slots(vm),
			env       = x,
			env_ref   = ref,
		})
		vm.pc = int(x.func_pc)
		return true
	case ^heap.Struct:
		// Support `obj(args...)` -> `obj.apply(args...)`!
		if pc_addr, has_apply := lookup_method_pc(vm, x.type_name, ".apply", ""); has_apply {
			append(&vm.frames, CallFrame{
				return_pc = vm.pc + 1,
				ret_sp    = -1,
				slots     = acquire_frame_slots(vm),
			})
			vm.pc = pc_addr
			return true
		}
		fmt.eprintfln("Struct %s does not define 'apply'", x.type_name)
		vm_fatal_exit(vm)
	case ^heap.Array:
		assert_msg(arity == 1, "Array indexing expects 1 argument", vm, allocator)
		idx := int(utils.to_int(pop(vm, allocator).value))
		_ = pop(vm, allocator)
		if idx < 0 || idx >= len(x) {
			fmt.eprintfln("Array index out of bounds: %d", idx)
			vm_fatal_exit(vm)
		}
		push(vm, x[idx])
		return false
	case ^heap.List:
		assert_msg(arity == 1, "List indexing expects 1 argument", vm, allocator)
		idx := int(utils.to_int(pop(vm, allocator).value))
		_ = pop(vm, allocator)
		if idx < 0 || idx >= len(x) {
			fmt.eprintfln("List index out of bounds: %d", idx)
			vm_fatal_exit(vm)
		}
		push(vm, x[idx])
		return false
	case ^heap.Bytes:
		assert_msg(arity == 1, "Bytes indexing expects 1 argument", vm, allocator)
		idx := int(utils.to_int(pop(vm, allocator).value))
		_ = pop(vm, allocator)
		if idx < 0 || idx >= len(x) {
			fmt.eprintfln("Bytes index out of bounds: %d", idx)
			vm_fatal_exit(vm)
		}
		push(vm, types.data(i64(x[idx]), nil))
		return false
	case ^heap.ArrayBuffer:
		assert_msg(arity == 1, "ArrayBuffer indexing expects 1 argument", vm, allocator)
		idx := int(utils.to_int(pop(vm, allocator).value))
		_ = pop(vm, allocator)
		if idx < 0 || idx >= len(x.elems) {
			fmt.eprintfln("ArrayBuffer index out of bounds: %d", idx)
			vm_fatal_exit(vm)
		}
		push(vm, x.elems[idx])
		return false
	case ^heap.Map:
		assert_msg(arity == 1, "Map lookup expects 1 key argument", vm, allocator)
		k := pop(vm, allocator)
		_ = pop(vm, allocator)
		val, found := map_get_opt(vm, x, k)
		assert_msg(found, "Map key not found", vm, allocator)
		push(vm, val)
		return false
	case ^heap.Set:
		assert_msg(arity == 1, "Set lookup expects 1 element argument", vm, allocator)
		el := pop(vm, allocator)
		_ = pop(vm, allocator)
		push(vm, types.data(set_contains(vm, x, el), nil))
		return false
	case ^heap.Deque:
		assert_msg(arity == 1, "Deque indexing expects 1 argument", vm, allocator)
		idx := int(utils.to_int(pop(vm, allocator).value))
		_ = pop(vm, allocator)
		if idx < 0 || idx >= x.count {
			fmt.eprintfln("Deque index out of bounds: %d", idx)
			vm_fatal_exit(vm)
		}
		push(vm, deque_get(x, idx))
		return false
	case ^heap.Variant:
		if is_bytes_module_tag(x.tag) {
			return handle_bytes_module_invoke(vm, "of", arity, allocator)
		}
		if is_collection_module_tag(x.tag) {
			return handle_collection_module_invoke(vm, x.tag, "apply", arity, allocator)
		}
		if is_utils_module_tag(x.tag) {
			return handle_utils_module_invoke(vm, x.tag, "apply", arity, allocator)
		}
		if x.tag == "DateTime#Module" {
			return handle_time_or_datetime_invoke(vm, x.tag, "apply", arity, allocator)
		}
		fmt.eprintln("CallValue unsupported variant object")
		vm_fatal_exit(vm)
	case:
		fmt.eprintln("CallValue unsupported heap object")
		vm_fatal_exit(vm)
	}
	return false
}

destroy_vm_state :: proc(vm: ^VM) {
	destroy_vm_io(vm)
	if !vm.keep_alive_after_halt {
		delete(vm.captured_stdout)
		vm.captured_stdout = {}
	}
	for &f in vm.frames {
		delete(f.slots)
	}
	delete(vm.frames)
	for s in vm.slot_pool {
		delete(s)
	}
	delete(vm.slot_pool)
	delete(vm.const_cache)
	delete(vm.const_cached)
	delete(vm.const_cacheable)
	delete(vm.decoded)
	delete(vm.gc_marked)
	delete(vm.gc_worklist)
	delete(vm.symbols)
	free_all_vm_heap_objects(vm)
	delete(vm.heap.slots)
	delete(vm.heap.free_ids)
	delete(vm.temp_roots)
	delete(vm.memory)
	delete(vm.stack)
	vm.frames = {}
	vm.slot_pool = {}
	vm.const_cache = nil
	vm.const_cached = nil
	vm.const_cacheable = nil
	vm.decoded = nil
	vm.gc_marked = {}
	vm.gc_worklist = {}
	vm.has_none_singleton = false
	vm.none_singleton = {}
	vm.symbols = {}
	vm.heap.slots = {}
	vm.heap.free_ids = {}
	vm.heap.live_count = 0
	vm.temp_roots = {}
	vm.memory = {}
	vm.stack = {}
}

variant_short_tag :: proc(tag: string) -> string {
	if hash := strings.last_index_byte(tag, '#'); hash >= 0 {
		return tag[hash + 1:]
	}
	return tag
}

variant_enum_owner :: proc(tag: string) -> (string, bool) {
	if hash := strings.last_index_byte(tag, '#'); hash > 0 {
		return tag[:hash], true
	}
	return "", false
}

short_type_name :: proc(tname: string) -> string {
	s := tname
	if strings.has_prefix(s, "object$") {
		s = s[7:]
	} else if strings.has_prefix(s, "enum$") {
		s = s[5:]
	}
	if slash := strings.last_index_byte(s, '/'); slash >= 0 {
		return s[slash + 1:]
	}
	return s
}

alloc_some_variant :: proc(vm: ^VM, inner: types.Data) -> types.Data {
	v := new(heap.Variant)
	v.tag = "Option#Some"
	v.fields = make([dynamic]types.Data, 1)
	v.fields[0] = inner
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
}

alloc_none_variant :: #force_inline proc(vm: ^VM) -> types.Data {
	if vm.has_none_singleton {
		return vm.none_singleton
	}
	v := new(heap.Variant)
	v.tag = "Option#None"
	id := alloc_heap_obj(vm, v)
	res := types.data(types.ref(id), nil)
	vm.none_singleton = res
	vm.has_none_singleton = true
	return res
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

eval_callable_sync :: proc(
	vm: ^VM,
	fn_val: types.Data,
	args: []types.Data,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	if host_stack_exhausted() {
		_ = raise_stack_overflow(vm, "native callback nesting", effective_call_depth_limit(vm), allocator)
		return types.Data{}, false
	}
	ref, ok := utils.to_ref(fn_val.value)
	assert_msg(ok, "Higher-order function argument is not callable", vm, allocator)
	obj, exists := heap_lookup(vm, ref)
	assert_msg(exists, "Invalid closure reference", vm, allocator)
	closure, is_cl := obj.(^heap.Closure)
	assert_msg(is_cl && closure != nil, "Higher-order function argument is not a closure", vm, allocator)

	root_mark := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, root_mark)
	gc_push_root(vm, fn_val)

	saved_pc := vm.pc
	target_depth := len(vm.frames)
	sentinel_pc := len(vm.program)

	effective_args := args
	if len(args) == 1 && args[0].kind == types.ref {
		expected_arity := closure_param_arity(vm, int(closure.func_pc))
		if expected_arity > 1 {
			if tv, is_tv := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Variant); is_tv && tv.tag == "$Tuple" && len(tv.fields) == expected_arity {
				effective_args = tv.fields[:]
			}
		}
	}

	gc_push_roots(vm, effective_args)
	for a in effective_args {
		push(vm, a)
	}
	append(&vm.frames, CallFrame{
		return_pc        = sentinel_pc,
		ret_sp           = -1,
		slots            = acquire_frame_slots(vm),
		env              = closure,
		env_ref          = ref,
		native_caller_pc = saved_pc + 1,
	})
	vm.pc = int(closure.func_pc)
	exec_vm_until(vm, target_depth, sentinel_pc, allocator)
	vm.pc = saved_pc
	if vm.comptime_aborted || vm.test_failed {
		return types.Data{}, false
	}
	return pop(vm, allocator), true
}

eval_method_sync :: proc(
	vm: ^VM,
	target_pc: int,
	receiver: types.Data,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	if host_stack_exhausted() {
		_ = raise_stack_overflow(vm, "native callback nesting", effective_call_depth_limit(vm), allocator)
		return types.Data{}, false
	}
	vm.gc_inhibit += 1
	defer vm.gc_inhibit -= 1

	saved_pc := vm.pc
	target_depth := len(vm.frames)
	sentinel_pc := len(vm.program)

	push(vm, receiver)
	append(&vm.frames, CallFrame{
		return_pc        = sentinel_pc,
		ret_sp           = -1,
		slots            = acquire_frame_slots(vm),
		native_caller_pc = saved_pc + 1,
	})
	vm.pc = target_pc
	exec_vm_until(vm, target_depth, sentinel_pc, allocator)
	vm.pc = saved_pc
	if vm.comptime_aborted || vm.test_failed {
		return types.Data{}, false
	}
	return pop(vm, allocator), true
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
	vm.frames = make([dynamic]CallFrame, 0, 32)
	vm.slot_pool = make([dynamic][dynamic]types.Data, 0, 32)
	if len(vm.const_pool) > 0 {
		vm.const_cache = make([]types.Data, len(vm.const_pool))
		vm.const_cached = make([]bool, len(vm.const_pool))
		vm.const_cacheable = make([]u8, len(vm.const_pool))
	}
	decode_program(vm)
	append(&vm.frames, CallFrame{return_pc = -1, ret_sp = -1, slots = acquire_frame_slots(vm)})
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

step_vm :: proc(vm: ^VM, allocator: mem.Allocator) -> bool {
	if len(vm.frames) > vm.max_call_depth || vm.sp > vm.max_operand_depth {
		if check_stack_limits(vm, allocator) {
			return true
		}
	}
	if vm.gc_inhibit == 0 && vm.heap.live_count >= vm.gc_threshold {
		collect_garbage(vm)
	}
	if vm.comptime_mode {
		vm.executed_steps += 1
		if vm.executed_steps > vm.effective_step_limit {
			vm.comptime_aborted = true
			return true
		}
	}
	return step_vm_body(vm, allocator)
}

step_vm_body :: proc(vm: ^VM, allocator: mem.Allocator) -> bool {
	instr := vm.program[vm.pc]
	op := instr.opcode
	if vm.profile_vm {
		vm.op_counts[u8(op)] += 1
	}
	switch op {
		case .Push:
			val := instr.operand.?
			push(vm, val)
		case .PushConst:
			assert_msg(instr.operand != nil, "PushConst requires pool index", vm, allocator)
			idx := int(utils.to_int(instr.operand.?.value))
			assert_msg(idx >= 0 && idx < len(vm.const_pool), "PushConst index out of bounds", vm, allocator)
			if idx < len(vm.const_cached) && vm.const_cached[idx] {
				push(vm, vm.const_cache[idx])
			} else {
				val := materialize_const(vm, idx, allocator)
				if idx < len(vm.const_cached) && is_const_cacheable(vm, idx) {
					vm.const_cache[idx] = val
					vm.const_cached[idx] = true
				}
				push(vm, val)
			}
		case .Pop:
			pop(vm, allocator)
		case .Dup:
			assert_msg(vm.sp >= 1, "Dup on empty stack", vm, allocator)
			val := vm.stack[vm.sp - 1]
			push(vm, val)
		case .Swap:
			assert_msg(vm.sp >= 2, "Swap requires 2 stack items", vm, allocator)
			a := pop(vm, allocator)
			b := pop(vm, allocator)
			push(vm, a)
			push(vm, b)
		case .Over:
			assert_msg(vm.sp >= 2, "Over requires 2 stack items", vm, allocator)
			val := vm.stack[vm.sp - 2]
			push(vm, val)
		case .Rot:
			assert_msg(vm.sp >= 3, "Rot requires 3 stack items", vm, allocator)
			a := pop(vm, allocator)
			b := pop(vm, allocator)
			c := pop(vm, allocator)
			push(vm, b)
			push(vm, a)
			push(vm, c)
		case .Neg:
			val := pop(vm, allocator)
			if val.kind == i64 {
				push(vm, types.data(-utils.to_int(val.value), nil))
			} else if val.kind == f64 {
				push(vm, types.data(-utils.to_float(val.value), nil))
			} else {
				fmt.eprintfln("Unsupported Neg on type '%v'", val.kind)
				vm_fatal_exit(vm)
			}
		case .Not:
			val := pop(vm, allocator)
			b := utils.to_bool(val.value)
			push(vm, types.data(!b, nil))
		case .BitNot:
			val := pop(vm, allocator)
			a := i64(utils.to_char(val.value)) if val.kind == rune else utils.to_int(val.value)
			push(vm, types.data(transmute(i64)(~transmute(u64)a), nil))
		case .BitAnd, .BitOr, .BitXor:
			rhs := pop(vm, allocator)
			lhs := pop(vm, allocator)
			if lhs.kind == bool && rhs.kind == bool {
				a := utils.to_bool(lhs.value)
				b := utils.to_bool(rhs.value)
				res := false
				#partial switch op {
				case .BitAnd: res = a && b
				case .BitOr:  res = a || b
				case .BitXor: res = a != b
				}
				push(vm, types.data(res, nil))
			} else {
				a := i64(utils.to_char(lhs.value)) if lhs.kind == rune else utils.to_int(lhs.value)
				b := i64(utils.to_char(rhs.value)) if rhs.kind == rune else utils.to_int(rhs.value)
				ua := transmute(u64)a
				ub := transmute(u64)b
				ures: u64 = 0
				#partial switch op {
				case .BitAnd: ures = ua & ub
				case .BitOr:  ures = ua | ub
				case .BitXor: ures = ua ~ ub
				}
				push(vm, types.data(transmute(i64)ures, nil))
			}
		case .Shl, .Shr, .UShr:
			rhs := pop(vm, allocator)
			lhs := pop(vm, allocator)
			a := i64(utils.to_char(lhs.value)) if lhs.kind == rune else utils.to_int(lhs.value)
			b := i64(utils.to_char(rhs.value)) if rhs.kind == rune else utils.to_int(rhs.value)
			sh := uint(transmute(u64)b & 63)
			res: i64 = 0
			#partial switch op {
			case .Shl:  res = transmute(i64)(transmute(u64)a << sh)
			case .Shr:  res = a >> sh
			case .UShr: res = transmute(i64)(transmute(u64)a >> sh)
			}
			push(vm, types.data(res, nil))
		case .Eq, .Neq:
			rhs := pop(vm, allocator)
			lhs := pop(vm, allocator)
			eq := data_equals(vm, lhs, rhs)
			res := eq if op == .Eq else !eq
			push(vm, types.data(res, nil))
		case .Lt, .Le, .Gt, .Ge:
			rhs := pop(vm, allocator)
			lhs := pop(vm, allocator)
			is_mixed_num := (lhs.kind == i64 || lhs.kind == f64) && (rhs.kind == i64 || rhs.kind == f64) && lhs.kind != rhs.kind
			if lhs.kind != rhs.kind && !is_mixed_num {
				fmt.eprintfln("Invalid comparison: '%v' (%v) and '%v' (%v)", lhs.value, lhs.kind, rhs.value, rhs.kind)
				vm_fatal_exit(vm)
			}
			result := false
			if is_mixed_num || lhs.kind == f64 {
				a := utils.to_float(lhs.value)
				b := utils.to_float(rhs.value)
				#partial switch op {
				case .Lt: result = a < b
				case .Le: result = a <= b
				case .Gt: result = a > b
				case .Ge: result = a >= b
				}
			} else if lhs.kind == i64 {
				a := utils.to_int(lhs.value)
				b := utils.to_int(rhs.value)
				#partial switch op {
				case .Lt: result = a < b
				case .Le: result = a <= b
				case .Gt: result = a > b
				case .Ge: result = a >= b
				}
			} else if lhs.kind == string {
				a := utils.to_string(lhs.value)
				b := utils.to_string(rhs.value)
				#partial switch op {
				case .Lt: result = a < b
				case .Le: result = a <= b
				case .Gt: result = a > b
				case .Ge: result = a >= b
				}
			} else if lhs.kind == rune {
				a := utils.to_char(lhs.value)
				b := utils.to_char(rhs.value)
				#partial switch op {
				case .Lt: result = a < b
				case .Le: result = a <= b
				case .Gt: result = a > b
				case .Ge: result = a >= b
				}
			} else {
				fmt.eprintfln("Unsupported relational operation '%v' on type '%v'", op, lhs.kind)
				vm_fatal_exit(vm)
			}
			push(vm, types.data(result, nil))
		case .And:
			b := utils.to_bool(pop(vm, allocator).value)
			a := utils.to_bool(pop(vm, allocator).value)
			push(vm, types.data(a && b, nil))
		case .Or:
			b := utils.to_bool(pop(vm, allocator).value)
			a := utils.to_bool(pop(vm, allocator).value)
			push(vm, types.data(a || b, nil))
		case .Add, .Sub, .Mult, .Div, .Mod:
			rhs := pop(vm, allocator)
			lhs := pop(vm, allocator)
			res, ok := handle_values(lhs, rhs, op, allocator, vm.comptime_mode)
			if !ok {
				if vm.comptime_mode {
					vm.comptime_aborted = true
					return true
				}
				if vm.test_mode {
					record_user_assertion_failure(vm, fmt.aprintf("Type mismatch in '%v' between %v and %v", op, lhs.kind, rhs.kind, allocator = allocator), allocator)
					return true
				}
				vm_fatal_exit(vm)
			}
			push(vm, res)
		case .Sqrt:
			val := pop(vm, allocator)
			f := utils.to_float(val.value)
			push(vm, types.data(math.sqrt_f64(f), nil))
		case .PopPrint:
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			val := pop(vm, allocator)
			fmt.println(val.value)
		case .Print:
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			assert_msg(vm.sp > 0, "Print on empty stack", vm, allocator)
			val := vm.stack[vm.sp - 1]
			fmt.println(val.value)
		case .PrintLn:
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			val := pop(vm, allocator)
			s := format_data(vm, val, allocator)
			out_write_string(vm, &vm.out_streams[0], s)
			out_write_string(vm, &vm.out_streams[0], "\n")
		case .PrintRaw:
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			val := pop(vm, allocator)
			s := format_data(vm, val, allocator)
			out_write_string(vm, &vm.out_streams[0], s)
		case .Assert:
			val := pop(vm, allocator)
			msg_str := "Assert failed; no custom message included at call site."
			if op_data, has_op := instr.operand.?; has_op {
				if op_data.kind == i64 && utils.to_int(op_data.value) == 1 {
					dyn_msg := pop(vm, allocator)
					msg_str = format_data(vm, dyn_msg, allocator)
				} else if op_data.kind == string {
					msg_str = utils.to_string(op_data.value)
				}
			}
			if !utils.to_bool(val.value) {
				if vm.test_mode {
					record_user_assertion_failure(vm, msg_str, allocator)
					return true
				}
				utils.my_assert(false, msg_str, line = #line)
			}
		case .Input:
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			line, ok := stdin_read_line(vm, &vm.in_streams[0], allocator)
			if vm.comptime_aborted {
				return true
			}
			if !ok {
				push(vm, types.data(nil, nil))
			} else {
				push(vm, types.Data{kind = string, value = line})
			}
		case .Jump:
			offset := utils.to_int(instr.operand.?.value)
			vm.pc = int(offset)
			return false
		case .JumpIf:
			offset := utils.to_int(instr.operand.?.value)
			cond := utils.to_bool(pop(vm, allocator).value)
			if cond {
				vm.pc = int(offset)
				return false
			}
		case .JumpIfNot:
			offset := utils.to_int(instr.operand.?.value)
			cond := utils.to_bool(pop(vm, allocator).value)
			if !cond {
				vm.pc = int(offset)
				return false
			}
		case .Call:
			operand := instr.operand.?
			addr := utils.to_int(operand.value)
			append(&vm.frames, CallFrame{return_pc = vm.pc + 1, ret_sp = -1, slots = acquire_frame_slots(vm)})
			vm.pc = int(addr)
			return false
		case .CallClosure:
			closure_val := pop(vm, allocator)
			ref, ok := utils.to_ref(closure_val.value)
			assert_msg(ok, "CallClosure target is not a heap reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "CallClosure invalid heap reference", vm, allocator)
			closure, is_closure := obj.(^heap.Closure)
			assert_msg(is_closure && closure != nil, "CallClosure target is not a closure", vm, allocator)
			append(&vm.frames, CallFrame{
				return_pc = vm.pc + 1,
				ret_sp    = -1,
				slots     = acquire_frame_slots(vm),
				env       = closure,
				env_ref   = ref,
			})
			vm.pc = int(closure.func_pc)
			return false
		case .MarkFrameBase:
			vm.frames[len(vm.frames) - 1].ret_sp = vm.sp
		case .Return:
			if len(vm.frames) <= 1 {
				return true
			}
			frame := builtin.pop(&vm.frames)
			if frame.ret_sp >= 0 && vm.sp > frame.ret_sp + 1 {
				ret_val := pop(vm, allocator)
				vm.sp = frame.ret_sp
				push(vm, ret_val)
			}
			ret_pc := frame.return_pc
			release_frame_slots(vm, frame.slots)
			vm.pc = ret_pc
			return false
		case .Store:
			name := pop(vm, allocator)
			val := pop(vm, allocator)
			if name.kind != string {
				fmt.eprintln("Invalid store target: not a string")
				break
			}
			key := utils.to_string(name.value)
			slot, ok := vm.symbols[key]
			if !ok {
				assert_msg(vm.next_slot < STACK_LIMIT, "Global symbol table overflow", vm, allocator)
				slot = vm.next_slot
				vm.symbols[key] = slot
				vm.next_slot += 1
			}
			for len(vm.memory) <= slot {
				append(&vm.memory, types.Data{})
			}
			vm.memory[slot] = val
		case .Load:
			assert_msg(instr.operand != nil, "Load with nil operand", vm, allocator)
			addr_name := utils.to_string(instr.operand.?.value)
			addr_i, ok := vm.symbols[addr_name]
			if !ok {
				if vm.comptime_mode {
					vm.comptime_aborted = true
					return true
				}
				assert_msg(false, fmt.aprintf("Undefined global symbol: %s", addr_name, allocator = allocator), vm, allocator)
			}
			assert_msg(addr_i < len(vm.memory), "Load out of bounds", vm, allocator)
			push(vm, vm.memory[addr_i])
		case .StoreLocal:
			assert_msg(instr.operand != nil, "StoreLocal with nil operand", vm, allocator)
			slot := int(utils.to_int(instr.operand.?.value))
			assert_msg(slot >= 0, "Negative local slot", vm, allocator)
			val := pop(vm, allocator)
			frame := &vm.frames[len(vm.frames) - 1]
			for len(frame.slots) <= slot {
				append(&frame.slots, types.Data{})
			}
			frame.slots[slot] = val
		case .LoadLocal:
			assert_msg(instr.operand != nil, "LoadLocal with nil operand", vm, allocator)
			slot := int(utils.to_int(instr.operand.?.value))
			frame := &vm.frames[len(vm.frames) - 1]
			assert_msg(slot >= 0 && slot < len(frame.slots), "LoadLocal out of bounds", vm, allocator)
			push(vm, frame.slots[slot])
		case .MakeClosure:
			assert_msg(instr.operand != nil, "MakeClosure with nil operand", vm, allocator)
			addr := utils.to_int(instr.operand.?.value)
			cap_count := int(utils.to_int(pop(vm, allocator).value))
			c := new(heap.Closure)
			c.func_pc = addr
			if cap_count > 0 {
				c.captures = make([dynamic]types.Data, cap_count)
				for i := cap_count - 1; i >= 0; i -= 1 {
					c.captures[i] = pop(vm, allocator)
				}
			}
			id := alloc_heap_obj(vm, c)
			push(vm, types.data(types.ref(id), nil))
		case .LoadUpvalue:
			assert_msg(instr.operand != nil, "LoadUpvalue with nil operand", vm, allocator)
			idx := int(utils.to_int(instr.operand.?.value))
			frame := &vm.frames[len(vm.frames) - 1]
			assert_msg(frame.env != nil && idx >= 0 && idx < len(frame.env.captures), "LoadUpvalue out of bounds", vm, allocator)
			push(vm, frame.env.captures[idx])
		case .MakeCell:
			val := pop(vm, allocator)
			cell := new(heap.Cell)
			cell.value = val
			id := alloc_heap_obj(vm, cell)
			push(vm, types.data(types.ref(id), nil))
		case .GetCell:
			ref, ok := utils.to_ref(pop(vm, allocator).value)
			assert_msg(ok, "GetCell expects heap reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "GetCell invalid heap reference", vm, allocator)
			cell := obj.(^heap.Cell)
			push(vm, cell.value)
		case .SetCell:
			val := pop(vm, allocator)
			ref, ok := utils.to_ref(pop(vm, allocator).value)
			assert_msg(ok, "SetCell expects heap reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "SetCell invalid heap reference", vm, allocator)
			cell := obj.(^heap.Cell)
			cell.value = val
		case .MakeArray:
			count := int(utils.to_int(pop(vm, allocator).value))
			elems := new(heap.Array)
			elems^ = make(heap.Array, count)
			for i := count - 1; i >= 0; i -= 1 {
				elems[i] = pop(vm, allocator)
			}
			id := alloc_heap_obj(vm, elems)
			push(vm, types.data(types.ref(id), nil))
		case .NewArray:
			default_val := pop(vm, allocator)
			count := int(utils.to_int(pop(vm, allocator).value))
			assert_msg(count >= 0, "Negative array size", vm, allocator)
			elems := new(heap.Array)
			elems^ = make(heap.Array, count)
			for i in 0 ..< count {
				elems[i] = default_val
			}
			id := alloc_heap_obj(vm, elems)
			push(vm, types.data(types.ref(id), nil))
		case .MakeMap:
			_, m_ref := alloc_map_obj(vm, true)
			push(vm, m_ref)
		case .MakeStruct:
			type_name := ""
			if instr.operand != nil {
				type_name = utils.to_string(instr.operand.?.value)
			}
			s := new(heap.Struct)
			s.type_name = type_name
			s.fields = make(map[string]types.Data, 8)
			id := alloc_heap_obj(vm, s)
			push(vm, types.data(types.ref(id), nil))
		case .MakeVariant:
			assert_msg(instr.operand != nil, "MakeVariant requires tag operand", vm, allocator)
			tag := utils.to_string(instr.operand.?.value)
			arity := int(utils.to_int(pop(vm, allocator).value))
			if arity == 0 && tag == "Option#None" {
				push(vm, alloc_none_variant(vm))
			} else {
				v := new(heap.Variant)
				v.tag = tag
				if arity > 0 {
					v.fields = make([dynamic]types.Data, arity)
					for i := arity - 1; i >= 0; i -= 1 {
						v.fields[i] = pop(vm, allocator)
					}
				}
				id := alloc_heap_obj(vm, v)
				push(vm, types.data(types.ref(id), nil))
			}
		case .CopyStruct:
			spec := ""
			if instr.operand != nil {
				spec = utils.to_string(instr.operand.?.value)
			}
			is_pos := strings.has_prefix(spec, "$pos:")
			names: []string = nil
			pos_count := 0
			if is_pos {
				parsed_n, _ := strconv.parse_int(spec[5:])
				pos_count = parsed_n
			} else if spec != "" {
				names = strings.split(spec, ",", allocator)
			}
			val_count := pos_count if is_pos else len(names)
			vals := make([]types.Data, val_count, allocator)
			for i := val_count - 1; i >= 0; i -= 1 {
				vals[i] = pop(vm, allocator)
			}
			rec := pop(vm, allocator)
			ref, ok := utils.to_ref(rec.value)
			assert_msg(ok, "copy receiver is not a heap struct", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "copy invalid heap reference", vm, allocator)
			old_s, is_s := obj.(^heap.Struct)
			assert_msg(is_s, "copy receiver is not a case class struct", vm, allocator)

			new_s := new(heap.Struct)
			new_s.type_name = old_s.type_name
			new_s.has_refs = old_s.has_refs
			new_s.fields = make(map[string]types.Data, max(8, len(old_s.fields)))
			for k, fv in old_s.fields {
				new_s.fields[k] = fv
			}
			if is_pos {
				fcsv_data, has_csv := old_s.fields["$fields"]
				assert_msg(has_csv, "positional copy requires case class", vm, allocator)
				fnames := strings.split(utils.to_string(fcsv_data.value), ",", allocator)
				for i in 0 ..< pos_count {
					if i < len(fnames) && fnames[i] != "" {
						if vals[i].kind == types.ref do new_s.has_refs = true
						new_s.fields[fnames[i]] = vals[i]
					}
				}
			} else {
				for fname, idx in names {
					if fname != "" {
						if vals[idx].kind == types.ref do new_s.has_refs = true
						new_s.fields[fname] = vals[idx]
					}
				}
			}
			id := alloc_heap_obj(vm, new_s)
			push(vm, types.data(types.ref(id), nil))
		case .MatchTag:
			assert_msg(instr.operand != nil, "MatchTag requires tag operand", vm, allocator)
			expected := utils.to_string(instr.operand.?.value)
			target := pop(vm, allocator)
			matched := false
			if target.kind == types.ref {
				ref := i64(target.value.(types.ref))
				if obj, exists := heap_lookup(vm, ref); exists {
					#partial switch x in obj {
					case ^heap.Variant:
						if strings.contains_rune(expected, '#') {
							matched = x.tag == expected ||
							          ((strings.has_prefix(expected, "Option#") || strings.has_prefix(expected, "Result#")) &&
							           variant_short_tag(x.tag) == variant_short_tag(expected))
						} else {
							matched = variant_short_tag(x.tag) == expected
						}
					case ^heap.Struct:
						matched = x.type_name == expected || short_type_name(x.type_name) == expected
					}
				}
			}
			push(vm, types.data(matched, nil))
		case .MatchTuple:
			assert_msg(instr.operand != nil, "MatchTuple requires arity operand", vm, allocator)
			expected_len := int(utils.to_int(instr.operand.?.value))
			target := pop(vm, allocator)
			matched := false
			if target.kind == types.ref {
				ref := i64(target.value.(types.ref))
				if obj, exists := heap_lookup(vm, ref); exists {
					if v, is_v := obj.(^heap.Variant); is_v {
						matched = v.tag == "$Tuple" && len(v.fields) == expected_len
					}
				}
			}
			push(vm, types.data(matched, nil))
		case .MatchListMinLen:
			assert_msg(instr.operand != nil, "MatchListMinLen requires min_len operand", vm, allocator)
			min_len := int(utils.to_int(instr.operand.?.value))
			target := pop(vm, allocator)
			matched := false
			if target.kind == types.ref {
				ref := i64(target.value.(types.ref))
				if obj, exists := heap_lookup(vm, ref); exists {
					if lst, is_lst := obj.(^heap.List); is_lst {
						matched = len(lst) >= min_len
					}
				}
			}
			push(vm, types.data(matched, nil))
		case .MatchListExact:
			assert_msg(instr.operand != nil, "MatchListExact requires len operand", vm, allocator)
			exact_len := int(utils.to_int(instr.operand.?.value))
			target := pop(vm, allocator)
			matched := false
			if target.kind == types.ref {
				ref := i64(target.value.(types.ref))
				if obj, exists := heap_lookup(vm, ref); exists {
					if lst, is_lst := obj.(^heap.List); is_lst {
						matched = len(lst) == exact_len
					}
				}
			}
			push(vm, types.data(matched, nil))
		case .IsType:
			assert_msg(instr.operand != nil, "IsType requires type name operand", vm, allocator)
			expected := utils.to_string(instr.operand.?.value)
			target := pop(vm, allocator)
			push(vm, types.data(check_runtime_type(vm, target, expected, allocator), nil))
		case .GetVariantField:
			assert_msg(instr.operand != nil, "GetVariantField requires index operand", vm, allocator)
			idx := int(utils.to_int(instr.operand.?.value))
			ref, ok := utils.to_ref(pop(vm, allocator).value)
			assert_msg(ok, "GetVariantField expects heap reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "GetVariantField invalid heap reference", vm, allocator)
			#partial switch x in obj {
			case ^heap.Variant:
				assert_msg(idx >= 0 && idx < len(x.fields), "GetVariantField out of bounds", vm, allocator)
				push(vm, x.fields[idx])
			case ^heap.Struct:
				fcsv, has_csv := x.fields["$fields"]
				assert_msg(has_csv, "GetVariantField on non-case struct", vm, allocator)
				fnames := strings.split(utils.to_string(fcsv.value), ",", allocator)
				assert_msg(idx >= 0 && idx < len(fnames), "Case class field index out of bounds", vm, allocator)
				push(vm, x.fields[fnames[idx]])
			case:
				assert_msg(false, "GetVariantField expects variant or case struct", vm, allocator)
			}
		case .MakeList:
			count := int(utils.to_int(pop(vm, allocator).value))
			lst := new(heap.List)
			lst^ = make(heap.List, count)
			for i := count - 1; i >= 0; i -= 1 {
				lst[i] = pop(vm, allocator)
			}
			id := alloc_heap_obj(vm, lst)
			push(vm, types.data(types.ref(id), nil))
		case .ListCons:
			tail_data := pop(vm, allocator)
			head_data := pop(vm, allocator)
			ref, ok := utils.to_ref(tail_data.value)
			assert_msg(ok, "ListCons tail is not a list reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "ListCons invalid tail reference", vm, allocator)
			tail_lst := obj.(^heap.List)
			new_lst := new(heap.List)
			new_lst^ = make(heap.List, len(tail_lst) + 1)
			new_lst[0] = head_data
			for i in 0 ..< len(tail_lst) {
				new_lst[i + 1] = tail_lst[i]
			}
			id := alloc_heap_obj(vm, new_lst)
			push(vm, types.data(types.ref(id), nil))
		case .ListReverse:
			ref, ok := utils.to_ref(pop(vm, allocator).value)
			assert_msg(ok, "ListReverse expects list reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "ListReverse invalid reference", vm, allocator)
			lst := obj.(^heap.List)
			n := len(lst)
			rev := new(heap.List)
			rev^ = make(heap.List, n)
			for i in 0 ..< n {
				rev[i] = lst[n - 1 - i]
			}
			id := alloc_heap_obj(vm, rev)
			push(vm, types.data(types.ref(id), nil))
		case .GetField:
			head := pop(vm, allocator).value
			ref, ok := utils.to_ref(pop(vm, allocator).value)
			assert_msg(ok, "GetField target is not a heap reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "GetField invalid heap reference", vm, allocator)
			#partial switch x in obj {
			case ^heap.Map:
				k := types.Data{kind = string, value = utils.to_string(head)}
				val, found := map_get_opt(vm, x, k)
				push(vm, val if found else types.data(nil, nil))
			case ^heap.Struct:
				key := utils.to_string(head)
				val := x.fields[key] or_else types.data(nil, nil)
				push(vm, val)
			case ^heap.Array:
				index := utils.to_int(head)
				if index < 0 || index >= i64(len(x)) {
					fmt.eprintfln("Array index out of bounds: %d", index)
					vm_fatal_exit(vm)
				}
				push(vm, x[index])
			case ^heap.List:
				index := utils.to_int(head)
				if index < 0 || index >= i64(len(x)) {
					fmt.eprintfln("List index out of bounds: %d", index)
					vm_fatal_exit(vm)
				}
				push(vm, x[index])
			case:
				fmt.eprintln("Invalid field access")
				vm_fatal_exit(vm)
			}
		case .SetField:
			value := pop(vm, allocator)
			key_data := pop(vm, allocator)
			ref, ok := utils.to_ref(pop(vm, allocator).value)
			assert_msg(ok, "SetField target is not a heap reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			if !exists {
				fmt.eprintfln("Invalid heap reference: %d", ref)
				vm_fatal_exit(vm)
			}
			#partial switch x in obj {
			case ^heap.Map:
				assert_msg(x.is_mutable, "Cannot mutate immutable Map", vm, allocator)
				k := types.Data{kind = string, value = utils.to_string(key_data.value)}
				_, _ = map_put_internal(vm, x, k, value)
			case ^heap.Struct:
				key := utils.to_string(key_data.value)
				if value.kind == types.ref do x.has_refs = true
				x.fields[key] = value
			case ^heap.Array:
				index := utils.to_int(key_data.value)
				if index < 0 || index >= i64(len(x)) {
					fmt.eprintfln("Array index out of bounds: %d", index)
					vm_fatal_exit(vm)
				}
				x[index] = value
			case:
				fmt.eprintfln("Object at %d does not support SetField", ref)
				vm_fatal_exit(vm)
			}
		case .GetMember:
			assert_msg(instr.operand != nil, "GetMember requires member name", vm, allocator)
			member := utils.to_string(instr.operand.?.value)
			receiver := pop(vm, allocator)
			jumped := handle_get_member(vm, receiver, member, allocator)
			if vm.comptime_aborted || vm.test_failed {
				return true
			}
			if jumped {
				return false
			}
		case .InvokeMethod:
			assert_msg(instr.operand != nil, "InvokeMethod requires operand", vm, allocator)
			spec := utils.to_string(instr.operand.?.value)
			method_name, arity, ok_arity := parse_invoke_spec(spec)
			assert_msg(ok_arity && vm.sp >= arity + 1, "InvokeMethod stack underflow", vm, allocator)
			inv_mark := gc_mark_root_point(vm)
			gc_push_roots(vm, vm.stack[vm.sp - 1 - arity : vm.sp])
			jumped := handle_invoke_method(vm, method_name, arity, allocator)
			gc_restore_roots(vm, inv_mark)
			if vm.comptime_aborted || vm.test_failed {
				return true
			}
			if jumped {
				return false
			}
		case .CallValue:
			assert_msg(instr.operand != nil, "CallValue requires arity operand", vm, allocator)
			arity := int(utils.to_int(instr.operand.?.value))
			if dispatch_call_value(vm, arity, allocator) {
				return false
			}
		case .GetIndex:
			index := int(utils.to_int(pop(vm, allocator).value))
			target := pop(vm, allocator)
			if target.kind == string {
				s := utils.to_string(target.value)
				if index < 0 || index >= len(s) {
					fmt.eprintfln("String index out of bounds: %d", index)
					vm_fatal_exit(vm)
				}
				push(vm, types.data(rune(s[index]), nil))
			} else {
				ref, ok := utils.to_ref(target.value)
				assert_msg(ok, "GetIndex target is not indexable", vm, allocator)
				obj, exists := heap_lookup(vm, ref)
				assert_msg(exists, "GetIndex invalid heap reference", vm, allocator)
				#partial switch x in obj {
				case ^heap.Array:
					if index < 0 || index >= len(x) {
						fmt.eprintfln("Array index out of bounds: %d", index)
						vm_fatal_exit(vm)
					}
					push(vm, x[index])
				case ^heap.List:
					if index < 0 || index >= len(x) {
						fmt.eprintfln("List index out of bounds: %d", index)
						vm_fatal_exit(vm)
					}
					push(vm, x[index])
				case ^heap.Bytes:
					if index < 0 || index >= len(x) {
						fmt.eprintfln("Bytes index out of bounds: %d", index)
						vm_fatal_exit(vm)
					}
					push(vm, types.data(i64(x[index]), nil))
				case ^heap.ArrayBuffer:
					if index < 0 || index >= len(x.elems) {
						fmt.eprintfln("ArrayBuffer index out of bounds: %d", index)
						vm_fatal_exit(vm)
					}
					push(vm, x.elems[index])
				case ^heap.Deque:
					if index < 0 || index >= x.count {
						fmt.eprintfln("Deque index out of bounds: %d", index)
						vm_fatal_exit(vm)
					}
					push(vm, deque_get(x, index))
				case ^heap.Set:
					set_ensure_dense(vm, x)
					if index < 0 || index >= len(x.elems) {
						fmt.eprintfln("Set index out of bounds: %d", index)
						vm_fatal_exit(vm)
					}
					push(vm, x.elems[index].elem)
				case ^heap.Map:
					map_ensure_dense(vm, x)
					if index < 0 || index >= len(x.entries) {
						fmt.eprintfln("Map index out of bounds: %d", index)
						vm_fatal_exit(vm)
					}
					push(vm, alloc_tuple2(vm, x.entries[index].key, x.entries[index].value))
				case:
					fmt.eprintln("GetIndex unsupported heap object")
					vm_fatal_exit(vm)
				}
			}
		case .SetIndex:
			value := pop(vm, allocator)
			key_or_idx := pop(vm, allocator)
			ref, ok := utils.to_ref(pop(vm, allocator).value)
			assert_msg(ok, "SetIndex target is not an indexable reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "SetIndex invalid heap reference", vm, allocator)
			#partial switch x in obj {
			case ^heap.Array:
				index := int(utils.to_int(key_or_idx.value))
				if index < 0 || index >= len(x) {
					fmt.eprintfln("SetIndex array out of bounds: %d", index)
					vm_fatal_exit(vm)
				}
				x[index] = value
			case ^heap.ArrayBuffer:
				index := int(utils.to_int(key_or_idx.value))
				if index < 0 || index >= len(x.elems) {
					fmt.eprintfln("SetIndex ArrayBuffer out of bounds: %d", index)
					vm_fatal_exit(vm)
				}
				x.elems[index] = value
			case ^heap.Deque:
				index := int(utils.to_int(key_or_idx.value))
				if index < 0 || index >= x.count {
					fmt.eprintfln("SetIndex Deque out of bounds: %d", index)
					vm_fatal_exit(vm)
				}
				deque_set(x, index, value)
			case ^heap.Bytes:
				index := int(utils.to_int(key_or_idx.value))
				if index < 0 || index >= len(x) {
					fmt.eprintfln("SetIndex Bytes out of bounds: %d", index)
					vm_fatal_exit(vm)
				}
				x[index] = coerce_byte_val(value)
			case ^heap.Map:
				assert_msg(x.is_mutable, "Cannot mutate immutable Map with m(k) = v", vm, allocator)
				_, _ = map_put_internal(vm, x, key_or_idx, value)
			case ^heap.Struct:
				if pc_addr, has_upd := lookup_method_pc(vm, x.type_name, ".update", ""); has_upd {
					if host_stack_exhausted() {
						return raise_stack_overflow(vm, "native callback nesting", effective_call_depth_limit(vm), allocator)
					}
					vm.gc_inhibit += 1
					saved_pc := vm.pc
					target_depth := len(vm.frames)
					sentinel_pc := len(vm.program)
					push(vm, types.data(types.ref(ref), nil))
					push(vm, key_or_idx)
					push(vm, value)
					append(&vm.frames, CallFrame{
						return_pc        = sentinel_pc,
						ret_sp           = -1,
						slots            = acquire_frame_slots(vm),
						native_caller_pc = saved_pc + 1,
					})
					vm.pc = pc_addr
					exec_vm_until(vm, target_depth, sentinel_pc, allocator)
					vm.pc = saved_pc
					vm.gc_inhibit -= 1
					if vm.comptime_aborted || vm.test_failed {
						return true
					}
					_ = pop(vm, allocator)
				} else {
					fmt.eprintfln("Struct %s does not define 'update'", x.type_name)
					vm_fatal_exit(vm)
				}
			case:
				fmt.eprintln("SetIndex unsupported heap object")
				vm_fatal_exit(vm)
			}
		case .Len:
			target := pop(vm, allocator)
			if target.kind == string {
				s := utils.to_string(target.value)
				push(vm, types.data(i64(len(s)), nil))
			} else if ref, ok := utils.to_ref(target.value); ok {
				obj, exists := heap_lookup(vm, ref)
				assert_msg(exists, "Len invalid heap reference", vm, allocator)
				#partial switch x in obj {
				case ^heap.Array:
					push(vm, types.data(i64(len(x)), nil))
				case ^heap.List:
					push(vm, types.data(i64(len(x)), nil))
				case ^heap.Bytes:
					push(vm, types.data(i64(len(x)), nil))
				case ^heap.ArrayBuffer:
					push(vm, types.data(i64(len(x.elems)), nil))
				case ^heap.Deque:
					push(vm, types.data(i64(x.count), nil))
				case ^heap.PriorityQueue:
					push(vm, types.data(i64(len(x.elems)), nil))
				case ^heap.StringBuilder:
					push(vm, types.data(i64(len(x.buf)), nil))
				case ^heap.Map:
					map_ensure_dense(vm, x)
					push(vm, types.data(i64(x.live_count), nil))
				case ^heap.Set:
					set_ensure_dense(vm, x)
					push(vm, types.data(i64(x.live_count), nil))
				case ^heap.Struct:
					cnt := len(x.fields)
					if _, has_meta := x.fields["$fields"]; has_meta {
						cnt -= 1
					}
					push(vm, types.data(i64(cnt), nil))
				case ^heap.Variant:
					push(vm, types.data(i64(len(x.fields)), nil))
				case:
					fmt.eprintln("Len unsupported on heap object")
					vm_fatal_exit(vm)
				}
			} else {
				fmt.eprintln("Len unsupported on value")
				vm_fatal_exit(vm)
			}
		case .StrCharAt:
			idx := int(utils.to_int(pop(vm, allocator).value))
			s := utils.to_string(pop(vm, allocator).value)
			if idx < 0 || idx >= len(s) {
				fmt.eprintfln("StrCharAt index out of bounds: %d (len %d)", idx, len(s))
				vm_fatal_exit(vm)
			}
			push(vm, types.data(rune(s[idx]), nil))
		case .StrSlice:
			end_idx := int(utils.to_int(pop(vm, allocator).value))
			start_idx := int(utils.to_int(pop(vm, allocator).value))
			s := utils.to_string(pop(vm, allocator).value)
			if start_idx < 0 || end_idx < start_idx || end_idx > len(s) {
				fmt.eprintfln("StrSlice bounds error: [%d:%d] (len %d)", start_idx, end_idx, len(s))
				vm_fatal_exit(vm)
			}
			push(vm, types.data(s[start_idx:end_idx], allocator))
		case .ToString:
			val := pop(vm, allocator)
			s := format_data(vm, val, allocator)
			push(vm, types.Data{kind = string, value = s})
		case .ToInt:
			val := pop(vm, allocator)
			res: i64
			switch v in val.value {
			case nil:
				res = 0
			case i64:
				res = v
			case f64:
				res = i64(v)
			case rune:
				res = i64(v)
			case bool:
				res = 1 if v else 0
			case string:
				parsed, ok := strconv.parse_i64(v)
				assert_msg(ok, "ToInt invalid integer string", vm, allocator)
				res = parsed
			case types.ref:
				res = i64(v)
			}
			push(vm, types.data(res, nil))
		case .ToFloat:
			val := pop(vm, allocator)
			res: f64
			#partial switch v in val.value {
			case i64:
				res = f64(v)
			case f64:
				res = v
			case string:
				parsed, ok := strconv.parse_f64(v)
				assert_msg(ok, "ToFloat invalid float string", vm, allocator)
				res = parsed
			case:
				fmt.eprintfln("Cannot convert %v to float", val.kind)
				vm_fatal_exit(vm)
			}
			push(vm, types.data(res, nil))
		case .Noop:
			// fallthrough to pc += 1
		case .Halt:
			return true
		}
		vm.pc += 1
		return false
}

check_runtime_type :: proc(vm: ^VM, target: types.Data, expected: string, allocator: mem.Allocator) -> bool {
	if expected == "Any" {
		return true
	}
	switch v in target.value {
	case nil:
		return expected == "Unit" || expected == "Null"
	case i64:
		return expected == "Int" || expected == "Long" || expected == "Byte" || expected == "UInt"
	case f64:
		return expected == "Double"
	case bool:
		return expected == "Boolean"
	case rune:
		return expected == "Char"
	case string:
		return expected == "String"
	case types.ref:
		obj, exists := heap_lookup(vm, i64(v))
		if !exists do return false
		#partial switch x in obj {
		case ^heap.List:
			return expected == "List"
		case ^heap.Array:
			return expected == "Array"
		case ^heap.Bytes:
			return expected == "Bytes"
		case ^heap.ArrayBuffer:
			return expected == "ArrayBuffer"
		case ^heap.Deque:
			return expected == "Deque"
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
			if x.tag == "$Tuple" {
				return expected == "Tuple"
			}
			if x.tag == "IO#StdErr" && expected == "StdOut" {
				return true
			}
			if x.tag == "Math#Module" {
				return expected == "Math"
			}
			if x.tag == "Bytes#Module" {
				return expected == "Bytes"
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
	}
	return types.Data{}, false
}

make_list_from_slice :: proc(vm: ^VM, elems: []types.Data) -> types.Data {
	lst := new(heap.List)
	lst^ = make(heap.List, len(elems))
	for el, idx in elems {
		lst[idx] = el
	}
	id := alloc_heap_obj(vm, lst)
	return types.data(types.ref(id), nil)
}

make_array_from_slice :: proc(vm: ^VM, elems: []types.Data) -> types.Data {
	arr := new(heap.Array)
	arr^ = make(heap.Array, len(elems))
	for el, idx in elems {
		arr[idx] = el
	}
	id := alloc_heap_obj(vm, arr)
	return types.data(types.ref(id), nil)
}

handle_seq_property :: proc(vm: ^VM, elems: []types.Data, is_array: bool, member: string) -> (types.Data, bool) {
	n := len(elems)
	switch member {
	case "length", "size":
		return types.data(i64(n), nil), true
	case "isEmpty":
		return types.data(n == 0, nil), true
	case "nonEmpty":
		return types.data(n > 0, nil), true
	case "head":
		if n == 0 {
			fmt.eprintln("head on empty sequence")
			vm_fatal_exit(vm)
		}
		return elems[0], true
	case "last":
		if n == 0 {
			fmt.eprintln("last on empty sequence")
			vm_fatal_exit(vm)
		}
		return elems[n - 1], true
	case "tail":
		if n == 0 {
			fmt.eprintln("tail on empty sequence")
			vm_fatal_exit(vm)
		}
		return make_array_from_slice(vm, elems[1:]) if is_array else make_list_from_slice(vm, elems[1:]), true
	case "reverse":
		if is_array {
			rev := new(heap.Array)
			rev^ = make(heap.Array, n)
			for i in 0 ..< n {
				rev[i] = elems[n - 1 - i]
			}
			id := alloc_heap_obj(vm, rev)
			return types.data(types.ref(id), nil), true
		} else {
			rev := new(heap.List)
			rev^ = make(heap.List, n)
			for i in 0 ..< n {
				rev[i] = elems[n - 1 - i]
			}
			id := alloc_heap_obj(vm, rev)
			return types.data(types.ref(id), nil), true
		}
	case "toList":
		return make_list_from_slice(vm, elems), true
	case "toArray":
		return make_array_from_slice(vm, elems), true
	case "headOption":
		return alloc_some_variant(vm, elems[0]) if n > 0 else alloc_none_variant(vm), true
	case "lastOption":
		return alloc_some_variant(vm, elems[n - 1]) if n > 0 else alloc_none_variant(vm), true
	case "init":
		if n == 0 {
			fmt.eprintln("init on empty sequence")
			vm_fatal_exit(vm)
		}
		return make_array_from_slice(vm, elems[:n - 1]) if is_array else make_list_from_slice(vm, elems[:n - 1]), true
	}
	return types.Data{}, false
}

handle_get_member :: proc(vm: ^VM, receiver: types.Data, member: string, allocator: mem.Allocator) -> bool {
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
		fmt.eprintfln("Unknown Char member: %s", member)
		vm_fatal_exit(vm)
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
			push(vm, types.data(strings.trim_space(s), allocator))
			return false
		case "toString":
			push(vm, receiver)
			return false
		}
		if sprop, ok_sp := eval_string_extra_property(vm, s, member, allocator); ok_sp {
			push(vm, sprop)
			return false
		}
		fmt.eprintfln("Unknown String member: %s", member)
		vm_fatal_exit(vm)
	}
	if receiver.kind == types.ref {
		ref := i64(receiver.value.(types.ref))
		obj, exists := heap_lookup(vm, ref)
		assert_msg(exists, "GetMember invalid heap reference", vm, allocator)
		#partial switch x in obj {
		case ^heap.List:
			if member == "toString" {
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			if val, ok_p := handle_seq_property(vm, x[:], false, member); ok_p {
				push(vm, val)
				return false
			}
			if val_e, ok_e := invoke_extra_seq_method(vm, x[:], .List, member, 0, nil, allocator); ok_e {
				push(vm, val_e)
				return false
			}
			fmt.eprintfln("Unknown List member: %s", member)
			vm_fatal_exit(vm)
		case ^heap.Array:
			if member == "toString" {
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			if val, ok_p := handle_seq_property(vm, x[:], true, member); ok_p {
				push(vm, val)
				return false
			}
			if val_e, ok_e := invoke_extra_seq_method(vm, x[:], .Array, member, 0, nil, allocator); ok_e {
				push(vm, val_e)
				return false
			}
			fmt.eprintfln("Unknown Array member: %s", member)
			vm_fatal_exit(vm)
		case ^heap.Bytes:
			if val_b, ok_b := eval_bytes_property(vm, receiver, x, member, allocator); ok_b {
				push(vm, val_b)
				return false
			}
			fmt.eprintfln("Unknown Bytes member: %s", member)
			vm_fatal_exit(vm)
		case ^heap.ArrayBuffer:
			if member == "toString" {
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			if member == "reverse" {
				n := len(x.elems)
				out := make([]types.Data, n, allocator)
				for i in 0 ..< n do out[i] = x.elems[n - 1 - i]
				push(vm, make_array_buffer_from_slice(vm, out))
				return false
			}
			if member == "tail" {
				assert_msg(len(x.elems) > 0, "tail on empty ArrayBuffer", vm, allocator)
				push(vm, make_array_buffer_from_slice(vm, x.elems[1:]))
				return false
			}
			if val_p, ok_p := handle_seq_property(vm, x.elems[:], false, member); ok_p {
				push(vm, val_p)
				return false
			}
			if val_e, ok_e := invoke_extra_seq_method(vm, x.elems[:], .ArrayBuffer, member, 0, nil, allocator); ok_e {
				push(vm, val_e)
				return false
			}
			fmt.eprintfln("Unknown ArrayBuffer member: %s", member)
			vm_fatal_exit(vm)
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
			fmt.eprintfln("Unknown Set member: %s", member)
			vm_fatal_exit(vm)
		case ^heap.Deque:
			if val_dq, ok_dq := eval_deque_property(vm, receiver, x, member, allocator); ok_dq {
				push(vm, val_dq)
				return false
			}
			snap := deque_to_slice(x, allocator)
			if val_p, ok_p := handle_seq_property(vm, snap, false, member); ok_p {
				push(vm, val_p)
				return false
			}
			if val_e, ok_e := invoke_extra_seq_method(vm, snap, .List, member, 0, nil, allocator); ok_e {
				push(vm, val_e)
				return false
			}
			fmt.eprintfln("Unknown Deque member: %s", member)
			vm_fatal_exit(vm)
		case ^heap.PriorityQueue:
			if val_pq, ok_pq := eval_priority_queue_property(vm, receiver, x, member, allocator); ok_pq {
				if vm.comptime_aborted do return false
				push(vm, val_pq)
				return false
			}
			fmt.eprintfln("Unknown PriorityQueue member: %s", member)
			vm_fatal_exit(vm)
		case ^heap.StringBuilder:
			if val_sb, ok_sb := eval_string_builder_property(vm, x, member, allocator); ok_sb {
				push(vm, val_sb)
				return false
			}
			fmt.eprintfln("Unknown StringBuilder member: %s", member)
			vm_fatal_exit(vm)
		case ^heap.Regex:
			if val_re, ok_re := eval_regex_property(vm, receiver, x, member, allocator); ok_re {
				push(vm, val_re)
				return false
			}
			fmt.eprintfln("Unknown Regex member: %s", member)
			vm_fatal_exit(vm)
		case ^heap.FileHandle:
			if val_fh, ok_fh := eval_file_property(vm, receiver, x, member, allocator); ok_fh {
				push(vm, val_fh)
				return false
			}
			fmt.eprintfln("Unknown File member: %s", member)
			vm_fatal_exit(vm)
		case ^heap.ChildProcess:
			if val_cp, ok_cp := eval_child_process_property(vm, receiver, x, member, allocator); ok_cp {
				push(vm, val_cp)
				return false
			}
			fmt.eprintfln("Unknown ChildProcess member: %s", member)
			vm_fatal_exit(vm)
		case ^heap.Struct:
			if val, has_field := x.fields[member]; has_field {
				push(vm, val)
				return false
			}
			if pc_addr, has_prop := lookup_method_pc(vm, x.type_name, ".$get$", member); has_prop {
				push(vm, receiver)
				append(&vm.frames, CallFrame{return_pc = vm.pc + 1, ret_sp = -1, slots = acquire_frame_slots(vm)})
				vm.pc = pc_addr
				return true
			}
			if member == "toString" {
				if pc_addr, has_m := lookup_method_pc(vm, x.type_name, ".toString", ""); has_m {
					push(vm, receiver)
					append(&vm.frames, CallFrame{return_pc = vm.pc + 1, ret_sp = -1, slots = acquire_frame_slots(vm)})
					vm.pc = pc_addr
					return true
				}
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			fmt.eprintfln("Unknown member '%s' on %s", member, x.type_name)
			vm_fatal_exit(vm)
		case ^heap.Variant:
			if len(x.tag) > 7 && x.tag[len(x.tag) - 1] == 'e' && strings.has_suffix(x.tag, "#Module") {
				if is_math_variant_tag(x.tag) {
					return handle_math_get_member(vm, member, allocator)
				}
				if is_bytes_module_tag(x.tag) {
					return handle_bytes_module_get_member(vm, member, allocator)
				}
				if is_collection_module_tag(x.tag) {
					return handle_collection_module_get_member(vm, x.tag, member)
				}
				if is_utils_module_tag(x.tag) {
					return handle_utils_module_get_member(vm, x.tag, member, allocator)
				}
				if is_path_or_fs_module_tag(x.tag) {
					return handle_path_or_fs_module_get_member(vm, x.tag, member, allocator)
				}
				if x.tag == "Sys#Module" {
					if sval, ok_sys := eval_sys_property(vm, member, allocator); ok_sys {
						if vm.comptime_aborted do return false
						push(vm, sval)
						return false
					}
					fmt.eprintfln("Unknown Sys member '%s'", member)
					vm_fatal_exit(vm)
				}
				if x.tag == "Process#Module" {
					if member == "toString" {
						push(vm, types.Data{kind = string, value = "Process"})
						return false
					}
					fmt.eprintfln("Unknown Process member '%s'", member)
					vm_fatal_exit(vm)
				}
				if x.tag == "Time#Module" || x.tag == "DateTime#Module" {
					return handle_time_or_datetime_get_member(vm, x.tag, member, allocator)
				}
				if x.tag == "Assert#Module" {
					return handle_assert_module_get_member(vm, member)
				}
				if err_prefix, is_emod := is_error_module_tag(x.tag); is_emod {
					if member == "toString" {
						push(vm, types.Data{kind = string, value = err_prefix})
						return false
					}
					push(vm, alloc_std_error_case(vm, err_prefix, member, nil, allocator))
					return false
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
				if rval, ok_r := eval_result_property(vm, receiver, x, is_ok, member, allocator); ok_r {
					push(vm, rval)
					return false
				}
				fmt.eprintfln("Unknown Result member '%s'", member)
				vm_fatal_exit(vm)
			}
			// 1. Tuple `._1`, `._2`, ...
			if x.tag == "$Tuple" {
				if len(member) >= 2 && member[0] == '_' {
					if idx_1based, ok_i := strconv.parse_int(member[1:]); ok_i {
						idx := idx_1based - 1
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
					append(&vm.frames, CallFrame{return_pc = vm.pc + 1, ret_sp = -1, slots = acquire_frame_slots(vm)})
					vm.pc = pc_addr
					return true
				}
				if member == "toString" {
					if pc_addr, has_m := lookup_method_pc(vm, "enum$", enum_owner, ".toString"); has_m {
						push(vm, receiver)
						append(&vm.frames, CallFrame{return_pc = vm.pc + 1, ret_sp = -1, slots = acquire_frame_slots(vm)})
						vm.pc = pc_addr
						return true
					}
				}
			}
			// 3. Built-in `Option` properties (`Some` / `None`)
			short := variant_short_tag(x.tag)
			if short == "Some" || short == "None" {
				switch member {
				case "isDefined", "nonEmpty":
					push(vm, types.data(short == "Some", nil))
					return false
				case "isEmpty":
					push(vm, types.data(short == "None", nil))
					return false
				case "get":
					assert_msg(short == "Some" && len(x.fields) == 1, "Option.get on None", vm, allocator)
					push(vm, x.fields[0])
					return false
				case "toList":
					push(vm, make_list_from_slice(vm, x.fields[:1] if short == "Some" && len(x.fields) == 1 else nil))
					return false
				}
			}
			if member == "toString" {
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			fmt.eprintfln("Unknown Variant member '%s' on %s", member, x.tag)
			vm_fatal_exit(vm)
		case:
			if member == "toString" {
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			fmt.eprintfln("Unsupported GetMember '%s'", member)
			vm_fatal_exit(vm)
		}
	}
	if member == "toString" {
		push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
		return false
	}
	fmt.eprintfln("Cannot access member '%s' on '%v'", member, receiver.kind)
	vm_fatal_exit(vm)
}

invoke_seq_method :: proc(
	vm: ^VM,
	elems_in: []types.Data,
	is_array: bool,
	method_name: string,
	arity: int,
	args: []types.Data,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	// Snapshot input slice on arena in case closure mutates or reallocates
	elems := make([]types.Data, len(elems_in), allocator)
	copy(elems, elems_in)

	if arity == 0 {
		if val, ok_p := handle_seq_property(vm, elems, is_array, method_name); ok_p {
			return val, true
		}
		if method_name == "mkString" {
			b := strings.builder_make(allocator)
			for el in elems {
				fmt.sbprint(&b, format_data(vm, el, allocator))
			}
			return types.Data{kind = string, value = strings.to_string(b)}, true
		}
	}
	if arity == 1 {
		switch method_name {
		case "apply":
			idx := int(utils.to_int(args[0].value))
			assert_msg(idx >= 0 && idx < len(elems), "Sequence index out of bounds", vm, allocator)
			return elems[idx], true
		case "contains":
			for el in elems {
				if data_equals(vm, el, args[0]) {
					return types.data(true, nil), true
				}
			}
			return types.data(false, nil), true
		case "mkString":
			sep := utils.to_string(args[0].value)
			b := strings.builder_make(allocator)
			for el, idx in elems {
				if idx > 0 {
					fmt.sbprint(&b, sep)
				}
				fmt.sbprint(&b, format_data(vm, el, allocator))
			}
			return types.Data{kind = string, value = strings.to_string(b)}, true
		case "take":
			k := int(utils.to_int(args[0].value))
			if k < 0 do k = 0
			if k > len(elems) do k = len(elems)
			return make_array_from_slice(vm, elems[:k]) if is_array else make_list_from_slice(vm, elems[:k]), true
		case "drop":
			k := int(utils.to_int(args[0].value))
			if k < 0 do k = 0
			if k > len(elems) do k = len(elems)
			return make_array_from_slice(vm, elems[k:]) if is_array else make_list_from_slice(vm, elems[k:]), true
		case "appended":
			out := make([]types.Data, len(elems) + 1, allocator)
			copy(out, elems)
			out[len(elems)] = args[0]
			return make_array_from_slice(vm, out) if is_array else make_list_from_slice(vm, out), true
		case "prepended":
			out := make([]types.Data, len(elems) + 1, allocator)
			out[0] = args[0]
			copy(out[1:], elems)
			return make_array_from_slice(vm, out) if is_array else make_list_from_slice(vm, out), true
		case "map":
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			out := make([]types.Data, len(elems), allocator)
			call_arg := [1]types.Data{}
			for el, idx in elems {
				call_arg[0] = el
				mapped, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
				out[idx] = mapped
				gc_push_root(vm, mapped)
			}
			return make_array_from_slice(vm, out) if is_array else make_list_from_slice(vm, out), true
		case "flatMap":
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			out := make([dynamic]types.Data, 0, len(elems), allocator)
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				sub_val, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
				if sref, ok_r := utils.to_ref(sub_val.value); ok_r {
					if sobj, ex := heap_lookup(vm, sref); ex {
						#partial switch sx in sobj {
						case ^heap.List:
							for item in sx {
								append(&out, item)
								gc_push_root(vm, item)
							}
						case ^heap.Array:
							for item in sx {
								append(&out, item)
								gc_push_root(vm, item)
							}
						case ^heap.Variant:
							if variant_short_tag(sx.tag) == "Some" && len(sx.fields) == 1 {
								append(&out, sx.fields[0])
								gc_push_root(vm, sx.fields[0])
							}
						}
					}
				}
			}
			return make_array_from_slice(vm, out[:]) if is_array else make_list_from_slice(vm, out[:]), true
		case "filter":
			out := make([dynamic]types.Data, 0, len(elems), allocator)
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				keep, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
				if utils.to_bool(keep.value) {
					append(&out, el)
				}
			}
			return make_array_from_slice(vm, out[:]) if is_array else make_list_from_slice(vm, out[:]), true
		case "foreach":
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				_, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
			}
			return types.data(nil, nil), true
		case "reduce":
			assert_msg(len(elems) > 0, "reduce on empty sequence", vm, allocator)
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			acc := elems[0]
			gc_push_root(vm, acc)
			call_args := [2]types.Data{}
			for i in 1 ..< len(elems) {
				call_args[0] = acc
				call_args[1] = elems[i]
				next_acc, ok := eval_callable_sync(vm, args[0], call_args[:], allocator)
				if !ok do return types.Data{}, false
				acc = next_acc
				gc_restore_roots(vm, rm)
				gc_push_root(vm, acc)
			}
			return acc, true
		case "exists":
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				matched, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
				if utils.to_bool(matched.value) {
					return types.data(true, nil), true
				}
			}
			return types.data(false, nil), true
		case "forall":
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				matched, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
				if !utils.to_bool(matched.value) {
					return types.data(false, nil), true
				}
			}
			return types.data(true, nil), true
		case "count":
			cnt: i64 = 0
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				matched, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
				if utils.to_bool(matched.value) {
					cnt += 1
				}
			}
			return types.data(cnt, nil), true
		case "find":
			call_arg := [1]types.Data{}
			for el in elems {
				call_arg[0] = el
				matched, ok := eval_callable_sync(vm, args[0], call_arg[:], allocator)
				if !ok do return types.Data{}, false
				if utils.to_bool(matched.value) {
					return alloc_some_variant(vm, el), true
				}
			}
			return alloc_none_variant(vm), true
		}
	}
	if arity == 2 {
		switch method_name {
		case "fold", "foldLeft":
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			acc := args[0]
			gc_push_root(vm, acc)
			call_args := [2]types.Data{}
			for el in elems {
				call_args[0] = acc
				call_args[1] = el
				next_acc, ok := eval_callable_sync(vm, args[1], call_args[:], allocator)
				if !ok do return types.Data{}, false
				acc = next_acc
				gc_restore_roots(vm, rm)
				gc_push_root(vm, acc)
			}
			return acc, true
		case "foldRight":
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			acc := args[0]
			gc_push_root(vm, acc)
			call_args := [2]types.Data{}
			for i := len(elems) - 1; i >= 0; i -= 1 {
				call_args[0] = elems[i]
				call_args[1] = acc
				next_acc, ok := eval_callable_sync(vm, args[1], call_args[:], allocator)
				if !ok do return types.Data{}, false
				acc = next_acc
				gc_restore_roots(vm, rm)
				gc_push_root(vm, acc)
			}
			return acc, true
		}
	}
	return types.Data{}, false
}

handle_invoke_method :: proc(vm: ^VM, method_name: string, arity: int, allocator: mem.Allocator) -> bool {
	rec_idx := vm.sp - 1 - arity
	receiver := vm.stack[rec_idx]

	// 1. Struct / Object / Enum user methods take priority (including custom `override def toString`)
	if receiver.kind == types.ref {
		ref := i64(receiver.value.(types.ref))
		obj, exists := heap_lookup(vm, ref)
		assert_msg(exists, "InvokeMethod invalid heap reference", vm, allocator)
		#partial switch x in obj {
		case ^heap.Struct:
			if pc_addr, has_m := lookup_method_pc(vm, x.type_name, ".", method_name); has_m {
				append(&vm.frames, CallFrame{return_pc = vm.pc + 1, ret_sp = -1, slots = acquire_frame_slots(vm)})
				vm.pc = pc_addr
				return true
			}
			if arity == 0 {
				if pc_addr, has_p := lookup_method_pc(vm, x.type_name, ".$get$", method_name); has_p {
					append(&vm.frames, CallFrame{return_pc = vm.pc + 1, ret_sp = -1, slots = acquire_frame_slots(vm)})
					vm.pc = pc_addr
					return true
				}
				if method_name == "toString" {
					_ = pop(vm, allocator)
					push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
					return false
				}
				if x.type_name == "DateTime" || x.type_name == "ProcessResult" || x.type_name == "FileStat" || x.type_name == "DirEntry" || x.type_name == "RegexMatch" {
					if fval, has_f := x.fields[method_name]; has_f {
						_ = pop(vm, allocator)
						push(vm, fval)
						return false
					}
				}
			}
			if fn_val, has_field := x.fields[method_name]; has_field {
				vm.stack[rec_idx] = fn_val
				return dispatch_call_value(vm, arity, allocator)
			}
			fmt.eprintfln("Unknown method '%s' on %s", method_name, x.type_name)
			vm_fatal_exit(vm)

		case ^heap.Variant:
			// Fast-path `#Module` / `IO#` singletons with a 1-byte suffix/prefix check
			if len(x.tag) > 7 && x.tag[len(x.tag) - 1] == 'e' && strings.has_suffix(x.tag, "#Module") {
				if is_math_variant_tag(x.tag) {
					return handle_math_invoke_method(vm, method_name, arity, allocator)
				}
				if is_bytes_module_tag(x.tag) {
					return handle_bytes_module_invoke(vm, method_name, arity, allocator)
				}
				if is_collection_module_tag(x.tag) {
					return handle_collection_module_invoke(vm, x.tag, method_name, arity, allocator)
				}
				if is_utils_module_tag(x.tag) {
					return handle_utils_module_invoke(vm, x.tag, method_name, arity, allocator)
				}
				if x.tag == "Path#Module" {
					return handle_path_module_invoke(vm, method_name, arity, allocator)
				}
				if x.tag == "Fs#Module" {
					return handle_fs_module_invoke(vm, method_name, arity, allocator)
				}
				if x.tag == "Sys#Module" {
					return handle_sys_module_invoke(vm, method_name, arity, allocator)
				}
				if x.tag == "Process#Module" {
					return handle_process_module_invoke(vm, method_name, arity, allocator)
				}
				if x.tag == "Time#Module" || x.tag == "DateTime#Module" {
					return handle_time_or_datetime_invoke(vm, x.tag, method_name, arity, allocator)
				}
				if x.tag == "Assert#Module" {
					return handle_assert_module_invoke(vm, method_name, arity, allocator)
				}
				if err_prefix, is_emod := is_error_module_tag(x.tag); is_emod {
					args := make([]types.Data, arity, allocator)
					for i := arity - 1; i >= 0; i -= 1 {
						args[i] = pop(vm, allocator)
					}
					_ = pop(vm, allocator)
					if arity == 0 && method_name == "toString" {
						push(vm, types.Data{kind = string, value = err_prefix})
						return false
					}
					push(vm, alloc_std_error_case(vm, err_prefix, method_name, args, allocator))
					return false
				}
			}
			if len(x.tag) > 3 && x.tag[0] == 'I' && is_io_variant_tag(x.tag) {
				return handle_io_invoke_method(vm, x, method_name, arity, allocator)
			}
			if is_res, is_ok := is_result_variant(x.tag); is_res {
				return handle_result_invoke_method(vm, receiver, x, is_ok, method_name, arity, allocator)
			}
			// Built-in `Option` (`Some` / `None`) methods — checked before user `enum$` lookup!
			if x.tag == "Option#Some" || x.tag == "Option#None" || x.tag == "Some" || x.tag == "None" {
				short := "Some" if (x.tag == "Option#Some" || x.tag == "Some") else "None"
				args_buf: [8]types.Data
				args := args_buf[:arity] if arity <= len(args_buf) else make([]types.Data, arity, allocator)
				for i := arity - 1; i >= 0; i -= 1 {
					args[i] = pop(vm, allocator)
				}
				_ = pop(vm, allocator)
				if arity == 0 {
					switch method_name {
					case "isDefined", "nonEmpty":
						push(vm, types.data(short == "Some", nil))
						return false
					case "isEmpty":
						push(vm, types.data(short == "None", nil))
						return false
					case "get":
						assert_msg(short == "Some" && len(x.fields) == 1, "Option.get on None", vm, allocator)
						push(vm, x.fields[0])
						return false
					case "toString":
						push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
						return false
					case "toList":
						if short == "Some" && len(x.fields) == 1 {
							push(vm, make_list_from_slice(vm, x.fields[:1]))
						} else {
							push(vm, make_list_from_slice(vm, nil))
						}
						return false
					}
				}
				if arity == 1 {
					switch method_name {
					case "forall", "exists":
						if short == "None" {
							push(vm, types.data(method_name == "forall", nil))
							return false
						}
						gc_mark := gc_mark_root_point(vm)
						defer gc_restore_roots(vm, gc_mark)
						gc_push_root(vm, receiver)
						call_arg := [1]types.Data{x.fields[0]}
						verdict, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
						if !ok_c do return false
						push(vm, types.data(utils.to_bool(verdict.value), nil))
						return false
					case "foreach":
						if short == "Some" {
							gc_mark := gc_mark_root_point(vm)
							defer gc_restore_roots(vm, gc_mark)
							gc_push_root(vm, receiver)
							call_arg := [1]types.Data{x.fields[0]}
							_, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
							if !ok_c do return false
						}
						push(vm, types.data(nil, nil))
						return false
					case "orElse":
						push(vm, receiver if short == "Some" else args[0])
						return false
					case "getOrElse":
						push(vm, x.fields[0] if short == "Some" && len(x.fields) == 1 else args[0])
						return false
					case "map":
						if short == "None" {
							push(vm, alloc_none_variant(vm))
							return false
						}
						call_arg := [1]types.Data{x.fields[0]}
						mapped, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
						if !ok_c do return false
						push(vm, alloc_some_variant(vm, mapped))
						return false
					case "flatMap":
						if short == "None" {
							push(vm, alloc_none_variant(vm))
							return false
						}
						call_arg := [1]types.Data{x.fields[0]}
						res_opt, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
						if !ok_c do return false
						push(vm, res_opt)
						return false
					case "filter":
						if short == "None" {
							push(vm, alloc_none_variant(vm))
							return false
						}
						call_arg := [1]types.Data{x.fields[0]}
						keep, ok_c := eval_callable_sync(vm, args[0], call_arg[:], allocator)
						if !ok_c do return false
						push(vm, receiver if utils.to_bool(keep.value) else alloc_none_variant(vm))
						return false
					case "contains":
						push(vm, types.data(short == "Some" && len(x.fields) == 1 && data_equals(vm, x.fields[0], args[0]), nil))
						return false
					}
				}
				fmt.eprintfln("Unknown Option method: %s/%d", method_name, arity)
				vm_fatal_exit(vm)
			}
			if is_std_error_variant(x.tag) && arity == 0 {
				if ev, ok_ev := handle_error_variant_member(vm, receiver, x, method_name, allocator); ok_ev {
					_ = pop(vm, allocator)
					push(vm, ev)
					return false
				}
			}
			if enum_owner, has_enum := variant_enum_owner(x.tag); has_enum {
				if pc_addr, has_m := lookup_method_pc4(vm, "enum$", enum_owner, ".", method_name); has_m {
					append(&vm.frames, CallFrame{return_pc = vm.pc + 1, ret_sp = -1, slots = acquire_frame_slots(vm)})
					vm.pc = pc_addr
					return true
				}
				if arity == 0 {
					if pc_addr, has_p := lookup_method_pc4(vm, "enum$", enum_owner, ".$get$", method_name); has_p {
						append(&vm.frames, CallFrame{return_pc = vm.pc + 1, ret_sp = -1, slots = acquire_frame_slots(vm)})
						vm.pc = pc_addr
						return true
					}
				}
			}
			if arity == 0 && method_name == "toString" {
				_ = pop(vm, allocator)
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			fmt.eprintfln("Unknown Variant method '%s' on %s", method_name, x.tag)
			vm_fatal_exit(vm)

		case ^heap.List:
			args_buf: [8]types.Data
			args := args_buf[:arity] if arity <= len(args_buf) else make([]types.Data, arity, allocator)
			for i := arity - 1; i >= 0; i -= 1 {
				args[i] = pop(vm, allocator)
			}
			_ = pop(vm, allocator)
			if arity == 0 && method_name == "toString" {
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			if res, ok_s := invoke_seq_method(vm, x[:], false, method_name, arity, args, allocator); ok_s {
				push(vm, res)
				return false
			}
			if vm.comptime_aborted || vm.test_failed do return false
			if res_e, ok_e := invoke_extra_seq_method(vm, x[:], .List, method_name, arity, args, allocator); ok_e {
				push(vm, res_e)
				return false
			}
			if vm.comptime_aborted || vm.test_failed do return false
			fmt.eprintfln("Unknown List method: %s/%d", method_name, arity)
			vm_fatal_exit(vm)

		case ^heap.Array:
			args_buf: [8]types.Data
			args := args_buf[:arity] if arity <= len(args_buf) else make([]types.Data, arity, allocator)
			for i := arity - 1; i >= 0; i -= 1 {
				args[i] = pop(vm, allocator)
			}
			_ = pop(vm, allocator)
			if arity == 0 && method_name == "toString" {
				push(vm, types.Data{kind = string, value = format_data(vm, receiver, allocator)})
				return false
			}
			if res, ok_s := invoke_seq_method(vm, x[:], true, method_name, arity, args, allocator); ok_s {
				push(vm, res)
				return false
			}
			if vm.comptime_aborted || vm.test_failed do return false
			if res_e, ok_e := invoke_extra_seq_method(vm, x[:], .Array, method_name, arity, args, allocator); ok_e {
				push(vm, res_e)
				return false
			}
			if vm.comptime_aborted || vm.test_failed do return false
			fmt.eprintfln("Unknown Array method: %s/%d", method_name, arity)
			vm_fatal_exit(vm)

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
			return handle_file_invoke_method(vm, receiver, x, method_name, arity, allocator)

		case ^heap.ChildProcess:
			return handle_child_process_invoke(vm, receiver, x, method_name, arity, allocator)
		}
	}

	// 2. Primitive / String / Char methods
	args_buf: [8]types.Data
	args := args_buf[:arity] if arity <= len(args_buf) else make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	rec := pop(vm, allocator)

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
		s := utils.to_string(rec.value)
		if method_name == "charAt" && arity == 1 {
			idx := int(utils.to_int(args[0].value))
			if idx < 0 || idx >= len(s) {
				fmt.eprintfln("String.charAt out of bounds: %d", idx)
				vm_fatal_exit(vm)
			}
			push(vm, types.data(rune(s[idx]), nil))
			return false
		} else if method_name == "substring" && arity == 2 {
			start_idx := int(utils.to_int(args[0].value))
			end_idx := int(utils.to_int(args[1].value))
			if start_idx < 0 || end_idx < start_idx || end_idx > len(s) {
				fmt.eprintfln("String.substring out of bounds: [%d:%d]", start_idx, end_idx)
				vm_fatal_exit(vm)
			}
			push(vm, types.data(s[start_idx:end_idx], allocator))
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
			push(vm, types.data(strings.trim_space(s), allocator))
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
		fmt.eprintfln("Unknown String method: %s/%d", method_name, arity)
		vm_fatal_exit(vm)
	}

	if rec.kind == i64 && arity == 1 && (method_name == "until" || method_name == "to") {
		start_v := utils.to_int(rec.value)
		end_v := utils.to_int(args[0].value)
		limit := end_v + 1 if method_name == "to" else end_v
		cnt := limit - start_v
		if cnt < 0 do cnt = 0
		lst := new(heap.List)
		lst^ = make(heap.List, int(cnt))
		for idx in 0 ..< int(cnt) {
			lst[idx] = types.data(start_v + i64(idx), nil)
		}
		id := alloc_heap_obj(vm, lst)
		push(vm, types.data(types.ref(id), nil))
		return false
	}

	fmt.eprintfln("Cannot invoke method '%s'/%d on '%v'", method_name, arity, rec.kind)
	vm_fatal_exit(vm)
}

data_equals :: proc(vm: ^VM, lhs, rhs: types.Data) -> bool {
	if host_stack_exhausted() {
		_ = raise_stack_overflow(vm, "value nesting", effective_call_depth_limit(vm), context.temp_allocator)
		return false
	}
	if lhs.kind != rhs.kind {
		return false
	}
	switch a in lhs.value {
	case nil:
		return rhs.value == nil
	case i64:
		return a == rhs.value.(i64)
	case f64:
		return a == rhs.value.(f64)
	case bool:
		return a == rhs.value.(bool)
	case rune:
		return a == rhs.value.(rune)
	case string:
		return a == rhs.value.(string)
	case types.ref:
		b := rhs.value.(types.ref)
		if a == b {
			return true
		}
		obj_a, ok_a := heap_lookup(vm, i64(a))
		obj_b, ok_b := heap_lookup(vm, i64(b))
		if !ok_a || !ok_b {
			return false
		}
		va, is_va := obj_a.(^heap.Variant)
		vb, is_vb := obj_b.(^heap.Variant)
		if is_va && is_vb {
			if va.tag != vb.tag {
				// Allow built-in `Option#Some` and user `Option#Some` / unqualified `Some` to compare equal if same short Option tag
				sa := variant_short_tag(va.tag)
				sb := variant_short_tag(vb.tag)
				if !((sa == "Some" || sa == "None" || sa == "Ok" || sa == "Err") && sa == sb) {
					return false
				}
			}
			if len(va.fields) != len(vb.fields) {
				return false
			}
			for i in 0 ..< len(va.fields) {
				if !data_equals(vm, va.fields[i], vb.fields[i]) {
					return false
				}
			}
			return true
		}
		sa, is_sa := obj_a.(^heap.Struct)
		sb, is_sb := obj_b.(^heap.Struct)
		if is_sa && is_sb {
			// `case class` instances store `"$fields"` metadata and use structural equality!
			_, case_a := sa.fields["$fields"]
			_, case_b := sb.fields["$fields"]
			if case_a && case_b && sa.type_name == sb.type_name && len(sa.fields) == len(sb.fields) {
				for k, fva in sa.fields {
					fvb, has_k := sb.fields[k]
					if !has_k || !data_equals(vm, fva, fvb) {
						return false
					}
				}
				return true
			}
			return false
		}
		la, is_la := obj_a.(^heap.List)
		lb, is_lb := obj_b.(^heap.List)
		if is_la && is_lb {
			if len(la) != len(lb) {
				return false
			}
			for i in 0 ..< len(la) {
				if !data_equals(vm, la[i], lb[i]) {
					return false
				}
			}
			return true
		}
		ba, is_ba := obj_a.(^heap.Bytes)
		bb, is_bb := obj_b.(^heap.Bytes)
		if is_ba && is_bb {
			if len(ba) != len(bb) {
				return false
			}
			for i in 0 ..< len(ba) {
				if ba[i] != bb[i] {
					return false
				}
			}
			return true
		}
		ma, is_ma := obj_a.(^heap.Map)
		mb, is_mb := obj_b.(^heap.Map)
		if is_ma && is_mb {
			return maps_equal(vm, ma, mb)
		}
		sta, is_sta := obj_a.(^heap.Set)
		stb, is_stb := obj_b.(^heap.Set)
		if is_sta && is_stb {
			return sets_equal(vm, sta, stb)
		}
		dqa, is_dqa := obj_a.(^heap.Deque)
		dqb, is_dqb := obj_b.(^heap.Deque)
		if is_dqa && is_dqb {
			return deques_equal(vm, dqa, dqb)
		}
		rea, is_rea := obj_a.(^heap.Regex)
		reb, is_reb := obj_b.(^heap.Regex)
		if is_rea && is_reb {
			return rea.pattern == reb.pattern && rea.flags == reb.flags
		}
		return false
	}
	return false
}

format_data :: proc(vm: ^VM, val: types.Data, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	format_data_into(vm, &b, val, allocator)
	return strings.to_string(b)
}

// Streams `val`'s display form into `b` (no intermediate per-level strings, so deep
// structures format in linear time). Fails with a clean StackOverflowError instead
// of exhausting the host stack on pathologically deep values.
format_data_into :: proc(vm: ^VM, b: ^strings.Builder, val: types.Data, allocator: mem.Allocator) {
	if host_stack_exhausted() {
		_ = raise_stack_overflow(vm, "value nesting", effective_call_depth_limit(vm), allocator)
		strings.write_string(b, "...")
		return
	}
	switch v in val.value {
	case nil:
		strings.write_string(b, strings.clone("()", allocator))
		return
	case string:
		strings.write_string(b, strings.clone(v, allocator))
		return
	case i64:
		strings.write_string(b, fmt.aprintf("%d", v, allocator = allocator))
		return
	case f64:
		if math.is_nan(v) {
			strings.write_string(b, strings.clone("NaN", allocator))
			return
		}
		if math.is_inf(v, 1) {
			strings.write_string(b, strings.clone("Infinity", allocator))
			return
		}
		if math.is_inf(v, -1) {
			strings.write_string(b, strings.clone("-Infinity", allocator))
			return
		}
		raw := fmt.aprintf("%v", v, allocator = allocator)
		if !strings.contains_any(raw, ".eE") {
			strings.write_string(b, fmt.aprintf("%s.0", raw, allocator = allocator))
			return
		}
		strings.write_string(b, raw)
		return
	case bool:
		strings.write_string(b, strings.clone("true" if v else "false", allocator))
		return
	case rune:
		buf := [1]rune{v}
		strings.write_string(b, utf8.runes_to_string(buf[:], allocator))
		return
	case types.ref:
		obj, ok := heap_lookup(vm, i64(v))
		if !ok {
			strings.write_string(b, fmt.aprintf("<ref:%d>", i64(v), allocator = allocator))
			return
		}
		switch x in obj {
		case ^heap.Variant:
			if is_io_variant_tag(x.tag) {
				strings.write_string(b, strings.clone(format_io_variant(vm, x), allocator))
				return
			}
			if is_math_variant_tag(x.tag) {
				strings.write_string(b, strings.clone("Math", allocator))
				return
			}
			if is_bytes_module_tag(x.tag) {
				strings.write_string(b, strings.clone("Bytes", allocator))
				return
			}
			if is_collection_module_tag(x.tag) || is_utils_module_tag(x.tag) || is_path_or_fs_module_tag(x.tag) || is_sys_process_time_module_tag(x.tag) {
				strings.write_string(b, strings.clone(x.tag[:strings.index_byte(x.tag, '#')], allocator))
				return
			}
			if err_prefix, is_emod := is_error_module_tag(x.tag); is_emod {
				strings.write_string(b, strings.clone(err_prefix, allocator))
				return
			}
			if x.tag == "$Tuple" {
				fmt.sbprint(b, "(")
				for i in 0 ..< len(x.fields) {
					if i > 0 {
						fmt.sbprint(b, ", ")
					}
					format_data_into(vm, b, x.fields[i], allocator)
				}
				fmt.sbprint(b, ")")
				return
			}
			if enum_owner, has_enum := variant_enum_owner(x.tag); has_enum {
				p_key := fmt.aprintf("enum$%s.$get$toString", enum_owner, allocator = allocator)
				if pc_addr, has_p := vm.methods[p_key]; has_p {
					if custom, ok_c := eval_method_sync(vm, pc_addr, val, allocator); ok_c && custom.kind == string {
						strings.write_string(b, utils.to_string(custom.value))
						return
					}
				}
				m_key := fmt.aprintf("enum$%s.toString", enum_owner, allocator = allocator)
				if pc_addr, has_m := vm.methods[m_key]; has_m {
					if custom, ok_c := eval_method_sync(vm, pc_addr, val, allocator); ok_c && custom.kind == string {
						strings.write_string(b, utils.to_string(custom.value))
						return
					}
				}
			}
			disp_tag := variant_short_tag(x.tag)
			if len(x.fields) == 0 {
				strings.write_string(b, strings.clone(disp_tag, allocator))
				return
			}
			fmt.sbprintf(b, "%s(", disp_tag)
			for i in 0 ..< len(x.fields) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into(vm, b, x.fields[i], allocator)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.Struct:
			p_key := fmt.aprintf("%s.$get$toString", x.type_name, allocator = allocator)
			if pc_addr, has_p := vm.methods[p_key]; has_p {
				if custom, ok_c := eval_method_sync(vm, pc_addr, val, allocator); ok_c && custom.kind == string {
					strings.write_string(b, utils.to_string(custom.value))
					return
				}
			}
			m_key := fmt.aprintf("%s.toString", x.type_name, allocator = allocator)
			if pc_addr, has_m := vm.methods[m_key]; has_m {
				if custom, ok_c := eval_method_sync(vm, pc_addr, val, allocator); ok_c && custom.kind == string {
					strings.write_string(b, utils.to_string(custom.value))
					return
				}
			}
			if fcsv_data, is_case := x.fields["$fields"]; is_case {
				fcsv := utils.to_string(fcsv_data.value)
				fmt.sbprintf(b, "%s(", short_type_name(x.type_name))
				if fcsv != "" {
					fnames := strings.split(fcsv, ",", allocator)
					for fname, idx in fnames {
						if idx > 0 {
							fmt.sbprint(b, ", ")
						}
						if fv, has_f := x.fields[fname]; has_f {
							format_data_into(vm, b, fv, allocator)
						}
					}
				}
				fmt.sbprint(b, ")")
				return
			}
			strings.write_string(b, fmt.aprintf("%s(...)", short_type_name(x.type_name), allocator = allocator))
			return
		case ^heap.List:
			fmt.sbprint(b, "List(")
			for i in 0 ..< len(x) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into(vm, b, x[i], allocator)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.Array:
			fmt.sbprint(b, "Array(")
			for i in 0 ..< len(x) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into(vm, b, x[i], allocator)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.Bytes:
			fmt.sbprint(b, "Bytes(")
			for i in 0 ..< len(x) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				fmt.sbprintf(b, "%d", x[i])
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.ArrayBuffer:
			fmt.sbprint(b, "ArrayBuffer(")
			for i in 0 ..< len(x.elems) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into(vm, b, x.elems[i], allocator)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.Map:
			strings.write_string(b, format_map(vm, x, allocator))
			return
		case ^heap.Set:
			strings.write_string(b, format_set(vm, x, allocator))
			return
		case ^heap.Deque:
			fmt.sbprint(b, "Deque(")
			for i in 0 ..< x.count {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into(vm, b, deque_get(x, i), allocator)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.PriorityQueue:
			fmt.sbprint(b, "PriorityQueue(")
			for i in 0 ..< len(x.elems) {
				if i > 0 {
					fmt.sbprint(b, ", ")
				}
				format_data_into(vm, b, x.elems[i], allocator)
			}
			fmt.sbprint(b, ")")
			return
		case ^heap.StringBuilder:
			strings.write_string(b, strings.clone_from_bytes(x.buf[:], allocator))
			return
		case ^heap.Regex:
			strings.write_string(b, fmt.aprintf("Regex(/%s/%s)", x.pattern, x.flags, allocator = allocator))
			return
		case ^heap.FileHandle:
			state_s := "closed" if x.closed else "open"
			strings.write_string(b, fmt.aprintf("File(%s, %s)", x.path, state_s, allocator = allocator))
			return
		case ^heap.ChildProcess:
			strings.write_string(b, fmt.aprintf("ChildProcess(pid=%d)", x.pid, allocator = allocator))
			return
		case ^heap.Closure:
			strings.write_string(b, strings.clone("<closure>", allocator))
			return
		case ^heap.Cell:
			format_data_into(vm, b, x.value, allocator)
			return
		}
	}
	strings.write_string(b, strings.clone("", allocator))
	return
}

handle_int_opcode :: proc(a, b: i64, op: ops.OpCode) -> (bool, i64) {
	result: i64
	#partial switch op {
	case .Add:
		result = a + b
	case .Sub:
		result = a - b
	case .Mult:
		result = a * b
	case .Div:
		result = a / b
	case .Mod:
		result = a % b
	case:
		return false, i64(0)
	}
	return true, result
}

handle_float_opcode :: proc(a, b: f64, op: ops.OpCode) -> (bool, f64) {
	result: f64
	#partial switch op {
	case .Add:
		result = a + b
	case .Sub:
		result = a - b
	case .Mult:
		result = a * b
	case .Div:
		result = a / b
	case .Mod:
		result = math.mod_f64(a, b)
	case:
		return false, f64(0)
	}
	return true, result
}

handle_opcode :: proc{handle_int_opcode, handle_float_opcode}

handle_values :: proc(a, b: types.Data, op: ops.OpCode, arena: mem.Allocator, quiet: bool = false) -> (types.Data, bool) {
	// Promote Char (rune) arithmetic with Char/Int to Int (i64)
	if (a.kind == rune || a.kind == i64) && (b.kind == rune || b.kind == i64) && (a.kind == rune || b.kind == rune) {
		a_int := i64(utils.to_char(a.value)) if a.kind == rune else utils.to_int(a.value)
		b_int := i64(utils.to_char(b.value)) if b.kind == rune else utils.to_int(b.value)
		ok, temp := handle_opcode(a_int, b_int, op)
		if ok {
			return types.Data{kind = i64, value = temp}, true
		}
	}
	// Promote mixed Int/Double arithmetic to Double (f64)
	if (a.kind == f64 || a.kind == i64) && (b.kind == f64 || b.kind == i64) && (a.kind == f64 || b.kind == f64) {
		a_float := utils.to_float(a.value)
		b_float := utils.to_float(b.value)
		ok, temp := handle_opcode(a_float, b_float, op)
		if ok {
			return types.Data{kind = f64, value = temp}, true
		}
	}
	if a.kind != b.kind {
		if !quiet {
			fmt.eprintfln("Error: mismatched types: '%v' and '%v'", a, b)
		}
		return types.Data{}, false
	}
	res: types.Data
	if a.kind == string && b.kind == string && op == .Add {
		sa := utils.to_string(a.value)
		sb := utils.to_string(b.value)
		if len(sa) == 0 do return b, true
		if len(sb) == 0 do return a, true
		buf := make([]u8, len(sa) + len(sb), arena)
		copy(buf[:len(sa)], sa)
		copy(buf[len(sa):], sb)
		return types.Data{kind = string, value = string(buf)}, true
	}
	if a.kind == i64 {
		a_int := utils.to_int(a.value)
		b_int := utils.to_int(b.value)
		ok, temp := handle_opcode(a_int, b_int, op)
		if ok {
			res.value = temp
			res.kind = i64
		}
	} else if a.kind == f64 {
		a_float := utils.to_float(a.value)
		b_float := utils.to_float(b.value)
		ok, temp := handle_opcode(a_float, b_float, op)
		if ok {
			res.value = temp
			res.kind = f64
		}
	} else {
		if !quiet {
			fmt.eprintfln("Unsupported operation '%v' on type '%v'", op, a.kind)
		}
		return types.Data{}, false
	}
	return res, true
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

free_allocated_dyn_arrs :: proc() {
	// Heap objects are now owned per-VM and reclaimed via mark-and-sweep GC + destroy_vm_state.
}

// ============================================================================
// Constant Pool Serialization & Materialization (for Compile-Time VM Values)
// ============================================================================

is_const_cacheable :: proc(vm: ^VM, const_idx: int) -> bool {
	if const_idx < 0 || const_idx >= len(vm.const_pool) || len(vm.const_cacheable) == 0 {
		return false
	}
	state := vm.const_cacheable[const_idx]
	if state == 1 do return true
	if state == 2 do return false

	// Optimistically mark 1 to handle cyclic constant graphs safely
	vm.const_cacheable[const_idx] = 1
	e := vm.const_pool[const_idx]
	ok := false
	switch e.kind {
	case .Primitive, .Regex:
		ok = true
	case .Array, .Cell, .Bytes:
		ok = false
	case .List, .Variant, .Closure, .Map, .Set:
		ok = true
		for child_idx in e.elems {
			if !is_const_cacheable(vm, child_idx) {
				ok = false
				break
			}
		}
	case .Struct:
		if e.str_name == "DateTime" || e.str_name == "RegexMatch" || strings.has_prefix(e.str_name, "object$") {
			ok = true
			for cf in e.fields {
				if !is_const_cacheable(vm, cf.const_idx) {
					ok = false
					break
				}
			}
		}
	}
	vm.const_cacheable[const_idx] = 1 if ok else 2
	return ok
}

materialize_const :: proc(vm: ^VM, const_idx: int, allocator: mem.Allocator) -> types.Data {
	if vm.const_pool[const_idx].kind == .Primitive {
		return vm.const_pool[const_idx].prim
	}
	materialized := make(map[int]i64)
	defer delete(materialized)
	return materialize_const_rec(vm, const_idx, &materialized, allocator)
}

materialize_const_rec :: proc(
	vm: ^VM,
	const_idx: int,
	materialized: ^map[int]i64,
	allocator: mem.Allocator,
) -> types.Data {
	e := vm.const_pool[const_idx]
	if e.kind == .Primitive {
		return e.prim
	}

	if existing_id, ok := materialized[const_idx]; ok {
		return types.data(types.ref(existing_id), nil)
	}

	switch e.kind {
	case .Primitive:
		return e.prim
	case .Array:
		arr := new(heap.Array)
		arr^ = make(heap.Array, len(e.elems))
		id := alloc_heap_obj(vm, arr)
		materialized[const_idx] = id
		for child_idx, i in e.elems {
			arr[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .List:
		lst := new(heap.List)
		lst^ = make(heap.List, len(e.elems))
		id := alloc_heap_obj(vm, lst)
		materialized[const_idx] = id
		for child_idx, i in e.elems {
			lst[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .Struct:
		s := new(heap.Struct)
		s.type_name = e.str_name
		s.fields = make(map[string]types.Data)
		id := alloc_heap_obj(vm, s)
		materialized[const_idx] = id
		for cf in e.fields {
			fv := materialize_const_rec(vm, cf.const_idx, materialized, allocator)
			if fv.kind == types.ref do s.has_refs = true
			s.fields[cf.name] = fv
		}
		return types.data(types.ref(id), nil)

	case .Variant:
		v := new(heap.Variant)
		v.tag = e.str_name
		v.fields = make([dynamic]types.Data, len(e.elems))
		id := alloc_heap_obj(vm, v)
		materialized[const_idx] = id
		for child_idx, i in e.elems {
			v.fields[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .Closure:
		c := new(heap.Closure)
		c.func_pc = e.func_pc
		c.captures = make([dynamic]types.Data, len(e.elems))
		id := alloc_heap_obj(vm, c)
		materialized[const_idx] = id
		for child_idx, i in e.elems {
			c.captures[i] = materialize_const_rec(vm, child_idx, materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .Cell:
		cell := new(heap.Cell)
		id := alloc_heap_obj(vm, cell)
		materialized[const_idx] = id
		if len(e.elems) > 0 {
			cell.value = materialize_const_rec(vm, e.elems[0], materialized, allocator)
		}
		return types.data(types.ref(id), nil)

	case .Bytes:
		res := make_bytes_from_slice(vm, transmute([]u8)e.str_name)
		materialized[const_idx] = i64(res.value.(types.ref))
		return res

	case .Map:
		m, r := alloc_map_obj(vm, false)
		materialized[const_idx] = i64(r.value.(types.ref))
		pair_count := len(e.elems) / 2
		for p in 0 ..< pair_count {
			kv := materialize_const_rec(vm, e.elems[p * 2], materialized, allocator)
			vv := materialize_const_rec(vm, e.elems[p * 2 + 1], materialized, allocator)
			_, _ = map_put_internal(vm, m, kv, vv)
		}
		return r

	case .Set:
		s, r := alloc_set_obj(vm, false)
		materialized[const_idx] = i64(r.value.(types.ref))
		for child_idx in e.elems {
			ev := materialize_const_rec(vm, child_idx, materialized, allocator)
			_ = set_add_internal(vm, s, ev)
		}
		return r

	case .Regex:
		fl_str := utils.to_string(e.prim.value) if e.prim.kind == string else ""
		re_ref, err_msg, ok_re := compile_regex_obj(vm, e.str_name, fl_str, allocator)
		assert_msg(ok_re, err_msg, vm, allocator)
		materialized[const_idx] = i64(re_ref.value.(types.ref))
		return re_ref
	}
	return types.Data{}
}

serialize_value_to_pool :: proc(
	vm: ^VM,
	val: types.Data,
	pc_to_label: map[int]string,
	pool: ^[dynamic]heap.ConstEntry,
	arena: mem.Allocator,
) -> (int, bool) {
	visited := make(map[i64]int)
	defer delete(visited)
	return serialize_value_rec(vm, val, pc_to_label, pool, &visited, arena)
}

serialize_value_rec :: proc(
	vm: ^VM,
	val: types.Data,
	pc_to_label: map[int]string,
	pool: ^[dynamic]heap.ConstEntry,
	visited: ^map[i64]int,
	arena: mem.Allocator,
) -> (int, bool) {
	if val.kind != types.ref {
		cloned := val
		if val.kind == string {
			cloned = types.data(utils.to_string(val.value), arena)
		}
		idx := len(pool^)
		append(pool, heap.ConstEntry{kind = .Primitive, prim = cloned})
		return idx, true
	}

	heap_id := i64(val.value.(types.ref))
	if existing, ok := visited[heap_id]; ok {
		return existing, true
	}

	obj, exists := heap_lookup(vm, heap_id)
	if !exists {
		return -1, false
	}

	my_idx := len(pool^)
	append(pool, heap.ConstEntry{})
	visited[heap_id] = my_idx

	switch x in obj {
	case ^heap.Array:
		elems := make([]int, len(x), arena)
		for item, i in x {
			cidx, ok := serialize_value_rec(vm, item, pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			elems[i] = cidx
		}
		pool[my_idx] = heap.ConstEntry{kind = .Array, elems = elems}
		return my_idx, true

	case ^heap.List:
		elems := make([]int, len(x), arena)
		for item, i in x {
			cidx, ok := serialize_value_rec(vm, item, pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			elems[i] = cidx
		}
		pool[my_idx] = heap.ConstEntry{kind = .List, elems = elems}
		return my_idx, true

	case ^heap.Struct:
		keys := make([dynamic]string, 0, len(x.fields), arena)
		for k in x.fields {
			append(&keys, k)
		}
		slice.sort(keys[:])
		fields := make([]heap.ConstField, len(keys), arena)
		for k, i in keys {
			cidx, ok := serialize_value_rec(vm, x.fields[k], pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			fields[i] = heap.ConstField{name = strings.clone(k, arena), const_idx = cidx}
		}
		pool[my_idx] = heap.ConstEntry{
			kind     = .Struct,
			str_name = strings.clone(x.type_name, arena),
			fields   = fields,
		}
		return my_idx, true

	case ^heap.Variant:
		elems := make([]int, len(x.fields), arena)
		for item, i in x.fields {
			cidx, ok := serialize_value_rec(vm, item, pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			elems[i] = cidx
		}
		pool[my_idx] = heap.ConstEntry{
			kind     = .Variant,
			str_name = strings.clone(x.tag, arena),
			elems    = elems,
		}
		return my_idx, true

	case ^heap.Closure:
		lbl, has_lbl := pc_to_label[int(x.func_pc)]
		if !has_lbl {
			return -1, false
		}
		elems := make([]int, len(x.captures), arena)
		for item, i in x.captures {
			cidx, ok := serialize_value_rec(vm, item, pc_to_label, pool, visited, arena)
			if !ok do return -1, false
			elems[i] = cidx
		}
		pool[my_idx] = heap.ConstEntry{
			kind     = .Closure,
			str_name = strings.clone(lbl, arena),
			elems    = elems,
		}
		return my_idx, true

	case ^heap.Cell:
		elems := make([]int, 1, arena)
		cidx, ok := serialize_value_rec(vm, x.value, pc_to_label, pool, visited, arena)
		if !ok do return -1, false
		elems[0] = cidx
		pool[my_idx] = heap.ConstEntry{kind = .Cell, elems = elems}
		return my_idx, true

	case ^heap.Bytes:
		pool[my_idx] = heap.ConstEntry{
			kind     = .Bytes,
			str_name = strings.clone_from_bytes(x[:], arena),
		}
		return my_idx, true

	case ^heap.Map:
		if x.is_mutable {
			return -1, false
		}
		elems := make([dynamic]int, 0, x.live_count * 2, arena)
		for entry in x.entries {
			if !entry.active do continue
			kc, ok_k := serialize_value_rec(vm, entry.key, pc_to_label, pool, visited, arena)
			if !ok_k do return -1, false
			vc, ok_v := serialize_value_rec(vm, entry.value, pc_to_label, pool, visited, arena)
			if !ok_v do return -1, false
			append(&elems, kc, vc)
		}
		pool[my_idx] = heap.ConstEntry{kind = .Map, elems = elems[:]}
		return my_idx, true

	case ^heap.Set:
		if x.is_mutable {
			return -1, false
		}
		elems := make([dynamic]int, 0, x.live_count, arena)
		for entry in x.elems {
			if !entry.active do continue
			ec, ok_e := serialize_value_rec(vm, entry.elem, pc_to_label, pool, visited, arena)
			if !ok_e do return -1, false
			append(&elems, ec)
		}
		pool[my_idx] = heap.ConstEntry{kind = .Set, elems = elems[:]}
		return my_idx, true

	case ^heap.Regex:
		pool[my_idx] = heap.ConstEntry{
			kind     = .Regex,
			prim     = types.Data{kind = string, value = strings.clone(x.flags, arena)},
			str_name = strings.clone(x.pattern, arena),
		}
		return my_idx, true

	case ^heap.ArrayBuffer, ^heap.Deque, ^heap.PriorityQueue, ^heap.StringBuilder, ^heap.FileHandle, ^heap.ChildProcess:
		return -1, false
	}
	return -1, false
}
