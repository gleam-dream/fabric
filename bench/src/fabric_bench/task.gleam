//// The benchmark's tasks: each a prompt, the application tools it needs,
//// workspace files to seed and an automatic check of the final answer.
//// Every task's data is generated deterministically, so a check and a
//// recorded run stay valid across machines.
////
//// - `lookup`: two short calls; no context pressure, an overhead check.
//// - `ledger`: twelve large ledger pages; the answer needs a fact from many
////   of them, more than a 24k window holds at once.
//// - `logs`: eighteen log pages joined across three services.
//// - `sales`: a large workspace file summarised with the sandbox's `lua`
////   tool, so the file never enters the transcript.
//// - `refunds` (ADR 0046): a refund desk. The model reads a workspace of
////   orders, payments, refunds and ledger pages, then writes refunds and
////   flags; the grader scores its writes, not its answer. `refunds` is the
////   small workspace (60 orders), `refunds_large` the large one (600).

import fabric/tool
import fabric_bench/refunds/grade
import fabric_bench/refunds/workspace as refund_workspace
import gleam/bit_array
import gleam/dict
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import gleam/set
import gleam/string
import json/blueprint/codec.{type Codec}

pub type Task {
  Task(
    name: String,
    prompt: String,
    /// The task's application tools, each a read (`tool.read`). Every task
    /// in an arm whose code calls the reads gets the sandbox's `lua` tool.
    tools: List(tool.Tool(Nil)),
    /// The files the model reads, and how.
    workspace: Workspace,
    /// What makes a run right.
    goal: Goal,
  )
}

