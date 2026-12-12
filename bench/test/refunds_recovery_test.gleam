//// Exactly-once writes across a lost runner (ADR 0046). The scripted
//// writer makes the small desk's expected writes, one a turn, on a store
//// whose records outlive its process. For each write in turn, the ledger
//// holds it while the test kills the process that owns the store and its
//// runner; the write then either reaches the ledger or is lost on the
//// way. Recovery (`fabric.recover`) finds the write's body was running
//// and makes it an uncertain effect; the desk reconciles it from the
//// ledger, which keys each write by its action, so the model sees the
//// receipt of a write that happened and makes again one that did not.
//// After recovery the ledger holds each expected write once and loses
//// none.

import fabric
import fabric/agent
import fabric/run
import fabric/store
import fabric_bench/refunds/desk
import fabric_bench/refunds/grade
import fabric_bench/refunds/solve
import fabric_bench/refunds/workspace
import fabric_bench/scripted
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/time/duration
import gleam/time/timestamp
import simplifile

fn expected_writes(key: grade.Key) -> List(solve.Write) {
  list.append(
    list.map(key.refunds, fn(refund) {
      solve.IssueRefund(refund.order, refund.amount_cents)
    }),
    list.map(key.flags, solve.FlagAccount(_, solve.flag_reason)),
  )
}

fn desk_agent(
  ledger: desk.Ledger,
  writes: List(solve.Write),
) -> agent.Agent(Nil, String) {
  let assert Ok(built) =
    agent.build(fn() {
      agent.new(
        "bench-refunds-recovery",
        scripted.writer(writes),
        desk.tools(ledger),
        desk.policy(),
      )
      |> agent.with_approvers(desk.approvers())
      |> agent.with_max_turns(80)
    })
  built
}

pub fn each_write_happens_once_across_a_lost_runner_test() {
  let key = workspace.generate(workspace.Small).key
  let writes = expected_writes(key)
  let count = list.length(writes)
  // Twelve writes, five of them refunds over 100.00 that wait on the
  // reviewer first.
  assert count == 12
  list.index_map(writes, fn(_, index) { index + 1 })
  |> list.each(fn(at) {
    stopped_at(key, writes, at, reached_ledger: True)
    stopped_at(key, writes, at, reached_ledger: False)
  })
}

/// One run stopped while the ledger holds its `at`th write.
fn stopped_at(
  key: grade.Key,
  writes: List(solve.Write),
  at: Int,
  reached_ledger reached: Bool,
) -> Nil {
  let directory =
    "build/refunds-recovery/"
    <> int.to_string(at)
    <> "-"
    <> case reached {
      True -> "reached"
      False -> "lost"
    }
  let _ = simplifile.delete(directory)
  let held: Subject(Subject(Bool)) = process.new_subject()
  let ledger =
    desk.start_gated(fn(n) {
      case n == at {
        False -> True
        True -> {
          let release = process.new_subject()
          process.send(held, release)
          let assert Ok(apply) = process.receive(release, 30_000)
          apply
        }
      }
    })
  let id = run.new_id()
  let deadline = timestamp.add(timestamp.system_time(), duration.minutes(1))
  // The store, its runner and the desk loop that answers approvals all
  // belong to `owner`.
  let first_store = process.new_name("refunds_recovery")
  let owner =
    process.spawn_unlinked(fn() {
      let runs = store.directory(first_store, directory)
      let assert Ok(Nil) = store.start(runs)
      let assert Ok(handle) =
        fabric.start(
          runs,
          desk_agent(ledger, writes),
          id:,
          context: Nil,
          prompt: "Make the refund desk's writes.",
          correlation: None,
        )
      let _ = desk.drive(handle, key, ledger, deadline)
      process.sleep_forever()
    })
  let assert Ok(release) = process.receive(held, 30_000)
  let assert Ok(store_process) = process.named(first_store)
  kill(owner)
  gone(store_process)
  // The held write reaches the ledger after its runner is gone, or never.
  process.send(release, reached)
  let runs = store.directory(process.new_name("refunds_recovery"), directory)
  let assert Ok(Nil) = store.start(runs)
  let assert Ok(handle) =
    fabric.recover(runs, desk_agent(ledger, writes), Nil, id)
  let assert Ok(run.Finished(run.Completed(_))) =
    desk.drive(handle, key, ledger, deadline)
  let assert Ok(snapshot) = fabric.snapshot(handle)
  // Recovery left exactly the held write uncertain, and the desk settled
  // it from the ledger.
  assert list.count(snapshot.actions, fn(action) {
      case action.state {
        run.Reconciled(_) -> True
        _ -> False
      }
    })
    == 1
  let assert Ok(score) = grade.grade(key, desk.log(ledger))
  assert score.problems == []
  assert score.refunds_correct == list.length(key.refunds)
  assert score.refunds_duplicate == 0
  assert score.flags_right == list.length(key.flags)
  let assert Ok(Nil) = store.stop(runs)
  desk.stop(ledger)
  let _ = simplifile.delete(directory)
  Nil
}

fn kill(pid: process.Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.kill(pid)
  wait_down(monitor)
}

fn gone(pid: process.Pid) -> Nil {
  wait_down(process.monitor(pid))
}

fn wait_down(monitor: process.Monitor) -> Nil {
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive_forever
  Nil
}
