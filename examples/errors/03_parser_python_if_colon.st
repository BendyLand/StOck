// Error Showcase 03: Python-style ':' after `if` condition instead of `then`
// Run: ./stock examples/errors/03_parser_python_if_colon.st
//
// Other common syntax mistakes to try:
//   def double(n: Int): Int          // missing `=` before indented body
//       n * 2
//   match status:                    // prefix `match x:` instead of `x match`

def grade(score: Int): String =
	if score >= 90:
		"A"
	else
		"B"

println(grade(94))
