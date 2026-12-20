package vm

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Built-in `Base64`, `Url`, `Json`, `Csv`, and `Toml` Modules
// (`std.encoding`, `std.json`, `std.csv`, `std.toml`)
// ============================================================================

is_encoding_module_tag :: proc(tag: string) -> bool {
	return tag == "Base64#Module" ||
	       tag == "Url#Module" ||
	       tag == "Json#Module" ||
	       tag == "Csv#Module" ||
	       tag == "Toml#Module"
}

is_json_variant_tag :: #force_inline proc(tag: string) -> bool {
	return len(tag) >= 8 && tag[0] == 'J' && strings.has_prefix(tag, "Json#") && tag != "Json#Module"
}

// ============================================================================
// 1. Base64#Module (RFC 4648 Standard & URL-Safe)
// ============================================================================

handle_base64_module_get_member :: proc(vm: ^VM, member: string) -> bool {
	if member == "toString" {
		push(vm, types.Data{kind = string, value = "Base64"})
		return false
	}
	fmt.eprintfln("Unknown Base64 member '%s'", member)
	vm_fatal_exit(vm)
}

handle_base64_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 && method_name == "toString" {
		push(vm, types.Data{kind = string, value = "Base64"})
		return false
	}

	if arity == 1 {
		switch method_name {
		case "encode", "encodeBytes":
			raw := extract_bytes_or_string_view(vm, args[0], "Base64.encode", allocator)
			if vm.test_failed do return false
			push(vm, types.Data{kind = string, value = encode_base64_bytes(raw, false, true, allocator)})
			return false
		case "encodeUrl":
			raw := extract_bytes_or_string_view(vm, args[0], "Base64.encodeUrl", allocator)
			if vm.test_failed do return false
			push(vm, types.Data{kind = string, value = encode_base64_bytes(raw, true, false, allocator)})
			return false
		case "decode", "decodeUrl":
			decoded, err_msg, ok := decode_base64_raw(utils.to_string(args[0].value), allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
			} else {
				push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, decoded)))
			}
			return false
		case "decodeString", "decodeUrlString":
			decoded, err_msg, ok := decode_base64_raw(utils.to_string(args[0].value), allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
				return false
			}
			if !utf8.valid_string(string(decoded)) {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = "Decoded Base64 bytes are not valid UTF-8"}))
				return false
			}
			push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = strings.clone_from_bytes(decoded, allocator)}))
			return false
		}
	}

	if arity == 2 && method_name == "encodeUrl" {
		raw := extract_bytes_or_string_view(vm, args[0], "Base64.encodeUrl", allocator)
		if vm.test_failed do return false
		padded := utils.to_bool(args[1].value)
		push(vm, types.Data{kind = string, value = encode_base64_bytes(raw, true, padded, allocator)})
		return false
	}

	fmt.eprintfln("Unknown Base64 method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 2. Url#Module & ParsedUrl (RFC 3986 Percent-Encoding, Query Strings & URL Parser)
// ============================================================================

is_url_unreserved :: #force_inline proc(ch: u8) -> bool {
	return (ch >= 'A' && ch <= 'Z') ||
	       (ch >= 'a' && ch <= 'z') ||
	       (ch >= '0' && ch <= '9') ||
	       ch == '-' || ch == '.' || ch == '_' || ch == '~'
}

url_percent_encode :: proc(s: string, form_spaces: bool, allocator: mem.Allocator) -> string {
	HEX_UPPER := "0123456789ABCDEF"
	b := strings.builder_make(allocator)
	for i in 0 ..< len(s) {
		ch := s[i]
		if is_url_unreserved(ch) {
			strings.write_byte(&b, ch)
		} else if form_spaces && ch == ' ' {
			strings.write_byte(&b, '+')
		} else {
			strings.write_byte(&b, '%')
			strings.write_byte(&b, HEX_UPPER[ch >> 4])
			strings.write_byte(&b, HEX_UPPER[ch & 0x0F])
		}
	}
	return strings.to_string(b)
}

url_percent_decode :: proc(s: string, form_spaces: bool, allocator: mem.Allocator) -> (string, string, bool) {
	out := make([dynamic]u8, 0, len(s), allocator)
	i := 0
	for i < len(s) {
		ch := s[i]
		if ch == '%' {
			if i + 2 >= len(s) {
				return "", "Incomplete '%XX' escape in URL string", false
			}
			hi, ok1 := hex_nibble(s[i + 1])
			lo, ok2 := hex_nibble(s[i + 2])
			if !ok1 || !ok2 {
				return "", "Invalid hex digit in '%XX' URL escape", false
			}
			append(&out, (hi << 4) | lo)
			i += 3
		} else if form_spaces && ch == '+' {
			append(&out, ' ')
			i += 1
		} else {
			append(&out, ch)
			i += 1
		}
	}
	if !utf8.valid_string(string(out[:])) {
		return "", "Percent-decoded URL bytes are not valid UTF-8", false
	}
	return string(out[:]), "", true
}

url_decode_query_to_map :: proc(vm: ^VM, qs_in: string, allocator: mem.Allocator) -> (types.Data, string, bool) {
	qs := qs_in
	if len(qs) > 0 && qs[0] == '?' {
		qs = qs[1:]
	}
	m, r := alloc_map_obj(vm, false)
	if len(qs) == 0 {
		return r, "", true
	}
	start := 0
	for i := 0; i <= len(qs); i += 1 {
		if i == len(qs) || qs[i] == '&' {
			part := qs[start:i]
			start = i + 1
			if len(part) == 0 do continue
			raw_k := part
			raw_v := ""
			if eq := strings.index_byte(part, '='); eq >= 0 {
				raw_k = part[:eq]
				raw_v = part[eq + 1:]
			}
			dk, ek, ok_k := url_percent_decode(raw_k, true, allocator)
			if !ok_k do return types.Data{}, ek, false
			dv, ev, ok_v := url_percent_decode(raw_v, true, allocator)
			if !ok_v do return types.Data{}, ev, false
			_, _ = map_put_internal(vm, m, types.Data{kind = string, value = dk}, types.Data{kind = string, value = dv})
		}
	}
	return r, "", true
}

parse_url_struct :: proc(vm: ^VM, raw_in: string, allocator: mem.Allocator) -> (types.Data, string, bool) {
	raw := strings.trim_space(raw_in)
	if len(raw) == 0 {
		return types.Data{}, "Empty URL", false
	}
	rest := raw
	fragment := ""
	if hash := strings.index_byte(rest, '#'); hash >= 0 {
		fragment = rest[hash + 1:]
		rest = rest[:hash]
	}
	query := ""
	if qm := strings.index_byte(rest, '?'); qm >= 0 {
		query = rest[qm + 1:]
		rest = rest[:qm]
	}

	scheme := ""
	if sep := strings.index(rest, "://"); sep > 0 {
		for i in 0 ..< sep {
			ch := rest[i]
			valid := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
			         (i > 0 && ((ch >= '0' && ch <= '9') || ch == '+' || ch == '-' || ch == '.'))
			if !valid {
				return types.Data{}, "Invalid URL scheme", false
			}
		}
		scheme = strings.to_lower(rest[:sep], allocator)
		rest = rest[sep + 3:]
	} else {
		return types.Data{}, "URL must include '<scheme>://'", false
	}

	authority := rest
	path := "/"
	if slash := strings.index_byte(rest, '/'); slash >= 0 {
		authority = rest[:slash]
		path = rest[slash:]
	}
	userinfo := ""
	if at := strings.last_index_byte(authority, '@'); at >= 0 {
		userinfo = authority[:at]
		authority = authority[at + 1:]
	}

	host := ""
	port_opt := alloc_none_variant(vm)
	eff_port: i64 = 0
	switch scheme {
	case "http", "ws":   eff_port = 80
	case "https", "wss": eff_port = 443
	case "ftp":          eff_port = 21
	}

	if len(authority) > 0 && authority[0] == '[' {
		close_b := strings.index_byte(authority, ']')
		if close_b < 0 {
			return types.Data{}, "Unclosed '[' in IPv6 URL host", false
		}
		host = authority[1:close_b]
		after := authority[close_b + 1:]
		if len(after) > 0 {
			if after[0] != ':' || len(after) == 1 {
				return types.Data{}, "Invalid port suffix after IPv6 host", false
			}
			pv, ok_p := strconv.parse_int(after[1:], 10)
			if !ok_p || pv < 1 || pv > 65535 {
				return types.Data{}, "URL port out of range (1..65535)", false
			}
			eff_port = i64(pv)
			port_opt = alloc_some_variant(vm, types.data(eff_port, nil))
		}
	} else if colon := strings.last_index_byte(authority, ':'); colon >= 0 {
		host = authority[:colon]
		pstr := authority[colon + 1:]
		if len(pstr) == 0 {
			return types.Data{}, "Empty port after ':' in URL", false
		}
		pv, ok_p := strconv.parse_int(pstr, 10)
		if !ok_p || pv < 1 || pv > 65535 {
			return types.Data{}, "URL port out of range (1..65535)", false
		}
		eff_port = i64(pv)
		port_opt = alloc_some_variant(vm, types.data(eff_port, nil))
	} else {
		host = authority
	}

	if len(host) == 0 && scheme != "file" {
		return types.Data{}, "URL missing host", false
	}

	qmap, qerr, ok_q := url_decode_query_to_map(vm, query, allocator)
	if !ok_q {
		return types.Data{}, qerr, false
	}

	def_p: i64 = 80 if scheme == "http" else (443 if scheme == "https" else -1)
	origin_str := ""
	if len(scheme) > 0 && len(host) > 0 {
		if eff_port > 0 && eff_port != def_p {
			origin_str = fmt.aprintf("%s://%s:%d", scheme, host, eff_port, allocator = allocator)
		} else {
			origin_str = fmt.aprintf("%s://%s", scheme, host, allocator = allocator)
		}
	}
	uinfo_cl := strings.clone(userinfo, allocator)

	st := alloc_struct_raw(vm, "ParsedUrl")
	st.has_refs = true
	st.inline[0] = {"$fields", types.Data{kind = string, value = "scheme,host,port,path,query,fragment"}}
	st.inline[1] = {"scheme", types.Data{kind = string, value = strings.clone(scheme, allocator)}}
	st.inline[2] = {"host", types.Data{kind = string, value = strings.clone(host, allocator)}}
	st.inline[3] = {"port", port_opt}
	st.inline[4] = {"effectivePort", types.data(eff_port, nil)}
	st.inline[5] = {"userInfo", types.Data{kind = string, value = uinfo_cl}}
	st.inline[6] = {"userinfo", types.Data{kind = string, value = uinfo_cl}}
	st.inline[7] = {"path", types.Data{kind = string, value = strings.clone(path, allocator)}}
	st.inline[8] = {"query", types.Data{kind = string, value = strings.clone(query, allocator)}}
	st.inline[9] = {"fragment", types.Data{kind = string, value = strings.clone(fragment, allocator)}}
	st.inline[10] = {"origin", types.Data{kind = string, value = origin_str}}
	st.inline[11] = {"queryParams", qmap}
	st.inline[12] = {"raw", types.Data{kind = string, value = strings.clone(raw, allocator)}}
	st.count = 13

	id := alloc_heap_obj(vm, st)
	return types.data(types.ref(id), nil), "", true
}

handle_url_module_get_member :: proc(vm: ^VM, member: string) -> bool {
	if member == "toString" {
		push(vm, types.Data{kind = string, value = "Url"})
		return false
	}
	fmt.eprintfln("Unknown Url member '%s'", member)
	vm_fatal_exit(vm)
}

handle_url_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 && method_name == "toString" {
		push(vm, types.Data{kind = string, value = "Url"})
		return false
	}

	if arity == 1 {
		switch method_name {
		case "encode", "encodeComponent":
			push(vm, types.Data{kind = string, value = url_percent_encode(utils.to_string(args[0].value), false, allocator)})
			return false
		case "encodeForm":
			push(vm, types.Data{kind = string, value = url_percent_encode(utils.to_string(args[0].value), true, allocator)})
			return false
		case "decode", "decodeComponent":
			dec, err_msg, ok := url_percent_decode(utils.to_string(args[0].value), false, allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
			} else {
				push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = dec}))
			}
			return false
		case "decodeForm":
			dec, err_msg, ok := url_percent_decode(utils.to_string(args[0].value), true, allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
			} else {
				push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = dec}))
			}
			return false
		case "encodeQuery":
			b := strings.builder_make(allocator)
			first := true
			if args[0].kind == types.ref {
				if obj, ex := heap_lookup(vm, i64(args[0].value.(types.ref))); ex {
					if m, is_m := obj.(^heap.Map); is_m {
						for e in m.entries {
							if !e.active do continue
							if !first do strings.write_byte(&b, '&')
							first = false
							ks := format_data(vm, e.key, allocator)
							vs := format_data(vm, e.value, allocator)
							strings.write_string(&b, url_percent_encode(ks, true, allocator))
							strings.write_byte(&b, '=')
							strings.write_string(&b, url_percent_encode(vs, true, allocator))
						}
						push(vm, types.Data{kind = string, value = strings.to_string(b)})
						return false
					}
				}
			}
			seq := extract_seq_slice(vm, args[0], allocator)
			for item in seq {
				k, v := extract_tuple2(vm, item, allocator)
				if !first do strings.write_byte(&b, '&')
				first = false
				strings.write_string(&b, url_percent_encode(format_data(vm, k, allocator), true, allocator))
				strings.write_byte(&b, '=')
				strings.write_string(&b, url_percent_encode(format_data(vm, v, allocator), true, allocator))
			}
			push(vm, types.Data{kind = string, value = strings.to_string(b)})
			return false
		case "decodeQuery":
			qmap, err_msg, ok := url_decode_query_to_map(vm, utils.to_string(args[0].value), allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
			} else {
				push(vm, alloc_ok_variant(vm, qmap))
			}
			return false
		case "parse":
			u_val, err_msg, ok := parse_url_struct(vm, utils.to_string(args[0].value), allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
			} else {
				push(vm, alloc_ok_variant(vm, u_val))
			}
			return false
		}
	}

	fmt.eprintfln("Unknown Url method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 3. Json#Module & Json ADT (`Json.Null`, `Bool`, `Num`, `Str`, `Arr`, `Obj`)
// ============================================================================

make_json_null :: #force_inline proc(vm: ^VM) -> types.Data {
	return alloc_variant_0(vm, "Json#Null")
}

