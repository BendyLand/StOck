package compile

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

import "../ast"
import "../heap"
import inst "../instructions"
import "../parser"

// ============================================================================
// .star Bytecode Archive & Package Interface Inspector (`stock --info`)
// ============================================================================

@(private = "file")
is_info_internal_label :: proc(s: string) -> bool {
	if s == "__start_main" || s == "__entry_main" {
		return true
	}
	if strings.has_prefix(s, "__lambda_") || strings.has_prefix(s, "__init_obj$") || strings.has_prefix(s, "$impl$") {
		return true
	}
	if len(s) >= 2 && s[0] == 'L' {
		all_digits := true
		for i in 1 ..< len(s) {
			if s[i] < '0' || s[i] > '9' {
				all_digits = false
				break
			}
		}
		if all_digits do return true
	}
	return false
}

@(private = "file")
count_public_dispatch_symbols :: proc(methods: map[string]int) -> int {
	cnt := 0
	for k in methods {
		if !is_info_internal_label(k) {
			cnt += 1
		}
	}
	return cnt
}

@(private = "file")
clean_info_type_name :: proc(raw: string, alias_to_pkg: map[string]string, arena: mem.Allocator) -> string {
	if strings.has_prefix(raw, "__stardep_") {
		if dot := strings.index_byte(raw, '.'); dot > 0 {
			al := raw[:dot]
			rest := raw[dot + 1:]
			if pdisp, ok := alias_to_pkg[al]; ok && pdisp != "" {
				return fmt.aprintf("%s.%s", pdisp, rest, allocator = arena)
			}
			return rest
		}
	}
	return raw
}

@(private = "file")
format_info_type :: proc(t: ^ast.StType, alias_to_pkg: map[string]string, arena: mem.Allocator) -> string {
	if t == nil do return ""
	switch x in t^ {
	case ast.StNamedType:
		b := strings.builder_make(arena)
		strings.write_string(&b, clean_info_type_name(x.Name, alias_to_pkg, arena))
		if len(x.TypeArgs) > 0 {
			strings.write_byte(&b, '[')
			for ta, idx in x.TypeArgs {
				if idx > 0 do strings.write_string(&b, ", ")
				strings.write_string(&b, format_info_type(ta, alias_to_pkg, arena))
			}
			strings.write_byte(&b, ']')
		}
		return strings.to_string(b)
	case ast.StTupleType:
		b := strings.builder_make(arena)
		strings.write_byte(&b, '(')
		for el, idx in x.ElemTypes {
			if idx > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, format_info_type(el, alias_to_pkg, arena))
		}
		strings.write_byte(&b, ')')
		return strings.to_string(b)
	case ast.StFuncType:
		b := strings.builder_make(arena)
		if len(x.ParamTypes) == 1 {
			strings.write_string(&b, format_info_type(x.ParamTypes[0], alias_to_pkg, arena))
		} else {
			strings.write_byte(&b, '(')
			for pt, idx in x.ParamTypes {
				if idx > 0 do strings.write_string(&b, ", ")
				strings.write_string(&b, format_info_type(pt, alias_to_pkg, arena))
			}
			strings.write_byte(&b, ')')
		}
		strings.write_string(&b, " => ")
		strings.write_string(&b, format_info_type(x.ReturnType, alias_to_pkg, arena))
		return strings.to_string(b)
	}
	return ""
}

@(private = "file")
write_info_tparams :: proc(
	b: ^strings.Builder,
	tparams: []string,
	tbounds: []ast.StTypeBound = nil,
	alias_to_pkg: map[string]string = nil,
	arena: mem.Allocator = context.allocator,
) {
	if len(tparams) == 0 do return
	strings.write_byte(b, '[')
	for tp, idx in tparams {
		if idx > 0 do strings.write_string(b, ", ")
		strings.write_string(b, tp)
		for tb in tbounds {
			if tb.Param == tp && tb.Bound != nil {
				strings.write_string(b, " <: ")
				strings.write_string(b, format_info_type(tb.Bound, alias_to_pkg, arena))
				break
			}
		}
	}
	strings.write_byte(b, ']')
}

