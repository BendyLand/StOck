; ============================================================================
; Helix Syntax Highlighting Queries for StOck (.st)
; Ordered from general -> specific (in Helix, later matches take precedence).
; ============================================================================

; Fallback identifier
(identifier) @variable
(wildcard) @variable.builtin

; Package & import paths
(package_clause
  name: (dotted_identifier
    (identifier) @namespace))

(import_spec
  path: (identifier) @namespace)
(import_spec
  path: (dotted_identifier
    (identifier) @namespace))
(import_spec
  alias: (identifier) @namespace)
(import_selector
  name: (identifier) @variable)
(import_selector
  alias: (identifier) @variable)
(import_wildcard) @punctuation.special

; Member / field access (`obj.field`)
(member_expression
  member: (identifier) @variable.other.member)

; Named call arguments (`copy(x = 1.0)`)
(named_argument
  name: (identifier) @variable.parameter)

; Parameters
(parameter
  name: (identifier) @variable.parameter)
(class_parameter
  name: (identifier) @variable.parameter)
(lambda_parameter
  name: (identifier) @variable.parameter)
(lambda_expression
  parameters: (identifier) @variable.parameter)

; Type references & type parameters
(type_parameter
  name: (identifier) @type.parameter)
(named_type
  name: (dotted_identifier
    (identifier) @type))
(typed_pattern
  type: (named_type
    name: (dotted_identifier
      (identifier) @type)))

; Uppercase PascalCase identifiers (types / constructors / modules)
((identifier) @type
  (#match? @type "^[A-Z][A-Za-z0-9_]*$"))

; SCREAMING_SNAKE_CASE constants (`PI`, `MAX_DEPTH`)
((identifier) @constant
  (#match? @constant "^[A-Z][A-Z0-9_]+$"))

; Function & method calls
(call_expression
  function: (identifier) @function)

(call_expression
  function: (member_expression
    member: (identifier) @function.method))

; Constructor / variant calls (`Vec2(3.0, 4.0)`, `Some(x)`, `Expr.Add(a, b)`)
(call_expression
  function: (identifier) @constructor
  (#match? @constructor "^[A-Z]"))

(call_expression
  function: (member_expression
    member: (identifier) @constructor)
  (#match? @constructor "^[A-Z]"))

(variant_pattern
  type: (dotted_identifier
    (identifier) @constructor))

; Built-in Prelude functions
((identifier) @function.builtin
  (#any-of? @function.builtin
    "println" "print" "printf" "eprintln" "eprint" "readLine" "assert"
    "assertEq" "assertNe" "assertTrue" "assertFalse" "assertApprox"
    "assertSome" "assertNone" "assertOk" "assertErr" "fail"))

; Built-in Standard Library modules
((identifier) @namespace
  (#any-of? @namespace
    "Fs" "Path" "Math" "ULong" "Sys" "Process" "Time" "StdIn" "StdOut" "StdErr" "Console"
    "Assert" "Iterator" "Ordering" "Crypto" "Base64" "Url" "Json" "Csv" "Toml" "Cli" "Args" "Net" "Http"
    "Task" "Future" "Channel" "Mutex" "AtomicInt" "Poll" "Signal" "Ffi"))

; Built-in types
((identifier) @type.builtin
  (#any-of? @type.builtin
    "Int" "Long" "Short" "Byte" "UInt" "ULong" "Double" "Float" "Boolean" "Char" "String" "Unit" "Any"
    "List" "Array" "ArrayBuffer" "Deque" "PriorityQueue" "Seq" "Iterator" "View" "Ordering" "Comparable" "Numeric"
    "Map" "MutableMap" "Set" "MutableSet"
    "Option" "Result" "Bytes" "StringBuilder" "Regex" "RegexMatch"
    "File" "FileStat" "DirEntry" "SeekFrom" "IoError" "NetError"
    "DateTime" "Duration" "ParsedUrl" "Json" "CliSpec" "ParsedArgs"
    "TcpStream" "TcpListener" "UdpSocket" "HttpResponse"
    "Future" "Task" "Channel" "Mutex" "AtomicInt"
    "DynLib" "FfiFn" "CPtr"
    "ProcessResult" "ChildProcess"))

((identifier) @keyword.storage.type
  (#eq? @keyword.storage.type "extension"))

; Built-in ADT constructors
((identifier) @constructor
  (#any-of? @constructor "Some" "None" "Ok" "Err"))

; `this` receiver
((identifier) @variable.builtin
  (#eq? @variable.builtin "this"))

; Declarations
(class_definition
  name: (identifier) @type)
(trait_definition
  name: (identifier) @type)
(object_definition
  name: (identifier) @namespace)
(enum_definition
  name: (identifier) @type)
(enum_case
  name: (identifier) @type.enum.variant)
(type_alias_definition
  name: (identifier) @type.definition)
(function_definition
  name: (identifier) @function)
(function_definition
  "this" @constructor)

; Annotations (`@main`, `@test("...")`)
"@" @attribute
(annotation
  name: (identifier) @attribute)

; Keywords
[
  "package"
  "import"
  "using"
  "as"
] @keyword.control.import

"def" @keyword.function

[
  "class"
  "trait"
  "object"
  "enum"
  "type"
  "val"
  "var"
  "let"
] @keyword.storage.type

[
  "private"
  "override"
  "extends"
  "with"
] @keyword.storage.modifier

[
  "if"
  "then"
  "else"
  "match"
  "case"
] @keyword.control.conditional

[
  "for"
  "while"
  "do"
  "yield"
] @keyword.control.repeat

[
  "return"
  "defer"
  (break_expression)
  (continue_expression)
] @keyword.control.return

"comptime" @keyword.directive
"new" @keyword.operator

(range_expression
  operator: [
    "until"
    "to"
  ] @keyword.operator)
(range_expression
  "by" @keyword.operator)

; Operators & Punctuation
[
  "=>"
  "<-"
  "::"
  "<:"
  "="
  "+="
  "-="
  "*="
  "/="
  "%="
  "&="
  "|="
  "^="
  "<<="
  ">>="
  ">>>="
  "||"
  "&&"
  "|"
  "^"
  "&"
  "=="
  "!="
  "<"
  "<="
  ">"
  ">="
  "<<"
  ">>"
  ">>>"
  "+"
  "-"
  "*"
  "/"
  "%"
  "!"
  "~"
] @operator

[
  "("
  ")"
  "["
  "]"
  "{"
  "}"
] @punctuation.bracket

[
  "."
  ","
  ":"
  ";"
] @punctuation.delimiter

; String interpolation delimiters (`${...}` and `$ident`)
(interpolation
  "${" @punctuation.special
  "}" @punctuation.special)
(interpolation
  "$" @punctuation.special
  variable: (identifier) @variable)

; Literals
(integer_literal) @constant.numeric.integer
(float_literal) @constant.numeric.float
(boolean_literal) @constant.builtin.boolean
(nil_literal) @constant.builtin
(null_literal) @constant.builtin
(char_literal) @constant.character

(string_literal) @string
(raw_string_literal) @string
(interpolated_string
  "s\"" @string
  "\"" @string)
(interpolated_triple_string
  "s\"\"\"" @string
  "\"\"\"" @string)
(string_content) @string
(escape_sequence) @constant.character.escape

; Shebang & Comments
(shebang) @keyword.directive
(line_comment) @comment.line
(block_comment) @comment.block
