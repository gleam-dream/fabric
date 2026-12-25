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
////
//// History carried over from an earlier run's view (ADR 0034) holds stubs
//// (`model.ElidedResultMessage`), which start elided, and condensations
//// (`model.CondensedMessage`), each the result of the condense call that
//// made it. A condensation's exchanges are gone; the results they held are
//// numbered as one exchange of their own, just before the exchange of the
//// condense call, whose result names them. Their content is in another run's record:
//// recalling one is resolved through the store when the recall's action
//// runs (`retained_target`, `retained_content`), and the view shows the
//// action's recorded result, so the view stays a function of this run's
//// record. Imported loose messages (earlier prompts and answers) may lie
//// inside a condensed range; this run's own prompt and the messages it
//// generated may not.

import fabric/internal/run_id
import fabric/media.{type Media}
import fabric/model.{
  type AssistantTurn, type Message, type Retained, type ToolCall,
  AssistantMessage, CondensedMessage, ElidedResultMessage, Retained, StatusLine,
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
/// `frontier` and `latest` are where the view's stable prefixes end, in
/// messages (`ends`).
pub type Built {
  Built(
    messages: List(Message),
    tokens: Int,
    elided: List(String),
    frontier: Option(Int),
    latest: Option(Int),
  )
}

/// The view of `messages` within `window` tokens, of which `reserved` (the
/// system prompt and tool declarations) are taken. `applied` names the view
/// edits whose action succeeded, by exchange number and call id; any other
/// view call shows its recorded result. The first `editable` messages are
/// imported history a condensation may span (`editable`). `by_fabric` names
/// the results Fabric elided for the window in earlier views, which stay
/// elided. `Error(tokens)` when the view does not fit even with every
/// result elided.
pub fn build(
  messages: List(Message),
  applied: Set(#(Int, String)),
  editable editable: Int,
  by_fabric by_fabric: List(String),
  reserved reserved: Int,
  window window: Int,
) -> Result(Built, Int) {
  let items = parse(messages, editable)
  let state = apply_edits(items, applied)
  fit(items, state, set.from_list(by_fabric), reserved, window)
}

/// How many of a run's first messages are imported history: its original
/// input (`initial` messages) without the current prompt it ends with, if
/// it ends with one.
pub fn editable(transcript: List(Message), initial: Int) -> Int {
  case list.drop(transcript, initial - 1) {
    [UserMessage(_), ..] if initial > 0 -> initial - 1
    _ -> initial
  }
}

/// The run `run`'s view of its record, for the run that continues from it:
/// every edit applied, no handles, no status line and no overflow elision.
/// A result the view elided is a stub, condensed exchanges are gone, and the
/// result of the condense call that removed them is a condensation naming
/// the results they held. Each names the run whose record keeps the
/// content: this run, or the earlier run a carried-over stub or
/// condensation already named. Fabric's elisions for the window are left
/// out: the next run has a window of its own.
pub fn final(
  transcript: List(Message),
  initial: Int,
  history: List(run.ActionRecord),
  run: String,
) -> List(Message) {
  let items = parse(transcript, editable(transcript, initial))
  let state = apply_edits(items, applied(transcript, initial, history))
  let run = run_id.from_string(run)
  let #(messages, _) =
    list.fold(items, #([], 0), fn(acc, item) {
      let #(messages, last) = acc
      case item {
        Loose(message, editable) ->
          case editable && inside(state, last) {
            True -> #(messages, last)
            False -> #([message, ..messages], last)
          }
        Exchange(number, turn, results) -> {
          let shown = case condensed_into(state, number) {
            Ok(_) -> []
            Error(Nil) -> [
              AssistantMessage(turn),
              ..list.map(results, fn(entry) {
                let handle = result_handle(number, entry.index)
                case
                  set.contains(state.elided, handle),
                  made_by(state, number, entry.call_id)
                {
                  True, _ ->
                    ElidedResultMessage(
                      entry.call_id,
                      retained_of(state, run, number, entry.index),
                    )
                  False, Ok(range) ->
                    CondensedMessage(
                      entry.call_id,
                      range.summary,
                      condensation(items, state, run, range),
                    )
                  False, Error(Nil) ->
                    ToolResultMessage(
                      entry.call_id,
                      content(state, number, entry),
                      entry.media,
                    )
                }
              })
            ]
          }
          #(list.append(list.reverse(shown), messages), number)
        }
        Folded(number, ..) -> #(messages, number)
        // A run's status lines stay in the run that sent them.
        Status(_) -> #(messages, last)
      }
    })
  list.reverse(messages)
}

/// The condensed range whose summary is the result of the call `call_id` of
/// exchange `number`.
fn made_by(state: State, number: Int, call_id: String) -> Result(Range, Nil) {
  list.find(state.condensed, fn(range) { range.by == #(number, call_id) })
}

/// The results a condensed range held, oldest first.
fn condensation(
  items: List(Item),
  state: State,
  run: run_id.RunId,
  range: Range,
) -> List(Retained) {
  list.flat_map(items, fn(item) {
    case item {
      Exchange(number, _, results)
        if range.from <= number && number <= range.to
      ->
        list.map(results, fn(entry) {
          retained_of(state, run, number, entry.index)
        })
      Folded(number, _, results, _)
        if range.from <= number && number <= range.to
      -> results
      _ -> []
    }
  })
}

/// Where the content of result `x<number>.<index>` is kept: the earlier
/// run a carried-over stub names, or else this run.
fn retained_of(
  state: State,
  run: run_id.RunId,
  number: Int,
  index: Int,
) -> Retained {
  let handle = result_handle(number, index)
  case dict.get(state.retained, handle) {
    Ok(retained) -> retained
    Error(Nil) ->
      Retained(
        run:,
        exchange: number,
        result: index,
        tokens: dict.get(state.sizes, handle) |> result.unwrap(0),
      )
  }
}

/// The content another run's record must supply for the recall `call`, the
/// last exchange of `transcript` being the one it belongs to: the
/// carried-over stub or condensed result its handle names. `None` when the
/// recall is refused or names content this run's record holds, which the
/// view computes itself.
pub fn retained_target(
  transcript: List(Message),
  initial: Int,
  history: List(run.ActionRecord),
  call: ToolCall,
) -> Option(Retained) {
  case codec.decode_json(recall_codec(), call.arguments_json) {
    Error(_) -> None
    Ok(Recall(text)) -> {
      let items = parse(transcript, editable(transcript, initial))
      let state = apply_edits(items, applied(transcript, initial, history))
      let current =
        list.fold(items, 0, fn(last, item) {
          case item {
            Exchange(number, ..) | Folded(number, ..) -> number
            Loose(..) | Status(..) -> last
          }
        })
      case recall_target(state, current, text) {
        Ok(handle) -> dict.get(state.retained, handle) |> option.from_result
        Error(_) -> None
      }
    }
  }
}

/// The content of result `x<exchange>.<result>` as the view of the run
/// whose record this is first showed it. `Error(Nil)` when that view has no
/// such result, or keeps it only as a reference to another run.
pub fn retained_content(
  transcript: List(Message),
  initial: Int,
  history: List(run.ActionRecord),
  exchange: Int,
  result: Int,
) -> Result(String, Nil) {
  let items = parse(transcript, editable(transcript, initial))
  let state = apply_edits(items, applied(transcript, initial, history))
  let handle = result_handle(exchange, result)
  case dict.has_key(state.retained, handle) {
    True -> Error(Nil)
    False -> dict.get(state.contents, handle)
  }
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
  use <- codec.record
  use handles <- codec.field(
    "handles",
    codec.list(codec.string())
      |> codec.describe(
        "Exchange handles like x3, or result handles like x3.1, from earlier exchanges.",
      ),
    get: fn(elide: Elide) { elide.handles },
  )
  codec.build(fn(row) { Elide(handles(row)) })
}

fn condense_codec() -> Codec(Condense) {
  use <- codec.record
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
  codec.build(fn(row) {
    Condense(from: from(row), to: to(row), summary: summary(row))
  })
}

fn recall_codec() -> Codec(Recall) {
  use <- codec.record
  use handle <- codec.field(
    "handle",
    codec.string() |> codec.describe("A result handle, like x3.1."),
    get: fn(recall: Recall) { recall.handle },
  )
  codec.build(fn(row) { Recall(handle(row)) })
}

fn note_codec() -> Codec(Note) {
  use <- codec.record
  use text <- codec.field(
    "text",
    codec.string() |> codec.describe("The note."),
    get: fn(note: Note) { note.text },
  )
  codec.build(fn(row) { Note(text(row)) })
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
  /// A message outside any exchange. `editable` for imported history, which
  /// a condensation may span; a run's own prompt and generated messages are
  /// protected.
  Loose(message: Message, editable: Bool)
  /// A recorded status line (ADR 0044). It belongs to the exchange of the
  /// reply that answered it, the next exchange: a condensation of that
  /// exchange drops it, an elision keeps it. No handle names it.
  Status(text: String)
  Exchange(number: Int, turn: AssistantTurn, results: List(Entry))
  /// The results a condensation carried over from an earlier run's view
  /// held, numbered as one exchange. `by` names the exchange and call whose
  /// result is the condensation: the exchange right after this one.
  Folded(
    number: Int,
    summary: String,
    results: List(Retained),
    by: #(Int, String),
  )
}

/// One result of an exchange, addressed as `x<exchange>.<index>`. `stub`
/// is set for a result an earlier run's view elided, whose content another
/// record keeps. `folds` is set for a carried-over condensation: its
/// summary and the results it held.
type Entry {
  Entry(
    index: Int,
    call_id: String,
    call: Option(ToolCall),
    recorded: String,
    media: List(Media),
    stub: Option(Retained),
    folds: Option(#(String, List(Retained))),
  )
}

fn parse(messages: List(Message), editable: Int) -> List(Item) {
  let attach = fn(items, call_id, recorded, media, stub, folds) {
    case items {
      [Exchange(number, turn, results), ..rest] -> {
        let call =
          list.find(turn.calls, fn(call) { call.id == call_id })
          |> option.from_result
        let entry =
          Entry(
            list.length(results) + 1,
            call_id,
            call,
            recorded,
            media,
            stub,
            folds,
          )
        Ok([Exchange(number, turn, list.append(results, [entry])), ..rest])
      }
      _ -> Error(Nil)
    }
  }
  let items =
    list.index_fold(messages, [], fn(items, message, position) {
      let loose = fn() { [Loose(message, position < editable), ..items] }
      case message {
        AssistantMessage(turn) if turn.calls != [] -> [
          Exchange(0, turn, []),
          ..items
        ]
        ToolResultMessage(call_id, content, media) ->
          attach(items, call_id, content, media, None, None)
          |> result.lazy_unwrap(loose)
        ElidedResultMessage(call_id, retained) ->
          attach(items, call_id, "", [], Some(retained), None)
          |> result.lazy_unwrap(loose)
        CondensedMessage(call_id, summary, results) ->
          attach(items, call_id, "", [], None, Some(#(summary, results)))
          |> result.lazy_unwrap(loose)
        StatusLine(text) -> [Status(text), ..items]
        _ -> loose()
      }
    })
  number(list.reverse(items), 0, [])
}

/// Numbers the exchanges in order. The results of each carried-over
/// condensation an exchange holds come first, as an exchange of their own,
/// and the condensation's recorded content is the summary that names them.
fn number(items: List(Item), count: Int, done: List(Item)) -> List(Item) {
  case items {
    [] -> list.reverse(done)
    [Exchange(_, turn, results), ..rest] -> {
      let folded = list.count(results, fn(entry) { entry.folds != None })
      let exchange = count + folded + 1
      let #(results, folded_items, _) =
        list.fold(results, #([], [], count), fn(acc, entry) {
          let #(results, folded_items, count) = acc
          case entry.folds {
            None -> #([entry, ..results], folded_items, count)
            Some(#(summary, held)) -> {
              let number = count + 1
              #(
                [
                  Entry(
                    ..entry,
                    recorded: folded_summary(number, held, summary),
                  ),
                  ..results
                ],
                [
                  Folded(number, summary, held, #(exchange, entry.call_id)),
                  ..folded_items
                ],
                number,
              )
            }
          }
        })
      number(rest, exchange, [
        Exchange(exchange, turn, list.reverse(results)),
        ..list.append(folded_items, done)
      ])
    }
    [item, ..rest] -> number(rest, count, [item, ..done])
  }
}

/// A carried-over condensation as its condense call's result shows it.
fn folded_summary(
  number: Int,
  held: List(Retained),
  summary: String,
) -> String {
  let recallable = case list.length(held) {
    0 -> ""
    1 -> ", " <> result_handle(number, 1) <> " recallable"
    count ->
      ", "
      <> result_handle(number, 1)
      <> "–"
      <> result_handle(number, count)
      <> " recallable"
  }
  "["
  <> exchange_handle(number)
  <> " condensed"
  <> recallable
  <> "] "
  <> summary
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

/// A condensed range of exchanges, made by the call `by.1` of exchange
/// `by.0`, whose result holds the summary.
type Range {
  Range(from: Int, to: Int, summary: String, by: #(Int, String))
}

type State {
  State(
    /// Exchanges before the one being applied.
    seen: Dict(Int, Seen),
    /// Each result's content as the model first saw it: the recorded
    /// content, or for an applied edit the result the view computed. A
    /// carried-over stub or condensed result has none.
    contents: Dict(String, String),
    /// Each result's approximate size in tokens, fixed when it first
    /// appears.
    sizes: Dict(String, Int),
    /// The results whose content another run's record keeps.
    retained: Dict(String, Retained),
    elided: Set(String),
    /// Condensed ranges, each with its summary; never overlapping.
    condensed: List(Range),
    /// The results that hold a condensed range's summary, by handle: a
    /// condense call's own result, or a carried-over condensation.
    summaries: Set(String),
    loose_pending: Bool,
  )
}

fn apply_edits(items: List(Item), applied: Set(#(Int, String))) -> State {
  let initial =
    State(
      seen: dict.new(),
      contents: dict.new(),
      sizes: dict.new(),
      retained: dict.new(),
      elided: set.new(),
      condensed: [],
      summaries: set.new(),
      loose_pending: False,
    )
  list.fold(items, initial, fn(state, item) {
    case item {
      Loose(_, editable: True) | Status(_) -> state
      Loose(_, editable: False) -> State(..state, loose_pending: True)
      Folded(number, summary, results, by) -> {
        let indices = list.index_map(results, fn(_, index) { index + 1 })
        let #(sizes, retained) =
          list.index_fold(
            results,
            #(state.sizes, state.retained),
            fn(acc, retained, index) {
              let handle = result_handle(number, index + 1)
              #(
                dict.insert(acc.0, handle, retained.tokens),
                dict.insert(acc.1, handle, retained),
              )
            },
          )
        State(
          ..state,
          seen: dict.insert(
            state.seen,
            number,
            Seen(True, indices, state.loose_pending),
          ),
          sizes:,
          retained:,
          condensed: [Range(number, number, summary, by), ..state.condensed],
          loose_pending: False,
        )
      }
      Exchange(number, turn, results) -> {
        let #(state, contents) =
          list.fold(results, #(state, []), fn(acc, entry) {
            let #(state, contents) = acc
            let handle = result_handle(number, entry.index)
            case entry.stub, entry.call {
              Some(retained), _ -> #(
                State(
                  ..state,
                  retained: dict.insert(state.retained, handle, retained),
                  elided: set.insert(state.elided, handle),
                ),
                contents,
              )
              None, Some(call) ->
                case
                  public.is_view_tool(call.name)
                  && set.contains(applied, #(number, call.id))
                {
                  True -> {
                    let #(state, text) =
                      apply_one(state, number, call, entry.recorded)
                    #(state, [#(handle, text), ..contents])
                  }
                  False -> #(state, [#(handle, entry.recorded), ..contents])
                }
              None, None -> #(state, [#(handle, entry.recorded), ..contents])
            }
          })
        let sizes =
          list.fold(results, state.sizes, fn(sizes, entry) {
            let handle = result_handle(number, entry.index)
            let size = case entry.stub {
              Some(retained) -> retained.tokens
              None ->
                tokens_of(
                  list.key_find(contents, handle)
                  |> result.unwrap(entry.recorded),
                )
                + media_tokens(entry.media)
            }
            dict.insert(sizes, handle, size)
          })
        let seen =
          Seen(
            finished(turn, results),
            list.map(results, fn(entry) { entry.index }),
            state.loose_pending,
          )
        let summaries =
          list.fold(results, state.summaries, fn(summaries, entry) {
            case made_by(state, number, entry.call_id) {
              Ok(_) -> set.insert(summaries, result_handle(number, entry.index))
              Error(Nil) -> summaries
            }
          })
        State(
          ..state,
          summaries:,
          seen: dict.insert(state.seen, number, seen),
          contents: list.fold(contents, state.contents, fn(all, pair) {
            dict.insert(all, pair.0, pair.1)
          }),
          sizes:,
          loose_pending: False,
        )
      }
    }
  })
}

fn refused(reason: String) -> String {
  "refused: " <> reason
}

/// The edit `call` of exchange `current` applied, with its result. A recall
/// of content another run's record keeps shows `recorded`, the content its
/// action read from that record.
fn apply_one(
  state: State,
  current: Int,
  call: ToolCall,
  recorded: String,
) -> #(State, String) {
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
        Ok(edit) -> condense(state, current, call.id, edit)
        Error(_) -> #(state, refused("the arguments do not decode"))
      }
    _ if name == public.recall_tool ->
      case codec.decode_json(recall_codec(), arguments) {
        Ok(Recall(handle)) -> #(state, recall(state, current, handle, recorded))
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

fn condensed_into(state: State, number: Int) -> Result(Range, Nil) {
  list.find(state.condensed, fn(range) {
    range.from <= number && number <= range.to
  })
}

/// Whether a loose message after exchange `last` lies inside a condensed
/// range.
fn inside(state: State, last: Int) -> Bool {
  list.any(state.condensed, fn(range) {
    range.from <= last && last + 1 <= range.to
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
    Ok(range) ->
      Error(
        exchange_handle(handle.exchange)
        <> " is already condensed into "
        <> span(range.from, range.to),
      )
    Error(Nil) -> Ok(Nil)
  })
  use targets <- result.try(case handle {
    ExchangeHandle(number) ->
      Ok(list.map(seen.results, result_handle(number, _)))
    ResultHandle(number, index) ->
      case list.contains(seen.results, index) {
        True -> Ok([result_handle(number, index)])
        False -> Error(result_handle(number, index) <> " is unknown")
      }
  })
  // A summary is the only place a condensed range's results are named:
  // eliding it would lose them, in this view and in the next run's.
  case list.find(targets, set.contains(state.summaries, _)) {
    Ok(summary) ->
      Error(
        summary
        <> " holds the summary of a condensation and cannot be elided; condense a range around it instead",
      )
    Error(Nil) -> Ok(targets)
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

fn condense(
  state: State,
  current: Int,
  call_id: String,
  edit: Condense,
) -> #(State, String) {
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
    use Nil <- result.try(
      case
        list.find(state.condensed, fn(range) {
          let overlaps = range.from <= to && from <= range.to
          let inside = from <= range.from && range.to <= to
          overlaps && !inside
        })
      {
        Ok(range) ->
          Error(
            span(from, to)
            <> " cuts through the condensed "
            <> span(range.from, range.to),
          )
        Error(Nil) -> Ok(Nil)
      },
    )
    // The summary of a condensed range is a result: removing its exchange
    // without the range would leave the range with no summary.
    use Nil <- result.map(
      case
        list.find(state.condensed, fn(range) {
          let holds = from <= range.by.0 && range.by.0 <= to
          let inside = from <= range.from && range.to <= to
          holds && !inside
        })
      {
        Ok(range) ->
          Error(
            exchange_handle(range.by.0)
            <> " holds the summary of the condensed "
            <> span(range.from, range.to)
            <> ", which "
            <> span(from, to)
            <> " leaves out",
          )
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
          range.to < from || range.from > to
        })
      #(
        State(..state, condensed: [
          Range(from, to, edit.summary, #(current, call_id)),
          ..kept
        ]),
        "[" <> span(from, to) <> " condensed] " <> edit.summary,
      )
    }
  }
}

/// The result handle a recall in exchange `current` names, or why it names
/// none.
fn recall_target(
  state: State,
  current: Int,
  text: String,
) -> Result(String, String) {
  use handle <- result.try(
    parse_handle(text)
    |> result.replace_error(text <> " is not a result handle like x3.1"),
  )
  use #(number, index) <- result.try(case handle {
    ResultHandle(number, index) -> Ok(#(number, index))
    ExchangeHandle(_) -> Error("recall names one result, like " <> text <> ".1")
  })
  use seen <- result.try(target(state, current, number))
  case list.contains(seen.results, index) {
    True -> Ok(result_handle(number, index))
    False -> Error(result_handle(number, index) <> " is unknown")
  }
}

fn recall(
  state: State,
  current: Int,
  text: String,
  recorded: String,
) -> String {
  let found = {
    use handle <- result.try(recall_target(state, current, text))
    case dict.has_key(state.retained, handle) {
      True -> Ok(recorded)
      False ->
        dict.get(state.contents, handle)
        |> result.replace_error(handle <> " is unknown")
    }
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
  // `messages` and `pending` are newest first; a status line waits in
  // `pending` for the exchange it belongs to.
  let #(messages, _, pending) =
    list.fold(items, #([], 0, []), fn(acc, item) {
      let #(messages, last, pending) = acc
      case item {
        Status(text) -> #(messages, last, [StatusLine(text), ..pending])
        Loose(message, editable) -> {
          let messages = list.append(pending, messages)
          case editable && inside(state, last) {
            True -> #(messages, last, [])
            False -> #([message, ..messages], last, [])
          }
        }
        // A condensed exchange leaves the view, its status line with it;
        // its summary is the result of the condense call that made it.
        Exchange(number, turn, results) ->
          case condensed_into(state, number) {
            Ok(_) -> #(messages, number, [])
            Error(Nil) -> {
              let shown = [
                AssistantMessage(turn),
                ..list.map(results, fn(entry) {
                  let handle = result_handle(number, entry.index)
                  let shown = shown(state, forced, handle)
                  // An elided result's media leave the view with its text.
                  let media = case shown {
                    Whole -> entry.media
                    ElidedByModel | ElidedForWindow -> []
                  }
                  ToolResultMessage(
                    entry.call_id,
                    show(state, number, turn, entry, shown, window),
                    media,
                  )
                })
              ]
              #(
                list.append(list.reverse(shown), list.append(pending, messages)),
                number,
                [],
              )
            }
          }
        Folded(number, ..) -> #(messages, number, pending)
      }
    })
  list.reverse(list.append(pending, messages))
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

fn size(state: State, handle: String) -> Int {
  dict.get(state.sizes, handle) |> result.unwrap(0)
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
  let sized = fn(count) { " ≈" <> public.tokens(count) <> " tokens" }
  let label = case entry.index {
    1 -> {
      let exchange =
        turn_tokens(turn)
        + list.fold(
          dict.get(state.seen, number)
            |> result.map(fn(seen) { seen.results })
            |> result.unwrap([]),
          0,
          fn(total, index) { total + size(state, result_handle(number, index)) },
        )
      "["
      <> exchange_handle(number)
      <> sized(exchange)
      <> " · "
      <> handle
      <> sized(size(state, handle))
      <> "]"
    }
    _ -> "[" <> handle <> sized(size(state, handle)) <> "]"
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
/// A result whose stub is no smaller than its text and media together is
/// never elided. Each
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
                    // An elided result's media leave the view with it.
                    let whole = size(Whole) + media_tokens(entry.media)
                    case whole - size(ElidedForWindow) {
                      saved if saved > 0 -> Ok(#(handle, saved))
                      _ -> Error(Nil)
                    }
                  }
                  ElidedByModel | ElidedForWindow -> Error(Nil)
                }
              })
          }
        Loose(..) | Folded(..) | Status(_) -> []
      }
    })
  case fit_loop(tokens, candidates, window, []) {
    Error(tokens) -> Error(tokens)
    Ok(#(_, [])) -> {
      let #(frontier, latest) = ends(items, state, by_fabric)
      Ok(Built(base, tokens, [], frontier, latest))
    }
    Ok(#(tokens, elided)) -> {
      let forced = list.fold(elided, by_fabric, set.insert)
      let #(frontier, latest) = ends(items, state, forced)
      Ok(Built(
        render(items, state, window, forced),
        tokens,
        elided,
        frontier,
        latest,
      ))
    }
  }
}

