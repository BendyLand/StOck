package geom

type Scalar = Int
type PointFn = Vec2i => Vec2i

enum Axis:
	case Horizontal, Vertical

class Vec2i(val x: Scalar, val y: Scalar)

object Ops:
	val origin: Vec2i = Vec2i(0, 0)

	def step(p: Vec2i, axis: Axis, delta: Scalar): Vec2i =
		axis match
			case Axis.Horizontal => Vec2i(p.x + delta, p.y)
			case Axis.Vertical   => Vec2i(p.x, p.y + delta)

	def applyTwice(p: Vec2i, fn: PointFn): Vec2i =
		fn(fn(p))
