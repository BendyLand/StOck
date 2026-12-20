import std.test.*

// ============================================================================
// Suite 22: `sealed trait` Exhaustive Matching, `@tailrec` TCO, & Variadics (`T*` / `xs*`)
// ============================================================================

// 1. Multi-level sealed trait hierarchy mixing `case class`, `case object`, plain `class`, and `enum`
sealed trait Expr
sealed trait BinaryExpr extends Expr
case class Num(value: Int) extends Expr
case class FlagLit(flag: Boolean) extends Expr
case class MaybeNum(opt: Option[Int]) extends Expr
case class Add(left: Expr, right: Expr) extends BinaryExpr
case class Mul(left: Expr, right: Expr) extends BinaryExpr
case object Zero extends Expr

class CustomConst(val n: Int) extends Expr

enum BuiltinConst extends Expr:
	case UnitOne, Ten

def evalExpr(e: Expr): Int =
	e match
		case Num(n) => n
		case FlagLit(true) => 1
		case FlagLit(false) => 0
		case MaybeNum(Some(v)) => v
		case MaybeNum(None) => -1
		case Add(l, r) => evalExpr(l) + evalExpr(r)
		case Mul(l, r) => evalExpr(l) * evalExpr(r)
		case Zero => 0
		case c: CustomConst => c.n
		case BuiltinConst.UnitOne => 1
		case BuiltinConst.Ten => 10

def describeTopKind(e: Expr): String =
	e match
		case _: BinaryExpr => "binary"
		case Num(_) | Zero => "numeric"
		case FlagLit(_) => "flag"
		case MaybeNum(_) => "maybe"
		case _: CustomConst => "custom"
		case _: BuiltinConst => "enum-const"

// 2. `@tailrec` functions across top-level, `object`, `class`, `enum`, `extension`, and local `def`
@tailrec
def sumRangeTail(n: Long, acc: Long = 0L): Long =
	if n <= 0L then acc else sumRangeTail(n - 1L, acc + n)

object TailMath:
	@tailrec
	def gcd(a: Long, b: Long): Long =
		if b == 0L then a else gcd(b, a % b)

	@tailrec
	def allPositive(xs: List[Int]): Boolean =
		xs match
			case Nil => true
			case h :: t => h > 0 && allPositive(t)

	@tailrec
	def containsVal(xs: List[Int], target: Int): Boolean =
		xs match
			case Nil => false
			case h :: t => h == target || containsVal(t, target)

class IntChain(val head: Int, val tail: Option[IntChain]):
	@tailrec
	def sumChain(acc: Int = 0): Int =
		tail match
			case None => acc + head
			case Some(next) => next.sumChain(acc + head)

enum CountdownState:
	case Active(rem: Int, total: Int)
	case Done(total: Int)

	@tailrec
	def runToCompletion(): Int =
		this match
			case CountdownState.Done(tot) => tot
			case CountdownState.Active(r, tot) =>
				val next = if r <= 0 then CountdownState.Done(tot) else CountdownState.Active(r - 1, tot + r)
				next.runToCompletion()

extension (n: Long):
	@tailrec
	def collatzSteps(steps: Int = 0): Int =
		if n <= 1L then steps
		else if n % 2L == 0L then (n / 2L).collatzSteps(steps + 1)
		else (n * 3L + 1L).collatzSteps(steps + 1)

// 3. Variadic functions, methods, generic unification, and variadic classes
def sumInts(nums: Int*): Int =
	nums.foldLeft(0)(_ + _)

def formatTagged(prefix: String, sep: String = ",", items: String*): String =
	s"$prefix:[${items.mkString(sep)}]"

def packGeneric[T](items: T*): List[T] =
	items

class TagBag[T](val name: String, val items: T*):
	def this(items: T*) = this("unnamed", items*)
	def count: Int = items.length

@tailrec
def tailSumVariadic(acc: Int, nums: Int*): Int =
	nums match
		case Nil => acc
		case h :: t => tailSumVariadic(acc + h, t*)

