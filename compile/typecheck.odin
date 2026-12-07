package compile

import "core:fmt"
import "core:os"
import "core:strings"

import "../ast"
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
					fmt.eprintfln("%s: Compile error: method '%s' is private to class '%s'", src_loc(fs.filepath), member, disp)
					compile_exit(fs.filepath)
				}
				return
			}
		}
		for f in cls.Fields {
			if f.Name == member {
				if f.IsPrivate {
					fmt.eprintfln("%s: Compile error: field '%s' is private to class '%s'", src_loc(fs.filepath), member, disp)
					compile_exit(fs.filepath)
				}
				return
			}
		}
		for p in cls.Params {
			if p.Name == member {
				if !cls.IsCase && !p.IsVal && !p.IsVar {
					fmt.eprintfln("%s: Compile error: constructor parameter '%s' is private to class '%s' (declare 'val' or 'var' to expose)", src_loc(fs.filepath), member, disp)
					compile_exit(fs.filepath)
				}
				return
			}
		}
	}

	if obj, is_obj := c.objects[owner_qkey]; is_obj {
		for m in obj.Methods {
			if m.Name == member {
				if m.IsPrivate {
					fmt.eprintfln("%s: Compile error: method '%s' is private to object '%s'", src_loc(fs.filepath), member, disp)
					compile_exit(fs.filepath)
				}
				return
			}
		}
		for f in obj.Fields {
			if f.Name == member {
				if f.IsPrivate {
					fmt.eprintfln("%s: Compile error: field '%s' is private to object '%s'", src_loc(fs.filepath), member, disp)
					compile_exit(fs.filepath)
				}
				return
			}
		}
	}

	if en, is_en := c.enum_decls[owner_qkey]; is_en {
		for m in en.Methods {
			if m.Name == member {
				if m.IsPrivate {
					fmt.eprintfln("%s: Compile error: method '%s' is private to enum '%s'", src_loc(fs.filepath), member, disp)
					compile_exit(fs.filepath)
				}
				return
			}
		}
		for f in en.Fields {
			if f.Name == member {
				if f.IsPrivate {
					fmt.eprintfln("%s: Compile error: field '%s' is private to enum '%s'", src_loc(fs.filepath), member, disp)
					compile_exit(fs.filepath)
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
					fmt.eprintfln("%s: Compile error: cannot reassign immutable 'val' field '%s' on '%s'", src_loc(fs.filepath), member, disp)
					compile_exit(fs.filepath)
				}
				return
			}
		}
		for p in cls.Params {
			if p.Name == member {
				if !p.IsVar {
					fmt.eprintfln("%s: Compile error: cannot reassign immutable 'val' field '%s' on '%s'", src_loc(fs.filepath), member, disp)
					compile_exit(fs.filepath)
				}
				return
			}
		}
		if tr_site_f, ok_tf := find_field_in_traits(c, cls, owner_qkey, member); ok_tf {
			if !tr_site_f.IsVar {
				fmt.eprintfln("%s: Compile error: cannot reassign immutable trait 'val' field '%s' on '%s'", src_loc(fs.filepath), member, disp)
				compile_exit(fs.filepath)
			}
		}
	}

	if obj, is_obj := c.objects[owner_qkey]; is_obj {
		for f in obj.Fields {
			if f.Name == member {
				if !f.IsVar {
					fmt.eprintfln("%s: Compile error: cannot reassign immutable 'val' field '%s' on object '%s'", src_loc(fs.filepath), member, disp)
					compile_exit(fs.filepath)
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
	if pat.EnumName != "" {
		if dot := strings.last_index_byte(pat.EnumName, '.'); dot > 0 {
			pkg_alias := pat.EnumName[:dot]
			enum_name := pat.EnumName[dot + 1:]
			if tpkg, is_p := resolve_import_alias(c, fs, pkg_alias); is_p {
				qen := pkg_qual(tpkg, enum_name, c.arena)
				if emap, ok := c.enums[qen]; ok {
					ec, has_ec := emap[pat.TagName]
					if !has_ec {
						fmt.eprintfln("%s: Compile error: unknown case '%s' on enum '%s'", src_loc(fs.filepath), pat.TagName, enum_name)
						compile_exit(fs.filepath)
					}
					if pat.HasParens && len(pat.SubPatterns) != len(ec.Params) {
						fmt.eprintfln("%s: Compile error: pattern '%s.%s' expects %d field(s), got %d", src_loc(fs.filepath), enum_name, pat.TagName, len(ec.Params), len(pat.SubPatterns))
						compile_exit(fs.filepath)
					}
					return
				}
			}
		}
		if tpkg, is_p := resolve_import_alias(c, fs, pat.EnumName); is_p {
			q := pkg_qual(tpkg, pat.TagName, c.arena)
			if cls, ok := c.classes[q]; ok {
				if !cls.IsCase {
					fmt.eprintfln("%s: Compile error: cannot destructure non-case class '%s' in pattern", src_loc(fs.filepath), cls.Name)
					compile_exit(fs.filepath)
				}
				if pat.HasParens && len(pat.SubPatterns) != len(cls.Params) {
					fmt.eprintfln("%s: Compile error: pattern '%s' expects %d field(s), got %d", src_loc(fs.filepath), cls.Name, len(cls.Params), len(pat.SubPatterns))
					compile_exit(fs.filepath)
				}
				return
			}
		}
		if _, emap, is_en := resolve_pkg_enum(c, fs, pat.EnumName); is_en {
			ec, has_ec := emap[pat.TagName]
			if !has_ec {
				fmt.eprintfln("%s: Compile error: unknown case '%s' on enum '%s'", src_loc(fs.filepath), pat.TagName, pat.EnumName)
				compile_exit(fs.filepath)
			}
			if pat.HasParens && len(pat.SubPatterns) != len(ec.Params) {
				fmt.eprintfln("%s: Compile error: pattern '%s.%s' expects %d field(s), got %d", src_loc(fs.filepath), pat.EnumName, pat.TagName, len(ec.Params), len(pat.SubPatterns))
				compile_exit(fs.filepath)
			}
			return
		}
		return
	}

	if qcls, is_cls := resolve_pkg_class(c, fs, pat.TagName); is_cls {
		cls := c.classes[qcls]
		if !cls.IsCase && pat.HasParens {
			fmt.eprintfln("%s: Compile error: cannot destructure non-case class '%s' in pattern", src_loc(fs.filepath), cls.Name)
			compile_exit(fs.filepath)
		}
		if cls.IsCase && pat.HasParens && len(pat.SubPatterns) != len(cls.Params) {
			fmt.eprintfln("%s: Compile error: pattern '%s' expects %d field(s), got %d", src_loc(fs.filepath), cls.Name, len(cls.Params), len(pat.SubPatterns))
			compile_exit(fs.filepath)
		}
		return
	}

	if _, ec, is_ec := resolve_imported_enum_case(c, fs, pat.TagName); is_ec {
		if pat.HasParens && len(pat.SubPatterns) != len(ec.Params) {
			fmt.eprintfln("%s: Compile error: pattern '%s' expects %d field(s), got %d", src_loc(fs.filepath), pat.TagName, len(ec.Params), len(pat.SubPatterns))
			compile_exit(fs.filepath)
		}
	}
}

is_unconditional_wildcard :: proc(pat: ast.StPattern) -> bool {
	if wp, is_wp := pat.(ast.StWildcardPattern); is_wp {
		return wp.TypeFilter == nil
	}
	return false
}

short_named_type :: proc(t: ^ast.StType) -> string {
	if t == nil do return ""
	if nt, ok := t^.(ast.StNamedType); ok {
		name := nt.Name
		if dot := strings.last_index_byte(name, '.'); dot >= 0 do name = name[dot + 1:]
		return name
	}
	return ""
}

// True when `pat` matches every value of a field declared as `field_t`.
is_irrefutable_subpattern :: proc(c: ^StCompiler, fs: ^FuncScope, pat: ast.StPattern, field_t: ^ast.StType) -> bool {
	switch p in pat {
	case ast.StWildcardPattern:
		if p.TypeFilter == nil do return true
		fname := short_named_type(field_t)
		return fname != "" && fname == short_named_type(p.TypeFilter)
	case ast.StTuplePattern:
		elem_ts: []^ast.StType = nil
		if field_t != nil {
			if tt, ok := field_t^.(ast.StTupleType); ok && len(tt.ElemTypes) == len(p.Elems) do elem_ts = tt.ElemTypes
		}
		for e, idx in p.Elems {
			et: ^ast.StType = nil
			if elem_ts != nil do et = elem_ts[idx]
			if !is_irrefutable_subpattern(c, fs, e, et) do return false
		}
		return true
	case ast.StVariantPattern:
		_, cls, is_cc, is_cv := resolve_variant_pattern_target(c, fs, p)
		if !is_cc || is_cv do return false
		if short_named_type(field_t) != cls.Name do return false
		for sub, idx in p.SubPatterns {
			st: ^ast.StType = nil
			if idx < len(cls.Params) do st = cls.Params[idx].Type
			if !is_irrefutable_subpattern(c, fs, sub, st) do return false
		}
		return true
	case ast.StOrPattern:
		return is_irrefutable_subpattern(c, fs, p.Left^, field_t) || is_irrefutable_subpattern(c, fs, p.Right^, field_t)
	case ast.StLitPattern, ast.StConsPattern, ast.StListPattern:
		return false
	}
	return false
}

collect_covered_enum_cases :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	pat: ast.StPattern,
	target_qenum: string,
	emap: map[string]ast.StEnumCase,
	covered: ^map[string]bool,
) -> (caught_all: bool) {
	switch p in pat {
	case ast.StWildcardPattern:
		if p.TypeFilter == nil {
			return true
		}
		tq := infer_static_type_qkey(c, fs, p.TypeFilter, nil)
		if tq == target_qenum {
			return true
		}
	case ast.StOrPattern:
		l_all := collect_covered_enum_cases(c, fs, p.Left^, target_qenum, emap, covered)
		r_all := collect_covered_enum_cases(c, fs, p.Right^, target_qenum, emap, covered)
		return l_all || r_all
	case ast.StVariantPattern:
		mtag, _, is_cc, is_cv := resolve_variant_pattern_target(c, fs, p)
		if is_cc || is_cv do return false
		// Every subpattern must be irrefutable for its field (e.g. `case Expr.Add(_, _)` or
		// `case Shape.Dot(Point(x, y))` where `Point` is a case class field type).
		case_short := mtag
		if hash := strings.last_index_byte(mtag, '#'); hash >= 0 {
			case_short = mtag[hash + 1:]
		}
		ec, has_ec := emap[case_short]
		for sub, idx in p.SubPatterns {
			field_t: ^ast.StType = nil
			if has_ec && idx < len(ec.Params) do field_t = ec.Params[idx].Type
			if !is_irrefutable_subpattern(c, fs, sub, field_t) {
				return false
			}
		}
		if hash := strings.last_index_byte(mtag, '#'); hash >= 0 {
			owner := mtag[:hash]
			if owner != target_qenum {
				return false
			}
			case_short = mtag[hash + 1:]
		}
		if _, exists := emap[case_short]; exists {
			covered[case_short] = true
		}
	case ast.StLitPattern, ast.StTuplePattern, ast.StConsPattern, ast.StListPattern:
		return false
	}
	return false
}

check_match_exhaustiveness :: proc(c: ^StCompiler, fs: ^FuncScope, m: ast.StMatch) {
	scrut_qtype := infer_static_type_qkey(c, fs, nil, m.Scrutinee)
	if scrut_qtype == "" {
		if _, is_this := m.Scrutinee^.(ast.StIdent); is_this && m.Scrutinee^.(ast.StIdent).Name == "this" && fs.enclosing_enum != "" {
			scrut_qtype = fs.enclosing_enum
		}
	}
	if scrut_qtype == "" do return

	emap, is_enum := c.enums[scrut_qtype]
	if !is_enum || len(emap) == 0 do return

	covered := make(map[string]bool, allocator = c.arena)
	for mc in m.Cases {
		if mc.Guard != nil do continue
		if collect_covered_enum_cases(c, fs, mc.Pattern, scrut_qtype, emap, &covered) {
			return
		}
	}

	en_decl := c.enum_decls[scrut_qtype]
	for ec in en_decl.Cases {
		if !covered[ec.Name] {
			fmt.eprintfln(
				"%s: Compile error: non-exhaustive match on enum '%s' (missing case '%s')",
				src_loc(fs.filepath),
				en_decl.Name,
				ec.Name,
			)
			compile_exit(fs.filepath)
		}
	}
}

// ============================================================================
// Static & Generic Type Compatibility Verification
// ============================================================================

make_named_type :: proc(name: string, targs: []^ast.StType, arena := context.allocator) -> ^ast.StType {
	t := new(ast.StType, arena)
	t^ = ast.StNamedType{Name = name, TypeArgs = targs}
	return t
}

format_st_type :: proc(t: ^ast.StType, arena := context.allocator) -> string {
	if t == nil do return "<unknown>"
	switch x in t^ {
	case ast.StNamedType:
		if len(x.TypeArgs) == 0 {
			return short_qkey_display(x.Name)
		}
		b := strings.builder_make(arena)
		strings.write_string(&b, short_qkey_display(x.Name))
		strings.write_byte(&b, '[')
		for ta, idx in x.TypeArgs {
			if idx > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, format_st_type(ta, arena))
		}
		strings.write_byte(&b, ']')
		return strings.to_string(b)
	case ast.StTupleType:
		b := strings.builder_make(arena)
		strings.write_byte(&b, '(')
		for el, idx in x.ElemTypes {
			if idx > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, format_st_type(el, arena))
		}
		strings.write_byte(&b, ')')
		return strings.to_string(b)
	case ast.StFuncType:
		return "<fn>"
	}
	return "<unknown>"
}

