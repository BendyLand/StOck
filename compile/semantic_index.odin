package compile

import "core:fmt"
import "core:mem"
import "core:strings"

import "../ast"
import tok "../tokens"

// ============================================================================
// Semantic Index & Check-Only Analysis Snapshot for LSP
// ============================================================================

SymKind :: enum {
	Package,
	Class,
	Trait,
	Object,
	Enum,
	EnumCase,
	TypeAlias,
	Constructor,
	Method,
	Function,
	Field,
	Param,
	LocalVal,
	LocalVar,
}

ParamSummary :: struct {
	name:     string,
	type_str: string,
	label:    string,
}

SymDef :: struct {
	id:         string,
	kind:       SymKind,
	name:       string,
	type_str:   string,
	signature:  string,
	doc:        string,
	filepath:   string,
	name_span:  ast.ByteSpan,
	full_span:  ast.ByteSpan,
	owner_qkey: string,
	pkg_id:     string,
	is_private: bool,
	is_test:    bool,
	test_label: string,
	params:     []ParamSummary,
}

SymRef :: struct {
	span:      ast.ByteSpan,
	target_id: string,
	hover_sig: string,
	hover_doc: string,
	type_str:  string,
}

ExprTypeSpan :: struct {
	span:     ast.ByteSpan,
	type_str: string,
}

DotCompletionSite :: struct {
	dot_end_byte:    int,
	member_end_byte: int,
	receiver_type:   ^ast.StType,
	receiver_qkey:   string,
	is_pkg_alias:    bool,
	receiver_pkg_id: string,
	stdlib_module:   string,
	caller_pkg_id:   string,
	enclosing_owner: string,
}

CallSignatureSite :: struct {
	call_span:       ast.ByteSpan,
	open_paren_byte: int,
	arg_spans:       []ast.ByteSpan,
	callee_name:     string,
	signature:       string,
	doc:             string,
	params:          []ParamSummary,
}

ScopeVarEntry :: struct {
	name:          string,
	type_str:      string,
	raw_type:      ^ast.StType,
	def_id:        string,
	signature:     string,
	is_var:        bool,
	is_param:      bool,
	visible_from:  int,
	visible_until: int,
}

EnclosingOwnerSpan :: struct {
	span:       ast.ByteSpan,
	owner_qkey: string,
	pkg_id:     string,
}

ResolvedDiagnostic :: struct {
	filepath: string,
	range:    LspRange,
	severity: tok.DiagnosticSeverity,
	message:  string,
}

IndexedFile :: struct {
	filepath:    string,
	pkg_id:      string,
	prog:        ^ast.StProgram,
	imports:     FileImports,
	line_index:  LineIndex,
	file_defs:   [dynamic]string,
	refs:        [dynamic]SymRef,
	expr_types:  [dynamic]ExprTypeSpan,
	dot_sites:   [dynamic]DotCompletionSite,
	call_sites:  [dynamic]CallSignatureSite,
	scope_vars:  [dynamic]ScopeVarEntry,
	owner_spans: [dynamic]EnclosingOwnerSpan,
}

AnalysisSnapshot :: struct {
	entry_file:  string,
	compiler:    ^StCompiler,
	units:       []^PackageUnit,
	files:       map[string]^IndexedFile,
	defs:        map[string]SymDef,
	diagnostics: map[string][dynamic]ResolvedDiagnostic,
}

LocalSemBinding :: struct {
	def_id:   string,
	type_val: ^ast.StType,
	type_str: string,
	is_var:   bool,
}

IndexWalkCtx :: struct {
	snap:            ^AnalysisSnapshot,
	c:               ^StCompiler,
	ifile:           ^IndexedFile,
	fs:              ^FuncScope,
	local_stack:     [dynamic]map[string]LocalSemBinding,
	scope_end_stack: [dynamic]int,
	arena:           mem.Allocator,
}

// ============================================================================
// Entrypoint: Check-Only Analysis + Semantic Indexing
// ============================================================================

analyze_entry_for_lsp :: proc(entry_filepath: string, arena: mem.Allocator) -> ^AnalysisSnapshot {
	canon_entry := tok.normalize_overlay_path(entry_filepath, arena)

	tok.begin_diagnostic_capture(arena)
	defer {
		tok.end_diagnostic_capture()
		ast.free_node_positions()
	}

	units := load_package_graph_for_lsp(canon_entry, arena)
	_, compiler := compile_package_units_detailed(units, arena)

	snap := new(AnalysisSnapshot, arena)
	snap.entry_file = canon_entry
	snap.compiler = compiler
	snap.units = units
	snap.files = make(map[string]^IndexedFile, allocator = arena)
	snap.defs = make(map[string]SymDef, allocator = arena)
	snap.diagnostics = make(map[string][dynamic]ResolvedDiagnostic, allocator = arena)

	captured_srcs := tok.get_captured_sources()
	extra_line_indices := make(map[string]LineIndex, allocator = arena)
	for fp, src in captured_srcs {
		extra_line_indices[fp] = build_line_index(src, arena)
	}

	// Create IndexedFile entries for all loaded files
	for unit in units {
		for &lf in unit.files {
			raw_fp := lf.prog.Filepath if lf.prog.Filepath != "" else canon_entry
			fp := tok.normalize_overlay_path(raw_fp, arena)
			li, has_li := extra_line_indices[fp]
			if !has_li {
				if lf.stub_source != "" {
					li = build_line_index(lf.stub_source, arena)
				} else if src, ok := tok.read_source_file(fp, arena); ok {
					li = build_line_index(src, arena)
				} else {
					li = build_line_index("", arena)
				}
			}
			ifile := new(IndexedFile, arena)
			ifile^ = IndexedFile{
				filepath    = fp,
				pkg_id      = unit.id,
				prog        = lf.prog,
				imports     = lf.imports,
				line_index  = li,
				file_defs   = make([dynamic]string, 0, arena),
				refs        = make([dynamic]SymRef, 0, arena),
				expr_types  = make([dynamic]ExprTypeSpan, 0, arena),
				dot_sites   = make([dynamic]DotCompletionSite, 0, arena),
				call_sites  = make([dynamic]CallSignatureSite, 0, arena),
				scope_vars  = make([dynamic]ScopeVarEntry, 0, arena),
				owner_spans = make([dynamic]EnclosingOwnerSpan, 0, arena),
			}
			snap.files[fp] = ifile
			if _, has_d := snap.diagnostics[fp]; !has_d {
				snap.diagnostics[fp] = make([dynamic]ResolvedDiagnostic, 0, arena)
			}
		}
	}

	if _, has_entry := snap.diagnostics[canon_entry]; !has_entry {
		snap.diagnostics[canon_entry] = make([dynamic]ResolvedDiagnostic, 0, arena)
	}

	// Convert captured raw diagnostics into UTF-16 LspRanges
	for cd in tok.get_captured_diagnostics() {
		fp := cd.filepath if cd.filepath != "" && cd.filepath != "<input>" else canon_entry
		li: LineIndex
		has_li := false
		if ifile, ok := snap.files[fp]; ok {
			li = ifile.line_index
			has_li = true
		} else if eli, ok2 := extra_line_indices[fp]; ok2 {
			li = eli
			has_li = true
		}

		rng: LspRange
		if has_li {
			start_b := cd.byte_offset
			if start_b < 0 {
				start_b = visual_line_col_to_byte_offset(li, cd.line, cd.col)
			}
			end_b := start_b + cd.byte_len
			if cd.byte_len <= 0 {
				// Highlight identifier/token at `start_b` or 1 character
				end_b = scan_token_end_for_diag(li.source, start_b)
			}
			rng = byte_span_to_lsp_range(li, ast.ByteSpan{start = start_b, end = end_b})
		} else {
			l0 := max(cd.line - 1, 0)
			c0 := max(cd.col - 1, 0)
			rng = LspRange{start = LspPos{l0, c0}, end = LspPos{l0, c0 + 1}}
		}

		if _, exists := snap.diagnostics[fp]; !exists {
			snap.diagnostics[fp] = make([dynamic]ResolvedDiagnostic, 0, arena)
		}
		arr := snap.diagnostics[fp]
		append(&arr, ResolvedDiagnostic{
			filepath = fp,
			range    = rng,
			severity = cd.severity,
			message  = cd.message,
		})
		snap.diagnostics[fp] = arr
	}

	// Pass A: Register all top-level and member definitions across every loaded file
	for unit in units {
		for &lf in unit.files {
			raw_fp := lf.prog.Filepath if lf.prog.Filepath != "" else canon_entry
			fp := tok.normalize_overlay_path(raw_fp, arena)
			if ifile, ok := snap.files[fp]; ok {
				register_file_definitions(snap, compiler, unit, ifile, arena)
			}
		}
	}

	// Pass B: Walk all imports, declarations, statements, patterns, and expressions
	for unit in units {
		for &lf in unit.files {
			raw_fp := lf.prog.Filepath if lf.prog.Filepath != "" else canon_entry
			fp := tok.normalize_overlay_path(raw_fp, arena)
			if ifile, ok := snap.files[fp]; ok {
				walk_file_semantics(snap, compiler, unit, ifile, arena)
			}
		}
	}

	return snap
}

scan_token_end_for_diag :: proc(src: string, start_b: int) -> int {
	if start_b < 0 || start_b >= len(src) {
		return max(start_b, 0)
	}
	c := src[start_b]
	if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || (c >= '0' && c <= '9') {
		end := start_b + 1
		for end < len(src) {
			nc := src[end]
			if (nc >= 'a' && nc <= 'z') || (nc >= 'A' && nc <= 'Z') || nc == '_' || (nc >= '0' && nc <= '9') {
				end += 1
			} else {
				break
			}
		}
		return end
	}
	if c == '\n' || c == '\r' {
		return start_b
	}
	return min(start_b + 1, len(src))
}

// ============================================================================
// Formatting Helpers for Clean User-Facing Types & Signatures
// ============================================================================

clean_qkey_display :: proc(raw: string) -> string {
	if strings.has_prefix(raw, "pkg$") {
		return short_qkey_display(raw)
	}
	return raw
}

format_clean_type :: proc(t: ^ast.StType, arena: mem.Allocator) -> string {
	return format_st_type(t, arena, "Any", true)
}

format_type_params_list :: proc(tparams: []string, b: ^strings.Builder) {
	if len(tparams) == 0 do return
	strings.write_byte(b, '[')
	for tp, idx in tparams {
		if idx > 0 do strings.write_string(b, ", ")
		strings.write_string(b, tp)
	}
	strings.write_byte(b, ']')
}

build_param_summaries :: proc(params: []ast.StParam, arena: mem.Allocator, include_val_var: bool = false) -> []ParamSummary {
	if len(params) == 0 do return nil
	out := make([]ParamSummary, len(params), arena)
	for p, idx in params {
		base_tstr := format_clean_type(p.Type, arena) if p.Type != nil else "Any"
		tstr := fmt.aprintf("%s*", base_tstr, allocator = arena) if p.IsVararg else base_tstr
		b := strings.builder_make(arena)
		if include_val_var {
			if p.IsVal do strings.write_string(&b, "val ")
			if p.IsVar do strings.write_string(&b, "var ")
		}
		strings.write_string(&b, p.Name)
		strings.write_string(&b, ": ")
		strings.write_string(&b, tstr)
		if p.Default != nil {
			strings.write_string(&b, " = ...")
		}
		out[idx] = ParamSummary{
			name     = p.Name,
			type_str = tstr,
			label    = strings.to_string(b),
		}
	}
	return out
}

format_method_signature :: proc(m: ast.StMethodDecl, arena: mem.Allocator, inferred_ret: string = "") -> (sig: string, ret_str: string, psums: []ParamSummary) {
	psums = build_param_summaries(m.Params, arena, false)
	ret_str = format_clean_type(m.ReturnType, arena) if m.ReturnType != nil else (inferred_ret if inferred_ret != "" else "Any")
	b := strings.builder_make(arena)
	if m.IsMain do strings.write_string(&b, "@main ")
	if m.IsTest do strings.write_string(&b, "@test ")
	if m.IsTailRec do strings.write_string(&b, "@tailrec ")
	if m.IsPrivate do strings.write_string(&b, "private ")
	if m.IsOverride do strings.write_string(&b, "override ")
	strings.write_string(&b, "def ")
	strings.write_string(&b, m.Name)
	format_type_params_list(m.TypeParams, &b)
	if m.HasParens || len(m.Params) > 0 {
		strings.write_byte(&b, '(')
		for ps, idx in psums {
			if idx > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, ps.label)
		}
		strings.write_byte(&b, ')')
	}
	if m.ReturnType != nil || inferred_ret != "" {
		strings.write_string(&b, ": ")
		strings.write_string(&b, ret_str)
	}
	sig = strings.to_string(b)
	return
}

format_class_signature :: proc(d: ast.StClassDecl, arena: mem.Allocator) -> (sig: string, psums: []ParamSummary) {
	psums = build_param_summaries(d.Params, arena, !d.IsCase)
	b := strings.builder_make(arena)
	if d.IsPrivate do strings.write_string(&b, "private ")
	if d.IsCase do strings.write_string(&b, "case ")
	strings.write_string(&b, "class ")
	strings.write_string(&b, d.Name)
	format_type_params_list(d.TypeParams, &b)
	if d.HasPrimaryCtor {
		strings.write_byte(&b, '(')
		for ps, idx in psums {
			if idx > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, ps.label)
		}
		strings.write_byte(&b, ')')
	}
	if len(d.Extends) > 0 {
		strings.write_string(&b, " extends ")
		for ext, idx in d.Extends {
			if idx > 0 do strings.write_string(&b, " with ")
			strings.write_string(&b, ext)
		}
	}
	sig = strings.to_string(b)
	return
}

// ============================================================================
// Symbol ID Constructors
// ============================================================================

