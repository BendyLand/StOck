package vm

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Built-in HTTP/1.1 Server (`Http.serve`, `Http.serveOnce`, `Http.serveListener`,
// `Http.serveAsync`), `HttpRequest`, `HttpServer`, & `HttpResponse` Builders
// (`std.http` — layered strictly above `net_http_mod.odin` & `concurrent_mod.odin`)
// ============================================================================

@(private = "file")
http_status_reason_phrase :: proc(status: int) -> string {
	switch status {
	case 200: return "OK"
	case 201: return "Created"
	case 202: return "Accepted"
	case 204: return "No Content"
	case 301: return "Moved Permanently"
	case 302: return "Found"
	case 303: return "See Other"
	case 304: return "Not Modified"
	case 307: return "Temporary Redirect"
	case 308: return "Permanent Redirect"
	case 400: return "Bad Request"
	case 401: return "Unauthorized"
	case 403: return "Forbidden"
	case 404: return "Not Found"
	case 405: return "Method Not Allowed"
	case 408: return "Request Timeout"
	case 409: return "Conflict"
	case 413: return "Content Too Large"
	case 415: return "Unsupported Media Type"
	case 422: return "Unprocessable Content"
	case 429: return "Too Many Requests"
	case 500: return "Internal Server Error"
	case 501: return "Not Implemented"
	case 502: return "Bad Gateway"
	case 503: return "Service Unavailable"
	}
	if status >= 200 && status < 300 do return "OK"
	if status >= 300 && status < 400 do return "Redirect"
	if status >= 400 && status < 500 do return "Client Error"
	return "Server Error"
}

@(private = "file")
extract_http_payload_bytes :: proc(vm: ^VM, d: types.Data, allocator: mem.Allocator) -> (raw: []u8, is_binary: bool) {
	if d.kind == string {
		s := d.value.(string)
		return transmute([]u8)s, false
	}
	if d.kind == types.ref {
		if obj, exists := heap_lookup(vm, i64(d.value.(types.ref))); exists {
			if b, is_b := obj.(^heap.Bytes); is_b {
				return b[:], true
			}
		}
	}
	if d.kind == nil {
		return nil, false
	}
	s := format_data(vm, d, allocator)
	return transmute([]u8)s, false
}

// ============================================================================
// 1. `HttpRequest` Struct & Instance Methods
// ============================================================================

alloc_http_request_struct :: proc(
	vm: ^VM,
	method: string,
	path: string,
	query: string,
	target: string,
	version: string,
	headers_map: types.Data,
	query_params_map: types.Data,
	body_raw: []u8,
	remote_addr: string,
	allocator: mem.Allocator,
) -> types.Data {
	st := alloc_struct_raw(vm, "HttpRequest")
	st.has_refs = true
	st.inline[0]  = {"$fields", types.Data{kind = string, value = "method,path,query,target,headers,queryParams,body,remoteAddr"}}
	st.inline[1]  = {"method", types.Data{kind = string, value = strings.clone(method, allocator)}}
	st.inline[2]  = {"path", types.Data{kind = string, value = strings.clone(path, allocator)}}
	st.inline[3]  = {"query", types.Data{kind = string, value = strings.clone(query, allocator)}}
	st.inline[4]  = {"target", types.Data{kind = string, value = strings.clone(target, allocator)}}
	st.inline[5]  = {"version", types.Data{kind = string, value = strings.clone(version, allocator)}}
	st.inline[6]  = {"headers", headers_map}
	st.inline[7]  = {"queryParams", query_params_map}
	st.inline[8]  = {"body", types.Data{kind = string, value = strings.clone_from_bytes(body_raw, allocator)}}
	st.inline[9]  = {"bodyBytes", make_bytes_from_slice(vm, body_raw)}
	st.inline[10] = {"remoteAddr", types.Data{kind = string, value = strings.clone(remote_addr, allocator)}}
	st.count = 11
	id := alloc_heap_obj(vm, st)
	return types.data(types.ref(id), nil)
}

handle_http_request_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	st: ^heap.Struct,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> (bool, bool) {
	if arity == 0 {
		if method_name == "json" {
			_ = pop(vm, allocator)
			bd, _ := heap.struct_get(st, "body")
			jval, err_m, ok := parse_json_document(vm, utils.to_string(bd.value), allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_m}))
			} else {
				push(vm, alloc_ok_variant(vm, jval))
			}
			return false, true
		}
		if fval, has_f := heap.struct_get(st, method_name); has_f {
			_ = pop(vm, allocator)
			push(vm, fval)
			return false, true
		}
		return false, false
	}

	if arity == 1 {
		switch method_name {
		case "header":
			key_arg := pop(vm, allocator)
			_ = pop(vm, allocator)
			k_low := strings.to_lower(strings.trim_space(utils.to_string(key_arg.value)), allocator)
			hd, _ := heap.struct_get(st, "headers")
			if hm, is_hm := heap_at(vm, i64(hd.value.(types.ref))).(^heap.Map); is_hm {
				if hv, ok_h := map_get_opt(vm, hm, types.Data{kind = string, value = k_low}); ok_h {
					push(vm, alloc_some_variant(vm, hv))
					return false, true
				}
			}
			push(vm, alloc_none_variant(vm))
			return false, true
		case "queryParam", "param":
			key_arg := pop(vm, allocator)
			_ = pop(vm, allocator)
			k := utils.to_string(key_arg.value)
			qd, _ := heap.struct_get(st, "queryParams")
			if qm, is_qm := heap_at(vm, i64(qd.value.(types.ref))).(^heap.Map); is_qm {
				if qv, ok_q := map_get_opt(vm, qm, types.Data{kind = string, value = k}); ok_q {
					push(vm, alloc_some_variant(vm, qv))
					return false, true
				}
			}
			push(vm, alloc_none_variant(vm))
			return false, true
		}
	}

	fmt.eprintfln("Unknown HttpRequest method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 2. `HttpResponse` Companion Constructors & Fluent Instance Builders
// ============================================================================

@(private = "file")
build_http_response_with_headers :: proc(
	vm: ^VM,
	status: int,
	body_raw: []u8,
	base_headers: types.Data,
	content_type: string,
	allocator: mem.Allocator,
) -> types.Data {
	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)

	hm, href := alloc_map_obj(vm, false)
	gc_push_root(vm, href)

	has_ct := false
	if base_headers.kind == types.ref {
		if in_m, is_m := heap_at(vm, i64(base_headers.value.(types.ref))).(^heap.Map); is_m {
			for e in in_m.entries {
				if !e.active do continue
				k_str := e.key.value.(string) if e.key.kind == string else format_data(vm, e.key, allocator)
				v_str := e.value.value.(string) if e.value.kind == string else format_data(vm, e.value, allocator)
				k_low := strings.to_lower(strings.trim_space(k_str), allocator)
				if k_low == "content-type" do has_ct = true
				_, _ = map_put_internal(vm, hm, types.Data{kind = string, value = k_low}, types.Data{kind = string, value = strings.clone(v_str, allocator)})
			}
		}
	}
	if !has_ct && len(content_type) > 0 {
		_, _ = map_put_internal(vm, hm, types.Data{kind = string, value = "content-type"}, types.Data{kind = string, value = strings.clone(content_type, allocator)})
	}
	return alloc_http_response_struct(vm, status, http_status_reason_phrase(status), "", href, body_raw, allocator)
}

