package vm

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

import "../heap"
import "../types"
import "../utils"

alloc_io_variant :: proc(vm: ^VM, tag: string, stream_idx: int = -1) -> types.Data {
	v := alloc_variant_raw(vm, tag, 1 if stream_idx >= 0 else 0)
	if stream_idx >= 0 {
		v.fields[0] = types.data(i64(stream_idx), nil)
	}
	id := alloc_heap_obj(vm, v)
	return types.data(types.ref(id), nil)
}

get_in_stream :: proc(vm: ^VM, v: ^heap.Variant, allocator: mem.Allocator) -> ^InputStream {
	idx := 0
	if len(v.fields) > 0 {
		idx = int(utils.to_int(v.fields[0].value))
	}
	assert_msg(idx >= 0 && idx < len(vm.in_streams), "Invalid StdIn stream handle", vm, allocator)
	return &vm.in_streams[idx]
}

get_out_stream :: proc(vm: ^VM, v: ^heap.Variant, allocator: mem.Allocator) -> ^OutputStream {
	default_idx := 1 if v.tag == "IO#StdErr" else 0
	idx := default_idx
	if len(v.fields) > 0 {
		idx = int(utils.to_int(v.fields[0].value))
	}
	assert_msg(idx >= 0 && idx < len(vm.out_streams), "Invalid StdOut/StdErr stream handle", vm, allocator)
	return &vm.out_streams[idx]
}

// ============================================================================
// Buffered InputStream Primitives
// ============================================================================

is_ascii_ws :: proc(b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n'
}

ensure_input_bytes :: proc(vm: ^VM, s: ^InputStream, min_avail: int) -> bool {
	for (len(s.buf) - s.pos) < min_avail && !s.eof {
		if !s.is_os_stdin {
			s.eof = true
			break
		}
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return false
		}
		if s.pos >= 4096 {
			rem := len(s.buf) - s.pos
			if rem > 0 {
				copy(s.buf[:rem], s.buf[s.pos:])
			}
			resize(&s.buf, rem)
			s.pos = 0
		}
		tmp: [65536]u8
		n, rerr := os.read(os.stdin, tmp[:])
		if rerr != nil || n <= 0 {
			s.eof = true
			break
		}
		append(&s.buf, ..tmp[:n])
	}
	return (len(s.buf) - s.pos) >= min_avail
}

stdin_has_next :: proc(vm: ^VM, s: ^InputStream) -> bool {
	return ensure_input_bytes(vm, s, 1)
}

stdin_peek_byte :: proc(vm: ^VM, s: ^InputStream) -> i64 {
	if !ensure_input_bytes(vm, s, 1) {
		return -1
	}
	return i64(s.buf[s.pos])
}

stdin_read_byte :: proc(vm: ^VM, s: ^InputStream) -> i64 {
	if !ensure_input_bytes(vm, s, 1) {
		return -1
	}
	b := i64(s.buf[s.pos])
	s.pos += 1
	return b
}

stdin_peek_rune :: proc(vm: ^VM, s: ^InputStream) -> (rune, int, bool) {
	if !ensure_input_bytes(vm, s, 1) {
		return 0, 0, false
	}
	b0 := s.buf[s.pos]
	needed := 1
	if (b0 & 0xE0) == 0xC0 {
		needed = 2
	} else if (b0 & 0xF0) == 0xE0 {
		needed = 3
	} else if (b0 & 0xF8) == 0xF0 {
		needed = 4
	}
	_ = ensure_input_bytes(vm, s, needed)
	r, w := utf8.decode_rune_in_bytes(s.buf[s.pos:])
	return r, w, true
}

stdin_read_rune :: proc(vm: ^VM, s: ^InputStream) -> (rune, bool) {
	r, w, ok := stdin_peek_rune(vm, s)
	if !ok {
		return 0, false
	}
	s.pos += w
	return r, true
}

stdin_skip_whitespace :: proc(vm: ^VM, s: ^InputStream) -> i64 {
	skipped: i64 = 0
	for ensure_input_bytes(vm, s, 1) {
		if !is_ascii_ws(s.buf[s.pos]) {
			break
		}
		s.pos += 1
		skipped += 1
	}
	return skipped
}

stdin_has_next_token :: proc(vm: ^VM, s: ^InputStream) -> bool {
	_ = stdin_skip_whitespace(vm, s)
	return ensure_input_bytes(vm, s, 1)
}

stdin_read_line :: proc(vm: ^VM, s: ^InputStream, allocator: mem.Allocator) -> (string, bool) {
	if !ensure_input_bytes(vm, s, 1) {
		return "", false
	}
	scan := s.pos
	for {
		for scan < len(s.buf) {
			if s.buf[scan] == '\n' {
				end := scan
				if end > s.pos && s.buf[end - 1] == '\r' {
					end -= 1
				}
				res := strings.clone_from_bytes(s.buf[s.pos:end], allocator)
				s.pos = scan + 1
				return res, true
			}
			scan += 1
		}
		want := (len(s.buf) - s.pos) + 1
		// The refill may compact the buffer; keep `scan` relative to `s.pos`.
		scanned := scan - s.pos
		more := ensure_input_bytes(vm, s, want)
		scan = s.pos + scanned
		if !more {
			end := len(s.buf)
			if end > s.pos && s.buf[end - 1] == '\r' {
				end -= 1
			}
			res := strings.clone_from_bytes(s.buf[s.pos:end], allocator)
			s.pos = len(s.buf)
			return res, true
		}
	}
}

