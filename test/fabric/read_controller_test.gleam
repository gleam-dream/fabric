//// Reads (`tool.read`) in the pure controller: which call runs a body,
//// which waits for an identical read, and what a recovery makes of them.

import fabric/internal/controller.{type Effect, type State, CallModel, Dispatch}
import fabric/internal/invocation
import fabric/internal/registry
import fabric/model
import fabric/policy
import fabric/run.{ActionId}
import fabric/support
import fabric/support/codecs
import fabric/tool
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should
import json/blueprint/codec

fn lookup() -> tool.Tool(Nil) {
  tool.define(
    "lookup",
    "Reads a value.",
    codecs.one_field("x", codec.string()),
    codec.string(),
  )
  |> tool.read(fn(_, _call, x: String) { Ok(x) })
}

fn env(policy: policy.Policy(Nil)) -> controller.Env(Nil) {
  let assert Ok(tools) = registry.new([lookup()])
  controller.Env(
    registry: tools,
    policy:,
    context: Nil,
    system: None,
    approval_expiry: None,
    clock: fn() { 0 },
    answer: None,
    check_answer: fn(_) { Ok(Nil) },
    answer_attempts: 1,
    child_ids: controller.DerivedChildIds,
    handovers: True,
    view: None,
    status_lines: True,
    prompt_cache: None,
  )
}

/// `r1` needs an approval; every other call is allowed.
fn first_needs_approval(_: Nil, action: policy.Action) {
  case support.action_id(action).call_id {
    "r1" -> Ok(policy.RequireApproval(run.Requirement("look", 1)))
    _ -> Ok(policy.Allow)
  }
}

fn call(id: String) -> model.ToolCall {
  model.tool_call(id:, name: "lookup", arguments_json: "{\"x\":\"a\"}")
}

fn step(
  env: controller.Env(Nil),
  state: State,
  event: controller.Event,
) -> #(State, List(Effect)) {
  let assert Ok(next) = controller.step(env, state, event)
  next
}

fn requested(env: controller.Env(Nil), calls: List(model.ToolCall)) {
  let #(state, _) =
    controller.start(
      env,
      "run-1",
      run.DefinitionId("desk", 1),
      controller.Limits(
        max_turns: 5,
        token_budget: None,
        max_children: 0,
        max_depth: 0,
      ),
      "go",
      None,
      0,
    )
  step(
    env,
    state,
    controller.ModelReplied(
      1,
      model.ToolRequest(model.AssistantTurn("", calls, None), None),
      duration.milliseconds(0),
      None,
    ),
  )
}

fn actions(state: State) {
  controller.snapshot(state).actions
  |> list.map(fn(action) {
    #(action.id.call_id, action.state, action.recalled_from)
  })
}

