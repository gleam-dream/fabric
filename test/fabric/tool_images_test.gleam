//// A tool bound with images returns them beside its typed output: the
//// model sees them inside the tool's result, the action and the transcript
//// keep them, and the record and history codecs hold them (ADR 0048).

import fabric
import fabric/agent
import fabric/history
import fabric/image
import fabric/input
import fabric/internal/view
import fabric/llm
import fabric/model
import fabric/policy
import fabric/run
import fabric/store
import fabric/support
import fabric/support/fake_provider
import fabric/tool
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/string
import gleam/time/duration
import json/blueprint/codec.{type Codec}
import llm_wire/message
import llm_wire/testing

const png = "iVBORw0KGgo="

fn screen() -> image.Image {
  image.Image(mime_type: "image/png", base64_data: png)
}

fn target() -> Codec(String) {
  use value <- codec.field("target", codec.string(), get: fn(value) { value })
  codec.success(value)
}

/// Clicks and returns a screenshot of what followed.
fn click() -> tool.Tool(Nil) {
  tool.define("click", "Clicks and shows the screen.", target(), codec.string())
  |> tool.bind_with_images(
    fn(_context, _call, target) { Ok(#("clicked " <> target, [screen()])) },
    fn(_: Nil) { tool.Explain("failed") },
  )
}

/// A model that clicks once and answers with what it then received: the
/// result's text and how many images came with it.
fn clicking() -> model.Model {
  model.new(fn(request: model.Request) {
    let results =
      list.filter_map(request.messages, fn(message) {
        case message {
          model.ToolResultMessage(_, content, images) ->
            Ok(#(content, list.length(images)))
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
                name: "click",
                arguments_json: "{\"target\":\"ok\"}",
              ),
            ],
            None,
          ),
          None,
        ))
      [#(content, count), ..] ->
        Ok(model.FinalAnswer(
          content <> " with " <> string.inspect(count) <> " image",
          None,
        ))
    }
  })
}

fn run_click(
  runs: store.Store,
  spec: fn(agent.Spec(Nil, String)) -> agent.Spec(Nil, String),
) -> #(run.Status(String), run.Snapshot(String)) {
  let assert Ok(clicker) =
    agent.build(fn() {
      agent.new("clicker", clicking(), [click()], policy.always_allow())
      |> spec
    })
  let assert Ok(Nil) = store.start(runs)
  let assert Ok(handle) =
    fabric.start(
      runs,
      clicker,
      id: run.new_id(),
      context: Nil,
      prompt: "click ok",
      correlation: None,
    )
  let assert Ok(status) = fabric.await(handle, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert Ok(Nil) = store.stop(runs)
  #(status, snapshot)
}

fn no_change(spec: agent.Spec(Nil, String)) -> agent.Spec(Nil, String) {
  spec
}

pub fn the_model_sees_the_images_inside_the_result_test() {
  let runs = store.in_memory(process.new_name("tool-images"))
  let #(status, snapshot) = run_click(runs, no_change)
  assert status == run.Finished(run.Completed("clicked ok with 1 image"))
  let assert [action] = snapshot.actions
  assert action.state == run.Succeeded("\"clicked ok\"", [screen()])
  assert list.any(snapshot.transcript, fn(message) {
    message == model.ToolResultMessage("c1", "clicked ok", [screen()])
  })
}

/// A writer before record version 13 cannot hold images: the result is
/// kept without them, and the model receives the output alone.
pub fn an_older_writer_keeps_the_result_without_its_images_test() {
  let assert Ok(runs) =
    store.in_memory(process.new_name("tool-images-v12"))
    |> store.with_record_version(12)
  let #(status, snapshot) = run_click(runs, no_change)
  assert status == run.Finished(run.Completed("clicked ok with 0 image"))
  let assert [action] = snapshot.actions
  assert action.state == run.Succeeded("\"clicked ok\"", [])
}

/// An image's base64 bytes count toward the agent's result bound.
pub fn images_count_toward_the_result_bound_test() {
  let runs = store.in_memory(process.new_name("tool-images-bound"))
  let #(status, _) =
    run_click(runs, fn(spec) {
      agent.with_max_result_bytes(spec, string.length("\"clicked ok\"") + 4)
    })
  let assert run.Finished(run.Failed(run.OutputEncodingFailed(_, detail))) =
    status
  assert string.contains(detail, "with_max_result_bytes")
}

pub fn history_holds_images_in_format_v4_test() {
  let messages = [
    model.UserMessage("click ok"),
    model.AssistantMessage(model.AssistantTurn(
      "",
      [model.tool_call("c1", "click", "{\"target\":\"ok\"}")],
      None,
    )),
    model.ToolResultMessage("c1", "clicked ok", [screen()]),
  ]
  let assert Ok(encoded) = codec.encode_json(history.codec(), messages)
  assert string.contains(encoded, "\"fabric.history.v4\"")
  assert string.contains(encoded, "\"tool_result_with_images\"")
  assert codec.decode_json(history.codec(), encoded) == Ok(messages)
  let without = [
    model.UserMessage("hi"),
    model.AssistantMessage(model.AssistantTurn(
      "",
      [model.tool_call("c1", "click", "{}")],
      None,
    )),
    model.ToolResultMessage("c1", "done", []),
  ]
  let assert Ok(plain) = codec.encode_json(history.codec(), without)
  assert string.contains(plain, "\"fabric.history.v1\"")
}

pub fn an_earlier_history_format_refuses_images_test() {
  let envelope =
    json.to_string(
      json.object([
        #("format", json.string("fabric.history.v3")),
        #(
          "messages",
          json.preprocessed_array([
            json.object([
              #("tag", json.string("tool_result_with_images")),
              #("call_id", json.string("c1")),
              #("content", json.string("x")),
              #(
                "images",
                json.preprocessed_array([
                  json.object([
                    #("mime_type", json.string("image/png")),
                    #("data", json.string(png)),
                  ]),
                ]),
              ),
            ]),
          ]),
        ),
      ]),
    )
  let assert Error(_) = codec.decode_json(history.codec(), envelope)
}

