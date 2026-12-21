//// Runs an agent whose scripted model calls `lua` once per given chunk, in
//// order, then answers with the last result.

import fabric
import fabric/agent
import fabric/model.{FinalAnswer, ToolRequest, ToolResultMessage, Usage}
import fabric/policy
import fabric/run.{type RunId}
import fabric/store.{type Store}
import fabric_sandbox.{type Sandbox}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/time/duration

/// A started in-memory store for a test.
pub fn store() -> Store {
  let runs = store.in_memory(process.new_name("sandbox-test-runs"))
  let assert Ok(Nil) = store.start(runs)
  runs
}

/// A started sandbox for a test, with no persistence.
pub fn sandbox() -> Sandbox {
  let sandbox = fabric_sandbox.new(process.new_name("sandbox-test"))
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  sandbox
}

/// The model's code chunks, one `lua` call each.
pub fn scripted(codes: List(String)) -> model.Model {
  scripted_turns(list.map(codes, fn(code) { [code] }), fn(_) { Nil })
}

/// The model's turns, each a list of `lua` calls made together.
/// `before` runs before each model reply with the number of results seen.
pub fn scripted_turns(
  turns: List(List(String)),
  before: fn(Int) -> Nil,
) -> model.Model {
  model.new(fn(request: model.Request) {
    let usage =
      Some(Usage(
        input_tokens: 10,
        output_tokens: 5,
        thought_tokens: None,
        cache_read_tokens: None,
        cache_write_tokens: None,
      ))
    let seen =
      list.filter_map(request.messages, fn(message) {
        case message {
          ToolResultMessage(_, content, _) -> Ok(content)
          _ -> Error(Nil)
        }
      })
    before(list.length(seen))
    case pending(turns, list.length(seen), 0) {
      Ok(#(first, codes)) -> {
        let calls =
          list.index_map(codes, fn(code, index) {
            let arguments_json =
              json.object([#("source", json.string(code))]) |> json.to_string
            model.tool_call(
              id: "c" <> int.to_string(first + index),
              name: "lua",
              arguments_json:,
            )
          })
        Ok(ToolRequest(model.AssistantTurn("", calls, None), usage))
      }
      Error(Nil) ->
        Ok(FinalAnswer(
          list.last(seen) |> option.from_result |> option.unwrap(""),
          usage,
        ))
    }
  })
}

/// The turn after `seen` results, with the index of its first call.
fn pending(
  turns: List(List(String)),
  seen: Int,
  first: Int,
) -> Result(#(Int, List(String)), Nil) {
  case turns {
    [] -> Error(Nil)
    [turn, ..] if seen <= 0 -> Ok(#(first, turn))
    [turn, ..rest] ->
      pending(rest, seen - list.length(turn), first + list.length(turn))
  }
}

/// Runs `codes` as one run `id` and returns each call's result text.
pub fn run(
  runs: Store,
  sandbox: Sandbox,
  id: RunId,
  codes: List(String),
) -> List(String) {
  run_turns(runs, sandbox, id, list.map(codes, fn(code) { [code] }))
}

/// Runs `turns` as one run `id`; `before` runs before each model reply.
pub fn run_turns(
  runs: Store,
  sandbox: Sandbox,
  id: RunId,
  turns: List(List(String)),
) -> List(String) {
  run_with(runs, sandbox, id, turns, fn(_) { Nil })
}

/// Runs `turns` as one run `id` and returns each call's result text.
pub fn run_with(
  runs: Store,
  sandbox: Sandbox,
  id: RunId,
  turns: List(List(String)),
  before: fn(Int) -> Nil,
) -> List(String) {
  let assert Ok(coder) =
    agent.build(fn() {
      agent.new(
        "coder",
        scripted_turns(turns, before),
        [fabric_sandbox.tool(sandbox)],
        policy.always_allow(),
      )
    })
  let assert Ok(handle) =
    fabric.start(
      runs,
      coder,
      id:,
      context: Nil,
      prompt: "Work in the sandbox.",
      correlation: None,
    )
  let assert Ok(_) = fabric.await(handle, within: duration.seconds(30))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  list.map(snapshot.actions, fn(action) {
    case action.state {
      run.Succeeded(content, _) -> text(content)
      run.ToolFailed(content) -> "failed: " <> text(content)
      other -> "unexpected: " <> run.describe_action_state(other)
    }
  })
}

/// A result's text: Fabric keeps a string output as its JSON encoding.
pub fn text(content: String) -> String {
  case json.parse(content, decode.string) {
    Ok(text) -> text
    Error(_) -> content
  }
}
