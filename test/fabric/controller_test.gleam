//// The pure controller, driven event by event without processes.

import fabric/internal/controller.{
  type Effect, type State, CallModel, Dispatch, StopTools,
}
import fabric/internal/invocation
import fabric/internal/record
import fabric/internal/registry
import fabric/model.{
  AssistantMessage, FinalAnswer, ToolRequest, ToolResultMessage, Usage,
  UserMessage,
}
import fabric/policy.{type Action}
import fabric/run.{ActionId}
import fabric/support
import fabric/support/apps
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should

// --- fixtures ----------------------------------------------------------------

/// Transfers of 50 or more need approval, transfers to mallory are denied,
/// a transfer to "outage" makes the policy itself fail.
fn bank_policy(
  _context: Nil,
  action: Action,
) -> Result(policy.Decision, String) {
  case action.name {
    "transfer_funds" ->
      case
        string.contains(action.arguments_json, "mallory"),
        string.contains(action.arguments_json, "outage"),
        string.contains(action.arguments_json, "\"amount\":5")
      {
        True, _, _ -> Ok(policy.Deny("recipient is blocked"))
        _, True, _ -> Error("policy service unavailable")
        _, _, True ->
          Ok(policy.RequireApproval(run.Requirement("large-transfer", 1)))
        _, _, _ -> Ok(policy.Allow)
      }
    _ -> Ok(policy.Allow)
  }
}

fn env_with(policy: policy.Policy(Nil)) -> controller.Env(Nil) {
  let assert Ok(tools) =
    registry.new([apps.weather_tool(), apps.transfer_tool()])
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

fn env() -> controller.Env(Nil) {
  env_with(bank_policy)
}

fn limits() -> controller.Limits {
  controller.Limits(
    max_turns: 5,
    token_budget: None,
    max_children: 0,
    max_depth: 0,
  )
}

fn begin(env: controller.Env(Nil), limits: controller.Limits) -> State {
  let #(state, effects) =
    controller.start(
      env,
      "run-1",
      run.DefinitionId("bank", 1),
      limits,
      "hello",
      None,
      0,
    )
  let assert [CallModel(1, _, _)] = effects
  state
}

fn call(id: String, name: String, args: String) -> model.ToolCall {
  model.tool_call(id: id, name: name, arguments_json: args)
}

fn weather(id: String, city: String) -> model.ToolCall {
  call(id, "lookup_weather", "{\"city\":\"" <> city <> "\"}")
}

fn transfer(id: String, to: String, amount: String) -> model.ToolCall {
  call(
    id,
    "transfer_funds",
    "{\"to\":\"" <> to <> "\",\"amount\":" <> amount <> "}",
  )
}

fn usage(total: Int) -> option.Option(model.Usage) {
  Some(Usage(
    input_tokens: total - 1,
    output_tokens: 1,
    thought_tokens: None,
    cache_read_tokens: None,
    cache_write_tokens: None,
  ))
}

fn step(
  env: controller.Env(Nil),
  state: State,
  event: controller.Event,
) -> #(State, List(Effect)) {
  let assert Ok(next) = controller.step(env, state, event)
  next
}

fn tools_requested(
  env: controller.Env(Nil),
  state: State,
  calls: List(model.ToolCall),
) -> #(State, List(Effect)) {
  step(
    env,
    state,
    controller.ModelReplied(
      1,
      ToolRequest(model.AssistantTurn("", calls, None), usage(10)),
      duration.milliseconds(0),
      None,
    ),
  )
}

fn run_tool(
  env: controller.Env(Nil),
  state: State,
  id: run.ActionId,
  outcome: invocation.Outcome,
) -> #(State, List(Effect)) {
  let assert #(state, []) = step(env, state, controller.ToolStarting(id))
  step(env, state, controller.ToolReported(id, outcome))
}

fn states(state: State) -> List(run.ActionState) {
  controller.snapshot(state).actions |> list.map(fn(a) { a.state })
}

// --- tests -------------------------------------------------------------------

pub fn start_requests_the_first_turn_with_declarations_test() {
  let #(_, effects) =
    controller.start(
      env(),
      "run-1",
      run.DefinitionId("bank", 1),
      limits(),
      "hello",
      None,
      0,
    )
  let assert [CallModel(1, request, _)] = effects
  request.messages |> should.equal([UserMessage("hello")])
  request.tools
  |> list.map(fn(spec) { spec.name })
  |> should.equal(["lookup_weather", "transfer_funds"])
}