sym_id_class      :: proc(qkey: string, arena: mem.Allocator) -> string { return fmt.aprintf("cls:%s", qkey, allocator = arena) }
sym_id_trait      :: proc(qkey: string, arena: mem.Allocator) -> string { return fmt.aprintf("trt:%s", qkey, allocator = arena) }
sym_id_object     :: proc(qkey: string, arena: mem.Allocator) -> string { return fmt.aprintf("obj:%s", qkey, allocator = arena) }
sym_id_enum       :: proc(qkey: string, arena: mem.Allocator) -> string { return fmt.aprintf("enm:%s", qkey, allocator = arena) }
sym_id_enum_case  :: proc(qenum: string, cname: string, arena: mem.Allocator) -> string { return fmt.aprintf("cse:%s#%s", qenum, cname, allocator = arena) }
sym_id_type_alias :: proc(qkey: string, arena: mem.Allocator) -> string { return fmt.aprintf("typ:%s", qkey, allocator = arena) }
sym_id_top_func   :: proc(qkey: string, arena: mem.Allocator) -> string { return fmt.aprintf("fun:%s", qkey, allocator = arena) }
sym_id_top_var    :: proc(qkey: string, arena: mem.Allocator) -> string { return fmt.aprintf("var:%s", qkey, allocator = arena) }
sym_id_member     :: proc(owner_qkey: string, mname: string, arena: mem.Allocator) -> string { return fmt.aprintf("mem:%s#%s", owner_qkey, mname, allocator = arena) }
sym_id_local      :: proc(fp: string, offset: int, name: string, arena: mem.Allocator) -> string { return fmt.aprintf("loc:%s:%d:%s", fp, offset, name, allocator = arena) }

register_sym_def :: proc(snap: ^AnalysisSnapshot, ifile: ^IndexedFile, def: SymDef) {
	snap.defs[def.id] = def
	if ifile != nil {
		append(&ifile.file_defs, def.id)
	}
}

// ============================================================================
// Pass A: Register Top-Level & Member Definitions
// ============================================================================

register_file_definitions :: proc(
	snap: ^AnalysisSnapshot,
	c: ^StCompiler,
	unit: ^PackageUnit,
	ifile: ^IndexedFile,
	arena: mem.Allocator,
) {
	li := ifile.line_index
	fp := ifile.filepath
	file_fs := make_func_scope(arena, unit.id, fp, &ifile.imports, "", "", "", false)

	for decl in ifile.prog.Decls {
		switch d in decl {
		case ast.StClassDecl:
			q := pkg_qual(unit.id, d.Name, arena)
			sig, psums := format_class_signature(d, arena)
			doc := extract_leading_doc_comment(li, d.Span.start, arena)
			register_sym_def(snap, ifile, SymDef{
				id         = sym_id_class(q, arena),
				kind       = .Class,
				name       = d.Name,
				type_str   = d.Name,
				signature  = sig,
				doc        = doc,
				filepath   = fp,
				name_span  = d.NameSpan,
				full_span  = d.Span,
				owner_qkey = q,
				pkg_id     = unit.id,
				is_private = d.IsPrivate,
				params     = psums,
			})
			append(&ifile.owner_spans, EnclosingOwnerSpan{span = d.Span, owner_qkey = q, pkg_id = unit.id})

			for p in d.Params {
				eff_pt := param_effective_type(p, arena)
				pt_str := format_clean_type(eff_pt, arena) if eff_pt != nil else "Any"
				kw := "var" if p.IsVar else "val"
				is_exposed := d.IsCase || p.IsVal || p.IsVar
				psig := fmt.aprintf("%s %s: %s", kw, p.Name, pt_str, allocator = arena) if is_exposed else fmt.aprintf("%s: %s", p.Name, pt_str, allocator = arena)
				register_sym_def(snap, ifile, SymDef{
					id         = sym_id_member(q, p.Name, arena),
					kind       = .Field if is_exposed else .Param,
					name       = p.Name,
					type_str   = pt_str,
					signature  = psig,
					filepath   = fp,
					name_span  = p.NameSpan,
					full_span  = p.Span,
					owner_qkey = q,
					pkg_id     = unit.id,
					is_private = !is_exposed,
				})
			}
			cls_fs := make_func_scope(arena, unit.id, fp, &ifile.imports, q, "", "", true)
			register_owner_fields_and_methods(snap, c, ifile, &cls_fs, q, unit.id, d.Fields, d.Methods, arena)

		case ast.StTraitDecl:
			q := pkg_qual(unit.id, d.Name, arena)
			b := strings.builder_make(arena)
			if d.IsPrivate do strings.write_string(&b, "private ")
			if d.IsSealed do strings.write_string(&b, "sealed ")
			strings.write_string(&b, "trait ")
			strings.write_string(&b, d.Name)
			format_type_params_list(d.TypeParams, &b)
			if len(d.Extends) > 0 {
				strings.write_string(&b, " extends ")
				for ext, idx in d.Extends {
					if idx > 0 do strings.write_string(&b, " with ")
					strings.write_string(&b, ext)
				}
			}
			doc := extract_leading_doc_comment(li, d.Span.start, arena)
			register_sym_def(snap, ifile, SymDef{
				id         = sym_id_trait(q, arena),
				kind       = .Trait,
				name       = d.Name,
				type_str   = d.Name,
				signature  = strings.to_string(b),
				doc        = doc,
				filepath   = fp,
				name_span  = d.NameSpan,
				full_span  = d.Span,
				owner_qkey = q,
				pkg_id     = unit.id,
				is_private = d.IsPrivate,
			})
			append(&ifile.owner_spans, EnclosingOwnerSpan{span = d.Span, owner_qkey = q, pkg_id = unit.id})
			tr_fs := make_func_scope(arena, unit.id, fp, &ifile.imports, q, "", "", true)
			register_owner_fields_and_methods(snap, c, ifile, &tr_fs, q, unit.id, d.Fields, d.Methods, arena)

		case ast.StObjectDecl:
			q := pkg_qual(unit.id, d.Name, arena)
			b := strings.builder_make(arena)
			if d.IsPrivate do strings.write_string(&b, "private ")
			strings.write_string(&b, "object ")
			strings.write_string(&b, d.Name)
			if len(d.Extends) > 0 {
				strings.write_string(&b, " extends ")
				for ext, idx in d.Extends {
					if idx > 0 do strings.write_string(&b, " with ")
					strings.write_string(&b, ext)
				}
			}
			doc := extract_leading_doc_comment(li, d.Span.start, arena)
			register_sym_def(snap, ifile, SymDef{
				id         = sym_id_object(q, arena),
				kind       = .Object,
				name       = d.Name,
				type_str   = d.Name,
				signature  = strings.to_string(b),
				doc        = doc,
				filepath   = fp,
				name_span  = d.NameSpan,
				full_span  = d.Span,
				owner_qkey = q,
				pkg_id     = unit.id,
				is_private = d.IsPrivate,
			})
			append(&ifile.owner_spans, EnclosingOwnerSpan{span = d.Span, owner_qkey = q, pkg_id = unit.id})
			obj_fs := make_func_scope(arena, unit.id, fp, &ifile.imports, "", q, "", true)
			register_owner_fields_and_methods(snap, c, ifile, &obj_fs, q, unit.id, d.Fields, d.Methods, arena)

		case ast.StEnumDecl:
			q := pkg_qual(unit.id, d.Name, arena)
			b := strings.builder_make(arena)
			if d.IsPrivate do strings.write_string(&b, "private ")
			strings.write_string(&b, "enum ")
			strings.write_string(&b, d.Name)
			format_type_params_list(d.TypeParams, &b)
			doc := extract_leading_doc_comment(li, d.Span.start, arena)
			register_sym_def(snap, ifile, SymDef{
				id         = sym_id_enum(q, arena),
				kind       = .Enum,
				name       = d.Name,
				type_str   = d.Name,
				signature  = strings.to_string(b),
				doc        = doc,
				filepath   = fp,
				name_span  = d.NameSpan,
				full_span  = d.Span,
				owner_qkey = q,
				pkg_id     = unit.id,
				is_private = d.IsPrivate,
			})
			append(&ifile.owner_spans, EnclosingOwnerSpan{span = d.Span, owner_qkey = q, pkg_id = unit.id})
			for ec in d.Cases {
				psums := build_param_summaries(ec.Params, arena, false)
				cb := strings.builder_make(arena)
				strings.write_string(&cb, "case ")
				strings.write_string(&cb, ec.Name)
				if ec.HasParens || len(ec.Params) > 0 {
					strings.write_byte(&cb, '(')
					for ps, idx in psums {
						if idx > 0 do strings.write_string(&cb, ", ")
						strings.write_string(&cb, ps.label)
					}
					strings.write_byte(&cb, ')')
				}
				strings.write_string(&cb, ": ")
				strings.write_string(&cb, d.Name)
				format_type_params_list(d.TypeParams, &cb)
				cdoc := extract_leading_doc_comment(li, ec.Span.start, arena)
				register_sym_def(snap, ifile, SymDef{
					id         = sym_id_enum_case(q, ec.Name, arena),
					kind       = .EnumCase,
					name       = ec.Name,
					type_str   = d.Name,
					signature  = strings.to_string(cb),
					doc        = cdoc,
					filepath   = fp,
					name_span  = ec.NameSpan,
					full_span  = ec.Span,
					owner_qkey = q,
					pkg_id     = unit.id,
					params     = psums,
				})
			}
			en_fs := make_func_scope(arena, unit.id, fp, &ifile.imports, "", "", q, true)
			register_owner_fields_and_methods(snap, c, ifile, &en_fs, q, unit.id, d.Fields, d.Methods, arena)

		case ast.StTypeAliasDecl:
			q := pkg_qual(unit.id, d.Name, arena)
			tstr := format_clean_type(d.Target, arena)
			b := strings.builder_make(arena)
			if d.IsPrivate do strings.write_string(&b, "private ")
			strings.write_string(&b, "type ")
			strings.write_string(&b, d.Name)
			format_type_params_list(d.TypeParams, &b)
			strings.write_string(&b, " = ")
			strings.write_string(&b, tstr)
			doc := extract_leading_doc_comment(li, d.Span.start, arena)
			register_sym_def(snap, ifile, SymDef{
				id         = sym_id_type_alias(q, arena),
				kind       = .TypeAlias,
				name       = d.Name,
				type_str   = tstr,
				signature  = strings.to_string(b),
				doc        = doc,
				filepath   = fp,
				name_span  = d.NameSpan,
				full_span  = d.Span,
				pkg_id     = unit.id,
				is_private = d.IsPrivate,
			})

		case ast.StMethodDecl:
			q := pkg_qual(unit.id, d.Name, arena)
			inf_ret := ""
			if d.ReturnType == nil && d.Body != nil {
				if rt := infer_lsp_expr_type(c, &file_fs, nil, d.Body); rt != nil {
					inf_ret = format_clean_type(rt, arena)
				}
			}
			sig, rstr, psums := format_method_signature(d, arena, inf_ret)
			doc := extract_leading_doc_comment(li, d.Span.start, arena)
			register_sym_def(snap, ifile, SymDef{
				id         = sym_id_top_func(q, arena),
				kind       = .Function,
				name       = d.Name,
				type_str   = rstr,
				signature  = sig,
				doc        = doc,
				filepath   = fp,
				name_span  = d.NameSpan,
				full_span  = d.Span,
				pkg_id     = unit.id,
				is_private = d.IsPrivate,
				is_test    = d.IsTest,
				test_label = d.TestLabel,
				params     = psums,
			})

		case ast.StFieldDecl:
			if d.Name != "" && d.Name != "$error" {
				q := pkg_qual(unit.id, d.Name, arena)
				eff_t := d.Type if d.Type != nil else infer_lsp_expr_type(c, &file_fs, nil, d.Init)
				tstr := format_clean_type(eff_t, arena)
				kw := "var" if d.IsVar else "val"
				priv := "private " if d.IsPrivate else ""
				sig := fmt.aprintf("%s%s %s: %s", priv, kw, d.Name, tstr, allocator = arena)
				doc := extract_leading_doc_comment(li, d.Span.start, arena)
				register_sym_def(snap, ifile, SymDef{
					id         = sym_id_top_var(q, arena),
					kind       = .Field,
					name       = d.Name,
					type_str   = tstr,
					signature  = sig,
					doc        = doc,
					filepath   = fp,
					name_span  = d.NameSpan,
					full_span  = d.Span,
					pkg_id     = unit.id,
					is_private = d.IsPrivate,
				})
			}

		case ast.StTopExpr:

		case ast.StExtensionDecl:
			recv_tstr := format_clean_type(d.SelfParam.Type, arena)
			for m in d.Methods {
				if m.Name == "" || m.Name == "$error" do continue
				sig, rstr, psums := format_method_signature(m, arena)
				doc := extract_leading_doc_comment(li, m.Span.start, arena)
				ext_id := fmt.aprintf("ext:%s:%d:%s", fp, m.NameSpan.start, m.Name, allocator = arena)
				register_sym_def(snap, ifile, SymDef{
					id         = ext_id,
					kind       = .Method,
					name       = m.Name,
					type_str   = rstr,
					signature  = fmt.aprintf("(extension on %s) %s", recv_tstr, sig, allocator = arena),
					doc        = doc,
					filepath   = fp,
					name_span  = m.NameSpan,
					full_span  = m.Span,
					pkg_id     = unit.id,
					is_private = d.IsPrivate || m.IsPrivate,
					params     = psums,
				})
			}
		}
	}
}

