//// Reads called from a tool body (`tool.call_reads`): each passes the
//// policy, is recorded as a nested action under its caller, is answered
//// from the run's memo of reads, and runs within the agent's concurrency.

import fabric
import fabric/agent
import fabric/input
import fabric/model
import fabric/policy
import fabric/run
import fabric/store
import fabric/support
import fabric/support/codecs
import fabric/support/probe.{type Probe}
import fabric/support/restart
import fabric/support/scripted
import fabric/telemetry
import fabric/tool
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should
import json/blueprint/codec
import sinal

/// A read `balance` of an account, reporting each body run to `runs`.
fn balance(runs: Subject(String)) -> tool.Tool(context) {
  tool.define(
    "balance",
    "The balance of an account.",
    codecs.one_field("account", codec.string()),
    codec.int(),
  )
  |> tool.read(fn(_context, _call, account: String) {
    process.send(runs, account)
    case account {
      "broken" -> Error("no such account")
      _ -> Ok(string.length(account) * 10)
    }
  })
}

/// A tool `script` whose body calls the reads its `calls` list names, as
/// `name:account` items, in one batch per `;`-separated group, and returns
/// what each call gave, one line each.
fn script() -> tool.Tool(context) {
  tool.define(
    "script",
    "Runs a script.",
    codecs.one_field("calls", codec.string()),
    codec.string(),
  )
  |> tool.bind(
    fn(_context, call, calls: String) -> Result(String, Nil) {
      string.split(calls, ";")
      |> list.flat_map(fn(group) {
        string.split(group, ",")
        |> list.map(fn(item) {
          let assert Ok(#(name, account)) = string.split_once(item, ":")
          #(
            name,
            json.object([#("account", json.string(account))])
              |> json.to_string,
          )
        })
        |> tool.call_reads(call, _)
      })
      |> list.map(describe)
      |> string.join("\n")
      |> Ok
    },
    fn(_) { tool.Explain("failed") },
  )
}

fn describe(result: Result(String, tool.ReadError)) -> String {
  case result {
    Ok(content) -> "ok " <> content
    Error(tool.NotCallable(_)) -> "not callable"
    Error(tool.InvalidArguments(_)) -> "invalid"
    Error(tool.Refused(reason)) -> "refused " <> reason
    Error(tool.ReadFailed(content)) -> "failed " <> content
    Error(tool.Unavailable(reason)) -> "unavailable " <> reason
  }
}

fn scripting(calls: String) -> model.Model {
  scripted.plan([
    scripted.call(
      "c1",
      "script",
      json.object([#("calls", json.string(calls))]) |> json.to_string,
    ),
  ])
}

fn run_agent(
  runs: store.Store,
  spec: agent.Spec(Nil, String),
) -> #(String, run.Snapshot(String)) {
  let assert Ok(handle) =
    fabric.start(
      runs,
      support.agent(spec),
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(answer))) =
    fabric.await(handle, within: duration.seconds(10))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  #(answer, snapshot)
}

fn read_policy(_context: Nil, action: policy.Action) {
  case action.name, string.contains(action.arguments_json, "secret") {
    "balance", True -> Ok(policy.Deny("secret accounts are closed"))
    _, _ ->
      case
        action.name == "balance"
        && string.contains(action.arguments_json, "big")
      {
        True -> Ok(policy.RequireApproval(run.Requirement("big", 1)))
        False -> Ok(policy.Allow)
      }
  }
}

pub fn a_body_calls_reads_as_nested_actions_test() {
  let runs = process.new_subject()
  let #(answer, snapshot) =
    run_agent(
      support.store(),
      agent.new(
        "scripter",
        scripting("balance:ab,balance:abc"),
        [script(), balance(runs)],
        policy.always_allow(),
      ),
    )
  answer |> should.equal("final: ok 20\nok 30")
  let assert [caller, first, second] = snapshot.actions
  caller.caller |> should.equal(None)
  #(first.id, first.caller, first.state)
  |> should.equal(#(
    run.ActionId(1, "c1/1"),
    Some(run.ActionId(1, "c1")),
    run.Succeeded("20", []),
  ))
  #(second.id, second.caller)
  |> should.equal(#(run.ActionId(1, "c1/2"), Some(run.ActionId(1, "c1"))))
}

pub fn the_policy_decides_every_call_from_code_test() {
  let runs = process.new_subject()
  let #(answer, _) =
    run_agent(
      support.store(),
      agent.new(
        "scripter",
        scripting("balance:secret,balance:big,balance:ok,balance:broken"),
        [script(), balance(runs)],
        read_policy,
      ),
    )
  let assert [secret, big, ok, broken] =
    string.split(string.replace(answer, "final: ", ""), "\n")
  secret |> should.equal("refused secret accounts are closed")
  string.starts_with(big, "refused the policy requires an approval")
  |> should.be_true
  ok |> should.equal("ok 20")
  string.starts_with(broken, "failed ") |> should.be_true
}

pub fn a_repeated_read_is_answered_from_the_run_test() {
  let runs = process.new_subject()
  let #(answer, snapshot) =
    run_agent(
      support.store(),
      agent.new(
        "scripter",
        scripting("balance:ab;balance:ab"),
        [script(), balance(runs)],
        policy.always_allow(),
      ),
    )
  answer |> should.equal("final: ok 20\nok 20")
  let assert Ok("ab") = process.receive(runs, 100)
  process.receive(runs, 100) |> should.equal(Error(Nil))
  let assert [_, _, again] = snapshot.actions
  again.recalled_from |> should.equal(Some(run.ActionId(1, "c1/1")))
}

pub fn a_body_with_the_only_slot_lends_it_to_its_reads_test() {
  let runs = process.new_subject()
  let spec =
    agent.new(
      "scripter",
      scripting("balance:a,balance:bb,balance:ccc"),
      [script(), balance(runs)],
      policy.always_allow(),
    )
    |> agent.with_max_concurrency(1)
  let #(answer, _) = run_agent(support.store(), spec)
  answer |> should.equal("final: ok 10\nok 20\nok 30")
}

pub fn who_may_call_a_tool_test() {
  let runs = process.new_subject()
  let requests = process.new_subject()
  let model =
    model.new(fn(request: model.Request) {
      process.send(requests, list.map(request.tools, fn(spec) { spec.name }))
      case scripted.results(request.messages) {
        [] ->
          Ok(model.ToolRequest(
            model.AssistantTurn(
              "",
              [
                scripted.call("c1", "balance", "{\"account\":\"ab\"}"),
                scripted.call(
                  "c2",
                  "script",
                  "{\"calls\":\"balance:ab,note:x\"}",
                ),
              ],
              None,
            ),
            None,
          ))
        seen -> Ok(model.FinalAnswer(string.join(seen, " | "), None))
      }
    })
  let note =
    tool.define(
      "note",
      "Notes a value.",
      codecs.one_field("account", codec.string()),
      codec.string(),
    )
    |> tool.bind(fn(_, _, x: String) -> Result(String, Nil) { Ok(x) }, fn(_) {
      tool.Explain("failed")
    })
  let #(answer, _) =
    run_agent(
      support.store(),
      agent.new(
        "scripter",
        model,
        [script(), balance(runs) |> tool.callable_from(tool.Code), note],
        policy.always_allow(),
      ),
    )
  // Only the model's tools are declared to it.
  let assert Ok(declared) = process.receive(requests, 1000)
  declared |> should.equal(["script", "note"])
  // The model's call of a tool only code may call is unknown; code calls
  // it, and cannot call a tool that is not a read.
  answer
  |> should.equal("{\"error\":\"unknown_tool\"} | ok 20\nnot callable")
}

pub fn a_tool_only_code_may_call_is_a_read_test() {
  let note =
    tool.define(
      "note",
      "Notes a value.",
      codecs.one_field("x", codec.string()),
      codec.string(),
    )
    |> tool.bind(fn(_, _, x: String) -> Result(String, Nil) { Ok(x) }, fn(_) {
      tool.Explain("failed")
    })
    |> tool.callable_from(tool.Code)
  agent.build(fn() {
    agent.new("scripter", scripting(""), [note], policy.always_allow())
  })
  |> should.equal(Error([agent.CodeOnlyToolNotRead("note")]))
}

pub fn a_description_names_the_reads_code_may_call_test() {
  let requests = process.new_subject()
  let model =
    model.new(fn(request: model.Request) {
      process.send(requests, request.tools)
      Ok(model.FinalAnswer("done", None))
    })
  let described =
    script()
    |> tool.describing_reads(fn(reads) {
      "Runs code that may call: "
      <> string.join(list.map(reads, fn(read) { read.name }), ", ")
    })
  let _ =
    run_agent(
      support.store(),
      agent.new(
        "scripter",
        model,
        [described, balance(process.new_subject())],
        policy.always_allow(),
      ),
    )
  let assert Ok([script_spec, _]) = process.receive(requests, 1000)
  script_spec.description |> should.equal("Runs code that may call: balance")
}

pub fn an_older_record_version_refuses_calls_from_code_test() {
  let assert Ok(runs) = store.with_record_version(support.store(), 10)
  let #(answer, snapshot) =
    run_agent(
      runs,
      agent.new(
        "scripter",
        scripting("balance:ab"),
        [script(), balance(process.new_subject())],
        policy.always_allow(),
      ),
    )
  string.starts_with(answer, "final: unavailable ") |> should.be_true
  list.length(snapshot.actions) |> should.equal(1)
}

/// A replayable body that crashed runs again; its repeated reads are
/// answered from the record, and their bodies do not run again.
pub fn a_replayed_body_reads_from_the_record_test() {
  let runs = process.new_subject()
  let attempts = counter()
  let crashing =
    tool.define(
      "script",
      "Runs a script.",
      codecs.one_field("calls", codec.string()),
      codec.string(),
    )
    |> tool.bind(
      fn(_context, call, _calls: String) -> Result(String, Nil) {
        let result = tool.call_read(call, "balance", "{\"account\":\"ab\"}")
        case process.call(attempts, 1000, fn(reply) { reply }) {
          // The first attempt crashes after its read.
          1 -> panic as "first attempt"
          _ -> Ok(describe(result))
        }
      },
      fn(_) { tool.Explain("failed") },
    )
    |> tool.with_replay(2)
  let #(answer, snapshot) =
    run_agent(
      support.store(),
      agent.new(
        "scripter",
        scripting("x"),
        [crashing, balance(runs)],
        policy.always_allow(),
      ),
    )
  answer |> should.equal("final: ok 20")
  let assert Ok("ab") = process.receive(runs, 100)
  process.receive(runs, 100) |> should.equal(Error(Nil))
  let assert [caller, first, again] = snapshot.actions
  caller.replays |> should.equal(1)
  first.state |> should.equal(run.Succeeded("20", []))
  again.recalled_from |> should.equal(Some(first.id))
}

/// A process that answers each call with how many calls it has had.
fn counter() -> Subject(Subject(Int)) {
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let calls = process.new_subject()
    process.send(ready, calls)
    count(calls, 1)
  })
  let assert Ok(calls) = process.receive(ready, 1000)
  calls
}

