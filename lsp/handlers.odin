package lsp

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"

import "../ast"
import "../compile"
import "../format"
import tok "../tokens"
import "../utils"

// ============================================================================
// LSP SymbolKind & CompletionItemKind Constants (LSP 3.17)
// ============================================================================

LSP_SYM_MODULE        :: 2
LSP_SYM_PACKAGE       :: 4
LSP_SYM_CLASS         :: 5
LSP_SYM_METHOD        :: 6
LSP_SYM_FIELD         :: 8
LSP_SYM_CONSTRUCTOR   :: 9
LSP_SYM_ENUM          :: 10
LSP_SYM_INTERFACE     :: 11
LSP_SYM_FUNCTION      :: 12
LSP_SYM_VARIABLE      :: 13
LSP_SYM_CONSTANT      :: 14
LSP_SYM_ENUM_MEMBER   :: 22
LSP_SYM_TYPE_PARAM    :: 26

LSP_COMP_METHOD       :: 2
LSP_COMP_FUNCTION     :: 3
LSP_COMP_CONSTRUCTOR  :: 4
LSP_COMP_FIELD        :: 5
LSP_COMP_VARIABLE     :: 6
LSP_COMP_CLASS        :: 7
LSP_COMP_INTERFACE    :: 8
LSP_COMP_MODULE       :: 9
LSP_COMP_ENUM         :: 13
LSP_COMP_KEYWORD      :: 14
LSP_COMP_ENUM_MEMBER  :: 20
LSP_COMP_CONSTANT     :: 21

STOCK_KEYWORDS := [?]string{
	"def", "val", "var", "class", "case", "trait", "object", "enum", "type", "extension",
	"package", "import", "using", "private", "override", "extends", "with",
	"match", "if", "then", "else", "for", "yield", "while", "do",
	"return", "break", "continue", "defer", "comptime", "new",
	"true", "false", "Nil", "null",
}

STOCK_BUILTIN_TYPES := [?]string{
	"Int", "Long", "ULong", "UInt", "Short", "Byte", "Double", "Float", "Boolean", "Char", "String", "Bytes",
	"Seq", "Range", "Unit", "Any", "Nothing",
}

// ============================================================================
// Shared Parameter Extraction Helpers
// ============================================================================

extract_doc_path :: proc(params: json.Object, alloc: mem.Allocator) -> (string, bool) {
	td, ok := json_get_obj(params, "textDocument")
	if !ok do return "", false
	uri, ok_u := json_get_str(td, "uri")
	if !ok_u || uri == "" do return "", false
	return file_uri_to_path(uri, alloc), true
}

extract_doc_path_and_pos :: proc(params: json.Object, alloc: mem.Allocator) -> (string, compile.LspPos, bool) {
	path, ok := extract_doc_path(params, alloc)
	if !ok do return "", {}, false
	pobj, ok_p := json_get_obj(params, "position")
	if !ok_p do return "", {}, false
	line, ok_l := json_get_int(pobj, "line")
	chr, ok_c := json_get_int(pobj, "character")
	if !ok_l || !ok_c do return "", {}, false
	return path, compile.LspPos{line = line, character = chr}, true
}

sanitize_symbol_spans :: proc(full_span: ast.ByteSpan, name_span: ast.ByteSpan) -> (ast.ByteSpan, ast.ByteSpan) {
	sel := name_span
	full := full_span
	if sel.end < sel.start {
		sel.end = sel.start
	}
	if full.end < full.start {
		full = sel
	}
	if sel.start < full.start {
		full.start = sel.start
	}
	if sel.end > full.end {
		full.end = sel.end
	}
	return full, sel
}

format_markdown_hover_card :: proc(sig: string, doc: string, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	if sig != "" {
		strings.write_string(&b, "```st\n")
		strings.write_string(&b, sig)
		strings.write_string(&b, "\n```")
	}
	if doc != "" {
		if sig != "" {
			strings.write_string(&b, "\n\n---\n\n")
		}
		strings.write_string(&b, doc)
	}
	return strings.to_string(b)
}

// ============================================================================
// 1. `textDocument/documentSymbol`
// ============================================================================

DocSymbolNode :: struct {
	name:      string,
	detail:    string,
	kind:      int,
	full_span: ast.ByteSpan,
	sel_span:  ast.ByteSpan,
	children:  []DocSymbolNode,
}

write_doc_symbol_json :: proc(b: ^strings.Builder, li: compile.LineIndex, node: DocSymbolNode) {
	full, sel := sanitize_symbol_spans(node.full_span, node.sel_span)
	full_rng := compile.byte_span_to_lsp_range(li, full)
	sel_rng := compile.byte_span_to_lsp_range(li, sel)

	sym_name := node.name if node.name != "" && node.name != "$error" else "<anonymous>"
	strings.write_string(b, "{\"name\":")
	write_json_escaped_string(b, sym_name)
	if node.detail != "" {
		strings.write_string(b, ",\"detail\":")
		write_json_escaped_string(b, node.detail)
	}
	strings.write_string(b, ",\"kind\":")
	strings.write_int(b, node.kind)
	strings.write_string(b, ",\"range\":")
	write_lsp_range_json(b, full_rng)
	strings.write_string(b, ",\"selectionRange\":")
	write_lsp_range_json(b, sel_rng)
	if len(node.children) > 0 {
		strings.write_string(b, ",\"children\":[")
		for ch, idx in node.children {
			if idx > 0 do strings.write_byte(b, ',')
			write_doc_symbol_json(b, li, ch)
		}
		strings.write_byte(b, ']')
	}
	strings.write_byte(b, '}')
}

build_method_doc_symbol :: proc(m: ast.StMethodDecl, is_top: bool, is_ctor: bool, alloc: mem.Allocator) -> (DocSymbolNode, bool) {
	if m.Name == "" || m.Name == "$error" do return {}, false
	kind := LSP_SYM_CONSTRUCTOR if is_ctor else (LSP_SYM_FUNCTION if is_top else LSP_SYM_METHOD)
	detail := ""
	if m.IsTest && m.TestLabel != "" {
		detail = fmt.aprintf("@test(\"%s\")", m.TestLabel, allocator = alloc)
	} else if m.ReturnType != nil {
		detail = compile.format_clean_type(m.ReturnType, alloc)
	}
	return DocSymbolNode{
		name      = m.Name,
		detail    = detail,
		kind      = kind,
		full_span = m.Span,
		sel_span  = m.NameSpan,
	}, true
}

build_field_doc_symbol :: proc(f: ast.StFieldDecl, is_top: bool, alloc: mem.Allocator) -> (DocSymbolNode, bool) {
	if f.Name == "" || f.Name == "$error" do return {}, false
	kind := (LSP_SYM_VARIABLE if f.IsVar else LSP_SYM_CONSTANT) if is_top else LSP_SYM_FIELD
	detail := compile.format_clean_type(f.Type, alloc) if f.Type != nil else ""
	return DocSymbolNode{
		name      = f.Name,
		detail    = detail,
		kind      = kind,
		full_span = f.Span,
		sel_span  = f.NameSpan,
	}, true
}

