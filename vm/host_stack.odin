package vm

import "core:sys/posix"
import "core:thread"

// ============================================================================
// Host (Odin) Stack Budget for Re-entrant Native Callbacks
// ============================================================================
//
// StOck call frames live on the VM heap, so ordinary recursion never touches the
// host stack. Native higher-order built-ins (`List.map`, `sortWith`, `foldLeft`,
// `PriorityQueue` comparators, ...) re-enter the interpreter loop synchronously,
// however, and each nested re-entry consumes host stack. `run_on_large_stack`
// gives the interpreter a generous dedicated stack, and `host_stack_exhausted`
// lets re-entry points fail with a clean `StackOverflowError` long before the
// host stack's guard page would turn into a segfault.

LARGE_HOST_STACK_BYTES :: 512 * 1024 * 1024
HOST_STACK_SAFETY_MARGIN :: 2 * 1024 * 1024
FALLBACK_HOST_STACK_BYTES :: 8 * 1024 * 1024

@(thread_local) host_stack_base: uintptr
@(thread_local) host_stack_budget: uint

@(private = "file")
current_stack_address :: #force_no_inline proc "contextless" () -> uintptr {
	marker: int
	return uintptr(&marker)
}

@(private = "file")
budget_from_size :: proc(size: uint) -> uint {
	if size > 2 * HOST_STACK_SAFETY_MARGIN {
		return size - HOST_STACK_SAFETY_MARGIN
	}
	return size / 2
}

// Records the stack baseline for the current thread the first time a VM runs on it.
ensure_host_stack_baseline :: proc() {
	if host_stack_base != 0 {
		return
	}
	host_stack_base = current_stack_address()
	size := uint(FALLBACK_HOST_STACK_BYTES)
	when ODIN_OS == .Linux || ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD {
		rl: posix.rlimit
		if posix.getrlimit(.STACK, &rl) == .OK && rl.rlim_cur > 0 && rl.rlim_cur != posix.RLIM_INFINITY {
			size = uint(rl.rlim_cur)
		}
	}
	host_stack_budget = budget_from_size(size)
}

host_stack_exhausted :: proc() -> bool {
	ensure_host_stack_baseline()
	here := current_stack_address()
	if here >= host_stack_base {
		return false
	}
	return uint(host_stack_base - here) > host_stack_budget
}

// Runs `fn(data)` on a dedicated thread with a large stack and waits for it.
// Falls back to running inline if the platform refuses the larger stack.
run_on_large_stack :: proc(data: $T, fn: proc(data: T)) {
	Payload :: struct {
		data: T,
		fn:   proc(data: T),
		size: uint,
	}
	entry :: proc(p: ^Payload) {
		host_stack_base = current_stack_address()
		host_stack_budget = budget_from_size(p.size)
		p.fn(p.data)
	}

	payload := new(Payload)
	defer free(payload)
	payload.data = data
	payload.fn = fn
	payload.size = FALLBACK_HOST_STACK_BYTES

	when ODIN_OS == .Linux || ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD {
		// core:thread sizes new stacks from RLIMIT_STACK, so raise the soft limit just
		// long enough to spawn the worker, then restore it so child processes inherit
		// the user's original limit.
		original: posix.rlimit
		if posix.getrlimit(.STACK, &original) == .OK {
			wanted := posix.rlim_t(LARGE_HOST_STACK_BYTES)
			if original.rlim_max != posix.RLIM_INFINITY && original.rlim_max < wanted {
				wanted = original.rlim_max
			}
			raised := original
			raised.rlim_cur = wanted
			if posix.setrlimit(.STACK, &raised) == .OK {
				payload.size = uint(wanted)
				t := thread.create_and_start_with_poly_data(payload, entry)
				_ = posix.setrlimit(.STACK, &original)
				if t != nil {
					thread.join(t)
					thread.destroy(t)
					return
				}
				payload.size = FALLBACK_HOST_STACK_BYTES
			}
		}
	}
	fn(data)
}