fn count(calls: Subject(Subject(Int)), n: Int) -> Nil {
  let reply = process.receive_forever(calls)
  process.send(reply, n)
  count(calls, n + 1)
}

// --- more of what a body's calls do ------------------------------------------

/// A read `balance` whose body records `read:<account>` and, on its first
/// run, waits at the barrier `read`.
fn gated_balance(probe: Probe) -> tool.Tool(Nil) {
  tool.define(
    "balance",
    "The balance of an account.",
    codecs.one_field("account", codec.string()),
    codec.int(),
  )
  |> tool.read(fn(_context, _call, account: String) {
    probe.record(probe, "read:" <> account)
    case probe.count(probe, "read:" <> account) {
      1 -> probe.gate(probe, "read")
      _ -> Nil
    }
    Ok(string.length(account) * 10)
  })
}

/// A replayable tool `script` whose body, on its first run, waits at the
/// barrier `body`, then reads `balance` of `ab`.
fn gated_script(probe: Probe) -> tool.Tool(Nil) {
  tool.define(
    "script",
    "Runs a script.",
    codecs.one_field("calls", codec.string()),
    codec.string(),
  )
  |> tool.bind(
    fn(_context, call, _calls: String) -> Result(String, Nil) {
      probe.record(probe, "body")
      case probe.count(probe, "body") {
        1 -> probe.gate(probe, "body")
        _ -> Nil
      }
      Ok(describe(tool.call_read(call, "balance", "{\"account\":\"ab\"}")))
    },
    fn(_) { tool.Explain("failed") },
  )
  |> tool.with_replay(2)
}