handle_http_response_module_get_member :: proc(vm: ^VM, member: string) -> bool {
	if member == "toString" {
		push(vm, types.Data{kind = string, value = "HttpResponse"})
		return false
	}
	fmt.eprintfln("Unknown HttpResponse companion member '%s'", member)
	vm_fatal_exit(vm)
}

handle_http_response_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 && method_name == "toString" {
		push(vm, types.Data{kind = string, value = "HttpResponse"})
		return false
	}

	switch method_name {
	case "apply", "of":
		// `HttpResponse(status = 200, body = "", headers = Map.empty, contentType = "")`
		if arity <= 4 {
			status := int(utils.to_int(args[0].value)) if arity >= 1 else 200
			body_raw: []u8 = nil
			is_bin := false
			if arity >= 2 {
				body_raw, is_bin = extract_http_payload_bytes(vm, args[1], allocator)
			}
			hdrs := args[2] if arity >= 3 else types.Data{}
			def_ct := "application/octet-stream" if is_bin else ("text/plain; charset=utf-8" if len(body_raw) > 0 else "")
			ct := utils.to_string(args[3].value) if arity == 4 else def_ct
			push(vm, build_http_response_with_headers(vm, status, body_raw, hdrs, ct, allocator))
			return false
		}
	case "ok":
		// `HttpResponse.ok(body = "", contentType = "text/plain; charset=utf-8")`
		if arity <= 2 {
			body_raw: []u8 = nil
			is_bin := false
			if arity >= 1 {
				body_raw, is_bin = extract_http_payload_bytes(vm, args[0], allocator)
			}
			def_ct := "application/octet-stream" if is_bin else "text/plain; charset=utf-8"
			ct := utils.to_string(args[1].value) if arity == 2 else def_ct
			push(vm, build_http_response_with_headers(vm, 200, body_raw, types.Data{}, ct, allocator))
			return false
		}
	case "text":
		// `HttpResponse.text(body, status = 200)`
		if arity == 1 || arity == 2 {
			body_raw, _ := extract_http_payload_bytes(vm, args[0], allocator)
			status := int(utils.to_int(args[1].value)) if arity == 2 else 200
			push(vm, build_http_response_with_headers(vm, status, body_raw, types.Data{}, "text/plain; charset=utf-8", allocator))
			return false
		}
	case "html":
		// `HttpResponse.html(body, status = 200)`
		if arity == 1 || arity == 2 {
			body_raw, _ := extract_http_payload_bytes(vm, args[0], allocator)
			status := int(utils.to_int(args[1].value)) if arity == 2 else 200
			push(vm, build_http_response_with_headers(vm, status, body_raw, types.Data{}, "text/html; charset=utf-8", allocator))
			return false
		}
	case "bytes":
		// `HttpResponse.bytes(data, contentType = "application/octet-stream", status = 200)`
		if arity >= 1 && arity <= 3 {
			body_raw, _ := extract_http_payload_bytes(vm, args[0], allocator)
			ct := utils.to_string(args[1].value) if arity >= 2 else "application/octet-stream"
			status := int(utils.to_int(args[2].value)) if arity == 3 else 200
			push(vm, build_http_response_with_headers(vm, status, body_raw, types.Data{}, ct, allocator))
			return false
		}
	case "json":
		// `HttpResponse.json(value, status = 200)`
		if arity == 1 || arity == 2 {
			jstr := json_stringify(vm, args[0], 0, allocator)
			status := int(utils.to_int(args[1].value)) if arity == 2 else 200
			push(vm, build_http_response_with_headers(vm, status, transmute([]u8)jstr, types.Data{}, "application/json", allocator))
			return false
		}
	case "status":
		// `HttpResponse.status(code, body = "")`
		if arity == 1 || arity == 2 {
			status := int(utils.to_int(args[0].value))
			body_raw: []u8 = nil
			if arity == 2 {
				body_raw, _ = extract_http_payload_bytes(vm, args[1], allocator)
			}
			ct := "text/plain; charset=utf-8" if len(body_raw) > 0 else ""
			push(vm, build_http_response_with_headers(vm, status, body_raw, types.Data{}, ct, allocator))
			return false
		}
	case "notFound":
		if arity <= 1 {
			msg := utils.to_string(args[0].value) if arity == 1 else "Not Found"
			push(vm, build_http_response_with_headers(vm, 404, transmute([]u8)msg, types.Data{}, "text/plain; charset=utf-8", allocator))
			return false
		}
	case "badRequest":
		if arity <= 1 {
			msg := utils.to_string(args[0].value) if arity == 1 else "Bad Request"
			push(vm, build_http_response_with_headers(vm, 400, transmute([]u8)msg, types.Data{}, "text/plain; charset=utf-8", allocator))
			return false
		}
	case "redirect":
		if arity == 1 || arity == 2 {
			loc := utils.to_string(args[0].value)
			status := int(utils.to_int(args[1].value)) if arity == 2 else 302
			rm := gc_mark_root_point(vm)
			hm, href := alloc_map_obj(vm, false)
			gc_push_root(vm, href)
			_, _ = map_put_internal(vm, hm, types.Data{kind = string, value = "location"}, types.Data{kind = string, value = strings.clone(loc, allocator)})
			resp := alloc_http_response_struct(vm, status, http_status_reason_phrase(status), "", href, nil, allocator)
			gc_restore_roots(vm, rm)
			push(vm, resp)
			return false
		}
	}

	fmt.eprintfln("Unknown HttpResponse companion method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

try_handle_http_response_builder_invoke :: proc(
	vm: ^VM,
	st: ^heap.Struct,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> (bool, bool) {
	if (method_name == "withHeader" && arity == 2) ||
	   ((method_name == "withHeaders" || method_name == "withStatus" || method_name == "withContentType") && arity == 1) {
		args_buf: [8]types.Data
		_, args := pop_call_args(vm, arity, &args_buf, allocator)

		sd, _ := heap.struct_get(st, "status")
		ud, _ := heap.struct_get(st, "url")
		hd, _ := heap.struct_get(st, "headers")
		bd, _ := heap.struct_get(st, "bodyBytes")

		new_status := int(utils.to_int(sd.value))
		url_str := utils.to_string(ud.value)
		body_raw: []u8 = nil
		if bd.kind == types.ref {
			if bobj, is_b := heap_at(vm, i64(bd.value.(types.ref))).(^heap.Bytes); is_b {
				body_raw = bobj[:]
			}
		}

		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)
		hm, href := alloc_map_obj(vm, false)
		gc_push_root(vm, href)

		if hd.kind == types.ref {
			if old_m, is_m := heap_at(vm, i64(hd.value.(types.ref))).(^heap.Map); is_m {
				for e in old_m.entries {
					if e.active {
						_, _ = map_put_internal(vm, hm, e.key, e.value)
					}
				}
			}
		}

		switch method_name {
		case "withHeader":
			k_low := strings.to_lower(strings.trim_space(utils.to_string(args[0].value)), allocator)
			v_str := strings.clone(utils.to_string(args[1].value), allocator)
			_, _ = map_put_internal(vm, hm, types.Data{kind = string, value = k_low}, types.Data{kind = string, value = v_str})
		case "withHeaders":
			if args[0].kind == types.ref {
				if extra_m, is_em := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.Map); is_em {
					for e in extra_m.entries {
						if !e.active do continue
						k_low := strings.to_lower(strings.trim_space(format_data(vm, e.key, allocator)), allocator)
						v_str := strings.clone(format_data(vm, e.value, allocator), allocator)
						_, _ = map_put_internal(vm, hm, types.Data{kind = string, value = k_low}, types.Data{kind = string, value = v_str})
					}
				}
			}
		case "withStatus":
			new_status = int(utils.to_int(args[0].value))
		case "withContentType":
			v_str := strings.clone(utils.to_string(args[0].value), allocator)
			_, _ = map_put_internal(vm, hm, types.Data{kind = string, value = "content-type"}, types.Data{kind = string, value = v_str})
		}

		push(vm, alloc_http_response_struct(vm, new_status, http_status_reason_phrase(new_status), url_str, href, body_raw, allocator))
		return false, true
	}
	return false, false
}

