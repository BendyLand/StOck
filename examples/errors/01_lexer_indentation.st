// Error Showcase 01: Mixed tabs and spaces / mismatched unindent in an indented block
// Run: ./stock examples/errors/01_lexer_indentation.st

def classifyTemp(celsius: Int): String =
	if celsius < 0 then
		val label = "freezing"
	    label // <-- 1 tab + 4 spaces mixed on the same line
	else
		"above freezing"

println(classifyTemp(-4))
