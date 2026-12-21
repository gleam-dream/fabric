//// A model that manages its view of the transcript (`agent.with_view`).
//// The agent reads a long page, keeps a note of what matters, and elides
//// the page from its view: later requests carry the note and a stub in
//// place of the page, while the run's record keeps the page whole. Each
//// request ends with a status line of the run's standing (the default
//// here; `agent.with_status_line` formats another).
////
//// The conversation then continues in a second run, from the first run's
//// final view (`continue_the_conversation`): the application stores that
//// view as its history, in place of what it stored before, and the second
//// run's model recalls the elided page from the first run's record.

import fabric
import fabric/agent
import fabric/history
import fabric/input
import fabric/model.{type Message, ToolResultMessage}
import fabric/policy
import fabric/run
import fabric/store
import fabric/view
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import json/blueprint/codec
import usage/support

/// What the model received on its last turn, and what the record kept.
pub type Seen {
  Seen(
    /// The tool results of the model's last request, as the view showed them.
    last_request: List(String),
    /// The tool results the run's record keeps.
    recorded: List(String),
  )
}

/// Runs an agent with a view of 50k tokens over a page fetched once.
pub fn read_note_and_elide() -> Seen {
  let requests = process.new_subject()
  let assert Ok(reader) =
    agent.build(fn() {
      agent.new(
        "reader",
        note_then_elide(requests),
        [support.echo_tool()],
        policy.always_allow(),
      )
      |> agent.with_view(50_000)
    })
  let runs = store.in_memory(process.new_name("usage-view"))
  let assert Ok(Nil) = store.start(runs)
  let assert Ok(handle) =
    fabric.start(
      runs,
      reader,
      id: run.new_id(),
      context: Nil,
      prompt: "Summarize the page.",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(_))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert Ok(Nil) = store.stop(runs)
  Seen(
    last_request: last(requests, []),
    recorded: support.results(snapshot.transcript),
  )
}

/// What the second run of a conversation started from, and what it
/// answered.
pub type Continued {
  Continued(
    /// The history the application stored after the first run: that run's
    /// final view, with a stub in place of the page.
    stored: List(Message),
    /// The second run's answer: the page, recalled from the first run's
    /// record.
    answer: String,
  )
}

/// Runs the reader, then continues the conversation in a second run that
/// recalls the page the first run elided.
pub fn continue_the_conversation() -> Continued {
  let requests = process.new_subject()
  let runs = store.in_memory(process.new_name("usage-view-continued"))
  let assert Ok(Nil) = store.start(runs)
  let assert Ok(reader) =
    agent.build(fn() {
      agent.new(
        "reader",
        note_then_elide(requests),
        [support.echo_tool()],
        policy.always_allow(),
      )
      |> agent.with_view(50_000)
    })
  let assert Ok(first) =
    fabric.start(
      runs,
      reader,
      id: run.new_id(),
      context: Nil,
      prompt: "Summarize the page.",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(_))) =
    fabric.await(first, within: duration.seconds(5))
  // An agent with a view hands on its whole final view: it replaces the
  // history the application stored, rather than being appended to it.
  let assert Ok(view) = fabric.generated_messages(first)
  let assert Ok(stored) = codec.encode_json(history.codec(), view)
  // ... later, when the user writes again:
  let assert Ok(restored) = codec.decode_json(history.codec(), stored)
  let assert Ok(next) = input.new(restored, "Quote the page.")
  // The next run is a root run of its own, so it recalls from the earlier
  // run only when its recall scope admits it: here, the conversation's
  // earlier run.
  let earlier = fabric.id(first)
  let assert Ok(quoter) =
    agent.build(fn() {
      agent.new("quoter", recall_the_page(), [], policy.always_allow())
      |> agent.with_view(50_000)
      |> agent.with_recall_scope(fn(_, run) { run == earlier })
    })
  let assert Ok(second) =
    fabric.start_with_input(
      runs,
      quoter,
      id: run.new_id(),
      context: Nil,
      input: next,
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(answer))) =
    fabric.await(second, within: duration.seconds(5))
  let assert Ok(Nil) = store.stop(runs)
  Continued(stored: restored, answer:)
}

/// Recalls the page the earlier run elided (`x1.1` in this run's view too:
/// the carried history keeps its exchanges' order), then answers with it.
fn recall_the_page() -> model.Model {
  model.new(fn(request: model.Request) {
    // The status line is the request's last message; the recall's result
    // comes before it.
    let view = list.take(request.messages, list.length(request.messages) - 1)
    case request.turn, list.last(view) {
      1, _ ->
        Ok(model.ToolRequest(
          model.AssistantTurn(
            "",
            [
              model.tool_call(
                id: "recall",
                name: view.recall_tool,
                arguments_json: "{\"handle\":\"x1.1\"}",
              ),
            ],
            None,
          ),
          None,
        ))
      _, Ok(ToolResultMessage(_, labelled, [])) -> {
        // The recalled content follows the result's handle line.
        let assert Ok(#(_, page)) = string.split_once(labelled, "\n")
        Ok(model.FinalAnswer(page, None))
      }
      _, _ -> Ok(model.FinalAnswer("nothing recalled", None))
    }
  })
}

/// The page the echo tool returns, long enough to be worth eliding.
pub fn page() -> String {
  string.repeat("A long page of text. ", 50)
}

/// Fetches the page, notes its gist, elides the page and answers.
fn note_then_elide(requests: Subject(List(Message))) -> model.Model {
  model.new(fn(request: model.Request) {
    process.send(requests, request.messages)
    let usage =
      Some(model.Usage(
        input_tokens: 10,
        output_tokens: 5,
        thought_tokens: None,
        cache_read_tokens: None,
        cache_write_tokens: None,
      ))
    let call = fn(id, name, arguments_json) {
      Ok(model.ToolRequest(
        model.AssistantTurn(
          "",
          [model.tool_call(id:, name:, arguments_json:)],
          None,
        ),
        usage,
      ))
    }
    let results =
      list.count(request.messages, fn(message) {
        case message {
          ToolResultMessage(..) -> True
          _ -> False
        }
      })
    case results {
      0 -> call("fetch", "echo", "{\"text\":\"" <> page() <> "\"}")
      1 ->
        call("note", view.note_tool, "{\"text\":\"The page repeats itself.\"}")
      2 -> call("elide", view.elide_tool, "{\"handles\":[\"x1\"]}")
      _ -> Ok(model.FinalAnswer("It repeats itself.", usage))
    }
  })
}

fn last(requests: Subject(List(Message)), seen: List(String)) -> List(String) {
  case process.receive(requests, 0) {
    Ok(messages) -> last(requests, support.results(messages))
    Error(Nil) -> seen
  }
}
