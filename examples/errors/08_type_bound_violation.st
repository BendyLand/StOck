// Error Showcase 08: Unsatisfied generic type bound (`[T <: Comparable]`)
// Run: ./stock examples/errors/08_type_bound_violation.st

case class SessionToken(tokenId: String, expiresAt: Long)

def maxElement[T <: Comparable](items: List[T]): Option[T] =
	if items.isEmpty then None
	else Some(items.sorted.last)

@main def run(): Unit =
	val tokens = List(
		SessionToken("tok_a", 1700000100L),
		SessionToken("tok_b", 1700000200L)
	)
	println(maxElement(tokens))
