//// Anthropic binds a thinking block's signature to the content before it.
//// In the ledger run of the view arm, recorded on 2026-12-10 on
//// claude-sonnet-5-5, reply 2 elided page 1's result, so request 3 sent
//// reply 2 after a stub where its thinking had seen the page, and Anthropic
//// refused it: "Invalid `signature` in `thinking` block. The block is bound
//// to a different conversation." An agent with a view must send reply 2
//// back without its thinking and with its calls.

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
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/string
import gleam/time/duration
import json/blueprint/codec
import llm_wire/message
import llm_wire/testing

const page = "{\"id\":\"INV-1001\",\"approved_by\":\"ana\"}"

fn ledger_tool() -> tool.Tool(Nil) {
  tool.define(
    "get_ledger_page",
    "Reads one page of the invoice ledger.",
    codecs.one_field("page", codec.int()),
    codec.string(),
  )
  |> tool.bind(
    fn(_: Nil, _call, _page: Int) { Ok(string.repeat(page, 200)) },
    tool.Explain,
  )
}

/// Reply 2 as Anthropic streams it: a thinking block with its signature,
/// then the call that elides page 1 and the call for page 2.
fn reply_2() -> List(String) {
  [
    "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-sonnet-5-5\",\"content\":[],\"stop_reason\":null,\"stop_sequence\":null,\"usage\":{\"input_tokens\":900,\"output_tokens\":1}}}\n\n",
    "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\n",
    "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"SIGNED-ON-PAGE-1\"}}\n\n",
    "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
    "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_elide\",\"name\":\""
      <> view.elide_tool
      <> "\",\"input\":{}}}\n\n",
    "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"handles\\\":[\\\"x1\\\"]}\"}}\n\n",
    "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\n",
    "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_page2\",\"name\":\"get_ledger_page\",\"input\":{}}}\n\n",
    "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"page\\\":2}\"}}\n\n",
    "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":2}\n\n",
    "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":60}}\n\n",
    "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
  ]
}

/// Each content block of each message of an encoded request, as its type
/// and its `id` or `tool_use_id` and `content` where it has them.
fn blocks(body: String) -> List(List(#(String, String, String))) {
  let block = {
    use kind <- decode.field("type", decode.string)
    use id <- decode.optional_field("id", "", decode.string)
    use result_id <- decode.optional_field("tool_use_id", "", decode.string)
    use content <- decode.optional_field("content", "", decode.string)
    decode.success(#(kind, id <> result_id, content))
  }
  let content = decode.one_of(decode.list(block), [decode.success([])])
  let assert Ok(messages) =
    json.parse(
      body,
      decode.at(["messages"], decode.list(decode.at(["content"], content))),
    )
  messages
}

pub fn an_elided_result_leaves_out_the_later_thinking_test() {
  let reply = fn(reply) { testing.events_for(message.Anthropic, reply) }
  let fake =
    fake_provider.start([
      reply(
        testing.tool_calls("", [
          testing.tool_call(
            id: "toolu_page1",
            name: "get_ledger_page",
            arguments_json: "{\"page\":1}",
          ),
        ]),
      ),
      testing.events(reply_2()),
      reply(testing.text("done")),
    ])
  let spec =
    agent.new(
      "auditor",
      llm.model(fake.client, fake_provider.anthropic(fake), "claude-sonnet-5-5"),
      [ledger_tool()],
      policy.always_allow(),
    )
    |> agent.with_view(100_000)
  let assert Ok(started) =
    fabric.start(
      support.store(),
      support.agent(spec),
      id: run.new_id(),
      context: Nil,
      prompt: "Audit the invoice ledger.",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed("done"))) =
    fabric.await(started, within: duration.seconds(10))
  let assert [_, _, request_3] = fake_provider.bodies(fake)
  fake_provider.stop(fake)
  let messages = blocks(request_3)
  // Page 1's result is an elision stub in request 3 ...
  let assert Ok([#("tool_result", _, stub)]) =
    list.find(messages, fn(message) {
      case message {
        [#("tool_result", "toolu_page1", _)] -> True
        _ -> False
      }
    })
  assert string.contains(stub, "elided")
  // ... so reply 2 goes back with its calls and without its thinking,
  // which Anthropic refuses after that change.
  let assert Ok(resent) =
    list.find(messages, list.any(_, fn(block) { block.1 == "toolu_elide" }))
  assert list.map(resent, fn(block) { block.0 }) == ["tool_use", "tool_use"]
}
