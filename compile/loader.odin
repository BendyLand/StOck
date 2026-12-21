package compile

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"

import "../ast"
import "../heap"
import inst "../instructions"
import "../parser"
import tok "../tokens"
import "../utils"

LoadedFile :: struct {
	prog:                    ^ast.StProgram,
	imports:                 FileImports,
	stub_source:             string,
	resolved_import_targets: map[string]string,
}

LoadedStarLib :: struct {
	filepath:   string,
	lib_uid:    int,
	bytecode:   ^[dynamic]^inst.Instruction,
	methods:    map[string]int,
	consts:     []heap.ConstEntry,
	meta:       inst.StarArchiveMeta,
	pkg_id_map: map[string]string, // orig_pkg_id ("" or "pkg$0$...") -> new PackageUnit.id
	root_types: map[string]bool,   // declared class/trait/enum/object/type names in archive root pkg
}

PackageUnit :: struct {
	id:                  string, // "" for root package, "pkg$0$graph" for imported packages
	declared_pkg:        string, // declared `package <name>` (or directory basename fallback)
	canon_key:           string,
	dir_path:            string,
	is_root:             bool,
	is_precompiled_star: bool,
	is_precompiled_sub:  bool,
	star_lib:            ^LoadedStarLib,
	star_sub_units:      map[string]^PackageUnit,
	files:               [dynamic]LoadedFile,
}

LoadedStarGroup :: struct {
	primary_unit: ^PackageUnit,
	by_pkg_name:  map[string]^PackageUnit,
}

PackageLoader :: struct {
	arena:        mem.Allocator,
	by_key:       map[string]^PackageUnit,
	star_groups:  map[string]^LoadedStarGroup,
	visit_state:  map[string]int, // 0 = unvisited, 1 = visiting, 2 = visited
	topo_order:   [dynamic]^PackageUnit,
	pkg_counter:  int,
	star_counter: int,
}

@(thread_local) configured_lib_paths: []string

set_extra_lib_paths :: proc(paths: []string) {
	configured_lib_paths = paths
}

clear_extra_lib_paths :: proc() {
	configured_lib_paths = nil
}

get_effective_lib_paths :: proc(arena: mem.Allocator, importer_dir: string = "") -> []string {
	out := make([dynamic]string, 0, len(configured_lib_paths) + 8, arena)
	for p in configured_lib_paths {
		if p != "" {
			append(&out, p)
		}
	}
	if m, has_m := discover_manifest_for_dir(importer_dir, arena); has_m {
		for lp in m.lib_paths {
			if lp != "" && !slice.contains(out[:], lp) {
				append(&out, lp)
			}
		}
	}
	if ws := tok.get_workspace_root_override(); ws != "" && ws != importer_dir {
		if wm, has_wm := discover_manifest_for_dir(ws, arena); has_wm {
			for lp in wm.lib_paths {
				if lp != "" && !slice.contains(out[:], lp) {
					append(&out, lp)
				}
			}
		}
	}
	env_val, has_env := os.lookup_env("STOCK_LIB_PATH", arena)
	if has_env && len(env_val) > 0 {
		sep: byte = ';' if ODIN_OS == .Windows else ':'
		start := 0
		for i := 0; i <= len(env_val); i += 1 {
			if i == len(env_val) || env_val[i] == sep {
				part := strings.trim_space(env_val[start:i])
				if len(part) > 0 {
					append(&out, part)
				}
				start = i + 1
			}
		}
	}
	append_standard_user_lib_paths(&out, arena)
	return out[:]
}

// ============================================================================
// Pure Arena-Allocated Path Helpers (Delegated to `utils`)
// ============================================================================

path_clean :: utils.path_clean
path_dir :: utils.path_dir
path_base :: utils.path_base
path_join :: utils.path_join
has_windows_drive :: utils.has_windows_drive

