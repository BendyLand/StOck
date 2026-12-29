package compile

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

import "../ast"
import tok "../tokens"
import "../types"

// ============================================================================
// Static Visibility, Mutability, Exhaustiveness & Generic Type Verification
// ============================================================================

short_qkey_display :: proc(qkey: string) -> string {
	s := qkey
	if strings.has_prefix(s, "object$") {
		s = s[7:]
	} else if strings.has_prefix(s, "enum$") {
		s = s[5:]
	}
	if slash := strings.last_index_byte(s, '/'); slash >= 0 {
		return s[slash + 1:]
	}
	return s
}

caller_has_private_access :: proc(fs: ^FuncScope, owner_qkey: string) -> bool {
	if owner_qkey == "" do return true
	// Same class, same object, same enum, OR companion object/class/enum in the same package
	return fs.enclosing_class == owner_qkey ||
	       fs.enclosing_object == owner_qkey ||
	       fs.enclosing_enum == owner_qkey
}

check_member_visibility :: proc(c: ^StCompiler, fs: ^FuncScope, owner_qkey: string, member: string) {
	if owner_qkey == "" || caller_has_private_access(fs, owner_qkey) {
		return
	}
	disp := short_qkey_display(owner_qkey)

	if cls, is_cls := c.classes[owner_qkey]; is_cls {
		for m in cls.Methods {
			if m.Name == member {
				if m.IsPrivate {
					compile_error(fs.filepath, "Compile error: method '%s' is private to class '%s'", member, disp)
				}
				return
			}
		}
		for f in cls.Fields {
			if f.Name == member {
				if f.IsPrivate {
					compile_error(fs.filepath, "Compile error: field '%s' is private to class '%s'", member, disp)
				}
				return
			}
		}
		for p in cls.Params {
			if p.Name == member {
				if !cls.IsCase && !p.IsVal && !p.IsVar {
					compile_error(fs.filepath, "Compile error: constructor parameter '%s' is private to class '%s' (declare 'val' or 'var' to expose)", member, disp)
				}
				return
			}
		}
	}

	if obj, is_obj := c.objects[owner_qkey]; is_obj {
		for m in obj.Methods {
			if m.Name == member {
				if m.IsPrivate {
					compile_error(fs.filepath, "Compile error: method '%s' is private to object '%s'", member, disp)
				}
				return
			}
		}
		for f in obj.Fields {
			if f.Name == member {
				if f.IsPrivate {
					compile_error(fs.filepath, "Compile error: field '%s' is private to object '%s'", member, disp)
				}
				return
			}
		}
	}

	if en, is_en := c.enum_decls[owner_qkey]; is_en {
		for m in en.Methods {
			if m.Name == member {
				if m.IsPrivate {
					compile_error(fs.filepath, "Compile error: method '%s' is private to enum '%s'", member, disp)
				}
				return
			}
		}
		for f in en.Fields {
			if f.Name == member {
				if f.IsPrivate {
					compile_error(fs.filepath, "Compile error: field '%s' is private to enum '%s'", member, disp)
				}
				return
			}
		}
	}
}

check_field_mutability :: proc(c: ^StCompiler, fs: ^FuncScope, owner_qkey: string, member: string, is_self_in_ctor: bool) {
	if owner_qkey == "" || is_self_in_ctor {
		return
	}
	disp := short_qkey_display(owner_qkey)

	if cls, is_cls := c.classes[owner_qkey]; is_cls {
		for f in cls.Fields {
			if f.Name == member {
				if !f.IsVar {
					compile_error_with_note(
						fs.filepath,
						fmt.tprintf("help: declare 'var %s' instead of 'val %s' on '%s' to allow mutation", member, member, disp),
						"Compile error: cannot reassign immutable 'val' field '%s' on '%s'", member, disp,
					)
				}
				return
			}
		}
		for p in cls.Params {
			if p.Name == member {
				if !p.IsVar {
					compile_error_with_note(
						fs.filepath,
						fmt.tprintf("help: declare constructor parameter 'var %s' on '%s' (or use '.copy(%s = ...)' on a case class)", member, disp, member),
						"Compile error: cannot reassign immutable 'val' field '%s' on '%s'", member, disp,
					)
				}
				return
			}
		}
		if tr_site_f, ok_tf := find_field_in_traits(c, cls, owner_qkey, member); ok_tf {
			if !tr_site_f.IsVar {
				compile_error_with_note(
					fs.filepath,
					fmt.tprintf("help: declare 'var %s' on the trait if '%s' needs to be mutable", member, member),
					"Compile error: cannot reassign immutable trait 'val' field '%s' on '%s'", member, disp,
				)
			}
		}
	}

	if obj, is_obj := c.objects[owner_qkey]; is_obj {
		for f in obj.Fields {
			if f.Name == member {
				if !f.IsVar {
					compile_error_with_note(
						fs.filepath,
						fmt.tprintf("help: declare 'var %s' instead of 'val %s' on object '%s'", member, member, disp),
						"Compile error: cannot reassign immutable 'val' field '%s' on object '%s'", member, disp,
					)
				}
				return
			}
		}
	}
}

find_field_in_traits :: proc(c: ^StCompiler, cls: ast.StClassDecl, qcls: string, name: string) -> (ast.StFieldDecl, bool) {
	if len(cls.Extends) == 0 do return ast.StFieldDecl{}, false
	site := c.decl_sites[qcls]
	trait_qkeys := make([dynamic]string, 0, c.arena)
	collect_all_traits_rec(c, site.pkg_id, site.file_imports, cls.Extends, &trait_qkeys, site.filepath)
	for tq in trait_qkeys {
		rt := c.traits[tq]
		for f in rt.decl.Fields {
			if f.Name == name {
				return f, true
			}
		}
	}
	return ast.StFieldDecl{}, false
}

// ============================================================================
// Pattern Validity & Static `enum` Exhaustiveness
// ============================================================================

validate_variant_pattern :: proc(c: ^StCompiler, fs: ^FuncScope, pat: ast.StVariantPattern) {
	if _, umd, is_un := resolve_unapply_extractor(c, fs, pat); is_un {
		if len(umd.Params) != 1 {
			compile_error(fs.filepath, "Compile error: extractor '%s.unapply' must take exactly 1 parameter, got %d", pat.TagName, len(umd.Params))
		}
		return
	}
	if pat.EnumName != "" {
		if dot := strings.last_index_byte(pat.EnumName, '.'); dot > 0 {
			pkg_alias := pat.EnumName[:dot]
			enum_name := pat.EnumName[dot + 1:]
			if tpkg, is_p := resolve_import_alias(c, fs, pkg_alias); is_p {
				qen := pkg_qual(tpkg, enum_name, c.arena)
				if emap, ok := c.enums[qen]; ok {
					ec, has_ec := emap[pat.TagName]
					if !has_ec {
						ec_names := make([dynamic]string, 0, len(emap), c.arena)
						for cn in emap do append(&ec_names, cn)
						if sug, ok_s := best_fuzzy_suggestion(pat.TagName, ec_names[:]); ok_s {
							compile_error(fs.filepath, "Compile error: unknown case '%s' on enum '%s'; did you mean '%s'?", pat.TagName, enum_name, sug)
						} else {
							compile_error(fs.filepath, "Compile error: unknown case '%s' on enum '%s'", pat.TagName, enum_name)
						}
						return
					}
					if pat.HasParens && len(pat.SubPatterns) != len(ec.Params) {
						compile_error(fs.filepath, "Compile error: pattern '%s.%s' expects %d field(s), got %d", enum_name, pat.TagName, len(ec.Params), len(pat.SubPatterns))
					}
					return
				}
			}
		}
		if tpkg, is_p := resolve_import_alias(c, fs, pat.EnumName); is_p {
			q := pkg_qual(tpkg, pat.TagName, c.arena)
			if cls, ok := c.classes[q]; ok {
				if !cls.IsCase {
					compile_error(fs.filepath, "Compile error: cannot destructure non-case class '%s' in pattern", cls.Name)
				} else if pat.HasParens && len(pat.SubPatterns) != len(cls.Params) {
					compile_error(fs.filepath, "Compile error: pattern '%s' expects %d field(s), got %d", cls.Name, len(cls.Params), len(pat.SubPatterns))
				}
				return
			}
		}
		if _, emap, is_en := resolve_pkg_enum(c, fs, pat.EnumName); is_en {
			ec, has_ec := emap[pat.TagName]
			if !has_ec {
				ec_names := make([dynamic]string, 0, len(emap), c.arena)
				for cn in emap do append(&ec_names, cn)
				if sug, ok_s := best_fuzzy_suggestion(pat.TagName, ec_names[:]); ok_s {
					compile_error(fs.filepath, "Compile error: unknown case '%s' on enum '%s'; did you mean '%s'?", pat.TagName, pat.EnumName, sug)
				} else {
					compile_error(fs.filepath, "Compile error: unknown case '%s' on enum '%s'", pat.TagName, pat.EnumName)
				}
			} else if pat.HasParens && len(pat.SubPatterns) != len(ec.Params) {
				compile_error(fs.filepath, "Compile error: pattern '%s.%s' expects %d field(s), got %d", pat.EnumName, pat.TagName, len(ec.Params), len(pat.SubPatterns))
			}
			return
		}
		return
	}

	if qcls, is_cls := resolve_pkg_class(c, fs, pat.TagName); is_cls {
		cls := c.classes[qcls]
		if !cls.IsCase && pat.HasParens {
			compile_error(fs.filepath, "Compile error: cannot destructure non-case class '%s' in pattern", cls.Name)
		} else if cls.IsCase && pat.HasParens && len(pat.SubPatterns) != len(cls.Params) {
			compile_error(fs.filepath, "Compile error: pattern '%s' expects %d field(s), got %d", cls.Name, len(cls.Params), len(pat.SubPatterns))
		}
		return
	}

	if _, ec, is_ec := resolve_imported_enum_case(c, fs, pat.TagName); is_ec {
		if pat.HasParens && len(pat.SubPatterns) != len(ec.Params) {
			compile_error(fs.filepath, "Compile error: pattern '%s' expects %d field(s), got %d", pat.TagName, len(ec.Params), len(pat.SubPatterns))
		}
		return
	}

	eff_tag := canonicalize_type_head(c, fs, pat.TagName)
	if bfields, is_bcs := builtin_case_struct_field_types(eff_tag, c.arena); is_bcs {
		if pat.HasParens && len(pat.SubPatterns) != len(bfields) {
			compile_error(fs.filepath, "Compile error: pattern '%s' expects %d field(s), got %d", pat.TagName, len(bfields), len(pat.SubPatterns))
		}
	}
}

// ============================================================================
// Sealed Trait Hierarchy Validation & Algebraic Exhaustiveness Checking
// ============================================================================

check_direct_sealed_parents :: proc(
	c: ^StCompiler,
	child_name: string,
	child_kind: string,
	child_is_trait: bool,
	child_is_sealed: bool,
	child_span_start: int,
	child_site: DeclSiteInfo,
	extends_list: []string,
) {
	for raw_parent in extends_list {
		qtr, ok := resolve_pkg_trait(c, child_site.pkg_id, child_site.file_imports, raw_parent)
		if !ok do continue
		prt := c.traits[qtr]
		if !prt.decl.IsSealed do continue

		if child_site.filepath != prt.site.filepath {
			saved := current_src_pos
			if child_span_start > 0 {
				current_src_pos = byte_offset_to_src_pos(child_site.filepath, child_span_start)
			}
			compile_error_with_note(
				child_site.filepath,
				fmt.tprintf("help: move '%s' into '%s' or remove 'sealed' from trait '%s'", child_name, prt.site.filepath, prt.decl.Name),
				"Compile error: cannot extend sealed trait '%s' outside of its defining file",
				prt.decl.Name,
			)
			current_src_pos = saved
			continue
		}

		if child_is_trait && !child_is_sealed {
			saved := current_src_pos
			if child_span_start > 0 {
				current_src_pos = byte_offset_to_src_pos(child_site.filepath, child_span_start)
			}
			compile_error_with_note(
				child_site.filepath,
				fmt.tprintf("help: declare 'sealed trait %s' to keep the sealed hierarchy closed", child_name),
				"Compile error: trait '%s' extending sealed trait '%s' must also be declared 'sealed'",
				child_name, prt.decl.Name,
			)
			current_src_pos = saved
		}
		_ = child_kind
	}
}

byte_offset_to_src_pos :: proc(filepath: string, byte_off: int) -> ast.SrcPos {
	if filepath == "" || byte_off < 0 {
		return {}
	}
	raw, ok := tok.read_source_file(filepath, context.temp_allocator)
	if !ok || byte_off > len(raw) {
		return {}
	}
	line := 1
	col := 1
	for i := 0; i < byte_off; i += 1 {
		if raw[i] == '\n' {
			line += 1
			col = 1
		} else if raw[i] == '\t' {
			col += 4
		} else {
			col += 1
		}
	}
	return ast.SrcPos{line = line, col = col, byte_offset = byte_off, byte_len = 1}
}

validate_sealed_trait_extensions :: proc(c: ^StCompiler) {
	has_any_sealed := false
	for _, rt in c.traits {
		if rt.decl.IsSealed {
			has_any_sealed = true
			break
		}
	}
	if !has_any_sealed do return

	// Collect keys and sort deterministically so diagnostics are reproducible
	tr_keys := make([dynamic]string, 0, len(c.traits), c.arena)
	for k in c.traits do append(&tr_keys, k)
	slice.sort(tr_keys[:])
	for qtr in tr_keys {
		rt := c.traits[qtr]
		if len(rt.decl.Extends) > 0 {
			check_direct_sealed_parents(c, rt.decl.Name, "trait", true, rt.decl.IsSealed, rt.decl.NameSpan.start, rt.site, rt.decl.Extends)
		}
	}

	cls_keys := make([dynamic]string, 0, len(c.classes), c.arena)
	for k in c.classes do append(&cls_keys, k)
	slice.sort(cls_keys[:])
	for qcls in cls_keys {
		cls := c.classes[qcls]
		if len(cls.Extends) > 0 {
			check_direct_sealed_parents(c, cls.Name, "class", false, false, cls.NameSpan.start, c.decl_sites[qcls], cls.Extends)
		}
	}

	obj_keys := make([dynamic]string, 0, len(c.objects), c.arena)
	for k in c.objects do append(&obj_keys, k)
	slice.sort(obj_keys[:])
	for qobj in obj_keys {
		obj := c.objects[qobj]
		if len(obj.Extends) > 0 {
			check_direct_sealed_parents(c, obj.Name, "object", false, false, obj.NameSpan.start, c.decl_sites[qobj], obj.Extends)
		}
	}

	en_keys := make([dynamic]string, 0, len(c.enum_decls), c.arena)
	for k in c.enum_decls do append(&en_keys, k)
	slice.sort(en_keys[:])
	for qen in en_keys {
		en := c.enum_decls[qen]
		if len(en.Extends) > 0 {
			check_direct_sealed_parents(c, en.Name, "enum", false, false, en.NameSpan.start, c.decl_sites[qen], en.Extends)
		}
	}
}

// ============================================================================
// `@tailrec` Trait Validation & Nested-Closure Self-Call Scanning
// ============================================================================

