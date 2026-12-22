import fabric/run
import fabric/store
import fabric_sandbox
import fabric_sandbox/internal/ask
import fabric_sandbox/lua
import fabric_sandbox/persistence.{LoadUnavailable, NotRetained, Persistence}
import fabric_sandbox/support
import fabric_sandbox/workspace
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleam/string
import gleam/time/duration
import gleam/time/timestamp

pub fn a_run_keeps_its_workspace_between_calls_test() {
  let runs = support.store()
  let sandbox = support.sandbox()
  let assert [written, read] =
    support.run(runs, sandbox, run.new_id(), [
      "fs.write('a.txt', 'hello')",
      "print(fs.read('a.txt'))",
    ])
  let assert Ok(tree) = fabric_sandbox.result_tree(written)
  assert written
    == "-- workspace tree "
    <> workspace.tree_to_string(tree)
    <> ": 1 files, 5 bytes"
  assert read
    == "hello\n-- workspace tree "
    <> workspace.tree_to_string(tree)
    <> ": 1 files, 5 bytes"
  assert fabric_sandbox.tree(sandbox, tree) == Ok([#("a.txt", <<"hello">>)])
  // Another run has a workspace of its own.
  let assert [other] =
    support.run(runs, sandbox, run.new_id(), ["print(fs.exists('a.txt'))"])
  assert string.starts_with(other, "false\n-- workspace tree ")
  let assert Ok(Nil) = store.stop(runs)
}

pub fn calls_of_one_turn_take_turns_test() {
  let runs = support.store()
  let sandbox = support.sandbox()
  let increment =
    "local n = fs.exists('n') and tonumber(fs.read('n')) or 0 fs.write('n', math.tointeger(n + 1))"
  let assert [_, _, _, last] =
    support.run_turns(runs, sandbox, run.new_id(), [
      [increment, increment, increment],
      ["print(fs.read('n'))"],
    ])
  assert string.starts_with(last, "3\n")
  let assert Ok(Nil) = store.stop(runs)
}

pub fn long_output_is_kept_in_a_file_test() {
  let runs = support.store()
  let sandbox =
    fabric_sandbox.new(process.new_name("sandbox-test"))
    |> fabric_sandbox.with_bounds(lua.bounds() |> lua.with_output_bytes(10))
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let assert [long, back, later] =
    support.run(runs, sandbox, run.new_id(), [
      "for i = 1, 5 do print('line ' .. i) end",
      "print(#fs.read('.sandbox/output.txt'))",
      "print(#fs.list())",
    ])
  let assert [shown_1, shown_2, note, _tree] = string.split(long, "\n")
  assert shown_1 == "line 1"
  assert shown_2 == "lin"
  assert note
    == "-- output truncated: the first 10 of 35 bytes are shown; all of it is in .sandbox/output.txt"
  assert string.starts_with(back, "35\n")
  // The call that read it showed all of its own output, so the file, which
  // no longer held that call's output, is gone.
  assert string.starts_with(later, "0\n")
  let assert Ok(Nil) = store.stop(runs)
}

/// The evaluator keeps output only up to the file limit, which here is
/// below the output bound: the result shows what was kept.
pub fn output_past_a_small_file_limit_is_shown_as_kept_test() {
  let runs = support.store()
  let sandbox =
    fabric_sandbox.new(process.new_name("sandbox-test"))
    |> fabric_sandbox.with_limits(
      workspace.limits() |> workspace.with_max_file_bytes(8 * 1024),
    )
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let assert [result] =
    support.run(runs, sandbox, run.new_id(), [
      "for i = 1, 20 do print(string.rep('x', 1023)) end",
    ])
  let assert [_, ..] as lines = string.split(result, "\n")
  let assert [note, _tree] = list.drop(lines, list.length(lines) - 2)
  assert note
    == "-- output truncated: the first 8192 of 20480 bytes are shown; the first 8192 bytes are in .sandbox/output.txt"
  assert list.take(lines, 8) == list.repeat(string.repeat("x", 1023), 8)
  let assert Ok(Nil) = store.stop(runs)
}

pub fn errors_and_stops_are_results_test() {
  let runs = support.store()
  let sandbox =
    fabric_sandbox.new(process.new_name("sandbox-test"))
    |> fabric_sandbox.with_bounds(
      lua.bounds() |> lua.with_timeout(duration.milliseconds(300)),
    )
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let assert [failed, stopped, after] =
    support.run(runs, sandbox, run.new_id(), [
      "fs.write('a', 'kept') error('boom')",
      "fs.write('b', 'lost') while true do end",
      "print(table.concat(fs.list(), ','))",
    ])
  let assert [error, _] = string.split(failed, "\n")
  assert error == "-- error: boom"
  let assert [stop, _] = string.split(stopped, "\n")
  assert stop
    == "-- stopped: the code ran past 300 ms; the workspace is unchanged"
  assert string.starts_with(after, "a\n")
  let assert Ok(Nil) = store.stop(runs)
}

pub fn a_stopped_sandbox_fails_the_call_test() {
  let runs = support.store()
  let sandbox = fabric_sandbox.new(process.new_name("sandbox-test"))
  let assert [result] = support.run(runs, sandbox, run.new_id(), ["print(1)"])
  assert string.starts_with(result, "failed: ")
  assert string.contains(result, "the sandbox is not running")
  let assert Ok(Nil) = store.stop(runs)
}

pub fn releasing_on_a_stopped_sandbox_does_nothing_test() {
  let sandbox = fabric_sandbox.new(process.new_name("sandbox-test"))
  assert fabric_sandbox.release(sandbox, run.new_id()) == Nil
}

pub fn releasing_on_a_restarted_sandbox_does_nothing_test() {
  let runs = support.store()
  let name = process.new_name("sandbox-test")
  let sandbox = fabric_sandbox.new(name)
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let id = run.new_id()
  let assert [_] = support.run(runs, sandbox, id, ["fs.write('a', 'x')"])
  assert fabric_sandbox.held(sandbox) == [#(run.id_to_string(id), 0)]
  restart(sandbox, name)
  assert fabric_sandbox.held(sandbox) == []
  assert fabric_sandbox.release(sandbox, id) == Nil
  assert fabric_sandbox.held(sandbox) == []
  let assert Ok(Nil) = store.stop(runs)
}

/// A sandbox that stops while a call looks up its workspace: the call
/// still answers, and its messages back to the sandbox are dropped.
pub fn a_sandbox_that_stops_during_a_call_does_not_crash_it_test() {
  let runs = support.store()
  // Stopped before the call starts: the original starting error.
  let #(sandbox, stop) = stoppable(fn() { Error("timeout") })
  let assert [failed] = support.run(runs, sandbox, run.new_id(), ["print(1)"])
  assert stop() == Nil
  assert string.starts_with(failed, "failed: ")
  assert string.contains(failed, "the workspace could not be read: timeout")
  // Stopped after the call starts: its result.
  let #(sandbox, stop) = stoppable(fn() { Ok([]) })
  let assert [result] = support.run(runs, sandbox, run.new_id(), ["print(1)"])
  assert stop() == Nil
  assert string.starts_with(result, "1")
  let assert Ok(Nil) = store.stop(runs)
}

/// A started sandbox whose persistence stops it, and waits until it is
/// down, when a call reads its saves, then answers with `saves`.
fn stoppable(
  saves: fn() -> Result(List(persistence.Saved), String),
) -> #(fabric_sandbox.Sandbox, fn() -> Nil) {
  let name = process.new_name("sandbox-test")
  let stopping =
    Persistence(..persistence.none(), saves: fn(_) {
      let assert Ok(pid) = process.named(name)
      let monitor = process.monitor(pid)
      process.kill(pid)
      let assert Ok(_) =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(down) { down })
        |> process.selector_receive(1000)
      saves()
    })
  let sandbox =
    fabric_sandbox.new(name) |> fabric_sandbox.with_persistence(stopping)
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let assert Ok(pid) = process.named(name)
  process.unlink(pid)
  #(sandbox, fn() {
    assert process.named(name) == Error(Nil)
    Nil
  })
}

