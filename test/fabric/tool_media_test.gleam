//// A tool bound with media returns them beside its typed output: the
//// model sees them inside the tool's result, the action and the transcript
//// keep them, and the record and history codecs hold them (ADR 0048).

import fabric
import fabric/agent
import fabric/history
import fabric/input
import fabric/internal/view
import fabric/llm
import fabric/media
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

/// The PNG signature, and its base64 form as the wire carries it.
const png_bytes = <<137, 80, 78, 71, 13, 10, 26, 10>>

const png = "iVBORw0KGgo="

fn screen() -> media.Media {
  media.png(png_bytes)
}

fn target() -> Codec(String) {
  use <- codec.record
  use value <- codec.field("target", codec.string(), get: fn(value) { value })
  codec.build(value)
}

/// Clicks and returns a screenshot of what followed.
fn click() -> tool.Tool(Nil) {
  tool.define("click", "Clicks and shows the screen.", target(), codec.string())
  |> tool.bind_with_media(
    fn(_context, _call, target) { Ok(#("clicked " <> target, [screen()])) },
    fn(_: Nil) { tool.Explain("failed") },
  )
}

/// A model that clicks once and answers with what it then received: the
/// result's text and how many media came with it.
fn clicking() -> model.Model {
  model.new(fn(request: model.Request) {
    let results =
      list.filter_map(request.messages, fn(message) {
        case message {
          model.ToolResultMessage(_, content, media) ->
            Ok(#(content, list.length(media)))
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

pub fn the_model_sees_the_media_inside_the_result_test() {
  let runs = store.in_memory(process.new_name("tool-media"))
  let #(status, snapshot) = run_click(runs, no_change)
  assert status == run.Finished(run.Completed("clicked ok with 1 image"))
  let assert [action] = snapshot.actions
  assert action.state == run.Succeeded("\"clicked ok\"", [screen()])
  assert list.any(snapshot.transcript, fn(message) {
    message == model.ToolResultMessage("c1", "clicked ok", [screen()])
  })
}

/// A media tool in a sub-agent is enough: the child's results would reach
/// the record, so the root is refused under an older writer too.
pub fn an_older_writer_refuses_a_root_whose_sub_agent_returns_media_test() {
  let assert Ok(runs) =
    store.in_memory(process.new_name("tool-media-child-v12"))
    |> store.with_record_version(12)
  let assert Ok(clicker) =
    agent.build(fn() {
      agent.new("clicker", clicking(), [click()], policy.always_allow())
    })
  let assert Ok(lead) =
    agent.build(fn() {
      agent.new("lead", clicking(), [], policy.always_allow())
      |> agent.with_sub_agent(
        tool.define("look", "Clicks and looks.", target(), codec.string()),
        to: clicker,
        prompt: fn(target) { "click " <> target },
      )
    })
  let assert Ok(Nil) = store.start(runs)
  let assert Error(fabric.MediaUnsupported) =
    fabric.start(
      runs,
      lead,
      id: run.new_id(),
      context: Nil,
      prompt: "look at ok",
      correlation: None,
    )
  let assert Ok(Nil) = store.stop(runs)
}

/// A writer before record version 13 cannot hold media, so a run of an
/// agent with a tool that returns them is refused before anything is
/// stored, and the tool never runs.
pub fn an_older_writer_refuses_an_agent_with_a_media_tool_test() {
  let assert Ok(runs) =
    store.in_memory(process.new_name("tool-media-v12"))
    |> store.with_record_version(12)
  let assert Ok(clicker) =
    agent.build(fn() {
      agent.new("clicker", clicking(), [click()], policy.always_allow())
    })
  let assert Ok(Nil) = store.start(runs)
  let assert Error(fabric.MediaUnsupported) =
    fabric.start(
      runs,
      clicker,
      id: run.new_id(),
      context: Nil,
      prompt: "click ok",
      correlation: None,
    )
  let assert Ok(Nil) = store.stop(runs)
}

/// An image's base64 bytes count toward the agent's result bound.
pub fn media_count_toward_the_result_bound_test() {
  let runs = store.in_memory(process.new_name("tool-media-bound"))
  let #(status, _) =
    run_click(runs, fn(spec) {
      agent.with_max_result_bytes(spec, string.length("\"clicked ok\"") + 4)
    })
  let assert run.Finished(run.Failed(run.OutputEncodingFailed(_, detail))) =
    status
  assert string.contains(detail, "with_max_result_bytes")
}

pub fn history_holds_media_in_format_v4_test() {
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
  assert string.contains(encoded, "\"tool_result_with_media\"")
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

pub fn an_earlier_history_format_refuses_media_test() {
  let envelope =
    json.to_string(
      json.object([
        #("format", json.string("fabric.history.v3")),
        #(
          "messages",
          json.preprocessed_array([
            json.object([
              #("tag", json.string("tool_result_with_media")),
              #("call_id", json.string("c1")),
              #("content", json.string("x")),
              #(
                "media",
                json.preprocessed_array([
                  json.object([
                    #("mime_type", json.string("image/png")),
                    #("file_name", json.null()),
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

/// Through llm_wire, a result with media is a tool result made of parts:
/// OpenAI receives the image as an `input_image` item of the call's output.
pub fn the_media_reach_the_provider_inside_the_result_test() {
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

/// Input whose history holds media is refused before anything is stored
/// when the writer cannot hold them, even for an agent whose own tools
/// return none.
pub fn an_older_writer_refuses_input_with_media_test() {
  let assert Ok(runs) =
    store.in_memory(process.new_name("tool-media-input-v12"))
    |> store.with_record_version(12)
  let assert Ok(clicker) =
    agent.build(fn() {
      agent.new("reader", clicking(), [], policy.always_allow())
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
  let assert Error(fabric.MediaUnsupported) =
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

fn report_pdf() -> media.Media {
  media.pdf("q3.pdf", <<"%PDF-1.7":utf8>>)
}

/// A document reaches OpenAI as an `input_file` item, with its name.
pub fn a_document_reaches_the_provider_as_a_file_test() {
  let report =
    tool.define("report", "Renders a report.", target(), codec.string())
    |> tool.bind_with_media(
      fn(_context, _call, _target) { Ok(#("rendered", [report_pdf()])) },
      fn(_: Nil) { tool.Explain("failed") },
    )
  let fake =
    fake_provider.start([
      testing.tool_calls("", [
        testing.tool_call("call_a", "report", "{\"target\":\"q3\"}"),
      ])
        |> testing.events_for(message.OpenAI, _),
      testing.events_for(message.OpenAI, testing.text("read")),
    ])
  let reporter =
    agent.new(
      "reporter",
      llm.model(fake.client, fake_provider.openai(fake), "gpt-scripted"),
      [report],
      policy.always_allow(),
    )
    |> support.agent
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      reporter,
      id: run.new_id(),
      context: Nil,
      prompt: "q3 report",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed("read"))) =
    fabric.await(handle, within: duration.seconds(10))
  let assert [_, body] = fake_provider.bodies(fake)
  assert string.contains(
    body,
    "{\"type\":\"input_file\",\"filename\":\"q3.pdf\",\"file_data\":\"data:application/pdf;base64,"
      <> media.base64(report_pdf())
      <> "\"}",
  )
  fake_provider.stop(fake)
}

/// A document counts as text of its decoded size, a quarter token a byte.
pub fn a_document_counts_its_size_toward_the_view_test() {
  let doc = media.pdf("big.pdf", <<0:size(4000)-unit(8)>>)
  let text = [model.ToolResultMessage("c1", "x", [])]
  let shown = [model.ToolResultMessage("c1", "x", [doc])]
  assert view.estimate(shown) == view.estimate(text) + 1000
}

pub fn the_media_constructors_test() {
  assert media.mime_type(media.jpeg(<<1>>)) == "image/jpeg"
  assert media.file_name(media.webp(<<1>>)) == None
  assert media.is_image(media.gif(<<1>>))
  assert media.base64(media.png(png_bytes)) == png
  assert media.file_name(media.pdf("", <<1>>)) == option.Some("document.pdf")
  assert !media.is_image(media.pdf("a.pdf", <<1>>))
  let assert Ok(csv) =
    media.file(mime_type: "text/csv", file_name: "a.csv", bytes: <<"a,b">>)
  assert media.file_name(csv) == option.Some("a.csv")
  assert media.file(mime_type: "csv", file_name: "a.csv", bytes: <<>>)
    == Error(media.MalformedMimeType("csv"))
  let assert Ok(unnamed) =
    media.file(mime_type: "text/csv", file_name: " ", bytes: <<>>)
  assert media.file_name(unnamed) == option.Some("document")
  assert media.file(mime_type: "image/avif", file_name: "a.avif", bytes: <<>>)
    == Error(media.NotADocument("image/avif"))
  let assert Ok(avif) = media.image(mime_type: "image/avif", bytes: <<1, 2>>)
  assert media.file_name(avif) == None
  assert media.bytes(avif) == <<1, 2>>
  assert media.image(mime_type: "text/csv", bytes: <<>>)
    == Error(media.NotAnImage("text/csv"))
}

pub fn a_media_type_is_two_media_type_names_test() {
  let assert Ok(_) =
    media.file(
      mime_type: "application/vnd.ms-excel",
      file_name: "a.xls",
      bytes: <<>>,
    )
  let assert Ok(_) = media.image(mime_type: "image/svg+xml", bytes: <<>>)
  list.each(
    [
      "image/pn\tg",
      "image/png ",
      "image/",
      "/png",
      "image/.png",
      "Image/png",
      "image/png/x",
      "image/p\ng",
      "image/p;ng",
    ],
    fn(mime_type) {
      assert media.image(mime_type:, bytes: <<>>)
        == Error(media.MalformedMimeType(mime_type))
    },
  )
  assert media.file(mime_type: "text/c\tsv", file_name: "a", bytes: <<>>)
    == Error(media.MalformedMimeType("text/c\tsv"))
}

/// Stored media that no constructor could have built is refused.
pub fn malformed_stored_media_is_refused_test() {
  let envelope = fn(item) {
    json.to_string(
      json.object([
        #("format", json.string("fabric.history.v4")),
        #(
          "messages",
          json.preprocessed_array([
            json.object([
              #("tag", json.string("tool_result_with_media")),
              #("call_id", json.string("c1")),
              #("content", json.string("x")),
              #("media", json.preprocessed_array([item])),
            ]),
          ]),
        ),
      ]),
    )
  }
  let item = fn(mime_type, file_name, data) {
    json.object([
      #("mime_type", json.string(mime_type)),
      #("file_name", json.nullable(file_name, json.string)),
      #("data", json.string(data)),
    ])
  }
  let assert Error(_) =
    codec.decode_json(history.codec(), envelope(item("image/png", None, "%%")))
  let assert Error(_) =
    codec.decode_json(
      history.codec(),
      envelope(item("application/pdf", None, png)),
    )
  let assert Error(_) =
    codec.decode_json(history.codec(), envelope(item("png", None, png)))
}
