//// A read tool (`tool.read`): one run reads one world. A repeated read is
//// answered from the run's record without running the body, identical
//// reads of one model turn run the body once, and every call still passes
//// the policy. A failed read is not remembered, a tool bound with `bind`
//// runs on every call, and a sub-agent's run keeps its own reads.

import fabric
import fabric/agent
import fabric/model.{type ToolCall}
import fabric/policy
import fabric/run.{ActionId, Requirement}
import fabric/support
import fabric/support/probe.{type Probe}
import fabric/support/restart
import fabric/support/scripted
import fabric/telemetry as o
import fabric/testing
import fabric/tool
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should
import json/blueprint/codec
import sinal

// --- the application -----------------------------------------------------------

pub type Query {
  Query(account: String, day: Int)
}

fn balance_definition() -> tool.Definition(Query, String) {
  tool.define(
    "balance",
    "Reads an account's balance on a day.",
    {
      use <- codec.record
      use account <- codec.field("account", codec.string(), get: fn(q: Query) {
        q.account
      })
      use day <- codec.field("day", codec.int(), get: fn(q: Query) { q.day })
      codec.build(fn(row) { Query(account: account(row), day: day(row)) })
    },
    codec.string(),
  )
}

/// A read of a source that changes on every read: the n-th read of
/// `account` returns `account@n`. Reads listed in `failing` (by their
/// number) fail.
fn balance(probe: Probe, failing: List(Int)) -> tool.Tool(Nil) {
  tool.read(balance_definition(), fn(_, _call, query: Query) {
    let n = probe.tick(probe, "read")
    case list.contains(failing, n) {
      True -> Error("the ledger is down")
      False -> Ok(query.account <> "@" <> int.to_string(n))
    }
  })
}

/// The same tool bound with `bind`, replayable: a call that changes
/// something, which runs on every call.
fn transfer(probe: Probe) -> tool.Tool(Nil) {
  tool.define(
    "balance",
    "Moves an account's balance.",
    balance_definition() |> tool.input_codec,
    codec.string(),
  )
  |> tool.bind(
    fn(_, _call, query: Query) -> Result(String, Nil) {
      Ok(query.account <> "@" <> int.to_string(probe.tick(probe, "read")))
    },
    fn(_) { tool.Explain("failed") },
  )
  |> tool.with_replay(3)
}

fn read(id: String, account: String, day: Int) -> ToolCall {
  let assert Ok(call) =
    testing.call(balance_definition(), id, Query(account:, day:))
  call
}

/// `read` with its keys in the other order and spaced.
fn read_reordered(id: String, account: String, day: Int) -> ToolCall {
  scripted.call(
    id,
    "balance",
    "{ \"day\": "
      <> int.to_string(day)
      <> ", \"account\": \""
      <> account
      <> "\" }",
  )
}

/// Requests `turns` in order, one batch a turn, then answers.
fn turns(script: List(List(ToolCall))) -> model.Model {
  model.new(fn(request: model.Request) {
    case list.drop(script, request.turn - 1) {
      [calls, ..] ->
        Ok(model.ToolRequest(
          model.AssistantTurn("", calls, None),
          Some(model.Usage(10, 5, None, None, None)),
        ))
      [] ->
        Ok(model.FinalAnswer("done", Some(model.Usage(20, 5, None, None, None))))
    }
  })
}

fn desk(
  model: model.Model,
  tools: List(tool.Tool(Nil)),
  policy: policy.Policy(Nil),
) -> agent.Agent(Nil, String) {
  agent.new("desk", model, tools, policy) |> support.agent
}

fn finished(desk: agent.Agent(Nil, String)) -> run.Snapshot(String) {
  let handle = start(desk)
  let assert Ok(run.Finished(run.Completed(_))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  snapshot
}

fn start(desk: agent.Agent(Nil, String)) -> fabric.Run(Nil, String) {
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "read",
      correlation: None,
    )
  handle
}

/// Each action as (call id, state, recalled from).
fn outcomes(
  snapshot: run.Snapshot(String),
) -> List(#(String, run.ActionState, Option(run.ActionId))) {
  list.map(snapshot.actions, fn(action) {
    #(action.id.call_id, action.state, action.recalled_from)
  })
}

fn content(text: String) -> run.ActionState {
  run.Succeeded("\"" <> text <> "\"", [])
}

// --- recall --------------------------------------------------------------------

