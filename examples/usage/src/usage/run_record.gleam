//// What a retained run says about itself once it rests, read from its
//// snapshot (`fabric.snapshot`): every tool call in order with the turn it
//// belonged to and what became of it, every model reply and every failed
//// model call that reported tokens, with usage and duration, and the run's
//// turns, ending and total usage. A run
//// that failed, was cancelled or handed a call over keeps the same record,
//// so an application reads it the same way whatever the ending.
////
//// The record kept all of those model calls, or it says that it lost some
//// (`run.SomeLost`): a Fabric release that kept none wrote the
//// record at some point. An application that needs each attempt's cost
//// matches on that instead of trusting a list that may start late.

import fabric
import fabric/agent
import fabric/policy
import fabric/run
import fabric/store
import gleam/erlang/process
import gleam/list
import gleam/option
import gleam/time/duration
import usage/support

/// One tool call as the record keeps it.
pub type Call {
  Call(turn: Int, tool: String, arguments_json: String, state: run.ActionState)
}

/// The run's model calls by how they ended, and the time they took.
pub type Counted {
  Counted(replied: Int, failed: Int, milliseconds: Int)
}

/// What the example reads from one ended run.
pub type Read {
  Read(
    calls: List(Call),
    /// How many calls the model replied to and how many failed after the
    /// provider had reported tokens. `Error` counts only what is left in a
    /// record that lost some.
    model_calls: Result(Counted, Counted),
    turns: Int,
    ending: String,
    usage: run.TokenUsage,
  )
}

/// Runs an agent that calls `echo` once and answers, and reads its record.
pub fn read() -> Read {
  let assert Ok(desk) =
    agent.build(fn() {
      agent.new(
        "desk",
        support.calling_once("echo", "{\"text\":\"hello\"}", fn(results) {
          "Echoed: " <> list.fold(results, "", fn(all, one) { all <> one })
        }),
        [support.echo_tool()],
        policy.always_allow(),
      )
    })
  let runs = store.in_memory(process.new_name("usage-run-record"))
  let assert Ok(Nil) = store.start(runs)
  let assert Ok(handle) =
    fabric.start(
      runs,
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "Echo hello.",
      correlation: option.None,
    )
  let assert Ok(_) = fabric.await(handle, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert Ok(Nil) = store.stop(runs)
  read_snapshot(snapshot)
}

/// Reads a rested run's tool calls, model calls and totals from its snapshot.
pub fn read_snapshot(snapshot: run.Snapshot(String)) -> Read {
  let calls =
    list.map(snapshot.actions, fn(action) {
      Call(
        turn: action.id.turn,
        tool: action.call.name,
        arguments_json: action.call.arguments_json,
        state: action.state,
      )
    })
  let model_calls = case snapshot.model_calls {
    run.AllKept(calls) -> Ok(count(calls))
    run.SomeLost(kept:) -> Error(count(kept))
  }
  let ending = case snapshot.status {
    run.Finished(outcome) -> run.describe_outcome(outcome)
    _ -> "the run has not ended"
  }
  Read(
    calls:,
    model_calls:,
    turns: snapshot.turns_used,
    ending:,
    usage: snapshot.usage,
  )
}

fn count(calls: List(run.ModelCall)) -> Counted {
  list.fold(calls, Counted(0, 0, 0), fn(counted, call) {
    let milliseconds =
      counted.milliseconds + duration.to_milliseconds(call.duration)
    case call {
      run.CallReplied(..) ->
        Counted(..counted, replied: counted.replied + 1, milliseconds:)
      run.CallFailed(..) ->
        Counted(..counted, failed: counted.failed + 1, milliseconds:)
    }
  })
}