def resolveStockBin(): String =
	val cwd = assertOk(Sys.cwd)
	val local = Path.join(cwd, "stock")
	if Fs.exists(local) then local else assertOk(Sys.exePath)

def expectCompileErr(exe: String, dir: String, file: String, code: String, expected: String): Unit =
	val p = Path.join(dir, file)
	assertOk(Fs.writeString(p, code))
	val res = assertOk(Process.run(List(exe, p)))
	assertNe(res.exitCode, 0, s"Expected compile failure for $file, but exited 0")
	val combined = s"${res.stdout}\n${res.stderr}"
	assertTrue(combined.contains(expected), s"Expected '$expected' in diagnostics for $file, got:\n$combined")

@test("sealed trait hierarchies and nested constructor-matrix exhaustiveness")
def testSealedTraitHierarchies(): Unit =
	val tree: Expr = Add(
		Mul(Num(3), BuiltinConst.Ten),
		Add(FlagLit(true), Add(MaybeNum(Some(5)), CustomConst(4)))
	)
	assertEq(evalExpr(tree), 40)
	assertEq(evalExpr(Zero), 0)
	assertEq(evalExpr(MaybeNum(None)), -1)
	assertEq(evalExpr(FlagLit(false)), 0)
	assertEq(evalExpr(BuiltinConst.UnitOne), 1)

	assertEq(describeTopKind(tree), "binary")
	assertEq(describeTopKind(Zero), "numeric")
	assertEq(describeTopKind(CustomConst(9)), "custom")
	assertEq(describeTopKind(BuiltinConst.Ten), "enum-const")

	// Exhaustive tuple match combining Option and Boolean
	val classifyPair = (pair: (Option[Int], Boolean)) =>
		pair match
			case (Some(v), true) => v
			case (Some(v), false) => -v
			case (None, true) => 1
			case (None, false) => 0
	assertEq(classifyPair((Some(7), true)), 7)
	assertEq(classifyPair((Some(7), false)), -7)
	assertEq(classifyPair((None, true)), 1)
	assertEq(classifyPair((None, false)), 0)

@test("@tailrec executes million-step loops in O(1) stack across all callable kinds")
def testTailCallOptimization(): Unit =
	// 1,000,000 iterations — 5x the VM's 200,000 maximum call-frame depth!
	assertEq(sumRangeTail(1000000L), 500000500000L)
	assertEq(TailMath.gcd(1071L * 99991L, 462L * 99991L), 21L * 99991L)
	assertEq(27L.collatzSteps(), 111)
	assertEq(CountdownState.Active(5000, 0).runToCompletion(), 12502500)

	// Build a 5,000-node linked list and traverse via receiver-rebinding `next.sumChain(...)`
	var chain = IntChain(1, None)
	for i <- 2 to 5000 do
		chain = IntChain(i, Some(chain))
	assertEq(chain.sumChain(), 12502500)

	val bigList = (1 to 4000).toList
	assertTrue(TailMath.allPositive(bigList))
	assertTrue(TailMath.containsVal(bigList, 3999))
	assertFalse(TailMath.containsVal(bigList, 9999))

	// Nested local `@tailrec def` with per-iteration closure capture isolation
	def buildCapturedThunks(n: Int): List[() => Int] =
		@tailrec
		def loop(i: Int, acc: List[() => Int]): List[() => Int] =
			if i <= 0 then acc
			else loop(i - 1, (() => i) :: acc)
		loop(n, Nil)

	val thunks = buildCapturedThunks(5)
	assertEq(thunks.map(fn => fn()), List(1, 2, 3, 4, 5))

	// Unit-returning tail loop (`if cond then ...` without `else`)
	var ticks = 0
	@tailrec
	def tickDown(rem: Int): Unit =
		if rem > 0 then
			ticks += 1
			tickDown(rem - 1)
	tickDown(10000)
	assertEq(ticks, 10000)

