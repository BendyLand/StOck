import std.test.*
import std.fs.{Fs, Path}
import std.collections.{ArrayBuffer, Deque, MutableSet, MutableMap, PriorityQueue}
import std.iter.{Iterator, View}
import std.ordering.Ordering

// ============================================================================
// Helper declarations for Section 1 tests
// ============================================================================

// Custom monadic container for generalized `for ... yield` / `for ... do`
case class Tracked[T](value: T, steps: List[String]):
	def map[U](f: T => U): Tracked[U] =
		Tracked(f(value), steps ++ List("map"))

	def flatMap[U](f: T => Tracked[U]): Tracked[U] =
		val next = f(value)
		Tracked(next.value, steps ++ List("flatMap") ++ next.steps)

	def foreach(f: T => Unit): Unit =
		f(value)

// Trait & bounded types
trait Measurable:
	def measure(): Int

case class Stick(lenCm: Int) extends Measurable:
	def measure(): Int = lenCm

case class Crate(w: Int, h: Int) extends Measurable:
	def measure(): Int = w * h

class PairBox[T <: Measurable](val first: T, val second: T):
	def totalMeasure(): Int = first.measure() + second.measure()

def maxMeasured[T <: Measurable](a: T, b: T): T =
	if a.measure() >= b.measure() then a else b

def clampOrdered[T : Ordering](x: T, lo: T, hi: T): T =
	if x < lo then lo
	else if x > hi then hi
	else x

def tripleAdd[T <: Numeric](a: T, b: T, c: T): T =
	a + b + c

// Extension methods (brace, colon, generic, bounded, and symbolic operators)
extension (s: String):
	def shout: String = s.toUpperCase ++ "!"
	def wrapWith(left: String, right: String): String = left ++ s ++ right

extension [T](xs: List[T]) {
	def secondOpt: Option[T] =
		if xs.length >= 2 then Some(xs(1)) else None

	def <+>(ys: List[T]): List[T] = xs ++ ys
}

extension [T <: Measurable](item: T) def measureTag: String =
	s"m=${item.measure()}"

// Custom operators and same-line alphanumeric infix methods
case class Vec2(x: Int, y: Int):
	def +(other: Vec2): Vec2 = Vec2(x + other.x, y + other.y)
	def -(other: Vec2): Vec2 = Vec2(x - other.x, y - other.y)
	def *(scale: Int): Vec2 = Vec2(x * scale, y * scale)
	def dot(other: Vec2): Int = x * other.x + y * other.y
	def ~>(other: Vec2): (Vec2, Vec2) = (this, other)
	def <->(other: Vec2): Int = (x - other.x).abs + (y - other.y).abs

// Custom natural ordering via `compareTo`
case class SemVer(major: Int, minor: Int, patch: Int):
	def compareTo(other: SemVer): Int =
		if major != other.major then major - other.major
		else if minor != other.minor then minor - other.minor
		else patch - other.patch

// Non-case class with custom structural `equals` & `hashCode` (ignoring `note`)
class CaseInsensitiveId(val raw: String, val note: String):
	def norm(): String = raw.trim.toLowerCase

	def equals(other: CaseInsensitiveId): Boolean =
		this.norm() == other.norm()

	def hashCode(): Int =
		this.norm().length * 31 + (if this.norm().isEmpty then 0 else this.norm().charAt(0).toInt)

case class TaskItem(name: String, priority: Int, effort: Int)

// Custom `unapply` pattern extractors (Boolean 0-arg, Option[T] 1-arg, Option[(A, B)] multi-arg)
object Even:
	def unapply(n: Int): Boolean = n % 2 == 0

object PositiveInt:
	def unapply(raw: String): Option[Int] =
		raw.toIntOpt.filter(n => n > 0)

object EmailAddr:
	def unapply(s: String): Option[(String, String)] =
		val parts = s.split("@")
		if parts.length == 2 && !parts(0).isEmpty && !parts(1).isEmpty then
			Some((parts(0), parts(1)))
		else
			None

