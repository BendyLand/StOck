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
   Build `stock`, run a one-line `hello.st`, pass command-line arguments with `@main`, and enable editor autocomplete with `stock lsp`.
2. **[Language Basics](02-language-basics.md)**
   Learn `val` vs `var`, basic types, `s"..."` string interpolation, indentation rules, `if`/`for`/`while`, and functions & lambdas.
3. **[Data Modeling & Pattern Matching](03-data-and-matching.md)**
   Group data with tuples, `case class` records, and `enum` variants, then unpack them cleanly with `match`, classes, traits, and `object`s.
4. **[Collections, Errors & Files](04-collections-and-errors.md)**
   Work with `List`, `Map`, `Set`, and `ArrayBuffer`, handle missing values or errors safely with `Option` and `Result`, and clean up files with `defer`.
5. **[Packages, Testing & Bytecode](05-modules-testing-and-more.md)**
   Split projects across multiple files with `package` and `import`, run built-in `@test` suites, compile `.star` archives, and precompute constants with `comptime`.

---

## Learn by Example

If you like reading real code alongside the guides, check out the [`../examples/`](../examples/) directory:
- **[`../examples/example1.st`](../examples/example1.st)** — 2D vectors, bounding boxes, classes, and companion objects (~68 lines).
- **[`../examples/logscope.st`](../examples/logscope.st)** — A complete CLI log analyzer using enums, pattern matching, collections, file I/O, and CLI flags. Try it with:
  ```sh
  ./stock examples/logscope.st examples/logscope_sample.log
  ```
