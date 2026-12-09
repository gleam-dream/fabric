//// A tool output that encodes to a JSON string reaches the model as that
//// string's text; any other output as its JSON. The action keeps the JSON
//// (ADR 0038).

import fabric
import fabric/agent
import fabric/model
import fabric/policy
import fabric/run
import fabric/store
import fabric/tool
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleam/time/duration
import json/blueprint/codec.{type Codec}

fn text_field() -> Codec(String) {
  use value <- codec.field("text", codec.string(), get: fn(value) { value })
  codec.success(value)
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
            model.ToolResultMessage(_, content) -> Ok(content)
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
  assert state == run.Succeeded("\"line one\\n\\\"quoted\\\" line two\"")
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
  assert state == run.Succeeded("{\"text\":\"x\"}")
}
