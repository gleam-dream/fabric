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
import gleam/list
import gleam/option.{None, Some}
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
      controller.ToolReported(ActionId(1, "r1"), invocation.Returned("\"a\"")),
    )
  let assert [CallModel(2, _)] = effects
  actions(state)
  |> should.equal([
    #("r1", run.Succeeded("\"a\""), None),
    #("r2", run.Succeeded("\"a\""), Some(ActionId(1, "r1"))),
  ])
}

/// While the read it waits for is uncertain, a waiting read is not work in
/// flight: the run is suspended on that read, and its reconciliation is
/// the waiting read's result too.
pub fn a_read_waits_through_the_reconciliation_of_its_identical_read_test() {
  let env = env(policy.always_allow())
  let #(state, _) = requested(env, [call("r1"), call("r2")])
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
  controller.needs_runner(state) |> should.be_false
  let assert run.Suspended([], [uncertain]) = controller.status(state)
  uncertain.reference.id |> should.equal(ActionId(1, "r1"))
  // A recovery's recheck keeps it waiting: it does not read again.
  let #(state, effects) = controller.recover(env, state)
  effects |> should.equal([])
  let assert [_, #("r2", run.Queued, Some(_))] = actions(state)
  let #(state, effects) =
    step(env, state, controller.Reconcile(ActionId(1, "r1"), "\"b\""))
  let assert [CallModel(2, _)] = effects
  actions(state)
  |> should.equal([
    #("r1", run.Reconciled("\"b\""), None),
    #("r2", run.Reconciled("\"b\""), Some(ActionId(1, "r1"))),
  ])
}

/// An approved read that waits for an identical read asks for its approval
/// again after a recovery, as every approved queued action does, and no
/// longer names the read it waited for; the read that runs is dispatched.
pub fn a_waiting_approved_read_asks_again_at_recovery_test() {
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
  // It waits for r2, which is already dispatched.
  effects |> should.equal([])
  let assert [#("r1", run.Queued, Some(_)), #("r2", run.Queued, None)] =
    actions(state)
  let #(state, effects) = controller.recover(env, state)
  effects |> should.equal([Dispatch([#(ActionId(1, "r2"), call("r2"))])])
  let assert [
    #("r1", run.AwaitingApproval(..), None),
    #("r2", run.Queued, None),
  ] = actions(state)
}
