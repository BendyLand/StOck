package stock

import "core:strings"
import "core:testing"

@(private = "file")
expect_slices_eq :: proc(t: ^testing.T, got: []string, want: []string, label: string) {
	testing.expectf(t, len(got) == len(want), "%s length: got %d (%v), want %d (%v)", label, len(got), got, len(want), want)
	if len(got) != len(want) do return
	for i in 0 ..< len(want) {
		testing.expectf(t, got[i] == want[i], "%s[%d]: got %q, want %q", label, i, got[i], want[i])
	}
}

@(test)
test_cli_emit_position_independent :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. `--emit` before target, with `-o` and `--disasm` placed AFTER the filename
	{
		cli, err, ok := parse_cli_args([]string{"--emit", "app.st", "-o", "app.star"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Emit)
		testing.expect_value(t, cli.out_path, "app.star")
		testing.expect_value(t, cli.disasm, false)
		expect_slices_eq(t, cli.targets[:], []string{"app.st"}, "targets")
	}

	// 2. `-o` before target implies `--emit` even without explicit `--emit`
	{
		cli, err, ok := parse_cli_args([]string{"-o", "out.star", "app.st"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Emit)
		testing.expect_value(t, cli.out_path, "out.star")
		expect_slices_eq(t, cli.targets[:], []string{"app.st"}, "targets")
	}

	// 3. Equals / attached / `--output` / bundled `-do` syntax with leading build flag
	{
		cli, err, ok := parse_cli_args([]string{"--emit", "pkg_dir", "--output=dist/pkg.star", "--disasm"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Emit)
		testing.expect_value(t, cli.out_path, "dist/pkg.star")
		testing.expect_value(t, cli.disasm, true)
		expect_slices_eq(t, cli.targets[:], []string{"pkg_dir"}, "targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"-do=app.star", "app.st"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Emit)
		testing.expect_value(t, cli.out_path, "app.star")
		testing.expect_value(t, cli.disasm, true)
		expect_slices_eq(t, cli.targets[:], []string{"app.st"}, "targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"-oapp.star", "app.st", "-d"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Emit)
		testing.expect_value(t, cli.out_path, "app.star")
		testing.expect_value(t, cli.disasm, true)
		expect_slices_eq(t, cli.targets[:], []string{"app.st"}, "targets")
	}

	// 4. Multiple targets when `--emit` precedes targets
	{
		cli, err, ok := parse_cli_args([]string{"--emit", "a.st", "b.st", "--disasm"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Emit)
		testing.expect_value(t, cli.disasm, true)
		expect_slices_eq(t, cli.targets[:], []string{"a.st", "b.st"}, "targets")
	}
}

@(test)
test_cli_run_disasm_and_prog_args :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. `--disasm` / `-d` BEFORE `<target>` enables disassembly, while `-d` / `--disasm` AFTER `<target>` forwards to script!
	{
		cli, err, ok := parse_cli_args([]string{"--disasm", "app.st"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Run)
		testing.expect_value(t, cli.disasm, true)
		expect_slices_eq(t, cli.targets[:], []string{"app.st"}, "targets")
		expect_slices_eq(t, cli.prog_args[:], []string{}, "prog_args")
	}
	{
		cli, err, ok := parse_cli_args([]string{"ledger", "add", "42.10", "-d", "-2d", "-h", "-o", "out.json"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Run)
		testing.expect_value(t, cli.disasm, false)
		expect_slices_eq(t, cli.targets[:], []string{"ledger"}, "targets")
		expect_slices_eq(t, cli.prog_args[:], []string{"add", "42.10", "-d", "-2d", "-h", "-o", "out.json"}, "prog_args")
	}
	{
		cli, err, ok := parse_cli_args([]string{"app.st", "arg1", "--disasm", "arg2"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Run)
		testing.expect_value(t, cli.disasm, false)
		expect_slices_eq(t, cli.targets[:], []string{"app.st"}, "targets")
		expect_slices_eq(t, cli.prog_args[:], []string{"arg1", "--disasm", "arg2"}, "prog_args")
	}

	// 2. Program flags (including `--help`, `-`, and `.st` positional args) forward intact to script
	{
		cli, err, ok := parse_cli_args([]string{"examples/logscope.st", "--format", "csv", "--min-level", "warn", "-"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Run)
		expect_slices_eq(t, cli.targets[:], []string{"examples/logscope.st"}, "targets")
		expect_slices_eq(t, cli.prog_args[:], []string{"--format", "csv", "--min-level", "warn", "-"}, "prog_args")
	}
	{
		cli, err, ok := parse_cli_args([]string{"examples/logscope.st", "--help"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Run)
		expect_slices_eq(t, cli.targets[:], []string{"examples/logscope.st"}, "targets")
		expect_slices_eq(t, cli.prog_args[:], []string{"--help"}, "prog_args")
	}
	{
		cli, err, ok := parse_cli_args([]string{"run-tool", "helper_input.st", "--flag", "42"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Run)
		expect_slices_eq(t, cli.targets[:], []string{"run-tool"}, "targets")
		expect_slices_eq(t, cli.prog_args[:], []string{"helper_input.st", "--flag", "42"}, "prog_args")
	}

	// 3. `--` forwards `--emit`, `-o`, and `--disasm` verbatim to the StOck program
	{
		cli, err, ok := parse_cli_args([]string{"echo_args.st", "one", "--", "--emit", "-o", "foo", "--disasm"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Run)
		testing.expect_value(t, cli.disasm, false)
		expect_slices_eq(t, cli.targets[:], []string{"echo_args.st"}, "targets")
		expect_slices_eq(t, cli.prog_args[:], []string{"one", "--emit", "-o", "foo", "--disasm"}, "prog_args")
	}

	// 4. Explicit `stock run` subcommand with flexible `--disasm`
	{
		cli, err, ok := parse_cli_args([]string{"--disasm", "run", "app.st", "--port", "8080"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Run)
		testing.expect_value(t, cli.disasm, true)
		expect_slices_eq(t, cli.targets[:], []string{"app.st"}, "targets")
		expect_slices_eq(t, cli.prog_args[:], []string{"--port", "8080"}, "prog_args")
	}
}

@(test)
test_cli_subcommands_flexible_flag_order :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. `stock test` with options after target, before subcommand, or bundled
	{
		cli, err, ok := parse_cli_args([]string{"test", "tests/stock", "--star", "--filter=regex", "-q"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Test)
		testing.expect_value(t, cli.test_opts.via_star, true)
		testing.expect_value(t, cli.test_opts.quiet, true)
		testing.expect_value(t, cli.test_opts.filter, "regex")
		expect_slices_eq(t, cli.test_opts.targets, []string{"tests/stock"}, "test targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"--star", "-f", "lsp", "test", "tests/stock", "-q"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Test)
		testing.expect_value(t, cli.test_opts.via_star, true)
		testing.expect_value(t, cli.test_opts.quiet, true)
		testing.expect_value(t, cli.test_opts.filter, "lsp")
		expect_slices_eq(t, cli.test_opts.targets, []string{"tests/stock"}, "test targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"test", "a_test.st", "-sqf", "Vec2", "b_test.st"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Test)
		testing.expect_value(t, cli.test_opts.via_star, true)
		testing.expect_value(t, cli.test_opts.quiet, true)
		testing.expect_value(t, cli.test_opts.filter, "Vec2")
		expect_slices_eq(t, cli.test_opts.targets, []string{"a_test.st", "b_test.st"}, "test targets")
	}

	// 2. `stock lsp` with `--stdio` before or after subcommand, and `--help`
	{
		cli, err, ok := parse_cli_args([]string{"--stdio", "lsp"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Lsp)
		testing.expect_value(t, cli.lsp_stdio, true)
	}
	{
		cli, err, ok := parse_cli_args([]string{"lsp", "--help"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Help)
		testing.expect_value(t, cli.help_topic, CliHelpTopic.Lsp)
	}

	// 3. Help and Version modes
	{
		cli, err, ok := parse_cli_args([]string{"--help"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Help)
		testing.expect_value(t, cli.help_topic, CliHelpTopic.General)
	}
	{
		cli, err, ok := parse_cli_args([]string{"help", "test"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Help)
		testing.expect_value(t, cli.help_topic, CliHelpTopic.Test)
	}
	{
		cli, err, ok := parse_cli_args([]string{"--version"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Version)
	}
}

@(test)
test_cli_error_diagnostics :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	bad_cases := []struct {
		args:   []string,
		substr: string,
	}{
		{[]string{}, "No input target"},
		{[]string{"--bogus", "app.st"}, "Unknown option '--bogus'"},
		{[]string{"--emit", "app.st", "--bogus"}, "Unknown option '--bogus'"},
		{[]string{"--emit"}, "Missing input"},
		{[]string{"--emit", "app.st", "-o"}, "Missing value after '-o'"},
		{[]string{"--output=", "app.st"}, "Missing value after '--output='"},
		{[]string{"--emit", "a.st", "b.st", "-o", "out.star"}, "Cannot use '-o' with multiple input targets"},
		{[]string{"run", "--emit", "app.st"}, "Cannot use '--emit' or '-o' with 'stock run'"},
		{[]string{"test", "--starr"}, "Unknown option '--starr' for 'stock test'"},
		{[]string{"test", "-f"}, "Missing value after '--filter'"},
		{[]string{"lsp", "--tcp"}, "Unknown 'stock lsp' option"},
		{[]string{"help", "bogus"}, "Unknown help topic"},
		{[]string{"--info"}, "Missing input"},
		{[]string{"--info", "--emit", "a.st"}, "Cannot combine '--info' with '--emit'"},
		{[]string{"run", "--info", "a.st"}, "Cannot use '--info' with 'stock run'"},
		{[]string{"-L"}, "Missing value after '-L'"},
		{[]string{"--merge", "only_one.star", "-o", "out.star"}, "Expected at least two .star archives"},
		{[]string{"--merge", "a.star", "b.star"}, "Missing output path '-o <out.star>' for '--merge'"},
		{[]string{"--merge", "--emit", "a.star", "b.star", "-o", "out.star"}, "Cannot combine '--merge' with '--emit'"},
		{[]string{"--merge", "--info", "a.star", "b.star", "-o", "out.star"}, "Cannot combine '--merge' with '--info'"},
		{[]string{"run", "--merge", "a.star"}, "Cannot use '--merge' with 'stock run'"},
		{[]string{"fmt"}, "Missing file or directory path for 'stock fmt'"},
		{[]string{"fmt", "-w"}, "Missing file or directory path for 'stock fmt'"},
		{[]string{"fmt", "-w", "--stdin"}, "Cannot combine '--write' with '--stdin'"},
		{[]string{"fmt", "-w", "--check", "app.st"}, "Cannot combine '--write' with '--check'"},
		{[]string{"fmt", "-w", "--stdout", "app.st"}, "Cannot combine '--write' with '--stdout'"},
	}

	for tc in bad_cases {
		cli, err, ok := parse_cli_args(tc.args)
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, !ok, "expected failure for args %v, got mode=%v", tc.args, cli.mode)
		testing.expectf(t, strings.contains(err, tc.substr), "for args %v: expected error containing %q, got %q", tc.args, tc.substr, err)
	}
}

@(test)
test_cli_info_and_lib_flags :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. `--info`, `-i`, and `stock info` in any position
	{
		cli, err, ok := parse_cli_args([]string{"--info", "mylib.star"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Info)
		expect_slices_eq(t, cli.targets[:], []string{"mylib.star"}, "targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"--info", "mylib.star", "-d"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Info)
		testing.expect_value(t, cli.disasm, true)
		expect_slices_eq(t, cli.targets[:], []string{"mylib.star"}, "targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"info", "-d", "a.star", "b.star"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Info)
		testing.expect_value(t, cli.disasm, true)
		expect_slices_eq(t, cli.targets[:], []string{"a.star", "b.star"}, "targets")
	}

	// 2. `-L` and `--lib` across run, emit, and test modes
	{
		cli, err, ok := parse_cli_args([]string{"-L", "dist/libs", "--lib=vendor/extra.star", "app.st", "arg1"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Run)
		expect_slices_eq(t, cli.lib_paths[:], []string{"dist/libs", "vendor/extra.star"}, "lib_paths")
		expect_slices_eq(t, cli.targets[:], []string{"app.st"}, "targets")
		expect_slices_eq(t, cli.prog_args[:], []string{"arg1"}, "prog_args")
	}
	{
		cli, err, ok := parse_cli_args([]string{"--emit", "app.st", "-Llibs", "-o", "app.star"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Emit)
		expect_slices_eq(t, cli.lib_paths[:], []string{"libs"}, "lib_paths")
		testing.expect_value(t, cli.out_path, "app.star")
	}
	{
		cli, err, ok := parse_cli_args([]string{"test", "-L", "libs", "suite_test.st"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Test)
		expect_slices_eq(t, cli.test_opts.lib_paths, []string{"libs"}, "test_opts.lib_paths")
		expect_slices_eq(t, cli.targets[:], []string{"suite_test.st"}, "targets")
	}

	// 3. `--merge`, `-m`, and `stock merge`
	{
		cli, err, ok := parse_cli_args([]string{"--merge", "a.star", "b.star", "-o", "combined.star"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Merge)
		testing.expect_value(t, cli.out_path, "combined.star")
		expect_slices_eq(t, cli.targets[:], []string{"a.star", "b.star"}, "targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"merge", "a.star", "b.star", "c.star", "-do=all.star"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Merge)
		testing.expect_value(t, cli.disasm, true)
		testing.expect_value(t, cli.out_path, "all.star")
		expect_slices_eq(t, cli.targets[:], []string{"a.star", "b.star", "c.star"}, "targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"-m", "a.star", "b.star", "-o", "bundle.star"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Merge)
		testing.expect_value(t, cli.out_path, "bundle.star")
		expect_slices_eq(t, cli.targets[:], []string{"a.star", "b.star"}, "targets")
	}
}

@(test)
test_cli_bundle_eval_repl_and_fmt :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. `stock bundle` and `--bundle`
	{
		cli, err, ok := parse_cli_args([]string{"bundle", "app.st", "-o", "dist/my_app", "-L", "libs", "--target-bin", "dist/stock-linux-x86_64"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Bundle)
		testing.expect_value(t, cli.out_path, "dist/my_app")
		testing.expect_value(t, cli.target_bin, "dist/stock-linux-x86_64")
		expect_slices_eq(t, cli.lib_paths[:], []string{"libs"}, "lib_paths")
		expect_slices_eq(t, cli.targets[:], []string{"app.st"}, "targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"--bundle", "app.star", "-o", "app_bin"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Bundle)
		testing.expect_value(t, cli.out_path, "app_bin")
		expect_slices_eq(t, cli.targets[:], []string{"app.star"}, "targets")
	}

	// 2. `stock -e` / `--eval` forwarding trailing flags (including `-d` and `-h`) as program args
	{
		cli, err, ok := parse_cli_args([]string{"-L", "libs", "-e", "println(Sys.args)", "--name", "alice", "-o", "ignored_by_stock", "-d", "-2d", "-h"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Eval)
		testing.expect_value(t, cli.disasm, false)
		testing.expect_value(t, cli.eval_code, "println(Sys.args)")
		expect_slices_eq(t, cli.lib_paths[:], []string{"libs"}, "lib_paths")
		expect_slices_eq(t, cli.prog_args[:], []string{"--name", "alice", "-o", "ignored_by_stock", "-d", "-2d", "-h"}, "prog_args")
	}
	{
		cli, err, ok := parse_cli_args([]string{"-d", "-e", "println(1)"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Eval)
		testing.expect_value(t, cli.disasm, true)
	}

	// 3. `stock repl`
	{
		cli, err, ok := parse_cli_args([]string{"repl", "-L", "vendor", "examples/app.st"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Repl)
		expect_slices_eq(t, cli.lib_paths[:], []string{"vendor"}, "lib_paths")
		expect_slices_eq(t, cli.targets[:], []string{"examples/app.st"}, "repl preload targets")
	}

	// 4. `stock fmt`
	{
		cli, err, ok := parse_cli_args([]string{"fmt", "examples/app.st"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Fmt)
		testing.expect_value(t, cli.fmt_write, false)
		testing.expect_value(t, cli.fmt_check, false)
		expect_slices_eq(t, cli.targets[:], []string{"examples/app.st"}, "targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"fmt", "-w", "src", "examples/app.st"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Fmt)
		testing.expect_value(t, cli.fmt_write, true)
		expect_slices_eq(t, cli.targets[:], []string{"src", "examples/app.st"}, "targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"fmt", "--check", "--spaces=2", "src", "examples/app.st"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Fmt)
		testing.expect_value(t, cli.fmt_write, false)
		testing.expect_value(t, cli.fmt_check, true)
		testing.expect_value(t, cli.fmt_spaces, true)
		testing.expect_value(t, cli.fmt_tabsize, 2)
		expect_slices_eq(t, cli.targets[:], []string{"src", "examples/app.st"}, "targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"fmt", "--stdin"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Fmt)
		testing.expect_value(t, cli.fmt_stdin, true)
	}
	{
		cli, _, ok := parse_cli_args([]string{"fmt"})
		defer destroy_parsed_cli(&cli)
		testing.expect(t, !ok, "expected bare 'stock fmt' without path to return ok=false")
		testing.expect_value(t, cli.help_topic, CliHelpTopic.Fmt)
	}
}

@(test)
test_cli_docs_subcommand :: proc(t: ^testing.T) {
	{
		cli, err, ok := parse_cli_args([]string{"docs", "match"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Docs)
		testing.expect_value(t, cli.docs_no_color, false)
		expect_slices_eq(t, cli.targets[:], []string{"match"}, "targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"docs", "--no-color", "-L", "dist", "case", "class"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Docs)
		testing.expect_value(t, cli.docs_no_color, true)
		expect_slices_eq(t, cli.lib_paths[:], []string{"dist"}, "lib_paths")
		expect_slices_eq(t, cli.targets[:], []string{"case", "class"}, "targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"doc", "->"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Docs)
		expect_slices_eq(t, cli.targets[:], []string{"->"}, "targets")
	}
	{
		cli, err, ok := parse_cli_args([]string{"docs", "--help"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Help)
		testing.expect_value(t, cli.help_topic, CliHelpTopic.Docs)
	}
	{
		cli, err, ok := parse_cli_args([]string{"help", "docs"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Help)
		testing.expect_value(t, cli.help_topic, CliHelpTopic.Docs)
	}
	{
		cli, _, ok := parse_cli_args([]string{"docs"})
		defer destroy_parsed_cli(&cli)
		testing.expect(t, !ok, "expected bare 'stock docs' without topic to return ok=false")
		testing.expect_value(t, cli.help_topic, CliHelpTopic.Docs)
	}
	{
		cli, err, ok := parse_cli_args([]string{"docs", "--json"})
		defer destroy_parsed_cli(&cli)
		testing.expectf(t, ok, "unexpected error: %s", err)
		testing.expect_value(t, cli.mode, CliMode.Docs)
		testing.expect_value(t, cli.docs_json, true)
		testing.expect_value(t, len(cli.targets), 0)
	}
	{
		cli, _, ok := parse_cli_args([]string{"docs", "--json", "match"})
		defer destroy_parsed_cli(&cli)
		testing.expect(t, !ok, "expected 'stock docs --json <topic>' to reject extra query arguments")
	}
}
