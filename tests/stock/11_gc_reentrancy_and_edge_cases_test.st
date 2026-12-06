import std.test.*

case class PayloadItem(id: Int, tag: String, values: List[Int])

// Multi-level generic trait hierarchy
trait Semigroup[T]:
	def combine(a: T, b: T): T

trait Monoid[T] extends Semigroup[T]:
	def emptyVal: T

	def combineAll(items: List[T]): T =
		var acc: T = emptyVal
		for x <- items do
			acc = combine(acc, x)
		acc

object SumMonoid extends Monoid[Int]:
	def emptyVal: Int = 0
	def combine(a: Int, b: Int): Int = a + b

class SecretVault(initialPin: Int):
	private var pin: Int = initialPin
	private def rotatedPin(delta: Int): Int = pin + delta
	def publicCheck(guess: Int): Boolean = guess == pin

object SecretVault:
	// Companion object is permitted to access private fields & methods of class SecretVault
	def inspectAndRotate(v: SecretVault, delta: Int): Int =
		v.pin = v.rotatedPin(delta)
		v.pin

@test("GC triggered mid-callback inside List.map, flatMap, sortWith, groupBy, and PriorityQueue")
def testGcReentrancyInNativeCallbacks(): Unit =
	// Allocate ~15 heap objects per iteration across 450 items (~6,750 objects > 4,096 GC threshold)
	def churnAndBuild(i: Int): PayloadItem =
		var tmp: List[String] = Nil
		for k <- 1 to 6 do
			tmp = s"garbage-$i-$k" :: tmp
		PayloadItem(i, s"item-$i", List(i, i * 2, tmp.length))

	val mapped = List.range(0, 450).map(i => churnAndBuild(i))
	assertEq(mapped.length, 450)
	assertEq(mapped.head, PayloadItem(0, "item-0", List(0, 0, 6)))
	assertEq(mapped.last, PayloadItem(449, "item-449", List(449, 898, 6)))

	// Trigger GC mid-sortWith while native Odin sort loop holds live slice of PayloadItems
	val sample = mapped.take(120)
	val sortedDesc = sample.sortWith((a, b) =>
		val _ = List(s"${a.tag}:${b.tag}", "scratch", "alloc")
		a.id > b.id
	)
	assertEq(sortedDesc.head.id, 119)
	assertEq(sortedDesc.last.id, 0)

	// Trigger GC mid-groupBy while native Odin loop builds bucket maps
	val bucketed = sample.groupBy(item =>
		val _ = List(item.id, item.id + 1, item.id + 2)
		item.id % 5
	)
	assertEq(bucketed.size, 5)
	assertEq(assertSome(bucketed.get(0)).length, 24)

	// Trigger GC mid-PriorityQueue comparator sifts & drainToList
	val pq = PriorityQueue.withComparator((a: PayloadItem, b: PayloadItem) =>
		val _ = (a.tag, b.tag, List(1, 2, 3))
		b.id - a.id
	)
	for item <- sample.take(80) do
		pq.push(item)
	val drained = pq.drainToList()
	assertEq(drained.length, 80)
	assertEq(drained.head.id, 79)
	assertEq(drained.last.id, 0)

@test("defer LIFO unwinding across nested multi-function call frames")
def testMultiFrameDeferUnwind(): Unit =
	val events = ArrayBuffer.empty

	def level3(abortEarly: Boolean): Int =
		defer events.append("exit-L3")
		events.append("enter-L3")
		if abortEarly then
			defer events.append("abort-L3")
			return 100
		10

	def level2(abortEarly: Boolean): Int =
		defer events.append("exit-L2")
		events.append("enter-L2")
		val v = level3(abortEarly)
		if v >= 100 then
			return v + 20
		v + 2

	def level1(abortEarly: Boolean): Int =
		defer events.append("exit-L1")
		events.append("enter-L1")
		level2(abortEarly) + 1

	assertEq(level1(true), 121)
	assertEq(
		events.toList,
		List("enter-L1", "enter-L2", "enter-L3", "abort-L3", "exit-L3", "exit-L2", "exit-L1")
	)

@test("companion private access and multi-level generic trait inheritance")
def testCompanionAndChainedGenericTraits(): Unit =
	val vault = SecretVault(1234)
	assertTrue(vault.publicCheck(1234))
	val updated = SecretVault.inspectAndRotate(vault, 66)
	assertEq(updated, 1300)
	assertTrue(vault.publicCheck(1300))

	val m: Monoid[Int] = SumMonoid
	assertEq(m.combineAll(List(5, 10, 15, 12)), 42)

