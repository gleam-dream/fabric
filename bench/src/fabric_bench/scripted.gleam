//// A scripted model for offline runs: a diligent reader that knows each
//// task. It reads every page in order and keeps what it found on each: in
//// its reply text, or, when it is offered the view tools, in a note before
//// eliding the page. Its answer is built from what it kept, so
//// an arm that loses what the reader kept fails the task's check.
////
//// On the refund desk it reads every workspace file the same way, keeping
//// the facts `fabric_bench/refunds/solve` takes from each, or runs that
//// module's Lua over the workspace in a code arm; then it makes the writes
//// those facts call for, one a turn, until each has a receipt.

import fabric/model.{
  type Message, type Reply, AssistantMessage, FinalAnswer, ToolRequest,
  ToolResultMessage,
}
import fabric/view
import fabric_bench/arm
import fabric_bench/refunds/solve.{type Write, FlagAccount, IssueRefund}
import fabric_bench/task
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set
import gleam/string

/// The scripted model.
pub fn model() -> model.Model {
  model.new(reply)
}

/// A model that makes `writes` through the refund desk, one a turn, as the
/// scripted model does once it has read the workspace, then answers. The
/// recovery test runs it.
pub fn writer(writes: List(Write)) -> model.Model {
  model.new(fn(request: model.Request) {
    let usage =
      Some(model.Usage(
        input_tokens: arm.estimate(request.messages),
        output_tokens: 40,
        thought_tokens: None,
        cache_read_tokens: None,
        cache_write_tokens: None,
      ))
    write_phase(Step(request:, usage:, view: False), writes)
  })
}

fn reply(request: model.Request) -> Result(Reply, model.ModelError) {
  let has = fn(name) { list.any(request.tools, fn(spec) { spec.name == name }) }
  let usage =
    Some(model.Usage(
      input_tokens: arm.estimate(request.messages),
      output_tokens: 40,
      thought_tokens: None,
      cache_read_tokens: None,
      cache_write_tokens: None,
    ))
  // A view's request carries status lines: the last message, and the
  // recorded line before each earlier reply. The scripted model reads the
  // view without them.
  let request = case has(view.note_tool) {
    True ->
      model.Request(
        ..request,
        messages: list.filter(request.messages, fn(message) {
          case message {
            model.StatusLine(_) -> False
            _ -> True
          }
        }),
      )
    False -> request
  }
  let step = Step(request:, usage:, view: has(view.note_tool))
  // The lua tool's description names the reads its code may call.
  let code = fn(name) {
    list.any(request.tools, fn(spec) {
      spec.name == "lua" && string.contains(spec.description, "tools." <> name)
    })
  }
  case has("issue_refund"), has("lua") {
    True, True -> refunds_in_code(step)
    True, False -> refunds_by_hand(step)
    False, _ -> answer_task(step, has, code)
  }
}

fn answer_task(
  step: Step,
  has: fn(String) -> Bool,
  code: fn(String) -> Bool,
) -> Result(Reply, model.ModelError) {
  case code("get_orders"), code("get_ledger_page"), code("get_logs") {
    True, _, _ -> in_code(step, lua_lookup)
    _, True, _ -> in_code(step, lua_ledger())
    _, _, True -> in_code(step, lua_logs)
    _, _, _ -> by_hand(step, has)
  }
}

fn by_hand(step: Step, has: fn(String) -> Bool) {
  let usage = step.usage
  case has("get_orders"), has("get_ledger_page"), has("get_logs"), has("lua") {
    True, _, _, _ -> lookup(step)
    _, True, _, _ -> reader(step, ledger_reader())
    _, _, True, _ -> reader(step, logs_reader())
    _, _, _, True -> sales(step)
    _, _, _, _ -> Ok(FinalAnswer("no task matches these tools", usage))
  }
}

type Step {
  Step(request: model.Request, usage: option.Option(model.Usage), view: Bool)
}

fn turn_id(step: Step, kind: String) -> String {
  kind <> int.to_string(step.request.turn)
}

fn calls(step: Step, text: String, calls: List(model.ToolCall)) {
  Ok(ToolRequest(model.AssistantTurn(text, calls, None), step.usage))
}

fn results(messages: List(Message)) -> List(String) {
  list.filter_map(messages, fn(message) {
    case message {
      ToolResultMessage(_, content, _) -> Ok(content)
      _ -> Error(Nil)
    }
  })
}

