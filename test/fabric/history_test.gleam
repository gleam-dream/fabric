import fabric/history
import fabric/input
import fabric/model
import fabric/run
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import json/blueprint/codec

pub fn stored_history_restores_exact_message_values_test() {
  let messages = [
    model.UserMessage("Olá 雪\n\"quoted\" \\ path"),
    model.AssistantMessage(model.AssistantTurn(
      "first",
      [
        model.tool_call("a", "lookup", " { \"n\" : 1.00 } ")
          |> model.with_provider_replay(id: Some(""), state: None),
        model.tool_call("b", "lookup", "opaque, not JSON\n\\")
          |> model.with_provider_replay(id: None, state: Some("")),
        model.tool_call("c", "lookup", "null")
          |> model.with_provider_replay(
            id: Some("provider/雪"),
            state: Some("signature:\n\"opaque\""),
          ),
      ],
      Some(model.ProviderData("adapter.v9", "opaque\n\\ not JSON 雪")),
    )),
    model.ToolResultMessage("b", "second result", []),
    model.ToolResultMessage("a", "first result", []),
    model.ToolResultMessage("c", "third result", []),
    model.AssistantMessage(model.AssistantTurn("answer", [], None)),
    model.AssistantMessage(model.AssistantTurn(
      "",
      [],
      Some(model.ProviderData("", "")),
    )),
  ]
  let assert Ok(encoded) = codec.encode_json(history.codec(), messages)
  codec.decode_json(history.codec(), encoded) |> should.equal(Ok(messages))
}

pub fn empty_and_partial_history_restore_without_admission_test() {
  let partial = [
    model.ToolResultMessage("unmatched", "retained suffix", []),
    model.AssistantMessage(model.AssistantTurn(
      "pending",
      [model.tool_call("pending", "lookup", "{}")],
      None,
    )),
  ]
  list.each([[], partial], fn(messages) {
    let assert Ok(encoded) = codec.encode_json(history.codec(), messages)
    let assert Ok(restored) = codec.decode_json(history.codec(), encoded)
    restored |> should.equal(messages)
  })
  let assert Ok(encoded) = codec.encode_json(history.codec(), partial)
  let assert Ok(restored) = codec.decode_json(history.codec(), encoded)
  input.new(restored, "next") |> should.be_error
}

fn stored(messages: String) -> String {
  "{\"format\":\"fabric.history.v1\",\"messages\":" <> messages <> "}"
}

pub fn frozen_v1_history_restores_native_values_test() {
  codec.decode_json(
    history.codec(),
    stored(
      "[{\"tag\":\"user\",\"value\":\"question\"},{\"tag\":\"assistant\",\"value\":{\"text\":\"answer\",\"calls\":[],\"data\":null}}]",
    ),
  )
  |> should.equal(
    Ok([
      model.UserMessage("question"),
      model.AssistantMessage(model.AssistantTurn("answer", [], None)),
    ]),
  )
}

pub fn unreadable_history_refuses_restoration_test() {
  list.each(
    [
      "not JSON",
      "null",
      "[]",
      "{}",
      "{\"format\":\"fabric.history.v5\",\"messages\":[]}",
      "{\"format\":1,\"messages\":[]}",
      "{\"messages\":[]}",
      "{\"format\":\"fabric.history.v1\"}",
      "{\"format\":\"fabric.history.v1\",\"messages\":[],\"future\":true}",
      stored("{}"),
      stored("[null]"),
      stored("[{\"tag\":\"future\",\"value\":\"text\"}]"),
      stored("[{\"tag\":\"user\",\"value\":1}]"),
      stored("[{\"tag\":\"user\"}]"),
      stored("[{\"tag\":\"user\",\"value\":\"text\",\"future\":true}]"),
      stored("[{\"tag\":\"tool_result\",\"value\":{\"call_id\":\"a\"}}]"),
      stored(
        "[{\"tag\":\"tool_result\",\"value\":{\"call_id\":1,\"content\":\"text\"}}]",
      ),
      stored(
        "[{\"tag\":\"tool_result\",\"value\":{\"call_id\":\"a\",\"content\":\"text\",\"future\":true}}]",
      ),
    ],
    fn(encoded) {
      codec.decode_json(history.codec(), encoded) |> should.be_error
    },
  )
}

