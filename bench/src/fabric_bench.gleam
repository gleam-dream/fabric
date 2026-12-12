//// The benchmark runner. `dev/bench-live` at the repository root runs it
//// against a provider; with no provider it runs the scripted model
//// offline. It reads its settings from the environment:
////
//// - `BENCH_PROVIDER`: `scripted` (default), `google`, `openai` or
////   `anthropic`. A provider's key comes from its own variable
////   (`GEMINI_API_KEY`, `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`).
//// - `BENCH_MODEL`: the model id; each provider has a default.
//// - `BENCH_TASKS`: `lookup,ledger,logs,sales` by default; `refunds` and
////   `refunds_large` name the refund desk at its two sizes (ADR 0046).
//// - `BENCH_ARMS`: `full,compact,view,code,code_only` by default.
//// - `BENCH_ROUNDS` (1), `BENCH_WINDOW` (48000), `BENCH_GAP_MS` (0).
//// - `BENCH_OUT`: the JSON Lines file rows are appended to. After the
////   runs, each arm's total cost at the price table (`fabric_bench/price`)
////   is printed, for a model the table prices, unless a run of the arm has
////   a reply without usage (`unreported_replies`), whose cost is unknown.
//// - `BENCH_RECORD`: a directory; each run records its exchanges to
////   `<task>.json` there for the view arm and `<task>-<arm>.json` for a
////   code arm (`cassette`), in the folder of its recording
////   (`provider.recordings`: Gemini at the top, Anthropic in `anthropic/`).
////   Recording takes one round of the view and code arms only, of a model
////   the replay tests replay.
//// - `BENCH_RAISE_LIMITS`: `1` raises llm_wire's reply-block and request-size
////   limits (`provider.raised_limits`) for every model of the invocation.
//// - `BENCH_SPEND_CAP_USD`: the most live runs may spend, over every run
////   of the invocation, at the price table. A call once it is reached is
////   refused without being sent and fails its run (`fabric_bench/spend`).

import envoy
import fabric/model
import fabric_bench/arm.{type Arm}
import fabric_bench/price
import fabric_bench/provider
import fabric_bench/runner
import fabric_bench/scripted
import fabric_bench/spend
import fabric_bench/task
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import http_gun
import llm_wire/limit
import simplifile

pub fn main() -> Nil {
  case start() {
    Ok(Nil) -> Nil
    Error(problem) -> {
      io.println_error("fabric_bench: " <> problem)
      halt(1)
    }
  }
}

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil

/// `provider.raised_limits` when `BENCH_RAISE_LIMITS` is `1`, else none.
fn wire_limits() -> List(#(limit.Limit, Int)) {
  case envoy.get("BENCH_RAISE_LIMITS") {
    Ok("1") -> provider.raised_limits
    _ -> []
  }
}

fn setting(name: String, default: String) -> String {
  envoy.get(name) |> result.unwrap(default)
}

fn number(name: String, default: Int) -> Result(Int, String) {
  case envoy.get(name) {
    Error(Nil) -> Ok(default)
    Ok(text) ->
      int.parse(text) |> result.replace_error(name <> " is not a number")
  }
}

