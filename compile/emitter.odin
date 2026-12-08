package compile

import "core:fmt"

import "../heap"
import inst "../instructions"
import "../ops"
import "../types"

BytecodeEmitter :: struct {
	code:   [dynamic]^inst.LabeledInstruction,
	consts: [dynamic]heap.ConstEntry,
}

make_sub_emitter :: proc(c: ^StCompiler) -> ^BytecodeEmitter {
	em := new(BytecodeEmitter, c.arena)
	em.code = make([dynamic]^inst.LabeledInstruction, 0, c.arena)
	return em
}

append_emitter_to_code_defs :: proc(c: ^StCompiler, sub: ^BytecodeEmitter) {
	for item in sub.code {
		append(&c.code_defs, item)
	}
}

drain_pending_lambdas_to_defs :: proc(c: ^StCompiler, emitted_so_far: ^int) {
	if len(c.pending_lambdas) <= emitted_so_far^ {
		return
	}
	def_em := make_sub_emitter(c)
	saved := c.emitter
	c.emitter = def_em
	for emitted_so_far^ < len(c.pending_lambdas) {
		idx := emitted_so_far^
		emitted_so_far^ += 1
		emit_deferred_lambda(c, c.pending_lambdas[idx])
	}
	c.emitter = saved
	append_emitter_to_code_defs(c, def_em)
}

st_emit :: proc(c: ^StCompiler, opcode: ops.OpCode, operand: Maybe(types.Data)) {
	instr := inst.instruction(opcode, operand, c.arena)
	append(&c.emitter.code, instr)
}

st_emit_label :: proc(c: ^StCompiler, label: string) {
	append(&c.emitter.code, inst.str_to_labeled_inst(label, c.arena))
}

st_emit_jump :: proc(c: ^StCompiler, opcode: ops.OpCode, label: string) {
	st_emit(c, opcode, types.data(label, c.arena))
}

st_new_label :: proc(c: ^StCompiler) -> string {
	lbl := fmt.aprintf("L%d", c.label_counter, allocator = c.arena)
	c.label_counter += 1
	return lbl
}

st_new_lambda_label :: proc(c: ^StCompiler) -> string {
	lbl := fmt.aprintf("__lambda_%d", c.lambda_counter, allocator = c.arena)
	c.lambda_counter += 1
	return lbl
}
