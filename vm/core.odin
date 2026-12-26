package vm

import "base:builtin"
import "core:c/libc"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"

import "../heap"
import inst "../instructions"
import "../ops"
import "../types"
import "../utils"

// ============================================================================
// Core VM State, Decoded Instruction Schema & Low-Level Stack/Heap Primitives
// ============================================================================

STACK_LIMIT :: 4096
VariantObj :: heap.Variant
StructObj :: heap.Struct
ListObj :: heap.List

// Synthesized superinstruction opcodes (values >= 128; 0..81 mirror `ops.OpCode`).
SUPER_STORE_LOCAL_MARK            :: u8(128)
SUPER_PUSH_STORE_LOCAL            :: u8(129)
SUPER_LOAD_LOCAL_2                :: u8(130)
SUPER_LOAD_LOCAL_PUSH             :: u8(131)
SUPER_LOAD_LOCAL_GET_MEMBER       :: u8(132)
SUPER_INC_LOCAL_IMM               :: u8(133)
SUPER_LOAD_LOCAL_ADD_IMM          :: u8(134)
SUPER_LOCAL_CMP_IMM_JUMPIFNOT     :: u8(135)
SUPER_CMP_JUMPIFNOT               :: u8(136)
SUPER_MATCH_TAG_JUMPIFNOT         :: u8(137)
SUPER_DUP_MATCH_TAG_JUMPIFNOT     :: u8(138)
SUPER_DUP_GET_VARIANT_STORE_LOCAL :: u8(139)
SUPER_PUSH_ZERO_MAKE_VARIANT      :: u8(140)
SUPER_MAKE_VARIANT_1              :: u8(141)
SUPER_PUSH_ZERO_MAKE_CLOSURE      :: u8(142)

DecodedInst :: struct {
	dop:           u8,
	op:            ops.OpCode,
	cmp_op:        ops.OpCode,
	fused_steps:   u8,
	has_sharp_tag: bool,
	arity:         i32,
	sym_slot:      i32,
	aux_slot:      i32,
	jump_pc:       i32,
	cached_slot:   i32,
	int_op:        i64,
	aux_imm:       i64,
	cached_ref:    i64,
	str_op:        string,
	cached_type:   string,
	val_op:        types.Data,
}

SeqKind :: enum {
	List,
	Array,
	ArrayBuffer,
}

HocOp :: enum u8 {
	SeqMap,
	SeqFilter,
	SeqFilterNot,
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
	src_ref:     types.Data,
	elems:       []types.Data,
	out_slice:   []types.Data,
	out_dyn:     [dynamic]types.Data,
	out_dyn2:    [dynamic]types.Data,
	acc:         types.Data,
	count:       i64,
	idx:         int,
}

InputStream :: struct {
	is_os_stdin: bool,
	buf:         [dynamic]u8,
	pos:         int,
	eof:         bool,
}

OutputStreamKind :: enum {
	Stdout,
	Stderr,
	Buffer,
}

OutputStream :: struct {
	kind:          OutputStreamKind,
	buffered:      bool,
	buf:           [dynamic]u8,
	bytes_written: i64,
}

DiscoveredTest :: struct {
	label_key: string,
	name:      string,
	pc:        int,
}

TestCaseOutcome :: struct {
	name:         string,
	passed:       bool,
	failure_msg:  string,
	captured_out: string,
	elapsed_ns:   i64,
}

CallFrame :: struct {
	return_pc:        int,
	ret_sp:           int,
	locals_base:      int,
	locals_len:       int,
	hoc_idx:          int,
	env:              ^heap.Closure,
	env_ref:          i64,
	// pc + 1 of the instruction in the caller frame that re-entered the
	// interpreter from native code (0 = not a native re-entry). Used for backtraces.
	native_caller_pc: int,
}

