//// The refund desk's writes for a Claude Code session (ADR 0046): a stdio
//// MCP server, built on Relay, with the two write tools Fabric's desk
//// gives its model (`fabric_bench/refunds/desk`), the same approval rule
//// and the same oracle reviewer. Every request goes to the write log in
//// the grader's format (`fabric_bench/refunds/grade`).
////
//// It takes the answer key's path, the approval threshold in cents and the
//// write log's path. Built once (`gleam build`), it starts from the bench
//// directory with
////
//// ```sh
//// erl -pa build/dev/erlang/*/ebin -noinput \
////   -eval 'fabric_bench@refunds@mcp:main()' \
////   -extra data/refunds/small/answer-key.json 10000 writes.jsonl
//// ```
////
//// It answers its first request about 0.2 s after it starts. Not with
//// `gleam run`: the VM must start with `-noinput`, which `gleam run` cannot
//// pass without breaking its own build step, and it starts a second or two
//// slower.
////
//// What the model reads matches the desk's tool results. A write that
//// applies returns its receipt as text. A refund over the threshold goes to
//// the reviewer first; a rejected one returns a tool error whose text is
//// the one Fabric gives the model for a rejected action,
//// `{"error":"rejected","detail":<the reviewer's reason>}`, and is logged
//// as rejected. Each call is a new request, as each tool call is a new
//// action in Fabric: a second refund of the same order is applied again
//// (and approved again when it is in the key), and the grader counts it as
//// a duplicate.

import fabric_bench/refunds/desk
import fabric_bench/refunds/grade
import fabric_bench/refunds/workspace
import gleam/bit_array
import gleam/bool
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/otp/actor
import gleam/result
import json/blueprint/codec
import relay/content
import relay/server
import relay/stdio
import relay/tool
import simplifile

pub fn main() -> Nil {
  let arguments = list.map(plain_arguments(), charlist.to_string)
  let status = case setup(arguments) {
    Error(problem) -> {
      io.println_error("refunds mcp: " <> problem)
      2
    }
    Ok(service) ->
      case stdio.serve(service, Nil) {
        Ok(Nil) -> 0
        Error(error) -> {
          io.println_error("refunds mcp: " <> stdio.describe_error(error))
          1
        }
      }
  }
  halt(status)
}

@external(erlang, "init", "get_plain_arguments")
fn plain_arguments() -> List(Charlist)

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil

/// The server for `arguments`: the answer key's path, the approval
/// threshold in cents and the write log's path.
fn setup(arguments: List(String)) -> Result(server.Server(Nil), String) {
  case arguments {
    [key_path, threshold, log_path] -> {
      use text <- result.try(
        simplifile.read(key_path)
        |> result.replace_error("cannot read the answer key " <> key_path),
      )
      use key <- result.try(grade.parse_key(text))
      use threshold <- result.try(
        int.parse(threshold)
        |> result.replace_error("the threshold is not a number of cents"),
      )
      // The tool text and the receipts state the policy's threshold.
      use <- bool.guard(
        threshold != workspace.approval_cents,
        Error(
          "the threshold must be the policy's "
          <> int.to_string(workspace.approval_cents)
          <> " cents",
        ),
      )
      Ok(service(start(key, threshold, log_path)))
    }
    _ -> Error("usage: ANSWER_KEY_PATH THRESHOLD_CENTS WRITE_LOG_PATH")
  }
}

// --- the desk ------------------------------------------------------------------------

/// The writes' state: the count of applied writes, which numbers their
/// receipts as the desk's ledger does, and the log they append to.
type Desk {
  Desk(key: grade.Key, threshold: Int, subject: Subject(Write))
}

type Write {
  Write(entry: grade.Entry, reply: Subject(Result(String, String)))
}

/// `bytes` is the log's length after the last write that reached it.
type State {
  State(log_path: String, applies: Int, bytes: Int)
}

/// A desk over `key` that sends a refund over `threshold` cents to the
/// reviewer and appends every request to the file at `log_path`.
fn start(key: grade.Key, threshold: Int, log_path: String) -> Desk {
  let assert Ok(started) =
    actor.new(State(log_path:, applies: 0, bytes: log_size(log_path)))
    |> actor.on_message(record)
    |> actor.start
  Desk(key:, threshold:, subject: started.data)
}