pub fn malformed_or_unknown_nested_replay_fields_refuse_restoration_test() {
  let valid =
    stored(
      "[{\"tag\":\"assistant\",\"value\":{\"text\":\"\",\"calls\":[{\"id\":\"a\",\"name\":\"lookup\",\"arguments_json\":\"opaque\",\"provider_id\":null,\"provider_state\":\"state\"}],\"data\":{\"format\":\"adapter.v1\",\"value\":\"opaque\"}}}]",
    )
  codec.decode_json(history.codec(), valid) |> should.be_ok
  list.each(
    [
      #("\"text\":\"\",", ""),
      #("\"text\":\"\"", "\"text\":null"),
      #("\"calls\":[", "\"future\":true,\"calls\":["),
      #("\"id\":\"a\",", ""),
      #("\"name\":\"lookup\",", ""),
      #("\"arguments_json\":\"opaque\",", ""),
      #("\"arguments_json\":\"opaque\"", "\"arguments_json\":{}"),
      #("\"provider_id\":null,", ""),
      #(
        "\"provider_id\":null",
        "\"future_call_metadata\":true,\"provider_id\":null",
      ),
      #("\"provider_id\":null", "\"provider_id\":[]"),
      #(",\"provider_state\":\"state\"", ""),
      #("\"provider_state\":\"state\"", "\"provider_state\":false"),
      #(
        "\"data\":{\"format\":\"adapter.v1\",\"value\":\"opaque\"}",
        "\"data\":false",
      ),
      #(",\"data\":{\"format\":\"adapter.v1\",\"value\":\"opaque\"}", ""),
      #("\"format\":\"adapter.v1\",", ""),
      #("\"format\":\"adapter.v1\"", "\"format\":null"),
      #(",\"value\":\"opaque\"", ""),
      #("\"value\":\"opaque\"", "\"value\":{}"),
      #("\"value\":\"opaque\"", "\"value\":\"opaque\",\"future_metadata\":true"),
    ],
    fn(change) {
      let malformed = string.replace(valid, change.0, change.1)
      malformed |> should.not_equal(valid)
      codec.decode_json(history.codec(), malformed) |> should.be_error
    },
  )
}

// --- the stubs and condensations of a view -------------------------------------

fn retained(exchange: Int) -> model.Retained {
  let assert Ok(id) = run.parse_id("run-earlier")
  model.Retained(run: id, exchange:, result: 1, tokens: 12)
}

fn view_history() -> List(model.Message) {
  [
    model.UserMessage("first"),
    model.AssistantMessage(model.AssistantTurn(
      "",
      [model.tool_call("a", "lookup", "{}")],
      None,
    )),
    model.ElidedResultMessage("a", retained(1)),
    model.AssistantMessage(model.AssistantTurn(
      "",
      [
        model.tool_call("c", "view_condense", "{}"),
        model.tool_call("d", "view_condense", "{}"),
      ],
      None,
    )),
    model.CondensedMessage("c", "read b and c", [retained(2), retained(3)]),
    model.CondensedMessage("d", "", []),
  ]
}

pub fn a_view_history_restores_in_the_v2_envelope_test() {
  let assert Ok(encoded) = codec.encode_json(history.codec(), view_history())
  string.starts_with(encoded, "{\"format\":\"fabric.history.v2\",")
  |> should.be_true
  codec.decode_json(history.codec(), encoded)
  |> should.equal(Ok(view_history()))
  // A history without stubs or condensations keeps the v1 envelope that
  // earlier releases read.
  let assert Ok(plain) =
    codec.encode_json(history.codec(), [model.UserMessage("q")])
  string.starts_with(plain, "{\"format\":\"fabric.history.v1\",")
  |> should.be_true
}

pub fn malformed_view_history_refuses_restoration_test() {
  let v2 = fn(messages) {
    "{\"format\":\"fabric.history.v2\",\"messages\":" <> messages <> "}"
  }
  let stub = fn(retained) {
    "[{\"tag\":\"elided_result\",\"value\":{\"call_id\":\"a\",\"retained\":"
    <> retained
    <> "}}]"
  }
  let valid =
    "{\"run\":\"run-earlier\",\"exchange\":1,\"result\":1,\"tokens\":0}"
  codec.decode_json(history.codec(), v2(stub(valid))) |> should.be_ok
  list.each(
    [
      // A v1 envelope cannot hold a stub or a condensation.
      stored(stub(valid)),
      stored(
        "[{\"tag\":\"condensed\",\"value\":{\"call_id\":\"c\",\"summary\":\"s\",\"results\":[]}}]",
      ),
      v2(stub(string.replace(valid, "\"exchange\":1", "\"exchange\":0"))),
      v2(stub(string.replace(valid, "\"result\":1", "\"result\":0"))),
      v2(stub(string.replace(valid, "\"tokens\":0", "\"tokens\":-1"))),
      v2(stub(string.replace(valid, "run-earlier", "not a run id"))),
      v2(stub(string.replace(valid, ",\"tokens\":0", ""))),
      v2(
        stub(string.replace(valid, "\"tokens\":0", "\"tokens\":0,\"future\":1")),
      ),
      v2(
        "[{\"tag\":\"elided_result\",\"value\":{\"retained\":" <> valid <> "}}]",
      ),
      v2(
        "[{\"tag\":\"condensed\",\"value\":{\"call_id\":\"c\",\"summary\":\"s\"}}]",
      ),
      v2(
        "[{\"tag\":\"condensed\",\"value\":{\"summary\":\"s\",\"results\":[]}}]",
      ),
    ],
    fn(encoded) {
      codec.decode_json(history.codec(), encoded) |> should.be_error
    },
  )
}

