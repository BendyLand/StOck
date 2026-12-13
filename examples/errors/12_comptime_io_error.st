// Error Showcase 12: Forbidden runtime filesystem I/O inside a `comptime` block
// Run: ./stock examples/errors/12_comptime_io_error.st
//
// Also try inside `comptime`: `100 / 0` or `None.unwrap`

val DEFAULT_SCHEMA: String = comptime:
	val path = Path.join("config", "schema.json")
	Fs.readString(path).getOrElse("{}")

@main def run(): Unit =
	println(DEFAULT_SCHEMA)
