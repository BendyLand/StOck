package vm

import "base:runtime"
import "core:crypto/tls"
import "core:crypto/x509"
import "core:encoding/pem"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:mem/virtual"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Built-in `Net` (`std.net`: DNS, TCP, TLS 1.3, UDP) & `Http` (`std.http`)
// Producing typed `NetError` ADT values (`Result[..., NetError]`)
// ============================================================================

is_net_http_module_tag :: proc(tag: string) -> bool {
	return tag == "Net#Module" || tag == "Http#Module"
}

// ============================================================================
// 1. Typed `NetError` Construction & Odin `net.Network_Error` / `tls.Error` Mapping
// ============================================================================

make_net_error :: proc(vm: ^VM, kind: string, msg: string, allocator: mem.Allocator) -> types.Data {
	tag := fmt.aprintf("NetError#%s", kind, allocator = allocator)
	return alloc_variant_1(vm, tag, types.Data{kind = string, value = strings.clone(msg, allocator)})
}

map_odin_net_error :: proc(vm: ^VM, err: net.Network_Error, ctx_label: string, allocator: mem.Allocator) -> types.Data {
	kind := "Other"
	detail := fmt.aprintf("%v", err, allocator = allocator)

	switch e in err {
	case net.Dial_Error:
		#partial switch e {
		case .Refused:             kind = "ConnectionRefused"
		case .Reset:               kind = "ConnectionReset"
		case .Timeout:             kind = "TimedOut"
		case .Network_Unreachable,
		     .Host_Unreachable:    kind = "NetworkUnreachable"
		case .Address_In_Use:      kind = "AddressInUse"
		case .Invalid_Argument,
		     .Port_Required:       kind = "InvalidAddress"
		}
	case net.Bind_Error:
		#partial switch e {
		case .Address_In_Use,
		     .Already_Bound:       kind = "AddressInUse"
		case .Insufficient_Permissions_For_Address:
			kind = "PermissionDenied"
		case .Network_Unreachable: kind = "NetworkUnreachable"
		case .Invalid_Argument:    kind = "InvalidAddress"
		}
	case net.Listen_Error:
		#partial switch e {
		case .Address_In_Use:      kind = "AddressInUse"
		case .Network_Unreachable: kind = "NetworkUnreachable"
		case .Invalid_Argument:    kind = "InvalidAddress"
		}
	case net.Accept_Error:
		#partial switch e {
		case .Timeout, .Would_Block:
			kind = "TimedOut"
		case .Aborted:             kind = "ConnectionReset"
		case .Network_Unreachable: kind = "NetworkUnreachable"
		}
	case net.TCP_Recv_Error:
		#partial switch e {
		case .Timeout, .Would_Block:
			kind = "TimedOut"
		case .Connection_Closed:   kind = "ConnectionReset"
		case .Not_Connected:       kind = "Closed"
		case .Network_Unreachable: kind = "NetworkUnreachable"
		}
	case net.UDP_Recv_Error:
		#partial switch e {
		case .Timeout, .Would_Block:
			kind = "TimedOut"
		case .Connection_Refused:  kind = "ConnectionRefused"
		case .Network_Unreachable: kind = "NetworkUnreachable"
		}
	case net.TCP_Send_Error:
		#partial switch e {
		case .Timeout, .Would_Block:
			kind = "TimedOut"
		case .Connection_Closed:   kind = "ConnectionReset"
		case .Not_Connected:       kind = "Closed"
		case .Network_Unreachable,
		     .Host_Unreachable:    kind = "NetworkUnreachable"
		}
	case net.UDP_Send_Error:
		#partial switch e {
		case .Timeout, .Would_Block:
			kind = "TimedOut"
		case .Connection_Refused:  kind = "ConnectionRefused"
		case .Network_Unreachable,
		     .Host_Unreachable:    kind = "NetworkUnreachable"
		}
	case net.Create_Socket_Error:
		#partial switch e {
		case .Insufficient_Permissions: kind = "PermissionDenied"
		case .Network_Unreachable:      kind = "NetworkUnreachable"
		}
	case net.Parse_Endpoint_Error:
		kind = "InvalidAddress"
	case net.Resolve_Error:
		kind = "HostNotFound"
	case net.DNS_Error:
		kind = "HostNotFound"
	case net.Shutdown_Error:
		if e == .Connection_Closed do kind = "Closed"
	case net.Interfaces_Error, net.Socket_Info_Error, net.Socket_Option_Error, net.Set_Blocking_Error:
		kind = "Other"
	}

	msg := fmt.aprintf("%s: %s", ctx_label, detail, allocator = allocator) if len(ctx_label) > 0 else detail
	return make_net_error(vm, kind, msg, allocator)
}

map_odin_tls_error :: proc(vm: ^VM, err: tls.Error, ctx_label: string, allocator: mem.Allocator) -> types.Data {
	#partial switch e in err {
	case net.TCP_Send_Error:
		return map_odin_net_error(vm, e, ctx_label, allocator)
	case net.TCP_Recv_Error:
		return map_odin_net_error(vm, e, ctx_label, allocator)
	case io.Error:
		if e == .Closed {
			return make_net_error(vm, "Closed", fmt.aprintf("%s: TLS stream closed", ctx_label, allocator = allocator), allocator)
		}
	}
	msg := fmt.aprintf("%s: TLS error (%v)", ctx_label, err, allocator = allocator)
	return make_net_error(vm, "TlsError", msg, allocator)
}

// ============================================================================
// 2. Socket Handle Lifecycle & Endpoint Parsing
// ============================================================================

net_socket_cleanup :: proc(ns: ^heap.NetSocket) {
	if ns == nil || ns.closed do return
	ns.closed = true
	switch ns.kind {
	case .TlsStream:
		if ns.tls_ptr != nil {
			ts := (^tls.Socket)(ns.tls_ptr)
			tls.close(ts)
			free(ts)
			ns.tls_ptr = nil
		}
	case .TcpStream, .TcpListener:
		if ns.sock_fd != 0 {
			net.close(net.TCP_Socket(net.Socket(ns.sock_fd)))
			ns.sock_fd = 0
		}
	case .UdpSocket:
		if ns.sock_fd != 0 {
			net.close(net.UDP_Socket(net.Socket(ns.sock_fd)))
			ns.sock_fd = 0
		}
	case .UnixStream, .UnixListener:
		if ns.sock_fd != 0 {
			os_unix_close(ns.sock_fd)
			ns.sock_fd = 0
		}
	}
}

alloc_unix_socket_obj :: proc(
	vm: ^VM,
	kind: heap.NetSocketKind,
	sock_fd: i64,
	sock_path: string,
) -> (^heap.NetSocket, types.Data) {
	ns := new(heap.NetSocket)
	ns.kind = kind
	ns.closed = false
	ns.sock_fd = sock_fd
	ns.cleanup_fn = net_socket_cleanup
	ns.local_addr = strings.clone(sock_path, context.allocator)
	ns.peer_addr = strings.clone(sock_path, context.allocator)
	id := alloc_heap_obj(vm, ns)
	return ns, types.data(types.ref(id), nil)
}

alloc_net_socket_obj :: proc(
	vm: ^VM,
	kind: heap.NetSocketKind,
	sock_fd: i64,
	local_ep: net.Endpoint,
	peer_ep: net.Endpoint,
	tls_ptr: rawptr = nil,
) -> (^heap.NetSocket, types.Data) {
	ns := new(heap.NetSocket)
	ns.kind = kind
	ns.closed = false
	ns.sock_fd = sock_fd
	ns.tls_ptr = tls_ptr
	ns.cleanup_fn = net_socket_cleanup
	if local_ep.address != nil {
		ns.local_addr = net.address_to_string(local_ep.address, context.allocator)
		ns.local_port = local_ep.port
	} else {
		ns.local_addr = strings.clone("")
	}
	if peer_ep.address != nil {
		ns.peer_addr = net.address_to_string(peer_ep.address, context.allocator)
		ns.peer_port = peer_ep.port
	} else {
		ns.peer_addr = strings.clone("")
	}
	id := alloc_heap_obj(vm, ns)
	return ns, types.data(types.ref(id), nil)
}

