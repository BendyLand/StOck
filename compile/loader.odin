package compile

import "base:builtin"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"

import "../ast"
import "../parser"
import tok "../tokens"

SelectiveSym :: struct {
	pkg_id:    string,
	orig_name: string,
}

SelectiveMember :: struct {
	owner_qkey: string, // e.g. "Term" or "pkg$0$codec/Packet"
	orig_name:  string,
}

FileImports :: struct {
	aliases:           map[string]string,          // local package name/alias -> target PackageUnit.id
	using_pkgs:        [dynamic]string,            // target PackageUnit.ids imported via `using import` / `import pkg.*`
	selective_syms:    map[string]SelectiveSym,    // local ident -> (target pkg_id, orig decl name)
	hidden_syms:       map[string]bool,            // "pkg_id/Name" hidden via `import pkg.{Name as _, *}`
	using_owners:      [dynamic]string,            // qualified enum/object keys imported via `import EnumOrObj.*`
	selective_members: map[string]SelectiveMember, // local ident -> (owner_qkey, case/member name)
}

make_file_imports :: proc(arena: mem.Allocator) -> FileImports {
	return FileImports {
		aliases           = make(map[string]string, allocator = arena),
		using_pkgs        = make([dynamic]string, 0, arena),
		selective_syms    = make(map[string]SelectiveSym, allocator = arena),
		hidden_syms       = make(map[string]bool, allocator = arena),
		using_owners      = make([dynamic]string, 0, arena),
		selective_members = make(map[string]SelectiveMember, allocator = arena),
	}
}

LoadedFile :: struct {
	prog:    ^ast.StProgram,
	imports: FileImports,
}

PackageUnit :: struct {
	id:           string, // "" for root package, "pkg$0$graph" for imported packages
	declared_pkg: string, // declared `package <name>` (or directory basename fallback)
	canon_key:    string,
	dir_path:     string,
	is_root:      bool,
	files:        [dynamic]LoadedFile,
}

PackageLoader :: struct {
	arena:       mem.Allocator,
	by_key:      map[string]^PackageUnit,
	visit_state: map[string]int, // 0 = unvisited, 1 = visiting, 2 = visited
	topo_order:  [dynamic]^PackageUnit,
	pkg_counter: int,
}

// ============================================================================
// Pure Arena-Allocated Path Helpers (Zero Leak Risk)
// ============================================================================

path_normalize_slashes :: proc(p: string, arena: mem.Allocator) -> string {
	if strings.index_byte(p, '\\') < 0 {
		return p
	}
	b := strings.builder_make(arena)
	for i in 0 ..< len(p) {
		ch := p[i]
		strings.write_byte(&b, '/' if ch == '\\' else ch)
	}
	return strings.to_string(b)
}

