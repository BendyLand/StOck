package compile

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

import "../ast"
import "../heap"
import inst "../instructions"
import tok "../tokens"
import "../types"

// ============================================================================
// .star Library Interface Stub Generation & Precompiled Bytecode Linker
// ============================================================================

@(private = "file")
is_stock_keyword_ident :: proc(name: string) -> bool {
	switch name {
	case "package", "import", "using", "class", "case", "trait", "object", "enum", "extension",
	     "type", "def", "val", "var", "let", "private", "override", "extends",
	     "if", "then", "else", "while", "do", "for", "yield", "match", "comptime",
	     "defer", "return", "break", "continue", "new", "true", "false", "null", "nil":
		return true
	}
	return false
}

@(private = "file")
write_stub_ident :: proc(b: ^strings.Builder, name: string) {
	if is_stock_keyword_ident(name) {
		strings.write_byte(b, '`')
		strings.write_string(b, name)
		strings.write_byte(b, '`')
	} else {
		strings.write_string(b, name)
	}
}

@(private = "file")
detect_source_indent :: proc(src: string) -> string {
	n := len(src)
	i := 0
	for i < n {
		line_start := i
		for i < n && (src[i] == ' ' || src[i] == '\t') {
			i += 1
		}
		if i > line_start && i < n && src[i] != '\n' && src[i] != '\r' && !(src[i] == '/' && i + 1 < n && (src[i + 1] == '/' || src[i + 1] == '*')) {
			return src[line_start:i]
		}
		for i < n && src[i] != '\n' {
			i += 1
		}
		if i < n && src[i] == '\n' {
			i += 1
		}
	}
	return "\t"
}

@(private = "file")
write_stub_type :: proc(
	b: ^strings.Builder,
	t: ^ast.StType,
	cur_pkg_id: string,
	pkg_to_alias: map[string]string,
) {
	if t == nil {
		strings.write_string(b, "Any")
		return
	}
	switch x in t^ {
	case ast.StNamedType:
		name := x.Name
		if strings.has_prefix(name, "pkg$") {
			if slash := strings.index_byte(name, '/'); slash > 0 {
				pid := name[:slash]
				rest := name[slash + 1:]
				if pid == cur_pkg_id {
					name = rest
				} else if al, ok := pkg_to_alias[pid]; ok {
					name = fmt.tprintf("%s.%s", al, rest)
				} else {
					name = rest
				}
			}
		} else if cur_pkg_id != "" && strings.has_prefix(name, cur_pkg_id) && len(name) > len(cur_pkg_id) && name[len(cur_pkg_id)] == '/' {
			name = name[len(cur_pkg_id) + 1:]
		}
		strings.write_string(b, name)
		if len(x.TypeArgs) > 0 {
			strings.write_byte(b, '[')
			for ta, idx in x.TypeArgs {
				if idx > 0 do strings.write_string(b, ", ")
				write_stub_type(b, ta, cur_pkg_id, pkg_to_alias)
			}
			strings.write_byte(b, ']')
		}
	case ast.StTupleType:
		strings.write_byte(b, '(')
		for el, idx in x.ElemTypes {
			if idx > 0 do strings.write_string(b, ", ")
			write_stub_type(b, el, cur_pkg_id, pkg_to_alias)
		}
		strings.write_byte(b, ')')
	case ast.StFuncType:
		if len(x.ParamTypes) == 1 {
			write_stub_type(b, x.ParamTypes[0], cur_pkg_id, pkg_to_alias)
		} else {
			strings.write_byte(b, '(')
			for pt, idx in x.ParamTypes {
				if idx > 0 do strings.write_string(b, ", ")
				write_stub_type(b, pt, cur_pkg_id, pkg_to_alias)
			}
			strings.write_byte(b, ')')
		}
		strings.write_string(b, " => ")
		write_stub_type(b, x.ReturnType, cur_pkg_id, pkg_to_alias)
	}
}

@(private = "file")
is_stub_printable_type :: proc(
	t: ^ast.StType,
	cur_pkg_id: string,
	pkg_to_alias: map[string]string,
) -> bool {
	if t == nil do return false
	switch x in t^ {
	case ast.StNamedType:
		if x.Name == "$BranchAny" || strings.has_prefix(x.Name, "object$") || strings.has_prefix(x.Name, "enum$") {
			return false
		}
		if strings.has_prefix(x.Name, "pkg$") {
			if slash := strings.index_byte(x.Name, '/'); slash > 0 {
				pid := x.Name[:slash]
				if pid != cur_pkg_id {
					if _, ok := pkg_to_alias[pid]; !ok {
						return false
					}
				}
			}
		}
		for ta in x.TypeArgs {
			if !is_stub_printable_type(ta, cur_pkg_id, pkg_to_alias) do return false
		}
		return true
	case ast.StTupleType:
		for el in x.ElemTypes {
			if !is_stub_printable_type(el, cur_pkg_id, pkg_to_alias) do return false
		}
		return true
	case ast.StFuncType:
		for pt in x.ParamTypes {
			if !is_stub_printable_type(pt, cur_pkg_id, pkg_to_alias) do return false
		}
		return is_stub_printable_type(x.ReturnType, cur_pkg_id, pkg_to_alias)
	}
	return false
}

@(private = "file")
write_stub_type_params :: proc(
	b: ^strings.Builder,
	tparams: []string,
	tbounds: []ast.StTypeBound = nil,
	cur_pkg_id: string = "",
	pkg_to_alias: map[string]string = nil,
) {
	if len(tparams) == 0 do return
	strings.write_byte(b, '[')
	for tp, idx in tparams {
		if idx > 0 do strings.write_string(b, ", ")
		write_stub_ident(b, tp)
		for tb in tbounds {
			if tb.Param == tp && tb.Bound != nil {
				strings.write_string(b, " <: ")
				write_stub_type(b, tb.Bound, cur_pkg_id, pkg_to_alias)
				break
			}
		}
	}
	strings.write_byte(b, ']')
}

