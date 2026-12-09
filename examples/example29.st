package main

import geom.{Vec2i, Axis, PointFn}
import geom.Ops.*

type Metric = Vec2i => Int

@main def runImportsAndAliases(): Unit =
	val manhattan: Metric = p =>
		val ax = if p.x < 0 then -p.x else p.x
		val ay = if p.y < 0 then -p.y else p.y
		ax + ay

	val p1 = step(origin, Axis.Horizontal, 4)
	val drift: PointFn = v => step(Vec2i(v.x + 1, v.y), Axis.Vertical, -3)
	val p2 = applyTwice(p1, drift)

	// Local `origin` shadows wildcard-imported `geom.Ops.origin` inside block only
	val shadowedDist =
		val origin = Vec2i(10, 2)
		manhattan(origin)

	val globalOriginDist = manhattan(origin)

	println(s"p2: (${p2.x}, ${p2.y}) | dist: ${manhattan(p2)}")
	println(s"shadowed: $shadowedDist | globalOrigin: $globalOriginDist")
