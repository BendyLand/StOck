object LocalRecursion:
	def mutualParitySteps(n: Int): Int =
		var steps = 0

		def evenCheck(x: Int): Boolean =
			steps += 1
			if x == 0 then true
			else oddCheck(x - 1)

		def oddCheck(x: Int): Boolean =
			steps += 1
			if x == 0 then false
			else evenCheck(x - 1)

		val ok = evenCheck(n)
		if ok then steps else -steps

	def fibCPS(n: Int, k: Int => Int): Int =
		if n < 2 then
			k(n)
		else
			fibCPS(
				n - 1,
				a =>
					fibCPS(
						n - 2,
						b => k(a + b)
					)
			)

	// Defunctionalized Ackermann on an explicit heap list stack to test deep stack + enum churn
	def ackermannIterative(mStart: Int, nStart: Int): Int =
		var m = mStart
		var n = nStart
		var todo: List[Int] = Nil
		var running = true

		while running do
			if m == 0 then
				n = n + 1
				if todo == Nil then
					running = false
				else
					m = todo.head
					todo = todo.tail
			else if n == 0 then
				m = m - 1
				n = 1
			else
				todo = (m - 1) :: todo
				n = n - 1

		n

@main def runCpsAndMutual(): Unit =
	val p10 = LocalRecursion.mutualParitySteps(10) // even -> +11 steps
	val p7  = LocalRecursion.mutualParitySteps(7)  // odd  -> -8 steps

	val f10 = LocalRecursion.fibCPS(10, x => x)           // 55
	val f12 = LocalRecursion.fibCPS(12, x => x * 2 + 1)   // 144 * 2 + 1 = 289

	val ack = LocalRecursion.ackermannIterative(3, 4)     // 2^(4+3) - 3 = 125

	println(s"Parity steps: $p10, $p7")
	println(s"CPS Fib: $f10, $f12")
	println(s"Ackermann(3, 4): $ack")
