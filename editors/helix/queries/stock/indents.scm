; ============================================================================
; Helix Auto-Indentation Queries for StOck (.st)
; ============================================================================

[
  (class_definition)
  (trait_definition)
  (object_definition)
  (enum_definition)
  (function_definition)
  (val_definition)
  (var_definition)
  (if_expression)
  (while_expression)
  (for_expression)
  (match_expression)
  (match_case)
  (lambda_expression)
  (comptime_expression)
  (defer_statement)
  (brace_block)
  (member_brace_block)
  (enum_brace_block)
  (parameters)
  (class_parameters)
  (argument_list)
  (tuple_expression)
] @indent

[
  ")"
  "]"
  "}"
] @outdent
