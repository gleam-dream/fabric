//// The model-managed view (ADR 0033): a pure function from a run's
//// transcript to the messages its model receives.
////
//// View edits are ordinary actions of the run: calls of the four view tools
//// recorded in the transcript. This module applies those whose action
//// succeeded (`applied`), in transcript order, computes each edit's result
//// from the record, labels every result with its handle and approximate
//// size, and elides the newest results when the view would exceed the
//// window. Those elisions are Fabric's edits: the controller records them
//// (`Built.elided`), and every later view applies them like the model's
//// own, so a result Fabric elided stays a stub until the model recalls it.
//// Everything else it computes is derived: a recovered run derives the
//// same view from the same record.
////
//// A condensation removes its exchanges from the view, and the condense
//// call's own result holds the summary, so the view never gains a message
//// the model or the record did not make.
////
//// An edit in exchange `n` sees exactly the exchanges before `n`, the ones
//// that existed when the model made it, so its result never changes and the
//// cached prefix of later requests stays stable.

import fabric/model.{
  type AssistantTurn, type Message, type ToolCall, AssistantMessage,
  ToolResultMessage, UserMessage,
}
import fabric/run
import fabric/tool.{type Tool}
import fabric/view as public
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import json/blueprint/codec.{type Codec}

/// The view an agent declares: its model's window, in tokens, and how its
/// status line is formatted.
pub type Setting {
  Setting(window: Int, status_line: fn(public.Meter) -> String)
}

/// The messages the model receives and their approximate size in tokens,
/// `reserved` included. `elided` names the results Fabric elided for the
/// window in this view, newest first, which earlier views had not: the
/// caller records them, and passes them back as `by_fabric` from then on.
pub type Built {
  Built(messages: List(Message), tokens: Int, elided: List(String))
}

