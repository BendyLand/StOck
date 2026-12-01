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

run_st_file :: proc(path: string) {
	arena := utils.make_arena()
	defer free(arena)
	alloc := virtual.arena_allocator(arena)
	defer free_all_dyn_arrs(arena)

	data, err := os.read_entire_file(path, alloc)
	if err != nil {
		fmt.eprintfln("Failed to read source file: %s (%v)", path, err)
		os.exit(1)
	}
	source := string(data)

	toks := tokens.lex(source, alloc)
	defer free(toks)

	p := parser.init_parser(toks, alloc)
	prog := parser.parse_st_program(p)
	emitter := compile.compile_st_program(prog, alloc)

	bytecode, label_map := instructions.resolve_labels_with_map(emitter.code[:], alloc)
	defer delete(label_map)

	state := vm.VM {
		program = bytecode,
		methods = label_map,
	}
	vm.run_vm(&state, alloc)
}

main :: proc() {
	if len(os.args) > 1 {
		if os.args[1] == "--test" {
			tests.run_tests()
			return
		}
		for arg in os.args[1:] {
			run_st_file(arg)
		}
		return
	}

	default_examples := []string{"example1.st", "example2.st", "example3.st", "example4.st"}
	for ex, idx in default_examples {
		if idx > 0 {
			fmt.println()
		}
		fmt.printfln("=== %s ===", ex)
		run_st_file(ex)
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
