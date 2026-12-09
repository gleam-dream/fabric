//// Runs typed bodies for one runner: one linked task per identity, at most
//// `max_in_flight` at a time, first in first out across every batch the run
//// dispatches.
////
//// Ownership: the executor is linked to its runner and traps exits. When the
//// runner exits for any reason, the executor kills its tasks and exits. Each
//// task is linked to the executor, so an executor crash kills its tasks.
////
//// A task calls `fence` before running a body; the body runs only if the
//// runner committed the action as running. Crashes inside the body are
//// contained and reported separately from returned values. A job's
//// timeout counts from the moment its body starts: a body still running
//// then is killed and reported `TimedOut`, never as a result. Each job carries
//// its own body, bound to its invocation's context, so one executor can run
//// jobs of the same run with different contexts.

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}

pub type Report(identity, outcome) {
  Reported(identity, outcome)
  /// A body raised after passing its start fence. The owning controller must
  /// classify the possible effect; this is never a successful typed result.
  Crashed(identity, reason: String)
  /// A task died without reporting.
  Lost(identity, reason: String)
  /// A body ran past its timeout (`after` milliseconds) and was killed.
  /// Like a crash, its effect is unknown.
  TimedOut(identity, after: Int)
  /// Every task is dead after a stop; nothing more will be reported.
  Stopped
}

pub type Hooks(identity, outcome) {
  Hooks(
    max_in_flight: Int,
    /// Called by a task before its body; `False` means do not run.
    fence: fn(identity) -> Bool,
    report: fn(Report(identity, outcome)) -> Nil,
  )
}

/// An invocation and its body, bound to the context it runs with, and the
/// milliseconds its body may run (`None`: unbounded).
pub type Job(identity, outcome) {
  Job(id: identity, body: fn() -> outcome, timeout: Option(Int))
}

pub opaque type Executor(identity, outcome) {
  Executor(pid: Pid, subject: Subject(Message(identity, outcome)))
}

type Message(identity, outcome) {
  Submit(List(Job(identity, outcome)))
  Stop
  /// A task passed its fence: its body starts now.
  Began(Pid)
  /// A task's timeout passed.
  Expired(Pid)
  Done(identity, Result(outcome, String))
  Exited(Pid, process.ExitReason)
  /// A running body waits for work it started (its calls of reads): its
  /// slot is lent to other jobs until it is resumed.
  Suspend(identity)
  /// The body may go on once a slot is free: `go` is called then.
  Resume(identity, go: fn() -> Nil)
}

