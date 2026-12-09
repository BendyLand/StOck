package compile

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
	{"std.time", "std.time", "module std.time", "Monotonic timers, epoch clocks, sleeping, and ISO-8601 DateTime values."},
	{"std.result", "std.result", "module std.result", "Result[T, E] combinators and recoverable error types."},
	{"std.errors", "std.errors", "module std.errors", "Structured IoError and NetError ADTs."},
	{"std.test", "std.test", "module std.test", "Native @test assertions (Assert: assertEq, assertNe, assertApprox, assertSome, assertOk, fail)."},
}

PRELUDE_FUNCTIONS := [?]StdMemberInfo{
	{"println", true, "(value: Any)", "Unit", "def println(value: Any): Unit", "Prints a value followed by a newline to standard output."},
	{"print", true, "(value: Any)", "Unit", "def print(value: Any): Unit", "Prints a value to standard output without a trailing newline."},
	{"printf", true, "(fmt: String, args: Any...)", "Unit", "def printf(fmt: String, args: Any...): Unit", "Formats and prints values to standard output."},
	{"eprintln", true, "(value: Any)", "Unit", "def eprintln(value: Any): Unit", "Prints a value followed by a newline to standard error."},
	{"eprint", true, "(value: Any)", "Unit", "def eprint(value: Any): Unit", "Prints a value to standard error without a trailing newline."},
	{"readLine", true, "()", "Option[String]", "def readLine(): Option[String]", "Reads the next line from standard input, or None on EOF."},
	{"assert", true, "(cond: Boolean, msg: String = \"\")", "Unit", "def assert(cond: Boolean, msg: String = \"\"): Unit", "Aborts execution if cond is false, displaying the optional failure message."},
	{"Some", true, "(value: T)", "Option[T]", "case Some[T](value: T): Option[T]", "Constructs a present Option[T] wrapping value."},
	{"None", false, "", "Option[Any]", "case None: Option[Nothing]", "Represents an absent Option value."},
	{"Ok", true, "(value: T)", "Result[T, E]", "case Ok[T, E](value: T): Result[T, E]", "Constructs a successful Result[T, E] wrapping value."},
	{"Err", true, "(error: E)", "Result[T, E]", "case Err[T, E](error: E): Result[T, E]", "Constructs a failed Result[T, E] wrapping error."},
	{"List", true, "(elems: T...)", "List[T]", "def List[T](elems: T...): List[T]", "Constructs an immutable linked List[T] from elements."},
	{"Array", true, "(elems: T...)", "Array[T]", "def Array[T](elems: T...): Array[T]", "Constructs a contiguous mutable Array[T] from elements."},
	{"Map", true, "(entries: (K, V)...)", "Map[K, V]", "def Map[K, V](entries: (K, V)...): Map[K, V]", "Constructs an immutable structural hash Map[K, V] from key-value pairs (e.g. Map(\"a\" -> 1))."},
	{"Set", true, "(elems: T...)", "Set[T]", "def Set[T](elems: T...): Set[T]", "Constructs an immutable structural hash Set[T] from elements."},
	{"Iterator", true, "(elems: T...)", "Iterator[T]", "def Iterator[T](elems: T...): Iterator[T]", "Constructs a lazy streaming Iterator[T] over elements."},
}

STDLIB_MODULE_DOCS := [?]StdModuleDoc{
	{"Fs", "std.fs", "object Fs", "Filesystem reading, writing, streaming File handles, directory traversal, and file metadata."},
	{"Path", "std.path", "object Path", "Comptime-safe lexical path joining, normalization, parent/basename extraction, and glob matching."},
	{"Math", "std.math", "object Math", "Mathematical constants (PI, E, TAU), trigonometry, rounding, number theory, and bitwise intrinsics."},
	{"Sys", "std.os", "object Sys", "CLI arguments, environment variables, working directory, standard paths, and host OS metadata."},
	{"Process", "std.process", "object Process", "Subprocess execution (Process.run, Process.shell) and piped ChildProcess spawning."},
	{"Time", "std.time", "object Time", "Monotonic high-resolution timers, Unix epoch clocks, Time.measure, and thread sleep."},
	{"DateTime", "std.time", "object DateTime", "Comptime-safe UTC date-time construction, ISO-8601 parsing/formatting, and calendar arithmetic."},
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
	{"tempDir", true, "(prefix: String = \"stock-\")", "Result[String, IoError]", "def tempDir(prefix: String = \"stock-\"): Result[String, IoError]", "Creates a unique temporary directory and returns its path."},
}

