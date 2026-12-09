object StringLexTorture:
	def charEscapeChecksum(): Int =
		('\u0041' - 'A') +
		('\u0039' - '0') +
		('\n' - '\u0000') +
		('\t' - '\u0000') +
		('\r' - '\u0000') +
		('\\' - '\u0000') +
		('\'' - '\u0000') +
		('\"' - '\u0000')

	def nestedInterp(base: Int): String =
		s"cost=$$${
			val extra = {
				val braceStr = "}{" // inner string with braces + line comment inside `${...}`
				/* block comment with } and " inside interpolation */
				braceStr.length * 3
			}
			s"${base + extra}_usd"
		}!"

@main def runStringsAndEscapes(): Unit =
	val esc = "a\tb\nc\\d\"e\'f"
	val fakeComments = "u://a/*b*/\"//c"
	val chCode = StringLexTorture.charEscapeChecksum()

	val nested = StringLexTorture.nestedInterp(25)

	val raw = """a\nb"c""d/*not*/"""
	val rawChecks =
		(raw.charAt(1) == '\\') &&
		(raw.charAt(4) == '"') &&
		(raw.charAt(7) == '"')

	val tag = "ok"
	val rawInterp = s"""[$tag|"${1 + 2}"|$$]"""

	println(s"Escapes: len=${esc.length}, chCode=$chCode, fakeLen=${fakeComments.length}")
	println(s"Nested interp: $nested")
	println(s"Raw strings: len=${raw.length}, checks=$rawChecks, interp=$rawInterp")
