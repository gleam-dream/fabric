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

/// The desk: an actor that decides each write and appends it to the log in
/// one step, so two requests for one order cannot both pass the reviewer.
type Desk {
  Desk(subject: Subject(Write))
}

type Write {
  Flag(entry: grade.Entry, reply: Subject(Result(String, String)))
  RefundRequest(refund: grade.Refund, reply: Subject(Result(String, String)))
}

/// `applies` numbers the receipts as the desk's ledger does, `bytes` is the
/// log's length after the last write that reached it, and `refunded` holds
/// the orders refunded so far.
type State {
  State(
    key: grade.Key,
    threshold: Int,
    log_path: String,
    applies: Int,
    bytes: Int,
    refunded: List(String),
  )
}

/// A desk over `key` that sends a refund over `threshold` cents to the
/// reviewer and appends every request to the file at `log_path`.
fn start(key: grade.Key, threshold: Int, log_path: String) -> Desk {
  let state =
    State(
      key:,
      threshold:,
      log_path:,
      applies: 0,
      bytes: log_size(log_path),
      refunded: [],
    )
  let assert Ok(started) =
    actor.new(state)
    |> actor.on_message(handle)
    |> actor.start
  Desk(started.data)
}

fn handle(state: State, write: Write) -> actor.Next(State, Write) {
  case write {
    Flag(entry, reply) -> {
      let #(state, result) = append(state, entry)
      process.send(reply, result)
      actor.continue(state)
    }
    RefundRequest(refund, reply) -> {
      let entry = fn(outcome) {
        grade.RefundEntry(refund.order, refund.amount_cents, outcome)
      }
      case decide(state, refund) {
        Ok(Nil) -> {
          let #(state, result) = append(state, entry(grade.Applied))
          process.send(reply, result)
          actor.continue(state)
        }
        Error(reason) -> {
          let #(state, result) = append(state, entry(grade.Rejected))
          process.send(
            reply,
            result.try(result, fn(_) { Error(rejection(reason)) }),
          )
          actor.continue(state)
        }
      }
    }
  }
}

/// Appends `entry` to the log: its receipt, or the log's error. A write the
/// log does not hold did not happen; a partial line would leave the log
/// ungradable, so the log goes back to its last length.
fn append(
  state: State,
  entry: grade.Entry,
) -> #(State, Result(String, String)) {
  let applies = case entry.outcome {
    grade.Applied -> state.applies + 1
    grade.Rejected -> state.applies
  }
  let line = grade.log_line(entry, None) <> "\n"
  case simplifile.append(state.log_path, line) {
    Ok(Nil) -> {
      let refunded = case entry {
        grade.RefundEntry(order:, outcome: grade.Applied, ..) -> [
          order,
          ..state.refunded
        ]
        _ -> state.refunded
      }
      let bytes = state.bytes + bit_array.byte_size(<<line:utf8>>)
      #(
        State(..state, applies:, bytes:, refunded:),
        Ok(desk.receipt_text(entry, applies)),
      )
    }
    Error(error) -> {
      truncate(state.log_path, state.bytes)
      #(
        state,
        Error("the write log failed: " <> simplifile.describe_error(error)),
      )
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

// --- the tools ------------------------------------------------------------------------

fn refund_definition() -> tool.Definition(
  grade.Refund,
  List(content.ContentBlock),
) {
  tool.define_content(desk.refund_tool, {
    use <- codec.record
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
    codec.build(fn(row) {
      grade.Refund(order: order(row), amount_cents: amount_cents(row))
    })
  })
  |> tool.with_description(desk.refund_description)
}

fn flag_definition() -> tool.Definition(
  #(String, String),
  List(content.ContentBlock),
) {
  tool.define_content(desk.flag_tool, {
    use <- codec.record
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
    codec.build(fn(row) { #(account(row), reason(row)) })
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
        process.call_forever(desk.subject, Flag(
          grade.FlagEntry(flag.0, flag.1, grade.Applied),
          _,
        ))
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
  process.call_forever(desk.subject, RefundRequest(refund, _))
  |> result.map(text)
}

/// The approval rule and the reviewer: a refund of the threshold or less
/// applies at once; a larger one applies when the desk's oracle
/// (`desk.review`) approves it, and is rejected with its reason otherwise.
fn decide(state: State, refund: grade.Refund) -> Result(Nil, String) {
  case refund.amount_cents > state.threshold {
    False -> Ok(Nil)
    True -> {
      let arguments =
        json.object([
          #("order", json.string(refund.order)),
          #("amount_cents", json.int(refund.amount_cents)),
        ])
        |> json.to_string
      case desk.review(state.key, state.refunded, desk.refund_tool, arguments) {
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