ast_scan_tailrec_calls :: proc(
	expr: ^ast.StExpr,
	target_name: string,
	shadowed: map[string]bool,
	in_tail: bool,
	has_defer: bool,
	tail_calls: ^int,
	nontail_calls: ^int,
	first_nontail_pos: ^ast.SrcPos,
	nontail_defer_out: ^bool,
	arena: mem.Allocator,
) {
	if expr == nil do return
	switch e in expr^ {
	case ast.StIntLit, ast.StFloatLit, ast.StBoolLit, ast.StCharLit, ast.StStringLit,
	     ast.StNilLit, ast.StNullLit, ast.StIdent, ast.StBreak, ast.StContinue:
		return
	case ast.StTupleExpr:
		for el in e.Elems {
			ast_scan_tailrec_calls(el, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
		}
	case ast.StTypeAscription:
		ast_scan_tailrec_calls(e.Expr, target_name, shadowed, in_tail, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
	case ast.StRange:
		ast_scan_tailrec_calls(e.Start, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
		ast_scan_tailrec_calls(e.End, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
		ast_scan_tailrec_calls(e.Step, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
	case ast.StUnary:
		ast_scan_tailrec_calls(e.Operand, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
	case ast.StTry:
		ast_scan_tailrec_calls(e.Operand, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
	case ast.StNewArray:
		ast_scan_tailrec_calls(e.Size, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
	case ast.StComptime:
		ast_scan_tailrec_calls(e.Body, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
	case ast.StAssign:
		ast_scan_tailrec_calls(e.Target, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
		ast_scan_tailrec_calls(e.Value, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
	case ast.StMember:
		ast_scan_tailrec_calls(e.Object, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
	case ast.StBinary:
		ast_scan_tailrec_calls(e.Left, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
		rhs_tail := in_tail && (e.Op == "&&" || e.Op == "||")
		ast_scan_tailrec_calls(e.Right, target_name, shadowed, rhs_tail, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
	case ast.StIf:
		ast_scan_tailrec_calls(e.Cond, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
		ast_scan_tailrec_calls(e.ThenBranch, target_name, shadowed, in_tail, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
		ast_scan_tailrec_calls(e.ElseBranch, target_name, shadowed, in_tail, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
	case ast.StWhile:
		ast_scan_tailrec_calls(e.Cond, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
		ast_scan_tailrec_calls(e.Body, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
	case ast.StFor:
		sub_sh := make(map[string]bool, allocator = arena)
		for k, v in shadowed do sub_sh[k] = v
		for cl in e.Clauses {
			ast_scan_tailrec_calls(cl.Expr, target_name, sub_sh, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
			if cl.VarName != "" && cl.VarName != "_" do sub_sh[cl.VarName] = true
		}
		ast_scan_tailrec_calls(e.Body, target_name, sub_sh, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
	case ast.StMatch:
		ast_scan_tailrec_calls(e.Scrutinee, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
		for mc in e.Cases {
			sub_sh := make(map[string]bool, allocator = arena)
			for k, v in shadowed do sub_sh[k] = v
			ast_scan_tailrec_calls(mc.Guard, target_name, sub_sh, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
			ast_scan_tailrec_calls(mc.Body, target_name, sub_sh, in_tail, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
		}
	case ast.StReturn:
		ast_scan_tailrec_calls(e.Value, target_name, shadowed, !has_defer, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
	case ast.StLambda:
		sub_sh := make(map[string]bool, allocator = arena)
		for k, v in shadowed do sub_sh[k] = v
		for pn in e.Params do sub_sh[pn] = true
		ast_scan_tailrec_calls(e.Body, target_name, sub_sh, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
	case ast.StBlock:
		sub_sh := make(map[string]bool, allocator = arena)
		for k, v in shadowed do sub_sh[k] = v
		cur_defer := has_defer
		for st in e.Stmts {
			if _, is_df := st.(ast.StDeferStmt); is_df {
				cur_defer = true
			}
			if ld, is_ld := st.(ast.StLocalDefStmt); is_ld {
				sub_sh[ld.Method.Name] = true
			}
		}
		for st, idx in e.Stmts {
			is_last := idx == len(e.Stmts) - 1
			switch s in st {
			case ast.StValVarStmt:
				ast_scan_tailrec_calls(s.Init, target_name, sub_sh, false, cur_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
				if s.Name != "" && s.Name != "_" do sub_sh[s.Name] = true
			case ast.StLocalDefStmt:
				ld_sh := make(map[string]bool, allocator = arena)
				for k, v in sub_sh do ld_sh[k] = v
				for lp in s.Method.Params do ld_sh[lp.Name] = true
				ast_scan_tailrec_calls(s.Method.Body, target_name, ld_sh, false, cur_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
			case ast.StDeferStmt:
				ast_scan_tailrec_calls(s.Body, target_name, sub_sh, false, true, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
			case ast.StTypeAliasStmt:
			case ast.StExprStmt:
				ast_scan_tailrec_calls(s.Expr, target_name, sub_sh, in_tail && is_last && !cur_defer, cur_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
			}
		}
	case ast.StCall:
		is_self := false
		if id, is_id := e.Callee^.(ast.StIdent); is_id && id.Name == target_name && !shadowed[target_name] {
			is_self = true
		} else if mem, is_mem := e.Callee^.(ast.StMember); is_mem && mem.Member == target_name {
			if oid, is_oid := mem.Object^.(ast.StIdent); is_oid && oid.Name == "this" {
				is_self = true
			}
		}
		if is_self {
			if in_tail && !has_defer {
				tail_calls^ += 1
			} else {
				nontail_calls^ += 1
				if nontail_calls^ == 1 {
					if p, ok_p := ast.node_pos(expr); ok_p {
						first_nontail_pos^ = p
					}
					nontail_defer_out^ = in_tail && has_defer
				}
			}
		}
		ast_scan_tailrec_calls(e.Callee, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
		for arg in e.Args {
			ast_scan_tailrec_calls(arg, target_name, shadowed, false, has_defer, tail_calls, nontail_calls, first_nontail_pos, nontail_defer_out, arena)
		}
	}
}

validate_trait_tailrec_annotations :: proc(c: ^StCompiler) {
	tr_keys := make([dynamic]string, 0, len(c.traits), c.arena)
	for k in c.traits do append(&tr_keys, k)
	slice.sort(tr_keys[:])

	for qtr in tr_keys {
		rt := c.traits[qtr]
		for tm in rt.decl.Methods {
			if !tm.IsTailRec do continue
			saved := current_src_pos
			if tm.NameSpan.start > 0 {
				current_src_pos = byte_offset_to_src_pos(rt.site.filepath, tm.NameSpan.start)
			}
			if tm.Body == nil {
				compile_error(
					rt.site.filepath,
					"Compile error: @tailrec cannot be applied to abstract method '%s' on trait '%s'",
					tm.Name, rt.decl.Name,
				)
				current_src_pos = saved
				continue
			}
			if !tm.IsPrivate {
				compile_error_with_note(
					rt.site.filepath,
					fmt.tprintf("help: declare '@tailrec private def %s(...)' on trait '%s', or move '@tailrec' onto the implementing class method", tm.Name, rt.decl.Name),
					"Compile error: @tailrec method '%s' on trait '%s' must be declared 'private' because overridable trait methods cannot be statically tail-call optimized",
					tm.Name, rt.decl.Name,
				)
				current_src_pos = saved
				continue
			}

			// Verify private `@tailrec` trait method body directly even if no class mixes in the trait!
			sh := make(map[string]bool, allocator = c.arena)
			for p in tm.Params {
				if p.Name != target_or_blank(p.Name) {
					sh[p.Name] = true
				}
			}
			tc := 0
			ntc := 0
			nt_pos: ast.SrcPos
			nt_defer := false
			ast_scan_tailrec_calls(tm.Body, tm.Name, sh, true, false, &tc, &ntc, &nt_pos, &nt_defer, c.arena)
			if ntc > 0 {
				if nt_pos.line > 0 do current_src_pos = nt_pos
				note := "help: 'defer' executes after the recursive call returns, preventing tail-call optimization" if nt_defer else "help: ensure the recursive call is the final operation returned on every recursive branch, or remove '@tailrec'"
				compile_error_with_note(
					rt.site.filepath,
					note,
					"Compile error: @tailrec method '%s' contains a recursive call not in tail position",
					tm.Name,
				)
			} else if tc == 0 {
				compile_error_with_note(
					rt.site.filepath,
					"help: remove '@tailrec' if this method does not recurse",
					"Compile error: @tailrec method '%s' contains no recursive calls",
					tm.Name,
				)
			}
			current_src_pos = saved
		}
	}

	target_or_blank :: proc(s: string) -> string {
		return "" if s != "_" else "_"
	}
}

ExhaustCtorKind :: enum {
	EnumCase,
	CaseClass,
	PlainClass,
	SingletonObj,
	BoolTrue,
	BoolFalse,
	Tuple,
}

ExhaustCtor :: struct {
	kind:        ExhaustCtorKind,
	id:          string, // canonical tag, e.g. `qen#Case`, `cls$qcls`, `obj$qobj`, `Option#Some`, `bool$true`, `$Tuple`
	owner_qkey:  string, // enum qkey, class qkey, or object qkey
	display:     string,
	arity:       int,
	takes_parens: bool,
	field_types: []^ast.StType,
	decl_order:  int,
}

extends_list_implements_trait :: proc(c: ^StCompiler, site: DeclSiteInfo, extends_list: []string, target_qtrait: string) -> bool {
	if len(extends_list) == 0 do return false
	tr_qkeys := make([dynamic]string, 0, c.arena)
	collect_all_traits_rec(c, site.pkg_id, site.file_imports, extends_list, &tr_qkeys, site.filepath)
	return slice.contains(tr_qkeys[:], target_qtrait)
}

qualify_ctor_param_types :: proc(
	c: ^StCompiler,
	def_site: DeclSiteInfo,
	tparams: []string,
	targs: []^ast.StType,
	params: []ast.StParam,
) -> []^ast.StType {
	if len(params) == 0 do return nil
	subst := make(map[string]^ast.StType, allocator = c.arena)
	for i := 0; i < min(len(tparams), len(targs)); i += 1 {
		if targs[i] != nil do subst[tparams[i]] = targs[i]
	}
	out := make([]^ast.StType, len(params), c.arena)
	for p, idx in params {
		ft := qualify_def_site_type(c, def_site, p.Type) if p.Type != nil else nil
		if ft != nil && len(subst) > 0 {
			ft = substitute_type_params(ft, subst, c.arena)
		}
		out[idx] = ft
	}
	return out
}

// Returns the positional `$fields` static types for VM-backed built-in `case class` records
// so pattern destructuring (`case Some(RegexMatch(m, st, en, gs)) =>`, `case Ok(FileStat(...)) =>`, etc.),
// exhaustiveness checking, and LSP type inference work identically to user-defined `case class`es.
builtin_case_struct_field_types :: proc(head: string, arena: mem.Allocator) -> ([]^ast.StType, bool) {
	t_str := proc(a: mem.Allocator) -> ^ast.StType { return make_named_type("String", nil, a) }
	t_int := proc(a: mem.Allocator) -> ^ast.StType { return make_named_type("Int", nil, a) }
	t_bool := proc(a: mem.Allocator) -> ^ast.StType { return make_named_type("Boolean", nil, a) }
	t_bytes := proc(a: mem.Allocator) -> ^ast.StType { return make_named_type("Bytes", nil, a) }
	t_list_str := proc(a: mem.Allocator) -> ^ast.StType {
		args := make([]^ast.StType, 1, a)
		args[0] = make_named_type("String", nil, a)
		return make_named_type("List", args, a)
	}
	t_opt :: proc(elem: string, a: mem.Allocator) -> ^ast.StType {
		args := make([]^ast.StType, 1, a)
		args[0] = make_named_type(elem, nil, a)
		return make_named_type("Option", args, a)
	}
	t_map_ss := proc(a: mem.Allocator) -> ^ast.StType {
		args := make([]^ast.StType, 2, a)
		args[0] = make_named_type("String", nil, a)
		args[1] = make_named_type("String", nil, a)
		return make_named_type("Map", args, a)
	}

	switch head {
	case "RegexMatch": // "matched,start,end,groups"
		out := make([]^ast.StType, 4, arena)
		out[0], out[1], out[2], out[3] = t_str(arena), t_int(arena), t_int(arena), t_list_str(arena)
		return out, true
	case "FileStat": // "name,path,size,modifiedUnixMs,isDir,isFile,isSymlink,mode"
		out := make([]^ast.StType, 8, arena)
		out[0], out[1], out[2], out[3] = t_str(arena), t_str(arena), t_int(arena), t_int(arena)
		out[4], out[5], out[6], out[7] = t_bool(arena), t_bool(arena), t_bool(arena), t_int(arena)
		return out, true
	case "DirEntry": // "name,path,isDir,isFile,isSymlink"
		out := make([]^ast.StType, 5, arena)
		out[0], out[1], out[2], out[3], out[4] = t_str(arena), t_str(arena), t_bool(arena), t_bool(arena), t_bool(arena)
		return out, true
	case "ProcessResult": // "exitCode,stdout,stderr"
		out := make([]^ast.StType, 3, arena)
		out[0], out[1], out[2] = t_int(arena), t_str(arena), t_str(arena)
		return out, true
	case "DateTime": // "year,month,day,hour,minute,second,millis,offsetMinutes"
		out := make([]^ast.StType, 8, arena)
		for i in 0 ..< 8 do out[i] = t_int(arena)
		return out, true
	case "Duration": // "nanos"
		out := make([]^ast.StType, 1, arena)
		out[0] = t_int(arena)
		return out, true
	case "ParsedUrl": // "scheme,host,port,path,query,fragment"
		out := make([]^ast.StType, 6, arena)
		out[0], out[1], out[2] = t_str(arena), t_str(arena), t_opt("Int", arena)
		out[3], out[4], out[5] = t_str(arena), t_str(arena), t_str(arena)
		return out, true
	case "CliSpec": // "name,description,version"
		out := make([]^ast.StType, 3, arena)
		out[0], out[1], out[2] = t_str(arena), t_str(arena), t_str(arena)
		return out, true
	case "ParsedArgs": // "positionals,subcommand,helpRequested,versionRequested"
		out := make([]^ast.StType, 4, arena)
		out[0], out[1], out[2], out[3] = t_list_str(arena), t_opt("String", arena), t_bool(arena), t_bool(arena)
		return out, true
	case "HttpResponse": // "status,statusText,url,headers,body"
		out := make([]^ast.StType, 5, arena)
		out[0], out[1], out[2], out[3], out[4] = t_int(arena), t_str(arena), t_str(arena), t_map_ss(arena), t_str(arena)
		return out, true
	case "HttpRequest": // "method,path,query,target,headers,queryParams,body,remoteAddr"
		out := make([]^ast.StType, 8, arena)
		out[0], out[1], out[2], out[3] = t_str(arena), t_str(arena), t_str(arena), t_str(arena)
		out[4], out[5], out[6], out[7] = t_map_ss(arena), t_map_ss(arena), t_str(arena), t_str(arena)
		return out, true
	case "TarEntry": // "path,data,size,mode,mtime,isDir"
		out := make([]^ast.StType, 6, arena)
		out[0], out[1], out[2], out[3], out[4], out[5] = t_str(arena), t_bytes(arena), t_int(arena), t_int(arena), t_int(arena), t_bool(arena)
		return out, true
	case "ZipEntry": // "path,data,size,compressedSize,crc32,mode,isDir"
		out := make([]^ast.StType, 7, arena)
		out[0], out[1], out[2], out[3], out[4], out[5], out[6] = t_str(arena), t_bytes(arena), t_int(arena), t_int(arena), t_int(arena), t_int(arena), t_bool(arena)
		return out, true
	}
	return nil, false
}

closed_constructors_for_type :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	col_t: ^ast.StType,
) -> (ctors: []ExhaustCtor, is_closed: bool) {
	if col_t == nil do return nil, false
	rt := resolve_type_alias(c, fs.pkg_id, fs.file_imports, col_t)
	if rt == nil do return nil, false

	switch x in rt^ {
	case ast.StFuncType:
		return nil, false
	case ast.StTupleType:
		one := make([]ExhaustCtor, 1, c.arena)
		one[0] = ExhaustCtor{
			kind         = .Tuple,
			id           = "$Tuple",
			display      = "",
			arity        = len(x.ElemTypes),
			takes_parens = true,
			field_types  = x.ElemTypes,
		}
		return one, true
	case ast.StNamedType:
		if is_active_type_param(fs, x.Name) do return nil, false
		head := canonicalize_type_head(c, fs, x.Name)
		switch head {
		case "Boolean":
			pair := make([]ExhaustCtor, 2, c.arena)
			pair[0] = ExhaustCtor{kind = .BoolTrue, id = "bool$true", display = "true"}
			pair[1] = ExhaustCtor{kind = .BoolFalse, id = "bool$false", display = "false"}
			return pair, true
		case "Option":
			some_ft := make([]^ast.StType, 1, c.arena)
			if len(x.TypeArgs) >= 1 do some_ft[0] = x.TypeArgs[0]
			pair := make([]ExhaustCtor, 2, c.arena)
			pair[0] = ExhaustCtor{
				kind         = .EnumCase,
				id           = "Option#Some",
				owner_qkey   = "Option",
				display      = "Some",
				arity        = 1,
				takes_parens = true,
				field_types  = some_ft,
			}
			pair[1] = ExhaustCtor{
				kind         = .EnumCase,
				id           = "Option#None",
				owner_qkey   = "Option",
				display      = "None",
				arity        = 0,
				takes_parens = false,
			}
			return pair, true
		case "Result":
			ok_ft := make([]^ast.StType, 1, c.arena)
			err_ft := make([]^ast.StType, 1, c.arena)
			if len(x.TypeArgs) >= 1 do ok_ft[0] = x.TypeArgs[0]
			if len(x.TypeArgs) >= 2 do err_ft[0] = x.TypeArgs[1]
			pair := make([]ExhaustCtor, 2, c.arena)
			pair[0] = ExhaustCtor{
				kind         = .EnumCase,
				id           = "Result#Ok",
				owner_qkey   = "Result",
				display      = "Ok",
				arity        = 1,
				takes_parens = true,
				field_types  = ok_ft,
			}
			pair[1] = ExhaustCtor{
				kind         = .EnumCase,
				id           = "Result#Err",
				owner_qkey   = "Result",
				display      = "Err",
				arity        = 1,
				takes_parens = true,
				field_types  = err_ft,
			}
			return pair, true
		}

		// User-defined `enum`
		if en_decl, is_en := c.enum_decls[head]; is_en {
			if len(en_decl.Cases) == 0 do return nil, false
			es := c.decl_sites[head]
			list := make([]ExhaustCtor, len(en_decl.Cases), c.arena)
			for ec, idx in en_decl.Cases {
				list[idx] = ExhaustCtor{
					kind         = .EnumCase,
					id           = fmt.aprintf("%s#%s", head, ec.Name, allocator = c.arena),
					owner_qkey   = head,
					display      = ec.Name,
					arity        = len(ec.Params),
					takes_parens = len(ec.Params) > 0,
					field_types  = qualify_ctor_param_types(c, es, en_decl.TypeParams, x.TypeArgs, ec.Params),
					decl_order   = ec.Span.start,
				}
			}
			return list, true
		}

		// Single `case class` (nested constructor decomposition)
		if cls_decl, is_cls := c.classes[head]; is_cls && cls_decl.IsCase {
			cs := c.decl_sites[head]
			one := make([]ExhaustCtor, 1, c.arena)
			one[0] = ExhaustCtor{
				kind         = .CaseClass,
				id           = fmt.aprintf("cls$%s", head, allocator = c.arena),
				owner_qkey   = head,
				display      = cls_decl.Name,
				arity        = len(cls_decl.Params),
				takes_parens = cls_decl.HasPrimaryCtor && len(cls_decl.Params) > 0,
				field_types  = qualify_ctor_param_types(c, cs, cls_decl.TypeParams, x.TypeArgs, cls_decl.Params),
				decl_order   = cls_decl.Span.start,
			}
			return one, true
		}

		// Built-in stdlib `case class` records (`RegexMatch`, `FileStat`, `DirEntry`, `ProcessResult`, ...)
		if bfields, is_bcs := builtin_case_struct_field_types(head, c.arena); is_bcs {
			one := make([]ExhaustCtor, 1, c.arena)
			one[0] = ExhaustCtor{
				kind         = .CaseClass,
				id           = fmt.aprintf("cls$%s", head, allocator = c.arena),
				owner_qkey   = head,
				display      = head,
				arity        = len(bfields),
				takes_parens = len(bfields) > 0,
				field_types  = bfields,
			}
			return one, true
		}

		// `sealed trait` -> collect all concrete leaf subtypes in declaration order
		if tr_reg, is_tr := c.traits[head]; is_tr && tr_reg.decl.IsSealed {
			leaves := make([dynamic]ExhaustCtor, 0, c.arena)
			for qcls, cls in c.classes {
				cs := c.decl_sites[qcls]
				if cs.filepath != tr_reg.site.filepath do continue
				if !extends_list_implements_trait(c, cs, cls.Extends, head) do continue
				if cls.IsCase {
					append(&leaves, ExhaustCtor{
						kind         = .CaseClass,
						id           = fmt.aprintf("cls$%s", qcls, allocator = c.arena),
						owner_qkey   = qcls,
						display      = cls.Name,
						arity        = len(cls.Params),
						takes_parens = cls.HasPrimaryCtor && len(cls.Params) > 0,
						field_types  = qualify_ctor_param_types(c, cs, cls.TypeParams, x.TypeArgs if len(cls.TypeParams) == len(tr_reg.decl.TypeParams) else nil, cls.Params),
						decl_order   = cls.Span.start,
					})
				} else {
					append(&leaves, ExhaustCtor{
						kind         = .PlainClass,
						id           = fmt.aprintf("cls$%s", qcls, allocator = c.arena),
						owner_qkey   = qcls,
						display      = cls.Name,
						arity        = 0,
						takes_parens = false,
						decl_order   = cls.Span.start,
					})
				}
			}
			for qobj, obj in c.objects {
				os := c.decl_sites[qobj]
				if os.filepath != tr_reg.site.filepath do continue
				if !extends_list_implements_trait(c, os, obj.Extends, head) do continue
				append(&leaves, ExhaustCtor{
					kind         = .SingletonObj,
					id           = fmt.aprintf("obj$%s", qobj, allocator = c.arena),
					owner_qkey   = qobj,
					display      = obj.Name,
					arity        = 0,
					takes_parens = false,
					decl_order   = obj.Span.start,
				})
			}
			for qen, en in c.enum_decls {
				es := c.decl_sites[qen]
				if es.filepath != tr_reg.site.filepath do continue
				if !extends_list_implements_trait(c, es, en.Extends, head) do continue
				for ec in en.Cases {
					append(&leaves, ExhaustCtor{
						kind         = .EnumCase,
						id           = fmt.aprintf("%s#%s", qen, ec.Name, allocator = c.arena),
						owner_qkey   = qen,
						display      = fmt.aprintf("%s.%s", en.Name, ec.Name, allocator = c.arena),
						arity        = len(ec.Params),
						takes_parens = len(ec.Params) > 0,
						field_types  = qualify_ctor_param_types(c, es, en.TypeParams, nil, ec.Params),
						decl_order   = ec.Span.start,
					})
				}
			}
			slice.sort_by(leaves[:], proc(a, b: ExhaustCtor) -> bool {
				if a.decl_order != b.decl_order do return a.decl_order < b.decl_order
				return a.display < b.display
			})
			if len(leaves) == 0 do return nil, false
			return leaves[:], true
		}
	}
	return nil, false
}

type_contains_closed_sum :: proc(c: ^StCompiler, fs: ^FuncScope, t: ^ast.StType, depth: int = 0) -> bool {
	if t == nil || depth > 8 do return false
	rt := resolve_type_alias(c, fs.pkg_id, fs.file_imports, t)
	if rt == nil do return false
	switch x in rt^ {
	case ast.StFuncType:
		return false
	case ast.StTupleType:
		for et in x.ElemTypes {
			if type_contains_closed_sum(c, fs, et, depth + 1) do return true
		}
		return false
	case ast.StNamedType:
		if is_active_type_param(fs, x.Name) do return false
		head := canonicalize_type_head(c, fs, x.Name)
		if head == "Option" || head == "Result" || head == "Boolean" {
			return true
		}
		if _, is_en := c.enums[head]; is_en do return true
		if tr, is_tr := c.traits[head]; is_tr && tr.decl.IsSealed do return true
		if cls, is_cls := c.classes[head]; is_cls && cls.IsCase {
			cs := c.decl_sites[head]
			fts := qualify_ctor_param_types(c, cs, cls.TypeParams, x.TypeArgs, cls.Params)
			for ft in fts {
				if type_contains_closed_sum(c, fs, ft, depth + 1) do return true
			}
		}
		if bfields, is_bcs := builtin_case_struct_field_types(head, c.arena); is_bcs {
			for ft in bfields {
				if type_contains_closed_sum(c, fs, ft, depth + 1) do return true
			}
		}
	}
	return false
}

wildcard_type_filter_covers_ctor :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	tf: ^ast.StType,
	col_t: ^ast.StType,
	ctor: ExhaustCtor,
) -> bool {
	if tf == nil do return true
	tf_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, tf)
	if tf_r == nil do return false
	if nt, is_nt := tf_r^.(ast.StNamedType); is_nt && nt.Name == "Any" {
		return true
	}
	if col_t != nil && are_types_compatible(c, fs, tf_r, col_t) {
		return true
	}
	desc := resolve_is_type_descriptor(c, fs, tf_r)
	switch ctor.kind {
	case .BoolTrue, .BoolFalse:
		return desc == "Boolean"
	case .Tuple:
		if desc == "Tuple" do return true
		if tt, is_tt := tf_r^.(ast.StTupleType); is_tt && len(tt.ElemTypes) == ctor.arity {
			for idx in 0 ..< ctor.arity {
				if ctor.field_types != nil && ctor.field_types[idx] != nil && !are_types_compatible(c, fs, tt.ElemTypes[idx], ctor.field_types[idx]) {
					return false
				}
			}
			return true
		}
		return false
	case .CaseClass, .PlainClass:
		if desc == ctor.owner_qkey do return true
		if _, is_tr := c.traits[desc]; is_tr {
			if cls, has_cls := c.classes[ctor.owner_qkey]; has_cls {
				return extends_list_implements_trait(c, c.decl_sites[ctor.owner_qkey], cls.Extends, desc)
			}
		}
		return false
	case .SingletonObj:
		obj_desc := fmt.aprintf("object$%s", ctor.owner_qkey, allocator = c.arena)
		if desc == obj_desc || desc == ctor.owner_qkey do return true
		if _, is_tr := c.traits[desc]; is_tr {
			obj := c.objects[ctor.owner_qkey]
			return extends_list_implements_trait(c, c.decl_sites[ctor.owner_qkey], obj.Extends, desc)
		}
		return false
	case .EnumCase:
		if ctor.owner_qkey == "Option" {
			return desc == "Option" || (ctor.id == "Option#Some" && desc == "Some") || (ctor.id == "Option#None" && desc == "None")
		}
		if ctor.owner_qkey == "Result" {
			return desc == "Result" || (ctor.id == "Result#Ok" && desc == "Ok") || (ctor.id == "Result#Err" && desc == "Err")
		}
		if desc == ctor.owner_qkey do return true
		if _, is_tr := c.traits[desc]; is_tr {
			en := c.enum_decls[ctor.owner_qkey]
			return extends_list_implements_trait(c, c.decl_sites[ctor.owner_qkey], en.Extends, desc)
		}
		return false
	}
	return false
}

wildcard_covers_open_column :: proc(c: ^StCompiler, fs: ^FuncScope, pat: ast.StPattern, col_t: ^ast.StType) -> bool {
	if wp, is_wp := pat.(ast.StWildcardPattern); is_wp {
		if wp.TypeFilter == nil do return true
		tf_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, wp.TypeFilter)
		if tf_r == nil do return false
		if nt, is_nt := tf_r^.(ast.StNamedType); is_nt && nt.Name == "Any" do return true
		return col_t != nil && are_types_compatible(c, fs, tf_r, col_t)
	}
	return false
}

expand_leading_or_rows :: proc(pmat: [][]ast.StPattern, arena: mem.Allocator) -> [][]ast.StPattern {
	out := make([dynamic][]ast.StPattern, 0, len(pmat), arena)
	queue := make([dynamic][]ast.StPattern, 0, len(pmat), arena)
	for row in pmat do append(&queue, row)

	qidx := 0
	for qidx < len(queue) {
		row := queue[qidx]
		qidx += 1
		if len(row) > 0 {
			if orp, is_or := row[0].(ast.StOrPattern); is_or {
				r1 := make([]ast.StPattern, len(row), arena)
				r2 := make([]ast.StPattern, len(row), arena)
				r1[0] = orp.Left^
				r2[0] = orp.Right^
				copy(r1[1:], row[1:])
				copy(r2[1:], row[1:])
				append(&queue, r1)
				append(&queue, r2)
				continue
			}
		}
		append(&out, row)
	}
	return out[:]
}

specialize_row_for_ctor :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	row: []ast.StPattern,
	col_t: ^ast.StType,
	ctor: ExhaustCtor,
) -> ([]ast.StPattern, bool) {
	p0 := row[0]
	wild := ast.StPattern(ast.StWildcardPattern{Name = "_"})

	make_wild_head_row :: proc(arity: int, tail: []ast.StPattern, w: ast.StPattern, arena: mem.Allocator) -> []ast.StPattern {
		res := make([]ast.StPattern, arity + len(tail), arena)
		for i in 0 ..< arity do res[i] = w
		copy(res[arity:], tail)
		return res
	}

	make_sub_head_row :: proc(subs: []ast.StPattern, tail: []ast.StPattern, arena: mem.Allocator) -> []ast.StPattern {
		res := make([]ast.StPattern, len(subs) + len(tail), arena)
		copy(res[:len(subs)], subs)
		copy(res[len(subs):], tail)
		return res
	}

	switch p in p0 {
	case ast.StWildcardPattern:
		if wildcard_type_filter_covers_ctor(c, fs, p.TypeFilter, col_t, ctor) {
			return make_wild_head_row(ctor.arity, row[1:], wild, c.arena), true
		}
		return nil, false

	case ast.StLitPattern:
		if p.Lit != nil {
			if bl, is_bl := p.Lit^.(ast.StBoolLit); is_bl {
				if (bl.Value && ctor.kind == .BoolTrue) || (!bl.Value && ctor.kind == .BoolFalse) {
					return make_wild_head_row(0, row[1:], wild, c.arena), true
				}
			}
		}
		return nil, false

	case ast.StTuplePattern:
		if ctor.kind == .Tuple && len(p.Elems) == ctor.arity {
			return make_sub_head_row(p.Elems, row[1:], c.arena), true
		}
		return nil, false

	case ast.StVariantPattern:
		if _, _, is_un := resolve_unapply_extractor(c, fs, p); is_un {
			return nil, false
		}
		mtag, _, is_cc, is_cv := resolve_variant_pattern_target(c, fs, p)
		if is_cv do return nil, false

		switch ctor.kind {
		case .CaseClass:
			_, is_bcs := builtin_case_struct_field_types(ctor.owner_qkey, c.arena)
			if (!is_cc && !is_bcs) || mtag != ctor.owner_qkey do return nil, false
			if !p.HasParens {
				return make_wild_head_row(ctor.arity, row[1:], wild, c.arena), true
			}
			if len(p.SubPatterns) != ctor.arity do return nil, false
			return make_sub_head_row(p.SubPatterns, row[1:], c.arena), true

		case .SingletonObj:
			obj_tag := fmt.aprintf("object$%s", ctor.owner_qkey, allocator = c.arena)
			if !is_cc && !p.HasParens && mtag == obj_tag {
				return make_wild_head_row(0, row[1:], wild, c.arena), true
			}
			return nil, false

		case .EnumCase:
			if is_cc do return nil, false
			matched_case := false
			if mtag == ctor.id {
				matched_case = true
			} else if strings.index_byte(mtag, '#') < 0 {
				short_expected := ctor.id
				if h := strings.last_index_byte(ctor.id, '#'); h >= 0 {
					short_expected = ctor.id[h + 1:]
				}
				if mtag == short_expected && (ctor.owner_qkey == "Option" || ctor.owner_qkey == "Result") {
					matched_case = true
				}
			}
			if !matched_case do return nil, false
			if !p.HasParens && ctor.arity == 0 {
				return make_wild_head_row(0, row[1:], wild, c.arena), true
			}
			if !p.HasParens {
				return make_wild_head_row(ctor.arity, row[1:], wild, c.arena), true
			}
			if len(p.SubPatterns) != ctor.arity do return nil, false
			return make_sub_head_row(p.SubPatterns, row[1:], c.arena), true

		case .PlainClass, .BoolTrue, .BoolFalse, .Tuple:
			return nil, false
		}

	case ast.StConsPattern, ast.StListPattern, ast.StOrPattern:
		return nil, false
	}
	return nil, false
}

format_ctor_witness :: proc(ctor: ExhaustCtor, sub_witnesses: []string, compact_all_wildcards: bool, arena: mem.Allocator) -> string {
	if ctor.kind == .Tuple {
		b := strings.builder_make(arena)
		strings.write_byte(&b, '(')
		for sw, idx in sub_witnesses {
			if idx > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, sw)
		}
		strings.write_byte(&b, ')')
		return strings.to_string(b)
	}
	if ctor.arity == 0 || !ctor.takes_parens {
		return ctor.display
	}
	all_wild := true
	for sw in sub_witnesses {
		if sw != "_" {
			all_wild = false
			break
		}
	}
	if all_wild && compact_all_wildcards {
		return ctor.display
	}
	b := strings.builder_make(arena)
	strings.write_string(&b, ctor.display)
	strings.write_byte(&b, '(')
	for sw, idx in sub_witnesses {
		if idx > 0 do strings.write_string(&b, ", ")
		strings.write_string(&b, sw)
	}
	strings.write_byte(&b, ')')
	return strings.to_string(b)
}

// Returns uncovered pattern vector witnesses (`[][]string`, each of length `len(col_types)`),
// stopping once `max_witnesses` counterexamples have been discovered or `step_budget` is exhausted.
find_uncovered_pattern_vectors :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	raw_matrix: [][]ast.StPattern,
	col_types: []^ast.StType,
	compact_top_wildcards: bool,
	depth: int,
	step_budget: ^int,
	max_witnesses: int = 8,
) -> [][]string {
	if step_budget^ <= 0 {
		return nil
	}
	step_budget^ -= 1

	if len(raw_matrix) == 0 {
		w := make([]string, len(col_types), c.arena)
		for i in 0 ..< len(col_types) do w[i] = "_"
		res := make([][]string, 1, c.arena)
		res[0] = w
		return res
	}
	if len(col_types) == 0 || depth > 12 {
		return nil
	}

	pmat := expand_leading_or_rows(raw_matrix, c.arena)

	// Fast-path 1 (Maranget): if any row consists entirely of irrefutable wildcards across all
	// remaining columns, every inhabitant is covered — return immediately with 0 constructor splits.
	for row in pmat {
		all_cols_wild := len(row) >= len(col_types)
		if all_cols_wild {
			for j in 0 ..< len(col_types) {
				if !wildcard_covers_open_column(c, fs, row[j], col_types[j]) {
					all_cols_wild = false
					break
				}
			}
		}
		if all_cols_wild {
			return nil
		}
	}

	col0 := col_types[0]

	// Fast-path 2 (Maranget): if NO row discriminates on column 0 (every row has an irrefutable
	// wildcard at column 0), drop column 0 in O(rows) without splitting recursive ADT constructors!
	all_col0_wild := true
	for row in pmat {
		if !wildcard_covers_open_column(c, fs, row[0], col0) {
			all_col0_wild = false
			break
		}
	}

	ctors: []ExhaustCtor = nil
	is_closed := false
	if !all_col0_wild {
		ctors, is_closed = closed_constructors_for_type(c, fs, col0)
	}

	if all_col0_wild || !is_closed {
		// Open / infinite domain (or pure-wildcard column 0):
		// only rows whose column 0 is an irrefutable wildcard survive in the default matrix.
		def_rows := make([dynamic][]ast.StPattern, 0, len(pmat), c.arena)
		for row in pmat {
			if all_col0_wild || wildcard_covers_open_column(c, fs, row[0], col0) {
				append(&def_rows, row[1:])
			}
		}
		tail_vecs := find_uncovered_pattern_vectors(c, fs, def_rows[:], col_types[1:], false, depth + 1, step_budget, max_witnesses)
		if len(tail_vecs) == 0 do return nil
		out := make([][]string, len(tail_vecs), c.arena)
		for tv, idx in tail_vecs {
			v := make([]string, 1 + len(tv), c.arena)
			v[0] = "_"
			copy(v[1:], tv)
			out[idx] = v
		}
		return out
	}

	uncovered := make([dynamic][]string, 0, c.arena)
	for ctor in ctors {
		if len(uncovered) >= max_witnesses || step_budget^ <= 0 do break
		spec_rows := make([dynamic][]ast.StPattern, 0, len(pmat), c.arena)
		for row in pmat {
			if srow, ok := specialize_row_for_ctor(c, fs, row, col0, ctor); ok {
				append(&spec_rows, srow)
			}
		}
		sub_cols := make([]^ast.StType, ctor.arity + len(col_types) - 1, c.arena)
		for i in 0 ..< ctor.arity {
			if ctor.field_types != nil && i < len(ctor.field_types) {
				sub_cols[i] = ctor.field_types[i]
			}
		}
		copy(sub_cols[ctor.arity:], col_types[1:])

		sub_vecs := find_uncovered_pattern_vectors(c, fs, spec_rows[:], sub_cols, false, depth + 1, step_budget, max_witnesses - len(uncovered))
		for sv in sub_vecs {
			head_w := format_ctor_witness(ctor, sv[:ctor.arity], compact_top_wildcards && depth == 0 && len(spec_rows) == 0, c.arena)
			full_v := make([]string, 1 + len(col_types) - 1, c.arena)
			full_v[0] = head_w
			copy(full_v[1:], sv[ctor.arity:])
			append(&uncovered, full_v)
			if len(uncovered) >= max_witnesses do break
		}
	}
	return uncovered[:]
}

check_match_exhaustiveness :: proc(c: ^StCompiler, fs: ^FuncScope, m: ast.StMatch) {
	scrut_t := infer_concrete_expr_type(c, fs, m.Scrutinee, false)
	scrut_qtype := infer_static_type_qkey(c, fs, scrut_t, m.Scrutinee)
	if scrut_qtype == "" && m.Scrutinee != nil {
		if id, is_this := m.Scrutinee^.(ast.StIdent); is_this && id.Name == "this" {
			if fs.enclosing_enum != "" {
				scrut_qtype = fs.enclosing_enum
			} else if fs.enclosing_class != "" {
				scrut_qtype = fs.enclosing_class
			}
		}
	}
	if scrut_t == nil && scrut_qtype != "" {
		scrut_t = make_named_type(scrut_qtype, nil, c.arena)
	}
	if scrut_t == nil || !type_contains_closed_sum(c, fs, scrut_t) {
		return
	}

	rows := make([dynamic][]ast.StPattern, 0, len(m.Cases), c.arena)
	for mc in m.Cases {
		if mc.Guard != nil do continue
		r := make([]ast.StPattern, 1, c.arena)
		r[0] = mc.Pattern
		append(&rows, r)
	}

	_, is_top_enum := c.enums[scrut_qtype]
	tr_reg, is_top_trait := c.traits[scrut_qtype]
	is_top_sealed_trait := is_top_trait && tr_reg.decl.IsSealed

	col_types := [1]^ast.StType{scrut_t}
	step_budget := 4096
	missing_vecs := find_uncovered_pattern_vectors(c, fs, rows[:], col_types[:], is_top_enum || is_top_sealed_trait, 0, &step_budget)
	if len(missing_vecs) == 0 do return

	missing := make([dynamic]string, 0, len(missing_vecs), c.arena)
	seen := make(map[string]bool, allocator = c.arena)
	for mv in missing_vecs {
		if len(mv) > 0 && !seen[mv[0]] {
			seen[mv[0]] = true
			append(&missing, mv[0])
		}
	}
	if len(missing) == 0 do return

	kind_label := ""
	type_disp := ""
	note := "help: handle all cases or add a wildcard arm 'case _ => ...'"
	if is_top_enum {
		en_decl := c.enum_decls[scrut_qtype]
		kind_label = "enum "
		type_disp = en_decl.Name
		note = "help: handle all enum variants or add a wildcard arm 'case _ => ...'"
	} else if is_top_sealed_trait {
		kind_label = "sealed trait "
		type_disp = tr_reg.decl.Name
		note = fmt.tprintf("help: handle all subtypes of sealed trait '%s' or add a wildcard arm 'case _ => ...'", tr_reg.decl.Name)
	} else {
		type_disp = format_st_type(resolve_type_alias(c, fs.pkg_id, fs.file_imports, scrut_t), c.arena)
	}

	if len(missing) == 1 {
		compile_error_with_note(
			fs.filepath, note,
			"Compile error: non-exhaustive match on %s'%s' (missing case '%s')",
			kind_label, type_disp, missing[0],
		)
	} else {
		b := strings.builder_make(c.arena)
		for mn, idx in missing {
			if idx > 0 do strings.write_string(&b, ", ")
			fmt.sbprintf(&b, "'%s'", mn)
		}
		compile_error_with_note(
			fs.filepath, note,
			"Compile error: non-exhaustive match on %s'%s' (missing cases %s)",
			kind_label, type_disp, strings.to_string(b),
		)
	}
}

// ============================================================================
// Static & Generic Type Compatibility Verification
// ============================================================================

default_data_for_type :: proc(t: ^ast.StType, arena: mem.Allocator) -> types.Data {
	if t == nil {
		return types.data(nil, nil)
	}
	#partial switch nt in t^ {
	case ast.StNamedType:
		switch nt.Name {
		case "Int", "Long", "Byte", "UInt", "ULong":
			return types.data(i64(0), nil)
		case "Double":
			return types.data(f64(0.0), nil)
		case "Boolean":
			return types.data(false, nil)
		case "Char":
			return types.data(rune(0), nil)
		case "String":
			return types.data("", arena)
		}
	}
	return types.data(nil, nil)
}

is_spreadable_sequence_type :: proc(c: ^StCompiler, fs: ^FuncScope, seq_t: ^ast.StType) -> (elem_t: ^ast.StType, ok: bool) {
	if seq_t == nil do return nil, true
	rt := resolve_type_alias(c, fs.pkg_id, fs.file_imports, seq_t)
	if rt == nil do return nil, true
	if nt, is_nt := rt^.(ast.StNamedType); is_nt {
		if nt.Name == "Any" || is_active_type_param(fs, nt.Name) {
			return nil, true
		}
		head := canonicalize_type_head(c, fs, nt.Name)
		switch head {
		case "List", "Seq", "Array", "ArrayBuffer", "Deque", "PriorityQueue", "Set", "MutableSet", "Iterator", "Option":
			if len(nt.TypeArgs) >= 1 do return nt.TypeArgs[0], true
			return nil, true
		case "Map", "MutableMap":
			if len(nt.TypeArgs) == 2 {
				tup := new(ast.StType, c.arena)
				tup^ = ast.StTupleType{ElemTypes = nt.TypeArgs}
				return tup, true
			}
			return nil, true
		case "Range", "Bytes":
			return make_named_type("Int", nil, c.arena), true
		case "String":
			return make_named_type("Char", nil, c.arena), true
		}
		if _, _, has_tl := find_method_on_qtype(c, head, "toList"); has_tl {
			return infer_for_generator_elem_type(c, fs, rt), true
		}
	}
	return nil, false
}

map_call_arg_to_param_index :: proc(params: []ast.StParam, idx: int, aname: string) -> int {
	if aname != "" {
		for p, pi in params {
			if p.Name == aname {
				return pi
			}
		}
		return -1
	}
	if has_vararg_param(params) && idx >= len(params) - 1 {
		return len(params) - 1
	}
	return idx
}

can_match_params :: proc(params: []ast.StParam, args: []^ast.StExpr, arg_names: []string, arg_spreads: []bool = nil) -> bool {
	is_vararg := has_vararg_param(params)
	if !is_vararg {
		if arg_spreads != nil {
			for sp in arg_spreads {
				if sp do return false
			}
		}
		if len(args) > len(params) {
			return false
		}
		filled := make([]bool, len(params))
		defer delete(filled)

		seen_named := false
		for idx in 0 ..< len(args) {
			aname := arg_names[idx] if arg_names != nil && idx < len(arg_names) else ""
			if aname != "" {
				seen_named = true
				found := -1
				for p, pi in params {
					if p.Name == aname {
						found = pi
						break
					}
				}
				if found < 0 || filled[found] {
					return false
				}
				filled[found] = true
			} else {
				if seen_named || filled[idx] {
					return false
				}
				filled[idx] = true
			}
		}
		for p, pi in params {
			if !filled[pi] && p.Default == nil {
				return false
			}
		}
		return true
	}

	// Variadic parameter list: `params[0 ..< fixed_n]` are fixed, `params[fixed_n]` is variadic (`T*`)
	fixed_n := len(params) - 1
	var_name := params[fixed_n].Name
	filled := make([]bool, fixed_n)
	defer delete(filled)

	seen_named := false
	named_vararg_count := 0
	pos_vararg_count := 0

	for idx in 0 ..< len(args) {
		aname := arg_names[idx] if arg_names != nil && idx < len(arg_names) else ""
		is_sp := arg_spreads != nil && idx < len(arg_spreads) && arg_spreads[idx]
		if aname != "" {
			seen_named = true
			if aname == var_name {
				if pos_vararg_count > 0 || named_vararg_count > 0 {
					return false
				}
				named_vararg_count += 1
				continue
			}
			if is_sp {
				return false
			}
			found := -1
			for fi in 0 ..< fixed_n {
				if params[fi].Name == aname {
					found = fi
					break
				}
			}
			if found < 0 || filled[found] {
				return false
			}
			filled[found] = true
		} else {
			if seen_named {
				return false
			}
			if idx < fixed_n {
				if is_sp || filled[idx] {
					return false
				}
				filled[idx] = true
			} else {
				pos_vararg_count += 1
			}
		}
	}

	for fi in 0 ..< fixed_n {
		if !filled[fi] && params[fi].Default == nil {
			return false
		}
	}
	return true
}

ctor_params_types_match :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	cls: ast.StClassDecl,
	site: DeclSiteInfo,
	params: []ast.StParam,
	call: ast.StCall,
) -> bool {
	if !can_match_params(params, call.Args, call.ArgNames, call.ArgSpreads) {
		return false
	}
	tparam_set := make(map[string]bool, allocator = c.arena)
	for tp in cls.TypeParams do tparam_set[tp] = true
	bindings := make(map[string]^ast.StType, allocator = c.arena)
	if len(call.TypeArgs) == len(cls.TypeParams) {
		for tp, idx in cls.TypeParams {
			bindings[tp] = call.TypeArgs[idx]
		}
	}
	arg_elem_types := make([]^ast.StType, len(call.Args), c.arena)
	for idx in 0 ..< len(call.Args) {
		aname := call.ArgNames[idx] if call.ArgNames != nil && idx < len(call.ArgNames) else ""
		target_pi := map_call_arg_to_param_index(params, idx, aname)
		if target_pi < 0 || target_pi >= len(params) || params[target_pi].Type == nil {
			continue
		}
		at := infer_concrete_expr_type(c, fs, call.Args[idx], false)
		if at == nil do continue
		is_sp := is_call_arg_spread(call, idx)
		elem_at := infer_for_generator_elem_type(c, fs, at) if is_sp else at
		if is_sp && elem_at == nil do return false
		arg_elem_types[idx] = elem_at
		pt_q := qualify_def_site_type(c, site, params[target_pi].Type)
		unify_param_type(c, fs, pt_q, elem_at, tparam_set, &bindings)
	}
	for idx in 0 ..< len(call.Args) {
		elem_at := arg_elem_types[idx]
		if elem_at == nil do continue
		aname := call.ArgNames[idx] if call.ArgNames != nil && idx < len(call.ArgNames) else ""
		target_pi := map_call_arg_to_param_index(params, idx, aname)
		if target_pi < 0 || target_pi >= len(params) || params[target_pi].Type == nil {
			continue
		}
		pt_q := qualify_def_site_type(c, site, params[target_pi].Type)
		inst_pt := substitute_type_params(pt_q, bindings, c.arena)
		if !are_types_compatible(c, fs, inst_pt, elem_at) {
			return false
		}
	}
	return true
}

pick_matching_ctor :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	cls: ast.StClassDecl,
	site: DeclSiteInfo,
	call: ast.StCall,
	emit_err: bool = true,
) -> ([]ast.StParam, int) {
	if call.ArgNames == nil && !call_has_any_spread(call) {
		if cls.HasPrimaryCtor && !has_vararg_param(cls.Params) && len(cls.Params) == len(call.Args) &&
		   ctor_params_types_match(c, fs, cls, site, cls.Params, call) {
			return cls.Params, len(cls.Params)
		}
		for aux in cls.AuxCtors {
			if !has_vararg_param(aux.Params) && len(aux.Params) == len(call.Args) &&
			   ctor_params_types_match(c, fs, cls, site, aux.Params, call) {
				return aux.Params, len(aux.Params)
			}
		}
	}
	if cls.HasPrimaryCtor && ctor_params_types_match(c, fs, cls, site, cls.Params, call) {
		return cls.Params, len(cls.Params)
	}
	for aux in cls.AuxCtors {
		if ctor_params_types_match(c, fs, cls, site, aux.Params, call) {
			return aux.Params, len(aux.Params)
		}
	}
	// Fallback to arity/name match so `emit_resolved_args` reports the specific argument type error
	if call.ArgNames == nil && !call_has_any_spread(call) {
		if cls.HasPrimaryCtor && !has_vararg_param(cls.Params) && len(cls.Params) == len(call.Args) {
			return cls.Params, len(cls.Params)
		}
		for aux in cls.AuxCtors {
			if !has_vararg_param(aux.Params) && len(aux.Params) == len(call.Args) {
				return aux.Params, len(aux.Params)
			}
		}
	}
	if cls.HasPrimaryCtor && can_match_params(cls.Params, call.Args, call.ArgNames, call.ArgSpreads) {
		return cls.Params, len(cls.Params)
	}
	for aux in cls.AuxCtors {
		if can_match_params(aux.Params, call.Args, call.ArgNames, call.ArgSpreads) {
			return aux.Params, len(aux.Params)
		}
	}
	if emit_err {
		compile_error(fs.filepath, "Compile error: no constructor on '%s' matches %d argument(s)", cls.Name, len(call.Args))
	}
	return nil, 0
}

format_st_type :: proc(
	t: ^ast.StType,
	arena := context.allocator,
	nil_label: string = "<unknown>",
	expand_func: bool = false,
) -> string {
	if t == nil do return nil_label
	switch x in t^ {
	case ast.StNamedType:
		if x.Name == "$BranchAny" {
			if len(x.TypeArgs) == 0 {
				return "Any"
			}
			b := strings.builder_make(arena)
			for ta, idx in x.TypeArgs {
				if idx > 0 do strings.write_string(&b, " | ")
				strings.write_string(&b, format_st_type(ta, arena, nil_label, expand_func))
			}
			return strings.to_string(b)
		}
		base := short_qkey_display(x.Name)
		if len(x.TypeArgs) == 0 {
			return base
		}
		b := strings.builder_make(arena)
		strings.write_string(&b, base)
		strings.write_byte(&b, '[')
		for ta, idx in x.TypeArgs {
			if idx > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, format_st_type(ta, arena, nil_label, expand_func))
		}
		strings.write_byte(&b, ']')
		return strings.to_string(b)
	case ast.StTupleType:
		b := strings.builder_make(arena)
		strings.write_byte(&b, '(')
		for el, idx in x.ElemTypes {
			if idx > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, format_st_type(el, arena, nil_label, expand_func))
		}
		strings.write_byte(&b, ')')
		return strings.to_string(b)
	case ast.StFuncType:
		if !expand_func {
			return "<fn>"
		}
		b := strings.builder_make(arena)
		if len(x.ParamTypes) == 1 {
			strings.write_string(&b, format_st_type(x.ParamTypes[0], arena, nil_label, true))
		} else {
			strings.write_byte(&b, '(')
			for pt, idx in x.ParamTypes {
				if idx > 0 do strings.write_string(&b, ", ")
				strings.write_string(&b, format_st_type(pt, arena, nil_label, true))
			}
			strings.write_byte(&b, ')')
		}
		strings.write_string(&b, " => ")
		strings.write_string(&b, format_st_type(x.ReturnType, arena, nil_label, true))
		return strings.to_string(b)
	}
	return nil_label
}

is_active_type_param :: proc(fs: ^FuncScope, name: string) -> bool {
	if fs.active_type_params == nil do return false
	return fs.active_type_params[name]
}

canonicalize_type_head :: proc(c: ^StCompiler, fs: ^FuncScope, raw_name: string) -> string {
	if dot := strings.index_byte(raw_name, '.'); dot > 0 {
		pkg_alias := raw_name[:dot]
		member := raw_name[dot + 1:]
		if tpkg, is_p := resolve_import_alias(c, fs, pkg_alias); is_p {
			return pkg_qual(tpkg, member, c.arena)
		}
	}
	is_explicit_builtin_sel := false
	eff_name := raw_name
	if fs.file_imports != nil {
		if sel, has_sel := fs.file_imports.selective_syms[raw_name]; has_sel && sel.pkg_id == "$builtin$" {
			eff_name = sel.orig_name
			is_explicit_builtin_sel = true
		}
	}
	if !is_explicit_builtin_sel {
		if _, ok := c.classes[raw_name]; ok do return raw_name
		if _, ok := c.enums[raw_name]; ok do return raw_name
		if _, ok := c.traits[raw_name]; ok do return raw_name
		if _, ok := c.objects[raw_name]; ok do return raw_name
		if qcls, ok := resolve_pkg_class(c, fs, raw_name); ok do return qcls
		if qen, _, ok := resolve_pkg_enum(c, fs, raw_name); ok do return qen
		if qtr, ok := resolve_pkg_trait(c, fs.pkg_id, fs.file_imports, raw_name); ok do return qtr
		if qobj, ok := resolve_pkg_object(c, fs, raw_name); ok do return qobj
	}
	switch eff_name {
	case "Bool":
		return "Boolean"
	case "View":
		return "Iterator"
	case "Task":
		return "Future"
	case "Int", "Long", "Short", "Byte", "UInt", "ULong", "Double", "Float", "Boolean", "Char", "String", "Unit", "Any", "Nothing", "$BranchAny",
	     "List", "Seq", "Array", "Range", "Iterator", "Ordering", "Option", "Result", "IoError", "NetError",
	     "Bytes", "ArrayBuffer", "Deque", "PriorityQueue", "Map", "MutableMap", "Set", "MutableSet",
	     "StringBuilder", "Regex", "RegexMatch", "File", "SeekFrom", "FileStat", "DirEntry",
	     "ProcessResult", "ChildProcess", "DateTime", "Duration",
	     "ParsedUrl", "Json", "CliSpec", "ParsedArgs",
	     "TcpStream", "TcpListener", "UdpSocket", "UnixStream", "UnixListener",
	     "HttpRequest", "HttpResponse", "HttpServer",
	     "TarEntry", "ZipEntry",
	     "Future", "Channel", "Mutex", "AtomicInt", "Poll", "Signal",
	     "Ffi", "DynLib", "FfiFn", "CPtr",
	     "StdIn", "StdOut", "StdErr", "Console":
		return eff_name
	}
	return raw_name
}

unify_param_type :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	param_t: ^ast.StType,
	arg_t: ^ast.StType,
	tparam_set: map[string]bool,
	bindings: ^map[string]^ast.StType,
) {
	if param_t == nil || arg_t == nil do return
	resolved_p := resolve_type_alias(c, fs.pkg_id, fs.file_imports, param_t)
	resolved_a := resolve_type_alias(c, fs.pkg_id, fs.file_imports, arg_t)
	if resolved_p == nil || resolved_a == nil do return

	#partial switch pt in resolved_p^ {
	case ast.StNamedType:
		if len(pt.TypeArgs) == 0 && tparam_set[pt.Name] {
			if ant, is_ant := resolved_a^.(ast.StNamedType); is_ant && ant.Name == "Nothing" {
				return
			}
			if _, exists := bindings[pt.Name]; !exists {
				bindings[pt.Name] = resolved_a
			}
			return
		}
		if at, is_at := resolved_a^.(ast.StNamedType); is_at && len(pt.TypeArgs) > 0 {
			p_head := canonicalize_type_head(c, fs, pt.Name)
			a_head := canonicalize_type_head(c, fs, at.Name)
			if (p_head == a_head || (p_head == "Seq" && (a_head == "List" || a_head == "Array" || a_head == "ArrayBuffer" || a_head == "Deque"))) &&
			   len(pt.TypeArgs) == len(at.TypeArgs) {
				for idx in 0 ..< len(pt.TypeArgs) {
					unify_param_type(c, fs, pt.TypeArgs[idx], at.TypeArgs[idx], tparam_set, bindings)
				}
			} else if tr_p, is_tr := c.traits[p_head]; is_tr && len(pt.TypeArgs) == len(tr_p.decl.TypeParams) && owner_implements_trait(c, a_head, p_head) {
				ob := extract_owner_type_bindings_for_target(c, fs, a_head, resolved_a, p_head)
				if len(ob) == len(tr_p.decl.TypeParams) {
					for tp, idx in tr_p.decl.TypeParams {
						unify_param_type(c, fs, pt.TypeArgs[idx], ob[tp], tparam_set, bindings)
					}
				}
			}
		}
	case ast.StTupleType:
		if at, is_at := resolved_a^.(ast.StTupleType); is_at && len(pt.ElemTypes) == len(at.ElemTypes) {
			for idx in 0 ..< len(pt.ElemTypes) {
				unify_param_type(c, fs, pt.ElemTypes[idx], at.ElemTypes[idx], tparam_set, bindings)
			}
		}
	}
}

is_seq_collection_head :: proc(h: string) -> bool {
	return h == "List" || h == "Array" || h == "ArrayBuffer" || h == "Deque" || h == "Seq"
}

collect_owner_all_traits :: proc(c: ^StCompiler, owner_q: string) -> []string {
	eff_q := owner_q[7:] if strings.has_prefix(owner_q, "object$") else owner_q
	tkeys := make([dynamic]string, 0, c.arena)
	if rt, is_tr := c.traits[eff_q]; is_tr {
		append(&tkeys, eff_q)
		if len(rt.decl.Extends) > 0 {
			collect_all_traits_rec(c, rt.site.pkg_id, rt.site.file_imports, rt.decl.Extends, &tkeys, rt.site.filepath)
		}
		return tkeys[:]
	}
	site, ext_names, _, ok_e := owner_extends_info(c, owner_q)
	if ok_e && len(ext_names) > 0 {
		collect_all_traits_rec(c, site.pkg_id, site.file_imports, ext_names, &tkeys, site.filepath)
	}
	return tkeys[:]
}

find_unique_common_trait_type :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	ha: string,
	ra: ^ast.StType,
	hb: string,
	rb: ^ast.StType,
) -> ^ast.StType {
	ta := collect_owner_all_traits(c, ha)
	if len(ta) == 0 do return nil
	tb := collect_owner_all_traits(c, hb)
	if len(tb) == 0 do return nil

	common := make([dynamic]string, 0, min(len(ta), len(tb)), c.arena)
	for tq in ta {
		if slice.contains(tb, tq) && !slice.contains(common[:], tq) {
			append(&common, tq)
		}
	}
	if len(common) == 0 do return nil

	most_specific := make([dynamic]string, 0, len(common), c.arena)
	for cand in common {
		subsumed := false
		for other in common {
			if other != cand && owner_implements_trait(c, other, cand) {
				subsumed = true
				break
			}
		}
		if !subsumed {
			append(&most_specific, cand)
		}
	}
	if len(most_specific) != 1 do return nil

	best_tr := most_specific[0]
	tr_reg, ok_tr := c.traits[best_tr]
	if !ok_tr do return nil
	if len(tr_reg.decl.TypeParams) == 0 {
		return make_named_type(best_tr, nil, c.arena)
	}
	ob_a := extract_owner_type_bindings_for_target(c, fs, ha, ra, best_tr)
	ob_b := extract_owner_type_bindings_for_target(c, fs, hb, rb, best_tr)
	targs := make([]^ast.StType, len(tr_reg.decl.TypeParams), c.arena)
	for tp, idx in tr_reg.decl.TypeParams {
		ba, oka := ob_a[tp]
		bb, okb := ob_b[tp]
		if !oka || !okb || ba == nil || bb == nil {
			return make_named_type(best_tr, nil, c.arena)
		}
		mt := merge_branch_types(c, fs, ba, bb)
		targs[idx] = mt if mt != nil else make_named_type("Any", nil, c.arena)
	}
	return make_named_type(best_tr, targs, c.arena)
}

is_branch_any_type :: proc(t: ^ast.StType) -> bool {
	if t == nil do return false
	if nt, is_nt := t^.(ast.StNamedType); is_nt {
		return nt.Name == "$BranchAny"
	}
	return false
}

make_branch_union_type :: proc(c: ^StCompiler, fs: ^FuncScope, ra: ^ast.StType, rb: ^ast.StType) -> ^ast.StType {
	arms := make([dynamic]^ast.StType, 0, 4, c.arena)
	append_arm :: proc(c: ^StCompiler, fs: ^FuncScope, arms: ^[dynamic]^ast.StType, cand: ^ast.StType) {
		if cand == nil do return
		if nt, is_nt := cand^.(ast.StNamedType); is_nt {
			if nt.Name == "Nothing" do return
			if nt.Name == "$BranchAny" {
				for sub in nt.TypeArgs {
					append_arm(c, fs, arms, sub)
				}
				return
			}
		}
		for existing, idx in arms^ {
			if !is_branch_any_type(existing) && are_types_compatible(c, fs, existing, cand) {
				return
			}
			if !is_branch_any_type(cand) && are_types_compatible(c, fs, cand, existing) {
				arms^[idx] = cand
				return
			}
		}
		if len(arms^) < 8 {
			append(arms, cand)
		}
	}
	append_arm(c, fs, &arms, ra)
	append_arm(c, fs, &arms, rb)
	if len(arms) == 0 do return make_named_type("Nothing", nil, c.arena)
	if len(arms) == 1 do return arms[0]
	return make_named_type("$BranchAny", arms[:], c.arena)
}

merge_branch_types :: proc(c: ^StCompiler, fs: ^FuncScope, a: ^ast.StType, b: ^ast.StType) -> ^ast.StType {
	if a == nil || b == nil do return nil
	ra := resolve_type_alias(c, fs.pkg_id, fs.file_imports, a)
	rb := resolve_type_alias(c, fs.pkg_id, fs.file_imports, b)
	if ra == nil || rb == nil do return nil

	if na, ok_a := ra^.(ast.StNamedType); ok_a {
		if na.Name == "Nothing" do return rb
		if na.Name == "Any" do return rb
	}
	if nb, ok_b := rb^.(ast.StNamedType); ok_b {
		if nb.Name == "Nothing" do return ra
		if nb.Name == "Any" do return ra
	}

	if is_branch_any_type(ra) || is_branch_any_type(rb) {
		return make_branch_union_type(c, fs, ra, rb)
	}

	if na, ok_a := ra^.(ast.StNamedType); ok_a {
		if nb, ok_b := rb^.(ast.StNamedType); ok_b {
			ha := canonicalize_type_head(c, fs, na.Name)
			hb := canonicalize_type_head(c, fs, nb.Name)
			if ha == hb {
				if len(na.TypeArgs) == len(nb.TypeArgs) && len(na.TypeArgs) > 0 {
					merged := make([]^ast.StType, len(na.TypeArgs), c.arena)
					for i in 0 ..< len(na.TypeArgs) {
						mt := merge_branch_types(c, fs, na.TypeArgs[i], nb.TypeArgs[i])
						if mt == nil {
							merged[i] = make_named_type("Any", nil, c.arena)
						} else {
							merged[i] = mt
						}
					}
					return make_named_type(ha, merged, c.arena)
				}
				if len(na.TypeArgs) > 0 do return ra
				return rb
			}
			if is_seq_collection_head(ha) && is_seq_collection_head(hb) {
				if len(na.TypeArgs) == 1 && len(nb.TypeArgs) == 1 {
					mt := merge_branch_types(c, fs, na.TypeArgs[0], nb.TypeArgs[0])
					targs := make([]^ast.StType, 1, c.arena)
					targs[0] = mt if mt != nil else make_named_type("Any", nil, c.arena)
					return make_named_type("Seq", targs, c.arena)
				}
				if len(na.TypeArgs) == 1 {
					return make_named_type("Seq", na.TypeArgs, c.arena)
				}
				if len(nb.TypeArgs) == 1 {
					return make_named_type("Seq", nb.TypeArgs, c.arena)
				}
				return make_named_type("Seq", nil, c.arena)
			}
			if common_tr := find_unique_common_trait_type(c, fs, ha, ra, hb, rb); common_tr != nil {
				return common_tr
			}
		}
	}
	if ta, ok_ta := ra^.(ast.StTupleType); ok_ta {
		if tb, ok_tb := rb^.(ast.StTupleType); ok_tb && len(ta.ElemTypes) == len(tb.ElemTypes) {
			merged_el := make([]^ast.StType, len(ta.ElemTypes), c.arena)
			all_ok := true
			for idx in 0 ..< len(ta.ElemTypes) {
				mt := merge_branch_types(c, fs, ta.ElemTypes[idx], tb.ElemTypes[idx])
				if mt == nil {
					all_ok = false
					break
				}
				merged_el[idx] = mt
			}
			if all_ok {
				out := new(ast.StType, c.arena)
				out^ = ast.StTupleType{ElemTypes = merged_el}
				return out
			}
		}
	}
	if are_types_compatible(c, fs, ra, rb) do return ra
	if are_types_compatible(c, fs, rb, ra) do return rb
	return make_branch_union_type(c, fs, ra, rb)
}

@(thread_local) active_infer_keys: [24]string
@(thread_local) active_infer_depth: int

try_enter_type_infer :: proc(key: string) -> bool {
	if active_infer_depth >= len(active_infer_keys) {
		return false
	}
	for i in 0 ..< active_infer_depth {
		if active_infer_keys[i] == key {
			return false
		}
	}
	active_infer_keys[active_infer_depth] = key
	active_infer_depth += 1
	return true
}

leave_type_infer :: proc() {
	if active_infer_depth > 0 {
		active_infer_depth -= 1
	}
}

infer_method_effective_return_type :: proc(
	c: ^StCompiler,
	md: ast.StMethodDecl,
	msite: DeclSiteInfo,
	owner_class: string = "",
	owner_obj: string = "",
	owner_enum: string = "",
) -> ^ast.StType {
	if md.ReturnType != nil {
		return md.ReturnType
	}
	if md.Body == nil {
		return nil
	}
	owner_tag := owner_class if owner_class != "" else (owner_obj if owner_obj != "" else owner_enum)
	key := fmt.tprintf("fn$%s#%s#%s", msite.pkg_id, owner_tag, md.Name)
	if !try_enter_type_infer(key) {
		return nil
	}
	defer leave_type_infer()

	has_this := owner_class != "" || owner_obj != "" || owner_enum != ""
	mfs := make_func_scope(c.arena, msite.pkg_id, msite.filepath, msite.file_imports, owner_class, owner_obj, owner_enum, has_this)
	register_type_params_and_bounds(&mfs, md.TypeParams, md.TypeBounds)
	for p in md.Params {
		if p.Name != "" && p.Name != "_" {
			eff_pt := param_effective_type(p, c.arena)
			_ = bind_local(&mfs, p.Name, p.IsVar, false, infer_static_type_qkey(c, &mfs, eff_pt, nil), eff_pt)
		}
	}
	return infer_concrete_expr_type(c, &mfs, md.Body, false)
}

infer_for_generator_elem_type :: proc(c: ^StCompiler, fs: ^FuncScope, coll_t: ^ast.StType) -> ^ast.StType {
	if coll_t == nil do return nil
	coll_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, coll_t)
	if coll_r == nil do return nil
	if nt, is_nt := coll_r^.(ast.StNamedType); is_nt {
		head := canonicalize_type_head(c, fs, nt.Name)
		switch head {
		case "List", "Seq", "Array", "ArrayBuffer", "Deque", "PriorityQueue", "Set", "MutableSet", "Iterator", "Option", "Channel":
			if len(nt.TypeArgs) >= 1 do return nt.TypeArgs[0]
		case "Result":
			if len(nt.TypeArgs) >= 1 do return nt.TypeArgs[0]
		case "Map", "MutableMap":
			if len(nt.TypeArgs) == 2 {
				tup := new(ast.StType, c.arena)
				tup^ = ast.StTupleType{ElemTypes = nt.TypeArgs}
				return tup
			}
		case "Range", "Bytes":
			return make_named_type("Int", nil, c.arena)
		case "String":
			return make_named_type("Char", nil, c.arena)
		}
	}
	return nil
}

resolve_for_clause_bind_type :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	cl: ast.StForClause,
	inferred_t: ^ast.StType,
	check_err: bool,
) -> ^ast.StType {
	if cl.Type == nil {
		return inferred_t
	}
	ann_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, cl.Type)
	if check_err && ann_r != nil {
		if cl.Kind == .ValBind {
			check_type_assignable(c, fs, ann_r, cl.Expr, "for binding")
		} else if cl.Kind == .Generator && inferred_t != nil {
			if !are_types_compatible(c, fs, ann_r, inferred_t) {
				saved := enter_node(cl.Expr)
				defer current_src_pos = saved
				compile_error(
					fs.filepath,
					"Type error in for generator: element type '%s' is not assignable to declared type '%s'",
					format_st_type(inferred_t, c.arena),
					format_st_type(ann_r, c.arena),
				)
			}
		}
	}
	return ann_r if ann_r != nil else cl.Type
}

bind_inferred_pattern_types :: proc(c: ^StCompiler, fs: ^FuncScope, pat: ast.StPattern, expected_t: ^ast.StType) {
	exp_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, expected_t) if expected_t != nil else nil
	switch p in pat {
	case ast.StWildcardPattern:
		if p.Name != "" && p.Name != "_" {
			bt := p.TypeFilter if p.TypeFilter != nil else exp_r
			_ = bind_local(fs, p.Name, false, false, infer_static_type_qkey(c, fs, bt, nil), bt)
		}
	case ast.StTuplePattern:
		var_elems: []^ast.StType = nil
		if exp_r != nil {
			if tt, is_tt := exp_r^.(ast.StTupleType); is_tt && len(tt.ElemTypes) == len(p.Elems) {
				var_elems = tt.ElemTypes
			}
		}
		for sub, idx in p.Elems {
			sub_t: ^ast.StType = var_elems[idx] if var_elems != nil else nil
			bind_inferred_pattern_types(c, fs, sub, sub_t)
		}
	case ast.StConsPattern:
		elem_t: ^ast.StType = nil
		if exp_r != nil {
			if nt, is_nt := exp_r^.(ast.StNamedType); is_nt && len(nt.TypeArgs) >= 1 {
				elem_t = nt.TypeArgs[0]
			}
		}
		if p.Head != nil do bind_inferred_pattern_types(c, fs, p.Head^, elem_t)
		if p.Tail != nil {
			tail_t: ^ast.StType = exp_r
			if tail_t == nil && elem_t != nil {
				targs := make([]^ast.StType, 1, c.arena)
				targs[0] = elem_t
				tail_t = make_named_type("List", targs, c.arena)
			}
			bind_inferred_pattern_types(c, fs, p.Tail^, tail_t)
		}
	case ast.StListPattern:
		elem_t: ^ast.StType = nil
		if exp_r != nil {
			if nt, is_nt := exp_r^.(ast.StNamedType); is_nt && len(nt.TypeArgs) >= 1 {
				elem_t = nt.TypeArgs[0]
			}
		}
		for sub in p.Elems {
			bind_inferred_pattern_types(c, fs, sub, elem_t)
		}
	case ast.StVariantPattern:
		// Built-in `Option` / `Result` / `SeekFrom` / `Json` variant destructuring
		if (p.EnumName == "" || p.EnumName == "Option") && p.TagName == "Some" && len(p.SubPatterns) == 1 {
			inner_t: ^ast.StType = nil
			if exp_r != nil {
				if nt, is_nt := exp_r^.(ast.StNamedType); is_nt && canonicalize_type_head(c, fs, nt.Name) == "Option" && len(nt.TypeArgs) >= 1 {
					inner_t = nt.TypeArgs[0]
				}
			}
			bind_inferred_pattern_types(c, fs, p.SubPatterns[0], inner_t)
			return
		}
		if (p.EnumName == "" || p.EnumName == "Result") && (p.TagName == "Ok" || p.TagName == "Err") && len(p.SubPatterns) == 1 {
			inner_t: ^ast.StType = nil
			if exp_r != nil {
				if nt, is_nt := exp_r^.(ast.StNamedType); is_nt && canonicalize_type_head(c, fs, nt.Name) == "Result" {
					if p.TagName == "Ok" && len(nt.TypeArgs) >= 1 {
						inner_t = nt.TypeArgs[0]
					} else if p.TagName == "Err" && len(nt.TypeArgs) >= 2 {
						inner_t = nt.TypeArgs[1]
					}
				}
			}
			bind_inferred_pattern_types(c, fs, p.SubPatterns[0], inner_t)
			return
		}
		mtag, cls, is_cc, is_cv := resolve_variant_pattern_target(c, fs, p)
		if is_cv do return
		if is_cc {
			qcls := mtag
			site := c.decl_sites[qcls]
			bindings := extract_owner_type_bindings(c, cls.TypeParams, exp_r)
			for sub, idx in p.SubPatterns {
				ft: ^ast.StType = nil
				if idx < len(cls.Params) && cls.Params[idx].Type != nil {
					ft = substitute_type_params(qualify_def_site_type(c, site, cls.Params[idx].Type), bindings, c.arena)
				}
				bind_inferred_pattern_types(c, fs, sub, ft)
			}
			return
		}
		if bfields, is_bcs := builtin_case_struct_field_types(mtag, c.arena); is_bcs {
			for sub, idx in p.SubPatterns {
				ft: ^ast.StType = bfields[idx] if idx < len(bfields) else nil
				bind_inferred_pattern_types(c, fs, sub, ft)
			}
			return
		}
		if hash := strings.last_index_byte(mtag, '#'); hash > 0 {
			qen := mtag[:hash]
			cname := mtag[hash + 1:]
			if emap, has_en := c.enums[qen]; has_en {
				if ec, has_ec := emap[cname]; has_ec {
					en_decl := c.enum_decls[qen]
					site := c.decl_sites[qen]
					bindings := extract_owner_type_bindings(c, en_decl.TypeParams, exp_r)
					for sub, idx in p.SubPatterns {
						ft: ^ast.StType = nil
						if idx < len(ec.Params) && ec.Params[idx].Type != nil {
							ft = substitute_type_params(qualify_def_site_type(c, site, ec.Params[idx].Type), bindings, c.arena)
						}
						bind_inferred_pattern_types(c, fs, sub, ft)
					}
					return
				}
			}
			if len(p.SubPatterns) == 1 {
				var_t: ^ast.StType = nil
				switch qen {
				case "IoError", "NetError":
					var_t = make_named_type("String", nil, c.arena)
				case "SeekFrom":
					var_t = make_named_type("Int", nil, c.arena)
				case "Json":
					switch cname {
					case "Bool": var_t = make_named_type("Boolean", nil, c.arena)
					case "Num":  var_t = make_named_type("Double", nil, c.arena)
					case "Str":  var_t = make_named_type("String", nil, c.arena)
					case "Arr":
						la := make([]^ast.StType, 1, c.arena)
						la[0] = make_named_type("Json", nil, c.arena)
						var_t = make_named_type("List", la, c.arena)
					case "Obj":
						ma := make([]^ast.StType, 2, c.arena)
						ma[0] = make_named_type("String", nil, c.arena)
						ma[1] = make_named_type("Json", nil, c.arena)
						var_t = make_named_type("Map", ma, c.arena)
					}
				}
				if var_t != nil {
					bind_inferred_pattern_types(c, fs, p.SubPatterns[0], var_t)
				}
			}
		}
	case ast.StOrPattern:
		if p.Left != nil && p.Right != nil {
			saved_slot := fs.next_slot
			push_block_scope(fs, c.arena)
			bind_inferred_pattern_types(c, fs, p.Left^, exp_r)
			left_bindings := fs.scopes[len(fs.scopes) - 1]
			pop_block_scope(fs)
			fs.next_slot = saved_slot

			push_block_scope(fs, c.arena)
			bind_inferred_pattern_types(c, fs, p.Right^, exp_r)
			right_bindings := fs.scopes[len(fs.scopes) - 1]
			pop_block_scope(fs)
			fs.next_slot = saved_slot

			for vname, lb in left_bindings {
				merged_t := lb.static_type
				if rb, has_r := right_bindings[vname]; has_r {
					merged_t = merge_branch_types(c, fs, lb.static_type, rb.static_type)
				}
				_ = bind_local(fs, vname, false, false, infer_static_type_qkey(c, fs, merged_t, nil), merged_t)
			}
			for vname, rb in right_bindings {
				if _, has_l := left_bindings[vname]; !has_l {
					_ = bind_local(fs, vname, false, false, infer_static_type_qkey(c, fs, rb.static_type, nil), rb.static_type)
				}
			}
		} else if p.Left != nil {
			bind_inferred_pattern_types(c, fs, p.Left^, exp_r)
		} else if p.Right != nil {
			bind_inferred_pattern_types(c, fs, p.Right^, exp_r)
		}
	case ast.StLitPattern:
	}
}

infer_callable_arg_return_type :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	fn_expr: ^ast.StExpr,
	expected_param_types: []^ast.StType,
) -> ^ast.StType {
	if fn_expr == nil do return nil
	if lam, is_lam := fn_expr^.(ast.StLambda); is_lam {
		push_block_scope(fs, c.arena)
		defer pop_block_scope(fs)
		lam_pt0: ^ast.StType = lam.ParamTypes[0] if (lam.ParamTypes != nil && len(lam.ParamTypes) > 0) else nil
		if len(lam.Params) == 1 && len(expected_param_types) > 1 && lam_pt0 == nil {
			tup := new(ast.StType, c.arena)
			tup^ = ast.StTupleType{ElemTypes = expected_param_types}
			if lam.Params[0] != "" && lam.Params[0] != "_" {
				_ = bind_local(fs, lam.Params[0], false, false, "", tup)
			}
		} else if len(lam.Params) > 1 && len(expected_param_types) == 1 && expected_param_types[0] != nil {
			et0 := resolve_type_alias(c, fs.pkg_id, fs.file_imports, expected_param_types[0])
			if et0 != nil {
				if tt, is_tt := et0^.(ast.StTupleType); is_tt && len(tt.ElemTypes) == len(lam.Params) {
					for pname, idx in lam.Params {
						explicit_pt: ^ast.StType = lam.ParamTypes[idx] if (lam.ParamTypes != nil && idx < len(lam.ParamTypes)) else nil
						pt := explicit_pt if explicit_pt != nil else tt.ElemTypes[idx]
						if pname != "" && pname != "_" {
							_ = bind_local(fs, pname, false, false, infer_static_type_qkey(c, fs, pt, nil), pt)
						}
					}
					return infer_concrete_expr_type(c, fs, lam.Body, false)
				}
			}
			for pname, idx in lam.Params {
				explicit_pt: ^ast.StType = lam.ParamTypes[idx] if (lam.ParamTypes != nil && idx < len(lam.ParamTypes)) else nil
				pt: ^ast.StType = explicit_pt if explicit_pt != nil else (expected_param_types[idx] if idx < len(expected_param_types) else nil)
				if pname != "" && pname != "_" {
					_ = bind_local(fs, pname, false, false, infer_static_type_qkey(c, fs, pt, nil), pt)
				}
			}
		} else {
			for pname, idx in lam.Params {
				explicit_pt: ^ast.StType = lam.ParamTypes[idx] if (lam.ParamTypes != nil && idx < len(lam.ParamTypes)) else nil
				pt: ^ast.StType = explicit_pt if explicit_pt != nil else (expected_param_types[idx] if idx < len(expected_param_types) else nil)
				if pname != "" && pname != "_" {
					_ = bind_local(fs, pname, false, false, infer_static_type_qkey(c, fs, pt, nil), pt)
				}
			}
		}
		return infer_concrete_expr_type(c, fs, lam.Body, false)
	}
	if id, is_id := fn_expr^.(ast.StIdent); is_id {
		if ldef, is_ldef := lookup_local_def(fs, id.Name); is_ldef {
			cur_site := DeclSiteInfo{pkg_id = fs.pkg_id, filepath = fs.filepath, file_imports = fs.file_imports}
			if eff_r := infer_method_effective_return_type(c, ldef, cur_site); eff_r != nil && len(ldef.TypeParams) == 0 {
				return qualify_def_site_type(c, cur_site, eff_r)
			}
		}
		if qfn, md, is_tf := resolve_pkg_func(c, fs, id.Name); is_tf {
			site := c.decl_sites[qfn]
			if eff_r := infer_method_effective_return_type(c, md, site); eff_r != nil {
				if len(md.TypeParams) == 0 {
					return qualify_def_site_type(c, site, eff_r)
				}
				tparam_set := make(map[string]bool, allocator = c.arena)
				for tp in md.TypeParams do tparam_set[tp] = true
				bindings := make(map[string]^ast.StType, allocator = c.arena)
				for p, idx in md.Params {
					if idx < len(expected_param_types) && p.Type != nil && expected_param_types[idx] != nil {
						unify_param_type(c, fs, qualify_def_site_type(c, site, p.Type), expected_param_types[idx], tparam_set, &bindings)
					}
				}
				all_bound := true
				for tp in md.TypeParams {
					if _, ok := bindings[tp]; !ok {
						all_bound = false
						break
					}
				}
				if all_bound {
					return substitute_type_params(qualify_def_site_type(c, site, eff_r), bindings, c.arena)
				}
			}
		}
	}
	ft := infer_concrete_expr_type(c, fs, fn_expr, false)
	if ft != nil {
		if fn_t, is_fn := ft^.(ast.StFuncType); is_fn {
			return fn_t.ReturnType
		}
	}
	return nil
}

split_top_level_type_commas :: proc(s: string, arena: mem.Allocator) -> []string {
	parts := make([dynamic]string, 0, 2, arena)
	depth_brack := 0
	depth_paren := 0
	start := 0
	for i := 0; i < len(s); i += 1 {
		switch s[i] {
		case '[': depth_brack += 1
		case ']': if depth_brack > 0 do depth_brack -= 1
		case '(': depth_paren += 1
		case ')': if depth_paren > 0 do depth_paren -= 1
		case ',':
			if depth_brack == 0 && depth_paren == 0 {
				append(&parts, strings.trim_space(s[start:i]))
				start = i + 1
			}
		}
	}
	append(&parts, strings.trim_space(s[start:]))
	return parts[:]
}

parse_catalog_ret_type :: proc(ret_str: string, recv_type: ^ast.StType, arena: mem.Allocator) -> ^ast.StType {
	s := strings.trim_space(ret_str)
	if s == "" || s == "Any" || s == "Nothing" || strings.contains(s, "|") || strings.contains(s, "=>") {
		return nil
	}
	t0: ^ast.StType = nil
	t1: ^ast.StType = nil
	recv_head := ""
	if recv_type != nil {
		if nt, is_nt := recv_type^.(ast.StNamedType); is_nt {
			recv_head = nt.Name
			if len(nt.TypeArgs) >= 1 do t0 = nt.TypeArgs[0]
			if len(nt.TypeArgs) >= 2 do t1 = nt.TypeArgs[1]
		}
	}
	switch s {
	case "T":
		return t0
	case "K":
		return t0
	case "V":
		return t1 if (recv_head == "Map" || recv_head == "MutableMap") else t0
	case "E":
		return t1
	case "U", "F":
		return nil
	}
	if len(s) >= 2 && s[0] == '(' && s[len(s) - 1] == ')' {
		inner_parts := split_top_level_type_commas(s[1 : len(s) - 1], arena)
		if len(inner_parts) >= 2 {
			elems := make([]^ast.StType, len(inner_parts), arena)
			for p, idx in inner_parts {
				et := parse_catalog_ret_type(p, recv_type, arena)
				if et == nil do return nil
				elems[idx] = et
			}
			tup := new(ast.StType, arena)
			tup^ = ast.StTupleType{ElemTypes = elems}
			return tup
		}
	}
	if brk := strings.index_byte(s, '['); brk > 0 && s[len(s) - 1] == ']' {
		head := strings.trim_space(s[:brk])
		inner_parts := split_top_level_type_commas(s[brk + 1 : len(s) - 1], arena)
		targs := make([]^ast.StType, len(inner_parts), arena)
		for p, idx in inner_parts {
			at := parse_catalog_ret_type(p, recv_type, arena)
			if at == nil {
				if head == "List" || head == "Array" || head == "Set" || head == "Iterator" || head == "Option" || head == "Result" || head == "Map" {
					return make_named_type(head, nil, arena)
				}
				return nil
			}
			targs[idx] = at
		}
		return make_named_type(head, targs, arena)
	}
	return make_named_type(s, nil, arena)
}

infer_concrete_expr_type :: proc(c: ^StCompiler, fs: ^FuncScope, expr: ^ast.StExpr, emit_diagnostics: bool = true) -> ^ast.StType {
	if expr == nil do return nil
	saved_pos := enter_node(expr)
	defer current_src_pos = saved_pos
	#partial switch e in expr^ {
	case ast.StIntLit:
		return make_named_type("ULong" if e.IsUnsigned else "Int", nil, c.arena)
	case ast.StUnary:
		ot := infer_concrete_expr_type(c, fs, e.Operand, emit_diagnostics)
		if e.Op == "!" {
			return make_named_type("Boolean", nil, c.arena)
		}
		if e.Op == "-" || e.Op == "~" {
			return ot
		}
		return nil
	case ast.StFloatLit:
		return make_named_type("Double", nil, c.arena)
	case ast.StBoolLit:
		return make_named_type("Boolean", nil, c.arena)
	case ast.StCharLit:
		return make_named_type("Char", nil, c.arena)
	case ast.StStringLit:
		return make_named_type("String", nil, c.arena)
	case ast.StNilLit:
		return make_named_type("List", nil, c.arena)
	case ast.StRange:
		return make_named_type("Range", nil, c.arena)
	case ast.StComptime:
		return infer_concrete_expr_type(c, fs, e.Body, false)
	case ast.StIf:
		if e.ElseBranch == nil {
			return make_named_type("Unit", nil, c.arena)
		}
		tt := infer_concrete_expr_type(c, fs, e.ThenBranch, false)
		et := infer_concrete_expr_type(c, fs, e.ElseBranch, false)
		return merge_branch_types(c, fs, tt, et)
	case ast.StWhile, ast.StAssign:
		return make_named_type("Unit", nil, c.arena)
	case ast.StReturn, ast.StBreak, ast.StContinue:
		return make_named_type("Nothing", nil, c.arena)
	case ast.StMatch:
		if len(e.Cases) == 0 do return nil
		scrut_t := infer_concrete_expr_type(c, fs, e.Scrutinee, false)
		var_acc: ^ast.StType = nil
		for mc, ci in e.Cases {
			saved_slot := fs.next_slot
			push_block_scope(fs, c.arena)
			bind_inferred_pattern_types(c, fs, mc.Pattern, scrut_t)
			bt := infer_concrete_expr_type(c, fs, mc.Body, false)
			pop_block_scope(fs)
			fs.next_slot = saved_slot
			if ci == 0 {
				var_acc = bt
			} else {
				if var_acc == nil do return nil
				var_acc = merge_branch_types(c, fs, var_acc, bt)
			}
		}
		return var_acc
	case ast.StLambda:
		ptypes := make([]^ast.StType, len(e.Params), c.arena)
		saved_slot := fs.next_slot
		push_block_scope(fs, c.arena)
		for pname, idx in e.Params {
			pt: ^ast.StType = e.ParamTypes[idx] if (e.ParamTypes != nil && idx < len(e.ParamTypes)) else nil
			ptypes[idx] = pt
			if pname != "" && pname != "_" && pt != nil {
				_ = bind_local(fs, pname, false, false, infer_static_type_qkey(c, fs, pt, nil), pt)
			}
		}
		ret_t := infer_concrete_expr_type(c, fs, e.Body, false)
		pop_block_scope(fs)
		fs.next_slot = saved_slot
		out := new(ast.StType, c.arena)
		out^ = ast.StFuncType{ParamTypes = ptypes, ReturnType = ret_t}
		return out
	case ast.StTry:
		ot := infer_concrete_expr_type(c, fs, e.Operand, emit_diagnostics)
		if ot == nil do return nil
		ot_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, ot)
		if ot_r == nil do return nil
		if nt, is_nt := ot_r^.(ast.StNamedType); is_nt {
			head := canonicalize_type_head(c, fs, nt.Name)
			if head == "Option" {
				if emit_diagnostics && fs.return_type != nil {
					ret_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, fs.return_type)
					if ret_r != nil {
						opt_note := "help: convert the 'Option' (e.g. via 'match' or '.getOrElse(...)') or change the enclosing function's return type to 'Option[...]'"
						if rnt, is_rnt := ret_r^.(ast.StNamedType); is_rnt {
							rhead := canonicalize_type_head(c, fs, rnt.Name)
							if rhead != "Option" && rhead != "Any" && !is_active_type_param(fs, rnt.Name) {
								compile_error_with_note(fs.filepath, opt_note, "Type error: '?' on 'Option' requires enclosing function to return 'Option[...]', not '%s'", format_st_type(ret_r, c.arena))
							}
						} else {
							compile_error_with_note(fs.filepath, opt_note, "Type error: '?' on 'Option' requires enclosing function to return 'Option[...]', not '%s'", format_st_type(ret_r, c.arena))
						}
					}
				}
				if len(nt.TypeArgs) >= 1 do return nt.TypeArgs[0]
				return nil
			}
			if head == "Result" {
				if emit_diagnostics && fs.return_type != nil {
					ret_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, fs.return_type)
					if ret_r != nil {
						res_note := "help: convert the 'Result' (e.g. via 'match' or '.toOption') or change the enclosing function's return type to 'Result[..., ...]'"
						if rnt, is_rnt := ret_r^.(ast.StNamedType); is_rnt {
							rhead := canonicalize_type_head(c, fs, rnt.Name)
							if rhead != "Result" && rhead != "Any" && !is_active_type_param(fs, rnt.Name) {
								compile_error_with_note(fs.filepath, res_note, "Type error: '?' on 'Result' requires enclosing function to return 'Result[..., ...]', not '%s'", format_st_type(ret_r, c.arena))
							} else if rhead == "Result" && len(rnt.TypeArgs) >= 2 && len(nt.TypeArgs) >= 2 {
								if !are_types_compatible(c, fs, rnt.TypeArgs[1], nt.TypeArgs[1]) {
									compile_error_with_note(
										fs.filepath,
										"help: use '.mapErr(err => ...)' before '?' so the error type matches the enclosing function",
										"Type error: '?' error type '%s' is not compatible with enclosing return error type '%s'",
										format_st_type(nt.TypeArgs[1], c.arena),
										format_st_type(rnt.TypeArgs[1], c.arena),
									)
								}
							}
						} else {
							compile_error_with_note(fs.filepath, res_note, "Type error: '?' on 'Result' requires enclosing function to return 'Result[..., ...]', not '%s'", format_st_type(ret_r, c.arena))
						}
					}
				}
				if len(nt.TypeArgs) >= 1 do return nt.TypeArgs[0]
				return nil
			}
			if emit_diagnostics && head != "Any" && !is_active_type_param(fs, nt.Name) {
				compile_error(fs.filepath, "Type error: '?' operator requires 'Result[T, E]' or 'Option[T]', got '%s'", format_st_type(ot_r, c.arena))
			}
		} else if emit_diagnostics {
			compile_error(fs.filepath, "Type error: '?' operator requires 'Result[T, E]' or 'Option[T]', got '%s'", format_st_type(ot_r, c.arena))
		}
		return nil
	case ast.StFor:
		if !e.IsYield {
			return make_named_type("Unit", nil, c.arena)
		}
		if len(e.Clauses) > 0 {
			push_block_scope(fs, c.arena)
			defer pop_block_scope(fs)
			c0_t := infer_concrete_expr_type(c, fs, e.Clauses[0].Expr, emit_diagnostics)
			for cl, cidx in e.Clauses {
				if cl.Kind == .Guard {
					continue
				}
				cl_expr_t := c0_t if cidx == 0 else infer_concrete_expr_type(c, fs, cl.Expr, false)
				inferred_t := cl_expr_t if cl.Kind == .ValBind else infer_for_generator_elem_type(c, fs, cl_expr_t)
				bind_t := resolve_for_clause_bind_type(c, fs, cl, inferred_t, false)
				if cl.Pattern != nil {
					bind_inferred_pattern_types(c, fs, cl.Pattern^, bind_t)
				} else if cl.VarName != "" && cl.VarName != "_" {
					_ = bind_local(fs, cl.VarName, false, false, infer_static_type_qkey(c, fs, bind_t, nil), bind_t)
				}
			}
			body_t := infer_concrete_expr_type(c, fs, e.Body, false)
			if c0_t != nil {
				c0_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, c0_t)
				if c0_r != nil {
					if cnt, is_cnt := c0_r^.(ast.StNamedType); is_cnt {
						chead := canonicalize_type_head(c, fs, cnt.Name)
						switch chead {
						case "Option":
							targs: []^ast.StType = nil
							if body_t != nil {
								targs = make([]^ast.StType, 1, c.arena)
								targs[0] = body_t
							}
							return make_named_type("Option", targs, c.arena)
						case "Result":
							targs: []^ast.StType = nil
							if body_t != nil && len(cnt.TypeArgs) >= 2 {
								targs = make([]^ast.StType, 2, c.arena)
								targs[0] = body_t
								targs[1] = cnt.TypeArgs[1]
							}
							return make_named_type("Result", targs, c.arena)
						case "Iterator":
							targs: []^ast.StType = nil
							if body_t != nil {
								targs = make([]^ast.StType, 1, c.arena)
								targs[0] = body_t
							}
							return make_named_type("Iterator", targs, c.arena)
						case "List", "Seq", "Array", "Range", "ArrayBuffer", "Deque", "Set", "MutableSet", "Map", "MutableMap", "String", "Bytes", "Channel":
							// fall through to List[BodyT]
						case:
							if md_map, msite, has_map := find_method_on_qtype(c, chead, "map"); has_map && md_map.ReturnType != nil {
								return qualify_def_site_type(c, msite, md_map.ReturnType)
							}
						}
					}
				}
			}
			targs: []^ast.StType = nil
			if body_t != nil {
				targs = make([]^ast.StType, 1, c.arena)
				targs[0] = body_t
			}
			return make_named_type("List", targs, c.arena)
		}
	case ast.StBinary:
		lt := infer_concrete_expr_type(c, fs, e.Left, emit_diagnostics)
		// 1. User-defined member operator method (`def +(other: Vec2)` / `def ~>(other: Node)`)
		qleft := infer_static_type_qkey(c, fs, lt, e.Left)
		if qleft != "" {
			if md, msite, ok_m := find_method_on_qtype(c, qleft, e.Op); ok_m && md.ReturnType != nil {
				return qualify_def_site_type(c, msite, md.ReturnType)
			}
		}
		// 2. Extension operator method (`extension (a: Vec) def +(b: Vec)`)
		if ext, ok_ext := find_extension_for_expr(c, fs, e.Left, e.Op); ok_ext {
			return infer_extension_return_type(c, fs, ext, e.Left, []^ast.StExpr{e.Right}, nil, nil, emit_diagnostics)
		}
		switch e.Op {
		case "->":
			rt := infer_concrete_expr_type(c, fs, e.Right, emit_diagnostics)
			if lt != nil && rt != nil {
				elems := make([]^ast.StType, 2, c.arena)
				elems[0] = lt
				elems[1] = rt
				out := new(ast.StType, c.arena)
				out^ = ast.StTupleType{ElemTypes = elems}
				return out
			}
		case "::":
			rt := infer_concrete_expr_type(c, fs, e.Right, emit_diagnostics)
			if rt != nil {
				if rnt, is_rnt := rt^.(ast.StNamedType); is_rnt && len(rnt.TypeArgs) > 0 {
					return rt
				}
			}
			if lt != nil {
				targs := make([]^ast.StType, 1, c.arena)
				targs[0] = lt
				return make_named_type("List", targs, c.arena)
			}
			return make_named_type("List", nil, c.arena)
		case "++":
			return lt
		case "|>":
			rt := infer_concrete_expr_type(c, fs, e.Right, emit_diagnostics)
			if rt != nil {
				if ft, is_ft := rt^.(ast.StFuncType); is_ft {
					return ft.ReturnType
				}
			}
			if rid, is_rid := e.Right^.(ast.StIdent); is_rid {
				if qfn, md, is_tf := resolve_pkg_func(c, fs, rid.Name); is_tf && md.ReturnType != nil {
					site := c.decl_sites[qfn]
					return instantiate_callable_return_type(c, fs, md.TypeParams, md.Params, md.ReturnType, site, []^ast.StExpr{e.Left}, nil, nil, emit_diagnostics)
				}
			}
		case "==", "!=", "<", "<=", ">", ">=", "&&", "||":
			return make_named_type("Boolean", nil, c.arena)
		case "+":
			rt := infer_concrete_expr_type(c, fs, e.Right, emit_diagnostics)
			if lt != nil {
				if lnt, ok := lt^.(ast.StNamedType); ok && lnt.Name == "String" do return lt
			}
			if rt != nil {
				if rnt, ok := rt^.(ast.StNamedType); ok && rnt.Name == "String" do return rt
			}
			if lt != nil && rt != nil {
				if lnt, ok1 := lt^.(ast.StNamedType); ok1 {
					if rnt, ok2 := rt^.(ast.StNamedType); ok2 {
						lh := canonicalize_type_head(c, fs, lnt.Name)
						rh := canonicalize_type_head(c, fs, rnt.Name)
						if lh == "Duration" && rh == "Duration" do return make_named_type("Duration", nil, c.arena)
						if lh == "DateTime" && rh == "Duration" do return make_named_type("DateTime", nil, c.arena)
						if lh == "Double" || rh == "Double" do return make_named_type("Double", nil, c.arena)
						if lh == "ULong" || rh == "ULong" do return make_named_type("ULong", nil, c.arena)
						if lh == "Long" || rh == "Long" do return make_named_type("Long", nil, c.arena)
						if lh == "Int" && rh == "Int" do return lt
					}
				}
			}
		case "-", "*", "/", "%", "**":
			rt := infer_concrete_expr_type(c, fs, e.Right, emit_diagnostics)
			if lt != nil && rt != nil {
				if lnt, ok1 := lt^.(ast.StNamedType); ok1 {
					if rnt, ok2 := rt^.(ast.StNamedType); ok2 {
						lh := canonicalize_type_head(c, fs, lnt.Name)
						rh := canonicalize_type_head(c, fs, rnt.Name)
						if e.Op == "-" {
							if lh == "Duration" && rh == "Duration" do return make_named_type("Duration", nil, c.arena)
							if lh == "DateTime" && rh == "Duration" do return make_named_type("DateTime", nil, c.arena)
							if lh == "DateTime" && rh == "DateTime" do return make_named_type("Duration", nil, c.arena)
						}
						if e.Op == "*" {
							if lh == "Duration" && (rh == "Int" || rh == "Long" || rh == "Double") do return make_named_type("Duration", nil, c.arena)
							if (lh == "Int" || lh == "Long" || lh == "Double") && rh == "Duration" do return make_named_type("Duration", nil, c.arena)
						}
						if e.Op == "/" {
							if lh == "Duration" && rh == "Duration" do return make_named_type("Double", nil, c.arena)
							if lh == "Duration" && (rh == "Int" || rh == "Long" || rh == "Double") do return make_named_type("Duration", nil, c.arena)
						}
						if lh == "Double" || rh == "Double" do return make_named_type("Double", nil, c.arena)
						if lh == "ULong" || rh == "ULong" do return make_named_type("ULong", nil, c.arena)
						if lh == "Long" || rh == "Long" do return make_named_type("Long", nil, c.arena)
						if lh == "Int" && rh == "Int" do return lt
					}
				}
			}
		case "&", "|", "^", "<<", ">>", ">>>":
			return lt
		}
	case ast.StMember:
		if id, is_id := e.Object^.(ast.StIdent); is_id {
			if tpkg, is_p := resolve_import_alias(c, fs, id.Name); is_p {
				q := pkg_qual(tpkg, e.Member, c.arena)
				if fd, ok := c.top_vars[q]; ok && fd.Type != nil {
					return qualify_def_site_type(c, c.decl_sites[q], fd.Type)
				}
				if _, is_obj := c.objects[q]; is_obj {
					if !(q in c.classes) && !(q in c.enum_decls) && !(q in c.traits) {
						return make_named_type(q, nil, c.arena)
					}
					return make_named_type(fmt.aprintf("object$%s", q, allocator = c.arena), nil, c.arena)
				}
			}
			if !is_shadowed(c, fs, id.Name) {
				if qen, emap, is_en := resolve_pkg_enum(c, fs, id.Name); is_en {
					if ec, has_ec := emap[e.Member]; has_ec && len(ec.Params) == 0 {
						return make_named_type(qen, nil, c.arena)
					}
				}
				if _, is_user_obj := resolve_pkg_object(c, fs, id.Name); !is_user_obj {
					if id.Name == "Option" && e.Member == "None" {
						if _, _, is_user_en := resolve_pkg_enum(c, fs, "Option"); !is_user_en {
							return make_named_type("Option", nil, c.arena)
						}
					}
					if mod_tag, is_mod := resolve_stdlib_module_handle(fs, id.Name); is_mod {
						if mod_prop_t := infer_stdlib_module_call_type(c, fs, mod_tag, e.Member, ast.StCall{}, false); mod_prop_t != nil {
							return mod_prop_t
						}
					}
				}
			}
		} else if inner_m, is_im := e.Object^.(ast.StMember); is_im {
			if pkg_id_node, is_pid := inner_m.Object^.(ast.StIdent); is_pid {
				if tpkg, is_p := resolve_import_alias(c, fs, pkg_id_node.Name); is_p {
					qen := pkg_qual(tpkg, inner_m.Member, c.arena)
					if emap, is_en := c.enums[qen]; is_en {
						if ec, has_ec := emap[e.Member]; has_ec && len(ec.Params) == 0 {
							return make_named_type(qen, nil, c.arena)
						}
					}
				}
			}
		}
		if e.Member == "iterator" || e.Member == "view" {
			ot := infer_concrete_expr_type(c, fs, e.Object, emit_diagnostics)
			return infer_iterator_type_from_source(c, fs, ot)
		}
		if e.Member == "linesIterator" || e.Member == "linesIter" {
			targs := make([]^ast.StType, 1, c.arena)
			targs[0] = make_named_type("String", nil, c.arena)
			return make_named_type("Iterator", targs, c.arena)
		}
		if e.Member == "lines" {
			ot_lines := infer_concrete_expr_type(c, fs, e.Object, emit_diagnostics)
			if ot_lines != nil {
				ot_lr := resolve_type_alias(c, fs.pkg_id, fs.file_imports, ot_lines)
				if ot_lr != nil {
					if lnt, is_lnt := ot_lr^.(ast.StNamedType); is_lnt {
						lhead := canonicalize_type_head(c, fs, lnt.Name)
						if lhead == "String" {
							targs := make([]^ast.StType, 1, c.arena)
							targs[0] = make_named_type("String", nil, c.arena)
							return make_named_type("List", targs, c.arena)
						}
						if lhead == "File" {
							targs := make([]^ast.StType, 1, c.arena)
							targs[0] = make_named_type("String", nil, c.arena)
							return make_named_type("Iterator", targs, c.arena)
						}
					}
				}
			}
		}
		if e.Member == "charsIter" {
			targs := make([]^ast.StType, 1, c.arena)
			targs[0] = make_named_type("Char", nil, c.arena)
			return make_named_type("Iterator", targs, c.arena)
		}
		ot := infer_concrete_expr_type(c, fs, e.Object, emit_diagnostics)
		owner_q := ""
		is_static_obj := false
		if id, is_id := e.Object^.(ast.StIdent); is_id && !is_shadowed(c, fs, id.Name) {
			if qobj, is_obj := resolve_pkg_object(c, fs, id.Name); is_obj {
				owner_q = qobj
				is_static_obj = true
			}
		}
		if owner_q == "" {
			owner_q = infer_static_type_qkey(c, fs, ot, e.Object)
		}
		if owner_q != "" {
			if is_static_obj {
				if obj, ok := c.objects[owner_q]; ok {
					site := c.decl_sites[owner_q]
					for f in obj.Fields {
						if f.Name == e.Member && f.Type != nil {
							return qualify_def_site_type(c, site, f.Type)
						}
					}
					if tf, tsite, t_owner_q, ok_tf := find_field_in_traits_with_owner(c, site.pkg_id, site.file_imports, obj.Extends, e.Member); ok_tf && tf.Type != nil {
						tb := extract_owner_type_bindings_for_target(c, fs, owner_q, ot, t_owner_q)
						return substitute_type_params(qualify_def_site_type(c, tsite, tf.Type), tb, c.arena)
					}
				}
				if md, msite, decl_owner_q, ok_m := find_method_and_owner_on_object(c, owner_q, e.Member); ok_m && !md.HasParens {
					if eff_ret := infer_method_effective_return_type(c, md, msite, "", owner_q, ""); eff_ret != nil {
						q_ret := qualify_def_site_type(c, msite, eff_ret)
						ob := extract_owner_type_bindings_for_target(c, fs, owner_q, nil, decl_owner_q)
						return substitute_type_params(q_ret, ob, c.arena)
					}
				}
			}
			if cls, ok := c.classes[owner_q]; ok {
				site := c.decl_sites[owner_q]
				bindings := extract_owner_type_bindings_for_target(c, fs, owner_q, ot, owner_q)
				for p in cls.Params {
					eff_pt := param_effective_type(p, c.arena)
					if p.Name == e.Member && eff_pt != nil {
						return substitute_type_params(qualify_def_site_type(c, site, eff_pt), bindings, c.arena)
					}
				}
				for f in cls.Fields {
					if f.Name == e.Member && f.Type != nil {
						return substitute_type_params(qualify_def_site_type(c, site, f.Type), bindings, c.arena)
					}
				}
				if tf, tsite, t_owner_q, ok_tf := find_field_in_traits_with_owner(c, site.pkg_id, site.file_imports, cls.Extends, e.Member); ok_tf && tf.Type != nil {
					tb := extract_owner_type_bindings_for_target(c, fs, owner_q, ot, t_owner_q)
					return substitute_type_params(qualify_def_site_type(c, tsite, tf.Type), tb, c.arena)
				}
			}
			if obj, ok := c.objects[owner_q]; ok {
				site := c.decl_sites[owner_q]
				for f in obj.Fields {
					if f.Name == e.Member && f.Type != nil {
						return qualify_def_site_type(c, site, f.Type)
					}
				}
				if tf, tsite, t_owner_q, ok_tf := find_field_in_traits_with_owner(c, site.pkg_id, site.file_imports, obj.Extends, e.Member); ok_tf && tf.Type != nil {
					tb := extract_owner_type_bindings_for_target(c, fs, owner_q, ot, t_owner_q)
					return substitute_type_params(qualify_def_site_type(c, tsite, tf.Type), tb, c.arena)
				}
			}
			if en, ok := c.enum_decls[owner_q]; ok {
				site := c.decl_sites[owner_q]
				bindings := extract_owner_type_bindings_for_target(c, fs, owner_q, ot, owner_q)
				for f in en.Fields {
					if f.Name == e.Member && f.Type != nil {
						return substitute_type_params(qualify_def_site_type(c, site, f.Type), bindings, c.arena)
					}
				}
				if tf, tsite, t_owner_q, ok_tf := find_field_in_traits_with_owner(c, site.pkg_id, site.file_imports, en.Extends, e.Member); ok_tf && tf.Type != nil {
					tb := extract_owner_type_bindings_for_target(c, fs, owner_q, ot, t_owner_q)
					return substitute_type_params(qualify_def_site_type(c, tsite, tf.Type), tb, c.arena)
				}
			}
			if rt, ok := c.traits[owner_q]; ok {
				bindings := extract_owner_type_bindings_for_target(c, fs, owner_q, ot, owner_q)
				for f in rt.decl.Fields {
					if f.Name == e.Member && f.Type != nil {
						return substitute_type_params(qualify_def_site_type(c, rt.site, f.Type), bindings, c.arena)
					}
				}
				if tf, tsite, t_owner_q, ok_tf := find_field_in_traits_with_owner(c, rt.site.pkg_id, rt.site.file_imports, rt.decl.Extends, e.Member); ok_tf && tf.Type != nil {
					tb := extract_owner_type_bindings_for_target(c, fs, owner_q, ot, t_owner_q)
					return substitute_type_params(qualify_def_site_type(c, tsite, tf.Type), tb, c.arena)
				}
			}
			if md, msite, decl_owner_q, ok_m := find_method_and_owner_on_qtype(c, owner_q, e.Member); ok_m && !md.HasParens {
				owner_cls := decl_owner_q if (c.classes[decl_owner_q].Name != "") else ""
				owner_obj := decl_owner_q if (c.objects[decl_owner_q].Name != "") else ""
				owner_en := decl_owner_q if (c.enum_decls[decl_owner_q].Name != "") else ""
				if eff_ret := infer_method_effective_return_type(c, md, msite, owner_cls, owner_obj, owner_en); eff_ret != nil {
					q_ret := qualify_def_site_type(c, msite, eff_ret)
					ob := extract_owner_type_bindings_for_target(c, fs, owner_q, ot, decl_owner_q)
					return substitute_type_params(q_ret, ob, c.arena)
				}
			}
		}
		if ot != nil {
			ot_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, ot)
			if ot_r != nil {
				if tt, is_tt := ot_r^.(ast.StTupleType); is_tt && len(e.Member) >= 2 && e.Member[0] == '_' {
					t_idx := 0
					valid_idx := true
					for ci := 1; ci < len(e.Member); ci += 1 {
						if e.Member[ci] < '0' || e.Member[ci] > '9' {
							valid_idx = false
							break
						}
						t_idx = t_idx * 10 + int(e.Member[ci] - '0')
					}
					if valid_idx && t_idx >= 1 && t_idx <= len(tt.ElemTypes) {
						return tt.ElemTypes[t_idx - 1]
					}
				}
			}
		}
		if prop_t := infer_builtin_member_call_type(c, fs, ot, e.Member, ast.StCall{}, false); prop_t != nil {
			return prop_t
		}
		if ext, ok_ext := find_extension_for_expr(c, fs, e.Object, e.Member); ok_ext && !ext.method.HasParens {
			return infer_extension_return_type(c, fs, ext, e.Object, nil, nil, nil, emit_diagnostics)
		}
	case ast.StNullLit:
		return make_named_type("Unit", nil, c.arena)
	case ast.StTupleExpr:
		elems := make([]^ast.StType, len(e.Elems), c.arena)
		for sub, idx in e.Elems {
			et := infer_concrete_expr_type(c, fs, sub)
			if et == nil do return nil
			elems[idx] = et
		}
		out := new(ast.StType, c.arena)
		out^ = ast.StTupleType{ElemTypes = elems}
		return out
	case ast.StTypeAscription:
		if emit_diagnostics {
			check_type_assignable(c, fs, e.Type, e.Expr, "type ascription")
		}
		return resolve_type_alias(c, fs.pkg_id, fs.file_imports, e.Type)
	case ast.StIdent:
		if e.Name == "this" && fs.has_this {
			this_owner := fs.enclosing_class if fs.enclosing_class != "" else (fs.enclosing_object if fs.enclosing_object != "" else fs.enclosing_enum)
			if this_owner != "" {
				var_tparams: []string = nil
				if cls, ok_c := c.classes[this_owner]; ok_c {
					var_tparams = cls.TypeParams
				} else if rt, ok_t := c.traits[this_owner]; ok_t {
					var_tparams = rt.decl.TypeParams
				} else if en, ok_e := c.enum_decls[this_owner]; ok_e {
					var_tparams = en.TypeParams
				}
				var_targs: []^ast.StType = nil
				if len(var_tparams) > 0 {
					var_targs = make([]^ast.StType, len(var_tparams), c.arena)
					for tp, ti in var_tparams {
						var_targs[ti] = make_named_type(tp, nil, c.arena)
					}
				}
				return make_named_type(this_owner, var_targs, c.arena)
			}
		}
		if lb, ok := lookup_local(fs, e.Name); ok {
			if lb.static_type != nil do return lb.static_type
			if lb.type_qkey != "" do return make_named_type(lb.type_qkey, nil, c.arena)
			return nil
		}
		if _, is_ct := lookup_comptime_local(fs, e.Name); is_ct {
			if ct, has_ct := fs.comptime_local_types[e.Name]; has_ct && ct != nil do return ct
			if cq, has_cq := fs.comptime_local_qkeys[e.Name]; has_cq && cq != "" do return make_named_type(cq, nil, c.arena)
			return nil
		}
		if _, is_uv := fs.upvalues[e.Name]; is_uv {
			return nil
		}
		if fs.has_this {
			this_owner := fs.enclosing_class if fs.enclosing_class != "" else (fs.enclosing_object if fs.enclosing_object != "" else fs.enclosing_enum)
			if this_owner != "" {
				if cls, ok_c := c.classes[this_owner]; ok_c {
					site := c.decl_sites[this_owner]
					for p in cls.Params {
						eff_pt := param_effective_type(p, c.arena)
						if p.Name == e.Name && eff_pt != nil {
							return qualify_def_site_type(c, site, eff_pt)
						}
					}
					for f in cls.Fields {
						if f.Name == e.Name && f.Type != nil {
							return qualify_def_site_type(c, site, f.Type)
						}
					}
					if tf, tsite, t_owner_q, ok_tf := find_field_in_traits_with_owner(c, site.pkg_id, site.file_imports, cls.Extends, e.Name); ok_tf && tf.Type != nil {
						tb := extract_owner_type_bindings_for_target(c, fs, this_owner, nil, t_owner_q)
						return substitute_type_params(qualify_def_site_type(c, tsite, tf.Type), tb, c.arena)
					}
				}
				if obj, ok_o := c.objects[this_owner]; ok_o {
					site := c.decl_sites[this_owner]
					for f in obj.Fields {
						if f.Name == e.Name && f.Type != nil {
							return qualify_def_site_type(c, site, f.Type)
						}
					}
					if tf, tsite, t_owner_q, ok_tf := find_field_in_traits_with_owner(c, site.pkg_id, site.file_imports, obj.Extends, e.Name); ok_tf && tf.Type != nil {
						tb := extract_owner_type_bindings_for_target(c, fs, this_owner, nil, t_owner_q)
						return substitute_type_params(qualify_def_site_type(c, tsite, tf.Type), tb, c.arena)
					}
				}
				if en, ok_e := c.enum_decls[this_owner]; ok_e {
					site := c.decl_sites[this_owner]
					for f in en.Fields {
						if f.Name == e.Name && f.Type != nil {
							return qualify_def_site_type(c, site, f.Type)
						}
					}
					if tf, tsite, t_owner_q, ok_tf := find_field_in_traits_with_owner(c, site.pkg_id, site.file_imports, en.Extends, e.Name); ok_tf && tf.Type != nil {
						tb := extract_owner_type_bindings_for_target(c, fs, this_owner, nil, t_owner_q)
						return substitute_type_params(qualify_def_site_type(c, tsite, tf.Type), tb, c.arena)
					}
				}
				if rt, ok_t := c.traits[this_owner]; ok_t {
					for f in rt.decl.Fields {
						if f.Name == e.Name && f.Type != nil {
							return qualify_def_site_type(c, rt.site, f.Type)
						}
					}
					if tf, tsite, t_owner_q, ok_tf := find_field_in_traits_with_owner(c, rt.site.pkg_id, rt.site.file_imports, rt.decl.Extends, e.Name); ok_tf && tf.Type != nil {
						tb := extract_owner_type_bindings_for_target(c, fs, this_owner, nil, t_owner_q)
						return substitute_type_params(qualify_def_site_type(c, tsite, tf.Type), tb, c.arena)
					}
				}
				if md, msite, decl_owner_q, ok_m := find_method_and_owner_on_qtype(c, this_owner, e.Name); ok_m && !md.HasParens && len(md.Params) == 0 {
					owner_cls := decl_owner_q if (c.classes[decl_owner_q].Name != "") else ""
					owner_obj := decl_owner_q if (c.objects[decl_owner_q].Name != "") else ""
					owner_en := decl_owner_q if (c.enum_decls[decl_owner_q].Name != "") else ""
					if eff_ret := infer_method_effective_return_type(c, md, msite, owner_cls, owner_obj, owner_en); eff_ret != nil {
						q_ret := qualify_def_site_type(c, msite, eff_ret)
						ob := extract_owner_type_bindings_for_target(c, fs, this_owner, nil, decl_owner_q)
						return substitute_type_params(q_ret, ob, c.arena)
					}
				}
			}
		}
		if e.Name == "None" {
			return make_named_type("Option", nil, c.arena)
		}
		if e.Name == "Nil" {
			return make_named_type("List", nil, c.arena)
		}
		if qvar, vd, ok := resolve_pkg_var(c, fs, e.Name); ok {
			if vd.Type != nil {
				if site, has_s := c.decl_sites[qvar]; has_s {
					return qualify_def_site_type(c, site, vd.Type)
				}
				return vd.Type
			}
			if vd.Init != nil {
				vkey := fmt.tprintf("var$%s", qvar)
				if try_enter_type_infer(vkey) {
					defer leave_type_infer()
					if site, has_s := c.decl_sites[qvar]; has_s {
						vfs := make_func_scope(c.arena, site.pkg_id, site.filepath, site.file_imports, "", "", "", false)
						if it := infer_concrete_expr_type(c, &vfs, vd.Init, false); it != nil {
							return qualify_def_site_type(c, site, it)
						}
					}
				}
			}
		}
		if qen, ec, is_ec := resolve_imported_enum_case(c, fs, e.Name); is_ec && len(ec.Params) == 0 {
			return make_named_type(qen, nil, c.arena)
		}
		if qowner, orig_m, is_om := resolve_imported_obj_member(c, fs, e.Name); is_om {
			if obj, ok := c.objects[qowner]; ok {
				site := c.decl_sites[qowner]
				for f in obj.Fields {
					if f.Name == orig_m && f.Type != nil {
						return qualify_def_site_type(c, site, f.Type)
					}
				}
			}
			if md, msite, decl_owner_q, ok_m := find_method_and_owner_on_object(c, qowner, orig_m); ok_m && !md.HasParens {
				if eff_ret := infer_method_effective_return_type(c, md, msite, "", qowner, ""); eff_ret != nil {
					q_ret := qualify_def_site_type(c, msite, eff_ret)
					ob := extract_owner_type_bindings_for_target(c, fs, qowner, nil, decl_owner_q)
					return substitute_type_params(q_ret, ob, c.arena)
				}
			}
		}
		if !is_shadowed(c, fs, e.Name) {
			if qobj, is_obj := resolve_pkg_object(c, fs, e.Name); is_obj {
				if !(qobj in c.classes) && !(qobj in c.enum_decls) && !(qobj in c.traits) {
					return make_named_type(qobj, nil, c.arena)
				}
				return make_named_type(fmt.aprintf("object$%s", qobj, allocator = c.arena), nil, c.arena)
			}
			if btag, is_bh := resolve_stdlib_module_handle(fs, e.Name); is_bh {
				switch btag {
				case "IO#StdIn":   return make_named_type("StdIn", nil, c.arena)
				case "IO#StdOut":  return make_named_type("StdOut", nil, c.arena)
				case "IO#StdErr":  return make_named_type("StdErr", nil, c.arena)
				case "IO#Console": return make_named_type("Console", nil, c.arena)
				}
			}
		}
		if io_owner, io_mem, is_iom := resolve_imported_stdlib_member(fs, e.Name); is_iom {
			if prop_t := infer_stdlib_module_call_type(c, fs, io_owner, io_mem, ast.StCall{}, false); prop_t != nil {
				return prop_t
			}
		}
	case ast.StNewArray:
		targs := make([]^ast.StType, 1, c.arena)
		targs[0] = e.ElemType
		return make_named_type("Array", targs, c.arena)
	case ast.StCall:
		if id, is_id := e.Callee^.(ast.StIdent); is_id {
			if id.Name == "__str" {
				return make_named_type("String", nil, c.arena)
			}
			if ldef, is_ldef := lookup_local_def(fs, id.Name); is_ldef {
				cur_site := DeclSiteInfo{pkg_id = fs.pkg_id, filepath = fs.filepath, file_imports = fs.file_imports}
				if eff_ret := infer_method_effective_return_type(c, ldef, cur_site); eff_ret != nil {
					return instantiate_callable_return_type(c, fs, ldef.TypeParams, ldef.Params, eff_ret, cur_site, e.Args, e.ArgNames, e.TypeArgs, false, e.ArgSpreads)
				}
			}
			if fs.has_this {
				_, has_loc := lookup_local(fs, id.Name)
				_, has_ct := lookup_comptime_local(fs, id.Name)
				_, has_uv := fs.upvalues[id.Name]
				if !has_loc && !has_ct && !has_uv {
					enc_q := fs.enclosing_class if fs.enclosing_class != "" else (fs.enclosing_object if fs.enclosing_object != "" else fs.enclosing_enum)
					if enc_q != "" {
						if md, msite, decl_owner_q, ok_m := find_method_and_owner_on_qtype(c, enc_q, id.Name); ok_m {
							if eff_ret := infer_method_effective_return_type(c, md, msite, fs.enclosing_class, fs.enclosing_object, fs.enclosing_enum); eff_ret != nil {
								ret_q := instantiate_callable_return_type(c, fs, md.TypeParams, md.Params, eff_ret, msite, e.Args, e.ArgNames, e.TypeArgs, false, e.ArgSpreads)
								ob := extract_owner_type_bindings_for_target(c, fs, enc_q, nil, decl_owner_q)
								for mtp in md.TypeParams do delete_key(&ob, mtp)
								return substitute_type_params(ret_q, ob, c.arena)
							}
						}
					}
				}
			}
			if !is_shadowed(c, fs, id.Name) {
				if qcls, is_cls := resolve_pkg_class(c, fs, id.Name); is_cls {
					cls := c.classes[qcls]
					if len(cls.TypeParams) == 0 {
						return make_named_type(qcls, nil, c.arena)
					}
					csite := c.decl_sites[qcls]
					cparams, _ := pick_matching_ctor(c, fs, cls, csite, e, false)
					tparam_set := make(map[string]bool, allocator = c.arena)
					for tp in cls.TypeParams do tparam_set[tp] = true
					bindings := make(map[string]^ast.StType, allocator = c.arena)
					if len(e.TypeArgs) == len(cls.TypeParams) {
						for tp, idx in cls.TypeParams {
							bindings[tp] = e.TypeArgs[idx]
						}
					} else if cparams != nil {
						for idx in 0 ..< len(e.Args) {
							aname := e.ArgNames[idx] if e.ArgNames != nil && idx < len(e.ArgNames) else ""
							target_pi := map_call_arg_to_param_index(cparams, idx, aname)
							if target_pi < 0 || target_pi >= len(cparams) do continue
							at := infer_concrete_expr_type(c, fs, e.Args[idx], emit_diagnostics)
							if is_call_arg_spread(e, idx) {
								at = infer_for_generator_elem_type(c, fs, at)
							}
							unify_param_type(c, fs, cparams[target_pi].Type, at, tparam_set, &bindings)
						}
					}
					// Verify constructor arguments against bound parameter types when explicit TypeArgs or multiple params share T
					if emit_diagnostics && cparams != nil && e.ArgNames == nil && !has_vararg_param(cparams) && !call_has_any_spread(e) && len(e.Args) == len(cparams) {
						for p, idx in cparams {
							if p.Type != nil {
								inst_pt := substitute_type_params(p.Type, bindings, c.arena)
								check_type_assignable(c, fs, inst_pt, e.Args[idx], fmt.aprintf("argument '%s' of '%s'", p.Name, cls.Name, allocator = c.arena))
							}
						}
					}
					if emit_diagnostics && len(cls.TypeBounds) > 0 {
						check_type_bounds(c, fs, cls.TypeBounds, bindings, c.decl_sites[qcls], cls.Name)
					}
					targs := make([]^ast.StType, len(cls.TypeParams), c.arena)
					for tp, idx in cls.TypeParams {
						bound, has_b := bindings[tp]
						if !has_b || bound == nil do return nil
						targs[idx] = bound
					}
					return make_named_type(qcls, targs, c.arena)
				}
				if qfn, md, is_tf := resolve_pkg_func(c, fs, id.Name); is_tf {
					site := c.decl_sites[qfn]
					if eff_ret := infer_method_effective_return_type(c, md, site); eff_ret != nil {
						return instantiate_callable_return_type(c, fs, md.TypeParams, md.Params, eff_ret, site, e.Args, e.ArgNames, e.TypeArgs, false, e.ArgSpreads)
					}
				}
			}
			if !is_shadowed(c, fs, id.Name) {
				if (id.Name == "println" && (len(e.Args) == 0 || len(e.Args) == 1)) ||
				   (id.Name == "print" && len(e.Args) == 1) ||
				   (id.Name == "assert" && (len(e.Args) == 1 || len(e.Args) == 2)) {
					return make_named_type("Unit", nil, c.arena)
				}
				if id.Name == "readLine" {
					targs := make([]^ast.StType, 1, c.arena)
					targs[0] = make_named_type("String", nil, c.arena)
					return make_named_type("Option", targs, c.arena)
				}
				if id.Name == "List" || id.Name == "Array" || id.Name == "Set" || id.Name == "MutableSet" ||
				   id.Name == "ArrayBuffer" || id.Name == "Deque" || id.Name == "PriorityQueue" || id.Name == "Iterator" || id.Name == "View" {
					out_head := "Iterator" if id.Name == "View" else id.Name
					if len(e.TypeArgs) == 1 {
						return make_named_type(out_head, e.TypeArgs, c.arena)
					}
					if len(e.Args) > 0 {
						raw0 := infer_concrete_expr_type(c, fs, e.Args[0], emit_diagnostics)
						first_t := infer_for_generator_elem_type(c, fs, raw0) if is_call_arg_spread(e, 0) else raw0
						if first_t != nil {
							for i in 1 ..< len(e.Args) {
								raw_i := infer_concrete_expr_type(c, fs, e.Args[i])
								other_t := infer_for_generator_elem_type(c, fs, raw_i) if is_call_arg_spread(e, i) else raw_i
								if other_t == nil || !are_types_compatible(c, fs, first_t, other_t) {
									return nil
								}
							}
							targs := make([]^ast.StType, 1, c.arena)
							targs[0] = first_t
							return make_named_type(out_head, targs, c.arena)
						}
					}
					return make_named_type(out_head, nil, c.arena)
				}
				if id.Name == "Map" || id.Name == "MutableMap" {
					if len(e.TypeArgs) == 2 {
						return make_named_type(id.Name, e.TypeArgs, c.arena)
					}
					if len(e.Args) > 0 {
						raw0 := infer_concrete_expr_type(c, fs, e.Args[0], emit_diagnostics)
						first_t := infer_for_generator_elem_type(c, fs, raw0) if is_call_arg_spread(e, 0) else raw0
						if first_t != nil {
							if tup, is_tup := first_t^.(ast.StTupleType); is_tup && len(tup.ElemTypes) == 2 {
								return make_named_type(id.Name, tup.ElemTypes, c.arena)
							}
						}
					}
					return make_named_type(id.Name, nil, c.arena)
				}
				if id.Name == "Channel" {
					return make_named_type("Channel", e.TypeArgs, c.arena)
				}
				if id.Name == "Future" || id.Name == "Task" {
					if len(e.TypeArgs) == 1 {
						return make_named_type("Future", e.TypeArgs, c.arena)
					}
					if len(e.Args) == 1 {
						ft := infer_concrete_expr_type(c, fs, e.Args[0], emit_diagnostics)
						if ft != nil {
							if fn_t, is_fn := ft^.(ast.StFuncType); is_fn && fn_t.ReturnType != nil {
								targs := make([]^ast.StType, 1, c.arena)
								targs[0] = fn_t.ReturnType
								return make_named_type("Future", targs, c.arena)
							}
						}
					}
					return make_named_type("Future", nil, c.arena)
				}
				if id.Name == "Mutex" {
					return make_named_type("Mutex", nil, c.arena)
				}
				if id.Name == "AtomicInt" {
					return make_named_type("AtomicInt", nil, c.arena)
				}
				if btag, is_bh := resolve_stdlib_module_handle(fs, id.Name); is_bh {
					switch btag {
					case "File#Module":
						return make_result_type("File", "IoError", c.arena)
					case "CliSpec#Module":
						return make_named_type("CliSpec", nil, c.arena)
					case "CPtr#Module":
						return make_named_type("CPtr", nil, c.arena)
					case "Ordering#Module":
						return make_named_type("Ordering", e.TypeArgs, c.arena)
					case "Bytes#Module":
						return make_named_type("Bytes", nil, c.arena)
					case "StringBuilder#Module":
						return make_named_type("StringBuilder", nil, c.arena)
					case "Regex#Module":
						return make_named_type("Regex", nil, c.arena)
					case "ULong#Module":
						return make_named_type("ULong", nil, c.arena)
					case "Duration#Module":
						return make_named_type("Duration", nil, c.arena)
					case "DateTime#Module":
						return make_result_type("DateTime", "String", c.arena)
					case "Json#Module":
						return make_named_type("Json", nil, c.arena)
					case "HttpResponse#Module":
						return make_named_type("HttpResponse", nil, c.arena)
					case "TarEntry#Module":
						return make_named_type("TarEntry", nil, c.arena)
					case "ZipEntry#Module":
						return make_named_type("ZipEntry", nil, c.arena)
					}
				}
				if id.Name == "Some" && len(e.Args) == 1 {
					inner := infer_concrete_expr_type(c, fs, e.Args[0], emit_diagnostics)
					if inner == nil do inner = make_named_type("Any", nil, c.arena)
					targs := make([]^ast.StType, 1, c.arena)
					targs[0] = inner
					return make_named_type("Option", targs, c.arena)
				}
				if id.Name == "Ok" && len(e.Args) == 1 {
					inner := infer_concrete_expr_type(c, fs, e.Args[0], emit_diagnostics)
					if inner == nil do inner = make_named_type("Any", nil, c.arena)
					targs := make([]^ast.StType, 2, c.arena)
					targs[0] = inner
					targs[1] = make_named_type("Any", nil, c.arena)
					return make_named_type("Result", targs, c.arena)
				}
				if id.Name == "Err" && len(e.Args) == 1 {
					inner := infer_concrete_expr_type(c, fs, e.Args[0], emit_diagnostics)
					if inner == nil do inner = make_named_type("Any", nil, c.arena)
					targs := make([]^ast.StType, 2, c.arena)
					targs[0] = make_named_type("Any", nil, c.arena)
					targs[1] = inner
					return make_named_type("Result", targs, c.arena)
				}
				if io_owner, io_mem, is_iom := resolve_imported_stdlib_member(fs, id.Name); is_iom {
					if mod_ret := infer_stdlib_module_call_type(c, fs, io_owner, io_mem, e, emit_diagnostics); mod_ret != nil {
						return mod_ret
					}
				}
				if (id.Name == "printf" && len(e.Args) >= 1) ||
				   (id.Name == "eprintln" && (len(e.Args) == 0 || len(e.Args) == 1)) ||
				   (id.Name == "eprint" && len(e.Args) == 1) ||
				   (id.Name == "eprintf" && len(e.Args) >= 1) {
					return make_named_type("Unit", nil, c.arena)
				}
				if is_known_stdlib_member("Assert#Module", id.Name) {
					if mod_ret := infer_stdlib_module_call_type(c, fs, "Assert#Module", id.Name, e, emit_diagnostics); mod_ret != nil {
						return mod_ret
					}
				}
			}
		} else if mem_c, is_mem := e.Callee^.(ast.StMember); is_mem {
			if id, is_id := mem_c.Object^.(ast.StIdent); is_id {
				if tpkg, is_p := resolve_import_alias(c, fs, id.Name); is_p {
					q := pkg_qual(tpkg, mem_c.Member, c.arena)
					if cls, is_cls := c.classes[q]; is_cls {
						if len(cls.TypeParams) == 0 {
							return make_named_type(q, nil, c.arena)
						}
						tparam_set := make(map[string]bool, allocator = c.arena)
						for tp in cls.TypeParams do tparam_set[tp] = true
						bindings := make(map[string]^ast.StType, allocator = c.arena)
						if len(e.TypeArgs) == len(cls.TypeParams) {
							for tp, idx in cls.TypeParams do bindings[tp] = e.TypeArgs[idx]
						} else if cls.HasPrimaryCtor && e.ArgNames == nil && len(e.Args) == len(cls.Params) {
							site := c.decl_sites[q]
							for p, idx in cls.Params {
								at := infer_concrete_expr_type(c, fs, e.Args[idx], emit_diagnostics)
								unify_param_type(c, fs, qualify_def_site_type(c, site, p.Type), at, tparam_set, &bindings)
							}
						}
						targs := make([]^ast.StType, len(cls.TypeParams), c.arena)
						for tp, idx in cls.TypeParams {
							bound, has_b := bindings[tp]
							if !has_b || bound == nil do return make_named_type(q, nil, c.arena)
							targs[idx] = bound
						}
						return make_named_type(q, targs, c.arena)
					}
					if md, is_tf := c.top_funcs[q]; is_tf {
						site := c.decl_sites[q]
						if eff_ret := infer_method_effective_return_type(c, md, site); eff_ret != nil {
							return instantiate_callable_return_type(c, fs, md.TypeParams, md.Params, eff_ret, site, e.Args, e.ArgNames, e.TypeArgs, false, e.ArgSpreads)
						}
					}
				}
				if !is_shadowed(c, fs, id.Name) {
					if qen, emap, is_en := resolve_pkg_enum(c, fs, id.Name); is_en {
						en := c.enum_decls[qen]
						if ec, has_ec := emap[mem_c.Member]; has_ec {
							if len(en.TypeParams) == 0 {
								return make_named_type(qen, nil, c.arena)
							}
							tparam_set := make(map[string]bool, allocator = c.arena)
							for tp in en.TypeParams do tparam_set[tp] = true
							bindings := make(map[string]^ast.StType, allocator = c.arena)
							if len(e.TypeArgs) == len(en.TypeParams) {
								for tp, idx in en.TypeParams do bindings[tp] = e.TypeArgs[idx]
							} else if e.ArgNames == nil && len(e.Args) == len(ec.Params) {
								for p, idx in ec.Params {
									at := infer_concrete_expr_type(c, fs, e.Args[idx], emit_diagnostics)
									unify_param_type(c, fs, p.Type, at, tparam_set, &bindings)
								}
							}
							if emit_diagnostics && len(en.TypeBounds) > 0 {
								check_type_bounds(c, fs, en.TypeBounds, bindings, c.decl_sites[qen], en.Name)
							}
							targs := make([]^ast.StType, len(en.TypeParams), c.arena)
							for tp, idx in en.TypeParams {
								bound, has_b := bindings[tp]
								if !has_b || bound == nil do return nil
								targs[idx] = bound
							}
							return make_named_type(qen, targs, c.arena)
						}
					}
					if qobj, is_obj := resolve_pkg_object(c, fs, id.Name); is_obj {
						if md, msite, decl_owner_q, ok_m := find_method_and_owner_on_object(c, qobj, mem_c.Member); ok_m {
							if eff_ret := infer_method_effective_return_type(c, md, msite, "", qobj, ""); eff_ret != nil {
								ret_q := instantiate_callable_return_type(c, fs, md.TypeParams, md.Params, eff_ret, msite, e.Args, e.ArgNames, e.TypeArgs, false, e.ArgSpreads)
								ob := extract_owner_type_bindings_for_target(c, fs, qobj, nil, decl_owner_q)
								for mtp in md.TypeParams do delete_key(&ob, mtp)
								return substitute_type_params(ret_q, ob, c.arena)
							}
						}
					} else {
						if id.Name == "Option" && mem_c.Member == "Some" && len(e.Args) == 1 {
							if _, _, is_user_en := resolve_pkg_enum(c, fs, "Option"); !is_user_en {
								inner := infer_concrete_expr_type(c, fs, e.Args[0], emit_diagnostics)
								if inner == nil do inner = make_named_type("Any", nil, c.arena)
								targs := make([]^ast.StType, 1, c.arena)
								targs[0] = inner
								return make_named_type("Option", targs, c.arena)
							}
						}
						if id.Name == "Result" && (mem_c.Member == "Ok" || mem_c.Member == "Err") && len(e.Args) == 1 {
							if _, _, is_user_en := resolve_pkg_enum(c, fs, "Result"); !is_user_en {
								inner := infer_concrete_expr_type(c, fs, e.Args[0], emit_diagnostics)
								if inner == nil do inner = make_named_type("Any", nil, c.arena)
								targs := make([]^ast.StType, 2, c.arena)
								if mem_c.Member == "Ok" {
									targs[0] = inner
									targs[1] = make_named_type("Any", nil, c.arena)
								} else {
									targs[0] = make_named_type("Any", nil, c.arena)
									targs[1] = inner
								}
								return make_named_type("Result", targs, c.arena)
							}
						}
						if mod_tag, is_mod := resolve_stdlib_module_handle(fs, id.Name); is_mod {
							if mod_ret := infer_stdlib_module_call_type(c, fs, mod_tag, mem_c.Member, e, emit_diagnostics); mod_ret != nil {
								return mod_ret
							}
						}
					}
				}
			}
			recv_t := infer_concrete_expr_type(c, fs, mem_c.Object, emit_diagnostics)
			if mem_c.Member == "copy" && recv_t != nil {
				return recv_t
			}
			owner_q := infer_static_type_qkey(c, fs, recv_t, mem_c.Object)
			if owner_q != "" {
				if md, msite, decl_owner_q, ok_m := find_method_and_owner_on_qtype(c, owner_q, mem_c.Member); ok_m {
					owner_cls := decl_owner_q if (c.classes[decl_owner_q].Name != "") else ""
					owner_obj := decl_owner_q if (c.objects[decl_owner_q].Name != "") else ""
					owner_en := decl_owner_q if (c.enum_decls[decl_owner_q].Name != "") else ""
					if eff_ret := infer_method_effective_return_type(c, md, msite, owner_cls, owner_obj, owner_en); eff_ret != nil {
						ret_q := instantiate_callable_return_type(c, fs, md.TypeParams, md.Params, eff_ret, msite, e.Args, e.ArgNames, e.TypeArgs, false, e.ArgSpreads)
						ob := extract_owner_type_bindings_for_target(c, fs, owner_q, recv_t, decl_owner_q)
						for mtp in md.TypeParams do delete_key(&ob, mtp)
						return substitute_type_params(ret_q, ob, c.arena)
					}
				}
			}
			if builtin_ret := infer_builtin_member_call_type(c, fs, recv_t, mem_c.Member, e, emit_diagnostics); builtin_ret != nil {
				return builtin_ret
			}
			if ext, ok_ext := find_extension_for_expr(c, fs, mem_c.Object, mem_c.Member); ok_ext {
				return infer_extension_return_type(c, fs, ext, mem_c.Object, e.Args, e.ArgNames, e.TypeArgs, false, e.ArgSpreads)
			}
		}
		if inner_call, is_ic := e.Callee^.(ast.StCall); is_ic && len(inner_call.Args) == 1 && len(e.Args) == 1 {
			if imem, is_imem := inner_call.Callee^.(ast.StMember); is_imem {
				if imem.Member == "fill" || imem.Member == "unfold" {
					if iid, is_iid := imem.Object^.(ast.StIdent); is_iid {
						if mod_tag, is_mod := resolve_stdlib_module_handle(fs, iid.Name); is_mod && mod_tag == "Iterator#Module" {
							if imem.Member == "fill" {
								et := infer_concrete_expr_type(c, fs, e.Args[0], false)
								if et != nil {
									targs := make([]^ast.StType, 1, c.arena)
									targs[0] = et
									return make_named_type("Iterator", targs, c.arena)
								}
							}
							return make_named_type("Iterator", inner_call.TypeArgs, c.arena)
						}
					}
				}
			}
		}
		if callee_t := infer_concrete_expr_type(c, fs, e.Callee, false); callee_t != nil {
			if callee_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, callee_t); callee_r != nil {
				if ft, is_ft := callee_r^.(ast.StFuncType); is_ft {
					return ft.ReturnType
				}
				if nt_c, is_nt_c := callee_r^.(ast.StNamedType); is_nt_c {
					ch := canonicalize_type_head(c, fs, nt_c.Name)
					switch ch {
					case "FfiFn":
						return make_result_type("Any", "String", c.arena)
					case "Json":
						if len(e.Args) == 1 do return callee_r
					case "List", "Seq", "Array", "ArrayBuffer", "Deque":
						if len(e.Args) == 1 && len(nt_c.TypeArgs) >= 1 do return nt_c.TypeArgs[0]
					case "Map", "MutableMap":
						if len(e.Args) == 1 && len(nt_c.TypeArgs) >= 2 do return nt_c.TypeArgs[1]
					case "Set", "MutableSet":
						if len(e.Args) == 1 do return make_named_type("Boolean", nil, c.arena)
					case "String":
						if len(e.Args) == 1 do return make_named_type("Char", nil, c.arena)
					case "Bytes":
						if len(e.Args) == 1 do return make_named_type("Int", nil, c.arena)
					case:
						// User class/object `apply(...)` method
						owner_q := infer_static_type_qkey(c, fs, callee_r, e.Callee)
						if owner_q != "" {
							if md, msite, decl_owner_q, ok_m := find_method_and_owner_on_qtype(c, owner_q, "apply"); ok_m {
								owner_cls := decl_owner_q if (c.classes[decl_owner_q].Name != "") else ""
								owner_obj := decl_owner_q if (c.objects[decl_owner_q].Name != "") else ""
								if eff_ret := infer_method_effective_return_type(c, md, msite, owner_cls, owner_obj, ""); eff_ret != nil {
									ret_q := instantiate_callable_return_type(c, fs, md.TypeParams, md.Params, eff_ret, msite, e.Args, e.ArgNames, e.TypeArgs, false, e.ArgSpreads)
									ob := extract_owner_type_bindings_for_target(c, fs, owner_q, callee_r, decl_owner_q)
									for mtp in md.TypeParams do delete_key(&ob, mtp)
									return substitute_type_params(ret_q, ob, c.arena)
								}
							}
						}
					}
				}
			}
		}
	case ast.StBlock:
		if len(e.Stmts) == 0 {
			return make_named_type("Unit", nil, c.arena)
		}
		saved_slot := fs.next_slot
		push_block_scope(fs, c.arena)
		defer {
			pop_block_scope(fs)
			fs.next_slot = saved_slot
		}
		diverges_early := false
		for idx in 0 ..< len(e.Stmts) {
			stmt := e.Stmts[idx]
			is_last := idx == len(e.Stmts) - 1
			switch s in stmt {
			case ast.StValVarStmt:
				vt := s.Type
				if vt == nil && s.Init != nil {
					vt = infer_concrete_expr_type(c, fs, s.Init, false)
				}
				if s.Pattern != nil {
					bind_inferred_pattern_types(c, fs, s.Pattern^, vt)
				} else if s.Name != "" && s.Name != "_" {
					_ = bind_local(fs, s.Name, s.IsVar, false, infer_static_type_qkey(c, fs, vt, s.Init), vt)
				}
			case ast.StLocalDefStmt:
				fs.local_defs[len(fs.local_defs) - 1][s.Method.Name] = s.Method
			case ast.StExprStmt:
				if is_last {
					return infer_concrete_expr_type(c, fs, s.Expr, emit_diagnostics)
				}
				if st := infer_concrete_expr_type(c, fs, s.Expr, false); st != nil {
					if snt, is_snt := st^.(ast.StNamedType); is_snt && snt.Name == "Nothing" {
						diverges_early = true
					}
				}
			case ast.StTypeAliasStmt, ast.StDeferStmt:
			}
		}
		if diverges_early {
			return make_named_type("Nothing", nil, c.arena)
		}
		return make_named_type("Unit", nil, c.arena)
	}
	return nil
}

owner_implements_trait :: proc(c: ^StCompiler, owner_qkey: string, target_trait_qkey: string) -> bool {
	if strings.has_prefix(owner_qkey, "object$") {
		raw_obj := owner_qkey[7:]
		if obj, is_obj := c.objects[raw_obj]; is_obj && len(obj.Extends) > 0 {
			site := c.decl_sites[raw_obj]
			tkeys := make([dynamic]string, 0, c.arena)
			collect_all_traits_rec(c, site.pkg_id, site.file_imports, obj.Extends, &tkeys, site.filepath)
			for tk in tkeys {
				if tk == target_trait_qkey do return true
			}
		}
		return false
	}
	if cls, is_cls := c.classes[owner_qkey]; is_cls && len(cls.Extends) > 0 {
		site := c.decl_sites[owner_qkey]
		tkeys := make([dynamic]string, 0, c.arena)
		collect_all_traits_rec(c, site.pkg_id, site.file_imports, cls.Extends, &tkeys, site.filepath)
		for tk in tkeys {
			if tk == target_trait_qkey do return true
		}
	}
	if obj, is_obj := c.objects[owner_qkey]; is_obj && len(obj.Extends) > 0 {
		site := c.decl_sites[owner_qkey]
		tkeys := make([dynamic]string, 0, c.arena)
		collect_all_traits_rec(c, site.pkg_id, site.file_imports, obj.Extends, &tkeys, site.filepath)
		for tk in tkeys {
			if tk == target_trait_qkey do return true
		}
	}
	if en, is_en := c.enum_decls[owner_qkey]; is_en && len(en.Extends) > 0 {
		site := c.decl_sites[owner_qkey]
		tkeys := make([dynamic]string, 0, c.arena)
		collect_all_traits_rec(c, site.pkg_id, site.file_imports, en.Extends, &tkeys, site.filepath)
		for tk in tkeys {
			if tk == target_trait_qkey do return true
		}
	}
	if rt, is_tr := c.traits[owner_qkey]; is_tr && len(rt.decl.Extends) > 0 {
		tkeys := make([dynamic]string, 0, c.arena)
		collect_all_traits_rec(c, rt.site.pkg_id, rt.site.file_imports, rt.decl.Extends, &tkeys, rt.site.filepath)
		for tk in tkeys {
			if tk == target_trait_qkey do return true
		}
	}
	return false
}

are_types_compatible :: proc(c: ^StCompiler, fs: ^FuncScope, expected: ^ast.StType, actual: ^ast.StType) -> bool {
	if expected == nil || actual == nil do return true
	exp_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, expected)
	act_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, actual)
	if exp_r == nil || act_r == nil do return true
	if ant, is_ant := act_r^.(ast.StNamedType); is_ant {
		if ant.Name == "Any" || ant.Name == "Nothing" || is_active_type_param(fs, ant.Name) {
			return true
		}
		if ant.Name == "$BranchAny" {
			if ent, is_ent := exp_r^.(ast.StNamedType); is_ent {
				if ent.Name == "Any" || is_active_type_param(fs, ent.Name) {
					return true
				}
			}
			if len(ant.TypeArgs) == 0 do return false
			for branch_t in ant.TypeArgs {
				if !are_types_compatible(c, fs, exp_r, branch_t) {
					return false
				}
			}
			return true
		}
	}

	switch ex in exp_r^ {
	case ast.StFuncType:
		_, is_fn := act_r^.(ast.StFuncType)
		return is_fn
	case ast.StTupleType:
		ac, is_tup := act_r^.(ast.StTupleType)
		if !is_tup || len(ex.ElemTypes) != len(ac.ElemTypes) {
			return false
		}
		for idx in 0 ..< len(ex.ElemTypes) {
			if !are_types_compatible(c, fs, ex.ElemTypes[idx], ac.ElemTypes[idx]) {
				return false
			}
		}
		return true
	case ast.StNamedType:
		if ex.Name == "Any" || is_active_type_param(fs, ex.Name) {
			return true
		}
		if ex.Name == "$BranchAny" {
			for branch_exp in ex.TypeArgs {
				if are_types_compatible(c, fs, branch_exp, act_r) {
					return true
				}
			}
			return false
		}
		ac, is_named := act_r^.(ast.StNamedType)
		if !is_named {
			return false
		}
		if ac.Name == "Any" || ac.Name == "Nothing" || is_active_type_param(fs, ac.Name) {
			return true
		}
		exp_head := canonicalize_type_head(c, fs, ex.Name)
		act_head := canonicalize_type_head(c, fs, ac.Name)

		if exp_head == "Seq" && (act_head == "List" || act_head == "Array" || act_head == "ArrayBuffer" || act_head == "Deque") {
			if len(ex.TypeArgs) == 1 && len(ac.TypeArgs) == 1 {
				return are_types_compatible(c, fs, ex.TypeArgs[0], ac.TypeArgs[0])
			}
			return true
		}
		if exp_head == "Int" && (act_head == "Short" || act_head == "Byte" || act_head == "UInt") {
			return true
		}
		if exp_head == "Long" && (act_head == "Int" || act_head == "Short" || act_head == "UInt" || act_head == "Byte") {
			return true
		}
		if exp_head == "ULong" && (act_head == "Int" || act_head == "Long" || act_head == "Short" || act_head == "UInt" || act_head == "Byte") {
			return true
		}
		if exp_head == "Double" && (act_head == "Int" || act_head == "Long" || act_head == "Short" || act_head == "Float") {
			return true
		}
		if exp_head == "StdOut" && act_head == "StdErr" {
			return true
		}

		if exp_head != act_head {
			if tr_r, is_tr := c.traits[exp_head]; is_tr && owner_implements_trait(c, act_head, exp_head) {
				if len(ex.TypeArgs) > 0 && len(ex.TypeArgs) == len(tr_r.decl.TypeParams) {
					ob := extract_owner_type_bindings_for_target(c, fs, act_head, act_r, exp_head)
					if len(ob) == len(tr_r.decl.TypeParams) {
						for tp, idx in tr_r.decl.TypeParams {
							if !are_types_compatible(c, fs, ex.TypeArgs[idx], ob[tp]) {
								return false
							}
						}
					}
				}
				return true
			}
			return false
		}

		// Same head type: compare generic type arguments if both specify them!
		if len(ex.TypeArgs) > 0 && len(ac.TypeArgs) > 0 {
			if len(ex.TypeArgs) != len(ac.TypeArgs) {
				return false
			}
			for idx in 0 ..< len(ex.TypeArgs) {
				if !are_types_compatible(c, fs, ex.TypeArgs[idx], ac.TypeArgs[idx]) {
					return false
				}
			}
		}
		return true
	}
	return true
}

check_type_assignable :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	expected: ^ast.StType,
	expr: ^ast.StExpr,
	context_desc: string,
) {
	if expected == nil || expr == nil do return
	if id, is_id := expr^.(ast.StIdent); is_id && id.Name == "$error" do return
	if mem, is_mem := expr^.(ast.StMember); is_mem && mem.Member == "" do return
	saved_pos := enter_node(expr)
	defer current_src_pos = saved_pos
	exp_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, expected)
	if exp_r == nil do return

	if nt, is_nt := exp_r^.(ast.StNamedType); is_nt {
		if nt.Name == "Any" || nt.Name == "Unit" || is_active_type_param(fs, nt.Name) {
			return
		}
	}

	// Structurally push expected types through blocks, `comptime`, `if/else`, and `match` arms
	// so every branch is verified against `expected` with an exact per-branch diagnostic span.
	if ct, is_ct := expr^.(ast.StComptime); is_ct {
		check_type_assignable(c, fs, exp_r, ct.Body, context_desc)
		return
	}
	if blk, is_blk := expr^.(ast.StBlock); is_blk {
		if len(blk.Stmts) == 0 {
			unit_t := make_named_type("Unit", nil, c.arena)
			if !are_types_compatible(c, fs, exp_r, unit_t) {
				compile_error(fs.filepath, "Type error in %s: expected '%s', got 'Unit'", context_desc, format_st_type(exp_r, c.arena))
			}
			return
		}
		saved_slot := fs.next_slot
		push_block_scope(fs, c.arena)
		defer {
			pop_block_scope(fs)
			fs.next_slot = saved_slot
		}
		diverges_early := false
		for idx in 0 ..< len(blk.Stmts) {
			stmt := blk.Stmts[idx]
			is_last := idx == len(blk.Stmts) - 1
			switch s in stmt {
			case ast.StValVarStmt:
				vt := s.Type
				if vt == nil && s.Init != nil {
					vt = infer_concrete_expr_type(c, fs, s.Init, false)
				}
				if s.Pattern != nil {
					bind_inferred_pattern_types(c, fs, s.Pattern^, vt)
				} else if s.Name != "" && s.Name != "_" {
					_ = bind_local(fs, s.Name, s.IsVar, false, infer_static_type_qkey(c, fs, vt, s.Init), vt)
				}
			case ast.StLocalDefStmt:
				fs.local_defs[len(fs.local_defs) - 1][s.Method.Name] = s.Method
			case ast.StExprStmt:
				if is_last {
					check_type_assignable(c, fs, exp_r, s.Expr, context_desc)
					return
				}
				if st := infer_concrete_expr_type(c, fs, s.Expr, false); st != nil {
					if snt, is_snt := st^.(ast.StNamedType); is_snt && snt.Name == "Nothing" {
						diverges_early = true
					}
				}
			case ast.StTypeAliasStmt, ast.StDeferStmt:
			}
		}
		if diverges_early {
			return
		}
		unit_t := make_named_type("Unit", nil, c.arena)
		if !are_types_compatible(c, fs, exp_r, unit_t) {
			compile_error(fs.filepath, "Type error in %s: expected '%s', got 'Unit'", context_desc, format_st_type(exp_r, c.arena))
		}
		return
	}
	if ife, is_if := expr^.(ast.StIf); is_if {
		if ife.ElseBranch == nil {
			unit_t := make_named_type("Unit", nil, c.arena)
			if !are_types_compatible(c, fs, exp_r, unit_t) {
				compile_error(fs.filepath, "Type error in %s: expected '%s', got 'Unit'", context_desc, format_st_type(exp_r, c.arena))
			}
			return
		}
		check_type_assignable(c, fs, exp_r, ife.ThenBranch, context_desc)
		check_type_assignable(c, fs, exp_r, ife.ElseBranch, context_desc)
		return
	}
	if me, is_match := expr^.(ast.StMatch); is_match {
		if len(me.Cases) == 0 do return
		scrut_t := infer_concrete_expr_type(c, fs, me.Scrutinee, false)
		for mc in me.Cases {
			saved_slot := fs.next_slot
			push_block_scope(fs, c.arena)
			bind_inferred_pattern_types(c, fs, mc.Pattern, scrut_t)
			check_type_assignable(c, fs, exp_r, mc.Body, context_desc)
			pop_block_scope(fs)
			fs.next_slot = saved_slot
		}
		return
	}

	if nt, is_nt := exp_r^.(ast.StNamedType); is_nt {
		exp_head := canonicalize_type_head(c, fs, nt.Name)

		// Polymorphic empty values (`Nil` for `List[T]`, `None` for `Option[T]`)
		if _, is_null := expr^.(ast.StNullLit); is_null {
			// `null` inhabits every reference type, but not the value primitives
			switch exp_head {
			case "Int", "Long", "Short", "Byte", "UInt", "ULong", "Double", "Float", "Boolean", "Char":
			case:
				return
			}
		}
		if _, is_nil := expr^.(ast.StNilLit); is_nil {
			if exp_head == "List" || exp_head == "Seq" do return
			compile_error(fs.filepath, "Type error in %s: expected '%s', got 'Nil' (List)", context_desc, format_st_type(exp_r, c.arena))
			return
		}
		if id, is_id := expr^.(ast.StIdent); is_id && id.Name == "None" {
			if exp_head == "Option" do return
			compile_error(fs.filepath, "Type error in %s: expected '%s', got 'None' (Option)", context_desc, format_st_type(exp_r, c.arena))
			return
		}

		// Structural recursive checks on collection/wrapper constructors (`List(...)`, `Array(...)`, `Some(...)`, `Ok(...)`, `Err(...)`)
		if call, is_call := expr^.(ast.StCall); is_call {
			if cid, is_cid := call.Callee^.(ast.StIdent); is_cid {
				if (cid.Name == "List" && (exp_head == "List" || exp_head == "Seq")) ||
				   (cid.Name == "Array" && (exp_head == "Array" || exp_head == "Seq")) {
					if len(call.TypeArgs) == 1 && len(nt.TypeArgs) == 1 && !are_types_compatible(c, fs, nt.TypeArgs[0], call.TypeArgs[0]) {
						compile_error(fs.filepath, "Type error in %s: expected '%s', got '%s[%s]'", context_desc, format_st_type(exp_r, c.arena), cid.Name, format_st_type(call.TypeArgs[0], c.arena))
						return
					}
					if len(nt.TypeArgs) == 1 {
						for el in call.Args {
							check_type_assignable(c, fs, nt.TypeArgs[0], el, context_desc)
						}
					}
					return
				}
				if cid.Name == "Some" && len(call.Args) == 1 {
					if exp_head != "Option" {
						compile_error(fs.filepath, "Type error in %s: expected '%s', got 'Option'", context_desc, format_st_type(exp_r, c.arena))
						return
					}
					if len(nt.TypeArgs) == 1 {
						check_type_assignable(c, fs, nt.TypeArgs[0], call.Args[0], context_desc)
					}
					return
				}
				if cid.Name == "Ok" && len(call.Args) == 1 {
					if exp_head != "Result" {
						compile_error(fs.filepath, "Type error in %s: expected '%s', got 'Result'", context_desc, format_st_type(exp_r, c.arena))
						return
					}
					if len(nt.TypeArgs) == 2 {
						check_type_assignable(c, fs, nt.TypeArgs[0], call.Args[0], context_desc)
					}
					return
				}
				if cid.Name == "Err" && len(call.Args) == 1 {
					if exp_head != "Result" {
						compile_error(fs.filepath, "Type error in %s: expected '%s', got 'Result'", context_desc, format_st_type(exp_r, c.arena))
						return
					}
					if len(nt.TypeArgs) == 2 {
						check_type_assignable(c, fs, nt.TypeArgs[1], call.Args[0], context_desc)
					}
					return
				}
			}
		}
	}

	if tup_exp, is_tup_exp := exp_r^.(ast.StTupleType); is_tup_exp {
		if tup_expr, is_te := expr^.(ast.StTupleExpr); is_te {
			if len(tup_exp.ElemTypes) != len(tup_expr.Elems) {
				compile_error(fs.filepath, "Type error in %s: expected %d-tuple '%s', got %d-tuple", context_desc, len(tup_exp.ElemTypes), format_st_type(exp_r, c.arena), len(tup_expr.Elems))
				return
			}
			for idx in 0 ..< len(tup_exp.ElemTypes) {
				check_type_assignable(c, fs, tup_exp.ElemTypes[idx], tup_expr.Elems[idx], context_desc)
			}
			return
		}
	}

	actual := infer_concrete_expr_type(c, fs, expr)
	if actual == nil do return

	if !are_types_compatible(c, fs, exp_r, actual) {
		compile_error(
			fs.filepath,
			"Type error in %s: expected '%s', got '%s'",
			context_desc,
			format_st_type(exp_r, c.arena),
			format_st_type(actual, c.arena),
		)
	}
}

