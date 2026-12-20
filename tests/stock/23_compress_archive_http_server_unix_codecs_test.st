import std.test.*
import std.bytes.Bytes
import std.collections.{ArrayBuffer, Deque}
import std.compress.{Gzip, Zlib, Deflate}
import std.archive.{Tar, TarEntry, Zip, ZipEntry}
import std.net.{Net, UnixStream, UnixListener}
import std.http.{Http, HttpRequest, HttpResponse, HttpServer}
import std.concurrent.{Task, Poll}
import std.json.Json
import std.toml.Toml
import std.io.{Console, StdIn, StdOut, StdErr}
import std.fs.Fs
import std.path.Path
import std.os.Sys
import std.process.Process
import std.crypto.Crypto
import std.math.{Math, ULong}
import std.time.{Time, DateTime, Duration}

enum DeployEnv:
	case Dev
	case Staging
	case Prod

enum AuthPolicy:
	case Public
	case ApiKey(headerName: String, keyId: Int)
	case OAuth2(issuer: String, scopes: List[String], leeway: Duration)

case class HookStep(name: String, cmd: List[String], timeoutSec: Option[Int])

case class CodecShowcase(
	id: String,
	env: DeployEnv,
	auth: AuthPolicy,
	fallbackAuth: AuthPolicy,
	pair: (String, Int),
	portLabels: Map[Int, String],
	tags: Set[String],
	notes: Option[String],
	emptyNote: Option[String],
	createdAt: DateTime,
	ttl: Duration,
	quota: ULong,
	fingerprint: Bytes,
	steps: List[HookStep]
)

case class TomlEndpoint(path: String, methods: List[String], note: Option[String])
case class TomlServerSpec(host: String, port: Int, mode: DeployEnv, backupHost: Option[String])
case class TomlServiceManifest(
	service: String,
	retries: Int,
	enabled: Boolean,
	ownerEmail: Option[String],
	deprecatedAt: Option[String],
	server: TomlServerSpec,
	endpoints: List[TomlEndpoint],
	limits: Map[String, Int]
)

case class WebhookPayload(event: String, seq: Int)
case class WebhookAck(accepted: Boolean, route: String, queryTag: String, event: String, seq: Int)

val COMPTIME_GUNZIPPED: String = comptime:
	val raw = "comptime-deflate-gzip-roundtrip! ".repeat(12)
	val gz = Gzip.compress(raw)
	val zl = Zlib.compress(raw)
	val df = Deflate.compress(raw)
	val a = Gzip.decompressString(gz).unwrap
	val b = Zlib.decompressString(zl).unwrap
	val c = Deflate.decompressString(df).unwrap
	if a == raw && b == raw && c == raw then s"ok:${raw.length}" else "bad"

@test("octal literals and std.compress Gzip / Zlib / Deflate round-trips (runtime + comptime)")
def testOctalAndCompression(): Unit = {
	assertEq(0o755, 493)
	assertEq(0o644, 420)
	assertEq(0O7_7_7, 511)
	assertEq(-0o10, -8)
	assertEq(COMPTIME_GUNZIPPED, "ok:396")

	val empty = Bytes.empty()
	assertEq(assertOk(Gzip.decompress(Gzip.compress(empty))), empty)
	assertEq(assertOk(Zlib.decompress(Zlib.compress(empty))), empty)
	assertEq(assertOk(Deflate.decompress(Deflate.compress(empty))), empty)

	val text = ("StOck close-the-hood LZ77 + Huffman compression payload 🚀\n".repeat(80)) + "tail-marker"
	val gz = Gzip.compress(text)
	val zl = Zlib.compress(text)
	val df = Deflate.compress(text)
	assertTrue(gz.length < text.length / 4)
	assertTrue(zl.length < text.length / 4)
	assertTrue(df.length < text.length / 4)

	assertEq(assertOk(Gzip.decompressString(gz)), text)
	assertEq(assertOk(Zlib.decompressString(zl)), text)
	assertEq(assertOk(Deflate.decompressString(df)), text)

	// Concatenated multi-member Gzip stream support (RFC 1952)
	val multiGz = Gzip.compress("part-one:").concat(Gzip.compress("part-two"))
	assertEq(assertOk(Gzip.decompressString(multiGz)), "part-one:part-two")

	// Corrupting CRC-32 / Adler-32 trailers must fail cleanly with Err
	val badGz = gz.clone()
	badGz.writeU8(badGz.length - 2, (badGz.readU8(badGz.length - 2) ^ 0xFF))
	assertTrue(Gzip.decompress(badGz).isErr)

	val badZl = zl.clone()
	badZl.writeU8(badZl.length - 1, (badZl.readU8(badZl.length - 1) ^ 0xFF))
	assertTrue(Zlib.decompress(badZl).isErr)

	// File-level Gzip helpers
	val tmp = assertOk(Fs.tempDir("stock-gzip-"))
	defer Fs.removeAll(tmp)
	val gzPath = Path.join(tmp, "sample.txt.gz")
	assertOk(Gzip.writeFile(gzPath, text))
	assertEq(assertOk(Gzip.readText(gzPath)), text)
	assertEq(assertOk(Gzip.readFile(gzPath)).toUtf8, text)
}

