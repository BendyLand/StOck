package vm

import "base:builtin"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

import "../heap"
import "../ops"
import "../types"
import "../utils"

// ============================================================================
// Pre-Decoded Contiguous Bytecode & Inline Fast-Path Interpreter Loop
// ============================================================================

DecodedInst :: struct {
	op:            ops.OpCode,
	has_sharp_tag: bool,
	arity:         i32,
	sym_slot:      i32,
	int_op:        i64,
	str_op:        string,
	val_op:        types.Data,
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

decode_program :: proc(vm: ^VM) {
	if vm.program == nil || len(vm.program) == 0 {
		vm.decoded = nil
		return
	}
	n := len(vm.program)
	dec := make([]DecodedInst, n)
	for i in 0 ..< n {
		instr := vm.program[i]
		di := DecodedInst {
			op       = instr.opcode,
			sym_slot = -1,
		}
		if op_data, has_op := instr.operand.?; has_op {
			di.val_op = op_data
			#partial switch instr.opcode {
			case .LoadLocal, .StoreLocal, .Jump, .JumpIf, .JumpIfNot, .Call,
			     .PushConst, .LoadUpvalue, .MakeClosure, .CallValue,
			     .GetVariantField, .MatchTuple, .MatchListMinLen, .MatchListExact:
				di.int_op = utils.to_int(op_data.value)
				di.arity = i32(di.int_op)
			case .InvokeMethod:
				spec := utils.to_string(op_data.value)
				mname, ar, ok_ar := parse_invoke_spec(spec)
				if ok_ar {
					di.str_op = mname
					di.arity = i32(ar)
				}
			case .GetMember, .GetField, .SetField, .Load, .MakeStruct, .MakeVariant, .MatchTag, .IsType, .CopyStruct:
				di.str_op = utils.to_string(op_data.value)
				if instr.opcode == .MatchTag {
					di.has_sharp_tag = strings.index_byte(di.str_op, '#') >= 0
				}
			}
		}
		dec[i] = di
	}
	vm.decoded = dec
}