@(private = "file")
write_stub_extends :: proc(
	b: ^strings.Builder,
	extends_list: []string,
	extend_types: []^ast.StType,
	cur_pkg_id: string,
	pkg_to_alias: map[string]string,
) {
	if len(extends_list) == 0 do return
	strings.write_string(b, " extends ")
	for ex, idx in extends_list {
		if idx > 0 do strings.write_string(b, ", ")
		if idx < len(extend_types) && extend_types[idx] != nil {
			write_stub_type(b, extend_types[idx], cur_pkg_id, pkg_to_alias)
		} else {
			strings.write_string(b, ex)
		}
	}
}

@(private = "file")
write_stub_params :: proc(
	b: ^strings.Builder,
	params: []ast.StParam,
	raw_src: string,
	cur_pkg_id: string,
	pkg_to_alias: map[string]string,
) {
	for p, idx in params {
		if idx > 0 do strings.write_string(b, ", ")
		if p.Default != nil && p.Span.end > p.Span.start && p.Span.start >= 0 && p.Span.end <= len(raw_src) {
			strings.write_string(b, raw_src[p.Span.start:p.Span.end])
			continue
		}
		if p.IsVal {
			strings.write_string(b, "val ")
		} else if p.IsVar {
			strings.write_string(b, "var ")
		}
		write_stub_ident(b, p.Name)
		if p.Type != nil {
			strings.write_string(b, ": ")
			write_stub_type(b, p.Type, cur_pkg_id, pkg_to_alias)
		}
		if p.IsVararg {
			strings.write_byte(b, '*')
		}
		if p.Default != nil {
			strings.write_string(b, " = null")
		}
	}
}

@(private = "file")
write_escaped_string_lit :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '\\': strings.write_string(b, "\\\\")
		case '"':  strings.write_string(b, "\\\"")
		case '\n': strings.write_string(b, "\\n")
		case '\r': strings.write_string(b, "\\r")
		case '\t': strings.write_string(b, "\\t")
		case:      strings.write_byte(b, ch)
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
infer_method_return_type_for_stub :: proc(
	c: ^StCompiler,
	unit: ^PackageUnit,
	lf: ^LoadedFile,
	enclosing_class: string,
	enclosing_object: string,
	enclosing_enum: string,
	has_this: bool,
	owner_tparams: []string,
	m: ast.StMethodDecl,
	extra_self_param: ^ast.StParam = nil,
) -> ^ast.StType {
	if m.ReturnType != nil {
		return m.ReturnType
	}
	if m.Body == nil || unit.is_precompiled_star || unit.is_precompiled_sub {
		return nil
	}
	fp := lf.prog.Filepath if lf.prog.Filepath != "" else "<stub>"
	fs := make_func_scope(c.arena, unit.id, fp, &lf.imports, enclosing_class, enclosing_object, enclosing_enum, has_this)
	for tp in owner_tparams do fs.active_type_params[tp] = true
	for tp in m.TypeParams do fs.active_type_params[tp] = true
	if has_this {
		_ = bind_local(&fs, "this", false, false, enclosing_class)
	}
	if extra_self_param != nil {
		_ = bind_local(&fs, extra_self_param.Name, false, false, "", extra_self_param.Type)
	}
	for p in m.Params {
		_ = bind_local(&fs, p.Name, false, false, "", p.Type)
	}
	return infer_concrete_expr_type(c, &fs, m.Body)
}

@(private = "file")
infer_field_type_for_stub :: proc(
	c: ^StCompiler,
	unit: ^PackageUnit,
	lf: ^LoadedFile,
	enclosing_class: string,
	enclosing_object: string,
	has_this: bool,
	f: ast.StFieldDecl,
) -> ^ast.StType {
	if f.Type != nil {
		return f.Type
	}
	if f.Init == nil || unit.is_precompiled_star || unit.is_precompiled_sub {
		return nil
	}
	fp := lf.prog.Filepath if lf.prog.Filepath != "" else "<stub>"
	fs := make_func_scope(c.arena, unit.id, fp, &lf.imports, enclosing_class, enclosing_object, "", has_this)
	if has_this {
		_ = bind_local(&fs, "this", false, false, enclosing_class)
	}
	return infer_concrete_expr_type(c, &fs, f.Init)
}

@(private = "file")
write_stub_method :: proc(
	b: ^strings.Builder,
	c: ^StCompiler,
	unit: ^PackageUnit,
	lf: ^LoadedFile,
	indent: string,
	raw_src: string,
	cur_pkg_id: string,
	pkg_to_alias: map[string]string,
	enclosing_class: string,
	enclosing_object: string,
	enclosing_enum: string,
	has_this: bool,
	owner_tparams: []string,
	m: ast.StMethodDecl,
	extra_self_param: ^ast.StParam = nil,
) {
	if m.IsMain {
		strings.write_string(b, indent)
		strings.write_string(b, "@main\n")
	}
	if m.IsTest {
		strings.write_string(b, indent)
		strings.write_string(b, "@test")
		if m.TestLabel != "" {
			strings.write_byte(b, '(')
			write_escaped_string_lit(b, m.TestLabel)
			strings.write_byte(b, ')')
		}
		strings.write_byte(b, '\n')
	}
	strings.write_string(b, indent)
	if m.IsPrivate {
		strings.write_string(b, "private ")
	}
	if m.IsOverride {
		strings.write_string(b, "override ")
	}
	strings.write_string(b, "def ")
	write_stub_ident(b, m.Name)
	write_stub_type_params(b, m.TypeParams, m.TypeBounds, cur_pkg_id, pkg_to_alias)
	if m.HasParens {
		strings.write_byte(b, '(')
		write_stub_params(b, m.Params, raw_src, cur_pkg_id, pkg_to_alias)
		strings.write_byte(b, ')')
	}
	ret_t := infer_method_return_type_for_stub(c, unit, lf, enclosing_class, enclosing_object, enclosing_enum, has_this, owner_tparams, m, extra_self_param)
	if ret_t != nil && (m.ReturnType != nil || is_stub_printable_type(ret_t, cur_pkg_id, pkg_to_alias)) {
		strings.write_string(b, ": ")
		write_stub_type(b, ret_t, cur_pkg_id, pkg_to_alias)
	}
	strings.write_string(b, " = null\n")
}

