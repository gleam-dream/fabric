//// A model that manages its view of the transcript (`agent.with_view`).
//// The agent reads a long page, keeps a note of what matters, and elides
//// the page from its view: later requests carry the note and a stub in
//// place of the page, while the run's record keeps the page whole. Each
//// request ends with a status line of the run's standing (the default
//// here; `agent.with_status_line` formats another).

import fabric
import fabric/agent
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

/// The page the echo tool returns, long enough to be worth eliding.
pub fn page() -> String {
  string.repeat("A long page of text. ", 50)
}

/// Fetches the page, notes its gist, elides the page and answers.
fn note_then_elide(requests: Subject(List(Message))) -> model.Model {
  model.new(fn(request: model.Request) {
    process.send(requests, request.messages)
    let usage =
      Some(model.Usage(input_tokens: 10, output_tokens: 5, thought_tokens: None))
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