pub fn final_answer_completes_the_run_test() {
  let state = begin(env(), limits())
  let #(state, effects) =
    step(
      env(),
      state,
      controller.ModelReplied(
        1,
        FinalAnswer("done", usage(3)),
        duration.milliseconds(0),
        None,
      ),
    )
  effects |> should.equal([])
  controller.status(state) |> should.equal(run.Finished(run.Completed("done")))
  controller.needs_runner(state) |> should.be_false
}

pub fn two_calls_are_correlated_and_fed_back_in_call_order_test() {
  let env = env()
  let state = begin(env, limits())
  let calls = [weather("c1", "Paris"), transfer("c2", "bob", "10")]
  let #(state, effects) = tools_requested(env, state, calls)
  let c1 = ActionId(1, "c1")
  let c2 = ActionId(1, "c2")
  effects
  |> should.equal([
    Dispatch([#(c1, weather("c1", "Paris")), #(c2, transfer("c2", "bob", "10"))]),
  ])
  // Reports arrive in the opposite order.
  let assert #(state, []) =
    run_tool(env, state, c2, invocation.Returned("{\"receipt\":\"r-bob\"}", []))
  let #(state, effects) =
    run_tool(env, state, c1, invocation.Returned("{\"summary\":\"sunny\"}", []))
  let assert [CallModel(2, request, _)] = effects
  request.messages
  |> should.equal([
    UserMessage("hello"),
    AssistantMessage(model.AssistantTurn("", calls, None)),
    ToolResultMessage("c1", "{\"summary\":\"sunny\"}", []),
    ToolResultMessage("c2", "{\"receipt\":\"r-bob\"}", []),
  ])
  controller.snapshot(state).turns_used |> should.equal(2)
}

pub fn unknown_tools_and_malformed_arguments_never_reach_policy_test() {
  let panicking = fn(_, _) { panic as "policy must not see this action" }
  let env = env_with(panicking)
  let state = begin(env, limits())
  let #(state, effects) =
    tools_requested(env, state, [
      call("g", "ghost", "{}"),
      call("m", "lookup_weather", "{\"town\":1}"),
    ])
  let assert [CallModel(2, request, _)] = effects
  let assert [
    _,
    _,
    ToolResultMessage("g", ghost, []),
    ToolResultMessage("m", bad, []),
  ] = request.messages
  ghost |> should.equal("{\"error\":\"unknown_tool\"}")
  string.starts_with(bad, "{\"error\":\"invalid_arguments\"") |> should.be_true
  let assert [run.UnknownTool, run.InvalidArguments(_)] = states(state)
}

pub fn policy_denies_and_requires_approval_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, effects) =
    tools_requested(env, state, [
      transfer("d", "mallory", "1"),
      transfer("a", "bob", "500"),
      weather("w", "Paris"),
    ])
  effects
  |> should.equal([Dispatch([#(ActionId(1, "w"), weather("w", "Paris"))])])
  let #(state, effects) =
    run_tool(env, state, ActionId(1, "w"), invocation.Returned("{}", []))
  // The approval blocks the next turn; nothing is in flight.
  effects |> should.equal([])
  controller.needs_runner(state) |> should.be_false
  let requirement = run.Requirement("large-transfer", 1)
  controller.status(state)
  |> should.equal(
    run.Suspended(
      [
        run.PendingApproval(
          run.ApprovalRef(support.id("run-1"), ActionId(1, "a"), requirement, 1),
          "transfer_funds",
          "{\"to\":\"bob\",\"amount\":500}",
          None,
        ),
      ],
      [],
    ),
  )
  let assert [
    run.Denied("recipient is blocked"),
    run.AwaitingApproval(_, 1, _),
    run.Succeeded(_, []),
  ] = states(state)
}

pub fn policy_error_fails_closed_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, effects) =
    tools_requested(env, state, [
      weather("w", "Paris"),
      transfer("x", "outage", "1"),
    ])
  effects |> should.equal([])
  controller.status(state)
  |> should.equal(
    run.Finished(
      run.Failed(run.PolicyFailed(
        ActionId(1, "x"),
        "policy service unavailable",
      )),
    ),
  )
  states(state) |> should.equal([run.NotStarted, run.NotStarted])
}

pub fn foreign_and_duplicate_reports_are_rejected_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, _) =
    tools_requested(env, state, [weather("c1", "Paris"), weather("c2", "Rome")])
  let c1 = ActionId(1, "c1")
  // Not started yet: a report is premature.
  controller.step(
    env,
    state,
    controller.ToolReported(c1, invocation.Returned("{}", [])),
  )
  |> should.equal(Error(controller.ReportNotExpected(c1)))
  let #(state, _) = run_tool(env, state, c1, invocation.Returned("{}", []))
  controller.step(
    env,
    state,
    controller.ToolReported(c1, invocation.Returned("{}", [])),
  )
  |> should.equal(Error(controller.ReportNotExpected(c1)))
  // The same call id on another turn is a different action.
  let foreign = ActionId(2, "c2")
  controller.step(
    env,
    state,
    controller.ToolReported(foreign, invocation.Returned("{}", [])),
  )
  |> should.equal(Error(controller.UnknownAction(foreign)))
}