fn record(state: State, write: Write) -> actor.Next(State, Write) {
  let applies = case write.entry.outcome {
    grade.Applied -> state.applies + 1
    grade.Rejected -> state.applies
  }
  let line = grade.log_line(write.entry, None) <> "\n"
  case simplifile.append(state.log_path, line) {
    Ok(Nil) -> {
      process.send(write.reply, Ok(desk.receipt_text(write.entry, applies)))
      let bytes = state.bytes + bit_array.byte_size(<<line:utf8>>)
      actor.continue(State(..state, applies:, bytes:))
    }
    // A write the log does not hold did not happen. A partial line would
    // leave the log ungradable, so the log goes back to its last length.
    Error(error) -> {
      truncate(state.log_path, state.bytes)
      process.send(
        write.reply,
        Error("the write log failed: " <> simplifile.describe_error(error)),
      )
      actor.continue(state)
    }
  }
}

fn log_size(path: String) -> Int {
  case simplifile.read_bits(path) {
    Ok(bits) -> bit_array.byte_size(bits)
    Error(_) -> 0
  }
}

fn truncate(path: String, bytes: Int) -> Nil {
  case simplifile.read_bits(path) {
    Ok(bits) ->
      case bit_array.slice(bits, 0, bytes) {
        Ok(kept) -> {
          let _ = simplifile.write_bits(path, kept)
          Nil
        }
        Error(Nil) -> Nil
      }
    Error(_) -> Nil
  }
}

fn log(desk: Desk, entry: grade.Entry) -> Result(String, String) {
  process.call_forever(desk.subject, Write(entry, _))
}

// --- the tools ------------------------------------------------------------------------

fn refund_definition() -> tool.Definition(
  grade.Refund,
  List(content.ContentBlock),
) {
  tool.define_content(desk.refund_tool, {
    use order <- codec.field(
      "order",
      codec.string(),
      get: fn(refund: grade.Refund) { refund.order },
    )
    use amount_cents <- codec.field(
      "amount_cents",
      codec.int(),
      get: fn(refund: grade.Refund) { refund.amount_cents },
    )
    codec.success(grade.Refund(order:, amount_cents:))
  })
  |> tool.with_description(desk.refund_description)
}

fn flag_definition() -> tool.Definition(
  #(String, String),
  List(content.ContentBlock),
) {
  tool.define_content(desk.flag_tool, {
    use account <- codec.field(
      "account",
      codec.string(),
      get: fn(flag: #(String, String)) { flag.0 },
    )
    use reason <- codec.field(
      "reason",
      codec.string(),
      get: fn(flag: #(String, String)) { flag.1 },
    )
    codec.success(#(account, reason))
  })
  |> tool.with_description(desk.flag_description)
}

/// The MCP server with the two writes over `desk`.
fn service(desk: Desk) -> server.Server(Nil) {
  server.new([
    tool.handle_with_error_renderer(
      refund_definition(),
      fn(refund) { issue_refund(desk, refund) },
      tool.error_message,
    ),
    tool.handle_with_error_renderer(
      flag_definition(),
      fn(flag: #(String, String)) {
        log(desk, grade.FlagEntry(flag.0, flag.1, grade.Applied))
        |> result.map(text)
      },
      tool.error_message,
    ),
  ])
  |> server.with_info("fabric-bench-refunds", "0.0.0")
}

/// What the desk decides for a refund request: applied with its receipt,
/// or an error text the model reads.
fn issue_refund(
  desk: Desk,
  refund: grade.Refund,
) -> Result(List(content.ContentBlock), String) {
  let entry = fn(outcome) {
    grade.RefundEntry(refund.order, refund.amount_cents, outcome)
  }
  case decide(desk.key, desk.threshold, refund) {
    Ok(Nil) -> log(desk, entry(grade.Applied)) |> result.map(text)
    Error(reason) -> {
      use _ <- result.try(log(desk, entry(grade.Rejected)))
      Error(rejection(reason))
    }
  }
}

/// The approval rule and the reviewer: a refund of `threshold` cents or
/// less applies at once; a larger one applies when the desk's oracle
/// (`desk.review`) approves it, and is rejected with its reason otherwise.
fn decide(
  key: grade.Key,
  threshold: Int,
  refund: grade.Refund,
) -> Result(Nil, String) {
  case refund.amount_cents > threshold {
    False -> Ok(Nil)
    True -> {
      let arguments =
        json.object([
          #("order", json.string(refund.order)),
          #("amount_cents", json.int(refund.amount_cents)),
        ])
        |> json.to_string
      case desk.review(key, desk.refund_tool, arguments) {
        desk.Approve -> Ok(Nil)
        desk.Reject(reason) -> Error(reason)
      }
    }
  }
}

/// The text Fabric gives the model for an action a reviewer rejected.
fn rejection(reason: String) -> String {
  json.object([
    #("error", json.string("rejected")),
    #("detail", json.string(reason)),
  ])
  |> json.to_string
}

fn text(receipt: String) -> List(content.ContentBlock) {
  [content.text(receipt)]
}