make_json_bool :: #force_inline proc(vm: ^VM, v: bool) -> types.Data {
	return alloc_variant_1(vm, "Json#Bool", types.data(v, nil))
}

make_json_num :: #force_inline proc(vm: ^VM, v: f64) -> types.Data {
	return alloc_variant_1(vm, "Json#Num", types.data(v, nil))
}

make_json_str :: #force_inline proc(vm: ^VM, s: string) -> types.Data {
	return alloc_variant_1(vm, "Json#Str", types.Data{kind = string, value = s})
}

make_json_arr :: #force_inline proc(vm: ^VM, list_ref: types.Data) -> types.Data {
	return alloc_variant_1(vm, "Json#Arr", list_ref)
}

make_json_obj :: #force_inline proc(vm: ^VM, map_ref: types.Data) -> types.Data {
	return alloc_variant_1(vm, "Json#Obj", map_ref)
}

// Converts any StOck runtime value (`Json`, primitives, `Option`, `List`/`Seq`/`Set`, `Map`,
// `Tuple`, `DateTime`, `Duration`, `Bytes`, or `case class` struct) into a `Json` ADT value.
stock_value_to_json :: proc(vm: ^VM, val: types.Data, allocator: mem.Allocator) -> types.Data {
	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)
	gc_push_root(vm, val)

	if is_opt, is_some, payload := inspect_option_data(vm, val); is_opt {
		if !is_some do return make_json_null(vm)
		return stock_value_to_json(vm, payload, allocator)
	}
	if val.kind == nil {
		return make_json_null(vm)
	}
	switch v in val.value {
	case nil:
		return make_json_null(vm)
	case bool:
		return make_json_bool(vm, v)
	case i64:
		return make_json_num(vm, f64(v))
	case f64:
		if math.is_nan(v) || math.is_inf(v, 0) {
			return make_json_null(vm)
		}
		return make_json_num(vm, v)
	case rune:
		rb, rw := utf8.encode_rune(v)
		return make_json_str(vm, strings.clone(string(rb[:rw]), allocator))
	case string:
		return make_json_str(vm, v)
	case types.ref:
		obj, exists := heap_lookup(vm, i64(v))
		if !exists do return make_json_null(vm)
		#partial switch x in obj {
		case ^heap.Variant:
			if is_json_variant_tag(x.tag) {
				return val
			}
			if x.tag == "$Tuple" {
				items := make([]types.Data, len(x.fields), allocator)
				for f, idx in x.fields {
					jv := stock_value_to_json(vm, f, allocator)
					gc_push_root(vm, jv)
					items[idx] = jv
				}
				return make_json_arr(vm, make_list_from_slice(vm, items))
			}
			// User enum variant: 0-arg -> string tag, N-arg -> `{"$tag": "...", "values": [...]}`
			short := variant_short_tag(x.tag)
			if len(x.fields) == 0 {
				return make_json_str(vm, strings.clone(short, allocator))
			}
			m, mr := alloc_map_obj(vm, false)
			gc_push_root(vm, mr)
			_, _ = map_put_internal(vm, m, types.Data{kind = string, value = "$tag"}, make_json_str(vm, strings.clone(short, allocator)))
			items := make([]types.Data, len(x.fields), allocator)
			for f, idx in x.fields {
				jv := stock_value_to_json(vm, f, allocator)
				gc_push_root(vm, jv)
				items[idx] = jv
			}
			_, _ = map_put_internal(vm, m, types.Data{kind = string, value = "values"}, make_json_arr(vm, make_list_from_slice(vm, items)))
			return make_json_obj(vm, mr)

		case ^heap.List:
			items := make([]types.Data, len(x), allocator)
			for el, idx in x {
				jv := stock_value_to_json(vm, el, allocator)
				gc_push_root(vm, jv)
				items[idx] = jv
			}
			return make_json_arr(vm, make_list_from_slice(vm, items))

		case ^heap.Array:
			items := make([]types.Data, len(x), allocator)
			for el, idx in x {
				jv := stock_value_to_json(vm, el, allocator)
				gc_push_root(vm, jv)
				items[idx] = jv
			}
			return make_json_arr(vm, make_list_from_slice(vm, items))

		case ^heap.ArrayBuffer:
			items := make([]types.Data, len(x.elems), allocator)
			for el, idx in x.elems {
				jv := stock_value_to_json(vm, el, allocator)
				gc_push_root(vm, jv)
				items[idx] = jv
			}
			return make_json_arr(vm, make_list_from_slice(vm, items))

		case ^heap.Deque:
			items := make([]types.Data, x.count, allocator)
			for idx in 0 ..< x.count {
				jv := stock_value_to_json(vm, deque_get(x, idx), allocator)
				gc_push_root(vm, jv)
				items[idx] = jv
			}
			return make_json_arr(vm, make_list_from_slice(vm, items))

		case ^heap.Set:
			items := make([dynamic]types.Data, 0, x.live_count, allocator)
			for e in x.elems {
				if e.active {
					jv := stock_value_to_json(vm, e.elem, allocator)
					gc_push_root(vm, jv)
					append(&items, jv)
				}
			}
			return make_json_arr(vm, make_list_from_slice(vm, items[:]))

		case ^heap.Map:
			m, mr := alloc_map_obj(vm, false, x.live_count)
			gc_push_root(vm, mr)
			for e in x.entries {
				if e.active {
					k_str := e.key.value.(string) if e.key.kind == string else format_data(vm, e.key, allocator)
					jv := stock_value_to_json(vm, e.value, allocator)
					gc_push_root(vm, jv)
					_, _ = map_put_internal(vm, m, types.Data{kind = string, value = k_str}, jv)
				}
			}
			return make_json_obj(vm, mr)

		case ^heap.Bytes:
			return make_json_str(vm, encode_base64_bytes(x[:], false, true, allocator))

		case ^heap.Struct:
			if x.type_name == "DateTime" {
				if iso_d, has_iso := heap.struct_get(x, "toIso8601"); has_iso && iso_d.kind == string {
					return make_json_str(vm, iso_d.value.(string))
				}
			}
			if x.type_name == "Duration" {
				if nd, has_n := heap.struct_get(x, "nanos"); has_n {
					return make_json_str(vm, format_duration_iso8601(utils.to_int(nd.value), allocator))
				}
			}
			m, mr := alloc_map_obj(vm, false)
			gc_push_root(vm, mr)
			if fcsv_d, is_case := heap.struct_get(x, "$fields"); is_case {
				fcsv := utils.to_string(fcsv_d.value)
				if len(fcsv) > 0 {
					start := 0
					for pos := 0; pos <= len(fcsv); pos += 1 {
						if pos == len(fcsv) || fcsv[pos] == ',' {
							fname := fcsv[start:pos]
							if fv, has_f := heap.struct_get(x, fname); has_f {
								jv := stock_value_to_json(vm, fv, allocator)
								gc_push_root(vm, jv)
								_, _ = map_put_internal(vm, m, types.Data{kind = string, value = fname}, jv)
							}
							start = pos + 1
						}
					}
				}
				return make_json_obj(vm, mr)
			}
			// Non-case class struct: serialize visible non-private inline & overflow fields
			for i in 0 ..< x.count {
				fn := x.inline[i].name
				if len(fn) > 0 && fn[0] != '$' {
					jv := stock_value_to_json(vm, x.inline[i].val, allocator)
					gc_push_root(vm, jv)
					_, _ = map_put_internal(vm, m, types.Data{kind = string, value = fn}, jv)
				}
			}
			for fn, fv in x.overflow {
				if len(fn) > 0 && fn[0] != '$' {
					jv := stock_value_to_json(vm, fv, allocator)
					gc_push_root(vm, jv)
					_, _ = map_put_internal(vm, m, types.Data{kind = string, value = fn}, jv)
				}
			}
			return make_json_obj(vm, mr)
		}
	}
	return make_json_str(vm, format_data(vm, val, allocator))
}

json_to_native_value :: proc(vm: ^VM, jval: types.Data, allocator: mem.Allocator) -> types.Data {
	if jval.kind != types.ref do return jval
	v, is_v := heap_at(vm, i64(jval.value.(types.ref))).(^heap.Variant)
	if !is_v || !is_json_variant_tag(v.tag) do return jval

	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)
	gc_push_root(vm, jval)

	switch v.tag {
	case "Json#Null":
		return alloc_none_variant(vm)
	case "Json#Bool", "Json#Str":
		return v.fields[0]
	case "Json#Num":
		fv := utils.to_float(v.fields[0].value)
		iv := i64(fv)
		if f64(iv) == fv && fv >= -9007199254740992.0 && fv <= 9007199254740992.0 {
			return types.data(iv, nil)
		}
		return v.fields[0]
	case "Json#Arr":
		elems := extract_seq_slice(vm, v.fields[0], allocator)
		out := make([]types.Data, len(elems), allocator)
		for el, idx in elems {
			nv := json_to_native_value(vm, el, allocator)
			gc_push_root(vm, nv)
			out[idx] = nv
		}
		return make_list_from_slice(vm, out)
	case "Json#Obj":
		m_in, is_m := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map)
		if !is_m do return alloc_none_variant(vm)
		m_out, mr := alloc_map_obj(vm, false, m_in.live_count)
		gc_push_root(vm, mr)
		for e in m_in.entries {
			if e.active {
				nv := json_to_native_value(vm, e.value, allocator)
				gc_push_root(vm, nv)
				_, _ = map_put_internal(vm, m_out, e.key, nv)
			}
		}
		return mr
	}
	return jval
}

write_json_escaped_string :: proc(b: ^strings.Builder, s: string) {
	HEX_LOWER := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':  strings.write_string(b, "\\\"")
		case '\\': strings.write_string(b, "\\\\")
		case '\b': strings.write_string(b, "\\b")
		case '\f': strings.write_string(b, "\\f")
		case '\n': strings.write_string(b, "\\n")
		case '\r': strings.write_string(b, "\\r")
		case '\t': strings.write_string(b, "\\t")
		case:
			if ch < 0x20 {
				strings.write_string(b, "\\u00")
				strings.write_byte(b, HEX_LOWER[ch >> 4])
				strings.write_byte(b, HEX_LOWER[ch & 0x0F])
			} else {
				strings.write_byte(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}

write_json_indent :: proc(b: ^strings.Builder, spaces: int) {
	for _ in 0 ..< spaces {
		strings.write_byte(b, ' ')
	}
}

write_json_rec :: proc(vm: ^VM, b: ^strings.Builder, jval: types.Data, indent_step: int, depth: int, allocator: mem.Allocator) {
	if jval.kind != types.ref {
		write_json_rec(vm, b, stock_value_to_json(vm, jval, allocator), indent_step, depth, allocator)
		return
	}
	v, is_v := heap_at(vm, i64(jval.value.(types.ref))).(^heap.Variant)
	if !is_v || !is_json_variant_tag(v.tag) {
		write_json_rec(vm, b, stock_value_to_json(vm, jval, allocator), indent_step, depth, allocator)
		return
	}

	switch v.tag {
	case "Json#Null":
		strings.write_string(b, "null")
	case "Json#Bool":
		strings.write_string(b, "true" if utils.to_bool(v.fields[0].value) else "false")
	case "Json#Num":
		fv := utils.to_float(v.fields[0].value)
		if math.is_nan(fv) || math.is_inf(fv, 0) {
			strings.write_string(b, "null")
		} else {
			iv := i64(fv)
			if f64(iv) == fv && fv >= -9007199254740992.0 && fv <= 9007199254740992.0 {
				fmt.sbprintf(b, "%d", iv)
			} else {
				fmt.sbprintf(b, "%v", fv)
			}
		}
	case "Json#Str":
		write_json_escaped_string(b, utils.to_string(v.fields[0].value))
	case "Json#Arr":
		elems := extract_seq_slice(vm, v.fields[0], allocator)
		if len(elems) == 0 {
			strings.write_string(b, "[]")
			return
		}
		strings.write_byte(b, '[')
		for el, idx in elems {
			if idx > 0 do strings.write_byte(b, ',')
			if indent_step > 0 {
				strings.write_byte(b, '\n')
				write_json_indent(b, (depth + 1) * indent_step)
			}
			write_json_rec(vm, b, el, indent_step, depth + 1, allocator)
		}
		if indent_step > 0 {
			strings.write_byte(b, '\n')
			write_json_indent(b, depth * indent_step)
		}
		strings.write_byte(b, ']')
	case "Json#Obj":
		m, is_m := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map)
		if !is_m || m.live_count == 0 {
			strings.write_string(b, "{}")
			return
		}
		strings.write_byte(b, '{')
		first := true
		for e in m.entries {
			if !e.active do continue
			if !first do strings.write_byte(b, ',')
			first = false
			if indent_step > 0 {
				strings.write_byte(b, '\n')
				write_json_indent(b, (depth + 1) * indent_step)
			}
			write_json_escaped_string(b, utils.to_string(e.key.value))
			strings.write_string(b, ": " if indent_step > 0 else ":")
			write_json_rec(vm, b, e.value, indent_step, depth + 1, allocator)
		}
		if indent_step > 0 {
			strings.write_byte(b, '\n')
			write_json_indent(b, depth * indent_step)
		}
		strings.write_byte(b, '}')
	}
}

json_stringify :: proc(vm: ^VM, val: types.Data, indent_step: int, allocator: mem.Allocator) -> string {
	jval := stock_value_to_json(vm, val, allocator)
	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)
	gc_push_root(vm, jval)

	b := strings.builder_make(allocator)
	write_json_rec(vm, &b, jval, indent_step, 0, allocator)
	return strings.to_string(b)
}

