package compile

import "core:mem"
import "core:os"
import "core:strings"

import tok "../tokens"
import "../utils"

// ============================================================================
// Project Manifest (`stock.toml`) & Standard Search-Path Convention
//
// Foundation-layer module (0 intra-package calls into higher `compile/` layers).
//
// Supported `stock.toml` schema:
//
//   [package]
//   name      = "my_app"
//   version   = "0.1.0"
//   entry     = "src/main.st"
//   src       = "src"
//   lib_paths = ["../shared-libs", "vendor"]
//
//   [dependencies]
//   geom    = "../geom-repo"
//   netutil = { path = "../dist/netutil.star" }
// ============================================================================

STOCK_MANIFEST_FILENAME :: "stock.toml"

ProjectManifest :: struct {
	manifest_path: string,
	root_dir:      string,
	name:          string,
	version:       string,
	entry:         string,
	src_dir:       string,
	lib_paths:     [dynamic]string,
	dependencies:  map[string]string,
}

manifest_skip_ws_and_comments :: proc(s: string, pos: ^int, skip_newlines: bool) {
	for pos^ < len(s) {
		c := s[pos^]
		if c == ' ' || c == '\t' || c == '\r' || (skip_newlines && c == '\n') {
			pos^ += 1
			continue
		}
		if c == '#' {
			for pos^ < len(s) && s[pos^] != '\n' {
				pos^ += 1
			}
			continue
		}
		break
	}
}

manifest_parse_string :: proc(s: string, pos: ^int, arena: mem.Allocator) -> (string, bool) {
	if pos^ >= len(s) {
		return "", false
	}
	quote := s[pos^]
	if quote != '"' && quote != '\'' {
		return "", false
	}
	pos^ += 1
	if quote == '\'' {
		start := pos^
		for pos^ < len(s) && s[pos^] != '\'' && s[pos^] != '\n' {
			pos^ += 1
		}
		if pos^ >= len(s) || s[pos^] != '\'' {
			return "", false
		}
		val := strings.clone(s[start:pos^], arena)
		pos^ += 1
		return val, true
	}

	b := strings.builder_make(arena)
	for pos^ < len(s) {
		c := s[pos^]
		if c == '"' {
			pos^ += 1
			return strings.to_string(b), true
		}
		if c == '\n' {
			return "", false
		}
		if c == '\\' && pos^ + 1 < len(s) {
			pos^ += 1
			esc := s[pos^]
			switch esc {
			case 'n':  strings.write_byte(&b, '\n')
			case 'r':  strings.write_byte(&b, '\r')
			case 't':  strings.write_byte(&b, '\t')
			case '\\': strings.write_byte(&b, '\\')
			case '"':  strings.write_byte(&b, '"')
			case:      strings.write_byte(&b, esc)
			}
			pos^ += 1
			continue
		}
		strings.write_byte(&b, c)
		pos^ += 1
	}
	return "", false
}

manifest_parse_key :: proc(s: string, pos: ^int, arena: mem.Allocator) -> (string, bool) {
	manifest_skip_ws_and_comments(s, pos, false)
	if pos^ >= len(s) {
		return "", false
	}
	if s[pos^] == '"' || s[pos^] == '\'' {
		return manifest_parse_string(s, pos, arena)
	}
	start := pos^
	for pos^ < len(s) {
		c := s[pos^]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.' {
			pos^ += 1
		} else {
			break
		}
	}
	if pos^ == start {
		return "", false
	}
	return strings.clone(s[start:pos^], arena), true
}

manifest_parse_string_array :: proc(s: string, pos: ^int, out: ^[dynamic]string, root_dir: string, arena: mem.Allocator) -> bool {
	if pos^ >= len(s) || s[pos^] != '[' {
		return false
	}
	pos^ += 1
	for pos^ < len(s) {
		manifest_skip_ws_and_comments(s, pos, true)
		if pos^ < len(s) && s[pos^] == ']' {
			pos^ += 1
			return true
		}
		elem, ok := manifest_parse_string(s, pos, arena)
		if !ok {
			return false
		}
		trimmed := strings.trim_space(elem)
		if trimmed != "" {
			resolved := trimmed if utils.is_abs_path(trimmed) else utils.path_join(root_dir, trimmed, arena)
			append(out, resolved)
		}
		manifest_skip_ws_and_comments(s, pos, true)
		if pos^ < len(s) && s[pos^] == ',' {
			pos^ += 1
			continue
		}
		if pos^ < len(s) && s[pos^] == ']' {
			pos^ += 1
			return true
		}
		return false
	}
	return false
}

