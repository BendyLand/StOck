# StOck

**StOck** is an expressive, statically typed programming language (`.st`) with clean indentation-based syntax and a batteries-included standard library. You can run `.st` files and `-e` one-liners directly like scripts, explore interactively in `stock repl`, compile multi-file `stock.toml` projects into portable `.star` bytecode archives, or produce zero-dependency single-file native executables with `stock bundle` — all powered by a lightweight virtual machine written in [Odin](https://odin-lang.org/).

**Documentation:** [https://bendyland.github.io/StOck/](https://bendyland.github.io/StOck/)

---

## Quick Start

### 1. Build `stock`

Requires a recent [Odin](https://odin-lang.org/) compiler (zero external runtime dependencies):

```sh
odin build . -o:speed -out:stock
```

### 2. Run Your First Script

Create `hello.st`—no wrapper class or ceremony required:

```scala
val name = "world"
println(s"Hello, $name!")
```

Run it directly:

```sh
./stock hello.st
# Hello, world!
```

Want to see a real program right away? Try the bundled log analyzer on its sample log file:

```sh
./stock examples/logscope.st examples/logscope_sample.log
```

---

## A Quick Taste of StOck

### 1. Everyday Basics: Type Inference, Interpolation & Collections

```scala
val scores = List(72, 88, 95, 64, 91)
val honorRoll = scores.filter(_ >= 85).map(s => s"$s pts")

println(s"Top scores (${honorRoll.length}): $honorRoll")
// Top scores (3): List(88 pts, 95 pts, 91 pts)
```

### 2. Expressive Data: `enum`, `case class` & Pattern Matching

```scala
enum Shape:
	case Circle(radius: Double)
	case Rectangle(width: Double, height: Double)

	def area: Double =
		this match
			case Shape.Circle(r)       => Math.PI * r * r
			case Shape.Rectangle(w, h) => w * h

@main def run(): Unit =
	val shapes = List(Shape.Circle(2.0), Shape.Rectangle(3.0, 5.0))
	for s <- shapes do
		printf("area = %.2f\n", s.area)
```

### 3. Safe Errors & Automatic Cleanup: `Result`, `?` & `defer`

```scala
def writeSummary(dir: String, lines: List[String]): Result[Int, IoError] =
	val path = Path.join(dir, "report.txt")
	val fh = Fs.open(path, "w+")?
	defer fh.close()
	for line <- lines do
		val _ = fh.writeLine(line)?
	fh.flush()?
	Ok(fh.size()?.toInt)
```

---

## Documentation & Learning Path

Start with the [interactive browser docs](https://bendyland.github.io/StOck/) or read the step-by-step Markdown guides right in your editor:

| Guide | What You'll Learn |
| --- | --- |
| **[Interactive Browser Docs](https://bendyland.github.io/StOck/)** | Full site (also available offline at [`docs/index.html`](docs/index.html)) with **Start Here**, **Language Guide**, **Standard Library Reference**, light/dark themes, and `/` (`Ctrl+K`) fuzzy search |
| **[1. Getting Started](docs/01-getting-started.md)** | Building `stock`, running `.st` scripts, `-e` one-liners, `stock repl`, `stock docs`, `stock fmt`, `@main` CLI arguments, and editor setup |
| **[2. Language Basics](docs/02-language-basics.md)** | `val` vs `var`, everyday types (including `ULong`), `s"..."` & `s"""..."""` strings, indentation & brace blocks, `if` / `for` / `while`, functions, variadics (`T*` / `xs*`), `@tailrec`, & lambdas |
| **[3. Data Modeling & Pattern Matching](docs/03-data-and-matching.md)** | Tuples, generic `case class` records & `enum` ADTs, `sealed trait` hierarchies, `type` aliases, exhaustive `match` & `unapply` extractors, `extension` methods, type bounds, `class`, `trait`, and `object` |
| **[4. Collections, Errors & Files](docs/04-collections-and-errors.md)** | `List`, `Map`, `Set`, lazy `Iterator`s, `Ordering`, `Option[T]`, `Result[T, E]`, `?` & monadic `for ... yield`, file I/O (`Fs`, `Path`), and `defer` |
| **[5. Packages, Testing & Distribution](docs/05-modules-testing-and-more.md)** | Multi-file `package` / `import` & `stock.toml`, `@test` suites, `.star` libraries (`--info`, `--merge`), `stock bundle` native executables, multi-core `Task` / `Channel` / `Signal`, `std.ffi`, and `comptime` |

---

## CLI Cheat Sheet

When running a script or package directly (`stock [options] <target> [args...]`), host flags precede `<target>` and every argument after `<target>` is forwarded directly to your StOck program—behaving identically to a bundled native binary (for subcommands and `--emit` / `--merge` / `--info` / `bundle`, options can appear before or after the target):

```sh
# Run a .st file, stock.toml project directory, or -e one-liner
./stock path/to/program.st [args...]
./stock -e 'println(Sys.args.map(_.toUpperCase))' hello world

# Launch the interactive REPL (auto-indent, live highlighting, Tab completion, Ctrl+R history, :type, :doc, :time, :paste, :load/:save)
./stock repl [-L path/to/libs] [file.st ...]

# Look up documentation for any language construct, std.* module, built-in type, or method from the terminal
./stock docs syntax
./stock docs match
./stock docs std.fs
./stock docs File

# Format .st source files (prints to stdout by default; pass -w / --write to modify in place)
./stock fmt path/to/program.st
./stock fmt -w src/
./stock fmt --check src/

# Run directly as an executable script (`#!/usr/bin/env stock` on line 1)
chmod +x path/to/script.st
./path/to/script.st [args...]

# Run built-in @test unit test suites (add --star / -s to test compiled .star archives)
./stock test
./stock test --star tests/stock/ --filter=regex -q

# Bundle into a zero-dependency standalone native executable (add --target-bin to cross-bundle)
./stock bundle path/to/program.st -o my_app
./my_app --custom-flag value

# Compile to a portable .star bytecode archive (or inspect / merge .star libraries)
./stock --emit path/to/program.st -o app.star
./stock --info app.star
./stock --merge lib_a.star lib_b.star -o combined.star
./stock app.star [args...]

# Inspect the constant pool and disassembled VM instructions
./stock --disasm path/to/program.st

# Start the built-in Language Server over stdio (for Helix, Neovim, VS Code, etc.)
./stock lsp
```

---

## Standard Library Overview

All standard library types, modules, and test assertions (`println`, `String`, `List`, `Map`, `Set`, `Option`, `Result`, `Fs`, `File`, `Path`, `Math`, `Json`, `Toml`, `Http`, `Net`, `Task`, `Channel`, `Ffi`, `CPtr`, `assertEq`, etc.) are built-in at the top level and ready to use without imports (while keeping their `std.*` package hierarchy for `stock docs` / `:doc`, plus optional `import std.<module>.*` / `import std.<module>` support for wildcard members or aliases). Browse the [Standard Library Reference](https://bendyland.github.io/StOck/#stdlib) (or [`docs/index.html`](docs/index.html) offline) for every signature and example.

| Area | Modules & Types | Highlights |
| --- | --- | --- |
| **Core & Errors** | Prelude, `Option[T]`, `Result[T, E]`, `IoError`, `NetError` | `println`, `printf`, `readLine` (`Option[String]`), `?` early-return, monadic `for ... yield` |
| **Text, Bytes & Regex** | `String`, `Char`, `StringBuilder`, `Bytes`, `Regex`, `ULong` | UTF-8 helpers, `0o755` octal & `u64` `ULong` (`0xFFuL`) literals, `f32`/`f64`/`u64` endian binary I/O, capture groups |
| **Data & Encodings** | `Json`, `Csv`, `Toml`, `Base64`, `Url` (`ParsedUrl`) | RFC 8259 JSON ADT & symmetric typed `Json.encode` / `Json.decode[T]`, TOML v1.0 & typed `Toml.encode` / `Toml.decode[T]`, RFC 4180 CSV, Base64, and URL codecs |
| **Compression & Archives** | `Gzip`, `Zlib`, `Deflate`, `Tar` (`TarEntry`), `Zip` (`ZipEntry`) | Zero-dependency RFC 1951 DEFLATE / Zlib / Gzip (runtime & `comptime`), USTAR/PAX `.tar`/`.tar.gz` & PKZIP `.zip` creation, directory packing, and traversal-safe extraction |
| **Networking & HTTP** | `Net`, `TcpStream`, `TcpListener`, `UdpSocket`, `UnixStream`, `UnixListener`, `Http`, `HttpRequest`, `HttpResponse`, `HttpServer` | DNS, TCP, pure-Odin TLS 1.3 (`connectTls`), UDP, Unix domain sockets (`connectUnix`/`listenUnix`), HTTP/1.1 + HTTPS client (with transparent `gzip`/`deflate` decoding), and local HTTP/1.1 server (`Http.serve` / `serveOnce` / `serveAsync`) |
| **Concurrency, Poll & Signals** | `Task`, `Future[T]`, `Channel[T]`, `Poll`, `Mutex`, `AtomicInt`, `Signal` | Multi-core worker-VM `Task.spawn` / `Task.parMap`, bounded/rendezvous MPMC `Channel` + `select`, non-blocking pipe/TCP/UDP/Unix-socket `Poll`, and async-signal-safe OS `Signal` trapping |
| **Collections & Streams** | `List`, `Array`, `ArrayBuffer`, `Deque`, `PriorityQueue`, `Map`, `MutableMap`, `Set`, `MutableSet`, `Iterator`, `View`, `Ordering` | Immutable & mutable collections, lazy `O(1)`-memory `Iterator`/`View`, `a -> b`, `++`, `|>`, `Ordering.by` |
| **Files, CLI, OS & Time** | `Path`, `Fs`, `File`, `Cli`/`Args`, `StdIn`/`StdOut`/`Console`, `Sys`, `Process`, `Time`, `DateTime`, `Duration` | Declarative `Cli.spec` arg parser, file I/O & `Fs.chmod`, TTY detection (`Console.isTty`, `termSize`, `readPassword`, `styledAuto`), shell quoting (`Process.quote`/`splitCmd`), `ChildProcess.communicate`, `Duration` & `DateTime` math |
| **Crypto, FFI, Math & Testing** | `Crypto`, `Ffi` (`DynLib`, `FfiFn`, `CPtr`), `Math`, `@test`, `Assert` (`std.test`) | OS CSPRNG, `uuidV4`/`uuidV7`, SHA-2/SHA-3/BLAKE2b/BLAKE3/HMAC/CRC32, XChaCha20-Poly1305 & AES-256-GCM AEAD (`Crypto.encrypt`/`decrypt`), C `dlopen`/`dlsym` FFI, `Math.shuffle`/`sample`, and `@test` suites |

---

## Editor Setup (`stock lsp`)

`./stock lsp` speaks standard LSP 3.17 over `stdin`/`stdout`—providing live syntax & type diagnostics, hover types and doc comments, go-to-definition, find-references, cross-file rename refactoring, workspace symbol search, canonical document formatting, signature help, and dot/scope autocompletion.

### Helix (`editors/helix/` + `editors/tree-sitter-stock/`)

Run the bundled installer to symlink `stock` onto `~/.local/bin`, compile the native Tree-sitter grammar (`stock.so`) with `cc`, link highlight/indent/textobject queries, and register `stock-lsp`:

```sh
./editors/helix/install.sh
hx --health stock
```

Or configure `~/.config/helix/languages.toml` manually (see [`editors/helix/languages.toml`](editors/helix/languages.toml)):

```toml
[language-server.stock-lsp]
command = "stock"
args = ["lsp"]

[[language]]
name = "stock"
scope = "source.stock"
file-types = ["st"]
roots = ["stock.toml", ".git"]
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
      root_dir = vim.fs.root(args.buf, { "stock.toml", ".git" }) or vim.fn.getcwd(),
    })
  end,
})
```

---

## Under the Hood & Contributing

For contributors or anyone curious about how StOck works internally:

- **Expressive Type & Object System:** Generic `enum` ADTs, `sealed trait` closed same-file hierarchies, `class` & `case class` declarations (primary/auxiliary `def this` constructors, variadic parameters `T*` & sequence spread `xs*`, cycle-safe structural equality/hashing/`toString`, `.copy`, `apply`/`update` indexing sugar, companion-aware `private` visibility), generic `trait` mixins (`extends Trait[A, B] with ...` across classes, enums, `case object`/singleton `object`s, and sub-traits with compile-time type-parameter substitution), generalized constructor-matrix `match` exhaustiveness checking (`sealed trait`, `enum`, `Option`, `Result`, `Boolean`, and nested `case class`/tuple patterns), Scala 3 `extension` methods & custom infix operators, type bounds (`[T <: Bound]`) & `Ordering`, custom `unapply` pattern extractors, tuples, and parameterized `type` aliases.
- **Closures, Tail-Call Optimization, Error Propagation & Control Flow:** Lexical closures with shared mutable upvalues, automatic self-tail-call loop optimization (TCO) with compile-time `@tailrec` verification across functions/methods/extensions/local `def`s, `_` placeholder lambdas, automatic tuple untupling, postfix `?` early-return & monadic `for ... yield` over `Option`/`Result`, lazy `O(1)`-memory `Iterator` pipelines, and LIFO `defer` unwinding across normal exits, `?`, `return`, `break`, and `continue`.
- **Sandboxed `comptime`, RTA Pruning & `.star` Linking:** Pure initializers and `comptime` blocks run during compilation and serialize primitives, structs, enum variants, closures, `List`, `Map`, `Set`, `Bytes`, `Regex`, `Duration`, and `DateTime` directly into portable little-endian `.star` constant pools. Whole-program Rapid Type Analysis (RTA) prunes unreachable code in executables while preserving full package stubs in `.star` libraries (`--info`, `--merge`, `-L`, `stock.toml`), and `stock bundle` packages `.star` payloads into standalone single-file native executables.
- **VM Execution, Multi-Core Workers, C FFI & Diagnostics:** Stack VM with decoded superinstructions, static integer struct field slots (`0..13`), unboxed `Option`/`Result` tagged values, flat higher-order sequence continuations, and a contiguous call-frame local slab (`STOCK_MAX_CALL_DEPTH`, default 200,000); paired with a lock-free per-VM mark-and-sweep GC (`vm/gc.odin`), isolated multi-core OS worker-VM threads (`Task`, `Channel`, `Mutex`, `AtomicInt`, `Poll`, async-signal-safe `Signal`), a pure-Odin C-ABI dynamic library trampoline (`std.ffi`), multi-character `file:line:col` caret diagnostics (`"did you mean"` suggestions & `= help:` notes), and `(file:line)` runtime backtraces.

### Repository Layout

```text
.
├── main.odin          # CLI entrypoint & self-bundled native executable runner
├── cli.odin           # CLI option parser, subcommand dispatch & usage help
├── build_releases.sh  # Cross-platform release builder (Linux, macOS & Windows on x86_64 & ARM64)
├── tokens/            # Lexer, indentation layout tracker & string interpolation
├── ast/               # Front-end (.st) and IR AST node definitions
├── parser/            # Recursive-descent & Pratt expression/pattern parser
├── format/            # Comment-preserving, token-verified canonical formatter (`stock fmt`)
├── compile/           # Manifest/package loader, type checker, comptime, RTA pruner, .star linker & codegen
├── ops/               # Stack VM opcode definitions
├── instructions/      # Bytecode label resolver, disassembler, .star archives & `STKBUNDL` trailer
├── types/ & heap/     # Tagged runtime values & heap/constant-pool/concurrent/FFI object schemas
├── utils/             # Arena helpers & pure cross-platform lexical path utilities
├── vm/                # Stack VM execution, mark-and-sweep GC & 28 built-in std.* domain modules
├── repl/              # Raw-mode interactive REPL (Tab completion, ~/.stock_history, :type/:doc/:disasm/:load)
├── testrunner/        # Discovery & execution runner for `stock test` (@test suites)
├── lsp/               # Native JSON-RPC 2.0 Language Server (diagnostics, hover, rename, symbols, fmt)
├── editors/           # First-party Tree-sitter grammar & Helix editor queries
├── examples/          # Example programs, multi-file packages, error showcases, logscope.st & shipctl.st
├── tests/             # Odin unit suites (65 tests across 7 packages) & 24 StOck (.st / .star) suites (120 @test cases)
└── docs/              # Beginner Markdown guides & offline HTML docs (docs/index.html)
```

### Running the Compiler & Language Test Suites

```sh
# Debug or optimized build
odin build . -o:speed -out:stock

# 1. Run all 24 StOck language & stdlib suites (.st source + .star archive round-trip)
./run_tests.sh

# 2. Run Odin compiler, serializer, formatter, REPL, LSP, and VM suites with leak/bad-free detection
odin test . -all-packages -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true

# 3. Cross-compile release binaries into dist/ (Linux, macOS, Windows × x86_64, ARM64; uses zig cc)
./build_releases.sh
```

---

## License

StOck is released under the [MIT License](LICENSE) (Copyright © 2026 Bland Logic LLC).
