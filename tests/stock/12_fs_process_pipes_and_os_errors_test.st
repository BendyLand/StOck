import std.test.*

@test("Process.run streams 256 KiB (>4x OS pipe buffer) through stdin/stdout without deadlock")
def testLarge256KiBPipeStreaming(): Unit =
	// 64 bytes per line * 4,096 lines = 262,144 bytes (256 KiB)
	val line64 = "0123456789abcdef0123456789ABCDEF0123456789abcdef0123456789ABCDE\n"
	assertEq(line64.length, 64)
	val payload256k = line64.repeat(4096)
	assertEq(payload256k.length, 262144)

	val res = assertOk(Process.run(List("cat"), stdin = payload256k))
	assertEq(res.exitCode, 0)
	assertEq(res.stdout.length, 262144)
	assertTrue(res.stdout.startsWith(line64))
	assertTrue(res.stdout.endsWith(line64))
	assertEq(res.stdout, payload256k)

@test("real OS calls produce typed IoError variants (NotFound, AlreadyExists, Closed)")
def testRealOsIoErrorVariants(): Unit =
	val tmpDir = assertOk(Fs.createTempDir("stock-ioerr-"))
	defer Fs.removeAll(tmpDir)

	val missingFile = Path.join(tmpDir, "missing.txt")
	val openErr = assertErr(Fs.open(missingFile, "r"))
	assertEq(openErr.kind, "NotFound")

	val subDir = Path.join(tmpDir, "existing_dir")
	assertOk(Fs.mkdir(subDir))
	val mkdirDupErr = assertErr(Fs.mkdir(subDir))
	assertEq(mkdirDupErr.kind, "AlreadyExists")

	val validFile = Path.join(tmpDir, "sample.txt")
	assertOk(Fs.writeString(validFile, "hello"))
	val fh = assertOk(Fs.open(validFile, "r"))
	assertOk(fh.close())
	assertTrue(fh.isClosed)
	val closedReadErr = assertErr(fh.readString())
	assertEq(closedReadErr.kind, "Closed")

	val missingBin = Process.run(List(Path.join(tmpDir, "no_such_executable_bin")))
	assertTrue(missingBin.isErr)

@test("Fs.walkDir, Fs.glob, symlinks, lstat vs stat, and canonicalize")
def testWalkDirGlobAndSymlinks(): Unit =
	val tmpDir = assertOk(Fs.createTempDir("stock-walk-sym-"))
	defer Fs.removeAll(tmpDir)

	val subA = Path.join(tmpDir, "a")
	val subB = Path.join(tmpDir, "a/b")
	assertOk(Fs.mkdirAll(subB))

	val f1 = Path.join(tmpDir, "root.txt")
	val f2 = Path.join(subA, "one.txt")
	val f3 = Path.join(subB, "two.log")
	assertOk(Fs.writeString(f1, "r"))
	assertOk(Fs.writeString(f2, "1"))
	assertOk(Fs.writeString(f3, "2"))

	val walked = assertOk(Fs.walkDir(tmpDir))
	assertTrue(walked.length >= 5)

	val txtGlob = assertOk(Fs.glob(Path.join(subA, "*.txt")))
	assertEq(txtGlob.length, 1)
	assertTrue(txtGlob.head.endsWith("one.txt"))

	// Symlink creation, readLink, lstat vs stat, canonicalize
	val linkPath = Path.join(tmpDir, "link_to_one.txt")
	assertOk(Fs.symlink(f2, linkPath))
	assertTrue(Fs.isSymlink(linkPath))
	assertEq(assertOk(Fs.readLink(linkPath)), f2)

	val linfo = assertOk(Fs.lstat(linkPath))
	val sinfo = assertOk(Fs.stat(linkPath))
	assertTrue(linfo.isSymlink)
	assertTrue(sinfo.isFile)
	assertEq(assertOk(Fs.canonicalize(linkPath)), assertOk(Fs.canonicalize(f2)))

@test("ChildProcess.tryWait polling, Time.sleepMs, ChildProcess.kill, and ANSI styled output")
def testChildProcessKillTryWaitAndAnsiStyling(): Unit =
	val t0 = Time.monoMillis()
	Time.sleepMs(12)
	val elapsed = Time.monoMillis() - t0
	assertTrue(elapsed >= 8.0)

	val sleeper = assertOk(Process.spawn(List("sh", "-c", "sleep 10")))
	assertTrue(sleeper.pid > 0)

	// Process should still be running immediately after spawn
	val poll = assertOk(sleeper.tryWait())
	assertNone(poll)

	// Terminate child and wait cleanly
	assertOk(sleeper.kill())
	val _ = sleeper.wait()

	// ANSI styling helpers on StdOut buffer
	val styled = StdOut.styled("PASS", "green", "bold")
	assertTrue(styled.contains("PASS"))
	assertTrue(styled.contains("\u001b["))

	val buf = StdOut.buffer()
	buf.printlnStyled("alert", "red")
	assertTrue(buf.output.contains("alert"))
