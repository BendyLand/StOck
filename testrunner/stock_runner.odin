package testrunner

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

import "../ast"
import "../compile"
import inst "../instructions"
import "../utils"
import "../vm"

StockTestOptions :: struct {
	targets:   []string,
	lib_paths: []string,
	filter:    string,
	via_star:  bool,
	quiet:     bool,
}

StockRunnerSummary :: struct {
	suites_run:   int,
	tests_passed: int,
	tests_failed: int,
	elapsed_ms:   f64,
}

is_discoverable_test_file :: proc(name: string) -> bool {
	return strings.has_suffix(name, "_test.st") ||
	       strings.has_prefix(name, "test_") && strings.has_suffix(name, ".st")
}

collect_test_files_rec :: proc(dir_path: string, out: ^[dynamic]string, alloc: mem.Allocator) {
	fd, open_err := os.open(dir_path)
	if open_err != nil {
		return
	}
	defer os.close(fd)

	entries, read_err := os.read_dir(fd, -1, alloc)
	if read_err != nil {
		return
	}

	names := make([dynamic]string, 0, len(entries), alloc)
	for e in entries {
		append(&names, e.name)
	}
	slice.sort(names[:])

	for name in names {
		if len(name) == 0 || name[0] == '.' || name == "fixtures" {
			continue
		}
		full := utils.path_join(dir_path, name, alloc)
		if os.is_dir(full) {
			collect_test_files_rec(full, out, alloc)
		} else if is_discoverable_test_file(name) {
			append(out, full)
		}
	}
}

resolve_stock_test_targets :: proc(raw_targets: []string, alloc: mem.Allocator) -> []string {
	files := make([dynamic]string, 0, alloc)
	effective := raw_targets
	default_dir := [1]string{"tests/stock"}
	fallback_dir := [1]string{"."}
	if len(effective) == 0 {
		if os.is_dir("tests/stock") {
			effective = default_dir[:]
		} else {
			effective = fallback_dir[:]
		}
	}

	for t in effective {
		cleaned := utils.path_clean(t, alloc)
		if os.is_dir(cleaned) {
			collect_test_files_rec(cleaned, &files, alloc)
		} else if os.exists(cleaned) {
			append(&files, cleaned)
		} else {
			fmt.eprintfln("Test target not found: %s", t)
		}
	}
	return files[:]
}

@(private = "file")
append_unique_lib_path :: proc(paths: ^[dynamic]string, cand: string, alloc: mem.Allocator) {
	if len(cand) == 0 do return
	cleaned := utils.path_clean(cand, alloc)
	if len(cleaned) == 0 do return
	for existing in paths^ {
		if utils.path_clean(existing, alloc) == cleaned {
			return
		}
	}
	append(paths, cleaned)
}

@(private = "file")
build_suite_lib_paths :: proc(suite_path: string, base_libs: []string, raw_targets: []string, alloc: mem.Allocator) -> []string {
	out := make([dynamic]string, 0, len(base_libs) + 6, alloc)
	for lp in base_libs {
		append_unique_lib_path(&out, lp, alloc)
	}

	suite_dir := utils.path_dir(utils.path_clean(suite_path, alloc), alloc)
	cur := suite_dir
	tests_parent := ""
	manifest_root := ""
	for step := 0; step < 32 && len(cur) > 0; step += 1 {
		if manifest_root == "" && os.exists(utils.path_join(cur, "stock.toml", alloc)) {
			manifest_root = cur
		}
		base := utils.path_base(cur, alloc)
		if base == "tests" || base == "test" {
			tests_parent = utils.path_dir(cur, alloc)
		}
		parent := utils.path_dir(cur, alloc)
		if parent == cur || parent == "" {
			break
		}
		cur = parent
	}

	if manifest_root != "" {
		append_unique_lib_path(&out, manifest_root, alloc)
		src_dir := utils.path_join(manifest_root, "src", alloc)
		if os.is_dir(src_dir) {
			append_unique_lib_path(&out, src_dir, alloc)
		}
	}
	if tests_parent != "" {
		append_unique_lib_path(&out, tests_parent, alloc)
		src_dir := utils.path_join(tests_parent, "src", alloc)
		if os.is_dir(src_dir) {
			append_unique_lib_path(&out, src_dir, alloc)
		}
	}
	for rt in raw_targets {
		rt_clean := utils.path_clean(rt, alloc)
		if os.is_dir(rt_clean) {
			rt_base := utils.path_base(rt_clean, alloc)
			if rt_base == "tests" || rt_base == "test" {
				append_unique_lib_path(&out, utils.path_dir(rt_clean, alloc), alloc)
			} else {
				append_unique_lib_path(&out, rt_clean, alloc)
			}
		}
	}
	return out[:]
}