// Custom user `Iterable` class supporting `.iterator`
class Countdown(val start: Int):
	def iterator(): Iterator[Int] =
		var cur = start
		Iterator.fromNext(() =>
			if cur > 0 then
				val out = cur
				cur = cur - 1
				Some(out)
			else
				None
		)

// ============================================================================
// 1. Error-Propagation (`?`) & Defer Unwinding
// ============================================================================

def parseStep(raw: String, log: ArrayBuffer[String], tag: String): Result[Int, String] =
	defer log.append(s"exit:$tag")
	raw.toIntOpt match
		case Some(n) =>
			if n >= 0 then Ok(n) else Err(s"negative:$n")
		case None => Err(s"nan:$raw")

def sumThreeParsed(a: String, b: String, c: String, log: ArrayBuffer[String]): Result[Int, String] =
	defer log.append("outer:done")
	val x = parseStep(a, log, "a")?
	defer log.append(s"after:a=$x")
	val y = parseStep(b, log, "b")?
	defer log.append(s"after:b=$y")
	val z = parseStep(c, log, "c")?
	Ok(x + y + z)

def lookupChain(m: Map[String, String], k1: String, log: ArrayBuffer[String]): Option[Int] =
	defer log.append("opt:outer")
	val nextKey = m.get(k1)?
	defer log.append(s"opt:mid=$nextKey")
	val numStr = m.get(nextKey)?
	val n = numStr.toIntOpt?
	Some(n * 2)

@test("postfix ? unwraps Ok/Some and unwinds active defers LIFO on Err/None early return")
def testTryOperatorAndDeferUnwinding(): Unit =
	val okLog = ArrayBuffer[String]()
	val resOk = sumThreeParsed("10", "20", "5", okLog)
	assertEq(resOk, Ok(35))
	assertEq(
		okLog.toList,
		List("exit:a", "exit:b", "exit:c", "after:b=20", "after:a=10", "outer:done")
	)

	val errLog = ArrayBuffer[String]()
	val resErr = sumThreeParsed("10", "-4", "99", errLog)
	assertEq(resErr, Err("negative:-4"))
	// Must NOT evaluate `c`, and must run `after:a=10` then `outer:done` in LIFO order!
	assertEq(
		errLog.toList,
		List("exit:a", "exit:b", "after:a=10", "outer:done")
	)

	val m = Map("start" -> "target", "target" -> "21", "bad" -> "notnum")
	val optLog1 = ArrayBuffer[String]()
	assertEq(lookupChain(m, "start", optLog1), Some(42))
	assertEq(optLog1.toList, List("opt:mid=target", "opt:outer"))

	val optLog2 = ArrayBuffer[String]()
	assertEq(lookupChain(m, "missing", optLog2), None)
	assertEq(optLog2.toList, List("opt:outer"))

	val optLog3 = ArrayBuffer[String]()
	val mBad = Map("start" -> "bad", "bad" -> "nope")
	assertEq(lookupChain(mBad, "start", optLog3), None)
	assertEq(optLog3.toList, List("opt:mid=bad", "opt:outer"))

	// `?` inside a lambda expression returns from the lambda, not the enclosing function
	val parsePair: String => Option[(Int, Int)] = (raw: String) =>
		val parts = raw.split(":")
		if parts.length != 2 then None
		else
			val a = parts(0).toIntOpt?
			val b = parts(1).toIntOpt?
			Some((a, b))
	assertEq(parsePair("12:34"), Some((12, 34)))
	assertEq(parsePair("12:xx"), None)

// ============================================================================
// 2. Generalized Monadic `for ... yield` and `for ... do`
// ============================================================================