register_owner_fields_and_methods :: proc(
	snap: ^AnalysisSnapshot,
	c: ^StCompiler,
	ifile: ^IndexedFile,
	owner_fs: ^FuncScope,
	owner_qkey: string,
	pkg_id: string,
	fields: []ast.StFieldDecl,
	methods: []ast.StMethodDecl,
	arena: mem.Allocator,
) {
	li := ifile.line_index
	fp := ifile.filepath
	for f in fields {
		if f.Name == "" || f.Name == "$error" do continue
		eff_t := f.Type if f.Type != nil else infer_lsp_expr_type(c, owner_fs, nil, f.Init)
		tstr := format_clean_type(eff_t, arena)
		kw := "var" if f.IsVar else "val"
		priv := "private " if f.IsPrivate else ""
		sig := fmt.aprintf("%s%s %s: %s", priv, kw, f.Name, tstr, allocator = arena)
		doc := extract_leading_doc_comment(li, f.Span.start, arena)
		register_sym_def(snap, ifile, SymDef{
			id         = sym_id_member(owner_qkey, f.Name, arena),
			kind       = .Field,
			name       = f.Name,
			type_str   = tstr,
			signature  = sig,
			doc        = doc,
			filepath   = fp,
			name_span  = f.NameSpan,
			full_span  = f.Span,
			owner_qkey = owner_qkey,
			pkg_id     = pkg_id,
			is_private = f.IsPrivate,
		})
	}
	for m in methods {
		if m.Name == "" || m.Name == "$error" do continue
		inf_ret := ""
		if m.ReturnType == nil && m.Body != nil {
			m_fs := make_func_scope(arena, pkg_id, fp, &ifile.imports, owner_fs.enclosing_class, owner_fs.enclosing_object, owner_fs.enclosing_enum, true)
			for p in m.Params {
				_ = bind_local(&m_fs, p.Name, p.IsVar, false, infer_static_type_qkey(c, &m_fs, p.Type, nil), p.Type)
			}
			if rt := infer_lsp_expr_type(c, &m_fs, nil, m.Body); rt != nil {
				inf_ret = format_clean_type(rt, arena)
			}
		}
		sig, rstr, psums := format_method_signature(m, arena, inf_ret)
		doc := extract_leading_doc_comment(li, m.Span.start, arena)
		register_sym_def(snap, ifile, SymDef{
			id         = sym_id_member(owner_qkey, m.Name, arena),
			kind       = .Method,
			name       = m.Name,
			type_str   = rstr,
			signature  = sig,
			doc        = doc,
			filepath   = fp,
			name_span  = m.NameSpan,
			full_span  = m.Span,
			owner_qkey = owner_qkey,
			pkg_id     = pkg_id,
			is_private = m.IsPrivate,
			is_test    = m.IsTest,
			test_label = m.TestLabel,
			params     = psums,
		})
	}
}

// ============================================================================
// Enhanced LSP Type Inference (including member fields, methods & stdlib returns)
// ============================================================================

lookup_sem_local :: proc(ctx: ^IndexWalkCtx, name: string) -> (LocalSemBinding, bool) {
	if ctx == nil do return {}, false
	for idx := len(ctx.local_stack) - 1; idx >= 0; idx -= 1 {
		if b, ok := ctx.local_stack[idx][name]; ok {
			return b, true
		}
	}
	return {}, false
}

push_sem_scope :: proc(ctx: ^IndexWalkCtx, scope_end_byte: int) {
	append(&ctx.local_stack, make(map[string]LocalSemBinding, allocator = ctx.arena))
	append(&ctx.scope_end_stack, scope_end_byte)
}

pop_sem_scope :: proc(ctx: ^IndexWalkCtx) {
	if len(ctx.local_stack) > 0 {
		resize(&ctx.local_stack, len(ctx.local_stack) - 1)
	}
	if len(ctx.scope_end_stack) > 0 {
		resize(&ctx.scope_end_stack, len(ctx.scope_end_stack) - 1)
	}
}

bind_sem_local :: proc(
	ctx: ^IndexWalkCtx,
	name: string,
	name_span: ast.ByteSpan,
	full_span: ast.ByteSpan,
	t: ^ast.StType,
	is_var: bool,
	is_param: bool,
	visible_from: int,
) -> string {
	if name == "" || name == "_" || name == "$error" || strings.has_prefix(name, "$ph") {
		return ""
	}
	tstr := format_clean_type(t, ctx.arena)
	def_id := sym_id_local(ctx.ifile.filepath, name_span.start, name, ctx.arena)
	kw := "param" if is_param else ("var" if is_var else "val")
	sig := fmt.aprintf("%s: %s", name, tstr, allocator = ctx.arena) if is_param else fmt.aprintf("%s %s: %s", kw, name, tstr, allocator = ctx.arena)

	register_sym_def(ctx.snap, ctx.ifile, SymDef{
		id        = def_id,
		kind      = .Param if is_param else (.LocalVar if is_var else .LocalVal),
		name      = name,
		type_str  = tstr,
		signature = sig,
		filepath  = ctx.ifile.filepath,
		name_span = name_span,
		full_span = full_span if full_span.end >= full_span.start && full_span.end > 0 else name_span,
		pkg_id    = ctx.ifile.pkg_id,
	})

	if len(ctx.local_stack) > 0 {
		ctx.local_stack[len(ctx.local_stack) - 1][name] = LocalSemBinding{
			def_id   = def_id,
			type_val = t,
			type_str = tstr,
			is_var   = is_var,
		}
	}
	vis_until := ctx.scope_end_stack[len(ctx.scope_end_stack) - 1] if len(ctx.scope_end_stack) > 0 else len(ctx.ifile.line_index.source)
	append(&ctx.ifile.scope_vars, ScopeVarEntry{
		name          = name,
		type_str      = tstr,
		raw_type      = t,
		def_id        = def_id,
		signature     = sig,
		is_var        = is_var,
		is_param      = is_param,
		visible_from  = visible_from,
		visible_until = vis_until,
	})
	_ = bind_local(ctx.fs, name, is_var, false, infer_static_type_qkey(ctx.c, ctx.fs, t, nil), t)
	return def_id
}

parse_simple_stdlib_ret_type :: proc(ret_str: string, recv_type: ^ast.StType, arena: mem.Allocator) -> ^ast.StType {
	if ret_str == "" || ret_str == "Any" do return nil
	elem_t: ^ast.StType = nil
	val_t: ^ast.StType = nil
	if recv_type != nil {
		if nt, is_nt := recv_type^.(ast.StNamedType); is_nt {
			if len(nt.TypeArgs) >= 1 do elem_t = nt.TypeArgs[0]
			if len(nt.TypeArgs) >= 2 do val_t = nt.TypeArgs[1]
		}
	}
	if ret_str == "T" do return elem_t
	if ret_str == "V" do return val_t
	if brk := strings.index_byte(ret_str, '['); brk > 0 && strings.has_suffix(ret_str, "]") {
		head := ret_str[:brk]
		inner := ret_str[brk + 1 : len(ret_str) - 1]
		if comma := strings.index_byte(inner, ','); comma < 0 {
			arg := parse_simple_stdlib_ret_type(strings.trim_space(inner), recv_type, arena)
			if arg != nil {
				targs := make([]^ast.StType, 1, arena)
				targs[0] = arg
				return make_named_type(head, targs, arena)
			}
			return make_named_type(head, nil, arena)
		} else {
			a1 := parse_simple_stdlib_ret_type(strings.trim_space(inner[:comma]), recv_type, arena)
			a2 := parse_simple_stdlib_ret_type(strings.trim_space(inner[comma + 1:]), recv_type, arena)
			targs := make([]^ast.StType, 2, arena)
			targs[0] = a1 if a1 != nil else make_named_type("Any", nil, arena)
			targs[1] = a2 if a2 != nil else make_named_type("Any", nil, arena)
			return make_named_type(head, targs, arena)
		}
	}
	if strings.contains(ret_str, "|") || strings.contains(ret_str, "(") {
		return nil
	}
	return make_named_type(ret_str, nil, arena)
}

resolve_owner_field_type :: proc(c: ^StCompiler, owner_qkey: string, field_name: string) -> (^ast.StType, bool) {
	if cls, is_cls := c.classes[owner_qkey]; is_cls {
		for p in cls.Params {
			if p.Name == field_name {
				return p.Type, true
			}
		}
		for f in cls.Fields {
			if f.Name == field_name {
				return f.Type, true
			}
		}
		if tf, ok := find_field_in_traits(c, cls, owner_qkey, field_name); ok {
			return tf.Type, true
		}
	}
	if rt, is_tr := c.traits[owner_qkey]; is_tr {
		for f in rt.decl.Fields {
			if f.Name == field_name do return f.Type, true
		}
	}
	if obj, is_obj := c.objects[owner_qkey]; is_obj {
		for f in obj.Fields {
			if f.Name == field_name do return f.Type, true
		}
	}
	if en, is_en := c.enum_decls[owner_qkey]; is_en {
		for f in en.Fields {
			if f.Name == field_name do return f.Type, true
		}
	}
	return nil, false
}

resolve_type_to_user_qkey :: proc(c: ^StCompiler, fs: ^FuncScope, t: ^ast.StType) -> string {
	if t == nil do return ""
	resolved := resolve_type_alias(c, fs.pkg_id, fs.file_imports, t)
	if resolved == nil do return ""
	nt, is_nt := resolved^.(ast.StNamedType)
	if !is_nt do return ""
	if _, ok := c.classes[nt.Name]; ok do return nt.Name
	if _, ok := c.traits[nt.Name]; ok do return nt.Name
	if _, ok := c.objects[nt.Name]; ok do return nt.Name
	if _, ok := c.enum_decls[nt.Name]; ok do return nt.Name
	return infer_static_type_qkey(c, fs, resolved, nil)
}

resolve_ident_as_stdlib_module :: proc(c: ^StCompiler, fs: ^FuncScope, name: string) -> (string, bool) {
	if is_shadowed(c, fs, name) do return "", false
	if fs.file_imports != nil {
		if sel, ok := fs.file_imports.selective_syms[name]; ok && sel.pkg_id == "$builtin$" {
			return sel.orig_name, true
		}
	}
	if _, ok := lookup_stdlib_module_doc(name); ok {
		// Ensure no user class/object/enum in scope has this name
		if _, is_c := resolve_pkg_class(c, fs, name); is_c do return "", false
		if _, is_o := resolve_pkg_object(c, fs, name); is_o do return "", false
		if _, _, is_e := resolve_pkg_enum(c, fs, name); is_e do return "", false
		return name, true
	}
	return "", false
}