has_windows_drive :: proc(p: string) -> bool {
	if len(p) < 2 || p[1] != ':' {
		return false
	}
	c := p[0]
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

path_clean :: proc(p: string, arena: mem.Allocator) -> string {
	if len(p) == 0 {
		return "."
	}
	norm := path_normalize_slashes(p, arena)
	drive := ""
	rest := norm
	if has_windows_drive(norm) {
		drive = norm[:2]
		rest = norm[2:]
	}
	is_abs := len(rest) > 0 && rest[0] == '/'
	raw_parts := strings.split(rest, "/", arena)
	stack := make([dynamic]string, 0, len(raw_parts), arena)

	for seg in raw_parts {
		if seg == "" || seg == "." {
			continue
		}
		if seg == ".." {
			if len(stack) > 0 && stack[len(stack) - 1] != ".." {
				_ = builtin.pop(&stack)
			} else if !is_abs {
				append(&stack, "..")
			}
		} else {
			append(&stack, seg)
		}
	}

	if len(stack) == 0 {
		if drive != "" {
			return fmt.aprintf("%s/", drive, allocator = arena) if is_abs else drive
		}
		return "/" if is_abs else "."
	}
	b := strings.builder_make(arena)
	if drive != "" {
		strings.write_string(&b, drive)
	}
	if is_abs {
		strings.write_byte(&b, '/')
	}
	for seg, idx in stack {
		if idx > 0 {
			strings.write_byte(&b, '/')
		}
		strings.write_string(&b, seg)
	}
	return strings.to_string(b)
}

path_dir :: proc(p: string, arena: mem.Allocator) -> string {
	cleaned := path_clean(p, arena)
	slash := strings.last_index_byte(cleaned, '/')
	if slash < 0 {
		return "."
	}
	if slash == 0 {
		return "/"
	}
	if slash == 2 && has_windows_drive(cleaned) {
		return cleaned[:3]
	}
	return cleaned[:slash]
}

path_base :: proc(p: string, arena: mem.Allocator) -> string {
	cleaned := path_clean(p, arena)
	slash := strings.last_index_byte(cleaned, '/')
	base := cleaned if slash < 0 else cleaned[slash + 1:]
	if strings.has_suffix(base, ".st") {
		return base[:len(base) - 3]
	}
	return base
}

path_join :: proc(a, b: string, arena: mem.Allocator) -> string {
	if a == "" || a == "." {
		return path_clean(b, arena)
	}
	if len(b) > 0 && (b[0] == '/' || b[0] == '\\' || has_windows_drive(b)) {
		return path_clean(b, arena)
	}
	joined := fmt.aprintf("%s/%s", a, b, allocator = arena)
	return path_clean(joined, arena)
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

	cleaned := path_clean(entry_path, arena)
	root_unit := new(PackageUnit, arena)
	root_unit.id = ""
	root_unit.canon_key = fmt.aprintf("__root__:%s", cleaned, allocator = arena)
	root_unit.is_root = true
	root_unit.files = make([dynamic]LoadedFile, 0, arena)

	if os.is_dir(cleaned) {
		root_unit.dir_path = cleaned
		st_files := list_st_files_in_dir(cleaned, arena)
		if len(st_files) == 0 {
			loader_error("", 0, 0, "No .st source files found in directory '%s'", cleaned)
			return nil
		}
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

find_sibling_package_files :: proc(search_dir: string, target_pkg: string, exclude_file: string, arena: mem.Allocator) -> []string {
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
		if peek_file_package_name(fp, arena) == target_pkg {
			append(&matched, fp)
		}
	}
	return matched[:]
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

	// 1. Relative to the importing file's directory
	rel_cand := path_join(importer_dir, raw, arena)
	if os.is_dir(rel_cand) {
		return rel_cand, .Directory, nil, true
	}
	rel_file := fmt.aprintf("%s.st", rel_cand, allocator = arena)
	if tok.source_file_exists(rel_file) {
		return rel_file, .SingleFile, nil, true
	}

	// 2. Relative to project/workspace root (unless explicitly `./` or `../`)
	if !is_rel {
		ws_root := tok.get_workspace_root_override()
		ws_base := ws_root if ws_root != "" else "."
		ws_cand := path_join(ws_base, raw, arena)
		if os.is_dir(ws_cand) {
			return ws_cand, .Directory, nil, true
		}
		ws_file := fmt.aprintf("%s.st", ws_cand, allocator = arena)
		if tok.source_file_exists(ws_file) {
			return ws_file, .SingleFile, nil, true
		}

		// 3. Sibling `.st` files in `importer_dir` (or workspace root) declaring `package <raw>`
		sibs := find_sibling_package_files(importer_dir, raw, importer_file, arena)
		if len(sibs) > 0 {
			key := fmt.aprintf("%s#pkg:%s", path_clean(importer_dir, arena), raw, allocator = arena)
			return key, .SiblingPackage, sibs, true
		}
		if path_clean(importer_dir, arena) != path_clean(ws_base, arena) {
			ws_sibs := find_sibling_package_files(ws_base, raw, importer_file, arena)
			if len(ws_sibs) > 0 {
				key := fmt.aprintf("%s#pkg:%s", path_clean(ws_base, arena), raw, allocator = arena)
				return key, .SiblingPackage, ws_sibs, true
			}
		}
	}

	return "", .Directory, nil, false
}

resolve_import_location :: proc(
	importer_file: string,
	importer_dir: string,
	imp: ast.StImportDecl,
	arena: mem.Allocator,
) -> (canon_key: string, kind: ImportResolutionKind, matched_files: []string, ok: bool) {
	ck, k, mf, found := try_resolve_import_location(importer_file, importer_dir, imp.Path, imp.Line, arena)
	if !found {
		loader_error(importer_file, imp.Line, 0, "Cannot find imported package '%s'", imp.Path)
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

	if state, seen := loader.visit_state[dedupe_key]; seen && state == 1 {
		loader_error(importer_file, imp.Line, 0, "Import cycle detected involving package '%s'", canon_key)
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
		st_files := list_st_files_in_dir(canon_key, arena)
		if len(st_files) == 0 {
			loader_error(importer_file, imp.Line, 0, "Imported directory '%s' contains no .st files", canon_key)
			return nil
		}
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
		for fp in sib_files {
			prog := parser.parse_file(fp, arena)
			unit.declared_pkg = prog.PackageName
			append(&unit.files, LoadedFile{
				prog    = prog,
				imports = make_file_imports(arena),
			})
		}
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

resolve_package_imports :: proc(loader: ^PackageLoader, unit: ^PackageUnit) {
	arena := loader.arena
	loader.visit_state[unit.canon_key] = 1
	for &lf in unit.files {
		fp := lf.prog.Filepath if lf.prog.Filepath != "" else "<input>"
		// Package aliases introduced earlier in this file (`import core "../core"`), so later
		// selective imports can go through them: `import core.{Point}` / `import core.Registry.*`.
		alias_units := make(map[string]^PackageUnit, allocator = arena)
		for imp in lf.prog.Imports {
			// 0. Built-in virtual stdlib imports
			if imp.Path == "std/io" || imp.Path == "std/collections" || imp.Path == "std/errors" || imp.Path == "std/result" || imp.Path == "std/text" {
				for sel in imp.Selectors {
					if !sel.IsWildcard && sel.LocalName != "_" {
						lf.imports.selective_syms[sel.LocalName] = SelectiveSym {
							pkg_id    = "$builtin$",
							orig_name = sel.OrigName,
						}
					}
				}
				continue
			}
			if imp.Path == "Path" || imp.Path == "std/path" ||
			   imp.Path == "Fs" || imp.Path == "std/fs" ||
			   imp.Path == "Regex" || imp.Path == "std/regex" ||
			   imp.Path == "Sys" || imp.Path == "std/os" || imp.Path == "std/sys" ||
			   imp.Path == "Process" || imp.Path == "std/process" ||
			   imp.Path == "Time" || imp.Path == "std/time" ||
			   imp.Path == "Assert" || imp.Path == "std/test" || imp.Path == "std/test/Assert" {
				canon_mod := "Path"
				default_alias := "Path"
				switch imp.Path {
				case "Path":            canon_mod = "Path";    default_alias = "Path"
				case "std/path":        canon_mod = "Path";    default_alias = "path"
				case "Fs":              canon_mod = "Fs";      default_alias = "Fs"
				case "std/fs":          canon_mod = "Fs";      default_alias = "fs"
				case "Regex":           canon_mod = "Regex";   default_alias = "Regex"
				case "std/regex":       canon_mod = "Regex";   default_alias = "regex"
				case "Sys":             canon_mod = "Sys";     default_alias = "Sys"
				case "std/os":          canon_mod = "Sys";     default_alias = "os"
				case "std/sys":         canon_mod = "Sys";     default_alias = "sys"
				case "Process":         canon_mod = "Process"; default_alias = "Process"
				case "std/process":     canon_mod = "Process"; default_alias = "process"
				case "Time":            canon_mod = "Time";    default_alias = "Time"
				case "std/time":        canon_mod = "Time";    default_alias = "time"
				case "Assert", "std/test/Assert": canon_mod = "Assert"; default_alias = "Assert"
				case "std/test":        canon_mod = "Assert";  default_alias = "test"
				}
				owner_tag := fmt.aprintf("%s#Module", canon_mod, allocator = arena)
				if imp.IsUsing || len(imp.Selectors) > 0 {
					if imp.IsUsing && !slice.contains(lf.imports.using_owners[:], owner_tag) {
						append(&lf.imports.using_owners, owner_tag)
					}
					for sel in imp.Selectors {
						if sel.IsWildcard {
							if !slice.contains(lf.imports.using_owners[:], owner_tag) {
								append(&lf.imports.using_owners, owner_tag)
							}
						} else if sel.LocalName != "_" {
							if sel.OrigName == canon_mod || sel.OrigName == "SeekFrom" || sel.OrigName == "DateTime" {
								lf.imports.selective_syms[sel.LocalName] = SelectiveSym {
									pkg_id    = "$builtin$",
									orig_name = sel.OrigName,
								}
							} else {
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
			if imp.Path == "Bytes" || imp.Path == "std/bytes" {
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
			   imp.Path == "ArrayBuffer" || imp.Path == "std/collections/ArrayBuffer" ||
			   imp.Path == "Deque" || imp.Path == "std/collections/Deque" ||
			   imp.Path == "PriorityQueue" || imp.Path == "std/collections/PriorityQueue" ||
			   imp.Path == "StringBuilder" || imp.Path == "std/text/StringBuilder" ||
			   imp.Path == "DateTime" || imp.Path == "std/time/DateTime" ||
			   imp.Path == "SeekFrom" || imp.Path == "std/fs/SeekFrom" ||
			   imp.Path == "IoError" || imp.Path == "std/errors/IoError" ||
			   imp.Path == "NetError" || imp.Path == "std/errors/NetError" {
				short_m := imp.Path
				if slash := strings.last_index_byte(short_m, '/'); slash >= 0 {
					short_m = short_m[slash + 1:]
				}
				mod_owner := fmt.aprintf("%s#Module", short_m, allocator = arena)
				if imp.IsUsing || len(imp.Selectors) > 0 {
					register_owner_member_import(&lf.imports, mod_owner, imp)
				} else if imp.Alias != "" && imp.Alias != "_" {
					lf.imports.selective_syms[imp.Alias] = SelectiveSym {
						pkg_id    = "$builtin$",
						orig_name = short_m,
					}
				}
				continue
			}
			is_virtual_math := imp.Path == "Math" || imp.Path == "std/math"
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
