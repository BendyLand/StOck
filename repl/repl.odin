package repl

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"

import "../ast"
import "../compile"
import "../format"
import "../parser"
import tok "../tokens"
import "../utils"
import "../vm"

// ============================================================================
// Layer-4 StOck Interactive & Scriptable REPL Engine (`stock repl`)
// (Depends on `complete_inspect.odin`, `line_editor.odin`, and `term_*.odin`)
// ============================================================================

ReplSession :: struct {
	arena:         ^virtual.Arena,
	alloc:         mem.Allocator,
	vm_sess:       vm.ReplVmSession,
	imports:       [dynamic]string,
	decls:         [dynamic]ReplDeclEntry,
	vars:          [dynamic]ReplVarEntry,
	turn_counter:  int,
	res_counter:   int,
	ext_counter:   int,
	capture_mode:  bool,
	use_color:     bool,
	pending_chunk: string,
	editor:        ^LineEditor,
	out_builder:   strings.Builder,
}

init_session :: proc(s: ^ReplSession, capture_mode: bool = false) {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	use_col := false if capture_mode else term_colors_enabled()
	s^ = ReplSession {
		arena        = arena,
		alloc        = alloc,
		imports      = make([dynamic]string, 0, alloc),
		decls        = make([dynamic]ReplDeclEntry, 0, alloc),
		vars         = make([dynamic]ReplVarEntry, 0, alloc),
		capture_mode = capture_mode,
		use_color    = use_col,
	}
	if capture_mode {
		s.out_builder = strings.builder_make(alloc)
	}
	vm.init_repl_vm_session(&s.vm_sess, nil, capture_mode)
}

destroy_session :: proc(s: ^ReplSession) {
	vm.destroy_repl_vm_session(&s.vm_sess)
	if s.arena != nil {
		ast.free_node_positions()
		utils.destroy_arena(s.arena)
		s.arena = nil
	}
}

reset_session :: proc(s: ^ReplSession) {
	cap_mode := s.capture_mode
	ed_ptr := s.editor
	use_col := s.use_color
	prev_out := ""
	if cap_mode {
		prev_out = strings.clone(strings.to_string(s.out_builder))
	}
	destroy_session(s)
	init_session(s, cap_mode)
	s.editor = ed_ptr
	s.use_color = use_col
	if cap_mode && len(prev_out) > 0 {
		strings.write_string(&s.out_builder, prev_out)
		delete(prev_out)
	}
}

session_state_snapshot :: proc(s: ^ReplSession) -> ReplStateSnapshot {
	return ReplStateSnapshot{
		imports       = s.imports[:],
		decls         = s.decls[:],
		vars          = s.vars[:],
		pending_chunk = s.pending_chunk,
	}
}

repl_print :: proc(s: ^ReplSession, text: string) {
	if s.capture_mode {
		strings.write_string(&s.out_builder, text)
	} else {
		fmt.print(text)
	}
}

repl_println :: proc(s: ^ReplSession, text: string) {
	if s.capture_mode {
		strings.write_string(&s.out_builder, text)
		strings.write_byte(&s.out_builder, '\n')
	} else {
		fmt.println(text)
	}
}

repl_print_error :: proc(s: ^ReplSession, prefix: string, msg: string) {
	if s.use_color && !s.capture_mode {
		repl_println(s, fmt.aprintf("\x1b[1;31m%s:\x1b[0m %s", prefix, msg, allocator = s.alloc))
	} else {
		repl_println(s, fmt.aprintf("%s: %s", prefix, msg, allocator = s.alloc))
	}
}

repl_print_binding :: proc(s: ^ReplSession, name: string, type_str: string, val_str: string) {
	if s.use_color && !s.capture_mode {
		repl_println(s, fmt.aprintf("\x1b[1;36m%s\x1b[0m: \x1b[2m%s\x1b[0m = %s", name, type_str, val_str, allocator = s.alloc))
	} else {
		repl_println(s, fmt.aprintf("%s: %s = %s", name, type_str, val_str, allocator = s.alloc))
	}
}

repl_print_decl_summary :: proc(s: ^ReplSession, summary: string) {
	if s.use_color && !s.capture_mode {
		repl_println(s, fmt.aprintf("\x1b[32m%s\x1b[0m", summary, allocator = s.alloc))
	} else {
		repl_println(s, summary)
	}
}

