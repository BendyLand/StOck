package right

import core "../core"
import core.{Point, Shape, Labeled}

def describe(s: Shape): String =
	s match
		case Shape.Dot(Point(x, y))                => s"dot($x,$y)"
		case Shape.Segment(Point(a, b), Point(c, d)) => s"seg($a,$b->$c,$d)"

def shift(p: Point, by: Point): Point = p.plus(by)

def loud(l: Labeled): String = l.shout

def enroll(name: String): Int = core.Registry.register(s"R-$name")

def bootSeen(): Int = core.Registry.bootId