PATH_MODULE_MEMBERS := [?]StdMemberInfo{
	{"join", true, "(parts: String...)", "String", "def join(parts: String...): String", "Joins path segments using normalized separators."},
	{"normalize", true, "(path: String)", "String", "def normalize(path: String): String", "Cleans redundant '.' and '..' segments from path."},
	{"dirname", true, "(path: String)", "String", "def dirname(path: String): String", "Returns the parent directory portion of path."},
	{"parent", true, "(path: String)", "Option[String]", "def parent(path: String): Option[String]", "Returns Some(parent) directory of path, or None at root."},
	{"basename", true, "(path: String)", "String", "def basename(path: String): String", "Returns the final filename component of path."},
	{"stem", true, "(path: String)", "String", "def stem(path: String): String", "Returns the filename without its final extension."},
	{"ext", true, "(path: String)", "String", "def ext(path: String): String", "Returns the file extension (including leading '.') or empty string."},
	{"withExt", true, "(path: String, ext: String)", "String", "def withExt(path: String, ext: String): String", "Replaces the extension of path with ext."},
	{"isAbs", true, "(path: String)", "Boolean", "def isAbs(path: String): Boolean", "Returns true if path is absolute."},
	{"relative", true, "(base: String, target: String)", "String", "def relative(base: String, target: String): String", "Computes a relative path from base to target."},
	{"matchesGlob", true, "(path: String, pattern: String)", "Boolean", "def matchesGlob(path: String, pattern: String): Boolean", "Tests whether path matches a lexical glob pattern."},
}

MATH_MODULE_MEMBERS := [?]StdMemberInfo{
	{"PI", false, "", "Double", "val PI: Double", "Ratio of a circle's circumference to its diameter (~3.141592653589793)."},
	{"E", false, "", "Double", "val E: Double", "Euler's number (~2.718281828459045)."},
	{"TAU", false, "", "Double", "val TAU: Double", "Full circle constant 2 * PI (~6.283185307179586)."},
	{"abs", true, "(x: Double)", "Double", "def abs(x: Int | Double): Int | Double", "Returns the absolute value of x."},
	{"min", true, "(a: Double, b: Double)", "Double", "def min(a: T, b: T): T", "Returns the smaller of a and b."},
	{"max", true, "(a: Double, b: Double)", "Double", "def max(a: T, b: T): T", "Returns the larger of a and b."},
	{"clamp", true, "(x: Double, lo: Double, hi: Double)", "Double", "def clamp(x: T, lo: T, hi: T): T", "Clamps x to the closed interval [lo, hi]."},
	{"sqrt", true, "(x: Double)", "Double", "def sqrt(x: Double): Double", "Returns the principal square root of x."},
	{"cbrt", true, "(x: Double)", "Double", "def cbrt(x: Double): Double", "Returns the cube root of x."},
	{"hypot", true, "(x: Double, y: Double)", "Double", "def hypot(x: Double, y: Double): Double", "Returns sqrt(x*x + y*y) without intermediate overflow."},
	{"pow", true, "(base: Double, exp: Double)", "Double", "def pow(base: Double, exp: Double): Double", "Raises base to the power exp."},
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
	{"exit", true, "(code: Int = 0)", "Unit", "def exit(code: Int = 0): Nothing", "Terminates the process with status code."},
}

PROCESS_MODULE_MEMBERS := [?]StdMemberInfo{
	{"run", true, "(cmd: List[String], cwd: String = \"\", env: Option[Map[String, String]] = None, stdin: String = \"\")", "Result[ProcessResult, IoError]", "def run(cmd: List[String], cwd: String = \"\", env: Option[Map[String, String]] = None, stdin: String = \"\"): Result[ProcessResult, IoError]", "Executes cmd synchronously and captures exitCode, stdout, and stderr."},
	{"shell", true, "(cmd: String, cwd: String = \"\")", "Result[ProcessResult, IoError]", "def shell(cmd: String, cwd: String = \"\"): Result[ProcessResult, IoError]", "Executes a shell command string synchronously."},
	{"spawn", true, "(cmd: List[String], cwd: String = \"\", env: Option[Map[String, String]] = None)", "Result[ChildProcess, IoError]", "def spawn(cmd: List[String], cwd: String = \"\", env: Option[Map[String, String]] = None): Result[ChildProcess, IoError]", "Spawns an asynchronous ChildProcess with piped standard streams."},
}