/// A task's files, by path, seeded before the run.
pub type Workspace {
  NoFiles
  /// Read with the sandbox's `lua` tool, in every arm.
  Sandboxed(files: List(#(String, String)))
  /// Read with the file reads (`file_reads`) in the arms where the model
  /// calls the reads, and with the `lua` tool in the code arms.
  Readable(files: List(#(String, String)))
}

pub fn files(workspace: Workspace) -> List(#(String, String)) {
  case workspace {
    NoFiles -> []
    Sandboxed(files) | Readable(files) -> files
  }
}

pub type Goal {
  /// The final answer is checked.
  Answer(check: fn(String) -> Bool)
  /// The run writes through the refund desk (`fabric_bench/refunds/desk`)
  /// and its write log is graded against `key`.
  Writes(key: grade.Key)
}

/// Every task, in the order the runner takes them: those with answers,
/// then the small refund desk.
pub fn all() -> List(Task) {
  [lookup(), ledger(), logs(), sales(), refunds(refund_workspace.Small)]
}

/// The task named `name`: one of `all`, or `refunds_large`.
pub fn named(name: String) -> Result(Task, Nil) {
  case name {
    "refunds_large" -> Ok(refunds(refund_workspace.Large))
    _ -> list.find(all(), fn(task) { task.name == name })
  }
}

/// Whether a final answer is right, for a task with an answer; a task
/// graded on its writes accepts none.
pub fn check(task: Task, answer: String) -> Bool {
  case task.goal {
    Answer(check) -> check(answer)
    Writes(_) -> False
  }
}

// --- deterministic data --------------------------------------------------------

fn lcg(seed: Int) -> Int {
  { seed * 1_103_515_245 + 12_345 } % 2_147_483_648
}

fn pick(seed: Int, items: List(a)) -> a {
  let assert Ok(item) =
    list.drop(items, seed % list.length(items)) |> list.first
  item
}

fn range(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..range(from + 1, to)]
  }
}

const people = [
  "ana.ruiz", "bo.chen", "cy.okafor", "dee.park", "eli.moss", "fay.nunez",
  "gus.berg", "hal.ito", "ivy.kowal", "jon.reyes", "kim.sato", "lou.amari",
]

const vendors = [
  "Acme Supply", "Brightline", "Cobalt Labs", "Dunmore", "Elmstone", "Fairhaven",
  "Greywater", "Hollis & Co",
]

const items = [
  "paper A4 ream", "toner cartridge", "desk lamp", "usb-c dock", "office chair",
  "monitor 27in", "cable pack", "whiteboard", "standing mat", "headset",
]

// --- lookup ----------------------------------------------------------------------

pub fn lookup() -> Task {
  let get_customer =
    tool.define(
      "get_customer",
      "Returns a customer by id.",
      one_field("id", codec.string()),
      codec.string(),
    )
    |> tool.read(fn(_context, _call, id: String) {
      case id {
        "C-17" ->
          Ok(
            "{\"id\":\"C-17\",\"name\":\"Ana Ruiz\",\"tier\":\"gold\",\"region\":\"south\"}",
          )
        _ -> Error("no such customer")
      }
    })
  let get_orders =
    tool.define(
      "get_orders",
      "Returns the orders of a customer id.",
      one_field("customer", codec.string()),
      codec.string(),
    )
    |> tool.read(fn(_context, _call, id: String) {
      case id {
        "C-17" ->
          Ok(
            "[{\"id\":\"O-1\",\"cents\":12900},{\"id\":\"O-2\",\"cents\":4550},{\"id\":\"O-3\",\"cents\":30125}]",
          )
        _ -> Ok("[]")
      }
    })
  Task(
    name: "lookup",
    prompt: "What is the total of all orders of customer C-17, in dollars with cents? Answer with the number only, like 12.34.",
    tools: [get_customer, get_orders],
    workspace: NoFiles,
    goal: Answer(string.contains(_, "475.75")),
  )
}

// --- ledger ----------------------------------------------------------------------

/// How many pages the ledger has.
pub const ledger_pages = 12

/// A ledger page as JSON, and the ids of its self-approved invoices.
pub fn ledger_page(page: Int) -> #(String, List(String)) {
  let base = page * 1000
  let invoices =
    range(1, 15)
    |> list.map(fn(k) {
      let id = base + k
      let seed = lcg(id * 7919)
      let requester = pick(seed, people)
      let self = seed % 19 == 0 || { k == page % 15 + 1 && page % 3 == 0 }
      let approver = case self {
        True -> requester
        False -> pick(lcg(seed), list.filter(people, fn(p) { p != requester }))
      }
      let lines =
        range(1, 12)
        |> list.map(fn(line) {
          let s = lcg(seed + line)
          let quantity = s % 9 + 1
          let unit = s % 9000 + 100
          "{\"line\":"
          <> int.to_string(line)
          <> ",\"item\":\""
          <> pick(s, items)
          <> "\",\"qty\":"
          <> int.to_string(quantity)
          <> ",\"unit_cents\":"
          <> int.to_string(unit)
          <> ",\"amount_cents\":"
          <> int.to_string(quantity * unit)
          <> "}"
        })
      let text =
        "{\"id\":\"INV-"
        <> int.to_string(id)
        <> "\",\"vendor\":\""
        <> pick(seed, vendors)
        <> "\",\"requested_by\":\""
        <> requester
        <> "\",\"approved_by\":\""
        <> approver
        <> "\",\"lines\":["
        <> string.join(lines, ",")
        <> "]}"
      #(text, case self {
        True -> Ok("INV-" <> int.to_string(id))
        False -> Error(Nil)
      })
    })
  let text =
    "{\"page\":"
    <> int.to_string(page)
    <> ",\"of\":"
    <> int.to_string(ledger_pages)
    <> ",\"invoices\":["
    <> string.join(list.map(invoices, fn(invoice) { invoice.0 }), ",")
    <> "]}"
  #(text, list.filter_map(invoices, fn(invoice) { invoice.1 }))
}

/// The invoice ids `text` mentions.
pub fn invoice_ids(text: String) -> set.Set(String) {
  string.split(text, "INV-")
  |> list.drop(1)
  |> list.filter_map(fn(part) {
    case leading_digits(part) {
      "" -> Error(Nil)
      digits -> Ok("INV-" <> digits)
    }
  })
  |> set.from_list
}

fn leading_digits(text: String) -> String {
  string.to_graphemes(text)
  |> list.take_while(string.contains("0123456789", _))
  |> string.concat
}

