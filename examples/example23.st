enum Opt[T]:
	case None
	case Some(value: T)

class PairBox[A, B](val first: A, val second: B):
	def swap: PairBox[B, A] =
		PairBox(second, first)

	def mapSecond[C](fn: B => C): PairBox[A, C] =
		PairBox(first, fn(second))

object GenOps:
	def mapOpt[A, B](opt: Opt[A], fn: A => B): Opt[B] =
		opt match
			case Opt.None    => Opt.None
			case Opt.Some(v) => Opt.Some(fn(v))

	def flatMapOpt[A, B](opt: Opt[A], fn: A => Opt[B]): Opt[B] =
		opt match
			case Opt.None    => Opt.None
			case Opt.Some(v) => fn(v)

	def getOrElse[T](opt: Opt[T], fallback: T): T =
		opt match
			case Opt.None    => fallback
			case Opt.Some(v) => v

	def foldList[A, B](xs: List[A], init: B, fn: (B, A) => B): B =
		var acc = init
		for item <- xs do
			acc = fn(acc, item)
		acc

	// Mutable upvalue cell holding generic `T`
	def makeExchanger[T](initial: T): T => T =
		var prev: T = initial
		next =>
			val old = prev
			prev = next
			old

@main def runGenerics(): Unit =
	def safeDiv(a: Int, b: Int): Opt[Int] =
		if b == 0 then Opt.None else Opt.Some(a / b)

	val r1 = GenOps.flatMapOpt(
		safeDiv(100, 4),
		(x: Int) => GenOps.mapOpt(safeDiv(x, 2), (y: Int) => y + 3)
	)
	val r2 = GenOps.flatMapOpt(safeDiv(100, 0), (x: Int) => Opt.Some(x + 99))

	val p = PairBox[String, Int]("pts", 12)
		.mapSecond(n => n * 3 + 4)
		.swap

	val folded = GenOps.foldList(
		10 :: 20 :: 30 :: Nil,
		"v",
		(acc: String, n: Int) => s"$acc/$n"
	)

	val intEx = GenOps.makeExchanger(1)
	val i1 = intEx(2)
	val i2 = intEx(9)

	val strEx = GenOps.makeExchanger("a")
	val s1 = strEx("b")
	val s2 = strEx("c")

	println(s"Opt results: ${GenOps.getOrElse(r1, -1)}, ${GenOps.getOrElse(r2, -1)}")
	println(s"Pair swap: ${p.first}:${p.second} | fold: $folded")
	println(s"Generic closures: $i1, $i2 | $s1, $s2")