pub fn without_persistence_a_released_tree_is_not_retained_test() {
  let runs = support.store()
  let sandbox = support.sandbox()
  let id = run.new_id()
  let assert [first, again] =
    support.run_with(
      runs,
      sandbox,
      id,
      [["fs.write('a', 'x')"], ["print(#fs.list())"]],
      fn(seen) {
        case seen {
          1 -> fabric_sandbox.release(sandbox, id)
          _ -> Nil
        }
      },
    )
  assert string.starts_with(again, "0\n")
  let assert Ok(tree) = fabric_sandbox.result_tree(first)
  assert fabric_sandbox.tree(sandbox, tree) == Error(NotRetained)
  let assert Ok(Nil) = store.stop(runs)
}

pub fn a_released_run_continues_from_its_saved_tree_test() {
  let runs = support.store()
  let memory = process.new_name("sandbox-test-trees")
  let assert Ok(Nil) = persistence.start_in_memory(memory)
  let sandbox =
    fabric_sandbox.new(process.new_name("sandbox-test"))
    |> fabric_sandbox.with_persistence(persistence.in_memory(memory))
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let id = run.new_id()
  // The model releases the run's live workspace before its third call, as
  // a recovery elsewhere would find it gone.
  let assert [first, second, continued] =
    support.run_with(
      runs,
      sandbox,
      id,
      [["fs.write('a', '1')"], ["fs.write('a', '2')"], ["print(fs.read('a'))"]],
      fn(seen) {
        case seen {
          2 -> fabric_sandbox.release(sandbox, id)
          _ -> Nil
        }
      },
    )
  assert string.starts_with(continued, "2\n")
  let assert Ok(first) = fabric_sandbox.result_tree(first)
  let assert Ok(second) = fabric_sandbox.result_tree(second)
  fabric_sandbox.release(sandbox, id)
  // Each saved tree stays readable after its workspace was released.
  assert fabric_sandbox.tree(sandbox, first) == Ok([#("a", <<"1">>)])
  assert fabric_sandbox.tree(sandbox, second) == Ok([#("a", <<"2">>)])
  let assert Ok(Nil) = store.stop(runs)
}

pub fn a_latest_tree_no_longer_held_starts_empty_test() {
  let runs = support.store()
  let id = run.new_id()
  let gone =
    workspace.tree(workspace.restore(workspace.limits(), [#("a", <<"gone">>)]))
  let forgetful =
    Persistence(
      save: fn(_, _) { Ok(Nil) },
      saves: fn(owner) {
        Ok([
          persistence.Saved(
            owner:,
            root: owner,
            source: None,
            turn: 0,
            call: "c",
            started_from: gone,
            tree: gone,
          ),
        ])
      },
      load: fn(_) { Error(NotRetained) },
    )
  let sandbox =
    fabric_sandbox.new(process.new_name("sandbox-test"))
    |> fabric_sandbox.with_persistence(forgetful)
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let assert [result] = support.run(runs, sandbox, id, ["print(1)"])
  let assert [note, ..] = string.split(result, "\n")
  assert note
    == "-- tree "
    <> workspace.tree_to_string(gone)
    <> " of this run "
    <> run.id_to_string(id)
    <> " is no longer retained; this workspace starts empty"
  let assert Ok(Nil) = store.stop(runs)
}

pub fn unavailable_storage_fails_the_call_and_a_failed_save_is_noted_test() {
  let runs = support.store()
  let broken =
    Persistence(
      save: fn(_, _) { Error("disk full") },
      saves: fn(_) { Ok([]) },
      load: fn(_) { Error(LoadUnavailable("down")) },
    )
  let sandbox =
    fabric_sandbox.new(process.new_name("sandbox-test"))
    |> fabric_sandbox.with_persistence(broken)
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let assert [result] =
    support.run(runs, sandbox, run.new_id(), ["fs.write('a', 'x')"])
  assert list.contains(
    string.split(result, "\n"),
    "-- the workspace tree was not saved (disk full)",
  )
  let unreadable = Persistence(..broken, saves: fn(_) { Error("timeout") })
  let sandbox =
    fabric_sandbox.new(process.new_name("sandbox-test"))
    |> fabric_sandbox.with_persistence(unreadable)
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let assert [failed] = support.run(runs, sandbox, run.new_id(), ["print(1)"])
  assert string.starts_with(failed, "failed: ")
  assert string.contains(failed, "the workspace could not be read: timeout")
  let assert Ok(Nil) = store.stop(runs)
}

/// A process under the sandbox's or the store's name that goes down
/// without answering gives an error, not a crash.
pub fn an_unanswered_lookup_is_unavailable_test() {
  let name = process.new_name("sandbox-test")
  let assert Ok(Nil) = process.register(silent(), name)
  let sandbox = fabric_sandbox.new(name)
  let tree = workspace.tree(workspace.new(workspace.limits()))
  assert fabric_sandbox.tree(sandbox, tree)
    == Error(LoadUnavailable("the sandbox did not answer"))
  let memory = process.new_name("sandbox-test-trees")
  let assert Ok(Nil) = process.register(silent(), memory)
  assert persistence.in_memory(memory).saves("owner")
    == Error("the in-memory workspace store did not answer")
}

/// A sandbox that goes down without answering a Lua tree read may have held
/// the tree, so the read says it could not be read, not that it is missing.
pub fn an_unanswered_tree_read_is_not_a_missing_tree_test() {
  let name = process.new_name("sandbox-test")
  let stalled =
    Persistence(
      ..persistence.none(),
      // Runs once the call holds its workspace, before its code.
      saves: fn(_) {
        stall(name)
        Ok([])
      },
    )
  let sandbox =
    fabric_sandbox.new(name) |> fabric_sandbox.with_persistence(stalled)
  let started = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(started, fabric_sandbox.start(sandbox))
  })
  let assert Ok(Ok(Nil)) = process.receive(started, 1000)
  let tree = "0123456789abcdef0123456789abcdef"
  let assert [result] =
    support.run(support.store(), sandbox, run.new_id(), [
      "fs.read_tree('" <> tree <> "', 'a')",
    ])
  assert string.starts_with(
    result,
    "-- error: the tree "
      <> tree
      <> " could not be read: the sandbox did not answer\n",
  )
}

/// Replaces the sandbox registered under `name` with a process that goes
/// down when it is asked for a tree, without answering.
@external(erlang, "fabric_sandbox_test_ffi", "stall")
fn stall(name: process.Name(message)) -> Nil

/// A process under the name that lives on without answering gives an
/// error once the wait ends, and a reply after it is not read.
pub fn a_lookup_that_is_not_answered_in_time_is_unavailable_test() {
  let name = process.new_name("sandbox-test-slow")
  let mute = process.spawn_unlinked(fn() { process.sleep(5000) })
  let assert Ok(Nil) = process.register(mute, name)
  let started = timestamp.system_time()
  assert ask.ask(name, 50, fn(reply: process.Subject(Int)) { reply })
    == Error(Nil)
  let waited = timestamp.difference(started, timestamp.system_time())
  assert duration.to_milliseconds(waited) < 2000
  process.kill(mute)
}

/// A process that exits soon after without answering anything.
fn silent() -> process.Pid {
  process.spawn_unlinked(fn() { process.sleep(200) })
}

pub fn result_tree_reads_only_the_last_line_test() {
  assert fabric_sandbox.result_tree("-- workspace tree zz: 1 files")
    == Error(Nil)
  assert fabric_sandbox.result_tree("no tree") == Error(Nil)
}

/// Kills the sandbox process and starts a new one under the same name, as
/// its supervisor would: the new one holds no live workspace.
fn restart(
  sandbox: fabric_sandbox.Sandbox,
  name: process.Name(message),
) -> Nil {
  let assert Ok(pid) = process.named(name)
  process.unlink(pid)
  let monitor = process.monitor(pid)
  process.kill(pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  Nil
}
