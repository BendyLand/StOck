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
import "../instructions"
import "../ops"
import tok "../tokens"
import "../types"
import "../utils"

// ============================================================================
// Layer-3 Semantic Tab Completion, `:doc` Inspector & `:disasm` Disassembler
// (Depends on `line_editor.odin` + compiler/instructions/tokens; 0 calls to `repl.odin`)
// ============================================================================

ReplDeclEntry :: struct {
	key:  string, // e.g. "def:add", "type:User", "ext:0"
	code: string,
}

ReplVarEntry :: struct {
	name:     string,
	type_str: string,
	is_var:   bool,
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
	{":doc",     "Show signature and documentation (:doc <symbol|expr>)"},
	{":disasm",  "Disassemble VM bytecode for an expression or function (:disasm <expr>)"},
	{":load",    "Evaluate a .st file into the current session (:load <path.st>)"},
	{":vars",    "List active session values, variables, and declarations"},
	{":decls",   "List active session function and type declarations"},
	{":imports", "List active session imports"},
	{":history", "Show recent command history (:history [count])"},
	{":reset",   "Clear all session definitions, imports, and VM state"},
	{":clear",   "Alias for :reset"},
	{":quit",    "Exit the REPL"},
}

REPL_KEYWORDS := [?]string{
	"def", "val", "var", "class", "case", "trait", "object", "enum", "type", "extension",
	"import", "using", "private", "override", "extends", "with",
	"match", "if", "then", "else", "for", "yield", "while", "do",
	"return", "break", "continue", "defer", "comptime", "new",
	"true", "false", "Nil", "null",
}

REPL_PRIMITIVE_TYPES := [?]string{
	"Int", "Long", "ULong", "UInt", "Short", "Byte", "Double", "Float", "Boolean", "Char", "String", "Bytes", "Unit", "Any",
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
		case ":load", ":l":
			return complete_load_filepath(line, arg_offset, cur, alloc)
		case ":type", ":t", ":doc", ":d", ":disasm", ":bc":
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
		strings.write_string(&sb, "def __repl_comp_fn(): Unit = {\n")
		if len(state.pending_chunk) > 0 {
			strings.write_string(&sb, "\t")
			strings.write_string(&sb, state.pending_chunk)
			strings.write_byte(&sb, '\n')
		}
		strings.write_byte(&sb, '\t')
		dot_end_byte := strings.builder_len(sb) + id_start
		strings.write_string(&sb, line_prefix)
		if len(ident_prefix) == 0 {
			strings.write_string(&sb, "__repl_cursor__")
		}
		strings.write_string(&sb, "\n}\n")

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
		if len(state.pending_chunk) > 0 {
			strings.write_string(&sb, "def __repl_scope_fn(): Unit = {\n\t")
			strings.write_string(&sb, state.pending_chunk)
			strings.write_string(&sb, "\n\t()\n}\n")
		} else {
			strings.write_string(&sb, "val __repl_scope_anchor = 0\n")
		}
		probe_byte := strings.builder_len(sb) - 4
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

format_repl_doc_query :: proc(
	state: ReplStateSnapshot,
	raw_query: string,
	use_color: bool,
	alloc: mem.Allocator,
) -> (
	output: string,
	ok: bool,
) {
	q := strings.trim_space(raw_query)
	if len(q) == 0 {
		return "Usage: :doc <symbol | Type.member | expression>", false
	}

	// 1. Direct `std.<module>` import module lookup
	for m in compile.STDLIB_IMPORT_MODULES {
		if m.name == q {
			return render_doc_card(fmt.tprintf("%s (import %s.*)", m.signature, m.import_path), m.doc, "", use_color, alloc), true
		}
	}

	// 2. Direct built-in stdlib module lookup (`Fs`, `Ffi`, `Task`, `Json`, `ULong`, ...)
	if md, is_mod := compile.lookup_stdlib_module_doc(q); is_mod {
		// Check that user hasn't shadowed `q` with a session declaration or variable
		shadowed := false
		for v in state.vars {
			if v.name == q do shadowed = true
		}
		for d in state.decls {
			if d.key == fmt.tprintf("type:%s", q) || d.key == fmt.tprintf("obj:%s", q) || d.key == fmt.tprintf("def:%s", q) do shadowed = true
		}
		if !shadowed {
			members := compile.get_stdlib_module_members(q)
			names_b := strings.builder_make(context.temp_allocator)
			if len(members) > 0 {
				strings.write_string(&names_b, "Members: ")
				limit := min(len(members), 18)
				for m, idx in members[:limit] {
					if idx > 0 do strings.write_string(&names_b, ", ")
					strings.write_string(&names_b, m.name)
				}
				if len(members) > limit {
					fmt.sbprintf(&names_b, ", ... (+%d more)", len(members) - limit)
				}
			}
			sig := fmt.tprintf("%s  [import %s]", md.signature, md.import_path)
			return render_doc_card(sig, md.doc, strings.to_string(names_b), use_color, alloc), true
		}
	}

	// 3. Direct `Owner.member` lookup on built-in modules & receiver types (`Fs.open`, `String.split`, `CPtr.readI32`)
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

	// 4. Direct prelude function lookup (`println`, `readLine`, `foldLeft`, ...)
	if pf, is_pf := compile.lookup_prelude_function(q); is_pf {
		shadowed := false
		for d in state.decls {
			if d.key == fmt.tprintf("def:%s", q) do shadowed = true
		}
		if !shadowed {
			return render_doc_card(pf.signature, pf.doc, "Global prelude", use_color, alloc), true
		}
	}

	// 5. Semantic index lookup inside the live REPL session (handles user types/defs/vars & arbitrary expressions)
	tmp_arena := utils.make_arena()
	tmp_alloc := virtual.arena_allocator(tmp_arena)
	defer {
		ast.free_node_positions()
		utils.destroy_arena(tmp_arena)
	}

	preamble := build_preamble_text(state.imports, state.decls, state.vars, "", "", tmp_alloc)

	// Check if `q` directly names a session declaration in `preamble`
	if strings.index_any(q, " .()[]{}\"'") < 0 {
		probe_src := fmt.aprintf("%sval __repl_doc_anchor = 0\n", preamble, allocator = tmp_alloc)
		snap, ifile := run_snapshot_on_virtual_source(probe_src, tmp_alloc)
		if snap != nil && ifile != nil {
			for sd in compile.collect_package_completion_symbols(snap, ifile.pkg_id, ifile.pkg_id, tmp_alloc) {
				if sd.name == q {
					sig := sd.signature if len(sd.signature) > 0 else fmt.tprintf("%s: %s", sd.name, sd.type_str)
					return render_doc_card(sig, sd.doc, "", use_color, alloc), true
				}
			}
		}
	}

	// Otherwise analyze `q` as an expression and inspect the tightest reference at the end of `q`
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

	return fmt.aprintf("No documentation or symbol found for '%s'", q, allocator = alloc), false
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
