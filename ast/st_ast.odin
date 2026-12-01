package ast

import "core:mem"

StType :: union {
	StNamedType,
	StFuncType,
}

StNamedType :: struct {
	Name:     string,
	TypeArgs: []^StType,
}

StFuncType :: struct {
	ParamTypes: []^StType,
	ReturnType: ^StType,
}

StParam :: struct {
	Name:  string,
	Type:  ^StType,
	IsVal: bool,
	IsVar: bool,
}

StFieldDecl :: struct {
	Name:      string,
	IsVar:     bool,
	IsPrivate: bool,
	Type:      ^StType,
	Init:      ^StExpr,
}

StMethodDecl :: struct {
	Name:       string,
	IsPrivate:  bool,
	IsMain:     bool,
	HasParens:  bool,
	Params:     []StParam,
	ReturnType: ^StType,
	Body:       ^StExpr,
}

StClassDecl :: struct {
	Name:      string,
	IsPrivate: bool,
	Params:    []StParam,
	Fields:    []StFieldDecl,
	Methods:   []StMethodDecl,
}

StObjectDecl :: struct {
	Name:      string,
	IsPrivate: bool,
	Fields:    []StFieldDecl,
	Methods:   []StMethodDecl,
}

StEnumCase :: struct {
	Name:      string,
	Params:    []StParam,
	HasParens: bool,
}

StEnumDecl :: struct {
	Name:      string,
	IsPrivate: bool,
	Cases:     []StEnumCase,
}

StImportDecl :: struct {
	Path:    string, // e.g. "graph", "../graph", "shared/math"
	Alias:   string, // optional alias, e.g. `import g "graph"` -> "g"
	IsUsing: bool,   // Odin-style `using import "graph"`
	Line:    int,
}

StTopExpr :: struct {
	Expr: ^StExpr,
}

StTopDecl :: union {
	StClassDecl,
	StObjectDecl,
	StEnumDecl,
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
	StExprStmt,
}

StValVarStmt :: struct {
	Name:  string,
	IsVar: bool,
	Type:  ^StType,
	Init:  ^StExpr,
}

StLocalDefStmt :: struct {
	Method: StMethodDecl,
}

StExprStmt :: struct {
	Expr: ^StExpr,
}

StPattern :: union {
	StVariantPattern,
	StWildcardPattern,
	StLitPattern,
}

StVariantPattern :: struct {
	EnumName:  string,
	TagName:   string,
	Bindings:  []string,
	HasParens: bool,
}

StWildcardPattern :: struct {
	Name: string,
}

StLitPattern :: struct {
	Lit: ^StExpr,
}

StMatchCase :: struct {
	Pattern: StPattern,
	Body:    ^StExpr,
}

StExpr :: union {
	StIntLit,
	StFloatLit,
	StBoolLit,
	StCharLit,
	StStringLit,
	StNilLit,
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
	StReturn,
	StBlock,
}

StIntLit :: struct {
	Value: i64,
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
	Object: ^StExpr,
	Member: string,
}

StCall :: struct {
	Callee: ^StExpr,
	Args:   []^StExpr,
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

StFor :: struct {
	VarName:    string,
	Collection: ^StExpr,
	Body:       ^StExpr,
}

StMatch :: struct {
	Scrutinee: ^StExpr,
	Cases:     []StMatchCase,
}

StLambda :: struct {
	Params: []string,
	Body:   ^StExpr,
}

StComptime :: struct {
	Body: ^StExpr,
}

StReturn :: struct {
	Value: ^StExpr,
}

StBlock :: struct {
	Stmts: []StStmt,
}

box_st_expr :: proc(val: StExpr, arena: mem.Allocator) -> ^StExpr {
	res := new(StExpr, arena)
	res^ = val
	return res
}

box_st_type :: proc(val: StType, arena: mem.Allocator) -> ^StType {
	res := new(StType, arena)
	res^ = val
	return res
}
