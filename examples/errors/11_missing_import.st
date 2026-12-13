// Error Showcase 11: Importing a non-existent package path (`loader_error`)
// Run: ./stock examples/errors/11_missing_import.st

import "telemetry/exporters"

@main def run(): Unit =
	println("Started service")
