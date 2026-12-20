package compile

import "core:fmt"
import "core:mem"

import "../ast"
import "../heap"
import inst "../instructions"
import "../ops"
import "../types"

// ============================================================================
// Core Compiler State, Scope Types & Low-Level Bytecode Emitter
// ============================================================================

SelectiveSym :: struct {
	pkg_id:    string,
	orig_name: string,
}

SelectiveMember :: struct {
	owner_qkey: string, // e.g. "Term" or "pkg$0$codec/Packet"
	orig_name:  string,
}

FileImports :: struct {
	aliases:           map[string]string,          // local package name/alias -> target PackageUnit.id
	using_pkgs:        [dynamic]string,            // target PackageUnit.ids imported via `using import` / `import pkg.*`
	selective_syms:    map[string]SelectiveSym,    // local ident -> (target pkg_id, orig decl name)
	hidden_syms:       map[string]bool,            // "pkg_id/Name" hidden via `import pkg.{Name as _, *}`
	using_owners:      [dynamic]string,            // qualified enum/object keys imported via `import EnumOrObj.*`
	selective_members: map[string]SelectiveMember, // local ident -> (owner_qkey, case/member name)
}

make_file_imports :: proc(arena: mem.Allocator) -> FileImports {
	return FileImports {
		aliases           = make(map[string]string, allocator = arena),
		using_pkgs        = make([dynamic]string, 0, arena),
		selective_syms    = make(map[string]SelectiveSym, allocator = arena),
		hidden_syms       = make(map[string]bool, allocator = arena),
		using_owners      = make([dynamic]string, 0, arena),
		selective_members = make(map[string]SelectiveMember, allocator = arena),
	}
}

DeclSiteInfo :: struct {
	pkg_id:       string,
	filepath:     string,
	file_imports: ^FileImports,
}

RegisteredTrait :: struct {
	decl: ast.StTraitDecl,
	site: DeclSiteInfo,
}

RegisteredExtensionMethod :: struct {
	func_qkey:   string,
	func_label:  string,
	ext_tparams: []string,
	ext_tbounds: []ast.StTypeBound,
	self_param:  ast.StParam,
	recv_head:   string, // canonical type head (or "*" when SelfParam.Type is an extension type parameter)
	method:      ast.StMethodDecl,
	is_private:  bool,
	site:        DeclSiteInfo,
}

DeferredLambda :: struct {
	label:            string,
	params:           []string,
	return_type:      ^ast.StType,
	body:             ^ast.StExpr,
	captures:         []string,
	boxed_upvalues:   map[string]bool,
	enclosing_class:  string,
	enclosing_object: string,
	enclosing_enum:   string,
	has_this:         bool,
	pkg_id:           string,
	filepath:         string,
	file_imports:     ^FileImports,
	local_def:        Maybe(ast.StMethodDecl),
}

TcoKind :: enum {
	None,
	TopFunc,
	Member,
	LocalDef,
}

TcoContext :: struct {
	kind:               TcoKind,
	method_name:        string,
	display_name:       string,
	name_byte_offset:   int,
	target_qkey:        string,
	loop_label:         string,
	this_slot:          int,
	param_slots:        []int,
	param_boxed:        []bool,
	params:             []ast.StParam,
	def_site:           DeclSiteInfo,
	in_tail_pos:        bool,
	is_tailrec_ann:     bool,
	tail_call_count:    int,
	nontail_call_count: int,
	first_nontail_pos:  ast.SrcPos,
	nontail_has_defer:  bool,
}

ComptimeEvalProc :: #type proc(
	c: ^StCompiler,
	parent_fs: ^FuncScope,
	expr: ^ast.StExpr,
	must_succeed: bool,
) -> (int, bool)