dir_has_st_files :: proc(dir_path: string, arena: mem.Allocator) -> bool {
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

list_st_files_in_dir :: proc(dir_path: string, arena: mem.Allocator) -> []string {
	fd, open_err := os.open(dir_path)
	if open_err != nil {
		loader_error("", 0, 0, "Failed to open package directory '%s': %v", dir_path, open_err)
		return nil
	}
	defer os.close(fd)

	entries, read_err := os.read_dir(fd, -1, arena)
	if read_err != nil {
		loader_error("", 0, 0, "Failed to read package directory '%s': %v", dir_path, read_err)
		return nil
	}

	files := make([dynamic]string, 0, arena)
	for entry in entries {
		if strings.has_suffix(entry.name, ".st") {
			full := path_join(dir_path, entry.name, arena)
			if !os.is_dir(full) {
				append(&files, full)
			}
		}
	}
	slice.sort(files[:])
	return files[:]
}

// ============================================================================
// Package Graph Resolution
// ============================================================================

load_package_graph_from_entry :: proc(entry_path: string, arena: mem.Allocator) -> []^PackageUnit {
	loader := PackageLoader {
		arena       = arena,
		by_key      = make(map[string]^PackageUnit, allocator = arena),
		visit_state = make(map[string]int, allocator = arena),
		topo_order  = make([dynamic]^PackageUnit, 0, arena),
	}

	resolved_entry := resolve_manifest_entry_target(entry_path, arena)
	cleaned := path_clean(resolved_entry, arena)
	root_unit := new(PackageUnit, arena)
	root_unit.id = ""
	root_unit.canon_key = fmt.aprintf("__root__:%s", cleaned, allocator = arena)
	root_unit.is_root = true
	root_unit.files = make([dynamic]LoadedFile, 0, arena)

	if os.is_dir(cleaned) {
		root_unit.dir_path = cleaned
		all_st_files := list_st_files_in_dir(cleaned, arena)
		if len(all_st_files) == 0 {
			loader_error("", 0, 0, "No .st source files found in directory '%s'", cleaned)
			return nil
		}
		non_test_files := make([dynamic]string, 0, len(all_st_files), arena)
		for fp in all_st_files {
			if !is_test_source_filename(fp) {
				append(&non_test_files, fp)
			}
		}
		st_files := non_test_files[:] if len(non_test_files) > 0 else all_st_files
		pkg_name := ""
		for fp in st_files {
			prog := parser.parse_file(fp, arena)
			if prog.PackageName != "" {
				if pkg_name == "" {
					pkg_name = prog.PackageName
				} else if pkg_name != prog.PackageName {
					loader_error(
						fp, 0, 0,
						"Conflicting package declaration '%s' (expected '%s' in directory '%s')",
						prog.PackageName, pkg_name, cleaned,
					)
				}
			}
			append(&root_unit.files, LoadedFile{
				prog    = prog,
				imports = make_file_imports(arena),
			})
		}
		root_unit.declared_pkg = pkg_name if pkg_name != "" else path_base(cleaned, arena)
	} else {
		root_unit.dir_path = path_dir(cleaned, arena)
		prog := parser.parse_file(cleaned, arena)
		root_unit.declared_pkg = prog.PackageName if prog.PackageName != "" else "main"
		append(&root_unit.files, LoadedFile{
			prog    = prog,
			imports = make_file_imports(arena),
		})

		entry_is_test := is_test_source_filename(cleaned)
		if entry_is_test && prog.PackageName != "" && prog.PackageName != "main" {
			seen_sibs := make(map[string]bool, allocator = arena)
			seen_sibs[cleaned] = true
			for sib_fp in find_sibling_package_files(root_unit.dir_path, prog.PackageName, cleaned, arena, true) {
				sc := path_clean(sib_fp, arena)
				if !seen_sibs[sc] {
					seen_sibs[sc] = true
					sib_prog := parser.parse_file(sib_fp, arena)
					append(&root_unit.files, LoadedFile{
						prog    = sib_prog,
						imports = make_file_imports(arena),
					})
				}
			}
			// If this test file lives inside a `tests/` or `test/` directory tree (or under `stock.toml`)
			// and declares `package <pkg>`, also pull in non-test sibling files declaring `package <pkg>`
			// from the enclosing project/package root (or `<root>/<pkg>` / `<root>/src/<pkg>`).
			if proj_root, has_root := find_enclosing_test_project_root(root_unit.dir_path, arena); has_root {
				cand_dirs := [3]string{
					proj_root,
					path_join(proj_root, prog.PackageName, arena),
					path_join(path_join(proj_root, "src", arena), prog.PackageName, arena),
				}
				for cdir in cand_dirs {
					if !os.is_dir(cdir) do continue
					for sib_fp in find_sibling_package_files(cdir, prog.PackageName, cleaned, arena, true) {
						sc := path_clean(sib_fp, arena)
						if !seen_sibs[sc] {
							seen_sibs[sc] = true
							sib_prog := parser.parse_file(sib_fp, arena)
							append(&root_unit.files, LoadedFile{
								prog    = sib_prog,
								imports = make_file_imports(arena),
							})
						}
					}
				}
			}
		} else if entry_is_test {
			// When a `*_test.st` / `test_*.st` file has no explicit `package` header,
			// automatically include non-test sibling `.st` files if it sits inside a `stock.toml`
			// package directory (or `tests/` under a `stock.toml` package directory).
			pkg_dir := root_unit.dir_path
			if proj_root, has_root := find_enclosing_test_project_root(pkg_dir, arena); has_root && !os.exists(path_join(pkg_dir, "stock.toml", arena)) {
				pkg_dir = proj_root
			}
			if os.exists(path_join(pkg_dir, "stock.toml", arena)) {
				for sib_fp in find_non_test_st_files_in_dir(pkg_dir, cleaned, arena) {
					sib_prog := parser.parse_file(sib_fp, arena)
					if sib_prog.PackageName == "" || sib_prog.PackageName == "main" {
						append(&root_unit.files, LoadedFile{
							prog    = sib_prog,
							imports = make_file_imports(arena),
						})
					}
				}
			}
		}
	}

	loader.by_key[root_unit.canon_key] = root_unit
	resolve_package_imports(&loader, root_unit)
	return loader.topo_order[:]
}

// Loads the package containing `entry_file` for LSP analysis, automatically pulling in
// same-directory sibling `.st` files that declare the same non-`main` `package <name>`.
load_package_graph_for_lsp :: proc(entry_file: string, arena: mem.Allocator) -> []^PackageUnit {
	loader := PackageLoader {
		arena       = arena,
		by_key      = make(map[string]^PackageUnit, allocator = arena),
		visit_state = make(map[string]int, allocator = arena),
		topo_order  = make([dynamic]^PackageUnit, 0, arena),
	}

	cleaned := path_clean(entry_file, arena)
	root_unit := new(PackageUnit, arena)
	root_unit.id = ""
	root_unit.canon_key = fmt.aprintf("__root__:%s", cleaned, allocator = arena)
	root_unit.is_root = true
	root_unit.files = make([dynamic]LoadedFile, 0, arena)

	if os.is_dir(cleaned) {
		return load_package_graph_from_entry(cleaned, arena)
	}

	root_unit.dir_path = path_dir(cleaned, arena)
	prog := parser.parse_file(cleaned, arena)
	root_unit.declared_pkg = prog.PackageName if prog.PackageName != "" else "main"
	append(&root_unit.files, LoadedFile{
		prog    = prog,
		imports = make_file_imports(arena),
	})

	if prog.PackageName != "" && prog.PackageName != "main" {
		sibs := find_sibling_package_files(root_unit.dir_path, prog.PackageName, cleaned, arena)
		for sib_fp in sibs {
			sib_prog := parser.parse_file(sib_fp, arena)
			append(&root_unit.files, LoadedFile{
				prog    = sib_prog,
				imports = make_file_imports(arena),
			})
		}
	}

	loader.by_key[root_unit.canon_key] = root_unit
	resolve_package_imports(&loader, root_unit)
	return loader.topo_order[:]
}

load_package_graph_from_ast :: proc(prog: ^ast.StProgram, arena: mem.Allocator) -> []^PackageUnit {
	loader := PackageLoader {
		arena       = arena,
		by_key      = make(map[string]^PackageUnit, allocator = arena),
		visit_state = make(map[string]int, allocator = arena),
		topo_order  = make([dynamic]^PackageUnit, 0, arena),
	}

	fp := prog.Filepath if prog.Filepath != "" else "<input>"
	root_unit := new(PackageUnit, arena)
	root_unit.id = ""
	root_unit.canon_key = fmt.aprintf("__root__:%s", fp, allocator = arena)
	root_unit.dir_path = "." if fp == "<input>" else path_dir(fp, arena)
	root_unit.declared_pkg = prog.PackageName if prog.PackageName != "" else "main"
	root_unit.is_root = true
	root_unit.files = make([dynamic]LoadedFile, 0, arena)

	append(&root_unit.files, LoadedFile{
		prog    = prog,
		imports = make_file_imports(arena),
	})

	loader.by_key[root_unit.canon_key] = root_unit
	resolve_package_imports(&loader, root_unit)
	return loader.topo_order[:]
}

ImportResolutionKind :: enum {
	Directory,
	SingleFile,
	SiblingPackage,
	StarArchive,
}

star_archive_exports_pkg :: proc(star_path: string, target_pkg: string, arena: mem.Allocator) -> bool {
	_, methods, _, meta, _, ok := inst.try_read_star_file_with_meta(star_path, arena)
	if !ok {
		return false
	}
	delete(methods)
	if !meta.has_meta || len(meta.packages) == 0 {
		return false
	}
	for sp, idx in meta.packages {
		if (sp.is_exported || idx == 0) && sp.declared_pkg == target_pkg {
			return true
		}
	}
	return false
}

pick_star_group_unit :: proc(grp: ^LoadedStarGroup, raw_imp_path: string, arena: mem.Allocator) -> ^PackageUnit {
	clean_imp := strings.trim_right(raw_imp_path, "/")
	if u, ok := grp.by_pkg_name[clean_imp]; ok {
		return u
	}
	base := path_base(clean_imp, arena)
	if strings.has_suffix(base, ".star") {
		base = base[:len(base) - 5]
	}
	if u, ok := grp.by_pkg_name[base]; ok {
		return u
	}
	return grp.primary_unit
}

peek_file_package_name :: proc(filepath: string, arena: mem.Allocator) -> string {
	src, ok := tok.read_source_file(filepath, arena)
	if !ok {
		return ""
	}
	i := 0
	if len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		i = 3
	}
	if i + 1 < len(src) && src[i] == '#' && src[i + 1] == '!' {
		i += 2
		for i < len(src) && src[i] != '\n' && src[i] != '\r' {
			i += 1
		}
	}
	for i < len(src) {
		ch := src[i]
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
			i += 1
			continue
		}
		if ch == '/' && i + 1 < len(src) && src[i + 1] == '/' {
			for i < len(src) && src[i] != '\n' {
				i += 1
			}
			continue
		}
		if ch == '/' && i + 1 < len(src) && src[i + 1] == '*' {
			i += 2
			depth := 1
			for i < len(src) && depth > 0 {
				if src[i] == '/' && i + 1 < len(src) && src[i + 1] == '*' {
					i += 2
					depth += 1
				} else if src[i] == '*' && i + 1 < len(src) && src[i + 1] == '/' {
					i += 2
					depth -= 1
				} else {
					i += 1
				}
			}
			continue
		}
		break
	}
	if !strings.has_prefix(src[i:], "package") {
		return ""
	}
	i += 7
	if i >= len(src) || (src[i] != ' ' && src[i] != '\t') {
		return ""
	}
	for i < len(src) && (src[i] == ' ' || src[i] == '\t') {
		i += 1
	}
	start := i
	for i < len(src) {
		c := src[i]
		is_valid := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '.'
		if !is_valid do break
		i += 1
	}
	if i == start {
		return ""
	}
	pkg := src[start:i]
	if strings.contains_rune(pkg, '.') {
		pkg, _ = strings.replace_all(pkg, ".", "/", arena)
	}
	return pkg
}

@(private = "file")
find_enclosing_test_project_root :: proc(dir_path: string, arena: mem.Allocator) -> (string, bool) {
	cur := path_clean(dir_path, arena)
	tests_parent := ""
	for step := 0; step < 32 && len(cur) > 0; step += 1 {
		base := path_base(cur, arena)
		if base == "tests" || base == "test" {
			tests_parent = path_dir(cur, arena)
		}
		parent := path_dir(cur, arena)
		if parent == cur || parent == "" {
			break
		}
		cur = parent
	}
	if m, has_m := discover_manifest_for_dir(dir_path, arena); has_m && len(m.root_dir) > 0 {
		return m.root_dir, true
	}
	if len(tests_parent) > 0 {
		return tests_parent, true
	}
	return "", false
}

@(private = "file")
is_test_source_filename :: proc(filepath_or_name: string) -> bool {
	name := filepath_or_name
	if sl := strings.last_index_byte(name, '/'); sl >= 0 {
		name = name[sl + 1:]
	}
	if bsl := strings.last_index_byte(name, '\\'); bsl >= 0 {
		name = name[bsl + 1:]
	}
	return strings.has_suffix(name, "_test.st") ||
	       (strings.has_prefix(name, "test_") && strings.has_suffix(name, ".st"))
}

@(private = "file")
find_non_test_st_files_in_dir :: proc(search_dir: string, exclude_file: string, arena: mem.Allocator) -> []string {
	if !os.is_dir(search_dir) {
		return nil
	}
	candidates := list_st_files_in_dir(search_dir, arena)
	matched := make([dynamic]string, 0, arena)
	excl_clean := path_clean(exclude_file, arena)
	for fp in candidates {
		if path_clean(fp, arena) == excl_clean {
			continue
		}
		if is_test_source_filename(fp) {
			continue
		}
		append(&matched, fp)
	}
	return matched[:]
}

find_sibling_package_files :: proc(
	search_dir: string,
	target_pkg: string,
	exclude_file: string,
	arena: mem.Allocator,
	exclude_tests: bool = false,
) -> []string {
	if !os.is_dir(search_dir) {
		return nil
	}
	candidates := list_st_files_in_dir(search_dir, arena)
	matched := make([dynamic]string, 0, arena)
	excl_clean := path_clean(exclude_file, arena)
	for fp in candidates {
		if path_clean(fp, arena) == excl_clean {
			continue
		}
		if exclude_tests && is_test_source_filename(fp) {
			continue
		}
		if peek_file_package_name(fp, arena) == target_pkg {
			append(&matched, fp)
		}
	}
	return matched[:]
}

