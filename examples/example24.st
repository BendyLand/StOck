case class Coord(x: Int, y: Int)
case class Actor(tag: String, pos: Coord, energy: Int)

object TupleAndCaseOps:
	def divMod(a: Int, b: Int): (Int, Int) =
		(a / b, a % b)

	def manhattanScore(actor: Actor, origin: (Int, Int)): Int =
		(actor, origin) match
			case (Actor(_, Coord(ax, ay), e), (ox, oy)) =>
				val dx = if ax >= ox then ax - ox else ox - ax
				val dy = if ay >= oy then ay - oy else oy - ay
				(dx + dy) * 100 + e

@main def runTuplesAndCaseClasses(): Unit =
	val c1 = Coord(4, 7)
	val c2 = Coord(4, 7)
	val c3 = Coord(4, 8)
	val eqCoords = (c1 == c2) && !(c1 == c3)

	val a1 = Actor("scout", Coord(4, 7), 50)
	val a2 = a1.copy(pos = Coord(4, 7))
	val a3 = a2.copy(energy = 35, tag = "guard")

	val eqCopied = a1 == a2
	val eqModified = a1 == a3

	val (q, r) = TupleAndCaseOps.divMod(47, 5)
	val bundle: (String, (Int, Int), Boolean) = ("ok", (q + 1, r * 10), q > r)
	val (status, (lo, hi), valid) = bundle
	val fieldSum = bundle._2._1 + bundle._2._2

	// dx = |4 - 1| = 3, dy = |7 - 12| = 5 -> (3 + 5)*100 + 35 = 835
	val score = TupleAndCaseOps.manhattanScore(a3, (1, 12))

	println(s"Structural eq: $eqCoords, $eqCopied, $eqModified")
	println(s"Tuple unpack: $status, $lo, $hi, $valid | fields: $fieldSum")
	println(s"Case destructure: $score")
