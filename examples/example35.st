enum MTok:
	case Ident(name: String)
	case IntLit(value: Int)
	case KwLet, KwRec, KwIn, KwFn, KwIf, KwThen, KwElse
	case Arrow, EqEq, Le, Eq, Plus, Minus, Star, LParen, RParen, Eof

enum MExpr:
	case Num(n: Int)
	case Sym(name: String)
	case Bin(op: Int, left: MExpr, right: MExpr)
	case IfCond(cond: MExpr, tBranch: MExpr, fBranch: MExpr)
	case Lam(param: String, body: MExpr)
	case App(fn: MExpr, arg: MExpr)
	case Let(name: String, bound: MExpr, body: MExpr)
	case LetRec(name: String, param: String, fnBody: MExpr, inBody: MExpr)

enum MEnv:
	case Empty
	case Bind(name: String, value: MVal, next: MEnv)

enum MVal:
	case VInt(n: Int)
	case VClos(param: String, body: MExpr, env: MEnv)
	case VRecClos(selfName: String, param: String, body: MExpr, env: MEnv)

class MLexer(val src: String):
	private var pos: Int = 0
	private val len: Int = src.length

	private def ch: Char =
		if pos >= len then '\u0000' else src.charAt(pos)

	private def skipIgnorable(): Unit =
		var skipping = true
		while skipping && pos < len do
			if ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' then
				pos += 1
			else if pos + 1 < len && ch == '/' && src.charAt(pos + 1) == '*' then
				pos += 2
				var closed = false
				while pos + 1 < len && !closed do
					if src.charAt(pos) == '*' && src.charAt(pos + 1) == '/' then
						pos += 2
						closed = true
					else
						pos += 1
			else
				skipping = false

	def nextTok(): MTok =
		skipIgnorable()
		if pos >= len then
			MTok.Eof
		else
			val c = ch
			if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' then
				val start = pos
				while pos < len && ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_') do
					pos += 1
				val word = src.substring(start, pos)
				if word == "let" then MTok.KwLet
				else if word == "rec" then MTok.KwRec
				else if word == "in" then MTok.KwIn
				else if word == "fn" then MTok.KwFn
				else if word == "if" then MTok.KwIf
				else if word == "then" then MTok.KwThen
				else if word == "else" then MTok.KwElse
				else MTok.Ident(word)
			else if c >= '0' && c <= '9' then
				var acc = 0
				while pos < len && ch >= '0' && ch <= '9' do
					acc = acc * 10 + (ch - '0')
					pos += 1
				MTok.IntLit(acc)
			else
				pos += 1
				if c == '-' then
					if pos < len && ch == '>' then
						pos += 1
						MTok.Arrow
					else
						MTok.Minus
				else if c == '=' then
					if pos < len && ch == '=' then
						pos += 1
						MTok.EqEq
					else
						MTok.Eq
				else if c == '<' then
					if pos < len && ch == '=' then
						pos += 1
					MTok.Le
				else if c == '+' then MTok.Plus
				else if c == '*' then MTok.Star
				else if c == '(' then MTok.LParen
				else MTok.RParen