// --- lookup and sales: one call, then the answer ---------------------------------

fn lookup(step: Step) {
  case results(step.request.messages) {
    [] ->
      calls(step, "", [
        model.tool_call(
          id: turn_id(step, "o"),
          name: "get_orders",
          arguments_json: "{\"customer\":\"C-17\"}",
        ),
      ])
    _ -> Ok(FinalAnswer("475.75", step.usage))
  }
}

const lua_totals =
  "local totals = {}
for line in fs.read('sales.csv'):gmatch('[^\\n]+') do
  local id, region, item, cents = line:match('^(%d+),([^,]+),([^,]+),(%d+)$')
  if region then totals[region] = (totals[region] or 0) + tonumber(cents) end
end
local out = {}
for region, cents in pairs(totals) do
  out[#out + 1] = string.format('%s: %d.%02d', region, cents // 100, cents % 100)
end
table.sort(out)
return table.concat(out, '\\n')"

fn sales(step: Step) {
  case results(step.request.messages) {
    [] ->
      calls(step, "", [
        model.tool_call(
          id: turn_id(step, "l"),
          name: "lua",
          arguments_json: json.to_string(
            json.object([#("source", json.string(lua_totals))]),
          ),
        ),
      ])
    found -> {
      let lines =
        list.last(found)
        |> result.unwrap("")
        |> plain
        |> string.split("\n")
        |> list.filter(fn(line) {
          list.any(task.regions, fn(region) {
            string.starts_with(line, region <> ": ")
          })
        })
      Ok(FinalAnswer(string.join(lines, "\n"), step.usage))
    }
  }
}

// --- code: one lua call that calls the reads, then its output as the answer -------

fn in_code(step: Step, source: String) {
  case results(step.request.messages) {
    [] ->
      calls(step, "", [
        model.tool_call(
          id: turn_id(step, "l"),
          name: "lua",
          arguments_json: json.to_string(
            json.object([#("source", json.string(source))]),
          ),
        ),
      ])
    found -> {
      let lines =
        list.last(found)
        |> result.unwrap("")
        |> plain
        |> string.split("\n")
        |> list.filter(fn(line) {
          line != "" && !string.starts_with(line, "--")
        })
      Ok(FinalAnswer(string.join(lines, "\n"), step.usage))
    }
  }
}

const lua_lookup =
  "local orders = tools.get_orders{customer = 'C-17'}
local total = 0
for cents in orders:gmatch('\"cents\":(%d+)') do total = total + math.tointeger(tonumber(cents)) end
return string.format('%d.%02d', total // 100, total % 100)"

fn lua_ledger() -> String {
  "local calls = {}
for page = 1, " <> int.to_string(task.ledger_pages) <> " do calls[#calls + 1] = {'get_ledger_page', {page = page}} end
local found = {}
for _, text in ipairs(tools.all(calls)) do
  for id, requester, approver in text:gmatch('\"id\":\"(INV%-%d+)\",\"vendor\":\"[^\"]*\",\"requested_by\":\"([^\"]*)\",\"approved_by\":\"([^\"]*)\"') do
    if requester == approver then found[#found + 1] = id end
  end
end
return table.concat(found, ', ')"
}

const lua_logs =
  "local calls, services = {}, {}
for _, service in ipairs({'gateway', 'orders', 'billing'}) do
  for hour = 1, 6 do
    calls[#calls + 1] = {'get_logs', {service = service, hour = hour}}
    services[#services + 1] = service
  end
end
local seen = {}
for i, text in ipairs(tools.all(calls)) do
  for trace in text:gmatch('ERROR %a+ trace=(tr%-%w+)') do
    seen[trace] = seen[trace] or {}
    seen[trace][services[i]] = true
  end
end
local out = {}
for trace, found in pairs(seen) do
  if found.gateway and found.orders and found.billing then out[#out + 1] = trace end
end
return table.concat(out, ', ')"

// --- ledger and logs: read every page, keep findings, answer -----------------------

type Reader {
  Reader(
    tool: String,
    /// The arguments of every page call, in reading order.
    pages: List(String),
    /// What a page shows that the answer needs.
    findings: fn(String) -> List(String),
    /// The answer from every page's findings.
    answer: fn(List(String)) -> String,
  )
}

fn ledger_reader() -> Reader {
  Reader(
    tool: "get_ledger_page",
    pages: list.map(int_range(1, task.ledger_pages), fn(page) {
      "{\"page\":" <> int.to_string(page) <> "}"
    }),
    findings: self_approved,
    answer: string.join(_, ", "),
  )
}

fn logs_reader() -> Reader {
  Reader(
    tool: "get_logs",
    pages: list.flat_map(task.services, fn(service) {
      list.map(int_range(1, task.log_hours), fn(hour) {
        "{\"service\":\""
        <> service
        <> "\",\"hour\":"
        <> int.to_string(hour)
        <> "}"
      })
    }),
    findings: failed_traces,
    answer: in_every_service,
  )
}

const findings_prefix = "findings: "

fn reader(step: Step, reader: Reader) {
  let messages = step.request.messages
  let page_calls =
    list.flat_map(messages, fn(message) {
      case message {
        AssistantMessage(turn) ->
          list.filter(turn.calls, fn(call) { call.name == reader.tool })
        _ -> []
      }
    })
  let next =
    list.drop(reader.pages, list.length(page_calls))
    |> list.first
    |> result.map(fn(arguments) {
      model.tool_call(
        id: turn_id(step, "p"),
        name: reader.tool,
        arguments_json: arguments,
      )
    })
  let page_ids = list.map(page_calls, fn(call) { call.id })
  case list.last(messages) {
    Ok(ToolResultMessage(id, content, [])) ->
      case list.contains(page_ids, id) {
        True -> {
          let found = reader.findings(plain(content))
          let kept = string.join(found, ",")
          case next, step.view {
            Error(Nil), _ ->
              Ok(FinalAnswer(
                reader.answer(list.append(kept_findings(messages), found)),
                step.usage,
              ))
            Ok(next), False -> calls(step, findings_prefix <> kept, [next])
            Ok(next), True ->
              calls(step, "", [
                model.tool_call(
                  id: turn_id(step, "n"),
                  name: view.note_tool,
                  arguments_json: json.to_string(
                    json.object([
                      #("text", json.string(findings_prefix <> kept)),
                    ]),
                  ),
                ),
                model.tool_call(
                  id: turn_id(step, "e"),
                  name: view.elide_tool,
                  arguments_json: json.to_string(
                    json.object([
                      #("handles", json.array([handle(content)], json.string)),
                    ]),
                  ),
                ),
                next,
              ])
          }
        }
        False -> first_or_next(step, next)
      }
    _ -> first_or_next(step, next)
  }
}

fn first_or_next(step: Step, next: Result(model.ToolCall, Nil)) {
  case next {
    Ok(next) -> calls(step, "", [next])
    Error(Nil) -> Ok(FinalAnswer("", step.usage))
  }
}

/// The findings the reader kept on earlier turns: in its reply text, or in
/// the notes it asked the view to keep.
fn kept_findings(messages: List(Message)) -> List(String) {
  list.flat_map(messages, fn(message) {
    case message {
      AssistantMessage(turn) -> [
        turn.text,
        ..list.filter_map(turn.calls, fn(call) {
          case call.name == view.note_tool {
            True ->
              json.parse(call.arguments_json, {
                use text <- decode.field("text", decode.string)
                decode.success(text)
              })
              |> result.replace_error(Nil)
            False -> Error(Nil)
          }
        })
      ]
      _ -> []
    }
  })
  |> list.filter_map(fn(text) {
    case string.starts_with(text, findings_prefix) {
      True -> Ok(string.drop_start(text, string.length(findings_prefix)))
      False -> Error(Nil)
    }
  })
  |> list.flat_map(string.split(_, ","))
  |> list.filter(fn(item) { item != "" })
}

/// The handle of a result from its view label, like `x3.1` in
/// `[x3 ≈4k tokens · x3.1 ≈4k tokens]` or `[x3.3 ≈4k tokens]`.
fn handle(content: String) -> String {
  case string.starts_with(content, "[x"), string.split_once(content, "]") {
    True, Ok(#(label, _)) ->
      string.split(label, " · ")
      |> list.last
      |> result.unwrap("")
      |> string.replace("[", "")
      |> string.split(" ")
      |> list.first
      |> result.unwrap("x1.1")
    _, _ -> "x1.1"
  }
}

/// A tool result's text, without the view's label line before it.
fn plain(content: String) -> String {
  case string.starts_with(content, "[x"), string.split_once(content, "\n") {
    True, Ok(#(_, text)) -> text
    _, _ -> content
  }
}

/// The self-approved invoices of a ledger page.
fn self_approved(page: String) -> List(String) {
  string.split(page, "{\"id\":\"")
  |> list.drop(1)
  |> list.filter_map(fn(chunk) {
    let field = fn(name) {
      case string.split_once(chunk, "\"" <> name <> "\":\"") {
        Ok(#(_, rest)) ->
          string.split_once(rest, "\"") |> result.map(fn(pair) { pair.0 })
        Error(Nil) -> Error(Nil)
      }
    }
    case string.split_once(chunk, "\""), field("requested_by") {
      Ok(#(id, _)), Ok(requester) ->
        case field("approved_by") {
          Ok(approver) if approver == requester -> Ok(id)
          _ -> Error(Nil)
        }
      _, _ -> Error(Nil)
    }
  })
}

/// `service:trace` for every ERROR line of a log page.
fn failed_traces(page: String) -> List(String) {
  string.split(page, "\n")
  |> list.filter_map(fn(line) {
    case string.split(line, " ") {
      [_, "ERROR", service, "trace=" <> trace, ..] ->
        Ok(service <> ":" <> trace)
      _ -> Error(Nil)
    }
  })
}

/// The traces with an ERROR in every service.
fn in_every_service(found: List(String)) -> String {
  list.fold(found, dict.new(), fn(seen, item) {
    case string.split_once(item, ":") {
      Ok(#(service, trace)) ->
        dict.upsert(seen, trace, fn(services) {
          set.insert(option.unwrap(services, set.new()), service)
        })
      Error(Nil) -> seen
    }
  })
  |> dict.filter(fn(_, services) {
    set.size(services) == list.length(task.services)
  })
  |> dict.keys
  |> string.join(", ")
}

// --- the refund desk: read, then write -----------------------------------------------

/// Lists the workspace, reads each file in order keeping its facts, then
/// makes the writes the kept facts call for.
fn refunds_by_hand(step: Step) -> Result(Reply, model.ModelError) {
  let messages = step.request.messages
  let made = assistant_calls(messages)
  let listing =
    list.find(made, fn(call) { call.name == "list_files" })
    |> result.try(fn(call) { result_of(messages, call.id) })
  case listing {
    Error(Nil) ->
      calls(step, "", [
        model.tool_call(
          id: turn_id(step, "ls"),
          name: "list_files",
          arguments_json: "{\"prefix\":\"\"}",
        ),
      ])
    Ok(listing) -> {
      let paths =
        plain(listing)
        |> string.split("\n")
        |> list.filter_map(fn(line) {
          case string.split(line, " ") {
            [path, ..] if path != "" -> Ok(path)
            _ -> Error(Nil)
          }
        })
      let reads =
        list.filter_map(made, fn(call) {
          case call.name {
            "read_file" ->
              json.parse(call.arguments_json, {
                use path <- decode.field("path", decode.string)
                decode.success(#(call.id, path))
              })
              |> result.replace_error(Nil)
            _ -> Error(Nil)
          }
        })
      let next =
        list.drop(paths, list.length(reads))
        |> list.first
        |> result.map(fn(path) {
          model.tool_call(
            id: turn_id(step, "r"),
            name: "read_file",
            arguments_json: json.to_string(
              json.object([#("path", json.string(path))]),
            ),
          )
        })
      // The file just read, if the last message is its content.
      let just_read = case list.last(messages) {
        Ok(ToolResultMessage(id, content, [])) ->
          list.key_find(reads, id)
          |> result.map(fn(path) { #(path, content) })
        _ -> Error(Nil)
      }
      case just_read, next {
        // Keep the file's facts, and read on or start writing.
        Ok(#(path, content)), _ -> {
          let found = solve.facts(path, plain(content))
          let kept = findings_prefix <> string.join(found, ",")
          let writes = solve.decide(list.append(kept_findings(messages), found))
          let then = case next {
            Ok(next) -> [next]
            Error(Nil) -> list.take(next_write(step, writes), 1)
          }
          case step.view {
            False -> calls(step, kept, then)
            True ->
              calls(step, "", [
                model.tool_call(
                  id: turn_id(step, "n"),
                  name: view.note_tool,
                  arguments_json: json.to_string(
                    json.object([#("text", json.string(kept))]),
                  ),
                ),
                model.tool_call(
                  id: turn_id(step, "e"),
                  name: view.elide_tool,
                  arguments_json: json.to_string(
                    json.object([
                      #("handles", json.array([handle(content)], json.string)),
                    ]),
                  ),
                ),
                ..then
              ])
          }
        }
        Error(Nil), Ok(next) -> calls(step, "", [next])
        Error(Nil), Error(Nil) ->
          write_phase(step, solve.decide(kept_findings(messages)))
      }
    }
  }
}

/// Runs the desk's Lua over the workspace, then makes the writes it
/// printed.
fn refunds_in_code(step: Step) -> Result(Reply, model.ModelError) {
  let messages = step.request.messages
  let lua_result =
    assistant_calls(messages)
    |> list.find(fn(call) { call.name == "lua" })
    |> result.try(fn(call) { result_of(messages, call.id) })
  case lua_result {
    Error(Nil) ->
      calls(step, "", [
        model.tool_call(
          id: turn_id(step, "l"),
          name: "lua",
          arguments_json: json.to_string(
            json.object([#("source", json.string(solve.lua))]),
          ),
        ),
      ])
    Ok(output) -> write_phase(step, solve.parse_writes(plain(output)))
  }
}

/// The next write of `writes` without a receipt, or the final answer.
fn write_phase(
  step: Step,
  writes: List(Write),
) -> Result(Reply, model.ModelError) {
  case next_write(step, writes) {
    [next, ..] -> calls(step, "", [next])
    [] -> {
      let refunds =
        list.count(writes, fn(write) {
          case write {
            IssueRefund(..) -> True
            FlagAccount(..) -> False
          }
        })
      Ok(FinalAnswer(
        "issued "
          <> int.to_string(refunds)
          <> " refunds and flagged "
          <> int.to_string(list.length(writes) - refunds)
          <> " accounts",
        step.usage,
      ))
    }
  }
}

/// The call for the first of `writes` that has neither a receipt nor a
/// rejection, if any. A write whose result says it was not made, as a
/// reconciliation after a lost runner may, is made again.
fn next_write(step: Step, writes: List(Write)) -> List(model.ToolCall) {
  let messages = step.request.messages
  let settled =
    assistant_calls(messages)
    |> list.filter_map(fn(call) {
      use write <- result.try(write_of(call))
      use content <- result.try(result_of(messages, call.id))
      case
        string.contains(content, "RX-")
        || string.contains(content, "FL-")
        || string.contains(content, "rejected")
      {
        True -> Ok(write)
        False -> Error(Nil)
      }
    })
  list.filter(writes, fn(write) { !list.contains(settled, write) })
  |> list.take(1)
  |> list.map(fn(write) {
    case write {
      IssueRefund(order, cents) ->
        model.tool_call(
          id: turn_id(step, "w"),
          name: "issue_refund",
          arguments_json: json.to_string(
            json.object([
              #("order", json.string(order)),
              #("amount_cents", json.int(cents)),
            ]),
          ),
        )
      FlagAccount(account, reason) ->
        model.tool_call(
          id: turn_id(step, "w"),
          name: "flag_account",
          arguments_json: json.to_string(
            json.object([
              #("account", json.string(account)),
              #("reason", json.string(reason)),
            ]),
          ),
        )
    }
  })
}

fn write_of(call: model.ToolCall) -> Result(Write, Nil) {
  case call.name {
    "issue_refund" ->
      json.parse(call.arguments_json, {
        use order <- decode.field("order", decode.string)
        use cents <- decode.field("amount_cents", decode.int)
        decode.success(IssueRefund(order, cents))
      })
      |> result.replace_error(Nil)
    "flag_account" ->
      json.parse(call.arguments_json, {
        use account <- decode.field("account", decode.string)
        use reason <- decode.field("reason", decode.string)
        decode.success(FlagAccount(account, reason))
      })
      |> result.replace_error(Nil)
    _ -> Error(Nil)
  }
}

/// Every call of the model's earlier turns, oldest first.
fn assistant_calls(messages: List(Message)) -> List(model.ToolCall) {
  list.flat_map(messages, fn(message) {
    case message {
      AssistantMessage(turn) -> turn.calls
      _ -> []
    }
  })
}

/// The content of the result of the call `id`, if it has one.
fn result_of(messages: List(Message), id: String) -> Result(String, Nil) {
  list.find_map(messages, fn(message) {
    case message {
      ToolResultMessage(result_id, content, []) if result_id == id -> Ok(content)
      _ -> Error(Nil)
    }
  })
}

fn int_range(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..int_range(from + 1, to)]
  }
}
