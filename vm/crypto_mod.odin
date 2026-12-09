package vm

import "core:crypto"
import crypto_hash "core:crypto/hash"
import "core:crypto/hmac"
import "core:fmt"
import "core:hash"
import "core:math/bits"
import "core:mem"
import "core:strings"

import "../heap"
import "../types"
import "../utils"

// ============================================================================
// Built-in `Crypto` Module (`std.crypto`)
// OS CSPRNG, CRC32, SHA-256/384/512, SHA3-256, BLAKE2b, BLAKE3, HMAC, Constant-Time Eq
// ============================================================================

is_crypto_module_tag :: proc(tag: string) -> bool {
	return tag == "Crypto#Module"
}

extract_bytes_or_string_view :: proc(vm: ^VM, d: types.Data, label: string, allocator: mem.Allocator) -> []u8 {
	if d.kind == string {
		s := d.value.(string)
		return transmute([]u8)s
	}
	if d.kind == types.ref {
		if obj, exists := heap_lookup(vm, i64(d.value.(types.ref))); exists {
			if b, is_b := obj.(^heap.Bytes); is_b {
				return b[:]
			}
		}
	}
	assert_msg(false, fmt.aprintf("%s expects Bytes or String", label, allocator = allocator), vm, allocator)
	return nil
}

// ============================================================================
// Pure-Odin Official Specification BLAKE3 Implementation
// ============================================================================

BLAKE3_OUT_LEN   :: 32
BLAKE3_KEY_LEN   :: 32
BLAKE3_BLOCK_LEN :: 64
BLAKE3_CHUNK_LEN :: 1024

BLAKE3_CHUNK_START :: u32(1 << 0)
BLAKE3_CHUNK_END   :: u32(1 << 1)
BLAKE3_PARENT      :: u32(1 << 2)
BLAKE3_ROOT        :: u32(1 << 3)
BLAKE3_KEYED_HASH  :: u32(1 << 4)

@(rodata)
BLAKE3_IV := [8]u32{
	0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A,
	0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19,
}

@(rodata)
BLAKE3_MSG_PERMUTATION := [16]u8{2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8}

blake3_g :: #force_inline proc(state: ^[16]u32, a, b, c, d: int, mx, my: u32) {
	state[a] = state[a] + state[b] + mx
	state[d] = bits.rotate_left32(state[d] ~ state[a], -16)
	state[c] = state[c] + state[d]
	state[b] = bits.rotate_left32(state[b] ~ state[c], -12)
	state[a] = state[a] + state[b] + my
	state[d] = bits.rotate_left32(state[d] ~ state[a], -8)
	state[c] = state[c] + state[d]
	state[b] = bits.rotate_left32(state[b] ~ state[c], -7)
}

blake3_round :: #force_inline proc(state: ^[16]u32, m: ^[16]u32) {
	// Mix columns
	blake3_g(state, 0, 4, 8, 12, m[0], m[1])
	blake3_g(state, 1, 5, 9, 13, m[2], m[3])
	blake3_g(state, 2, 6, 10, 14, m[4], m[5])
	blake3_g(state, 3, 7, 11, 15, m[6], m[7])
	// Mix diagonals
	blake3_g(state, 0, 5, 10, 15, m[8], m[9])
	blake3_g(state, 1, 6, 11, 12, m[10], m[11])
	blake3_g(state, 2, 7, 8, 13, m[12], m[13])
	blake3_g(state, 3, 4, 9, 14, m[14], m[15])
}

blake3_permute :: #force_inline proc(m: ^[16]u32) {
	permuted: [16]u32
	for i in 0 ..< 16 {
		permuted[i] = m[BLAKE3_MSG_PERMUTATION[i]]
	}
	m^ = permuted
}