handle_document_symbol :: proc(s: ^LspServer, id: RpcId, params: json.Object, alloc: mem.Allocator) {
	path, ok := extract_doc_path(params, alloc)
	if !ok {
		send_rpc_result(&s.transport, id, "[]", alloc)
		return
	}
	_, ifile := ensure_file_in_snapshot(s, path)
	if ifile == nil || ifile.prog == nil {
		send_rpc_result(&s.transport, id, "[]", alloc)
		return
	}

	nodes := make([dynamic]DocSymbolNode, 0, len(ifile.prog.Decls), alloc)
	for decl in ifile.prog.Decls {
		switch d in decl {
		case ast.StClassDecl:
			if d.Name == "" || d.Name == "$error" do continue
			kids := make([dynamic]DocSymbolNode, 0, len(d.Params) + len(d.Fields) + len(d.AuxCtors) + len(d.Methods), alloc)
			for p in d.Params {
				if (d.IsCase || p.IsVal || p.IsVar) && p.Name != "" && p.Name != "$error" {
					append(&kids, DocSymbolNode{
						name      = p.Name,
						detail    = compile.format_clean_type(p.Type, alloc) if p.Type != nil else "",
						kind      = LSP_SYM_FIELD,
						full_span = p.Span,
						sel_span  = p.NameSpan,
					})
				}
			}
			for f in d.Fields {
				if fn, ok_f := build_field_doc_symbol(f, false, alloc); ok_f do append(&kids, fn)
			}
			for aux in d.AuxCtors {
				if mn, ok_m := build_method_doc_symbol(aux, false, true, alloc); ok_m do append(&kids, mn)
			}
			for m in d.Methods {
				if mn, ok_m := build_method_doc_symbol(m, false, false, alloc); ok_m do append(&kids, mn)
			}
			append(&nodes, DocSymbolNode{
				name      = d.Name,
				detail    = "case class" if d.IsCase else "class",
				kind      = LSP_SYM_CLASS,
				full_span = d.Span,
				sel_span  = d.NameSpan,
				children  = kids[:],
			})

		case ast.StTraitDecl:
			if d.Name == "" || d.Name == "$error" do continue
			kids := make([dynamic]DocSymbolNode, 0, len(d.Fields) + len(d.Methods), alloc)
			for f in d.Fields {
				if fn, ok_f := build_field_doc_symbol(f, false, alloc); ok_f do append(&kids, fn)
			}
			for m in d.Methods {
				if mn, ok_m := build_method_doc_symbol(m, false, false, alloc); ok_m do append(&kids, mn)
			}
			append(&nodes, DocSymbolNode{
				name      = d.Name,
				detail    = "trait",
				kind      = LSP_SYM_INTERFACE,
				full_span = d.Span,
				sel_span  = d.NameSpan,
				children  = kids[:],
			})

		case ast.StObjectDecl:
			if d.Name == "" || d.Name == "$error" do continue
			kids := make([dynamic]DocSymbolNode, 0, len(d.Fields) + len(d.Methods), alloc)
			for f in d.Fields {
				if fn, ok_f := build_field_doc_symbol(f, false, alloc); ok_f do append(&kids, fn)
			}
			for m in d.Methods {
				if mn, ok_m := build_method_doc_symbol(m, false, false, alloc); ok_m do append(&kids, mn)
			}
			append(&nodes, DocSymbolNode{
				name      = d.Name,
				detail    = "object",
				kind      = LSP_SYM_MODULE,
				full_span = d.Span,
				sel_span  = d.NameSpan,
				children  = kids[:],
			})

		case ast.StEnumDecl:
			if d.Name == "" || d.Name == "$error" do continue
			kids := make([dynamic]DocSymbolNode, 0, len(d.Cases) + len(d.Fields) + len(d.Methods), alloc)
			for ec in d.Cases {
				if ec.Name == "" || ec.Name == "$error" do continue
				append(&kids, DocSymbolNode{
					name      = ec.Name,
					kind      = LSP_SYM_ENUM_MEMBER,
					full_span = ec.Span,
					sel_span  = ec.NameSpan,
				})
			}
			for f in d.Fields {
				if fn, ok_f := build_field_doc_symbol(f, false, alloc); ok_f do append(&kids, fn)
			}
			for m in d.Methods {
				if mn, ok_m := build_method_doc_symbol(m, false, false, alloc); ok_m do append(&kids, mn)
			}
			append(&nodes, DocSymbolNode{
				name      = d.Name,
				detail    = "enum",
				kind      = LSP_SYM_ENUM,
				full_span = d.Span,
				sel_span  = d.NameSpan,
				children  = kids[:],
			})

		case ast.StTypeAliasDecl:
			if d.Name == "" || d.Name == "$error" do continue
			append(&nodes, DocSymbolNode{
				name      = d.Name,
				detail    = compile.format_clean_type(d.Target, alloc),
				kind      = LSP_SYM_TYPE_PARAM,
				full_span = d.Span,
				sel_span  = d.NameSpan,
			})

		case ast.StMethodDecl:
			if mn, ok_m := build_method_doc_symbol(d, true, false, alloc); ok_m do append(&nodes, mn)

		case ast.StFieldDecl:
			if fn, ok_f := build_field_doc_symbol(d, true, alloc); ok_f do append(&nodes, fn)

		case ast.StExtensionDecl:
			kids := make([dynamic]DocSymbolNode, 0, len(d.Methods), alloc)
			for m in d.Methods {
				if mn, ok_m := build_method_doc_symbol(m, false, false, alloc); ok_m do append(&kids, mn)
			}
			recv_t := compile.format_clean_type(d.SelfParam.Type, alloc) if d.SelfParam.Type != nil else "Any"
			append(&nodes, DocSymbolNode{
				name      = fmt.aprintf("extension (%s: %s)", d.SelfParam.Name, recv_t, allocator = alloc),
				detail    = "extension",
				kind      = LSP_SYM_MODULE,
				full_span = d.Span,
				sel_span  = d.SelfParam.NameSpan if d.SelfParam.NameSpan.end > d.SelfParam.NameSpan.start else d.Span,
				children  = kids[:],
			})

		case ast.StTopExpr:
		}
	}

	b := strings.builder_make(alloc)
	strings.write_byte(&b, '[')
	for n, idx in nodes {
		if idx > 0 do strings.write_byte(&b, ',')
		write_doc_symbol_json(&b, ifile.line_index, n)
	}
	strings.write_byte(&b, ']')
	send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
}

// ============================================================================
// 2. `textDocument/hover`
// ============================================================================

// Scores how tightly `span` encloses `byte_off` (smaller score = tighter innermost match).
// Prefers exact interior hits (`< span.end`) over trailing boundary hits (`== span.end`).
span_containment_score :: #force_inline proc(span: ast.ByteSpan, byte_off: int, allow_end: bool = true) -> (int, bool) {
	if span.end <= span.start || byte_off < span.start {
		return 0, false
	}
	if byte_off < span.end {
		return (span.end - span.start) * 2, true
	}
	if allow_end && byte_off == span.end {
		return (span.end - span.start) * 2 + 1, true
	}
	return 0, false
}

find_best_ref_at_byte :: proc(ifile: ^compile.IndexedFile, byte_off: int) -> (compile.SymRef, bool) {
	best: compile.SymRef
	best_score := max(int)
	found := false
	for r in ifile.refs {
		if score, ok := span_containment_score(r.span, byte_off, true); ok && score < best_score {
			best = r
			best_score = score
			found = true
		}
	}
	return best, found
}

find_def_at_name_byte :: proc(snap: ^compile.AnalysisSnapshot, ifile: ^compile.IndexedFile, byte_off: int) -> (compile.SymDef, bool) {
	best: compile.SymDef
	best_score := max(int)
	found := false
	for did in ifile.file_defs {
		d, ok := snap.defs[did]
		if !ok do continue
		if score, hit := span_containment_score(d.name_span, byte_off, true); hit && score < best_score {
			best = d
			best_score = score
			found = true
		}
	}
	return best, found
}

write_hover_response :: proc(b: ^strings.Builder, li: compile.LineIndex, markdown: string, span: ast.ByteSpan) {
	strings.write_string(b, "{\"contents\":{\"kind\":\"markdown\",\"value\":")
	write_json_escaped_string(b, markdown)
	strings.write_byte(b, '}')
	if span.end > span.start {
		strings.write_string(b, ",\"range\":")
		write_lsp_range_json(b, compile.byte_span_to_lsp_range(li, span))
	}
	strings.write_byte(b, '}')
}

