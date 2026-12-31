//// The pure view core: a transcript and the view edits that succeeded in, the
//// messages the model receives out.

import fabric/internal/view.{Built}
import fabric/media
import fabric/model.{
  type Message, AssistantMessage, AssistantTurn, CondensedMessage,
  ElidedResultMessage, Retained, ToolResultMessage, UserMessage,
}
import fabric/run.{ActionId, ActionRecord}
import fabric/view as public
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import gleam/string
import gleam/time/duration
import gleeunit/should

// --- fixtures ------------------------------------------------------------------

const big = 1_000_000

fn call(id: String, name: String, arguments: String) -> model.ToolCall {
  model.tool_call(id:, name:, arguments_json: arguments)
}

/// One exchange: an assistant turn with `calls` and a result per call.
fn exchange(calls: List(#(model.ToolCall, String))) -> List(Message) {
  [
    AssistantMessage(AssistantTurn("", list.map(calls, fn(c) { c.0 }), None)),
    ..list.map(calls, fn(c) { ToolResultMessage({ c.0 }.id, c.1, []) })
  ]
}

fn read(id: String, content: String) -> List(Message) {
  exchange([#(call(id, "read", "{}"), content)])
}

fn edit(id: String, name: String, arguments: String) -> List(Message) {
  exchange([#(call(id, name, arguments), "")])
}

fn view(
  messages: List(Message),
  applied: List(#(Int, String)),
) -> List(Message) {
  let assert Ok(Built(messages:, ..)) =
    view.build(
      messages,
      set.from_list(applied),
      editable: 0,
      by_fabric: [],
      reserved: 0,
      window: big,
    )
  messages
}

/// The content of the result with `call_id`, the last one if several.
fn result_of(messages: List(Message), call_id: String) -> String {
  let assert Ok(content) =
    list.reverse(messages)
    |> list.find_map(fn(message) {
      case message {
        ToolResultMessage(id, content, []) if id == call_id -> Ok(content)
        _ -> Error(Nil)
      }
    })
  content
}

/// The text after a result's label line.
fn body(content: String) -> String {
  let assert Ok(#(_, rest)) = string.split_once(content, "\n")
  rest
}

/// Every call of every assistant turn is followed by its result, before the
/// next non-result message.
fn paired(messages: List(Message)) -> Bool {
  case messages {
    [] -> True
    [AssistantMessage(turn), ..rest] -> {
      let #(results, after) =
        list.split_while(rest, fn(message) {
          case message {
            ToolResultMessage(..) -> True
            _ -> False
          }
        })
      let ids =
        list.map(results, fn(message) {
          let assert ToolResultMessage(id, _, _) = message
          id
        })
      ids == list.map(turn.calls, fn(call) { call.id }) && paired(after)
    }
    [ToolResultMessage(..), ..] -> False
    [_, ..rest] -> paired(rest)
  }
}

fn transcript(parts: List(List(Message))) -> List(Message) {
  [UserMessage("task"), ..list.flatten(parts)]
}

// --- labels --------------------------------------------------------------------

pub fn every_result_carries_its_handle_and_size_test() {
  let messages =
    transcript([
      read("a", "hello world"),
      exchange([
        #(call("b", "read", "{}"), "one"),
        #(call("c", "read", "{}"), "two"),
      ]),
    ])
  let shown = view(messages, [])
  result_of(shown, "a")
  |> should.equal("[x1 ≈5 tokens · x1.1 ≈3 tokens]\nhello world")
  result_of(shown, "b")
  |> should.equal("[x2 ≈6 tokens · x2.1 ≈1 tokens]\none")
  result_of(shown, "c") |> should.equal("[x2.2 ≈1 tokens]\ntwo")
  list.length(shown) |> should.equal(list.length(messages))
}

pub fn sizes_are_shown_in_thousands_test() {
  public.tokens(950) |> should.equal("950")
  public.tokens(1250) |> should.equal("1.2k")
  public.tokens(48_200) |> should.equal("48k")
}

/// A later turn appends to the view and leaves every earlier message as it
/// was, so the provider's cached prefix survives.
pub fn a_new_exchange_leaves_the_earlier_view_unchanged_test() {
  let before = transcript([read("a", "alpha"), read("b", "beta")])
  let after = list.append(before, read("c", "gamma"))
  let earlier = view(before, [])
  view(after, []) |> list.take(list.length(earlier)) |> should.equal(earlier)
}

// --- edits ---------------------------------------------------------------------

pub fn an_elided_result_keeps_its_call_and_names_its_recall_test() {
  let messages =
    transcript([
      read("a", "long content"),
      edit("e", public.elide_tool, "{\"handles\":[\"x1.1\"]}"),
    ])
  let shown = view(messages, [#(2, "e")])
  result_of(shown, "a")
  |> should.equal(
    "[x1 ≈5 tokens · x1.1 ≈3 tokens] elided; view_recall {\"handle\": \"x1.1\"} brings it back",
  )
  result_of(shown, "e") |> body |> should.equal("elided x1.1")
  paired(shown) |> should.be_true
  list.length(shown) |> should.equal(list.length(messages))
}

pub fn eliding_an_exchange_empties_each_of_its_results_test() {
  let messages =
    transcript([
      exchange([
        #(call("a", "read", "{}"), "one"),
        #(call("b", "read", "{}"), "two"),
      ]),
      edit("e", public.elide_tool, "{\"handles\":[\"x1\"]}"),
    ])
  let shown = view(messages, [#(2, "e")])
  string.contains(result_of(shown, "a"), "elided;") |> should.be_true
  string.contains(result_of(shown, "b"), "elided;") |> should.be_true
  paired(shown) |> should.be_true
}

/// A view call whose action did not succeed (denied, say) is no edit: its
/// recorded result is shown.
pub fn a_view_call_that_did_not_succeed_changes_nothing_test() {
  let denied = "{\"error\":\"denied\"}"
  let messages =
    transcript([
      read("a", "content"),
      exchange([
        #(call("e", public.elide_tool, "{\"handles\":[\"x1.1\"]}"), denied),
      ]),
    ])
  let shown = view(messages, [])
  result_of(shown, "a") |> body |> should.equal("content")
  result_of(shown, "e") |> body |> should.equal(denied)
}

pub fn a_condensation_replaces_whole_exchanges_with_a_summary_test() {
  let messages =
    transcript([
      read("a", "alpha"),
      read("b", "beta"),
      read("c", "gamma"),
      edit(
        "e",
        public.condense_tool,
        "{\"from\":\"x1\",\"to\":\"x2\",\"summary\":\"read alpha and beta\"}",
      ),
    ])
  let shown = view(messages, [#(4, "e")])
  // The condensed exchanges leave the view, and the summary is the condense
  // call's result: no message stands in for them.
  let assert [
    UserMessage("task"),
    AssistantMessage(_),
    ToolResultMessage("c", _, []),
    AssistantMessage(_),
    ToolResultMessage("e", done, []),
  ] = shown
  body(done) |> should.equal("[x1–x2 condensed] read alpha and beta")
  paired(shown) |> should.be_true
}

pub fn a_wider_condensation_replaces_the_one_inside_it_test() {
  let messages =
    transcript([
      read("a", "alpha"),
      read("b", "beta"),
      edit(
        "e",
        public.condense_tool,
        "{\"from\":\"x1\",\"to\":\"x2\",\"summary\":\"first\"}",
      ),
      edit(
        "f",
        public.condense_tool,
        "{\"from\":\"x1\",\"to\":\"x3\",\"summary\":\"second\"}",
      ),
    ])
  let shown = view(messages, [#(3, "e"), #(4, "f")])
  let assert [
    UserMessage("task"),
    AssistantMessage(_),
    ToolResultMessage("f", done, []),
  ] = shown
  body(done) |> should.equal("[x1–x3 condensed] second")
}

/// Recall returns the exact recorded content as its own result, at the end of
/// the view, and changes nothing before it.
pub fn recall_returns_the_exact_content_and_changes_nothing_earlier_test() {
  let original = "line one\nline \"two\" ✓"
  let before =
    transcript([
      read("a", original),
      edit("e", public.elide_tool, "{\"handles\":[\"x1\"]}"),
    ])
  let after =
    list.append(before, edit("r", public.recall_tool, "{\"handle\":\"x1.1\"}"))
  let earlier = view(before, [#(2, "e")])
  let shown = view(after, [#(2, "e"), #(3, "r")])
  shown |> list.take(list.length(earlier)) |> should.equal(earlier)
  result_of(shown, "r") |> body |> should.equal(original)
  string.contains(result_of(shown, "a"), "elided;") |> should.be_true
}

pub fn recall_reaches_into_a_condensation_test() {
  let messages =
    transcript([
      read("a", "alpha"),
      edit(
        "e",
        public.condense_tool,
        "{\"from\":\"x1\",\"to\":\"x1\",\"summary\":\"s\"}",
      ),
      edit("r", public.recall_tool, "{\"handle\":\"x1.1\"}"),
    ])
  view(messages, [#(2, "e"), #(3, "r")])
  |> result_of("r")
  |> body
  |> should.equal("alpha")
}

pub fn a_note_is_a_result_holding_the_text_test() {
  let messages =
    transcript([edit("n", public.note_tool, "{\"text\":\"remember x\"}")])
  view(messages, [#(1, "n")])
  |> result_of("n")
  |> should.equal("[x1 ≈12 tokens · x1.1 ≈3 tokens]\nremember x")
}

// --- refusals ------------------------------------------------------------------

fn refusal(arguments: String, name: String) -> String {
  let messages =
    transcript([
      read("a", "alpha"),
      [UserMessage("an imported user turn")],
      read("b", "beta"),
      // An exchange whose second call has no result: unfinished.
      [
        AssistantMessage(AssistantTurn(
          "",
          [call("u1", "read", "{}"), call("u2", "read", "{}")],
          None,
        )),
        ToolResultMessage("u1", "partial", []),
      ],
      edit("e", name, arguments),
    ])
  view(messages, [#(4, "e")]) |> result_of("e") |> body
}

pub fn edits_naming_unknown_targets_are_refused_test() {
  refusal("{\"handles\":[\"x9\"]}", public.elide_tool)
  |> should.equal("refused: x9 is unknown")
  refusal("{\"handles\":[\"x1.5\"]}", public.elide_tool)
  |> should.equal("refused: x1.5 is unknown")
  refusal("{\"handles\":[\"task\"]}", public.elide_tool)
  |> should.equal("refused: task is not a handle like x3 or x3.1")
  refusal("{\"handles\":[]}", public.elide_tool)
  |> should.equal("refused: name at least one handle, like x3 or x3.1")
  refusal("{\"handle\":\"x2\"}", public.recall_tool)
  |> should.equal("refused: recall names one result, like x2.1")
}

pub fn edits_naming_unfinished_exchanges_are_refused_test() {
  refusal("{\"handles\":[\"x4\"]}", public.elide_tool)
  |> should.equal("refused: x4 is this edit's own exchange, still unfinished")
  refusal("{\"handles\":[\"x3\"]}", public.elide_tool)
  |> should.equal(
    "refused: x3 is unfinished: not all of its calls have results",
  )
}

pub fn a_condensation_over_a_user_message_is_refused_test() {
  refusal(
    "{\"from\":\"x1\",\"to\":\"x2\",\"summary\":\"s\"}",
    public.condense_tool,
  )
  |> should.equal(
    "refused: a user message before x2 is protected and cannot be condensed",
  )
  refusal(
    "{\"from\":\"x2\",\"to\":\"x1\",\"summary\":\"s\"}",
    public.condense_tool,
  )
  |> should.equal("refused: x2 comes after x1")
  refusal(
    "{\"from\":\"x1.1\",\"to\":\"x1\",\"summary\":\"s\"}",
    public.condense_tool,
  )
  |> should.equal("refused: x1.1 is not an exchange handle like x3")
}

pub fn a_refused_edit_changes_nothing_test() {
  let messages =
    transcript([
      read("a", "alpha"),
      edit("e", public.elide_tool, "{\"handles\":[\"x1.1\",\"x7\"]}"),
    ])
  let shown = view(messages, [#(2, "e")])
  result_of(shown, "a") |> body |> should.equal("alpha")
  result_of(shown, "e") |> body |> should.equal("refused: x7 is unknown")
}

pub fn edits_inside_or_across_a_condensation_are_refused_test() {
  let messages =
    transcript([
      read("a", "alpha"),
      read("b", "beta"),
      read("c", "gamma"),
      edit(
        "e",
        public.condense_tool,
        "{\"from\":\"x1\",\"to\":\"x2\",\"summary\":\"s\"}",
      ),
      edit("f", public.elide_tool, "{\"handles\":[\"x2.1\"]}"),
      edit(
        "g",
        public.condense_tool,
        "{\"from\":\"x2\",\"to\":\"x3\",\"summary\":\"t\"}",
      ),
    ])
  let shown = view(messages, [#(4, "e"), #(5, "f"), #(6, "g")])
  result_of(shown, "f")
  |> body
  |> should.equal("refused: x2 is already condensed into x1–x2")
  result_of(shown, "g")
  |> body
  |> should.equal("refused: x2–x3 cuts through the condensed x1–x2")
}

// --- overflow ------------------------------------------------------------------

pub fn the_newest_results_are_elided_when_the_view_overflows_test() {
  let large = string.repeat("x", 400)
  let messages =
    transcript([read("a", "small"), read("b", large), read("c", large)])
  let assert Ok(Built(messages: shown, tokens:, elided:, ..)) =
    view.build(
      messages,
      set.new(),
      editable: 0,
      by_fabric: [],
      reserved: 10,
      window: 200,
    )
  elided |> should.equal(["x3.1"])
  { tokens <= 200 } |> should.be_true
  string.contains(
    result_of(shown, "c"),
    "elided by Fabric: the view would exceed the window of 200 tokens",
  )
  |> should.be_true
  result_of(shown, "b") |> body |> should.equal(large)
  result_of(shown, "a") |> body |> should.equal("small")
  paired(shown) |> should.be_true
  // The record is unchanged: with room, the content is back.
  view(messages, []) |> result_of("c") |> body |> should.equal(large)
}

/// Screenshots fill the window though their text is short: the newest are
/// elided, and their media leave the view with them (ADR 0048).
pub fn results_with_media_are_elided_when_the_view_overflows_test() {
  let screenshot = fn(id) {
    [
      AssistantMessage(AssistantTurn("", [call(id, "click", "{}")], None)),
      ToolResultMessage(id, "{}", [media.png(<<1, 2, 3>>)]),
    ]
  }
  let messages = transcript([screenshot("a"), screenshot("b"), screenshot("c")])
  let assert Ok(Built(messages: shown, tokens:, elided:, ..)) =
    view.build(
      messages,
      set.new(),
      editable: 0,
      by_fabric: [],
      reserved: 0,
      window: 3500,
    )
  elided |> should.equal(["x3.1"])
  { tokens <= 3500 } |> should.be_true
  let media_of = fn(id) {
    list.flat_map(shown, fn(message) {
      case message {
        ToolResultMessage(call_id, _, items) if call_id == id -> items
        _ -> []
      }
    })
  }
  media_of("c") |> should.equal([])
  media_of("b") |> should.equal([media.png(<<1, 2, 3>>)])
  paired(shown) |> should.be_true
}

/// A result Fabric elided stays elided in every later view, even once the
/// window has room, until the model recalls it; a recall returns it once,
/// as the recall's result, and the stub stays.
pub fn fabric_elisions_persist_until_recalled_test() {
  let large = string.repeat("x", 400)
  let messages = transcript([read("a", "small"), read("b", large)])
  let assert Ok(Built(elided: ["x2.1"], ..)) =
    view.build(
      messages,
      set.new(),
      editable: 0,
      by_fabric: [],
      reserved: 0,
      window: 80,
    )
  let later =
    list.append(messages, edit("n", public.note_tool, "{\"text\":\"room\"}"))
  let assert Ok(Built(messages: shown, elided: [], ..)) =
    view.build(
      later,
      set.from_list([#(3, "n")]),
      editable: 0,
      by_fabric: ["x2.1"],
      reserved: 0,
      window: big,
    )
  string.contains(result_of(shown, "b"), "elided by Fabric") |> should.be_true
  let recalled =
    list.append(later, edit("r", public.recall_tool, "{\"handle\":\"x2.1\"}"))
  let assert Ok(Built(messages: shown, elided: [], ..)) =
    view.build(
      recalled,
      set.from_list([#(3, "n"), #(4, "r")]),
      editable: 0,
      by_fabric: ["x2.1"],
      reserved: 0,
      window: big,
    )
  result_of(shown, "r") |> body |> should.equal(large)
  string.contains(result_of(shown, "b"), "elided by Fabric") |> should.be_true
  list.count(shown, fn(message) {
    case message {
      ToolResultMessage(_, content, []) -> string.contains(content, large)
      _ -> False
    }
  })
  |> should.equal(1)
}

/// A result whose stub would be no smaller than it is never elided for the
/// window.
pub fn a_result_smaller_than_its_stub_is_not_elided_test() {
  let large = string.repeat("x", 400)
  let messages = transcript([read("a", large), read("b", "tiny")])
  let assert Ok(Built(messages: shown, elided: ["x1.1"], ..)) =
    view.build(
      messages,
      set.new(),
      editable: 0,
      by_fabric: [],
      reserved: 0,
      window: 80,
    )
  result_of(shown, "b") |> body |> should.equal("tiny")
}

pub fn a_view_that_cannot_fit_is_refused_test() {
  let messages = transcript([read("a", "small")])
  let assert Error(tokens) =
    view.build(
      messages,
      set.new(),
      editable: 0,
      by_fabric: [],
      reserved: 500,
      window: 200,
    )
  { tokens > 200 } |> should.be_true
}

// --- applied edits -------------------------------------------------------------

fn action(turn: Int, id: String, name: String, state: run.ActionState) {
  ActionRecord(
    ActionId(turn, id),
    call(id, name, "{}"),
    state,
    [],
    None,
    0,
    None,
    None,
  )
}

pub fn applied_edits_are_those_whose_action_succeeded_test() {
  let messages =
    list.flatten([
      // Imported history: one exchange, before the prompt.
      read("i", "imported"),
      [UserMessage("task")],
      edit("e", public.elide_tool, "{}"),
      edit("d", public.note_tool, "{}"),
      read("r", "plain"),
    ])
  let history = [
    action(1, "e", public.elide_tool, run.Succeeded("\"\"", [])),
    action(2, "d", public.note_tool, run.Denied("no")),
    action(3, "r", "read", run.Succeeded("\"plain\"", [])),
  ]
  view.applied(messages, 3, history)
  |> should.equal(set.from_list([#(2, "e")]))
}

// --- history carried over from an earlier run's view ---------------------------

const earlier = "run-earlier"

fn retained(exchange: Int, result: Int, tokens: Int) -> model.Retained {
  Retained(
    run: run.id_from_parts("run", [earlier]),
    exchange:,
    result:,
    tokens:,
  )
}

/// History carried over from an earlier run: a stub, a condensation of two
/// results as its condense call's result, an earlier answer, then this
/// run's prompt.
fn carried() -> List(Message) {
  [
    UserMessage("first"),
    AssistantMessage(AssistantTurn("", [call("a", "read", "{}")], None)),
    ElidedResultMessage("a", retained(1, 1, 40)),
    AssistantMessage(AssistantTurn(
      "",
      [
        call(
          "c",
          public.condense_tool,
          "{\"from\":\"x2\",\"to\":\"x3\",\"summary\":\"read b and c\"}",
        ),
      ],
      None,
    )),
    CondensedMessage("c", "read b and c", [
      retained(2, 1, 7),
      retained(3, 1, 9),
    ]),
    AssistantMessage(AssistantTurn("answer one", [], None)),
    UserMessage("second"),
  ]
}

const carried_summary = "[x2 condensed, x2.1–x2.2 recallable] read b and c"

/// The stub is x1. The condensed results are x2, an exchange of their own
/// just before x3, whose condense call's result names them.
pub fn carried_stubs_and_condensations_take_handles_test() {
  let messages = carried()
  let assert Ok(Built(messages: shown, ..)) =
    view.build(
      messages,
      set.new(),
      editable: 6,
      by_fabric: [],
      reserved: 0,
      window: big,
    )
  result_of(shown, "a")
  |> should.equal(
    "[x1 ≈42 tokens · x1.1 ≈40 tokens] elided; view_recall {\"handle\": \"x1.1\"} brings it back",
  )
  result_of(shown, "c") |> body |> should.equal(carried_summary)
  string.starts_with(result_of(shown, "c"), "[x3 ") |> should.be_true
  list.any(shown, fn(message) {
    case message {
      UserMessage(text) -> string.contains(text, "condensed")
      _ -> False
    }
  })
  |> should.be_false
  paired(shown) |> should.be_true
}

pub fn a_recall_of_carried_content_shows_what_its_action_read_test() {
  let prompt = 7
  let messages =
    list.flatten([
      carried(),
      exchange([
        #(call("r", public.recall_tool, "{\"handle\":\"x2.2\"}"), "the bytes"),
      ]),
    ])
  let history = [action(1, "r", public.recall_tool, run.Succeeded("\"\"", []))]
  let applied = view.applied(messages, prompt, history)
  applied |> should.equal(set.from_list([#(4, "r")]))
  view.build(
    messages,
    applied,
    editable: 6,
    by_fabric: [],
    reserved: 0,
    window: big,
  )
  |> fn(built) {
    let assert Ok(Built(messages: shown, ..)) = built
    result_of(shown, "r") |> body
  }
  |> should.equal("the bytes")
  // The recall's action reads the earlier run's record: the target is the
  // condensed result, which that record keeps.
  view.retained_target(
    list.take(messages, 8),
    prompt,
    [],
    call("r", public.recall_tool, "{\"handle\":\"x2.2\"}"),
  )
  |> should.equal(Some(retained(3, 1, 9)))
  view.retained_target(
    list.take(messages, 8),
    prompt,
    [],
    call("r", public.recall_tool, "{\"handle\":\"x9.1\"}"),
  )
  |> should.equal(None)
}

/// A condensation that would remove the exchange holding another's summary
/// but not the range it summarizes is refused.
pub fn a_condensation_keeps_the_summaries_it_leaves_test() {
  let messages =
    list.flatten([
      carried(),
      edit(
        "y",
        public.condense_tool,
        "{\"from\":\"x3\",\"to\":\"x3\",\"summary\":\"s\"}",
      ),
    ])
  let assert Ok(Built(messages: shown, ..)) =
    view.build(
      messages,
      set.from_list([#(4, "y")]),
      editable: 6,
      by_fabric: [],
      reserved: 0,
      window: big,
    )
  result_of(shown, "y")
  |> body
  |> should.equal(
    "refused: x3 holds the summary of the condensed x2, which x3 leaves out",
  )
}

/// A result holding a summary is the only place its condensed results are
/// named, so eliding it is refused: a carried condensation and a condense
/// call's own result both stay, and the next run keeps both condensations.
pub fn a_summary_cannot_be_elided_test() {
  let messages =
    list.flatten([
      carried(),
      read("d", "delta"),
      read("e", "epsilon"),
      edit(
        "y",
        public.condense_tool,
        "{\"from\":\"x4\",\"to\":\"x4\",\"summary\":\"s\"}",
      ),
      edit("f", public.elide_tool, "{\"handles\":[\"x3.1\"]}"),
      edit("g", public.elide_tool, "{\"handles\":[\"x6\"]}"),
      [AssistantMessage(AssistantTurn("answer two", [], None))],
    ])
  let history = [
    action(1, "d", "read", run.Succeeded("\"delta\"", [])),
    action(2, "e", "read", run.Succeeded("\"epsilon\"", [])),
    action(3, "y", public.condense_tool, run.Succeeded("\"\"", [])),
    action(4, "f", public.elide_tool, run.Succeeded("\"\"", [])),
    action(5, "g", public.elide_tool, run.Succeeded("\"\"", [])),
  ]
  let applied = view.applied(messages, 7, history)
  let assert Ok(Built(messages: shown, ..)) =
    view.build(
      messages,
      applied,
      editable: 6,
      by_fabric: [],
      reserved: 0,
      window: big,
    )
  result_of(shown, "f")
  |> body
  |> should.equal(
    "refused: x3.1 holds the summary of a condensation and cannot be elided; condense a range around it instead",
  )
  result_of(shown, "g")
  |> body
  |> should.equal(
    "refused: x6.1 holds the summary of a condensation and cannot be elided; condense a range around it instead",
  )
  result_of(shown, "c") |> body |> should.equal(carried_summary)
  result_of(shown, "y") |> body |> should.equal("[x4 condensed] s")
  let this = run.id_from_parts("run", ["this"])
  let summaries =
    view.final(messages, 7, history, run.id_to_string(this))
    |> list.filter_map(fn(message) {
      case message {
        CondensedMessage(call_id, summary, _) -> Ok(#(call_id, summary))
        ElidedResultMessage(call_id, _) -> Ok(#(call_id, "elided"))
        _ -> Error(Nil)
      }
    })
  summaries
  |> should.equal([#("a", "elided"), #("c", "read b and c"), #("y", "s")])
}

pub fn a_condensation_may_span_imported_prompts_and_answers_test() {
  // x1 and x3 are imported, with an earlier answer and prompt between them;
  // x4 is this run's.
  let messages =
    list.flatten([
      [UserMessage("first")],
      read("a", "alpha"),
      [
        AssistantMessage(AssistantTurn("answer one", [], None)),
        UserMessage("second"),
      ],
      read("b", "beta"),
      [UserMessage("third")],
      edit(
        "c",
        public.condense_tool,
        "{\"from\":\"x1\",\"to\":\"x2\",\"summary\":\"s\"}",
      ),
    ])
  let assert Ok(Built(messages: shown, ..)) =
    view.build(
      messages,
      set.from_list([#(3, "c")]),
      editable: 7,
      by_fabric: [],
      reserved: 0,
      window: big,
    )
  // The condensed range, the earlier answer and prompt inside it included,
  // leaves the view; the condense call's result holds the summary.
  let assert [
    UserMessage("first"),
    UserMessage("third"),
    AssistantMessage(_),
    ToolResultMessage("c", done, []),
  ] = shown
  body(done) |> should.equal("[x1–x2 condensed] s")
  // The run's own prompt stays protected.
  let protected =
    list.flatten([
      [UserMessage("first")],
      read("a", "alpha"),
      [UserMessage("second")],
      read("b", "beta"),
      edit(
        "c",
        public.condense_tool,
        "{\"from\":\"x1\",\"to\":\"x2\",\"summary\":\"s\"}",
      ),
    ])
  let assert Ok(Built(messages: shown, ..)) =
    view.build(
      protected,
      set.from_list([#(3, "c")]),
      editable: 3,
      by_fabric: [],
      reserved: 0,
      window: big,
    )
  result_of(shown, "c")
  |> body
  |> should.equal(
    "refused: a user message before x2 is protected and cannot be condensed",
  )
}

pub fn the_final_view_names_where_its_content_is_kept_test() {
  let condense = "{\"from\":\"x1\",\"to\":\"x3\",\"summary\":\"all\"}"
  let messages =
    list.flatten([
      carried(),
      read("d", "delta"),
      read("e", "epsilon"),
      edit("x", public.elide_tool, "{\"handles\":[\"x4\"]}"),
      edit("y", public.condense_tool, condense),
      [AssistantMessage(AssistantTurn("answer two", [], None))],
    ])
  let history = [
    action(1, "d", "read", run.Succeeded("\"delta\"", [])),
    action(2, "e", "read", run.Succeeded("\"epsilon\"", [])),
    action(3, "x", public.elide_tool, run.Succeeded("\"\"", [])),
    action(4, "y", public.condense_tool, run.Succeeded("\"\"", [])),
  ]
  let this = run.id_from_parts("run", ["this"])
  let mine = fn(exchange, result, tokens) {
    Retained(run: this, exchange:, result:, tokens:)
  }
  view.final(messages, 7, history, run.id_to_string(this))
  |> should.equal([
    UserMessage("first"),
    // The carried stub (x1), condensation (x2) and the exchange holding its
    // summary (x3), condensed again, are gone: the new condensation keeps
    // naming the earlier run for what that run's record keeps.
    AssistantMessage(AssistantTurn("answer one", [], None)),
    UserMessage("second"),
    AssistantMessage(AssistantTurn("", [call("d", "read", "{}")], None)),
    // This run's own elided result names this run.
    ElidedResultMessage("d", mine(4, 1, 2)),
    AssistantMessage(AssistantTurn("", [call("e", "read", "{}")], None)),
    ToolResultMessage("e", "epsilon", []),
    AssistantMessage(AssistantTurn(
      "",
      [call("x", public.elide_tool, "{\"handles\":[\"x4\"]}")],
      None,
    )),
    ToolResultMessage("x", "elided x4", []),
    AssistantMessage(AssistantTurn(
      "",
      [call("y", public.condense_tool, condense)],
      None,
    )),
    CondensedMessage("y", "all", [
      retained(1, 1, 40),
      retained(2, 1, 7),
      retained(3, 1, 9),
      mine(3, 1, view.tokens_of(carried_summary)),
    ]),
    AssistantMessage(AssistantTurn("answer two", [], None)),
  ])
  // This run's record gives the content of its own results, and none for
  // a result it keeps only as a reference.
  view.retained_content(messages, 7, history, 4, 1) |> should.equal(Ok("delta"))
  view.retained_content(messages, 7, history, 3, 1)
  |> should.equal(Ok(carried_summary))
  view.retained_content(messages, 7, history, 1, 1) |> should.equal(Error(Nil))
  view.retained_content(messages, 7, history, 9, 1) |> should.equal(Error(Nil))
}

// --- the default status line ---------------------------------------------------

pub fn the_default_status_line_states_facts_test() {
  let reply = fn(turn, usage, ms) {
    run.ReplyRecord(
      turn:,
      usage:,
      duration: duration.milliseconds(ms),
      failed: False,
    )
  }
  public.default_status_line(public.Meter(
    turn: 3,
    view_tokens: 2150,
    window: 8000,
    usage: run.TokenUsage(12_400, 900, 0, None, None, None),
    replies: run.EveryReply([
      reply(1, Some(model.Usage(9300, 600, None, None, None)), 7400),
      reply(2, Some(model.Usage(3100, 300, None, None, None)), 2400),
    ]),
  ))
  |> should.equal(
    "[status] turn 3 · view ≈2.1k of 8.0k tokens · total in 12k out 900 · last reply in 3.1k out 300, 2.4 s · model time 9.8 s",
  )
}

/// Usage a provider did not report is unknown, never zero.
pub fn unreported_usage_shows_as_unknown_test() {
  let line =
    public.default_status_line(public.Meter(
      turn: 3,
      view_tokens: 100,
      window: 8000,
      usage: run.TokenUsage(500, 40, 1, None, None, None),
      replies: run.EveryReply([
        run.ReplyRecord(
          1,
          Some(model.Usage(500, 40, None, None, None)),
          duration.seconds(1),
          False,
        ),
        run.ReplyRecord(2, None, duration.milliseconds(300), False),
      ]),
    ))
  string.contains(line, "total in ≥500 out ≥40 (1 reply without usage)")
  |> should.be_true
  string.contains(line, "last reply usage unknown, 300 ms") |> should.be_true
  public.default_status_line(public.Meter(
    turn: 1,
    view_tokens: 100,
    window: 8000,
    usage: run.TokenUsage(0, 0, 0, None, None, None),
    replies: run.EveryReply([]),
  ))
  |> should.equal("[status] turn 1 · view ≈100 of 8.0k tokens · no replies yet")
}

/// A failed call that spent tokens is not shown as a reply.
pub fn a_failed_call_shows_as_failed_test() -> Nil {
  public.default_status_line(public.Meter(
    turn: 2,
    view_tokens: 100,
    window: 8000,
    usage: run.TokenUsage(4000, 3, 0, None, None, None),
    replies: run.EveryReply([
      run.ReplyRecord(
        1,
        Some(model.Usage(4000, 3, None, None, None)),
        duration.milliseconds(300),
        True,
      ),
    ]),
  ))
  |> should.equal(
    "[status] turn 2 · view ≈100 of 8.0k tokens · total in 4.0k out 3 · last call failed, in 4.0k out 3, 300 ms · model time 300 ms",
  )
}

/// The share of the input a provider read from its cache shows beside the
/// input it is part of, rounded down to a whole percent; without a cache
/// report, nothing shows. The totals are the sums of the replies.
pub fn the_status_line_shows_the_cached_share_of_the_input_test() {
  public.default_status_line(public.Meter(
    turn: 3,
    view_tokens: 2150,
    window: 8000,
    usage: run.TokenUsage(12_400, 900, 0, None, Some(3000), Some(3100)),
    replies: run.EveryReply([
      run.ReplyRecord(
        1,
        Some(model.Usage(9300, 600, None, None, Some(3100))),
        duration.milliseconds(7400),
        False,
      ),
      run.ReplyRecord(
        2,
        Some(model.Usage(3100, 300, None, Some(3000), None)),
        duration.milliseconds(2400),
        False,
      ),
    ]),
  ))
  |> should.equal(
    "[status] turn 3 · view ≈2.1k of 8.0k tokens · total in 12k (24% cached) out 900 · last reply in 3.1k (96% cached) out 300, 2.4 s · model time 9.8 s",
  )
}

/// A cached share that rounds down to 0% is left out, like a cache report
/// of none.
pub fn a_cached_share_below_one_percent_is_left_out_test() {
  public.default_status_line(public.Meter(
    turn: 3,
    view_tokens: 2150,
    window: 8000,
    usage: run.TokenUsage(12_400, 900, 0, None, Some(100), None),
    replies: run.EveryReply([
      run.ReplyRecord(
        1,
        Some(model.Usage(9300, 600, None, Some(100), None)),
        duration.milliseconds(7400),
        False,
      ),
      run.ReplyRecord(
        2,
        Some(model.Usage(3100, 300, None, Some(0), None)),
        duration.milliseconds(2400),
        False,
      ),
    ]),
  ))
  |> should.equal(
    "[status] turn 3 · view ≈2.1k of 8.0k tokens · total in 12k out 900 · last reply in 3.1k out 300, 2.4 s · model time 9.8 s",
  )
}

// --- recorded status lines (ADR 0044) --------------------------------------------

fn lines(messages: List(Message)) -> List(String) {
  list.filter_map(messages, fn(message) {
    case message {
      model.StatusLine(text) -> Ok(text)
      _ -> Error(Nil)
    }
  })
}

/// A status line before its exchange, as the record keeps it.
fn with_line(line: String, exchange: List(Message)) -> List(Message) {
  [model.StatusLine(line), ..exchange]
}

pub fn eliding_an_exchange_keeps_its_status_line_test() {
  let messages =
    transcript([
      with_line("s1", read("a", "long content")),
      with_line("s2", edit("e", public.elide_tool, "{\"handles\":[\"x1\"]}")),
    ])
  let shown = view(messages, [#(2, "e")])
  lines(shown) |> should.equal(["s1", "s2"])
  // Each line stays right before its exchange's assistant message.
  let assert [
    UserMessage("task"),
    model.StatusLine("s1"),
    AssistantMessage(_),
    ..
  ] = shown
  string.contains(result_of(shown, "a"), "elided;") |> should.be_true
  paired(shown) |> should.be_true
}

pub fn condensing_an_exchange_drops_its_status_line_test() {
  let messages =
    transcript([
      with_line("s1", read("a", "alpha")),
      with_line("s2", read("b", "beta")),
      with_line(
        "s3",
        edit(
          "k",
          public.condense_tool,
          "{\"from\":\"x1\",\"to\":\"x2\",\"summary\":\"read both\"}",
        ),
      ),
    ])
  let shown = view(messages, [#(3, "k")])
  lines(shown) |> should.equal(["s3"])
  let assert [
    UserMessage("task"),
    model.StatusLine("s3"),
    AssistantMessage(_),
    ToolResultMessage("k", _, []),
  ] = shown
}

pub fn a_status_line_counts_toward_the_view_size_test() {
  let line = string.repeat("s", 400)
  let without = transcript([read("a", "alpha")])
  let with = transcript([with_line(line, read("a", "alpha"))])
  let size = fn(messages) {
    let assert Ok(Built(tokens:, ..)) =
      view.build(
        messages,
        set.new(),
        editable: 0,
        by_fabric: [],
        reserved: 0,
        window: big,
      )
    tokens
  }
  { size(with) - size(without) } |> should.equal(100)
}

// --- replay data in the size (ADR 0045) -------------------------------------------

fn signed(state: Int, data: Int) -> model.AssistantTurn {
  let replay = fn(bytes) {
    case bytes {
      0 -> None
      bytes -> Some(string.repeat("s", bytes))
    }
  }
  AssistantTurn(
    "hi",
    [
      model.with_provider_replay(
        call("a", "read", "{}"),
        id: None,
        state: replay(state),
      ),
    ],
    replay(data) |> option.map(model.ProviderData("google.parts", _)),
  )
}

pub fn replay_data_counts_at_its_own_rate_test() {
  let size = fn(turn) { view.estimate([AssistantMessage(turn)]) }
  // Without replay data a turn keeps its 0.9 estimate: a quarter token a
  // byte of its text, call names and arguments.
  size(signed(0, 0)) |> should.equal(3)
  // Replay data adds about 0.4 tokens a byte, a call's state and the
  // turn's provider data alike.
  { size(signed(1000, 0)) - size(signed(0, 0)) } |> should.equal(400)
  { size(signed(0, 1000)) - size(signed(0, 0)) } |> should.equal(400)
  { size(signed(1000, 1000)) - size(signed(0, 0)) } |> should.equal(800)
}

/// The fewest exchanges, each a 200-byte read by a turn with `replay`
/// bytes of call state, at which Fabric elides for a window of 600.
fn first_overflow(replay: Int) -> Int {
  overflow_from(replay, 1, [])
}

fn overflow_from(replay: Int, count: Int, parts: List(List(Message))) -> Int {
  let id = "r" <> string.inspect(count)
  let assert [first] = signed(replay, 0).calls
  let exchange = [
    AssistantMessage(AssistantTurn(
      "hi",
      [
        model.with_provider_replay(
          call(id, "read", "{}"),
          id: None,
          state: first.provider_state,
        ),
      ],
      None,
    )),
    ToolResultMessage(id, string.repeat("x", 200), []),
  ]
  let parts = list.append(parts, [exchange])
  case
    view.build(
      transcript(parts),
      set.new(),
      editable: 0,
      by_fabric: [],
      reserved: 0,
      window: 600,
    )
  {
    Ok(Built(elided: [], ..)) if count < 30 ->
      overflow_from(replay, count + 1, parts)
    _ -> count
  }
}

pub fn replay_data_makes_overflow_elision_start_sooner_test() {
  let plain = first_overflow(0)
  let signed = first_overflow(300)
  { signed < plain } |> should.be_true
}