/// Only the first of identical reads is dispatched; the run is working
/// while it runs, and the second takes its result when it reports.
pub fn the_first_of_identical_reads_runs_for_both_test() {
  let env = env(policy.always_allow())
  let #(state, effects) = requested(env, [call("r1"), call("r2")])
  effects |> should.equal([Dispatch([#(ActionId(1, "r1"), call("r1"))])])
  controller.needs_runner(state) |> should.be_true
  let #(state, _) = step(env, state, controller.ToolStarting(ActionId(1, "r1")))
  let #(state, effects) =
    step(
      env,
      state,
      controller.ToolReported(
        ActionId(1, "r1"),
        invocation.Returned("\"a\"", []),
      ),
    )
  let assert [CallModel(2, _, _)] = effects
  actions(state)
  |> should.equal([
    #("r1", run.Succeeded("\"a\"", []), None),
    #("r2", run.Succeeded("\"a\"", []), Some(ActionId(1, "r1"))),
  ])
}

/// A read waits only for an identical read that runs or is queued before
/// it. One whose identical read became uncertain (a record from before the
/// tool was a read, say) runs itself, and does not take the reconciliation:
/// a person's account is not a read result.
pub fn a_read_runs_itself_beside_an_uncertain_identical_read_test() {
  let env = env(policy.always_allow())
  let #(state, _) = requested(env, [call("r1"), call("r2")])
  let #(state, _) = step(env, state, controller.ToolStarting(ActionId(1, "r1")))
  let #(state, effects) =
    step(
      env,
      state,
      controller.ToolReported(
        ActionId(1, "r1"),
        invocation.EffectUncertain("no reply"),
      ),
    )
  effects |> should.equal([Dispatch([#(ActionId(1, "r2"), call("r2"))])])
  let #(state, _) = step(env, state, controller.ToolStarting(ActionId(1, "r2")))
  let #(state, _) =
    step(
      env,
      state,
      controller.ToolReported(
        ActionId(1, "r2"),
        invocation.Returned("\"a\"", []),
      ),
    )
  let #(state, effects) =
    step(env, state, controller.Reconcile(ActionId(1, "r1"), "\"b\""))
  let assert [CallModel(2, _, _)] = effects
  actions(state)
  |> should.equal([
    #("r1", run.Reconciled("\"b\""), None),
    #("r2", run.Succeeded("\"a\"", []), None),
  ])
}

/// A call approved after an identical read was dispatched, but before its
/// body started, runs instead: it is earlier in the batch, so the other
/// waits and its fence is refused. The approved call asks for its approval
/// again after a recovery, and the other then runs.
pub fn an_approved_read_runs_before_a_later_identical_one_test() {
  let env = env(first_needs_approval)
  let #(state, effects) = requested(env, [call("r1"), call("r2")])
  effects |> should.equal([Dispatch([#(ActionId(1, "r2"), call("r2"))])])
  let assert run.AwaitingApproval(requirement, revision, _) = {
    let assert [first, _] = controller.snapshot(state).actions
    first.state
  }
  let reference =
    run.ApprovalRef(
      support.id("run-1"),
      ActionId(1, "r1"),
      requirement,
      revision,
    )
  let #(state, effects) =
    step(
      env,
      state,
      controller.Answer(reference, run.Approve, None, Some("test")),
    )
  effects |> should.equal([Dispatch([#(ActionId(1, "r1"), call("r1"))])])
  controller.step(env, state, controller.ToolStarting(ActionId(1, "r2")))
  |> should.be_error
  let #(state, effects) = controller.recover(env, state)
  effects |> should.equal([Dispatch([#(ActionId(1, "r2"), call("r2"))])])
  let assert [
    #("r1", run.AwaitingApproval(..), None),
    #("r2", run.Queued, None),
  ] = actions(state)
}

/// A read whose identical read already runs waits, whatever their order.
pub fn a_read_waits_for_a_running_identical_read_test() {
  let env = env(first_needs_approval)
  let #(state, _) = requested(env, [call("r1"), call("r2")])
  let #(state, _) = step(env, state, controller.ToolStarting(ActionId(1, "r2")))
  let assert [first, _] = controller.snapshot(state).actions
  let assert run.AwaitingApproval(requirement, revision, _) = first.state
  let reference =
    run.ApprovalRef(
      support.id("run-1"),
      ActionId(1, "r1"),
      requirement,
      revision,
    )
  let #(state, effects) =
    step(
      env,
      state,
      controller.Answer(reference, run.Approve, None, Some("test")),
    )
  effects |> should.equal([])
  let #(state, effects) =
    step(
      env,
      state,
      controller.ToolReported(
        ActionId(1, "r2"),
        invocation.Returned("\"a\"", []),
      ),
    )
  let assert [CallModel(2, _, _)] = effects
  actions(state)
  |> should.equal([
    #("r1", run.Succeeded("\"a\"", []), Some(ActionId(1, "r2"))),
    #("r2", run.Succeeded("\"a\"", []), None),
  ])
}

/// The same tool bound with `bind`: what a record holds before the
/// application declares the tool a read.
fn bound_env() -> controller.Env(Nil) {
  let assert Ok(tools) =
    registry.new([
      tool.define(
        "lookup",
        "Reads a value.",
        codecs.one_field("x", codec.string()),
        codec.string(),
      )
      |> tool.bind(
        fn(_, _call, x: String) -> Result(String, Nil) { Ok(x) },
        fn(_) { tool.Explain("failed") },
      ),
    ])
  controller.Env(..env(policy.always_allow()), registry: tools)
}

/// Two identical calls queued while the tool was bound with `bind`, then
/// recovered with the tool declared a read (the upgrade the migration guide
/// describes): the first runs, the second takes its result. Nothing a
/// record holds makes the two wait for each other.
pub fn identical_queued_calls_recovered_as_reads_run_once_test() {
  let #(state, effects) = requested(bound_env(), [call("r1"), call("r2")])
  let assert [Dispatch([_, _])] = effects
  let env = env(policy.always_allow())
  let #(state, effects) = controller.recover(env, state)
  effects |> should.equal([Dispatch([#(ActionId(1, "r1"), call("r1"))])])
  controller.needs_runner(state) |> should.be_true
  controller.status(state) |> should.equal(run.Working)
  // The second call's task, already dispatched before, is refused its fence.
  controller.step(env, state, controller.ToolStarting(ActionId(1, "r2")))
  |> should.be_error
  let #(state, _) = step(env, state, controller.ToolStarting(ActionId(1, "r1")))
  let #(state, effects) =
    step(
      env,
      state,
      controller.ToolReported(
        ActionId(1, "r1"),
        invocation.Returned("\"a\"", []),
      ),
    )
  let assert [CallModel(2, _, _)] = effects
  actions(state)
  |> should.equal([
    #("r1", run.Succeeded("\"a\"", []), None),
    #("r2", run.Succeeded("\"a\"", []), Some(ActionId(1, "r1"))),
  ])
}

/// The arguments a read compares are canonical: object keys sorted at every
/// level, whatever order decoding produced. An object of more than 32 keys
/// decodes through a BEAM map whose key order is the map's hash order, which
/// another OTP release may change; the key must not depend on it.
pub fn a_reads_key_sorts_object_keys_at_every_level_test() {
  let names =
    list.repeat(Nil, 40)
    |> list.index_map(fn(_, n) { "k" <> int.to_string(n + 1) })
  let object = fn(names: List(String)) {
    "{"
    <> string.join(list.map(names, fn(name) { "\"" <> name <> "\":1" }), ",")
    <> "}"
  }
  let assert Ok(tools) =
    registry.new([
      tool.define(
        "inspect",
        "Reads a document.",
        codecs.one_field("doc", codec.value()),
        codec.string(),
      )
      |> tool.read(fn(_, _call, _doc) { Ok("seen") }),
    ])
  let key = fn(names) {
    registry.recall_key(tools, "inspect", "{\"doc\":" <> object(names) <> "}")
  }
  let sorted = list.sort(names, string.compare)
  key(names) |> should.equal(Ok("{\"doc\":" <> object(sorted) <> "}"))
  key(list.reverse(names)) |> should.equal(key(names))
}

/// A reconciliation is a person's account of a read that had no result,
/// not a read result: the model receives it, and a later identical call
/// reads again rather than recall it.
pub fn a_reconciled_read_is_not_recalled_test() {
  let env = env(policy.always_allow())
  let #(state, _) = requested(env, [call("r1")])
  let #(state, _) = step(env, state, controller.ToolStarting(ActionId(1, "r1")))
  let #(state, _) =
    step(
      env,
      state,
      controller.ToolReported(
        ActionId(1, "r1"),
        invocation.EffectUncertain("no reply"),
      ),
    )
  let #(state, _) =
    step(env, state, controller.Reconcile(ActionId(1, "r1"), "\"b\""))
  let #(state, effects) =
    step(
      env,
      state,
      controller.ModelReplied(
        2,
        model.ToolRequest(model.AssistantTurn("", [call("r2")], None), None),
        duration.milliseconds(0),
        None,
      ),
    )
  effects |> should.equal([Dispatch([#(ActionId(2, "r2"), call("r2"))])])
  actions(state)
  |> should.equal([
    #("r1", run.Reconciled("\"b\""), None),
    #("r2", run.Queued, None),
  ])
}

/// A node that does not know reads (Fabric 0.7, or the tool still bound
/// with `bind`) runs both identical calls of a turn, and the record can hold
/// two contents for one read: the run read two worlds. A later read recalls
/// the first; the earlier pair stays as it was.
pub fn after_identical_reads_ran_twice_a_later_call_recalls_the_first_test() {
  let bound = bound_env()
  let #(state, _) = requested(bound, [call("r1"), call("r2")])
  let ran = fn(state, id, content) {
    let #(state, _) = step(bound, state, controller.ToolStarting(id))
    let #(state, _) =
      step(
        bound,
        state,
        controller.ToolReported(id, invocation.Returned(content, [])),
      )
    state
  }
  let state = ran(state, ActionId(1, "r1"), "\"a\"")
  let state = ran(state, ActionId(1, "r2"), "\"b\"")
  let env = env(policy.always_allow())
  let #(state, effects) =
    step(
      env,
      state,
      controller.ModelReplied(
        2,
        model.ToolRequest(model.AssistantTurn("", [call("r3")], None), None),
        duration.milliseconds(0),
        None,
      ),
    )
  let assert [CallModel(3, _, _)] = effects
  actions(state)
  |> should.equal([
    #("r1", run.Succeeded("\"a\"", []), None),
    #("r2", run.Succeeded("\"b\"", []), None),
    #("r3", run.Succeeded("\"a\"", []), Some(ActionId(1, "r1"))),
  ])
}

/// A handover at admission withdraws every other call of the reply that
/// the policy allowed, a recalled read included: it ran no body, so
/// withdrawing it loses nothing, and it no longer names a call. Results of
/// earlier turns stay.
pub fn a_handover_withdraws_a_recalled_read_of_its_reply_test() {
  let env =
    env(fn(_, action: policy.Action) {
      case support.action_id(action).call_id {
        "h" -> Ok(policy.HandOver("a person decides"))
        _ -> Ok(policy.Allow)
      }
    })
  let #(state, _) = requested(env, [call("r1")])
  let #(state, _) = step(env, state, controller.ToolStarting(ActionId(1, "r1")))
  let #(state, _) =
    step(
      env,
      state,
      controller.ToolReported(
        ActionId(1, "r1"),
        invocation.Returned("\"a\"", []),
      ),
    )
  let other =
    model.tool_call(id: "h", name: "lookup", arguments_json: "{\"x\":\"z\"}")
  let #(state, effects) =
    step(
      env,
      state,
      controller.ModelReplied(
        2,
        model.ToolRequest(
          model.AssistantTurn("", [call("r2"), other], None),
          None,
        ),
        duration.milliseconds(0),
        None,
      ),
    )
  effects |> should.equal([])
  let assert run.Finished(run.HandedOver(..)) = controller.status(state)
  actions(state)
  |> should.equal([
    #("r1", run.Succeeded("\"a\"", []), None),
    #("r2", run.NotStarted, None),
    #("h", run.Handover("a person decides"), None),
  ])
}

/// A stop after admission (a cancellation, a host fault or a handover the
/// recheck decides) withdraws what has not started and keeps every result
/// the batch already has, as for a tool that finished before the stop: a
/// recalled read keeps its recorded result and the call it names.
pub fn a_stop_after_admission_keeps_a_recalled_read_test() {
  let env = env(policy.always_allow())
  let #(state, _) = requested(env, [call("r1")])
  let #(state, _) = step(env, state, controller.ToolStarting(ActionId(1, "r1")))
  let #(state, _) =
    step(
      env,
      state,
      controller.ToolReported(
        ActionId(1, "r1"),
        invocation.Returned("\"a\"", []),
      ),
    )
  let other =
    model.tool_call(id: "s", name: "lookup", arguments_json: "{\"x\":\"z\"}")
  let #(state, _) =
    step(
      env,
      state,
      controller.ModelReplied(
        2,
        model.ToolRequest(
          model.AssistantTurn("", [call("r2"), other], None),
          None,
        ),
        duration.milliseconds(0),
        None,
      ),
    )
  let #(state, effects) = step(env, state, controller.Cancel)
  effects |> should.equal([])
  controller.status(state) |> should.equal(run.Finished(run.Cancelled))
  actions(state)
  |> should.equal([
    #("r1", run.Succeeded("\"a\"", []), None),
    #("r2", run.Succeeded("\"a\"", []), Some(ActionId(1, "r1"))),
    #("s", run.NotStarted, None),
  ])
}

/// An approved read that waits for an identical read starts only in the
/// step that approved it, which carries the answer's context. When it
/// becomes runnable later (here the running read timed out and was queued
/// again behind it), that step carries the run's context instead, so the
/// approved read asks for its approval again rather than run.
pub fn an_approved_read_runnable_after_its_answer_asks_again_test() {
  let env = env(first_needs_approval)
  let #(state, _) = requested(env, [call("r1"), call("r2")])
  let #(state, _) = step(env, state, controller.ToolStarting(ActionId(1, "r2")))
  let assert [first, _] = controller.snapshot(state).actions
  let assert run.AwaitingApproval(requirement, revision, _) = first.state
  let reference =
    run.ApprovalRef(
      support.id("run-1"),
      ActionId(1, "r1"),
      requirement,
      revision,
    )
  let #(state, effects) =
    step(
      env,
      state,
      controller.Answer(reference, run.Approve, None, Some("test")),
    )
  effects |> should.equal([])
  let #(state, effects) =
    step(env, state, controller.ToolInterrupted(ActionId(1, "r2"), "timed out"))
  effects |> should.equal([Dispatch([#(ActionId(1, "r2"), call("r2"))])])
  let assert [
    #("r1", run.AwaitingApproval(_, again, _), None),
    #("r2", run.Queued, None),
  ] = actions(state)
  { again > revision } |> should.be_true
}
