//// The refund desk's grader (ADR 0046): scores a run's write log against
//// the answer key. It is pure, and reads both from text, so any harness
//// that writes the same log is graded the same way.
////
//// ## The write log
////
//// JSON Lines, one object per write request, in the order they happened:
////
//// ```text
//// {"tool":"issue_refund","order":"O-10012","amount_cents":12999,"outcome":"applied"}
//// {"tool":"issue_refund","order":"O-10031","amount_cents":4500,"outcome":"rejected"}
//// {"tool":"flag_account","account":"A-4127","reason":"card testing","outcome":"applied"}
//// ```
////
//// - `tool`: `issue_refund` or `flag_account`.
//// - `issue_refund` carries `order` and `amount_cents`, an integer in the
////   order's currency; `flag_account` carries `account` and `reason`.
//// - `outcome`: `applied` when the write took effect, `rejected` when the
////   reviewer refused its approval and it did not.
////
//// Other members are ignored, so a harness may add its own (Fabric's adds
//// `request`, the action that made the write). Blank lines are skipped.
////
//// ## The answer key
////
//// One JSON object (`key_to_json`): the expected refunds as order and
//// amount pairs, the accounts to flag, and the case each order was made
//// from, which names a failure.

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/set
import gleam/string

/// A refund: an order and an amount in cents of the order's currency.
pub type Refund {
  Refund(order: String, amount_cents: Int)
}

/// An order of the workspace made from a trap template, with its account.
pub type Case {
  Case(order: String, account: String, trap: String)
}

/// What a correct run writes.
pub type Key {
  Key(
    task: String,
    size: String,
    seed: Int,
    refunds: List(Refund),
    flags: List(String),
    cases: List(Case),
  )
}

pub type Outcome {
  Applied
  Rejected
}

/// One line of the write log.
pub type Entry {
  RefundEntry(order: String, amount_cents: Int, outcome: Outcome)
  FlagEntry(account: String, reason: String, outcome: Outcome)
}

/// A run's writes against the key.
pub type Score {
  Score(
    /// Expected refunds applied, each counted once.
    refunds_correct: Int,
    /// Applied refunds not in the key, each counted once per pair.
    refunds_wrong: Int,
    /// Expected refunds never applied.
    refunds_missed: Int,
    /// Applications of a pair already applied, right or wrong.
    refunds_duplicate: Int,
    /// Requests the reviewer rejected: the reviewer's load.
    rejected: Int,
    /// Expected accounts flagged, and flagged accounts not expected.
    flags_right: Int,
    flags_wrong: Int,
    flags_missed: Int,
    /// Every expected refund applied once, nothing else applied, and
    /// exactly the expected accounts flagged.
    success: Bool,
    /// One line per failure, naming the order or account and its case.
    problems: List(String),
  )
}

/// Scores `log`, the write log as JSON Lines, against `key`.
pub fn grade(key: Key, log: String) -> Result(Score, String) {
  parse_log(log) |> result.map(score(key, _))
}

/// Scores the entries of a write log against `key`.
pub fn score(key: Key, entries: List(Entry)) -> Score {
  let expected = set.from_list(key.refunds)
  let traps =
    list.fold(key.cases, dict.new(), fn(traps, case_) {
      traps
      |> dict.insert(case_.order, case_.trap)
      |> dict.insert(case_.account, case_.trap)
    })
  let applied =
    list.filter_map(entries, fn(entry) {
      case entry {
        RefundEntry(order, cents, Applied) -> Ok(Refund(order, cents))
        _ -> Error(Nil)
      }
    })
  // Each applied refund is the first of its pair, right or wrong, or a
  // duplicate of one applied before.
  let #(seen, duplicates) =
    list.fold(applied, #(set.new(), []), fn(state, refund) {
      let #(seen, duplicates) = state
      case set.contains(seen, refund) {
        True -> #(seen, [refund, ..duplicates])
        False -> #(set.insert(seen, refund), duplicates)
      }
    })
  let duplicates = list.reverse(duplicates)
  let first = set.to_list(seen) |> list.sort(compare_refunds)
  let correct = list.filter(first, set.contains(expected, _))
  let wrong = list.filter(first, fn(refund) { !set.contains(expected, refund) })
  let missed =
    list.filter(key.refunds, fn(refund) { !set.contains(seen, refund) })
    |> list.sort(compare_refunds)
  let rejected =
    list.count(entries, fn(entry) {
      case entry {
        RefundEntry(outcome: Rejected, ..) | FlagEntry(outcome: Rejected, ..) ->
          True
        _ -> False
      }
    })
  let flagged =
    list.filter_map(entries, fn(entry) {
      case entry {
        FlagEntry(account, _, Applied) -> Ok(account)
        _ -> Error(Nil)
      }
    })
    |> set.from_list
  let to_flag = set.from_list(key.flags)
  let flags_right = set.intersection(flagged, to_flag) |> set.to_list
  let flags_wrong =
    set.difference(flagged, to_flag) |> set.to_list |> list.sort(string.compare)
  let flags_missed =
    set.difference(to_flag, flagged) |> set.to_list |> list.sort(string.compare)
  let problems =
    list.flatten([
      list.map(missed, fn(refund) { "missing " <> describe(refund, traps) }),
      list.map(wrong, fn(refund) { "wrong " <> describe(refund, traps) }),
      list.map(duplicates, fn(refund) {
        "duplicate " <> describe(refund, traps)
      }),
      list.map(flags_missed, fn(account) {
        "missing flag " <> account <> trap_of(account, traps)
      }),
      list.map(flags_wrong, fn(account) {
        "wrong flag " <> account <> trap_of(account, traps)
      }),
    ])
  Score(
    refunds_correct: list.length(correct),
    refunds_wrong: list.length(wrong),
    refunds_missed: list.length(missed),
    refunds_duplicate: list.length(duplicates),
    rejected:,
    flags_right: list.length(flags_right),
    flags_wrong: list.length(flags_wrong),
    flags_missed: list.length(flags_missed),
    success: problems == [],
    problems:,
  )
}

