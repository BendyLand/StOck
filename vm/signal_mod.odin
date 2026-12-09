package vm

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Built-in `Signal` (`std.signal`) & `Sys` OS Signal Trapping / Dispatch
// Uses Layer-1 Async-Signal-Safe Atomics (`os_poll_sig_{posix,windows}.odin`)
// ============================================================================

parse_signal_spec :: proc(vm: ^VM, arg: types.Data) -> (signum: int, canon_name: string, trappable: bool, ok: bool) {
	if arg.kind == i64 {
		n := int(arg.value.(i64))
		name, ok_n := os_sig_number_to_name(n)
		if !ok_n {
			return 0, "", false, false
		}
		return n, name, os_sig_is_trappable(n), true
	}
	raw := strings.trim_space(format_data(vm, arg, context.temp_allocator))
	if len(raw) == 0 {
		return 0, "", false, false
	}
	upper := strings.to_upper(raw, context.temp_allocator)
	if !strings.has_prefix(upper, "SIG") {
		upper = fmt.tprintf("SIG%s", upper)
	}
	return os_sig_parse_upper(upper)
}

install_os_signal_trap :: proc(signum: int) -> bool {
	if !os_sig_install_trap(signum) {
		return false
	}
	_ = intrinsics.atomic_or_explicit(&g_sig_trapped_mask, u64(1) << u64(signum), .Release)
	return true
}

install_os_signal_ignore :: proc(signum: int) -> bool {
	if !os_sig_install_ignore(signum) {
		return false
	}
	bit := u64(1) << u64(signum)
	_ = intrinsics.atomic_and_explicit(&g_sig_trapped_mask, ~bit, .Release)
	_ = intrinsics.atomic_and_explicit(&g_sig_callback_mask, ~bit, .Release)
	_ = intrinsics.atomic_and_explicit(&g_sig_pending_mask, ~bit, .Release)
	intrinsics.atomic_store_explicit(&g_sig_unread_counts[signum], 0, .Release)
	return true
}

reset_os_signal_default :: proc(vm: ^VM, signum: int) -> bool {
	if !os_sig_install_default(signum) {
		return false
	}
	bit := u64(1) << u64(signum)
	_ = intrinsics.atomic_and_explicit(&g_sig_trapped_mask, ~bit, .Release)
	_ = intrinsics.atomic_and_explicit(&g_sig_callback_mask, ~bit, .Release)
	_ = intrinsics.atomic_and_explicit(&g_sig_pending_mask, ~bit, .Release)
	intrinsics.atomic_store(&g_sig_unread_counts[signum], 0)
	intrinsics.atomic_store(&g_sig_total_counts[signum], 0)
	if vm != nil && signum >= 0 && signum < len(vm.signal_handlers) {
		vm.signal_handlers[signum] = types.Data{}
	}
	rem := intrinsics.atomic_load(&g_sig_pending_mask)
	if (rem & os_sig_int_term_mask()) == 0 {
		intrinsics.atomic_store_explicit(&g_sig_interrupted_flag, 0, .Release)
	}
	return true
}

signal_reset_all_for_vm :: proc(vm: ^VM) {
	mask := intrinsics.atomic_load_explicit(&g_sig_trapped_mask, .Acquire)
	for s in 1 ..< MAX_TRACKED_SIGNALS {
		if (mask & (u64(1) << u64(s))) != 0 {
			_ = reset_os_signal_default(vm, s)
		} else if vm != nil && vm.signal_handlers[s].kind != nil {
			vm.signal_handlers[s] = types.Data{}
		}
	}
	intrinsics.atomic_store(&g_sig_pending_mask, 0)
	intrinsics.atomic_store(&g_sig_callback_mask, 0)
	intrinsics.atomic_store(&g_sig_trapped_mask, 0)
	intrinsics.atomic_store(&g_sig_interrupted_flag, 0)
}

has_trapped_signals :: #force_inline proc() -> bool {
	return intrinsics.atomic_load_explicit(&g_sig_trapped_mask, .Relaxed) != 0
}