handle_hover :: proc(s: ^LspServer, id: RpcId, params: json.Object, alloc: mem.Allocator) {
	path, pos, ok := extract_doc_path_and_pos(params, alloc)
	if !ok {
		send_rpc_result(&s.transport, id, "null", alloc)
		return
	}
	snap, ifile := ensure_file_in_snapshot(s, path)
	if snap == nil || ifile == nil {
		send_rpc_result(&s.transport, id, "null", alloc)
		return
	}

	byte_off := compile.lsp_pos_to_byte_offset(ifile.line_index, pos)

	// 1. Check direct symbol references (identifiers, member accesses, types, stdlib calls)
	if ref, has_ref := find_best_ref_at_byte(ifile, byte_off); has_ref {
		sig := ref.hover_sig
		doc := ref.hover_doc
		if ref.target_id != "" {
			if d, has_d := snap.defs[ref.target_id]; has_d {
				sig = d.signature
				doc = d.doc
			}
		}
		if sig != "" || doc != "" {
			md := format_markdown_hover_card(sig, doc, alloc)
			b := strings.builder_make(alloc)
			write_hover_response(&b, ifile.line_index, md, ref.span)
			send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
			return
		}
	}

	// 2. Check declaration names (classes, methods, fields, params, locals)
	if d, has_def := find_def_at_name_byte(snap, ifile, byte_off); has_def {
		md := format_markdown_hover_card(d.signature, d.doc, alloc)
		b := strings.builder_make(alloc)
		write_hover_response(&b, ifile.line_index, md, d.name_span)
		send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
		return
	}

	// 3. Check innermost expression static type ( only when cursor is on a non-whitespace token )
	src := ifile.line_index.source
	if byte_off < len(src) && src[byte_off] != ' ' && src[byte_off] != '\t' && src[byte_off] != '\n' && src[byte_off] != '\r' {
		best_et: compile.ExprTypeSpan
		best_score := max(int)
		found_et := false
		for et in ifile.expr_types {
			if et.type_str == "" || et.type_str == "Any" || et.type_str == "Unit" do continue
			if score, hit := span_containment_score(et.span, byte_off, false); hit && score < best_score {
				best_et = et
				best_score = score
				found_et = true
			}
		}
		if found_et {
			md := format_markdown_hover_card(best_et.type_str, "", alloc)
			b := strings.builder_make(alloc)
			write_hover_response(&b, ifile.line_index, md, best_et.span)
			send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
			return
		}
	}

	send_rpc_result(&s.transport, id, "null", alloc)
}

// ============================================================================
// 3. `textDocument/definition`
// ============================================================================

write_location_json :: proc(b: ^strings.Builder, snap: ^compile.AnalysisSnapshot, target_fp: string, span: ast.ByteSpan, alloc: mem.Allocator) -> bool {
	if target_fp == "" || target_fp == "<input>" do return false
	uri := path_to_file_uri(target_fp, alloc)
	rng := compile.LspRange{start = {0, 0}, end = {0, 0}}
	if tfile, ok := snap.files[target_fp]; ok {
		rng = compile.byte_span_to_lsp_range(tfile.line_index, span)
	}
	strings.write_string(b, "{\"uri\":")
	write_json_escaped_string(b, uri)
	strings.write_string(b, ",\"range\":")
	write_lsp_range_json(b, rng)
	strings.write_byte(b, '}')
	return true
}

handle_definition :: proc(s: ^LspServer, id: RpcId, params: json.Object, alloc: mem.Allocator) {
	path, pos, ok := extract_doc_path_and_pos(params, alloc)
	if !ok {
		send_rpc_result(&s.transport, id, "null", alloc)
		return
	}
	snap, ifile := ensure_file_in_snapshot(s, path)
	if snap == nil || ifile == nil {
		send_rpc_result(&s.transport, id, "null", alloc)
		return
	}

	byte_off := compile.lsp_pos_to_byte_offset(ifile.line_index, pos)

	// 1. Symbol reference -> target SymDef
	if ref, has_ref := find_best_ref_at_byte(ifile, byte_off); has_ref && ref.target_id != "" {
		if d, has_d := snap.defs[ref.target_id]; has_d && d.filepath != "" {
			b := strings.builder_make(alloc)
			if write_location_json(&b, snap, d.filepath, d.name_span, alloc) {
				send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
				return
			}
		}
	}

	// 2. Declaration site itself -> self Location
	if d, has_def := find_def_at_name_byte(snap, ifile, byte_off); has_def && d.filepath != "" {
		b := strings.builder_make(alloc)
		if write_location_json(&b, snap, d.filepath, d.name_span, alloc) {
			send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
			return
		}
	}

	// 3. Import declaration path -> jump to first file of imported user package
	if ifile.prog != nil {
		for imp in ifile.prog.Imports {
			if byte_off >= imp.PathSpan.start && byte_off <= imp.PathSpan.end {
				dir := utils.path_dir(ifile.filepath, alloc)
				if ck, rkind, sibs, found := compile.try_resolve_import_location(ifile.filepath, dir, imp.Path, imp.Line, alloc); found {
					target_file := ""
					switch rkind {
					case .SingleFile:
						target_file = ck
					case .SiblingPackage:
						if len(sibs) > 0 do target_file = sibs[0]
					case .Directory:
						st_files := compile.list_st_files_in_dir(ck, alloc)
						if len(st_files) > 0 do target_file = st_files[0]
					case .StarArchive:
						target_file = ""
					}
					if target_file != "" {
						b := strings.builder_make(alloc)
						if write_location_json(&b, snap, target_file, ast.ByteSpan{0, 0}, alloc) {
							send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
							return
						}
					}
				}
			}
		}
	}

	send_rpc_result(&s.transport, id, "null", alloc)
}

// ============================================================================
// 4. `textDocument/completion`
// ============================================================================

CompEntry :: struct {
	label:       string,
	kind:        int,
	detail:      string,
	doc:         string,
	insert_text: string,
	sort_prefix: string,
}

is_ident_byte :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
}

has_case_insensitive_prefix :: proc(label: string, prefix: string) -> bool {
	if len(prefix) == 0 do return true
	if len(label) < len(prefix) do return false
	for i := 0; i < len(prefix); i += 1 {
		a := label[i]
		b := prefix[i]
		if a >= 'A' && a <= 'Z' do a += 32
		if b >= 'A' && b <= 'Z' do b += 32
		if a != b do return false
	}
	return true
}

sym_kind_to_comp_kind :: proc(sk: compile.SymKind) -> int {
	switch sk {
	case .Package:     return LSP_COMP_MODULE
	case .Class:       return LSP_COMP_CLASS
	case .Trait:       return LSP_COMP_INTERFACE
	case .Object:      return LSP_COMP_MODULE
	case .Enum:        return LSP_COMP_ENUM
	case .EnumCase:    return LSP_COMP_ENUM_MEMBER
	case .TypeAlias:   return LSP_COMP_INTERFACE
	case .Constructor: return LSP_COMP_CONSTRUCTOR
	case .Method:      return LSP_COMP_METHOD
	case .Function:    return LSP_COMP_FUNCTION
	case .Field:       return LSP_COMP_FIELD
	case .Param:       return LSP_COMP_VARIABLE
	case .LocalVal:    return LSP_COMP_CONSTANT
	case .LocalVar:    return LSP_COMP_VARIABLE
	}
	return LSP_COMP_VARIABLE
}

append_sym_def_comp :: proc(items: ^[dynamic]CompEntry, seen: ^map[string]bool, sd: compile.SymDef, prefix: string, sort_prefix: string) {
	if sd.name == "" || sd.name == "$error" || seen[sd.name] do return
	if !has_case_insensitive_prefix(sd.name, prefix) do return
	seen[sd.name] = true
	append(items, CompEntry{
		label       = sd.name,
		kind        = sym_kind_to_comp_kind(sd.kind),
		detail      = sd.signature if sd.signature != "" else sd.type_str,
		doc         = sd.doc,
		sort_prefix = sort_prefix,
	})
}

append_std_member_comp :: proc(items: ^[dynamic]CompEntry, seen: ^map[string]bool, sm: compile.StdMemberInfo, prefix: string, sort_prefix: string) {
	if sm.name == "" || seen[sm.name] do return
	if !has_case_insensitive_prefix(sm.name, prefix) do return
	seen[sm.name] = true
	append(items, CompEntry{
		label       = sm.name,
		kind        = LSP_COMP_METHOD if sm.is_method else LSP_COMP_FIELD,
		detail      = sm.signature,
		doc         = sm.doc,
		sort_prefix = sort_prefix,
	})
}