// ============================================================================
// 3. HTTP/1.1 Server Request Parsing & Wire Serialization
// ============================================================================

@(private = "file")
read_single_http_request :: proc(
	vm: ^VM,
	ns: ^heap.NetSocket,
	remote_addr: string,
	allocator: mem.Allocator,
) -> (req_val: types.Data, want_close: bool, clean_eof: bool, ok: bool) {
	req_line := ""
	for {
		line, has_l, _, ok_l := net_stream_read_line(vm, ns, allocator)
		if !ok_l {
			return types.Data{}, true, true, false
		}
		if !has_l {
			return types.Data{}, true, true, false
		}
		// RFC 9112 §2.2: ignore at least one leading empty line before request-line
		if len(strings.trim_space(line)) == 0 {
			continue
		}
		req_line = line
		break
	}

	sp1 := strings.index_byte(req_line, ' ')
	if sp1 <= 0 {
		return types.Data{}, true, false, false
	}
	method := strings.to_upper(strings.trim_space(req_line[:sp1]), allocator)
	rest := strings.trim_left_space(req_line[sp1 + 1:])
	sp2 := strings.index_byte(rest, ' ')
	raw_target := rest[:sp2] if sp2 > 0 else rest
	version := strings.trim_space(rest[sp2 + 1:]) if sp2 > 0 else "HTTP/1.1"

	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)

	hm, href := alloc_map_obj(vm, false)
	gc_push_root(vm, href)

	content_length := 0
	is_chunked := false
	content_encoding := ""
	conn_hdr := ""
	expect_continue := false

	for {
		hline, has_hl, _, ok_hl := net_stream_read_line(vm, ns, allocator)
		if !ok_hl || !has_hl || len(hline) == 0 {
			break
		}
		colon := strings.index_byte(hline, ':')
		if colon <= 0 do continue
		hk_low := strings.to_lower(strings.trim_space(hline[:colon]), allocator)
		hv := strings.trim_space(hline[colon + 1:])

		if prev_v, has_prev := map_get_opt(vm, hm, types.Data{kind = string, value = hk_low}); has_prev {
			combined := fmt.aprintf("%s, %s", utils.to_string(prev_v.value), hv, allocator = allocator)
			_, _ = map_put_internal(vm, hm, types.Data{kind = string, value = hk_low}, types.Data{kind = string, value = combined})
		} else {
			_, _ = map_put_internal(vm, hm, types.Data{kind = string, value = hk_low}, types.Data{kind = string, value = strings.clone(hv, allocator)})
		}

		switch hk_low {
		case "content-length":
			if cl, ok_cl := strconv.parse_int(hv, 10); ok_cl && cl >= 0 {
				content_length = cl
			}
		case "transfer-encoding":
			if strings.contains(strings.to_lower(hv, allocator), "chunked") {
				is_chunked = true
			}
		case "content-encoding":
			content_encoding = hv
		case "connection":
			conn_hdr = strings.to_lower(hv, allocator)
		case "expect":
			if strings.contains(strings.to_lower(hv, allocator), "100-continue") {
				expect_continue = true
			}
		}
	}

	if expect_continue {
		_, _, _ = net_stream_write_all(vm, ns, transmute([]u8)string("HTTP/1.1 100 Continue\r\n\r\n"), allocator)
	}

	body_raw: []u8 = nil
	if is_chunked {
		b_data, _, ok_b := read_http_chunked_body(vm, ns, allocator)
		if !ok_b do return types.Data{}, true, false, false
		body_raw = b_data
	} else if content_length > 0 {
		if content_length > 67_108_864 {
			return types.Data{}, true, false, false
		}
		b_data, _, ok_b := net_stream_read_exact(vm, ns, content_length, allocator)
		if !ok_b do return types.Data{}, true, false, false
		body_raw = b_data
	}

	if len(body_raw) > 0 && len(content_encoding) > 0 {
		ce_low := strings.to_lower(strings.trim_space(content_encoding), allocator)
		if ce_low == "gzip" || ce_low == "x-gzip" {
			if dec, _, ok_d := decompress_gzip_raw(body_raw, allocator); ok_d {
				body_raw = dec
			}
		} else if ce_low == "deflate" {
			if dec, _, ok_d := decompress_zlib_or_deflate_raw(body_raw, allocator); ok_d {
				body_raw = dec
			}
		}
	}

	raw_path := raw_target
	query := ""
	if q_idx := strings.index_byte(raw_target, '?'); q_idx >= 0 {
		raw_path = raw_target[:q_idx]
		query = raw_target[q_idx + 1:]
	}
	if dec_p, _, ok_dp := url_percent_decode(raw_path, false, allocator); ok_dp {
		raw_path = dec_p
	}
	if len(raw_path) == 0 {
		raw_path = "/"
	}

	qmap, _, ok_qm := url_decode_query_to_map(vm, query, allocator)
	if !ok_qm {
		_, qmap = alloc_map_obj(vm, false)
	}
	gc_push_root(vm, qmap)

	close_conn := strings.contains(conn_hdr, "close") || (version == "HTTP/1.0" && !strings.contains(conn_hdr, "keep-alive"))
	req := alloc_http_request_struct(vm, method, raw_path, query, raw_target, version, href, qmap, body_raw, remote_addr, allocator)
	return req, close_conn, false, true
}

