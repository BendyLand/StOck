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
	defer free(arena)
	allocator := virtual.arena_allocator(arena)
	defer virtual.arena_free_all(arena)
	defer virtual.arena_destroy(arena)	
	defer ast.free_allocated_dyn_arrs()
	defer compile.free_allocated_dyn_arrs()
	defer inst.free_allocated_dyn_arrs()
	defer vm.free_allocated_dyn_arrs()
	defer parser.free_allocated_dyn_arrs()
	defer tokens.free_allocated_dyn_arrs()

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
		"examples/example13.st", "examples/example14.st",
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
	base := "/tmp/stock_pkg_test"
	_ = os.make_directory(base)
	_ = os.make_directory("/tmp/stock_pkg_test/core")
	_ = os.make_directory("/tmp/stock_pkg_test/graph")
	_ = os.make_directory("/tmp/stock_pkg_test/app")

	// 1. Shared diamond dependency `package core`
	write_temp_file("/tmp/stock_pkg_test/core/core.st", `package core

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
	write_temp_file("/tmp/stock_pkg_test/graph/nodes.st", `package graph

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

	write_temp_file("/tmp/stock_pkg_test/graph/shadow.st", `package graph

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
	write_temp_file("/tmp/stock_pkg_test/app/main.st", `package main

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
	for target in ([]string{"/tmp/stock_pkg_test/app/main.st", "/tmp/stock_pkg_test/app"}) {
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
	write_temp_file("/tmp/stock_pkg_test/unquoted_main.st", `package main

import core
using import graph

@main def runUsing(): Unit =
	val sb = ShadowBox(100)
	println(s"using=${sb.compute(5)} coreInits=${core.initCount}")
`)
	{
		emitter := compile.compile_file("/tmp/stock_pkg_test/unquoted_main.st", arena)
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