@(private = "file")
write_info_extends :: proc(b: ^strings.Builder, extends_list: []string, alias_to_pkg: map[string]string, arena: mem.Allocator) {
	if len(extends_list) == 0 do return
	strings.write_string(b, " extends ")
	for ex, idx in extends_list {
		if idx > 0 do strings.write_string(b, ", ")
		strings.write_string(b, clean_info_type_name(ex, alias_to_pkg, arena))
	}
}

@(private = "file")
write_info_params :: proc(b: ^strings.Builder, params: []ast.StParam, alias_to_pkg: map[string]string, arena: mem.Allocator) {
	for p, idx in params {
		if idx > 0 do strings.write_string(b, ", ")
		if p.IsVal {
			strings.write_string(b, "val ")
		} else if p.IsVar {
			strings.write_string(b, "var ")
		}
		strings.write_string(b, p.Name)
		if p.Type != nil {
			strings.write_string(b, ": ")
			strings.write_string(b, format_info_type(p.Type, alias_to_pkg, arena))
		}
		if p.IsVararg {
			strings.write_byte(b, '*')
		}
		if p.Default != nil {
			strings.write_string(b, " = ...")
		}
	}
}

@(private = "file")
write_info_field_sig :: proc(b: ^strings.Builder, indent: string, f: ast.StFieldDecl, alias_to_pkg: map[string]string, arena: mem.Allocator) {
	if f.Name == "" do return
	strings.write_string(b, indent)
	if f.IsPrivate do strings.write_string(b, "private ")
	strings.write_string(b, "var " if f.IsVar else "val ")
	strings.write_string(b, f.Name)
	if f.Type != nil {
		strings.write_string(b, ": ")
		strings.write_string(b, format_info_type(f.Type, alias_to_pkg, arena))
	}
	strings.write_byte(b, '\n')
}

@(private = "file")
write_info_method_sig :: proc(b: ^strings.Builder, indent: string, m: ast.StMethodDecl, alias_to_pkg: map[string]string, arena: mem.Allocator) {
	strings.write_string(b, indent)
	if m.IsMain {
		strings.write_string(b, "@main ")
	}
	if m.IsTest {
		if m.TestLabel != "" {
			strings.write_string(b, fmt.aprintf("@test(%q) ", m.TestLabel, allocator = arena))
		} else {
			strings.write_string(b, "@test ")
		}
	}
	if m.IsPrivate do strings.write_string(b, "private ")
	if m.IsOverride do strings.write_string(b, "override ")
	strings.write_string(b, "def ")
	strings.write_string(b, m.Name)
	write_info_tparams(b, m.TypeParams, m.TypeBounds, alias_to_pkg, arena)
	if m.HasParens {
		strings.write_byte(b, '(')
		write_info_params(b, m.Params, alias_to_pkg, arena)
		strings.write_byte(b, ')')
	}
	if m.ReturnType != nil {
		strings.write_string(b, ": ")
		strings.write_string(b, format_info_type(m.ReturnType, alias_to_pkg, arena))
	}
	strings.write_byte(b, '\n')
}