stdin_read_word :: proc(vm: ^VM, s: ^InputStream, allocator: mem.Allocator) -> (string, bool) {
	_ = stdin_skip_whitespace(vm, s)
	if !ensure_input_bytes(vm, s, 1) {
		return "", false
	}
	scan := s.pos
	for {
		for scan < len(s.buf) {
			if is_ascii_ws(s.buf[scan]) {
				res := strings.clone_from_bytes(s.buf[s.pos:scan], allocator)
				s.pos = scan
				return res, true
			}
			scan += 1
		}
		want := (len(s.buf) - s.pos) + 1
		scanned := scan - s.pos
		more := ensure_input_bytes(vm, s, want)
		scan = s.pos + scanned
		if !more {
			res := strings.clone_from_bytes(s.buf[s.pos:len(s.buf)], allocator)
			s.pos = len(s.buf)
			return res, true
		}
	}
}

stdin_read_n :: proc(vm: ^VM, s: ^InputStream, count: int, allocator: mem.Allocator) -> string {
	if count <= 0 {
		return ""
	}
	_ = ensure_input_bytes(vm, s, count)
	avail := len(s.buf) - s.pos
	take := count if count < avail else avail
	if take <= 0 {
		return ""
	}
	res := strings.clone_from_bytes(s.buf[s.pos : s.pos + take], allocator)
	s.pos += take
	return res
}

stdin_read_all :: proc(vm: ^VM, s: ^InputStream, allocator: mem.Allocator) -> string {
	for {
		want := (len(s.buf) - s.pos) + 1
		if !ensure_input_bytes(vm, s, want) {
			break
		}
	}
	if s.pos >= len(s.buf) {
		return ""
	}
	res := strings.clone_from_bytes(s.buf[s.pos:], allocator)
	s.pos = len(s.buf)
	return res
}

stdin_read_lines :: proc(vm: ^VM, s: ^InputStream, allocator: mem.Allocator) -> types.Data {
	lines := make([dynamic]types.Data, 0, allocator)
	for {
		line, ok := stdin_read_line(vm, s, allocator)
		if !ok {
			if vm.comptime_aborted do return types.Data{}
			break
		}
		append(&lines, types.Data{kind = string, value = line})
	}
	return make_list_from_slice(vm, lines[:])
}

parse_bool_token :: proc(raw: string) -> (bool, bool) {
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 do return false, false
	b: [16]u8
	if len(trimmed) > len(b) do return false, false
	for i in 0 ..< len(trimmed) {
		c := trimmed[i]
		b[i] = c + 32 if (c >= 'A' && c <= 'Z') else c
	}
	low := string(b[:len(trimmed)])
	switch low {
	case "true", "1", "yes", "y":
		return true, true
	case "false", "0", "no", "n":
		return false, true
	}
	return false, false
}

// ============================================================================
// Buffered OutputStream & Printf Formatting Primitives
// ============================================================================

out_write_bytes :: proc(vm: ^VM, s: ^OutputStream, raw: []u8) {
	if len(raw) == 0 {
		return
	}
	if s.kind == .Buffer {
		append(&s.buf, ..raw)
		s.bytes_written += i64(len(raw))
		return
	}
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return
	}
	s.bytes_written += i64(len(raw))
	if s.buffered {
		append(&s.buf, ..raw)
		if len(s.buf) >= 8192 {
			out_flush(vm, s)
		}
		return
	}
	if s.kind == .Stdout && vm.capture_stdout {
		append(&vm.captured_stdout, ..raw)
		return
	}
	handle := os.stdout if s.kind == .Stdout else os.stderr
	_, _ = os.write(handle, raw)
}

out_write_string :: proc(vm: ^VM, s: ^OutputStream, str: string) {
	out_write_bytes(vm, s, transmute([]u8)str)
}

ansi_code_for_token :: proc(tok: string) -> string {
	switch tok {
	case "reset":     return "0"
	case "bold":      return "1"
	case "dim":       return "2"
	case "italic":    return "3"
	case "underline": return "4"
	case "black":     return "30"
	case "red":       return "31"
	case "green":     return "32"
	case "yellow":    return "33"
	case "blue":      return "34"
	case "magenta":   return "35"
	case "cyan":      return "36"
	case "white":     return "37"
	case "gray", "grey": return "90"
	}
	return ""
}

format_ansi_styled :: proc(text: string, style_spec: string, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	parts := strings.fields_proc(style_spec, proc(r: rune) -> bool {
		return r == ',' || r == ';' || r == ' ' || r == '\t' || r == '+'
	}, allocator)
	wrote_code := false
	for p in parts {
		code := ansi_code_for_token(p)
		if code != "" {
			if !wrote_code {
				strings.write_string(&b, "\x1b[")
				wrote_code = true
			} else {
				strings.write_byte(&b, ';')
			}
			strings.write_string(&b, code)
		}
	}
	if wrote_code {
		strings.write_byte(&b, 'm')
		strings.write_string(&b, text)
		strings.write_string(&b, "\x1b[0m")
		return strings.to_string(b)
	}
	return strings.clone(text, allocator)
}

coerce_printf_int :: proc(d: types.Data) -> i64 {
	if types.is_unboxed_adt(d.kind) do return 0
	#partial switch v in d.value {
	case i64:
		return v
	case f64:
		return i64(v)
	case rune:
		return i64(v)
	case bool:
		return 1 if v else 0
	}
	return 0
}