/// A read the lost runner left running is withdrawn: the replayed body's
/// identical read runs again instead of taking a failure.
pub fn a_read_lost_with_its_runner_runs_again_test() {
  let dir = restart.temp_dir()
  let probe = probe.new()
  let scripter =
    agent.new(
      "scripter",
      scripting("x"),
      [gated_script(probe), gated_balance(probe)],
      policy.always_allow(),
    )
    |> support.agent
  let #(owner, #(runs, handle)) =
    restart.owned(fn() {
      let runs = support.directory(dir)
      let assert Ok(handle) =
        fabric.start(
          runs,
          scripter,
          id: run.new_id(),
          context: Nil,
          prompt: "go",
          correlation: None,
        )
      #(runs, handle)
    })
  probe.release(probe.arrival(probe))
  // The read runs, held, when the runner is lost.
  let _held = probe.arrival(probe)
  restart.crash(owner, runs)
  let assert Ok(recovered) =
    fabric.recover(support.directory(dir), scripter, Nil, fabric.id(handle))
  fabric.await(recovered, within: duration.seconds(5))
  |> should.equal(Ok(run.Finished(run.Completed("final: ok 20"))))
  probe.count(probe, "read:ab") |> should.equal(2)
  let assert Ok(snapshot) = fabric.snapshot(recovered)
  let assert [_, lost, again] = snapshot.actions
  lost.state |> should.equal(run.NotStarted)
  again.state |> should.equal(run.Succeeded("20", []))
  restart.remove_dir(dir)
}