qualify_def_site_type :: proc(c: ^StCompiler, def_site: DeclSiteInfo, t: ^ast.StType) -> ^ast.StType {
	if t == nil do return nil
	resolved := resolve_type_alias(c, def_site.pkg_id, def_site.file_imports, t)
	if resolved == nil do return nil
	switch x in resolved^ {
	case ast.StNamedType:
		new_args := make([]^ast.StType, len(x.TypeArgs), c.arena)
		for ta, idx in x.TypeArgs {
			new_args[idx] = qualify_def_site_type(c, def_site, ta)
		}
		tmp_fs := FuncScope{pkg_id = def_site.pkg_id, filepath = def_site.filepath, file_imports = def_site.file_imports}
		qhead := canonicalize_type_head(c, &tmp_fs, x.Name)
		return make_named_type(qhead, new_args, c.arena)
	case ast.StTupleType:
		new_el := make([]^ast.StType, len(x.ElemTypes), c.arena)
		for el, idx in x.ElemTypes {
			new_el[idx] = qualify_def_site_type(c, def_site, el)
		}
		out := new(ast.StType, c.arena)
		out^ = ast.StTupleType{ElemTypes = new_el}
		return out
	case ast.StFuncType:
		return resolved
	}
	return resolved
}

collect_callee_type_params :: proc(
	c: ^StCompiler,
	caller_fs: ^FuncScope,
	callee_name: string,
	def_site: DeclSiteInfo,
	owner_class: string,
	owner_object: string,
	owner_enum: string,
	out_tparams: ^[dynamic]string,
) {
	if owner_class != "" {
		if md, _, ok_m := find_method_on_qtype(c, owner_class, callee_name); ok_m {
			for tp in md.TypeParams do append(out_tparams, tp)
		}
		if cls, ok := c.classes[owner_class]; ok {
			for tp in cls.TypeParams do append(out_tparams, tp)
			if len(cls.Extends) > 0 {
				site := c.decl_sites[owner_class]
				tkeys := make([dynamic]string, 0, c.arena)
				collect_all_traits_rec(c, site.pkg_id, site.file_imports, cls.Extends, &tkeys, site.filepath)
				for tk in tkeys {
					for tp in c.traits[tk].decl.TypeParams do append(out_tparams, tp)
				}
			}
		}
		if tr, ok := c.traits[owner_class]; ok {
			for tp in tr.decl.TypeParams do append(out_tparams, tp)
			if len(tr.decl.Extends) > 0 {
				tkeys := make([dynamic]string, 0, c.arena)
				collect_all_traits_rec(c, tr.site.pkg_id, tr.site.file_imports, tr.decl.Extends, &tkeys, tr.site.filepath)
				for tk in tkeys {
					for tp in c.traits[tk].decl.TypeParams do append(out_tparams, tp)
				}
			}
		}
	}
	if owner_object != "" {
		if md, _, ok_m := find_method_on_qtype(c, owner_object, callee_name); ok_m {
			for tp in md.TypeParams do append(out_tparams, tp)
		}
		if obj, ok := c.objects[owner_object]; ok && len(obj.Extends) > 0 {
			site := c.decl_sites[owner_object]
			tkeys := make([dynamic]string, 0, c.arena)
			collect_all_traits_rec(c, site.pkg_id, site.file_imports, obj.Extends, &tkeys, site.filepath)
			for tk in tkeys {
				for tp in c.traits[tk].decl.TypeParams do append(out_tparams, tp)
			}
		}
	}
	if owner_enum != "" {
		if md, _, ok_m := find_method_on_qtype(c, owner_enum, callee_name); ok_m {
			for tp in md.TypeParams do append(out_tparams, tp)
		}
		if en, ok := c.enum_decls[owner_enum]; ok {
			for tp in en.TypeParams do append(out_tparams, tp)
			if len(en.Extends) > 0 {
				site := c.decl_sites[owner_enum]
				tkeys := make([dynamic]string, 0, c.arena)
				collect_all_traits_rec(c, site.pkg_id, site.file_imports, en.Extends, &tkeys, site.filepath)
				for tk in tkeys {
					for tp in c.traits[tk].decl.TypeParams do append(out_tparams, tp)
				}
			}
		}
	}
	if ldef, is_ldef := lookup_local_def(caller_fs, callee_name); is_ldef {
		for tp in ldef.TypeParams do append(out_tparams, tp)
	}
	qfn := pkg_qual(def_site.pkg_id, callee_name, c.arena)
	if md, ok := c.top_funcs[qfn]; ok {
		for tp in md.TypeParams do append(out_tparams, tp)
	}
	if cls, ok := c.classes[qfn]; ok {
		for tp in cls.TypeParams do append(out_tparams, tp)
	}
}