coerce_printf_float :: proc(d: types.Data) -> f64 {
	if types.is_unboxed_adt(d.kind) do return 0.0
	#partial switch v in d.value {
	case f64:
		return v
	case i64:
		return f64(v)
	case rune:
		return f64(v)
	}
	return 0.0
}

format_uint_base :: proc(u: u64, base: u64, upper: bool, allocator: mem.Allocator) -> string {
	if u == 0 {
		return "0"
	}
	digits := "0123456789ABCDEF" if upper else "0123456789abcdef"
	buf: [64]u8
	pos := len(buf)
	val := u
	for val > 0 {
		pos -= 1
		buf[pos] = digits[val % base]
		val /= base
	}
	return strings.clone_from_bytes(buf[pos:], allocator)
}

format_fixed_float :: proc(val: f64, prec: int, allocator: mem.Allocator) -> (sign: string, body: string) {
	if math.is_nan(val) {
		return "", "NaN"
	}
	if math.is_inf(val, 1) {
		return "", "Infinity"
	}
	if math.is_inf(val, -1) {
		return "-", "Infinity"
	}
	neg := val < 0 || (val == 0 && math.sign_bit_f64(val))
	abs_v := -val if neg else val
	p := prec
	if p < 0 do p = 0
	if p > 12 do p = 12

	scale := math.pow10_f64(f64(p))
	scaled := u64(math.round(abs_v * scale))
	scale_u := u64(math.round(scale))
	int_part := scaled / scale_u if scale_u > 0 else u64(math.round(abs_v))
	frac_part := scaled % scale_u if scale_u > 0 else 0

	b := strings.builder_make(allocator)
	strings.write_string(&b, format_uint_base(int_part, 10, false, allocator))
	if p > 0 {
		strings.write_byte(&b, '.')
		frac_str := format_uint_base(frac_part, 10, false, allocator)
		for _ in 0 ..< (p - len(frac_str)) {
			strings.write_byte(&b, '0')
		}
		strings.write_string(&b, frac_str)
	}
	return ("-" if neg else ""), strings.to_string(b)
}

write_padded_field :: proc(
	out: ^strings.Builder,
	prefix: string,
	core: string,
	width: int,
	left_align: bool,
	zero_pad: bool,
) {
	total := len(prefix) + len(core)
	if total >= width {
		strings.write_string(out, prefix)
		strings.write_string(out, core)
		return
	}
	pad := width - total
	if left_align {
		strings.write_string(out, prefix)
		strings.write_string(out, core)
		for _ in 0 ..< pad do strings.write_byte(out, ' ')
	} else if zero_pad {
		strings.write_string(out, prefix)
		for _ in 0 ..< pad do strings.write_byte(out, '0')
		strings.write_string(out, core)
	} else {
		for _ in 0 ..< pad do strings.write_byte(out, ' ')
		strings.write_string(out, prefix)
		strings.write_string(out, core)
	}
}

@(private = "file")
group_decimal_thousands :: proc(core: string, allocator: mem.Allocator) -> string {
	if len(core) == 0 || core[0] < '0' || core[0] > '9' {
		return core
	}
	int_end := strings.index_byte(core, '.')
	if int_end < 0 {
		int_end = len(core)
	}
	if int_end <= 3 {
		return core
	}
	commas := (int_end - 1) / 3
	b := strings.builder_make(0, len(core) + commas, allocator)
	first_group := int_end % 3
	if first_group == 0 {
		first_group = 3
	}
	strings.write_string(&b, core[:first_group])
	for pos := first_group; pos < int_end; pos += 3 {
		strings.write_byte(&b, ',')
		strings.write_string(&b, core[pos : pos + 3])
	}
	if int_end < len(core) {
		strings.write_string(&b, core[int_end:])
	}
	return strings.to_string(b)
}

