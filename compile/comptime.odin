package compile

import "core:fmt"
import "core:mem"
import "core:strings"

import "../ast"
import inst "../instructions"
import tok "../tokens"
import "../types"
import "../vm"

// ============================================================================
// Compile-Time VM Evaluation & Constant Pool Serialization
// ============================================================================

// Checks that `expr` does not assign to any variable declared outside `expr` itself
has_external_mutation :: proc(expr: ^ast.StExpr, local_bound: map[string]bool, arena: mem.Allocator) -> bool {
	if expr == nil do return false
	#partial switch e in expr^ {
	case ast.StUnary:
		return has_external_mutation(e.Operand, local_bound, arena)
	case ast.StTry:
		return has_external_mutation(e.Operand, local_bound, arena)
	case ast.StBinary:
		return has_external_mutation(e.Left, local_bound, arena) || has_external_mutation(e.Right, local_bound, arena)
	case ast.StRange:
		return has_external_mutation(e.Start, local_bound, arena) ||
		       has_external_mutation(e.End, local_bound, arena) ||
		       has_external_mutation(e.Step, local_bound, arena)
	case ast.StTupleExpr:
		for el in e.Elems {
			if has_external_mutation(el, local_bound, arena) do return true
		}
		return false
	case ast.StTypeAscription:
		return has_external_mutation(e.Expr, local_bound, arena)
	case ast.StAssign:
		#partial switch t in e.Target^ {
		case ast.StIdent:
			if !local_bound[t.Name] {
				return true
			}
		case ast.StMember:
			if id, is_id := t.Object^.(ast.StIdent); is_id && !local_bound[id.Name] {
				return true
			}
		case ast.StCall:
			if id, is_id := t.Callee^.(ast.StIdent); is_id && !local_bound[id.Name] {
				return true
			}
		}
		return has_external_mutation(e.Target, local_bound, arena) || has_external_mutation(e.Value, local_bound, arena)
	case ast.StMember:
		return has_external_mutation(e.Object, local_bound, arena)
	case ast.StCall:
		if has_external_mutation(e.Callee, local_bound, arena) do return true
		for arg in e.Args {
			if has_external_mutation(arg, local_bound, arena) do return true
		}
		return false
	case ast.StNewArray:
		return has_external_mutation(e.Size, local_bound, arena)
	case ast.StIf:
		return has_external_mutation(e.Cond, local_bound, arena) ||
		       has_external_mutation(e.ThenBranch, local_bound, arena) ||
		       has_external_mutation(e.ElseBranch, local_bound, arena)
	case ast.StWhile:
		return has_external_mutation(e.Cond, local_bound, arena) || has_external_mutation(e.Body, local_bound, arena)
	case ast.StFor:
		inner := clone_bool_map(local_bound, arena)
		for cl in e.Clauses {
			if has_external_mutation(cl.Expr, inner, arena) do return true
			if cl.VarName != "" {
				inner[cl.VarName] = true
			}
			if cl.Pattern != nil {
				collect_pattern_bindings(cl.Pattern^, &inner)
			}
		}
		return has_external_mutation(e.Body, inner, arena)
	case ast.StMatch:
		if has_external_mutation(e.Scrutinee, local_bound, arena) do return true
		for mc in e.Cases {
			inner := clone_bool_map(local_bound, arena)
			collect_pattern_bindings(mc.Pattern, &inner)
			if has_external_mutation(mc.Guard, inner, arena) do return true
			if has_external_mutation(mc.Body, inner, arena) do return true
		}
		return false
	case ast.StLambda:
		inner := clone_bool_map(local_bound, arena)
		for p in e.Params do inner[p] = true
		return has_external_mutation(e.Body, inner, arena)
	case ast.StComptime:
		return has_external_mutation(e.Body, local_bound, arena)
	case ast.StReturn:
		return has_external_mutation(e.Value, local_bound, arena)
	case ast.StBlock:
		inner := clone_bool_map(local_bound, arena)
		for stmt in e.Stmts {
			if ld, is_ld := stmt.(ast.StLocalDefStmt); is_ld {
				inner[ld.Method.Name] = true
			}
		}
		for stmt in e.Stmts {
			switch s in stmt {
			case ast.StValVarStmt:
				if has_external_mutation(s.Init, inner, arena) do return true
				if s.Pattern != nil {
					collect_pattern_bindings(s.Pattern^, &inner)
				} else {
					inner[s.Name] = true
				}
			case ast.StLocalDefStmt:
				def_inner := clone_bool_map(inner, arena)
				for p in s.Method.Params do def_inner[p.Name] = true
				if has_external_mutation(s.Method.Body, def_inner, arena) do return true
			case ast.StTypeAliasStmt:
				// compile-time type alias only
			case ast.StDeferStmt:
				if has_external_mutation(s.Body, inner, arena) do return true
			case ast.StExprStmt:
				if has_external_mutation(s.Expr, inner, arena) do return true
			}
		}
		return false
	}
	return false
}