// Strict RFC 8259 JSON Recursive-Descent Parser
JsonParser :: struct {
	src:       string,
	pos:       int,
	line:      int,
	col:       int,
	depth:     int,
	err_msg:   string,
	allocator: mem.Allocator,
}

json_skip_ws :: proc(p: ^JsonParser) {
	for p.pos < len(p.src) {
		ch := p.src[p.pos]
		if ch == ' ' || ch == '\t' || ch == '\r' {
			p.pos += 1
			p.col += 1
		} else if ch == '\n' {
			p.pos += 1
			p.line += 1
			p.col = 1
		} else {
			break
		}
	}
}

json_fail :: proc(p: ^JsonParser, msg: string) -> (types.Data, bool) {
	if p.err_msg == "" {
		p.err_msg = fmt.aprintf("JSON parse error at %d:%d: %s", p.line, p.col, msg, allocator = p.allocator)
	}
	return types.Data{}, false
}

json_parse_hex4 :: proc(p: ^JsonParser) -> (u32, bool) {
	if p.pos + 4 > len(p.src) do return 0, false
	acc: u32 = 0
	for _ in 0 ..< 4 {
		n, ok := hex_nibble(p.src[p.pos])
		if !ok do return 0, false
		acc = (acc << 4) | u32(n)
		p.pos += 1
		p.col += 1
	}
	return acc, true
}

json_parse_string_raw :: proc(p: ^JsonParser) -> (string, bool) {
	// Assumes opening '"' at `p.src[p.pos]`
	p.pos += 1
	p.col += 1
	b := strings.builder_make(p.allocator)
	for p.pos < len(p.src) {
		ch := p.src[p.pos]
		if ch == '"' {
			p.pos += 1
			p.col += 1
			return strings.to_string(b), true
		}
		if ch < 0x20 {
			_, _ = json_fail(p, "Unescaped control character in JSON string")
			return "", false
		}
		if ch == '\\' {
			p.pos += 1
			p.col += 1
			if p.pos >= len(p.src) {
				_, _ = json_fail(p, "Unterminated escape in JSON string")
				return "", false
			}
			esc := p.src[p.pos]
			p.pos += 1
			p.col += 1
			switch esc {
			case '"':  strings.write_byte(&b, '"')
			case '\\': strings.write_byte(&b, '\\')
			case '/':  strings.write_byte(&b, '/')
			case 'b':  strings.write_byte(&b, '\b')
			case 'f':  strings.write_byte(&b, '\f')
			case 'n':  strings.write_byte(&b, '\n')
			case 'r':  strings.write_byte(&b, '\r')
			case 't':  strings.write_byte(&b, '\t')
			case 'u':
				cp, ok_u := json_parse_hex4(p)
				if !ok_u {
					_, _ = json_fail(p, "Invalid \\uXXXX escape in JSON string")
					return "", false
				}
				// Handle UTF-16 surrogate pairs `\uD800..\uDBFF` followed by `\uDC00..\uDFFF`
				if cp >= 0xD800 && cp <= 0xDBFF {
					if p.pos + 2 <= len(p.src) && p.src[p.pos] == '\\' && p.src[p.pos + 1] == 'u' {
						p.pos += 2
						p.col += 2
						low, ok_l := json_parse_hex4(p)
						if !ok_l || low < 0xDC00 || low > 0xDFFF {
							_, _ = json_fail(p, "Invalid UTF-16 low surrogate in JSON string")
							return "", false
						}
						full_cp := 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00)
						strings.write_rune(&b, rune(full_cp))
					} else {
						_, _ = json_fail(p, "Unpaired UTF-16 high surrogate in JSON string")
						return "", false
					}
				} else if cp >= 0xDC00 && cp <= 0xDFFF {
					_, _ = json_fail(p, "Unexpected UTF-16 low surrogate in JSON string")
					return "", false
				} else {
					strings.write_rune(&b, rune(cp))
				}
			case:
				_, _ = json_fail(p, "Invalid escape character in JSON string")
				return "", false
			}
		} else {
			strings.write_byte(&b, ch)
			p.pos += 1
			p.col += 1
		}
	}
	_, _ = json_fail(p, "Unterminated JSON string literal")
	return "", false
}

json_parse_value :: proc(vm: ^VM, p: ^JsonParser) -> (types.Data, bool) {
	if p.depth > 512 {
		return json_fail(p, "Maximum JSON nesting depth (512) exceeded")
	}
	json_skip_ws(p)
	if p.pos >= len(p.src) {
		return json_fail(p, "Unexpected end of JSON input")
	}

	ch := p.src[p.pos]
	switch ch {
	case 'n':
		if p.pos + 4 <= len(p.src) && p.src[p.pos : p.pos + 4] == "null" {
			p.pos += 4
			p.col += 4
			return make_json_null(vm), true
		}
		return json_fail(p, "Expected 'null'")
	case 't':
		if p.pos + 4 <= len(p.src) && p.src[p.pos : p.pos + 4] == "true" {
			p.pos += 4
			p.col += 4
			return make_json_bool(vm, true), true
		}
		return json_fail(p, "Expected 'true'")
	case 'f':
		if p.pos + 5 <= len(p.src) && p.src[p.pos : p.pos + 5] == "false" {
			p.pos += 5
			p.col += 5
			return make_json_bool(vm, false), true
		}
		return json_fail(p, "Expected 'false'")
	case '"':
		s, ok := json_parse_string_raw(p)
		if !ok do return types.Data{}, false
		return make_json_str(vm, s), true
	case '[':
		p.pos += 1
		p.col += 1
		p.depth += 1
		defer p.depth -= 1

		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)

		items := make([dynamic]types.Data, 0, 8, p.allocator)
		json_skip_ws(p)
		if p.pos < len(p.src) && p.src[p.pos] == ']' {
			p.pos += 1
			p.col += 1
			return make_json_arr(vm, make_list_from_slice(vm, nil)), true
		}
		for {
			el, ok_e := json_parse_value(vm, p)
			if !ok_e do return types.Data{}, false
			gc_push_root(vm, el)
			append(&items, el)
			json_skip_ws(p)
			if p.pos >= len(p.src) {
				return json_fail(p, "Unterminated JSON array (expected ',' or ']')")
			}
			if p.src[p.pos] == ']' {
				p.pos += 1
				p.col += 1
				return make_json_arr(vm, make_list_from_slice(vm, items[:])), true
			}
			if p.src[p.pos] != ',' {
				return json_fail(p, "Expected ',' or ']' in JSON array")
			}
			p.pos += 1
			p.col += 1
		}
	case '{':
		p.pos += 1
		p.col += 1
		p.depth += 1
		defer p.depth -= 1

		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)

		m, mr := alloc_map_obj(vm, false)
		gc_push_root(vm, mr)

		json_skip_ws(p)
		if p.pos < len(p.src) && p.src[p.pos] == '}' {
			p.pos += 1
			p.col += 1
			return make_json_obj(vm, mr), true
		}
		for {
			json_skip_ws(p)
			if p.pos >= len(p.src) || p.src[p.pos] != '"' {
				return json_fail(p, "Expected double-quoted property name in JSON object")
			}
			key_str, ok_k := json_parse_string_raw(p)
			if !ok_k do return types.Data{}, false
			json_skip_ws(p)
			if p.pos >= len(p.src) || p.src[p.pos] != ':' {
				return json_fail(p, "Expected ':' after property name in JSON object")
			}
			p.pos += 1
			p.col += 1
			val_j, ok_v := json_parse_value(vm, p)
			if !ok_v do return types.Data{}, false
			gc_push_root(vm, val_j)
			_, _ = map_put_internal(vm, m, types.Data{kind = string, value = key_str}, val_j)

			json_skip_ws(p)
			if p.pos >= len(p.src) {
				return json_fail(p, "Unterminated JSON object (expected ',' or '}')")
			}
			if p.src[p.pos] == '}' {
				p.pos += 1
				p.col += 1
				return make_json_obj(vm, mr), true
			}
			if p.src[p.pos] != ',' {
				return json_fail(p, "Expected ',' or '}' in JSON object")
			}
			p.pos += 1
			p.col += 1
		}
	case:
		if ch == '-' || (ch >= '0' && ch <= '9') {
			start := p.pos
			if p.src[p.pos] == '-' {
				p.pos += 1
				p.col += 1
				if p.pos >= len(p.src) || p.src[p.pos] < '0' || p.src[p.pos] > '9' {
					return json_fail(p, "Expected digit after '-' in JSON number")
				}
			}
			if p.src[p.pos] == '0' {
				p.pos += 1
				p.col += 1
				if p.pos < len(p.src) && p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
					return json_fail(p, "Leading zeros are not allowed in JSON numbers")
				}
			} else {
				for p.pos < len(p.src) && p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
					p.pos += 1
					p.col += 1
				}
			}
			if p.pos < len(p.src) && p.src[p.pos] == '.' {
				p.pos += 1
				p.col += 1
				if p.pos >= len(p.src) || p.src[p.pos] < '0' || p.src[p.pos] > '9' {
					return json_fail(p, "Expected digit after '.' in JSON number")
				}
				for p.pos < len(p.src) && p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
					p.pos += 1
					p.col += 1
				}
			}
			if p.pos < len(p.src) && (p.src[p.pos] == 'e' || p.src[p.pos] == 'E') {
				p.pos += 1
				p.col += 1
				if p.pos < len(p.src) && (p.src[p.pos] == '+' || p.src[p.pos] == '-') {
					p.pos += 1
					p.col += 1
				}
				if p.pos >= len(p.src) || p.src[p.pos] < '0' || p.src[p.pos] > '9' {
					return json_fail(p, "Expected exponent digits in JSON number")
				}
				for p.pos < len(p.src) && p.src[p.pos] >= '0' && p.src[p.pos] <= '9' {
					p.pos += 1
					p.col += 1
				}
			}
			num_lex := p.src[start:p.pos]
			fv, ok_f := strconv.parse_f64(num_lex)
			if !ok_f {
				return json_fail(p, "Invalid JSON number")
			}
			return make_json_num(vm, fv), true
		}
		return json_fail(p, fmt.aprintf("Unexpected character '%c'", ch, allocator = p.allocator))
	}
}

parse_json_document :: proc(vm: ^VM, raw: string, allocator: mem.Allocator) -> (types.Data, string, bool) {
	p := JsonParser{
		src       = raw,
		pos       = 0,
		line      = 1,
		col       = 1,
		allocator = allocator,
	}
	val, ok := json_parse_value(vm, &p)
	if !ok {
		return types.Data{}, p.err_msg, false
	}
	json_skip_ws(&p)
	if p.pos != len(p.src) {
		return types.Data{}, fmt.aprintf("JSON parse error at %d:%d: Unexpected trailing token", p.line, p.col, allocator = allocator), false
	}
	return val, "", true
}

// ============================================================================
// Typed Schema Decoder (`Json.decode[T](strOrJson)`) for Case Classes & ADTs
// Schema grammar emitted by `compile/emit_expr.odin`:
//   `Int`, `Long`, `ULong`, `Byte`, `UInt`, `Double`, `Float`, `Boolean`, `Char`, `String`, `Any`, `Json`, `DateTime`, `Duration`, `Bytes`
//   `Option[<S>]`, `List[<S>]`, `Array[<S>]`, `Set[<S>]`, `Map[<KS>,<VS>]`, `Tuple(<S1>,<S2>,...)`
//   `Struct:<ctor$qcls:N>(<f1>:<S1>,<f2>:<S2>,...)`
// ============================================================================

split_schema_top_level :: proc(s: string, sep: u8, allocator: mem.Allocator) -> []string {
	if len(s) == 0 do return nil
	out := make([dynamic]string, 0, 4, allocator)
	depth := 0
	start := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c == '[' || c == '(' {
			depth += 1
		} else if c == ']' || c == ')' {
			depth -= 1
		} else if c == sep && depth == 0 {
			append(&out, s[start:i])
			start = i + 1
		}
	}
	append(&out, s[start:])
	return out[:]
}

find_top_level_colon :: proc(s: string) -> int {
	depth := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c == '[' || c == '(' {
			depth += 1
		} else if c == ']' || c == ')' {
			depth -= 1
		} else if c == ':' && depth == 0 {
			return i
		}
	}
	return -1
}

