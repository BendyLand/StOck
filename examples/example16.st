class PairFn(val step: Int => Int, val snap: () => Int)

object DeepUpvalues:
	def buildHierarchy(seed: Int): List[PairFn] =
		var rootVar = seed

		def bumpRootRecursively(times: Int): Int =
			if times <= 0 then
				rootVar
			else
				rootVar += 3
				bumpRootRecursively(times - 1)

		def makeMiddle(tag: Int): PairFn =
			var midVar = tag * 100

			val stepFn: Int => Int = delta =>
				rootVar += delta
				midVar += delta * 10
				rootVar + midVar

			val snapFn: () => Int = () =>
				if midVar > 200 then
					val innerFn: Int => Int = k => rootVar * k + midVar
					innerFn(2)
				else
					rootVar + midVar

			PairFn(stepFn, snapFn)

		val p1 = makeMiddle(1)              // p1.midVar closes at 100; rootVar still open (10)
		val afterBump = bumpRootRecursively(4) // rootVar becomes 22 while still open
		val p2 = makeMiddle(2)              // p2.midVar closes at 200; shares rootVar
		rootVar += afterBump - 20           // rootVar becomes 24, then closes on return
		p1 :: p2 :: Nil

class Wallet(val ownerId: Int, var balance: Int):
	def makeTransferOut(fee: Int): Int => Int =
		amount =>
			this.balance -= (amount + fee)
			this.ownerId * 1000 + this.balance

class Merchant(val ownerId: Int, var balance: Int):
	def chargeCustomer(pullFunds: Int => Int, price: Int): Int =
		this.balance += price
		val receipt = pullFunds(price)
		receipt + this.ownerId

@main def runDeepUpvalues(): Unit =
	val pairs = DeepUpvalues.buildHierarchy(10)
	val p1 = pairs.head
	val p2 = pairs.tail.head

	val s1 = p1.snap()   // midVar=100 (<=200), rootVar=24 -> 124
	val m1 = p1.step(5)  // rootVar=29, p1.midVar=150 -> 179
	val m2 = p2.step(3)  // rootVar=32, p2.midVar=230 -> 262
	val s2 = p2.snap()   // midVar=230 (>200) -> 32*2 + 230 = 294
	val s3 = p1.snap()   // midVar=150 (<=200), rootVar=32 -> 182

	val w = Wallet(7, 500)
	val m = Merchant(9, 100)
	val pull = w.makeTransferOut(2)
	val res = m.chargeCustomer(pull, 40) // (7*1000 + 458) + 9 = 7467

	println(s"Upvalue trace: $s1, $m1, $m2, $s2, $s3")
	println(s"Cross-this receipt: $res | wallet: ${w.balance} | merchant: ${m.balance}")