write_completion_list_json :: proc(b: ^strings.Builder, items: []CompEntry) {
	strings.write_string(b, "{\"isIncomplete\":false,\"items\":[")
	for it, idx in items {
		if idx > 0 do strings.write_byte(b, ',')
		strings.write_string(b, "{\"label\":")
		write_json_escaped_string(b, it.label)
		strings.write_string(b, ",\"kind\":")
		strings.write_int(b, it.kind)
		if it.sort_prefix != "" {
			strings.write_string(b, ",\"sortText\":")
			write_json_escaped_string(b, fmt.tprintf("%s_%s", it.sort_prefix, it.label))
		}
		if it.insert_text != "" {
			strings.write_string(b, ",\"insertText\":")
			write_json_escaped_string(b, it.insert_text)
		}
		if it.detail != "" {
			strings.write_string(b, ",\"detail\":")
			write_json_escaped_string(b, it.detail)
		}
		if it.doc != "" {
			strings.write_string(b, ",\"documentation\":{\"kind\":\"markdown\",\"value\":")
			write_json_escaped_string(b, it.doc)
			strings.write_byte(b, '}')
		}
		strings.write_byte(b, '}')
	}
	strings.write_string(b, "]}")
}

find_enclosing_owner_at_byte :: proc(ifile: ^compile.IndexedFile, byte_off: int) -> string {
	best_owner := ""
	best_score := max(int)
	for os_entry in ifile.owner_spans {
		if score, hit := span_containment_score(os_entry.span, byte_off, true); hit && score < best_score {
			best_score = score
			best_owner = os_entry.owner_qkey
		}
	}
	return best_owner
}

collect_import_completions :: proc(
	s: ^LspServer,
	ifile: ^compile.IndexedFile,
	after_import: string,
	items: ^[dynamic]CompEntry,
	alloc: mem.Allocator,
) {
	seen := make(map[string]bool, allocator = alloc)
	q := strings.trim_space(after_import)
	if len(q) > 0 && q[0] == '"' {
		q = q[1:]
	}

	// `import std.<subprefix>` vs `import <prefix>`
	if strings.has_prefix(q, "std.") || strings.has_prefix(q, "std/") {
		sub_prefix := q[4:]
		for m in compile.STDLIB_IMPORT_MODULES {
			short_name := m.name[4:] if strings.has_prefix(m.name, "std.") else m.name
			if has_case_insensitive_prefix(short_name, sub_prefix) && !seen[short_name] {
				seen[short_name] = true
				append(items, CompEntry{
					label       = short_name,
					kind        = LSP_COMP_MODULE,
					detail      = m.signature,
					doc         = m.doc,
					sort_prefix = "0",
				})
			}
		}
		return
	}

	for m in compile.STDLIB_IMPORT_MODULES {
		if has_case_insensitive_prefix(m.name, q) && !seen[m.name] {
			seen[m.name] = true
			append(items, CompEntry{
				label       = m.name,
				kind        = LSP_COMP_MODULE,
				detail      = m.signature,
				doc         = m.doc,
				sort_prefix = "0",
			})
		}
	}

	// Discover sibling `.st` files and package directories in file's directory and workspace root
	search_dirs := [2]string{utils.path_dir(ifile.filepath, alloc), s.root_path}
	self_base := utils.path_base(ifile.filepath, alloc)
	for sdir in search_dirs {
		if sdir == "" || !os.is_dir(sdir) do continue
		fd, err := os.open(sdir)
		if err != nil do continue
		entries, rerr := os.read_dir(fd, -1, alloc)
		os.close(fd)
		if rerr != nil do continue
		for e in entries {
			if len(e.name) == 0 || e.name[0] == '.' do continue
			cand := ""
			detail := ""
			if e.type == .Directory {
				sub_st := compile.list_st_files_in_dir(utils.path_join(sdir, e.name, alloc), alloc)
				if len(sub_st) > 0 {
					cand = e.name
					detail = fmt.aprintf("package %s", e.name, allocator = alloc)
				}
			} else if strings.has_suffix(e.name, ".st") {
				stem := e.name[:len(e.name) - 3]
				if stem != self_base {
					pkg := compile.peek_file_package_name(utils.path_join(sdir, e.name, alloc), alloc)
					cand = pkg if pkg != "" else stem
					detail = fmt.aprintf("package %s (%s)", cand, e.name, allocator = alloc)
				}
			}
			if cand != "" && !seen[cand] && has_case_insensitive_prefix(cand, q) {
				seen[cand] = true
				append(items, CompEntry{
					label       = cand,
					kind        = LSP_COMP_MODULE,
					detail      = detail,
					sort_prefix = "1",
				})
			}
		}
	}
}

populate_dot_site_completions :: proc(
	snap: ^compile.AnalysisSnapshot,
	ifile: ^compile.IndexedFile,
	ds: compile.DotCompletionSite,
	prefix: string,
	items: ^[dynamic]CompEntry,
	alloc: mem.Allocator,
) {
	seen := make(map[string]bool, allocator = alloc)

	if ds.is_pkg_alias {
		syms := compile.collect_package_completion_symbols(snap, ds.receiver_pkg_id, ds.caller_pkg_id, alloc)
		for sd in syms do append_sym_def_comp(items, &seen, sd, prefix, "0")
		return
	}

	if ds.stdlib_module != "" {
		for sm in compile.get_stdlib_module_members(ds.stdlib_module) {
			append_std_member_comp(items, &seen, sm, prefix, "0")
		}
		return
	}

	is_static := ds.receiver_type == nil && ds.receiver_qkey != ""
	if ds.receiver_qkey != "" {
		members := compile.collect_owner_completion_members(snap, ds.receiver_qkey, is_static, ds.enclosing_owner, alloc)
		for sd in members do append_sym_def_comp(items, &seen, sd, prefix, "0")
	}

	if ds.receiver_type != nil {
		type_head := ""
		if nt, is_nt := ds.receiver_type^.(ast.StNamedType); is_nt {
			type_head = compile.clean_qkey_display(nt.Name)
		}
		if type_head != "" {
			for sm in compile.get_stdlib_extra_instance_members(type_head) {
				append_std_member_comp(items, &seen, sm, prefix, "0")
			}
			for sm in compile.get_stdlib_instance_members(type_head) {
				append_std_member_comp(items, &seen, sm, prefix, "1")
			}
			if type_head == "StdIn" || type_head == "StdOut" || type_head == "StdErr" || type_head == "Console" {
				for sm in compile.get_stdlib_module_members(type_head) {
					append_std_member_comp(items, &seen, sm, prefix, "1")
				}
			}
		}
	}
}

try_synthesize_fallback_dot_site :: proc(
	snap: ^compile.AnalysisSnapshot,
	ifile: ^compile.IndexedFile,
	recv_ident: string,
	byte_off: int,
) -> (compile.DotCompletionSite, bool) {
	c := snap.compiler
	enclosing := find_enclosing_owner_at_byte(ifile, byte_off)
	ds := compile.DotCompletionSite{
		caller_pkg_id   = ifile.pkg_id,
		enclosing_owner = enclosing,
	}

	if recv_ident == "this" && enclosing != "" {
		ds.receiver_qkey = enclosing
		t := new(ast.StType, context.temp_allocator)
		t^ = ast.StNamedType{Name = enclosing}
		ds.receiver_type = t
		return ds, true
	}

	// Search innermost visible scope variable
	best_from := -1
	best_sv: compile.ScopeVarEntry
	found_sv := false
	for sv in ifile.scope_vars {
		if sv.name == recv_ident && byte_off >= sv.visible_from && byte_off <= sv.visible_until {
			if sv.visible_from >= best_from {
				best_from = sv.visible_from
				best_sv = sv
				found_sv = true
			}
		}
	}
	if found_sv && best_sv.raw_type != nil {
		ds.receiver_type = best_sv.raw_type
		if nt, is_nt := best_sv.raw_type^.(ast.StNamedType); is_nt {
			q := compile.pkg_qual(ifile.pkg_id, nt.Name, context.temp_allocator)
			if q in c.classes || q in c.traits || q in c.enum_decls || q in c.objects {
				ds.receiver_qkey = q
			} else if nt.Name in c.classes || nt.Name in c.traits || nt.Name in c.enum_decls || nt.Name in c.objects {
				ds.receiver_qkey = nt.Name
			}
		}
		return ds, true
	}

	if tpkg, is_pkg := ifile.imports.aliases[recv_ident]; is_pkg {
		ds.is_pkg_alias = true
		ds.receiver_pkg_id = tpkg
		return ds, true
	}
	if ssym, is_sel := ifile.imports.selective_syms[recv_ident]; is_sel && ssym.pkg_id == "$builtin$" {
		ds.stdlib_module = ssym.orig_name
		return ds, true
	}

	q := compile.pkg_qual(ifile.pkg_id, recv_ident, context.temp_allocator)
	if q in c.objects || q in c.enum_decls {
		ds.receiver_qkey = q
		return ds, true
	}
	if _, is_std := compile.lookup_stdlib_module_doc(recv_ident); is_std {
		ds.stdlib_module = recv_ident
		return ds, true
	}
	return {}, false
}

