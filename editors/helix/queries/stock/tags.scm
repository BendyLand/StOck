; ============================================================================
; Helix Symbol Tag Queries for StOck (.st)
; ============================================================================

(class_definition
  name: (identifier) @name) @definition.class

(trait_definition
  name: (identifier) @name) @definition.interface

(object_definition
  name: (identifier) @name) @definition.module

(enum_definition
  name: (identifier) @name) @definition.type

(type_alias_definition
  name: (identifier) @name) @definition.type

(function_definition
  name: (identifier) @name) @definition.function

(call_expression
  function: (identifier) @name) @reference.call

(call_expression
  function: (member_expression
    member: (identifier) @name)) @reference.call
