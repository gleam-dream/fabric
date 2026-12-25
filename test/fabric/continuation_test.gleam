//// A conversation continued from a run's final view (ADR 0034), through the
//// public API: the history a run with a view returns, a later run that
//// recalls from the earlier record, retention, handover and recovery.

import fabric
import fabric/agent
import fabric/history
import fabric/input
import fabric/model.{
  type Message, AssistantMessage, AssistantTurn, CondensedMessage,
  ElidedResultMessage, FinalAnswer, Retained, ToolRequest, ToolResultMessage,
  UserMessage,
}
import fabric/policy
import fabric/run
import fabric/store
import fabric/support
import fabric/support/probe
import fabric/support/restart
import fabric/tool
import fabric/view
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should
import json/blueprint/codec

// --- fixtures ------------------------------------------------------------------

const alpha = "alpha's exact bytes\n  with \"quotes\" and 雪"

const beta = "beta, read and condensed"

fn fetch_tool() -> tool.Tool(Nil) {
  tool.define(
    "fetch",
    "Fetches a document.",
    {
      use <- codec.record
      use path <- codec.field("path", codec.string(), get: fn(path) { path })
      codec.build(path)
    },
    codec.string(),
  )
  |> tool.bind(
    fn(_, _, path) {
      case path {
        "a" -> Ok(alpha)
        _ -> Ok(beta)
      }
    },
    fn(_: Nil) { tool.Explain("failed") },
  )
}

fn pay_tool() -> tool.Tool(Nil) {
  tool.define("pay", "Pays.", codec.string(), codec.string())
  |> tool.bind(fn(_, _, _) { Ok("paid") }, fn(_: Nil) { tool.Explain("") })
}

fn calling(id: String, name: String, arguments: String) -> model.Reply {
  ToolRequest(
    AssistantTurn(
      "",
      [model.tool_call(id:, name:, arguments_json: arguments)],
      None,
    ),
    None,
  )
}

fn quiet(spec) {
  spec |> agent.with_view(100_000) |> agent.with_status_line(fn(_) { "" })
}

/// An agent whose runs continue one conversation, each a root run of its
/// own, so it may recall from every run of the store.
fn view_agent(model: model.Model) -> agent.Agent(Nil, String) {
  agent.new("talker", model, [fetch_tool(), pay_tool()], hand_over_pay)
  |> quiet
  |> agent.with_recall_scope(fn(_, _) { True })
  |> support.agent
}

fn hand_over_pay(_: Nil, action: policy.Action) {
  case action.name {
    "pay" -> Ok(policy.HandOver("a person pays"))
    _ -> Ok(policy.Allow)
  }
}

/// Run 1: fetches a and b, elides a's result, condenses b's exchange and
/// the elision into a summary, and answers.
fn first_model() -> model.Model {
  model.new(fn(request: model.Request) {
    Ok(case request.turn {
      1 -> calling("c1", "fetch", "{\"path\":\"a\"}")
      2 -> calling("c2", "fetch", "{\"path\":\"b\"}")
      3 -> calling("c3", view.elide_tool, "{\"handles\":[\"x1.1\"]}")
      4 ->
        calling(
          "c4",
          view.condense_tool,
          "{\"from\":\"x2\",\"to\":\"x3\",\"summary\":\"fetched b\"}",
        )
      _ -> FinalAnswer("done one", None)
    })
  })
}

/// Run 2: recalls a's result (a stub) and b's (inside a condensation),
/// both kept by run 1's record, then answers. Each request goes to `seen`.
fn second_model(seen: Subject(List(Message))) -> model.Model {
  model.new(fn(request: model.Request) {
    process.send(seen, request.messages)
    Ok(case request.turn {
      1 -> calling("d1", view.recall_tool, "{\"handle\":\"x1.1\"}")
      2 -> calling("d2", view.recall_tool, "{\"handle\":\"x2.1\"}")
      _ -> FinalAnswer("done two", None)
    })
  })
}

fn tokens(text: String) -> Int {
  { string.byte_size(text) + 3 } / 4
}

fn finish(run: fabric.Run(Nil, String)) -> run.Status(String) {
  let assert Ok(status) = fabric.await(run, within: duration.seconds(5))
  status
}

fn start(
  store: store.Store,
  agent: agent.Agent(Nil, String),
  input: input.Input,
) -> fabric.Run(Nil, String) {
  let assert Ok(run) =
    fabric.start_with_input(
      store,
      agent,
      id: run.new_id(),
      context: Nil,
      input:,
      correlation: None,
    )
  run
}

