#include "tree_sitter/parser.h"
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum TokenType {
    NEWLINE,
    INDENT,
    DEDENT,
    BLOCK_COMMENT,
    REGULAR_STRING_CONTENT,
    RAW_TRIPLE_STRING_CONTENT,
    INTERP_STRING_CONTENT,
    INTERP_TRIPLE_STRING_CONTENT,
};

#define MAX_INDENT_DEPTH 128

typedef struct {
    uint16_t indents[MAX_INDENT_DEPTH];
    uint16_t len;
    uint8_t pending_newline;
} Scanner;

static inline void advance(TSLexer *lexer) {
    lexer->advance(lexer, false);
}

static inline void skip(TSLexer *lexer) {
    lexer->advance(lexer, true);
}

static inline bool is_ident_start(int32_t c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_';
}

void *tree_sitter_stock_external_scanner_create(void) {
    Scanner *s = (Scanner *)calloc(1, sizeof(Scanner));
    s->indents[0] = 0;
    s->len = 1;
    s->pending_newline = 0;
    return s;
}

void tree_sitter_stock_external_scanner_destroy(void *payload) {
    free(payload);
}

unsigned tree_sitter_stock_external_scanner_serialize(void *payload, char *buffer) {
    Scanner *s = (Scanner *)payload;
    unsigned count = 0;
    buffer[count++] = (char)s->pending_newline;
    for (uint16_t i = 1; i < s->len && count + 2 <= TREE_SITTER_SERIALIZATION_BUFFER_SIZE; i++) {
        buffer[count++] = (char)(s->indents[i] & 0xFF);
        buffer[count++] = (char)((s->indents[i] >> 8) & 0xFF);
    }
    return count;
}

void tree_sitter_stock_external_scanner_deserialize(void *payload, const char *buffer, unsigned length) {
    Scanner *s = (Scanner *)payload;
    s->indents[0] = 0;
    s->len = 1;
    s->pending_newline = 0;
    if (length == 0) return;
    s->pending_newline = (uint8_t)buffer[0];
    for (unsigned i = 1; i + 1 < length && s->len < MAX_INDENT_DEPTH; i += 2) {
        uint16_t val = (uint16_t)((unsigned char)buffer[i]) |
                       ((uint16_t)((unsigned char)buffer[i + 1]) << 8);
        s->indents[s->len++] = val;
    }
}

static bool scan_nested_block_comment(TSLexer *lexer) {
    advance(lexer); // consume '*'
    int depth = 1;
    while (lexer->lookahead != 0 && depth > 0) {
        if (lexer->lookahead == '/') {
            advance(lexer);
            if (lexer->lookahead == '*') {
                advance(lexer);
                depth++;
            }
        } else if (lexer->lookahead == '*') {
            advance(lexer);
            if (lexer->lookahead == '/') {
                advance(lexer);
                depth--;
            }
        } else {
            advance(lexer);
        }
    }
    lexer->mark_end(lexer);
    lexer->result_symbol = BLOCK_COMMENT;
    return true;
}

static bool scan_raw_triple_string_close(TSLexer *lexer) {
    while (lexer->lookahead != 0) {
        if (lexer->lookahead == '"') {
            advance(lexer);
            if (lexer->lookahead == '"') {
                advance(lexer);
                if (lexer->lookahead == '"') {
                    advance(lexer);
                    while (lexer->lookahead == '"') {
                        advance(lexer);
                    }
                    lexer->mark_end(lexer);
                    return true;
                }
            }
            continue;
        }
        advance(lexer);
    }
    return false;
}

static bool lookahead_is_keyword_else(TSLexer *lexer) {
    if (lexer->lookahead != 'e') return false;
    advance(lexer);
    if (lexer->lookahead != 'l') return false;
    advance(lexer);
    if (lexer->lookahead != 's') return false;
    advance(lexer);
    if (lexer->lookahead != 'e') return false;
    advance(lexer);
    int32_t next = lexer->lookahead;
    bool is_alnum = (next >= 'a' && next <= 'z') || (next >= 'A' && next <= 'Z') ||
                    (next >= '0' && next <= '9') || next == '_';
    return !is_alnum;
}

