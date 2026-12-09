class GraphNode(val id: Int, var weight: Int):
	var next: GraphNode = this

	def walkSum(steps: Int): Int =
		var cur: GraphNode = this
		var acc = 0
		var rem = steps
		while rem > 0 do
			acc = acc + cur.id * cur.weight
			cur.weight += 1
			cur = cur.next
			rem -= 1
		acc

class ShadowBox(val x: Int):
	def compute(x: Int): Int =
		// Here `x` is method param (5), `this.x` is field (100)
		val outerSum = this.x + x // 105
		val blockVal =
			val x = outerSum + 10   // 115
			val f: Int => Int = x => x * 2
			val branch =
				if x > 100 then
					var x = 7
					x = x + 3
					f(x)                // f(10) = 20
				else
					0
			x + branch              // 115 + 20 = 135
		blockVal + x              // 135 + 5 (method param) = 140

object BlockArgs:
	def combine(a: Int, b: Int): Int =
		a * 1000 + b

@main def runShadowAndCycles(): Unit =
	// 1) Cyclic 3-node ring: n1 -> n2 -> n3 -> n1
	val n1 = GraphNode(1, 10)
	val n2 = GraphNode(2, 20)
	val n3 = GraphNode(3, 30)
	n1.next = n2
	n2.next = n3
	n3.next = n1

	// 5 steps starting at n1:
	// step 1 (n1): 1*10 = 10, n1.w becomes 11
	// step 2 (n2): 2*20 = 40, n2.w becomes 21
	// step 3 (n3): 3*30 = 90, n3.w becomes 31
	// step 4 (n1): 1*11 = 11, n1.w becomes 12
	// step 5 (n2): 2*21 = 42, n2.w becomes 22
	// Total = 10 + 40 + 90 + 11 + 42 = 193
	val ringSum = n1.walkSum(5)

	// 2) Extreme shadowing check:
	val sb = ShadowBox(100)
	val shadowRes = sb.compute(5)

	// 3) Multi-line indented blocks inside function call arguments:
	val argResult = BlockArgs.combine(
		{
			var s = 0
			var i = 1
			while i <= 4 do
				s += i
				i += 1
			s
		},
		{
			val base = 12
			if base > 10 then base * 3 else 0
		}
	)

	println(s"Ring sum: $ringSum")
	println(s"Shadow result: $shadowRes")
	println(s"Block args: $argResult")