infer_lsp_expr_type :: proc(c: ^StCompiler, fs: ^FuncScope, ctx: ^IndexWalkCtx, expr: ^ast.StExpr) -> ^ast.StType {
	if expr == nil do return nil

	#partial switch e in expr^ {
	case ast.StIdent:
		if e.Name == "$error" do return nil
		if e.Name == "this" {
			owner := fs.enclosing_class
			if owner == "" do owner = fs.enclosing_object
			if owner == "" do owner = fs.enclosing_enum
			if owner != "" do return make_named_type(owner, nil, c.arena)
		}
		if lb, ok := lookup_sem_local(ctx, e.Name); ok && lb.type_val != nil {
			return lb.type_val
		}
		if fs.has_this {
			owner := fs.enclosing_class
			if owner == "" do owner = fs.enclosing_object
			if owner == "" do owner = fs.enclosing_enum
			if owner != "" {
				if ft, ok := resolve_owner_field_type(c, owner, e.Name); ok && ft != nil {
					return ft
				}
				if md, _, ok_m := find_method_on_qtype(c, owner, e.Name); ok_m && !md.HasParens && md.ReturnType != nil {
					return md.ReturnType
				}
			}
		}
		if qvar, vd, ok := resolve_pkg_var(c, fs, e.Name); ok {
			if vd.Type != nil do return vd.Type
			if site, has_s := c.decl_sites[qvar]; has_s {
				s_fs := make_func_scope(c.arena, site.pkg_id, site.filepath, site.file_imports, "", "", "", false)
				return infer_concrete_expr_type(c, &s_fs, vd.Init)
			}
		}
		if qobj, ok := resolve_pkg_object(c, fs, e.Name); ok {
			return make_named_type(qobj, nil, c.arena)
		}
		if e.Name == "None" {
			return make_named_type("Option", nil, c.arena)
		}
		if e.Name == "Nil" {
			return make_named_type("List", nil, c.arena)
		}
		if mod_name, is_mod := resolve_ident_as_stdlib_module(c, fs, e.Name); is_mod {
			switch mod_name {
			case "StdIn", "StdOut", "StdErr", "Console":
				return make_named_type(mod_name, nil, c.arena)
			}
		}

	case ast.StBinary:
		switch e.Op {
		case "==", "!=", "<", "<=", ">", ">=", "&&", "||":
			return make_named_type("Boolean", nil, c.arena)
		case "+", "-", "*", "/", "%":
			lt := infer_lsp_expr_type(c, fs, ctx, e.Left)
			rt := infer_lsp_expr_type(c, fs, ctx, e.Right)
			if lt != nil {
				if lnt, ok := lt^.(ast.StNamedType); ok && (lnt.Name == "String" || lnt.Name == "Double") {
					return lt
				}
			}
			if rt != nil {
				if rnt, ok := rt^.(ast.StNamedType); ok && (rnt.Name == "String" || rnt.Name == "Double") {
					return rt
				}
			}
			if lt != nil do return lt
			return rt
		case "::":
			rt := infer_lsp_expr_type(c, fs, ctx, e.Right)
			if rt != nil do return rt
			lt := infer_lsp_expr_type(c, fs, ctx, e.Left)
			if lt != nil {
				targs := make([]^ast.StType, 1, c.arena)
				targs[0] = lt
				return make_named_type("List", targs, c.arena)
			}
		}

	case ast.StUnary:
		if e.Op == "!" do return make_named_type("Boolean", nil, c.arena)
		return infer_lsp_expr_type(c, fs, ctx, e.Operand)

	case ast.StTry:
		ot := infer_lsp_expr_type(c, fs, ctx, e.Operand)
		if ot != nil {
			ot_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, ot)
			if ot_r != nil {
				if nt, is_nt := ot_r^.(ast.StNamedType); is_nt && len(nt.TypeArgs) >= 1 {
					head := clean_qkey_display(nt.Name)
					if head == "Option" || head == "Result" {
						return nt.TypeArgs[0]
					}
				}
			}
		}

	case ast.StMember:
		if e.Member == "" do return nil
		if id, is_id := e.Object^.(ast.StIdent); is_id {
			if tpkg, is_pkg := resolve_import_alias(c, fs, id.Name); is_pkg {
				q := pkg_qual(tpkg, e.Member, c.arena)
				if vd, is_tv := c.top_vars[q]; is_tv && vd.Type != nil {
					return qualify_def_site_type(c, c.decl_sites[q], vd.Type)
				}
				if _, is_obj := c.objects[q]; is_obj {
					return make_named_type(q, nil, c.arena)
				}
			}
			if mod_name, is_mod := resolve_ident_as_stdlib_module(c, fs, id.Name); is_mod {
				if mod_name == "Option" && e.Member == "None" {
					return make_named_type("Option", nil, c.arena)
				}
				if minfo, ok := lookup_stdlib_module_member(mod_name, e.Member); ok && (!minfo.is_method || minfo.params == "()") {
					return parse_simple_stdlib_ret_type(minfo.ret_type, nil, c.arena)
				}
			}
			if !is_shadowed(c, fs, id.Name) {
				if qen, emap, is_en := resolve_pkg_enum(c, fs, id.Name); is_en {
					if _, has_c := emap[e.Member]; has_c {
						return make_named_type(qen, nil, c.arena)
					}
				}
				if qobj, is_obj := resolve_pkg_object(c, fs, id.Name); is_obj {
					if ft, ok := resolve_owner_field_type(c, qobj, e.Member); ok && ft != nil {
						return qualify_def_site_type(c, c.decl_sites[qobj], ft)
					}
					if md, msite, ok_m := find_method_on_qtype(c, qobj, e.Member); ok_m && !md.HasParens && md.ReturnType != nil {
						return qualify_def_site_type(c, msite, md.ReturnType)
					}
				}
			}
		}
		recv_t := infer_lsp_expr_type(c, fs, ctx, e.Object)
		if recv_t != nil {
			if qk := resolve_type_to_user_qkey(c, fs, recv_t); qk != "" {
				if ft, ok := resolve_owner_field_type(c, qk, e.Member); ok && ft != nil {
					return qualify_def_site_type(c, c.decl_sites[qk], ft)
				}
				if md, msite, ok_m := find_method_on_qtype(c, qk, e.Member); ok_m && !md.HasParens && md.ReturnType != nil {
					return qualify_def_site_type(c, msite, md.ReturnType)
				}
			}
			resolved_recv := resolve_type_alias(c, fs.pkg_id, fs.file_imports, recv_t)
			if resolved_recv != nil {
				if rnt, is_nt := resolved_recv^.(ast.StNamedType); is_nt {
					head := clean_qkey_display(rnt.Name)
					if minfo, ok := lookup_stdlib_instance_member(head, e.Member); ok && !minfo.is_method {
						return parse_simple_stdlib_ret_type(minfo.ret_type, resolved_recv, c.arena)
					}
				}
			}
		}

	case ast.StCall:
		if id, is_id := e.Callee^.(ast.StIdent); is_id {
			switch id.Name {
			case "List", "Array", "Set", "MutableSet", "ArrayBuffer", "Deque", "PriorityQueue", "Iterator", "View":
				out_name := "Iterator" if id.Name == "View" else id.Name
				if len(e.TypeArgs) == 1 {
					return make_named_type(out_name, e.TypeArgs, c.arena)
				}
				if len(e.Args) > 0 {
					if elem_t := infer_lsp_expr_type(c, fs, ctx, e.Args[0]); elem_t != nil {
						targs := make([]^ast.StType, 1, c.arena)
						targs[0] = elem_t
						return make_named_type(out_name, targs, c.arena)
					}
				}
				return make_named_type(out_name, nil, c.arena)
			case "Some":
				if len(e.TypeArgs) == 1 {
					return make_named_type("Option", e.TypeArgs, c.arena)
				}
				if len(e.Args) == 1 {
					if elem_t := infer_lsp_expr_type(c, fs, ctx, e.Args[0]); elem_t != nil {
						targs := make([]^ast.StType, 1, c.arena)
						targs[0] = elem_t
						return make_named_type("Option", targs, c.arena)
					}
				}
				return make_named_type("Option", nil, c.arena)
			case "StringBuilder", "MutableMap", "Map":
				if (id.Name == "Map" || id.Name == "MutableMap") && len(e.TypeArgs) == 0 && len(e.Args) > 0 {
					if elem_t := infer_lsp_expr_type(c, fs, ctx, e.Args[0]); elem_t != nil {
						if tup, is_tup := elem_t^.(ast.StTupleType); is_tup && len(tup.ElemTypes) == 2 {
							return make_named_type(id.Name, tup.ElemTypes, c.arena)
						}
					}
				}
				return make_named_type(id.Name, e.TypeArgs, c.arena)
			case "Ok", "Err":
				return make_named_type("Result", e.TypeArgs, c.arena)
			case "assertSome":
				if len(e.TypeArgs) == 1 do return e.TypeArgs[0]
				if len(e.Args) >= 1 {
					if ot := infer_lsp_expr_type(c, fs, ctx, e.Args[0]); ot != nil {
						if ot_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, ot); ot_r != nil {
							if nt, is_nt := ot_r^.(ast.StNamedType); is_nt && clean_qkey_display(nt.Name) == "Option" && len(nt.TypeArgs) >= 1 {
								return nt.TypeArgs[0]
							}
						}
					}
				}
			case "assertOk", "assertErr":
				if len(e.TypeArgs) >= 1 && id.Name == "assertOk" do return e.TypeArgs[0]
				if len(e.TypeArgs) >= 2 && id.Name == "assertErr" do return e.TypeArgs[1]
				if len(e.Args) >= 1 {
					if rt := infer_lsp_expr_type(c, fs, ctx, e.Args[0]); rt != nil {
						if rt_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, rt); rt_r != nil {
							if nt, is_nt := rt_r^.(ast.StNamedType); is_nt && clean_qkey_display(nt.Name) == "Result" {
								if id.Name == "assertOk" && len(nt.TypeArgs) >= 1 do return nt.TypeArgs[0]
								if id.Name == "assertErr" && len(nt.TypeArgs) >= 2 do return nt.TypeArgs[1]
							}
						}
					}
				}
			}
			if mod_name, is_mod := resolve_ident_as_stdlib_module(c, fs, id.Name); is_mod {
				switch mod_name {
				case "File":
					rargs := make([]^ast.StType, 2, c.arena)
					rargs[0] = make_named_type("File", nil, c.arena)
					rargs[1] = make_named_type("IoError", nil, c.arena)
					return make_named_type("Result", rargs, c.arena)
				case "DateTime":
					rargs := make([]^ast.StType, 2, c.arena)
					rargs[0] = make_named_type("DateTime", nil, c.arena)
					rargs[1] = make_named_type("String", nil, c.arena)
					return make_named_type("Result", rargs, c.arena)
				case "Task", "Future":
					if len(e.TypeArgs) == 1 do return make_named_type("Future", e.TypeArgs, c.arena)
					if len(e.Args) == 1 {
						if ft := infer_lsp_expr_type(c, fs, ctx, e.Args[0]); ft != nil {
							if fn_t, is_fn := ft^.(ast.StFuncType); is_fn && fn_t.ReturnType != nil {
								targs := make([]^ast.StType, 1, c.arena)
								targs[0] = fn_t.ReturnType
								return make_named_type("Future", targs, c.arena)
							}
						}
					}
					return make_named_type("Future", nil, c.arena)
				case "Channel", "Ordering":
					return make_named_type(mod_name, e.TypeArgs, c.arena)
				case "CliSpec", "CPtr", "Bytes", "Regex", "ULong", "Duration", "Json",
				     "HttpResponse", "TarEntry", "ZipEntry", "Mutex", "AtomicInt":
					return make_named_type(mod_name, nil, c.arena)
				}
			}
			if fs.has_this {
				owner := fs.enclosing_class
				if owner == "" do owner = fs.enclosing_object
				if owner == "" do owner = fs.enclosing_enum
				if owner != "" {
					if md, _, ok_m := find_method_on_qtype(c, owner, id.Name); ok_m && md.ReturnType != nil {
						return md.ReturnType
					}
				}
			}
			if qfn, md, is_tf := resolve_pkg_func(c, fs, id.Name); is_tf && md.ReturnType != nil {
				return qualify_def_site_type(c, c.decl_sites[qfn], md.ReturnType)
			}
			if pinfo, ok_p := lookup_prelude_function(id.Name); ok_p {
				if t := parse_simple_stdlib_ret_type(pinfo.ret_type, nil, c.arena); t != nil {
					return t
				}
			}
		} else if mc, is_mem := e.Callee^.(ast.StMember); is_mem {
			if id, is_id := mc.Object^.(ast.StIdent); is_id {
				if tpkg, is_pkg := resolve_import_alias(c, fs, id.Name); is_pkg {
					q := pkg_qual(tpkg, mc.Member, c.arena)
					if _, is_cls := c.classes[q]; is_cls {
						return make_named_type(q, e.TypeArgs, c.arena)
					}
					if md, is_tf := c.top_funcs[q]; is_tf && md.ReturnType != nil {
						return qualify_def_site_type(c, c.decl_sites[q], md.ReturnType)
					}
				}
				if mod_name, is_mod := resolve_ident_as_stdlib_module(c, fs, id.Name); is_mod {
					if mod_name == "Option" && mc.Member == "Some" && len(e.Args) == 1 {
						if elem_t := infer_lsp_expr_type(c, fs, ctx, e.Args[0]); elem_t != nil {
							targs := make([]^ast.StType, 1, c.arena)
							targs[0] = elem_t
							return make_named_type("Option", targs, c.arena)
						}
						return make_named_type("Option", e.TypeArgs, c.arena)
					}
					if mod_name == "Result" && (mc.Member == "Ok" || mc.Member == "Err") && len(e.Args) == 1 {
						return make_named_type("Result", e.TypeArgs, c.arena)
					}
					if minfo, ok := lookup_stdlib_module_member(mod_name, mc.Member); ok {
						if minfo.ret_type == "Any" {
							return make_named_type(mod_name, e.TypeArgs, c.arena)
						}
						return parse_simple_stdlib_ret_type(minfo.ret_type, nil, c.arena)
					}
				}
				if !is_shadowed(c, fs, id.Name) {
					if qobj, is_obj := resolve_pkg_object(c, fs, id.Name); is_obj {
						if md, msite, ok_m := find_method_on_qtype(c, qobj, mc.Member); ok_m && md.ReturnType != nil {
							return qualify_def_site_type(c, msite, md.ReturnType)
						}
					}
				}
			}
			recv_t := infer_lsp_expr_type(c, fs, ctx, mc.Object)
			if recv_t != nil {
				if mc.Member == "copy" do return recv_t
				if qk := resolve_type_to_user_qkey(c, fs, recv_t); qk != "" {
					if md, msite, ok_m := find_method_on_qtype(c, qk, mc.Member); ok_m && md.ReturnType != nil {
						return qualify_def_site_type(c, msite, md.ReturnType)
					}
				}
				resolved_recv := resolve_type_alias(c, fs.pkg_id, fs.file_imports, recv_t)
				if resolved_recv != nil {
					if rnt, is_nt := resolved_recv^.(ast.StNamedType); is_nt {
						head := clean_qkey_display(rnt.Name)
						if minfo, ok := lookup_stdlib_instance_member(head, mc.Member); ok {
							return parse_simple_stdlib_ret_type(minfo.ret_type, resolved_recv, c.arena)
						}
					}
				}
			}
		}

	case ast.StIf:
		th := infer_lsp_expr_type(c, fs, ctx, e.ThenBranch)
		if th != nil do return th
		return infer_lsp_expr_type(c, fs, ctx, e.ElseBranch)

	case ast.StTypeAscription:
		return resolve_type_alias(c, fs.pkg_id, fs.file_imports, e.Type)

	case ast.StMatch:
		for mc in e.Cases {
			bt := infer_lsp_expr_type(c, fs, ctx, mc.Body)
			if bt != nil do return bt
		}

	case ast.StFor:
		if !e.IsYield do return make_named_type("Unit", nil, c.arena)
		bt := infer_lsp_expr_type(c, fs, ctx, e.Body)
		if bt != nil {
			targs := make([]^ast.StType, 1, c.arena)
			targs[0] = bt
			return make_named_type("List", targs, c.arena)
		}
	}

	return infer_concrete_expr_type(c, fs, expr, false)
}

// ============================================================================
// Pass B: Semantic Reference, Scope, Dot-Site, and Signature-Help Indexing
// ============================================================================

