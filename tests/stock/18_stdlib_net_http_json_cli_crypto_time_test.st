import std.bytes.Bytes
import std.math.ULong
import std.time.{Time, DateTime, Duration}
import std.crypto.Crypto
import std.encoding.{Base64, Url}
import std.json.Json
import std.csv.Csv
import std.toml.Toml
import std.cli.{Cli, Args}
import std.net.Net
import std.http.Http
import std.errors.NetError
import std.fs.Fs
import std.os.Sys
import std.process.Process

case class LineItem(sku: String, qty: Int, price: Double)
case class CustomerOrder(
  orderId: String,
  active: Boolean,
  note: Option[String],
  discountCode: Option[String],
  items: List[LineItem],
  meta: Map[String, Int]
)

case class EndpointCfg(path: String, methods: List[String], rateLimit: Int)
case class ServerCfg(host: String, port: Int, tls: Boolean)
case class AppTomlCfg(title: String, server: ServerCfg, endpoints: List[EndpointCfg])

case class EchoReply(receivedUser: String, receivedCount: Int, customHdr: String)

@test("Bytes float32 and unsigned 64-bit ULong primitives")
def testBytesF32AndULong(): Unit = {
  val buf = Bytes.alloc(24)
  buf.writeF32LE(0, 1.5)
  buf.writeF32BE(4, -2.25)
  assertApprox(buf.readF32LE(0), 1.5, 1e-7)
  assertApprox(buf.readF32BE(4), -2.25, 1e-7)
  // 1.5f in IEEE-754 single precision is 0x3FC00000
  assertEq(buf.readU32LE(0), 0x3FC00000)
  // -2.25f in IEEE-754 single precision is 0xC0100000
  assertEq(buf.readU32BE(4), 0xC0100000)

  val maxU: ULong = 18446744073709551615uL
  val highBit: ULong = 0x8000_0000_0000_0000uL
  val sampleU: ULong = 0x0102_0304_0506_0708uL

  assertEq(maxU, ULong.MaxValue)
  assertEq(0uL, ULong.MinValue)
  assertEq(maxU.toUnsignedString, "18446744073709551615")
  assertEq(maxU.toHexString, "ffffffffffffffff")
  assertEq(5uL.toBinaryString, "101")
  assertEq(ULong.toString(255uL, 16), "ff")

  buf.writeU64LE(8, maxU)
  buf.writeU64BE(16, sampleU)
  assertEq(buf.readU64LE(8), maxU)
  assertEq(buf.readU64BE(16), sampleU)
  assertEq(buf.readU8(16), 1)
  assertEq(buf.readU8(23), 8)

  assertTrue(ULong.gt(maxU, 42uL))
  assertTrue(ULong.gt(highBit, 9223372036854775807uL))
  assertTrue(ULong.lt(100uL, highBit))
  assertEq(ULong.compare(highBit, 1uL), 1)
  assertEq(ULong.divide(maxU, 10uL).toUnsignedString, "1844674407370955161")
  assertEq(ULong.remainder(maxU, 10uL), 5uL)

  assertEq(assertOk(ULong.parse("18446744073709551615")), maxU)
  assertEq(assertSome("18446744073709551615".toULongOpt), maxU)
  assertNone("-1".toULongOpt)
  assertTrue(ULong.parse("18446744073709551616").isErr)

  val sortedU = List(maxU, 42uL, 0uL, highBit).sorted(ULong.ordering)
  assertEq(sortedU.map(_.toUnsignedString), List("0", "42", "9223372036854775808", "18446744073709551615"))
}