decode_json_with_schema :: proc(
	vm: ^VM,
	jval: types.Data,
	schema: string,
	path: string,
	allocator: mem.Allocator,
) -> (types.Data, string, bool) {
	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)
	gc_push_root(vm, jval)

	if schema == "Json" {
		return jval, "", true
	}
	if schema == "Any" {
		return json_to_native_value(vm, jval, allocator), "", true
	}

	if jval.kind != types.ref {
		return types.Data{}, fmt.aprintf("Expected JSON value at %s", path, allocator = allocator), false
	}
	v, is_v := heap_at(vm, i64(jval.value.(types.ref))).(^heap.Variant)
	if !is_v || !is_json_variant_tag(v.tag) {
		return types.Data{}, fmt.aprintf("Expected JSON value at %s", path, allocator = allocator), false
	}

	if strings.has_prefix(schema, "Option[") && schema[len(schema) - 1] == ']' {
		if v.tag == "Json#Null" {
			return alloc_none_variant(vm), "", true
		}
		inner_s := schema[len("Option[") : len(schema) - 1]
		iv, ierr, iok := decode_json_with_schema(vm, jval, inner_s, path, allocator)
		if !iok do return types.Data{}, ierr, false
		return alloc_some_variant(vm, iv), "", true
	}

	switch schema {
	case "String":
		if v.tag != "Json#Str" {
			return types.Data{}, fmt.aprintf("Expected String at %s, got %s", path, variant_short_tag(v.tag), allocator = allocator), false
		}
		return v.fields[0], "", true
	case "Char":
		if v.tag != "Json#Str" {
			return types.Data{}, fmt.aprintf("Expected single-char String at %s", path, allocator = allocator), false
		}
		s := utils.to_string(v.fields[0].value)
		r, rw := utf8.decode_rune_in_string(s)
		if len(s) == 0 || rw != len(s) {
			return types.Data{}, fmt.aprintf("Expected single-character String for Char at %s", path, allocator = allocator), false
		}
		return types.data(r, nil), "", true
	case "Boolean":
		if v.tag != "Json#Bool" {
			return types.Data{}, fmt.aprintf("Expected Boolean at %s, got %s", path, variant_short_tag(v.tag), allocator = allocator), false
		}
		return v.fields[0], "", true
	case "Double", "Float":
		if v.tag != "Json#Num" {
			return types.Data{}, fmt.aprintf("Expected Number at %s, got %s", path, variant_short_tag(v.tag), allocator = allocator), false
		}
		return v.fields[0], "", true
	case "Int", "Long", "Byte", "UInt", "ULong":
		if v.tag == "Json#Num" {
			fv := utils.to_float(v.fields[0].value)
			iv := i64(fv)
			if f64(iv) != fv {
				return types.Data{}, fmt.aprintf("Expected integer Number at %s, got %v", path, fv, allocator = allocator), false
			}
			return types.data(iv, nil), "", true
		}
		if schema == "ULong" && v.tag == "Json#Str" {
			u, ok_u := parse_u64_string(utils.to_string(v.fields[0].value), 10)
			if !ok_u {
				return types.Data{}, fmt.aprintf("Invalid ULong string at %s", path, allocator = allocator), false
			}
			return types.data(transmute(i64)u, nil), "", true
		}
		return types.Data{}, fmt.aprintf("Expected integer at %s, got %s", path, variant_short_tag(v.tag), allocator = allocator), false
	case "DateTime":
		if v.tag != "Json#Str" {
			return types.Data{}, fmt.aprintf("Expected ISO-8601 String for DateTime at %s", path, allocator = allocator), false
		}
		dt_v, dt_err, ok_dt := parse_iso8601_datetime(vm, utils.to_string(v.fields[0].value), allocator)
		if !ok_dt do return types.Data{}, fmt.aprintf("Invalid DateTime at %s: %s", path, dt_err, allocator = allocator), false
		return dt_v, "", true
	case "Duration":
		if v.tag != "Json#Str" {
			return types.Data{}, fmt.aprintf("Expected Duration String at %s", path, allocator = allocator), false
		}
		ns, d_err, ok_d := parse_duration_string(utils.to_string(v.fields[0].value))
		if !ok_d do return types.Data{}, fmt.aprintf("Invalid Duration at %s: %s", path, d_err, allocator = allocator), false
		return alloc_duration_struct(vm, ns), "", true
	case "Bytes":
		if v.tag != "Json#Str" {
			return types.Data{}, fmt.aprintf("Expected Base64 String for Bytes at %s", path, allocator = allocator), false
		}
		raw_b, b_err, ok_b := decode_base64_raw(utils.to_string(v.fields[0].value), allocator)
		if !ok_b do return types.Data{}, fmt.aprintf("Invalid Base64 Bytes at %s: %s", path, b_err, allocator = allocator), false
		return make_bytes_from_slice(vm, raw_b), "", true
	}

	if (strings.has_prefix(schema, "List[") || strings.has_prefix(schema, "Seq[") ||
	    strings.has_prefix(schema, "Array[") || strings.has_prefix(schema, "ArrayBuffer[") ||
	    strings.has_prefix(schema, "Deque[") || strings.has_prefix(schema, "Set[")) &&
	   schema[len(schema) - 1] == ']' {
		if v.tag != "Json#Arr" {
			return types.Data{}, fmt.aprintf("Expected JSON Array at %s, got %s", path, variant_short_tag(v.tag), allocator = allocator), false
		}
		open_b := strings.index_byte(schema, '[')
		head := schema[:open_b]
		elem_s := schema[open_b + 1 : len(schema) - 1]
		elems := extract_seq_slice(vm, v.fields[0], allocator)
		decoded := make([]types.Data, len(elems), allocator)
		for el, idx in elems {
			sub_p := fmt.aprintf("%s[%d]", path, idx, allocator = allocator)
			dv, derr, dok := decode_json_with_schema(vm, el, elem_s, sub_p, allocator)
			if !dok do return types.Data{}, derr, false
			gc_push_root(vm, dv)
			decoded[idx] = dv
		}
		if head == "Array" {
			return make_array_from_slice(vm, decoded), "", true
		}
		if head == "ArrayBuffer" {
			ab := new(heap.ArrayBuffer)
			ab.elems = make([dynamic]types.Data, len(decoded))
			copy(ab.elems[:], decoded)
			id := alloc_heap_obj(vm, ab)
			return types.data(types.ref(id), nil), "", true
		}
		if head == "Deque" {
			dq, dqr := alloc_deque_obj(vm, max(8, len(decoded)))
			for dv in decoded {
				deque_push_back(dq, dv)
			}
			return dqr, "", true
		}
		if head == "Set" {
			st_obj, sr := alloc_set_obj(vm, false)
			gc_push_root(vm, sr)
			for dv in decoded {
				_ = set_add_internal(vm, st_obj, dv)
			}
			return sr, "", true
		}
		return make_list_from_slice(vm, decoded), "", true
	}

	if strings.has_prefix(schema, "Map[") && schema[len(schema) - 1] == ']' {
		if v.tag != "Json#Obj" {
			return types.Data{}, fmt.aprintf("Expected JSON Object at %s, got %s", path, variant_short_tag(v.tag), allocator = allocator), false
		}
		parts := split_schema_top_level(schema[len("Map[") : len(schema) - 1], ',', allocator)
		if len(parts) != 2 {
			return types.Data{}, "Malformed Map schema", false
		}
		key_s := parts[0]
		val_s := parts[1]
		m_in, _ := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map)
		m_out, mr := alloc_map_obj(vm, false, m_in.live_count)
		gc_push_root(vm, mr)
		for e in m_in.entries {
			if !e.active do continue
			k_str := utils.to_string(e.key.value)
			sub_p := fmt.aprintf("%s.%s", path, k_str, allocator = allocator)
			dk := e.key
			if key_s != "String" && key_s != "Any" {
				if key_s == "Int" || key_s == "Long" || key_s == "Byte" || key_s == "UInt" {
					iv, ok_i := strconv.parse_i64_of_base(strings.trim_space(k_str), 10)
					if !ok_i {
						return types.Data{}, fmt.aprintf("Invalid integer Map key '%s' at %s", k_str, sub_p, allocator = allocator), false
					}
					dk = types.data(iv, nil)
				} else if key_s == "ULong" {
					uv, ok_u := parse_u64_string(strings.trim_space(k_str), 10)
					if !ok_u {
						return types.Data{}, fmt.aprintf("Invalid ULong Map key '%s' at %s", k_str, sub_p, allocator = allocator), false
					}
					dk = types.data(transmute(i64)uv, nil)
				} else {
					kj := make_json_str(vm, k_str)
					gc_push_root(vm, kj)
					kerr: string
					kok: bool
					dk, kerr, kok = decode_json_with_schema(vm, kj, key_s, sub_p, allocator)
					if !kok do return types.Data{}, kerr, false
					gc_push_root(vm, dk)
				}
			}
			dv, derr, dok := decode_json_with_schema(vm, e.value, val_s, sub_p, allocator)
			if !dok do return types.Data{}, derr, false
			gc_push_root(vm, dv)
			_, _ = map_put_internal(vm, m_out, dk, dv)
		}
		return mr, "", true
	}

	if strings.has_prefix(schema, "Tuple(") && schema[len(schema) - 1] == ')' {
		if v.tag != "Json#Arr" {
			return types.Data{}, fmt.aprintf("Expected JSON Array for Tuple at %s", path, allocator = allocator), false
		}
		parts := split_schema_top_level(schema[len("Tuple(") : len(schema) - 1], ',', allocator)
		elems := extract_seq_slice(vm, v.fields[0], allocator)
		if len(elems) != len(parts) {
			return types.Data{}, fmt.aprintf("Expected %d-element JSON Array for Tuple at %s, got %d", len(parts), path, len(elems), allocator = allocator), false
		}
		t_fields := make([]types.Data, len(parts))
		for pt, idx in parts {
			sub_p := fmt.aprintf("%s[%d]", path, idx, allocator = allocator)
			dv, derr, dok := decode_json_with_schema(vm, elems[idx], pt, sub_p, allocator)
			if !dok {
				delete(t_fields)
				return types.Data{}, derr, false
			}
			gc_push_root(vm, dv)
			t_fields[idx] = dv
		}
		tv := new(heap.Variant)
		tv.tag = "$Tuple"
		tv.fields = t_fields
		tv.owns_fields = true
		tid := alloc_heap_obj(vm, tv)
		return types.data(types.ref(tid), nil), "", true
	}

	if strings.has_prefix(schema, "Struct:") {
		if v.tag != "Json#Obj" {
			return types.Data{}, fmt.aprintf("Expected JSON Object at %s, got %s", path, variant_short_tag(v.tag), allocator = allocator), false
		}
		rest := schema[len("Struct:"):]
		lparen := strings.index_byte(rest, '(')
		if lparen < 0 || rest[len(rest) - 1] != ')' {
			return types.Data{}, "Malformed Struct schema", false
		}
		ctor_lbl := rest[:lparen]
		fields_body := rest[lparen + 1 : len(rest) - 1]
		fspecs := split_schema_top_level(fields_body, ',', allocator)

		m_in, _ := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map)
		ctor_args := make([]types.Data, len(fspecs), allocator)
		for fspec, idx in fspecs {
			colon := find_top_level_colon(fspec)
			if colon <= 0 {
				return types.Data{}, "Malformed field in Struct schema", false
			}
			fname := fspec[:colon]
			ftype := fspec[colon + 1:]
			sub_p := fmt.aprintf("%s.%s", path, fname, allocator = allocator)

			raw_field, has_key := map_get_opt(vm, m_in, types.Data{kind = string, value = fname})
			if !has_key {
				if strings.has_prefix(ftype, "Option[") {
					ctor_args[idx] = alloc_none_variant(vm)
					continue
				}
				return types.Data{}, fmt.aprintf("Missing required JSON field '%s' at %s", fname, path, allocator = allocator), false
			}
			dv, derr, dok := decode_json_with_schema(vm, raw_field, ftype, sub_p, allocator)
			if !dok do return types.Data{}, derr, false
			gc_push_root(vm, dv)
			ctor_args[idx] = dv
		}

		ctor_pc, has_ctor := vm.methods[ctor_lbl]
		if !has_ctor && strings.has_prefix(ctor_lbl, "ctor$") {
			// Support relocated `.star` archive constructors:
			//   1) `ctor$pkg$<old>$foo/Bar:2` -> `ctor$pkg$<new>$foo/Bar:2`
			//   2) root library `ctor$Bar:2`  -> `ctor$pkg$<new>$foo/Bar:2`
			want_suf := ""
			if strings.has_prefix(ctor_lbl, "ctor$pkg$") {
				rest_pkg := ctor_lbl[len("ctor$pkg$"):]
				if dollar := strings.index_byte(rest_pkg, '$'); dollar >= 0 {
					want_suf = rest_pkg[dollar:]
				}
			} else {
				want_suf = fmt.aprintf("/%s", ctor_lbl[len("ctor$"):], allocator = allocator)
			}
			if len(want_suf) > 0 {
				for m_lbl, m_pc in vm.methods {
					if strings.has_prefix(m_lbl, "ctor$pkg$") && strings.has_suffix(m_lbl, want_suf) {
						ctor_pc = m_pc
						has_ctor = true
						break
					}
				}
			}
		}
		if !has_ctor {
			return types.Data{}, fmt.aprintf("Constructor '%s' not found for JSON decode", ctor_lbl, allocator = allocator), false
		}
		built, ok_c := invoke_pc_sync(vm, ctor_pc, nil, 0, ctor_args, allocator)
		if !ok_c {
			return types.Data{}, fmt.aprintf("Constructor '%s' aborted during JSON decode", ctor_lbl, allocator = allocator), false
		}
		return built, "", true
	}

	if strings.has_prefix(schema, "Enum:") {
		rest := schema[len("Enum:"):]
		lparen := strings.index_byte(rest, '(')
		if lparen < 0 || rest[len(rest) - 1] != ')' {
			return types.Data{}, "Malformed Enum schema", false
		}
		enum_qkey := rest[:lparen]
		cases_body := rest[lparen + 1 : len(rest) - 1]
		cspecs := split_schema_top_level(cases_body, ';', allocator)

		// Resolve relocated `.star` archive enum prefix when methods exist on the enum
		resolved_enum := enum_qkey
		want_enum_suf := ""
		if strings.has_prefix(enum_qkey, "pkg$") {
			rest_pkg := enum_qkey[len("pkg$"):]
			if dollar := strings.index_byte(rest_pkg, '$'); dollar >= 0 {
				want_enum_suf = rest_pkg[dollar:]
			}
		} else {
			want_enum_suf = fmt.aprintf("/%s", enum_qkey, allocator = allocator)
		}
		has_exact_enum := false
		reloc_candidate := ""
		for m_lbl in vm.methods {
			if strings.has_prefix(m_lbl, "enum$") {
				after_e := m_lbl[len("enum$"):]
				if dot := strings.index_byte(after_e, '.'); dot > 0 {
					e_owner := after_e[:dot]
					if e_owner == enum_qkey {
						has_exact_enum = true
						break
					}
					if reloc_candidate == "" && len(want_enum_suf) > 0 && strings.has_prefix(e_owner, "pkg$") && strings.has_suffix(e_owner, want_enum_suf) {
						reloc_candidate = e_owner
					}
				}
			}
		}
		if !has_exact_enum && len(reloc_candidate) > 0 {
			resolved_enum = reloc_candidate
		}

		case_tag := ""
		m_obj: ^heap.Map = nil
		ext_payload: types.Data
		has_ext_payload := false

		if v.tag == "Json#Str" {
			case_tag = utils.to_string(v.fields[0].value)
		} else if v.tag == "Json#Obj" {
			m_obj, _ = heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map)
			if td, has_t := map_get_opt(vm, m_obj, types.Data{kind = string, value = "$tag"}); has_t && td.kind == types.ref {
				if tv, is_tv := heap_at(vm, i64(td.value.(types.ref))).(^heap.Variant); is_tv && tv.tag == "Json#Str" {
					case_tag = utils.to_string(tv.fields[0].value)
				}
			}
			// Fallback: single-key external tag `{"CaseName": ...}`
			if len(case_tag) == 0 && m_obj.live_count == 1 {
				for e in m_obj.entries {
					if e.active {
						case_tag = utils.to_string(e.key.value)
						ext_payload = e.value
						has_ext_payload = true
						break
					}
				}
			}
		} else {
			return types.Data{}, fmt.aprintf("Expected String or Object for enum '%s' at %s, got %s", short_type_name(resolved_enum), path, variant_short_tag(v.tag), allocator = allocator), false
		}

		for cspec in cspecs {
			cp_open := strings.index_byte(cspec, '(')
			if cp_open <= 0 || cspec[len(cspec) - 1] != ')' do continue
			cname := cspec[:cp_open]
			if cname != case_tag do continue

			pbody := cspec[cp_open + 1 : len(cspec) - 1]
			pspecs := split_schema_top_level(pbody, ',', allocator)
			full_vtag := fmt.aprintf("%s#%s", resolved_enum, cname, allocator = allocator)

			if len(pspecs) == 0 {
				return alloc_variant_0(vm, full_vtag), "", true
			}
			if v.tag != "Json#Obj" || m_obj == nil {
				return types.Data{}, fmt.aprintf("Enum case '%s.%s' expects %d payload value(s) at %s", short_type_name(resolved_enum), cname, len(pspecs), path, allocator = allocator), false
			}

			// 1. Positional `{"$tag": "Case", "values": [...]}` (or `{"Case": [...]}`)
			has_vals_arr := false
			vals_elems: []types.Data = nil
			if vd, has_v := map_get_opt(vm, m_obj, types.Data{kind = string, value = "values"}); has_v && vd.kind == types.ref {
				if vv, is_vv := heap_at(vm, i64(vd.value.(types.ref))).(^heap.Variant); is_vv && vv.tag == "Json#Arr" {
					vals_elems = extract_seq_slice(vm, vv.fields[0], allocator)
					has_vals_arr = true
				}
			} else if has_ext_payload && ext_payload.kind == types.ref {
				if ev, is_ev := heap_at(vm, i64(ext_payload.value.(types.ref))).(^heap.Variant); is_ev {
					if ev.tag == "Json#Arr" {
						vals_elems = extract_seq_slice(vm, ev.fields[0], allocator)
						has_vals_arr = true
					} else if ev.tag == "Json#Obj" {
						m_obj, _ = heap_at(vm, i64(ev.fields[0].value.(types.ref))).(^heap.Map)
					} else if len(pspecs) == 1 {
						vals_elems = make([]types.Data, 1, allocator)
						vals_elems[0] = ext_payload
						has_vals_arr = true
					}
				}
			}

			decoded_fields := make([]types.Data, len(pspecs), allocator)
			if has_vals_arr {
				if len(vals_elems) != len(pspecs) {
					return types.Data{}, fmt.aprintf("Enum case '%s.%s' expects %d value(s) at %s, got %d", short_type_name(resolved_enum), cname, len(pspecs), path, len(vals_elems), allocator = allocator), false
				}
				for pspec, idx in pspecs {
					colon := find_top_level_colon(pspec)
					ptype := pspec[colon + 1:] if colon > 0 else pspec
					sub_p := fmt.aprintf("%s.values[%d]", path, idx, allocator = allocator)
					dv, derr, dok := decode_json_with_schema(vm, vals_elems[idx], ptype, sub_p, allocator)
					if !dok do return types.Data{}, derr, false
					gc_push_root(vm, dv)
					decoded_fields[idx] = dv
				}
			} else {
				// 2. Named fields `{"$tag": "Case", "field0": ..., "field1": ...}`
				for pspec, idx in pspecs {
					colon := find_top_level_colon(pspec)
					if colon <= 0 {
						return types.Data{}, "Malformed enum case parameter schema", false
					}
					pname := pspec[:colon]
					ptype := pspec[colon + 1:]
					sub_p := fmt.aprintf("%s.%s", path, pname, allocator = allocator)
					raw_f, has_f := map_get_opt(vm, m_obj, types.Data{kind = string, value = pname})
					if !has_f {
						if strings.has_prefix(ptype, "Option[") {
							decoded_fields[idx] = alloc_none_variant(vm)
							continue
						}
						return types.Data{}, fmt.aprintf("Missing field '%s' (or 'values' array) for enum case '%s.%s' at %s", pname, short_type_name(resolved_enum), cname, path, allocator = allocator), false
					}
					dv, derr, dok := decode_json_with_schema(vm, raw_f, ptype, sub_p, allocator)
					if !dok do return types.Data{}, derr, false
					gc_push_root(vm, dv)
					decoded_fields[idx] = dv
				}
			}

			ev_out := alloc_variant_raw(vm, strings.clone(full_vtag, context.allocator), len(decoded_fields))
			for df, idx in decoded_fields {
				ev_out.fields[idx] = df
			}
			eid := alloc_heap_obj(vm, ev_out)
			return types.data(types.ref(eid), nil), "", true
		}

		return types.Data{}, fmt.aprintf("Unknown enum case '%s' for '%s' at %s", case_tag, short_type_name(resolved_enum), path, allocator = allocator), false
	}

	return types.Data{}, fmt.aprintf("Unsupported JSON decode target type '%s' at %s", schema, path, allocator = allocator), false
}

