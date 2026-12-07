/// <reference types="tree-sitter-cli/dsl" />
// @ts-check

const PREC = {
  LAMBDA: 1,
  ASSIGN: 2,
  MATCH: 3,
  OR: 4,
  AND: 5,
  BIT_OR: 6,
  BIT_XOR: 7,
  BIT_AND: 8,
  EQUALITY: 9,
  COMPARE: 10,
  RANGE: 11,
  CONS: 12,
  SHIFT: 13,
  ADD: 14,
  MULT: 15,
  UNARY: 16,
  POSTFIX: 17,
  MEMBER: 18,
};

function commaSep(rule) {
  return optional(commaSep1(rule));
}

function commaSep1(rule) {
  return seq(rule, repeat(seq(",", rule)), optional(","));
}

module.exports = grammar({
  name: "stock",

  extras: ($) => [/[ \t\r\n]/, $.line_comment, $.block_comment],

  externals: ($) => [
    $._newline,
    $._indent,
    $._dedent,
    $._block_comment,
    $._regular_string_content,
    $._raw_triple_content,
    $._interp_string_content,
    $._interp_triple_content,
  ],

  word: ($) => $._word_ident,

  conflicts: ($) => [
    [$._primary_expression, $.lambda_parameter],
    [$.tuple_expression, $.lambda_parameters],
  ],

  rules: {
    source_file: ($) =>
      seq(
        optional($.shebang),
        repeat($._newline),
        optional(seq($.package_clause, repeat1(choice($._newline, ";")))),
        optional(
          seq(
            $._top_item,
            repeat(seq(repeat1(choice($._newline, ";")), $._top_item)),
            repeat(choice($._newline, ";")),
          ),
        ),
      ),

    shebang: (_) => token(seq("#!", /[^\n\r]*/)),

    line_comment: (_) => token(seq("//", /[^\n\r]*/)),

    block_comment: ($) => $._block_comment,

    _top_item: ($) =>
      choice(
        $.import_declaration,
        $.class_definition,
        $.trait_definition,
        $.object_definition,
        $.enum_definition,
        $._statement,
      ),

    // ========================================================================
    // Packages, Imports, Annotations & Modifiers
    // ========================================================================

    package_clause: ($) => seq("package", field("name", $.dotted_identifier)),

    dotted_identifier: ($) =>
      prec.right(2, seq($.identifier, repeat(seq(".", $.identifier)))),

    import_declaration: ($) =>
      seq(
        optional("using"),
        "import",
        choice(
          seq(
            "(",
            repeat($._newline),
            repeat(
              seq(
                optional("using"),
                $.import_spec,
                optional(","),
                repeat($._newline),
              ),
            ),
            ")",
          ),
          commaSep1($.import_spec),
        ),
      ),

    import_spec: ($) =>
      prec.right(
        choice(
          field("path", $.string_literal),
          seq(
            field("alias", $.identifier),
            field("path", $.string_literal),
          ),
          seq(
            field("path", $.identifier),
            repeat(seq(".", $.identifier)),
            optional(
              choice(
                seq(".", choice($.import_wildcard, $.import_selectors)),
                seq("as", field("alias", $.identifier)),
              ),
            ),
          ),
          seq(
            field("alias", $.identifier),
            field("path", $.dotted_identifier),
          ),
        ),
      ),

    import_wildcard: (_) => choice("*", "_"),

    import_selectors: ($) =>
      seq(
        "{",
        repeat($._newline),
        commaSep(seq($.import_selector, repeat($._newline))),
        "}",
      ),

    import_selector: ($) =>
      choice(
        $.import_wildcard,
        seq(
          field("name", $.identifier),
          optional(
            seq(
              choice("as", "=>"),
              field("alias", choice($.identifier, $.import_wildcard)),
            ),
          ),
        ),
      ),

    annotation: ($) =>
      seq(
        "@",
        field("name", $.identifier),
        optional(seq("(", commaSep($._expression), ")")),
        repeat($._newline),
      ),

    modifiers: (_) => repeat1(choice("private", "override")),

    // ========================================================================
    // Declarations (Class, Trait, Object, Enum, Type Alias, Def, Val/Var)
    // ========================================================================

    type_parameters: ($) => seq("[", commaSep1($.type_parameter), "]"),

    type_parameter: ($) =>
      seq(
        optional(choice("+", "-")),
        field("name", $.identifier),
        optional(seq(choice(":", "<:"), field("bound", $._type))),
      ),

    extends_clause: ($) =>
      seq(
        "extends",
        $.parent_type,
        repeat(seq(choice("with", ","), $.parent_type)),
      ),

    parent_type: ($) =>
      seq(
        $.named_type,
        optional(seq("(", commaSep($._expression), ")")),
      ),

    class_parameters: ($) => seq("(", commaSep($.class_parameter), ")"),

    class_parameter: ($) =>
      seq(
        optional(choice("val", "var")),
        field("name", $.identifier),
        optional(seq(":", field("type", $._type))),
        optional(seq("=", field("default", $._expression))),
      ),

    parameters: ($) => seq("(", commaSep($.parameter), ")"),

    parameter: ($) =>
      seq(
        field("name", $.identifier),
        optional(seq(":", field("type", $._type))),
        optional(seq("=", field("default", $._expression))),
      ),

    class_definition: ($) =>
      seq(
        repeat($.annotation),
        optional($.modifiers),
        optional("case"),
        "class",
        field("name", $.identifier),
        optional($.type_parameters),
        optional($.class_parameters),
        optional($.extends_clause),
        optional(field("body", choice(seq(":", $.member_block), $.member_brace_block))),
      ),

    trait_definition: ($) =>
      seq(
        repeat($.annotation),
        optional($.modifiers),
        "trait",
        field("name", $.identifier),
        optional($.type_parameters),
        optional($.extends_clause),
        optional(field("body", choice(seq(":", $.member_block), $.member_brace_block))),
      ),

    object_definition: ($) =>
      seq(
        repeat($.annotation),
        optional($.modifiers),
        optional("case"),
        "object",
        field("name", $.identifier),
        optional($.extends_clause),
        optional(field("body", choice(seq(":", $.member_block), $.member_brace_block))),
      ),

    enum_definition: ($) =>
      seq(
        repeat($.annotation),
        optional($.modifiers),
        "enum",
        field("name", $.identifier),
        optional($.type_parameters),
        optional($.extends_clause),
        optional(field("body", choice(seq(":", $.enum_block), $.enum_brace_block))),
      ),

    enum_block: ($) =>
      seq(
        $._indent,
        repeat($._newline),
        optional(
          seq(
            choice($.enum_case_declaration, $._member_item),
            repeat(seq(repeat1(choice($._newline, ";")), choice($.enum_case_declaration, $._member_item))),
            repeat(choice($._newline, ";")),
          ),
        ),
        $._dedent,
      ),

    enum_brace_block: ($) =>
      seq(
        "{",
        repeat($._newline),
        optional(
          seq(
            choice($.enum_case_declaration, $._member_item),
            repeat(seq(repeat1(choice($._newline, ";")), choice($.enum_case_declaration, $._member_item))),
            repeat(choice($._newline, ";")),
          ),
        ),
        "}",
      ),

    enum_case_declaration: ($) => seq("case", commaSep1($.enum_case)),

    enum_case: ($) =>
      seq(
        field("name", $.identifier),
        optional($.type_parameters),
        optional($.class_parameters),
        optional(seq("extends", $.parent_type)),
      ),

    member_block: ($) =>
      seq(
        $._indent,
        repeat($._newline),
        optional(
          seq(
            $._member_item,
            repeat(seq(repeat1(choice($._newline, ";")), $._member_item)),
            repeat(choice($._newline, ";")),
          ),
        ),
        $._dedent,
      ),

    member_brace_block: ($) =>
      seq(
        "{",
        repeat($._newline),
        optional(
          seq(
            $._member_item,
            repeat(seq(repeat1(choice($._newline, ";")), $._member_item)),
            repeat(choice($._newline, ";")),
          ),
        ),
        "}",
      ),

    _member_item: ($) =>
      choice(
        $.function_definition,
        $.val_definition,
        $.var_definition,
        $.type_alias_definition,
      ),

    type_alias_definition: ($) =>
      seq(
        repeat($.annotation),
        optional($.modifiers),
        "type",
        field("name", $.identifier),
        optional($.type_parameters),
        "=",
        field("target", $._type),
      ),

    function_definition: ($) =>
      prec.right(
        seq(
          repeat($.annotation),
          optional($.modifiers),
          "def",
          field("name", choice($.identifier, "this")),
          optional($.type_parameters),
          repeat($.parameters),
          optional(seq(":", field("return_type", $._type))),
          optional(seq("=", field("body", $._suite_or_expr))),
        ),
      ),

    _binding_pattern: ($) =>
      choice(
        $.wildcard,
        $.identifier,
        $.tuple_pattern,
        $.variant_pattern,
        $.cons_pattern,
      ),

    val_definition: ($) =>
      prec.right(
        seq(
          repeat($.annotation),
          optional($.modifiers),
          "val",
          field("pattern", $._binding_pattern),
          optional(seq(":", field("type", $._type))),
          optional(seq("=", field("value", $._suite_or_expr))),
        ),
      ),

    var_definition: ($) =>
      prec.right(
        seq(
          repeat($.annotation),
          optional($.modifiers),
          choice("var", "let"),
          field("pattern", $._binding_pattern),
          optional(seq(":", field("type", $._type))),
          optional(seq("=", field("value", $._suite_or_expr))),
        ),
      ),

    // ========================================================================
    // Types
    // ========================================================================

    _type: ($) => choice($.function_type, $.tuple_type, $.named_type),

    named_type: ($) =>
      prec.right(
        seq(
          field("name", choice($.dotted_identifier, $.nil_literal)),
          optional($.type_arguments),
        ),
      ),

    type_arguments: ($) => seq("[", commaSep1($._type), "]"),

    tuple_type: ($) =>
      choice(
        seq("(", ")"),
        seq("(", $._type, ")"),
        seq("(", $._type, ",", commaSep1($._type), ")"),
      ),

    function_type: ($) =>
      prec.right(
        seq(
          field("params", choice($.named_type, $.tuple_type)),
          "=>",
          field("return_type", $._type),
        ),
      ),

    // ========================================================================
    // Patterns
    // ========================================================================

    _pattern: ($) =>
      choice(
        $.or_pattern,
        $.cons_pattern,
        $.typed_pattern,
        $._primary_pattern,
      ),

    or_pattern: ($) =>
      prec.left(1, seq($._pattern, "|", $._pattern)),

    cons_pattern: ($) =>
      prec.right(2, seq($._primary_pattern, "::", $._pattern)),

    typed_pattern: ($) =>
      prec(
        3,
        seq(
          field("name", choice($.identifier, $.wildcard)),
          ":",
          field("type", choice($.named_type, $.tuple_type)),
        ),
      ),

    _primary_pattern: ($) =>
      choice(
        $.wildcard,
        $.variant_pattern,
        $.tuple_pattern,
        $.identifier,
        $._literal,
        $.negative_literal_pattern,
      ),

    negative_literal_pattern: ($) =>
      prec(1, seq("-", choice($.integer_literal, $.float_literal))),

    wildcard: (_) => "_",

    variant_pattern: ($) =>
      prec(
        2,
        choice(
          seq(
            field("type", $.dotted_identifier),
            "(",
            commaSep($._pattern),
            ")",
          ),
          seq($.identifier, repeat1(seq(".", $.identifier))),
        ),
      ),

    tuple_pattern: ($) =>
      choice(
        seq("(", ")"),
        seq("(", $._pattern, ")"),
        seq("(", $._pattern, ",", commaSep1($._pattern), ")"),
      ),

    // ========================================================================
    // Blocks, Statements & Expressions
    // ========================================================================

    _suite_or_expr: ($) => choice($.indented_block, $._expression),

    indented_block: ($) =>
      seq(
        $._indent,
        repeat($._newline),
        $._statement,
        repeat(seq(repeat1(choice($._newline, ";")), $._statement)),
        repeat(choice($._newline, ";")),
        $._dedent,
      ),

    brace_block: ($) =>
      seq(
        "{",
        repeat($._newline),
        optional(
          seq(
            $._statement,
            repeat(seq(repeat1(choice($._newline, ";")), $._statement)),
            repeat(choice($._newline, ";")),
          ),
        ),
        "}",
      ),

    _statement: ($) =>
      choice(
        $.val_definition,
        $.var_definition,
        $.function_definition,
        $.type_alias_definition,
        $.defer_statement,
        $._expression,
      ),

    defer_statement: ($) =>
      seq("defer", optional(":"), field("body", $._suite_or_expr)),

    _expression: ($) =>
      choice(
        $.lambda_expression,
        $.comptime_expression,
        $.if_expression,
        $.while_expression,
        $.for_expression,
        $.return_expression,
        $.break_expression,
        $.continue_expression,
        $.assignment_expression,
        $.match_expression,
        $._infix_expression,
      ),

    _infix_expression: ($) =>
      choice(
        $.binary_expression,
        $.range_expression,
        $.unary_expression,
        $.call_expression,
        $.member_expression,
        $.type_application,
        $.new_expression,
        $._primary_expression,
      ),

    lambda_expression: ($) =>
      prec.right(
        PREC.LAMBDA,
        seq(
          field("parameters", choice($.identifier, $.wildcard, $.lambda_parameters)),
          "=>",
          field("body", $._suite_or_expr),
        ),
      ),

    lambda_parameters: ($) => seq("(", commaSep($.lambda_parameter), ")"),

    lambda_parameter: ($) =>
      seq(
        field("name", choice($.identifier, $.wildcard)),
        optional(seq(":", field("type", $._type))),
      ),

    comptime_expression: ($) =>
      prec.right(
        PREC.LAMBDA,
        seq("comptime", optional(":"), field("body", $._suite_or_expr)),
      ),

    if_expression: ($) =>
      prec.right(
        PREC.LAMBDA,
        seq(
          "if",
          choice(
            seq(
              field("condition", $._expression),
              "then",
              field("consequence", $._suite_or_expr),
            ),
            seq(
              "(",
              field("condition", $._expression),
              ")",
              optional("then"),
              field("consequence", $._suite_or_expr),
            ),
          ),
          optional(
            seq(
              "else",
              field("alternative", $._suite_or_expr),
            ),
          ),
        ),
      ),

    while_expression: ($) =>
      prec.right(
        PREC.LAMBDA,
        seq(
          "while",
          field("condition", $._expression),
          "do",
          field("body", $._suite_or_expr),
        ),
      ),

    for_expression: ($) =>
      prec.right(
        PREC.LAMBDA,
        seq(
          "for",
          choice(
            seq(
              $._indent,
              repeat($._newline),
              repeat1(seq($.for_clause, repeat(choice($._newline, ";")))),
              $._dedent,
            ),
            seq(
              "{",
              repeat($._newline),
              repeat1(seq($.for_clause, repeat(choice($._newline, ";")))),
              "}",
            ),
            seq(
              "(",
              repeat($._newline),
              repeat1(seq($.for_clause, repeat(choice($._newline, ";")))),
              ")",
            ),
            seq($.for_clause, repeat(seq(";", $.for_clause))),
          ),
          optional($._newline),
          optional(choice("yield", "do")),
          field("body", $._suite_or_expr),
        ),
      ),

    for_clause: ($) =>
      choice(
        prec.right(
          1,
          seq(
            optional("val"),
            field("pattern", $._pattern),
            choice("<-", "="),
            field("value", $._expression),
            repeat(seq("if", field("guard", $._infix_expression))),
          ),
        ),
        seq("if", field("guard", $._infix_expression)),
      ),

    return_expression: ($) =>
      prec.right(PREC.LAMBDA, seq("return", optional($._expression))),

    break_expression: (_) => "break",

    continue_expression: (_) => "continue",

    assignment_expression: ($) =>
      prec.right(
        PREC.ASSIGN,
        seq(
          field("left", $._expression),
          field(
            "operator",
            choice(
              "=",
              "+=",
              "-=",
              "*=",
              "/=",
              "%=",
              "&=",
              "|=",
              "^=",
              "<<=",
              ">>=",
              ">>>=",
            ),
          ),
          field("right", $._suite_or_expr),
        ),
      ),

    match_expression: ($) =>
      prec.right(
        PREC.MATCH,
        seq(
          field("value", $._expression),
          "match",
          choice(
            seq(
              $._indent,
              repeat($._newline),
              repeat1(seq($.match_case, repeat($._newline))),
              $._dedent,
            ),
            seq(
              "{",
              repeat($._newline),
              repeat1(seq($.match_case, repeat($._newline))),
              "}",
            ),
          ),
        ),
      ),

    match_case: ($) =>
      seq(
        "case",
        field("pattern", $._pattern),
        optional(seq("if", field("guard", $._infix_expression))),
        "=>",
        field("body", $._suite_or_expr),
      ),

    range_expression: ($) =>
      prec.left(
        PREC.RANGE,
        seq(
          field("start", $._infix_expression),
          field("operator", choice("until", "to")),
          field("end", $._infix_expression),
          optional(seq("by", field("step", $._infix_expression))),
        ),
      ),

    binary_expression: ($) =>
      choice(
        prec.left(PREC.OR, seq($._infix_expression, "||", $._infix_expression)),
        prec.left(PREC.AND, seq($._infix_expression, "&&", $._infix_expression)),
        prec.left(PREC.BIT_OR, seq($._infix_expression, "|", $._infix_expression)),
        prec.left(PREC.BIT_XOR, seq($._infix_expression, "^", $._infix_expression)),
        prec.left(PREC.BIT_AND, seq($._infix_expression, "&", $._infix_expression)),
        prec.left(
          PREC.EQUALITY,
          seq($._infix_expression, choice("==", "!="), $._infix_expression),
        ),
        prec.left(
          PREC.COMPARE,
          seq($._infix_expression, choice("<", "<=", ">", ">="), $._infix_expression),
        ),
        prec.right(PREC.CONS, seq($._infix_expression, "::", $._infix_expression)),
        prec.left(
          PREC.SHIFT,
          seq($._infix_expression, choice("<<", ">>", ">>>"), $._infix_expression),
        ),
        prec.left(
          PREC.ADD,
          seq($._infix_expression, choice("+", "-"), $._infix_expression),
        ),
        prec.left(
          PREC.MULT,
          seq($._infix_expression, choice("*", "/", "%"), $._infix_expression),
        ),
      ),

    unary_expression: ($) =>
      prec(
        PREC.UNARY,
        seq(field("operator", choice("-", "!", "~")), $._infix_expression),
      ),

    new_expression: ($) =>
      prec.right(
        PREC.POSTFIX,
        seq(
          "new",
          field("type", $.named_type),
          optional($.argument_list),
        ),
      ),

    call_expression: ($) =>
      prec.left(
        PREC.POSTFIX,
        seq(
          field("function", $._infix_expression),
          optional($.type_arguments),
          choice(
            field("arguments", $.argument_list),
            seq(":", field("block_argument", choice($.indented_block, $.lambda_expression))),
          ),
        ),
      ),

    argument_list: ($) => seq("(", commaSep($._argument), ")"),

    _argument: ($) => choice($.named_argument, $._expression),

    named_argument: ($) =>
      prec(
        PREC.ASSIGN + 1,
        seq(field("name", $.identifier), "=", field("value", $._expression)),
      ),

    type_application: ($) =>
      prec.left(PREC.POSTFIX, seq($._infix_expression, $.type_arguments)),

    member_expression: ($) =>
      prec.left(
        PREC.MEMBER,
        seq(
          field("object", $._infix_expression),
          ".",
          field("member", choice($.identifier, "match")),
        ),
      ),

    _primary_expression: ($) =>
      choice(
        $.wildcard,
        $.identifier,
        $._literal,
        $.tuple_expression,
        $.parenthesized_expression,
        $.brace_block,
      ),

    parenthesized_expression: ($) => seq("(", $._expression, ")"),

    tuple_expression: ($) =>
      choice(
        seq("(", ")"),
        seq("(", $._expression, ",", commaSep1($._expression), ")"),
      ),

    // ========================================================================
    // Identifiers & Literals
    // ========================================================================

    identifier: ($) => choice($._word_ident, $.backtick_identifier),

    _word_ident: (_) => /[A-Za-z_][A-Za-z0-9_]*/,

    backtick_identifier: (_) => token(seq("`", /[^`\n\r]+/, "`")),

    _literal: ($) =>
      choice(
        $.integer_literal,
        $.float_literal,
        $.boolean_literal,
        $.nil_literal,
        $.null_literal,
        $.char_literal,
        $.interpolated_triple_string,
        $.interpolated_string,
        $.raw_string_literal,
        $.string_literal,
      ),

    integer_literal: (_) =>
      token(
        seq(
          choice(
            /0[xX][0-9a-fA-F][0-9a-fA-F_]*/,
            /0[bB][01][01_]*/,
            /[0-9][0-9_]*/,
          ),
          optional(/[lL]/),
        ),
      ),

    float_literal: (_) =>
      token(
        choice(
          /[0-9][0-9_]*\.[0-9][0-9_]*([eE][+-]?[0-9][0-9_]*)?/,
          /[0-9][0-9_]*[eE][+-]?[0-9][0-9_]*/,
        ),
      ),

    boolean_literal: (_) => choice("true", "false"),

    nil_literal: (_) => "Nil",

    null_literal: (_) => "null",

    char_literal: (_) =>
      token(
        seq(
          "'",
          choice(
            /\\u[0-9a-fA-F]{4}/,
            /\\['"\\ntr0]/,
            /[^'\\\n\r]/,
          ),
          "'",
        ),
      ),

    escape_sequence: (_) =>
      token.immediate(choice(/\\u[0-9a-fA-F]{4}/, /\\./)),

    string_literal: ($) =>
      seq(
        '"',
        repeat(
          choice(
            alias($._regular_string_content, $.string_content),
            $.escape_sequence,
          ),
        ),
        token.immediate('"'),
      ),

    raw_string_literal: ($) =>
      seq('"""', alias($._raw_triple_content, $.string_content)),

    interpolated_string: ($) =>
      seq(
        's"',
        repeat(
          choice(
            alias($._interp_string_content, $.string_content),
            $.escape_sequence,
            $.interpolation,
          ),
        ),
        token.immediate('"'),
      ),

    interpolated_triple_string: ($) =>
      seq(
        's"""',
        repeat(
          choice(
            alias($._interp_triple_content, $.string_content),
            $.interpolation,
          ),
        ),
        '"""',
      ),

    interpolation: ($) =>
      choice(
        seq(
          "${",
          repeat($._newline),
          optional(
            seq(
              $._statement,
              repeat(seq(repeat1(choice($._newline, ";")), $._statement)),
              repeat(choice($._newline, ";")),
            ),
          ),
          "}",
        ),
        seq("$", field("variable", $.identifier)),
      ),
  },
});