@(private = "file")
write_http_server_response :: proc(
	vm: ^VM,
	ns: ^heap.NetSocket,
	req_method: string,
	resp_val: types.Data,
	close_conn: bool,
	allocator: mem.Allocator,
) -> bool {
	status := 200
	reason := "OK"
	body_raw: []u8 = nil
	headers_map: ^heap.Map = nil

	if resp_val.kind == types.ref {
		obj := heap_at(vm, i64(resp_val.value.(types.ref)))
		if st, is_st := obj.(^heap.Struct); is_st && st.type_name == "HttpResponse" {
			if sd, ok_s := heap.struct_get(st, "status"); ok_s {
				status = int(utils.to_int(sd.value))
			}
			if std, ok_st := heap.struct_get(st, "statusText"); ok_st && len(utils.to_string(std.value)) > 0 {
				reason = utils.to_string(std.value)
			} else {
				reason = http_status_reason_phrase(status)
			}
			if hd, ok_h := heap.struct_get(st, "headers"); ok_h && hd.kind == types.ref {
				headers_map, _ = heap_at(vm, i64(hd.value.(types.ref))).(^heap.Map)
			}
			if bd, ok_b := heap.struct_get(st, "bodyBytes"); ok_b && bd.kind == types.ref {
				if bobj, is_b := heap_at(vm, i64(bd.value.(types.ref))).(^heap.Bytes); is_b {
					body_raw = bobj[:]
				}
			} else if bsd, ok_bs := heap.struct_get(st, "body"); ok_bs {
				s := utils.to_string(bsd.value)
				body_raw = transmute([]u8)s
			}
		} else if bobj, is_b := obj.(^heap.Bytes); is_b {
			body_raw = bobj[:]
		} else {
			jstr := json_stringify(vm, resp_val, 0, allocator)
			body_raw = transmute([]u8)jstr
		}
	} else if resp_val.kind == string {
		s := resp_val.value.(string)
		body_raw = transmute([]u8)s
	} else if resp_val.kind != nil {
		s := format_data(vm, resp_val, allocator)
		body_raw = transmute([]u8)s
	}

	wire := strings.builder_make(allocator)
	fmt.sbprintf(&wire, "HTTP/1.1 %d %s\r\n", status, reason)

	has_ct := false
	has_cl := false
	has_conn := false
	client_requested_close := close_conn

	if headers_map != nil {
		for e in headers_map.entries {
			if !e.active do continue
			hk := e.key.value.(string) if e.key.kind == string else format_data(vm, e.key, allocator)
			hv := e.value.value.(string) if e.value.kind == string else format_data(vm, e.value, allocator)
			if strings.equal_fold(hk, "content-type") do has_ct = true
			if strings.equal_fold(hk, "content-length") do has_cl = true
			if strings.equal_fold(hk, "connection") {
				has_conn = true
				if strings.contains(strings.to_lower(hv, allocator), "close") {
					client_requested_close = true
				}
			}
			fmt.sbprintf(&wire, "%s: %s\r\n", hk, hv)
		}
	}

	if !has_ct && len(body_raw) > 0 && status != 204 && status != 304 {
		strings.write_string(&wire, "Content-Type: text/plain; charset=utf-8\r\n")
	}
	if !has_cl && status != 204 && status != 304 {
		fmt.sbprintf(&wire, "Content-Length: %d\r\n", len(body_raw))
	}
	if !has_conn {
		strings.write_string(&wire, "Connection: close\r\n" if client_requested_close else "Connection: keep-alive\r\n")
	}
	strings.write_string(&wire, "\r\n")

	head_str := strings.to_string(wire)
	_, _, ok_w1 := net_stream_write_all(vm, ns, transmute([]u8)head_str, allocator)
	if !ok_w1 do return false
	if req_method != "HEAD" && status != 204 && status != 304 && len(body_raw) > 0 {
		_, _, ok_w2 := net_stream_write_all(vm, ns, body_raw, allocator)
		if !ok_w2 do return false
	}
	return !client_requested_close
}

