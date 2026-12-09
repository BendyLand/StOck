class BoxedCounter(val label: String, var count: Int)

class EvalLog:
	var events: Int = 0

	def record(code: Int): Unit =
		events = events * 10 + code

object LvalueTorture:
	def selectBox(boxes: Array[BoxedCounter], index: Int, log: EvalLog): BoxedCounter =
		log.record(1)
		boxes(index)

	def allocAndCompute(delta: Int, log: EvalLog): Int =
		log.record(2)
		var i = 0
		var checksum = 0
		while i < 200 do
			val junk = BoxedCounter("temp", i)
			checksum += junk.count
			i += 1
		// sum(0..199) = 19900, 19900 % 5 == 0
		delta + (checksum % 5)

	def renderPair(a: BoxedCounter, b: BoxedCounter, extra: Int): String =
		s"${a.label}:${a.count}->${b.label}:${b.count + extra}"

	def heronArea(a: Double, b: Double, c: Double): Double =
		val s = (a + b + c) / 2.0
		Math.sqrt(s * (s - a) * (s - b) * (s - c))

@main def runCompoundAndInterp(): Unit =
	val boxes = new Array[BoxedCounter](2)
	boxes(0) = BoxedCounter("alpha", 10)
	boxes(1) = BoxedCounter("beta", 50)

	val log = EvalLog()

	// Receiver selectBox(...) MUST evaluate exactly once per compound assignment
	LvalueTorture.selectBox(boxes, 0, log).count += LvalueTorture.allocAndCompute(7, log)
	LvalueTorture.selectBox(boxes, 1, log).count -= LvalueTorture.allocAndCompute(15, log)

	val msg = s"[${LvalueTorture.renderPair(boxes(0), boxes(1), LvalueTorture.allocAndCompute(5, log))}|trace=${log.events}]"

	// 13-14-15 triangle has exact area 84.0
	val area = LvalueTorture.heronArea(13.0, 14.0, 15.0)
	val exact = area == 84.0

	println(s"Compound trace: $msg")
	println(s"Heron area exact: $exact ($area)")