@test("variadic parameters (T*) and sequence spread (xs*) across functions, classes, and collections")
def testVariadicsAndSpread(): Unit =
	assertEq(sumInts(), 0)
	assertEq(sumInts(7), 7)
	assertEq(sumInts(1, 2, 3, 4, 5), 15)

	val xs = List(10, 20)
	val arr = Array(30, 40)
	assertEq(sumInts(xs*), 30)
	assertEq(sumInts(1, xs*, 2, arr*, (5 to 7)*), 121)
	assertEq(tailSumVariadic(0, 1, xs*, arr*), 101)

	assertEq(formatTagged("env"), "env:[]")
	assertEq(formatTagged("env", "|", "prod", "eu"), "env:[prod|eu]")
	assertEq(formatTagged(prefix = "tags", items = List("a", "b")*), "tags:[a,b]")

	// Generic type unification through direct varargs and spread sequences
	val p1: List[Int] = packGeneric(1, 2, 3)
	val p2: List[String] = packGeneric(List("x", "y")*)
	val p3: List[Char] = packGeneric("hi"*, List('!')*)
	assertEq(p1, List(1, 2, 3))
	assertEq(p2, List("x", "y"))
	assertEq(p3, List('h', 'i', '!'))

	// Variadic primary and auxiliary class constructors
	val bag1 = TagBag("nums", 10, 20, 30)
	val bag2 = TagBag("more", bag1.items*, 40)
	val bag3 = TagBag(100, 200)
	val bag4 = TagBag[String]()
	assertEq(bag1.items, List(10, 20, 30))
	assertEq(bag2.items, List(10, 20, 30, 40))
	assertEq(bag2.count, 4)
	assertEq(bag3.name, "unnamed")
	assertEq(bag3.items, List(100, 200))
	assertEq(bag4.name, "unnamed")
	assertEq(bag4.items, Nil)

	// Built-in collection constructors with spread arguments
	assertEq(List(0, xs*, 99), List(0, 10, 20, 99))
	assertEq(Array(0, xs*, 99).toList, List(0, 10, 20, 99))
	assertEq(Set(1, List(2, 2, 3)*, 1).size, 3)
	assertEq(Deque(1, xs*, 4).toList, List(1, 10, 20, 4))
	assertEq(ArrayBuffer(xs*, arr*).toList, List(10, 20, 30, 40))