// Determines whether an interactive input buffer requires continuation lines.
needs_more_input :: proc(buf: string, last_line: string, line_count: int) -> bool {
	trimmed_all := strings.trim_space(buf)
	if len(trimmed_all) == 0 || trimmed_all[0] == ':' {
		return false
	}

	in_line_comment := false
	block_comment_depth := 0
	in_str := false
	in_triple_str := false
	in_char := false
	paren_depth := 0
	bracket_depth := 0
	brace_depth := 0

	i := 0
	for i < len(buf) {
		ch := buf[i]
		if in_line_comment {
			if ch == '\n' do in_line_comment = false
			i += 1
			continue
		}
		if block_comment_depth > 0 {
			if ch == '/' && i + 1 < len(buf) && buf[i + 1] == '*' {
				block_comment_depth += 1
				i += 2
				continue
			}
			if ch == '*' && i + 1 < len(buf) && buf[i + 1] == '/' {
				block_comment_depth -= 1
				i += 2
				continue
			}
			i += 1
			continue
		}
		if in_triple_str {
			if ch == '"' && i + 2 < len(buf) && buf[i + 1] == '"' && buf[i + 2] == '"' {
				in_triple_str = false
				i += 3
				continue
			}
			i += 1
			continue
		}
		if in_str {
			if ch == '\\' && i + 1 < len(buf) {
				i += 2
				continue
			}
			if ch == '"' {
				in_str = false
			}
			i += 1
			continue
		}
		if in_char {
			if ch == '\\' && i + 1 < len(buf) {
				i += 2
				continue
			}
			if ch == '\'' {
				in_char = false
			}
			i += 1
			continue
		}

		if ch == '/' && i + 1 < len(buf) && buf[i + 1] == '/' {
			in_line_comment = true
			i += 2
			continue
		}
		if ch == '/' && i + 1 < len(buf) && buf[i + 1] == '*' {
			block_comment_depth += 1
			i += 2
			continue
		}
		if ch == '"' {
			if i + 2 < len(buf) && buf[i + 1] == '"' && buf[i + 2] == '"' {
				in_triple_str = true
				i += 3
				continue
			}
			in_str = true
			i += 1
			continue
		}
		if ch == '\'' {
			in_char = true
			i += 1
			continue
		}

		switch ch {
		case '(': paren_depth += 1
		case ')': if paren_depth > 0 do paren_depth -= 1
		case '[': bracket_depth += 1
		case ']': if bracket_depth > 0 do bracket_depth -= 1
		case '{': brace_depth += 1
		case '}': if brace_depth > 0 do brace_depth -= 1
		}
		i += 1
	}

	if block_comment_depth > 0 || in_triple_str || in_str || paren_depth > 0 || bracket_depth > 0 || brace_depth > 0 {
		return true
	}

	// Indentation-block continuation:
	// - If already inside a multi-line block (`line_count > 1`), stay open until a blank line is entered.
	trimmed_last := strings.trim_right(last_line, " \t\r\n")
	if line_count > 1 {
		return len(strings.trim_space(trimmed_last)) > 0
	}

	// Strip trailing `//` comment on line 1 before checking block openers
	code_line := trimmed_last
	if cidx := strings.index(code_line, "//"); cidx >= 0 && !strings.contains_rune(code_line[:cidx], '"') {
		code_line = strings.trim_right(code_line[:cidx], " \t")
	}
	for suffix in ([]string{":", "=", "=>", " then", " else", " do", " yield", " match"}) {
		if strings.has_suffix(code_line, suffix) && !strings.has_suffix(code_line, "==") &&
		   !strings.has_suffix(code_line, "!=") && !strings.has_suffix(code_line, "<=") &&
		   !strings.has_suffix(code_line, ">=") {
			return true
		}
	}
	return false
}

build_session_preamble :: proc(s: ^ReplSession, skip_var_name: string, skip_decl_key: string, alloc: mem.Allocator) -> string {
	return build_preamble_text(s.imports[:], s.decls[:], s.vars[:], skip_var_name, skip_decl_key, alloc)
}

upsert_repl_decl :: proc(s: ^ReplSession, key: string, code: string) {
	norm := code
	if fsrc, _, fok := format.format_source(code, "<repl_decl>", s.alloc); fok {
		norm = strings.trim_right(fsrc, "\n")
	}
	cloned_key := strings.clone(key, s.alloc)
	cloned_code := strings.clone(norm, s.alloc)
	for &d in s.decls {
		if d.key == key {
			d.code = cloned_code
			return
		}
	}
	append(&s.decls, ReplDeclEntry{key = cloned_key, code = cloned_code})
}

upsert_repl_var :: proc(s: ^ReplSession, name: string, type_str: string, is_var: bool) {
	safe_type := type_str if len(type_str) > 0 && type_str != "<unknown>" else "Any"
	cloned_name := strings.clone(name, s.alloc)
	cloned_type := strings.clone(safe_type, s.alloc)
	for &v in s.vars {
		if v.name == name {
			v.type_str = cloned_type
			v.is_var = is_var
			return
		}
	}
	append(&s.vars, ReplVarEntry{name = cloned_name, type_str = cloned_type, is_var = is_var})
}

report_repl_diags :: proc(s: ^ReplSession, diags: []tok.CapturedDiagnostic) {
	for d in diags {
		if d.severity == .Error {
			repl_print_error(s, "Error", d.message)
		}
	}
}