pub fn uncertain_effect_blocks_until_reconciled_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, _) =
    tools_requested(env, state, [
      transfer("t", "bob", "2000"),
      weather("w", "Paris"),
    ])
  let t = ActionId(1, "t")
  let assert #(state, []) =
    run_tool(env, state, t, invocation.EffectUncertain("gateway timed out"))
  let #(state, effects) =
    run_tool(env, state, ActionId(1, "w"), invocation.Returned("{}", []))
  effects |> should.equal([])
  controller.status(state)
  |> should.equal(
    run.Suspended([], [
      run.UncertainAction(
        run.ActionRef(support.id("run-1"), t),
        "transfer_funds",
        "gateway timed out",
      ),
    ]),
  )
  controller.step(env, state, controller.Reconcile(ActionId(1, "w"), "x"))
  |> should.equal(Error(controller.NotReconcilable(ActionId(1, "w"))))
  let #(state, effects) =
    step(env, state, controller.Reconcile(t, "{\"receipt\":\"checked\"}"))
  let assert [CallModel(2, request, _)] = effects
  let assert [_, _, ToolResultMessage("t", "{\"receipt\":\"checked\"}", []), _] =
    request.messages
  // Reconciliation itself does not consume a model turn.
  controller.snapshot(state).turns_used |> should.equal(2)
}

pub fn turn_limit_prevents_effects_that_cannot_be_continued_test() {
  let env = env()
  let state =
    begin(
      env,
      controller.Limits(
        max_turns: 1,
        token_budget: None,
        max_children: 0,
        max_depth: 0,
      ),
    )
  let #(state, effects) = tools_requested(env, state, [weather("w", "Paris")])
  effects |> should.equal([])
  controller.status(state)
  |> should.equal(run.Finished(run.BudgetExhausted(run.TurnLimit(1))))
  states(state) |> should.equal([run.NotStarted])
  // The outstanding call is retained in the transcript.
  let assert [_, AssistantMessage(model.AssistantTurn(_, [_], None))] =
    controller.snapshot(state).transcript
}

/// A retryable failure that meets an exhausted budget ends the run on the
/// budget, like any other attempt the budget refuses.
pub fn every_model_attempt_counts_against_the_turn_limit_test() {
  let env = env()
  let state =
    begin(
      env,
      controller.Limits(
        max_turns: 2,
        token_budget: None,
        max_children: 0,
        max_depth: 0,
      ),
    )
  let flaky = model.error(model.Overloaded, "connection reset")
  let #(state, effects) =
    step(env, state, controller.ModelFailed(1, flaky, duration.milliseconds(5)))
  let assert [CallModel(2, _, _)] = effects
  let #(state, effects) =
    step(env, state, controller.ModelFailed(2, flaky, duration.milliseconds(5)))
  effects |> should.equal([])
  controller.status(state)
  |> should.equal(run.Finished(run.BudgetExhausted(run.TurnLimit(2))))
  controller.snapshot(state).turns_used |> should.equal(2)
}