run_single_suite_file :: proc(
	suite_path: string,
	opts: StockTestOptions,
	star_tmp_dir: string,
	suite_idx: int,
) -> (ran: int, passed: int, failed: int) {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	defer {
		ast.free_node_positions()
		utils.destroy_arena(arena)
	}

	suite_libs := build_suite_lib_paths(suite_path, opts.lib_paths, opts.targets, alloc)
	if len(suite_libs) > 0 {
		compile.set_extra_lib_paths(suite_libs)
	}
	defer {
		if len(opts.lib_paths) > 0 {
			compile.set_extra_lib_paths(opts.lib_paths)
		} else {
			compile.clear_extra_lib_paths()
		}
	}

	target_to_load := suite_path
	if opts.via_star && !inst.is_star_filepath(suite_path) {
		star_name := fmt.aprintf("suite_%04d.star", suite_idx, allocator = alloc)
		star_out, _ := filepath.join({star_tmp_dir, star_name}, alloc)
		target_to_load = compile.compile_to_star(suite_path, star_out, alloc)
	}

	bundle := compile.load_or_compile_target(target_to_load, alloc)
	defer delete(bundle.methods)

	discovered := vm.discover_tests_in_methods(bundle.methods, suite_path, opts.filter, alloc)
	if len(discovered) == 0 {
		return 0, 0, 0
	}

	if !opts.quiet {
		mode_tag := " (.star)" if opts.via_star else ""
		fmt.printfln("=== %s%s (%d test%s) ===", suite_path, mode_tag, len(discovered), "" if len(discovered) == 1 else "s")
	}

	for tc in discovered {
		outcome := vm.run_single_discovered_test(bundle.bytecode, bundle.methods, bundle.consts, tc, alloc)
		ran += 1
		ms := f64(outcome.elapsed_ns) / 1_000_000.0
		if outcome.passed {
			passed += 1
			if !opts.quiet {
				fmt.printfln("  [PASS] %s (%.2f ms)", outcome.name, ms)
			}
		} else {
			failed += 1
			fmt.printfln("  [FAIL] %s :: %s (%.2f ms)", suite_path, outcome.name, ms)
			fmt.printfln("         %s", outcome.failure_msg)
			if len(strings.trim_space(outcome.captured_out)) > 0 {
				fmt.printfln("         --- captured stdout ---\n%s", strings.trim_right(outcome.captured_out, "\r\n"))
			}
		}
	}
	return ran, passed, failed
}

run_stock_test_suites :: proc(opts: StockTestOptions) -> (StockRunnerSummary, bool) {
	t_start := time.tick_now()

	list_arena := utils.make_arena()
	list_alloc := virtual.arena_allocator(list_arena)
	defer utils.destroy_arena(list_arena)

	if len(opts.lib_paths) > 0 {
		compile.set_extra_lib_paths(opts.lib_paths)
	}
	defer if len(opts.lib_paths) > 0 {
		compile.clear_extra_lib_paths()
	}

	suite_files := resolve_stock_test_targets(opts.targets, list_alloc)
	if len(suite_files) == 0 {
		if !opts.quiet {
			fmt.eprintln("No StOck test files found.")
		}
		return StockRunnerSummary{}, false
	}

	star_tmp_dir := ""
	if opts.via_star {
		tmp_d, err := os.make_directory_temp("", "stock-test-star-", list_alloc)
		if err != nil {
			fmt.eprintfln("Failed to create temporary .star directory: %v", err)
			return StockRunnerSummary{}, false
		}
		star_tmp_dir = tmp_d
	}
	defer if star_tmp_dir != "" {
		_ = os.remove_all(star_tmp_dir)
	}

	summary := StockRunnerSummary{}
	for sp, idx in suite_files {
		ran, p, f := run_single_suite_file(sp, opts, star_tmp_dir, idx)
		if ran > 0 {
			summary.suites_run += 1
			summary.tests_passed += p
			summary.tests_failed += f
		}
	}

	summary.elapsed_ms = time.duration_milliseconds(time.tick_since(t_start))
	total := summary.tests_passed + summary.tests_failed

	if !opts.quiet {
		status := "PASSED" if summary.tests_failed == 0 && total > 0 else "FAILED"
		fmt.printfln(
			"\n[%s] %d/%d tests passed across %d suite(s) in %.2f ms",
			status,
			summary.tests_passed,
			total,
			summary.suites_run,
			summary.elapsed_ms,
		)
	}

	ok := summary.tests_failed == 0 && total > 0
	return summary, ok
}
