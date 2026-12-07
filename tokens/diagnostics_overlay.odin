package tokens

import "base:builtin"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

DiagnosticSeverity :: enum {
	Error   = 1,
	Warning = 2,
	Info    = 3,
	Hint    = 4,
}

CapturedDiagnostic :: struct {
	filepath:    string,
	line:        int,
	col:         int,
	byte_offset: int,
	byte_len:    int,
	severity:    DiagnosticSeverity,
	message:     string,
}

@(thread_local) diagnostic_capture_enabled: bool
@(thread_local) diagnostic_arena: mem.Allocator
@(thread_local) captured_diagnostics: [dynamic]CapturedDiagnostic
@(thread_local) lex_aborted: bool

// Persistent editor overlay: canonical filepath -> unsaved UTF-8 buffer contents.
// Managed with `context.allocator` by the LSP server across requests.
@(thread_local) source_overlay: map[string]string
@(thread_local) workspace_root_override: string

// Per-capture-pass cache of all source files read (overlay + disk), allocated in `diagnostic_arena`.
@(thread_local) captured_sources: map[string]string

MAX_CAPTURED_DIAGNOSTICS :: 200

normalize_overlay_path :: proc(p: string, alloc: mem.Allocator) -> string {
	if len(p) == 0 {
		return ""
	}
	norm := p
	if strings.index_byte(norm, '\\') >= 0 {
		b := strings.builder_make(alloc)
		for i in 0 ..< len(norm) {
			ch := norm[i]
			strings.write_byte(&b, '/' if ch == '\\' else ch)
		}
		norm = strings.to_string(b)
	}

	has_drive := len(norm) >= 2 && norm[1] == ':' &&
		((norm[0] >= 'a' && norm[0] <= 'z') || (norm[0] >= 'A' && norm[0] <= 'Z'))
	is_abs := (len(norm) > 0 && norm[0] == '/') || has_drive

	full := norm
	if !is_abs && norm != "<input>" {
		base := workspace_root_override
		if base == "" {
			if cwd, err := os.get_working_directory(alloc); err == nil {
				base = cwd
			}
		}
		if base != "" {
			full = fmt.aprintf("%s/%s", base, norm, allocator = alloc)
			is_abs = (len(full) > 0 && full[0] == '/') ||
				(len(full) >= 2 && full[1] == ':')
		}
	}

	drive := ""
	rest := full
	if len(rest) >= 2 && rest[1] == ':' {
		drive = rest[:2]
		rest = rest[2:]
	}
	parts := strings.split(rest, "/", alloc)
	stack := make([dynamic]string, 0, len(parts), alloc)
	for seg in parts {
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
	out := strings.builder_make(alloc)
	if drive != "" {
		strings.write_string(&out, drive)
	}
	if is_abs {
		strings.write_byte(&out, '/')
	}
	for seg, idx in stack {
		if idx > 0 {
			strings.write_byte(&out, '/')
		}
		strings.write_string(&out, seg)
	}
	return strings.to_string(out)
}

set_workspace_root_override :: proc(root_path: string) {
	if workspace_root_override != "" {
		delete(workspace_root_override)
		workspace_root_override = ""
	}
	if root_path != "" {
		norm := normalize_overlay_path(root_path, context.temp_allocator)
		workspace_root_override = strings.clone(norm)
	}
}

get_workspace_root_override :: proc() -> string {
	return workspace_root_override
}

set_source_overlay :: proc(filepath: string, content: string) {
	if source_overlay == nil {
		source_overlay = make(map[string]string)
	}
	canon := normalize_overlay_path(filepath, context.temp_allocator)
	if old_val, exists := source_overlay[canon]; exists {
		delete(old_val)
		source_overlay[canon] = strings.clone(content)
	} else {
		source_overlay[strings.clone(canon)] = strings.clone(content)
	}
}

remove_source_overlay :: proc(filepath: string) {
	if source_overlay == nil {
		return
	}
	canon := normalize_overlay_path(filepath, context.temp_allocator)
	if key, val, ok := map_entry_for_delete(&source_overlay, canon); ok {
		delete_key(&source_overlay, canon)
		delete(key)
		delete(val)
	}
}

map_entry_for_delete :: proc(m: ^map[string]string, target: string) -> (string, string, bool) {
	for k, v in m^ {
		if k == target {
			return k, v, true
		}
	}
	return "", "", false
}

clear_source_overlay :: proc() {
	if source_overlay != nil {
		for k, v in source_overlay {
			delete(k)
			delete(v)
		}
		delete(source_overlay)
		source_overlay = nil
	}
	if workspace_root_override != "" {
		delete(workspace_root_override)
		workspace_root_override = ""
	}
}

lookup_source_overlay :: proc(filepath: string) -> (string, bool) {
	if len(source_overlay) == 0 || filepath == "" || filepath == "<input>" {
		return "", false
	}
	if v, ok := source_overlay[filepath]; ok {
		return v, true
	}
	canon := normalize_overlay_path(filepath, context.temp_allocator)
	if v, ok := source_overlay[canon]; ok {
		return v, true
	}
	return "", false
}

source_file_exists :: proc(filepath: string) -> bool {
	if _, ok := lookup_source_overlay(filepath); ok {
		return true
	}
	return os.exists(filepath) && !os.is_dir(filepath)
}

read_source_file :: proc(filepath: string, alloc: mem.Allocator) -> (string, bool) {
	if overlay_text, ok := lookup_source_overlay(filepath); ok {
		cloned := strings.clone(overlay_text, alloc)
		if diagnostic_capture_enabled && captured_sources != nil {
			canon := normalize_overlay_path(filepath, diagnostic_arena)
			if _, seen := captured_sources[canon]; !seen {
				captured_sources[canon] = strings.clone(overlay_text, diagnostic_arena)
			}
		}
		return cloned, true
	}
	data, err := os.read_entire_file(filepath, alloc)
	if err != nil {
		return "", false
	}
	src := string(data)
	if diagnostic_capture_enabled && captured_sources != nil {
		canon := normalize_overlay_path(filepath, diagnostic_arena)
		if _, seen := captured_sources[canon]; !seen {
			captured_sources[canon] = strings.clone(src, diagnostic_arena)
		}
	}
	return src, true
}

begin_diagnostic_capture :: proc(arena: mem.Allocator) {
	diagnostic_capture_enabled = true
	diagnostic_arena = arena
	captured_diagnostics = make([dynamic]CapturedDiagnostic, 0, arena)
	captured_sources = make(map[string]string, allocator = arena)
	lex_aborted = false
}

end_diagnostic_capture :: proc() {
	diagnostic_capture_enabled = false
	lex_aborted = false
	captured_diagnostics = nil
	captured_sources = nil
}

is_diagnostic_capture_mode :: proc() -> bool {
	return diagnostic_capture_enabled
}

get_captured_diagnostics :: proc() -> []CapturedDiagnostic {
	return captured_diagnostics[:]
}

has_captured_diagnostics :: proc() -> bool {
	return len(captured_diagnostics) > 0
}

get_captured_sources :: proc() -> map[string]string {
	return captured_sources
}

record_diagnostic :: proc(
	filepath: string,
	line: int,
	col: int,
	msg: string,
	byte_offset: int = -1,
	byte_len: int = 0,
	severity: DiagnosticSeverity = .Error,
) {
	if !diagnostic_capture_enabled {
		return
	}
	if len(captured_diagnostics) >= MAX_CAPTURED_DIAGNOSTICS {
		return
	}
	canon := filepath
	if filepath != "" && filepath != "<input>" {
		canon = normalize_overlay_path(filepath, diagnostic_arena)
	} else {
		canon = strings.clone(filepath, diagnostic_arena)
	}
	for existing in captured_diagnostics {
		if existing.filepath == canon && existing.line == line && existing.col == col && existing.message == msg {
			return
		}
	}
	append(&captured_diagnostics, CapturedDiagnostic{
		filepath    = canon,
		line        = max(line, 1),
		col         = max(col, 1),
		byte_offset = byte_offset,
		byte_len    = max(byte_len, 0),
		severity    = severity,
		message     = strings.clone(msg, diagnostic_arena),
	})
}
