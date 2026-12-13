// Error Showcase 06: Type mismatch in call argument (plus arity & return-type variants)
// Run: ./stock examples/errors/06_type_mismatch_and_arity.st

case class Invoice(id: String, cents: Int)

def applyDiscount(inv: Invoice, rate: Double, minCents: Int): Invoice =
	val discounted = (inv.cents.toDouble * (1.0 - rate)).toInt
	val finalCents = if discounted < minCents then minCents else discounted
	inv.copy(cents = finalCents)

// Variant B (return type mismatch): uncomment below
// def badTotal(a: Int, b: Int): Int =
// 	(a + b).toDouble * 1.08

@main def run(): Unit =
	val inv = Invoice("INV-104", 5000)
	// Variant C (arity mismatch): try `applyDiscount(inv)`
	val updated = applyDiscount(inv, "15%", 1000)
	println(updated)
