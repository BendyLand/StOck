package lsp

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"

import tok "../tokens"

// ============================================================================
// JSON Escaping, Typed JSON Accessors & File URI <-> Canonical Path Codec
// ============================================================================

write_json_escaped_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		switch ch {
		case '"':
			strings.write_string(b, "\\\"")
		case '\\':
			strings.write_string(b, "\\\\")
		case '\b':
			strings.write_string(b, "\\b")
		case '\f':
			strings.write_string(b, "\\f")
		case '\n':
			strings.write_string(b, "\\n")
		case '\r':
			strings.write_string(b, "\\r")
		case '\t':
			strings.write_string(b, "\\t")
		case:
			if ch < 0x20 {
				strings.write_string(b, fmt.tprintf("\\u%04x", int(ch)))
			} else {
				strings.write_byte(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}

json_get_obj :: proc(obj: json.Object, key: string) -> (json.Object, bool) {
	if v, ok := obj[key]; ok {
		if sub, is_o := v.(json.Object); is_o {
			return sub, true
		}
	}
	return nil, false
}

json_get_arr :: proc(obj: json.Object, key: string) -> (json.Array, bool) {
	if v, ok := obj[key]; ok {
		if arr, is_a := v.(json.Array); is_a {
			return arr, true
		}
	}
	return nil, false
}

json_get_str :: proc(obj: json.Object, key: string) -> (string, bool) {
	if v, ok := obj[key]; ok {
		if s, is_s := v.(json.String); is_s {
			return string(s), true
		}
	}
	return "", false
}

json_get_int :: proc(obj: json.Object, key: string) -> (int, bool) {
	if v, ok := obj[key]; ok {
		#partial switch n in v {
		case json.Integer:
			return int(n), true
		case json.Float:
			return int(n), true
		}
	}
	return 0, false
}

json_get_bool :: proc(obj: json.Object, key: string) -> (bool, bool) {
	if v, ok := obj[key]; ok {
		if b, is_b := v.(json.Boolean); is_b {
			return bool(b), true
		}
	}
	return false, false
}

hex_digit_val :: proc(c: u8) -> (u8, bool) {
	if c >= '0' && c <= '9' do return c - '0', true
	if c >= 'a' && c <= 'f' do return c - 'a' + 10, true
	if c >= 'A' && c <= 'F' do return c - 'A' + 10, true
	return 0, false
}

percent_decode :: proc(s: string, alloc: mem.Allocator) -> string {
	if strings.index_byte(s, '%') < 0 {
		return s
	}
	b := strings.builder_make(alloc)
	i := 0
	for i < len(s) {
		if s[i] == '%' && i + 2 < len(s) {
			hi, ok1 := hex_digit_val(s[i + 1])
			lo, ok2 := hex_digit_val(s[i + 2])
			if ok1 && ok2 {
				strings.write_byte(&b, (hi << 4) | lo)
				i += 3
				continue
			}
		}
		strings.write_byte(&b, s[i])
		i += 1
	}
	return strings.to_string(b)
}

file_uri_to_path :: proc(uri: string, alloc: mem.Allocator) -> string {
	raw := uri
	if strings.has_prefix(raw, "file://") {
		raw = raw[7:]
		// Strip `localhost` authority if present (`file://localhost/path`)
		if strings.has_prefix(raw, "localhost/") {
			raw = raw[9:]
		}
	}
	decoded := percent_decode(raw, alloc)
	// Windows `file:///C:/foo` -> `/C:/foo` -> `C:/foo`
	if len(decoded) >= 3 && decoded[0] == '/' && decoded[2] == ':' &&
	   ((decoded[1] >= 'a' && decoded[1] <= 'z') || (decoded[1] >= 'A' && decoded[1] <= 'Z')) {
		decoded = decoded[1:]
	}
	return tok.normalize_overlay_path(decoded, alloc)
}

is_uri_unreserved :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') ||
	       (c >= 'A' && c <= 'Z') ||
	       (c >= '0' && c <= '9') ||
	       c == '-' || c == '.' || c == '_' || c == '~' || c == '/'
}

path_to_file_uri :: proc(filepath: string, alloc: mem.Allocator) -> string {
	canon := tok.normalize_overlay_path(filepath, alloc)
	b := strings.builder_make(alloc)
	strings.write_string(&b, "file://")
	if len(canon) == 0 || canon[0] != '/' {
		strings.write_byte(&b, '/')
	}
	hex_chars := "0123456789ABCDEF"
	for i := 0; i < len(canon); i += 1 {
		c := canon[i]
		if is_uri_unreserved(c) || (i == 1 && c == ':') {
			strings.write_byte(&b, c)
		} else {
			strings.write_byte(&b, '%')
			strings.write_byte(&b, hex_chars[(c >> 4) & 0xF])
			strings.write_byte(&b, hex_chars[c & 0xF])
		}
	}
	return strings.to_string(b)
}
