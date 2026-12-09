# 5. Packages, Testing & Bytecode

[← 4. Collections, Errors & Files](04-collections-and-errors.md) · [Docs Home](README.md) · **API Reference:** [`index.html`](index.html)

Once your script grows into a larger project, StOck makes it straightforward to split code across files, write unit tests, ship single-file `.star` archives, and even run calculations at compile time.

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

You can also use `import std.<module>.*` for built-in standard library packages—most notably `import std.test.*` for test assertions!

---

## 2. Writing Unit Tests (`@test`)

StOck has a built-in test runner—no third-party test framework needed. Import `std.test.*` and mark zero-argument functions with `@test` or `@test("description")`:

```st
// math_test.st
import std.test.*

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

# Run a single test file or filter by name
stock test math_test.st
stock test --filter clamp
```

Common assertions in `std.test`:
- `assertEq(actual, expected)` / `assertNe(actual, unexpected)`
- `assertApprox(actualDouble, expectedDouble, tolerance)`
- `assertTrue(cond)` / `assertFalse(cond)` / `fail("reason")`
- `assertSome(opt)` / `assertNone(opt)` / `assertOk(res)` / `assertErr(res)` *(unwraps and returns the inner value!)*

---

## 3. Compiling Portable `.star` Bytecode Archives

Want to distribute a compiled program without shipping your `.st` source tree, or skip parsing and type-checking on startup? Compile your program into a standalone `.star` bytecode archive:

```sh
# Compile main.st (and all imported packages) into app.star
stock main.st -o app.star

# Run the archive directly on any machine with stock
stock app.star --port 9000
```

Curious how the virtual machine executes your code? Pass `--disasm` to inspect the constant pool and bytecode instructions:

```sh
stock --disasm main.st
```

---

## 4. Compile-Time Evaluation (`comptime`)

When you have lookup tables, pre-compiled regular expressions, or binary headers that don't depend on runtime input, wrap them in **`comptime`**.

StOck runs the `comptime` block in a sandboxed VM *during compilation* and bakes the finished `List`, `Map`, `Set`, `Bytes`, `Regex`, `DateTime`, `Duration`, `Json`, or digest `String` directly into the `.star` constant pool—meaning zero startup cost at runtime!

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

- **Browse the Standard Library:** Open [`docs/index.html`](index.html) in your browser and press `/` (or `Ctrl+K`) to search every built-in module (`String`, `List`, `Map`, `Task`, `Future`, `Channel`, `Poll`, `Mutex`, `AtomicInt`, `Signal`, `Json`, `Toml`, `Csv`, `Http`, `Net`, `Cli`, `Crypto`, `Fs`, `Path`, `Regex`, `Process`, `Time`, `Duration`, `ULong`, `Math`, and more).
- **Read a Complete Program:** Explore [`../examples/logscope.st`](../examples/logscope.st) (~420 lines) to see enums, pattern matching, CLI parsing, file streaming, and formatting working together in a real CLI tool.

---

**Previous:** [← 4. Collections, Errors & Files](04-collections-and-errors.md) · [Docs Home](README.md)
