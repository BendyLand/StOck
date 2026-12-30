package stock

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"

import "testrunner"
import "utils"

STOCK_VERSION :: utils.STOCK_VERSION

CliMode :: enum {
	Run,
	Eval,
	Repl,
	Docs,
	Fmt,
	Bundle,
	Emit,
	Merge,
	Info,
	Test,
	Lsp,
	InternalTest,
	Help,
	Version,
}

CliHelpTopic :: enum {
	General,
	Test,
	Lsp,
	Fmt,
	Bundle,
	Repl,
	Docs,
}

ParsedCli :: struct {
	mode:        CliMode,
	help_topic:  CliHelpTopic,
	disasm:      bool,
	out_path:    string,
	target_bin:  string,
	eval_code:   string,
	targets:     [dynamic]string,
	lib_paths:   [dynamic]string,
	prog_args:   [dynamic]string,
	// `stock fmt` options
	fmt_write:   bool,
	fmt_check:   bool,
	fmt_stdout:  bool,
	fmt_stdin:   bool,
	fmt_spaces:  bool,
	fmt_tabsize: int,
	// `stock test` options
	test_opts:   testrunner.StockTestOptions,
	// `stock lsp` options
	lsp_stdio:   bool,
	// `stock docs` options
	docs_no_color: bool,
	docs_json:     bool,
}

destroy_parsed_cli :: proc(cli: ^ParsedCli) {
	delete(cli.targets)
	delete(cli.lib_paths)
	delete(cli.prog_args)
}

print_usage :: proc(to_stdout: bool = false, topic: CliHelpTopic = .General) {
	w := os.stdout if to_stdout else os.stderr
	switch topic {
	case .Test:
		fmt.fprintln(w, "Usage: stock test [options] [file_or_dir...]")
		fmt.fprintln(w, "")
		fmt.fprintln(w, "Options (accepted in any position before '--'):")
		fmt.fprintln(w, "  -s, --star               Compile each suite to a .star archive before running")
		fmt.fprintln(w, "  -q, --quiet              Suppress passing test output (report failures only)")
		fmt.fprintln(w, "  -f, --filter <substr>    Only run tests matching <substr> (also --filter=<substr>)")
		fmt.fprintln(w, "  -L, --lib <dir|file.star> Add precompiled .star library or search directory")
		fmt.fprintln(w, "  -h, --help               Show this help message")
	case .Lsp:
		fmt.fprintln(w, "Usage: stock lsp [--stdio]")
		fmt.fprintln(w, "")
		fmt.fprintln(w, "Options:")
		fmt.fprintln(w, "      --stdio              Communicate over standard input/output (default)")
		fmt.fprintln(w, "  -h, --help               Show this help message")
	case .Fmt:
		fmt.fprintln(w, "Usage: stock fmt [options] <file_or_dir...>")
		fmt.fprintln(w, "       stock fmt [options] --stdin")
		fmt.fprintln(w, "")
		fmt.fprintln(w, "Formats StOck (.st) files and writes the formatted result to stdout by default.")
		fmt.fprintln(w, "")
		fmt.fprintln(w, "Options:")
		fmt.fprintln(w, "  -w, --write              Write formatted source directly back to file(s) in place")
		fmt.fprintln(w, "      --stdout             Write formatted source to stdout (default)")
		fmt.fprintln(w, "      --check              Exit with status 1 if any file would be reformatted")
		fmt.fprintln(w, "      --stdin              Read StOck source from stdin and write formatted output to stdout")
		fmt.fprintln(w, "      --spaces[=<N>]       Indent with N spaces per level instead of tabs (default N=4)")
		fmt.fprintln(w, "  -h, --help               Show this help message")
	case .Bundle:
		fmt.fprintln(w, "Usage: stock bundle [options] <filepath.st | filepath.star | pkg_dir>")
		fmt.fprintln(w, "")
		fmt.fprintln(w, "Options:")
		fmt.fprintln(w, "  -o, --output <exe_path>  Output path for standalone executable")
		fmt.fprintln(w, "      --target-bin <bin>   Host/cross-platform stock VM binary to embed (defaults to running stock)")
		fmt.fprintln(w, "  -L, --lib <dir|file.star> Add precompiled .star library or search directory")
		fmt.fprintln(w, "  -d, --disasm             Print constant pool and disassembled VM instructions")
		fmt.fprintln(w, "  -h, --help               Show this help message")
	case .Repl:
		fmt.fprintln(w, "Usage: stock repl [-L <dir|file.star>] [file.st ...]")
		fmt.fprintln(w, "")
		fmt.fprintln(w, "Options:")
		fmt.fprintln(w, "  -L, --lib <dir|file.star> Add precompiled .star library or search directory")
		fmt.fprintln(w, "  -h, --help               Show this help message")
	case .Docs:
		fmt.fprintln(w, "Usage: stock docs [options] <construct | symbol | std.<module> | Type.member | \"pkg_path\">")
		fmt.fprintln(w, "       stock docs --json")
		fmt.fprintln(w, "")
		fmt.fprintln(w, "Prints documentation, signatures, and syntax examples for StOck language constructs,")
		fmt.fprintln(w, "standard library modules, built-in types, prelude functions, or local/-L packages.")
		fmt.fprintln(w, "")
		fmt.fprintln(w, "Options:")
		fmt.fprintln(w, "      --json               Dump all active compiler language & stdlib API docs as JSON to stdout")
		fmt.fprintln(w, "  -L, --lib <dir|file.star> Add precompiled .star library or search directory")
		fmt.fprintln(w, "      --no-color           Disable ANSI color formatting")
		fmt.fprintln(w, "  -h, --help               Show this help message")
		fmt.fprintln(w, "")
		fmt.fprintln(w, "Examples:")
		fmt.fprintln(w, "  stock docs --json        Export full language & stdlib API reference as JSON")
		fmt.fprintln(w, "  stock docs syntax        List all documented language constructs and keywords")
		fmt.fprintln(w, "  stock docs match         Show pattern matching syntax and examples")
		fmt.fprintln(w, "  stock docs case class    Show immutable record syntax and examples")
		fmt.fprintln(w, "  stock docs std           List all built-in std.* standard library modules")
		fmt.fprintln(w, "  stock docs std.fs        Inspect types, constructors, and methods in std.fs")
		fmt.fprintln(w, "  stock docs File          Inspect File construction and instance methods")
		fmt.fprintln(w, "  stock docs Fs.open       Inspect a specific module or instance method")
	case .General:
		fmt.fprintln(w, "Usage: stock [options] <filepath.st | filepath.star | pkg_dir> [args...]")
		fmt.fprintln(w, "       stock run [--disasm] [-L <lib>] [filepath.st | filepath.star | pkg_dir] [--] [args...]")
		fmt.fprintln(w, "       stock -e '<code>' [args...]")
		fmt.fprintln(w, "       stock repl [-L <lib>] [file.st ...]")
		fmt.fprintln(w, "       stock docs [-L <lib>] [--no-color] <construct | symbol | std.<module>>")
		fmt.fprintln(w, "       stock docs --json")
		fmt.fprintln(w, "       stock fmt [-w | --write] [--check] [--spaces[=<N>]] <file_or_dir...>")
		fmt.fprintln(w, "       stock bundle [-o <out_exe>] [--target-bin <stock_bin>] [-L <lib>] <target>")
		fmt.fprintln(w, "       stock --emit [-o <out.star>] [-L <lib>] [--disasm] <filepath.st | pkg_dir>")
		fmt.fprintln(w, "       stock --merge <a.star> <b.star> [...] -o <out.star> [--disasm]")
		fmt.fprintln(w, "       stock --info <filepath.star | filepath.st | pkg_dir>")
		fmt.fprintln(w, "       stock test [--star] [--quiet] [--filter <substr>] [-L <lib>] [file_or_dir...]")
		fmt.fprintln(w, "       stock lsp [--stdio]")
		fmt.fprintln(w, "")
		fmt.fprintln(w, "Options (must precede <target> when running; accepted anywhere for subcommands/--emit):")
		fmt.fprintln(w, "  -e, --eval '<code>'      Evaluate inline StOck code and forward trailing [args...]")
		fmt.fprintln(w, "      --bundle             Produce a zero-dependency standalone native executable")
		fmt.fprintln(w, "      --emit               Compile .st source/package to a .star bytecode archive")
		fmt.fprintln(w, "  -o, --output <path>      Output path for .star archive or bundled executable")
		fmt.fprintln(w, "  -m, --merge              Combine two or more .star archives into a single .star archive")
		fmt.fprintln(w, "  -i, --info               Inspect packages, classes, and symbols defined in a .star archive")
		fmt.fprintln(w, "  -L, --lib <dir|file.star> Add precompiled .star library or search directory (repeatable)")
		fmt.fprintln(w, "  -d, --disasm             Print constant pool and disassembled VM instructions")
		fmt.fprintln(w, "  -h, --help               Show this help message")
		fmt.fprintln(w, "  -V, --version            Show version information")
	}
}

