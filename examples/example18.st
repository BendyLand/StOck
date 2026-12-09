enum StepKind:
	case Advance(delta: Int)
	case Scale(factor: Int, cap: Int)
	case Reset(floor: Int)

object StackAndPrecedence:
	def noisyValue(x: Int): Int =
		x * 3 + 1

	def runStateLoop(iterations: Int): Int =
		var state = 5
		var i = 0
		while i < iterations && (state >= 0 || state == -999) do
			// Non-Unit call in statement position: compiler must emit POP
			if i % 2 == 0 then
				noisyValue(i)
			else
				noisyValue(i + 1)

			val cmd =
				if i % 3 == 0 then StepKind.Advance(7)
				else if i % 3 == 1 then StepKind.Scale(2, 100)
				else StepKind.Reset(13)

			state = cmd match
				case StepKind.Advance(d) =>
					state + d
				case StepKind.Scale(f, cap) =>
					(state * f) % cap
				case StepKind.Reset(fl) =>
					(state % 10) + fl

			i += 1
		state

@main def runDiscipline(): Unit =
	// Left-associativity checks:
	val a1 = 100 - 30 - 10   // (100 - 30) - 10 = 60 (right-assoc would give 80)
	val a2 = 120 / 6 / 2     // (120 / 6) / 2 = 10   (right-assoc would give 40)
	val a3 = 29 % 10 % 4     // (29 % 10) % 4 = 1

	// && must bind tighter than ||:
	var sideEffects = 0
	def touchFalse(): Boolean =
		sideEffects += 1
		false

	val prec1 = true || touchFalse() && touchFalse()
	val prec2 = false && touchFalse() || true

	val loopState = StackAndPrecedence.runStateLoop(5000)

	val table = new Array[Int => (Int => Int)](3)
	table(0) = a => b => a + b
	table(1) = a => b => a * b
	table(2) = a => b => a * 10 - b
	val curried = table(0)(3)(4) + table(1)(5)(6) + table(2)(8)(3)

	println(s"Assoc: $a1, $a2, $a3")
	println(s"Precedence: $prec1, $prec2 | sideEffects: $sideEffects")
	println(s"Loop 5000 state: $loopState | curried: $curried")
