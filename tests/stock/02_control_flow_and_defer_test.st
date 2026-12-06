import std.test.*

@test("if/then/else expressions and multi-branch chains")
def testIfExpressions(): Unit =
	def classify(n: Int): String =
		if n < 0 then "neg"
		else if n == 0 then "zero"
		else if n < 10 then "small"
		else "large"

	assertEq(classify(-5), "neg")
	assertEq(classify(0), "zero")
	assertEq(classify(7), "small")
	assertEq(classify(42), "large")

@test("while loops with break and continue across nested scopes")
def testWhileBreakContinue(): Unit =
	var i = 0
	var acc = 0
	while i < 20 do
		i += 1
		if i % 2 == 0 then
			continue
		if i > 11 then
			break
		acc += i
	// 1 + 3 + 5 + 7 + 9 + 11 = 36
	assertEq(acc, 36)
	assertEq(i, 13)

@test("for ranges: inclusive to, exclusive until, positive and negative step by")
def testForRanges(): Unit =
	var sumTo = 0
	for x <- 1 to 5 do
		sumTo += x
	assertEq(sumTo, 15)

	var sumUntil = 0
	for x <- 1 until 5 do
		sumUntil += x
	assertEq(sumUntil, 10)

	val evens = ArrayBuffer.empty
	for x <- 0 to 10 by 3 do
		evens.append(x)
	assertEq(evens.toList, List(0, 3, 6, 9))

	val countdown = ArrayBuffer.empty
	for x <- 10 to 2 by -3 do
		countdown.append(x)
	assertEq(countdown.toList, List(10, 7, 4))

@test("for comprehensions with multiple generators, guards, and yield")
def testForYieldComprehensions(): Unit =
	val pairs =
		for
			i <- 1 to 4
			j <- 1 to 4
			if i < j && (i + j) % 2 == 1
		yield (i, j)

	assertEq(pairs, List((1, 2), (1, 4), (2, 3), (3, 4)))

	val chars = for ch <- "a1b2c" if ch.isLetter yield ch.toUpper
	assertEq(chars, List('A', 'B', 'C'))

@test("defer executes in LIFO order on normal block exit and nested scopes")
def testDeferLifoNormalExit(): Unit =
	val log = ArrayBuffer.empty
	def run(): Int =
		defer log.append("outer-1")
		defer log.append("outer-2")
		val inner =
			defer log.append("inner-1")
			defer log.append("inner-2")
			log.append("inner-body")
			21
		log.append("outer-body")
		inner * 2

	assertEq(run(), 42)
	assertEq(
		log.toList,
		List("inner-body", "inner-2", "inner-1", "outer-body", "outer-2", "outer-1")
	)

@test("defer unwinds all active scopes on early return, continue, and break")
def testDeferEarlyReturnAndLoops(): Unit =
	val trace = ArrayBuffer.empty

	def probeReturn(flag: Boolean): String =
		defer trace.append("fn-exit")
		if flag then
			defer trace.append("branch-exit")
			trace.append("before-return")
			return "early"
		trace.append("unreachable")
		"normal"

	assertEq(probeReturn(true), "early")
	assertEq(trace.toList, List("before-return", "branch-exit", "fn-exit"))

	val loopLog = ArrayBuffer.empty
	for i <- 1 to 4 do
		defer loopLog.append(s"end-$i")
		if i == 2 then
			continue
		if i == 3 then
			break
		loopLog.append(s"work-$i")

	assertEq(loopLog.toList, List("work-1", "end-1", "end-2", "end-3"))