/// A draining runner still runs the reads a running body calls, so the
/// body finishes and the run is handed off with its result.
pub fn a_draining_runner_runs_the_reads_of_a_running_body_test() {
  let dir = restart.temp_dir()
  let probe = probe.new()
  let scripter =
    agent.new(
      "scripter",
      scripting("x"),
      [gated_script(probe), gated_balance(probe)],
      policy.always_allow(),
    )
    |> support.agent
  let runs = support.restartable_store(dir)
  let app = restart.application(runs)
  let assert Ok(handle) =
    fabric.start(
      runs,
      scripter,
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let body = probe.arrival(probe)
  restart.begin_stop(app)
  restart.draining(runs)
  probe.release(body)
  probe.release(probe.arrival(probe))
  restart.stopped(app)
  let app = restart.application(runs)
  let assert Ok(opened) = fabric.open(runs, scripter, Nil, fabric.id(handle))
  let assert Ok(snapshot) = fabric.snapshot(opened)
  list.map(snapshot.actions, fn(action) { action.state })
  |> should.equal([run.Succeeded("\"ok 20\"", []), run.Succeeded("20", [])])
  restart.stop(app)
  restart.remove_dir(dir)
}

/// The body of a read may call no read: a call of the read itself would
/// wait for the body that waits for it.
pub fn a_reads_body_may_not_call_reads_test() {
  let runs = process.new_subject()
  let reading =
    tool.define(
      "reading",
      "Reads by calling a read.",
      codecs.one_field("calls", codec.string()),
      codec.string(),
    )
    |> tool.read(fn(_context, call, _calls: String) {
      Ok(describe(tool.call_read(call, "balance", "{\"account\":\"ab\"}")))
    })
  let model =
    scripted.plan([scripted.call("c1", "reading", "{\"calls\":\"x\"}")])
  let #(answer, snapshot) =
    run_agent(
      support.store(),
      agent.new(
        "scripter",
        model,
        [reading, balance(runs)],
        policy.always_allow(),
      ),
    )
  string.starts_with(answer, "final: refused the body of a read")
  |> should.be_true
  list.length(snapshot.actions) |> should.equal(1)
}

/// A read the model itself called answers the identical read its sibling's
/// body calls, and two identical calls of one list share one body.
pub fn identical_reads_share_one_body_test() {
  let runs = process.new_subject()
  let model =
    scripted.plan([
      scripted.call("c0", "balance", "{\"account\":\"ab\"}"),
      scripted.call(
        "c1",
        "script",
        "{\"calls\":\"balance:ab,balance:cd,balance:cd\"}",
      ),
    ])
  let #(_, snapshot) =
    run_agent(
      support.store(),
      agent.new(
        "scripter",
        model,
        [balance(runs), script()],
        policy.always_allow(),
      )
        |> agent.with_max_concurrency(1),
    )
  let assert Ok("ab") = process.receive(runs, 100)
  let assert Ok("cd") = process.receive(runs, 100)
  process.receive(runs, 100) |> should.equal(Error(Nil))
  let assert [_, _, from_model, first, second] = snapshot.actions
  from_model.recalled_from |> should.equal(Some(run.ActionId(1, "c0")))
  first.recalled_from |> should.equal(None)
  second.recalled_from |> should.equal(Some(first.id))
}

/// A policy that hands a call from code over refuses it: code cannot hand
/// a call over.
pub fn a_handover_from_code_is_refused_test() {
  let #(answer, _) =
    run_agent(
      support.store(),
      agent.new(
        "scripter",
        scripting("balance:ab"),
        [script(), balance(process.new_subject())],
        fn(_, action: policy.Action) {
          case action.name {
            "balance" -> Ok(policy.HandOver("finance decides"))
            _ -> Ok(policy.Allow)
          }
        },
      ),
    )
  string.starts_with(answer, "final: refused the policy hands the call over")
  |> should.be_true
}

/// A run cancelled while a body waits on its read withdraws the read with
/// the rest of the batch.
pub fn a_cancellation_while_code_waits_test() {
  let probe = probe.new()
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      support.agent(agent.new(
        "scripter",
        scripting("x"),
        [gated_script(probe), gated_balance(probe)],
        policy.always_allow(),
      )),
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  probe.release(probe.arrival(probe))
  let _held = probe.arrival(probe)
  let assert Ok(_) = fabric.cancel(handle)
  fabric.await(handle, within: duration.seconds(5))
  |> should.equal(Ok(run.Finished(run.Cancelled)))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert [caller, read] = snapshot.actions
  let assert run.Uncertain(_) = caller.state
  read.state |> should.equal(run.NotStarted)
}

/// The handover history answers only the model's calls: a continuation
/// of a run handed over after a body called reads is accepted.
pub fn a_handover_after_code_reads_continues_test() {
  let model =
    scripted.plan([
      scripted.call("c1", "script", "{\"calls\":\"balance:ab\"}"),
      scripted.call("c2", "refund", "{\"account\":\"ab\"}"),
    ])
  let refund =
    tool.define(
      "refund",
      "Refunds.",
      codecs.one_field("account", codec.string()),
      codec.string(),
    )
    |> tool.bind(fn(_, _, x: String) -> Result(String, Nil) { Ok(x) }, fn(_) {
      tool.Explain("failed")
    })
  let desk =
    support.agent(
      agent.new(
        "scripter",
        model,
        [script(), balance(process.new_subject()), refund],
        fn(context: String, action: policy.Action) {
          case action.name, context {
            "refund", "hand over" -> Ok(policy.HandOver("finance decides"))
            "refund", _ -> Ok(policy.RequireApproval(run.Requirement("f", 1)))
            _, _ -> Ok(policy.Allow)
          }
        },
      )
      |> agent.with_max_concurrency(1),
    )
  let runs = support.store()
  let assert Ok(handle) =
    fabric.start(
      runs,
      desk,
      id: run.new_id(),
      context: "ask",
      prompt: "go",
      correlation: None,
    )
  let pending = awaiting_approval(handle, 100)
  let assert Ok(_) =
    fabric.approve(
      handle,
      pending.reference,
      proof: support.proof(pending.reference, support.reviewer("bia")),
      context: "hand over",
    )
  let assert Ok(run.Finished(run.HandedOver(..))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  list.length(snapshot.actions) |> should.equal(3)
  let assert Ok(history) = fabric.handover_history(snapshot, result: "\"done\"")
  let assert Ok(continuing) = input.continuation(history)
  let assert Ok(next) =
    fabric.start_with_input(
      runs,
      desk,
      id: run.new_id(),
      context: "ask",
      input: continuing,
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(_))) =
    fabric.await(next, within: duration.seconds(5))
}

/// The approval of `handle`'s batch, once its script has finished.
fn awaiting_approval(
  handle: fabric.Run(String, String),
  tries: Int,
) -> run.PendingApproval {
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let done =
    list.any(snapshot.actions, fn(action) {
      action.id == run.ActionId(1, "c1")
      && action.state != run.Running
      && action.state != run.Queued
    })
  case fabric.pending(handle), done, tries {
    Ok([pending]), True, _ -> pending
    _, _, 0 -> panic as "no approval"
    _, _, _ -> {
      process.sleep(10)
      awaiting_approval(handle, tries - 1)
    }
  }
}

/// A nested call whose body runs emits `tool_dispatched` and
/// `tool_settled` with its nested id, between its caller's own two.
pub fn a_nested_call_is_observed_as_a_tool_test() {
  let id = run.new_id()
  let events = process.new_subject()
  let mine = fn(action: telemetry.Action) { action.run == run.id_to_string(id) }
  let dispatched =
    sinal.observe(telemetry.tool_dispatched(), fn(_, metadata) {
      case mine(metadata.action) {
        True -> process.send(events, "start " <> metadata.action.call_id)
        False -> Nil
      }
    })
  let settled =
    sinal.observe(telemetry.tool_settled(), fn(_, metadata) {
      case mine(metadata.action) {
        True -> process.send(events, "stop " <> metadata.action.call_id)
        False -> Nil
      }
    })
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      support.agent(agent.new(
        "scripter",
        scripting("balance:ab"),
        [script(), balance(process.new_subject())],
        policy.always_allow(),
      )),
      id:,
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(_))) =
    fabric.await(handle, within: duration.seconds(5))
  let _ = sinal.detach(dispatched)
  let _ = sinal.detach(settled)
  list.map([1, 2, 3, 4], fn(_) {
    let assert Ok(event) = process.receive(events, 1000)
    event
  })
  |> should.equal(["start c1", "start c1/1", "stop c1/1", "stop c1"])
}