@(private = "file")
write_stub_field :: proc(
	b: ^strings.Builder,
	c: ^StCompiler,
	unit: ^PackageUnit,
	lf: ^LoadedFile,
	indent: string,
	cur_pkg_id: string,
	pkg_to_alias: map[string]string,
	enclosing_class: string,
	enclosing_object: string,
	in_class: bool,
	f: ast.StFieldDecl,
	arena: mem.Allocator,
) {
	if f.Pattern != nil {
		bound_map := make(map[string]bool, allocator = arena)
		collect_pattern_bindings(f.Pattern^, &bound_map)
		names := make([dynamic]string, 0, len(bound_map), arena)
		for k in bound_map do append(&names, k)
		slice.sort(names[:])
		for nm in names {
			strings.write_string(b, indent)
			if f.IsPrivate do strings.write_string(b, "private ")
			strings.write_string(b, "var " if f.IsVar else "val ")
			write_stub_ident(b, nm)
			strings.write_string(b, ": Any = null\n")
		}
		return
	}

	strings.write_string(b, indent)
	if f.IsPrivate {
		strings.write_string(b, "private ")
	}
	strings.write_string(b, "var " if f.IsVar else "val ")
	write_stub_ident(b, f.Name)
	ft := infer_field_type_for_stub(c, unit, lf, enclosing_class, enclosing_object, in_class, f)
	if ft != nil && (f.Type != nil || is_stub_printable_type(ft, cur_pkg_id, pkg_to_alias)) {
		strings.write_string(b, ": ")
		write_stub_type(b, ft, cur_pkg_id, pkg_to_alias)
	}
	if !in_class || f.Init != nil {
		strings.write_string(b, " = null")
	}
	strings.write_byte(b, '\n')
}

@(private = "file")
write_stub_selectors :: proc(b: ^strings.Builder, sels: []ast.StImportSelector) {
	strings.write_string(b, ".{")
	for sel, idx in sels {
		if idx > 0 do strings.write_string(b, ", ")
		if sel.IsWildcard {
			strings.write_byte(b, '*')
		} else if sel.LocalName != "" && sel.LocalName != sel.OrigName {
			write_stub_ident(b, sel.OrigName)
			strings.write_string(b, " as ")
			if sel.LocalName == "_" {
				strings.write_byte(b, '_')
			} else {
				write_stub_ident(b, sel.LocalName)
			}
		} else {
			write_stub_ident(b, sel.OrigName)
		}
	}
	strings.write_byte(b, '}')
}