StCompiler :: struct {
	emitter:             ^BytecodeEmitter,
	consts:              ^[dynamic]heap.ConstEntry,
	code_defs:           [dynamic]^inst.LabeledInstruction,
	arena:               mem.Allocator,
	classes:             map[string]ast.StClassDecl, // key = pkg_qual(pkg_id, Name)
	traits:              map[string]RegisteredTrait,
	objects:             map[string]ast.StObjectDecl,
	enum_decls:          map[string]ast.StEnumDecl,
	enums:               map[string]map[string]ast.StEnumCase,
	type_aliases:        map[string]^ast.StType,
	type_alias_decls:    map[string]ast.StTypeAliasDecl,
	top_funcs:           map[string]ast.StMethodDecl,
	top_vars:            map[string]ast.StFieldDecl,
	ext_methods:         map[string][dynamic]RegisteredExtensionMethod, // method_name -> registered extensions
	ext_counter:         int,
	decl_sites:          map[string]DeclSiteInfo,
	comptime_vars:       map[string]int,             // qvar -> const_idx
	comptime_obj_fields: map[string]int,             // "qobj.field" -> const_idx
	pure_objects:        map[string]int,             // qobj -> const_idx
	private_syms:        map[string]bool,
	pkg_display:         map[string]string,          // pkg_id -> declared package name
	main_func_key:       string,                     // qualified key of root package's @main
	test_labels:         map[string]string,          // "top$<q>" or "obj$<q>.<m>" -> "test$0000$<name>"
	test_counter:        int,
	label_counter:       int,
	lambda_counter:      int,
	emitted_lambdas:     int,
	pending_lambdas:     [dynamic]DeferredLambda,
	in_comptime_eval:    bool,
	eval_comptime_fn:    ComptimeEvalProc,
}

LocalBinding :: struct {
	slot:        int,
	is_var:      bool,
	boxed:       bool,
	type_qkey:   string,
	static_type: ^ast.StType,
	decl_line:   int,
}

FuncScope :: struct {
	pkg_id:               string,
	filepath:             string,
	file_imports:         ^FileImports,
	enclosing_class:      string,
	enclosing_object:     string,
	enclosing_enum:       string,
	has_this:             bool,
	in_ctor:              bool,
	in_callable:          bool,
	next_slot:            int,
	scopes:               [dynamic]map[string]LocalBinding,
	local_defs:           [dynamic]map[string]ast.StMethodDecl,
	comptime_locals:      [dynamic]map[string]int,
	comptime_local_types: map[string]^ast.StType,
	comptime_local_qkeys: map[string]string,
	upvalues:             map[string]int,
	boxed_upvalues:       map[string]bool,
	captured_vars:        map[string]bool,
	active_type_params:   map[string]bool,
	type_param_bounds:    map[string]^ast.StType,
	return_type:          ^ast.StType,
	loop_break_labels:    [dynamic]string,
	loop_continue_labels: [dynamic]string,
	defer_scopes:         [dynamic][dynamic]^ast.StExpr,
	loop_defer_depths:    [dynamic]int,
	tco:                  TcoContext,
}

pkg_qual :: proc(pkg_id: string, name: string, arena: mem.Allocator) -> string {
	if pkg_id == "" {
		return name
	}
	return fmt.aprintf("%s/%s", pkg_id, name, allocator = arena)
}

BytecodeEmitter :: struct {
	code:   [dynamic]^inst.LabeledInstruction,
	consts: [dynamic]heap.ConstEntry,
}

make_sub_emitter :: proc(c: ^StCompiler) -> ^BytecodeEmitter {
	em := new(BytecodeEmitter, c.arena)
	em.code = make([dynamic]^inst.LabeledInstruction, 0, c.arena)
	return em
}

append_emitter_to_code_defs :: proc(c: ^StCompiler, sub: ^BytecodeEmitter) {
	for item in sub.code {
		append(&c.code_defs, item)
	}
}

st_emit :: proc(c: ^StCompiler, opcode: ops.OpCode, operand: Maybe(types.Data)) {
	instr := inst.instruction(opcode, operand, c.arena, current_src_file, current_src_pos.line)
	append(&c.emitter.code, instr)
}

st_emit_label :: proc(c: ^StCompiler, label: string) {
	append(&c.emitter.code, inst.str_to_labeled_inst(label, c.arena))
}

st_emit_jump :: proc(c: ^StCompiler, opcode: ops.OpCode, label: string) {
	st_emit(c, opcode, types.data(label, c.arena))
}

st_new_label :: proc(c: ^StCompiler) -> string {
	lbl := fmt.aprintf("L%d", c.label_counter, allocator = c.arena)
	c.label_counter += 1
	return lbl
}

st_new_lambda_label :: proc(c: ^StCompiler) -> string {
	lbl := fmt.aprintf("__lambda_%d", c.lambda_counter, allocator = c.arena)
	c.lambda_counter += 1
	return lbl
}