@test("monadic for-comprehensions work across Option, Result, lazy Iterator, and custom map/flatMap types")
def testGeneralizedMonadicFor(): Unit =
	// Option monadic `for ... yield` with `val` binding and `if` guard
	val optHit = for
		a <- Some(6)
		b <- Some(7)
		prod = a * b
		if prod > 20
	yield prod + 1
	assertEq(optHit, Some(43))

	val optGuardFiltered = for
		a <- Some(2)
		b <- Some(3)
		if a * b > 20
	yield a * b
	assertEq(optGuardFiltered, None)

	var sideCalls = 0
	val blowUpOpt = () =>
		sideCalls = sideCalls + 1
		Some(99)
	val emptyOpt: Option[Int] = None
	val optShortCircuit = for
		a <- emptyOpt
		b <- blowUpOpt()
	yield a + b
	assertEq(optShortCircuit, None)
	assertEq(sideCalls, 0)

	// Result monadic `for ... yield` and `for ... do`
	val parsePos = (s: String) =>
		s.toIntOpt match
			case Some(n) => if n > 0 then Ok(n) else Err("non-positive")
			case None => Err("not-int")

	val resOk = for
		x <- parsePos("12")
		y <- parsePos("8")
		sum = x + y
	yield s"sum=$sum"
	assertEq(resOk, Ok("sum=20"))

	val resErr = for
		x <- parsePos("12")
		y <- parsePos("-3")
		z <- parsePos("100")
	yield x + y + z
	assertEq(resErr, Err("non-positive"))

	var observedRes = 0
	for
		x <- Ok(4)
		y <- Ok(9)
	do
		observedRes = x * y
	assertEq(observedRes, 36)

	// Lazy Iterator `for ... yield` over an INFINITE source (`Iterator.from(1)`)
	var generated = 0
	val lazySquares = for
		n <- Iterator.from(1).tapEach(_ => generated = generated + 1)
		if n % 2 == 0
		sq = n * n
	yield s"$n->$sq"
	// Must be 100% lazy before `.take(3).toList`!
	assertEq(generated, 0)
	assertEq(lazySquares.take(3).toList, List("2->4", "4->16", "6->36"))
	assertEq(generated, 6)

	// Custom user monad (`Tracked[T]` with `map` & `flatMap`)
	val tracked = for
		x <- Tracked(10, List("initX"))
		y <- Tracked(5, List("initY"))
	yield x * y
	assertEq(tracked.value, 50)
	assertEq(tracked.steps, List("initX", "flatMap", "initY", "map"))

// ============================================================================
// 3. Extension Methods, `->`, `++`, `|>`, `**`, Custom & Infix Operators
// ============================================================================

def doubleVal(n: Int): Int = n * 2
def wrapBracket[T](x: T): List[T] = List(x)

@test("extension methods, -> tuple pairs, ++ concat, |> pipe, ** power, and custom infix operators")
def testExtensionsAndOperators(): Unit =
	// Extension methods
	assertEq("stock".shout, "STOCK!")
	assertEq("core".wrapWith("[", "]"), "[core]")
	assertEq(List(10, 20, 30).secondOpt, Some(20))
	val emptyInts: List[Int] = Nil
	assertEq(emptyInts.secondOpt, None)
	assertEq(List(1, 2) <+> List(3, 4), List(1, 2, 3, 4))
	assertEq(Stick(15).measureTag, "m=15")
	assertEq(Crate(3, 4).measureTag, "m=12")

	// `->` tuple builder & clean Map literal construction
	val pair = "port" -> 8080
	assertEq(pair, ("port", 8080))
	val cfg = Map("host" -> "localhost", "mode" -> "prod")
	assertEq(cfg.get("host"), Some("localhost"))
	assertEq(cfg.get("mode"), Some("prod"))

	// `++` universal concatenation across String, List, Array, Set, Map, Bytes
	assertEq("hel" ++ "lo", "hello")
	assertEq(List(1, 2) ++ List(3, 4), List(1, 2, 3, 4))
	assertEq((Array(10, 20) ++ Array(30)).toList, List(10, 20, 30))
	assertEq(Set(1, 2) ++ Set(2, 3), Set(1, 2, 3))
	val mergedMap = Map("a" -> 1, "b" -> 2) ++ Map("b" -> 99, "c" -> 3)
	assertEq(mergedMap.get("a"), Some(1))
	assertEq(mergedMap.get("b"), Some(99))
	assertEq(mergedMap.get("c"), Some(3))
	val bConcat = Bytes.fromUtf8("ab") ++ Bytes.fromUtf8("cd")
	assertEq(bConcat.toUtf8, "abcd")

	// `**` power operator (right-associative: 2 ** 3 ** 2 == 2 ** 9 == 512)
	assertEq(2 ** 10, 1024)
	assertEq(2 ** 3 ** 2, 512)
	assertEq(9.0 ** 0.5, 3.0)

	// `|>` pipe operator with lambdas, top-level functions, and generic functions
	val piped = 5
		|> doubleVal
		|> (n => n + 3)
		|> wrapBracket
	assertEq(piped, List(13))

	// Custom symbolic operators & same-line alphanumeric infix calls
	val v1 = Vec2(3, 4)
	val v2 = Vec2(1, -2)
	assertEq(v1 + v2, Vec2(4, 2))
	assertEq(v1 - v2, Vec2(2, 6))
	assertEq(v1 * 3, Vec2(9, 12))
	assertEq(v1 dot v2, -5)
	assertEq(v1 ~> v2, (Vec2(3, 4), Vec2(1, -2)))
	assertEq(v1 <-> v2, 8)