@(private = "file")
generate_loaded_file_stub :: proc(
	c: ^StCompiler,
	unit: ^PackageUnit,
	lf: ^LoadedFile,
	arena: mem.Allocator,
) -> string {
	raw_src := lf.stub_source
	if raw_src == "" && lf.prog.Filepath != "" && lf.prog.Filepath != "<input>" {
		if s, ok := tok.read_source_file(lf.prog.Filepath, arena); ok {
			raw_src = s
		}
	}
	indent := detect_source_indent(raw_src)
	b := strings.builder_make(arena)

	if unit.declared_pkg != "" {
		pkg_syntax, _ := strings.replace_all(unit.declared_pkg, "/", ".", arena)
		strings.write_string(&b, "package ")
		strings.write_string(&b, pkg_syntax)
		strings.write_byte(&b, '\n')
	}

	pkg_to_alias := make(map[string]string, allocator = arena)
	for al, pid in lf.imports.aliases {
		pkg_to_alias[pid] = al
	}

	dep_alias_counter := 0
	emitted_dep_aliases := make(map[string]string, allocator = arena)
	get_or_emit_dep_alias :: proc(
		b: ^strings.Builder,
		orig_pid: string,
		emitted: ^map[string]string,
		pkg_to_alias: ^map[string]string,
		counter: ^int,
		arena: mem.Allocator,
	) -> string {
		if al, ok := emitted[orig_pid]; ok {
			return al
		}
		al := fmt.aprintf("__stardep_%d", counter^, allocator = arena)
		counter^ += 1
		emitted[orig_pid] = al
		if _, has := pkg_to_alias[orig_pid]; !has {
			pkg_to_alias[orig_pid] = al
		}
		strings.write_string(b, "import ")
		strings.write_string(b, al)
		strings.write_string(b, " \"__star_dep__/")
		strings.write_string(b, orig_pid)
		strings.write_string(b, "\"\n")
		return al
	}

	// Emit imports, rewriting any external disk package paths to bundled `__star_dep__/<pkg_id>` bindings
	for imp in lf.prog.Imports {
		mapped, has_mapped := lf.resolved_import_targets[imp.Path]
		if !has_mapped && (unit.is_precompiled_star || unit.is_precompiled_sub) && strings.has_prefix(imp.Path, "__star_dep__/") {
			old_pid := imp.Path[len("__star_dep__/"):]
			if unit.star_sub_units != nil {
				if sub_u, ok := unit.star_sub_units[old_pid]; ok {
					mapped = fmt.aprintf("__star_dep__/%s", sub_u.id, allocator = arena)
					has_mapped = true
				}
			}
		}

		if has_mapped && strings.has_prefix(mapped, "__star_owner__/") {
			rest := mapped[len("__star_owner__/"):]
			if hash := strings.last_index_byte(rest, '#'); hash > 0 {
				orig_pid := rest[:hash]
				owner_name := rest[hash + 1:]
				al := get_or_emit_dep_alias(&b, orig_pid, &emitted_dep_aliases, &pkg_to_alias, &dep_alias_counter, arena)
				if imp.IsUsing && len(imp.Selectors) == 0 {
					strings.write_string(&b, "import ")
					strings.write_string(&b, al)
					strings.write_byte(&b, '.')
					write_stub_ident(&b, owner_name)
					strings.write_string(&b, ".*\n")
				} else {
					if imp.IsUsing do strings.write_string(&b, "using ")
					strings.write_string(&b, "import ")
					strings.write_string(&b, al)
					strings.write_byte(&b, '.')
					write_stub_ident(&b, owner_name)
					write_stub_selectors(&b, imp.Selectors)
					strings.write_byte(&b, '\n')
				}
				continue
			}
		}

		if has_mapped && strings.has_prefix(mapped, "__star_dep__/") {
			orig_pid := mapped[len("__star_dep__/"):]
			if len(imp.Selectors) > 0 {
				al := get_or_emit_dep_alias(&b, orig_pid, &emitted_dep_aliases, &pkg_to_alias, &dep_alias_counter, arena)
				if imp.IsUsing do strings.write_string(&b, "using ")
				strings.write_string(&b, "import ")
				strings.write_string(&b, al)
				write_stub_selectors(&b, imp.Selectors)
				strings.write_byte(&b, '\n')
			} else {
				if imp.IsUsing do strings.write_string(&b, "using ")
				strings.write_string(&b, "import ")
				if imp.Alias != "" {
					if imp.Alias == "_" {
						strings.write_string(&b, "_ ")
					} else {
						write_stub_ident(&b, imp.Alias)
						strings.write_byte(&b, ' ')
						emitted_dep_aliases[orig_pid] = imp.Alias
						pkg_to_alias[orig_pid] = imp.Alias
					}
				}
				write_escaped_string_lit(&b, mapped)
				strings.write_byte(&b, '\n')
			}
			continue
		}

		// Built-in stdlib or same-file alias/owner import
		if len(imp.Selectors) > 0 {
			if imp.IsUsing do strings.write_string(&b, "using ")
			strings.write_string(&b, "import ")
			dot_path, _ := strings.replace_all(imp.Path, "/", ".", arena)
			strings.write_string(&b, dot_path)
			write_stub_selectors(&b, imp.Selectors)
			strings.write_byte(&b, '\n')
		} else if imp.IsUsing && !strings.contains_rune(imp.Path, '/') {
			strings.write_string(&b, "using import ")
			if imp.Alias != "" {
				write_stub_ident(&b, imp.Alias)
				strings.write_byte(&b, ' ')
			}
			write_escaped_string_lit(&b, imp.Path)
			strings.write_byte(&b, '\n')
		} else {
			if imp.IsUsing do strings.write_string(&b, "using ")
			strings.write_string(&b, "import ")
			if imp.Alias != "" {
				if imp.Alias == "_" {
					strings.write_string(&b, "_ ")
				} else {
					write_stub_ident(&b, imp.Alias)
					strings.write_byte(&b, ' ')
				}
			}
			write_escaped_string_lit(&b, imp.Path)
			strings.write_byte(&b, '\n')
		}
	}

	// Emit declaration stubs
	for decl in lf.prog.Decls {
		switch d in decl {
		case ast.StTopExpr:
			// executable script statement; omitted from declaration interface

		case ast.StTypeAliasDecl:
			if d.IsPrivate do strings.write_string(&b, "private ")
			strings.write_string(&b, "type ")
			write_stub_ident(&b, d.Name)
			write_stub_type_params(&b, d.TypeParams, d.TypeBounds, unit.id, pkg_to_alias)
			strings.write_string(&b, " = ")
			write_stub_type(&b, d.Target, unit.id, pkg_to_alias)
			strings.write_byte(&b, '\n')

		case ast.StTraitDecl:
			if d.Span.end > d.Span.start && d.Span.start >= 0 && d.Span.end <= len(raw_src) {
				raw_slice := raw_src[d.Span.start:d.Span.end]
				trimmed_raw := strings.trim_left_space(raw_slice)
				if d.IsPrivate && !strings.has_prefix(trimmed_raw, "private ") && !strings.has_prefix(trimmed_raw, "sealed private ") {
					strings.write_string(&b, "private ")
				}
				if d.IsSealed && !strings.has_prefix(trimmed_raw, "sealed ") && !strings.has_prefix(trimmed_raw, "private sealed ") {
					strings.write_string(&b, "sealed ")
				}
				strings.write_string(&b, raw_slice)
				strings.write_byte(&b, '\n')
			} else {
				if d.IsPrivate do strings.write_string(&b, "private ")
				if d.IsSealed do strings.write_string(&b, "sealed ")
				strings.write_string(&b, "trait ")
				write_stub_ident(&b, d.Name)
				write_stub_type_params(&b, d.TypeParams, d.TypeBounds, unit.id, pkg_to_alias)
				write_stub_extends(&b, d.Extends, d.ExtendTypes, unit.id, pkg_to_alias)
				if len(d.Fields) > 0 || len(d.Methods) > 0 {
					strings.write_string(&b, ":\n")
					for f in d.Fields {
						write_stub_field(&b, c, unit, lf, indent, unit.id, pkg_to_alias, "", "", true, f, arena)
					}
					for m in d.Methods {
						strings.write_string(&b, indent)
						strings.write_string(&b, "def ")
						write_stub_ident(&b, m.Name)
						write_stub_type_params(&b, m.TypeParams, m.TypeBounds, unit.id, pkg_to_alias)
						if m.HasParens {
							strings.write_byte(&b, '(')
							write_stub_params(&b, m.Params, raw_src, unit.id, pkg_to_alias)
							strings.write_byte(&b, ')')
						}
						if m.ReturnType != nil {
							strings.write_string(&b, ": ")
							write_stub_type(&b, m.ReturnType, unit.id, pkg_to_alias)
						}
						if m.Body != nil {
							strings.write_string(&b, " = null")
						}
						strings.write_byte(&b, '\n')
					}
				} else {
					strings.write_byte(&b, '\n')
				}
			}

		case ast.StClassDecl:
			qcls := pkg_qual(unit.id, d.Name, arena)
			if d.IsPrivate do strings.write_string(&b, "private ")
			if d.IsCase do strings.write_string(&b, "case ")
			strings.write_string(&b, "class ")
			write_stub_ident(&b, d.Name)
			write_stub_type_params(&b, d.TypeParams, d.TypeBounds, unit.id, pkg_to_alias)
			if d.HasPrimaryCtor {
				strings.write_byte(&b, '(')
				write_stub_params(&b, d.Params, raw_src, unit.id, pkg_to_alias)
				strings.write_byte(&b, ')')
			}
			write_stub_extends(&b, d.Extends, d.ExtendTypes, unit.id, pkg_to_alias)
			if len(d.Fields) > 0 || len(d.AuxCtors) > 0 || len(d.Methods) > 0 {
				strings.write_string(&b, ":\n")
				for f in d.Fields {
					write_stub_field(&b, c, unit, lf, indent, unit.id, pkg_to_alias, qcls, "", true, f, arena)
				}
				for aux in d.AuxCtors {
					strings.write_string(&b, indent)
					if aux.IsPrivate do strings.write_string(&b, "private ")
					strings.write_string(&b, "def this(")
					write_stub_params(&b, aux.Params, raw_src, unit.id, pkg_to_alias)
					if ctor_body_delegates_to_this(aux.Body) {
						strings.write_string(&b, ") = this()\n")
					} else {
						strings.write_string(&b, ") = null\n")
					}
				}
				for m in d.Methods {
					write_stub_method(&b, c, unit, lf, indent, raw_src, unit.id, pkg_to_alias, qcls, "", "", true, d.TypeParams, m)
				}
			} else {
				strings.write_byte(&b, '\n')
			}

		case ast.StObjectDecl:
			qobj := pkg_qual(unit.id, d.Name, arena)
			if d.IsPrivate do strings.write_string(&b, "private ")
			strings.write_string(&b, "object ")
			write_stub_ident(&b, d.Name)
			write_stub_extends(&b, d.Extends, d.ExtendTypes, unit.id, pkg_to_alias)
			if len(d.Fields) > 0 || len(d.Methods) > 0 {
				strings.write_string(&b, ":\n")
				for f in d.Fields {
					write_stub_field(&b, c, unit, lf, indent, unit.id, pkg_to_alias, "", qobj, false, f, arena)
				}
				for m in d.Methods {
					write_stub_method(&b, c, unit, lf, indent, raw_src, unit.id, pkg_to_alias, "", qobj, "", true, nil, m)
				}
			} else {
				strings.write_byte(&b, '\n')
			}

		case ast.StEnumDecl:
			qen := pkg_qual(unit.id, d.Name, arena)
			if d.IsPrivate do strings.write_string(&b, "private ")
			strings.write_string(&b, "enum ")
			write_stub_ident(&b, d.Name)
			write_stub_type_params(&b, d.TypeParams, d.TypeBounds, unit.id, pkg_to_alias)
			write_stub_extends(&b, d.Extends, d.ExtendTypes, unit.id, pkg_to_alias)
			strings.write_string(&b, ":\n")
			for ec in d.Cases {
				strings.write_string(&b, indent)
				strings.write_string(&b, "case ")
				write_stub_ident(&b, ec.Name)
				if ec.HasParens {
					strings.write_byte(&b, '(')
					write_stub_params(&b, ec.Params, raw_src, unit.id, pkg_to_alias)
					strings.write_byte(&b, ')')
				}
				strings.write_byte(&b, '\n')
			}
			for f in d.Fields {
				write_stub_field(&b, c, unit, lf, indent, unit.id, pkg_to_alias, "", "", false, f, arena)
			}
			for m in d.Methods {
				write_stub_method(&b, c, unit, lf, indent, raw_src, unit.id, pkg_to_alias, "", "", qen, true, d.TypeParams, m)
			}

		case ast.StMethodDecl:
			write_stub_method(&b, c, unit, lf, "", raw_src, unit.id, pkg_to_alias, "", "", "", false, nil, d)

		case ast.StFieldDecl:
			write_stub_field(&b, c, unit, lf, "", unit.id, pkg_to_alias, "", "", false, d, arena)

		case ast.StExtensionDecl:
			if len(d.Methods) > 0 {
				if d.IsPrivate do strings.write_string(&b, "private ")
				strings.write_string(&b, "extension ")
				write_stub_type_params(&b, d.TypeParams, d.TypeBounds, unit.id, pkg_to_alias)
				strings.write_byte(&b, '(')
				self_slice := []ast.StParam{d.SelfParam}
				write_stub_params(&b, self_slice, raw_src, unit.id, pkg_to_alias)
				strings.write_string(&b, "):\n")
				self_copy := d.SelfParam
				for m in d.Methods {
					write_stub_method(&b, c, unit, lf, indent, raw_src, unit.id, pkg_to_alias, "", "", "", false, d.TypeParams, m, &self_copy)
				}
			}
		}
	}

	return strings.to_string(b)
}