// Checks whether imported package member accesses inside `expr` read any runtime mutable `var`
uses_mutable_pkg_var :: proc(c: ^StCompiler, fs: ^FuncScope, expr: ^ast.StExpr) -> bool {
	if expr == nil do return false
	#partial switch e in expr^ {
	case ast.StUnary:
		return uses_mutable_pkg_var(c, fs, e.Operand)
	case ast.StTry:
		return uses_mutable_pkg_var(c, fs, e.Operand)
	case ast.StBinary:
		return uses_mutable_pkg_var(c, fs, e.Left) || uses_mutable_pkg_var(c, fs, e.Right)
	case ast.StRange:
		return uses_mutable_pkg_var(c, fs, e.Start) ||
		       uses_mutable_pkg_var(c, fs, e.End) ||
		       uses_mutable_pkg_var(c, fs, e.Step)
	case ast.StTupleExpr:
		for el in e.Elems {
			if uses_mutable_pkg_var(c, fs, el) do return true
		}
	case ast.StTypeAscription:
		return uses_mutable_pkg_var(c, fs, e.Expr)
	case ast.StAssign:
		return uses_mutable_pkg_var(c, fs, e.Target) || uses_mutable_pkg_var(c, fs, e.Value)
	case ast.StMember:
		if id, is_id := e.Object^.(ast.StIdent); is_id {
			if target_pkg, is_pkg := resolve_import_alias(c, fs, id.Name); is_pkg {
				q := pkg_qual(target_pkg, e.Member, c.arena)
				if vd, is_tv := c.top_vars[q]; is_tv {
					if vd.IsVar {
						return true
					}
					if _, has_ct := c.comptime_vars[q]; !has_ct {
						return true
					}
				}
				if obj, is_obj := c.objects[q]; is_obj && len(obj.Fields) > 0 {
					if _, is_pure := c.pure_objects[q]; !is_pure {
						return true
					}
				}
			}
		}
		return uses_mutable_pkg_var(c, fs, e.Object)
	case ast.StCall:
		if uses_mutable_pkg_var(c, fs, e.Callee) do return true
		for arg in e.Args {
			if uses_mutable_pkg_var(c, fs, arg) do return true
		}
	case ast.StNewArray:
		return uses_mutable_pkg_var(c, fs, e.Size)
	case ast.StIf:
		return uses_mutable_pkg_var(c, fs, e.Cond) ||
		       uses_mutable_pkg_var(c, fs, e.ThenBranch) ||
		       uses_mutable_pkg_var(c, fs, e.ElseBranch)
	case ast.StWhile:
		return uses_mutable_pkg_var(c, fs, e.Cond) || uses_mutable_pkg_var(c, fs, e.Body)
	case ast.StFor:
		for cl in e.Clauses {
			if uses_mutable_pkg_var(c, fs, cl.Expr) do return true
		}
		return uses_mutable_pkg_var(c, fs, e.Body)
	case ast.StMatch:
		if uses_mutable_pkg_var(c, fs, e.Scrutinee) do return true
		for mc in e.Cases {
			if uses_mutable_pkg_var(c, fs, mc.Guard) do return true
			if uses_mutable_pkg_var(c, fs, mc.Body) do return true
		}
	case ast.StLambda:
		return uses_mutable_pkg_var(c, fs, e.Body)
	case ast.StComptime:
		return uses_mutable_pkg_var(c, fs, e.Body)
	case ast.StReturn:
		return uses_mutable_pkg_var(c, fs, e.Value)
	case ast.StBlock:
		for stmt in e.Stmts {
			switch s in stmt {
			case ast.StValVarStmt:
				if uses_mutable_pkg_var(c, fs, s.Init) do return true
			case ast.StLocalDefStmt:
				if uses_mutable_pkg_var(c, fs, s.Method.Body) do return true
			case ast.StTypeAliasStmt:
			case ast.StDeferStmt:
				if uses_mutable_pkg_var(c, fs, s.Body) do return true
			case ast.StExprStmt:
				if uses_mutable_pkg_var(c, fs, s.Expr) do return true
			}
		}
	}
	return false
}

