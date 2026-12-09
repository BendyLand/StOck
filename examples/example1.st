class Vec2(val x: Double, val y: Double):
	def lengthSquared: Double =
		x * x + y * y

	def length: Double =
		Math.sqrt(lengthSquared)

	def add(other: Vec2): Vec2 =
		Vec2(x + other.x, y + other.y)

	def scale(factor: Double): Vec2 =
		Vec2(x * factor, y * factor)

object Vec2:
	val zero: Vec2 = Vec2(0.0, 0.0)
	val unitX: Vec2 = Vec2(1.0, 0.0)
	val unitY: Vec2 = Vec2(0.0, 1.0)

	def distance(a: Vec2, b: Vec2): Double =
		val dx = a.x - b.x
		val dy = a.y - b.y
		Math.sqrt(dx * dx + dy * dy)

class BoundingBox(val min: Vec2, val max: Vec2):
	def width: Double = max.x - min.x
	def height: Double = max.y - min.y

	def contains(point: Vec2): Boolean =
		val insideX = point.x >= min.x && point.x <= max.x
		val insideY = point.y >= min.y && point.y <= max.y
		insideX && insideY

class Transform(var position: Vec2, var scaleFactor: Double):
	private var dirty: Boolean = true
	private var cachedBounds: BoundingBox = computeBounds()

	private def computeBounds(): BoundingBox =
		val halfSize = Vec2(0.5 * scaleFactor, 0.5 * scaleFactor)
		val minCorner = Vec2(position.x - halfSize.x, position.y - halfSize.y)
		val maxCorner = Vec2(position.x + halfSize.x, position.y + halfSize.y)
		BoundingBox(minCorner, maxCorner)

	def moveBy(delta: Vec2): Unit =
		position = position.add(delta)
		dirty = true

	def resize(newScale: Double): Unit =
		scaleFactor = newScale
		dirty = true

	def bounds(): BoundingBox =
		if dirty then
			cachedBounds = computeBounds()
			dirty = false
		cachedBounds

@main def runGeometry(): Unit =
	val start = Vec2(2.0, 3.0)
	val transform = Transform(start, 4.0)

	println(s"Initial width: ${transform.bounds().width}")

	transform.moveBy(Vec2.unitX)
	transform.resize(6.0)

	val testPoint = Vec2(4.0, 4.0)
	val isInside = transform.bounds().contains(testPoint)
	println(s"Contains (4, 4): $isInside")