@(private = "file")
collect_pkg_const_bindings :: proc(
	table: map[string]int,
	pkg_id: string,
	arena: mem.Allocator,
) -> []inst.StarConstBinding {
	out := make([dynamic]inst.StarConstBinding, 0, arena)
	prefix := fmt.aprintf("%s/", pkg_id, allocator = arena) if pkg_id != "" else ""
	for k, cidx in table {
		if pkg_id == "" {
			if !strings.has_prefix(k, "pkg$") {
				append(&out, inst.StarConstBinding{name = strings.clone(k, arena), const_idx = cidx})
			}
		} else if strings.has_prefix(k, prefix) {
			append(&out, inst.StarConstBinding{name = strings.clone(k[len(prefix):], arena), const_idx = cidx})
		}
	}
	slice.sort_by(out[:], proc(a, b: inst.StarConstBinding) -> bool {
		return a.name < b.name
	})
	return out[:]
}

build_star_archive_meta :: proc(
	c: ^StCompiler,
	units: []^PackageUnit,
	is_library: bool,
) -> inst.StarArchiveMeta {
	arena := c.arena
	ordered_units := make([dynamic]^PackageUnit, 0, len(units), arena)
	for u in units {
		if u.is_root {
			append(&ordered_units, u)
		}
	}
	for u in units {
		if !u.is_root {
			append(&ordered_units, u)
		}
	}

	pkgs := make([]inst.StarPackageEntry, len(ordered_units), arena)
	for u, idx in ordered_units {
		stubs := make([]string, len(u.files), arena)
		for &lf, fi in u.files {
			stubs[fi] = generate_loaded_file_stub(c, u, &lf, arena)
		}
		pkgs[idx] = inst.StarPackageEntry {
			orig_pkg_id         = "" if u.is_root else u.id,
			declared_pkg        = u.declared_pkg,
			is_exported         = u.is_root,
			stub_files          = stubs,
			pure_objects        = collect_pkg_const_bindings(c.pure_objects, u.id, arena),
			comptime_obj_fields = collect_pkg_const_bindings(c.comptime_obj_fields, u.id, arena),
			comptime_vars       = collect_pkg_const_bindings(c.comptime_vars, u.id, arena),
		}
	}

	main_name := c.main_func_key
	if slash := strings.last_index_byte(main_name, '/'); slash >= 0 {
		main_name = main_name[slash + 1:]
	}

	return inst.StarArchiveMeta {
		version    = inst.STAR_VERSION,
		has_meta   = true,
		is_library = is_library,
		main_func  = main_name,
		packages   = pkgs,
	}
}