check_resolved_call_arg_types :: proc(
	c: ^StCompiler,
	caller_fs: ^FuncScope,
	call: ast.StCall,
	params: []ast.StParam,
	def_site: DeclSiteInfo,
	callee_name: string,
	owner_class: string,
	owner_object: string,
	owner_enum: string,
) {
	tparams := make([dynamic]string, 0, c.arena)
	collect_callee_type_params(c, caller_fs, callee_name, def_site, owner_class, owner_object, owner_enum, &tparams)
	tparam_set := make(map[string]bool, allocator = c.arena)
	for tp in tparams do tparam_set[tp] = true

	bindings := make(map[string]^ast.StType, allocator = c.arena)
	owner_q := owner_class if owner_class != "" else (owner_object if owner_object != "" else owner_enum)
	bound_explicit_targs := false
	if call.Callee != nil && owner_q != "" {
		if mem_c, is_mem := call.Callee^.(ast.StMember); is_mem {
			is_static_enum_ctor := false
			if owner_enum != "" {
				if emap, has_en := c.enums[owner_enum]; has_en && (callee_name in emap) {
					if id_o, is_id_o := mem_c.Object^.(ast.StIdent); is_id_o && !is_shadowed(c, caller_fs, id_o.Name) {
						if qen, _, ok_e := resolve_pkg_enum(c, caller_fs, id_o.Name); ok_e && qen == owner_enum {
							is_static_enum_ctor = true
						}
					} else if inner_m, is_im := mem_c.Object^.(ast.StMember); is_im {
						if pkg_id_node, is_pid := inner_m.Object^.(ast.StIdent); is_pid {
							if tpkg, is_p := resolve_import_alias(c, caller_fs, pkg_id_node.Name); is_p && pkg_qual(tpkg, inner_m.Member, c.arena) == owner_enum {
								is_static_enum_ctor = true
							}
						}
					}
				}
			}
			if !is_static_enum_ctor {
				if md, _, decl_owner_q, ok_m := find_method_and_owner_on_qtype(c, owner_q, callee_name); ok_m {
					md_tp_set := make(map[string]bool, allocator = c.arena)
					for mtp in md.TypeParams do md_tp_set[mtp] = true
					if len(call.TypeArgs) > 0 && len(call.TypeArgs) == len(md.TypeParams) {
						for mtp, idx in md.TypeParams {
							bindings[mtp] = call.TypeArgs[idx]
						}
						bound_explicit_targs = true
					}
					recv_t := infer_concrete_expr_type(c, caller_fs, mem_c.Object, false)
					ob := extract_owner_type_bindings_for_target(c, caller_fs, owner_q, recv_t, decl_owner_q)
					for k, v in ob {
						if !md_tp_set[k] && v != nil {
							bindings[k] = v
							delete_key(&tparam_set, k)
						}
					}
				}
			}
		} else if _, is_id := call.Callee^.(ast.StIdent); is_id && caller_fs.has_this {
			if owner_q == caller_fs.enclosing_class || owner_q == caller_fs.enclosing_object || owner_q == caller_fs.enclosing_enum {
				if md, _, decl_owner_q, ok_m := find_method_and_owner_on_qtype(c, owner_q, callee_name); ok_m {
					md_tp_set := make(map[string]bool, allocator = c.arena)
					for mtp in md.TypeParams do md_tp_set[mtp] = true
					if len(call.TypeArgs) > 0 && len(call.TypeArgs) == len(md.TypeParams) {
						for mtp, idx in md.TypeParams {
							bindings[mtp] = call.TypeArgs[idx]
						}
						bound_explicit_targs = true
					}
					ob := extract_owner_type_bindings_for_target(c, caller_fs, owner_q, nil, decl_owner_q)
					for k, v in ob {
						if !md_tp_set[k] && v != nil {
							bindings[k] = v
							delete_key(&tparam_set, k)
						}
					}
				}
			}
		}
	}
	if !bound_explicit_targs && len(call.TypeArgs) > 0 && len(call.TypeArgs) == len(tparams) {
		for tp, idx in tparams {
			bindings[tp] = call.TypeArgs[idx]
		}
	}

	eff_site := def_site
	if eff_site.filepath == "" {
		eff_site = DeclSiteInfo{pkg_id = caller_fs.pkg_id, filepath = caller_fs.filepath, file_imports = caller_fs.file_imports}
	}

	// First pass: unify generic type parameters from concrete arguments
	for idx in 0 ..< len(call.Args) {
		aname := call.ArgNames[idx] if call.ArgNames != nil && idx < len(call.ArgNames) else ""
		target_pi := map_call_arg_to_param_index(params, idx, aname)
		if target_pi < 0 || target_pi >= len(params) do continue
		pt := params[target_pi].Type
		if pt == nil do continue
		q_pt := qualify_def_site_type(c, eff_site, pt)
		at := infer_concrete_expr_type(c, caller_fs, call.Args[idx])
		if is_call_arg_spread(call, idx) {
			at, _ = is_spreadable_sequence_type(c, caller_fs, at)
		}
		unify_param_type(c, caller_fs, q_pt, at, tparam_set, &bindings)
	}

	// Temporarily mark any still-unbound callee type parameters as active wildcards
	saved_active := make([dynamic]string, 0, c.arena)
	for tp in tparams {
		if _, has_b := bindings[tp]; !has_b && !caller_fs.active_type_params[tp] {
			caller_fs.active_type_params[tp] = true
			append(&saved_active, tp)
		}
	}
	defer {
		for tp in saved_active {
			delete_key(&caller_fs.active_type_params, tp)
		}
	}

	// Second pass: verify each provided argument against its instantiated parameter type
	for idx in 0 ..< len(call.Args) {
		aname := call.ArgNames[idx] if call.ArgNames != nil && idx < len(call.ArgNames) else ""
		target_pi := map_call_arg_to_param_index(params, idx, aname)
		if target_pi < 0 || target_pi >= len(params) do continue
		is_sp := is_call_arg_spread(call, idx)
		if is_sp && !params[target_pi].IsVararg {
			saved_p := enter_node(call.Args[idx])
			compile_error(caller_fs.filepath, "Compile error: cannot unpack spread argument ('*') into non-variadic parameter '%s' of '%s'", params[target_pi].Name, callee_name)
			current_src_pos = saved_p
			continue
		}
		if is_sp {
			seq_t := infer_concrete_expr_type(c, caller_fs, call.Args[idx])
			elem_t, ok_seq := is_spreadable_sequence_type(c, caller_fs, seq_t)
			if !ok_seq {
				saved_p := enter_node(call.Args[idx])
				compile_error(
					caller_fs.filepath,
					"Type error: cannot spread non-sequence value of type '%s' with '*'",
					format_st_type(seq_t, c.arena),
				)
				current_src_pos = saved_p
				continue
			}
			pt := params[target_pi].Type
			if pt != nil && elem_t != nil {
				q_pt := qualify_def_site_type(c, eff_site, pt)
				inst_pt := substitute_type_params(q_pt, bindings, c.arena)
				exp_r := resolve_type_alias(c, caller_fs.pkg_id, caller_fs.file_imports, inst_pt)
				is_any := false
				if exp_r != nil {
					if ent, is_ent := exp_r^.(ast.StNamedType); is_ent && (ent.Name == "Any" || is_active_type_param(caller_fs, ent.Name)) {
						is_any = true
					}
				}
				if exp_r != nil && !is_any && !are_types_compatible(c, caller_fs, exp_r, elem_t) {
					saved_p := enter_node(call.Args[idx])
					compile_error(
						caller_fs.filepath,
						"Type error in spread argument '%s' in call to '%s': expected sequence of '%s', got sequence of '%s'",
						params[target_pi].Name,
						callee_name,
						format_st_type(exp_r, c.arena),
						format_st_type(elem_t, c.arena),
					)
					current_src_pos = saved_p
				}
			}
			continue
		}
		pt := params[target_pi].Type
		if pt == nil do continue
		q_pt := qualify_def_site_type(c, eff_site, pt)
		inst_pt := substitute_type_params(q_pt, bindings, c.arena)
		desc := fmt.aprintf("argument '%s' in call to '%s'", params[target_pi].Name, callee_name, allocator = c.arena)
		check_type_assignable(c, caller_fs, inst_pt, call.Args[idx], desc)
	}

	// Third pass: verify all declared type bounds (`[T <: Bound]` / `[T : Ordering]`)
	tbounds := make([dynamic]ast.StTypeBound, 0, c.arena)
	collect_callee_type_bounds(c, caller_fs, callee_name, def_site, owner_class, owner_object, owner_enum, &tbounds)
	if len(tbounds) > 0 {
		check_type_bounds(c, caller_fs, tbounds[:], bindings, eff_site, callee_name)
	}
}