/// The view of `messages` within `window` tokens, of which `reserved` (the
/// system prompt and tool declarations) are taken. `applied` names the view
/// edits whose action succeeded, by exchange number and call id; any other
/// view call shows its recorded result. `by_fabric` names the results
/// Fabric elided for the window in earlier views, which stay elided.
/// `Error(tokens)` when the view does not fit even with every result
/// elided.
pub fn build(
  messages: List(Message),
  applied: Set(#(Int, String)),
  by_fabric by_fabric: List(String),
  reserved reserved: Int,
  window window: Int,
) -> Result(Built, Int) {
  let items = parse(messages)
  let state = apply_edits(items, applied)
  fit(items, state, set.from_list(by_fabric), reserved, window)
}

/// The approximate size of `messages`, in tokens.
pub fn estimate(messages: List(Message)) -> Int {
  list.fold(messages, 0, fn(total, message) { total + message_tokens(message) })
}

/// The approximate size of `text`, in tokens: a quarter of its bytes.
pub fn tokens_of(text: String) -> Int {
  { string.byte_size(text) + 3 } / 4
}

// --- the view tools ------------------------------------------------------------

type Elide {
  Elide(handles: List(String))
}

type Condense {
  Condense(from: String, to: String, summary: String)
}

type Recall {
  Recall(handle: String)
}

type Note {
  Note(text: String)
}

fn elide_codec() -> Codec(Elide) {
  use handles <- codec.field(
    "handles",
    codec.list(codec.string())
      |> codec.describe(
        "Exchange handles like x3, or result handles like x3.1, from earlier exchanges.",
      ),
    get: fn(elide: Elide) { elide.handles },
  )
  codec.success(Elide(handles))
}

fn condense_codec() -> Codec(Condense) {
  use from <- codec.field(
    "from",
    codec.string() |> codec.describe("The first exchange, like x2."),
    get: fn(condense: Condense) { condense.from },
  )
  use to <- codec.field(
    "to",
    codec.string() |> codec.describe("The last exchange, like x5."),
    get: fn(condense: Condense) { condense.to },
  )
  use summary <- codec.field(
    "summary",
    codec.string()
      |> codec.describe("What the view keeps in place of those exchanges."),
    get: fn(condense: Condense) { condense.summary },
  )
  codec.success(Condense(from:, to:, summary:))
}

fn recall_codec() -> Codec(Recall) {
  use handle <- codec.field(
    "handle",
    codec.string() |> codec.describe("A result handle, like x3.1."),
    get: fn(recall: Recall) { recall.handle },
  )
  codec.success(Recall(handle))
}

fn note_codec() -> Codec(Note) {
  use text <- codec.field(
    "text",
    codec.string() |> codec.describe("The note."),
    get: fn(note: Note) { note.text },
  )
  codec.success(Note(text))
}

/// The four view tools. The controller settles a call of one itself
/// (`controller.admitted`), so their handlers never run, and the view
/// computes each edit's result from the record. They are bound like any
/// tool so that the model is offered them and the policy sees them.
pub fn tools() -> List(Tool(context)) {
  [
    view_tool(tool.define(
      public.elide_tool,
      "Removes content from your view of this conversation. Each handle names an earlier exchange (x3: every result in it) or one result (x3.1). The calls stay, and each elided result shows a stub; the record keeps the content, which view_recall brings back.",
      elide_codec(),
      codec.string(),
    )),
    view_tool(tool.define(
      public.condense_tool,
      "Removes a contiguous range of earlier exchanges, from and to included, from your view; the summary you write stays as this call's result. User messages cannot be condensed. The record keeps the exchanges, and view_recall brings back any result inside them.",
      condense_codec(),
      codec.string(),
    )),
    view_tool(tool.define(
      public.recall_tool,
      "Returns the exact recorded content of one earlier result (like x3.1), elided or not, as this call's result.",
      recall_codec(),
      codec.string(),
    )),
    view_tool(tool.define(
      public.note_tool,
      "Keeps a note of your own in your view, as this call's result.",
      note_codec(),
      codec.string(),
    )),
  ]
}

fn view_tool(definition: tool.Definition(input, String)) -> Tool(context) {
  tool.bind(definition, fn(_context, _call, _input) { Ok("") }, fn(_: Nil) {
    tool.Explain("unreachable")
  })
  |> tool.with_replay(3)
}

// --- parsing -------------------------------------------------------------------

type Item {
  Loose(Message)
  Exchange(number: Int, turn: AssistantTurn, results: List(Entry))
}

/// One result of an exchange, addressed as `x<exchange>.<index>`.
type Entry {
  Entry(index: Int, call_id: String, call: Option(ToolCall), recorded: String)
}

fn parse(messages: List(Message)) -> List(Item) {
  let #(items, _) =
    list.fold(messages, #([], 0), fn(acc, message) {
      let #(items, count) = acc
      case message, items {
        AssistantMessage(turn), _ if turn.calls != [] -> #(
          [Exchange(count + 1, turn, []), ..items],
          count + 1,
        )
        ToolResultMessage(call_id, content),
          [Exchange(number, turn, results), ..rest]
        -> {
          let call =
            list.find(turn.calls, fn(call) { call.id == call_id })
            |> option.from_result
          let entry = Entry(list.length(results) + 1, call_id, call, content)
          #(
            [Exchange(number, turn, list.append(results, [entry])), ..rest],
            count,
          )
        }
        _, _ -> #([Loose(message), ..items], count)
      }
    })
  list.reverse(items)
}

fn finished(turn: AssistantTurn, results: List(Entry)) -> Bool {
  list.all(turn.calls, fn(call) {
    list.any(results, fn(entry) { entry.call_id == call.id })
  })
}

// --- handles -------------------------------------------------------------------

type Handle {
  ExchangeHandle(exchange: Int)
  ResultHandle(exchange: Int, index: Int)
}