@test("std.archive Tar (.tar / .tar.gz) and Zip (.zip) packing, PAX long paths, modes, and traversal safety")
def testTarAndZipArchives(): Unit = {
	val tmp = assertOk(Fs.tempDir("stock-arch-"))
	defer Fs.removeAll(tmp)

	val longDir = "deep/" + ("segment_alpha_12345/".repeat(6)) + "nested"
	val longPath = s"$longDir/payload_manifest.json"
	assertTrue(longPath.length > 130)

	// 1. In-memory Tar & Tar.createGz with long PAX path + executable mode
	val tarEntries = List(
		TarEntry.dir("bin", 0o755),
		TarEntry.file("bin/run.sh", "#!/bin/sh\necho tar-ok\n", 0o755),
		TarEntry.file(longPath, "{\"status\":\"ok\"}", 0o644)
	)
	val tgzBytes = Tar.createGz(tarEntries)
	val parsedTar = assertOk(Tar.readGz(tgzBytes))
	assertEq(parsedTar.length, 3)
	assertEq(assertOk(Tar.list(tgzBytes)), List("bin/", "bin/run.sh", longPath))
	val singleTar = assertSome(assertOk(Tar.readEntry(tgzBytes, longPath)))
	assertEq(singleTar.toUtf8, "{\"status\":\"ok\"}")

	val tarOutDir = Path.join(tmp, "tar_extracted")
	val extractedTarPaths = assertOk(Tar.extractBytes(tgzBytes, tarOutDir))
	assertTrue(extractedTarPaths.length >= 2)
	assertEq(assertOk(Fs.readText(Path.join(tarOutDir, longPath))), "{\"status\":\"ok\"}")
	val runShPath = Path.join(tarOutDir, "bin/run.sh")
	if Sys.os() != "windows" then {
		assertEq(assertOk(Fs.stat(runShPath)).mode & 0o777, 0o755)
		val procRes = assertOk(Process.run(List(runShPath)))
		assertEq(procRes.stdout.trim, "tar-ok")
	}

	// Tar-Slip traversal must be rejected on extraction
	val evilTar = Tar.create(List(TarEntry.file("../escaped_tar.txt", "nope")))
	assertTrue(Tar.extractBytes(evilTar, Path.join(tmp, "tar_safe")).isErr)
	assertFalse(Fs.exists(Path.join(tmp, "escaped_tar.txt")))

	// 2. In-memory Zip + directory packDir & extract
	val zipEntries = List(
		ZipEntry.dir("tools", 0o755),
		ZipEntry.file("tools/hello.sh", "#!/bin/sh\necho zip-ok\n", 0o755),
		ZipEntry.file("docs/readme.txt", "compressible zip content! ".repeat(40), 0o644),
		ZipEntry.file("empty.txt", "", 0o644)
	)
	val zipBytes = Zip.create(zipEntries)
	val parsedZip = assertOk(Zip.read(zipBytes))
	assertEq(parsedZip.length, 4)
	assertEq(assertOk(Zip.list(zipBytes)), List("tools/", "tools/hello.sh", "docs/readme.txt", "empty.txt"))
	val docEntry = assertSome(parsedZip.find(_.path == "docs/readme.txt"))
	assertTrue(docEntry.compressedSize < docEntry.size)
	assertEq(docEntry.text(), "compressible zip content! ".repeat(40))
	assertEq(assertSome(assertOk(Zip.readEntry(zipBytes, "empty.txt"))).length, 0)

	val zipOutDir = Path.join(tmp, "zip_extracted")
	assertOk(Zip.extractBytes(zipBytes, zipOutDir))
	assertEq(assertOk(Fs.readText(Path.join(zipOutDir, "docs/readme.txt"))), "compressible zip content! ".repeat(40))
	val zipShPath = Path.join(zipOutDir, "tools/hello.sh")
	if Sys.os() != "windows" then {
		assertEq(assertOk(Fs.stat(zipShPath)).mode & 0o777, 0o755)
		assertEq(assertOk(Process.run(List(zipShPath))).stdout.trim, "zip-ok")
	}

	// Pack directory round-trip for both Tar (.tar.gz) and Zip (.zip)
	val packedTgzPath = Path.join(tmp, "repacked.tar.gz")
	val packedZipPath = Path.join(tmp, "repacked.zip")
	assertOk(Tar.packDir(zipOutDir, packedTgzPath, true))
	assertOk(Zip.packDir(zipOutDir, packedZipPath))
	assertTrue(assertOk(Tar.list(packedTgzPath)).contains("docs/readme.txt"))
	assertTrue(assertOk(Zip.list(packedZipPath)).contains("docs/readme.txt"))

	// Zip-Slip traversal must be rejected on extraction
	val evilZip = Zip.create(List(ZipEntry.file("../../escaped_zip.txt", "nope")))
	assertTrue(Zip.extractBytes(evilZip, Path.join(tmp, "zip_safe")).isErr)
}

