import fabric
import fabric/internal/controller
import fabric/internal/record
import fabric/internal/store as store_core
import fabric/model
import fabric/run
import fabric/store
import fabric/store/backend
import fabric/store/conformance
import fabric/support
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should
import json/blueprint/value
import sinal/correlation

/// Someone else's data, sent by mistake: accented, with a line break and a
/// quote, so that its JSON-escaped form differs from the text.
const secret = "Dados de terceiro:\nsalário \"R$ 1.234\" e endereço"

const marker = "[removido]"

fn erasure() {
  let assert Ok(erasure) = fabric.break_glass_erasure(text: secret, marker:)
  erasure
}

fn escaped(text: String) -> String {
  let quoted = json.to_string(json.string(text))
  string.slice(quoted, 1, string.length(quoted) - 2)
}

fn arguments() -> String {
  json.to_string(
    json.object([
      #("caption", json.string(secret)),
      #("note", json.string("about: " <> secret)),
    ]),
  )
}

fn delegation(child) {
  run.ActionRecord(
    run.ActionId(1, "ask"),
    model.tool_call(id: "ask", name: "helper", arguments_json: arguments()),
    run.ChildSettled(run.Completed("done")),
    [],
    child,
    0,
    None,
    None,
  )
}

fn state(id, parent, history, phase) {
  controller.State(
    id,
    run.DefinitionId("removed-agent", 1),
    1,
    parent,
    0,
    controller.Limits(5, None, 3, 3),
    1,
    run.TokenUsage(10, 2, 0, None, None, None),
    run.RepliesMissing([]),
    [
      model.UserMessage("o cliente enviou: " <> secret),
      model.AssistantMessage(model.AssistantTurn(
        "Vou consultar.",
        [
          model.tool_call(
            id: "ask",
            name: "helper",
            arguments_json: arguments(),
          ),
        ],
        None,
      )),
      model.ToolResultMessage(
        "ask",
        json.to_string(json.object([#("echo", json.string(secret))])),
      ),
    ],
    1,
    history,
    0,
    phase,
    None,
    correlation.from_key(id),
    case parent {
      Some(run.AgentParent(run: parent, ..)) -> run.id_to_string(parent)
      _ -> id
    },
    True,
    [],
    None,
  )
}

fn ended(answer) {
  controller.Ended(run.Completed(answer))
}

fn family(runs, child_phase) {
  let root =
    state(
      "root",
      None,
      [delegation(Some(support.id("root-1")))],
      ended(json.to_string(json.string("resposta: " <> secret))),
    )
  let child =
    state(
      "root-1",
      Some(run.AgentParent(support.id("root"), run.ActionId(1, "ask"))),
      [],
      child_phase,
    )
  list.each([root, child], insert(runs, _))
  #(root, child)
}

fn insert(runs, state: controller.State) {
  let assert Ok(_) =
    store_core.insert(
      runs,
      state.run,
      record.encode(state),
      store_core.Detached(False, False),
    )
  Nil
}

fn entry(runs, id) {
  let assert Ok(entry) = store_core.get(runs, id)
  entry
}

fn holds(record: String, text: String) -> Bool {
  string.contains(record, text) || string.contains(record, escaped(text))
}

pub fn an_erasure_reaches_every_copy_in_a_finished_family_test() {
  let runs = support.store()
  let _ = family(runs, ended("done"))
  let assert Ok(replaced) =
    fabric.break_glass_erase_stored(runs, support.id("root"), erasure())
  // Root: the prompt, the turn's call arguments (two), the result, the
  // delegation's arguments (two) and the answer. Child: the prompt, the
  // turn's call arguments (two) and the result.
  replaced |> should.equal(11)
  list.each(["root", "root-1"], fn(id) {
    let saved = entry(runs, id)
    holds(saved.record, secret) |> should.be_false
    holds(saved.record, marker) |> should.be_true
    let assert Ok(state) = record.decode(saved.record)
    let assert [
      model.UserMessage(prompt),
      model.AssistantMessage(model.AssistantTurn(calls: [call], ..)),
      ..
    ] = state.transcript
    prompt |> should.equal("o cliente enviou: " <> marker)
    let assert Ok(_) = value.parse(call.arguments_json, value.unlimited())
  })
}

pub fn a_repeated_erasure_replaces_nothing_and_writes_nothing_test() {
  let runs = support.store()
  let _ = family(runs, ended("done"))
  let assert Ok(_) =
    fabric.break_glass_erase_stored(runs, support.id("root"), erasure())
  let before = list.map(["root", "root-1"], entry(runs, _))
  fabric.break_glass_erase_stored(runs, support.id("root"), erasure())
  |> should.equal(Ok(0))
  list.map(["root", "root-1"], entry(runs, _)) |> should.equal(before)
}

pub fn content_without_the_text_keeps_its_exact_bytes_test() {
  let runs = support.store()
  let plain =
    state(
      "plain",
      None,
      [],
      ended(
        json.to_string(
          json.object([#("b", json.int(1)), #("a", json.float(1.0))]),
        ),
      ),
    )
  let plain =
    controller.State(..plain, transcript: [model.UserMessage("nada aqui")])
  insert(runs, plain)
  let before = entry(runs, "plain")
  fabric.break_glass_erase_stored(runs, support.id("plain"), erasure())
  |> should.equal(Ok(0))
  entry(runs, "plain") |> should.equal(before)
}

pub fn an_unfinished_descendant_refuses_the_whole_family_test() {
  let runs = support.store()
  let _ = family(runs, controller.AwaitingModel(1))
  let before = list.map(["root", "root-1"], entry(runs, _))
  fabric.break_glass_erase_stored(runs, support.id("root"), erasure())
  |> should.equal(Error(fabric.RunNotFinished))
  list.map(["root", "root-1"], entry(runs, _)) |> should.equal(before)
}

pub fn a_run_whose_lease_another_node_holds_refuses_erasure_test() {
  let memory = conformance.leased_memory()
  let held = state("held", None, [], ended("done"))
  let assert Ok(Nil) =
    memory.backend.insert(
      "held",
      record.encode(held),
      backend.Claim("elsewhere:1", 60_000),
    )
  let assert Ok(runs) =
    store.leased(
      process.new_name("erasure-store"),
      node: "here",
      lease: duration.milliseconds(1500),
      backend: memory.backend,
    )
  let runs = support.started(runs)
  fabric.break_glass_erase_stored(runs, support.id("held"), erasure())
  |> should.equal(Error(fabric.RunNotFinished))
  let assert Ok(current) = memory.backend.get("held")
  current.revision |> should.equal(1)
}

pub fn an_erasure_needs_a_text_its_marker_does_not_contain_test() {
  fabric.break_glass_erasure(text: "", marker:) |> should.be_error
  fabric.break_glass_erasure(text: "abc", marker: "[abc]") |> should.be_error
  fabric.break_glass_erasure(text: "abc", marker: "") |> should.be_ok
}
