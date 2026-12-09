package repl

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_line_editor_utf8_and_history :: proc(t: ^testing.T) {
	tmp_hist := fmt.tprintf("%s/stock_repl_hist_test_%d.txt", os.temp_dir(context.temp_allocator), os.get_pid())
	defer _ = os.remove(tmp_hist)

	ed: LineEditor
	init_line_editor(&ed, tmp_hist)
	defer destroy_line_editor(&ed)

	// UTF-8 insertion, rune-boundary cursor movement, word deletion, and transpose
	editor_insert_str(&ed, "val λ = 10 + 32")
	testing.expect_value(t, editor_line(&ed), "val λ = 10 + 32")

	editor_delete_word_back(&ed) // removes "32"
	testing.expect_value(t, editor_line(&ed), "val λ = 10 + ")
	editor_insert_str(&ed, "23")
	editor_transpose(&ed) // "23" -> "32"
	testing.expect_value(t, editor_line(&ed), "val λ = 10 + 32")

	editor_move_home(&ed)
	for _ in 0 ..< 5 {
		editor_move_right(&ed) // 'v', 'a', 'l', ' ', 'λ' (2-byte rune)
	}
	editor_backspace(&ed) // deletes entire 2-byte 'λ' atomically
	editor_insert_str(&ed, "ans")
	testing.expect_value(t, editor_line(&ed), "val ans = 10 + 32")

	// History persistence, draft preservation, prefix search, and reverse search
	testing.expect(t, editor_add_history(&ed, "val x = 10"), "expected first history entry added")
	testing.expect(t, !editor_add_history(&ed, "val x = 10"), "expected consecutive duplicate suppressed")
	testing.expect(t, editor_add_history(&ed, "def double(n: Int): Int = n * 2"), "expected second history entry added")
	testing.expect(t, editor_add_history(&ed, "val y = double(x)"), "expected third history entry added")
	testing.expect(t, editor_save_history(&ed), "expected history save to succeed")

	ed2: LineEditor
	init_line_editor(&ed2, tmp_hist)
	defer destroy_line_editor(&ed2)
	testing.expect(t, editor_load_history(&ed2), "expected history load to succeed")
	testing.expect_value(t, len(ed2.history), 3)

	// Draft preserved across Up / Down
	editor_reset_line(&ed2)
	editor_insert_str(&ed2, "draftExpr")
	testing.expect(t, editor_history_prev(&ed2), "expected prev 1")
	testing.expect_value(t, editor_line(&ed2), "val y = double(x)")
	testing.expect(t, editor_history_prev(&ed2), "expected prev 2")
	testing.expect_value(t, editor_line(&ed2), "def double(n: Int): Int = n * 2")
	testing.expect(t, editor_history_next(&ed2), "expected next 1")
	testing.expect(t, editor_history_next(&ed2), "expected next to restore draft")
	testing.expect_value(t, editor_line(&ed2), "draftExpr")

	// Prefix-filtered history navigation (`val ` skips `def double...`)
	editor_reset_line(&ed2)
	editor_insert_str(&ed2, "val ")
	testing.expect(t, editor_history_prefix_prev(&ed2), "expected prefix hit 1")
	testing.expect_value(t, editor_line(&ed2), "val y = double(x)")
	testing.expect(t, editor_history_prefix_prev(&ed2), "expected prefix hit 2")
	testing.expect_value(t, editor_line(&ed2), "val x = 10")

	// Reverse history search
	ridx, rfound := editor_find_reverse_history(&ed2, "double(", len(ed2.history) - 1)
	testing.expect(t, rfound, "expected reverse search hit")
	testing.expect_value(t, ridx, 2)
	ridx2, rfound2 := editor_find_reverse_history(&ed2, "double", ridx - 1)
	testing.expect(t, rfound2, "expected older reverse search hit")
	testing.expect_value(t, ridx2, 1)
}

