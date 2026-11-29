//// A call another system decides. The policy hands `refund_fee` over
//// (`policy.HandOver`): the run ends `run.HandedOver` at once, with no
//// further model turn and no approval that could expire, and the tool
//// never runs. The application files the call where it is decided, keyed
//// by the action's text form (`run.action_ref_to_string`).
////
//// Once the decision is recorded, possibly days later, a fresh follow-on
//// run tells the customer: its input is built from the world as it is
//// now, with the decision in it, and not from what the handed-over run
//// read when it asked. Here the customer's address changed while the
//// refund waited, and the follow-on run tells the new one.
////
//// The follow-on run has the same agent and the same policy. Its context
//// says it is the follow-on (`Telling`), and the policy denies a second
//// refund there instead of handing it over again.
////
//// For a short wait the application may instead continue the handed-over
//// conversation (`fabric.handover_history`, `input.continuation`), with
//// the decision as the call's result. That transcript carries every read
//// of the waiting run, which may be stale by then.

import fabric
import fabric/agent
import fabric/model
import fabric/policy
import fabric/run
import fabric/store
import fabric/tool
import gleam/erlang/process
import gleam/option.{None}
import gleam/result
import gleam/string
import gleam/time/duration
import json/blueprint/codec
import usage/handover/continuation
import usage/support

/// What the example shows: the call that was handed over, its action key,
/// how the handed-over run stays, the fresh follow-on run's id,
/// transcript and answer, and the id and answer of a run that continued
/// the handed-over history instead.
pub type Shown {
  Shown(
    tool: String,
    arguments_json: String,
    key: String,
    first_run: run.Status(String),
    follow_on_id: run.RunId,
    follow_on_transcript: List(model.Message),
    follow_on: run.Status(String),
    continued_id: run.RunId,
    continued: run.Status(String),
  )
}

fn refund_definition() -> tool.Definition(Float, String) {
  tool.define(
    "refund_fee",
    "Refunds a fee, or part of one, to the customer.",
    support.one_field("amount", codec.float()),
    codec.string(),
  )
}

/// The agent's model: asked for a refund, it calls `refund_fee` and
/// answers from the result it is given; asked to tell a customer, it
/// sends what its prompt says.
fn desk_model() -> model.Model {
  let refund =
    support.call_once_then("refund_fee", "{\"amount\":80.0}", fn(results) {
      "Refund: " <> string.join(results, "; ")
    })
  model.new(fn(request: model.Request) {
    case request.messages {
      [model.UserMessage("Tell Ana at " <> news)] -> {
        let #(address, decision) = case string.split_once(news, " that ") {
          Ok(parts) -> parts
          Error(Nil) -> #(news, "")
        }
        Ok(model.FinalAnswer("Sent to " <> address <> ": " <> decision, None))
      }
      _ -> refund(request)
    }
  })
}

fn refund_tool() -> tool.Tool(Stage) {
  tool.bind(
    refund_definition(),
    fn(_context, _call, _amount: Float) -> Result(String, Nil) {
      panic as "a handed-over refund never runs here"
    },
    fn(_) { tool.Explain("refund failed") },
  )
}

pub fn shown() -> Shown {
  let assert Ok(desk) =
    agent.build(fn() {
      agent.new("desk", desk_model(), [refund_tool()], refund_policy)
    })
  let runs = store.in_memory(process.new_name("usage-handover"))
  let assert Ok(Nil) = store.start(runs)
  let first = run.new_id()
  let assert Ok(#(key, arguments_json)) = file_refund(runs, desk, first)

  // The decision arrives later, filed under `key`; the handed-over run
  // itself stays ended. Meanwhile Ana's address has changed.
  let assert Ok(_action) = run.parse_action_ref(key)
  // Each follow-on run's id comes from the key before it starts, so a
  // retry after an unconfirmed start names the same run.
  let told_id = run.id_from_parts("told", [key])
  let ana = Customer(name: "Ana", email: "ana@new.example")
  let assert Ok(next) = tell(runs, desk, told_id, ana, "refunded 60.00")
  let assert Ok(follow_on) = fabric.await(next, within: duration.seconds(5))
  let assert Ok(told) = fabric.snapshot(next)

  // The alternative for a short wait: continue the handed-over history.
  let assert Ok(decided) =
    tool.reconciliation(refund_definition(), Ok("refunded 60.00"))
  let continued_id = run.id_from_parts("continued", [key])
  let assert Ok(again) =
    continuation.continue_handed_over(
      runs,
      desk,
      id: continued_id,
      handed: first,
      deciding: Deciding,
      following: Telling,
      decided:,
    )
  let assert Ok(continued) = fabric.await(again, within: duration.seconds(5))

  let assert Ok(handle) = fabric.open(runs, desk, Deciding, first)
  let assert Ok(first_run) = fabric.await(handle, within: duration.seconds(0))
  let assert Ok(Nil) = store.stop(runs)
  Shown(
    tool: "refund_fee",
    arguments_json:,
    key:,
    first_run:,
    follow_on_id: fabric.id(next),
    follow_on_transcript: told.transcript,
    follow_on:,
    continued_id: fabric.id(again),
    continued:,
  )
}

// snips-start: handover
/// Which run the policy decides for: the one that proposes, or the
/// follow-on that tells the customer what was decided.
pub type Stage {
  Deciding
  Telling
}

/// Refunds are decided by finance, never by the agent's run. The follow-on
/// run has the same agent and policy: there a repeated refund call is
/// denied, or it would be handed over again.
fn refund_policy(stage: Stage, action: policy.Action) {
  case action.name, stage {
    "refund_fee", Deciding ->
      Ok(policy.HandOver("refunds are decided by finance"))
    "refund_fee", Telling -> Ok(policy.Deny("the refund is already decided"))
    _, _ -> Ok(policy.Allow)
  }
}

/// Runs the agent until it rests. A handover gives the application the
/// call to file, keyed by its action's text form.
fn file_refund(
  runs: store.Store,
  desk: agent.Agent(Stage, String),
  id: run.RunId,
) -> Result(#(String, String), String) {
  let assert Ok(handle) =
    fabric.start(
      runs,
      desk,
      id:,
      context: Deciding,
      prompt: "Refund Ana's fee.",
      correlation: None,
    )
  case fabric.await(handle, within: duration.seconds(5)) {
    Ok(run.Finished(run.HandedOver(action:, arguments_json:, ..))) ->
      Ok(#(run.action_ref_to_string(action), arguments_json))
    other -> Error(string.inspect(other))
  }
}

/// The customer as the application reads it when the decision is
/// recorded, not as the handed-over run read it.
pub type Customer {
  Customer(name: String, email: String)
}

/// Once the decision is recorded: a fresh follow-on run, built from the
/// customer as they are now, with the decision in its prompt. The caller
/// retains `id` first; a retry after an unconfirmed start reuses it.
fn tell(
  runs: store.Store,
  desk: agent.Agent(Stage, String),
  id: run.RunId,
  customer: Customer,
  decision: String,
) -> Result(fabric.Run(Stage, String), String) {
  fabric.start(
    runs,
    desk,
    id:,
    context: Telling,
    prompt: "Tell "
      <> customer.name
      <> " at "
      <> customer.email
      <> " that finance decided her refund: "
      <> decision
      <> ".",
    correlation: None,
  )
  |> result.map_error(string.inspect)
}
// snips-end: handover