@(private = "file")
write_package_meta_info :: proc(
	b: ^strings.Builder,
	spkg: inst.StarPackageEntry,
	is_dep: bool,
	orig_id_to_pkg: map[string]string,
	arena: mem.Allocator,
) {
	pkg_label := spkg.declared_pkg if spkg.declared_pkg != "" else "<default>"
	pkg_disp, _ := strings.replace_all(pkg_label, "/", ".", arena)

	classes := make([dynamic]ast.StClassDecl, 0, arena)
	traits := make([dynamic]ast.StTraitDecl, 0, arena)
	objects := make([dynamic]ast.StObjectDecl, 0, arena)
	enums := make([dynamic]ast.StEnumDecl, 0, arena)
	aliases := make([dynamic]ast.StTypeAliasDecl, 0, arena)
	funcs := make([dynamic]ast.StMethodDecl, 0, arena)
	fields := make([dynamic]ast.StFieldDecl, 0, arena)
	extensions := make([dynamic]ast.StExtensionDecl, 0, arena)

	alias_to_pkg := make(map[string]string, allocator = arena)

	for sf in spkg.stub_files {
		prog := parser.parse_source(sf, "<info>", arena)
		for imp in prog.Imports {
			if strings.has_prefix(imp.Path, "__star_dep__/") && imp.Alias != "" {
				opid := imp.Path[len("__star_dep__/"):]
				if pdisp, ok := orig_id_to_pkg[opid]; ok {
					alias_to_pkg[imp.Alias] = pdisp
				}
			}
		}
		for decl in prog.Decls {
			#partial switch d in decl {
			case ast.StClassDecl:     append(&classes, d)
			case ast.StTraitDecl:     append(&traits, d)
			case ast.StObjectDecl:    append(&objects, d)
			case ast.StEnumDecl:      append(&enums, d)
			case ast.StTypeAliasDecl: append(&aliases, d)
			case ast.StMethodDecl:    append(&funcs, d)
			case ast.StFieldDecl:     append(&fields, d)
			case ast.StExtensionDecl: append(&extensions, d)
			}
		}
	}

	strings.write_byte(b, '\n')
	if is_dep {
		strings.write_string(b, fmt.aprintf("Package: %s (dependency)\n", pkg_disp, allocator = arena))
	} else {
		strings.write_string(b, fmt.aprintf("Package: %s\n", pkg_disp, allocator = arena))
	}

	total_decls := len(classes) + len(traits) + len(objects) + len(enums) + len(aliases) + len(funcs) + len(fields) + len(extensions)
	if total_decls == 0 {
		strings.write_string(b, "  (no declarations)\n")
		return
	}

	if len(aliases) > 0 {
		strings.write_string(b, "  Type Aliases:\n")
		for a in aliases {
			strings.write_string(b, "    ")
			if a.IsPrivate do strings.write_string(b, "private ")
			strings.write_string(b, "type ")
			strings.write_string(b, a.Name)
			write_info_tparams(b, a.TypeParams, a.TypeBounds, alias_to_pkg, arena)
			strings.write_string(b, " = ")
			strings.write_string(b, format_info_type(a.Target, alias_to_pkg, arena))
			strings.write_byte(b, '\n')
		}
	}

	if len(traits) > 0 {
		strings.write_string(b, "  Traits:\n")
		for tr in traits {
			strings.write_string(b, "    ")
			if tr.IsPrivate do strings.write_string(b, "private ")
			if tr.IsSealed do strings.write_string(b, "sealed ")
			strings.write_string(b, "trait ")
			strings.write_string(b, tr.Name)
			write_info_tparams(b, tr.TypeParams, tr.TypeBounds, alias_to_pkg, arena)
			write_info_extends(b, tr.Extends, alias_to_pkg, arena)
			strings.write_byte(b, '\n')
			for f in tr.Fields {
				write_info_field_sig(b, "      ", f, alias_to_pkg, arena)
			}
			for m in tr.Methods {
				write_info_method_sig(b, "      ", m, alias_to_pkg, arena)
			}
		}
	}

	if len(classes) > 0 {
		strings.write_string(b, "  Classes:\n")
		for cls in classes {
			strings.write_string(b, "    ")
			if cls.IsPrivate do strings.write_string(b, "private ")
			if cls.IsCase do strings.write_string(b, "case ")
			strings.write_string(b, "class ")
			strings.write_string(b, cls.Name)
			write_info_tparams(b, cls.TypeParams, cls.TypeBounds, alias_to_pkg, arena)
			if cls.HasPrimaryCtor {
				strings.write_byte(b, '(')
				write_info_params(b, cls.Params, alias_to_pkg, arena)
				strings.write_byte(b, ')')
			}
			write_info_extends(b, cls.Extends, alias_to_pkg, arena)
			strings.write_byte(b, '\n')
			for f in cls.Fields {
				write_info_field_sig(b, "      ", f, alias_to_pkg, arena)
			}
			for aux in cls.AuxCtors {
				strings.write_string(b, "      ")
				if aux.IsPrivate do strings.write_string(b, "private ")
				strings.write_string(b, "def this(")
				write_info_params(b, aux.Params, alias_to_pkg, arena)
				strings.write_string(b, ")\n")
			}
			for m in cls.Methods {
				write_info_method_sig(b, "      ", m, alias_to_pkg, arena)
			}
		}
	}

	if len(objects) > 0 {
		strings.write_string(b, "  Objects:\n")
		for obj in objects {
			strings.write_string(b, "    ")
			if obj.IsPrivate do strings.write_string(b, "private ")
			strings.write_string(b, "object ")
			strings.write_string(b, obj.Name)
			write_info_extends(b, obj.Extends, alias_to_pkg, arena)
			strings.write_byte(b, '\n')
			for f in obj.Fields {
				write_info_field_sig(b, "      ", f, alias_to_pkg, arena)
			}
			for m in obj.Methods {
				write_info_method_sig(b, "      ", m, alias_to_pkg, arena)
			}
		}
	}

	if len(enums) > 0 {
		strings.write_string(b, "  Enums:\n")
		for en in enums {
			strings.write_string(b, "    ")
			if en.IsPrivate do strings.write_string(b, "private ")
			strings.write_string(b, "enum ")
			strings.write_string(b, en.Name)
			write_info_tparams(b, en.TypeParams, en.TypeBounds, alias_to_pkg, arena)
			write_info_extends(b, en.Extends, alias_to_pkg, arena)
			strings.write_byte(b, '\n')
			for ec in en.Cases {
				strings.write_string(b, "      case ")
				strings.write_string(b, ec.Name)
				if ec.HasParens {
					strings.write_byte(b, '(')
					write_info_params(b, ec.Params, alias_to_pkg, arena)
					strings.write_byte(b, ')')
				}
				strings.write_byte(b, '\n')
			}
			for f in en.Fields {
				write_info_field_sig(b, "      ", f, alias_to_pkg, arena)
			}
			for m in en.Methods {
				write_info_method_sig(b, "      ", m, alias_to_pkg, arena)
			}
		}
	}

	if len(funcs) > 0 {
		strings.write_string(b, "  Functions:\n")
		for fn in funcs {
			write_info_method_sig(b, "    ", fn, alias_to_pkg, arena)
		}
	}

	if len(fields) > 0 {
		strings.write_string(b, "  Values / Variables:\n")
		for f in fields {
			write_info_field_sig(b, "    ", f, alias_to_pkg, arena)
		}
	}

	if len(extensions) > 0 {
		strings.write_string(b, "  Extensions:\n")
		for ext in extensions {
			strings.write_string(b, "    ")
			if ext.IsPrivate do strings.write_string(b, "private ")
			strings.write_string(b, "extension")
			write_info_tparams(b, ext.TypeParams, ext.TypeBounds, alias_to_pkg, arena)
			strings.write_string(b, " (")
			write_info_params(b, []ast.StParam{ext.SelfParam}, alias_to_pkg, arena)
			strings.write_string(b, ")\n")
			for m in ext.Methods {
				write_info_method_sig(b, "      ", m, alias_to_pkg, arena)
			}
		}
	}
}

