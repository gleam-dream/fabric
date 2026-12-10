import fabric_bench/arm.{type Arm, Code, CodeOnly, Compact, Full, View}
import fabric_bench/provider
import fabric_bench/runner
import fabric_bench/scripted
import fabric_bench/task
import gleam/io
import gleam/list
import gleam/string
import gleeunit
import http_gun
import http_gun/testing as http_testing
import simplifile

pub fn main() -> Nil {
  gleeunit.main()
}

const window = 24_000

fn settings(model_name: String) -> runner.Settings {
  runner.Settings(window:, round: 1, model_name:, gap_ms: 0)
}

fn scripted_run(name: String, arm: Arm) -> runner.Row {
  let assert Ok(task) = task.named(name)
  runner.run(task, arm, scripted.model(), settings("scripted"))
}

// --- scripted runs: every task in every arm ------------------------------------

pub fn the_short_lookup_succeeds_in_every_arm_test() {
  list.each(arm.all(), fn(arm) {
    let row = scripted_run("lookup", arm)
    assert row.success
    assert row.answer == "475.75"
  })
}

pub fn the_sales_summary_succeeds_in_every_arm_through_the_sandbox_test() {
  list.each(arm.all(), fn(arm) {
    let row = scripted_run("sales", arm)
    assert row.success
    // The file stays in the workspace; only the totals reach the model.
    assert row.transcript < 1000
  })
}

pub fn the_full_transcript_outgrows_the_window_on_the_long_tasks_test() {
  list.each(["ledger", "logs"], fn(name) {
    let row = scripted_run(name, Full)
    assert !row.success
    assert string.contains(row.outcome, "context window exceeded")
    assert row.max_view > window
  })
}

pub fn compaction_keeps_the_long_tasks_within_the_window_test() {
  list.each(["ledger", "logs"], fn(name) {
    let row = scripted_run(name, Compact)
    assert row.success
    assert row.max_view <= window
    assert row.transcript > window
    assert row.view_calls == 0
  })
}

pub fn the_view_keeps_the_long_tasks_small_with_notes_and_elisions_test() {
  list.each(["ledger", "logs"], fn(name) {
    let compacted = scripted_run(name, Compact)
    let row = scripted_run(name, View)
    assert row.success
    assert row.transcript > window
    assert row.max_view * 3 < window
    assert row.view_calls > 0
    // The view's requests stay small, so the run reads fewer tokens.
    assert row.input_tokens < compacted.input_tokens
  })
}

pub fn code_calls_the_reads_in_one_turn_on_every_task_test() {
  list.each([Code, CodeOnly], fn(arm) {
    list.each(task.all(), fn(task) {
      let row = scripted_run(task.name, arm)
      assert row.success
      // One lua call, then the answer: the pages never reach the model.
      assert row.turns == 2
      assert row.transcript < 1000
    })
  })
}

pub fn a_wrong_answer_fails_each_check_test() {
  list.each(task.all(), fn(task) {
    assert !task.check("")
    assert !task.check("I could not finish.")
  })
}

// --- recorded live runs, replayed offline ---------------------------------------

fn replayed(name: String) -> Nil {
  replayed_in(name, View, "test/cassettes/" <> arm.cassette(name, View))
}

fn replayed_in(name: String, arm: Arm, path: String) -> Nil {
  let assert Ok(task) = task.named(name)
  let assert Ok(client) = provider.replay(path)
  let model =
    provider.model(
      client,
      provider.recorded_provider,
      provider.replay_key,
      provider.recorded_model,
    )
  let row = runner.run(task, arm, model, settings(provider.recorded_model))
  // Every request matched the recording, in order, and none is left over:
  // a change to what Fabric sends fails here until the run is recorded again.
  let assert Ok(verdict) = http_testing.verify(client)
  http_gun.stop(client)
  assert verdict == http_testing.Verdict([], [], [], 0)
  assert row.success
}

pub fn the_recorded_lookup_replays_test() {
  replayed("lookup")
}

pub fn the_recorded_ledger_replays_test() {
  replayed("ledger")
}

pub fn the_recorded_logs_replay_test() {
  replayed("logs")
}

pub fn the_recorded_sales_replay_test() {
  replayed("sales")
}

// The code_only cassettes are recorded live (`dev/bench-live --record`).
// Until one is, its test says so and passes; once it is, the test replays it.

fn replayed_if_recorded(name: String, arm: Arm) -> Nil {
  let path = "test/cassettes/" <> arm.cassette(name, arm)
  case simplifile.is_file(path) {
    Ok(True) -> replayed_in(name, arm, path)
    _ ->
      io.println(
        "\nskipped: "
        <> path
        <> " is not recorded yet (dev/bench-live --record)",
      )
  }
}

pub fn the_recorded_lookup_replays_in_code_only_test() {
  replayed_if_recorded("lookup", CodeOnly)
}

pub fn the_recorded_ledger_replays_in_code_only_test() {
  replayed_if_recorded("ledger", CodeOnly)
}

pub fn the_recorded_logs_replay_in_code_only_test() {
  replayed_if_recorded("logs", CodeOnly)
}

pub fn the_recorded_sales_replay_in_code_only_test() {
  replayed_if_recorded("sales", CodeOnly)
}