static bool scan_interp_string_content(TSLexer *lexer, bool is_triple) {
    bool has_content = false;
    while (lexer->lookahead != 0) {
        int32_t c = lexer->lookahead;
        if (!is_triple && (c == '"' || c == '\\' || c == '\n' || c == '\r')) {
            lexer->mark_end(lexer);
            return has_content;
        }
        if (is_triple && c == '"') {
            lexer->mark_end(lexer);
            advance(lexer);
            if (lexer->lookahead == '"') {
                advance(lexer);
                if (lexer->lookahead == '"') {
                    return has_content;
                }
            }
            has_content = true;
            lexer->mark_end(lexer);
            continue;
        }
        if (c == '$') {
            lexer->mark_end(lexer);
            advance(lexer);
            if (lexer->lookahead == '$') {
                advance(lexer);
                has_content = true;
                lexer->mark_end(lexer);
                continue;
            }
            if (lexer->lookahead == '{' || is_ident_start(lexer->lookahead)) {
                return has_content;
            }
            has_content = true;
            lexer->mark_end(lexer);
            continue;
        }
        advance(lexer);
        has_content = true;
        lexer->mark_end(lexer);
    }
    return has_content;
}

static bool scan_regular_string_content(TSLexer *lexer) {
    bool has_content = false;
    while (lexer->lookahead != 0) {
        int32_t c = lexer->lookahead;
        if (c == '"' || c == '\\' || c == '\n' || c == '\r') {
            lexer->mark_end(lexer);
            return has_content;
        }
        advance(lexer);
        has_content = true;
        lexer->mark_end(lexer);
    }
    return has_content;
}

// Peeks across blank lines, whitespace, and comments starting at line column 0 to find
// the visual indentation (tab = 4) and first code character of the next code line.
static uint16_t measure_next_code_indent(TSLexer *lexer) {
    uint16_t indent_len = 0;
    for (;;) {
        indent_len = 0;
        while (lexer->lookahead == ' ' || lexer->lookahead == '\t') {
            indent_len += (lexer->lookahead == '\t') ? 4 : 1;
            advance(lexer);
        }
        if (lexer->lookahead == '\r') {
            advance(lexer);
            if (lexer->lookahead == '\n') advance(lexer);
            continue;
        }
        if (lexer->lookahead == '\n') {
            advance(lexer);
            continue;
        }
        if (lexer->lookahead == '/') {
            advance(lexer);
            if (lexer->lookahead == '/') {
                while (lexer->lookahead != 0 && lexer->lookahead != '\n') {
                    advance(lexer);
                }
                if (lexer->lookahead == '\n') {
                    advance(lexer);
                    continue;
                }
                return 0;
            }
            if (lexer->lookahead == '*') {
                advance(lexer);
                int depth = 1;
                bool crossed_nl = false;
                while (lexer->lookahead != 0 && depth > 0) {
                    if (lexer->lookahead == '\n') crossed_nl = true;
                    if (lexer->lookahead == '/') {
                        advance(lexer);
                        if (lexer->lookahead == '*') { advance(lexer); depth++; }
                    } else if (lexer->lookahead == '*') {
                        advance(lexer);
                        if (lexer->lookahead == '/') { advance(lexer); depth--; }
                    } else {
                        advance(lexer);
                    }
                }
                if (crossed_nl && (lexer->lookahead == '\n' || lexer->lookahead == '\r')) {
                    continue;
                }
                while (lexer->lookahead == ' ' || lexer->lookahead == '\t') {
                    indent_len += (lexer->lookahead == '\t') ? 4 : 1;
                    advance(lexer);
                }
                if (lexer->lookahead == '\n' || lexer->lookahead == '\r') {
                    continue;
                }
                return indent_len;
            }
            return indent_len;
        }
        break;
    }
    if (lexer->lookahead == 0) return 0;
    return indent_len;
}

