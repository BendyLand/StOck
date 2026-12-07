package left

import core "../core"
import core.{Point, Shape, Labeled}

case class Tag(name: String) extends Labeled:
	def label: String = s"left:$name"

def origin(): Point = Point(0, 0)

def makeSegment(dx: Int, dy: Int): Shape = Shape.Segment(origin(), Point(dx, dy))

def enroll(name: String): Int = core.Registry.register(s"L-$name")

def bootSeen(): Int = core.Registry.bootId
