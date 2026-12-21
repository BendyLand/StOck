# 2. Language Basics

[← 1. Getting Started](01-getting-started.md) · [Docs Home](README.md) · **Next:** [3. Data Modeling & Pattern Matching →](03-data-and-matching.md)

This chapter covers the everyday building blocks of StOck: variables, basic types, strings, indentation, control flow, and functions.

---

## Variables: `val` vs `var`

StOck has two ways to bind a variable:
- **`val`** creates an **immutable** binding (cannot be reassigned). Reach for `val` by default.
- **`var`** creates a **mutable** variable (can be updated with `=`, `+=`, `-=`, etc.).

```st
val maxRetries = 3        // Type inferred as Int
var attempts = 0

attempts += 1
println(s"Attempt $attempts of $maxRetries")
```

You can always add an explicit type annotation with `: Type` when you want extra clarity:

```st
val taxRate: Double = 0.075
val active: Boolean = true
```

---

## Everyday Types

| Type | Description | Examples |
| --- | --- | --- |
| `Int` | 64-bit signed integer (default integer type; `_` separators allowed) | `42`, `-7`, `1_000_000`, `0xFF`, `0o755`, `0b1010` |
| `Long` | Explicit signed 64-bit integer literal (`L` suffix) | `9_000_000_000L` |
| `ULong` | Unsigned 64-bit integer (`uL` / `ul` suffix; full `0..2^64-1` range) | `0uL`, `18_446_744_073_709_551_615uL`, `0xFFFF_FFFF_FFFF_FFFFuL` |
| `Double` | 64-bit IEEE-754 floating-point number | `3.14`, `0.5`, `1.2e-4` |
| `Boolean` | Logical truth value (`&&`, `\|\|`, `!`) | `true`, `false` |
| `Char` | Single Unicode scalar value (single quotes) | `'a'`, `'\n'`, `'\u0041'` |
| `String` | Immutable UTF-8 text (double quotes) | `"hello"` |
| `Unit` | "No meaningful return value" (similar to `void`) | `()` |

*(Numbers also expose explicit conversion and bit-width helpers: `.toInt`, `.toLong`, `.toULong`, `.toDouble`, `.toChar`, `.toByte` for signed 8-bit `-128..127` truncation, and `.toUInt` for unsigned 32-bit `0..2^32-1` masking.)*

Convert between numbers and strings safely using built-in helpers:

```st
val n = 42
println(n.toDouble)       // 42.0
println(n.toULong)        // 42
println(n.toHexString)    // "2a"

// Safe string parsing returns Option[T] (Some(...) or None) instead of crashing:
println("123".toIntOpt)    // Some(123)
println("99".toULongOpt)   // Some(99)
println("3.5".toDoubleOpt) // Some(3.5)
println("abc".toIntOpt)    // None
```

---

## Strings & Interpolation

Prefix a string with **`s`** to embed variables (`$name`) or arbitrary expressions (`${expr}`):

```st
val item = "notebook"
val qty = 3
val price = 4.50

println(s"$qty x $item costs $$${qty * price}")
// Output: 3 x notebook costs $13.5
```

*(Use `$$` inside an `s"..."` string whenever you want a literal `$` character.)*

Use triple quotes `"""..."""` for raw or multi-line strings where backslashes like `\n` are kept literally, or `s"""..."""` to combine raw multi-line text with `$expr` interpolation:

```st
val regexPattern = """\d{4}-\d{2}-\d{2}"""
val host = "localhost"
val snippet = s"""{"host": "$host", "path": "C:\temp"}"""
```

Comments use `//` for single lines and `/* ... */` for block comments (which can be nested!). Note that `String.length` returns the $O(1)$ UTF-8 byte length (so `"é".length == 2`), while `.runeCount` counts decoded Unicode scalar values (`"é".runeCount == 1`). If you ever need an identifier that matches a reserved keyword (such as `type`, `match`, or optional block-terminator `end`—run `stock docs keywords` to see all 39), wrap it in backticks: `` val `end` = 100 ``.

---

## Indentation & Everything Is an Expression

StOck uses indentation (tabs or spaces—just stay consistent within a block) after `:`, `=`, `then`, `else`, `do`, `yield`, `=>`, `match`, `comptime`, or `defer`. Optional `{ ... }` curly braces and `;` statement separators are also supported whenever you prefer compact single-line blocks (such as in `stock -e '...'` or multi-statement lambdas).

Almost every block in StOck is an **expression** whose value is its last line:

```st
val subtotal = 80.0
val finalPrice =
	val discount = 10.0
	val taxed = (subtotal - discount) * 1.08
	taxed   // <- value of the block!

println(finalPrice) // 75.6
```

---

## Control Flow

### `if / then / else`

Because `if` is an expression, you can assign its result directly to a `val`:

```st
val temp = 18
val outfit =
	if temp < 10 then "coat"
	else if temp < 22 then "sweater"
	else "t-shirt"

println(outfit) // sweater
```

Multi-line branches simply indent under `then` and `else`:

```st
val temp = -3
if temp < 0 then
	println("Freezing warning!")
	println("Watch for ice.")
else
	println("Above freezing.")
```

### `for` Loops & Ranges

Loop over ranges (`to` is inclusive, `until` excludes the end, `by` sets a step) or any collection:

```st
// 1, 2, 3, 4, 5 (inclusive)
for i <- 1 to 5 do
	print(s"$i ")
println()

// 0, 2, 4, 6, 8 (exclusive end, step of 2)
for i <- 0 until 10 by 2 do
	print(s"$i ")
println()

// Looping over a List
val colors = List("red", "green", "blue")
for c <- colors do
	println(s"Color: $c")
```

Want to build a new list instead of running side effects? Use **`for ... yield`** (which also supports multiple `<-` generators, inline `name = expr` bindings, optional `: Type` annotations on bindings, and `if` filters):

```st
val squares = for n <- 1 to 5 if n % 2 == 1 yield n * n
println(squares) // List(1, 9, 25)

val coords =
	for
		r <- 1 to 2
		c <- 1 to 2
		sum = r + c
		if sum >= 3
	yield (r, c)
println(coords) // List((1, 2), (2, 1), (2, 2))
```

### `while` Loops

For stateful loops, `while ... do` supports `break` and `continue`:

```st
var n = 1
while n < 100 do
	if n > 16 then
		break
	n *= 2
println(n) // 32
```

---

## Functions & Lambdas

Define functions with `def`. Parameter types and the return type are written explicitly so function signatures stay self-documenting:

```st
def greet(name: String, punctuation: String = "!"): String =
	s"Hello, $name$punctuation"

println(greet("Ada"))                        // Hello, Ada!
println(greet("Ada", "?"))                   // Hello, Ada?
println(greet(punctuation = ".", name = "Ada")) // Named arguments in any order
```

Notice that you don't need a `return` keyword for the final expression of a function (though `return value` is supported whenever you want an early exit). Functions can also take generic type parameters (`[T]`), return first-class closures for partial application, or be nested inside another function:

```st
def firstOr[T](items: List[T], fallback: T): T =
	if items.isEmpty then fallback else items.head

def multiplyBy(factor: Int): Int => Int = x => factor * x
val doubleIt = multiplyBy(2)
println(doubleIt(21)) // 42
```

### Variadic Parameters (`T*`), Spread (`xs*`) & Tail Recursion (`@tailrec`)

Mark a trailing parameter with **`T*`** to accept zero or more arguments as a `List[T]`, and unpack any sequence into a variadic call or collection constructor with **`xs*`**. Self-tail-recursive functions and methods automatically compile into constant-stack loops—add **`@tailrec`** whenever you want the compiler to verify that every recursive call is in strict tail position:

```st
def sumAll(nums: Int*): Int =
	nums.foldLeft(0)(_ + _)

val extra = List(20, 30)
println(sumAll(10, extra*, 40)) // 100

@tailrec
def gcd(a: Int, b: Int): Int =
	if b == 0 then a else gcd(b, a % b)

println(gcd(1071, 462)) // 21
```

### Anonymous Functions (Lambdas)

Functions are first-class values. Write short lambdas with `=>`, unpack tuple elements directly in parameters, or use `_` for ultra-concise single-expression callbacks:

```st
val nums = List(1, 2, 3, 4)

val doubled = nums.map(x => x * 2)
val tripled = nums.map(_ * 3)          // Equivalent to: x => x * 3
val total   = nums.foldLeft(0, _ + _)  // Equivalent to: (a, b) => a + b
val labeled = nums.zipWithIndex.map((n, idx) => s"#$idx=$n")

println(doubled) // List(2, 4, 6, 8)
println(tripled) // List(3, 6, 9, 12)
println(total)   // 10
println(labeled) // List(#0=1, #1=2, #2=3, #3=4)
```

---

**Previous:** [← 1. Getting Started](01-getting-started.md) · **Next:** [3. Data Modeling & Pattern Matching →](03-data-and-matching.md)