// ============================================================================
// Precompiled `.star` Library Bytecode & Constant Pool Relocator
// ============================================================================

is_star_branch_label :: proc(s: string) -> bool {
	if len(s) < 2 || s[0] != 'L' do return false
	for i in 1 ..< len(s) {
		if s[i] < '0' || s[i] > '9' do return false
	}
	return true
}

remap_star_qname :: proc(lib: ^LoadedStarLib, q: string, arena: mem.Allocator) -> string {
	if strings.has_prefix(q, "pkg$") {
		if slash := strings.index_byte(q, '/'); slash > 0 {
			old_pid := q[:slash]
			rest := q[slash + 1:]
			if new_pid, ok := lib.pkg_id_map[old_pid]; ok {
				return fmt.aprintf("%s/%s", new_pid, rest, allocator = arena)
			}
		}
		return q
	}
	root_pid := lib.pkg_id_map[""]
	if root_pid == "" {
		return q
	}
	return fmt.aprintf("%s/%s", root_pid, q, allocator = arena)
}

remap_star_struct_type :: proc(lib: ^LoadedStarLib, s: string, arena: mem.Allocator) -> string {
	if strings.has_prefix(s, "object$") {
		return fmt.aprintf("object$%s", remap_star_qname(lib, s[7:], arena), allocator = arena)
	}
	if strings.has_prefix(s, "pkg$") || lib.root_types[s] {
		return remap_star_qname(lib, s, arena)
	}
	return s
}

remap_star_variant_tag :: proc(lib: ^LoadedStarLib, s: string, arena: mem.Allocator) -> string {
	if hash := strings.last_index_byte(s, '#'); hash > 0 {
		enum_part := s[:hash]
		case_part := s[hash + 1:]
		if strings.has_prefix(enum_part, "pkg$") || lib.root_types[enum_part] {
			return fmt.aprintf("%s#%s", remap_star_qname(lib, enum_part, arena), case_part, allocator = arena)
		}
	}
	return s
}

remap_star_istype_desc :: proc(lib: ^LoadedStarLib, s: string, arena: mem.Allocator) -> string {
	if strings.has_prefix(s, "object$") {
		return fmt.aprintf("object$%s", remap_star_qname(lib, s[7:], arena), allocator = arena)
	}
	if strings.has_prefix(s, "enum$") {
		return fmt.aprintf("enum$%s", remap_star_qname(lib, s[5:], arena), allocator = arena)
	}
	if strings.has_prefix(s, "pkg$") || lib.root_types[s] {
		return remap_star_qname(lib, s, arena)
	}
	return s
}

remap_star_global_name :: proc(lib: ^LoadedStarLib, s: string, arena: mem.Allocator) -> string {
	if strings.has_prefix(s, "topvar$") {
		return fmt.aprintf("topvar$%s", remap_star_qname(lib, s[7:], arena), allocator = arena)
	}
	if strings.has_prefix(s, "object$") {
		return fmt.aprintf("object$%s", remap_star_qname(lib, s[7:], arena), allocator = arena)
	}
	return s
}

@(private = "file")
split_impl_owner_and_trait :: proc(rest: string) -> (owner: string, qtrait: string, ok: bool) {
	idx := 0
	if strings.has_prefix(rest, "object$") {
		idx = 7
	} else if strings.has_prefix(rest, "enum$") {
		idx = 5
	}
	if strings.has_prefix(rest[idx:], "pkg$") {
		idx += 4
		for idx < len(rest) && rest[idx] != '$' {
			idx += 1
		}
		if idx < len(rest) && rest[idx] == '$' {
			idx += 1
		}
	}
	sep := strings.index_byte(rest[idx:], '$')
	if sep < 0 {
		return "", "", false
	}
	split_pos := idx + sep
	return rest[:split_pos], rest[split_pos + 1:], true
}