classify_manifest_target :: proc(target: string, arena: mem.Allocator) -> (string, ImportResolutionKind, bool) {
	resolved := resolve_manifest_dependency_root(target, arena)
	if strings.has_suffix(resolved, ".star") && !os.is_dir(resolved) && os.exists(resolved) {
		return resolved, .StarArchive, true
	}
	if os.is_dir(resolved) {
		return resolved, .Directory, true
	}
	if tok.source_file_exists(resolved) {
		return resolved, .SingleFile, true
	}
	st_cand := fmt.aprintf("%s.st", resolved, allocator = arena)
	if tok.source_file_exists(st_cand) {
		return st_cand, .SingleFile, true
	}
	star_cand := fmt.aprintf("%s.star", resolved, allocator = arena)
	if !os.is_dir(star_cand) && os.exists(star_cand) {
		return star_cand, .StarArchive, true
	}
	return "", .Directory, false
}

lookup_dep_in_manifest :: proc(m: ^ProjectManifest, raw: string, arena: mem.Allocator) -> (string, ImportResolutionKind, bool) {
	if m == nil || len(m.dependencies) == 0 {
		return "", .Directory, false
	}
	if direct, ok := m.dependencies[raw]; ok {
		return classify_manifest_target(direct, arena)
	}
	if slash := strings.index_byte(raw, '/'); slash > 0 {
		head := raw[:slash]
		sub := raw[slash + 1:]
		if base_dep, ok := m.dependencies[head]; ok {
			dep_root := resolve_manifest_dependency_root(base_dep, arena)
			if os.is_dir(dep_root) {
				sub_cand := path_join(dep_root, sub, arena)
				return classify_manifest_target(sub_cand, arena)
			}
		}
	}
	return "", .Directory, false
}

try_resolve_manifest_dependency :: proc(
	importer_dir: string,
	ws_base: string,
	raw: string,
	arena: mem.Allocator,
) -> (string, ImportResolutionKind, bool) {
	if m, has_m := discover_manifest_for_dir(importer_dir, arena); has_m {
		if target, kind, ok := lookup_dep_in_manifest(m, raw, arena); ok {
			return target, kind, true
		}
	}
	if ws_base != "" && path_clean(importer_dir, arena) != path_clean(ws_base, arena) {
		if wm, has_wm := discover_manifest_for_dir(ws_base, arena); has_wm {
			if target, kind, ok := lookup_dep_in_manifest(wm, raw, arena); ok {
				return target, kind, true
			}
		}
	}
	return "", .Directory, false
}

try_resolve_import_location :: proc(
	importer_file: string,
	importer_dir: string,
	raw_path: string,
	imp_line: int,
	arena: mem.Allocator,
) -> (canon_key: string, kind: ImportResolutionKind, matched_files: []string, ok: bool) {
	raw := strings.trim_right(raw_path, "/")
	if raw == "" {
		loader_error(importer_file, imp_line, 0, "Empty import path")
		return "", .Directory, nil, false
	}

	is_rel := strings.has_prefix(raw, "./") || strings.has_prefix(raw, "../")

	// Explicit `.star` file import (e.g. `import "./mylib.star"` or `import "libs/mylib.star"`)
	if strings.has_suffix(raw, ".star") {
		rel_star := path_join(importer_dir, raw, arena)
		if !os.is_dir(rel_star) && os.exists(rel_star) {
			return rel_star, .StarArchive, nil, true
		}
		if !is_rel {
			ws_root := tok.get_workspace_root_override()
			ws_base := ws_root if ws_root != "" else "."
			ws_star := path_join(ws_base, raw, arena)
			if !os.is_dir(ws_star) && os.exists(ws_star) {
				return ws_star, .StarArchive, nil, true
			}
			for lp in get_effective_lib_paths(arena, importer_dir) {
				if os.is_dir(lp) {
					cand := path_join(lp, raw, arena)
					if !os.is_dir(cand) && os.exists(cand) {
						return cand, .StarArchive, nil, true
					}
				} else if path_base(lp, arena) == raw && os.exists(lp) {
					return lp, .StarArchive, nil, true
				}
			}
		}
		return "", .StarArchive, nil, false
	}

	// 1. Relative to the importing file's directory
	rel_cand := path_join(importer_dir, raw, arena)
	if os.is_dir(rel_cand) {
		return rel_cand, .Directory, nil, true
	}
	rel_file := fmt.aprintf("%s.st", rel_cand, allocator = arena)
	if tok.source_file_exists(rel_file) {
		return rel_file, .SingleFile, nil, true
	}
	rel_star := fmt.aprintf("%s.star", rel_cand, allocator = arena)
	if !os.is_dir(rel_star) && os.exists(rel_star) {
		return rel_star, .StarArchive, nil, true
	}

	// 2. Relative to project/workspace root (unless explicitly `./` or `../`)
	empty_ws_dir := ""
	if !is_rel {
		ws_root := tok.get_workspace_root_override()
		ws_base := ws_root if ws_root != "" else "."
		ws_cand := path_join(ws_base, raw, arena)
		if os.is_dir(ws_cand) {
			if dir_has_st_files(ws_cand, arena) {
				return ws_cand, .Directory, nil, true
			}
			empty_ws_dir = ws_cand
		}
		ws_root_sibs := find_sibling_package_files(ws_base, raw, importer_file, arena, true)
		if len(ws_root_sibs) > 0 {
			key := fmt.aprintf("%s#pkg:%s", path_clean(ws_base, arena), raw, allocator = arena)
			return key, .SiblingPackage, ws_root_sibs, true
		}
		ws_file := fmt.aprintf("%s.st", ws_cand, allocator = arena)
		if tok.source_file_exists(ws_file) {
			return ws_file, .SingleFile, nil, true
		}
		ws_star := fmt.aprintf("%s.star", ws_cand, allocator = arena)
		if !os.is_dir(ws_star) && os.exists(ws_star) {
			return ws_star, .StarArchive, nil, true
		}

		// 3. Sibling `.st` files in `importer_dir` declaring `package <raw>`
		sibs := find_sibling_package_files(importer_dir, raw, importer_file, arena, true)
		if len(sibs) > 0 {
			key := fmt.aprintf("%s#pkg:%s", path_clean(importer_dir, arena), raw, allocator = arena)
			return key, .SiblingPackage, sibs, true
		}
		if path_base(importer_dir, arena) == raw {
			dir_sibs := find_non_test_st_files_in_dir(importer_dir, importer_file, arena)
			if len(dir_sibs) > 0 {
				key := fmt.aprintf("%s#dirpkg:%s", path_clean(importer_dir, arena), raw, allocator = arena)
				return key, .SiblingPackage, dir_sibs, true
			}
		}
		// 3a. When importing from inside a `tests/` or `test/` directory tree, check the enclosing project/package
		// directory so test suites can `import "sibling"` or `import "mypkg"` without `../` relative paths!
		if parent_dir, has_test_root := find_enclosing_test_project_root(importer_dir, arena); has_test_root {
			parent_cand := path_join(parent_dir, raw, arena)
			if os.is_dir(parent_cand) && dir_has_st_files(parent_cand, arena) {
				return parent_cand, .Directory, nil, true
			}
			parent_sibs := find_sibling_package_files(parent_dir, raw, importer_file, arena, true)
			if len(parent_sibs) > 0 {
				key := fmt.aprintf("%s#pkg:%s", path_clean(parent_dir, arena), raw, allocator = arena)
				return key, .SiblingPackage, parent_sibs, true
			}
			parent_file := fmt.aprintf("%s.st", parent_cand, allocator = arena)
			if tok.source_file_exists(parent_file) {
				return parent_file, .SingleFile, nil, true
			}
			parent_star := fmt.aprintf("%s.star", parent_cand, allocator = arena)
			if !os.is_dir(parent_star) && os.exists(parent_star) {
				return parent_star, .StarArchive, nil, true
			}
			if path_base(parent_dir, arena) == raw {
				parent_dir_sibs := find_non_test_st_files_in_dir(parent_dir, importer_file, arena)
				if len(parent_dir_sibs) > 0 {
					key := fmt.aprintf("%s#dirpkg:%s", path_clean(parent_dir, arena), raw, allocator = arena)
					return key, .SiblingPackage, parent_dir_sibs, true
				}
			}
		}

		// 3b. Project manifest (`stock.toml`) `[dependencies]` mappings
		if m_target, m_kind, m_ok := try_resolve_manifest_dependency(importer_dir, ws_base, raw, arena); m_ok {
			return m_target, m_kind, nil, true
		}

		// 4. Configured `-L` / `--lib` library directories & `.star` archives (plus `stock.toml` `lib_paths`, `STOCK_LIB_PATH`, `~/.stock/lib`)
		for lp in get_effective_lib_paths(arena, importer_dir) {
			if os.is_dir(lp) {
				lp_star := path_join(lp, fmt.aprintf("%s.star", raw, allocator = arena), arena)
				if !os.is_dir(lp_star) && os.exists(lp_star) {
					return lp_star, .StarArchive, nil, true
				}
				lp_dir := path_join(lp, raw, arena)
				if os.is_dir(lp_dir) {
					resolved_dir := resolve_manifest_dependency_root(lp_dir, arena)
					if os.is_dir(resolved_dir) {
						return resolved_dir, .Directory, nil, true
					}
					if tok.source_file_exists(resolved_dir) {
						return resolved_dir, .SingleFile, nil, true
					}
				}
				lp_sibs := find_sibling_package_files(lp, raw, importer_file, arena, true)
				if len(lp_sibs) > 0 {
					key := fmt.aprintf("%s#pkg:%s", path_clean(lp, arena), raw, allocator = arena)
					return key, .SiblingPackage, lp_sibs, true
				}
				lp_st := path_join(lp, fmt.aprintf("%s.st", raw, allocator = arena), arena)
				if tok.source_file_exists(lp_st) {
					return lp_st, .SingleFile, nil, true
				}
				if path_base(path_clean(lp, arena), arena) == raw {
					lp_dir_sibs := find_non_test_st_files_in_dir(lp, importer_file, arena)
					if len(lp_dir_sibs) > 0 {
						key := fmt.aprintf("%s#dirpkg:%s", path_clean(lp, arena), raw, allocator = arena)
						return key, .SiblingPackage, lp_dir_sibs, true
					}
				}
				// Fallback: check `.star` archives in `lp` whose declared `package` matches `raw`
				if fd, oerr := os.open(lp); oerr == nil {
					entries, rerr := os.read_dir(fd, -1, arena)
					os.close(fd)
					if rerr == nil {
						star_names := make([dynamic]string, 0, arena)
						for e in entries {
							if strings.has_suffix(e.name, ".star") {
								append(&star_names, e.name)
							}
						}
						slice.sort(star_names[:])
						for sname in star_names {
							cand := path_join(lp, sname, arena)
							if !os.is_dir(cand) {
								if star_archive_exports_pkg(cand, raw, arena) {
									return cand, .StarArchive, nil, true
								}
							}
						}
					}
				}
			} else if os.exists(lp) {
				base := path_base(lp, arena)
				stem := base[:len(base) - 5] if strings.has_suffix(base, ".star") else base
				if star_archive_exports_pkg(lp, raw, arena) || stem == raw {
					return lp, .StarArchive, nil, true
				}
			}
		}
	}

	if empty_ws_dir != "" {
		return empty_ws_dir, .Directory, nil, true
	}

	return "", .Directory, nil, false
}