/// Runs run 1 in `store` and returns its id and the history it hands on.
fn first_run(store: store.Store) -> #(run.RunId, List(Message)) {
  let run = start(store, view_agent(first_model()), input.prompt("read a, b"))
  finish(run) |> should.equal(run.Finished(run.Completed("done one")))
  let assert Ok(messages) = fabric.generated_messages(run)
  #(fabric.id(run), messages)
}

fn receive(seen: Subject(List(Message))) -> List(Message) {
  let assert Ok(messages) = process.receive(seen, 5000)
  messages
}

fn content_of(messages: List(Message), id: String) -> String {
  let assert Ok(content) =
    list.find_map(messages, fn(message) {
      case message {
        ToolResultMessage(call_id, content, []) if call_id == id -> Ok(content)
        _ -> Error(Nil)
      }
    })
  content
}

/// The text after a result's label line.
fn body(content: String) -> String {
  let assert Ok(#(_, rest)) = string.split_once(content, "\n")
  rest
}

fn call(id: String, name: String, arguments: String) -> Message {
  AssistantMessage(AssistantTurn(
    "",
    [model.tool_call(id:, name:, arguments_json: arguments)],
    None,
  ))
}

// --- continuing from the final view --------------------------------------------

pub fn a_run_with_a_view_hands_on_its_final_view_test() {
  let store = support.store()
  let #(first, messages) = first_run(store)
  let kept = fn(exchange, tokens) {
    Retained(run: first, exchange:, result: 1, tokens:)
  }
  messages
  |> should.equal([
    UserMessage("read a, b"),
    call("c1", "fetch", "{\"path\":\"a\"}"),
    ElidedResultMessage("c1", kept(1, tokens(alpha))),
    // The condensed exchanges are gone: the condense call's result names
    // the results they held.
    call(
      "c4",
      view.condense_tool,
      "{\"from\":\"x2\",\"to\":\"x3\",\"summary\":\"fetched b\"}",
    ),
    CondensedMessage("c4", "fetched b", [
      kept(2, tokens(beta)),
      kept(3, tokens("elided x1.1")),
    ]),
    AssistantMessage(AssistantTurn("done one", [], None)),
  ])
  // The snapshot keeps the whole record beside the view.
  let assert Ok(run) = fabric.open(store, view_agent(first_model()), Nil, first)
  let assert Ok(snapshot) = fabric.snapshot(run)
  snapshot.view |> should.equal(Some(messages))
  list.length(snapshot.transcript) |> should.equal(10)
  // The history survives the application's storage.
  let assert Ok(stored) = codec.encode_json(history.codec(), messages)
  codec.decode_json(history.codec(), stored) |> should.equal(Ok(messages))
}

pub fn a_later_run_recalls_the_exact_bytes_from_the_earlier_record_test() {
  let store = support.store()
  let #(_, messages) = first_run(store)
  let seen = process.new_subject()
  let assert Ok(next) = input.new(messages, "what did a say?")
  let second = start(store, view_agent(second_model(seen)), next)
  finish(second) |> should.equal(run.Finished(run.Completed("done two")))

  let first_request = receive(seen)
  content_of(first_request, "c1")
  |> string.ends_with(
    "elided; view_recall {\"handle\": \"x1.1\"} brings it back",
  )
  |> should.be_true
  content_of(first_request, "c4")
  |> body
  |> should.equal("[x2 condensed, x2.1–x2.2 recallable] fetched b")

  let _ = receive(seen)
  let last = receive(seen)
  content_of(last, "d1") |> body |> should.equal(alpha)
  content_of(last, "d2") |> body |> should.equal(beta)

  // Each recall's action holds what it read, so the view of run 2 is a
  // function of run 2's record.
  let assert Ok(snapshot) = fabric.snapshot(second)
  list.map(snapshot.actions, fn(action) { action.state })
  |> should.equal([
    run.Succeeded(json.to_string(json.string(alpha)), []),
    run.Succeeded(json.to_string(json.string(beta)), []),
  ])
  // Run 2 hands on its whole view: run 1's stubs keep naming run 1, and the
  // recalled content is ordinary results.
  let assert Ok(after) = fabric.generated_messages(second)
  list.take(after, 4) |> should.equal(list.take(messages, 4))
  content_of(after, "d1") |> should.equal(alpha)
}

pub fn a_recall_after_the_earlier_record_is_pruned_is_no_longer_retained_test() {
  let dir = restart.temp_dir()
  let store = support.directory(dir)
  let #(first, messages) = first_run(store)
  // A pruner deletes run 1's record.
  restart.remove_dir(dir <> "/" <> run.id_to_string(first))
  let seen = process.new_subject()
  let assert Ok(next) = input.new(messages, "what did a say?")
  let second = start(store, view_agent(second_model(seen)), next)
  finish(second) |> should.equal(run.Finished(run.Completed("done two")))
  let _ = receive(seen)
  let _ = receive(seen)
  let last = receive(seen)
  content_of(last, "d1")
  |> body
  |> should.equal(
    "no longer retained: the store no longer holds the record of run "
    <> run.id_to_string(first)
    <> ", which kept this content",
  )
  restart.remove_dir(dir)
}

pub fn an_agent_without_a_view_hands_on_only_what_it_generated_test() {
  let store = support.store()
  let #(_, messages) = first_run(store)
  let seen = process.new_subject()
  let plain =
    agent.new(
      "plain",
      model.new(fn(request: model.Request) {
        process.send(seen, request.messages)
        Ok(FinalAnswer("plain answer", None))
      }),
      [fetch_tool()],
      policy.always_allow(),
    )
    |> support.agent
  let assert Ok(next) = input.new(messages, "and now?")
  let run = start(store, plain, next)
  finish(run) |> should.equal(run.Finished(run.Completed("plain answer")))
  fabric.generated_messages(run)
  |> should.equal(
    Ok([AssistantMessage(AssistantTurn("plain answer", [], None))]),
  )
  // Its model receives the carried history as it is.
  receive(seen)
  |> should.equal(list.append(messages, [UserMessage("and now?")]))
  let assert Ok(snapshot) = fabric.snapshot(run)
  snapshot.view |> should.equal(None)
}

pub fn a_writer_before_version_11_refuses_view_history_test() {
  let store = support.store()
  let #(_, messages) = first_run(store)
  let assert Ok(old) =
    store.with_record_version(
      store.in_memory(process.new_name("old-writer")),
      10,
    )
  let old = support.started(old)
  let assert Ok(next) = input.new(messages, "and now?")
  fabric.start_with_input(
    old,
    view_agent(first_model()),
    id: run.new_id(),
    context: Nil,
    input: next,
    correlation: None,
  )
  |> should.equal(Error(fabric.HistoryUnsupported))
}

// --- handover ------------------------------------------------------------------

pub fn the_handover_history_of_a_run_with_a_view_is_its_final_view_test() {
  let store = support.store()
  let paying =
    model.new(fn(request: model.Request) {
      Ok(case request.turn {
        1 -> calling("c1", "fetch", "{\"path\":\"a\"}")
        2 -> calling("c2", view.elide_tool, "{\"handles\":[\"x1\"]}")
        _ -> calling("c3", "pay", "\"bob\"")
      })
    })
  let run = start(store, view_agent(paying), input.prompt("pay bob"))
  let assert run.Finished(run.HandedOver(..)) = finish(run)
  let assert Ok(snapshot) = fabric.snapshot(run)
  let assert Ok(history) =
    fabric.handover_history(snapshot, result: "\"paid by a person\"")
  history
  |> should.equal([
    UserMessage("pay bob"),
    call("c1", "fetch", "{\"path\":\"a\"}"),
    ElidedResultMessage(
      "c1",
      Retained(
        run: fabric.id(run),
        exchange: 1,
        result: 1,
        tokens: tokens(alpha),
      ),
    ),
    call("c2", view.elide_tool, "{\"handles\":[\"x1\"]}"),
    ToolResultMessage("c2", "elided x1", []),
    call("c3", "pay", "\"bob\""),
    ToolResultMessage("c3", "paid by a person", []),
  ])

  // The follow-on run continues from it and can recall the elided read.
  let seen = process.new_subject()
  let recalling =
    model.new(fn(request: model.Request) {
      process.send(seen, request.messages)
      Ok(case request.turn {
        1 -> calling("d1", view.recall_tool, "{\"handle\":\"x1.1\"}")
        _ -> FinalAnswer("done", None)
      })
    })
  let assert Ok(continuing) = input.continuation(history)
  let follow_on = start(store, view_agent(recalling), continuing)
  finish(follow_on) |> should.equal(run.Finished(run.Completed("done")))
  let _ = receive(seen)
  content_of(receive(seen), "d1") |> body |> should.equal(alpha)
}

// --- recovery ------------------------------------------------------------------

/// Run 2 recalls from run 1 and loses its runner during its next model
/// call. Run 1's record is pruned before recovery: the recovered run's
/// model receives the same view, recalled content included, from run 2's
/// record alone.
pub fn recovery_of_a_continued_run_restores_the_same_view_test() {
  let dir = restart.temp_dir()
  let gate = probe.new()
  let seen = process.new_subject()
  let #(owner, #(old, first, id)) =
    restart.owned(fn() {
      let store = support.directory(dir)
      let #(first, messages) = first_run(store)
      let blocking =
        model.new(fn(request: model.Request) {
          case request.turn {
            1 -> Ok(calling("d1", view.recall_tool, "{\"handle\":\"x1.1\"}"))
            _ -> {
              process.send(seen, request.messages)
              probe.gate(gate, "model")
              Ok(FinalAnswer("never committed", None))
            }
          }
        })
      let assert Ok(next) = input.new(messages, "what did a say?")
      let second = start(store, view_agent(blocking), next)
      #(store, first, fabric.id(second))
    })
  let _ = probe.arrival(gate)
  let before = receive(seen)
  content_of(before, "d1") |> body |> should.equal(alpha)
  let runner = restart.runner(old, id)
  restart.crash(owner, old)
  case runner {
    Ok(pid) -> restart.gone(pid)
    Error(Nil) -> Nil
  }
  restart.remove_dir(dir <> "/" <> run.id_to_string(first))

  let answering =
    model.new(fn(request: model.Request) {
      process.send(seen, request.messages)
      Ok(FinalAnswer("done", None))
    })
  let assert Ok(run) =
    fabric.recover(support.directory(dir), view_agent(answering), Nil, id)
  finish(run) |> should.equal(run.Finished(run.Completed("done")))
  receive(seen) |> should.equal(before)
  let assert Ok(snapshot) = fabric.snapshot(run)
  list.length(snapshot.actions) |> should.equal(1)
  restart.remove_dir(dir)
}

// --- the recall scope ----------------------------------------------------------

/// A stub forged to name a run the recalling run may not read: run 1 of
/// another family, and a run the store does not hold. Each recall answers
/// the same, so the answer says nothing about which runs exist.
fn forged(target: run.RunId) -> input.Input {
  let assert Ok(next) =
    input.new(
      [
        UserMessage("earlier"),
        call("c1", "fetch", "{\"path\":\"a\"}"),
        ElidedResultMessage(
          "c1",
          Retained(run: target, exchange: 1, result: 1, tokens: 3),
        ),
      ],
      "what did a say?",
    )
  next
}

fn recalled(
  store: store.Store,
  spec: fn(model.Model) -> agent.Agent(Nil, String),
  target: run.RunId,
) -> String {
  let seen = process.new_subject()
  let recalling =
    model.new(fn(request: model.Request) {
      process.send(seen, request.messages)
      Ok(case request.turn {
        1 -> calling("d1", view.recall_tool, "{\"handle\":\"x1.1\"}")
        _ -> FinalAnswer("done", None)
      })
    })
  let run = start(store, spec(recalling), forged(target))
  finish(run) |> should.equal(run.Finished(run.Completed("done")))
  let _ = receive(seen)
  content_of(receive(seen), "d1") |> body
}

fn not_available(target: run.RunId) -> String {
  "not available: run "
  <> run.id_to_string(target)
  <> " is outside the runs this run may recall from"
}

pub fn without_a_scope_a_run_recalls_only_from_its_family_test() {
  let store = support.store()
  let #(first, _) = first_run(store)
  let assert Ok(absent) = run.parse_id("run-absent")
  let family_only = fn(model) {
    agent.new("talker", model, [fetch_tool(), pay_tool()], hand_over_pay)
    |> quiet
    |> support.agent
  }
  recalled(store, family_only, first) |> should.equal(not_available(first))
  recalled(store, family_only, absent) |> should.equal(not_available(absent))
}

/// Without a scope a run still recalls from another run of its family: a
/// parent whose history names its own sub-agent's result reads it from the
/// sub-agent's record once that run exists.
pub fn without_a_scope_a_run_recalls_from_another_run_of_its_family_test() {
  let store = support.store()
  let parent = run.new_id()
  let child = support.child_id(parent, 1, "s1")
  let research =
    tool.define("research", "Researches.", codec.string(), codec.string())
  let researcher =
    agent.new(
      "researcher",
      model.new(fn(request: model.Request) {
        Ok(case request.turn {
          1 -> calling("c1", "fetch", "{\"path\":\"a\"}")
          _ -> FinalAnswer("researched", None)
        })
      }),
      [fetch_tool()],
      policy.always_allow(),
    )
    |> support.agent
  let seen = process.new_subject()
  let delegating =
    model.new(fn(request: model.Request) {
      process.send(seen, request.messages)
      Ok(case request.turn {
        1 -> calling("s1", "research", "\"a\"")
        2 -> calling("d1", view.recall_tool, "{\"handle\":\"x1.1\"}")
        _ -> FinalAnswer("done", None)
      })
    })
  let family_only =
    agent.new("talker", delegating, [fetch_tool()], policy.always_allow())
    |> quiet
    |> agent.with_sub_agent(research, to: researcher, prompt: fn(x) { x })
    |> support.agent
  let assert Ok(run) =
    fabric.start_with_input(
      store,
      family_only,
      id: parent,
      context: Nil,
      input: forged(child),
      correlation: None,
    )
  finish(run) |> should.equal(run.Finished(run.Completed("done")))
  let _ = receive(seen)
  let _ = receive(seen)
  content_of(receive(seen), "d1") |> body |> should.equal(alpha)
}

/// A record the store holds but cannot read, corrupt or of a version this
/// release does not read, answers as a missing run does: a forged stub
/// learns nothing of a run outside its family.
pub fn an_unreadable_run_outside_the_family_is_not_available_test() {
  let family_only = fn(model) {
    agent.new("talker", model, [fetch_tool(), pay_tool()], hand_over_pay)
    |> quiet
    |> support.agent
  }
  list.each(
    [
      "{\"format\":\"fabric.run\",\"version\":1,\"run\":",
      "{\"format\":\"fabric.run\",\"version\":99}",
    ],
    fn(unreadable) {
      let dir = restart.temp_dir()
      let store = support.directory(dir)
      let #(first, _) = first_run(store)
      let assert Ok(Nil) =
        restart.write_file(
          dir <> "/" <> run.id_to_string(first) <> "/99999999999999999999.json",
          unreadable,
        )
      recalled(store, family_only, first) |> should.equal(not_available(first))
      restart.remove_dir(dir)
    },
  )
}

pub fn a_scope_decides_which_runs_a_recall_reads_test() {
  let store = support.store()
  let #(first, _) = first_run(store)
  let assert Ok(absent) = run.parse_id("run-absent")
  let only = fn(allowed: run.RunId) {
    fn(model) {
      agent.new("talker", model, [fetch_tool(), pay_tool()], hand_over_pay)
      |> quiet
      |> agent.with_recall_scope(fn(_, target) { target == allowed })
      |> support.agent
    }
  }
  recalled(store, only(first), first) |> should.equal(alpha)
  recalled(store, only(absent), first) |> should.equal(not_available(first))
  recalled(store, only(first), absent) |> should.equal(not_available(absent))
}

pub fn a_recall_scope_needs_a_view_test() {
  let model = model.new(fn(_) { Ok(FinalAnswer("x", None)) })
  support.build(
    agent.new("a", model, [], policy.always_allow())
    |> agent.with_recall_scope(fn(_, _) { True }),
  )
  |> should.equal(Error([agent.RecallScopeWithoutView]))
}

/// A recall whose task stops without a result, here a scope that crashes
/// on every attempt, fails: a view tool reads at most, so it is never
/// uncertain.
pub fn a_recall_that_keeps_crashing_fails_test() {
  let store = support.store()
  let #(first, _) = first_run(store)
  let crashing = fn(model) {
    agent.new("talker", model, [fetch_tool(), pay_tool()], hand_over_pay)
    |> quiet
    |> agent.with_recall_scope(fn(_, _) { panic as "scope broke" })
    |> support.agent
  }
  let seen = process.new_subject()
  let recalling =
    model.new(fn(request: model.Request) {
      process.send(seen, request.messages)
      Ok(case request.turn {
        1 -> calling("d1", view.recall_tool, "{\"handle\":\"x1.1\"}")
        _ -> FinalAnswer("done", None)
      })
    })
  let run = start(store, crashing(recalling), forged(first))
  finish(run) |> should.equal(run.Finished(run.Completed("done")))
  let assert Ok(snapshot) = fabric.snapshot(run)
  let assert [run.ActionRecord(state: run.ToolFailed(_), replays: 2, ..)] =
    snapshot.actions
}
