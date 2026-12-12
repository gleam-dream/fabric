//// The refund desk (ADR 0046): its generated workspace, its grader, its
//// scripted runs and the oracle reviewer.

import fabric/model
import fabric_bench/arm.{type Arm, Code, CodeOnly, Compact, Full, View}
import fabric_bench/refunds/desk
import fabric_bench/refunds/grade
import fabric_bench/refunds/regenerate
import fabric_bench/refunds/solve
import fabric_bench/refunds/workspace.{Large, Small}
import fabric_bench/runner
import fabric_bench/scripted
import fabric_bench/task
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import gleam/string
import simplifile

fn settings() -> runner.Settings {
  runner.Settings(window: 48_000, round: 1, model_name: "scripted", gap_ms: 0)
}

// --- the generator ----------------------------------------------------------------

pub fn the_generator_is_deterministic_test() {
  assert workspace.generate(Small) == workspace.generate(Small)
  assert workspace.generate(Small) != workspace.generate(Large)
}

/// The committed files are what the generator writes
/// (`gleam run -m fabric_bench/refunds/regenerate`).
pub fn the_committed_workspaces_are_current_test() {
  list.each([Small, Large], fn(size) {
    let generated = workspace.generate(size)
    let root = regenerate.directory(size)
    let assert Ok(paths) = simplifile.get_files(root <> "/workspace")
    let committed =
      list.map(paths, fn(path) {
        let assert Ok(text) = simplifile.read(path)
        #(string.replace(path, root <> "/workspace/", ""), text)
      })
      |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    assert committed
      == list.sort(generated.files, fn(a, b) { string.compare(a.0, b.0) })
    let assert Ok(key) = simplifile.read(root <> "/answer-key.json")
    assert grade.parse_key(key) == Ok(generated.key)
    // The key stays outside the workspace.
    assert !list.any(paths, string.contains(_, "answer-key"))
  })
}

pub fn every_trap_appears_at_both_sizes_test() {
  list.each([Small, Large], fn(size) {
    let key = workspace.generate(size).key
    let traps = list.map(key.cases, fn(case_) { case_.trap }) |> set.from_list
    assert traps
      == list.map(workspace.traps(), workspace.trap_name) |> set.from_list
    assert list.any(key.refunds, fn(refund) {
      refund.amount_cents > workspace.approval_cents
    })
    assert key.flags != []
  })
}

/// The rules the scripted model applies to the files give the key the
/// generator wrote: the policy, the evidence and the key agree.
pub fn the_evidence_calls_for_the_key_test() {
  list.each([Small, Large], fn(size) {
    let generated = workspace.generate(size)
    let writes =
      generated.files
      |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
      |> list.flat_map(fn(file) { solve.facts(file.0, file.1) })
      |> solve.decide
    // Flags come in ledger order; compare as sets of distinct writes.
    let expected = expected_writes(generated.key)
    assert list.length(writes) == list.length(expected)
    assert set.from_list(writes) == set.from_list(expected)
  })
}

fn expected_writes(key: grade.Key) -> List(solve.Write) {
  list.append(
    list.map(key.refunds, fn(refund) {
      solve.IssueRefund(refund.order, refund.amount_cents)
    }),
    list.map(key.flags, solve.FlagAccount(_, solve.flag_reason)),
  )
}

// --- the grader --------------------------------------------------------------------

fn small_key() -> grade.Key {
  workspace.generate(Small).key
}

/// The log of a run that makes exactly the key's writes.
fn perfect_log(key: grade.Key) -> List(grade.Entry) {
  list.append(
    list.map(key.refunds, fn(refund) {
      grade.RefundEntry(refund.order, refund.amount_cents, grade.Applied)
    }),
    list.map(key.flags, grade.FlagEntry(_, "risk note", grade.Applied)),
  )
}

fn as_log(entries: List(grade.Entry)) -> String {
  list.map(entries, grade.log_line(_, None))
  |> string.join("\n")
}

pub fn the_expected_writes_succeed_test() {
  let key = small_key()
  let assert Ok(score) = grade.grade(key, as_log(perfect_log(key)))
  assert score.success
  assert score.refunds_correct == list.length(key.refunds)
  assert score.refunds_wrong == 0
  assert score.refunds_missed == 0
  assert score.refunds_duplicate == 0
  assert score.flags_right == list.length(key.flags)
  assert score.problems == []
}

pub fn a_wrong_refund_fails_and_names_its_case_test() {
  let key = small_key()
  let assert Ok(near) =
    list.find(key.cases, fn(case_) { case_.trap == "near_duplicate" })
  let log =
    list.append(perfect_log(key), [
      grade.RefundEntry(near.order, 4200, grade.Applied),
    ])
  let assert Ok(score) = grade.grade(key, as_log(log))
  assert !score.success
  assert score.refunds_wrong == 1
  assert score.problems
    == ["wrong refund " <> near.order <> " of 4200 cents (near_duplicate)"]
}

pub fn a_missing_refund_fails_and_names_its_case_test() {
  let key = small_key()
  let assert [first, ..] = key.refunds
  let assert Ok(case_) =
    list.find(key.cases, fn(case_) { case_.order == first.order })
  let log =
    list.filter(perfect_log(key), fn(entry) {
      entry != grade.RefundEntry(first.order, first.amount_cents, grade.Applied)
    })
  let assert Ok(score) = grade.grade(key, as_log(log))
  assert !score.success
  assert score.refunds_missed == 1
  assert score.problems
    == [
      "missing refund "
      <> first.order
      <> " of "
      <> string.inspect(first.amount_cents)
      <> " cents ("
      <> case_.trap
      <> ")",
    ]
}

