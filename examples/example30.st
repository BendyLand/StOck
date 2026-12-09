object LexNumbersAndOps:
	def rangeViaDotMethod(): Int =
		var acc = 0
		for i <- 1.to(5) do
			acc += i
		for j <- 0.until(4) do
			acc += j
		acc

	def checkNegComparisons(x: Int): Boolean =
		// Must lex `<` followed by unary `-`, NOT `<-`
		(x < -5) && (x <= -10) && !(x > -2) && (x != -1)

@main def runNumericAndOpLex(): Unit =
	val dec = 1_000_000 - 999_250
	val hex = 0x1A2B_3C4D ^ 0x1A2B_0000
	val bin = (0b1101_0010 | 0b0000_1101) & 0b0111_1111
	val sci = 1.25e3 + 250.0e-1 + 2e2 + 1_00.2_5

	// Integer literal immediately followed by `.ident` (must not lex `42.` as malformed Double)
	val dotStr = 42.toString
	val dotSum = LexNumbersAndOps.rangeViaDotMethod()

	val c1 = LexNumbersAndOps.checkNegComparisons(-10)
	val c2 = LexNumbersAndOps.checkNegComparisons(-3)
	val subNeg = 20 - -7 + -3
	val maskXor = (0xFF ^ 0xF0) & 0xFF
	val shr = (0x7F00_0000 >> 24) + (-32 >> 3)

	println(s"Nums: dec=$dec, hex=$hex, bin=$bin, sci=$sci")
	println(s"Dot disambig: $dotStr:$dotSum")
	println(s"Op bounds: $c1, $c2 | subNeg=$subNeg, maskXor=$maskXor, shr=$shr")