extract_field_init_slice :: proc(chunk: string, span: ast.ByteSpan) -> (string, bool) {
	start := max(span.start, 0)
	end := min(span.end, len(chunk))
	if end <= start {
		start = 0
		end = len(chunk)
	}
	sub := chunk[start:end]
	paren_d, brack_d, brace_d := 0, 0, 0
	in_q := false
	for i := 0; i < len(sub); i += 1 {
		c := sub[i]
		if in_q {
			if c == '\\' && i + 1 < len(sub) {
				i += 1
				continue
			}
			if c == '"' do in_q = false
			continue
		}
		if c == '"' {
			in_q = true
			continue
		}
		switch c {
		case '(': paren_d += 1
		case ')': if paren_d > 0 do paren_d -= 1
		case '[': brack_d += 1
		case ']': if brack_d > 0 do brack_d -= 1
		case '{': brace_d += 1
		case '}': if brace_d > 0 do brace_d -= 1
		case '=':
			if paren_d == 0 && brack_d == 0 && brace_d == 0 {
				prev := sub[i - 1] if i > 0 else ' '
				next := sub[i + 1] if i + 1 < len(sub) else ' '
				if prev != '=' && prev != '!' && prev != '<' && prev != '>' && next != '=' && next != '>' {
					return strings.trim_space(sub[i + 1:]), true
				}
			}
		}
	}
	return "", false
}

decl_key_and_summary :: proc(s: ^ReplSession, decl: ast.StTopDecl) -> (key: string, summary: string, is_object: bool) {
	#partial switch d in decl {
	case ast.StMethodDecl:
		return fmt.aprintf("def:%s", d.Name, allocator = s.alloc), fmt.aprintf("defined function %s", d.Name, allocator = s.alloc), false
	case ast.StClassDecl:
		kind_lbl := "case class" if d.IsCase else "class"
		return fmt.aprintf("type:%s", d.Name, allocator = s.alloc), fmt.aprintf("defined %s %s", kind_lbl, d.Name, allocator = s.alloc), false
	case ast.StTraitDecl:
		return fmt.aprintf("type:%s", d.Name, allocator = s.alloc), fmt.aprintf("defined trait %s", d.Name, allocator = s.alloc), false
	case ast.StEnumDecl:
		return fmt.aprintf("type:%s", d.Name, allocator = s.alloc), fmt.aprintf("defined enum %s", d.Name, allocator = s.alloc), false
	case ast.StObjectDecl:
		return fmt.aprintf("obj:%s", d.Name, allocator = s.alloc), fmt.aprintf("defined object %s", d.Name, allocator = s.alloc), true
	case ast.StTypeAliasDecl:
		return fmt.aprintf("type:%s", d.Name, allocator = s.alloc), fmt.aprintf("defined type alias %s", d.Name, allocator = s.alloc), false
	case ast.StExtensionDecl:
		idx := s.ext_counter
		s.ext_counter += 1
		return fmt.aprintf("ext:%d", idx, allocator = s.alloc), "defined extension", false
	}
	return "", "", false
}

top_decl_span :: proc(decl: ast.StTopDecl) -> (ast.ByteSpan, bool) {
	switch d in decl {
	case ast.StMethodDecl:    return d.Span, true
	case ast.StClassDecl:     return d.Span, true
	case ast.StTraitDecl:     return d.Span, true
	case ast.StEnumDecl:      return d.Span, true
	case ast.StObjectDecl:    return d.Span, true
	case ast.StTypeAliasDecl: return d.Span, true
	case ast.StExtensionDecl: return d.Span, true
	case ast.StFieldDecl:     return d.Span, true
	case ast.StTopExpr:
		if d.Expr != nil {
			return ast.node_full_span(d.Expr)
		}
	}
	return {}, false
}

// ============================================================================
// `:load <file.st>` File Loader into Active REPL Session
// ============================================================================

