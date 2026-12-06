package mathpkg

type CoordScalar = Int
type VecTransform = Vec2i => Vec2i

enum Axis:
	case Horizontal
	case Vertical

case class Vec2i(x: CoordScalar, y: CoordScalar):
	def add(other: Vec2i): Vec2i =
		Vec2i(x + other.x, y + other.y)

	def manhattan: Int =
		val ax = if x < 0 then -x else x
		val ay = if y < 0 then -y else y
		ax + ay
