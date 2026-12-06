import std.test.*

class CounterBundle(val inc: Int => Int, val dec: Int => Int, val snap: () => Int)

@test("default parameters and out-of-order named arguments")
def testDefaultAndNamedArgs(): Unit =
	def formatTag(name: String, prefix: String = "[", suffix: String = "]", repeat: Int = 1): String =
		s"$prefix$name$suffix".repeat(repeat)

	assertEq(formatTag("ok"), "[ok]")
	assertEq(formatTag("ok", "<", ">"), "<ok>")
	assertEq(formatTag("hi", repeat = 2, prefix = "("), "(hi](hi]")
	assertEq(formatTag(suffix = "!", name = "go", prefix = "¡"), "¡go!")

@test("nested local functions and mutual recursion sharing enclosing state")
def testLocalAndMutualRecursion(): Unit =
	var steps = 0
	def isEven(n: Int): Boolean =
		steps += 1
		if n == 0 then true else isOdd(n - 1)
	def isOdd(n: Int): Boolean =
		steps += 1
		if n == 0 then false else isEven(n - 1)

	assertTrue(isEven(12))
	assertFalse(isOdd(12))
	assertEq(steps, 26)

@test("curried functions, higher-order composition, and placeholder lambdas")
def testHigherOrderAndPlaceholders(): Unit =
	def makeAdder(base: Int): Int => Int =
		x => base + x

	def compose(f: Int => Int, g: Int => Int): Int => Int =
		x => f(g(x))

	val add10 = makeAdder(10)
	val times3ThenAdd10 = compose(add10, _ * 3)
	assertEq(times3ThenAdd10(7), 31)

	val nums = List(1, 2, 3, 4, 5)
	assertEq(nums.map(_ * 2), List(2, 4, 6, 8, 10))
	assertEq(nums.foldLeft(0, _ + _), 15)

	val pairs = List((2, 5), (3, 4), (6, 7))
	val sums = pairs.map((a, b) => a * b)
	assertEq(sums, List(10, 12, 42))

@test("shared mutable upvalue cells across sibling closures and deep escaping scopes")
def testClosuresAndUpvalueCells(): Unit =
	def makeCounter(start: Int): CounterBundle =
		var value = start
		var ops = 0
		def adjust(d: Int): Int =
			ops += 1
			value += d
			value
		CounterBundle(
			d => adjust(d),
			d => adjust(-d),
			() => value * 100 + ops
		)

	val c1 = makeCounter(10)
	val c2 = makeCounter(50)

	assertEq(c1.inc(5), 15)
	assertEq(c1.dec(3), 12)
	assertEq(c1.snap(), 1202)

	assertEq(c2.inc(1), 51)
	assertEq(c2.snap(), 5101)
	assertEq(c1.snap(), 1202, "independent closure instances must not alias cells")

@test("per-iteration loop variable capture isolation")
def testLoopCaptureIsolation(): Unit =
	val fns = ArrayBuffer.empty
	for i <- 1 to 4 do
		val captured = i * 10
		fns.append(() => captured)

	val results = fns.toList.map(fn => fn())
	assertEq(results, List(10, 20, 30, 40))