// Fallback symbol-table reconstruction for legacy STAR v1 archives without embedded interface stubs.
@(private = "file")
split_v1_pkg_and_name :: proc(q: string, arena: mem.Allocator) -> (pkg: string, sym: string) {
	if strings.has_prefix(q, "pkg$") {
		rest := q[4:]
		if d := strings.index_byte(rest, '$'); d >= 0 {
			after := rest[d + 1:]
			if slash := strings.last_index_byte(after, '/'); slash > 0 {
				p, _ := strings.replace_all(after[:slash], "/", ".", arena)
				return p, after[slash + 1:]
			}
		}
	}
	return "<root>", q
}

@(private = "file")
LegacyPkgSummary :: struct {
	classes: map[string][dynamic]string,
	objects: map[string][dynamic]string,
	enums:   map[string][dynamic]string,
	funcs:   [dynamic]string,
	vars:    map[string]bool,
}

@(private = "file")
get_or_make_legacy_pkg :: proc(pkgs: ^map[string]^LegacyPkgSummary, name: string, arena: mem.Allocator) -> ^LegacyPkgSummary {
	if p, ok := pkgs[name]; ok {
		return p
	}
	p := new(LegacyPkgSummary, arena)
	p^ = LegacyPkgSummary {
		classes = make(map[string][dynamic]string, allocator = arena),
		objects = make(map[string][dynamic]string, allocator = arena),
		enums   = make(map[string][dynamic]string, allocator = arena),
		funcs   = make([dynamic]string, 0, arena),
		vars    = make(map[string]bool, allocator = arena),
	}
	pkgs[name] = p
	return p
}

