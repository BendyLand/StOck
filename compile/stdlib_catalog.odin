package compile

import "core:fmt"
import "core:mem"
import "core:strings"

import tok "../tokens"
import "../utils"

// ============================================================================
// Built-in StOck Standard Library Catalog (Signatures, Return Types & Docs)
// ============================================================================

StdMemberInfo :: struct {
	name:      string,
	is_method: bool,
	params:    string, // e.g. "(path: String)" or "" for parameterless/field
	ret_type:  string, // e.g. "Result[String, IoError]"
	signature: string, // e.g. "def readText(path: String): Result[String, IoError]"
	doc:       string,
}

StdModuleDoc :: struct {
	name:        string,
	import_path: string,
	signature:   string,
	doc:         string,
}

STDLIB_IMPORT_MODULES := [?]StdModuleDoc{
	{"std.io", "std.io", "module std.io", "Standard I/O streams (StdIn, StdOut, StdErr) and ANSI Console utilities."},
	{"std.fs", "std.fs", "module std.fs", "Filesystem operations (Fs, File, SeekFrom, FileStat, DirEntry)."},
	{"std.path", "std.path", "module std.path", "Comptime-safe lexical path joining, normalization, extensions, and glob matching."},
	{"std.collections", "std.collections", "module std.collections", "Immutable and mutable sequences, deques, priority queues, hash maps, and sets."},
	{"std.text", "std.text", "module std.text", "Text manipulation and mutable StringBuilder."},
	{"std.bytes", "std.bytes", "module std.bytes", "Dense byte buffer (Bytes), hex/UTF-8 codecs, and binary readers/writers."},
	{"std.regex", "std.regex", "module std.regex", "Regular expression compilation, matching, capture groups, replacement, and splitting."},
	{"std.math", "std.math", "module std.math", "Mathematical constants, trigonometry, rounding, number theory, and bit intrinsics."},
	{"std.os", "std.os", "module std.os", "Process arguments, environment variables, working directory, and host system info (Sys)."},
	{"std.process", "std.process", "module std.process", "Blocking subprocess execution and piped ChildProcess management (Process)."},
	{"std.time", "std.time", "module std.time", "Monotonic timers, epoch clocks, Duration values, sleeping, and ISO-8601 DateTime calendar math."},
	{"std.net", "std.net", "module std.net", "DNS resolution, TCP client/server streams & listeners, TLS 1.3 client streams, UDP sockets, and Unix domain sockets (Net)."},
	{"std.http", "std.http", "module std.http", "HTTP/1.1 & HTTPS client and local HTTP/1.1 server (Http, HttpRequest, HttpResponse, HttpServer) with transparent gzip/deflate decoding."},
	{"std.compress", "std.compress", "module std.compress", "Zero-dependency RFC 1951 DEFLATE, RFC 1950 Zlib, and RFC 1952 Gzip compression and decompression (Gzip, Zlib, Deflate)."},
	{"std.archive", "std.archive", "module std.archive", "Zero-dependency USTAR/PAX Tar (.tar, .tar.gz) and PKZIP (.zip) archive creation, inspection, and safe extraction (Tar, TarEntry, Zip, ZipEntry)."},
	{"std.json", "std.json", "module std.json", "RFC 8259 JSON ADT, parser, pretty-printer, and symmetric typed Json.encode / Json.decode[T] codec."},
	{"std.csv", "std.csv", "module std.csv", "RFC 4180 CSV parser and formatter (row lists and header-keyed maps)."},
	{"std.toml", "std.toml", "module std.toml", "TOML v1.0 configuration parser, serializer, and symmetric typed Toml.encode / Toml.decode[T] codec."},
	{"std.encoding", "std.encoding", "module std.encoding", "RFC 4648 Base64 and RFC 3986 URL percent/query encoding & parsing (Base64, Url)."},
	{"std.cli", "std.cli", "module std.cli", "Schemaless and declarative CLI argument parser with typed options, subcommands, and --help generation (Cli, Args)."},
	{"std.crypto", "std.crypto", "module std.crypto", "OS CSPRNG randomness, CRC32/Adler32 checksums, SHA-2/SHA-3/BLAKE2b/BLAKE3 digests, and HMACs (Crypto)."},
	{"std.concurrent", "std.concurrent", "module std.concurrent", "Multi-core parallel worker-VM Tasks/Futures, bounded/unbounded/rendezvous MPMC Channels, and non-blocking I/O Poll multiplexing."},
	{"std.sync", "std.sync", "module std.sync", "Thread-safe mutual exclusion locks (Mutex) and 64-bit atomic integers (AtomicInt)."},
	{"std.signal", "std.signal", "module std.signal", "Async-signal-safe OS signal trapping, callbacks, polling, and delivery (Signal)."},
	{"std.ffi", "std.ffi", "module std.ffi", "Cross-platform C dynamic library loader (dlopen/dlsym), C-ABI call trampoline, and raw C memory pointer helpers (Ffi, DynLib, FfiFn, CPtr)."},
	{"std.result", "std.result", "module std.result", "Result[T, E] combinators and recoverable error types."},
	{"std.errors", "std.errors", "module std.errors", "Structured IoError and NetError ADTs."},
	{"std.test", "std.test", "module std.test", "Native @test assertions (Assert: assertEq, assertNe, assertApprox, assertSome, assertOk, fail)."},
}

PRELUDE_FUNCTIONS := [?]StdMemberInfo{
	{"println", true, "(value: Any)", "Unit", "def println(value: Any): Unit", "Prints a value followed by a newline to standard output."},
	{"print", true, "(value: Any)", "Unit", "def print(value: Any): Unit", "Prints a value to standard output without a trailing newline."},
	{"printf", true, "(fmt: String, args: Any*)", "Unit", "def printf(fmt: String, args: Any*): Unit", "Formats and prints values to standard output."},
	{"eprintln", true, "(value: Any)", "Unit", "def eprintln(value: Any): Unit", "Prints a value followed by a newline to standard error."},
	{"eprint", true, "(value: Any)", "Unit", "def eprint(value: Any): Unit", "Prints a value to standard error without a trailing newline."},
	{"eprintf", true, "(fmt: String, args: Any*)", "Unit", "def eprintf(fmt: String, args: Any*): Unit", "Formats and prints values to standard error."},
	{"readLine", true, "()", "Option[String]", "def readLine(): Option[String]", "Reads the next line from standard input, or None on EOF."},
	{"assert", true, "(cond: Boolean, msg: String = \"\")", "Unit", "def assert(cond: Boolean, msg: String = \"\"): Unit", "Aborts execution if cond is false, displaying the optional failure message."},
	{"assertEq", true, "(actual: T, expected: T, msg: String = \"\")", "Unit", "def assertEq[T](actual: T, expected: T, msg: String = \"\"): Unit", "Fails the active @test (or aborts) if actual != expected under deep structural equality."},
	{"assertNe", true, "(actual: T, unexpected: T, msg: String = \"\")", "Unit", "def assertNe[T](actual: T, unexpected: T, msg: String = \"\"): Unit", "Fails the active @test (or aborts) if actual == unexpected."},
	{"assertTrue", true, "(cond: Boolean, msg: String = \"\")", "Unit", "def assertTrue(cond: Boolean, msg: String = \"\"): Unit", "Fails the active @test (or aborts) if cond is false."},
	{"assertFalse", true, "(cond: Boolean, msg: String = \"\")", "Unit", "def assertFalse(cond: Boolean, msg: String = \"\"): Unit", "Fails the active @test (or aborts) if cond is true."},
	{"assertApprox", true, "(actual: Double, expected: Double, eps: Double = 1e-9)", "Unit", "def assertApprox(actual: Double, expected: Double, eps: Double = 1e-9): Unit", "Fails the active @test (or aborts) if |actual - expected| > eps."},
	{"assertSome", true, "(opt: Option[T])", "T", "def assertSome[T](opt: Option[T]): T", "Asserts that opt is Some(v) and returns v."},
	{"assertNone", true, "(opt: Option[T])", "Unit", "def assertNone[T](opt: Option[T]): Unit", "Asserts that opt is None."},
	{"assertOk", true, "(res: Result[T, E])", "T", "def assertOk[T, E](res: Result[T, E]): T", "Asserts that res is Ok(v) and returns v."},
	{"assertErr", true, "(res: Result[T, E])", "E", "def assertErr[T, E](res: Result[T, E]): E", "Asserts that res is Err(e) and returns e."},
	{"fail", true, "(msg: String = \"Test failed\")", "Unit", "def fail(msg: String = \"Test failed\"): Nothing", "Unconditionally fails the active @test (or aborts) with msg."},
	{"Some", true, "(value: T)", "Option[T]", "case Some[T](value: T): Option[T]", "Constructs a present Option[T] wrapping value."},
	{"None", false, "", "Option[Any]", "case None: Option[Nothing]", "Represents an absent Option value."},
	{"Ok", true, "(value: T)", "Result[T, E]", "case Ok[T, E](value: T): Result[T, E]", "Constructs a successful Result[T, E] wrapping value."},
	{"Err", true, "(error: E)", "Result[T, E]", "case Err[T, E](error: E): Result[T, E]", "Constructs a failed Result[T, E] wrapping error."},
	{"List", true, "(elems: T*)", "List[T]", "def List[T](elems: T*): List[T]", "Constructs an immutable linked List[T] from elements."},
	{"Array", true, "(elems: T*)", "Array[T]", "def Array[T](elems: T*): Array[T]", "Constructs a contiguous mutable Array[T] from elements."},
	{"Map", true, "(entries: (K, V)*)", "Map[K, V]", "def Map[K, V](entries: (K, V)*): Map[K, V]", "Constructs an immutable structural hash Map[K, V] from key-value pairs (e.g. Map(\"a\" -> 1))."},
	{"Set", true, "(elems: T*)", "Set[T]", "def Set[T](elems: T*): Set[T]", "Constructs an immutable structural hash Set[T] from elements."},
	{"Iterator", true, "(elems: T*)", "Iterator[T]", "def Iterator[T](elems: T*): Iterator[T]", "Constructs a lazy streaming Iterator[T] over elements."},
}

STDLIB_MODULE_DOCS := [?]StdModuleDoc{
	{"Fs", "std.fs", "object Fs", "Filesystem reading, writing, streaming File handles, directory traversal, and file metadata."},
	{"Path", "std.path", "object Path", "Comptime-safe lexical path joining, normalization, parent/basename extraction, and glob matching."},
	{"Math", "std.math", "object Math", "Mathematical constants (PI, E, TAU), trigonometry, rounding, number theory, and bitwise intrinsics."},
	{"Sys", "std.os", "object Sys", "CLI arguments, environment variables, working directory, standard paths, and host OS metadata."},
	{"Process", "std.process", "object Process", "Subprocess execution (Process.run, Process.shell) and piped ChildProcess spawning."},
	{"Time", "std.time", "object Time", "Monotonic high-resolution timers, Unix epoch clocks, Time.measure / measureDuration, and thread sleep."},
	{"DateTime", "std.time", "object DateTime", "Comptime-safe UTC/offset date-time construction, ISO-8601 & custom pattern parsing/formatting, and calendar arithmetic."},
	{"Duration", "std.time", "object Duration", "Signed nanosecond-precision time span with ISO-8601 & human duration parsing, formatting, and arithmetic."},
	{"ULong", "std.math", "object ULong", "Unsigned 64-bit integer operations (u64 range 0..18446744073709551615, unsigned comparison, division, radix formatting, and ordering)."},
	{"Crypto", "std.crypto", "object Crypto", "OS CSPRNG randomBytes/uuidV4/uuidV7, CRC32/Adler32, SHA-256/384/512, SHA3-256, BLAKE2b, BLAKE3, HMAC, XChaCha20-Poly1305 / AES-256-GCM AEAD encryption, and constantTimeEquals."},
	{"Gzip", "std.compress", "object Gzip", "RFC 1952 Gzip compression, decompression, and convenience file readers/writers (compress, decompress, decompressString, readFile, readText, writeFile)."},
	{"Zlib", "std.compress", "object Zlib", "RFC 1950 Zlib compression and decompression with Adler-32 integrity verification (compress, decompress, decompressString)."},
	{"Deflate", "std.compress", "object Deflate", "Raw RFC 1951 DEFLATE stream compression and decompression (compress, decompress, decompressString)."},
	{"Tar", "std.archive", "object Tar", "USTAR & PAX Tar (.tar, .tar.gz) reader, writer, directory packer, and traversal-safe extractor."},
	{"TarEntry", "std.archive", "case class TarEntry / object TarEntry", "Tar archive entry record (path, data, mode, mtime, isDir) constructed via TarEntry(path, data, mode = 0o644) or Tar.read."},
	{"Zip", "std.archive", "object Zip", "PKZIP (.zip) reader, writer, directory packer, and traversal-safe extractor supporting STORE & DEFLATE with CRC-32 verification."},
	{"ZipEntry", "std.archive", "case class ZipEntry / object ZipEntry", "ZIP archive entry record (path, data, mode, crc32, compressedSize, size, isDir) constructed via ZipEntry(path, data, mode = 0o644) or Zip.read."},
	{"Base64", "std.encoding", "object Base64", "RFC 4648 standard and URL-safe Base64 encoder and decoder."},
	{"Url", "std.encoding", "object Url", "RFC 3986 URL parser (ParsedUrl), percent-encoding, and query-string codec."},
	{"Json", "std.json", "object Json", "Pattern-matchable JSON ADT (Null, Bool, Num, Str, Arr, Obj), RFC 8259 parser/serializer, and symmetric typed Json.encode / Json.decode[T]."},
	{"Csv", "std.csv", "object Csv", "RFC 4180 CSV parser and formatter with configurable delimiter and header-map mode."},
	{"Toml", "std.toml", "object Toml", "TOML v1.0 document parser, serializer, and symmetric typed Toml.encode / Toml.decode[T]."},
	{"Cli", "std.cli", "object Cli", "Declarative CLI specification builder (Cli.spec) and schemaless argument parser."},
	{"Args", "std.cli", "object Args", "CLI argument parser alias for Cli (Args.parseSys, Args.parse, Args.spec)."},
	{"Net", "std.net", "object Net", "Cross-platform DNS, TCP (TcpStream, TcpListener), TLS 1.3 (connectTls), UDP (UdpSocket), and Unix domain sockets (UnixStream, UnixListener) returning NetError."},
	{"Http", "std.http", "object Http", "HTTP/1.1 & HTTPS client (with transparent gzip/deflate decoding) and local HTTP/1.1 server (serve, serveOnce, serveListener, serveAsync)."},
	{"HttpResponse", "std.http", "case class HttpResponse / object HttpResponse", "HTTP/1.1 response record & server response builder (HttpResponse.ok, text, html, json, bytes, status, notFound, badRequest, redirect, withHeader)."},
	{"Task", "std.concurrent", "object Task", "Spawns isolated multi-core worker-VM threads (Task.spawn, Task.all, Task.firstCompleted, Task.parMap, Task.parForeach)."},
	{"Future", "std.concurrent", "object Future", "Asynchronous computation handle companion (Future.spawn, Future.resolved, Future.all, Future.race)."},
	{"Channel", "std.concurrent", "object Channel", "Thread-safe MPMC message channel companion (Channel.unbounded, Channel.bounded, Channel.rendezvous, Channel.select)."},
	{"Mutex", "std.sync", "object Mutex", "Mutual exclusion lock companion (Mutex(), Mutex.withLock)."},
	{"AtomicInt", "std.sync", "object AtomicInt", "Lock-free 64-bit atomic integer companion (AtomicInt(initial))."},
	{"Poll", "std.concurrent", "object Poll", "Non-blocking readiness multiplexer across File pipes and TcpStream / TcpListener / UdpSocket handles (Poll.readable, Poll.writable)."},
	{"Signal", "std.signal", "object Signal", "Async-signal-safe OS signal trapping, callback registration, polling, waiting, and delivery (SIGINT, SIGTERM, SIGHUP, SIGUSR1, SIGUSR2, ...)."},
	{"Ffi", "std.ffi", "object Ffi", "Cross-platform C dynamic library loader, C-ABI function bindings, and raw C pointer/buffer helpers (Ffi.open, Ffi.libc, Ffi.libm, Ffi.alloc, Ffi.withBuffer, Ffi.withCString)."},
	{"NetError", "std.errors", "enum NetError", "Typed network/HTTP error ADT (ConnectionRefused, TimedOut, DnsFailed, TlsFailed, InvalidUrl, ProtocolError, Closed, ...)."},
	{"IoError", "std.errors", "enum IoError", "Typed filesystem/process error ADT (NotFound, PermissionDenied, AlreadyExists, InvalidInput, ...)."},
	{"Regex", "std.regex", "object Regex", "Regular expression compilation, matching, capture extraction, replacement, and splitting."},
	{"Bytes", "std.bytes", "object Bytes", "Dense u8 byte buffer construction, hex/UTF-8 encoding, and binary data utilities."},
	{"StringBuilder", "std.text", "object StringBuilder", "Growable UTF-8 string builder for efficient incremental text assembly."},
	{"ArrayBuffer", "std.collections", "object ArrayBuffer", "Growable mutable sequence backed by a contiguous array."},
	{"Deque", "std.collections", "object Deque", "Double-ended ring-buffer queue supporting O(1) front/back push and pop."},
	{"PriorityQueue", "std.collections", "object PriorityQueue", "Binary heap priority queue (min-heap, max-heap, or custom comparator)."},
	{"Iterator", "std.collections", "object Iterator", "Lazy, O(1)-memory streaming iterator sources, combinators, and terminal consumers."},
	{"View", "std.collections", "object View", "Alias for Iterator — lazy streaming collection view."},
	{"Ordering", "std.collections", "object Ordering", "Composable comparators (Ordering.by, Ordering.reverse, Ordering.natural) for sorted and PriorityQueue."},
	{"Map", "std.collections", "object Map", "Immutable structural hash map companion object."},
	{"MutableMap", "std.collections", "object MutableMap", "Mutable structural hash map companion object."},
	{"Set", "std.collections", "object Set", "Immutable structural hash set companion object."},
	{"MutableSet", "std.collections", "object MutableSet", "Mutable structural hash set companion object."},
	{"List", "std.collections", "object List", "Immutable singly-linked list companion object."},
	{"Array", "std.collections", "object Array", "Fixed-length mutable contiguous array companion object."},
	{"Option", "std.result", "enum Option[T]", "Optional value: Some(value) or None."},
	{"Result", "std.result", "enum Result[T, E]", "Recoverable outcome: Ok(value) or Err(error)."},
	{"StdIn", "std.io", "object StdIn", "Standard input line, token, and text readers."},
	{"StdOut", "std.io", "object StdOut", "Standard output writer and formatted output helpers."},
	{"StdErr", "std.io", "object StdErr", "Standard error writer and formatted output helpers."},
	{"Console", "std.io", "object Console", "Interactive console prompts and ANSI styling helpers."},
	{"Assert", "std.test", "object Assert", "Structural test assertions for @test suites."},
	{"SeekFrom", "std.fs", "enum SeekFrom", "File seek origin: SeekFrom.Start(pos), SeekFrom.Current(delta), or SeekFrom.End(delta)."},
	{"File", "std.fs", "class File / object File", "Streaming OS file or pipe handle opened via File(path, mode = \"r\"), File.open, Fs.open, Fs.withFile, or ChildProcess streams."},
	{"CliSpec", "std.cli", "class CliSpec / object CliSpec", "Declarative CLI parser builder constructed via CliSpec(name, description = \"\") or Cli.spec, supporting flags, typed options, positionals, subcommands, and automatic --help generation."},
	{"CPtr", "std.ffi", "class CPtr / object CPtr", "Raw 64-bit C memory pointer constructed via CPtr(address = 0), CPtr.nullPtr, CPtr.fromAddress, or Ffi.alloc, supporting pointer arithmetic and typed reads/writes."},
}

FILE_MODULE_MEMBERS := [?]StdMemberInfo{
	{"apply", true, "(path: String, mode: String = \"r\")", "Result[File, IoError]", "def File(path: String, mode: String = \"r\"): Result[File, IoError]", "Opens a streaming File handle with mode (\"r\", \"w\", \"wx\", \"a\", \"r+\", \"w+\", \"a+\")."},
	{"open", true, "(path: String, mode: String = \"r\")", "Result[File, IoError]", "def open(path: String, mode: String = \"r\"): Result[File, IoError]", "Opens a streaming File handle with mode (\"r\", \"w\", \"wx\", \"a\", \"r+\", \"w+\", \"a+\")."},
	{"withFile", true, "(path: String, mode: String = \"r\", fn: File => T)", "Result[T, IoError]", "def withFile[T](path: String, mode: String = \"r\", fn: File => T): Result[T, IoError]", "Opens a File handle, runs fn(file), and closes the handle before returning."},
}

CLI_SPEC_MODULE_MEMBERS := [?]StdMemberInfo{
	{"apply", true, "(name: String, description: String = \"\")", "CliSpec", "def CliSpec(name: String, description: String = \"\"): CliSpec", "Creates a declarative CLI parser specification builder."},
	{"spec", true, "(name: String, description: String = \"\")", "CliSpec", "def spec(name: String, description: String = \"\"): CliSpec", "Creates a declarative CLI parser specification builder."},
}

CPTR_MODULE_MEMBERS := [?]StdMemberInfo{
	{"apply", true, "(address: Int = 0)", "CPtr", "def CPtr(address: Int = 0): CPtr", "Constructs a CPtr from a 64-bit memory address (defaults to nullPtr when 0 or omitted)."},
	{"nullPtr", false, "", "CPtr", "val nullPtr: CPtr", "The null C pointer (address 0)."},
	{"fromAddress", true, "(addr: Int)", "CPtr", "def fromAddress(addr: Int): CPtr", "Wraps a raw integer memory address as a CPtr."},
}

FS_MODULE_MEMBERS := [?]StdMemberInfo{
	{"readString", true, "(path: String)", "Result[String, IoError]", "def readString(path: String): Result[String, IoError]", "Reads an entire UTF-8 text file into a String."},
	{"readText", true, "(path: String)", "Result[String, IoError]", "def readText(path: String): Result[String, IoError]", "Reads an entire UTF-8 text file into a String."},
	{"readBytes", true, "(path: String)", "Result[Bytes, IoError]", "def readBytes(path: String): Result[Bytes, IoError]", "Reads an entire file into a dense Bytes buffer."},
	{"readLines", true, "(path: String)", "Result[List[String], IoError]", "def readLines(path: String): Result[List[String], IoError]", "Reads all lines of a UTF-8 file into a List[String]."},
	{"lines", true, "(path: String)", "Result[Iterator[String], IoError]", "def lines(path: String): Result[Iterator[String], IoError]", "Opens a lazy streaming Iterator[String] of lines that auto-closes at EOF."},
	{"writeString", true, "(path: String, content: String)", "Result[Unit, IoError]", "def writeString(path: String, content: String): Result[Unit, IoError]", "Writes UTF-8 text to path, creating or truncating the file."},
	{"writeText", true, "(path: String, content: String)", "Result[Unit, IoError]", "def writeText(path: String, content: String): Result[Unit, IoError]", "Writes UTF-8 text to path, creating or truncating the file."},
	{"writeBytes", true, "(path: String, data: Bytes)", "Result[Unit, IoError]", "def writeBytes(path: String, data: Bytes): Result[Unit, IoError]", "Writes raw Bytes to path, creating or truncating the file."},
	{"appendString", true, "(path: String, content: String)", "Result[Unit, IoError]", "def appendString(path: String, content: String): Result[Unit, IoError]", "Appends UTF-8 text to path, creating the file if needed."},
	{"appendText", true, "(path: String, content: String)", "Result[Unit, IoError]", "def appendText(path: String, content: String): Result[Unit, IoError]", "Appends UTF-8 text to path, creating the file if needed."},
	{"appendBytes", true, "(path: String, data: Bytes)", "Result[Unit, IoError]", "def appendBytes(path: String, data: Bytes): Result[Unit, IoError]", "Appends raw Bytes to path, creating the file if needed."},
	{"open", true, "(path: String, mode: String = \"r\")", "Result[File, IoError]", "def open(path: String, mode: String = \"r\"): Result[File, IoError]", "Opens a streaming File handle with mode (\"r\", \"w\", \"wx\", \"a\", \"r+\", \"w+\", \"a+\")."},
	{"withFile", true, "(path: String, mode: String = \"r\", fn: File => T)", "Result[T, IoError]", "def withFile[T](path: String, mode: String = \"r\", fn: File => T): Result[T, IoError]", "Opens a File handle, runs fn(file), and closes the handle before returning."},
	{"exists", true, "(path: String)", "Boolean", "def exists(path: String): Boolean", "Returns true if path exists on the filesystem."},
	{"isFile", true, "(path: String)", "Boolean", "def isFile(path: String): Boolean", "Returns true if path exists and is a regular file."},
	{"isDir", true, "(path: String)", "Boolean", "def isDir(path: String): Boolean", "Returns true if path exists and is a directory."},
	{"stat", true, "(path: String)", "Result[FileStat, IoError]", "def stat(path: String): Result[FileStat, IoError]", "Queries metadata (size, timestamps, file type) for path."},
	{"listDir", true, "(path: String)", "Result[List[DirEntry], IoError]", "def listDir(path: String): Result[List[DirEntry], IoError]", "Lists entries directly inside directory path."},
	{"walkDir", true, "(path: String)", "Result[List[String], IoError]", "def walkDir(path: String): Result[List[String], IoError]", "Recursively walks directory path and returns discovered paths."},
	{"walkDirIter", true, "(path: String)", "Result[Iterator[String], IoError]", "def walkDirIter(path: String): Result[Iterator[String], IoError]", "Lazily streams directory paths depth-first without materializing the full tree."},
	{"glob", true, "(pattern: String)", "Result[List[String], IoError]", "def glob(pattern: String): Result[List[String], IoError]", "Finds filesystem paths matching a glob pattern."},
	{"mkdir", true, "(path: String)", "Result[Unit, IoError]", "def mkdir(path: String): Result[Unit, IoError]", "Creates a single directory at path."},
	{"mkdirAll", true, "(path: String)", "Result[Unit, IoError]", "def mkdirAll(path: String): Result[Unit, IoError]", "Creates path and all missing parent directories."},
	{"remove", true, "(path: String)", "Result[Unit, IoError]", "def remove(path: String): Result[Unit, IoError]", "Removes a file or empty directory at path."},
	{"removeAll", true, "(path: String)", "Result[Unit, IoError]", "def removeAll(path: String): Result[Unit, IoError]", "Recursively deletes a file or directory tree at path."},
	{"copy", true, "(src: String, dst: String)", "Result[Unit, IoError]", "def copy(src: String, dst: String): Result[Unit, IoError]", "Copies a file from src to dst."},
	{"rename", true, "(src: String, dst: String)", "Result[Unit, IoError]", "def rename(src: String, dst: String): Result[Unit, IoError]", "Renames or moves src to dst."},
	{"chmod", true, "(path: String, mode: Int)", "Result[Unit, IoError]", "def chmod(path: String, mode: Int): Result[Unit, IoError]", "Changes POSIX permissions on path (e.g. Fs.chmod(bin, 0o755))."},
	{"tempDir", true, "(prefix: String = \"stock-\")", "Result[String, IoError]", "def tempDir(prefix: String = \"stock-\"): Result[String, IoError]", "Creates a unique temporary directory and returns its path."},
}

PATH_MODULE_MEMBERS := [?]StdMemberInfo{
	{"separator", false, "", "Char", "val separator: Char", "Host OS path separator character ('/' or '\\\\')."},
	{"separatorStr", false, "", "String", "val separatorStr: String", "Host OS path separator as a 1-character String."},
	{"listSeparator", false, "", "Char", "val listSeparator: Char", "Host OS PATH-list separator character (':' or ';')."},
	{"join", true, "(parts: String*)", "String", "def join(parts: String*): String", "Joins path segments using normalized separators."},
	{"normalize", true, "(path: String)", "String", "def normalize(path: String): String", "Cleans redundant '.' and '..' segments from path (alias: clean)."},
	{"clean", true, "(path: String)", "String", "def clean(path: String): String", "Cleans redundant '.' and '..' segments from path."},
	{"dir", true, "(path: String)", "String", "def dir(path: String): String", "Returns the parent directory portion of path (alias: parent)."},
	{"parent", true, "(path: String)", "String", "def parent(path: String): String", "Returns the parent directory portion of path."},
	{"base", true, "(path: String)", "String", "def base(path: String): String", "Returns the final filename component of path (alias: fileName)."},
	{"fileName", true, "(path: String)", "String", "def fileName(path: String): String", "Returns the final filename component of path."},
	{"stem", true, "(path: String)", "String", "def stem(path: String): String", "Returns the filename without its final extension."},
	{"ext", true, "(path: String)", "String", "def ext(path: String): String", "Returns the file extension (including leading '.') or empty string (alias: extension)."},
	{"extension", true, "(path: String)", "String", "def extension(path: String): String", "Returns the file extension (including leading '.') or empty string."},
	{"withExt", true, "(path: String, ext: String)", "String", "def withExt(path: String, ext: String): String", "Replaces the extension of path with ext."},
	{"split", true, "(path: String)", "(String, String)", "def split(path: String): (String, String)", "Splits path into (dir, fileName)."},
	{"isAbs", true, "(path: String)", "Boolean", "def isAbs(path: String): Boolean", "Returns true if path is absolute (alias: isAbsolute)."},
	{"isAbsolute", true, "(path: String)", "Boolean", "def isAbsolute(path: String): Boolean", "Returns true if path is absolute."},
	{"relative", true, "(base: String, target: String)", "Result[String, String]", "def relative(base: String, target: String): Result[String, String]", "Computes a relative path from base to target (alias: rel)."},
	{"rel", true, "(base: String, target: String)", "Result[String, String]", "def rel(base: String, target: String): Result[String, String]", "Computes a relative path from base to target."},
	{"match", true, "(pattern: String, path: String)", "Boolean", "def match(pattern: String, path: String): Boolean", "Tests whether path matches lexical glob pattern."},
}

MATH_MODULE_MEMBERS := [?]StdMemberInfo{
	{"PI", false, "", "Double", "val PI: Double", "Ratio of a circle's circumference to its diameter (~3.141592653589793)."},
	{"E", false, "", "Double", "val E: Double", "Euler's number (~2.718281828459045)."},
	{"TAU", false, "", "Double", "val TAU: Double", "Full circle constant 2 * PI (~6.283185307179586)."},
	{"abs", true, "(x: T)", "T", "def abs[T <: Numeric](x: T): T", "Returns the absolute value of x, preserving Int, Long, or Double."},
	{"signum", true, "(x: T)", "T", "def signum[T <: Numeric](x: T): T", "Returns the sign of x (-1, 0, or 1), preserving Int, Long, or Double (alias: sign)."},
	{"min", true, "(a: T, b: T)", "T", "def min[T <: Numeric](a: T, b: T): T", "Returns the smaller of a and b, preserving Int, Long, or Double."},
	{"max", true, "(a: T, b: T)", "T", "def max[T <: Numeric](a: T, b: T): T", "Returns the larger of a and b, preserving Int, Long, or Double."},
	{"clamp", true, "(x: T, lo: T, hi: T)", "T", "def clamp[T <: Numeric](x: T, lo: T, hi: T): T", "Clamps x to the closed interval [lo, hi], preserving Int, Long, or Double."},
	{"sqrt", true, "(x: Double)", "Double", "def sqrt(x: Double): Double", "Returns the principal square root of x."},
	{"cbrt", true, "(x: Double)", "Double", "def cbrt(x: Double): Double", "Returns the cube root of x."},
	{"hypot", true, "(x: Double, y: Double)", "Double", "def hypot(x: Double, y: Double): Double", "Returns sqrt(x*x + y*y) without intermediate overflow."},
	{"pow", true, "(base: Double, exp: Double)", "Double", "def pow(base: Double, exp: Double): Double", "Raises base to the power exp."},
	{"powInt", true, "(base: Int, exp: Int)", "Int", "def powInt(base: Int, exp: Int): Int", "Raises integer base to non-negative integer power exp."},
	{"exp", true, "(x: Double)", "Double", "def exp(x: Double): Double", "Returns e raised to the power x."},
	{"log", true, "(x: Double)", "Double", "def log(x: Double): Double", "Returns the natural logarithm (base e) of x."},
	{"log2", true, "(x: Double)", "Double", "def log2(x: Double): Double", "Returns the base-2 logarithm of x."},
	{"log10", true, "(x: Double)", "Double", "def log10(x: Double): Double", "Returns the base-10 logarithm of x."},
	{"sin", true, "(x: Double)", "Double", "def sin(x: Double): Double", "Sine of angle x in radians."},
	{"cos", true, "(x: Double)", "Double", "def cos(x: Double): Double", "Cosine of angle x in radians."},
	{"tan", true, "(x: Double)", "Double", "def tan(x: Double): Double", "Tangent of angle x in radians."},
	{"asin", true, "(x: Double)", "Double", "def asin(x: Double): Double", "Arcsine of x in radians."},
	{"acos", true, "(x: Double)", "Double", "def acos(x: Double): Double", "Arccosine of x in radians."},
	{"atan", true, "(x: Double)", "Double", "def atan(x: Double): Double", "Arctangent of x in radians."},
	{"atan2", true, "(y: Double, x: Double)", "Double", "def atan2(y: Double, x: Double): Double", "Four-quadrant arctangent of (y, x) in radians."},
	{"floor", true, "(x: Double)", "Double", "def floor(x: Double): Double", "Largest integer value less than or equal to x."},
	{"ceil", true, "(x: Double)", "Double", "def ceil(x: Double): Double", "Smallest integer value greater than or equal to x."},
	{"round", true, "(x: Double)", "Int", "def round(x: Double): Int", "Rounds x to the nearest integer."},
	{"gcd", true, "(a: Int, b: Int)", "Int", "def gcd(a: Int, b: Int): Int", "Greatest common divisor of integers a and b."},
	{"lcm", true, "(a: Int, b: Int)", "Int", "def lcm(a: Int, b: Int): Int", "Least common multiple of integers a and b."},
	{"floorDiv", true, "(a: Int, b: Int)", "Int", "def floorDiv(a: Int, b: Int): Int", "Euclidean floor division rounding toward negative infinity."},
	{"floorMod", true, "(a: Int, b: Int)", "Int", "def floorMod(a: Int, b: Int): Int", "Floor modulus matching floorDiv."},
	{"shuffle", true, "(seq: Seq[T])", "List[T]", "def shuffle[T](seq: Seq[T]): List[T]", "Returns a new List[T] containing elements of seq shuffled via Fisher-Yates using the VM PRNG."},
	{"sample", true, "(seq: Seq[T], count?: Int)", "Option[T] | List[T]", "def sample[T](seq: Seq[T]): Option[T] / def sample[T](seq: Seq[T], count: Int): List[T]", "Picks 1 random element as Option[T] (1 arg) or count distinct elements without replacement as List[T] (2 args)."},
}

SYS_MODULE_MEMBERS := [?]StdMemberInfo{
	{"args", true, "()", "List[String]", "def args(): List[String]", "Returns command-line arguments passed to the StOck program."},
	{"env", true, "(name: String)", "Option[String]", "def env(name: String): Option[String]", "Looks up environment variable name."},
	{"envMap", true, "()", "Map[String, String]", "def envMap(): Map[String, String]", "Returns all environment variables as a Map[String, String]."},
	{"setEnv", true, "(name: String, value: String)", "Result[Unit, IoError]", "def setEnv(name: String, value: String): Result[Unit, IoError]", "Sets environment variable name to value."},
	{"cwd", true, "()", "Result[String, IoError]", "def cwd(): Result[String, IoError]", "Returns the process working directory."},
	{"chdir", true, "(path: String)", "Result[Unit, IoError]", "def chdir(path: String): Result[Unit, IoError]", "Changes the process working directory to path."},
	{"homeDir", true, "()", "Option[String]", "def homeDir(): Option[String]", "Returns the user's home directory, if configured."},
	{"tempDir", true, "()", "String", "def tempDir(): String", "Returns the system temporary directory path."},
	{"exePath", true, "()", "Result[String, IoError]", "def exePath(): Result[String, IoError]", "Returns the path of the running executable."},
	{"os", true, "()", "String", "def os(): String", "Returns the host operating system name (e.g. \"linux\", \"macos\", \"windows\")."},
	{"arch", true, "()", "String", "def arch(): String", "Returns the host CPU architecture name."},
	{"cpuCount", true, "()", "Int", "def cpuCount(): Int", "Returns the number of logical CPU cores."},
	{"pid", true, "()", "Int", "def pid(): Int", "Returns the current process ID."},
	{"isInterrupted", false, "", "Boolean", "def isInterrupted: Boolean", "True if a trapped SIGINT or SIGTERM has been received."},
	{"onSignal", true, "(sig: String, handler: String => Unit)", "Result[Unit, IoError]", "def onSignal(sig: String, handler: String => Unit): Result[Unit, IoError]", "Registers a safe-point callback invoked on the main VM when OS signal sig arrives."},
	{"trapSignal", true, "(sig: String)", "Result[Unit, IoError]", "def trapSignal(sig: String): Result[Unit, IoError]", "Traps OS signal sig for polling via Sys.pollSignal / Sys.waitSignal / Sys.isInterrupted."},
	{"trapSignals", true, "(sigs: Seq[String])", "Result[Unit, IoError]", "def trapSignals(sigs: Seq[String]): Result[Unit, IoError]", "Traps multiple OS signals (e.g. List(\"SIGINT\", \"SIGTERM\"))."},
	{"pollSignal", true, "()", "Option[String]", "def pollSignal(): Option[String]", "Consumes and returns the next pending trapped signal name, or None."},
	{"waitSignal", true, "(timeoutMs: Int = -1)", "Option[String]", "def waitSignal(timeoutMs: Int = -1): Option[String]", "Waits up to timeoutMs for a trapped signal and returns Some(name) or None."},
	{"resetSignal", true, "(sig: String)", "Result[Unit, IoError]", "def resetSignal(sig: String): Result[Unit, IoError]", "Restores default OS disposition for sig."},
	{"sendSignal", true, "(pid: Int, sig: String | Int)", "Result[Unit, IoError]", "def sendSignal(pid: Int, sig: String | Int): Result[Unit, IoError]", "Sends OS signal sig to process pid."},
	{"exit", true, "(code: Int = 0)", "Unit", "def exit(code: Int = 0): Nothing", "Terminates the process with status code."},
}

PROCESS_MODULE_MEMBERS := [?]StdMemberInfo{
	{"run", true, "(cmd: List[String], cwd: String = \"\", env: Option[Map[String, String]] = None, stdin: String = \"\")", "Result[ProcessResult, IoError]", "def run(cmd: List[String], cwd: String = \"\", env: Option[Map[String, String]] = None, stdin: String = \"\"): Result[ProcessResult, IoError]", "Executes cmd synchronously and captures exitCode, stdout, and stderr."},
	{"shell", true, "(cmd: String, cwd: String = \"\")", "Result[ProcessResult, IoError]", "def shell(cmd: String, cwd: String = \"\"): Result[ProcessResult, IoError]", "Executes a shell command string synchronously."},
	{"spawn", true, "(cmd: List[String], cwd: String = \"\", env: Option[Map[String, String]] = None)", "Result[ChildProcess, IoError]", "def spawn(cmd: List[String], cwd: String = \"\", env: Option[Map[String, String]] = None): Result[ChildProcess, IoError]", "Spawns an asynchronous ChildProcess with piped standard streams."},
	{"quote", true, "(arg: String)", "String", "def quote(arg: String): String", "POSIX single-quote shell-escapes arg so arbitrary bytes pass safely as a single token."},
	{"quoteArgs", true, "(args: Seq[String])", "String", "def quoteArgs(args: Seq[String]): String", "Shell-escapes and space-joins an argument sequence."},
	{"splitCmd", true, "(cmdLine: String)", "Result[List[String], String]", "def splitCmd(cmdLine: String): Result[List[String], String]", "Splits a POSIX shell command line into tokens, handling single/double quotes and backslash escapes."},
}

TIME_MODULE_MEMBERS := [?]StdMemberInfo{
	{"unixMillis", true, "()", "Int", "def unixMillis(): Int", "Returns current Unix epoch time in milliseconds (callable with or without ())."},
	{"unixSeconds", true, "()", "Int", "def unixSeconds(): Int", "Returns current Unix epoch time in whole seconds (callable with or without ())."},
	{"unixNanos", true, "()", "Int", "def unixNanos(): Int", "Returns current Unix epoch time in nanoseconds (callable with or without ())."},
	{"monoMillis", true, "()", "Double", "def monoMillis(): Double", "Returns a monotonic high-resolution timestamp in fractional milliseconds."},
	{"monoNanos", true, "()", "Int", "def monoNanos(): Int", "Returns a monotonic high-resolution timestamp in nanoseconds."},
	{"nowUtc", true, "()", "DateTime", "def nowUtc(): DateTime", "Returns the current UTC DateTime."},
	{"nowLocal", true, "()", "DateTime", "def nowLocal(): DateTime", "Returns the current local-timezone DateTime."},
	{"fromUnixMillis", true, "(ms: Int, offsetMinutes: Int = 0)", "DateTime", "def fromUnixMillis(ms: Int, offsetMinutes: Int = 0): DateTime", "Constructs a DateTime from Unix epoch milliseconds."},
	{"fromUnixSeconds", true, "(sec: Int, offsetMinutes: Int = 0)", "DateTime", "def fromUnixSeconds(sec: Int, offsetMinutes: Int = 0): DateTime", "Constructs a DateTime from Unix epoch seconds."},
	{"parseIso8601", true, "(text: String)", "Result[DateTime, String]", "def parseIso8601(text: String): Result[DateTime, String]", "Parses an ISO-8601 date or timestamp string."},
	{"sleep", true, "(millisOrDuration: Int | Duration)", "Unit", "def sleep(millisOrDuration: Int | Duration): Unit", "Suspends the current thread for millis milliseconds or a Duration."},
	{"sleepMs", true, "(millis: Int)", "Unit", "def sleepMs(millis: Int): Unit", "Suspends the current thread for millis milliseconds."},
	{"sleepNanos", true, "(nanos: Int)", "Unit", "def sleepNanos(nanos: Int): Unit", "Suspends the current thread for nanos nanoseconds."},
	{"measure", true, "(fn: () => T)", "(T, Double)", "def measure[T](fn: () => T): (T, Double)", "Executes fn() and returns (result, elapsedMillis)."},
	{"measureDuration", true, "(fn: () => T)", "(T, Duration)", "def measureDuration[T](fn: () => T): (T, Duration)", "Executes fn() and returns (result, elapsedDuration)."},
}

DATETIME_MODULE_MEMBERS := [?]StdMemberInfo{
	{"apply", true, "(year: Int, month: Int, day: Int, hour: Int = 0, minute: Int = 0, second: Int = 0, millis: Int = 0, offsetMinutes: Int = 0)", "Result[DateTime, String]", "def DateTime(year: Int, month: Int, day: Int, hour: Int = 0, minute: Int = 0, second: Int = 0, millis: Int = 0, offsetMinutes: Int = 0): Result[DateTime, String]", "Validates and constructs a DateTime directly from calendar components."},
	{"of", true, "(year: Int, month: Int, day: Int, hour: Int = 0, minute: Int = 0, second: Int = 0, millis: Int = 0, offsetMinutes: Int = 0)", "Result[DateTime, String]", "def of(year: Int, month: Int, day: Int, hour: Int = 0, minute: Int = 0, second: Int = 0, millis: Int = 0, offsetMinutes: Int = 0): Result[DateTime, String]", "Validates and constructs a DateTime from calendar components."},
	{"fromUnixMillis", true, "(ms: Int, offsetMinutes: Int = 0)", "DateTime", "def fromUnixMillis(ms: Int, offsetMinutes: Int = 0): DateTime", "Constructs a DateTime from Unix epoch milliseconds."},
	{"fromUnixSeconds", true, "(sec: Int, offsetMinutes: Int = 0)", "DateTime", "def fromUnixSeconds(sec: Int, offsetMinutes: Int = 0): DateTime", "Constructs a DateTime from Unix epoch seconds."},
	{"parseIso8601", true, "(text: String)", "Result[DateTime, String]", "def parseIso8601(text: String): Result[DateTime, String]", "Parses an ISO-8601 date or timestamp string."},
	{"parseFormat", true, "(text: String, pattern: String)", "Result[DateTime, String]", "def parseFormat(text: String, pattern: String): Result[DateTime, String]", "Parses a DateTime according to custom pattern tokens (yyyy, MM, dd, HH, mm, ss, SSS, Z, XXX)."},
	{"between", true, "(start: DateTime, end: DateTime)", "Duration", "def between(start: DateTime, end: DateTime): Duration", "Returns the signed Duration from start to end."},
}

DURATION_MODULE_MEMBERS := [?]StdMemberInfo{
	{"apply", true, "(nanos: Int = 0)", "Duration", "def Duration(nanos: Int = 0): Duration", "Constructs a Duration of nanos nanoseconds (defaults to 0ns when omitted)."},
	{"zero", false, "", "Duration", "val zero: Duration", "Zero-length Duration (0ns)."},
	{"ofNanos", true, "(nanos: Int)", "Duration", "def ofNanos(nanos: Int): Duration", "Creates a Duration of nanos nanoseconds."},
	{"ofMicros", true, "(micros: Int | Double)", "Duration", "def ofMicros(micros: Int | Double): Duration", "Creates a Duration from microseconds."},
	{"ofMillis", true, "(millis: Int | Double)", "Duration", "def ofMillis(millis: Int | Double): Duration", "Creates a Duration from milliseconds."},
	{"ofSeconds", true, "(secs: Int | Double)", "Duration", "def ofSeconds(secs: Int | Double): Duration", "Creates a Duration from seconds."},
	{"ofMinutes", true, "(mins: Int | Double)", "Duration", "def ofMinutes(mins: Int | Double): Duration", "Creates a Duration from minutes."},
	{"ofHours", true, "(hours: Int | Double)", "Duration", "def ofHours(hours: Int | Double): Duration", "Creates a Duration from hours."},
	{"ofDays", true, "(days: Int | Double)", "Duration", "def ofDays(days: Int | Double): Duration", "Creates a Duration from 24-hour days."},
	{"between", true, "(start: DateTime, end: DateTime)", "Duration", "def between(start: DateTime, end: DateTime): Duration", "Computes the Duration elapsed between start and end."},
	{"parse", true, "(text: String)", "Result[Duration, String]", "def parse(text: String): Result[Duration, String]", "Parses ISO-8601 (\"PT1H30M\") or human duration strings (\"2h30m\", \"500ms\", \"1.5s\")."},
}

REGEX_MODULE_MEMBERS := [?]StdMemberInfo{
	{"apply", true, "(pattern: String, flags: String = \"\")", "Regex", "def Regex(pattern: String, flags: String = \"\"): Regex", "Directly compiles pattern with optional flags (\"i\", \"m\", \"s\", \"x\") into a Regex (panics on invalid syntax; use Regex.compile for Result)."},
	{"compile", true, "(pattern: String, flags: String = \"\")", "Result[Regex, String]", "def compile(pattern: String, flags: String = \"\"): Result[Regex, String]", "Compiles pattern with optional flags (\"i\", \"m\", \"s\", \"x\") into a Regex."},
	{"escape", true, "(literal: String)", "String", "def escape(literal: String): String", "Escapes all regex metacharacters in literal."},
}

BYTES_MODULE_MEMBERS := [?]StdMemberInfo{
	{"empty", true, "()", "Bytes", "def empty(): Bytes", "Returns an empty 0-byte Bytes buffer."},
	{"alloc", true, "(size: Int, fill: Int = 0)", "Bytes", "def alloc(size: Int, fill: Int = 0): Bytes", "Allocates a Bytes buffer of length size initialized to fill."},
	{"of", true, "(bytes: Int*)", "Bytes", "def of(bytes: Int*): Bytes", "Constructs a Bytes buffer from integer byte values (0..255)."},
	{"fromUtf8", true, "(text: String)", "Bytes", "def fromUtf8(text: String): Bytes", "Copies the raw UTF-8 bytes of text into a Bytes buffer."},
	{"fromHex", true, "(hex: String)", "Result[Bytes, String]", "def fromHex(hex: String): Result[Bytes, String]", "Decodes a hexadecimal string into Bytes."},
	{"fromBase64", true, "(b64: String)", "Result[Bytes, String]", "def fromBase64(b64: String): Result[Bytes, String]", "Decodes a standard or URL-safe Base64 string into Bytes."},
	{"fromList", true, "(xs: List[Int])", "Bytes", "def fromList(xs: List[Int]): Bytes", "Constructs a Bytes buffer from a List[Int]."},
}

STRING_BUILDER_MODULE_MEMBERS := [?]StdMemberInfo{
	{"apply", true, "(init: String = \"\")", "StringBuilder", "def StringBuilder(init: String = \"\"): StringBuilder", "Constructs a mutable StringBuilder, optionally initialized with init."},
	{"of", true, "(init: String = \"\")", "StringBuilder", "def of(init: String = \"\"): StringBuilder", "Creates a StringBuilder optionally initialized with init."},
	{"empty", true, "()", "StringBuilder", "def empty(): StringBuilder", "Creates an empty mutable StringBuilder."},
	{"new", true, "(capacity: Int = 0)", "StringBuilder", "def new(capacity: Int = 0): StringBuilder", "Creates a new empty mutable StringBuilder with preallocated byte capacity."},
	{"withCapacity", true, "(capacity: Int)", "StringBuilder", "def withCapacity(capacity: Int): StringBuilder", "Creates an empty StringBuilder with preallocated byte capacity."},
}

LIST_MODULE_MEMBERS := [?]StdMemberInfo{
	{"empty", true, "()", "List[T]", "def empty[T](): List[T]", "Creates an empty immutable List[T]."},
	{"of", true, "(elems: T*)", "List[T]", "def of[T](elems: T*): List[T]", "Creates a List[T] containing the given elements."},
	{"fromSeq", true, "(seq: Seq[T])", "List[T]", "def fromSeq[T](seq: Seq[T]): List[T]", "Constructs a List[T] from an existing sequence."},
	{"fill", true, "(n: Int, elem: T)", "List[T]", "def fill[T](n: Int, elem: T): List[T]", "Creates a List[T] of length n filled with elem."},
	{"range", true, "(start: Int, endExclusive: Int)", "List[Int]", "def range(start: Int, endExclusive: Int): List[Int]", "Creates a List[Int] from start up to endExclusive."},
}

ARRAY_MODULE_MEMBERS := [?]StdMemberInfo{
	{"empty", true, "()", "Array[T]", "def empty[T](): Array[T]", "Creates an empty Array[T]."},
	{"of", true, "(elems: T*)", "Array[T]", "def of[T](elems: T*): Array[T]", "Creates a contiguous Array[T] containing the given elements."},
	{"fromSeq", true, "(seq: Seq[T])", "Array[T]", "def fromSeq[T](seq: Seq[T]): Array[T]", "Constructs an Array[T] from an existing sequence."},
	{"fill", true, "(n: Int, elem: T)", "Array[T]", "def fill[T](n: Int, elem: T): Array[T]", "Creates an Array[T] of length n filled with elem."},
	{"range", true, "(start: Int, endExclusive: Int)", "Array[Int]", "def range(start: Int, endExclusive: Int): Array[Int]", "Creates an Array[Int] from start up to endExclusive."},
}

ARRAY_BUFFER_MODULE_MEMBERS := [?]StdMemberInfo{
	{"empty", true, "()", "ArrayBuffer[T]", "def empty[T](): ArrayBuffer[T]", "Creates an empty growable ArrayBuffer[T]."},
	{"of", true, "(elems: T*)", "ArrayBuffer[T]", "def of[T](elems: T*): ArrayBuffer[T]", "Creates an ArrayBuffer[T] containing the given elements."},
	{"fromSeq", true, "(seq: Seq[T])", "ArrayBuffer[T]", "def fromSeq[T](seq: Seq[T]): ArrayBuffer[T]", "Constructs an ArrayBuffer[T] from an existing sequence."},
	{"fill", true, "(n: Int, elem: T)", "ArrayBuffer[T]", "def fill[T](n: Int, elem: T): ArrayBuffer[T]", "Creates an ArrayBuffer[T] of length n filled with elem."},
}

DEQUE_MODULE_MEMBERS := [?]StdMemberInfo{
	{"empty", true, "()", "Deque[T]", "def empty[T](): Deque[T]", "Creates an empty double-ended Deque[T]."},
	{"of", true, "(elems: T*)", "Deque[T]", "def of[T](elems: T*): Deque[T]", "Creates a Deque[T] containing the given elements."},
	{"fromSeq", true, "(seq: Seq[T])", "Deque[T]", "def fromSeq[T](seq: Seq[T]): Deque[T]", "Constructs a Deque[T] from an existing sequence."},
	{"fill", true, "(n: Int, elem: T)", "Deque[T]", "def fill[T](n: Int, elem: T): Deque[T]", "Creates a Deque[T] of length n filled with elem."},
}

PRIORITY_QUEUE_MODULE_MEMBERS := [?]StdMemberInfo{
	{"empty", true, "()", "PriorityQueue[T]", "def empty[T](): PriorityQueue[T]", "Creates an empty min-heap PriorityQueue[T]."},
	{"of", true, "(elems: T*)", "PriorityQueue[T]", "def of[T](elems: T*): PriorityQueue[T]", "Creates a min-heap PriorityQueue[T] containing elems."},
	{"min", true, "(elems: T*)", "PriorityQueue[T]", "def min[T](elems: T*): PriorityQueue[T]", "Creates a min-heap PriorityQueue[T] (usable with or without arguments)."},
	{"max", true, "(elems: T*)", "PriorityQueue[T]", "def max[T](elems: T*): PriorityQueue[T]", "Creates a max-heap PriorityQueue[T] (usable with or without arguments)."},
	{"withComparator", true, "(cmp: (T, T) => Int)", "PriorityQueue[T]", "def withComparator[T](cmp: (T, T) => Int): PriorityQueue[T]", "Creates an empty PriorityQueue[T] ordered by comparator cmp (alias: by)."},
	{"fromSeq", true, "(seq: Seq[T])", "PriorityQueue[T]", "def fromSeq[T](seq: Seq[T]): PriorityQueue[T]", "Constructs a min-heap PriorityQueue[T] from seq."},
}

MAP_MODULE_MEMBERS := [?]StdMemberInfo{
	{"empty", true, "()", "Map[K, V]", "def empty[K, V](): Map[K, V]", "Creates an empty immutable Map[K, V]."},
	{"of", true, "(entries: (K, V)*)", "Map[K, V]", "def of[K, V](entries: (K, V)*): Map[K, V]", "Creates an immutable Map[K, V] from key-value pairs."},
	{"fromSeq", true, "(seq: Seq[(K, V)])", "Map[K, V]", "def fromSeq[K, V](seq: Seq[(K, V)]): Map[K, V]", "Constructs an immutable Map[K, V] from a sequence of (key, value) pairs."},
}

MUTABLE_MAP_MODULE_MEMBERS := [?]StdMemberInfo{
	{"empty", true, "()", "MutableMap[K, V]", "def empty[K, V](): MutableMap[K, V]", "Creates an empty in-place MutableMap[K, V]."},
	{"of", true, "(entries: (K, V)*)", "MutableMap[K, V]", "def of[K, V](entries: (K, V)*): MutableMap[K, V]", "Creates a MutableMap[K, V] from key-value pairs."},
	{"fromSeq", true, "(seq: Seq[(K, V)])", "MutableMap[K, V]", "def fromSeq[K, V](seq: Seq[(K, V)]): MutableMap[K, V]", "Constructs a MutableMap[K, V] from a sequence of (key, value) pairs."},
}

SET_MODULE_MEMBERS := [?]StdMemberInfo{
	{"empty", true, "()", "Set[T]", "def empty[T](): Set[T]", "Creates an empty immutable Set[T]."},
	{"of", true, "(elems: T*)", "Set[T]", "def of[T](elems: T*): Set[T]", "Creates an immutable Set[T] from elements."},
	{"fromSeq", true, "(seq: Seq[T])", "Set[T]", "def fromSeq[T](seq: Seq[T]): Set[T]", "Constructs an immutable Set[T] from a sequence of elements."},
}

MUTABLE_SET_MODULE_MEMBERS := [?]StdMemberInfo{
	{"empty", true, "()", "MutableSet[T]", "def empty[T](): MutableSet[T]", "Creates an empty in-place MutableSet[T]."},
	{"of", true, "(elems: T*)", "MutableSet[T]", "def of[T](elems: T*): MutableSet[T]", "Creates a MutableSet[T] from elements."},
	{"fromSeq", true, "(seq: Seq[T])", "MutableSet[T]", "def fromSeq[T](seq: Seq[T]): MutableSet[T]", "Constructs a MutableSet[T] from a sequence of elements."},
}

ASSERT_MODULE_MEMBERS := [?]StdMemberInfo{
	{"assertEq", true, "(actual: T, expected: T, msg: String = \"\")", "Unit", "def assertEq[T](actual: T, expected: T, msg: String = \"\"): Unit", "Fails the active @test if actual != expected under deep structural equality."},
	{"assertNe", true, "(actual: T, unexpected: T, msg: String = \"\")", "Unit", "def assertNe[T](actual: T, unexpected: T, msg: String = \"\"): Unit", "Fails the active @test if actual == unexpected."},
	{"assertTrue", true, "(cond: Boolean, msg: String = \"\")", "Unit", "def assertTrue(cond: Boolean, msg: String = \"\"): Unit", "Fails the active @test if cond is false."},
	{"assertFalse", true, "(cond: Boolean, msg: String = \"\")", "Unit", "def assertFalse(cond: Boolean, msg: String = \"\"): Unit", "Fails the active @test if cond is true."},
	{"assertApprox", true, "(actual: Double, expected: Double, eps: Double = 1e-9)", "Unit", "def assertApprox(actual: Double, expected: Double, eps: Double = 1e-9): Unit", "Fails the active @test if |actual - expected| > eps."},
	{"assertSome", true, "(opt: Option[T])", "T", "def assertSome[T](opt: Option[T]): T", "Asserts that opt is Some(v) and returns v."},
	{"assertNone", true, "(opt: Option[T])", "Unit", "def assertNone[T](opt: Option[T]): Unit", "Asserts that opt is None."},
	{"assertOk", true, "(res: Result[T, E])", "T", "def assertOk[T, E](res: Result[T, E]): T", "Asserts that res is Ok(v) and returns v."},
	{"assertErr", true, "(res: Result[T, E])", "E", "def assertErr[T, E](res: Result[T, E]): E", "Asserts that res is Err(e) and returns e."},
	{"fail", true, "(msg: String = \"Test failed\")", "Unit", "def fail(msg: String = \"Test failed\"): Nothing", "Unconditionally fails the active @test with msg."},
}

STDIN_MODULE_MEMBERS := [?]StdMemberInfo{
	{"readLine", true, "()", "String", "def readLine(): String", "Reads the next line from StdIn (empty string on EOF)."},
	{"readLineOpt", true, "()", "Option[String]", "def readLineOpt(): Option[String]", "Reads the next line from StdIn as Some(line), or None on EOF."},
	{"readAll", true, "()", "String", "def readAll(): String", "Reads all remaining input from StdIn into a String."},
	{"readLines", true, "()", "List[String]", "def readLines(): List[String]", "Reads all remaining lines from StdIn into a List[String]."},
	{"readWord", true, "()", "String", "def readWord(): String", "Reads the next whitespace-delimited token (alias: readToken)."},
	{"readWordOpt", true, "()", "Option[String]", "def readWordOpt(): Option[String]", "Safely reads the next whitespace-delimited token, or None on EOF."},
	{"readChar", true, "()", "Char", "def readChar(): Char", "Reads the next UTF-8 character from StdIn."},
	{"readCharOpt", true, "()", "Option[Char]", "def readCharOpt(): Option[Char]", "Safely reads the next UTF-8 character, or None on EOF."},
	{"readInt", true, "()", "Int", "def readInt(): Int", "Reads and parses the next signed 64-bit integer token."},
	{"readIntOpt", true, "()", "Option[Int]", "def readIntOpt(): Option[Int]", "Safely reads and parses the next integer token, or None."},
	{"readDouble", true, "()", "Double", "def readDouble(): Double", "Reads and parses the next floating-point token."},
	{"readDoubleOpt", true, "()", "Option[Double]", "def readDoubleOpt(): Option[Double]", "Safely reads and parses the next Double token, or None."},
	{"readBoolean", true, "()", "Boolean", "def readBoolean(): Boolean", "Reads and parses the next boolean token."},
	{"readBooleanOpt", true, "()", "Option[Boolean]", "def readBooleanOpt(): Option[Boolean]", "Safely reads and parses the next boolean token, or None."},
	{"hasNext", false, "", "Boolean", "def hasNext: Boolean", "True if unread bytes remain on this input stream."},
	{"hasNextWord", false, "", "Boolean", "def hasNextWord: Boolean", "True if another non-whitespace token remains on this input stream."},
	{"eof", false, "", "Boolean", "def eof: Boolean", "True when the input stream has reached EOF."},
	{"isTty", true, "()", "Boolean", "def isTty(): Boolean", "True if standard input is attached to an interactive terminal (TTY) rather than a pipe or in-memory buffer."},
	{"fromString", true, "(input: String)", "StdIn", "def fromString(input: String): StdIn", "Creates an in-memory StdIn scanner backed by input."},
}

STDOUT_MODULE_MEMBERS := [?]StdMemberInfo{
	{"println", true, "(text: Any = \"\")", "Unit", "def println(text: Any = \"\"): Unit", "Writes text followed by a newline to this stream."},
	{"print", true, "(text: Any)", "Unit", "def print(text: Any): Unit", "Writes text without a trailing newline to this stream."},
	{"printf", true, "(fmt: String, args: Any*)", "Unit", "def printf(fmt: String, args: Any*): Unit", "Formats values using printf-style specifiers and writes to this stream."},
	{"format", true, "(fmt: String, args: Any*)", "String", "def format(fmt: String, args: Any*): String", "Formats values using printf-style specifiers and returns a String."},
	{"printLines", true, "(lines: Seq[Any])", "Unit", "def printLines(lines: Seq[Any]): Unit", "Prints each element of lines on its own line."},
	{"write", true, "(text: String)", "Unit", "def write(text: String): Unit", "Writes raw UTF-8 text to this stream."},
	{"writeBytes", true, "(data: Bytes)", "Unit", "def writeBytes(data: Bytes): Unit", "Writes raw Bytes to this stream."},
	{"flush", true, "()", "Unit", "def flush(): Unit", "Flushes buffered output on this stream."},
	{"setBuffered", true, "(enabled: Boolean)", "Unit", "def setBuffered(enabled: Boolean): Unit", "Enables or disables explicit output buffering."},
	{"isTty", true, "()", "Boolean", "def isTty(): Boolean", "True if this output stream is attached to an interactive terminal (TTY)."},
	{"colorsEnabled", true, "()", "Boolean", "def colorsEnabled(): Boolean", "True when ANSI colors should be emitted on this stream (respects NO_COLOR, FORCE_COLOR, TERM=dumb, and isTty)."},
	{"styled", true, "(text: Any, style: String)", "String", "def styled(text: Any, style: String): String", "Wraps text in ANSI SGR escape codes (e.g. \"bold,cyan\")."},
	{"styledAuto", true, "(text: Any, style: String)", "String", "def styledAuto(text: Any, style: String): String", "Wraps text in ANSI SGR escape codes only when colorsEnabled() is true."},
	{"printStyled", true, "(text: Any, style: String)", "Unit", "def printStyled(text: Any, style: String): Unit", "Writes ANSI-styled text to this stream."},
	{"printlnStyled", true, "(text: Any, style: String)", "Unit", "def printlnStyled(text: Any, style: String): Unit", "Writes ANSI-styled text followed by a newline."},
	{"clearLine", true, "()", "Unit", "def clearLine(): Unit", "Emits ANSI escape sequence to clear the current terminal line."},
	{"clearScreen", true, "()", "Unit", "def clearScreen(): Unit", "Emits ANSI escape sequence to clear the terminal screen."},
}

CONSOLE_MODULE_MEMBERS := [?]StdMemberInfo{
	{"in", false, "", "StdIn", "val in: StdIn", "Standard input stream handle."},
	{"out", false, "", "StdOut", "val out: StdOut", "Standard output stream handle."},
	{"err", false, "", "StdErr", "val err: StdErr", "Standard error stream handle."},
	{"println", true, "(text: Any = \"\")", "Unit", "def println(text: Any = \"\"): Unit", "Prints text followed by a newline to Console.out."},
	{"print", true, "(text: Any)", "Unit", "def print(text: Any): Unit", "Prints text to Console.out."},
	{"printf", true, "(fmt: String, args: Any*)", "Unit", "def printf(fmt: String, args: Any*): Unit", "Formats and prints values to Console.out."},
	{"readLine", true, "(prompt: String = \"\")", "String", "def readLine(prompt: String = \"\"): String", "Optionally prints prompt and reads a line from Console.in."},
	{"readLineOpt", true, "(prompt: String = \"\")", "Option[String]", "def readLineOpt(prompt: String = \"\"): Option[String]", "Optionally prints prompt and reads Some(line) or None on EOF."},
	{"readPassword", true, "(prompt: String = \"\")", "String", "def readPassword(prompt: String = \"\"): String", "Prompts and reads a secret line with terminal echo disabled (restoring termios even on Ctrl-C/EOF)."},
	{"readPasswordOpt", true, "(prompt: String = \"\")", "Option[String]", "def readPasswordOpt(prompt: String = \"\"): Option[String]", "Prompts and reads Some(secret) with terminal echo disabled, or None on EOF/interrupt."},
	{"isTty", true, "()", "Boolean", "def isTty(): Boolean", "True if standard output is attached to an interactive terminal (TTY)."},
	{"isStdinTty", true, "()", "Boolean", "def isStdinTty(): Boolean", "True if standard input is attached to an interactive terminal (TTY)."},
	{"isStderrTty", true, "()", "Boolean", "def isStderrTty(): Boolean", "True if standard error is attached to an interactive terminal (TTY)."},
	{"colorsEnabled", true, "()", "Boolean", "def colorsEnabled(): Boolean", "True when ANSI colors are enabled on Console.out (respecting NO_COLOR, FORCE_COLOR, and TTY status)."},
	{"termSize", true, "()", "(Int, Int)", "def termSize(): (Int, Int)", "Queries terminal (cols, rows) via TIOCGWINSZ / COLUMNS & LINES, falling back to (80, 24)."},
	{"termSizeOpt", true, "()", "Option[(Int, Int)]", "def termSizeOpt(): Option[(Int, Int)]", "Queries terminal (cols, rows) if attached to a sized TTY, or None."},
	{"styled", true, "(text: Any, style: String)", "String", "def styled(text: Any, style: String): String", "Formats text with ANSI style names (bold, dim, red, green, yellow, blue, cyan, ...)."},
	{"styledAuto", true, "(text: Any, style: String)", "String", "def styledAuto(text: Any, style: String): String", "Formats text with ANSI escape codes only when colorsEnabled() is true."},
	{"printStyled", true, "(text: Any, style: String)", "Unit", "def printStyled(text: Any, style: String): Unit", "Prints ANSI-styled text to Console.out."},
	{"printlnStyled", true, "(text: Any, style: String)", "Unit", "def printlnStyled(text: Any, style: String): Unit", "Prints ANSI-styled text followed by a newline to Console.out."},
	{"flush", true, "()", "Unit", "def flush(): Unit", "Flushes Console.out and Console.err."},
}

SEEK_FROM_MODULE_MEMBERS := [?]StdMemberInfo{
	{"Start", true, "(pos: Int)", "SeekFrom", "case Start(pos: Int): SeekFrom", "Seek to absolute byte offset pos from beginning of file."},
	{"Current", true, "(delta: Int)", "SeekFrom", "case Current(delta: Int): SeekFrom", "Seek by signed byte delta relative to current file position."},
	{"End", true, "(delta: Int)", "SeekFrom", "case End(delta: Int): SeekFrom", "Seek by signed byte delta relative to end of file."},
}

IO_ERROR_MODULE_MEMBERS := [?]StdMemberInfo{
	{"NotFound", true, "(message: String)", "IoError", "case NotFound(message: String): IoError", "Requested file, directory, or executable does not exist."},
	{"PermissionDenied", true, "(message: String)", "IoError", "case PermissionDenied(message: String): IoError", "Operation lacked sufficient OS permissions."},
	{"AlreadyExists", true, "(message: String)", "IoError", "case AlreadyExists(message: String): IoError", "Target file or directory already exists."},
	{"InvalidInput", true, "(message: String)", "IoError", "case InvalidInput(message: String): IoError", "Invalid argument, path, mode, or encoding."},
	{"TimedOut", true, "(message: String)", "IoError", "case TimedOut(message: String): IoError", "I/O or child-process wait timed out."},
	{"BrokenPipe", true, "(message: String)", "IoError", "case BrokenPipe(message: String): IoError", "Write failed because the peer closed the pipe."},
	{"Interrupted", true, "(message: String)", "IoError", "case Interrupted(message: String): IoError", "System call was interrupted."},
	{"UnexpectedEof", true, "(message: String)", "IoError", "case UnexpectedEof(message: String): IoError", "Stream ended prematurely before expected bytes were read."},
	{"Other", true, "(message: String)", "IoError", "case Other(message: String): IoError", "Unclassified operating-system I/O error."},
}

NET_ERROR_MODULE_MEMBERS := [?]StdMemberInfo{
	{"ConnectionRefused", true, "(message: String)", "NetError", "case ConnectionRefused(message: String): NetError", "Remote host actively refused the connection."},
	{"ConnectionReset", true, "(message: String)", "NetError", "case ConnectionReset(message: String): NetError", "Connection was reset by the remote peer."},
	{"TimedOut", true, "(message: String)", "NetError", "case TimedOut(message: String): NetError", "Network connect, read, or write timed out."},
	{"DnsFailed", true, "(message: String)", "NetError", "case DnsFailed(message: String): NetError", "Hostname DNS resolution failed."},
	{"TlsFailed", true, "(message: String)", "NetError", "case TlsFailed(message: String): NetError", "TLS handshake, certificate verification, or record decryption failed."},
	{"InvalidUrl", true, "(message: String)", "NetError", "case InvalidUrl(message: String): NetError", "Malformed URL or unsupported URL scheme."},
	{"ProtocolError", true, "(message: String)", "NetError", "case ProtocolError(message: String): NetError", "Invalid HTTP/protocol framing or unexpected early EOF."},
	{"Closed", true, "(message: String)", "NetError", "case Closed(message: String): NetError", "Operation attempted on an already-closed socket."},
	{"Io", true, "(message: String)", "NetError", "case Io(message: String): NetError", "Underlying socket OS I/O failure."},
}

STD_ERROR_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"kind", false, "", "String", "val kind: String", "Short variant tag name (e.g. \"NotFound\", \"ConnectionRefused\")."},
	{"message", false, "", "String", "val message: String", "Human-readable failure detail message."},
	{"toString", true, "()", "String", "def toString(): String", "Formats this error variant and its message."},
}

FILE_STAT_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"name", false, "", "String", "val name: String", "Base filename of the inspected entry."},
	{"path", false, "", "String", "val path: String", "Full path of the inspected entry."},
	{"size", false, "", "Int", "val size: Int", "File size in bytes."},
	{"modifiedUnixMs", false, "", "Int", "val modifiedUnixMs: Int", "Last modification timestamp in Unix epoch milliseconds."},
	{"isDir", false, "", "Boolean", "val isDir: Boolean", "True if the entry is a directory."},
	{"isFile", false, "", "Boolean", "val isFile: Boolean", "True if the entry is a regular file."},
	{"isSymlink", false, "", "Boolean", "val isSymlink: Boolean", "True if the entry is a symbolic link."},
	{"mode", false, "", "Int", "val mode: Int", "Operating-system file permission/mode bits."},
}

DIR_ENTRY_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"name", false, "", "String", "val name: String", "Entry filename relative to the listed directory."},
	{"path", false, "", "String", "val path: String", "Joined path to this directory entry."},
	{"isDir", false, "", "Boolean", "val isDir: Boolean", "True if this entry is a directory."},
	{"isFile", false, "", "Boolean", "val isFile: Boolean", "True if this entry is a regular file."},
	{"isSymlink", false, "", "Boolean", "val isSymlink: Boolean", "True if this entry is a symbolic link."},
}

DEQUE_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"size", false, "", "Int", "def size: Int", "Number of elements currently in the deque (alias: length)."},
	{"isEmpty", false, "", "Boolean", "def isEmpty: Boolean", "True if the deque has 0 elements."},
	{"nonEmpty", false, "", "Boolean", "def nonEmpty: Boolean", "True if the deque has at least 1 element."},
	{"pushFront", true, "(elem: T)", "Deque[T]", "def pushFront(elem: T): Deque[T]", "Prepends elem to the front in O(1) time (aliases: prepend, addFirst)."},
	{"pushBack", true, "(elem: T)", "Deque[T]", "def pushBack(elem: T): Deque[T]", "Appends elem to the back in O(1) time (aliases: append, push, addLast)."},
	{"popFront", true, "()", "T", "def popFront(): T", "Removes and returns the front element (panics if empty)."},
	{"popFrontOpt", true, "()", "Option[T]", "def popFrontOpt(): Option[T]", "Removes and returns Some(front), or None if empty."},
	{"popBack", true, "()", "T", "def popBack(): T", "Removes and returns the back element (panics if empty)."},
	{"popBackOpt", true, "()", "Option[T]", "def popBackOpt(): Option[T]", "Removes and returns Some(back), or None if empty."},
	{"peekFront", false, "", "T", "def peekFront: T", "Returns the front element without removing it (aliases: head, front)."},
	{"peekFrontOpt", false, "", "Option[T]", "def peekFrontOpt: Option[T]", "Returns Some(front) or None if empty (alias: headOption)."},
	{"peekBack", false, "", "T", "def peekBack: T", "Returns the back element without removing it (aliases: last, back)."},
	{"peekBackOpt", false, "", "Option[T]", "def peekBackOpt: Option[T]", "Returns Some(back) or None if empty (alias: lastOption)."},
	{"apply", true, "(index: Int)", "T", "def apply(index: Int): T", "Random-access lookup at 0-based index (alias: get)."},
	{"rotate", true, "(steps: Int)", "Deque[T]", "def rotate(steps: Int): Deque[T]", "Rotates elements left (positive) or right (negative) by steps."},
	{"clear", true, "()", "Unit", "def clear(): Unit", "Removes all elements from the deque."},
	{"reverse", false, "", "Deque[T]", "def reverse: Deque[T]", "Returns a new Deque[T] with elements in reverse order."},
	{"toList", false, "", "List[T]", "def toList: List[T]", "Copies elements in front-to-back order into a List[T]."},
	{"toArray", false, "", "Array[T]", "def toArray: Array[T]", "Copies elements in front-to-back order into an Array[T]."},
}

PRIORITY_QUEUE_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"size", false, "", "Int", "def size: Int", "Number of elements currently in the heap (alias: length)."},
	{"isEmpty", false, "", "Boolean", "def isEmpty: Boolean", "True if the priority queue is empty."},
	{"nonEmpty", false, "", "Boolean", "def nonEmpty: Boolean", "True if the priority queue is non-empty."},
	{"push", true, "(elem: T)", "PriorityQueue[T]", "def push(elem: T): PriorityQueue[T]", "Inserts elem into the binary heap in O(log n) time (alias: enqueue)."},
	{"pop", true, "()", "T", "def pop(): T", "Removes and returns the highest-priority element (alias: dequeue)."},
	{"popOpt", true, "()", "Option[T]", "def popOpt(): Option[T]", "Removes and returns Some(top), or None if empty (alias: dequeueOpt)."},
	{"peek", false, "", "T", "def peek: T", "Returns the highest-priority element without removing it (alias: head)."},
	{"peekOpt", false, "", "Option[T]", "def peekOpt: Option[T]", "Returns Some(top) or None if empty (alias: headOption)."},
	{"clear", true, "()", "Unit", "def clear(): Unit", "Removes all elements from the priority queue."},
	{"toList", false, "", "List[T]", "def toList: List[T]", "Returns elements drained in priority order as a List[T]."},
	{"toArray", false, "", "Array[T]", "def toArray: Array[T]", "Returns elements drained in priority order as an Array[T]."},
}

// ============================================================================
// Built-in Instance / Receiver Methods by Static Type Head
// ============================================================================

STRING_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"length", false, "", "Int", "def length: Int", "Returns the O(1) UTF-8 byte length of the string (e.g. \"é\".length == 2; use .runeCount for Unicode scalar count)."},
	{"byteLength", false, "", "Int", "def byteLength: Int", "Returns the O(1) UTF-8 byte length of the string (alias for length)."},
	{"size", false, "", "Int", "def size: Int", "Returns the O(1) UTF-8 byte length of the string (use .runeCount for Unicode scalar count)."},
	{"runeCount", false, "", "Int", "def runeCount: Int", "Counts the number of decoded UTF-8 Unicode scalar values (Chars) in the string (e.g. \"é\".runeCount == 1)."},
	{"isEmpty", false, "", "Boolean", "def isEmpty: Boolean", "Returns true if the string has byte length 0."},
	{"nonEmpty", false, "", "Boolean", "def nonEmpty: Boolean", "Returns true if the string is not empty."},
	{"trim", true, "()", "String", "def trim(): String", "Strips leading and trailing ASCII/Unicode whitespace."},
	{"trimStart", true, "()", "String", "def trimStart(): String", "Strips leading whitespace."},
	{"trimEnd", true, "()", "String", "def trimEnd(): String", "Strips trailing whitespace."},
	{"toUpper", true, "()", "String", "def toUpper(): String", "Converts characters to uppercase."},
	{"toLower", true, "()", "String", "def toLower(): String", "Converts characters to lowercase."},
	{"startsWith", true, "(prefix: String)", "Boolean", "def startsWith(prefix: String): Boolean", "Returns true if the string begins with prefix."},
	{"endsWith", true, "(suffix: String)", "Boolean", "def endsWith(suffix: String): Boolean", "Returns true if the string ends with suffix."},
	{"contains", true, "(needle: String)", "Boolean", "def contains(needle: String): Boolean", "Returns true if needle occurs within the string."},
	{"indexOf", true, "(needle: String)", "Int", "def indexOf(needle: String): Int", "Returns first index of needle, or -1 if absent."},
	{"lastIndexOf", true, "(needle: String)", "Int", "def lastIndexOf(needle: String): Int", "Returns last index of needle, or -1 if absent."},
	{"split", true, "(sep: String)", "List[String]", "def split(sep: String): List[String]", "Splits the string around occurrences of sep."},
	{"lines", true, "()", "List[String]", "def lines(): List[String]", "Splits the string into lines (handling \\n and \\r\\n)."},
	{"linesIter", false, "", "Iterator[String]", "def linesIter: Iterator[String]", "Lazily streams lines from this string in O(1) memory."},
	{"charsIter", false, "", "Iterator[Char]", "def charsIter: Iterator[Char]", "Lazily streams UTF-8 Unicode characters from this string."},
	{"iterator", false, "", "Iterator[Char]", "def iterator: Iterator[Char]", "Returns a lazy character Iterator[Char] over this string."},
	{"replace", true, "(old: String, newStr: String)", "String", "def replace(old: String, newStr: String): String", "Replaces all occurrences of old with newStr."},
	{"slice", true, "(start: Int, endExclusive: Int = this.length)", "String", "def slice(start: Int, endExclusive: Int = this.length): String", "Extracts UTF-8 byte range [start, endExclusive) (or [start, length) when endExclusive is omitted)."},
	{"substring", true, "(start: Int, endExclusive: Int = this.length)", "String", "def substring(start: Int, endExclusive: Int = this.length): String", "Extracts UTF-8 byte range [start, endExclusive) (or [start, length) when endExclusive is omitted)."},
	{"take", true, "(n: Int)", "String", "def take(n: Int): String", "Returns the first n characters."},
	{"drop", true, "(n: Int)", "String", "def drop(n: Int): String", "Drops the first n characters and returns the remainder."},
	{"chars", true, "()", "List[Char]", "def chars(): List[Char]", "Decodes UTF-8 code points into a List[Char]."},
	{"toList", false, "", "List[Char]", "def toList: List[Char]", "Decodes UTF-8 code points into a List[Char]."},
	{"bytes", true, "()", "Bytes", "def bytes(): Bytes", "Copies raw UTF-8 bytes into a Bytes buffer."},
	{"toInt", true, "()", "Int", "def toInt(): Int", "Parses string as signed 64-bit integer (panics on invalid syntax)."},
	{"toIntOpt", true, "()", "Option[Int]", "def toIntOpt(): Option[Int]", "Safely parses string as Int, returning Some(n) or None."},
	{"toDouble", true, "()", "Double", "def toDouble(): Double", "Parses string as floating-point Double."},
	{"toDoubleOpt", true, "()", "Option[Double]", "def toDoubleOpt(): Option[Double]", "Safely parses string as Double, returning Some(d) or None."},
	{"toULong", true, "()", "ULong", "def toULong(): ULong", "Parses string as unsigned 64-bit ULong."},
	{"toULongOpt", true, "()", "Option[ULong]", "def toULongOpt(): Option[ULong]", "Safely parses string as ULong, returning Some(u) or None."},
	{"padLeft", true, "(width: Int, pad: Char = ' ')", "String", "def padLeft(width: Int, pad: Char = ' '): String", "Left-pads string to at least width characters."},
	{"padRight", true, "(width: Int, pad: Char = ' ')", "String", "def padRight(width: Int, pad: Char = ' '): String", "Right-pads string to at least width characters."},
	{"repeat", true, "(count: Int)", "String", "def repeat(count: Int): String", "Repeats the string count times."},
	{"r", false, "", "Regex", "def r: Regex", "Compiles this string literal into a Regex instance."},
}

SEQ_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"length", false, "", "Int", "def length: Int", "Returns the number of elements in the sequence."},
	{"size", false, "", "Int", "def size: Int", "Returns the number of elements in the sequence."},
	{"isEmpty", false, "", "Boolean", "def isEmpty: Boolean", "Returns true if the sequence contains 0 elements."},
	{"nonEmpty", false, "", "Boolean", "def nonEmpty: Boolean", "Returns true if the sequence contains at least 1 element."},
	{"head", false, "", "T", "def head: T", "Returns the first element (panics if empty)."},
	{"headOption", false, "", "Option[T]", "def headOption: Option[T]", "Returns Some(first) or None if empty."},
	{"last", false, "", "T", "def last: T", "Returns the last element (panics if empty)."},
	{"lastOption", false, "", "Option[T]", "def lastOption: Option[T]", "Returns Some(last) or None if empty."},
	{"tail", false, "", "List[T]", "def tail: List[T]", "Returns a new List[T] containing all elements after the first."},
	{"take", true, "(n: Int)", "List[T]", "def take(n: Int): List[T]", "Returns up to the first n elements as a List[T]."},
	{"drop", true, "(n: Int)", "List[T]", "def drop(n: Int): List[T]", "Returns remaining elements after skipping the first n as a List[T]."},
	{"slice", true, "(from: Int, until: Int)", "List[T]", "def slice(from: Int, until: Int): List[T]", "Extracts elements in index range [from, until) as a List[T]."},
	{"reverse", false, "", "List[T]", "def reverse: List[T]", "Returns a new List[T] with elements in reverse order."},
	{"contains", true, "(elem: T)", "Boolean", "def contains(elem: T): Boolean", "Returns true if elem is structurally equal to any element."},
	{"indexOf", true, "(elem: T)", "Int", "def indexOf(elem: T): Int", "Returns index of first matching element, or -1."},
	{"map", true, "(fn: T => U)", "List[U]", "def map[U](fn: T => U): List[U]", "Transforms every element using fn into a new List[U]."},
	{"flatMap", true, "(fn: T => Seq[U])", "List[U]", "def flatMap[U](fn: T => Seq[U]): List[U]", "Maps fn over elements and concatenates the results into a List[U]."},
	{"filter", true, "(pred: T => Boolean)", "List[T]", "def filter(pred: T => Boolean): List[T]", "Retains elements satisfying pred in a new List[T]."},
	{"filterNot", true, "(pred: T => Boolean)", "List[T]", "def filterNot(pred: T => Boolean): List[T]", "Retains elements for which pred returns false in a new List[T]."},
	{"find", true, "(pred: T => Boolean)", "Option[T]", "def find(pred: T => Boolean): Option[T]", "Returns Some(first) element matching pred, or None."},
	{"exists", true, "(pred: T => Boolean)", "Boolean", "def exists(pred: T => Boolean): Boolean", "Returns true if at least one element satisfies pred."},
	{"forall", true, "(pred: T => Boolean)", "Boolean", "def forall(pred: T => Boolean): Boolean", "Returns true if every element satisfies pred."},
	{"count", true, "(pred: T => Boolean)", "Int", "def count(pred: T => Boolean): Int", "Counts elements satisfying pred."},
	{"foldLeft", true, "(init: U, op: (U, T) => U)", "U", "def foldLeft[U](init: U, op: (U, T) => U): U", "Left-associative fold starting from accumulator init."},
	{"foldRight", true, "(init: U, op: (T, U) => U)", "U", "def foldRight[U](init: U, op: (T, U) => U): U", "Right-associative fold ending with accumulator init."},
	{"reduce", true, "(op: (T, T) => T)", "T", "def reduce(op: (T, T) => T): T", "Reduces non-empty sequence using binary operator op."},
	{"foreach", true, "(fn: T => Unit)", "Unit", "def foreach(fn: T => Unit): Unit", "Applies fn to each element for side effects."},
	{"zip", true, "(other: Seq[U])", "List[(T, U)]", "def zip[U](other: Seq[U]): List[(T, U)]", "Pairs elements with corresponding elements of other into a List[(T, U)]."},
	{"zipWithIndex", false, "", "List[(T, Int)]", "def zipWithIndex: List[(T, Int)]", "Pairs each element with its 0-based index into a List[(T, Int)]."},
	{"mkString", true, "(sep: String = \"\")", "String", "def mkString(sep: String = \"\"): String", "Formats all elements separated by sep (or (start, sep, end))."},
	{"sorted", false, "", "List[T]", "def sorted: List[T]", "Returns elements sorted in natural ascending order (or sorted(ord: Ordering[T])) as a List[T]."},
	{"sortBy", true, "(keyFn: T => K)", "List[T]", "def sortBy[K](keyFn: T => K): List[T]", "Sorts elements by comparing keyFn(elem) into a new List[T]."},
	{"sortWith", true, "(lt: (T, T) => Boolean)", "List[T]", "def sortWith(lt: (T, T) => Boolean): List[T]", "Sorts elements using custom strict-less-than comparator lt into a new List[T]."},
	{"distinct", false, "", "List[T]", "def distinct: List[T]", "Removes duplicate elements while preserving first-seen order in a new List[T]."},
	{"groupBy", true, "(keyFn: T => K)", "Map[K, List[T]]", "def groupBy[K](keyFn: T => K): Map[K, List[T]]", "Groups elements into a Map keyed by keyFn(elem)."},
	{"partition", true, "(pred: T => Boolean)", "(List[T], List[T])", "def partition(pred: T => Boolean): (List[T], List[T])", "Splits sequence into (matching, nonMatching) List[T] pairs."},
	{"sum", false, "", "T", "def sum: T", "Sums numeric elements in the sequence."},
	{"toList", false, "", "List[T]", "def toList: List[T]", "Converts sequence into an immutable List[T]."},
	{"toArray", false, "", "Array[T]", "def toArray: Array[T]", "Copies sequence into a contiguous Array[T]."},
	{"iterator", false, "", "Iterator[T]", "def iterator: Iterator[T]", "Returns a lazy O(1)-memory Iterator[T] over this sequence."},
	{"view", false, "", "Iterator[T]", "def view: Iterator[T]", "Returns a lazy streaming view (Iterator[T]) over this sequence."},
	{"concat", true, "(other: Seq[T])", "List[T]", "def concat(other: Iterable[T]): List[T]", "Concatenates this sequence with other into a List[T] (also available as ++)."},
}

ARRAY_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"length", false, "", "Int", "def length: Int", "Returns the number of elements in the array."},
	{"size", false, "", "Int", "def size: Int", "Returns the number of elements in the array."},
	{"isEmpty", false, "", "Boolean", "def isEmpty: Boolean", "Returns true if the array contains 0 elements."},
	{"nonEmpty", false, "", "Boolean", "def nonEmpty: Boolean", "Returns true if the array contains at least 1 element."},
	{"head", false, "", "T", "def head: T", "Returns the first element (panics if empty)."},
	{"headOption", false, "", "Option[T]", "def headOption: Option[T]", "Returns Some(first) or None if empty."},
	{"last", false, "", "T", "def last: T", "Returns the last element (panics if empty)."},
	{"lastOption", false, "", "Option[T]", "def lastOption: Option[T]", "Returns Some(last) or None if empty."},
	{"tail", false, "", "Array[T]", "def tail: Array[T]", "Returns a new Array[T] containing all elements after the first."},
	{"take", true, "(n: Int)", "Array[T]", "def take(n: Int): Array[T]", "Returns up to the first n elements as a new Array[T]."},
	{"drop", true, "(n: Int)", "Array[T]", "def drop(n: Int): Array[T]", "Returns remaining elements after skipping the first n as a new Array[T]."},
	{"slice", true, "(from: Int, until: Int)", "Array[T]", "def slice(from: Int, until: Int): Array[T]", "Extracts elements in index range [from, until) as a new Array[T]."},
	{"reverse", false, "", "Array[T]", "def reverse: Array[T]", "Returns a new Array[T] with elements in reverse order."},
	{"contains", true, "(elem: T)", "Boolean", "def contains(elem: T): Boolean", "Returns true if elem is structurally equal to any element."},
	{"indexOf", true, "(elem: T)", "Int", "def indexOf(elem: T): Int", "Returns index of first matching element, or -1."},
	{"map", true, "(fn: T => U)", "Array[U]", "def map[U](fn: T => U): Array[U]", "Transforms every element using fn, preserving Array[U]."},
	{"flatMap", true, "(fn: T => Seq[U])", "Array[U]", "def flatMap[U](fn: T => Seq[U]): Array[U]", "Maps fn over elements and concatenates the results into a new Array[U]."},
	{"filter", true, "(pred: T => Boolean)", "Array[T]", "def filter(pred: T => Boolean): Array[T]", "Retains elements satisfying pred in a new Array[T]."},
	{"filterNot", true, "(pred: T => Boolean)", "Array[T]", "def filterNot(pred: T => Boolean): Array[T]", "Retains elements for which pred returns false in a new Array[T]."},
	{"find", true, "(pred: T => Boolean)", "Option[T]", "def find(pred: T => Boolean): Option[T]", "Returns Some(first) element matching pred, or None."},
	{"exists", true, "(pred: T => Boolean)", "Boolean", "def exists(pred: T => Boolean): Boolean", "Returns true if at least one element satisfies pred."},
	{"forall", true, "(pred: T => Boolean)", "Boolean", "def forall(pred: T => Boolean): Boolean", "Returns true if every element satisfies pred."},
	{"count", true, "(pred: T => Boolean)", "Int", "def count(pred: T => Boolean): Int", "Counts elements satisfying pred."},
	{"foldLeft", true, "(init: U, op: (U, T) => U)", "U", "def foldLeft[U](init: U, op: (U, T) => U): U", "Left-associative fold starting from accumulator init."},
	{"foldRight", true, "(init: U, op: (T, U) => U)", "U", "def foldRight[U](init: U, op: (T, U) => U): U", "Right-associative fold ending with accumulator init."},
	{"reduce", true, "(op: (T, T) => T)", "T", "def reduce(op: (T, T) => T): T", "Reduces non-empty array using binary operator op."},
	{"foreach", true, "(fn: T => Unit)", "Unit", "def foreach(fn: T => Unit): Unit", "Applies fn to each element for side effects."},
	{"zip", true, "(other: Seq[U])", "Array[(T, U)]", "def zip[U](other: Seq[U]): Array[(T, U)]", "Pairs elements with corresponding elements of other into an Array[(T, U)]."},
	{"zipWithIndex", false, "", "Array[(T, Int)]", "def zipWithIndex: Array[(T, Int)]", "Pairs each element with its 0-based index into an Array[(T, Int)]."},
	{"mkString", true, "(sep: String = \"\")", "String", "def mkString(sep: String = \"\"): String", "Formats all elements separated by sep (or (start, sep, end))."},
	{"sorted", false, "", "Array[T]", "def sorted: Array[T]", "Returns elements sorted in natural ascending order (or sorted(ord: Ordering[T])) as a new Array[T]."},
	{"sortBy", true, "(keyFn: T => K)", "Array[T]", "def sortBy[K](keyFn: T => K): Array[T]", "Sorts elements by comparing keyFn(elem) into a new Array[T]."},
	{"sortWith", true, "(lt: (T, T) => Boolean)", "Array[T]", "def sortWith(lt: (T, T) => Boolean): Array[T]", "Sorts elements using custom strict-less-than comparator lt into a new Array[T]."},
	{"distinct", false, "", "Array[T]", "def distinct: Array[T]", "Removes duplicate elements while preserving first-seen order in a new Array[T]."},
	{"groupBy", true, "(keyFn: T => K)", "Map[K, List[T]]", "def groupBy[K](keyFn: T => K): Map[K, List[T]]", "Groups elements into a Map keyed by keyFn(elem)."},
	{"partition", true, "(pred: T => Boolean)", "(Array[T], Array[T])", "def partition(pred: T => Boolean): (Array[T], Array[T])", "Splits array into (matching, nonMatching) Array[T] pairs."},
	{"sum", false, "", "T", "def sum: T", "Sums numeric elements in the array."},
	{"toList", false, "", "List[T]", "def toList: List[T]", "Converts array into an immutable List[T]."},
	{"toArray", false, "", "Array[T]", "def toArray: Array[T]", "Copies elements into a contiguous Array[T]."},
	{"iterator", false, "", "Iterator[T]", "def iterator: Iterator[T]", "Returns a lazy O(1)-memory Iterator[T] over this array."},
	{"view", false, "", "Iterator[T]", "def view: Iterator[T]", "Returns a lazy streaming view (Iterator[T]) over this array."},
	{"concat", true, "(other: Seq[T])", "Array[T]", "def concat(other: Iterable[T]): Array[T]", "Concatenates this array with other into a new Array[T] (also available as ++)."},
}

ARRAY_BUFFER_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"length", false, "", "Int", "def length: Int", "Returns the number of elements currently in the ArrayBuffer."},
	{"size", false, "", "Int", "def size: Int", "Returns the number of elements currently in the ArrayBuffer."},
	{"isEmpty", false, "", "Boolean", "def isEmpty: Boolean", "Returns true if the ArrayBuffer contains 0 elements."},
	{"nonEmpty", false, "", "Boolean", "def nonEmpty: Boolean", "Returns true if the ArrayBuffer contains at least 1 element."},
	{"head", false, "", "T", "def head: T", "Returns the first element (panics if empty)."},
	{"headOption", false, "", "Option[T]", "def headOption: Option[T]", "Returns Some(first) or None if empty."},
	{"last", false, "", "T", "def last: T", "Returns the last element (panics if empty)."},
	{"lastOption", false, "", "Option[T]", "def lastOption: Option[T]", "Returns Some(last) or None if empty."},
	{"tail", false, "", "ArrayBuffer[T]", "def tail: ArrayBuffer[T]", "Returns a new ArrayBuffer[T] containing all elements after the first."},
	{"take", true, "(n: Int)", "ArrayBuffer[T]", "def take(n: Int): ArrayBuffer[T]", "Returns up to the first n elements as a new ArrayBuffer[T]."},
	{"drop", true, "(n: Int)", "ArrayBuffer[T]", "def drop(n: Int): ArrayBuffer[T]", "Returns remaining elements after skipping the first n as a new ArrayBuffer[T]."},
	{"slice", true, "(from: Int, until: Int)", "ArrayBuffer[T]", "def slice(from: Int, until: Int): ArrayBuffer[T]", "Extracts elements in index range [from, until) as a new ArrayBuffer[T]."},
	{"reverse", false, "", "ArrayBuffer[T]", "def reverse: ArrayBuffer[T]", "Returns a new ArrayBuffer[T] with elements in reverse order."},
	{"contains", true, "(elem: T)", "Boolean", "def contains(elem: T): Boolean", "Returns true if elem is structurally equal to any element."},
	{"indexOf", true, "(elem: T)", "Int", "def indexOf(elem: T): Int", "Returns index of first matching element, or -1."},
	{"map", true, "(fn: T => U)", "ArrayBuffer[U]", "def map[U](fn: T => U): ArrayBuffer[U]", "Transforms every element using fn into a new ArrayBuffer[U], preserving collection type."},
	{"flatMap", true, "(fn: T => Seq[U])", "ArrayBuffer[U]", "def flatMap[U](fn: T => Seq[U]): ArrayBuffer[U]", "Maps fn over elements and concatenates the results into a new ArrayBuffer[U]."},
	{"filter", true, "(pred: T => Boolean)", "ArrayBuffer[T]", "def filter(pred: T => Boolean): ArrayBuffer[T]", "Retains elements satisfying pred in a new ArrayBuffer[T], preserving collection type."},
	{"filterNot", true, "(pred: T => Boolean)", "ArrayBuffer[T]", "def filterNot(pred: T => Boolean): ArrayBuffer[T]", "Retains elements for which pred returns false in a new ArrayBuffer[T]."},
	{"find", true, "(pred: T => Boolean)", "Option[T]", "def find(pred: T => Boolean): Option[T]", "Returns Some(first) element matching pred, or None."},
	{"exists", true, "(pred: T => Boolean)", "Boolean", "def exists(pred: T => Boolean): Boolean", "Returns true if at least one element satisfies pred."},
	{"forall", true, "(pred: T => Boolean)", "Boolean", "def forall(pred: T => Boolean): Boolean", "Returns true if every element satisfies pred."},
	{"count", true, "(pred: T => Boolean)", "Int", "def count(pred: T => Boolean): Int", "Counts elements satisfying pred."},
	{"foldLeft", true, "(init: U, op: (U, T) => U)", "U", "def foldLeft[U](init: U, op: (U, T) => U): U", "Left-associative fold starting from accumulator init."},
	{"foldRight", true, "(init: U, op: (T, U) => U)", "U", "def foldRight[U](init: U, op: (T, U) => U): U", "Right-associative fold ending with accumulator init."},
	{"reduce", true, "(op: (T, T) => T)", "T", "def reduce(op: (T, T) => T): T", "Reduces non-empty ArrayBuffer using binary operator op."},
	{"foreach", true, "(fn: T => Unit)", "Unit", "def foreach(fn: T => Unit): Unit", "Applies fn to each element for side effects."},
	{"zip", true, "(other: Seq[U])", "ArrayBuffer[(T, U)]", "def zip[U](other: Seq[U]): ArrayBuffer[(T, U)]", "Pairs elements with corresponding elements of other into a new ArrayBuffer[(T, U)]."},
	{"zipWithIndex", false, "", "ArrayBuffer[(T, Int)]", "def zipWithIndex: ArrayBuffer[(T, Int)]", "Pairs each element with its 0-based index into a new ArrayBuffer[(T, Int)]."},
	{"mkString", true, "(sep: String = \"\")", "String", "def mkString(sep: String = \"\"): String", "Formats all elements separated by sep (or (start, sep, end))."},
	{"sorted", false, "", "ArrayBuffer[T]", "def sorted: ArrayBuffer[T]", "Returns elements sorted in natural ascending order (or sorted(ord: Ordering[T])) as a new ArrayBuffer[T]."},
	{"sortBy", true, "(keyFn: T => K)", "ArrayBuffer[T]", "def sortBy[K](keyFn: T => K): ArrayBuffer[T]", "Sorts elements by comparing keyFn(elem) into a new ArrayBuffer[T]."},
	{"sortWith", true, "(lt: (T, T) => Boolean)", "ArrayBuffer[T]", "def sortWith(lt: (T, T) => Boolean): ArrayBuffer[T]", "Sorts elements using custom strict-less-than comparator lt into a new ArrayBuffer[T]."},
	{"distinct", false, "", "ArrayBuffer[T]", "def distinct: ArrayBuffer[T]", "Removes duplicate elements while preserving first-seen order in a new ArrayBuffer[T]."},
	{"groupBy", true, "(keyFn: T => K)", "Map[K, List[T]]", "def groupBy[K](keyFn: T => K): Map[K, List[T]]", "Groups elements into a Map keyed by keyFn(elem)."},
	{"partition", true, "(pred: T => Boolean)", "(ArrayBuffer[T], ArrayBuffer[T])", "def partition(pred: T => Boolean): (ArrayBuffer[T], ArrayBuffer[T])", "Splits ArrayBuffer into (matching, nonMatching) ArrayBuffer[T] pairs."},
	{"sum", false, "", "T", "def sum: T", "Sums numeric elements in the ArrayBuffer."},
	{"toList", false, "", "List[T]", "def toList: List[T]", "Snapshots this ArrayBuffer into an immutable List[T]."},
	{"toArray", false, "", "Array[T]", "def toArray: Array[T]", "Copies elements into a contiguous Array[T]."},
	{"iterator", false, "", "Iterator[T]", "def iterator: Iterator[T]", "Returns a lazy O(1)-memory Iterator[T] over this ArrayBuffer."},
	{"view", false, "", "Iterator[T]", "def view: Iterator[T]", "Returns a lazy streaming view (Iterator[T]) over this ArrayBuffer."},
	{"concat", true, "(other: Seq[T])", "ArrayBuffer[T]", "def concat(other: Iterable[T]): ArrayBuffer[T]", "Concatenates this ArrayBuffer with other into a new ArrayBuffer[T] (also available as ++)."},
}

ARRAY_BUFFER_EXTRA_MEMBERS := [?]StdMemberInfo{
	{"append", true, "(elem: T)", "Unit", "def append(elem: T): Unit", "Appends elem in place (non-mutating combinators like map, filter, distinct, sorted return a new ArrayBuffer[T], preserving collection type)."},
	{"push", true, "(elem: T)", "Unit", "def push(elem: T): Unit", "Appends elem to the end of the ArrayBuffer."},
	{"prepend", true, "(elem: T)", "Unit", "def prepend(elem: T): Unit", "Prepends elem to the front of the ArrayBuffer."},
	{"appendAll", true, "(elems: Seq[T])", "Unit", "def appendAll(elems: Seq[T]): Unit", "Appends all elements from elems in place."},
	{"pop", true, "()", "Option[T]", "def pop(): Option[T]", "Removes and returns Some(last), or None if empty."},
	{"insert", true, "(index: Int, elem: T)", "Unit", "def insert(index: Int, elem: T): Unit", "Inserts elem at index, shifting subsequent elements."},
	{"removeAt", true, "(index: Int)", "T", "def removeAt(index: Int): T", "Removes and returns the element at index."},
	{"clear", true, "()", "Unit", "def clear(): Unit", "Removes all elements from the ArrayBuffer."},
}

OPTION_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"isDefined", false, "", "Boolean", "def isDefined: Boolean", "Returns true if this Option is Some(_)."},
	{"isEmpty", false, "", "Boolean", "def isEmpty: Boolean", "Returns true if this Option is None."},
	{"nonEmpty", false, "", "Boolean", "def nonEmpty: Boolean", "Returns true if this Option is Some(_)."},
	{"get", true, "()", "T", "def get(): T", "Unwraps Some(v) or panics on None."},
	{"unwrap", true, "()", "T", "def unwrap(): T", "Unwraps Some(v) or panics on None (alias for get)."},
	{"getOrElse", true, "(fallback: T)", "T", "def getOrElse(fallback: T): T", "Returns inner value if Some, otherwise fallback."},
	{"orElse", true, "(alt: Option[T])", "Option[T]", "def orElse(alt: Option[T]): Option[T]", "Returns this Option if Some, otherwise alt."},
	{"map", true, "(fn: T => U)", "Option[U]", "def map[U](fn: T => U): Option[U]", "Transforms inner value with fn if Some."},
	{"flatMap", true, "(fn: T => Option[U])", "Option[U]", "def flatMap[U](fn: T => Option[U]): Option[U]", "Chains an Option-returning function fn if Some."},
	{"filter", true, "(pred: T => Boolean)", "Option[T]", "def filter(pred: T => Boolean): Option[T]", "Keeps Some(v) only if pred(v) is true."},
	{"contains", true, "(elem: T)", "Boolean", "def contains(elem: T): Boolean", "Returns true if Some(v) and v == elem."},
	{"exists", true, "(pred: T => Boolean)", "Boolean", "def exists(pred: T => Boolean): Boolean", "Returns true if Some(v) and pred(v) holds."},
	{"forall", true, "(pred: T => Boolean)", "Boolean", "def forall(pred: T => Boolean): Boolean", "Returns true on None or if pred(v) holds."},
	{"foreach", true, "(fn: T => Unit)", "Unit", "def foreach(fn: T => Unit): Unit", "Invokes fn(v) if Some(v)."},
	{"toList", false, "", "List[T]", "def toList: List[T]", "Returns List(v) if Some(v), or Nil if None."},
	{"iterator", false, "", "Iterator[T]", "def iterator: Iterator[T]", "Returns a 0- or 1-element lazy Iterator[T]."},
}

RESULT_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"isOk", false, "", "Boolean", "def isOk: Boolean", "Returns true if this Result is Ok(_)."},
	{"isErr", false, "", "Boolean", "def isErr: Boolean", "Returns true if this Result is Err(_)."},
	{"unwrap", true, "()", "T", "def unwrap(): T", "Returns v if Ok(v), or panics on Err."},
	{"unwrapErr", true, "()", "E", "def unwrapErr(): E", "Returns e if Err(e), or panics on Ok."},
	{"unwrapOr", true, "(fallback: T)", "T", "def unwrapOr(fallback: T): T", "Returns v if Ok(v), otherwise fallback."},
	{"getOrElse", true, "(fallback: T)", "T", "def getOrElse(fallback: T): T", "Returns v if Ok(v), otherwise fallback."},
	{"map", true, "(fn: T => U)", "Result[U, E]", "def map[U](fn: T => U): Result[U, E]", "Transforms Ok value using fn, leaving Err untouched."},
	{"mapErr", true, "(fn: E => F)", "Result[T, F]", "def mapErr[F](fn: E => F): Result[T, F]", "Transforms Err value using fn, leaving Ok untouched."},
	{"flatMap", true, "(fn: T => Result[U, E])", "Result[U, E]", "def flatMap[U](fn: T => Result[U, E]): Result[U, E]", "Chains a Result-producing function over Ok."},
	{"andThen", true, "(fn: T => Result[U, E])", "Result[U, E]", "def andThen[U](fn: T => Result[U, E]): Result[U, E]", "Alias for flatMap on Result."},
	{"toOption", false, "", "Option[T]", "def toOption: Option[T]", "Converts Ok(v) to Some(v) and Err(_) to None."},
}

MAP_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"size", false, "", "Int", "def size: Int", "Returns the number of key-value entries in the map."},
	{"isEmpty", false, "", "Boolean", "def isEmpty: Boolean", "Returns true if the map has 0 entries."},
	{"nonEmpty", false, "", "Boolean", "def nonEmpty: Boolean", "Returns true if the map has at least 1 entry."},
	{"contains", true, "(key: K)", "Boolean", "def contains(key: K): Boolean", "Returns true if key is present in the map."},
	{"get", true, "(key: K)", "Option[V]", "def get(key: K): Option[V]", "Returns Some(value) associated with key, or None."},
	{"getOrElse", true, "(key: K, fallback: V)", "V", "def getOrElse(key: K, fallback: V): V", "Returns value associated with key, or fallback if absent."},
	{"keys", false, "", "List[K]", "def keys: List[K]", "Returns all keys in the map as a List[K]."},
	{"values", false, "", "List[V]", "def values: List[V]", "Returns all values in the map as a List[V]."},
	{"entries", false, "", "List[(K, V)]", "def entries: List[(K, V)]", "Returns all (key, value) pairs as a List[(K, V)]."},
	{"toList", false, "", "List[(K, V)]", "def toList: List[(K, V)]", "Returns all (key, value) pairs as a List[(K, V)]."},
	{"updated", true, "(key: K, value: V)", "Map[K, V]", "def updated(key: K, value: V): Map[K, V]", "Returns a new Map with key bound to value."},
	{"removed", true, "(key: K)", "Map[K, V]", "def removed(key: K): Map[K, V]", "Returns a new Map without key."},
	{"foreach", true, "(fn: ((K, V)) => Unit)", "Unit", "def foreach(fn: ((K, V)) => Unit): Unit", "Iterates over all (key, value) entries."},
	{"iterator", false, "", "Iterator[(K, V)]", "def iterator: Iterator[(K, V)]", "Returns a lazy Iterator[(K, V)] over map entries."},
}

MUTABLE_MAP_EXTRA_MEMBERS := [?]StdMemberInfo{
	{"put", true, "(key: K, value: V)", "Unit", "def put(key: K, value: V): Unit", "Inserts or overwrites key with value in place."},
	{"remove", true, "(key: K)", "Option[V]", "def remove(key: K): Option[V]", "Removes key in place and returns its previous value, if any."},
	{"getOrUpdate", true, "(key: K, compute: () => V)", "V", "def getOrUpdate(key: K, compute: () => V): V", "Returns existing value for key, or inserts and returns compute()."},
	{"clear", true, "()", "Unit", "def clear(): Unit", "Removes all entries from the MutableMap."},
	{"toMap", true, "()", "Map[K, V]", "def toMap(): Map[K, V]", "Snapshots this MutableMap into an immutable Map[K, V]."},
}

SET_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"size", false, "", "Int", "def size: Int", "Returns the number of distinct elements in the set."},
	{"isEmpty", false, "", "Boolean", "def isEmpty: Boolean", "Returns true if the set is empty."},
	{"nonEmpty", false, "", "Boolean", "def nonEmpty: Boolean", "Returns true if the set is non-empty."},
	{"contains", true, "(elem: T)", "Boolean", "def contains(elem: T): Boolean", "Returns true if elem is a member of the set."},
	{"add", true, "(elem: T)", "Set[T]", "def add(elem: T): Set[T]", "Returns a set including elem (mutates in place on MutableSet)."},
	{"remove", true, "(elem: T)", "Set[T]", "def remove(elem: T): Set[T]", "Removes elem from the set."},
	{"union", true, "(other: Set[T])", "Set[T]", "def union(other: Set[T]): Set[T]", "Returns the set union of this set and other."},
	{"intersect", true, "(other: Set[T])", "Set[T]", "def intersect(other: Set[T]): Set[T]", "Returns the set intersection of this set and other."},
	{"diff", true, "(other: Set[T])", "Set[T]", "def diff(other: Set[T]): Set[T]", "Returns elements in this set that are not in other."},
	{"subsetOf", true, "(other: Set[T])", "Boolean", "def subsetOf(other: Set[T]): Boolean", "Returns true if every element of this set belongs to other."},
	{"toList", false, "", "List[T]", "def toList: List[T]", "Returns the set's elements as a List[T]."},
	{"foreach", true, "(fn: T => Unit)", "Unit", "def foreach(fn: T => Unit): Unit", "Applies fn to each element in the set."},
	{"iterator", false, "", "Iterator[T]", "def iterator: Iterator[T]", "Returns a lazy Iterator[T] over set elements."},
}

BYTES_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"length", false, "", "Int", "def length: Int", "Returns the number of bytes in the buffer."},
	{"size", false, "", "Int", "def size: Int", "Returns the number of bytes in the buffer."},
	{"isEmpty", false, "", "Boolean", "def isEmpty: Boolean", "Returns true if length == 0."},
	{"get", true, "(index: Int)", "Int", "def get(index: Int): Int", "Reads unsigned byte (0..255) at index."},
	{"set", true, "(index: Int, value: Int)", "Unit", "def set(index: Int, value: Int): Unit", "Writes byte value (0..255) at index."},
	{"slice", true, "(start: Int, endExclusive: Int)", "Bytes", "def slice(start: Int, endExclusive: Int): Bytes", "Copies byte range [start, endExclusive) into a new Bytes buffer."},
	{"concat", true, "(other: Bytes)", "Bytes", "def concat(other: Bytes): Bytes", "Concatenates this buffer with other."},
	{"toUtf8", true, "()", "String", "def toUtf8(): String", "Decodes UTF-8 bytes into a String."},
	{"toHex", true, "()", "String", "def toHex(): String", "Encodes bytes as a lowercase hexadecimal String."},
	{"toBase64", true, "()", "String", "def toBase64(): String", "Encodes bytes as a standard RFC 4648 Base64 String."},
	{"toBase64Url", true, "()", "String", "def toBase64Url(): String", "Encodes bytes as an unpadded URL-safe Base64 String."},
	{"readF32LE", true, "(offset: Int)", "Double", "def readF32LE(offset: Int): Double", "Reads a 32-bit IEEE-754 little-endian float at byte offset as Double."},
	{"readF32BE", true, "(offset: Int)", "Double", "def readF32BE(offset: Int): Double", "Reads a 32-bit IEEE-754 big-endian float at byte offset as Double."},
	{"writeF32LE", true, "(offset: Int, value: Double)", "Unit", "def writeF32LE(offset: Int, value: Double): Unit", "Writes value as a 32-bit IEEE-754 little-endian float at byte offset."},
	{"writeF32BE", true, "(offset: Int, value: Double)", "Unit", "def writeF32BE(offset: Int, value: Double): Unit", "Writes value as a 32-bit IEEE-754 big-endian float at byte offset."},
	{"readU64LE", true, "(offset: Int)", "ULong", "def readU64LE(offset: Int): ULong", "Reads an unsigned 64-bit little-endian integer at byte offset."},
	{"readU64BE", true, "(offset: Int)", "ULong", "def readU64BE(offset: Int): ULong", "Reads an unsigned 64-bit big-endian integer at byte offset."},
	{"writeU64LE", true, "(offset: Int, value: ULong)", "Unit", "def writeU64LE(offset: Int, value: ULong): Unit", "Writes an unsigned 64-bit little-endian integer at byte offset."},
	{"writeU64BE", true, "(offset: Int, value: ULong)", "Unit", "def writeU64BE(offset: Int, value: ULong): Unit", "Writes an unsigned 64-bit big-endian integer at byte offset."},
	{"toList", false, "", "List[Int]", "def toList: List[Int]", "Converts bytes into a List[Int] of 0..255 values."},
	{"iterator", false, "", "Iterator[Int]", "def iterator: Iterator[Int]", "Returns a lazy Iterator[Int] over byte values."},
}

STRING_BUILDER_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"append", true, "(text: Any)", "StringBuilder", "def append(text: Any): StringBuilder", "Appends string representation of text and returns this builder."},
	{"appendLine", true, "(text: String = \"\")", "StringBuilder", "def appendLine(text: String = \"\"): StringBuilder", "Appends text followed by '\\n' and returns this builder."},
	{"appendChar", true, "(ch: Char)", "StringBuilder", "def appendChar(ch: Char): StringBuilder", "Appends Unicode character ch and returns this builder."},
	{"length", false, "", "Int", "def length: Int", "Returns current byte length of accumulated text."},
	{"isEmpty", false, "", "Boolean", "def isEmpty: Boolean", "Returns true if nothing has been appended."},
	{"clear", true, "()", "Unit", "def clear(): Unit", "Resets the builder to empty."},
	{"toString", true, "()", "String", "def toString(): String", "Materializes the accumulated UTF-8 String."},
}

FILE_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"readText", true, "()", "Result[String, IoError]", "def readText(): Result[String, IoError]", "Reads remaining bytes from current offset as UTF-8 text."},
	{"readBytes", true, "(maxBytes: Int)", "Result[Bytes, IoError]", "def readBytes(maxBytes: Int): Result[Bytes, IoError]", "Reads up to maxBytes into a Bytes buffer."},
	{"readLine", true, "()", "Result[Option[String], IoError]", "def readLine(): Result[Option[String], IoError]", "Reads the next line, or Ok(None) at EOF."},
	{"hasData", true, "(timeoutMs: Int = 0)", "Result[Boolean, IoError]", "def hasData(timeoutMs: Int = 0): Result[Boolean, IoError]", "Polls whether buffered or OS-ready readable bytes are available within timeoutMs without blocking."},
	{"readAvailable", true, "(maxBytes: Int = 4096)", "Result[Bytes, IoError]", "def readAvailable(maxBytes: Int = 4096): Result[Bytes, IoError]", "Reads immediately available bytes up to maxBytes without blocking for EOF."},
	{"readAvailableString", true, "(maxBytes: Int = 4096)", "Result[String, IoError]", "def readAvailableString(maxBytes: Int = 4096): Result[String, IoError]", "Reads immediately available UTF-8 text up to maxBytes without blocking for EOF."},
	{"isClosed", false, "", "Boolean", "def isClosed: Boolean", "True if this File handle has been closed."},
	{"isEof", false, "", "Boolean", "def isEof: Boolean", "True if this File/pipe handle is closed or at peer hangup with no unread bytes."},
	{"lines", false, "", "Iterator[String]", "def lines: Iterator[String]", "Returns a lazy line-by-line Iterator[String] over this open File."},
	{"writeText", true, "(text: String)", "Result[Int, IoError]", "def writeText(text: String): Result[Int, IoError]", "Writes UTF-8 text and returns bytes written."},
	{"writeLine", true, "(line: String)", "Result[Int, IoError]", "def writeLine(line: String): Result[Int, IoError]", "Writes line followed by '\\n'."},
	{"writeBytes", true, "(data: Bytes)", "Result[Int, IoError]", "def writeBytes(data: Bytes): Result[Int, IoError]", "Writes raw Bytes and returns bytes written."},
	{"seek", true, "(origin: SeekFrom)", "Result[Int, IoError]", "def seek(origin: SeekFrom): Result[Int, IoError]", "Seeks to origin and returns the new byte offset."},
	{"tell", true, "()", "Result[Int, IoError]", "def tell(): Result[Int, IoError]", "Returns current byte offset in the file."},
	{"size", true, "()", "Result[Int, IoError]", "def size(): Result[Int, IoError]", "Returns total size of the open file in bytes."},
	{"flush", true, "()", "Result[Unit, IoError]", "def flush(): Result[Unit, IoError]", "Flushes buffered writes to the OS."},
	{"close", true, "()", "Result[Unit, IoError]", "def close(): Result[Unit, IoError]", "Closes the underlying OS file descriptor."},
}

REGEX_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"isMatch", true, "(text: String)", "Boolean", "def isMatch(text: String): Boolean", "Returns true if this regex matches anywhere in text."},
	{"test", true, "(text: String)", "Boolean", "def test(text: String): Boolean", "Alias for isMatch(text)."},
	{"findFirst", true, "(text: String)", "Option[RegexMatch]", "def findFirst(text: String): Option[RegexMatch]", "Finds the first RegexMatch in text, or None."},
	{"findAll", true, "(text: String)", "List[RegexMatch]", "def findAll(text: String): List[RegexMatch]", "Finds all non-overlapping RegexMatch occurrences in text."},
	{"replaceFirst", true, "(text: String, replacement: String)", "String", "def replaceFirst(text: String, replacement: String): String", "Replaces the first match (supporting $0..$9 group references)."},
	{"replaceAll", true, "(text: String, replacement: String)", "String", "def replaceAll(text: String, replacement: String): String", "Replaces all non-overlapping matches (supporting $0..$9)."},
	{"split", true, "(text: String)", "List[String]", "def split(text: String): List[String]", "Splits text around matches of this regex."},
}

REGEX_MATCH_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"matched", false, "", "String", "val matched: String", "Full matched substring ($0)."},
	{"text", false, "", "String", "val text: String", "Full matched substring ($0)."},
	{"start", false, "", "Int", "val start: Int", "Start byte offset of the match."},
	{"end", false, "", "Int", "val end: Int", "Exclusive end byte offset of the match."},
	{"groups", false, "", "List[String]", "val groups: List[String]", "Captured sub-groups ($1..$N) as a List[String]."},
	{"group", true, "(idx: Int)", "Option[String]", "def group(idx: Int): Option[String]", "Returns capture group idx (0 for whole match), or None."},
}

DATETIME_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"year", false, "", "Int", "val year: Int", "4-digit calendar year."},
	{"month", false, "", "Int", "val month: Int", "Calendar month (1..12)."},
	{"day", false, "", "Int", "val day: Int", "Day of month (1..31)."},
	{"hour", false, "", "Int", "val hour: Int", "Hour of day (0..23)."},
	{"minute", false, "", "Int", "val minute: Int", "Minute (0..59)."},
	{"second", false, "", "Int", "val second: Int", "Second (0..59)."},
	{"millis", false, "", "Int", "val millis: Int", "Millisecond (0..999)."},
	{"offsetMinutes", false, "", "Int", "val offsetMinutes: Int", "UTC timezone offset in minutes."},
	{"unixMillis", false, "", "Int", "val unixMillis: Int", "Milliseconds since 1970-01-01T00:00:00Z."},
	{"unixSeconds", false, "", "Int", "val unixSeconds: Int", "Whole seconds since 1970-01-01T00:00:00Z."},
	{"dayOfWeek", false, "", "Int", "def dayOfWeek: Int", "ISO day of week (1 = Monday .. 7 = Sunday)."},
	{"dayOfYear", false, "", "Int", "def dayOfYear: Int", "Ordinal day of year (1..366)."},
	{"isLeapYear", false, "", "Boolean", "def isLeapYear: Boolean", "True if year is a Gregorian leap year."},
	{"toUtc", false, "", "DateTime", "def toUtc: DateTime", "Converts this DateTime to UTC (offsetMinutes = 0)."},
	{"toIso8601", false, "", "String", "val toIso8601: String", "ISO-8601 representation of this DateTime."},
	{"toRfc2822", false, "", "String", "def toRfc2822: String", "RFC 2822 / HTTP-date formatted representation."},
	{"format", true, "(pattern: String)", "String", "def format(pattern: String): String", "Formats DateTime using pattern tokens (e.g. \"yyyy-MM-dd HH:mm:ss XXX\")."},
	{"plus", true, "(dur: Duration)", "DateTime", "def plus(dur: Duration): DateTime", "Shifts DateTime forward by dur (also dt + dur)."},
	{"minus", true, "(durOrOther: Duration | DateTime)", "DateTime | Duration", "def minus(durOrOther: Duration | DateTime): DateTime | Duration", "Shifts backward by Duration, or computes Duration difference from another DateTime."},
	{"diff", true, "(other: DateTime)", "Duration", "def diff(other: DateTime): Duration", "Returns signed Duration (this - other)."},
	{"until", true, "(end: DateTime)", "Duration", "def until(end: DateTime): Duration", "Returns signed Duration from this until end."},
	{"plusMillis", true, "(delta: Int)", "DateTime", "def plusMillis(delta: Int): DateTime", "Returns a new DateTime shifted by delta milliseconds."},
	{"plusSeconds", true, "(delta: Int)", "DateTime", "def plusSeconds(delta: Int): DateTime", "Returns a new DateTime shifted by delta seconds."},
	{"plusMinutes", true, "(delta: Int)", "DateTime", "def plusMinutes(delta: Int): DateTime", "Returns a new DateTime shifted by delta minutes."},
	{"plusHours", true, "(delta: Int)", "DateTime", "def plusHours(delta: Int): DateTime", "Returns a new DateTime shifted by delta hours."},
	{"plusDays", true, "(delta: Int)", "DateTime", "def plusDays(delta: Int): DateTime", "Returns a new DateTime shifted by delta days."},
	{"plusWeeks", true, "(delta: Int)", "DateTime", "def plusWeeks(delta: Int): DateTime", "Returns a new DateTime shifted by delta weeks."},
	{"plusMonths", true, "(delta: Int)", "DateTime", "def plusMonths(delta: Int): DateTime", "Shifts calendar months with end-of-month leap-year clamping."},
	{"plusYears", true, "(delta: Int)", "DateTime", "def plusYears(delta: Int): DateTime", "Shifts calendar years with Feb 29 leap-year clamping."},
	{"isBefore", true, "(other: DateTime)", "Boolean", "def isBefore(other: DateTime): Boolean", "True if this instant precedes other."},
	{"isAfter", true, "(other: DateTime)", "Boolean", "def isAfter(other: DateTime): Boolean", "True if this instant follows other."},
}

DURATION_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"nanos", false, "", "Int", "val nanos: Int", "Total signed nanoseconds in this Duration."},
	{"toNanos", false, "", "Int", "def toNanos: Int", "Total signed nanoseconds."},
	{"toMicros", false, "", "Int", "def toMicros: Int", "Whole microseconds."},
	{"toMillis", false, "", "Int", "def toMillis: Int", "Whole milliseconds."},
	{"toSeconds", false, "", "Int", "def toSeconds: Int", "Whole seconds."},
	{"toSecondsDouble", false, "", "Double", "def toSecondsDouble: Double", "Fractional seconds as Double."},
	{"toMinutes", false, "", "Int", "def toMinutes: Int", "Whole minutes."},
	{"toHours", false, "", "Int", "def toHours: Int", "Whole hours."},
	{"toDays", false, "", "Int", "def toDays: Int", "Whole 24-hour days."},
	{"isZero", false, "", "Boolean", "def isZero: Boolean", "True if duration is 0ns."},
	{"isNegative", false, "", "Boolean", "def isNegative: Boolean", "True if duration < 0ns."},
	{"isPositive", false, "", "Boolean", "def isPositive: Boolean", "True if duration > 0ns."},
	{"abs", false, "", "Duration", "def abs: Duration", "Absolute non-negative Duration."},
	{"negated", false, "", "Duration", "def negated: Duration", "Negated Duration (also -dur)."},
	{"toIso8601", false, "", "String", "def toIso8601: String", "Formats Duration as ISO-8601 (e.g. \"PT1H30M\")."},
	{"formatHuman", false, "", "String", "def formatHuman: String", "Formats Duration as concise human text (e.g. \"1h30m\", \"250ms\")."},
	{"plus", true, "(other: Duration)", "Duration", "def plus(other: Duration): Duration", "Adds two Durations (also d1 + d2)."},
	{"minus", true, "(other: Duration)", "Duration", "def minus(other: Duration): Duration", "Subtracts other from this Duration (also d1 - d2)."},
	{"multipliedBy", true, "(factor: Int | Double)", "Duration", "def multipliedBy(factor: Int | Double): Duration", "Scales Duration by factor (also dur * factor)."},
	{"dividedBy", true, "(divisor: Int | Double | Duration)", "Duration | Double", "def dividedBy(divisor: Int | Double | Duration): Duration | Double", "Divides Duration by scalar or computes ratio of two Durations."},
}

PROCESS_RESULT_MEMBERS := [?]StdMemberInfo{
	{"exitCode", false, "", "Int", "val exitCode: Int", "Process exit status code (0 typically indicates success)."},
	{"stdout", false, "", "String", "val stdout: String", "Captured standard output text."},
	{"stderr", false, "", "String", "val stderr: String", "Captured standard error text."},
	{"stdoutBytes", false, "", "Bytes", "val stdoutBytes: Bytes", "Captured raw standard output bytes."},
	{"stderrBytes", false, "", "Bytes", "val stderrBytes: Bytes", "Captured raw standard error bytes."},
	{"ok", false, "", "Boolean", "val ok: Boolean", "True when exitCode == 0 (alias: success)."},
	{"success", false, "", "Boolean", "val success: Boolean", "True when exitCode == 0."},
}

CHILD_PROCESS_MEMBERS := [?]StdMemberInfo{
	{"pid", false, "", "Int", "def pid: Int", "Operating system process ID of the spawned child."},
	{"stdin", false, "", "File", "def stdin: File", "Writable File pipe connected to the child's standard input."},
	{"stdout", false, "", "File", "def stdout: File", "Readable File pipe connected to the child's standard output."},
	{"stderr", false, "", "File", "def stderr: File", "Readable File pipe connected to the child's standard error."},
	{"hasExited", false, "", "Boolean", "def hasExited: Boolean", "Non-blockingly checks whether the child process has exited."},
	{"communicate", true, "(input: String | Bytes = \"\", timeoutMs: Int = -1)", "Result[ProcessResult, IoError]", "def communicate(input: String | Bytes = \"\", timeoutMs: Int = -1): Result[ProcessResult, IoError]", "Streams input to stdin while non-blockingly draining stdout and stderr without deadlocking, then waits for exit."},
	{"poll", true, "(timeoutMs: Int = 0)", "Result[List[String], IoError]", "def poll(timeoutMs: Int = 0): Result[List[String], IoError]", "Polls child stdout and stderr pipes up to timeoutMs and returns ready stream names (\"stdout\", \"stderr\")."},
	{"sendSignal", true, "(sig: String | Int)", "Result[Unit, IoError]", "def sendSignal(sig: String | Int): Result[Unit, IoError]", "Sends an OS signal (e.g. \"SIGINT\", \"SIGTERM\", \"SIGUSR1\") to the child process."},
	{"wait", true, "()", "Result[Int, IoError]", "def wait(): Result[Int, IoError]", "Closes stdin if open and waits for child exit code."},
	{"tryWait", true, "()", "Result[Option[Int], IoError]", "def tryWait(): Result[Option[Int], IoError]", "Polls child exit code without blocking."},
	{"kill", true, "()", "Result[Unit, IoError]", "def kill(): Result[Unit, IoError]", "Forcibly kills the child process."},
	{"terminate", true, "()", "Result[Unit, IoError]", "def terminate(): Result[Unit, IoError]", "Gracefully terminates the child process."},
}

NUMERIC_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"abs", false, "", "Int", "def abs: T", "Absolute value of this integer, preserving Int, Long, or ULong."},
	{"signum", false, "", "Int", "def signum: T", "Sign of this integer (-1, 0, or 1), preserving Int, Long, or ULong (alias: sign)."},
	{"toInt", false, "", "Int", "def toInt: Int", "Converts numeric value to 64-bit Int."},
	{"toLong", false, "", "Long", "def toLong: Long", "Converts numeric value to signed 64-bit Long."},
	{"toByte", false, "", "Int", "def toByte: Int", "Truncates numeric value to signed 8-bit range (-128..127) as Int."},
	{"toUInt", false, "", "Int", "def toUInt: Int", "Masks numeric value to unsigned 32-bit range (0..4294967295) as Int."},
	{"toULong", false, "", "ULong", "def toULong: ULong", "Reinterprets/converts numeric value to unsigned 64-bit ULong."},
	{"toUnsignedString", false, "", "String", "def toUnsignedString: String", "Formats 64-bit integer as unsigned base-10 decimal String."},
	{"toHexString", false, "", "String", "def toHexString: String", "Formats 64-bit integer as unsigned lowercase hexadecimal String."},
	{"toBinaryString", false, "", "String", "def toBinaryString: String", "Formats 64-bit integer as unsigned base-2 binary String."},
	{"toDouble", false, "", "Double", "def toDouble: Double", "Converts numeric value to 64-bit Double."},
	{"toChar", false, "", "Char", "def toChar: Char", "Converts Unicode code point to Char."},
	{"toString", true, "()", "String", "def toString(): String", "Formats number as decimal String."},
}

FLOAT_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"abs", false, "", "Double", "def abs: Double", "Absolute value of this floating-point number."},
	{"signum", false, "", "Double", "def signum: Double", "Sign of this floating-point number (-1.0, 0.0, or 1.0; alias: sign)."},
	{"toInt", false, "", "Int", "def toInt: Int", "Truncates floating-point value toward zero as 64-bit Int."},
	{"toLong", false, "", "Long", "def toLong: Long", "Truncates floating-point value toward zero as signed 64-bit Long."},
	{"toByte", false, "", "Int", "def toByte: Int", "Truncates numeric value to signed 8-bit range (-128..127) as Int."},
	{"toUInt", false, "", "Int", "def toUInt: Int", "Masks truncated integer value to unsigned 32-bit range as Int."},
	{"toULong", false, "", "ULong", "def toULong: ULong", "Converts non-negative floating-point value to unsigned 64-bit ULong."},
	{"toDouble", false, "", "Double", "def toDouble: Double", "Returns this 64-bit Double value."},
	{"toString", true, "()", "String", "def toString(): String", "Formats floating-point number as decimal String."},
}

CHAR_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"isDigit", false, "", "Boolean", "def isDigit: Boolean", "True if character is an ASCII/Unicode decimal digit."},
	{"isLetter", false, "", "Boolean", "def isLetter: Boolean", "True if character is an alphabetic letter."},
	{"isLetterOrDigit", false, "", "Boolean", "def isLetterOrDigit: Boolean", "True if character is a letter or digit."},
	{"isWhitespace", false, "", "Boolean", "def isWhitespace: Boolean", "True if character is whitespace."},
	{"isUpper", false, "", "Boolean", "def isUpper: Boolean", "True if character is uppercase."},
	{"isLower", false, "", "Boolean", "def isLower: Boolean", "True if character is lowercase."},
	{"toUpper", false, "", "Char", "def toUpper: Char", "Uppercase counterpart of this character."},
	{"toLower", false, "", "Char", "def toLower: Char", "Lowercase counterpart of this character."},
	{"toInt", false, "", "Int", "def toInt: Int", "Unicode code point value as Int."},
}

ITERATOR_MODULE_MEMBERS := [?]StdMemberInfo{
	{"empty", true, "()", "Iterator[T]", "def empty[T](): Iterator[T]", "Returns an empty Iterator[T]."},
	{"of", true, "(elems: T*)", "Iterator[T]", "def of[T](elems: T*): Iterator[T]", "Creates a lazy Iterator[T] over the given elements."},
	{"range", true, "(start: Int, endExclusive: Int, step: Int = 1)", "Iterator[Int]", "def range(start: Int, endExclusive: Int, step: Int = 1): Iterator[Int]", "Lazily yields integers from start until endExclusive."},
	{"rangeInclusive", true, "(start: Int, endInclusive: Int, step: Int = 1)", "Iterator[Int]", "def rangeInclusive(start: Int, endInclusive: Int, step: Int = 1): Iterator[Int]", "Lazily yields integers from start through endInclusive."},
	{"from", true, "(start: Int, step: Int = 1)", "Iterator[Int]", "def from(start: Int, step: Int = 1): Iterator[Int]", "Creates an infinite arithmetic Iterator[Int] starting at start."},
	{"iterate", true, "(seed: T, next: T => T)", "Iterator[T]", "def iterate[T](seed: T, next: T => T): Iterator[T]", "Creates an infinite Iterator yielding seed, next(seed), next(next(seed)), ..."},
	{"continually", true, "(elemFn: () => T)", "Iterator[T]", "def continually[T](elemFn: () => T): Iterator[T]", "Creates an infinite Iterator repeatedly evaluating elemFn()."},
	{"fill", true, "(n: Int, elemFn: () => T)", "Iterator[T]", "def fill[T](n: Int, elemFn: () => T): Iterator[T]", "Lazily evaluates elemFn() n times."},
	{"unfold", true, "(init: S, step: S => Option[(T, S)])", "Iterator[T]", "def unfold[S, T](init: S, step: S => Option[(T, S)]): Iterator[T]", "Builds a lazy Iterator from state init until step returns None."},
	{"fromNext", true, "(pull: () => Option[T])", "Iterator[T]", "def fromNext[T](pull: () => Option[T]): Iterator[T]", "Wraps a stateful () => Option[T] producer as a lazy Iterator[T]."},
}

ITERATOR_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"hasNext", false, "", "Boolean", "def hasNext: Boolean", "Returns true if at least one more element is available."},
	{"next", true, "()", "T", "def next(): T", "Advances and returns the next element (panics if exhausted)."},
	{"nextOpt", true, "()", "Option[T]", "def nextOpt(): Option[T]", "Advances and returns Some(elem), or None when exhausted."},
	{"map", true, "(fn: T => U)", "Iterator[U]", "def map[U](fn: T => U): Iterator[U]", "Lazily transforms elements as they are pulled."},
	{"filter", true, "(pred: T => Boolean)", "Iterator[T]", "def filter(pred: T => Boolean): Iterator[T]", "Lazily retains elements satisfying pred."},
	{"filterNot", true, "(pred: T => Boolean)", "Iterator[T]", "def filterNot(pred: T => Boolean): Iterator[T]", "Lazily retains elements where pred returns false."},
	{"flatMap", true, "(fn: T => Iterable[U])", "Iterator[U]", "def flatMap[U](fn: T => Iterable[U]): Iterator[U]", "Lazily expands each element into a sub-iterator."},
	{"take", true, "(n: Int)", "Iterator[T]", "def take(n: Int): Iterator[T]", "Lazily yields at most the first n elements."},
	{"drop", true, "(n: Int)", "Iterator[T]", "def drop(n: Int): Iterator[T]", "Lazily skips the first n elements."},
	{"takeWhile", true, "(pred: T => Boolean)", "Iterator[T]", "def takeWhile(pred: T => Boolean): Iterator[T]", "Lazily yields elements until pred returns false."},
	{"dropWhile", true, "(pred: T => Boolean)", "Iterator[T]", "def dropWhile(pred: T => Boolean): Iterator[T]", "Lazily skips leading elements satisfying pred."},
	{"zip", true, "(other: Iterable[U])", "Iterator[(T, U)]", "def zip[U](other: Iterable[U]): Iterator[(T, U)]", "Lazily pairs elements with other until either ends."},
	{"zipWithIndex", false, "", "Iterator[(T, Int)]", "def zipWithIndex: Iterator[(T, Int)]", "Lazily pairs each element with its 0-based index."},
	{"concat", true, "(other: Iterable[T])", "Iterator[T]", "def concat(other: Iterable[T]): Iterator[T]", "Lazily chains other after this iterator (also ++)."},
	{"distinct", false, "", "Iterator[T]", "def distinct: Iterator[T]", "Lazily yields only the first occurrence of each element."},
	{"tapEach", true, "(fn: T => Unit)", "Iterator[T]", "def tapEach(fn: T => Unit): Iterator[T]", "Lazily runs side-effect fn on each yielded element."},
	{"foreach", true, "(fn: T => Unit)", "Unit", "def foreach(fn: T => Unit): Unit", "Consumes the iterator, invoking fn on every element."},
	{"foldLeft", true, "(init: U, op: (U, T) => U)", "U", "def foldLeft[U](init: U, op: (U, T) => U): U", "Consumes the iterator with a left fold in O(1) memory."},
	{"reduce", true, "(op: (T, T) => T)", "T", "def reduce(op: (T, T) => T): T", "Consumes and reduces a non-empty iterator."},
	{"reduceOpt", true, "(op: (T, T) => T)", "Option[T]", "def reduceOpt(op: (T, T) => T): Option[T]", "Consumes and reduces an iterator, returning None if empty."},
	{"find", true, "(pred: T => Boolean)", "Option[T]", "def find(pred: T => Boolean): Option[T]", "Stops at and returns Some(first) matching pred, or None."},
	{"exists", true, "(pred: T => Boolean)", "Boolean", "def exists(pred: T => Boolean): Boolean", "Short-circuits true as soon as an element satisfies pred."},
	{"forall", true, "(pred: T => Boolean)", "Boolean", "def forall(pred: T => Boolean): Boolean", "Short-circuits false as soon as an element fails pred."},
	{"count", false, "", "Int", "def count: Int", "Consumes the iterator and counts total elements."},
	{"sum", false, "", "T", "def sum: T", "Consumes and sums numeric elements."},
	{"minOpt", false, "", "Option[T]", "def minOpt: Option[T]", "Consumes and returns the smallest element, or None."},
	{"maxOpt", false, "", "Option[T]", "def maxOpt: Option[T]", "Consumes and returns the largest element, or None."},
	{"mkString", true, "(sep: String = \"\")", "String", "def mkString(sep: String = \"\"): String", "Consumes and joins formatted elements into a String."},
	{"toList", false, "", "List[T]", "def toList: List[T]", "Materializes remaining elements into a List[T]."},
	{"toArray", false, "", "Array[T]", "def toArray: Array[T]", "Materializes remaining elements into an Array[T]."},
	{"toSet", false, "", "Set[T]", "def toSet: Set[T]", "Materializes remaining elements into a Set[T]."},
	{"toMap", false, "", "Map[K, V]", "def toMap: Map[K, V]", "Materializes (key, value) pairs into a Map[K, V]."},
}

ORDERING_MODULE_MEMBERS := [?]StdMemberInfo{
	{"apply", true, "(lt: (T, T) => Boolean = ...)", "Ordering", "def Ordering[T](lt: (T, T) => Boolean): Ordering", "Constructs an Ordering from a strict-less-than predicate (or Ordering() for natural ascending order)."},
	{"natural", false, "", "Ordering", "val natural: Ordering", "Natural ascending Ordering (uses built-in order or custom compareTo)."},
	{"reverse", false, "", "Ordering", "def reverse: Ordering", "Descending Ordering (or reverses a given Ordering)."},
	{"by", true, "(keyFn: T => K)", "Ordering", "def by[T, K](keyFn: T => K): Ordering", "Creates an Ordering comparing elements by keyFn(x)."},
	{"fromLessThan", true, "(lt: (T, T) => Boolean)", "Ordering", "def fromLessThan[T](lt: (T, T) => Boolean): Ordering", "Creates an Ordering from a strict-less-than predicate."},
	{"compare", true, "(a: T, b: T)", "Int", "def compare[T](a: T, b: T): Int", "Compares a and b using natural ordering (-1, 0, or 1)."},
}

ORDERING_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"compare", true, "(a: T, b: T)", "Int", "def compare(a: T, b: T): Int", "Returns negative if a < b, 0 if equal, positive if a > b."},
	{"reverse", false, "", "Ordering", "def reverse: Ordering", "Returns the inverted Ordering."},
	{"thenBy", true, "(keyFn: T => K)", "Ordering", "def thenBy[K](keyFn: T => K): Ordering", "Breaks ties using keyFn(x)."},
	{"andThen", true, "(tieBreaker: Ordering)", "Ordering", "def andThen(tieBreaker: Ordering): Ordering", "Breaks ties using tieBreaker."},
	{"lt", true, "(a: T, b: T)", "Boolean", "def lt(a: T, b: T): Boolean", "True if a < b under this Ordering."},
	{"gt", true, "(a: T, b: T)", "Boolean", "def gt(a: T, b: T): Boolean", "True if a > b under this Ordering."},
	{"min", true, "(a: T, b: T)", "T", "def min(a: T, b: T): T", "Returns the smaller of a and b under this Ordering."},
	{"max", true, "(a: T, b: T)", "T", "def max(a: T, b: T): T", "Returns the larger of a and b under this Ordering."},
}

ULONG_MODULE_MEMBERS := [?]StdMemberInfo{
	{"MaxValue", false, "", "ULong", "val MaxValue: ULong", "Maximum unsigned 64-bit value (18446744073709551615uL / 0xFFFFFFFFFFFFFFFFuL)."},
	{"MinValue", false, "", "ULong", "val MinValue: ULong", "Minimum unsigned 64-bit value (0uL)."},
	{"ordering", false, "", "Ordering[ULong]", "val ordering: Ordering[ULong]", "Unsigned 64-bit comparator for sorted and PriorityQueue."},
	{"parse", true, "(text: String, radix: Int = 10)", "Result[ULong, String]", "def parse(text: String, radix: Int = 10): Result[ULong, String]", "Parses an unsigned 64-bit integer in base radix (2..36)."},
	{"parseOpt", true, "(text: String)", "Option[ULong]", "def parseOpt(text: String): Option[ULong]", "Safely parses base-10 unsigned 64-bit integer into Option[ULong]."},
	{"toString", true, "(x: ULong, radix: Int = 10)", "String", "def toString(x: ULong, radix: Int = 10): String", "Formats ULong as an unsigned string in base radix (2..36)."},
	{"toHex", true, "(x: ULong)", "String", "def toHex(x: ULong): String", "Formats ULong as unsigned lowercase hexadecimal."},
	{"toDouble", true, "(x: ULong)", "Double", "def toDouble(x: ULong): Double", "Converts unsigned 64-bit value to Double."},
	{"compare", true, "(a: ULong, b: ULong)", "Int", "def compare(a: ULong, b: ULong): Int", "Unsigned 64-bit comparison returning -1, 0, or 1."},
	{"lt", true, "(a: ULong, b: ULong)", "Boolean", "def lt(a: ULong, b: ULong): Boolean", "Unsigned a < b."},
	{"le", true, "(a: ULong, b: ULong)", "Boolean", "def le(a: ULong, b: ULong): Boolean", "Unsigned a <= b."},
	{"gt", true, "(a: ULong, b: ULong)", "Boolean", "def gt(a: ULong, b: ULong): Boolean", "Unsigned a > b."},
	{"ge", true, "(a: ULong, b: ULong)", "Boolean", "def ge(a: ULong, b: ULong): Boolean", "Unsigned a >= b."},
	{"divide", true, "(a: ULong, b: ULong)", "ULong", "def divide(a: ULong, b: ULong): ULong", "Unsigned 64-bit integer quotient a / b."},
	{"remainder", true, "(a: ULong, b: ULong)", "ULong", "def remainder(a: ULong, b: ULong): ULong", "Unsigned 64-bit integer remainder a % b."},
}

CRYPTO_MODULE_MEMBERS := [?]StdMemberInfo{
	{"randomBytes", true, "(n: Int)", "Bytes", "def randomBytes(n: Int): Bytes", "Generates n cryptographically secure random bytes from the OS CSPRNG."},
	{"randomHex", true, "(byteCount: Int)", "String", "def randomHex(byteCount: Int): String", "Generates byteCount random bytes encoded as 2*byteCount hex chars."},
	{"randomInt", true, "(boundOrLo: Int, hiExclusive: Int?)", "Int", "def randomInt(bound: Int): Int", "Unbiased CSPRNG integer in [0, bound) or [lo, hiExclusive)."},
	{"randomUuid", true, "()", "String", "def randomUuid(): String", "Generates an RFC 4122 v4 random UUID string."},
	{"uuidV4", true, "()", "String", "def uuidV4(): String", "Generates an RFC 9562 / 4122 version-4 random UUID string."},
	{"uuidV7", true, "()", "String", "def uuidV7(): String", "Generates a time-sortable RFC 9562 version-7 UUID string (48-bit Unix ms + 74 CSPRNG bits)."},
	{"crc32", true, "(data: String | Bytes)", "Int", "def crc32(data: String | Bytes): Int", "Computes unsigned IEEE 802.3 CRC-32 checksum."},
	{"crc32Hex", true, "(data: String | Bytes)", "String", "def crc32Hex(data: String | Bytes): String", "Computes 8-character lowercase hex CRC-32 checksum."},
	{"adler32", true, "(data: String | Bytes)", "Int", "def adler32(data: String | Bytes): Int", "Computes RFC 1950 Adler-32 checksum."},
	{"sha256", true, "(data: String | Bytes)", "String", "def sha256(data: String | Bytes): String", "Computes lowercase hex SHA-256 digest."},
	{"sha256Bytes", true, "(data: String | Bytes)", "Bytes", "def sha256Bytes(data: String | Bytes): Bytes", "Computes raw 32-byte SHA-256 digest."},
	{"sha384", true, "(data: String | Bytes)", "String", "def sha384(data: String | Bytes): String", "Computes lowercase hex SHA-384 digest."},
	{"sha512", true, "(data: String | Bytes)", "String", "def sha512(data: String | Bytes): String", "Computes lowercase hex SHA-512 digest."},
	{"sha3_256", true, "(data: String | Bytes)", "String", "def sha3_256(data: String | Bytes): String", "Computes lowercase hex SHA3-256 digest."},
	{"blake2b", true, "(data: String | Bytes)", "String", "def blake2b(data: String | Bytes): String", "Computes lowercase hex 64-byte BLAKE2b-512 digest."},
	{"blake3", true, "(data: String | Bytes, outBytes: Int = 32)", "String", "def blake3(data: String | Bytes, outBytes: Int = 32): String", "Computes lowercase hex BLAKE3 digest (with optional XOF output length)."},
	{"blake3Bytes", true, "(data: String | Bytes, outBytes: Int = 32)", "Bytes", "def blake3Bytes(data: String | Bytes, outBytes: Int = 32): Bytes", "Computes raw BLAKE3 digest bytes."},
	{"blake3Keyed", true, "(key32: String | Bytes, data: String | Bytes, outBytes: Int = 32)", "Result[String, String]", "def blake3Keyed(key32: String | Bytes, data: String | Bytes, outBytes: Int = 32): Result[String, String]", "Computes keyed BLAKE3 MAC using a 32-byte key."},
	{"hmacSha256", true, "(key: String | Bytes, data: String | Bytes)", "String", "def hmacSha256(key: String | Bytes, data: String | Bytes): String", "Computes lowercase hex HMAC-SHA256."},
	{"hmacSha512", true, "(key: String | Bytes, data: String | Bytes)", "String", "def hmacSha512(key: String | Bytes, data: String | Bytes): String", "Computes lowercase hex HMAC-SHA512."},
	{"hmac", true, "(algorithm: String, key: String | Bytes, data: String | Bytes)", "Result[String, String]", "def hmac(algorithm: String, key: String | Bytes, data: String | Bytes): Result[String, String]", "Computes HMAC for algorithm (\"sha256\", \"sha384\", \"sha512\", \"sha3-256\")."},
	{"encrypt", true, "(key32: String | Bytes, plaintext: String | Bytes, aad: String | Bytes = \"\")", "Result[Bytes, String]", "def encrypt(key32: String | Bytes, plaintext: String | Bytes, aad: String | Bytes = \"\"): Result[Bytes, String]", "Encrypts and authenticates plaintext using XChaCha20-Poly1305 with a fresh 24-byte CSPRNG nonce (returns nonce24 || ciphertext || tag16)."},
	{"decrypt", true, "(key32: String | Bytes, sealed: Bytes, aad: String | Bytes = \"\")", "Result[Bytes, String]", "def decrypt(key32: String | Bytes, sealed: Bytes, aad: String | Bytes = \"\"): Result[Bytes, String]", "Verifies and decrypts an XChaCha20-Poly1305 payload produced by Crypto.encrypt."},
	{"decryptString", true, "(key32: String | Bytes, sealed: Bytes, aad: String | Bytes = \"\")", "Result[String, String]", "def decryptString(key32: String | Bytes, sealed: Bytes, aad: String | Bytes = \"\"): Result[String, String]", "Verifies and decrypts an XChaCha20-Poly1305 payload directly into a UTF-8 String."},
	{"xchacha20Poly1305Seal", true, "(key32: String | Bytes, nonce24: String | Bytes, plaintext: String | Bytes, aad: String | Bytes = \"\")", "Result[Bytes, String]", "def xchacha20Poly1305Seal(key32: String | Bytes, nonce24: String | Bytes, plaintext: String | Bytes, aad: String | Bytes = \"\"): Result[Bytes, String]", "Deterministic explicit-nonce XChaCha20-Poly1305 seal returning ciphertext || tag16."},
	{"xchacha20Poly1305Open", true, "(key32: String | Bytes, nonce24: String | Bytes, ciphertextAndTag: Bytes, aad: String | Bytes = \"\")", "Result[Bytes, String]", "def xchacha20Poly1305Open(key32: String | Bytes, nonce24: String | Bytes, ciphertextAndTag: Bytes, aad: String | Bytes = \"\"): Result[Bytes, String]", "Deterministic explicit-nonce XChaCha20-Poly1305 open."},
	{"chacha20Poly1305Seal", true, "(key32: String | Bytes, nonce12: String | Bytes, plaintext: String | Bytes, aad: String | Bytes = \"\")", "Result[Bytes, String]", "def chacha20Poly1305Seal(key32: String | Bytes, nonce12: String | Bytes, plaintext: String | Bytes, aad: String | Bytes = \"\"): Result[Bytes, String]", "Deterministic RFC 8439 ChaCha20-Poly1305 seal (12-byte nonce) returning ciphertext || tag16."},
	{"chacha20Poly1305Open", true, "(key32: String | Bytes, nonce12: String | Bytes, ciphertextAndTag: Bytes, aad: String | Bytes = \"\")", "Result[Bytes, String]", "def chacha20Poly1305Open(key32: String | Bytes, nonce12: String | Bytes, ciphertextAndTag: Bytes, aad: String | Bytes = \"\"): Result[Bytes, String]", "Deterministic RFC 8439 ChaCha20-Poly1305 open (12-byte nonce)."},
	{"aes256GcmSeal", true, "(key32: String | Bytes, nonce12: String | Bytes, plaintext: String | Bytes, aad: String | Bytes = \"\")", "Result[Bytes, String]", "def aes256GcmSeal(key32: String | Bytes, nonce12: String | Bytes, plaintext: String | Bytes, aad: String | Bytes = \"\"): Result[Bytes, String]", "Deterministic AES-256-GCM seal (12-byte nonce) returning ciphertext || tag16."},
	{"aes256GcmOpen", true, "(key32: String | Bytes, nonce12: String | Bytes, ciphertextAndTag: Bytes, aad: String | Bytes = \"\")", "Result[Bytes, String]", "def aes256GcmOpen(key32: String | Bytes, nonce12: String | Bytes, ciphertextAndTag: Bytes, aad: String | Bytes = \"\"): Result[Bytes, String]", "Deterministic AES-256-GCM open (12-byte nonce)."},
	{"constantTimeEquals", true, "(a: String | Bytes, b: String | Bytes)", "Boolean", "def constantTimeEquals(a: String | Bytes, b: String | Bytes): Boolean", "Compares two byte/string secrets in constant time."},
}

GZIP_MODULE_MEMBERS := [?]StdMemberInfo{
	{"compress", true, "(data: String | Bytes)", "Bytes", "def compress(data: String | Bytes): Bytes", "Compresses data into an RFC 1952 Gzip byte stream with CRC-32 trailer."},
	{"decompress", true, "(data: Bytes)", "Result[Bytes, String]", "def decompress(data: Bytes): Result[Bytes, String]", "Decompresses an RFC 1952 Gzip stream (including concatenated multi-member streams) and verifies CRC-32 & ISIZE."},
	{"decompressString", true, "(data: Bytes)", "Result[String, String]", "def decompressString(data: Bytes): Result[String, String]", "Decompresses an RFC 1952 Gzip stream directly into a UTF-8 String."},
	{"readFile", true, "(path: String)", "Result[Bytes, IoError]", "def readFile(path: String): Result[Bytes, IoError]", "Reads and gunzips file path into Bytes."},
	{"readText", true, "(path: String)", "Result[String, IoError]", "def readText(path: String): Result[String, IoError]", "Reads and gunzips file path into a UTF-8 String."},
	{"writeFile", true, "(path: String, data: String | Bytes)", "Result[Unit, IoError]", "def writeFile(path: String, data: String | Bytes): Result[Unit, IoError]", "Gzip-compresses data and writes it to file path."},
}

ZLIB_MODULE_MEMBERS := [?]StdMemberInfo{
	{"compress", true, "(data: String | Bytes)", "Bytes", "def compress(data: String | Bytes): Bytes", "Compresses data into an RFC 1950 Zlib stream with Adler-32 checksum."},
	{"decompress", true, "(data: Bytes)", "Result[Bytes, String]", "def decompress(data: Bytes): Result[Bytes, String]", "Decompresses an RFC 1950 Zlib stream and verifies its Adler-32 checksum."},
	{"decompressString", true, "(data: Bytes)", "Result[String, String]", "def decompressString(data: Bytes): Result[String, String]", "Decompresses an RFC 1950 Zlib stream directly into a UTF-8 String."},
}

DEFLATE_MODULE_MEMBERS := [?]StdMemberInfo{
	{"compress", true, "(data: String | Bytes)", "Bytes", "def compress(data: String | Bytes): Bytes", "Compresses data into a raw RFC 1951 DEFLATE bitstream."},
	{"decompress", true, "(data: Bytes)", "Result[Bytes, String]", "def decompress(data: Bytes): Result[Bytes, String]", "Decompresses a raw RFC 1951 DEFLATE bitstream into Bytes."},
	{"decompressString", true, "(data: Bytes)", "Result[String, String]", "def decompressString(data: Bytes): Result[String, String]", "Decompresses a raw RFC 1951 DEFLATE bitstream into a UTF-8 String."},
}

TAR_MODULE_MEMBERS := [?]StdMemberInfo{
	{"create", true, "(entries: Seq[TarEntry | (String, String | Bytes)])", "Bytes", "def create(entries: Seq[TarEntry]): Bytes", "Builds a POSIX USTAR/PAX .tar archive in memory from TarEntry items or (path, data) tuples."},
	{"createGz", true, "(entries: Seq[TarEntry | (String, String | Bytes)])", "Bytes", "def createGz(entries: Seq[TarEntry]): Bytes", "Builds a gzip-compressed .tar.gz archive in memory."},
	{"read", true, "(tarBytes: Bytes)", "Result[List[TarEntry], String]", "def read(tarBytes: Bytes): Result[List[TarEntry], String]", "Parses a USTAR/PAX/GNU .tar byte buffer into a List[TarEntry]."},
	{"readGz", true, "(tgzBytes: Bytes)", "Result[List[TarEntry], String]", "def readGz(tgzBytes: Bytes): Result[List[TarEntry], String]", "Decompresses and parses a .tar.gz byte buffer into a List[TarEntry]."},
	{"list", true, "(pathOrBytes: String | Bytes)", "Result[List[String], String]", "def list(pathOrBytes: String | Bytes): Result[List[String], String]", "Lists entry paths inside a .tar or .tar.gz file path or byte buffer."},
	{"readEntry", true, "(pathOrBytes: String | Bytes, entryPath: String)", "Result[Option[Bytes], String]", "def readEntry(pathOrBytes: String | Bytes, entryPath: String): Result[Option[Bytes], String]", "Reads a single entry's raw Bytes by path from a .tar or .tar.gz file or buffer."},
	{"extract", true, "(tarOrTgzPath: String, destDir: String)", "Result[List[String], IoError]", "def extract(tarOrTgzPath: String, destDir: String): Result[List[String], IoError]", "Safely extracts a .tar or .tar.gz file into destDir (rejecting path traversal / Tar-Slip and restoring file modes)."},
	{"extractBytes", true, "(tarOrTgzBytes: Bytes, destDir: String)", "Result[List[String], IoError]", "def extractBytes(tarOrTgzBytes: Bytes, destDir: String): Result[List[String], IoError]", "Safely extracts an in-memory .tar or .tar.gz buffer into destDir."},
	{"packDir", true, "(srcDir: String, outPath: String = \"\", gzip: Boolean = false)", "Result[Bytes, IoError]", "def packDir(srcDir: String, outPath: String = \"\", gzip: Boolean = false): Result[Bytes, IoError]", "Recursively packs srcDir into a deterministic .tar or .tar.gz (optionally writing to outPath)."},
}

TAR_ENTRY_MODULE_MEMBERS := [?]StdMemberInfo{
	{"apply", true, "(path: String, data: String | Bytes = \"\", mode: Int = 0o644, mtime: Int = 0, isDir: Boolean = false)", "TarEntry", "def TarEntry(path: String, data: String | Bytes = \"\", mode: Int = 0o644, mtime: Int = 0, isDir: Boolean = false): TarEntry", "Constructs a TarEntry record."},
	{"file", true, "(path: String, data: String | Bytes, mode: Int = 0o644, mtime: Int = 0)", "TarEntry", "def file(path: String, data: String | Bytes, mode: Int = 0o644, mtime: Int = 0): TarEntry", "Constructs a regular-file TarEntry."},
	{"dir", true, "(path: String, mode: Int = 0o755, mtime: Int = 0)", "TarEntry", "def dir(path: String, mode: Int = 0o755, mtime: Int = 0): TarEntry", "Constructs a directory TarEntry."},
}

TAR_ENTRY_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"path", false, "", "String", "val path: String", "Normalized archive entry path."},
	{"data", false, "", "Bytes", "val data: Bytes", "Entry payload bytes."},
	{"size", false, "", "Int", "val size: Int", "Uncompressed payload byte length."},
	{"mode", false, "", "Int", "val mode: Int", "POSIX permission bits (e.g. 0o644, 0o755)."},
	{"mtime", false, "", "Int", "val mtime: Int", "Modification timestamp in Unix seconds."},
	{"isDir", false, "", "Boolean", "val isDir: Boolean", "True if this entry is a directory."},
	{"isFile", false, "", "Boolean", "val isFile: Boolean", "True if this entry is a regular file."},
	{"text", true, "()", "String", "def text(): String", "Decodes entry data as a UTF-8 String."},
}

ZIP_MODULE_MEMBERS := [?]StdMemberInfo{
	{"create", true, "(entries: Seq[ZipEntry | (String, String | Bytes)])", "Bytes", "def create(entries: Seq[ZipEntry]): Bytes", "Builds a PKZIP (.zip) archive in memory using DEFLATE/STORE with CRC-32 and UNIX permissions."},
	{"read", true, "(zipBytes: Bytes)", "Result[List[ZipEntry], String]", "def read(zipBytes: Bytes): Result[List[ZipEntry], String]", "Parses a .zip byte buffer via its Central Directory, decompressing entries and verifying CRC-32."},
	{"list", true, "(pathOrBytes: String | Bytes)", "Result[List[String], String]", "def list(pathOrBytes: String | Bytes): Result[List[String], String]", "Lists entry paths inside a .zip file path or byte buffer."},
	{"readEntry", true, "(pathOrBytes: String | Bytes, entryPath: String)", "Result[Option[Bytes], String]", "def readEntry(pathOrBytes: String | Bytes, entryPath: String): Result[Option[Bytes], String]", "Extracts a single entry's Bytes by path from a .zip file or byte buffer."},
	{"extract", true, "(zipPath: String, destDir: String)", "Result[List[String], IoError]", "def extract(zipPath: String, destDir: String): Result[List[String], IoError]", "Safely extracts a .zip file into destDir (rejecting path traversal / Zip-Slip and restoring file modes)."},
	{"extractBytes", true, "(zipBytes: Bytes, destDir: String)", "Result[List[String], IoError]", "def extractBytes(zipBytes: Bytes, destDir: String): Result[List[String], IoError]", "Safely extracts an in-memory .zip buffer into destDir."},
	{"packDir", true, "(srcDir: String, outPath: String = \"\")", "Result[Bytes, IoError]", "def packDir(srcDir: String, outPath: String = \"\"): Result[Bytes, IoError]", "Recursively packs srcDir into a deterministic .zip archive (optionally writing to outPath)."},
}

ZIP_ENTRY_MODULE_MEMBERS := [?]StdMemberInfo{
	{"apply", true, "(path: String, data: String | Bytes = \"\", mode: Int = 0o644, isDir: Boolean = false)", "ZipEntry", "def ZipEntry(path: String, data: String | Bytes = \"\", mode: Int = 0o644, isDir: Boolean = false): ZipEntry", "Constructs a ZipEntry record."},
	{"file", true, "(path: String, data: String | Bytes, mode: Int = 0o644)", "ZipEntry", "def file(path: String, data: String | Bytes, mode: Int = 0o644): ZipEntry", "Constructs a regular-file ZipEntry."},
	{"dir", true, "(path: String, mode: Int = 0o755)", "ZipEntry", "def dir(path: String, mode: Int = 0o755): ZipEntry", "Constructs a directory ZipEntry."},
}

ZIP_ENTRY_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"path", false, "", "String", "val path: String", "Normalized archive entry path."},
	{"data", false, "", "Bytes", "val data: Bytes", "Uncompressed entry payload bytes."},
	{"size", false, "", "Int", "val size: Int", "Uncompressed byte length."},
	{"compressedSize", false, "", "Int", "val compressedSize: Int", "Compressed byte length stored in the archive."},
	{"crc32", false, "", "Int", "val crc32: Int", "Unsigned IEEE 802.3 CRC-32 checksum."},
	{"mode", false, "", "Int", "val mode: Int", "POSIX permission bits (e.g. 0o644, 0o755)."},
	{"isDir", false, "", "Boolean", "val isDir: Boolean", "True if this entry is a directory."},
	{"isFile", false, "", "Boolean", "val isFile: Boolean", "True if this entry is a regular file."},
	{"text", true, "()", "String", "def text(): String", "Decodes entry data as a UTF-8 String."},
}

BASE64_MODULE_MEMBERS := [?]StdMemberInfo{
	{"encode", true, "(data: String | Bytes)", "String", "def encode(data: String | Bytes): String", "Encodes data as padded RFC 4648 standard Base64."},
	{"encodeUrl", true, "(data: String | Bytes, padded: Boolean = false)", "String", "def encodeUrl(data: String | Bytes, padded: Boolean = false): String", "Encodes data as RFC 4648 URL-safe Base64 ('-' and '_')."},
	{"decode", true, "(b64: String)", "Result[Bytes, String]", "def decode(b64: String): Result[Bytes, String]", "Decodes standard or URL-safe Base64 into Bytes."},
	{"decodeString", true, "(b64: String)", "Result[String, String]", "def decodeString(b64: String): Result[String, String]", "Decodes Base64 directly into a UTF-8 String."},
	{"decodeUrl", true, "(b64: String)", "Result[Bytes, String]", "def decodeUrl(b64: String): Result[Bytes, String]", "Decodes URL-safe Base64 into Bytes."},
	{"decodeUrlString", true, "(b64: String)", "Result[String, String]", "def decodeUrlString(b64: String): Result[String, String]", "Decodes URL-safe Base64 into a UTF-8 String."},
}

URL_MODULE_MEMBERS := [?]StdMemberInfo{
	{"encode", true, "(text: String)", "String", "def encode(text: String): String", "RFC 3986 percent-encodes text (' ' -> \"%20\")."},
	{"encodeForm", true, "(text: String)", "String", "def encodeForm(text: String): String", "application/x-www-form-urlencoded encoding (' ' -> '+')."},
	{"decode", true, "(encoded: String)", "Result[String, String]", "def decode(encoded: String): Result[String, String]", "Percent-decodes an RFC 3986 URL component."},
	{"decodeForm", true, "(encoded: String)", "Result[String, String]", "def decodeForm(encoded: String): Result[String, String]", "Decodes an x-www-form-urlencoded component ('+' -> ' ')."},
	{"encodeQuery", true, "(params: Map[String, Any] | Seq[(String, Any)])", "String", "def encodeQuery(params: Map[String, Any]): String", "Serializes key-value parameters as a URL query string."},
	{"decodeQuery", true, "(query: String)", "Result[Map[String, String], String]", "def decodeQuery(query: String): Result[Map[String, String], String]", "Parses a URL query string into a Map[String, String]."},
	{"parse", true, "(url: String)", "Result[ParsedUrl, String]", "def parse(url: String): Result[ParsedUrl, String]", "Parses a full URL into a structured ParsedUrl."},
}

PARSED_URL_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"scheme", false, "", "String", "val scheme: String", "Lowercase URL scheme (e.g. \"https\")."},
	{"host", false, "", "String", "val host: String", "Hostname or IP literal."},
	{"port", false, "", "Option[Int]", "val port: Option[Int]", "Explicit port number if specified, or None."},
	{"effectivePort", false, "", "Int", "val effectivePort: Int", "Explicit port or scheme default (80 for http, 443 for https)."},
	{"path", false, "", "String", "val path: String", "URL path component."},
	{"query", false, "", "String", "val query: String", "Raw query string without leading '?'."},
	{"fragment", false, "", "String", "val fragment: String", "Fragment identifier without leading '#'."},
	{"userInfo", false, "", "String", "val userInfo: String", "Optional userinfo before '@'."},
	{"origin", false, "", "String", "val origin: String", "Normalized scheme://host[:port] origin."},
	{"queryParams", false, "", "Map[String, String]", "val queryParams: Map[String, String]", "Decoded query parameters map."},
}

JSON_MODULE_MEMBERS := [?]StdMemberInfo{
	{"Null", false, "", "Json", "case Null: Json", "JSON null value."},
	{"Bool", true, "(value: Boolean)", "Json", "case Bool(value: Boolean): Json", "JSON boolean value."},
	{"Num", true, "(value: Double)", "Json", "case Num(value: Double): Json", "JSON numeric value."},
	{"Str", true, "(value: String)", "Json", "case Str(value: String): Json", "JSON string value."},
	{"Arr", true, "(items: List[Json])", "Json", "case Arr(items: List[Json]): Json", "JSON array wrapping a List[Json]."},
	{"Obj", true, "(fields: Map[String, Json])", "Json", "case Obj(fields: Map[String, Json]): Json", "JSON object wrapping a Map[String, Json]."},
	{"arr", true, "(items: Any*)", "Json", "def arr(items: Any*): Json", "Variadic JSON array constructor converting arguments to Json."},
	{"obj", true, "(entries: (String, Any)*)", "Json", "def obj(entries: (String, Any)*): Json", "Variadic JSON object constructor from \"key\" -> value pairs."},
	{"from", true, "(value: Any)", "Json", "def from(value: Any): Json", "Converts any StOck primitive, collection, Option, or case class into a Json AST."},
	{"parse", true, "(raw: String)", "Result[Json, String]", "def parse(raw: String): Result[Json, String]", "Parses an RFC 8259 JSON document with line:col error diagnostics."},
	{"stringify", true, "(value: Any)", "String", "def stringify(value: Any): String", "Serializes a Json AST or StOck case class/enum/collection to compact JSON text."},
	{"encode", true, "(value: T)", "String", "def encode[T](value: T): String", "Serializes a typed StOck case class, enum, Option, tuple, Map, or collection symmetrically to JSON text."},
	{"pretty", true, "(value: Any, indent: Int = 2)", "String", "def pretty(value: Any, indent: Int = 2): String", "Serializes a Json AST or StOck value to indented JSON text."},
	{"decode", true, "(rawOrJson: String | Json)", "Result[T, String]", "def decode[T](rawOrJson: String | Json): Result[T, String]", "Decodes JSON text or a Json AST directly into typed case class / enum / collection T."},
}

JSON_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"isNull", false, "", "Boolean", "def isNull: Boolean", "True if this value is Json.Null."},
	{"isBool", false, "", "Boolean", "def isBool: Boolean", "True if this value is Json.Bool."},
	{"isNumber", false, "", "Boolean", "def isNumber: Boolean", "True if this value is Json.Num."},
	{"isString", false, "", "Boolean", "def isString: Boolean", "True if this value is Json.Str."},
	{"isArray", false, "", "Boolean", "def isArray: Boolean", "True if this value is Json.Arr."},
	{"isObject", false, "", "Boolean", "def isObject: Boolean", "True if this value is Json.Obj."},
	{"kind", false, "", "String", "def kind: String", "Returns \"null\", \"boolean\", \"number\", \"string\", \"array\", or \"object\"."},
	{"asBool", false, "", "Option[Boolean]", "def asBool: Option[Boolean]", "Extracts Some(b) if Json.Bool, else None."},
	{"asInt", false, "", "Option[Int]", "def asInt: Option[Int]", "Extracts Some(n) if exact integer Json.Num, else None."},
	{"asDouble", false, "", "Option[Double]", "def asDouble: Option[Double]", "Extracts Some(d) if Json.Num, else None."},
	{"asString", false, "", "Option[String]", "def asString: Option[String]", "Extracts Some(s) if Json.Str, else None."},
	{"asList", false, "", "Option[List[Json]]", "def asList: Option[List[Json]]", "Extracts Some(items) if Json.Arr, else None."},
	{"asMap", false, "", "Option[Map[String, Json]]", "def asMap: Option[Map[String, Json]]", "Extracts Some(fields) if Json.Obj, else None."},
	{"get", true, "(key: String)", "Option[Json]", "def get(key: String): Option[Json]", "Looks up field key on a Json.Obj, returning Option[Json]."},
	{"at", true, "(index: Int)", "Option[Json]", "def at(index: Int): Option[Json]", "Looks up element index on a Json.Arr, returning Option[Json]."},
	{"getString", true, "(key: String)", "Option[String]", "def getString(key: String): Option[String]", "Looks up a String field on a Json.Obj."},
	{"getInt", true, "(key: String)", "Option[Int]", "def getInt(key: String): Option[Int]", "Looks up an Int field on a Json.Obj."},
	{"getDouble", true, "(key: String)", "Option[Double]", "def getDouble(key: String): Option[Double]", "Looks up a Double field on a Json.Obj."},
	{"getBool", true, "(key: String)", "Option[Boolean]", "def getBool(key: String): Option[Boolean]", "Looks up a Boolean field on a Json.Obj."},
	{"keys", false, "", "List[String]", "def keys: List[String]", "Returns field names of a Json.Obj."},
	{"size", false, "", "Int", "def size: Int", "Element count of Json.Arr or entry count of Json.Obj."},
	{"stringify", false, "", "String", "def stringify: String", "Serializes this Json value to compact JSON text."},
	{"pretty", true, "(indent: Int = 2)", "String", "def pretty(indent: Int = 2): String", "Serializes this Json value with indentation."},
}

CSV_MODULE_MEMBERS := [?]StdMemberInfo{
	{"parse", true, "(text: String, delimiter: Char = ',')", "Result[List[List[String]], String]", "def parse(text: String, delimiter: Char = ','): Result[List[List[String]], String]", "Parses RFC 4180 CSV rows into a List[List[String]]."},
	{"parseWithHeaders", true, "(text: String, delimiter: Char = ',')", "Result[List[Map[String, String]], String]", "def parseWithHeaders(text: String, delimiter: Char = ','): Result[List[Map[String, String]], String]", "Parses CSV using the first row as Map column headers."},
	{"format", true, "(rows: Seq[Seq[Any]], delimiter: Char = ',')", "String", "def format(rows: Seq[Seq[Any]], delimiter: Char = ','): String", "Formats rows as RFC 4180 CSV text, quoting fields as needed."},
	{"formatWithHeaders", true, "(headers: Seq[String], rows: Seq[Map[String, Any]], delimiter: Char = ',')", "String", "def formatWithHeaders(headers: Seq[String], rows: Seq[Map[String, Any]], delimiter: Char = ','): String", "Formats header row followed by map records in header column order."},
}

TOML_MODULE_MEMBERS := [?]StdMemberInfo{
	{"parse", true, "(text: String)", "Result[Json, String]", "def parse(text: String): Result[Json, String]", "Parses a TOML v1.0 document into a Json.Obj AST (compatible with Json.decode[T])."},
	{"parseMap", true, "(text: String)", "Result[Map[String, Any], String]", "def parseMap(text: String): Result[Map[String, Any], String]", "Parses a TOML v1.0 document into nested native StOck Maps and Lists."},
	{"stringify", true, "(value: Any)", "String", "def stringify(value: Any): String", "Serializes a Map, Json.Obj, or case class into TOML text."},
	{"encode", true, "(value: T)", "String", "def encode[T](value: T): String", "Serializes a typed StOck case class or Map symmetrically into TOML v1.0 text."},
	{"decode", true, "(rawOrJson: String | Json)", "Result[T, String]", "def decode[T](rawOrJson: String | Json): Result[T, String]", "Decodes a TOML v1.0 document directly into typed case class / Map T."},
}

CLI_MODULE_MEMBERS := [?]StdMemberInfo{
	{"parseSys", true, "()", "ParsedArgs", "def parseSys(): ParsedArgs", "Parses process CLI arguments without a schema."},
	{"parse", true, "(args: Seq[String])", "ParsedArgs", "def parse(args: Seq[String]): ParsedArgs", "Parses an argument list without a schema into flags, options, and positionals."},
	{"spec", true, "(name: String, description: String = \"\")", "CliSpec", "def spec(name: String, description: String = \"\"): CliSpec", "Creates a declarative CLI parser specification builder."},
	{"app", true, "(name: String, description: String = \"\")", "CliSpec", "def app(name: String, description: String = \"\"): CliSpec", "Alias for Cli.spec(name, description)."},
}

CLI_SPEC_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"version", true, "(ver: String)", "CliSpec", "def version(ver: String): CliSpec", "Sets version string enabled via --version / -V."},
	{"description", true, "(desc: String)", "CliSpec", "def description(desc: String): CliSpec", "Sets or updates the command summary description."},
	{"alias", true, "(names: String*)", "CliSpec", "def alias(names: String*): CliSpec", "Registers one or more alternate subcommand names (e.g. .alias(\"a\", \"new\")) that resolve to this spec's canonical name."},
	{"aliases", true, "(names: String*)", "CliSpec", "def aliases(names: String*): CliSpec", "Registers one or more alternate subcommand names (or a Seq[String]) for this command."},
	{"flag", true, "(name: String, short: String = \"\", help: String = \"\")", "CliSpec", "def flag(name: String, short: String = \"\", help: String = \"\"): CliSpec", "Registers a boolean switch flag (--name / -s)."},
	{"option", true, "(name: String, short: String = \"\", help: String = \"\", default: Option[String] = None)", "CliSpec", "def option(name: String, short: String = \"\", help: String = \"\", default: Option[String] = None): CliSpec", "Registers a string option."},
	{"requiredOption", true, "(name: String, short: String = \"\", help: String = \"\")", "CliSpec", "def requiredOption(name: String, short: String = \"\", help: String = \"\"): CliSpec", "Registers a required string option."},
	{"intOption", true, "(name: String, short: String = \"\", help: String = \"\", default: Option[Int] = None)", "CliSpec", "def intOption(name: String, short: String = \"\", help: String = \"\", default: Option[Int] = None): CliSpec", "Registers an integer-validated option."},
	{"doubleOption", true, "(name: String, short: String = \"\", help: String = \"\", default: Option[Double] = None)", "CliSpec", "def doubleOption(name: String, short: String = \"\", help: String = \"\", default: Option[Double] = None): CliSpec", "Registers a floating-point-validated option."},
	{"multiOption", true, "(name: String, short: String = \"\", help: String = \"\")", "CliSpec", "def multiOption(name: String, short: String = \"\", help: String = \"\"): CliSpec", "Registers a repeatable option collected into getAll(name)."},
	{"positional", true, "(name: String, help: String = \"\", required: Boolean = true)", "CliSpec", "def positional(name: String, help: String = \"\", required: Boolean = true): CliSpec", "Registers a positional argument."},
	{"restPositionals", true, "(name: String, help: String = \"\")", "CliSpec", "def restPositionals(name: String, help: String = \"\"): CliSpec", "Accepts trailing variadic positional arguments."},
	{"subcommand", true, "(sub: CliSpec)", "CliSpec", "def subcommand(sub: CliSpec): CliSpec", "Registers a subcommand with its own CliSpec (unrecognized subcommands return Err when no parent positionals are declared)."},
	{"helpText", false, "", "String", "def helpText: String", "Renders formatted usage, options, positionals, and subcommands help text."},
	{"parse", true, "(args: Seq[String])", "Result[ParsedArgs, String]", "def parse(args: Seq[String]): Result[ParsedArgs, String]", "Validates and parses args against this CliSpec."},
	{"parseSys", true, "()", "Result[ParsedArgs, String]", "def parseSys(): Result[ParsedArgs, String]", "Validates and parses process CLI arguments against this CliSpec."},
}

PARSED_ARGS_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"hasFlag", true, "(name: String)", "Boolean", "def hasFlag(name: String): Boolean", "Returns true if boolean flag --name was set."},
	{"get", true, "(name: String)", "Option[String]", "def get(name: String): Option[String]", "Returns Some(value) for option --name, or None."},
	{"getOrElse", true, "(name: String, fallback: String)", "String", "def getOrElse(name: String, fallback: String): String", "Returns value for --name, or fallback if omitted."},
	{"getInt", true, "(name: String)", "Result[Option[Int], String]", "def getInt(name: String): Result[Option[Int], String]", "Parses option --name as an integer if present."},
	{"getIntOrElse", true, "(name: String, fallback: Int)", "Result[Int, String]", "def getIntOrElse(name: String, fallback: Int): Result[Int, String]", "Parses option --name as Int, or returns Ok(fallback) if omitted."},
	{"getDouble", true, "(name: String)", "Result[Option[Double], String]", "def getDouble(name: String): Result[Option[Double], String]", "Parses option --name as Double if present."},
	{"getDoubleOrElse", true, "(name: String, fallback: Double)", "Result[Double, String]", "def getDoubleOrElse(name: String, fallback: Double): Result[Double, String]", "Parses option --name as Double, or returns Ok(fallback) if omitted."},
	{"getAll", true, "(name: String)", "List[String]", "def getAll(name: String): List[String]", "Returns all occurrences passed for --name."},
	{"positionals", false, "", "List[String]", "val positionals: List[String]", "Positional arguments in order."},
	{"positional", true, "(index: Int)", "Option[String]", "def positional(index: Int): Option[String]", "Returns Some(positional) at index, or None."},
	{"subcommand", false, "", "Option[String]", "val subcommand: Option[String]", "Matched subcommand name, if any."},
	{"subArgs", false, "", "Option[ParsedArgs]", "val subArgs: Option[ParsedArgs]", "Parsed arguments for the matched subcommand."},
	{"helpRequested", false, "", "Boolean", "val helpRequested: Boolean", "True if --help / -h was passed."},
	{"versionRequested", false, "", "Boolean", "val versionRequested: Boolean", "True if --version / -V was passed."},
	{"helpText", false, "", "String", "val helpText: String", "Formatted --help text for the matched command."},
}

NET_MODULE_MEMBERS := [?]StdMemberInfo{
	{"resolve", true, "(host: String)", "Result[List[String], NetError]", "def resolve(host: String): Result[List[String], NetError]", "Resolves hostname via DNS into IPv4/IPv6 address strings."},
	{"resolveIp4", true, "(host: String)", "Result[String, NetError]", "def resolveIp4(host: String): Result[String, NetError]", "Resolves hostname to an IPv4 address string."},
	{"resolveIp6", true, "(host: String)", "Result[String, NetError]", "def resolveIp6(host: String): Result[String, NetError]", "Resolves hostname to an IPv6 address string."},
	{"connect", true, "(host: String, port: Int, timeoutMs: Int = 30000)", "Result[TcpStream, NetError]", "def connect(host: String, port: Int, timeoutMs: Int = 30000): Result[TcpStream, NetError]", "Opens a TCP client connection to host:port (or \"host:port\")."},
	{"connectTls", true, "(host: String, port: Int = 443, timeoutMs: Int = 30000, verify: Boolean = true)", "Result[TcpStream, NetError]", "def connectTls(host: String, port: Int = 443, timeoutMs: Int = 30000, verify: Boolean = true): Result[TcpStream, NetError]", "Opens a TLS 1.3 encrypted TCP client stream with X.509 certificate verification."},
	{"listen", true, "(addr: String, port?: Int)", "Result[TcpListener, NetError]", "def listen(addr: String): Result[TcpListener, NetError]", "Binds a TCP server listener on addr (e.g. \"127.0.0.1:0\" or (\"127.0.0.1\", 8080))."},
	{"bindUdp", true, "(addr: String, port?: Int)", "Result[UdpSocket, NetError]", "def bindUdp(addr: String): Result[UdpSocket, NetError]", "Binds a UDP datagram socket on addr."},
	{"connectUnix", true, "(path: String)", "Result[UnixStream, NetError]", "def connectUnix(path: String): Result[UnixStream, NetError]", "Connects to a local AF_UNIX SOCK_STREAM domain socket at path."},
	{"listenUnix", true, "(path: String, backlog: Int = 128)", "Result[UnixListener, NetError]", "def listenUnix(path: String, backlog: Int = 128): Result[UnixListener, NetError]", "Binds a local AF_UNIX SOCK_STREAM server listener at path."},
}

TCP_STREAM_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"read", true, "(maxBytes: Int = 4096)", "Result[Bytes, NetError]", "def read(maxBytes: Int = 4096): Result[Bytes, NetError]", "Reads up to maxBytes from the stream (empty Bytes on EOF)."},
	{"readExact", true, "(numBytes: Int)", "Result[Bytes, NetError]", "def readExact(numBytes: Int): Result[Bytes, NetError]", "Reads exactly numBytes or returns Err(NetError.ProtocolError) on early EOF."},
	{"readAll", true, "(maxBytes: Int = 16777216)", "Result[Bytes, NetError]", "def readAll(maxBytes: Int = 16777216): Result[Bytes, NetError]", "Reads remaining bytes until peer closes connection."},
	{"readString", true, "()", "Result[String, NetError]", "def readString(): Result[String, NetError]", "Reads remaining stream payload as a UTF-8 String."},
	{"readLine", true, "()", "Result[Option[String], NetError]", "def readLine(): Result[Option[String], NetError]", "Reads a line stripping \\n / \\r\\n, or Ok(None) at EOF."},
	{"write", true, "(data: String | Bytes)", "Result[Int, NetError]", "def write(data: String | Bytes): Result[Int, NetError]", "Writes all bytes of data to the stream."},
	{"writeLine", true, "(line: String)", "Result[Unit, NetError]", "def writeLine(line: String): Result[Unit, NetError]", "Writes line followed by '\\n' to the stream."},
	{"setTimeoutMs", true, "(millis: Int)", "Result[Unit, NetError]", "def setTimeoutMs(millis: Int): Result[Unit, NetError]", "Configures receive/send socket timeout in milliseconds."},
	{"setNoDelay", true, "(enabled: Boolean)", "Result[Unit, NetError]", "def setNoDelay(enabled: Boolean): Result[Unit, NetError]", "Enables or disables TCP_NODELAY (Nagle's algorithm)."},
	{"shutdownWrite", true, "()", "Result[Unit, NetError]", "def shutdownWrite(): Result[Unit, NetError]", "Half-closes the write side of the TCP connection."},
	{"close", true, "()", "Result[Unit, NetError]", "def close(): Result[Unit, NetError]", "Closes the stream."},
	{"localAddr", false, "", "String", "def localAddr: String", "Local bound \"host:port\" endpoint."},
	{"localPort", false, "", "Int", "def localPort: Int", "Local bound port number."},
	{"peerAddr", false, "", "String", "def peerAddr: String", "Remote peer \"host:port\" endpoint."},
	{"peerPort", false, "", "Int", "def peerPort: Int", "Remote peer port number."},
	{"isTls", false, "", "Boolean", "def isTls: Boolean", "True if this stream is TLS-encrypted."},
	{"isClosed", false, "", "Boolean", "def isClosed: Boolean", "True if close() has been called."},
}

TCP_LISTENER_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"accept", true, "()", "Result[TcpStream, NetError]", "def accept(): Result[TcpStream, NetError]", "Accepts the next incoming TCP client connection."},
	{"setTimeoutMs", true, "(millis: Int)", "Result[Unit, NetError]", "def setTimeoutMs(millis: Int): Result[Unit, NetError]", "Configures accept timeout in milliseconds."},
	{"close", true, "()", "Result[Unit, NetError]", "def close(): Result[Unit, NetError]", "Closes the listening socket."},
	{"localAddr", false, "", "String", "def localAddr: String", "Bound \"host:port\" address."},
	{"localPort", false, "", "Int", "def localPort: Int", "Bound local port (useful when listening on port 0)."},
	{"isClosed", false, "", "Boolean", "def isClosed: Boolean", "True if listener is closed."},
}

UDP_SOCKET_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"sendTo", true, "(data: String | Bytes, addr: String, port?: Int)", "Result[Int, NetError]", "def sendTo(data: String | Bytes, addr: String): Result[Int, NetError]", "Sends a UDP datagram to target endpoint."},
	{"recvFrom", true, "(maxBytes: Int = 65535)", "Result[(Bytes, String), NetError]", "def recvFrom(maxBytes: Int = 65535): Result[(Bytes, String), NetError]", "Receives a UDP datagram and sender \"host:port\"."},
	{"recvStringFrom", true, "(maxBytes: Int = 65535)", "Result[(String, String), NetError]", "def recvStringFrom(maxBytes: Int = 65535): Result[(String, String), NetError]", "Receives a UTF-8 UDP datagram and sender \"host:port\"."},
	{"setTimeoutMs", true, "(millis: Int)", "Result[Unit, NetError]", "def setTimeoutMs(millis: Int): Result[Unit, NetError]", "Configures receive timeout in milliseconds."},
	{"close", true, "()", "Result[Unit, NetError]", "def close(): Result[Unit, NetError]", "Closes the UDP socket."},
	{"localAddr", false, "", "String", "def localAddr: String", "Bound \"host:port\" address."},
	{"localPort", false, "", "Int", "def localPort: Int", "Bound local UDP port."},
}

UNIX_STREAM_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"read", true, "(maxBytes: Int = 4096)", "Result[Bytes, NetError]", "def read(maxBytes: Int = 4096): Result[Bytes, NetError]", "Reads up to maxBytes from the Unix stream (empty Bytes on EOF)."},
	{"readExact", true, "(numBytes: Int)", "Result[Bytes, NetError]", "def readExact(numBytes: Int): Result[Bytes, NetError]", "Reads exactly numBytes or returns Err(NetError.ProtocolError) on early EOF."},
	{"readAll", true, "(maxBytes: Int = 16777216)", "Result[Bytes, NetError]", "def readAll(maxBytes: Int = 16777216): Result[Bytes, NetError]", "Reads remaining bytes until peer closes the Unix stream."},
	{"readString", true, "()", "Result[String, NetError]", "def readString(): Result[String, NetError]", "Reads remaining stream payload as a UTF-8 String."},
	{"readLine", true, "()", "Result[Option[String], NetError]", "def readLine(): Result[Option[String], NetError]", "Reads a line stripping \\n / \\r\\n, or Ok(None) at EOF."},
	{"write", true, "(data: String | Bytes)", "Result[Int, NetError]", "def write(data: String | Bytes): Result[Int, NetError]", "Writes all bytes of data to the Unix stream."},
	{"writeLine", true, "(line: String)", "Result[Unit, NetError]", "def writeLine(line: String): Result[Unit, NetError]", "Writes line followed by '\\n' to the Unix stream."},
	{"setTimeoutMs", true, "(millis: Int)", "Result[Unit, NetError]", "def setTimeoutMs(millis: Int): Result[Unit, NetError]", "Configures receive/send socket timeout in milliseconds."},
	{"shutdownWrite", true, "()", "Result[Unit, NetError]", "def shutdownWrite(): Result[Unit, NetError]", "Half-closes the write side of the Unix connection."},
	{"close", true, "()", "Result[Unit, NetError]", "def close(): Result[Unit, NetError]", "Closes the Unix stream."},
	{"path", false, "", "String", "def path: String", "Filesystem socket path associated with this UnixStream."},
	{"isClosed", false, "", "Boolean", "def isClosed: Boolean", "True if close() has been called."},
}

UNIX_LISTENER_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"accept", true, "()", "Result[UnixStream, NetError]", "def accept(): Result[UnixStream, NetError]", "Accepts the next incoming UnixStream connection."},
	{"setTimeoutMs", true, "(millis: Int)", "Result[Unit, NetError]", "def setTimeoutMs(millis: Int): Result[Unit, NetError]", "Configures accept timeout in milliseconds."},
	{"close", true, "()", "Result[Unit, NetError]", "def close(): Result[Unit, NetError]", "Closes the listening socket and unlinks its socket file."},
	{"path", false, "", "String", "def path: String", "Bound filesystem socket path."},
	{"isClosed", false, "", "Boolean", "def isClosed: Boolean", "True if listener is closed."},
}

HTTP_MODULE_MEMBERS := [?]StdMemberInfo{
	{"get", true, "(url: String, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000)", "Result[HttpResponse, NetError]", "def get(url: String, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000): Result[HttpResponse, NetError]", "Performs an HTTP/HTTPS GET request (transparently decoding gzip/deflate responses)."},
	{"post", true, "(url: String, body: String | Bytes, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000)", "Result[HttpResponse, NetError]", "def post(url: String, body: String | Bytes, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000): Result[HttpResponse, NetError]", "Performs an HTTP/HTTPS POST request."},
	{"postJson", true, "(url: String, payload: Any, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000)", "Result[HttpResponse, NetError]", "def postJson(url: String, payload: Any, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000): Result[HttpResponse, NetError]", "Serializes payload as application/json and sends an HTTP/HTTPS POST request."},
	{"put", true, "(url: String, body: String | Bytes, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000)", "Result[HttpResponse, NetError]", "def put(url: String, body: String | Bytes, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000): Result[HttpResponse, NetError]", "Performs an HTTP/HTTPS PUT request."},
	{"putJson", true, "(url: String, payload: Any, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000)", "Result[HttpResponse, NetError]", "def putJson(url: String, payload: Any, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000): Result[HttpResponse, NetError]", "Serializes payload as application/json and sends an HTTP/HTTPS PUT request."},
	{"patch", true, "(url: String, body: String | Bytes, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000)", "Result[HttpResponse, NetError]", "def patch(url: String, body: String | Bytes, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000): Result[HttpResponse, NetError]", "Performs an HTTP/HTTPS PATCH request."},
	{"delete", true, "(url: String, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000)", "Result[HttpResponse, NetError]", "def delete(url: String, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000): Result[HttpResponse, NetError]", "Performs an HTTP/HTTPS DELETE request."},
	{"head", true, "(url: String, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000)", "Result[HttpResponse, NetError]", "def head(url: String, headers: Map[String, String] = Map.empty, timeoutMs: Int = 30000): Result[HttpResponse, NetError]", "Performs an HTTP/HTTPS HEAD request."},
	{"request", true, "(method: String, url: String, headers: Map[String, String] = Map.empty, body: String | Bytes = \"\", timeoutMs: Int = 30000, followRedirects: Boolean = true, verifyTls: Boolean = true)", "Result[HttpResponse, NetError]", "def request(method: String, url: String, headers: Map[String, String] = Map.empty, body: String | Bytes = \"\", timeoutMs: Int = 30000, followRedirects: Boolean = true, verifyTls: Boolean = true): Result[HttpResponse, NetError]", "Performs a configurable HTTP/1.1 or HTTPS request."},
	{"serve", true, "(addr: String, handler: HttpRequest => HttpResponse)", "Result[Unit, NetError]", "def serve(addr: String, handler: HttpRequest => HttpResponse): Result[Unit, NetError]", "Binds a blocking local HTTP/1.1 server on addr (e.g. \"127.0.0.1:8080\") supporting keep-alive and chunked request bodies."},
	{"serveOnce", true, "(addr: String, handler: HttpRequest => HttpResponse, timeoutMs: Int = 30000)", "Result[Unit, NetError]", "def serveOnce(addr: String, handler: HttpRequest => HttpResponse, timeoutMs: Int = 30000): Result[Unit, NetError]", "Binds addr, handles exactly one HTTP/1.1 request (ideal for OAuth callbacks), and closes the listener."},
	{"serveListener", true, "(listener: TcpListener, handler: HttpRequest => HttpResponse, maxRequests: Int = 0)", "Result[Int, NetError]", "def serveListener(listener: TcpListener, handler: HttpRequest => HttpResponse, maxRequests: Int = 0): Result[Int, NetError]", "Serves HTTP/1.1 requests on an existing TcpListener until closed or maxRequests are handled."},
	{"serveAsync", true, "(addr: String, handler: HttpRequest => HttpResponse)", "Result[HttpServer, NetError]", "def serveAsync(addr: String, handler: HttpRequest => HttpResponse): Result[HttpServer, NetError]", "Binds addr (supports port 0) and serves HTTP/1.1 requests on a background worker-VM thread, returning an HttpServer handle."},
}

HTTP_REQUEST_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"method", false, "", "String", "val method: String", "Uppercase HTTP method (e.g. \"GET\", \"POST\")."},
	{"path", false, "", "String", "val path: String", "Decoded request URL path without query string (e.g. \"/api/items\")."},
	{"query", false, "", "String", "val query: String", "Raw URL query string without leading '?'."},
	{"target", false, "", "String", "val target: String", "Raw HTTP request-target (path + optional '?query')."},
	{"version", false, "", "String", "val version: String", "HTTP protocol version (e.g. \"HTTP/1.1\")."},
	{"headers", false, "", "Map[String, String]", "val headers: Map[String, String]", "Lowercase-keyed request headers map."},
	{"queryParams", false, "", "Map[String, String]", "val queryParams: Map[String, String]", "URL-decoded query parameters map."},
	{"body", false, "", "String", "val body: String", "Request body decoded as UTF-8 text."},
	{"bodyBytes", false, "", "Bytes", "val bodyBytes: Bytes", "Raw request body Bytes."},
	{"remoteAddr", false, "", "String", "val remoteAddr: String", "Remote client \"host:port\" address."},
	{"header", true, "(name: String)", "Option[String]", "def header(name: String): Option[String]", "Case-insensitive request header lookup."},
	{"queryParam", true, "(name: String)", "Option[String]", "def queryParam(name: String): Option[String]", "Looks up a decoded query parameter by name."},
	{"json", true, "()", "Result[Json, String]", "def json(): Result[Json, String]", "Parses the request body as an RFC 8259 Json document."},
}

HTTP_SERVER_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"addr", false, "", "String", "def addr: String", "Bound \"host:port\" address."},
	{"host", false, "", "String", "def host: String", "Bound host/IP address."},
	{"port", false, "", "Int", "def port: Int", "Bound TCP port (useful when started on \"127.0.0.1:0\")."},
	{"url", false, "", "String", "def url: String", "Base URL \"http://host:port\" for local requests."},
	{"isRunning", false, "", "Boolean", "def isRunning: Boolean", "True while the background HTTP server loop is active."},
	{"isClosed", false, "", "Boolean", "def isClosed: Boolean", "True once close() / stop() has shut down the server."},
	{"requestCount", false, "", "Int", "def requestCount: Int", "Total number of HTTP requests handled so far."},
	{"close", true, "()", "Unit", "def close(): Unit", "Stops the background HTTP server, closes the listener, and joins the worker thread."},
	{"stop", true, "()", "Unit", "def stop(): Unit", "Alias for close()."},
}

HTTP_RESPONSE_MODULE_MEMBERS := [?]StdMemberInfo{
	{"apply", true, "(status: Int = 200, body: String | Bytes = \"\", headers: Map[String, String] = Map.empty)", "HttpResponse", "def HttpResponse(status: Int = 200, body: String | Bytes = \"\", headers: Map[String, String] = Map.empty): HttpResponse", "Constructs an HttpResponse directly."},
	{"ok", true, "(body: String | Bytes = \"\", contentType: String = \"text/plain; charset=utf-8\")", "HttpResponse", "def ok(body: String | Bytes = \"\", contentType: String = \"text/plain; charset=utf-8\"): HttpResponse", "Constructs a 200 OK HttpResponse."},
	{"text", true, "(body: String, status: Int = 200)", "HttpResponse", "def text(body: String, status: Int = 200): HttpResponse", "Constructs a text/plain; charset=utf-8 HttpResponse."},
	{"html", true, "(body: String, status: Int = 200)", "HttpResponse", "def html(body: String, status: Int = 200): HttpResponse", "Constructs a text/html; charset=utf-8 HttpResponse."},
	{"bytes", true, "(data: Bytes, contentType: String = \"application/octet-stream\", status: Int = 200)", "HttpResponse", "def bytes(data: Bytes, contentType: String = \"application/octet-stream\", status: Int = 200): HttpResponse", "Constructs a binary HttpResponse."},
	{"json", true, "(payload: Any, status: Int = 200)", "HttpResponse", "def json(payload: Any, status: Int = 200): HttpResponse", "Serializes payload as application/json and returns an HttpResponse."},
	{"status", true, "(code: Int, body: String | Bytes = \"\")", "HttpResponse", "def status(code: Int, body: String | Bytes = \"\"): HttpResponse", "Constructs an HttpResponse with explicit HTTP status code."},
	{"notFound", true, "(body: String = \"Not Found\")", "HttpResponse", "def notFound(body: String = \"Not Found\"): HttpResponse", "Constructs a 404 Not Found HttpResponse."},
	{"badRequest", true, "(body: String = \"Bad Request\")", "HttpResponse", "def badRequest(body: String = \"Bad Request\"): HttpResponse", "Constructs a 400 Bad Request HttpResponse."},
	{"redirect", true, "(location: String, status: Int = 302)", "HttpResponse", "def redirect(location: String, status: Int = 302): HttpResponse", "Constructs a 3xx redirect HttpResponse with Location header."},
}

HTTP_RESPONSE_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"status", false, "", "Int", "val status: Int", "HTTP response status code (e.g. 200, 404)."},
	{"statusText", false, "", "String", "val statusText: String", "HTTP reason phrase (e.g. \"OK\", \"Not Found\")."},
	{"url", false, "", "String", "val url: String", "Final resolved URL after any redirects."},
	{"headers", false, "", "Map[String, String]", "val headers: Map[String, String]", "Lowercase-keyed response headers map."},
	{"body", false, "", "String", "val body: String", "Response body decoded as UTF-8 text."},
	{"bodyBytes", false, "", "Bytes", "val bodyBytes: Bytes", "Raw response body Bytes."},
	{"isOk", false, "", "Boolean", "val isOk: Boolean", "True for 2xx status codes (200..299)."},
	{"ok", false, "", "Boolean", "val ok: Boolean", "Alias for isOk (status in 200..299)."},
	{"header", true, "(name: String)", "Option[String]", "def header(name: String): Option[String]", "Case-insensitive response header lookup."},
	{"json", true, "()", "Result[Json, String]", "def json(): Result[Json, String]", "Parses response body as an RFC 8259 Json document."},
	{"withHeader", true, "(name: String, value: String)", "HttpResponse", "def withHeader(name: String, value: String): HttpResponse", "Returns a copy of this HttpResponse with header name set to value."},
	{"withHeaders", true, "(extra: Map[String, String])", "HttpResponse", "def withHeaders(extra: Map[String, String]): HttpResponse", "Returns a copy of this HttpResponse merging extra headers."},
	{"withStatus", true, "(code: Int)", "HttpResponse", "def withStatus(code: Int): HttpResponse", "Returns a copy of this HttpResponse with HTTP status code."},
	{"withContentType", true, "(contentType: String)", "HttpResponse", "def withContentType(contentType: String): HttpResponse", "Returns a copy of this HttpResponse with content-type header set."},
}

TASK_MODULE_MEMBERS := [?]StdMemberInfo{
	{"spawn", true, "(fn: () => T)", "Future[T]", "def spawn[T](fn: () => T): Future[T]", "Spawns fn() on an isolated OS worker-VM thread and returns a Future[T]."},
	{"resolved", true, "(value: T)", "Future[T]", "def resolved[T](value: T): Future[T]", "Wraps an already-computed value in a completed Future[T]."},
	{"all", true, "(futures: Seq[Future[T]])", "List[T]", "def all[T](futures: Seq[Future[T]]): List[T]", "Awaits all futures in order and returns List[T]."},
	{"firstCompleted", true, "(futures: Seq[Future[T]], timeoutMs: Int = -1)", "Option[(Int, T)]", "def firstCompleted[T](futures: Seq[Future[T]], timeoutMs: Int = -1): Option[(Int, T)]", "Waits up to timeoutMs for the first future to complete, returning Some((index, value)) or None."},
	{"race", true, "(futures: Seq[Future[T]])", "T", "def race[T](futures: Seq[Future[T]]): T", "Returns the value of the first future in futures to complete."},
	{"parMap", true, "(items: Seq[A], fn: A => B, workers: Int = Sys.cpuCount)", "List[B]", "def parMap[A, B](items: Seq[A], fn: A => B, workers: Int = Sys.cpuCount): List[B]", "Maps fn across items in parallel using work-stealing worker-VM threads, preserving order."},
	{"parForeach", true, "(items: Seq[A], fn: A => Unit, workers: Int = Sys.cpuCount)", "Unit", "def parForeach[A](items: Seq[A], fn: A => Unit, workers: Int = Sys.cpuCount): Unit", "Executes fn across items in parallel across worker-VM threads."},
	{"sleep", true, "(ms: Int)", "Unit", "def sleep(ms: Int): Unit", "Sleeps the calling thread for ms milliseconds."},
	{"yieldNow", true, "()", "Unit", "def yieldNow(): Unit", "Yields the calling OS thread time slice."},
}

FUTURE_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"await", true, "()", "T", "def await(): T", "Blocks until the worker completes and returns its result."},
	{"get", true, "()", "T", "def get(): T", "Alias for await()."},
	{"awaitResult", true, "()", "Result[T, String]", "def awaitResult(): Result[T, String]", "Awaits completion and returns Ok(value) or Err(message)."},
	{"awaitTimeout", true, "(timeoutMs: Int)", "Option[T]", "def awaitTimeout(timeoutMs: Int): Option[T]", "Waits up to timeoutMs ms and returns Some(value) if completed, or None."},
	{"poll", true, "()", "Option[T]", "def poll(): Option[T]", "Non-blockingly returns Some(value) if completed, or None."},
	{"isDone", false, "", "Boolean", "def isDone: Boolean", "True if the worker computation has finished."},
}

CHANNEL_MODULE_MEMBERS := [?]StdMemberInfo{
	{"unbounded", true, "()", "Channel[T]", "def unbounded[T](): Channel[T]", "Creates an unbounded MPMC FIFO Channel[T]."},
	{"bounded", true, "(capacity: Int)", "Channel[T]", "def bounded[T](capacity: Int): Channel[T]", "Creates a bounded MPMC Channel[T] (capacity == 0 creates a synchronous rendezvous channel)."},
	{"rendezvous", true, "()", "Channel[T]", "def rendezvous[T](): Channel[T]", "Creates a zero-buffer synchronous handoff Channel[T]."},
	{"select", true, "(channels: Seq[Channel[T]], timeoutMs: Int = -1)", "Option[(Int, T)]", "def select[T](channels: Seq[Channel[T]], timeoutMs: Int = -1): Option[(Int, T)]", "Waits up to timeoutMs for any channel in channels to yield a message, returning Some((channelIndex, value)) or None."},
}

CHANNEL_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"send", true, "(value: T)", "Result[Unit, String]", "def send(value: T): Result[Unit, String]", "Sends value into the channel (blocking if bounded & full), returning Err if closed."},
	{"trySend", true, "(value: T)", "Boolean", "def trySend(value: T): Boolean", "Non-blockingly enqueues value if capacity/receiver is immediately available."},
	{"sendTimeout", true, "(value: T, timeoutMs: Int)", "Boolean", "def sendTimeout(value: T, timeoutMs: Int): Boolean", "Attempts to send value within timeoutMs ms."},
	{"recv", true, "()", "Option[T]", "def recv(): Option[T]", "Blocks for the next message, returning Some(value) or None once closed and drained."},
	{"tryRecv", true, "()", "Option[T]", "def tryRecv(): Option[T]", "Non-blockingly dequeues Some(value) if immediately available, or None."},
	{"recvTimeout", true, "(timeoutMs: Int)", "Option[T]", "def recvTimeout(timeoutMs: Int): Option[T]", "Waits up to timeoutMs ms for a message, returning Some(value) or None."},
	{"drain", true, "()", "List[T]", "def drain(): List[T]", "Non-blockingly drains all currently queued items into a List[T]."},
	{"close", true, "()", "Unit", "def close(): Unit", "Closes the channel and wakes all waiting senders, receivers, and Channel.select calls."},
	{"isClosed", false, "", "Boolean", "def isClosed: Boolean", "True if close() has been called on this channel."},
	{"size", false, "", "Int", "def size: Int", "Number of items currently buffered in this channel."},
	{"capacity", false, "", "Int", "def capacity: Int", "Channel buffer capacity (-1 for unbounded, 0 for rendezvous)."},
	{"iterator", false, "", "Iterator[T]", "def iterator: Iterator[T]", "Lazy Iterator[T] receiving messages until the channel is closed and empty."},
}

MUTEX_MODULE_MEMBERS := [?]StdMemberInfo{
	{"new", true, "()", "Mutex", "def new(): Mutex", "Creates a new unlocked Mutex."},
}

MUTEX_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"lock", true, "()", "Unit", "def lock(): Unit", "Acquires the mutex lock, blocking until available."},
	{"tryLock", true, "()", "Boolean", "def tryLock(): Boolean", "Attempts to acquire the lock without blocking."},
	{"unlock", true, "()", "Unit", "def unlock(): Unit", "Releases the mutex lock."},
	{"withLock", true, "(fn: () => T)", "T", "def withLock[T](fn: () => T): T", "Acquires the lock, executes fn(), and guarantees unlock on return."},
}

ATOMIC_INT_MODULE_MEMBERS := [?]StdMemberInfo{
	{"new", true, "(initial: Int = 0)", "AtomicInt", "def new(initial: Int = 0): AtomicInt", "Creates a 64-bit AtomicInt initialized to initial."},
}

ATOMIC_INT_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"get", true, "()", "Int", "def get(): Int", "Atomically loads the current 64-bit integer value."},
	{"value", false, "", "Int", "def value: Int", "Atomically loads the current 64-bit integer value."},
	{"set", true, "(next: Int)", "Unit", "def set(next: Int): Unit", "Atomically stores next."},
	{"getAndSet", true, "(next: Int)", "Int", "def getAndSet(next: Int): Int", "Atomically swaps next in and returns the previous value."},
	{"addAndGet", true, "(delta: Int)", "Int", "def addAndGet(delta: Int): Int", "Atomically adds delta and returns the updated value."},
	{"getAndAdd", true, "(delta: Int)", "Int", "def getAndAdd(delta: Int): Int", "Atomically adds delta and returns the previous value."},
	{"incrementAndGet", true, "()", "Int", "def incrementAndGet(): Int", "Atomically increments by 1 and returns the updated value."},
	{"decrementAndGet", true, "()", "Int", "def decrementAndGet(): Int", "Atomically decrements by 1 and returns the updated value."},
	{"compareAndSwap", true, "(expected: Int, next: Int)", "Boolean", "def compareAndSwap(expected: Int, next: Int): Boolean", "Atomically sets value to next iff current value == expected."},
}

POLL_MODULE_MEMBERS := [?]StdMemberInfo{
	{"readable", true, "(handles: Seq[Any], timeoutMs: Int = -1)", "Result[List[Int], IoError]", "def readable(handles: Seq[Any], timeoutMs: Int = -1): Result[List[Int], IoError]", "Polls File pipes and TcpStream / TcpListener / UdpSocket handles up to timeoutMs and returns 0-based indices ready for reading."},
	{"writable", true, "(handles: Seq[Any], timeoutMs: Int = -1)", "Result[List[Int], IoError]", "def writable(handles: Seq[Any], timeoutMs: Int = -1): Result[List[Int], IoError]", "Polls File pipes and network sockets up to timeoutMs and returns 0-based indices ready for writing."},
}

SIGNAL_MODULE_MEMBERS := [?]StdMemberInfo{
	{"on", true, "(sig: String, handler: String => Unit)", "Result[Unit, IoError]", "def on(sig: String, handler: String => Unit): Result[Unit, IoError]", "Installs a main-VM safe-point callback for OS signal sig (e.g. \"SIGINT\", \"SIGTERM\", \"SIGUSR1\")."},
	{"trap", true, "(sigs: String | Seq[String])", "Result[Unit, IoError]", "def trap(sigs: String | Seq[String]): Result[Unit, IoError]", "Traps one or more OS signals for synchronous polling via Signal.poll / Signal.wait / Signal.isInterrupted."},
	{"ignore", true, "(sig: String)", "Result[Unit, IoError]", "def ignore(sig: String): Result[Unit, IoError]", "Ignores OS signal sig (SIG_IGN)."},
	{"reset", true, "(sig: String)", "Result[Unit, IoError]", "def reset(sig: String): Result[Unit, IoError]", "Restores default OS disposition (SIG_DFL) for sig."},
	{"resetAll", true, "()", "Unit", "def resetAll(): Unit", "Restores default disposition for all trapped signals and clears pending state."},
	{"clear", true, "()", "Unit", "def clear(): Unit", "Clears pending unread signal deliveries and resets isInterrupted."},
	{"poll", true, "()", "Option[String]", "def poll(): Option[String]", "Consumes and returns the next pending trapped signal name, or None."},
	{"wait", true, "(timeoutMs: Int = -1)", "Option[String]", "def wait(timeoutMs: Int = -1): Option[String]", "Waits up to timeoutMs ms for a trapped signal and returns Some(name) or None."},
	{"hasPending", true, "(sig: String = \"\")", "Boolean", "def hasPending(sig: String = \"\"): Boolean", "Checks whether any (or a specific) trapped signal is currently pending."},
	{"isInterrupted", false, "", "Boolean", "def isInterrupted: Boolean", "True if a trapped SIGINT or SIGTERM has been received."},
	{"count", true, "(sig: String)", "Int", "def count(sig: String): Int", "Total number of times sig has been delivered since trapped."},
	{"send", true, "(pid: Int, sig: String | Int)", "Result[Unit, IoError]", "def send(pid: Int, sig: String | Int): Result[Unit, IoError]", "Sends OS signal sig to process pid."},
	{"raise", true, "(sig: String | Int)", "Result[Unit, IoError]", "def raise(sig: String | Int): Result[Unit, IoError]", "Sends OS signal sig to the current process."},
}

FFI_MODULE_MEMBERS := [?]StdMemberInfo{
	{"open", true, "(path: String)", "Result[DynLib, IoError]", "def open(path: String): Result[DynLib, IoError]", "Loads an external C shared library (.so, .dylib, or .dll) at runtime."},
	{"libc", true, "()", "Result[DynLib, IoError]", "def libc(): Result[DynLib, IoError]", "Opens the host platform's standard C runtime library."},
	{"libm", true, "()", "Result[DynLib, IoError]", "def libm(): Result[DynLib, IoError]", "Opens the host platform's standard C math library."},
	{"nullPtr", false, "", "CPtr", "val nullPtr: CPtr", "The null C pointer (address 0)."},
	{"sizeofPtr", false, "", "Int", "val sizeofPtr: Int", "Byte width of a native C pointer on the host architecture (8 on 64-bit)."},
	{"ext", false, "", "String", "val ext: String", "Platform shared-library filename extension (\"so\", \"dylib\", or \"dll\")."},
	{"fromAddress", true, "(addr: Int)", "CPtr", "def fromAddress(addr: Int): CPtr", "Wraps a raw integer memory address as a CPtr."},
	{"alloc", true, "(size: Int)", "CPtr", "def alloc(size: Int): CPtr", "Allocates a zero-initialized C heap buffer of size bytes (free with Ffi.free)."},
	{"free", true, "(ptr: CPtr)", "Unit", "def free(ptr: CPtr): Unit", "Frees a C heap buffer previously allocated via Ffi.alloc or Ffi.cString and zeroes ptr."},
	{"cString", true, "(text: String)", "CPtr", "def cString(text: String): CPtr", "Allocates a NUL-terminated UTF-8 C string buffer (free with Ffi.free)."},
	{"withBuffer", true, "(size: Int, body: CPtr => T)", "T", "def withBuffer[T](size: Int, body: CPtr => T): T", "Allocates a temporary zero-initialized C buffer of size bytes and frees it automatically when body returns."},
	{"withCString", true, "(text: String, body: CPtr => T)", "T", "def withCString[T](text: String, body: CPtr => T): T", "Allocates a temporary NUL-terminated UTF-8 C string and frees it automatically when body returns."},
	{"memcpy", true, "(dst: CPtr, src: CPtr, len: Int)", "Unit", "def memcpy(dst: CPtr, src: CPtr, len: Int): Unit", "Copies len raw bytes from src to dst."},
}

DYNLIB_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"path", false, "", "String", "def path: String", "Path or SONAME used to open this shared library."},
	{"isClosed", false, "", "Boolean", "def isClosed: Boolean", "True after close() has unloaded this shared library."},
	{"close", true, "()", "Unit", "def close(): Unit", "Unloads this dynamic library handle."},
	{"symbol", true, "(name: String)", "Result[CPtr, IoError]", "def symbol(name: String): Result[CPtr, IoError]", "Looks up a raw exported C symbol address by name (dlsym / GetProcAddress)."},
	{"bind", true, "(name: String, paramTypes: List[String], retType: String)", "Result[FfiFn, String]", "def bind(name: String, paramTypes: List[String], retType: String): Result[FfiFn, String]", "Binds an exported C function with the given C ABI parameter and return types."},
	{"call", true, "(name: String, paramTypes: List[String], retType: String, args: List[Any])", "Result[Any, String]", "def call(name: String, paramTypes: List[String], retType: String, args: List[Any]): Result[Any, String]", "Looks up and invokes an exported C function in one step."},
}

FFI_FN_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"name", false, "", "String", "def name: String", "Exported C symbol name of this bound function."},
	{"arity", false, "", "Int", "def arity: Int", "Number of C parameters expected by this function."},
	{"returnType", false, "", "String", "def returnType: String", "C return type descriptor of this bound function."},
	{"address", false, "", "CPtr", "def address: CPtr", "Raw function pointer address."},
	{"call", true, "(args: Any*)", "Result[Any, String]", "def call(args: Any*): Result[Any, String]", "Invokes the bound C function using the host C ABI."},
	{"callList", true, "(args: List[Any])", "Result[Any, String]", "def callList(args: List[Any]): Result[Any, String]", "Invokes the bound C function with arguments supplied as a List."},
}

CPTR_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"address", false, "", "Int", "def address: Int", "Raw 64-bit integer memory address."},
	{"isNull", false, "", "Boolean", "def isNull: Boolean", "True when address == 0."},
	{"nonNull", false, "", "Boolean", "def nonNull: Boolean", "True when address != 0."},
	{"offset", true, "(bytes: Int)", "CPtr", "def offset(bytes: Int): CPtr", "Returns a new CPtr offset by bytes from this pointer."},
	{"readI8", true, "(offset: Int = 0)", "Int", "def readI8(offset: Int = 0): Int", "Reads a signed 8-bit integer at byte offset."},
	{"readU8", true, "(offset: Int = 0)", "Int", "def readU8(offset: Int = 0): Int", "Reads an unsigned 8-bit integer at byte offset."},
	{"readI16", true, "(offset: Int = 0)", "Int", "def readI16(offset: Int = 0): Int", "Reads a signed 16-bit integer at byte offset."},
	{"readU16", true, "(offset: Int = 0)", "Int", "def readU16(offset: Int = 0): Int", "Reads an unsigned 16-bit integer at byte offset."},
	{"readI32", true, "(offset: Int = 0)", "Int", "def readI32(offset: Int = 0): Int", "Reads a signed 32-bit integer at byte offset."},
	{"readU32", true, "(offset: Int = 0)", "Int", "def readU32(offset: Int = 0): Int", "Reads an unsigned 32-bit integer at byte offset."},
	{"readI64", true, "(offset: Int = 0)", "Long", "def readI64(offset: Int = 0): Long", "Reads a signed 64-bit integer at byte offset."},
	{"readU64", true, "(offset: Int = 0)", "ULong", "def readU64(offset: Int = 0): ULong", "Reads an unsigned 64-bit integer at byte offset."},
	{"readF32", true, "(offset: Int = 0)", "Double", "def readF32(offset: Int = 0): Double", "Reads a 32-bit float at byte offset as Double."},
	{"readF64", true, "(offset: Int = 0)", "Double", "def readF64(offset: Int = 0): Double", "Reads a 64-bit double at byte offset."},
	{"readPtr", true, "(offset: Int = 0)", "CPtr", "def readPtr(offset: Int = 0): CPtr", "Reads a native pointer at byte offset."},
	{"readCString", true, "(offset: Int = 0)", "String", "def readCString(offset: Int = 0): String", "Reads a NUL-terminated UTF-8 C string starting at byte offset."},
	{"readBytes", true, "(len: Int)", "Bytes", "def readBytes(len: Int): Bytes", "Copies len bytes starting at this pointer (or (offset, len)) into a StOck Bytes buffer."},
	{"writeI8", true, "(offsetOrVal: Int, val: Int = ...)", "Unit", "def writeI8(offset: Int, value: Int): Unit", "Writes an 8-bit integer at offset (or at offset 0 when called with 1 arg)."},
	{"writeU8", true, "(offsetOrVal: Int, val: Int = ...)", "Unit", "def writeU8(offset: Int, value: Int): Unit", "Writes an unsigned 8-bit integer at offset (or at offset 0 when called with 1 arg)."},
	{"writeI16", true, "(offsetOrVal: Int, val: Int = ...)", "Unit", "def writeI16(offset: Int, value: Int): Unit", "Writes a 16-bit integer at offset (or at offset 0 when called with 1 arg)."},
	{"writeU16", true, "(offsetOrVal: Int, val: Int = ...)", "Unit", "def writeU16(offset: Int, value: Int): Unit", "Writes an unsigned 16-bit integer at offset (or at offset 0 when called with 1 arg)."},
	{"writeI32", true, "(offsetOrVal: Int, val: Int = ...)", "Unit", "def writeI32(offset: Int, value: Int): Unit", "Writes a 32-bit integer at offset (or at offset 0 when called with 1 arg)."},
	{"writeU32", true, "(offsetOrVal: Int, val: Int = ...)", "Unit", "def writeU32(offset: Int, value: Int): Unit", "Writes an unsigned 32-bit integer at offset (or at offset 0 when called with 1 arg)."},
	{"writeI64", true, "(offsetOrVal: Long, val: Long = ...)", "Unit", "def writeI64(offset: Int, value: Long): Unit", "Writes a 64-bit integer at offset (or at offset 0 when called with 1 arg)."},
	{"writeU64", true, "(offsetOrVal: ULong, val: ULong = ...)", "Unit", "def writeU64(offset: Int, value: ULong): Unit", "Writes an unsigned 64-bit integer at offset (or at offset 0 when called with 1 arg)."},
	{"writeF32", true, "(offsetOrVal: Double, val: Double = ...)", "Unit", "def writeF32(offset: Int, value: Double): Unit", "Writes a 32-bit float at offset (or at offset 0 when called with 1 arg)."},
	{"writeF64", true, "(offsetOrVal: Double, val: Double = ...)", "Unit", "def writeF64(offset: Int, value: Double): Unit", "Writes a 64-bit double at offset (or at offset 0 when called with 1 arg)."},
	{"writePtr", true, "(offsetOrVal: CPtr, val: CPtr = ...)", "Unit", "def writePtr(offset: Int, value: CPtr): Unit", "Writes a native pointer at offset (or at offset 0 when called with 1 arg)."},
	{"writeBytes", true, "(data: Bytes)", "Unit", "def writeBytes(data: Bytes): Unit", "Copies data bytes into C memory at offset 0 (or (offset, data))."},
	{"writeCString", true, "(text: String)", "Unit", "def writeCString(text: String): Unit", "Writes a NUL-terminated UTF-8 string into C memory at offset 0 (or (offset, text))."},
}

lookup_stdlib_module_doc :: proc(mod_name: string) -> (StdModuleDoc, bool) {
	for m in STDLIB_MODULE_DOCS {
		if m.name == mod_name {
			return m, true
		}
	}
	return {}, false
}

get_stdlib_module_members :: proc(mod_name: string) -> []StdMemberInfo {
	switch mod_name {
	case "Fs":            return FS_MODULE_MEMBERS[:]
	case "File":          return FILE_MODULE_MEMBERS[:]
	case "Path":          return PATH_MODULE_MEMBERS[:]
	case "Math":          return MATH_MODULE_MEMBERS[:]
	case "Sys":           return SYS_MODULE_MEMBERS[:]
	case "Process":       return PROCESS_MODULE_MEMBERS[:]
	case "Time":          return TIME_MODULE_MEMBERS[:]
	case "DateTime":      return DATETIME_MODULE_MEMBERS[:]
	case "Duration":      return DURATION_MODULE_MEMBERS[:]
	case "ULong":         return ULONG_MODULE_MEMBERS[:]
	case "Crypto":        return CRYPTO_MODULE_MEMBERS[:]
	case "Base64":        return BASE64_MODULE_MEMBERS[:]
	case "Url":           return URL_MODULE_MEMBERS[:]
	case "Json":          return JSON_MODULE_MEMBERS[:]
	case "Csv":           return CSV_MODULE_MEMBERS[:]
	case "Toml":          return TOML_MODULE_MEMBERS[:]
	case "Cli", "Args":   return CLI_MODULE_MEMBERS[:]
	case "CliSpec":       return CLI_SPEC_MODULE_MEMBERS[:]
	case "Net":           return NET_MODULE_MEMBERS[:]
	case "Http":          return HTTP_MODULE_MEMBERS[:]
	case "HttpResponse":  return HTTP_RESPONSE_MODULE_MEMBERS[:]
	case "Gzip":          return GZIP_MODULE_MEMBERS[:]
	case "Zlib":          return ZLIB_MODULE_MEMBERS[:]
	case "Deflate":       return DEFLATE_MODULE_MEMBERS[:]
	case "Tar":           return TAR_MODULE_MEMBERS[:]
	case "TarEntry":      return TAR_ENTRY_MODULE_MEMBERS[:]
	case "Zip":           return ZIP_MODULE_MEMBERS[:]
	case "ZipEntry":      return ZIP_ENTRY_MODULE_MEMBERS[:]
	case "Task", "Future": return TASK_MODULE_MEMBERS[:]
	case "Channel":       return CHANNEL_MODULE_MEMBERS[:]
	case "Mutex":         return MUTEX_MODULE_MEMBERS[:]
	case "AtomicInt":     return ATOMIC_INT_MODULE_MEMBERS[:]
	case "Poll":          return POLL_MODULE_MEMBERS[:]
	case "Signal":        return SIGNAL_MODULE_MEMBERS[:]
	case "Ffi":           return FFI_MODULE_MEMBERS[:]
	case "CPtr":          return CPTR_MODULE_MEMBERS[:]
	case "Regex":         return REGEX_MODULE_MEMBERS[:]
	case "Bytes":         return BYTES_MODULE_MEMBERS[:]
	case "StringBuilder": return STRING_BUILDER_MODULE_MEMBERS[:]
	case "Assert":        return ASSERT_MODULE_MEMBERS[:]
	case "StdIn":         return STDIN_MODULE_MEMBERS[:]
	case "StdOut", "StdErr":
		return STDOUT_MODULE_MEMBERS[:]
	case "Console":       return CONSOLE_MODULE_MEMBERS[:]
	case "SeekFrom":      return SEEK_FROM_MODULE_MEMBERS[:]
	case "IoError":       return IO_ERROR_MODULE_MEMBERS[:]
	case "NetError":      return NET_ERROR_MODULE_MEMBERS[:]
	case "Iterator", "View":
		return ITERATOR_MODULE_MEMBERS[:]
	case "Ordering":
		return ORDERING_MODULE_MEMBERS[:]
	case "List":
		return LIST_MODULE_MEMBERS[:]
	case "Array":
		return ARRAY_MODULE_MEMBERS[:]
	case "ArrayBuffer":
		return ARRAY_BUFFER_MODULE_MEMBERS[:]
	case "Deque":
		return DEQUE_MODULE_MEMBERS[:]
	case "PriorityQueue":
		return PRIORITY_QUEUE_MODULE_MEMBERS[:]
	case "Map":
		return MAP_MODULE_MEMBERS[:]
	case "MutableMap":
		return MUTABLE_MAP_MODULE_MEMBERS[:]
	case "Set":
		return SET_MODULE_MEMBERS[:]
	case "MutableSet":
		return MUTABLE_SET_MODULE_MEMBERS[:]
	}
	return nil
}

get_stdlib_instance_members :: proc(type_head: string) -> []StdMemberInfo {
	switch type_head {
	case "String":
		return STRING_INSTANCE_MEMBERS[:]
	case "List", "Seq":
		return SEQ_INSTANCE_MEMBERS[:]
	case "Array":
		return ARRAY_INSTANCE_MEMBERS[:]
	case "ArrayBuffer":
		return ARRAY_BUFFER_INSTANCE_MEMBERS[:]
	case "Deque":
		return DEQUE_INSTANCE_MEMBERS[:]
	case "PriorityQueue":
		return PRIORITY_QUEUE_INSTANCE_MEMBERS[:]
	case "Option":
		return OPTION_INSTANCE_MEMBERS[:]
	case "Iterator", "View":
		return ITERATOR_INSTANCE_MEMBERS[:]
	case "Ordering":
		return ORDERING_INSTANCE_MEMBERS[:]
	case "Result":
		return RESULT_INSTANCE_MEMBERS[:]
	case "IoError", "NetError":
		return STD_ERROR_INSTANCE_MEMBERS[:]
	case "Map":
		return MAP_INSTANCE_MEMBERS[:]
	case "MutableMap":
		return MAP_INSTANCE_MEMBERS[:]
	case "Set", "MutableSet":
		return SET_INSTANCE_MEMBERS[:]
	case "Bytes":
		return BYTES_INSTANCE_MEMBERS[:]
	case "StringBuilder":
		return STRING_BUILDER_INSTANCE_MEMBERS[:]
	case "File":
		return FILE_INSTANCE_MEMBERS[:]
	case "FileStat":
		return FILE_STAT_INSTANCE_MEMBERS[:]
	case "DirEntry":
		return DIR_ENTRY_INSTANCE_MEMBERS[:]
	case "Regex":
		return REGEX_INSTANCE_MEMBERS[:]
	case "RegexMatch":
		return REGEX_MATCH_INSTANCE_MEMBERS[:]
	case "DateTime":
		return DATETIME_INSTANCE_MEMBERS[:]
	case "Duration":
		return DURATION_INSTANCE_MEMBERS[:]
	case "ParsedUrl":
		return PARSED_URL_INSTANCE_MEMBERS[:]
	case "Json":
		return JSON_INSTANCE_MEMBERS[:]
	case "CliSpec":
		return CLI_SPEC_INSTANCE_MEMBERS[:]
	case "ParsedArgs":
		return PARSED_ARGS_INSTANCE_MEMBERS[:]
	case "TcpStream":
		return TCP_STREAM_INSTANCE_MEMBERS[:]
	case "TcpListener":
		return TCP_LISTENER_INSTANCE_MEMBERS[:]
	case "UdpSocket":
		return UDP_SOCKET_INSTANCE_MEMBERS[:]
	case "UnixStream":
		return UNIX_STREAM_INSTANCE_MEMBERS[:]
	case "UnixListener":
		return UNIX_LISTENER_INSTANCE_MEMBERS[:]
	case "HttpRequest":
		return HTTP_REQUEST_INSTANCE_MEMBERS[:]
	case "HttpResponse":
		return HTTP_RESPONSE_INSTANCE_MEMBERS[:]
	case "HttpServer":
		return HTTP_SERVER_INSTANCE_MEMBERS[:]
	case "TarEntry":
		return TAR_ENTRY_INSTANCE_MEMBERS[:]
	case "ZipEntry":
		return ZIP_ENTRY_INSTANCE_MEMBERS[:]
	case "Future", "Task":
		return FUTURE_INSTANCE_MEMBERS[:]
	case "Channel":
		return CHANNEL_INSTANCE_MEMBERS[:]
	case "Mutex":
		return MUTEX_INSTANCE_MEMBERS[:]
	case "AtomicInt":
		return ATOMIC_INT_INSTANCE_MEMBERS[:]
	case "DynLib":
		return DYNLIB_INSTANCE_MEMBERS[:]
	case "FfiFn":
		return FFI_FN_INSTANCE_MEMBERS[:]
	case "CPtr":
		return CPTR_INSTANCE_MEMBERS[:]
	case "ProcessResult":
		return PROCESS_RESULT_MEMBERS[:]
	case "ChildProcess":
		return CHILD_PROCESS_MEMBERS[:]
	case "Int", "Long", "Short", "Byte", "UInt", "ULong":
		return NUMERIC_INSTANCE_MEMBERS[:]
	case "Double", "Float":
		return FLOAT_INSTANCE_MEMBERS[:]
	case "Char":
		return CHAR_INSTANCE_MEMBERS[:]
	}
	return nil
}

get_stdlib_extra_instance_members :: proc(type_head: string) -> []StdMemberInfo {
	switch type_head {
	case "ArrayBuffer":
		return ARRAY_BUFFER_EXTRA_MEMBERS[:]
	case "MutableMap":
		return MUTABLE_MAP_EXTRA_MEMBERS[:]
	}
	return nil
}

lookup_stdlib_module_member :: proc(mod_name: string, member: string) -> (StdMemberInfo, bool) {
	for m in get_stdlib_module_members(mod_name) {
		if m.name == member {
			return m, true
		}
	}
	return {}, false
}

lookup_stdlib_instance_member :: proc(type_head: string, member: string) -> (StdMemberInfo, bool) {
	for m in get_stdlib_extra_instance_members(type_head) {
		if m.name == member {
			return m, true
		}
	}
	for m in get_stdlib_instance_members(type_head) {
		if m.name == member {
			return m, true
		}
	}
	if type_head == "StdIn" || type_head == "StdOut" || type_head == "StdErr" || type_head == "Console" {
		return lookup_stdlib_module_member(type_head, member)
	}
	return {}, false
}

lookup_prelude_function :: proc(name: string) -> (StdMemberInfo, bool) {
	for m in PRELUDE_FUNCTIONS {
		if m.name == name {
			return m, true
		}
	}
	return {}, false
}

// ============================================================================
// Built-in Receiver Type Docs & Per-Import Module Breakdowns (for REPL `:doc` & Hover)
// ============================================================================

STDLIB_BUILTIN_TYPE_DOCS := [?]StdModuleDoc{
	{"FileStat", "std.fs", "case class FileStat", "Filesystem metadata record (name, path, size, modifiedUnixMs, isDir, isFile, isSymlink, mode) returned by Fs.stat."},
	{"DirEntry", "std.fs", "case class DirEntry", "Directory entry record (name, path, isDir, isFile, isSymlink) returned by Fs.listDir."},
	{"ProcessResult", "std.process", "case class ProcessResult", "Completed subprocess outcome (exitCode, stdout, stderr, ok) returned by Process.run / Process.shell / ChildProcess.communicate."},
	{"ChildProcess", "std.process", "class ChildProcess", "Asynchronous spawned subprocess handle with piped stdin/stdout/stderr File handles, non-blocking poll/communicate, and signal control."},
	{"RegexMatch", "std.regex", "case class RegexMatch", "Regular expression match span (matched, start, end, groups, group(i)) returned by Regex.findFirst / Regex.findAll."},
	{"ParsedUrl", "std.encoding", "case class ParsedUrl", "Parsed RFC 3986 URL record (scheme, host, port, effectivePort, path, query, fragment, userInfo, origin, queryParams) returned by Url.parse."},
	{"ParsedArgs", "std.cli", "class ParsedArgs", "Parsed CLI arguments result queried for flags, typed options, positionals, and matched subcommands."},
	{"TcpStream", "std.net", "class TcpStream", "Connected TCP or TLS 1.3 client/accepted socket stream supporting buffered, exact, line-oriented, and timeout-bounded I/O."},
	{"TcpListener", "std.net", "class TcpListener", "Bound TCP server listening socket accepting incoming TcpStream connections."},
	{"UdpSocket", "std.net", "class UdpSocket", "Bound connectionless UDP datagram socket supporting sendTo / recvFrom / recvStringFrom."},
	{"UnixStream", "std.net", "class UnixStream", "Connected local AF_UNIX SOCK_STREAM socket supporting buffered, exact, line-oriented, and Poll-multiplexed I/O."},
	{"UnixListener", "std.net", "class UnixListener", "Bound local AF_UNIX SOCK_STREAM server socket accepting UnixStream connections."},
	{"HttpRequest", "std.http", "case class HttpRequest", "Incoming HTTP/1.1 server request record (method, path, query, target, version, headers, queryParams, body, bodyBytes, remoteAddr, header, queryParam, json)."},
	{"HttpResponse", "std.http", "case class HttpResponse / object HttpResponse", "HTTP/1.1 response record & builder (status, statusText, url, headers, body, bodyBytes, isOk, header, json, withHeader, HttpResponse.ok/text/html/json/bytes/status)."},
	{"HttpServer", "std.http", "class HttpServer", "Background HTTP/1.1 server handle returned by Http.serveAsync (addr, host, port, url, isRunning, requestCount, close)."},
	{"TarEntry", "std.archive", "case class TarEntry / object TarEntry", "USTAR/PAX Tar archive entry record (path, data, size, mode, mtime, isDir, isFile, text)."},
	{"ZipEntry", "std.archive", "case class ZipEntry / object ZipEntry", "PKZIP archive entry record (path, data, size, compressedSize, crc32, mode, isDir, isFile, text)."},
	{"DynLib", "std.ffi", "class DynLib", "Loaded native shared library handle (.so / .dylib / .dll) supporting symbol lookup and C-ABI function binding."},
	{"FfiFn", "std.ffi", "class FfiFn", "Bound native C ABI function callable via fn(args...) or fn.call(args...)."},
	{"String", "std.text", "class String", "Immutable UTF-8 string supporting slicing, searching, case conversion, regex compilation, and safe numeric parsing."},
	{"Int", "std.math", "type Int", "Signed 64-bit integer primitive (alias: Long)."},
	{"Double", "std.math", "type Double", "64-bit IEEE-754 floating-point primitive (alias: Float)."},
	{"Char", "std.text", "type Char", "Unicode scalar value (32-bit rune) supporting character classification and case conversion."},
	{"Boolean", "std.result", "type Boolean", "Logical truth value: true or false."},
}

lookup_stdlib_type_doc :: proc(type_name: string) -> (StdModuleDoc, bool) {
	for td in STDLIB_BUILTIN_TYPE_DOCS {
		if td.name == type_name {
			return td, true
		}
	}
	return {}, false
}

StdImportItem :: struct {
	name:          string,
	decl_head:     string,
	summary:       string,
	module_owner:  string, // non-empty => get_stdlib_module_members(module_owner)
	instance_type: string, // non-empty => get_stdlib_extra_instance_members + get_stdlib_instance_members
}

StdImportOverview :: struct {
	name:           string, // canonical dotted import path, e.g. "std.fs"
	slash_path:     string, // e.g. "std/fs"
	description:    string,
	default_alias:  string, // e.g. "fs" when `import std.fs` binds `fs`, or "" for multi-symbol namespace modules
	wildcard_owner: string, // e.g. "Fs" when `import std.fs.*` brings `Fs.*` methods directly into scope
	items:          []StdImportItem,
}

STD_IO_ITEMS := [?]StdImportItem{
	{"StdIn", "object StdIn", "Standard input line, token, and typed numeric readers (+ StdIn.fromString)", "StdIn", ""},
	{"StdOut", "object StdOut", "Buffered standard output writer, printf/format, and ANSI styling", "StdOut", ""},
	{"StdErr", "object StdErr", "Standard error writer (same stream methods as StdOut)", "", ""},
	{"Console", "object Console", "Interactive console prompts (readLine(prompt)) and ANSI styling", "Console", ""},
}

STD_FS_ITEMS := [?]StdImportItem{
	{"Fs", "object Fs", "Filesystem reading, writing, streaming File handles, directory traversal, and metadata", "Fs", ""},
	{"File", "class File / object File", "Streaming OS file/pipe handle opened via File(path, mode = \"r\") or Fs.open", "File", "File"},
	{"SeekFrom", "enum SeekFrom", "File seek origin: Start(pos: Int) | Current(delta: Int) | End(delta: Int)", "SeekFrom", ""},
	{"FileStat", "case class FileStat", "File metadata record returned by Fs.stat", "", "FileStat"},
	{"DirEntry", "case class DirEntry", "Directory entry record returned by Fs.listDir", "", "DirEntry"},
}

STD_PATH_ITEMS := [?]StdImportItem{
	{"Path", "object Path", "Comptime-safe lexical path joining, normalization, extensions, relative paths, and glob matching", "Path", ""},
}

STD_COLLECTIONS_ITEMS := [?]StdImportItem{
	{"List", "class List[T] / object List", "Immutable singly-linked sequence", "List", "List"},
	{"Array", "class Array[T] / object Array", "Fixed-length mutable contiguous sequence (shares Seq combinators with List)", "", ""},
	{"ArrayBuffer", "class ArrayBuffer[T] / object ArrayBuffer", "Growable mutable contiguous sequence (+ append, push, pop, insert, removeAt, clear)", "", "ArrayBuffer"},
	{"Deque", "class Deque[T] / object Deque", "Double-ended O(1) ring-buffer queue", "", "Deque"},
	{"PriorityQueue", "class PriorityQueue[T] / object PriorityQueue", "Binary min/max/custom-comparator heap priority queue", "", "PriorityQueue"},
	{"Map", "class Map[K, V] / object Map", "Immutable structural hash map", "", "Map"},
	{"MutableMap", "class MutableMap[K, V] / object MutableMap", "In-place mutable structural hash map (+ put, remove, getOrUpdate, clear, toMap)", "", "MutableMap"},
	{"Set", "class Set[T] / object Set", "Immutable structural hash set", "", "Set"},
	{"MutableSet", "class MutableSet[T] / object MutableSet", "In-place mutable structural hash set (+ add, remove, clear, toSet)", "", "MutableSet"},
	{"Iterator", "class Iterator[T] / object Iterator", "Lazy O(1)-memory streaming pipeline", "Iterator", "Iterator"},
	{"View", "class View[T] / object View", "Alias for Iterator — lazy O(1)-memory streaming collection view", "", ""},
	{"Ordering", "class Ordering[T] / object Ordering", "Composable comparators for sorting and PriorityQueue", "Ordering", "Ordering"},
}

STD_TEXT_ITEMS := [?]StdImportItem{
	{"StringBuilder", "class StringBuilder / object StringBuilder", "Growable mutable UTF-8 text builder", "StringBuilder", "StringBuilder"},
	{"String", "class String", "Built-in immutable UTF-8 text methods (trim, split, linesIter, slice, replace, toIntOpt, ...)", "", "String"},
	{"Char", "type Char", "Unicode code point predicates & case conversions (isDigit, isLetter, isWhitespace, toUpper, ...)", "", "Char"},
}

STD_BYTES_ITEMS := [?]StdImportItem{
	{"Bytes", "class Bytes / object Bytes", "Dense u8 byte buffer with UTF-8/Hex/Base64 codecs and little/big-endian binary readers & writers", "Bytes", "Bytes"},
}

STD_REGEX_ITEMS := [?]StdImportItem{
	{"Regex", "class Regex / object Regex", "Compiled regular expression engine supporting matching, capture groups, replacement, and splitting", "Regex", "Regex"},
	{"RegexMatch", "case class RegexMatch", "Match span & capture groups returned by Regex.findFirst and Regex.findAll", "", "RegexMatch"},
}

STD_MATH_ITEMS := [?]StdImportItem{
	{"Math", "object Math", "Constants (PI, E, TAU), trigonometry, rounding, number theory, and Euclidean floorDiv/floorMod", "Math", ""},
	{"ULong", "type ULong / object ULong", "Unsigned 64-bit integer operations, parsing, radix formatting, and unsigned ordering", "ULong", ""},
}

STD_OS_ITEMS := [?]StdImportItem{
	{"Sys", "object Sys", "CLI args, environment variables, working directory, standard paths, OS signals, and host metadata", "Sys", ""},
}

STD_PROCESS_ITEMS := [?]StdImportItem{
	{"Process", "object Process", "Synchronous subprocess execution (run, shell) and asynchronous ChildProcess spawning", "Process", ""},
	{"ProcessResult", "case class ProcessResult", "Completed subprocess exit code, stdout, and stderr", "", "ProcessResult"},
	{"ChildProcess", "class ChildProcess", "Piped child process handle with non-blocking communicate, poll, wait, and signal control", "", "ChildProcess"},
}

STD_TIME_ITEMS := [?]StdImportItem{
	{"Time", "object Time", "Monotonic high-resolution timers, Unix clocks, sleep, and Time.measure / measureDuration", "Time", ""},
	{"DateTime", "class DateTime / object DateTime", "Comptime-safe UTC/offset date-time construction, ISO-8601 & pattern formatting, and calendar math", "DateTime", "DateTime"},
	{"Duration", "class Duration / object Duration", "Signed nanosecond time span with ISO-8601 & human duration parsing and arithmetic", "Duration", "Duration"},
}

STD_NET_ITEMS := [?]StdImportItem{
	{"Net", "object Net", "DNS resolution, TCP client/server connections, TLS 1.3 encrypted streams, UDP sockets, and Unix domain sockets", "Net", ""},
	{"TcpStream", "class TcpStream", "Connected TCP or TLS 1.3 byte/line stream", "", "TcpStream"},
	{"TcpListener", "class TcpListener", "Listening TCP server socket accepting TcpStream connections", "", "TcpListener"},
	{"UdpSocket", "class UdpSocket", "Bound connectionless UDP datagram socket", "", "UdpSocket"},
	{"UnixStream", "class UnixStream", "Connected local AF_UNIX SOCK_STREAM byte/line stream", "", "UnixStream"},
	{"UnixListener", "class UnixListener", "Listening local AF_UNIX SOCK_STREAM server socket accepting UnixStream connections", "", "UnixListener"},
	{"NetError", "enum NetError", "Typed network failure ADT (ConnectionRefused, TimedOut, DnsFailed, TlsFailed, ...)", "", ""},
}

STD_HTTP_ITEMS := [?]StdImportItem{
	{"Http", "object Http", "HTTP/1.1 & HTTPS client (with gzip/deflate decoding) and local HTTP/1.1 server (serve, serveOnce, serveListener, serveAsync)", "Http", ""},
	{"HttpRequest", "case class HttpRequest", "Incoming HTTP/1.1 server request record (method, path, queryParams, headers, body, json)", "", "HttpRequest"},
	{"HttpResponse", "case class HttpResponse / object HttpResponse", "HTTP response status, headers, body, .json() decoder, and server response builders (ok, text, html, json, status, withHeader)", "HttpResponse", "HttpResponse"},
	{"HttpServer", "class HttpServer", "Background HTTP/1.1 server handle returned by Http.serveAsync (addr, port, url, close)", "", "HttpServer"},
	{"NetError", "enum NetError", "Typed network/HTTP error ADT returned in Result[HttpResponse, NetError]", "", ""},
}

STD_COMPRESS_ITEMS := [?]StdImportItem{
	{"Gzip", "object Gzip", "RFC 1952 Gzip compression, decompression, and convenience file readers/writers", "Gzip", ""},
	{"Zlib", "object Zlib", "RFC 1950 Zlib compression and decompression with Adler-32 checksum", "Zlib", ""},
	{"Deflate", "object Deflate", "Raw RFC 1951 DEFLATE bitstream compression and decompression", "Deflate", ""},
}

STD_ARCHIVE_ITEMS := [?]StdImportItem{
	{"Tar", "object Tar", "USTAR & PAX Tar (.tar, .tar.gz) creation, listing, reading, directory packing, and traversal-safe extraction", "Tar", ""},
	{"TarEntry", "case class TarEntry / object TarEntry", "Tar archive entry record (path, data, size, mode, mtime, isDir)", "TarEntry", "TarEntry"},
	{"Zip", "object Zip", "PKZIP (.zip) creation, Central Directory reading, directory packing, and traversal-safe extraction", "Zip", ""},
	{"ZipEntry", "case class ZipEntry / object ZipEntry", "ZIP archive entry record (path, data, size, compressedSize, crc32, mode, isDir)", "ZipEntry", "ZipEntry"},
}

STD_JSON_ITEMS := [?]StdImportItem{
	{"Json", "enum Json / object Json", "RFC 8259 JSON ADT (Null, Bool, Num, Str, Arr, Obj), parser, serializer, and typed Json.decode[T]", "Json", "Json"},
}

STD_CSV_ITEMS := [?]StdImportItem{
	{"Csv", "object Csv", "RFC 4180 CSV row & header-map parser and formatter", "Csv", ""},
}

STD_TOML_ITEMS := [?]StdImportItem{
	{"Toml", "object Toml", "TOML v1.0 document parser (into Json.Obj or Map) and serializer", "Toml", ""},
}

STD_ENCODING_ITEMS := [?]StdImportItem{
	{"Base64", "object Base64", "RFC 4648 standard and URL-safe Base64 encoder and decoder", "Base64", ""},
	{"Url", "object Url", "RFC 3986 URL parser, percent-encoder, form-encoder, and query-string codec", "Url", ""},
	{"ParsedUrl", "case class ParsedUrl", "Structured URL record returned by Url.parse", "", "ParsedUrl"},
}

STD_CLI_ITEMS := [?]StdImportItem{
	{"Cli", "object Cli", "Schemaless CLI parser (parse, parseSys) and declarative schema builder (Cli.spec)", "Cli", ""},
	{"Args", "object Args", "CLI argument parser alias for Cli (Args.parseSys, Args.parse, Args.spec)", "", ""},
	{"CliSpec", "class CliSpec / object CliSpec", "Declarative CLI flags, typed options, positionals, subcommands, and --help builder (CliSpec(name, desc))", "CliSpec", "CliSpec"},
	{"ParsedArgs", "class ParsedArgs", "Parsed flags, typed option getters, positionals, and subcommand results (returned by Cli.parse / spec.parse)", "", "ParsedArgs"},
}

STD_CRYPTO_ITEMS := [?]StdImportItem{
	{"Crypto", "object Crypto", "OS CSPRNG randomness/UUIDs, CRC32/Adler32, SHA-2/SHA-3/BLAKE2b/BLAKE3 digests, HMACs, and constantTimeEquals", "Crypto", ""},
}

STD_CONCURRENT_ITEMS := [?]StdImportItem{
	{"Task", "object Task (alias: Future)", "Multi-core isolated worker-VM task spawning and work-stealing Task.parMap / parForeach", "Task", ""},
	{"Future", "class Future[T]", "Asynchronous worker result handle (await, awaitResult, awaitTimeout, poll, isDone)", "", "Future"},
	{"Channel", "class Channel[T] / object Channel", "Thread-safe unbounded, bounded, and rendezvous MPMC channels + Channel.select", "Channel", "Channel"},
	{"Poll", "object Poll", "Non-blocking readiness multiplexer across File pipes and TCP/UDP sockets", "Poll", ""},
}

STD_SYNC_ITEMS := [?]StdImportItem{
	{"Mutex", "class Mutex / object Mutex", "Mutual exclusion lock with RAII-style Mutex.withLock", "Mutex", "Mutex"},
	{"AtomicInt", "class AtomicInt / object AtomicInt", "Lock-free 64-bit atomic integer with CAS and fetch-add intrinsics", "AtomicInt", "AtomicInt"},
}

STD_SIGNAL_ITEMS := [?]StdImportItem{
	{"Signal", "object Signal", "Async-signal-safe OS signal callbacks, synchronous trapping/polling, and process signal delivery", "Signal", ""},
}

STD_FFI_ITEMS := [?]StdImportItem{
	{"Ffi", "object Ffi", "Cross-platform dynamic C library loader (open, libc, libm) and raw C memory helpers", "Ffi", ""},
	{"DynLib", "class DynLib", "Loaded shared library handle (.so / .dylib / .dll) returned by Ffi.open / Ffi.libc / Ffi.libm", "", "DynLib"},
	{"FfiFn", "class FfiFn", "Bound native C ABI function handle returned by lib.bind(...)", "", "FfiFn"},
	{"CPtr", "class CPtr / object CPtr", "Raw 64-bit C memory pointer constructed via CPtr(address = 0), CPtr.nullPtr, or Ffi.alloc", "CPtr", "CPtr"},
}

STD_RESULT_ITEMS := [?]StdImportItem{
	{"Option", "enum Option[T]", "Some(value: T) | None — optional value container supporting '?' propagation and for-comprehensions", "", "Option"},
	{"Result", "enum Result[T, E]", "Ok(value: T) | Err(error: E) — recoverable error container supporting '?' propagation and for-comprehensions", "", "Result"},
}

STD_ERRORS_ITEMS := [?]StdImportItem{
	{"IoError", "enum IoError", "Structured filesystem, pipe, and subprocess error ADT", "IoError", "IoError"},
	{"NetError", "enum NetError", "Structured DNS, TCP, TLS, UDP, and HTTP error ADT", "NetError", "NetError"},
}

STD_TEST_ITEMS := [?]StdImportItem{
	{"Assert", "object Assert", "Structural @test assertions (assertEq, assertOk, assertSome, ... are also built into the global prelude)", "Assert", ""},
}

STDLIB_IMPORT_OVERVIEWS := [?]StdImportOverview{
	{"std.io", "std/io", "Standard I/O streams (StdIn, StdOut, StdErr) and interactive ANSI Console utilities.", "", "", STD_IO_ITEMS[:]},
	{"std.fs", "std/fs", "Filesystem reading, writing, streaming File handles, directory traversal, and file metadata.", "fs", "Fs", STD_FS_ITEMS[:]},
	{"std.path", "std/path", "Comptime-safe lexical path joining, normalization, extensions, relative paths, and glob matching.", "path", "Path", STD_PATH_ITEMS[:]},
	{"std.collections", "std/collections", "Immutable and mutable sequences, double-ended queues, priority queues, structural hash maps/sets, lazy iterators, and comparators.", "", "", STD_COLLECTIONS_ITEMS[:]},
	{"std.text", "std/text", "UTF-8 String manipulation, Char classification, and mutable StringBuilder.", "", "", STD_TEXT_ITEMS[:]},
	{"std.bytes", "std/bytes", "Dense u8 byte buffer (Bytes), UTF-8/Hex/Base64 codecs, and little/big-endian binary readers & writers.", "bytes", "Bytes", STD_BYTES_ITEMS[:]},
	{"std.regex", "std/regex", "Regular expression compilation, matching, capture groups (RegexMatch), replacement, and splitting.", "regex", "Regex", STD_REGEX_ITEMS[:]},
	{"std.math", "std/math", "Mathematical constants, trigonometry, rounding, number theory, and unsigned 64-bit ULong operations.", "math", "Math", STD_MATH_ITEMS[:]},
	{"std.os", "std/os", "Process CLI arguments, environment variables, working directory, OS signal helpers, and host system info (Sys).", "os", "Sys", STD_OS_ITEMS[:]},
	{"std.process", "std/process", "Synchronous subprocess execution (ProcessResult) and asynchronous piped ChildProcess management.", "process", "Process", STD_PROCESS_ITEMS[:]},
	{"std.time", "std/time", "Monotonic timers, epoch clocks, Duration spans, sleeping, and ISO-8601 DateTime calendar arithmetic.", "time", "Time", STD_TIME_ITEMS[:]},
	{"std.net", "std/net", "DNS resolution, TCP client/server streams & listeners, TLS 1.3 client streams, UDP sockets, and Unix domain sockets returning NetError.", "net", "Net", STD_NET_ITEMS[:]},
	{"std.http", "std/http", "HTTP/1.1 & HTTPS client (with transparent gzip/deflate decoding) and local HTTP/1.1 server (Http, HttpRequest, HttpResponse, HttpServer).", "http", "Http", STD_HTTP_ITEMS[:]},
	{"std.compress", "std/compress", "Zero-dependency RFC 1951 DEFLATE, RFC 1950 Zlib, and RFC 1952 Gzip compression and decompression (Gzip, Zlib, Deflate).", "", "", STD_COMPRESS_ITEMS[:]},
	{"std.archive", "std/archive", "Zero-dependency USTAR/PAX Tar (.tar, .tar.gz) and PKZIP (.zip) archive creation, inspection, and traversal-safe extraction (Tar, TarEntry, Zip, ZipEntry).", "", "", STD_ARCHIVE_ITEMS[:]},
	{"std.json", "std/json", "RFC 8259 JSON ADT (Json), parser, pretty-printer, and symmetric typed Json.encode / Json.decode[T] codec.", "json", "Json", STD_JSON_ITEMS[:]},
	{"std.csv", "std/csv", "RFC 4180 CSV parser and formatter supporting row lists and header-keyed maps.", "csv", "Csv", STD_CSV_ITEMS[:]},
	{"std.toml", "std/toml", "TOML v1.0 configuration parser, serializer, and symmetric typed Toml.encode / Toml.decode[T] codec.", "toml", "Toml", STD_TOML_ITEMS[:]},
	{"std.encoding", "std/encoding", "RFC 4648 Base64 and RFC 3986 URL percent/form/query encoding & URL parsing (Base64, Url, ParsedUrl).", "", "", STD_ENCODING_ITEMS[:]},
	{"std.cli", "std/cli", "Schemaless and declarative CLI argument parser with typed options, subcommands, and --help generation (Cli, Args, CliSpec, ParsedArgs).", "cli", "Cli", STD_CLI_ITEMS[:]},
	{"std.crypto", "std/crypto", "OS CSPRNG randomness, CRC32/Adler32 checksums, SHA-2/SHA-3/BLAKE2b/BLAKE3 digests, and HMACs.", "crypto", "Crypto", STD_CRYPTO_ITEMS[:]},
	{"std.concurrent", "std/concurrent", "Multi-core parallel worker-VM Tasks/Futures, bounded/unbounded/rendezvous MPMC Channels, and non-blocking I/O Poll multiplexing.", "", "", STD_CONCURRENT_ITEMS[:]},
	{"std.sync", "std/sync", "Thread-safe mutual exclusion locks (Mutex) and lock-free 64-bit atomic integers (AtomicInt).", "", "", STD_SYNC_ITEMS[:]},
	{"std.signal", "std/signal", "Async-signal-safe OS signal trapping, callbacks, synchronous polling/waiting, and delivery.", "signal", "Signal", STD_SIGNAL_ITEMS[:]},
	{"std.ffi", "std/ffi", "Cross-platform C dynamic library loader (dlopen/dlsym), C-ABI call trampoline, and raw C memory pointer helpers (Ffi, DynLib, FfiFn, CPtr).", "", "", STD_FFI_ITEMS[:]},
	{"std.result", "std/result", "Option[T] (Some/None) and Result[T, E] (Ok/Err) algebraic containers and combinators.", "", "", STD_RESULT_ITEMS[:]},
	{"std.errors", "std/errors", "Structured recoverable IoError and NetError algebraic data types.", "", "", STD_ERRORS_ITEMS[:]},
	{"std.test", "std/test", "Native @test suite assertions (Assert: assertEq, assertNe, assertTrue, assertFalse, assertApprox, assertSome, assertNone, assertOk, assertErr, fail).", "test", "Assert", STD_TEST_ITEMS[:]},
}

lookup_stdlib_import_overview :: proc(raw_path: string) -> (StdImportOverview, bool) {
	p := strings.trim_space(raw_path)
	if len(p) >= 2 && p[0] == '"' && p[len(p) - 1] == '"' {
		p = p[1 : len(p) - 1]
	}
	if strings.has_suffix(p, ".*") || strings.has_suffix(p, "._") {
		p = p[:len(p) - 2]
	} else if strings.has_suffix(p, "/*") || strings.has_suffix(p, "/_") {
		p = p[:len(p) - 2]
	}
	if brace := strings.index_byte(p, '{'); brace > 0 {
		p = strings.trim_right(p[:brace], "./")
	}
	// Map alternate virtual paths supported by loader.odin onto canonical `std.*` modules
	switch p {
	case "std.sys", "std/sys":
		p = "std.os"
	case "std.iter", "std/iter", "std.ordering", "std/ordering":
		p = "std.collections"
	case "std.base64", "std/base64", "std.url", "std/url":
		p = "std.encoding"
	case "std.gzip", "std/gzip", "std.zlib", "std/zlib", "std.deflate", "std/deflate":
		p = "std.compress"
	case "std.tar", "std/tar", "std.zip", "std/zip":
		p = "std.archive"
	}
	for ov in STDLIB_IMPORT_OVERVIEWS {
		if ov.name == p || ov.slash_path == p {
			return ov, true
		}
	}
	return {}, false
}

// ============================================================================
// Standard Library Type Construction & Factory Metadata
// ============================================================================

StdTypeCreationKind :: enum {
	Direct_Ctor,          // Directly callable via `TypeName(...)` (plus companion methods)
	Enum_Variants,        // Algebraic data type constructed via enum variants
	Factory_Method,       // Handle or operation-result record created via module/instance methods
	Literal_Or_Primitive, // Built-in literal / primitive scalar type
	Module_Singleton,     // Non-callable module singleton object (`Fs`, `Net`, `Http`, ...)
}

StdTypeCreationInfo :: struct {
	name:          string,
	kind:          StdTypeCreationKind,
	how_to_create: string,
}

STDLIB_TYPE_CREATION_TABLE := [?]StdTypeCreationInfo{
	// Directly instantiable stdlib types (`TypeName(...)`)
	{"List", .Direct_Ctor, "List(e1, e2, ...), List.empty(), List.fill(n, elem), or List.range(lo, hi)"},
	{"Array", .Direct_Ctor, "Array(e1, e2, ...), Array.empty(), or Array.fill(n, elem)"},
	{"ArrayBuffer", .Direct_Ctor, "ArrayBuffer(e1, e2, ...) or ArrayBuffer.empty()"},
	{"Deque", .Direct_Ctor, "Deque(e1, e2, ...) or Deque.empty()"},
	{"PriorityQueue", .Direct_Ctor, "PriorityQueue(e1, e2, ...) or PriorityQueue.empty()"},
	{"Map", .Direct_Ctor, "Map(k1 -> v1, ...) or Map.empty()"},
	{"MutableMap", .Direct_Ctor, "MutableMap(k1 -> v1, ...) or MutableMap.empty()"},
	{"Set", .Direct_Ctor, "Set(e1, e2, ...) or Set.empty()"},
	{"MutableSet", .Direct_Ctor, "MutableSet(e1, e2, ...) or MutableSet.empty()"},
	{"Iterator", .Direct_Ctor, "Iterator(e1, e2, ...), Iterator.range(lo, hi), Iterator.iterate(seed, next), or seq.iterator"},
	{"View", .Direct_Ctor, "View(e1, e2, ...) or Iterator.range(lo, hi)"},
	{"Ordering", .Direct_Ctor, "Ordering(), Ordering((a, b) => a < b), Ordering.natural, or Ordering.by(keyFn)"},
	{"Bytes", .Direct_Ctor, "Bytes(b1, b2, ...), Bytes.alloc(size), Bytes.fromUtf8(str), or Bytes.fromHex(hex)"},
	{"StringBuilder", .Direct_Ctor, "StringBuilder(), StringBuilder(initStr), or StringBuilder.new(capacity)"},
	{"Regex", .Direct_Ctor, "Regex(pattern, flags = \"\") or Regex.compile(pattern, flags = \"\")"},
	{"ULong", .Direct_Ctor, "ULong(n), unsigned literal 42uL, or ULong.parse(str, radix = 10)"},
	{"Duration", .Direct_Ctor, "Duration(nanos = 0), Duration.ofMillis(ms), Duration.ofSeconds(s), or Duration.parse(\"2h30m\")"},
	{"DateTime", .Direct_Ctor, "DateTime(year, month, day, ...), DateTime.fromUnixMillis(ms), or DateTime.parseIso8601(str)"},
	{"Json", .Direct_Ctor, "Json(value), Json.parse(text), or variants Json.Null / Json.Bool / Json.Num / Json.Str / Json.Arr / Json.Obj"},
	{"Task", .Direct_Ctor, "Task(() => expr) or Task.spawn(() => expr)"},
	{"Future", .Direct_Ctor, "Future(() => expr), Future.spawn(() => expr), or Future.resolved(value)"},
	{"Channel", .Direct_Ctor, "Channel() (unbounded), Channel(capacity) (bounded), or Channel.rendezvous()"},
	{"Mutex", .Direct_Ctor, "Mutex()"},
	{"AtomicInt", .Direct_Ctor, "AtomicInt(initial = 0)"},
	{"File", .Direct_Ctor, "File(path, mode = \"r\"), File.open(path, mode = \"r\"), Fs.open(path, mode = \"r\"), or Fs.withFile(path, mode, fn)"},
	{"CliSpec", .Direct_Ctor, "CliSpec(name, description = \"\") or Cli.spec(name, description = \"\")"},
	{"CPtr", .Direct_Ctor, "CPtr(address = 0), CPtr.nullPtr, CPtr.fromAddress(addr), Ffi.alloc(size), or Ffi.withBuffer(size, fn)"},
	{"HttpResponse", .Direct_Ctor, "HttpResponse(status = 200, body = \"\", headers = Map.empty), HttpResponse.ok(body), HttpResponse.json(val), or Http.get(url)"},
	{"TarEntry", .Direct_Ctor, "TarEntry(path, data, mode = 0o644), TarEntry.file(path, data), TarEntry.dir(path), or Tar.read(bytes)"},
	{"ZipEntry", .Direct_Ctor, "ZipEntry(path, data, mode = 0o644), ZipEntry.file(path, data), ZipEntry.dir(path), or Zip.read(bytes)"},

	// Algebraic data types constructed via variants
	{"Option", .Enum_Variants, "Some(value) or None"},
	{"Result", .Enum_Variants, "Ok(value) or Err(error)"},
	{"SeekFrom", .Enum_Variants, "SeekFrom.Start(pos), SeekFrom.Current(delta), or SeekFrom.End(delta)"},
	{"IoError", .Enum_Variants, "IoError.NotFound(msg), IoError.PermissionDenied(msg), IoError.InvalidInput(msg), ..."},
	{"NetError", .Enum_Variants, "NetError.ConnectionRefused(msg), NetError.TimedOut(msg), NetError.InvalidUrl(msg), ..."},

	// Handle & operation-result types created via factory/operation methods
	{"FileStat", .Factory_Method, "Fs.stat(path)"},
	{"DirEntry", .Factory_Method, "Fs.listDir(path)"},
	{"ProcessResult", .Factory_Method, "Process.run(cmd), Process.shell(cmd), or child.communicate(...)"},
	{"ChildProcess", .Factory_Method, "Process.spawn(cmd)"},
	{"RegexMatch", .Factory_Method, "regex.findFirst(text) or regex.findAll(text)"},
	{"ParsedUrl", .Factory_Method, "Url.parse(url)"},
	{"ParsedArgs", .Factory_Method, "Cli.parse(args), Cli.parseSys(), or spec.parse(args)"},
	{"TcpStream", .Factory_Method, "Net.connect(host, port), Net.connectTls(host, port), or listener.accept()"},
	{"TcpListener", .Factory_Method, "Net.listen(addr)"},
	{"UdpSocket", .Factory_Method, "Net.bindUdp(addr)"},
	{"UnixStream", .Factory_Method, "Net.connectUnix(path) or unixListener.accept()"},
	{"UnixListener", .Factory_Method, "Net.listenUnix(path)"},
	{"HttpRequest", .Factory_Method, "passed to handler callback in Http.serve(addr, fn), Http.serveOnce(addr, fn), or Http.serveAsync(addr, fn)"},
	{"HttpServer", .Factory_Method, "Http.serveAsync(addr, handler)"},
	{"DynLib", .Factory_Method, "Ffi.open(path), Ffi.libc(), or Ffi.libm()"},
	{"FfiFn", .Factory_Method, "lib.bind(symbolName, paramTypes, returnType) on a DynLib"},

	// Primitive / literal scalar types
	{"String", .Literal_Or_Primitive, "string literals (\"hello\"), interpolated s\"...\", or value.toString"},
	{"Int", .Literal_Or_Primitive, "integer literals (42, 0xFF) or str.toIntOpt"},
	{"Double", .Literal_Or_Primitive, "floating-point literals (3.14, 1e-6) or str.toDoubleOpt"},
	{"Char", .Literal_Or_Primitive, "character literals ('a', '\\n') or str.charAt(i)"},
	{"Boolean", .Literal_Or_Primitive, "boolean literals (true, false)"},

	// Non-callable module singleton objects
	{"Fs", .Module_Singleton, "Fs.open(path), Fs.readString(path), Fs.writeString(path, text), Fs.stat(path), ..."},
	{"Path", .Module_Singleton, "Path.join(a, b), Path.normalize(p), Path.base(p), Path.dir(p), ..."},
	{"Math", .Module_Singleton, "Math.sqrt(x), Math.sin(x), Math.PI, Math.clamp(x, lo, hi), ..."},
	{"Sys", .Module_Singleton, "Sys.args(), Sys.env(name), Sys.cwd(), Sys.os(), ..."},
	{"Process", .Module_Singleton, "Process.run(cmd), Process.shell(cmd), or Process.spawn(cmd)"},
	{"Time", .Module_Singleton, "Time.unixMillis(), Time.monoNanos(), Time.nowUtc(), Time.sleep(ms), or Time.measure(fn)"},
	{"Crypto", .Module_Singleton, "Crypto.sha256(data), Crypto.blake3(data), Crypto.uuidV4(), Crypto.uuidV7(), or Crypto.encrypt(key, data)"},
	{"Gzip", .Module_Singleton, "Gzip.compress(data), Gzip.decompress(bytes), Gzip.decompressString(bytes), or Gzip.readFile(path)"},
	{"Zlib", .Module_Singleton, "Zlib.compress(data), Zlib.decompress(bytes), or Zlib.decompressString(bytes)"},
	{"Deflate", .Module_Singleton, "Deflate.compress(data), Deflate.decompress(bytes), or Deflate.decompressString(bytes)"},
	{"Tar", .Module_Singleton, "Tar.create(entries), Tar.createGz(entries), Tar.read(bytes), Tar.extract(path, dir), or Tar.packDir(dir)"},
	{"Zip", .Module_Singleton, "Zip.create(entries), Zip.read(bytes), Zip.list(path), Zip.extract(path, dir), or Zip.packDir(dir)"},
	{"Base64", .Module_Singleton, "Base64.encode(data) or Base64.decode(b64)"},
	{"Url", .Module_Singleton, "Url.parse(url), Url.encode(str), or Url.decode(str)"},
	{"Csv", .Module_Singleton, "Csv.parse(text), Csv.parseWithHeaders(text), or Csv.format(rows)"},
	{"Toml", .Module_Singleton, "Toml.parse(text), Toml.parseMap(text), or Toml.stringify(value)"},
	{"Cli", .Module_Singleton, "Cli.spec(name, desc), Cli.parse(args), or Cli.parseSys()"},
	{"Args", .Module_Singleton, "Args.spec(name, desc), Args.parse(args), or Args.parseSys()"},
	{"Net", .Module_Singleton, "Net.connect(host, port), Net.connectTls(host, port), Net.listen(addr), or Net.bindUdp(addr)"},
	{"Http", .Module_Singleton, "Http.get(url), Http.post(url, body), Http.postJson(url, json), or Http.request(...)"},
	{"Poll", .Module_Singleton, "Poll.readable(handles, timeoutMs) or Poll.writable(handles, timeoutMs)"},
	{"Signal", .Module_Singleton, "Signal.trap(sig), Signal.on(sig, fn), Signal.poll(), or Signal.wait(timeoutMs)"},
	{"Ffi", .Module_Singleton, "Ffi.open(path), Ffi.libc(), Ffi.libm(), Ffi.alloc(size), or Ffi.withBuffer(size, fn)"},
	{"StdIn", .Module_Singleton, "StdIn.readLine(), StdIn.readLineOpt(), StdIn.readInt(), or StdIn.fromString(text)"},
	{"StdOut", .Module_Singleton, "StdOut.println(text), StdOut.print(text), or StdOut.printf(fmt, ...)"},
	{"StdErr", .Module_Singleton, "StdErr.println(text), StdErr.print(text), or StdErr.printf(fmt, ...)"},
	{"Console", .Module_Singleton, "Console.readLine(prompt), Console.println(text), or Console.styled(style, text)"},
	{"Assert", .Module_Singleton, "Assert.assertEq(a, b), Assert.assertTrue(cond), Assert.assertOk(res), ..."},
}

lookup_stdlib_type_creation :: proc(name: string) -> (StdTypeCreationInfo, bool) {
	for info in STDLIB_TYPE_CREATION_TABLE {
		if info.name == name {
			return info, true
		}
	}
	return {}, false
}

is_builtin_stdlib_symbol_or_type :: proc(name: string) -> bool {
	if _, ok := lookup_stdlib_module_doc(name); ok do return true
	if _, ok := lookup_stdlib_type_doc(name); ok do return true
	if _, ok := lookup_prelude_function(name); ok do return true
	switch name {
	case "Seq", "Long", "Float", "Short", "Byte", "UInt", "Unit", "Any", "Nothing":
		return true
	}
	return false
}

// Checks whether `sym` is a type, companion object, or constructor exported by `ov`.
// Returns the canonical built-in symbol name (e.g. `"Iterator"` for `"View"`, or `sym` itself).
is_stdlib_import_exported_symbol :: proc(ov: StdImportOverview, sym: string) -> (canon_sym: string, ok: bool) {
	for it in ov.items {
		if it.name == sym {
			return sym, true
		}
	}
	switch ov.name {
	case "std.collections":
		if sym == "MutableSet" || sym == "View" || sym == "Seq" {
			return sym, true
		}
	case "std.fs":
		if sym == "Path" || sym == "IoError" {
			return sym, true
		}
	case "std.process":
		if sym == "IoError" {
			return sym, true
		}
	case "std.encoding":
		if sym == "Json" || sym == "Csv" || sym == "Toml" {
			return sym, true
		}
	case "std.cli":
		if sym == "Args" {
			return "Args", true
		}
	case "std.result":
		if sym == "Some" || sym == "None" || sym == "Ok" || sym == "Err" || sym == "Boolean" {
			return sym, true
		}
	case "std.math":
		if sym == "Int" || sym == "Long" || sym == "Double" || sym == "Float" {
			return sym, true
		}
	case "std.io":
		if sym == "Poll" {
			return "Poll", true
		}
	case "std.os":
		if sym == "Signal" {
			return "Signal", true
		}
	case "std.concurrent":
		if sym == "Mutex" || sym == "AtomicInt" {
			return sym, true
		}
	case "std.compress":
		if sym == "Tar" || sym == "TarEntry" || sym == "Zip" || sym == "ZipEntry" {
			return sym, true
		}
	case "std.archive":
		if sym == "Gzip" || sym == "Zlib" || sym == "Deflate" {
			return sym, true
		}
	}
	return "", false
}

lookup_stdlib_default_alias_module :: proc(alias_name: string) -> (mod_name: string, import_path: string, ok: bool) {
	for ov in STDLIB_IMPORT_OVERVIEWS {
		if ov.default_alias != "" && ov.default_alias == alias_name && ov.wildcard_owner != "" {
			return ov.wildcard_owner, ov.name, true
		}
	}
	if alias_name == "sys" {
		return "Sys", "std.os", true
	}
	return "", "", false
}

// ============================================================================
// StOck Language Construct & Keyword Reference (for `stock docs` & REPL `:doc`)
// ============================================================================

StdLanguageConstructDoc :: struct {
	topic:    string,   // primary lookup key, e.g. "match"
	aliases:  []string, // alternate lookup keys, e.g. {"case"}
	headline: string,   // header line, e.g. "keyword match — Pattern Matching Expression"
	summary:  string,   // concise explanation
	syntax:   string,   // multi-line syntax & example snippet
}

LANG_ALIASES_VAL       := [?]string{"let"}
LANG_ALIASES_VAR       := [?]string{"mutable"}
LANG_ALIASES_DEF       := [?]string{"fn", "func", "function"}
LANG_ALIASES_MAIN      := [?]string{"main"}
LANG_ALIASES_TEST      := [?]string{}
LANG_ALIASES_TAILREC   := [?]string{"tailrec", "tco"}
LANG_ALIASES_SEALED    := [?]string{"sealed trait", "exhaustive"}
LANG_ALIASES_VARARGS   := [?]string{"vararg", "spread"}
LANG_ALIASES_IF        := [?]string{"then", "else", "if else"}
LANG_ALIASES_MATCH     := [?]string{"case", "pattern", "unapply"}
LANG_ALIASES_FOR       := [?]string{"yield", "for yield", "to", "until", "by", "comprehension"}
LANG_ALIASES_WHILE     := [?]string{"do", "break", "continue", "loop"}
LANG_ALIASES_CLASS     := [?]string{"this", "new"}
LANG_ALIASES_CASE_CLS  := [?]string{"case_class", "caseclass", "copy"}
LANG_ALIASES_TRAIT     := [?]string{"extends", "with", "override", "mixin"}
LANG_ALIASES_ENUM      := [?]string{"adt"}
LANG_ALIASES_OBJECT    := [?]string{"companion", "singleton"}
LANG_ALIASES_PRIVATE   := [?]string{"visibility"}
LANG_ALIASES_EXTENSION := [?]string{"infix"}
LANG_ALIASES_TYPE      := [?]string{"type alias", "bounds", "<:"}
LANG_ALIASES_IMPORT    := [?]string{"using", "using import", "package"}
LANG_ALIASES_DEFER     := [?]string{}
LANG_ALIASES_COMPTIME  := [?]string{}
LANG_ALIASES_TRY       := [?]string{"try", "error propagation"}
LANG_ALIASES_LAMBDA    := [?]string{"lambda", "closure", "_"}
LANG_ALIASES_PIPE      := [?]string{"pipe", "->", "++", "**", "::", "operators"}
LANG_ALIASES_INTERP    := [?]string{"s\"", "interpolation", "raw string"}
LANG_ALIASES_TUPLE     := [?]string{"tuples", "destructuring"}
LANG_ALIASES_ASCRIBE   := [?]string{"ascription", "type ascription"}
LANG_ALIASES_KEYWORDS  := [?]string{"reserved", "end", "elif", "null", "final", "abstract", "implicit", "given", "lazy", "throw", "catch", "finally", "backticks"}

LANGUAGE_CONSTRUCT_DOCS := [?]StdLanguageConstructDoc{
	{
		"val", LANG_ALIASES_VAL[:],
		"keyword val — Immutable Value Binding",
		"Binds an immutable local or top-level value (with optional static type annotation or tuple/case-class destructuring).",
		"val x = 42\nval name: String = \"Ada\"\nval (host, port) = (\"127.0.0.1\", 8080)",
	},
	{
		"var", LANG_ALIASES_VAR[:],
		"keyword var — Mutable Variable Binding",
		"Declares a reassignable variable or mutable class/object field supporting `=`, `+=`, `-=`, `*=`, `/=`, and bitwise compound assignments.",
		"var total = 0\ntotal += 10",
	},
	{
		"def", LANG_ALIASES_DEF[:],
		"keyword def — Function & Method Declaration",
		"Declares a top-level, member, or nested local function supporting type parameters, type bounds (`[T <: Comparable]`), default arguments, named arguments, variadic parameters (`args: T*`), and automatic self-tail-call optimization.",
		"def clamp[T <: Comparable](x: T, lo: T, hi: T): T =\n\tif x < lo then lo else if x > hi then hi else x\n\ndef sumAll(nums: Int*): Int = nums.foldLeft(0)(_ + _)",
	},
	{
		"@main", LANG_ALIASES_MAIN[:],
		"annotation @main — Program Entrypoint",
		"Marks the top-level entrypoint function invoked when running a `.st` file, `stock.toml` package, `.star` archive, or bundled native executable. Accepts optional `args: List[String]`.",
		"@main def run(args: List[String]): Unit =\n\tprintln(s\"Received ${args.length} CLI arg(s): $args\")",
	},
	{
		"@test", LANG_ALIASES_TEST[:],
		"annotation @test — Unit Test Case",
		"Registers a test discovered and executed by `stock test` (supports optional display label and built-in `assertEq`, `assertOk`, `assertSome`, `fail`, etc. assertions).",
		"@test(\"addition commutes\")\ndef testAdd(): Unit =\n\tassertEq(2 + 3, 3 + 2)",
	},
	{
		"@tailrec", LANG_ALIASES_TAILREC[:],
		"annotation @tailrec — Verified Self-Tail-Call Optimization",
		"Verifies at compile time that a `def` function or method is self-recursive and that every recursive call appears in strict tail position, guaranteeing constant-stack loop execution.",
		"@tailrec\ndef gcd(a: Int, b: Int): Int =\n\tif b == 0 then a else gcd(b, a % b)",
	},
	{
		"varargs", LANG_ALIASES_VARARGS[:],
		"syntax T* / xs* — Variadic Parameters & Sequence Spread",
		"Declares a trailing variadic parameter (`items: T*`, bound inside the body as `List[T]`) and unpacks any sequence collection into a variadic call or collection constructor via `xs*`.",
		"def joinNonEmpty(sep: String, parts: String*): String =\n\tparts.filter(_.nonEmpty).mkString(sep)\n\nval base = List(\"a\", \"b\")\nval all = joinNonEmpty(\"-\", \"start\", base*, \"end\")",
	},
	{
		"if", LANG_ALIASES_IF[:],
		"keyword if / then / else — Conditional Expression",
		"Value-producing conditional expression (`if <cond> then <expr> else <expr>`, or multi-line indented branches; `if` without `else` evaluates to `Unit`).",
		"val label = if score >= 90 then \"A\" else if score >= 80 then \"B\" else \"C\"",
	},
	{
		"match", LANG_ALIASES_MATCH[:],
		"keyword match / case — Algebraic & Structural Pattern Matching",
		"Postfix `expr match` expression supporting compile-time exhaustiveness checking across `enum`, `sealed trait`, `Option`, `Result`, `Boolean`, and nested tuple/`case class` patterns, plus list patterns (`h :: tail`), `|` alternatives, `if` guards, runtime `: Type` tests, and custom `unapply` extractors.",
		"res match\n\tcase Ok(value) if value > 0 => s\"positive: $value\"\n\tcase Ok(_) | Err(IoError.NotFound(_)) => \"fallback\"\n\tcase Err(e) => s\"failed: ${e.message}\"",
	},
	{
		"for", LANG_ALIASES_FOR[:],
		"keyword for / yield — Loops, Ranges & Monadic Comprehensions",
		"Iterates over collections, ranges (`1 to n`, `0 until n by 2`), `Iterator`s, `Option`, or `Result`. Use `do` for imperative loops or `yield` to build a new `List`, `Iterator`, `Option`, or `Result` with multiple generators, inline `val` bindings, and `if` guards.",
		"for i <- 1 to 5 do\n\tprintln(i)\n\nval pairs =\n\tfor\n\t\tx <- 1 to 3\n\t\ty <- 1 to 3\n\t\tif x != y\n\tyield (x, y)",
	},
	{
		"while", LANG_ALIASES_WHILE[:],
		"keyword while / do / break / continue — Imperative Loop",
		"Repeats an indented or single-line body while condition holds; supports `break` and `continue` (properly unwinding active `defer` blocks).",
		"var n = 1\nwhile n < 64 do\n\tn *= 2",
	},
	{
		"class", LANG_ALIASES_CLASS[:],
		"keyword class — Object-Oriented Class Declaration",
		"Declares a reference class with primary constructor parameters (`val`/`var` or constructor-scoped), private/public fields, methods, auxiliary `def this(...)` constructors, `apply`/`update` indexing sugar, and `extends Trait with ...` mixins.",
		"class Counter(initial: Int = 0):\n\tprivate var count: Int = initial\n\tdef this() = this(0)\n\tdef inc(step: Int = 1): Int =\n\t\tcount += step\n\t\tcount",
	},
	{
		"case class", LANG_ALIASES_CASE_CLS[:],
		"keyword case class — Immutable Structural Record",
		"Declares an immutable value record with public fields, structural `==` equality, structural `Map`/`Set` hashing, `toString`, `.copy(field = newVal)`, and pattern-match destructuring.",
		"case class Point(x: Int, y: Int):\n\tdef moved(dx: Int, dy: Int): Point = this.copy(x = x + dx, y = y + dy)\n\nval p1 = Point(3, 4)\nval p2 = p1.copy(y = 10)",
	},
	{
		"trait", LANG_ALIASES_TRAIT[:],
		"keyword trait / extends / with — Polymorphic Mixin Interface",
		"Declares a generic or concrete interface supporting abstract methods, default method implementations, and inherited fields; mixed into `class`, `case class`, `enum`, or `object` via `extends T1 with T2`.",
		"trait Printable:\n\tdef render: String\n\tdef printOut(): Unit = println(render)\n\ncase class Tag(name: String) extends Printable:\n\tdef render: String = s\"<$name>\"",
	},
	{
		"sealed", LANG_ALIASES_SEALED[:],
		"keyword sealed trait — Closed Exhaustive Trait Hierarchy",
		"Restricts all direct subtypes (`case class`, `class`, `case object`, `object`, `enum`, or sub-`sealed trait`) to the same source file and enables compile-time `match` exhaustiveness checking over the entire hierarchy.",
		"sealed trait Expr\ncase class Num(n: Int) extends Expr\ncase class Add(l: Expr, r: Expr) extends Expr\ncase object Zero extends Expr\n\ndef eval(e: Expr): Int = e match\n\tcase Num(n)    => n\n\tcase Add(l, r) => eval(l) + eval(r)\n\tcase Zero      => 0",
	},
	{
		"enum", LANG_ALIASES_ENUM[:],
		"keyword enum — Algebraic Data Type (ADT)",
		"Declares a closed sum type with unit cases, parameterized payload cases, generic type parameters, trait mixins, and methods directly on the enum (checked for exhaustiveness in `match`).",
		"enum Expr[T]:\n\tcase Lit(value: T)\n\tcase Add(left: Expr[T], right: Expr[T])",
	},
	{
		"object", LANG_ALIASES_OBJECT[:],
		"keyword object — Singleton & Companion Object",
		"Declares a lazily initialized singleton module/value. When sharing a name with a `class`, `case class`, or `enum` in the same package, acts as its companion object (sharing `private` member access and `apply`/`unapply` hooks).",
		"object IdGen:\n\tprivate var nextId = 0\n\tdef next(): Int =\n\t\tnextId += 1\n\t\tnextId",
	},
	{
		"private", LANG_ALIASES_PRIVATE[:],
		"keyword private — Package & Companion Encapsulation",
		"Restricts top-level declarations to the declaring `package`, and restricts class/object/enum fields or methods to the declaring type and its same-package companion.",
		"private val secretKey = \"dev-only\"\n\nclass Box(initToken: String):\n\tprivate val token: String = initToken",
	},
	{
		"extension", LANG_ALIASES_EXTENSION[:],
		"keyword extension — Type Extension & Custom Infix Methods",
		"Adds new dot-callable and infix methods to built-in or user types (including generic receivers `[T](xs: List[T])`) without modifying their original declaration.",
		"extension (s: String):\n\tdef words: List[String] = s.trim.split(\" \").filter(_.nonEmpty)",
	},
	{
		"type", LANG_ALIASES_TYPE[:],
		"keyword type — Parameterized Type Alias & Type Bounds",
		"Defines a zero-cost type alias (optionally generic). Type parameters on functions and types also support upper bounds (`[T <: Comparable]`, `[T <: Numeric]`, `[T <: MyTrait]`).",
		"type Headers = Map[String, String]\ntype Outcome[T] = Result[T, IoError]",
	},
	{
		"import", LANG_ALIASES_IMPORT[:],
		"keyword import / using / package — Packages & Module Imports",
		"Imports local multi-file `package` directories or precompiled `.star` archives (`stock.toml` / `-L`), supporting aliases, selective `{A, B as C}` imports, and `.*` / `using import` wildcards. All standard library types, modules, and assertions are built-in at the top level without imports (`import std.<module>.*` / `import std.<module>` remain supported for optional wildcard members or aliases).",
		"package myapp\n\nimport geometry.*\nimport geometry.{Point, Circle as RoundShape}\nimport geom \"./geometry\"",
	},
	{
		"defer", LANG_ALIASES_DEFER[:],
		"keyword defer — Scope-Exit Cleanup (LIFO)",
		"Schedules an expression or block to run in last-in-first-out (LIFO) order when the enclosing lexical block exits — including normal return, `?` error propagation, `break`, and `continue`.",
		"def readHeader(path: String): Result[Option[String], IoError] =\n\tval fh = File(path)?\n\tdefer fh.close()\n\tfh.readLine()",
	},
	{
		"comptime", LANG_ALIASES_COMPTIME[:],
		"keyword comptime — Compile-Time Evaluation",
		"Evaluates pure expressions during compilation in a sandboxed VM (rejecting runtime I/O or host mutation) and embeds the resulting primitives, collections, structs, regexes, or `DateTime`s directly into the `.star` constant pool.",
		"val lookupTable: Map[String, Int] = comptime:\n\t(1 to 8).map(n => s\"k$n\" -> (n * n)).toMap",
	},
	{
		"?", LANG_ALIASES_TRY[:],
		"operator ? — Postfix Option / Result Early-Return Propagation",
		"Unwraps `Ok(v)` -> `v` or `Some(v)` -> `v`. On `Err(e)` or `None`, unwinds active `defer` blocks in LIFO order and immediately returns `Err(e)` / `None` from the nearest enclosing callable (`def` or `=>` lambda — inside `xs.map(x => parse(x)?)`, `?` returns from the lambda itself, not the outer `def`; use a `for` loop to return early from the outer `def`).",
		"def copyUpper(src: String, dst: String): Result[Unit, IoError] =\n\tval text = Fs.readString(src)?\n\tFs.writeString(dst, text.toUpper())?\n\tOk(())",
	},
	{
		"=>", LANG_ALIASES_LAMBDA[:],
		"syntax => / _ — Lambdas, Closures & Placeholder Shorthand",
		"Creates first-class lexical closures capturing enclosing variables, with optional parameter types `(a: Int, b: Int) => a + b`, tuple destructuring, or `_` placeholder shorthand (`_ * 2`, `_ + _`). Note: `?` inside a lambda returns early from that lambda, not an enclosing `def`.",
		"val evens = List(1, 2, 3, 4).filter(_ % 2 == 0).map(n => n * 10)",
	},
	{
		"|>", LANG_ALIASES_PIPE[:],
		"operators |> / -> / ++ / :: / ** — Pipeline & Collection Operators",
		"`x |> f` pipes `x` into `f(x)`; `k -> v` builds a 2-tuple `(k, v)` for `Map` entries; `xs ++ ys` concatenates sequences/iterators; `h :: tail` prepends/destructures a `List`; `a ** b` computes exponentiation.",
		"val out = \"  hello stock  \" |> (_.trim) |> (_.toUpper)\nval m = Map(\"host\" -> \"localhost\", \"env\" -> \"prod\")",
	},
	{
		"s\"...\"", LANG_ALIASES_INTERP[:],
		"syntax s\"...\" / \"\"\"...\"\"\" — String Interpolation & Raw Multi-Line Strings",
		"Prefix `s\"...\"` or `s\"\"\"...\"\"\"` splices `$ident` and `${expr}` values directly into UTF-8 strings; unprefixed `\"\"\"...\"\"\"` preserves raw multi-line text without backslash escaping.",
		"val msg = s\"User $name has ${items.length} item(s)\"",
	},
	{
		"tuple", LANG_ALIASES_TUPLE[:],
		"syntax (a, b, ...) — Tuples, Field Access (._1, ._2) & Destructuring",
		"Fixed-arity heterogeneous product values supporting structural equality, `._1` / `._2` / ... 1-based field projection, `val (a, b) = pair` destructuring, and `match` patterns.",
		"val pair: (String, Int) = (\"port\", 8080)\nval name = pair._1\nval (k, v) = pair",
	},
	{
		"(expr: T)", LANG_ALIASES_ASCRIBE[:],
		"syntax (expr: Type) — Parenthesized Type Ascription",
		"Checks at compile time that `expr` conforms to `Type` and gives the parenthesized expression static type `Type` (useful for guiding polymorphic arguments like `(Nil: List[Int])`, `(None: Option[String])`, or widening `(x: Any)`).",
		"val items = process((Nil: List[String]))\nval anyVal = (\"hello\": Any)",
	},
	{
		"keywords", LANG_ALIASES_KEYWORDS[:],
		"reference keywords — Reserved Lexer Keywords & Backtick Identifiers",
		"All 39 lexer keywords reserved by StOck (cannot be used as unquoted variable or field names, including Scala 3-style optional block-terminator `end`; wrap in backticks like `` `end` `` or `` `type` `` when needed for external field names).",
		"// Declarations & types (19): package, import, using, comptime, class, object, enum,\n//   sealed, trait, extends, with, override, type, def, val, var, let, private, extension\n// Control flow & literals (20): if, then, else, elif, match, case, while, do, for,\n//   yield, return, break, continue, defer, end, new, true, false, Nil, null\nval `end` = 100",
	},
}

lookup_language_construct_doc :: proc(raw_query: string) -> (StdLanguageConstructDoc, bool) {
	q := strings.trim_space(raw_query)
	if len(q) == 0 do return {}, false
	// Normalize multiple internal spaces/tabs (e.g. `case   class` -> `case class`)
	norm_b := strings.builder_make(context.temp_allocator)
	prev_space := false
	for i := 0; i < len(q); i += 1 {
		ch := q[i]
		if ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' {
			if !prev_space {
				strings.write_byte(&norm_b, ' ')
				prev_space = true
			}
		} else {
			if ch >= 'A' && ch <= 'Z' {
				ch = ch + ('a' - 'A')
			}
			strings.write_byte(&norm_b, ch)
			prev_space = false
		}
	}
	lower := strings.to_string(norm_b)
	for entry in LANGUAGE_CONSTRUCT_DOCS {
		if entry.topic == lower {
			return entry, true
		}
		for al in entry.aliases {
			if al == lower {
				return entry, true
			}
		}
	}
	return {}, false
}

// ============================================================================
// Serialized JSON Dump of Active Compiler Language & Stdlib Internals
// (`stock docs --json` — safe to paste directly into `<script type="application/json">`)
// ============================================================================

@(private = "file")
write_json_escaped_str :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		switch ch {
		case '"':
			strings.write_string(b, "\\\"")
		case '\\':
			strings.write_string(b, "\\\\")
		case '\b':
			strings.write_string(b, "\\b")
		case '\f':
			strings.write_string(b, "\\f")
		case '\n':
			strings.write_string(b, "\\n")
		case '\r':
			strings.write_string(b, "\\r")
		case '\t':
			strings.write_string(b, "\\t")
		case '/':
			// Escape `</` as `<\/` so raw JSON can be pasted directly inside `<script type="application/json">`
			if i > 0 && s[i - 1] == '<' {
				strings.write_string(b, "\\/")
			} else {
				strings.write_byte(b, '/')
			}
		case:
			if ch < 0x20 {
				fmt.sbprintf(b, "\\u%04x", int(ch))
			} else {
				strings.write_byte(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
creation_kind_json_slug :: proc(k: StdTypeCreationKind) -> string {
	switch k {
	case .Direct_Ctor:          return "direct_ctor"
	case .Enum_Variants:        return "enum_variants"
	case .Factory_Method:       return "factory_method"
	case .Literal_Or_Primitive: return "literal_or_primitive"
	case .Module_Singleton:     return "module_singleton"
	}
	return "unknown"
}

@(private = "file")
write_json_creation_field :: proc(b: ^strings.Builder, sym_name: string, indent: string) {
	strings.write_string(b, indent)
	strings.write_string(b, "\"creation\": ")
	if cinfo, ok := lookup_stdlib_type_creation(sym_name); ok {
		strings.write_string(b, "{\n")
		strings.write_string(b, indent)
		strings.write_string(b, "  \"kind\": ")
		write_json_escaped_str(b, creation_kind_json_slug(cinfo.kind))
		strings.write_string(b, ",\n")
		strings.write_string(b, indent)
		strings.write_string(b, "  \"how_to_create\": ")
		write_json_escaped_str(b, cinfo.how_to_create)
		strings.write_string(b, "\n")
		strings.write_string(b, indent)
		strings.write_byte(b, '}')
	} else {
		strings.write_string(b, "null")
	}
}

@(private = "file")
write_json_member_array :: proc(b: ^strings.Builder, members: []StdMemberInfo, indent: string) {
	if len(members) == 0 {
		strings.write_string(b, "[]")
		return
	}
	strings.write_string(b, "[\n")
	for m, idx in members {
		if idx > 0 {
			strings.write_string(b, ",\n")
		}
		strings.write_string(b, indent)
		strings.write_string(b, "  {\n")
		strings.write_string(b, indent)
		strings.write_string(b, "    \"name\": ")
		write_json_escaped_str(b, m.name)
		strings.write_string(b, ",\n")
		strings.write_string(b, indent)
		strings.write_string(b, "    \"is_method\": ")
		strings.write_string(b, "true" if m.is_method else "false")
		strings.write_string(b, ",\n")
		strings.write_string(b, indent)
		strings.write_string(b, "    \"params\": ")
		write_json_escaped_str(b, m.params)
		strings.write_string(b, ",\n")
		strings.write_string(b, indent)
		strings.write_string(b, "    \"return_type\": ")
		write_json_escaped_str(b, m.ret_type)
		strings.write_string(b, ",\n")
		strings.write_string(b, indent)
		strings.write_string(b, "    \"signature\": ")
		write_json_escaped_str(b, m.signature)
		strings.write_string(b, ",\n")
		strings.write_string(b, indent)
		strings.write_string(b, "    \"doc\": ")
		write_json_escaped_str(b, m.doc)
		strings.write_string(b, "\n")
		strings.write_string(b, indent)
		strings.write_string(b, "  }")
	}
	strings.write_byte(b, '\n')
	strings.write_string(b, indent)
	strings.write_byte(b, ']')
}

@(private = "file")
StdJsonSymbolRecord :: struct {
	name:        string,
	import_path: string,
	signature:   string,
	doc:         string,
}

format_compiler_docs_json :: proc(alloc: mem.Allocator) -> string {
	b := strings.builder_make(0, 131072, alloc)
	strings.write_string(&b, "{\n")

	// 1. Version
	strings.write_string(&b, "  \"version\": ")
	write_json_escaped_str(&b, utils.STOCK_VERSION)
	strings.write_string(&b, ",\n")

	// 2. Active Lexer Keywords & Operators (introspected directly from `tokens.TokenKind`)
	keywords := tok.collect_active_keywords(context.temp_allocator)
	operators := tok.collect_active_operators(context.temp_allocator)
	strings.write_string(&b, "  \"lexer\": {\n")
	strings.write_string(&b, "    \"keywords\": [")
	for kw, idx in keywords {
		if idx > 0 do strings.write_string(&b, ", ")
		write_json_escaped_str(&b, kw)
	}
	strings.write_string(&b, "],\n")
	strings.write_string(&b, "    \"operators\": [")
	for op, idx in operators {
		if idx > 0 do strings.write_string(&b, ", ")
		write_json_escaped_str(&b, op)
	}
	strings.write_string(&b, "]\n")
	strings.write_string(&b, "  },\n")

	// 3. Language Constructs & Syntax Reference
	strings.write_string(&b, "  \"constructs\": [\n")
	for cd, idx in LANGUAGE_CONSTRUCT_DOCS {
		if idx > 0 do strings.write_string(&b, ",\n")
		strings.write_string(&b, "    {\n")
		strings.write_string(&b, "      \"topic\": ")
		write_json_escaped_str(&b, cd.topic)
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"aliases\": [")
		for al, aidx in cd.aliases {
			if aidx > 0 do strings.write_string(&b, ", ")
			write_json_escaped_str(&b, al)
		}
		strings.write_string(&b, "],\n")
		strings.write_string(&b, "      \"headline\": ")
		write_json_escaped_str(&b, cd.headline)
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"summary\": ")
		write_json_escaped_str(&b, cd.summary)
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"syntax\": ")
		write_json_escaped_str(&b, cd.syntax)
		strings.write_string(&b, "\n    }")
	}
	strings.write_string(&b, "\n  ],\n")

	// 4. Global Prelude Functions & Constructors
	strings.write_string(&b, "  \"prelude\": ")
	write_json_member_array(&b, PRELUDE_FUNCTIONS[:], "  ")
	strings.write_string(&b, ",\n")

	// 5. Built-in Primitive & Top/Bottom Types
	PrimitiveSpec :: struct {
		name:        string,
		import_path: string,
		signature:   string,
		doc:         string,
	}
	primitives := [?]PrimitiveSpec{
		{"Int", "std.math", "type Int", "Signed 64-bit integer primitive (alias: Long)."},
		{"Long", "std.math", "type Long", "Signed 64-bit integer primitive (alias for Int)."},
		{"ULong", "std.math", "type ULong / object ULong", "Unsigned 64-bit integer primitive (0uL..18446744073709551615uL) with unsigned arithmetic, radix formatting, and ULong companion methods."},
		{"Short", "std.math", "type Short", "Signed integer subtype compatible with Int."},
		{"Byte", "std.bytes", "type Byte", "8-bit integer value compatible with Int and Bytes."},
		{"UInt", "std.math", "type UInt", "Unsigned integer subtype compatible with Int."},
		{"Double", "std.math", "type Double", "64-bit IEEE-754 floating-point primitive (alias: Float)."},
		{"Float", "std.math", "type Float", "IEEE-754 floating-point primitive (alias for Double)."},
		{"Boolean", "std.result", "type Boolean", "Logical truth value: true or false."},
		{"Char", "std.text", "type Char", "Unicode scalar value (32-bit rune) supporting character classification and case conversion."},
		{"String", "std.text", "class String", "Immutable UTF-8 string supporting slicing, searching, case conversion, regex compilation, and safe numeric parsing."},
		{"Unit", "", "type Unit", "Singleton unit value () returned by side-effecting expressions and procedures."},
		{"Any", "", "type Any", "Top type satisfied by every StOck value."},
		{"Nothing", "", "type Nothing", "Bottom type inhabited by no normal value (return type of diverging expressions and empty Option/List)."},
	}
	strings.write_string(&b, "  \"primitives\": [\n")
	for p, idx in primitives {
		if idx > 0 do strings.write_string(&b, ",\n")
		strings.write_string(&b, "    {\n")
		strings.write_string(&b, "      \"name\": ")
		write_json_escaped_str(&b, p.name)
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"import_path\": ")
		write_json_escaped_str(&b, p.import_path)
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"signature\": ")
		write_json_escaped_str(&b, p.signature)
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"doc\": ")
		write_json_escaped_str(&b, p.doc)
		strings.write_string(&b, ",\n")
		write_json_creation_field(&b, p.name, "      ")
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"module_members\": ")
		write_json_member_array(&b, get_stdlib_module_members(p.name), "      ")
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"instance_members\": ")
		write_json_member_array(&b, get_stdlib_instance_members(p.name), "      ")
		strings.write_string(&b, "\n    }")
	}
	strings.write_string(&b, "\n  ],\n")

	// 6. Standard Library `std.*` Import Modules
	strings.write_string(&b, "  \"imports\": [\n")
	for ov, idx in STDLIB_IMPORT_OVERVIEWS {
		if idx > 0 do strings.write_string(&b, ",\n")
		strings.write_string(&b, "    {\n")
		strings.write_string(&b, "      \"name\": ")
		write_json_escaped_str(&b, ov.name)
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"slash_path\": ")
		write_json_escaped_str(&b, ov.slash_path)
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"description\": ")
		write_json_escaped_str(&b, ov.description)
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"default_alias\": ")
		write_json_escaped_str(&b, ov.default_alias)
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"wildcard_owner\": ")
		write_json_escaped_str(&b, ov.wildcard_owner)
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"items\": [\n")
		for it, iidx in ov.items {
			if iidx > 0 do strings.write_string(&b, ",\n")
			strings.write_string(&b, "        {\n")
			strings.write_string(&b, "          \"name\": ")
			write_json_escaped_str(&b, it.name)
			strings.write_string(&b, ",\n")
			strings.write_string(&b, "          \"decl_head\": ")
			write_json_escaped_str(&b, it.decl_head)
			strings.write_string(&b, ",\n")
			strings.write_string(&b, "          \"summary\": ")
			write_json_escaped_str(&b, it.summary)
			strings.write_string(&b, ",\n")
			strings.write_string(&b, "          \"module_owner\": ")
			write_json_escaped_str(&b, it.module_owner)
			strings.write_string(&b, ",\n")
			strings.write_string(&b, "          \"instance_type\": ")
			write_json_escaped_str(&b, it.instance_type)
			strings.write_string(&b, ",\n")
			write_json_creation_field(&b, it.name, "          ")
			strings.write_string(&b, "\n        }")
		}
		strings.write_string(&b, "\n      ]\n    }")
	}
	strings.write_string(&b, "\n  ],\n")

	// 7. Complete Deduplicated Symbol Directory (all built-in modules, classes, case classes, enums, and receiver types)
	symbols := make([dynamic]StdJsonSymbolRecord, 0, 80, context.temp_allocator)
	seen_syms := make(map[string]bool, allocator = context.temp_allocator)

	for ov in STDLIB_IMPORT_OVERVIEWS {
		for it in ov.items {
			if seen_syms[it.name] do continue
			seen_syms[it.name] = true
			doc_text := it.summary
			imp_path := ov.name
			if md, ok_m := lookup_stdlib_module_doc(it.name); ok_m {
				if len(md.doc) > 0 do doc_text = md.doc
				if len(md.import_path) > 0 do imp_path = md.import_path
			} else if td, ok_t := lookup_stdlib_type_doc(it.name); ok_t {
				if len(td.doc) > 0 do doc_text = td.doc
				if len(td.import_path) > 0 do imp_path = td.import_path
			}
			append(&symbols, StdJsonSymbolRecord{
				name        = it.name,
				import_path = imp_path,
				signature   = it.decl_head,
				doc         = doc_text,
			})
		}
	}
	for md in STDLIB_MODULE_DOCS {
		if seen_syms[md.name] do continue
		seen_syms[md.name] = true
		append(&symbols, StdJsonSymbolRecord{
			name        = md.name,
			import_path = md.import_path,
			signature   = md.signature,
			doc         = md.doc,
		})
	}
	for td in STDLIB_BUILTIN_TYPE_DOCS {
		if seen_syms[td.name] do continue
		seen_syms[td.name] = true
		append(&symbols, StdJsonSymbolRecord{
			name        = td.name,
			import_path = td.import_path,
			signature   = td.signature,
			doc         = td.doc,
		})
	}

	strings.write_string(&b, "  \"symbols\": [\n")
	for sym, idx in symbols {
		if idx > 0 do strings.write_string(&b, ",\n")
		strings.write_string(&b, "    {\n")
		strings.write_string(&b, "      \"name\": ")
		write_json_escaped_str(&b, sym.name)
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"import_path\": ")
		write_json_escaped_str(&b, sym.import_path)
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"signature\": ")
		write_json_escaped_str(&b, sym.signature)
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"doc\": ")
		write_json_escaped_str(&b, sym.doc)
		strings.write_string(&b, ",\n")
		write_json_creation_field(&b, sym.name, "      ")
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"module_members\": ")
		write_json_member_array(&b, get_stdlib_module_members(sym.name), "      ")
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"extra_instance_members\": ")
		write_json_member_array(&b, get_stdlib_extra_instance_members(sym.name), "      ")
		strings.write_string(&b, ",\n")
		strings.write_string(&b, "      \"instance_members\": ")
		write_json_member_array(&b, get_stdlib_instance_members(sym.name), "      ")
		strings.write_string(&b, "\n    }")
	}
	strings.write_string(&b, "\n  ]\n")

	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

is_known_stdlib_member :: proc(io_tag: string, name: string) -> bool {
	if name == "toString" {
		switch io_tag {
		case "IO#StdIn", "IO#StdOut", "IO#StdErr", "IO#Console",
		     "Math#Module", "Bytes#Module", "Map#Module", "MutableMap#Module",
		     "Set#Module", "MutableSet#Module", "ArrayBuffer#Module", "Deque#Module",
		     "PriorityQueue#Module", "Iterator#Module", "Ordering#Module",
		     "StringBuilder#Module", "Regex#Module", "Path#Module", "Fs#Module",
		     "File#Module", "SeekFrom#Module", "Sys#Module", "Process#Module",
		     "Time#Module", "DateTime#Module", "Duration#Module", "ULong#Module",
		     "Crypto#Module", "Gzip#Module", "Zlib#Module", "Deflate#Module",
		     "Tar#Module", "TarEntry#Module", "Zip#Module", "ZipEntry#Module",
		     "Base64#Module", "Url#Module", "Json#Module", "Csv#Module", "Toml#Module",
		     "Args#Module", "Cli#Module", "CliSpec#Module", "Net#Module", "Http#Module",
		     "HttpResponse#Module", "Task#Module", "Future#Module", "Channel#Module",
		     "Mutex#Module", "AtomicInt#Module", "Poll#Module", "Signal#Module",
		     "Ffi#Module", "CPtr#Module", "List#Module", "Array#Module",
		     "Assert#Module", "IoError#Module", "NetError#Module":
			return true
		}
	}
	switch io_tag {
	case "IO#StdIn":
		switch name {
		case "fromString", "readLine", "readLineOpt", "readAll", "readLines", "readN",
		     "readByte", "peek", "peekByte", "readChar", "readCharOpt", "peekCharOpt",
		     "skipWhitespace", "readWord", "readWordOpt", "readToken", "readTokenOpt",
		     "readInt", "readIntOpt", "readLong", "readLongOpt",
		     "readDouble", "readDoubleOpt", "readBoolean", "readBooleanOpt",
		     "nextInt", "nextIntOpt", "nextDouble", "nextDoubleOpt",
		     "hasNext", "hasNextLine", "hasNextWord", "hasNextToken", "eof", "isEOF", "isTty":
			return true
		}
	case "IO#StdOut", "IO#StdErr":
		switch name {
		case "buffer", "print", "println", "newline", "printf", "format",
		     "write", "writeChar", "writeByte", "writeBytes",
		     "printLines", "printRepeat", "printJoined",
		     "printStyled", "printlnStyled", "styled", "styledAuto",
		     "isTty", "colorsEnabled",
		     "flush", "clear", "clearLine", "clearScreen", "setBuffered",
		     "output", "size", "length", "bytesWritten", "isBuffered":
			return true
		}
	case "IO#Console":
		switch name {
		case "in", "out", "err", "print", "println", "printf", "flush",
		     "readLine", "readLineOpt", "readPassword", "readPasswordOpt",
		     "isTty", "isStdinTty", "isStderrTty", "colorsEnabled",
		     "termSize", "termSizeOpt",
		     "styled", "styledAuto", "printStyled", "printlnStyled",
		     "readInt", "readLong", "readDouble", "readBoolean", "readWord", "readAll", "readLines":
			return true
		}
	case "Math#Module":
		switch name {
		case "PI", "Pi", "E", "TAU", "Tau", "SQRT2", "Sqrt2", "LN2", "Ln2", "LN10", "Ln10",
		     "NaN", "PositiveInfinity", "Inf", "NegativeInfinity", "NegInf",
		     "MaxInt", "MinInt", "MaxLong", "MinLong", "MaxDouble", "MinPositiveDouble", "Epsilon",
		     "abs", "min", "max", "clamp", "signum", "sign",
		     "sqrt", "cbrt", "pow", "powOp", "powInt", "hypot", "exp", "exp2", "expm1",
		     "log", "log10", "log2", "log1p",
		     "sin", "cos", "tan", "asin", "acos", "atan", "atan2",
		     "sinh", "cosh", "tanh", "asinh", "acosh", "atanh",
		     "toRadians", "toDegrees",
		     "floor", "ceil", "trunc", "rint", "round", "IEEEremainder", "copySign", "fma", "lerp", "scalb",
		     "isNaN", "isInfinite", "isFinite",
		     "floorDiv", "floorMod", "gcd", "lcm",
		     "bitCount", "leadingZeros", "trailingZeros", "highestOneBit", "lowestOneBit", "nextPowerOfTwo",
		     "random", "randomInt", "randomBetween", "setSeed", "shuffle", "sample", "choice":
			return true
		}
	case "Bytes#Module":
		switch name {
		case "empty", "alloc", "of", "fromString", "fromUtf8", "fromSeq", "fromList", "fromArray", "fromHex", "fromBase64":
			return true
		}
	case "Map#Module", "MutableMap#Module", "Set#Module", "MutableSet#Module":
		switch name {
		case "empty", "of", "apply", "fromList", "fromSeq":
			return true
		}
	case "ArrayBuffer#Module", "Deque#Module":
		switch name {
		case "empty", "of", "apply", "fromList", "fromSeq", "fill":
			return true
		}
	case "PriorityQueue#Module":
		switch name {
		case "empty", "of", "apply", "min", "max", "by", "withComparator", "fromList", "fromSeq":
			return true
		}
	case "Iterator#Module":
		switch name {
		case "empty", "of", "apply", "range", "rangeInclusive", "from", "iterate", "continually",
		     "fill", "unfold", "fromNext", "fromSeq", "fromList":
			return true
		}
	case "Ordering#Module":
		switch name {
		case "apply", "of", "by", "reverse", "natural", "fromLessThan", "compare":
			return true
		}
	case "StringBuilder#Module":
		switch name {
		case "empty", "of", "apply", "new", "withCapacity":
			return true
		}
	case "Regex#Module":
		switch name {
		case "compile", "of", "apply", "mustCompile", "escape":
			return true
		}
	case "Path#Module":
		switch name {
		case "separator", "separatorStr", "listSeparator", "join", "clean", "normalize",
		     "dir", "parent", "base", "fileName", "stem", "ext", "extension",
		     "withExt", "split", "isAbsolute", "isAbs", "rel", "relative", "match":
			return true
		}
	case "Fs#Module":
		switch name {
		case "readString", "readText", "readBytes", "readLines", "lines",
		     "writeString", "writeText", "writeBytes",
		     "appendString", "appendText", "appendBytes", "open", "openRead", "withFile",
		     "exists", "isFile", "isDir", "isDirectory", "isSymlink",
		     "stat", "lstat", "listDir", "readDir", "walkDir", "walkDirIter", "glob",
		     "mkdir", "mkdirAll", "remove", "removeAll", "rename", "move", "copy", "copyFile", "chmod",
		     "canonicalize", "absPath", "symlink", "readLink",
		     "createTempFile", "openTempFile", "createTempDir", "tempDir":
			return true
		}
	case "File#Module":
		switch name {
		case "open", "openRead", "withFile", "apply", "of", "toString":
			return true
		}
	case "SeekFrom#Module":
		switch name {
		case "Start", "Current", "End":
			return true
		}
	case "Sys#Module":
		switch name {
		case "args", "exit", "env", "envOrElse", "envMap", "setEnv", "unsetEnv",
		     "cwd", "chdir", "homeDir", "tempDir", "exePath",
		     "os", "arch", "cpuCount", "pid", "ppid",
		     "isInterrupted", "onSignal", "trapSignal", "trapSignals", "ignoreSignal",
		     "resetSignal", "resetAllSignals", "clearSignals", "pollSignal", "waitSignal",
		     "hasSignal", "sendSignal":
			return true
		}
	case "Process#Module":
		switch name {
		case "run", "spawn", "shell", "quote", "quoteArgs", "splitCmd":
			return true
		}
	case "Time#Module":
		switch name {
		case "monoNanos", "monoMillis", "measure", "measureDuration",
		     "unixSeconds", "unixMillis", "unixNanos",
		     "nowUtc", "nowLocal", "fromUnixMillis", "fromUnixSeconds", "parseIso8601",
		     "sleepMs", "sleep", "sleepNanos":
			return true
		}
	case "DateTime#Module":
		switch name {
		case "of", "apply", "fromUnixMillis", "fromUnixSeconds", "parseIso8601", "parse", "parseFormat", "between":
			return true
		}
	case "Duration#Module":
		switch name {
		case "zero", "Zero", "ZERO", "ofNanos", "nanos", "ofMicros", "micros", "ofMillis", "millis",
		     "apply", "of", "ofSeconds", "seconds", "ofMinutes", "minutes", "ofHours", "hours",
		     "ofDays", "days", "between", "parse":
			return true
		}
	case "ULong#Module":
		switch name {
		case "MaxValue", "MAX_VALUE", "MinValue", "MIN_VALUE", "ordering",
		     "of", "apply", "fromBits", "toString", "toHex", "toHexString", "toDouble",
		     "parse", "parseOpt", "compare", "lt", "le", "gt", "ge",
		     "divide", "div", "remainder", "rem", "mod":
			return true
		}
	case "Crypto#Module":
		switch name {
		case "randomBytes", "randomHex", "randomInt", "randomBetween",
		     "randomUuid", "uuid4", "uuidV4", "uuid7", "uuidV7",
		     "crc32", "crc32Hex", "adler32",
		     "sha256", "sha256Bytes", "sha384", "sha384Bytes", "sha512", "sha512Bytes",
		     "sha3_256", "sha3_256Bytes", "blake2b", "blake2bBytes",
		     "blake3", "blake3Bytes", "blake3Keyed", "blake3KeyedBytes",
		     "hmacSha256", "hmacSha256Bytes", "hmacSha512", "hmacSha512Bytes", "hmac", "hmacBytes",
		     "encrypt", "decrypt", "decryptString",
		     "xchacha20Poly1305Seal", "xchacha20Poly1305Open",
		     "chacha20Poly1305Seal", "chacha20Poly1305Open",
		     "aes256GcmSeal", "aes256GcmOpen",
		     "constantTimeEquals", "secureEquals":
			return true
		}
	case "Gzip#Module":
		switch name {
		case "compress", "decompress", "decompressString", "readFile", "readText", "writeFile":
			return true
		}
	case "Zlib#Module", "Deflate#Module":
		switch name {
		case "compress", "decompress", "decompressString":
			return true
		}
	case "Tar#Module":
		switch name {
		case "create", "createGz", "read", "readGz", "list", "readEntry", "extract", "extractBytes", "packDir":
			return true
		}
	case "TarEntry#Module", "ZipEntry#Module":
		switch name {
		case "apply", "of", "file", "dir":
			return true
		}
	case "Zip#Module":
		switch name {
		case "create", "read", "list", "readEntry", "extract", "extractBytes", "packDir":
			return true
		}
	case "Base64#Module":
		switch name {
		case "encode", "encodeBytes", "encodeUrl", "decode", "decodeString", "decodeUrl", "decodeUrlString":
			return true
		}
	case "Url#Module":
		switch name {
		case "encode", "encodeComponent", "encodeForm", "decode", "decodeComponent", "decodeForm",
		     "encodeQuery", "decodeQuery", "parse":
			return true
		}
	case "Json#Module":
		switch name {
		case "Null", "null", "emptyObj", "emptyArr",
		     "Bool", "fromBool", "Num", "fromNumber", "Str", "fromString",
		     "Arr", "fromSeq", "Obj", "fromMap", "arr", "obj",
		     "from", "toValue", "toNative", "parse", "stringify", "encode", "pretty", "decode", "decodeSchema":
			return true
		}
	case "Csv#Module":
		switch name {
		case "parse", "parseWithHeaders", "format", "formatWithHeaders":
			return true
		}
	case "Toml#Module":
		switch name {
		case "parse", "parseJson", "parseMap", "stringify", "format", "encode", "decode", "decodeSchema":
			return true
		}
	case "Args#Module", "Cli#Module":
		switch name {
		case "parseSys", "parse", "parseSimple", "spec", "app", "command", "apply", "of":
			return true
		}
	case "CliSpec#Module":
		switch name {
		case "spec", "command", "apply", "of", "toString":
			return true
		}
	case "Net#Module":
		switch name {
		case "resolve", "resolveIp4", "resolveIp6",
		     "connect", "dialTcp", "connectTls",
		     "listen", "listenTcp", "bindUdp",
		     "connectUnix", "dialUnix", "listenUnix":
			return true
		}
	case "Http#Module":
		switch name {
		case "get", "delete", "head", "post", "put", "patch", "postJson", "putJson", "request",
		     "serve", "serveOnce", "serveListener", "serveAsync":
			return true
		}
	case "HttpResponse#Module":
		switch name {
		case "apply", "of", "ok", "text", "html", "bytes", "json", "status", "notFound", "badRequest", "redirect":
			return true
		}
	case "Task#Module", "Future#Module":
		switch name {
		case "spawn", "apply", "resolved", "successful", "all", "firstCompleted", "race",
		     "parMap", "parForeach", "sleep", "yieldNow":
			return true
		}
	case "Channel#Module":
		switch name {
		case "apply", "new", "unbounded", "bounded", "rendezvous", "select":
			return true
		}
	case "Mutex#Module":
		switch name {
		case "apply", "new":
			return true
		}
	case "AtomicInt#Module":
		switch name {
		case "apply", "new":
			return true
		}
	case "Poll#Module":
		switch name {
		case "readable", "writable":
			return true
		}
	case "Signal#Module":
		switch name {
		case "on", "handle", "trap", "ignore", "reset", "resetAll", "clear", "clearPending",
		     "poll", "wait", "hasPending", "isInterrupted", "count", "send", "kill", "raise":
			return true
		}
	case "Ffi#Module":
		switch name {
		case "open", "libc", "libm", "nullPtr", "null", "sizeofPtr", "ext", "fromAddress",
		     "alloc", "free", "cString", "withBuffer", "withCString", "memcpy":
			return true
		}
	case "CPtr#Module":
		switch name {
		case "null", "nullPtr", "zero", "fromAddress", "apply", "of", "toString":
			return true
		}
	case "List#Module", "Array#Module":
		switch name {
		case "empty", "of", "apply", "fill", "range", "fromSeq", "fromList":
			return true
		}
	case "Assert#Module":
		switch name {
		case "assertTrue", "isTrue", "assertFalse", "isFalse",
		     "assertEq", "eq", "assertNe", "ne",
		     "assertApprox", "approx",
		     "assertSome", "isSome", "assertNone", "isNone",
		     "assertOk", "isOk", "assertErr", "isErr",
		     "fail":
			return true
		}
	case "IoError#Module", "NetError#Module":
		return len(name) > 0 && name[0] >= 'A' && name[0] <= 'Z'
	}
	return false
}

@(private = "file")
is_known_seq_base_member :: proc(name: string) -> bool {
	switch name {
	case "length", "size", "isEmpty", "nonEmpty", "head", "last", "tail", "init",
	     "headOption", "lastOption", "reverse", "toList", "toArray", "toArrayBuffer",
	     "toDeque", "toSet", "toMap", "iterator", "view", "toString",
	     "apply", "contains", "mkString", "take", "drop", "takeRight", "dropRight",
	     "appended", "prepended", "map", "flatMap", "filter", "filterNot", "foreach",
	     "reduce", "exists", "forall", "count", "find", "fold", "foldLeft", "foldRight",
	     "zip", "zipWithIndex", "distinct", "flatten", "sorted", "sortBy", "sortWith",
	     "min", "max", "minBy", "maxBy", "sum", "minOpt", "maxOpt", "concat",
	     "indexOf", "takeWhile", "dropWhile", "partition", "groupBy", "slice":
		return true
	}
	return false
}

// Checks whether `name` is a valid VM-supported instance method or property on a
// concrete built-in type head (after `canonicalize_type_head`).
// Returns `(known_member, is_builtin_type)`.
is_known_builtin_instance_member :: proc(type_head: string, name: string) -> (bool, bool) {
	if name == "toString" {
		switch type_head {
		case "String", "Char", "Int", "Long", "Short", "Byte", "UInt", "ULong",
		     "Double", "Float", "Boolean", "Bool", "Unit",
		     "List", "Array", "Seq", "Range", "ArrayBuffer", "Deque", "PriorityQueue",
		     "Map", "MutableMap", "Set", "MutableSet", "Iterator", "View", "Ordering",
		     "Option", "Some", "None", "Result", "Ok", "Err", "IoError", "NetError",
		     "Bytes", "StringBuilder", "Regex", "RegexMatch",
		     "File", "FileStat", "DirEntry", "SeekFrom", "ProcessResult", "ChildProcess",
		     "DateTime", "Duration", "ParsedUrl", "Json", "CliSpec", "ParsedArgs",
		     "TcpStream", "TcpListener", "UdpSocket", "UnixStream", "UnixListener",
		     "HttpRequest", "HttpResponse", "HttpServer", "TarEntry", "ZipEntry",
		     "Future", "Task", "Channel", "Mutex", "AtomicInt",
		     "DynLib", "FfiFn", "CPtr", "StdIn", "StdOut", "StdErr", "Console":
			return true, true
		}
	}

	switch type_head {
	case "String":
		switch name {
		case "length", "size", "byteLength", "runeCount", "isEmpty", "nonEmpty",
		     "trim", "trimStart", "trimEnd", "toLowerCase", "toLower", "toUpperCase", "toUpper",
		     "iterator", "view", "charsIter", "linesIter", "lines", "linesIterator",
		     "concat", "charAt", "substring", "slice", "contains", "startsWith", "endsWith",
		     "split", "indexOf", "lastIndexOf", "stripPrefix", "stripSuffix", "repeat",
		     "take", "drop", "takeRight", "dropRight",
		     "padLeft", "padStart", "padRight", "padEnd", "replace", "replaceFirst",
		     "bytes", "runes", "chars", "toList", "r", "toRegex",
		     "toInt", "toLong", "toByte", "toUInt", "toULong", "toDouble",
		     "toIntOpt", "toLongOpt", "toULongOpt", "toDoubleOpt", "toBooleanOpt":
			return true, true
		}
		return false, true

	case "Char":
		switch name {
		case "isDigit", "isHexDigit", "isLetter", "isAlphaNumeric", "isLetterOrDigit",
		     "isWhitespace", "isSpace", "isUpper", "isLower", "isAscii",
		     "toUpper", "toLower", "asDigit",
		     "toInt", "toLong", "toByte", "toUInt", "toULong", "toDouble", "toChar":
			return true, true
		}
		return false, true

	case "Int", "Long", "Short", "Byte", "UInt":
		switch name {
		case "toInt", "toLong", "toByte", "toUInt", "toULong",
		     "toUnsignedString", "toHexString", "toBinaryString",
		     "toDouble", "toChar", "abs", "sign", "signum", "until", "to":
			return true, true
		}
		return false, true

	case "ULong":
		switch name {
		case "toInt", "toLong", "toByte", "toUInt", "toULong",
		     "toUnsignedString", "toHexString", "toBinaryString",
		     "toDouble", "toChar", "abs", "sign", "signum":
			return true, true
		}
		return false, true

	case "Double", "Float":
		switch name {
		case "toInt", "toLong", "toByte", "toUInt", "toULong", "toDouble",
		     "abs", "sign", "signum":
			return true, true
		}
		return false, true

	case "Boolean", "Bool", "Unit", "SeekFrom":
		return false, true

	case "List", "Array", "Seq", "Range":
		return is_known_seq_base_member(name), true

	case "ArrayBuffer":
		if is_known_seq_base_member(name) do return true, true
		switch name {
		case "clear", "pop", "append", "push", "addOne", "prepend", "pushFront",
		     "appendAll", "removeAt", "remove", "insert":
			return true, true
		}
		return false, true

	case "Deque":
		if is_known_seq_base_member(name) do return true, true
		switch name {
		case "peekFront", "front", "peekFrontOpt", "frontOpt",
		     "peekBack", "back", "peekBackOpt", "backOpt",
		     "popFront", "removeFirst", "popFrontOpt",
		     "popBack", "removeLast", "popBackOpt",
		     "clear", "pushFront", "prepend", "addFirst",
		     "pushBack", "append", "push", "addLast", "get", "rotate":
			return true, true
		}
		return false, true

	case "PriorityQueue":
		switch name {
		case "size", "length", "isEmpty", "nonEmpty", "peek", "head", "peekOpt", "headOption",
		     "toList", "toArray", "iterator", "view",
		     "pop", "dequeue", "popOpt", "dequeueOpt", "drainToList", "dequeueAll", "popAll",
		     "clear", "push", "enqueue", "add", "offer", "pushAll", "addAll":
			return true, true
		}
		return false, true

	case "Map":
		switch name {
		case "size", "length", "isEmpty", "nonEmpty", "keys", "values", "entries",
		     "toList", "toMap", "toMutableMap", "iterator", "view",
		     "apply", "get", "contains", "removed", "concat", "merge",
		     "mapValues", "map", "filter", "foreach", "getOrElse", "updated":
			return true, true
		}
		return false, true

	case "MutableMap":
		switch name {
		case "size", "length", "isEmpty", "nonEmpty", "keys", "values", "entries",
		     "toList", "toMap", "toMutableMap", "iterator", "view",
		     "apply", "get", "contains", "removed", "remove", "concat", "merge",
		     "mapValues", "map", "filter", "foreach", "getOrElse", "updated",
		     "put", "getOrUpdate", "clear":
			return true, true
		}
		return false, true

	case "Set":
		switch name {
		case "size", "length", "isEmpty", "nonEmpty", "toList", "toArray", "toSet", "toMutableSet",
		     "iterator", "view", "contains", "apply", "incl", "excl", "add", "remove",
		     "union", "concat", "intersect", "diff", "subsetOf", "isSubsetOf",
		     "map", "filter", "foreach":
			return true, true
		}
		return false, true

	case "MutableSet":
		switch name {
		case "size", "length", "isEmpty", "nonEmpty", "toList", "toArray", "toSet", "toMutableSet",
		     "iterator", "view", "contains", "apply", "incl", "excl", "add", "remove",
		     "union", "concat", "intersect", "diff", "subsetOf", "isSubsetOf",
		     "map", "filter", "foreach", "clear":
			return true, true
		}
		return false, true

	case "Iterator", "View":
		switch name {
		case "iterator", "view", "hasNext", "nonEmpty", "isEmpty", "next", "nextOpt",
		     "toList", "toArray", "toArrayBuffer", "toSet", "toMap",
		     "zipWithIndex", "distinct", "count", "size", "length",
		     "sum", "min", "max", "minOpt", "maxOpt", "mkString",
		     "map", "filter", "withFilter", "filterNot", "flatMap",
		     "take", "drop", "takeWhile", "dropWhile", "zip", "concat", "tapEach",
		     "foreach", "reduce", "reduceOpt", "exists", "forall", "find", "contains",
		     "foldLeft", "fold":
			return true, true
		}
		return false, true

	case "Ordering":
		switch name {
		case "reverse", "thenBy", "andThen", "compare", "apply",
		     "lt", "lteq", "le", "gt", "gteq", "ge", "equiv", "eq", "min", "max":
			return true, true
		}
		return false, true

	case "Option", "Some", "None":
		switch name {
		case "isDefined", "nonEmpty", "isEmpty", "get", "unwrap", "toList",
		     "iterator", "view", "forall", "exists", "foreach", "orElse", "getOrElse",
		     "map", "flatMap", "filter", "contains":
			return true, true
		}
		return false, true

	case "Result", "Ok", "Err":
		switch name {
		case "isOk", "isSuccess", "isErr", "isFailure", "get", "unwrap", "unwrapErr",
		     "toOption", "errOption", "iterator", "view",
		     "getOrElse", "unwrapOr", "unwrapOrElse", "orElse",
		     "map", "mapErr", "flatMap", "andThen", "foreach", "contains", "exists", "fold":
			return true, true
		}
		return false, true

	case "IoError", "NetError":
		switch name {
		case "kind", "message":
			return true, true
		}
		return false, true

	case "Bytes":
		switch name {
		case "length", "size", "isEmpty", "nonEmpty", "toHex", "toBase64", "toBase64Url",
		     "asString", "toUtf8", "decodeUtf8", "toList", "toArray", "clone",
		     "iterator", "view", "apply", "get", "contains", "append", "push",
		     "appendBytes", "concat", "resize", "fill", "slice", "set", "update", "clear",
		     "readU8", "readI8", "readU16LE", "readU16BE", "readI16LE", "readI16BE",
		     "readU32LE", "readU32BE", "readI32LE", "readI32BE",
		     "readI64LE", "readU64LE", "readI64BE", "readU64BE",
		     "readF32LE", "readF32BE", "readF64LE", "readF64BE",
		     "writeU8", "writeI8", "writeU16LE", "writeI16LE", "writeU16BE", "writeI16BE",
		     "writeU32LE", "writeI32LE", "writeU32BE", "writeI32BE",
		     "writeI64LE", "writeU64LE", "writeI64BE", "writeU64BE",
		     "writeF32LE", "writeF32BE", "writeF64LE", "writeF64BE":
			return true, true
		}
		return false, true

	case "StringBuilder":
		switch name {
		case "length", "size", "byteLength", "runeCount", "isEmpty", "nonEmpty",
		     "toBytes", "bytes", "result", "appendLine", "clear", "reverse",
		     "append", "appendChar", "appendByte", "appendBytes":
			return true, true
		}
		return false, true

	case "Regex":
		switch name {
		case "pattern", "flags", "isMatch", "test", "isFullMatch", "matches",
		     "findFirst", "findFirstStr", "findAll", "findAllStr",
		     "split", "replaceFirst", "replaceAll":
			return true, true
		}
		return false, true

	case "RegexMatch":
		switch name {
		case "matched", "text", "start", "end", "groups", "group", "copy":
			return true, true
		}
		return false, true

	case "File":
		switch name {
		case "path", "name", "mode", "isClosed", "isOpen", "isEof",
		     "lines", "linesIter", "linesIterator", "iterator", "view",
		     "readAll", "readBytes", "readString", "readText",
		     "readAvailable", "readAvailableString",
		     "readLineOpt", "readLine", "readLines",
		     "tell", "size", "flush", "sync", "read", "write",
		     "writeString", "writeText", "writeBytes", "writeLine",
		     "println", "printf", "seek", "truncate", "close", "hasData":
			return true, true
		}
		return false, true

	case "FileStat":
		switch name {
		case "name", "path", "size", "modifiedUnixMs", "isDir", "isFile", "isSymlink", "mode", "copy":
			return true, true
		}
		return false, true

	case "DirEntry":
		switch name {
		case "name", "path", "isDir", "isFile", "isSymlink", "copy":
			return true, true
		}
		return false, true

	case "ProcessResult":
		switch name {
		case "exitCode", "stdout", "stderr", "stdoutBytes", "stderrBytes", "success", "ok", "copy":
			return true, true
		}
		return false, true

	case "ChildProcess":
		switch name {
		case "pid", "stdin", "stdout", "stderr", "hasExited",
		     "wait", "tryWait", "kill", "terminate", "sendSignal", "signal", "poll", "communicate":
			return true, true
		}
		return false, true

	case "DateTime":
		switch name {
		case "year", "month", "day", "hour", "minute", "second", "millis", "offsetMinutes",
		     "unixMillis", "unixSeconds", "weekday", "toIso8601",
		     "dayOfWeek", "isoDayOfWeek", "dayOfYear", "isLeapYear", "toUtc", "toRfc2822",
		     "plus", "minus", "diff", "until",
		     "plusMillis", "addMillis", "minusMillis",
		     "plusSeconds", "addSeconds", "minusSeconds",
		     "plusMinutes", "addMinutes", "minusMinutes",
		     "plusHours", "addHours", "minusHours",
		     "plusDays", "addDays", "minusDays",
		     "plusWeeks", "addWeeks", "minusWeeks",
		     "plusMonths", "addMonths", "minusMonths",
		     "plusYears", "addYears", "minusYears",
		     "withOffsetMinutes", "withYear", "withMonth", "withDay",
		     "withHour", "withMinute", "withSecond", "withMillis",
		     "isBefore", "isAfter", "compareTo", "format", "copy":
			return true, true
		}
		return false, true

	case "Duration":
		switch name {
		case "nanos", "toNanos", "toMicros", "toMillis", "toSeconds", "toSecondsDouble",
		     "toMinutes", "toHours", "toDays", "isZero", "isNegative", "isPositive",
		     "abs", "negated", "toIso8601", "formatHuman",
		     "plus", "minus", "plusNanos", "plusMicros", "plusMillis", "plusSeconds",
		     "plusMinutes", "plusHours", "plusDays",
		     "minusNanos", "minusMicros", "minusMillis", "minusSeconds",
		     "minusMinutes", "minusHours", "minusDays",
		     "multipliedBy", "dividedBy", "compareTo", "copy":
			return true, true
		}
		return false, true

	case "ParsedUrl":
		switch name {
		case "scheme", "host", "port", "effectivePort", "userInfo", "userinfo",
		     "path", "query", "fragment", "origin", "queryParams", "raw", "copy":
			return true, true
		}
		return false, true

	case "Json":
		switch name {
		case "isNull", "isBool", "isNumber", "isString", "isArray", "isObject", "kind",
		     "asBool", "asDouble", "asInt", "asLong", "asString", "asList", "asArray", "asMap", "asObject",
		     "size", "length", "keys", "values", "stringify", "pretty", "toNative",
		     "apply", "get", "at", "containsKey", "getString", "getInt", "getDouble", "getBool", "decode":
			return true, true
		}
		return false, true

	case "CliSpec":
		switch name {
		case "name", "description", "version", "aliasNames", "items", "subcommands",
		     "helpText", "formatHelp", "parseSys", "alias", "aliases",
		     "flag", "option", "intOption", "doubleOption", "multiOption", "requiredOption",
		     "positional", "restPositionals", "subcommand", "parse", "copy":
			return true, true
		}
		return false, true

	case "ParsedArgs":
		switch name {
		case "positionals", "subcommand", "subArgs", "helpRequested", "versionRequested",
		     "helpText", "versionText", "flags", "options", "multiOptions",
		     "hasFlag", "flag", "get", "getAll", "getInt", "getDouble",
		     "getOrElse", "getIntOrElse", "getDoubleOrElse", "positional", "copy":
			return true, true
		}
		return false, true

	case "TcpStream":
		switch name {
		case "isClosed", "isTls", "localAddr", "localHost", "localPort",
		     "peerAddr", "remoteAddr", "peerHost", "remoteHost", "peerPort", "remotePort",
		     "close", "shutdownWrite", "read", "readExact", "readAll", "readString", "readLine",
		     "write", "writeLine", "setTimeoutMs", "setNoDelay":
			return true, true
		}
		return false, true

	case "TcpListener":
		switch name {
		case "isClosed", "localAddr", "localHost", "localPort", "accept", "setTimeoutMs", "close":
			return true, true
		}
		return false, true

	case "UdpSocket":
		switch name {
		case "isClosed", "localAddr", "localHost", "localPort",
		     "sendTo", "recvFrom", "recvStringFrom", "setTimeoutMs", "close":
			return true, true
		}
		return false, true

	case "UnixStream":
		switch name {
		case "isClosed", "path", "close", "shutdownWrite",
		     "read", "readExact", "readAll", "readString", "readLine",
		     "write", "writeLine", "setTimeoutMs":
			return true, true
		}
		return false, true

	case "UnixListener":
		switch name {
		case "isClosed", "path", "accept", "setTimeoutMs", "close":
			return true, true
		}
		return false, true

	case "HttpRequest":
		switch name {
		case "method", "path", "query", "target", "version", "headers", "queryParams",
		     "body", "bodyBytes", "remoteAddr", "header", "queryParam", "param", "json", "copy":
			return true, true
		}
		return false, true

	case "HttpResponse":
		switch name {
		case "status", "statusText", "url", "headers", "body", "bodyBytes",
		     "isOk", "ok", "isRedirect", "isClientError", "isServerError",
		     "json", "header", "withHeader", "withHeaders", "withStatus", "withContentType", "copy":
			return true, true
		}
		return false, true

	case "HttpServer":
		switch name {
		case "addr", "localAddr", "host", "localHost", "port", "localPort", "url",
		     "isClosed", "isRunning", "requestCount", "close", "stop":
			return true, true
		}
		return false, true

	case "TarEntry":
		switch name {
		case "path", "name", "data", "size", "mode", "mtime", "isDir", "isFile", "text", "decodeUtf8", "copy":
			return true, true
		}
		return false, true

	case "ZipEntry":
		switch name {
		case "path", "name", "data", "size", "compressedSize", "crc32", "mode", "isDir", "isFile", "text", "decodeUtf8", "copy":
			return true, true
		}
		return false, true

	case "Future", "Task":
		switch name {
		case "isDone", "isCompleted", "isFailed",
		     "await", "awaitResult", "awaitTimeout", "get", "join", "poll":
			return true, true
		}
		return false, true

	case "Channel":
		switch name {
		case "isClosed", "size", "length", "isEmpty", "nonEmpty", "capacity",
		     "iterator", "view", "send", "trySend", "sendTimeout",
		     "recv", "receive", "tryRecv", "tryReceive", "recvTimeout", "close", "drain":
			return true, true
		}
		return false, true

	case "Mutex":
		switch name {
		case "lock", "tryLock", "unlock", "withLock":
			return true, true
		}
		return false, true

	case "AtomicInt":
		switch name {
		case "get", "value", "set", "getAndSet", "compareAndSwap",
		     "incrementAndGet", "decrementAndGet", "getAndIncrement", "getAndDecrement",
		     "addAndGet", "getAndAdd":
			return true, true
		}
		return false, true

	case "DynLib":
		switch name {
		case "path", "isClosed", "close", "symbol", "bind", "call":
			return true, true
		}
		return false, true

	case "FfiFn":
		switch name {
		case "name", "returnType", "arity", "address", "call", "apply", "callList":
			return true, true
		}
		return false, true

	case "CPtr":
		switch name {
		case "address", "isNull", "nonNull", "offset",
		     "readI8", "readU8", "readI16", "readU16", "readI32", "readU32", "readI64", "readU64",
		     "readF32", "readF64", "readPtr", "readCString", "readBytes",
		     "writeI8", "writeU8", "writeI16", "writeU16", "writeI32", "writeU32", "writeI64", "writeU64",
		     "writeF32", "writeF64", "writePtr", "writeBytes", "writeCString":
			return true, true
		}
		return false, true

	case "StdIn", "StdOut", "StdErr", "Console":
		return is_known_stdlib_member(fmt.tprintf("IO#%s", type_head), name), true
	}

	return false, false
}