// Json#Module & Json Variant Member/Method Handlers

handle_json_module_get_member :: proc(vm: ^VM, member: string) -> bool {
	switch member {
	case "Null", "null":
		push(vm, make_json_null(vm))
		return false
	case "emptyObj":
		m, mr := alloc_map_obj(vm, false)
		_ = m
		push(vm, make_json_obj(vm, mr))
		return false
	case "emptyArr":
		push(vm, make_json_arr(vm, make_list_from_slice(vm, nil)))
		return false
	case "toString":
		push(vm, types.Data{kind = string, value = "Json"})
		return false
	}
	fmt.eprintfln("Unknown Json member '%s'", member)
	vm_fatal_exit(vm)
}

handle_json_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args := make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator)

	if arity == 0 {
		return handle_json_module_get_member(vm, method_name)
	}

	// Vararg `Json.arr(a, b, ...)` and `Json.obj("k" -> v, ...)`
	if method_name == "arr" {
		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)
		items := make([]types.Data, arity, allocator)
		for a, idx in args {
			jv := stock_value_to_json(vm, a, allocator)
			gc_push_root(vm, jv)
			items[idx] = jv
		}
		push(vm, make_json_arr(vm, make_list_from_slice(vm, items)))
		return false
	}
	if method_name == "obj" {
		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)
		m, mr := alloc_map_obj(vm, false, arity)
		gc_push_root(vm, mr)
		for a in args {
			k, v := extract_tuple2(vm, a, allocator)
			k_str := k.value.(string) if k.kind == string else format_data(vm, k, allocator)
			jv := stock_value_to_json(vm, v, allocator)
			gc_push_root(vm, jv)
			_, _ = map_put_internal(vm, m, types.Data{kind = string, value = k_str}, jv)
		}
		push(vm, make_json_obj(vm, mr))
		return false
	}

	if arity == 1 {
		switch method_name {
		case "Bool", "fromBool":
			push(vm, make_json_bool(vm, utils.to_bool(args[0].value)))
			return false
		case "Num", "fromNumber":
			push(vm, make_json_num(vm, to_math_f64(args[0])))
			return false
		case "Str", "fromString":
			push(vm, make_json_str(vm, utils.to_string(args[0].value)))
			return false
		case "Arr", "fromSeq":
			seq := extract_seq_slice(vm, args[0], allocator)
			rm := gc_mark_root_point(vm)
			defer gc_restore_roots(vm, rm)
			items := make([]types.Data, len(seq), allocator)
			for el, idx in seq {
				jv := stock_value_to_json(vm, el, allocator)
				gc_push_root(vm, jv)
				items[idx] = jv
			}
			push(vm, make_json_arr(vm, make_list_from_slice(vm, items)))
			return false
		case "Obj", "fromMap":
			push(vm, stock_value_to_json(vm, args[0], allocator))
			return false
		case "toValue", "from":
			push(vm, stock_value_to_json(vm, args[0], allocator))
			return false
		case "toNative":
			push(vm, json_to_native_value(vm, args[0], allocator))
			return false
		case "parse":
			jval, err_msg, ok := parse_json_document(vm, utils.to_string(args[0].value), allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
			} else {
				push(vm, alloc_ok_variant(vm, jval))
			}
			return false
		case "stringify", "encode":
			push(vm, types.Data{kind = string, value = json_stringify(vm, args[0], 0, allocator)})
			return false
		case "pretty":
			push(vm, types.Data{kind = string, value = json_stringify(vm, args[0], 2, allocator)})
			return false
		}
	}

	if arity == 2 {
		switch method_name {
		case "pretty":
			indent := max(0, int(utils.to_int(args[1].value)))
			push(vm, types.Data{kind = string, value = json_stringify(vm, args[0], indent, allocator)})
			return false
		case "decodeSchema":
			j_input := args[0]
			if j_input.kind == string {
				parsed, perr, pok := parse_json_document(vm, j_input.value.(string), allocator)
				if !pok {
					push(vm, alloc_err_variant(vm, types.Data{kind = string, value = perr}))
					return false
				}
				j_input = parsed
			}
			schema := utils.to_string(args[1].value)
			val, derr, dok := decode_json_with_schema(vm, j_input, schema, "$", allocator)
			if !dok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = derr}))
			} else {
				push(vm, alloc_ok_variant(vm, val))
			}
			return false
		}
	}

	fmt.eprintfln("Unknown Json method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

eval_json_variant_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	v: ^heap.Variant,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "isNull":   return types.data(v.tag == "Json#Null", nil), true
	case "isBool":   return types.data(v.tag == "Json#Bool", nil), true
	case "isNumber": return types.data(v.tag == "Json#Num", nil), true
	case "isString": return types.data(v.tag == "Json#Str", nil), true
	case "isArray":  return types.data(v.tag == "Json#Arr", nil), true
	case "isObject": return types.data(v.tag == "Json#Obj", nil), true
	case "kind":
		k := "null"
		switch v.tag {
		case "Json#Bool": k = "boolean"
		case "Json#Num":  k = "number"
		case "Json#Str":  k = "string"
		case "Json#Arr":  k = "array"
		case "Json#Obj":  k = "object"
		}
		return types.Data{kind = string, value = k}, true
	case "asBool":
		if v.tag == "Json#Bool" do return alloc_some_variant(vm, v.fields[0]), true
		return alloc_none_variant(vm), true
	case "asDouble":
		if v.tag == "Json#Num" do return alloc_some_variant(vm, v.fields[0]), true
		return alloc_none_variant(vm), true
	case "asInt", "asLong":
		if v.tag == "Json#Num" {
			fv := utils.to_float(v.fields[0].value)
			iv := i64(fv)
			if f64(iv) == fv {
				return alloc_some_variant(vm, types.data(iv, nil)), true
			}
		}
		return alloc_none_variant(vm), true
	case "asString":
		if v.tag == "Json#Str" do return alloc_some_variant(vm, v.fields[0]), true
		return alloc_none_variant(vm), true
	case "asList", "asArray":
		if v.tag == "Json#Arr" do return alloc_some_variant(vm, v.fields[0]), true
		return alloc_none_variant(vm), true
	case "asMap", "asObject":
		if v.tag == "Json#Obj" do return alloc_some_variant(vm, v.fields[0]), true
		return alloc_none_variant(vm), true
	case "size", "length":
		if v.tag == "Json#Arr" {
			elems := extract_seq_slice(vm, v.fields[0], allocator)
			return types.data(i64(len(elems)), nil), true
		}
		if v.tag == "Json#Obj" {
			if m, is_m := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map); is_m {
				return types.data(i64(m.live_count), nil), true
			}
		}
		return types.data(i64(0), nil), true
	case "keys":
		if v.tag == "Json#Obj" {
			if m, is_m := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map); is_m {
				ks := make([dynamic]types.Data, 0, m.live_count, allocator)
				for e in m.entries {
					if e.active do append(&ks, e.key)
				}
				return make_list_from_slice(vm, ks[:]), true
			}
		}
		return make_list_from_slice(vm, nil), true
	case "values":
		if v.tag == "Json#Obj" {
			if m, is_m := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map); is_m {
				vs := make([dynamic]types.Data, 0, m.live_count, allocator)
				for e in m.entries {
					if e.active do append(&vs, e.value)
				}
				return make_list_from_slice(vm, vs[:]), true
			}
		}
		if v.tag == "Json#Arr" {
			return v.fields[0], true
		}
		return make_list_from_slice(vm, nil), true
	case "stringify", "toString":
		return types.Data{kind = string, value = json_stringify(vm, receiver, 0, allocator)}, true
	case "pretty":
		return types.Data{kind = string, value = json_stringify(vm, receiver, 2, allocator)}, true
	case "toNative":
		return json_to_native_value(vm, receiver, allocator), true
	}
	return types.Data{}, false
}

