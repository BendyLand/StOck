import std.test.*
import core "fixtures/diamond/core"
import left "fixtures/diamond/left"
import right "fixtures/diamond/right"
import core.{Point, Shape}

// Diamond package graph: this suite -> {left, right} -> core, and this suite -> core directly.
// `left` and `right` import core as "../core", this file imports it as "fixtures/diamond/core";
// all three spellings must resolve to ONE compiled, ONE initialized package.

@test("diamond imports share one initialization of the common package")
def testDiamondSingleInitialization(): Unit =
	assertEq(core.initRuns, 1, "core's object initializer must run exactly once")
	assertEq(left.bootSeen(), 100)
	assertEq(right.bootSeen(), 100)
	assertEq(core.Registry.bootId, 100)

@test("diamond imports share mutable object state across both paths")
def testDiamondSharedState(): Unit =
	val before = core.Registry.entries.length
	val afterLeft = left.enroll("alpha")
	val afterRight = right.enroll("beta")
	assertEq(afterLeft, before + 1)
	assertEq(afterRight, before + 2)
	assertEq(core.Registry.entries.take(2), List("R-beta", "L-alpha"))

@test("types from the common package keep one identity across both import paths")
def testDiamondTypeIdentity(): Unit =
	// Value built by `left`, consumed by `right` with nested case-class patterns
	val seg = left.makeSegment(3, 4)
	assertEq(right.describe(seg), "seg(0,0->3,4)")
	assertEq(right.describe(Shape.Dot(Point(7, 8))), "dot(7,8)")

	// Structural equality / hashing between values created through different paths
	val viaLeft = left.origin()
	val viaRight = right.shift(viaLeft, core.Point(2, 2))
	assertEq(viaRight, Point(2, 2))
	assertEq(seg.anchor, viaLeft)
	assertEq(Set(viaLeft, Point(0, 0), core.Point(0, 0)).size, 1)

	// A case class from `left` satisfies a trait declared in `core`, accepted by `right`
	assertEq(right.loud(left.Tag("x")), "LEFT:X")

	// Runtime type tests see the same class regardless of which package constructed it
	val anyShape: Any = left.makeSegment(1, 1)
	val kind = anyShape match
		case _: Shape => "shape"
		case _        => "other"
	assertEq(kind, "shape")
