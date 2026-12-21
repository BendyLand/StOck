package ast

import "core:mem"

StType :: union {
	StNamedType,
	StFuncType,
	StTupleType,
}

StNamedType :: struct {
	Name:     string,
	TypeArgs: []^StType,
	NameSpan: ByteSpan,
}

StFuncType :: struct {
	ParamTypes: []^StType,
	ReturnType: ^StType,
}

StTupleType :: struct {
	ElemTypes: []^StType,
}

StTypeBound :: struct {
	Param: string,
	Bound: ^StType,
}

StParam :: struct {
	Name:     string,
	Type:     ^StType,
	Default:  ^StExpr,
	IsVal:    bool,
	IsVar:    bool,
	IsVararg: bool,
	NameSpan: ByteSpan,
	Span:     ByteSpan,
}

StFieldDecl :: struct {
	Name:      string,
	Pattern:   ^StPattern,
	IsVar:     bool,
	IsPrivate: bool,
	Type:      ^StType,
	Init:      ^StExpr,
	NameSpan:  ByteSpan,
	Span:      ByteSpan,
}

StMethodDecl :: struct {
	Name:       string,
	IsPrivate:  bool,
	IsOverride: bool,
	IsMain:     bool,
	IsTest:     bool,
	IsTailRec:  bool,
	TestLabel:  string,
	HasParens:  bool,
	TypeParams: []string,
	TypeBounds: []StTypeBound,
	Params:     []StParam,
	ReturnType: ^StType,
	Body:       ^StExpr, // nil for abstract trait method declarations
	NameSpan:   ByteSpan,
	Span:       ByteSpan,
}

StClassDecl :: struct {
	Name:           string,
	IsCase:         bool,
	IsPrivate:      bool,
	HasPrimaryCtor: bool,
	TypeParams:     []string,
	TypeBounds:     []StTypeBound,
	Extends:        []string,
	ExtendTypes:    []^StType,
	Params:         []StParam,
	Fields:         []StFieldDecl,
	AuxCtors:       []StMethodDecl,
	Methods:        []StMethodDecl,
	NameSpan:       ByteSpan,
	Span:           ByteSpan,
}

StTraitDecl :: struct {
	Name:        string,
	IsPrivate:   bool,
	IsSealed:    bool,
	TypeParams:  []string,
	TypeBounds: []StTypeBound,
	Extends:    []string,
	ExtendTypes: []^StType,
	Fields:     []StFieldDecl,
	Methods:    []StMethodDecl,
	NameSpan:   ByteSpan,
	Span:       ByteSpan,
}

StObjectDecl :: struct {
	Name:      string,
	IsPrivate:   bool,
	Extends:     []string,
	ExtendTypes: []^StType,
	Fields:      []StFieldDecl,
	Methods:   []StMethodDecl,
	NameSpan:  ByteSpan,
	Span:      ByteSpan,
}

StEnumCase :: struct {
	Name:      string,
	Params:    []StParam,
	HasParens: bool,
	NameSpan:  ByteSpan,
	Span:      ByteSpan,
}

StEnumDecl :: struct {
	Name:       string,
	IsPrivate:  bool,
	TypeParams: []string,
	TypeBounds:  []StTypeBound,
	Extends:     []string,
	ExtendTypes: []^StType,
	Cases:       []StEnumCase,
	Fields:     []StFieldDecl,
	Methods:    []StMethodDecl,
	NameSpan:   ByteSpan,
	Span:       ByteSpan,
}

StTypeAliasDecl :: struct {
	Name:       string,
	IsPrivate:  bool,
	TypeParams: []string,
	TypeBounds: []StTypeBound,
	Target:     ^StType,
	NameSpan:   ByteSpan,
	Span:       ByteSpan,
}

StImportSelector :: struct {
	OrigName:   string,
	LocalName:  string,
	IsWildcard: bool,
	Span:       ByteSpan,
}