/// A failed call that reported tokens spent them: they count in the totals and
/// are recorded with the attempt, and the error no longer carries them.
pub fn a_failed_calls_tokens_are_counted_and_recorded_test() -> Nil {
  let env = env()
  let assert Some(spent) = usage(40)
  let failed = fn(turn) {
    run.ReplyRecord(
      turn:,
      usage: Some(spent),
      duration: duration.milliseconds(5),
      failed: True,
    )
  }
  let busy = model.error(model.Overloaded, "busy") |> model.with_usage(spent)
  let #(state, effects) =
    step(
      env,
      begin(env, limits()),
      controller.ModelFailed(1, busy, duration.milliseconds(5)),
    )
  let assert [CallModel(2, _, _)] = effects
  controller.snapshot(state).usage
  |> should.equal(run.TokenUsage(39, 1, 0, None, None, None))
  controller.snapshot(state).replies
  |> should.equal(run.EveryReply([failed(1)]))

  let refused =
    model.error(model.Rejected, "no")
    |> model.with_retry_after(duration.seconds(1))
  let #(state, effects) =
    step(
      env,
      state,
      controller.ModelFailed(
        2,
        model.with_usage(refused, spent),
        duration.milliseconds(5),
      ),
    )
  effects |> should.equal([])
  controller.status(state)
  |> should.equal(run.Finished(run.Failed(run.ModelFailed(refused))))
  controller.snapshot(state).usage
  |> should.equal(run.TokenUsage(78, 2, 0, None, None, None))
  controller.snapshot(state).replies
  |> should.equal(run.EveryReply([failed(1), failed(2)]))
  record.decode(record.encode(state)) |> should.equal(Ok(state))
}

/// The tokens of failed calls spend the token budget. A failed call that
/// reported none is tried again under a budget: nothing says it cost any.
pub fn failed_calls_spend_the_token_budget_test() -> Nil {
  let env = env()
  let limits = controller.Limits(..limits(), token_budget: Some(100))
  let assert Some(spent) = usage(60)
  let silent = model.error(model.Unreachable, "refused")
  let busy = model.error(model.Overloaded, "busy") |> model.with_usage(spent)
  let failed = fn(turn, error) {
    controller.ModelFailed(turn, error, duration.milliseconds(5))
  }
  let #(state, effects) = step(env, begin(env, limits), failed(1, silent))
  let assert [CallModel(2, _, _)] = effects
  controller.snapshot(state).replies |> should.equal(run.EveryReply([]))
  controller.snapshot(state).usage |> should.equal(run.no_tokens())
  let #(state, effects) = step(env, state, failed(2, busy))
  let assert [CallModel(3, _, _)] = effects
  let #(state, effects) = step(env, state, failed(3, busy))
  effects |> should.equal([])
  controller.status(state)
  |> should.equal(run.Finished(run.BudgetExhausted(run.TokenLimit(100, 120))))
}

/// A failed call with a count that no provider can have reported is an
/// unreadable reply, as a successful one is.
pub fn a_failed_call_with_a_negative_token_count_is_an_invalid_reply_test() -> Nil {
  let env = env()
  let busy =
    model.error(model.Overloaded, "busy")
    |> model.with_usage(Usage(
      input_tokens: -1,
      output_tokens: 1,
      thought_tokens: None,
      cache_read_tokens: None,
      cache_write_tokens: None,
    ))
  let #(state, effects) =
    step(
      env,
      begin(env, limits()),
      controller.ModelFailed(1, busy, duration.milliseconds(5)),
    )
  effects |> should.equal([])
  let assert run.Finished(run.Failed(run.ModelFailed(error))) =
    controller.status(state)
  model.error_kind(error) |> should.equal(model.InvalidReply)
  controller.snapshot(state).replies |> should.equal(run.EveryReply([]))
  controller.snapshot(state).usage |> should.equal(run.no_tokens())
}

pub fn non_retryable_model_failure_ends_the_run_test() {
  let env = env()
  let state = begin(env, limits())
  let fatal = model.error(model.Other, "401 unauthorized")
  let assert #(state, []) =
    step(env, state, controller.ModelFailed(1, fatal, duration.milliseconds(5)))
  controller.status(state)
  |> should.equal(run.Finished(run.Failed(run.ModelFailed(fatal))))
}

