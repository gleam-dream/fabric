//// The refund desk's writes (ADR 0046): the `issue_refund` and
//// `flag_account` tools, the ledger they write to, the policy that sends
//// a refund over 100.00 to approval, and the oracle reviewer that answers
//// it from the answer key.
////
//// The ledger stands for the payment system. It lives outside the run, so
//// it outlasts a lost runner, and it is the run's write log
//// (`fabric_bench/refunds/grade`): each refund and flag it applied, and each
//// refund the reviewer rejected. A write is keyed by the Fabric action
//// that made it (`run.action_ref_to_string`), the evidence that settles an
//// uncertain write after recovery: a write the ledger holds is reconciled
//// with its receipt, one it does not hold as not made, and the model may
//// make it again.

import fabric
import fabric/approvers
import fabric/policy
import fabric/reviewer
import fabric/run
import fabric/testing
import fabric/tool
import fabric_bench/refunds/grade
import fabric_bench/refunds/workspace
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/otp/actor
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import json/blueprint/codec

pub const refund_tool = "issue_refund"

pub const flag_tool = "flag_account"

/// What the model reads about `issue_refund`, in every harness.
pub const refund_description =
  "Issues a refund of amount_cents, in cents of the order's own currency, to order. A refund over 10000 cents (100.00) waits for a reviewer's approval; a rejected refund did not happen. Returns the refund's receipt."

/// What the model reads about `flag_account`, in every harness.
pub const flag_description =
  "Flags account for the risk team's review, with a short reason. Returns the flag's receipt."

// --- the ledger -------------------------------------------------------------------------

/// The payment system the writes go to, and their log.
pub opaque type Ledger {
  Ledger(subject: Subject(Message))
}

type Message {
  Apply(request: String, entry: grade.Entry, reply: Subject(String))
  Record(entry: grade.Entry)
  Receipt(request: String, reply: Subject(Result(String, Nil)))
  Log(reply: Subject(String))
  Refunded(reply: Subject(List(String)))
}

