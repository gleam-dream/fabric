//// A call and a send to a named process that give up instead of panicking.

import gleam/erlang/process.{type Name, type Subject}
import gleam/result

/// Sends the message built around a reply subject to the process
/// registered under `name` and waits up to `timeout_ms` for the reply.
/// `Error(Nil)` if no process has the name, it goes down first, or it does
/// not reply in time; a reply that arrives later stays in the caller's
/// mailbox, unread.
pub fn ask(
  name: Name(message),
  timeout_ms: Int,
  message: fn(Subject(reply)) -> message,
) -> Result(reply, Nil) {
  use pid <- result.try(process.named(name))
  let reply = process.new_subject()
  let monitor = process.monitor(pid)
  process.send(process.named_subject(name), message(reply))
  let answer =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
    |> process.selector_receive(timeout_ms)
    |> result.flatten
  process.demonitor_process(monitor)
  answer
}

/// Sends `message` to the process registered under `name`, if there is one.
/// With none, nothing is sent: unlike `process.send` to a named subject, a
/// missing or restarted process is not a crash.
@external(erlang, "fabric_sandbox_ffi", "tell")
pub fn tell(name: Name(message), message: message) -> Nil