blake3_compress :: proc(
	cv: [8]u32,
	block_words: [16]u32,
	counter: u64,
	block_len: u32,
	flags: u32,
) -> [16]u32 {
	state := [16]u32{
		cv[0], cv[1], cv[2], cv[3],
		cv[4], cv[5], cv[6], cv[7],
		BLAKE3_IV[0], BLAKE3_IV[1], BLAKE3_IV[2], BLAKE3_IV[3],
		u32(counter), u32(counter >> 32), block_len, flags,
	}
	block := block_words
	blake3_round(&state, &block); blake3_permute(&block)
	blake3_round(&state, &block); blake3_permute(&block)
	blake3_round(&state, &block); blake3_permute(&block)
	blake3_round(&state, &block); blake3_permute(&block)
	blake3_round(&state, &block); blake3_permute(&block)
	blake3_round(&state, &block); blake3_permute(&block)
	blake3_round(&state, &block)

	for i in 0 ..< 8 {
		state[i] ~= state[i + 8]
		state[i + 8] ~= cv[i]
	}
	return state
}

blake3_words_from_le_bytes :: proc(raw: []u8, out_words: ^[16]u32) {
	buf: [64]u8
	if len(raw) > 0 {
		copy(buf[:len(raw)], raw)
	}
	for i in 0 ..< 16 {
		off := i * 4
		out_words[i] = u32(buf[off]) | (u32(buf[off + 1]) << 8) | (u32(buf[off + 2]) << 16) | (u32(buf[off + 3]) << 24)
	}
}

Blake3Output :: struct {
	input_cv:    [8]u32,
	block_words: [16]u32,
	counter:     u64,
	block_len:   u32,
	flags:       u32,
}

blake3_output_cv :: proc(o: Blake3Output) -> [8]u32 {
	full := blake3_compress(o.input_cv, o.block_words, o.counter, o.block_len, o.flags)
	return [8]u32{full[0], full[1], full[2], full[3], full[4], full[5], full[6], full[7]}
}

blake3_output_root_bytes :: proc(o: Blake3Output, out: []u8) {
	pos := 0
	out_block_counter: u64 = 0
	for pos < len(out) {
		words := blake3_compress(o.input_cv, o.block_words, out_block_counter, o.block_len, o.flags | BLAKE3_ROOT)
		for w in words {
			if pos >= len(out) do break
			wb := [4]u8{u8(w), u8(w >> 8), u8(w >> 16), u8(w >> 24)}
			take := min(4, len(out) - pos)
			copy(out[pos : pos + take], wb[:take])
			pos += take
		}
		out_block_counter += 1
	}
}

blake3_chunk_output :: proc(chunk: []u8, key_words: [8]u32, chunk_counter: u64, base_flags: u32) -> Blake3Output {
	cv := key_words
	pos := 0
	blocks_compressed := 0
	// Compress all blocks except the final block of the chunk
	for len(chunk) - pos > BLAKE3_BLOCK_LEN {
		bw: [16]u32
		blake3_words_from_le_bytes(chunk[pos : pos + BLAKE3_BLOCK_LEN], &bw)
		fl := base_flags
		if blocks_compressed == 0 do fl |= BLAKE3_CHUNK_START
		full := blake3_compress(cv, bw, chunk_counter, BLAKE3_BLOCK_LEN, fl)
		cv = [8]u32{full[0], full[1], full[2], full[3], full[4], full[5], full[6], full[7]}
		pos += BLAKE3_BLOCK_LEN
		blocks_compressed += 1
	}
	rem := chunk[pos:]
	last_words: [16]u32
	blake3_words_from_le_bytes(rem, &last_words)
	last_flags := base_flags | BLAKE3_CHUNK_END
	if blocks_compressed == 0 do last_flags |= BLAKE3_CHUNK_START
	return Blake3Output{
		input_cv    = cv,
		block_words = last_words,
		counter     = chunk_counter,
		block_len   = u32(len(rem)),
		flags       = last_flags,
	}
}

blake3_parent_output :: proc(left_cv, right_cv, key_words: [8]u32, base_flags: u32) -> Blake3Output {
	bw: [16]u32
	for i in 0 ..< 8 {
		bw[i] = left_cv[i]
		bw[8 + i] = right_cv[i]
	}
	return Blake3Output{
		input_cv    = key_words,
		block_words = bw,
		counter     = 0,
		block_len   = BLAKE3_BLOCK_LEN,
		flags       = base_flags | BLAKE3_PARENT,
	}
}