handle_json_variant_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	v: ^heap.Variant,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		if prop, ok_p := eval_json_variant_property(vm, receiver, v, method_name, allocator); ok_p {
			push(vm, prop)
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "pretty":
			indent := max(0, int(utils.to_int(args[0].value)))
			push(vm, types.Data{kind = string, value = json_stringify(vm, receiver, indent, allocator)})
			return false
		case "apply":
			if args[0].kind == string {
				if v.tag != "Json#Obj" {
					if comptime_abort(vm, "Json(key) requires a Json.Obj") do return false
					assert_msg(false, "Json(key) requires a Json.Obj", vm, allocator)
				}
				m, _ := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map)
				found, ok_f := map_get_opt(vm, m, args[0])
				if !ok_f {
					emsg := fmt.aprintf("Key '%s' not found in Json.Obj", args[0].value.(string), allocator = allocator)
					if comptime_abort(vm, emsg) do return false
					assert_msg(false, emsg, vm, allocator)
				}
				push(vm, found)
				return false
			}
			idx := int(utils.to_int(args[0].value))
			if v.tag != "Json#Arr" {
				if comptime_abort(vm, "Json(index) requires a Json.Arr") do return false
				assert_msg(false, "Json(index) requires a Json.Arr", vm, allocator)
			}
			elems := extract_seq_slice(vm, v.fields[0], allocator)
			if idx < 0 || idx >= len(elems) {
				if comptime_abort(vm, "Json.Arr index out of bounds") do return false
				assert_msg(false, "Json.Arr index out of bounds", vm, allocator)
			}
			push(vm, elems[idx])
			return false
		case "get":
			if v.tag == "Json#Obj" && args[0].kind == string {
				m, _ := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map)
				if found, ok_f := map_get_opt(vm, m, args[0]); ok_f {
					push(vm, alloc_some_variant(vm, found))
					return false
				}
			}
			push(vm, alloc_none_variant(vm))
			return false
		case "at":
			if v.tag == "Json#Arr" {
				idx := int(utils.to_int(args[0].value))
				elems := extract_seq_slice(vm, v.fields[0], allocator)
				if idx >= 0 && idx < len(elems) {
					push(vm, alloc_some_variant(vm, elems[idx]))
					return false
				}
			}
			push(vm, alloc_none_variant(vm))
			return false
		case "containsKey":
			if v.tag == "Json#Obj" && args[0].kind == string {
				m, _ := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map)
				_, ok_f := map_get_opt(vm, m, args[0])
				push(vm, types.data(ok_f, nil))
				return false
			}
			push(vm, types.data(false, nil))
			return false
		case "getString":
			if v.tag == "Json#Obj" && args[0].kind == string {
				m, _ := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map)
				if found, ok_f := map_get_opt(vm, m, args[0]); ok_f && found.kind == types.ref {
					if fv, is_fv := heap_at(vm, i64(found.value.(types.ref))).(^heap.Variant); is_fv && fv.tag == "Json#Str" {
						push(vm, alloc_some_variant(vm, fv.fields[0]))
						return false
					}
				}
			}
			push(vm, alloc_none_variant(vm))
			return false
		case "getInt":
			if v.tag == "Json#Obj" && args[0].kind == string {
				m, _ := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map)
				if found, ok_f := map_get_opt(vm, m, args[0]); ok_f && found.kind == types.ref {
					if fv, is_fv := heap_at(vm, i64(found.value.(types.ref))).(^heap.Variant); is_fv && fv.tag == "Json#Num" {
						num := utils.to_float(fv.fields[0].value)
						iv := i64(num)
						if f64(iv) == num {
							push(vm, alloc_some_variant(vm, types.data(iv, nil)))
							return false
						}
					}
				}
			}
			push(vm, alloc_none_variant(vm))
			return false
		case "getDouble":
			if v.tag == "Json#Obj" && args[0].kind == string {
				m, _ := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map)
				if found, ok_f := map_get_opt(vm, m, args[0]); ok_f && found.kind == types.ref {
					if fv, is_fv := heap_at(vm, i64(found.value.(types.ref))).(^heap.Variant); is_fv && fv.tag == "Json#Num" {
						push(vm, alloc_some_variant(vm, fv.fields[0]))
						return false
					}
				}
			}
			push(vm, alloc_none_variant(vm))
			return false
		case "getBool":
			if v.tag == "Json#Obj" && args[0].kind == string {
				m, _ := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map)
				if found, ok_f := map_get_opt(vm, m, args[0]); ok_f && found.kind == types.ref {
					if fv, is_fv := heap_at(vm, i64(found.value.(types.ref))).(^heap.Variant); is_fv && fv.tag == "Json#Bool" {
						push(vm, alloc_some_variant(vm, fv.fields[0]))
						return false
					}
				}
			}
			push(vm, alloc_none_variant(vm))
			return false
		}
	}

	fmt.eprintfln("Unknown Json method '%s'/%d on %s", method_name, arity, v.tag)
	vm_fatal_exit(vm)
}

// ============================================================================
// 4. Csv#Module (RFC 4180 Parser & Formatter with Headers Support)
// ============================================================================

extract_csv_delimiter :: proc(d: types.Data) -> (u8, bool) {
	if d.kind == rune {
		r := d.value.(rune)
		if r > 0 && r < 128 && r != '"' && r != '\r' && r != '\n' {
			return u8(r), true
		}
		return ',', false
	}
	if d.kind == string {
		s := d.value.(string)
		if len(s) == 1 && s[0] != '"' && s[0] != '\r' && s[0] != '\n' {
			return s[0], true
		}
		return ',', false
	}
	return ',', false
}

parse_csv_rows_raw :: proc(text: string, delim: u8, allocator: mem.Allocator) -> ([][]string, string, bool) {
	if len(text) == 0 {
		return nil, "", true
	}
	rows := make([dynamic][]string, 0, 16, allocator)
	cur_row := make([dynamic]string, 0, 8, allocator)
	field := strings.builder_make(allocator)

	i := 0
	line := 1
	for i < len(text) {
		if text[i] == '"' {
			q_line := line
			i += 1
			closed := false
			for i < len(text) {
				if text[i] == '"' {
					if i + 1 < len(text) && text[i + 1] == '"' {
						strings.write_byte(&field, '"')
						i += 2
						continue
					}
					i += 1
					closed = true
					break
				}
				if text[i] == '\r' && i + 1 < len(text) && text[i + 1] == '\n' {
					strings.write_byte(&field, '\n')
					i += 2
					line += 1
					continue
				}
				if text[i] == '\n' {
					line += 1
				}
				strings.write_byte(&field, text[i])
				i += 1
			}
			if !closed {
				return nil, fmt.aprintf("CSV parse error: unclosed quoted field opened on line %d", q_line, allocator = allocator), false
			}
			for i < len(text) && (text[i] == ' ' || text[i] == '\t') {
				i += 1
			}
			if i < len(text) && text[i] != delim && text[i] != '\n' && text[i] != '\r' {
				return nil, fmt.aprintf("CSV parse error on line %d: unexpected character after closing quote", line, allocator = allocator), false
			}
		} else {
			for i < len(text) && text[i] != delim && text[i] != '\n' && text[i] != '\r' {
				strings.write_byte(&field, text[i])
				i += 1
			}
		}

		append(&cur_row, strings.clone(strings.to_string(field), allocator))
		strings.builder_reset(&field)

		if i < len(text) && text[i] == delim {
			i += 1
			// Trailing delimiter at EOF produces final empty field in current row
			if i == len(text) {
				append(&cur_row, "")
				snap := make([]string, len(cur_row), allocator)
				copy(snap, cur_row[:])
				append(&rows, snap)
				clear(&cur_row)
			}
			continue
		}

		if i < len(text) && (text[i] == '\r' || text[i] == '\n') {
			if text[i] == '\r' && i + 1 < len(text) && text[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			line += 1
		}
		snap := make([]string, len(cur_row), allocator)
		copy(snap, cur_row[:])
		append(&rows, snap)
		clear(&cur_row)
	}
	if len(cur_row) > 0 {
		snap := make([]string, len(cur_row), allocator)
		copy(snap, cur_row[:])
		append(&rows, snap)
	}
	return rows[:], "", true
}

write_csv_field :: proc(b: ^strings.Builder, s: string, delim: u8) {
	needs_quote := false
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch == delim || ch == '"' || ch == '\n' || ch == '\r' {
			needs_quote = true
			break
		}
	}
	if !needs_quote {
		strings.write_string(b, s)
		return
	}
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		if s[i] == '"' {
			strings.write_string(b, "\"\"")
		} else {
			strings.write_byte(b, s[i])
		}
	}
	strings.write_byte(b, '"')
}

handle_csv_module_get_member :: proc(vm: ^VM, member: string) -> bool {
	if member == "toString" {
		push(vm, types.Data{kind = string, value = "Csv"})
		return false
	}
	fmt.eprintfln("Unknown Csv member '%s'", member)
	vm_fatal_exit(vm)
}

handle_csv_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 && method_name == "toString" {
		push(vm, types.Data{kind = string, value = "Csv"})
		return false
	}

	if (method_name == "parse" || method_name == "parseWithHeaders") && (arity == 1 || arity == 2) {
		delim: u8 = ','
		if arity == 2 {
			ok_d: bool
			delim, ok_d = extract_csv_delimiter(args[1])
			if !ok_d {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = "Invalid CSV delimiter (must be a single ASCII character other than '\"' or newline)"}))
				return false
			}
		}
		raw_rows, err_msg, ok := parse_csv_rows_raw(utils.to_string(args[0].value), delim, allocator)
		if !ok {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
			return false
		}
		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)

		if method_name == "parse" {
			out_rows := make([]types.Data, len(raw_rows), allocator)
			for row, r_idx in raw_rows {
				cells := make([]types.Data, len(row), allocator)
				for cell, c_idx in row {
					cells[c_idx] = types.Data{kind = string, value = cell}
				}
				lr := make_list_from_slice(vm, cells)
				gc_push_root(vm, lr)
				out_rows[r_idx] = lr
			}
			push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, out_rows)))
			return false
		}

		// `parseWithHeaders`
		if len(raw_rows) <= 1 {
			push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, nil)))
			return false
		}
		headers := raw_rows[0]
		out_maps := make([]types.Data, len(raw_rows) - 1, allocator)
		for r_idx in 1 ..< len(raw_rows) {
			row := raw_rows[r_idx]
			m, mr := alloc_map_obj(vm, false, len(headers))
			gc_push_root(vm, mr)
			for h, h_idx in headers {
				cell_val := row[h_idx] if h_idx < len(row) else ""
				_, _ = map_put_internal(vm, m, types.Data{kind = string, value = h}, types.Data{kind = string, value = cell_val})
			}
			out_maps[r_idx - 1] = mr
		}
		push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, out_maps)))
		return false
	}

	if method_name == "format" && (arity == 1 || arity == 2) {
		delim: u8 = ','
		if arity == 2 {
			ok_d: bool
			delim, ok_d = extract_csv_delimiter(args[1])
			assert_msg(ok_d, "Invalid CSV delimiter", vm, allocator)
		}
		rows := extract_seq_slice(vm, args[0], allocator)
		b := strings.builder_make(allocator)
		for row_d, r_idx in rows {
			if r_idx > 0 do strings.write_byte(&b, '\n')
			cells := extract_seq_slice(vm, row_d, allocator)
			for cell_d, c_idx in cells {
				if c_idx > 0 do strings.write_byte(&b, delim)
				s := cell_d.value.(string) if cell_d.kind == string else format_data(vm, cell_d, allocator)
				write_csv_field(&b, s, delim)
			}
		}
		push(vm, types.Data{kind = string, value = strings.to_string(b)})
		return false
	}

	if method_name == "formatWithHeaders" && (arity == 2 || arity == 3) {
		delim: u8 = ','
		if arity == 3 {
			ok_d: bool
			delim, ok_d = extract_csv_delimiter(args[2])
			assert_msg(ok_d, "Invalid CSV delimiter", vm, allocator)
		}
		headers_d := extract_seq_slice(vm, args[0], allocator)
		rows_d := extract_seq_slice(vm, args[1], allocator)
		b := strings.builder_make(allocator)
		headers := make([]string, len(headers_d), allocator)
		for hd, h_idx in headers_d {
			if h_idx > 0 do strings.write_byte(&b, delim)
			hs := hd.value.(string) if hd.kind == string else format_data(vm, hd, allocator)
			headers[h_idx] = hs
			write_csv_field(&b, hs, delim)
		}
		for row_d in rows_d {
			strings.write_byte(&b, '\n')
			if row_d.kind == types.ref {
				if m, is_m := heap_at(vm, i64(row_d.value.(types.ref))).(^heap.Map); is_m {
					for hs, h_idx in headers {
						if h_idx > 0 do strings.write_byte(&b, delim)
						if fv, has_f := map_get_opt(vm, m, types.Data{kind = string, value = hs}); has_f {
							s := ""
							if is_opt, is_some, pay := inspect_option_data(vm, fv); is_opt {
								if is_some do s = pay.value.(string) if pay.kind == string else format_data(vm, pay, allocator)
							} else if fv.kind != nil {
								s = fv.value.(string) if fv.kind == string else format_data(vm, fv, allocator)
							}
							write_csv_field(&b, s, delim)
						}
					}
				}
			}
		}
		push(vm, types.Data{kind = string, value = strings.to_string(b)})
		return false
	}

	fmt.eprintfln("Unknown Csv method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 5. Toml#Module (TOML v1.0 Reader & Writer)
// ============================================================================

TomlParser :: struct {
	src:       string,
	pos:       int,
	line:      int,
	err_msg:   string,
	as_json:   bool,
	allocator: mem.Allocator,
}

toml_fail :: proc(p: ^TomlParser, msg: string) -> bool {
	if p.err_msg == "" {
		p.err_msg = fmt.aprintf("TOML parse error on line %d: %s", p.line, msg, allocator = p.allocator)
	}
	return false
}

toml_skip_inline_ws :: proc(p: ^TomlParser) {
	for p.pos < len(p.src) && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t') {
		p.pos += 1
	}
}