load_file_into_repl :: proc(s: ^ReplSession, raw_arg: string) {
	path := strings.trim_space(raw_arg)
	if len(path) >= 2 && ((path[0] == '"' && path[len(path) - 1] == '"') || (path[0] == '\'' && path[len(path) - 1] == '\'')) {
		path = path[1 : len(path) - 1]
	}
	if len(path) == 0 {
		repl_println(s, "Usage: :load <path/to/file.st>")
		return
	}

	raw_bytes, err := os.read_entire_file(path, s.alloc)
	if err != nil {
		repl_print_error(s, "Error", fmt.aprintf("could not read '%s'", path, allocator = s.alloc))
		return
	}
	src := string(raw_bytes)

	// Strip optional `#!` shebang and `package <name>` header line so declarations merge into the REPL root scope
	lines := strings.split_lines(src, s.alloc)
	clean_b := strings.builder_make(s.alloc)
	for l, idx in lines {
		tl := strings.trim_space(l)
		if idx == 0 && strings.has_prefix(tl, "#!") {
			strings.write_byte(&clean_b, '\n')
			continue
		}
		if strings.has_prefix(tl, "package ") {
			strings.write_byte(&clean_b, '\n')
			continue
		}
		if idx > 0 {
			strings.write_byte(&clean_b, '\n')
		}
		strings.write_string(&clean_b, l)
	}
	clean_src := strings.to_string(clean_b)

	tok.begin_diagnostic_capture(s.alloc)
	prog := parser.parse_source(clean_src, path, s.alloc)
	pdiags := tok.get_captured_diagnostics()
	has_perr := false
	for pd in pdiags {
		if pd.severity == .Error {
			has_perr = true
			break
		}
	}
	var_saved: []tok.CapturedDiagnostic
	if has_perr {
		var_saved = make([]tok.CapturedDiagnostic, len(pdiags), s.alloc)
		copy(var_saved, pdiags)
	}
	tok.end_diagnostic_capture()

	if has_perr {
		report_repl_diags(s, var_saved)
		return
	}

	// 1. Register top-level `import` lines
	for l in strings.split_lines(clean_src, s.alloc) {
		tl := strings.trim_space(l)
		if strings.has_prefix(tl, "import ") || strings.has_prefix(tl, "using import ") {
			_ = eval_chunk(s, tl)
		}
	}

	// 2. Evaluate declarations & top-level statements in order, grouping consecutive type/def declarations
	// together so companion classes/objects and mutually recursive functions compile as a unit.
	decl_batch := strings.builder_make(s.alloc)
	flush_decl_batch :: proc(s: ^ReplSession, b: ^strings.Builder) {
		if strings.builder_len(b^) == 0 {
			return
		}
		txt := strings.to_string(b^)
		strings.builder_reset(b)
		_ = eval_chunk(s, txt)
	}

	for decl in prog.Decls {
		span, ok_sp := top_decl_span(decl)
		if !ok_sp || span.end <= span.start {
			continue
		}
		s0 := clamp(span.start, 0, len(clean_src))
		// Expand `s0` backward to line start so indentation/annotations on the first line stay intact
		for s0 > 0 && clean_src[s0 - 1] != '\n' {
			s0 -= 1
		}
		e0 := clamp(span.end, s0, len(clean_src))
		slice_src := strings.trim_right(clean_src[s0:e0], " \t\r\n")
		if len(strings.trim_space(slice_src)) == 0 {
			continue
		}

		dk, _, _ := decl_key_and_summary(s, decl)
		if dk != "" {
			if strings.builder_len(decl_batch) > 0 {
				strings.write_string(&decl_batch, "\n\n")
			}
			strings.write_string(&decl_batch, slice_src)
		} else {
			flush_decl_batch(s, &decl_batch)
			_ = eval_chunk(s, slice_src)
		}
	}
	flush_decl_batch(s, &decl_batch)
	repl_print_decl_summary(s, fmt.aprintf("loaded %s", path, allocator = s.alloc))
}

// ============================================================================
// REPL Meta-Commands (`:help`, `:type`, `:doc`, `:disasm`, `:load`, `:history`, ...)
// ============================================================================

split_meta_cmd_arg :: proc(trimmed: string) -> (cmd: string, arg: string) {
	sp := strings.index_any(trimmed, " \t")
	if sp < 0 {
		return trimmed, ""
	}
	return trimmed[:sp], strings.trim_space(trimmed[sp + 1:])
}

handle_meta_command :: proc(s: ^ReplSession, cmd_line: string) -> (should_quit: bool) {
	trimmed := strings.trim_space(cmd_line)
	cmd, arg := split_meta_cmd_arg(trimmed)

	switch cmd {
	case ":q", ":quit", ":exit":
		return true

	case ":h", ":help", ":?":
		repl_println(s, "StOck REPL commands:")
		repl_println(s, "  :help, :h              Show this help summary")
		repl_println(s, "  :type <expr>, :t       Infer and display the static type of <expr>")
		repl_println(s, "  :doc, :docs, :d <sym>  Show docs for a language construct, import, module, type, or symbol")
		repl_println(s, "  :disasm <expr|fn>, :bc Disassemble VM bytecode for an expression or session declaration")
		repl_println(s, "  :load <file.st>, :l    Evaluate a .st source file into the current REPL session")
		repl_println(s, "  :imports               List active session imports")
		repl_println(s, "  :vars, :decls          List bound session values, variables, and declarations")
		repl_println(s, "  :history [N], :hist    Show recent command history (default last 25 entries)")
		repl_println(s, "  :reset, :clear         Clear all definitions, imports, and VM state")
		repl_println(s, "  :quit, :q              Exit the REPL")
		repl_println(s, "Interactive shortcuts:")
		repl_println(s, "  Tab                    Context-aware dot, symbol, import, command & filepath completion")
		repl_println(s, "  Up / Down              Navigate persistent command history (~/.stock_history)")
		repl_println(s, "  Alt+P / Alt+N          Cycle history matching current prefix (also PageUp / PageDown)")
		repl_println(s, "  Ctrl+R                 Incremental reverse history search")
		repl_println(s, "  Ctrl+A / E / W / K / L Line start/end, delete word, kill to end, clear screen")
		repl_println(s, "  Ctrl+C / Ctrl+D        Cancel current input buffer / exit on empty prompt")
		return false

	case ":reset", ":clear":
		reset_session(s)
		repl_println(s, "Session reset.")
		return false

	case ":imports":
		if len(s.imports) == 0 {
			repl_println(s, "(no imports)")
		} else {
			for imp in s.imports {
				repl_println(s, imp)
			}
		}
		return false

	case ":vars", ":decls":
		if len(s.vars) == 0 && len(s.decls) == 0 {
			repl_println(s, "(empty session)")
		} else {
			for d in s.decls {
				repl_println(s, d.key)
			}
			for v in s.vars {
				kw := "var" if v.is_var else "val"
				repl_println(s, fmt.aprintf("%s %s: %s", kw, v.name, v.type_str, allocator = s.alloc))
			}
		}
		return false

	case ":history", ":hist":
		if s.editor == nil || len(s.editor.history) == 0 {
			repl_println(s, "(no history)")
			return false
		}
		count := 25
		if len(arg) > 0 {
			if parsed, ok_p := strconv.parse_int(arg); ok_p && parsed > 0 {
				count = parsed
			}
		}
		total := len(s.editor.history)
		start := max(0, total - count)
		for i := start; i < total; i += 1 {
			repl_println(s, fmt.aprintf("%4d  %s", i + 1, s.editor.history[i], allocator = s.alloc))
		}
		return false

	case ":type", ":t":
		if len(arg) == 0 {
			repl_println(s, "Usage: :type <expression>")
			return false
		}
		preamble := build_session_preamble(s, "", "", s.alloc)
		indented := indent_code_block(arg, "\t", s.alloc)
		probe_src := fmt.aprintf("%sval __repl_type_probe = {{\n%s\n}}\n", preamble, indented, allocator = s.alloc)
		_, inferred_t, diags, ok := compile.try_compile_repl_source(probe_src, "__repl_type_probe", false, s.alloc)
		if !ok {
			report_repl_diags(s, diags)
			return false
		}
		repl_println(s, inferred_t)
		return false

	case ":doc", ":docs", ":d":
		if len(arg) == 0 {
			repl_println(s, "Usage: :doc <construct | symbol | std.<module> | \"pkg_path\" | Type.member | expression>")
			return false
		}
		out, _ := format_repl_doc_query(session_state_snapshot(s), arg, s.use_color && !s.capture_mode, s.alloc)
		repl_println(s, out)
		return false

	case ":disasm", ":bc":
		if len(arg) == 0 {
			repl_println(s, "Usage: :disasm <expression | function_or_type_name>")
			return false
		}
		out, _ := format_repl_disasm_query(session_state_snapshot(s), arg, s.use_color && !s.capture_mode, s.alloc)
		repl_println(s, out)
		return false

	case ":load", ":l":
		load_file_into_repl(s, arg)
		return false
	}

	repl_println(s, fmt.aprintf("Unknown REPL command '%s' (type :help for available commands)", trimmed, allocator = s.alloc))
	return false
}

