// Error Showcase 04: Unclosed '(' delimiter spanning multiple lines
// Run: ./stock examples/errors/04_parser_unclosed_paren.st

case class Metric(name: String, value: Double, tags: List[String])

@main def run(): Unit =
	val m = Metric(
		"http.latency_ms",
		42.7,
		List("env:prod", "region:us-east"
	println(m)
