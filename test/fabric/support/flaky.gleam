//// A store backend that keeps records in memory and fails writes on
//// demand: before writing (the write did not happen) or after writing (the
//// write happened but the caller is told it is unavailable). It can also
//// hold one write until the test releases it, while serving every other
//// request, to order a write after a concurrent one, and fail a run's next
//// reads.

import fabric/internal/record
import fabric/run.{type RunId}
import fabric/store.{type Store}
import fabric/store/backend
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Fault {
  Pass
  /// Reports `Unavailable` without writing.
  FailBefore
  /// Writes, then reports `Unavailable`.
  FailAfter
  /// Reports `Unavailable` without writing, and writes just before the
  /// run's next write: a write that lands after its caller, and a read
  /// back, found it missing.
  FailLate
  /// Another writer inserted the same record first, with its own write
  /// token: an insert finds it and reports `AlreadyExists`.
  StoredByAnother
}

type Message {
  Get(String, Subject(Result(backend.Stored, backend.StoreError)))
  Write(String, Option(Int), String, Subject(Result(Nil, backend.StoreError)))
  Arm(List(Fault))
  ArmWhere(fn(String) -> Bool, List(Fault))
  ArmReads(String, Int)
  Hold(fn(String) -> Bool, Subject(String))
  ReleaseHeld
  DropHeld
}

type Held {
  Holding(matches: fn(String) -> Bool, notify: Subject(String))
  HeldWrite(
    run: String,
    expected: Option(Int),
    record: String,
    reply: Subject(Result(Nil, backend.StoreError)),
  )
  NotHolding
}

pub opaque type Flaky {
  Flaky(subject: Subject(Message))
}

pub fn new() -> Flaky {
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let subject = process.new_subject()
    process.send(ready, subject)
    loop(
      subject,
      State(dict.new(), [], #(fn(_) { False }, []), NotHolding, dict.new(), #(
        "",
        0,
      )),
    )
  })
  let assert Ok(subject) = process.receive(ready, 1000)
  Flaky(subject)
}

/// Faults that outlast a runner's bounded retry of one commit: the commit
/// stays unconfirmed, as in a longer store outage.
pub fn unconfirmed() -> List(Fault) {
  list.repeat(FailBefore, 7)
}

/// The next writes meet `faults`, in order; later writes pass.
pub fn arm(flaky: Flaky, faults: List(Fault)) -> Nil {
  process.send(flaky.subject, Arm(faults))
}

/// Holds the next write of a run that `matches`, without answering it,
/// until `release_held`; every other request is served meanwhile. The
/// returned subject receives the held write's run id.
pub fn hold(flaky: Flaky, matches: fn(String) -> Bool) -> Subject(String) {
  let held = process.new_subject()
  process.send(flaky.subject, Hold(matches, held))
  held
}

/// Performs the held write against the records as they are now, and
/// answers it.
pub fn release_held(flaky: Flaky) -> Nil {
  process.send(flaky.subject, ReleaseHeld)
}

/// Answers the held write `Unavailable` without performing it.
pub fn drop_held(flaky: Flaky) -> Nil {
  process.send(flaky.subject, DropHeld)
}

/// The next writes of `run` meet `faults`, in order, before any faults
/// armed for every run; later writes of `run` pass.
pub fn arm_run(flaky: Flaky, id: RunId, faults: List(Fault)) -> Nil {
  let id = run.id_to_string(id)
  arm_where(flaky, fn(written) { written == id }, faults)
}

/// The next writes of runs that `matches` meet `faults`, in order, before
/// any faults armed for every run. Arming again replaces this.
pub fn arm_where(
  flaky: Flaky,
  matches: fn(String) -> Bool,
  faults: List(Fault),
) -> Nil {
  process.send(flaky.subject, ArmWhere(matches, faults))
}

/// The next `count` reads of `run` are `Unavailable`; later ones pass.
pub fn arm_reads(flaky: Flaky, id: RunId, count: Int) -> Nil {
  process.send(flaky.subject, ArmReads(run.id_to_string(id), count))
}

/// A store over the backend, started and linked to the caller. Each call
/// opens another store over the same records.
pub fn store(flaky: Flaky) -> Store {
  let subject = flaky.subject
  let opened =
    store.new(
      process.new_name("flaky-store"),
      get: fn(run) { process.call_forever(subject, Get(run, _)) },
      insert: fn(run, record) {
        process.call_forever(subject, Write(run, None, record, _))
      },
      compare_and_set: fn(run, expected, record) {
        process.call_forever(subject, Write(run, Some(expected), record, _))
      },
    )
  let assert Ok(Nil) = store.start(opened)
  opened
}