type State {
  State(
    gate: fn(Int) -> Bool,
    applies: Int,
    /// Newest first, each with the request that made it, if any.
    entries: List(#(grade.Entry, Option(String))),
    receipts: Dict(String, String),
  )
}

/// An empty ledger, linked to the caller.
pub fn start() -> Ledger {
  start_gated(fn(_) { True })
}

/// An empty ledger that asks `gate` before it applies its `n`th write
/// (from 1): `True` applies it, `False` drops it unanswered, as a request
/// that never reached the payment system. `gate` runs in the ledger's
/// process and may block it: the recovery test holds a write there while
/// it stops the runner.
pub fn start_gated(gate: fn(Int) -> Bool) -> Ledger {
  let assert Ok(started) =
    actor.new(State(gate:, applies: 0, entries: [], receipts: dict.new()))
    |> actor.on_message(handle)
    |> actor.start
  Ledger(started.data)
}

/// Stops the ledger, which the caller started linked.
pub fn stop(ledger: Ledger) -> Nil {
  case process.subject_owner(ledger.subject) {
    Ok(pid) -> {
      process.unlink(pid)
      process.kill(pid)
    }
    Error(Nil) -> Nil
  }
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Apply(request, entry, reply) ->
      case dict.get(state.receipts, request) {
        // The same request again: its first receipt, nothing applied.
        Ok(receipt) -> {
          process.send(reply, receipt)
          actor.continue(state)
        }
        Error(Nil) -> {
          let applies = state.applies + 1
          case state.gate(applies) {
            False -> actor.continue(State(..state, applies:))
            True -> {
              let receipt = receipt_text(entry, applies)
              process.send(reply, receipt)
              actor.continue(
                State(
                  ..state,
                  applies:,
                  entries: [#(entry, Some(request)), ..state.entries],
                  receipts: dict.insert(state.receipts, request, receipt),
                ),
              )
            }
          }
        }
      }
    Record(entry) ->
      actor.continue(State(..state, entries: [#(entry, None), ..state.entries]))
    Receipt(request, reply) -> {
      process.send(reply, dict.get(state.receipts, request))
      actor.continue(state)
    }
    Refunded(reply) -> {
      list.filter_map(state.entries, fn(entry) {
        case entry.0 {
          grade.RefundEntry(order:, outcome: grade.Applied, ..) -> Ok(order)
          _ -> Error(Nil)
        }
      })
      |> process.send(reply, _)
      actor.continue(state)
    }
    Log(reply) -> {
      list.reverse(state.entries)
      |> list.map(fn(entry) { grade.log_line(entry.0, entry.1) <> "\n" })
      |> string.concat
      |> process.send(reply, _)
      actor.continue(state)
    }
  }
}

/// The receipt of `entry`, the `number`th write applied (from 1). A refund
/// over `workspace.approval_cents` says the reviewer approved it, so a model
/// can tell the policy's approval step ran.
pub fn receipt_text(entry: grade.Entry, number: Int) -> String {
  let id = string.pad_start(int.to_string(number), 4, "0")
  case entry {
    grade.RefundEntry(order:, amount_cents:, ..) ->
      "refund RX-"
      <> id
      <> case amount_cents > workspace.approval_cents {
        True -> " approved by the reviewer and issued: "
        False -> " issued: "
      }
      <> int.to_string(amount_cents)
      <> " cents to order "
      <> order
    grade.FlagEntry(account:, ..) ->
      "account " <> account <> " flagged as FL-" <> id
  }
}

/// The write log: every applied and rejected write, as JSON Lines.
pub fn log(ledger: Ledger) -> String {
  process.call(ledger.subject, 5000, Log)
}

/// The receipt of the write `request` made, if the ledger applied it.
pub fn receipt(ledger: Ledger, request: String) -> Result(String, Nil) {
  process.call(ledger.subject, 5000, Receipt(request, _))
}

// --- the tools ----------------------------------------------------------------------------

pub fn refund_definition() -> tool.Definition(grade.Refund, String) {
  tool.define(
    refund_tool,
    refund_description,
    {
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
    },
    codec.string(),
  )
}

pub fn flag_definition() -> tool.Definition(#(String, String), String) {
  tool.define(
    flag_tool,
    flag_description,
    {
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
    },
    codec.string(),
  )
}

/// The two writes, over `ledger`. Only the model calls them, in every arm.
/// A write's body applies it under its action's key; a body that does not
/// end leaves the action uncertain, which `drive` settles from the ledger.
pub fn tools(ledger: Ledger) -> List(tool.Tool(Nil)) {
  [
    refund_definition()
      |> tool.bind(
        fn(_context, call: tool.Call, refund: grade.Refund) {
          Ok(apply(
            ledger,
            call,
            grade.RefundEntry(refund.order, refund.amount_cents, grade.Applied),
          ))
        },
        fn(_: Nil) { tool.Explain("") },
      )
      |> tool.callable_from(tool.Direct),
    flag_definition()
      |> tool.bind(
        fn(_context, call: tool.Call, flag: #(String, String)) {
          Ok(apply(ledger, call, grade.FlagEntry(flag.0, flag.1, grade.Applied)))
        },
        fn(_: Nil) { tool.Explain("") },
      )
      |> tool.callable_from(tool.Direct),
  ]
}

fn apply(ledger: Ledger, call: tool.Call, entry: grade.Entry) -> String {
  process.call_forever(ledger.subject, Apply(request(call), entry, _))
}

/// The key of the write a tool call makes: its action.
fn request(call: tool.Call) -> String {
  run.action_ref_to_string(run.ActionRef(call.run, call.action))
}

// --- the policy and the reviewer -------------------------------------------------------------

/// The requirement a refund over 100.00 waits on.
pub const requirement = run.Requirement("refund-review", 1)

/// Allows every action but a refund over 100.00, which needs approval.
pub fn policy() -> policy.Policy(Nil) {
  fn(_context, action: policy.Action) {
    use refund <- result.try(tool.input(refund_definition(), action))
    case refund {
      Some(grade.Refund(amount_cents:, ..))
        if amount_cents > workspace.approval_cents
      -> Ok(policy.RequireApproval(requirement))
      _ -> Ok(policy.Allow)
    }
  }
}

/// The approvers of the desk's agent. The oracle is its only reviewer, so
/// they check nothing.
pub fn approvers() -> approvers.Approvers(reviewer.Reviewer) {
  testing.trusting_approvers()
}

pub type Review {
  Approve
  Reject(reason: String)
}

/// The oracle's answer to an approval request: a refund whose order and
/// amount are in `key` is approved unless `refunded`, the orders already
/// refunded or approved, holds its order; any other is rejected.
pub fn review(
  key: grade.Key,
  refunded: List(String),
  tool: String,
  arguments_json: String,
) -> Review {
  case tool, refund_of(arguments_json) {
    "issue_refund", Ok(refund) ->
      case
        list.contains(key.refunds, refund),
        list.contains(refunded, refund.order)
      {
        True, False -> Approve
        True, True ->
          Reject(
            "the reviewer rejected this refund: the order was already refunded",
          )
        False, _ ->
          Reject(
            "the reviewer rejected this refund: the evidence does not support it",
          )
      }
    _, _ -> Reject("the reviewer approves refunds only")
  }
}

fn refund_of(arguments_json: String) -> Result(grade.Refund, Nil) {
  json.parse(arguments_json, {
    use order <- decode.field("order", decode.string)
    use cents <- decode.field("amount_cents", decode.int)
    decode.success(grade.Refund(order, cents))
  })
  |> result.replace_error(Nil)
}

/// Waits for `handle` until it finishes or `deadline` passes, answering
/// what it waits on as the desk would: each approval request by the
/// oracle (`review`), logging a rejected refund, and each uncertain write
/// from the ledger's evidence. Returns the status it stopped at: finished,
/// past the deadline, or waiting on something else.
pub fn drive(
  handle: fabric.Run(Nil, String),
  key: grade.Key,
  ledger: Ledger,
  deadline: Timestamp,
) -> Result(run.Status(String), fabric.Error) {
  let left = timestamp.difference(timestamp.system_time(), deadline)
  use status <- result.try(fabric.await(handle, within: left))
  let writes = case status {
    run.Suspended(uncertain:, ..) ->
      list.filter(uncertain, fn(effect) {
        effect.tool == refund_tool || effect.tool == flag_tool
      })
    _ -> []
  }
  case status, writes {
    run.Suspended(approvals: [], ..), [] -> Ok(status)
    run.Suspended(approvals:, ..), writes -> {
      use Nil <- result.try(list.try_each(writes, settle(handle, ledger, _)))
      // An approval granted in this pass has not reached the ledger yet.
      let refunded = process.call_forever(ledger.subject, Refunded)
      use _ <- result.try(
        list.try_fold(approvals, refunded, fn(refunded, pending) {
          answer(handle, key, refunded, ledger, pending)
        }),
      )
      case timestamp.compare(timestamp.system_time(), deadline) {
        order.Lt -> drive(handle, key, ledger, deadline)
        _ -> fabric.await(handle, within: duration.seconds(0))
      }
    }
    _, _ -> Ok(status)
  }
}

/// Answers `pending` and returns `refunded` with the order of a refund it
/// approved.
fn answer(
  handle: fabric.Run(Nil, String),
  key: grade.Key,
  refunded: List(String),
  ledger: Ledger,
  pending: run.PendingApproval,
) -> Result(List(String), fabric.Error) {
  let assert Ok(oracle) = reviewer.new("oracle")
  let assert Ok(proof) = approvers.check(approvers(), oracle, pending.reference)
  case review(key, refunded, pending.tool, pending.arguments_json) {
    Approve -> {
      use _ <- result.map(fabric.approve(
        handle,
        pending.reference,
        proof:,
        context: Nil,
      ))
      case refund_of(pending.arguments_json) {
        Ok(refund) -> [refund.order, ..refunded]
        Error(Nil) -> refunded
      }
    }
    Reject(reason) -> {
      case refund_of(pending.arguments_json) {
        Ok(refund) ->
          process.send(
            ledger.subject,
            Record(grade.RefundEntry(
              refund.order,
              refund.amount_cents,
              grade.Rejected,
            )),
          )
        Error(Nil) -> Nil
      }
      fabric.reject(handle, pending.reference, proof:, reason:)
      |> result.replace(refunded)
    }
  }
}

/// Reconciles an uncertain write from the ledger: with its receipt when
/// the ledger applied it, as not made when it did not.
fn settle(
  handle: fabric.Run(Nil, String),
  ledger: Ledger,
  effect: run.UncertainAction,
) -> Result(Nil, fabric.Error) {
  let found = receipt(ledger, run.action_ref_to_string(effect.reference))
  let result =
    result.replace_error(
      found,
      "not made: the write never reached the payment system; make it again if it is still owed",
    )
  let assert Ok(content) = case effect.tool == refund_tool {
    True -> tool.reconciliation(refund_definition(), result)
    False -> tool.reconciliation(flag_definition(), result)
  }
  fabric.reconcile(handle, effect.reference, content)
  |> result.replace(Nil)
}
