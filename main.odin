package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"

import "ast"
import "compile"
import "instructions"
import "parser"
import "tests"
import "tokens"
import "utils"
import "vm"

run_file :: proc(filepath: string, show_bytecode: bool) {
	arena := utils.make_arena()
	defer free(arena)
	alloc := virtual.arena_allocator(arena)
	defer free_all_dyn_arrs(arena)

	emitter := compile.compile_file(filepath, alloc)
	bytecode, label_map := instructions.resolve_labels_with_map(emitter.code[:], alloc)
	defer delete(label_map)

	if show_bytecode {
		instructions.show_instructions(bytecode)
	}

	state := vm.VM {
		program = bytecode,
		methods = label_map,
	}
	vm.run_vm(&state, alloc)
}

print_usage :: proc() {
	fmt.eprintln("Usage: stock [--emit] <filepath.st> [...]")
	fmt.eprintln("       stock --test")
}

main :: proc() {
	if len(os.args) < 2 {
		print_usage()
		os.exit(1)
	}

	if os.args[1] == "--test" {
		tests.run_tests()
		return
	}

	show_bytecode := false
	files_run := 0
	for arg in os.args[1:] {
		if arg == "--emit" {
			show_bytecode = true
			continue
		}
		if arg == "-h" || arg == "--help" {
			print_usage()
			return
		}
		run_file(arg, show_bytecode)
		files_run += 1
	}

	if files_run == 0 {
		print_usage()
		os.exit(1)
	}
}

free_all_dyn_arrs :: proc(arena: ^virtual.Arena) {
	virtual.arena_free_all(arena)
	virtual.arena_destroy(arena)
	ast.free_allocated_dyn_arrs()
	compile.free_allocated_dyn_arrs()
	instructions.free_allocated_dyn_arrs()
	vm.free_allocated_dyn_arrs()
	parser.free_allocated_dyn_arrs()
	tokens.free_allocated_dyn_arrs()
}
