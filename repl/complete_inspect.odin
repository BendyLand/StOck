package repl

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"

import "../ast"
import "../compile"
import "../format"
import "../heap"
import tok "../tokens"
import "../utils"

// ============================================================================
// Layer-3 Semantic Tab Completion, `:doc` Inspector & `:disasm` Disassembler
// (Depends on Layer-2 `line_editor.odin` + compiler/format/heap/tokens;
//  0 sibling Layer-3/4 dependencies)
// ============================================================================

ReplDeclEntry :: struct {
	key:  string, // e.g. "def:add", "type:User", "ext:0"
	code: string,
}

ReplVarEntry :: struct {
	name:     string,
	type_str: string,
	is_var:   bool,
	def_code: string,
}

ReplStateSnapshot :: struct {
	imports:       []string,
	decls:         []ReplDeclEntry,
	vars:          []ReplVarEntry,
	pending_chunk: string,
}

REPL_META_COMMANDS := [?][2]string{
	{":help",    "Show REPL commands and keybindings"},
	{":type",    "Infer static type of an expression (:type <expr>)"},
	{":doc",     "Show signature and documentation (:doc <symbol|construct|expr>)"},
	{":docs",    "Alias for :doc (:docs <symbol|construct|expr>)"},
	{":disasm",  "Disassemble VM bytecode for an expression or function (:disasm <expr>)"},
	{":fmt",     "Format an expression or inspect a session declaration (:fmt <code|name>)"},
	{":time",    "Evaluate an expression and report compile & execution timing (:time <expr>)"},
	{":paste",   "Enter multi-line paste mode (:end or Ctrl+D to evaluate, Ctrl+C to cancel)"},
	{":load",    "Evaluate a .st file into the current session (:load <path.st>)"},
	{":reload",  "Reload the most recently :load'ed .st file"},
	{":save",    "Save active session imports, declarations, and bindings to a .st file (:save <path.st>)"},
	{":vars",    "List active session values (with live values) and declarations (:vars [filter])"},
	{":decls",   "List active session function and type declarations (:decls [filter])"},
	{":undef",   "Remove a variable, declaration, or import from the session (:undef <name>)"},
	{":imports", "List active session imports"},
	{":history", "Show recent command history (:history [count])"},
	{":reset",   "Clear all session definitions, imports, and VM state"},
	{":clear",   "Alias for :reset"},
	{":quit",    "Exit the REPL"},
}

decl_entry_symbol_name :: proc(key: string) -> string {
	if strings.has_prefix(key, "ext:") {
		return ""
	}
	if colon := strings.index_byte(key, ':'); colon >= 0 && colon + 1 < len(key) {
		return key[colon + 1:]
	}
	return key
}

decl_entry_header_summary :: proc(d: ReplDeclEntry) -> string {
	trimmed := strings.trim_space(d.code)
	if len(trimmed) == 0 {
		return d.key
	}
	nl := strings.index_byte(trimmed, '\n')
	first := strings.trim_right(trimmed[:nl] if nl >= 0 else trimmed, " \t\r")
	// Strip trailing `=` or `:` opener when body continues on subsequent lines
	if nl >= 0 {
		if strings.has_suffix(first, "=") && !strings.has_suffix(first, "==") {
			first = strings.trim_right(first[:len(first) - 1], " \t")
		} else if strings.has_suffix(first, ":") {
			first = strings.trim_right(first[:len(first) - 1], " \t")
		}
	}
	return first
}

REPL_KEYWORDS := [?]string{
	"def", "val", "var", "class", "case", "trait", "object", "enum", "type", "extension",
	"import", "using", "private", "override", "extends", "with",
	"match", "if", "then", "else", "for", "yield", "while", "do",
	"return", "break", "continue", "defer", "comptime", "new",
	"true", "false", "Nil", "null",
}

REPL_PRIMITIVE_TYPES := [?]string{
	"Int", "Long", "ULong", "UInt", "Short", "Byte", "Double", "Float", "Boolean", "Char", "String", "Bytes",
	"Seq", "Range", "Unit", "Any", "Nothing",
}