// ============================================================================
// Extension Return-Type Inference, Stdlib Inference & Type Bound Verification
// ============================================================================

extract_owner_type_bindings :: proc(c: ^StCompiler, tparams: []string, owner_t: ^ast.StType) -> map[string]^ast.StType {
	bindings := make(map[string]^ast.StType, allocator = c.arena)
	if owner_t == nil || len(tparams) == 0 do return bindings
	if nt, is_nt := owner_t^.(ast.StNamedType); is_nt && len(nt.TypeArgs) == len(tparams) {
		for tp, idx in tparams {
			bindings[tp] = nt.TypeArgs[idx]
		}
	}
	return bindings
}

owner_decl_type_params :: proc(c: ^StCompiler, owner_q: string) -> []string {
	if cls, ok := c.classes[owner_q]; ok do return cls.TypeParams
	if tr, ok := c.traits[owner_q]; ok do return tr.decl.TypeParams
	if en, ok := c.enum_decls[owner_q]; ok do return en.TypeParams
	return nil
}

owner_extends_info :: proc(c: ^StCompiler, owner_q: string) -> (DeclSiteInfo, []string, []^ast.StType, bool) {
	if strings.has_prefix(owner_q, "object$") {
		raw_obj := owner_q[7:]
		if obj, ok := c.objects[raw_obj]; ok {
			return c.decl_sites[raw_obj], obj.Extends, obj.ExtendTypes, true
		}
		return DeclSiteInfo{}, nil, nil, false
	}
	if cls, ok := c.classes[owner_q]; ok {
		return c.decl_sites[owner_q], cls.Extends, cls.ExtendTypes, true
	}
	if tr, ok := c.traits[owner_q]; ok {
		return tr.site, tr.decl.Extends, tr.decl.ExtendTypes, true
	}
	if obj, ok := c.objects[owner_q]; ok {
		return c.decl_sites[owner_q], obj.Extends, obj.ExtendTypes, true
	}
	if en, ok := c.enum_decls[owner_q]; ok {
		return c.decl_sites[owner_q], en.Extends, en.ExtendTypes, true
	}
	return DeclSiteInfo{}, nil, nil, false
}