// ============================================================================
// 4. Lazy `Iterator[T]` / `View[T]` & Streaming `Fs.lines` / `Fs.walkDirIter`
// ============================================================================

@test("lazy Iterator and View sources, combinators, consumers, and streaming Fs iterators")
def testLazyIteratorsAndStreamingFs(): Unit =
	// O(1) lazy pipeline over huge range without allocating intermediate lists
	var mapHits = 0
	val top3 = Iterator.range(1, 1_000_000_000)
		.map(x =>
			mapHits = mapHits + 1
			x * x
		)
		.filter(sq => sq % 2 == 1)
		.drop(1)
		.take(3)
		.toList
	assertEq(top3, List(9, 25, 49))
	// Only needed to inspect 1..7 (7 elements), never 1,000,000,000!
	assertEq(mapHits, 7)

	// Factory constructors: rangeInclusive, iterate, continually, fill, unfold, empty, of
	assertEq(Iterator.rangeInclusive(3, 6).toList, List(3, 4, 5, 6))
	assertEq(Iterator.iterate(1, x => x * 2).take(5).toList, List(1, 2, 4, 8, 16))
	assertEq(Iterator.continually(() => "x").take(3).mkString("-"), "x-x-x")
	assertEq(Iterator.fill(4)("hi").toList, List("hi", "hi", "hi", "hi"))
	val fibs = Iterator.unfold((0, 1))(st =>
		val (a, b) = st
		if a > 25 then None else Some((a, (b, a + b)))
	).toList
	assertEq(fibs, List(0, 1, 1, 2, 3, 5, 8, 13, 21))
	assertEq(Iterator.empty[Int]().hasNext, false)
	assertEq(Iterator.of(7, 8, 9).sum, 24)

	// Combinators: flatMap, filterNot, takeWhile, dropWhile, zip, zipWithIndex, distinct, ++
	val flat = List(1, 2, 3).iterator
		.flatMap(n => Iterator.rangeInclusive(1, n))
		.toList
	assertEq(flat, List(1, 1, 2, 1, 2, 3))

	assertEq(
		Iterator.range(1, 8).filterNot(n => n % 2 == 0).toList,
		List(1, 3, 5, 7)
	)
	assertEq(
		List(2, 4, 6, 7, 8, 10).view.takeWhile(n => n % 2 == 0).toList,
		List(2, 4, 6)
	)
	assertEq(
		List(2, 4, 7, 8, 10).view.dropWhile(n => n < 7).toList,
		List(7, 8, 10)
	)
	assertEq(
		List("a", "b", "c").iterator.zip(Iterator.from(10)).toList,
		List(("a", 10), ("b", 11), ("c", 12))
	)
	assertEq(
		List("x", "y").iterator.zipWithIndex.toList,
		List(("x", 0), ("y", 1))
	)
	assertEq(
		List(3, 1, 3, 2, 1, 4, 2).iterator.distinct.toList,
		List(3, 1, 2, 4)
	)
	assertEq(
		(Iterator.of(1, 2) ++ Iterator.of(3, 4)).toList,
		List(1, 2, 3, 4)
	)

	// Terminal consumers: foldLeft, reduceOpt, count, minOpt, maxOpt, exists, forall, find, toSet, toMap
	assertEq(Iterator.rangeInclusive(1, 5).foldLeft(0)((acc, x) => acc + x), 15)
	assertEq(Iterator.rangeInclusive(1, 4).reduceOpt((a, b) => a * b), Some(24))
	assertEq(Iterator.empty[Int]().reduceOpt((a, b) => a + b), None)
	assertEq(Iterator.rangeInclusive(1, 10).count(x => x % 3 == 0), 3)
	assertEq(List(9, 2, 7, 4).iterator.minOpt, Some(2))
	assertEq(List(9, 2, 7, 4).iterator.maxOpt, Some(9))
	assertTrue(Iterator.from(1).exists(x => x == 12))
	assertFalse(Iterator.range(1, 6).forall(x => x < 4))
	assertEq(Iterator.from(10).find(x => x % 7 == 0), Some(14))
	assertEq(List(1, 2, 2, 3).iterator.toSet, Set(1, 2, 3))
	val builtMap = List("a" -> 1, "b" -> 2).iterator.toMap
	assertEq(builtMap.get("b"), Some(2))

	// Collection `.iterator` / `.view`, String `.linesIter` / `.charsIter`, Bytes `.iterator`, user `Iterable`
	val dq = Deque[Int]()
	dq.pushBack(10)
	dq.pushBack(20)
	assertEq(dq.iterator.toList, List(10, 20))

	val ms = MutableSet[Int]()
	ms.add(5)
	assertEq(ms.iterator.toList, List(5))

	val mm = MutableMap[String, Int]()
	mm.put("k", 99)
	assertEq(mm.iterator.toList, List(("k", 99)))

	assertEq("a\nb\nc".linesIter.toList, List("a", "b", "c"))
	assertEq("hi".charsIter.toList, List('h', 'i'))
	assertEq(Bytes.fromList(List(65, 66)).iterator.toList, List(65, 66))
	assertEq(Some(42).iterator.toList, List(42))
	val noneInt: Option[Int] = None
	assertEq(noneInt.iterator.toList, Nil)

	// Imperative `for x <- iter` pull loop with `continue` and `break` + custom `Countdown`
	val pulled = ArrayBuffer[Int]()
	for x <- Countdown(6).iterator() do
		if x == 5 then continue
		if x == 2 then break
		pulled.append(x)
	assertEq(pulled.toList, List(6, 4, 3))

	// Streaming `Fs.lines`, `File.lines`, and `Fs.walkDirIter`
	val tmpDir = assertOk(Fs.createTempDir("stock-sec1-iter-"))
	defer Fs.removeAll(tmpDir)

	val logPath = Path.join(tmpDir, "events.log")
	assertOk(Fs.writeString(logPath, "INFO boot\nWARN disk\nERROR timeout\nINFO ok\nERROR crash\n"))

	// Early `.find(...)` stops reading & closes underlying file cleanly
	val firstErr = assertOk(Fs.lines(logPath)).find(line => line.startsWith("ERROR"))
	assertEq(firstErr, Some("ERROR timeout"))

	val f = assertOk(Fs.openRead(logPath))
	defer f.close()
	val errLines = f.lines
		.filter(l => l.startsWith("ERROR"))
		.map(l => l.stripPrefix("ERROR "))
		.toList
	assertEq(errLines, List("timeout", "crash"))

	val subDir = Path.join(tmpDir, "nested")
	assertOk(Fs.mkdirAll(subDir))
	assertOk(Fs.writeString(Path.join(subDir, "a.txt"), "a"))
	assertOk(Fs.writeString(Path.join(subDir, "b.txt"), "b"))
	val walked = assertOk(Fs.walkDirIter(tmpDir)).take(2).toList
	assertEq(walked.length, 2)

