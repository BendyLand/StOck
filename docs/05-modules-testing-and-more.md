# 5. Packages, Testing & Distribution

[← 4. Collections, Errors & Files](04-collections-and-errors.md) · [Docs Home](README.md) · **API Reference:** [`index.html`](index.html)

Once your script grows into a larger project, StOck makes it straightforward to split code across packages and `stock.toml` manifests, write unit tests, link or combine `.star` archives, ship standalone native executables, run multi-core tasks, bind C libraries, and fold constants at compile time.

---

## 1. Multi-File Packages & `import`

To split a project into sub-packages, group related `.st` files into a folder and declare `package <folder_name>` at the top of each file in that folder:

```text
my_app/
├── main.st
└── geometry/
    ├── point.st     # starts with: package geometry
    └── shapes.st    # starts with: package geometry
```

Files in the same package (`point.st` and `shapes.st`) automatically see each other's declarations (unless marked `private`).

From `main.st`, import only what you need:

```st
// 1. Wildcard import (brings everything public from geometry/ into scope)
import geometry.*

// 2. Selective & renamed import
import geometry.{Point, Circle as RoundShape}

// 3. Aliased package import (access as geo.Point)
import geo "geometry"
```

> **Note:** Every built-in standard library type, module object, and test assertion (`Fs`, `File`, `FileStat`, `Path`, `Math`, `Json`, `Http`, `Net`, `Task`, `Channel`, `Signal`, `Ffi`, `CPtr`, `assertEq`, etc.) is already available right from the top level without needing imports! The `std.<module>` hierarchy is preserved for documentation (`stock docs std.fs`, `:doc std.ffi`), and `import std.<module>.*` / `import std.<module>` remain optionally available if you want unqualified module functions (such as `import std.math.*` for `sin`, `cos`, `PI`) or short aliases.

### Project Manifests (`stock.toml`) & Cross-Repository Libraries

To share libraries across separate folders or repositories without manually passing `-L` every time, drop a `stock.toml` at your project root:

```toml
[package]
name = "my_app"
version = "0.1.0"
entry = "src/main.st"
lib_paths = ["vendor"]

[dependencies]
geometry = "../geometry-repo"
netutil  = { path = "../dist/netutil.star" }
```

`stock run`, `stock repl`, `stock test`, `stock bundle`, `stock --emit`, and `stock lsp` automatically discover `stock.toml` (alongside `-L`, `STOCK_LIB_PATH`, and `~/.stock/lib`).

---

## 2. Writing Unit Tests (`@test`)

StOck has a built-in test runner and top-level assertion helpers (`assertEq`, `assertOk`, `assertSome`, `fail`, etc.)—no third-party test framework or imports needed. Mark zero-argument functions with `@test` or `@test("description")`:

```st
// math_test.st
def clamp(n: Int, lo: Int, hi: Int): Int =
	if n < lo then lo
	else if n > hi then hi
	else n

@test("clamp keeps numbers inside [lo, hi]")
def testClamp(): Unit =
	assertEq(clamp(5, 0, 10), 5)
	assertEq(clamp(-3, 0, 10), 0)
	assertEq(clamp(42, 0, 10), 10)
```

Run your tests from the terminal:

```sh
# Discover and run all *_test.st files
stock test

# Run a single test file, package directory, or filter by name
stock test math_test.st
stock test --filter clamp
```

`stock test` automatically includes same-package sibling `.st` files and adds the enclosing project root to the package search path—so test files inside your package directory or a `tests/` subdirectory can reference same-package declarations or `import mypkg.*` directly without `../` relative paths.

Common assertions in `std.test`:
- `assertEq(actual, expected)` / `assertNe(actual, unexpected)`
- `assertApprox(actualDouble, expectedDouble, tolerance)`
- `assertTrue(cond)` / `assertFalse(cond)` / `fail("reason")`
- `assertSome(opt)` / `assertNone(opt)` / `assertOk(res)` / `assertErr(res)` *(unwraps and returns the inner value!)*

---

## 3. `.star` Archives, Library Linking & Standalone Executables (`stock bundle`)

Want to distribute a compiled program without shipping your `.st` source tree, link precompiled `.star` libraries, or produce a zero-dependency native binary for machines that don't have `stock` installed?

```sh
# 1. Produce a zero-dependency standalone native executable
stock bundle main.st -o my_app
./my_app --port 9000

# Cross-bundle using another target's stock binary (built via `./build_releases.sh` for Linux/macOS/Windows × x86_64/ARM64)
stock bundle main.st --target-bin dist/stock-linux-arm64 -o dist/my_app-arm64

# 2. Compile an application or reusable library package into a .star archive
stock --emit main.st -o app.star
stock --emit mylib/ -o dist/mylib.star

# 3. Import a precompiled .star library via -L (or stock.toml / STOCK_LIB_PATH / ~/.stock/lib)
stock -L dist/ consumer.st

# 4. Inspect exported package stubs or combine multiple .star archives into one bundle
stock --info dist/mylib.star
stock --merge dist/geom.star dist/physics.star -o dist/engine.star
```

