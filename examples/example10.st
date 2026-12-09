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
			// Allocate ephemeral garbage before building children to pressure the heap
			var junk = 0
			var k = 0
			while k < 8 do
				val temp = Tree.Leaf(k + seed)
				temp match
					case Tree.Leaf(v) => junk += v
					case _            => junk += 0
				k += 1

			// Left result sits unnamed on the operand stack while right subtree allocates!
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
				// Result of evaluate(l) + w sits on operand stack during evaluate(r)
				fn(evaluate(l) + w + evaluate(r))

@main def runGcStress(): Unit =
	var total = 0
	var round = 1
	while round <= 5 do
		// Each depth-9 tree allocates 1,023 live nodes + ~4,000 dead temp nodes + 511 closures
		val combined =
			TreeOps.evaluate(TreeOps.build(8, round)) +
			TreeOps.evaluate(TreeOps.build(8, round + 10))
		total += combined
		round += 1

	// Small deterministic verification tree (depth 2, seed 1):
	// depth 2, seed 1: bias = (6+1)%7 = 0, junk = 0+1..7+1 = 36, junk%3 = 0 -> w = 0, fn = x => x + 0
	//   left = build(1, 3): bias = (3+3)%7 = 6, junk = 3..10 = 52, 52%3 = 1 -> w = 7, fn = x => x + 6
	//     ll = build(0, 7) -> Leaf(8)
	//     lr = build(0, 8) -> Leaf(9)
	//     eval(left) = (8 + 7 + 9) + 6 = 30
	//   right = build(1, 4): bias = (3+4)%7 = 0, junk = 4..11 = 60, 60%3 = 0 -> w = 0, fn = x => x + 0
	//     rl = build(0, 9)  -> Leaf(10)
	//     rr = build(0, 10) -> Leaf(11)
	//     eval(right) = (10 + 0 + 11) + 0 = 21
	// eval(root) = (30 + 0 + 21) + 0 = 51
	val verifySmall = TreeOps.evaluate(TreeOps.build(2, 1))
	println(s"Small tree check: $verifySmall")
	println(s"GC stress total: $total")

def pureSpec(depth: Int, seed: Int): Int =
		if depth <= 0 then
			(seed % 13) + 1
		else
			val bias = (depth * 3 + seed) % 7
			val junk = 8 * seed + 28
			val w = bias + (junk % 3)
			pureSpec(depth - 1, seed * 2 + 1) + w + pureSpec(depth - 1, seed * 2 + 2) + bias
