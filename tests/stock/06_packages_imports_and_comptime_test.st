import std.test.*
import mp "fixtures/mathpkg"
import fixtures.mathpkg.{Vec2i, Axis, VecTransform}
import fixtures.mathpkg.Ops.{Origin as ZeroVec, move, scaledStep, twice}

val precomputedSquares: List[Int] = comptime:
	var acc: List[Int] = Nil
	for i <- 1 to 6 do
		acc = (i * i) :: acc
	acc.reverse

val comptimeLookup: Map[String, Int] = comptime:
	Map(("alpha", 10), ("beta", 20), ("gamma", 30))

val comptimePrimeSet: Set[Int] = comptime:
	Set(2, 3, 5, 7, 11, 13)

val comptimeHeader: Bytes = comptime:
	Bytes.fromHex("CAFEBABE").unwrap

val comptimeSemverRe: Regex = comptime:
	Regex.compile("^([0-9]+)\\.([0-9]+)\\.([0-9]+)$").unwrap

@test("multi-file package imports: aliases, selective & renamed symbols, and private encapsulation")
def testPackageImports(): Unit =
	val start = ZeroVec
	assertEq(start, Vec2i(0, 0))
	assertEq(mp.Ops.UnitX.add(mp.Ops.UnitY), Vec2i(1, 1))

	val p1 = move(start, Axis.Horizontal, 4)
	val drift: VecTransform = v => move(v.add(Vec2i(1, 0)), Axis.Vertical, -3)
	val p2 = twice(p1, drift)
	assertEq(p2, Vec2i(6, -6))
	assertEq(p2.manhattan, 12)

	// `scaledStep` uses `private val internalScale = 3` inside `fixtures/mathpkg/ops.st`
	val p3 = scaledStep(Vec2i(1, 2), 2, -1)
	assertEq(p3, Vec2i(7, -1))

@test("local bindings cleanly shadow imported package members within block scope")
def testImportShadowing(): Unit =
	val localDist =
		val ZeroVec = Vec2i(9, -4)
		ZeroVec.manhattan
	assertEq(localDist, 13)
	assertEq(ZeroVec.manhattan, 0)

@test("comptime precomputes Lists, Maps, Sets, Bytes, Regexes, Paths, and ISO-8601 DateTimes")
def testComptimeEvaluation(): Unit =
	assertEq(precomputedSquares, List(1, 4, 9, 16, 25, 36))
	assertEq(comptimeLookup.get("beta"), Some(20))
	assertTrue(comptimePrimeSet.contains(11))
	assertFalse(comptimePrimeSet.contains(9))
	assertEq(comptimeHeader.toHex, "cafebabe")

	val m = assertSome(comptimeSemverRe.findFirst("2.14.9"))
	assertEq(m.groups, List("2", "14", "9"))

	val normPath = comptime Path.clean("/srv/app/../logs//2026/./access.log")
	assertEq(normPath, "/srv/logs/2026/access.log")

	val dt = comptime DateTime.parseIso8601("2026-12-06T16:00:00Z").unwrap
	assertEq(dt.year, 2026)
	assertEq(dt.month, 12)
	assertEq(dt.day, 6)
