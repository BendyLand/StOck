# StOck

**StOck** is an expression-oriented, indentation-sensitive programming language (`.st`) that compiles to a portable little-endian bytecode archive format (`.star`) and runs on a custom stack-based virtual machine written in [Odin](https://odin-lang.org/).

It combines algebraic data types, deep pattern matching, classes and traits, lexical closures, compile-time evaluation (`comptime`), deterministic `defer` cleanup, mark-and-sweep garbage collection, a Batteries-Included standard library, and a built-in `@test` framework.

---

## Features

- **Expressive Type & Object System**
  - `class` and `case class` declarations (primary & auxiliary `def this` constructors, structural equality/hashing, `.copy(...)` overrides, `apply`/`update` indexing sugar, and companion-aware `private` visibility).
  - `trait` interfaces with abstract contracts, concrete default methods, inherited fields, and multiple `with` mixins.
  - Generic `enum` algebraic data types (ADTs), singleton/companion `object` modules, tuples, and parameterized `type` aliases.
- **Exhaustive Pattern Matching**
  - Deeply nested destructuring across `enum` variants, `case class`es, tuples, lists (`Nil`, `head :: tail`), `|` pattern alternatives, `: Type` runtime type guards, `if` boolean guards, and compile-time `enum` exhaustiveness checks.
- **Functions, Closures & Control Flow**
  - First-class functions, currying, `_` placeholder lambdas (`_ * 2`), automatic tuple untupling (`pairs.map((a, b) => a + b)`), named & default arguments, and shared mutable upvalues.
  - `if ... then ... else` expressions, `while ... do` (`break`/`continue`), multi-generator `for ... yield` comprehensions, and block-scoped LIFO `defer` statements that unwind across normal exits, `break`, `continue`, and early `return`s.
- **Compile-Time Evaluation (`comptime`) & `.star` Archives**
  - Pure expressions and `comptime` blocks execute on a sandboxed VM during compilation and serialize resulting primitives, structs, variants, closures, `List`s, `Map`s, `Set`s, `Bytes`, and compiled `Regex`es directly into `.star` constant pools.
- **Mark-and-Sweep Garbage Collection**
  - Per-VM mark-and-sweep collector (`vm/gc.odin`) with re-entrant `temp_roots` tracking across native higher-order callbacks, cleanly collecting cyclic object graphs and short-lived closures.
- **Clean Failure Modes & Located Diagnostics**
  - Lexer, parser, and type errors report `file:line:col`, then echo the offending source line with a caret. Runaway recursion stops with a `StackOverflowError` and a collapsed backtrace instead of crashing (heap-allocated VM frames; set the limit with `STOCK_MAX_CALL_DEPTH`, default 200,000).
- **Built-in `@test` Runner & Native Language Server (`stock lsp`)**
  - Native `@test` annotations and `std.test` (`Assert`) structural assertions executed in isolated VM instances via `stock test` (on `.st` sources or `.star` archives).
  - Built-in JSON-RPC 2.0 Language Server (`./stock lsp`) providing live syntax/type diagnostics, hierarchical document outlines, type & doc-comment hover cards, cross-file go-to-definition, signature help, and type-directed dot/`import`/scope completion.

---

## Building

Requires a recent [Odin](https://odin-lang.org/) compiler:

```sh
# Debug build
odin build . -debug -out:stock

# Optimized release build
odin build . -o:speed -out:stock
```

---

## CLI Usage

Flags (`--emit`, `-o`/`--output`, `-d`/`--disasm`, `-s`/`--star`, `-q`/`--quiet`, `-f`/`--filter`) can be placed in any position before `--` (either before or after the target path / subcommand):

```sh
# Run a .st source file or multi-file package directory (with optional CLI args)
./stock path/to/program.st [args...]
./stock path/to/program.st -- --raw-flag value

# Or run directly as an executable script with `#!/usr/bin/env stock` at line 1
chmod +x path/to/script.st
./path/to/script.st [args...]

# Try the bundled log analyzer (text report, or --format csv / --min-level warn / ...)
./stock examples/logscope.st examples/logscope_sample.log

# Compile to a standalone .star bytecode archive and run it directly
./stock --emit -o app.star path/to/program.st
./stock path/to/program.st -o app.star
./stock app.star [args...]

# Inspect the constant pool and disassembled VM instructions
./stock --disasm path/to/program.st
./stock app.star --disasm

# Run native @test suites (.st source or round-tripped .star archives)
./stock test
./stock test tests/stock/ --star --filter=regex -q

# Start the built-in Language Server over stdio (for Neovim, Helix, VS Code, etc.)
./stock lsp
```

---

## Language Tour

### ADTs, Traits, Pattern Matching & `comptime`

```st
enum Expr:
	case Lit(n: Int)
	case Add(left: Expr, right: Expr)
	case Mul(left: Expr, right: Expr)

	def eval: Int =
		this match
			case Expr.Lit(n)    => n
			case Expr.Add(l, r) => l.eval + r.eval
			case Expr.Mul(l, r) => l.eval * r.eval

val lookupTable: Map[String, Int] = comptime:
	val pairs = for i <- 1 to 5 yield (s"k$i", i * i)
	Map.fromSeq(pairs)

@main def run(args: List[String]): Unit =
	val tree = Expr.Mul(Expr.Add(Expr.Lit(3), Expr.Lit(4)), Expr.Lit(6))
	println(s"eval = ${tree.eval}, k4 = ${lookupTable.getOrElse("k4", 0)}")
```

### Resource Cleanup with `defer` & `Result[T, E]`

```st
def writeSummary(dir: String, lines: List[String]): Result[Int, IoError] =
	val path = Path.join(dir, "report.txt")
	Fs.open(path, "w+") match
		case Err(e) => Err(e)
		case Ok(fh) =>
			defer fh.close()
			for line <- lines do
				val _ = fh.writeLine(line)
			val _ = fh.flush()
			fh.size().map(sz => sz.toInt)
```

### Writing Language Tests (`@test` & `std.test`)

```st
import std.test.*

case class Vec2(x: Double, y: Double):
	def length: Double = Math.hypot(x, y)

@test("Vec2 Euclidean norm and structural equality")
def testVec2(): Unit =
	val v = Vec2(3.0, 4.0)
	assertEq(v.copy(x = 0.0), Vec2(0.0, 4.0))
	assertApprox(v.length, 5.0, 1e-12)
```

---

## Standard Library & API Documentation

Open [`docs/index.html`](docs/index.html) in any browser for the full standalone, offline API reference (with light/dark themes, module-to-method jump bars, and fuzzy search).

| Import / Scope | Exported Modules & Types | Summary |
| --- | --- | --- |
| *(Global Prelude)* | `println`, `print`, `printf`, `eprintln`, `readLine`, `assert` | Console formatting and lazy dynamic-message assertions |
| `Option` / `std.result` | `Option[T]` (`Some`, `None`), `Result[T, E]` (`Ok`, `Err`), `IoError`, `NetError` | Recoverable error handling and combinators |
| `String`, `Char`, `std.text` | `String`, `Char`, `StringBuilder` | UTF-8 runes/bytes, safe numeric parsers (`toIntOpt`, etc.), splitting, padding, mutable builders |
| `std.bytes` | `Bytes` | Dense `u8` buffer, hex/UTF-8 codecs, slicing, little & big-endian binary readers/writers |
| `std.regex` | `Regex`, `RegexMatch` | `.r` regex literals, flags (`i`, `m`, `x`, `u`), capture groups, `$0`..`$9` replacement, splitting |
| `std.collections` | `List`, `Array`, `ArrayBuffer`, `Deque`, `PriorityQueue`, `Map`, `MutableMap`, `Set`, `MutableSet` | Immutable & mutable sequences, ring-buffer deques, min/max/custom heaps, structural hash maps & sets |
| `std.math` | `Math` | Constants (`PI`, `E`, `TAU`), trig/hyperbolic/log, rounding, `floorDiv`/`gcd`/`lcm`, bit intrinsics, seeded PRNG |
| `std.io` | `StdIn`, `StdOut`, `StdErr`, `Console` | Token & line scanners, in-memory stream buffers, `printf` formatting, ANSI terminal styling |
| `std.path` | `Path` | `comptime`-safe lexical path joining, normalization, extensions, relative paths, glob matching |
| `std.fs` | `Fs`, `File`, `SeekFrom`, `FileStat`, `DirEntry` | Whole-file & streaming `File` I/O, seeking, `walkDir`, `glob`, symlinks, atomic copy/rename, temp dirs |
| `std.os` | `Sys` | CLI `args`, environment variables, working directory, executable/temp/home paths, OS/arch/CPU/PID info |
| `std.process` | `Process`, `ProcessResult`, `ChildProcess` | Blocking command/shell execution (with streaming `stdin`) and spawned piped child processes |
| `std.time` | `Time`, `DateTime` | Monotonic timers, `Time.measure`, Unix epoch clocks, thread sleep, `comptime`-safe ISO-8601 dates |
| `std.test` | `@test`, `Assert` (`assertEq`, `assertNe`, `assertApprox`, `assertSome`, `assertOk`, `fail`, ...) | Built-in test annotations and structural assertions |

---

## Repository Structure

```text
.
├── main.odin          # CLI entrypoint (run, --emit, --disasm, test, lsp)
├── lsp/               # Native JSON-RPC 2.0 Language Server (stdio transport, sync & editor intelligence)
├── editors/           # First-party Tree-sitter grammar (parser.c + scanner.c) & Helix editor queries
├── tokens/            # Lexer, indentation layout tracker, string interpolation & unit tests
├── ast/               # Front-end (.st) and IR AST node definitions
├── parser/            # Recursive-descent & Pratt expression/pattern parser
├── compile/           # Multi-package loader, static/generic type checker, comptime evaluator & codegen
├── ops/               # Stack VM opcode definitions
├── instructions/      # Bytecode label resolver, disassembler & portable .star serializer/reader
├── types/             # Tagged runtime value representation
├── heap/              # Heap object definitions & .star constant-pool schemas
├── vm/                # Stack VM execution loop, mark-and-sweep GC & built-in stdlib modules
├── utils/             # Arena & value conversion utilities
├── tests/             # Odin core:testing suites, native @test runner & 16 StOck (.st) test suites
├── examples/          # Example StOck programs, multi-file packages & logscope.st (a ~430-line log analyzer)
└── docs/index.html    # Standalone offline HTML standard library reference
```

---

## Running Tests

StOck is verified at both the **language level** (`.st` and `.star` suites) and the **compiler/VM host level** (Odin `core:testing` with strict memory-leak tracking):

```sh
# 1. Run all 16 StOck language & stdlib suites (.st source + .star archive round-trip)
./run_tests.sh

# 2. Run Odin compiler, serializer, and VM suites with leak/bad-free detection
odin test . -all-packages -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
```

---

## Editor Setup (`stock lsp`)

`./stock lsp` speaks standard LSP 3.17 over `stdin`/`stdout` (defaulting to `--stdio`).

### Helix (`editors/helix/` + `editors/tree-sitter-stock/`)

Run the bundled installer to symlink `stock` onto `~/.local/bin`, compile the native Tree-sitter grammar (`stock.so`) with `cc`, link the highlight/indent/textobject/tag/rainbow queries, and register `stock-lsp`:

```sh
./editors/helix/install.sh
hx --health stock
```

Or configure `~/.config/helix/languages.toml` manually (also see [`editors/helix/languages.toml`](editors/helix/languages.toml)):

```toml
[language-server.stock-lsp]
command = "stock"
args = ["lsp"]

[[language]]
name = "stock"
scope = "source.stock"
file-types = ["st"]
roots = [".git"]
comment-token = "//"
block-comment-tokens = { start = "/*", end = "*/" }
indent = { tab-width = 4, unit = "\t" }
language-servers = ["stock-lsp"]
grammar = "stock"
```

### Neovim (`init.lua`)

```lua
vim.filetype.add({ extension = { st = "stock" } })

vim.api.nvim_create_autocmd("FileType", {
  pattern = "stock",
  callback = function(args)
    vim.lsp.start({
      name = "stock-lsp",
      cmd = { "stock", "lsp" },
      root_dir = vim.fs.root(args.buf, { ".git" }) or vim.fn.getcwd(),
    })
  end,
})
```
