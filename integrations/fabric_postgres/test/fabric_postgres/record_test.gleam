//// A record comes back exactly as written, byte for byte, which is what
//// lets Fabric recognise its own write by its token after an
//// `Unavailable`; the `phase` column follows the record's phase tag.

import fabric/internal/controller
import fabric/internal/record
import fabric/run
import fabric/store/backend
import fabric_postgres
import fabric_postgres/support
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleeunit/should
import pog

fn phase(
  connection: pog.Connection,
  schema: String,
  run: String,
) -> Option(String) {
  let assert Ok(returned) =
    pog.query(
      "SELECT phase FROM \"" <> schema <> "\".fabric_runs WHERE run_id = $1",
    )
    |> pog.parameter(pog.text(run))
    |> pog.returning(decode.field(
      0,
      decode.optional(decode.string),
      decode.success,
    ))
    |> pog.execute(connection)
  let assert [phase] = returned.rows
  phase
}

pub fn records_come_back_byte_for_byte_test() {
  use connection <- support.using_pool(2)
  let schema = support.schema()
  let backend =
    fabric_postgres.backend(support.migrated(connection, "a", schema))
  let records = [
    #("{\"phase\":{\"tag\":\"ended\"},\"text\":\"a\\u0000b\"}", Some("ended")),
    #("{ \"z\" : 1 ,\n\t\"phase\" :{\"tag\":\"acting\"} }\r\n", Some("acting")),
    #(
      "{\"phase\":{\"tag\":\"awaiting_model\"},\"text\":\"ção 🎉 \\\"q\\\" \\\\u0000\"}",
      Some("awaiting_model"),
    ),
    #("{\"phase\":\"ended\"}", None),
    #("not json at all", None),
    #("", None),
    #(
      "{\"phase\":{\"tag\":\"stopping\"},\"transcript\":\""
        <> string.repeat("0123456789abcdef", 131_072)
        <> "\"}",
      Some("stopping"),
    ),
  ]
  list.index_map(records, fn(entry, index) {
    let #(record, tag) = entry
    let run = "run-b" <> string.repeat("0", index)
    backend.insert(run, record, backend.Release) |> should.equal(Ok(Nil))
    backend.get(run)
    |> should.equal(Ok(backend.Current(1, record, backend.Free)))
    phase(connection, schema, run) |> should.equal(tag)
    // The same record written again: a new revision, the same bytes.
    backend.compare_and_set(run, 1, record, backend.Claim("o1", 60_000))
    |> should.equal(Ok(Nil))
    backend.get(run)
    |> should.equal(Ok(backend.Current(2, record, backend.Held("o1", True))))
    phase(connection, schema, run) |> should.equal(tag)
  })
}

/// A finished run whose record carries its model replies under `replies`,
/// as a Fabric release that keeps replies stores it. The parent package
/// asserts that this is exactly what it writes and reads
/// (`test/fabric/record_test.gleam`, `stored_with_replies`). The text is
/// repeated here so this test pins the stored bytes, whatever the core this
/// package builds against writes.
const stored_with_replies =
  "{\"format\":\"fabric.run\",\"version\":10,\"write\":\"w\",\"run\":\"run-01\",\"agent\":{\"name\":\"desk\",\"version\":3},\"incarnation\":1,\"parent\":null,\"depth\":0,\"limits\":{\"max_turns\":8,\"token_budget\":20000,\"max_children\":3,\"max_depth\":2},\"turns_used\":2,\"usage\":{\"input_tokens\":12,\"output_tokens\":4,\"unreported_replies\":1,\"thought_tokens\":1},\"transcript\":[{\"tag\":\"user\",\"text\":\"go\"}],\"history\":[],\"approvals_issued\":0,\"phase\":{\"tag\":\"ended\",\"outcome\":{\"tag\":\"completed\",\"text\":\"done\"}},\"initial_message_count\":1,\"family_budget\":null,\"replies\":{\"tag\":\"every\",\"replies\":[{\"turn\":1,\"usage\":{\"input_tokens\":12,\"output_tokens\":4,\"thought_tokens\":1},\"duration_ms\":1250},{\"turn\":2,\"usage\":null,\"duration_ms\":7}]}}"

/// A record with replies goes through the table untouched, so the release
/// that wrote it reads its replies back, and the core decodes what comes out.
pub fn a_record_with_replies_round_trips_test() {
  use connection <- support.using_pool(1)
  let schema = support.schema()
  let backend =
    fabric_postgres.backend(support.migrated(connection, "a", schema))
  backend.insert("run-01", stored_with_replies, backend.Release)
  |> should.equal(Ok(Nil))
  backend.get("run-01")
  |> should.equal(Ok(backend.Current(1, stored_with_replies, backend.Free)))
  phase(connection, schema, "run-01") |> should.equal(Some("ended"))
  // Written again by a lease holder: a new revision, the same bytes.
  backend.compare_and_set(
    "run-01",
    1,
    stored_with_replies,
    backend.Claim("o1", 60_000),
  )
  |> should.equal(Ok(Nil))
  let assert Ok(backend.Current(2, read, backend.Held("o1", True))) =
    backend.get("run-01")
  read |> should.equal(stored_with_replies)
  string.contains(read, "\"replies\":{\"tag\":\"every\"") |> should.be_true

  let assert Ok(state) = record.decode(read)
  state.turns_used |> should.equal(2)
  controller.status(state)
  |> should.equal(run.Finished(run.Completed("done")))
}

