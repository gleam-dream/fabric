//// Anthropic binds a thinking block's signature to the content before it.
//// In the ledger run of the view arm, recorded on 2026-12-10 on
//// claude-sonnet-5-5, reply 2 elided page 1's result, so request 3 sent
//// reply 2 after a stub where its thinking had seen the page, and Anthropic
//// refused it: "Invalid `signature` in `thinking` block. The block is bound
//// to a different conversation." The request Fabric encodes through
//// `fabric/llm` must send reply 2 without its thinking and with its calls.

import fabric/internal/view.{Built}
import fabric/llm
import fabric/model.{
  AssistantMessage, AssistantTurn, StatusLine, ToolResultMessage, UserMessage,
}
import fabric/run
import fabric/support/fake_provider
import fabric/view as public
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/set
import gleam/string
import llm_wire/message
import llm_wire/testing
import sinal/correlation

fn build(messages, applied) {
  let assert Ok(Built(messages:, ..)) =
    view.build(
      messages,
      set.from_list(applied),
      editable: 0,
      by_fabric: [],
      reserved: 0,
      window: 1_000_000,
    )
  messages
}

fn request(messages, turn) {
  model.Request(
    run: run.new_id(),
    turn:,
    correlation: correlation.from_key("thinking-prefix"),
    system: None,
    messages:,
    tools: [],
    answer: None,
    cache_breakpoints: [],
  )
}

/// Reply 2 as Anthropic streams it: a thinking block with its signature,
/// then the elide call and the call for page 2.
const reply_2 = [
  "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-sonnet-5-5\",\"content\":[],\"stop_reason\":null,\"stop_sequence\":null,\"usage\":{\"input_tokens\":900,\"output_tokens\":1}}}\n\n",
  "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\n",
  "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"SIGNED-ON-PAGE-1\"}}\n\n",
  "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
  "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"e\",\"name\":\"view_elide\",\"input\":{}}}\n\n",
  "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"handles\\\":[\\\"x1\\\"]}\"}}\n\n",
  "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\n",
  "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"r2\",\"name\":\"get_ledger_page\",\"input\":{}}}\n\n",
  "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"page\\\":2}\"}}\n\n",
  "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":2}\n\n",
  "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":60}}\n\n",
  "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
]

/// The block types of each message of an encoded request.
fn shape(body: String) -> List(List(String)) {
  let content =
    decode.one_of(decode.list(decode.at(["type"], decode.string)), [
      decode.success([]),
    ])
  let assert Ok(messages) =
    json.parse(
      body,
      decode.at(["messages"], decode.list(decode.at(["content"], content))),
    )
  messages
}

pub fn an_elided_result_leaves_out_the_later_thinking_test() {
  let fake =
    fake_provider.start([
      testing.events(reply_2),
      testing.events_for(message.Anthropic, testing.text("Done.")),
    ])
  let ledger =
    llm.model(fake.client, fake_provider.anthropic(fake), "claude-sonnet-5-5")
  assert public.elide_tool == "view_elide"
  let page = string.repeat("{\"id\":\"INV-1001\"}", 200)
  let first = [
    UserMessage("Audit the invoice ledger."),
    StatusLine("[status] turn 1"),
    AssistantMessage(AssistantTurn(
      "",
      [model.tool_call("r1", "get_ledger_page", "{\"page\":1}")],
      None,
    )),
    ToolResultMessage("r1", page),
    StatusLine("[status] turn 2"),
  ]
  // Request 2: reply 2 thinks on page 1's result and elides it.
  let assert Ok(model.ToolRequest(turn: signed, ..)) =
    model.call(ledger, request(build(first, []), 2))
  let transcript =
    list.append(first, [
      AssistantMessage(signed),
      ToolResultMessage("e", ""),
      ToolResultMessage("r2", page),
      StatusLine("[status] turn 3"),
    ])
  // Request 3: page 1's result is now a stub.
  let request_3 = build(transcript, [#(2, "e")])
  let assert [_, _, _, ToolResultMessage("r1", stub), ..] = request_3
  assert string.contains(stub, "elided;")
  let assert Ok(model.FinalAnswer("Done.", _)) =
    model.call(ledger, request(request_3, 3))
  let assert [_, sent_3] = fake_provider.bodies(fake)
  fake_provider.stop(fake)
  // Reply 2 goes back after the stub with its calls and without its
  // thinking, which Anthropic refuses there.
  let assert [_, _, _, _, _, resent, ..] = shape(sent_3)
  assert resent == ["tool_use", "tool_use"]
}