type State {
  State(
    records: Dict(String, backend.Stored),
    faults: List(Fault),
    targeted: #(fn(String) -> Bool, List(Fault)),
    held: Held,
    /// Writes that land before the next write of their run.
    late: Dict(String, backend.Stored),
    /// A run and how many of its next reads fail.
    unread: #(String, Int),
  )
}

fn loop(subject: Subject(Message), state: State) -> Nil {
  case process.receive_forever(subject) {
    Arm(faults) -> loop(subject, State(..state, faults:))
    ArmWhere(matches, targeted) ->
      loop(subject, State(..state, targeted: #(matches, targeted)))
    ArmReads(run, count) -> loop(subject, State(..state, unread: #(run, count)))
    Hold(matches, notify) ->
      loop(subject, State(..state, held: Holding(matches, notify)))
    ReleaseHeld ->
      case state.held {
        HeldWrite(run, expected, record, reply) ->
          loop(
            subject,
            write(
              State(..state, held: NotHolding),
              run,
              expected,
              record,
              reply,
            ),
          )
        _ -> loop(subject, state)
      }
    DropHeld ->
      case state.held {
        HeldWrite(reply:, ..) -> {
          process.send(reply, Error(backend.Unavailable("the write was lost")))
          loop(subject, State(..state, held: NotHolding))
        }
        _ -> loop(subject, state)
      }
    Get(run, reply) if run == state.unread.0 && state.unread.1 > 0 -> {
      process.send(reply, Error(backend.Unavailable("the backend blinked")))
      loop(subject, State(..state, unread: #(run, state.unread.1 - 1)))
    }
    Get(run, reply) -> {
      process.send(
        reply,
        dict.get(state.records, run) |> result.replace_error(backend.NotFound),
      )
      loop(subject, state)
    }
    Write(run, expected, record, reply) -> {
      let state = land(state, run)
      case state.held {
        Holding(matches, notify) ->
          case matches(run) {
            True -> {
              process.send(notify, run)
              loop(
                subject,
                State(..state, held: HeldWrite(run, expected, record, reply)),
              )
            }
            False -> loop(subject, write(state, run, expected, record, reply))
          }
        _ -> loop(subject, write(state, run, expected, record, reply))
      }
    }
  }
}

/// Performs the write of `run` that is landing late, if any.
fn land(state: State, run: String) -> State {
  case dict.get(state.late, run) {
    Ok(stored) ->
      State(
        ..state,
        records: dict.insert(state.records, run, stored),
        late: dict.delete(state.late, run),
      )
    Error(Nil) -> state
  }
}

fn write(
  state: State,
  run: String,
  expected: Option(Int),
  record: String,
  reply: Subject(Result(Nil, backend.StoreError)),
) -> State {
  let State(records:, faults:, targeted:, ..) = state
  let #(matches, aimed) = targeted
  let #(fault, faults, targeted) = case matches(run), aimed, faults {
    True, [fault, ..rest], _ -> #(fault, faults, #(matches, rest))
    _, _, [] -> #(Pass, [], targeted)
    _, _, [fault, ..rest] -> #(fault, rest, targeted)
  }
  let outcome = case expected, dict.get(records, run) {
    None, Ok(_) -> Error(backend.AlreadyExists)
    None, Error(Nil) -> Ok(backend.Stored(1, record))
    Some(_), Error(Nil) -> Error(backend.NotFound)
    Some(expected), Ok(current) if current.revision == expected ->
      Ok(backend.Stored(expected + 1, record))
    Some(_), Ok(current) -> Error(backend.Conflict(current.revision))
  }
  let unavailable = Error(backend.Unavailable("the backend blinked"))
  let #(reply_with, records, late) = case fault, outcome {
    FailBefore, _ -> #(unavailable, records, state.late)
    FailAfter, Ok(stored) -> #(
      unavailable,
      dict.insert(records, run, stored),
      state.late,
    )
    FailLate, Ok(stored) -> #(
      unavailable,
      records,
      dict.insert(state.late, run, stored),
    )
    StoredByAnother, Ok(backend.Stored(revision, written)) -> {
      let assert Ok(decoded) = record.decode(written)
      #(
        Error(backend.AlreadyExists),
        dict.insert(
          records,
          run,
          backend.Stored(revision, record.encode(decoded)),
        ),
        state.late,
      )
    }
    _, Ok(stored) -> #(Ok(Nil), dict.insert(records, run, stored), state.late)
    _, Error(error) -> #(Error(error), records, state.late)
  }
  process.send(reply, reply_with)
  State(..state, records:, faults:, targeted:, late:)
}