remap_star_impl_label :: proc(lib: ^LoadedStarLib, lbl: string, arena: mem.Allocator) -> string {
	if !strings.has_prefix(lbl, "$impl$") {
		return lbl
	}
	owner, qtr, ok := split_impl_owner_and_trait(lbl[6:])
	if !ok {
		return lbl
	}
	new_owner := remap_star_istype_desc(lib, owner, arena)
	new_tr := remap_star_istype_desc(lib, qtr, arena)
	return fmt.aprintf("$impl$%s$%s", new_owner, new_tr, allocator = arena)
}

remap_star_code_label :: proc(lib: ^LoadedStarLib, lbl: string, arena: mem.Allocator) -> string {
	if strings.has_prefix(lbl, "__lambda_") {
		return fmt.aprintf("__lambda_star%d_%s", lib.lib_uid, lbl[9:], allocator = arena)
	}
	if strings.has_prefix(lbl, "__init_obj$") {
		return fmt.aprintf("__init_obj$%s", remap_star_qname(lib, lbl[11:], arena), allocator = arena)
	}
	if strings.has_prefix(lbl, "top$") {
		return fmt.aprintf("top$%s", remap_star_qname(lib, lbl[4:], arena), allocator = arena)
	}
	if strings.has_prefix(lbl, "ctor$") {
		return fmt.aprintf("ctor$%s", remap_star_qname(lib, lbl[5:], arena), allocator = arena)
	}
	if strings.has_prefix(lbl, "init$") {
		return fmt.aprintf("init$%s", remap_star_qname(lib, lbl[5:], arena), allocator = arena)
	}
	if strings.has_prefix(lbl, "object$") {
		return fmt.aprintf("object$%s", remap_star_qname(lib, lbl[7:], arena), allocator = arena)
	}
	if strings.has_prefix(lbl, "enum$") {
		return fmt.aprintf("enum$%s", remap_star_qname(lib, lbl[5:], arena), allocator = arena)
	}
	if strings.has_prefix(lbl, "$impl$") {
		return remap_star_impl_label(lib, lbl, arena)
	}
	return remap_star_qname(lib, lbl, arena)
}

RelocatedStarState :: struct {
	const_base:       int,
	start_main_pc:    int,
	init_end_pc:      int,
	pc_entry_labels:  map[int][dynamic]string,
	pc_primary_label: map[int]string,
	pc_branch_label:  map[int]string,
}

relocate_star_instruction_range :: proc(
	c: ^StCompiler,
	lib: ^LoadedStarLib,
	st: ^RelocatedStarState,
	start_pc: int,
	end_pc: int,
	emit_entry_labels: bool,
	dst: ^[dynamic]^inst.LabeledInstruction,
) {
	arena := c.arena
	bc := lib.bytecode
	for pc in start_pc ..< end_pc {
		if emit_entry_labels {
			if elbls, has_e := st.pc_entry_labels[pc]; has_e {
				for el in elbls {
					append(dst, inst.str_to_labeled_inst(el, arena))
				}
			}
		}
		if blbl, has_b := st.pc_branch_label[pc]; has_b {
			append(dst, inst.str_to_labeled_inst(blbl, arena))
		}

		ins := bc[pc]
		#partial switch ins.opcode {
		case .Jump, .JumpIf, .JumpIfNot, .Call, .MakeClosure:
			if ins.operand != nil && ins.operand.?.kind == i64 {
				tpc := int(ins.operand.?.value.(i64))
				tlbl, has_p := st.pc_primary_label[tpc]
				if !has_p {
					tlbl = st.pc_branch_label[tpc]
				}
				append(dst, inst.instruction(ins.opcode, types.data(tlbl, arena), arena))
				continue
			}

		case .PushConst:
			if ins.operand != nil && ins.operand.?.kind == i64 {
				old_cidx := int(ins.operand.?.value.(i64))
				append(dst, inst.instruction(.PushConst, types.data(i64(old_cidx + st.const_base), nil), arena))
				continue
			}

		case .MakeStruct:
			if ins.operand != nil && ins.operand.?.kind == string {
				s := ins.operand.?.value.(string)
				append(dst, inst.instruction(.MakeStruct, types.data(remap_star_struct_type(lib, s, arena), arena), arena))
				continue
			}

		case .MakeVariant, .MatchTag:
			if ins.operand != nil && ins.operand.?.kind == string {
				s := ins.operand.?.value.(string)
				append(dst, inst.instruction(ins.opcode, types.data(remap_star_variant_tag(lib, s, arena), arena), arena))
				continue
			}

		case .IsType:
			if ins.operand != nil && ins.operand.?.kind == string {
				s := ins.operand.?.value.(string)
				append(dst, inst.instruction(.IsType, types.data(remap_star_istype_desc(lib, s, arena), arena), arena))
				continue
			}

		case .Load:
			if ins.operand != nil && ins.operand.?.kind == string {
				s := ins.operand.?.value.(string)
				append(dst, inst.instruction(.Load, types.data(remap_star_global_name(lib, s, arena), arena), arena))
				continue
			}

		case .Push:
			if ins.operand != nil && ins.operand.?.kind == string && pc + 1 < end_pc && bc[pc + 1].opcode == .Store {
				s := ins.operand.?.value.(string)
				if strings.has_prefix(s, "topvar$") || strings.has_prefix(s, "object$") {
					append(dst, inst.instruction(.Push, types.data(remap_star_global_name(lib, s, arena), arena), arena))
					continue
				}
			}
		}

		append(dst, inst.instruction(ins.opcode, ins.operand, arena))
	}
	if blbl_end, has_end := st.pc_branch_label[end_pc]; has_end {
		append(dst, inst.str_to_labeled_inst(blbl_end, arena))
	}
}