handle_completion :: proc(s: ^LspServer, id: RpcId, params: json.Object, alloc: mem.Allocator) {
	path, pos, ok := extract_doc_path_and_pos(params, alloc)
	if !ok {
		send_rpc_result(&s.transport, id, "{\"isIncomplete\":false,\"items\":[]}", alloc)
		return
	}
	snap, ifile := ensure_file_in_snapshot(s, path)
	if snap == nil || ifile == nil {
		send_rpc_result(&s.transport, id, "{\"isIncomplete\":false,\"items\":[]}", alloc)
		return
	}

	li := ifile.line_index
	byte_off := compile.lsp_pos_to_byte_offset(li, pos)
	lstart, _ := compile.line_bounds(li, pos.line)
	line_prefix := li.source[lstart:clamp(byte_off, lstart, len(li.source))]
	trimmed_line := strings.trim_left_space(line_prefix)

	items := make([dynamic]CompEntry, 0, 32, alloc)

	// Case 1: `import <cursor>` or `using import <cursor>`
	if strings.has_prefix(trimmed_line, "import ") || strings.has_prefix(trimmed_line, "using import ") {
		after := trimmed_line[7:] if strings.has_prefix(trimmed_line, "import ") else trimmed_line[13:]
		if strings.index_byte(after, '{') < 0 {
			collect_import_completions(s, ifile, after, &items, alloc)
			b := strings.builder_make(alloc)
			write_completion_list_json(&b, items[:])
			send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
			return
		}
	}

	// Extract identifier prefix right before cursor
	id_start := len(line_prefix)
	for id_start > 0 && is_ident_byte(line_prefix[id_start - 1]) {
		id_start -= 1
	}
	ident_prefix := line_prefix[id_start:]

	// Case 2: Dot completion (`expr.<ident_prefix>`)
	if id_start > 0 && line_prefix[id_start - 1] == '.' {
		dot_end_byte := lstart + id_start
		matched_ds: compile.DotCompletionSite
		found_ds := false
		for ds in ifile.dot_sites {
			if ds.dot_end_byte == dot_end_byte {
				matched_ds = ds
				found_ds = true
				break
			}
		}
		if !found_ds {
			// Fallback lexical receiver scan (`recv_ident.`)
			r_end := id_start - 1
			for r_end > 0 && (line_prefix[r_end - 1] == ' ' || line_prefix[r_end - 1] == '\t') {
				r_end -= 1
			}
			r_start := r_end
			for r_start > 0 && is_ident_byte(line_prefix[r_start - 1]) {
				r_start -= 1
			}
			if r_end > r_start {
				matched_ds, found_ds = try_synthesize_fallback_dot_site(snap, ifile, line_prefix[r_start:r_end], byte_off)
			}
		}

		if found_ds {
			populate_dot_site_completions(snap, ifile, matched_ds, ident_prefix, &items, alloc)
		}
		b := strings.builder_make(alloc)
		write_completion_list_json(&b, items[:])
		send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
		return
	}

	// Case 3: Lexical scope, enclosing class/object, package, stdlib & keyword completion
	seen := make(map[string]bool, allocator = alloc)

	// 3a. Visible local variables and parameters (innermost first)
	for idx := len(ifile.scope_vars) - 1; idx >= 0; idx -= 1 {
		sv := ifile.scope_vars[idx]
		if byte_off >= sv.visible_from && byte_off <= sv.visible_until {
			if !seen[sv.name] && has_case_insensitive_prefix(sv.name, ident_prefix) {
				seen[sv.name] = true
				append(&items, CompEntry{
					label       = sv.name,
					kind        = LSP_COMP_VARIABLE if (sv.is_var || sv.is_param) else LSP_COMP_CONSTANT,
					detail      = sv.signature,
					sort_prefix = "0",
				})
			}
		}
	}

	// 3b. Enclosing class / trait / object / enum members
	enclosing := find_enclosing_owner_at_byte(ifile, byte_off)
	if enclosing != "" {
		for sd in compile.collect_owner_completion_members(snap, enclosing, false, enclosing, alloc) {
			append_sym_def_comp(&items, &seen, sd, ident_prefix, "1")
		}
	}

	// 3c. Current package top-level symbols
	for sd in compile.collect_package_completion_symbols(snap, ifile.pkg_id, ifile.pkg_id, alloc) {
		append_sym_def_comp(&items, &seen, sd, ident_prefix, "2")
	}

	// 3d. Imported package aliases, wildcard packages, and selective symbols
	for alias_name, target_pkg in ifile.imports.aliases {
		if !seen[alias_name] && has_case_insensitive_prefix(alias_name, ident_prefix) {
			seen[alias_name] = true
			pdisp := snap.compiler.pkg_display[target_pkg]
			append(&items, CompEntry{
				label       = alias_name,
				kind        = LSP_COMP_MODULE,
				detail      = fmt.aprintf("package %s", pdisp, allocator = alloc),
				sort_prefix = "2",
			})
		}
	}
	for upkg in ifile.imports.using_pkgs {
		for sd in compile.collect_package_completion_symbols(snap, upkg, ifile.pkg_id, alloc) {
			append_sym_def_comp(&items, &seen, sd, ident_prefix, "2")
		}
	}
	for local_name, ssym in ifile.imports.selective_syms {
		if ssym.pkg_id == "$builtin$" {
			if mdoc, ok_m := compile.lookup_stdlib_module_doc(ssym.orig_name); ok_m && !seen[local_name] && has_case_insensitive_prefix(local_name, ident_prefix) {
				seen[local_name] = true
				append(&items, CompEntry{
					label       = local_name,
					kind        = LSP_COMP_MODULE,
					detail      = mdoc.signature,
					doc         = mdoc.doc,
					sort_prefix = "2",
				})
			}
		} else {
			q := compile.pkg_qual(ssym.pkg_id, ssym.orig_name, alloc)
			if tid := compile.find_top_sym_id(snap, q, alloc); tid != "" {
				if sd, ok_d := snap.defs[tid]; ok_d {
					renamed := sd
					renamed.name = local_name
					append_sym_def_comp(&items, &seen, renamed, ident_prefix, "2")
				}
			}
		}
	}

	// 3e. Built-in prelude functions, stdlib modules, core types, and language keywords
	for pf in compile.PRELUDE_FUNCTIONS {
		append_std_member_comp(&items, &seen, pf, ident_prefix, "3")
	}
	for smod in compile.STDLIB_MODULE_DOCS {
		if !seen[smod.name] && has_case_insensitive_prefix(smod.name, ident_prefix) {
			seen[smod.name] = true
			append(&items, CompEntry{
				label       = smod.name,
				kind        = LSP_COMP_MODULE,
				detail      = smod.signature,
				doc         = smod.doc,
				sort_prefix = "4",
			})
		}
	}
	for tdoc in compile.STDLIB_BUILTIN_TYPE_DOCS {
		if !seen[tdoc.name] && has_case_insensitive_prefix(tdoc.name, ident_prefix) {
			seen[tdoc.name] = true
			append(&items, CompEntry{
				label       = tdoc.name,
				kind        = LSP_COMP_CLASS,
				detail      = tdoc.signature,
				doc         = tdoc.doc,
				sort_prefix = "4",
			})
		}
	}
	for bt in STOCK_BUILTIN_TYPES {
		if !seen[bt] && has_case_insensitive_prefix(bt, ident_prefix) {
			seen[bt] = true
			append(&items, CompEntry{
				label       = bt,
				kind        = LSP_COMP_CLASS,
				detail      = fmt.aprintf("type %s", bt, allocator = alloc),
				sort_prefix = "4",
			})
		}
	}
	for kw in STOCK_KEYWORDS {
		if !seen[kw] && has_case_insensitive_prefix(kw, ident_prefix) {
			seen[kw] = true
			append(&items, CompEntry{
				label       = kw,
				kind        = LSP_COMP_KEYWORD,
				sort_prefix = "5",
			})
		}
	}

	b := strings.builder_make(alloc)
	write_completion_list_json(&b, items[:])
	send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
}

