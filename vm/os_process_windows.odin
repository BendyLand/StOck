#+build windows
package vm

import "core:mem"
import "core:os"
import "core:time"

// ============================================================================
// Windows Subprocess Spawning & Piped Execution Wrappers
// ============================================================================

os_process_start :: proc(desc: os.Process_Desc) -> (os.Process, os.Error) {
	return os.process_start(desc)
}

os_process_exec :: proc(
	desc: os.Process_Desc,
	stdin_bytes: []u8,
	allocator: mem.Allocator,
) -> (state: os.Process_State, stdout: []u8, stderr: []u8, err: os.Error) {
	if len(stdin_bytes) == 0 {
		return os.process_exec(desc, allocator)
	}

	stdin_r, stdin_w := os.pipe() or_return
	stdout_r, stdout_w := os.pipe() or_return
	defer os.close(stdout_r)
	stderr_r, stderr_w := os.pipe() or_return
	defer os.close(stderr_r)

	proc_handle: os.Process
	{
		defer os.close(stdin_r)
		defer os.close(stdout_w)
		defer os.close(stderr_w)
		d := desc
		d.stdin = stdin_r
		d.stdout = stdout_w
		d.stderr = stderr_w
		proc_handle, err = os.process_start(d)
		if err != nil {
			_ = os.close(stdin_w)
			return {}, nil, nil, err
		}
	}

	stdout_b := make([dynamic]u8, 0, allocator)
	stderr_b := make([dynamic]u8, 0, allocator)
	in_off := 0
	stdin_closed := false
	stdout_done := false
	stderr_done := false
	buf: [8192]u8

	for !stdin_closed || !stdout_done || !stderr_done {
		did_io := false

		for !stdout_done {
			has_d, perr := os.pipe_has_data(stdout_r)
			if has_d || perr == .Broken_Pipe {
				n, rerr := os.read(stdout_r, buf[:])
				if n > 0 {
					append(&stdout_b, ..buf[:n])
					did_io = true
				}
				if rerr == .EOF || rerr == .Broken_Pipe || (perr == .Broken_Pipe && n == 0) {
					stdout_done = true
					break
				} else if rerr != nil {
					err = rerr
					break
				}
				if !has_d {
					break
				}
			} else if perr != nil {
				stdout_done = true
				break
			} else {
				break
			}
		}
		if err != nil do break

		for !stderr_done {
			has_d, perr := os.pipe_has_data(stderr_r)
			if has_d || perr == .Broken_Pipe {
				n, rerr := os.read(stderr_r, buf[:])
				if n > 0 {
					append(&stderr_b, ..buf[:n])
					did_io = true
				}
				if rerr == .EOF || rerr == .Broken_Pipe || (perr == .Broken_Pipe && n == 0) {
					stderr_done = true
					break
				} else if rerr != nil {
					err = rerr
					break
				}
				if !has_d {
					break
				}
			} else if perr != nil {
				stderr_done = true
				break
			} else {
				break
			}
		}
		if err != nil do break

		if !stdin_closed {
			chunk_end := min(len(stdin_bytes), in_off + 4096)
			if in_off < chunk_end {
				nw, werr := os.write(stdin_w, stdin_bytes[in_off:chunk_end])
				if nw > 0 {
					in_off += nw
					did_io = true
				}
				if werr != nil || in_off >= len(stdin_bytes) {
					_ = os.close(stdin_w)
					stdin_closed = true
				}
			} else {
				_ = os.close(stdin_w)
				stdin_closed = true
			}
		} else if !did_io && (!stdout_done || !stderr_done) {
			time.sleep(50 * time.Microsecond)
		}
	}

	if !stdin_closed {
		_ = os.close(stdin_w)
	}

	if err != nil {
		st, _ := os.process_wait(proc_handle, 0)
		if !st.exited {
			_ = os.process_kill(proc_handle)
			_, _ = os.process_wait(proc_handle)
		}
		return {}, nil, nil, err
	}

	state, err = os.process_wait(proc_handle)
	return state, stdout_b[:], stderr_b[:], err
}