TIME_MODULE_MEMBERS := [?]StdMemberInfo{
	{"nowMillis", true, "()", "Int", "def nowMillis(): Int", "Returns current Unix epoch time in milliseconds."},
	{"nowNanos", true, "()", "Int", "def nowNanos(): Int", "Returns a monotonic high-resolution timestamp in nanoseconds."},
	{"monotonicMillis", true, "()", "Double", "def monotonicMillis(): Double", "Returns a monotonic timestamp in fractional milliseconds."},
	{"sleep", true, "(millis: Int)", "Unit", "def sleep(millis: Int): Unit", "Suspends the current thread for millis milliseconds."},
	{"measure", true, "(fn: () => T)", "(T, Double)", "def measure[T](fn: () => T): (T, Double)", "Executes fn() and returns (result, elapsedMillis)."},
}

DATETIME_MODULE_MEMBERS := [?]StdMemberInfo{
	{"nowUtc", true, "()", "DateTime", "def nowUtc(): DateTime", "Returns the current UTC DateTime."},
	{"fromEpochMillis", true, "(ms: Int)", "DateTime", "def fromEpochMillis(ms: Int): DateTime", "Constructs a UTC DateTime from Unix epoch milliseconds."},
	{"fromEpochSeconds", true, "(sec: Int)", "DateTime", "def fromEpochSeconds(sec: Int): DateTime", "Constructs a UTC DateTime from Unix epoch seconds."},
	{"of", true, "(year: Int, month: Int, day: Int, hour: Int = 0, minute: Int = 0, second: Int = 0, ms: Int = 0)", "Result[DateTime, String]", "def of(year: Int, month: Int, day: Int, hour: Int = 0, minute: Int = 0, second: Int = 0, ms: Int = 0): Result[DateTime, String]", "Validates and constructs a UTC DateTime from calendar fields."},
	{"parseIso", true, "(text: String)", "Result[DateTime, String]", "def parseIso(text: String): Result[DateTime, String]", "Parses an ISO-8601 UTC date or timestamp string."},
}

REGEX_MODULE_MEMBERS := [?]StdMemberInfo{
	{"compile", true, "(pattern: String, flags: String = \"\")", "Result[Regex, String]", "def compile(pattern: String, flags: String = \"\"): Result[Regex, String]", "Compiles pattern with optional flags (\"i\", \"m\", \"s\", \"x\") into a Regex."},
	{"escape", true, "(literal: String)", "String", "def escape(literal: String): String", "Escapes all regex metacharacters in literal."},
}

BYTES_MODULE_MEMBERS := [?]StdMemberInfo{
	{"empty", true, "()", "Bytes", "def empty(): Bytes", "Returns an empty 0-byte Bytes buffer."},
	{"alloc", true, "(size: Int, fill: Int = 0)", "Bytes", "def alloc(size: Int, fill: Int = 0): Bytes", "Allocates a Bytes buffer of length size initialized to fill."},
	{"of", true, "(bytes: Int...)", "Bytes", "def of(bytes: Int...): Bytes", "Constructs a Bytes buffer from integer byte values (0..255)."},
	{"fromUtf8", true, "(text: String)", "Bytes", "def fromUtf8(text: String): Bytes", "Copies the raw UTF-8 bytes of text into a Bytes buffer."},
	{"fromHex", true, "(hex: String)", "Result[Bytes, String]", "def fromHex(hex: String): Result[Bytes, String]", "Decodes a hexadecimal string into Bytes."},
	{"fromList", true, "(xs: List[Int])", "Bytes", "def fromList(xs: List[Int]): Bytes", "Constructs a Bytes buffer from a List[Int]."},
}

STRING_BUILDER_MODULE_MEMBERS := [?]StdMemberInfo{
	{"new", true, "(capacity: Int = 0)", "StringBuilder", "def new(capacity: Int = 0): StringBuilder", "Creates a new empty mutable StringBuilder."},
	{"fromString", true, "(init: String)", "StringBuilder", "def fromString(init: String): StringBuilder", "Creates a StringBuilder initialized with init."},
}