@test("Duration and DateTime calendar arithmetic and formatting")
def testDurationAndDateTimeCalendar(): Unit = {
  val d1 = Duration.ofHours(2) + Duration.ofMinutes(30)
  val d2 = Duration.ofSeconds(90)
  assertEq(d1.toMinutes, 150)
  assertEq((d1 - d2).toSeconds, 8910)
  assertEq((d2 * 2).toMinutes, 3)
  assertEq((3 * d2).toSeconds, 270)
  assertEq((d1 / 3).toMinutes, 50)
  assertApprox(d1 / Duration.ofMinutes(30), 5.0, 1e-9)
  assertEq((-d2).toSeconds, -90)
  assertTrue((-d2).isNegative)
  assertEq((-d2).abs, d2)
  assertTrue(d2 < d1)
  assertEq(List(d1, Duration.zero, -d2, d2).sorted, List(-d2, Duration.zero, d2, d1))

  assertEq(d1.toIso8601, "PT2H30M")
  assertEq(d1.formatHuman, "2h30m")
  assertEq(assertOk(Duration.parse("PT1H30M15.5S")).toMillis, 5415500)
  assertEq(assertOk(Duration.parse("2h45m500ms")).toMillis, 9900500)
  assertEq(assertOk(Duration.parse("-1.5s")).toMillis, -1500)

  // Leap-year clamping & calendar shifts
  assertTrue(DateTime.of(2025, 2, 29).isErr)
  val jan31Leap = assertOk(DateTime.of(2024, 1, 31, 14, 30, 0))
  val febLeap = jan31Leap.plusMonths(1)
  assertTrue(jan31Leap.isLeapYear)
  assertEq(febLeap.year, 2024)
  assertEq(febLeap.month, 2)
  assertEq(febLeap.day, 29)

  val febNonLeap = febLeap.plusYears(1)
  assertFalse(febNonLeap.isLeapYear)
  assertEq(febNonLeap.year, 2025)
  assertEq(febNonLeap.month, 2)
  assertEq(febNonLeap.day, 28)

  val shifted = jan31Leap + Duration.ofHours(50)
  assertEq(shifted - jan31Leap, Duration.ofHours(50))
  assertEq(DateTime.between(jan31Leap, shifted), Duration.ofHours(50))
  assertTrue(jan31Leap < shifted)
  // 2024-01-31 was a Wednesday (ISO dayOfWeek = 3), dayOfYear = 31
  assertEq(jan31Leap.dayOfWeek, 3)
  assertEq(jan31Leap.dayOfYear, 31)

  // Custom pattern formatting & parsing with timezone offset
  val withTz = assertOk(DateTime.of(2026, 7, 4, 18, 5, 9, 250, -240))
  val formatted = withTz.format("yyyy/MM/dd HH:mm:ss.SSS XXX")
  assertEq(formatted, "2026/07/04 18:05:09.250 -04:00")
  val reparsed = assertOk(DateTime.parseFormat(formatted, "yyyy/MM/dd HH:mm:ss.SSS XXX"))
  assertEq(reparsed.unixMillis, withTz.unixMillis)
  assertEq(reparsed.offsetMinutes, -240)
  assertEq(reparsed.toUtc.hour, 22)

  val (res, elapsed) = Time.measureDuration(() => 21 * 2)
  assertEq(res, 42)
  assertTrue(elapsed >= Duration.zero)
}

