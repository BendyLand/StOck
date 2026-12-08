package tests

import "core:fmt"
import "core:mem"
import "core:os"
import "core:mem/virtual"

import "../ast"
import "../compile"
import inst "../instructions"
import "../parser"
import "../tokens"
import "../types"
import "../utils"
import "../vm"

run_tests :: proc() {
	arena := utils.make_arena()
	allocator := virtual.arena_allocator(arena)
	defer {
		ast.free_node_positions()
		ast.free_allocated_dyn_arrs()
		compile.free_allocated_dyn_arrs()
		utils.destroy_arena(arena)
	}

	fmt.println("Test 1:")
	test1(allocator)
	fmt.println("\nTest 2:")
	test2(allocator)
	fmt.println("\nTest 3:")
	test3(allocator)
	fmt.println("\nTest 4:")
	test4(allocator)
	fmt.println("\nTest 5:")
	test5(allocator)
	fmt.println("\nTest 6:")
	test6(allocator)
	fmt.println("\nTest 7:")
	test7(allocator)
	fmt.println("\nTest 8:")
	test8(allocator)
	fmt.println("\nTest 9:")
	test9(allocator)
	fmt.println("\nTest 10:")
	test10(allocator)
	fmt.println("\nTest if statement:")
	test_if_stmt(allocator)
	fmt.println("\nTest loops 1:")
	test_loop1(allocator)
	fmt.println("\nTest loops 2:")
	test_loop2(allocator)
	fmt.println("\nTest loops 3:")
	test_loop3(allocator)
	fmt.println("\nTest functions 1:")
	test_func1(allocator)
	fmt.println("\nTest functions 2:")
	test_func2(allocator)
	fmt.println("\nTest functions 3:")
	test_func3(allocator)
	fmt.println("\nTest booleans 1:")
	test_bool1(allocator)
	fmt.println("\nTest booleans 2:")
	test_bool2(allocator)
	fmt.println("\nTest booleans 3:")
	test_bool3(allocator)
	fmt.println("\nTest and:")
	test_and(allocator)
	fmt.println("\nTest or:")
	test_or(allocator)
	fmt.println("\nTest not:")
	test_not(allocator)
	fmt.println("\nTest strings 1:")
	test_str1(allocator)
	fmt.println("\nTest strings 2:")
	test_str2(allocator)
	fmt.println("\nTest strings 3:")
	test_str3(allocator)
	fmt.println("\nTest strings 4:")
	test_str4(allocator)
	fmt.println("\nTest recursion with local frames:")
	test_recursion_frames(allocator)
	fmt.println("\nTest closures and mutable cells:")
	test_closures_and_cells(allocator)
	fmt.println("\nTest mutable arrays and structs:")
	test_mutable_arrays_and_structs(allocator)
	fmt.println("\nTest variants and lists:")
	test_variants_and_lists(allocator)
	fmt.println("\nTest strings, chars, math, and ToString:")
	test_strings_chars_math_tostring(allocator)
	fmt.println("\nTest front-end examples (example1.st - example4.st) & language edge cases:")
	test_st_frontend(allocator)
	// fmt.println("\nTest strings 5 (should fail):")
	// test_str5()
	// fmt.println("\nTest add string and boolean (should fail):")
	// test_add_str_bool()
	fmt.println()
}