type Loop(identity, outcome) {
  Loop(
    hooks: Hooks(identity, outcome),
    parent: Pid,
    self: Subject(Message(identity, outcome)),
    queue: List(Job(identity, outcome)),
    running: Dict(Pid, identity),
    /// The timeout of each running task that has one.
    timeouts: Dict(Pid, Int),
    reported: List(identity),
    /// Running tasks whose bodies wait and lend their slot.
    suspended: List(Pid),
    /// Suspended tasks to go on as slots free, first come first.
    resuming: List(#(Pid, fn() -> Nil)),
  )
}

/// Starts an executor linked to the calling process (the runner).
pub fn start(hooks: Hooks(identity, outcome)) -> Executor(identity, outcome) {
  let parent = process.self()
  let ready = process.new_subject()
  let pid =
    process.spawn(fn() {
      process.trap_exits(True)
      let self = process.new_subject()
      process.send(ready, self)
      serve(Loop(hooks, parent, self, [], dict.new(), dict.new(), [], [], []))
    })
  Executor(pid, process.receive_forever(ready))
}

pub fn pid(executor: Executor(identity, outcome)) -> Pid {
  executor.pid
}

pub fn submit(
  executor: Executor(identity, outcome),
  jobs: List(Job(identity, outcome)),
) -> Nil {
  process.send(executor.subject, Submit(jobs))
}

/// Lends the slot of the running body `id` while it waits for work it
/// started. Its timeout still runs.
pub fn suspend(executor: Executor(identity, outcome), id: identity) -> Nil {
  process.send(executor.subject, Suspend(id))
}

/// Gives the suspended body `id` a slot back, ahead of queued jobs, and
/// calls `go` once it has one; at once if `id` is not suspended.
pub fn resume(
  executor: Executor(identity, outcome),
  id: identity,
  go: fn() -> Nil,
) -> Nil {
  process.send(executor.subject, Resume(id, go))
}

/// Kills every task, reports whatever finished first, then `Stopped`.
pub fn stop(executor: Executor(identity, outcome)) -> Nil {
  process.send(executor.subject, Stop)
}

fn selector(
  self: Subject(Message(identity, outcome)),
) -> process.Selector(Message(identity, outcome)) {
  process.new_selector()
  |> process.select(self)
  |> process.select_trapped_exits(fn(exit) { Exited(exit.pid, exit.reason) })
}

fn serve(state: Loop(identity, outcome)) -> Nil {
  let state = fill(state)
  case process.selector_receive_forever(selector(state.self)) {
    Submit(actions) ->
      serve(Loop(..state, queue: list.append(state.queue, actions)))
    // A body that timed out was already reported.
    Done(id, outcome) ->
      case list.contains(state.reported, id) {
        True -> serve(state)
        False -> {
          report(state.hooks, id, outcome)
          serve(Loop(..state, reported: [id, ..state.reported]))
        }
      }
    Began(pid) -> {
      case dict.get(state.timeouts, pid) {
        Ok(ms) -> {
          process.send_after(state.self, ms, Expired(pid))
          Nil
        }
        Error(Nil) -> Nil
      }
      serve(state)
    }
    Expired(pid) -> serve(expire(state, pid))
    Suspend(id) ->
      case running_pid(state, id) {
        Ok(pid) -> serve(Loop(..state, suspended: [pid, ..state.suspended]))
        Error(Nil) -> serve(state)
      }
    Resume(id, go) ->
      case running_pid(state, id) {
        Ok(pid) ->
          case list.contains(state.suspended, pid) {
            True ->
              serve(
                Loop(
                  ..state,
                  resuming: list.append(state.resuming, [#(pid, go)]),
                ),
              )
            False -> {
              go()
              serve(state)
            }
          }
        Error(Nil) -> {
          go()
          serve(state)
        }
      }
    Exited(pid, _) if pid == state.parent -> kill_all(state)
    Exited(pid, reason) -> serve(task_exited(state, pid, reason))
    Stop -> {
      kill_all(state)
      drain(Loop(..state, queue: []))
    }
  }
}

/// Kills a task whose body is still running at its timeout and reports
/// it; one that already reported or exited is left alone.
fn expire(state: Loop(identity, outcome), pid: Pid) -> Loop(identity, outcome) {
  case dict.get(state.running, pid), dict.get(state.timeouts, pid) {
    Ok(id), Ok(ms) ->
      case list.contains(state.reported, id) {
        True -> state
        False -> {
          process.kill(pid)
          state.hooks.report(TimedOut(id, ms))
          Loop(..state, reported: [id, ..state.reported])
        }
      }
    _, _ -> state
  }
}

fn task_exited(
  state: Loop(identity, outcome),
  pid: Pid,
  reason: process.ExitReason,
) -> Loop(identity, outcome) {
  case dict.get(state.running, pid) {
    Error(Nil) -> state
    Ok(id) -> {
      case list.contains(state.reported, id), reason {
        True, _ | False, process.Normal -> Nil
        False, _ -> state.hooks.report(Lost(id, describe_exit(reason)))
      }
      Loop(
        ..state,
        running: dict.delete(state.running, pid),
        timeouts: dict.delete(state.timeouts, pid),
        reported: list.filter(state.reported, fn(r) { r != id }),
        suspended: list.filter(state.suspended, fn(p) { p != pid }),
        resuming: list.filter(state.resuming, fn(r) { r.0 != pid }),
      )
    }
  }
}

fn kill_all(state: Loop(identity, outcome)) -> Nil {
  dict.each(state.running, fn(pid, _) { process.kill(pid) })
}

/// After a stop: forward reports that were sent before a task died, then
/// confirm once every task is gone.
fn drain(state: Loop(identity, outcome)) -> Nil {
  case dict.is_empty(state.running) {
    True -> state.hooks.report(Stopped)
    False ->
      case process.selector_receive_forever(selector(state.self)) {
        Done(id, outcome) ->
          case list.contains(state.reported, id) {
            True -> drain(state)
            False -> {
              report(state.hooks, id, outcome)
              drain(Loop(..state, reported: [id, ..state.reported]))
            }
          }
        Exited(pid, _) if pid == state.parent -> Nil
        Exited(pid, _) ->
          drain(Loop(..state, running: dict.delete(state.running, pid)))
        Submit(_) | Stop | Began(_) | Expired(_) | Suspend(_) | Resume(..) ->
          drain(state)
      }
  }
}

fn running_pid(
  state: Loop(identity, outcome),
  id: identity,
) -> Result(Pid, Nil) {
  dict.to_list(state.running)
  |> list.find_map(fn(entry) {
    case entry.1 == id {
      True -> Ok(entry.0)
      False -> Error(Nil)
    }
  })
}

/// Bodies that hold a slot: running and not suspended.
fn active(state: Loop(identity, outcome)) -> Int {
  dict.size(state.running) - list.length(state.suspended)
}

/// Fills the free slots: resumed bodies first, then queued jobs.
fn fill(state: Loop(identity, outcome)) -> Loop(identity, outcome) {
  case state.resuming, active(state) < state.hooks.max_in_flight {
    [#(pid, go), ..rest], True -> {
      go()
      fill(
        Loop(
          ..state,
          resuming: rest,
          suspended: list.filter(state.suspended, fn(p) { p != pid }),
        ),
      )
    }
    _, _ -> fill_queue(state)
  }
}

fn fill_queue(state: Loop(identity, outcome)) -> Loop(identity, outcome) {
  case state.queue, active(state) < state.hooks.max_in_flight {
    [Job(id, body, timeout), ..rest], True -> {
      let hooks = state.hooks
      let self = state.self
      let pid =
        process.spawn(fn() {
          case hooks.fence(id) {
            False -> Nil
            True -> {
              process.send(self, Began(process.self()))
              process.send(self, Done(id, rescue(body)))
            }
          }
        })
      let timeouts = case timeout {
        Some(ms) -> dict.insert(state.timeouts, pid, ms)
        None -> state.timeouts
      }
      fill_queue(
        Loop(
          ..state,
          queue: rest,
          running: dict.insert(state.running, pid, id),
          timeouts:,
        ),
      )
    }
    _, _ -> state
  }
}

fn report(
  hooks: Hooks(identity, outcome),
  id: identity,
  outcome: Result(outcome, String),
) -> Nil {
  case outcome {
    Ok(value) -> hooks.report(Reported(id, value))
    Error(crash) -> hooks.report(Crashed(id, crash))
  }
}

/// Runs `body`, turning a raised exception into its description: its
/// class, kind and the frames it was raised in, never its terms, which can
/// hold the values a body was called with (the raw exception goes only to
/// the logger, as a debug event in the domain `[fabric, crash]`).
@external(erlang, "fabric_ffi", "rescue")
pub fn rescue(body: fn() -> a) -> Result(a, String)

/// An exit reason described as `rescue` describes an exception: its kind,
/// never its terms.
@external(erlang, "fabric_ffi", "describe_exit")
pub fn describe_exit(reason: process.ExitReason) -> String