@(private = "file")
serve_http_client_socket :: proc(
	vm: ^VM,
	client_sock: net.TCP_Socket,
	peer_ep: net.Endpoint,
	handler_fn: types.Data,
	remaining_budget: int, // <= 0 means unlimited on this connection
	stop_flag: ^bool,
	allocator: mem.Allocator,
) -> int {
	_ = net.set_option(client_sock, .TCP_Nodelay, true)
	_ = net.set_option(client_sock, .Receive_Timeout, 15 * time.Second)
	_ = net.set_option(client_sock, .Send_Timeout, 15 * time.Second)

	local_ep, _ := net.bound_endpoint(client_sock)
	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)

	ns, sref := alloc_net_socket_obj(vm, .TcpStream, i64(net.Socket(client_sock)), local_ep, peer_ep)
	gc_push_root(vm, sref)
	gc_push_root(vm, handler_fn)
	defer net_socket_cleanup(ns)

	remote_str := net.endpoint_to_string(peer_ep, allocator) if peer_ep.address != nil else ""
	served := 0

	for {
		if stop_flag != nil && intrinsics.atomic_load_explicit(stop_flag, .Acquire) {
			break
		}
		if remaining_budget > 0 && served >= remaining_budget {
			break
		}
		req_rm := gc_mark_root_point(vm)
		req_val, want_close, clean_eof, ok_req := read_single_http_request(vm, ns, remote_str, allocator)
		if !ok_req {
			if !clean_eof {
				bad_resp := "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 11\r\nConnection: close\r\n\r\nBad Request"
				_, _, _ = net_stream_write_all(vm, ns, transmute([]u8)bad_resp, allocator)
			}
			gc_restore_roots(vm, req_rm)
			break
		}
		gc_push_root(vm, req_val)

		req_method := "GET"
		if rst, is_rst := heap_at(vm, i64(req_val.value.(types.ref))).(^heap.Struct); is_rst {
			if md, ok_m := heap.struct_get(rst, "method"); ok_m {
				req_method = utils.to_string(md.value)
			}
		}

		arg1 := [1]types.Data{req_val}
		resp_val, ok_call := eval_callable_sync(vm, handler_fn, arg1[:], allocator)
		served += 1
		if !ok_call {
			err_resp := "HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 21\r\nConnection: close\r\n\r\nInternal Server Error"
			_, _, _ = net_stream_write_all(vm, ns, transmute([]u8)err_resp, allocator)
			gc_restore_roots(vm, req_rm)
			break
		}
		gc_push_root(vm, resp_val)

		will_stop_next := remaining_budget > 0 && served >= remaining_budget
		keep_alive := write_http_server_response(vm, ns, req_method, resp_val, want_close || will_stop_next, allocator)
		gc_restore_roots(vm, req_rm)

		if !keep_alive || will_stop_next {
			break
		}
	}
	return served
}