has_pending_vm_signals :: #force_inline proc(vm: ^VM) -> bool {
	if vm.comptime_mode || vm.is_worker || vm.in_signal_handler {
		return false
	}
	cb := intrinsics.atomic_load_explicit(&g_sig_callback_mask, .Relaxed)
	if cb == 0 {
		return false
	}
	pend := intrinsics.atomic_load_explicit(&g_sig_pending_mask, .Relaxed)
	return (pend & cb) != 0
}

consume_one_pending_signal :: proc(signum: int) -> bool {
	for {
		cur := intrinsics.atomic_load_explicit(&g_sig_unread_counts[signum], .Acquire)
		if cur == 0 {
			_ = intrinsics.atomic_and_explicit(&g_sig_pending_mask, ~(u64(1) << u64(signum)), .Release)
			return false
		}
		if _, swapped := intrinsics.atomic_compare_exchange_strong_explicit(&g_sig_unread_counts[signum], cur, cur - 1, .Acq_Rel, .Acquire); swapped {
			if cur - 1 == 0 {
				_ = intrinsics.atomic_and_explicit(&g_sig_pending_mask, ~(u64(1) << u64(signum)), .Release)
				if intrinsics.atomic_load_explicit(&g_sig_unread_counts[signum], .Acquire) > 0 {
					_ = intrinsics.atomic_or_explicit(&g_sig_pending_mask, u64(1) << u64(signum), .Release)
				}
			}
			return true
		}
	}
}

dispatch_pending_vm_signals :: proc(vm: ^VM, allocator: mem.Allocator) {
	if vm == nil || vm.comptime_mode || vm.is_worker || vm.in_signal_handler {
		return
	}
	cb := intrinsics.atomic_load_explicit(&g_sig_callback_mask, .Acquire)
	if cb == 0 {
		return
	}
	pend := intrinsics.atomic_load_explicit(&g_sig_pending_mask, .Acquire) & cb
	if pend == 0 {
		return
	}

	vm.in_signal_handler = true
	defer {
		vm.in_signal_handler = false
	}

	for s in 1 ..< MAX_TRACKED_SIGNALS {
		bit := u64(1) << u64(s)
		if (pend & bit) == 0 {
			continue
		}
		handler := vm.signal_handlers[s]
		if handler.kind != types.ref {
			continue
		}
		sig_name, ok_n := os_sig_number_to_name(s)
		if !ok_n {
			continue
		}
		for consume_one_pending_signal(s) {
			cl, is_cl := heap_at(vm, i64(handler.value.(types.ref))).(^heap.Closure)
			if !is_cl || cl == nil {
				break
			}
			ar := get_closure_arity_cached(vm, cl)
			if ar == 0 {
				empty_args: [0]types.Data
				_, ok_c := eval_callable_sync(vm, handler, empty_args[:], allocator)
				if !ok_c do return
			} else {
				arg := [1]types.Data{types.Data{kind = string, value = strings.clone(sig_name, allocator)}}
				_, ok_c := eval_callable_sync(vm, handler, arg[:], allocator)
				if !ok_c do return
			}
		}
	}
}

signal_aware_sleep :: proc(vm: ^VM, total_ns: i64, allocator: mem.Allocator) {
	if total_ns <= 0 {
		dispatch_pending_vm_signals(vm, allocator)
		return
	}
	if vm == nil || vm.is_worker || !has_trapped_signals() {
		time.sleep(time.Duration(total_ns))
		return
	}
	start := time.tick_now()
	for {
		dispatch_pending_vm_signals(vm, allocator)
		if intrinsics.atomic_load_explicit(&g_sig_interrupted_flag, .Acquire) != 0 ||
		   intrinsics.atomic_load_explicit(&g_sig_pending_mask, .Acquire) != 0 {
			break
		}
		elapsed := i64(time.duration_nanoseconds(time.tick_since(start)))
		rem := total_ns - elapsed
		if rem <= 0 {
			break
		}
		step := min(rem, i64(2 * time.Millisecond))
		time.sleep(time.Duration(step))
	}
	dispatch_pending_vm_signals(vm, allocator)
}

