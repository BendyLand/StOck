package ast

// ============================================================================
// Source Positions & Byte Spans for Diagnostics and LSP Intelligence
// ============================================================================

ByteSpan :: struct {
	start: int,
	end:   int,
}

SrcPos :: struct {
	line:        int,
	col:         int,
	byte_offset: int,
	byte_len:    int,
}

@(thread_local) last_token_pos: SrcPos
@(thread_local) node_positions: map[rawptr]SrcPos
@(thread_local) node_full_spans: map[rawptr]ByteSpan

record_node_pos :: proc(node: rawptr, pos: SrcPos) {
	if node == nil || pos.line <= 0 {
		return
	}
	node_positions[node] = pos
}

record_node_full_span :: proc(node: rawptr, span: ByteSpan) {
	if node == nil || span.end < span.start {
		return
	}
	node_full_spans[node] = span
}

node_pos :: proc(node: rawptr) -> (SrcPos, bool) {
	if node == nil {
		return {}, false
	}
	p, ok := node_positions[node]
	return p, ok
}

node_full_span :: proc(node: rawptr) -> (ByteSpan, bool) {
	if node == nil {
		return {}, false
	}
	if s, ok := node_full_spans[node]; ok {
		return s, true
	}
	if p, ok := node_positions[node]; ok && p.byte_len >= 0 {
		return ByteSpan{start = p.byte_offset, end = p.byte_offset + p.byte_len}, true
	}
	return {}, false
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
	case StTry:
		return v.Operand
	case StTupleExpr:
		if len(v.Elems) > 0 do return v.Elems[0]
	}
	return nil
}

free_node_positions :: proc() {
	delete(node_positions)
	node_positions = {}
	delete(node_full_spans)
	node_full_spans = {}
	last_token_pos = {}
}