// Evaluates one complete single-line or multi-line input chunk inside `s`.
eval_chunk :: proc(s: ^ReplSession, raw_chunk: string) -> (should_quit: bool) {
	trimmed := strings.trim_space(raw_chunk)
	if len(trimmed) == 0 {
		return false
	}
	if trimmed[0] == ':' {
		return handle_meta_command(s, trimmed)
	}

	// Step 1: Parse the standalone chunk under diagnostic capture to inspect its structure.
	tok.begin_diagnostic_capture(s.alloc)
	chunk_prog := parser.parse_source(raw_chunk, "<repl>", s.alloc)
	parse_diags := tok.get_captured_diagnostics()
	has_parse_err := false
	for pd in parse_diags {
		if pd.severity == .Error {
			has_parse_err = true
			break
		}
	}
	saved_parse_diags: []tok.CapturedDiagnostic
	if has_parse_err {
		saved_parse_diags = make([]tok.CapturedDiagnostic, len(parse_diags), s.alloc)
		copy(saved_parse_diags, parse_diags)
	}
	tok.end_diagnostic_capture()

	if has_parse_err {
		report_repl_diags(s, saved_parse_diags)
		return false
	}

	// Step 2: Handle pure `import ...` chunks
	if len(chunk_prog.Imports) > 0 && len(chunk_prog.Decls) == 0 {
		lines := strings.split_lines(trimmed, s.alloc)
		added := make([dynamic]string, 0, s.alloc)
		for l in lines {
			tl := strings.trim_space(l)
			if len(tl) > 0 {
				append(&added, tl)
			}
		}
		old_len := len(s.imports)
		for imp_line in added {
			exists := false
			for prev in s.imports {
				if prev == imp_line {
					exists = true
					break
				}
			}
			if !exists {
				append(&s.imports, strings.clone(imp_line, s.alloc))
			}
		}
		probe_src := build_session_preamble(s, "", "", s.alloc)
		_, _, diags, ok := compile.try_compile_repl_source(probe_src, "", false, s.alloc)
		if !ok {
			resize(&s.imports, old_len)
			report_repl_diags(s, diags)
			return false
		}
		return false
	}

	// If chunk begins with imports alongside declarations, register valid imports first
	if len(chunk_prog.Imports) > 0 {
		lines := strings.split_lines(raw_chunk, s.alloc)
		rem_b := strings.builder_make(s.alloc)
		for l in lines {
			tl := strings.trim_space(l)
			if strings.has_prefix(tl, "import ") || strings.has_prefix(tl, "using import ") {
				_ = eval_chunk(s, tl)
			} else {
				strings.write_string(&rem_b, l)
				strings.write_byte(&rem_b, '\n')
			}
		}
		return eval_chunk(s, strings.to_string(rem_b))
	}

	// Step 3: Single non-Pattern `val`/`var` binding (`val x = ...` or `var x: Int = ...`)
	if len(chunk_prog.Decls) == 1 {
		if fd, is_fd := chunk_prog.Decls[0].(ast.StFieldDecl); is_fd && fd.Pattern == nil && fd.Name != "" && fd.Name != "_" {
			init_expr_src, has_init := extract_field_init_slice(raw_chunk, fd.Span)
			if has_init {
				preamble := build_session_preamble(s, fd.Name, "", s.alloc)
				probe_src := fmt.aprintf("%s%s\n", preamble, raw_chunk, allocator = s.alloc)
				_, inferred_t, diags, ok := compile.try_compile_repl_source(probe_src, fd.Name, false, s.alloc)
				if !ok {
					report_repl_diags(s, diags)
					return false
				}
				safe_t := inferred_t if len(inferred_t) > 0 && inferred_t != "<unknown>" else "Any"
				turn_id := s.turn_counter
				s.turn_counter += 1
				turn_fn := fmt.aprintf("__repl_turn_%d", turn_id, allocator = s.alloc)
				indented_init := indent_code_block(init_expr_src, "\t\t", s.alloc)
				exec_src := fmt.aprintf(
					"%svar %s: %s = %s\ndef %s(): Unit = {{\n\t%s = {{\n%s\n\t}}\n}}\n",
					preamble, fd.Name, safe_t, fd.Name, turn_fn, fd.Name, indented_init,
					allocator = s.alloc,
				)
				bundle, _, ediags, eok := compile.try_compile_repl_source(exec_src, "", true, s.alloc)
				if !eok {
					safe_t = "Any"
					exec_src = fmt.aprintf(
						"%svar %s: Any = %s\ndef %s(): Unit = {{\n\t%s = {{\n%s\n\t}}\n}}\n",
						preamble, fd.Name, fd.Name, turn_fn, fd.Name, indented_init,
						allocator = s.alloc,
					)
					bundle, _, ediags, eok = compile.try_compile_repl_source(exec_src, "", true, s.alloc)
					if !eok {
						report_repl_diags(s, ediags)
						return false
					}
				}
				defer delete(bundle.methods)
				gkey := fmt.aprintf("topvar$%s", fd.Name, allocator = s.alloc)
				val_str, rerr, cap_out, rok := vm.run_repl_vm_turn(
					&s.vm_sess, bundle.bytecode[:], bundle.methods, bundle.consts, turn_fn, gkey, s.alloc,
				)
				if len(cap_out) > 0 {
					repl_print(s, cap_out)
				}
				if !rok {
					repl_print_error(s, "Runtime error", rerr)
					return false
				}
				upsert_repl_var(s, fd.Name, safe_t, fd.IsVar)
				repl_print_binding(s, fd.Name, safe_t, val_str)
				return false
			}
		}

		// Step 4: Single top-level type / function / object / extension declaration
		dkey, dsum, is_obj := decl_key_and_summary(s, chunk_prog.Decls[0])
		if dkey != "" {
			norm_chunk := raw_chunk
			if fsrc, _, fok := format.format_source(raw_chunk, "<repl_decl>", s.alloc); fok {
				norm_chunk = strings.trim_right(fsrc, "\n")
			}
			preamble := build_session_preamble(s, "", dkey, s.alloc)
			full_src := fmt.aprintf("%s%s\n", preamble, norm_chunk, allocator = s.alloc)
			bundle, _, diags, ok := compile.try_compile_repl_source(full_src, "", is_obj, s.alloc)
			if !ok {
				report_repl_diags(s, diags)
				return false
			}
			if is_obj {
				defer delete(bundle.methods)
				_, rerr, cap_out, rok := vm.run_repl_vm_turn(
					&s.vm_sess, bundle.bytecode[:], bundle.methods, bundle.consts, "", "", s.alloc,
				)
				if len(cap_out) > 0 do repl_print(s, cap_out)
				if !rok {
					repl_print_error(s, "Runtime error", rerr)
					return false
				}
			}
			upsert_repl_decl(s, dkey, trimmed)
			repl_print_decl_summary(s, dsum)
			return false
		}

		// Step 5: Single expression or statement (`StTopExpr`)
		if te, is_te := chunk_prog.Decls[0].(ast.StTopExpr); is_te && te.Expr != nil {
			is_stmt_only := false
			#partial switch ex in te.Expr^ {
			case ast.StAssign, ast.StWhile, ast.StReturn:
				is_stmt_only = true
			case ast.StFor:
				if !ex.IsYield do is_stmt_only = true
			}
			preamble := build_session_preamble(s, "", "", s.alloc)
			res_name := fmt.aprintf("res%d", s.res_counter, allocator = s.alloc)
			indented_probe := indent_code_block(raw_chunk, "\t", s.alloc)
			probe_src := fmt.aprintf("%sval %s = {{\n%s\n}}\n", preamble, res_name, indented_probe, allocator = s.alloc)
			inferred_t := ""
			expr_ok := false
			if !is_stmt_only {
				_, inferred_t, _, expr_ok = compile.try_compile_repl_source(probe_src, res_name, false, s.alloc)
			}

			if !is_stmt_only && expr_ok && inferred_t != "" && inferred_t != "Unit" {
				safe_t := inferred_t if inferred_t != "<unknown>" else "Any"
				turn_id := s.turn_counter
				s.turn_counter += 1
				turn_fn := fmt.aprintf("__repl_turn_%d", turn_id, allocator = s.alloc)
				indented_exec := indent_code_block(raw_chunk, "\t\t", s.alloc)
				exec_src := fmt.aprintf(
					"%svar %s: %s = %s\ndef %s(): Unit = {{\n\t%s = {{\n%s\n\t}}\n}}\n",
					preamble, res_name, safe_t, res_name, turn_fn, res_name, indented_exec,
					allocator = s.alloc,
				)
				bundle, _, _, eok := compile.try_compile_repl_source(exec_src, "", true, s.alloc)
				if !eok {
					safe_t = "Any"
					exec_src = fmt.aprintf(
						"%svar %s: Any = %s\ndef %s(): Unit = {{\n\t%s = {{\n%s\n\t}}\n}}\n",
						preamble, res_name, res_name, turn_fn, res_name, indented_exec,
						allocator = s.alloc,
					)
					bundle, _, _, eok = compile.try_compile_repl_source(exec_src, "", true, s.alloc)
				}
				if eok {
					defer delete(bundle.methods)
					gkey := fmt.aprintf("topvar$%s", res_name, allocator = s.alloc)
					val_str, rerr, cap_out, rok := vm.run_repl_vm_turn(
						&s.vm_sess, bundle.bytecode[:], bundle.methods, bundle.consts, turn_fn, gkey, s.alloc,
					)
					if len(cap_out) > 0 do repl_print(s, cap_out)
					if !rok {
						repl_print_error(s, "Runtime error", rerr)
						return false
					}
					if val_str != "()" {
						s.res_counter += 1
						upsert_repl_var(s, res_name, safe_t, false)
						repl_print_binding(s, res_name, safe_t, val_str)
					}
					return false
				}
			}
		}
	}

	// Step 6: Multi-statement chunk, pattern destructuring, or `Unit`-returning statement
	if len(chunk_prog.Decls) > 1 {
		all_decls := true
		for decl in chunk_prog.Decls {
			dk, _, _ := decl_key_and_summary(s, decl)
			if dk == "" {
				all_decls = false
				break
			}
		}
		if all_decls {
			preamble := build_session_preamble(s, "", "", s.alloc)
			full_src := fmt.aprintf("%s%s\n", preamble, raw_chunk, allocator = s.alloc)
			bundle, _, diags, ok := compile.try_compile_repl_source(full_src, "", true, s.alloc)
			if !ok {
				report_repl_diags(s, diags)
				return false
			}
			defer delete(bundle.methods)
			_, rerr, cap_out, rok := vm.run_repl_vm_turn(
				&s.vm_sess, bundle.bytecode[:], bundle.methods, bundle.consts, "", "", s.alloc,
			)
			if len(cap_out) > 0 do repl_print(s, cap_out)
			if !rok {
				repl_print_error(s, "Runtime error", rerr)
				return false
			}
			for decl in chunk_prog.Decls {
				dk, dsum, _ := decl_key_and_summary(s, decl)
				if dk != "" {
					span, _ := top_decl_span(decl)
					s0 := clamp(span.start, 0, len(raw_chunk))
					for s0 > 0 && raw_chunk[s0 - 1] != '\n' {
						s0 -= 1
					}
					e0 := clamp(span.end, s0, len(raw_chunk))
					slice_txt := strings.trim_space(raw_chunk[s0:e0]) if e0 > s0 else trimmed
					upsert_repl_decl(s, dk, slice_txt)
					repl_print_decl_summary(s, dsum)
				}
			}
			return false
		}
	}

	// General statement execution inside isolated `__repl_turn_N`
	preamble := build_session_preamble(s, "", "", s.alloc)
	turn_id := s.turn_counter
	s.turn_counter += 1
	turn_fn := fmt.aprintf("__repl_turn_%d", turn_id, allocator = s.alloc)
	indented_stmt := indent_code_block(raw_chunk, "\t", s.alloc)
	stmt_src := fmt.aprintf("%sdef %s(): Unit = {{\n%s\n}}\n", preamble, turn_fn, indented_stmt, allocator = s.alloc)
	bundle, _, diags, ok := compile.try_compile_repl_source(stmt_src, "", true, s.alloc)
	if !ok {
		report_repl_diags(s, diags)
		return false
	}
	defer delete(bundle.methods)
	_, rerr, cap_out, rok := vm.run_repl_vm_turn(
		&s.vm_sess, bundle.bytecode[:], bundle.methods, bundle.consts, turn_fn, "", s.alloc,
	)
	if len(cap_out) > 0 do repl_print(s, cap_out)
	if !rok {
		repl_print_error(s, "Runtime error", rerr)
	}
	return false
}