resolve_import_location :: proc(
	importer_file: string,
	importer_dir: string,
	imp: ast.StImportDecl,
	arena: mem.Allocator,
) -> (canon_key: string, kind: ImportResolutionKind, matched_files: []string, ok: bool) {
	p_len := max(imp.PathSpan.end - imp.PathSpan.start, 1)
	if strings.trim_right(imp.Path, "/") == "" {
		loader_error_span(
			importer_file, imp.Line, imp.Col, imp.PathSpan.start, p_len,
			"help: provide a non-empty package path, e.g. import \"my_pkg\" or import std.test.*",
			"Empty import path",
		)
		return "", .Directory, nil, false
	}
	ck, k, mf, found := try_resolve_import_location(importer_file, importer_dir, imp.Path, imp.Line, arena)
	if !found {
		loader_error_span(
			importer_file, imp.Line, imp.Col, imp.PathSpan.start, p_len,
			"help: check the package directory/.star path, [dependencies] in stock.toml, or pass -L <lib_dir>",
			"Cannot find imported package '%s'", imp.Path,
		)
		return "", .Directory, nil, false
	}
	return ck, k, mf, true
}

load_or_get_imported_package :: proc(
	loader: ^PackageLoader,
	importer_file: string,
	importer_dir: string,
	imp: ast.StImportDecl,
) -> ^PackageUnit {
	arena := loader.arena
	canon_key, res_kind, sib_files, found := resolve_import_location(importer_file, importer_dir, imp, arena)
	if !found {
		return nil
	}
	// Deduplicate on an absolute key so `../core` (from one package) and `fixtures/core`
	// (from another) resolve to the same compiled/initialized package instance.
	dedupe_key := absolute_package_key(canon_key, arena)

	if res_kind == .StarArchive {
		if loader.star_groups == nil {
			loader.star_groups = make(map[string]^LoadedStarGroup, allocator = arena)
		}
		if existing_grp, has_grp := loader.star_groups[dedupe_key]; has_grp {
			return pick_star_group_unit(existing_grp, imp.Path, arena)
		}
	}

	imp_p_len := max(imp.PathSpan.end - imp.PathSpan.start, 1)
	if state, seen := loader.visit_state[dedupe_key]; seen && state == 1 {
		loader_error_span(
			importer_file, imp.Line, imp.Col, imp.PathSpan.start, imp_p_len,
			"help: move shared declarations into a third leaf package imported by both packages",
			"Import cycle detected involving package '%s'", canon_key,
		)
		return nil
	}
	if existing, ok := loader.by_key[dedupe_key]; ok {
		if loader.visit_state[dedupe_key] == 0 {
			resolve_package_imports(loader, existing)
		}
		return existing
	}

	unit := new(PackageUnit, arena)
	unit.canon_key = dedupe_key
	unit.is_root = false
	unit.files = make([dynamic]LoadedFile, 0, arena)

	switch res_kind {
	case .Directory:
		unit.dir_path = canon_key
		all_st_files := list_st_files_in_dir(canon_key, arena)
		if len(all_st_files) == 0 {
			loader_error_span(
				importer_file, imp.Line, imp.Col, imp.PathSpan.start, imp_p_len,
				"",
				"Imported directory '%s' contains no .st files", canon_key,
			)
			return nil
		}
		non_test_files := make([dynamic]string, 0, len(all_st_files), arena)
		for fp in all_st_files {
			if !is_test_source_filename(fp) {
				append(&non_test_files, fp)
			}
		}
		st_files := non_test_files[:] if len(non_test_files) > 0 else all_st_files
		pkg_name := ""
		for fp in st_files {
			prog := parser.parse_file(fp, arena)
			if prog.PackageName == "" {
				loader_error(fp, 1, 1, "Imported file in '%s' must declare 'package <name>'", canon_key)
			} else if pkg_name == "" {
				pkg_name = prog.PackageName
			} else if pkg_name != prog.PackageName {
				loader_error(
					fp, 1, 1,
					"Conflicting package declaration '%s' (expected '%s' in '%s')",
					prog.PackageName, pkg_name, canon_key,
				)
			}
			append(&unit.files, LoadedFile{
				prog    = prog,
				imports = make_file_imports(arena),
			})
		}
		unit.declared_pkg = pkg_name if pkg_name != "" else path_base(canon_key, arena)

	case .SingleFile:
		unit.dir_path = path_dir(canon_key, arena)
		prog := parser.parse_file(canon_key, arena)
		if prog.PackageName == "" {
			loader_error(canon_key, 1, 1, "Imported file must declare 'package <name>'")
		}
		unit.declared_pkg = prog.PackageName if prog.PackageName != "" else path_base(canon_key, arena)
		append(&unit.files, LoadedFile{
			prog    = prog,
			imports = make_file_imports(arena),
		})

	case .SiblingPackage:
		unit.dir_path = path_dir(sib_files[0], arena)
		pkg_name := ""
		for fp in sib_files {
			prog := parser.parse_file(fp, arena)
			if prog.PackageName != "" {
				pkg_name = prog.PackageName
			}
			append(&unit.files, LoadedFile{
				prog    = prog,
				imports = make_file_imports(arena),
			})
		}
		unit.declared_pkg = pkg_name if pkg_name != "" else path_base(unit.dir_path, arena)

	case .StarArchive:
		bc, raw_methods, consts, meta, rerr, rok := inst.try_read_star_file_with_meta(canon_key, arena)
		if !rok {
			loader_error_span(importer_file, imp.Line, imp.Col, imp.PathSpan.start, imp_p_len, "", "%s", rerr)
			return nil
		}
		arena_methods := make(map[string]int, len(raw_methods), arena)
		for mk, mv in raw_methods {
			arena_methods[mk] = mv
		}
		delete(raw_methods)

		if !meta.has_meta || len(meta.packages) == 0 {
			loader_error_span(
				importer_file, imp.Line, imp.Col, imp.PathSpan.start, imp_p_len,
				"help: recompile the library archive with 'stock --emit <pkg_dir> -o <lib.star>'",
				"Cannot import legacy .star archive '%s' without module interface metadata (recompile it with 'stock --emit')",
				canon_key,
			)
			return nil
		}

		sub_units := make(map[string]^PackageUnit, allocator = arena)
		pkg_id_map := make(map[string]string, allocator = arena)
		root_types := make(map[string]bool, allocator = arena)
		grp := new(LoadedStarGroup, arena)
		grp.by_pkg_name = make(map[string]^PackageUnit, allocator = arena)

		all_units := make([]^PackageUnit, len(meta.packages), arena)
		for pi in 0 ..< len(meta.packages) {
			spkg := meta.packages[pi]
			pu := new(PackageUnit, arena)
			decl_pkg := spkg.declared_pkg
			if decl_pkg == "" {
				base := path_base(canon_key, arena)
				decl_pkg = base[:len(base) - 5] if strings.has_suffix(base, ".star") else base
			}
			pidx := loader.pkg_counter
			loader.pkg_counter += 1
			pu.id = fmt.aprintf("pkg$%d$%s", pidx, decl_pkg, allocator = arena)
			pu.declared_pkg = decl_pkg
			pu.canon_key = fmt.aprintf("%s#star_pkg:%d:%s", dedupe_key, pi, spkg.orig_pkg_id, allocator = arena)
			pu.dir_path = path_dir(canon_key, arena)
			pu.is_root = false
			pu.is_precompiled_sub = true
			pu.star_sub_units = sub_units
			pu.files = make([dynamic]LoadedFile, 0, len(spkg.stub_files), arena)

			for sf, sfi in spkg.stub_files {
				vpath := fmt.aprintf("%s#%s_%d.st", canon_key, decl_pkg, sfi, allocator = arena)
				sprog := parser.parse_source(sf, vpath, arena)
				if spkg.orig_pkg_id == "" {
					for decl in sprog.Decls {
						#partial switch d in decl {
						case ast.StClassDecl:     root_types[d.Name] = true
						case ast.StTraitDecl:     root_types[d.Name] = true
						case ast.StObjectDecl:    root_types[d.Name] = true
						case ast.StEnumDecl:      root_types[d.Name] = true
						case ast.StTypeAliasDecl: root_types[d.Name] = true
						}
					}
				}
				append(&pu.files, LoadedFile{
					prog        = sprog,
					imports     = make_file_imports(arena),
					stub_source = sf,
				})
			}

			sub_units[spkg.orig_pkg_id] = pu
			pkg_id_map[spkg.orig_pkg_id] = pu.id
			loader.by_key[pu.canon_key] = pu
			all_units[pi] = pu

			if spkg.is_exported || pi == 0 {
				if _, exists := grp.by_pkg_name[decl_pkg]; !exists {
					grp.by_pkg_name[decl_pkg] = pu
				}
				if grp.primary_unit == nil {
					grp.primary_unit = pu
				}
			}
		}
		if grp.primary_unit == nil {
			grp.primary_unit = all_units[0]
		}

		// Resolve internal `__star_dep__` links in topological order
		for pu in all_units {
			if loader.visit_state[pu.canon_key] == 0 {
				resolve_package_imports(loader, pu)
			}
		}

		lib_uid := loader.star_counter
		loader.star_counter += 1
		slib := new(LoadedStarLib, arena)
		slib^ = LoadedStarLib {
			filepath   = canon_key,
			lib_uid    = lib_uid,
			bytecode   = bc,
			methods    = arena_methods,
			consts     = consts,
			meta       = meta,
			pkg_id_map = pkg_id_map,
			root_types = root_types,
		}

		carrier := loader.topo_order[len(loader.topo_order) - 1]
		carrier.is_precompiled_sub = false
		carrier.is_precompiled_star = true
		carrier.star_lib = slib

		loader.star_groups[dedupe_key] = grp
		return pick_star_group_unit(grp, imp.Path, arena)
	}

	idx := loader.pkg_counter
	loader.pkg_counter += 1
	unit.id = fmt.aprintf("pkg$%d$%s", idx, unit.declared_pkg, allocator = arena)
	loader.by_key[dedupe_key] = unit

	resolve_package_imports(loader, unit)
	return unit
}