class MParser(val lexer: MLexer):
	private var cur: MTok = lexer.nextTok()

	private def advance(): MTok =
		val prev = cur
		cur = lexer.nextTok()
		prev

	private def expectIdent(): String =
		advance() match
			case MTok.Ident(s) => s
			case _             => "?"

	private def canStartAtom(t: MTok): Boolean =
		t match
			case MTok.Ident(_)  => true
			case MTok.IntLit(_) => true
			case MTok.LParen    => true
			case _              => false

	def parseExpr(): MExpr =
		cur match
			case MTok.KwLet =>
				advance()
				cur match
					case MTok.KwRec =>
						advance()
						val fnName = expectIdent()
						val param = expectIdent()
						advance() // '='
						val fnBody = parseExpr()
						advance() // 'in'
						val inBody = parseExpr()
						MExpr.LetRec(fnName, param, fnBody, inBody)
					case _ =>
						val name = expectIdent()
						advance() // '='
						val bound = parseExpr()
						advance() // 'in'
						val body = parseExpr()
						MExpr.Let(name, bound, body)
			case MTok.KwFn =>
				advance()
				val param = expectIdent()
				advance() // '->'
				val body = parseExpr()
				MExpr.Lam(param, body)
			case MTok.KwIf =>
				advance()
				val cond = parseExpr()
				advance() // 'then'
				val tBr = parseExpr()
				advance() // 'else'
				val fBr = parseExpr()
				MExpr.IfCond(cond, tBr, fBr)
			case _ =>
				parseCmp()

	private def parseCmp(): MExpr =
		val left = parseAdd()
		cur match
			case MTok.EqEq =>
				advance()
				MExpr.Bin(4, left, parseAdd())
			case MTok.Le =>
				advance()
				MExpr.Bin(5, left, parseAdd())
			case _ =>
				left

	private def parseAdd(): MExpr =
		var acc = parseMul()
		var loop = true
		while loop do
			cur match
				case MTok.Plus =>
					advance()
					acc = MExpr.Bin(1, acc, parseMul())
				case MTok.Minus =>
					advance()
					acc = MExpr.Bin(2, acc, parseMul())
				case _ =>
					loop = false
		acc

	private def parseMul(): MExpr =
		var acc = parseApp()
		var loop = true
		while loop do
			cur match
				case MTok.Star =>
					advance()
					acc = MExpr.Bin(3, acc, parseApp())
				case _ =>
					loop = false
		acc

	private def parseApp(): MExpr =
		var lhs = parseAtom()
		while canStartAtom(cur) do
			val arg = parseAtom()
			lhs = MExpr.App(lhs, arg)
		lhs

	private def parseAtom(): MExpr =
		advance() match
			case MTok.IntLit(n) => MExpr.Num(n)
			case MTok.Ident(s)  => MExpr.Sym(s)
			case MTok.LParen =>
				val inner = parseExpr()
				advance() // ')'
				inner
			case _ =>
				MExpr.Num(0)

object MEval:
	def lookup(name: String, env: MEnv): MVal =
		env match
			case MEnv.Empty =>
				MVal.VInt(0)
			case MEnv.Bind(k, v, next) =>
				if k == name then v else lookup(name, next)

	def asInt(v: MVal): Int =
		v match
			case MVal.VInt(n) => n
			case _            => 0

	def eval(expr: MExpr, env: MEnv): MVal =
		expr match
			case MExpr.Num(n) =>
				MVal.VInt(n)
			case MExpr.Sym(name) =>
				lookup(name, env)
			case MExpr.Bin(op, l, r) =>
				val a = asInt(eval(l, env))
				val b = asInt(eval(r, env))
				val res =
					if op == 1 then a + b
					else if op == 2 then a - b
					else if op == 3 then a * b
					else if op == 4 then (if a == b then 1 else 0)
					else (if a <= b then 1 else 0)
				MVal.VInt(res)
			case MExpr.IfCond(c, tBr, fBr) =>
				if asInt(eval(c, env)) != 0 then eval(tBr, env)
				else eval(fBr, env)
			case MExpr.Lam(param, body) =>
				MVal.VClos(param, body, env)
			case MExpr.App(fnExpr, argExpr) =>
				val fnVal = eval(fnExpr, env)
				val argVal = eval(argExpr, env)
				applyFn(fnVal, argVal)
			case MExpr.Let(name, bound, body) =>
				val bVal = eval(bound, env)
				eval(body, MEnv.Bind(name, bVal, env))
			case MExpr.LetRec(name, param, fnBody, inBody) =>
				val recClos = MVal.VRecClos(name, param, fnBody, env)
				eval(inBody, MEnv.Bind(name, recClos, env))

	def applyFn(fnVal: MVal, argVal: MVal): MVal =
		fnVal match
			case MVal.VClos(param, body, closedEnv) =>
				eval(body, MEnv.Bind(param, argVal, closedEnv))
			case MVal.VRecClos(selfName, param, body, closedEnv) =>
				val withSelf = MEnv.Bind(selfName, fnVal, closedEnv)
				eval(body, MEnv.Bind(param, argVal, withSelf))
			case _ =>
				MVal.VInt(0)

	def runSource(code: String): Int =
		val ast = MParser(MLexer(code)).parseExpr()
		asInt(eval(ast, MEnv.Empty))

@main def runMiniMlInterpreter(): Unit =
	val p1 = MEval.runSource(
		"let k = 10 in let add = fn a -> fn b -> a + b + k in let k = 999 in add 3 4"
	)
	val p2 = MEval.runSource(
		"/* sum 1..n */ let rec tri n = if n <= 0 then 0 else n + tri (n - 1) in tri 10"
	)
	val p3 = MEval.runSource(
		"let twice = fn f -> fn x -> f (f x) in let rec fib n = if n <= 1 then n else fib (n - 1) + fib (n - 2) in twice (fn z -> z + 1) (fib 7)"
	)

	println(s"MiniLang: lexical=$p1, recTri=$p2, hoFib=$p3")
