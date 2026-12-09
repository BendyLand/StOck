object IdSource:
	private var nextId: Int = 100

	def claim(step: Int): Int =
		val current = nextId
		nextId += step
		current

class Sensor(base: Int, val scale: Int):
	val id: Int = IdSource.claim(5)
	private var ticks: Int = 0
	private val initialReading: Int = computeReading(base)

	// Captures plain constructor param `base` alongside `this` fields during init
	val sampleFn: Int => Int = delta =>
		ticks += 1
		initialReading + (base + delta) * scale + ticks

	private val slotIndex: Int = Pool.register(this)

	private def computeReading(seed: Int): Int =
		seed * scale + (id - 100)

	def readCount: Int = ticks
	def poolSlot: Int = slotIndex

object Pool:
	private val items: Array[Sensor] = new Array[Sensor](8)
	private var count: Int = 0

	def register(s: Sensor): Int =
		val idx = count
		items(idx) = s
		count += 1
		idx

	def sumAll(delta: Int): Int =
		var acc = 0
		var i = 0
		while i < count do
			acc += items(i).sampleFn(delta)
			i += 1
		acc

@main def runInitOrder(): Unit =
	val s1 = Sensor(3, 2)   // id=100, initialReading=6,  slot=0
	val s2 = Sensor(10, 4)  // id=105, initialReading=45, slot=1

	val r1 = s1.sampleFn(4)   // ticks=1: 6 + (3+4)*2 + 1 = 21
	val r2 = s2.sampleFn(1)   // ticks=1: 45 + (10+1)*4 + 1 = 90
	val r3 = s1.sampleFn(-1)  // ticks=2: 6 + (3-1)*2 + 2 = 12

	// s1: ticks=3 -> 6 + 5*2 + 3 = 19
	// s2: ticks=2 -> 45 + 12*4 + 2 = 95
	val poolSum = Pool.sumAll(2)

	println(s"Sensor IDs: ${s1.id}, ${s2.id} | slots: ${s1.poolSlot}, ${s2.poolSlot}")
	println(s"Direct samples: $r1, $r2, $r3")
	println(s"Pool sum: $poolSum | counts: ${s1.readCount}, ${s2.readCount}")