format_printf :: proc(
	vm: ^VM,
	fmt_str: string,
	args: []types.Data,
	allocator: mem.Allocator,
) -> string {
	out := strings.builder_make(allocator)
	arg_idx := 0
	i := 0
	for i < len(fmt_str) {
		if fmt_str[i] != '%' {
			strings.write_byte(&out, fmt_str[i])
			i += 1
			continue
		}
		i += 1
		if i >= len(fmt_str) {
			strings.write_byte(&out, '%')
			break
		}
		if fmt_str[i] == '%' {
			strings.write_byte(&out, '%')
			i += 1
			continue
		}
		if fmt_str[i] == 'n' {
			strings.write_byte(&out, '\n')
			i += 1
			continue
		}

		left_align := false
		force_plus := false
		space_sign := false
		zero_pad := false
		group_thousands := false
		for i < len(fmt_str) {
			switch fmt_str[i] {
			case '-': left_align = true; i += 1; continue
			case '+': force_plus = true; i += 1; continue
			case ' ': space_sign = true; i += 1; continue
			case '0': zero_pad = true; i += 1; continue
			case ',': group_thousands = true; i += 1; continue
			}
			break
		}

		width := 0
		for i < len(fmt_str) && fmt_str[i] >= '0' && fmt_str[i] <= '9' {
			width = width * 10 + int(fmt_str[i] - '0')
			i += 1
		}

		has_prec := false
		prec := 0
		if i < len(fmt_str) && fmt_str[i] == '.' {
			has_prec = true
			i += 1
			for i < len(fmt_str) && fmt_str[i] >= '0' && fmt_str[i] <= '9' {
				prec = prec * 10 + int(fmt_str[i] - '0')
				i += 1
			}
		}

		if i >= len(fmt_str) {
			break
		}
		verb := fmt_str[i]
		i += 1

		assert_msg(arg_idx < len(args), "printf missing argument for format specifier", vm, allocator)
		arg := args[arg_idx]
		arg_idx += 1

		switch verb {
		case 's', 'v':
			s := format_data(vm, arg, allocator)
			if has_prec && prec < len(s) {
				s = s[:prec]
			}
			write_padded_field(&out, "", s, width, left_align, false)
		case 'd', 'i':
			iv := coerce_printf_int(arg)
			neg := iv < 0
			uv := u64(-iv) if neg else u64(iv)
			if neg && iv == min(i64) {
				uv = 9223372036854775808
			}
			prefix := "-" if neg else ("+" if force_plus else (" " if space_sign else ""))
			core := format_uint_base(uv, 10, false, allocator)
			if group_thousands {
				core = group_decimal_thousands(core, allocator)
			}
			write_padded_field(&out, prefix, core, width, left_align, zero_pad)
		case 'x', 'X':
			uv := transmute(u64)coerce_printf_int(arg)
			core := format_uint_base(uv, 16, verb == 'X', allocator)
			write_padded_field(&out, "", core, width, left_align, zero_pad)
		case 'b':
			uv := transmute(u64)coerce_printf_int(arg)
			core := format_uint_base(uv, 2, false, allocator)
			write_padded_field(&out, "", core, width, left_align, zero_pad)
		case 'o':
			uv := transmute(u64)coerce_printf_int(arg)
			core := format_uint_base(uv, 8, false, allocator)
			write_padded_field(&out, "", core, width, left_align, zero_pad)
		case 'f', 'F':
			fv := coerce_printf_float(arg)
			p := prec if has_prec else 6
			sgn, core := format_fixed_float(fv, p, allocator)
			if sgn == "" {
				sgn = "+" if force_plus else (" " if space_sign else "")
			}
			if group_thousands {
				core = group_decimal_thousands(core, allocator)
			}
			write_padded_field(&out, sgn, core, width, left_align, zero_pad)
		case 'c':
			r: rune
			if arg.kind == rune {
				r = arg.value.(rune)
			} else {
				r = rune(coerce_printf_int(arg))
			}
			enc, w := utf8.encode_rune(r)
			core := strings.clone_from_bytes(enc[:w], allocator)
			write_padded_field(&out, "", core, width, left_align, false)
		case 't':
			bstr := "true" if utils.to_bool(arg.value) else "false"
			write_padded_field(&out, "", bstr, width, left_align, false)
		case:
			s := format_data(vm, arg, allocator)
			write_padded_field(&out, "", s, width, left_align, false)
		}
	}
	return strings.to_string(out)
}

// ============================================================================
// StdIn / StdOut / StdErr / Console Member & Method Dispatch
// ============================================================================

eval_stdin_property :: proc(vm: ^VM, v: ^heap.Variant, member: string, allocator: mem.Allocator) -> (types.Data, bool) {
	s := get_in_stream(vm, v, allocator)
	switch member {
	case "hasNext", "hasNextLine":
		return types.data(stdin_has_next(vm, s), nil), true
	case "hasNextWord", "hasNextToken":
		return types.data(stdin_has_next_token(vm, s), nil), true
	case "eof", "isEOF":
		return types.data(!stdin_has_next(vm, s), nil), true
	case "isTty":
		if !s.is_os_stdin || vm.stdin_override != nil {
			return types.data(false, nil), true
		}
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return types.Data{}, true
		}
		return types.data(os_stream_is_tty(0), nil), true
	case "peek", "peekByte":
		return types.data(stdin_peek_byte(vm, s), nil), true
	case "toString":
		return types.Data{kind = string, value = strings.clone(format_io_variant(vm, v), allocator)}, true
	}
	return types.Data{}, false
}

eval_stdout_property :: proc(vm: ^VM, v: ^heap.Variant, member: string, allocator: mem.Allocator) -> (types.Data, bool) {
	s := get_out_stream(vm, v, allocator)
	switch member {
	case "output":
		if s.kind == .Buffer {
			return types.Data{kind = string, value = strings.clone_from_bytes(s.buf[:], allocator)}, true
		}
		return types.Data{kind = string, value = ""}, true
	case "size", "length", "bytesWritten":
		if s.kind == .Buffer {
			return types.data(i64(len(s.buf)), nil), true
		}
		return types.data(s.bytes_written, nil), true
	case "isBuffered":
		return types.data(s.kind == .Buffer || s.buffered, nil), true
	case "isTty":
		if s.kind == .Buffer {
			return types.data(false, nil), true
		}
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return types.Data{}, true
		}
		if s.kind == .Stderr {
			return types.data(os_stream_is_tty(2), nil), true
		}
		return types.data(!vm.capture_stdout && os_stream_is_tty(1), nil), true
	case "colorsEnabled":
		if s.kind == .Buffer {
			return types.data(false, nil), true
		}
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return types.Data{}, true
		}
		if s.kind == .Stderr {
			return types.data(os_term_colors_enabled(true), nil), true
		}
		return types.data(!vm.capture_stdout && os_term_colors_enabled(false), nil), true
	case "toString":
		return types.Data{kind = string, value = strings.clone(format_io_variant(vm, v), allocator)}, true
	}
	return types.Data{}, false
}