bool tree_sitter_stock_external_scanner_scan(
    void *payload,
    TSLexer *lexer,
    const bool *valid_symbols
) {
    Scanner *s = (Scanner *)payload;

    // 1. Inside string literals, scan string body segments exclusively
    if (valid_symbols[REGULAR_STRING_CONTENT] &&
        !valid_symbols[INDENT] && !valid_symbols[DEDENT] && !valid_symbols[NEWLINE]) {
        if (scan_regular_string_content(lexer)) {
            lexer->result_symbol = REGULAR_STRING_CONTENT;
            return true;
        }
        return false;
    }
    if (valid_symbols[RAW_TRIPLE_STRING_CONTENT] &&
        !valid_symbols[INDENT] && !valid_symbols[DEDENT] && !valid_symbols[NEWLINE]) {
        if (scan_raw_triple_string_close(lexer)) {
            lexer->result_symbol = RAW_TRIPLE_STRING_CONTENT;
            return true;
        }
        return false;
    }
    if (valid_symbols[INTERP_STRING_CONTENT] &&
        !valid_symbols[INDENT] && !valid_symbols[DEDENT] && !valid_symbols[NEWLINE]) {
        if (scan_interp_string_content(lexer, false)) {
            lexer->result_symbol = INTERP_STRING_CONTENT;
            return true;
        }
        return false;
    }
    if (valid_symbols[INTERP_TRIPLE_STRING_CONTENT] &&
        !valid_symbols[INDENT] && !valid_symbols[DEDENT] && !valid_symbols[NEWLINE]) {
        if (scan_interp_string_content(lexer, true)) {
            lexer->result_symbol = INTERP_TRIPLE_STRING_CONTENT;
            return true;
        }
        return false;
    }

    // Error-recovery guard: when all external symbols are enabled simultaneously, decline layout synthesis
    if (valid_symbols[NEWLINE] && valid_symbols[INDENT] && valid_symbols[DEDENT] &&
        valid_symbols[RAW_TRIPLE_STRING_CONTENT] && valid_symbols[INTERP_STRING_CONTENT]) {
        return false;
    }

    bool at_col_zero = (lexer->get_column(lexer) == 0);
    lexer->mark_end(lexer);

    // Multi-dedent continuation at column 0 (after the first DEDENT consumed the preceding '\n')
    if (at_col_zero && (s->pending_newline || (valid_symbols[DEDENT] && s->len > 1))) {
        if (lexer->lookahead != '/' && lexer->lookahead != '\n' && lexer->lookahead != '\r') {
            uint16_t indent_len = measure_next_code_indent(lexer);
            uint16_t current_indent = s->indents[s->len - 1];
            if (indent_len < current_indent && valid_symbols[DEDENT] && s->len > 1) {
                s->len--;
                lexer->result_symbol = DEDENT;
                return true;
            }
            if (s->pending_newline) {
                s->pending_newline = 0;
                if (lexer->lookahead == 'e' && lookahead_is_keyword_else(lexer)) {
                    return false;
                }
                if (valid_symbols[NEWLINE] && lexer->lookahead != '.' &&
                    lexer->lookahead != ')' && lexer->lookahead != ']' && lexer->lookahead != '}') {
                    lexer->result_symbol = NEWLINE;
                    return true;
                }
            }
            return false;
        }
    }

    // Skip horizontal spaces/tabs on the current line
    while (lexer->lookahead == ' ' || lexer->lookahead == '\t') {
        skip(lexer);
    }

    // Re-mark after skipped horizontal whitespace so BLOCK_COMMENT doesn't include leading spaces
    lexer->mark_end(lexer);

    // Check for nested block comment `/* ... */` on current line
    if (lexer->lookahead == '/' && valid_symbols[BLOCK_COMMENT]) {
        advance(lexer);
        if (lexer->lookahead == '*') {
            return scan_nested_block_comment(lexer);
        }
        return false;
    }

    // Check EOF dedents
    if (lexer->lookahead == 0) {
        if (valid_symbols[DEDENT] && s->len > 1) {
            s->len--;
            s->pending_newline = 0;
            lexer->result_symbol = DEDENT;
            return true;
        }
        s->pending_newline = 0;
        return false;
    }

    if (lexer->lookahead != '\n' && lexer->lookahead != '\r') {
        return false;
    }

    // Consume the newline and mark token end immediately after it (strictly >0 bytes consumed,
    // and any comments on subsequent lines remain untouched for `extras` highlighting).
    if (lexer->lookahead == '\r') {
        advance(lexer);
        if (lexer->lookahead == '\n') advance(lexer);
    } else {
        advance(lexer);
    }
    lexer->mark_end(lexer);

    uint16_t indent_len = measure_next_code_indent(lexer);
    uint16_t current_indent = s->indents[s->len - 1];

    // Leading `.` or closing delimiter on a new line
    if (lexer->lookahead == '.' || lexer->lookahead == ')' ||
        lexer->lookahead == ']' || lexer->lookahead == '}') {
        if (indent_len < current_indent && valid_symbols[DEDENT] && s->len > 1) {
            s->len--;
            s->pending_newline = 0;
            lexer->result_symbol = DEDENT;
            return true;
        }
        return false;
    }

    if (indent_len > current_indent && valid_symbols[INDENT] && lexer->lookahead != 0) {
        if (s->len < MAX_INDENT_DEPTH) {
            s->indents[s->len++] = indent_len;
        }
        s->pending_newline = 0;
        lexer->result_symbol = INDENT;
        return true;
    }

    if (indent_len < current_indent && valid_symbols[DEDENT] && s->len > 1) {
        s->len--;
        s->pending_newline = 1;
        lexer->result_symbol = DEDENT;
        return true;
    }

    if (indent_len == current_indent && lexer->lookahead == 'e' && lookahead_is_keyword_else(lexer)) {
        s->pending_newline = 0;
        return false;
    }

    if (valid_symbols[NEWLINE]) {
        s->pending_newline = 0;
        lexer->result_symbol = NEWLINE;
        return true;
    }

    return false;
}