walk_file_semantics :: proc(
	snap: ^AnalysisSnapshot,
	c: ^StCompiler,
	unit: ^PackageUnit,
	ifile: ^IndexedFile,
	arena: mem.Allocator,
) {
	file_fs := make_func_scope(arena, unit.id, ifile.filepath, &ifile.imports, "", "", "", false)
	ctx := IndexWalkCtx{
		snap            = snap,
		c               = c,
		ifile           = ifile,
		fs              = &file_fs,
		local_stack     = make([dynamic]map[string]LocalSemBinding, 0, arena),
		scope_end_stack = make([dynamic]int, 0, arena),
		arena           = arena,
	}
	push_sem_scope(&ctx, len(ifile.line_index.source))
	defer pop_sem_scope(&ctx)

	// Index selective imports
	for imp in ifile.prog.Imports {
		if mdoc, is_std := lookup_import_module_doc(imp.Path); is_std {
			if imp.PathSpan.end > imp.PathSpan.start {
				append(&ifile.refs, SymRef{
					span      = imp.PathSpan,
					hover_sig = mdoc.signature,
					hover_doc = mdoc.doc,
				})
			}
		}
		for sel in imp.Selectors {
			if sel.IsWildcard || sel.Span.end <= sel.Span.start do continue
			if ssym, ok := ifile.imports.selective_syms[sel.LocalName]; ok && ssym.pkg_id != "$builtin$" {
				q := pkg_qual(ssym.pkg_id, ssym.orig_name, arena)
				if tid := find_top_sym_id(snap, q, arena); tid != "" {
					append(&ifile.refs, SymRef{span = sel.Span, target_id = tid})
				}
			}
		}
	}

	for decl in ifile.prog.Decls {
		switch d in decl {
		case ast.StClassDecl:
			q := pkg_qual(unit.id, d.Name, arena)
			cls_fs := make_func_scope(arena, unit.id, ifile.filepath, &ifile.imports, q, "", "", true)
			for tp in d.TypeParams do cls_fs.active_type_params[tp] = true
			saved_fs := ctx.fs
			ctx.fs = &cls_fs
			push_sem_scope(&ctx, d.Span.end)
			for p in d.Params {
				walk_type_refs(&ctx, p.Type)
				walk_expr(&ctx, p.Default)
				mem_id := sym_id_member(q, p.Name, arena)
				ctx.local_stack[len(ctx.local_stack) - 1][p.Name] = LocalSemBinding{
					def_id   = mem_id,
					type_val = p.Type,
					type_str = format_clean_type(p.Type, arena),
					is_var   = p.IsVar,
				}
				_ = bind_local(&cls_fs, p.Name, p.IsVar, false, infer_static_type_qkey(c, &cls_fs, p.Type, nil), p.Type)
			}
			for f in d.Fields {
				walk_type_refs(&ctx, f.Type)
				walk_expr(&ctx, f.Init)
			}
			for aux in d.AuxCtors {
				walk_method_decl(&ctx, aux)
			}
			for m in d.Methods {
				walk_method_decl(&ctx, m)
			}
			pop_sem_scope(&ctx)
			ctx.fs = saved_fs

		case ast.StTraitDecl:
			q := pkg_qual(unit.id, d.Name, arena)
			tr_fs := make_func_scope(arena, unit.id, ifile.filepath, &ifile.imports, q, "", "", true)
			for tp in d.TypeParams do tr_fs.active_type_params[tp] = true
			saved_fs := ctx.fs
			ctx.fs = &tr_fs
			push_sem_scope(&ctx, d.Span.end)
			for f in d.Fields {
				walk_type_refs(&ctx, f.Type)
				walk_expr(&ctx, f.Init)
			}
			for m in d.Methods {
				walk_method_decl(&ctx, m)
			}
			pop_sem_scope(&ctx)
			ctx.fs = saved_fs

		case ast.StObjectDecl:
			q := pkg_qual(unit.id, d.Name, arena)
			obj_fs := make_func_scope(arena, unit.id, ifile.filepath, &ifile.imports, "", q, "", true)
			saved_fs := ctx.fs
			ctx.fs = &obj_fs
			push_sem_scope(&ctx, d.Span.end)
			for f in d.Fields {
				walk_type_refs(&ctx, f.Type)
				walk_expr(&ctx, f.Init)
			}
			for m in d.Methods {
				walk_method_decl(&ctx, m)
			}
			pop_sem_scope(&ctx)
			ctx.fs = saved_fs

		case ast.StEnumDecl:
			q := pkg_qual(unit.id, d.Name, arena)
			en_fs := make_func_scope(arena, unit.id, ifile.filepath, &ifile.imports, "", "", q, true)
			for tp in d.TypeParams do en_fs.active_type_params[tp] = true
			saved_fs := ctx.fs
			ctx.fs = &en_fs
			push_sem_scope(&ctx, d.Span.end)
			for ec in d.Cases {
				for p in ec.Params {
					walk_type_refs(&ctx, p.Type)
				}
			}
			for f in d.Fields {
				walk_type_refs(&ctx, f.Type)
				walk_expr(&ctx, f.Init)
			}
			for m in d.Methods {
				walk_method_decl(&ctx, m)
			}
			pop_sem_scope(&ctx)
			ctx.fs = saved_fs

		case ast.StTypeAliasDecl:
			walk_type_refs(&ctx, d.Target)

		case ast.StMethodDecl:
			walk_method_decl(&ctx, d)

		case ast.StFieldDecl:
			walk_type_refs(&ctx, d.Type)
			walk_expr(&ctx, d.Init)

		case ast.StTopExpr:
			walk_expr(&ctx, d.Expr)

		case ast.StExtensionDecl:
			ext_fs := make_func_scope(arena, unit.id, ifile.filepath, &ifile.imports, "", "", "", false)
			register_type_params_and_bounds(&ext_fs, d.TypeParams, d.TypeBounds)
			saved_fs := ctx.fs
			ctx.fs = &ext_fs
			push_sem_scope(&ctx, d.Span.end)
			walk_type_refs(&ctx, d.SelfParam.Type)
			for tb in d.TypeBounds do walk_type_refs(&ctx, tb.Bound)
			_ = bind_sem_local(&ctx, d.SelfParam.Name, d.SelfParam.NameSpan, d.SelfParam.Span, d.SelfParam.Type, false, true, d.SelfParam.Span.end)
			for m in d.Methods {
				walk_method_decl(&ctx, m)
			}
			pop_sem_scope(&ctx)
			ctx.fs = saved_fs
		}
	}
}

lookup_import_module_doc :: proc(path: string) -> (StdModuleDoc, bool) {
	dotted := path
	if strings.index_byte(path, '/') >= 0 {
		dotted, _ = strings.replace_all(path, "/", ".", context.temp_allocator)
	}
	for m in STDLIB_IMPORT_MODULES {
		if m.name == dotted {
			return m, true
		}
	}
	return lookup_stdlib_module_doc(path)
}

find_top_sym_id :: proc(snap: ^AnalysisSnapshot, qkey: string, arena: mem.Allocator) -> string {
	candidates := [?]string{
		sym_id_class(qkey, arena),
		sym_id_trait(qkey, arena),
		sym_id_object(qkey, arena),
		sym_id_enum(qkey, arena),
		sym_id_type_alias(qkey, arena),
		sym_id_top_func(qkey, arena),
		sym_id_top_var(qkey, arena),
	}
	for cid in candidates {
		if _, ok := snap.defs[cid]; ok {
			return cid
		}
	}
	return ""
}

walk_method_decl :: proc(ctx: ^IndexWalkCtx, m: ast.StMethodDecl) {
	parent_fs := ctx.fs
	m_fs := make_func_scope(
		ctx.arena,
		parent_fs.pkg_id,
		parent_fs.filepath,
		parent_fs.file_imports,
		parent_fs.enclosing_class,
		parent_fs.enclosing_object,
		parent_fs.enclosing_enum,
		parent_fs.has_this,
	)
	for tp, v in parent_fs.active_type_params {
		if v do m_fs.active_type_params[tp] = true
	}
	for tp in m.TypeParams {
		m_fs.active_type_params[tp] = true
	}
	m_fs.return_type = m.ReturnType

	ctx.fs = &m_fs
	push_sem_scope(ctx, m.Span.end)
	defer {
		pop_sem_scope(ctx)
		ctx.fs = parent_fs
	}

	body_start := m.NameSpan.end
	for p in m.Params {
		if p.Span.end > body_start {
			body_start = p.Span.end
		}
	}

	for p in m.Params {
		walk_type_refs(ctx, p.Type)
		walk_expr(ctx, p.Default)
		eff_pt := param_effective_type(p, ctx.arena)
		_ = bind_sem_local(ctx, p.Name, p.NameSpan, p.Span, eff_pt, p.IsVar, true, body_start)
	}
	walk_type_refs(ctx, m.ReturnType)
	walk_expr(ctx, m.Body)
}

walk_type_refs :: proc(ctx: ^IndexWalkCtx, t: ^ast.StType) {
	if t == nil do return
	switch x in t^ {
	case ast.StNamedType:
		if x.NameSpan.end > x.NameSpan.start {
			resolve_and_record_type_ref(ctx, x.Name, x.NameSpan)
		}
		for ta in x.TypeArgs {
			walk_type_refs(ctx, ta)
		}
	case ast.StTupleType:
		for el in x.ElemTypes {
			walk_type_refs(ctx, el)
		}
	case ast.StFuncType:
		for pt in x.ParamTypes {
			walk_type_refs(ctx, pt)
		}
		walk_type_refs(ctx, x.ReturnType)
	}
}

resolve_and_record_type_ref :: proc(ctx: ^IndexWalkCtx, raw_name: string, span: ast.ByteSpan) {
	c := ctx.c
	fs := ctx.fs
	if dot := strings.index_byte(raw_name, '.'); dot > 0 {
		pkg_alias := raw_name[:dot]
		t_mem := raw_name[dot + 1:]
		if tpkg, is_p := resolve_import_alias(c, fs, pkg_alias); is_p {
			q := pkg_qual(tpkg, t_mem, ctx.arena)
			if tid := find_top_sym_id(ctx.snap, q, ctx.arena); tid != "" {
				append(&ctx.ifile.refs, SymRef{span = span, target_id = tid})
				return
			}
		}
	}
	if qcls, ok := resolve_pkg_class(c, fs, raw_name); ok {
		append(&ctx.ifile.refs, SymRef{span = span, target_id = sym_id_class(qcls, ctx.arena)})
		return
	}
	if qtr, ok := resolve_pkg_trait(c, fs.pkg_id, fs.file_imports, raw_name); ok {
		append(&ctx.ifile.refs, SymRef{span = span, target_id = sym_id_trait(qtr, ctx.arena)})
		return
	}
	if qen, _, ok := resolve_pkg_enum(c, fs, raw_name); ok {
		append(&ctx.ifile.refs, SymRef{span = span, target_id = sym_id_enum(qen, ctx.arena)})
		return
	}
	qta := pkg_qual(fs.pkg_id, raw_name, ctx.arena)
	if _, ok := c.type_alias_decls[qta]; ok {
		append(&ctx.ifile.refs, SymRef{span = span, target_id = sym_id_type_alias(qta, ctx.arena)})
		return
	}
	if mdoc, ok_m := lookup_stdlib_module_doc(raw_name); ok_m {
		append(&ctx.ifile.refs, SymRef{span = span, hover_sig = mdoc.signature, hover_doc = mdoc.doc, type_str = raw_name})
	} else if tdoc, ok_t := lookup_stdlib_type_doc(raw_name); ok_t {
		append(&ctx.ifile.refs, SymRef{span = span, hover_sig = tdoc.signature, hover_doc = tdoc.doc, type_str = raw_name})
	}
}

extract_sequence_elem_type :: proc(c: ^StCompiler, fs: ^FuncScope, coll_type: ^ast.StType, arena: mem.Allocator) -> ^ast.StType {
	if coll_type == nil do return nil
	rt := resolve_type_alias(c, fs.pkg_id, fs.file_imports, coll_type)
	if rt == nil do return nil
	if nt, is_nt := rt^.(ast.StNamedType); is_nt {
		head := clean_qkey_display(nt.Name)
		switch head {
		case "List", "Array", "ArrayBuffer", "Seq", "Deque", "PriorityQueue", "Set", "MutableSet", "Option", "Iterator", "View":
			if len(nt.TypeArgs) >= 1 do return nt.TypeArgs[0]
		case "Result":
			if len(nt.TypeArgs) >= 1 do return nt.TypeArgs[0]
		case "Map", "MutableMap":
			if len(nt.TypeArgs) == 2 {
				tup := new(ast.StType, arena)
				elems := make([]^ast.StType, 2, arena)
				elems[0] = nt.TypeArgs[0]
				elems[1] = nt.TypeArgs[1]
				tup^ = ast.StTupleType{ElemTypes = elems}
				return tup
			}
		case "String":
			return make_named_type("Char", nil, arena)
		case "Range":
			return make_named_type("Int", nil, arena)
		}
	}
	return nil
}

walk_pattern_bindings :: proc(ctx: ^IndexWalkCtx, pat: ast.StPattern, expected_t: ^ast.StType, visible_from: int, is_var: bool = false) {
	c := ctx.c
	fs := ctx.fs
	switch p in pat {
	case ast.StWildcardPattern:
		walk_type_refs(ctx, p.TypeFilter)
		eff_t := p.TypeFilter if p.TypeFilter != nil else expected_t
		if p.Name != "_" && p.Name != "" {
			_ = bind_sem_local(ctx, p.Name, p.NameSpan, p.NameSpan, eff_t, is_var, false, visible_from)
		}

	case ast.StVariantPattern:
		// Resolve enum case or case class for pattern hover / go-to-definition + field types
		sub_types: []^ast.StType = nil
		if p.EnumName != "" {
			if qen, emap, is_en := resolve_pkg_enum(c, fs, p.EnumName); is_en {
				if ec, has_c := emap[p.TagName]; has_c {
					if p.TagSpan.end > p.TagSpan.start {
						append(&ctx.ifile.refs, SymRef{span = p.TagSpan, target_id = sym_id_enum_case(qen, ec.Name, ctx.arena)})
					}
					sub_types = make([]^ast.StType, len(ec.Params), ctx.arena)
					for ep, idx in ec.Params do sub_types[idx] = ep.Type
				}
			} else if (p.EnumName == "Option" && p.TagName == "Some") || (p.EnumName == "Result" && p.TagName == "Ok") {
				if len(p.SubPatterns) == 1 && expected_t != nil {
					if nt, is_nt := expected_t^.(ast.StNamedType); is_nt && len(nt.TypeArgs) >= 1 {
						sub_types = make([]^ast.StType, 1, ctx.arena)
						sub_types[0] = nt.TypeArgs[0]
					}
				}
			} else if p.EnumName == "Result" && p.TagName == "Err" && len(p.SubPatterns) == 1 && expected_t != nil {
				if nt, is_nt := expected_t^.(ast.StNamedType); is_nt && len(nt.TypeArgs) >= 2 {
					sub_types = make([]^ast.StType, 1, ctx.arena)
					sub_types[0] = nt.TypeArgs[1]
				}
			} else if mod_name, is_mod := resolve_ident_as_stdlib_module(c, fs, p.EnumName); is_mod && len(p.SubPatterns) == 1 {
				switch mod_name {
				case "IoError", "NetError":
					sub_types = make([]^ast.StType, 1, ctx.arena)
					sub_types[0] = make_named_type("String", nil, ctx.arena)
				case "SeekFrom":
					sub_types = make([]^ast.StType, 1, ctx.arena)
					sub_types[0] = make_named_type("Int", nil, ctx.arena)
				case "Json":
					switch p.TagName {
					case "Bool":
						sub_types = make([]^ast.StType, 1, ctx.arena)
						sub_types[0] = make_named_type("Boolean", nil, ctx.arena)
					case "Num":
						sub_types = make([]^ast.StType, 1, ctx.arena)
						sub_types[0] = make_named_type("Double", nil, ctx.arena)
					case "Str":
						sub_types = make([]^ast.StType, 1, ctx.arena)
						sub_types[0] = make_named_type("String", nil, ctx.arena)
					case "Arr":
						la := make([]^ast.StType, 1, ctx.arena)
						la[0] = make_named_type("Json", nil, ctx.arena)
						sub_types = make([]^ast.StType, 1, ctx.arena)
						sub_types[0] = make_named_type("List", la, ctx.arena)
					case "Obj":
						ma := make([]^ast.StType, 2, ctx.arena)
						ma[0] = make_named_type("String", nil, ctx.arena)
						ma[1] = make_named_type("Json", nil, ctx.arena)
						sub_types = make([]^ast.StType, 1, ctx.arena)
						sub_types[0] = make_named_type("Map", ma, ctx.arena)
					}
				}
			}
		} else if qcls, is_cls := resolve_pkg_class(c, fs, p.TagName); is_cls {
			cls := c.classes[qcls]
			if p.TagSpan.end > p.TagSpan.start {
				append(&ctx.ifile.refs, SymRef{span = p.TagSpan, target_id = sym_id_class(qcls, ctx.arena)})
			}
			sub_types = make([]^ast.StType, len(cls.Params), ctx.arena)
			for cp, idx in cls.Params do sub_types[idx] = cp.Type
		} else if qen_imp, ec_imp, is_ec := resolve_imported_enum_case(c, fs, p.TagName); is_ec {
			if p.TagSpan.end > p.TagSpan.start {
				append(&ctx.ifile.refs, SymRef{span = p.TagSpan, target_id = sym_id_enum_case(qen_imp, ec_imp.Name, ctx.arena)})
			}
			sub_types = make([]^ast.StType, len(ec_imp.Params), ctx.arena)
			for ep, idx in ec_imp.Params do sub_types[idx] = ep.Type
		} else if (p.TagName == "Some" || p.TagName == "Ok") && len(p.SubPatterns) == 1 && expected_t != nil {
			if nt, is_nt := expected_t^.(ast.StNamedType); is_nt && len(nt.TypeArgs) >= 1 {
				sub_types = make([]^ast.StType, 1, ctx.arena)
				sub_types[0] = nt.TypeArgs[0]
			}
		} else if p.TagName == "Err" && len(p.SubPatterns) == 1 && expected_t != nil {
			if nt, is_nt := expected_t^.(ast.StNamedType); is_nt && len(nt.TypeArgs) >= 2 {
				sub_types = make([]^ast.StType, 1, ctx.arena)
				sub_types[0] = nt.TypeArgs[1]
			}
		} else {
			eff_tag := canonicalize_type_head(c, fs, p.TagName)
			if bfields, is_bcs := builtin_case_struct_field_types(eff_tag, ctx.arena); is_bcs {
				sub_types = bfields
			}
		}

		for sp, idx in p.SubPatterns {
			st: ^ast.StType = sub_types[idx] if idx < len(sub_types) else nil
			walk_pattern_bindings(ctx, sp, st, visible_from, is_var)
		}

	case ast.StTuplePattern:
		var_elems: []^ast.StType = nil
		if expected_t != nil {
			if tt, is_tt := expected_t^.(ast.StTupleType); is_tt {
				var_elems = tt.ElemTypes
			}
		}
		for sp, idx in p.Elems {
			st: ^ast.StType = var_elems[idx] if idx < len(var_elems) else nil
			walk_pattern_bindings(ctx, sp, st, visible_from, is_var)
		}

	case ast.StConsPattern:
		elem_t := extract_sequence_elem_type(c, fs, expected_t, ctx.arena)
		if p.Head != nil do walk_pattern_bindings(ctx, p.Head^, elem_t, visible_from, is_var)
		if p.Tail != nil do walk_pattern_bindings(ctx, p.Tail^, expected_t, visible_from, is_var)

	case ast.StListPattern:
		elem_t := extract_sequence_elem_type(c, fs, expected_t, ctx.arena)
		for sp in p.Elems {
			walk_pattern_bindings(ctx, sp, elem_t, visible_from, is_var)
		}

	case ast.StOrPattern:
		if p.Left != nil do walk_pattern_bindings(ctx, p.Left^, expected_t, visible_from, is_var)
		if p.Right != nil do walk_pattern_bindings(ctx, p.Right^, expected_t, visible_from, is_var)

	case ast.StLitPattern:
		walk_expr(ctx, p.Lit)
	}
}

