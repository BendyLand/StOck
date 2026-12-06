import std.test.*

case class TagKey(ns: String, id: Int)

@test("List and Array sequence combinators, sorting, grouping, and slicing")
def testSeqCombinators(): Unit =
	val xs = List(5, 2, 8, 2, 9, 1, 4)
	assertEq(xs.distinct, List(5, 2, 8, 9, 1, 4))
	assertEq(xs.sorted, List(1, 2, 2, 4, 5, 8, 9))
	assertEq(xs.sortWith((a, b) => a > b), List(9, 8, 5, 4, 2, 2, 1))
	assertEq(xs.sum, 31)
	assertEq(xs.minOpt, Some(1))
	assertEq(xs.maxOpt, Some(9))
	assertEq(List.empty.minOpt, None)

	assertEq(xs.takeWhile(_ < 8), List(5, 2))
	assertEq(xs.dropWhile(_ < 8), List(8, 2, 9, 1, 4))
	assertEq(xs.slice(1, 4), List(2, 8, 2))

	val (evens, odds) = List(1, 2, 3, 4, 5, 6).partition(_ % 2 == 0)
	assertEq(evens, List(2, 4, 6))
	assertEq(odds, List(1, 3, 5))

	val grouped = List("ant", "ape", "bat", "bee", "cat").groupBy(w => w.charAt(0))
	assertEq(grouped.get('a'), Some(List("ant", "ape")))
	assertEq(grouped.get('b'), Some(List("bat", "bee")))
	assertEq(grouped.get('c'), Some(List("cat")))

	val zipped = List("a", "b", "c").zipWithIndex
	assertEq(zipped, List(("a", 0), ("b", 1), ("c", 2)))

	val nested = List(List(1, 2), Nil, List(3, 4, 5))
	assertEq(nested.flatten, List(1, 2, 3, 4, 5))
	assertEq(List(1, 2, 3).mkString("[", ", ", "]"), "[1, 2, 3]")

	val arr = Array(10, 20, 30, 40)
	assertEq(arr.map(_ / 10), Array(1, 2, 3, 4))
	assertEq(arr.filter(_ >= 25), Array(30, 40))

@test("ArrayBuffer and Deque double-ended ring-buffer operations")
def testArrayBufferAndDeque(): Unit =
	val buf = ArrayBuffer(10, 20)
	buf.append(30)
	buf.prepend(5)
	buf.insert(2, 15)
	assertEq(buf.toList, List(5, 10, 15, 20, 30))
	assertEq(buf.removeAt(1), 10)
	assertEq(buf.pop(), Some(30))
	assertEq(buf.toList, List(5, 15, 20))

	val dq = Deque(2, 3)
	dq.pushFront(1)
	dq.pushBack(4)
	assertEq(dq.peekFront, 1)
	assertEq(dq.peekBack, 4)
	dq.rotate(1)
	assertEq(dq.toList, List(2, 3, 4, 1))
	assertEq(dq.popFront(), 2)
	assertEq(dq.popBack(), 1)
	assertEq(dq.toList, List(3, 4))

@test("PriorityQueue min-heap, max-heap, and custom comparator ordering")
def testPriorityQueue(): Unit =
	val minPq = PriorityQueue(40, 10, 30, 20)
	minPq.push(5)
	assertEq(minPq.peek, 5)
	assertEq(minPq.drainToList(), List(5, 10, 20, 30, 40))

	val maxPq = PriorityQueue.max
	maxPq.pushAll(List(4, 9, 1, 7))
	assertEq(maxPq.drainToList(), List(9, 7, 4, 1))

	val customPq = PriorityQueue.withComparator((a: String, b: String) => a.length - b.length)
	customPq.pushAll(List("elephant", "ox", "tiger", "cat"))
	assertEq(customPq.pop(), "ox")
	assertEq(customPq.pop(), "cat")

@test("Map, MutableMap, Set, and MutableSet with structural keys and set algebra")
def testMapsAndSets(): Unit =
	val m1 = Map((TagKey("ui", 1), "header"), (TagKey("ui", 2), "footer"))
	val m2 = m1.updated(TagKey("api", 1), "token").removed(TagKey("ui", 1))
	assertEq(m1.size, 2, "immutable Map must remain unchanged")
	assertEq(m2.size, 2)
	assertEq(m2.get(TagKey("api", 1)), Some("token"))
	assertEq(m2.get(TagKey("ui", 1)), None)

	val mm = MutableMap(("hits", 1))
	mm("hits") = mm("hits") + 4
	mm.put("misses", 2)
	assertEq(mm("hits"), 5)
	assertEq(mm.getOrElse("misses", 0), 2)
	assertEq(mm.remove("misses"), Some(2))
	assertFalse(mm.contains("misses"))

	val sA = Set(1, 2, 3, 4)
	val sB = Set(3, 4, 5, 6)
	assertEq(sA.union(sB), Set(1, 2, 3, 4, 5, 6))
	assertEq(sA.intersect(sB), Set(3, 4))
	assertEq(sA.diff(sB), Set(1, 2))
	assertTrue(Set(3, 4).subsetOf(sA))

	val ms = MutableSet("a", "b")
	ms.add("c")
	ms.remove("a")
	assertEq(ms.size, 2)
	assertTrue(ms.contains("b") && ms.contains("c"))

@test("Math constants, transcendentals, rounding, exact floorDiv/floorMod, and bit intrinsics")
def testMathModule(): Unit =
	assertApprox(Math.sin(Math.PI / 2.0), 1.0, 1e-12)
	assertApprox(Math.cos(0.0), 1.0, 1e-12)
	assertApprox(Math.hypot(3.0, 4.0), 5.0, 1e-12)
	assertApprox(Math.cbrt(27.0), 3.0, 1e-12)
	assertApprox(Math.log2(1024.0), 10.0, 1e-12)
	assertApprox(Math.log10(1000.0), 3.0, 1e-12)

	assertEq(Math.clamp(15, 0, 10), 10)
	assertEq(Math.clamp(-3, 0, 10), 0)
	assertEq(Math.floorDiv(-7, 3), -3)
	assertEq(Math.floorMod(-7, 3), 2)
	assertEq(Math.gcd(48, 18), 6)
	assertEq(Math.lcm(12, 18), 36)

	assertEq(Math.bitCount(0b1011_0110), 5)
	assertEq(Math.trailingZeros(16), 4)
	assertEq(Math.highestOneBit(19), 16)
	assertEq(Math.lowestOneBit(20), 4)
	assertEq(Math.nextPowerOfTwo(19), 32)

	assertTrue(Math.isNaN(Math.NaN))
	assertTrue(Math.isInfinite(Math.PositiveInfinity))
	assertTrue(Math.isFinite(42.5))
