/* Outer nested block comment
   /* Level 2 comment containing "quotes" and // line-comment text
      /* Level 3 /***/ */
      Still inside level 2 * /
   */
   Back in level 1
*/
class PipeVal(val v: Int):
	def add(d: Int): PipeVal = PipeVal(v + d)
	def mul(k: Int): PipeVal = PipeVal(v * k)

object LayoutTorture:
	def fiveLevelCliff(limit: Int): Int =
		var sum = 0
		for a <- 1 to limit do
// 0-tab comment inside indented loop must not emit DEDENT!
			if a % 2 == 1 then
							// Over-indented comment must not emit INDENT!
				for b <- 1 to a do

					if b <= 2 then
						/* Multi-line block comment
						   at depth 5 before cliff drop */
						sum += a * 10 + b
		// Drops 4 indentation levels on a single token boundary:
		sum + 5

	def semiAndContinuations(): Int =
		var a = 2; val b = 3; a = a * b + 1
		val piped = PipeVal(4)
			.add(3)
			.mul(5)
			.add(-2)
			.v
		val parenSuppressedIndent = (
			100
	+ 20
				+ 3
		)
		a * 10000 + piped * 100 + parenSuppressedIndent

@main def runLayoutAndComments(): Unit =
	val cmtExpr = 10 /* one /* two */ one */ + /***/ 15 /* * / */ + 17
	val cliff = LayoutTorture.fiveLevelCliff(5)
	val cont = LayoutTorture.semiAndContinuations()

	println(s"Nested comments: $cmtExpr")
	println(s"Five-level cliff: $cliff")
	println(s"Semicolons and continuations: $cont")