build_preamble_text :: proc(
	imports: []string,
	decls: []ReplDeclEntry,
	vars: []ReplVarEntry,
	skip_var_name: string,
	skip_decl_key: string,
	alloc: mem.Allocator,
) -> string {
	b := strings.builder_make(alloc)
	for imp in imports {
		strings.write_string(&b, imp)
		strings.write_byte(&b, '\n')
	}
	if len(imports) > 0 {
		strings.write_byte(&b, '\n')
	}
	for d in decls {
		if skip_decl_key != "" && d.key == skip_decl_key {
			continue
		}
		strings.write_string(&b, d.code)
		strings.write_string(&b, "\n\n")
	}
	for v in vars {
		if skip_var_name != "" && v.name == skip_var_name {
			continue
		}
		kw := "var" if v.is_var else "val"
		strings.write_string(&b, kw)
		strings.write_byte(&b, ' ')
		strings.write_string(&b, v.name)
		strings.write_string(&b, ": ")
		strings.write_string(&b, v.type_str)
		strings.write_string(&b, " = ")
		strings.write_string(&b, v.name)
		strings.write_byte(&b, '\n')
	}
	if len(vars) > 0 {
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

normalize_line_leading_ws_to_tabs :: proc(line: string, alloc: mem.Allocator) -> (norm_line: string, delta_bytes: int) {
	ws := 0
	cols := 0
	for ws < len(line) && (line[ws] == ' ' || line[ws] == '\t') {
		cols += 4 if line[ws] == '\t' else 1
		ws += 1
	}
	if ws == 0 {
		return line, 0
	}
	tabs := (cols + 3) / 4 if cols > 0 else 0
	b := strings.builder_make(alloc)
	for _ in 0 ..< tabs {
		strings.write_byte(&b, '\t')
	}
	strings.write_string(&b, line[ws:])
	res := strings.to_string(b)
	return res, tabs - ws
}

normalize_chunk_leading_ws_to_tabs :: proc(chunk: string, alloc: mem.Allocator) -> string {
	lines := strings.split_lines(chunk, alloc)
	b := strings.builder_make(alloc)
	for l, idx in lines {
		if idx > 0 {
			strings.write_byte(&b, '\n')
		}
		nl, _ := normalize_line_leading_ws_to_tabs(l, alloc)
		strings.write_string(&b, nl)
	}
	return strings.to_string(b)
}

indent_code_block :: proc(code: string, prefix: string, alloc: mem.Allocator) -> string {
	norm := code
	if fsrc, _, fok := format.format_source(code, "<repl_chunk>", alloc); fok {
		norm = strings.trim_right(fsrc, "\n")
	}
	b := strings.builder_make(alloc)
	lines := strings.split_lines(norm, alloc)
	for l, idx in lines {
		if idx > 0 {
			strings.write_byte(&b, '\n')
		}
		if len(strings.trim_space(l)) > 0 {
			strings.write_string(&b, prefix)
			strings.write_string(&b, l)
		}
	}
	return strings.to_string(b)
}

is_repl_ident_byte :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_'
}

has_ci_prefix :: proc(label: string, prefix: string) -> bool {
	if len(prefix) == 0 {
		return true
	}
	if len(label) < len(prefix) {
		return false
	}
	for i := 0; i < len(prefix); i += 1 {
		a := label[i]
		b := prefix[i]
		if a >= 'A' && a <= 'Z' do a += 32
		if b >= 'A' && b <= 'Z' do b += 32
		if a != b do return false
	}
	return true
}

add_cand_unique :: proc(
	out: ^[dynamic]ReplCompletionCandidate,
	seen: ^map[string]bool,
	insert_text: string,
	display: string,
	detail: string,
	prefix: string,
	alloc: mem.Allocator,
) {
	if len(insert_text) == 0 || insert_text == "$error" || seen[insert_text] {
		return
	}
	if !has_ci_prefix(insert_text, prefix) {
		return
	}
	seen[insert_text] = true
	append(out, ReplCompletionCandidate{
		insert_text = strings.clone(insert_text, alloc),
		display     = strings.clone(display if len(display) > 0 else insert_text, alloc),
		detail      = strings.clone(detail, alloc),
	})
}

sort_repl_candidates :: proc(cands: []ReplCompletionCandidate, prefix: string) {
	if len(cands) <= 1 {
		return
	}
	// Exact case-prefix matches sort ahead of case-insensitive matches, then lexicographically
	slice.sort_by(cands, proc(a, b: ReplCompletionCandidate) -> bool {
		return a.insert_text < b.insert_text
	})
	if len(prefix) > 0 {
		exact := make([dynamic]ReplCompletionCandidate, 0, len(cands), context.temp_allocator)
		ci := make([dynamic]ReplCompletionCandidate, 0, len(cands), context.temp_allocator)
		for c in cands {
			if strings.has_prefix(c.insert_text, prefix) {
				append(&exact, c)
			} else {
				append(&ci, c)
			}
		}
		copy(cands[:len(exact)], exact[:])
		copy(cands[len(exact):], ci[:])
	}
}

repl_virtual_probe_path :: proc(alloc: mem.Allocator) -> string {
	cwd, err := os.getwd(context.temp_allocator)
	if err == nil && len(cwd) > 0 {
		return tok.normalize_overlay_path(utils.path_join(cwd, "__repl_probe__.st", context.temp_allocator), alloc)
	}
	return tok.normalize_overlay_path("__repl_probe__.st", alloc)
}

run_snapshot_on_virtual_source :: proc(probe_src: string, arena_alloc: mem.Allocator) -> (^compile.AnalysisSnapshot, ^compile.IndexedFile) {
	probe_path := repl_virtual_probe_path(arena_alloc)
	tok.set_source_overlay(probe_path, probe_src)
	defer tok.remove_source_overlay(probe_path)

	snap := compile.analyze_entry_for_lsp(probe_path, arena_alloc)
	if snap == nil {
		return nil, nil
	}
	if ifile, ok := snap.files[probe_path]; ok {
		return snap, ifile
	}
	for _, ifile in snap.files {
		return snap, ifile
	}
	return snap, nil
}

// ============================================================================
// Filesystem Path Completion for `:load <path>`
// ============================================================================

complete_load_filepath :: proc(
	line: string,
	arg_start: int,
	cursor_byte: int,
	alloc: mem.Allocator,
) -> (
	replace_start: int,
	candidates: []ReplCompletionCandidate,
) {
	raw_arg := line[arg_start:cursor_byte]
	quote_offset := 0
	if len(raw_arg) > 0 && raw_arg[0] == '"' {
		quote_offset = 1
		raw_arg = raw_arg[1:]
	}

	dir_prefix := ""
	search_dir := "."
	file_prefix := raw_arg

	last_sep := -1
	for i := len(raw_arg) - 1; i >= 0; i -= 1 {
		if raw_arg[i] == '/' || raw_arg[i] == '\\' {
			last_sep = i
			break
		}
	}
	if last_sep >= 0 {
		dir_prefix = raw_arg[:last_sep + 1]
		search_dir = raw_arg[:last_sep] if last_sep > 0 else "/"
		file_prefix = raw_arg[last_sep + 1:]
	}

	replace_start = arg_start + quote_offset + len(dir_prefix)

	if !os.is_dir(search_dir) {
		return replace_start, nil
	}
	fd, err := os.open(search_dir)
	if err != nil {
		return replace_start, nil
	}
	entries, rerr := os.read_dir(fd, -1, context.temp_allocator)
	os.close(fd)
	if rerr != nil {
		return replace_start, nil
	}

	out := make([dynamic]ReplCompletionCandidate, 0, 16, alloc)
	seen := make(map[string]bool, allocator = context.temp_allocator)
	show_hidden := len(file_prefix) > 0 && file_prefix[0] == '.'

	for e in entries {
		if len(e.name) == 0 {
			continue
		}
		if !show_hidden && e.name[0] == '.' {
			continue
		}
		if e.type == .Directory {
			ins := fmt.tprintf("%s/", e.name)
			add_cand_unique(&out, &seen, ins, ins, "directory", file_prefix, alloc)
		} else if strings.has_suffix(e.name, ".st") || strings.has_suffix(e.name, ".star") {
			det := "StOck source" if strings.has_suffix(e.name, ".st") else "StOck archive"
			add_cand_unique(&out, &seen, e.name, e.name, det, file_prefix, alloc)
		}
	}

	sort_repl_candidates(out[:], file_prefix)
	return replace_start, out[:]
}

// ============================================================================
// Import Completion (`import std.<Tab>` & Workspace Packages)
// ============================================================================

complete_repl_import :: proc(
	line_prefix: string,
	after_import_idx: int,
	alloc: mem.Allocator,
) -> (
	replace_start: int,
	candidates: []ReplCompletionCandidate,
) {
	after := line_prefix[after_import_idx:]
	// Skip leading spaces or opening `"`
	ws := 0
	for ws < len(after) && (after[ws] == ' ' || after[ws] == '\t' || after[ws] == '"') {
		ws += 1
	}
	q := after[ws:]
	q_start := after_import_idx + ws

	out := make([dynamic]ReplCompletionCandidate, 0, 24, alloc)
	seen := make(map[string]bool, allocator = context.temp_allocator)

	if strings.has_prefix(q, "std.") || strings.has_prefix(q, "std/") {
		sub_prefix := q[4:]
		replace_start = q_start + 4
		for m in compile.STDLIB_IMPORT_MODULES {
			short_name := m.name[4:] if strings.has_prefix(m.name, "std.") else m.name
			add_cand_unique(&out, &seen, short_name, short_name, m.doc, sub_prefix, alloc)
		}
		sort_repl_candidates(out[:], sub_prefix)
		return replace_start, out[:]
	}

	replace_start = q_start
	for m in compile.STDLIB_IMPORT_MODULES {
		add_cand_unique(&out, &seen, m.name, m.name, m.doc, q, alloc)
	}

	if fd, err := os.open("."); err == nil {
		entries, rerr := os.read_dir(fd, -1, context.temp_allocator)
		os.close(fd)
		if rerr == nil {
			for e in entries {
				if len(e.name) == 0 || e.name[0] == '.' do continue
				if e.type == .Directory {
					sub_st := compile.list_st_files_in_dir(e.name, context.temp_allocator)
					if len(sub_st) > 0 {
						add_cand_unique(&out, &seen, e.name, e.name, fmt.tprintf("package %s", e.name), q, alloc)
					}
				} else if strings.has_suffix(e.name, ".st") {
					stem := e.name[:len(e.name) - 3]
					pkg := compile.peek_file_package_name(e.name, context.temp_allocator)
					cand := pkg if pkg != "" else stem
					add_cand_unique(&out, &seen, cand, cand, fmt.tprintf("package %s (%s)", cand, e.name), q, alloc)
				}
			}
		}
	}

	sort_repl_candidates(out[:], q)
	return replace_start, out[:]
}

// ============================================================================
// Semantic Dot & Scope Tab Completion
// ============================================================================

populate_repl_dot_candidates :: proc(
	snap: ^compile.AnalysisSnapshot,
	ds: compile.DotCompletionSite,
	ident_prefix: string,
	out: ^[dynamic]ReplCompletionCandidate,
	seen: ^map[string]bool,
	alloc: mem.Allocator,
	arena_alloc: mem.Allocator,
) {
	if ds.is_pkg_alias {
		syms := compile.collect_package_completion_symbols(snap, ds.receiver_pkg_id, ds.caller_pkg_id, arena_alloc)
		for sd in syms {
			det := sd.signature if len(sd.signature) > 0 else sd.type_str
			add_cand_unique(out, seen, sd.name, sd.name, det, ident_prefix, alloc)
		}
		return
	}

	if ds.stdlib_module != "" {
		for sm in compile.get_stdlib_module_members(ds.stdlib_module) {
			add_cand_unique(out, seen, sm.name, sm.name, sm.signature, ident_prefix, alloc)
		}
		return
	}

	is_static := ds.receiver_type == nil && ds.receiver_qkey != ""
	if ds.receiver_qkey != "" {
		members := compile.collect_owner_completion_members(snap, ds.receiver_qkey, is_static, ds.enclosing_owner, arena_alloc)
		for sd in members {
			det := sd.signature if len(sd.signature) > 0 else sd.type_str
			add_cand_unique(out, seen, sd.name, sd.name, det, ident_prefix, alloc)
		}
	}

	type_head := ""
	if ds.receiver_type != nil {
		if nt, is_nt := ds.receiver_type^.(ast.StNamedType); is_nt {
			type_head = compile.clean_qkey_display(nt.Name)
		}
	}
	if type_head != "" {
		for sm in compile.get_stdlib_extra_instance_members(type_head) {
			add_cand_unique(out, seen, sm.name, sm.name, sm.signature, ident_prefix, alloc)
		}
		for sm in compile.get_stdlib_instance_members(type_head) {
			add_cand_unique(out, seen, sm.name, sm.name, sm.signature, ident_prefix, alloc)
		}
		if type_head == "StdIn" || type_head == "StdOut" || type_head == "StdErr" || type_head == "Console" {
			for sm in compile.get_stdlib_module_members(type_head) {
				add_cand_unique(out, seen, sm.name, sm.name, sm.signature, ident_prefix, alloc)
			}
		}
	}

	// Include user-defined `extension` methods matching `type_head` or generic `*`
	if !is_static && snap != nil && snap.compiler != nil {
		for mname, ext_list in snap.compiler.ext_methods {
			for ext in ext_list {
				if ext.recv_head == "*" || (type_head != "" && ext.recv_head == type_head) {
					ret_str := compile.format_clean_type(ext.method.ReturnType, arena_alloc) if ext.method.ReturnType != nil else "Any"
					det := fmt.tprintf("extension def %s: %s", mname, ret_str)
					add_cand_unique(out, seen, mname, mname, det, ident_prefix, alloc)
				}
			}
		}
	}
}

synthesize_fallback_repl_dot_site :: proc(
	snap: ^compile.AnalysisSnapshot,
	ifile: ^compile.IndexedFile,
	state: ReplStateSnapshot,
	recv_ident: string,
	byte_off: int,
) -> (compile.DotCompletionSite, bool) {
	ds := compile.DotCompletionSite{}
	if ifile != nil {
		ds.caller_pkg_id = ifile.pkg_id
	}

	if snap != nil && ifile != nil {
		c := snap.compiler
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
			if nt, is_nt := best_sv.raw_type^.(ast.StNamedType); is_nt && c != nil {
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
		if c != nil {
			q := compile.pkg_qual(ifile.pkg_id, recv_ident, context.temp_allocator)
			if q in c.objects || q in c.enum_decls {
				ds.receiver_qkey = q
				return ds, true
			}
		}
	}

	// Fallback check against session vars (e.g. `myVar.` when surrounding line has a syntax error)
	for v in state.vars {
		if v.name == recv_ident {
			head := v.type_str
			if brk := strings.index_byte(head, '['); brk > 0 {
				head = head[:brk]
			}
			t := new(ast.StType, context.temp_allocator)
			t^ = ast.StNamedType{Name = head}
			ds.receiver_type = t
			if snap != nil && snap.compiler != nil && ifile != nil {
				q := compile.pkg_qual(ifile.pkg_id, head, context.temp_allocator)
				if q in snap.compiler.classes || q in snap.compiler.traits || q in snap.compiler.enum_decls || q in snap.compiler.objects {
					ds.receiver_qkey = q
				}
			}
			return ds, true
		}
	}

	if _, is_std := compile.lookup_stdlib_module_doc(recv_ident); is_std {
		ds.stdlib_module = recv_ident
		return ds, true
	}
	return {}, false
}

compute_repl_completions :: proc(
	state: ReplStateSnapshot,
	line: string,
	cursor_byte: int,
	alloc: mem.Allocator,
) -> (
	replace_start: int,
	candidates: []ReplCompletionCandidate,
) {
	cur := clamp(cursor_byte, 0, len(line))
	line_prefix := line[:cur]
	lead_ws := len(line_prefix) - len(strings.trim_left_space(line_prefix))
	trimmed := line_prefix[lead_ws:]

	// 1. Meta-commands (`:...`) on primary prompt
	if len(state.pending_chunk) == 0 && strings.has_prefix(trimmed, ":") {
		sp_idx := strings.index_any(trimmed, " \t")
		if sp_idx < 0 {
			replace_start = lead_ws
			out := make([dynamic]ReplCompletionCandidate, 0, len(REPL_META_COMMANDS), alloc)
			seen := make(map[string]bool, allocator = context.temp_allocator)
			for entry in REPL_META_COMMANDS {
				add_cand_unique(&out, &seen, entry[0], entry[0], entry[1], trimmed, alloc)
			}
			sort_repl_candidates(out[:], trimmed)
			return replace_start, out[:]
		}

		cmd_word := trimmed[:sp_idx]
		arg_offset := lead_ws + sp_idx
		for arg_offset < cur && (line[arg_offset] == ' ' || line[arg_offset] == '\t') {
			arg_offset += 1
		}
		switch cmd_word {
		case ":load", ":l", ":save":
			return complete_load_filepath(line, arg_offset, cur, alloc)
		case ":undef", ":del", ":vars", ":decls":
			q := line[arg_offset:cur]
			out := make([dynamic]ReplCompletionCandidate, 0, len(state.vars) + len(state.decls), alloc)
			seen_u := make(map[string]bool, allocator = context.temp_allocator)
			if cmd_word != ":decls" {
				for i := len(state.vars) - 1; i >= 0; i -= 1 {
					v := state.vars[i]
					kw := "var" if v.is_var else "val"
					add_cand_unique(&out, &seen_u, v.name, v.name, fmt.tprintf("%s %s: %s", kw, v.name, v.type_str), q, alloc)
				}
			}
			for d in state.decls {
				sym := decl_entry_symbol_name(d.key)
				if len(sym) > 0 {
					add_cand_unique(&out, &seen_u, sym, sym, decl_entry_header_summary(d), q, alloc)
				}
			}
			sort_repl_candidates(out[:], q)
			return arg_offset, out[:]
		case ":doc", ":docs", ":d":
			sub_arg := line[arg_offset:cur]
			sub_trim := strings.trim_left_space(sub_arg)
			sub_lead := len(sub_arg) - len(sub_trim)
			if strings.has_prefix(sub_trim, "import ") || strings.has_prefix(sub_trim, "using import ") {
				kw_l := 7 if strings.has_prefix(sub_trim, "import ") else 13
				sub_rep, sub_cands := complete_repl_import(sub_arg, sub_lead + kw_l, alloc)
				return arg_offset + sub_rep, sub_cands
			}
			if strings.has_prefix(sub_trim, "std.") || strings.has_prefix(sub_trim, "std/") || strings.has_prefix(sub_trim, "\"") {
				sub_rep, sub_cands := complete_repl_import(sub_arg, sub_lead, alloc)
				return arg_offset + sub_rep, sub_cands
			}
			sub_rep, sub_cands := compute_repl_completions(
				ReplStateSnapshot{imports = state.imports, decls = state.decls, vars = state.vars},
				sub_arg,
				cur - arg_offset,
				alloc,
			)
			if strings.index_any(sub_trim, " .()[]{}\"'") < 0 {
				merged := make([dynamic]ReplCompletionCandidate, 0, len(sub_cands) + len(compile.LANGUAGE_CONSTRUCT_DOCS) + 2, alloc)
				seen_doc := make(map[string]bool, allocator = context.temp_allocator)
				for c in sub_cands {
					seen_doc[c.insert_text] = true
					append(&merged, c)
				}
				add_cand_unique(&merged, &seen_doc, "std", "std", "StOck standard library index", sub_trim, alloc)
				add_cand_unique(&merged, &seen_doc, "syntax", "syntax", "StOck language constructs & syntax index", sub_trim, alloc)
				for cd in compile.LANGUAGE_CONSTRUCT_DOCS {
					add_cand_unique(&merged, &seen_doc, cd.topic, cd.topic, cd.headline, sub_trim, alloc)
				}
				sort_repl_candidates(merged[:], sub_trim)
				return arg_offset + sub_rep, merged[:]
			}
			return arg_offset + sub_rep, sub_cands
		case ":type", ":t", ":disasm", ":bc", ":time", ":fmt", ":format":
			sub_rep, sub_cands := compute_repl_completions(
				ReplStateSnapshot{imports = state.imports, decls = state.decls, vars = state.vars},
				line[arg_offset:cur],
				cur - arg_offset,
				alloc,
			)
			return arg_offset + sub_rep, sub_cands
		}
		return cur, nil
	}

	// 2. `import <cursor>` or `using import <cursor>`
	if strings.has_prefix(trimmed, "import ") || strings.has_prefix(trimmed, "using import ") {
		kw_len := 7 if strings.has_prefix(trimmed, "import ") else 13
		after := trimmed[kw_len:]
		if strings.index_byte(after, '{') < 0 {
			return complete_repl_import(line_prefix, lead_ws + kw_len, alloc)
		}
	}

	// Extract identifier prefix right before cursor
	id_start := len(line_prefix)
	for id_start > 0 && is_repl_ident_byte(line_prefix[id_start - 1]) {
		id_start -= 1
	}
	ident_prefix := line_prefix[id_start:]
	replace_start = id_start

	tmp_arena := utils.make_arena()
	tmp_alloc := virtual.arena_allocator(tmp_arena)
	defer {
		ast.free_node_positions()
		utils.destroy_arena(tmp_arena)
	}

	preamble := build_preamble_text(state.imports, state.decls, state.vars, "", "", tmp_alloc)

	// 3. Dot completion (`expr.<ident_prefix>`)
	if id_start > 0 && line_prefix[id_start - 1] == '.' {
		sb := strings.builder_make(tmp_alloc)
		strings.write_string(&sb, preamble)
		dot_end_byte := 0
		if len(state.pending_chunk) > 0 {
			norm_pending := normalize_chunk_leading_ws_to_tabs(state.pending_chunk, tmp_alloc)
			norm_lp, ws_delta := normalize_line_leading_ws_to_tabs(line_prefix, tmp_alloc)
			strings.write_string(&sb, norm_pending)
			strings.write_byte(&sb, '\n')
			dot_end_byte = strings.builder_len(sb) + id_start + ws_delta
			strings.write_string(&sb, norm_lp)
			if len(ident_prefix) == 0 {
				strings.write_string(&sb, "__repl_cursor__")
			}
			strings.write_byte(&sb, '\n')
		} else {
			strings.write_string(&sb, "def __repl_comp_fn(): Unit = {\n\t")
			dot_end_byte = strings.builder_len(sb) + id_start
			strings.write_string(&sb, line_prefix)
			if len(ident_prefix) == 0 {
				strings.write_string(&sb, "__repl_cursor__")
			}
			strings.write_string(&sb, "\n}\n")
		}

		snap, ifile := run_snapshot_on_virtual_source(strings.to_string(sb), tmp_alloc)
		out := make([dynamic]ReplCompletionCandidate, 0, 32, alloc)
		seen := make(map[string]bool, allocator = tmp_alloc)

		matched_ds: compile.DotCompletionSite
		found_ds := false
		if ifile != nil {
			for ds in ifile.dot_sites {
				if ds.dot_end_byte == dot_end_byte {
					matched_ds = ds
					found_ds = true
					break
				}
			}
		}
		if !found_ds {
			r_end := id_start - 1
			for r_end > 0 && (line_prefix[r_end - 1] == ' ' || line_prefix[r_end - 1] == '\t') {
				r_end -= 1
			}
			r_start := r_end
			for r_start > 0 && is_repl_ident_byte(line_prefix[r_start - 1]) {
				r_start -= 1
			}
			if r_end > r_start {
				matched_ds, found_ds = synthesize_fallback_repl_dot_site(snap, ifile, state, line_prefix[r_start:r_end], dot_end_byte)
			}
		}

		if found_ds {
			populate_repl_dot_candidates(snap, matched_ds, ident_prefix, &out, &seen, alloc, tmp_alloc)
		}
		sort_repl_candidates(out[:], ident_prefix)
		return replace_start, out[:]
	}

	// 4. Scope, Session, Imported Package, Prelude, Stdlib Module & Keyword Completion
	out := make([dynamic]ReplCompletionCandidate, 0, 48, alloc)
	seen := make(map[string]bool, allocator = tmp_alloc)

	// 4a. Session bound variables (most recent first)
	for i := len(state.vars) - 1; i >= 0; i -= 1 {
		v := state.vars[i]
		kw := "var" if v.is_var else "val"
		add_cand_unique(&out, &seen, v.name, v.name, fmt.tprintf("%s %s: %s", kw, v.name, v.type_str), ident_prefix, alloc)
	}

	// 4b. Session declarations & imported symbols via semantic snapshot
	if len(state.decls) > 0 || len(state.imports) > 0 || len(state.pending_chunk) > 0 {
		sb := strings.builder_make(tmp_alloc)
		strings.write_string(&sb, preamble)
		probe_byte := 0
		if len(state.pending_chunk) > 0 {
			norm_pending := normalize_chunk_leading_ws_to_tabs(state.pending_chunk, tmp_alloc)
			norm_before_id, _ := normalize_line_leading_ws_to_tabs(line_prefix[:id_start], tmp_alloc)
			strings.write_string(&sb, norm_pending)
			strings.write_byte(&sb, '\n')
			strings.write_string(&sb, norm_before_id)
			probe_byte = strings.builder_len(sb) + 1
			strings.write_string(&sb, "__repl_scope_anchor__\n")
		} else {
			strings.write_string(&sb, "val __repl_scope_anchor = 0\n")
			probe_byte = strings.builder_len(sb) - 4
		}
		snap, ifile := run_snapshot_on_virtual_source(strings.to_string(sb), tmp_alloc)
		if snap != nil && ifile != nil {
			for idx := len(ifile.scope_vars) - 1; idx >= 0; idx -= 1 {
				sv := ifile.scope_vars[idx]
				if !strings.has_prefix(sv.name, "__repl_") && probe_byte >= sv.visible_from && probe_byte <= sv.visible_until {
					add_cand_unique(&out, &seen, sv.name, sv.name, sv.signature, ident_prefix, alloc)
				}
			}
			for sd in compile.collect_package_completion_symbols(snap, ifile.pkg_id, ifile.pkg_id, tmp_alloc) {
				if !strings.has_prefix(sd.name, "__repl_") {
					det := sd.signature if len(sd.signature) > 0 else sd.type_str
					add_cand_unique(&out, &seen, sd.name, sd.name, det, ident_prefix, alloc)
				}
			}
			for alias_name, target_pkg in ifile.imports.aliases {
				add_cand_unique(&out, &seen, alias_name, alias_name, fmt.tprintf("import alias (%s)", target_pkg), ident_prefix, alloc)
			}
			for sel_name, sel_sym in ifile.imports.selective_syms {
				if sel_sym.pkg_id == "$builtin$" {
					if md, ok_m := compile.lookup_stdlib_module_doc(sel_sym.orig_name); ok_m {
						add_cand_unique(&out, &seen, sel_name, sel_name, md.signature, ident_prefix, alloc)
					}
				} else {
					for sd in compile.collect_package_completion_symbols(snap, sel_sym.pkg_id, ifile.pkg_id, tmp_alloc) {
						if sd.name == sel_sym.orig_name {
							det := sd.signature if len(sd.signature) > 0 else sd.type_str
							add_cand_unique(&out, &seen, sel_name, sel_name, det, ident_prefix, alloc)
						}
					}
				}
			}
			for wpkg in ifile.imports.using_pkgs {
				if wpkg == "$builtin$" do continue
				for sd in compile.collect_package_completion_symbols(snap, wpkg, ifile.pkg_id, tmp_alloc) {
					det := sd.signature if len(sd.signature) > 0 else sd.type_str
					add_cand_unique(&out, &seen, sd.name, sd.name, det, ident_prefix, alloc)
				}
			}
		}
	}

	// 4c. Prelude functions, built-in stdlib modules, primitive types & keywords
	for pf in compile.PRELUDE_FUNCTIONS {
		add_cand_unique(&out, &seen, pf.name, pf.name, pf.signature, ident_prefix, alloc)
	}
	for md in compile.STDLIB_MODULE_DOCS {
		add_cand_unique(&out, &seen, md.name, md.name, md.signature, ident_prefix, alloc)
	}
	for td in compile.STDLIB_BUILTIN_TYPE_DOCS {
		add_cand_unique(&out, &seen, td.name, td.name, td.signature, ident_prefix, alloc)
	}
	for bt in REPL_PRIMITIVE_TYPES {
		add_cand_unique(&out, &seen, bt, bt, "built-in type", ident_prefix, alloc)
	}
	for kw in REPL_KEYWORDS {
		add_cand_unique(&out, &seen, kw, kw, "keyword", ident_prefix, alloc)
	}

	sort_repl_candidates(out[:], ident_prefix)
	return replace_start, out[:]
}

// ============================================================================
// `:doc <symbol | expr>` Documentation & Signature Lookup
// ============================================================================

render_doc_card :: proc(sig: string, doc: string, extra_footer: string, use_color: bool, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	if len(sig) > 0 {
		if use_color {
			fmt.sbprintf(&b, "\x1b[1;36m%s\x1b[0m", sig)
		} else {
			strings.write_string(&b, sig)
		}
	}
	if len(doc) > 0 {
		if strings.builder_len(b) > 0 {
			strings.write_byte(&b, '\n')
		}
		strings.write_string(&b, "  ")
		strings.write_string(&b, doc)
	}
	if len(extra_footer) > 0 {
		if strings.builder_len(b) > 0 {
			strings.write_byte(&b, '\n')
		}
		if use_color {
			fmt.sbprintf(&b, "  \x1b[2m%s\x1b[0m", extra_footer)
		} else {
			strings.write_string(&b, "  ")
			strings.write_string(&b, extra_footer)
		}
	}
	return strings.to_string(b)
}

write_doc_section_header :: proc(b: ^strings.Builder, title: string, use_color: bool) {
	strings.write_string(b, "\n\n  ")
	if use_color {
		fmt.sbprintf(b, "\x1b[1m%s\x1b[0m", title)
	} else {
		strings.write_string(b, title)
	}
}

write_doc_dim_line :: proc(b: ^strings.Builder, prefix: string, text: string, use_color: bool) {
	strings.write_byte(b, '\n')
	strings.write_string(b, prefix)
	if use_color {
		fmt.sbprintf(b, "\x1b[2m%s\x1b[0m", text)
	} else {
		strings.write_string(b, text)
	}
}

collect_combined_instance_members :: proc(type_head: string, alloc: mem.Allocator) -> []compile.StdMemberInfo {
	extras := compile.get_stdlib_extra_instance_members(type_head)
	base := compile.get_stdlib_instance_members(type_head)
	if len(extras) == 0 {
		return base
	}
	if len(base) == 0 {
		return extras
	}
	out := make([dynamic]compile.StdMemberInfo, 0, len(extras) + len(base), alloc)
	seen := make(map[string]bool, allocator = context.temp_allocator)
	for m in extras {
		seen[m.name] = true
		append(&out, m)
	}
	for m in base {
		if !seen[m.name] {
			seen[m.name] = true
			append(&out, m)
		}
	}
	return out[:]
}

write_member_signature_block :: proc(
	b: ^strings.Builder,
	section_title: string,
	members: []compile.StdMemberInfo,
	max_full: int,
	drilldown_name: string,
	use_color: bool,
) {
	if len(members) == 0 {
		return
	}
	write_doc_section_header(b, section_title, use_color)
	shown := len(members) if max_full <= 0 || len(members) <= max_full else max_full
	for m in members[:shown] {
		strings.write_string(b, "\n    ")
		strings.write_string(b, m.signature)
	}
	if len(members) > shown {
		rem := members[shown:]
		rem_b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&rem_b, "... +%d more (", len(rem))
		preview := min(len(rem), 8)
		for m, idx in rem[:preview] {
			if idx > 0 do strings.write_string(&rem_b, ", ")
			strings.write_string(&rem_b, m.name)
		}
		if len(rem) > preview {
			strings.write_string(&rem_b, ", ...")
		}
		if len(drilldown_name) > 0 {
			fmt.sbprintf(&rem_b, " — run :doc %s for all %d signatures)", drilldown_name, len(members))
		} else {
			strings.write_byte(&rem_b, ')')
		}
		write_doc_dim_line(b, "    ", strings.to_string(rem_b), use_color)
	}
}

render_stdlib_root_index :: proc(use_color: bool, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	title := "module std — StOck Standard Library Imports"
	if use_color {
		fmt.sbprintf(&b, "\x1b[1;36m%s\x1b[0m", title)
	} else {
		strings.write_string(&b, title)
	}
	strings.write_string(&b, "\n  All standard library types, modules, and test assertions are built-in at the top level without imports (organized into `std.*` packages for documentation; optional `import std.<module>.*` / `import std.<module>` forms are also supported).")
	write_doc_section_header(&b, "Available Standard Library Imports:", use_color)

	max_name := 0
	for ov in compile.STDLIB_IMPORT_OVERVIEWS {
		if len(ov.name) > max_name do max_name = len(ov.name)
	}
	for ov in compile.STDLIB_IMPORT_OVERVIEWS {
		strings.write_string(&b, "\n    ")
		strings.write_string(&b, ov.name)
		for _ in 0 ..< (max_name - len(ov.name) + 2) {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, "[")
		for it, idx in ov.items {
			if idx > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, it.name)
		}
		strings.write_string(&b, "] — ")
		strings.write_string(&b, ov.description)
	}
	write_doc_dim_line(&b, "\n  ", "Tip: run :doc std.<module> (e.g. :doc std.fs, :doc std.ffi, :doc std.concurrent) to inspect all types and method signatures.", use_color)
	return strings.to_string(b)
}