pub fn token_budget_uses_observed_usage_test() {
  let env = env()
  let state =
    begin(
      env,
      controller.Limits(
        max_turns: 5,
        token_budget: Some(10),
        max_children: 0,
        max_depth: 0,
      ),
    )
  let #(state, effects) =
    step(
      env,
      state,
      controller.ModelReplied(
        1,
        ToolRequest(
          model.AssistantTurn("", [weather("w", "Paris")], None),
          usage(12),
        ),
        duration.milliseconds(0),
        None,
      ),
    )
  effects |> should.equal([])
  controller.status(state)
  |> should.equal(run.Finished(run.BudgetExhausted(run.TokenLimit(10, 12))))
}

pub fn missing_usage_under_a_token_budget_is_reported_test() {
  let env = env()
  let state =
    begin(
      env,
      controller.Limits(
        max_turns: 5,
        token_budget: Some(100),
        max_children: 0,
        max_depth: 0,
      ),
    )
  let assert #(state, []) =
    step(
      env,
      state,
      controller.ModelReplied(
        1,
        ToolRequest(
          model.AssistantTurn("", [weather("w", "Paris")], None),
          None,
        ),
        duration.milliseconds(0),
        None,
      ),
    )
  controller.status(state)
  |> should.equal(run.Finished(run.BudgetUnverifiable(1)))
  controller.snapshot(state).usage
  |> should.equal(run.TokenUsage(
    0,
    0,
    unreported_replies: 1,
    thought_tokens: None,
    cache_read_tokens: None,
    cache_write_tokens: None,
  ))
}

pub fn missing_usage_without_a_budget_is_counted_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, _) =
    step(
      env,
      state,
      controller.ModelReplied(
        1,
        FinalAnswer("ok", None),
        duration.milliseconds(0),
        None,
      ),
    )
  controller.snapshot(state).usage
  |> should.equal(run.TokenUsage(
    0,
    0,
    unreported_replies: 1,
    thought_tokens: None,
    cache_read_tokens: None,
    cache_write_tokens: None,
  ))
}

pub fn malformed_tool_batches_are_protocol_violations_test() {
  let env = env()
  let empty = begin(env, limits())
  let assert #(empty, []) =
    step(
      env,
      empty,
      controller.ModelReplied(
        1,
        ToolRequest(model.AssistantTurn("", [], None), usage(1)),
        duration.milliseconds(0),
        None,
      ),
    )
  let assert run.Finished(run.Failed(run.ModelProtocolViolation(_))) =
    controller.status(empty)
  let dup = begin(env, limits())
  let assert #(dup, []) =
    tools_requested(env, dup, [weather("x", "Paris"), weather("x", "Rome")])
  let assert run.Finished(run.Failed(run.ModelProtocolViolation(_))) =
    controller.status(dup)
}

pub fn cancel_stops_running_tools_and_withdraws_queued_ones_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, _) =
    tools_requested(env, state, [
      weather("r", "Paris"),
      weather("q", "Rome"),
      transfer("a", "bob", "500"),
    ])
  let assert #(state, []) =
    step(env, state, controller.ToolStarting(ActionId(1, "r")))
  let #(state, effects) = step(env, state, controller.Cancel)
  effects |> should.equal([StopTools])
  controller.status(state) |> should.equal(run.Working)
  // A late fence for a withdrawn action is refused: its body never runs.
  controller.step(env, state, controller.ToolStarting(ActionId(1, "q")))
  |> should.equal(Error(controller.StaleEvent))
  let assert #(state, []) = step(env, state, controller.ToolsStopped)
  controller.status(state) |> should.equal(run.Finished(run.Cancelled))
  let assert [run.Uncertain(_), run.NotStarted, run.NotStarted] = states(state)
  controller.step(env, state, controller.Cancel)
  |> should.equal(Error(controller.RunEnded))
}

pub fn cancel_of_a_suspended_run_needs_no_process_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, _) = tools_requested(env, state, [transfer("a", "bob", "500")])
  controller.needs_runner(state) |> should.be_false
  let #(state, effects) = step(env, state, controller.Cancel)
  effects |> should.equal([])
  controller.status(state) |> should.equal(run.Finished(run.Cancelled))
  states(state) |> should.equal([run.NotStarted])
}

pub fn cancel_while_the_model_is_called_abandons_the_reply_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, effects) = step(env, state, controller.Cancel)
  effects |> should.equal([controller.AbortModel])
  controller.step(
    env,
    state,
    controller.ModelReplied(
      1,
      FinalAnswer("late", None),
      duration.milliseconds(0),
      None,
    ),
  )
  |> should.equal(Error(controller.RunEnded))
}

