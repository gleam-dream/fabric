//// Wrapping a model. `model.call` runs a model, so an application builds a
//// model around another one: here one adds a line to the system prompt and
//// counts the turns, and one gives the wrapped model less time, without the
//// wrapped model knowing.

import fabric
import fabric/agent
import fabric/model.{type Model}
import fabric/policy
import fabric/run
import fabric/store
import gleam/erlang/process.{type Subject}
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/time/duration.{type Duration}
import usage/support

/// A model that sends `inner` every request with `note` added to its system
/// prompt, and reports each turn number to `turns`.
pub fn with_note(inner: Model, note: String, turns: Subject(Int)) -> Model {
  model.new(fn(request: model.Request) {
    process.send(turns, request.turn)
    let system = case request.system {
      Some(system) -> system <> "\n" <> note
      None -> note
    }
    model.call(inner, model.Request(..request, system: Some(system)))
  })
}

/// A model that gives `inner` at most `limit` for a call. The request says how
/// long the agent gives the model; `None` is no limit.
pub fn at_most(inner: Model, limit: Duration) -> Model {
  model.new(fn(request: model.Request) {
    let limit = case request.timeout {
      Some(timeout) ->
        case duration.compare(timeout, limit) {
          order.Lt -> timeout
          order.Eq | order.Gt -> limit
        }
      None -> limit
    }
    model.call(inner, model.Request(..request, timeout: Some(limit)))
  })
}

/// The time that a model wrapped to take at most `limit` is given by an agent
/// with `timeout`.
pub fn time_given(limit: Duration, timeout: run.Timeout) -> Option(Duration) {
  let given = process.new_subject()
  let inner =
    model.new(fn(request: model.Request) {
      process.send(given, request.timeout)
      model.call(support.answering("done"), request)
    })
  let assert Ok(hurried) =
    agent.build(fn() {
      agent.new("hurried", at_most(inner, limit), [], policy.always_allow())
      |> agent.with_model_timeout(timeout)
    })
  let runs = store.in_memory(process.new_name("usage-time-limit"))
  let assert Ok(Nil) = store.start(runs)
  let assert Ok(handle) =
    fabric.start(
      runs,
      hurried,
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed("done"))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(given) = process.receive(given, 1000)
  let assert Ok(Nil) = store.stop(runs)
  given
}

/// Runs an agent on a wrapped model and returns its answer with the system
/// prompt the inner model received.
pub fn answer_and_prompt() -> #(String, String) {
  let prompts = process.new_subject()
  let turns = process.new_subject()
  let inner =
    model.new(fn(request: model.Request) {
      let assert Some(system) = request.system
      process.send(prompts, system)
      model.call(support.answering("done"), request)
    })
  let assert Ok(brief) =
    agent.build(fn() {
      agent.new(
        "brief",
        with_note(inner, "Answer in one word.", turns),
        [],
        policy.always_allow(),
      )
      |> agent.with_system_prompt("You help.")
    })
  let runs = store.in_memory(process.new_name("usage-wrapping"))
  let assert Ok(Nil) = store.start(runs)
  let assert Ok(handle) =
    fabric.start(
      runs,
      brief,
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(answer))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(prompt) = process.receive(prompts, 1000)
  let assert Ok(1) = process.receive(turns, 1000)
  let assert Ok(Nil) = store.stop(runs)
  #(answer, prompt)
}
