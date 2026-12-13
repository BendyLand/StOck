// Error Showcase 05: Typo in a local variable / function identifier
// Run: ./stock examples/errors/05_undefined_ident_typo.st
//
// Also try commenting line 12 and uncommenting line 13 for a function-call typo:

def computeSubtotal(unitPrice: Double, quantity: Int): Double =
	val lineTotal = unitPrice * quantity.toDouble
	val serviceFee = 2.50
	lineTotla + serviceFee
	// computeSubtotla(unitPrice, quantity)

println(computeSubtotal(19.99, 3))