pub fn unencodable_output_stops_the_run_as_a_host_failure_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, _) =
    tools_requested(env, state, [weather("b", "Paris"), weather("r", "Rome")])
  let assert #(state, []) =
    step(env, state, controller.ToolStarting(ActionId(1, "r")))
  let #(state, effects) =
    run_tool(env, state, ActionId(1, "b"), invocation.OutputUnencodable("no"))
  effects |> should.equal([StopTools])
  let assert #(state, []) = step(env, state, controller.ToolsStopped)
  controller.status(state)
  |> should.equal(
    run.Finished(run.Failed(run.OutputEncodingFailed(ActionId(1, "b"), "no"))),
  )
  let assert [run.Faulted("no"), run.Uncertain(_)] = states(state)
}

/// Arguments were admitted, then rejected when the tool started: the tool
/// changed in between (not the model's fault, and its handler did not
/// run), so the run stops as a host failure rather than telling the model
/// its arguments were invalid.
pub fn arguments_rejected_after_the_fence_stop_the_run_as_a_host_failure_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, _) = tools_requested(env, state, [weather("b", "Paris")])
  let #(state, effects) =
    run_tool(
      env,
      state,
      ActionId(1, "b"),
      invocation.ArgumentsRejected("tool is not registered"),
    )
  effects |> should.equal([])
  controller.status(state)
  |> should.equal(
    run.Finished(
      run.Failed(run.ToolChanged(ActionId(1, "b"), "tool is not registered")),
    ),
  )
  let assert [run.Faulted("tool is not registered")] = states(state)
}

pub fn lost_task_is_an_uncertain_effect_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, _) = tools_requested(env, state, [weather("w", "Paris")])
  let w = ActionId(1, "w")
  let assert #(state, []) = step(env, state, controller.ToolStarting(w))
  let assert #(state, []) = step(env, state, controller.ToolLost(w, "killed"))
  let assert [run.Uncertain(_)] = states(state)
}

/// A runner that hands its run off before issuing the model call gives the
/// turn back: the record, read back by the current decoder, is recovered
/// by issuing the same turn again, so the call is counted once.
pub fn a_handoff_before_the_model_call_gives_the_turn_back_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, _) = tools_requested(env, state, [weather("w", "Paris")])
  let #(state, _) =
    run_tool(env, state, ActionId(1, "w"), invocation.Returned("\"sunny\"", []))
  let assert controller.AwaitingModel(2) = state.phase
  state.turns_used |> should.equal(2)

  let handed = controller.hand_off(env, state)
  handed.turns_used |> should.equal(1)
  let assert Ok(read) = record.decode(record.encode(handed))
  read |> should.equal(handed)
  let #(recovered, effects) = controller.recover(env, read)
  let assert [CallModel(2, _, _)] = effects
  recovered.phase |> should.equal(controller.AwaitingModel(2))
  recovered.turns_used |> should.equal(2)
}

/// Thought tokens are summed over the replies that report a count, are part
/// of `output_tokens` already, and so do not spend the budget a second time.
pub fn thought_tokens_are_totalled_without_spending_the_budget_twice_test() {
  let env = env()
  let state =
    begin(
      env,
      controller.Limits(
        max_turns: 5,
        token_budget: Some(40),
        max_children: 0,
        max_depth: 0,
      ),
    )
  let #(state, _) =
    step(
      env,
      state,
      controller.ModelReplied(
        1,
        ToolRequest(
          model.AssistantTurn("", [weather("w", "Paris")], None),
          Some(Usage(
            input_tokens: 10,
            output_tokens: 8,
            thought_tokens: Some(5),
            cache_read_tokens: None,
            cache_write_tokens: None,
          )),
        ),
        duration.milliseconds(0),
        None,
      ),
    )
  controller.snapshot(state).usage
  |> should.equal(run.TokenUsage(10, 8, 0, Some(5), None, None))
  let #(state, _) =
    run_tool(env, state, ActionId(1, "w"), invocation.Returned("{}", []))
  let #(state, _) =
    step(
      env,
      state,
      controller.ModelReplied(
        2,
        FinalAnswer(
          "ok",
          Some(Usage(
            input_tokens: 9,
            output_tokens: 7,
            thought_tokens: Some(3),
            cache_read_tokens: None,
            cache_write_tokens: None,
          )),
        ),
        duration.milliseconds(0),
        None,
      ),
    )
  controller.status(state) |> should.equal(run.Finished(run.Completed("ok")))
  controller.snapshot(state).usage
  |> should.equal(run.TokenUsage(19, 15, 0, Some(8), None, None))
}