render_language_construct_doc :: proc(cd: compile.StdLanguageConstructDoc, use_color: bool, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	if use_color {
		strings.write_string(&b, "\x1b[1;36m")
		strings.write_string(&b, cd.headline)
		strings.write_string(&b, "\x1b[0m")
	} else {
		strings.write_string(&b, cd.headline)
	}
	if len(cd.summary) > 0 {
		strings.write_string(&b, "\n  ")
		strings.write_string(&b, cd.summary)
	}
	if len(cd.syntax) > 0 {
		write_doc_section_header(&b, "Syntax & Example:", use_color)
		lines := strings.split_lines(cd.syntax, context.temp_allocator)
		for ln in lines {
			strings.write_string(&b, "\n    ")
			expanded, _ := strings.replace_all(ln, "\t", "  ", context.temp_allocator)
			strings.write_string(&b, expanded)
		}
	}
	return strings.to_string(b)
}

render_language_constructs_index :: proc(use_color: bool, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	title := "syntax — StOck Language Constructs & Keywords"
	if use_color {
		strings.write_string(&b, "\x1b[1;36m")
		strings.write_string(&b, title)
		strings.write_string(&b, "\x1b[0m")
	} else {
		strings.write_string(&b, title)
	}
	strings.write_string(&b, "\n  Core declarations, expressions, control-flow constructs, and operators available in StOck.")
	active_kws := tok.collect_active_keywords(context.temp_allocator)
	if len(active_kws) > 0 {
		write_doc_section_header(&b, fmt.tprintf("Reserved Lexer Keywords (%d — wrap in backticks like `end` to use as an identifier):", len(active_kws)), use_color)
		strings.write_string(&b, "\n    ")
		line_cols := 4
		for kw, idx in active_kws {
			if idx > 0 {
				if line_cols + 2 + len(kw) > 84 {
					strings.write_string(&b, ",\n    ")
					line_cols = 4
				} else {
					strings.write_string(&b, ", ")
					line_cols += 2
				}
			}
			strings.write_string(&b, kw)
			line_cols += len(kw)
		}
	}
	write_doc_section_header(&b, "Available Construct Topics:", use_color)

	max_topic := 0
	for cd in compile.LANGUAGE_CONSTRUCT_DOCS {
		if len(cd.topic) > max_topic do max_topic = len(cd.topic)
	}
	for cd in compile.LANGUAGE_CONSTRUCT_DOCS {
		strings.write_string(&b, "\n    ")
		strings.write_string(&b, cd.topic)
		for _ in 0 ..< (max_topic - len(cd.topic) + 2) {
			strings.write_byte(&b, ' ')
		}
		// Extract short subtitle after " — " when present
		desc := cd.headline
		if sep := strings.index(cd.headline, " — "); sep >= 0 {
			desc = cd.headline[sep + len(" — "):]
		}
		strings.write_string(&b, "— ")
		strings.write_string(&b, desc)
	}
	write_doc_dim_line(&b, "\n  ", "Tip: inspect any topic above (e.g. `stock docs match`, `stock docs \"case class\"`, or `:doc comptime`), or inspect `std` for standard library modules.", use_color)
	return strings.to_string(b)
}