COLLECTION_FACTORY_MEMBERS := [?]StdMemberInfo{
	{"empty", true, "()", "Any", "def empty(): Collection", "Creates an empty collection instance."},
	{"of", true, "(elems: Any...)", "Any", "def of(elems: T...): Collection[T]", "Creates a collection containing the given elements."},
	{"fromSeq", true, "(seq: Seq[Any])", "Any", "def fromSeq(seq: Seq[T]): Collection[T]", "Constructs a collection from an existing sequence of elements or pairs."},
	{"fill", true, "(n: Int, elem: T)", "List[T]", "def fill[T](n: Int, elem: T): Collection[T]", "Creates a collection of length n filled with elem."},
	{"range", true, "(start: Int, endExclusive: Int, step: Int = 1)", "List[Int]", "def range(start: Int, endExclusive: Int, step: Int = 1): List[Int]", "Creates an integer sequence from start up to endExclusive."},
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

IO_STREAM_MEMBERS := [?]StdMemberInfo{
	{"println", true, "(text: Any)", "Unit", "def println(text: Any): Unit", "Writes text followed by a newline to this stream."},
	{"print", true, "(text: Any)", "Unit", "def print(text: Any): Unit", "Writes text to this stream."},
	{"printf", true, "(fmt: String, args: Any...)", "Unit", "def printf(fmt: String, args: Any...): Unit", "Writes formatted output to this stream."},
	{"flush", true, "()", "Unit", "def flush(): Unit", "Flushes buffered output on this stream."},
	{"readLine", true, "()", "Option[String]", "def readLine(): Option[String]", "Reads the next line from StdIn, or None on EOF."},
	{"readAll", true, "()", "String", "def readAll(): String", "Reads remaining input from StdIn into a String."},
}

// ============================================================================
// Built-in Instance / Receiver Methods by Static Type Head
// ============================================================================

STRING_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"length", false, "", "Int", "def length: Int", "Returns the UTF-8 byte length of the string."},
	{"size", false, "", "Int", "def size: Int", "Returns the number of characters in the string."},
	{"isEmpty", false, "", "Boolean", "def isEmpty: Boolean", "Returns true if the string has length 0."},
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
	{"slice", true, "(start: Int, endExclusive: Int)", "String", "def slice(start: Int, endExclusive: Int): String", "Extracts substring [start, endExclusive)."},
	{"substring", true, "(start: Int, endExclusive: Int)", "String", "def substring(start: Int, endExclusive: Int): String", "Extracts substring [start, endExclusive)."},
	{"take", true, "(n: Int)", "String", "def take(n: Int): String", "Returns the first n characters."},
	{"drop", true, "(n: Int)", "String", "def drop(n: Int): String", "Drops the first n characters and returns the remainder."},
	{"chars", true, "()", "List[Char]", "def chars(): List[Char]", "Decodes UTF-8 code points into a List[Char]."},
	{"bytes", true, "()", "Bytes", "def bytes(): Bytes", "Copies raw UTF-8 bytes into a Bytes buffer."},
	{"toInt", true, "()", "Int", "def toInt(): Int", "Parses string as signed 64-bit integer (panics on invalid syntax)."},
	{"toIntOpt", true, "()", "Option[Int]", "def toIntOpt(): Option[Int]", "Safely parses string as Int, returning Some(n) or None."},
	{"toDouble", true, "()", "Double", "def toDouble(): Double", "Parses string as floating-point Double."},
	{"toDoubleOpt", true, "()", "Option[Double]", "def toDoubleOpt(): Option[Double]", "Safely parses string as Double, returning Some(d) or None."},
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
	{"tail", false, "", "List[T]", "def tail: List[T]", "Returns all elements after the first."},
	{"take", true, "(n: Int)", "List[T]", "def take(n: Int): List[T]", "Returns up to the first n elements."},
	{"drop", true, "(n: Int)", "List[T]", "def drop(n: Int): List[T]", "Returns remaining elements after skipping the first n."},
	{"slice", true, "(from: Int, until: Int)", "List[T]", "def slice(from: Int, until: Int): List[T]", "Extracts elements in index range [from, until)."},
	{"reverse", false, "", "List[T]", "def reverse: List[T]", "Returns a new sequence with elements in reverse order."},
	{"contains", true, "(elem: T)", "Boolean", "def contains(elem: T): Boolean", "Returns true if elem is structurally equal to any element."},
	{"indexOf", true, "(elem: T)", "Int", "def indexOf(elem: T): Int", "Returns index of first matching element, or -1."},
	{"map", true, "(fn: T => U)", "List[U]", "def map[U](fn: T => U): List[U]", "Transforms every element using fn."},
	{"flatMap", true, "(fn: T => Seq[U])", "List[U]", "def flatMap[U](fn: T => Seq[U]): List[U]", "Maps fn over elements and concatenates the resulting sequences."},
	{"filter", true, "(pred: T => Boolean)", "List[T]", "def filter(pred: T => Boolean): List[T]", "Retains elements satisfying pred."},
	{"filterNot", true, "(pred: T => Boolean)", "List[T]", "def filterNot(pred: T => Boolean): List[T]", "Retains elements for which pred returns false."},
	{"find", true, "(pred: T => Boolean)", "Option[T]", "def find(pred: T => Boolean): Option[T]", "Returns Some(first) element matching pred, or None."},
	{"exists", true, "(pred: T => Boolean)", "Boolean", "def exists(pred: T => Boolean): Boolean", "Returns true if at least one element satisfies pred."},
	{"forall", true, "(pred: T => Boolean)", "Boolean", "def forall(pred: T => Boolean): Boolean", "Returns true if every element satisfies pred."},
	{"count", true, "(pred: T => Boolean)", "Int", "def count(pred: T => Boolean): Int", "Counts elements satisfying pred."},
	{"foldLeft", true, "(init: U, op: (U, T) => U)", "U", "def foldLeft[U](init: U, op: (U, T) => U): U", "Left-associative fold starting from accumulator init."},
	{"foldRight", true, "(init: U, op: (T, U) => U)", "U", "def foldRight[U](init: U, op: (T, U) => U): U", "Right-associative fold ending with accumulator init."},
	{"reduce", true, "(op: (T, T) => T)", "T", "def reduce(op: (T, T) => T): T", "Reduces non-empty sequence using binary operator op."},
	{"foreach", true, "(fn: T => Unit)", "Unit", "def foreach(fn: T => Unit): Unit", "Applies fn to each element for side effects."},
	{"zip", true, "(other: Seq[U])", "List[(T, U)]", "def zip[U](other: Seq[U]): List[(T, U)]", "Pairs elements with corresponding elements of other."},
	{"zipWithIndex", false, "", "List[(T, Int)]", "def zipWithIndex: List[(T, Int)]", "Pairs each element with its 0-based index."},
	{"mkString", true, "(sep: String = \"\")", "String", "def mkString(sep: String = \"\"): String", "Formats all elements separated by sep (or (start, sep, end))."},
	{"sorted", false, "", "List[T]", "def sorted: List[T]", "Returns elements sorted in natural ascending order."},
	{"sortBy", true, "(keyFn: T => K)", "List[T]", "def sortBy[K](keyFn: T => K): List[T]", "Sorts elements by comparing keyFn(elem)."},
	{"sortWith", true, "(lt: (T, T) => Boolean)", "List[T]", "def sortWith(lt: (T, T) => Boolean): List[T]", "Sorts elements using custom strict-less-than comparator lt."},
	{"distinct", false, "", "List[T]", "def distinct: List[T]", "Removes duplicate elements while preserving first-seen order."},
	{"groupBy", true, "(keyFn: T => K)", "Map[K, List[T]]", "def groupBy[K](keyFn: T => K): Map[K, List[T]]", "Groups elements into a Map keyed by keyFn(elem)."},
	{"partition", true, "(pred: T => Boolean)", "(List[T], List[T])", "def partition(pred: T => Boolean): (List[T], List[T])", "Splits sequence into (matching, nonMatching) lists."},
	{"sum", false, "", "T", "def sum: T", "Sums numeric elements in the sequence."},
	{"toList", false, "", "List[T]", "def toList: List[T]", "Converts sequence into an immutable List[T]."},
	{"toArray", false, "", "Array[T]", "def toArray: Array[T]", "Copies sequence into a contiguous Array[T]."},
	{"iterator", false, "", "Iterator[T]", "def iterator: Iterator[T]", "Returns a lazy O(1)-memory Iterator[T] over this sequence."},
	{"view", false, "", "Iterator[T]", "def view: Iterator[T]", "Returns a lazy streaming view (Iterator[T]) over this sequence."},
	{"concat", true, "(other: Seq[T])", "List[T]", "def concat(other: Iterable[T]): Seq[T]", "Concatenates this sequence with other (also available as ++)."},
}