blake3_hash_internal :: proc(data: []u8, key_words: [8]u32, base_flags: u32, dst: []u8) {
	if len(data) <= BLAKE3_CHUNK_LEN {
		out := blake3_chunk_output(data, key_words, 0, base_flags)
		blake3_output_root_bytes(out, dst)
		return
	}

	cv_stack: [54][8]u32
	stack_len := 0
	pos := 0
	chunk_counter: u64 = 0

	for len(data) - pos > BLAKE3_CHUNK_LEN {
		co := blake3_chunk_output(data[pos : pos + BLAKE3_CHUNK_LEN], key_words, chunk_counter, base_flags)
		new_cv := blake3_output_cv(co)
		total_chunks := chunk_counter + 1
		for (total_chunks & 1) == 0 {
			stack_len -= 1
			new_cv = blake3_output_cv(blake3_parent_output(cv_stack[stack_len], new_cv, key_words, base_flags))
			total_chunks >>= 1
		}
		cv_stack[stack_len] = new_cv
		stack_len += 1
		pos += BLAKE3_CHUNK_LEN
		chunk_counter += 1
	}

	final_out := blake3_chunk_output(data[pos:], key_words, chunk_counter, base_flags)
	for stack_len > 0 {
		stack_len -= 1
		final_out = blake3_parent_output(cv_stack[stack_len], blake3_output_cv(final_out), key_words, base_flags)
	}
	blake3_output_root_bytes(final_out, dst)
}

compute_blake3 :: proc(data: []u8, dst: []u8) {
	blake3_hash_internal(data, BLAKE3_IV, 0, dst)
}

compute_blake3_keyed :: proc(key: []u8, data: []u8, dst: []u8) -> bool {
	if len(key) != BLAKE3_KEY_LEN {
		return false
	}
	kw: [8]u32
	for i in 0 ..< 8 {
		off := i * 4
		kw[i] = u32(key[off]) | (u32(key[off + 1]) << 8) | (u32(key[off + 2]) << 16) | (u32(key[off + 3]) << 24)
	}
	blake3_hash_internal(data, kw, BLAKE3_KEYED_HASH, dst)
	return true
}

// ============================================================================
// Crypto#Module Dispatch
// ============================================================================

resolve_hmac_alg :: proc(name: string) -> (crypto_hash.Algorithm, bool) {
	norm := strings.trim_space(name)
	if strings.equal_fold(norm, "sha256") || strings.equal_fold(norm, "sha-256") {
		return .SHA256, true
	}
	if strings.equal_fold(norm, "sha384") || strings.equal_fold(norm, "sha-384") {
		return .SHA384, true
	}
	if strings.equal_fold(norm, "sha512") || strings.equal_fold(norm, "sha-512") {
		return .SHA512, true
	}
	if strings.equal_fold(norm, "sha3-256") || strings.equal_fold(norm, "sha3_256") {
		return .SHA3_256, true
	}
	if strings.equal_fold(norm, "blake2b") {
		return .BLAKE2B, true
	}
	if strings.equal_fold(norm, "blake2s") {
		return .BLAKE2S, true
	}
	if strings.equal_fold(norm, "sha1") || strings.equal_fold(norm, "sha-1") {
		return .Insecure_SHA1, true
	}
	return .Invalid, false
}

handle_crypto_module_get_member :: proc(vm: ^VM, member: string, allocator: mem.Allocator) -> bool {
	if member == "toString" {
		push(vm, types.Data{kind = string, value = "Crypto"})
		return false
	}
	if member == "randomUuid" {
		if vm.comptime_mode {
			vm.comptime_aborted = true
			return false
		}
		push(vm, types.Data{kind = string, value = generate_uuid_v4(allocator)})
		return false
	}
	fmt.eprintfln("Unknown Crypto member '%s'", member)
	vm_fatal_exit(vm)
}

