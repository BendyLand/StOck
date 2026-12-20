# 3. Data Modeling & Pattern Matching

[← 2. Language Basics](02-language-basics.md) · [Docs Home](README.md) · **Next:** [4. Collections, Errors & Files →](04-collections-and-errors.md)

One of StOck's superpowers is making domain data concise to define and safe to unpack. You can start with lightweight tuples, move up to `case class` records and `enum` variants, or use full object-oriented `class`es and `trait`s when you need encapsulated state.

---

## 1. Tuples (Quick Grouping)

Group 2 or more values together with parentheses `(a, b)`. Unpack them either by destructuring or via `._1`, `._2`, etc.:

```st
val pair = ("status", 200)
println(pair._1) // "status"
println(pair._2) // 200

// Destructure directly into named variables:
val (label, code) = pair
println(s"$label = $code")
```

---

## 2. `case class` (Immutable Records)

When tuple positions aren't descriptive enough, define a **`case class`**. Out of the box, you get:
- Public immutable fields
- Value-based equality (`==`) and hashing (ready for `Map` keys or `Set` elements)
- A clean `.toString` representation
- A `.copy(...)` helper to create modified copies
- Pattern matching support

```st
case class User(name: String, role: String, points: Int):
	def isAdmin: Boolean = role == "admin"

val alice = User("Alice", "member", 10)
val promoted = alice.copy(role = "admin", points = 50)

println(alice == User("Alice", "member", 10)) // true (compared by value!)
println(promoted)                             // User(Alice, admin, 50)
println(promoted.isAdmin)                     // true
```

Both `case class`es and `type` aliases can take generic type parameters (`[T]`):

```st
case class Box[T](value: T):
	def map[U](fn: T => U): Box[U] = Box(fn(value))

type Pair[A, B] = (A, B)
val entry: Pair[String, Box[Int]] = ("score", Box(95))
```

---

## 3. `enum` (Variants That Can Hold Data)

An **`enum`** defines a closed set of possibilities. Variants can be simple tags (like `North`, `South`) or carry fields of their own, and enums can have methods right inside their body:

```st
enum Shape:
	case Circle(radius: Double)
	case Rectangle(width: Double, height: Double)

	def area: Double =
		this match
			case Shape.Circle(r)       => Math.PI * r * r
			case Shape.Rectangle(w, h) => w * h

val s = Shape.Rectangle(4.0, 5.0)
println(s.area) // 20.0
```

*(Enums can also be generic—for example, `enum Tree[T]` with `case Leaf(value: T)` and `case Branch(left: Tree[T], right: Tree[T])`—just like built-in `Option[T]` and `Result[T, E]`!)*

---

## 4. Pattern Matching (`match`)

`match` is like a supercharged `switch` expression. It can inspect values, unpack nested `enum`s, `case class`es, tuples, and lists, check conditions with `if`, and verify at compile time that your patterns are **exhaustive** across `enum`s, `sealed trait` hierarchies, `Option`, `Result`, `Boolean`, and nested `case class` / tuple patterns!

```st
def describeItems(items: List[Int]): String =
	items match
		case Nil                     => "empty list"
		case single :: Nil           => s"just one item: $single"
		case a :: b :: _ if a == b   => s"starts with a duplicate ($a)"
		case first :: rest           => s"starts with $first (${rest.length} more)"

println(describeItems(List()))          // empty list
println(describeItems(List(42)))        // just one item: 42
println(describeItems(List(7, 7, 9)))   // starts with a duplicate (7)
println(describeItems(List(10, 20, 30))) // starts with 10 (2 more)
```

Useful pattern tricks:
- **Alternatives (`|`):** `case "yes" | "y" | "true" => true`
- **Guards (`if`):** `case User(name, _, pts) if pts >= 100 => s"VIP: $name"`
- **Wildcard (`_`):** Matches anything you don't need to bind to a name
- **Type checks (`: Type`):** `case n: Int => n + 1`
- **Custom extractors (`unapply`):** Any `object` defining `def unapply(x: S): Option[T]` (or `Boolean`) can be used directly in `case Extractor(a, b) =>` and `val Extractor(a, b) = x`!

---

## 5. Extension Methods, Infix Operators & Type Bounds

You can add methods and symbolic operators (`->`, `++`, `|>`, `~>`, `<->`, `+`, `-`, `*`, ...) to existing or built-in types using Scala 3 **`extension`** blocks, and constrain generic type parameters with **`[T <: Bound]`** or **`[T : Comparable]`**:

```st
extension (s: String):
	def shout: String = s.toUpperCase() + "!"
	def times(n: Int): String = s.repeat(n)

extension [A](value: A):
	def |>[B](fn: A => B): B = fn(value)

def maxOf[T <: Comparable](a: T, b: T): T =
	if Ordering.compare(a, b) >= 0 then a else b

println("hello".shout)             // HELLO!
println("ha" times 3)              // hahaha (same-line infix call)
println("ada" |> (_.shout))        // ADA! (custom symbolic pipe operator)
println(maxOf("pear", "fig"))      // pear
```

---

## 6. Classes, Traits, `sealed trait` & Singleton Objects

When you need mutable internal fields, `private` encapsulation, closed or open trait hierarchies, or module-like singletons:

- **`class`**: Supports `val` and `var` public constructor fields (or unprefixed constructor-scoped parameters), `private` fields and methods inside the class body, companion-aware `private` encapsulation, primary and auxiliary `def this(...)` constructors (including trailing `T*` variadic parameters), and `def apply(...)` / `def update(...)` indexing sugar (so `obj(i)` calls `obj.apply(i)` and `obj(i) = v` calls `obj.update(i, v)`). You don't need the `new` keyword to construct classes.
- **`trait` & `sealed trait`**: `trait` defines an interface (optionally generic, like `trait Stage[A, B]`) with abstract methods, optional initialized fields, and concrete default implementations. Prefixing with **`sealed trait`** restricts all direct subtypes (`case class`, `class`, `case object`, `object`, `enum`, and sub-`sealed trait`s) to the same source file and enables compile-time `match` exhaustiveness checking across the entire hierarchy! Classes, `case class`es, `enum`s, singleton `object`s, and sub-traits implement traits using `extends TraitA[In, Out] with TraitB`, with full compile-time type-parameter substitution.
- **`object` & `case object`**: Declares a single global instance—great for grouping utility functions, modeling zero-field ADT leaves (`case object`), or acting as a companion factory next to a class of the same name (a `class` and its companion `object` in the same package can access each other's `private` members).

```st
sealed trait Expr
case class Lit(n: Int) extends Expr
case class Add(left: Expr, right: Expr) extends Expr
case object Zero extends Expr

def eval(e: Expr): Int =
	e match
		case Lit(n)    => n
		case Add(l, r) => eval(l) + eval(r)
		case Zero      => 0
```

```st
trait Printable:
	def label: String
	def printSummary(): Unit =
		println(s"[Item] $label")

class Counter(val name: String, initial: Int = 0) extends Printable:
	private var count: Int = initial

	def increment(step: Int = 1): Unit =
		count += step

	def current: Int = count

	def label: String = s"$name = $count"

object Counter:
	def zero(name: String): Counter = Counter(name, 0)

val hits = Counter.zero("page_views")
hits.increment(3)
hits.printSummary() // [Item] page_views = 3
```

---

**Previous:** [← 2. Language Basics](02-language-basics.md) · **Next:** [4. Collections, Errors & Files →](04-collections-and-errors.md)
