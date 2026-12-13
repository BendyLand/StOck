// Error Showcase 09: Non-exhaustive `enum` pattern match (missing `Refunded` variant)
// Run: ./stock examples/errors/09_non_exhaustive_match.st
//
// Also try: `case OrderStatus.Shipped(carrier, trackingId) => ...` (wrong field arity!)

enum OrderStatus:
	case Pending
	case Paid(amountCents: Int)
	case Shipped(trackingCode: String)
	case Refunded(reason: String)

def statusBanner(status: OrderStatus): String =
	status match
		case OrderStatus.Pending => "Awaiting payment"
		case OrderStatus.Paid(cents) => s"Paid: $cents cents"
		case OrderStatus.Shipped(code) => s"In transit ($code)"

@main def run(): Unit =
	println(statusBanner(OrderStatus.Pending))
