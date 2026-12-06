import std.test.*

@test("Option[T] combinators: Some, None, map, flatMap, filter, getOrElse, contains")
def testOptionCombinators(): Unit =
	val someVal: Option[Int] = Some(14)
	val emptyVal: Option[Int] = None

	assertTrue(someVal.isDefined)
	assertFalse(someVal.isEmpty)
	assertTrue(emptyVal.isEmpty)
	assertEq(assertSome(someVal), 14)
	assertNone(emptyVal)

	assertEq(someVal.map(_ * 3), Some(42))
	assertEq(emptyVal.map(_ * 3), None)
	assertEq(someVal.filter(_ > 10), Some(14))
	assertEq(someVal.filter(_ > 20), None)
	assertEq(emptyVal.getOrElse(99), 99)
	assertTrue(someVal.contains(14))

	val chained = someVal.flatMap(n => if n % 2 == 0 then Some(n / 2) else None)
	assertEq(chained, Some(7))

@test("Result[T, E] combinators and structured IoError / NetError values")
def testResultAndErrors(): Unit =
	def parsePositive(raw: String): Result[Int, String] =
		raw.toIntOpt match
			case Some(n) if n > 0 => Ok(n)
			case Some(_)          => Err("non-positive")
			case None             => Err("not-an-int")

	val rOk = parsePositive("25")
	val rNeg = parsePositive("-4")
	val rBad = parsePositive("xyz")

	assertTrue(rOk.isOk)
	assertFalse(rOk.isErr)
	assertEq(assertOk(rOk), 25)
	assertEq(assertErr(rNeg), "non-positive")
	assertEq(assertErr(rBad), "not-an-int")

	assertEq(rOk.map(_ * 4), Ok(100))
	assertEq(rNeg.map(_ * 4), Err("non-positive"))
	assertEq(rNeg.mapErr(e => s"err:$e"), Err("err:non-positive"))
	assertEq(rOk.flatMap(n => Ok(n + 5)), Ok(30))
	assertEq(rBad.getOrElse(0), 0)
	assertEq(rBad.unwrapOrElse(e => e.length), 10)
	assertEq(rBad.orElse(Ok(77)), Ok(77))
	assertEq(rOk.fold(e => s"bad:$e", n => s"ok:$n"), "ok:25")
	assertEq(rNeg.fold(e => s"bad:$e", n => s"ok:$n"), "bad:non-positive")
	assertEq(rOk.toOption, Some(25))
	assertEq(rBad.toOption, None)
	assertEq(rBad.errOption, Some("not-an-int"))

	val ioErr = IoError.NotFound("missing.cfg")
	assertEq(ioErr.kind, "NotFound")
	assertEq(ioErr.message, "missing.cfg")

@test("String methods, safe numeric parsers, UTF-8 runes, and Char predicates")
def testStringsAndChars(): Unit =
	assertEq("42".toIntOpt, Some(42))
	assertEq("not-num".toIntOpt, None)
	assertEq("9000000000".toLongOpt, Some(9000000000L))
	assertEq("3.5".toDoubleOpt, Some(3.5))
	assertEq("true".toBooleanOpt, Some(true))
	assertEq("nope".toBooleanOpt, None)

	val s = "  hello, StOck, world  "
	assertEq(s.trim, "hello, StOck, world")
	assertEq(s.trimStart, "hello, StOck, world  ")
	assertEq(s.trimEnd, "  hello, StOck, world")
	assertEq("a,b,c".split(","), List("a", "b", "c"))
	assertEq("one\ntwo\r\nthree".lines, List("one", "two", "three"))
	assertEq("banana".indexOf("na"), 2)
	assertEq("banana".lastIndexOf("na"), 4)
	assertEq("a-b-c".replace("-", ":"), "a:b:c")
	assertEq("a-b-c".replaceFirst("-", ":"), "a:b-c")
	assertEq("prefix_body".stripPrefix("prefix_"), "body")
	assertEq("file.tar.gz".stripSuffix(".gz"), "file.tar")
	assertEq("7".padLeft(4, '0'), "0007")
	assertEq("hi".padRight(5, '.'), "hi...")
	assertEq("ab".repeat(3), "ababab")

	val utf = "λx→42"
	assertEq(utf.runeCount, 5)
	assertTrue(utf.bytes.length > utf.runeCount)
	assertEq(utf.runes.head, 'λ')

	assertTrue('7'.isDigit)
	assertEq('7'.asDigit, Some(7))
	assertEq('z'.asDigit, None)
	assertTrue('f'.isHexDigit)
	assertTrue('Q'.isLetter && 'Q'.isUpper)
	assertEq('Q'.toLower, 'q')
	assertTrue(' '.isWhitespace)

@test("StringBuilder incremental text construction")
def testStringBuilder(): Unit =
	val sb = StringBuilder()
	sb.append("id=").append(42).appendChar(':').append("ok")
	assertEq(sb.toString, "id=42:ok")
	assertEq(sb.length, 8)
	sb.clear()
	assertEq(sb.length, 0)
	sb.append("abc").reverse()
	assertEq(sb.toString, "cba")

@test("Bytes binary buffers, hex encoding, and big/little-endian integer & float I/O")
def testBytesBufferAndEndianIO(): Unit =
	val parsed = assertOk(Bytes.fromHex("48656c6c6f"))
	assertEq(assertOk(parsed.decodeUtf8), "Hello")
	assertEq(parsed.toHex, "48656c6c6f")

	val buf = Bytes.alloc(24)
	buf.writeU16LE(0, 0x1234)
	buf.writeU16BE(2, 0x1234)
	buf.writeI32LE(4, -12345678)
	buf.writeI64BE(8, 0x0102030405060708L)
	buf.writeF64LE(16, 3.141592653589793)

	assertEq(buf.readU16LE(0), 0x1234)
	assertEq(buf.readU16BE(0), 0x3412)
	assertEq(buf.readU16BE(2), 0x1234)
	assertEq(buf.readI32LE(4), -12345678)
	assertEq(buf.readI64BE(8), 0x0102030405060708L)
	assertApprox(buf.readF64LE(16), 3.141592653589793, 1e-15)

@test("Regex compilation, capture groups, replacement expansion, and splitting")
def testRegexOperations(): Unit =
	val re = "([a-z]+)=([0-9]+)".r
	assertTrue(re.isMatch("host=prod port=8080"))
	assertFalse(re.isFullMatch("host=prod port=8080"))
	assertTrue(re.isFullMatch("port=8080"))

	val first = assertSome(re.findFirst("id=7, retry=3"))
	assertEq(first.matched, "id=7")
	assertEq(first.groups, List("id", "7"))

	val all = re.findAll("a=10 b=20 c=30")
	assertEq(all.map(m => m.groups), List(List("a", "10"), List("b", "20"), List("c", "30")))

	val swapped = re.replaceAll("x=1, y=2", "$2:$1")
	assertEq(swapped, "1:x, 2:y")

	val ci = assertOk(Regex.compile("^hello$", "i"))
	assertTrue(ci.isMatch("HeLLo"))

	val parts = "\\s*,\\s*".r.split("alpha, beta ,  gamma,delta")
	assertEq(parts, List("alpha", "beta", "gamma", "delta"))
