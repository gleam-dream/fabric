//// Grades a Claude Code run of the refund desk (ADR 0046) and prints its
//// results row. `dev/bench-claude-code` runs the session and then this,
//// from the bench directory:
////
//// ```sh
//// erl -pa build/dev/erlang/*/ebin -noinput \
////   -eval 'fabric_bench@refunds@claude_code:main()' \
////   -extra TASK ROUND KEY_PATH LOG_PATH CLI_JSON_PATH CLI_VERSION MODEL
//// ```
////
//// The row has the shape of the Fabric runner's (`runner.to_json`), as far
//// as it applies, with the arm `claude_code` and the CLI's version. Usage,
//// turns, cost and durations come from the CLI's JSON result: tokens are
//// summed over its `modelUsage` (every model the session called, as
//// `total_cost_usd` counts them), or read from `usage` when that is
//// missing. `input_tokens` counts cached input too, as Fabric's rows do.
//// The columns about Fabric's window and view (`window`, `max_view`,
//// `transcript`, `view_calls`, `unreported_replies`) are `null`. A result
//// the CLI did not write, or could not finish, still gets a row graded on
//// its write log, with `null` usage and cost when they are unknown.
////
//// `prompt()` prints the task's prompt, the one Fabric's arms get
//// (`task.refunds_prompt`), for the script to pass to the session.

import fabric_bench/refunds/grade
import fabric_bench/runner
import fabric_bench/task
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/charlist.{type Charlist}
import gleam/float
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import simplifile

pub fn main() -> Nil {
  case row(list.map(plain_arguments(), charlist.to_string)) {
    Ok(row) -> {
      io.println(json.to_string(row))
      halt(0)
    }
    Error(problem) -> {
      io.println_error("claude_code: " <> problem)
      halt(2)
    }
  }
}

/// Prints the refund desk's prompt.
pub fn prompt() -> Nil {
  io.println(task.refunds_prompt)
  halt(0)
}

@external(erlang, "init", "get_plain_arguments")
fn plain_arguments() -> List(Charlist)

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil

fn row(arguments: List(String)) -> Result(json.Json, String) {
  case arguments {
    [task, round, key_path, log_path, output_path, version, model] -> {
      use round <- result.try(
        int.parse(round) |> result.replace_error("the round is not a number"),
      )
      use key <- result.try(read(key_path))
      use key <- result.try(grade.parse_key(key))
      // No log: the session made no write.
      let log = simplifile.read(log_path) |> result.unwrap("")
      use score <- result.try(grade.grade(key, log))
      let output = simplifile.read(output_path) |> result.unwrap("")
      Ok(to_json(task, round, model, version, score, parse_result(output)))
    }
    _ ->
      Error(
        "usage: TASK ROUND KEY_PATH LOG_PATH CLI_JSON_PATH CLI_VERSION MODEL",
      )
  }
}

fn read(path: String) -> Result(String, String) {
  simplifile.read(path) |> result.replace_error("cannot read " <> path)
}

/// What the CLI's JSON result says about the run.
pub type Session {
  Session(
    /// `completed`, or the result's `subtype` when it ended otherwise.
    outcome: String,
    answer: String,
    turns: Int,
    usage: Usage,
    cost: Float,
    api_ms: Int,
    wall_ms: Int,
  )
}

pub type Usage {
  Usage(input: Int, cache_read: Int, cache_write: Int, output: Int)
}

