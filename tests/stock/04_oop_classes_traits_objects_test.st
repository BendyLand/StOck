import std.test.*

case class Point(x: Int, y: Int):
	def add(other: Point): Point = Point(x + other.x, y + other.y)
	def sub(other: Point): Point = Point(x - other.x, y - other.y)
	def normSq: Int = x * x + y * y

class RingGrid(val width: Int, val height: Int):
	private val cells: Array[Int] = new Array[Int](width * height)

	def this(side: Int) =
		this(side, side)

	def apply(x: Int, y: Int): Int =
		cells(y * width + x)

	def update(x: Int, y: Int, v: Int): Unit =
		cells(y * width + x) = v

	override def toString(): String =
		s"RingGrid(${width}x${height})"

trait Describable:
	def label: String
	def summary: String = s"[$label]"

trait Scalable[T]:
	val minFactor: Int = 1
	def scale(factor: Int): T

class Box(val name: String, val w: Int, val h: Int) extends Describable with Scalable[Box]:
	def label: String = s"$name:${w}x$h"

	def scale(factor: Int): Box =
		val f = if factor < minFactor then minFactor else factor
		Box(name, w * f, h * f)

class Node(val id: Int):
	var next: Node = this

@test("classes: primary & auxiliary constructors, private fields, apply/update sugar, toString")
def testClassFeatures(): Unit =
	val g = RingGrid(3)
	assertEq(g.width, 3)
	assertEq(g.height, 3)
	assertEq(g.toString(), "RingGrid(3x3)")

	g(1, 2) = 77
	g(0, 0) = 19
	assertEq(g(1, 2), 77)
	assertEq(g(0, 0), 19)
	assertEq(g(2, 2), 0)

@test("case classes: structural equality, Map/Set hashing, copy overrides, and instance methods")
def testCaseClassesAndMethods(): Unit =
	val p1 = Point(3, 4)
	val p2 = Point(3, 4)
	val p3 = p1.copy(y = 10)

	assertEq(p1, p2)
	assertNe(p1, p3)
	assertEq(p3, Point(3, 10))
	assertEq(p1.add(Point(2, -1)), Point(5, 3))
	assertEq(p1.sub(Point(1, 1)).normSq, 13)

	val weights = Map((p1, "origin-3-4"), (p3, "shifted"))
	assertEq(weights.get(Point(3, 4)), Some("origin-3-4"))
	assertTrue(Set(p1, p3).contains(Point(3, 10)))

@test("traits: default methods, inherited trait fields, multiple mixins, and generic traits")
def testTraitsAndMixins(): Unit =
	val b = Box("panel", 4, 5)
	assertEq(b.label, "panel:4x5")
	assertEq(b.summary, "[panel:4x5]")

	val b2 = b.scale(3)
	assertEq(b2.summary, "[panel:12x15]")

	val clamped = b.scale(-5)
	assertEq(clamped.summary, "[panel:4x5]")

@test("cyclic object references traverse cleanly without leaking or breaking equality")
def testCyclicObjectGraph(): Unit =
	val n1 = Node(1)
	val n2 = Node(2)
	val n3 = Node(3)
	n1.next = n2
	n2.next = n3
	n3.next = n1

	var cur = n1
	var sum = 0
	for _ <- 1 to 7 do
		sum += cur.id
		cur = cur.next
	// 1 + 2 + 3 + 1 + 2 + 3 + 1 = 13
	assertEq(sum, 13)

object CompanionSuite:
	private var seedBase: Int = 100

	def nextSeed(): Int =
		seedBase += 5
		seedBase

	@test("object-scoped @test method accesses private singleton members")
	def testInsideObject(): Unit =
		assertEq(nextSeed(), 105)
		assertEq(nextSeed(), 110)