generate_uuid_v4 :: proc(allocator: mem.Allocator) -> string {
	raw: [16]u8
	crypto.rand_bytes(raw[:])
	raw[6] = (raw[6] & 0x0F) | 0x40 // version 4
	raw[8] = (raw[8] & 0x3F) | 0x80 // RFC 4122 variant
	return fmt.aprintf(
		"%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
		raw[0], raw[1], raw[2], raw[3],
		raw[4], raw[5],
		raw[6], raw[7],
		raw[8], raw[9],
		raw[10], raw[11], raw[12], raw[13], raw[14], raw[15],
		allocator = allocator,
	)
}

handle_crypto_module_invoke :: proc(
	vm: ^VM,
	method_name: string,
	arity: int,
	allocator: mem.Allocator,
) -> bool {
	args_buf: [8]types.Data
	_, args := pop_call_args(vm, arity, &args_buf, allocator)

	if arity == 0 {
		return handle_crypto_module_get_member(vm, method_name, allocator)
	}

	if arity == 1 {
		switch method_name {
		case "randomBytes":
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return false
			}
			n := int(utils.to_int(args[0].value))
			assert_msg(n >= 0, "Crypto.randomBytes requires non-negative length", vm, allocator)
			b := new(heap.Bytes)
			b^ = make(heap.Bytes, n)
			if n > 0 {
				crypto.rand_bytes(b[:])
			}
			id := alloc_heap_obj(vm, b)
			push(vm, types.data(types.ref(id), nil))
			return false
		case "randomHex":
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return false
			}
			n := int(utils.to_int(args[0].value))
			assert_msg(n >= 0, "Crypto.randomHex requires non-negative byte length", vm, allocator)
			raw := make([]u8, n, allocator)
			if n > 0 {
				crypto.rand_bytes(raw)
			}
			push(vm, types.Data{kind = string, value = encode_bytes_hex(raw, allocator)})
			return false
		case "randomInt":
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return false
			}
			bound := utils.to_int(args[0].value)
			assert_msg(bound > 0, "Crypto.randomInt bound must be positive", vm, allocator)
			ubound := u64(bound)
			threshold := (~ubound + 1) % ubound
			buf: [8]u8
			for {
				crypto.rand_bytes(buf[:])
				r := read_u64_le(buf[:])
				if r >= threshold {
					push(vm, types.data(i64(r % ubound), nil))
					return false
				}
			}
		case "crc32":
			raw := extract_bytes_or_string_view(vm, args[0], "Crypto.crc32", allocator)
			if vm.test_failed do return false
			c := hash.crc32(raw)
			push(vm, types.data(i64(u64(c)), nil))
			return false
		case "crc32Hex":
			raw := extract_bytes_or_string_view(vm, args[0], "Crypto.crc32Hex", allocator)
			if vm.test_failed do return false
			c := hash.crc32(raw)
			push(vm, types.Data{kind = string, value = fmt.aprintf("%08x", c, allocator = allocator)})
			return false
		case "adler32":
			raw := extract_bytes_or_string_view(vm, args[0], "Crypto.adler32", allocator)
			if vm.test_failed do return false
			c := hash.adler32(raw)
			push(vm, types.data(i64(u64(c)), nil))
			return false
		case "sha256", "sha256Bytes":
			raw := extract_bytes_or_string_view(vm, args[0], "Crypto.sha256", allocator)
			if vm.test_failed do return false
			digest: [32]u8
			_ = crypto_hash.hash_bytes_to_buffer(.SHA256, raw, digest[:])
			if method_name == "sha256Bytes" {
				push(vm, make_bytes_from_slice(vm, digest[:]))
			} else {
				push(vm, types.Data{kind = string, value = encode_bytes_hex(digest[:], allocator)})
			}
			return false
		case "sha384", "sha384Bytes":
			raw := extract_bytes_or_string_view(vm, args[0], "Crypto.sha384", allocator)
			if vm.test_failed do return false
			digest: [48]u8
			_ = crypto_hash.hash_bytes_to_buffer(.SHA384, raw, digest[:])
			if method_name == "sha384Bytes" {
				push(vm, make_bytes_from_slice(vm, digest[:]))
			} else {
				push(vm, types.Data{kind = string, value = encode_bytes_hex(digest[:], allocator)})
			}
			return false
		case "sha512", "sha512Bytes":
			raw := extract_bytes_or_string_view(vm, args[0], "Crypto.sha512", allocator)
			if vm.test_failed do return false
			digest: [64]u8
			_ = crypto_hash.hash_bytes_to_buffer(.SHA512, raw, digest[:])
			if method_name == "sha512Bytes" {
				push(vm, make_bytes_from_slice(vm, digest[:]))
			} else {
				push(vm, types.Data{kind = string, value = encode_bytes_hex(digest[:], allocator)})
			}
			return false
		case "sha3_256", "sha3_256Bytes":
			raw := extract_bytes_or_string_view(vm, args[0], "Crypto.sha3_256", allocator)
			if vm.test_failed do return false
			digest: [32]u8
			_ = crypto_hash.hash_bytes_to_buffer(.SHA3_256, raw, digest[:])
			if method_name == "sha3_256Bytes" {
				push(vm, make_bytes_from_slice(vm, digest[:]))
			} else {
				push(vm, types.Data{kind = string, value = encode_bytes_hex(digest[:], allocator)})
			}
			return false
		case "blake2b", "blake2bBytes":
			raw := extract_bytes_or_string_view(vm, args[0], "Crypto.blake2b", allocator)
			if vm.test_failed do return false
			digest: [64]u8
			_ = crypto_hash.hash_bytes_to_buffer(.BLAKE2B, raw, digest[:])
			if method_name == "blake2bBytes" {
				push(vm, make_bytes_from_slice(vm, digest[:]))
			} else {
				push(vm, types.Data{kind = string, value = encode_bytes_hex(digest[:], allocator)})
			}
			return false
		case "blake3", "blake3Bytes":
			raw := extract_bytes_or_string_view(vm, args[0], "Crypto.blake3", allocator)
			if vm.test_failed do return false
			digest: [32]u8
			compute_blake3(raw, digest[:])
			if method_name == "blake3Bytes" {
				push(vm, make_bytes_from_slice(vm, digest[:]))
			} else {
				push(vm, types.Data{kind = string, value = encode_bytes_hex(digest[:], allocator)})
			}
			return false
		}
	}

	if arity == 2 {
		switch method_name {
		case "randomInt", "randomBetween":
			if vm.comptime_mode {
				vm.comptime_aborted = true
				return false
			}
			lo := utils.to_int(args[0].value)
			hi := utils.to_int(args[1].value)
			assert_msg(hi > lo, "Crypto.randomInt(lo, hi) requires hi > lo", vm, allocator)
			ubound := u64(hi - lo)
			threshold := (~ubound + 1) % ubound
			buf: [8]u8
			for {
				crypto.rand_bytes(buf[:])
				r := read_u64_le(buf[:])
				if r >= threshold {
					push(vm, types.data(lo + i64(r % ubound), nil))
					return false
				}
			}
		case "blake3", "blake3Bytes":
			// `Crypto.blake3(data, outLen)` extendable-output XOF mode!
			raw := extract_bytes_or_string_view(vm, args[0], "Crypto.blake3", allocator)
			if vm.test_failed do return false
			out_len := int(utils.to_int(args[1].value))
			assert_msg(out_len > 0 && out_len <= 1_048_576, "Crypto.blake3 output length must be in 1..1048576", vm, allocator)
			digest := make([]u8, out_len, allocator)
			compute_blake3(raw, digest)
			if method_name == "blake3Bytes" {
				push(vm, make_bytes_from_slice(vm, digest))
			} else {
				push(vm, types.Data{kind = string, value = encode_bytes_hex(digest, allocator)})
			}
			return false
		case "blake3Keyed", "blake3KeyedBytes":
			key := extract_bytes_or_string_view(vm, args[0], "Crypto.blake3Keyed", allocator)
			msg := extract_bytes_or_string_view(vm, args[1], "Crypto.blake3Keyed", allocator)
			if vm.test_failed do return false
			digest: [32]u8
			if !compute_blake3_keyed(key, msg, digest[:]) {
				push(vm, alloc_err_variant(vm, types.Data{kind = string, value = "Crypto.blake3Keyed requires an exact 32-byte key"}))
				return false
			}
			if method_name == "blake3KeyedBytes" {
				push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, digest[:])))
			} else {
				push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = encode_bytes_hex(digest[:], allocator)}))
			}
			return false
		case "hmacSha256", "hmacSha256Bytes":
			key := extract_bytes_or_string_view(vm, args[0], "Crypto.hmacSha256", allocator)
			msg := extract_bytes_or_string_view(vm, args[1], "Crypto.hmacSha256", allocator)
			if vm.test_failed do return false
			tag: [32]u8
			hmac.sum(.SHA256, tag[:], msg, key)
			if method_name == "hmacSha256Bytes" {
				push(vm, make_bytes_from_slice(vm, tag[:]))
			} else {
				push(vm, types.Data{kind = string, value = encode_bytes_hex(tag[:], allocator)})
			}
			return false
		case "hmacSha512", "hmacSha512Bytes":
			key := extract_bytes_or_string_view(vm, args[0], "Crypto.hmacSha512", allocator)
			msg := extract_bytes_or_string_view(vm, args[1], "Crypto.hmacSha512", allocator)
			if vm.test_failed do return false
			tag: [64]u8
			hmac.sum(.SHA512, tag[:], msg, key)
			if method_name == "hmacSha512Bytes" {
				push(vm, make_bytes_from_slice(vm, tag[:]))
			} else {
				push(vm, types.Data{kind = string, value = encode_bytes_hex(tag[:], allocator)})
			}
			return false
		case "constantTimeEquals", "secureEquals":
			a := extract_bytes_or_string_view(vm, args[0], "Crypto.constantTimeEquals", allocator)
			b := extract_bytes_or_string_view(vm, args[1], "Crypto.constantTimeEquals", allocator)
			if vm.test_failed do return false
			push(vm, types.data(crypto.compare_constant_time(a, b) == 1, nil))
			return false
		}
	}

	if arity == 3 && (method_name == "blake3Keyed" || method_name == "blake3KeyedBytes") {
		key := extract_bytes_or_string_view(vm, args[0], "Crypto.blake3Keyed", allocator)
		msg := extract_bytes_or_string_view(vm, args[1], "Crypto.blake3Keyed", allocator)
		if vm.test_failed do return false
		out_len := int(utils.to_int(args[2].value))
		assert_msg(out_len > 0 && out_len <= 1_048_576, "Crypto.blake3Keyed output length must be in 1..1048576", vm, allocator)
		digest := make([]u8, out_len, allocator)
		if !compute_blake3_keyed(key, msg, digest) {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = "Crypto.blake3Keyed requires an exact 32-byte key"}))
			return false
		}
		if method_name == "blake3KeyedBytes" {
			push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, digest)))
		} else {
			push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = encode_bytes_hex(digest, allocator)}))
		}
		return false
	}

	if arity == 3 && (method_name == "hmac" || method_name == "hmacBytes") {
		alg, ok_a := resolve_hmac_alg(utils.to_string(args[0].value))
		if !ok_a {
			push(vm, alloc_err_variant(vm, types.Data{kind = string, value = "Unsupported HMAC algorithm (expected sha256, sha384, sha512, sha3-256, blake2b, blake2s)"}))
			return false
		}
		key := extract_bytes_or_string_view(vm, args[1], "Crypto.hmac", allocator)
		msg := extract_bytes_or_string_view(vm, args[2], "Crypto.hmac", allocator)
		if vm.test_failed do return false
		tag_buf: [crypto_hash.MAX_DIGEST_SIZE]u8
		tag_slice := tag_buf[:crypto_hash.DIGEST_SIZES[alg]]
		hmac.sum(alg, tag_slice, msg, key)
		if method_name == "hmacBytes" {
			push(vm, alloc_ok_variant(vm, make_bytes_from_slice(vm, tag_slice)))
		} else {
			push(vm, alloc_ok_variant(vm, types.Data{kind = string, value = encode_bytes_hex(tag_slice, allocator)}))
		}
		return false
	}

	fmt.eprintfln("Unknown Crypto method: %s/%d", method_name, arity)
	vm_fatal_exit(vm)
}
