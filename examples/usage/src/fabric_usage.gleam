//// Runs every usage example once and prints what it shows:
//// `gleam run` from this directory. The tests assert the same results.

import gleam/io
import gleam/list
import gleam/option.{None}
import gleam/string
import sinal/correlation
import usage/correlation as usage_correlation
import usage/failures
import usage/family_budget
import usage/handover
import usage/limits
import usage/reconcile
import usage/recovery
import usage/run_record
import usage/waiting

pub fn main() -> Nil {
  let assert Ok(_) = limits.tuned()
  io.println(
    "limits: tuned bounds build; out of range -> " <> limits.rejected(),
  )
  io.println(
    "failures: missing run -> "
    <> string.inspect(failures.missing_run())
    <> "; retried start -> "
    <> string.inspect(failures.retried_start()),
  )
  let seen = usage_correlation.seen_by_the_run(None)
  io.println(
    "correlation: derived "
    <> correlation.to_string(seen.in_request)
    <> " reached the tool call as "
    <> correlation.to_string(seen.in_tool_call),
  )
  io.println(
    "waiting: caller gave up -> "
    <> string.inspect(waiting.the_caller_gives_up())
    <> "; owner exited -> "
    <> string.inspect(waiting.the_owner_exits()),
  )
  io.println("family budget: " <> string.inspect(family_budget.spent()))
  io.println(
    "reconcile: actions needing it (waiting, cancelled, settled) -> "
    <> string.inspect(reconcile.counts()),
  )
  io.println("recovery: " <> string.inspect(recovery.supervised_sweeper()))
  let shown = handover.shown()
  io.println(
    "handover: "
    <> shown.tool
    <> " "
    <> shown.arguments_json
    <> " handed over as "
    <> shown.key
    <> "; the follow-on run -> "
    <> string.inspect(shown.follow_on),
  )
  let record = run_record.read()
  io.println(
    "run record: "
    <> string.inspect(list.length(record.calls))
    <> " calls, "
    <> case record.model_calls {
      Ok(all) ->
        string.inspect(all.replied)
        <> " replies and "
        <> string.inspect(all.failed)
        <> " failed model calls"
      Error(kept) ->
        string.inspect(kept.replied) <> " replies kept, others lost,"
    }
    <> " over "
    <> string.inspect(record.turns)
    <> " turns; "
    <> record.ending,
  )
}
