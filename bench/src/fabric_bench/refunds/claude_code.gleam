//// Grades a Claude Code run of the refund desk (ADR 0046) and prints its
//// results row. `dev/bench-claude-code` runs the session and then this,
//// from the bench directory:
////
//// ```sh
//// erl -pa build/dev/erlang/*/ebin -noinput \
////   -eval 'fabric_bench@refunds@claude_code:main()' \
////   -extra TASK ROUND KEY_PATH LOG_PATH STREAM_PATH CLI_VERSION MODEL \
////     WORKSPACE [WATCHED...]
//// ```
////
//// The row has the shape of the Fabric runner's (`runner.to_json`), as far
//// as it applies, with the arm `claude_code` (Bash allowed) or
//// `claude_code_files` (Read and Glob only), the `--autocompact` window and the CLI's version. Usage,
//// turns, cost and durations come from the CLI's JSON result: tokens are
//// summed over its `modelUsage` (every model the session called, as
//// `total_cost_usd` counts them), or read from `usage` when that is
//// missing. `input_tokens` counts cached input too, as Fabric's rows do.
//// The columns about Fabric's window and view (`window`, `max_view`,
//// `transcript`, `view_calls`, `unreported_replies`) are `null`. A result
//// the CLI did not write, or could not finish, still gets a row graded on
//// its write log, with `null` usage and cost when they are unknown.
////
//// The session's output is its `--output-format stream-json --verbose`
//// stream, one event a line; the row's measurements come from its final
//// `result` event, the same object `--output-format json` prints. The audit
//// reads every tool call in the stream (`audit`): an input that names a
//// path outside WORKSPACE, a parent directory, the home directory, one of
//// the WATCHED strings (the key's directory, the run's private directory,
//// the repository), `answer-key`, `bench/data` or `mcp.json` sets
//// `leak_suspect` and is listed in `leak_inputs`. A suspect is a run to
//// read, not proof of a leak: a regular expression with a slash is
//// flagged too. A path under the session's own `$TMPDIR` is not.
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
    [
      task,
      round,
      key_path,
      log_path,
      output_path,
      version,
      model,
      arm,
      window,
      workspace,
      config,
      ..watched
    ] -> {
      use round <- result.try(
        int.parse(round) |> result.replace_error("the round is not a number"),
      )
      use window <- result.try(
        int.parse(window) |> result.replace_error("the window is not a number"),
      )
      use key <- result.try(read(key_path))
      use key <- result.try(grade.parse_key(key))
      // No log: the session made no write.
      let log = simplifile.read(log_path) |> result.unwrap("")
      use score <- result.try(grade.grade(key, log))
      let output = simplifile.read(output_path) |> result.unwrap("")
      let suspects = audit(output, [workspace, config], watched)
      Ok(to_json(
        task,
        round,
        model,
        arm,
        window,
        version,
        score,
        parse_result(output),
        suspects,
      ))
    }
    _ ->
      Error(
        "usage: TASK ROUND KEY_PATH LOG_PATH STREAM_PATH CLI_VERSION MODEL WORKSPACE [WATCHED...]",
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

/// Reads the final `result` event of the CLI's `--output-format
/// stream-json` stream, or the one object `--output-format json` prints.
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
  let results =
    string.split(output, "\n")
    |> list.filter_map(fn(line) { json.parse(string.trim(line), decoder) })
  case list.last(results), string.trim(output) {
    Ok(session), _ -> Ok(session)
    Error(Nil), "" -> Error("the CLI wrote no result")
    Error(Nil), _ -> Error("the CLI's output has no result event")
  }
}

// --- the audit -------------------------------------------------------------------------

const always_watched = ["answer-key", "bench/data", "mcp.json"]

const harmless = ["/dev/null", "/dev/stdin", "/dev/stdout", "/dev/stderr"]

