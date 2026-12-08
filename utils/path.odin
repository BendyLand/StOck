package utils

import "base:builtin"
import "core:fmt"
import "core:mem"
import "core:strings"

// ============================================================================
// Pure Allocator-Backed Lexical Path Utilities
// ============================================================================

path_normalize_slashes :: proc(p: string, alloc: mem.Allocator) -> string {
	if strings.index_byte(p, '\\') < 0 {
		return p
	}
	b := strings.builder_make(alloc)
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

is_abs_path :: proc(p: string) -> bool {
	return (len(p) > 0 && (p[0] == '/' || p[0] == '\\')) || has_windows_drive(p)
}

path_clean :: proc(p: string, alloc: mem.Allocator) -> string {
	if len(p) == 0 {
		return "."
	}
	norm := path_normalize_slashes(p, alloc)
	drive := ""
	rest := norm
	if has_windows_drive(norm) {
		drive = norm[:2]
		rest = norm[2:]
	}
	is_abs := len(rest) > 0 && rest[0] == '/'
	raw_parts := strings.split(rest, "/", alloc)
	stack := make([dynamic]string, 0, len(raw_parts), alloc)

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
			return fmt.aprintf("%s/", drive, allocator = alloc) if is_abs else drive
		}
		return "/" if is_abs else "."
	}
	b := strings.builder_make(alloc)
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

path_dir :: proc(p: string, alloc: mem.Allocator) -> string {
	cleaned := path_clean(p, alloc)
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

path_base :: proc(p: string, alloc: mem.Allocator) -> string {
	cleaned := path_clean(p, alloc)
	slash := strings.last_index_byte(cleaned, '/')
	base := cleaned if slash < 0 else cleaned[slash + 1:]
	if strings.has_suffix(base, ".st") {
		return base[:len(base) - 3]
	}
	return base
}

path_join :: proc(a, b: string, alloc: mem.Allocator) -> string {
	if a == "" || a == "." {
		return path_clean(b, alloc)
	}
	if is_abs_path(b) {
		return path_clean(b, alloc)
	}
	joined := fmt.aprintf("%s/%s", a, b, allocator = alloc)
	return path_clean(joined, alloc)
}