@(private = "file")
serve_http_on_tcp_listener :: proc(
	vm: ^VM,
	ns_listener: ^heap.NetSocket,
	handler_fn: types.Data,
	max_requests: int, // <= 0 = run until listener closes or signal interrupts
	allocator: mem.Allocator,
) -> (int, types.Data, bool) {
	if ns_listener == nil || ns_listener.kind != .TcpListener {
		return 0, make_net_error(vm, "InvalidAddress", "Http.serveListener expects a TcpListener", allocator), false
	}
	if ns_listener.closed {
		return 0, make_net_error(vm, "Closed", "TcpListener is closed", allocator), false
	}

	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)
	gc_push_root(vm, handler_fn)

	total_served := 0
	for {
		if ns_listener.closed || ns_listener.sock_fd == 0 {
			break
		}
		if max_requests > 0 && total_served >= max_requests {
			break
		}
		if intrinsics.atomic_load_explicit(&g_sig_interrupted_flag, .Relaxed) != 0 {
			break
		}

		// Poll listening socket in short slices so trapped OS signals or `listener.close()` respond promptly
		pentry := [1]OsPollEntry{{
			is_socket  = true,
			is_closed  = ns_listener.closed,
			sock_fd    = ns_listener.sock_fd,
			want_write = false,
		}}
		ready, interrupted, _, ok_p := os_poll_entries(pentry[:], 50)
		if interrupted {
			dispatch_pending_vm_signals(vm, allocator)
			if intrinsics.atomic_load_explicit(&g_sig_interrupted_flag, .Relaxed) != 0 do break
			continue
		}
		if !ok_p || ns_listener.closed {
			break
		}
		if ready == 0 {
			dispatch_pending_vm_signals(vm, allocator)
			continue
		}

		client_sock, peer_ep, aerr := net.accept_tcp(net.TCP_Socket(net.Socket(ns_listener.sock_fd)))
		if aerr != nil {
			if ns_listener.closed do break
			if aerr == .Timeout || aerr == .Would_Block || aerr == .Aborted {
				continue
			}
			return total_served, map_odin_net_error(vm, aerr, "Http.serve accept", allocator), false
		}

		rem := (max_requests - total_served) if max_requests > 0 else 0
		served := serve_http_client_socket(vm, client_sock, peer_ep, handler_fn, rem, nil, allocator)

		total_served += served
		dispatch_pending_vm_signals(vm, allocator)
		if vm.test_failed {
			break
		}
	}
	return total_served, types.Data{}, true
}

// ============================================================================
// 4. Asynchronous Background Worker-VM `HttpServer` (`Http.serveAsync`)
// ============================================================================

HttpServerCore :: struct {
	ref_count:     i32,
	stopping:      bool,
	joined:        bool,
	req_count:     i64,
	listen_sock:   net.TCP_Socket,
	host:          string,
	port:          int,
	addr_str:      string,
	url_str:       string,
	mu:            sync.Mutex,
	snap:          ^SharedEnvSnapshot,
	worker_thread: ^thread.Thread,
	alloc:         mem.Allocator,
}

@(private = "file")
http_server_worker_thread_proc :: proc(t: ^thread.Thread) {
	defer if context.temp_allocator.procedure == runtime.default_temp_allocator_proc {
		runtime.default_temp_allocator_destroy(auto_cast context.temp_allocator.data)
	}

	sc := (^HttpServerCore)(t.data)
	arena := utils.make_arena()
	defer utils.destroy_arena(arena)
	w_alloc := virtual.arena_allocator(arena)

	worker: VM
	cache := make(map[int]types.Data, allocator = w_alloc)
	handler_fn := hydrate_worker_vm_from_snapshot(&worker, sc.snap, &cache, w_alloc)
	defer sc.snap.destroy_worker_fn(&worker)

	rm := gc_mark_root_point(&worker)
	gc_push_root(&worker, handler_fn)
	defer gc_restore_roots(&worker, rm)

	for !intrinsics.atomic_load_explicit(&sc.stopping, .Acquire) {
		pentry := [1]OsPollEntry{{
			is_socket  = true,
			is_closed  = false,
			sock_fd    = i64(net.Socket(sc.listen_sock)),
			want_write = false,
		}}
		ready, _, _, ok_p := os_poll_entries(pentry[:], 20)
		if !ok_p || intrinsics.atomic_load_explicit(&sc.stopping, .Acquire) {
			break
		}
		if ready == 0 {
			continue
		}
		client_sock, peer_ep, aerr := net.accept_tcp(sc.listen_sock)
		if aerr != nil {
			if intrinsics.atomic_load_explicit(&sc.stopping, .Acquire) {
				break
			}
			continue
		}
		if intrinsics.atomic_load_explicit(&sc.stopping, .Acquire) {
			net.close(client_sock)
			break
		}

		served := serve_http_client_socket(&worker, client_sock, peer_ep, handler_fn, 0, &sc.stopping, w_alloc)
		if served > 0 {
			_ = intrinsics.atomic_add_explicit(&sc.req_count, i64(served), .Relaxed)
		}
	}

	net.close(sc.listen_sock)
}

