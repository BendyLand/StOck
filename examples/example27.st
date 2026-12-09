trait Shape:
	def areaTimes100: Int
	def isLarge: Boolean =
		areaTimes100 >= 2500

trait Tagged:
	def tag: String

class Rect(val w: Int, val h: Int) extends Shape, Tagged:
	def areaTimes100: Int = w * h * 100
	def tag: String = s"rect:${w}x$h"

class DiskApprox(val r: Int) extends Shape, Tagged:
	def areaTimes100: Int = 314 * r * r
	def tag: String = s"disk:$r"

enum Priority:
	case Low
	case Medium(boost: Int)
	case Critical(multiplier: Int)

	def score(base: Int): Int =
		this match
			case Priority.Low         => base
			case Priority.Medium(b)   => base + b
			case Priority.Critical(m) => base * m

object CallDefaults:
	var defaultRuns: Int = 0

	private def defaultBase(): Int =
		defaultRuns += 1
		10

	def formatScore(label: String, base: Int = defaultBase(), scale: Int = 2, bonus: Int = 0): String =
		s"$label=${base * scale + bonus}"

object Pipe:
	def map(xs: List[Int], fn: Int => Int): List[Int] =
		var acc: List[Int] = Nil
		for x <- xs do
			acc = fn(x) :: acc
		acc.reverse

	def filter(xs: List[Int], pred: Int => Boolean): List[Int] =
		var acc: List[Int] = Nil
		for x <- xs do
			if pred(x) then
				acc = x :: acc
		acc.reverse

	def fold(xs: List[Int], init: Int, op: (Int, Int) => Int): Int =
		var acc = init
		for x <- xs do
			acc = op(acc, x)
		acc

@main def runTraitsDefaultsAndPlaceholders(): Unit =
	val shapes: List[Shape] = Rect(6, 5) :: DiskApprox(2) :: Rect(3, 4) :: Nil
	var totalArea = 0
	var largeCount = 0
	for s <- shapes do
		totalArea += s.areaTimes100
		if s.isLarge then
			largeCount += 1

	val taggedItem: Tagged = DiskApprox(3)

	val prioSum =
		Priority.Low.score(10) +
		Priority.Medium(7).score(10) +
		Priority.Critical(4).score(10)

	val c1 = CallDefaults.formatScore("a")
	val c2 = CallDefaults.formatScore("b", 15)
	val c3 = CallDefaults.formatScore("c", bonus = 5, scale = 3)

	val nums = 1 :: 2 :: 3 :: 4 :: 5 :: Nil
	val filteredSum = Pipe.fold(Pipe.filter(Pipe.map(nums, _ * 3), _ > 6), 0, _ + _)
	// (((20 - 1) - 2) - 3) = 14
	val leftSub = Pipe.fold(1 :: 2 :: 3 :: Nil, 20, _ - _)

	println(s"Traits: area=$totalArea, large=$largeCount, tag=${taggedItem.tag}")
	println(s"Enum methods: $prioSum")
	println(s"Defaults: $c1, $c2, $c3 | defaultRuns=${CallDefaults.defaultRuns}")
	println(s"Placeholders: sum=$filteredSum, sub=$leftSub")
