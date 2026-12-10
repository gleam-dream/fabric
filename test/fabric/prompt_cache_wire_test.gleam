//// The cache breakpoints an agent's requests carry, as each provider
//// receives them through `fabric/llm`: Anthropic marks the system prompt
//// and the end of the latest exchange with `cache_control`; OpenAI and
//// Google receive the same body with and without the marks.

import fabric
import fabric/agent
import fabric/llm
import fabric/model
import fabric/policy
import fabric/run
import fabric/support
import fabric/support/codecs
import fabric/support/fake_provider
import fabric/tool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should
import json/blueprint/codec
import llm_wire
import llm_wire/message
import llm_wire/testing

fn fetch_tool() -> tool.Tool(Nil) {
  tool.define(
    "fetch",
    "Fetches a document.",
    codecs.one_field("path", codec.string()),
    codec.string(),
  )
  |> tool.bind(
    fn(_: Nil, _call, _path: String) { Ok("contents") },
    tool.Explain,
  )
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

/// The bodies of a run that fetches once, then answers.
fn bodies(
  provider: message.Provider,
  cache: fn(agent.Spec(Nil, String)) -> agent.Spec(Nil, String),
) -> List(String) {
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
      reply(testing.text("done")),
    ])
  let spec =
    agent.new(
      "cached",
      llm.model(fake.client, config(fake, provider), "m"),
      [fetch_tool()],
      policy.always_allow(),
    )
    |> agent.with_system_prompt("Be brief.")
    |> cache
  let assert Ok(started) =
    fabric.start(
      support.store(),
      support.agent(spec),
      id: support.id("cache-wire"),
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

fn field(body: String, path: List(String)) -> Dynamic {
  let assert Ok(value) = json.parse(body, decode.at(path, decode.dynamic))
  value
}

/// The `cache_control` of the last content block of `blocks`.
fn last_mark(blocks: Dynamic) -> Result(Dynamic, Nil) {
  let assert Ok(blocks) = decode.run(blocks, decode.list(decode.dynamic))
  let assert Ok(last) = list.last(blocks)
  decode.run(last, decode.at(["cache_control"], decode.dynamic))
  |> result_of
}

fn result_of(result: Result(a, b)) -> Result(a, Nil) {
  case result {
    Ok(value) -> Ok(value)
    Error(_) -> Error(Nil)
  }
}

pub fn anthropic_marks_the_system_prompt_and_the_latest_exchange_test() {
  let assert [first, second] =
    bodies(message.Anthropic, agent.with_prompt_cache(_, Some(model.OneHour)))
  // The first request has no exchange yet: only the system prompt is marked.
  list.length(string.split(first, "cache_control")) |> should.equal(2)
  let ephemeral_hour = dict.from_list([#("type", "ephemeral"), #("ttl", "1h")])
  let assert Ok(system_mark) = last_mark(field(first, ["system"]))
  json_of(system_mark) |> should.equal(ephemeral_hour)
  // The second marks the system prompt and the fetch's result.
  list.length(string.split(second, "cache_control")) |> should.equal(3)
  let assert Ok(messages) =
    json.parse(second, decode.at(["messages"], decode.list(decode.dynamic)))
  let assert [_, _, result] = messages
  let assert Ok(content) =
    decode.run(result, decode.at(["content"], decode.dynamic))
  let assert Ok(result_mark) = last_mark(content)
  json_of(result_mark) |> should.equal(ephemeral_hour)
}

pub fn anthropic_without_a_prompt_cache_sends_no_mark_test() {
  bodies(message.Anthropic, agent.with_prompt_cache(_, None))
  |> list.any(string.contains(_, "cache_control"))
  |> should.be_false
}

pub fn openai_and_google_receive_the_same_body_with_or_without_marks_test() {
  list.each([message.OpenAI, message.Google], fn(provider) {
    bodies(provider, fn(spec) { spec })
    |> should.equal(bodies(provider, agent.with_prompt_cache(_, None)))
  })
}

fn json_of(value: Dynamic) -> dict.Dict(String, String) {
  let assert Ok(object) =
    decode.run(value, decode.dict(decode.string, decode.string))
  object
}
