//// A retained run keeps each model reply it recorded: the attempt it
//// answered, the usage the provider reported for it, and how long its model
//// call took. A run that completes, fails or is cancelled keeps them alike,
//// and an attempt whose call failed has none.

import fabric
import fabric/agent
import fabric/model.{FinalAnswer, ToolRequest, Usage}
import fabric/policy
import fabric/run
import fabric/support
import fabric/tool
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/time/duration
import gleeunit/should
import json/blueprint/codec

fn echo_tool() -> tool.Tool(Nil) {
  tool.define(
    "echo",
    "Returns its input.",
    {
      use text <- codec.field("text", codec.string(), get: fn(text) { text })
      codec.success(text)
    },
    codec.string(),
  )
  |> tool.bind(
    fn(_context, _call, text: String) -> Result(String, Nil) { Ok(text) },
    fn(_) { tool.Explain("failed") },
  )
}

fn echo_call(id: String) -> model.Reply {
  ToolRequest(
    model.AssistantTurn(
      "",
      [
        model.tool_call(
          id:,
          name: "echo",
          arguments_json: "{\"text\":\"" <> id <> "\"}",
        ),
      ],
      None,
    ),
    Some(Usage(input_tokens: 12, output_tokens: 4, thought_tokens: Some(1))),
  )
}

/// Runs an agent whose model answers attempt `turn` with `script(turn)`,
/// after waiting `delay` milliseconds, and returns the run once it rests.
fn run_with(
  script: fn(Int) -> Result(model.Reply, model.ModelError),
  delay: Int,
) -> fabric.Run(Nil, String) {
  let scripted =
    model.new(fn(request: model.Request) {
      process.sleep(delay)
      script(request.turn)
    })
  let desk =
    agent.new("desk", scripted, [echo_tool()], policy.always_allow())
    |> agent.with_model_retry_delay(duration.milliseconds(1))
    |> support.agent
  let assert Ok(started) =
    fabric.start(
      support.store(),
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let _ = fabric.await(started, within: duration.seconds(5))
  started
}

/// The turns of the replies of a run whose record holds every reply.
fn turns(replies: run.Replies) -> List(Int) {
  let assert run.EveryReply(replies) = replies
  list.map(replies, fn(reply) { reply.turn })
}

pub fn a_completed_run_keeps_each_reply_with_its_usage_and_duration_test() {
  let started =
    run_with(
      fn(turn) {
        case turn {
          1 -> Ok(echo_call("a"))
          _ -> Ok(FinalAnswer("done", None))
        }
      },
      30,
    )
  let assert Ok(snapshot) = fabric.snapshot(started)
  snapshot.status |> should.equal(run.Finished(run.Completed("done")))
  let assert run.EveryReply([first, second] as replies) = snapshot.replies
  first.turn |> should.equal(1)
  first.usage
  |> should.equal(
    Some(Usage(input_tokens: 12, output_tokens: 4, thought_tokens: Some(1))),
  )
  second.turn |> should.equal(2)
  // An unreported usage stays unreported; it is never zero.
  second.usage |> should.equal(None)
  list.each(replies, fn(reply) {
    { duration.to_milliseconds(reply.duration) >= 30 } |> should.be_true
  })
  // A reply's turn is the turn of the actions it requested.
  let assert [action] = snapshot.actions
  action.id.turn |> should.equal(first.turn)
}

pub fn a_failed_run_keeps_the_replies_before_its_failure_test() {
  let started =
    run_with(
      fn(turn) {
        case turn {
          1 -> Ok(echo_call("a"))
          _ -> Error(model.error(model.Rejected, "no"))
        }
      },
      0,
    )
  let assert Ok(snapshot) = fabric.snapshot(started)
  let assert run.Finished(run.Failed(run.ModelFailed(_))) = snapshot.status
  snapshot.turns_used |> should.equal(2)
  turns(snapshot.replies) |> should.equal([1])
}

pub fn an_attempt_whose_call_failed_has_no_reply_test() {
  let started =
    run_with(
      fn(turn) {
        case turn {
          1 -> Error(model.error(model.Overloaded, "busy"))
          _ -> Ok(FinalAnswer("done", None))
        }
      },
      0,
    )
  let assert Ok(snapshot) = fabric.snapshot(started)
  snapshot.status |> should.equal(run.Finished(run.Completed("done")))
  snapshot.turns_used |> should.equal(2)
  turns(snapshot.replies) |> should.equal([2])
}

pub fn a_cancelled_run_keeps_the_replies_it_recorded_test() {
  let gate = process.new_subject()
  let scripted =
    model.new(fn(request: model.Request) {
      case request.turn {
        1 -> Ok(echo_call("a"))
        _ -> {
          process.send(gate, Nil)
          process.sleep(30_000)
          Ok(FinalAnswer("late", None))
        }
      }
    })
  let desk =
    agent.new("desk", scripted, [echo_tool()], policy.always_allow())
    |> support.agent
  let assert Ok(started) =
    fabric.start(
      support.store(),
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let assert Ok(Nil) = process.receive(gate, 5000)
  let assert Ok(_) = fabric.cancel(started)
  let assert Ok(run.Finished(run.Cancelled)) =
    fabric.await(started, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(started)
  turns(snapshot.replies) |> should.equal([1])
}

pub fn a_handed_over_run_keeps_its_replies_test() {
  let scripted =
    model.new(fn(request: model.Request) {
      case request.turn {
        1 -> Ok(echo_call("a"))
        _ -> Ok(echo_call("b"))
      }
    })
  let hand_over_b = fn(_context, action: policy.Action) {
    case action.step {
      policy.ToolCall(run.ActionId(turn: 2, ..)) ->
        Ok(policy.HandOver("decided elsewhere"))
      _ -> Ok(policy.Allow)
    }
  }
  let desk =
    agent.new("desk", scripted, [echo_tool()], hand_over_b)
    |> support.agent
  let assert Ok(started) =
    fabric.start(
      support.store(),
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let assert Ok(run.Finished(run.HandedOver(..))) =
    fabric.await(started, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(started)
  turns(snapshot.replies) |> should.equal([1, 2])
}