resolve_endpoint_arg :: proc(host_or_ep: string, explicit_port: int, has_explicit_port: bool) -> (net.Endpoint, net.Network_Error) {
	target, perr := net.parse_hostname_or_endpoint(host_or_ep)
	if perr != nil {
		return {}, perr
	}
	switch t in target {
	case net.Endpoint:
		ep := t
		if has_explicit_port {
			ep.port = explicit_port
		}
		return ep, nil
	case net.Host:
		port := explicit_port if has_explicit_port else t.port
		if strings.equal_fold(t.hostname, "localhost") {
			return net.Endpoint{address = net.IP4_Loopback, port = port}, nil
		}
		ep4, ep6, rerr := net.resolve(t.hostname)
		if rerr != nil {
			return {}, rerr
		}
		ep := ep4 if ep4.address != nil else ep6
		ep.port = port
		return ep, nil
	}
	return {}, net.Resolve_Error.Unable_To_Resolve
}

tls_roots_mutex:       sync.Mutex
tls_roots_arena:       virtual.Arena
tls_roots_arena_ready: bool
tls_roots_cached_path: string
tls_roots_cached:      []^x509.Certificate

@(fini)
cleanup_cached_tls_trust_roots :: proc "contextless" () {
	context = runtime.default_context()
	if tls_roots_arena_ready {
		virtual.arena_free_all(&tls_roots_arena)
		virtual.arena_destroy(&tls_roots_arena)
		tls_roots_arena_ready = false
		tls_roots_cached = nil
		tls_roots_cached_path = ""
	}
}

resolve_system_ca_bundle_path :: proc(scratch_alloc: mem.Allocator) -> string {
	for env_var in ([?]string{"SSL_CERT_FILE", "CURL_CA_BUNDLE"}) {
		if env_p, has_env := os.lookup_env_alloc(env_var, scratch_alloc); has_env && len(env_p) > 0 && os.exists(env_p) {
			return env_p
		}
	}
	candidates := [?]string{
		"/etc/ssl/certs/ca-certificates.crt",
		"/etc/pki/tls/certs/ca-bundle.crt",
		"/etc/ssl/cert.pem",
		"/etc/ssl/ca-bundle.pem",
		"C:/Program Files/Git/mingw64/etc/ssl/certs/ca-bundle.crt",
		"C:/Program Files/Git/usr/ssl/certs/ca-bundle.crt",
		"C:/msys64/usr/ssl/certs/ca-bundle.crt",
	}
	for cp in candidates {
		if os.exists(cp) {
			return cp
		}
	}
	return ""
}

load_system_trust_roots :: proc(scratch_alloc: mem.Allocator) -> []^x509.Certificate {
	bundle_path := resolve_system_ca_bundle_path(scratch_alloc)
	if bundle_path == "" {
		return nil
	}

	sync.mutex_lock(&tls_roots_mutex)
	defer sync.mutex_unlock(&tls_roots_mutex)

	if tls_roots_arena_ready && tls_roots_cached_path == bundle_path {
		return tls_roots_cached
	}

	if !tls_roots_arena_ready {
		if virtual.arena_init_growing(&tls_roots_arena) != nil {
			return nil
		}
		tls_roots_arena_ready = true
	} else {
		virtual.arena_free_all(&tls_roots_arena)
		tls_roots_cached = nil
		tls_roots_cached_path = ""
	}

	cache_alloc := virtual.arena_allocator(&tls_roots_arena)
	pem_bytes, rerr := os.read_entire_file_from_path(bundle_path, scratch_alloc)
	if rerr != nil || len(pem_bytes) == 0 {
		return nil
	}
	roots := make([dynamic]^x509.Certificate, 0, 128, cache_alloc)
	rest := pem_bytes
	for len(rest) > 0 {
		blk, next_rest, derr := pem.decode(rest, cache_alloc)
		if derr != nil || blk == nil {
			break
		}
		rest = next_rest
		if blk.label == pem.LABEL_CERTIFICATE && len(blk.data) > 0 {
			if parsed, cerr := x509.parse(blk.data[:], cache_alloc); cerr == .None {
				cptr := new(x509.Certificate, cache_alloc)
				cptr^ = parsed
				append(&roots, cptr)
			}
		}
	}
	tls_roots_cached_path = strings.clone(bundle_path, cache_alloc)
	tls_roots_cached = roots[:]
	return tls_roots_cached
}