ARRAY_BUFFER_EXTRA_MEMBERS := [?]StdMemberInfo{
	{"append", true, "(elem: T)", "Unit", "def append(elem: T): Unit", "Appends elem to the end of the ArrayBuffer."},
	{"push", true, "(elem: T)", "Unit", "def push(elem: T): Unit", "Appends elem to the end of the ArrayBuffer."},
	{"pop", true, "()", "T", "def pop(): T", "Removes and returns the last element."},
	{"insert", true, "(index: Int, elem: T)", "Unit", "def insert(index: Int, elem: T): Unit", "Inserts elem at index, shifting subsequent elements."},
	{"removeAt", true, "(index: Int)", "T", "def removeAt(index: Int): T", "Removes and returns the element at index."},
	{"clear", true, "()", "Unit", "def clear(): Unit", "Removes all elements from the ArrayBuffer."},
}

OPTION_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"isDefined", false, "", "Boolean", "def isDefined: Boolean", "Returns true if this Option is Some(_)."},
	{"isEmpty", false, "", "Boolean", "def isEmpty: Boolean", "Returns true if this Option is None."},
	{"nonEmpty", false, "", "Boolean", "def nonEmpty: Boolean", "Returns true if this Option is Some(_)."},
	{"get", true, "()", "T", "def get(): T", "Unwraps Some(v) or panics on None."},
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
	{"toUtf8", true, "()", "Result[String, String]", "def toUtf8(): Result[String, String]", "Validates and decodes UTF-8 bytes into a String."},
	{"toHex", true, "()", "String", "def toHex(): String", "Encodes bytes as a lowercase hexadecimal String."},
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
	{"groups", false, "", "List[Option[String]]", "val groups: List[Option[String]]", "Captured sub-groups ($1..$N) as Option[String] values."},
	{"group", true, "(idx: Int)", "Option[String]", "def group(idx: Int): Option[String]", "Returns capture group idx (0 for whole match), or None."},
}