fn start() -> Result(Nil, String) {
  use window <- result.try(number("BENCH_WINDOW", 48_000))
  use rounds <- result.try(number("BENCH_ROUNDS", 1))
  use gap_ms <- result.try(number("BENCH_GAP_MS", 0))
  use tasks <- result.try(
    setting("BENCH_TASKS", "lookup,ledger,logs,sales")
    |> string.split(",")
    |> list.try_map(fn(name) {
      task.named(name) |> result.replace_error("unknown task " <> name)
    }),
  )
  use arms <- result.try(
    setting("BENCH_ARMS", "full,compact,view,code,code_only")
    |> string.split(",")
    |> list.try_map(fn(name) {
      arm.parse(name) |> result.replace_error("unknown arm " <> name)
    }),
  )
  let out = setting("BENCH_OUT", "bench-results.jsonl")
  let record = envoy.get("BENCH_RECORD")
  use <- guard(
    result.is_ok(record)
      && {
      rounds != 1
      || list.any(arms, fn(arm) { arm == arm.Full || arm == arm.Compact })
    },
    "BENCH_RECORD records one round of the view and code arms: set BENCH_ARMS to some of view,code,code_only and BENCH_ROUNDS=1",
  )
  // A cassette replays at llm_wire's default limits, so it is recorded at them.
  use <- guard(
    result.is_ok(record) && wire_limits() != [],
    "BENCH_RECORD records at llm_wire's default limits, which the replays use: unset BENCH_RAISE_LIMITS",
  )
  use source <- result.try(source(setting("BENCH_PROVIDER", "scripted")))
  use source <- result.try(capped(source, envoy.get("BENCH_SPEND_CAP_USD")))
  use rows <- result.try(
    list.try_map(tasks, fn(task) {
      list.try_map(arms, fn(arm) {
        list.try_map(rounds_up_to(rounds), fn(round) {
          use row <- result.try(case record {
            Ok(directory) ->
              recorded(source, task, arm, round, window, gap_ms, directory)
            Error(Nil) -> once(source, task, arm, round, window, gap_ms)
          })
          let line = json.to_string(runner.to_json(row))
          io.println(line)
          simplifile.append(out, line <> "\n")
          |> result.map_error(fn(error) {
            "cannot write " <> out <> ": " <> simplifile.describe_error(error)
          })
          |> result.replace(row)
        })
      })
      |> result.map(list.flatten)
    })
    |> result.map(list.flatten),
  )
  list.each(arms, fn(arm) {
    case cost_of(list.filter(rows, fn(row) { row.arm == arm.name(arm) })) {
      Some(#(runs, total)) ->
        io.println(
          "cost "
          <> arm.name(arm)
          <> ": "
          <> price.dollars(total)
          <> " USD over "
          <> int.to_string(runs)
          <> " runs",
        )
      None -> Nil
    }
  })
  Ok(Nil)
}

/// The number of `rows` and their total cost, when every one was priced.
fn cost_of(rows: List(runner.Row)) -> Option(#(Int, Float)) {
  list.try_fold(rows, #(0, 0.0), fn(sum, row) {
    case row.cost {
      Some(cost) -> Ok(#(sum.0 + 1, sum.1 +. cost))
      None -> Error(Nil)
    }
  })
  |> option.from_result
  |> option.then(fn(sum) {
    case sum.0 {
      0 -> None
      _ -> Some(sum)
    }
  })
}

fn guard(refused: Bool, problem: String, next: fn() -> Result(a, String)) {
  case refused {
    True -> Error(problem)
    False -> next()
  }
}

/// Where a run's model comes from. `wrap` is applied to a live model, to
/// cap its spend.
type Source {
  Scripted
  Live(
    provider: provider.Provider,
    key: String,
    model: String,
    wrap: fn(model.Model) -> model.Model,
  )
}

/// `source` with its spend capped at `cap` US dollars over every run of
/// this invocation, when a cap is given (`BENCH_SPEND_CAP_USD`).
fn capped(source: Source, cap: Result(String, Nil)) -> Result(Source, String) {
  case source, cap {
    _, Error(Nil) -> Ok(source)
    Scripted, Ok(_) -> Error("BENCH_SPEND_CAP_USD needs a live provider")
    Live(model: name, ..), Ok(text) -> {
      use cap <- result.try(
        spend.dollars(text)
        |> result.replace_error(
          "BENCH_SPEND_CAP_USD is not a number like 3 or 1.5",
        ),
      )
      use at <- result.try(
        price.of(name)
        |> result.replace_error(
          "BENCH_SPEND_CAP_USD needs a price for " <> name,
        ),
      )
      use spent <- result.try(spend.start(cap))
      Ok(Live(..source, wrap: spend.capped(_, spent, at)))
    }
  }
}

fn source(name: String) -> Result(Source, String) {
  case name {
    "scripted" -> Ok(Scripted)
    _ -> {
      use chosen <- result.try(
        provider.parse(name)
        |> result.replace_error("unknown provider " <> name),
      )
      let variable = provider.key_variable(chosen)
      use key <- result.try(
        envoy.get(variable) |> result.replace_error(variable <> " is not set"),
      )
      Ok(
        Live(
          chosen,
          key,
          setting("BENCH_MODEL", provider.default_model(chosen)),
          fn(model) { model },
        ),
      )
    }
  }
}

fn settings(source: Source, round: Int, window: Int, gap_ms: Int) {
  let model_name = case source {
    Scripted -> "scripted"
    Live(model:, ..) -> model
  }
  runner.Settings(window:, round:, model_name:, gap_ms:)
}

fn once(
  source: Source,
  task: task.Task,
  arm: Arm,
  round: Int,
  window: Int,
  gap_ms: Int,
) -> Result(runner.Row, String) {
  let settings = settings(source, round, window, gap_ms)
  case source {
    Scripted -> Ok(runner.run(task, arm, scripted.model(), settings))
    Live(provider:, key:, model:, wrap:) -> {
      use client <- result.try(provider.live())
      let row =
        runner.run(
          task,
          arm,
          wrap(provider.model(client, provider, key, model, wire_limits())),
          settings,
        )
      http_gun.stop(client)
      Ok(row)
    }
  }
}

fn recorded(
  source: Source,
  task: task.Task,
  arm: Arm,
  round: Int,
  window: Int,
  gap_ms: Int,
  directory: String,
) -> Result(runner.Row, String) {
  case source {
    Scripted -> Error("BENCH_RECORD needs a live provider")
    // The recording is written beside the cassette and replaces it only
    // when the run's answer passes the task's check: a replay test needs a
    // run that succeeded.
    Live(provider:, key:, model:, wrap:) -> {
      use replayed <- result.try(
        provider.recording(provider, model)
        |> result.replace_error(
          "the replay tests expect no cassettes of "
          <> model
          <> "; add it to provider.recordings to record it",
        ),
      )
      let path =
        provider.cassette_path(
          directory,
          replayed,
          arm.cassette(task.name, arm),
        )
      let fresh = path <> ".recording"
      use recording <- result.try(provider.record(fresh))
      let row =
        runner.run(
          task,
          arm,
          wrap(provider.model(
            recording.client,
            provider,
            key,
            model,
            wire_limits(),
          )),
          settings(source, round, window, gap_ms),
        )
      use _ <- result.try(provider.finish(recording))
      case row.success {
        True ->
          simplifile.rename(fresh, path)
          |> result.map_error(fn(error) {
            "cannot replace "
            <> path
            <> ": "
            <> simplifile.describe_error(error)
          })
          |> result.replace(row)
        // A failed run's exchanges are kept beside the cassette, which
        // is unchanged, so the request a provider refused can be read.
        False -> {
          let failed = path <> ".failed"
          let kept = case simplifile.rename(fresh, failed) {
            Ok(Nil) -> "; its exchanges are in " <> failed
            Error(_) -> ""
          }
          io.println_error(
            "fabric_bench: "
            <> task.name
            <> " failed its check ("
            <> row.outcome
            <> "); its cassette is unchanged"
            <> kept,
          )
          Ok(row)
        }
      }
    }
  }
}

fn rounds_up_to(rounds: Int) -> List(Int) {
  case rounds < 1 {
    True -> []
    False -> list.append(rounds_up_to(rounds - 1), [rounds])
  }
}