render_stdlib_import_overview :: proc(ov: compile.StdImportOverview, use_color: bool, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	header := fmt.tprintf("module %s", ov.name)
	if use_color {
		fmt.sbprintf(&b, "\x1b[1;36m%s\x1b[0m", header)
	} else {
		strings.write_string(&b, header)
	}
	strings.write_string(&b, "\n  ")
	strings.write_string(&b, ov.description)
	strings.write_string(&b, "\n  All types and modules in this package are built-in at the top level without imports.")

	// 1. Optional import syntax forms & scope behavior
	write_doc_section_header(&b, "Optional Import Forms:", use_color)
	if len(ov.wildcard_owner) > 0 {
		fmt.sbprintf(&b, "\n    import %s.*            — brings %s.* members directly into scope", ov.name, ov.wildcard_owner)
		if len(ov.default_alias) > 0 {
			fmt.sbprintf(&b, "\n    import %s              — binds module alias '%s' -> %s", ov.name, ov.default_alias, ov.wildcard_owner)
		}
		fmt.sbprintf(&b, "\n    import %s.<Symbol>     — imports a single type or %s member", ov.name, ov.wildcard_owner)
		strings.write_string(&b, "\n    import ")
		strings.write_string(&b, ov.name)
		strings.write_string(&b, ".{...}        — selectively imports listed types or ")
		strings.write_string(&b, ov.wildcard_owner)
		strings.write_string(&b, " members")
	} else {
		names_b := strings.builder_make(context.temp_allocator)
		for it, idx in ov.items {
			if idx > 0 do strings.write_string(&names_b, ", ")
			strings.write_string(&names_b, it.name)
		}
		exported_list := strings.to_string(names_b)
		fmt.sbprintf(&b, "\n    import %s.*            — exports %s", ov.name, exported_list)
		fmt.sbprintf(&b, "\n    import %s.<Symbol>     — imports a single type or module", ov.name)
		strings.write_string(&b, "\n    import ")
		strings.write_string(&b, ov.name)
		strings.write_string(&b, ".{...}        — selectively imports/aliases from {")
		strings.write_string(&b, exported_list)
		strings.write_byte(&b, '}')
	}

	// 2. Contained Types, Companion Objects & Enums
	write_doc_section_header(&b, "Types & Modules:", use_color)
	max_head := 0
	for it in ov.items {
		if len(it.decl_head) > max_head do max_head = len(it.decl_head)
	}
	for it in ov.items {
		strings.write_string(&b, "\n    ")
		strings.write_string(&b, it.decl_head)
		for _ in 0 ..< (max_head - len(it.decl_head) + 2) {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, "— ")
		strings.write_string(&b, it.summary)
		if cinfo, ok_c := compile.lookup_stdlib_type_creation(it.name); ok_c {
			#partial switch cinfo.kind {
			case .Direct_Ctor:
				strings.write_string(&b, "\n        Construction: ")
				strings.write_string(&b, cinfo.how_to_create)
			case .Factory_Method:
				strings.write_string(&b, "\n        Created via: ")
				strings.write_string(&b, cinfo.how_to_create)
			case .Enum_Variants:
				strings.write_string(&b, "\n        Variants: ")
				strings.write_string(&b, cinfo.how_to_create)
			}
		}
	}

	// 3. Explicit Method, Variant & Field Signatures
	is_dense_multi := len(ov.items) > 5
	for it in ov.items {
		if len(it.module_owner) > 0 {
			mod_members := compile.get_stdlib_module_members(it.module_owner)
			if len(mod_members) > 0 {
				sec_title: string
				if is_dense_multi && it.name == "List" {
					sec_title = "Collection Factory Methods (List, Array, ArrayBuffer, Deque, PriorityQueue, Map, Set):"
				} else if strings.has_prefix(it.decl_head, "enum ") {
					sec_title = fmt.tprintf("%s Variants & Constructors:", it.name)
				} else if it.name == ov.wildcard_owner {
					sec_title = fmt.tprintf("%s Methods & Values (unqualified with `import %s.*`):", it.name, ov.name)
				} else {
					sec_title = fmt.tprintf("%s Module Members:", it.name)
				}
				limit := 8 if (is_dense_multi && it.name != "List") else 32
				write_member_signature_block(&b, sec_title, mod_members, limit, it.name, use_color)
			}
		}
		if len(it.instance_type) > 0 {
			inst_members := collect_combined_instance_members(it.instance_type, context.temp_allocator)
			if len(inst_members) > 0 {
				all_vals := true
				for im in inst_members {
					if im.is_method || !strings.has_prefix(im.signature, "val ") {
						all_vals = false
						break
					}
				}
				sec_title: string
				if is_dense_multi && it.name == "List" {
					sec_title = "Sequence Instance Methods (List[T], Array[T], ArrayBuffer[T]):"
				} else if is_dense_multi && it.name == "ArrayBuffer" {
					// Only show ArrayBuffer-specific mutators since Seq methods were just shown under List
					inst_members = compile.get_stdlib_extra_instance_members("ArrayBuffer")
					sec_title = "ArrayBuffer[T] In-Place Mutators:"
				} else if is_dense_multi && it.name == "MutableMap" {
					inst_members = compile.get_stdlib_extra_instance_members("MutableMap")
					sec_title = "MutableMap[K, V] In-Place Mutators:"
				} else if all_vals {
					sec_title = fmt.tprintf("%s Fields:", it.name)
				} else {
					sec_title = fmt.tprintf("%s Instance Fields & Methods:", it.name)
				}
				limit := 10 if is_dense_multi else 18
				write_member_signature_block(&b, sec_title, inst_members, limit, it.name, use_color)
			}
		}
	}

	first_example := ov.items[0].name if len(ov.items) > 0 else "Type"
	tip := fmt.tprintf("Tip: run :doc %s or :doc %s.<member> for per-member documentation.", first_example, first_example)
	write_doc_dim_line(&b, "\n  ", tip, use_color)
	return strings.to_string(b)
}