repl_editor_complete_bridge :: proc(
	user_ctx: rawptr,
	line: string,
	cursor_byte: int,
	alloc: mem.Allocator,
) -> (
	replace_start: int,
	candidates: []ReplCompletionCandidate,
) {
	if user_ctx == nil {
		return cursor_byte, nil
	}
	s := (^ReplSession)(user_ctx)
	return compute_repl_completions(session_state_snapshot(s), line, cursor_byte, alloc)
}

// Runs an interactive REPL session reading from `os.stdin` and writing to `os.stdout`.
run_interactive_repl :: proc() -> int {
	sess: ReplSession
	init_session(&sess, false)
	defer destroy_session(&sess)

	hist_path := default_history_filepath(context.temp_allocator)
	ed: LineEditor
	init_line_editor(&ed, hist_path)
	defer {
		_ = editor_save_history(&ed)
		destroy_line_editor(&ed)
	}
	_ = editor_load_history(&ed)

	ed.complete_fn = repl_editor_complete_bridge
	ed.complete_ctx = &sess
	sess.editor = &ed

	if sess.use_color {
		fmt.printfln("\x1b[1;36mStOck %s\x1b[0m Interactive REPL \x1b[2m(:help for commands, Tab to complete, :quit to exit)\x1b[0m", utils.STOCK_VERSION)
	} else {
		fmt.printfln("StOck %s Interactive REPL (:help for commands, Tab to complete, :quit to exit)", utils.STOCK_VERSION)
	}

	chunk_buf := strings.builder_make()
	defer strings.builder_destroy(&chunk_buf)
	line_count := 0

	primary_prompt := "\x1b[1;36mstock>\x1b[0m " if sess.use_color else "stock> "
	cont_prompt := "\x1b[2m   ...\x1b[0m " if sess.use_color else "   ... "

	for {
		sess.pending_chunk = strings.to_string(chunk_buf)
		prompt := primary_prompt if line_count == 0 else cont_prompt

		line, status := editor_read_line(&ed, prompt, line_count > 0)
		switch status {
		case .Interrupt:
			if line_count > 0 {
				strings.builder_reset(&chunk_buf)
				line_count = 0
				sess.pending_chunk = ""
			} else {
				fmt.println("(press Ctrl+D or type :quit to exit)")
			}
			continue

		case .Eof:
			if strings.builder_len(chunk_buf) > 0 {
				sess.pending_chunk = ""
				_ = eval_chunk(&sess, strings.to_string(chunk_buf))
			}
			return 0

		case .Line:
			if len(strings.trim_space(line)) > 0 {
				if editor_add_history(&ed, line) {
					_ = editor_save_history(&ed)
				}
			}
			if line_count > 0 {
				strings.write_byte(&chunk_buf, '\n')
			}
			strings.write_string(&chunk_buf, line)
			line_count += 1

			cur_chunk := strings.to_string(chunk_buf)
			if needs_more_input(cur_chunk, line, line_count) {
				continue
			}

			sess.pending_chunk = ""
			quit := eval_chunk(&sess, cur_chunk)
			strings.builder_reset(&chunk_buf)
			line_count = 0
			if quit {
				return 0
			}
		}
	}
}