/// The second read of the same account and day gets the first one's result,
/// though the source has changed since: its body does not run. Recalling
/// spends no model turn and no tokens, and records no reply of its own.
pub fn a_repeated_read_is_answered_from_the_record_test() {
  let probe = probe.new()
  let snapshot =
    finished(desk(
      turns([[read("r1", "acme", 1)], [read_reordered("r2", "acme", 1)]]),
      [balance(probe, [])],
      policy.always_allow(),
    ))
  probe.count(probe, "read") |> should.equal(1)
  outcomes(snapshot)
  |> should.equal([
    #("r1", content("acme@1"), None),
    #("r2", content("acme@1"), Some(ActionId(1, "r1"))),
  ])
  snapshot.turns_used |> should.equal(3)
  snapshot.usage |> should.equal(run.TokenUsage(40, 15, 0, None, None, None))
  let assert run.AllKept(replies) = snapshot.model_calls
  list.map(replies, fn(reply) { reply.turn }) |> should.equal([1, 2, 3])
}

/// The turn budget counts model attempts only: a run whose reads are
/// recalled fits the same budget as one whose reads all run.
pub fn a_recalled_read_spends_no_turn_test() {
  let probe = probe.new()
  let handle =
    start(
      agent.new(
        "desk",
        turns([[read("r1", "acme", 1)], [read("r2", "acme", 1)]]),
        [balance(probe, [])],
        policy.always_allow(),
      )
      |> agent.with_max_turns(3)
      |> support.agent,
    )
  fabric.await(handle, within: duration.seconds(5))
  |> should.equal(Ok(run.Finished(run.Completed("done"))))
}

/// A failed read is not remembered: the next identical read runs its body,
/// and the read after that recalls the success.
pub fn a_failed_read_runs_again_and_its_success_is_recalled_test() {
  let probe = probe.new()
  let snapshot =
    finished(desk(
      turns([
        [read("r1", "acme", 1)],
        [read("r2", "acme", 1)],
        [read("r3", "acme", 1)],
      ]),
      [balance(probe, [1])],
      policy.always_allow(),
    ))
  probe.count(probe, "read") |> should.equal(2)
  outcomes(snapshot)
  |> should.equal([
    #("r1", run.ToolFailed("{\"error\":\"the ledger is down\"}"), None),
    #("r2", content("acme@2"), None),
    #("r3", content("acme@2"), Some(ActionId(2, "r2"))),
  ])
}

/// Identical reads of one turn, whatever the order of their keys, run the
/// body once and get the same result; a read of another day runs its own.
pub fn identical_reads_of_one_turn_run_once_test() {
  let probe = probe.new()
  let snapshot =
    finished(desk(
      turns([
        [
          read("r1", "acme", 1),
          read_reordered("r2", "acme", 1),
          read("r3", "acme", 2),
          read("r4", "acme", 1),
        ],
      ]),
      [balance(probe, [])],
      policy.always_allow(),
    ))
  probe.count(probe, "read") |> should.equal(2)
  let assert [
    #("r1", first, None),
    #("r2", second, Some(ActionId(1, "r1"))),
    #("r3", other, None),
    #("r4", fourth, Some(ActionId(1, "r1"))),
  ] = outcomes(snapshot)
  second |> should.equal(first)
  fourth |> should.equal(first)
  { other != first } |> should.be_true
}

/// A failure of the one body is every identical call's result in that
/// turn.
pub fn identical_reads_of_one_turn_share_a_failure_test() {
  let probe = probe.new()
  let snapshot =
    finished(desk(
      turns([[read("r1", "acme", 1), read("r2", "acme", 1)]]),
      [balance(probe, [1])],
      policy.always_allow(),
    ))
  probe.count(probe, "read") |> should.equal(1)
  let failed = run.ToolFailed("{\"error\":\"the ledger is down\"}")
  outcomes(snapshot)
  |> should.equal([
    #("r1", failed, None),
    #("r2", failed, Some(ActionId(1, "r1"))),
  ])
}

/// A tool bound with `bind` runs on every call, in one turn and across
/// turns, even replayable and with equal arguments.
pub fn a_tool_that_is_not_a_read_runs_on_every_call_test() {
  let probe = probe.new()
  let snapshot =
    finished(desk(
      turns([
        [read("e1", "acme", 1), read("e2", "acme", 1)],
        [read("e3", "acme", 1)],
      ]),
      [transfer(probe)],
      policy.always_allow(),
    ))
  probe.count(probe, "read") |> should.equal(3)
  list.all(snapshot.actions, fn(action) { action.recalled_from == None })
  |> should.be_true
}

// --- the policy ----------------------------------------------------------------

/// The policy decides a recalled call: a denial is its result, and the
/// body does not run.
pub fn the_policy_denies_a_repeated_read_test() {
  let probe = probe.new()
  let snapshot =
    finished(
      desk(
        turns([[read("r1", "acme", 1)], [read("r2", "acme", 1)]]),
        [balance(probe, [])],
        fn(_, action: policy.Action) {
          case support.action_id(action).turn {
            1 -> Ok(policy.Allow)
            _ -> Ok(policy.Deny("once is enough"))
          }
        },
      ),
    )
  probe.count(probe, "read") |> should.equal(1)
  outcomes(snapshot)
  |> should.equal([
    #("r1", content("acme@1"), None),
    #("r2", run.Denied("once is enough"), None),
  ])
}

