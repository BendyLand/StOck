import std.test.*

type Pair[A, B] = (A, B)

enum Expr:
	case Lit(n: Int)
	case Neg(inner: Expr)
	case Add(left: Expr, right: Expr)
	case Mul(left: Expr, right: Expr)

	def eval: Int =
		this match
			case Expr.Lit(n)      => n
			case Expr.Neg(x)      => -x.eval
			case Expr.Add(l, r)   => l.eval + r.eval
			case Expr.Mul(l, r)   => l.eval * r.eval

enum BinTree[T]:
	case Empty
	case Branch(value: T, left: BinTree[T], right: BinTree[T])

case class Envelope(channel: String, payload: (Int, List[Int]))

// Top-level destructuring binding
val (topFirst, (topMid, topLast)) = (10, (20, 30))

@test("recursive ADTs and methods defined directly on enums")
def testEnumMethodsAndRecursion(): Unit =
	val e = Expr.Mul(
		Expr.Add(Expr.Lit(3), Expr.Lit(4)),
		Expr.Neg(Expr.Lit(-6))
	)
	assertEq(e.eval, 42)

	def treeSum(t: BinTree[Int]): Int =
		t match
			case BinTree.Empty => 0
			case BinTree.Branch(v, l, r) => v + treeSum(l) + treeSum(r)

	val tree = BinTree.Branch(
		10,
		BinTree.Branch(5, BinTree.Empty, BinTree.Empty),
		BinTree.Branch(7, BinTree.Branch(3, BinTree.Empty, BinTree.Empty), BinTree.Empty)
	)
	assertEq(treeSum(tree), 25)

@test("tuples, type aliases, and nested local/top-level destructuring")
def testTuplesAndDestructuring(): Unit =
	assertEq(topFirst + topMid + topLast, 60)

	val p: Pair[String, (Int, Boolean)] = ("status", (200, true))
	assertEq(p._1, "status")
	assertEq(p._2._1, 200)
	assertTrue(p._2._2)

	val (label, (code, ok)) = p
	assertEq(label, "status")
	assertEq(code, 200)
	assertTrue(ok)

@test("deep pattern matching: nested case classes, lists, | alternatives, and guards")
def testDeepPatternMatching(): Unit =
	def inspect(env: Envelope): String =
		env match
			case Envelope("admin" | "root", (code, head :: second :: _)) if code >= 200 =>
				s"priv:$code:${head + second}"
			case Envelope(ch, (_, single :: Nil)) =>
				s"single:$ch:$single"
			case Envelope(ch, (_, Nil)) =>
				s"empty:$ch"
			case Envelope(ch, (_, xs)) =>
				s"many:$ch:${xs.length}"

	assertEq(inspect(Envelope("root", (201, List(10, 25, 99)))), "priv:201:35")
	assertEq(inspect(Envelope("root", (100, List(10, 25)))), "many:root:2")
	assertEq(inspect(Envelope("guest", (200, List(7)))), "single:guest:7")
	assertEq(inspect(Envelope("guest", (200, Nil))), "empty:guest")

@test("runtime type-test patterns in match expressions")
def testTypePatterns(): Unit =
	def describeAny[T](v: T): String =
		v match
			case i: Int     => s"int:${i + 1}"
			case s: String  => s"str:${s.toUpperCase}"
			case b: Boolean => if b then "bool:T" else "bool:F"
			case p: PointLike => s"pt:${p.x}"
			case _          => "other"

	assertEq(describeAny(41), "int:42")
	assertEq(describeAny("stock"), "str:STOCK")
	assertEq(describeAny(false), "bool:F")
	assertEq(describeAny(PointLike(9)), "pt:9")

case class PointLike(x: Int)
