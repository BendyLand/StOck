enum Tree:
	case Leaf(value: Int)
	case Branch(weight: Int, transform: Int => Int, left: Tree, right: Tree)

object TreeOps:
	def build(depth: Int, seed: Int): Tree =
		if depth <= 0 then
			Tree.Leaf((seed % 13) + 1)
		else
			val bias = (depth * 3 + seed) % 7
			val fn: Int => Int = x => x + bias
			var junk = 0
			var k = 0
			while k < 8 do
				val temp = Tree.Leaf(k + seed)
				temp match
					case Tree.Leaf(v) => junk += v
					case _            => junk += 0
				k += 1

			merge(
				bias + (junk % 3),
				fn,
				build(depth - 1, seed * 2 + 1),
				build(depth - 1, seed * 2 + 2)
			)

	def merge(w: Int, fn: Int => Int, a: Tree, b: Tree): Tree =
		Tree.Branch(w, fn, a, b)

	def evaluate(tree: Tree): Int =
		tree match
			case Tree.Leaf(v) =>
				v
			case Tree.Branch(w, fn, l, r) =>
				fn(evaluate(l) + w + evaluate(r))

	def pureSpec(depth: Int, seed: Int): Int =
		if depth <= 0 then
			(seed % 13) + 1
		else
			val bias = (depth * 3 + seed) % 7
			val junk = 8 * seed + 28
			val w = bias + (junk % 3)
			pureSpec(depth - 1, seed * 2 + 1) + w + pureSpec(depth - 1, seed * 2 + 2) + bias

@main def runGcStress(): Unit =
	var heapTotal = 0
	var specTotal = 0
	var round = 1
	while round <= 5 do
		heapTotal += TreeOps.evaluate(TreeOps.build(8, round)) + TreeOps.evaluate(TreeOps.build(8, round + 10))
		specTotal += TreeOps.pureSpec(8, round) + TreeOps.pureSpec(8, round + 10)
		round += 1

	val verifySmall = TreeOps.evaluate(TreeOps.build(2, 1))
	println(s"Small tree check: $verifySmall")
	println(s"Matches pure spec: ${heapTotal == specTotal} ($heapTotal)")
