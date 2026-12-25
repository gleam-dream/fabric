//// Reading a reconciliation back (`tool.reconciled`): an output of the
//// tool, the failure `tool.reconciliation` writes, the note
//// `tool.unconfirmed_reconciliation` writes, or content that is none of
//// them, which is returned as recorded.

import fabric
import fabric/agent
import fabric/policy
import fabric/run
import fabric/support
import fabric/support/codecs
import fabric/support/scripted
import fabric/tool
import gleam/list
import gleam/option.{None}
import gleam/string
import gleam/time/duration
import gleeunit/should
import json/blueprint/codec
import json/blueprint/value

// --- the application -----------------------------------------------------------

pub type Refund {
  Refund(id: String)
}

fn refund_definition() -> tool.Definition(String, Refund) {
  tool.define(
    "refund",
    "Refunds an order.",
    codecs.one_field("order", codec.string()),
    {
      use <- codec.record
      use id <- codec.field("id", codec.string(), get: fn(r: Refund) { r.id })
      codec.build(fn(row) { Refund(id: id(row)) })
    },
  )
}

/// A tool whose output is any JSON.
fn lookup_definition() -> tool.Definition(String, value.Value) {
  tool.define(
    "lookup",
    "Looks a document up.",
    codecs.one_field("key", codec.string()),
    codec.value(),
  )
}

/// A tool whose own output is an object with the one member `error`.
fn validate_definition() -> tool.Definition(String, String) {
  tool.define(
    "validate",
    "Returns the first error in a document.",
    codecs.one_field("document", codec.string()),
    codecs.one_field("error", codec.string()),
  )
}

// --- what Fabric writes, it reads back -------------------------------------------

pub fn a_reconciled_output_is_answered_test() {
  let assert Ok(content) =
    tool.reconciliation(refund_definition(), Ok(Refund("r-1")))
  tool.reconciled(refund_definition(), content)
  |> should.equal(tool.Answered(Refund("r-1")))
}

pub fn a_reconciled_failure_is_failed_test() {
  let assert Ok(content) =
    tool.reconciliation(refund_definition(), Error("the gateway refused"))
  tool.reconciled(refund_definition(), content)
  |> should.equal(tool.Failed("the gateway refused"))
}

pub fn an_unconfirmed_reconciliation_is_unconfirmed_test() {
  tool.unconfirmed_reconciliation("finance is checking")
  |> tool.reconciled(refund_definition(), _)
  |> should.equal(tool.Unconfirmed("finance is checking"))
}

/// The text of a failure or a note comes back as it was given, whatever it
/// holds.
pub fn a_message_reads_back_as_written_test() {
  list.each(
    [
      "",
      "a \"quoted\"\nline\\ with \u{1F600} and {\"error\":\"x\"}",
      "é\t\u{0}",
    ],
    fn(text) {
      let assert Ok(failure) =
        tool.reconciliation(refund_definition(), Error(text))
      tool.reconciled(refund_definition(), failure)
      |> should.equal(tool.Failed(text))
      tool.unconfirmed_reconciliation(text)
      |> tool.reconciled(refund_definition(), _)
      |> should.equal(tool.Unconfirmed(text))
    },
  )
}

/// The stored form is the one Fabric 0.8.0 wrote: these are its bytes, and
/// they are still what is written.
pub fn content_stored_by_0_8_0_is_read_test() {
  let failure = "{\"error\":\"the gateway refused\"}"
  let note = "{\"unconfirmed\":\"finance is checking\"}"
  tool.reconciliation(refund_definition(), Error("the gateway refused"))
  |> should.equal(Ok(failure))
  tool.unconfirmed_reconciliation("finance is checking") |> should.equal(note)
  tool.reconciled(refund_definition(), failure)
  |> should.equal(tool.Failed("the gateway refused"))
  tool.reconciled(refund_definition(), note)
  |> should.equal(tool.Unconfirmed("finance is checking"))
  tool.reconciled(refund_definition(), "{\"id\":\"r-1\"}")
  |> should.equal(tool.Answered(Refund("r-1")))
}

/// A reconciliation is not bounded by `max_result_bytes`, nor by the 1 MiB
/// json_blueprint admits by default: a failure, a note and an output of
/// 2 MiB are each read.
pub fn content_of_any_size_is_read_test() {
  let long = string.repeat("x", 2 * 1024 * 1024)
  let assert Ok(failure) = tool.reconciliation(refund_definition(), Error(long))
  tool.reconciled(refund_definition(), failure)
  |> should.equal(tool.Failed(long))
  tool.unconfirmed_reconciliation(long)
  |> tool.reconciled(refund_definition(), _)
  |> should.equal(tool.Unconfirmed(long))
  let assert Ok(output) =
    tool.reconciliation(refund_definition(), Ok(Refund(long)))
  tool.reconciled(refund_definition(), output)
  |> should.equal(tool.Answered(Refund(long)))
}