// ============================================================================
// 5. `textDocument/signatureHelp`
// ============================================================================

count_top_level_commas :: proc(src: string, open_paren_byte: int, cursor_byte: int) -> int {
	lo := clamp(open_paren_byte + 1, 0, len(src))
	hi := clamp(cursor_byte, lo, len(src))
	commas := 0
	depth := 0
	in_str := false
	i := lo
	for i < hi {
		ch := src[i]
		if in_str {
			if ch == '\\' {
				i += 2
				continue
			}
			if ch == '"' do in_str = false
			i += 1
			continue
		}
		switch ch {
		case '"':
			in_str = true
		case '(', '[', '{':
			depth += 1
		case ')', ']', '}':
			if depth > 0 do depth -= 1
		case ',':
			if depth == 0 do commas += 1
		}
		i += 1
	}
	return commas
}

handle_signature_help :: proc(s: ^LspServer, id: RpcId, params: json.Object, alloc: mem.Allocator) {
	path, pos, ok := extract_doc_path_and_pos(params, alloc)
	if !ok {
		send_rpc_result(&s.transport, id, "null", alloc)
		return
	}
	_, ifile := ensure_file_in_snapshot(s, path)
	if ifile == nil {
		send_rpc_result(&s.transport, id, "null", alloc)
		return
	}

	src := ifile.line_index.source
	byte_off := compile.lsp_pos_to_byte_offset(ifile.line_index, pos)

	best: compile.CallSignatureSite
	best_span := max(int)
	found := false

	for cs in ifile.call_sites {
		// Allow cursor anywhere inside `( ... )` (or right after `,` in an unclosed call on the same line)
		effective_end := cs.call_span.end
		if effective_end < len(src) && src[max(effective_end - 1, 0)] != ')' {
			_, lend := compile.line_bounds(ifile.line_index, pos.line)
			effective_end = max(effective_end, lend)
		}
		if byte_off > cs.open_paren_byte && byte_off <= effective_end {
			// Verify the `(` at `cs.open_paren_byte` hasn't been closed before `byte_off`
			depth := 1
			closed_before := false
			for i := cs.open_paren_byte + 1; i < min(byte_off, len(src)); i += 1 {
				if src[i] == '(' do depth += 1
				else if src[i] == ')' {
					depth -= 1
					if depth == 0 {
						closed_before = true
						break
					}
				}
			}
			if !closed_before {
				slen := effective_end - cs.open_paren_byte
				if slen < best_span {
					best = cs
					best_span = slen
					found = true
				}
			}
		}
	}

	if !found || len(best.params) == 0 {
		send_rpc_result(&s.transport, id, "null", alloc)
		return
	}

	active_param := clamp(count_top_level_commas(src, best.open_paren_byte, byte_off), 0, len(best.params) - 1)

	b := strings.builder_make(alloc)
	strings.write_string(&b, "{\"signatures\":[{\"label\":")
	write_json_escaped_string(&b, best.signature)
	if best.doc != "" {
		strings.write_string(&b, ",\"documentation\":{\"kind\":\"markdown\",\"value\":")
		write_json_escaped_string(&b, best.doc)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, ",\"parameters\":[")
	for p, idx in best.params {
		if idx > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, "{\"label\":")
		write_json_escaped_string(&b, p.label)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "]}],\"activeSignature\":0,\"activeParameter\":")
	strings.write_int(&b, active_param)
	strings.write_byte(&b, '}')

	send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
}

// ============================================================================
// 6. Refactoring & Workspace Capabilities:
//    `textDocument/references`, `textDocument/prepareRename`,
//    `textDocument/rename`, `workspace/symbol`, `textDocument/formatting`
// ============================================================================

LspSpanHit :: struct {
	filepath: string,
	span:     ast.ByteSpan,
	range:    compile.LspRange,
	raw_text: string,
}

resolve_sym_def_at_cursor :: proc(
	snap: ^compile.AnalysisSnapshot,
	ifile: ^compile.IndexedFile,
	byte_off: int,
) -> (def: compile.SymDef, cursor_span: ast.ByteSpan, ok: bool) {
	if ref, has_ref := find_best_ref_at_byte(ifile, byte_off); has_ref && ref.target_id != "" {
		if d, has_d := snap.defs[ref.target_id]; has_d && d.filepath != "" && d.filepath != "<input>" {
			return d, ref.span, true
		}
	}
	if d, has_def := find_def_at_name_byte(snap, ifile, byte_off); has_def && d.filepath != "" && d.filepath != "<input>" {
		return d, d.name_span, true
	}
	return {}, {}, false
}

collect_workspace_st_files :: proc(s: ^LspServer, alloc: mem.Allocator) -> []string {
	seen := make(map[string]bool, allocator = alloc)
	out := make([dynamic]string, 0, 16, alloc)

	for doc_fp in s.open_docs {
		canon := tok.normalize_overlay_path(doc_fp, alloc)
		if canon != "" && !seen[canon] && tok.source_file_exists(canon) {
			seen[canon] = true
			append(&out, canon)
		}
	}

	if s.root_path != "" && os.is_dir(s.root_path) {
		files, _, fok := format.collect_format_targets([]string{s.root_path}, alloc)
		if fok {
			for fp in files {
				canon := tok.normalize_overlay_path(fp, alloc)
				if canon != "" && !seen[canon] {
					seen[canon] = true
					append(&out, canon)
				}
			}
		}
	}

	slice.sort(out[:])
	return out[:]
}

append_unique_hit :: proc(
	hits: ^[dynamic]LspSpanHit,
	seen: ^map[string]bool,
	filepath: string,
	li: compile.LineIndex,
	span: ast.ByteSpan,
	alloc: mem.Allocator,
) {
	if filepath == "" || filepath == "<input>" || span.end <= span.start {
		return
	}
	key := fmt.aprintf("%s:%d:%d", filepath, span.start, span.end, allocator = alloc)
	if seen[key] {
		return
	}
	seen[key] = true
	raw := ""
	if span.start >= 0 && span.end <= len(li.source) {
		raw = li.source[span.start:span.end]
	}
	append(hits, LspSpanHit{
		filepath = strings.clone(filepath, alloc),
		span     = span,
		range    = compile.byte_span_to_lsp_range(li, span),
		raw_text = strings.clone(raw, alloc),
	})
}

collect_refs_in_snapshot :: proc(
	snap: ^compile.AnalysisSnapshot,
	target_def: compile.SymDef,
	include_decl: bool,
	hits: ^[dynamic]LspSpanHit,
	seen: ^map[string]bool,
	covered_files: ^map[string]bool,
	alloc: mem.Allocator,
) {
	if snap == nil {
		return
	}

	// Match `target_def` in `snap` by its canonical `(filepath, name_span)` coordinate so
	// cross-entry snapshots (where package IDs differ, e.g. `""` vs `"pkg$0$lib"`) match identically.
	matched_ids := make(map[string]bool, allocator = alloc)
	for did, d in snap.defs {
		if d.filepath == target_def.filepath && d.name_span == target_def.name_span && d.name == target_def.name {
			matched_ids[did] = true
			if include_decl {
				if dfile, ok := snap.files[d.filepath]; ok {
					append_unique_hit(hits, seen, d.filepath, dfile.line_index, d.name_span, alloc)
				}
			}
		}
	}

	for fp, ifile in snap.files {
		covered_files[fp] = true
		if len(matched_ids) == 0 {
			continue
		}
		for r in ifile.refs {
			if r.target_id != "" && matched_ids[r.target_id] {
				append_unique_hit(hits, seen, fp, ifile.line_index, r.span, alloc)
			}
		}
	}
}