fn parse_handle(text: String) -> Result(Handle, Nil) {
  let positive = fn(digits) {
    case int.parse(digits) {
      Ok(number) if number > 0 -> Ok(number)
      _ -> Error(Nil)
    }
  }
  case string.trim(text) {
    "x" <> rest ->
      case string.split(rest, ".") {
        [exchange] -> result.map(positive(exchange), ExchangeHandle)
        [exchange, index] -> {
          use exchange <- result.try(positive(exchange))
          use index <- result.map(positive(index))
          ResultHandle(exchange, index)
        }
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn exchange_handle(exchange: Int) -> String {
  "x" <> int.to_string(exchange)
}

fn result_handle(exchange: Int, index: Int) -> String {
  exchange_handle(exchange) <> "." <> int.to_string(index)
}

fn numbers(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..numbers(from + 1, to)]
  }
}

/// A range of exchanges, `x1–x3`, or `x2` for one.
fn span(from: Int, to: Int) -> String {
  case from == to {
    True -> exchange_handle(from)
    False -> exchange_handle(from) <> "–" <> exchange_handle(to)
  }
}

// --- edits ---------------------------------------------------------------------

/// An exchange as edits before it see it.
type Seen {
  Seen(finished: Bool, results: List(Int), loose_before: Bool)
}

type State {
  State(
    /// Exchanges before the one being applied.
    seen: Dict(Int, Seen),
    /// Each result's content as the model first saw it: the recorded
    /// content, or for an applied edit the result the view computed.
    contents: Dict(String, String),
    elided: Set(String),
    /// Condensed ranges, each with its summary; never overlapping.
    condensed: List(#(Int, Int, String)),
    loose_pending: Bool,
  )
}

fn apply_edits(items: List(Item), applied: Set(#(Int, String))) -> State {
  let initial = State(dict.new(), dict.new(), set.new(), [], False)
  list.fold(items, initial, fn(state, item) {
    case item {
      Loose(_) -> State(..state, loose_pending: True)
      Exchange(number, turn, results) -> {
        let #(state, contents) =
          list.fold(results, #(state, []), fn(acc, entry) {
            let #(state, contents) = acc
            let handle = result_handle(number, entry.index)
            case entry.call {
              Some(call) ->
                case
                  public.is_view_tool(call.name)
                  && set.contains(applied, #(number, call.id))
                {
                  True -> {
                    let #(state, text) = apply_one(state, number, call)
                    #(state, [#(handle, text), ..contents])
                  }
                  False -> #(state, [#(handle, entry.recorded), ..contents])
                }
              None -> #(state, [#(handle, entry.recorded), ..contents])
            }
          })
        let seen =
          Seen(
            finished(turn, results),
            list.map(results, fn(entry) { entry.index }),
            state.loose_pending,
          )
        State(
          ..state,
          seen: dict.insert(state.seen, number, seen),
          contents: list.fold(contents, state.contents, fn(all, pair) {
            dict.insert(all, pair.0, pair.1)
          }),
          loose_pending: False,
        )
      }
    }
  })
}

fn refused(reason: String) -> String {
  "refused: " <> reason
}

fn apply_one(state: State, current: Int, call: ToolCall) -> #(State, String) {
  let arguments = call.arguments_json
  let name = call.name
  case name {
    _ if name == public.elide_tool ->
      case codec.decode_json(elide_codec(), arguments) {
        Ok(Elide(handles)) -> elide(state, current, handles)
        Error(_) -> #(state, refused("the arguments do not decode"))
      }
    _ if name == public.condense_tool ->
      case codec.decode_json(condense_codec(), arguments) {
        Ok(edit) -> condense(state, current, edit)
        Error(_) -> #(state, refused("the arguments do not decode"))
      }
    _ if name == public.recall_tool ->
      case codec.decode_json(recall_codec(), arguments) {
        Ok(Recall(handle)) -> #(state, recall(state, current, handle))
        Error(_) -> #(state, refused("the arguments do not decode"))
      }
    _ ->
      case codec.decode_json(note_codec(), arguments) {
        Ok(Note(text)) -> #(state, text)
        Error(_) -> #(state, refused("the arguments do not decode"))
      }
  }
}

/// The exchange `number` as an edit in exchange `current` may name it.
fn target(state: State, current: Int, number: Int) -> Result(Seen, String) {
  let handle = exchange_handle(number)
  case number == current, dict.get(state.seen, number) {
    True, _ -> Error(handle <> " is this edit's own exchange, still unfinished")
    False, Error(Nil) -> Error(handle <> " is unknown")
    False, Ok(Seen(finished: False, ..)) ->
      Error(handle <> " is unfinished: not all of its calls have results")
    False, Ok(seen) -> Ok(seen)
  }
}

fn condensed_into(state: State, number: Int) -> Result(#(Int, Int), Nil) {
  list.find_map(state.condensed, fn(range) {
    case range.0 <= number && number <= range.1 {
      True -> Ok(#(range.0, range.1))
      False -> Error(Nil)
    }
  })
}

/// The result handles `text` names, or why it names none.
fn elision_targets(
  state: State,
  current: Int,
  text: String,
) -> Result(List(String), String) {
  use handle <- result.try(
    parse_handle(text)
    |> result.replace_error(text <> " is not a handle like x3 or x3.1"),
  )
  use seen <- result.try(target(state, current, handle.exchange))
  use Nil <- result.try(case condensed_into(state, handle.exchange) {
    Ok(#(from, to)) ->
      Error(
        exchange_handle(handle.exchange)
        <> " is already condensed into "
        <> span(from, to),
      )
    Error(Nil) -> Ok(Nil)
  })
  case handle {
    ExchangeHandle(number) ->
      Ok(list.map(seen.results, result_handle(number, _)))
    ResultHandle(number, index) ->
      case list.contains(seen.results, index) {
        True -> Ok([result_handle(number, index)])
        False -> Error(result_handle(number, index) <> " is unknown")
      }
  }
}

fn elide(
  state: State,
  current: Int,
  handles: List(String),
) -> #(State, String) {
  let outcomes = list.map(handles, elision_targets(state, current, _))
  case handles, result.partition(outcomes) {
    [], _ -> #(state, refused("name at least one handle, like x3 or x3.1"))
    _, #(targets, []) -> #(
      State(
        ..state,
        elided: list.fold(list.flatten(targets), state.elided, set.insert),
      ),
      "elided " <> string.join(handles, ", "),
    )
    _, #(_, reasons) -> #(
      state,
      refused(string.join(list.reverse(reasons), "; ")),
    )
  }
}

fn condense(state: State, current: Int, edit: Condense) -> #(State, String) {
  let exchange = fn(text) {
    case parse_handle(text) {
      Ok(ExchangeHandle(number)) -> Ok(number)
      _ -> Error(text <> " is not an exchange handle like x3")
    }
  }
  let checked = {
    use from <- result.try(exchange(edit.from))
    use to <- result.try(exchange(edit.to))
    use Nil <- result.try(case from <= to {
      True -> Ok(Nil)
      False -> Error(edit.from <> " comes after " <> edit.to)
    })
    use seen <- result.try(
      numbers(from, to)
      |> list.try_map(fn(number) {
        target(state, current, number)
        |> result.map(fn(seen) { #(number, seen) })
      }),
    )
    use Nil <- result.try(
      case
        list.find(seen, fn(pair) { pair.0 > from && { pair.1 }.loose_before })
      {
        Ok(#(number, _)) ->
          Error(
            "a user message before "
            <> exchange_handle(number)
            <> " is protected and cannot be condensed",
          )
        Error(Nil) -> Ok(Nil)
      },
    )
    use Nil <- result.map(
      case
        list.find(state.condensed, fn(range) {
          let overlaps = range.0 <= to && from <= range.1
          let inside = from <= range.0 && range.1 <= to
          overlaps && !inside
        })
      {
        Ok(#(a, b, _)) ->
          Error(span(from, to) <> " cuts through the condensed " <> span(a, b))
        Error(Nil) -> Ok(Nil)
      },
    )
    #(from, to)
  }
  case checked {
    Error(reason) -> #(state, refused(reason))
    Ok(#(from, to)) -> {
      let kept =
        list.filter(state.condensed, fn(range) {
          range.1 < from || range.0 > to
        })
      #(
        State(..state, condensed: [#(from, to, edit.summary), ..kept]),
        "[" <> span(from, to) <> " condensed] " <> edit.summary,
      )
    }
  }
}

fn recall(state: State, current: Int, text: String) -> String {
  let found = {
    use handle <- result.try(
      parse_handle(text)
      |> result.replace_error(text <> " is not a result handle like x3.1"),
    )
    use #(number, index) <- result.try(case handle {
      ResultHandle(number, index) -> Ok(#(number, index))
      ExchangeHandle(_) ->
        Error("recall names one result, like " <> text <> ".1")
    })
    use _ <- result.try(target(state, current, number))
    dict.get(state.contents, result_handle(number, index))
    |> result.replace_error(result_handle(number, index) <> " is unknown")
  }
  case found {
    Ok(content) -> content
    Error(reason) -> refused(reason)
  }
}

// --- rendering -----------------------------------------------------------------

/// How a result appears: as the model first saw it, elided by the model, or
/// elided by Fabric for the window, in this view or an earlier one.
type Shown {
  Whole
  ElidedByModel
  ElidedForWindow
}

fn render(
  items: List(Item),
  state: State,
  window: Int,
  forced: Set(String),
) -> List(Message) {
  list.flat_map(items, fn(item) {
    case item {
      Loose(message) -> [message]
      // A condensed exchange leaves the view; its summary is the result
      // of the condense call that made it.
      Exchange(number, turn, results) ->
        case condensed_into(state, number) {
          Ok(_) -> []
          Error(Nil) -> [
            AssistantMessage(turn),
            ..list.map(results, fn(entry) {
              ToolResultMessage(
                entry.call_id,
                show(
                  state,
                  number,
                  turn,
                  entry,
                  shown(state, forced, result_handle(number, entry.index)),
                  window,
                ),
              )
            })
          ]
        }
    }
  })
}

fn shown(state: State, forced: Set(String), handle: String) -> Shown {
  case set.contains(forced, handle), set.contains(state.elided, handle) {
    True, _ -> ElidedForWindow
    False, True -> ElidedByModel
    False, False -> Whole
  }
}

fn content(state: State, number: Int, entry: Entry) -> String {
  dict.get(state.contents, result_handle(number, entry.index))
  |> result.unwrap(entry.recorded)
}

fn show(
  state: State,
  number: Int,
  turn: AssistantTurn,
  entry: Entry,
  shown: Shown,
  window: Int,
) -> String {
  let handle = result_handle(number, entry.index)
  let text = content(state, number, entry)
  let size = fn(count) { " ≈" <> public.tokens(count) <> " tokens" }
  let label = case entry.index {
    1 -> {
      let exchange =
        turn_tokens(turn)
        + list.fold(
          dict.get(state.seen, number)
            |> result.map(fn(seen) { seen.results })
            |> result.unwrap([]),
          0,
          fn(total, index) {
            total
            + tokens_of(
              dict.get(state.contents, result_handle(number, index))
              |> result.unwrap(""),
            )
          },
        )
      "["
      <> exchange_handle(number)
      <> size(exchange)
      <> " · "
      <> handle
      <> size(tokens_of(text))
      <> "]"
    }
    _ -> "[" <> handle <> size(tokens_of(text)) <> "]"
  }
  let recall_hint = public.recall_tool <> " {\"handle\": \"" <> handle <> "\"}"
  case shown {
    Whole -> label <> "\n" <> text
    ElidedByModel -> label <> " elided; " <> recall_hint <> " brings it back"
    ElidedForWindow ->
      label
      <> " elided by Fabric: the view would exceed the window of "
      <> public.tokens(window)
      <> " tokens. Free space with "
      <> public.elide_tool
      <> " or "
      <> public.condense_tool
      <> ", then "
      <> recall_hint
      <> " brings it back"
  }
}

/// Applies Fabric's earlier elisions (`by_fabric`), then elides the newest
/// results not yet elided, one at a time, until the view fits the window.
/// A result whose stub is no smaller than it is never elided. Each
/// result's size is computed once: eliding one changes only its own
/// message, so the view is rendered twice, before and after.
fn fit(
  items: List(Item),
  state: State,
  by_fabric: Set(String),
  reserved: Int,
  window: Int,
) -> Result(Built, Int) {
  // Fabric's earlier elisions of results that a condensation has since
  // removed are kept: they change nothing while the range stays condensed.
  let base = render(items, state, window, by_fabric)
  let tokens = reserved + estimate(base)
  let candidates =
    items
    |> list.reverse
    |> list.flat_map(fn(item) {
      case item {
        Exchange(number, turn, results) ->
          case condensed_into(state, number) {
            Ok(_) -> []
            Error(Nil) ->
              results
              |> list.reverse
              |> list.filter_map(fn(entry) {
                let handle = result_handle(number, entry.index)
                case shown(state, by_fabric, handle) {
                  Whole -> {
                    let size = fn(shown) {
                      tokens_of(show(state, number, turn, entry, shown, window))
                    }
                    case size(Whole) - size(ElidedForWindow) {
                      saved if saved > 0 -> Ok(#(handle, saved))
                      _ -> Error(Nil)
                    }
                  }
                  ElidedByModel | ElidedForWindow -> Error(Nil)
                }
              })
          }
        Loose(_) -> []
      }
    })
  case fit_loop(tokens, candidates, window, []) {
    Error(tokens) -> Error(tokens)
    Ok(#(_, [])) -> Ok(Built(base, tokens, []))
    Ok(#(tokens, elided)) -> {
      let forced = list.fold(elided, by_fabric, set.insert)
      Ok(Built(render(items, state, window, forced), tokens, elided))
    }
  }
}

/// The candidates elided, newest first, until `tokens` fits the window.
fn fit_loop(
  tokens: Int,
  candidates: List(#(String, Int)),
  window: Int,
  elided: List(String),
) -> Result(#(Int, List(String)), Int) {
  case tokens <= window, candidates {
    True, _ -> Ok(#(tokens, list.reverse(elided)))
    False, [] -> Error(tokens)
    False, [#(handle, saved), ..rest] ->
      fit_loop(tokens - saved, rest, window, [handle, ..elided])
  }
}

// --- sizes ---------------------------------------------------------------------

fn turn_tokens(turn: AssistantTurn) -> Int {
  tokens_of(turn.text)
  + list.fold(turn.calls, 0, fn(total, call) {
    total + tokens_of(call.name) + tokens_of(call.arguments_json)
  })
}

fn message_tokens(message: Message) -> Int {
  case message {
    UserMessage(text) -> tokens_of(text)
    ToolResultMessage(_, content) -> tokens_of(content)
    AssistantMessage(turn) -> turn_tokens(turn)
  }
}

/// The view edits of `transcript` whose action succeeded, by exchange
/// number and call id. The first `initial` messages are the run's input:
/// their exchanges (imported history) have no actions in this run. Each
/// later exchange is the batch of `history` of the same position.
pub fn applied(
  transcript: List(Message),
  initial: Int,
  history: List(run.ActionRecord),
) -> Set(#(Int, String)) {
  let exchanges = fn(messages: List(Message)) {
    list.filter_map(messages, fn(message) {
      case message {
        AssistantMessage(turn) if turn.calls != [] -> Ok(turn)
        _ -> Error(Nil)
      }
    })
  }
  let imported = list.length(exchanges(list.take(transcript, initial)))
  let batches = list.chunk(history, fn(action) { action.id.turn })
  exchanges(list.drop(transcript, initial))
  |> list.zip(batches)
  |> list.index_fold(set.new(), fn(applied, pair, position) {
    let #(_, batch) = pair
    let number = imported + position + 1
    list.fold(batch, applied, fn(applied, action) {
      case public.is_view_tool(action.call.name), action.state {
        True, run.Succeeded(_) -> set.insert(applied, #(number, action.call.id))
        _, _ -> applied
      }
    })
  })
}
