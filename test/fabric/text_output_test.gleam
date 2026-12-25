//// A tool output that encodes to a JSON string reaches the model as that
//// string's text; any other output as its JSON. The action keeps the JSON
//// (ADR 0038).

import fabric
import fabric/agent
import fabric/model
import fabric/policy
import fabric/run
import fabric/store
import fabric/support
import fabric/support/restart
import fabric/tool
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleam/string
import gleam/time/duration
import json/blueprint/codec.{type Codec}

fn text_field() -> Codec(String) {
  use <- codec.record
  use value <- codec.field("text", codec.string(), get: fn(value) { value })
  codec.build(value)
}

fn returning(output: Codec(o), value: o) -> tool.Tool(Nil) {
  tool.define("give", "Returns a fixed value.", text_field(), output)
  |> tool.bind(fn(_context, _call, _text) { Ok(value) }, fn(_: Nil) {
    tool.Explain("failed")
  })
}

/// Runs one tool call and returns what the model saw as its result, with
/// the action's stored state.
fn seen(give: tool.Tool(Nil)) -> #(String, run.ActionState) {
  let model =
    model.new(fn(request: model.Request) {
      let results =
        list.filter_map(request.messages, fn(message) {
          case message {
            model.ToolResultMessage(_, content, _) -> Ok(content)
            _ -> Error(Nil)
          }
        })
      case results {
        [] ->
          Ok(model.ToolRequest(
            model.AssistantTurn(
              "",
              [
                model.tool_call(
                  id: "c1",
                  name: "give",
                  arguments_json: "{\"text\":\"x\"}",
                ),
              ],
              None,
            ),
            None,
          ))
        [content, ..] -> Ok(model.FinalAnswer(content, None))
      }
    })
  let assert Ok(giving) =
    agent.build(fn() {
      agent.new("giving", model, [give], policy.always_allow())
    })
  let runs = store.in_memory(process.new_name("text-output"))
  let assert Ok(Nil) = store.start(runs)
  let assert Ok(handle) =
    fabric.start(
      runs,
      giving,
      id: run.new_id(),
      context: Nil,
      prompt: "give",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(content))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert [action] = snapshot.actions
  let assert Ok(Nil) = store.stop(runs)
  #(content, action.state)
}

pub fn a_string_output_reaches_the_model_as_text_test() {
  let text = "line one\n\"quoted\" line two"
  let #(content, state) = seen(returning(codec.string(), text))
  assert content == text
  assert state == run.Succeeded("\"line one\\n\\\"quoted\\\" line two\"", [])
}

pub fn a_string_that_spells_json_still_reaches_the_model_as_text_test() {
  let #(content, _) = seen(returning(codec.string(), "{\"page\":1}"))
  assert content == "{\"page\":1}"
}

pub fn other_outputs_reach_the_model_as_json_test() {
  let #(number, _) = seen(returning(codec.int(), 42))
  assert number == "42"
  let #(object, state) = seen(returning(text_field(), "x"))
  assert object == "{\"text\":\"x\"}"
  assert state == run.Succeeded("{\"text\":\"x\"}", [])
}

pub fn an_empty_string_output_reaches_the_model_as_a_placeholder_test() {
  let #(content, state) = seen(returning(codec.string(), ""))
  assert content == "(empty)"
  assert state == run.Succeeded("\"\"", [])
}

/// A model that calls `give` once and answers with the first result it
/// receives.
fn echoing() -> model.Model {
  model.new(fn(request: model.Request) {
    let results =
      list.filter_map(request.messages, fn(message) {
        case message {
          model.ToolResultMessage(_, content, _) -> Ok(content)
          _ -> Error(Nil)
        }
      })
    case results {
      [] ->
        Ok(model.ToolRequest(
          model.AssistantTurn(
            "",
            [
              model.tool_call(
                id: "c1",
                name: "give",
                arguments_json: "{\"text\":\"x\"}",
              ),
            ],
            None,
          ),
          None,
        ))
      [content, ..] -> Ok(model.FinalAnswer(content, None))
    }
  })
}

/// A reconciliation of a string output reaches the model as its text, as
/// the tool's own output would; the action keeps the JSON.
pub fn a_reconciled_string_reaches_the_model_as_text_test() {
  let definition =
    tool.define("give", "Returns a fixed value.", text_field(), codec.string())
  let lost =
    tool.bind(definition, fn(_context, _call, _text) { Error(Nil) }, fn(_: Nil) {
      tool.Uncertain("the connection dropped")
    })
  let assert Ok(giving) =
    agent.build(fn() {
      agent.new("giving", echoing(), [lost], policy.always_allow())
    })
  let runs = store.in_memory(process.new_name("text-reconciled"))
  let assert Ok(Nil) = store.start(runs)
  let assert Ok(handle) =
    fabric.start(
      runs,
      giving,
      id: run.new_id(),
      context: Nil,
      prompt: "give",
      correlation: None,
    )
  let assert Ok(run.Suspended([], [uncertain])) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(content) =
    tool.reconciliation(definition, Ok("line one\n\"quoted\""))
  let assert Ok(_) = fabric.reconcile(handle, uncertain.reference, content)
  let assert Ok(run.Finished(run.Completed(seen))) =
    fabric.await(handle, within: duration.seconds(5))
  assert seen == "line one\n\"quoted\""
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert [action] = snapshot.actions
  assert action.state == run.Reconciled("\"line one\\n\\\"quoted\\\"\"")
  let assert Ok(Nil) = store.stop(runs)
}

/// A record written before text outputs keeps the quoted JSON its
/// transcript was written with: nothing rewrites a stored transcript.
pub fn a_record_written_before_keeps_its_transcript_test() {
  let dir = restart.temp_dir()
  let runs = support.directory(dir)
  let assert Ok(giving) =
    agent.build(fn() {
      agent.new(
        "giving",
        echoing(),
        [returning(codec.string(), "plain")],
        policy.always_allow(),
      )
    })
  let assert Ok(handle) =
    fabric.start(
      runs,
      giving,
      id: run.new_id(),
      context: Nil,
      prompt: "give",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed("plain"))) =
    fabric.await(handle, within: duration.seconds(5))
  // Rewrite the stored record as a writer before ADR 0038 stored it: the
  // result in the transcript is the output's JSON.
  let folder = dir <> "/" <> run.id_to_string(fabric.id(handle))
  let assert Ok(files) = restart.list_dir(folder)
  let assert Ok(latest) = list.last(list.sort(files, string.compare))
  let assert Ok(stored) = restart.read_file(folder <> "/" <> latest)
  let older =
    string.replace(
      stored,
      "\"content\":\"plain\"",
      "\"content\":\"\\\"plain\\\"\"",
    )
  assert older != stored
  let assert Ok(Nil) = restart.write_file(folder <> "/" <> latest, older)
  let result = fn(messages) {
    list.find(messages, fn(message) {
      case message {
        model.ToolResultMessage(..) -> True
        _ -> False
      }
    })
  }
  let assert Ok(snapshot) = fabric.snapshot(handle)
  assert result(snapshot.transcript)
    == Ok(model.ToolResultMessage("c1", "\"plain\"", []))
  let assert Ok(generated) = fabric.generated_messages(handle)
  assert result(generated) == Ok(model.ToolResultMessage("c1", "\"plain\"", []))
  restart.remove_dir(dir)
}