toml_skip_ws_and_comments :: proc(p: ^TomlParser) {
	for p.pos < len(p.src) {
		ch := p.src[p.pos]
		if ch == ' ' || ch == '\t' || ch == '\r' {
			p.pos += 1
		} else if ch == '\n' {
			p.pos += 1
			p.line += 1
		} else if ch == '#' {
			for p.pos < len(p.src) && p.src[p.pos] != '\n' {
				p.pos += 1
			}
		} else {
			break
		}
	}
}

toml_skip_inline_comment :: proc(p: ^TomlParser) {
	toml_skip_inline_ws(p)
	if p.pos < len(p.src) && p.src[p.pos] == '#' {
		for p.pos < len(p.src) && p.src[p.pos] != '\n' {
			p.pos += 1
		}
	}
}

toml_is_bare_key_char :: #force_inline proc(ch: u8) -> bool {
	return (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-'
}

toml_parse_string :: proc(p: ^TomlParser) -> (string, bool) {
	if p.pos >= len(p.src) {
		_ = toml_fail(p, "Expected string")
		return "", false
	}
	quote := p.src[p.pos]
	is_multiline := p.pos + 3 <= len(p.src) && p.src[p.pos + 1] == quote && p.src[p.pos + 2] == quote
	if is_multiline {
		p.pos += 3
		// Trim immediate newline after opening `"""` / `'''` per TOML spec
		if p.pos < len(p.src) && p.src[p.pos] == '\r' && p.pos + 1 < len(p.src) && p.src[p.pos + 1] == '\n' {
			p.pos += 2
			p.line += 1
		} else if p.pos < len(p.src) && p.src[p.pos] == '\n' {
			p.pos += 1
			p.line += 1
		}
	} else {
		p.pos += 1
	}

	b := strings.builder_make(p.allocator)
	for p.pos < len(p.src) {
		if is_multiline {
			if p.pos + 3 <= len(p.src) && p.src[p.pos] == quote && p.src[p.pos + 1] == quote && p.src[p.pos + 2] == quote {
				p.pos += 3
				// Up to 2 extra quotes are allowed before closing triple quote
				for p.pos < len(p.src) && p.src[p.pos] == quote {
					strings.write_byte(&b, quote)
					p.pos += 1
				}
				return strings.to_string(b), true
			}
		} else if p.src[p.pos] == quote {
			p.pos += 1
			return strings.to_string(b), true
		} else if p.src[p.pos] == '\n' || p.src[p.pos] == '\r' {
			_ = toml_fail(p, "Unterminated single-line string")
			return "", false
		}

		ch := p.src[p.pos]
		if quote == '"' && ch == '\\' {
			p.pos += 1
			if p.pos >= len(p.src) {
				_ = toml_fail(p, "Unterminated string escape")
				return "", false
			}
			esc := p.src[p.pos]
			if is_multiline && (esc == '\n' || esc == '\r' || esc == ' ' || esc == '\t') {
				for p.pos < len(p.src) && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t' || p.src[p.pos] == '\r' || p.src[p.pos] == '\n') {
					if p.src[p.pos] == '\n' do p.line += 1
					p.pos += 1
				}
				continue
			}
			p.pos += 1
			switch esc {
			case '"':  strings.write_byte(&b, '"')
			case '\\': strings.write_byte(&b, '\\')
			case 'b':  strings.write_byte(&b, '\b')
			case 'f':  strings.write_byte(&b, '\f')
			case 'n':  strings.write_byte(&b, '\n')
			case 'r':  strings.write_byte(&b, '\r')
			case 't':  strings.write_byte(&b, '\t')
			case 'u', 'U':
				digits := 4 if esc == 'u' else 8
				if p.pos + digits > len(p.src) {
					_ = toml_fail(p, "Incomplete unicode escape in TOML string")
					return "", false
				}
				cp: u32 = 0
				for _ in 0 ..< digits {
					nib, ok_n := hex_nibble(p.src[p.pos])
					if !ok_n {
						_ = toml_fail(p, "Invalid hex digit in TOML unicode escape")
						return "", false
					}
					cp = (cp << 4) | u32(nib)
					p.pos += 1
				}
				strings.write_rune(&b, rune(cp))
			case:
				_ = toml_fail(p, "Invalid escape sequence in TOML string")
				return "", false
			}
		} else {
			if ch == '\r' && p.pos + 1 < len(p.src) && p.src[p.pos + 1] == '\n' {
				strings.write_byte(&b, '\n')
				p.pos += 2
				p.line += 1
			} else {
				if ch == '\n' do p.line += 1
				strings.write_byte(&b, ch)
				p.pos += 1
			}
		}
	}
	_ = toml_fail(p, "Unterminated TOML string")
	return "", false
}

toml_parse_key_path :: proc(p: ^TomlParser) -> ([]string, bool) {
	parts := make([dynamic]string, 0, 4, p.allocator)
	for {
		toml_skip_inline_ws(p)
		if p.pos >= len(p.src) {
			_ = toml_fail(p, "Expected key")
			return nil, false
		}
		ch := p.src[p.pos]
		if ch == '"' || ch == '\'' {
			if p.pos + 3 <= len(p.src) && p.src[p.pos + 1] == ch && p.src[p.pos + 2] == ch {
				_ = toml_fail(p, "Multiline strings cannot be used as TOML keys")
				return nil, false
			}
			ks, ok := toml_parse_string(p)
			if !ok do return nil, false
			append(&parts, ks)
		} else if toml_is_bare_key_char(ch) {
			start := p.pos
			for p.pos < len(p.src) && toml_is_bare_key_char(p.src[p.pos]) {
				p.pos += 1
			}
			append(&parts, strings.clone(p.src[start:p.pos], p.allocator))
		} else {
			_ = toml_fail(p, "Invalid character in TOML key")
			return nil, false
		}
		toml_skip_inline_ws(p)
		if p.pos < len(p.src) && p.src[p.pos] == '.' {
			p.pos += 1
			continue
		}
		break
	}
	return parts[:], true
}

toml_wrap_map :: proc(vm: ^VM, map_ref: types.Data, as_json: bool) -> types.Data {
	return make_json_obj(vm, map_ref) if as_json else map_ref
}

toml_unwrap_map :: proc(vm: ^VM, d: types.Data) -> (^heap.Map, types.Data, bool) {
	if d.kind != types.ref do return nil, types.Data{}, false
	obj, ex := heap_lookup(vm, i64(d.value.(types.ref)))
	if !ex do return nil, types.Data{}, false
	if m, is_m := obj.(^heap.Map); is_m {
		return m, d, true
	}
	if v, is_v := obj.(^heap.Variant); is_v && v.tag == "Json#Obj" && len(v.fields) == 1 && v.fields[0].kind == types.ref {
		if m, is_m := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map); is_m {
			return m, v.fields[0], true
		}
	}
	return nil, types.Data{}, false
}

toml_unwrap_array_list :: proc(vm: ^VM, d: types.Data) -> (^heap.List, bool) {
	if d.kind != types.ref do return nil, false
	obj, ex := heap_lookup(vm, i64(d.value.(types.ref)))
	if !ex do return nil, false
	if l, is_l := obj.(^heap.List); is_l {
		return l, true
	}
	if v, is_v := obj.(^heap.Variant); is_v && v.tag == "Json#Arr" && len(v.fields) == 1 && v.fields[0].kind == types.ref {
		if l, is_l := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.List); is_l {
			return l, true
		}
	}
	return nil, false
}

toml_ensure_table_path :: proc(vm: ^VM, p: ^TomlParser, root_map: ^heap.Map, keys: []string, is_array_table: bool) -> (^heap.Map, bool) {
	cur := root_map
	last_idx := len(keys) - 1
	for k, idx in keys {
		k_data := types.Data{kind = string, value = k}
		is_last := idx == last_idx
		existing, found := map_get_opt(vm, cur, k_data)

		if is_last && is_array_table {
			new_tbl, new_tbl_ref := alloc_map_obj(vm, false)
			wrapped_tbl := toml_wrap_map(vm, new_tbl_ref, p.as_json)
			if !found {
				items := [1]types.Data{wrapped_tbl}
				lr := make_list_from_slice(vm, items[:])
				arr_val := make_json_arr(vm, lr) if p.as_json else lr
				_, _ = map_put_internal(vm, cur, k_data, arr_val)
				return new_tbl, true
			}
			lst, ok_l := toml_unwrap_array_list(vm, existing)
			if !ok_l {
				_ = toml_fail(p, fmt.aprintf("Key '%s' is already defined as a non-array", k, allocator = p.allocator))
				return nil, false
			}
			append(lst, wrapped_tbl)
			return new_tbl, true
		}

		if !found {
			sub_m, sub_ref := alloc_map_obj(vm, false)
			_, _ = map_put_internal(vm, cur, k_data, toml_wrap_map(vm, sub_ref, p.as_json))
			cur = sub_m
			continue
		}

		if sub_m, _, ok_m := toml_unwrap_map(vm, existing); ok_m {
			cur = sub_m
			continue
		}
		if lst, ok_l := toml_unwrap_array_list(vm, existing); ok_l && len(lst) > 0 {
			if sub_m, _, ok_m := toml_unwrap_map(vm, lst[len(lst) - 1]); ok_m {
				cur = sub_m
				continue
			}
		}
		_ = toml_fail(p, fmt.aprintf("Key '%s' conflicts with existing scalar value", k, allocator = p.allocator))
		return nil, false
	}
	return cur, true
}

toml_assign_key_path :: proc(vm: ^VM, p: ^TomlParser, base_map: ^heap.Map, keys: []string, val: types.Data) -> bool {
	cur := base_map
	if len(keys) > 1 {
		ok_t: bool
		cur, ok_t = toml_ensure_table_path(vm, p, base_map, keys[:len(keys) - 1], false)
		if !ok_t do return false
	}
	leaf_k := types.Data{kind = string, value = keys[len(keys) - 1]}
	if _, exists := map_get_opt(vm, cur, leaf_k); exists {
		return toml_fail(p, fmt.aprintf("Duplicate TOML key '%s'", keys[len(keys) - 1], allocator = p.allocator))
	}
	_, _ = map_put_internal(vm, cur, leaf_k, val)
	return true
}

toml_strip_underscores :: proc(raw: string, allocator: mem.Allocator) -> (string, bool) {
	if len(raw) == 0 || raw[0] == '_' || raw[len(raw) - 1] == '_' {
		return "", false
	}
	b := strings.builder_make(allocator)
	prev_u := false
	for i in 0 ..< len(raw) {
		if raw[i] == '_' {
			if prev_u do return "", false
			prev_u = true
			continue
		}
		prev_u = false
		strings.write_byte(&b, raw[i])
	}
	return strings.to_string(b), true
}

