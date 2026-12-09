enum Instr:
	case Push(v: Int)
	case Load(slot: Int)
	case Store(slot: Int)
	case Add, Sub, Mul, Div, Mod
	case Eq, Gt
	case Jump(target: Int)
	case JumpIfFalse(target: Int)
	case Halt

class MiniVM(val code: Array[Instr], val localCount: Int):
	private val stack: Array[Int] = new Array[Int](64)
	private val locals: Array[Int] = new Array[Int](localCount)
	private var sp: Int = 0
	private var ip: Int = 0

	private def push(v: Int): Unit =
		stack(sp) = v
		sp += 1

	private def pop(): Int =
		sp -= 1
		stack(sp)

	def run(): Int =
		var running = true
		while running do
			val instr = code(ip)
			ip += 1

			instr match
				case Instr.Push(v) =>
					push(v)
				case Instr.Load(slot) =>
					push(locals(slot))
				case Instr.Store(slot) =>
					locals(slot) = pop()
				case Instr.Add =>
					val b = pop()
					val a = pop()
					push(a + b)
				case Instr.Sub =>
					val b = pop()
					val a = pop()
					push(a - b)
				case Instr.Mul =>
					val b = pop()
					val a = pop()
					push(a * b)
				case Instr.Div =>
					val b = pop()
					val a = pop()
					push(a / b)
				case Instr.Mod =>
					val b = pop()
					val a = pop()
					push(a % b)
				case Instr.Eq =>
					val b = pop()
					val a = pop()
					push(if a == b then 1 else 0)
				case Instr.Gt =>
					val b = pop()
					val a = pop()
					push(if a > b then 1 else 0)
				case Instr.Jump(target) =>
					ip = target
				case Instr.JumpIfFalse(target) =>
					val cond = pop()
					if cond == 0 then
						ip = target
				case Instr.Halt =>
					running = false

		if sp > 0 then pop() else 0

object Programs:
	def buildProgram(list: List[Instr]): Array[Instr] =
		var len = 0
		var cursor = list
		while cursor != Nil do
			len += 1
			cursor = cursor.tail

		val arr = new Array[Instr](len)
		var i = 0
		for item <- list do
			arr(i) = item
			i += 1
		arr

	// Computes Collatz step count starting from n:
	// slot 0 = n, slot 1 = steps
	def collatzSteps(startN: Int): Int =
		val prog = buildProgram(
			Instr.Push(startN) ::
			Instr.Store(0) ::           // 1: n = startN
			Instr.Push(0) ::
			Instr.Store(1) ::           // 3: steps = 0
			// loop (index 4): while n > 1
			Instr.Load(0) ::            // 4
			Instr.Push(1) ::            // 5
			Instr.Gt ::                 // 6: n > 1
			Instr.JumpIfFalse(29) ::    // 7: exit to 29
			// steps = steps + 1
			Instr.Load(1) ::            // 8
			Instr.Push(1) ::            // 9
			Instr.Add ::                // 10
			Instr.Store(1) ::           // 11
			// if n % 2 == 0
			Instr.Load(0) ::            // 12
			Instr.Push(2) ::            // 13
			Instr.Mod ::                // 14
			Instr.Push(0) ::            // 15
			Instr.Eq ::                 // 16
			Instr.JumpIfFalse(23) ::    // 17: odd branch at 23
			// even branch: n = n / 2
			Instr.Load(0) ::            // 18
			Instr.Push(2) ::            // 19
			Instr.Div ::                // 20
			Instr.Store(0) ::           // 21
			Instr.Jump(4) ::            // 22
			// odd branch (index 23): n = 3 * n + 1
			Instr.Load(0) ::            // 23
			Instr.Push(3) ::            // 24
			Instr.Mul ::                // 25
			Instr.Push(1) ::            // 26
			Instr.Add ::                // 27
			Instr.Store(0) ::           // 28
			Instr.Jump(4) ::            // 29 -> wait, exit is 30! Let's fix jump target:
			Nil
		)
		// Rebuild with exact exit index 30:
		val fixedProg = buildProgram(
			Instr.Push(startN) ::       // 0
			Instr.Store(0) ::           // 1
			Instr.Push(0) ::            // 2
			Instr.Store(1) ::           // 3
			Instr.Load(0) ::            // 4 (loop header)
			Instr.Push(1) ::            // 5
			Instr.Gt ::                 // 6
			Instr.JumpIfFalse(30) ::    // 7 -> jumps to Load(1) at 30
			Instr.Load(1) ::            // 8
			Instr.Push(1) ::            // 9
			Instr.Add ::                // 10
			Instr.Store(1) ::           // 11
			Instr.Load(0) ::            // 12
			Instr.Push(2) ::            // 13
			Instr.Mod ::                // 14
			Instr.Push(0) ::            // 15
			Instr.Eq ::                 // 16
			Instr.JumpIfFalse(23) ::    // 17 -> jumps to odd branch at 23
			Instr.Load(0) ::            // 18
			Instr.Push(2) ::            // 19
			Instr.Div ::                // 20
			Instr.Store(0) ::           // 21
			Instr.Jump(4) ::            // 22
			Instr.Load(0) ::            // 23 (odd branch)
			Instr.Push(3) ::            // 24
			Instr.Mul ::                // 25
			Instr.Push(1) ::            // 26
			Instr.Add ::                // 27
			Instr.Store(0) ::           // 28
			Instr.Jump(4) ::            // 29
			Instr.Load(1) ::            // 30 (exit)
			Instr.Halt ::               // 31
			Nil
		)
		val vm = MiniVM(fixedProg, 2)
		vm.run()

@main def runMiniVM(): Unit =
	val inputs: List[Int] = 6 :: 19 :: 27 :: Nil
	for n <- inputs do
		val steps = Programs.collatzSteps(n)
		println(s"Collatz($n) steps: $steps")