/// Where the view's stable prefixes end, counted in the messages `render`
/// shows, for the request's cache breakpoints (ADR 0043). `frontier` is the
/// end of the exchange that holds the newest condensation's summary, and
/// `latest` the end of the latest exchange, unless one of its results is
/// elided or the exchange is condensed: the next request would not repeat
/// this one up to there. Each ends on a result, never on an assistant
/// message, so no prefix ends on a block a provider cannot mark.
fn ends(
  items: List(Item),
  state: State,
  forced: Set(String),
) -> #(Option(Int), Option(Int)) {
  let holder =
    list.fold(state.condensed, None, fn(newest, range) {
      case newest {
        Some(number) if number >= range.by.0 -> newest
        _ ->
          case condensed_into(state, range.by.0) {
            Ok(_) -> newest
            Error(Nil) -> Some(range.by.0)
          }
      }
    })
  // `pending` counts the status lines waiting for their exchange, as in
  // `render`.
  let #(_, _, _, frontier, latest) =
    list.fold(items, #(0, 0, 0, None, None), fn(acc, item) {
      let #(count, last, pending, frontier, latest) = acc
      case item {
        Status(_) -> #(count, last, pending + 1, frontier, latest)
        Loose(_, editable) ->
          case editable && inside(state, last) {
            True -> #(count + pending, last, 0, frontier, latest)
            False -> #(count + pending + 1, last, 0, frontier, latest)
          }
        Folded(number, ..) -> #(count, number, pending, frontier, latest)
        Exchange(number, _, results) ->
          case condensed_into(state, number), results {
            Ok(_), _ -> #(count, number, 0, frontier, None)
            Error(Nil), [] -> #(count + pending + 1, number, 0, frontier, None)
            Error(Nil), _ -> {
              let end = count + pending + 1 + list.length(results)
              let frontier = case holder == Some(number) {
                True -> Some(end)
                False -> frontier
              }
              let elided =
                list.any(results, fn(entry) {
                  shown(state, forced, result_handle(number, entry.index))
                  != Whole
                })
              let latest = case elided {
                True -> None
                False -> Some(end)
              }
              #(end, number, 0, frontier, latest)
            }
          }
      }
    })
  #(frontier, latest)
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
  let bytes = fn(text: Option(String)) {
    case text {
      Some(text) -> string.byte_size(text)
      None -> 0
    }
  }
  let replay =
    list.fold(turn.calls, 0, fn(total, call) {
      total + bytes(call.provider_state)
    })
    + bytes(option.map(turn.data, fn(data) { data.value }))
  tokens_of(turn.text)
  + list.fold(turn.calls, 0, fn(total, call) {
    total + tokens_of(call.name) + tokens_of(call.arguments_json)
  })
  + replay_tokens(replay)
}

