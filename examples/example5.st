class CounterPair(val inc: Int => Int, val dec: Int => Int, val read: () => Int)

object ClosureFactory:
	def makeSharedCounter(start: Int): CounterPair =
		var value: Int = start
		var mutations: Int = 0

		def recordAndReturn(delta: Int): Int =
			value = value + delta
			mutations = mutations + 1
			value

		val incrementer: Int => Int = step =>
			recordAndReturn(step)

		val decrementer: Int => Int = step =>
			recordAndReturn(-step)

		val reader: () => Int = () =>
			value * 100 + mutations

		CounterPair(incrementer, decrementer, reader)

	def curryAddMul(offset: Int): Int => (Int => Int) =
		scale =>
			input =>
				(input + offset) * scale

	def compose(f: Int => Int, g: Int => Int): Int => Int =
		x => f(g(x))

	def repeatTransform(fn: Int => Int, times: Int): Int => Int =
		if times <= 0 then
			x => x
		else
			compose(fn, repeatTransform(fn, times - 1))

class SignalAccumulator(val initial: Int):
	private var state: Int = initial

	def makeUpdater(weight: Int): Int => Int =
		var localCalls: Int = 0
		sample =>
			localCalls = localCalls + 1
			state = state + sample * weight + localCalls
			state

@main def runClosuresStress(): Unit =
	val c1 = ClosureFactory.makeSharedCounter(10)
	val c2 = ClosureFactory.makeSharedCounter(100)

	val a1 = c1.inc(5)    // value = 15, mutations = 1
	val a2 = c1.dec(3)    // value = 12, mutations = 2
	val b1 = c2.inc(20)   // value = 120, mutations = 1 (must not collide with c1)
	val a3 = c1.inc(8)    // value = 20, mutations = 3

	println(s"c1 steps: $a1, $a2, $a3 | encoded: ${c1.read()}")
	println(s"c2 step: $b1 | encoded: ${c2.read()}")

	val stepFn = ClosureFactory.curryAddMul(2)(3) // (x + 2) * 3
	val thrice = ClosureFactory.repeatTransform(stepFn, 3)
	println(s"Curried thrice(1): ${thrice(1)}")

	val acc = SignalAccumulator(50)
	val u1 = acc.makeUpdater(2)
	val u2 = acc.makeUpdater(10)
	println(s"Acc sequence: ${u1(3)}, ${u2(4)}, ${u1(5)}")