unit_declares_enum_or_object :: proc(unit: ^PackageUnit, name: string) -> bool {
	for lf in unit.files {
		for decl in lf.prog.Decls {
			#partial switch d in decl {
			case ast.StEnumDecl:
				if d.Name == name do return true
			case ast.StObjectDecl:
				if d.Name == name do return true
			}
		}
	}
	return false
}

register_owner_member_import :: proc(fi: ^FileImports, owner_qkey: string, imp: ast.StImportDecl) {
	if imp.IsUsing && !slice.contains(fi.using_owners[:], owner_qkey) {
		append(&fi.using_owners, owner_qkey)
	}
	for sel in imp.Selectors {
		if sel.IsWildcard {
			if !slice.contains(fi.using_owners[:], owner_qkey) {
				append(&fi.using_owners, owner_qkey)
			}
		} else if sel.LocalName != "_" {
			fi.selective_members[sel.LocalName] = SelectiveMember {
				owner_qkey = owner_qkey,
				orig_name  = sel.OrigName,
			}
		}
	}
}

format_stdlib_export_list :: proc(ov: StdImportOverview, arena: mem.Allocator) -> string {
	b := strings.builder_make(arena)
	for it, idx in ov.items {
		if idx > 0 {
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, it.name)
	}
	return strings.to_string(b)
}

stdlib_symbol_owner_tag :: proc(sym: string, arena: mem.Allocator) -> (string, bool) {
	switch sym {
	case "StdIn", "StdOut", "StdErr", "Console":
		return fmt.aprintf("IO#%s", sym, allocator = arena), true
	case "View":
		return "Iterator#Module", true
	case "Option", "Result":
		return "", false
	}
	if _, ok_m := lookup_stdlib_module_doc(sym); ok_m {
		return fmt.aprintf("%s#Module", sym, allocator = arena), true
	}
	return "", false
}