walk_extends_type_bindings_rec :: proc(
	c: ^StCompiler,
	cur_owner_q: string,
	cur_bindings: map[string]^ast.StType,
	target_owner_q: string,
	visited: ^map[string]bool,
) -> (map[string]^ast.StType, bool) {
	if visited[cur_owner_q] do return nil, false
	visited[cur_owner_q] = true
	site, ext_names, ext_types, ok_e := owner_extends_info(c, cur_owner_q)
	if !ok_e || len(ext_names) == 0 do return nil, false
	for idx := len(ext_names) - 1; idx >= 0; idx -= 1 {
		parent_q, ok_tr := resolve_pkg_trait(c, site.pkg_id, site.file_imports, ext_names[idx])
		if !ok_tr do continue
		parent_tr := c.traits[parent_q]
		pbindings := make(map[string]^ast.StType, allocator = c.arena)
		if idx < len(ext_types) && ext_types[idx] != nil && len(parent_tr.decl.TypeParams) > 0 {
			q_ext := qualify_def_site_type(c, site, ext_types[idx])
			inst_ext := substitute_type_params(q_ext, cur_bindings, c.arena)
			if nt, is_nt := inst_ext^.(ast.StNamedType); is_nt && len(nt.TypeArgs) == len(parent_tr.decl.TypeParams) {
				for tp, ti in parent_tr.decl.TypeParams {
					pbindings[tp] = nt.TypeArgs[ti]
				}
			}
		}
		if parent_q == target_owner_q {
			return pbindings, true
		}
		if res, ok_rec := walk_extends_type_bindings_rec(c, parent_q, pbindings, target_owner_q, visited); ok_rec {
			return res, true
		}
	}
	return nil, false
}

extract_owner_type_bindings_for_target :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	recv_owner_q: string,
	recv_t: ^ast.StType,
	target_owner_q: string,
) -> map[string]^ast.StType {
	if recv_owner_q == "" || target_owner_q == "" {
		return make(map[string]^ast.StType, allocator = c.arena)
	}
	resolved_recv := recv_t
	if recv_t != nil && fs != nil {
		resolved_recv = resolve_type_alias(c, fs.pkg_id, fs.file_imports, recv_t)
	}
	recv_tps := owner_decl_type_params(c, recv_owner_q)
	cur_bindings := extract_owner_type_bindings(c, recv_tps, resolved_recv)
	if len(cur_bindings) == 0 && len(recv_tps) > 0 && fs != nil {
		if fs.enclosing_class == recv_owner_q || fs.enclosing_enum == recv_owner_q {
			for tp in recv_tps {
				if is_active_type_param(fs, tp) {
					cur_bindings[tp] = make_named_type(tp, nil, c.arena)
				}
			}
		}
	}
	if recv_owner_q == target_owner_q {
		return cur_bindings
	}
	visited := make(map[string]bool, allocator = c.arena)
	if found, ok := walk_extends_type_bindings_rec(c, recv_owner_q, cur_bindings, target_owner_q, &visited); ok {
		return found
	}
	return make(map[string]^ast.StType, allocator = c.arena)
}

instantiate_callable_return_type :: proc(
	c: ^StCompiler,
	caller_fs: ^FuncScope,
	tparams: []string,
	params: []ast.StParam,
	ret_t: ^ast.StType,
	def_site: DeclSiteInfo,
	args: []^ast.StExpr,
	arg_names: []string,
	explicit_targs: []^ast.StType,
	emit_diagnostics: bool,
	arg_spreads: []bool = nil,
) -> ^ast.StType {
	if ret_t == nil do return nil
	eff_site := def_site
	if eff_site.filepath == "" {
		eff_site = DeclSiteInfo{pkg_id = caller_fs.pkg_id, filepath = caller_fs.filepath, file_imports = caller_fs.file_imports}
	}
	q_ret := qualify_def_site_type(c, eff_site, ret_t)
	if len(tparams) == 0 do return q_ret

	tparam_set := make(map[string]bool, allocator = c.arena)
	for tp in tparams do tparam_set[tp] = true
	bindings := make(map[string]^ast.StType, allocator = c.arena)
	if len(explicit_targs) == len(tparams) {
		for tp, idx in tparams {
			bindings[tp] = explicit_targs[idx]
		}
	}
	for idx in 0 ..< len(args) {
		aname := arg_names[idx] if arg_names != nil && idx < len(arg_names) else ""
		target_pi := map_call_arg_to_param_index(params, idx, aname)
		if target_pi < 0 || target_pi >= len(params) do continue
		pt := params[target_pi].Type
		if pt == nil do continue
		q_pt := qualify_def_site_type(c, eff_site, pt)
		at := infer_concrete_expr_type(c, caller_fs, args[idx], emit_diagnostics)
		if arg_spreads != nil && idx < len(arg_spreads) && arg_spreads[idx] {
			at, _ = is_spreadable_sequence_type(c, caller_fs, at)
		}
		unify_param_type(c, caller_fs, q_pt, at, tparam_set, &bindings)
	}
	for tp in tparams {
		if _, ok := bindings[tp]; !ok do return nil
	}
	return substitute_type_params(q_ret, bindings, c.arena)
}

infer_iterator_type_from_source :: proc(c: ^StCompiler, fs: ^FuncScope, src_t: ^ast.StType) -> ^ast.StType {
	if src_t == nil {
		return make_named_type("Iterator", nil, c.arena)
	}
	src_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, src_t)
	if src_r == nil {
		return make_named_type("Iterator", nil, c.arena)
	}
	if nt, is_nt := src_r^.(ast.StNamedType); is_nt {
		head := canonicalize_type_head(c, fs, nt.Name)
		switch head {
		case "List", "Seq", "Array", "ArrayBuffer", "Deque", "Set", "MutableSet", "Iterator", "Option", "Channel":
			if len(nt.TypeArgs) == 1 {
				return make_named_type("Iterator", nt.TypeArgs, c.arena)
			}
		case "Result":
			if len(nt.TypeArgs) >= 1 {
				targs := make([]^ast.StType, 1, c.arena)
				targs[0] = nt.TypeArgs[0]
				return make_named_type("Iterator", targs, c.arena)
			}
		case "Map", "MutableMap":
			if len(nt.TypeArgs) == 2 {
				tup := new(ast.StType, c.arena)
				tup^ = ast.StTupleType{ElemTypes = nt.TypeArgs}
				targs := make([]^ast.StType, 1, c.arena)
				targs[0] = tup
				return make_named_type("Iterator", targs, c.arena)
			}
		case "Range", "Bytes":
			targs := make([]^ast.StType, 1, c.arena)
			targs[0] = make_named_type("Int", nil, c.arena)
			return make_named_type("Iterator", targs, c.arena)
		case "String":
			targs := make([]^ast.StType, 1, c.arena)
			targs[0] = make_named_type("Char", nil, c.arena)
			return make_named_type("Iterator", targs, c.arena)
		}
	}
	return make_named_type("Iterator", nil, c.arena)
}

