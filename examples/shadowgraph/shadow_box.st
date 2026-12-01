package shadowgraph

class ShadowBox(val x: Int):
	def compute(x: Int): Int =
		val outerSum = this.x + x
		val blockVal =
			val x = outerSum + 10
			val f: Int => Int = x => x * 2
			val branch =
				if x > 100 then
					var x = 7
					x = x + 3
					f(x)
				else
					0
			x + branch
		blockVal + x

object BlockArgs:
	def combine(a: Int, b: Int): Int =
		a * 1000 + b
