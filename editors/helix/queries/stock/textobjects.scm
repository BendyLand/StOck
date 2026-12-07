; ============================================================================
; Helix Structural Textobject Queries for StOck (.st)
; (`maf`/`mif` functions, `mac`/`mic` classes/ADTs, `maa`/`mia` arguments)
; ============================================================================

(function_definition
  body: (_) @function.inside) @function.around

(lambda_expression
  body: (_) @function.inside) @function.around

(class_definition
  body: (_) @class.inside) @class.around

(trait_definition
  body: (_) @class.inside) @class.around

(object_definition
  body: (_) @class.inside) @class.around

(enum_definition
  body: (_) @class.inside) @class.around

(parameter) @parameter.inside
(class_parameter) @parameter.inside
(lambda_parameter) @parameter.inside

(parameters
  ((parameter) @parameter.inside . ","? @parameter.around) @parameter.around)

(class_parameters
  ((class_parameter) @parameter.inside . ","? @parameter.around) @parameter.around)

(argument_list
  ((_) @parameter.inside . ","? @parameter.around) @parameter.around)

(line_comment) @comment.inside
(line_comment)+ @comment.around
(block_comment) @comment.inside
(block_comment) @comment.around
