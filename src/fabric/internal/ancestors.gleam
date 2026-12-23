//// What a child run's record keeps of its ancestor chain
//// (`tool.Call.ancestors`): fixed when the run is created, from its
//// parent's own record, so its calls never read an ancestor's.

import fabric/internal/run_id
import fabric/run
import gleam/dynamic/decode.{type Decoder}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}

/// The links above a run's own parent link, nearest first and the root's
/// child last, and the run its family's root carries on from. The run's own
/// link is its `parent`, so it is not repeated here.
pub type Ancestors {
  Ancestors(above: List(run.Parent), source: Option(String))
}

/// What a child of a run keeps, from the run's own `parent`, `ancestors`
/// and `source`. `None` when the run is itself a child whose record keeps
/// none: the chain is then unknown here, and never stored as complete.
pub fn of_child(
  parent: Option(run.Parent),
  ancestors: Option(Ancestors),
  source: Option(String),
) -> Option(Ancestors) {
  case parent, ancestors {
    None, _ -> Some(Ancestors([], source))
    Some(link), Some(Ancestors(above, source)) ->
      Some(Ancestors([link, ..above], source))
    Some(_), None -> None
  }
}

/// The record's `"ancestors"` field, none when the chain is not known.
pub fn fields(ancestors: Option(Ancestors)) -> List(#(String, Json)) {
  case ancestors {
    None -> []
    Some(Ancestors(above, source)) -> [
      #(
        "ancestors",
        json.object([
          #("above", json.array(above, link_json)),
          #("source", json.nullable(source, json.string)),
        ]),
      ),
    ]
  }
}

/// Reads what `fields` writes. A record without the key does not know its
/// chain. A root run has none.
pub fn field(
  parent: Option(run.Parent),
  next: fn(Option(Ancestors)) -> Decoder(a),
) -> Decoder(a) {
  use found <- decode.optional_field(
    "ancestors",
    None,
    decode.map(decoder(), Some),
  )
  case parent {
    None -> next(None)
    Some(_) -> next(found)
  }
}

fn decoder() -> Decoder(Ancestors) {
  use above <- decode.field("above", decode.list(link_decoder()))
  use source <- decode.field("source", decode.optional(decode.string))
  decode.success(Ancestors(above, source))
}

fn link_json(link: run.Parent) -> Json {
  let #(tag, fields) = case link {
    run.AgentParent(_, run.ActionId(turn, call)) -> #("agent", [
      #("turn", json.int(turn)),
      #("call", json.string(call)),
    ])
    run.GraphParent(_, activation) -> #("graph", [
      #("activation", json.int(activation)),
    ])
    run.GraphBranch(_, activation, member) -> #("branch", [
      #("activation", json.int(activation)),
      #("member", json.int(member)),
    ])
  }
  json.object(list.append(
    [
      #("tag", json.string(tag)),
      #("run", json.string(run.id_to_string(link.run))),
    ],
    fields,
  ))
}

fn link_decoder() -> Decoder(run.Parent) {
  use tag <- decode.field("tag", decode.string)
  use id <- decode.field("run", decode.string)
  let id = run_id.from_string(id)
  case tag {
    "agent" -> {
      use turn <- decode.field("turn", decode.int)
      use call <- decode.field("call", decode.string)
      decode.success(run.AgentParent(id, run.ActionId(turn, call)))
    }
    "graph" -> {
      use activation <- decode.field("activation", decode.int)
      decode.success(run.GraphParent(id, activation))
    }
    "branch" -> {
      use activation <- decode.field("activation", decode.int)
      use member <- decode.field("member", decode.int)
      decode.success(run.GraphBranch(id, activation, member))
    }
    _ -> decode.failure(run.GraphParent(id, 0), "an ancestor link")
  }
}