toml_parse_value :: proc(vm: ^VM, p: ^TomlParser) -> (types.Data, bool) {
	toml_skip_inline_ws(p)
	if p.pos >= len(p.src) {
		_ = toml_fail(p, "Expected TOML value")
		return types.Data{}, false
	}
	ch := p.src[p.pos]

	if ch == '"' || ch == '\'' {
		s, ok := toml_parse_string(p)
		if !ok do return types.Data{}, false
		return make_json_str(vm, s) if p.as_json else types.Data{kind = string, value = s}, true
	}

	if ch == '[' {
		p.pos += 1
		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)
		items := make([dynamic]types.Data, 0, 8, p.allocator)
		for {
			toml_skip_ws_and_comments(p)
			if p.pos >= len(p.src) {
				_ = toml_fail(p, "Unterminated TOML array")
				return types.Data{}, false
			}
			if p.src[p.pos] == ']' {
				p.pos += 1
				lr := make_list_from_slice(vm, items[:])
				return (make_json_arr(vm, lr) if p.as_json else lr), true
			}
			el, ok_e := toml_parse_value(vm, p)
			if !ok_e do return types.Data{}, false
			gc_push_root(vm, el)
			append(&items, el)
			toml_skip_ws_and_comments(p)
			if p.pos < len(p.src) && p.src[p.pos] == ',' {
				p.pos += 1
				continue
			}
			if p.pos < len(p.src) && p.src[p.pos] == ']' {
				p.pos += 1
				lr := make_list_from_slice(vm, items[:])
				return (make_json_arr(vm, lr) if p.as_json else lr), true
			}
			_ = toml_fail(p, "Expected ',' or ']' in TOML array")
			return types.Data{}, false
		}
	}

	if ch == '{' {
		p.pos += 1
		rm := gc_mark_root_point(vm)
		defer gc_restore_roots(vm, rm)
		m, mr := alloc_map_obj(vm, false)
		gc_push_root(vm, mr)
		toml_skip_inline_ws(p)
		if p.pos < len(p.src) && p.src[p.pos] == '}' {
			p.pos += 1
			return toml_wrap_map(vm, mr, p.as_json), true
		}
		for {
			keys, ok_k := toml_parse_key_path(p)
			if !ok_k do return types.Data{}, false
			toml_skip_inline_ws(p)
			if p.pos >= len(p.src) || p.src[p.pos] != '=' {
				_ = toml_fail(p, "Expected '=' in TOML inline table")
				return types.Data{}, false
			}
			p.pos += 1
			v, ok_v := toml_parse_value(vm, p)
			if !ok_v do return types.Data{}, false
			gc_push_root(vm, v)
			if !toml_assign_key_path(vm, p, m, keys, v) {
				return types.Data{}, false
			}
			toml_skip_inline_ws(p)
			if p.pos < len(p.src) && p.src[p.pos] == ',' {
				p.pos += 1
				toml_skip_inline_ws(p)
				if p.pos < len(p.src) && p.src[p.pos] == '}' {
					p.pos += 1
					return toml_wrap_map(vm, mr, p.as_json), true
				}
				continue
			}
			if p.pos < len(p.src) && p.src[p.pos] == '}' {
				p.pos += 1
				return toml_wrap_map(vm, mr, p.as_json), true
			}
			_ = toml_fail(p, "Expected ',' or '}' in TOML inline table")
			return types.Data{}, false
		}
	}

	// Scan scalar token (boolean, integer, float, inf/nan, or ISO-8601 DateTime — note space between YYYY-MM-DD and HH:MM)
	start := p.pos
	for p.pos < len(p.src) {
		c := p.src[p.pos]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '#' || c == ',' || c == ']' || c == '}' {
			// Check space-separated TOML datetime `YYYY-MM-DD HH:MM...`
			if c == ' ' && (p.pos - start) == 10 && p.src[start + 4] == '-' && p.src[start + 7] == '-' &&
			   p.pos + 3 < len(p.src) && p.src[p.pos + 1] >= '0' && p.src[p.pos + 1] <= '2' && p.src[p.pos + 3] == ':' {
				p.pos += 1
				continue
			}
			break
		}
		p.pos += 1
	}
	tok := p.src[start:p.pos]
	if len(tok) == 0 {
		_ = toml_fail(p, "Unexpected token in TOML value")
		return types.Data{}, false
	}

	if tok == "true" {
		return make_json_bool(vm, true) if p.as_json else types.data(true, nil), true
	}
	if tok == "false" {
		return make_json_bool(vm, false) if p.as_json else types.data(false, nil), true
	}
	if tok == "inf" || tok == "+inf" {
		return make_json_null(vm) if p.as_json else types.data(math.inf_f64(1), nil), true
	}
	if tok == "-inf" {
		return make_json_null(vm) if p.as_json else types.data(math.inf_f64(-1), nil), true
	}
	if tok == "nan" || tok == "+nan" || tok == "-nan" {
		return make_json_null(vm) if p.as_json else types.data(math.nan_f64(), nil), true
	}

	// ISO-8601 Date / DateTime literal (`YYYY-MM-DD...`)
	if len(tok) >= 10 && tok[4] == '-' && tok[7] == '-' {
		dt_val, _, ok_dt := parse_iso8601_datetime(vm, tok, p.allocator)
		if ok_dt {
			if p.as_json {
				return stock_value_to_json(vm, dt_val, p.allocator), true
			}
			return dt_val, true
		}
	}

	// Hex / Octal / Binary integers
	if strings.has_prefix(tok, "0x") || strings.has_prefix(tok, "0o") || strings.has_prefix(tok, "0b") {
		base := 16 if tok[1] == 'x' else (8 if tok[1] == 'o' else 2)
		clean, ok_c := toml_strip_underscores(tok[2:], p.allocator)
		if !ok_c {
			_ = toml_fail(p, "Invalid underscore in TOML integer")
			return types.Data{}, false
		}
		iv, ok_i := strconv.parse_i64_of_base(clean, base)
		if !ok_i {
			_ = toml_fail(p, "Invalid TOML base-prefixed integer")
			return types.Data{}, false
		}
		return make_json_num(vm, f64(iv)) if p.as_json else types.data(iv, nil), true
	}

	// Decimal integer or float
	has_float_marker := strings.index_byte(tok, '.') >= 0 || strings.index_byte(tok, 'e') >= 0 || strings.index_byte(tok, 'E') >= 0
	sign_part := ""
	num_body := tok
	if num_body[0] == '+' || num_body[0] == '-' {
		sign_part = num_body[:1]
		num_body = num_body[1:]
	}
	clean_num, ok_cn := toml_strip_underscores(num_body, p.allocator)
	if !ok_cn {
		_ = toml_fail(p, fmt.aprintf("Invalid numeric value '%s'", tok, allocator = p.allocator))
		return types.Data{}, false
	}
	full_clean := strings.concatenate({sign_part, clean_num}, p.allocator)
	if !has_float_marker {
		if len(clean_num) > 1 && clean_num[0] == '0' {
			_ = toml_fail(p, "Leading zeros are not permitted in TOML decimal integers")
			return types.Data{}, false
		}
		iv, ok_i := strconv.parse_i64_of_base(full_clean, 10)
		if !ok_i {
			_ = toml_fail(p, fmt.aprintf("Invalid TOML integer '%s'", tok, allocator = p.allocator))
			return types.Data{}, false
		}
		return make_json_num(vm, f64(iv)) if p.as_json else types.data(iv, nil), true
	}
	fv, ok_f := strconv.parse_f64(full_clean)
	if !ok_f {
		_ = toml_fail(p, fmt.aprintf("Invalid TOML float '%s'", tok, allocator = p.allocator))
		return types.Data{}, false
	}
	return make_json_num(vm, fv) if p.as_json else types.data(fv, nil), true
}

parse_toml_document :: proc(vm: ^VM, raw: string, as_json: bool, allocator: mem.Allocator) -> (types.Data, string, bool) {
	p := TomlParser{
		src       = raw,
		pos       = 0,
		line      = 1,
		as_json   = as_json,
		allocator = allocator,
	}
	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)

	root_map, root_ref := alloc_map_obj(vm, false)
	gc_push_root(vm, root_ref)
	cur_table := root_map

	for {
		toml_skip_ws_and_comments(&p)
		if p.pos >= len(p.src) do break

		if p.src[p.pos] == '[' {
			is_array_tbl := p.pos + 1 < len(p.src) && p.src[p.pos + 1] == '['
			p.pos += 2 if is_array_tbl else 1
			keys, ok_k := toml_parse_key_path(&p)
			if !ok_k do return types.Data{}, p.err_msg, false
			toml_skip_inline_ws(&p)
			if is_array_tbl {
				if p.pos + 2 > len(p.src) || p.src[p.pos] != ']' || p.src[p.pos + 1] != ']' {
					_ = toml_fail(&p, "Expected ']]' to close TOML array-of-tables header")
					return types.Data{}, p.err_msg, false
				}
				p.pos += 2
			} else {
				if p.pos >= len(p.src) || p.src[p.pos] != ']' {
					_ = toml_fail(&p, "Expected ']' to close TOML table header")
					return types.Data{}, p.err_msg, false
				}
				p.pos += 1
			}
			toml_skip_inline_comment(&p)
			if p.pos < len(p.src) && p.src[p.pos] != '\n' && p.src[p.pos] != '\r' {
				_ = toml_fail(&p, "Expected newline after TOML table header")
				return types.Data{}, p.err_msg, false
			}
			ok_t: bool
			cur_table, ok_t = toml_ensure_table_path(vm, &p, root_map, keys, is_array_tbl)
			if !ok_t do return types.Data{}, p.err_msg, false
			continue
		}

		keys, ok_k := toml_parse_key_path(&p)
		if !ok_k do return types.Data{}, p.err_msg, false
		toml_skip_inline_ws(&p)
		if p.pos >= len(p.src) || p.src[p.pos] != '=' {
			_ = toml_fail(&p, "Expected '=' after TOML key")
			return types.Data{}, p.err_msg, false
		}
		p.pos += 1
		val, ok_v := toml_parse_value(vm, &p)
		if !ok_v do return types.Data{}, p.err_msg, false
		gc_push_root(vm, val)
		if !toml_assign_key_path(vm, &p, cur_table, keys, val) {
			return types.Data{}, p.err_msg, false
		}
		toml_skip_inline_comment(&p)
		if p.pos < len(p.src) && p.src[p.pos] != '\n' && p.src[p.pos] != '\r' {
			_ = toml_fail(&p, "Expected newline after TOML key-value assignment")
			return types.Data{}, p.err_msg, false
		}
	}

	return toml_wrap_map(vm, root_ref, as_json), "", true
}

write_toml_key :: proc(b: ^strings.Builder, k: string) {
	if len(k) > 0 {
		all_bare := true
		for i in 0 ..< len(k) {
			if !toml_is_bare_key_char(k[i]) {
				all_bare = false
				break
			}
		}
		if all_bare {
			strings.write_string(b, k)
			return
		}
	}
	write_json_escaped_string(b, k)
}

write_toml_inline_value :: proc(vm: ^VM, b: ^strings.Builder, jval: types.Data, allocator: mem.Allocator) {
	v, is_v := heap_at(vm, i64(jval.value.(types.ref))).(^heap.Variant)
	if !is_v do return
	switch v.tag {
	case "Json#Null":
		strings.write_string(b, "\"\"")
	case "Json#Bool":
		strings.write_string(b, "true" if utils.to_bool(v.fields[0].value) else "false")
	case "Json#Num":
		fv := utils.to_float(v.fields[0].value)
		iv := i64(fv)
		if f64(iv) == fv && fv >= -9007199254740992.0 && fv <= 9007199254740992.0 {
			fmt.sbprintf(b, "%d", iv)
		} else {
			fmt.sbprintf(b, "%v", fv)
		}
	case "Json#Str":
		write_json_escaped_string(b, utils.to_string(v.fields[0].value))
	case "Json#Arr":
		elems := extract_seq_slice(vm, v.fields[0], allocator)
		strings.write_byte(b, '[')
		for el, idx in elems {
			if idx > 0 do strings.write_string(b, ", ")
			write_toml_inline_value(vm, b, el, allocator)
		}
		strings.write_byte(b, ']')
	case "Json#Obj":
		m, _ := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map)
		strings.write_string(b, "{ ")
		first := true
		for e in m.entries {
			if !e.active do continue
			if e.value.kind == types.ref {
				if ev, is_ev := heap_at(vm, i64(e.value.value.(types.ref))).(^heap.Variant); is_ev && ev.tag == "Json#Null" {
					continue
				}
			}
			if !first do strings.write_string(b, ", ")
			first = false
			write_toml_key(b, utils.to_string(e.key.value))
			strings.write_string(b, " = ")
			write_toml_inline_value(vm, b, e.value, allocator)
		}
		strings.write_string(b, " }")
	}
}

write_toml_table_rec :: proc(vm: ^VM, b: ^strings.Builder, prefix: string, m: ^heap.Map, allocator: mem.Allocator) {
	// 1. Emit scalar & non-table-array entries first
	for e in m.entries {
		if !e.active do continue
		v, is_v := heap_at(vm, i64(e.value.value.(types.ref))).(^heap.Variant)
		if !is_v || v.tag == "Json#Null" || v.tag == "Json#Obj" do continue
		write_toml_key(b, utils.to_string(e.key.value))
		strings.write_string(b, " = ")
		write_toml_inline_value(vm, b, e.value, allocator)
		strings.write_byte(b, '\n')
	}
	// 2. Emit sub-tables `[section]`
	for e in m.entries {
		if !e.active do continue
		v, is_v := heap_at(vm, i64(e.value.value.(types.ref))).(^heap.Variant)
		if !is_v || v.tag != "Json#Obj" do continue
		sub_m, _ := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map)
		k_buf := strings.builder_make(allocator)
		if len(prefix) > 0 {
			strings.write_string(&k_buf, prefix)
			strings.write_byte(&k_buf, '.')
		}
		write_toml_key(&k_buf, utils.to_string(e.key.value))
		sub_prefix := strings.to_string(k_buf)
		if strings.builder_len(b^) > 0 do strings.write_byte(b, '\n')
		fmt.sbprintf(b, "[%s]\n", sub_prefix)
		write_toml_table_rec(vm, b, sub_prefix, sub_m, allocator)
	}
}

toml_stringify :: proc(vm: ^VM, val: types.Data, allocator: mem.Allocator) -> string {
	jval := stock_value_to_json(vm, val, allocator)
	rm := gc_mark_root_point(vm)
	defer gc_restore_roots(vm, rm)
	gc_push_root(vm, jval)

	b := strings.builder_make(allocator)
	if jval.kind == types.ref {
		if v, is_v := heap_at(vm, i64(jval.value.(types.ref))).(^heap.Variant); is_v && v.tag == "Json#Obj" {
			if m, is_m := heap_at(vm, i64(v.fields[0].value.(types.ref))).(^heap.Map); is_m {
				write_toml_table_rec(vm, &b, "", m, allocator)
			}
		}
	}
	return strings.to_string(b)
}

handle_toml_module_get_member :: proc(vm: ^VM, member: string) -> bool {
	if member == "toString" {
		push(vm, types.Data{kind = string, value = "Toml"})
		return false
	}
	fmt.eprintfln("Unknown Toml member '%s'", member)
	vm_fatal_exit(vm)
}

handle_toml_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 && method_name == "toString" {
		push(vm, types.Data{kind = string, value = "Toml"})
		return false
	}
	if arity == 1 {
		switch method_name {
		case "parse", "parseJson":
			doc, err_msg, ok := parse_toml_document(vm, utils.to_string(args[0].value), true, allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
			} else {
				push(vm, alloc_ok_variant(vm, doc))
			}
			return false
		case "parseMap":
			doc, err_msg, ok := parse_toml_document(vm, utils.to_string(args[0].value), false, allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = err_msg}))
			} else {
				push(vm, alloc_ok_variant(vm, doc))
			}
			return false
		case "stringify", "format", "encode":
			push(vm, types.Data{kind = string, value = toml_stringify(vm, args[0], allocator)})
			return false
		}
	}

	if arity == 2 && method_name == "decodeSchema" {
		j_input := args[0]
		if j_input.kind == string {
			parsed, perr, pok := parse_toml_document(vm, j_input.value.(string), true, allocator)
			if !pok {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = perr}))
				return false
			}
			j_input = parsed
		} else {
			j_input = stock_value_to_json(vm, j_input, allocator)
		}
		rm := gc_mark_root_point(vm)
		gc_push_root(vm, j_input)
		schema := utils.to_string(args[1].value)
		val, derr, dok := decode_json_with_schema(vm, j_input, schema, "$", allocator)
		gc_restore_roots(vm, rm)
		if !dok {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = derr}))
		} else {
			push(vm, alloc_ok_variant(vm, val))
		}
		return false
	}

	fmt.eprintfln("Unknown Toml method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}