@test("std.http local HTTP/1.1 server (serveAsync & serveOnce) + transparent gzip/deflate client decoding")
def testHttpServerAndTransparentCompression(): Unit = {
	val largeText = ("gzipped-http-response-line-0123456789\n".repeat(50))
	val srv = assertOk(Http.serveAsync("127.0.0.1:0", req => {
		req.path match {
			case "/health" =>
				HttpResponse.ok("alive").withHeader("X-Server", "stock-http")
			case "/gzip" =>
				HttpResponse.bytes(Gzip.compress(largeText), "text/plain; charset=utf-8")
					.withHeader("Content-Encoding", "gzip")
			case "/deflate-zlib" =>
				HttpResponse.bytes(Zlib.compress("zlib-wrapped-deflate-body"), "text/plain; charset=utf-8")
					.withHeader("Content-Encoding", "deflate")
			case "/deflate-raw" =>
				HttpResponse.bytes(Deflate.compress("raw-rfc1951-deflate-body"), "text/plain; charset=utf-8")
					.withHeader("Content-Encoding", "deflate")
			case "/webhook" if req.method == "POST" =>
				Json.decode[WebhookPayload](req.body) match {
					case Ok(p) =>
						val tag = req.queryParam("tag").getOrElse("none")
						val ack = WebhookAck(true, req.path, tag, p.event, p.seq)
						HttpResponse.json(ack, 201).withHeader("X-Hdr-Echo", req.header("x-custom").getOrElse(""))
					case Err(err) =>
						HttpResponse.badRequest(err)
				}
			case _ =>
				HttpResponse.notFound("no such route")
		}
	}))
	defer srv.close()

	assertTrue(srv.port > 0)
	assertTrue(srv.isRunning)

	val r1 = assertOk(Http.get(s"${srv.url}/health"))
	assertEq(r1.status, 200)
	assertEq(r1.body, "alive")
	assertEq(r1.header("x-server"), Some("stock-http"))

	// Transparent Content-Encoding: gzip & deflate decoding in std.http client
	val rGz = assertOk(Http.get(s"${srv.url}/gzip"))
	assertEq(rGz.status, 200)
	assertEq(rGz.body, largeText)

	val rZl = assertOk(Http.get(s"${srv.url}/deflate-zlib"))
	assertEq(rZl.body, "zlib-wrapped-deflate-body")

	val rDf = assertOk(Http.get(s"${srv.url}/deflate-raw"))
	assertEq(rDf.body, "raw-rfc1951-deflate-body")

	// Typed JSON POST + query params + custom headers + 404
	val rPost = assertOk(Http.post(
		s"${srv.url}/webhook?tag=release%20v1",
		Json.encode(WebhookPayload("push", 7)),
		Map("Content-Type" -> "application/json", "X-Custom" -> "secret-42")
	))
	assertEq(rPost.status, 201)
	assertEq(rPost.header("x-hdr-echo"), Some("secret-42"))
	val ack = assertOk(Json.decode[WebhookAck](rPost.body))
	assertEq(ack, WebhookAck(true, "/webhook", "release v1", "push", 7))

	val r404 = assertOk(Http.get(s"${srv.url}/missing"))
	assertEq(r404.status, 404)
	assertTrue(srv.requestCount >= 6)

	// Single-shot OAuth-callback-style server via Http.serveListener on ephemeral port
	val onceListener = assertOk(Net.listen("127.0.0.1:0"))
	val oncePort = onceListener.localPort
	val clientFut = Task.spawn(() => {
		Http.get(s"http://127.0.0.1:$oncePort/oauth/callback?code=auth_code_999")
	})
	var capturedCode = ""
	val servedCount = assertOk(Http.serveListener(onceListener, req => {
		capturedCode = req.queryParam("code").getOrElse("")
		HttpResponse.html("<h1>Authenticated</h1>")
	}, 1))
	assertEq(servedCount, 1)
	assertEq(capturedCode, "auth_code_999")
	val cbResp = assertOk(clientFut.await())
	assertEq(cbResp.status, 200)
	assertTrue(cbResp.body.contains("Authenticated"))
}