/// Through llm_wire, a result with images is a tool result made of parts:
/// OpenAI receives the image as an `input_image` item of the call's output.
pub fn the_images_reach_the_provider_inside_the_result_test() {
  let fake =
    fake_provider.start([
      testing.tool_calls("", [
        testing.tool_call("call_a", "click", "{\"target\":\"ok\"}"),
      ])
        |> testing.events_for(message.OpenAI, _),
      testing.events_for(message.OpenAI, testing.text("seen")),
    ])
  let clicker =
    agent.new(
      "clicker",
      llm.model(fake.client, fake_provider.openai(fake), "gpt-scripted"),
      [click()],
      policy.always_allow(),
    )
    |> support.agent
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      clicker,
      id: run.new_id(),
      context: Nil,
      prompt: "click ok",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed("seen"))) =
    fabric.await(handle, within: duration.seconds(10))
  let assert [_, body] = fake_provider.bodies(fake)
  assert string.contains(
    body,
    "{\"type\":\"function_call_output\",\"call_id\":\"call_a\",\"output\":[{\"type\":\"input_text\",\"text\":\"clicked ok\"},{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,"
      <> png
      <> "\"}]}",
  )
  fake_provider.stop(fake)
}

/// Each image counts a fixed estimate toward the view's size.
pub fn an_image_counts_toward_the_view_size_test() {
  let text = [model.ToolResultMessage("c1", "clicked ok", [])]
  let shown = [model.ToolResultMessage("c1", "clicked ok", [screen()])]
  assert view.estimate(shown) == view.estimate(text) + 1600
}

/// Input whose history holds images is refused before anything is stored
/// when the writer cannot hold them.
pub fn an_older_writer_refuses_input_with_images_test() {
  let assert Ok(runs) =
    store.in_memory(process.new_name("tool-images-input-v12"))
    |> store.with_record_version(12)
  let assert Ok(clicker) =
    agent.build(fn() {
      agent.new("clicker", clicking(), [click()], policy.always_allow())
    })
  let assert Ok(original) =
    input.new(
      [
        model.UserMessage("click ok"),
        model.AssistantMessage(model.AssistantTurn(
          "",
          [model.tool_call(id: "c1", name: "click", arguments_json: "{}")],
          None,
        )),
        model.ToolResultMessage("c1", "clicked ok", [screen()]),
        model.AssistantMessage(model.AssistantTurn("done", [], None)),
      ],
      "again",
    )
  let assert Ok(Nil) = store.start(runs)
  let assert Error(fabric.HistoryUnsupported) =
    fabric.start_with_input(
      runs,
      clicker,
      id: run.new_id(),
      context: Nil,
      input: original,
      correlation: None,
    )
  let assert Ok(Nil) = store.stop(runs)
}