is_active_type_param :: proc(fs: ^FuncScope, name: string) -> bool {
	if fs.active_type_params == nil do return false
	return fs.active_type_params[name]
}

canonicalize_type_head :: proc(c: ^StCompiler, fs: ^FuncScope, raw_name: string) -> string {
	switch raw_name {
	case "Int", "Long", "Byte", "UInt", "Double", "Float", "Boolean", "Char", "String", "Unit", "Any",
	     "List", "Seq", "Array", "Option", "Result", "IoError", "NetError",
	     "Bytes", "ArrayBuffer", "Deque", "PriorityQueue", "Map", "MutableMap", "Set", "MutableSet",
	     "StringBuilder", "Regex", "RegexMatch", "File", "SeekFrom", "FileStat", "DirEntry",
	     "ProcessResult", "ChildProcess", "DateTime":
		return raw_name
	}
	if dot := strings.index_byte(raw_name, '.'); dot > 0 {
		pkg_alias := raw_name[:dot]
		member := raw_name[dot + 1:]
		if tpkg, is_p := resolve_import_alias(c, fs, pkg_alias); is_p {
			return pkg_qual(tpkg, member, c.arena)
		}
	}
	if qcls, ok := resolve_pkg_class(c, fs, raw_name); ok do return qcls
	if qen, _, ok := resolve_pkg_enum(c, fs, raw_name); ok do return qen
	if qtr, ok := resolve_pkg_trait(c, fs.pkg_id, fs.file_imports, raw_name); ok do return qtr
	if qobj, ok := resolve_pkg_object(c, fs, raw_name); ok do return qobj
	return raw_name
}