has_nonlocal_exit :: proc(expr: ^ast.StExpr, in_loop: bool = false) -> bool {
	if expr == nil do return false
	#partial switch e in expr^ {
	case ast.StTry, ast.StReturn:
		return true
	case ast.StBreak, ast.StContinue:
		return !in_loop
	case ast.StUnary:
		return has_nonlocal_exit(e.Operand, in_loop)
	case ast.StBinary:
		return has_nonlocal_exit(e.Left, in_loop) || has_nonlocal_exit(e.Right, in_loop)
	case ast.StRange:
		return has_nonlocal_exit(e.Start, in_loop) || has_nonlocal_exit(e.End, in_loop) || has_nonlocal_exit(e.Step, in_loop)
	case ast.StTupleExpr:
		for el in e.Elems {
			if has_nonlocal_exit(el, in_loop) do return true
		}
	case ast.StTypeAscription:
		return has_nonlocal_exit(e.Expr, in_loop)
	case ast.StAssign:
		return has_nonlocal_exit(e.Target, in_loop) || has_nonlocal_exit(e.Value, in_loop)
	case ast.StMember:
		return has_nonlocal_exit(e.Object, in_loop)
	case ast.StCall:
		if has_nonlocal_exit(e.Callee, in_loop) do return true
		for arg in e.Args {
			if has_nonlocal_exit(arg, in_loop) do return true
		}
	case ast.StNewArray:
		return has_nonlocal_exit(e.Size, in_loop)
	case ast.StIf:
		return has_nonlocal_exit(e.Cond, in_loop) || has_nonlocal_exit(e.ThenBranch, in_loop) || has_nonlocal_exit(e.ElseBranch, in_loop)
	case ast.StWhile:
		return has_nonlocal_exit(e.Cond, in_loop) || has_nonlocal_exit(e.Body, true)
	case ast.StFor:
		for cl in e.Clauses {
			if has_nonlocal_exit(cl.Expr, true) do return true
		}
		return has_nonlocal_exit(e.Body, true)
	case ast.StMatch:
		if has_nonlocal_exit(e.Scrutinee, in_loop) do return true
		for mc in e.Cases {
			if has_nonlocal_exit(mc.Guard, in_loop) || has_nonlocal_exit(mc.Body, in_loop) do return true
		}
	case ast.StBlock:
		for st in e.Stmts {
			#partial switch s in st {
			case ast.StValVarStmt:
				if has_nonlocal_exit(s.Init, in_loop) do return true
			case ast.StExprStmt:
				if has_nonlocal_exit(s.Expr, in_loop) do return true
			case ast.StDeferStmt:
				if has_nonlocal_exit(s.Body, in_loop) do return true
			}
		}
	}
	return false
}

is_comptime_io_stdlib_owner :: proc(tag: string) -> bool {
	if strings.has_prefix(tag, "IO#") {
		return true
	}
	switch tag {
	case "Fs#Module", "File#Module", "Process#Module", "Net#Module", "Http#Module",
	     "Task#Module", "Future#Module", "Channel#Module", "Mutex#Module", "AtomicInt#Module",
	     "Poll#Module", "Signal#Module", "Ffi#Module", "CPtr#Module", "Assert#Module":
		return true
	}
	return false
}

