package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"

import "ast"
import "compile"
import "heap"
import "instructions"
import "lsp"
import "testrunner"
import "tests"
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
	alloc := virtual.arena_allocator(arena)
	defer cleanup_compilation_arena(arena)

	written := compile.compile_to_star(filepath, out_path, alloc)
	if disasm {
		bc, methods, consts := instructions.read_star_file(written, alloc)
		defer delete(methods)
		show_const_pool(consts)
		instructions.show_instructions(bc)
	}
}

merge_star_targets :: proc(targets: []string, out_path: string, disasm: bool) {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	defer cleanup_compilation_arena(arena)

	written := compile.merge_star_archives_or_exit(targets, out_path, alloc)
	if disasm {
		bc, methods, consts := instructions.read_star_file(written, alloc)
		defer delete(methods)
		show_const_pool(consts)
		instructions.show_instructions(bc)
	}
}

inspect_target :: proc(filepath: string, disasm: bool) {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	defer cleanup_compilation_arena(arena)

	compile.print_target_info(filepath, alloc)
	if disasm {
		bundle := compile.load_or_compile_target(filepath, alloc)
		defer delete(bundle.methods)
		fmt.println("")
		show_const_pool(bundle.consts)
		instructions.show_instructions(bundle.bytecode)
	}
}

run_target :: proc(filepath: string, disasm: bool, program_args: []string = nil) {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	defer cleanup_compilation_arena(arena)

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

main :: proc() {
	cli, err_msg, ok := parse_cli_args(os.args[1:])
	defer destroy_parsed_cli(&cli)

	if !ok {
		if len(os.args) >= 2 && err_msg != "" {
			fmt.eprintfln("Error: %s\n", err_msg)
		}
		print_usage(to_stdout = false, topic = cli.help_topic)
		os.exit(1)
	}

	switch cli.mode {
	case .Help:
		print_usage(to_stdout = true, topic = cli.help_topic)
		return

	case .Version:
		fmt.printfln("stock %s", STOCK_VERSION)
		return

	case .InternalTest:
		tests.run_tests()
		return

	case .Lsp:
		LspJob :: struct {
			code: ^int,
		}
		code := 0
		vm.run_on_large_stack(LspJob{code = &code}, proc(job: LspJob) {
			job.code^ = lsp.run_stdio_cli()
		})
		if code != 0 {
			os.exit(code)
		}
		return

	case .Test:
		suite_ok := true
		TestJob :: struct {
			opts: testrunner.StockTestOptions,
			ok:   ^bool,
		}
		vm.run_on_large_stack(TestJob{opts = cli.test_opts, ok = &suite_ok}, proc(job: TestJob) {
			_, job.ok^ = testrunner.run_stock_test_suites(job.opts)
		})
		if !suite_ok {
			os.exit(1)
		}
		return

	case .Emit, .Merge, .Info, .Run:
		RunJob :: struct {
			targets:   []string,
			lib_paths: []string,
			prog_args: []string,
			out_path:  string,
			mode:      CliMode,
			disasm:    bool,
		}
		job := new(RunJob)
		defer free(job)
		job^ = RunJob {
			targets   = cli.targets[:],
			lib_paths = cli.lib_paths[:],
			prog_args = cli.prog_args[:],
			out_path  = cli.out_path,
			mode      = cli.mode,
			disasm    = cli.disasm,
		}
		// Run on a dedicated large stack so deeply nested native callbacks fail cleanly
		// with a StackOverflowError instead of exhausting the default host stack.
		vm.run_on_large_stack(job, proc(job: ^RunJob) {
			if len(job.lib_paths) > 0 {
				compile.set_extra_lib_paths(job.lib_paths)
			}
			defer if len(job.lib_paths) > 0 {
				compile.clear_extra_lib_paths()
			}
			if job.mode == .Merge {
				merge_star_targets(job.targets, job.out_path, job.disasm)
				return
			}
			for target, idx in job.targets {
				#partial switch job.mode {
				case .Emit:
					emit_star_target(target, job.out_path, job.disasm)
				case .Info:
					if idx > 0 {
						fmt.println("")
					}
					inspect_target(target, job.disasm)
				case .Run:
					run_target(target, job.disasm, job.prog_args)
				}
			}
		})
	}
}

cleanup_compilation_arena :: proc(arena: ^virtual.Arena) {
	ast.free_node_positions()
	utils.destroy_arena(arena)
}
