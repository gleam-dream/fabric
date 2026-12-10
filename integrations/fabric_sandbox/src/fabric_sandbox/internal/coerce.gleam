//// The arguments of a read called from Lua, as JSON its input schema
//// expects where Lua's values cannot say it: Lua has one empty table for
//// `{}` and `[]`, and `/` gives a float even when the quotient is whole.

import gleam/float
import gleam/list
import json/blueprint/codec.{type Schema}
import json/blueprint/number.{type Number}
import json/blueprint/value.{type Value}

/// `arguments`, coerced to `schema`: an empty object where a list is
/// expected is an empty array, and a number with no fraction where an
/// integer is expected is that integer. Everything else passes unchanged,
/// and a value that does not fit is left for the read's input codec to
/// refuse; so is text that is not JSON.
pub fn arguments(schema: Schema, arguments: String) -> String {
  case value.parse(arguments, value.unlimited()) {
    Ok(parsed) -> value.to_string(coerce(schema, parsed))
    Error(_) -> arguments
  }
}

fn coerce(schema: Schema, found: Value) -> Value {
  case codec.view(schema), found {
    codec.ListSchema(_), value.Object([]) -> value.Array([])
    codec.ListSchema(items), value.Array(values) ->
      value.Array(list.map(values, coerce(items, _)))
    codec.PairSchema(left, right), value.Array([first, second]) ->
      value.Array([coerce(left, first), coerce(right, second)])
    codec.NullableSchema(_), value.Null -> value.Null
    codec.NullableSchema(inner), _ -> coerce(inner, found)
    codec.ObjectSchema(properties), value.Object(members) ->
      value.Object(
        list.map(members, fn(member) {
          case
            list.find(properties, fn(property) { property.name == member.0 })
          {
            Ok(property) -> #(member.0, coerce(property.schema, member.1))
            Error(Nil) -> member
          }
        }),
      )
    codec.IntSchema, value.Number(n)
    | codec.IntegerRangeSchema(..), value.Number(n)
    -> value.Number(integral(n))
    _, _ -> found
  }
}

/// `n` as an integer when it is a whole number a float holds exactly.
fn integral(n: Number) -> Number {
  case number.is_integer(n), number.to_float(n) {
    True, _ -> n
    False, Ok(f) ->
      case
        float.floor(f) == f && float.absolute_value(f) <. 9.007199254740992e15
      {
        True ->
          case number.from_int(float.truncate(f)) {
            Ok(whole) -> whole
            Error(_) -> n
          }
        False -> n
      }
    False, Error(_) -> n
  }
}