pub fn a_view_history_is_admitted_as_input_test() {
  let assert Ok(admitted) = input.new(view_history(), "next")
  input.messages(admitted)
  |> should.equal(list.append(view_history(), [model.UserMessage("next")]))
  // A stub and a condensation each answer their call as a result does.
  input.new(
    [
      model.UserMessage("first"),
      model.AssistantMessage(model.AssistantTurn(
        "",
        [model.tool_call("a", "lookup", "{}")],
        None,
      )),
      model.CondensedMessage("b", "s", []),
    ],
    "next",
  )
  |> should.equal(Error(input.UnexpectedToolResult("b")))
  input.new(
    [model.UserMessage("first"), model.CondensedMessage("a", "s", [])],
    "next",
  )
  |> should.equal(Error(input.UnexpectedToolResult("a")))
  input.new([model.ElidedResultMessage("a", retained(1))], "next")
  |> should.equal(Error(input.HistoryMustStartWithUser))
}

// --- status lines (ADR 0044) -------------------------------------------------------

fn with_status_line() -> List(model.Message) {
  [
    model.UserMessage("first"),
    model.StatusLine("[status] turn 1 · view ≈12"),
    model.AssistantMessage(model.AssistantTurn("done", [], None)),
  ]
}

/// A history holding a status line takes the v3 envelope and restores
/// exactly; one without keeps the lowest envelope that holds it.
pub fn a_status_line_restores_in_the_v3_envelope_test() {
  let assert Ok(encoded) =
    codec.encode_json(history.codec(), with_status_line())
  string.starts_with(encoded, "{\"format\":\"fabric.history.v3\",")
  |> should.be_true
  string.contains(
    encoded,
    "{\"tag\":\"status_line\",\"value\":\"[status] turn 1 · view ≈12\"}",
  )
  |> should.be_true
  codec.decode_json(history.codec(), encoded)
  |> should.equal(Ok(with_status_line()))
  // Stubs and a status line together still take v3.
  let both = list.append(view_history(), [model.StatusLine("s")])
  let assert Ok(encoded) = codec.encode_json(history.codec(), both)
  string.starts_with(encoded, "{\"format\":\"fabric.history.v3\",")
  |> should.be_true
  codec.decode_json(history.codec(), encoded) |> should.equal(Ok(both))
  // Without one, v1 and v2 are written as before.
  let assert Ok(plain) =
    codec.encode_json(history.codec(), [model.UserMessage("q")])
  string.starts_with(plain, "{\"format\":\"fabric.history.v1\",")
  |> should.be_true
  let assert Ok(view) = codec.encode_json(history.codec(), view_history())
  string.starts_with(view, "{\"format\":\"fabric.history.v2\",")
  |> should.be_true
}

pub fn a_status_line_in_a_v1_or_v2_envelope_is_refused_test() {
  let assert Ok(encoded) =
    codec.encode_json(history.codec(), with_status_line())
  list.each(["fabric.history.v1", "fabric.history.v2"], fn(format) {
    codec.decode_json(
      history.codec(),
      string.replace(encoded, "fabric.history.v3", format),
    )
    |> should.be_error
  })
}

/// A run's input never carries a status line: the history it starts from
/// leaves the lines out.
pub fn input_leaves_status_lines_out_test() {
  let assert Ok(prompted) = input.new(with_status_line(), "next")
  input.messages(prompted)
  |> should.equal([
    model.UserMessage("first"),
    model.AssistantMessage(model.AssistantTurn("done", [], None)),
    model.UserMessage("next"),
  ])
  let calling = [
    model.UserMessage("first"),
    model.StatusLine("s1"),
    model.AssistantMessage(model.AssistantTurn(
      "",
      [model.tool_call("a", "lookup", "{}")],
      None,
    )),
    model.ToolResultMessage("a", "r", []),
  ]
  let assert Ok(continued) = input.continuation(calling)
  list.any(input.messages(continued), fn(message) {
    case message {
      model.StatusLine(_) -> True
      _ -> False
    }
  })
  |> should.be_false
}
