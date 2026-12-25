//// A read's key (`tool.read_key`, `tool.read_key_of`): the text by which
//// Fabric compares two calls of a read. Two spellings of one question have
//// one key, two questions have two, arguments the tool does not decode have
//// none, and the key agrees with what a run recalls.

import fabric
import fabric/agent
import fabric/model
import fabric/policy
import fabric/run
import fabric/support
import fabric/support/probe.{type Probe}
import fabric/support/scripted
import fabric/tool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should
import json/blueprint/codec
import json/blueprint/value.{type Value}

// --- the application -----------------------------------------------------------

pub type Line {
  Line(sku: String, quantity: Int)
}

/// A question with every shape a key must hold still: a float, an array of
/// objects, a field that may be absent or null, and a free-form object.
pub type Search {
  Search(
    account: String,
    amount: Float,
    lines: List(Line),
    note: Option(Option(String)),
    filter: Option(Value),
  )
}

fn search_definition() -> tool.Definition(Search, String) {
  tool.define(
    "search",
    "Searches an account's orders.",
    {
      use <- codec.record
      use account <- codec.field("account", codec.string(), get: fn(s: Search) {
        s.account
      })
      use amount <- codec.field("amount", codec.float(), get: fn(s: Search) {
        s.amount
      })
      use lines <- codec.field(
        "lines",
        codec.list({
          use <- codec.record
          use sku <- codec.field("sku", codec.string(), get: fn(l: Line) {
            l.sku
          })
          use quantity <- codec.field("quantity", codec.int(), get: fn(l: Line) {
            l.quantity
          })
          codec.build(fn(row) { Line(sku: sku(row), quantity: quantity(row)) })
        }),
        get: fn(s: Search) { s.lines },
      )
      use note <- codec.optional_field(
        "note",
        codec.nullable(codec.string()),
        get: fn(s: Search) { s.note },
      )
      use filter <- codec.optional_field(
        "filter",
        codec.value(),
        get: fn(s: Search) { s.filter },
      )
      codec.build(fn(row) {
        Search(
          account: account(row),
          amount: amount(row),
          lines: lines(row),
          note: note(row),
          filter: filter(row),
        )
      })
    },
    codec.string(),
  )
}

fn key(arguments: String) -> Result(String, Nil) {
  tool.read_key(search_definition(), arguments)
}

/// The question every spelling below asks.
const plain =
  "{\"account\":\"acme\",\"amount\":1.0,\"lines\":[{\"sku\":\"a\",\"quantity\":1},{\"sku\":\"b\",\"quantity\":2}]}"

/// `plain` with its keys in another order at both levels, spaced, and its
/// amount written as an integer.
const respelled =
  "{ \"lines\": [ {\"quantity\": 1, \"sku\": \"a\"},\n  {\"quantity\": 2, \"sku\": \"b\"} ],\n  \"amount\": 1, \"account\": \"acme\" }"

/// `plain` with its lines in the other order: another question.
const reordered =
  "{\"account\":\"acme\",\"amount\":1.0,\"lines\":[{\"sku\":\"b\",\"quantity\":2},{\"sku\":\"a\",\"quantity\":1}]}"

/// `plain` with a `null` note, which the codec tells from an absent one.
const null_note =
  "{\"account\":\"acme\",\"amount\":1.0,\"lines\":[{\"sku\":\"a\",\"quantity\":1},{\"sku\":\"b\",\"quantity\":2}],\"note\":null}"

/// `plain` with a free-form filter of 40 keys in the order `names` gives.
fn filtered(names: List(String)) -> String {
  string.drop_end(plain, 1) <> ",\"filter\":" <> object(names) <> "}"
}

fn names() -> List(String) {
  list.repeat(Nil, 40)
  |> list.index_map(fn(_, n) { "k" <> int.to_string(n + 1) })
}

fn object(names: List(String)) -> String {
  "{"
  <> string.join(list.map(names, fn(name) { "\"" <> name <> "\":1" }), ",")
  <> "}"
}

// --- one question, one key -----------------------------------------------------

/// The key is the arguments decoded and encoded again with every object's
/// keys sorted, at every level: here the record's fields and each line's.
/// The codec writes a float as its shortest decimal, so `1.0` is keyed `1`.
pub fn a_key_is_the_canonical_text_of_the_arguments_test() {
  key(plain)
  |> should.equal(Ok(
    "{\"account\":\"acme\",\"amount\":1,\"lines\":[{\"quantity\":1,\"sku\":\"a\"},{\"quantity\":2,\"sku\":\"b\"}]}",
  ))
}

