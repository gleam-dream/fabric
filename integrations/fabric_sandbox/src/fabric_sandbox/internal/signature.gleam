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
      <> "Arguments and results are JSON as Lua tables; JSON null is tools.null. "
      <> "Time spent waiting on these calls does not count toward the call's time limit."
  }
}

/// `tools.name{input} -> output: description`; `tools["a-name"]{input}`
/// for a name that is not a Lua name.
pub fn line(read: CodeRead) -> String {
  "tools"
  <> case is_name(read.name) {
    True -> "." <> read.name
    False -> "[" <> quoted(read.name) <> "]"
  }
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
    codec.StringEnumSchema(labels) -> string.join(list.map(labels, quoted), "|")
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
          case is_name(property.name) {
            True -> property.name
            False -> "[" <> quoted(property.name) <> "]"
          }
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
          "{tag = "
          <> quoted(variant.tag)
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

/// Whether `text` is a Lua name: a letter or `_`, then letters, digits or
/// `_`, and not a reserved word.
fn is_name(text: String) -> Bool {
  case string.to_graphemes(text) {
    [first, ..rest] ->
      { first == "_" || is_letter(first) }
      && list.all(rest, fn(c) { c == "_" || is_letter(c) || is_digit(c) })
      && !list.contains(keywords, text)
    [] -> False
  }
}

fn is_letter(c: String) -> Bool {
  string.contains("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ", c)
}

fn is_digit(c: String) -> Bool {
  string.contains("0123456789", c)
}

const keywords = [
  "and", "break", "do", "else", "elseif", "end", "false", "for", "function",
  "goto", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then",
  "true", "until", "while",
]

/// `text` as a Lua string literal.
fn quoted(text: String) -> String {
  let escaped =
    text
    |> string.replace("\\", "\\\\")
    |> string.replace("\"", "\\\"")
    |> string.replace("\n", "\\n")
    |> string.replace("\r", "\\r")
  "\"" <> escaped <> "\""
}