StImportDecl :: struct {
	Path:      string, // e.g. "graph", "../graph", "shared/math"
	Alias:     string, // optional alias, e.g. `import g "graph"` -> "g"
	IsUsing:   bool,   // `using import "graph"` or `import pkg.*`
	Selectors: []StImportSelector,
	Line:      int,
	Col:       int,
	PathSpan:  ByteSpan,
	Span:      ByteSpan,
}

StExtensionDecl :: struct {
	IsPrivate:  bool,
	TypeParams: []string,
	TypeBounds: []StTypeBound,
	SelfParam:  StParam,
	Methods:    []StMethodDecl,
	Span:       ByteSpan,
}

StTopExpr :: struct {
	Expr: ^StExpr,
}

StTopDecl :: union {
	StClassDecl,
	StTraitDecl,
	StObjectDecl,
	StEnumDecl,
	StTypeAliasDecl,
	StExtensionDecl,
	StMethodDecl,
	StFieldDecl,
	StTopExpr,
}

StProgram :: struct {
	Filepath:    string,
	PackageName: string,
	Imports:     []StImportDecl,
	Decls:       []StTopDecl,
}

StStmt :: union {
	StValVarStmt,
	StLocalDefStmt,
	StTypeAliasStmt,
	StDeferStmt,
	StExprStmt,
}

StValVarStmt :: struct {
	Name:     string,
	Pattern:  ^StPattern,
	IsVar:    bool,
	Type:     ^StType,
	Init:     ^StExpr,
	Line:     int,
	NameSpan: ByteSpan,
	Span:     ByteSpan,
}

StLocalDefStmt :: struct {
	Method: StMethodDecl,
}

StTypeAliasStmt :: struct {
	Alias: StTypeAliasDecl,
}

StExprStmt :: struct {
	Expr: ^StExpr,
}

StDeferStmt :: struct {
	Body: ^StExpr,
}

StPattern :: union {
	StVariantPattern,
	StWildcardPattern,
	StLitPattern,
	StTuplePattern,
	StConsPattern,
	StListPattern,
	StOrPattern,
}

StVariantPattern :: struct {
	EnumName:    string,
	TagName:     string,
	SubPatterns: []StPattern,
	HasParens:   bool,
	TagSpan:     ByteSpan,
}

StWildcardPattern :: struct {
	Name:       string,
	TypeFilter: ^StType,
	NameSpan:   ByteSpan,
}

StLitPattern :: struct {
	Lit: ^StExpr,
}

StTuplePattern :: struct {
	Elems: []StPattern,
}

StConsPattern :: struct {
	Head: ^StPattern,
	Tail: ^StPattern,
}

StListPattern :: struct {
	Elems: []StPattern,
}

StOrPattern :: struct {
	Left:  ^StPattern,
	Right: ^StPattern,
}

StMatchCase :: struct {
	Pattern: StPattern,
	Guard:   ^StExpr,
	Body:    ^StExpr,
	Pos:     SrcPos, // position of the pattern (first token after `case`)
}

StExpr :: union {
	StIntLit,
	StFloatLit,
	StBoolLit,
	StCharLit,
	StStringLit,
	StNilLit,
	StNullLit,
	StTupleExpr,
	StTypeAscription,
	StRange,
	StIdent,
	StUnary,
	StBinary,
	StAssign,
	StMember,
	StCall,
	StNewArray,
	StIf,
	StWhile,
	StFor,
	StMatch,
	StLambda,
	StComptime,
	StTry,
	StReturn,
	StBreak,
	StContinue,
	StBlock,
}

StIntLit :: struct {
	Value:      i64,
	IsUnsigned: bool,
}

StFloatLit :: struct {
	Value: f64,
}

StBoolLit :: struct {
	Value: bool,
}

StCharLit :: struct {
	Value: rune,
}

StStringLit :: struct {
	Value: string,
}

StNilLit :: struct {}

StNullLit :: struct {}

StTupleExpr :: struct {
	Elems: []^StExpr,
}

