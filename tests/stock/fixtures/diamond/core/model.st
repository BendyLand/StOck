package core

// Shared base package imported by both `left` and `right` (diamond: app -> left/right -> core).

var initRuns: Int = 0

case class Point(x: Int, y: Int):
	def plus(o: Point): Point = Point(x + o.x, y + o.y)

enum Shape:
	case Dot(at: Point)
	case Segment(from: Point, to: Point)

	def anchor: Point =
		this match
			case Shape.Dot(p)        => p
			case Shape.Segment(a, _) => a

trait Labeled:
	def label: String
	def shout: String = label.toUpperCase

object Registry:
	val bootId: Int =
		initRuns = initRuns + 1
		initRuns * 100
	var entries: List[String] = Nil

	def register(name: String): Int =
		entries = name :: entries
		entries.length