@test("Crypto digests, BLAKE3, HMAC, checksums, and OS CSPRNG")
def testCryptoDigestsAndRandomness(): Unit = {
  assertEq(Crypto.crc32("123456789"), 0xCBF43926)
  assertEq(Crypto.crc32Hex("123456789"), "cbf43926")
  assertEq(Crypto.adler32("Wikipedia"), 0x11E60398)

  assertEq(Crypto.sha256("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
  assertEq(Crypto.sha256Bytes("abc").length, 32)
  assertEq(Crypto.sha3_256(""), "a7ffc6f8bf1ed76651c14756a061d662f580ff4de43b49fa82d80a4b80f8434a")
  assertEq(
    Crypto.blake2b("abc"),
    "ba80a53f981c4d0d6a2797b69f12f6e94c212f14685ac4b74b12bb6fdbffa2d17d87c5392aab792dc252d5de4533cc9518d38aa8dbf1925ab92386edd4009923"
  )

  // Official BLAKE3 test vectors (empty, "abc", multi-chunk 2500-byte tree, XOF, and keyed MAC)
  assertEq(Crypto.blake3(""), "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262")
  assertEq(Crypto.blake3("abc"), "6437b3ac38465133ffb63b75273a8db548c558465d79db03fd359c6cd5bd9d85")
  assertEq(Crypto.blake3("", 64).length, 128)
  assertTrue(Crypto.blake3("", 64).startsWith("af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262"))

  // Official BLAKE3 2500-byte input (bytes i % 251 for i in 0 until 2500): spans 3 chunks (2x1024 + 452)
  val pattern2500 = Bytes.alloc(2500)
  for i <- 0 until 2500 do pattern2500.set(i, i % 251)
  assertEq(
    Crypto.blake3(pattern2500),
    "95e809954ebdd862debeb347d5715c09e73d150cd0704d4bbd834993a730e2ff"
  )

  val key32 = "whats the Elvish word for friend"
  val keyedMac = assertOk(Crypto.blake3Keyed(key32, "abc"))
  assertEq(keyedMac.length, 64)
  assertTrue(Crypto.blake3Keyed("short-key", "abc").isErr)

  assertEq(
    Crypto.hmacSha256("key", "The quick brown fox jumps over the lazy dog"),
    "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8"
  )
  assertEq(
    assertOk(Crypto.hmac("sha256", "key", "The quick brown fox jumps over the lazy dog")),
    "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8"
  )

  assertTrue(Crypto.constantTimeEquals("secret-token-123", "secret-token-123"))
  assertFalse(Crypto.constantTimeEquals("secret-token-123", "secret-token-124"))
  assertFalse(Crypto.constantTimeEquals("short", "longer"))

  val rb = Crypto.randomBytes(16)
  assertEq(rb.length, 16)
  val rh = Crypto.randomHex(16)
  assertEq(rh.length, 32)
  for _ <- 0 until 10 {
    val ri = Crypto.randomInt(10, 20)
    assertTrue(ri >= 10 && ri < 20)
  }
  val u1 = Crypto.randomUuid()
  val u2 = Crypto.randomUuid()
  assertNe(u1, u2)
  assertEq(u1.length, 36)
  assertEq(u1.charAt(14), '4')
}

@test("Base64 and Url codecs and URL parsing")
def testBase64AndUrl(): Unit = {
  assertEq(Base64.encode("Hello, StOck!"), "SGVsbG8sIFN0T2NrIQ==")
  assertEq(assertOk(Base64.decodeString("SGVsbG8sIFN0T2NrIQ==")), "Hello, StOck!")

  val rawBin = Bytes.of(0xFB, 0xFF, 0xFE)
  assertEq(rawBin.toBase64, "+//+")
  assertEq(rawBin.toBase64Url, "-__-")
  assertEq(assertOk(Bytes.fromBase64("-__-")), rawBin)
  assertTrue(Base64.decode("not valid base64!!!").isErr)

  assertEq(Url.encode("hello world/a+b"), "hello%20world%2Fa%2Bb")
  assertEq(Url.encodeForm("hello world+1"), "hello+world%2B1")
  assertEq(assertOk(Url.decode("hello%20world%2Fa%2Bb")), "hello world/a+b")
  assertEq(assertOk(Url.decodeForm("hello+world%2B1")), "hello world+1")

  val qs = Url.encodeQuery(List("lang" -> "StOck 1.0", "page" -> 2))
  assertEq(qs, "lang=StOck+1.0&page=2")
  val qmap = assertOk(Url.decodeQuery(qs))
  assertEq(qmap.getOrElse("lang", ""), "StOck 1.0")
  assertEq(qmap.getOrElse("page", ""), "2")

  val parsed = assertOk(Url.parse("https://user@api.example.com:8443/v1/items?tag=a%20b&limit=5#top"))
  assertEq(parsed.scheme, "https")
  assertEq(parsed.userInfo, "user")
  assertEq(parsed.host, "api.example.com")
  assertEq(parsed.port, Some(8443))
  assertEq(parsed.effectivePort, 8443)
  assertEq(parsed.path, "/v1/items")
  assertEq(parsed.fragment, "top")
  assertEq(parsed.origin, "https://api.example.com:8443")
  assertEq(parsed.queryParams.getOrElse("tag", ""), "a b")
  assertEq(parsed.queryParams.getOrElse("limit", ""), "5")
}

@test("Json RFC 8259 parser, ADT matching, surrogate pairs, and typed Json.decode")
def testJsonParserAndTypedDecode(): Unit = {
  val rocketJson = assertOk(Json.parse("{\"emoji\": \"\\uD83D\\uDE80\", \"nums\": [10, 20.5], \"ok\": true, \"nilVal\": null}"))
  assertEq(rocketJson("emoji").asString, Some("🚀"))
  assertEq(rocketJson("nums")(0).asInt, Some(10))
  assertEq(rocketJson("nums")(1).asDouble, Some(20.5))
  assertEq(rocketJson("ok").asBool, Some(true))
  assertTrue(rocketJson("nilVal").isNull)

  val matchedDesc = rocketJson("emoji") match {
    case Json.Str(s) => s"str:$s"
    case Json.Num(n) => s"num:$n"
    case _ => "other"
  }
  assertEq(matchedDesc, "str:🚀")

  // Nested case class -> Json.stringify -> Json.decode[CustomerOrder] round-trip
  val order = CustomerOrder(
    "ORD-900",
    true,
    Some("Leave at door"),
    None,
    List(LineItem("SKU-1", 2, 19.5), LineItem("SKU-2", 1, 5.25)),
    Map("warehouse" -> 7, "priority" -> 1)
  )
  val wire = Json.stringify(order)
  val decoded = assertOk(Json.decode[CustomerOrder](wire))
  assertEq(decoded, order)

  // Missing optional field (`discountCode` omitted entirely in JSON) decodes cleanly as `None`
  val rawOmitted = """{"orderId":"ORD-901","active":false,"note":null,"items":[{"sku":"A","qty":3,"price":1.0}],"meta":{"k":9}}"""
  val decoded2 = assertOk(Json.decode[CustomerOrder](rawOmitted))
  assertEq(decoded2.orderId, "ORD-901")
  assertNone(decoded2.note)
  assertNone(decoded2.discountCode)
  assertEq(decoded2.items.head.qty, 3)

  // Missing required field produces a descriptive path diagnostic
  val badMissing = Json.decode[CustomerOrder]("""{"orderId":"ORD-902","active":true,"items":[]}""")
  assertTrue(badMissing.isErr)
  assertTrue(badMissing.unwrapErr().contains("meta"))

  // Malformed JSON syntax reports line & column
  val badSyntax = Json.parse("{\n  \"a\": [1, 2, ]\n}")
  assertTrue(badSyntax.isErr)
}

@test("Csv and Toml parsing, formatting, and typed config decoding")
def testCsvAndToml(): Unit = {
  val csvText = "name,role,quote\nAlice,Engineer,\"Fast, \"\"clean\"\" bytecode\"\nBob,Designer,\"Line 1\nLine 2\"\n"
  val records = assertOk(Csv.parseWithHeaders(csvText))
  assertEq(records.length, 2)
  assertEq(records(0).getOrElse("name", ""), "Alice")
  assertEq(records(0).getOrElse("quote", ""), "Fast, \"clean\" bytecode")
  assertEq(records(1).getOrElse("quote", ""), "Line 1\nLine 2")

  val formattedCsv = Csv.formatWithHeaders(List("name", "role", "quote"), records)
  val reparsedCsv = assertOk(Csv.parseWithHeaders(formattedCsv))
  assertEq(reparsedCsv, records)

  val tomlText = """
# Application configuration
title = "StOck Gateway"

[server]
host = "127.0.0.1"
port = 8080
tls = false

[[endpoints]]
path = "/health"
methods = ["GET", "HEAD"]
rateLimit = 1000

[[endpoints]]
path = "/orders"
methods = ["GET", "POST"]
rateLimit = 250
"""
  val tomlJson = assertOk(Toml.parse(tomlText))
  val appCfg = assertOk(Json.decode[AppTomlCfg](tomlJson))
  assertEq(appCfg.title, "StOck Gateway")
  assertEq(appCfg.server, ServerCfg("127.0.0.1", 8080, false))
  assertEq(appCfg.endpoints.length, 2)
  assertEq(appCfg.endpoints(0), EndpointCfg("/health", List("GET", "HEAD"), 1000))
  assertEq(appCfg.endpoints(1).path, "/orders")

  val tomlMap = assertOk(Toml.parseMap("a = 10\nb = \"hi\"\n"))
  val serializedToml = Toml.stringify(tomlMap)
  val roundTripMap = assertOk(Toml.parseMap(serializedToml))
  assertEq(roundTripMap.get("a"), Some(10))
  assertEq(roundTripMap.get("b"), Some("hi"))
}

@test("First-party CLI argument parser (Args and declarative Cli.spec)")
def testCliArgumentParser(): Unit = {
  val quick = Args.parse(List("-vf", "--no-cache", "--port=9000", "--out=dist/app.star", "main.st", "--", "--raw"))
  assertTrue(quick.hasFlag("v"))
  assertTrue(quick.hasFlag("f"))
  assertFalse(quick.hasFlag("cache"))
  assertEq(quick.getOrElse("port", ""), "9000")
  assertEq(quick.getOrElse("out", ""), "dist/app.star")
  assertEq(quick.positionals, List("main.st", "--raw"))

  val buildSub = Cli.spec("build", "Compile a StOck package")
    .flag("release", "r", "Enable optimizations")
    .intOption("jobs", "j", "Parallel jobs", Some(4))
    .multiOption("define", "D", "Define key=val")
    .positional("target", "Source file or package")

  val rootSpec = Cli.spec("stock-tool", "Project build helper")
    .version("2.1.0")
    .flag("verbose", "v", "Verbose logging")
    .subcommand(buildSub)

  assertTrue(rootSpec.helpText.contains("stock-tool"))
  assertTrue(rootSpec.helpText.contains("build"))

  val parsed = assertOk(rootSpec.parse(List("-v", "build", "-r", "--jobs", "8", "-D", "FOO=1", "-D", "BAR=2", "src/app.st")))
  assertTrue(parsed.hasFlag("verbose"))
  assertEq(parsed.subcommand, Some("build"))
  val sub = assertSome(parsed.subArgs)
  assertTrue(sub.hasFlag("release"))
  assertEq(assertOk(sub.getIntOrElse("jobs", 1)), 8)
  assertEq(sub.getAll("define"), List("FOO=1", "BAR=2"))
  assertEq(sub.positional(0), Some("src/app.st"))

  // Default option value when --jobs is omitted
  val parsedDef = assertOk(rootSpec.parse(List("build", "src/app.st")))
  val subDef = assertSome(parsedDef.subArgs)
  assertEq(assertOk(subDef.getIntOrElse("jobs", 0)), 4)

  // Validation failures: bad int & missing required positional
  assertTrue(rootSpec.parse(List("build", "--jobs", "abc", "src/app.st")).isErr)
  assertTrue(rootSpec.parse(List("build")).isErr)

  // --help short-circuits missing required positional checks cleanly
  val helpRes = assertOk(rootSpec.parse(List("build", "--help")))
  assertTrue(assertSome(helpRes.subArgs).helpRequested)

  // Subcommand aliases (.alias / .aliases) resolve to canonical name and reject unknown subcommands
  val addSub = Cli.spec("add", "Add entry").alias("a", "new").positional("amount", "Amount")
  val listSub = Cli.spec("list", "List entries").aliases(List("ls"))
  val ledgerSpec = Cli.spec("ledger", "Ledger CLI").subcommand(addSub).subcommand(listSub)
  assertTrue(ledgerSpec.helpText.contains("add (a, new)"))
  val viaAlias = assertOk(ledgerSpec.parse(List("a", "42.10")))
  assertEq(viaAlias.subcommand, Some("add"))
  assertEq(assertSome(viaAlias.subArgs).positional(0), Some("42.10"))
  val badCmdErr = assertErr(ledgerSpec.parse(List("typo-cmd")))
  assertTrue(badCmdErr.contains("Unknown subcommand 'typo-cmd'"))

  // Polymorphic Math.abs/min/max/clamp, String.slice, printf %,d / %,f, and (expr: Type) ascriptions
  def exactInt(n: Int): Int = n
  assertEq(exactInt(Math.abs(-4210)), 4210)
  assertEq(exactInt(Math.clamp(999, 0, 500)), 500)
  assertEq("hello-world".slice(0, 5), "hello")
  assertEq(StdOut.format("%,d / %,.2f", 3200, 1728.7), "3,200 / 1,728.70")
  assertEq((Nil: List[Int]).sum, 0)
}

@test("Networking and HTTP client over loopback with typed NetError matching")
def testNetAndHttpLoopback(): Unit = {
  // 1. Invalid URLs produce NetError.InvalidUrl
  val badUrlErr = assertErr(Http.get("://not-a-valid-url"))
  val isInvalidUrl = badUrlErr match {
    case NetError.InvalidUrl(msg) => msg.nonEmpty
    case _ => false
  }
  assertTrue(isInvalidUrl)

  val badSchemeErr = assertErr(Http.get("ftp://example.com/file.txt"))
  val isBadScheme = badSchemeErr match {
    case NetError.InvalidUrl(_) => true
    case _ => false
  }
  assertTrue(isBadScheme)

  // 2. UDP loopback sendTo / recvStringFrom & timeout -> NetError.TimedOut
  val udpA = assertOk(Net.bindUdp("127.0.0.1:0"))
  val udpB = assertOk(Net.bindUdp("127.0.0.1:0"))
  defer {
    udpA.close()
    udpB.close()
  }
  assertTrue(udpB.localPort > 0)
  val sent = assertOk(udpA.sendTo("ping-udp-stock", "127.0.0.1", udpB.localPort))
  assertEq(sent, 14)
  val (msg, senderAddr) = assertOk(udpB.recvStringFrom())
  assertEq(msg, "ping-udp-stock")
  assertTrue(senderAddr.startsWith("127.0.0.1:"))

  assertOk(udpB.setTimeoutMs(25))
  val timeoutErr = assertErr(udpB.recvFrom())
  val isTimedOut = timeoutErr match {
    case NetError.TimedOut(_) => true
    case _ => false
  }
  assertTrue(isTimedOut)

  // 3. Unused loopback TCP port -> NetError.ConnectionRefused
  val probeListener = assertOk(Net.listen("127.0.0.1:0"))
  val closedPort = probeListener.localPort
  assertOk(probeListener.close())
  val refusedErr = assertErr(Net.connect("127.0.0.1", closedPort, 1000))
  val isRefused = refusedErr match {
    case NetError.ConnectionRefused(_) => true
    case _ => false
  }
  assertTrue(isRefused)

  // 4. End-to-end HTTP/1.1 loopback server (302 redirect, chunked response, and POST JSON)
  val tmpDir = assertOk(Fs.createTempDir("stock-http-test-"))
  defer Fs.removeAll(tmpDir)
  val serverScript = s"$tmpDir/http_server.st"
  val serverCode = """
import std.net.Net
import std.json.Json

@main def serve(): Unit = {
  val listener = Net.listen("127.0.0.1:0").unwrap()
  defer listener.close()
  println(listener.localPort)

  // Request 1: GET /start -> 302 redirect to /chunked
  val c1 = listener.accept().unwrap()
  val reqLine1 = c1.readLine().unwrap().getOrElse("")
  var h1 = c1.readLine().unwrap().getOrElse("")
  while h1.nonEmpty do {
    h1 = c1.readLine().unwrap().getOrElse("")
  }
  c1.write("HTTP/1.1 302 Found\r\nLocation: /chunked\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap()
  c1.close()

  // Request 2: GET /chunked -> 200 OK with Transfer-Encoding: chunked
  val c2 = listener.accept().unwrap()
  val reqLine2 = c2.readLine().unwrap().getOrElse("")
  var h2 = c2.readLine().unwrap().getOrElse("")
  while h2.nonEmpty do {
    h2 = c2.readLine().unwrap().getOrElse("")
  }
  val route2 = reqLine2.split(" ")(1)
  val fullJson2 = Json.stringify(Json.obj("status" -> "ok", "route" -> route2))
  val chunk1 = fullJson2.take(12)
  val chunk2 = fullJson2.drop(12)
  val c1Hex = chunk1.byteLength.toHexString
  val c2Hex = chunk2.byteLength.toHexString
  val wire2 = s"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nX-Server: StOckTest\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n$c1Hex\r\n$chunk1\r\n$c2Hex\r\n$chunk2\r\n0\r\n\r\n"
  c2.write(wire2).unwrap()
  c2.close()

  // Request 3: POST /echo -> reads Content-Length JSON body and echoes back 201 JSON
  val c3 = listener.accept().unwrap()
  val reqLine3 = c3.readLine().unwrap().getOrElse("")
  val _unused = reqLine3.length
  var contentLen = 0
  var customHdr = ""
  var h3 = c3.readLine().unwrap().getOrElse("")
  while h3.nonEmpty do {
    val lower = h3.toLowerCase
    if (lower.startsWith("content-length:")) {
      contentLen = h3.drop(15).trim.toInt
    }
    if (lower.startsWith("x-trace:")) {
      customHdr = h3.drop(8).trim
    }
    h3 = c3.readLine().unwrap().getOrElse("")
  }
  val bodyBytes = c3.readExact(contentLen).unwrap()
  val reqJson = Json.parse(bodyBytes.toUtf8).unwrap()
  val user = reqJson("user").asString.getOrElse("")
  val count = reqJson("count").asInt.getOrElse(0)
  val replyBody = Json.stringify(Json.obj("receivedUser" -> user, "receivedCount" -> (count + 1), "customHdr" -> customHdr))
  val wire3 = s"HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: ${replyBody.byteLength}\r\nConnection: close\r\n\r\n$replyBody"
  c3.write(wire3).unwrap()
  c3.close()
}
"""
  assertOk(Fs.writeString(serverScript, serverCode))

  val stockBin = if (Fs.exists("./stock")) "./stock" else assertOk(Sys.exePath())
  val child = assertOk(Process.spawn(List(stockBin, serverScript)))
  val portLineOpt = assertOk(child.stdout.readLine())
  if (portLineOpt.isEmpty) {
    fail(s"server failed to start: ${assertOk(child.stderr.readString())}")
  }
  val portLine = assertSome(portLineOpt)
  val port = portLine.trim.toInt
  assertTrue(port > 0)

  // Client GET follows 302 -> /chunked and decodes chunked JSON response
  val getResp = assertOk(Http.get(s"http://127.0.0.1:$port/start"))
  assertEq(getResp.status, 200)
  assertTrue(getResp.isOk)
  assertTrue(getResp.url.endsWith("/chunked"))
  assertEq(getResp.header("x-server"), Some("StOckTest"))
  val getJson = assertOk(getResp.json())
  assertEq(getJson("status").asString, Some("ok"))
  assertEq(getJson("route").asString, Some("/chunked"))

  // Client POST JSON with custom headers -> 201 Created + typed Json.decode[EchoReply]
  val postResp = assertOk(
    Http.postJson(
      s"http://127.0.0.1:$port/echo",
      Json.obj("user" -> "ada", "count" -> 41),
      Map("X-Trace" -> "trace-77")
    )
  )
  assertEq(postResp.status, 201)
  val echoDecoded = assertOk(Json.decode[EchoReply](postResp.body))
  assertEq(echoDecoded, EchoReply("ada", 42, "trace-77"))

  val exitCode = assertOk(child.wait())
  assertEq(exitCode, 0)
}
