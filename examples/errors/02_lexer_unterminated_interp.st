// Error Showcase 02: Unterminated `${...}` expression inside an interpolated string
// Run: ./stock examples/errors/02_lexer_unterminated_interp.st
//
// Other lexer mistakes to try:
//   val badEsc = "\u12G4"
//   val badCh  = ''

val user = "Ada"
val items = List("apple", "pear", "plum")
val msg = s"Hello $user, you have ${items.length items in your cart"
println(msg)