DATETIME_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"year", false, "", "Int", "def year: Int", "4-digit UTC calendar year."},
	{"month", false, "", "Int", "def month: Int", "UTC calendar month (1..12)."},
	{"day", false, "", "Int", "def day: Int", "UTC day of month (1..31)."},
	{"hour", false, "", "Int", "def hour: Int", "UTC hour (0..23)."},
	{"minute", false, "", "Int", "def minute: Int", "UTC minute (0..59)."},
	{"second", false, "", "Int", "def second: Int", "UTC second (0..59)."},
	{"millisecond", false, "", "Int", "def millisecond: Int", "UTC millisecond (0..999)."},
	{"epochMillis", false, "", "Int", "def epochMillis: Int", "Milliseconds since 1970-01-01T00:00:00Z."},
	{"epochSeconds", false, "", "Int", "def epochSeconds: Int", "Whole seconds since 1970-01-01T00:00:00Z."},
	{"dayOfWeek", false, "", "Int", "def dayOfWeek: Int", "ISO day of week (1 = Monday .. 7 = Sunday)."},
	{"toIsoString", true, "()", "String", "def toIsoString(): String", "Formats DateTime as ISO-8601 UTC string."},
	{"format", true, "(pattern: String)", "String", "def format(pattern: String): String", "Formats DateTime using strftime/date tokens (e.g. \"%Y-%m-%d\")."},
	{"addMillis", true, "(delta: Int)", "DateTime", "def addMillis(delta: Int): DateTime", "Returns a new DateTime shifted by delta milliseconds."},
	{"addSeconds", true, "(delta: Int)", "DateTime", "def addSeconds(delta: Int): DateTime", "Returns a new DateTime shifted by delta seconds."},
	{"addDays", true, "(delta: Int)", "DateTime", "def addDays(delta: Int): DateTime", "Returns a new DateTime shifted by delta days."},
}

PROCESS_RESULT_MEMBERS := [?]StdMemberInfo{
	{"exitCode", false, "", "Int", "val exitCode: Int", "Process exit status code (0 typically indicates success)."},
	{"stdout", false, "", "String", "val stdout: String", "Captured standard output text."},
	{"stderr", false, "", "String", "val stderr: String", "Captured standard error text."},
	{"ok", false, "", "Boolean", "def ok: Boolean", "True when exitCode == 0."},
}

