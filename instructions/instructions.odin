package instructions

import "core:fmt"
import "core:mem"
import "core:os"

import "../heap"
import "../ops"
import "../types"

Instruction :: struct {
	opcode:   ops.OpCode,
	operand:  Maybe(types.Data),
	src_file: string,
	src_line: int,
}

LabeledInstruction :: union {
	^Instruction,
	string,
}

instruction :: proc(
	code: ops.OpCode,
	val: Maybe(types.Data),
	arena: mem.Allocator,
	src_file: string = "",
	src_line: int = 0,
) -> ^LabeledInstruction {
	res := new(LabeledInstruction, arena)
	inst := new(Instruction, arena)
	inst.opcode = code
	inst.operand = val
	inst.src_file = src_file
	inst.src_line = src_line
	res^ = inst
	return res
}

str_to_labeled_inst :: proc(text: string, arena: mem.Allocator) -> ^LabeledInstruction {
	res := new(LabeledInstruction, arena)
	res^ = text
	return res
}

print_instruction :: proc(instruction: Instruction) {
	data := instruction.operand
	switch x in data {
	case nil:
		fmt.printfln("\t%v", instruction.opcode)
	case types.Data:
		fmt.printfln("\t%v (%v)", instruction.opcode, x.value)
	}
}

show_instructions :: proc(instrs: ^[dynamic]^Instruction) {
	for instr in instrs {
		if instr != nil {
			print_instruction(instr^)
		}
	}
}

resolve_labels :: proc(instructions: []^LabeledInstruction, arena: mem.Allocator) -> ^[dynamic]^Instruction {
	resolved, label_map := resolve_labels_with_map(instructions, arena)
	delete(label_map)
	return resolved
}

resolve_labels_with_map :: proc(
	instructions: []^LabeledInstruction,
	arena: mem.Allocator,
	consts: []heap.ConstEntry = nil,
) -> (^[dynamic]^Instruction, map[string]int) {
	resolved, label_map, pc_to_closure_lbl, ok := resolve_labels_checked(instructions, arena, consts)
	delete(pc_to_closure_lbl)
	if !ok {
		os.exit(1)
	}
	return resolved, label_map
}

resolve_labels_checked :: proc(
	instructions: []^LabeledInstruction,
	arena: mem.Allocator,
	consts: []heap.ConstEntry = nil,
	quiet_missing: bool = false,
) -> (^[dynamic]^Instruction, map[string]int, map[int]string, bool) {
	label_map := map[string]int{}
	pc_to_closure_lbl := map[int]string{}
	resolved := new([dynamic]^Instruction, arena)
	resolved^ = make([dynamic]^Instruction, 0, len(instructions), arena)

	// 1. First pass: record label positions
	for i in 0 ..< len(instructions) {
		switch t in instructions[i] {
		case string:
			label_map[t] = len(resolved)
		case ^Instruction:
			append(resolved, t)
		}
	}

	// 2. Second pass: patch label operands (without mutating shared Instruction operand strings on retry)
	for i in 0 ..< len(resolved) {
		instr := resolved[i]
		if instr.operand != nil && instr.operand.?.kind == string {
			label_name := instr.operand.?.value.(string)
			#partial switch instr.opcode {
			case .Jump, .JumpIf, .JumpIfNot, .Call, .MakeClosure:
				if val, ok := label_map[label_name]; ok {
					patched := new(Instruction, arena)
					patched.opcode = instr.opcode
					patched.operand = types.data(i64(val), nil)
					patched.src_file = instr.src_file
					patched.src_line = instr.src_line
					resolved[i] = patched
					if instr.opcode == .MakeClosure {
						pc_to_closure_lbl[val] = label_name
					}
				} else {
					if !quiet_missing {
						fmt.eprintfln("Unknown label: %s", label_name)
					}
					return resolved, label_map, pc_to_closure_lbl, false
				}
			}
		}
	}

	// 3. Patch closure PCs inside constant pool entries
	for &ce in consts {
		if ce.kind == .Closure {
			if val, ok := label_map[ce.str_name]; ok {
				ce.func_pc = i64(val)
				pc_to_closure_lbl[val] = ce.str_name
			} else {
				if !quiet_missing {
					fmt.eprintfln("Unknown closure label in constant pool: %s", ce.str_name)
				}
				return resolved, label_map, pc_to_closure_lbl, false
			}
		}
	}

	return resolved, label_map, pc_to_closure_lbl, true
}
