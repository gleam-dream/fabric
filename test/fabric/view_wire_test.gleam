//// The requests an agent with a view sends through llm_wire, per provider:
//// the status line is a user message of its own after the view, the lines
//// of earlier replies stay with their exchanges, and a
//// condensation reaches the provider as the condense call's result, with
//// the condensed exchanges gone. Vertex sends Gemini's body.

import fabric
import fabric/agent
import fabric/llm
import fabric/policy
import fabric/run
import fabric/support
import fabric/support/codecs
import fabric/support/fake_provider
import fabric/tool
import fabric/view
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/string
import gleam/time/duration
import gleeunit/should
import json/blueprint/codec
import llm_wire
import llm_wire/message
import llm_wire/testing

const fetched = "SECRET-CONTENT"

fn fetch_tool() -> tool.Tool(Nil) {
  tool.define(
    "fetch",
    "Fetches a document.",
    codecs.one_field("path", codec.string()),
    codec.string(),
  )
  |> tool.bind(fn(_: Nil, _call, _path: String) { Ok(fetched) }, tool.Explain)
}

fn config(
  fake: fake_provider.Fake,
  provider: message.Provider,
) -> llm_wire.Config {
  case provider {
    message.OpenAI -> fake_provider.openai(fake)
    message.Anthropic -> fake_provider.anthropic(fake)
    message.Google -> fake_provider.google(fake, "fixture-key")
    message.Custom(_) -> fake_provider.scripted(fake)
  }
}

/// The bodies of a run that fetches, condenses the fetch, then answers.
fn bodies(provider: message.Provider) -> List(String) {
  let reply = fn(reply) { testing.events_for(provider, reply) }
  let fake =
    fake_provider.start([
      reply(
        testing.tool_calls("", [
          testing.tool_call(
            id: "call_1",
            name: "fetch",
            arguments_json: "{\"path\":\"a\"}",
          ),
        ]),
      ),
      reply(
        testing.tool_calls("", [
          testing.tool_call(
            id: "call_2",
            name: view.condense_tool,
            arguments_json: "{\"from\":\"x1\",\"to\":\"x1\",\"summary\":\"fetched a\"}",
          ),
        ]),
      ),
      reply(testing.text("done")),
    ])
  let spec =
    agent.new(
      "viewer",
      llm.model(fake.client, config(fake, provider), "m"),
      [fetch_tool()],
      policy.always_allow(),
    )
    |> agent.with_view(100_000)
  let assert Ok(started) =
    fabric.start(
      support.store(),
      support.agent(spec),
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  fabric.await(started, within: duration.seconds(10))
  |> should.equal(Ok(run.Finished(run.Completed("done"))))
  let bodies = fake_provider.bodies(fake)
  fake_provider.stop(fake)
  bodies
}

/// The request's messages, oldest first, as the provider's body holds them.
fn items(provider: message.Provider, body: String) -> List(Dynamic) {
  let path = case provider {
    message.Google -> ["contents"]
    message.OpenAI -> ["input"]
    message.Anthropic | message.Custom(_) -> ["messages"]
  }
  let assert Ok(items) =
    json.parse(body, decode.at(path, decode.list(decode.dynamic)))
  items
}

/// A user message's role and text, or `Error(Nil)` for any other item.
fn user_text(provider: message.Provider, item: Dynamic) -> Result(String, Nil) {
  let texts = case provider {
    message.Google ->
      decode.at(["parts"], decode.list(decode.at(["text"], decode.string)))
    _ ->
      decode.at(
        ["content"],
        decode.one_of(decode.map(decode.string, fn(text) { [text] }), [
          decode.list(decode.at(["text"], decode.string)),
        ]),
      )
  }
  case
    decode.run(item, decode.at(["role"], decode.string)),
    decode.run(item, texts)
  {
    Ok("user"), Ok(texts) -> Ok(string.concat(texts))
    _, _ -> Error(Nil)
  }
}

/// Whether `item` carries the result of `call_id` and nothing else.
fn is_result_of(provider: message.Provider, item: Dynamic, call_id: String) {
  let id = case provider {
    message.OpenAI -> decode.at(["call_id"], decode.string)
    message.Anthropic | message.Custom(_) ->
      decode.at(
        ["content"],
        decode.at([0], decode.at(["tool_use_id"], decode.string)),
      )
    message.Google ->
      decode.at(
        ["parts"],
        decode.at([0], decode.at(["functionResponse", "id"], decode.string)),
      )
  }
  decode.run(item, id) == Ok(call_id)
}

fn check(provider: message.Provider) -> Nil {
  let assert [first, fetching, condensing] = bodies(provider)
  // Each request ends with its status line, a user message holding only
  // the line, and keeps the lines of earlier replies; condensing x1 drops
  // the line its reply answered.
  list.each([#(first, 1), #(fetching, 2), #(condensing, 2)], fn(pair) {
    let #(body, lines) = pair
    list.length(string.split(body, "[status] ")) |> should.equal(lines + 1)
    let assert Ok(last) = list.last(items(provider, body))
    let assert Ok(line) = user_text(provider, last)
    string.starts_with(line, "[status] turn ") |> should.be_true
  })
  // After a tool result, the status line follows it as its own message.
  let fetching = items(provider, fetching)
  let assert [_, result, _] = list.drop(fetching, list.length(fetching) - 3)
  is_result_of(provider, result, "call_1") |> should.be_true
  string.contains(json_text(fetching), fetched) |> should.be_true
  // The condensed exchange is gone; the condense call's result holds the
  // summary.
  string.contains(condensing, fetched) |> should.be_false
  string.contains(condensing, "call_1") |> should.be_false
  string.contains(condensing, "condensed] fetched a") |> should.be_true
  let condensing = items(provider, condensing)
  let assert [_, result, _] = list.drop(condensing, list.length(condensing) - 3)
  is_result_of(provider, result, "call_2") |> should.be_true
}

fn json_text(items: List(Dynamic)) -> String {
  string.inspect(items)
}

pub fn anthropic_receives_the_view_and_status_line_test() {
  check(message.Anthropic)
}

pub fn openai_receives_the_view_and_status_line_test() {
  check(message.OpenAI)
}

pub fn gemini_receives_the_view_and_status_line_test() {
  check(message.Google)
}
