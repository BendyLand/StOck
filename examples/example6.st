enum Term:
	case Const(n: Int)
	case Var(id: String)
	case Add(left: Term, right: Term)
	case Mul(left: Term, right: Term)
	case Let(name: String, bound: Term, body: Term)

object Algebra:
	def simplify(term: Term): Term =
		term match
			case Term.Const(n) => Term.Const(n)
			case Term.Var(id)  => Term.Var(id)
			case Term.Add(l, r) =>
				simplifyAdd(simplify(l), simplify(r))
			case Term.Mul(l, r) =>
				simplifyMul(simplify(l), simplify(r))
			case Term.Let(name, bound, body) =>
				val cleanBound = simplify(bound)
				val substituted = substitute(body, name, cleanBound)
				simplify(substituted)

	private def simplifyAdd(left: Term, right: Term): Term =
		left match
			case Term.Const(a) =>
				right match
					case Term.Const(b) => Term.Const(a + b)
					case _ =>
						if a == 0 then right else Term.Add(left, right)
			case _ =>
				right match
					case Term.Const(b) =>
						if b == 0 then left else Term.Add(left, right)
					case _ =>
						if structurallyEqual(left, right) then
							simplifyMul(Term.Const(2), left)
						else
							Term.Add(left, right)

	private def simplifyMul(left: Term, right: Term): Term =
		left match
			case Term.Const(a) =>
				if a == 0 then Term.Const(0)
				else if a == 1 then right
				else
					right match
						case Term.Const(b) => Term.Const(a * b)
						case _             => Term.Mul(left, right)
			case _ =>
				right match
					case Term.Const(b) =>
						if b == 0 then Term.Const(0)
						else if b == 1 then left
						else Term.Mul(left, right)
					case _ =>
						Term.Mul(left, right)

	def substitute(term: Term, target: String, replacement: Term): Term =
		term match
			case Term.Const(n) => Term.Const(n)
			case Term.Var(id)  =>
				if id == target then replacement else Term.Var(id)
			case Term.Add(l, r) =>
				Term.Add(substitute(l, target, replacement), substitute(r, target, replacement))
			case Term.Mul(l, r) =>
				Term.Mul(substitute(l, target, replacement), substitute(r, target, replacement))
			case Term.Let(name, bound, body) =>
				val newBound = substitute(bound, target, replacement)
				val newBody =
					if name == target then body
					else substitute(body, target, replacement)
				Term.Let(name, newBound, newBody)

	def structurallyEqual(a: Term, b: Term): Boolean =
		a match
			case Term.Const(x) =>
				b match
					case Term.Const(y) => x == y
					case _             => false
			case Term.Var(x) =>
				b match
					case Term.Var(y) => x == y
					case _           => false
			case Term.Add(al, ar) =>
				b match
					case Term.Add(bl, br) => structurallyEqual(al, bl) && structurallyEqual(ar, br)
					case _                => false
			case Term.Mul(al, ar) =>
				b match
					case Term.Mul(bl, br) => structurallyEqual(al, bl) && structurallyEqual(ar, br)
					case _                => false
			case Term.Let(an, ab, aBody) =>
				b match
					case Term.Let(bn, bb, bBody) =>
						an == bn && structurallyEqual(ab, bb) && structurallyEqual(aBody, bBody)
					case _ => false

	def format(term: Term): String =
		term match
			case Term.Const(n)  => n.toString
			case Term.Var(id)   => id
			case Term.Add(l, r) => s"(${format(l)} + ${format(r)})"
			case Term.Mul(l, r) => s"(${format(l)} * ${format(r)})"
			case Term.Let(n, b, body) => s"(let $n = ${format(b)} in ${format(body)})"

@main def runRewriter(): Unit =
	// let x = (3 + 0) in ((x * 1) + (x + (0 * y)))
	// -> x = 3 -> (3 + (3 + 0)) -> (3 + 3) -> 6, and test variable preservation:
	// let a = (2 + 3) in ((z + 0) + (z + (a * 0))) -> (z + z) -> (2 * z)
	val expr1 = Term.Let(
		"x",
		Term.Add(Term.Const(3), Term.Const(0)),
		Term.Add(
			Term.Mul(Term.Var("x"), Term.Const(1)),
			Term.Add(Term.Var("x"), Term.Mul(Term.Const(0), Term.Var("y")))
		)
	)

	val expr2 = Term.Let(
		"a",
		Term.Add(Term.Const(2), Term.Const(3)),
		Term.Add(
			Term.Add(Term.Var("z"), Term.Const(0)),
			Term.Add(Term.Var("z"), Term.Mul(Term.Var("a"), Term.Const(0)))
		)
	)

	// Shadowing test: outer x = 10, inner let x = 4 in (x + x), plus outer x -> 8 + 10 = 18
	val expr3 = Term.Let(
		"x",
		Term.Const(10),
		Term.Add(
			Term.Let("x", Term.Const(4), Term.Add(Term.Var("x"), Term.Var("x"))),
			Term.Var("x")
		)
	)

	println(s"Simplified 1: ${Algebra.format(Algebra.simplify(expr1))}")
	println(s"Simplified 2: ${Algebra.format(Algebra.simplify(expr2))}")
	println(s"Simplified 3: ${Algebra.format(Algebra.simplify(expr3))}")
