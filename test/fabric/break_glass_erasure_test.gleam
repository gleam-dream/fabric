import fabric
import fabric/internal/break_glass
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
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should
import json/blueprint/value
import sinal/correlation

/// Someone else's data, sent by mistake: accented, with a line break and a
/// quote, so that its JSON-escaped form differs from the text.
const secret = "Dados de terceiro:\nsalário \"R$ 1.234\" e endereço"

const marker = "[removido]"

fn erasure() -> fabric.BreakGlassErasure {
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

fn delegation(child: Option(run.RunId)) -> run.ActionRecord {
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

fn state(
  id: String,
  parent: Option(run.Parent),
  history: List(run.ActionRecord),
  phase: controller.Phase,
) -> controller.State {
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
        [],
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
    None,
  )
}

fn ended(answer: String) -> controller.Phase {
  controller.Ended(run.Completed(answer))
}

fn family(
  runs: store.Store,
  child_phase: controller.Phase,
) -> #(controller.State, controller.State) {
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

fn insert(runs: store.Store, state: controller.State) -> Nil {
  let assert Ok(_) =
    store_core.insert(
      runs,
      state.run,
      record.encode(state),
      store_core.Detached(False, False),
    )
  Nil
}

fn entry(runs: store.Store, id: String) -> store_core.Entry {
  let assert Ok(entry) = store_core.get(runs, id)
  entry
}

fn holds(record: String, text: String) -> Bool {
  string.contains(record, text) || string.contains(record, escaped(text))
}

pub fn an_erasure_reaches_every_copy_in_a_finished_family_test() -> Nil {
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

pub fn a_repeated_erasure_replaces_nothing_and_writes_nothing_test() -> Nil {
  let runs = support.store()
  let _ = family(runs, ended("done"))
  let assert Ok(_) =
    fabric.break_glass_erase_stored(runs, support.id("root"), erasure())
  let before = list.map(["root", "root-1"], entry(runs, _))
  fabric.break_glass_erase_stored(runs, support.id("root"), erasure())
  |> should.equal(Ok(0))
  list.map(["root", "root-1"], entry(runs, _)) |> should.equal(before)
}

pub fn content_without_the_text_keeps_its_exact_bytes_test() -> Nil {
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

pub fn an_unfinished_descendant_refuses_the_whole_family_test() -> Nil {
  let runs = support.store()
  let _ = family(runs, controller.AwaitingModel(1))
  let before = list.map(["root", "root-1"], entry(runs, _))
  fabric.break_glass_erase_stored(runs, support.id("root"), erasure())
  |> should.equal(Error(fabric.RunNotFinished))
  list.map(["root", "root-1"], entry(runs, _)) |> should.equal(before)
}

pub fn a_run_whose_lease_another_node_holds_refuses_erasure_test() -> Nil {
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

pub fn an_erasure_needs_a_text_its_marker_does_not_contain_test() -> Nil {
  fabric.break_glass_erasure(text: "", marker:) |> should.be_error
  fabric.break_glass_erasure(text: "abc", marker: "[abc]") |> should.be_error
  let assert Ok(_) = fabric.break_glass_erasure(text: "abc", marker: "")
  Nil
}

pub fn a_lease_claimed_after_the_check_is_kept_test() -> Nil {
  let memory = conformance.leased_memory()
  let held = state("held", None, [], ended("done"))
  let assert Ok(Nil) =
    memory.backend.insert(
      "held",
      record.encode(held),
      backend.Claim("elsewhere:1", 1000),
    )
  memory.advance(2000)
  let assert Ok(runs) =
    store.leased(
      process.new_name("erasure-race-store"),
      node: "here",
      lease: duration.milliseconds(1500),
      // The erasure reads the run as ended with an expired lease; a
      // recovery claims it right after that read, before the commit.
      backend: backend.LeasedBackend(..memory.backend, get: fn(id) {
        let read = memory.backend.get(id)
        let assert Ok(_) =
          memory.backend.claim_expired("recovery:2", 60_000, 10)
        read
      }),
    )
  let runs = support.started(runs)
  break_glass.erase(runs, "held", erasure())
  |> should.equal(Error(break_glass.NotFinished))
  let assert Ok(current) = memory.backend.get("held")
  current.revision |> should.equal(1)
  current.holder |> should.equal(backend.Held("recovery:2", True))
}

/// A stored run whose only content is `transcript`, an action whose
/// result is `result`, and the ended `phase`.
fn stored(
  runs: store.Store,
  id: String,
  transcript: List(model.Message),
  result: String,
  phase: controller.Phase,
) -> Nil {
  let action =
    run.ActionRecord(
      run.ActionId(1, "lookup"),
      model.tool_call(id: "lookup", name: "lookup", arguments_json: "{}"),
      run.Succeeded(result, []),
      [],
      None,
      0,
      None,
      None,
    )
  insert(
    runs,
    controller.State(..state(id, None, [action], phase), transcript:),
  )
}

/// A prompt, the turn that called `lookup`, and its text result.
fn lookup(result: String) -> List(model.Message) {
  [
    model.UserMessage("consulte"),
    model.AssistantMessage(model.AssistantTurn(
      "",
      [model.tool_call(id: "lookup", name: "lookup", arguments_json: "{}")],
      None,
    )),
    model.ToolResultMessage("lookup", result, []),
  ]
}

pub fn text_that_reads_as_a_json_number_is_erased_test() -> Nil {
  let runs = support.store()
  // A text tool result: the transcript keeps it as it came, the action
  // keeps it encoded as a JSON string.
  stored(
    runs,
    "numeric",
    lookup("12345"),
    json.to_string(json.string("12345")),
    ended("done"),
  )
  let assert Ok(erasure) =
    fabric.break_glass_erasure(text: "12345", marker: marker)
  fabric.break_glass_erase_stored(runs, support.id("numeric"), erasure)
  |> should.equal(Ok(2))
  let saved = entry(runs, "numeric")
  string.contains(saved.record, "12345") |> should.be_false
  let assert Ok(state) = record.decode(saved.record)
  state.transcript |> should.equal(lookup(marker))
}

pub fn a_model_failure_s_detail_is_erased_test() -> Nil {
  let runs = support.store()
  let failure =
    model.error(model.Rejected, "provider echoed: " <> secret)
    |> model.with_retry_after(duration.seconds(3))
  stored(
    runs,
    "failed",
    [model.UserMessage("nada aqui")],
    "{}",
    controller.Ended(run.Failed(run.ModelFailed(failure))),
  )
  fabric.break_glass_erase_stored(runs, support.id("failed"), erasure())
  |> should.equal(Ok(1))
  let saved = entry(runs, "failed")
  holds(saved.record, secret) |> should.be_false
  let assert Ok(state) = record.decode(saved.record)
  let assert controller.Ended(run.Failed(run.ModelFailed(kept))) = state.phase
  model.error_kind(kept) |> should.equal(model.Rejected)
  model.error_detail(kept) |> should.equal("provider echoed: " <> marker)
  model.retry_after(kept) |> should.equal(Some(duration.seconds(3)))
}

pub fn a_marker_that_could_rebuild_the_text_is_refused_test() -> Nil {
  // The marker would join the text's start or end to what surrounds it.
  fabric.break_glass_erasure(text: "ab", marker: "b") |> should.be_error
  fabric.break_glass_erasure(text: "ab", marker: "b]") |> should.be_error
  fabric.break_glass_erasure(text: "ab", marker: "[a") |> should.be_error
  // The marker sits inside the text.
  fabric.break_glass_erasure(text: "xmy", marker: "m") |> should.be_error
  let assert Ok(_) =
    fabric.break_glass_erasure(text: "ab", marker: "[removido]")
  Nil
}

pub fn an_empty_marker_leaves_no_rebuilt_match_test() -> Nil {
  let runs = support.store()
  stored(runs, "joined", [model.UserMessage("aabb")], "{}", ended("done"))
  let assert Ok(erasure) = fabric.break_glass_erasure(text: "ab", marker: "")
  // Removing the inner match joins its neighbours into another.
  fabric.break_glass_erase_stored(runs, support.id("joined"), erasure)
  |> should.equal(Ok(2))
  let assert Ok(state) = record.decode(entry(runs, "joined").record)
  state.transcript |> should.equal([model.UserMessage("")])
}