/// The approximate size of `bytes` of provider replay data, in tokens:
/// about 0.4 a byte, the rate measured from Gemini's billing of its thought
/// signatures (ADR 0045). Opaque base64 packs fewer bytes into a token than
/// text does.
fn replay_tokens(bytes: Int) -> Int {
  { bytes * 2 + 4 } / 5
}

/// The approximate size of `items` in tokens (ADR 0048). An image counts a
/// fixed estimate, that of a screenshot of about a megapixel at Anthropic's
/// published rate, since the view cannot read its dimensions without
/// decoding it. A document counts as text of its size, a quarter token a
/// byte, which overstates most PDFs, so the view errs toward eliding.
fn media_tokens(items: List(Media)) -> Int {
  list.fold(items, 0, fn(total, item) {
    case media.is_image(item) {
      True -> total + image_tokens
      // Three bytes for every four base64 characters.
      False -> total + string.byte_size(media.base64(item)) * 3 / 4 / 4
    }
  })
}

const image_tokens = 1600

fn message_tokens(message: Message) -> Int {
  case message {
    UserMessage(text) -> tokens_of(text)
    ToolResultMessage(_, content, media) ->
      tokens_of(content) + media_tokens(media)
    AssistantMessage(turn) -> turn_tokens(turn)
    ElidedResultMessage(_, retained) -> retained.tokens
    CondensedMessage(_, summary, _) -> tokens_of(summary)
    StatusLine(text) -> tokens_of(text)
  }
}

/// The view edits of `transcript` whose action succeeded, by exchange
/// number and call id. The first `initial` messages are the run's input:
/// their exchanges and carried-over condensations (imported history) are
/// numbered but have no actions in this run. Each later exchange is the
/// batch of `history` of the same position.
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
  let imported =
    list.count(list.take(transcript, initial), fn(message) {
      case message {
        AssistantMessage(turn) -> turn.calls != []
        CondensedMessage(..) -> True
        UserMessage(_)
        | ToolResultMessage(..)
        | ElidedResultMessage(..)
        | StatusLine(_) -> False
      }
    })
  let batches = list.chunk(history, fn(action) { action.id.turn })
  exchanges(list.drop(transcript, initial))
  |> list.zip(batches)
  |> list.index_fold(set.new(), fn(applied, pair, position) {
    let #(_, batch) = pair
    let number = imported + position + 1
    list.fold(batch, applied, fn(applied, action) {
      case public.is_view_tool(action.call.name), action.state {
        True, run.Succeeded(..) ->
          set.insert(applied, #(number, action.call.id))
        _, _ -> applied
      }
    })
  })
}