current_enclosing_owner :: proc(fs: ^FuncScope) -> string {
	if fs.enclosing_class != "" do return fs.enclosing_class
	if fs.enclosing_object != "" do return fs.enclosing_object
	return fs.enclosing_enum
}

walk_expr :: proc(ctx: ^IndexWalkCtx, expr: ^ast.StExpr, lambda_param_hints: []^ast.StType = nil) {
	if expr == nil do return
	c := ctx.c
	fs := ctx.fs

	if fspan, has_fs := ast.node_full_span(expr); has_fs && fspan.end > fspan.start {
		if et := infer_lsp_expr_type(c, fs, ctx, expr); et != nil {
			append(&ctx.ifile.expr_types, ExprTypeSpan{
				span     = fspan,
				type_str = format_clean_type(et, ctx.arena),
			})
		}
	}

	#partial switch e in expr^ {
	case ast.StIdent:
		if e.Name == "" || e.Name == "_" || e.Name == "$error" || strings.has_prefix(e.Name, "$ph") {
			return
		}
		span, ok := ast.node_full_span(expr)
		if !ok || span.end <= span.start do return
		record_ident_ref(ctx, e.Name, span)

	case ast.StUnary:
		walk_expr(ctx, e.Operand)

	case ast.StTry:
		walk_expr(ctx, e.Operand)

	case ast.StBinary:
		walk_expr(ctx, e.Left)
		walk_expr(ctx, e.Right)

	case ast.StRange:
		walk_expr(ctx, e.Start)
		walk_expr(ctx, e.End)
		walk_expr(ctx, e.Step)

	case ast.StTupleExpr:
		for el in e.Elems {
			walk_expr(ctx, el)
		}

	case ast.StTypeAscription:
		walk_type_refs(ctx, e.Type)
		walk_expr(ctx, e.Expr)

	case ast.StNewArray:
		walk_type_refs(ctx, e.ElemType)
		walk_expr(ctx, e.Size)

	case ast.StAssign:
		walk_expr(ctx, e.Target)
		walk_expr(ctx, e.Value)

	case ast.StMember:
		walk_expr(ctx, e.Object)
		record_member_and_dot_site(ctx, e)

	case ast.StCall:
		for ta in e.TypeArgs {
			walk_type_refs(ctx, ta)
		}
		walk_call_expr(ctx, expr, e)

	case ast.StIf:
		walk_expr(ctx, e.Cond)
		walk_expr(ctx, e.ThenBranch)
		walk_expr(ctx, e.ElseBranch)

	case ast.StWhile:
		walk_expr(ctx, e.Cond)
		walk_expr(ctx, e.Body)

	case ast.StFor:
		fspan, _ := ast.node_full_span(expr)
		end_b := fspan.end if fspan.end > 0 else len(ctx.ifile.line_index.source)
		push_sem_scope(ctx, end_b)
		push_block_scope(fs, ctx.arena)
		defer {
			pop_block_scope(fs)
			pop_sem_scope(ctx)
		}
		for cl in e.Clauses {
			walk_expr(ctx, cl.Expr)
			switch cl.Kind {
			case .Generator:
				coll_t := infer_lsp_expr_type(c, fs, ctx, cl.Expr)
				elem_t := extract_sequence_elem_type(c, fs, coll_t, ctx.arena)
				if elem_t == nil && cl.Expr != nil {
					if _, is_rng := cl.Expr^.(ast.StRange); is_rng {
						elem_t = make_named_type("Int", nil, ctx.arena)
					}
				}
				if cl.Type != nil {
					elem_t = cl.Type
				}
				if cl.VarName != "" {
					_ = bind_sem_local(ctx, cl.VarName, cl.NameSpan, cl.NameSpan, elem_t, false, false, cl.NameSpan.end)
				} else if cl.Pattern != nil {
					p_end := fspan.start
					if ps, ok := ast.node_full_span(cl.Expr); ok do p_end = ps.end
					walk_pattern_bindings(ctx, cl.Pattern^, elem_t, p_end, false)
				}
			case .ValBind:
				val_t := cl.Type if cl.Type != nil else infer_lsp_expr_type(c, fs, ctx, cl.Expr)
				if cl.VarName != "" {
					_ = bind_sem_local(ctx, cl.VarName, cl.NameSpan, cl.NameSpan, val_t, false, false, cl.NameSpan.end)
				} else if cl.Pattern != nil {
					p_end := fspan.start
					if ps, ok := ast.node_full_span(cl.Expr); ok do p_end = ps.end
					walk_pattern_bindings(ctx, cl.Pattern^, val_t, p_end, false)
				}
			case .Guard:
			}
		}
		walk_expr(ctx, e.Body)

	case ast.StMatch:
		walk_expr(ctx, e.Scrutinee)
		scrut_t := infer_lsp_expr_type(c, fs, ctx, e.Scrutinee)
		mspan, _ := ast.node_full_span(expr)
		for mc in e.Cases {
			arm_end := mspan.end
			if mc.Body != nil {
				if bs, ok := ast.node_full_span(mc.Body); ok && bs.end > 0 {
					arm_end = bs.end
				}
			}
			push_sem_scope(ctx, arm_end)
			push_block_scope(fs, ctx.arena)
			vis_start := mc.Pos.byte_offset
			if mc.Body != nil {
				if bs, ok := ast.node_full_span(mc.Body); ok && bs.start > 0 {
					vis_start = bs.start
				}
			}
			walk_pattern_bindings(ctx, mc.Pattern, scrut_t, vis_start, false)
			walk_expr(ctx, mc.Guard)
			walk_expr(ctx, mc.Body)
			pop_block_scope(fs)
			pop_sem_scope(ctx)
		}

	case ast.StLambda:
		lspan, _ := ast.node_full_span(expr)
		end_b := lspan.end if lspan.end > 0 else len(ctx.ifile.line_index.source)
		push_sem_scope(ctx, end_b)
		push_block_scope(fs, ctx.arena)
		defer {
			pop_block_scope(fs)
			pop_sem_scope(ctx)
		}
		vis_from := lspan.start
		if e.Body != nil {
			if bs, ok := ast.node_full_span(e.Body); ok && bs.start > 0 {
				vis_from = bs.start
			}
		}
		for pname, idx in e.Params {
			pt: ^ast.StType = lambda_param_hints[idx] if idx < len(lambda_param_hints) else nil
			_ = bind_sem_local(ctx, pname, ast.ByteSpan{lspan.start, lspan.start}, lspan, pt, false, true, vis_from)
		}
		walk_expr(ctx, e.Body)

	case ast.StComptime:
		walk_expr(ctx, e.Body)

	case ast.StReturn:
		walk_expr(ctx, e.Value)

	case ast.StBlock:
		bspan, _ := ast.node_full_span(expr)
		end_b := bspan.end if bspan.end > 0 else len(ctx.ifile.line_index.source)
		push_sem_scope(ctx, end_b)
		push_block_scope(fs, ctx.arena)
		defer {
			pop_block_scope(fs)
			pop_sem_scope(ctx)
		}
		for st in e.Stmts {
			switch s in st {
			case ast.StValVarStmt:
				walk_type_refs(ctx, s.Type)
				walk_expr(ctx, s.Init)
				eff_t := s.Type if s.Type != nil else infer_lsp_expr_type(c, fs, ctx, s.Init)
				if s.Pattern != nil {
					walk_pattern_bindings(ctx, s.Pattern^, eff_t, s.Span.end, s.IsVar)
				} else {
					_ = bind_sem_local(ctx, s.Name, s.NameSpan, s.Span, eff_t, s.IsVar, false, s.Span.end)
				}
			case ast.StLocalDefStmt:
				sig, rstr, psums := format_method_signature(s.Method, ctx.arena)
				lid := sym_id_local(ctx.ifile.filepath, s.Method.NameSpan.start, s.Method.Name, ctx.arena)
				register_sym_def(ctx.snap, ctx.ifile, SymDef{
					id        = lid,
					kind      = .Function,
					name      = s.Method.Name,
					type_str  = rstr,
					signature = sig,
					filepath  = ctx.ifile.filepath,
					name_span = s.Method.NameSpan,
					full_span = s.Method.Span,
					pkg_id    = ctx.ifile.pkg_id,
					params    = psums,
				})
				if len(ctx.local_stack) > 0 {
					ctx.local_stack[len(ctx.local_stack) - 1][s.Method.Name] = LocalSemBinding{
						def_id   = lid,
						type_val = s.Method.ReturnType,
						type_str = rstr,
					}
				}
				append(&ctx.ifile.scope_vars, ScopeVarEntry{
					name          = s.Method.Name,
					type_str      = rstr,
					def_id        = lid,
					signature     = sig,
					visible_from  = s.Method.NameSpan.end,
					visible_until = end_b,
				})
				walk_method_decl(ctx, s.Method)
			case ast.StTypeAliasStmt:
				walk_type_refs(ctx, s.Alias.Target)
			case ast.StDeferStmt:
				walk_expr(ctx, s.Body)
			case ast.StExprStmt:
				walk_expr(ctx, s.Expr)
			}
		}
	}
}