@test("std.net Unix domain sockets (UnixListener, UnixStream, and Poll.readable)")
def testUnixDomainSockets(): Unit = {
	if Sys.os() == "windows" then {
		return ()
	}
	val tmp = assertOk(Fs.tempDir("stock-uds-"))
	defer Fs.removeAll(tmp)
	val sockPath = Path.join(tmp, "daemon.sock")

	val listener = assertOk(Net.listenUnix(sockPath))
	defer listener.close()
	assertEq(listener.path, sockPath)

	val clientFut = Task.spawn(() => {
		val client = Net.connectUnix(sockPath).unwrap
		defer client.close()
		val _ = client.writeLine("hello-unix-socket")
		client.readLine().unwrap.getOrElse("")
	})

	val readyListener = assertOk(Poll.readable(List(listener), 5000))
	assertEq(readyListener, List(0))
	val peer = assertOk(listener.accept())
	defer peer.close()

	val readyPeer = assertOk(Poll.readable(List(peer), 5000))
	assertEq(readyPeer, List(0))
	val line = assertSome(assertOk(peer.readLine()))
	assertEq(line, "hello-unix-socket")
	assertOk(peer.writeLine(s"pong:$line"))

	assertEq(clientFut.await(), "pong:hello-unix-socket")
}

@test("full symmetric Json.encode / Json.decode[T] and Toml.encode / Toml.decode[T] codecs")
def testSymmetricTypedJsonAndTomlCodecs(): Unit = {
	val ts = assertOk(DateTime.parseIso8601("2026-05-01T12:30:00Z"))
	val original = CodecShowcase(
		id = "rel-01",
		env = DeployEnv.Prod,
		auth = AuthPolicy.OAuth2("https://auth.example.com", List("read", "publish"), Duration.ofSeconds(45)),
		fallbackAuth = AuthPolicy.Public,
		pair = ("workers", 8),
		portLabels = Map(80 -> "http", 443 -> "https"),
		tags = Set("native", "odin", "stock"),
		notes = Some("ship it"),
		emptyNote = None,
		createdAt = ts,
		ttl = Duration.ofMinutes(15),
		quota = 18446744073709551600uL,
		fingerprint = Bytes.of(0xDE, 0xAD, 0xBE, 0xEF),
		steps = List(
			HookStep("build", List("stock", "compile", "app.st"), Some(60)),
			HookStep("verify", List("stock", "test"), None)
		)
	)

	val encodedJson = Json.encode(original)
	val decodedJson = assertOk(Json.decode[CodecShowcase](encodedJson))
	assertEq(decodedJson, original)

	// Symmetric TOML encode -> decode[T] including nested case classes, unit enums, Some/None Options, Lists, and Maps
	val manifest = TomlServiceManifest(
		service = "artifact-edge",
		retries = 3,
		enabled = true,
		ownerEmail = Some("ops@example.com"),
		deprecatedAt = None,
		server = TomlServerSpec("127.0.0.1", 9090, DeployEnv.Staging, None),
		endpoints = List(
			TomlEndpoint("/v1/bundles", List("GET", "POST"), Some("primary")),
			TomlEndpoint("/healthz", List("GET"), None)
		),
		limits = Map("maxBodyKb" -> 4096, "burst" -> 64)
	)
	val encodedToml = Toml.encode(manifest)
	assertFalse(encodedToml.contains("deprecatedAt"))
	assertFalse(encodedToml.contains("backupHost"))
	val decodedToml = assertOk(Toml.decode[TomlServiceManifest](encodedToml))
	assertEq(decodedToml, manifest)
}

