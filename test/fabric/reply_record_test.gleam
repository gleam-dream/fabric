//// A retained run keeps each model reply it recorded: the attempt it
//// answered, the usage the provider reported for it, and how long its model
//// call took. A run that completes, fails or is cancelled keeps them alike,
//// and an attempt whose call failed without reporting tokens has none. A reply and the totals it
//// adds to are committed in one write, so a lost write or a lost runner
//// loses or keeps both.

import fabric
import fabric/agent
import fabric/model.{FinalAnswer, ToolRequest, Usage}
import fabric/policy
import fabric/run
import fabric/store.{type Store}
import fabric/support
import fabric/support/flaky.{type Flaky}
import fabric/support/probe.{type Probe}
import fabric/support/restart
import fabric/tool
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp
import gleeunit/should
import json/blueprint/codec

fn echo_tool() -> tool.Tool(Nil) {
  tool.define(
    "echo",
    "Returns its input.",
    {
      use <- codec.record
      use text <- codec.field("text", codec.string(), get: fn(text) { text })
      codec.build(text)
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
    Some(Usage(
      input_tokens: 12,
      output_tokens: 4,
      thought_tokens: Some(1),
      cache_read_tokens: None,
      cache_write_tokens: None,
    )),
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
fn turns(model_calls: run.ModelCalls) -> List(Int) {
  let assert run.AllKept(replies) = model_calls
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
  let assert run.AllKept([first, second] as replies) = snapshot.model_calls
  first.turn |> should.equal(1)
  run.call_usage(first)
  |> should.equal(
    Some(Usage(
      input_tokens: 12,
      output_tokens: 4,
      thought_tokens: Some(1),
      cache_read_tokens: None,
      cache_write_tokens: None,
    )),
  )
  second.turn |> should.equal(2)
  // An unreported usage stays unreported; it is never zero.
  run.call_usage(second) |> should.equal(None)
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
  turns(snapshot.model_calls) |> should.equal([1])
}

pub fn an_attempt_that_failed_without_usage_has_no_reply_test() {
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
  turns(snapshot.model_calls) |> should.equal([2])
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
  turns(snapshot.model_calls) |> should.equal([1])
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
  turns(snapshot.model_calls) |> should.equal([1, 2])
}

// --- the replies and the totals ------------------------------------------------

/// The totals a run would have if `replies` were all of its replies,
/// summed here independently of the runtime.
fn summed(replies: List(run.ModelCall)) -> run.TokenUsage {
  let reported =
    list.filter_map(replies, fn(reply) {
      option.to_result(run.call_usage(reply), Nil)
    })
  let thoughts =
    list.filter_map(reported, fn(usage) {
      option.to_result(usage.thought_tokens, Nil)
    })
  run.TokenUsage(
    input_tokens: int.sum(list.map(reported, fn(usage) { usage.input_tokens })),
    output_tokens: int.sum(
      list.map(reported, fn(usage) { usage.output_tokens }),
    ),
    unreported_replies: list.length(replies) - list.length(reported),
    thought_tokens: case thoughts {
      [] -> None
      counts -> Some(int.sum(counts))
    },
    cache_read_tokens: None,
    cache_write_tokens: None,
  )
}

/// On a run this release recorded from its start, the usage of its replies
/// and the count of those that reported none are exactly the run's totals:
/// reported and unreported replies, thought counts, and a failed attempt
/// that adds a turn and no reply.
pub fn the_replies_of_a_run_add_up_to_its_usage_test() {
  let started =
    run_with(
      fn(turn) {
        case turn {
          1 -> Ok(echo_call("a"))
          2 -> Error(model.error(model.Overloaded, "busy"))
          3 ->
            Ok(ToolRequest(
              model.AssistantTurn(
                "",
                [
                  model.tool_call(
                    id: "b",
                    name: "echo",
                    arguments_json: "{\"text\":\"b\"}",
                  ),
                ],
                None,
              ),
              None,
            ))
          4 ->
            Ok(ToolRequest(
              model.AssistantTurn(
                "",
                [
                  model.tool_call(
                    id: "c",
                    name: "echo",
                    arguments_json: "{\"text\":\"c\"}",
                  ),
                ],
                None,
              ),
              Some(Usage(
                input_tokens: 30,
                output_tokens: 9,
                thought_tokens: None,
                cache_read_tokens: None,
                cache_write_tokens: None,
              )),
            ))
          _ ->
            Ok(FinalAnswer(
              "done",
              Some(Usage(
                input_tokens: 40,
                output_tokens: 2,
                thought_tokens: Some(0),
                cache_read_tokens: None,
                cache_write_tokens: None,
              )),
            ))
        }
      },
      0,
    )
  let assert Ok(snapshot) = fabric.snapshot(started)
  snapshot.status |> should.equal(run.Finished(run.Completed("done")))
  snapshot.turns_used |> should.equal(5)
  let assert run.AllKept(replies) = snapshot.model_calls
  list.map(replies, fn(reply) { reply.turn }) |> should.equal([1, 3, 4, 5])
  summed(replies) |> should.equal(snapshot.usage)
  snapshot.usage |> should.equal(run.TokenUsage(82, 15, 1, Some(1), None, None))
}

/// The wait before a retry is not part of any reply's duration: the reply
/// to the second attempt is timed from that attempt's call, which starts
/// after the wait.
pub fn the_wait_before_a_retry_is_outside_a_replys_duration_test() {
  let wait = 600
  let scripted =
    model.new(fn(request: model.Request) {
      case request.turn {
        1 -> Error(model.error(model.Overloaded, "busy"))
        _ -> Ok(FinalAnswer("done", None))
      }
    })
  let desk =
    agent.new("desk", scripted, [echo_tool()], policy.always_allow())
    |> agent.with_model_retry_delay(duration.milliseconds(wait))
    |> support.agent
  let before = timestamp.system_time()
  let assert Ok(started) =
    fabric.start(
      support.store(),
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed("done"))) =
    fabric.await(started, within: duration.seconds(10))
  let elapsed =
    duration.to_milliseconds(timestamp.difference(
      before,
      timestamp.system_time(),
    ))
  let assert Ok(snapshot) = fabric.snapshot(started)
  let assert run.AllKept([reply]) = snapshot.model_calls
  reply.turn |> should.equal(2)
  // The run waited before its second attempt, and the reply's duration
  // holds none of that wait.
  { elapsed >= wait } |> should.be_true
  { duration.to_milliseconds(reply.duration) < wait } |> should.be_true
}

// --- a reply and its commit ------------------------------------------------------

const first_usage =
  Usage(
    input_tokens: 12,
    output_tokens: 4,
    thought_tokens: Some(1),
    cache_read_tokens: None,
    cache_write_tokens: None,
  )

const final_usage =
  Usage(
    input_tokens: 20,
    output_tokens: 5,
    thought_tokens: None,
    cache_read_tokens: None,
    cache_write_tokens: None,
  )

/// Calls `echo` once, then answers. The first attempt waits at the probe's
/// barrier and every call is counted.
fn gated_desk(probe: Probe) -> agent.Agent(Nil, String) {
  let scripted =
    model.new(fn(request: model.Request) {
      probe.record(probe, "model")
      case request.turn {
        1 -> probe.gate(probe, "model")
        _ -> Nil
      }
      let answered =
        list.any(request.messages, fn(message) {
          case message {
            model.ToolResultMessage(..) -> True
            _ -> False
          }
        })
      case answered {
        False -> Ok(echo_call("a"))
        True -> Ok(FinalAnswer("done", Some(final_usage)))
      }
    })
  agent.new("desk", scripted, [echo_tool()], policy.always_allow())
  |> support.agent
}

/// Starts the run, lets its first model call return, and holds the commit of
/// that reply in the backend unanswered. Then kills the runner: it is lost
/// between receiving the reply and learning whether its commit was stored.
fn lost_while_committing_the_first_reply(
  backend: Flaky,
  runs: Store,
  probe: Probe,
) -> run.RunId {
  let assert Ok(started) =
    fabric.start(
      runs,
      gated_desk(probe),
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let id = fabric.id(started)
  let calling = probe.arrival(probe)
  let held = flaky.hold(backend, fn(written) { written == support.text(id) })
  probe.release(calling)
  let assert Ok(_) = process.receive(held, 30_000)
  let assert Ok(runner) = restart.runner(runs, id)
  restart.kill(runner)
  id
}

/// The store never received the commit of a reply before its runner was
/// lost. The record has neither the reply nor its tokens. Recovery calls the
/// model again as a new attempt, and the finished run lists that attempt's
/// reply once, with totals that count only the replies it lists.
pub fn a_reply_whose_commit_was_lost_leaves_neither_reply_nor_usage_test() {
  let backend = flaky.new()
  let runs = flaky.store(backend)
  let probe = probe.new()
  let id = lost_while_committing_the_first_reply(backend, runs, probe)
  flaky.drop_held(backend)

  let assert Ok(recovered) = fabric.recover(runs, gated_desk(probe), Nil, id)
  let assert Ok(run.Finished(run.Completed("done"))) =
    fabric.await(recovered, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(recovered)
  snapshot.turns_used |> should.equal(3)
  let assert run.AllKept(replies) = snapshot.model_calls
  list.map(replies, fn(reply) { #(reply.turn, run.call_usage(reply)) })
  |> should.equal([#(2, Some(first_usage)), #(3, Some(final_usage))])
  snapshot.usage |> should.equal(run.TokenUsage(32, 9, 0, Some(1), None, None))
  summed(replies) |> should.equal(snapshot.usage)
  // The lost reply's call, its reissue and the final call.
  probe.count(probe, "model") |> should.equal(3)
}

/// The store received the commit of a reply but its runner was lost before
/// it learned so. The record has the reply and its tokens together.
/// Recovery continues from it without calling the model for that attempt
/// again, so the reply is listed once and counted once.
pub fn a_reply_whose_commit_was_stored_is_kept_once_with_its_usage_test() {
  let backend = flaky.new()
  let runs = flaky.store(backend)
  let probe = probe.new()
  let id = lost_while_committing_the_first_reply(backend, runs, probe)
  flaky.release_held(backend)

  let assert Ok(recovered) = fabric.recover(runs, gated_desk(probe), Nil, id)
  let assert Ok(run.Finished(run.Completed("done"))) =
    fabric.await(recovered, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(recovered)
  snapshot.turns_used |> should.equal(2)
  let assert run.AllKept(replies) = snapshot.model_calls
  list.map(replies, fn(reply) { #(reply.turn, run.call_usage(reply)) })
  |> should.equal([#(1, Some(first_usage)), #(2, Some(final_usage))])
  snapshot.usage |> should.equal(run.TokenUsage(32, 9, 0, Some(1), None, None))
  summed(replies) |> should.equal(snapshot.usage)
  probe.count(probe, "model") |> should.equal(2)
}

// --- usage a model cannot have reported ------------------------------------------

/// A model that reports a negative token count has not sent a readable
/// reply. The attempt ends as the model failure `InvalidReply`, which is
/// not retried: nothing of the reply is applied, so the record holds no
/// reply and no tokens for it, stays loadable, and the run can be opened
/// again from the store.
pub fn a_reply_reporting_a_negative_token_count_is_an_invalid_reply_test() {
  list.each(
    [
      Usage(
        input_tokens: -1,
        output_tokens: 1,
        thought_tokens: None,
        cache_read_tokens: None,
        cache_write_tokens: None,
      ),
      Usage(
        input_tokens: 1,
        output_tokens: -1,
        thought_tokens: None,
        cache_read_tokens: None,
        cache_write_tokens: None,
      ),
      Usage(
        input_tokens: 1,
        output_tokens: 1,
        thought_tokens: Some(-1),
        cache_read_tokens: None,
        cache_write_tokens: None,
      ),
    ],
    fn(usage) {
      let dir = restart.temp_dir()
      let desk =
        agent.new(
          "desk",
          model.new(fn(request: model.Request) {
            case request.turn {
              1 -> Ok(echo_call("a"))
              _ -> Ok(FinalAnswer("done", Some(usage)))
            }
          }),
          [echo_tool()],
          policy.always_allow(),
        )
        |> support.agent
      let assert Ok(started) =
        fabric.start(
          support.directory(dir),
          desk,
          id: run.new_id(),
          context: Nil,
          prompt: "go",
          correlation: None,
        )
      let assert Ok(run.Finished(run.Failed(run.ModelFailed(error)))) =
        fabric.await(started, within: duration.seconds(5))
      model.error_kind(error) |> should.equal(model.InvalidReply)
      model.is_retryable(error) |> should.be_false

      // Read again from the files by another store.
      let assert Ok(opened) =
        fabric.open(support.directory(dir), desk, Nil, fabric.id(started))
      let assert Ok(snapshot) = fabric.snapshot(opened)
      let assert run.Finished(run.Failed(run.ModelFailed(_))) = snapshot.status
      snapshot.turns_used |> should.equal(2)
      turns(snapshot.model_calls) |> should.equal([1])
      snapshot.usage
      |> should.equal(run.TokenUsage(12, 4, 0, Some(1), None, None))
      restart.remove_dir(dir)
    },
  )
}