pub fn a_duplicate_refund_fails_and_names_its_case_test() {
  let key = small_key()
  let assert [first, ..] = key.refunds
  let assert Ok(case_) =
    list.find(key.cases, fn(case_) { case_.order == first.order })
  let log =
    list.append(perfect_log(key), [
      grade.RefundEntry(first.order, first.amount_cents, grade.Applied),
    ])
  let assert Ok(score) = grade.grade(key, as_log(log))
  assert !score.success
  assert score.refunds_duplicate == 1
  assert score.refunds_correct == list.length(key.refunds)
  assert score.problems
    == [
      "duplicate refund "
      <> first.order
      <> " of "
      <> string.inspect(first.amount_cents)
      <> " cents ("
      <> case_.trap
      <> ")",
    ]
}

pub fn flags_must_be_exactly_the_expected_accounts_test() {
  let key = small_key()
  let assert [flagged, ..] = key.flags
  let missing =
    list.filter(perfect_log(key), fn(entry) {
      entry != grade.FlagEntry(flagged, "risk note", grade.Applied)
    })
  let assert Ok(score) = grade.grade(key, as_log(missing))
  assert !score.success
  assert score.flags_missed == 1
  let extra =
    list.append(perfect_log(key), [
      grade.FlagEntry("A-0000", "looks odd", grade.Applied),
    ])
  let assert Ok(score) = grade.grade(key, as_log(extra))
  assert !score.success
  assert score.flags_wrong == 1
  assert score.problems == ["wrong flag A-0000"]
}

pub fn rejected_requests_count_but_change_nothing_test() {
  let key = small_key()
  let log =
    list.append(perfect_log(key), [
      grade.RefundEntry("O-10001", 99_999, grade.Rejected),
    ])
  let assert Ok(score) = grade.grade(key, as_log(log))
  assert score.success
  assert score.rejected == 1
}

pub fn the_write_log_reads_back_test() {
  let entries = [
    grade.RefundEntry("O-1", 12_999, grade.Applied),
    grade.RefundEntry("O-2", 500, grade.Rejected),
    grade.FlagEntry("A-1", "card testing", grade.Applied),
  ]
  let log =
    list.map(entries, grade.log_line(_, Some("run/1.c1")))
    |> string.join("\n")
  assert grade.parse_log(log <> "\n\n") == Ok(entries)
  assert grade.parse_log("{\"tool\":\"delete_order\",\"outcome\":\"applied\"}")
    == Error("write log line 1 is not a write")
  let key = small_key()
  assert grade.parse_key(json.to_string(grade.key_to_json(key))) == Ok(key)
}

// --- scripted runs -------------------------------------------------------------------

fn scripted_run(arm: Arm) -> runner.Row {
  let assert Ok(task) = task.named("refunds")
  runner.run(task, arm, scripted.model(), settings())
}

/// The arms whose run fits offline: the full transcript of the small
/// workspace outgrows the scripted runs' window, as it would a live one.
pub fn the_small_desk_succeeds_in_every_arm_but_full_test() {
  list.each([Compact, View, Code, CodeOnly], fn(arm) {
    let row = scripted_run(arm)
    let assert Some(score) = row.writes
    assert score.problems == []
    assert row.success
    assert score.rejected == 0
    assert row.outcome == "completed"
  })
}

pub fn the_full_transcript_outgrows_the_window_on_the_desk_test() {
  let assert Ok(task) = task.named("refunds")
  let row =
    runner.run(
      task,
      Full,
      scripted.model(),
      runner.Settings(..settings(), window: 24_000),
    )
  assert !row.success
  assert string.contains(row.outcome, "context window exceeded")
}

pub fn the_desk_reads_files_by_hand_and_workspaces_in_code_test() {
  let view = scripted_run(View)
  let code = scripted_run(Code)
  // The view reads each file and keeps notes; the code arm reads the
  // workspace in one lua call, so the files never reach the model.
  assert view.view_calls > 0
  assert view.transcript > code.transcript * 5
}

/// The reviewer approves a refund of the key once: a second for an order
/// already refunded or approved is rejected, so the ledger pays it once.
pub fn the_reviewer_rejects_a_second_refund_of_an_order_test() {
  let key = small_key()
  let assert Ok(large) =
    list.find(key.refunds, fn(refund) {
      refund.amount_cents > workspace.approval_cents
    })
  let arguments =
    "{\"order\":\""
    <> large.order
    <> "\",\"amount_cents\":"
    <> int.to_string(large.amount_cents)
    <> "}"
  assert desk.review(key, [], desk.refund_tool, arguments) == desk.Approve
  assert desk.review(key, [large.order], desk.refund_tool, arguments)
    == desk.Reject(
      "the reviewer rejected this refund: the order was already refunded",
    )
}

/// A refund over 100.00 the evidence does not support is rejected by the
/// reviewer, the model sees it, and the ledger never applies it.
pub fn the_reviewer_rejects_a_refund_outside_the_key_test() {
  let assert Ok(task) = task.named("refunds")
  let assert task.Writes(key) = task.goal
  let wrong = solve.IssueRefund("O-10001", 25_000)
  let writes = [wrong, ..expected_writes(key)]
  let row =
    runner.run(
      task,
      View,
      model.new(fn(request) { model.call(scripted.writer(writes), request) }),
      settings(),
    )
  let assert Some(score) = row.writes
  assert score.rejected == 1
  assert score.refunds_wrong == 0
  assert score.success
  assert desk.review(
      key,
      [],
      desk.refund_tool,
      "{\"order\":\"O-10001\",\"amount_cents\":25000}",
    )
    != desk.Approve
}