record_ident_ref :: proc(ctx: ^IndexWalkCtx, name: string, span: ast.ByteSpan) {
	c := ctx.c
	fs := ctx.fs

	if name == "this" {
		owner := current_enclosing_owner(fs)
		if owner != "" {
			if tid := find_top_sym_id(ctx.snap, owner, ctx.arena); tid != "" {
				append(&ctx.ifile.refs, SymRef{span = span, target_id = tid, type_str = clean_qkey_display(owner)})
			}
		}
		return
	}

	// 1. Lexical local / parameter
	if lb, ok := lookup_sem_local(ctx, name); ok && lb.def_id != "" {
		append(&ctx.ifile.refs, SymRef{span = span, target_id = lb.def_id, type_str = lb.type_str})
		return
	}

	// 2. Enclosing class / trait / object / enum member
	if fs.has_this {
		owner := current_enclosing_owner(fs)
		if owner != "" {
			if mid := resolve_inherited_member_sym_id(ctx.snap, c, owner, name, ctx.arena); mid != "" {
				append(&ctx.ifile.refs, SymRef{span = span, target_id = mid})
				return
			}
		}
	}

	// 3. Imported package alias
	if tpkg, is_pkg := resolve_import_alias(c, fs, name); is_pkg {
		pdisp := c.pkg_display[tpkg]
		append(&ctx.ifile.refs, SymRef{
			span      = span,
			hover_sig = fmt.aprintf("package %s", pdisp, allocator = ctx.arena),
			type_str  = pdisp,
		})
		return
	}

	// 4. Top-level variable, function, object, class, enum, or imported enum case
	if qvar, _, ok := resolve_pkg_var(c, fs, name); ok {
		append(&ctx.ifile.refs, SymRef{span = span, target_id = sym_id_top_var(qvar, ctx.arena)})
		return
	}
	if qfn, _, ok := resolve_pkg_func(c, fs, name); ok {
		append(&ctx.ifile.refs, SymRef{span = span, target_id = sym_id_top_func(qfn, ctx.arena)})
		return
	}
	if qobj, ok := resolve_pkg_object(c, fs, name); ok {
		append(&ctx.ifile.refs, SymRef{span = span, target_id = sym_id_object(qobj, ctx.arena)})
		return
	}
	if qcls, ok := resolve_pkg_class(c, fs, name); ok {
		append(&ctx.ifile.refs, SymRef{span = span, target_id = sym_id_class(qcls, ctx.arena)})
		return
	}
	if qen, _, ok := resolve_pkg_enum(c, fs, name); ok {
		append(&ctx.ifile.refs, SymRef{span = span, target_id = sym_id_enum(qen, ctx.arena)})
		return
	}
	if qen_c, ec, ok := resolve_imported_enum_case(c, fs, name); ok {
		append(&ctx.ifile.refs, SymRef{span = span, target_id = sym_id_enum_case(qen_c, ec.Name, ctx.arena)})
		return
	}

	// 5. Selective imported member (e.g. `import Assert.*` -> `assertEq`)
	if fs.file_imports != nil {
		if sm, ok := fs.file_imports.selective_members[name]; ok {
			mid := sym_id_member(sm.owner_qkey, sm.orig_name, ctx.arena)
			if _, ok_d := ctx.snap.defs[mid]; ok_d {
				append(&ctx.ifile.refs, SymRef{span = span, target_id = mid})
				return
			}
			if hash := strings.index_byte(sm.owner_qkey, '#'); hash > 0 {
				mod := sm.owner_qkey[:hash]
				if minfo, ok_m := lookup_stdlib_module_member(mod, sm.orig_name); ok_m {
					append(&ctx.ifile.refs, SymRef{span = span, hover_sig = minfo.signature, hover_doc = minfo.doc, type_str = minfo.ret_type})
					return
				}
			}
		}
		for uo in fs.file_imports.using_owners {
			mid := sym_id_member(uo, name, ctx.arena)
			if _, ok_d := ctx.snap.defs[mid]; ok_d {
				append(&ctx.ifile.refs, SymRef{span = span, target_id = mid})
				return
			}
			if hash := strings.index_byte(uo, '#'); hash > 0 {
				mod := uo[:hash]
				if minfo, ok_m := lookup_stdlib_module_member(mod, name); ok_m {
					append(&ctx.ifile.refs, SymRef{span = span, hover_sig = minfo.signature, hover_doc = minfo.doc, type_str = minfo.ret_type})
					return
				}
			}
		}
	}

	// 6. Built-in stdlib module or prelude function
	if mod_name, is_mod := resolve_ident_as_stdlib_module(c, fs, name); is_mod {
		if mdoc, ok := lookup_stdlib_module_doc(mod_name); ok {
			append(&ctx.ifile.refs, SymRef{span = span, hover_sig = mdoc.signature, hover_doc = mdoc.doc, type_str = mod_name})
			return
		}
	}
	if pinfo, ok_p := lookup_prelude_function(name); ok_p {
		append(&ctx.ifile.refs, SymRef{span = span, hover_sig = pinfo.signature, hover_doc = pinfo.doc, type_str = pinfo.ret_type})
		return
	}
	if !is_shadowed(c, fs, name) {
		if tdoc, ok_t := lookup_stdlib_type_doc(name); ok_t {
			append(&ctx.ifile.refs, SymRef{span = span, hover_sig = tdoc.signature, hover_doc = tdoc.doc, type_str = name})
		}
	}
}

record_member_and_dot_site :: proc(ctx: ^IndexWalkCtx, m: ast.StMember) {
	c := ctx.c
	fs := ctx.fs
	owner := current_enclosing_owner(fs)

	dot_site := DotCompletionSite{
		dot_end_byte    = m.MemberSpan.start,
		member_end_byte = m.MemberSpan.end,
		caller_pkg_id   = fs.pkg_id,
		enclosing_owner = owner,
	}

	if id, is_id := m.Object^.(ast.StIdent); is_id {
		if tpkg, is_pkg := resolve_import_alias(c, fs, id.Name); is_pkg {
			dot_site.is_pkg_alias = true
			dot_site.receiver_pkg_id = tpkg
			append(&ctx.ifile.dot_sites, dot_site)
			if m.Member != "" && m.MemberSpan.end > m.MemberSpan.start {
				q := pkg_qual(tpkg, m.Member, ctx.arena)
				if tid := find_top_sym_id(ctx.snap, q, ctx.arena); tid != "" {
					append(&ctx.ifile.refs, SymRef{span = m.MemberSpan, target_id = tid})
				}
			}
			return
		}
		if mod_name, is_mod := resolve_ident_as_stdlib_module(c, fs, id.Name); is_mod {
			dot_site.stdlib_module = mod_name
			append(&ctx.ifile.dot_sites, dot_site)
			if m.Member != "" && m.MemberSpan.end > m.MemberSpan.start {
				if minfo, ok := lookup_stdlib_module_member(mod_name, m.Member); ok {
					append(&ctx.ifile.refs, SymRef{
						span      = m.MemberSpan,
						hover_sig = minfo.signature,
						hover_doc = minfo.doc,
						type_str  = minfo.ret_type,
					})
				}
			}
			return
		}
		if !is_shadowed(c, fs, id.Name) {
			if qen, _, is_en := resolve_pkg_enum(c, fs, id.Name); is_en {
				dot_site.receiver_qkey = qen
				append(&ctx.ifile.dot_sites, dot_site)
				if m.Member != "" && m.MemberSpan.end > m.MemberSpan.start {
					cid := sym_id_enum_case(qen, m.Member, ctx.arena)
					if _, ok := ctx.snap.defs[cid]; ok {
						append(&ctx.ifile.refs, SymRef{span = m.MemberSpan, target_id = cid})
					}
				}
				return
			}
			if qobj, is_obj := resolve_pkg_object(c, fs, id.Name); is_obj {
				dot_site.receiver_qkey = qobj
				append(&ctx.ifile.dot_sites, dot_site)
				if m.Member != "" && m.MemberSpan.end > m.MemberSpan.start {
					mid := sym_id_member(qobj, m.Member, ctx.arena)
					if _, ok := ctx.snap.defs[mid]; ok {
						append(&ctx.ifile.refs, SymRef{span = m.MemberSpan, target_id = mid})
					}
				}
				return
			}
		}
	}

	// Instance / expression receiver
	recv_t := infer_lsp_expr_type(c, fs, ctx, m.Object)
	dot_site.receiver_type = recv_t
	if recv_t != nil {
		dot_site.receiver_qkey = resolve_type_to_user_qkey(c, fs, recv_t)
	}
	append(&ctx.ifile.dot_sites, dot_site)

	if m.Member == "" || m.MemberSpan.end <= m.MemberSpan.start || recv_t == nil {
		return
	}

	if dot_site.receiver_qkey != "" {
		mid := resolve_inherited_member_sym_id(ctx.snap, c, dot_site.receiver_qkey, m.Member, ctx.arena)
		if mid != "" {
			append(&ctx.ifile.refs, SymRef{span = m.MemberSpan, target_id = mid})
			return
		}
		if m.Member == "copy" {
			if cls, is_cls := c.classes[dot_site.receiver_qkey]; is_cls && cls.IsCase {
				_, psums := format_class_signature(cls, ctx.arena)
				b := strings.builder_make(ctx.arena)
				strings.write_string(&b, "def copy(")
				for ps, idx in psums {
					if idx > 0 do strings.write_string(&b, ", ")
					strings.write_string(&b, ps.label)
				}
				strings.write_string(&b, "): ")
				strings.write_string(&b, cls.Name)
				append(&ctx.ifile.refs, SymRef{
					span      = m.MemberSpan,
					hover_sig = strings.to_string(b),
					hover_doc = "Creates a shallow structural copy of this case class with specified fields updated.",
					type_str  = cls.Name,
				})
				return
			}
		}
	}

	resolved_recv := resolve_type_alias(c, fs.pkg_id, fs.file_imports, recv_t)
	if resolved_recv != nil {
		if rnt, is_nt := resolved_recv^.(ast.StNamedType); is_nt {
			head := clean_qkey_display(rnt.Name)
			if minfo, ok := lookup_stdlib_instance_member(head, m.Member); ok {
				append(&ctx.ifile.refs, SymRef{
					span      = m.MemberSpan,
					hover_sig = minfo.signature,
					hover_doc = minfo.doc,
					type_str  = minfo.ret_type,
				})
			}
		}
	}
}

resolve_inherited_member_sym_id :: proc(snap: ^AnalysisSnapshot, c: ^StCompiler, qkey: string, member: string, arena: mem.Allocator) -> string {
	direct := sym_id_member(qkey, member, arena)
	if _, ok := snap.defs[direct]; ok {
		return direct
	}
	// Check parent traits
	extends_list: []string = nil
	if cls, is_c := c.classes[qkey]; is_c {
		extends_list = cls.Extends
	} else if rt, is_t := c.traits[qkey]; is_t {
		extends_list = rt.decl.Extends
	} else if obj, is_o := c.objects[qkey]; is_o {
		extends_list = obj.Extends
	} else if en, is_e := c.enum_decls[qkey]; is_e {
		extends_list = en.Extends
	}
	if len(extends_list) > 0 {
		site := c.decl_sites[qkey]
		tkeys := make([dynamic]string, 0, arena)
		collect_all_traits_rec(c, site.pkg_id, site.file_imports, extends_list, &tkeys, site.filepath)
		for tk in tkeys {
			tid := sym_id_member(tk, member, arena)
			if _, ok := snap.defs[tid]; ok {
				return tid
			}
		}
	}
	return ""
}

walk_call_expr :: proc(ctx: ^IndexWalkCtx, call_node: ^ast.StExpr, call: ast.StCall) {
	walk_expr(ctx, call.Callee)

	// Infer callback lambda parameter type hints for higher-order collection/Option/Result calls (e.g. `xs.map(v => v.)`)
	c := ctx.c
	fs := ctx.fs
	var_lambda_hints: [][]^ast.StType = make([][]^ast.StType, len(call.Args), ctx.arena)
	if mc, is_mem := call.Callee^.(ast.StMember); is_mem {
		if id, is_id := mc.Object^.(ast.StIdent); is_id {
			if mod_name, is_mod := resolve_ident_as_stdlib_module(c, fs, id.Name); is_mod {
				if mod_name == "Http" && (mc.Member == "serve" || mc.Member == "serveOnce" || mc.Member == "serveListener" || mc.Member == "serveAsync") && len(call.Args) >= 2 {
					hints := make([]^ast.StType, 1, ctx.arena)
					hints[0] = make_named_type("HttpRequest", nil, ctx.arena)
					var_lambda_hints[1] = hints
				} else if (mod_name == "Fs" || mod_name == "File") && mc.Member == "withFile" && len(call.Args) >= 2 {
					hints := make([]^ast.StType, 1, ctx.arena)
					hints[0] = make_named_type("File", nil, ctx.arena)
					var_lambda_hints[len(call.Args) - 1] = hints
				}
			}
		}
		recv_t := infer_lsp_expr_type(c, fs, ctx, mc.Object)
		elem_t := extract_sequence_elem_type(c, fs, recv_t, ctx.arena)
		if elem_t != nil {
			switch mc.Member {
			case "map", "flatMap", "filter", "filterNot", "find", "exists", "forall", "count", "foreach", "sortBy", "groupBy", "partition":
				if len(call.Args) >= 1 {
					hints := make([]^ast.StType, 1, ctx.arena)
					hints[0] = elem_t
					var_lambda_hints[0] = hints
				}
			case "reduce", "sortWith":
				if len(call.Args) >= 1 {
					hints := make([]^ast.StType, 2, ctx.arena)
					hints[0] = elem_t
					hints[1] = elem_t
					var_lambda_hints[0] = hints
				}
			case "foldLeft":
				if len(call.Args) >= 2 {
					acc_t := infer_lsp_expr_type(c, fs, ctx, call.Args[0])
					hints := make([]^ast.StType, 2, ctx.arena)
					hints[0] = acc_t
					hints[1] = elem_t
					var_lambda_hints[1] = hints
				}
			}
		}
	}

	arg_spans := make([]ast.ByteSpan, len(call.Args), ctx.arena)
	for arg, idx in call.Args {
		hints: []^ast.StType = var_lambda_hints[idx] if idx < len(var_lambda_hints) else nil
		walk_expr(ctx, arg, hints)
		if as, ok := ast.node_full_span(arg); ok {
			arg_spans[idx] = as
		}
	}

	// Record signature-help site if we can resolve callee signature & parameters
	cspan, ok_cs := ast.node_full_span(call_node)
	if !ok_cs || cspan.end <= cspan.start do return

	callee_end := cspan.start
	if cs, ok_ce := ast.node_full_span(call.Callee); ok_ce {
		callee_end = cs.end
	}
	open_paren := find_open_paren_byte(ctx.ifile.line_index.source, callee_end, cspan.end)
	if open_paren < 0 do return

	sig, doc, psums, cname, found := resolve_call_signature_info(ctx, call)
	if found && len(psums) > 0 {
		append(&ctx.ifile.call_sites, CallSignatureSite{
			call_span       = cspan,
			open_paren_byte = open_paren,
			arg_spans       = arg_spans,
			callee_name     = cname,
			signature       = sig,
			doc             = doc,
			params          = psums,
		})
	}
}

find_open_paren_byte :: proc(src: string, from_byte: int, to_byte: int) -> int {
	lo := clamp(from_byte, 0, len(src))
	hi := clamp(to_byte, lo, len(src))
	for i := lo; i < hi; i += 1 {
		if src[i] == '(' {
			return i
		}
	}
	return -1
}

parse_stdlib_params_summary :: proc(params_text: string, arena: mem.Allocator) -> []ParamSummary {
	s := strings.trim_space(params_text)
	if len(s) >= 2 && s[0] == '(' && s[len(s) - 1] == ')' {
		s = strings.trim_space(s[1 : len(s) - 1])
	}
	if len(s) == 0 do return nil

	parts := make([dynamic]string, 0, 4, context.temp_allocator)
	depth := 0
	seg_start := 0
	for i := 0; i < len(s); i += 1 {
		switch s[i] {
		case '(', '[', '{':
			depth += 1
		case ')', ']', '}':
			if depth > 0 do depth -= 1
		case ',':
			if depth == 0 {
				append(&parts, strings.trim_space(s[seg_start:i]))
				seg_start = i + 1
			}
		}
	}
	append(&parts, strings.trim_space(s[seg_start:]))

	out := make([]ParamSummary, len(parts), arena)
	for part, idx in parts {
		pname := part
		ptype := "Any"
		if colon := strings.index_byte(part, ':'); colon > 0 {
			pname = strings.trim_space(part[:colon])
			ptype = strings.trim_space(part[colon + 1:])
		}
		out[idx] = ParamSummary{name = pname, type_str = ptype, label = strings.clone(part, arena)}
	}
	return out
}