// ============================================================================
// 5. Type Bounds, `Ordering`, Custom `equals`/`hashCode`, and `unapply`
// ============================================================================

@test("type parameter bounds, composable Ordering, custom equals/hashCode, and unapply extractors")
def testBoundsOrderingHashingAndExtractors(): Unit =
	// Upper & context bounds
	val box = PairBox(Stick(10), Stick(25))
	assertEq(box.totalMeasure(), 35)
	assertEq(maxMeasured(Crate(3, 5), Crate(4, 4)), Crate(4, 4))
	assertEq(clampOrdered(15, 0, 10), 10)
	assertEq(clampOrdered("m", "a", "z"), "m")
	assertEq(clampOrdered(SemVer(2, 5, 0), SemVer(1, 0, 0), SemVer(2, 3, 9)), SemVer(2, 3, 9))
	assertEq(tripleAdd(10, 20, 30), 60)
	assertEq(tripleAdd(1.5, 2.25, 0.25), 4.0)

	// Custom `compareTo` on `SemVer` in `.sorted`, `.min`, `.max`, and `PriorityQueue`
	val versions = List(SemVer(1, 10, 0), SemVer(1, 2, 9), SemVer(2, 0, 0), SemVer(1, 2, 3))
	assertEq(
		versions.sorted,
		List(SemVer(1, 2, 3), SemVer(1, 2, 9), SemVer(1, 10, 0), SemVer(2, 0, 0))
	)

	// Composable `Ordering.by(...).reverse.thenBy(...)`
	val tasks = List(
		TaskItem("docs", 2, 3),
		TaskItem("security-fix", 5, 4),
		TaskItem("hotfix", 5, 1),
		TaskItem("cleanup", 2, 1)
	)
	val taskOrd = Ordering.by((t: TaskItem) => t.priority).reverse
		.thenBy(t => t.effort)
	assertEq(
		tasks.sorted(taskOrd).map(t => t.name),
		List("hotfix", "security-fix", "cleanup", "docs")
	)

	val pq = PriorityQueue.withComparator(taskOrd)
	tasks.foreach(t => pq.push(t))
	assertEq(pq.pop(), TaskItem("hotfix", 5, 1))
	assertEq(pq.pop(), TaskItem("security-fix", 5, 4))

	// Custom `equals` & `hashCode` on non-case `class CaseInsensitiveId` in `==`, `Map`, and `Set`
	val idA = CaseInsensitiveId("  Admin ", "from-header")
	val idB = CaseInsensitiveId("admin", "lookup-key")
	val idC = CaseInsensitiveId("guest", "other")
	assertTrue(idA == idB)
	assertFalse(idA == idC)

	val roles = Map(idA -> "superuser", idC -> "viewer")
	assertEq(roles.get(idB), Some("superuser"))

	val idSet = Set(idA, idB, idC)
	assertEq(idSet.size, 2)
	assertTrue(idSet.contains(CaseInsensitiveId("ADMIN", "probe")))

	// Custom `unapply` extractors (0-arg Boolean, 1-arg Option[T], 2-arg Option[(A, B)])
	val classifyNum = (n: Int) =>
		n match
			case Even() if n > 10 => "big-even"
			case Even() => "even"
			case _ => "odd"
	assertEq(classifyNum(14), "big-even")
	assertEq(classifyNum(6), "even")
	assertEq(classifyNum(7), "odd")

	val describeInput = (s: String) =>
		s match
			case PositiveInt(n) => s"pos:$n"
			case EmailAddr(user, host) => s"mail:$user@$host"
			case _ => "unknown"
	assertEq(describeInput("42"), "pos:42")
	assertEq(describeInput("-5"), "unknown")
	assertEq(describeInput("ada@stock.dev"), "mail:ada@stock.dev")
	assertEq(describeInput("broken@"), "unknown")

	// `val` destructuring with custom multi-arg extractor
	val EmailAddr(u, d) = "grace@compiler.org"
	assertEq(u, "grace")
	assertEq(d, "compiler.org")
