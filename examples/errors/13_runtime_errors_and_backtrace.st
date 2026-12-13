// Error Showcase 13: Runtime error & VM backtrace (`.unwrap` on `Err`, div-by-zero, dynamic typo)
// Run: ./stock examples/errors/13_runtime_errors_and_backtrace.st
//
// Other runtime errors to try inside `parseTimeoutMs`:
//   val boom = 1000 / 0
//   val oob  = List(10, 20)(5)
//   val dyn  = (rawValue: Any).lenght   // dynamic dispatch typo on `Any`

def parseTimeoutMs(rawValue: String): Int =
	val parsed: Result[Int, String] =
		rawValue.toIntOpt match
			case Some(ms) if ms > 0 => Ok(ms)
			case _ => Err(s"expected positive timeout in ms, got '$rawValue'")
	parsed.unwrap

def loadWorkerConfig(profile: String): Int =
	parseTimeoutMs("invalid_ms")

@main def run(): Unit =
	val timeout = loadWorkerConfig("production")
	println(s"Timeout = $timeout ms")
