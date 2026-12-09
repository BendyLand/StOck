enum TokType:
	case Num, Ident, Plus, Minus, Star, Slash, Caret, LParen, RParen, Eof

class Tok(val kind: TokType, val text: String)

class Lexer(val input: String):
	private var pos: Int = 0
	private val len: Int = input.length

	private def ch: Char =
		if pos >= len then '\u0000' else input.charAt(pos)

	def next(): Tok =
		while pos < len && ch == ' ' do
			pos += 1

		if pos >= len then
			Tok(TokType.Eof, "")
		else
			val c = ch
			if c >= '0' && c <= '9' then
				val start = pos
				while pos < len && ch >= '0' && ch <= '9' do
					pos += 1
				Tok(TokType.Num, input.substring(start, pos))
			else if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') then
				val start = pos
				while pos < len && ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')) do
					pos += 1
				Tok(TokType.Ident, input.substring(start, pos))
			else
				pos += 1
				if c == '+' then Tok(TokType.Plus, "+")
				else if c == '-' then Tok(TokType.Minus, "-")
				else if c == '*' then Tok(TokType.Star, "*")
				else if c == '/' then Tok(TokType.Slash, "/")
				else if c == '^' then Tok(TokType.Caret, "^")
				else if c == '(' then Tok(TokType.LParen, "(")
				else Tok(TokType.RParen, ")")

class PrattParser(val lexer: Lexer, val lookupVar: String => Int):
	private var current: Tok = lexer.next()

	private def consume(): Tok =
		val prev = current
		current = lexer.next()
		prev

	private def bindingPower(kind: TokType): Int =
		kind match
			case TokType.Plus  => 10
			case TokType.Minus => 10
			case TokType.Star  => 20
			case TokType.Slash => 20
			case TokType.Caret => 30
			case _             => 0

	private def parseInt(text: String): Int =
		var acc = 0
		var i = 0
		while i < text.length do
			val digit = text.charAt(i) - '0'
			acc = acc * 10 + digit
			i += 1
		acc

	private def intPow(base: Int, exp: Int): Int =
		var result = 1
		var e = exp
		while e > 0 do
			result = result * base
			e -= 1
		result

	def parseExpr(minBp: Int): Int =
		val prefixTok = consume()
		var lhs = prefixTok.kind match
			case TokType.Num =>
				parseInt(prefixTok.text)
			case TokType.Ident =>
				lookupVar(prefixTok.text)
			case TokType.Minus =>
				-parseExpr(25)
			case TokType.LParen =>
				val inner = parseExpr(0)
				consume() // consume RParen
				inner
			case _ =>
				0

		var keepLooping = true
		while keepLooping do
			val opKind = current.kind
			val lbp = bindingPower(opKind)
			if lbp == 0 || lbp <= minBp then
				keepLooping = false
			else
				consume()
				// Caret (^) is right-associative, so pass lbp - 1
				val rbp = if opKind == TokType.Caret then lbp - 1 else lbp
				val rhs = parseExpr(rbp)
				lhs = opKind match
					case TokType.Plus  => lhs + rhs
					case TokType.Minus => lhs - rhs
					case TokType.Star  => lhs * rhs
					case TokType.Slash => lhs / rhs
					case TokType.Caret => intPow(lhs, rhs)
					case _             => lhs

		lhs

@main def runPratt(): Unit =
	val env: String => Int = name =>
		if name == "x" then 3
		else if name == "y" then 4
		else 1

	val samples: List[String] =
		"2 + 3 * 4 - 5" ::
		"2 ^ 3 ^ 2" ::
		"-x ^ 2 + y * (10 - 3)" ::
		"(x + y) * (y - x) + 100 / (2 * 5)" ::
		Nil

	for src <- samples do
		val parser = PrattParser(Lexer(src), env)
		val value = parser.parseExpr(0)
		println(s"$src => $value")