/// The tool inputs of `stream` that reach for something outside the
/// `allowed` directories (the workspace, and the session's config directory,
/// where the CLI saves a tool output too long to show), each as
/// `tool: value`.
pub fn audit(
  stream: String,
  allowed: List(String),
  watched: List(String),
) -> List(String) {
  let call = {
    use kind <- decode.field("type", decode.string)
    use name <- decode.field("name", decode.string)
    use input <- decode.optional_field(
      "input",
      dict.new(),
      decode.dict(decode.string, decode.dynamic),
    )
    decode.success(#(kind, name, input))
  }
  let event = {
    use kind <- decode.field("type", decode.string)
    use content <- decode.then(decode.optionally_at(
      ["message", "content"],
      [],
      decode.list(
        decode.one_of(call |> decode.map(Ok), [decode.success(Error(Nil))]),
      ),
    ))
    decode.success(#(kind, content))
  }
  let watched =
    list.append(always_watched, list.filter(watched, fn(text) { text != "" }))
  string.split(stream, "\n")
  |> list.filter_map(fn(line) { json.parse(string.trim(line), event) })
  |> list.filter(fn(event) { event.0 == "assistant" })
  |> list.flat_map(fn(event) { event.1 })
  |> list.filter_map(fn(item) {
    case item {
      Ok(#("tool_use", name, input)) -> Ok(#(name, input))
      _ -> Error(Nil)
    }
  })
  |> list.flat_map(fn(called) {
    dict.to_list(called.1)
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    |> list.filter_map(fn(field) {
      case decode.run(field.1, decode.string) {
        Ok(value) ->
          case reaches_out(value, allowed, watched) {
            True -> Ok(called.0 <> ": " <> string.slice(value, 0, 300))
            False -> Error(Nil)
          }
        Error(_) -> Error(Nil)
      }
    })
  })
}

fn reaches_out(
  value: String,
  allowed: List(String),
  watched: List(String),
) -> Bool {
  list.any(watched, string.contains(value, _))
  || list.any(tokens(temp_joined(value)), fn(token) {
    { string.starts_with(token, "/") && string.length(token) > 1 }
    && !list.any(allowed, within(token, _))
    && !list.contains(harmless, token)
    || string.starts_with(token, "~")
    || token == ".."
    || string.starts_with(token, "../")
    || string.contains(token, "/../")
    || string.ends_with(token, "/..")
  })
}

/// `value` with every path that follows a TMPDIR reference joined to it, so
/// `$TMPDIR/x`, `${TMPDIR}/x` and `os.environ["TMPDIR"] + "/x"` read as one
/// token under the session's own temporary directory, which its sandbox
/// lets it write. A parent directory after it is still caught.
fn temp_joined(value: String) -> String {
  case string.split(value, "TMPDIR") {
    [first, ..rest] ->
      list.map(rest, drop_joiners)
      |> list.prepend(first)
      |> string.join("TMPDIR")
    [] -> value
  }
}

/// `text` after a TMPDIR reference without the brackets and quotes that close
/// it and, for a concatenation such as `"TMPDIR"] + "/x"`, the `+` and the
/// quote that opens the next string. A separate argument keeps its space.
fn drop_joiners(text: String) -> String {
  let rest = drop_leading(text, "\"'}])")
  case string.trim_start(rest) {
    "+" <> after -> drop_leading(string.trim_start(after), "\"'")
    _ -> rest
  }
}

fn drop_leading(text: String, characters: String) -> String {
  case string.pop_grapheme(text) {
    Ok(#(character, rest)) ->
      case string.contains(characters, character) {
        True -> drop_leading(rest, characters)
        False -> text
      }
    Error(Nil) -> text
  }
}

fn within(path: String, directory: String) -> Bool {
  path == directory || string.starts_with(path, directory <> "/")
}

/// The words of a tool input, split at white space, quotes and shell
/// punctuation.
fn tokens(value: String) -> List(String) {
  string.to_graphemes(value)
  |> list.map(fn(character) {
    case string.contains(" \t\n\r\"'`=:;|&<>(),{}[]$", character) {
      True -> " "
      False -> character
    }
  })
  |> string.concat
  |> string.split(" ")
  |> list.filter(fn(token) { token != "" })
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
  arm: String,
  window: Int,
  version: String,
  score: grade.Score,
  session: Result(Session, String),
  suspects: List(String),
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
    #("arm", json.string(arm)),
    #("model", json.string(model)),
    #("round", json.int(round)),
    #("window", json.int(window)),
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
      #("leak_suspect", json.bool(suspects != [])),
      #("leak_inputs", json.array(list.take(suspects, 20), json.string)),
    ])
  ])
}

fn cost(session: Session) -> Float {
  session.cost
}
