package stock

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"

import "ast"
import "compile"
import "format"
import "heap"
import "instructions"
import "lsp"
import "repl"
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

bundle_target :: proc(filepath: string, out_path: string, target_bin: string, disasm: bool) {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	defer cleanup_compilation_arena(arena)

	written, berr, ok := compile.bundle_to_executable(filepath, out_path, target_bin, alloc)
	if !ok {
		fmt.eprintfln("Error: %s", berr)
		os.exit(1)
	}
	if disasm {
		if star_bytes, sok := instructions.try_extract_bundled_star_from_file(written, alloc); sok {
			bc, methods, consts, _, _, rok := instructions.try_read_star_bytes_with_meta(star_bytes, written, alloc)
			if rok {
				defer delete(methods)
				show_const_pool(consts)
				instructions.show_instructions(bc)
			}
		}
	}
}

run_eval_target :: proc(eval_code: string, disasm: bool, program_args: []string = nil) {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	defer cleanup_compilation_arena(arena)

	bundle := compile.compile_inline_source(eval_code, "<eval>", alloc)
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

read_all_stdin_bytes :: proc(alloc: mem.Allocator) -> (string, bool) {
	buf := make([dynamic]u8, 0, 1024, alloc)
	chunk: [4096]u8
	for {
		n, err := os.read(os.stdin, chunk[:])
		if n > 0 {
			append(&buf, ..chunk[:n])
		}
		if n <= 0 || err != nil {
			break
		}
	}
	return string(buf[:]), true
}

run_format_cli :: proc(cli: ^ParsedCli) -> int {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	defer cleanup_compilation_arena(arena)

	opts := format.FormatOptions {
		use_spaces = cli.fmt_spaces,
		tab_size   = cli.fmt_tabsize if cli.fmt_tabsize > 0 else 4,
	}

	if cli.fmt_stdin {
		raw, _ := read_all_stdin_bytes(alloc)
		formatted, ferr, ok := format.format_source(raw, "<stdin>", alloc, opts)
		if !ok {
			fmt.eprintfln("Error: %s", ferr)
			return 1
		}
		if cli.fmt_check {
			return 0 if formatted == raw else 1
		}
		fmt.print(formatted)
		return 0
	}

	files, terr, tok_ok := format.collect_format_targets(cli.targets[:], alloc)
	if !tok_ok {
		fmt.eprintfln("Error: %s", terr)
		return 1
	}

	unformatted_count := 0
	error_count := 0
	for fp in files {
		raw_bytes, rerr := os.read_entire_file(fp, alloc)
		if rerr != nil {
			fmt.eprintfln("Error: Failed to read '%s': %v", fp, rerr)
			error_count += 1
			continue
		}
		raw_str := string(raw_bytes)
		formatted, ferr, fok := format.format_source(raw_str, fp, alloc, opts)
		if !fok {
			fmt.eprintfln("Error: %s", ferr)
			error_count += 1
			continue
		}
		if cli.fmt_check {
			if formatted != raw_str {
				unformatted_count += 1
				fmt.eprintfln("Would reformat %s", fp)
			}
			continue
		}
		if cli.fmt_write {
			if formatted != raw_str {
				werr := os.write_entire_file_from_string(fp, formatted)
				if werr != nil {
					fmt.eprintfln("Error: Failed to write '%s': %v", fp, werr)
					error_count += 1
				}
			}
			continue
		}
		fmt.print(formatted)
	}

	if error_count > 0 {
		return 1
	}
	if cli.fmt_check && unformatted_count > 0 {
		return 1
	}
	return 0
}

try_run_self_bundled_executable :: proc() -> bool {
	probe_arena := utils.make_arena()
	probe_alloc := virtual.arena_allocator(probe_arena)
	star_bytes, exe_path, has_bundle := instructions.try_extract_bundled_star_from_self(probe_alloc)
	if !has_bundle {
		utils.destroy_arena(probe_arena)
		return false
	}

	BundledJob :: struct {
		star_bytes: []u8,
		exe_path:   string,
		alloc:      mem.Allocator,
	}
	vm.run_on_large_stack(
		BundledJob{star_bytes = star_bytes, exe_path = exe_path, alloc = probe_alloc},
		proc(job: BundledJob) {
			bc, methods, consts, _, err_msg, ok := instructions.try_read_star_bytes_with_meta(job.star_bytes, job.exe_path, job.alloc)
			if !ok {
				fmt.eprintln(err_msg)
				os.exit(1)
			}
			defer delete(methods)
			state := vm.VM {
				program      = bc,
				methods      = methods,
				const_pool   = consts,
				program_args = os.args[1:],
			}
			vm.run_vm(&state, job.alloc)
		},
	)
	cleanup_compilation_arena(probe_arena)
	return true
}

main :: proc() {
	if try_run_self_bundled_executable() {
		return
	}

	cli, err_msg, ok := parse_cli_args(os.args[1:])
	defer destroy_parsed_cli(&cli)

	if !ok {
		is_bare_subcmd := len(os.args) == 2 && (os.args[1] == "fmt" || os.args[1] == "docs" || os.args[1] == "doc")
		if len(os.args) >= 2 && !is_bare_subcmd && err_msg != "" {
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

	case .Fmt:
		code := run_format_cli(&cli)
		if code != 0 {
			os.exit(code)
		}
		return

	case .Repl:
		ReplJob :: struct {
			lib_paths:     []string,
			preload_files: []string,
			code:          ^int,
		}
		code := 0
		vm.run_on_large_stack(ReplJob{lib_paths = cli.lib_paths[:], preload_files = cli.targets[:], code = &code}, proc(job: ReplJob) {
			if len(job.lib_paths) > 0 {
				compile.set_extra_lib_paths(job.lib_paths)
			}
			defer if len(job.lib_paths) > 0 {
				compile.clear_extra_lib_paths()
			}
			job.code^ = repl.run_interactive_repl(job.preload_files)
		})
		if code != 0 {
			os.exit(code)
		}
		return

	case .Docs:
		if cli.docs_json {
			arena := utils.make_arena()
			alloc := virtual.arena_allocator(arena)
			defer utils.destroy_arena(arena)
			fmt.println(compile.format_compiler_docs_json(alloc))
			return
		}
		joined_query, join_err := strings.join(cli.targets[:], " ")
		defer if join_err == nil {
			delete(joined_query)
		}
		DocsJob :: struct {
			query:     string,
			lib_paths: []string,
			no_color:  bool,
			code:      ^int,
		}
		code := 0
		vm.run_on_large_stack(DocsJob{
			query     = joined_query,
			lib_paths = cli.lib_paths[:],
			no_color  = cli.docs_no_color,
			code      = &code,
		}, proc(job: DocsJob) {
			if len(job.lib_paths) > 0 {
				compile.set_extra_lib_paths(job.lib_paths)
			}
			defer if len(job.lib_paths) > 0 {
				compile.clear_extra_lib_paths()
			}
			job.code^ = repl.run_cli_docs_query(job.query, job.no_color)
		})
		if code != 0 {
			os.exit(code)
		}
		return

	case .Eval, .Bundle, .Emit, .Merge, .Info, .Run:
		RunJob :: struct {
			targets:    []string,
			lib_paths:  []string,
			prog_args:  []string,
			out_path:   string,
			target_bin: string,
			eval_code:  string,
			mode:       CliMode,
			disasm:     bool,
		}
		job := new(RunJob)
		defer free(job)
		job^ = RunJob {
			targets    = cli.targets[:],
			lib_paths  = cli.lib_paths[:],
			prog_args  = cli.prog_args[:],
			out_path   = cli.out_path,
			target_bin = cli.target_bin,
			eval_code  = cli.eval_code,
			mode       = cli.mode,
			disasm     = cli.disasm,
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
			if job.mode == .Eval {
				run_eval_target(job.eval_code, job.disasm, job.prog_args)
				return
			}
			if job.mode == .Merge {
				merge_star_targets(job.targets, job.out_path, job.disasm)
				return
			}
			for target, idx in job.targets {
				#partial switch job.mode {
				case .Bundle:
					bundle_target(target, job.out_path, job.target_bin, job.disasm)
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
