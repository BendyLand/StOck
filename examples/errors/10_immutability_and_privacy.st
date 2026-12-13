// Error Showcase 10: Reassigning an immutable `val` binding (plus `private` member variant)
// Run: ./stock examples/errors/10_immutability_and_privacy.st

class RateLimiter(val route: String, maxBurst: Int):
	private var tokens: Int = maxBurst
	def remaining: Int = tokens

@main def run(): Unit =
	val limiter = RateLimiter("/api/login", 5)
	val retryBudget = 3

	// Variant B (private field / unexposed ctor param): try `println(limiter.tokens)` or `println(limiter.maxBurst)`
	retryBudget += 1
	println(s"${limiter.route}: $retryBudget")