gather_all_symbol_occurrences :: proc(
	s: ^LspServer,
	primary_snap: ^compile.AnalysisSnapshot,
	target_def: compile.SymDef,
	include_decl: bool,
	alloc: mem.Allocator,
) -> []LspSpanHit {
	hits := make([dynamic]LspSpanHit, 0, 16, alloc)
	seen := make(map[string]bool, allocator = alloc)
	covered := make(map[string]bool, allocator = alloc)

	if include_decl {
		if dfile, ok := primary_snap.files[target_def.filepath]; ok {
			append_unique_hit(&hits, &seen, target_def.filepath, dfile.line_index, target_def.name_span, alloc)
		} else if src, sok := tok.read_source_file(target_def.filepath, alloc); sok {
			li := compile.build_line_index(src, alloc)
			append_unique_hit(&hits, &seen, target_def.filepath, li, target_def.name_span, alloc)
		}
	}

	collect_refs_in_snapshot(primary_snap, target_def, include_decl, &hits, &seen, &covered, alloc)

	// Local variables and parameters cannot escape their defining file.
	is_file_local := target_def.kind == .LocalVal || target_def.kind == .LocalVar || target_def.kind == .Param
	if !is_file_local {
		ws_files := collect_workspace_st_files(s, alloc)
		for wfp in ws_files {
			if covered[wfp] {
				continue
			}
			sub_snap := compile.analyze_entry_for_lsp(wfp, alloc)
			collect_refs_in_snapshot(sub_snap, target_def, include_decl, &hits, &seen, &covered, alloc)
		}
	}

	slice.sort_by(hits[:], proc(a, b: LspSpanHit) -> bool {
		if a.filepath != b.filepath {
			return a.filepath < b.filepath
		}
		if a.span.start != b.span.start {
			return a.span.start < b.span.start
		}
		return a.span.end < b.span.end
	})
	return hits[:]
}

handle_references :: proc(s: ^LspServer, id: RpcId, params: json.Object, alloc: mem.Allocator) {
	path, pos, ok := extract_doc_path_and_pos(params, alloc)
	if !ok {
		send_rpc_result(&s.transport, id, "[]", alloc)
		return
	}
	snap, ifile := ensure_file_in_snapshot(s, path)
	if snap == nil || ifile == nil {
		send_rpc_result(&s.transport, id, "[]", alloc)
		return
	}

	include_decl := true
	if ctx_obj, has_ctx := json_get_obj(params, "context"); has_ctx {
		if inc_val, has_inc := json_get_bool(ctx_obj, "includeDeclaration"); has_inc {
			include_decl = inc_val
		}
	}

	byte_off := compile.lsp_pos_to_byte_offset(ifile.line_index, pos)
	target_def, _, dok := resolve_sym_def_at_cursor(snap, ifile, byte_off)
	if !dok || target_def.name_span.end <= target_def.name_span.start {
		send_rpc_result(&s.transport, id, "[]", alloc)
		return
	}

	hits := gather_all_symbol_occurrences(s, snap, target_def, include_decl, alloc)

	b := strings.builder_make(alloc)
	strings.write_byte(&b, '[')
	for h, idx in hits {
		if idx > 0 do strings.write_byte(&b, ',')
		uri := path_to_file_uri(h.filepath, alloc)
		strings.write_string(&b, "{\"uri\":")
		write_json_escaped_string(&b, uri)
		strings.write_string(&b, ",\"range\":")
		write_lsp_range_json(&b, h.range)
		strings.write_byte(&b, '}')
	}
	strings.write_byte(&b, ']')
	send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
}

strip_backticks :: proc(raw: string) -> string {
	if len(raw) >= 2 && raw[0] == '`' && raw[len(raw) - 1] == '`' {
		return raw[1 : len(raw) - 1]
	}
	return raw
}

is_reserved_keyword :: proc(name: string) -> bool {
	for kw in STOCK_KEYWORDS {
		if kw == name do return true
	}
	return false
}

validate_rename_identifier :: proc(new_name: string) -> (err_msg: string, ok: bool) {
	if len(new_name) == 0 {
		return "New symbol name cannot be empty", false
	}
	if len(new_name) >= 2 && new_name[0] == '`' && new_name[len(new_name) - 1] == '`' {
		inner := new_name[1 : len(new_name) - 1]
		if len(inner) == 0 || strings.contains_any(inner, "`\r\n") {
			return "Invalid backticked identifier", false
		}
		return "", true
	}
	first := new_name[0]
	if !((first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z') || first == '_') {
		return "Identifier must start with a letter or '_'", false
	}
	for i := 1; i < len(new_name); i += 1 {
		c := new_name[i]
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
			return "Identifier may only contain letters, digits, or '_'", false
		}
	}
	if is_reserved_keyword(new_name) {
		return "Identifier is a reserved StOck keyword (wrap in backticks to use as an identifier)", false
	}
	return "", true
}

is_def_renameable :: proc(d: compile.SymDef) -> bool {
	if d.filepath == "" || d.filepath == "<input>" || d.name == "" || d.name == "this" || d.kind == .Constructor || d.kind == .Package {
		return false
	}
	return d.name_span.end > d.name_span.start
}

handle_prepare_rename :: proc(s: ^LspServer, id: RpcId, params: json.Object, alloc: mem.Allocator) {
	path, pos, ok := extract_doc_path_and_pos(params, alloc)
	if !ok {
		send_rpc_result(&s.transport, id, "null", alloc)
		return
	}
	snap, ifile := ensure_file_in_snapshot(s, path)
	if snap == nil || ifile == nil {
		send_rpc_result(&s.transport, id, "null", alloc)
		return
	}

	byte_off := compile.lsp_pos_to_byte_offset(ifile.line_index, pos)
	target_def, cursor_span, dok := resolve_sym_def_at_cursor(snap, ifile, byte_off)
	if !dok || !is_def_renameable(target_def) || cursor_span.end <= cursor_span.start {
		send_rpc_result(&s.transport, id, "null", alloc)
		return
	}

	src := ifile.line_index.source
	if cursor_span.start < 0 || cursor_span.end > len(src) || strip_backticks(src[cursor_span.start:cursor_span.end]) != target_def.name {
		send_rpc_result(&s.transport, id, "null", alloc)
		return
	}

	rng := compile.byte_span_to_lsp_range(ifile.line_index, cursor_span)
	b := strings.builder_make(alloc)
	strings.write_string(&b, "{\"range\":")
	write_lsp_range_json(&b, rng)
	strings.write_string(&b, ",\"placeholder\":")
	write_json_escaped_string(&b, src[cursor_span.start:cursor_span.end])
	strings.write_byte(&b, '}')
	send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
}