handle_io_get_member :: proc(vm: ^VM, receiver: types.Data, v: ^heap.Variant, member: string, allocator: mem.Allocator) -> bool {
	switch v.tag {
	case "IO#StdIn":
		if val, ok := eval_stdin_property(vm, v, member, allocator); ok {
			if vm.comptime_aborted do return true
			push(vm, val)
			return false
		}
		fmt.eprintfln("Unknown StdIn member '%s'", member)
		vm_fatal_exit(vm)

	case "IO#StdOut", "IO#StdErr":
		if val, ok := eval_stdout_property(vm, v, member, allocator); ok {
			if vm.comptime_aborted do return true
			push(vm, val)
			return false
		}
		fmt.eprintfln("Unknown %s member '%s'", variant_short_tag(v.tag), member)
		vm_fatal_exit(vm)

	case "IO#Console":
		if cval, ok_c := eval_console_property(vm, member); ok_c {
			if vm.comptime_aborted do return true
			push(vm, cval)
			return false
		}
		fmt.eprintfln("Unknown Console member '%s'", member)
		vm_fatal_exit(vm)
	}
	return false
}

eval_console_property :: proc(vm: ^VM, member: string) -> (types.Data, bool) {
	switch member {
	case "in":
		return alloc_io_variant(vm, "IO#StdIn"), true
	case "out":
		return alloc_io_variant(vm, "IO#StdOut"), true
	case "err":
		return alloc_io_variant(vm, "IO#StdErr"), true
	case "toString":
		return types.Data{kind = string, value = "Console"}, true
	case "isTty":
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return types.Data{}, true
		}
		return types.data(!vm.capture_stdout && os_stream_is_tty(1), nil), true
	case "isStdinTty":
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return types.Data{}, true
		}
		return types.data(vm.stdin_override == nil && os_stream_is_tty(0), nil), true
	case "isStderrTty":
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return types.Data{}, true
		}
		return types.data(os_stream_is_tty(2), nil), true
	case "colorsEnabled":
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return types.Data{}, true
		}
		return types.data(!vm.capture_stdout && os_term_colors_enabled(false), nil), true
	case "termSize":
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return types.Data{}, true
		}
		cols, rows, _ := os_term_get_size()
		return alloc_tuple2(vm, types.data(i64(cols), nil), types.data(i64(rows), nil)), true
	case "termSizeOpt":
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return types.Data{}, true
		}
		cols, rows, is_tty := os_term_get_size()
		if !is_tty || vm.capture_stdout {
			return alloc_none_variant(vm), true
		}
		return alloc_some_variant(vm, alloc_tuple2(vm, types.data(i64(cols), nil), types.data(i64(rows), nil))), true
	}
	return types.Data{}, false
}

console_read_password_internal :: proc(vm: ^VM, prompt: string, allocator: mem.Allocator) -> (string, bool) {
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return "", false
	}
	if len(prompt) > 0 {
		if !vm.capture_stdout && os_stream_is_tty(2) {
			_, _ = os.write_string(os.stderr, prompt)
		} else if len(vm.out_streams) > 0 {
			out_write_string(vm, &vm.out_streams[0], prompt)
			out_flush(vm, &vm.out_streams[0])
		}
	}
	if vm.stdin_override == nil && len(vm.in_streams) > 0 && vm.in_streams[0].is_os_stdin &&
	   vm.in_streams[0].pos >= len(vm.in_streams[0].buf) {
		pwd, eof, used_tty := os_term_read_password(allocator)
		if used_tty {
			return pwd, !eof
		}
	}
	if len(vm.in_streams) > 0 {
		return stdin_read_line(vm, &vm.in_streams[0], allocator)
	}
	return "", false
}


