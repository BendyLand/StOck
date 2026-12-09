enum TokenKind:
	case Identifier, Number, Symbol, EndOfInput

class Token(val kind: TokenKind, val lexeme: String, val position: Int)

class Scanner(val source: String):
	private var cursor: Int = 0
	private val length: Int = source.length

	private def isAtEnd: Boolean =
		cursor >= length

	private def peek: Char =
		if isAtEnd then '\u0000' else source.charAt(cursor)

	private def advance(): Char =
		val current = source.charAt(cursor)
		cursor += 1
		current

	private def skipWhitespace(): Unit =
		while !isAtEnd && (peek == ' ' || peek == '\t' || peek == '\n' || peek == '\r') do
			cursor += 1

	private def readWhile(predicate: Char => Boolean): String =
		val start = cursor
		while !isAtEnd && predicate(peek) do
			advance()
		source.substring(start, cursor)

	def nextToken(): Token =
		skipWhitespace()

		if isAtEnd then
			Token(TokenKind.EndOfInput, "", cursor)
		else
			val startPos = cursor
			val ch = peek

			def isAlpha(c: Char): Boolean =
				(c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'

			def isDigit(c: Char): Boolean =
				c >= '0' && c <= '9'

			if isAlpha(ch) then
				val text = readWhile(c => isAlpha(c) || isDigit(c))
				Token(TokenKind.Identifier, text, startPos)
			else if isDigit(ch) then
				val text = readWhile(isDigit)
				Token(TokenKind.Number, text, startPos)
			else
				val sym = advance().toString
				Token(TokenKind.Symbol, sym, startPos)

object ScannerRunner:
	def tokenizeAll(input: String): List[Token] =
		val scanner = Scanner(input)
		var acc: List[Token] = Nil
		var keepGoing = true

		while keepGoing do
			val tok = scanner.nextToken()
			acc = tok :: acc
			if tok.kind == TokenKind.EndOfInput then
				keepGoing = false

		acc.reverse

@main def runScanner(): Unit =
	val sample = "val x = 42 + offset_1"
	val tokens = ScannerRunner.tokenizeAll(sample)

	for tok <- tokens do
		println(s"[${tok.position}] ${tok.kind}: '${tok.lexeme}'")