manifest_parse_inline_dep_table :: proc(s: string, pos: ^int, arena: mem.Allocator) -> (dep_path: string, ok: bool) {
	if pos^ >= len(s) || s[pos^] != '{' {
		return "", false
	}
	pos^ += 1
	found_path := ""
	for pos^ < len(s) {
		manifest_skip_ws_and_comments(s, pos, true)
		if pos^ < len(s) && s[pos^] == '}' {
			pos^ += 1
			return found_path, found_path != ""
		}
		k, kok := manifest_parse_key(s, pos, arena)
		if !kok {
			return "", false
		}
		manifest_skip_ws_and_comments(s, pos, false)
		if pos^ >= len(s) || s[pos^] != '=' {
			return "", false
		}
		pos^ += 1
		manifest_skip_ws_and_comments(s, pos, false)
		if pos^ < len(s) && (s[pos^] == '"' || s[pos^] == '\'') {
			val, vok := manifest_parse_string(s, pos, arena)
			if !vok do return "", false
			if k == "path" {
				found_path = strings.trim_space(val)
			}
		} else {
			for pos^ < len(s) && s[pos^] != ',' && s[pos^] != '}' && s[pos^] != '\n' {
				pos^ += 1
			}
		}
		manifest_skip_ws_and_comments(s, pos, true)
		if pos^ < len(s) && s[pos^] == ',' {
			pos^ += 1
			continue
		}
	}
	return "", false
}

parse_project_manifest :: proc(manifest_path: string, src: string, arena: mem.Allocator) -> (^ProjectManifest, bool) {
	clean_mpath := utils.path_clean(manifest_path, arena)
	root_dir := utils.path_dir(clean_mpath, arena)

	m := new(ProjectManifest, arena)
	m^ = ProjectManifest {
		manifest_path = clean_mpath,
		root_dir      = root_dir,
		lib_paths     = make([dynamic]string, 0, arena),
		dependencies  = make(map[string]string, allocator = arena),
	}

	section := ""
	pos := 0
	if len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		pos = 3
	}

	for pos < len(src) {
		manifest_skip_ws_and_comments(src, &pos, true)
		if pos >= len(src) {
			break
		}

		// Section header: `[package]`, `[dependencies]`, etc.
		if src[pos] == '[' {
			pos += 1
			sec_start := pos
			for pos < len(src) && src[pos] != ']' && src[pos] != '\n' {
				pos += 1
			}
			if pos < len(src) && src[pos] == ']' {
				section = strings.trim_space(src[sec_start:pos])
				pos += 1
			}
			for pos < len(src) && src[pos] != '\n' {
				pos += 1
			}
			continue
		}

		key, kok := manifest_parse_key(src, &pos, arena)
		if !kok {
			for pos < len(src) && src[pos] != '\n' {
				pos += 1
			}
			continue
		}
		manifest_skip_ws_and_comments(src, &pos, false)
		if pos >= len(src) || src[pos] != '=' {
			for pos < len(src) && src[pos] != '\n' {
				pos += 1
			}
			continue
		}
		pos += 1 // skip '='
		manifest_skip_ws_and_comments(src, &pos, false)

		switch section {
		case "", "package", "project", "paths":
			if key == "lib_paths" || key == "libs" {
				_ = manifest_parse_string_array(src, &pos, &m.lib_paths, root_dir, arena)
			} else if pos < len(src) && (src[pos] == '"' || src[pos] == '\'') {
				if val, vok := manifest_parse_string(src, &pos, arena); vok {
					trimmed := strings.trim_space(val)
					switch key {
					case "name":
						m.name = trimmed
					case "version":
						m.version = trimmed
					case "entry", "main":
						if trimmed != "" {
							m.entry = trimmed if utils.is_abs_path(trimmed) else utils.path_join(root_dir, trimmed, arena)
						}
					case "src", "src_dir":
						if trimmed != "" {
							m.src_dir = trimmed if utils.is_abs_path(trimmed) else utils.path_join(root_dir, trimmed, arena)
						}
					}
				}
			}

		case "dependencies", "deps":
			dep_raw := ""
			if pos < len(src) && (src[pos] == '"' || src[pos] == '\'') {
				if val, vok := manifest_parse_string(src, &pos, arena); vok {
					dep_raw = strings.trim_space(val)
				}
			} else if pos < len(src) && src[pos] == '{' {
				if val, vok := manifest_parse_inline_dep_table(src, &pos, arena); vok {
					dep_raw = val
				}
			}
			if dep_raw != "" {
				resolved := dep_raw if utils.is_abs_path(dep_raw) else utils.path_join(root_dir, dep_raw, arena)
				m.dependencies[key] = resolved
			}
		}

		for pos < len(src) && src[pos] != '\n' {
			if src[pos] == '#' {
				for pos < len(src) && src[pos] != '\n' {
					pos += 1
				}
				break
			}
			pos += 1
		}
	}

	return m, true
}

