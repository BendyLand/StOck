package shadowgraph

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