@(test)
test_repl_tab_completions :: proc(t: ^testing.T) {
	sess: ReplSession
	init_session(&sess, true)
	defer destroy_session(&sess)

	ed: LineEditor
	init_line_editor(&ed, "")
	defer destroy_line_editor(&ed)
	ed.complete_fn = repl_editor_complete_bridge
	ed.complete_ctx = &sess
	sess.editor = &ed

	_ = eval_chunk(&sess, "case class Account(ownerName: String, balanceCents: Int)")
	_ = eval_chunk(&sess, "val acct = Account(\"Ada\", 5000)")
	_ = eval_chunk(&sess, "extension (s: String):\n\tdef shoutLoud: String = s.toUpperCase + \"!\"")

	// 1. Meta-command single-match completion (`:dis<Tab>` -> `:disasm`)
	editor_reset_line(&ed)
	editor_insert_str(&ed, ":dis")
	changed1, menu1 := editor_apply_tab_completion(&ed, false, context.temp_allocator)
	testing.expect(t, changed1 && len(menu1) == 0, "expected unique :disasm completion")
	testing.expect_value(t, editor_line(&ed), ":disasm")

	// 2. Filepath completion for `:load examples/logs<Tab>` -> `logscope` LCP or `logscope.st`
	editor_reset_line(&ed)
	editor_insert_str(&ed, ":load examples/logscope.s")
	changed_fp, _ := editor_apply_tab_completion(&ed, false, context.temp_allocator)
	testing.expect(t, changed_fp, "expected filepath completion for examples/logscope.st")
	testing.expect_value(t, editor_line(&ed), ":load examples/logscope.st")

	// 3. Stdlib module dot completion (`Fs.readSt<Tab>` -> `Fs.readString`)
	editor_reset_line(&ed)
	editor_insert_str(&ed, "Fs.readSt")
	changed2, _ := editor_apply_tab_completion(&ed, false, context.temp_allocator)
	testing.expect(t, changed2, "expected Fs.readString completion")
	testing.expect_value(t, editor_line(&ed), "Fs.readString")

	// 4. User `case class` field & `.copy` dot completion (`acct.balance<Tab>` -> `acct.balanceCents`)
	editor_reset_line(&ed)
	editor_insert_str(&ed, "acct.balance")
	changed3, _ := editor_apply_tab_completion(&ed, false, context.temp_allocator)
	testing.expect(t, changed3, "expected acct.balanceCents completion")
	testing.expect_value(t, editor_line(&ed), "acct.balanceCents")

	// 5. User `extension` method dot completion (`"hello".shout<Tab>` -> `"hello".shoutLoud`)
	editor_reset_line(&ed)
	editor_insert_str(&ed, "\"hello\".shout")
	changed4, _ := editor_apply_tab_completion(&ed, false, context.temp_allocator)
	testing.expect(t, changed4, "expected extension method shoutLoud completion")
	testing.expect_value(t, editor_line(&ed), "\"hello\".shoutLoud")

	// 6. `import std.ff<Tab>` -> `import std.ffi`
	editor_reset_line(&ed)
	editor_insert_str(&ed, "import std.ff")
	changed5, _ := editor_apply_tab_completion(&ed, false, context.temp_allocator)
	testing.expect(t, changed5, "expected import std.ffi completion")
	testing.expect_value(t, editor_line(&ed), "import std.ffi")
}

@(test)
test_repl_doc_disasm_load_and_history_commands :: proc(t: ^testing.T) {
	tmp_st := fmt.tprintf("%s/stock_repl_load_test_%d.st", os.temp_dir(context.temp_allocator), os.get_pid())
	defer _ = os.remove(tmp_st)

	sample_code := `package demo

case class Vec2(x: Int, y: Int):
	def normSq: Int = x * x + y * y

object Vec2:
	def unitX: Vec2 = Vec2(1, 0)

def scaleVec(v: Vec2, k: Int): Vec2 =
	Vec2(v.x * k, v.y * k)

val loadedSeed = 7
`
	err := os.write_entire_file(tmp_st, transmute([]u8)sample_code)
	testing.expect(t, err == nil, "expected temporary .st file write to succeed")

	script := fmt.tprintf(
`:load %s
scaleVec(Vec2.unitX, loadedSeed).normSq
:doc Fs.lines
:doc scaleVec
:disasm scaleVec
:disasm (1 to 4).map(_ * 2)
:history 3
:quit
`, tmp_st)

	out := run_scripted_repl(script, context.temp_allocator)
	testing.expect(t, strings.contains(out, "loaded "), "expected :load confirmation")
	testing.expect(t, strings.contains(out, "res0: Int = 49"), "expected loaded declarations and val to evaluate to 49")
	testing.expect(t, strings.contains(out, "Fs.lines") && strings.contains(out, "Iterator[String]"), "expected :doc Fs.lines output")
	testing.expect(t, strings.contains(out, "def scaleVec(v: Vec2, k: Int): Vec2"), "expected :doc scaleVec signature")
	testing.expect(t, strings.contains(out, "top$scaleVec"), "expected :disasm scaleVec bytecode block")
	testing.expect(t, strings.contains(out, "__lambda_"), "expected :disasm expression lambda block")
	testing.expect(t, strings.contains(out, ":history 3"), "expected :history listing")
}