render_stdlib_symbol_overview :: proc(md: compile.StdModuleDoc, sym_name: string, use_color: bool, alloc: mem.Allocator) -> string {
	b := strings.builder_make(alloc)
	sig := fmt.tprintf("%s  [%s]", md.signature, md.import_path) if len(md.import_path) > 0 else md.signature
	if use_color {
		fmt.sbprintf(&b, "\x1b[1;36m%s\x1b[0m", sig)
	} else {
		strings.write_string(&b, sig)
	}
	if len(md.doc) > 0 {
		strings.write_string(&b, "\n  ")
		strings.write_string(&b, md.doc)
	}
	if cinfo, ok_c := compile.lookup_stdlib_type_creation(sym_name); ok_c {
		#partial switch cinfo.kind {
		case .Direct_Ctor, .Literal_Or_Primitive:
			strings.write_string(&b, "\n  Construction: ")
			strings.write_string(&b, cinfo.how_to_create)
		case .Factory_Method:
			strings.write_string(&b, "\n  Created via: ")
			strings.write_string(&b, cinfo.how_to_create)
			fmt.sbprintf(&b, "  (not directly constructible with %s(...))", sym_name)
		case .Enum_Variants:
			strings.write_string(&b, "\n  Constructed via variants: ")
			strings.write_string(&b, cinfo.how_to_create)
		}
	}
	mod_members := compile.get_stdlib_module_members(sym_name)
	inst_members := collect_combined_instance_members(sym_name, context.temp_allocator)

	if len(mod_members) > 0 {
		title := "Variants & Constructors:" if strings.has_prefix(md.signature, "enum ") else ("Constructors & Companion Members:" if strings.has_prefix(md.signature, "class ") else "Module Members:")
		write_member_signature_block(&b, title, mod_members, 0, "", use_color)
	}
	if len(inst_members) > 0 {
		title := "Instance Fields & Methods:"
		write_member_signature_block(&b, title, inst_members, 0, "", use_color)
	}
	return strings.to_string(b)
}

render_user_package_import_overview :: proc(
	snap: ^compile.AnalysisSnapshot,
	target_pkg_id: string,
	caller_pkg_id: string,
	import_label: string,
	alias_note: string,
	use_color: bool,
	alloc: mem.Allocator,
	tmp_alloc: mem.Allocator,
) -> (string, bool) {
	if snap == nil || target_pkg_id == "" {
		return "", false
	}
	var_unit: ^compile.PackageUnit = nil
	for u in snap.units {
		if u.id == target_pkg_id {
			var_unit = u
			break
		}
	}
	if var_unit == nil {
		return "", false
	}

	syms := compile.collect_package_completion_symbols(snap, target_pkg_id, caller_pkg_id, tmp_alloc)
	b := strings.builder_make(alloc)
	pkg_name := var_unit.declared_pkg if len(var_unit.declared_pkg) > 0 else import_label
	imp_disp := import_label if len(import_label) > 0 else pkg_name
	header := fmt.tprintf("package %s  (import %q)", pkg_name, imp_disp)
	if use_color {
		fmt.sbprintf(&b, "\x1b[1;36m%s\x1b[0m", header)
	} else {
		strings.write_string(&b, header)
	}

	origin := "precompiled .star archive" if (var_unit.is_precompiled_star || var_unit.is_precompiled_sub) else var_unit.dir_path
	if len(origin) > 0 {
		if len(alias_note) > 0 {
			fmt.sbprintf(&b, "\n  Source: %s  (%s)", origin, alias_note)
		} else {
			fmt.sbprintf(&b, "\n  Source: %s", origin)
		}
	} else if len(alias_note) > 0 {
		fmt.sbprintf(&b, "\n  %s", alias_note)
	}

	types_list := make([dynamic]compile.SymDef, 0, len(syms), tmp_alloc)
	funcs_list := make([dynamic]compile.SymDef, 0, len(syms), tmp_alloc)
	for sd in syms {
		#partial switch sd.kind {
		case .Class, .Trait, .Enum, .Object, .TypeAlias:
			append(&types_list, sd)
		case:
			append(&funcs_list, sd)
		}
	}

	if len(types_list) > 0 {
		write_doc_section_header(&b, "Types & Objects:", use_color)
		for td in types_list {
			sig := td.signature if len(td.signature) > 0 else td.name
			strings.write_string(&b, "\n    ")
			strings.write_string(&b, sig)
			if len(td.doc) > 0 {
				first_line := td.doc
				if nl := strings.index_byte(first_line, '\n'); nl >= 0 {
					first_line = first_line[:nl]
				}
				fmt.sbprintf(&b, "  // %s", strings.trim_space(first_line))
			}

			owner_qkey := compile.pkg_qual(target_pkg_id, td.name, tmp_alloc)
			if td.kind == .Enum {
				cases := compile.collect_owner_completion_members(snap, owner_qkey, true, "", tmp_alloc)
				for cm in cases {
					csig := cm.signature if len(cm.signature) > 0 else cm.name
					strings.write_string(&b, "\n      ")
					strings.write_string(&b, csig)
				}
				emethods := compile.collect_owner_completion_members(snap, owner_qkey, false, "", tmp_alloc)
				for em in emethods {
					esig := em.signature if len(em.signature) > 0 else em.name
					strings.write_string(&b, "\n      ")
					strings.write_string(&b, esig)
				}
			} else if td.kind == .Object {
				omembers := compile.collect_owner_completion_members(snap, owner_qkey, true, "", tmp_alloc)
				for om in omembers {
					osig := om.signature if len(om.signature) > 0 else fmt.tprintf("%s: %s", om.name, om.type_str)
					strings.write_string(&b, "\n      ")
					strings.write_string(&b, osig)
				}
			} else if td.kind == .Class || td.kind == .Trait {
				imembers := compile.collect_owner_completion_members(snap, owner_qkey, false, "", tmp_alloc)
				for im in imembers {
					if im.name == "copy" do continue
					isig := im.signature if len(im.signature) > 0 else fmt.tprintf("%s: %s", im.name, im.type_str)
					strings.write_string(&b, "\n      ")
					strings.write_string(&b, isig)
				}
			}
		}
	}

	if len(funcs_list) > 0 {
		write_doc_section_header(&b, "Functions & Values:", use_color)
		for fd in funcs_list {
			fsig := fd.signature if len(fd.signature) > 0 else fmt.tprintf("%s: %s", fd.name, fd.type_str)
			strings.write_string(&b, "\n    ")
			strings.write_string(&b, fsig)
			if len(fd.doc) > 0 {
				first_line := fd.doc
				if nl := strings.index_byte(first_line, '\n'); nl >= 0 {
					first_line = first_line[:nl]
				}
				fmt.sbprintf(&b, "  // %s", strings.trim_space(first_line))
			}
		}
	}

	if snap.compiler != nil && len(snap.compiler.ext_methods) > 0 {
		has_ext := false
		for mname, ext_list in snap.compiler.ext_methods {
			for ext in ext_list {
				if ext.site.pkg_id == target_pkg_id && !ext.is_private {
					if !has_ext {
						write_doc_section_header(&b, "Extension Methods:", use_color)
						has_ext = true
					}
					recv_t := compile.format_clean_type(ext.self_param.Type, tmp_alloc)
					ret_t := compile.format_clean_type(ext.method.ReturnType, tmp_alloc) if ext.method.ReturnType != nil else "Any"
					fmt.sbprintf(&b, "\n    extension (%s: %s) def %s: %s", ext.self_param.Name, recv_t, mname, ret_t)
				}
			}
		}
	}

	if len(types_list) == 0 && len(funcs_list) == 0 {
		strings.write_string(&b, "\n  (no public symbols exported)")
	}
	return strings.to_string(b), true
}