CHILD_PROCESS_MEMBERS := [?]StdMemberInfo{
	{"pid", false, "", "Int", "def pid: Int", "Operating system process ID of the spawned child."},
	{"wait", true, "()", "Result[ProcessResult, IoError]", "def wait(): Result[ProcessResult, IoError]", "Waits for child exit and collects remaining output."},
	{"tryWait", true, "()", "Result[Option[Int], IoError]", "def tryWait(): Result[Option[Int], IoError]", "Polls child exit code without blocking."},
	{"kill", true, "()", "Result[Unit, IoError]", "def kill(): Result[Unit, IoError]", "Terminates the child process."},
	{"writeStdin", true, "(data: String)", "Result[Int, IoError]", "def writeStdin(data: String): Result[Int, IoError]", "Writes UTF-8 text to the child's piped stdin."},
	{"closeStdin", true, "()", "Result[Unit, IoError]", "def closeStdin(): Result[Unit, IoError]", "Closes the child's piped stdin stream."},
	{"readStdoutLine", true, "()", "Result[Option[String], IoError]", "def readStdoutLine(): Result[Option[String], IoError]", "Reads one line from the child's piped stdout."},
}

NUMERIC_INSTANCE_MEMBERS := [?]StdMemberInfo{
	{"abs", false, "", "Int", "def abs: T", "Absolute value of this number."},
	{"toInt", false, "", "Int", "def toInt: Int", "Converts numeric value to 64-bit Int."},
	{"toDouble", false, "", "Double", "def toDouble: Double", "Converts numeric value to 64-bit Double."},
	{"toChar", false, "", "Char", "def toChar: Char", "Converts Unicode code point to Char."},
	{"toString", true, "()", "String", "def toString(): String", "Formats number as decimal String."},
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
	{"of", true, "(elems: T...)", "Iterator[T]", "def of[T](elems: T...): Iterator[T]", "Creates a lazy Iterator[T] over the given elements."},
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
	case "Path":          return PATH_MODULE_MEMBERS[:]
	case "Math":          return MATH_MODULE_MEMBERS[:]
	case "Sys":           return SYS_MODULE_MEMBERS[:]
	case "Process":       return PROCESS_MODULE_MEMBERS[:]
	case "Time":          return TIME_MODULE_MEMBERS[:]
	case "DateTime":      return DATETIME_MODULE_MEMBERS[:]
	case "Regex":         return REGEX_MODULE_MEMBERS[:]
	case "Bytes":         return BYTES_MODULE_MEMBERS[:]
	case "StringBuilder": return STRING_BUILDER_MODULE_MEMBERS[:]
	case "Assert":        return ASSERT_MODULE_MEMBERS[:]
	case "StdIn", "StdOut", "StdErr", "Console":
		return IO_STREAM_MEMBERS[:]
	case "Iterator", "View":
		return ITERATOR_MODULE_MEMBERS[:]
	case "Ordering":
		return ORDERING_MODULE_MEMBERS[:]
	case "List", "Array", "ArrayBuffer", "Deque", "PriorityQueue", "Map", "MutableMap", "Set", "MutableSet":
		return COLLECTION_FACTORY_MEMBERS[:]
	}
	return nil
}

get_stdlib_instance_members :: proc(type_head: string) -> []StdMemberInfo {
	switch type_head {
	case "String":
		return STRING_INSTANCE_MEMBERS[:]
	case "List", "Array", "Seq":
		return SEQ_INSTANCE_MEMBERS[:]
	case "ArrayBuffer":
		return SEQ_INSTANCE_MEMBERS[:]
	case "Option":
		return OPTION_INSTANCE_MEMBERS[:]
	case "Iterator", "View":
		return ITERATOR_INSTANCE_MEMBERS[:]
	case "Ordering":
		return ORDERING_INSTANCE_MEMBERS[:]
	case "Result":
		return RESULT_INSTANCE_MEMBERS[:]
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
	case "Regex":
		return REGEX_INSTANCE_MEMBERS[:]
	case "RegexMatch":
		return REGEX_MATCH_INSTANCE_MEMBERS[:]
	case "DateTime":
		return DATETIME_INSTANCE_MEMBERS[:]
	case "ProcessResult":
		return PROCESS_RESULT_MEMBERS[:]
	case "ChildProcess":
		return CHILD_PROCESS_MEMBERS[:]
	case "Int", "Long", "Short", "Byte", "Double", "Float":
		return NUMERIC_INSTANCE_MEMBERS[:]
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
