# StOck Documentation

Welcome to the **StOck** documentation! Whether you are writing your very first `.st` script or looking up a specific standard library method, this directory is organized so you can start simple and go deeper at your own pace.

---

## Interactive Browser Docs (Online & Offline)

Browse **[https://bendyland.github.io/StOck/](https://bendyland.github.io/StOck/)** online, or open **[`index.html`](index.html)** locally in any web browser for the full interactive documentation site:
- **Start Here & Language Guide** tabs for a gentle, step-by-step walkthrough
- **Standard Library Reference** tab with module jump bars, light/dark themes, and instant fuzzy search (`/` or `Ctrl+K`)

---

## Step-by-Step Language Guide (Markdown)

Prefer reading right in your editor or on GitHub? Follow the guide in order:

1. **[Getting Started](01-getting-started.md)**
   Build `stock`, run a one-line `hello.st` or `-e` expression, explore interactively in `stock repl`, format code with `stock fmt`, accept CLI arguments with `@main`, and enable editor tooling with `stock lsp`.
2. **[Language Basics](02-language-basics.md)**
   Learn `val` vs `var`, everyday types (including `ULong`), `s"..."` & `s"""..."""` string interpolation, indentation and brace blocks, `if`/`for`/`while`, functions, variadic parameters & spread (`T*` / `xs*`), `@tailrec` tail recursion, and lambdas.
3. **[Data Modeling & Pattern Matching](03-data-and-matching.md)**
   Group data with tuples, generic `case class` records, `enum` variants, `sealed trait` hierarchies, and `type` aliases, then unpack and extend them with exhaustive `match`, `unapply` extractors, `extension` methods, type bounds, classes, traits, and `object`s.
4. **[Collections, Errors & Files](04-collections-and-errors.md)**
   Work with `List`, `Map`, `Set`, `ArrayBuffer`, and lazy `Iterator` streams, chain `Option` and `Result` cleanly with `?` and `for ... yield`, and guarantee file cleanup with `defer`.
5. **[Packages, Testing & Distribution](05-modules-testing-and-more.md)**
   Organize multi-file packages and `stock.toml` manifests, run `@test` suites, link/inspect/merge `.star` libraries, bundle standalone native binaries with `stock bundle`, spawn multi-core `Task`s & `Channel`s, bind C libraries via `std.ffi`, and precompute constants with `comptime`.

---

## Learn by Example

If you like reading real code alongside the guides, check out the [`../examples/`](../examples/) directory:
- **[`../examples/example1.st`](../examples/example1.st)** — 2D vectors, bounding boxes, classes, and companion objects (~68 lines).
- **[`../examples/logscope.st`](../examples/logscope.st)** — A complete CLI log analyzer using enums, pattern matching, collections, file I/O, and CLI flags. Try it with:
  ```sh
  ./stock examples/logscope.st examples/logscope_sample.log
  ```
- **[`../examples/shipctl.st`](../examples/shipctl.st)** — A self-contained release bundler, BLAKE3 + XChaCha20-Poly1305 AEAD secret sealer, `.tar.gz`/`.zip` archive packager, and local `Http.serveAsync` artifact mirror CLI (ready to compile into a standalone binary via `stock bundle`).
- **[`../examples/errors/`](../examples/errors/)** — Small self-contained examples showcasing StOck's compiler error messages, `= help:` hints, and `(file:line)` runtime backtraces (`./examples/errors/show_all.sh`).
