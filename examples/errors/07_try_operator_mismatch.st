// Error Showcase 07: Mixing `Option[T]?` inside a function returning `Result[T, E]`
// Run: ./stock examples/errors/07_try_operator_mismatch.st
//
// Also try: using `?` at the top level outside any function, or mismatching Result error types `E`.

def parsePortConfig(rawPort: String): Result[Int, String] =
	val port = rawPort.toIntOpt? // `.toIntOpt` returns Option[Int], while function returns Result[Int, String]!
	if port >= 1 && port <= 65535 then Ok(port)
	else Err(s"Port out of range: $port")

@main def run(): Unit =
	println(parsePortConfig("8080"))
