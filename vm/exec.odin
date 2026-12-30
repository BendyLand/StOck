package vm

import "base:builtin"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"

import "../heap"
import "../ops"
import "../types"
import "../utils"

// ============================================================================
// Pre-Decoded Contiguous Bytecode & Inline Fast-Path Interpreter Loop
// ============================================================================

is_cmp_opcode :: #force_inline proc(op: ops.OpCode) -> bool {
	#partial switch op {
	case .Lt, .Le, .Gt, .Ge, .Eq, .Neq:
		return true
	}
	return false
}

eval_i64_cmp :: #force_inline proc(a, b: i64, op: ops.OpCode) -> bool {
	#partial switch op {
	case .Lt:  return a < b
	case .Le:  return a <= b
	case .Gt:  return a > b
	case .Ge:  return a >= b
	case .Eq:  return a == b
	case .Neq: return a != b
	}
	return false
}

eval_match_tag_fast :: #force_inline proc(vm: ^VM, target: types.Data, expected: string, has_sharp: bool) -> (matched: bool, ok: bool) {
	if full_tag, _, _, _, is_u := unbox_adt_full(target); is_u {
		return match_variant_tag(full_tag, expected, has_sharp), true
	}
	if target.kind == types.ref {
		obj := heap_at(vm, i64(target.value.(types.ref)))
		if v, is_v := obj.(^heap.Variant); is_v {
			return match_variant_tag(v.tag, expected, has_sharp), true
		}
		if st, is_st := obj.(^heap.Struct); is_st {
			return st.type_name == expected || short_type_name(st.type_name) == expected, true
		}
	}
	return false, false
}