@test("terminal TTY/size/password helpers, Fs.chmod, and Process shell quoting/splitting")
def testTerminalFsChmodAndProcessQuoting(): Unit = {
	// TTY & terminal dimensions return valid non-crashing values in non-interactive test runners
	val _ = Console.isTty()
	val _ = Console.isStdinTty()
	val _ = Console.isStderrTty()
	val _ = StdOut.isTty()
	val _ = StdErr.isTty()
	val _ = Console.colorsEnabled()

	val (cols, rows) = Console.termSize()
	assertTrue(cols > 0 && rows > 0)
	val _ = Console.termSizeOpt()

	// Console.styled always emits ANSI; in-memory StdIn / StdOut buffers report isTty() == false
	assertTrue(Console.styled("hi", "bold,green").contains("\u001b["))
	val memIn = StdIn.fromString("in-memory-line\n")
	assertFalse(memIn.isTty())
	val memOut = StdOut.buffer()
	assertFalse(memOut.isTty())
	assertFalse(memOut.colorsEnabled())
	assertEq(memOut.styledAuto("plain", "bold,red"), "plain")

	// Subprocess with piped stdin/stdout verifies OS fd isTty() == false, styledAuto ANSI stripping, and Console.readPassword
	val tmpTty = assertOk(Fs.tempDir("stock-tty-"))
	defer Fs.removeAll(tmpTty)
	val pwScript = Path.join(tmpTty, "pw_check.st")
	assertOk(Fs.writeText(pwScript,
		"import std.io.{Console, StdIn, StdOut}\n" +
		"@main def main(): Unit = {\n" +
		"  val ttyFlags = s\"${StdIn.isTty()},${StdOut.isTty()},${Console.isTty()}\"\n" +
		"  val autoStr = Console.styledAuto(\"clean\", \"bold,cyan\")\n" +
		"  val pw1 = Console.readPassword(\"Password: \")\n" +
		"  val pw2 = Console.readPasswordOpt()\n" +
		"  println(s\"$ttyFlags|$autoStr|$pw1|$pw2\")\n" +
		"}\n"
	))
	val stockExe = assertOk(Sys.exePath())
	val pwRes = assertOk(Process.run(List(stockExe, pwScript), stdin = "correct-horse-battery-staple\n"))
	assertEq(pwRes.exitCode, 0, s"pw_check failed: ${pwRes.stderr}")
	assertEq(pwRes.stdout.trim, "Password: false,false,false|clean|correct-horse-battery-staple|None")

	// Process.quote / quoteArgs / splitCmd
	val trickyArgs = List("my prog", "--msg=it's \"quoted\" $HOME", "a b\\c", "")
	val quotedCmd = Process.quoteArgs(trickyArgs)
	assertEq(assertOk(Process.splitCmd(quotedCmd)), trickyArgs)
	assertTrue(Process.splitCmd("unterminated 'single quote").isErr)
	assertTrue(Process.splitCmd("unterminated \"double quote").isErr)

	if Sys.os() != "windows" then {
		val shRes = assertOk(Process.shell(s"printf '%s\\n' $quotedCmd"))
		assertEq(shRes.stdout.lines(), trickyArgs)

		// Fs.chmod with 0o755 makes a freshly written script directly executable
		val tmp = assertOk(Fs.tempDir("stock-chmod-"))
		defer Fs.removeAll(tmp)
		val script = Path.join(tmp, "greet.sh")
		assertOk(Fs.writeText(script, "#!/bin/sh\necho \"chmod-755-works:$1\"\n"))
		assertOk(Fs.chmod(script, 0o644))
		assertEq(assertOk(Fs.stat(script)).mode & 0o777, 0o644)
		assertOk(Fs.chmod(script, 0o755))
		assertEq(assertOk(Fs.stat(script)).mode & 0o777, 0o755)
		val execRes = assertOk(Process.run(List(script, "ok")))
		assertEq(execRes.stdout.trim, "chmod-755-works:ok")
	}
}

