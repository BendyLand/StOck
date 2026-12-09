class IntBuffer(capacity: Int):
	private val data: Array[Int] = new Array[Int](capacity)
	private var currentSize: Int = 0

	def size: Int = currentSize

	def push(value: Int): Unit =
		if currentSize < capacity then
			data(currentSize) = value
			currentSize += 1

	def get(index: Int): Int =
		data(index)

	def map(transform: Int => Int): IntBuffer =
		val result = IntBuffer(currentSize)
		var i = 0
		while i < currentSize do
			result.push(transform(data(i)))
			i += 1
		result

	def filter(predicate: Int => Boolean): IntBuffer =
		val result = IntBuffer(currentSize)
		var i = 0
		while i < currentSize do
			val item = data(i)
			if predicate(item) then
				result.push(item)
			i += 1
		result

	def fold(initial: Int, combine: (Int, Int) => Int): Int =
		var accumulator = initial
		var i = 0
		while i < currentSize do
			accumulator = combine(accumulator, data(i))
			i += 1
		accumulator

	def forEach(action: Int => Unit): Unit =
		var i = 0
		while i < currentSize do
			action(data(i))
			i += 1

object MathOps:
	val doubleIt: Int => Int = x => x * 2
	val isEven: Int => Boolean = x => x % 2 == 0

	def makeClamp(min: Int, max: Int): Int => Int =
		value =>
			if value < min then min
			else if value > max then max
			else value

@main def runPipelines(): Unit =
	val numbers = IntBuffer(8)
	numbers.push(-5)
	numbers.push(2)
	numbers.push(9)
	numbers.push(14)
	numbers.push(25)

	val clamp0To20 = MathOps.makeClamp(0, 20)

	val processed = numbers
		.map(MathOps.doubleIt)
		.map(clamp0To20)
		.filter(x => x > 0)

	val total = processed.fold(0, (acc, n) => acc + n)

	processed.forEach: value =>
		println(s"Item: $value")

	println(s"Total sum: $total")