@test("Deque ring-buffer wraparound resize and deterministic Math.setSeed PRNG")
def testDequeWraparoundAndSeededPrng(): Unit =
	val dq = Deque.empty
	// Advance head into middle of internal ring buffer, then force multiple capacity doublings
	for i <- 1 to 6 do
		dq.pushBack(i)
	for _ <- 1 to 4 do
		val _ = dq.popFront()
	// Now head is offset; push both ends across several power-of-two resizes
	for i <- 7 to 70 do
		dq.pushBack(i)
	dq.pushFront(4)
	dq.pushFront(3)

	assertEq(dq.length, 68)
	assertEq(dq(0), 3)
	assertEq(dq(1), 4)
	assertEq(dq(2), 5)
	assertEq(dq(67), 70)
	dq(10) = 999
	assertEq(dq(10), 999)

	// Deterministic PRNG replay
	Math.setSeed(20261206L)
	val runA = List(Math.randomInt(10000), Math.randomInt(10000), Math.randomInt(10000))
	val floatA = Math.randomBetween(10.0, 50.0)

	Math.setSeed(20261206L)
	val runB = List(Math.randomInt(10000), Math.randomInt(10000), Math.randomInt(10000))
	val floatB = Math.randomBetween(10.0, 50.0)

	Math.setSeed(99999999L)
	val runC = List(Math.randomInt(10000), Math.randomInt(10000), Math.randomInt(10000))

	assertEq(runA, runB)
	assertApprox(floatA, floatB, 1e-15)
	assertNe(runA, runC)
	assertTrue(floatA >= 10.0 && floatA < 50.0)

@test("Regex flags (i, m, x, u), Regex.escape, Bytes error paths & mutations, and UTF-8 boundaries")
def testRegexFlagsBytesErrorsAndUtf8(): Unit =
	// Multiline 'm': ^ matches start of interior lines
	val multiRe = assertOk(Regex.compile("^item:[0-9]+$", "m"))
	val hits = multiRe.findAll("header\nitem:12\nother\nitem:99")
	assertEq(hits.map(h => h.matched), List("item:12", "item:99"))

	// Free-spacing 'x' + case-insensitive 'i'
	val freeRe = assertOk(Regex.compile(" ^ [a-z]+ \\s+ [0-9]+ $ ", "xi"))
	assertTrue(freeRe.isMatch("HELLO   42"))

	// Unicode 'u' + Regex.escape + invalid regex error
	val uniRe = assertOk(Regex.compile("^λ[0-9]+$", "u"))
	assertTrue(uniRe.isMatch("λ7"))

	val litRe = assertOk(Regex.compile("^" + Regex.escape("a+b*(c)?[0]") + "$"))
	assertTrue(litRe.isMatch("a+b*(c)?[0]"))
	assertFalse(litRe.isMatch("aaabc0"))
	assertTrue(Regex.compile("[unclosed(").isErr)

	// Bytes error paths & in-place mutations
	assertTrue(Bytes.fromHex("abc").isErr, "odd-length hex must return Err")
	assertTrue(Bytes.fromHex("zz11").isErr, "invalid hex digits must return Err")

	val badUtf8 = Bytes(0xFF, 0xFE, 0x80)
	assertTrue(badUtf8.decodeUtf8.isErr, "ill-formed UTF-8 must return Err")

	val b = Bytes.fromString("ab")
	b.append(0x63)
	b.appendBytes(Bytes.fromString("de"))
	assertEq(assertOk(b.decodeUtf8), "abcde")
	assertEq(assertOk(b.slice(1, 4).decodeUtf8), "bcd")
	assertEq(assertOk(b.concat(Bytes.fromString("!")).decodeUtf8), "abcde!")
	b.resize(3)
	assertEq(assertOk(b.decodeUtf8), "abc")
	b.fill(0x78)
	assertEq(assertOk(b.decodeUtf8), "xxx")
	b.clear()
	assertEq(b.length, 0)

	// Multi-byte UTF-8 string/rune/byte round-trip (4-byte emoji + 2-byte Greek + 2-byte accented)
	val multi = "🚀λé!"
	assertEq(multi.runeCount, 4)
	assertEq(multi.bytes.length, 9)
	assertEq(multi.runes, List('🚀', 'λ', 'é', '!'))
	assertEq(assertOk(Bytes.fromString(multi).decodeUtf8), multi)