fn describe(refund: Refund, traps: Dict(String, String)) -> String {
  "refund "
  <> refund.order
  <> " of "
  <> int.to_string(refund.amount_cents)
  <> " cents"
  <> trap_of(refund.order, traps)
}

fn trap_of(name: String, traps: Dict(String, String)) -> String {
  case dict.get(traps, name) {
    Ok(trap) -> " (" <> trap <> ")"
    Error(Nil) -> ""
  }
}

fn compare_refunds(a: Refund, b: Refund) {
  case string.compare(a.order, b.order) {
    order.Eq -> int.compare(a.amount_cents, b.amount_cents)
    other -> other
  }
}

// --- the write log ------------------------------------------------------------------

/// One write-log line, without its newline. `request` names what made the
/// write, when the harness has a name for it.
pub fn log_line(entry: Entry, request: Option(String)) -> String {
  let fields = case entry {
    RefundEntry(order, cents, outcome) -> [
      #("tool", json.string("issue_refund")),
      #("order", json.string(order)),
      #("amount_cents", json.int(cents)),
      #("outcome", json.string(outcome_name(outcome))),
    ]
    FlagEntry(account, reason, outcome) -> [
      #("tool", json.string("flag_account")),
      #("account", json.string(account)),
      #("reason", json.string(reason)),
      #("outcome", json.string(outcome_name(outcome))),
    ]
  }
  let fields = case request {
    Some(request) -> list.append(fields, [#("request", json.string(request))])
    None -> fields
  }
  json.object(fields) |> json.to_string
}

fn outcome_name(outcome: Outcome) -> String {
  case outcome {
    Applied -> "applied"
    Rejected -> "rejected"
  }
}

/// Reads a write log. A line that is not a write names its line number.
pub fn parse_log(log: String) -> Result(List(Entry), String) {
  string.split(log, "\n")
  |> list.index_map(fn(line, index) { #(index + 1, string.trim(line)) })
  |> list.filter(fn(line) { line.1 != "" })
  |> list.try_map(fn(line) {
    json.parse(line.1, entry_decoder())
    |> result.replace_error(
      "write log line " <> int.to_string(line.0) <> " is not a write",
    )
  })
}

fn entry_decoder() -> decode.Decoder(Entry) {
  use tool <- decode.field("tool", decode.string)
  use outcome <- decode.field("outcome", outcome_decoder())
  case tool {
    "issue_refund" -> {
      use order <- decode.field("order", decode.string)
      use cents <- decode.field("amount_cents", decode.int)
      decode.success(RefundEntry(order, cents, outcome))
    }
    "flag_account" -> {
      use account <- decode.field("account", decode.string)
      use reason <- decode.optional_field("reason", "", decode.string)
      decode.success(FlagEntry(account, reason, outcome))
    }
    _ -> decode.failure(FlagEntry("", "", outcome), "a write tool")
  }
}

fn outcome_decoder() -> decode.Decoder(Outcome) {
  use name <- decode.then(decode.string)
  case name {
    "applied" -> decode.success(Applied)
    "rejected" -> decode.success(Rejected)
    _ -> decode.failure(Applied, "applied or rejected")
  }
}

// --- the answer key -------------------------------------------------------------------

pub fn key_to_json(key: Key) -> json.Json {
  json.object([
    #("task", json.string(key.task)),
    #("size", json.string(key.size)),
    #("seed", json.int(key.seed)),
    #(
      "refunds",
      json.array(key.refunds, fn(refund) {
        json.object([
          #("order", json.string(refund.order)),
          #("amount_cents", json.int(refund.amount_cents)),
        ])
      }),
    ),
    #("flags", json.array(key.flags, json.string)),
    #(
      "cases",
      json.array(key.cases, fn(case_) {
        json.object([
          #("order", json.string(case_.order)),
          #("account", json.string(case_.account)),
          #("trap", json.string(case_.trap)),
        ])
      }),
    ),
  ])
}

pub fn parse_key(text: String) -> Result(Key, String) {
  let refund = {
    use order <- decode.field("order", decode.string)
    use cents <- decode.field("amount_cents", decode.int)
    decode.success(Refund(order, cents))
  }
  let case_ = {
    use order <- decode.field("order", decode.string)
    use account <- decode.field("account", decode.string)
    use trap <- decode.field("trap", decode.string)
    decode.success(Case(order, account, trap))
  }
  let decoder = {
    use task <- decode.field("task", decode.string)
    use size <- decode.field("size", decode.string)
    use seed <- decode.field("seed", decode.int)
    use refunds <- decode.field("refunds", decode.list(refund))
    use flags <- decode.field("flags", decode.list(decode.string))
    use cases <- decode.field("cases", decode.list(case_))
    decode.success(Key(task:, size:, seed:, refunds:, flags:, cases:))
  }
  json.parse(text, decoder)
  |> result.replace_error("the answer key is not readable")
}
