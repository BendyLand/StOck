import std.test.*

class TempGraph(val label: String, val payload: List[Int]):
	var peer: TempGraph = this

@test("in-memory StdIn scanner and StdOut buffered formatting")
def testBufferedStdIo(): Unit =
	val reader = StdIn.fromString("42 3.25 tok\ntrue\nhello world\n")
	assertEq(reader.nextInt(), 42)
	assertApprox(reader.nextDouble(), 3.25, 1e-9)
	assertEq(reader.readWord(), "tok")
	val _ = reader.readLine()
	assertTrue(reader.readBoolean())
	assertEq(reader.readLine(), "hello world")
	assertTrue(reader.eof)

	val out = StdOut.buffer()
	out.printf("%s=%04d", "port", 80)
	out.println("!")
	assertEq(out.output, "port=0080!\n")

@test("Path normalization, joining, extension replacement, relative paths, and glob match")
def testPathOperations(): Unit =
	val joined = Path.join("/var/lib", "stock", "../cache/build.star")
	assertEq(joined, "/var/lib/cache/build.star")
	assertEq(Path.dir(joined), "/var/lib/cache")
	assertEq(Path.base(joined), "build.star")
	assertEq(Path.stem(joined), "build")
	assertEq(Path.ext(joined), ".star")
	assertEq(Path.withExt(joined, ".st"), "/var/lib/cache/build.st")
	assertTrue(Path.isAbsolute("/var/lib"))
	assertEq(assertOk(Path.rel("/a/b", "/a/b/c/file.st")), "c/file.st")
	assertTrue(Path.match("*.st", "01_suite.st"))

@test("Fs atomic file/dir operations, streaming File handles with SeekFrom, and defer cleanup")
def testFilesystemAndFileStreams(): Unit =
	val tmpDir = assertOk(Fs.createTempDir("stock-lang-suite-"))
	defer Fs.removeAll(tmpDir)

	assertTrue(Fs.isDir(tmpDir))

	val notesPath = Path.join(tmpDir, "sub/notes.txt")
	assertOk(Fs.mkdirAll(Path.dir(notesPath)))
	assertOk(Fs.writeString(notesPath, "alpha\nbeta\n"))
	assertOk(Fs.appendString(notesPath, "gamma\n"))

	assertEq(assertOk(Fs.readLines(notesPath)), List("alpha", "beta", "gamma"))

	val st = assertOk(Fs.stat(notesPath))
	assertTrue(st.isFile && st.size > 0)

	val copyPath = Path.join(tmpDir, "sub/notes_copy.txt")
	assertOk(Fs.copy(notesPath, copyPath))
	assertEq(assertOk(Fs.readString(copyPath)), "alpha\nbeta\ngamma\n")

	// Streaming File seek + partial overwrite + readback
	val fh = assertOk(Fs.open(copyPath, "r+"))
	defer fh.close()
	assertEq(assertOk(fh.seek(6, SeekFrom.Start)), 6L)
	assertEq(assertOk(fh.tell()), 6L)
	assertOk(fh.write("BETA"))
	assertOk(fh.flush())
	assertEq(assertOk(fh.seek(0, SeekFrom.Start)), 0L)
	assertEq(assertOk(fh.readLines()), List("alpha", "BETA", "gamma"))

	// Missing file returns structured Err(IoError)
	val missing = Fs.readString(Path.join(tmpDir, "does_not_exist.txt"))
	assertTrue(missing.isErr)

@test("Sys environment round-trip and host runtime metadata")
def testSysModule(): Unit =
	val key = "STOCK_LANG_TEST_ENV_KEY"
	assertOk(Sys.setEnv(key, "verified_123"))
	defer Sys.unsetEnv(key)

	assertEq(Sys.env(key), Some("verified_123"))
	assertEq(Sys.envOrElse(key, "fallback"), "verified_123")
	assertTrue(Sys.cpuCount >= 1)
	assertTrue(Sys.pid > 0)
	assertTrue(Sys.os.length > 0)
	assertTrue(assertOk(Sys.cwd).length > 0)

@test("Process.run and piped ChildProcess stdin/stdout communication")
def testSubprocesses(): Unit =
	val echoRes = assertOk(Process.run(List("sh", "-c", "printf 'hello-proc'")))
	assertEq(echoRes.exitCode, 0)
	assertEq(echoRes.stdout, "hello-proc")

	val child = assertOk(Process.spawn(List("sh", "-c", "tr 'a-z' 'A-Z'")))
	val inPipe = child.stdin
	val outPipe = child.stdout
	assertOk(inPipe.write("stock pipes work\n"))
	inPipe.close()
	val transformed = assertOk(outPipe.readString())
	outPipe.close()
	assertEq(assertOk(child.wait()), 0)
	assertEq(transformed, "STOCK PIPES WORK\n")

@test("Time monotonic measurement and DateTime ISO-8601 round-trip")
def testTimeAndDateTime(): Unit =
	val t0 = Time.monoNanos
	val (computed, elapsedNs) = Time.measure(() => (1 to 100).toList.sum)
	val t1 = Time.monoNanos
	assertEq(computed, 5050)
	assertTrue(elapsedNs >= 0L && t1 >= t0)

	val dt = assertOk(DateTime.of(2026, 12, 6, 21, 30, 45, 123, 0))
	assertTrue(DateTime.of(2026, 2, 30, 0, 0, 0).isErr)
	val iso = dt.toIso8601
	assertEq(iso, "2026-12-06T21:30:45.123Z")
	val parsed = assertOk(DateTime.parseIso8601(iso))
	assertEq(parsed.unixMillis, dt.unixMillis)

@test("garbage collector preserves live closures and cyclic graphs across churn")
def testGarbageCollectorReachability(): Unit =
	val anchorA = TempGraph("anchor-a", List(10, 20, 30))
	val anchorB = TempGraph("anchor-b", List(40, 50))
	anchorA.peer = anchorB
	anchorB.peer = anchorA

	var retained = 0
	val bump: Int => Int = d =>
		retained += d
		retained

	// Allocate thousands of short-lived cyclic objects, lists, and strings to trigger multiple GC cycles
	for i <- 1 to 2500 do
		val eph1 = TempGraph(s"tmp-$i", List(i, i + 1, i + 2))
		val eph2 = TempGraph("pair", List(i * 2))
		eph1.peer = eph2
		eph2.peer = eph1
		if i % 500 == 0 then
			bump(1)

	assertEq(retained, 5)
	assertEq(anchorA.peer.label, "anchor-b")
	assertEq(anchorB.peer.payload, List(10, 20, 30))
