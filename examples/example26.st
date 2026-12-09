class ReturnProbe(val reader: () => Int, val stopIndex: Int)

object ControlAndBits:
	def findAndClose(): ReturnProbe =
		var shared = 5
		val readShared: () => Int = () => shared

		for i <- 0 until 10 do
			shared += i
			if shared > 12 then
				shared += 100
				return ReturnProbe(readShared, i)

		ReturnProbe(readShared, -1)

	def midStackReturn(x: Int): Int =
		// `1000` is already pushed on the operand stack when `return` fires!
		1000 + (if x > 0 then return x * 7 else 5)

	def packRgba(r: Int, g: Int, b: Int, a: Int): Int =
		((a & 0xFF) << 24) | ((r & 0xFF) << 16) | ((g & 0xFF) << 8) | (b & 0xFF)

@main def runLoopsReturnAndBits(): Unit =
	var untilSum = 0
	for i <- 0 until 5 do
		untilSum += i

	var toSum = 0
	for i <- 1 to 5 do
		toSum += i

	val pairs =
		for
			a <- 1 to 4
			b <- 1 to 4
			if a < b && (a + b) % 2 == 1
		yield a * 10 + b

	var yieldSum = 0
	for p <- pairs do
		yieldSum += p

	val probe = ControlAndBits.findAndClose()
	val stackClean = ControlAndBits.midStackReturn(6) + ControlAndBits.midStackReturn(-1)

	var idxHits = 0
	def pickIdx(k: Int): Int =
		idxHits += 1
		k

	val counts = Array(10, 20, 30)
	counts(pickIdx(1)) += 7
	counts(pickIdx(1)) *= 2
	counts(pickIdx(2)) -= 12
	val arrSum = counts(0) + counts(1) + counts(2)

	val packed = ControlAndBits.packRgba(0x12, 0x34, 0x56, 0x78)
	val flipped = packed ^ 0x00FF00FF
	val chA = (flipped >> 24) & 0xFF
	val chR = (flipped >> 16) & 0xFF
	val chG = (flipped >> 8) & 0xFF
	val chB = flipped & 0xFF

	println(s"Ranges: until=$untilSum, to=$toSum | yieldSum=$yieldSum")
	println(s"Early return: closed=${probe.reader()}, idx=${probe.stopIndex} | midStack=$stackClean")
	println(s"Indexed compound: sum=$arrSum, idxHits=$idxHits")
	println(s"Bitwise channels: $chA,$chR,$chG,$chB")