invoke_stdin_method :: proc(
	vm: ^VM,
	v: ^heap.Variant,
	method_name: string,
	arity: int,
	args: []types.Data,
	allocator: mem.Allocator,
) -> bool {
	if arity == 1 && method_name == "fromString" {
		src := utils.to_string(args[0].value)
		raw := make([dynamic]u8, len(src))
		copy(raw[:], transmute([]u8)src)
		new_idx := len(vm.in_streams)
		append(&vm.in_streams, InputStream{
			is_os_stdin = false,
			buf         = raw,
			pos         = 0,
			eof         = true,
		})
		push(vm, alloc_io_variant(vm, "IO#StdIn", new_idx))
		return false
	}

	s := get_in_stream(vm, v, allocator)

	if arity == 0 {
		if prop_val, ok_p := eval_stdin_property(vm, v, method_name, allocator); ok_p {
			if vm.comptime_aborted do return true
			push(vm, prop_val)
			return false
		}
		switch method_name {
		case "readLine":
			line, ok := stdin_read_line(vm, s, allocator)
			if vm.comptime_aborted do return true
			if !ok {
				push(vm, types.data(nil, nil))
			} else {
				push(vm, types.Data{kind = string, value = line})
			}
			return false
		case "readLineOpt":
			line, ok := stdin_read_line(vm, s, allocator)
			if vm.comptime_aborted do return true
			push(vm, alloc_some_variant(vm, types.Data{kind = string, value = line}) if ok else alloc_none_variant(vm))
			return false
		case "readAll":
			all := stdin_read_all(vm, s, allocator)
			if vm.comptime_aborted do return true
			push(vm, types.Data{kind = string, value = all})
			return false
		case "readLines":
			lst := stdin_read_lines(vm, s, allocator)
			if vm.comptime_aborted do return true
			push(vm, lst)
			return false
		case "readByte":
			b := stdin_read_byte(vm, s)
			if vm.comptime_aborted do return true
			push(vm, types.data(b, nil))
			return false
		case "readChar":
			r, ok := stdin_read_rune(vm, s)
			if vm.comptime_aborted do return true
			assert_msg(ok, "StdIn.readChar reached EOF", vm, allocator)
			push(vm, types.data(r, nil))
			return false
		case "readCharOpt":
			r, ok := stdin_read_rune(vm, s)
			if vm.comptime_aborted do return true
			push(vm, alloc_some_variant(vm, types.data(r, nil)) if ok else alloc_none_variant(vm))
			return false
		case "peekCharOpt":
			r, _, ok := stdin_peek_rune(vm, s)
			if vm.comptime_aborted do return true
			push(vm, alloc_some_variant(vm, types.data(r, nil)) if ok else alloc_none_variant(vm))
			return false
		case "skipWhitespace":
			n := stdin_skip_whitespace(vm, s)
			if vm.comptime_aborted do return true
			push(vm, types.data(n, nil))
			return false
		case "readWord", "readToken":
			w, ok := stdin_read_word(vm, s, allocator)
			if vm.comptime_aborted do return true
			if !ok {
				push(vm, types.data(nil, nil))
			} else {
				push(vm, types.Data{kind = string, value = w})
			}
			return false
		case "readWordOpt", "readTokenOpt":
			w, ok := stdin_read_word(vm, s, allocator)
			if vm.comptime_aborted do return true
			push(vm, alloc_some_variant(vm, types.Data{kind = string, value = w}) if ok else alloc_none_variant(vm))
			return false
		case "readInt", "readLong":
			line, ok := stdin_read_line(vm, s, allocator)
			if vm.comptime_aborted do return true
			assert_msg(ok, "StdIn.readInt reached EOF", vm, allocator)
			iv, ok_i := strconv.parse_i64_of_base(strings.trim_space(line), 10)
			assert_msg(ok_i, "StdIn.readInt failed to parse integer", vm, allocator)
			push(vm, types.data(iv, nil))
			return false
		case "readIntOpt", "readLongOpt":
			line, ok := stdin_read_line(vm, s, allocator)
			if vm.comptime_aborted do return true
			if !ok {
				push(vm, alloc_none_variant(vm))
				return false
			}
			iv, ok_i := strconv.parse_i64_of_base(strings.trim_space(line), 10)
			push(vm, alloc_some_variant(vm, types.data(iv, nil)) if ok_i else alloc_none_variant(vm))
			return false
		case "readDouble":
			line, ok := stdin_read_line(vm, s, allocator)
			if vm.comptime_aborted do return true
			assert_msg(ok, "StdIn.readDouble reached EOF", vm, allocator)
			fv, ok_f := strconv.parse_f64(strings.trim_space(line))
			assert_msg(ok_f, "StdIn.readDouble failed to parse float", vm, allocator)
			push(vm, types.data(fv, nil))
			return false
		case "readDoubleOpt":
			line, ok := stdin_read_line(vm, s, allocator)
			if vm.comptime_aborted do return true
			if !ok {
				push(vm, alloc_none_variant(vm))
				return false
			}
			fv, ok_f := strconv.parse_f64(strings.trim_space(line))
			push(vm, alloc_some_variant(vm, types.data(fv, nil)) if ok_f else alloc_none_variant(vm))
			return false
		case "readBoolean":
			line, ok := stdin_read_line(vm, s, allocator)
			if vm.comptime_aborted do return true
			assert_msg(ok, "StdIn.readBoolean reached EOF", vm, allocator)
			bv, ok_b := parse_bool_token(line)
			assert_msg(ok_b, "StdIn.readBoolean failed to parse boolean", vm, allocator)
			push(vm, types.data(bv, nil))
			return false
		case "readBooleanOpt":
			line, ok := stdin_read_line(vm, s, allocator)
			if vm.comptime_aborted do return true
			if !ok {
				push(vm, alloc_none_variant(vm))
				return false
			}
			bv, ok_b := parse_bool_token(line)
			push(vm, alloc_some_variant(vm, types.data(bv, nil)) if ok_b else alloc_none_variant(vm))
			return false
		case "nextInt":
			w, ok := stdin_read_word(vm, s, allocator)
			if vm.comptime_aborted do return true
			assert_msg(ok, "StdIn.nextInt reached EOF", vm, allocator)
			iv, ok_i := strconv.parse_i64_of_base(w, 10)
			assert_msg(ok_i, "StdIn.nextInt failed to parse integer", vm, allocator)
			push(vm, types.data(iv, nil))
			return false
		case "nextIntOpt":
			w, ok := stdin_read_word(vm, s, allocator)
			if vm.comptime_aborted do return true
			if !ok {
				push(vm, alloc_none_variant(vm))
				return false
			}
			iv, ok_i := strconv.parse_i64_of_base(w, 10)
			push(vm, alloc_some_variant(vm, types.data(iv, nil)) if ok_i else alloc_none_variant(vm))
			return false
		case "nextDouble":
			w, ok := stdin_read_word(vm, s, allocator)
			if vm.comptime_aborted do return true
			assert_msg(ok, "StdIn.nextDouble reached EOF", vm, allocator)
			fv, ok_f := strconv.parse_f64(w)
			assert_msg(ok_f, "StdIn.nextDouble failed to parse float", vm, allocator)
			push(vm, types.data(fv, nil))
			return false
		case "nextDoubleOpt":
			w, ok := stdin_read_word(vm, s, allocator)
			if vm.comptime_aborted do return true
			if !ok {
				push(vm, alloc_none_variant(vm))
				return false
			}
			fv, ok_f := strconv.parse_f64(w)
			push(vm, alloc_some_variant(vm, types.data(fv, nil)) if ok_f else alloc_none_variant(vm))
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "readLine":
			prompt := format_data(vm, args[0], allocator)
			out_write_string(vm, &vm.out_streams[0], prompt)
			out_flush(vm, &vm.out_streams[0])
			if vm.comptime_aborted do return true
			line, ok := stdin_read_line(vm, s, allocator)
			if vm.comptime_aborted do return true
			if !ok {
				push(vm, types.data(nil, nil))
			} else {
				push(vm, types.Data{kind = string, value = line})
			}
			return false
		case "readLineOpt":
			prompt := format_data(vm, args[0], allocator)
			out_write_string(vm, &vm.out_streams[0], prompt)
			out_flush(vm, &vm.out_streams[0])
			if vm.comptime_aborted do return true
			line, ok := stdin_read_line(vm, s, allocator)
			if vm.comptime_aborted do return true
			push(vm, alloc_some_variant(vm, types.Data{kind = string, value = line}) if ok else alloc_none_variant(vm))
			return false
		case "readN":
			cnt := int(utils.to_int(args[0].value))
			chunk := stdin_read_n(vm, s, cnt, allocator)
			if vm.comptime_aborted do return true
			push(vm, types.Data{kind = string, value = chunk})
			return false
		}
	}

	fmt.eprintfln("Unknown StdIn method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

invoke_stdout_method :: proc(
	vm: ^VM,
	v: ^heap.Variant,
	method_name: string,
	arity: int,
	args: []types.Data,
	allocator: mem.Allocator,
) -> bool {
	if arity == 0 && method_name == "buffer" {
		new_idx := len(vm.out_streams)
		append(&vm.out_streams, OutputStream{
			kind          = .Buffer,
			buffered      = true,
			buf           = make([dynamic]u8, 0, 128),
			bytes_written = 0,
		})
		push(vm, alloc_io_variant(vm, "IO#StdOut", new_idx))
		return false
	}

	s := get_out_stream(vm, v, allocator)

	if arity >= 1 {
		if method_name == "printf" {
			formatted := format_printf(vm, utils.to_string(args[0].value), args[1:], allocator)
			out_write_string(vm, s, formatted)
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		}
		if method_name == "format" {
			formatted := format_printf(vm, utils.to_string(args[0].value), args[1:], allocator)
			push(vm, types.Data{kind = string, value = formatted})
			return false
		}
	}

	if arity == 0 {
		if prop_val, ok_p := eval_stdout_property(vm, v, method_name, allocator); ok_p {
			if vm.comptime_aborted do return true
			push(vm, prop_val)
			return false
		}
		switch method_name {
		case "println", "newline":
			out_write_string(vm, s, "\n")
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		case "flush":
			out_flush(vm, s)
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		case "clear":
			clear(&s.buf)
			if s.kind == .Buffer {
				s.bytes_written = 0
			}
			push(vm, types.data(nil, nil))
			return false
		case "clearLine":
			out_write_string(vm, s, "\r\x1b[2K")
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		case "clearScreen":
			out_write_string(vm, s, "\x1b[2J\x1b[H")
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "print":
			out_write_string(vm, s, format_data(vm, args[0], allocator))
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		case "println":
			out_write_string(vm, s, format_data(vm, args[0], allocator))
			out_write_string(vm, s, "\n")
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		case "write":
			out_write_string(vm, s, utils.to_string(args[0].value))
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		case "writeChar":
			r: rune
			if args[0].kind == rune {
				r = args[0].value.(rune)
			} else {
				r = rune(utils.to_int(args[0].value))
			}
			enc, w := utf8.encode_rune(r)
			out_write_bytes(vm, s, enc[:w])
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		case "writeByte":
			b := [1]u8{u8(utils.to_int(args[0].value) & 0xFF)}
			out_write_bytes(vm, s, b[:])
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		case "writeBytes":
			if args[0].kind == types.ref {
				if bref_obj, bok := heap_lookup(vm, i64(args[0].value.(types.ref))); bok {
					if bbuf, is_bb := bref_obj.(^heap.Bytes); is_bb {
						out_write_bytes(vm, s, bbuf[:])
						if vm.comptime_aborted do return true
						push(vm, types.data(nil, nil))
						return false
					}
				}
			}
			elems := extract_seq_slice(vm, args[0], allocator)
			raw := make([]u8, len(elems), allocator)
			for el, idx in elems {
				if el.kind == rune {
					raw[idx] = u8(i32(el.value.(rune)) & 0xFF)
				} else {
					raw[idx] = u8(utils.to_int(el.value) & 0xFF)
				}
			}
			out_write_bytes(vm, s, raw)
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		case "printLines":
			elems := extract_seq_slice(vm, args[0], allocator)
			for el in elems {
				out_write_string(vm, s, format_data(vm, el, allocator))
				out_write_string(vm, s, "\n")
			}
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		case "setBuffered":
			en := utils.to_bool(args[0].value)
			if s.kind != .Buffer {
				if !en && s.buffered {
					out_flush(vm, s)
				}
				s.buffered = en
			}
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		}
	}

	if arity == 2 {
		switch method_name {
		case "printRepeat":
			unit := utils.to_string(args[0].value)
			cnt := int(utils.to_int(args[1].value))
			for _ in 0 ..< cnt {
				out_write_string(vm, s, unit)
			}
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		case "printJoined":
			elems := extract_seq_slice(vm, args[0], allocator)
			sep := utils.to_string(args[1].value)
			for el, idx in elems {
				if idx > 0 {
					out_write_string(vm, s, sep)
				}
				out_write_string(vm, s, format_data(vm, el, allocator))
			}
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		case "printStyled":
			styled := format_ansi_styled(format_data(vm, args[0], allocator), utils.to_string(args[1].value), allocator)
			out_write_string(vm, s, styled)
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		case "printlnStyled":
			styled := format_ansi_styled(format_data(vm, args[0], allocator), utils.to_string(args[1].value), allocator)
			out_write_string(vm, s, styled)
			out_write_string(vm, s, "\n")
			if vm.comptime_aborted do return true
			push(vm, types.data(nil, nil))
			return false
		case "styled":
			styled := format_ansi_styled(format_data(vm, args[0], allocator), utils.to_string(args[1].value), allocator)
			push(vm, types.Data{kind = string, value = styled})
			return false
		case "styledAuto":
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return true
			}
			plain := format_data(vm, args[0], allocator)
			use_ansi := false
			if s.kind == .Stderr {
				use_ansi = os_term_colors_enabled(true)
			} else if s.kind == .Stdout {
				use_ansi = !vm.capture_stdout && os_term_colors_enabled(false)
			}
			out_s := format_ansi_styled(plain, utils.to_string(args[1].value), allocator) if use_ansi else plain
			push(vm, types.Data{kind = string, value = out_s})
			return false
		}
	}

	if arity > 2 && (method_name == "styled" || method_name == "styledAuto" || method_name == "printStyled" || method_name == "printlnStyled") {
		if method_name == "styledAuto" && vm.comptime_mode {
			vm.comptime_aborted = true
			return true
		}
		sb := strings.builder_make(allocator)
		for i in 1 ..< arity {
			if i > 1 do strings.write_byte(&sb, ' ')
			strings.write_string(&sb, utils.to_string(args[i].value))
		}
		plain := format_data(vm, args[0], allocator)
		if method_name == "styledAuto" {
			use_ansi := (s.kind == .Stderr && os_term_colors_enabled(true)) || (s.kind == .Stdout && !vm.capture_stdout && os_term_colors_enabled(false))
			push(vm, types.Data{kind = string, value = format_ansi_styled(plain, strings.to_string(sb), allocator) if use_ansi else plain})
			return false
		}
		styled := format_ansi_styled(plain, strings.to_string(sb), allocator)
		if method_name == "styled" {
			push(vm, types.Data{kind = string, value = styled})
			return false
		}
		out_write_string(vm, s, styled)
		if method_name == "printlnStyled" {
			out_write_string(vm, s, "\n")
		}
		if vm.comptime_aborted do return true
		push(vm, types.data(nil, nil))
		return false
	}

	fmt.eprintfln("Unknown %s method: %s/%d", variant_short_tag(v.tag), method_name, arity)
	vm_fatal_exit(vm)
}

handle_io_invoke_method :: proc(
	vm: ^VM,
	v: ^heap.Variant,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args := make([]types.Data, arity, allocator)
	for i := arity - 1; i >= 0; i -= 1 {
		args[i] = pop(vm, allocator)
	}
	_ = pop(vm, allocator) // pop receiver

	switch v.tag {
	case "IO#StdIn":
		return invoke_stdin_method(vm, v, method_name, arity, args, allocator)
	case "IO#StdOut", "IO#StdErr":
		return invoke_stdout_method(vm, v, method_name, arity, args, allocator)
	case "IO#Console":
		if arity == 0 {
			if cval, ok_c := eval_console_property(vm, method_name); ok_c {
				if vm.comptime_aborted do return true
				push(vm, cval)
				return false
			}
		}
		if (method_name == "readPassword" || method_name == "readPasswordOpt") && (arity == 0 || arity == 1) {
			prompt := format_data(vm, args[0], allocator) if arity == 1 else ""
			pwd, ok_p := console_read_password_internal(vm, prompt, allocator)
			if vm.comptime_aborted do return true
			if method_name == "readPasswordOpt" {
				push(vm, alloc_some_variant(vm, types.Data{kind = string, value = pwd}) if ok_p else alloc_none_variant(vm))
			} else {
				push(vm, types.Data{kind = string, value = pwd if ok_p else ""})
			}
			return false
		}
		switch method_name {
		case "readLine", "readLineOpt", "readInt", "readLong", "readDouble", "readBoolean", "readWord", "readAll", "readLines":
			tmp_in := heap.Variant{tag = "IO#StdIn"}
			return invoke_stdin_method(vm, &tmp_in, method_name, arity, args, allocator)
		case:
			tmp_out := heap.Variant{tag = "IO#StdOut"}
			return invoke_stdout_method(vm, &tmp_out, method_name, arity, args, allocator)
		}
	}
	fmt.eprintfln("Unknown IO method '%s'/%d on %s", method_name, arity, v.tag)
	vm_fatal_exit(vm)
}