// Scripted in-memory REPL driver used for deterministic leak-tracked testing.
run_scripted_repl :: proc(script_input: string, out_alloc: mem.Allocator) -> string {
	sess: ReplSession
	init_session(&sess, true)
	defer destroy_session(&sess)

	ed: LineEditor
	init_line_editor(&ed, "")
	defer destroy_line_editor(&ed)
	ed.complete_fn = repl_editor_complete_bridge
	ed.complete_ctx = &sess
	sess.editor = &ed

	chunk_buf := strings.builder_make()
	defer strings.builder_destroy(&chunk_buf)
	line_count := 0

	lines := strings.split_lines(script_input, context.temp_allocator)
	for line in lines {
		if len(strings.trim_space(line)) > 0 {
			editor_add_history(&ed, line)
		}
		if line_count > 0 {
			strings.write_byte(&chunk_buf, '\n')
		}
		strings.write_string(&chunk_buf, line)
		line_count += 1

		cur_chunk := strings.to_string(chunk_buf)
		if needs_more_input(cur_chunk, line, line_count) {
			continue
		}
		quit := eval_chunk(&sess, cur_chunk)
		strings.builder_reset(&chunk_buf)
		line_count = 0
		if quit {
			break
		}
	}
	if strings.builder_len(chunk_buf) > 0 {
		_ = eval_chunk(&sess, strings.to_string(chunk_buf))
	}
	return strings.clone(strings.to_string(sess.out_builder), out_alloc)
}

// Standalone CLI driver for `stock docs <query>` reusing the REPL documentation engine.
run_cli_docs_query :: proc(raw_query: string, force_no_color: bool = false) -> int {
	arena := utils.make_arena()
	alloc := virtual.arena_allocator(arena)
	defer {
		ast.free_node_positions()
		utils.destroy_arena(arena)
	}

	use_color := !force_no_color && term_colors_enabled()
	out, ok := format_repl_doc_query(ReplStateSnapshot{}, raw_query, use_color, alloc)
	if !ok {
		fmt.eprintfln("Error: %s", out)
		return 1
	}
	fmt.println(out)
	return 0
}