normalize_repl_doc_query :: proc(raw_q: string) -> (cleaned: string, is_explicit_import: bool, is_quoted_path: bool) {
	q := strings.trim_space(raw_q)
	if strings.has_prefix(q, "using import ") {
		q = strings.trim_space(q[len("using import "):])
		is_explicit_import = true
	} else if strings.has_prefix(q, "import ") {
		q = strings.trim_space(q[len("import "):])
		is_explicit_import = true
	}
	if is_explicit_import {
		// Handle `import alias "path"` or `import path as alias`
		if q_idx := strings.index_byte(q, '"'); q_idx > 0 {
			q = strings.trim_space(q[q_idx:])
		} else if as_idx := strings.index(q, " as "); as_idx > 0 {
			q = strings.trim_space(q[:as_idx])
		}
	}
	if len(q) >= 2 && q[0] == '"' && q[len(q) - 1] == '"' {
		q = q[1 : len(q) - 1]
		is_quoted_path = true
	}
	return q, is_explicit_import, is_quoted_path
}

probe_external_package_doc :: proc(
	imp_path: string,
	use_color: bool,
	alloc: mem.Allocator,
	tmp_alloc: mem.Allocator,
) -> (string, bool) {
	clean_path := strings.trim_space(imp_path)
	if strings.has_suffix(clean_path, ".*") || strings.has_suffix(clean_path, "._") {
		clean_path = clean_path[:len(clean_path) - 2]
	}
	if brace := strings.index_byte(clean_path, '{'); brace > 0 {
		clean_path = strings.trim_right(clean_path[:brace], "./")
	}
	if len(clean_path) == 0 || strings.index_any(clean_path, " \t\n\"'()[]{}") >= 0 {
		return "", false
	}
	probe_src := fmt.aprintf("import __repl_doc_pkg %q\nval __repl_doc_anchor = 0\n", clean_path, allocator = tmp_alloc)
	snap, ifile := run_snapshot_on_virtual_source(probe_src, tmp_alloc)
	if snap == nil || ifile == nil {
		return "", false
	}
	if diags, has_d := snap.diagnostics[ifile.filepath]; has_d {
		for d in diags {
			if d.severity == .Error {
				return "", false
			}
		}
	}
	if sel, is_sel := ifile.imports.selective_syms["__repl_doc_pkg"]; is_sel && sel.pkg_id == "$builtin$" {
		is_sub_sym := strings.count(clean_path, "/") >= 2
		if md, ok_m := compile.lookup_stdlib_module_doc(sel.orig_name); ok_m {
			if !is_sub_sym {
				if ov, ok_ov := compile.lookup_stdlib_import_overview(md.import_path); ok_ov {
					return render_stdlib_import_overview(ov, use_color, alloc), true
				}
			}
			return render_stdlib_symbol_overview(md, sel.orig_name, use_color, alloc), true
		}
		if td, ok_t := compile.lookup_stdlib_type_doc(sel.orig_name); ok_t {
			return render_stdlib_symbol_overview(td, sel.orig_name, use_color, alloc), true
		}
	}
	if sm, is_sm := ifile.imports.selective_members["__repl_doc_pkg"]; is_sm {
		owner_name := sm.owner_qkey
		if hash := strings.index_byte(owner_name, '#'); hash > 0 {
			owner_name = owner_name[:hash] if !strings.has_prefix(owner_name, "IO#") else owner_name[hash + 1:]
		}
		if mem_info, ok_mi := compile.lookup_stdlib_module_member(owner_name, sm.orig_name); ok_mi {
			return render_doc_card(fmt.tprintf("%s.%s — %s", owner_name, sm.orig_name, mem_info.signature), mem_info.doc, "", use_color, alloc), true
		}
	}
	if target_pkg, ok_a := ifile.imports.aliases["__repl_doc_pkg"]; ok_a {
		return render_user_package_import_overview(snap, target_pkg, ifile.pkg_id, clean_path, "", use_color, alloc, tmp_alloc)
	}
	return "", false
}

is_stdlib_sym_shadowed :: proc(state: ReplStateSnapshot, name: string) -> bool {
	for v in state.vars {
		if v.name == name do return true
	}
	for d in state.decls {
		if d.key == fmt.tprintf("type:%s", name) || d.key == fmt.tprintf("obj:%s", name) || d.key == fmt.tprintf("def:%s", name) {
			return true
		}
	}
	return false
}