// --- the two forms are exact shapes ------------------------------------------------

/// The forms are JSON objects, read as JSON: spacing does not matter.
pub fn a_form_written_by_hand_is_read_test() {
  tool.reconciled(refund_definition(), " { \"error\" : \"declined\" }\n")
  |> should.equal(tool.Failed("declined"))
}

/// Only an object whose one member is `error` or `unconfirmed`, holding
/// text, is a failure or a note. For a tool whose output is any JSON,
/// everything else is an output.
pub fn another_shape_is_not_a_failure_test() {
  list.each(
    [
      "{\"error\":42}",
      "{\"error\":null}",
      "{\"error\":\"declined\",\"detail\":\"card\"}",
      "{\"error\":{\"message\":\"declined\"}}",
      "{\"unconfirmed\":[\"finance is checking\"]}",
      "{\"errors\":\"declined\"}",
      "[{\"error\":\"declined\"}]",
      "\"error\"",
      "{}",
    ],
    fn(content) {
      let assert Ok(parsed) = value.parse(content, value.default_limits())
      tool.reconciled(lookup_definition(), content)
      |> should.equal(tool.Answered(parsed))
    },
  )
}

// --- the limit -----------------------------------------------------------------------

/// A tool whose own output is `{"error": text}` stores a reconciled output
/// and a reconciled failure as the same text. The stored form cannot tell
/// them apart, and neither can the model: it reads as a failure.
pub fn an_output_shaped_like_a_failure_reads_as_a_failure_test() {
  let assert Ok(output) =
    tool.reconciliation(validate_definition(), Ok("line 3: no closing tag"))
  let assert Ok(failure) =
    tool.reconciliation(validate_definition(), Error("line 3: no closing tag"))
  should.equal(output, failure)
  tool.reconciled(validate_definition(), output)
  |> should.equal(tool.Failed("line 3: no closing tag"))
}

// --- content that is none of them ------------------------------------------------------

/// A reconciliation recorded under an older output codec (the refund's
/// reference was then `receipt`) is neither form and not today's output:
/// it comes back as recorded.
pub fn content_of_an_older_output_codec_is_unreadable_test() {
  let recorded = "{\"receipt\":\"r-1\"}"
  tool.reconciled(refund_definition(), recorded)
  |> should.equal(tool.Unreadable(recorded))
}

/// `fabric.reconcile` takes any text: what a person wrote without
/// `tool.reconciliation` comes back as recorded too.
pub fn text_a_person_wrote_is_unreadable_test() {
  list.each(["paid, see ticket 4", "", "{\"error\":"], fn(recorded) {
    tool.reconciled(refund_definition(), recorded)
    |> should.equal(tool.Unreadable(recorded))
  })
}

// --- through a run ---------------------------------------------------------------------

/// A refund whose gateway never answers: an uncertain effect.
fn refund() -> tool.Tool(Nil) {
  tool.bind(
    refund_definition(),
    fn(_, _call, _order) { Error("no reply from the gateway") },
    tool.Uncertain,
  )
}

/// The content a run records for its refund when it is reconciled with
/// `content`.
fn recorded(content: String) -> String {
  let desk =
    agent.new(
      "desk",
      scripted.plan([scripted.call("c1", "refund", "{\"order\":\"o-1\"}")]),
      [refund()],
      policy.always_allow(),
    )
    |> support.agent
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "refund o-1",
      correlation: None,
    )
  let assert Ok(run.Suspended([], [uncertain])) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(_) = fabric.reconcile(handle, uncertain.reference, content)
  let assert Ok(run.Finished(run.Completed(_))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert [action] = snapshot.actions
  let assert run.Reconciled(content) = action.state
  content
}

/// What a run's record holds for a reconciled action is read as what the
/// person reconciled it with.
pub fn a_runs_reconciled_action_is_read_test() {
  let assert Ok(output) =
    tool.reconciliation(refund_definition(), Ok(Refund("r-1")))
  let assert Ok(failure) =
    tool.reconciliation(refund_definition(), Error("the gateway refused"))
  let note = tool.unconfirmed_reconciliation("finance is checking")
  tool.reconciled(refund_definition(), recorded(output))
  |> should.equal(tool.Answered(Refund("r-1")))
  tool.reconciled(refund_definition(), recorded(failure))
  |> should.equal(tool.Failed("the gateway refused"))
  tool.reconciled(refund_definition(), recorded(note))
  |> should.equal(tool.Unconfirmed("finance is checking"))
  tool.reconciled(refund_definition(), recorded("paid, see ticket 4"))
  |> should.equal(tool.Unreadable("paid, see ticket 4"))
}
