package lsp

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"

// ============================================================================
// JSON-RPC 2.0 Content-Length Framed Transport & Envelope Writers
// ============================================================================

TransportMode :: enum {
	Stdio,
	Memory,
}

Transport :: struct {
	mode:       TransportMode,
	in_handle:  ^os.File,
	out_handle: ^os.File,
	// Buffered reader ring/buffer for `in_handle` or `mem_input`
	read_buf:   [dynamic]u8,
	read_pos:   int,
	eof:        bool,
	// Memory-mode output capture (used by automated tests)
	mem_output: [dynamic]u8,
}

make_stdio_transport :: proc() -> Transport {
	return Transport{
		mode       = .Stdio,
		in_handle  = os.stdin,
		out_handle = os.stdout,
		read_buf   = make([dynamic]u8, 0, 8192),
	}
}

make_memory_transport :: proc(input: string) -> Transport {
	t := Transport{
		mode       = .Memory,
		read_buf   = make([dynamic]u8, len(input)),
		mem_output = make([dynamic]u8, 0, 4096),
	}
	copy(t.read_buf[:], transmute([]u8)input)
	return t
}

destroy_transport :: proc(t: ^Transport) {
	delete(t.read_buf)
	if t.mem_output != nil {
		delete(t.mem_output)
	}
}

transport_fill_more :: proc(t: ^Transport) -> bool {
	if t.mode == .Memory || t.eof {
		t.eof = true
		return false
	}
	// Compact already-consumed prefix when large
	if t.read_pos > 4096 && t.read_pos == len(t.read_buf) {
		clear(&t.read_buf)
		t.read_pos = 0
	} else if t.read_pos > 65536 {
		rem := len(t.read_buf) - t.read_pos
		copy(t.read_buf[:rem], t.read_buf[t.read_pos:])
		resize(&t.read_buf, rem)
		t.read_pos = 0
	}

	tmp: [4096]u8
	n, err := os.read(t.in_handle, tmp[:])
	if n <= 0 || err != nil {
		t.eof = true
		return false
	}
	append(&t.read_buf, ..tmp[:n])
	return true
}

transport_read_line :: proc(t: ^Transport, alloc: mem.Allocator) -> (string, bool) {
	for {
		for idx := t.read_pos; idx < len(t.read_buf); idx += 1 {
			if t.read_buf[idx] == '\n' {
				line_bytes := t.read_buf[t.read_pos:idx]
				if len(line_bytes) > 0 && line_bytes[len(line_bytes) - 1] == '\r' {
					line_bytes = line_bytes[:len(line_bytes) - 1]
				}
				t.read_pos = idx + 1
				return strings.clone(string(line_bytes), alloc), true
			}
		}
		if !transport_fill_more(t) {
			return "", false
		}
	}
}

transport_read_exact :: proc(t: ^Transport, count: int, alloc: mem.Allocator) -> ([]u8, bool) {
	if count == 0 {
		return nil, true
	}
	for len(t.read_buf) - t.read_pos < count {
		if !transport_fill_more(t) {
			return nil, false
		}
	}
	out := make([]u8, count, alloc)
	copy(out, t.read_buf[t.read_pos : t.read_pos + count])
	t.read_pos += count
	return out, true
}

// Reads one Content-Length framed JSON-RPC message and parses its JSON payload in `alloc`.
read_rpc_message :: proc(t: ^Transport, alloc: mem.Allocator) -> (json.Value, bool) {
	content_length := -1
	saw_header := false

	for {
		line, ok := transport_read_line(t, alloc)
		if !ok {
			return nil, false
		}
		if len(line) == 0 {
			if saw_header {
				break
			}
			continue
		}
		saw_header = true
		if colon := strings.index_byte(line, ':'); colon > 0 {
			hname := strings.trim_space(line[:colon])
			hval := strings.trim_space(line[colon + 1:])
			if strings.equal_fold(hname, "Content-Length") {
				if parsed, ok_n := strconv.parse_int(hval, 10); ok_n && parsed >= 0 {
					content_length = parsed
				}
			}
		}
	}

	if content_length < 0 {
		return nil, false
	}

	body, ok_body := transport_read_exact(t, content_length, alloc)
	if !ok_body {
		return nil, false
	}

	val, jerr := json.parse(body, allocator = alloc)
	if jerr != .None {
		return nil, false
	}
	return val, true
}