resolve_package_imports :: proc(loader: ^PackageLoader, unit: ^PackageUnit) {
	arena := loader.arena
	loader.visit_state[unit.canon_key] = 1
	for &lf in unit.files {
		if lf.resolved_import_targets == nil {
			lf.resolved_import_targets = make(map[string]string, allocator = arena)
		}
		fp := lf.prog.Filepath if lf.prog.Filepath != "" else "<input>"
		// Package aliases introduced earlier in this file (`import core "../core"`), so later
		// selective imports can go through them: `import core.{Point}` / `import core.Registry.*`.
		alias_units := make(map[string]^PackageUnit, allocator = arena)
		for imp in lf.prog.Imports {
			// 0a. Synthetic bundled sub-package imports inside `.star` interface stubs
			if strings.has_prefix(imp.Path, "__star_owner__/") {
				rest := imp.Path[len("__star_owner__/"):]
				if hash := strings.last_index_byte(rest, '#'); hash > 0 && unit.star_sub_units != nil {
					orig_pid := rest[:hash]
					owner_name := rest[hash + 1:]
					if sub_u, ok := unit.star_sub_units[orig_pid]; ok {
						register_owner_member_import(&lf.imports, pkg_qual(sub_u.id, owner_name, arena), imp)
					}
				}
				continue
			}
			if strings.has_prefix(imp.Path, "__star_dep__/") {
				orig_pid := imp.Path[len("__star_dep__/"):]
				if unit.star_sub_units != nil {
					if dep, ok := unit.star_sub_units[orig_pid]; ok {
						if loader.visit_state[dep.canon_key] == 0 {
							resolve_package_imports(loader, dep)
						}
						if len(imp.Selectors) > 0 {
							for sel in imp.Selectors {
								if sel.IsWildcard {
									if !slice.contains(lf.imports.using_pkgs[:], dep.id) {
										append(&lf.imports.using_pkgs, dep.id)
									}
								} else if sel.LocalName == "_" {
									lf.imports.hidden_syms[pkg_qual(dep.id, sel.OrigName, arena)] = true
								} else {
									lf.imports.selective_syms[sel.LocalName] = SelectiveSym {
										pkg_id    = dep.id,
										orig_name = sel.OrigName,
									}
								}
							}
						} else {
							local_alias := imp.Alias if imp.Alias != "" else dep.declared_pkg
							if local_alias != "_" {
								lf.imports.aliases[local_alias] = dep.id
								alias_units[local_alias] = dep
							}
							if imp.IsUsing && !slice.contains(lf.imports.using_pkgs[:], dep.id) {
								append(&lf.imports.using_pkgs, dep.id)
							}
						}
					}
				}
				continue
			}

			// 0. Built-in virtual stdlib imports
			if imp.Path == "std/io" || imp.Path == "std/collections" || imp.Path == "std/iter" || imp.Path == "std/ordering" ||
			   imp.Path == "std/errors" || imp.Path == "std/result" || imp.Path == "std/text" || imp.Path == "std/encoding" ||
			   imp.Path == "std/compress" || imp.Path == "std/archive" ||
			   imp.Path == "std/concurrent" || imp.Path == "std/sync" || imp.Path == "std/ffi" {
				ov, has_ov := lookup_stdlib_import_overview(imp.Path)
				imp_p_len := max(imp.PathSpan.end - imp.PathSpan.start, 1)
				for sel in imp.Selectors {
					if !sel.IsWildcard {
						canon_orig := sel.OrigName
						if has_ov {
							if csym, ok_sym := is_stdlib_import_exported_symbol(ov, sel.OrigName); ok_sym {
								canon_orig = csym
							} else {
								exports := format_stdlib_export_list(ov, arena)
								loader_error_span(
									fp, imp.Line, imp.Col, imp.PathSpan.start, imp_p_len,
									fmt.tprintf("help: '%s' exports %s", ov.name, exports),
									"Cannot find '%s' in standard library module '%s'",
									sel.OrigName, ov.name,
								)
								continue
							}
						}
						if sel.LocalName != "_" {
							lf.imports.selective_syms[sel.LocalName] = SelectiveSym {
								pkg_id    = "$builtin$",
								orig_name = canon_orig,
							}
						}
					}
				}
				continue
			}
			if imp.Path == "Path" || imp.Path == "std/path" || imp.Path == "std/path/Path" ||
			   imp.Path == "Fs" || imp.Path == "std/fs" || imp.Path == "std/fs/Fs" ||
			   imp.Path == "Regex" || imp.Path == "std/regex" || imp.Path == "std/regex/Regex" ||
			   imp.Path == "Sys" || imp.Path == "std/os" || imp.Path == "std/os/Sys" || imp.Path == "std/sys" || imp.Path == "std/sys/Sys" ||
			   imp.Path == "Process" || imp.Path == "std/process" || imp.Path == "std/process/Process" ||
			   imp.Path == "Time" || imp.Path == "std/time" || imp.Path == "std/time/Time" ||
			   imp.Path == "Crypto" || imp.Path == "std/crypto" || imp.Path == "std/crypto/Crypto" ||
			   imp.Path == "Base64" || imp.Path == "std/base64" || imp.Path == "std/encoding/Base64" ||
			   imp.Path == "Url" || imp.Path == "std/url" || imp.Path == "std/encoding/Url" ||
			   imp.Path == "Json" || imp.Path == "std/json" || imp.Path == "std/json/Json" || imp.Path == "std/encoding/Json" ||
			   imp.Path == "Csv" || imp.Path == "std/csv" || imp.Path == "std/csv/Csv" || imp.Path == "std/encoding/Csv" ||
			   imp.Path == "Toml" || imp.Path == "std/toml" || imp.Path == "std/toml/Toml" || imp.Path == "std/encoding/Toml" ||
			   imp.Path == "Cli" || imp.Path == "Args" || imp.Path == "std/cli" || imp.Path == "std/cli/Cli" || imp.Path == "std/cli/Args" ||
			   imp.Path == "Net" || imp.Path == "std/net" || imp.Path == "std/net/Net" ||
			   imp.Path == "Http" || imp.Path == "std/http" || imp.Path == "std/http/Http" ||
			   imp.Path == "Task" || imp.Path == "std/concurrent/Task" ||
			   imp.Path == "Future" || imp.Path == "std/concurrent/Future" ||
			   imp.Path == "Channel" || imp.Path == "std/concurrent/Channel" ||
			   imp.Path == "Poll" || imp.Path == "std/concurrent/Poll" || imp.Path == "std/io/Poll" ||
			   imp.Path == "Mutex" || imp.Path == "std/sync/Mutex" || imp.Path == "std/concurrent/Mutex" ||
			   imp.Path == "AtomicInt" || imp.Path == "std/sync/AtomicInt" || imp.Path == "std/concurrent/AtomicInt" ||
			   imp.Path == "Signal" || imp.Path == "std/signal" || imp.Path == "std/signal/Signal" || imp.Path == "std/os/Signal" ||
			   imp.Path == "Ffi" || imp.Path == "std/ffi/Ffi" ||
			   imp.Path == "Gzip" || imp.Path == "std/gzip" || imp.Path == "std/compress/Gzip" ||
			   imp.Path == "Zlib" || imp.Path == "std/zlib" || imp.Path == "std/compress/Zlib" ||
			   imp.Path == "Deflate" || imp.Path == "std/deflate" || imp.Path == "std/compress/Deflate" ||
			   imp.Path == "Tar" || imp.Path == "std/tar" || imp.Path == "std/archive/Tar" ||
			   imp.Path == "Zip" || imp.Path == "std/zip" || imp.Path == "std/archive/Zip" ||
			   imp.Path == "Assert" || imp.Path == "std/test" || imp.Path == "std/test/Assert" {
				canon_mod := "Path"
				default_alias := "Path"
				switch imp.Path {
				case "Path", "std/path/Path": canon_mod = "Path"; default_alias = "Path"
				case "std/path":        canon_mod = "Path";    default_alias = "path"
				case "Fs", "std/fs/Fs": canon_mod = "Fs";      default_alias = "Fs"
				case "std/fs":          canon_mod = "Fs";      default_alias = "fs"
				case "Regex", "std/regex/Regex": canon_mod = "Regex"; default_alias = "Regex"
				case "std/regex":       canon_mod = "Regex";   default_alias = "regex"
				case "Sys", "std/os/Sys", "std/sys/Sys": canon_mod = "Sys"; default_alias = "Sys"
				case "std/os":          canon_mod = "Sys";     default_alias = "os"
				case "std/sys":         canon_mod = "Sys";     default_alias = "sys"
				case "Process", "std/process/Process": canon_mod = "Process"; default_alias = "Process"
				case "std/process":     canon_mod = "Process"; default_alias = "process"
				case "Time", "std/time/Time": canon_mod = "Time"; default_alias = "Time"
				case "std/time":        canon_mod = "Time";    default_alias = "time"
				case "Crypto", "std/crypto/Crypto": canon_mod = "Crypto"; default_alias = "Crypto"
				case "std/crypto":      canon_mod = "Crypto";  default_alias = "crypto"
				case "Base64", "std/encoding/Base64": canon_mod = "Base64"; default_alias = "Base64"
				case "std/base64":      canon_mod = "Base64";  default_alias = "base64"
				case "Url", "std/encoding/Url": canon_mod = "Url"; default_alias = "Url"
				case "std/url":         canon_mod = "Url";     default_alias = "url"
				case "Json", "std/json/Json", "std/encoding/Json": canon_mod = "Json"; default_alias = "Json"
				case "std/json":        canon_mod = "Json";    default_alias = "json"
				case "Csv", "std/csv/Csv", "std/encoding/Csv": canon_mod = "Csv"; default_alias = "Csv"
				case "std/csv":         canon_mod = "Csv";     default_alias = "csv"
				case "Toml", "std/toml/Toml", "std/encoding/Toml": canon_mod = "Toml"; default_alias = "Toml"
				case "std/toml":        canon_mod = "Toml";    default_alias = "toml"
				case "Cli", "std/cli/Cli": canon_mod = "Cli";  default_alias = "Cli"
				case "Args", "std/cli/Args": canon_mod = "Args"; default_alias = "Args"
				case "std/cli":         canon_mod = "Cli";     default_alias = "cli"
				case "Net", "std/net/Net": canon_mod = "Net";  default_alias = "Net"
				case "std/net":         canon_mod = "Net";     default_alias = "net"
				case "Http", "std/http/Http": canon_mod = "Http"; default_alias = "Http"
				case "std/http":        canon_mod = "Http";    default_alias = "http"
				case "Task", "std/concurrent/Task": canon_mod = "Task"; default_alias = "Task"
				case "Future", "std/concurrent/Future": canon_mod = "Future"; default_alias = "Future"
				case "Channel", "std/concurrent/Channel": canon_mod = "Channel"; default_alias = "Channel"
				case "Poll", "std/concurrent/Poll", "std/io/Poll": canon_mod = "Poll"; default_alias = "Poll"
				case "Mutex", "std/sync/Mutex", "std/concurrent/Mutex": canon_mod = "Mutex"; default_alias = "Mutex"
				case "AtomicInt", "std/sync/AtomicInt", "std/concurrent/AtomicInt": canon_mod = "AtomicInt"; default_alias = "AtomicInt"
				case "Signal", "std/signal/Signal", "std/os/Signal": canon_mod = "Signal"; default_alias = "Signal"
				case "std/signal":      canon_mod = "Signal";  default_alias = "signal"
				case "Ffi", "std/ffi/Ffi": canon_mod = "Ffi"; default_alias = "Ffi"
				case "Gzip", "std/compress/Gzip": canon_mod = "Gzip"; default_alias = "Gzip"
				case "std/gzip":        canon_mod = "Gzip";    default_alias = "gzip"
				case "Zlib", "std/compress/Zlib": canon_mod = "Zlib"; default_alias = "Zlib"
				case "std/zlib":        canon_mod = "Zlib";    default_alias = "zlib"
				case "Deflate", "std/compress/Deflate": canon_mod = "Deflate"; default_alias = "Deflate"
				case "std/deflate":     canon_mod = "Deflate"; default_alias = "deflate"
				case "Tar", "std/archive/Tar": canon_mod = "Tar"; default_alias = "Tar"
				case "std/tar":         canon_mod = "Tar";     default_alias = "tar"
				case "Zip", "std/archive/Zip": canon_mod = "Zip"; default_alias = "Zip"
				case "std/zip":         canon_mod = "Zip";     default_alias = "zip"
				case "Assert", "std/test/Assert": canon_mod = "Assert"; default_alias = "Assert"
				case "std/test":        canon_mod = "Assert";  default_alias = "test"
				}
				owner_tag := fmt.aprintf("%s#Module", canon_mod, allocator = arena)
				if imp.IsUsing || len(imp.Selectors) > 0 {
					if imp.IsUsing && !slice.contains(lf.imports.using_owners[:], owner_tag) {
						append(&lf.imports.using_owners, owner_tag)
					}
					ov, has_ov := lookup_stdlib_import_overview(imp.Path)
					imp_p_len := max(imp.PathSpan.end - imp.PathSpan.start, 1)
					for sel in imp.Selectors {
						if sel.IsWildcard {
							if !slice.contains(lf.imports.using_owners[:], owner_tag) {
								append(&lf.imports.using_owners, owner_tag)
							}
						} else {
							if has_ov {
								if csym, ok_sym := is_stdlib_import_exported_symbol(ov, sel.OrigName); ok_sym {
									if sel.LocalName != "_" {
										lf.imports.selective_syms[sel.LocalName] = SelectiveSym {
											pkg_id    = "$builtin$",
											orig_name = csym,
										}
									}
									continue
								}
							} else if sel.OrigName == canon_mod || is_builtin_stdlib_symbol_or_type(sel.OrigName) {
								if sel.LocalName != "_" {
									lf.imports.selective_syms[sel.LocalName] = SelectiveSym {
										pkg_id    = "$builtin$",
										orig_name = sel.OrigName,
									}
								}
								continue
							}
							if is_known_stdlib_member(owner_tag, sel.OrigName) {
								if sel.LocalName != "_" {
									lf.imports.selective_members[sel.LocalName] = SelectiveMember {
										owner_qkey = owner_tag,
										orig_name  = sel.OrigName,
									}
								}
							} else if has_ov {
								exports := format_stdlib_export_list(ov, arena)
								loader_error_span(
									fp, imp.Line, imp.Col, imp.PathSpan.start, imp_p_len,
									fmt.tprintf("help: '%s' exports %s (plus %s.* methods)", ov.name, exports, canon_mod),
									"Cannot find '%s' in standard library module '%s'",
									sel.OrigName, ov.name,
								)
							} else if sel.LocalName != "_" {
								lf.imports.selective_members[sel.LocalName] = SelectiveMember {
									owner_qkey = owner_tag,
									orig_name  = sel.OrigName,
								}
							}
						}
					}
				} else {
					local_alias := imp.Alias if imp.Alias != "" else default_alias
					if local_alias != "_" {
						lf.imports.selective_syms[local_alias] = SelectiveSym {
							pkg_id    = "$builtin$",
							orig_name = canon_mod,
						}
					}
				}
				continue
			}
			if imp.Path == "StdIn" || imp.Path == "std/io/StdIn" ||
			   imp.Path == "StdOut" || imp.Path == "std/io/StdOut" ||
			   imp.Path == "StdErr" || imp.Path == "std/io/StdErr" ||
			   imp.Path == "Console" || imp.Path == "std/io/Console" || imp.Path == "std/Console" {
				short_io := imp.Path
				if slash := strings.last_index_byte(short_io, '/'); slash >= 0 {
					short_io = short_io[slash + 1:]
				}
				io_owner := fmt.aprintf("IO#%s", short_io, allocator = arena)
				if imp.IsUsing || len(imp.Selectors) > 0 {
					register_owner_member_import(&lf.imports, io_owner, imp)
				} else if imp.Alias != "" && imp.Alias != "_" {
					lf.imports.selective_syms[imp.Alias] = SelectiveSym {
						pkg_id    = "$builtin$",
						orig_name = short_io,
					}
				}
				continue
			}
			if imp.Path == "Bytes" || imp.Path == "std/bytes" || imp.Path == "std/bytes/Bytes" {
				if imp.IsUsing || len(imp.Selectors) > 0 {
					register_owner_member_import(&lf.imports, "Bytes#Module", imp)
				} else {
					default_alias := "bytes" if imp.Path == "std/bytes" else "Bytes"
					local_alias := imp.Alias if imp.Alias != "" else default_alias
					if local_alias != "_" {
						lf.imports.selective_syms[local_alias] = SelectiveSym {
							pkg_id    = "$builtin$",
							orig_name = "Bytes",
						}
					}
				}
				continue
			}
			if imp.Path == "Map" || imp.Path == "std/collections/Map" ||
			   imp.Path == "MutableMap" || imp.Path == "std/collections/MutableMap" ||
			   imp.Path == "Set" || imp.Path == "std/collections/Set" ||
			   imp.Path == "MutableSet" || imp.Path == "std/collections/MutableSet" ||
			   imp.Path == "List" || imp.Path == "std/collections/List" ||
			   imp.Path == "Array" || imp.Path == "std/collections/Array" ||
			   imp.Path == "ArrayBuffer" || imp.Path == "std/collections/ArrayBuffer" ||
			   imp.Path == "Deque" || imp.Path == "std/collections/Deque" ||
			   imp.Path == "PriorityQueue" || imp.Path == "std/collections/PriorityQueue" ||
			   imp.Path == "Iterator" || imp.Path == "std/collections/Iterator" || imp.Path == "std/iter/Iterator" ||
			   imp.Path == "View" || imp.Path == "std/collections/View" || imp.Path == "std/iter/View" ||
			   imp.Path == "Ordering" || imp.Path == "std/collections/Ordering" || imp.Path == "std/ordering/Ordering" ||
			   imp.Path == "StringBuilder" || imp.Path == "std/text/StringBuilder" ||
			   imp.Path == "DateTime" || imp.Path == "std/time/DateTime" ||
			   imp.Path == "Duration" || imp.Path == "std/time/Duration" ||
			   imp.Path == "ULong" || imp.Path == "std/math/ULong" ||
			   imp.Path == "File" || imp.Path == "std/fs/File" ||
			   imp.Path == "SeekFrom" || imp.Path == "std/fs/SeekFrom" ||
			   imp.Path == "CliSpec" || imp.Path == "std/cli/CliSpec" ||
			   imp.Path == "CPtr" || imp.Path == "std/ffi/CPtr" ||
			   imp.Path == "HttpResponse" || imp.Path == "std/http/HttpResponse" ||
			   imp.Path == "TarEntry" || imp.Path == "std/archive/TarEntry" ||
			   imp.Path == "ZipEntry" || imp.Path == "std/archive/ZipEntry" ||
			   imp.Path == "IoError" || imp.Path == "std/errors/IoError" ||
			   imp.Path == "NetError" || imp.Path == "std/errors/NetError" {
				short_m := imp.Path
				if slash := strings.last_index_byte(short_m, '/'); slash >= 0 {
					short_m = short_m[slash + 1:]
				}
				canon_m := "Iterator" if short_m == "View" else short_m
				mod_owner := fmt.aprintf("%s#Module", canon_m, allocator = arena)
				if imp.IsUsing || len(imp.Selectors) > 0 {
					register_owner_member_import(&lf.imports, mod_owner, imp)
				} else {
					local_alias := imp.Alias if imp.Alias != "" else short_m
					if local_alias != "_" {
						lf.imports.selective_syms[local_alias] = SelectiveSym {
							pkg_id    = "$builtin$",
							orig_name = canon_m,
						}
					}
				}
				continue
			}
			is_virtual_math := imp.Path == "Math" || imp.Path == "std/math" || imp.Path == "std/math/Math"
			if !is_virtual_math && imp.Path == "math" && !unit_declares_enum_or_object(unit, "math") {
				if _, _, _, has_disk_math := try_resolve_import_location(fp, unit.dir_path, imp.Path, imp.Line, arena); !has_disk_math {
					is_virtual_math = true
				}
			}
			if is_virtual_math {
				if imp.IsUsing || len(imp.Selectors) > 0 {
					register_owner_member_import(&lf.imports, "Math#Module", imp)
				} else {
					default_alias := "math" if (imp.Path == "std/math" || imp.Path == "math") else "Math"
					local_alias := imp.Alias if imp.Alias != "" else default_alias
					if local_alias != "_" {
						lf.imports.selective_syms[local_alias] = SelectiveSym {
							pkg_id    = "$builtin$",
							orig_name = "Math",
						}
					}
				}
				continue
			}

			// 0e. Unified catch-all for `std.*` / `std/<module>/<SymbolOrMember>` imports
			// (e.g. `import std.fs.FileStat`, `import std.net.TcpStream`, `import std.fs.readString`,
			// `import std.result.Option`, plus clean stdlib-specific diagnostics on typos)
			if imp.Path == "std" || strings.has_prefix(imp.Path, "std/") {
				imp_p_len := max(imp.PathSpan.end - imp.PathSpan.start, 1)
				if imp.Path == "std" {
					if len(imp.Selectors) > 0 && !imp.IsUsing {
						for sel in imp.Selectors {
							if sel.IsWildcard {
								loader_error_span(
									fp, imp.Line, imp.Col, imp.PathSpan.start, imp_p_len,
									"help: import a specific standard library module such as 'import std.fs.*', 'import std.collections.*', or 'import std.test.*'",
									"Cannot wildcard-import root 'std.*' directly",
								)
								continue
							}
							sub_ov, ok_sub := lookup_stdlib_import_overview(fmt.tprintf("std/%s", sel.OrigName))
							if !ok_sub {
								loader_error_span(
									fp, imp.Line, imp.Col, imp.PathSpan.start, imp_p_len,
									"help: valid modules include std.fs, std.io, std.path, std.collections, std.text, std.bytes, std.regex, std.math, std.os, std.process, std.time, std.net, std.http, std.compress, std.archive, std.json, std.toml, std.cli, std.crypto, std.concurrent, std.sync, std.signal, std.ffi, std.result, std.errors, std.test",
									"Unknown standard library module 'std.%s'",
									sel.OrigName,
								)
								continue
							}
							if sub_ov.wildcard_owner != "" && sel.LocalName != "_" {
								lf.imports.selective_syms[sel.LocalName] = SelectiveSym {
									pkg_id    = "$builtin$",
									orig_name = sub_ov.wildcard_owner,
								}
							}
						}
						continue
					}
					loader_error_span(
						fp, imp.Line, imp.Col, imp.PathSpan.start, imp_p_len,
						"help: import a specific module such as 'import std.fs', 'import std.fs.*', or 'import std.collections.*'",
						"Cannot import root 'std' namespace directly",
					)
					continue
				}

				rest := imp.Path[4:]
				slash := strings.index_byte(rest, '/')
				if slash < 0 {
					loader_error_span(
						fp, imp.Line, imp.Col, imp.PathSpan.start, imp_p_len,
						"help: valid modules include std.fs, std.io, std.path, std.collections, std.text, std.bytes, std.regex, std.math, std.os, std.process, std.time, std.net, std.http, std.json, std.cli, std.crypto, std.concurrent, std.sync, std.signal, std.ffi, std.result, std.errors, std.test",
						"Unknown standard library module 'std.%s'",
						rest,
					)
					continue
				}
				mod_seg := rest[:slash]
				tail := rest[slash + 1:]
				if len(tail) == 0 || strings.index_byte(tail, '/') >= 0 {
					dotted, _ := strings.replace_all(imp.Path, "/", ".", arena)
					loader_error_span(
						fp, imp.Line, imp.Col, imp.PathSpan.start, imp_p_len,
						"help: use 'import std.<module>', 'import std.<module>.*', or 'import std.<module>.<Symbol>'",
						"Invalid standard library import path '%s'",
						dotted,
					)
					continue
				}
				ov, ok_ov := lookup_stdlib_import_overview(fmt.tprintf("std/%s", mod_seg))
				if !ok_ov {
					loader_error_span(
						fp, imp.Line, imp.Col, imp.PathSpan.start, imp_p_len,
						"help: valid modules include std.fs, std.io, std.path, std.collections, std.text, std.bytes, std.regex, std.math, std.os, std.process, std.time, std.net, std.http, std.json, std.cli, std.crypto, std.concurrent, std.sync, std.signal, std.ffi, std.result, std.errors, std.test",
						"Unknown standard library module 'std.%s'",
						mod_seg,
					)
					continue
				}
				if csym, ok_sym := is_stdlib_import_exported_symbol(ov, tail); ok_sym {
					if imp.IsUsing || len(imp.Selectors) > 0 {
						if otag, has_otag := stdlib_symbol_owner_tag(csym, arena); has_otag {
							register_owner_member_import(&lf.imports, otag, imp)
						} else if csym == "Option" || csym == "Result" {
							for sel in imp.Selectors {
								if !sel.IsWildcard && sel.LocalName != "_" {
									lf.imports.selective_syms[sel.LocalName] = SelectiveSym {
										pkg_id    = "$builtin$",
										orig_name = sel.OrigName,
									}
								}
							}
						} else {
							loader_error_span(
								fp, imp.Line, imp.Col, imp.PathSpan.start, imp_p_len,
								fmt.tprintf("help: use 'import %s.%s' to import the '%s' type", ov.name, tail, tail),
								"Type '%s' in '%s' has no static module members to wildcard-import",
								tail, ov.name,
							)
						}
					} else {
						local_alias := imp.Alias if imp.Alias != "" else tail
						if local_alias != "_" {
							lf.imports.selective_syms[local_alias] = SelectiveSym {
								pkg_id    = "$builtin$",
								orig_name = csym,
							}
						}
					}
					continue
				}
				if ov.wildcard_owner != "" {
					owner_tag := fmt.aprintf("%s#Module", ov.wildcard_owner, allocator = arena)
					if is_known_stdlib_member(owner_tag, tail) && !imp.IsUsing && len(imp.Selectors) == 0 {
						local_alias := imp.Alias if imp.Alias != "" else tail
						if local_alias != "_" {
							lf.imports.selective_members[local_alias] = SelectiveMember {
								owner_qkey = owner_tag,
								orig_name  = tail,
							}
						}
						continue
					}
				}
				exports := format_stdlib_export_list(ov, arena)
				loader_error_span(
					fp, imp.Line, imp.Col, imp.PathSpan.start, imp_p_len,
					fmt.tprintf("help: '%s' exports %s", ov.name, exports),
					"Cannot find '%s' in standard library module '%s'",
					tail, ov.name,
				)
				continue
			}

			// 1. Local `import EnumOrObj.*` or `import EnumOrObj.{A, B}` within `unit`
			if (imp.IsUsing || len(imp.Selectors) > 0) && !strings.contains_rune(imp.Path, '/') && unit_declares_enum_or_object(unit, imp.Path) {
				owner_qkey := pkg_qual(unit.id, imp.Path, arena)
				register_owner_member_import(&lf.imports, owner_qkey, imp)
				continue
			}

			// 1b. Selective / owner imports through a package alias declared earlier in this file
			alias_dep: ^PackageUnit = nil
			if _, _, _, direct_ok := try_resolve_import_location(fp, unit.dir_path, imp.Path, imp.Line, arena); !direct_ok {
				head := imp.Path
				rest := ""
				if slash := strings.index_byte(imp.Path, '/'); slash > 0 {
					head = imp.Path[:slash]
					rest = imp.Path[slash + 1:]
				}
				if au, has_alias := alias_units[head]; has_alias {
					if rest == "" {
						alias_dep = au
					} else if !strings.contains_rune(rest, '/') && (imp.IsUsing || len(imp.Selectors) > 0) && unit_declares_enum_or_object(au, rest) {
						register_owner_member_import(&lf.imports, pkg_qual(au.id, rest, arena), imp)
						continue
					}
				}
			}

			// 2. Cross-package `import pkg.EnumOrObj.*` or `import pkg.EnumOrObj.{A, B}`
			if _, _, _, direct_ok := try_resolve_import_location(fp, unit.dir_path, imp.Path, imp.Line, arena); !direct_ok && alias_dep == nil {
				if slash := strings.last_index_byte(imp.Path, '/'); slash > 0 && (imp.IsUsing || len(imp.Selectors) > 0) {
					pkg_part := imp.Path[:slash]
					owner_name := imp.Path[slash + 1:]
					if _, _, _, parent_ok := try_resolve_import_location(fp, unit.dir_path, pkg_part, imp.Line, arena); parent_ok {
						parent_imp := ast.StImportDecl{Path = pkg_part, Line = imp.Line}
						dep := load_or_get_imported_package(loader, fp, unit.dir_path, parent_imp)
						if dep != nil && unit_declares_enum_or_object(dep, owner_name) {
							owner_qkey := pkg_qual(dep.id, owner_name, arena)
							register_owner_member_import(&lf.imports, owner_qkey, imp)
							lf.resolved_import_targets[imp.Path] = fmt.aprintf("__star_owner__/%s#%s", dep.id, owner_name, allocator = arena)
							continue
						}
					}
				}
			}

			// 3. Standard package / wildcard / selective import
			dep := alias_dep if alias_dep != nil else load_or_get_imported_package(loader, fp, unit.dir_path, imp)
			if dep == nil {
				continue
			}
			if alias_dep == nil {
				lf.resolved_import_targets[imp.Path] = fmt.aprintf("__star_dep__/%s", dep.id, allocator = arena)
			}
			if len(imp.Selectors) > 0 {
				for sel in imp.Selectors {
					if sel.IsWildcard {
						if !slice.contains(lf.imports.using_pkgs[:], dep.id) {
							append(&lf.imports.using_pkgs, dep.id)
						}
					} else if sel.LocalName == "_" {
						hkey := pkg_qual(dep.id, sel.OrigName, arena)
						lf.imports.hidden_syms[hkey] = true
					} else {
						lf.imports.selective_syms[sel.LocalName] = SelectiveSym {
							pkg_id    = dep.id,
							orig_name = sel.OrigName,
						}
					}
				}
			} else {
				local_alias := imp.Alias if imp.Alias != "" else dep.declared_pkg
				if local_alias != "_" {
					lf.imports.aliases[local_alias] = dep.id
					alias_units[local_alias] = dep
				}
				if imp.IsUsing && !slice.contains(lf.imports.using_pkgs[:], dep.id) {
					append(&lf.imports.using_pkgs, dep.id)
				}
			}
		}
	}
	loader.visit_state[unit.canon_key] = 2
	append(&loader.topo_order, unit)
}

absolute_package_key :: proc(key: string, arena: mem.Allocator) -> string {
	path := key
	suffix := ""
	if hash := strings.index(key, "#pkg:"); hash >= 0 {
		path = key[:hash]
		suffix = key[hash:]
	}
	if len(path) > 0 && (path[0] == '/' || has_windows_drive(path)) {
		return key
	}
	cwd, err := os.get_working_directory(arena)
	if err != nil {
		return key
	}
	return fmt.aprintf("%s%s", path_join(cwd, path, arena), suffix, allocator = arena)
}
