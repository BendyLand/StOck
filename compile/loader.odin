package compile

import "base:builtin"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"

import "../ast"
import "../parser"

FileImports :: struct {
	aliases:    map[string]string, // local package name/alias -> target PackageUnit.id
	using_pkgs: [dynamic]string,   // target PackageUnit.ids imported via `using import`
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

path_clean :: proc(p: string, arena: mem.Allocator) -> string {
	if len(p) == 0 {
		return "."
	}
	is_abs := p[0] == '/'
	raw_parts := strings.split(p, "/", arena)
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
		return "/" if is_abs else "."
	}
	b := strings.builder_make(arena)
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
	if len(b) > 0 && b[0] == '/' {
		return path_clean(b, arena)
	}
	joined := fmt.aprintf("%s/%s", a, b, allocator = arena)
	return path_clean(joined, arena)
}

list_st_files_in_dir :: proc(dir_path: string, arena: mem.Allocator) -> []string {
	fd, open_err := os.open(dir_path)
	if open_err != nil {
		fmt.eprintfln("Failed to open package directory '%s': %v", dir_path, open_err)
		os.exit(1)
	}
	defer os.close(fd)

	entries, read_err := os.read_dir(fd, -1, arena)
	if read_err != nil {
		fmt.eprintfln("Failed to read package directory '%s': %v", dir_path, read_err)
		os.exit(1)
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
			fmt.eprintfln("No .st source files found in directory '%s'", cleaned)
			os.exit(1)
		}
		pkg_name := ""
		for fp in st_files {
			prog := parser.parse_file(fp, arena)
			if prog.PackageName != "" {
				if pkg_name == "" {
					pkg_name = prog.PackageName
				} else if pkg_name != prog.PackageName {
					fmt.eprintfln(
						"%s: Conflicting package declaration '%s' (expected '%s' in directory '%s')",
						fp, prog.PackageName, pkg_name, cleaned,
					)
					os.exit(1)
				}
			}
			append(&root_unit.files, LoadedFile{
				prog = prog,
				imports = FileImports{
					aliases    = make(map[string]string, allocator = arena),
					using_pkgs = make([dynamic]string, 0, arena),
				},
			})
		}
		root_unit.declared_pkg = pkg_name if pkg_name != "" else path_base(cleaned, arena)
	} else {
		root_unit.dir_path = path_dir(cleaned, arena)
		prog := parser.parse_file(cleaned, arena)
		root_unit.declared_pkg = prog.PackageName if prog.PackageName != "" else "main"
		append(&root_unit.files, LoadedFile{
			prog = prog,
			imports = FileImports{
				aliases    = make(map[string]string, allocator = arena),
				using_pkgs = make([dynamic]string, 0, arena),
			},
		})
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
		prog = prog,
		imports = FileImports{
			aliases    = make(map[string]string, allocator = arena),
			using_pkgs = make([dynamic]string, 0, arena),
		},
	})

	loader.by_key[root_unit.canon_key] = root_unit
	resolve_package_imports(&loader, root_unit)
	return loader.topo_order[:]
}

resolve_import_location :: proc(
	importer_file: string,
	importer_dir: string,
	imp: ast.StImportDecl,
	arena: mem.Allocator,
) -> (canon_key: string, is_dir_pkg: bool) {
	raw := strings.trim_right(imp.Path, "/")
	if raw == "" {
		fmt.eprintfln("%s:%d: Empty import path", importer_file, imp.Line)
		os.exit(1)
	}

	is_rel := strings.has_prefix(raw, "./") || strings.has_prefix(raw, "../")

	// 1. Relative to the importing file's directory
	rel_cand := path_join(importer_dir, raw, arena)
	if os.is_dir(rel_cand) {
		return rel_cand, true
	}
	rel_file := fmt.aprintf("%s.st", rel_cand, allocator = arena)
	if os.exists(rel_file) && !os.is_dir(rel_file) {
		return rel_file, false
	}

	// 2. Relative to project/workspace root (unless explicitly `./` or `../`)
	if !is_rel {
		ws_cand := path_clean(raw, arena)
		if os.is_dir(ws_cand) {
			return ws_cand, true
		}
		ws_file := fmt.aprintf("%s.st", ws_cand, allocator = arena)
		if os.exists(ws_file) && !os.is_dir(ws_file) {
			return ws_file, false
		}
	}

	fmt.eprintfln("%s:%d: Cannot find imported package '%s'", importer_file, imp.Line, imp.Path)
	os.exit(1)
}