poll_next_trapped_signal :: proc(vm: ^VM, allocator: mem.Allocator) -> (string, bool) {
	dispatch_pending_vm_signals(vm, allocator)
	pend := intrinsics.atomic_load_explicit(&g_sig_pending_mask, .Acquire)
	cb := intrinsics.atomic_load_explicit(&g_sig_callback_mask, .Acquire)
	polled_pend := pend & (~cb)
	if polled_pend == 0 {
		return "", false
	}
	for s in 1 ..< MAX_TRACKED_SIGNALS {
		if (polled_pend & (u64(1) << u64(s))) != 0 {
			if consume_one_pending_signal(s) {
				if name, ok := os_sig_number_to_name(s); ok {
					return strings.clone(name, allocator), true
				}
			}
		}
	}
	return "", false
}

wait_next_trapped_signal :: proc(vm: ^VM, timeout_ms: int, allocator: mem.Allocator) -> (string, bool) {
	if sig_name, ok := poll_next_trapped_signal(vm, allocator); ok {
		return sig_name, true
	}
	if timeout_ms == 0 {
		return "", false
	}
	start := time.tick_now()
	limit_ns := i64(timeout_ms) * 1_000_000
	for {
		if sig_name, ok := poll_next_trapped_signal(vm, allocator); ok {
			return sig_name, true
		}
		if timeout_ms > 0 && i64(time.duration_nanoseconds(time.tick_since(start))) >= limit_ns {
			return "", false
		}
		time.sleep(1 * time.Millisecond)
	}
}

signal_send_to_pid :: proc(vm: ^VM, pid: int, sig_arg: types.Data, allocator: mem.Allocator) -> types.Data {
	signum, _, _, ok_s := parse_signal_spec(vm, sig_arg)
	if !ok_s {
		return alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", fmt.aprintf("Unknown OS signal '%s'", format_data(vm, sig_arg, allocator), allocator = allocator), allocator))
	}
	if ekind, edetail, ok_k := os_sig_kill_pid(pid, signum, vm != nil && !vm.is_worker); !ok_k {
		return alloc_err_variant(vm, io_custom_error(vm, ekind, fmt.aprintf("kill(%d, %d): %s", pid, signum, edetail, allocator = allocator), allocator))
	}
	if pid == os.get_pid() {
		dispatch_pending_vm_signals(vm, allocator)
	}
	return alloc_ok_variant(vm, types.data(nil, nil))
}

register_signal_trap_item :: proc(vm: ^VM, sig_arg: types.Data, allocator: mem.Allocator) -> (types.Data, bool) {
	signum, cname, trappable, ok_s := parse_signal_spec(vm, sig_arg)
	if !ok_s {
		return alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", fmt.aprintf("Unknown OS signal '%s'", format_data(vm, sig_arg, allocator), allocator = allocator), allocator)), false
	}
	if !trappable {
		return alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", fmt.aprintf("Signal '%s' cannot be trapped or ignored", cname, allocator = allocator), allocator)), false
	}
	if vm != nil && signum >= 0 && signum < len(vm.signal_handlers) {
		vm.signal_handlers[signum] = types.Data{}
	}
	_ = intrinsics.atomic_and_explicit(&g_sig_callback_mask, ~(u64(1) << u64(signum)), .Release)
	if !install_os_signal_trap(signum) {
		return alloc_err_variant(vm, io_custom_error(vm, "Other", fmt.aprintf("Failed to install OS signal handler for '%s'", cname, allocator = allocator), allocator)), false
	}
	return types.Data{}, true
}

register_signal_callback :: proc(vm: ^VM, sig_arg: types.Data, handler_fn: types.Data, allocator: mem.Allocator) -> types.Data {
	if vm.is_worker {
		return alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", "OS signal handlers can only be registered on the main VM thread", allocator))
	}
	assert_msg(handler_fn.kind == types.ref, "Signal.on expects a callback function", vm, allocator)
	_, is_cl := heap_at(vm, i64(handler_fn.value.(types.ref))).(^heap.Closure)
	assert_msg(is_cl, "Signal.on expects a callback function", vm, allocator)

	signum, cname, trappable, ok_s := parse_signal_spec(vm, sig_arg)
	if !ok_s {
		return alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", fmt.aprintf("Unknown OS signal '%s'", format_data(vm, sig_arg, allocator), allocator = allocator), allocator))
	}
	if !trappable {
		return alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", fmt.aprintf("Signal '%s' cannot be trapped", cname, allocator = allocator), allocator))
	}
	vm.signal_handlers[signum] = handler_fn
	_ = intrinsics.atomic_or_explicit(&g_sig_callback_mask, u64(1) << u64(signum), .Release)
	if !install_os_signal_trap(signum) {
		vm.signal_handlers[signum] = types.Data{}
		_ = intrinsics.atomic_and_explicit(&g_sig_callback_mask, ~(u64(1) << u64(signum)), .Release)
		return alloc_err_variant(vm, io_custom_error(vm, "Other", fmt.aprintf("Failed to install OS signal handler for '%s'", cname, allocator = allocator), allocator))
	}
	return alloc_ok_variant(vm, types.data(nil, nil))
}