/// A finished run whose second read was recalled from its first: the action
/// `r` carries `"recalled_from"`, naming the action `d` whose body produced
/// its result, as Fabric 0.12 stores it. The two actions are the parent
/// package's `d` and `r` (`test/fabric/record_test.gleam`, `every_action`),
/// whose stored key that package asserts. This package builds against the
/// published Fabric 0.12 core, and the test below asserts that this text,
/// with the write token `w`, is exactly what that core writes for the run.
const stored_with_a_recall =
  "{\"format\":\"fabric.run\",\"version\":13,\"write\":\"w\",\"run\":\"run-01\",\"agent\":{\"name\":\"desk\",\"version\":3},\"incarnation\":1,\"parent\":null,\"depth\":0,\"limits\":{\"max_turns\":8,\"token_budget\":20000,\"max_children\":3,\"max_depth\":2},\"turns_used\":2,\"usage\":{\"input_tokens\":12,\"output_tokens\":4,\"unreported_replies\":1,\"thought_tokens\":1},\"transcript\":[{\"tag\":\"user\",\"text\":\"go\"}],\"history\":[{\"id\":{\"turn\":1,\"call_id\":\"d\"},\"call\":{\"id\":\"d\",\"name\":\"lookup_weather\",\"arguments\":\"{\\\"city\\\":\\\"Paris\\\"}\",\"provider_id\":\"fc_d\",\"provider_state\":\"signature-d\"},\"state\":{\"tag\":\"succeeded\",\"content\":\"{\\\"summary\\\":\\\"sunny\\\"}\"},\"approvals\":[],\"child\":null},{\"id\":{\"turn\":1,\"call_id\":\"r\"},\"call\":{\"id\":\"r\",\"name\":\"lookup_weather\",\"arguments\":\"{\\\"city\\\":\\\"Paris\\\"}\",\"provider_id\":\"fc_r\",\"provider_state\":\"signature-r\"},\"state\":{\"tag\":\"succeeded\",\"content\":\"{\\\"summary\\\":\\\"sunny\\\"}\"},\"approvals\":[],\"child\":null,\"recalled_from\":{\"turn\":1,\"call_id\":\"d\"}}],\"approvals_issued\":0,\"phase\":{\"tag\":\"ended\",\"outcome\":{\"tag\":\"completed\",\"text\":\"done\"}},\"initial_message_count\":1,\"family_budget\":null,\"replies\":{\"tag\":\"every\",\"replies\":[{\"turn\":1,\"usage\":{\"input_tokens\":12,\"output_tokens\":4,\"thought_tokens\":1},\"duration_ms\":1250},{\"turn\":2,\"usage\":null,\"duration_ms\":7}]}}"

/// `encoded` with its random write token replaced by `w`.
fn with_fixed_write_token(encoded: String) -> String {
  let assert Ok(#(before, rest)) = string.split_once(encoded, "\"write\":\"")
  let assert Ok(#(_token, after)) = string.split_once(rest, "\"")
  before <> "\"write\":\"w\"" <> after
}

/// A record with a recalled action goes through the table untouched, and
/// the core decodes what comes out: the recalled action names the action it
/// took its result from and holds that action's content.
pub fn a_record_with_a_recall_round_trips_test() {
  use connection <- support.using_pool(1)
  let schema = support.schema()
  let backend =
    fabric_postgres.backend(support.migrated(connection, "a", schema))
  backend.insert("run-01", stored_with_a_recall, backend.Release)
  |> should.equal(Ok(Nil))
  backend.get("run-01")
  |> should.equal(Ok(backend.Current(1, stored_with_a_recall, backend.Free)))
  phase(connection, schema, "run-01") |> should.equal(Some("ended"))
  // Written again by a lease holder: a new revision, the same bytes.
  backend.compare_and_set(
    "run-01",
    1,
    stored_with_a_recall,
    backend.Claim("o1", 60_000),
  )
  |> should.equal(Ok(Nil))
  let assert Ok(backend.Current(2, read, backend.Held("o1", True))) =
    backend.get("run-01")
  read |> should.equal(stored_with_a_recall)
  string.contains(read, "\"recalled_from\":{\"turn\":1,\"call_id\":\"d\"}")
  |> should.be_true

  let assert Ok(state) = record.decode(read)
  let assert [first, recalled] = state.history
  first.id |> should.equal(run.ActionId(1, "d"))
  first.recalled_from |> should.equal(None)
  first.state |> should.equal(run.Succeeded("{\"summary\":\"sunny\"}", []))
  recalled.id |> should.equal(run.ActionId(1, "r"))
  recalled.recalled_from |> should.equal(Some(run.ActionId(1, "d")))
  recalled.state |> should.equal(first.state)
  controller.status(state)
  |> should.equal(run.Finished(run.Completed("done")))
  // The core this package builds against writes the same text for the run.
  with_fixed_write_token(record.encode(state))
  |> should.equal(stored_with_a_recall)
}

/// A run id outside what the table accepts is refused by its CHECK, as an
/// `Unavailable` write that changed nothing.
pub fn a_malformed_run_id_is_refused_test() {
  use connection <- support.using_pool(1)
  let backend =
    fabric_postgres.backend(support.migrated(connection, "a", support.schema()))
  let assert Error(backend.Unavailable(_)) =
    backend.insert("run a1; --", "x", backend.Release)
  backend.get("run a1; --") |> should.equal(Error(backend.NotFound))
}