@test("Crypto.uuidV4 / uuidV7, authenticated AEAD encryption, and seeded Math.shuffle / sample")
def testCryptoUuidAeadAndMathSampling(): Unit = {
	val u4 = Crypto.uuidV4()
	val u7a = Crypto.uuidV7()
	Time.sleep(2)
	val u7b = Crypto.uuidV7()

	assertEq(u4.length, 36)
	assertEq(u7a.length, 36)
	assertEq(u4.charAt(14), '4')
	assertEq(u7a.charAt(14), '7')
	assertTrue("89ab".contains(u4.charAt(19).toString))
	assertTrue("89ab".contains(u7a.charAt(19).toString))
	// uuidV7 embeds 48-bit big-endian Unix millisecond timestamp => lexicographically time-ordered!
	assertTrue(u7a < u7b)

	// High-level XChaCha20-Poly1305 AEAD (Crypto.encrypt / decrypt / decryptString)
	val key = Crypto.randomBytes(32)
	val wrongKey = Crypto.randomBytes(32)
	val secret = "api_token=st_live_9876543210;scope=release:write"
	val aad = "tenant:stock-core"

	val ct1 = assertOk(Crypto.encrypt(key, secret, aad))
	val ct2 = assertOk(Crypto.encrypt(key, secret, aad))
	// Random 24-byte CSPRNG nonce makes identical plaintexts produce distinct ciphertexts
	assertNe(ct1, ct2)
	assertEq(ct1.length, 24 + secret.length + 16)
	assertEq(assertOk(Crypto.decryptString(key, ct1, aad)), secret)
	assertEq(assertOk(Crypto.decryptString(key, ct2, aad)), secret)

	// Wrong key, wrong AAD, or 1-bit ciphertext tamper MUST fail authentication
	assertTrue(Crypto.decrypt(wrongKey, ct1, aad).isErr)
	assertTrue(Crypto.decrypt(key, ct1, "tenant:wrong").isErr)
	val tampered = ct1.clone()
	tampered.writeU8(30, tampered.readU8(30) ^ 0x01)
	assertTrue(Crypto.decrypt(key, tampered, aad).isErr)

	// Deterministic explicit-nonce AEADs: XChaCha20-Poly1305, ChaCha20-Poly1305, and AES-256-GCM
	val nonce24 = Bytes.alloc(24, 7)
	val nonce12 = Bytes.alloc(12, 9)
	val xSealed = assertOk(Crypto.xchacha20Poly1305Seal(key, nonce24, "xchacha-msg", aad))
	assertEq(assertOk(Crypto.xchacha20Poly1305Open(key, nonce24, xSealed, aad)).toUtf8, "xchacha-msg")

	val cSealed = assertOk(Crypto.chacha20Poly1305Seal(key, nonce12, "chacha-msg", aad))
	assertEq(assertOk(Crypto.chacha20Poly1305Open(key, nonce12, cSealed, aad)).toUtf8, "chacha-msg")

	val gSealed = assertOk(Crypto.aes256GcmSeal(key, nonce12, "aes-256-gcm-msg", aad))
	assertEq(assertOk(Crypto.aes256GcmOpen(key, nonce12, gSealed, aad)).toUtf8, "aes-256-gcm-msg")
	val gBad = gSealed.clone()
	gBad.writeU8(0, gBad.readU8(0) ^ 0x80)
	assertTrue(Crypto.aes256GcmOpen(key, nonce12, gBad, aad).isErr)

	// Seeded Math.shuffle & Math.sample
	val deck = (1 to 20).toList
	Math.setSeed(20261220)
	val shuf1 = Math.shuffle(deck)
	val pickOne1 = Math.sample(deck)
	val pickFive1 = Math.sample(deck, 5)

	Math.setSeed(20261220)
	val shuf2 = Math.shuffle(deck)
	val pickOne2 = Math.sample(deck)
	val pickFive2 = Math.sample(deck, 5)

	assertEq(shuf1, shuf2)
	assertNe(shuf1, deck)
	assertEq(shuf1.sorted, deck)
	assertEq(pickOne1, pickOne2)
	assertTrue(deck.contains(assertSome(pickOne1)))
	assertEq(pickFive1, pickFive2)
	assertEq(pickFive1.length, 5)
	assertEq(pickFive1.distinct.length, 5)
	assertNone(Math.sample(List.empty[Int]))
	assertEq(Math.sample(deck, 0), List.empty[Int])
}
