# 1. Getting Started

[Docs Home](README.md) · **Next:** [2. Language Basics →](02-language-basics.md)

StOck is a statically typed, indentation-based language (`.st`). If you have ever used Python, Scala, Rust, or Kotlin, most of it will feel immediately familiar:
- **Clean indentation** instead of curly-brace clutter (with optional `{ ... }` braces when you want compact one-liners)
- **Type inference** so you rarely have to spell out types on local variables
- **Run directly like a script** (`stock hello.st`, `stock -e '...'`, or `stock repl`), compile into portable `.star` bytecode archives, or bundle into zero-dependency native executables (`stock bundle`)

---

## 1. Build the `stock` CLI

StOck is written in [Odin](https://odin-lang.org/) with zero external dependencies. From the repository root, compile the `stock` binary:

```sh
odin build . -o:speed -out:stock
```

Verify it works:

```sh
./stock --version
```

> **Tip:** Put `stock` on your `PATH` (for example, `ln -sf "$PWD/stock" ~/.local/bin/stock`) so you can run `stock` from anywhere.

---

## 2. Your First Program

Create a file named `hello.st`:

```st
val name = "world"
println(s"Hello, $name!")
```

Run it:

```sh
./stock hello.st
# Output:
# Hello, world!
```

For quick scripts, top-level code runs from top to bottom—no boilerplate class or wrapper function needed.

You can even turn a `.st` file into a standalone Unix script by adding a `#!` shebang on line 1:

```st
#!/usr/bin/env stock

println("Running directly from the shell!")
```

```sh
chmod +x script.st
./script.st
```

### Quick One-Liners (`-e`), Interactive `repl` & Auto-Formatting (`fmt`)

You don't even need a file to try an expression—use `-e` (`--eval`) or open the persistent multi-turn REPL (`stock repl [-L <lib>] [file.st ...]`):

```sh
# Run an inline snippet from the shell
./stock -e 'println((1 to 5).map(n => n * n))'

# Launch the interactive REPL (optionally preloading one or more .st files)
./stock repl
```

Inside `stock repl`, bindings (`val`/`var`, destructuring `val (a, b) = ...`, `res0`..`resN`), functions, types, extensions, and `import`s persist across turns, with smart auto-indentation/dedentation, live syntax & bracket highlighting, and bracketed paste support:

- **Editing & History:** Smart scope auto-indent/auto-dedent (`Shift+Tab` / soft-tab `Backspace`), live ANSI syntax & matching-delimiter highlighting, inline history ghost autosuggestions (`Right` / `End` / `Alt+F`), context-aware `Tab` completion, persistent `~/.stock_history` (`Up`/`Down`, `Alt+P`/`Alt+N`), and `Ctrl+R` reverse search.
- **REPL Meta-Commands:** `:type <expr>` (`:t`), `:doc` / `:docs <construct|sym|std.<mod>|"pkg"|Type.member|expr>` (`:d`), `:disasm <expr|fn>` (`:bc`), `:fmt <code|name>`, `:time <expr>`, `:paste` (`:p`), `:load <file.st>` (`:l`), `:reload` (`:r`), `:save <file.st>`, `:vars [filter]`, `:decls [filter]`, `:undef <name>` (`:del`), `:imports`, `:history [N]`, `:reset` (`:clear`), `:help` (`:h`), and `:quit` (`:q`).

You can also query the same documentation directly from your terminal without opening the REPL via `stock docs`:

```sh
./stock docs syntax      # List all documented StOck language constructs & keywords
./stock docs match       # Print syntax & examples for a language construct (e.g. match, case class, defer)
./stock docs std.fs      # Inspect all types, constructors, and signatures in a std.* module
./stock docs File        # Inspect a built-in type, companion object, or method (e.g. Fs.open)
```

And whenever you want consistent indentation and spacing across a file or project directory, run the built-in formatter (requires a target path or `--stdin`; running `stock fmt` with no arguments prints its usage):

```sh
./stock fmt app.st       # Prints canonically formatted source to stdout (preserving comments)
./stock fmt -w src/      # Formats .st files in place (-w / --write)
./stock fmt --check src/ # Verifies formatting in CI without modifying files
./stock fmt --stdin      # Reads stdin and writes formatted source to stdout (also --spaces[=4])
```

---

## 3. Using `@main` and Command-Line Arguments

As a program grows beyond a quick script, mark an entry function with `@main`. If your `@main` function accepts `args: List[String]`, StOck passes any command-line arguments straight to it:

```st
// greet.st
@main def main(args: List[String]): Unit =
	if args.isEmpty then
		println("Hello, stranger! (Pass names after the filename)")
	else
		for person <- args do
			println(s"Hello, $person!")
```

Try running it with arguments:

```sh
./stock greet.st Alice Bob
# Output:
# Hello, Alice!
# Hello, Bob!
```

> **Passing flags to your script:** `stock` stops parsing its own flags as soon as it encounters your target file or package path—so flags like `-d`, `-h`, or `-o` after the target are forwarded straight to `@main` (behaving identically to a `stock bundle` executable):
> ```sh
> ./stock greet.st --verbose Alice
> ```
> *(Host options like `--disasm` or `-L <lib>` simply precede the target, e.g. `./stock -L libs/ greet.st --verbose Alice`.)*

---

## 4. Helpful CLI Commands

You only need one command (`stock <file.st>`) to get going. Later on, these built-in subcommands come in handy:

| Task | Command |
| --- | --- |
| Run a `.st` file or `stock.toml` project | `stock app.st [args...]` |
| Evaluate a quick one-liner | `stock -e 'println(1 + 2)'` |
| Start the interactive REPL | `stock repl` |
| Look up language construct or stdlib docs | `stock docs <topic>` (e.g. `stock docs match`, `stock docs std.fs`) |
| Format `.st` source files (stdout or `-w` in place) | `stock fmt [-w] src/` |
| Run `@test` unit tests | `stock test` |
| Bundle a standalone native executable | `stock bundle app.st -o my_app` |
| Compile to a portable `.star` archive | `stock --emit app.st -o app.star` |
| Inspect or combine `.star` archives | `stock --info app.star` / `stock --merge a.star b.star -o all.star` |
| Start the Language Server for editors | `stock lsp` |
| See all CLI flags | `stock --help` |

---

## 5. Optional: Editor Setup (`stock lsp`)

StOck includes a built-in Language Server (`stock lsp`) that gives you live error squiggles, hover types, go-to-definition, find-references, cross-file rename refactoring, workspace symbol search, formatting, and dot-autocompletion.

- **Helix:** Run `./editors/helix/install.sh` to install the Tree-sitter syntax highlighter and register `stock-lsp`, then check `hx --health stock`.
- **Neovim:** Add a `FileType` autocmd starting `cmd = { "stock", "lsp" }` for `*.st` files (see the full snippet in the root [`README.md`](../README.md#editor-setup-stock-lsp)).

---

**Next:** [2. Language Basics →](02-language-basics.md)
