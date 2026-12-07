package vm

import "base:builtin"
import "core:mem"
import "core:strings"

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
			if vm.sp < len(vm.stack) {
				vm.stack[vm.sp] = di.val_op
			} else {
				append(&vm.stack, di.val_op)
			}
			vm.sp += 1
			vm.pc += 1
			continue

		case .PushConst:
			idx := int(di.int_op)
			if idx >= 0 && idx < len(vm.const_cached) && vm.const_cached[idx] {
				val := vm.const_cache[idx]
				if vm.sp < len(vm.stack) {
					vm.stack[vm.sp] = val
				} else {
					append(&vm.stack, val)
				}
				vm.sp += 1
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
				val := vm.stack[vm.sp - 1]
				if vm.sp < len(vm.stack) {
					vm.stack[vm.sp] = val
				} else {
					append(&vm.stack, val)
				}
				vm.sp += 1
				vm.pc += 1
				continue
			}

		case .LoadLocal:
			slot := int(di.int_op)
			frame := &vm.frames[len(vm.frames) - 1]
			if slot >= 0 && slot < len(frame.slots) {
				val := frame.slots[slot]
				if vm.sp < len(vm.stack) {
					vm.stack[vm.sp] = val
				} else {
					append(&vm.stack, val)
				}
				vm.sp += 1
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
				val := frame.env.captures[idx]
				if vm.sp < len(vm.stack) {
					vm.stack[vm.sp] = val
				} else {
					append(&vm.stack, val)
				}
				vm.sp += 1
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
				val := vm.memory[slot]
				if vm.sp < len(vm.stack) {
					vm.stack[vm.sp] = val
				} else {
					append(&vm.stack, val)
				}
				vm.sp += 1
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
			if vm.sp >= 1 && di.has_sharp_tag {
				target := vm.stack[vm.sp - 1]
				if target.kind == types.ref {
					if v, is_v := heap_at(vm, i64(target.value.(types.ref))).(^heap.Variant); is_v {
						vm.stack[vm.sp - 1] = types.Data{kind = bool, value = v.tag == di.str_op}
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
			val := types.Data{kind = types.ref, value = types.ref(id)}
			if vm.sp < len(vm.stack) {
				vm.stack[vm.sp] = val
			} else {
				append(&vm.stack, val)
			}
			vm.sp += 1
			vm.pc += 1
			continue

		case .MakeVariant:
			if vm.sp >= 1 && vm.stack[vm.sp - 1].kind == i64 {
				arity := int(vm.stack[vm.sp - 1].value.(i64))
				if arity >= 0 && vm.sp >= arity + 1 {
					vm.sp -= 1
					if arity == 0 && di.str_op == "Option#None" {
						val := alloc_none_variant(vm)
						if vm.sp < len(vm.stack) {
							vm.stack[vm.sp] = val
						} else {
							append(&vm.stack, val)
						}
						vm.sp += 1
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
					val := types.Data{kind = types.ref, value = types.ref(id)}
					if vm.sp < len(vm.stack) {
						vm.stack[vm.sp] = val
					} else {
						append(&vm.stack, val)
					}
					vm.sp += 1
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
