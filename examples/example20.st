enum Type:
	case TVar(id: Int)
	case TInt
	case TBool
	case TArrow(param: Type, ret: Type)
	case TPair(left: Type, right: Type)

class Binding(val id: Int, val target: Type)

class Equation(val lhs: Type, val rhs: Type)

enum UnifyOutcome:
	case Ok(subst: List[Binding])
	case Fail(reason: String)

object Unifier:
	def lookup(id: Int, subst: List[Binding]): Type =
		var cur = subst
		var found: Type = Type.TVar(id)
		var done = false
		while cur != Nil && !done do
			val b = cur.head
			if b.id == id then
				found = b.target
				done = true
			cur = cur.tail
		found

	def applySubst(t: Type, subst: List[Binding]): Type =
		t match
			case Type.TVar(id) =>
				val next = lookup(id, subst)
				next match
					case Type.TVar(otherId) =>
						if otherId == id then Type.TVar(id)
						else applySubst(next, subst)
					case _ =>
						applySubst(next, subst)
			case Type.TInt =>
				Type.TInt
			case Type.TBool =>
				Type.TBool
			case Type.TArrow(p, r) =>
				Type.TArrow(applySubst(p, subst), applySubst(r, subst))
			case Type.TPair(l, r) =>
				Type.TPair(applySubst(l, subst), applySubst(r, subst))

	def occursIn(id: Int, t: Type, subst: List[Binding]): Boolean =
		val resolved = applySubst(t, subst)
		resolved match
			case Type.TVar(otherId) =>
				id == otherId
			case Type.TArrow(p, r) =>
				occursIn(id, p, subst) || occursIn(id, r, subst)
			case Type.TPair(l, r) =>
				occursIn(id, l, subst) || occursIn(id, r, subst)
			case _ =>
				false

	def bindVar(id: Int, target: Type, subst: List[Binding]): UnifyOutcome =
		target match
			case Type.TVar(otherId) =>
				if id == otherId then UnifyOutcome.Ok(subst)
				else UnifyOutcome.Ok(Binding(id, target) :: subst)
			case _ =>
				if occursIn(id, target, subst) then
					UnifyOutcome.Fail("occurs")
				else
					UnifyOutcome.Ok(Binding(id, target) :: subst)

	def unifyOne(a: Type, b: Type, subst: List[Binding]): UnifyOutcome =
		val ra = applySubst(a, subst)
		val rb = applySubst(b, subst)
		ra match
			case Type.TVar(idA) =>
				bindVar(idA, rb, subst)
			case Type.TInt =>
				rb match
					case Type.TVar(idB) => bindVar(idB, ra, subst)
					case Type.TInt      => UnifyOutcome.Ok(subst)
					case _              => UnifyOutcome.Fail("mismatch")
			case Type.TBool =>
				rb match
					case Type.TVar(idB) => bindVar(idB, ra, subst)
					case Type.TBool     => UnifyOutcome.Ok(subst)
					case _              => UnifyOutcome.Fail("mismatch")
			case Type.TArrow(pa, retA) =>
				rb match
					case Type.TVar(idB) =>
						bindVar(idB, ra, subst)
					case Type.TArrow(pb, retB) =>
						unifyOne(pa, pb, subst) match
							case UnifyOutcome.Ok(s1)  => unifyOne(retA, retB, s1)
							case UnifyOutcome.Fail(e) => UnifyOutcome.Fail(e)
					case _ =>
						UnifyOutcome.Fail("mismatch")
			case Type.TPair(la, rgtA) =>
				rb match
					case Type.TVar(idB) =>
						bindVar(idB, ra, subst)
					case Type.TPair(lb, rgtB) =>
						unifyOne(la, lb, subst) match
							case UnifyOutcome.Ok(s1)  => unifyOne(rgtA, rgtB, s1)
							case UnifyOutcome.Fail(e) => UnifyOutcome.Fail(e)
					case _ =>
						UnifyOutcome.Fail("mismatch")

	def unifyAll(eqs: List[Equation], subst: List[Binding]): UnifyOutcome =
		if eqs == Nil then
			UnifyOutcome.Ok(subst)
		else
			val head = eqs.head
			unifyOne(head.lhs, head.rhs, subst) match
				case UnifyOutcome.Ok(nextSubst) =>
					unifyAll(eqs.tail, nextSubst)
				case UnifyOutcome.Fail(err) =>
					UnifyOutcome.Fail(err)

	def pickOverload(candidates: List[Type], callSite: Type, baseSubst: List[Binding]): String =
		var cur = candidates
		var answer = "none"
		var matched = false
		while cur != Nil && !matched do
			unifyOne(cur.head, callSite, baseSubst) match
				case UnifyOutcome.Ok(s) =>
					answer = format(applySubst(Type.TVar(3), s))
					matched = true
				case UnifyOutcome.Fail(_) =>
					cur = cur.tail
		answer

	def format(t: Type): String =
		t match
			case Type.TVar(id)      => s"'$id"
			case Type.TInt          => "Int"
			case Type.TBool         => "Bool"
			case Type.TArrow(p, r)  => s"(${format(p)} -> ${format(r)})"
			case Type.TPair(l, r)   => s"(${format(l)}, ${format(r)})"

@main def runUnifier(): Unit =
	// 1) ('0 -> '1) == (('2 -> Bool) -> ('2 -> Int)), plus '2 == Int
	val eqs1 =
		Equation(
			Type.TArrow(Type.TVar(0), Type.TVar(1)),
			Type.TArrow(Type.TArrow(Type.TVar(2), Type.TBool), Type.TArrow(Type.TVar(2), Type.TInt))
		) ::
		Equation(Type.TVar(2), Type.TInt) ::
		Nil

	val res1 = Unifier.unifyAll(eqs1, Nil) match
		case UnifyOutcome.Ok(s)   => Unifier.format(Unifier.applySubst(Type.TPair(Type.TVar(0), Type.TVar(1)), s))
		case UnifyOutcome.Fail(e) => s"fail:$e"

	// 2) Infinite type check: '0 == ('0 -> Int)
	val res2 = Unifier.unifyOne(Type.TVar(0), Type.TArrow(Type.TVar(0), Type.TInt), Nil) match
		case UnifyOutcome.Ok(s)   => Unifier.format(Unifier.applySubst(Type.TVar(0), s))
		case UnifyOutcome.Fail(e) => s"fail:$e"

	// 3) Overload resolution with backtracking:
	// Candidate 1: ('4 -> '4) unified with (Int -> Bool) fails AFTER binding '4 -> Int!
	// If baseSubst were mutated in-place, Candidate 2 reusing '4 would break.
	val overloads =
		Type.TPair(Type.TVar(4), Type.TVar(4)) ::
		Type.TPair(Type.TVar(4), Type.TPair(Type.TVar(4), Type.TBool)) ::
		Nil
	val targetCall = Type.TPair(Type.TInt, Type.TVar(3))
	val res3 = Unifier.pickOverload(overloads, targetCall, Nil)

	println(s"Unify 1: $res1")
	println(s"Unify 2: $res2")
	println(s"Overload fallback: $res3")