/// A reply that reports no thought count adds none: the total stays `None`
/// until a reply reports one, and keeps what was reported after that.
pub fn an_unreported_thought_count_is_not_zero_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, _) =
    step(
      env,
      state,
      controller.ModelReplied(
        1,
        ToolRequest(
          model.AssistantTurn("", [weather("w", "Paris")], None),
          Some(Usage(
            input_tokens: 4,
            output_tokens: 2,
            thought_tokens: None,
            cache_read_tokens: None,
            cache_write_tokens: None,
          )),
        ),
        duration.milliseconds(0),
        None,
      ),
    )
  controller.snapshot(state).usage
  |> should.equal(run.TokenUsage(4, 2, 0, None, None, None))
  let #(state, _) =
    run_tool(env, state, ActionId(1, "w"), invocation.Returned("{}", []))
  let #(state, _) =
    step(
      env,
      state,
      controller.ModelReplied(
        2,
        ToolRequest(
          model.AssistantTurn("", [weather("x", "Rome")], None),
          Some(Usage(
            input_tokens: 4,
            output_tokens: 2,
            thought_tokens: Some(0),
            cache_read_tokens: None,
            cache_write_tokens: None,
          )),
        ),
        duration.milliseconds(0),
        None,
      ),
    )
  controller.snapshot(state).usage
  |> should.equal(run.TokenUsage(8, 4, 0, Some(0), None, None))
  let #(state, _) =
    run_tool(env, state, ActionId(2, "x"), invocation.Returned("{}", []))
  let #(state, _) =
    step(
      env,
      state,
      controller.ModelReplied(
        3,
        FinalAnswer(
          "ok",
          Some(Usage(
            input_tokens: 1,
            output_tokens: 1,
            thought_tokens: None,
            cache_read_tokens: None,
            cache_write_tokens: None,
          )),
        ),
        duration.milliseconds(0),
        None,
      ),
    )
  controller.snapshot(state).usage
  |> should.equal(run.TokenUsage(9, 5, 0, Some(0), None, None))
}