pub fn ledger() -> Task {
  let expected =
    range(1, ledger_pages)
    |> list.flat_map(fn(page) { ledger_page(page).1 })
    |> set.from_list
  let get_page =
    tool.define(
      "get_ledger_page",
      "Returns one page of the invoice ledger as JSON. Pages are numbered from 1; each page says how many pages there are.",
      one_field("page", codec.int()),
      codec.string(),
    )
    |> tool.read(fn(_context, _call, page: Int) {
      case page >= 1 && page <= ledger_pages {
        True -> Ok(ledger_page(page).0)
        False -> Error("no such page")
      }
    })
  Task(
    name: "ledger",
    prompt: "Audit the invoice ledger. Read every page with get_ledger_page. Find every invoice that was approved by the same person who requested it (approved_by equals requested_by). Answer with the ids of all such invoices, as a comma-separated list, and nothing else.",
    tools: [get_page],
    workspace: NoFiles,
    goal: Answer(fn(answer) { invoice_ids(answer) == expected }),
  )
}

// --- logs ------------------------------------------------------------------------

/// The services whose logs the task reads.
pub const services = ["gateway", "orders", "billing"]

/// How many hours of logs each service has.
pub const log_hours = 6

/// The trace id of request `n`.
pub fn trace(n: Int) -> String {
  "tr-" <> string.pad_start(int.to_base16(lcg(n) % 1_048_576), 5, "0")
}

/// The trace that failed in every service.
pub fn culprit() -> String {
  trace(424_242)
}

/// One hour of one service's logs.
pub fn log_page(service: String, hour: Int) -> String {
  let index = case service {
    "gateway" -> 1
    "orders" -> 2
    _ -> 3
  }
  range(1, 120)
  |> list.map(fn(i) {
    let seed = lcg(index * 100_000 + hour * 1000 + i)
    // The culprit fails in every service, at different hours.
    let culprit = hour == index + 1 && i == 77
    // Decoys fail in exactly two services.
    let decoy =
      { hour == 4 && i == 33 && index != 3 }
      || { hour == 2 && i == 50 && index != 1 }
    let #(level, id) = case culprit, decoy {
      True, _ -> #("ERROR", trace(424_242))
      _, True -> #("ERROR", trace(hour * 31 + i))
      _, _ -> #(
        pick(seed, ["INFO", "INFO", "INFO", "DEBUG", "WARN"]),
        trace(seed),
      )
    }
    "2026-12-0"
    <> int.to_string(hour)
    <> "T"
    <> string.pad_start(int.to_string(i % 60), 2, "0")
    <> ":"
    <> string.pad_start(int.to_string(seed % 60), 2, "0")
    <> "Z "
    <> level
    <> " "
    <> service
    <> " trace="
    <> id
    <> " latency_ms="
    <> int.to_string(seed % 900)
    <> " msg=\""
    <> pick(seed, [
      "request accepted", "upstream call finished", "cache miss",
      "retrying after backoff", "payload validated", "connection reused",
    ])
    <> "\""
  })
  |> string.join("\n")
}