can_fuse_span :: #force_inline proc(is_target: []bool, start, count: int) -> bool {
	if start + count > len(is_target) {
		return false
	}
	for k in 1 ..< count {
		if is_target[start + k] {
			return false
		}
	}
	return true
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
			dop         = u8(instr.opcode),
			op          = instr.opcode,
			fused_steps = 1,
			sym_slot    = -1,
			aux_slot    = -1,
			cached_slot = -1,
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
			case .GetMember, .SetField:
				if op_data.kind == i64 {
					di.aux_slot = i32(op_data.value.(i64))
				} else {
					di.str_op = utils.to_string(op_data.value)
				}
			case .GetField, .Load, .MakeStruct, .MakeVariant, .MatchTag, .IsType, .CopyStruct:
				di.str_op = utils.to_string(op_data.value)
				if instr.opcode == .MatchTag {
					di.has_sharp_tag = strings.index_byte(di.str_op, '#') >= 0
				}
			}
		}
		dec[i] = di
	}

	// Collect all control-flow & callable entry targets so superinstruction fusion
	// never spans across an interior jump/call/closure target PC.
	is_target := make([]bool, n, context.temp_allocator)
	is_target[0] = true
	for _, pc in vm.methods {
		if pc >= 0 && pc < n {
			is_target[pc] = true
		}
	}
	for ce in vm.const_pool {
		if ce.kind == .Closure && ce.func_pc >= 0 && int(ce.func_pc) < n {
			is_target[int(ce.func_pc)] = true
		}
	}
	for i in 0 ..< n {
		#partial switch dec[i].op {
		case .Jump, .JumpIf, .JumpIfNot, .Call, .MakeClosure:
			t := int(dec[i].int_op)
			if t >= 0 && t < n {
				is_target[t] = true
			}
		}
	}

	// Synthesize superinstructions at basic-block boundaries. Interior `dec[i+1..]`
	// entries remain untouched so any non-fast-path fallback executes 100% faithfully.
	i := 0
	for i < n {
		// 4-instruction fusions
		if can_fuse_span(is_target, i, 4) {
			if dec[i].op == .LoadLocal && dec[i].int_op >= 0 &&
			   dec[i + 1].op == .Push && dec[i + 1].val_op.kind == i64 {
				imm := dec[i + 1].val_op.value.(i64)
				if (dec[i + 2].op == .Add || (dec[i + 2].op == .Sub && imm != min(i64))) &&
				   dec[i + 3].op == .StoreLocal && dec[i + 3].int_op == dec[i].int_op {
					dec[i].dop = SUPER_INC_LOCAL_IMM
					dec[i].aux_imm = imm if dec[i + 2].op == .Add else -imm
					dec[i].fused_steps = 4
					i += 4
					continue
				}
				if is_cmp_opcode(dec[i + 2].op) && dec[i + 3].op == .JumpIfNot {
					dec[i].dop = SUPER_LOCAL_CMP_IMM_JUMPIFNOT
					dec[i].aux_imm = imm
					dec[i].cmp_op = dec[i + 2].op
					dec[i].jump_pc = i32(dec[i + 3].int_op)
					dec[i].fused_steps = 4
					i += 4
					continue
				}
			}
		}

		// 3-instruction fusions
		if can_fuse_span(is_target, i, 3) {
			if dec[i].op == .LoadLocal && dec[i].int_op >= 0 &&
			   dec[i + 1].op == .Push && dec[i + 1].val_op.kind == i64 {
				imm := dec[i + 1].val_op.value.(i64)
				if dec[i + 2].op == .Add || (dec[i + 2].op == .Sub && imm != min(i64)) {
					dec[i].dop = SUPER_LOAD_LOCAL_ADD_IMM
					dec[i].aux_imm = imm if dec[i + 2].op == .Add else -imm
					dec[i].fused_steps = 3
					i += 3
					continue
				}
			}
			if dec[i].op == .Dup && dec[i + 1].op == .MatchTag && dec[i + 2].op == .JumpIfNot {
				dec[i].dop = SUPER_DUP_MATCH_TAG_JUMPIFNOT
				dec[i].str_op = dec[i + 1].str_op
				dec[i].has_sharp_tag = dec[i + 1].has_sharp_tag
				dec[i].jump_pc = i32(dec[i + 2].int_op)
				dec[i].fused_steps = 3
				i += 3
				continue
			}
			if dec[i].op == .Dup &&
			   dec[i + 1].op == .GetVariantField && dec[i + 1].int_op >= 0 &&
			   dec[i + 2].op == .StoreLocal && dec[i + 2].int_op >= 0 {
				dec[i].dop = SUPER_DUP_GET_VARIANT_STORE_LOCAL
				dec[i].int_op = dec[i + 1].int_op
				dec[i].aux_slot = i32(dec[i + 2].int_op)
				dec[i].fused_steps = 3
				i += 3
				continue
			}
		}

		// 2-instruction fusions
		if can_fuse_span(is_target, i, 2) {
			if dec[i].op == .StoreLocal && dec[i].int_op >= 0 && dec[i + 1].op == .MarkFrameBase {
				dec[i].dop = SUPER_STORE_LOCAL_MARK
				dec[i].fused_steps = 2
				i += 2
				continue
			}
			if dec[i].op == .Push && dec[i].val_op.kind == i64 {
				pval := dec[i].val_op.value.(i64)
				if pval == 0 && dec[i + 1].op == .MakeVariant {
					dec[i].dop = SUPER_PUSH_ZERO_MAKE_VARIANT
					dec[i].str_op = dec[i + 1].str_op
					dec[i].fused_steps = 2
					i += 2
					continue
				}
				if pval == 1 && dec[i + 1].op == .MakeVariant {
					dec[i].dop = SUPER_MAKE_VARIANT_1
					dec[i].str_op = dec[i + 1].str_op
					dec[i].fused_steps = 2
					i += 2
					continue
				}
				if pval == 0 && dec[i + 1].op == .MakeClosure {
					dec[i].dop = SUPER_PUSH_ZERO_MAKE_CLOSURE
					dec[i].int_op = dec[i + 1].int_op
					dec[i].fused_steps = 2
					i += 2
					continue
				}
			}
			if dec[i].op == .Push && dec[i + 1].op == .StoreLocal && dec[i + 1].int_op >= 0 {
				dec[i].dop = SUPER_PUSH_STORE_LOCAL
				dec[i].aux_slot = i32(dec[i + 1].int_op)
				dec[i].fused_steps = 2
				i += 2
				continue
			}
			if is_cmp_opcode(dec[i].op) && dec[i + 1].op == .JumpIfNot {
				dec[i].dop = SUPER_CMP_JUMPIFNOT
				dec[i].cmp_op = dec[i].op
				dec[i].jump_pc = i32(dec[i + 1].int_op)
				dec[i].fused_steps = 2
				i += 2
				continue
			}
			if dec[i].op == .MatchTag && dec[i + 1].op == .JumpIfNot {
				dec[i].dop = SUPER_MATCH_TAG_JUMPIFNOT
				dec[i].jump_pc = i32(dec[i + 1].int_op)
				dec[i].fused_steps = 2
				i += 2
				continue
			}
			if dec[i].op == .LoadLocal && dec[i].int_op >= 0 {
				if dec[i + 1].op == .LoadLocal && dec[i + 1].int_op >= 0 {
					dec[i].dop = SUPER_LOAD_LOCAL_2
					dec[i].aux_slot = i32(dec[i + 1].int_op)
					dec[i].fused_steps = 2
					i += 2
					continue
				}
				if dec[i + 1].op == .Push {
					next_needs_push := can_fuse_span(is_target, i + 1, 2) &&
					                   (dec[i + 2].op == .MakeVariant || dec[i + 2].op == .MakeClosure || dec[i + 2].op == .StoreLocal)
					if !next_needs_push {
						dec[i].dop = SUPER_LOAD_LOCAL_PUSH
						dec[i].val_op = dec[i + 1].val_op
						dec[i].fused_steps = 2
						i += 2
						continue
					}
				}
				if dec[i + 1].op == .GetMember {
					dec[i].dop = SUPER_LOAD_LOCAL_GET_MEMBER
					dec[i].str_op = dec[i + 1].str_op
					dec[i].aux_slot = dec[i + 1].aux_slot
					dec[i].fused_steps = 2
					i += 2
					continue
				}
			}
		}

		i += 1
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

	for len(vm.frames) > min_frame_depth && vm.pc < stop_pc && !vm.comptime_aborted {
		if len(vm.frames) > vm.max_call_depth || vm.sp > vm.max_operand_depth {
			if check_stack_limits(vm, allocator) {
				return
			}
		}
		if vm.gc_inhibit == 0 && vm.heap.live_count >= vm.gc_threshold {
			collect_garbage(vm)
		}
		di := &decoded[vm.pc]
		if comptime {
				vm.executed_steps += int(di.fused_steps)
			if vm.executed_steps > vm.effective_step_limit {
				_ = comptime_abort(vm, "comptime step limit exceeded")
				return
			}
		}
		if profiling {
			vm.op_counts[u8(di.op)] += 1
		}

		switch di.dop {
		case u8(ops.OpCode.Push):
			push(vm, di.val_op)
			vm.pc += 1
			continue

		case u8(ops.OpCode.PushConst):
			idx := int(di.int_op)
			if idx >= 0 && idx < len(vm.const_cached) && vm.const_cached[idx] {
				push(vm, vm.const_cache[idx])
				vm.pc += 1
				continue
			}

		case u8(ops.OpCode.Pop):
			if vm.sp > 0 {
				vm.sp -= 1
				vm.pc += 1
				continue
			}

		case u8(ops.OpCode.Dup):
			if vm.sp >= 1 {
				push(vm, vm.stack[vm.sp - 1])
				vm.pc += 1
				continue
			}

		case u8(ops.OpCode.LoadLocal):
			slot := int(di.int_op)
			frame := &vm.frames[len(vm.frames) - 1]
			if slot >= 0 && slot < frame.locals_len {
				push(vm, vm.locals[frame.locals_base + slot])
				vm.pc += 1
				continue
			}

		case u8(ops.OpCode.StoreLocal):
			slot := int(di.int_op)
			if slot >= 0 && vm.sp > 0 {
				vm.sp -= 1
				val := vm.stack[vm.sp]
				frame_store_local(vm, slot, val)
				vm.pc += 1
				continue
			}

		case u8(ops.OpCode.MakeClosure):
			if vm.sp >= 1 && vm.stack[vm.sp - 1].kind == i64 {
				cap_count := int(vm.stack[vm.sp - 1].value.(i64))
				if cap_count == 0 {
					if di.cached_ref > 0 {
						vm.stack[vm.sp - 1] = types.Data{kind = types.ref, value = types.ref(di.cached_ref)}
						vm.pc += 1
						continue
					}
					c := new(heap.Closure)
					c.func_pc = di.int_op
					id := alloc_heap_obj(vm, c)
					di.cached_ref = id
					append(&vm.pinned_refs, id)
					vm.stack[vm.sp - 1] = types.Data{kind = types.ref, value = types.ref(id)}
					vm.pc += 1
					continue
				}
				if cap_count > 0 && vm.sp >= cap_count + 1 {
					vm.sp -= 1
					c := new(heap.Closure)
					c.func_pc = di.int_op
					c.captures = make([dynamic]types.Data, cap_count)
					base := vm.sp - cap_count
					for k in 0 ..< cap_count {
						c.captures[k] = vm.stack[base + k]
					}
					vm.sp = base
					id := alloc_heap_obj(vm, c)
					push(vm, types.Data{kind = types.ref, value = types.ref(id)})
					vm.pc += 1
					continue
				}
			}

		case u8(ops.OpCode.MakeCell):
			if vm.sp >= 1 {
				cell := new(heap.Cell)
				cell.value = vm.stack[vm.sp - 1]
				id := alloc_heap_obj(vm, cell)
				vm.stack[vm.sp - 1] = types.Data{kind = types.ref, value = types.ref(id)}
				vm.pc += 1
				continue
			}

		case u8(ops.OpCode.GetCell):
			if vm.sp >= 1 && vm.stack[vm.sp - 1].kind == types.ref {
				if cell, is_c := heap_at(vm, i64(vm.stack[vm.sp - 1].value.(types.ref))).(^heap.Cell); is_c {
					vm.stack[vm.sp - 1] = cell.value
					vm.pc += 1
					continue
				}
			}

		case u8(ops.OpCode.SetCell):
			if vm.sp >= 2 && vm.stack[vm.sp - 2].kind == types.ref {
				if cell, is_c := heap_at(vm, i64(vm.stack[vm.sp - 2].value.(types.ref))).(^heap.Cell); is_c {
					cell.value = vm.stack[vm.sp - 1]
					vm.sp -= 2
					vm.pc += 1
					continue
				}
			}

		case u8(ops.OpCode.LoadUpvalue):
			idx := int(di.int_op)
			frame := &vm.frames[len(vm.frames) - 1]
			if frame.env != nil && idx >= 0 && idx < len(frame.env.captures) {
				push(vm, frame.env.captures[idx])
				vm.pc += 1
				continue
			}

		case u8(ops.OpCode.Load):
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

		case u8(ops.OpCode.Jump):
			target_pc := int(di.int_op)
			if target_pc <= vm.pc && has_pending_vm_signals(vm) {
				vm.pc = target_pc
				dispatch_pending_vm_signals(vm, allocator)
				continue
			}
			vm.pc = target_pc
			continue

		case u8(ops.OpCode.JumpIf):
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

		case u8(ops.OpCode.JumpIfNot):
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

		case u8(ops.OpCode.Call):
			push_call_frame(vm, vm.pc + 1)
			vm.pc = int(di.int_op)
			continue

		case u8(ops.OpCode.CallClosure):
			if vm.sp >= 1 && vm.stack[vm.sp - 1].kind == types.ref {
				ref := i64(vm.stack[vm.sp - 1].value.(types.ref))
				if closure, is_cl := heap_at(vm, ref).(^heap.Closure); is_cl && closure != nil {
					vm.sp -= 1
					push_call_frame(vm, vm.pc + 1, closure, ref)
					vm.pc = int(closure.func_pc)
					continue
				}
			}

		case u8(ops.OpCode.MarkFrameBase):
			vm.frames[len(vm.frames) - 1].ret_sp = vm.sp
			vm.pc += 1
			continue

		case u8(ops.OpCode.Return):
			if len(vm.frames) <= 1 {
				return
			}
			frame := pop_call_frame(vm)
			if frame.ret_sp >= 0 && vm.sp > frame.ret_sp + 1 {
				ret_val := vm.stack[vm.sp - 1]
				vm.stack[frame.ret_sp] = ret_val
				vm.sp = frame.ret_sp + 1
			}
			if frame.hoc_idx > 0 {
				step_hoc_continuation(vm, frame.hoc_idx, allocator)
				if vm.comptime_aborted || vm.test_failed {
					return
				}
				continue
			}
			vm.pc = frame.return_pc
			continue

		case u8(ops.OpCode.Add):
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

		case u8(ops.OpCode.Sub):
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

		case u8(ops.OpCode.Mult):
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

		case u8(ops.OpCode.Lt), u8(ops.OpCode.Le), u8(ops.OpCode.Gt), u8(ops.OpCode.Ge), u8(ops.OpCode.Eq), u8(ops.OpCode.Neq):
			if vm.sp >= 2 {
				lhs := vm.stack[vm.sp - 2]
				rhs := vm.stack[vm.sp - 1]
				if lhs.kind == i64 && rhs.kind == i64 {
					res := eval_i64_cmp(lhs.value.(i64), rhs.value.(i64), di.op)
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

		case u8(ops.OpCode.Not):
			if vm.sp >= 1 && vm.stack[vm.sp - 1].kind == bool {
				vm.stack[vm.sp - 1].value = !vm.stack[vm.sp - 1].value.(bool)
				vm.pc += 1
				continue
			}

		case u8(ops.OpCode.MatchTag):
			if vm.sp >= 1 {
				if matched, ok := eval_match_tag_fast(vm, vm.stack[vm.sp - 1], di.str_op, di.has_sharp_tag); ok {
					vm.stack[vm.sp - 1] = types.Data{kind = bool, value = matched}
					vm.pc += 1
					continue
				}
			}

		case u8(ops.OpCode.GetVariantField):
			if vm.sp >= 1 {
				target := vm.stack[vm.sp - 1]
				if _, _, payload, has_p, is_u := unbox_adt_full(target); is_u {
					if has_p && di.int_op == 0 {
						vm.stack[vm.sp - 1] = payload
						vm.pc += 1
						continue
					}
				}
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

		case u8(ops.OpCode.MakeStruct):
			s := alloc_struct_raw(vm, di.str_op)
			id := alloc_heap_obj(vm, s)
			push(vm, types.Data{kind = types.ref, value = types.ref(id)})
			vm.pc += 1
			continue

		case u8(ops.OpCode.MakeVariant):
			if vm.sp >= 1 && vm.stack[vm.sp - 1].kind == i64 {
				arity := int(vm.stack[vm.sp - 1].value.(i64))
				if arity >= 0 && vm.sp >= arity + 1 {
					if arity == 0 {
						if di.str_op == "Option#None" {
							vm.stack[vm.sp - 1] = alloc_none_variant(vm)
							vm.pc += 1
							continue
						}
						if di.cached_ref > 0 {
							vm.stack[vm.sp - 1] = types.Data{kind = types.ref, value = types.ref(di.cached_ref)}
							vm.pc += 1
							continue
						}
						v := alloc_variant_raw(vm, di.str_op, 0)
						id := alloc_heap_obj(vm, v)
						di.cached_ref = id
						append(&vm.pinned_refs, id)
						vm.stack[vm.sp - 1] = types.Data{kind = types.ref, value = types.ref(id)}
						vm.pc += 1
						continue
					}
					if arity == 1 {
						if di.str_op == "Option#Some" {
							vm.sp -= 1
							vm.stack[vm.sp - 1] = alloc_some_variant(vm, vm.stack[vm.sp - 1])
							vm.pc += 1
							continue
						}
						if di.str_op == "Result#Ok" {
							vm.sp -= 1
							vm.stack[vm.sp - 1] = alloc_ok_variant(vm, vm.stack[vm.sp - 1])
							vm.pc += 1
							continue
						}
						if di.str_op == "Result#Err" {
							vm.sp -= 1
							vm.stack[vm.sp - 1] = alloc_err_variant(vm, vm.stack[vm.sp - 1])
							vm.pc += 1
							continue
						}
					}
					vm.sp -= 1
					v := alloc_variant_raw(vm, di.str_op, arity)
					base := vm.sp - arity
					for k in 0 ..< arity {
						v.fields[k] = vm.stack[base + k]
					}
					vm.sp = base
					id := alloc_heap_obj(vm, v)
					push(vm, types.Data{kind = types.ref, value = types.ref(id)})
					vm.pc += 1
					continue
				}
			}

		case u8(ops.OpCode.SetField):
			if di.aux_slot >= 0 {
				if vm.sp >= 2 {
					val := vm.stack[vm.sp - 1]
					ref_d := vm.stack[vm.sp - 2]
					if ref_d.kind == types.ref {
						if st, is_st := heap_at(vm, i64(ref_d.value.(types.ref))).(^heap.Struct); is_st {
							slot := int(di.aux_slot)
							if slot < st.count {
								if types.has_heap_ref(val) do st.has_refs = true
								st.inline[slot].val = val
								vm.sp -= 2
								vm.pc += 1
								continue
							}
						}
					}
				}
			} else if vm.sp >= 3 {
				val := vm.stack[vm.sp - 1]
				key_d := vm.stack[vm.sp - 2]
				ref_d := vm.stack[vm.sp - 3]
				if key_d.kind == string && ref_d.kind == types.ref {
					if st, is_st := heap_at(vm, i64(ref_d.value.(types.ref))).(^heap.Struct); is_st {
						if types.has_heap_ref(val) do st.has_refs = true
						heap.struct_set(st, key_d.value.(string), val)
						vm.sp -= 3
						vm.pc += 1
						continue
					}
				}
			}

		case u8(ops.OpCode.GetIndex):
			if vm.sp >= 2 {
				idx_d := vm.stack[vm.sp - 1]
				tgt_d := vm.stack[vm.sp - 2]
				if idx_d.kind == i64 && tgt_d.kind == types.ref {
					idx := int(idx_d.value.(i64))
					obj := heap_at(vm, i64(tgt_d.value.(types.ref)))
					if lst, is_l := obj.(^heap.List); is_l && idx >= 0 && idx < len(lst.elems) {
						vm.stack[vm.sp - 2] = lst.elems[idx]
						vm.sp -= 1
						vm.pc += 1
						continue
					}
				}
			}

		case u8(ops.OpCode.GetMember):
			if vm.sp >= 1 {
				receiver := vm.stack[vm.sp - 1]
				if di.aux_slot >= 0 {
					if receiver.kind == types.ref {
						if st, is_st := heap_at(vm, i64(receiver.value.(types.ref))).(^heap.Struct); is_st {
							slot := int(di.aux_slot)
							vm.stack[vm.sp - 1] = st.inline[slot].val if slot < st.count else types.Data{}
							vm.pc += 1
							continue
						}
					}
				} else {
					if receiver.kind == types.ref {
						obj := heap_at(vm, i64(receiver.value.(types.ref)))
						if st, is_st := obj.(^heap.Struct); is_st {
							cslot := int(di.cached_slot)
							if cslot >= 0 && cslot < st.count && st.type_name == di.cached_type &&
							   len(st.inline[cslot].name) == len(di.str_op) && st.inline[cslot].name == di.str_op {
								vm.stack[vm.sp - 1] = st.inline[cslot].val
								vm.pc += 1
								continue
							}
							if fval, found_slot, has_f := heap.struct_get_with_slot(st, di.str_op); has_f {
								if found_slot >= 0 {
									di.cached_type = st.type_name
									di.cached_slot = i32(found_slot)
								}
								vm.stack[vm.sp - 1] = fval
								vm.pc += 1
								continue
							}
						} else if lst, is_l := obj.(^heap.List); is_l {
							switch di.str_op {
							case "head":
								if len(lst.elems) > 0 {
									vm.stack[vm.sp - 1] = lst.elems[0]
									vm.pc += 1
									continue
								}
							case "tail":
								if len(lst.elems) > 0 {
									vm.stack[vm.sp - 1] = list_slice_view(vm, lst, 1, len(lst.elems))
									vm.pc += 1
									continue
								}
							case "length", "size":
								vm.stack[vm.sp - 1] = types.data(i64(len(lst.elems)), nil)
								vm.pc += 1
								continue
							case "isEmpty":
								vm.stack[vm.sp - 1] = types.data(len(lst.elems) == 0, nil)
								vm.pc += 1
								continue
							case "nonEmpty":
								vm.stack[vm.sp - 1] = types.data(len(lst.elems) > 0, nil)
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
			}

		case u8(ops.OpCode.InvokeMethod):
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

		// ====================================================================
		// Synthesized Superinstructions
		// ====================================================================

		case SUPER_STORE_LOCAL_MARK:
			slot := int(di.int_op)
			if slot >= 0 && vm.sp > 0 {
				vm.sp -= 1
				frame_store_local(vm, slot, vm.stack[vm.sp])
				vm.frames[len(vm.frames) - 1].ret_sp = vm.sp
				vm.pc += 2
				continue
			}

		case SUPER_PUSH_STORE_LOCAL:
			frame_store_local(vm, int(di.aux_slot), di.val_op)
			vm.pc += 2
			continue

		case SUPER_LOAD_LOCAL_2:
			s1 := int(di.int_op)
			s2 := int(di.aux_slot)
			frame := &vm.frames[len(vm.frames) - 1]
			if s1 < frame.locals_len && s2 < frame.locals_len {
				base := frame.locals_base
				push(vm, vm.locals[base + s1])
				push(vm, vm.locals[base + s2])
				vm.pc += 2
				continue
			}

		case SUPER_LOAD_LOCAL_PUSH:
			s1 := int(di.int_op)
			frame := &vm.frames[len(vm.frames) - 1]
			if s1 < frame.locals_len {
				push(vm, vm.locals[frame.locals_base + s1])
				push(vm, di.val_op)
				vm.pc += 2
				continue
			}

		case SUPER_LOAD_LOCAL_GET_MEMBER:
			s1 := int(di.int_op)
			frame := &vm.frames[len(vm.frames) - 1]
			if s1 < frame.locals_len {
				receiver := vm.locals[frame.locals_base + s1]
				if di.aux_slot >= 0 {
					if receiver.kind == types.ref {
						if st, is_st := heap_at(vm, i64(receiver.value.(types.ref))).(^heap.Struct); is_st {
							slot := int(di.aux_slot)
							push(vm, st.inline[slot].val if slot < st.count else types.Data{})
							vm.pc += 2
							continue
						}
					}
				} else {
					if receiver.kind == types.ref {
						obj := heap_at(vm, i64(receiver.value.(types.ref)))
						if st, is_st := obj.(^heap.Struct); is_st {
							cslot := int(di.cached_slot)
							if cslot >= 0 && cslot < st.count && st.type_name == di.cached_type &&
							   len(st.inline[cslot].name) == len(di.str_op) && st.inline[cslot].name == di.str_op {
								push(vm, st.inline[cslot].val)
								vm.pc += 2
								continue
							}
							if fval, found_slot, has_f := heap.struct_get_with_slot(st, di.str_op); has_f {
								if found_slot >= 0 {
									di.cached_type = st.type_name
									di.cached_slot = i32(found_slot)
								}
								push(vm, fval)
								vm.pc += 2
								continue
							}
						} else if lst, is_l := obj.(^heap.List); is_l {
							switch di.str_op {
							case "head":
								if len(lst.elems) > 0 {
									push(vm, lst.elems[0])
									vm.pc += 2
									continue
								}
							case "tail":
								if len(lst.elems) > 0 {
									push(vm, list_slice_view(vm, lst, 1, len(lst.elems)))
									vm.pc += 2
									continue
								}
							case "length", "size":
								push(vm, types.data(i64(len(lst.elems)), nil))
								vm.pc += 2
								continue
							case "isEmpty":
								push(vm, types.data(len(lst.elems) == 0, nil))
								vm.pc += 2
								continue
							case "nonEmpty":
								push(vm, types.data(len(lst.elems) > 0, nil))
								vm.pc += 2
								continue
							}
						}
					}
					vm.pc += 1
					jumped := handle_get_member(vm, receiver, di.str_op, allocator)
					if vm.comptime_aborted || vm.test_failed {
						return
					}
					if !jumped {
						vm.pc += 1
					}
					continue
				}
			}

		case SUPER_INC_LOCAL_IMM:
			slot := int(di.int_op)
			frame := &vm.frames[len(vm.frames) - 1]
			if slot < frame.locals_len {
				idx := frame.locals_base + slot
				cur := vm.locals[idx]
				if cur.kind == i64 {
					vm.locals[idx].value = cur.value.(i64) + di.aux_imm
					vm.pc += 4
					continue
				}
			}

		case SUPER_LOAD_LOCAL_ADD_IMM:
			slot := int(di.int_op)
			frame := &vm.frames[len(vm.frames) - 1]
			if slot < frame.locals_len {
				cur := vm.locals[frame.locals_base + slot]
				if cur.kind == i64 {
					push(vm, types.Data{kind = i64, value = cur.value.(i64) + di.aux_imm})
					vm.pc += 3
					continue
				}
			}

		case SUPER_LOCAL_CMP_IMM_JUMPIFNOT:
			slot := int(di.int_op)
			frame := &vm.frames[len(vm.frames) - 1]
			if slot < frame.locals_len {
				cur := vm.locals[frame.locals_base + slot]
				if cur.kind == i64 {
					if !eval_i64_cmp(cur.value.(i64), di.aux_imm, di.cmp_op) {
						vm.pc = int(di.jump_pc)
					} else {
						vm.pc += 4
					}
					continue
				}
			}

		case SUPER_CMP_JUMPIFNOT:
			if vm.sp >= 2 {
				lhs := vm.stack[vm.sp - 2]
				rhs := vm.stack[vm.sp - 1]
				if lhs.kind == i64 && rhs.kind == i64 {
					vm.sp -= 2
					if !eval_i64_cmp(lhs.value.(i64), rhs.value.(i64), di.cmp_op) {
						vm.pc = int(di.jump_pc)
					} else {
						vm.pc += 2
					}
					continue
				}
				if (di.cmp_op == .Eq || di.cmp_op == .Neq) && lhs.kind == string && rhs.kind == string {
					vm.sp -= 2
					eq := lhs.value.(string) == rhs.value.(string)
					cond := eq if di.cmp_op == .Eq else !eq
					if !cond {
						vm.pc = int(di.jump_pc)
					} else {
						vm.pc += 2
					}
					continue
				}
			}

		case SUPER_MATCH_TAG_JUMPIFNOT:
			if vm.sp >= 1 {
				if matched, ok := eval_match_tag_fast(vm, vm.stack[vm.sp - 1], di.str_op, di.has_sharp_tag); ok {
					vm.sp -= 1
					if !matched {
						vm.pc = int(di.jump_pc)
					} else {
						vm.pc += 2
					}
					continue
				}
			}

		case SUPER_DUP_MATCH_TAG_JUMPIFNOT:
			if vm.sp >= 1 {
				if matched, ok := eval_match_tag_fast(vm, vm.stack[vm.sp - 1], di.str_op, di.has_sharp_tag); ok {
					if !matched {
						vm.pc = int(di.jump_pc)
					} else {
						vm.pc += 3
					}
					continue
				}
			}

		case SUPER_DUP_GET_VARIANT_STORE_LOCAL:
			if vm.sp >= 1 {
				target := vm.stack[vm.sp - 1]
				if _, _, payload, has_p, is_u := unbox_adt_full(target); is_u {
					if has_p && di.int_op == 0 {
						frame_store_local(vm, int(di.aux_slot), payload)
						vm.pc += 3
						continue
					}
				} else if target.kind == types.ref {
					if v, is_v := heap_at(vm, i64(target.value.(types.ref))).(^heap.Variant); is_v {
						idx := int(di.int_op)
						if idx >= 0 && idx < len(v.fields) {
							frame_store_local(vm, int(di.aux_slot), v.fields[idx])
							vm.pc += 3
							continue
						}
					}
				}
			}

		case SUPER_PUSH_ZERO_MAKE_VARIANT:
			if di.str_op == "Option#None" {
				push(vm, alloc_none_variant(vm))
				vm.pc += 2
				continue
			}
			if di.cached_ref > 0 {
				push(vm, types.Data{kind = types.ref, value = types.ref(di.cached_ref)})
				vm.pc += 2
				continue
			}
			v := alloc_variant_raw(vm, di.str_op, 0)
			id := alloc_heap_obj(vm, v)
			di.cached_ref = id
			append(&vm.pinned_refs, id)
			push(vm, types.Data{kind = types.ref, value = types.ref(id)})
			vm.pc += 2
			continue

		case SUPER_MAKE_VARIANT_1:
			if vm.sp >= 1 {
				top := vm.stack[vm.sp - 1]
				if di.str_op == "Option#Some" {
					vm.stack[vm.sp - 1] = alloc_some_variant(vm, top)
				} else if di.str_op == "Result#Ok" {
					vm.stack[vm.sp - 1] = alloc_ok_variant(vm, top)
				} else if di.str_op == "Result#Err" {
					vm.stack[vm.sp - 1] = alloc_err_variant(vm, top)
				} else {
					v := alloc_variant_raw(vm, di.str_op, 1)
					v.fields[0] = top
					id := alloc_heap_obj(vm, v)
					vm.stack[vm.sp - 1] = types.Data{kind = types.ref, value = types.ref(id)}
				}
				vm.pc += 2
				continue
			}

		case SUPER_PUSH_ZERO_MAKE_CLOSURE:
			if di.cached_ref > 0 {
				push(vm, types.Data{kind = types.ref, value = types.ref(di.cached_ref)})
				vm.pc += 2
				continue
			}
			c := new(heap.Closure)
			c.func_pc = di.int_op
			id := alloc_heap_obj(vm, c)
			di.cached_ref = id
			append(&vm.pinned_refs, id)
			push(vm, types.Data{kind = types.ref, value = types.ref(id)})
			vm.pc += 2
			continue
		}

		// Fallback to full `step_vm` for remaining opcodes / slow paths
		if comptime && di.fused_steps > 1 {
			vm.executed_steps -= int(di.fused_steps) - 1
		}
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
			pop_value(vm, allocator)
		case .Dup:
			assert_msg(vm.sp >= 1, "Dup on empty stack", vm, allocator)
			val := vm.stack[vm.sp - 1]
			push(vm, val)
		case .Swap:
			assert_msg(vm.sp >= 2, "Swap requires 2 stack items", vm, allocator)
			a := pop_value(vm, allocator)
			b := pop_value(vm, allocator)
			push(vm, a)
			push(vm, b)
		case .Over:
			assert_msg(vm.sp >= 2, "Over requires 2 stack items", vm, allocator)
			val := vm.stack[vm.sp - 2]
			push(vm, val)
		case .Rot:
			assert_msg(vm.sp >= 3, "Rot requires 3 stack items", vm, allocator)
			a := pop_value(vm, allocator)
			b := pop_value(vm, allocator)
			c := pop_value(vm, allocator)
			push(vm, b)
			push(vm, a)
			push(vm, c)
		case .Neg:
			val := pop_value(vm, allocator)
			if val.kind == i64 {
				push(vm, types.data(-utils.to_int(val.value), nil))
			} else if val.kind == f64 {
				push(vm, types.data(-utils.to_float(val.value), nil))
			} else if neg_d, ok_n := try_eval_time_neg_op(vm, val); ok_n {
				push(vm, neg_d)
			} else {
				vm_fatal_error(vm, "Unsupported Neg on type '%v'", val.kind)
			}
		case .Not:
			val := pop_value(vm, allocator)
			b := utils.to_bool(val.value)
			push(vm, types.data(!b, nil))
		case .BitNot:
			val := pop_value(vm, allocator)
			a := i64(utils.to_char(val.value)) if val.kind == rune else utils.to_int(val.value)
			push(vm, types.data(transmute(i64)(~transmute(u64)a), nil))
		case .BitAnd, .BitOr, .BitXor:
			rhs := pop_value(vm, allocator)
			lhs := pop_value(vm, allocator)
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
			rhs := pop_value(vm, allocator)
			lhs := pop_value(vm, allocator)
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
			rhs := pop_value(vm, allocator)
			lhs := pop_value(vm, allocator)
			eq := data_equals(vm, lhs, rhs)
			res := eq if op == .Eq else !eq
			push(vm, types.data(res, nil))
		case .Lt, .Le, .Gt, .Ge:
			rhs := pop_value(vm, allocator)
			lhs := pop_value(vm, allocator)
			is_mixed_num := (lhs.kind == i64 || lhs.kind == f64) && (rhs.kind == i64 || rhs.kind == f64) && lhs.kind != rhs.kind
			is_both_opt := types.is_unboxed_option(lhs.kind) && types.is_unboxed_option(rhs.kind)
			if lhs.kind != rhs.kind && !is_mixed_num && !is_both_opt {
				vm_fatal_error(vm, "Invalid comparison: '%v' (%v) and '%v' (%v)", lhs.value, lhs.kind, rhs.value, rhs.kind)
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
			} else if lhs.kind == types.ref || is_both_opt {
				cmp := compare_data_natural(vm, lhs, rhs, allocator)
				if vm.comptime_aborted || vm.test_failed {
					break
				}
				#partial switch op {
				case .Lt: result = cmp < 0
				case .Le: result = cmp <= 0
				case .Gt: result = cmp > 0
				case .Ge: result = cmp >= 0
				}
			} else {
				vm_fatal_error(vm, "Unsupported relational operation '%v' on type '%v'", op, lhs.kind)
			}
			push(vm, types.data(result, nil))
		case .And:
			b := utils.to_bool(pop_value(vm, allocator).value)
			a := utils.to_bool(pop_value(vm, allocator).value)
			push(vm, types.data(a && b, nil))
		case .Or:
			b := utils.to_bool(pop_value(vm, allocator).value)
			a := utils.to_bool(pop_value(vm, allocator).value)
			push(vm, types.data(a || b, nil))
		case .Add, .Sub, .Mult, .Div, .Mod:
			rhs := pop_value(vm, allocator)
			lhs := pop_value(vm, allocator)
			if (lhs.kind == types.ref || rhs.kind == types.ref) && lhs.kind != string && rhs.kind != string {
				if t_res, ok_t := try_eval_time_binary_op(vm, lhs, rhs, op, allocator); ok_t {
					if vm.comptime_aborted || vm.test_failed {
						return true
					}
					push(vm, t_res)
					break
				}
			}
			res, ok := handle_values(lhs, rhs, op, allocator, vm.comptime_mode)
			if !ok {
				is_div_zero := (op == .Div || op == .Mod) && (lhs.kind == i64 || lhs.kind == rune) && (rhs.kind == i64 || rhs.kind == rune) && (i64(utils.to_char(rhs.value)) if rhs.kind == rune else utils.to_int(rhs.value)) == 0
				emsg := "integer division by zero" if is_div_zero else fmt.aprintf("Type mismatch in '%v' between %v and %v", op, lhs.kind, rhs.kind, allocator = allocator)
				if comptime_abort(vm, emsg) {
					return true
				}
				if vm.test_mode {
					record_user_assertion_failure(vm, emsg, allocator)
					return true
				}
				assert_msg(false, emsg, vm, allocator)
				return true
			}
			push(vm, res)
		case .Sqrt:
			val := pop_value(vm, allocator)
			f := utils.to_float(val.value)
			push(vm, types.data(math.sqrt_f64(f), nil))
		case .PopPrint:
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			val := pop_value(vm, allocator)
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
			val := pop_value(vm, allocator)
			s := format_data(vm, val, allocator)
			out_write_string(vm, &vm.out_streams[0], s)
			out_write_string(vm, &vm.out_streams[0], "\n")
		case .PrintRaw:
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			val := pop_value(vm, allocator)
			s := format_data(vm, val, allocator)
			out_write_string(vm, &vm.out_streams[0], s)
		case .Assert:
			val := pop_value(vm, allocator)
			msg_str := "Assert failed; no custom message included at call site."
			if op_data, has_op := instr.operand.?; has_op {
				if op_data.kind == i64 && utils.to_int(op_data.value) == 1 {
					dyn_msg := pop_value(vm, allocator)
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
			cond := utils.to_bool(pop_value(vm, allocator).value)
			if cond {
				vm.pc = int(offset)
				return false
			}
		case .JumpIfNot:
			offset := utils.to_int(instr.operand.?.value)
			cond := utils.to_bool(pop_value(vm, allocator).value)
			if !cond {
				vm.pc = int(offset)
				return false
			}
		case .Call:
			operand := instr.operand.?
			addr := utils.to_int(operand.value)
			push_call_frame(vm, vm.pc + 1)
			vm.pc = int(addr)
			return false
		case .CallClosure:
			closure_val := pop_value(vm, allocator)
			ref, ok := utils.to_ref(closure_val.value)
			assert_msg(ok, "CallClosure target is not a heap reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "CallClosure invalid heap reference", vm, allocator)
			closure, is_closure := obj.(^heap.Closure)
			assert_msg(is_closure && closure != nil, "CallClosure target is not a closure", vm, allocator)
			push_call_frame(vm, vm.pc + 1, closure, ref)
			vm.pc = int(closure.func_pc)
			return false
		case .MarkFrameBase:
			vm.frames[len(vm.frames) - 1].ret_sp = vm.sp
		case .Return:
			if len(vm.frames) <= 1 {
				return true
			}
			frame := pop_call_frame(vm)
			if frame.ret_sp >= 0 && vm.sp > frame.ret_sp + 1 {
				ret_val := pop_value(vm, allocator)
				vm.sp = frame.ret_sp
				push(vm, ret_val)
			}
			if frame.hoc_idx > 0 {
				step_hoc_continuation(vm, frame.hoc_idx, allocator)
				return vm.comptime_aborted || vm.test_failed
			}
			vm.pc = frame.return_pc
			return false
		case .Store:
			name := pop_value(vm, allocator)
			val := pop_value(vm, allocator)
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
			val := pop_value(vm, allocator)
			frame_store_local(vm, slot, val)
		case .LoadLocal:
			assert_msg(instr.operand != nil, "LoadLocal with nil operand", vm, allocator)
			slot := int(utils.to_int(instr.operand.?.value))
			frame := &vm.frames[len(vm.frames) - 1]
			assert_msg(slot >= 0 && slot < frame.locals_len, "LoadLocal out of bounds", vm, allocator)
			push(vm, vm.locals[frame.locals_base + slot])
		case .MakeClosure:
			assert_msg(instr.operand != nil, "MakeClosure with nil operand", vm, allocator)
			addr := utils.to_int(instr.operand.?.value)
			cap_count := int(utils.to_int(pop_value(vm, allocator).value))
			c := new(heap.Closure)
			c.func_pc = addr
			if cap_count > 0 {
				c.captures = make([dynamic]types.Data, cap_count)
				for i := cap_count - 1; i >= 0; i -= 1 {
					c.captures[i] = pop_value(vm, allocator)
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
			val := pop_value(vm, allocator)
			cell := new(heap.Cell)
			cell.value = val
			id := alloc_heap_obj(vm, cell)
			push(vm, types.data(types.ref(id), nil))
		case .GetCell:
			ref, ok := utils.to_ref(pop_value(vm, allocator).value)
			assert_msg(ok, "GetCell expects heap reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "GetCell invalid heap reference", vm, allocator)
			cell := obj.(^heap.Cell)
			push(vm, cell.value)
		case .SetCell:
			val := pop_value(vm, allocator)
			ref, ok := utils.to_ref(pop_value(vm, allocator).value)
			assert_msg(ok, "SetCell expects heap reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "SetCell invalid heap reference", vm, allocator)
			cell := obj.(^heap.Cell)
			cell.value = val
		case .MakeArray:
			count := int(utils.to_int(pop_value(vm, allocator).value))
			elems := new(heap.Array)
			elems^ = make(heap.Array, count)
			for i := count - 1; i >= 0; i -= 1 {
				elems[i] = pop_value(vm, allocator)
			}
			id := alloc_heap_obj(vm, elems)
			push(vm, types.data(types.ref(id), nil))
		case .NewArray:
			default_val := pop_value(vm, allocator)
			count := int(utils.to_int(pop_value(vm, allocator).value))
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
			s := alloc_struct_raw(vm, type_name)
			id := alloc_heap_obj(vm, s)
			push(vm, types.data(types.ref(id), nil))
		case .MakeVariant:
			assert_msg(instr.operand != nil, "MakeVariant requires tag operand", vm, allocator)
			tag := utils.to_string(instr.operand.?.value)
			arity := int(utils.to_int(pop_value(vm, allocator).value))
			if arity == 0 && tag == "Option#None" {
				push(vm, alloc_none_variant(vm))
			} else if arity == 1 && tag == "Option#Some" {
				push(vm, alloc_some_variant(vm, pop_value(vm, allocator)))
			} else if arity == 1 && tag == "Result#Ok" {
				push(vm, alloc_ok_variant(vm, pop_value(vm, allocator)))
			} else if arity == 1 && tag == "Result#Err" {
				push(vm, alloc_err_variant(vm, pop_value(vm, allocator)))
			} else {
				v := alloc_variant_raw(vm, tag, arity)
				for i := arity - 1; i >= 0; i -= 1 {
					v.fields[i] = pop_value(vm, allocator)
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
				vals[i] = pop_value(vm, allocator)
			}
			rec := pop_value(vm, allocator)
			ref, ok := utils.to_ref(rec.value)
			assert_msg(ok, "copy receiver is not a heap struct", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "copy invalid heap reference", vm, allocator)
			old_s, is_s := obj.(^heap.Struct)
			assert_msg(is_s, "copy receiver is not a case class struct", vm, allocator)

			new_s := alloc_struct_raw(vm, old_s.type_name)
			new_s.has_refs = old_s.has_refs
			new_s.count = old_s.count
			for i in 0 ..< old_s.count {
				new_s.inline[i] = old_s.inline[i]
			}
			if len(old_s.overflow) > 0 {
				new_s.overflow = make(map[string]types.Data, len(old_s.overflow))
				for k, fv in old_s.overflow {
					new_s.overflow[k] = fv
				}
			}
			if is_pos {
				fcsv_data, has_csv := heap.struct_get(old_s, "$fields")
				assert_msg(has_csv, "positional copy requires case class", vm, allocator)
				fnames := strings.split(utils.to_string(fcsv_data.value), ",", allocator)
				for i in 0 ..< pos_count {
					if i < len(fnames) && fnames[i] != "" {
						if types.has_heap_ref(vals[i]) do new_s.has_refs = true
						heap.struct_set(new_s, fnames[i], vals[i])
					}
				}
			} else {
				for fname, idx in names {
					if fname != "" {
						if types.has_heap_ref(vals[idx]) do new_s.has_refs = true
						heap.struct_set(new_s, fname, vals[idx])
					}
				}
			}
			id := alloc_heap_obj(vm, new_s)
			push(vm, types.data(types.ref(id), nil))
		case .MatchTag:
			assert_msg(instr.operand != nil, "MatchTag requires tag operand", vm, allocator)
			expected := utils.to_string(instr.operand.?.value)
			target := pop_value(vm, allocator)
			matched := false
			if full_tag, _, _, _, is_u := unbox_adt_full(target); is_u {
				matched = match_variant_tag(full_tag, expected, strings.index_byte(expected, '#') >= 0)
			} else if target.kind == types.ref {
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
			target := pop_value(vm, allocator)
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
			target := pop_value(vm, allocator)
			matched := false
			if target.kind == types.ref {
				ref := i64(target.value.(types.ref))
				if obj, exists := heap_lookup(vm, ref); exists {
					if lst, is_lst := obj.(^heap.List); is_lst {
						matched = len(lst.elems) >= min_len
					}
				}
			}
			push(vm, types.data(matched, nil))
		case .MatchListExact:
			assert_msg(instr.operand != nil, "MatchListExact requires len operand", vm, allocator)
			exact_len := int(utils.to_int(instr.operand.?.value))
			target := pop_value(vm, allocator)
			matched := false
			if target.kind == types.ref {
				ref := i64(target.value.(types.ref))
				if obj, exists := heap_lookup(vm, ref); exists {
					if lst, is_lst := obj.(^heap.List); is_lst {
						matched = len(lst.elems) == exact_len
					}
				}
			}
			push(vm, types.data(matched, nil))
		case .IsType:
			assert_msg(instr.operand != nil, "IsType requires type name operand", vm, allocator)
			expected := utils.to_string(instr.operand.?.value)
			target := pop_value(vm, allocator)
			push(vm, types.data(check_runtime_type(vm, target, expected, allocator), nil))
		case .GetVariantField:
			assert_msg(instr.operand != nil, "GetVariantField requires index operand", vm, allocator)
			idx := int(utils.to_int(instr.operand.?.value))
			target := pop_value(vm, allocator)
			if _, _, payload, has_p, is_u := unbox_adt_full(target); is_u {
				assert_msg(has_p && idx == 0, "GetVariantField out of bounds", vm, allocator)
				push(vm, payload)
			} else {
				assert_msg(target.kind == types.ref, "GetVariantField expects heap reference", vm, allocator)
				ref := i64(target.value.(types.ref))
				obj, exists := heap_lookup(vm, ref)
				assert_msg(exists, "GetVariantField invalid heap reference", vm, allocator)
				#partial switch x in obj {
				case ^heap.Variant:
					assert_msg(idx >= 0 && idx < len(x.fields), "GetVariantField out of bounds", vm, allocator)
					push(vm, x.fields[idx])
				case ^heap.Struct:
					fcsv, has_csv := heap.struct_get(x, "$fields")
					assert_msg(has_csv, "GetVariantField on non-case struct", vm, allocator)
					fnames := strings.split(utils.to_string(fcsv.value), ",", allocator)
					assert_msg(idx >= 0 && idx < len(fnames), "Case class field index out of bounds", vm, allocator)
					fv, _ := heap.struct_get(x, fnames[idx])
					push(vm, fv)
				case:
					assert_msg(false, "GetVariantField expects variant or case struct", vm, allocator)
				}
			}
		case .MakeList:
			count := int(utils.to_int(pop_value(vm, allocator).value))
			lst := alloc_list_uninit(vm, count)
			for i := count - 1; i >= 0; i -= 1 {
				lst.elems[i] = pop_value(vm, allocator)
			}
			id := alloc_heap_obj(vm, lst)
			push(vm, types.data(types.ref(id), nil))
		case .ListCons:
			tail_data := pop_value(vm, allocator)
			head_data := pop_value(vm, allocator)
			ref, ok := utils.to_ref(tail_data.value)
			assert_msg(ok, "ListCons tail is not a list reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "ListCons invalid tail reference", vm, allocator)
			tail_lst := obj.(^heap.List)
			push(vm, list_cons_data(vm, head_data, tail_lst))
		case .ListReverse:
			ref, ok := utils.to_ref(pop_value(vm, allocator).value)
			assert_msg(ok, "ListReverse expects list reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "ListReverse invalid reference", vm, allocator)
			lst := obj.(^heap.List)
			n := len(lst.elems)
			rev := alloc_list_uninit(vm, n)
			for i in 0 ..< n {
				rev.elems[i] = lst.elems[n - 1 - i]
			}
			id := alloc_heap_obj(vm, rev)
			push(vm, types.data(types.ref(id), nil))
		case .GetField:
			head := pop_value(vm, allocator).value
			ref, ok := utils.to_ref(pop_value(vm, allocator).value)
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
				val, has_k := heap.struct_get(x, key)
				push(vm, val if has_k else types.data(nil, nil))
			case ^heap.Array:
				index := utils.to_int(head)
				if index < 0 || index >= i64(len(x)) {
					emsg := fmt.aprintf("Array index out of bounds: %d", index, allocator = allocator)
					if comptime_abort(vm, emsg) do return true
					vm_fatal_error(vm, "%s", emsg)
				}
				push(vm, x[index])
			case ^heap.List:
				index := utils.to_int(head)
				if index < 0 || index >= i64(len(x.elems)) {
					emsg := fmt.aprintf("List index out of bounds: %d", index, allocator = allocator)
					if comptime_abort(vm, emsg) do return true
					vm_fatal_error(vm, "%s", emsg)
				}
				push(vm, x.elems[index])
			case:
				if comptime_abort(vm, "Invalid field access") do return true
				vm_fatal_error(vm, "Invalid field access")
			}
		case .SetField:
			value := pop_value(vm, allocator)
			if op_d, has_op := instr.operand.?; has_op && op_d.kind == i64 {
				slot := int(op_d.value.(i64))
				ref, ok := utils.to_ref(pop_value(vm, allocator).value)
				assert_msg(ok, "SetField target is not a heap reference", vm, allocator)
				obj, exists := heap_lookup(vm, ref)
				assert_msg(exists, "SetField invalid heap reference", vm, allocator)
				st, is_st := obj.(^heap.Struct)
				assert_msg(is_st && slot >= 0 && slot < st.count, "SetField static slot out of bounds", vm, allocator)
				if types.has_heap_ref(value) do st.has_refs = true
				st.inline[slot].val = value
			} else {
				key_data := pop_value(vm, allocator)
				ref, ok := utils.to_ref(pop_value(vm, allocator).value)
				assert_msg(ok, "SetField target is not a heap reference", vm, allocator)
				obj, exists := heap_lookup(vm, ref)
				if !exists {
					vm_fatal_error(vm, "Invalid heap reference: %d", ref)
				}
				#partial switch x in obj {
				case ^heap.Map:
					assert_msg(x.is_mutable, "Cannot mutate immutable Map", vm, allocator)
					k := types.Data{kind = string, value = utils.to_string(key_data.value)}
					_, _ = map_put_internal(vm, x, k, value)
				case ^heap.Struct:
					key := utils.to_string(key_data.value)
					if types.has_heap_ref(value) do x.has_refs = true
					heap.struct_set(x, key, value)
				case ^heap.Array:
					index := utils.to_int(key_data.value)
					if index < 0 || index >= i64(len(x)) {
						vm_fatal_error(vm, "Array index out of bounds: %d", index)
					}
					x[index] = value
				case:
					vm_fatal_error(vm, "Object at %d does not support SetField", ref)
				}
			}
		case .GetMember:
			assert_msg(instr.operand != nil, "GetMember requires operand", vm, allocator)
			receiver := pop_value(vm, allocator)
			if instr.operand.?.kind == i64 {
				slot := int(instr.operand.?.value.(i64))
				ref, ok := utils.to_ref(receiver.value)
				assert_msg(ok, "GetMember target is not a heap reference", vm, allocator)
				obj, exists := heap_lookup(vm, ref)
				assert_msg(exists, "GetMember invalid heap reference", vm, allocator)
				st, is_st := obj.(^heap.Struct)
				assert_msg(is_st, "GetMember static slot expects struct", vm, allocator)
				push(vm, st.inline[slot].val if (slot >= 0 && slot < st.count) else types.Data{})
			} else {
				member := utils.to_string(instr.operand.?.value)
				jumped := handle_get_member(vm, receiver, member, allocator)
				if vm.comptime_aborted || vm.test_failed {
					return true
				}
				if jumped {
					return false
				}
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
			index := int(utils.to_int(pop_value(vm, allocator).value))
			target := pop_value(vm, allocator)
			if target.kind == string {
				s := utils.to_string(target.value)
				if index < 0 || index >= len(s) {
					emsg := fmt.aprintf("String index out of bounds: %d", index, allocator = allocator)
					if comptime_abort(vm, emsg) do return true
					vm_fatal_error(vm, "%s", emsg)
				}
				push(vm, types.data(rune(s[index]), nil))
			} else {
				ref, ok := utils.to_ref(target.value)
				if !ok && comptime_abort(vm, "GetIndex target is not indexable") do return true
				assert_msg(ok, "GetIndex target is not indexable", vm, allocator)
				obj, exists := heap_lookup(vm, ref)
				if !exists && comptime_abort(vm, "GetIndex invalid heap reference") do return true
				assert_msg(exists, "GetIndex invalid heap reference", vm, allocator)
				#partial switch x in obj {
				case ^heap.Array:
					if index < 0 || index >= len(x) {
						emsg := fmt.aprintf("Array index out of bounds: %d", index, allocator = allocator)
						if comptime_abort(vm, emsg) do return true
						vm_fatal_error(vm, "%s", emsg)
					}
					push(vm, x[index])
				case ^heap.List:
					if index < 0 || index >= len(x.elems) {
						emsg := fmt.aprintf("List index out of bounds: %d", index, allocator = allocator)
						if comptime_abort(vm, emsg) do return true
						vm_fatal_error(vm, "%s", emsg)
					}
					push(vm, x.elems[index])
				case ^heap.Bytes:
					if index < 0 || index >= len(x) {
						emsg := fmt.aprintf("Bytes index out of bounds: %d", index, allocator = allocator)
						if comptime_abort(vm, emsg) do return true
						vm_fatal_error(vm, "%s", emsg)
					}
					push(vm, types.data(i64(x[index]), nil))
				case ^heap.ArrayBuffer:
					if index < 0 || index >= len(x.elems) {
						emsg := fmt.aprintf("ArrayBuffer index out of bounds: %d", index, allocator = allocator)
						if comptime_abort(vm, emsg) do return true
						vm_fatal_error(vm, "%s", emsg)
					}
					push(vm, x.elems[index])
				case ^heap.Deque:
					if index < 0 || index >= x.count {
						emsg := fmt.aprintf("Deque index out of bounds: %d", index, allocator = allocator)
						if comptime_abort(vm, emsg) do return true
						vm_fatal_error(vm, "%s", emsg)
					}
					push(vm, deque_get(x, index))
				case ^heap.Set:
					set_ensure_dense(vm, x)
					if index < 0 || index >= len(x.elems) {
						emsg := fmt.aprintf("Set index out of bounds: %d", index, allocator = allocator)
						if comptime_abort(vm, emsg) do return true
						vm_fatal_error(vm, "%s", emsg)
					}
					push(vm, x.elems[index].elem)
				case ^heap.Map:
					map_ensure_dense(vm, x)
					if index < 0 || index >= len(x.entries) {
						emsg := fmt.aprintf("Map index out of bounds: %d", index, allocator = allocator)
						if comptime_abort(vm, emsg) do return true
						vm_fatal_error(vm, "%s", emsg)
					}
					push(vm, alloc_tuple2(vm, x.entries[index].key, x.entries[index].value))
				case:
					if comptime_abort(vm, "GetIndex unsupported heap object") do return true
					vm_fatal_error(vm, "GetIndex unsupported heap object")
				}
			}
		case .SetIndex:
			value := pop_value(vm, allocator)
			key_or_idx := pop_value(vm, allocator)
			ref, ok := utils.to_ref(pop_value(vm, allocator).value)
			assert_msg(ok, "SetIndex target is not an indexable reference", vm, allocator)
			obj, exists := heap_lookup(vm, ref)
			assert_msg(exists, "SetIndex invalid heap reference", vm, allocator)
			#partial switch x in obj {
			case ^heap.Array:
				index := int(utils.to_int(key_or_idx.value))
				if index < 0 || index >= len(x) {
					vm_fatal_error(vm, "SetIndex array out of bounds: %d", index)
				}
				x[index] = value
			case ^heap.ArrayBuffer:
				index := int(utils.to_int(key_or_idx.value))
				if index < 0 || index >= len(x.elems) {
					vm_fatal_error(vm, "SetIndex ArrayBuffer out of bounds: %d", index)
				}
				x.elems[index] = value
			case ^heap.Deque:
				index := int(utils.to_int(key_or_idx.value))
				if index < 0 || index >= x.count {
					vm_fatal_error(vm, "SetIndex Deque out of bounds: %d", index)
				}
				deque_set(x, index, value)
			case ^heap.Bytes:
				index := int(utils.to_int(key_or_idx.value))
				if index < 0 || index >= len(x) {
					vm_fatal_error(vm, "SetIndex Bytes out of bounds: %d", index)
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
					vm_fatal_error(vm, "Struct %s does not define 'update'", x.type_name)
				}
			case:
				vm_fatal_error(vm, "SetIndex unsupported heap object")
			}
		case .Len:
			target := pop_value(vm, allocator)
			if _, _, _, has_p, is_u := unbox_adt_full(target); is_u {
				push(vm, types.data(i64(1 if has_p else 0), nil))
			} else if target.kind == string {
				s := utils.to_string(target.value)
				push(vm, types.data(i64(len(s)), nil))
			} else if target.kind == types.ref {
				ref := i64(target.value.(types.ref))
				obj, exists := heap_lookup(vm, ref)
				assert_msg(exists, "Len invalid heap reference", vm, allocator)
				#partial switch x in obj {
				case ^heap.Array:
					push(vm, types.data(i64(len(x)), nil))
				case ^heap.List:
					push(vm, types.data(i64(len(x.elems)), nil))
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
					cnt := heap.struct_total_fields(x)
					if _, has_meta := heap.struct_get(x, "$fields"); has_meta {
						cnt -= 1
					}
					push(vm, types.data(i64(cnt), nil))
				case ^heap.Variant:
					push(vm, types.data(i64(len(x.fields)), nil))
				case:
					vm_fatal_error(vm, "Len unsupported on heap object")
				}
			} else {
				vm_fatal_error(vm, "Len unsupported on value")
			}
		case .StrCharAt:
			idx := int(utils.to_int(pop_value(vm, allocator).value))
			s := utils.to_string(pop_value(vm, allocator).value)
			if idx < 0 || idx >= len(s) {
				vm_fatal_error(vm, "StrCharAt index out of bounds: %d (len %d)", idx, len(s))
			}
			push(vm, types.data(rune(s[idx]), nil))
		case .StrSlice:
			end_idx := int(utils.to_int(pop_value(vm, allocator).value))
			start_idx := int(utils.to_int(pop_value(vm, allocator).value))
			s := utils.to_string(pop_value(vm, allocator).value)
			if start_idx < 0 || end_idx < start_idx || end_idx > len(s) {
				vm_fatal_error(vm, "StrSlice bounds error: [%d:%d] (len %d)", start_idx, end_idx, len(s))
			}
			push(vm, types.Data{kind = string, value = s[start_idx:end_idx]})
		case .ToString:
			val := pop_value(vm, allocator)
			s := format_data(vm, val, allocator)
			push(vm, types.Data{kind = string, value = s})
		case .ToInt:
			val := pop_value(vm, allocator)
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
			val := pop_value(vm, allocator)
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
				vm_fatal_error(vm, "Cannot convert %v to float", val.kind)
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
		if b == 0 {
			return false, 0
		}
		if a == min(i64) && b == -1 {
			return true, min(i64)
		}
		result = a / b
	case .Mod:
		if b == 0 {
			return false, 0
		}
		if a == min(i64) && b == -1 {
			return true, 0
		}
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
		if !ok {
			return types.Data{}, false
		}
		res.value = temp
		res.kind = i64
	} else if a.kind == f64 {
		a_float := utils.to_float(a.value)
		b_float := utils.to_float(b.value)
		ok, temp := handle_opcode(a_float, b_float, op)
		if !ok {
			return types.Data{}, false
		}
		res.value = temp
		res.kind = f64
	} else {
		if !quiet {
			fmt.eprintfln("Unsupported operation '%v' on type '%v'", op, a.kind)
		}
		return types.Data{}, false
	}
	return res, true
}