@(private = "file")
write_legacy_v1_info :: proc(
	b: ^strings.Builder,
	bc: []^inst.Instruction,
	methods: map[string]int,
	consts: []heap.ConstEntry,
	arena: mem.Allocator,
) {
	pkgs := make(map[string]^LegacyPkgSummary, allocator = arena)

	for ce in consts {
		if ce.kind == .Struct && ce.str_name != "" && ce.str_name != "DateTime" && ce.str_name != "RegexMatch" {
			if strings.has_prefix(ce.str_name, "object$") {
				p, nm := split_v1_pkg_and_name(ce.str_name[7:], arena)
				ps := get_or_make_legacy_pkg(&pkgs, p, arena)
				if _, ok := ps.objects[nm]; !ok {
					ps.objects[nm] = make([dynamic]string, 0, arena)
				}
			} else {
				p, nm := split_v1_pkg_and_name(ce.str_name, arena)
				ps := get_or_make_legacy_pkg(&pkgs, p, arena)
				if _, ok := ps.classes[nm]; !ok {
					ps.classes[nm] = make([dynamic]string, 0, arena)
				}
			}
		}
	}

	for ins in bc {
		if ins.operand == nil || ins.operand.?.kind != string do continue
		s := ins.operand.?.value.(string)
		#partial switch ins.opcode {
		case .MakeStruct:
			if strings.has_prefix(s, "object$") {
				p, nm := split_v1_pkg_and_name(s[7:], arena)
				ps := get_or_make_legacy_pkg(&pkgs, p, arena)
				if _, ok := ps.objects[nm]; !ok {
					ps.objects[nm] = make([dynamic]string, 0, arena)
				}
			} else {
				p, nm := split_v1_pkg_and_name(s, arena)
				ps := get_or_make_legacy_pkg(&pkgs, p, arena)
				if _, ok := ps.classes[nm]; !ok {
					ps.classes[nm] = make([dynamic]string, 0, arena)
				}
			}
		case .Load:
			if strings.has_prefix(s, "topvar$") {
				p, nm := split_v1_pkg_and_name(s[7:], arena)
				ps := get_or_make_legacy_pkg(&pkgs, p, arena)
				ps.vars[nm] = true
			}
		}
	}

	mkeys := make([dynamic]string, 0, len(methods), arena)
	for k in methods do append(&mkeys, k)
	slice.sort(mkeys[:])

	for k in mkeys {
		if is_info_internal_label(k) || strings.has_prefix(k, "test$") do continue
		if strings.has_prefix(k, "top$") {
			p, nm := split_v1_pkg_and_name(k[4:], arena)
			ps := get_or_make_legacy_pkg(&pkgs, p, arena)
			append(&ps.funcs, nm)
		} else if strings.has_prefix(k, "ctor$") || strings.has_prefix(k, "init$") {
			body := k[5:]
			if colon := strings.last_index_byte(body, ':'); colon > 0 {
				body = body[:colon]
			}
			p, nm := split_v1_pkg_and_name(body, arena)
			ps := get_or_make_legacy_pkg(&pkgs, p, arena)
			if _, ok := ps.classes[nm]; !ok {
				ps.classes[nm] = make([dynamic]string, 0, arena)
			}
		} else if strings.has_prefix(k, "object$") {
			rest := k[7:]
			if dot := strings.last_index_byte(rest, '.'); dot > 0 {
				owner_part := rest[:dot]
				mname := rest[dot + 1:]
				if gidx := strings.index(rest, ".$get$"); gidx > 0 {
					owner_part = rest[:gidx]
					mname = rest[gidx + 6:]
				}
				p, nm := split_v1_pkg_and_name(owner_part, arena)
				ps := get_or_make_legacy_pkg(&pkgs, p, arena)
				if _, ok := ps.objects[nm]; !ok {
					ps.objects[nm] = make([dynamic]string, 0, arena)
				}
				arr := ps.objects[nm]
				append(&arr, mname)
				ps.objects[nm] = arr
			}
		} else if strings.has_prefix(k, "enum$") {
			rest := k[5:]
			owner_part := rest
			mname := ""
			if gidx := strings.index(rest, ".$get$"); gidx > 0 {
				owner_part = rest[:gidx]
				mname = rest[gidx + 6:]
			} else if dot := strings.last_index_byte(rest, '.'); dot > 0 {
				owner_part = rest[:dot]
				mname = rest[dot + 1:]
			}
			p, nm := split_v1_pkg_and_name(owner_part, arena)
			ps := get_or_make_legacy_pkg(&pkgs, p, arena)
			if _, ok := ps.enums[nm]; !ok {
				ps.enums[nm] = make([dynamic]string, 0, arena)
			}
			if mname != "" {
				arr := ps.enums[nm]
				append(&arr, mname)
				ps.enums[nm] = arr
			}
		} else if dot := strings.last_index_byte(k, '.'); dot > 0 {
			owner_part := k[:dot]
			mname := k[dot + 1:]
			if gidx := strings.index(k, ".$get$"); gidx > 0 {
				owner_part = k[:gidx]
				mname = k[gidx + 6:]
			}
			p, nm := split_v1_pkg_and_name(owner_part, arena)
			ps := get_or_make_legacy_pkg(&pkgs, p, arena)
			if _, ok := ps.classes[nm]; !ok {
				ps.classes[nm] = make([dynamic]string, 0, arena)
			}
			arr := ps.classes[nm]
			append(&arr, mname)
			ps.classes[nm] = arr
		}
	}

	pnames := make([dynamic]string, 0, len(pkgs), arena)
	for pn in pkgs do append(&pnames, pn)
	slice.sort(pnames[:])

	for pn in pnames {
		ps := pkgs[pn]
		strings.write_string(b, fmt.aprintf("\nPackage: %s\n", pn, allocator = arena))

		if len(ps.classes) > 0 {
			cnames := make([dynamic]string, 0, len(ps.classes), arena)
			for cn in ps.classes do append(&cnames, cn)
			slice.sort(cnames[:])
			strings.write_string(b, "  Classes:\n")
			for cn in cnames {
				strings.write_string(b, fmt.aprintf("    class %s\n", cn, allocator = arena))
				for mn in ps.classes[cn] {
					strings.write_string(b, fmt.aprintf("      def %s\n", mn, allocator = arena))
				}
			}
		}
		if len(ps.objects) > 0 {
			onames := make([dynamic]string, 0, len(ps.objects), arena)
			for on in ps.objects do append(&onames, on)
			slice.sort(onames[:])
			strings.write_string(b, "  Objects:\n")
			for on in onames {
				strings.write_string(b, fmt.aprintf("    object %s\n", on, allocator = arena))
				for mn in ps.objects[on] {
					strings.write_string(b, fmt.aprintf("      def %s\n", mn, allocator = arena))
				}
			}
		}
		if len(ps.enums) > 0 {
			enames := make([dynamic]string, 0, len(ps.enums), arena)
			for en in ps.enums do append(&enames, en)
			slice.sort(enames[:])
			strings.write_string(b, "  Enums:\n")
			for en in enames {
				strings.write_string(b, fmt.aprintf("    enum %s\n", en, allocator = arena))
				for mn in ps.enums[en] {
					strings.write_string(b, fmt.aprintf("      def %s\n", mn, allocator = arena))
				}
			}
		}
		if len(ps.funcs) > 0 {
			strings.write_string(b, "  Functions:\n")
			for fn in ps.funcs {
				strings.write_string(b, fmt.aprintf("    def %s\n", fn, allocator = arena))
			}
		}
		if len(ps.vars) > 0 {
			vnames := make([dynamic]string, 0, len(ps.vars), arena)
			for vn in ps.vars do append(&vnames, vn)
			slice.sort(vnames[:])
			strings.write_string(b, "  Values / Variables:\n")
			for vn in vnames {
				strings.write_string(b, fmt.aprintf("    val/var %s\n", vn, allocator = arena))
			}
		}
	}
}