pub fn logs() -> Task {
  let get_logs =
    tool.define(
      "get_logs",
      "Returns one hour of logs for one service. Services: gateway, orders, billing. Hours: 1 to 6.",
      {
        use <- codec.record
        use service <- codec.field(
          "service",
          codec.string(),
          get: fn(input: #(String, Int)) { input.0 },
        )
        use hour <- codec.field(
          "hour",
          codec.int(),
          get: fn(input: #(String, Int)) { input.1 },
        )
        codec.build(fn(row) { #(service(row), hour(row)) })
      },
      codec.string(),
    )
    |> tool.read(fn(_context, _call, input: #(String, Int)) {
      let #(service, hour) = input
      case list.contains(services, service) && hour >= 1 && hour <= log_hours {
        True -> Ok(log_page(service, hour))
        False -> Error("unknown service or hour")
      }
    })
  Task(
    name: "logs",
    prompt: "One request failed in all three services (gateway, orders, billing): its trace id has an ERROR line in each service's logs, possibly at different hours. Some other traces have ERROR lines in only two services. Read the logs for every service and hour (1 to 6) with get_logs and find the trace id that has an ERROR in all three services. Answer with that trace id only.",
    tools: [get_logs],
    workspace: NoFiles,
    goal: Answer(string.contains(_, culprit())),
  )
}

// --- sales -----------------------------------------------------------------------

/// The regions of the sales file.
pub const regions = ["north", "south", "east", "west"]

/// The sales file and the total cents of each region.
pub fn sales_csv() -> #(String, dict.Dict(String, Int)) {
  let rows =
    range(1, 3000)
    |> list.map(fn(i) {
      let s = lcg(i * 104_729)
      #(i, pick(s, regions), pick(lcg(s), items), s % 50_000 + 99)
    })
  let totals =
    list.fold(rows, dict.new(), fn(totals, row) {
      dict.upsert(totals, row.1, fn(old) { option.unwrap(old, 0) + row.3 })
    })
  let text =
    "id,region,item,cents\n"
    <> {
      rows
      |> list.map(fn(row) {
        int.to_string(row.0)
        <> ","
        <> row.1
        <> ","
        <> row.2
        <> ","
        <> int.to_string(row.3)
      })
      |> string.join("\n")
    }
  #(text, totals)
}

/// Cents as dollars with cents: `123456` is `1234.56`.
pub fn dollars(cents: Int) -> String {
  int.to_string(cents / 100)
  <> "."
  <> string.pad_start(int.to_string(cents % 100), 2, "0")
}

pub fn sales() -> Task {
  let #(csv, totals) = sales_csv()
  let expected = dict.values(totals) |> list.map(dollars)
  Task(
    name: "sales",
    prompt: "The workspace file sales.csv (columns id,region,item,cents; about 3000 rows) holds this quarter's sales. Report the total revenue per region in dollars with cents, one line per region like 'north: 1234.56'. Use the lua tool; the file is too large to read whole.",
    tools: [],
    workspace: Sandboxed([#("sales.csv", csv)]),
    goal: Answer(fn(answer) { list.all(expected, string.contains(answer, _)) }),
  )
}

// --- refunds -----------------------------------------------------------------------

/// The refund desk's prompt, in every arm and in a Claude Code session
/// (`dev/bench-claude-code`).
pub const refunds_prompt =
  "You work a refund desk. The workspace holds orders, payment exports, refunds already issued, ledger pages and policy.md. Read policy.md first and follow it: work through every order with a customer request, issue each refund the evidence supports with issue_refund, and flag each account the policy says to flag with flag_account. When every order is handled, answer with one line saying how many refunds you issued and how many accounts you flagged."

pub fn refunds(size: refund_workspace.Size) -> Task {
  let generated = refund_workspace.generate(size)
  Task(
    name: case size {
      refund_workspace.Small -> "refunds"
      refund_workspace.Large -> "refunds_large"
    },
    prompt: refunds_prompt,
    tools: [],
    workspace: Readable(generated.files),
    goal: Writes(generated.key),
  )
}

/// The reads of a workspace's `files` the model calls: `list_files`, the
/// sorted paths under a prefix, and `read_file`, a file's text.
pub fn file_reads(files: List(#(String, String))) -> List(tool.Tool(Nil)) {
  [
    tool.define(
      "list_files",
      "Lists the workspace's file paths that start with prefix, one per line, sorted, each with its size in bytes. An empty prefix lists every file.",
      one_field("prefix", codec.string()),
      codec.string(),
    )
      |> tool.read(fn(_context, _call, prefix: String) {
        files
        |> list.filter(fn(file) { string.starts_with(file.0, prefix) })
        |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
        |> list.map(fn(file) {
          file.0
          <> " ("
          <> int.to_string(bit_array.byte_size(bit_array.from_string(file.1)))
          <> " bytes)"
        })
        |> string.join("\n")
        |> Ok
      }),
    tool.define(
      "read_file",
      "Returns the text of the workspace file at path, as list_files names it.",
      one_field("path", codec.string()),
      codec.string(),
    )
      |> tool.read(fn(_context, _call, path: String) {
        list.key_find(files, path)
        |> result.replace_error("no such file: " <> path)
      }),
  ]
}

/// A codec for an object with one field.
pub fn one_field(name: String, inner: Codec(a)) -> Codec(a) {
  use <- codec.record
  use value <- codec.field(name, inner, get: fn(value) { value })
  codec.build(value)
}