ExecUntilProc :: #type proc(vm: ^VM, target_frame_depth: int, stop_pc: int, allocator: mem.Allocator)
InitWorkerProc :: #type proc(worker: ^VM, parent: ^VM)
DestroyWorkerProc :: #type proc(worker: ^VM)
ReleaseFutureProc :: #type proc(ptr: rawptr, join_before_release: bool)

VM :: struct {
	program:               ^[dynamic]^inst.Instruction,
	methods:               map[string]int,
	const_pool:            []heap.ConstEntry,
	comptime_mode:         bool,
	comptime_aborted:      bool,
	comptime_abort_reason: string,
	comptime_jmp_buf:      ^libc.jmp_buf,
	is_worker:             bool,
	in_signal_handler:     bool,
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
	list_pool:             [dynamic]^ListObj,
	gc_marked:             [dynamic]bool,
	gc_worklist:           [dynamic]i64,
	decoded:               []DecodedInst,
	exec_until_fn:         ExecUntilProc,
	init_worker_fn:        InitWorkerProc,
	destroy_worker_fn:     DestroyWorkerProc,
	release_future_fn:     ReleaseFutureProc,
	spawned_futures:       [dynamic]rawptr,
	signal_handlers:       [64]types.Data,
	profile_vm:            bool,
	gc_runs:               i64,
	gc_ns:                 i64,
	op_counts:             [82]i64,
}

// ============================================================================
// Call Frame, Operand Stack & Heap Slot Primitives
// ============================================================================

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

push :: #force_inline proc(vm: ^VM, val: types.Data) {
	if vm.sp >= len(vm.stack) {
		append(&vm.stack, val)
	} else {
		vm.stack[vm.sp] = val
	}
	vm.sp += 1
}

alloc_list_raw :: #force_inline proc(vm: ^VM) -> ^heap.List {
	if n := len(vm.list_pool); n > 0 {
		l := builtin.pop(&vm.list_pool)
		l^ = {}
		return l
	}
	return new(heap.List)
}

alloc_list_uninit :: #force_inline proc(vm: ^VM, count: int) -> ^heap.List {
	l := alloc_list_raw(vm)
	if count > 0 {
		b := new(heap.ListBacking)
		b.rc = 1
		b.front_used = 0
		b.back_used = count
		b.buf = make([]types.Data, count)
		l.backing = b
		l.elems = b.buf
	}
	return l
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

// ============================================================================
// Method-Table Lookup, Closure Arity & Tag/Scalar Helpers
// ============================================================================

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

lookup_method_pc4 :: #force_inline proc(vm: ^VM, p1, p2, p3, p4: string) -> (int, bool) {
	total := len(p1) + len(p2) + len(p3) + len(p4)
	buf: [256]u8
	if total <= len(buf) {
		i1 := len(p1)
		i2 := i1 + len(p2)
		i3 := i2 + len(p3)
		copy(buf[:i1], p1)
		copy(buf[i1:i2], p2)
		copy(buf[i2:i3], p3)
		copy(buf[i3:total], p4)
		pc, ok := vm.methods[string(buf[:total])]
		return pc, ok
	}
	return lookup_method_pc(vm, p1, p2, strings.concatenate({p3, p4}, context.temp_allocator))
}

parse_invoke_spec :: #force_inline proc(spec: string) -> (string, int, bool) {
	n := len(spec)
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

get_closure_arity_cached :: #force_inline proc(vm: ^VM, cl: ^heap.Closure) -> int {
	if cl.cached_arity != 0 {
		return -1 if cl.cached_arity < 0 else int(cl.cached_arity) - 1
	}
	ar := closure_param_arity(vm, int(cl.func_pc))
	cl.cached_arity = -1 if ar < 0 else i32(ar + 1)
	return ar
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

match_variant_tag :: #force_inline proc(actual_tag: string, expected: string, expected_has_sharp: bool) -> bool {
	if expected_has_sharp {
		if actual_tag == expected {
			return true
		}
		if strings.has_prefix(expected, "Option#") || strings.has_prefix(expected, "Result#") {
			return variant_short_tag(actual_tag) == variant_short_tag(expected)
		}
		return false
	}
	return variant_short_tag(actual_tag) == expected
}

