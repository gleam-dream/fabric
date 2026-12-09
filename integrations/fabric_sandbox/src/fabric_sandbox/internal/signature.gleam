//// The reads Lua may call, as compact Lua signatures for the `lua` tool's
//// description: each read's name, its input and output as Lua values, and
//// its description.

import fabric/tool.{type CodeRead}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import json/blueprint/codec.{type Schema}

/// The part of the description that names the reads, or nothing when Lua
/// may call none.
pub fn describe(reads: List(CodeRead)) -> String {
  case reads {
    [] -> ""
    _ ->
      " Lua may call these reads of the run; each call passes its policy, and a failure raises a Lua error (catch it with pcall): "
      <> string.join(list.map(reads, line), "; ")
      <> ". tools.all{{name, args}, ...} calls several at once and returns their results in order, raising at the first failure. "
      <> "Arguments and results are JSON as Lua tables; JSON null is tools.null."
  }
}

/// `tools.name{input} -> output: description`.
pub fn line(read: CodeRead) -> String {
  "tools."
  <> read.name
  <> argument(read.input)
  <> " -> "
  <> value(read.output)
  <> ": "
  <> read.description
}

/// The argument of a call: an object is written as the table literal Lua
/// passes (`tools.f{a = string}`).
fn argument(schema: Schema) -> String {
  case codec.view(schema) {
    codec.ObjectSchema(_) -> value(schema)
    _ -> "(" <> value(schema) <> ")"
  }
}

/// A schema as the Lua value it reads as, compactly.
pub fn value(schema: Schema) -> String {
  case codec.view(schema) {
    codec.StringSchema -> "string"
    codec.StringEnumSchema(labels) ->
      string.join(list.map(labels, fn(label) { "\"" <> label <> "\"" }), "|")
    codec.IntSchema | codec.IntegerRangeSchema(..) -> "integer"
    codec.NumberSchema | codec.NumberRangeSchema(..) -> "number"
    codec.BoolSchema -> "boolean"
    codec.PairSchema(left, right) ->
      "{" <> value(left) <> ", " <> value(right) <> "}"
    codec.ListSchema(items) -> "{" <> value(items) <> "...}"
    codec.NullableSchema(inner) -> value(inner) <> "|null"
    codec.ObjectSchema(properties) ->
      "{"
      <> string.join(
        list.map(properties, fn(property) {
          property.name
          <> case property.required {
            True -> " = "
            False -> "? = "
          }
          <> value(property.schema)
        }),
        ", ",
      )
      <> "}"
    codec.UnionSchema(variants) ->
      string.join(
        list.map(variants, fn(variant) {
          "{tag = \""
          <> variant.tag
          <> "\""
          <> case variant.payload {
            Some(payload) -> ", value = " <> value(payload)
            None -> ""
          }
          <> "}"
        }),
        "|",
      )
    codec.AnySchema | codec.OtherSchema(_) -> "any"
  }
}
