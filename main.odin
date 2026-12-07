package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"

import "ast"
import "compile"
import "heap"
import "instructions"
import "lsp"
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
		case .Bytes:
			fmt.printfln("  [%d] Bytes (%d bytes)", idx, len(e.str_name))
		case .Map:
			fmt.printfln("  [%d] Map (%d entries)", idx, len(e.elems) / 2)
		case .Set:
			fmt.printfln("  [%d] Set (%d elems)", idx, len(e.elems))
		case .Regex:
			fmt.printfln("  [%d] Regex (/%s/)", idx, e.str_name)
		}
	}
	fmt.println("=== Bytecode ===")
}

emit_star_target :: proc(filepath: string, out_path: string, disasm: bool) {
	arena := utils.make_arena()
	defer free(arena)
	alloc := virtual.arena_allocator(arena)
	defer free_all_dyn_arrs(arena)

	written := compile.compile_to_star(filepath, out_path, alloc)
	if disasm {
		bc, methods, consts := instructions.read_star_file(written, alloc)
		defer delete(methods)
		show_const_pool(consts)
		instructions.show_instructions(bc)
	}
}

run_target :: proc(filepath: string, disasm: bool, program_args: []string = nil) {
	arena := utils.make_arena()
	defer free(arena)
	alloc := virtual.arena_allocator(arena)
	defer free_all_dyn_arrs(arena)

	bundle := compile.load_or_compile_target(filepath, alloc)
	defer delete(bundle.methods)

	if disasm {
		show_const_pool(bundle.consts)
		instructions.show_instructions(bundle.bytecode)
	}

	state := vm.VM {
		program      = bundle.bytecode,
		methods      = bundle.methods,
		const_pool   = bundle.consts,
		program_args = program_args,
	}
	vm.run_vm(&state, alloc)
}

print_usage :: proc() {
	fmt.eprintln("Usage: stock <filepath.st | filepath.star | pkg_dir> [args...]")
	fmt.eprintln("       stock <filepath.st | filepath.star | pkg_dir> -- [args...]")
	fmt.eprintln("       stock test [--star] [--quiet] [--filter <substr>] [file_or_dir...]")
	fmt.eprintln("       stock lsp [--stdio]")
	fmt.eprintln("       stock --emit [-o <out.star>] <filepath.st | pkg_dir>")
	fmt.eprintln("       stock --disasm <filepath.st | filepath.star>")
	fmt.eprintln("       stock --test")
}

main :: proc() {
	if len(os.args) < 2 {
		print_usage()
		os.exit(1)
	}

	if os.args[1] == "lsp" {
		LspJob :: struct {
			args: []string,
			code: ^int,
		}
		code := 0
		vm.run_on_large_stack(LspJob{args = os.args[2:], code = &code}, proc(job: LspJob) {
			job.code^ = lsp.run_stdio_cli(job.args)
		})
		if code != 0 {
			os.exit(code)
		}
		return
	}

	if os.args[1] == "test" {
		ok := true
		TestJob :: struct {
			args: []string,
			ok:   ^bool,
		}
		vm.run_on_large_stack(TestJob{args = os.args[2:], ok = &ok}, proc(job: TestJob) {
			job.ok^ = tests.run_stock_test_cli(job.args)
		})
		if !ok {
			os.exit(1)
		}
		return
	}

	if os.args[1] == "--test" {
		tests.run_tests()
		return
	}

	emit_mode := false
	disasm_mode := false
	out_path := ""
	targets := make([dynamic]string, 0, len(os.args))
	defer delete(targets)
	prog_args := make([dynamic]string, 0, len(os.args))
	defer delete(prog_args)

	collecting_prog_args := false
	saw_dash_dash := false
	i := 1
	for i < len(os.args) {
		arg := os.args[i]
		if arg == "--" && !saw_dash_dash {
			saw_dash_dash = true
			collecting_prog_args = true
			i += 1
			continue
		}
		if collecting_prog_args {
			append(&prog_args, arg)
			i += 1
			continue
		}
		if len(targets) == 0 {
			if arg == "--emit" {
				emit_mode = true
			} else if arg == "--disasm" {
				disasm_mode = true
			} else if arg == "-o" {
				if i + 1 >= len(os.args) {
					fmt.eprintln("Missing output path after '-o'")
					os.exit(1)
				}
				i += 1
				out_path = os.args[i]
			} else if arg == "-h" || arg == "--help" {
				print_usage()
				return
			} else {
				append(&targets, arg)
			}
		} else if emit_mode {
			if arg == "-o" {
				if i + 1 >= len(os.args) {
					fmt.eprintln("Missing output path after '-o'")
					os.exit(1)
				}
				i += 1
				out_path = os.args[i]
			} else if arg == "--disasm" {
				disasm_mode = true
			} else {
				append(&targets, arg)
			}
		} else if disasm_mode {
			is_target_ext := strings.has_suffix(arg, ".st") || strings.has_suffix(arg, ".star")
			if is_target_ext && os.exists(arg) {
				append(&targets, arg)
			} else {
				collecting_prog_args = true
				append(&prog_args, arg)
			}
		} else {
			collecting_prog_args = true
			append(&prog_args, arg)
		}
		i += 1
	}

	if len(targets) == 0 {
		print_usage()
		os.exit(1)
	}

	if out_path != "" && len(targets) > 1 {
		fmt.eprintln("Cannot use '-o' with multiple input targets")
		os.exit(1)
	}

	RunJob :: struct {
		targets:   []string,
		prog_args: []string,
		out_path:  string,
		emit:      bool,
		disasm:    bool,
	}
	job := new(RunJob)
	defer free(job)
	job^ = RunJob {
		targets   = targets[:],
		prog_args = prog_args[:],
		out_path  = out_path,
		emit      = emit_mode,
		disasm    = disasm_mode,
	}
	// Run on a dedicated large stack so deeply nested native callbacks fail cleanly
	// with a StackOverflowError instead of exhausting the default host stack.
	vm.run_on_large_stack(job, proc(job: ^RunJob) {
		for target in job.targets {
			if job.emit {
				emit_star_target(target, job.out_path, job.disasm)
			} else {
				run_target(target, job.disasm, job.prog_args)
			}
		}
	})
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
