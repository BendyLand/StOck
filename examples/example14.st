package main

import "shadowgraph"

@main def runShadowAndCycles(): Unit =
	val n1 = shadowgraph.GraphNode(1, 10)
	val n2 = shadowgraph.GraphNode(2, 20)
	val n3 = shadowgraph.GraphNode(3, 30)
	n1.next = n2
	n2.next = n3
	n3.next = n1

	val ringSum = n1.walkSum(5)

	val sb = shadowgraph.ShadowBox(100)
	val shadowRes = sb.compute(5)

	val argResult = shadowgraph.BlockArgs.combine(
		if ringSum > 0 then
			var s = 0
			var i = 1
			while i <= 4 do
				s += i
				i += 1
			s
		else
			0,
		if shadowRes > 0 then
			val base = 12
			base * 3
		else
			0
	)

	println(s"Ring sum: $ringSum")
	println(s"Shadow result: $shadowRes")
	println(s"Block args: $argResult")
