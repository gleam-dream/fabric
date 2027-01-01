import fabric
import fabric/budget
import fabric/model
import fabric/run
import fabric/store
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleeunit
import gleeunit/should
import sinal/correlation
import usage/codecs
import usage/correlation as usage_correlation
import usage/failures
import usage/family_budget
import usage/handover
import usage/limits
import usage/managed_view
import usage/reads
import usage/reconcile
import usage/recovery
import usage/run_record
import usage/screen
import usage/summarize
import usage/support
import usage/waiting
import usage/wrapping as usage_wrapping

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn tuned_bounds_build_test() {
  let assert Ok(_) = limits.tuned()
}

pub fn every_bound_out_of_range_is_reported_at_once_test() {
  let line = limits.rejected()
  let assert True = string.contains(line, "agent.with_max_turns")
  let assert True = string.contains(line, "agent.with_max_concurrency")
}

pub fn a_missing_run_is_not_found_test() {
  failures.missing_run() |> should.equal(fabric.NotFound)
}

pub fn a_retried_start_is_refused_and_says_whether_it_is_the_same_start_test() {
  failures.retried_start() |> should.equal(#(fabric.Refused, True))
}

pub fn recovering_a_sub_agent_by_its_id_is_refused_and_names_its_root_test() {
  failures.sub_agent_recovery() |> should.equal(#(fabric.Refused, True))
}

pub fn a_model_failure_says_whether_to_retry_test() {
  let #(retryable, text) = failures.model_failure()
  let assert True = retryable
  let assert True = string.contains(text, "overloaded")
}

pub fn the_chosen_correlation_reaches_the_request_and_the_tool_call_test() {
  let chosen = correlation.from_key("request-7")
  usage_correlation.seen_by_the_run(Some(chosen))
  |> should.equal(usage_correlation.Seen(chosen, chosen))
}

pub fn a_derived_correlation_is_shared_by_the_run_and_differs_between_runs_test() {
  let first = usage_correlation.seen_by_the_run(None)
  let second = usage_correlation.seen_by_the_run(None)
  first.in_request |> should.equal(first.in_tool_call)
  let assert True = first.in_request != second.in_request
}

pub fn a_caller_that_gives_up_cancels_the_run_test() {
  waiting.the_caller_gives_up() |> should.equal(run.Finished(run.Cancelled))
}

pub fn a_run_is_cancelled_when_its_owner_exits_test() {
  waiting.the_owner_exits() |> should.equal(run.Finished(run.Cancelled))
}

pub fn a_spent_family_budget_ends_the_run_test() {
  family_budget.spent()
  |> should.equal(
    run.Finished(run.BudgetExhausted(run.FamilyLimit(budget.WorkLimit(2)))),
  )
}

pub fn stored_evidence_settles_an_uncertain_effect_after_cancellation_test() {
  reconcile.counts() |> should.equal(#(1, 1, 0))
}

pub fn a_sweeper_runs_under_a_leased_store_test() {
  recovery.supervised_sweeper()
  |> should.equal(run.Finished(run.Completed("done")))
}

pub fn a_sweeper_needs_a_leased_store_test() {
  let assert True = string.contains(recovery.needs_a_leased_store(), "lease")
}

pub fn the_summarizer_returns_the_models_answer_test() {
  summarize.summarize(support.answering("A short summary."), "A long text.")
  |> should.equal(Ok(run.Finished(run.Completed("A short summary."))))
}

pub fn a_handed_over_call_ends_the_run_and_a_fresh_follow_on_run_tells_test() {
  let shown = handover.shown()
  shown.tool |> should.equal("refund_fee")
  shown.arguments_json |> should.equal("{\"amount\":80.0}")
  let assert True = string.ends_with(shown.key, "/1.c1")
  let assert Ok(action) = run.parse_action_ref(shown.key)
  run.action_ref_to_string(action) |> should.equal(shown.key)
  let assert run.Finished(run.HandedOver(tool: "refund_fee", ..)) =
    shown.first_run
  // The follow-on run starts fresh: its transcript is its one prompt,
  // built from the customer as read now with the decision in it, and its
  // answer. Nothing of the handed-over run is in it.
  let told =
    "Sent to ana@new.example: finance decided her refund: refunded 60.00."
  shown.follow_on_transcript
  |> should.equal([
    model.UserMessage(
      "Tell Ana at ana@new.example that finance decided her refund: refunded 60.00.",
    ),
    model.AssistantMessage(model.AssistantTurn(told, [], None)),
  ])
  shown.follow_on |> should.equal(run.Finished(run.Completed(told)))
}

pub fn each_follow_on_run_starts_under_the_id_retained_from_the_key_test() {
  // A follow-on run's id comes from the filed key before it starts, so a
  // retry after an unconfirmed start names the same run.
  let shown = handover.shown()
  shown.follow_on_id
  |> should.equal(run.id_from_parts("told", [shown.key]))
  shown.continued_id
  |> should.equal(run.id_from_parts("continued", [shown.key]))
}

pub fn a_short_wait_may_continue_the_handed_over_history_test() {
  let shown = handover.shown()
  shown.continued
  |> should.equal(run.Finished(run.Completed("Refund: refunded 60.00")))
}

/// What the model saw after asking to pay `to` with a desk that may pay
/// `accounts`: the tool's result, or the refusal of an unknown payee.
fn paid(accounts: List(String), to: String) -> String {
  let arguments =
    "{\"to\":\"" <> to <> "\",\"lines\":[{\"memo\":\"rent\",\"cents\":100}]}"
  let model =
    support.calling_once("transfer", arguments, fn(seen) {
      string.join(seen, " | ")
    })
  let assert Ok(payer) = codecs.payer(model, accounts)
  let runs = store.in_memory(process.new_name("usage-codecs"))
  let assert Ok(Nil) = store.start(runs)
  let assert Ok(handle) =
    fabric.start(
      runs,
      payer,
      id: run.new_id(),
      context: Nil,
      prompt: "pay",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(seen))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(Nil) = store.stop(runs)
  seen
}

pub fn a_run_pays_one_of_its_own_accounts_test() {
  paid(["ada", "bob"], "ada") |> should.equal("paid ada")
}

pub fn a_payee_outside_the_runs_accounts_is_refused_test() {
  let seen = paid(["ada"], "eve")
  let assert False = string.contains(seen, "paid")
}

pub fn a_desk_with_a_repeated_account_is_refused_test() {
  let model = support.answering("done")
  let assert Error(_) = codecs.payer(model, ["ada", "ada"])
}

pub fn a_rested_run_reads_its_calls_replies_and_totals_test() {
  let read = run_record.read()
  read.calls
  |> should.equal([
    run_record.Call(
      turn: 1,
      tool: "echo",
      arguments_json: "{\"text\":\"hello\"}",
      state: run.Succeeded("\"hello\"", []),
    ),
  ])
  let assert Ok(run_record.Counted(replied: 2, failed: 0, ..)) =
    read.model_calls
  read.turns |> should.equal(2)
  read.ending |> should.equal("the run completed")
  read.usage |> should.equal(run.TokenUsage(20, 10, 0, None, None, None))
}

pub fn a_repeated_read_is_answered_from_the_run_test() {
  reads.read_twice()
  |> should.equal(reads.Reads(
    results: ["10000", "10000"],
    recalled_from: [None, Some(run.ActionId(1, "first"))],
    ledger_reads: 1,
  ))
}

pub fn the_reads_example_stops_its_ledger_test() {
  reads.ledger_stops() |> should.be_true
}

pub fn a_wrapped_model_sends_the_changed_request_test() {
  let #(answer, prompt) = usage_wrapping.answer_and_prompt()
  assert answer == "done"
  assert prompt == "You help.\nAnswer in one word."
}

pub fn a_wrapper_shortens_the_time_of_its_model_test() -> Nil {
  let given = usage_wrapping.time_given(duration.seconds(30), _)
  assert given(run.After(duration.seconds(10))) == Some(duration.seconds(10))
  assert given(run.After(duration.seconds(60))) == Some(duration.seconds(30))
  assert given(run.Infinity) == Some(duration.seconds(30))
}

pub fn a_conversation_continues_from_the_view_and_recalls_the_page_test() {
  let continued = managed_view.continue_the_conversation()
  continued.answer |> should.equal(managed_view.page())
  // The stored history holds a stub in place of the page, naming the first
  // run's record, which keeps it.
  list.any(continued.stored, fn(message) {
    case message {
      model.ElidedResultMessage(..) -> True
      _ -> False
    }
  })
  |> should.be_true
  list.any(continued.stored, fn(message) {
    case message {
      model.ToolResultMessage(_, content, _) -> content == managed_view.page()
      _ -> False
    }
  })
  |> should.be_false
}

pub fn a_model_with_a_view_sees_its_edits_while_the_record_keeps_all_test() {
  let seen = managed_view.read_note_and_elide()
  seen.recorded |> should.equal([managed_view.page(), "(empty)", "(empty)"])
  let assert [page, note, elided] = seen.last_request
  string.ends_with(
    page,
    "elided; view_recall {\"handle\": \"x1.1\"} brings it back",
  )
  |> should.be_true
  string.ends_with(note, "\nThe page repeats itself.") |> should.be_true
  string.ends_with(elided, "\nelided x1") |> should.be_true
}

pub fn a_click_returns_its_screenshot_beside_its_output_test() {
  screen.click_and_look(screen.working_screen())
  |> should.equal(screen.Seen(
    actions: [
      Ok(#("{\"x\":412,\"y\":230,\"screenshot_error\":null}", ["image/png"])),
    ],
    answer: Ok("I see the screen"),
  ))
}

pub fn a_failed_screenshot_is_reported_not_retried_test() {
  screen.click_and_look(screen.blank_screen())
  |> should.equal(screen.Seen(
    actions: [
      Ok(#("{\"x\":412,\"y\":230,\"screenshot_error\":\"no frame\"}", [])),
    ],
    answer: Ok("I clicked blind"),
  ))
}

pub fn a_failed_click_stays_in_what_the_run_left_test() {
  screen.click_and_look(screen.gone_screen())
  |> should.equal(screen.Seen(
    actions: [Error("{\"error\":\"display gone\"}")],
    answer: Ok("I clicked blind"),
  ))
}