format_repl_doc_query :: proc(
	state: ReplStateSnapshot,
	raw_query: string,
	use_color: bool,
	alloc: mem.Allocator,
) -> (
	output: string,
	ok: bool,
) {
	raw_trimmed := strings.trim_space(raw_query)
	if len(raw_trimmed) == 0 {
		return "Usage: :doc <symbol | std.<module> | \"pkg_path\" | Type.member | expression>", false
	}

	q, is_explicit_import, is_quoted_path := normalize_repl_doc_query(raw_trimmed)
	if len(q) == 0 {
		return "Usage: :doc <symbol | std.<module> | \"pkg_path\" | Type.member | expression>", false
	}

	// 1. Root `std` / `syntax` index & `std.<module>` / `"std/<module>"` / `std.<module>.<Symbol>` import overview lookup
	if q == "std" || q == "std.*" || q == "std/*" {
		return render_stdlib_root_index(use_color, alloc), true
	}
	if !is_explicit_import && !is_stdlib_sym_shadowed(state, q) {
		q_low := strings.to_lower(q, context.temp_allocator)
		if q_low == "syntax" || q_low == "constructs" || q_low == "language" {
			return render_language_constructs_index(use_color, alloc), true
		}
	}
	if ov, is_ov := compile.lookup_stdlib_import_overview(q); is_ov {
		return render_stdlib_import_overview(ov, use_color, alloc), true
	}
	if (strings.has_prefix(q, "std.") || strings.has_prefix(q, "std/")) && strings.index_any(q, " ()[]{}\"'") < 0 {
		sep_ch := u8('.') if strings.has_prefix(q, "std.") else u8('/')
		rest := q[4:]
		if sub_sep := strings.index_byte(rest, sep_ch); sub_sep > 0 {
			mod_part := q[:4 + sub_sep]
			tail := rest[sub_sep + 1:]
			if len(tail) > 0 && strings.index_byte(tail, sep_ch) < 0 {
				if ov_sub, ok_ov_sub := compile.lookup_stdlib_import_overview(mod_part); ok_ov_sub {
					if csym, ok_cs := compile.is_stdlib_import_exported_symbol(ov_sub, tail); ok_cs {
						if md, ok_m := compile.lookup_stdlib_module_doc(csym); ok_m {
							return render_stdlib_symbol_overview(md, csym, use_color, alloc), true
						}
						if td, ok_t := compile.lookup_stdlib_type_doc(csym); ok_t {
							return render_stdlib_symbol_overview(td, csym, use_color, alloc), true
						}
					}
					if len(ov_sub.wildcard_owner) > 0 {
						if sm, ok_m := compile.lookup_stdlib_module_member(ov_sub.wildcard_owner, tail); ok_m {
							return render_doc_card(fmt.tprintf("%s.%s — %s", ov_sub.wildcard_owner, tail, sm.signature), sm.doc, fmt.tprintf("import %s.%s", ov_sub.name, tail), use_color, alloc), true
						}
					}
				}
			}
		}
	}

	tmp_arena := utils.make_arena()
	tmp_alloc := virtual.arena_allocator(tmp_arena)
	defer {
		ast.free_node_positions()
		utils.destroy_arena(tmp_arena)
	}

	// If the user explicitly passed `:doc import ...` or `:doc "pkg/path"`, resolve as an import path first
	if is_explicit_import || is_quoted_path {
		if pkg_doc, ok_p := probe_external_package_doc(q, use_color, alloc, tmp_alloc); ok_p {
			return pkg_doc, true
		}
		dotted_to_slash := q
		if strings.index_byte(q, '.') >= 0 && strings.index_byte(q, '/') < 0 {
			dotted_to_slash, _ = strings.replace_all(q, ".", "/", tmp_alloc)
			if pkg_doc, ok_p2 := probe_external_package_doc(dotted_to_slash, use_color, alloc, tmp_alloc); ok_p2 {
				return pkg_doc, true
			}
		}
	}

	// 2. Direct built-in stdlib module or built-in receiver type lookup (`Fs`, `File`, `CPtr`, `Ffi`, `Task`, `Json`, ...)
	if !is_quoted_path && !is_stdlib_sym_shadowed(state, q) {
		if md, is_mod := compile.lookup_stdlib_module_doc(q); is_mod {
			return render_stdlib_symbol_overview(md, q, use_color, alloc), true
		}
		if td, is_td := compile.lookup_stdlib_type_doc(q); is_td {
			return render_stdlib_symbol_overview(td, q, use_color, alloc), true
		}
	}

	// 3. Direct `Owner.member` lookup on built-in modules & receiver types (`Fs.open`, `String.split`, `CPtr.readI32`)
	if !is_quoted_path {
		if dot := strings.index_byte(q, '.'); dot > 0 && strings.index_any(q, " ()[]{}\"'") < 0 {
			lhs := q[:dot]
			rhs := q[dot + 1:]
			if len(rhs) > 0 && strings.index_byte(rhs, '.') < 0 {
				if sm, ok_m := compile.lookup_stdlib_module_member(lhs, rhs); ok_m {
					return render_doc_card(fmt.tprintf("%s.%s — %s", lhs, rhs, sm.signature), sm.doc, "", use_color, alloc), true
				}
				if si, ok_i := compile.lookup_stdlib_instance_member(lhs, rhs); ok_i {
					return render_doc_card(fmt.tprintf("(%s).%s — %s", lhs, rhs, si.signature), si.doc, "", use_color, alloc), true
				}
			}
		}
	}

	// 4. Direct prelude function lookup (`println`, `readLine`, `Some`, `Ok`, ...)
	if !is_quoted_path {
		if pf, is_pf := compile.lookup_prelude_function(q); is_pf {
			shadowed := false
			for d in state.decls {
				if d.key == fmt.tprintf("def:%s", q) do shadowed = true
			}
			if !shadowed {
				return render_doc_card(pf.signature, pf.doc, "Global prelude", use_color, alloc), true
			}
		}
	}

	// 4b. Fast language construct lookup when no active REPL session symbols could shadow an alias
	has_session_scope := len(state.imports) > 0 || len(state.decls) > 0 || len(state.vars) > 0
	if !is_explicit_import && !has_session_scope {
		if cd, is_cd := compile.lookup_language_construct_doc(q); is_cd {
			return render_language_construct_doc(cd, use_color, alloc), true
		}
	}

	// 5. Semantic index lookup inside the live REPL session (session declarations, active import aliases, selective imports & expressions)
	preamble := build_preamble_text(state.imports, state.decls, state.vars, "", "", tmp_alloc)

	if !is_quoted_path && strings.index_any(q, " .()[]{}\"'") < 0 {
		probe_src := fmt.aprintf("%sval __repl_doc_anchor = 0\n", preamble, allocator = tmp_alloc)
		snap, ifile := run_snapshot_on_virtual_source(probe_src, tmp_alloc)
		if snap != nil && ifile != nil {
			for sd in compile.collect_package_completion_symbols(snap, ifile.pkg_id, ifile.pkg_id, tmp_alloc) {
				if sd.name == q {
					sig := sd.signature if len(sd.signature) > 0 else fmt.tprintf("%s: %s", sd.name, sd.type_str)
					return render_doc_card(sig, sd.doc, "", use_color, alloc), true
				}
			}
			// Active package import alias in session (e.g. `import g "./geom"` -> `:doc g`)
			if target_pkg, is_pkg_alias := ifile.imports.aliases[q]; is_pkg_alias {
				note := fmt.tprintf("active session import alias '%s'", q)
				if pkg_out, ok_po := render_user_package_import_overview(snap, target_pkg, ifile.pkg_id, q, note, use_color, alloc, tmp_alloc); ok_po {
					return pkg_out, true
				}
			}
			// Active selective stdlib module/type alias in session (e.g. `import std.fs` binds `fs` -> `Fs`)
			if sel_sym, is_sel := ifile.imports.selective_syms[q]; is_sel {
				if sel_sym.pkg_id == "$builtin$" {
					if md, ok_m := compile.lookup_stdlib_module_doc(sel_sym.orig_name); ok_m {
						return render_stdlib_symbol_overview(md, sel_sym.orig_name, use_color, alloc), true
					}
					if td, ok_t := compile.lookup_stdlib_type_doc(sel_sym.orig_name); ok_t {
						return render_stdlib_symbol_overview(td, sel_sym.orig_name, use_color, alloc), true
					}
				} else {
					for sd in compile.collect_package_completion_symbols(snap, sel_sym.pkg_id, ifile.pkg_id, tmp_alloc) {
						if sd.name == sel_sym.orig_name {
							sig := sd.signature if len(sd.signature) > 0 else fmt.tprintf("%s: %s", sd.name, sd.type_str)
							return render_doc_card(sig, sd.doc, "", use_color, alloc), true
						}
					}
				}
			}
			// Active selective member or `using` / `.*` imported stdlib method (e.g. `import std.test.*` -> `:doc assertEq`)
			if sel_mem, is_sm := ifile.imports.selective_members[q]; is_sm {
				owner_name := sel_mem.owner_qkey
				if hash := strings.index_byte(owner_name, '#'); hash > 0 {
					owner_name = owner_name[:hash] if !strings.has_prefix(owner_name, "IO#") else owner_name[hash + 1:]
				}
				if sm, ok_m := compile.lookup_stdlib_module_member(owner_name, sel_mem.orig_name); ok_m {
					return render_doc_card(fmt.tprintf("%s.%s — %s", owner_name, sel_mem.orig_name, sm.signature), sm.doc, fmt.tprintf("Imported as '%s'", q), use_color, alloc), true
				}
			}
			for uowner in ifile.imports.using_owners {
				owner_name := uowner
				if hash := strings.index_byte(owner_name, '#'); hash > 0 {
					owner_name = owner_name[:hash] if !strings.has_prefix(owner_name, "IO#") else owner_name[hash + 1:]
				}
				if sm, ok_m := compile.lookup_stdlib_module_member(owner_name, q); ok_m {
					return render_doc_card(fmt.tprintf("%s.%s — %s", owner_name, q, sm.signature), sm.doc, fmt.tprintf("Imported via %s.*", owner_name), use_color, alloc), true
				}
			}
			for upkg in ifile.imports.using_pkgs {
				for sd in compile.collect_package_completion_symbols(snap, upkg, ifile.pkg_id, tmp_alloc) {
					if sd.name == q {
						sig := sd.signature if len(sd.signature) > 0 else fmt.tprintf("%s: %s", sd.name, sd.type_str)
						return render_doc_card(sig, sd.doc, "", use_color, alloc), true
					}
				}
			}
		}
	}

	// 5b. Language construct & keyword lookup inside an active REPL session (after checking active session bindings)
	if !is_explicit_import && has_session_scope && !is_stdlib_sym_shadowed(state, q) {
		if cd, is_cd := compile.lookup_language_construct_doc(q); is_cd {
			return render_language_construct_doc(cd, use_color, alloc), true
		}
	}

	// 6. Analyze `q` as an expression and inspect the tightest reference at the end of `q`
	if !is_quoted_path && !is_explicit_import {
		sb := strings.builder_make(tmp_alloc)
		strings.write_string(&sb, preamble)
		strings.write_string(&sb, "val __repl_doc_probe = (\n\t")
		expr_start := strings.builder_len(sb)
		strings.write_string(&sb, q)
		expr_end := strings.builder_len(sb)
		strings.write_string(&sb, "\n)\n")

		snap, ifile := run_snapshot_on_virtual_source(strings.to_string(sb), tmp_alloc)
		if snap != nil && ifile != nil {
			// Prefer the reference covering the trailing identifier/member of `q`
			target_byte := max(expr_start, expr_end - 1)
			best_ref: compile.SymRef
			best_len := max(int)
			found_ref := false
			for r in ifile.refs {
				if r.span.start >= expr_start && r.span.end <= expr_end && target_byte >= r.span.start && target_byte <= r.span.end {
					slen := r.span.end - r.span.start
					if slen > 0 && slen <= best_len {
						best_ref = r
						best_len = slen
						found_ref = true
					}
				}
			}
			if found_ref {
				sig := best_ref.hover_sig
				doc := best_ref.hover_doc
				if best_ref.target_id != "" {
					if d, has_d := snap.defs[best_ref.target_id]; has_d {
						sig = d.signature
						doc = d.doc
					}
				}
				if len(sig) > 0 || len(doc) > 0 {
					return render_doc_card(sig, doc, "", use_color, alloc), true
				}
			}

			// Fall back to inferred static type via `try_compile_repl_source`
			_, inf_t, _, cok := compile.try_compile_repl_source(strings.to_string(sb), "__repl_doc_probe", false, tmp_alloc)
			if cok && len(inf_t) > 0 {
				return render_doc_card(fmt.tprintf("%s: %s", q, inf_t), "", "", use_color, alloc), true
			}
		}
	}

	// 7. Fallback: check if unquoted `q` names a resolvable local or `-L` library package on disk
	if !is_quoted_path && !is_explicit_import {
		if pkg_doc, ok_p := probe_external_package_doc(q, use_color, alloc, tmp_alloc); ok_p {
			return pkg_doc, true
		}
	}

	return fmt.aprintf("No documentation or symbol found for '%s'", raw_trimmed, allocator = alloc), false
}

// ============================================================================
// `:disasm <expr | symbol>` Targeted VM Bytecode Disassembler
// ============================================================================

