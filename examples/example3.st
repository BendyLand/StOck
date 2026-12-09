enum Expr:
	case Literal(value: Double)
	case Variable(name: String)
	case Negate(inner: Expr)
	case Binary(left: Expr, op: Op, right: Expr)

enum Op:
	case Add, Subtract, Multiply, Divide

class Environment:
	private val names: Array[String] = new Array[String](16)
	private val values: Array[Double] = new Array[Double](16)
	private var count: Int = 0

	def set(name: String, value: Double): Unit =
		var i = 0
		var found = false
		while i < count && !found do
			if names(i) == name then
				values(i) = value
				found = true
			i += 1

		if !found && count < 16 then
			names(count) = name
			values(count) = value
			count += 1

	def lookup(name: String, fallback: Double): Double =
		var i = 0
		var result = fallback
		var found = false
		while i < count && !found do
			if names(i) == name then
				result = values(i)
				found = true
			i += 1
		result

object Evaluator:
	def eval(expr: Expr, env: Environment): Double =
		expr match
			case Expr.Literal(v) =>
				v
			case Expr.Variable(name) =>
				env.lookup(name, 0.0)
			case Expr.Negate(inner) =>
				-eval(inner, env)
			case Expr.Binary(left, op, right) =>
				val lVal = eval(left, env)
				val rVal = eval(right, env)
				applyOp(op, lVal, rVal)

	private def applyOp(op: Op, a: Double, b: Double): Double =
		op match
			case Op.Add      => a + b
			case Op.Subtract => a - b
			case Op.Multiply => a * b
			case Op.Divide   => if b == 0.0 then 0.0 else a / b

@main def runExpressions(): Unit =
	val env = Environment()
	env.set("rate", 1.5)
	env.set("base", 10.0)
	// Represents: -(base + (rate * 4.0))
	val ast = Expr.Negate(
		Expr.Binary(
			Expr.Variable("base"),
			Op.Add,
			Expr.Binary(Expr.Variable("rate"), Op.Multiply, Expr.Literal(4.0))
		)
	)
	val answer = Evaluator.eval(ast, env)
	println(s"Evaluated result: $answer")