/// An applied reply appends exactly one record with the turn, the reported
/// usage and the call's duration; a reply to another turn is refused and
/// records nothing.
pub fn an_applied_reply_is_recorded_once_with_its_usage_and_duration_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, _) =
    step(
      env,
      state,
      controller.ModelReplied(
        1,
        ToolRequest(
          model.AssistantTurn("", [weather("w", "Paris")], None),
          usage(10),
        ),
        duration.milliseconds(420),
        None,
      ),
    )
  controller.snapshot(state).replies
  |> should.equal(
    run.EveryReply([
      run.ReplyRecord(
        turn: 1,
        usage: usage(10),
        duration: duration.milliseconds(420),
        failed: False,
      ),
    ]),
  )
  controller.step(
    env,
    state,
    controller.ModelReplied(
      1,
      FinalAnswer("late", usage(3)),
      duration.milliseconds(5),
      None,
    ),
  )
  |> should.equal(Error(controller.StaleEvent))

  let #(state, _) =
    run_tool(env, state, ActionId(1, "w"), invocation.Returned("\"sunny\"", []))
  let #(state, _) =
    step(
      env,
      state,
      controller.ModelReplied(
        2,
        FinalAnswer("done", None),
        duration.seconds(2),
        None,
      ),
    )
  let assert run.EveryReply(replies) = controller.snapshot(state).replies
  replies
  |> list.map(fn(reply) { #(reply.turn, reply.usage, reply.duration) })
  |> should.equal([
    #(1, usage(10), duration.milliseconds(420)),
    #(2, None, duration.seconds(2)),
  ])
}

/// A handoff gives back a turn whose call was never made, and recovery of
/// a lost call issues a new attempt: neither records nor drops a reply, so
/// a recovered run records the reply of each turn at most once.
pub fn handoff_and_recovery_keep_the_recorded_replies_test() {
  let env = env()
  let state = begin(env, limits())
  let #(state, _) = tools_requested(env, state, [weather("w", "Paris")])
  let #(state, _) =
    run_tool(env, state, ActionId(1, "w"), invocation.Returned("\"sunny\"", []))
  let recorded = controller.snapshot(state).replies
  let assert run.EveryReply([run.ReplyRecord(turn: 1, ..)]) = recorded

  let handed = controller.hand_off(env, state)
  let assert Ok(read) = record.decode(record.encode(handed))
  let #(recovered, _) = controller.recover(env, read)
  controller.snapshot(recovered).replies |> should.equal(recorded)
  let #(finished, _) =
    step(
      env,
      recovered,
      controller.ModelReplied(
        2,
        FinalAnswer("done", None),
        duration.seconds(1),
        None,
      ),
    )
  let assert run.EveryReply(replies) = controller.snapshot(finished).replies
  list.map(replies, fn(reply) { reply.turn }) |> should.equal([1, 2])

  // A lost call is issued again as a new attempt; the lost one has no reply.
  let #(lost, effects) = controller.recover(env, state)
  let assert [CallModel(3, _, _)] = effects
  controller.snapshot(lost).replies |> should.equal(recorded)
}

/// A record that lost replies keeps the later ones as kept: applying a reply
/// never turns it into a record that holds every reply.
pub fn a_reply_applied_to_a_record_that_lost_replies_is_kept_as_partial_test() {
  let env = env()
  let state =
    controller.State(..begin(env, limits()), replies: run.RepliesMissing([]))
  let #(state, _) =
    step(
      env,
      state,
      controller.ModelReplied(
        1,
        FinalAnswer("done", usage(3)),
        duration.seconds(1),
        None,
      ),
    )
  controller.snapshot(state).replies
  |> should.equal(
    run.RepliesMissing(kept: [
      run.ReplyRecord(
        turn: 1,
        usage: usage(3),
        duration: duration.seconds(1),
        failed: False,
      ),
    ]),
  )
}

/// A reply that reports a negative token count is not applied: the attempt
/// ends as an `InvalidReply` model failure, no reply is recorded, the totals
/// are unchanged, and the state still encodes to a record that decodes.
pub fn a_reply_with_a_negative_token_count_is_a_model_failure_test() {
  let env = env()
  let begun = begin(env, limits())
  let #(state, effects) =
    step(
      env,
      begun,
      controller.ModelReplied(
        1,
        FinalAnswer(
          "done",
          Some(Usage(
            input_tokens: -1,
            output_tokens: 1,
            thought_tokens: None,
            cache_read_tokens: None,
            cache_write_tokens: None,
          )),
        ),
        duration.milliseconds(5),
        None,
      ),
    )
  effects |> should.equal([])
  let assert run.Finished(run.Failed(run.ModelFailed(error))) =
    controller.status(state)
  model.error_kind(error) |> should.equal(model.InvalidReply)
  let snapshot = controller.snapshot(state)
  snapshot.replies |> should.equal(run.EveryReply([]))
  snapshot.usage |> should.equal(controller.snapshot(begun).usage)
  record.decode(record.encode(state)) |> should.equal(Ok(state))
}

/// A reply whose cache reads and writes add up to more than its input is
/// not applied either: the cached share of the input would exceed all of it.
pub fn a_reply_with_more_cached_input_than_input_is_a_model_failure_test() {
  let env = env()
  let begun = begin(env, limits())
  let #(state, effects) =
    step(
      env,
      begun,
      controller.ModelReplied(
        1,
        FinalAnswer(
          "done",
          Some(Usage(
            input_tokens: 10,
            output_tokens: 1,
            thought_tokens: None,
            cache_read_tokens: Some(8),
            cache_write_tokens: Some(3),
          )),
        ),
        duration.milliseconds(5),
        None,
      ),
    )
  effects |> should.equal([])
  let assert run.Finished(run.Failed(run.ModelFailed(error))) =
    controller.status(state)
  model.error_kind(error) |> should.equal(model.InvalidReply)
  let snapshot = controller.snapshot(state)
  snapshot.replies |> should.equal(run.EveryReply([]))
  snapshot.usage |> should.equal(controller.snapshot(begun).usage)
}