// Splits `--flag=val` or `-f=val` -> (true, val), or consumes `args[i + 1]` if separate.
consume_flag_value :: proc(
	args: []string,
	i: ^int,
	arg: string,
	short_prefix: string,
	long_prefix: string,
	flag_display: string,
	err_alloc: mem.Allocator,
) -> (val: string, err_msg: string, ok: bool) {
	if long_prefix != "" && strings.has_prefix(arg, long_prefix) && len(arg) > len(long_prefix) && arg[len(long_prefix)] == '=' {
		v := arg[len(long_prefix) + 1:]
		if len(v) == 0 {
			return "", fmt.aprintf("Missing value after '%s='", long_prefix, allocator = err_alloc), false
		}
		return v, "", true
	}
	if short_prefix != "" && strings.has_prefix(arg, short_prefix) && len(arg) > len(short_prefix) {
		if arg[len(short_prefix)] == '=' {
			v := arg[len(short_prefix) + 1:]
			if len(v) == 0 {
				return "", fmt.aprintf("Missing value after '%s='", short_prefix, allocator = err_alloc), false
			}
			return v, "", true
		}
		// Short attached value: `-oout.star` or `-fpattern`
		if len(short_prefix) == 2 && short_prefix[0] == '-' && short_prefix[1] != '-' {
			return arg[2:], "", true
		}
	}
	if i^ + 1 >= len(args) {
		return "", fmt.aprintf("Missing value after '%s'", flag_display, allocator = err_alloc), false
	}
	i^ += 1
	return args[i^], "", true
}

// Consumes a value attached to or immediately following a bundled short flag (e.g. `-sqf=pat` or `-do out.star`).
consume_bundled_short_value :: proc(
	args: []string,
	i: ^int,
	arg: string,
	ci: int,
	short_flag: string,
	value_noun: string,
	err_alloc: mem.Allocator,
) -> (val: string, err_msg: string, ok: bool) {
	if ci + 1 < len(arg) {
		rest := arg[ci + 1:]
		if len(rest) > 0 && rest[0] == '=' do rest = rest[1:]
		if len(rest) == 0 {
			return "", fmt.aprintf("Missing %s after '%s='", value_noun, short_flag, allocator = err_alloc), false
		}
		return rest, "", true
	}
	if i^ + 1 >= len(args) {
		return "", fmt.aprintf("Missing %s after '%s'", value_noun, short_flag, allocator = err_alloc), false
	}
	i^ += 1
	return args[i^], "", true
}