Curious how the virtual machine executes your code? Pass `--disasm` to inspect the constant pool and bytecode instructions:

```sh
stock --disasm main.st
```

---

## 4. Multi-Core Concurrency, Channels & OS Signals (`std.concurrent`, `std.signal`)

StOck runs parallel tasks across isolated OS worker-VM threads with zero GC lock contention (`Task`, `Future`), coordinates messages over bounded/unbounded/rendezvous `Channel`s (plus `Mutex`, `AtomicInt`, and non-blocking `Poll`), and traps OS signals safely at VM safe points (`Signal`):

```st
@main def run(): Unit =
	val _ = Signal.on("SIGINT", sig => println(s"Caught $sig — shutting down cleanly"))

	// Data-parallel map across CPU cores (preserving input order)
	val squares = Task.parMap(1 to 8, n => n * n)
	println(squares) // List(1, 4, 9, 16, 25, 36, 49, 64)

	// Message passing between an isolated worker VM and the main thread
	val ch = Channel.bounded[String](4)
	val worker = Task.spawn(() => {
		val _ = ch.send("work complete")
		ch.close()
	})
	for msg <- ch do
		println(msg)
	worker.await()
```

---

## 5. Calling External C Libraries (`std.ffi`)

Need to bind a native C shared library (such as `libc`, `libm`, SQLite, curl, or SDL) at runtime without modifying the VM? Use `Ffi` (`Ffi.open`, `Ffi.libc`, `Ffi.libm`, `Ffi.nullPtr`, `Ffi.withBuffer`, `Ffi.withCString`):

```st
@main def run(): Unit =
	val libc = Ffi.libc().unwrap
	defer libc.close()

	val cStrlen = libc.bind("strlen", List("cstring"), "usize").unwrap
	println(cStrlen("Hello from C ABI!").unwrap) // 17

	val sum = Ffi.withBuffer(8, buf => {
		buf.writeI32(0, 19)
		buf.writeI32(4, 23)
		buf.readI32(0) + buf.readI32(4)
	})
	println(sum) // 42
```

---

## 6. Compile-Time Evaluation (`comptime`)

When you have lookup tables, pre-compiled regular expressions, or binary headers that don't depend on runtime input, wrap them in **`comptime`**.

StOck runs the `comptime` block in a sandboxed VM *during compilation* and bakes the finished `List`, `Map`, `Set`, `Bytes` (including `Gzip` / `Zlib` / `Deflate` / `Tar` / `Zip` payloads), `Regex`, `DateTime`, `Duration`, `Json`, or digest `String` directly into the `.star` constant pool—meaning zero startup cost at runtime!

```st
// Compiled and validated at compile time!
val EMAIL_RE: Regex = comptime:
	Regex.compile("""^[^@\s]+@[^@\s]+\.[^@\s]+$""").unwrap

val CUBES: Map[Int, Int] = comptime:
	val pairs = for n <- 1 to 10 yield (n, n * n * n)
	Map.fromSeq(pairs)

@main def run(): Unit =
	println(EMAIL_RE.isMatch("ada@example.com")) // true
	println(CUBES.getOrElse(4, 0))               // 64
```

*(Because `comptime` runs in a deterministic sandbox, filesystem/network/subprocess calls like `Fs.readString` or `Process.run` are intentionally blocked at compile time and caught immediately by the compiler.)*

---

## Where to Go Next

- **Browse the Standard Library:** Open [`docs/index.html`](index.html) in your browser and press `/` (or `Ctrl+K`) to search every built-in module (`String`, `List`, `Map`, `Task`, `Future`, `Channel`, `Poll`, `Mutex`, `AtomicInt`, `Signal`, `Gzip`, `Zlib`, `Deflate`, `Tar`, `Zip`, `Json`, `Toml`, `Csv`, `Http`, `HttpServer`, `Net`, `UnixStream`, `Cli`, `Crypto`, `Fs`, `Path`, `Regex`, `Process`, `Console`, `Time`, `Duration`, `ULong`, `Math`, and more).
- **Read Complete CLI Programs:** Explore [`../examples/logscope.st`](../examples/logscope.st) (~420 lines) and [`../examples/shipctl.st`](../examples/shipctl.st) (~150 lines) to see enums, pattern matching, symmetric TOML/JSON codecs, `.tar.gz`/`.zip` packaging, AEAD encryption, local HTTP/1.1 servers, CLI parsing, and `stock bundle` working together.

---

**Previous:** [← 4. Collections, Errors & Files](04-collections-and-errors.md) · [Docs Home](README.md)