// Checks whether any `case ident =>` bare pattern inside `expr` binds against an enclosing
// runtime local or closure upvalue (see `resolve_variant_pattern_target`).
find_runtime_pattern_const_ref :: proc(
	c: ^StCompiler,
	fs: ^FuncScope,
	expr: ^ast.StExpr,
	bound: map[string]bool,
	arena: mem.Allocator,
) -> (string, ^ast.StExpr, bool) {
	if expr == nil do return "", nil, false

	check_pat :: proc(c: ^StCompiler, fs: ^FuncScope, pat: ast.StPattern, bound: map[string]bool) -> (string, bool) {
		switch p in pat {
		case ast.StWildcardPattern, ast.StLitPattern:
			return "", false
		case ast.StTuplePattern:
			for el in p.Elems {
				if nm, hit := check_pat(c, fs, el, bound); hit do return nm, true
			}
		case ast.StConsPattern:
			if p.Head != nil {
				if nm, hit := check_pat(c, fs, p.Head^, bound); hit do return nm, true
			}
			if p.Tail != nil {
				if nm, hit := check_pat(c, fs, p.Tail^, bound); hit do return nm, true
			}
		case ast.StListPattern:
			for el in p.Elems {
				if nm, hit := check_pat(c, fs, el, bound); hit do return nm, true
			}
		case ast.StOrPattern:
			if p.Left != nil {
				if nm, hit := check_pat(c, fs, p.Left^, bound); hit do return nm, true
			}
			if p.Right != nil {
				if nm, hit := check_pat(c, fs, p.Right^, bound); hit do return nm, true
			}
		case ast.StVariantPattern:
			if !p.HasParens && p.EnumName == "" && !bound[p.TagName] &&
			   p.TagName != "Some" && p.TagName != "None" && p.TagName != "Ok" && p.TagName != "Err" {
				any_enum_case := false
				for _, emap in c.enums {
					if _, has_c := emap[p.TagName]; has_c {
						any_enum_case = true
						break
					}
				}
				if !any_enum_case {
					if _, is_loc := lookup_local(fs, p.TagName); is_loc {
						if _, is_ct := lookup_comptime_local(fs, p.TagName); !is_ct {
							return p.TagName, true
						}
					}
					if _, is_uv := fs.upvalues[p.TagName]; is_uv {
						return p.TagName, true
					}
				}
			}
			for sub in p.SubPatterns {
				if nm, hit := check_pat(c, fs, sub, bound); hit do return nm, true
			}
		}
		return "", false
	}

	#partial switch e in expr^ {
	case ast.StUnary:
		return find_runtime_pattern_const_ref(c, fs, e.Operand, bound, arena)
	case ast.StTry:
		return find_runtime_pattern_const_ref(c, fs, e.Operand, bound, arena)
	case ast.StBinary:
		if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, e.Left, bound, arena); hit do return nm, nd, true
		return find_runtime_pattern_const_ref(c, fs, e.Right, bound, arena)
	case ast.StRange:
		if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, e.Start, bound, arena); hit do return nm, nd, true
		if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, e.End, bound, arena); hit do return nm, nd, true
		return find_runtime_pattern_const_ref(c, fs, e.Step, bound, arena)
	case ast.StTupleExpr:
		for el in e.Elems {
			if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, el, bound, arena); hit do return nm, nd, true
		}
	case ast.StTypeAscription:
		return find_runtime_pattern_const_ref(c, fs, e.Expr, bound, arena)
	case ast.StAssign:
		if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, e.Target, bound, arena); hit do return nm, nd, true
		return find_runtime_pattern_const_ref(c, fs, e.Value, bound, arena)
	case ast.StMember:
		return find_runtime_pattern_const_ref(c, fs, e.Object, bound, arena)
	case ast.StCall:
		if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, e.Callee, bound, arena); hit do return nm, nd, true
		for arg in e.Args {
			if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, arg, bound, arena); hit do return nm, nd, true
		}
	case ast.StNewArray:
		return find_runtime_pattern_const_ref(c, fs, e.Size, bound, arena)
	case ast.StIf:
		if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, e.Cond, bound, arena); hit do return nm, nd, true
		if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, e.ThenBranch, bound, arena); hit do return nm, nd, true
		return find_runtime_pattern_const_ref(c, fs, e.ElseBranch, bound, arena)
	case ast.StWhile:
		if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, e.Cond, bound, arena); hit do return nm, nd, true
		return find_runtime_pattern_const_ref(c, fs, e.Body, bound, arena)
	case ast.StFor:
		inner := clone_bool_map(bound, arena)
		for cl in e.Clauses {
			if cl.Pattern != nil {
				if nm, hit := check_pat(c, fs, cl.Pattern^, inner); hit do return nm, expr, true
			}
			if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, cl.Expr, inner, arena); hit do return nm, nd, true
			if cl.VarName != "" do inner[cl.VarName] = true
			if cl.Pattern != nil do collect_pattern_bindings(cl.Pattern^, &inner)
		}
		return find_runtime_pattern_const_ref(c, fs, e.Body, inner, arena)
	case ast.StMatch:
		if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, e.Scrutinee, bound, arena); hit do return nm, nd, true
		for mc in e.Cases {
			if nm, hit := check_pat(c, fs, mc.Pattern, bound); hit do return nm, expr, true
			inner := clone_bool_map(bound, arena)
			collect_pattern_bindings(mc.Pattern, &inner)
			if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, mc.Guard, inner, arena); hit do return nm, nd, true
			if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, mc.Body, inner, arena); hit do return nm, nd, true
		}
	case ast.StLambda:
		inner := clone_bool_map(bound, arena)
		for p in e.Params do inner[p] = true
		return find_runtime_pattern_const_ref(c, fs, e.Body, inner, arena)
	case ast.StComptime:
		return find_runtime_pattern_const_ref(c, fs, e.Body, bound, arena)
	case ast.StReturn:
		return find_runtime_pattern_const_ref(c, fs, e.Value, bound, arena)
	case ast.StBlock:
		inner := clone_bool_map(bound, arena)
		for stmt in e.Stmts {
			if ld, is_ld := stmt.(ast.StLocalDefStmt); is_ld do inner[ld.Method.Name] = true
		}
		for stmt in e.Stmts {
			switch s in stmt {
			case ast.StValVarStmt:
				if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, s.Init, inner, arena); hit do return nm, nd, true
				if s.Pattern != nil {
					if nm, hit := check_pat(c, fs, s.Pattern^, inner); hit do return nm, expr, true
					collect_pattern_bindings(s.Pattern^, &inner)
				} else {
					inner[s.Name] = true
				}
			case ast.StLocalDefStmt:
				def_inner := clone_bool_map(inner, arena)
				for p in s.Method.Params {
					if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, p.Default, def_inner, arena); hit do return nm, nd, true
					def_inner[p.Name] = true
				}
				if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, s.Method.Body, def_inner, arena); hit do return nm, nd, true
			case ast.StTypeAliasStmt:
			case ast.StDeferStmt:
				if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, s.Body, inner, arena); hit do return nm, nd, true
			case ast.StExprStmt:
				if nm, nd, hit := find_runtime_pattern_const_ref(c, fs, s.Expr, inner, arena); hit do return nm, nd, true
			}
		}
	}
	return "", nil, false
}