is_output_flag :: proc(arg: string) -> bool {
	if arg == "-o" || arg == "--output" do return true
	if strings.has_prefix(arg, "--output=") do return true
	if len(arg) > 2 && strings.has_prefix(arg, "-o") && arg[2] != '-' do return true
	return false
}

is_filter_flag :: proc(arg: string) -> bool {
	if arg == "-f" || arg == "--filter" do return true
	if strings.has_prefix(arg, "--filter=") do return true
	if len(arg) > 2 && strings.has_prefix(arg, "-f") && arg[2] != '-' do return true
	return false
}

is_lib_flag :: proc(arg: string) -> bool {
	if arg == "-L" || arg == "--lib" do return true
	if strings.has_prefix(arg, "--lib=") do return true
	if len(arg) > 2 && strings.has_prefix(arg, "-L") && arg[2] != '-' do return true
	return false
}

is_eval_flag :: proc(arg: string) -> bool {
	if arg == "-e" || arg == "--eval" do return true
	if strings.has_prefix(arg, "--eval=") do return true
	if len(arg) > 2 && strings.has_prefix(arg, "-e") && arg[2] != '-' do return true
	return false
}

is_target_bin_flag :: proc(arg: string) -> bool {
	if arg == "--target-bin" do return true
	if strings.has_prefix(arg, "--target-bin=") do return true
	return false
}

