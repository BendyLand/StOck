class SideEffectTracker:
	var trace: Int = 0

	def hit(tag: Int, result: Boolean): Boolean =
		trace = trace * 10 + tag
		result

	def num(tag: Int, value: Int): Int =
		trace = trace * 10 + tag
		value

object LoopCaptures:
	def buildClosures(n: Int): Array[() => Int] =
		val fns = new Array[() => Int](n)
		var sharedOuter = 0
		var i = 0

		while i < n do
			val frozenIter = i * 10
			var perIterCalls = 0
			fns(i) = () =>
				perIterCalls += 1
				sharedOuter += 1
				frozenIter + perIterCalls * 100 + sharedOuter
			i += 1

		fns

@main def runEvalTraps(): Unit =
	val t = SideEffectTracker()

	// 1) Short-circuiting:
	// hit(1, false) is false -> hit(2, true) MUST be skipped
	// Right side of || runs: hit(3, true) is true -> hit(4, true) MUST be skipped
	// Whole || is true -> right side of outer && runs: hit(5, false)
	val b1 =
		(t.hit(1, false) && t.hit(2, true)) ||
		(t.hit(3, true) || t.hit(4, true)) && t.hit(5, false)

	println(s"b1: $b1, trace1: ${t.trace}")

	// 2) Left-to-right argument & array-assignment evaluation order:
	t.trace = 0
	val slots = new Array[Int](4)
	slots(t.num(1, 2)) = t.num(2, 50) + t.num(3, 7)

	def combine3(a: Int, b: Int, c: Int): Int =
		a * 100 + b * 10 + c

	val combined = combine3(t.num(4, 1), t.num(5, 2), t.num(6, 3))
	println(s"slot(2): ${slots(2)}, combined: $combined, trace2: ${t.trace}")

	// 3) Per-iteration closure cells vs shared outer cell:
	val arr = LoopCaptures.buildClosures(3)
	val r0a = arr(0)() // frozen=0,   perIter=1 (100), shared=1 -> 101
	val r2a = arr(2)() // frozen=20,  perIter=1 (100), shared=2 -> 122
	val r0b = arr(0)() // frozen=0,   perIter=2 (200), shared=3 -> 203
	val r1a = arr(1)() // frozen=10,  perIter=1 (100), shared=4 -> 114
	println(s"loop closures: $r0a, $r2a, $r0b, $r1a")