discover_manifest_for_dir :: proc(start_dir: string, arena: mem.Allocator) -> (^ProjectManifest, bool) {
	base := start_dir
	if base == "" || base == "." || strings.has_prefix(base, "<") {
		ws := tok.get_workspace_root_override()
		if ws != "" {
			base = ws
		} else if cwd, err := os.get_working_directory(arena); err == nil && cwd != "" {
			base = cwd
		} else {
			base = "."
		}
	}
	cur := tok.normalize_overlay_path(base, arena)
	if cur != "" && !os.is_dir(cur) {
		cur = utils.path_dir(cur, arena)
	}

	for step := 0; step < 32 && cur != ""; step += 1 {
		cand := utils.path_join(cur, STOCK_MANIFEST_FILENAME, arena)
		if src, ok := tok.read_source_file(cand, arena); ok {
			return parse_project_manifest(cand, src, arena)
		}
		parent := utils.path_dir(cur, arena)
		if parent == "" || parent == cur {
			break
		}
		cur = parent
	}
	return nil, false
}

// Resolves a dependency directory that may itself contain a `stock.toml` with `src = "..."`
// (for example `geom = "../geom-repo"` where `../geom-repo/src/` holds the `.st` sources).
resolve_manifest_dependency_root :: proc(dep_target: string, arena: mem.Allocator) -> string {
	cleaned := utils.path_clean(dep_target, arena)
	if os.is_dir(cleaned) {
		sub_toml := utils.path_join(cleaned, STOCK_MANIFEST_FILENAME, arena)
		if src, ok := tok.read_source_file(sub_toml, arena); ok {
			if sub_m, mok := parse_project_manifest(sub_toml, src, arena); mok {
				if sub_m.src_dir != "" && os.is_dir(sub_m.src_dir) {
					return sub_m.src_dir
				}
				if sub_m.entry != "" && tok.source_file_exists(sub_m.entry) {
					return sub_m.entry
				}
			}
		}
		src_fallback := utils.path_join(cleaned, "src", arena)
		if !manifest_dir_has_st(cleaned, arena) && os.is_dir(src_fallback) && manifest_dir_has_st(src_fallback, arena) {
			return src_fallback
		}
	}
	return cleaned
}

manifest_dir_has_st :: proc(dir_path: string, arena: mem.Allocator) -> bool {
	fd, open_err := os.open(dir_path)
	if open_err != nil {
		return false
	}
	defer os.close(fd)
	entries, read_err := os.read_dir(fd, -1, arena)
	if read_err != nil {
		return false
	}
	for entry in entries {
		if strings.has_suffix(entry.name, ".st") {
			return true
		}
	}
	return false
}

// When running/emitting/bundling a project directory that contains `stock.toml`, redirects
// to `[package] entry` (or `src`) automatically.
resolve_manifest_entry_target :: proc(input_path: string, arena: mem.Allocator) -> string {
	cleaned := utils.path_clean(input_path, arena)
	if !os.is_dir(cleaned) {
		return input_path
	}
	cand_toml := utils.path_join(cleaned, STOCK_MANIFEST_FILENAME, arena)
	if src, ok := tok.read_source_file(cand_toml, arena); ok {
		if m, mok := parse_project_manifest(cand_toml, src, arena); mok {
			if m.entry != "" && tok.source_file_exists(m.entry) {
				return m.entry
			}
			if m.src_dir != "" && os.is_dir(m.src_dir) {
				return m.src_dir
			}
		}
	}
	if !manifest_dir_has_st(cleaned, arena) {
		src_main := utils.path_join(cleaned, "src/main.st", arena)
		if tok.source_file_exists(src_main) {
			return src_main
		}
		src_dir := utils.path_join(cleaned, "src", arena)
		if os.is_dir(src_dir) && manifest_dir_has_st(src_dir, arena) {
			return src_dir
		}
	}
	return input_path
}

// Standard user library directories (`$STOCK_HOME/lib` and `~/.stock/lib`).
append_standard_user_lib_paths :: proc(out: ^[dynamic]string, arena: mem.Allocator) {
	if shome, has_shome := os.lookup_env("STOCK_HOME", arena); has_shome && len(strings.trim_space(shome)) > 0 {
		slib := utils.path_join(strings.trim_space(shome), "lib", arena)
		if os.is_dir(slib) {
			append(out, slib)
		}
	}
	if home, herr := os.user_home_dir(arena); herr == nil && len(home) > 0 {
		ulib := utils.path_join(home, ".stock/lib", arena)
		if os.is_dir(ulib) {
			append(out, ulib)
		}
	}
}