load_or_get_imported_package :: proc(
	loader: ^PackageLoader,
	importer_file: string,
	importer_dir: string,
	imp: ast.StImportDecl,
) -> ^PackageUnit {
	arena := loader.arena
	canon_key, is_dir_pkg := resolve_import_location(importer_file, importer_dir, imp, arena)

	if state, seen := loader.visit_state[canon_key]; seen && state == 1 {
		fmt.eprintfln("%s:%d: Import cycle detected involving package '%s'", importer_file, imp.Line, canon_key)
		os.exit(1)
	}
	if existing, ok := loader.by_key[canon_key]; ok {
		if loader.visit_state[canon_key] == 0 {
			resolve_package_imports(loader, existing)
		}
		return existing
	}

	unit := new(PackageUnit, arena)
	unit.canon_key = canon_key
	unit.is_root = false
	unit.files = make([dynamic]LoadedFile, 0, arena)

	if is_dir_pkg {
		unit.dir_path = canon_key
		st_files := list_st_files_in_dir(canon_key, arena)
		if len(st_files) == 0 {
			fmt.eprintfln("%s:%d: Imported directory '%s' contains no .st files", importer_file, imp.Line, canon_key)
			os.exit(1)
		}
		pkg_name := ""
		for fp in st_files {
			prog := parser.parse_file(fp, arena)
			if prog.PackageName == "" {
				fmt.eprintfln("%s:1:1: Imported file in '%s' must declare 'package <name>'", fp, canon_key)
				os.exit(1)
			}
			if pkg_name == "" {
				pkg_name = prog.PackageName
			} else if pkg_name != prog.PackageName {
				fmt.eprintfln(
					"%s:1:1: Conflicting package declaration '%s' (expected '%s' in '%s')",
					fp, prog.PackageName, pkg_name, canon_key,
				)
				os.exit(1)
			}
			append(&unit.files, LoadedFile{
				prog = prog,
				imports = FileImports{
					aliases    = make(map[string]string, allocator = arena),
					using_pkgs = make([dynamic]string, 0, arena),
				},
			})
		}
		unit.declared_pkg = pkg_name
	} else {
		unit.dir_path = path_dir(canon_key, arena)
		prog := parser.parse_file(canon_key, arena)
		if prog.PackageName == "" {
			fmt.eprintfln("%s:1:1: Imported file must declare 'package <name>'", canon_key)
			os.exit(1)
		}
		unit.declared_pkg = prog.PackageName
		append(&unit.files, LoadedFile{
			prog = prog,
			imports = FileImports{
				aliases    = make(map[string]string, allocator = arena),
				using_pkgs = make([dynamic]string, 0, arena),
			},
		})
	}

	idx := loader.pkg_counter
	loader.pkg_counter += 1
	unit.id = fmt.aprintf("pkg$%d$%s", idx, unit.declared_pkg, allocator = arena)
	loader.by_key[canon_key] = unit

	resolve_package_imports(loader, unit)
	return unit
}

resolve_package_imports :: proc(loader: ^PackageLoader, unit: ^PackageUnit) {
	loader.visit_state[unit.canon_key] = 1
	for &lf in unit.files {
		fp := lf.prog.Filepath if lf.prog.Filepath != "" else "<input>"
		for imp in lf.prog.Imports {
			dep := load_or_get_imported_package(loader, fp, unit.dir_path, imp)
			local_alias := imp.Alias if imp.Alias != "" else dep.declared_pkg
			lf.imports.aliases[local_alias] = dep.id
			if imp.IsUsing && !slice.contains(lf.imports.using_pkgs[:], dep.id) {
				append(&lf.imports.using_pkgs, dep.id)
			}
		}
	}
	loader.visit_state[unit.canon_key] = 2
	append(&loader.topo_order, unit)
}