eval_signal_property :: proc(vm: ^VM, member: string, allocator: mem.Allocator) -> (types.Data, bool) {
	if member == "toString" {
		return types.Data{kind = string, value = "Signal"}, true
	}
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return types.Data{}, true
	}
	switch member {
	case "isInterrupted":
		dispatch_pending_vm_signals(vm, allocator)
		return types.data(intrinsics.atomic_load_explicit(&g_sig_interrupted_flag, .Acquire) != 0, nil), true
	case "hasPending":
		dispatch_pending_vm_signals(vm, allocator)
		pend := intrinsics.atomic_load_explicit(&g_sig_pending_mask, .Acquire)
		cb := intrinsics.atomic_load_explicit(&g_sig_callback_mask, .Acquire)
		return types.data((pend & (~cb)) != 0, nil), true
	}
	return types.Data{}, false
}

handle_signal_module_get_member :: proc(vm: ^VM, member: string, allocator: mem.Allocator) -> bool {
	if val, ok := eval_signal_property(vm, member, allocator); ok {
		if !vm.comptime_aborted {
			push(vm, val)
		}
		return false
	}
	fmt.eprintfln("Unknown Signal member '%s'", member)
	vm_fatal_exit(vm)
}

handle_signal_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	if arity == 0 && method_name == "toString" {
		_ = pop(vm, allocator)
		push(vm, types.Data{kind = string, value = "Signal"})
		return false
	}
	if vm.comptime_mode {
		vm.comptime_aborted = true
		return false
	}

	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		if prop, ok_p := eval_signal_property(vm, method_name, allocator); ok_p {
			push(vm, prop)
			return false
		}
		switch method_name {
		case "poll":
			if sname, ok := poll_next_trapped_signal(vm, allocator); ok {
				push(vm, alloc_some_variant(vm, types.Data{kind = string, value = sname}))
			} else {
				push(vm, alloc_none_variant(vm))
			}
			return false
		case "wait":
			if sname, ok := wait_next_trapped_signal(vm, -1, allocator); ok {
				push(vm, alloc_some_variant(vm, types.Data{kind = string, value = sname}))
			} else {
				push(vm, alloc_none_variant(vm))
			}
			return false
		case "clear", "clearPending":
			intrinsics.atomic_store(&g_sig_pending_mask, 0)
			intrinsics.atomic_store(&g_sig_interrupted_flag, 0)
			for s in 1 ..< MAX_TRACKED_SIGNALS {
				intrinsics.atomic_store(&g_sig_unread_counts[s], 0)
			}
			push(vm, types.data(nil, nil))
			return false
		case "resetAll":
			signal_reset_all_for_vm(vm)
			push(vm, types.data(nil, nil))
			return false
		}
	}

	if arity == 1 {
		switch method_name {
		case "trap":
			if args[0].kind == types.ref {
				obj := heap_at(vm, i64(args[0].value.(types.ref)))
				_, is_l := obj.(^heap.List)
				_, is_a := obj.(^heap.Array)
				_, is_ab := obj.(^heap.ArrayBuffer)
				_, is_dq := obj.(^heap.Deque)
				if is_l || is_a || is_ab || is_dq {
					seq := extract_seq_slice(vm, args[0], allocator)
					for item in seq {
						if err_v, ok_t := register_signal_trap_item(vm, item, allocator); !ok_t {
							push(vm, err_v)
							return false
						}
					}
					push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
					return false
				}
			}
			if err_v, ok_t := register_signal_trap_item(vm, args[0], allocator); !ok_t {
				push(vm, err_v)
			} else {
				push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			}
			return false
		case "ignore":
			signum, cname, trappable, ok_s := parse_signal_spec(vm, args[0])
			if !ok_s || !trappable {
				msg := fmt.aprintf("Cannot ignore signal '%s'", format_data(vm, args[0], allocator), allocator = allocator)
				push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", msg, allocator)))
				return false
			}
			if vm != nil && signum >= 0 && signum < len(vm.signal_handlers) {
				vm.signal_handlers[signum] = types.Data{}
			}
			if !install_os_signal_ignore(signum) {
				push(vm, alloc_err_variant(vm, io_custom_error(vm, "Other", fmt.aprintf("Failed to ignore '%s'", cname, allocator = allocator), allocator)))
			} else {
				push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			}
			return false
		case "reset":
			signum, cname, trappable, ok_s := parse_signal_spec(vm, args[0])
			if !ok_s || !trappable {
				msg := fmt.aprintf("Cannot reset signal '%s'", format_data(vm, args[0], allocator), allocator = allocator)
				push(vm, alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", msg, allocator)))
				return false
			}
			if !reset_os_signal_default(vm, signum) {
				push(vm, alloc_err_variant(vm, io_custom_error(vm, "Other", fmt.aprintf("Failed to reset '%s'", cname, allocator = allocator), allocator)))
			} else {
				push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
			}
			return false
		case "wait":
			timeout_ms := int(utils.to_int(args[0].value))
			if sname, ok := wait_next_trapped_signal(vm, timeout_ms, allocator); ok {
				push(vm, alloc_some_variant(vm, types.Data{kind = string, value = sname}))
			} else {
				push(vm, alloc_none_variant(vm))
			}
			return false
		case "hasPending":
			dispatch_pending_vm_signals(vm, allocator)
			signum, _, _, ok_s := parse_signal_spec(vm, args[0])
			if !ok_s {
				push(vm, types.data(false, nil))
				return false
			}
			pend := intrinsics.atomic_load_explicit(&g_sig_pending_mask, .Acquire)
			push(vm, types.data((pend & (u64(1) << u64(signum))) != 0, nil))
			return false
		case "count":
			signum, _, _, ok_s := parse_signal_spec(vm, args[0])
			if !ok_s {
				push(vm, types.data(i64(0), nil))
				return false
			}
			cnt := intrinsics.atomic_load(&g_sig_total_counts[signum])
			push(vm, types.data(i64(cnt), nil))
			return false
		case "raise":
			push(vm, signal_send_to_pid(vm, os.get_pid(), args[0], allocator))
			return false
		}
	}

	if arity == 2 {
		switch method_name {
		case "on", "handle":
			push(vm, register_signal_callback(vm, args[0], args[1], allocator))
			return false
		case "send", "kill":
			pid := int(utils.to_int(args[0].value))
			push(vm, signal_send_to_pid(vm, pid, args[1], allocator))
			return false
		}
	}

	if arity >= 2 && method_name == "trap" {
		for item in args {
			if err_v, ok_t := register_signal_trap_item(vm, item, allocator); !ok_t {
				push(vm, err_v)
				return false
			}
		}
		push(vm, alloc_ok_variant(vm, types.data(nil, nil)))
		return false
	}

	fmt.eprintfln("Unknown Signal method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}

try_handle_sys_signal_invoke :: proc(
	vm: ^VM,
	method_name: string,
	args: []types.Data,
	allocator: mem.Allocator,
) -> (types.Data, bool) {
	arity := len(args)
	switch method_name {
	case "isInterrupted":
		if arity == 0 {
			dispatch_pending_vm_signals(vm, allocator)
			return types.data(intrinsics.atomic_load_explicit(&g_sig_interrupted_flag, .Acquire) != 0, nil), true
		}
	case "pollSignal":
		if arity == 0 {
			if sname, ok := poll_next_trapped_signal(vm, allocator); ok {
				return alloc_some_variant(vm, types.Data{kind = string, value = sname}), true
			}
			return alloc_none_variant(vm), true
		}
	case "waitSignal":
		if arity == 0 || arity == 1 {
			tms := int(utils.to_int(args[0].value)) if arity == 1 else -1
			if sname, ok := wait_next_trapped_signal(vm, tms, allocator); ok {
				return alloc_some_variant(vm, types.Data{kind = string, value = sname}), true
			}
			return alloc_none_variant(vm), true
		}
	case "hasSignal":
		if arity == 0 {
			dispatch_pending_vm_signals(vm, allocator)
			pend := intrinsics.atomic_load_explicit(&g_sig_pending_mask, .Acquire)
			cb := intrinsics.atomic_load_explicit(&g_sig_callback_mask, .Acquire)
			return types.data((pend & (~cb)) != 0, nil), true
		}
		if arity == 1 {
			dispatch_pending_vm_signals(vm, allocator)
			signum, _, _, ok_s := parse_signal_spec(vm, args[0])
			if !ok_s do return types.data(false, nil), true
			pend := intrinsics.atomic_load_explicit(&g_sig_pending_mask, .Acquire)
			return types.data((pend & (u64(1) << u64(signum))) != 0, nil), true
		}
	case "trapSignal", "trapSignals":
		if arity >= 1 {
			if arity == 1 && args[0].kind == types.ref {
				obj := heap_at(vm, i64(args[0].value.(types.ref)))
				_, is_l := obj.(^heap.List)
				_, is_a := obj.(^heap.Array)
				_, is_ab := obj.(^heap.ArrayBuffer)
				_, is_dq := obj.(^heap.Deque)
				if is_l || is_a || is_ab || is_dq {
					seq := extract_seq_slice(vm, args[0], allocator)
					for item in seq {
						if err_v, ok_t := register_signal_trap_item(vm, item, allocator); !ok_t {
							return err_v, true
						}
					}
					return alloc_ok_variant(vm, types.data(nil, nil)), true
				}
			}
			for item in args {
				if err_v, ok_t := register_signal_trap_item(vm, item, allocator); !ok_t {
					return err_v, true
				}
			}
			return alloc_ok_variant(vm, types.data(nil, nil)), true
		}
	case "onSignal":
		if arity == 2 {
			return register_signal_callback(vm, args[0], args[1], allocator), true
		}
	case "ignoreSignal":
		if arity == 1 {
			signum, cname, trappable, ok_s := parse_signal_spec(vm, args[0])
			if !ok_s || !trappable {
				return alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", fmt.aprintf("Cannot ignore signal '%s'", format_data(vm, args[0], allocator), allocator = allocator), allocator)), true
			}
			if vm != nil && signum >= 0 && signum < len(vm.signal_handlers) {
				vm.signal_handlers[signum] = types.Data{}
			}
			if !install_os_signal_ignore(signum) {
				return alloc_err_variant(vm, io_custom_error(vm, "Other", fmt.aprintf("Failed to ignore '%s'", cname, allocator = allocator), allocator)), true
			}
			return alloc_ok_variant(vm, types.data(nil, nil)), true
		}
	case "resetSignal":
		if arity == 1 {
			signum, cname, trappable, ok_s := parse_signal_spec(vm, args[0])
			if !ok_s || !trappable {
				return alloc_err_variant(vm, io_custom_error(vm, "InvalidInput", fmt.aprintf("Cannot reset signal '%s'", format_data(vm, args[0], allocator), allocator = allocator), allocator)), true
			}
			if !reset_os_signal_default(vm, signum) {
				return alloc_err_variant(vm, io_custom_error(vm, "Other", fmt.aprintf("Failed to reset '%s'", cname, allocator = allocator), allocator)), true
			}
			return alloc_ok_variant(vm, types.data(nil, nil)), true
		}
	case "resetAllSignals":
		if arity == 0 {
			signal_reset_all_for_vm(vm)
			return types.data(nil, nil), true
		}
	case "clearSignals":
		if arity == 0 {
			intrinsics.atomic_store(&g_sig_pending_mask, 0)
			intrinsics.atomic_store(&g_sig_interrupted_flag, 0)
			for s in 1 ..< MAX_TRACKED_SIGNALS {
				intrinsics.atomic_store(&g_sig_unread_counts[s], 0)
			}
			return types.data(nil, nil), true
		}
	case "sendSignal":
		if arity == 2 {
			pid := int(utils.to_int(args[0].value))
			return signal_send_to_pid(vm, pid, args[1], allocator), true
		}
	}
	return types.Data{}, false
}
