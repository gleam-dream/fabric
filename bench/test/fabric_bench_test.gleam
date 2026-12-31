import fabric/model
import fabric/run
import fabric_bench/arm.{type Arm, Code, CodeOnly, Compact, Full, View}
import fabric_bench/price
import fabric_bench/provider
import fabric_bench/runner
import fabric_bench/scripted
import fabric_bench/spend
import fabric_bench/task
import gleam/bit_array
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleam/string
import gleam/time/duration
import gleeunit
import http_gun
import http_gun/config as http_config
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
  let answered =
    list.filter(task.all(), fn(task) {
      case task.goal {
        task.Answer(_) -> True
        task.Writes(_) -> False
      }
    })
  list.each([Code, CodeOnly], fn(arm) {
    list.each(answered, fn(task) {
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

pub fn haiku_prices_a_long_prompt_at_its_own_tier_test() {
  let assert Ok(haiku) = price.of("claude-haiku-5-5")
  let at = fn(input, cache_read, cache_write, output) {
    price.cost(haiku, input:, cache_read:, cache_write:, output:)
    |> price.dollars
  }
  // 100k tokens of prompt is the short tier: 0.10 in, 0.50 out a million.
  assert at(100_000, 0, 0, 10_000) == "0.0150"
  // One more token prices the whole request at five times that.
  assert at(100_001, 0, 0, 10_000) == "0.0750"
  // Cache reads cost 0.1 times input and five-minute writes 1.25 times,
  // at either tier; the prompt counts them.
  assert at(100_000, 60_000, 40_000, 0) == "0.0056"
  assert at(200_000, 120_000, 80_000, 0) == "0.0560"
}

/// A run is priced reply by reply, each at its own prompt's tier.
pub fn a_run_is_priced_per_reply_test() {
  let assert Ok(haiku) = price.of("claude-haiku-5-5")
  let reply = fn(input) {
    run.ReplyRecord(
      turn: 1,
      usage: option.Some(model.Usage(
        input_tokens: input,
        output_tokens: 0,
        thought_tokens: None,
        cache_read_tokens: None,
        cache_write_tokens: None,
      )),
      duration: duration.seconds(1),
      failed: False,
    )
  }
  let assert option.Some(cost) =
    price.run_cost(haiku, run.EveryReply([reply(90_000), reply(110_000)]))
  // 90k at 0.10 and 110k at 0.50, not 200k at either.
  assert price.dollars(cost) == "0.0640"
  assert price.run_cost(haiku, run.RepliesMissing([reply(1)])) == None
  let assert Ok(neon) = price.of("gemini-4-neon")
  // A model with one tier costs the same per reply as over the run.
  let assert option.Some(split) =
    price.run_cost(neon, run.EveryReply([reply(400_000), reply(600_000)]))
  assert price.dollars(split)
    == price.dollars(price.cost(
      neon,
      input: 1_000_000,
      cache_read: 0,
      cache_write: 0,
      output: 0,
    ))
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
    assert !task.check(task, "")
    assert !task.check(task, "I could not finish.")
  })
}

// --- recorded live runs, replayed offline ---------------------------------------

fn replayed(name: String) -> Nil {
  replayed_in(provider.gemini, name, View)
}

/// Replays the cassette of `name` in `arm` of `recording`, which must
/// exist.
fn replayed_in(recording: provider.Recording, name: String, arm: Arm) -> Nil {
  let path =
    provider.cassette_path("test/cassettes", recording, arm.cassette(name, arm))
  let assert Ok(True) = simplifile.is_file(path)
  let assert Ok(task) = task.named(name)
  let assert Ok(client) = provider.replay(path)
  let model =
    provider.model(
      client,
      recording.provider,
      provider.replay_key,
      recording.model,
      [],
    )
  let row =
    runner.run(
      task,
      arm,
      model,
      runner.Settings(
        window: recorded_window,
        round: 1,
        model_name: recording.model,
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
  replayed_in(provider.gemini, name, arm)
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

// The Anthropic cassettes, recorded with Fabric's default five-minute
// prompt cache, replay its cache marks byte for byte. The ledger task's
// view run elides pages its thinking turns read, so its requests send
// those turns without their thinking (llm_wire 0.5.1).

pub fn the_recorded_anthropic_runs_replay_test() {
  list.each(
    [
      #("lookup", View),
      #("lookup", Code),
      #("lookup", CodeOnly),
      #("sales", View),
      #("sales", Code),
      #("sales", CodeOnly),
      #("logs", Code),
      #("logs", CodeOnly),
      #("ledger", View),
      #("ledger", Code),
      #("ledger", CodeOnly),
    ],
    fn(run) { replayed_in(provider.anthropic_recording, run.0, run.1) },
  )
}

// --- Anthropic, offline ------------------------------------------------------------

/// Every request of every arm and task, as the Anthropic adapter prepares
/// it: the scripted model answers, and each request it is sent also goes
/// through the Anthropic model to an offline client that answers nothing.
/// A request llm_wire refused to prepare, a cache mark on a block
/// Anthropic does not accept among them, would never reach the client.
pub fn every_anthropic_request_prepares_with_its_cache_marks_test() {
  list.each(task.all(), fn(task) {
    list.each(arm.all(), fn(arm) {
      let assert Ok(client) =
        http_testing.playback(http_testing.script([]), http_config.default())
      let anthropic =
        provider.model(
          client,
          provider.Anthropic,
          provider.replay_key,
          provider.anthropic_recording.model,
          [],
        )
      let failures = process.new_subject()
      let both =
        model.new(fn(request) {
          case model.call(anthropic, request) {
            Error(error) -> process.send(failures, model.error_detail(error))
            Ok(_) -> Nil
          }
          model.call(scripted.model(), request)
        })
      let _row = runner.run(task, arm, both, settings("scripted"))
      let assert Ok(verdict) = http_testing.verify(client)
      http_gun.stop(client)
      // The full arm outgrows the window on the long tasks, as it does
      // without Anthropic; its requests up to then are checked.
      assert verdict.dropped == 0
      // Each call failed only because the offline client had no answer.
      let calls = drain(failures, [])
      assert list.length(calls) == list.length(verdict.exhausted)
      assert calls != []
      list.each(verdict.exhausted, fn(request) {
        let assert Ok(body) = bit_array.to_string(request.body)
        assert string.contains(
          body,
          "\"cache_control\":{\"type\":\"ephemeral\"}",
        )
      })
    })
  })
}

fn drain(subject: process.Subject(a), taken: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(item) -> drain(subject, [item, ..taken])
    Error(Nil) -> list.reverse(taken)
  }
}

// --- the spend cap -------------------------------------------------------------------

pub fn the_spend_cap_reads_whole_and_fractional_dollars_test() {
  assert spend.dollars("3") == Ok(3.0)
  assert spend.dollars("0.25") == Ok(0.25)
  assert spend.dollars("three") == Error(Nil)
}

pub fn the_spend_cap_refuses_calls_once_reached_test() {
  let assert Ok(neon) = price.of("gemini-4-neon")
  let assert Ok(task) = task.named("lookup")
  // Each reply is priced as it arrives; a cap above the run's cost lets
  // it finish.
  let assert Ok(spent) = spend.start(1.0)
  let row =
    runner.run(
      task,
      View,
      spend.capped(scripted.model(), spent, neon),
      settings("gemini-4-neon"),
    )
  assert row.success
  let assert option.Some(cost) = row.cost
  assert spend.total(spent) == cost
  // A cap already reached refuses the call without sending it.
  let sent = process.new_subject()
  let counted =
    model.new(fn(request) {
      process.send(sent, Nil)
      model.call(scripted.model(), request)
    })
  let assert Ok(none) = spend.start(0.0)
  let refused =
    runner.run(task, View, spend.capped(counted, none, neon), settings("x"))
  assert !refused.success
  assert string.contains(refused.outcome, "spend cap")
  assert process.receive(sent, 0) == Error(Nil)
}

/// A failed call that reported tokens counts against the cap at the cost the
/// run reports for it.
pub fn the_spend_cap_counts_failed_calls_test() -> Nil {
  let assert Ok(neon) = price.of("gemini-4-neon")
  let assert Ok(task) = task.named("lookup")
  let refused =
    model.error(model.Rejected, "no")
    |> model.with_usage(model.Usage(
      1_000_000,
      10,
      option.None,
      option.None,
      option.None,
    ))
  let assert Ok(spent) = spend.start(1000.0)
  let row =
    runner.run(
      task,
      View,
      spend.capped(model.new(fn(_) { Error(refused) }), spent, neon),
      settings("gemini-4-neon"),
    )
  assert !row.success
  let assert option.Some(cost) = row.cost
  assert cost >. 0.0
  assert spend.total(spent) == cost
}

/// A count that no provider can have reported never gives money back.
pub fn the_spend_cap_never_falls_test() -> Nil {
  let assert Ok(neon) = price.of("gemini-4-neon")
  let assert Ok(task) = task.named("lookup")
  let broken =
    model.error(model.Rejected, "no")
    |> model.with_usage(model.Usage(
      0,
      -1_000_000,
      option.None,
      option.None,
      option.None,
    ))
  let assert Ok(spent) = spend.start(1000.0)
  let row =
    runner.run(
      task,
      View,
      spend.capped(model.new(fn(_) { Error(broken) }), spent, neon),
      settings("gemini-4-neon"),
    )
  assert !row.success
  assert spend.total(spent) == 0.0
}

// --- llm_wire's limits ---------------------------------------------------------------

/// A request over llm_wire's 1 MiB default is refused before it is sent;
/// with `provider.raised_limits` it goes out. Both limits pass through the
/// same `llm_wire.with_limit`.
pub fn raised_limits_let_a_request_past_one_mebibyte_test() {
  let assert Ok(task) = task.named("lookup")
  let first = process.new_subject()
  let capture =
    model.new(fn(request) {
      process.send(first, request)
      model.call(scripted.model(), request)
    })
  let _row = runner.run(task, View, capture, settings("scripted"))
  let assert Ok(request) = process.receive(first, 0)
  let large =
    model.Request(..request, messages: [
      model.UserMessage(string.repeat("x", 2_000_000)),
    ])
  let sent = fn(limits) {
    let assert Ok(client) =
      http_testing.playback(http_testing.script([]), provider.http())
    let anthropic =
      provider.model(
        client,
        provider.Anthropic,
        provider.replay_key,
        provider.anthropic_recording.model,
        limits,
      )
    let _ = model.call(anthropic, large)
    let assert Ok(verdict) = http_testing.verify(client)
    http_gun.stop(client)
    list.length(verdict.exhausted)
  }
  assert sent([]) == 0
  assert sent(provider.raised_limits) == 1
}