format_const_summary :: proc(e: heap.ConstEntry, alloc: mem.Allocator) -> string {
	switch e.kind {
	case .Primitive:
		if e.prim.kind == string {
			return fmt.aprintf("%q", e.prim.value, allocator = alloc)
		}
		return fmt.aprintf("%v", e.prim.value, allocator = alloc)
	case .Struct:
		return fmt.aprintf("Struct %s (%d fields)", e.str_name, len(e.fields), allocator = alloc)
	case .Variant:
		return fmt.aprintf("Variant %s (%d fields)", e.str_name, len(e.elems), allocator = alloc)
	case .List:
		return fmt.aprintf("List (%d elems)", len(e.elems), allocator = alloc)
	case .Array:
		return fmt.aprintf("Array (%d elems)", len(e.elems), allocator = alloc)
	case .Closure:
		return fmt.aprintf("Closure %s (pc=%d)", e.str_name, e.func_pc, allocator = alloc)
	case .Cell:
		return "Cell"
	case .Bytes:
		return fmt.aprintf("Bytes (%d bytes)", len(e.str_name), allocator = alloc)
	case .Map:
		return fmt.aprintf("Map (%d entries)", len(e.elems) / 2, allocator = alloc)
	case .Set:
		return fmt.aprintf("Set (%d elems)", len(e.elems), allocator = alloc)
	case .Regex:
		return fmt.aprintf("Regex /%s/", e.str_name, allocator = alloc)
	}
	return "?"
}

MethodLabelSpan :: struct {
	name:     string,
	start_pc: int,
	end_pc:   int,
}

is_branch_label_name :: proc(lbl: string) -> bool {
	if len(lbl) < 2 || lbl[0] != 'L' {
		return false
	}
	for i := 1; i < len(lbl); i += 1 {
		if lbl[i] < '0' || lbl[i] > '9' {
			return false
		}
	}
	return true
}

label_matches_user_symbol :: proc(lbl: string, sym: string) -> bool {
	if lbl == fmt.tprintf("top$%s", sym) || strings.has_prefix(lbl, fmt.tprintf("top$%s$default$", sym)) {
		return true
	}
	if lbl == sym || strings.has_prefix(lbl, fmt.tprintf("%s.", sym)) || strings.has_prefix(lbl, fmt.tprintf("%s$", sym)) {
		return true
	}
	if lbl == fmt.tprintf("obj$%s", sym) || strings.has_prefix(lbl, fmt.tprintf("obj$%s.", sym)) || lbl == fmt.tprintf("__init_obj$%s", sym) {
		return true
	}
	return false
}

format_repl_disasm_query :: proc(
	state: ReplStateSnapshot,
	raw_target: string,
	use_color: bool,
	alloc: mem.Allocator,
) -> (
	output: string,
	ok: bool,
) {
	target := strings.trim_space(raw_target)
	if len(target) == 0 {
		return "Usage: :disasm <expression | function_or_type_name>", false
	}

	tmp_arena := utils.make_arena()
	tmp_alloc := virtual.arena_allocator(tmp_arena)
	defer {
		ast.free_node_positions()
		utils.destroy_arena(tmp_arena)
	}

	// Check if `target` directly names a session `def`, `type`, or `obj` declaration
	is_session_decl := false
	if strings.index_any(target, " .()[]{}\"'") < 0 {
		def_k := fmt.tprintf("def:%s", target)
		typ_k := fmt.tprintf("type:%s", target)
		obj_k := fmt.tprintf("obj:%s", target)
		for d in state.decls {
			if d.key == def_k || d.key == typ_k || d.key == obj_k {
				is_session_decl = true
				break
			}
		}
	}

	preamble := build_preamble_text(state.imports, state.decls, state.vars, "", "", tmp_alloc)
	compile_src := ""
	probe_fn := "__repl_disasm_probe"

	if is_session_decl {
		// Compile as a library (no top-level main expr) so `preserve_library_exports` keeps 100% of `target`'s methods!
		compile_src = preamble
	} else {
		indented := indent_code_block(target, "\t", tmp_alloc)
		compile_src = fmt.aprintf("%sdef %s(): Any = {{\n%s\n}}\n", preamble, probe_fn, indented, allocator = tmp_alloc)
	}

	bundle, _, diags, cok := compile.try_compile_repl_source(compile_src, "", true, tmp_alloc)
	if !cok {
		eb := strings.builder_make(alloc)
		for d, idx in diags {
			if d.severity == .Error {
				if idx > 0 do strings.write_byte(&eb, '\n')
				fmt.sbprintf(&eb, "Error: %s", d.message)
			}
		}
		return strings.to_string(eb), false
	}
	defer delete(bundle.methods)

	bc := bundle.bytecode[:]
	pc_to_branch_lbls := make(map[int][dynamic]string, allocator = tmp_alloc)
	top_labels := make([dynamic]MethodLabelSpan, 0, len(bundle.methods), tmp_alloc)

	for name, pc in bundle.methods {
		if strings.has_prefix(name, "$impl$") {
			continue
		}
		if is_branch_label_name(name) {
			if !(pc in pc_to_branch_lbls) {
				pc_to_branch_lbls[pc] = make([dynamic]string, 0, 2, tmp_alloc)
			}
			arr := pc_to_branch_lbls[pc]
			append(&arr, name)
			pc_to_branch_lbls[pc] = arr
		} else {
			append(&top_labels, MethodLabelSpan{name = name, start_pc = pc})
		}
	}

	slice.sort_by(top_labels[:], proc(a, b: MethodLabelSpan) -> bool {
		if a.start_pc != b.start_pc {
			return a.start_pc < b.start_pc
		}
		return a.name < b.name
	})

	for i := 0; i < len(top_labels); i += 1 {
		next_pc := len(bc)
		for j := i + 1; j < len(top_labels); j += 1 {
			if top_labels[j].start_pc > top_labels[i].start_pc {
				next_pc = top_labels[j].start_pc
				break
			}
		}
		top_labels[i].end_pc = next_pc
	}

	// Select blocks belonging to `target` (plus any `__lambda_*` closures transitively referenced by them)
	selected := make([dynamic]MethodLabelSpan, 0, 8, tmp_alloc)
	selected_pcs := make(map[int]bool, allocator = tmp_alloc)
	queue_pcs := make([dynamic]int, 0, 8, tmp_alloc)

	for blk in top_labels {
		match := label_matches_user_symbol(blk.name, target) if is_session_decl else label_matches_user_symbol(blk.name, probe_fn)
		if match && !selected_pcs[blk.start_pc] {
			selected_pcs[blk.start_pc] = true
			append(&selected, blk)
			append(&queue_pcs, blk.start_pc)
		}
	}

	// Follow `MakeClosure` / closure constants to include nested lambdas
	qi := 0
	for qi < len(queue_pcs) {
		spc := queue_pcs[qi]
		qi += 1
		blk_end := len(bc)
		for blk in top_labels {
			if blk.start_pc == spc {
				blk_end = blk.end_pc
				break
			}
		}
		for pc := spc; pc < blk_end && pc < len(bc); pc += 1 {
			ins := bc[pc]
			if ins == nil || ins.operand == nil do continue
			opd := ins.operand.?
			if ins.opcode == .MakeClosure && opd.kind == i64 {
				tpc := int(opd.value.(i64))
				if !selected_pcs[tpc] {
					for blk in top_labels {
						if blk.start_pc == tpc {
							selected_pcs[tpc] = true
							append(&selected, blk)
							append(&queue_pcs, tpc)
							break
						}
					}
				}
			} else if ins.opcode == .PushConst && opd.kind == i64 {
				cidx := int(opd.value.(i64))
				if cidx >= 0 && cidx < len(bundle.consts) && bundle.consts[cidx].kind == .Closure {
					tpc := int(bundle.consts[cidx].func_pc)
					if !selected_pcs[tpc] {
						for blk in top_labels {
							if blk.start_pc == tpc {
								selected_pcs[tpc] = true
								append(&selected, blk)
								append(&queue_pcs, tpc)
								break
							}
						}
					}
				}
			}
		}
	}

	if len(selected) == 0 {
		return fmt.aprintf("No bytecode blocks generated for '%s'", target, allocator = alloc), false
	}

	slice.sort_by(selected[:], proc(a, b: MethodLabelSpan) -> bool {
		return a.start_pc < b.start_pc
	})

	b := strings.builder_make(alloc)
	for blk, bidx in selected {
		if bidx > 0 {
			strings.write_byte(&b, '\n')
		}
		disp_name := blk.name
		if !is_session_decl && disp_name == fmt.tprintf("top$%s", probe_fn) {
			disp_name = fmt.tprintf("<expr: %s>", target)
		}
		if use_color {
			fmt.sbprintf(&b, "\x1b[1;35m=== %s (pc %d..%d) ===\x1b[0m\n", disp_name, blk.start_pc, max(blk.start_pc, blk.end_pc - 1))
		} else {
			fmt.sbprintf(&b, "=== %s (pc %d..%d) ===\n", disp_name, blk.start_pc, max(blk.start_pc, blk.end_pc - 1))
		}

		for pc := blk.start_pc; pc < blk.end_pc && pc < len(bc); pc += 1 {
			if blbls, has_bl := pc_to_branch_lbls[pc]; has_bl {
				for bl in blbls {
					if use_color {
						fmt.sbprintf(&b, "  \x1b[33m%s:\x1b[0m\n", bl)
					} else {
						fmt.sbprintf(&b, "  %s:\n", bl)
					}
				}
			}
			ins := bc[pc]
			if ins == nil do continue
			if ins.operand == nil {
				fmt.sbprintf(&b, "  %4d: %v\n", pc, ins.opcode)
			} else {
				opd := ins.operand.?
				comment := ""
				if ins.opcode == .PushConst && opd.kind == i64 {
					cidx := int(opd.value.(i64))
					if cidx >= 0 && cidx < len(bundle.consts) {
						comment = fmt.tprintf("  ; const[%d] = %s", cidx, format_const_summary(bundle.consts[cidx], tmp_alloc))
					}
				} else if (ins.opcode == .Jump || ins.opcode == .JumpIf || ins.opcode == .JumpIfNot) && opd.kind == i64 {
					jpc := int(opd.value.(i64))
					if blbls, has_bl := pc_to_branch_lbls[jpc]; has_bl && len(blbls) > 0 {
						comment = fmt.tprintf("  ; -> %s", blbls[0])
					}
				} else if (ins.opcode == .Call || ins.opcode == .MakeClosure) && opd.kind == i64 {
					cpc := int(opd.value.(i64))
					for tb in top_labels {
						if tb.start_pc == cpc {
							comment = fmt.tprintf("  ; -> %s", tb.name)
							break
						}
					}
				}
				if opd.kind == string {
					fmt.sbprintf(&b, "  %4d: %v (%q)%s\n", pc, ins.opcode, opd.value, comment)
				} else {
					fmt.sbprintf(&b, "  %4d: %v (%v)%s\n", pc, ins.opcode, opd.value, comment)
				}
			}
		}
	}

	return strings.trim_right(strings.to_string(b), "\n"), true
}