/// An approval the policy requires is asked for before a read is recalled;
/// once approved, the read is answered from the record.
pub fn a_repeated_read_waits_for_its_approval_test() {
  let probe = probe.new()
  let handle =
    start(
      desk(
        turns([[read("r1", "acme", 1)], [read("r2", "acme", 1)]]),
        [balance(probe, [])],
        fn(_, action: policy.Action) {
          case support.action_id(action).turn {
            1 -> Ok(policy.Allow)
            _ -> Ok(policy.RequireApproval(Requirement("second-look", 1)))
          }
        },
      ),
    )
  let assert Ok(run.Suspended([pending], [])) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(_) =
    fabric.approve(
      handle,
      pending.reference,
      proof: support.proof(pending.reference, support.reviewer("alice")),
      context: Nil,
    )
  let assert Ok(run.Finished(run.Completed(_))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  probe.count(probe, "read") |> should.equal(1)
  let assert [_, second] = snapshot.actions
  second.state |> should.equal(content("acme@1"))
  second.recalled_from |> should.equal(Some(ActionId(1, "r1")))
  list.length(second.approvals) |> should.equal(1)
}

// --- scope ---------------------------------------------------------------------

pub type Topic {
  Topic(topic: String)
}

fn research() -> tool.Definition(Topic, String) {
  tool.define(
    "research",
    "Delegate a lookup.",
    {
      use <- codec.record
      use topic <- codec.field("topic", codec.string(), get: fn(t: Topic) {
        t.topic
      })
      codec.build(fn(row) { Topic(topic(row)) })
    },
    {
      use <- codec.record
      use summary <- codec.field("summary", codec.string(), get: fn(s) { s })
      codec.build(summary)
    },
  )
}

fn delegation(id: String) -> ToolCall {
  let assert Ok(call) = testing.call(research(), id, Topic("acme"))
  call
}

/// A researcher that reads `acme` on day 1 and answers with what it read.
fn researcher(probe: Probe) -> agent.Agent(Nil, String) {
  agent.new(
    "researcher",
    model.new(fn(request: model.Request) {
      case scripted.results(request.messages) {
        [] ->
          Ok(model.ToolRequest(
            model.AssistantTurn("", [read("c1", "acme", 1)], None),
            None,
          ))
        seen -> Ok(model.FinalAnswer(string.join(seen, ","), None))
      }
    }),
    [balance(probe, [])],
    policy.always_allow(),
  )
  |> support.agent
}

fn delegating(
  probe: Probe,
  script: List(List(ToolCall)),
) -> agent.Agent(Nil, String) {
  agent.new("desk", turns(script), [balance(probe, [])], policy.always_allow())
  |> agent.with_sub_agent(
    research(),
    to: researcher(probe),
    prompt: fn(topic: Topic) { topic.topic },
  )
  |> support.agent
}

/// A sub-agent's read is not answered from its parent's reads: the child
/// run reads for itself.
pub fn a_sub_agent_does_not_recall_its_parents_reads_test() {
  let probe = probe.new()
  let snapshot =
    finished(delegating(probe, [[read("r1", "acme", 1)], [delegation("d")]]))
  probe.count(probe, "read") |> should.equal(2)
  list.all(snapshot.actions, fn(action) { action.recalled_from == None })
  |> should.be_true
}

/// Nor is a parent's read answered from its sub-agent's: the parent reads
/// for itself, and recalls only its own read afterwards.
pub fn a_parent_does_not_recall_its_sub_agents_reads_test() {
  let probe = probe.new()
  let snapshot =
    finished(
      delegating(probe, [
        [delegation("d")],
        [read("r1", "acme", 1)],
        [read("r2", "acme", 1)],
      ]),
    )
  probe.count(probe, "read") |> should.equal(2)
  let assert [_, #("r1", own, None), #("r2", recalled, Some(from))] =
    outcomes(snapshot)
  own |> should.equal(content("acme@2"))
  recalled |> should.equal(own)
  from |> should.equal(ActionId(2, "r1"))
}

// --- recovery ------------------------------------------------------------------

/// A runner lost after a read's result was committed and before the next
/// turn's reply: the recovered run answers the repeated read from the
/// record, as the uninterrupted run would have.
pub fn a_recovered_run_recalls_from_the_record_test() {
  let dir = restart.temp_dir()
  let probe = probe.new()
  let model =
    model.new(fn(request: model.Request) {
      case scripted.results(request.messages) {
        [] ->
          Ok(model.ToolRequest(
            model.AssistantTurn("", [read("r1", "acme", 1)], None),
            None,
          ))
        [_] -> {
          case probe.count(probe, "held") {
            0 -> {
              probe.record(probe, "held")
              probe.gate(probe, "model")
            }
            _ -> Nil
          }
          Ok(model.ToolRequest(
            model.AssistantTurn("", [read_reordered("r2", "acme", 1)], None),
            None,
          ))
        }
        _ -> Ok(model.FinalAnswer("done", None))
      }
    })
  let reader = desk(model, [balance(probe, [])], policy.always_allow())
  let #(owner, #(runs, handle)) =
    restart.owned(fn() {
      let runs = support.directory(dir)
      let assert Ok(handle) =
        fabric.start(
          runs,
          reader,
          id: run.new_id(),
          context: Nil,
          prompt: "read",
          correlation: None,
        )
      #(runs, handle)
    })
  let _held = probe.arrival(probe)
  restart.crash(owner, runs)
  let assert Ok(recovered) =
    fabric.recover(support.directory(dir), reader, Nil, fabric.id(handle))
  fabric.await(recovered, within: duration.seconds(5))
  |> should.equal(Ok(run.Finished(run.Completed("done"))))
  probe.count(probe, "read") |> should.equal(1)
  let assert Ok(snapshot) = fabric.snapshot(recovered)
  outcomes(snapshot)
  |> should.equal([
    #("r1", content("acme@1"), None),
    #("r2", content("acme@1"), Some(ActionId(1, "r1"))),
  ])
  restart.remove_dir(dir)
}

/// A read whose body crashed has no result: it starts again without
/// `with_replay`.
pub fn a_crashed_read_starts_again_test() {
  let probe = probe.new()
  let crashing =
    tool.read(balance_definition(), fn(_, _call, query: Query) {
      probe.record(probe, "read")
      case probe.count(probe, "read") {
        1 -> panic as "the read crashed"
        _ -> Ok(query.account)
      }
    })
  let snapshot =
    finished(desk(
      turns([[read("r1", "acme", 1)]]),
      [crashing],
      policy.always_allow(),
    ))
  probe.count(probe, "read") |> should.equal(2)
  let assert [action] = snapshot.actions
  action.replays |> should.equal(1)
}

// --- bounds and observation ----------------------------------------------------

/// The result limit bounds a body's result; a recalled result is the
/// recorded one, already within it.
pub fn a_recalled_result_is_the_recorded_one_within_the_limit_test() {
  let probe = probe.new()
  let handle =
    start(
      agent.new(
        "desk",
        turns([[read("r1", "acme", 1)], [read("r2", "acme", 1)]]),
        [balance(probe, [])],
        policy.always_allow(),
      )
      |> agent.with_max_result_bytes(string.byte_size("\"acme@1\""))
      |> support.agent,
    )
  let assert Ok(run.Finished(run.Completed(_))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  list.map(snapshot.actions, fn(action) { action.state })
  |> should.equal([content("acme@1"), content("acme@1")])
}

/// A recalled read runs no body, so it is neither dispatched nor settled:
/// the run emits the tool events of the one body that ran.
pub fn a_recalled_read_emits_no_tool_events_test() {
  let probe = probe.new()
  let seen = process.new_subject()
  let attachments = [
    sinal.observe(o.tool_dispatched(), fn(_, m: o.ToolDispatched) {
      process.send(seen, #("dispatched", m.action.run, m.action.call_id))
    }),
    sinal.observe(o.tool_settled(), fn(_, m: o.ToolSettled) {
      process.send(seen, #("settled", m.action.run, m.action.call_id))
    }),
  ]
  let handle =
    start(desk(
      turns([
        [read("r1", "acme", 1), read("r2", "acme", 1)],
        [read("r3", "acme", 1)],
      ]),
      [balance(probe, [])],
      policy.always_allow(),
    ))
  let assert Ok(run.Finished(_)) =
    fabric.await(handle, within: duration.seconds(5))
  list.each(attachments, fn(attachment) {
    let _ = sinal.detach(attachment)
    Nil
  })
  let id = run.id_to_string(fabric.id(handle))
  collect(seen, [])
  |> list.filter(fn(event) { event.1 == id })
  |> list.map(fn(event) { #(event.0, event.2) })
  |> should.equal([#("dispatched", "r1"), #("settled", "r1")])
}

fn collect(
  seen: process.Subject(#(String, String, String)),
  acc: List(#(String, String, String)),
) -> List(#(String, String, String)) {
  case process.receive(seen, 0) {
    Ok(event) -> collect(seen, [event, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}