check_comptime_eligible :: proc(c: ^StCompiler, fs: ^FuncScope, expr: ^ast.StExpr) -> (map[string]int, string, ^ast.StExpr, bool) {
	if has_nonlocal_exit(expr) {
		return nil, "performs early return from enclosing function", expr, false
	}
	mentions := make(map[string]bool, allocator = c.arena)
	mention_nodes := make(map[string]^ast.StExpr, allocator = c.arena)
	empty_bound := make(map[string]bool, allocator = c.arena)
	collect_free_mentions(expr, empty_bound, &mentions, c.arena, &mention_nodes)

	if has_external_mutation(expr, empty_bound, c.arena) {
		return nil, "mutates outer state", expr, false
	}
	if uses_mutable_pkg_var(c, fs, expr) {
		return nil, "references runtime mutable package state", expr, false
	}
	if pat_nm, pat_nd, has_pat_rt := find_runtime_pattern_const_ref(c, fs, expr, empty_bound, c.arena); has_pat_rt {
		return nil, fmt.aprintf("depends on runtime binding '%s'", pat_nm, allocator = c.arena), pat_nd, false
	}

	captured_consts := make(map[string]int, allocator = c.arena)

	for name in mentions {
		mnode := mention_nodes[name] if mention_nodes[name] != nil else expr
		if name == "__str" {
			continue
		}
		// Match `emit_ident_read` / `emit_call` lexical & scope resolution order so local
		// bindings, upvalues, `this` members, and user declarations are never shadowed by
		// wildcard-imported stdlib members (e.g. `import std.cli.*` bringing `Cli.spec`
		// into `using_owners` while inside an `object` that defines its own `def spec()`).
		if !is_shadowed(c, fs, name) && (name == "println" || name == "print") {
			return nil, fmt.aprintf("performs runtime I/O ('%s')", name, allocator = c.arena), mnode, false
		}
		if cidx, is_ct := lookup_comptime_local(fs, name); is_ct {
			captured_consts[name] = cidx
			continue
		}
		if _, is_loc := lookup_local(fs, name); is_loc {
			return nil, fmt.aprintf("depends on runtime binding '%s'", name, allocator = c.arena), mnode, false
		}
		if _, is_uv := fs.upvalues[name]; is_uv {
			return nil, fmt.aprintf("depends on runtime closure upvalue '%s'", name, allocator = c.arena), mnode, false
		}
		if fs.has_this {
			if name == "this" || owner_has_field(c, fs, name) {
				return nil, fmt.aprintf("depends on runtime instance member '%s'", name, allocator = c.arena), mnode, false
			}
			if _, _, has_m := owner_find_method(c, fs, name); has_m {
				return nil, fmt.aprintf("depends on runtime instance method '%s'", name, allocator = c.arena), mnode, false
			}
		}
		if _, is_pkg := resolve_import_alias(c, fs, name); is_pkg {
			continue
		}
		if _, _, is_ec := resolve_imported_enum_case(c, fs, name); is_ec {
			continue
		}
		if qowner, _, is_om := resolve_imported_obj_member(c, fs, name); is_om {
			if obj_decl, ok := c.objects[qowner]; ok && len(obj_decl.Fields) > 0 {
				if _, is_pure := c.pure_objects[qowner]; !is_pure {
					return nil, fmt.aprintf("depends on stateful imported object '%s'", qowner, allocator = c.arena), mnode, false
				}
			}
			continue
		}
		if qobj, is_obj := resolve_pkg_object(c, fs, name); is_obj {
			obj_decl := c.objects[qobj]
			if len(obj_decl.Fields) > 0 {
				if _, is_pure := c.pure_objects[qobj]; !is_pure {
					return nil, fmt.aprintf("depends on stateful object '%s'", name, allocator = c.arena), mnode, false
				}
			}
			continue
		}
		if _, is_cls := resolve_pkg_class(c, fs, name); is_cls {
			continue
		}
		if _, _, is_en := resolve_pkg_enum(c, fs, name); is_en {
			continue
		}
		if qvar, vd, is_tv := resolve_pkg_var(c, fs, name); is_tv {
			if vd.IsVar {
				return nil, fmt.aprintf("depends on mutable variable '%s'", name, allocator = c.arena), mnode, false
			}
			if _, has_ct := c.comptime_vars[qvar]; !has_ct {
				return nil, fmt.aprintf("depends on runtime value '%s'", name, allocator = c.arena), mnode, false
			}
			continue
		}
		if _, _, is_tf := resolve_pkg_func(c, fs, name); is_tf {
			continue
		}
		switch name {
		case "println", "print", "printf", "eprintln", "eprint", "eprintf", "readLine",
		     "StdIn", "StdOut", "StdErr", "Console", "Fs", "File", "Process", "Net", "Http",
		     "Task", "Future", "Channel", "Mutex", "AtomicInt", "Poll", "Signal", "Ffi", "CPtr", "Assert",
		     "assertEq", "assertNe", "assertApprox", "assertTrue", "assertFalse",
		     "assertSome", "assertNone", "assertOk", "assertErr", "fail":
			return nil, fmt.aprintf("performs runtime I/O ('%s')", name, allocator = c.arena), mnode, false
		}
		if btag, is_bh := resolve_stdlib_module_handle(fs, name); is_bh {
			if is_comptime_io_stdlib_owner(btag) {
				return nil, fmt.aprintf("performs runtime I/O ('%s')", name, allocator = c.arena), mnode, false
			}
			continue
		}
		if bowner, bmem, is_bm := resolve_imported_stdlib_member(fs, name); is_bm {
			if is_comptime_io_stdlib_owner(bowner) {
				return nil, fmt.aprintf("performs runtime I/O ('%s')", name, allocator = c.arena), mnode, false
			}
			if bowner == "Math#Module" && (bmem == "random" || bmem == "randomInt" || bmem == "randomBetween" || bmem == "setSeed" || bmem == "shuffle" || bmem == "sample" || bmem == "choice") {
				return nil, fmt.aprintf("performs non-deterministic PRNG ('%s')", name, allocator = c.arena), mnode, false
			}
			continue
		}
		if name == "assert" || name == "Math" || name == "ULong" || name == "List" || name == "Array" || name == "Some" || name == "None" ||
		   name == "Ok" || name == "Err" || name == "Option" || name == "Result" || name == "IoError" || name == "NetError" ||
		   name == "Bytes" || name == "Map" || name == "MutableMap" || name == "Set" || name == "MutableSet" ||
		   name == "ArrayBuffer" || name == "Deque" || name == "PriorityQueue" || name == "StringBuilder" ||
		   name == "Iterator" || name == "View" || name == "Ordering" ||
		   name == "Regex" || name == "Path" || name == "DateTime" || name == "Duration" || name == "Time" || name == "Sys" || name == "SeekFrom" ||
		   name == "Crypto" || name == "Base64" || name == "Url" || name == "Json" || name == "Csv" || name == "Toml" || name == "Args" || name == "Cli" || name == "CliSpec" ||
		   name == "Gzip" || name == "Zlib" || name == "Deflate" || name == "Tar" || name == "TarEntry" || name == "Zip" || name == "ZipEntry" || name == "HttpResponse" {
			continue
		}
		return nil, fmt.aprintf("undefined or non-comptime identifier '%s'", name, allocator = c.arena), mnode, false
	}

	return captured_consts, "", expr, true
}

