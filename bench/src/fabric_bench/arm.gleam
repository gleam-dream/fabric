//// The ways a run's transcript reaches the model, and who calls the
//// task's reads.
////
//// - `Full`: the whole transcript; a request larger than the window ends
////   the run as a provider refusal would.
//// - `Compact`: application compaction, a model wrapper outside Fabric.
////   Once a request reaches 90% of the window, the oldest tool results are
////   cleared until it is under half of it. The model takes no part.
//// - `View`: Fabric's model-managed view (`agent.with_view`) with the
////   benchmark's status line.
//// - `Code`: the view, with the sandbox's `lua` tool, whose code may call
////   the task's reads; the model may call them too (`tool.Both`).
//// - `CodeOnly`: the same, but only code calls the reads (`tool.Code`).
////
//// In the first three arms only the model calls the reads
//// (`tool.Direct`), so the three arms of who calls them are `view`,
//// `code` and `code_only`.
////
//// Sizes are estimated as Fabric's view estimates them, a quarter of a
//// token per byte of text and about 0.4 a byte of provider replay data,
//// system prompt and tool declarations included, so the arms are measured
//// alike.

import fabric/model.{
  type Message, type Model, AssistantMessage, ToolResultMessage, UserMessage,
}
import fabric/run
import fabric/tool
import fabric/view
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import json/blueprint/codec
import json/blueprint/value

pub type Arm {
  Full
  Compact
  View
  Code
  CodeOnly
}

pub fn all() -> List(Arm) {
  [Full, Compact, View, Code, CodeOnly]
}

pub fn name(arm: Arm) -> String {
  case arm {
    Full -> "full"
    Compact -> "compact"
    View -> "view"
    Code -> "code"
    CodeOnly -> "code_only"
  }
}

/// The file name of the recorded run of `task` in `arm`: `<task>.json`
/// for the view arm, `<task>-<arm>.json` for any other.
pub fn cassette(task: String, arm: Arm) -> String {
  case arm {
    View -> task <> ".json"
    _ -> task <> "-" <> name(arm) <> ".json"
  }
}

/// Who calls the task's reads in `arm`.
pub fn callers(arm: Arm) -> tool.Callers {
  case arm {
    Full | Compact | View -> tool.Direct
    Code -> tool.Both
    CodeOnly -> tool.Code
  }
}

/// Whether `arm` gives the model a view (`agent.with_view`).
pub fn viewed(arm: Arm) -> Bool {
  case arm {
    Full | Compact -> False
    View | Code | CodeOnly -> True
  }
}

pub fn parse(text: String) -> Result(Arm, Nil) {
  list.find(all(), fn(arm) { name(arm) == text })
}

/// The system prompt of an arm's agent.
pub fn system_prompt(arm: Arm, window: Int) -> String {
  let base =
    "You complete tasks with the tools you are given. Your context window is "
    <> int.to_string(window)
    <> " tokens; a request larger than that ends the run."
  case arm {
    View | Code | CodeOnly ->
      base
      <> " You manage your own context. Every tool result shows its handle and approximate size, like [x3 ≈2.1k tokens · x3.1 ≈2k tokens]; x3 is the whole exchange. view_note keeps facts, view_elide removes results from view (they stay recallable with view_recall), view_condense replaces a range of exchanges with your summary. A status line after each turn shows where you stand. How you use your context is yours to decide."
    _ -> base
  }
}

/// The status line of the view arm: the run's standing, without times, so
/// a recorded run's requests are the same when replayed.
pub fn status_line(meter: view.Meter) -> String {
  "[status] turn "
  <> int.to_string(meter.turn)
  <> " · view ≈"
  <> view.tokens(meter.view_tokens)
  <> " of "
  <> view.tokens(meter.window)
  <> " tokens · total in "
  <> view.tokens(meter.usage.input_tokens)
  <> " out "
  <> view.tokens(meter.usage.output_tokens)
}

