import fabric/model
import fabric_bench/arm.{type Arm, Code, CodeOnly, Compact, Full, View}
import fabric_bench/price
import fabric_bench/provider
import fabric_bench/runner
import fabric_bench/scripted
import fabric_bench/task
import gleam/list
import gleam/option.{None}
import gleam/string
import gleeunit
import http_gun
import http_gun/testing as http_testing
import simplifile

pub fn main() -> Nil {
  gleeunit.main()
}

/// The window of the scripted runs, small enough that the long tasks
/// outgrow it.
const window = 24_000

fn settings(model_name: String) -> runner.Settings {
  runner.Settings(window:, round: 1, model_name:, gap_ms: 0)
}

/// The window the cassettes were recorded at, `dev/bench-live`'s default:
/// room for the replay data Gemini's turns carry (ADR 0045).
const recorded_window = 48_000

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

pub fn cached_input_costs_its_own_rate_test() {
  let assert Ok(neon) = price.of("gemini-4-neon")
  // 1M input, of which 600k read from the cache, and 100k output.
  price.cost(
    neon,
    input: 1_000_000,
    cache_read: 600_000,
    cache_write: 0,
    output: 100_000,
  )
  |> price.dollars
  |> fn(cost) {
    assert cost == "2.7900"
  }
}

pub fn dollars_have_four_decimals_test() {
  assert price.dollars(0.0005) == "0.0005"
  assert price.dollars(0.00049) == "0.0005"
  assert price.dollars(0.0) == "0.0000"
  assert price.dollars(12.3) == "12.3000"
}

pub fn a_run_with_an_unreported_reply_has_no_cost_test() {
  let assert Ok(task) = task.named("lookup")
  // The scripted model's replies, the last without its usage.
  let unreported =
    model.new(fn(request) {
      case model.call(scripted.model(), request) {
        Ok(model.FinalAnswer(text, _)) -> Ok(model.FinalAnswer(text, None))
        other -> other
      }
    })
  let row = runner.run(task, View, unreported, settings("gemini-4-neon"))
  assert row.success
  assert row.unreported_replies == 1
  assert row.cost == None
  let priced =
    runner.run(task, View, scripted.model(), settings("gemini-4-neon"))
  assert priced.unreported_replies == 0
  assert priced.cost != None
}

pub fn a_model_without_a_price_has_no_cost_test() {
  let row = scripted_run("lookup", View)
  assert row.cost == option.None
  assert price.of("scripted") == Error(Nil)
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
  let row =
    runner.run(
      task,
      arm,
      model,
      runner.Settings(
        window: recorded_window,
        round: 1,
        model_name: provider.recorded_model,
        gap_ms: 0,
      ),
    )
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

// The code and code_only cassettes are recorded live
// (`dev/bench-live --record`); each must exist.

fn replayed_recorded(name: String, arm: Arm) -> Nil {
  let path = "test/cassettes/" <> arm.cassette(name, arm)
  let assert Ok(True) = simplifile.is_file(path)
  replayed_in(name, arm, path)
}

pub fn the_recorded_lookup_replays_in_code_only_test() {
  replayed_recorded("lookup", CodeOnly)
}

pub fn the_recorded_ledger_replays_in_code_only_test() {
  replayed_recorded("ledger", CodeOnly)
}

pub fn the_recorded_logs_replay_in_code_only_test() {
  replayed_recorded("logs", CodeOnly)
}

pub fn the_recorded_sales_replay_in_code_only_test() {
  replayed_recorded("sales", CodeOnly)
}

pub fn the_recorded_lookup_replays_in_code_test() {
  replayed_recorded("lookup", Code)
}

pub fn the_recorded_ledger_replays_in_code_test() {
  replayed_recorded("ledger", Code)
}

pub fn the_recorded_logs_replay_in_code_test() {
  replayed_recorded("logs", Code)
}

pub fn the_recorded_sales_replay_in_code_test() {
  replayed_recorded("sales", Code)
}