StTypeAscription :: struct {
	Expr: ^StExpr,
	Type: ^StType,
}

StRange :: struct {
	Start:     ^StExpr,
	End:       ^StExpr,
	Step:      ^StExpr,
	Inclusive: bool,
}

StIdent :: struct {
	Name: string,
}

StUnary :: struct {
	Op:      string,
	Operand: ^StExpr,
}

StBinary :: struct {
	Op:    string,
	Left:  ^StExpr,
	Right: ^StExpr,
}

StAssign :: struct {
	Target: ^StExpr,
	Op:     string,
	Value:  ^StExpr,
}

StMember :: struct {
	Object:     ^StExpr,
	Member:     string,
	MemberSpan: ByteSpan,
}

StCall :: struct {
	Callee:     ^StExpr,
	TypeArgs:   []^StType,
	Args:       []^StExpr,
	ArgNames:   []string,
	ArgSpreads: []bool,
}

StNewArray :: struct {
	ElemType: ^StType,
	Size:     ^StExpr,
}

StIf :: struct {
	Cond:       ^StExpr,
	ThenBranch: ^StExpr,
	ElseBranch: ^StExpr,
}

StWhile :: struct {
	Cond: ^StExpr,
	Body: ^StExpr,
}

StForClauseKind :: enum {
	Generator,
	Guard,
	ValBind,
}

StForClause :: struct {
	Kind:     StForClauseKind,
	VarName:  string,
	Pattern:  ^StPattern,
	Type:     ^StType,
	Expr:     ^StExpr,
	NameSpan: ByteSpan,
}

StFor :: struct {
	Clauses: []StForClause,
	IsYield: bool,
	Body:    ^StExpr,
}

StMatch :: struct {
	Scrutinee: ^StExpr,
	Cases:     []StMatchCase,
}

StLambda :: struct {
	Params:     []string,
	ParamTypes: []^StType,
	Body:       ^StExpr,
}

StComptime :: struct {
	Body: ^StExpr,
}

StTry :: struct {
	Operand: ^StExpr,
}

StReturn :: struct {
	Value: ^StExpr,
}

StBreak :: struct {}

StContinue :: struct {}

StBlock :: struct {
	Stmts: []StStmt,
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
	case StTypeAscription:
		return v.Expr
	case StTupleExpr:
		if len(v.Elems) > 0 do return v.Elems[0]
	}
	return nil
}

box_st_expr :: proc(val: StExpr, arena: mem.Allocator) -> ^StExpr {
	res := new(StExpr, arena)
	res^ = val
	end_tok := last_token_pos
	pos := end_tok
	if child := leading_child(val); child != nil {
		if cp, ok := node_pos(child); ok {
			pos = cp
		}
	}
	record_node_pos(res, pos)
	start_byte := pos.byte_offset
	if m, is_mem := val.(StMember); is_mem && m.Object != nil {
		if fs, ok := node_full_span(m.Object); ok {
			start_byte = min(start_byte, fs.start)
		}
	}
	end_byte := max(pos.byte_offset + pos.byte_len, end_tok.byte_offset + end_tok.byte_len)
	if m, is_mem := val.(StMember); is_mem && m.MemberSpan.end > end_byte {
		end_byte = m.MemberSpan.end
	}
	if _, is_try := val.(StTry); is_try && end_byte > pos.byte_offset {
		pos.byte_len = end_byte - pos.byte_offset
		record_node_pos(res, pos)
	}
	record_node_full_span(res, ByteSpan{start = start_byte, end = end_byte})
	return res
}

box_st_type :: proc(val: StType, arena: mem.Allocator) -> ^StType {
	res := new(StType, arena)
	res^ = val
	record_node_pos(res, last_token_pos)
	return res
}

box_st_pattern :: proc(val: StPattern, arena: mem.Allocator) -> ^StPattern {
	res := new(StPattern, arena)
	res^ = val
	record_node_pos(res, last_token_pos)
	return res
}