format_target_info :: proc(target_path: string, arena: mem.Allocator) -> string {
	b := strings.builder_make(arena)

	if is_existing_star_archive(target_path, arena) {
		bc, methods, consts, meta := inst.read_star_file_with_meta(target_path, arena)
		defer delete(methods)

		strings.write_string(&b, fmt.aprintf("=== StOck Archive: %s ===\n", target_path, allocator = arena))
		if meta.has_meta {
			kind_desc := "library"
			if !meta.is_library {
				if meta.main_func != "" {
					kind_desc = fmt.aprintf("executable, @main = %s", meta.main_func, allocator = arena)
				} else {
					kind_desc = "executable"
				}
			}
			strings.write_string(&b, fmt.aprintf("Format:       STAR v%d (%s)\n", meta.version, kind_desc, allocator = arena))
		} else {
			strings.write_string(&b, fmt.aprintf("Format:       STAR v%d\n", meta.version, allocator = arena))
		}
		strings.write_string(&b, fmt.aprintf("Instructions: %d\n", len(bc), allocator = arena))
		strings.write_string(&b, fmt.aprintf("Constants:    %d\n", len(consts), allocator = arena))
		strings.write_string(&b, fmt.aprintf("Symbols:      %d\n", count_public_dispatch_symbols(methods), allocator = arena))

		if meta.has_meta && len(meta.packages) > 0 {
			orig_id_to_pkg := make(map[string]string, allocator = arena)
			for sp in meta.packages {
				pdisp, _ := strings.replace_all(sp.declared_pkg, "/", ".", arena)
				orig_id_to_pkg[sp.orig_pkg_id] = pdisp
			}
			for sp, idx in meta.packages {
				is_dep := !sp.is_exported && idx > 0
				write_package_meta_info(&b, sp, is_dep, orig_id_to_pkg, arena)
			}
		} else {
			write_legacy_v1_info(&b, bc[:], methods, consts, arena)
		}
		return strings.to_string(b)
	}

	// Source `.st` file or package directory inspection
	units := load_package_graph_from_entry(target_path, arena)
	emitter, compiler := compile_package_units_detailed(units, arena)
	is_lib := is_library_compilation(compiler, units)
	meta := build_star_archive_meta(compiler, units, is_lib)
	bc, methods := inst.resolve_labels_with_map(emitter.code[:], arena, emitter.consts[:])
	defer delete(methods)

	kind_desc := "library" if is_lib else (fmt.aprintf("executable, @main = %s", meta.main_func, allocator = arena) if meta.main_func != "" else "executable")
	strings.write_string(&b, fmt.aprintf("=== StOck Source Package: %s ===\n", target_path, allocator = arena))
	strings.write_string(&b, fmt.aprintf("Kind:         %s\n", kind_desc, allocator = arena))
	strings.write_string(&b, fmt.aprintf("Instructions: %d\n", len(bc), allocator = arena))
	strings.write_string(&b, fmt.aprintf("Constants:    %d\n", len(emitter.consts), allocator = arena))
	strings.write_string(&b, fmt.aprintf("Symbols:      %d\n", count_public_dispatch_symbols(methods), allocator = arena))

	orig_id_to_pkg := make(map[string]string, allocator = arena)
	for sp in meta.packages {
		pdisp, _ := strings.replace_all(sp.declared_pkg, "/", ".", arena)
		orig_id_to_pkg[sp.orig_pkg_id] = pdisp
	}
	for sp, idx in meta.packages {
		is_dep := !sp.is_exported && idx > 0
		write_package_meta_info(&b, sp, is_dep, orig_id_to_pkg, arena)
	}

	return strings.to_string(b)
}

print_target_info :: proc(target_path: string, arena: mem.Allocator) {
	report := format_target_info(target_path, arena)
	fmt.print(report)
}
