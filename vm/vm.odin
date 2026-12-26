package vm

import "core:c/libc"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import "../heap"
import inst "../instructions"
import "../ops"
import "../types"
import "../utils"

// ============================================================================
// Top-Level VM Lifecycle, Execution Entrypoint & `@test` Suite Runner
// ============================================================================

init_worker_vm :: proc(worker: ^VM, parent: ^VM) {
	init_vm_core(worker)
}

init_vm_core :: proc(vm: ^VM) {
	vm.exec_until_fn = exec_vm_until
	vm.init_worker_fn = init_worker_vm
	vm.destroy_worker_fn = destroy_vm_state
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
	vm.list_pool = make([dynamic]^heap.List, 0, 64)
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

destroy_vm_state :: proc(vm: ^VM) {
	if len(vm.spawned_futures) > 0 {
		if vm.release_future_fn != nil {
			for fptr in vm.spawned_futures {
				vm.release_future_fn(fptr, true)
			}
		}
		delete(vm.spawned_futures)
		vm.spawned_futures = {}
	}
	destroy_vm_io(vm)
	if !vm.keep_alive_after_halt {
		delete(vm.captured_stdout)
		vm.captured_stdout = {}
	}
	if len(vm.comptime_abort_reason) > 0 {
		delete(vm.comptime_abort_reason)
		vm.comptime_abort_reason = ""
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
	for l in vm.list_pool {
		free(l)
	}
	delete(vm.list_pool)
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
	vm.list_pool = {}
	vm.symbols = {}
	vm.heap.slots = {}
	vm.heap.free_ids = {}
	vm.heap.live_count = 0
	vm.temp_roots = {}
	vm.memory = {}
	vm.stack = {}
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

@(private = "file", optimization_mode = "none")
exec_comptime_protected :: proc(vm: ^VM, allocator: mem.Allocator) {
	jmp_env: libc.jmp_buf
	prev_jmp := vm.comptime_jmp_buf
	vm.comptime_jmp_buf = &jmp_env
	defer vm.comptime_jmp_buf = prev_jmp
	if libc.setjmp(&jmp_env) == 0 {
		exec_vm_until(vm, 0, len(vm.program), allocator)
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

	if vm.comptime_mode {
		exec_comptime_protected(vm, allocator)
	} else {
		exec_vm_until(vm, 0, len(vm.program), allocator)
	}
	if !vm.comptime_aborted {
		dispatch_pending_vm_signals(vm, allocator)
	}
}

// ============================================================================
// `@test` Discovery & Isolated Execution
// ============================================================================

contains_case_insensitive :: proc(haystack: string, needle: string, alloc: mem.Allocator) -> bool {
	if len(needle) == 0 {
		return true
	}
	h_low := strings.to_lower(haystack, alloc)
	n_low := strings.to_lower(needle, alloc)
	return strings.contains(h_low, n_low)
}

discover_tests_in_methods :: proc(
	methods: map[string]int,
	suite_label: string,
	filter: string,
	alloc: mem.Allocator,
) -> []DiscoveredTest {
	keys := make([dynamic]string, 0, alloc)
	for k in methods {
		if strings.has_prefix(k, "test$") {
			append(&keys, k)
		}
	}
	slice.sort(keys[:])

	out := make([dynamic]DiscoveredTest, 0, len(keys), alloc)
	for k in keys {
		rest := k[5:] // strip "test$"
		sep := strings.index_byte(rest, '$')
		display_name := rest[sep + 1:] if sep >= 0 else rest
		if len(filter) > 0 {
			full_label := fmt.aprintf("%s :: %s", suite_label, display_name, allocator = alloc)
			if !contains_case_insensitive(full_label, filter, alloc) {
				continue
			}
		}
		append(&out, DiscoveredTest{
			label_key = k,
			name      = display_name,
			pc        = methods[k],
		})
	}
	return out[:]
}

run_single_discovered_test :: proc(
	bytecode: ^[dynamic]^inst.Instruction,
	methods: map[string]int,
	consts: []heap.ConstEntry,
	tc: DiscoveredTest,
	alloc: mem.Allocator,
) -> TestCaseOutcome {
	t0 := time.tick_now()

	test_arena := utils.make_arena()
	test_alloc := virtual.arena_allocator(test_arena)
	defer utils.destroy_arena(test_arena)

	state := VM {
		program               = bytecode,
		methods               = methods,
		const_pool            = consts,
		capture_stdout        = true,
		keep_alive_after_halt = true,
		test_mode             = true,
	}

	init_vm_core(&state)

	defer {
		signal_reset_all_for_vm(&state)
		state.keep_alive_after_halt = false
		destroy_vm_state(&state)
	}

	// 1. Run module/object/top-level initialization, stopping before `@main` if present
	stop_init_pc, has_entry_main := methods["__entry_main"]
	init_end := stop_init_pc if has_entry_main else len(state.program)
	exec_vm_until(&state, 0, init_end, test_alloc)

	if state.test_failed {
		flush_all_vm_outputs(&state)
		elapsed := i64(time.duration_nanoseconds(time.tick_since(t0)))
		return TestCaseOutcome {
			name         = tc.name,
			passed       = false,
			failure_msg  = fmt.aprintf("(top-level init) %s", state.test_failure_msg, allocator = alloc),
			captured_out = strings.clone(string(state.captured_stdout[:]), alloc),
			elapsed_ns   = elapsed,
		}
	}

	// 2. Invoke `@test` target PC in a dedicated call frame
	target_depth := len(state.frames)
	sentinel_pc := len(state.program)
	push_call_frame(&state, sentinel_pc)
	state.pc = tc.pc
	exec_vm_until(&state, target_depth, sentinel_pc, test_alloc)
	dispatch_pending_vm_signals(&state, test_alloc)

	if len(state.frames) > target_depth {
		state.locals_top = state.frames[target_depth].locals_base
		resize(&state.frames, target_depth)
	}
	clear(&state.hoc_stack)
	state.sp = 0
	state.gc_inhibit = 0
	flush_all_vm_outputs(&state)

	elapsed := i64(time.duration_nanoseconds(time.tick_since(t0)))
	fail_out := strings.clone(state.test_failure_msg, alloc) if len(state.test_failure_msg) > 0 else ""
	return TestCaseOutcome {
		name         = tc.name,
		passed       = !state.test_failed,
		failure_msg  = fail_out,
		captured_out = strings.clone(string(state.captured_stdout[:]), alloc),
		elapsed_ns   = elapsed,
	}
}

// ============================================================================
// Persistent Interactive REPL VM Session (`stock repl`)
// ============================================================================

ReplVmSession :: struct {
	state:         VM,
	program:       [dynamic]^inst.Instruction,
	consts:        [dynamic]heap.ConstEntry,
	methods:       map[string]int,
	saved_globals: map[string]types.Data,
	initialized:   bool,
}

init_repl_vm_session :: proc(sess: ^ReplVmSession, program_args: []string = nil, capture_stdout: bool = false) {
	sess^ = ReplVmSession {
		program       = make([dynamic]^inst.Instruction, 0, 256),
		consts        = make([dynamic]heap.ConstEntry, 0, 64),
		methods       = make(map[string]int),
		saved_globals = make(map[string]types.Data),
		initialized   = true,
	}
	sess.state = VM {
		program               = &sess.program,
		methods               = sess.methods,
		const_pool            = nil,
		program_args          = program_args,
		capture_stdout        = capture_stdout,
		keep_alive_after_halt = true,
		test_mode             = true,
	}
	init_vm_core(&sess.state)
}

destroy_repl_vm_session :: proc(sess: ^ReplVmSession) {
	if !sess.initialized {
		return
	}
	signal_reset_all_for_vm(&sess.state)
	sess.state.keep_alive_after_halt = false
	destroy_vm_state(&sess.state)
	delete(sess.program)
	delete(sess.consts)
	delete(sess.methods)
	delete(sess.saved_globals)
	sess^ = {}
}

format_repl_display_value :: proc(vm: ^VM, val: types.Data, alloc: mem.Allocator) -> string {
	if _, short_tag, payload, has_payload, is_adt := unbox_adt_full(val); is_adt {
		if !has_payload {
			return short_tag
		}
		return fmt.aprintf("%s(%s)", short_tag, format_repl_display_value(vm, payload, alloc), allocator = alloc)
	}
	if val.kind == string {
		v := val.value.(string)
		b := strings.builder_make(alloc)
		strings.write_byte(&b, '"')
		for i := 0; i < len(v); i += 1 {
			ch := v[i]
			switch ch {
			case '\\': strings.write_string(&b, "\\\\")
			case '"':  strings.write_string(&b, "\\\"")
			case '\n': strings.write_string(&b, "\\n")
			case '\r': strings.write_string(&b, "\\r")
			case '\t': strings.write_string(&b, "\\t")
			case:      strings.write_byte(&b, ch)
			}
		}
		strings.write_byte(&b, '"')
		return strings.to_string(b)
	}
	if val.kind == rune {
		return fmt.aprintf("'%r'", val.value.(rune), allocator = alloc)
	}
	return format_data(vm, val, alloc)
}

ensure_repl_global_slot :: proc(vm: ^VM, key: string, val: types.Data) {
	slot, ok := vm.symbols[key]
	if !ok {
		slot = vm.next_slot
		vm.symbols[key] = slot
		vm.next_slot += 1
	}
	for len(vm.memory) <= slot {
		append(&vm.memory, types.Data{})
	}
	vm.memory[slot] = val
}

run_repl_vm_turn :: proc(
	sess: ^ReplVmSession,
	turn_bc: []^inst.Instruction,
	turn_methods: map[string]int,
	turn_consts: []heap.ConstEntry,
	turn_fn_label: string,
	result_global_key: string,
	arena: mem.Allocator,
) -> (
	formatted_val: string,
	runtime_err: string,
	captured_out: string,
	ok: bool,
) {
	base_pc := len(sess.program)
	base_const := len(sess.consts)

	// 1. Append relocated constant-pool entries
	for ce in turn_consts {
		reloc_ce := ce
		if len(ce.elems) > 0 {
			nelems := make([]int, len(ce.elems), arena)
			for el, i in ce.elems {
				nelems[i] = el + base_const
			}
			reloc_ce.elems = nelems
		}
		if len(ce.fields) > 0 {
			nfields := make([]heap.ConstField, len(ce.fields), arena)
			for cf, i in ce.fields {
				nfields[i] = heap.ConstField{name = cf.name, const_idx = cf.const_idx + base_const}
			}
			reloc_ce.fields = nfields
		}
		if ce.kind == .Closure && ce.func_pc >= 0 {
			reloc_ce.func_pc = ce.func_pc + i64(base_pc)
		}
		append(&sess.consts, reloc_ce)
	}

	// 2. Append relocated instructions (preserving earlier turns' PCs so live closures stay valid)
	for orig_inst in turn_bc {
		ri := new(inst.Instruction, arena)
		ri.opcode = orig_inst.opcode
		ri.operand = orig_inst.operand
		if op_val, has_op := orig_inst.operand.?; has_op {
			#partial switch orig_inst.opcode {
			case .Jump, .JumpIf, .JumpIfNot, .Call, .MakeClosure:
				ri.operand = types.data(utils.to_int(op_val.value) + i64(base_pc), nil)
			case .PushConst:
				ri.operand = types.data(utils.to_int(op_val.value) + i64(base_const), nil)
			}
		}
		append(&sess.program, ri)
	}

	// 3. Merge method table (updating redefined functions/methods to their latest PC)
	for k, pc in turn_methods {
		sess.methods[strings.clone(k, arena)] = pc + base_pc
	}

	// 4. Refresh decoded bytecode & constant cache tables
	vm := &sess.state
	vm.methods = sess.methods
	vm.const_pool = sess.consts[:]
	delete(vm.decoded)
	vm.decoded = nil
	old_cc := vm.const_cache
	old_cd := vm.const_cached
	old_ca := vm.const_cacheable
	if len(vm.const_pool) > 0 {
		vm.const_cache = make([]types.Data, len(vm.const_pool))
		vm.const_cached = make([]bool, len(vm.const_pool))
		vm.const_cacheable = make([]u8, len(vm.const_pool))
		copy(vm.const_cache, old_cc)
		copy(vm.const_cached, old_cd)
		copy(vm.const_cacheable, old_ca)
	} else {
		vm.const_cache = nil
		vm.const_cached = nil
		vm.const_cacheable = nil
	}
	delete(old_cc)
	delete(old_cd)
	delete(old_ca)
	decode_program(vm)

	if vm.capture_stdout {
		clear(&vm.captured_stdout)
	}
	vm.test_failed = false
	vm.test_failure_msg = ""

	// Pin all saved globals across `__start_main` so any GC cycle triggered while initializing
	// newly declared singleton objects cannot sweep live values from prior REPL turns.
	for k, gval in sess.saved_globals {
		ensure_repl_global_slot(vm, k, gval)
		append(&vm.temp_roots, gval)
	}
	if result_global_key != "" {
		if _, exists := vm.symbols[result_global_key]; !exists {
			ensure_repl_global_slot(vm, result_global_key, types.data(nil, nil))
		}
	}

	init_start := base_pc
	if sm_pc, has_sm := turn_methods["__start_main"]; has_sm {
		init_start = sm_pc + base_pc
	}
	init_end := len(sess.program)
	if em_pc, has_em := turn_methods["__entry_main"]; has_em {
		init_end = em_pc + base_pc
	}

	target_depth := len(vm.frames)
	vm.pc = init_start
	exec_vm_until(vm, target_depth - 1, init_end, arena)

	// Restore pre-existing globals that `__start_main` re-initialized (e.g. mutated singleton `object`s)
	for k, gval in sess.saved_globals {
		ensure_repl_global_slot(vm, k, gval)
	}
	clear(&vm.temp_roots)

	// Run this turn's isolated wrapper proc if present
	if !vm.test_failed && turn_fn_label != "" {
		top_key := fmt.aprintf("top$%s", turn_fn_label, allocator = arena)
		turn_pc, has_fn := sess.methods[top_key]
		if !has_fn {
			turn_pc, has_fn = sess.methods[turn_fn_label]
		}
		if has_fn {
			call_depth := len(vm.frames)
			sentinel_pc := len(sess.program)
			push_call_frame(vm, sentinel_pc)
			vm.pc = turn_pc
			exec_vm_until(vm, call_depth, sentinel_pc, arena)
			dispatch_pending_vm_signals(vm, arena)
			if len(vm.frames) > call_depth {
				vm.locals_top = vm.frames[call_depth].locals_base
				resize(&vm.frames, call_depth)
			}
		}
	}

	if len(vm.frames) > 1 {
		vm.locals_top = vm.frames[1].locals_base
		resize(&vm.frames, 1)
	}
	clear(&vm.hoc_stack)
	vm.sp = 0
	vm.gc_inhibit = 0
	flush_all_vm_outputs(vm)

	if vm.capture_stdout && len(vm.captured_stdout) > 0 {
		captured_out = strings.clone(string(vm.captured_stdout[:]), arena)
		clear(&vm.captured_stdout)
	}

	if vm.test_failed {
		// Roll back any partial global mutations from the failed turn
		for k, gval in sess.saved_globals {
			ensure_repl_global_slot(vm, k, gval)
		}
		return "", strings.clone(vm.test_failure_msg, arena), captured_out, false
	}

	// Snapshot all live globals for subsequent turns
	for k, slot in vm.symbols {
		if slot >= 0 && slot < len(vm.memory) {
			sess.saved_globals[strings.clone(k, arena)] = vm.memory[slot]
		}
	}

	if result_global_key != "" {
		if slot, has_slot := vm.symbols[result_global_key]; has_slot && slot >= 0 && slot < len(vm.memory) {
			formatted_val = format_repl_display_value(vm, vm.memory[slot], arena)
		}
	}
	return formatted_val, "", captured_out, true
}