handle_rename :: proc(s: ^LspServer, id: RpcId, params: json.Object, alloc: mem.Allocator) {
	path, pos, ok := extract_doc_path_and_pos(params, alloc)
	if !ok {
		send_rpc_result(&s.transport, id, "null", alloc)
		return
	}
	new_name, has_new := json_get_str(params, "newName")
	if !has_new {
		send_rpc_error(&s.transport, id, -32602, "Missing 'newName' parameter for rename", alloc)
		return
	}
	if verr, vok := validate_rename_identifier(new_name); !vok {
		send_rpc_error(&s.transport, id, -32602, verr, alloc)
		return
	}

	snap, ifile := ensure_file_in_snapshot(s, path)
	if snap == nil || ifile == nil {
		send_rpc_result(&s.transport, id, "null", alloc)
		return
	}

	byte_off := compile.lsp_pos_to_byte_offset(ifile.line_index, pos)
	target_def, _, dok := resolve_sym_def_at_cursor(snap, ifile, byte_off)
	if !dok || !is_def_renameable(target_def) {
		send_rpc_error(&s.transport, id, -32602, "Cannot rename built-in or non-symbol element", alloc)
		return
	}

	hits := gather_all_symbol_occurrences(s, snap, target_def, true, alloc)

	// Group valid non-overlapping identifier occurrences by file URI
	file_order := make([dynamic]string, 0, 4, alloc)
	by_file := make(map[string][dynamic]LspSpanHit, allocator = alloc)

	for h in hits {
		if strip_backticks(h.raw_text) != target_def.name {
			continue
		}
		if _, exists := by_file[h.filepath]; !exists {
			by_file[h.filepath] = make([dynamic]LspSpanHit, 0, 4, alloc)
			append(&file_order, h.filepath)
		}
		arr := by_file[h.filepath]
		if len(arr) > 0 && h.span.start < arr[len(arr) - 1].span.end {
			continue
		}
		append(&arr, h)
		by_file[h.filepath] = arr
	}

	b := strings.builder_make(alloc)
	strings.write_string(&b, "{\"changes\":{")
	for fp, fidx in file_order {
		if fidx > 0 do strings.write_byte(&b, ',')
		uri := path_to_file_uri(fp, alloc)
		write_json_escaped_string(&b, uri)
		strings.write_string(&b, ":[")
		edits := by_file[fp]
		for ed, eidx in edits {
			if eidx > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, "{\"range\":")
			write_lsp_range_json(&b, ed.range)
			strings.write_string(&b, ",\"newText\":")
			write_json_escaped_string(&b, new_name)
			strings.write_byte(&b, '}')
		}
		strings.write_byte(&b, ']')
	}
	strings.write_string(&b, "}}")
	send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
}

sym_kind_to_lsp_kind :: proc(k: compile.SymKind) -> (int, bool) {
	#partial switch k {
	case .Class:       return LSP_SYM_CLASS, true
	case .Trait:       return LSP_SYM_INTERFACE, true
	case .Object:      return LSP_SYM_MODULE, true
	case .Enum:        return LSP_SYM_ENUM, true
	case .EnumCase:    return LSP_SYM_ENUM_MEMBER, true
	case .TypeAlias:   return LSP_SYM_TYPE_PARAM, true
	case .Constructor: return LSP_SYM_CONSTRUCTOR, true
	case .Method:      return LSP_SYM_METHOD, true
	case .Function:    return LSP_SYM_FUNCTION, true
	case .Field:       return LSP_SYM_FIELD, true
	}
	return 0, false
}

WorkspaceSymEntry :: struct {
	name:      string,
	container: string,
	kind:      int,
	filepath:  string,
	span:      ast.ByteSpan,
	range:     compile.LspRange,
}

collect_workspace_syms_from_snap :: proc(
	snap: ^compile.AnalysisSnapshot,
	query_low: string,
	out: ^[dynamic]WorkspaceSymEntry,
	seen: ^map[string]bool,
	covered: ^map[string]bool,
	alloc: mem.Allocator,
) {
	if snap == nil {
		return
	}
	for fp, ifile in snap.files {
		covered[fp] = true
		for did in ifile.file_defs {
			d, ok := snap.defs[did]
			if !ok || d.filepath == "" || d.filepath == "<input>" || d.name == "" || d.name == "$error" || d.name_span.end <= d.name_span.start {
				continue
			}
			lkind, keep := sym_kind_to_lsp_kind(d.kind)
			if !keep {
				continue
			}
			container := compile.clean_qkey_display(d.owner_qkey) if d.owner_qkey != "" else ""
			if len(query_low) > 0 {
				nlow := strings.to_lower(d.name, alloc)
				clow := strings.to_lower(container, alloc)
				if !strings.contains(nlow, query_low) && !strings.contains(clow, query_low) {
					continue
				}
			}
			key := fmt.aprintf("%s:%d:%d:%s", d.filepath, d.name_span.start, d.name_span.end, d.name, allocator = alloc)
			if seen[key] {
				continue
			}
			seen[key] = true
			append(out, WorkspaceSymEntry{
				name      = strings.clone(d.name, alloc),
				container = strings.clone(container, alloc),
				kind      = lkind,
				filepath  = strings.clone(d.filepath, alloc),
				span      = d.name_span,
				range     = compile.byte_span_to_lsp_range(ifile.line_index, d.name_span),
			})
		}
	}
}

handle_workspace_symbol :: proc(s: ^LspServer, id: RpcId, params: json.Object, alloc: mem.Allocator) {
	raw_query, _ := json_get_str(params, "query")
	query_low := strings.to_lower(strings.trim_space(raw_query), alloc)

	entries := make([dynamic]WorkspaceSymEntry, 0, 32, alloc)
	seen := make(map[string]bool, allocator = alloc)
	covered := make(map[string]bool, allocator = alloc)

	if s.active_snap != nil {
		collect_workspace_syms_from_snap(s.active_snap, query_low, &entries, &seen, &covered, alloc)
	}
	for wfp in collect_workspace_st_files(s, alloc) {
		if covered[wfp] {
			continue
		}
		sub_snap := compile.analyze_entry_for_lsp(wfp, alloc)
		collect_workspace_syms_from_snap(sub_snap, query_low, &entries, &seen, &covered, alloc)
	}

	slice.sort_by(entries[:], proc(a, b: WorkspaceSymEntry) -> bool {
		if a.name != b.name do return a.name < b.name
		if a.filepath != b.filepath do return a.filepath < b.filepath
		return a.span.start < b.span.start
	})

	b := strings.builder_make(alloc)
	strings.write_byte(&b, '[')
	for e, idx in entries {
		if idx > 0 do strings.write_byte(&b, ',')
		uri := path_to_file_uri(e.filepath, alloc)
		strings.write_string(&b, "{\"name\":")
		write_json_escaped_string(&b, e.name)
		strings.write_string(&b, ",\"kind\":")
		strings.write_int(&b, e.kind)
		if e.container != "" {
			strings.write_string(&b, ",\"containerName\":")
			write_json_escaped_string(&b, e.container)
		}
		strings.write_string(&b, ",\"location\":{\"uri\":")
		write_json_escaped_string(&b, uri)
		strings.write_string(&b, ",\"range\":")
		write_lsp_range_json(&b, e.range)
		strings.write_string(&b, "}}")
	}
	strings.write_byte(&b, ']')
	send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
}

handle_formatting :: proc(s: ^LspServer, id: RpcId, params: json.Object, alloc: mem.Allocator) {
	path, ok := extract_doc_path(params, alloc)
	if !ok {
		send_rpc_result(&s.transport, id, "[]", alloc)
		return
	}
	src, sok := tok.read_source_file(path, alloc)
	if !sok {
		send_rpc_result(&s.transport, id, "[]", alloc)
		return
	}

	use_spaces := false
	tab_size := 4
	if opts_obj, has_opts := json_get_obj(params, "options"); has_opts {
		if ins_sp, has_ins := json_get_bool(opts_obj, "insertSpaces"); has_ins {
			use_spaces = ins_sp
		}
		if ts, has_ts := json_get_int(opts_obj, "tabSize"); has_ts && ts >= 1 && ts <= 16 {
			tab_size = ts
		}
	}

	formatted, _, fok := format.format_source(src, path, alloc, format.FormatOptions{
		use_spaces = use_spaces,
		tab_size   = tab_size,
	})
	if !fok || formatted == src {
		send_rpc_result(&s.transport, id, "[]", alloc)
		return
	}

	li := compile.build_line_index(src, alloc)
	full_range := compile.byte_span_to_lsp_range(li, ast.ByteSpan{start = 0, end = len(src)})

	b := strings.builder_make(alloc)
	strings.write_string(&b, "[{\"range\":")
	write_lsp_range_json(&b, full_range)
	strings.write_string(&b, ",\"newText\":")
	write_json_escaped_string(&b, formatted)
	strings.write_string(&b, "}]")
	send_rpc_result(&s.transport, id, strings.to_string(b), alloc)
}