@(private = "file")
stop_http_server_core :: proc(sc: ^HttpServerCore) {
	if sc == nil do return
	intrinsics.atomic_store_explicit(&sc.stopping, true, .Release)

	sync.mutex_lock(&sc.mu)
	needs_join := !sc.joined && sc.worker_thread != nil
	th := sc.worker_thread
	if needs_join {
		sc.joined = true
		sc.worker_thread = nil
	}
	sync.mutex_unlock(&sc.mu)

	if needs_join && th != nil {
		thread.destroy(th)
	}
}

@(private = "file")
retain_http_server_raw :: proc(ptr: rawptr) {
	if ptr == nil do return
	sc := (^HttpServerCore)(ptr)
	_ = intrinsics.atomic_add_explicit(&sc.ref_count, 1, .Relaxed)
}

@(private = "file")
release_http_server_raw :: proc(ptr: rawptr) {
	if ptr == nil do return
	sc := (^HttpServerCore)(ptr)
	prev := intrinsics.atomic_sub_explicit(&sc.ref_count, 1, .Acq_Rel)
	if prev == 1 {
		stop_http_server_core(sc)
		alloc := sc.alloc
		free_worker_env_snapshot(sc.snap)
		delete(sc.host, alloc)
		delete(sc.addr_str, alloc)
		delete(sc.url_str, alloc)
		free(sc, alloc)
	}
}

@(private = "file")
format_http_server_raw :: proc(ptr: rawptr, b: ^strings.Builder) {
	if ptr == nil {
		strings.write_string(b, "HttpServer(closed)")
		return
	}
	sc := (^HttpServerCore)(ptr)
	state := "stopped" if intrinsics.atomic_load_explicit(&sc.stopping, .Acquire) else "running"
	fmt.sbprintf(b, "HttpServer(%s, %s)", sc.url_str, state)
}

@(private = "file")
start_async_http_server :: proc(
	vm: ^VM,
	addr_in: string,
	handler_fn: types.Data,
	allocator: mem.Allocator,
) -> (types.Data, types.Data, bool) {
	ep, rerr := resolve_endpoint_arg(addr_in, 0, false)
	if rerr != nil {
		return types.Data{}, map_odin_net_error(vm, rerr, addr_in, allocator), false
	}
	snap, serr, sok := capture_worker_env_snapshot(vm, handler_fn, nil, context.allocator)
	if !sok {
		return types.Data{}, make_net_error(vm, "Other", fmt.aprintf("Http.serveAsync handler capture failed: %s", serr, allocator = allocator), allocator), false
	}
	lsock, lerr := net.listen_tcp(ep)
	if lerr != nil {
		free_worker_env_snapshot(snap)
		return types.Data{}, map_odin_net_error(vm, lerr, addr_in, allocator), false
	}
	bound_ep, _ := net.bound_endpoint(lsock)
	if bound_ep.address == nil do bound_ep = ep

	host_str := net.address_to_string(bound_ep.address, context.allocator)
	url_host := host_str
	if url_host == "0.0.0.0" {
		url_host = "127.0.0.1"
	} else if strings.contains_rune(url_host, ':') {
		url_host = fmt.aprintf("[%s]", url_host, allocator = allocator)
	}

	heap_alloc := context.allocator
	sc := new(HttpServerCore, heap_alloc)
	sc.ref_count = 1
	sc.alloc = heap_alloc
	sc.listen_sock = lsock
	sc.host = host_str
	sc.port = bound_ep.port
	sc.addr_str = fmt.aprintf("%s:%d", host_str, bound_ep.port, allocator = heap_alloc)
	sc.url_str = fmt.aprintf("http://%s:%d", url_host, bound_ep.port, allocator = heap_alloc)
	sc.snap = snap
	th := thread.create(http_server_worker_thread_proc)
	if th == nil {
		net.close(lsock)
		free_worker_env_snapshot(snap)
		delete(sc.host, heap_alloc)
		delete(sc.addr_str, heap_alloc)
		delete(sc.url_str, heap_alloc)
		free(sc, heap_alloc)
		return types.Data{}, make_net_error(vm, "Other", "Failed to spawn HTTP server worker thread", allocator), false
	}
	th.data = rawptr(sc)
	th.init_context = context
	sc.worker_thread = th
	thread.start(th)

	ch := new(heap.ConcurrentHandle)
	ch.kind = .HttpServer
	ch.ptr = rawptr(sc)
	ch.retain_fn = retain_http_server_raw
	ch.release_fn = release_http_server_raw
	ch.format_fn = format_http_server_raw
	id := alloc_heap_obj(vm, ch)
	return types.data(types.ref(id), nil), types.Data{}, true
}

eval_http_server_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	ch: ^heap.ConcurrentHandle,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	sc := (^HttpServerCore)(ch.ptr)
	switch member {
	case "addr", "localAddr":
		return types.Data{kind = string, value = strings.clone(sc.addr_str, allocator)}, true
	case "host", "localHost":
		return types.Data{kind = string, value = strings.clone(sc.host, allocator)}, true
	case "port", "localPort":
		return types.data(i64(sc.port), nil), true
	case "url":
		return types.Data{kind = string, value = strings.clone(sc.url_str, allocator)}, true
	case "isClosed":
		return types.data(intrinsics.atomic_load_explicit(&sc.stopping, .Acquire), nil), true
	case "isRunning":
		return types.data(!intrinsics.atomic_load_explicit(&sc.stopping, .Acquire), nil), true
	case "requestCount":
		return types.data(intrinsics.atomic_load_explicit(&sc.req_count, .Relaxed), nil), true
	case "toString":
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	return types.Data{}, false
}