/// Reads the CLI's `--output-format json` result.
pub fn parse_result(output: String) -> Result(Session, String) {
  let number =
    decode.one_of(decode.int, [decode.float |> decode.map(float.round)])
  let price =
    decode.one_of(decode.float, [decode.int |> decode.map(int.to_float)])
  let usage = {
    use input <- decode.optional_field("input_tokens", 0, number)
    use read <- decode.optional_field("cache_read_input_tokens", 0, number)
    use write <- decode.optional_field("cache_creation_input_tokens", 0, number)
    use output <- decode.optional_field("output_tokens", 0, number)
    decode.success(Usage(input, read, write, output))
  }
  let model_usage = {
    use input <- decode.optional_field("inputTokens", 0, number)
    use read <- decode.optional_field("cacheReadInputTokens", 0, number)
    use write <- decode.optional_field("cacheCreationInputTokens", 0, number)
    use output <- decode.optional_field("outputTokens", 0, number)
    decode.success(Usage(input, read, write, output))
  }
  let decoder = {
    use kind <- decode.field("type", decode.string)
    use subtype <- decode.field("subtype", decode.string)
    use is_error <- decode.optional_field("is_error", False, decode.bool)
    use answer <- decode.optional_field("result", "", decode.string)
    use turns <- decode.field("num_turns", number)
    use cost <- decode.field("total_cost_usd", price)
    use api_ms <- decode.optional_field("duration_api_ms", 0, number)
    use wall_ms <- decode.optional_field("duration_ms", 0, number)
    use usage <- decode.optional_field("usage", Usage(0, 0, 0, 0), usage)
    use by_model <- decode.optional_field(
      "modelUsage",
      dict.new(),
      decode.dict(decode.string, model_usage),
    )
    let usage = case dict.values(by_model) {
      [] -> usage
      models -> list.fold(models, Usage(0, 0, 0, 0), add)
    }
    case kind {
      "result" ->
        decode.success(Session(
          outcome: case subtype, is_error {
            "success", False -> "completed"
            "success", True -> "error"
            other, _ -> other
          },
          answer:,
          turns:,
          usage:,
          cost:,
          api_ms:,
          wall_ms:,
        ))
      _ ->
        decode.failure(
          Session("", "", 0, Usage(0, 0, 0, 0), 0.0, 0, 0),
          "a result",
        )
    }
  }
  case string.trim(output) {
    "" -> Error("the CLI wrote no result")
    text ->
      json.parse(text, decoder)
      |> result.replace_error("the CLI's output is not a JSON result")
  }
}

fn add(sum: Usage, usage: Usage) -> Usage {
  Usage(
    input: sum.input + usage.input,
    cache_read: sum.cache_read + usage.cache_read,
    cache_write: sum.cache_write + usage.cache_write,
    output: sum.output + usage.output,
  )
}

/// The results row, in the Fabric runner's column order.
pub fn to_json(
  task: String,
  round: Int,
  model: String,
  version: String,
  score: grade.Score,
  session: Result(Session, String),
) -> json.Json {
  let known = option.from_result(session)
  let int = fn(get: fn(Session) -> Int) {
    json.nullable(option.map(known, get), json.int)
  }
  let #(outcome, answer) = case session {
    Ok(session) -> #(session.outcome, session.answer)
    Error(problem) -> #(problem, "")
  }
  json.object([
    #("task", json.string(task)),
    #("arm", json.string("claude_code")),
    #("model", json.string(model)),
    #("round", json.int(round)),
    #("window", json.null()),
    #("success", json.bool(score.success)),
    #("outcome", json.string(string.slice(outcome, 0, 300))),
    #("turns", int(fn(session) { session.turns })),
    #(
      "input_tokens",
      int(fn(session) {
        session.usage.input
        + session.usage.cache_read
        + session.usage.cache_write
      }),
    ),
    #("cache_read_tokens", int(fn(session) { session.usage.cache_read })),
    #("cache_write_tokens", int(fn(session) { session.usage.cache_write })),
    #("output_tokens", int(fn(session) { session.usage.output })),
    #("unreported_replies", json.null()),
    #("cost_usd", json.nullable(option.map(known, cost), json.float)),
    #("max_view", json.null()),
    #("transcript", json.null()),
    #("view_calls", json.null()),
    #("model_ms", int(fn(session) { session.api_ms })),
    #("wall_ms", int(fn(session) { session.wall_ms })),
    #("answer", json.string(string.slice(answer, 0, 300))),
    ..list.append(runner.writes_columns(Some(score)), [
      #("cli_version", json.string(version)),
    ])
  ])
}

fn cost(session: Session) -> Float {
  session.cost
}