infer_stdlib_module_call_type :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	mod_tag: string,
	member: string,
	call: ast.StCall,
	emit_diagnostics: bool,
) -> ^ast.StType {
	switch mod_tag {
	case "File#Module":
		switch member {
		case "open", "openRead", "apply", "of":
			return make_result_type("File", "IoError", c.arena)
		case "withFile":
			if len(call.TypeArgs) == 1 {
				rargs := make([]^ast.StType, 2, c.arena)
				rargs[0] = call.TypeArgs[0]
				rargs[1] = make_named_type("IoError", nil, c.arena)
				return make_named_type("Result", rargs, c.arena)
			}
			if len(call.Args) >= 2 {
				fn_arg := call.Args[len(call.Args) - 1]
				file_pt := [1]^ast.StType{make_named_type("File", nil, c.arena)}
				if rt := infer_callable_arg_return_type(c, fs, fn_arg, file_pt[:]); rt != nil {
					rargs := make([]^ast.StType, 2, c.arena)
					rargs[0] = rt
					rargs[1] = make_named_type("IoError", nil, c.arena)
					return make_named_type("Result", rargs, c.arena)
				}
			}
		}
	case "Fs#Module":
		switch member {
		case "lines", "walkDirIter":
			it_args := make([]^ast.StType, 1, c.arena)
			it_args[0] = make_named_type("String", nil, c.arena)
			res_args := make([]^ast.StType, 2, c.arena)
			res_args[0] = make_named_type("Iterator", it_args, c.arena)
			res_args[1] = make_named_type("IoError", nil, c.arena)
			return make_named_type("Result", res_args, c.arena)
		case "readString", "readText", "canonicalize", "absPath", "readLink", "createTempFile", "createTempDir", "tempDir":
			return make_result_type("String", "IoError", c.arena)
		case "readBytes":
			return make_result_type("Bytes", "IoError", c.arena)
		case "readLines", "walkDir", "glob":
			list_args := make([]^ast.StType, 1, c.arena)
			list_args[0] = make_named_type("String", nil, c.arena)
			res_args := make([]^ast.StType, 2, c.arena)
			res_args[0] = make_named_type("List", list_args, c.arena)
			res_args[1] = make_named_type("IoError", nil, c.arena)
			return make_named_type("Result", res_args, c.arena)
		case "listDir", "readDir":
			list_args := make([]^ast.StType, 1, c.arena)
			list_args[0] = make_named_type("DirEntry", nil, c.arena)
			res_args := make([]^ast.StType, 2, c.arena)
			res_args[0] = make_named_type("List", list_args, c.arena)
			res_args[1] = make_named_type("IoError", nil, c.arena)
			return make_named_type("Result", res_args, c.arena)
		case "stat", "lstat":
			return make_result_type("FileStat", "IoError", c.arena)
		case "open", "openRead", "openTempFile":
			return make_result_type("File", "IoError", c.arena)
		case "writeString", "writeText", "writeBytes", "appendString", "appendText", "appendBytes",
		     "mkdir", "mkdirAll", "remove", "removeAll", "rename", "move", "copy", "copyFile", "symlink", "chmod":
			return make_result_type("Unit", "IoError", c.arena)
		case "exists", "isFile", "isDir", "isDirectory", "isSymlink":
			return make_named_type("Boolean", nil, c.arena)
		case "withFile":
			if len(call.TypeArgs) == 1 {
				rargs := make([]^ast.StType, 2, c.arena)
				rargs[0] = call.TypeArgs[0]
				rargs[1] = make_named_type("IoError", nil, c.arena)
				return make_named_type("Result", rargs, c.arena)
			}
			if len(call.Args) >= 2 {
				fn_arg := call.Args[len(call.Args) - 1]
				file_pt := [1]^ast.StType{make_named_type("File", nil, c.arena)}
				if rt := infer_callable_arg_return_type(c, fs, fn_arg, file_pt[:]); rt != nil {
					rargs := make([]^ast.StType, 2, c.arena)
					rargs[0] = rt
					rargs[1] = make_named_type("IoError", nil, c.arena)
					return make_named_type("Result", rargs, c.arena)
				}
			}
		}
	case "List#Module", "Array#Module", "ArrayBuffer#Module", "Deque#Module", "PriorityQueue#Module", "Set#Module", "MutableSet#Module":
		coll_head := mod_tag[:strings.index_byte(mod_tag, '#')]
		switch member {
		case "empty", "min", "max", "by", "withComparator":
			return make_named_type(coll_head, call.TypeArgs, c.arena)
		case "range":
			targs := make([]^ast.StType, 1, c.arena)
			targs[0] = make_named_type("Int", nil, c.arena)
			return make_named_type(coll_head, targs, c.arena)
		case "fill":
			if len(call.TypeArgs) == 1 {
				return make_named_type(coll_head, call.TypeArgs, c.arena)
			}
			if len(call.Args) >= 2 {
				if et := infer_concrete_expr_type(c, fs, call.Args[1], false); et != nil {
					targs := make([]^ast.StType, 1, c.arena)
					targs[0] = et
					return make_named_type(coll_head, targs, c.arena)
				}
			}
			return make_named_type(coll_head, nil, c.arena)
		case "of", "apply":
			if len(call.TypeArgs) == 1 {
				return make_named_type(coll_head, call.TypeArgs, c.arena)
			}
			if len(call.Args) > 0 {
				if et := infer_concrete_expr_type(c, fs, call.Args[0], false); et != nil {
					targs := make([]^ast.StType, 1, c.arena)
					targs[0] = et
					return make_named_type(coll_head, targs, c.arena)
				}
			}
			return make_named_type(coll_head, nil, c.arena)
		case "fromSeq", "fromList":
			if len(call.TypeArgs) == 1 {
				return make_named_type(coll_head, call.TypeArgs, c.arena)
			}
			if len(call.Args) == 1 {
				if st := infer_concrete_expr_type(c, fs, call.Args[0], false); st != nil {
					if elem_t := infer_for_generator_elem_type(c, fs, st); elem_t != nil {
						targs := make([]^ast.StType, 1, c.arena)
						targs[0] = elem_t
						return make_named_type(coll_head, targs, c.arena)
					}
				}
			}
			return make_named_type(coll_head, nil, c.arena)
		}
	case "Map#Module", "MutableMap#Module":
		map_head := mod_tag[:strings.index_byte(mod_tag, '#')]
		switch member {
		case "empty":
			return make_named_type(map_head, call.TypeArgs, c.arena)
		case "of", "apply":
			if len(call.TypeArgs) == 2 {
				return make_named_type(map_head, call.TypeArgs, c.arena)
			}
			if len(call.Args) > 0 {
				if et := infer_concrete_expr_type(c, fs, call.Args[0], false); et != nil {
					if tup, is_tup := et^.(ast.StTupleType); is_tup && len(tup.ElemTypes) == 2 {
						return make_named_type(map_head, tup.ElemTypes, c.arena)
					}
				}
			}
			return make_named_type(map_head, nil, c.arena)
		case "fromSeq", "fromList":
			if len(call.TypeArgs) == 2 {
				return make_named_type(map_head, call.TypeArgs, c.arena)
			}
			if len(call.Args) == 1 {
				if st := infer_concrete_expr_type(c, fs, call.Args[0], false); st != nil {
					if elem_t := infer_for_generator_elem_type(c, fs, st); elem_t != nil {
						if tup, is_tup := elem_t^.(ast.StTupleType); is_tup && len(tup.ElemTypes) == 2 {
							return make_named_type(map_head, tup.ElemTypes, c.arena)
						}
					}
				}
			}
			return make_named_type(map_head, nil, c.arena)
		}
	case "Iterator#Module":
		switch member {
		case "empty":
			return make_named_type("Iterator", call.TypeArgs, c.arena)
		case "range", "rangeInclusive", "from":
			targs := make([]^ast.StType, 1, c.arena)
			targs[0] = make_named_type("Int", nil, c.arena)
			return make_named_type("Iterator", targs, c.arena)
		case "of", "apply", "iterate":
			if len(call.TypeArgs) == 1 {
				return make_named_type("Iterator", call.TypeArgs, c.arena)
			}
			if len(call.Args) > 0 {
				et := infer_concrete_expr_type(c, fs, call.Args[0], emit_diagnostics)
				if et != nil {
					targs := make([]^ast.StType, 1, c.arena)
					targs[0] = et
					return make_named_type("Iterator", targs, c.arena)
				}
			}
			return make_named_type("Iterator", nil, c.arena)
		case "fromSeq", "fromList":
			if len(call.Args) == 1 {
				st := infer_concrete_expr_type(c, fs, call.Args[0], emit_diagnostics)
				return infer_iterator_type_from_source(c, fs, st)
			}
			return make_named_type("Iterator", nil, c.arena)
		case "continually", "fill", "unfold", "fromNext":
			return make_named_type("Iterator", call.TypeArgs, c.arena)
		}
	case "Bytes#Module":
		switch member {
		case "fromHex", "fromBase64":
			return make_result_type("Bytes", "String", c.arena)
		case "empty", "alloc", "of", "fromString", "fromSeq", "fromList", "fromArray":
			return make_named_type("Bytes", nil, c.arena)
		}
	case "ULong#Module":
		switch member {
		case "MaxValue", "MAX_VALUE", "MinValue", "MIN_VALUE", "of", "apply", "fromBits", "divide", "div", "remainder", "rem", "mod":
			return make_named_type("ULong", nil, c.arena)
		case "ordering":
			targs := make([]^ast.StType, 1, c.arena)
			targs[0] = make_named_type("ULong", nil, c.arena)
			return make_named_type("Ordering", targs, c.arena)
		case "parse":
			return make_result_type("ULong", "String", c.arena)
		case "parseOpt":
			return make_option_type("ULong", c.arena)
		case "toString", "toHex", "toHexString":
			return make_named_type("String", nil, c.arena)
		case "toDouble":
			return make_named_type("Double", nil, c.arena)
		case "compare":
			return make_named_type("Int", nil, c.arena)
		case "lt", "le", "gt", "ge":
			return make_named_type("Boolean", nil, c.arena)
		}
	case "Duration#Module":
		switch member {
		case "parse":
			return make_result_type("Duration", "String", c.arena)
		case "zero", "Zero", "ZERO", "ofNanos", "nanos", "ofMicros", "micros", "ofMillis", "millis",
		     "apply", "of", "ofSeconds", "seconds", "ofMinutes", "minutes", "ofHours", "hours", "ofDays", "days", "between":
			return make_named_type("Duration", nil, c.arena)
		}
	case "DateTime#Module":
		switch member {
		case "of", "apply", "parseIso8601", "parseFormat":
			return make_result_type("DateTime", "String", c.arena)
		case "fromUnixMillis", "fromUnixSeconds":
			return make_named_type("DateTime", nil, c.arena)
		case "between":
			return make_named_type("Duration", nil, c.arena)
		}
	case "Time#Module":
		switch member {
		case "parseIso8601":
			return make_result_type("DateTime", "String", c.arena)
		case "nowUtc", "nowLocal", "fromUnixMillis", "fromUnixSeconds":
			return make_named_type("DateTime", nil, c.arena)
		case "monoNanos", "nowNanos", "nowMillis", "unixSeconds", "unixMillis", "unixNanos":
			return make_named_type("Int", nil, c.arena)
		case "monoMillis", "monotonicMillis":
			return make_named_type("Double", nil, c.arena)
		case "sleepMs", "sleep", "sleepNanos":
			return make_named_type("Unit", nil, c.arena)
		case "measure", "measureDuration":
			res_t: ^ast.StType = make_named_type("Any", nil, c.arena)
			if len(call.TypeArgs) == 1 {
				res_t = call.TypeArgs[0]
			} else if len(call.Args) == 1 {
				if rt := infer_callable_arg_return_type(c, fs, call.Args[0], nil); rt != nil {
					res_t = rt
				}
			}
			elems := make([]^ast.StType, 2, c.arena)
			elems[0] = res_t
			elems[1] = make_named_type("Double" if member == "measure" else "Duration", nil, c.arena)
			tup := new(ast.StType, c.arena)
			tup^ = ast.StTupleType{ElemTypes = elems}
			return tup
		}
	case "Crypto#Module":
		switch member {
		case "randomBytes", "sha256Bytes", "sha384Bytes", "sha512Bytes", "sha3_256Bytes", "blake2bBytes", "blake3Bytes", "hmacSha256Bytes", "hmacSha512Bytes":
			return make_named_type("Bytes", nil, c.arena)
		case "blake3Keyed", "hmac", "decryptString":
			return make_result_type("String", "String", c.arena)
		case "blake3KeyedBytes", "hmacBytes", "encrypt", "decrypt",
		     "xchacha20Poly1305Seal", "xchacha20Poly1305Open",
		     "chacha20Poly1305Seal", "chacha20Poly1305Open",
		     "aes256GcmSeal", "aes256GcmOpen":
			return make_result_type("Bytes", "String", c.arena)
		case "randomHex", "randomUuid", "uuid4", "uuidV4", "uuid7", "uuidV7", "crc32Hex", "sha256", "sha384", "sha512", "sha3_256", "blake2b", "blake3", "hmacSha256", "hmacSha512":
			return make_named_type("String", nil, c.arena)
		case "randomInt", "crc32", "adler32":
			return make_named_type("Int", nil, c.arena)
		case "constantTimeEquals", "secureEquals":
			return make_named_type("Boolean", nil, c.arena)
		}
	case "Gzip#Module":
		switch member {
		case "compress":
			return make_named_type("Bytes", nil, c.arena)
		case "decompress":
			return make_result_type("Bytes", "String", c.arena)
		case "decompressString":
			return make_result_type("String", "String", c.arena)
		case "readFile":
			return make_result_type("Bytes", "IoError", c.arena)
		case "readText":
			return make_result_type("String", "IoError", c.arena)
		case "writeFile":
			return make_result_type("Unit", "IoError", c.arena)
		}
	case "Zlib#Module", "Deflate#Module":
		switch member {
		case "compress":
			return make_named_type("Bytes", nil, c.arena)
		case "decompress":
			return make_result_type("Bytes", "String", c.arena)
		case "decompressString":
			return make_result_type("String", "String", c.arena)
		}
	case "Tar#Module":
		switch member {
		case "create", "createGz":
			return make_named_type("Bytes", nil, c.arena)
		case "read", "readGz":
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("TarEntry", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("List", largs, c.arena)
			rargs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "list":
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("String", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("List", largs, c.arena)
			rargs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "readEntry":
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_option_type("Bytes", c.arena)
			rargs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "extract", "extractBytes":
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("String", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("List", largs, c.arena)
			rargs[1] = make_named_type("IoError", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "packDir":
			return make_result_type("Bytes", "IoError", c.arena)
		}
	case "TarEntry#Module":
		switch member {
		case "apply", "of", "file", "dir":
			return make_named_type("TarEntry", nil, c.arena)
		}
	case "Zip#Module":
		switch member {
		case "create":
			return make_named_type("Bytes", nil, c.arena)
		case "read":
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("ZipEntry", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("List", largs, c.arena)
			rargs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "list":
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("String", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("List", largs, c.arena)
			rargs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "readEntry":
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_option_type("Bytes", c.arena)
			rargs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "extract", "extractBytes":
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("String", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("List", largs, c.arena)
			rargs[1] = make_named_type("IoError", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "packDir":
			return make_result_type("Bytes", "IoError", c.arena)
		}
	case "ZipEntry#Module":
		switch member {
		case "apply", "of", "file", "dir":
			return make_named_type("ZipEntry", nil, c.arena)
		}
	case "Math#Module":
		switch member {
		case "abs", "signum", "sign", "min", "max", "clamp":
			return infer_polymorphic_math_numeric_type(c, fs, call.Args, emit_diagnostics)
		case "powInt", "round", "floorDiv", "floorMod", "gcd", "lcm",
		     "bitCount", "leadingZeros", "trailingZeros", "highestOneBit", "lowestOneBit", "nextPowerOfTwo",
		     "randomInt", "randomBetween", "MaxInt", "MinInt":
			return make_named_type("Int", nil, c.arena)
		case "MaxLong", "MinLong":
			return make_named_type("Long", nil, c.arena)
		case "isNaN", "isInfinite", "isFinite":
			return make_named_type("Boolean", nil, c.arena)
		case "setSeed":
			return make_named_type("Unit", nil, c.arena)
		case "shuffle":
			if len(call.TypeArgs) == 1 {
				return make_named_type("List", call.TypeArgs, c.arena)
			}
			if len(call.Args) == 1 {
				if st := infer_concrete_expr_type(c, fs, call.Args[0], false); st != nil {
					if elem_t := infer_for_generator_elem_type(c, fs, st); elem_t != nil {
						targs := make([]^ast.StType, 1, c.arena)
						targs[0] = elem_t
						return make_named_type("List", targs, c.arena)
					}
				}
			}
			return make_named_type("List", nil, c.arena)
		case "sample", "choice":
			elem_t: ^ast.StType = nil
			if len(call.TypeArgs) == 1 {
				elem_t = call.TypeArgs[0]
			} else if len(call.Args) >= 1 {
				if st := infer_concrete_expr_type(c, fs, call.Args[0], false); st != nil {
					elem_t = infer_for_generator_elem_type(c, fs, st)
				}
			}
			targs: []^ast.StType = nil
			if elem_t != nil {
				targs = make([]^ast.StType, 1, c.arena)
				targs[0] = elem_t
			}
			if member == "sample" && len(call.Args) >= 2 {
				return make_named_type("List", targs, c.arena)
			}
			return make_named_type("Option", targs, c.arena)
		}
	case "Base64#Module":
		switch member {
		case "encode", "encodeUrl":
			return make_named_type("String", nil, c.arena)
		case "decode", "decodeUrl":
			return make_result_type("Bytes", "String", c.arena)
		case "decodeString", "decodeUrlString":
			return make_result_type("String", "String", c.arena)
		}
	case "Url#Module":
		switch member {
		case "encode", "encodeComponent", "encodeForm", "encodeQuery":
			return make_named_type("String", nil, c.arena)
		case "decode", "decodeComponent", "decodeForm":
			return make_result_type("String", "String", c.arena)
		case "decodeQuery":
			margs := make([]^ast.StType, 2, c.arena)
			margs[0] = make_named_type("String", nil, c.arena)
			margs[1] = make_named_type("String", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("Map", margs, c.arena)
			rargs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "parse":
			return make_result_type("ParsedUrl", "String", c.arena)
		}
	case "Json#Module":
		switch member {
		case "decode":
			if len(call.TypeArgs) == 1 {
				rargs := make([]^ast.StType, 2, c.arena)
				rargs[0] = call.TypeArgs[0]
				rargs[1] = make_named_type("String", nil, c.arena)
				return make_named_type("Result", rargs, c.arena)
			}
			return make_result_type("Any", "String", c.arena)
		case "parse":
			return make_result_type("Json", "String", c.arena)
		case "stringify", "encode", "pretty":
			if len(call.TypeArgs) == 1 && len(call.Args) >= 1 && emit_diagnostics {
				arg_t := infer_concrete_expr_type(c, fs, call.Args[0], false)
				if arg_t != nil && !are_types_compatible(c, fs, call.TypeArgs[0], arg_t) {
					compile_error(fs.filepath, "Type error in Json.%s: expected '%s', got '%s'", member, format_st_type(call.TypeArgs[0], c.arena), format_st_type(arg_t, c.arena))
				}
			}
			return make_named_type("String", nil, c.arena)
		case "Null", "null", "emptyObj", "emptyArr", "Bool", "bool", "Num", "num", "Str", "str", "Arr", "Obj", "arr", "obj", "from", "toJson":
			return make_named_type("Json", nil, c.arena)
		}
	case "Csv#Module":
		switch member {
		case "parse":
			s_arg := make([]^ast.StType, 1, c.arena)
			s_arg[0] = make_named_type("String", nil, c.arena)
			row_t := make_named_type("List", s_arg, c.arena)
			r_arg := make([]^ast.StType, 1, c.arena)
			r_arg[0] = row_t
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("List", r_arg, c.arena)
			rargs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "parseWithHeaders":
			margs := make([]^ast.StType, 2, c.arena)
			margs[0] = make_named_type("String", nil, c.arena)
			margs[1] = make_named_type("String", nil, c.arena)
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("Map", margs, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("List", largs, c.arena)
			rargs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "format", "stringify", "formatWithHeaders":
			return make_named_type("String", nil, c.arena)
		}
	case "Toml#Module":
		switch member {
		case "decode":
			if len(call.TypeArgs) == 1 {
				rargs := make([]^ast.StType, 2, c.arena)
				rargs[0] = call.TypeArgs[0]
				rargs[1] = make_named_type("String", nil, c.arena)
				return make_named_type("Result", rargs, c.arena)
			}
			return make_result_type("Any", "String", c.arena)
		case "parse":
			return make_result_type("Json", "String", c.arena)
		case "parseMap":
			margs := make([]^ast.StType, 2, c.arena)
			margs[0] = make_named_type("String", nil, c.arena)
			margs[1] = make_named_type("Any", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("Map", margs, c.arena)
			rargs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "stringify", "format", "encode":
			if len(call.TypeArgs) == 1 && len(call.Args) >= 1 && emit_diagnostics {
				arg_t := infer_concrete_expr_type(c, fs, call.Args[0], false)
				if arg_t != nil && !are_types_compatible(c, fs, call.TypeArgs[0], arg_t) {
					compile_error(fs.filepath, "Type error in Toml.%s: expected '%s', got '%s'", member, format_st_type(call.TypeArgs[0], c.arena), format_st_type(arg_t, c.arena))
				}
			}
			return make_named_type("String", nil, c.arena)
		}
	case "Args#Module", "Cli#Module":
		switch member {
		case "parse", "parseSys":
			return make_named_type("ParsedArgs", nil, c.arena)
		case "spec", "app", "command":
			return make_named_type("CliSpec", nil, c.arena)
		}
	case "CliSpec#Module":
		switch member {
		case "spec", "command", "apply", "of":
			return make_named_type("CliSpec", nil, c.arena)
		}
	case "Net#Module":
		switch member {
		case "resolve":
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("String", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("List", largs, c.arena)
			rargs[1] = make_named_type("NetError", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "resolveIp4", "resolveIp6":
			return make_result_type("String", "NetError", c.arena)
		case "connect", "dialTcp", "connectTls", "dialTls":
			return make_result_type("TcpStream", "NetError", c.arena)
		case "listen", "listenTcp":
			return make_result_type("TcpListener", "NetError", c.arena)
		case "bindUdp":
			return make_result_type("UdpSocket", "NetError", c.arena)
		case "connectUnix", "dialUnix":
			return make_result_type("UnixStream", "NetError", c.arena)
		case "listenUnix":
			return make_result_type("UnixListener", "NetError", c.arena)
		}
	case "Http#Module":
		switch member {
		case "get", "delete", "head", "post", "put", "patch", "postJson", "putJson", "request":
			return make_result_type("HttpResponse", "NetError", c.arena)
		case "serve", "serveOnce", "serveListener", "serveAsync":
			if len(call.Args) >= 2 {
				req_pt := [1]^ast.StType{make_named_type("HttpRequest", nil, c.arena)}
				_ = infer_callable_arg_return_type(c, fs, call.Args[1], req_pt[:])
			}
			if member == "serveAsync" {
				return make_result_type("HttpServer", "NetError", c.arena)
			}
			if member == "serveListener" {
				return make_result_type("Int", "NetError", c.arena)
			}
			return make_result_type("Unit", "NetError", c.arena)
		}
	case "HttpResponse#Module":
		switch member {
		case "apply", "of", "ok", "text", "html", "bytes", "json", "status", "notFound", "badRequest", "redirect":
			return make_named_type("HttpResponse", nil, c.arena)
		}
	case "Process#Module":
		switch member {
		case "spawn":
			return make_result_type("ChildProcess", "IoError", c.arena)
		case "run", "shell":
			return make_result_type("ProcessResult", "IoError", c.arena)
		case "quote", "quoteArgs":
			return make_named_type("String", nil, c.arena)
		case "splitCmd":
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("String", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("List", largs, c.arena)
			rargs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		}
	case "Assert#Module":
		switch member {
		case "assertEq", "assertNe", "assertTrue", "assertFalse", "assertApprox", "assertNone":
			return make_named_type("Unit", nil, c.arena)
		case "fail":
			return make_named_type("Nothing", nil, c.arena)
		case "assertSome":
			if len(call.Args) >= 1 {
				if ot := infer_concrete_expr_type(c, fs, call.Args[0], emit_diagnostics); ot != nil {
					if ot_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, ot); ot_r != nil {
						if ont, is_ont := ot_r^.(ast.StNamedType); is_ont && canonicalize_type_head(c, fs, ont.Name) == "Option" && len(ont.TypeArgs) >= 1 {
							return ont.TypeArgs[0]
						}
					}
				}
			}
			return nil
		case "assertOk":
			if len(call.Args) >= 1 {
				if rt := infer_concrete_expr_type(c, fs, call.Args[0], emit_diagnostics); rt != nil {
					if rt_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, rt); rt_r != nil {
						if rnt, is_rnt := rt_r^.(ast.StNamedType); is_rnt && canonicalize_type_head(c, fs, rnt.Name) == "Result" && len(rnt.TypeArgs) >= 1 {
							return rnt.TypeArgs[0]
						}
					}
				}
			}
			return nil
		case "assertErr":
			if len(call.Args) >= 1 {
				if rt := infer_concrete_expr_type(c, fs, call.Args[0], emit_diagnostics); rt != nil {
					if rt_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, rt); rt_r != nil {
						if rnt, is_rnt := rt_r^.(ast.StNamedType); is_rnt && canonicalize_type_head(c, fs, rnt.Name) == "Result" && len(rnt.TypeArgs) >= 2 {
							return rnt.TypeArgs[1]
						}
					}
				}
			}
			return nil
		}
	case "Sys#Module":
		switch member {
		case "isInterrupted", "hasSignal", "unsetEnv":
			return make_named_type("Boolean", nil, c.arena)
		case "pollSignal", "waitSignal", "env", "homeDir":
			return make_option_type("String", c.arena)
		case "onSignal", "trapSignal", "trapSignals", "ignoreSignal", "resetSignal", "sendSignal", "chdir", "setEnv":
			return make_result_type("Unit", "IoError", c.arena)
		case "resetAllSignals", "clearSignals":
			return make_named_type("Unit", nil, c.arena)
		case "exit":
			return make_named_type("Nothing", nil, c.arena)
		case "cpuCount", "pid", "ppid":
			return make_named_type("Int", nil, c.arena)
		case "os", "arch", "tempDir", "envOrElse":
			return make_named_type("String", nil, c.arena)
		case "cwd", "exePath":
			return make_result_type("String", "IoError", c.arena)
		}
	case "Task#Module", "Future#Module":
		switch member {
		case "spawn", "apply":
			if len(call.TypeArgs) == 1 {
				return make_named_type("Future", call.TypeArgs, c.arena)
			}
			if len(call.Args) == 1 {
				ft := infer_concrete_expr_type(c, fs, call.Args[0], emit_diagnostics)
				if ft != nil {
					if fn_t, is_fn := ft^.(ast.StFuncType); is_fn && fn_t.ReturnType != nil {
						targs := make([]^ast.StType, 1, c.arena)
						targs[0] = fn_t.ReturnType
						return make_named_type("Future", targs, c.arena)
					}
				}
			}
			return make_named_type("Future", nil, c.arena)
		case "resolved", "successful":
			if len(call.TypeArgs) == 1 {
				return make_named_type("Future", call.TypeArgs, c.arena)
			}
			if len(call.Args) == 1 {
				vt := infer_concrete_expr_type(c, fs, call.Args[0], emit_diagnostics)
				if vt != nil {
					targs := make([]^ast.StType, 1, c.arena)
					targs[0] = vt
					return make_named_type("Future", targs, c.arena)
				}
			}
			return make_named_type("Future", nil, c.arena)
		case "all":
			if len(call.TypeArgs) == 1 {
				return make_named_type("List", call.TypeArgs, c.arena)
			}
			if len(call.Args) == 1 {
				st := infer_concrete_expr_type(c, fs, call.Args[0], emit_diagnostics)
				if st != nil {
					if snt, is_snt := st^.(ast.StNamedType); is_snt && len(snt.TypeArgs) == 1 {
						if fnt, is_fnt := snt.TypeArgs[0]^.(ast.StNamedType); is_fnt && len(fnt.TypeArgs) == 1 {
							return make_named_type("List", fnt.TypeArgs, c.arena)
						}
					}
				}
			}
			return make_named_type("List", nil, c.arena)
		case "race":
			if len(call.TypeArgs) == 1 {
				return call.TypeArgs[0]
			}
			if len(call.Args) == 1 {
				st := infer_concrete_expr_type(c, fs, call.Args[0], emit_diagnostics)
				if st != nil {
					if snt, is_snt := st^.(ast.StNamedType); is_snt && len(snt.TypeArgs) == 1 {
						if fnt, is_fnt := snt.TypeArgs[0]^.(ast.StNamedType); is_fnt && len(fnt.TypeArgs) == 1 {
							return fnt.TypeArgs[0]
						}
					}
				}
			}
			return nil
		case "firstCompleted":
			val_t: ^ast.StType = make_named_type("Any", nil, c.arena)
			if len(call.TypeArgs) == 1 {
				val_t = call.TypeArgs[0]
			} else if len(call.Args) >= 1 {
				st := infer_concrete_expr_type(c, fs, call.Args[0], emit_diagnostics)
				if st != nil {
					if snt, is_snt := st^.(ast.StNamedType); is_snt && len(snt.TypeArgs) == 1 {
						if fnt, is_fnt := snt.TypeArgs[0]^.(ast.StNamedType); is_fnt && len(fnt.TypeArgs) == 1 {
							val_t = fnt.TypeArgs[0]
						}
					}
				}
			}
			elems := make([]^ast.StType, 2, c.arena)
			elems[0] = make_named_type("Int", nil, c.arena)
			elems[1] = val_t
			tup := new(ast.StType, c.arena)
			tup^ = ast.StTupleType{ElemTypes = elems}
			oargs := make([]^ast.StType, 1, c.arena)
			oargs[0] = tup
			return make_named_type("Option", oargs, c.arena)
		case "parMap":
			if len(call.TypeArgs) == 2 {
				targs := make([]^ast.StType, 1, c.arena)
				targs[0] = call.TypeArgs[1]
				return make_named_type("List", targs, c.arena)
			}
			if len(call.Args) >= 2 {
				src_t := infer_concrete_expr_type(c, fs, call.Args[0], false)
				in_elem := infer_for_generator_elem_type(c, fs, src_t)
				pts := [1]^ast.StType{in_elem}
				if rt := infer_callable_arg_return_type(c, fs, call.Args[1], pts[:]); rt != nil {
					targs := make([]^ast.StType, 1, c.arena)
					targs[0] = rt
					return make_named_type("List", targs, c.arena)
				}
			}
			return make_named_type("List", nil, c.arena)
		case "parForeach", "sleep", "yieldNow":
			return make_named_type("Unit", nil, c.arena)
		}
	case "Channel#Module":
		switch member {
		case "apply", "new", "unbounded", "bounded", "rendezvous":
			return make_named_type("Channel", call.TypeArgs, c.arena)
		case "select":
			val_t: ^ast.StType = make_named_type("Any", nil, c.arena)
			if len(call.TypeArgs) == 1 {
				val_t = call.TypeArgs[0]
			} else if len(call.Args) >= 1 {
				st := infer_concrete_expr_type(c, fs, call.Args[0], emit_diagnostics)
				if st != nil {
					if snt, is_snt := st^.(ast.StNamedType); is_snt && len(snt.TypeArgs) == 1 {
						if cnt, is_cnt := snt.TypeArgs[0]^.(ast.StNamedType); is_cnt && len(cnt.TypeArgs) == 1 {
							val_t = cnt.TypeArgs[0]
						}
					}
				}
			}
			elems := make([]^ast.StType, 2, c.arena)
			elems[0] = make_named_type("Int", nil, c.arena)
			elems[1] = val_t
			tup := new(ast.StType, c.arena)
			tup^ = ast.StTupleType{ElemTypes = elems}
			oargs := make([]^ast.StType, 1, c.arena)
			oargs[0] = tup
			return make_named_type("Option", oargs, c.arena)
		}
	case "Mutex#Module":
		switch member {
		case "apply", "new":
			return make_named_type("Mutex", nil, c.arena)
		}
	case "AtomicInt#Module":
		switch member {
		case "apply", "new":
			return make_named_type("AtomicInt", nil, c.arena)
		}
	case "Poll#Module":
		switch member {
		case "readable", "writable":
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("Int", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("List", largs, c.arena)
			rargs[1] = make_named_type("IoError", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		}
	case "Signal#Module":
		switch member {
		case "on", "handle", "trap", "ignore", "reset", "send", "kill", "raise":
			return make_result_type("Unit", "IoError", c.arena)
		case "poll", "wait":
			return make_option_type("String", c.arena)
		case "hasPending", "isInterrupted":
			return make_named_type("Boolean", nil, c.arena)
		case "count":
			return make_named_type("Int", nil, c.arena)
		case "resetAll", "clear", "clearPending":
			return make_named_type("Unit", nil, c.arena)
		}
	case "CPtr#Module":
		switch member {
		case "null", "nullPtr", "zero", "fromAddress", "apply", "of":
			return make_named_type("CPtr", nil, c.arena)
		}
	case "Ffi#Module":
		switch member {
		case "open", "libc", "libm":
			return make_result_type("DynLib", "IoError", c.arena)
		case "nullPtr", "null", "fromAddress", "alloc", "cString":
			return make_named_type("CPtr", nil, c.arena)
		case "sizeofPtr":
			return make_named_type("Int", nil, c.arena)
		case "ext":
			return make_named_type("String", nil, c.arena)
		case "free", "memcpy":
			return make_named_type("Unit", nil, c.arena)
		case "withBuffer", "withCString":
			if len(call.TypeArgs) == 1 {
				return call.TypeArgs[0]
			}
			if len(call.Args) >= 2 {
				cptr_pt := [1]^ast.StType{make_named_type("CPtr", nil, c.arena)}
				if rt := infer_callable_arg_return_type(c, fs, call.Args[1], cptr_pt[:]); rt != nil {
					return rt
				}
			}
			return nil
		}
	}

	// Catalog fallback for all remaining stdlib module methods & values (`Math`, `Path`, `Regex`, `StringBuilder`, `Ordering`, `StdIn`, `StdOut`, `Console`, `SeekFrom`, `IoError`, `NetError`, ...)
	cat_owner := mod_tag
	if strings.has_prefix(cat_owner, "IO#") {
		cat_owner = cat_owner[3:]
	} else if hash := strings.index_byte(cat_owner, '#'); hash > 0 {
		cat_owner = cat_owner[:hash]
	}
	if minfo, ok_m := lookup_stdlib_module_member(cat_owner, member); ok_m {
		if parsed_t := parse_catalog_ret_type(minfo.ret_type, nil, c.arena); parsed_t != nil {
			return parsed_t
		}
	}
	return nil
}

make_option_type :: proc(inner_name: string, arena: mem.Allocator) -> ^ast.StType {
	targs := make([]^ast.StType, 1, arena)
	targs[0] = make_named_type(inner_name, nil, arena)
	return make_named_type("Option", targs, arena)
}

make_result_type :: proc(ok_name: string, err_name: string, arena: mem.Allocator) -> ^ast.StType {
	targs := make([]^ast.StType, 2, arena)
	targs[0] = make_named_type(ok_name, nil, arena)
	targs[1] = make_named_type(err_name, nil, arena)
	return make_named_type("Result", targs, arena)
}

infer_builtin_member_call_type :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	recv_t: ^ast.StType,
	member: string,
	call: ast.StCall,
	emit_diagnostics: bool,
) -> ^ast.StType {
	if recv_t == nil do return nil
	recv_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, recv_t)
	if recv_r == nil do return nil
	nt, is_nt := recv_r^.(ast.StNamedType)
	if !is_nt do return nil
	head := canonicalize_type_head(c, fs, nt.Name)

	if member == "iterator" || member == "view" {
		return infer_iterator_type_from_source(c, fs, recv_r)
	}
	if member == "toString" {
		return make_named_type("String", nil, c.arena)
	}
	if member == "hashCode" {
		return make_named_type("Int", nil, c.arena)
	}
	if head == "Option" {
		elem_t: ^ast.StType = nt.TypeArgs[0] if len(nt.TypeArgs) >= 1 else nil
		switch member {
		case "unwrap", "get", "unwrapOr", "getOrElse":
			if elem_t != nil {
				if ont, is_ont := elem_t^.(ast.StNamedType); !is_ont || ont.Name != "Any" || len(call.Args) == 0 {
					return elem_t
				}
			}
			if len(call.Args) == 1 {
				return infer_concrete_expr_type(c, fs, call.Args[0], false)
			}
			return elem_t
		case "isSome", "isDefined", "nonEmpty", "isNone", "isEmpty", "contains", "exists", "forall":
			return make_named_type("Boolean", nil, c.arena)
		case "filter", "filterNot":
			return recv_r
		case "orElse":
			if elem_t != nil {
				return recv_r
			}
			if len(call.Args) == 1 {
				return infer_concrete_expr_type(c, fs, call.Args[0], false)
			}
			return recv_r
		case "toList":
			return make_named_type("List", nt.TypeArgs if len(nt.TypeArgs) == 1 else nil, c.arena)
		case "toResult", "okOr":
			err_t: ^ast.StType = make_named_type("Any", nil, c.arena)
			if len(call.Args) == 1 {
				if at := infer_concrete_expr_type(c, fs, call.Args[0], false); at != nil {
					err_t = at
				}
			}
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = elem_t if elem_t != nil else make_named_type("Any", nil, c.arena)
			rargs[1] = err_t
			return make_named_type("Result", rargs, c.arena)
		case "map":
			if len(call.TypeArgs) == 1 {
				return make_named_type("Option", call.TypeArgs, c.arena)
			}
			if len(call.Args) == 1 {
				pts := [1]^ast.StType{elem_t}
				if rt := infer_callable_arg_return_type(c, fs, call.Args[0], pts[:]); rt != nil {
					oargs := make([]^ast.StType, 1, c.arena)
					oargs[0] = rt
					return make_named_type("Option", oargs, c.arena)
				}
			}
			return make_named_type("Option", nil, c.arena)
		case "flatMap", "andThen":
			if len(call.TypeArgs) == 1 {
				return make_named_type("Option", call.TypeArgs, c.arena)
			}
			if len(call.Args) == 1 {
				pts := [1]^ast.StType{elem_t}
				if rt := infer_callable_arg_return_type(c, fs, call.Args[0], pts[:]); rt != nil {
					rt_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, rt)
					if rt_r != nil {
						if rnt, is_rnt := rt_r^.(ast.StNamedType); is_rnt && canonicalize_type_head(c, fs, rnt.Name) == "Option" {
							return rt_r
						}
					}
				}
			}
			return make_named_type("Option", nil, c.arena)
		case "zip":
			if len(call.Args) == 1 && elem_t != nil {
				if ot := infer_concrete_expr_type(c, fs, call.Args[0], false); ot != nil {
					if other_elem := infer_for_generator_elem_type(c, fs, ot); other_elem != nil {
						elems := make([]^ast.StType, 2, c.arena)
						elems[0] = elem_t
						elems[1] = other_elem
						tup := new(ast.StType, c.arena)
						tup^ = ast.StTupleType{ElemTypes = elems}
						oargs := make([]^ast.StType, 1, c.arena)
						oargs[0] = tup
						return make_named_type("Option", oargs, c.arena)
					}
				}
			}
			return make_named_type("Option", nil, c.arena)
		case "foreach":
			return make_named_type("Unit", nil, c.arena)
		}
	}
	if head == "Result" {
		ok_t: ^ast.StType = nt.TypeArgs[0] if len(nt.TypeArgs) >= 1 else nil
		err_t: ^ast.StType = nt.TypeArgs[1] if len(nt.TypeArgs) >= 2 else nil
		switch member {
		case "unwrap", "get", "unwrapOr", "getOrElse":
			if ok_t != nil {
				if ont, is_ont := ok_t^.(ast.StNamedType); !is_ont || ont.Name != "Any" || len(call.Args) == 0 {
					return ok_t
				}
			}
			if len(call.Args) == 1 {
				return infer_concrete_expr_type(c, fs, call.Args[0], false)
			}
			return ok_t
		case "unwrapErr":
			return err_t
		case "isOk", "isErr", "contains", "exists", "forall":
			return make_named_type("Boolean", nil, c.arena)
		case "toOption", "ok":
			if ok_t != nil {
				oargs := make([]^ast.StType, 1, c.arena)
				oargs[0] = ok_t
				return make_named_type("Option", oargs, c.arena)
			}
			return make_named_type("Option", nil, c.arena)
		case "err":
			if err_t != nil {
				oargs := make([]^ast.StType, 1, c.arena)
				oargs[0] = err_t
				return make_named_type("Option", oargs, c.arena)
			}
			return make_named_type("Option", nil, c.arena)
		case "toList":
			if ok_t != nil {
				largs := make([]^ast.StType, 1, c.arena)
				largs[0] = ok_t
				return make_named_type("List", largs, c.arena)
			}
			return make_named_type("List", nil, c.arena)
		case "orElse":
			if len(call.Args) == 1 {
				if alt_t := infer_concrete_expr_type(c, fs, call.Args[0], false); alt_t != nil {
					if merged := merge_branch_types(c, fs, recv_r, alt_t); merged != nil {
						return merged
					}
					return alt_t
				}
			}
			return recv_r
		case "map":
			out_err := err_t if err_t != nil else make_named_type("Any", nil, c.arena)
			if len(call.TypeArgs) == 1 {
				rargs := make([]^ast.StType, 2, c.arena)
				rargs[0] = call.TypeArgs[0]
				rargs[1] = out_err
				return make_named_type("Result", rargs, c.arena)
			}
			if len(call.Args) == 1 {
				pts := [1]^ast.StType{ok_t}
				if rt := infer_callable_arg_return_type(c, fs, call.Args[0], pts[:]); rt != nil {
					rargs := make([]^ast.StType, 2, c.arena)
					rargs[0] = rt
					rargs[1] = out_err
					return make_named_type("Result", rargs, c.arena)
				}
			}
			return make_named_type("Result", nil, c.arena)
		case "mapErr":
			out_ok := ok_t if ok_t != nil else make_named_type("Any", nil, c.arena)
			if len(call.TypeArgs) == 1 {
				rargs := make([]^ast.StType, 2, c.arena)
				rargs[0] = out_ok
				rargs[1] = call.TypeArgs[0]
				return make_named_type("Result", rargs, c.arena)
			}
			if len(call.Args) == 1 {
				pts := [1]^ast.StType{err_t}
				if rt := infer_callable_arg_return_type(c, fs, call.Args[0], pts[:]); rt != nil {
					rargs := make([]^ast.StType, 2, c.arena)
					rargs[0] = out_ok
					rargs[1] = rt
					return make_named_type("Result", rargs, c.arena)
				}
			}
			return make_named_type("Result", nil, c.arena)
		case "flatMap", "andThen":
			if len(call.Args) == 1 {
				pts := [1]^ast.StType{ok_t}
				if rt := infer_callable_arg_return_type(c, fs, call.Args[0], pts[:]); rt != nil {
					rt_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, rt)
					if rt_r != nil {
						if rnt, is_rnt := rt_r^.(ast.StNamedType); is_rnt && canonicalize_type_head(c, fs, rnt.Name) == "Result" {
							if len(rnt.TypeArgs) == 2 && err_t != nil {
								if en_nt, is_en := rnt.TypeArgs[1]^.(ast.StNamedType); is_en && en_nt.Name == "Any" {
									rargs := make([]^ast.StType, 2, c.arena)
									rargs[0] = rnt.TypeArgs[0]
									rargs[1] = err_t
									return make_named_type("Result", rargs, c.arena)
								}
							}
							return rt_r
						}
					}
				}
			}
			return make_named_type("Result", nil, c.arena)
		case "foreach":
			return make_named_type("Unit", nil, c.arena)
		}
	}
	if head == "List" || head == "Array" || head == "Seq" || head == "ArrayBuffer" || head == "Deque" || head == "PriorityQueue" || head == "Range" {
		elem_t: ^ast.StType = nil
		if head == "Range" {
			elem_t = make_named_type("Int", nil, c.arena)
		} else if len(nt.TypeArgs) >= 1 {
			elem_t = nt.TypeArgs[0]
		}
		seq_out_head := "List" if (head == "Range" || head == "Seq" || head == "PriorityQueue") else head
		elem_targs: []^ast.StType = nil
		if elem_t != nil {
			elem_targs = make([]^ast.StType, 1, c.arena)
			elem_targs[0] = elem_t
		}
		switch member {
		case "length", "size", "count", "indexOf", "lastIndexOf":
			return make_named_type("Int", nil, c.arena)
		case "isEmpty", "nonEmpty", "contains", "exists", "forall", "startsWith", "endsWith":
			return make_named_type("Boolean", nil, c.arena)
		case "pop":
			if head == "ArrayBuffer" {
				return make_named_type("Option", elem_targs, c.arena)
			}
			return elem_t
		case "head", "last", "apply", "min", "max", "sum", "reduce",
		     "popFront", "popBack", "removeFirst", "removeLast", "removeAt", "dequeue", "peek", "peekFront", "peekBack":
			return elem_t
		case "headOption", "headOpt", "lastOption", "lastOpt", "find", "minOpt", "maxOpt", "reduceOpt",
		     "popOpt", "popFrontOpt", "popBackOpt", "peekOpt", "peekFrontOpt", "peekBackOpt", "dequeueOpt":
			return make_named_type("Option", elem_targs, c.arena)
		case "get":
			if head == "ArrayBuffer" || head == "Array" || head == "List" || head == "Deque" {
				return elem_t
			}
			return make_named_type("Option", elem_targs, c.arena)
		case "getOpt":
			return make_named_type("Option", elem_targs, c.arena)
		case "tail", "init", "take", "drop", "takeRight", "dropRight", "takeWhile", "dropWhile",
		     "slice", "filter", "filterNot", "withFilter", "reverse", "sorted", "sortBy", "sortWith",
		     "distinct", "concat", "updated":
			return make_named_type(seq_out_head, elem_targs, c.arena)
		case "map":
			if len(call.TypeArgs) == 1 {
				return make_named_type(seq_out_head, call.TypeArgs, c.arena)
			}
			if len(call.Args) == 1 {
				pts := [1]^ast.StType{elem_t}
				if rt := infer_callable_arg_return_type(c, fs, call.Args[0], pts[:]); rt != nil {
					targs := make([]^ast.StType, 1, c.arena)
					targs[0] = rt
					return make_named_type(seq_out_head, targs, c.arena)
				}
			}
			return make_named_type(seq_out_head, nil, c.arena)
		case "flatMap":
			if len(call.TypeArgs) == 1 {
				return make_named_type(seq_out_head, call.TypeArgs, c.arena)
			}
			if len(call.Args) == 1 {
				pts := [1]^ast.StType{elem_t}
				if rt := infer_callable_arg_return_type(c, fs, call.Args[0], pts[:]); rt != nil {
					if inner_elem := infer_for_generator_elem_type(c, fs, rt); inner_elem != nil {
						targs := make([]^ast.StType, 1, c.arena)
						targs[0] = inner_elem
						return make_named_type(seq_out_head, targs, c.arena)
					}
				}
			}
			return make_named_type(seq_out_head, nil, c.arena)
		case "flatten":
			if inner_elem := infer_for_generator_elem_type(c, fs, elem_t); inner_elem != nil {
				targs := make([]^ast.StType, 1, c.arena)
				targs[0] = inner_elem
				return make_named_type(seq_out_head, targs, c.arena)
			}
			return make_named_type(seq_out_head, nil, c.arena)
		case "zip":
			if len(call.Args) == 1 && elem_t != nil {
				if ot := infer_concrete_expr_type(c, fs, call.Args[0], false); ot != nil {
					if other_elem := infer_for_generator_elem_type(c, fs, ot); other_elem != nil {
						elems := make([]^ast.StType, 2, c.arena)
						elems[0] = elem_t
						elems[1] = other_elem
						tup := new(ast.StType, c.arena)
						tup^ = ast.StTupleType{ElemTypes = elems}
						targs := make([]^ast.StType, 1, c.arena)
						targs[0] = tup
						return make_named_type(seq_out_head, targs, c.arena)
					}
				}
			}
			return make_named_type(seq_out_head, nil, c.arena)
		case "zipWithIndex":
			if elem_t != nil {
				elems := make([]^ast.StType, 2, c.arena)
				elems[0] = elem_t
				elems[1] = make_named_type("Int", nil, c.arena)
				tup := new(ast.StType, c.arena)
				tup^ = ast.StTupleType{ElemTypes = elems}
				targs := make([]^ast.StType, 1, c.arena)
				targs[0] = tup
				return make_named_type(seq_out_head, targs, c.arena)
			}
			return make_named_type(seq_out_head, nil, c.arena)
		case "partition", "span", "splitAt":
			part_t := make_named_type(seq_out_head, elem_targs, c.arena)
			elems := make([]^ast.StType, 2, c.arena)
			elems[0] = part_t
			elems[1] = part_t
			tup := new(ast.StType, c.arena)
			tup^ = ast.StTupleType{ElemTypes = elems}
			return tup
		case "groupBy":
			val_list_t := make_named_type("List", elem_targs, c.arena)
			key_t: ^ast.StType = make_named_type("Any", nil, c.arena)
			if len(call.TypeArgs) == 1 {
				key_t = call.TypeArgs[0]
			} else if len(call.Args) == 1 {
				pts := [1]^ast.StType{elem_t}
				if rt := infer_callable_arg_return_type(c, fs, call.Args[0], pts[:]); rt != nil {
					key_t = rt
				}
			}
			margs := make([]^ast.StType, 2, c.arena)
			margs[0] = key_t
			margs[1] = val_list_t
			return make_named_type("Map", margs, c.arena)
		case "foldLeft", "fold", "foldRight":
			if len(call.TypeArgs) == 1 {
				return call.TypeArgs[0]
			}
			if len(call.Args) >= 1 {
				return infer_concrete_expr_type(c, fs, call.Args[0], false)
			}
		case "mkString":
			return make_named_type("String", nil, c.arena)
		case "toList":
			return make_named_type("List", elem_targs, c.arena)
		case "toArray":
			return make_named_type("Array", elem_targs, c.arena)
		case "toArrayBuffer":
			return make_named_type("ArrayBuffer", elem_targs, c.arena)
		case "toSet":
			return make_named_type("Set", elem_targs, c.arena)
		case "toMutableSet":
			return make_named_type("MutableSet", elem_targs, c.arena)
		case "toMap":
			if elem_t != nil {
				et_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, elem_t)
				if et_r != nil {
					if tt, is_tt := et_r^.(ast.StTupleType); is_tt && len(tt.ElemTypes) == 2 {
						return make_named_type("Map", tt.ElemTypes, c.arena)
					}
				}
			}
			return make_named_type("Map", nil, c.arena)
		case "foreach", "clear", "insert", "update":
			return make_named_type("Unit", nil, c.arena)
		case "push", "pushFront", "pushBack", "addFirst", "addLast", "rotate":
			if head == "Deque" {
				return recv_r
			}
			if head == "PriorityQueue" && member == "push" {
				return recv_r
			}
			return make_named_type("Unit", nil, c.arena)
		case "enqueue", "add", "offer", "pushAll", "addAll":
			if head == "PriorityQueue" {
				return recv_r
			}
			return make_named_type("Unit", nil, c.arena)
		case "append", "prepend":
			if head == "Deque" {
				return recv_r
			}
			if head == "ArrayBuffer" {
				return make_named_type("Unit", nil, c.arena)
			}
			return make_named_type(seq_out_head, elem_targs, c.arena)
		}
	}
	if head == "Map" || head == "MutableMap" {
		key_t: ^ast.StType = nt.TypeArgs[0] if len(nt.TypeArgs) >= 1 else nil
		val_t: ^ast.StType = nt.TypeArgs[1] if len(nt.TypeArgs) >= 2 else nil
		switch member {
		case "size", "length":
			return make_named_type("Int", nil, c.arena)
		case "isEmpty", "nonEmpty", "contains", "containsKey":
			return make_named_type("Boolean", nil, c.arena)
		case "get":
			if val_t != nil {
				oargs := make([]^ast.StType, 1, c.arena)
				oargs[0] = val_t
				return make_named_type("Option", oargs, c.arena)
			}
			return make_named_type("Option", nil, c.arena)
		case "apply", "getOrElse", "getOrUpdate":
			if val_t != nil do return val_t
			if member == "getOrElse" && len(call.Args) >= 2 {
				return infer_concrete_expr_type(c, fs, call.Args[1], false)
			}
			return nil
		case "keys":
			if len(call.Args) > 0 do return nil
			if key_t != nil {
				largs := make([]^ast.StType, 1, c.arena)
				largs[0] = key_t
				return make_named_type("List", largs, c.arena)
			}
			return make_named_type("List", nil, c.arena)
		case "values":
			if len(call.Args) > 0 do return nil
			if val_t != nil {
				largs := make([]^ast.StType, 1, c.arena)
				largs[0] = val_t
				return make_named_type("List", largs, c.arena)
			}
			return make_named_type("List", nil, c.arena)
		case "entries", "toList":
			if len(call.Args) > 0 do return nil
			if key_t != nil && val_t != nil {
				elems := make([]^ast.StType, 2, c.arena)
				elems[0] = key_t
				elems[1] = val_t
				tup := new(ast.StType, c.arena)
				tup^ = ast.StTupleType{ElemTypes = elems}
				largs := make([]^ast.StType, 1, c.arena)
				largs[0] = tup
				return make_named_type("List", largs, c.arena)
			}
			return make_named_type("List", nil, c.arena)
		case "updated", "removed":
			return recv_r
		case "remove":
			if head == "MutableMap" {
				if val_t != nil {
					oargs := make([]^ast.StType, 1, c.arena)
					oargs[0] = val_t
					return make_named_type("Option", oargs, c.arena)
				}
				return make_named_type("Option", nil, c.arena)
			}
			return recv_r
		case "toMap":
			return make_named_type("Map", nt.TypeArgs if len(nt.TypeArgs) == 2 else nil, c.arena)
		case "put", "update", "clear", "foreach":
			return make_named_type("Unit", nil, c.arena)
		}
	}
	if head == "Set" || head == "MutableSet" {
		elem_t: ^ast.StType = nt.TypeArgs[0] if len(nt.TypeArgs) >= 1 else nil
		elem_targs: []^ast.StType = nt.TypeArgs if len(nt.TypeArgs) == 1 else nil
		switch member {
		case "size", "length":
			return make_named_type("Int", nil, c.arena)
		case "isEmpty", "nonEmpty", "contains", "apply", "subsetOf", "exists", "forall":
			return make_named_type("Boolean", nil, c.arena)
		case "add", "remove", "union", "intersect", "diff", "filter", "filterNot":
			return recv_r
		case "map":
			if len(call.TypeArgs) == 1 {
				return make_named_type(head, call.TypeArgs, c.arena)
			}
			if len(call.Args) == 1 {
				pts := [1]^ast.StType{elem_t}
				if rt := infer_callable_arg_return_type(c, fs, call.Args[0], pts[:]); rt != nil {
					targs := make([]^ast.StType, 1, c.arena)
					targs[0] = rt
					return make_named_type(head, targs, c.arena)
				}
			}
			return make_named_type(head, nil, c.arena)
		case "toList":
			return make_named_type("List", elem_targs, c.arena)
		case "toSet":
			return make_named_type("Set", elem_targs, c.arena)
		case "clear", "foreach":
			return make_named_type("Unit", nil, c.arena)
		}
	}
	if head == "File" {
		switch member {
		case "lines", "linesIterator":
			targs := make([]^ast.StType, 1, c.arena)
			targs[0] = make_named_type("String", nil, c.arena)
			return make_named_type("Iterator", targs, c.arena)
		case "read", "readBytes", "readAll", "readAvailable":
			return make_result_type("Bytes", "IoError", c.arena)
		case "readString", "readText", "readAvailableString":
			return make_result_type("String", "IoError", c.arena)
		case "readLines":
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("String", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("List", largs, c.arena)
			rargs[1] = make_named_type("IoError", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "readLine", "readLineOpt":
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_option_type("String", c.arena)
			rargs[1] = make_named_type("IoError", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "hasData":
			return make_result_type("Boolean", "IoError", c.arena)
		case "isClosed", "isOpen", "isEof":
			return make_named_type("Boolean", nil, c.arena)
		case "write", "writeString", "writeText", "writeBytes", "writeLine", "println", "printf", "seek", "tell", "size":
			return make_result_type("Int", "IoError", c.arena)
		case "flush", "sync", "truncate", "close":
			return make_result_type("Unit", "IoError", c.arena)
		case "path", "name", "mode":
			return make_named_type("String", nil, c.arena)
		}
	}
	if head == "ProcessResult" {
		switch member {
		case "exitCode":
			return make_named_type("Int", nil, c.arena)
		case "stdout", "stderr":
			return make_named_type("String", nil, c.arena)
		case "stdoutBytes", "stderrBytes":
			return make_named_type("Bytes", nil, c.arena)
		case "success":
			return make_named_type("Boolean", nil, c.arena)
		}
	}
	if head == "ChildProcess" {
		switch member {
		case "pid":
			return make_named_type("Int", nil, c.arena)
		case "stdin", "stdout", "stderr":
			return make_named_type("File", nil, c.arena)
		case "hasExited":
			return make_named_type("Boolean", nil, c.arena)
		case "wait":
			return make_result_type("Int", "IoError", c.arena)
		case "tryWait":
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_option_type("Int", c.arena)
			rargs[1] = make_named_type("IoError", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "kill", "terminate", "sendSignal", "signal":
			return make_result_type("Unit", "IoError", c.arena)
		case "communicate":
			return make_result_type("ProcessResult", "IoError", c.arena)
		case "poll":
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("String", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("List", largs, c.arena)
			rargs[1] = make_named_type("IoError", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		}
	}
	if head == "Future" {
		elem_t: ^ast.StType = nt.TypeArgs[0] if len(nt.TypeArgs) == 1 else nil
		switch member {
		case "await", "get", "join":
			return elem_t
		case "awaitResult":
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = elem_t if elem_t != nil else make_named_type("Any", nil, c.arena)
			rargs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "awaitTimeout", "poll":
			if elem_t != nil {
				oargs := make([]^ast.StType, 1, c.arena)
				oargs[0] = elem_t
				return make_named_type("Option", oargs, c.arena)
			}
			return make_named_type("Option", nil, c.arena)
		case "isDone", "isCompleted", "isFailed":
			return make_named_type("Boolean", nil, c.arena)
		}
	}
	if head == "Channel" {
		elem_t: ^ast.StType = nt.TypeArgs[0] if len(nt.TypeArgs) == 1 else nil
		switch member {
		case "send":
			return make_result_type("Unit", "String", c.arena)
		case "trySend", "sendTimeout", "isClosed", "isEmpty", "nonEmpty":
			return make_named_type("Boolean", nil, c.arena)
		case "recv", "receive", "tryRecv", "tryReceive", "recvTimeout":
			if elem_t != nil {
				oargs := make([]^ast.StType, 1, c.arena)
				oargs[0] = elem_t
				return make_named_type("Option", oargs, c.arena)
			}
			return make_named_type("Option", nil, c.arena)
		case "drain":
			return make_named_type("List", nt.TypeArgs, c.arena)
		case "close":
			return make_named_type("Unit", nil, c.arena)
		case "size", "length", "capacity":
			return make_named_type("Int", nil, c.arena)
		}
	}
	if head == "Mutex" {
		switch member {
		case "lock", "unlock":
			return make_named_type("Unit", nil, c.arena)
		case "tryLock":
			return make_named_type("Boolean", nil, c.arena)
		case "withLock":
			if len(call.TypeArgs) == 1 {
				return call.TypeArgs[0]
			}
			if len(call.Args) == 1 {
				if rt := infer_callable_arg_return_type(c, fs, call.Args[0], nil); rt != nil {
					return rt
				}
			}
			return nil
		}
	}
	if head == "AtomicInt" {
		switch member {
		case "get", "value", "getAndSet", "addAndGet", "getAndAdd", "incrementAndGet", "decrementAndGet", "getAndIncrement", "getAndDecrement":
			return make_named_type("Int", nil, c.arena)
		case "set":
			return make_named_type("Unit", nil, c.arena)
		case "compareAndSwap":
			return make_named_type("Boolean", nil, c.arena)
		}
	}
	if head == "DynLib" {
		switch member {
		case "path":
			return make_named_type("String", nil, c.arena)
		case "isClosed":
			return make_named_type("Boolean", nil, c.arena)
		case "close":
			return make_named_type("Unit", nil, c.arena)
		case "symbol":
			return make_result_type("CPtr", "IoError", c.arena)
		case "bind":
			return make_result_type("FfiFn", "String", c.arena)
		case "call":
			return make_result_type("Any", "String", c.arena)
		}
	}
	if head == "FfiFn" {
		switch member {
		case "name", "returnType":
			return make_named_type("String", nil, c.arena)
		case "arity":
			return make_named_type("Int", nil, c.arena)
		case "address":
			return make_named_type("CPtr", nil, c.arena)
		case "call", "apply", "callList":
			return make_result_type("Any", "String", c.arena)
		}
	}
	if head == "CPtr" {
		switch member {
		case "address", "readI8", "readU8", "readI16", "readU16", "readI32", "readU32":
			return make_named_type("Int", nil, c.arena)
		case "readI64":
			return make_named_type("Long", nil, c.arena)
		case "readU64":
			return make_named_type("ULong", nil, c.arena)
		case "readF32", "readF64":
			return make_named_type("Double", nil, c.arena)
		case "isNull", "nonNull":
			return make_named_type("Boolean", nil, c.arena)
		case "offset", "readPtr":
			return make_named_type("CPtr", nil, c.arena)
		case "readCString":
			return make_named_type("String", nil, c.arena)
		case "readBytes":
			return make_named_type("Bytes", nil, c.arena)
		case "writeI8", "writeU8", "writeI16", "writeU16", "writeI32", "writeU32",
		     "writeI64", "writeU64", "writeF32", "writeF64", "writePtr", "writeBytes", "writeCString":
			return make_named_type("Unit", nil, c.arena)
		}
	}
	if head == "String" {
		switch member {
		case "linesIter":
			targs := make([]^ast.StType, 1, c.arena)
			targs[0] = make_named_type("String", nil, c.arena)
			return make_named_type("Iterator", targs, c.arena)
		case "charsIter":
			targs := make([]^ast.StType, 1, c.arena)
			targs[0] = make_named_type("Char", nil, c.arena)
			return make_named_type("Iterator", targs, c.arena)
		case "trim", "toUpperCase", "toLowerCase", "toUpper", "toLower", "substring", "slice", "replace", "replaceAll", "repeat", "reverse", "padLeft", "padRight":
			return recv_r
		case "toIntOpt":
			targs := make([]^ast.StType, 1, c.arena)
			targs[0] = make_named_type("Int", nil, c.arena)
			return make_named_type("Option", targs, c.arena)
		case "toDoubleOpt":
			targs := make([]^ast.StType, 1, c.arena)
			targs[0] = make_named_type("Double", nil, c.arena)
			return make_named_type("Option", targs, c.arena)
		case "toULongOpt":
			return make_option_type("ULong", c.arena)
		case "toULong":
			return make_named_type("ULong", nil, c.arena)
		}
	}
	if head == "Int" || head == "Long" || head == "Short" || head == "Byte" || head == "UInt" || head == "ULong" || head == "Double" || head == "Float" {
		if member == "abs" || member == "sign" || member == "signum" {
			return recv_r
		}
	}
	if head == "Int" || head == "Long" || head == "Byte" || head == "UInt" || head == "ULong" {
		switch member {
		case "toULong":
			return make_named_type("ULong", nil, c.arena)
		case "toUnsignedString", "toHexString", "toBinaryString":
			return make_named_type("String", nil, c.arena)
		}
	}
	if head == "Bytes" {
		switch member {
		case "readF32LE", "readF32BE", "readF64LE", "readF64BE":
			return make_named_type("Double", nil, c.arena)
		case "readU64LE", "readU64BE":
			return make_named_type("ULong", nil, c.arena)
		case "readU8", "readI8", "readU16LE", "readU16BE", "readI16LE", "readI16BE", "readU32LE", "readU32BE", "readI32LE", "readI32BE", "readI64LE", "readI64BE", "length", "size":
			return make_named_type("Int", nil, c.arena)
		case "toBase64", "toBase64Url", "toHex", "toUtf8":
			return make_named_type("String", nil, c.arena)
		case "slice", "concat", "clone":
			return make_named_type("Bytes", nil, c.arena)
		}
	}
	if head == "Duration" {
		switch member {
		case "nanos", "toNanos", "toMicros", "toMillis", "toSeconds", "toMinutes", "toHours", "toDays", "compareTo":
			return make_named_type("Int", nil, c.arena)
		case "toSecondsDouble":
			return make_named_type("Double", nil, c.arena)
		case "isZero", "isNegative", "isPositive":
			return make_named_type("Boolean", nil, c.arena)
		case "toIso8601", "formatHuman", "toString":
			return make_named_type("String", nil, c.arena)
		case "abs", "negated", "plus", "minus", "plusNanos", "plusMicros", "plusMillis", "plusSeconds", "plusMinutes", "plusHours", "plusDays",
		     "minusNanos", "minusMicros", "minusMillis", "minusSeconds", "minusMinutes", "minusHours", "minusDays", "multipliedBy":
			return make_named_type("Duration", nil, c.arena)
		case "dividedBy":
			if len(call.Args) == 1 {
				at := infer_concrete_expr_type(c, fs, call.Args[0], false)
				if at != nil {
					if ant, ok_a := at^.(ast.StNamedType); ok_a && canonicalize_type_head(c, fs, ant.Name) == "Duration" {
						return make_named_type("Double", nil, c.arena)
					}
				}
			}
			return make_named_type("Duration", nil, c.arena)
		}
	}
	if head == "DateTime" {
		switch member {
		case "year", "month", "day", "hour", "minute", "second", "millis", "offsetMinutes", "unixMillis", "unixSeconds", "weekday", "dayOfWeek", "isoDayOfWeek", "dayOfYear", "compareTo":
			return make_named_type("Int", nil, c.arena)
		case "isLeapYear", "isBefore", "isAfter":
			return make_named_type("Boolean", nil, c.arena)
		case "toIso8601", "toRfc2822", "format", "toString":
			return make_named_type("String", nil, c.arena)
		case "diff", "until":
			return make_named_type("Duration", nil, c.arena)
		case "minus":
			if len(call.Args) == 1 {
				at := infer_concrete_expr_type(c, fs, call.Args[0], false)
				if at != nil {
					if ant, ok_a := at^.(ast.StNamedType); ok_a && canonicalize_type_head(c, fs, ant.Name) == "DateTime" {
						return make_named_type("Duration", nil, c.arena)
					}
				}
			}
			return make_named_type("DateTime", nil, c.arena)
		case "toUtc", "plus", "plusMillis", "addMillis", "minusMillis", "plusSeconds", "addSeconds", "minusSeconds",
		     "plusMinutes", "addMinutes", "minusMinutes", "plusHours", "addHours", "minusHours",
		     "plusDays", "addDays", "minusDays", "plusWeeks", "addWeeks", "minusWeeks",
		     "plusMonths", "addMonths", "minusMonths", "plusYears", "addYears", "minusYears",
		     "withYear", "withMonth", "withDay", "withHour", "withMinute", "withSecond", "withMillis", "withOffsetMinutes":
			return make_named_type("DateTime", nil, c.arena)
		}
	}
	if head == "ParsedUrl" {
		switch member {
		case "scheme", "host", "path", "query", "fragment", "userInfo", "origin":
			return make_named_type("String", nil, c.arena)
		case "port":
			return make_option_type("Int", c.arena)
		case "effectivePort":
			return make_named_type("Int", nil, c.arena)
		case "queryParams":
			if len(call.Args) > 0 do return nil
			margs := make([]^ast.StType, 2, c.arena)
			margs[0] = make_named_type("String", nil, c.arena)
			margs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Map", margs, c.arena)
		}
	}
	if head == "Json" {
		switch member {
		case "isNull", "isBool", "isNumber", "isString", "isArray", "isObject", "containsKey":
			return make_named_type("Boolean", nil, c.arena)
		case "kind", "stringify", "pretty", "toString":
			return make_named_type("String", nil, c.arena)
		case "size", "length":
			return make_named_type("Int", nil, c.arena)
		case "asBool", "getBool":
			return make_option_type("Boolean", c.arena)
		case "asInt", "asLong", "getInt":
			return make_option_type("Int", c.arena)
		case "asDouble", "getDouble":
			return make_option_type("Double", c.arena)
		case "asString", "getString":
			return make_option_type("String", c.arena)
		case "asList", "asArray":
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("Json", nil, c.arena)
			oargs := make([]^ast.StType, 1, c.arena)
			oargs[0] = make_named_type("List", largs, c.arena)
			return make_named_type("Option", oargs, c.arena)
		case "asMap", "asObject":
			margs := make([]^ast.StType, 2, c.arena)
			margs[0] = make_named_type("String", nil, c.arena)
			margs[1] = make_named_type("Json", nil, c.arena)
			oargs := make([]^ast.StType, 1, c.arena)
			oargs[0] = make_named_type("Map", margs, c.arena)
			return make_named_type("Option", oargs, c.arena)
		case "get", "at":
			return make_option_type("Json", c.arena)
		case "apply", "getOrElse":
			return make_named_type("Json", nil, c.arena)
		case "keys":
			if len(call.Args) > 0 do return nil
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("String", nil, c.arena)
			return make_named_type("List", largs, c.arena)
		case "values":
			if len(call.Args) > 0 do return nil
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("Json", nil, c.arena)
			return make_named_type("List", largs, c.arena)
		}
	}
	if head == "CliSpec" {
		switch member {
		case "version", "description", "alias", "aliases", "flag", "option", "requiredOption", "intOption", "doubleOption", "multiOption", "positional", "restPositionals", "subcommand":
			return make_named_type("CliSpec", nil, c.arena)
		case "parse", "parseSys":
			return make_result_type("ParsedArgs", "String", c.arena)
		case "helpText", "formatHelp", "name":
			return make_named_type("String", nil, c.arena)
		}
	}
	if head == "ParsedArgs" {
		switch member {
		case "hasFlag", "flag", "helpRequested", "versionRequested":
			return make_named_type("Boolean", nil, c.arena)
		case "get", "positional", "subcommand":
			return make_option_type("String", c.arena)
		case "subArgs":
			return make_option_type("ParsedArgs", c.arena)
		case "getOrElse", "helpText":
			return make_named_type("String", nil, c.arena)
		case "getAll":
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("String", nil, c.arena)
			return make_named_type("List", largs, c.arena)
		case "positionals":
			if len(call.Args) > 0 do return nil
			largs := make([]^ast.StType, 1, c.arena)
			largs[0] = make_named_type("String", nil, c.arena)
			return make_named_type("List", largs, c.arena)
		case "getInt":
			oargs := make([]^ast.StType, 1, c.arena)
			oargs[0] = make_named_type("Int", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("Option", oargs, c.arena)
			rargs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "getIntOrElse":
			return make_result_type("Int", "String", c.arena)
		case "getDouble":
			oargs := make([]^ast.StType, 1, c.arena)
			oargs[0] = make_named_type("Double", nil, c.arena)
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_named_type("Option", oargs, c.arena)
			rargs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "getDoubleOrElse":
			return make_result_type("Double", "String", c.arena)
		}
	}
	if head == "HttpResponse" {
		switch member {
		case "status":
			return make_named_type("Int", nil, c.arena)
		case "statusText", "url", "body":
			return make_named_type("String", nil, c.arena)
		case "bodyBytes":
			return make_named_type("Bytes", nil, c.arena)
		case "isOk", "ok", "isRedirect", "isClientError", "isServerError":
			return make_named_type("Boolean", nil, c.arena)
		case "headers":
			if len(call.Args) > 0 do return nil
			margs := make([]^ast.StType, 2, c.arena)
			margs[0] = make_named_type("String", nil, c.arena)
			margs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Map", margs, c.arena)
		case "header":
			return make_option_type("String", c.arena)
		case "json":
			return make_result_type("Json", "String", c.arena)
		case "withHeader", "withHeaders", "withStatus", "withContentType":
			return make_named_type("HttpResponse", nil, c.arena)
		}
	}
	if head == "HttpRequest" {
		switch member {
		case "method", "path", "query", "target", "version", "body", "remoteAddr":
			return make_named_type("String", nil, c.arena)
		case "bodyBytes":
			return make_named_type("Bytes", nil, c.arena)
		case "headers", "queryParams":
			if len(call.Args) > 0 do return nil
			margs := make([]^ast.StType, 2, c.arena)
			margs[0] = make_named_type("String", nil, c.arena)
			margs[1] = make_named_type("String", nil, c.arena)
			return make_named_type("Map", margs, c.arena)
		case "header", "queryParam":
			return make_option_type("String", c.arena)
		case "json":
			return make_result_type("Json", "String", c.arena)
		}
	}
	if head == "HttpServer" {
		switch member {
		case "addr", "host", "url":
			return make_named_type("String", nil, c.arena)
		case "port", "requestCount":
			return make_named_type("Int", nil, c.arena)
		case "isRunning", "isClosed":
			return make_named_type("Boolean", nil, c.arena)
		case "close", "stop":
			return make_named_type("Unit", nil, c.arena)
		}
	}
	if head == "UnixListener" {
		switch member {
		case "accept":
			return make_result_type("UnixStream", "NetError", c.arena)
		case "close", "setTimeoutMs":
			return make_result_type("Unit", "NetError", c.arena)
		case "path", "localAddr":
			return make_named_type("String", nil, c.arena)
		case "isClosed":
			return make_named_type("Boolean", nil, c.arena)
		}
	}
	if head == "UnixStream" {
		switch member {
		case "read", "readExact", "readAll":
			return make_result_type("Bytes", "NetError", c.arena)
		case "readString":
			return make_result_type("String", "NetError", c.arena)
		case "readLine":
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_option_type("String", c.arena)
			rargs[1] = make_named_type("NetError", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "write":
			return make_result_type("Int", "NetError", c.arena)
		case "writeLine", "shutdownWrite", "close", "setTimeoutMs":
			return make_result_type("Unit", "NetError", c.arena)
		case "path", "localAddr", "peerAddr", "remoteAddr":
			return make_named_type("String", nil, c.arena)
		case "isClosed":
			return make_named_type("Boolean", nil, c.arena)
		}
	}
	if head == "TarEntry" || head == "ZipEntry" {
		switch member {
		case "path", "text":
			return make_named_type("String", nil, c.arena)
		case "data":
			return make_named_type("Bytes", nil, c.arena)
		case "size", "mode", "mtime", "compressedSize", "crc32":
			return make_named_type("Int", nil, c.arena)
		case "isDir", "isFile":
			return make_named_type("Boolean", nil, c.arena)
		}
	}
	if head == "TcpListener" {
		switch member {
		case "accept":
			return make_result_type("TcpStream", "NetError", c.arena)
		case "close", "setTimeoutMs":
			return make_result_type("Unit", "NetError", c.arena)
		case "localAddr", "localHost":
			return make_named_type("String", nil, c.arena)
		case "localPort":
			return make_named_type("Int", nil, c.arena)
		case "isClosed":
			return make_named_type("Boolean", nil, c.arena)
		}
	}
	if head == "TcpStream" {
		switch member {
		case "read", "readExact", "readAll":
			return make_result_type("Bytes", "NetError", c.arena)
		case "readString":
			return make_result_type("String", "NetError", c.arena)
		case "readLine":
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = make_option_type("String", c.arena)
			rargs[1] = make_named_type("NetError", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "write":
			return make_result_type("Int", "NetError", c.arena)
		case "writeLine", "shutdownWrite", "close", "setTimeoutMs", "setNoDelay":
			return make_result_type("Unit", "NetError", c.arena)
		case "localAddr", "localHost", "peerAddr", "peerHost", "remoteAddr", "remoteHost":
			return make_named_type("String", nil, c.arena)
		case "localPort", "peerPort", "remotePort":
			return make_named_type("Int", nil, c.arena)
		case "isClosed", "isTls":
			return make_named_type("Boolean", nil, c.arena)
		}
	}
	if head == "UdpSocket" {
		switch member {
		case "sendTo":
			return make_result_type("Int", "NetError", c.arena)
		case "recvFrom":
			elems := make([]^ast.StType, 2, c.arena)
			elems[0] = make_named_type("Bytes", nil, c.arena)
			elems[1] = make_named_type("String", nil, c.arena)
			tup := new(ast.StType, c.arena)
			tup^ = ast.StTupleType{ElemTypes = elems}
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = tup
			rargs[1] = make_named_type("NetError", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "recvStringFrom":
			elems := make([]^ast.StType, 2, c.arena)
			elems[0] = make_named_type("String", nil, c.arena)
			elems[1] = make_named_type("String", nil, c.arena)
			tup := new(ast.StType, c.arena)
			tup^ = ast.StTupleType{ElemTypes = elems}
			rargs := make([]^ast.StType, 2, c.arena)
			rargs[0] = tup
			rargs[1] = make_named_type("NetError", nil, c.arena)
			return make_named_type("Result", rargs, c.arena)
		case "close", "setTimeoutMs":
			return make_result_type("Unit", "NetError", c.arena)
		case "localAddr", "localHost":
			return make_named_type("String", nil, c.arena)
		case "localPort":
			return make_named_type("Int", nil, c.arena)
		case "isClosed":
			return make_named_type("Boolean", nil, c.arena)
		}
	}
	if head == "Iterator" {
		elem_t: ^ast.StType = nt.TypeArgs[0] if len(nt.TypeArgs) == 1 else nil
		switch member {
		case "filter", "withFilter", "take", "drop", "takeWhile", "dropWhile", "tapEach", "concat":
			return recv_r
		case "map":
			if len(call.TypeArgs) == 1 {
				return make_named_type("Iterator", call.TypeArgs, c.arena)
			}
			if len(call.Args) == 1 {
				pts := [1]^ast.StType{elem_t}
				if rt := infer_callable_arg_return_type(c, fs, call.Args[0], pts[:]); rt != nil {
					targs := make([]^ast.StType, 1, c.arena)
					targs[0] = rt
					return make_named_type("Iterator", targs, c.arena)
				}
			}
			return make_named_type("Iterator", nil, c.arena)
		case "flatMap":
			if len(call.TypeArgs) == 1 {
				return make_named_type("Iterator", call.TypeArgs, c.arena)
			}
			if len(call.Args) == 1 {
				pts := [1]^ast.StType{elem_t}
				if rt := infer_callable_arg_return_type(c, fs, call.Args[0], pts[:]); rt != nil {
					if inner_elem := infer_for_generator_elem_type(c, fs, rt); inner_elem != nil {
						targs := make([]^ast.StType, 1, c.arena)
						targs[0] = inner_elem
						return make_named_type("Iterator", targs, c.arena)
					}
				}
			}
			return make_named_type("Iterator", nil, c.arena)
		case "zipWithIndex":
			if elem_t != nil {
				elems := make([]^ast.StType, 2, c.arena)
				elems[0] = elem_t
				elems[1] = make_named_type("Int", nil, c.arena)
				tup := new(ast.StType, c.arena)
				tup^ = ast.StTupleType{ElemTypes = elems}
				targs := make([]^ast.StType, 1, c.arena)
				targs[0] = tup
				return make_named_type("Iterator", targs, c.arena)
			}
			return make_named_type("Iterator", nil, c.arena)
		case "toList":
			return make_named_type("List", nt.TypeArgs, c.arena)
		case "toArray":
			return make_named_type("Array", nt.TypeArgs, c.arena)
		case "toSet":
			return make_named_type("Set", nt.TypeArgs, c.arena)
		case "next":
			return elem_t
		case "nextOpt", "find", "reduceOpt", "minOpt", "maxOpt":
			return make_named_type("Option", nt.TypeArgs, c.arena)
		case "hasNext", "exists", "forall", "isEmpty", "nonEmpty":
			return make_named_type("Boolean", nil, c.arena)
		case "count":
			return make_named_type("Int", nil, c.arena)
		case "mkString":
			return make_named_type("String", nil, c.arena)
		}
	}

	// Catalog fallback for all remaining built-in receiver methods & fields (`FileStat`, `DirEntry`, `Regex`, `RegexMatch`, `StringBuilder`, `Ordering`, `IoError`, `NetError`, `String`, `Char`, `Int`, `Double`, ...)
	if minfo, ok_i := lookup_stdlib_instance_member(head, member); ok_i {
		if !minfo.is_method && len(call.Args) > 0 {
			return nil
		}
		if parsed_t := parse_catalog_ret_type(minfo.ret_type, recv_r, c.arena); parsed_t != nil {
			return parsed_t
		}
	}
	return nil
}

@(private = "file")
infer_polymorphic_math_numeric_type :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	args: []^ast.StExpr,
	emit_diagnostics: bool,
) -> ^ast.StType {
	saw_double := false
	saw_ulong := false
	saw_long := false
	saw_int := false
	for arg in args {
		at := infer_concrete_expr_type(c, fs, arg, emit_diagnostics)
		if at == nil do continue
		at_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, at)
		if at_r == nil do continue
		if nt, is_nt := at_r^.(ast.StNamedType); is_nt {
			if is_active_type_param(fs, nt.Name) {
				if len(args) == 1 do return at_r
				continue
			}
			head := canonicalize_type_head(c, fs, nt.Name)
			switch head {
			case "Double", "Float":
				saw_double = true
			case "ULong":
				saw_ulong = true
			case "Long":
				saw_long = true
			case "Int", "Short", "Byte", "UInt":
				saw_int = true
			}
		}
	}
	if saw_double do return make_named_type("Double", nil, c.arena)
	if saw_ulong do return make_named_type("ULong", nil, c.arena)
	if saw_long do return make_named_type("Long", nil, c.arena)
	if saw_int do return make_named_type("Int", nil, c.arena)
	return nil
}

is_reserved_builtin_method_name :: proc(name: string) -> bool {
	switch name {
	case "+", "-", "*", "/", "%",
	     "length", "size", "isEmpty", "nonEmpty", "head", "headOption", "last", "lastOption", "tail", "init",
	     "apply", "get", "getOrElse", "contains", "containsKey", "indexOf", "mkString",
	     "map", "flatMap", "filter", "filterNot", "withFilter", "foreach", "foldLeft", "foldRight", "reduce", "reduceOpt",
	     "find", "exists", "forall", "count", "take", "drop", "takeWhile", "dropWhile", "slice",
	     "zip", "zipWithIndex", "unzip", "flatten", "distinct", "reverse", "sorted", "sortBy", "sortWith",
	     "groupBy", "partition", "min", "max", "minOpt", "maxOpt", "sum", "concat",
	     "toList", "toArray", "toSet", "toMap", "toString", "toInt", "toLong", "toDouble", "toChar",
	     "iterator", "view", "hasNext", "next", "nextOpt", "lines", "linesIter", "charsIter",
	     "trim", "split", "startsWith", "endsWith", "toUpperCase", "toLowerCase", "replace", "substring",
	     "isDefined", "isSome", "isNone", "isOk", "isErr", "unwrap", "orElse", "mapErr",
	     "append", "prepend", "push", "pop", "put", "remove", "clear", "close", "flush":
		return true
	}
	return false
}

any_declared_type_defines_method :: proc(c: ^StCompiler, name: string) -> bool {
	for _, cls in c.classes {
		for m in cls.Methods {
			if m.Name == name do return true
		}
	}
	for _, rt in c.traits {
		for m in rt.decl.Methods {
			if m.Name == name do return true
		}
	}
	for _, en in c.enum_decls {
		for m in en.Methods {
			if m.Name == name do return true
		}
	}
	for _, obj in c.objects {
		for m in obj.Methods {
			if m.Name == name do return true
		}
	}
	return false
}

find_extension_for_expr :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	recv_expr: ^ast.StExpr,
	method_name: string,
) -> (RegisteredExtensionMethod, bool) {
	list, has_list := c.ext_methods[method_name]
	if !has_list || len(list) == 0 {
		return RegisteredExtensionMethod{}, false
	}
	rt := infer_concrete_expr_type(c, fs, recv_expr, false)
	recv_head := ""
	if rt != nil {
		rt_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, rt)
		if rt_r != nil {
			if nt, is_nt := rt_r^.(ast.StNamedType); is_nt && is_active_type_param(fs, nt.Name) {
				if bt, has_bt := fs.type_param_bounds[nt.Name]; has_bt && bt != nil {
					recv_head = canonical_extension_head(c, fs.pkg_id, fs.file_imports, bt)
				} else {
					recv_head = "*"
				}
			} else {
				recv_head = canonical_extension_head(c, fs.pkg_id, fs.file_imports, rt_r)
			}
		}
	} else {
		qkey := infer_static_type_qkey(c, fs, nil, recv_expr)
		if qkey != "" {
			recv_head = qkey
		}
	}

	if recv_head != "" {
		return find_extension_by_head(c, fs, recv_head, method_name)
	}

	// Receiver type is dynamically untyped (e.g. unannotated lambda param `x => x.twice()`):
	// 1. Wildcard extension (`extension [T](x: T)`) matches if method_name is not a reserved builtin method
	if !is_reserved_builtin_method_name(method_name) && !any_declared_type_defines_method(c, method_name) {
		unique_ext: RegisteredExtensionMethod
		vis_count := 0
		for ext in list {
			if is_extension_visible(fs, ext) {
				unique_ext = ext
				vis_count += 1
			}
		}
		if vis_count == 1 {
			return unique_ext, true
		}
		for ext in list {
			if ext.recv_head == "*" && is_extension_visible(fs, ext) {
				return ext, true
			}
		}
	}
	return RegisteredExtensionMethod{}, false
}

infer_extension_return_type :: proc(
	c: ^StCompiler,
	caller_fs: ^FuncScope,
	ext: RegisteredExtensionMethod,
	recv_expr: ^ast.StExpr,
	args: []^ast.StExpr,
	arg_names: []string,
	explicit_targs: []^ast.StType,
	emit_diagnostics: bool,
	arg_spreads: []bool = nil,
) -> ^ast.StType {
	if ext.method.ReturnType == nil do return nil
	all_tparams := make([dynamic]string, 0, len(ext.ext_tparams) + len(ext.method.TypeParams), c.arena)
	for tp in ext.ext_tparams do append(&all_tparams, tp)
	for tp in ext.method.TypeParams do append(&all_tparams, tp)

	all_params := make([]ast.StParam, 1 + len(ext.method.Params), c.arena)
	all_params[0] = ext.self_param
	for p, i in ext.method.Params do all_params[1 + i] = p

	all_args := make([]^ast.StExpr, 1 + len(args), c.arena)
	all_args[0] = recv_expr
	for a, i in args do all_args[1 + i] = a

	var_names: []string = nil
	if arg_names != nil {
		var_names = make([]string, 1 + len(arg_names), c.arena)
		for an, i in arg_names do var_names[1 + i] = an
	}
	var_spreads: []bool = nil
	if arg_spreads != nil {
		var_spreads = make([]bool, 1 + len(arg_spreads), c.arena)
		for sp, i in arg_spreads do var_spreads[1 + i] = sp
	}

	return instantiate_callable_return_type(
		c, caller_fs, all_tparams[:], all_params, ext.method.ReturnType,
		ext.site, all_args, var_names, explicit_targs, emit_diagnostics, var_spreads,
	)
}

collect_callee_type_bounds :: proc(
	c: ^StCompiler,
	caller_fs: ^FuncScope,
	callee_name: string,
	def_site: DeclSiteInfo,
	owner_class: string,
	owner_object: string,
	owner_enum: string,
	out_bounds: ^[dynamic]ast.StTypeBound,
) {
	if owner_class != "" {
		if md, _, ok_m := find_method_on_qtype(c, owner_class, callee_name); ok_m {
			for tb in md.TypeBounds do append(out_bounds, tb)
		}
		if cls, ok := c.classes[owner_class]; ok {
			for tb in cls.TypeBounds do append(out_bounds, tb)
		}
		if tr, ok := c.traits[owner_class]; ok {
			for tb in tr.decl.TypeBounds do append(out_bounds, tb)
		}
	}
	if owner_object != "" {
		if md, _, ok_m := find_method_on_qtype(c, owner_object, callee_name); ok_m {
			for tb in md.TypeBounds do append(out_bounds, tb)
		}
	}
	if owner_enum != "" {
		if md, _, ok_m := find_method_on_qtype(c, owner_enum, callee_name); ok_m {
			for tb in md.TypeBounds do append(out_bounds, tb)
		}
		if en, ok := c.enum_decls[owner_enum]; ok {
			for tb in en.TypeBounds do append(out_bounds, tb)
		}
	}
	if ldef, is_ldef := lookup_local_def(caller_fs, callee_name); is_ldef {
		for tb in ldef.TypeBounds do append(out_bounds, tb)
	}
	qfn := pkg_qual(def_site.pkg_id, callee_name, c.arena)
	if md, ok := c.top_funcs[qfn]; ok {
		for tb in md.TypeBounds do append(out_bounds, tb)
	}
	if cls, ok := c.classes[qfn]; ok {
		for tb in cls.TypeBounds do append(out_bounds, tb)
	}
}

does_type_satisfy_bound :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	actual_t: ^ast.StType,
	bound_t: ^ast.StType,
) -> bool {
	if actual_t == nil || bound_t == nil do return true
	act_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, actual_t)
	bnd_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, bound_t)
	if act_r == nil || bnd_r == nil do return true

	// If `actual_t` is an active type parameter `U` in the caller, check `U`'s own bound!
	if ac_nt, is_ac_nt := act_r^.(ast.StNamedType); is_ac_nt {
		if ac_nt.Name == "Nothing" do return true
		if ac_nt.Name == "$BranchAny" {
			if len(ac_nt.TypeArgs) == 0 do return false
			for arm_t in ac_nt.TypeArgs {
				if !does_type_satisfy_bound(c, fs, arm_t, bnd_r) do return false
			}
			return true
		}
	}
	if ac_nt, is_ac_nt := act_r^.(ast.StNamedType); is_ac_nt && len(ac_nt.TypeArgs) == 0 && is_active_type_param(fs, ac_nt.Name) {
		if bnd_nt, is_bnd_nt := bnd_r^.(ast.StNamedType); is_bnd_nt && bnd_nt.Name == ac_nt.Name {
			return true
		}
		if ub, has_ub := fs.type_param_bounds[ac_nt.Name]; has_ub && ub != nil && ub != actual_t {
			return does_type_satisfy_bound(c, fs, ub, bnd_r)
		}
		return false
	}

	b_nt, is_b_nt := bnd_r^.(ast.StNamedType)
	if !is_b_nt {
		return are_types_compatible(c, fs, bnd_r, act_r)
	}
	if b_nt.Name == "Any" do return true

	b_short := short_qkey_display(b_nt.Name)
	b_head := canonicalize_type_head(c, fs, b_nt.Name)

	// Built-in `Comparable` / `Ordering` / `Ordered` capability bounds
	if b_short == "Comparable" || b_short == "Ordering" || b_short == "Ordered" {
		if _, is_user_tr := c.traits[b_head]; is_user_tr {
			if ac_nt, is_ac_nt := act_r^.(ast.StNamedType); is_ac_nt {
				act_head := canonicalize_type_head(c, fs, ac_nt.Name)
				if act_head == b_head || owner_implements_trait(c, act_head, b_head) {
					return true
				}
			}
		}
		switch ax in act_r^ {
		case ast.StTupleType:
			for el in ax.ElemTypes {
				if !does_type_satisfy_bound(c, fs, el, bnd_r) do return false
			}
			return true
		case ast.StFuncType:
			return false
		case ast.StNamedType:
			act_head := canonicalize_type_head(c, fs, ax.Name)
			switch act_head {
			case "Int", "Long", "Byte", "UInt", "ULong", "Double", "Float", "Boolean", "Char", "String", "Duration", "DateTime":
				return true
			}
			if _, _, has_cmp_to := find_method_on_qtype(c, act_head, "compareTo"); has_cmp_to {
				return true
			}
			if _, _, has_cmp := find_method_on_qtype(c, act_head, "compare"); has_cmp {
				return true
			}
			return false
		}
	}

	if b_short == "Numeric" {
		if _, is_user_tr := c.traits[b_head]; !is_user_tr {
			if ac_nt, is_ac_nt := act_r^.(ast.StNamedType); is_ac_nt {
				switch canonicalize_type_head(c, fs, ac_nt.Name) {
				case "Int", "Long", "Byte", "UInt", "ULong", "Double", "Float":
					return true
				}
			}
			return false
		}
	}

	return are_types_compatible(c, fs, bnd_r, act_r)
}

check_type_bounds :: proc(
	c: ^StCompiler,
	caller_fs: ^FuncScope,
	tbounds: []ast.StTypeBound,
	bindings: map[string]^ast.StType,
	def_site: DeclSiteInfo,
	callee_name: string,
) {
	eff_site := def_site
	if eff_site.filepath == "" {
		eff_site = DeclSiteInfo{pkg_id = caller_fs.pkg_id, filepath = caller_fs.filepath, file_imports = caller_fs.file_imports}
	}
	for tb in tbounds {
		if tb.Bound == nil do continue
		actual_t, has_b := bindings[tb.Param]
		if !has_b || actual_t == nil do continue
		q_bound := qualify_def_site_type(c, eff_site, tb.Bound)
		inst_bound := substitute_type_params(q_bound, bindings, c.arena)
		if !does_type_satisfy_bound(c, caller_fs, actual_t, inst_bound) {
			act_disp := format_st_type(actual_t, c.arena)
			bnd_disp := format_st_type(inst_bound, c.arena)
			bnd_note := fmt.tprintf("help: ensure '%s' extends '%s'", act_disp, bnd_disp)
			if bnd_disp == "Comparable" || bnd_disp == "Ordered" || bnd_disp == "Ordering" {
				bnd_note = fmt.tprintf("help: implement 'def compare(other: %s): Int' on '%s' (or sort with 'Ordering.by(...)')", act_disp, act_disp)
			}
			compile_error_with_note(
				caller_fs.filepath,
				bnd_note,
				"Type error in call to '%s': type argument '%s' for '%s' does not satisfy bound '%s'",
				short_qkey_display(callee_name),
				act_disp,
				tb.Param,
				bnd_disp,
			)
		}
	}
}