write_all_handle :: proc(h: ^os.File, data: []u8) -> bool {
	written := 0
	for written < len(data) {
		n, err := os.write(h, data[written:])
		if err != nil || n <= 0 {
			return false
		}
		written += n
	}
	return true
}

// Writes a JSON payload wrapped in `Content-Length: <N>\r\n\r\n` framing.
write_rpc_payload :: proc(t: ^Transport, json_body: string) -> bool {
	header := fmt.tprintf("Content-Length: %d\r\n\r\n", len(json_body))
	switch t.mode {
	case .Stdio:
		if !write_all_handle(t.out_handle, transmute([]u8)header) do return false
		return write_all_handle(t.out_handle, transmute([]u8)json_body)
	case .Memory:
		append(&t.mem_output, ..transmute([]u8)header)
		append(&t.mem_output, ..transmute([]u8)json_body)
		return true
	}
	return false
}

// Helper for tests: parses all framed JSON-RPC messages captured in `t.mem_output`.
parse_captured_rpc_messages :: proc(t: ^Transport, alloc: mem.Allocator) -> []json.Value {
	reader := Transport{
		mode     = .Memory,
		read_buf = make([dynamic]u8, len(t.mem_output), alloc),
	}
	copy(reader.read_buf[:], t.mem_output[:])
	msgs := make([dynamic]json.Value, 0, alloc)
	for {
		m, ok := read_rpc_message(&reader, alloc)
		if !ok do break
		append(&msgs, m)
	}
	return msgs[:]
}

RpcIdKind :: enum {
	None,
	Null,
	Int,
	Str,
}

RpcId :: struct {
	kind:    RpcIdKind,
	int_val: i64,
	str_val: string,
}

extract_rpc_id :: proc(obj: json.Object) -> RpcId {
	v, exists := obj["id"]
	if !exists {
		return RpcId{kind = .None}
	}
	#partial switch val in v {
	case json.Null:
		return RpcId{kind = .Null}
	case json.Integer:
		return RpcId{kind = .Int, int_val = i64(val)}
	case json.Float:
		return RpcId{kind = .Int, int_val = i64(val)}
	case json.String:
		return RpcId{kind = .Str, str_val = string(val)}
	}
	return RpcId{kind = .Null}
}

write_rpc_id :: proc(b: ^strings.Builder, id: RpcId) {
	switch id.kind {
	case .None, .Null:
		strings.write_string(b, "null")
	case .Int:
		strings.write_i64(b, id.int_val)
	case .Str:
		write_json_escaped_string(b, id.str_val)
	}
}

send_rpc_result :: proc(t: ^Transport, id: RpcId, result_json: string, alloc: mem.Allocator) -> bool {
	b := strings.builder_make(alloc)
	strings.write_string(&b, "{\"jsonrpc\":\"2.0\",\"id\":")
	write_rpc_id(&b, id)
	strings.write_string(&b, ",\"result\":")
	strings.write_string(&b, result_json if len(result_json) > 0 else "null")
	strings.write_byte(&b, '}')
	return write_rpc_payload(t, strings.to_string(b))
}

send_rpc_error :: proc(t: ^Transport, id: RpcId, code: int, message: string, alloc: mem.Allocator) -> bool {
	b := strings.builder_make(alloc)
	strings.write_string(&b, "{\"jsonrpc\":\"2.0\",\"id\":")
	write_rpc_id(&b, id)
	strings.write_string(&b, ",\"error\":{\"code\":")
	strings.write_int(&b, code)
	strings.write_string(&b, ",\"message\":")
	write_json_escaped_string(&b, message)
	strings.write_string(&b, "}}")
	return write_rpc_payload(t, strings.to_string(b))
}

send_rpc_notification :: proc(t: ^Transport, method: string, params_json: string, alloc: mem.Allocator) -> bool {
	b := strings.builder_make(alloc)
	strings.write_string(&b, "{\"jsonrpc\":\"2.0\",\"method\":")
	write_json_escaped_string(&b, method)
	strings.write_string(&b, ",\"params\":")
	strings.write_string(&b, params_json)
	strings.write_byte(&b, '}')
	return write_rpc_payload(t, strings.to_string(b))
}