// Parses `os.args[1:]` in a flexible, position-independent manner while preserving
// program argument forwarding (`stock prog.st [prog_args...]`) and `--` passthrough.
parse_cli_args :: proc(
	raw_args: []string,
	alloc: mem.Allocator = context.allocator,
	err_alloc: mem.Allocator = context.temp_allocator,
) -> (cli: ParsedCli, err_msg: string, ok: bool) {
	cli.targets = make([dynamic]string, 0, len(raw_args), alloc)
	cli.lib_paths = make([dynamic]string, 0, 4, alloc)
	cli.prog_args = make([dynamic]string, 0, len(raw_args), alloc)

	if len(raw_args) == 0 {
		return cli, "No input target or subcommand specified", false
	}

	// ------------------------------------------------------------------------
	// Pass 1: Pre-scan up to `--` to determine active subcommand or compile mode
	// ------------------------------------------------------------------------
	detected_subcmd := ""
	subcmd_index := -1
	saw_emit := false
	saw_explicit_emit := false
	saw_bundle := false
	saw_eval := false
	saw_merge := false
	saw_info := false
	saw_internal_test := false
	saw_positional_before_subcmd := false

	p1 := 0
	for p1 < len(raw_args) {
		a := raw_args[p1]
		if a == "--" {
			break
		}
		if !saw_positional_before_subcmd && detected_subcmd == "" && is_eval_flag(a) {
			saw_eval = true
			break
		}
		if a == "--test" && !saw_positional_before_subcmd && detected_subcmd == "" {
			saw_internal_test = true
			p1 += 1
			continue
		}
		if a == "--bundle" {
			saw_bundle = true
			p1 += 1
			continue
		}
		if is_target_bin_flag(a) {
			saw_bundle = true
			if a == "--target-bin" {
				p1 += 2
				continue
			}
			p1 += 1
			continue
		}
		if a == "--merge" || a == "-m" {
			saw_merge = true
			p1 += 1
			continue
		}
		if a == "--info" || a == "-i" {
			saw_info = true
			p1 += 1
			continue
		}
		if a == "--emit" || is_output_flag(a) {
			saw_emit = true
			if a == "--emit" do saw_explicit_emit = true
			if a == "-o" || a == "--output" {
				p1 += 2
				continue
			}
			p1 += 1
			continue
		}
		if is_lib_flag(a) {
			if a == "-L" || a == "--lib" {
				p1 += 2
				continue
			}
			p1 += 1
			continue
		}
		if is_filter_flag(a) {
			if a == "-f" || a == "--filter" {
				p1 += 2
				continue
			}
			p1 += 1
			continue
		}
		if len(a) > 1 && a[0] == '-' {
			// Combined short flags (`-do out.star`, `-do=out.star`, `-qf pat`, `-qf=pat`, `-id`, `-mo out.star`)
			if a[1] != '-' && len(a) > 2 {
				skip_next := false
				for ci in 1 ..< len(a) {
					ch := a[ci]
					if ch == 'q' || ch == 's' || ch == 'd' || ch == 'h' || ch == 'V' || ch == 'i' || ch == 'm' || ch == 'w' {
						if ch == 'i' do saw_info = true
						if ch == 'm' do saw_merge = true
						continue
					}
					if ch == 'e' && !saw_positional_before_subcmd && detected_subcmd == "" {
						saw_eval = true
						break
					}
					if ch == 'o' || ch == 'f' || ch == 'L' {
						if ch == 'o' do saw_emit = true
						if ci == len(a) - 1 do skip_next = true
						break
					}
					break
				}
				if saw_eval {
					break
				}
				if skip_next {
					p1 += 2
					continue
				}
			}
			p1 += 1
			continue
		}
		if !saw_positional_before_subcmd && detected_subcmd == "" {
			switch a {
			case "test", "lsp", "run", "info", "merge", "bundle", "repl", "docs", "doc", "fmt", "help", "version":
				detected_subcmd = a
				subcmd_index = p1
				p1 += 1
				continue
			}
			saw_positional_before_subcmd = true
			// Direct execution (`stock [host_opts] <target> [prog_args...]`) stops parsing
			// host flags as soon as `<target>` is encountered, forwarding all trailing tokens
			// verbatim into `Sys.args` (just like `stock -e`, `python`, `node`, and `#!` runners).
			if !saw_emit && !saw_bundle && !saw_merge && !saw_info && !saw_internal_test {
				break
			}
		}
		p1 += 1
	}

	if saw_internal_test && detected_subcmd == "" && !saw_emit && !saw_info && !saw_merge && !saw_bundle && !saw_eval {
		for a, idx in raw_args {
			if a == "--test" do continue
			if a == "-h" || a == "--help" {
				cli.mode = .Help
				return cli, "", true
			}
			_ = idx
			return cli, fmt.aprintf("Unexpected argument '%s' with '--test'", a, allocator = err_alloc), false
		}
		cli.mode = .InternalTest
		return cli, "", true
	}

	// ------------------------------------------------------------------------
	// Pass 2: Mode-specific flexible parsing
	// ------------------------------------------------------------------------
	switch detected_subcmd {
	case "version":
		cli.mode = .Version
		for a, idx in raw_args {
			if idx == subcmd_index || a == "-V" || a == "--version" do continue
			if a == "-h" || a == "--help" {
				cli.mode = .Help
				return cli, "", true
			}
			return cli, fmt.aprintf("Unexpected argument '%s' for 'stock version'", a, allocator = err_alloc), false
		}
		return cli, "", true

	case "help":
		cli.mode = .Help
		for a, idx in raw_args {
			if idx == subcmd_index || a == "-h" || a == "--help" do continue
			switch a {
			case "test":
				cli.help_topic = .Test
			case "lsp":
				cli.help_topic = .Lsp
			case "fmt":
				cli.help_topic = .Fmt
			case "bundle":
				cli.help_topic = .Bundle
			case "repl":
				cli.help_topic = .Repl
			case "docs", "doc":
				cli.help_topic = .Docs
			case "run", "info", "merge":
				cli.help_topic = .General
			case:
				return cli, fmt.aprintf("Unknown help topic '%s'", a, allocator = err_alloc), false
			}
		}
		return cli, "", true

	case "lsp":
		cli.mode = .Lsp
		cli.lsp_stdio = true
		i := 0
		for i < len(raw_args) {
			if i == subcmd_index {
				i += 1
				continue
			}
			a := raw_args[i]
			if a == "--stdio" {
				cli.lsp_stdio = true
			} else if a == "-h" || a == "--help" {
				cli.mode = .Help
				cli.help_topic = .Lsp
				return cli, "", true
			} else {
				return cli, fmt.aprintf("Unknown 'stock lsp' option: '%s' (expected '--stdio')", a, allocator = err_alloc), false
			}
			i += 1
		}
		return cli, "", true

	case "test":
		cli.mode = .Test
		after_dd := false
		i := 0
		for i < len(raw_args) {
			if i == subcmd_index {
				i += 1
				continue
			}
			a := raw_args[i]
			if !after_dd && a == "--" {
				after_dd = true
				i += 1
				continue
			}
			if after_dd {
				append(&cli.targets, a)
				i += 1
				continue
			}
			if a == "--star" || a == "-s" {
				cli.test_opts.via_star = true
			} else if a == "--quiet" || a == "-q" {
				cli.test_opts.quiet = true
			} else if a == "-h" || a == "--help" {
				cli.mode = .Help
				cli.help_topic = .Test
				return cli, "", true
			} else if is_filter_flag(a) {
				val, emsg, vok := consume_flag_value(raw_args, &i, a, "-f", "--filter", "--filter", err_alloc)
				if !vok do return cli, emsg, false
				cli.test_opts.filter = val
			} else if is_lib_flag(a) {
				val, emsg, vok := consume_flag_value(raw_args, &i, a, "-L", "--lib", "-L", err_alloc)
				if !vok do return cli, emsg, false
				append(&cli.lib_paths, val)
			} else if len(a) > 2 && a[0] == '-' && a[1] != '-' {
				// Bundled short flags (`-sq`, `-qs`, `-qf pattern`)
				for ci in 1 ..< len(a) {
					switch a[ci] {
					case 's':
						cli.test_opts.via_star = true
					case 'q':
						cli.test_opts.quiet = true
					case 'h':
						cli.mode = .Help
						cli.help_topic = .Test
						return cli, "", true
					case 'f':
						val, emsg, vok := consume_bundled_short_value(raw_args, &i, a, ci, "-f", "pattern", err_alloc)
						if !vok do return cli, emsg, false
						cli.test_opts.filter = val
						break
					case 'L':
						val, emsg, vok := consume_bundled_short_value(raw_args, &i, a, ci, "-L", "library path", err_alloc)
						if !vok do return cli, emsg, false
						append(&cli.lib_paths, val)
						break
					case:
						return cli, fmt.aprintf("Unknown short option '-%c' in '%s' for 'stock test'", a[ci], a, allocator = err_alloc), false
					}
					if a[ci] == 'f' || a[ci] == 'L' do break
				}
			} else if len(a) > 1 && a[0] == '-' {
				return cli, fmt.aprintf("Unknown option '%s' for 'stock test'", a, allocator = err_alloc), false
			} else {
				append(&cli.targets, a)
			}
			i += 1
		}
		cli.test_opts.targets = cli.targets[:]
		cli.test_opts.lib_paths = cli.lib_paths[:]
		return cli, "", true

	case "repl":
		cli.mode = .Repl
		i := 0
		for i < len(raw_args) {
			if i == subcmd_index {
				i += 1
				continue
			}
			a := raw_args[i]
			if a == "-h" || a == "--help" {
				cli.mode = .Help
				cli.help_topic = .Repl
				return cli, "", true
			} else if is_lib_flag(a) {
				val, emsg, vok := consume_flag_value(raw_args, &i, a, "-L", "--lib", "-L", err_alloc)
				if !vok do return cli, emsg, false
				append(&cli.lib_paths, val)
			} else if len(a) > 1 && a[0] == '-' {
				return cli, fmt.aprintf("Unknown 'stock repl' option '%s'", a, allocator = err_alloc), false
			} else {
				append(&cli.targets, a)
			}
			i += 1
		}
		return cli, "", true

	case "docs", "doc":
		cli.mode = .Docs
		cli.help_topic = .Docs
		after_dd := false
		i := 0
		for i < len(raw_args) {
			if i == subcmd_index {
				i += 1
				continue
			}
			a := raw_args[i]
			if !after_dd && a == "--" {
				after_dd = true
				i += 1
				continue
			}
			if after_dd {
				append(&cli.targets, a)
				i += 1
				continue
			}
			if a == "-h" || a == "--help" {
				cli.mode = .Help
				cli.help_topic = .Docs
				return cli, "", true
			} else if a == "--json" {
				cli.docs_json = true
			} else if a == "--no-color" {
				cli.docs_no_color = true
			} else if is_lib_flag(a) {
				val, emsg, vok := consume_flag_value(raw_args, &i, a, "-L", "--lib", "-L", err_alloc)
				if !vok do return cli, emsg, false
				append(&cli.lib_paths, val)
			} else if len(a) > 1 && a[0] == '-' && a != "->" && !(a[1] >= '0' && a[1] <= '9') {
				return cli, fmt.aprintf("Unknown option '%s' for 'stock docs'", a, allocator = err_alloc), false
			} else {
				append(&cli.targets, a)
			}
			i += 1
		}
		if cli.docs_json {
			if len(cli.targets) > 0 {
				return cli, "Cannot combine '--json' with a query topic ('stock docs --json' dumps the entire API)", false
			}
			return cli, "", true
		}
		if len(cli.targets) == 0 {
			return cli, "Missing topic or symbol for 'stock docs'", false
		}
		return cli, "", true

	case "fmt":
		cli.mode = .Fmt
		cli.help_topic = .Fmt
		cli.fmt_tabsize = 4
		after_dd := false
		i := 0
		for i < len(raw_args) {
			if i == subcmd_index {
				i += 1
				continue
			}
			a := raw_args[i]
			if !after_dd && a == "--" {
				after_dd = true
				i += 1
				continue
			}
			if after_dd {
				append(&cli.targets, a)
				i += 1
				continue
			}
			if a == "-w" || a == "--write" || a == "--in-place" {
				cli.fmt_write = true
			} else if a == "--check" {
				cli.fmt_check = true
			} else if a == "--stdout" {
				cli.fmt_stdout = true
			} else if a == "--stdin" || a == "-" {
				cli.fmt_stdin = true
			} else if a == "--spaces" {
				cli.fmt_spaces = true
			} else if strings.has_prefix(a, "--spaces=") {
				cli.fmt_spaces = true
				num_str := a[len("--spaces="):]
				n, nok := strconv.parse_int(num_str)
				if !nok || n < 1 || n > 16 {
					return cli, fmt.aprintf("Invalid space count in '%s' (expected 1..16)", a, allocator = err_alloc), false
				}
				cli.fmt_tabsize = n
			} else if a == "-h" || a == "--help" {
				cli.mode = .Help
				cli.help_topic = .Fmt
				return cli, "", true
			} else if len(a) > 1 && a[0] == '-' {
				return cli, fmt.aprintf("Unknown option '%s' for 'stock fmt'", a, allocator = err_alloc), false
			} else {
				append(&cli.targets, a)
			}
			i += 1
		}
		if cli.fmt_write && cli.fmt_stdout {
			return cli, "Cannot combine '--write' with '--stdout' in 'stock fmt'", false
		}
		if cli.fmt_write && cli.fmt_check {
			return cli, "Cannot combine '--write' with '--check' in 'stock fmt'", false
		}
		if cli.fmt_write && cli.fmt_stdin {
			return cli, "Cannot combine '--write' with '--stdin' in 'stock fmt'", false
		}
		if cli.fmt_stdin && len(cli.targets) > 0 {
			return cli, "Cannot combine '--stdin' with file or directory paths in 'stock fmt'", false
		}
		if !cli.fmt_stdin && len(cli.targets) == 0 {
			return cli, "Missing file or directory path for 'stock fmt'", false
		}
		return cli, "", true
	}

	// ------------------------------------------------------------------------
	// Eval one-liner mode (`stock -e '<code>' [args...]` / `stock --eval ...`)
	// ------------------------------------------------------------------------
	if saw_eval && detected_subcmd == "" {
		cli.mode = .Eval
		got_eval := false
		after_dd := false
		i := 0
		for i < len(raw_args) {
			a := raw_args[i]
			if !got_eval {
				if a == "--disasm" || a == "-d" {
					cli.disasm = true
				} else if a == "-h" || a == "--help" {
					cli.mode = .Help
					return cli, "", true
				} else if a == "-V" || a == "--version" {
					cli.mode = .Version
					return cli, "", true
				} else if is_lib_flag(a) {
					val, emsg, vok := consume_flag_value(raw_args, &i, a, "-L", "--lib", "-L", err_alloc)
					if !vok do return cli, emsg, false
					append(&cli.lib_paths, val)
				} else if is_eval_flag(a) {
					val, emsg, vok := consume_flag_value(raw_args, &i, a, "-e", "--eval", "-e", err_alloc)
					if !vok do return cli, emsg, false
					cli.eval_code = val
					got_eval = true
				} else if len(a) > 2 && a[0] == '-' && a[1] != '-' {
					for ci in 1 ..< len(a) {
						switch a[ci] {
						case 'd':
							cli.disasm = true
						case 'h':
							cli.mode = .Help
							return cli, "", true
						case 'V':
							cli.mode = .Version
							return cli, "", true
						case 'L':
							val, emsg, vok := consume_bundled_short_value(raw_args, &i, a, ci, "-L", "library path", err_alloc)
							if !vok do return cli, emsg, false
							append(&cli.lib_paths, val)
						case 'e':
							val, emsg, vok := consume_bundled_short_value(raw_args, &i, a, ci, "-e", "inline code", err_alloc)
							if !vok do return cli, emsg, false
							cli.eval_code = val
							got_eval = true
						case:
							return cli, fmt.aprintf("Unknown short option '-%c' in '%s'", a[ci], a, allocator = err_alloc), false
						}
						if a[ci] == 'L' || a[ci] == 'e' do break
					}
				} else {
					return cli, fmt.aprintf("Unexpected option '%s' before '-e'", a, allocator = err_alloc), false
				}
			} else {
				if !after_dd && a == "--" {
					after_dd = true
					i += 1
					continue
				}
				append(&cli.prog_args, a)
			}
			i += 1
		}
		if !got_eval {
			return cli, "Missing inline code after '-e'", false
		}
		return cli, "", true
	}

	// ------------------------------------------------------------------------
	// Bundle mode (`stock bundle ...` or `--bundle`)
	// ------------------------------------------------------------------------
	if (saw_bundle || detected_subcmd == "bundle") && detected_subcmd != "run" {
		if saw_explicit_emit {
			return cli, "Cannot combine '--bundle' with '--emit'", false
		}
		if saw_merge {
			return cli, "Cannot combine '--bundle' with '--merge'", false
		}
		if saw_info {
			return cli, "Cannot combine '--bundle' with '--info'", false
		}
		cli.mode = .Bundle
		after_dd := false
		i := 0
		for i < len(raw_args) {
			if i == subcmd_index {
				i += 1
				continue
			}
			a := raw_args[i]
			if !after_dd && a == "--" {
				after_dd = true
				i += 1
				continue
			}
			if after_dd {
				append(&cli.targets, a)
				i += 1
				continue
			}
			if a == "--bundle" {
				// already in Bundle mode
			} else if a == "--disasm" || a == "-d" {
				cli.disasm = true
			} else if a == "-h" || a == "--help" {
				cli.mode = .Help
				cli.help_topic = .Bundle
				return cli, "", true
			} else if a == "-V" || a == "--version" {
				cli.mode = .Version
				return cli, "", true
			} else if is_target_bin_flag(a) {
				val, emsg, vok := consume_flag_value(raw_args, &i, a, "", "--target-bin", "--target-bin", err_alloc)
				if !vok do return cli, emsg, false
				cli.target_bin = val
			} else if is_output_flag(a) {
				val, emsg, vok := consume_flag_value(raw_args, &i, a, "-o", "--output", "-o", err_alloc)
				if !vok do return cli, emsg, false
				cli.out_path = val
			} else if is_lib_flag(a) {
				val, emsg, vok := consume_flag_value(raw_args, &i, a, "-L", "--lib", "-L", err_alloc)
				if !vok do return cli, emsg, false
				append(&cli.lib_paths, val)
			} else if len(a) > 2 && a[0] == '-' && a[1] != '-' {
				for ci in 1 ..< len(a) {
					switch a[ci] {
					case 'd':
						cli.disasm = true
					case 'h':
						cli.mode = .Help
						cli.help_topic = .Bundle
						return cli, "", true
					case 'V':
						cli.mode = .Version
						return cli, "", true
					case 'o':
						val, emsg, vok := consume_bundled_short_value(raw_args, &i, a, ci, "-o", "output path", err_alloc)
						if !vok do return cli, emsg, false
						cli.out_path = val
					case 'L':
						val, emsg, vok := consume_bundled_short_value(raw_args, &i, a, ci, "-L", "library path", err_alloc)
						if !vok do return cli, emsg, false
						append(&cli.lib_paths, val)
					case:
						return cli, fmt.aprintf("Unknown short option '-%c' in '%s'", a[ci], a, allocator = err_alloc), false
					}
					if a[ci] == 'o' || a[ci] == 'L' do break
				}
			} else if len(a) > 1 && a[0] == '-' {
				return cli, fmt.aprintf("Unknown option '%s' for 'stock bundle'", a, allocator = err_alloc), false
			} else {
				append(&cli.targets, a)
			}
			i += 1
		}
		if len(cli.targets) == 0 && os.exists("stock.toml") {
			append(&cli.targets, ".")
		}
		if len(cli.targets) == 0 {
			return cli, "Missing input .st / .star file or package directory for 'stock bundle'", false
		}
		if len(cli.targets) > 1 {
			return cli, "Expected a single target for 'stock bundle'", false
		}
		return cli, "", true
	}

	// ------------------------------------------------------------------------
	// Merge mode (`--merge` / `-m` or `stock merge ...`, unless explicit `run`)
	// ------------------------------------------------------------------------
	if (saw_merge || detected_subcmd == "merge") && detected_subcmd != "run" {
		if saw_explicit_emit {
			return cli, "Cannot combine '--merge' with '--emit'", false
		}
		if saw_info {
			return cli, "Cannot combine '--merge' with '--info'", false
		}
		cli.mode = .Merge
		after_dd := false
		i := 0
		for i < len(raw_args) {
			if i == subcmd_index {
				i += 1
				continue
			}
			a := raw_args[i]
			if !after_dd && a == "--" {
				after_dd = true
				i += 1
				continue
			}
			if after_dd {
				append(&cli.targets, a)
				i += 1
				continue
			}
			if a == "--merge" || a == "-m" {
				// already in Merge mode
			} else if a == "--disasm" || a == "-d" {
				cli.disasm = true
			} else if a == "-h" || a == "--help" {
				cli.mode = .Help
				return cli, "", true
			} else if a == "-V" || a == "--version" {
				cli.mode = .Version
				return cli, "", true
			} else if is_output_flag(a) {
				val, emsg, vok := consume_flag_value(raw_args, &i, a, "-o", "--output", "-o", err_alloc)
				if !vok do return cli, emsg, false
				cli.out_path = val
			} else if len(a) > 2 && a[0] == '-' && a[1] != '-' {
				for ci in 1 ..< len(a) {
					switch a[ci] {
					case 'm':
						// already in Merge mode
					case 'd':
						cli.disasm = true
					case 'h':
						cli.mode = .Help
						return cli, "", true
					case 'V':
						cli.mode = .Version
						return cli, "", true
					case 'o':
						val, emsg, vok := consume_bundled_short_value(raw_args, &i, a, ci, "-o", "output path", err_alloc)
						if !vok do return cli, emsg, false
						cli.out_path = val
					case:
						return cli, fmt.aprintf("Unknown short option '-%c' in '%s'", a[ci], a, allocator = err_alloc), false
					}
					if a[ci] == 'o' do break
				}
			} else if len(a) > 1 && a[0] == '-' {
				return cli, fmt.aprintf("Unknown option '%s'", a, allocator = err_alloc), false
			} else {
				append(&cli.targets, a)
			}
			i += 1
		}

		if len(cli.targets) < 2 {
			return cli, "Expected at least two .star archives for '--merge'", false
		}
		if cli.out_path == "" {
			return cli, "Missing output path '-o <out.star>' for '--merge'", false
		}
		return cli, "", true
	}

	// ------------------------------------------------------------------------
	// Info mode (`--info` / `-i` or `stock info ...`, unless explicit `run`)
	// ------------------------------------------------------------------------
	if (saw_info || detected_subcmd == "info") && detected_subcmd != "run" {
		if saw_emit {
			return cli, "Cannot combine '--info' with '--emit' or '-o'", false
		}
		cli.mode = .Info
		after_dd := false
		i := 0
		for i < len(raw_args) {
			if i == subcmd_index {
				i += 1
				continue
			}
			a := raw_args[i]
			if !after_dd && a == "--" {
				after_dd = true
				i += 1
				continue
			}
			if after_dd {
				append(&cli.targets, a)
				i += 1
				continue
			}
			if a == "--info" || a == "-i" {
				// already in Info mode
			} else if a == "--disasm" || a == "-d" {
				cli.disasm = true
			} else if a == "-h" || a == "--help" {
				cli.mode = .Help
				return cli, "", true
			} else if a == "-V" || a == "--version" {
				cli.mode = .Version
				return cli, "", true
			} else if is_lib_flag(a) {
				val, emsg, vok := consume_flag_value(raw_args, &i, a, "-L", "--lib", "-L", err_alloc)
				if !vok do return cli, emsg, false
				append(&cli.lib_paths, val)
			} else if len(a) > 2 && a[0] == '-' && a[1] != '-' {
				for ci in 1 ..< len(a) {
					switch a[ci] {
					case 'i':
						// already in Info mode
					case 'd':
						cli.disasm = true
					case 'h':
						cli.mode = .Help
						return cli, "", true
					case 'V':
						cli.mode = .Version
						return cli, "", true
					case 'L':
						val, emsg, vok := consume_bundled_short_value(raw_args, &i, a, ci, "-L", "library path", err_alloc)
						if !vok do return cli, emsg, false
						append(&cli.lib_paths, val)
					case:
						return cli, fmt.aprintf("Unknown short option '-%c' in '%s'", a[ci], a, allocator = err_alloc), false
					}
					if a[ci] == 'L' do break
				}
			} else if len(a) > 1 && a[0] == '-' {
				return cli, fmt.aprintf("Unknown option '%s'", a, allocator = err_alloc), false
			} else {
				append(&cli.targets, a)
			}
			i += 1
		}

		if len(cli.targets) == 0 {
			return cli, "Missing input .star / .st file or package directory for '--info'", false
		}
		return cli, "", true
	}

	// ------------------------------------------------------------------------
	// Emit mode (`--emit` or `-o` / `--output` anywhere before `--`, unless explicit `run`)
	// ------------------------------------------------------------------------
	if saw_emit && detected_subcmd != "run" {
		cli.mode = .Emit
		after_dd := false
		i := 0
		for i < len(raw_args) {
			a := raw_args[i]
			if !after_dd && a == "--" {
				after_dd = true
				i += 1
				continue
			}
			if after_dd {
				append(&cli.targets, a)
				i += 1
				continue
			}
			if a == "--emit" {
				// already in Emit mode
			} else if a == "--disasm" || a == "-d" {
				cli.disasm = true
			} else if a == "-h" || a == "--help" {
				cli.mode = .Help
				return cli, "", true
			} else if a == "-V" || a == "--version" {
				cli.mode = .Version
				return cli, "", true
			} else if is_output_flag(a) {
				val, emsg, vok := consume_flag_value(raw_args, &i, a, "-o", "--output", "-o", err_alloc)
				if !vok do return cli, emsg, false
				cli.out_path = val
			} else if is_lib_flag(a) {
				val, emsg, vok := consume_flag_value(raw_args, &i, a, "-L", "--lib", "-L", err_alloc)
				if !vok do return cli, emsg, false
				append(&cli.lib_paths, val)
			} else if len(a) > 2 && a[0] == '-' && a[1] != '-' {
				for ci in 1 ..< len(a) {
					switch a[ci] {
					case 'd':
						cli.disasm = true
					case 'h':
						cli.mode = .Help
						return cli, "", true
					case 'V':
						cli.mode = .Version
						return cli, "", true
					case 'o':
						val, emsg, vok := consume_bundled_short_value(raw_args, &i, a, ci, "-o", "output path", err_alloc)
						if !vok do return cli, emsg, false
						cli.out_path = val
					case 'L':
						val, emsg, vok := consume_bundled_short_value(raw_args, &i, a, ci, "-L", "library path", err_alloc)
						if !vok do return cli, emsg, false
						append(&cli.lib_paths, val)
					case:
						return cli, fmt.aprintf("Unknown short option '-%c' in '%s'", a[ci], a, allocator = err_alloc), false
					}
					if a[ci] == 'o' || a[ci] == 'L' do break
				}
			} else if len(a) > 1 && a[0] == '-' {
				return cli, fmt.aprintf("Unknown option '%s'", a, allocator = err_alloc), false
			} else {
				append(&cli.targets, a)
			}
			i += 1
		}

		if len(cli.targets) == 0 {
			return cli, "Missing input .st file or package directory for '--emit'", false
		}
		if cli.out_path != "" && len(cli.targets) > 1 {
			return cli, "Cannot use '-o' with multiple input targets", false
		}
		return cli, "", true
	}

	// ------------------------------------------------------------------------
	// Run mode (default `stock [flags] <target> [prog_args...]` or `stock run ...`)
	// ------------------------------------------------------------------------
	cli.mode = .Run
	after_dd := false
	i := 0
	for i < len(raw_args) {
		if i == subcmd_index {
			i += 1
			continue
		}
		a := raw_args[i]
		if !after_dd && a == "--" {
			after_dd = true
			if len(cli.targets) == 0 && detected_subcmd == "run" && os.exists("stock.toml") {
				append(&cli.targets, ".")
			}
			i += 1
			continue
		}
		if after_dd {
			if len(cli.targets) == 0 {
				append(&cli.targets, a)
			} else {
				append(&cli.prog_args, a)
			}
			i += 1
			continue
		}

		if len(cli.targets) == 0 {
			// Before `<target>`: parse `stock` options and catch typos on unknown flags
			if a == "--disasm" || a == "-d" {
				cli.disasm = true
			} else if a == "-h" || a == "--help" {
				cli.mode = .Help
				return cli, "", true
			} else if a == "-V" || a == "--version" {
				cli.mode = .Version
				return cli, "", true
			} else if a == "--emit" || is_output_flag(a) {
				return cli, "Cannot use '--emit' or '-o' with 'stock run' (use 'stock --emit ...')", false
			} else if a == "--info" || a == "-i" {
				return cli, "Cannot use '--info' with 'stock run' (use 'stock --info ...')", false
			} else if a == "--merge" || a == "-m" {
				return cli, "Cannot use '--merge' with 'stock run' (use 'stock --merge ...')", false
			} else if is_lib_flag(a) {
				val, emsg, vok := consume_flag_value(raw_args, &i, a, "-L", "--lib", "-L", err_alloc)
				if !vok do return cli, emsg, false
				append(&cli.lib_paths, val)
			} else if len(a) > 2 && a[0] == '-' && a[1] != '-' && !os.exists(a) {
				for ci in 1 ..< len(a) {
					switch a[ci] {
					case 'd':
						cli.disasm = true
					case 'h':
						cli.mode = .Help
						return cli, "", true
					case 'V':
						cli.mode = .Version
						return cli, "", true
					case 'o':
						return cli, "Cannot use '--emit' or '-o' with 'stock run' (use 'stock --emit ...')", false
					case 'i':
						return cli, "Cannot use '--info' with 'stock run' (use 'stock --info ...')", false
					case 'm':
						return cli, "Cannot use '--merge' with 'stock run' (use 'stock --merge ...')", false
					case 'L':
						val, emsg, vok := consume_bundled_short_value(raw_args, &i, a, ci, "-L", "library path", err_alloc)
						if !vok do return cli, emsg, false
						append(&cli.lib_paths, val)
					case:
						return cli, fmt.aprintf("Unknown short option '-%c' in '%s'", a[ci], a, allocator = err_alloc), false
					}
					if a[ci] == 'L' do break
				}
			} else if len(a) > 1 && a[0] == '-' && !os.exists(a) {
				return cli, fmt.aprintf("Unknown option '%s'", a, allocator = err_alloc), false
			} else {
				append(&cli.targets, a)
			}
		} else {
			// After `<target>` in Run mode: forward every trailing argument (including
			// `-d`, `--disasm`, `-h`, `--help`, `-o`, `-2d`, etc.) verbatim into `Sys.args`.
			append(&cli.prog_args, a)
		}
		i += 1
	}

	if len(cli.targets) == 0 && detected_subcmd == "run" && os.exists("stock.toml") {
		append(&cli.targets, ".")
	}
	if len(cli.targets) == 0 {
		return cli, "Missing input .st / .star file or package directory", false
	}
	return cli, "", true
}
