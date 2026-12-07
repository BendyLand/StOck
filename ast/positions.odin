package ast

// ============================================================================
// Source Positions for Diagnostics
// ============================================================================
//
// AST nodes do not embed positions; instead the parser records a 1-based
// (line, col) for every boxed expression/pattern in a side table keyed by node
// address. Compound expressions inherit the position of their leading operand
// (e.g. a call points at its callee, a binary expression at its left operand),
// so diagnostics land on the start of the construct rather than its last token.

SrcPos :: struct {
	line: int,
	col:  int,
}

@(thread_local) last_token_pos: SrcPos
@(thread_local) node_positions: map[rawptr]SrcPos

record_node_pos :: proc(node: rawptr, pos: SrcPos) {
	if node == nil || pos.line <= 0 {
		return
	}
	node_positions[node] = pos
}

node_pos :: proc(node: rawptr) -> (SrcPos, bool) {
	if node == nil {
		return {}, false
	}
	p, ok := node_positions[node]
	return p, ok
}

// Leading operand whose position best describes `e`, if any.
leading_child :: proc(e: StExpr) -> ^StExpr {
	#partial switch v in e {
	case StCall:
		return v.Callee
	case StBinary:
		return v.Left
	case StAssign:
		return v.Target
	case StMatch:
		return v.Scrutinee
	case StRange:
		return v.Start
	case StIf:
		return v.Cond
	case StWhile:
		return v.Cond
	case StTupleExpr:
		if len(v.Elems) > 0 do return v.Elems[0]
	}
	return nil
}

free_node_positions :: proc() {
	delete(node_positions)
	node_positions = {}
	last_token_pos = {}
}