mix_u64 :: proc(x: u64) -> u64 {
	z := x + 0x9E3779B97F4A7C15
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return z ~ (z >> 31)
}

to_math_f64 :: proc(d: types.Data) -> f64 {
	#partial switch v in d.value {
	case f64:
		return v
	case i64:
		return f64(v)
	case rune:
		return f64(v)
	}
	return utils.to_float(d.value)
}

// ============================================================================
// Low-Level I/O Stream Lifecycle & Output Flushing
// ============================================================================

is_io_variant_tag :: proc(tag: string) -> bool {
	return tag == "IO#StdIn" || tag == "IO#StdOut" || tag == "IO#StdErr" || tag == "IO#Console"
}

format_io_variant :: proc(vm: ^VM, v: ^heap.Variant) -> string {
	switch v.tag {
	case "IO#StdIn":
		if len(v.fields) > 0 {
			idx := int(utils.to_int(v.fields[0].value))
			if idx >= 0 && idx < len(vm.in_streams) && !vm.in_streams[idx].is_os_stdin {
				return "StdIn(buffer)"
			}
		}
		return "StdIn"
	case "IO#StdOut":
		if len(v.fields) > 0 {
			idx := int(utils.to_int(v.fields[0].value))
			if idx >= 0 && idx < len(vm.out_streams) && vm.out_streams[idx].kind == .Buffer {
				return "StdOut(buffer)"
			}
		}
		return "StdOut"
	case "IO#StdErr":
		return "StdErr"
	case "IO#Console":
		return "Console"
	}
	return v.tag
}

init_vm_io :: proc(vm: ^VM) {
	vm.in_streams = make([dynamic]InputStream, 0, 2)
	if override_str, has_override := vm.stdin_override.?; has_override {
		raw := make([dynamic]u8, len(override_str))
		copy(raw[:], transmute([]u8)override_str)
		append(&vm.in_streams, InputStream{
			is_os_stdin = false,
			buf         = raw,
			pos         = 0,
			eof         = true,
		})
	} else {
		append(&vm.in_streams, InputStream{
			is_os_stdin = true,
			buf         = make([dynamic]u8, 0, 256),
			pos         = 0,
			eof         = false,
		})
	}

	vm.out_streams = make([dynamic]OutputStream, 0, 2)
	append(&vm.out_streams, OutputStream{
		kind          = .Stdout,
		buffered      = false,
		buf           = make([dynamic]u8, 0),
		bytes_written = 0,
	})
	append(&vm.out_streams, OutputStream{
		kind          = .Stderr,
		buffered      = false,
		buf           = make([dynamic]u8, 0),
		bytes_written = 0,
	})
}

out_flush :: proc(vm: ^VM, s: ^OutputStream) {
	if s.kind == .Buffer {
		return
	}
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return
	}
	if len(s.buf) > 0 {
		if s.kind == .Stdout && vm.capture_stdout {
			append(&vm.captured_stdout, ..s.buf[:])
		} else {
			handle := os.stdout if s.kind == .Stdout else os.stderr
			_, _ = os.write(handle, s.buf[:])
		}
		clear(&s.buf)
	}
}

flush_all_vm_outputs :: proc(vm: ^VM) {
	if vm.comptime_mode {
		return
	}
	for &outs in vm.out_streams {
		if outs.kind != .Buffer && len(outs.buf) > 0 {
			out_flush(vm, &outs)
		}
	}
}

destroy_vm_io :: proc(vm: ^VM) {
	flush_all_vm_outputs(vm)
	for &outs in vm.out_streams {
		delete(outs.buf)
	}
	delete(vm.out_streams)
	vm.out_streams = {}

	for &ins in vm.in_streams {
		delete(ins.buf)
	}
	delete(vm.in_streams)
	vm.in_streams = {}
}