// Compiles `expr` into a temporary bytecode chunk, runs it on a fresh VM instance at
// compile time, and serializes the resulting value into `c.emitter.consts`.
try_eval_comptime_expr :: proc(
	c: ^StCompiler,
	parent_fs: ^FuncScope,
	expr: ^ast.StExpr,
	must_succeed: bool,
) -> (int, bool) {
	if c.in_comptime_eval {
		return -1, false
	}

	saved_pos := enter_node(expr)
	defer current_src_pos = saved_pos

	captured_consts, reason, blame_node, eligible := check_comptime_eligible(c, parent_fs, expr)
	if !eligible {
		if must_succeed {
			saved_blame := enter_node(blame_node)
			defer current_src_pos = saved_blame
			compile_error_with_note(
				parent_fs.filepath,
				"help: 'comptime' blocks run in a deterministic compile-time sandbox; move runtime I/O or mutable state access outside 'comptime'",
				"Comptime evaluation error: %s", reason,
			)
		}
		return -1, false
	}

	// Build temporary chunk for `expr`
	temp_emitter := new(BytecodeEmitter, c.arena)
	temp_emitter.code = make([dynamic]^inst.LabeledInstruction, 0, c.arena)

	saved_emitter := c.emitter
	c.emitter = temp_emitter
	c.in_comptime_eval = true

	temp_fs := make_func_scope(c.arena, parent_fs.pkg_id, parent_fs.filepath, parent_fs.file_imports, "", "", parent_fs.enclosing_enum, false)
	for k, cidx in captured_consts {
		bind_comptime_local(&temp_fs, k, cidx)
		if lb, has_lb := lookup_local(parent_fs, k); has_lb {
			if lb.static_type != nil do temp_fs.comptime_local_types[k] = lb.static_type
			if lb.type_qkey != "" do temp_fs.comptime_local_qkeys[k] = lb.type_qkey
		} else {
			if ct, has_ct := parent_fs.comptime_local_types[k]; has_ct && ct != nil do temp_fs.comptime_local_types[k] = ct
			if cq, has_cq := parent_fs.comptime_local_qkeys[k]; has_cq && cq != "" do temp_fs.comptime_local_qkeys[k] = cq
		}
	}
	scan_captured_vars_in_expr(expr, &temp_fs.captured_vars, c.arena)

	emit_st_expr(c, &temp_fs, expr)

	c.in_comptime_eval = false
	c.emitter = saved_emitter

	if tok.is_diagnostic_capture_mode() && tok.has_captured_diagnostics() {
		return -1, false
	}

	// Emit any new lambdas discovered in `expr` into `c.code_defs` so
	// both this comptime VM run and the final runtime binary can invoke them!
	drain_pending_lambdas_to_defs(c)

	chunk := make([dynamic]^inst.LabeledInstruction, 0, len(c.code_defs) + len(temp_emitter.code) + 16, c.arena)
	append(&chunk, inst.instruction(.Jump, types.data("__comptime_entry", c.arena), c.arena))
	for def_inst in c.code_defs {
		append(&chunk, def_inst)
	}
	append(&chunk, inst.str_to_labeled_inst("__comptime_entry", c.arena))

	for qobj, obj_decl in c.objects {
		obj_type := fmt.aprintf("object$%s", qobj, allocator = c.arena)
		if cidx, is_pure := c.pure_objects[qobj]; is_pure {
			append(&chunk, inst.instruction(.PushConst, types.data(i64(cidx), nil), c.arena))
			append(&chunk, inst.instruction(.Push, types.data(obj_type, c.arena), c.arena))
			append(&chunk, inst.instruction(.Store, nil, c.arena))
		} else if len(obj_decl.Fields) == 0 {
			append(&chunk, inst.instruction(.MakeStruct, types.data(obj_type, c.arena), c.arena))
			append(&chunk, inst.instruction(.Push, types.data(obj_type, c.arena), c.arena))
			append(&chunk, inst.instruction(.Store, nil, c.arena))
		}
	}

	for expr_inst in temp_emitter.code {
		append(&chunk, expr_inst)
	}
	append(&chunk, inst.instruction(.Halt, nil, c.arena))

	bytecode, label_map, pc_to_closure_lbl, resolved_ok := inst.resolve_labels_checked(
		chunk[:],
		c.arena,
		c.consts[:],
		quiet_missing = !must_succeed || tok.is_diagnostic_capture_mode(),
	)
	defer delete(label_map)
	defer delete(pc_to_closure_lbl)

	if !resolved_ok {
		if must_succeed {
			compile_error(parent_fs.filepath, "Comptime evaluation error: unresolved symbol during comptime run")
		}
		return -1, false
	}

	step_limit := 50_000 if tok.is_diagnostic_capture_mode() else 2_000_000
	temp_vm := vm.VM {
		program               = bytecode,
		methods               = label_map,
		const_pool            = c.consts[:],
		comptime_mode         = true,
		comptime_step_limit   = step_limit,
		keep_alive_after_halt = true,
	}
	vm.run_vm(&temp_vm, c.arena)
	defer vm.destroy_vm_state(&temp_vm)

	if temp_vm.comptime_aborted || temp_vm.sp < 1 {
		if must_succeed {
			if len(temp_vm.comptime_abort_reason) > 0 {
				compile_error(parent_fs.filepath, "Comptime evaluation aborted: %s", temp_vm.comptime_abort_reason)
			} else {
				compile_error(parent_fs.filepath, "Comptime evaluation aborted (performed runtime I/O or exceeded step limit)")
			}
		}
		return -1, false
	}

	res_val := temp_vm.stack[temp_vm.sp - 1]
	const_idx, ser_ok := vm.serialize_value_to_pool(&temp_vm, res_val, pc_to_closure_lbl, c.consts, c.arena)
	if !ser_ok {
		if must_succeed {
			compile_error(parent_fs.filepath, "Comptime evaluation error: result cannot be serialized into constant pool")
		}
		return -1, false
	}

	return const_idx, true
}
