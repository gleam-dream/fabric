//// What a retained run says about itself once it rests, read from its
//// snapshot (`fabric.snapshot`): every tool call in order with the turn it
//// belonged to and what became of it, every model reply with its reported
//// usage and duration, and the run's turns, ending and total usage. A run
//// that failed, was cancelled or handed a call over keeps the same record,
//// so an application reads it the same way whatever the ending.
////
//// The replies are every reply of the run, or the record says it lost some
//// (`run.RepliesMissing`): a Fabric release that kept no replies wrote the
//// record at some point. An application that needs each attempt's cost
//// matches on that instead of trusting a list that may start late.

import fabric
import fabric/agent
import fabric/model
import fabric/policy
import fabric/run
import fabric/store
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option}
import gleam/time/duration
import usage/support

/// One tool call as the record keeps it.
pub type Call {
  Call(turn: Int, tool: String, arguments_json: String, state: run.ActionState)
}

/// One model reply as the record keeps it, or a failed call that spent tokens.
pub type Reply {
  Reply(turn: Int, usage: Option(model.Usage), milliseconds: Int, failed: Bool)
}

/// What the example reads from one ended run.
pub type Read {
  Read(
    calls: List(Call),
    /// Every reply of the run, or, when the record lost some, those it
    /// kept.
    replies: Result(List(Reply), List(Reply)),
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

/// Reads a rested run's calls, replies and totals from its snapshot.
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
  let reply = fn(reply: run.ReplyRecord) {
    Reply(
      turn: reply.turn,
      usage: reply.usage,
      milliseconds: duration.to_milliseconds(reply.duration),
      failed: reply.failed,
    )
  }
  let replies = case snapshot.replies {
    run.EveryReply(replies) -> Ok(list.map(replies, reply))
    run.RepliesMissing(kept:) -> Error(list.map(kept, reply))
  }
  let ending = case snapshot.status {
    run.Finished(outcome) -> run.describe_outcome(outcome)
    _ -> "the run has not ended"
  }
  Read(
    calls:,
    replies:,
    turns: snapshot.turns_used,
    ending:,
    usage: snapshot.usage,
  )
}
