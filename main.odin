package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"

import "ast"
import "compile"
import "heap"
import "instructions"
import "parser"
import "tests"
import "tokens"
import "utils"
import "vm"

show_const_pool :: proc(consts: []heap.ConstEntry) {
	fmt.printfln("=== Constant Pool (%d entries) ===", len(consts))
	for e, idx in consts {
		switch e.kind {
		case .Primitive:
			fmt.printfln("  [%d] Primitive (%v)", idx, e.prim.value)
		case .Struct:
			fmt.printfln("  [%d] Struct %s (%d fields)", idx, e.str_name, len(e.fields))
		case .Variant:
			fmt.printfln("  [%d] Variant %s (%d fields)", idx, e.str_name, len(e.elems))
		case .List:
			fmt.printfln("  [%d] List (%d elems)", idx, len(e.elems))
		case .Array:
			fmt.printfln("  [%d] Array (%d elems)", idx, len(e.elems))
		case .Closure:
			fmt.printfln("  [%d] Closure %s (pc=%d, %d captures)", idx, e.str_name, e.func_pc, len(e.elems))
		case .Cell:
			fmt.printfln("  [%d] Cell (-> %v)", idx, e.elems)
		}
	}
	fmt.println("=== Bytecode ===")
}

run_file :: proc(filepath: string, show_bytecode: bool) {
	arena := utils.make_arena()
	defer free(arena)
	alloc := virtual.arena_allocator(arena)
	defer free_all_dyn_arrs(arena)

	emitter := compile.compile_file(filepath, alloc)
	bytecode, label_map := instructions.resolve_labels_with_map(emitter.code[:], alloc, emitter.consts[:])
	defer delete(label_map)

	if show_bytecode {
		show_const_pool(emitter.consts[:])
		instructions.show_instructions(bytecode)
	}

	state := vm.VM {
		program    = bytecode,
		methods    = label_map,
		const_pool = emitter.consts[:],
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