/// `inner` as the `Full` or `Compact` arm presents the transcript, within
/// `window` tokens. `observe` receives each request's size. The `View` arm
/// leaves the model alone: Fabric builds its requests.
pub fn wrap(
  inner: Model,
  arm: Arm,
  window: Int,
  observe: fn(Int) -> Nil,
) -> Model {
  case arm {
    View | Code | CodeOnly -> inner
    Full | Compact ->
      model.new(fn(request: model.Request) {
        let reserved = reserved(request)
        let messages = case arm {
          Compact -> compact(request.messages, window - reserved)
          _ -> request.messages
        }
        let size = reserved + estimate(messages)
        observe(size)
        case size > window {
          True ->
            Error(model.error(
              model.Rejected,
              "context window exceeded: "
                <> int.to_string(size)
                <> " > "
                <> int.to_string(window),
            ))
          False -> model.call(inner, model.Request(..request, messages:))
        }
      })
  }
}

/// `inner` with at least `gap_ms` before each call, to stay under a
/// provider's request rate.
pub fn paced(inner: Model, gap_ms: Int, sleep: fn(Int) -> Nil) -> Model {
  case gap_ms > 0 {
    False -> inner
    True ->
      model.new(fn(request) {
        sleep(gap_ms)
        model.call(inner, request)
      })
  }
}

/// Clears the oldest tool results once `messages` reach 90% of `budget`,
/// until they are under half of it.
fn compact(messages: List(Message), budget: Int) -> List(Message) {
  let size = estimate(messages)
  case size * 10 > budget * 9 {
    False -> messages
    True ->
      list.map_fold(messages, size, fn(remaining, message) {
        case message, remaining * 2 > budget {
          ToolResultMessage(id, content, []), True -> #(
            remaining - tokens_of(content) + tokens_of(cleared),
            ToolResultMessage(id, cleared, []),
          )
          _, _ -> #(remaining, message)
        }
      }).1
  }
}

const cleared = "[cleared]"

/// The approximate size of `messages`, in tokens.
pub fn estimate(messages: List(Message)) -> Int {
  list.fold(messages, 0, fn(total, message) {
    total
    + case message {
      UserMessage(text) | model.StatusLine(text) -> tokens_of(text)
      ToolResultMessage(_, content, _) -> tokens_of(content)
      // A carried stub or condensation, from a run continued from a view.
      model.ElidedResultMessage(..) -> tokens_of(cleared)
      model.CondensedMessage(_, summary, _) -> tokens_of(summary)
      AssistantMessage(turn) ->
        tokens_of(turn.text)
        + list.fold(turn.calls, 0, fn(total, call) {
          total + tokens_of(call.name) + tokens_of(call.arguments_json)
        })
        + replay_tokens(turn)
    }
  })
}

/// The system prompt and tool declarations of a request, in tokens.
fn reserved(request: model.Request) -> Int {
  let system = case request.system {
    Some(text) -> tokens_of(text)
    None -> 0
  }
  list.fold(request.tools, system, fn(total, spec) {
    total
    + tokens_of(spec.name)
    + tokens_of(spec.description)
    + tokens_of(value.to_string(codec.schema_value(spec.schema)))
  })
}

/// The replay data `turn` carries, at about 0.4 tokens a byte, as Fabric's
/// view estimates it.
fn replay_tokens(turn: model.AssistantTurn) -> Int {
  let bytes = fn(data: Option(String)) {
    case data {
      Some(data) -> bit_array.byte_size(bit_array.from_string(data))
      None -> 0
    }
  }
  let total =
    list.fold(turn.calls, 0, fn(total, call) {
      total + bytes(call.provider_state)
    })
    + bytes(option.map(turn.data, fn(data) { data.value }))
  { total * 2 + 4 } / 5
}

/// A quarter of a token per byte, as Fabric's view estimates.
pub fn tokens_of(text: String) -> Int {
  { bit_array.byte_size(bit_array.from_string(text)) + 3 } / 4
}

/// A run id that names the task, arm and round, the same on every machine,
/// so a recorded run's requests match when replayed.
pub fn run_id(task: String, arm: Arm, round: Int) -> run.RunId {
  run.id_from_parts("bench", [task, name(arm), int.to_string(round)])
}