exec_vm_until :: proc(
	vm: ^VM,
	min_frame_depth: int,
	stop_pc: int,
	allocator: mem.Allocator,
) {
	decoded := vm.decoded
	comptime := vm.comptime_mode
	profiling := vm.profile_vm

	for len(vm.frames) > min_frame_depth && vm.pc < stop_pc {
		if len(vm.frames) > vm.max_call_depth || vm.sp > vm.max_operand_depth {
			if check_stack_limits(vm, allocator) {
				return
			}
		}
		if vm.gc_inhibit == 0 && vm.heap.live_count >= vm.gc_threshold {
			collect_garbage(vm)
		}
		if comptime {
			vm.executed_steps += 1
			if vm.executed_steps > vm.effective_step_limit {
				vm.comptime_aborted = true
				return
			}
		}

		di := &decoded[vm.pc]
		if profiling {
			vm.op_counts[u8(di.op)] += 1
		}

		#partial switch di.op {
		case .Push:
			push(vm, di.val_op)
			vm.pc += 1
			continue

		case .PushConst:
			idx := int(di.int_op)
			if idx >= 0 && idx < len(vm.const_cached) && vm.const_cached[idx] {
				push(vm, vm.const_cache[idx])
				vm.pc += 1
				continue
			}

		case .Pop:
			if vm.sp > 0 {
				vm.sp -= 1
				vm.pc += 1
				continue
			}

		case .Dup:
			if vm.sp >= 1 {
				push(vm, vm.stack[vm.sp - 1])
				vm.pc += 1
				continue
			}

		case .LoadLocal:
			slot := int(di.int_op)
			frame := &vm.frames[len(vm.frames) - 1]
			if slot >= 0 && slot < len(frame.slots) {
				push(vm, frame.slots[slot])
				vm.pc += 1
				continue
			}

		case .StoreLocal:
			slot := int(di.int_op)
			if slot >= 0 && vm.sp > 0 {
				vm.sp -= 1
				val := vm.stack[vm.sp]
				frame := &vm.frames[len(vm.frames) - 1]
				for len(frame.slots) <= slot {
					append(&frame.slots, types.Data{})
				}
				frame.slots[slot] = val
				vm.pc += 1
				continue
			}

		case .LoadUpvalue:
			idx := int(di.int_op)
			frame := &vm.frames[len(vm.frames) - 1]
			if frame.env != nil && idx >= 0 && idx < len(frame.env.captures) {
				push(vm, frame.env.captures[idx])
				vm.pc += 1
				continue
			}

		case .Load:
			slot := int(di.sym_slot)
			if slot < 0 {
				if found_slot, ok := vm.symbols[di.str_op]; ok {
					slot = found_slot
					di.sym_slot = i32(found_slot)
				}
			}
			if slot >= 0 && slot < len(vm.memory) {
				push(vm, vm.memory[slot])
				vm.pc += 1
				continue
			}

		case .Jump:
			vm.pc = int(di.int_op)
			continue

		case .JumpIf:
			if vm.sp > 0 {
				top := vm.stack[vm.sp - 1]
				if top.kind == bool {
					vm.sp -= 1
					if top.value.(bool) {
						vm.pc = int(di.int_op)
					} else {
						vm.pc += 1
					}
					continue
				}
			}

		case .JumpIfNot:
			if vm.sp > 0 {
				top := vm.stack[vm.sp - 1]
				if top.kind == bool {
					vm.sp -= 1
					if !top.value.(bool) {
						vm.pc = int(di.int_op)
					} else {
						vm.pc += 1
					}
					continue
				}
			}

		case .Call:
			append(&vm.frames, CallFrame{
				return_pc = vm.pc + 1,
				ret_sp    = -1,
				slots     = acquire_frame_slots(vm),
			})
			vm.pc = int(di.int_op)
			continue

		case .CallClosure:
			if vm.sp >= 1 && vm.stack[vm.sp - 1].kind == types.ref {
				ref := i64(vm.stack[vm.sp - 1].value.(types.ref))
				if closure, is_cl := heap_at(vm, ref).(^heap.Closure); is_cl && closure != nil {
					vm.sp -= 1
					append(&vm.frames, CallFrame{
						return_pc = vm.pc + 1,
						ret_sp    = -1,
						slots     = acquire_frame_slots(vm),
						env       = closure,
						env_ref   = ref,
					})
					vm.pc = int(closure.func_pc)
					continue
				}
			}

		case .MarkFrameBase:
			vm.frames[len(vm.frames) - 1].ret_sp = vm.sp
			vm.pc += 1
			continue

		case .Return:
			if len(vm.frames) <= 1 {
				return
			}
			frame := builtin.pop(&vm.frames)
			if frame.ret_sp >= 0 && vm.sp > frame.ret_sp + 1 {
				ret_val := vm.stack[vm.sp - 1]
				vm.stack[frame.ret_sp] = ret_val
				vm.sp = frame.ret_sp + 1
			}
			release_frame_slots(vm, frame.slots)
			vm.pc = frame.return_pc
			continue

		case .Add:
			if vm.sp >= 2 {
				lhs := vm.stack[vm.sp - 2]
				rhs := vm.stack[vm.sp - 1]
				if lhs.kind == i64 && rhs.kind == i64 {
					vm.stack[vm.sp - 2] = types.Data{kind = i64, value = lhs.value.(i64) + rhs.value.(i64)}
					vm.sp -= 1
					vm.pc += 1
					continue
				}
			}

		case .Sub:
			if vm.sp >= 2 {
				lhs := vm.stack[vm.sp - 2]
				rhs := vm.stack[vm.sp - 1]
				if lhs.kind == i64 && rhs.kind == i64 {
					vm.stack[vm.sp - 2] = types.Data{kind = i64, value = lhs.value.(i64) - rhs.value.(i64)}
					vm.sp -= 1
					vm.pc += 1
					continue
				}
			}

		case .Mult:
			if vm.sp >= 2 {
				lhs := vm.stack[vm.sp - 2]
				rhs := vm.stack[vm.sp - 1]
				if lhs.kind == i64 && rhs.kind == i64 {
					vm.stack[vm.sp - 2] = types.Data{kind = i64, value = lhs.value.(i64) * rhs.value.(i64)}
					vm.sp -= 1
					vm.pc += 1
					continue
				}
			}

		case .Lt, .Le, .Gt, .Ge, .Eq, .Neq:
			if vm.sp >= 2 {
				lhs := vm.stack[vm.sp - 2]
				rhs := vm.stack[vm.sp - 1]
				if lhs.kind == i64 && rhs.kind == i64 {
					a := lhs.value.(i64)
					b := rhs.value.(i64)
					res := false
					#partial switch di.op {
					case .Lt:  res = a < b
					case .Le:  res = a <= b
					case .Gt:  res = a > b
					case .Ge:  res = a >= b
					case .Eq:  res = a == b
					case .Neq: res = a != b
					}
					vm.stack[vm.sp - 2] = types.Data{kind = bool, value = res}
					vm.sp -= 1
					vm.pc += 1
					continue
				}
				if (di.op == .Eq || di.op == .Neq) && lhs.kind == string && rhs.kind == string {
					eq := lhs.value.(string) == rhs.value.(string)
					vm.stack[vm.sp - 2] = types.Data{kind = bool, value = eq if di.op == .Eq else !eq}
					vm.sp -= 1
					vm.pc += 1
					continue
				}
			}

		case .Not:
			if vm.sp >= 1 && vm.stack[vm.sp - 1].kind == bool {
				vm.stack[vm.sp - 1].value = !vm.stack[vm.sp - 1].value.(bool)
				vm.pc += 1
				continue
			}

		case .MatchTag:
			if vm.sp >= 1 {
				target := vm.stack[vm.sp - 1]
				if target.kind == types.ref {
					if v, is_v := heap_at(vm, i64(target.value.(types.ref))).(^heap.Variant); is_v {
						vm.stack[vm.sp - 1] = types.Data{kind = bool, value = match_variant_tag(v.tag, di.str_op, di.has_sharp_tag)}
						vm.pc += 1
						continue
					}
				}
			}

		case .GetVariantField:
			if vm.sp >= 1 {
				target := vm.stack[vm.sp - 1]
				if target.kind == types.ref {
					if v, is_v := heap_at(vm, i64(target.value.(types.ref))).(^heap.Variant); is_v {
						idx := int(di.int_op)
						if idx >= 0 && idx < len(v.fields) {
							vm.stack[vm.sp - 1] = v.fields[idx]
							vm.pc += 1
							continue
						}
					}
				}
			}

		case .MakeStruct:
			s := new(heap.Struct)
			s.type_name = di.str_op
			s.fields = make(map[string]types.Data, 8)
			id := alloc_heap_obj(vm, s)
			push(vm, types.Data{kind = types.ref, value = types.ref(id)})
			vm.pc += 1
			continue

		case .MakeVariant:
			if vm.sp >= 1 && vm.stack[vm.sp - 1].kind == i64 {
				arity := int(vm.stack[vm.sp - 1].value.(i64))
				if arity >= 0 && vm.sp >= arity + 1 {
					vm.sp -= 1
					if arity == 0 && di.str_op == "Option#None" {
						push(vm, alloc_none_variant(vm))
						vm.pc += 1
						continue
					}
					v := new(heap.Variant)
					v.tag = di.str_op
					if arity > 0 {
						v.fields = make([dynamic]types.Data, arity)
						base := vm.sp - arity
						for k in 0 ..< arity {
							v.fields[k] = vm.stack[base + k]
						}
						vm.sp = base
					}
					id := alloc_heap_obj(vm, v)
					push(vm, types.Data{kind = types.ref, value = types.ref(id)})
					vm.pc += 1
					continue
				}
			}

		case .SetField:
			if vm.sp >= 3 {
				val := vm.stack[vm.sp - 1]
				key_d := vm.stack[vm.sp - 2]
				ref_d := vm.stack[vm.sp - 3]
				if key_d.kind == string && ref_d.kind == types.ref {
					if st, is_st := heap_at(vm, i64(ref_d.value.(types.ref))).(^heap.Struct); is_st {
						if val.kind == types.ref do st.has_refs = true
						st.fields[key_d.value.(string)] = val
						vm.sp -= 3
						vm.pc += 1
						continue
					}
				}
			}

		case .GetIndex:
			if vm.sp >= 2 {
				idx_d := vm.stack[vm.sp - 1]
				tgt_d := vm.stack[vm.sp - 2]
				if idx_d.kind == i64 && tgt_d.kind == types.ref {
					idx := int(idx_d.value.(i64))
					obj := heap_at(vm, i64(tgt_d.value.(types.ref)))
					if lst, is_l := obj.(^heap.List); is_l && idx >= 0 && idx < len(lst) {
						vm.stack[vm.sp - 2] = lst[idx]
						vm.sp -= 1
						vm.pc += 1
						continue
					}
				}
			}

		case .GetMember:
			if vm.sp >= 1 {
				receiver := vm.stack[vm.sp - 1]
				if receiver.kind == types.ref {
					if st, is_st := heap_at(vm, i64(receiver.value.(types.ref))).(^heap.Struct); is_st {
						if fval, has_f := st.fields[di.str_op]; has_f {
							vm.stack[vm.sp - 1] = fval
							vm.pc += 1
							continue
						}
					}
				}
				vm.sp -= 1
				jumped := handle_get_member(vm, receiver, di.str_op, allocator)
				if vm.comptime_aborted || vm.test_failed {
					return
				}
				if !jumped {
					vm.pc += 1
				}
				continue
			}

		case .InvokeMethod:
			ar := int(di.arity)
			if di.str_op != "" && vm.sp >= ar + 1 {
				inv_mark := gc_mark_root_point(vm)
				gc_push_roots(vm, vm.stack[vm.sp - 1 - ar : vm.sp])
				jumped := handle_invoke_method(vm, di.str_op, ar, allocator)
				gc_restore_roots(vm, inv_mark)
				if vm.comptime_aborted || vm.test_failed {
					return
				}
				if !jumped {
					vm.pc += 1
				}
				continue
			}
		}

		// Fallback to full `step_vm` for remaining opcodes / slow paths
		// Undo double-counting when profiling is enabled
		if profiling {
			vm.op_counts[u8(di.op)] -= 1
		}
		if step_vm_body(vm, allocator) {
			return
		}
		if vm.comptime_aborted || vm.test_failed {
			return
		}
	}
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
						matched = match_variant_tag(x.tag, expected, strings.index_byte(expected, '#') >= 0)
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
					upd_args := [3]types.Data{types.data(types.ref(ref), nil), key_or_idx, value}
					if _, ok_upd := invoke_pc_sync(vm, pc_addr, nil, 0, upd_args[:], allocator); !ok_upd {
						return true
					}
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