/// Key order, spacing and `1` for `1.0` do not change the question, in the
/// record or in the objects nested in its array.
pub fn two_spellings_of_one_question_have_one_key_test() {
  key(respelled) |> should.equal(key(plain))
}

/// A free-form object of 40 keys decodes through a map whose order is its
/// hash order; the key does not depend on it.
pub fn a_free_form_object_is_keyed_whatever_its_order_test() {
  let assert Ok(ordered) = key(filtered(names()))
  key(filtered(list.reverse(names()))) |> should.equal(Ok(ordered))
  ordered
  |> string.contains(object(list.sort(names(), string.compare)))
  |> should.be_true
}

// --- two questions, two keys ---------------------------------------------------

/// An array's order is part of the question.
pub fn a_reordered_array_has_another_key_test() {
  let assert Ok(first) = key(plain)
  let assert Ok(second) = key(reordered)
  should.not_equal(first, second)
}

/// `null` and an absent field are two questions where the codec tells them
/// apart.
pub fn a_null_field_and_an_absent_one_have_two_keys_test() {
  let assert Ok(absent) = key(plain)
  let assert Ok(null) = key(null_note)
  should.not_equal(absent, null)
}

// --- no key ----------------------------------------------------------------------

/// Arguments the input codec does not decode have no key: text that is not
/// JSON, a missing field, a field of the wrong type.
pub fn undecodable_arguments_have_no_key_test() {
  key("not json") |> should.equal(Error(Nil))
  key("{\"account\":\"acme\"}") |> should.equal(Error(Nil))
  key(string.replace(plain, "\"acme\"", "7")) |> should.equal(Error(Nil))
}

// --- the typed form ----------------------------------------------------------------

/// A typed input has the key of the arguments that decode to it.
pub fn a_typed_input_has_the_key_of_its_arguments_test() {
  let lines = [Line("a", 1), Line("b", 2)]
  let search = fn(note) {
    Search(account: "acme", amount: 1.0, lines:, note:, filter: None)
  }
  tool.read_key_of(search_definition(), search(None))
  |> should.equal(key(respelled))
  tool.read_key_of(search_definition(), search(Some(None)))
  |> should.equal(key(null_note))
}

/// The key is itself arguments for the same question: keying it changes
/// nothing.
pub fn a_key_keys_to_itself_test() {
  list.each([plain, respelled, reordered, null_note, filtered(names())], fn(a) {
    let assert Ok(first) = key(a)
    key(first) |> should.equal(Ok(first))
  })
}

// --- the key and the run agree -------------------------------------------------

/// A source that changes on every read, so a recalled result shows.
fn search(probe: Probe) -> tool.Tool(Nil) {
  tool.read(search_definition(), fn(_, _call, search: Search) {
    probe.record(probe, "read")
    Ok(search.account <> "@" <> int.to_string(probe.count(probe, "read")))
  })
}

/// Whether a run that asks `first` in one turn and `second` in the next
/// recalls the second from the first.
fn recalls(first: String, second: String) -> Bool {
  let script = [first, second]
  let model =
    model.new(fn(request: model.Request) {
      case list.drop(script, request.turn - 1) {
        [arguments, ..] ->
          Ok(model.ToolRequest(
            model.AssistantTurn(
              "",
              [scripted.call(int.to_string(request.turn), "search", arguments)],
              None,
            ),
            None,
          ))
        [] -> Ok(model.FinalAnswer("done", None))
      }
    })
  let desk =
    agent.new("desk", model, [search(probe.new())], policy.always_allow())
    |> support.agent
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "search",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(_))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert [asked, again] = snapshot.actions
  let assert run.Succeeded(_, []) = asked.state
  let assert run.Succeeded(_, []) = again.state
  again.recalled_from == Some(asked.id)
}

/// Through real runs: two calls with equal keys are one read, which the
/// run answers from its record, and two with different keys are two reads,
/// which it runs apart.
pub fn equal_keys_are_what_a_run_recalls_test() {
  let spellings = [
    plain,
    respelled,
    reordered,
    null_note,
    filtered(names()),
    filtered(list.reverse(names())),
  ]
  list.each(spellings, fn(first) {
    list.each(spellings, fn(second) {
      recalls(first, second) |> should.equal(key(first) == key(second))
    })
  })
  // The cases the pairs above must contain, so that the agreement is not
  // vacuous.
  recalls(plain, respelled) |> should.be_true
  recalls(plain, reordered) |> should.be_false
  recalls(plain, null_note) |> should.be_false
}
