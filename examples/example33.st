case class `kv-entry`(`type`: String, `val`: Int)

class `Weird Counter`(val `init-val`: Int):
	private var `var`: Int = `init-val`

	def `match`(`case`: Int, `return`: Int): Int =
		`var` += `case` * `return`
		`var`

	def `current value!`: Int = `var`

@main def runBackticksAndIdentifiers(): Unit =
	val entry = `kv-entry`("alpha", 15)
	val copyEntry = entry.copy(`val` = 25)

	val wc = `Weird Counter`(10)
	val r1 = wc.`match`(3, 4)
	val r2 = wc.`match`(5, 2)
	val cur = wc.`current value!`

	// Underscore identifier boundaries (note space before `=` on `trailing_`)
	val _a = 5
	val a_1_b_2 = 14
	val trailing_ = 21
	val __dunder__ = 8
	val uSum = _a + a_1_b_2 + trailing_ + __dunder__ + (r2 - r2)

	println(s"Backtick dispatch: ${copyEntry.`type`}:${copyEntry.`val`}:$r1:$cur:$uSum")