resolve_call_signature_info :: proc(ctx: ^IndexWalkCtx, call: ast.StCall) -> (sig: string, doc: string, params: []ParamSummary, name: string, ok: bool) {
	c := ctx.c
	fs := ctx.fs

	if id, is_id := call.Callee^.(ast.StIdent); is_id {
		if lb, has_l := lookup_sem_local(ctx, id.Name); has_l && lb.def_id != "" {
			if d, ok_d := ctx.snap.defs[lb.def_id]; ok_d && len(d.params) > 0 {
				return d.signature, d.doc, d.params, d.name, true
			}
		}
		if fs.has_this {
			owner := current_enclosing_owner(fs)
			if owner != "" {
				mid := resolve_inherited_member_sym_id(ctx.snap, c, owner, id.Name, ctx.arena)
				if d, ok_d := ctx.snap.defs[mid]; ok_d {
					return d.signature, d.doc, d.params, d.name, true
				}
			}
		}
		if qfn, _, is_tf := resolve_pkg_func(c, fs, id.Name); is_tf {
			if d, ok_d := ctx.snap.defs[sym_id_top_func(qfn, ctx.arena)]; ok_d {
				return d.signature, d.doc, d.params, d.name, true
			}
		}
		if qcls, is_cls := resolve_pkg_class(c, fs, id.Name); is_cls {
			if d, ok_d := ctx.snap.defs[sym_id_class(qcls, ctx.arena)]; ok_d {
				return d.signature, d.doc, d.params, d.name, true
			}
		}
		if qen_c, ec, is_ec := resolve_imported_enum_case(c, fs, id.Name); is_ec {
			if d, ok_d := ctx.snap.defs[sym_id_enum_case(qen_c, ec.Name, ctx.arena)]; ok_d {
				return d.signature, d.doc, d.params, d.name, true
			}
		}
		if pinfo, ok_p := lookup_prelude_function(id.Name); ok_p {
			return pinfo.signature, pinfo.doc, parse_stdlib_params_summary(pinfo.params, ctx.arena), pinfo.name, true
		}
		if mod_name, is_mod := resolve_ident_as_stdlib_module(c, fs, id.Name); is_mod {
			if minfo, ok_a := lookup_stdlib_module_member(mod_name, "apply"); ok_a {
				return minfo.signature, minfo.doc, parse_stdlib_params_summary(minfo.params, ctx.arena), id.Name, true
			}
			if cinfo, has_c := lookup_stdlib_type_creation(mod_name); has_c && cinfo.kind == .Direct_Ctor {
				if minfo, ok_o := lookup_stdlib_module_member(mod_name, "of"); ok_o {
					return minfo.signature, minfo.doc, parse_stdlib_params_summary(minfo.params, ctx.arena), id.Name, true
				}
			}
		}
	} else if mc, is_mem := call.Callee^.(ast.StMember); is_mem {
		if id, is_id := mc.Object^.(ast.StIdent); is_id {
			if tpkg, is_pkg := resolve_import_alias(c, fs, id.Name); is_pkg {
				q := pkg_qual(tpkg, mc.Member, ctx.arena)
				if tid := find_top_sym_id(ctx.snap, q, ctx.arena); tid != "" {
					if d, ok_d := ctx.snap.defs[tid]; ok_d {
						return d.signature, d.doc, d.params, d.name, true
					}
				}
			}
			if mod_name, is_mod := resolve_ident_as_stdlib_module(c, fs, id.Name); is_mod {
				if minfo, ok_m := lookup_stdlib_module_member(mod_name, mc.Member); ok_m {
					return minfo.signature, minfo.doc, parse_stdlib_params_summary(minfo.params, ctx.arena), minfo.name, true
				}
			}
			if !is_shadowed(c, fs, id.Name) {
				if qen, _, is_en := resolve_pkg_enum(c, fs, id.Name); is_en {
					if d, ok_d := ctx.snap.defs[sym_id_enum_case(qen, mc.Member, ctx.arena)]; ok_d {
						return d.signature, d.doc, d.params, d.name, true
					}
				}
				if qobj, is_obj := resolve_pkg_object(c, fs, id.Name); is_obj {
					mid := resolve_inherited_member_sym_id(ctx.snap, c, qobj, mc.Member, ctx.arena)
					if d, ok_d := ctx.snap.defs[mid]; ok_d {
						return d.signature, d.doc, d.params, d.name, true
					}
				}
			}
		}
		recv_t := infer_lsp_expr_type(c, fs, ctx, mc.Object)
		if recv_t != nil {
			if qk := resolve_type_to_user_qkey(c, fs, recv_t); qk != "" {
				mid := resolve_inherited_member_sym_id(ctx.snap, c, qk, mc.Member, ctx.arena)
				if d, ok_d := ctx.snap.defs[mid]; ok_d {
					return d.signature, d.doc, d.params, d.name, true
				}
			}
			resolved_recv := resolve_type_alias(c, fs.pkg_id, fs.file_imports, recv_t)
			if resolved_recv != nil {
				if rnt, is_nt := resolved_recv^.(ast.StNamedType); is_nt {
					head := clean_qkey_display(rnt.Name)
					if minfo, ok_m := lookup_stdlib_instance_member(head, mc.Member); ok_m {
						return minfo.signature, minfo.doc, parse_stdlib_params_summary(minfo.params, ctx.arena), minfo.name, true
					}
				}
			}
		}
	}

	return "", "", nil, "", false
}

// ============================================================================
// Completion Query Helpers for `lsp` Package
// ============================================================================

collect_owner_completion_members :: proc(
	snap: ^AnalysisSnapshot,
	owner_qkey: string,
	is_static_access: bool,
	enclosing_owner: string,
	alloc: mem.Allocator,
) -> []SymDef {
	if snap == nil || owner_qkey == "" do return nil
	c := snap.compiler
	can_see_private := enclosing_owner == owner_qkey

	seen := make(map[string]bool, allocator = context.temp_allocator)
	out := make([dynamic]SymDef, 0, 16, alloc)

	add_member :: proc(
		snap: ^AnalysisSnapshot,
		qkey: string,
		mname: string,
		can_priv: bool,
		seen: ^map[string]bool,
		out: ^[dynamic]SymDef,
	) {
		if mname == "" || seen[mname] do return
		mid := sym_id_member(qkey, mname, context.temp_allocator)
		if d, ok := snap.defs[mid]; ok {
			if d.is_private && !can_priv do return
			seen[mname] = true
			append(out, d)
		}
	}

	if is_static_access {
		// `EnumName.` -> enum cases (+ companion object members if any)
		if en, is_en := c.enum_decls[owner_qkey]; is_en {
			for ec in en.Cases {
				cid := sym_id_enum_case(owner_qkey, ec.Name, context.temp_allocator)
				if d, ok := snap.defs[cid]; ok && !seen[ec.Name] {
					seen[ec.Name] = true
					append(&out, d)
				}
			}
		}
		if obj, is_obj := c.objects[owner_qkey]; is_obj {
			for f in obj.Fields do add_member(snap, owner_qkey, f.Name, can_see_private, &seen, &out)
			for m in obj.Methods do add_member(snap, owner_qkey, m.Name, can_see_private, &seen, &out)
			if len(obj.Extends) > 0 {
				site := c.decl_sites[owner_qkey]
				tkeys := make([dynamic]string, 0, context.temp_allocator)
				collect_all_traits_rec(c, site.pkg_id, site.file_imports, obj.Extends, &tkeys, site.filepath)
				for tk in tkeys {
					if rt, ok_t := c.traits[tk]; ok_t {
						for f in rt.decl.Fields do add_member(snap, tk, f.Name, enclosing_owner == tk, &seen, &out)
						for m in rt.decl.Methods do add_member(snap, tk, m.Name, enclosing_owner == tk, &seen, &out)
					}
				}
			}
		}
		return out[:]
	}

	// Instance access (`instance.`)
	extends_list: []string = nil
	if cls, is_cls := c.classes[owner_qkey]; is_cls {
		for p in cls.Params do add_member(snap, owner_qkey, p.Name, can_see_private, &seen, &out)
		for f in cls.Fields do add_member(snap, owner_qkey, f.Name, can_see_private, &seen, &out)
		for m in cls.Methods do add_member(snap, owner_qkey, m.Name, can_see_private, &seen, &out)
		if cls.IsCase && !seen["copy"] {
			_, psums := format_class_signature(cls, alloc)
			b := strings.builder_make(alloc)
			strings.write_string(&b, "def copy(")
			for ps, idx in psums {
				if idx > 0 do strings.write_string(&b, ", ")
				strings.write_string(&b, ps.label)
			}
			strings.write_string(&b, "): ")
			strings.write_string(&b, cls.Name)
			seen["copy"] = true
			append(&out, SymDef{
				kind      = .Method,
				name      = "copy",
				type_str  = cls.Name,
				signature = strings.to_string(b),
				doc       = "Creates a shallow structural copy of this case class with specified fields updated.",
				params    = psums,
			})
		}
		extends_list = cls.Extends
	} else if rt, is_tr := c.traits[owner_qkey]; is_tr {
		for f in rt.decl.Fields do add_member(snap, owner_qkey, f.Name, can_see_private, &seen, &out)
		for m in rt.decl.Methods do add_member(snap, owner_qkey, m.Name, can_see_private, &seen, &out)
		extends_list = rt.decl.Extends
	} else if en, is_en := c.enum_decls[owner_qkey]; is_en {
		for f in en.Fields do add_member(snap, owner_qkey, f.Name, can_see_private, &seen, &out)
		for m in en.Methods do add_member(snap, owner_qkey, m.Name, can_see_private, &seen, &out)
		extends_list = en.Extends
	} else if obj, is_obj := c.objects[owner_qkey]; is_obj {
		for f in obj.Fields do add_member(snap, owner_qkey, f.Name, can_see_private, &seen, &out)
		for m in obj.Methods do add_member(snap, owner_qkey, m.Name, can_see_private, &seen, &out)
		extends_list = obj.Extends
	}

	if len(extends_list) > 0 {
		site := c.decl_sites[owner_qkey]
		tkeys := make([dynamic]string, 0, context.temp_allocator)
		collect_all_traits_rec(c, site.pkg_id, site.file_imports, extends_list, &tkeys, site.filepath)
		for tk in tkeys {
			if rt, ok_t := c.traits[tk]; ok_t {
				for f in rt.decl.Fields do add_member(snap, tk, f.Name, enclosing_owner == tk, &seen, &out)
				for m in rt.decl.Methods do add_member(snap, tk, m.Name, enclosing_owner == tk, &seen, &out)
			}
		}
	}

	return out[:]
}

collect_package_completion_symbols :: proc(
	snap: ^AnalysisSnapshot,
	target_pkg_id: string,
	caller_pkg_id: string,
	alloc: mem.Allocator,
) -> []SymDef {
	if snap == nil do return nil
	same_pkg := target_pkg_id == caller_pkg_id
	seen := make(map[string]bool, allocator = context.temp_allocator)
	out := make([dynamic]SymDef, 0, 16, alloc)

	for unit in snap.units {
		if unit.id != target_pkg_id do continue
		for lf in unit.files {
			for decl in lf.prog.Decls {
				name := ""
				q := ""
				switch d in decl {
				case ast.StClassDecl:
					name = d.Name
					q = pkg_qual(unit.id, name, context.temp_allocator)
					if id := sym_id_class(q, context.temp_allocator); id in snap.defs {
						sd := snap.defs[id]
						if (!sd.is_private || same_pkg) && !seen[name] {
							seen[name] = true
							append(&out, sd)
						}
					}
				case ast.StTraitDecl:
					name = d.Name
					q = pkg_qual(unit.id, name, context.temp_allocator)
					if id := sym_id_trait(q, context.temp_allocator); id in snap.defs {
						sd := snap.defs[id]
						if (!sd.is_private || same_pkg) && !seen[name] {
							seen[name] = true
							append(&out, sd)
						}
					}
				case ast.StObjectDecl:
					name = d.Name
					q = pkg_qual(unit.id, name, context.temp_allocator)
					if id := sym_id_object(q, context.temp_allocator); id in snap.defs {
						sd := snap.defs[id]
						if (!sd.is_private || same_pkg) && !seen[name] {
							seen[name] = true
							append(&out, sd)
						}
					}
				case ast.StEnumDecl:
					name = d.Name
					q = pkg_qual(unit.id, name, context.temp_allocator)
					if id := sym_id_enum(q, context.temp_allocator); id in snap.defs {
						sd := snap.defs[id]
						if (!sd.is_private || same_pkg) && !seen[name] {
							seen[name] = true
							append(&out, sd)
						}
					}
				case ast.StTypeAliasDecl:
					name = d.Name
					q = pkg_qual(unit.id, name, context.temp_allocator)
					if id := sym_id_type_alias(q, context.temp_allocator); id in snap.defs {
						sd := snap.defs[id]
						if (!sd.is_private || same_pkg) && !seen[name] {
							seen[name] = true
							append(&out, sd)
						}
					}
				case ast.StMethodDecl:
					name = d.Name
					q = pkg_qual(unit.id, name, context.temp_allocator)
					if id := sym_id_top_func(q, context.temp_allocator); id in snap.defs {
						sd := snap.defs[id]
						if (!sd.is_private || same_pkg) && !seen[name] {
							seen[name] = true
							append(&out, sd)
						}
					}
				case ast.StFieldDecl:
					name = d.Name
					if name != "" && name != "$error" {
						q = pkg_qual(unit.id, name, context.temp_allocator)
						if id := sym_id_top_var(q, context.temp_allocator); id in snap.defs {
							sd := snap.defs[id]
							if (!sd.is_private || same_pkg) && !seen[name] {
								seen[name] = true
								append(&out, sd)
							}
						}
					}
				case ast.StTopExpr, ast.StExtensionDecl:
				}
			}
		}
	}
	return out[:]
}