link_star_library_defs :: proc(c: ^StCompiler, lib: ^LoadedStarLib) -> RelocatedStarState {
	arena := c.arena
	const_base := len(c.consts^)

	// 1. Relocate Constant Pool entries
	for ce in lib.consts {
		nce := ce
		if len(ce.elems) > 0 {
			nelems := make([]int, len(ce.elems), arena)
			for el, i in ce.elems {
				nelems[i] = el + const_base
			}
			nce.elems = nelems
		}
		if len(ce.fields) > 0 {
			nfields := make([]heap.ConstField, len(ce.fields), arena)
			for cf, i in ce.fields {
				nfields[i] = heap.ConstField{
					name      = strings.clone(cf.name, arena),
					const_idx = cf.const_idx + const_base,
				}
			}
			nce.fields = nfields
		}
		#partial switch ce.kind {
		case .Struct:
			nce.str_name = remap_star_struct_type(lib, ce.str_name, arena)
		case .Variant:
			nce.str_name = remap_star_variant_tag(lib, ce.str_name, arena)
		case .Closure:
			nce.str_name = remap_star_code_label(lib, ce.str_name, arena)
		}
		append(c.consts, nce)
	}

	// 2. Restore compile-time folding bindings (`pure_objects`, `comptime_obj_fields`, `comptime_vars`)
	for spkg in lib.meta.packages {
		new_pid, has_pid := lib.pkg_id_map[spkg.orig_pkg_id]
		if !has_pid do continue
		for b_po in spkg.pure_objects {
			c.pure_objects[pkg_qual(new_pid, b_po.name, arena)] = b_po.const_idx + const_base
		}
		for b_cof in spkg.comptime_obj_fields {
			c.comptime_obj_fields[pkg_qual(new_pid, b_cof.name, arena)] = b_cof.const_idx + const_base
		}
		for b_cv in spkg.comptime_vars {
			c.comptime_vars[pkg_qual(new_pid, b_cv.name, arena)] = b_cv.const_idx + const_base
		}
	}

	// 3. Index definitions & branch targets in `lib.bytecode`
	bc_len := len(lib.bytecode)
	start_main_pc := 0
	if sm, ok := lib.methods["__start_main"]; ok {
		start_main_pc = sm
	}
	init_end_pc := bc_len
	if em, ok := lib.methods["__entry_main"]; ok && em >= start_main_pc && em <= bc_len {
		init_end_pc = em
	} else {
		for init_end_pc > start_main_pc && lib.bytecode[init_end_pc - 1].opcode == .Halt {
			init_end_pc -= 1
		}
	}

	def_start_pc := 1 if (start_main_pc > 0 && lib.bytecode[0].opcode == .Jump) else 0

	st := RelocatedStarState {
		const_base       = const_base,
		start_main_pc    = start_main_pc,
		init_end_pc      = init_end_pc,
		pc_entry_labels  = make(map[int][dynamic]string, allocator = arena),
		pc_primary_label = make(map[int]string, allocator = arena),
		pc_branch_label  = make(map[int]string, allocator = arena),
	}

	// Sort method keys for deterministic label ordering
	mkeys := make([dynamic]string, 0, len(lib.methods), arena)
	for k in lib.methods {
		append(&mkeys, k)
	}
	slice.sort(mkeys[:])

	impl_labels := make([dynamic]string, 0, arena)
	for orig_lbl in mkeys {
		pc := lib.methods[orig_lbl]
		if strings.has_prefix(orig_lbl, "$impl$") {
			append(&impl_labels, remap_star_impl_label(lib, orig_lbl, arena))
			continue
		}
		if orig_lbl == "__start_main" ||
		   orig_lbl == "__entry_main" ||
		   strings.has_prefix(orig_lbl, "test$") ||
		   is_star_branch_label(orig_lbl) {
			continue
		}
		if pc >= def_start_pc && pc < start_main_pc {
			remapped := remap_star_code_label(lib, orig_lbl, arena)
			if _, exists := st.pc_entry_labels[pc]; !exists {
				st.pc_entry_labels[pc] = make([dynamic]string, 0, 2, arena)
				st.pc_primary_label[pc] = remapped
			}
			append(&st.pc_entry_labels[pc], remapped)
		}
	}

	// Assign fresh `L<id>` internal branch labels for any unlabeled control-flow target PCs
	scan_ranges := [2][2]int{{def_start_pc, start_main_pc}, {start_main_pc, init_end_pc}}
	for rng in scan_ranges {
		for pc in rng[0] ..< rng[1] {
			ins := lib.bytecode[pc]
			#partial switch ins.opcode {
			case .Jump, .JumpIf, .JumpIfNot, .Call, .MakeClosure:
				if ins.operand != nil && ins.operand.?.kind == i64 {
					tpc := int(ins.operand.?.value.(i64))
					if _, has_p := st.pc_primary_label[tpc]; !has_p {
						if _, has_b := st.pc_branch_label[tpc]; !has_b {
							st.pc_branch_label[tpc] = st_new_label(c)
						}
					}
				}
			}
		}
	}

	if start_main_pc > def_start_pc {
		relocate_star_instruction_range(c, lib, &st, def_start_pc, start_main_pc, true, &c.code_defs)
	}
	for impl_lbl in impl_labels {
		append(&c.code_defs, inst.str_to_labeled_inst(impl_lbl, arena))
	}

	return st
}

emit_star_library_init :: proc(c: ^StCompiler, lib: ^LoadedStarLib, st: ^RelocatedStarState) {
	if st.init_end_pc > st.start_main_pc {
		relocate_star_instruction_range(c, lib, st, st.start_main_pc, st.init_end_pc, false, &c.emitter.code)
	}
}