@test("compiler rejects non-exhaustive sealed/ADT matches, invalid @tailrec, and invalid varargs/spreads")
def testNegativeDiagnostics(): Unit =
	val exe = resolveStockBin()
	val tmp = assertOk(Fs.createTempDir("stock-suite22-neg-"))
	defer Fs.removeAll(tmp)

	// 1. Non-exhaustive sealed trait match
	expectCompileErr(
		exe, tmp, "sealed_missing.st",
		"""sealed trait Shape
case class Circle(r: Int) extends Shape
case class Square(s: Int) extends Shape
case object PointDot extends Shape

def area(s: Shape): Int = s match
	case Circle(r) => r * r
""",
		"non-exhaustive match on sealed trait 'Shape' (missing cases 'Square', 'PointDot')"
	)

	// 2. Non-exhaustive nested pattern inside sealed trait (`Wrap(Some(x))` missing `Wrap(None)`)
	expectCompileErr(
		exe, tmp, "nested_missing.st",
		"""sealed trait Boxed
case class Wrap(opt: Option[Int]) extends Boxed

def unwrap(b: Boxed): Int = b match
	case Wrap(Some(x)) => x
""",
		"missing case 'Wrap(None)'"
	)

	// 3. Non-exhaustive Option / Result / Boolean matches
	expectCompileErr(
		exe, tmp, "opt_missing.st",
		"""def f(o: Option[Int]): Int = o match
	case Some(x) => x
""",
		"non-exhaustive match on 'Option[Int]' (missing case 'None')"
	)
	expectCompileErr(
		exe, tmp, "bool_missing.st",
		"""def f(b: Boolean): Int = b match
	case true => 1
""",
		"non-exhaustive match on 'Boolean' (missing case 'false')"
	)

	// 4. Unsealed sub-trait extending a sealed trait & cross-file sealed trait extension
	expectCompileErr(
		exe, tmp, "unsealed_subtrait.st",
		"""sealed trait Root
trait OpenBranch extends Root
""",
		"trait 'OpenBranch' extending sealed trait 'Root' must also be declared 'sealed'"
	)

	val pkgDir = Path.join(tmp, "sealedpkg")
	assertOk(Fs.mkdirAll(pkgDir))
	assertOk(Fs.writeString(Path.join(pkgDir, "a.st"), "package sealedpkg\nsealed trait Token\ncase object Eof extends Token\n"))
	assertOk(Fs.writeString(Path.join(pkgDir, "b.st"), "package sealedpkg\ncase class Ident(s: String) extends Token\n@main def run(): Unit = ()\n"))
	val pkgRes = assertOk(Process.run(List(exe, pkgDir)))
	assertNe(pkgRes.exitCode, 0)
	assertTrue(s"${pkgRes.stdout}\n${pkgRes.stderr}".contains("cannot extend sealed trait 'Token' outside of its defining file"))

	// 5. `@tailrec` rejections
	expectCompileErr(
		exe, tmp, "tailrec_no_rec.st",
		"@tailrec\ndef plain(x: Int): Int = x + 1\n",
		"@tailrec method 'plain' contains no recursive calls"
	)
	expectCompileErr(
		exe, tmp, "tailrec_nontail.st",
		"@tailrec\ndef fact(n: Int): Int = if n <= 1 then 1 else n * fact(n - 1)\n",
		"@tailrec method 'fact' contains a recursive call not in tail position"
	)
	expectCompileErr(
		exe, tmp, "tailrec_defer.st",
		"""@tailrec
def withDefer(n: Int): Int =
	defer println("exit")
	if n <= 0 then 0 else withDefer(n - 1)
""",
		"@tailrec method 'withDefer' contains a recursive call not in tail position"
	)
	expectCompileErr(
		exe, tmp, "tailrec_in_lambda.st",
		"""@tailrec
def sneaky(n: Int): Int =
	if n <= 0 then 0
	else
		val f = () => sneaky(n - 1)
		val _ = f()
		sneaky(n - 1)
""",
		"@tailrec method 'sneaky' contains a recursive call not in tail position"
	)
	expectCompileErr(
		exe, tmp, "tailrec_public_trait.st",
		"""trait Walkable:
	@tailrec
	def walk(n: Int): Int = if n <= 0 then 0 else walk(n - 1)
""",
		"must be declared 'private'"
	)

	// 6. Variadic & spread rejections
	expectCompileErr(
		exe, tmp, "vararg_not_last.st",
		"def bad(xs: Int*, y: Int): Int = y\n",
		"variadic parameter 'xs' must be the last parameter"
	)
	expectCompileErr(
		exe, tmp, "vararg_default.st",
		"def bad(xs: Int* = Nil): Int = 0\n",
		"variadic parameter 'xs' cannot have a default value"
	)
	expectCompileErr(
		exe, tmp, "spread_non_vararg.st",
		"def add(a: Int, b: Int): Int = a + b\nval xs = List(1, 2)\nprintln(add(xs*))\n",
		"cannot unpack spread argument ('*') into non-variadic function 'add'"
	)
	expectCompileErr(
		exe, tmp, "spread_non_seq.st",
		"def sum(xs: Int*): Int = 0\nprintln(sum(42*))\n",
		"cannot spread non-sequence value of type 'Int' with '*'"
	)
	expectCompileErr(
		exe, tmp, "spread_wrong_elem.st",
		"def sum(xs: Int*): Int = 0\nval bad = List(\"nope\")\nprintln(sum(bad*))\n",
		"expected sequence of 'Int', got sequence of 'String'"
	)
