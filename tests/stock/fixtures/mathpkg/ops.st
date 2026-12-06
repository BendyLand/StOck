package mathpkg

private val internalScale: Int = 3

object Ops:
	val Origin: Vec2i = Vec2i(0, 0)
	val UnitX: Vec2i = Vec2i(1, 0)
	val UnitY: Vec2i = Vec2i(0, 1)

	def move(v: Vec2i, axis: Axis, delta: CoordScalar): Vec2i =
		axis match
			case Axis.Horizontal => Vec2i(v.x + delta, v.y)
			case Axis.Vertical   => Vec2i(v.x, v.y + delta)

	def scaledStep(v: Vec2i, dx: Int, dy: Int): Vec2i =
		Vec2i(v.x + dx * internalScale, v.y + dy * internalScale)

	def twice(v: Vec2i, fn: VecTransform): Vec2i =
		fn(fn(v))
