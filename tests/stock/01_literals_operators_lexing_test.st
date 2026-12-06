import std.test.*

/* Outer comment
   /* Nested level 2 comment with "quotes" and // line comment tokens
      /* Level 3 /***/ */
   */
   Still in outer comment
*/

case class `kv-pair`(`type`: String, `val`: Int)

class ChainNum(val n: Int):
	def add(d: Int): ChainNum = ChainNum(n + d)
	def mul(k: Int): ChainNum = ChainNum(n * k)

@test("numeric literals: decimal underscores, hex, binary, long, scientific floats")
def testNumericLiterals(): Unit =
	val dec = 1_000_000 - 999_250
	val hex = 0x1A2B_3C4D ^ 0x1A2B_0000
	val bin = (0b1101_0010 | 0b0000_1101) & 0b0111_1111
	val big = 0x0100_0000_0000L + 42L
	val sci = 1.25e3 + 250.0e-1 + 2e2 + 1_00.2_5

	assertEq(dec, 750)
	assertEq(hex, 0x3C4D)
	assertEq(bin, 0b0101_1111)
	assertEq(big, 1099511627818L)
	assertApprox(sci, 1575.25, 1e-9)
	assertEq(42.toString, "42")

@test("char escapes, raw triple-quoted strings, s/s\"\"\" interpolation, and StdOut.format")
def testStringsAndInterpolation(): Unit =
	assertEq('\u0041', 'A')
	assertEq('\u0039', '9')
	assertEq('\n'.toInt, 10)
	assertEq('\t'.toInt, 9)

	val raw = """line1\nnot-escaped "quoted""""
	assertTrue(raw.contains("\\n"))
	assertTrue(raw.contains("\"quoted\""))

	val item = "widget"
	val qty = 3
	val unitPrice = 4.5
	assertEq(s"$qty x $item = $$${qty * 2}", "3 x widget = $6")
	assertEq(s"""raw-$item-${qty + 1}\nlit""", "raw-widget-4\\nlit")
	assertEq(StdOut.format("%s:%03d:%.2f", item, qty, unitPrice * qty), "widget:003:13.50")

@test("arithmetic, negative comparison disambiguation, and compound assignments")
def testArithmeticAndCompoundOps(): Unit =
	assertEq(17 / 5, 3)
	assertEq(17 % 5, 2)
	assertEq(20 - -7 + -3, 24)

	val x = -10
	assertTrue((x < -5) && (x <= -10) && !(x > -2) && (x != -1))

	var acc = 10
	acc += 5
	acc -= 3
	acc *= 4
	acc /= 6
	acc %= 5
	assertEq(acc, 3)

@test("short-circuit && and || do not evaluate RHS when determined")
def testShortCircuitBooleans(): Unit =
	var hits = 0
	def touch(ret: Boolean): Boolean =
		hits += 1
		ret

	assertFalse(false && touch(true))
	assertEq(hits, 0, "RHS of false && ... must not run")

	assertTrue(true || touch(false))
	assertEq(hits, 0, "RHS of true || ... must not run")

	assertTrue(true && touch(true))
	assertFalse(false || touch(false))
	assertEq(hits, 2)

@test("bitwise operators and signed/unsigned shifts")
def testBitwiseAndShifts(): Unit =
	assertEq((0xF0 & 0x3C), 0x30)
	assertEq((0xF0 | 0x0F), 0xFF)
	assertEq((0xFF ^ 0xAA), 0x55)
	assertEq(~0, -1)
	assertEq(1 << 10, 1024)
	assertEq(-32 >> 3, -4)
	assertTrue((-1 >>> 60) == 15)

	var mask = 0b0011
	mask |= 0b1100
	mask &= 0b1010
	mask ^= 0b0011
	mask <<= 2
	mask >>= 1
	assertEq(mask, 0b1001 << 1)

@test("backtick keyword identifiers, nested comments, semicolons, and multiline chains")
def testLexingEdgeCases(): Unit =
	val entry = `kv-pair`("int", 99)
	val `match` = entry.`val` /* nested /* comment */ inside expr */ + 1
	assertEq(entry.`type`, "int")
	assertEq(`match`, 100)

	var a = 2; val b = 3; a = a * b + 1
	val chained = ChainNum(4)
		.add(3)
		.mul(5)
		.add(-2)
		.n
	val multiParen = (
		100
	+ 20
			+ 3
	)
	assertEq(a, 7)
	assertEq(chained, 33)
	assertEq(multiParen, 123)