substitute_type_params :: proc(t: ^ast.StType, bindings: map[string]^ast.StType, arena := context.allocator) -> ^ast.StType {
	if t == nil || len(bindings) == 0 do return t
	switch x in t^ {
	case ast.StNamedType:
		if len(x.TypeArgs) == 0 {
			if bound, ok := bindings[x.Name]; ok && bound != nil {
				return bound
			}
			return t
		}
		new_args := make([]^ast.StType, len(x.TypeArgs), arena)
		for ta, idx in x.TypeArgs {
			new_args[idx] = substitute_type_params(ta, bindings, arena)
		}
		return make_named_type(x.Name, new_args, arena)
	case ast.StTupleType:
		new_elems := make([]^ast.StType, len(x.ElemTypes), arena)
		for el, idx in x.ElemTypes {
			new_elems[idx] = substitute_type_params(el, bindings, arena)
		}
		out := new(ast.StType, arena)
		out^ = ast.StTupleType{ElemTypes = new_elems}
		return out
	case ast.StFuncType:
		new_params := make([]^ast.StType, len(x.ParamTypes), arena)
		for pt, idx in x.ParamTypes {
			new_params[idx] = substitute_type_params(pt, bindings, arena)
		}
		out := new(ast.StType, arena)
		out^ = ast.StFuncType{
			ParamTypes = new_params,
			ReturnType = substitute_type_params(x.ReturnType, bindings, arena),
		}
		return out
	}
	return t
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
			if _, exists := bindings[pt.Name]; !exists {
				bindings[pt.Name] = resolved_a
			}
			return
		}
		if at, is_at := resolved_a^.(ast.StNamedType); is_at && len(pt.TypeArgs) == len(at.TypeArgs) {
			for idx in 0 ..< len(pt.TypeArgs) {
				unify_param_type(c, fs, pt.TypeArgs[idx], at.TypeArgs[idx], tparam_set, bindings)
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

infer_concrete_expr_type :: proc(c: ^StCompiler, fs: ^FuncScope, expr: ^ast.StExpr) -> ^ast.StType {
	if expr == nil do return nil
	#partial switch e in expr^ {
	case ast.StIntLit:
		return make_named_type("Int", nil, c.arena)
	case ast.StFloatLit:
		return make_named_type("Double", nil, c.arena)
	case ast.StBoolLit:
		return make_named_type("Boolean", nil, c.arena)
	case ast.StCharLit:
		return make_named_type("Char", nil, c.arena)
	case ast.StStringLit:
		return make_named_type("String", nil, c.arena)
	case ast.StBinary:
		if e.Op == "+" {
			lt := infer_concrete_expr_type(c, fs, e.Left)
			rt := infer_concrete_expr_type(c, fs, e.Right)
			if lt != nil {
				if lnt, ok := lt^.(ast.StNamedType); ok && lnt.Name == "String" {
					return lt
				}
			}
			if rt != nil {
				if rnt, ok := rt^.(ast.StNamedType); ok && rnt.Name == "String" {
					return rt
				}
			}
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
	case ast.StIdent:
		if lb, ok := lookup_local(fs, e.Name); ok {
			if lb.static_type != nil do return lb.static_type
			if lb.type_qkey != "" do return make_named_type(lb.type_qkey, nil, c.arena)
			return nil
		}
		if _, vd, ok := resolve_pkg_var(c, fs, e.Name); ok && vd.Type != nil {
			return vd.Type
		}
		if qen, _, is_ec := resolve_imported_enum_case(c, fs, e.Name); is_ec {
			en := c.enum_decls[qen]
			if len(en.TypeParams) == 0 {
				return make_named_type(qen, nil, c.arena)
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
			if id.Name == "List" || id.Name == "Array" {
				if len(e.TypeArgs) == 1 {
					return make_named_type(id.Name, e.TypeArgs, c.arena)
				}
				if len(e.Args) > 0 {
					first_t := infer_concrete_expr_type(c, fs, e.Args[0])
					if first_t != nil {
						for i in 1 ..< len(e.Args) {
							other_t := infer_concrete_expr_type(c, fs, e.Args[i])
							if other_t == nil || !are_types_compatible(c, fs, first_t, other_t) {
								return nil
							}
						}
						targs := make([]^ast.StType, 1, c.arena)
						targs[0] = first_t
						return make_named_type(id.Name, targs, c.arena)
					}
				}
				return nil
			}
			if id.Name == "Some" && len(e.Args) == 1 {
				inner := infer_concrete_expr_type(c, fs, e.Args[0])
				if inner != nil {
					targs := make([]^ast.StType, 1, c.arena)
					targs[0] = inner
					return make_named_type("Option", targs, c.arena)
				}
			}
			if qcls, is_cls := resolve_pkg_class(c, fs, id.Name); is_cls {
				cls := c.classes[qcls]
				if len(cls.TypeParams) == 0 {
					return make_named_type(qcls, nil, c.arena)
				}
				tparam_set := make(map[string]bool, allocator = c.arena)
				for tp in cls.TypeParams do tparam_set[tp] = true
				bindings := make(map[string]^ast.StType, allocator = c.arena)
				if len(e.TypeArgs) == len(cls.TypeParams) {
					for tp, idx in cls.TypeParams {
						bindings[tp] = e.TypeArgs[idx]
					}
				} else if cls.HasPrimaryCtor && e.ArgNames == nil && len(e.Args) == len(cls.Params) {
					for p, idx in cls.Params {
						at := infer_concrete_expr_type(c, fs, e.Args[idx])
						unify_param_type(c, fs, p.Type, at, tparam_set, &bindings)
					}
				}
				// Verify constructor arguments against bound parameter types when explicit TypeArgs or multiple params share T
				if cls.HasPrimaryCtor && e.ArgNames == nil && len(e.Args) == len(cls.Params) {
					for p, idx in cls.Params {
						if p.Type != nil {
							inst_pt := substitute_type_params(p.Type, bindings, c.arena)
							check_type_assignable(c, fs, inst_pt, e.Args[idx], fmt.aprintf("argument '%s' of '%s'", p.Name, cls.Name, allocator = c.arena))
						}
					}
				}
				targs := make([]^ast.StType, len(cls.TypeParams), c.arena)
				for tp, idx in cls.TypeParams {
					bound, has_b := bindings[tp]
					if !has_b || bound == nil do return nil
					targs[idx] = bound
				}
				return make_named_type(qcls, targs, c.arena)
			}
			if _, md, is_tf := resolve_pkg_func(c, fs, id.Name); is_tf && md.ReturnType != nil && len(md.TypeParams) == 0 {
				return md.ReturnType
			}
		} else if mem_c, is_mem := e.Callee^.(ast.StMember); is_mem {
			if id, is_id := mem_c.Object^.(ast.StIdent); is_id {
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
								at := infer_concrete_expr_type(c, fs, e.Args[idx])
								unify_param_type(c, fs, p.Type, at, tparam_set, &bindings)
							}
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
			}
		}
	case ast.StBlock:
		if len(e.Stmts) > 0 {
			if es, is_es := e.Stmts[len(e.Stmts) - 1].(ast.StExprStmt); is_es {
				return infer_concrete_expr_type(c, fs, es.Expr)
			}
		}
	}
	return nil
}

owner_implements_trait :: proc(c: ^StCompiler, owner_qkey: string, target_trait_qkey: string) -> bool {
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
	return false
}

are_types_compatible :: proc(c: ^StCompiler, fs: ^FuncScope, expected: ^ast.StType, actual: ^ast.StType) -> bool {
	if expected == nil || actual == nil do return true
	exp_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, expected)
	act_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, actual)
	if exp_r == nil || act_r == nil do return true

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
		ac, is_named := act_r^.(ast.StNamedType)
		if !is_named {
			return false
		}
		if ac.Name == "Any" || is_active_type_param(fs, ac.Name) {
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
		if exp_head == "Long" && act_head == "Int" {
			return true
		}
		if exp_head == "Double" && (act_head == "Int" || act_head == "Long" || act_head == "Float") {
			return true
		}

		if exp_head != act_head {
			if _, is_tr := c.traits[exp_head]; is_tr && owner_implements_trait(c, act_head, exp_head) {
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
	saved_pos := enter_node(expr)
	defer current_src_pos = saved_pos
	exp_r := resolve_type_alias(c, fs.pkg_id, fs.file_imports, expected)
	if exp_r == nil do return

	if nt, is_nt := exp_r^.(ast.StNamedType); is_nt {
		if nt.Name == "Any" || nt.Name == "Unit" || is_active_type_param(fs, nt.Name) {
			return
		}
		exp_head := canonicalize_type_head(c, fs, nt.Name)

		// Polymorphic empty values (`Nil` for `List[T]`, `None` for `Option[T]`)
		if _, is_null := expr^.(ast.StNullLit); is_null {
			// `null` inhabits every reference type, but not the value primitives
			switch exp_head {
			case "Int", "Long", "Short", "Byte", "Double", "Float", "Boolean", "Char":
			case:
				return
			}
		}
		if _, is_nil := expr^.(ast.StNilLit); is_nil {
			if exp_head == "List" || exp_head == "Seq" do return
			fmt.eprintfln("%s: Type error in %s: expected '%s', got 'Nil' (List)", src_loc(fs.filepath), context_desc, format_st_type(exp_r, c.arena))
			compile_exit(fs.filepath)
		}
		if id, is_id := expr^.(ast.StIdent); is_id && id.Name == "None" {
			if exp_head == "Option" do return
			fmt.eprintfln("%s: Type error in %s: expected '%s', got 'None' (Option)", src_loc(fs.filepath), context_desc, format_st_type(exp_r, c.arena))
			compile_exit(fs.filepath)
		}

		// Structural recursive checks on collection/wrapper constructors (`List(...)`, `Array(...)`, `Some(...)`, `Ok(...)`, `Err(...)`)
		if call, is_call := expr^.(ast.StCall); is_call {
			if cid, is_cid := call.Callee^.(ast.StIdent); is_cid {
				if (cid.Name == "List" && (exp_head == "List" || exp_head == "Seq")) ||
				   (cid.Name == "Array" && (exp_head == "Array" || exp_head == "Seq")) {
					if len(call.TypeArgs) == 1 && len(nt.TypeArgs) == 1 && !are_types_compatible(c, fs, nt.TypeArgs[0], call.TypeArgs[0]) {
						fmt.eprintfln("%s: Type error in %s: expected '%s', got '%s[%s]'", src_loc(fs.filepath), context_desc, format_st_type(exp_r, c.arena), cid.Name, format_st_type(call.TypeArgs[0], c.arena))
						compile_exit(fs.filepath)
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
						fmt.eprintfln("%s: Type error in %s: expected '%s', got 'Option'", src_loc(fs.filepath), context_desc, format_st_type(exp_r, c.arena))
						compile_exit(fs.filepath)
					}
					if len(nt.TypeArgs) == 1 {
						check_type_assignable(c, fs, nt.TypeArgs[0], call.Args[0], context_desc)
					}
					return
				}
				if cid.Name == "Ok" && len(call.Args) == 1 {
					if exp_head != "Result" {
						fmt.eprintfln("%s: Type error in %s: expected '%s', got 'Result'", src_loc(fs.filepath), context_desc, format_st_type(exp_r, c.arena))
						compile_exit(fs.filepath)
					}
					if len(nt.TypeArgs) == 2 {
						check_type_assignable(c, fs, nt.TypeArgs[0], call.Args[0], context_desc)
					}
					return
				}
				if cid.Name == "Err" && len(call.Args) == 1 {
					if exp_head != "Result" {
						fmt.eprintfln("%s: Type error in %s: expected '%s', got 'Result'", src_loc(fs.filepath), context_desc, format_st_type(exp_r, c.arena))
						compile_exit(fs.filepath)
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
				fmt.eprintfln("%s: Type error in %s: expected %d-tuple '%s', got %d-tuple", src_loc(fs.filepath), context_desc, len(tup_exp.ElemTypes), format_st_type(exp_r, c.arena), len(tup_expr.Elems))
				compile_exit(fs.filepath)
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
		fmt.eprintfln(
			"%s: Type error in %s: expected '%s', got '%s'",
			src_loc(fs.filepath),
			context_desc,
			format_st_type(exp_r, c.arena),
			format_st_type(actual, c.arena),
		)
		compile_exit(fs.filepath)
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
	if len(call.TypeArgs) > 0 && len(call.TypeArgs) == len(tparams) {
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
		target_pi := idx
		if aname != "" {
			for p, pi in params {
				if p.Name == aname {
					target_pi = pi
					break
				}
			}
		}
		if target_pi < 0 || target_pi >= len(params) do continue
		pt := params[target_pi].Type
		if pt == nil do continue
		q_pt := qualify_def_site_type(c, eff_site, pt)
		at := infer_concrete_expr_type(c, caller_fs, call.Args[idx])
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
		target_pi := idx
		if aname != "" {
			for p, pi in params {
				if p.Name == aname {
					target_pi = pi
					break
				}
			}
		}
		if target_pi < 0 || target_pi >= len(params) do continue
		pt := params[target_pi].Type
		if pt == nil do continue
		q_pt := qualify_def_site_type(c, eff_site, pt)
		inst_pt := substitute_type_params(q_pt, bindings, c.arena)
		desc := fmt.aprintf("argument '%s' in call to '%s'", params[target_pi].Name, callee_name, allocator = c.arena)
		check_type_assignable(c, caller_fs, inst_pt, call.Args[idx], desc)
	}
}

// ============================================================================
// Named Argument Resolution for Built-in `Process.run` / `spawn` / `shell`
// ============================================================================

try_emit_process_named_call :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	mem_callee: ast.StMember,
	call: ast.StCall,
) -> bool {
	if call.ArgNames == nil do return false
	obj_id, is_id := mem_callee.Object^.(ast.StIdent)
	if !is_id || is_shadowed(c, fs, obj_id.Name) do return false
	btag, is_bh := resolve_builtin_io_handle(fs, obj_id.Name)
	if !is_bh || btag != "Process#Module" do return false

	method := mem_callee.Member
	param_names: []string
	switch method {
	case "run":
		param_names = []string{"cmd", "cwd", "env", "stdin"}
	case "spawn":
		param_names = []string{"cmd", "cwd", "env"}
	case "shell":
		param_names = []string{"cmd", "cwd"}
	case:
		return false
	}

	slots := make([]^ast.StExpr, len(param_names), c.arena)
	seen_named := false
	max_filled := -1

	for arg, idx in call.Args {
		aname := call.ArgNames[idx] if idx < len(call.ArgNames) else ""
		if aname == "" {
			if seen_named {
				fmt.eprintfln("%s: Compile error: positional argument cannot follow named argument in Process.%s", src_loc(fs.filepath), method)
				compile_exit(fs.filepath)
			}
			if idx >= len(param_names) {
				fmt.eprintfln("%s: Compile error: too many arguments to Process.%s", src_loc(fs.filepath), method)
				compile_exit(fs.filepath)
			}
			slots[idx] = arg
			if idx > max_filled do max_filled = idx
		} else {
			seen_named = true
			found := -1
			for pn, pi in param_names {
				if pn == aname {
					found = pi
					break
				}
			}
			if found < 0 {
				fmt.eprintfln("%s: Compile error: unknown named parameter '%s' in Process.%s", src_loc(fs.filepath), aname, method)
				compile_exit(fs.filepath)
			}
			if slots[found] != nil {
				fmt.eprintfln("%s: Compile error: duplicate argument for parameter '%s' in Process.%s", src_loc(fs.filepath), aname, method)
				compile_exit(fs.filepath)
			}
			slots[found] = arg
			if found > max_filled do max_filled = found
		}
	}

	if slots[0] == nil {
		fmt.eprintfln("%s: Compile error: missing required 'cmd' argument in Process.%s", src_loc(fs.filepath), method)
		compile_exit(fs.filepath)
	}

	emit_st_expr(c, fs, mem_callee.Object)
	arity := max_filled + 1
	for pi in 0 ..< arity {
		if slots[pi] != nil {
			emit_st_expr(c, fs, slots[pi])
		} else {
			// Default values: cwd = "", env = None, stdin = ""
			if param_names[pi] == "env" {
				st_emit(c, .Push, types.data(i64(0), nil))
				st_emit(c, .MakeVariant, types.data("Option#None", c.arena))
			} else {
				st_emit(c, .Push, types.data("", c.arena))
			}
		}
	}
	spec := fmt.aprintf("%s:%d", method, arity, allocator = c.arena)
	st_emit(c, .InvokeMethod, types.data(spec, c.arena))
	return true
}