dial_tcp_or_tls_internal :: proc(
	vm: ^VM,
	host: string,
	port: int,
	use_tls: bool,
	verify_certs: bool,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (types.Data, types.Data, bool) {
	ep, rerr := resolve_endpoint_arg(host, port, true)
	if rerr != nil {
		return types.Data{}, map_odin_net_error(vm, rerr, host, allocator), false
	}
	if ep.port <= 0 || ep.port > 65535 {
		return types.Data{}, make_net_error(vm, "InvalidAddress", fmt.aprintf("Invalid TCP port %d", ep.port, allocator = allocator), allocator), false
	}
	tcp_sock, derr := net.dial_tcp_from_endpoint(ep)
	if derr != nil {
		return types.Data{}, map_odin_net_error(vm, derr, fmt.aprintf("%s:%d", host, port, allocator = allocator), allocator), false
	}
	if timeout_ms > 0 {
		dur := time.Duration(timeout_ms) * time.Millisecond
		_ = net.set_option(tcp_sock, .Receive_Timeout, dur)
		_ = net.set_option(tcp_sock, .Send_Timeout, dur)
	}
	local_ep, _ := net.bound_endpoint(tcp_sock)
	peer_ep, _ := net.peer_endpoint(tcp_sock)
	if peer_ep.address == nil do peer_ep = ep

	if !use_tls {
		_, sref := alloc_net_socket_obj(vm, .TcpStream, i64(net.Socket(tcp_sock)), local_ep, peer_ep)
		return sref, types.Data{}, true
	}

	roots: []^x509.Certificate = nil
	skip_verify := !verify_certs
	if verify_certs {
		roots = load_system_trust_roots(allocator)
		if len(roots) == 0 {
			net.close(tcp_sock)
			return types.Data{}, make_net_error(
				vm,
				"TlsError",
				fmt.aprintf("%s: TLS verification enabled, but no trusted CA certificate bundle was found (set SSL_CERT_FILE to a PEM CA bundle or pass verifyTls = false)", host, allocator = allocator),
				allocator,
			), false
		}
	}
	ts := new(tls.Socket)
	herr := tls.client_handshake(
		ts,
		tcp_sock,
		host,
		roots,
		nil,
		skip_verify,
		nil,
		context.allocator,
	)
	if herr != nil {
		tls.close(ts)
		net.close(tcp_sock)
		free(ts)
		return types.Data{}, map_odin_tls_error(vm, herr, host, allocator), false
	}
	_, sref := alloc_net_socket_obj(vm, .TlsStream, i64(net.Socket(tcp_sock)), local_ep, peer_ep, rawptr(ts))
	return sref, types.Data{}, true
}

// ============================================================================
// 3. Stream Read / Write Primitives (Shared by `TcpStream` and `Http`)
// ============================================================================

net_stream_write_all :: proc(vm: ^VM, ns: ^heap.NetSocket, data: []u8, allocator: mem.Allocator) -> (int, types.Data, bool) {
	if ns.closed {
		return 0, make_net_error(vm, "Closed", "Socket is closed", allocator), false
	}
	if len(data) == 0 {
		return 0, types.Data{}, true
	}
	if ns.kind == .TlsStream {
		ts := (^tls.Socket)(ns.tls_ptr)
		written := 0
		for written < len(data) {
			n, terr := tls.send(ts, data[written:])
			if n > 0 do written += n
			if terr != nil {
				return written, map_odin_tls_error(vm, terr, "TcpStream.write", allocator), false
			}
			if n == 0 do break
		}
		return written, types.Data{}, true
	}
	if ns.kind == .UnixStream {
		n, ekind, emsg, ok := os_unix_send(ns.sock_fd, data)
		if !ok {
			return n, make_net_error(vm, ekind, fmt.aprintf("UnixStream.write: %s", emsg, allocator = allocator), allocator), false
		}
		return n, types.Data{}, true
	}
	sock := net.TCP_Socket(net.Socket(ns.sock_fd))
	n, serr := net.send_tcp(sock, data)
	if serr != nil {
		return n, map_odin_net_error(vm, serr, "TcpStream.write", allocator), false
	}
	return n, types.Data{}, true
}

// Raw unbuffered receive of up to `len(dst)` bytes; returns `(0, {}, true)` on clean EOF.
net_stream_recv_once :: proc(vm: ^VM, ns: ^heap.NetSocket, dst: []u8, allocator: mem.Allocator) -> (int, types.Data, bool) {
	if ns.closed {
		return 0, make_net_error(vm, "Closed", "Socket is closed", allocator), false
	}
	if len(dst) == 0 {
		return 0, types.Data{}, true
	}
	if ns.kind == .TlsStream {
		ts := (^tls.Socket)(ns.tls_ptr)
		n, terr := tls.recv(ts, dst)
		if terr == tls.Protocol_Error.Close_Notify || terr == io.Error.EOF {
			return n, types.Data{}, true
		}
		if terr != nil {
			return n, map_odin_tls_error(vm, terr, "TcpStream.read", allocator), false
		}
		return n, types.Data{}, true
	}
	if ns.kind == .UnixStream {
		n, ekind, emsg, ok := os_unix_recv(ns.sock_fd, dst)
		if !ok {
			return n, make_net_error(vm, ekind, fmt.aprintf("UnixStream.read: %s", emsg, allocator = allocator), allocator), false
		}
		return n, types.Data{}, true
	}
	sock := net.TCP_Socket(net.Socket(ns.sock_fd))
	n, rerr := net.recv_tcp(sock, dst)
	if rerr != nil {
		return n, map_odin_net_error(vm, rerr, "TcpStream.read", allocator), false
	}
	return n, types.Data{}, true
}

net_stream_read_some :: proc(vm: ^VM, ns: ^heap.NetSocket, max_bytes: int, allocator: mem.Allocator) -> ([]u8, types.Data, bool) {
	if max_bytes <= 0 {
		return nil, types.Data{}, true
	}
	if ns.rx_pos < len(ns.rx_buf) {
		avail := len(ns.rx_buf) - ns.rx_pos
		take := min(avail, max_bytes)
		out := make([]u8, take, allocator)
		copy(out, ns.rx_buf[ns.rx_pos : ns.rx_pos + take])
		ns.rx_pos += take
		if ns.rx_pos >= len(ns.rx_buf) {
			clear(&ns.rx_buf)
			ns.rx_pos = 0
		}
		return out, types.Data{}, true
	}
	out := make([]u8, max_bytes, allocator)
	n, nerr, ok := net_stream_recv_once(vm, ns, out, allocator)
	if !ok do return nil, nerr, false
	return out[:n], types.Data{}, true
}

net_stream_read_exact :: proc(vm: ^VM, ns: ^heap.NetSocket, exact_n: int, allocator: mem.Allocator) -> ([]u8, types.Data, bool) {
	if exact_n <= 0 {
		return nil, types.Data{}, true
	}
	out := make([]u8, exact_n, allocator)
	filled := 0
	if ns.rx_pos < len(ns.rx_buf) {
		take := min(len(ns.rx_buf) - ns.rx_pos, exact_n)
		copy(out[:take], ns.rx_buf[ns.rx_pos : ns.rx_pos + take])
		ns.rx_pos += take
		filled += take
		if ns.rx_pos >= len(ns.rx_buf) {
			clear(&ns.rx_buf)
			ns.rx_pos = 0
		}
	}
	for filled < exact_n {
		n, nerr, ok := net_stream_recv_once(vm, ns, out[filled:], allocator)
		if !ok do return nil, nerr, false
		if n == 0 {
			return nil, make_net_error(vm, "ConnectionReset", fmt.aprintf("Unexpected EOF after %d of %d bytes", filled, exact_n, allocator = allocator), allocator), false
		}
		filled += n
	}
	return out, types.Data{}, true
}

net_stream_read_all :: proc(vm: ^VM, ns: ^heap.NetSocket, max_bytes: int, allocator: mem.Allocator) -> ([]u8, types.Data, bool) {
	acc := make([dynamic]u8, 0, 4096, allocator)
	if ns.rx_pos < len(ns.rx_buf) {
		append(&acc, ..ns.rx_buf[ns.rx_pos:])
		clear(&ns.rx_buf)
		ns.rx_pos = 0
	}
	chunk := make([]u8, 8192, allocator)
	for len(acc) < max_bytes {
		want := min(len(chunk), max_bytes - len(acc))
		n, nerr, ok := net_stream_recv_once(vm, ns, chunk[:want], allocator)
		if !ok do return nil, nerr, false
		if n == 0 do break
		append(&acc, ..chunk[:n])
	}
	return acc[:], types.Data{}, true
}

net_stream_read_line :: proc(vm: ^VM, ns: ^heap.NetSocket, allocator: mem.Allocator) -> (string, bool, types.Data, bool) {
	line_b := make([dynamic]u8, 0, 128, allocator)
	chunk := make([]u8, 4096, allocator)
	saw_any := false
	for {
		for ns.rx_pos < len(ns.rx_buf) {
			saw_any = true
			ch := ns.rx_buf[ns.rx_pos]
			ns.rx_pos += 1
			if ns.rx_pos >= len(ns.rx_buf) {
				clear(&ns.rx_buf)
				ns.rx_pos = 0
			}
			if ch == '\n' {
				if len(line_b) > 0 && line_b[len(line_b) - 1] == '\r' {
					resize(&line_b, len(line_b) - 1)
				}
				return string(line_b[:]), true, types.Data{}, true
			}
			append(&line_b, ch)
		}
		n, nerr, ok := net_stream_recv_once(vm, ns, chunk[:], allocator)
		if !ok do return "", false, nerr, false
		if n == 0 {
			if !saw_any && len(line_b) == 0 {
				return "", false, types.Data{}, true
			}
			if len(line_b) > 0 && line_b[len(line_b) - 1] == '\r' {
				resize(&line_b, len(line_b) - 1)
			}
			return string(line_b[:]), true, types.Data{}, true
		}
		append(&ns.rx_buf, ..chunk[:n])
	}
}

// ============================================================================
// 4. Net#Module & NetSocket Instance Dispatch
// ============================================================================

handle_net_module_get_member :: proc(vm: ^VM, member: string) -> bool {
	if member == "toString" {
		push(vm, types.Data{kind = string, value = "Net"})
		return false
	}
	fmt.eprintfln("Unknown Net member '%s'", member)
	vm_fatal_exit(vm)
}

handle_net_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if arity == 0 && method_name == "toString" {
		_ = pop(vm, allocator)
		push(vm, types.Data{kind = string, value = "Net"})
		return false
	}

	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}

	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	// DNS Resolution
	if arity == 1 && (method_name == "resolve" || method_name == "resolveIp4" || method_name == "resolveIp6") {
		host := strings.trim_space(utils.to_string(args[0].value))
		if strings.equal_fold(host, "localhost") {
			if method_name == "resolveIp4" {
				push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = "127.0.0.1"}))
				return false
			}
			if method_name == "resolveIp6" {
				push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = "::1"}))
				return false
			}
			addrs := [1]types.Data{types.Data{kind = string, value = "127.0.0.1"}}
			push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, addrs[:])))
			return false
		}
		if method_name == "resolveIp4" {
			ep4, rerr := net.resolve_ip4(host)
			if rerr != nil || ep4.address == nil {
				push(vm, alloc_err_variant(vm, map_odin_net_error(vm, rerr if rerr != nil else net.Resolve_Error.Unable_To_Resolve, host, allocator)))
			} else {
				push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = net.address_to_string(ep4.address, allocator)}))
			}
			return false
		}
		if method_name == "resolveIp6" {
			ep6, rerr := net.resolve_ip6(host)
			if rerr != nil || ep6.address == nil {
				push(vm, alloc_err_variant(vm, map_odin_net_error(vm, rerr if rerr != nil else net.Resolve_Error.Unable_To_Resolve, host, allocator)))
			} else {
				push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = net.address_to_string(ep6.address, allocator)}))
			}
			return false
		}
		ep4, ep6, rerr := net.resolve(host)
		if rerr != nil || (ep4.address == nil && ep6.address == nil) {
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, rerr if rerr != nil else net.Resolve_Error.Unable_To_Resolve, host, allocator)))
			return false
		}
		out := make([dynamic]types.Data, 0, 2, allocator)
		if ep4.address != nil {
			append(&out, types.Data{kind = string, value = net.address_to_string(ep4.address, allocator)})
		}
		if ep6.address != nil {
			append(&out, types.Data{kind = string, value = net.address_to_string(ep6.address, allocator)})
		}
		push(vm, alloc_ok_variant(vm, make_list_from_slice(vm, out[:])))
		return false
	}

	// TCP Connect (`Net.connect("host:port")` or `Net.connect(host, port, timeoutMs?)`)
	if (method_name == "connect" || method_name == "dialTcp") && (arity >= 1 && arity <= 3) {
		host_in := utils.to_string(args[0].value)
		port := 0
		has_p := false
		timeout_ms := 0
		if arity >= 2 {
			port = int(utils.to_int(args[1].value))
			has_p = true
		}
		if arity == 3 {
			timeout_ms = int(utils.to_int(args[2].value))
		}
		ep, rerr := resolve_endpoint_arg(host_in, port, has_p)
		if rerr != nil {
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, rerr, host_in, allocator)))
			return false
		}
		if ep.port <= 0 || ep.port > 65535 {
			push(vm, alloc_err_variant(vm, make_net_error(vm, "InvalidAddress", "TCP port is required (1..65535)", allocator)))
			return false
		}
		tcp_sock, derr := net.dial_tcp_from_endpoint(ep)
		if derr != nil {
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, derr, host_in, allocator)))
			return false
		}
		if timeout_ms > 0 {
			dur := time.Duration(timeout_ms) * time.Millisecond
			_ = net.set_option(tcp_sock, .Receive_Timeout, dur)
			_ = net.set_option(tcp_sock, .Send_Timeout, dur)
		}
		local_ep, _ := net.bound_endpoint(tcp_sock)
		peer_ep, _ := net.peer_endpoint(tcp_sock)
		if peer_ep.address == nil do peer_ep = ep
		_, sref := alloc_net_socket_obj(vm, .TcpStream, i64(net.Socket(tcp_sock)), local_ep, peer_ep)
		push(vm, alloc_ok_variant(vm, sref))
		return false
	}

	// TLS 1.3 Connect (`Net.connectTls(host, port = 443, verifyCerts = true)`)
	if method_name == "connectTls" && (arity >= 1 && arity <= 3) {
		host := utils.to_string(args[0].value)
		port := int(utils.to_int(args[1].value)) if arity >= 2 else 443
		verify := utils.to_bool(args[2].value) if arity == 3 else true
		sref, nerr, ok := dial_tcp_or_tls_internal(vm, host, port, true, verify, 30_000, allocator)
		if !ok {
			push(vm, alloc_err_variant(vm, nerr))
		} else {
			push(vm, alloc_ok_variant(vm, sref))
		}
		return false
	}

	// TCP Listener (`Net.listen("127.0.0.1:0")` or `Net.listen("127.0.0.1", 8080)`)
	if (method_name == "listen" || method_name == "listenTcp") && (arity == 1 || arity == 2) {
		addr_in := utils.to_string(args[0].value)
		port := int(utils.to_int(args[1].value)) if arity == 2 else 0
		ep, rerr := resolve_endpoint_arg(addr_in, port, arity == 2)
		if rerr != nil {
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, rerr, addr_in, allocator)))
			return false
		}
		sock, cerr := net.create_socket(net.family_from_endpoint(ep), .TCP)
		if cerr != nil {
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, cerr, addr_in, allocator)))
			return false
		}
		tcp_sock := sock.(net.TCP_Socket)
		_ = net.set_option(tcp_sock, .Reuse_Address, true)
		if berr := net.bind(tcp_sock, ep); berr != nil {
			net.close(tcp_sock)
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, berr, addr_in, allocator)))
			return false
		}
		// Odin's `listen_tcp` binds + listens in one step, or let's check: if `ep.port == 0` works with `net.listen_tcp(ep)`:
		// Wait: `net.create_socket` + `net.bind` doesn't call `listen` unless we use `net.listen_tcp(ep)`!
		// Close temporary socket and call `net.listen_tcp(ep)` directly (which sets Reuse_Address, binds, AND calls `listen`!).
		net.close(tcp_sock)
		lsock, lerr := net.listen_tcp(ep)
		if lerr != nil {
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, lerr, addr_in, allocator)))
			return false
		}
		bound_ep, _ := net.bound_endpoint(lsock)
		if bound_ep.address == nil do bound_ep = ep
		_, lref := alloc_net_socket_obj(vm, .TcpListener, i64(net.Socket(lsock)), bound_ep, {})
		push(vm, alloc_ok_variant(vm, lref))
		return false
	}

	// UDP Bind (`Net.bindUdp("127.0.0.1:0")` or `Net.bindUdp("127.0.0.1", 9000)`)
	if method_name == "bindUdp" && (arity == 1 || arity == 2) {
		addr_in := utils.to_string(args[0].value)
		port := int(utils.to_int(args[1].value)) if arity == 2 else 0
		ep, rerr := resolve_endpoint_arg(addr_in, port, arity == 2)
		if rerr != nil {
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, rerr, addr_in, allocator)))
			return false
		}
		usock, uerr := net.make_bound_udp_socket(ep.address, ep.port)
		if uerr != nil {
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, uerr, addr_in, allocator)))
			return false
		}
		bound_ep, _ := net.bound_endpoint(usock)
		if bound_ep.address == nil do bound_ep = ep
		_, uref := alloc_net_socket_obj(vm, .UdpSocket, i64(net.Socket(usock)), bound_ep, {})
		push(vm, alloc_ok_variant(vm, uref))
		return false
	}

	// Unix Domain Socket Connect (`Net.connectUnix(path, timeoutMs = 0)`)
	if (method_name == "connectUnix" || method_name == "dialUnix") && (arity == 1 || arity == 2) {
		sock_path := utils.to_string(args[0].value)
		timeout_ms := int(utils.to_int(args[1].value)) if arity == 2 else 0
		ufd, ekind, emsg, ok_u := os_unix_connect(sock_path, timeout_ms)
		if !ok_u {
			push(vm, alloc_err_variant(vm, make_net_error(vm, ekind, fmt.aprintf("%s: %s", sock_path, emsg, allocator = allocator), allocator)))
			return false
		}
		_, sref := alloc_unix_socket_obj(vm, .UnixStream, ufd, sock_path)
		push(vm, alloc_ok_variant(vm, sref))
		return false
	}

	// Unix Domain Socket Listener (`Net.listenUnix(path)`)
	if method_name == "listenUnix" && (arity == 1 || arity == 2) {
		sock_path := utils.to_string(args[0].value)
		backlog := int(utils.to_int(args[1].value)) if arity == 2 else 128
		lfd, ekind, emsg, ok_u := os_unix_listen(sock_path, backlog)
		if !ok_u {
			push(vm, alloc_err_variant(vm, make_net_error(vm, ekind, fmt.aprintf("%s: %s", sock_path, emsg, allocator = allocator), allocator)))
			return false
		}
		_, lref := alloc_unix_socket_obj(vm, .UnixListener, lfd, sock_path)
		push(vm, alloc_ok_variant(vm, lref))
		return false
	}

	fmt.eprintfln("Unknown Net method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

eval_net_socket_property :: proc(
	vm: ^VM,
	receiver: types.Data,
	ns: ^heap.NetSocket,
	member: string,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	switch member {
	case "isClosed":
		return types.data(ns.closed, nil), true
	case "isTls":
		return types.data(ns.kind == .TlsStream, nil), true
	case "path":
		return types.Data{kind = string, value = strings.clone(ns.local_addr, allocator)}, true
	case "localAddr":
		if ns.kind == .UnixStream || ns.kind == .UnixListener {
			return types.Data{kind = string, value = strings.clone(ns.local_addr, allocator)}, true
		}
		return types.Data{kind = string, value = fmt.aprintf("%s:%d", ns.local_addr, ns.local_port, allocator = allocator)}, true
	case "localHost":
		return types.Data{kind = string, value = strings.clone(ns.local_addr, allocator)}, true
	case "localPort":
		return types.data(i64(ns.local_port), nil), true
	case "peerAddr", "remoteAddr":
		if ns.kind == .UnixStream || ns.kind == .UnixListener {
			return types.Data{kind = string, value = strings.clone(ns.peer_addr, allocator)}, true
		}
		return types.Data{kind = string, value = fmt.aprintf("%s:%d", ns.peer_addr, ns.peer_port, allocator = allocator)}, true
	case "peerHost", "remoteHost":
		return types.Data{kind = string, value = strings.clone(ns.peer_addr, allocator)}, true
	case "peerPort", "remotePort":
		return types.data(i64(ns.peer_port), nil), true
	case "toString":
		return types.Data{kind = string, value = format_data(vm, receiver, allocator)}, true
	}
	return types.Data{}, false
}

handle_net_socket_invoke :: proc(
	vm: ^VM,
	receiver: types.Data,
	ns: ^heap.NetSocket,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}

	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		if prop, ok_p := eval_net_socket_property(vm, receiver, ns, method_name, allocator); ok_p {
			push(vm, prop)
			return false
		}
		switch method_name {
		case "close":
			net_socket_cleanup(ns)
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "shutdownWrite":
			if ns.closed {
				push(vm, alloc_err_variant(vm, make_net_error(vm, "Closed", "Socket is closed", allocator)))
				return false
			}
			if ns.kind == .TcpStream {
				if serr := net.shutdown(net.TCP_Socket(net.Socket(ns.sock_fd)), .Send); serr != nil {
					push(vm, alloc_err_variant(vm, map_odin_net_error(vm, serr, "shutdownWrite", allocator)))
					return false
				}
			} else if ns.kind == .UnixStream {
				if ekind, emsg, ok_s := os_unix_shutdown_write(ns.sock_fd); !ok_s {
					push(vm, alloc_err_variant(vm, make_net_error(vm, ekind, fmt.aprintf("shutdownWrite: %s", emsg, allocator = allocator), allocator)))
					return false
				}
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "accept":
			if ns.kind == .UnixListener {
				if ns.closed {
					push(vm, alloc_err_variant(vm, make_net_error(vm, "Closed", "UnixListener is closed", allocator)))
					return false
				}
				cfd, ekind, emsg, ok_a := os_unix_accept(ns.sock_fd)
				if !ok_a {
					push(vm, alloc_err_variant(vm, make_net_error(vm, ekind, fmt.aprintf("UnixListener.accept: %s", emsg, allocator = allocator), allocator)))
					return false
				}
				_, cref := alloc_unix_socket_obj(vm, .UnixStream, cfd, ns.local_addr)
				push(vm, alloc_ok_variant(vm, cref))
				return false
			}
			assert_msg(ns.kind == .TcpListener, "accept() is only valid on a TcpListener or UnixListener", vm, allocator)
			if ns.closed {
				push(vm, alloc_err_variant(vm, make_net_error(vm, "Closed", "TcpListener is closed", allocator)))
				return false
			}
			client_sock, peer_ep, aerr := net.accept_tcp(net.TCP_Socket(net.Socket(ns.sock_fd)))
			if aerr != nil {
				push(vm, alloc_err_variant(vm, map_odin_net_error(vm, aerr, "TcpListener.accept", allocator)))
				return false
			}
			local_ep, _ := net.bound_endpoint(client_sock)
			_, cref := alloc_net_socket_obj(vm, .TcpStream, i64(net.Socket(client_sock)), local_ep, peer_ep)
			push(vm, alloc_ok_variant(vm, cref))
			return false
		case "read":
			raw, nerr, ok := net_stream_read_some(vm, ns, 4096, allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, nerr))
			} else {
				push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, raw)))
			}
			return false
		case "readAll":
			raw, nerr, ok := net_stream_read_all(vm, ns, 16_777_216, allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, nerr))
			} else {
				push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, raw)))
			}
			return false
		case "readString":
			raw, nerr, ok := net_stream_read_all(vm, ns, 16_777_216, allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, nerr))
			} else {
				push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = strings.clone_from_bytes(raw, allocator)}))
			}
			return false
		case "readLine":
			line, has_l, nerr, ok := net_stream_read_line(vm, ns, allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, nerr))
			} else if !has_l {
				push(vm, alloc_ok_variant(vm, alloc_none_variant(vm)))
			} else {
				push(vm, alloc_ok_variant(vm, alloc_some_variant(vm, types.Data{kind = string, value = line})))
			}
			return false
		case "recvFrom", "recvStringFrom":
			assert_msg(ns.kind == .UdpSocket, "recvFrom() is only valid on a UdpSocket", vm, allocator)
			if ns.closed {
				push(vm, alloc_err_variant(vm, make_net_error(vm, "Closed", "UdpSocket is closed", allocator)))
				return false
			}
			buf := make([]u8, 65535, allocator)
			n, rem_ep, rerr := net.recv_udp(net.UDP_Socket(net.Socket(ns.sock_fd)), buf)
			if rerr != nil {
				push(vm, alloc_err_variant(vm, map_odin_net_error(vm, rerr, "UdpSocket.recvFrom", allocator)))
				return false
			}
			sender := net.endpoint_to_string(rem_ep, allocator)
			payload := types.Data{kind = string, value = strings.clone_from_bytes(buf[:n], allocator)} if method_name == "recvStringFrom" else make_bytes_from_slice(vm, buf[:n])
			push(vm, alloc_ok_variant(vm, alloc_tuple2(vm, payload, types.Data{kind = string, value = sender})))
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "write":
			raw := extract_bytes_or_string_view(vm, args[0], "TcpStream.write", allocator)
			if vm.test_failed do return false
			n, nerr, ok := net_stream_write_all(vm, ns, raw, allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, nerr))
			} else {
				push(vm, alloc_ok_variant(vm, types.data(i64(n), nil)))
			}
			return false
		case "writeLine":
			s := utils.to_string(args[0].value)
			line := strings.concatenate({s, "\n"}, allocator)
			_, nerr, ok := net_stream_write_all(vm, ns, transmute([]u8)line, allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, nerr))
			} else {
				push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			}
			return false
		case "read":
			max_b := max(0, int(utils.to_int(args[0].value)))
			raw, nerr, ok := net_stream_read_some(vm, ns, max_b, allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, nerr))
			} else {
				push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, raw)))
			}
			return false
		case "readExact":
			exact_b := max(0, int(utils.to_int(args[0].value)))
			raw, nerr, ok := net_stream_read_exact(vm, ns, exact_b, allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, nerr))
			} else {
				push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, raw)))
			}
			return false
		case "readAll":
			max_b := max(0, int(utils.to_int(args[0].value)))
			raw, nerr, ok := net_stream_read_all(vm, ns, max_b, allocator)
			if !ok {
				push(vm, alloc_err_variant(vm, nerr))
			} else {
				push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, raw)))
			}
			return false
		case "recvFrom", "recvStringFrom":
			assert_msg(ns.kind == .UdpSocket, "recvFrom() is only valid on a UdpSocket", vm, allocator)
			if ns.closed {
				push(vm, alloc_err_variant(vm, make_net_error(vm, "Closed", "UdpSocket is closed", allocator)))
				return false
			}
			max_b := clamp(int(utils.to_int(args[0].value)), 1, 65535)
			buf := make([]u8, max_b, allocator)
			n, rem_ep, rerr := net.recv_udp(net.UDP_Socket(net.Socket(ns.sock_fd)), buf)
			if rerr != nil {
				push(vm, alloc_err_variant(vm, map_odin_net_error(vm, rerr, "UdpSocket.recvFrom", allocator)))
				return false
			}
			sender := net.endpoint_to_string(rem_ep, allocator)
			payload := types.Data{kind = string, value = strings.clone_from_bytes(buf[:n], allocator)} if method_name == "recvStringFrom" else make_bytes_from_slice(vm, buf[:n])
			push(vm, alloc_ok_variant(vm, alloc_tuple2(vm, payload, types.Data{kind = string, value = sender})))
			return false
		case "setTimeoutMs":
			if ns.closed {
				push(vm, alloc_err_variant(vm, make_net_error(vm, "Closed", "Socket is closed", allocator)))
				return false
			}
			ms := max(0, utils.to_int(args[0].value))
			if ns.kind == .UnixStream || ns.kind == .UnixListener {
				if ekind, emsg, ok_t := os_unix_set_timeout_ms(ns.sock_fd, ms); !ok_t {
					push(vm, alloc_err_variant(vm, make_net_error(vm, ekind, fmt.aprintf("setTimeoutMs: %s", emsg, allocator = allocator), allocator)))
					return false
				}
				push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
				return false
			}
			dur := time.Duration(ms) * time.Millisecond
			any_s: net.Any_Socket = net.UDP_Socket(net.Socket(ns.sock_fd)) if ns.kind == .UdpSocket else net.TCP_Socket(net.Socket(ns.sock_fd))
			if oerr := net.set_option(any_s, .Receive_Timeout, dur); oerr != nil {
				push(vm, alloc_err_variant(vm, map_odin_net_error(vm, oerr, "setTimeoutMs", allocator)))
				return false
			}
			_ = net.set_option(any_s, .Send_Timeout, dur)
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		case "setNoDelay":
			if ns.closed {
				push(vm, alloc_err_variant(vm, make_net_error(vm, "Closed", "Socket is closed", allocator)))
				return false
			}
			enabled := utils.to_bool(args[0].value)
			if ns.kind == .TcpStream || ns.kind == .TlsStream {
				if oerr := net.set_option(net.TCP_Socket(net.Socket(ns.sock_fd)), .TCP_Nodelay, enabled); oerr != nil {
					push(vm, alloc_err_variant(vm, map_odin_net_error(vm, oerr, "setNoDelay", allocator)))
					return false
				}
			}
			push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			return false
		}
	}

	if (arity == 2 || arity == 3) && method_name == "sendTo" {
		assert_msg(ns.kind == .UdpSocket, "sendTo() is only valid on a UdpSocket", vm, allocator)
		if ns.closed {
			push(vm, alloc_err_variant(vm, make_net_error(vm, "Closed", "UdpSocket is closed", allocator)))
			return false
		}
		raw := extract_bytes_or_string_view(vm, args[0], "UdpSocket.sendTo", allocator)
		if vm.test_failed do return false
		addr_in := utils.to_string(args[1].value)
		port := int(utils.to_int(args[2].value)) if arity == 3 else 0
		ep, rerr := resolve_endpoint_arg(addr_in, port, arity == 3)
		if rerr != nil {
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, rerr, addr_in, allocator)))
			return false
		}
		n, serr := net.send_udp(net.UDP_Socket(net.Socket(ns.sock_fd)), raw, ep)
		if serr != nil {
			push(vm, alloc_err_variant(vm, map_odin_net_error(vm, serr, addr_in, allocator)))
			return false
		}
		push(vm, alloc_ok_variant(vm, types.data(i64(n), nil)))
		return false
	}

	fmt.eprintfln("Unknown socket method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

// ============================================================================
// 5. Http#Module & HttpResponse (`std.http`: HTTP/1.1 + HTTPS Client)
// ============================================================================

alloc_http_response_struct :: proc(
	vm: ^VM,
	status: int,
	status_text: string,
	final_url: string,
	headers_map: types.Data,
	body_raw: []u8,
	allocator: mem.Allocator,
) -> types.Data {
	st := alloc_struct_raw(vm, "HttpResponse")
	st.has_refs = true
	is_ok := status >= 200 && status < 300
	st.inline[0] = {"$fields", types.Data{kind = string, value = "status,statusText,url,headers,body"}}
	st.inline[1] = {"status", types.data(i64(status), nil)}
	st.inline[2] = {"statusText", types.Data{kind = string, value = strings.clone(status_text, allocator)}}
	st.inline[3] = {"url", types.Data{kind = string, value = strings.clone(final_url, allocator)}}
	st.inline[4] = {"headers", headers_map}
	st.inline[5] = {"body", types.Data{kind = string, value = strings.clone_from_bytes(body_raw, allocator)}}
	st.inline[6] = {"bodyBytes", make_bytes_from_slice(vm, body_raw)}
	st.inline[7] = {"isOk", types.data(is_ok, nil)}
	st.inline[8] = {"ok", types.data(is_ok, nil)}
	st.inline[9] = {"isRedirect", types.data(status >= 300 && status < 400, nil)}
	st.inline[10] = {"isClientError", types.data(status >= 400 && status < 500, nil)}
	st.inline[11] = {"isServerError", types.data(status >= 500 && status < 600, nil)}
	st.count = 12
	id := alloc_heap_obj(vm, st)
	return types.data(types.ref(id), nil)
}

resolve_redirect_url :: proc(base_scheme, base_host: string, base_port: int, default_port: int, location: string, allocator: mem.Allocator) -> string {
	loc := strings.trim_space(location)
	if strings.has_prefix(loc, "http://") || strings.has_prefix(loc, "https://") {
		return loc
	}
	if strings.has_prefix(loc, "//") {
		return fmt.aprintf("%s:%s", base_scheme, loc, allocator = allocator)
	}
	port_part := "" if base_port == default_port else fmt.aprintf(":%d", base_port, allocator = allocator)
	path_part := loc if strings.has_prefix(loc, "/") else fmt.aprintf("/%s", loc, allocator = allocator)
	return fmt.aprintf("%s://%s%s%s", base_scheme, base_host, port_part, path_part, allocator = allocator)
}

read_http_chunked_body :: proc(vm: ^VM, ns: ^heap.NetSocket, allocator: mem.Allocator) -> ([]u8, types.Data, bool) {
	body := make([dynamic]u8, 0, 4096, allocator)
	for {
		sz_line, has_l, nerr, ok_l := net_stream_read_line(vm, ns, allocator)
		if !ok_l do return nil, nerr, false
		if !has_l {
			return nil, make_net_error(vm, "ProtocolError", "Unexpected EOF while reading HTTP chunk size", allocator), false
		}
		sz_str := strings.trim_space(sz_line)
		if semi := strings.index_byte(sz_str, ';'); semi >= 0 {
			sz_str = strings.trim_space(sz_str[:semi])
		}
		chunk_len, ok_hex := strconv.parse_u64_of_base(sz_str, 16)
		if !ok_hex || chunk_len > 268_435_456 {
			return nil, make_net_error(vm, "ProtocolError", fmt.aprintf("Invalid HTTP chunk size '%s'", sz_str, allocator = allocator), allocator), false
		}
		if chunk_len == 0 {
			// Consume trailing CRLF & optional trailer headers until blank line
			for {
				tr_line, has_t, _, ok_t := net_stream_read_line(vm, ns, allocator)
				if !ok_t || !has_t || len(tr_line) == 0 do break
			}
			return body[:], types.Data{}, true
		}
		chunk_bytes, cerr, ok_c := net_stream_read_exact(vm, ns, int(chunk_len), allocator)
		if !ok_c do return nil, cerr, false
		append(&body, ..chunk_bytes)
		// Consume CRLF after chunk payload
		_, _, _, _ = net_stream_read_line(vm, ns, allocator)
	}
}

perform_http_request :: proc(
	vm: ^VM,
	method_in: string,
	url_in: string,
	headers_arg: types.Data,
	body_raw_in: []u8,
	timeout_ms: int,
	follow_redirects: bool,
	verify_tls: bool,
	extra_content_type: string,
	allocator: mem.Allocator,
) -> (types.Data, types.Data, bool) {
	cur_method := strings.to_upper(strings.trim_space(method_in), allocator)
	cur_url := strings.trim_space(url_in)
	cur_body := body_raw_in

	for hop in 0 ..= 5 {
		u_ref, uerr, ok_u := parse_url_struct(vm, cur_url, allocator)
		if !ok_u {
			return types.Data{}, make_net_error(vm, "InvalidUrl", uerr, allocator), false
		}
		u_st, _ := heap_at(vm, i64(u_ref.value.(types.ref))).(^heap.Struct)
		sd, _ := heap.struct_get(u_st, "scheme")
		hd, _ := heap.struct_get(u_st, "host")
		ep_d, _ := heap.struct_get(u_st, "effectivePort")
		pd, _ := heap.struct_get(u_st, "path")
		qd, _ := heap.struct_get(u_st, "query")

		scheme := utils.to_string(sd.value)
		if scheme != "http" && scheme != "https" {
			return types.Data{}, make_net_error(vm, "InvalidUrl", fmt.aprintf("Unsupported HTTP scheme '%s' (expected http or https)", scheme, allocator = allocator), allocator), false
		}
		use_tls := scheme == "https"
		def_port := 443 if use_tls else 80
		host := utils.to_string(hd.value)
		port := int(utils.to_int(ep_d.value))
		if port <= 0 do port = def_port
		path := utils.to_string(pd.value)
		if len(path) == 0 do path = "/"
		query := utils.to_string(qd.value)
		req_target := fmt.aprintf("%s?%s", path, query, allocator = allocator) if len(query) > 0 else path

		sref, derr, ok_d := dial_tcp_or_tls_internal(vm, host, port, use_tls, verify_tls, timeout_ms, allocator)
		if !ok_d {
			return types.Data{}, derr, false
		}
		ns, _ := heap_at(vm, i64(sref.value.(types.ref))).(^heap.NetSocket)

		// Build HTTP/1.1 request wire payload
		req_b := strings.builder_make(allocator)
		fmt.sbprintf(&req_b, "%s %s HTTP/1.1\r\n", cur_method, req_target)

		has_host := false
		has_ua := false
		has_conn := false
		has_ct := false
		has_cl := false
		has_ae := false

		if headers_arg.kind == types.ref {
			if hm, is_hm := heap_at(vm, i64(headers_arg.value.(types.ref))).(^heap.Map); is_hm {
				for e in hm.entries {
					if !e.active do continue
					hk := e.key.value.(string) if e.key.kind == string else format_data(vm, e.key, allocator)
					hv := e.value.value.(string) if e.value.kind == string else format_data(vm, e.value, allocator)
					if strings.equal_fold(hk, "host") do has_host = true
					if strings.equal_fold(hk, "user-agent") do has_ua = true
					if strings.equal_fold(hk, "connection") do has_conn = true
					if strings.equal_fold(hk, "content-type") do has_ct = true
					if strings.equal_fold(hk, "content-length") do has_cl = true
					if strings.equal_fold(hk, "accept-encoding") do has_ae = true
					fmt.sbprintf(&req_b, "%s: %s\r\n", hk, hv)
				}
			}
		}

		if !has_host {
			host_hdr := host if port == def_port else fmt.aprintf("%s:%d", host, port, allocator = allocator)
			fmt.sbprintf(&req_b, "Host: %s\r\n", host_hdr)
		}
		if !has_ua {
			strings.write_string(&req_b, "User-Agent: StOck/1.0\r\n")
		}
		if !has_ae {
			strings.write_string(&req_b, "Accept-Encoding: gzip, deflate\r\n")
		}
		if !has_conn {
			strings.write_string(&req_b, "Connection: close\r\n")
		}
		if !has_ct && len(extra_content_type) > 0 {
			fmt.sbprintf(&req_b, "Content-Type: %s\r\n", extra_content_type)
		}
		if !has_cl && (len(cur_body) > 0 || cur_method == "POST" || cur_method == "PUT" || cur_method == "PATCH") {
			fmt.sbprintf(&req_b, "Content-Length: %d\r\n", len(cur_body))
		}
		strings.write_string(&req_b, "\r\n")

		head_str := strings.to_string(req_b)
		_, werr1, ok_w1 := net_stream_write_all(vm, ns, transmute([]u8)head_str, allocator)
		if !ok_w1 {
			net_socket_cleanup(ns)
			return types.Data{}, werr1, false
		}
		if len(cur_body) > 0 {
			_, werr2, ok_w2 := net_stream_write_all(vm, ns, cur_body, allocator)
			if !ok_w2 {
				net_socket_cleanup(ns)
				return types.Data{}, werr2, false
			}
		}

		// Parse HTTP status line (`HTTP/1.1 200 OK`)
		status_line, has_sl, rerr1, ok_sl := net_stream_read_line(vm, ns, allocator)
		if !ok_sl {
			net_socket_cleanup(ns)
			return types.Data{}, rerr1, false
		}
		if !has_sl || !strings.has_prefix(status_line, "HTTP/") {
			net_socket_cleanup(ns)
			return types.Data{}, make_net_error(vm, "ProtocolError", fmt.aprintf("Invalid HTTP response status line '%s'", status_line, allocator = allocator), allocator), false
		}
		sp1 := strings.index_byte(status_line, ' ')
		if sp1 < 0 || sp1 + 4 > len(status_line) {
			net_socket_cleanup(ns)
			return types.Data{}, make_net_error(vm, "ProtocolError", "Malformed HTTP status line", allocator), false
		}
		after_ver := strings.trim_left_space(status_line[sp1 + 1:])
		code_part := after_ver[:min(3, len(after_ver))]
		status_code, ok_sc := strconv.parse_int(code_part, 10)
		if !ok_sc {
			net_socket_cleanup(ns)
			return types.Data{}, make_net_error(vm, "ProtocolError", "Invalid HTTP status code", allocator), false
		}
		status_text := strings.trim_space(after_ver[min(3, len(after_ver)):])

		// Parse response headers
		resp_hm, resp_href := alloc_map_obj(vm, false)
		rm := gc_mark_root_point(vm)
		gc_push_root(vm, resp_href)

		content_length := -1
		is_chunked := false
		location_hdr := ""
		content_encoding_hdr := ""

		for {
			hline, has_hl, herr, ok_hl := net_stream_read_line(vm, ns, allocator)
			if !ok_hl {
				gc_restore_roots(vm, rm)
				net_socket_cleanup(ns)
				return types.Data{}, herr, false
			}
			if !has_hl || len(hline) == 0 {
				break
			}
			colon := strings.index_byte(hline, ':')
			if colon <= 0 do continue
			hk_low := strings.to_lower(strings.trim_space(hline[:colon]), allocator)
			hv := strings.trim_space(hline[colon + 1:])

			if prev_v, has_prev := map_get_opt(vm, resp_hm, types.Data{kind = string, value = hk_low}); has_prev {
				combined := fmt.aprintf("%s, %s", utils.to_string(prev_v.value), hv, allocator = allocator)
				_, _ = map_put_internal(vm, resp_hm, types.Data{kind = string, value = hk_low}, types.Data{kind = string, value = combined})
			} else {
				_, _ = map_put_internal(vm, resp_hm, types.Data{kind = string, value = hk_low}, types.Data{kind = string, value = strings.clone(hv, allocator)})
			}

			if hk_low == "content-length" {
				if cl, ok_cl := strconv.parse_int(hv, 10); ok_cl && cl >= 0 {
					content_length = cl
				}
			} else if hk_low == "transfer-encoding" && strings.contains(strings.to_lower(hv, allocator), "chunked") {
				is_chunked = true
			} else if hk_low == "location" {
				location_hdr = hv
			} else if hk_low == "content-encoding" {
				content_encoding_hdr = hv
			}
		}

		// Read response body (HEAD, 204, and 304 have empty bodies per RFC 9110)
		resp_body: []u8 = nil
		if cur_method != "HEAD" && status_code != 204 && status_code != 304 && !(status_code >= 100 && status_code < 200) {
			ok_b := true
			berr: types.Data
			if is_chunked {
				resp_body, berr, ok_b = read_http_chunked_body(vm, ns, allocator)
			} else if content_length >= 0 {
				resp_body, berr, ok_b = net_stream_read_exact(vm, ns, content_length, allocator)
			} else {
				resp_body, berr, ok_b = net_stream_read_all(vm, ns, 67_108_864, allocator)
			}
			if !ok_b {
				gc_restore_roots(vm, rm)
				net_socket_cleanup(ns)
				return types.Data{}, berr, false
			}
			// Transparent `Content-Encoding: gzip` / `deflate` decompression
			if len(resp_body) > 0 && len(content_encoding_hdr) > 0 {
				ce_low := strings.to_lower(strings.trim_space(content_encoding_hdr), allocator)
				if ce_low == "gzip" || ce_low == "x-gzip" {
					dec_b, derr, ok_dec := decompress_gzip_raw(resp_body, allocator)
					if !ok_dec {
						gc_restore_roots(vm, rm)
						net_socket_cleanup(ns)
						return types.Data{}, make_net_error(vm, "ProtocolError", derr, allocator), false
					}
					resp_body = dec_b
				} else if ce_low == "deflate" {
					dec_b, derr, ok_dec := decompress_zlib_or_deflate_raw(resp_body, allocator)
					if !ok_dec {
						gc_restore_roots(vm, rm)
						net_socket_cleanup(ns)
						return types.Data{}, make_net_error(vm, "ProtocolError", derr, allocator), false
					}
					resp_body = dec_b
				}
			}
		}
		net_socket_cleanup(ns)

		// Follow HTTP redirects when enabled (`301`, `302`, `303`, `307`, `308`)
		if follow_redirects && hop < 5 && len(location_hdr) > 0 &&
		   (status_code == 301 || status_code == 302 || status_code == 303 || status_code == 307 || status_code == 308) {
			cur_url = resolve_redirect_url(scheme, host, port, def_port, location_hdr, allocator)
			if status_code == 303 || ((status_code == 301 || status_code == 302) && cur_method == "POST") {
				cur_method = "GET"
				cur_body = nil
			}
			gc_restore_roots(vm, rm)
			continue
		}

		resp_val := alloc_http_response_struct(vm, status_code, status_text, cur_url, resp_href, resp_body, allocator)
		gc_restore_roots(vm, rm)
		return resp_val, types.Data{}, true
	}

	return types.Data{}, make_net_error(vm, "ProtocolError", "Too many HTTP redirects (exceeded 5)", allocator), false
}

handle_http_module_get_member :: proc(vm: ^VM, member: string) -> bool {
	if member == "toString" {
		push(vm, types.Data{kind = string, value = "Http"})
		return false
	}
	fmt.eprintfln("Unknown Http member '%s'", member)
	vm_fatal_exit(vm)
}

handle_http_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if arity == 0 && method_name == "toString" {
		_ = pop(vm, allocator)
		push(vm, types.Data{kind = string, value = "Http"})
		return false
	}
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}

	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	// `Http.get(url, headers?, timeoutMs?)`, `Http.delete(...)`, `Http.head(...)`
	if (method_name == "get" || method_name == "delete" || method_name == "head") && (arity >= 1 && arity <= 3) {
		url := utils.to_string(args[0].value)
		hdrs := args[1] if arity >= 2 else types.Data{}
		timeout_ms := int(utils.to_int(args[2].value)) if arity == 3 else 30_000
		resp, nerr, ok := perform_http_request(vm, method_name, url, hdrs, nil, timeout_ms, true, true, "", allocator)
		if !ok {
			push(vm, alloc_err_variant(vm, nerr))
		} else {
			push(vm, alloc_ok_variant(vm, resp))
		}
		return false
	}

	// `Http.post(url, body, headers?, timeoutMs?)`, `Http.put(...)`, `Http.patch(...)`
	if (method_name == "post" || method_name == "put" || method_name == "patch") && (arity >= 2 && arity <= 4) {
		url := utils.to_string(args[0].value)
		body := extract_bytes_or_string_view(vm, args[1], "Http body", allocator)
		if vm.test_failed do return false
		hdrs := args[2] if arity >= 3 else types.Data{}
		timeout_ms := int(utils.to_int(args[3].value)) if arity == 4 else 30_000
		def_ct := "text/plain; charset=utf-8" if args[1].kind == string else "application/octet-stream"
		resp, nerr, ok := perform_http_request(vm, method_name, url, hdrs, body, timeout_ms, true, true, def_ct, allocator)
		if !ok {
			push(vm, alloc_err_variant(vm, nerr))
		} else {
			push(vm, alloc_ok_variant(vm, resp))
		}
		return false
	}

	// `Http.postJson(url, anyValue, headers?, timeoutMs?)` / `Http.putJson(...)`
	if (method_name == "postJson" || method_name == "putJson") && (arity >= 2 && arity <= 4) {
		verb := "POST" if method_name == "postJson" else "PUT"
		url := utils.to_string(args[0].value)
		json_body := json_stringify(vm, args[1], 0, allocator)
		hdrs := args[2] if arity >= 3 else types.Data{}
		timeout_ms := int(utils.to_int(args[3].value)) if arity == 4 else 30_000
		resp, nerr, ok := perform_http_request(vm, verb, url, hdrs, transmute([]u8)json_body, timeout_ms, true, true, "application/json", allocator)
		if !ok {
			push(vm, alloc_err_variant(vm, nerr))
		} else {
			push(vm, alloc_ok_variant(vm, resp))
		}
		return false
	}

	// `Http.request(method, url, headers = Map.empty, body = "", timeoutMs = 30000, followRedirects = true, verifyTls = true)`
	if method_name == "request" && (arity >= 2 && arity <= 7) {
		verb := utils.to_string(args[0].value)
		url := utils.to_string(args[1].value)
		hdrs := args[2] if arity >= 3 else types.Data{}
		body: []u8 = nil
		if arity >= 4 && args[3].kind != nil {
			body = extract_bytes_or_string_view(vm, args[3], "Http.request body", allocator)
			if vm.test_failed do return false
		}
		timeout_ms := int(utils.to_int(args[4].value)) if arity >= 5 else 30_000
		follow := utils.to_bool(args[5].value) if arity >= 6 else true
		verify := utils.to_bool(args[6].value) if arity == 7 else true
		resp, nerr, ok := perform_http_request(vm, verb, url, hdrs, body, timeout_ms, follow, verify, "", allocator)
		if !ok {
			push(vm, alloc_err_variant(vm, nerr))
		} else {
			push(vm, alloc_ok_variant(vm, resp))
		}
		return false
	}

	fmt.eprintfln("Unknown Http method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

handle_http_response_invoke :: proc(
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

	if arity == 1 && method_name == "header" {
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
	}

	fmt.eprintfln("Unknown HttpResponse method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}