test1 :: proc(arena: mem.Allocator) {
	a := types.data(i64(3), nil)
	b := types.data(i64(4), nil)
	test := types.data(i64(7), nil)
	data := []types.Data{a, b}
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Push, a, arena),
		inst.instruction(.Push, b, arena),
		inst.instruction(.Add, nil, arena), // 3 + 4
		inst.instruction(.Print, nil, arena),
		inst.instruction(.Push, test, arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("result did not match expected value (7)", arena), arena),
		inst.instruction(.Halt, nil, arena), // 7
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test2 :: proc(arena: mem.Allocator) {
	a := types.data(i64(42), nil)
	test := types.data(i64(84), nil)
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Push, a, arena),
		inst.instruction(.Dup, nil, arena),
		inst.instruction(.Add, nil, arena), // 42 + 42
		inst.instruction(.Print, nil, arena), // expect 84
		inst.instruction(.Push, test, arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("result did not match expected value (84)", arena), arena),
		inst.instruction(.Halt, nil, arena),
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test3 :: proc(arena: mem.Allocator) {
	a := types.data(i64(10), nil)
	b := types.data(i64(20), nil)
	test := types.data(i64(30), nil)
	labeled_program := []^inst.LabeledInstruction{
		inst.instruction(.Push, a, arena),
		inst.instruction(.Push, b, arena),
		inst.instruction(.Swap, nil, arena),
		inst.instruction(.Over, nil, arena),
		inst.instruction(.Add, nil, arena), // 10 + 20
		inst.instruction(.Print, nil, arena), // expect 30
		inst.instruction(.Push, test, arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("result did not match expected value (30)", arena), arena),
		inst.instruction(.Halt, nil, arena),
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test4 :: proc(arena: mem.Allocator) {
	a := types.data(i64(1), nil)
	b := types.data(i64(2), nil)
	c := types.data(i64(3), nil)
	labeled_program := []^inst.LabeledInstruction{
		inst.instruction(.Push, a, arena),
		inst.instruction(.Push, b, arena),
		inst.instruction(.Push, c, arena),
		inst.instruction(.Rot, nil, arena),
		inst.instruction(.Pop, nil, arena), // should pop 1
		inst.instruction(.Print, nil, arena), // should print 3
		inst.instruction(.Halt, nil, arena),
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test5 :: proc(arena: mem.Allocator) {
	a := types.data(i64(5), nil)
	b := types.data(i64(3), nil)
	c := types.data(i64(2), nil)
	d := types.data(i64(4), nil)
	e := types.data(i64(7), nil)
	labeled_program := []^inst.LabeledInstruction{
		inst.instruction(.Push, a, arena),
		inst.instruction(.Push, a, arena),
		inst.instruction(.Eq, nil, arena), // true
		inst.instruction(.Print, nil, arena),
		inst.instruction(.Assert, types.data("value did not match itself (5)", arena), arena),
		inst.instruction(.Push, b, arena),
		inst.instruction(.Push, c, arena),
		inst.instruction(.Gt, nil, arena), // true
		inst.instruction(.Print, nil, arena),
		inst.instruction(.Assert, types.data("result did not match expected value (3 > 2)", arena), arena),
		inst.instruction(.Push, d, arena),
		inst.instruction(.Push, e, arena),
		inst.instruction(.Lt, nil, arena), // true
		inst.instruction(.Print, nil, arena),
		inst.instruction(.Assert, types.data("result did not match expected value (4 < 7)", arena), arena),
		inst.instruction(.Halt, nil, arena),
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test6 :: proc(arena: mem.Allocator) {
	a := types.data(i64(7), nil)
	b := types.data(false, nil)
	c := types.data(true, nil)
	labeled_program := []^inst.LabeledInstruction{
		inst.instruction(.Push, a, arena),
		inst.instruction(.Neg, nil, arena),
		inst.instruction(.Print, nil, arena), // expect -7
		inst.instruction(.Push, b, arena),
		inst.instruction(.Not, nil, arena),
		inst.instruction(.Assert, types.data("result did not match expected result (!false)", arena), arena), // should not panic
		inst.instruction(.Push, c, arena),
		inst.instruction(.Push, b, arena),
		inst.instruction(.Or, nil, arena),
		inst.instruction(.Print, nil, arena), // true
		inst.instruction(
			.Assert,
			types.data("result did not match expected result (false || true)", arena),
			arena,
		),
		inst.instruction(.Push, c, arena),
		inst.instruction(.Push, c, arena),
		inst.instruction(.And, nil, arena),
		inst.instruction(.Print, nil, arena), // true
		inst.instruction(
			.Assert,
			types.data("result did not match expected result (true && true)", arena),
			arena,
		),
		inst.instruction(.Halt, nil, arena),
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test7 :: proc(arena: mem.Allocator) {
	a := types.data(i64(7), nil)
	b := types.data(false, nil)
	c := types.data(true, nil)
	labeled_program := []^inst.LabeledInstruction{
		inst.instruction(.Push, types.data(i64(1), nil), arena),
		inst.instruction(.Push, types.data(i64(2), nil), arena),
		inst.instruction(.Call, types.data(i64(5), nil), arena),
		inst.instruction(.PopPrint, nil, arena),
		inst.instruction(.Halt, nil, arena),
		inst.instruction(.Add, nil, arena), // Function begins at index 5
		inst.instruction(.Return, nil, arena),
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test8 :: proc(arena: mem.Allocator) {
	labeled_program: []^inst.LabeledInstruction = {
		inst.instruction(.Push, types.data(i64(0), nil), arena),       
		inst.str_to_labeled_inst("loop", arena),
		inst.instruction(.Dup, nil, arena),                        
		inst.instruction(.Push, types.data(i64(3), nil), arena),        
		inst.instruction(.Eq, nil, arena),                         
		inst.instruction(.JumpIf, types.data("end", arena), arena),       
		inst.instruction(.Dup, nil, arena),                        
		inst.instruction(.Print, nil, arena),                      
		inst.instruction(.Push, types.data(i64(1), nil), arena),        
		inst.instruction(.Add, nil, arena),                        
		inst.instruction(.Swap, nil, arena), 
		inst.instruction(.Pop, nil, arena),                        
		inst.instruction(.Jump, types.data("loop", arena), arena),
		inst.str_to_labeled_inst("end", arena),
		inst.instruction(.Pop, nil, arena),                        
		inst.instruction(.Halt, nil, arena),
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM { program = program }
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test9 :: proc(arena: mem.Allocator) {
	labeled_program: []^inst.LabeledInstruction = {
		inst.instruction(.Push, types.data(i64(42), nil), arena),   // value
		inst.instruction(.Push, types.data("addr", arena), arena),  // key
		inst.instruction(.Store, nil, arena),                       // memory["addr"] = 42
		inst.instruction(.Load, types.data("addr", arena), arena),  // <- FIXED HERE
		inst.instruction(.Print, nil, arena),                       // should print 42
		inst.instruction(.Halt, nil, arena),
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM { program = program }
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test10 :: proc(arena: mem.Allocator) {
	labeled_program: []^inst.LabeledInstruction = {
	    inst.instruction(.Push, types.data(i64(1), nil), arena),     
	    inst.instruction(.Push, types.data(i64(2), nil), arena),      
	    inst.instruction(.Push, types.data(i64(3), nil), arena),      
	    inst.instruction(.Push, types.data(i64(3), nil), arena),      
	    inst.instruction(.MakeArray, nil, arena),                     
	    inst.instruction(.Push, types.data(i64(1), nil), arena),     
	    inst.instruction(.GetField, nil, arena),                     
	    inst.instruction(.Print, nil, arena),                     
	    inst.instruction(.Halt, nil, arena),
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM { program = program }
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test_if_stmt :: proc(arena: mem.Allocator) {
	program := new([dynamic]^ast.Expr)
	program^ = make([dynamic]^ast.Expr, 0)
	defer free(program)
	defer delete(program^)
	// let x = 1
	assign := ast.make_assign("x", ast.make_number(1, arena), arena)
	// if x == 0: 0
	main_cond := ast.make_binop(ast.make_ident("x", arena), ast.make_number(0, arena), "==", arena)
	then_branch := ast.make_number(0, arena)
	// else if x == 1: 1
	elif_cond := ast.make_binop(ast.make_ident("x", arena), ast.make_number(1, arena), "==", arena)
	elif := ast.make_elif(elif_cond, []^ast.Expr{ast.make_number(1, arena)}, arena) 
	// else: 2
	else_branch := ast.make_number(2, arena)
	// arrays to store them in
	then_arr := []^ast.Expr{then_branch}
	elif_arr := []^ast.Expr{elif}
	else_arr := []^ast.Expr{else_branch}
	// full if expression
	if_expr := ast.make_if(
		main_cond,
		then_arr,
		elif_arr,
		else_arr,
		arena,
	)
	append(program, assign)
	append(program, if_expr)
	b := compile.emit_program(program, arena)
	compile.emit(b, .Print, nil, arena)
	compile.emit(b, .Halt, nil, arena)
	bytecode := inst.resolve_labels(b.code[:], arena)
	inst.show_instructions(bytecode)
	state := vm.VM{program = bytecode}
	vm.run_vm(&state, arena)
}

test_loop1 :: proc(arena: mem.Allocator) {
	program := new([dynamic]^ast.Expr)
	program^ = make([dynamic]^ast.Expr, 0)
	defer free(program)
	defer delete(program^)
	// let x = 1
	assign := ast.make_assign("x", ast.make_number(1, arena), arena)
	// loop condition: x < 3
	cond := ast.make_binop(ast.make_ident("x", arena), ast.make_number(3, arena), "<", arena)
	// loop body:
	body := []^ast.Expr{
		ast.make_ident("x", arena), // expression result (maybe testing stack behavior)
		ast.make_assign("x",
			ast.make_binop(
				ast.make_ident("x", arena),
				ast.make_number(1, arena),
				"+",
				arena
			),
			arena
		),
	}
	loop := ast.make_loop(cond, body, arena)
	// build full program
	append(program, assign)
	append(program, loop)
	// compile + emit
	b := compile.emit_program(program, arena)
	compile.emit(b, .Print, nil, arena)
	compile.emit(b, .Halt, nil, arena)
	// debug + run
	bytecode := inst.resolve_labels(b.code[:], arena)
	inst.show_instructions(bytecode)
	state := vm.VM{program = bytecode}
	vm.run_vm(&state, arena)
}

test_loop2 :: proc(arena: mem.Allocator) {
	program := new([dynamic]^ast.Expr)
	program^ = make([dynamic]^ast.Expr, 0)
	defer free(program)
	defer delete(program^)
	// let x = 1
	assign := ast.make_assign("x", ast.make_number(1, arena), arena)
	// condition: x < 10
	cond := ast.make_binop(ast.make_ident("x", arena), ast.make_number(10, arena), "<", arena)
	// if x == 5: break
	break_if := ast.make_if(
		ast.make_binop(ast.make_ident("x", arena), ast.make_number(5, arena), "==", arena),
		[]^ast.Expr{ast.make_break(arena)},
		[]^ast.Expr{},
		[]^ast.Expr{},
		arena,
	)
	// loop body
	body := []^ast.Expr{
		break_if,
		ast.make_ident("x", arena),
		ast.make_assign("x", ast.make_binop(ast.make_ident("x", arena), ast.make_number(1, arena), "+", arena), arena),
	}
	// full loop
	loop := ast.make_loop(cond, body, arena)
	// build program
	append(program, assign)
	append(program, loop)
	// compile + emit
	b := compile.emit_program(program, arena)
	compile.emit(b, .Print, nil, arena) // optional
	compile.emit(b, .Halt, nil, arena)
	bytecode := inst.resolve_labels(b.code[:], arena)
	inst.show_instructions(bytecode)
	state := vm.VM{program = bytecode}
	vm.run_vm(&state, arena)
}

test_loop3 :: proc(arena: mem.Allocator) {
	program := new([dynamic]^ast.Expr)
	program^ = make([dynamic]^ast.Expr, 0)
	defer free(program)
	defer delete(program^)
	// let x = 1
	assign := ast.make_assign("x", ast.make_number(1, arena), arena)
	// loop condition: x < 10
	cond := ast.make_binop(ast.make_ident("x", arena), ast.make_number(10, arena), "<", arena)
	// if x == 5: { x += 1; continue }
	if_cond := ast.make_binop(ast.make_ident("x", arena), ast.make_number(5, arena), "==", arena)
	if_then := []^ast.Expr{
		ast.make_assign("x", ast.make_binop(ast.make_ident("x", arena), ast.make_number(1, arena), "+", arena), arena),
		ast.make_continue(arena),
	}
	break_if := ast.make_if(if_cond, if_then, []^ast.Expr{}, []^ast.Expr{}, arena)
	// x += 1
	post_update := ast.make_assign("x", ast.make_binop(ast.make_ident("x", arena), ast.make_number(1, arena), "+", arena), arena)
	// loop body
	body := []^ast.Expr{break_if, post_update}
	// full loop
	loop := ast.make_loop(cond, body, arena)
	// build program
	append(program, assign)
	append(program, loop)
	// compile + emit
	b := compile.emit_program(program, arena)
	compile.emit(b, .Load, types.data("x", arena), arena)
	compile.emit(b, .Print, nil, arena)
	compile.emit(b, .Halt, nil, arena)
	bytecode := inst.resolve_labels(b.code[:], arena)
	inst.show_instructions(bytecode)
	state := vm.VM{program = bytecode}
	vm.run_vm(&state, arena)
}

test_func1 :: proc(arena: mem.Allocator) {
	program := new([dynamic]^ast.Expr)
	program^ = make([dynamic]^ast.Expr, 0)
	defer free(program)
	defer delete(program^)
	// x := 0
	assign_x := ast.make_assign("x", ast.make_number(0, arena), arena)
	// Function: inc()
	func_body := []^ast.Expr{
		ast.make_assign("x", ast.make_binop(ast.make_ident("x", arena), ast.make_number(1, arena), "+", arena), arena),
		ast.make_return(ast.make_ident("x", arena), arena), // final expression acts as return
	}
	func_def := ast.make_func_def("inc", {}, func_body, arena)
	// Loop condition: x < 3
	loop_cond := ast.make_binop(ast.make_ident("x", arena), ast.make_number(3, arena), "<", arena)
	// Loop body
	loop_body := []^ast.Expr{
		ast.make_ident("x", arena),
		ast.make_call("inc", []^ast.Expr{}, arena),
	}
	loop := ast.make_loop(loop_cond, loop_body, arena)
	// Build program
	append(program, assign_x)
	append(program, func_def)
	append(program, loop)
	// Compile
	b := compile.emit_program(program, arena)
	compile.emit(b, .Print, nil, arena)
	compile.emit(b, .Halt, nil, arena)
	bytecode := inst.resolve_labels(b.code[:], arena)
	inst.show_instructions(bytecode)
	state := vm.VM{program = bytecode}
	vm.run_vm(&state, arena)
}

test_func2 :: proc(arena: mem.Allocator) {
	program := new([dynamic]^ast.Expr)
	program^ = make([dynamic]^ast.Expr, 0)
	defer free(program)
	defer delete(program^)
	// Function: add1(n) { return n + 1 }
	func_body := []^ast.Expr{
		ast.make_return(ast.make_binop(ast.make_ident("n", arena), ast.make_number(1, arena), "+", arena), arena),
	}
	func_def := ast.make_func_def("add1", []string{"n"}, func_body, arena)
	// Call: add1(3)
	call := ast.make_call("add1", []^ast.Expr{ast.make_number(3, arena)}, arena)
	// Build and run program
	append(program, func_def)
	append(program, call)
	b := compile.emit_program(program, arena)
	compile.emit(b, .Print, nil, arena)
	compile.emit(b, .Halt, nil, arena)
	bytecode := inst.resolve_labels(b.code[:], arena)
	inst.show_instructions(bytecode)
	state := vm.VM{program = bytecode}
	vm.run_vm(&state, arena)
}

test_func3 :: proc(arena: mem.Allocator) {
	program := new([dynamic]^ast.Expr)
	program^ = make([dynamic]^ast.Expr, 0)
	defer free(program)
	defer delete(program^)
	// Function: sum(a, b) { return a + b }
	func_body := []^ast.Expr{
		ast.make_return(ast.make_binop(ast.make_ident("a", arena), ast.make_ident("b", arena), "+", arena), arena),
	}
	func_def := ast.make_func_def("sum", []string{"a", "b"}, func_body, arena)
	// Call: sum(2, 3)
	call := ast.make_call("sum", []^ast.Expr{
		ast.make_number(2, arena),
		ast.make_number(3, arena),
	}, arena)
	// Build and run program
	append(program, func_def)
	append(program, call)
	b := compile.emit_program(program, arena)
	compile.emit(b, .Print, nil, arena)
	compile.emit(b, .Halt, nil, arena)
	bytecode := inst.resolve_labels(b.code[:], arena)
	inst.show_instructions(bytecode)
	state := vm.VM{program = bytecode}
	vm.run_vm(&state, arena)
}

test_bool1 :: proc(arena: mem.Allocator) {
	// Push (true)
	// Print
	// Halt
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Push, types.data(true, nil), arena), 
		inst.instruction(.Print, nil, arena), 
		inst.instruction(.Halt, nil, arena), 
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test_bool2 :: proc(arena: mem.Allocator) {
	// Push (false)
	// Push (false)
	// Eq
	// Print
	// Halt
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Push, types.data(false, nil), arena), 
		inst.instruction(.Push, types.data(false, nil), arena), 
		inst.instruction(.Eq, nil, arena), 
		inst.instruction(.Print, nil, arena), 
		inst.instruction(.Halt, nil, arena), 
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test_bool3 :: proc(arena: mem.Allocator) {
	// Push (true)
	// Push (false)
	// Neq
	// Print
	// Halt
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Push, types.data(true, nil), arena), 
		inst.instruction(.Push, types.data(false, nil), arena), 
		inst.instruction(.Neq, nil, arena), 
		inst.instruction(.Print, nil, arena), 
		inst.instruction(.Halt, nil, arena), 
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test_and :: proc(arena: mem.Allocator) {
	// Push (true)
	// Push (false)
	// And
	// Print
	// Halt
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Push, types.data(true, nil), arena), 
		inst.instruction(.Push, types.data(false, nil), arena), 
		inst.instruction(.And, nil, arena), 
		inst.instruction(.Print, nil, arena), 
		inst.instruction(.Halt, nil, arena), 
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test_or :: proc(arena: mem.Allocator) {
	// Push (false)
	// Push (true)
	// Or
	// Print
	// Halt
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Push, types.data(false, nil), arena), 
		inst.instruction(.Push, types.data(true, nil), arena), 
		inst.instruction(.Or, nil, arena), 
		inst.instruction(.Print, nil, arena), 
		inst.instruction(.Halt, nil, arena), 
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test_not :: proc(arena: mem.Allocator) {
	// Push (false)
	// Not
	// Print
	// Halt
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Push, types.data(false, nil), arena), 
		inst.instruction(.Not, nil, arena), 
		inst.instruction(.Print, nil, arena), 
		inst.instruction(.Halt, nil, arena), 
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test_str1 :: proc(arena: mem.Allocator) {
	// Push ("hello, world")
	// Print
	// Halt
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Push, types.data("hello, world", arena), arena), 
		inst.instruction(.Print, nil, arena), 
		inst.instruction(.Halt, nil, arena), 
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test_str2 :: proc(arena: mem.Allocator) {
	// Push ("odin")
	// Push ("odin")
	// Eq
	// Print
	// Halt
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Push, types.data("odin", arena), arena), 
		inst.instruction(.Push, types.data("odin", arena), arena), 
		inst.instruction(.Eq, nil, arena), 
		inst.instruction(.Print, nil, arena), 
		inst.instruction(.Halt, nil, arena), 
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test_str3 :: proc(arena: mem.Allocator) {
	// Push ("odin")
	// Push ("zig")
	// Neq
	// Print
	// Halt
	str1 := types.data("odin", arena)
	str2 := types.data("zig", arena)
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Push, str1, arena), 
		inst.instruction(.Push, str2, arena), 
		inst.instruction(.Neq, nil, arena), 
		inst.instruction(.Print, nil, arena), 
		inst.instruction(.Halt, nil, arena), 
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

test_str4 :: proc(arena: mem.Allocator) {
	// Push ("hello, ")
	// Push ("world")
	// Add
	// Print
	// Halt
	str1 := types.data("hello, ", arena)
	str2 := types.data("world", arena)
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Push, str1, arena), 
		inst.instruction(.Push, str2, arena), 
		inst.instruction(.Add, nil, arena), 
		inst.instruction(.Print, nil, arena), 
		inst.instruction(.Halt, nil, arena), 
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

// this test should fail
test_str5 :: proc(arena: mem.Allocator) {
	// Push ("abc")
	// Push ("def")
	// Sub
	// Print
	// Halt
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Push, types.data("abc", arena), arena), 
		inst.instruction(.Push, types.data("def", arena), arena), 
		inst.instruction(.Sub, nil, arena), 
		inst.instruction(.Print, nil, arena), 
		inst.instruction(.Halt, nil, arena), 
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

// this test should fail
test_add_str_bool :: proc(arena: mem.Allocator) {
	// Push ("status: ")
	// Push (true)
	// Add
	// Print
	// Halt
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Push, types.data("status: ", arena), arena), 
		inst.instruction(.Push, types.data(true, arena), arena), 
		inst.instruction(.Add, nil, arena), 
		inst.instruction(.Print, nil, arena), 
		inst.instruction(.Halt, nil, arena), 
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM {
		program = program,
	}
	inst.show_instructions(program)
	vm.run_vm(&state, arena)
}

// Tree-recursive fib(7) == 13 using frame-local slots
test_recursion_frames :: proc(arena: mem.Allocator) {
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Jump, types.data("main", arena), arena),
		inst.str_to_labeled_inst("fib", arena),
		inst.instruction(.StoreLocal, types.data(i64(0), nil), arena), // slot 0 = n
		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.Push, types.data(i64(1), nil), arena),
		inst.instruction(.Le, nil, arena),
		inst.instruction(.JumpIfNot, types.data("fib_rec", arena), arena),
		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.Return, nil, arena),
		inst.str_to_labeled_inst("fib_rec", arena),
		// slot 1 = fib(n - 1)
		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.Push, types.data(i64(1), nil), arena),
		inst.instruction(.Sub, nil, arena),
		inst.instruction(.Call, types.data("fib", arena), arena),
		inst.instruction(.StoreLocal, types.data(i64(1), nil), arena),
		// fib(n - 2) + slot 1, verifying slot 0 & slot 1 survive recursive call
		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.Push, types.data(i64(2), nil), arena),
		inst.instruction(.Sub, nil, arena),
		inst.instruction(.Call, types.data("fib", arena), arena),
		inst.instruction(.LoadLocal, types.data(i64(1), nil), arena),
		inst.instruction(.Add, nil, arena),
		inst.instruction(.Return, nil, arena),
		inst.str_to_labeled_inst("main", arena),
		inst.instruction(.Push, types.data(i64(7), nil), arena),
		inst.instruction(.Call, types.data("fib", arena), arena),
		inst.instruction(.Print, nil, arena),
		inst.instruction(.Push, types.data(i64(13), nil), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("fib(7) did not equal 13", arena), arena),
		inst.instruction(.Halt, nil, arena),
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM{program = program}
	vm.run_vm(&state, arena)
}

// Escaping closure makeClamp(0, 20) + mutable heap Cell
test_closures_and_cells :: proc(arena: mem.Allocator) {
	labeled_program := []^inst.LabeledInstruction {
		inst.instruction(.Jump, types.data("main", arena), arena),
		// clamp_lambda(value): upvalue 0 = min, upvalue 1 = max
		inst.str_to_labeled_inst("clamp_lambda", arena),
		inst.instruction(.StoreLocal, types.data(i64(0), nil), arena), // value
		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.LoadUpvalue, types.data(i64(0), nil), arena), // min
		inst.instruction(.Lt, nil, arena),
		inst.instruction(.JumpIfNot, types.data("check_max", arena), arena),
		inst.instruction(.LoadUpvalue, types.data(i64(0), nil), arena),
		inst.instruction(.Return, nil, arena),
		inst.str_to_labeled_inst("check_max", arena),
		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.LoadUpvalue, types.data(i64(1), nil), arena), // max
		inst.instruction(.Gt, nil, arena),
		inst.instruction(.JumpIfNot, types.data("ret_val", arena), arena),
		inst.instruction(.LoadUpvalue, types.data(i64(1), nil), arena),
		inst.instruction(.Return, nil, arena),
		inst.str_to_labeled_inst("ret_val", arena),
		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.Return, nil, arena),

		// makeClamp(min, max) -> closure
		inst.str_to_labeled_inst("make_clamp", arena),
		inst.instruction(.StoreLocal, types.data(i64(1), nil), arena), // max
		inst.instruction(.StoreLocal, types.data(i64(0), nil), arena), // min
		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.LoadLocal, types.data(i64(1), nil), arena),
		inst.instruction(.Push, types.data(i64(2), nil), arena),
		inst.instruction(.MakeClosure, types.data("clamp_lambda", arena), arena),
		inst.instruction(.Return, nil, arena),

		inst.str_to_labeled_inst("main", arena),
		inst.instruction(.Push, types.data(i64(0), nil), arena),
		inst.instruction(.Push, types.data(i64(20), nil), arena),
		inst.instruction(.Call, types.data("make_clamp", arena), arena),
		inst.instruction(.StoreLocal, types.data(i64(0), nil), arena), // clamp0To20

		// clamp0To20(-10) == 0
		inst.instruction(.Push, types.data(i64(-10), nil), arena),
		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.CallClosure, nil, arena),
		inst.instruction(.Push, types.data(i64(0), nil), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("clamp(-10) != 0", arena), arena),

		// clamp0To20(28) == 20
		inst.instruction(.Push, types.data(i64(28), nil), arena),
		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.CallClosure, nil, arena),
		inst.instruction(.Push, types.data(i64(20), nil), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("clamp(28) != 20", arena), arena),

		// Cell mutation check
		inst.instruction(.Push, types.data(i64(10), nil), arena),
		inst.instruction(.MakeCell, nil, arena),
		inst.instruction(.StoreLocal, types.data(i64(1), nil), arena),
		inst.instruction(.LoadLocal, types.data(i64(1), nil), arena),
		inst.instruction(.Push, types.data(i64(99), nil), arena),
		inst.instruction(.SetCell, nil, arena),
		inst.instruction(.LoadLocal, types.data(i64(1), nil), arena),
		inst.instruction(.GetCell, nil, arena),
		inst.instruction(.Print, nil, arena),
		inst.instruction(.Push, types.data(i64(99), nil), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("cell != 99", arena), arena),
		inst.instruction(.Halt, nil, arena),
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM{program = program}
	vm.run_vm(&state, arena)
}

// Dynamic NewArray + SetIndex/GetIndex/Len + MakeStruct/SetField/GetField
test_mutable_arrays_and_structs :: proc(arena: mem.Allocator) {
	labeled_program := []^inst.LabeledInstruction {
		// arr = new Array[Int](4) initialized to 0
		inst.instruction(.Push, types.data(i64(4), nil), arena),
		inst.instruction(.Push, types.data(i64(0), nil), arena),
		inst.instruction(.NewArray, nil, arena),
		inst.instruction(.StoreLocal, types.data(i64(0), nil), arena),
		// arr(2) = 42
		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.Push, types.data(i64(2), nil), arena),
		inst.instruction(.Push, types.data(i64(42), nil), arena),
		inst.instruction(.SetIndex, nil, arena),
		// assert arr.length == 4 && arr(2) == 42
		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.Len, nil, arena),
		inst.instruction(.Push, types.data(i64(4), nil), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("array length != 4", arena), arena),
		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.Push, types.data(i64(2), nil), arena),
		inst.instruction(.GetIndex, nil, arena),
		inst.instruction(.Push, types.data(i64(42), nil), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("arr(2) != 42", arena), arena),

		// v = Vec2(2.0, 3.0), mutate v.x = 5.0
		inst.instruction(.MakeStruct, types.data("Vec2", arena), arena),
		inst.instruction(.StoreLocal, types.data(i64(1), nil), arena),
		inst.instruction(.LoadLocal, types.data(i64(1), nil), arena),
		inst.instruction(.Push, types.data("x", arena), arena),
		inst.instruction(.Push, types.data(f64(5.0), nil), arena),
		inst.instruction(.SetField, nil, arena),
		inst.instruction(.LoadLocal, types.data(i64(1), nil), arena),
		inst.instruction(.Push, types.data("x", arena), arena),
		inst.instruction(.GetField, nil, arena),
		inst.instruction(.Print, nil, arena),
		inst.instruction(.Push, types.data(f64(5.0), nil), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("v.x != 5.0", arena), arena),
		inst.instruction(.Halt, nil, arena),
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM{program = program}
	vm.run_vm(&state, arena)
}

// Parameterized & simple Variants + List Nil / Cons / Reverse
test_variants_and_lists :: proc(arena: mem.Allocator) {
	labeled_program := []^inst.LabeledInstruction {
		// e = Literal(3.5)
		inst.instruction(.Push, types.data(f64(3.5), nil), arena),
		inst.instruction(.Push, types.data(i64(1), nil), arena),
		inst.instruction(.MakeVariant, types.data("Literal", arena), arena),
		inst.instruction(.StoreLocal, types.data(i64(0), nil), arena),

		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.MatchTag, types.data("Literal", arena), arena),
		inst.instruction(.Assert, types.data("MatchTag Literal failed", arena), arena),

		inst.instruction(.LoadLocal, types.data(i64(0), nil), arena),
		inst.instruction(.GetVariantField, types.data(i64(0), nil), arena),
		inst.instruction(.Push, types.data(f64(3.5), nil), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("Literal field 0 != 3.5", arena), arena),

		// Structural equality of two distinct EndOfInput variants
		inst.instruction(.Push, types.data(i64(0), nil), arena),
		inst.instruction(.MakeVariant, types.data("EndOfInput", arena), arena),
		inst.instruction(.Push, types.data(i64(0), nil), arena),
		inst.instruction(.MakeVariant, types.data("EndOfInput", arena), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("EndOfInput != EndOfInput", arena), arena),

		// acc = Nil; acc = 10 :: acc; acc = 20 :: acc; rev = acc.reverse => List(10, 20)
		inst.instruction(.Push, types.data(i64(0), nil), arena),
		inst.instruction(.MakeList, nil, arena),
		inst.instruction(.StoreLocal, types.data(i64(1), nil), arena),

		inst.instruction(.Push, types.data(i64(10), nil), arena),
		inst.instruction(.LoadLocal, types.data(i64(1), nil), arena),
		inst.instruction(.ListCons, nil, arena),
		inst.instruction(.StoreLocal, types.data(i64(1), nil), arena),

		inst.instruction(.Push, types.data(i64(20), nil), arena),
		inst.instruction(.LoadLocal, types.data(i64(1), nil), arena),
		inst.instruction(.ListCons, nil, arena),
		inst.instruction(.ListReverse, nil, arena),
		inst.instruction(.StoreLocal, types.data(i64(2), nil), arena),

		inst.instruction(.LoadLocal, types.data(i64(2), nil), arena),
		inst.instruction(.Push, types.data(i64(0), nil), arena),
		inst.instruction(.GetIndex, nil, arena),
		inst.instruction(.Print, nil, arena),
		inst.instruction(.Push, types.data(i64(10), nil), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("rev(0) != 10", arena), arena),
		inst.instruction(.Halt, nil, arena),
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM{program = program}
	vm.run_vm(&state, arena)
}

// String ops (Len, StrCharAt, StrSlice), rune comparisons, float Neg, Sqrt, ToString
test_strings_chars_math_tostring :: proc(arena: mem.Allocator) {
	labeled_program := []^inst.LabeledInstruction {
		// "val x".length == 5, charAt(0) == 'v', substring(0, 3) == "val"
		inst.instruction(.Push, types.data("val x", arena), arena),
		inst.instruction(.Len, nil, arena),
		inst.instruction(.Push, types.data(i64(5), nil), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("StrLen != 5", arena), arena),

		inst.instruction(.Push, types.data("val x", arena), arena),
		inst.instruction(.Push, types.data(i64(0), nil), arena),
		inst.instruction(.StrCharAt, nil, arena),
		inst.instruction(.Dup, nil, arena),
		inst.instruction(.Push, types.data(rune('a'), nil), arena),
		inst.instruction(.Ge, nil, arena),
		inst.instruction(.Assert, types.data("'v' >= 'a' failed", arena), arena),
		inst.instruction(.Push, types.data(rune('v'), nil), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("charAt(0) != 'v'", arena), arena),

		inst.instruction(.Push, types.data("val x", arena), arena),
		inst.instruction(.Push, types.data(i64(0), nil), arena),
		inst.instruction(.Push, types.data(i64(3), nil), arena),
		inst.instruction(.StrSlice, nil, arena),
		inst.instruction(.Push, types.data("val", arena), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("substring(0, 3) != 'val'", arena), arena),

		// Sqrt(25.0) == 5.0, Neg(16.0) == -16.0, ToString(-16.0) == "-16.0"
		inst.instruction(.Push, types.data(f64(25.0), nil), arena),
		inst.instruction(.Sqrt, nil, arena),
		inst.instruction(.Push, types.data(f64(5.0), nil), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("sqrt(25.0) != 5.0", arena), arena),

		inst.instruction(.Push, types.data("Evaluated result: ", arena), arena),
		inst.instruction(.Push, types.data(f64(16.0), nil), arena),
		inst.instruction(.Neg, nil, arena),
		inst.instruction(.ToString, nil, arena),
		inst.instruction(.Add, nil, arena),
		inst.instruction(.Dup, nil, arena),
		inst.instruction(.PrintLn, nil, arena),
		inst.instruction(.Push, types.data("Evaluated result: -16.0", arena), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("interpolated float string mismatch", arena), arena),

		// rune ToString + Variant ToString
		inst.instruction(.Push, types.data(i64(0), nil), arena),
		inst.instruction(.MakeVariant, types.data("Symbol", arena), arena),
		inst.instruction(.ToString, nil, arena),
		inst.instruction(.Push, types.data(": ", arena), arena),
		inst.instruction(.Add, nil, arena),
		inst.instruction(.Push, types.data(rune('='), nil), arena),
		inst.instruction(.ToString, nil, arena),
		inst.instruction(.Add, nil, arena),
		inst.instruction(.Dup, nil, arena),
		inst.instruction(.PrintLn, nil, arena),
		inst.instruction(.Push, types.data("Symbol: =", arena), arena),
		inst.instruction(.Eq, nil, arena),
		inst.instruction(.Assert, types.data("variant/rune ToString mismatch", arena), arena),
		inst.instruction(.Halt, nil, arena),
	}
	program := inst.resolve_labels(labeled_program, arena)
	state := vm.VM{program = program}
	vm.run_vm(&state, arena)
}

run_st_source_test :: proc(source: string, arena: mem.Allocator) {
	toks := tokens.lex(source, arena)
	defer free(toks)
	p := parser.init_parser(toks, arena)
	prog := parser.parse_st_program(p)
	emitter := compile.compile_st_program(prog, arena)
	bytecode, label_map := inst.resolve_labels_with_map(emitter.code[:], arena, emitter.consts[:])
	defer delete(label_map)
	state := vm.VM {
		program    = bytecode,
		methods    = label_map,
		const_pool = emitter.consts[:],
	}
	vm.run_vm(&state, arena)
}

test_st_frontend :: proc(arena: mem.Allocator) {
	files := []string{
		"examples/example1.st", "examples/example2.st", "examples/example3.st", "examples/example4.st",
		"examples/example5.st", "examples/example6.st", "examples/example7.st", "examples/example8.st",
		"examples/example9.st", "examples/example10.st", "examples/example11.st", "examples/example12.st",
		"examples/example13.st", "examples/example14.st", "examples/example15.st", "examples/example16.st",
		"examples/example17.st", "examples/example18.st", "examples/example19.st", "examples/example20.st",
		"examples/example21.st", "examples/example22.st",
		"examples/example23.st", "examples/example24.st", "examples/example25.st", "examples/example26.st",
		"examples/example27.st", "examples/example28.st", "examples/example29.st",
		"examples/example30.st", "examples/example31.st", "examples/example32.st",
		"examples/example33.st", "examples/example34.st", "examples/example35.st",
	}
	for path in files {
		emitter := compile.compile_file(path, arena)
		bytecode, label_map := inst.resolve_labels_with_map(emitter.code[:], arena, emitter.consts[:])
		defer delete(label_map)
		state := vm.VM {
			program    = bytecode,
			methods    = label_map,
			const_pool = emitter.consts[:],
		}
		vm.run_vm(&state, arena)
	}

	// Top-level script style (without @main)
	script_src := `
var x = 5
if x > 0 then
	x = x - 1
else
	x = 0
val scale = n => n * 3
println(s"script=${scale(x)}")
`
	run_st_source_test(script_src, arena)

	// Additional edge-case test: Math.sqrt via Vec2.length, mutable captured `var`,
	// recursive nested `def`, method eta-expansion, and wildcard/literal match arms
	extra_src := `
class Pt(val x: Double, val y: Double):
	def lenSq: Double = x * x + y * y
	def len: Double = Math.sqrt(lenSq)
	def scaleBy(k: Double): Double = x * k + y * k

object Helpers:
	def makeCounter(start: Int): () => Int =
		var cur = start
		() =>
			cur += 1
			cur

	def classify(n: Int): String =
		n match
			case 0 => "zero"
			case 1 => "one"
			case _ => "many"

@main def runExtra(): Unit =
	val p = Pt(3.0, 4.0)
	val c = Helpers.makeCounter(10)
	val a = c()
	val b = c()

	def fact(n: Int): Int =
		if n <= 1 then 1 else n * fact(n - 1)

	println(s"len=${p.len} c=$a,$b fact=${fact(5)} cls=${Helpers.classify(2)}")
`
	run_st_source_test(extra_src, arena)

	// Go/Odin-style multi-package & directory import tests
	test_package_imports(arena)
}

write_temp_file :: proc(path: string, content: string) {
	ok := os.write_entire_file(path, transmute([]byte)content)
	utils.my_assert(ok == nil, "Failed to write temporary package test file")
}

test_package_imports :: proc(arena: mem.Allocator) {
	base, tmp_err := os.make_directory_temp("", "stock-pkg-test-", arena)
	utils.my_assert(tmp_err == nil, "Failed to create isolated temp dir for package tests")
	defer _ = os.remove_all(base)

	_ = os.make_directory(utils.path_join(base, "core", arena))
	_ = os.make_directory(utils.path_join(base, "graph", arena))
	_ = os.make_directory(utils.path_join(base, "app", arena))

	// 1. Shared diamond dependency `package core`
	write_temp_file(utils.path_join(base, "core/core.st", arena), `package core

var initCount: Int = 0
initCount += 1

enum Kind:
	case Scalar(v: Int)
	case Zero

def unwrap(k: Kind): Int =
	k match
		case Kind.Scalar(v) => v
		case Kind.Zero      => 0
`)

	// 2. Multi-file package `package graph` (two files sharing private helpers, importing `../core`)
	write_temp_file(utils.path_join(base, "graph/nodes.st", arena), `package graph

import "../core"

private def secretBoost(w: Int): Int =
	w + core.initCount - 1

class GraphNode(val id: Int, var weight: Int):
	var next: GraphNode = this

	def walkSum(steps: Int): Int =
		var cur: GraphNode = this
		var acc = 0
		var rem = steps
		while rem > 0 do
			acc = acc + cur.id * secretBoost(cur.weight)
			cur.weight += 1
			cur = cur.next
			rem -= 1
		acc
`)

	write_temp_file(utils.path_join(base, "graph/shadow.st", arena), `package graph

class ShadowBox(val x: Int):
	def compute(x: Int): Int =
		val outerSum = this.x + x
		val blockVal =
			val x = outerSum + 10
			val f: Int => Int = x => x * 2
			val branch =
				if x > 100 then
					var x = 7
					x = x + 3
					f(x)
				else
					0
			x + branch
		blockVal + x

object BlockArgs:
	def combine(a: Int, b: Int): Int =
		a * 1000 + b
`)

	// 3. Entry app testing Go/Odin qualified imports (`import "../core"`, `import g "../graph"`)
	write_temp_file(utils.path_join(base, "app/main.st", arena), `package main

import "../core"
import g "../graph"

@main def runPkgApp(): Unit =
	val n1 = g.GraphNode(1, 10)
	val n2 = g.GraphNode(2, 20)
	val n3 = g.GraphNode(3, 30)
	n1.next = n2
	n2.next = n3
	n3.next = n1
	val ringSum = n1.walkSum(5)
	val sb = g.ShadowBox(100)
	val shadowRes = sb.compute(5)
	val tagged = core.Kind.Scalar(g.BlockArgs.combine(10, 36))
	val extracted = tagged match
		case core.Kind.Scalar(v) => v
		case core.Kind.Zero      => -1
	println(s"pkg: ring=$ringSum shadow=$shadowRes ext=$extracted inits=${core.initCount}")
`)

	// Test compiling both by file path AND by package directory path
	app_main := utils.path_join(base, "app/main.st", arena)
	app_dir := utils.path_join(base, "app", arena)
	for target in ([]string{app_main, app_dir}) {
		emitter := compile.compile_file(target, arena)
		bytecode, label_map := inst.resolve_labels_with_map(emitter.code[:], arena, emitter.consts[:])
		defer delete(label_map)
		state := vm.VM {
			program    = bytecode,
			methods    = label_map,
			const_pool = emitter.consts[:],
		}
		vm.run_vm(&state, arena)
	}

	// 4. Test unquoted `import graph` + `using import` syntax
	unquoted_main := utils.path_join(base, "unquoted_main.st", arena)
	write_temp_file(unquoted_main, `package main

import core
using import graph

@main def runUsing(): Unit =
	val sb = ShadowBox(100)
	println(s"using=${sb.compute(5)} coreInits=${core.initCount}")
`)
	{
		emitter := compile.compile_file(unquoted_main, arena)
		bytecode, label_map := inst.resolve_labels_with_map(emitter.code[:], arena, emitter.consts[:])
		defer delete(label_map)
		state := vm.VM {
			program    = bytecode,
			methods    = label_map,
			const_pool = emitter.consts[:],
		}
		vm.run_vm(&state, arena)
	}

	// 5. Test compile-time `val` / `comptime` VM evaluation & `PushConst` into runtime `def`s
	test_comptime_semantics(arena)

	// 6. Test `.star` bytecode archive emission & standalone execution
	test_star_archive_roundtrip(base, arena)

	// 7. Test language parity features across all 5 buckets + `.star` round-trip
	test_language_parity_features(base, arena)

	// 8. Test concrete StdIn / StdOut / StdErr / Console handles
	test_stdio_handles(base, arena)

	// 9. Test built-in Math / std.math module primitives & comptime folding
	test_math_module(base, arena)

	// 10. Test Result, IoError/NetError, Bytes, Map/Set/ArrayBuffer, String/Char/Seq ops, & VM GC
	test_stdlib_foundations_and_collections(base, arena)

	// 11. Test defer, Deque, PriorityQueue, StringBuilder, Regex, Path, Fs/File, Sys, Process, & Time
	test_stdlib_utils_fs_sys_time(base, arena)
}

test_star_archive_roundtrip :: proc(base: string, arena: mem.Allocator) {
	star_path := utils.path_join(base, "standalone_app.star", arena)
	written := compile.compile_to_star(utils.path_join(base, "app", arena), star_path, arena)
	utils.my_assert(written == star_path, "compile_to_star output path mismatch")

	raw_star, rerr := os.read_entire_file(star_path, arena)
	utils.my_assert(rerr == nil && len(raw_star) >= 8, "Failed to read emitted .star archive")
	// Verify fixed portable header: "STAR" + little-endian u32(1)
	utils.my_assert(
		raw_star[0] == 'S' && raw_star[1] == 'T' && raw_star[2] == 'A' && raw_star[3] == 'R' &&
		raw_star[4] == 1 && raw_star[5] == 0 && raw_star[6] == 0 && raw_star[7] == 0,
		".star archive header must be 'STAR' followed by little-endian version 1",
	)

	// Verify cross-platform path normalization (Windows '\' vs POSIX '/')
	utils.my_assert(
		utils.path_clean("examples\\shadowgraph\\..\\example21.st", arena) == "examples/example21.st",
		"Windows backslash path normalization failed",
	)

	// Verify CRLF (Windows) vs LF (Unix) source produces byte-for-byte identical .star archives
	lf_src := "val BANNER: String = \"line1\nline2\"\n@main def run(): Unit =\n\tprintln(BANNER)\n"
	crlf_src := "val BANNER: String = \"line1\r\nline2\"\r\n@main def run(): Unit =\r\n\tprintln(BANNER)\r\n"
	lf_st := utils.path_join(base, "lf_prog.st", arena)
	crlf_st := utils.path_join(base, "crlf_prog.st", arena)
	lf_star := utils.path_join(base, "lf_prog.star", arena)
	crlf_star := utils.path_join(base, "crlf_prog.star", arena)
	_ = os.write_entire_file(lf_st, transmute([]u8)lf_src)
	_ = os.write_entire_file(crlf_st, transmute([]u8)crlf_src)
	_ = compile.compile_to_star(lf_st, lf_star, arena)
	_ = compile.compile_to_star(crlf_st, crlf_star, arena)
	lf_bytes, e1 := os.read_entire_file(lf_star, arena)
	crlf_bytes, e2 := os.read_entire_file(crlf_star, arena)
	utils.my_assert(e1 == nil && e2 == nil && len(lf_bytes) == len(crlf_bytes), "LF vs CRLF .star size mismatch")
	for b, idx in lf_bytes {
		utils.my_assert(b == crlf_bytes[idx], "LF vs CRLF .star byte mismatch")
	}

	bundle := compile.load_or_compile_target(star_path, arena)
	defer delete(bundle.methods)
	utils.my_assert(len(bundle.bytecode) > 0, "Empty bytecode loaded from .star archive")

	state := vm.VM {
		program    = bundle.bytecode,
		methods    = bundle.methods,
		const_pool = bundle.consts,
	}
	vm.run_vm(&state, arena)
}

test_comptime_semantics :: proc(arena: mem.Allocator) {
	comptime_src := `
class Pair(val a: Int, val b: Int):
	def sum: Int = a + b

def buildTableSum(limit: Int): Int =
	val buf = new Array[Int](limit)
	var i = 0
	while i < limit do
		buf(i) = (i + 1) * (i + 1)
		i += 1
	var total = 0
	var j = 0
	while j < limit do
		total += buf(j)
		j += 1
	total

// Evaluated at compile time on the VM -> serialized into ConstantPool!
val SQUARES_10: Int = buildTableSum(10) // 385
val BASE_PAIR: Pair = Pair(SQUARES_10, 15) // Pair(385, 15) -> sum = 400

// Runtime def loads precomputed constants via PushConst
def scaleRuntime(factor: Int): Int =
	val bonus = comptime:
		var p = 1
		var k = 1
		while k <= 5 do
			p = p * k
			k += 1
		p
	BASE_PAIR.sum * factor + bonus

@main def runComptimeTest(): Unit =
	println(s"comptime: sq=$SQUARES_10 out=${scaleRuntime(3)}")
`
	toks := tokens.lex(comptime_src, arena)
	defer free(toks)
	p := parser.init_parser(toks, arena)
	prog := parser.parse_st_program(p)
	emitter := compile.compile_st_program(prog, arena)
	bytecode, label_map := inst.resolve_labels_with_map(emitter.code[:], arena, emitter.consts[:])
	defer delete(label_map)

	utils.my_assert(len(emitter.consts) >= 3, "Expected compile-time constants in constant pool")
	has_push_const := false
	for bc in bytecode {
		if bc.opcode == .PushConst {
			has_push_const = true
			break
		}
	}
	utils.my_assert(has_push_const, "Expected PushConst instruction in emitted bytecode")

	state := vm.VM {
		program    = bytecode,
		methods    = label_map,
		const_pool = emitter.consts[:],
	}
	vm.run_vm(&state, arena)
}

test_language_parity_features :: proc(base: string, arena: mem.Allocator) {
	// Write a multi-package library exercising selective & member imports (`import lib.{...}`, `import lib.Signal.*`)
	_ = os.make_directory(utils.path_join(base, "lib", arena))
	lib_src := `
package lib

trait Describable:
	def describe: String
	def tag(): String = "desc"

case class Endpoint(host: String = "127.0.0.1", port: Int = 8080) extends Describable:
	override def describe: String = s"$host:$port"

enum Signal extends Describable:
	case Pulse(strength: Int = 1)
	case Wave(freq: Int, label: String)
	case Silence

	override def describe: String = this match
		case Pulse(s)   => s"pulse($s)"
		case Wave(f, l) => s"wave($f,$l)"
		case Silence    => "silence"

def clampVal(v: Int, lo: Int = 0, hi: Int = 100): Int =
	if v < lo then lo
	else if v > hi then hi
	else v
`
	_ = os.write_entire_file(utils.path_join(base, "lib/lib.st", arena), transmute([]u8)lib_src)

	parity_main := `
package main

import lib.{Endpoint as Ep, Signal, Describable, clampVal}
import lib.Signal.*

// 1. User generics, type aliases, traits, case classes, and enum methods
type AssocList[K, V] = List[(K, V)]
type IntTransform = Int => Int

trait Measurable[T]:
	def measure: Int
	def scaled(factor: Int = 2): Int = measure * factor

class Box[T](var value: T):
	def map[U](fn: T => U): Box[U] = Box[U](fn(value))

case class Vec2(x: Double = 0.0, y: Double = 0.0) extends Measurable[Double]:
	override def measure: Int = (x + y).toInt

object Vec2:
	def unitX: Vec2 = Vec2(x = 1.0)

enum Term:
	case Const(v: Int)
	case Add(l: Term, r: Term)
	case Neg(inner: Term)

	def simplify: Term = this match
		case Term.Add(Term.Const(0), r) | Term.Add(r, Term.Const(0)) => r.simplify
		case Term.Add(Term.Const(a), Term.Const(b))                  => Term.Const(a + b)
		case Term.Neg(Term.Neg(x))                                   => x.simplify
		case Term.Neg(Term.Const(a))                                 => Term.Const(-a)
		case Term.Add(l, r) =>
			val sl = l.simplify
			val sr = r.simplify
			(sl, sr) match
				case (Term.Const(a), Term.Const(b)) => Term.Const(a + b)
				case _                              => Term.Add(sl, sr)
		case other => other

	def eval: Int = this match
		case Term.Const(v)  => v
		case Term.Add(l, r) => l.eval + r.eval
		case Term.Neg(x)    => -x.eval

import Term.*

def swapTuple[A, B](pair: (A, B)): (B, A) = (pair._2, pair._1)

def classifyChar(ch: Char): String =
	ch match
		case ' ' | '\t' | '\n' | '\r' => "ws"
		case '+' | '-' | '*' | '/'    => "op"
		case d if d >= '0' && d <= '9' => "digit"
		case _                        => "other"

def firstNegativeIdx(arr: Array[Int]): Int =
	for i <- 0 until arr.length do
		if arr(i) < 0 then
			return 1000 + (if arr(i) < -100 then return i else i)
	-1

def describeAny(item: Describable): String =
	item match
		case Ep(h, 9000) => s"admin@$h"
		case e: Ep       => s"ep:${e.describe}:${e.tag()}"
		case s: Signal   => s"sig:${s.describe}"
		case _           => "?"

// Compile-time evaluated tuple + case class + bitwise table!
val COMPTIME_HEADER: (Int, Vec2) = (0xFF & 0b1010_1111, Vec2(3.0, 4.0).copy(y = 7.0))

@main def runParitySuite(): Unit =
	// Generics & explicit type args
	val b1 = new Box[Int](21)
	val b2 = b1.map[Int](_ * 2)
	assert(b2.value == 42, "Generic Box.map with placeholder lambda failed")

	// Tuples & nested destructuring
	val swapped = swapTuple[Int, String]((7, "seven"))
	val (label, num) = swapped
	assert(label == "seven" && num == 7, "Tuple swap & destructuring failed")
	val (ctMask, Vec2(cx, cy)) = COMPTIME_HEADER
	assert(ctMask == 0xAF && cx == 3.0 && cy == 7.0, "Comptime tuple/case-class destructuring failed")

	// case class structural ==, toString, copy, default & named args, trait defaults
	val v1 = Vec2(1.5, 2.5)
	val v2 = Vec2(y = 2.5, x = 1.5)
	val v3 = v1.copy(x = 10.5)
	assert(v1 == v2 && v1 != v3, "case class structural equality failed")
	assert(v1.toString == "Vec2(1.5, 2.5)", "case class toString failed")
	assert(v3.measure == 13 && v3.scaled() == 26 && v3.scaled(factor = 3) == 39, "Trait default & named args failed")
	assert(Vec2.unitX == Vec2(1.0, 0.0), "Companion object + default ctor arg failed")

	// Fixed-width numerics, hex/binary/L literals, bitwise & shift ops, all compound assignments
	val hexMask: Long = 0xDEAD_BEEFL
	val highBit: Long = 0x8000_0000_0000_0000L
	assert((highBit >>> 60) == 8L, "Unsigned right shift >>> on 64-bit Long failed")
	assert((0xFF).toByte == -1 && (-1).toUInt == 0xFFFF_FFFFL, "Fixed-width toByte/toUInt failed")
	assert((hexMask ^ 0xDEAD_0000L) == 0xBEEFL, "Bitwise XOR failed")
	var bits = 0b0011
	bits |= 0b1100
	bits &= 0b1010
	bits ^= 0b0011
	bits <<= 2
	bits >>= 1
	assert(bits == 18 && (~0) == -1, "Compound bitwise/shift ops failed")

	// Variadic List(...) & Array(...), placeholder lambdas, Option methods
	val nums = List(1, 2, 3, 4, 5)
	val evensDoubled = nums.filter(_ % 2 == 0).map(_ * 10)
	val total = nums.fold(0, _ + _)
	assert(evensDoubled == List(20, 40) && total == 15, "List literal & placeholder lambdas failed")
	val foundOpt = nums.find(_ > 3).map(_ + 100)
	val missOpt = nums.find(_ > 99).map(_ + 100)
	assert(foundOpt == Some(104) && foundOpt.getOrElse(-1) == 104 && missOpt == None && missOpt.getOrElse(-1) == -1, "Option combinators failed")

	val arr = Array(10, 20, -5, 40)
	arr(0) *= 3
	arr(1) += 5
	arr(3) /= 8
	arr(3) %= 3
	assert(arr(0) == 30 && arr(1) == 25 && arr(3) == 2, "Array literal & indexed compound assignments failed")

	// Deep nested patterns, or-patterns, guards, list :: patterns, enum methods, imported enum cases
	val expr = Add(Add(Const(0), Neg(Neg(Const(12)))), Add(Const(3), Const(5)))
	val simp = expr.simplify
	assert(simp == Const(20) && simp.eval == 20, "Nested ADT simplify/eval inside enum failed")
	assert(classifyChar('\t') == "ws" && classifyChar('+') == "op" && classifyChar('7') == "digit" && classifyChar('z') == "other", "Or-patterns & guards failed")

	val listScore = nums match
		case a :: b :: rest if a + b == 3 => rest.fold(0, _ + _)
		case _                            => -1
	assert(listScore == 12, "Cons pattern a :: b :: rest with guard failed")

	// Selective & wildcard cross-package imports + typed trait match
	val ep1 = Ep(port = 9000)
	val ep2 = Ep("10.0.0.1", 443)
	val sig = Pulse()
	assert(describeAny(ep1) == "admin@127.0.0.1", "Selective alias + case class pattern failed")
	assert(describeAny(ep2) == "ep:10.0.0.1:443:desc", "Typed trait pattern & default trait method failed")
	assert(describeAny(sig) == "sig:pulse(1)", "Wildcard imported enum case & enum override method failed")
	assert(clampVal(150) == 100 && clampVal(-5, lo = -2) == -2, "Selective function import with default/named args failed")

	// Ranges, for guards, multi-generator for-yield, early return, break & continue
	assert(firstNegativeIdx(arr) == 1002, "Early return with mid-expression stack unwinding failed")
	val pairs: AssocList[Int, Int] =
		for
			i <- 1 to 3
			j <- 1 to 3
			if i < j
		yield (i, i * 10 + j)
	assert(pairs == List((1, 12), (1, 13), (2, 23)), "Multi-generator indented for-yield failed")

	var sumGuard = 0
	for x <- Array(0, 3, 0, 5, 99, 7) if x != 0 do
		if x == 5 then continue
		if x == 99 then break
		sumGuard += x
	assert(sumGuard == 3, "Array for-guard with continue/break failed")

	var nullRef: Box[Int] = null
	assert(nullRef == null, "null literal check failed")

	println("parity: all 5 buckets verified")
`
	main_path := utils.path_join(base, "parity_main.st", arena)
	star_path := utils.path_join(base, "parity_main.star", arena)
	_ = os.write_entire_file(main_path, transmute([]u8)parity_main)

	// Compile to portable `.star` archive AND execute directly from the `.star` bundle!
	written := compile.compile_to_star(main_path, star_path, arena)
	utils.my_assert(written == star_path, "Parity .star output path mismatch")

	bundle := compile.load_or_compile_target(star_path, arena)
	defer delete(bundle.methods)

	state := vm.VM {
		program    = bundle.bytecode,
		methods    = bundle.methods,
		const_pool = bundle.consts,
	}
	vm.run_vm(&state, arena)
}

test_stdio_handles :: proc(base: string, arena: mem.Allocator) {
	stdio_src := `
import std.io.StdIn.{readInt, readDouble, readBoolean}

def pipeSummary(in: StdIn, out: StdOut): Unit =
	val greeting = in.readLine("Name> ")
	val count = readInt()
	val rate = readDouble()
	val active = readBoolean()
	val w1 = in.readWord()
	val n1 = in.nextInt()
	val n2 = in.nextInt()
	val restLine = in.readLine() // consumes trailing newline after nextInt
	val optLine = in.readLineOpt()
	val eofLine = in.readLineOpt()

	out.printf("user=%s count=%+d rate=%.2f active=%t words=%s:%d\n", greeting, count, rate, active, w1, n1 + n2)
	out.printf("opt=%s eof=%t done=%t\n", optLine.getOrElse("none"), eofLine.isEmpty, in.eof)

@main def runStdioTest(): Unit =
	// 1. Concrete handles as first-class values + typed pattern matching
	val inHandle: Any = Console.in
	val outHandle: StdOut = Console.out
	val tag = inHandle match
		case s: StdIn => s.toString
		case _        => "other"
	assert(tag == "StdIn(buffer)" || tag == "StdIn", "StdIn runtime type check failed")

	// 2. Buffered StdOut + StdIn stream consumption
	outHandle.setBuffered(true)
	pipeSummary(StdIn, outHandle)
	outHandle.flush()

	// 3. In-memory StdIn.fromString & StdOut.buffer handles for fancy operations
	val memIn = StdIn.fromString("A\u03bb99\nalpha\nbeta\ngamma")
	assert(memIn.peekCharOpt() == Some('A'), "peekCharOpt failed")
	assert(memIn.readChar() == 'A', "readChar ASCII failed")
	assert(memIn.readChar() == '\u03bb', "readChar UTF-8 failed")
	assert(memIn.readN(2) == "99", "readN failed")
	val _nl = memIn.readByte()
	val remLines = memIn.readLines()
	assert(remLines == List("alpha", "beta", "gamma"), "readLines failed")
	assert(!memIn.hasNext && memIn.eof, "EOF state after readLines failed")

	val memOut = StdOut.buffer()
	memOut.printf("%-6s|%04X|%b|", "hex", 255, 5)
	memOut.printJoined(List(10, 20, 30), ",")
	memOut.writeByte(33) // '!'
	memOut.writeBytes(Array(65, 66)) // "AB"
	assert(memOut.output == "hex   |00FF|101|10,20,30!AB", s"StdOut.buffer mismatch: ${memOut.output}")
	assert(memOut.size == 27, "StdOut.buffer size mismatch")

	val ansi = StdOut.styled("ok", "bold,green")
	assert(ansi == "\u001b[1;32mok\u001b[0m", "ANSI styled output mismatch")
	memOut.clear()
	assert(memOut.output == "" && memOut.size == 0, "StdOut.buffer clear failed")

	printf("stdio: verified (%s)\n", StdOut.format("%03d", 7))
`
	io_path := utils.path_join(base, "stdio_test.st", arena)
	io_star := utils.path_join(base, "stdio_test.star", arena)
	_ = os.write_entire_file(io_path, transmute([]u8)stdio_src)

	_ = compile.compile_to_star(io_path, io_star, arena)
	bundle := compile.load_or_compile_target(io_star, arena)
	defer delete(bundle.methods)

	canned_input := "Ada\r\n42\n3.14159\nyes\ntoken 15 27\nlast-line"
	state := vm.VM {
		program        = bundle.bytecode,
		methods        = bundle.methods,
		const_pool     = bundle.consts,
		stdin_override = canned_input,
		capture_stdout = true,
	}
	state.keep_alive_after_halt = true
	vm.run_vm(&state, arena)
	captured := string(state.captured_stdout[:])
	expected := "Name> user=Ada count=+42 rate=3.14 active=true words=token:42\nopt=last-line eof=true done=true\nstdio: verified (007)\n"
	utils.my_assert(captured == expected, "Captured StdOut output did not match expected stream")
	delete(state.captured_stdout)
	state.captured_stdout = {}
	state.keep_alive_after_halt = false
	vm.destroy_vm_state(&state)
	fmt.println("stdio: handles verified")
}

test_math_module :: proc(base: string, arena: mem.Allocator) {
	math_src := `
import std.math.*
import std.math as m

val CT_HYPOT = comptime Math.hypot(3.0, 4.0)
val CT_SIN90 = comptime sin(Pi / 2.0)

@main def runMathTest(): Unit =
	assert(CT_HYPOT == 5.0, "comptime Math.hypot failed")
	assert(abs(CT_SIN90 - 1.0) < 1e-12, "comptime sin(Pi/2) failed")

	// Type-preserving Int vs Double primitives
	val ai: Any = Math.abs(-42)
	val ad: Any = Math.abs(-42.5)
	assert((ai match { case _: Int => true; case _ => false }) && ai == 42, "Math.abs(Int) failed")
	assert((ad match { case _: Double => true; case _ => false }) && ad == 42.5, "Math.abs(Double) failed")
	assert(min(-5, 3) == -5 && max(-5, 3) == 3, "Int min/max failed")
	assert(min(2.5, 1.25) == 1.25 && max(2.5, 1.25) == 2.5, "Double min/max failed")
	assert(clamp(15, 0, 10) == 10 && clamp(-3, 0, 10) == 0, "Int clamp failed")
	assert(clamp(1.5, 0.0, 1.0) == 1.0, "Double clamp failed")
	assert(signum(-99) == -1 && signum(0) == 0 && signum(8) == 1, "Int signum failed")
	assert(signum(-3.5) == -1.0 && signum(3.5) == 1.0, "Double signum failed")

	// Roots, powers, logs, trig, hyperbolics, & angles
	assert(abs(cbrt(-27.0) - (-3.0)) < 1e-12, "cbrt(-27) failed")
	assert(pow(2.0, 10.0) == 1024.0 && powInt(3, 5) == 243, "pow/powInt failed")
	assert(abs(log(E) - 1.0) < 1e-12 && abs(log10(1000.0) - 3.0) < 1e-12 && abs(log2(64.0) - 6.0) < 1e-12, "logs failed")
	assert(abs(toDegrees(Pi) - 180.0) < 1e-12 && abs(toRadians(180.0) - Pi) < 1e-12, "angle conversion failed")
	assert(abs(atan2(1.0, 1.0) - (Pi / 4.0)) < 1e-12, "atan2 failed")
	assert(abs(cosh(0.0) - 1.0) < 1e-12 && abs(sinh(0.0)) < 1e-12 && abs(tanh(0.0)) < 1e-12, "hyperbolics failed")

	// Rounding (including IEEE ties-to-even rint & half-up round) + NaN/Inf predicates
	assert(floor(3.7) == 3.0 && ceil(3.2) == 4.0 && trunc(-3.7) == -3.0, "floor/ceil/trunc failed")
	assert(rint(2.5) == 2.0 && rint(3.5) == 4.0, "rint ties-to-even failed")
	assert(round(2.5) == 3 && round(-0.5) == 0 && round(-2.6) == -3, "round failed")
	assert(copySign(5.0, -1.0) == -5.0 && fma(3.0, 4.0, 2.0) == 14.0 && lerp(10.0, 20.0, 0.25) == 12.5, "copySign/fma/lerp failed")
	assert(isNaN(m.NaN) && isInfinite(m.PositiveInfinity) && !isFinite(m.NegativeInfinity) && isFinite(42.0), "NaN/Inf checks failed")

	// Floor division/mod, number theory, & bit intrinsics
	assert(floorDiv(-7, 3) == -3 && floorMod(-7, 3) == 2, "floorDiv/floorMod failed")
	assert(gcd(-48, 18) == 6 && lcm(12, 18) == 36, "gcd/lcm failed")
	assert(bitCount(0b101101) == 4 && trailingZeros(40) == 3 && highestOneBit(19) == 16 && lowestOneBit(12) == 4, "bit helpers failed")

	// Seeded deterministic PRNG
	Math.setSeed(12345L)
	val r1 = Math.random()
	val r2 = Math.randomInt(100)
	val r3 = Math.randomBetween(10, 20)
	Math.setSeed(12345L)
	assert(r1 == Math.random() && r2 == Math.randomInt(100) && r3 == Math.randomBetween(10, 20), "Seeded PRNG determinism failed")
	assert(r1 >= 0.0 && r1 < 1.0 && r2 >= 0 && r2 < 100 && r3 >= 10 && r3 < 20, "PRNG bounds failed")

	println("math: module verified")
`
	m_path := utils.path_join(base, "math_test.st", arena)
	m_star := utils.path_join(base, "math_test.star", arena)
	_ = os.write_entire_file(m_path, transmute([]u8)math_src)

	_ = compile.compile_to_star(m_path, m_star, arena)
	bundle := compile.load_or_compile_target(m_star, arena)
	defer delete(bundle.methods)

	state := vm.VM {
		program    = bundle.bytecode,
		methods    = bundle.methods,
		const_pool = bundle.consts,
	}
	vm.run_vm(&state, arena)
}

test_stdlib_foundations_and_collections :: proc(base: string, arena: mem.Allocator) {
	p1_src := `
import std.bytes as bytesMod
import std.collections.{Map, MutableMap, Set, MutableSet, ArrayBuffer}
import std.errors.{IoError, NetError}

case class Coord(x: Int, y: Int)

val CT_MAP = Map(("alpha", 10), ("beta", 20))
val CT_SET = Set("let", "if", "match")
val CT_MAGIC = comptime Bytes.fromHex("0xCAFE").unwrap

def parsePort(raw: String): Result[Int, IoError] =
	raw.toIntOpt match
		case Some(p) if p > 0 && p <= 65535 => Ok(p)
		case Some(_)                        => Err(IoError.InvalidData("port out of range"))
		case None                           => Err(IoError.InvalidData("not an integer"))

@main def runPhase1Test(): Unit =
	// 1. Result, IoError / NetError, & non-panicking String parsers
	val okPort = parsePort(" 8080 ")
	val badPort = parsePort("99999")
	val nanPort = parsePort("nope")
	assert(okPort.isOk && okPort.unwrap == 8080, "Result Ok failed")
	assert(badPort.isErr && badPort.unwrapErr.kind == "InvalidData", "Result Err kind failed")
	assert(nanPort.map(_ * 2).getOrElse(-1) == -1, "Result map/getOrElse on Err failed")
	assert(okPort.flatMap(p => Result.Ok(p + 1)).toOption == Some(8081), "Result flatMap/toOption failed")
	assert(badPort.fold(e => e.message, v => v.toString) == "port out of range", "Result fold failed")
	val anyRes: Any = okPort
	assert((anyRes match { case _: Result => true; case _ => false }), "Result IsType failed")
	val netErr = NetError.ConnectionRefused("127.0.0.1:9000")
	assert(netErr.kind == "ConnectionRefused" && netErr.message == "127.0.0.1:9000", "NetError failed")
	assert("3.25".toDoubleOpt == Some(3.25) && "bad".toDoubleOpt == None, "toDoubleOpt failed")
	assert("yes".toBooleanOpt == Some(true) && "0".toBooleanOpt == Some(false) && "maybe".toBooleanOpt == None, "toBooleanOpt failed")

	// 2. Native Bytes, hex, UTF-8 validation, & endian binary I/O
	assert(CT_MAGIC.length == 2 && CT_MAGIC(0) == 0xCA && CT_MAGIC(1) == 0xFE, "comptime Bytes failed")
	val pkt = bytesMod.alloc(24)
	pkt.writeU16BE(0, 0x1234)
	pkt.writeI32LE(2, -123456)
	pkt.writeI64BE(6, 0x0102030405060708L)
	pkt.writeF64LE(14, 6.25)
	pkt(22) = 10
	pkt(22) += 5
	assert(pkt.readU16BE(0) == 0x1234, "Bytes U16BE failed")
	assert(pkt.readI32LE(2) == -123456, "Bytes I32LE failed")
	assert(pkt.readI64BE(6) == 0x0102030405060708L, "Bytes I64BE failed")
	assert(pkt.readF64LE(14) == 6.25 && pkt(22) == 15, "Bytes F64LE / compound index failed")

	val utfBytes = Bytes.fromString("Hi!")
	assert(utfBytes.toHex == "486921" && utfBytes.decodeUtf8 == Ok("Hi!"), "Bytes UTF-8/hex failed")
	val badUtf = Bytes(0xFF, 0xFE)
	assert(badUtf.decodeUtf8.isErr && Bytes.fromHex("zz").isErr, "Invalid UTF-8/hex error check failed")

	// 3. Immutable & Mutable Maps (including structural case-class & tuple keys)
	assert(CT_MAP("alpha") == 10 && CT_MAP.get("gamma") == None, "comptime Map failed")
	val m2 = CT_MAP.updated("gamma", 30).removed("alpha")
	assert(m2 == Map(("gamma", 30), ("beta", 20)), "Immutable Map order-independent == failed")

	val grid = MutableMap.empty[Coord, Int]
	grid(Coord(1, 2)) = 7
	grid(Coord(1, 2)) += 8
	grid.put(Coord(3, 4), 25)
	assert(grid(Coord(1, 2)) == 15 && grid.size == 2, "MutableMap case-class key failed")
	var pairSum = 0
	for (c, v) <- grid do
		pairSum += (c.x + c.y) * v
	assert(pairSum == (3 * 15 + 7 * 25), "Map for-destructuring failed")

	// 4. Immutable & Mutable Sets + ArrayBuffer
	assert(CT_SET.contains("match") && !CT_SET("while"), "comptime Set failed")
	val sUnion = Set(1, 2, 3).union(Set(3, 4))
	val sInter = sUnion.intersect(Set(2, 4, 9))
	assert(sUnion == Set(4, 3, 2, 1) && sInter == Set(2, 4), "Set union/intersect failed")
	val ms = MutableSet(10, 20)
	assert(ms.add(30) && !ms.add(10) && ms.remove(20) && ms == Set(10, 30), "MutableSet failed")

	val ab = ArrayBuffer(30, 10, 20)
	ab.append(5)
	ab.insert(1, 15)
	assert(ab.removeAt(0) == 30 && ab.sorted.toList == List(5, 10, 15, 20), "ArrayBuffer ops failed")

	// 5. Rich String, Char, & Sequence combinators
	assert("  Hello, StOck!  ".trim.toLowerCase.replace("stock", "world") == "hello, world!", "String chain failed")
	assert("a,b,c".split(",") == List("a", "b", "c") && "7".padLeft(3, '0') == "007", "String split/padLeft failed")
	assert('f'.isHexDigit && 'f'.asDigit == Some(15) && 'a'.toUpper == 'A', "Char helpers failed")

	val nums = List(5, 1, 4, 1, 3, 2)
	assert(nums.distinct.sorted == List(1, 2, 3, 4, 5) && nums.sum == 16, "Seq distinct/sorted/sum failed")
	val (evens, odds) = nums.distinct.partition(_ % 2 == 0)
	assert(evens == List(4, 2) && odds == List(5, 1, 3), "Seq partition failed")
	val grouped = List("ant", "ape", "bat").groupBy(w => w.charAt(0))
	assert(grouped('a') == List("ant", "ape") && grouped('b') == List("bat"), "Seq groupBy failed")
	assert(List(1, 2, 3).mkString("[", ";", "]") == "[1;2;3]", "Seq mkString/3 failed")

	// 6. Mark-and-sweep GC stress loop (triggers multiple collections while preserving live state)
	val survivor = MutableMap(("total", 0))
	for i <- 0 until 6000 do
		val tmpList = List(i, i + 1, i + 2).map(_ * 2)
		val tmpTuple = (tmpList.head, Ok(i))
		survivor("total") += tmpTuple._1 / 2
	assert(survivor("total") == (5999 * 6000) / 2, "GC stress loop corrupted live state")

	println("phase1: foundations & collections verified")
`
	p1_path := utils.path_join(base, "phase1_test.st", arena)
	p1_star := utils.path_join(base, "phase1_test.star", arena)
	_ = os.write_entire_file(p1_path, transmute([]u8)p1_src)

	_ = compile.compile_to_star(p1_path, p1_star, arena)
	bundle := compile.load_or_compile_target(p1_star, arena)
	defer delete(bundle.methods)

	state := vm.VM {
		program    = bundle.bytecode,
		methods    = bundle.methods,
		const_pool = bundle.consts,
	}
	vm.run_vm(&state, arena)
}

test_stdlib_utils_fs_sys_time :: proc(base: string, arena: mem.Allocator) {
	p2_src := `
import std.collections.{Deque, PriorityQueue, Map, ArrayBuffer}
import std.text.{StringBuilder}
import std.regex.{Regex}
import std.path.{Path}
import std.fs.{Fs, SeekFrom}
import std.os.{Sys}
import std.process.{Process}
import std.time.{Time, DateTime}

val CT_KV_RE = comptime Regex.compile("([a-z]+)=([0-9]+)", "i").unwrap
val CT_NORM_PATH = comptime Path.join("alpha", "beta", "../gamma/archive.tar.gz")
val CT_DT = comptime DateTime.parseIso8601("2026-12-06T15:02:44.250-05:00").unwrap

def testDeferEarlyReturn(log: ArrayBuffer[String], triggerEarly: Boolean): Int =
	defer log.append("fn-exit")
	val blockVal = {
		defer log.append("inner-1")
		defer log.append("inner-2")
		if triggerEarly then
			return 77
		10
	}
	log.append("after-block")
	blockVal + 5

@main def runPhase2Test(cliArgs: List[String]): Unit =
	// 1. CLI args & @main(args)
	assert(cliArgs == List("--mode=fast", "target.txt") && Sys.args == cliArgs, "CLI args mismatch")

	// 2. Block-scoped defer (normal exit, early return, break, continue)
	val log1 = ArrayBuffer.empty[String]
	val rNorm = testDeferEarlyReturn(log1, false)
	assert(rNorm == 15 && log1.toList == List("inner-2", "inner-1", "after-block", "fn-exit"), "defer normal flow failed")

	val log2 = ArrayBuffer.empty[String]
	val rEarly = testDeferEarlyReturn(log2, true)
	assert(rEarly == 77 && log2.toList == List("inner-2", "inner-1", "fn-exit"), "defer early return failed")

	val loopLog = ArrayBuffer.empty[String]
	for i <- 0 until 4 do
		defer loopLog.append("iter-" + i.toString)
		if i == 1 then continue
		if i == 2 then break
		loopLog.append("body-" + i.toString)
	assert(loopLog.toList == List("body-0", "iter-0", "iter-1", "iter-2"), "defer loop break/continue failed")

	// 3. Deque, PriorityQueue, & StringBuilder
	val dq = Deque(20, 30)
	dq.pushFront(10).pushBack(40)
	assert(dq.size == 4 && dq.peekFront == 10 && dq.peekBack == 40, "Deque push/peek failed")
	assert(dq.popFront() == 10 && dq.popBack() == 40 && dq.toList == List(20, 30), "Deque pop failed")
	for k <- 0 until 20 do dq.pushBack(k * 10)
	dq(0) = 999
	assert(dq(0) == 999 && dq.size == 22, "Deque ring-buffer growth / indexing failed")

	val minPq = PriorityQueue(40, 10, 30, 20)
	minPq.push(5)
	assert(minPq.peek == 5 && minPq.toList == List(5, 10, 20, 30, 40) && minPq.size == 5, "Min PriorityQueue failed")
	assert(minPq.pop() == 5 && minPq.drainToList() == List(10, 20, 30, 40) && minPq.isEmpty, "PriorityQueue drain failed")

	val maxPq = PriorityQueue.max(3, 9, 1, 7)
	assert(maxPq.drainToList() == List(9, 7, 3, 1), "Max PriorityQueue failed")

	val customPq = PriorityQueue.withComparator((a: (String, Int), b: (String, Int)) => a._2 - b._2)
	customPq.push(("low", 50)).push(("urgent", 1)).push(("mid", 10))
	assert(customPq.pop()._1 == "urgent" && customPq.pop()._1 == "mid", "Custom comparator PriorityQueue failed")

	val sb = StringBuilder("Hi")
	sb.append(", ").append("StOck").appendChar('!').appendLine().append(2026)
	assert(sb.toString == "Hi, StOck!\n2026" && sb.length == 15, "StringBuilder failed")

	// 4. Regex (including comptime .star serialization)
	assert(Regex.compile("[unclosed").isErr, "Invalid Regex should return Err")
	assert(CT_KV_RE.isMatch("ID=42") && !CT_KV_RE.isFullMatch("prefix ID=42"), "Comptime Regex match failed")
	CT_KV_RE.findFirst("user Name=99!") match
		case Some(RegexMatch(m, st, en, gs)) =>
			assert(m == "Name=99" && st == 5 && en == 12 && gs == List("Name", "99"), "RegexMatch fields failed")
		case None =>
			assert(false, "Regex findFirst expected match")
	assert(CT_KV_RE.replaceAll("a=1, b=22", "$1:$2") == "a:1, b:22", "Regex replaceAll capture expansion failed")
	val wsRe = Regex.compile("[ ,;]+").unwrap
	assert(wsRe.split("one, two;three four") == List("one", "two", "three", "four"), "Regex split failed")

	// 5. Path & Fs + streaming File handles
	assert(CT_NORM_PATH == "alpha/gamma/archive.tar.gz", "Comptime Path.join failed")
	assert(Path.stem(CT_NORM_PATH) == "archive.tar" && Path.ext(CT_NORM_PATH) == ".gz", "Path stem/ext failed")
	assert(Path.withExt("src/main.st", "star") == "src/main.star", "Path.withExt failed")
	assert(Path.rel("/a/b", "/a/b/c/d.txt") == Ok("c/d.txt"), "Path.rel failed")

	val tmpDir = Fs.createTempDir("stock-test-").unwrap
	defer { val _ = Fs.removeAll(tmpDir) }

	val subDir = Path.join(tmpDir, "nested")
	assert(Fs.mkdirAll(subDir).isOk && Fs.isDir(subDir), "Fs.mkdirAll/isDir failed")

	val txtFile = Path.join(subDir, "notes.txt")
	assert(Fs.writeString(txtFile, "line1\nline2\n").isOk, "Fs.writeString failed")
	assert(Fs.appendString(txtFile, "line3\n").isOk, "Fs.appendString failed")
	assert(Fs.readLines(txtFile) == Ok(List("line1", "line2", "line3")), "Fs.readLines failed")

	val binPath = Path.join(subDir, "stream.dat")
	{
		val f = Fs.open(binPath, "w+").unwrap
		defer { val _ = f.close() }
		val _ = f.printf("hdr:%04d\n", 42)
		val _ = f.write("payload\n")
		val _ = f.flush()
		assert(f.seek(0, SeekFrom.Start) == Ok(0L), "File.seek Start failed")
		assert(f.readLineOpt() == Ok(Some("hdr:0042")), "File.readLineOpt 1 failed")
		assert(f.readLineOpt() == Ok(Some("payload")), "File.readLineOpt 2 failed")
		assert(f.readLineOpt() == Ok(None), "File.readLineOpt EOF failed")
	}

	Fs.stat(txtFile) match
		case Ok(FileStat(name, _, sz, _, isD, isF, _, _)) =>
			assert(name == "notes.txt" && sz == 18L && !isD && isF, "Fs.stat mismatch")
		case Err(e) =>
			assert(false, e.message)

	val copyPath = Path.join(tmpDir, "copied.txt")
	assert(Fs.copy(txtFile, copyPath).isOk && Fs.readString(copyPath) == Ok("line1\nline2\nline3\n"), "Fs.copy failed")
	assert(Fs.walkDir(tmpDir).unwrap.length >= 3, "Fs.walkDir failed")
	assert(Fs.glob(Path.join(subDir, "*.txt")).unwrap.length == 1, "Fs.glob failed")
	assert(Fs.readString(Path.join(tmpDir, "missing.nope")).unwrapErr.kind == "NotFound", "IoError.NotFound failed")

	// 6. Sys, Process, & Time / DateTime
	assert(Sys.os.length > 0 && Sys.arch.length > 0 && Sys.cpuCount >= 1 && Sys.pid > 0, "Sys host props failed")
	val _ = Sys.setEnv("STOCK_TEST_ENV", "hello_env")
	assert(Sys.env("STOCK_TEST_ENV") == Some("hello_env"), "Sys.setEnv/env failed")
	val _ = Sys.unsetEnv("STOCK_TEST_ENV")
	assert(Sys.envOrElse("STOCK_TEST_ENV", "fallback") == "fallback", "Sys.unsetEnv/envOrElse failed")

	Process.run(List("sh", "-c", "tr a-z A-Z"), None, Map(("STOCK_SUB", "1")), "stock pipe") match
		case Ok(ProcessResult(code, outStr, _)) =>
			assert(code == 0 && outStr == "STOCK PIPE", "Process.run stdin/stdout failed")
		case Err(e) =>
			assert(false, e.message)

	val child = Process.spawn(List("sh", "-c", "read msg; printf 'ack:%s' \"$msg\"")).unwrap
	val _ = child.stdin.writeLine("ping")
	val _ = child.stdin.close()
	val childOut = child.stdout.readString().unwrap
	val _ = child.stdout.close()
	val _ = child.stderr.close()
	assert(child.wait() == Ok(0) && childOut == "ack:ping", "Process.spawn piped IPC failed")

	assert(CT_DT.year == 2026 && CT_DT.month == 12 && CT_DT.offsetMinutes == -300, "Comptime DateTime parse failed")
	assert(CT_DT.toIso8601 == "2026-12-06T15:02:44.250-05:00", "DateTime.toIso8601 round-trip failed")
	val (measuredVal, elapsedMs) = Time.measure(() => {
		Time.sleepMs(2)
		1234
	})
	assert(measuredVal == 1234 && elapsedMs >= 1.0 && Time.unixMillis > 1700000000000L, "Time.measure/sleepMs failed")

	println("phase2: utils, defer, fs, sys, process, & time verified")
`
	p2_path := utils.path_join(base, "phase2_test.st", arena)
	p2_star := utils.path_join(base, "phase2_test.star", arena)
	_ = os.write_entire_file(p2_path, transmute([]u8)p2_src)

	_ = compile.compile_to_star(p2_path, p2_star, arena)
	bundle := compile.load_or_compile_target(p2_star, arena)
	defer delete(bundle.methods)

	cli_args := []string{"--mode=fast", "target.txt"}
	state := vm.VM {
		program      = bundle.bytecode,
		methods      = bundle.methods,
		const_pool   = bundle.consts,
		program_args = cli_args,
	}
	vm.run_vm(&state, arena)
}




