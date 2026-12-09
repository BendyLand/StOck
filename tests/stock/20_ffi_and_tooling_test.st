import std.test.*
import std.ffi.{Ffi, DynLib, FfiFn, CPtr}

@test("std.ffi: libc string/memory/integer C ABI calls via bind, direct apply, and one-shot call")
def testFfiLibcCalls(): Unit =
	val libcRes = Ffi.libc()
	assertTrue(libcRes.isOk)
	val libc = libcRes.getOrElse(null)
	defer libc.close()

	assertFalse(libc.isClosed)
	assertTrue(libc.path.length > 0)
	assertTrue(Ffi.sizeofPtr >= 4)
	assertTrue(Ffi.ext.length >= 2)

	val strlenFn = libc.bind("strlen", List("cstring"), "usize").getOrElse(null)
	assertEq(strlenFn.name, "strlen")
	assertEq(strlenFn.arity, 1)
	assertFalse(strlenFn.address.isNull)

	// Direct function application `fn(arg)` and `.call(arg)`
	assertEq(strlenFn("hello StOck"), Ok(11))
	assertEq(strlenFn.call(""), Ok(0))
	assertEq(strlenFn.callList(List("abcdef")), Ok(6))

	val absFn = libc.bind("abs", List("i32"), "i32").getOrElse(null)
	assertEq(absFn(-12345), Ok(12345))
	assertEq(absFn(99), Ok(99))

	// Passing StOck `Bytes` buffers directly as C `ptr` arguments to `memcmp`
	val memcmpFn = libc.bind("memcmp", List("ptr", "ptr", "usize"), "i32").getOrElse(null)
	val bA = Bytes.fromHex("deadbeef").getOrElse(Bytes.empty)
	val bB = Bytes.fromHex("deadbeef").getOrElse(Bytes.empty)
	val bC = Bytes.fromHex("deadc0de").getOrElse(Bytes.empty)
	assertEq(memcmpFn(bA, bB, 4), Ok(0))
	val diffRes = memcmpFn(bA, bC, 4)
	assertTrue(diffRes.isOk)
	assertNe(diffRes, Ok(0))

	// One-shot `DynLib.call`
	val oneShot = libc.call("strlen", List("cstring"), "usize", List("one-shot"))
	assertEq(oneShot, Ok(8))

@test("std.ffi: libm floating-point f64 C ABI calls (sqrt, cos, pow)")
def testFfiLibmFloatingPoint(): Unit =
	val libm = Ffi.libm().getOrElse(null)
	defer libm.close()

	val sqrtFn = libm.bind("sqrt", List("f64"), "f64").getOrElse(null)
	val cosFn = libm.bind("cos", List("f64"), "f64").getOrElse(null)
	val powFn = libm.bind("pow", List("f64", "f64"), "f64").getOrElse(null)

	val s = sqrtFn(144.0).getOrElse(0.0)
	assertApprox(s, 12.0, 1e-9)

	val c = cosFn(0.0).getOrElse(0.0)
	assertApprox(c, 1.0, 1e-9)

	val p = powFn(2.0, 10.0).getOrElse(0.0)
	assertApprox(p, 1024.0, 1e-9)

@test("std.ffi: CPtr typed reads/writes, pointer arithmetic, memcpy, withBuffer, and withCString")
def testFfiCPtrMemoryOperations(): Unit =
	assertTrue(Ffi.nullPtr.isNull)
	assertFalse(Ffi.nullPtr.nonNull)
	assertEq(Ffi.nullPtr.address, 0)

	val computed = Ffi.withBuffer(32, buf => {
		assertTrue(buf.nonNull)
		buf.writeI8(0, -17)
		buf.writeU8(1, 250)
		buf.writeI16(2, -3200)
		buf.writeU16(4, 60000)
		buf.writeI32(8, -123456789)
		buf.writeU32(12, 3000000000)
		buf.writeI64(16, 900000000000L)
		buf.writeF64(24, 3.125)

		assertEq(buf.readI8(0), -17)
		assertEq(buf.readU8(1), 250)
		assertEq(buf.readI16(2), -3200)
		assertEq(buf.readU16(4), 60000)
		assertEq(buf.readI32(8), -123456789)
		assertEq(buf.offset(8).readI32(), -123456789)
		assertEq(buf.readU32(12), 3000000000)
		assertEq(buf.readI64(16), 900000000000L)
		assertApprox(buf.readF64(24), 3.125, 1e-9)
		42
	})
	assertEq(computed, 42)

	// Manual alloc / memcpy / readBytes / free (double-free safe)
	val src = Ffi.alloc(8)
	val dst = Ffi.alloc(8)
	src.writeBytes(Bytes.fromUtf8("StOckFFI"))
	Ffi.memcpy(dst, src, 8)
	assertEq(dst.readBytes(8).toUtf8, "StOckFFI")
	assertEq(dst.readBytes(5, 3).toUtf8, "FFI")
	Ffi.free(src)
	Ffi.free(dst)
	assertTrue(src.isNull)
	assertTrue(dst.isNull)
	// Second free on zeroed handle is a safe no-op
	Ffi.free(src)

	val roundtrip = Ffi.withCString("hello from C heap", p => {
		val libc = Ffi.libc().getOrElse(null)
		defer libc.close()
		val strlenFn = libc.bind("strlen", List("ptr"), "usize").getOrElse(null)
		val n = strlenFn(p).getOrElse(-1)
		s"${p.readCString()}:$n"
	})
	assertEq(roundtrip, "hello from C heap:17")

@test("std.ffi: graceful Result errors on missing libraries, missing symbols, arity mismatch, and closed DynLib")
def testFfiErrorHandlingAndClosedSafety(): Unit =
	val badLib = Ffi.open("/nonexistent/path/libdefinitely_missing_stock_ffi.so")
	assertTrue(badLib.isErr)

	val libc = Ffi.libc().getOrElse(null)
	assertTrue(libc.symbol("__nonexistent_symbol_xyz_999__").isErr)
	assertTrue(libc.bind("__nonexistent_symbol_xyz_999__", List("i32"), "i32").isErr)
	assertTrue(libc.bind("strlen", List("not_a_c_type"), "usize").isErr)

	val strlenFn = libc.bind("strlen", List("cstring"), "usize").getOrElse(null)
	// Arity mismatch returns Err(...) cleanly without crashing
	assertTrue(strlenFn.call("a", "b").isErr)

	// Closing parent DynLib prevents subsequent FfiFn invocations cleanly
	libc.close()
	assertTrue(libc.isClosed)
	assertTrue(strlenFn("after close").isErr)
