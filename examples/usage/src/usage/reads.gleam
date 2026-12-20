//// A tool that only reads (`tool.read`): one run reads one world. The
//// ledger here changes while the agent works, as a real one does when a
//// deposit lands; the agent reads one balance twice, and the run answers
//// the second read with what it read first, without asking the ledger
//// again. The run's record says so: the second call names the first
//// (`run.ActionRecord.recalled_from`).
////
//// A tool whose calls change something, or that must see the source again
//// on every call (polling a job until it is done, say), is bound with
//// `tool.bind` instead and runs on every call.

import fabric
import fabric/agent
import fabric/model
import fabric/policy
import fabric/run
import fabric/store
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None}
import gleam/time/duration
import json/blueprint/codec
import usage/support

/// What the run read, and how often it asked the ledger.
pub type Reads {
  Reads(
    /// The content of each call's result, in call order.
    results: List(String),
    /// For each call, the call whose result it recalled.
    recalled_from: List(Option(run.ActionId)),
    /// How many times the ledger was read.
    ledger_reads: Int,
  )
}

/// Runs an agent that reads the balance of `acme` in two turns, the second
/// time with the keys of its arguments spaced differently, and answers.
pub fn read_twice() -> Reads {
  let ledger = start_ledger()
  let assert Ok(desk) =
    agent.build(fn() {
      agent.new(
        "treasury",
        reading_twice(),
        [balance(ledger)],
        policy.always_allow(),
      )
    })
  let runs = store.in_memory(process.new_name("usage-reads"))
  let assert Ok(Nil) = store.start(runs)
  let assert Ok(handle) =
    fabric.start(
      runs,
      desk,
      id: run.new_id(),
      context: Nil,
      prompt: "What is acme's balance?",
      correlation: None,
    )
  let assert Ok(_) = fabric.await(handle, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert Ok(Nil) = store.stop(runs)
  let ledger_reads = close(ledger)
  Reads(
    results: list.filter_map(snapshot.actions, fn(action) {
      case action.state {
        run.Succeeded(content, []) -> Ok(content)
        _ -> Error(Nil)
      }
    }),
    recalled_from: list.map(snapshot.actions, fn(action) {
      action.recalled_from
    }),
    ledger_reads:,
  )
}

/// Reads `acme` in the first turn and again in the second, then answers.
fn reading_twice() -> model.Model {
  model.new(fn(request: model.Request) {
    let read = fn(id, arguments_json) {
      Ok(model.ToolRequest(
        model.AssistantTurn(
          "",
          [model.tool_call(id:, name: "balance", arguments_json:)],
          None,
        ),
        None,
      ))
    }
    case support.results(request.messages) {
      [] -> read("first", "{\"account\":\"acme\"}")
      [_] -> read("second", "{ \"account\" : \"acme\" }")
      seen ->
        Ok(model.FinalAnswer(list.fold(seen, "", fn(a, b) { a <> b }), None))
    }
  })
}

// --- a ledger that changes on every read ---------------------------------------

type Ledger =
  Subject(Request)

type Request {
  Balance(account: String, reply: Subject(Result(Int, Nil)))
  /// Answers how many reads it served, and stops.
  Close(reply: Subject(Int))
}

/// Each read finds 100 cents more than the one before: a deposit landed.
fn start_ledger() -> Ledger {
  let ready = process.new_subject()
  process.spawn(fn() {
    let ledger = process.new_subject()
    process.send(ready, ledger)
    serve(ledger, 0)
  })
  let assert Ok(ledger) = process.receive(ready, 5000)
  ledger
}

fn serve(ledger: Ledger, reads: Int) -> Nil {
  case process.receive_forever(ledger) {
    Balance("acme", reply) -> {
      process.send(reply, Ok(10_000 + 100 * reads))
      serve(ledger, reads + 1)
    }
    Balance(_, reply) -> {
      process.send(reply, Error(Nil))
      serve(ledger, reads + 1)
    }
    Close(reply) -> process.send(reply, reads)
  }
}

fn current(ledger: Ledger, account: String) -> Result(Int, Nil) {
  process.call(ledger, 5000, Balance(account, _))
}

/// How many reads the ledger served; it stops.
fn close(ledger: Ledger) -> Int {
  process.call(ledger, 5000, Close)
}

/// Whether a closed ledger's process has exited, so that running the
/// example again leaves no ledger behind.
pub fn ledger_stops() -> Bool {
  let ledger = start_ledger()
  let assert Ok(pid) = process.subject_owner(ledger)
  let monitor = process.monitor(pid)
  let _ = close(ledger)
  let down =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
  down == Ok(Nil) && !process.is_alive(pid)
}

// snips-start: reads
import fabric/tool

/// The balance of an account, in cents, as the ledger reports it now.
fn balance(ledger: Ledger) -> tool.Tool(Nil) {
  tool.define(
    "balance",
    "The balance of an account, in cents.",
    support.one_field("account", codec.string()),
    codec.int(),
  )
  |> tool.read(fn(_context, _call, account: String) {
    case current(ledger, account) {
      Ok(cents) -> Ok(cents)
      Error(Nil) -> Error("no account " <> account)
    }
  })
}
// snips-end: reads