handle_http_server_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	ch: ^heap.ConcurrentHandle,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}
	args_buf: [8]types.Data
	_, _ = pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		if prop, ok_p := eval_http_server_property(vm, receiver, ch, method_name, allocator); ok_p {
			push(vm, prop)
			return false
		}
		if method_name == "close" || method_name == "stop" {
			stop_http_server_core((^HttpServerCore)(ch.ptr))
			push(vm, types.data(nil, nil))
			return false
		}
	}
	fmt.eprintfln("Unknown HttpServer method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 5. `Http#Module` Server Method Routing (`serve`, `serveOnce`, `serveListener`, `serveAsync`)
// ============================================================================

try_handle_http_server_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	switch method_name {
	case "serve", "serveOnce", "serveListener", "serveAsync":
	case:
		return false
	}

	if vm.comptime_mode {
		vm.comptime_aborted = true
		return true
	}

	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	// `Http.serveAsync(addr, handler)` -> `Result[HttpServer, NetError]`
	if method_name == "serveAsync" && arity == 2 {
		addr_in := utils.to_string(args[0].value)
		srv_ref, nerr, ok := start_async_http_server(vm, addr_in, args[1], allocator)
		if !ok {
			push(vm, alloc_err_variant(vm, nerr))
		} else {
			push(vm, alloc_ok_variant(vm, srv_ref))
		}
		return true
	}

	// `Http.serveListener(listener, handler, maxRequests = 0)` -> `Result[Int, NetError]`
	if method_name == "serveListener" && (arity == 2 || arity == 3) {
		assert_msg(args[0].kind == types.ref, "Http.serveListener expects a TcpListener as first argument", vm, allocator)
		ns_l, is_ns := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.NetSocket)
		assert_msg(is_ns && ns_l.kind == .TcpListener, "Http.serveListener expects a TcpListener as first argument", vm, allocator)
		max_req := int(utils.to_int(args[2].value)) if arity == 3 else 0
		rm := gc_mark_root_point(vm)
		gc_push_root(vm, args[0])
		cnt, nerr, ok := serve_http_on_tcp_listener(vm, ns_l, args[1], max_req, allocator)
		gc_restore_roots(vm, rm)
		if !ok {
			push(vm, alloc_err_variant(vm, nerr))
		} else {
			push(vm, alloc_ok_variant(vm, types.data(i64(cnt), nil)))
		}
		return true
	}

	// `Http.serveOnce(addrOrListener, handler)` -> `Result[Unit, NetError]`
	if method_name == "serveOnce" && arity == 2 {
		if args[0].kind == types.ref {
			ns_l, is_ns := heap_at(vm, i64(args[0].value.(types.ref))).(^heap.NetSocket)
			assert_msg(is_ns && ns_l.kind == .TcpListener, "Http.serveOnce expects an address String or TcpListener", vm, allocator)
			rm := gc_mark_root_point(vm)
			gc_push_root(vm, args[0])
			_, nerr, ok := serve_http_on_tcp_listener(vm, ns_l, args[1], 1, allocator)
			gc_restore_roots(vm, rm)
			if !ok {
				push(vm, alloc_err_variant(vm, nerr))
			} else {
				push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			}
			return true
		}
		addr_in := utils.to_string(args[0].value)
		ep, rerr := resolve_endpoint_arg(addr_in, 0, false)
		if rerr != nil {
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, rerr, addr_in, allocator)))
			return true
		}
		lsock, lerr := net.listen_tcp(ep)
		if lerr != nil {
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, lerr, addr_in, allocator)))
			return true
		}
		bound_ep, _ := net.bound_endpoint(lsock)
		if bound_ep.address == nil do bound_ep = ep
		ns_l, lref := alloc_net_socket_obj(vm, .TcpListener, i64(net.Socket(lsock)), bound_ep, {})
		rm := gc_mark_root_point(vm)
		gc_push_root(vm, lref)
		_, nerr, ok := serve_http_on_tcp_listener(vm, ns_l, args[1], 1, allocator)
		net_socket_cleanup(ns_l)
		gc_restore_roots(vm, rm)
		if !ok {
			push(vm, alloc_err_variant(vm, nerr))
		} else {
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
		}
		return true
	}

	// `Http.serve(addr, handler, maxRequests = 0)` -> `Result[Unit, NetError]`
	if method_name == "serve" && (arity == 2 || arity == 3) {
		addr_in := utils.to_string(args[0].value)
		max_req := int(utils.to_int(args[2].value)) if arity == 3 else 0
		ep, rerr := resolve_endpoint_arg(addr_in, 0, false)
		if rerr != nil {
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, rerr, addr_in, allocator)))
			return true
		}
		lsock, lerr := net.listen_tcp(ep)
		if lerr != nil {
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, lerr, addr_in, allocator)))
			return true
		}
		bound_ep, _ := net.bound_endpoint(lsock)
		if bound_ep.address == nil do bound_ep = ep
		ns_l, lref := alloc_net_socket_obj(vm, .TcpListener, i64(net.Socket(lsock)), bound_ep, {})
		rm := gc_mark_root_point(vm)
		gc_push_root(vm, lref)
		_, nerr, ok := serve_http_on_tcp_listener(vm, ns_l, args[1], max_req, allocator)
		net_socket_cleanup(ns_l)
		gc_restore_roots(vm, rm)
		if !ok {
			push(vm, alloc_err_variant(vm, nerr))
		} else {
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
		}
		return true
	}

	fmt.eprintfln("Unknown Http server method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}
