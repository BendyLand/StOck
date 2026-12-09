enum Expr:
	case Const(n: Int)
	case Var(name: String)
	case Add(left: Expr, right: Expr)
	case Mul(left: Expr, right: Expr)

enum IrOp:
	case Load(slot: Int)
	case Push(v: Int)
	case Add
	case Neg

object DeepMatcher:
	def classify(n: Int): String =
		n match
			case 0                      => "zero"
			case x if x > 0 && x % 2 == 0 => s"pos-even:$x"
			case x if x > 0             => s"pos-odd:$x"
			case -1 | -2                => "small-neg"
			case _                      => "other-neg"

	def simplify(expr: Expr): Expr =
		val stepped = expr match
			case Expr.Add( l, r ) =>
				Expr.Add(simplify(l), simplify(r))
			case Expr.Mul( l, r ) =>
				Expr.Mul(simplify(l), simplify(r))
			case leaf =>
				leaf

		stepped match
			case Expr.Add(Expr.Const(a), Expr.Const(b)) =>
				Expr.Const(a + b)
			case Expr.Add(Expr.Const(0), r) =>
				r
			case Expr.Add(l, Expr.Const(0)) =>
				l
			case Expr.Mul(Expr.Const(0), _) | Expr.Mul(_, Expr.Const(0)) =>
				Expr.Const(0)
			case Expr.Mul(Expr.Const(k), x) if k == 2 =>
				Expr.Add(x, x)
			case Expr.Mul(Expr.Const(a), Expr.Const(b)) =>
				Expr.Const(a * b)
			case other =>
				other

	def formatExpr(e: Expr): String =
		e match
			case Expr.Const(n)  => n.toString
			case Expr.Var(name) => name
			case Expr.Add(l, r) => s"(${formatExpr(l)} + ${formatExpr(r)})"
			case Expr.Mul(l, r) => s"(${formatExpr(l)} * ${formatExpr(r)})"

	def peephole(ops: List[IrOp]): List[IrOp] =
		ops match
			case IrOp.Push(a) :: IrOp.Push(b) :: IrOp.Add :: rest =>
				peephole(IrOp.Push(a + b) :: rest)
			case IrOp.Push(0) :: IrOp.Add :: rest =>
				peephole(rest)
			case IrOp.Push(a) :: IrOp.Neg :: rest =>
				peephole(IrOp.Push(-a) :: rest)
			case head :: tail =>
				head :: peephole(tail)
			case Nil =>
				Nil

	def formatOps(ops: List[IrOp]): String =
		ops match
			case Nil =>
				""
			case head :: tail =>
				val text = head match
					case IrOp.Load(s) => s"Load($s)"
					case IrOp.Push(v) => s"Push($v)"
					case IrOp.Add     => "Add"
					case IrOp.Neg     => "Neg"
				if tail == Nil then text
				else s"$text, ${formatOps(tail)}"

@main def runDeepMatch(): Unit =
	val labels =
		s"${DeepMatcher.classify(0)}|" +
		s"${DeepMatcher.classify(6)}|" +
		s"${DeepMatcher.classify(7)}|" +
		s"${DeepMatcher.classify(-2)}|" +
		s"${DeepMatcher.classify(-9)}"

	// Hits k == 2 guard -> (n + n)
	val e1 = DeepMatcher.simplify(Expr.Mul(Expr.Const(2), Expr.Var("n")))
	// Binds k = 5, fails k == 2 guard, falls through to Const(5 * 3) -> 15
	val e2 = DeepMatcher.simplify(Expr.Mul(Expr.Const(5), Expr.Const(3)))
	// Hits second half of `|` (Mul(_, Const(0))) -> Const(0), then Add(0, 9) -> 9
	val e3 = DeepMatcher.simplify(
		Expr.Add(Expr.Mul(Expr.Var("z"), Expr.Const(0)), Expr.Const(9))
	)

	val rawIr =
		IrOp.Load(0) ::
		IrOp.Push(0) ::
		IrOp.Add ::
		IrOp.Push(3) ::
		IrOp.Push(4) ::
		IrOp.Add ::
		IrOp.Neg ::
		Nil
	val optIr = DeepMatcher.peephole(rawIr)

	println(s"Classify: $labels")
	println(s"Rewrite: ${DeepMatcher.formatExpr(e1)}, ${DeepMatcher.formatExpr(e2)}, ${DeepMatcher.formatExpr(e3)}")
	println(s"Peephole: ${DeepMatcher.formatOps(optIr)}")

