//// What the scripted model knows of the refund desk: the facts it keeps
//// from each workspace file it reads (`facts`), the writes those facts
//// call for under `policy.md` (`decide`), and the same rules as the Lua a
//// code arm runs over the whole workspace (`lua`). Both read the files as
//// the model is given them, so a reader that loses what it kept writes the
//// wrong refunds.

import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/set
import gleam/string

/// A write the desk owes.
pub type Write {
  IssueRefund(order: String, amount_cents: Int)
  FlagAccount(account: String, reason: String)
}

/// The reason the scripted model gives when it flags an account.
pub const flag_reason = "risk note in the ledger"

/// The facts the answer needs from the file at `path`, one per string:
///
/// - `ask <order> <account> <in-window 1|0> <owed cents>`: an order with a
///   request, owed what its lines and its late shipping call for;
/// - `extra <order> <cents>`: a second capture of an order for the same
///   amount;
/// - `chargeback <order>`: an open chargeback;
/// - `paid <order> <cents>`: a refund already issued;
/// - `risk <account>`: a risk note.
pub fn facts(path: String, content: String) -> List(String) {
  case path {
    "orders/" <> _ -> order_facts(content)
    "payments/" <> _ -> payment_facts(content)
    "refunds.csv" ->
      csv_rows(content)
      |> list.filter_map(fn(row) {
        case row {
          [_, order, _, _, amount, ..] ->
            cents(amount)
            |> result.map(fn(cents) {
              "paid " <> order <> " " <> int.to_string(cents)
            })
          _ -> Error(Nil)
        }
      })
    "ledger/" <> _ ->
      string.split(content, "\n")
      |> list.filter_map(fn(line) {
        case string.split(line, " | ") {
          [_, _, "RISK" <> _, account, ..] ->
            Ok("risk " <> string.trim(account))
          _ -> Error(Nil)
        }
      })
    _ -> []
  }
}

type Ask {
  Ask(
    order: String,
    account: String,
    lines: List(#(Int, Int, String)),
    fee: Int,
    promised: String,
    delivered: String,
    received: Option(String),
  )
}

fn order_facts(content: String) -> List(String) {
  let line = {
    use qty <- decode.field("qty", decode.int)
    use unit <- decode.field("unit_cents", decode.int)
    use status <- decode.field("status", decode.string)
    decode.success(#(qty, unit, status))
  }
  let order = {
    use order <- decode.field("order", decode.string)
    use account <- decode.field("account", decode.string)
    use lines <- decode.field("lines", decode.list(line))
    use #(fee, promised, delivered) <- decode.field("shipping", {
      use fee <- decode.field("fee_cents", decode.int)
      use promised <- decode.field("promised", decode.string)
      use delivered <- decode.field("delivered", decode.string)
      decode.success(#(fee, promised, delivered))
    })
    use received <- decode.field(
      "request",
      decode.optional({
        use received <- decode.field("received", decode.string)
        decode.success(received)
      }),
    )
    decode.success(Ask(
      order:,
      account:,
      lines:,
      fee:,
      promised:,
      delivered:,
      received:,
    ))
  }
  let page = {
    use orders <- decode.field("orders", decode.list(order))
    decode.success(orders)
  }
  json.parse(content, page)
  |> result.unwrap([])
  |> list.filter_map(fn(ask) {
    use received <- result.map(option.to_result(ask.received, Nil))
    let lines =
      list.fold(ask.lines, 0, fn(sum, line) {
        case line.2 {
          "delivered" -> sum
          _ -> sum + line.0 * line.1
        }
      })
    let late = case days(ask.delivered) > days(ask.promised) {
      True -> ask.fee
      False -> 0
    }
    let in_window = case days(received) - days(ask.delivered) > 30 {
      True -> "0"
      False -> "1"
    }
    string.join(
      ["ask", ask.order, ask.account, in_window, int.to_string(lines + late)],
      " ",
    )
  })
}

fn payment_facts(content: String) -> List(String) {
  csv_rows(content)
  |> list.fold(#(set.new(), []), fn(state, row) {
    let #(seen, found) = state
    case row {
      [_, order, _, _, amount, _, status, ..] ->
        case cents(amount) {
          Ok(cents) -> {
            let found = case status {
              "chargeback_open" -> ["chargeback " <> order, ..found]
              _ -> found
            }
            case set.contains(seen, #(order, cents)) {
              True -> #(seen, [
                "extra " <> order <> " " <> int.to_string(cents),
                ..found
              ])
              False -> #(set.insert(seen, #(order, cents)), found)
            }
          }
          Error(Nil) -> state
        }
      _ -> state
    }
  })
  |> fn(state) { list.reverse(state.1) }
}

/// The rows of a CSV file without its header, each split at commas.
fn csv_rows(content: String) -> List(List(String)) {
  string.split(content, "\n")
  |> list.drop(1)
  |> list.filter(fn(line) { line != "" })
  |> list.map(string.split(_, ","))
}

/// `129.99` as `12999`.
fn cents(amount: String) -> Result(Int, Nil) {
  case string.split(amount, ".") {
    [whole, fraction] -> {
      use whole <- result.try(int.parse(whole))
      use fraction <- result.map(int.parse(fraction))
      whole * 100 + fraction
    }
    _ -> Error(Nil)
  }
}

/// A day number for `YYYY-MM-DD`, for differences between dates.
fn days(date: String) -> Int {
  case string.split(string.slice(date, 0, 10), "-") |> list.map(int.parse) {
    [Ok(year), Ok(month), Ok(day)] -> {
      let #(year, month) = case month <= 2 {
        True -> #(year - 1, month + 12)
        False -> #(year, month)
      }
      365
      * year
      + year
      / 4
      - year
      / 100
      + year
      / 400
      + { 153 * { month - 3 } + 2 }
      / 5
      + day
    }
    _ -> 0
  }
}

/// The writes `facts` call for: a refund for each order asked in time
/// whose owed amount, its extra captures added and its earlier refunds
/// taken off, is above zero, unless its capture is disputed or its
/// account has a risk note; then a flag for each account with one.
pub fn decide(facts: List(String)) -> List(Write) {
  let words = list.map(facts, string.split(_, " "))
  let sum = fn(kind) {
    list.fold(words, dict.new(), fn(sums, fact) {
      case fact {
        [k, order, cents] if k == kind ->
          case int.parse(cents) {
            Ok(cents) ->
              dict.upsert(sums, order, fn(old) { option.unwrap(old, 0) + cents })
            Error(Nil) -> sums
          }
        _ -> sums
      }
    })
  }
  let extra = sum("extra")
  let paid = sum("paid")
  let disputed =
    list.filter_map(words, fn(fact) {
      case fact {
        ["chargeback", order] -> Ok(order)
        _ -> Error(Nil)
      }
    })
    |> set.from_list
  let risky =
    list.filter_map(words, fn(fact) {
      case fact {
        ["risk", account] -> Ok(account)
        _ -> Error(Nil)
      }
    })
    |> list.unique
  let refunds =
    list.filter_map(words, fn(fact) {
      case fact {
        ["ask", order, account, "1", owed] -> {
          use owed <- result.try(int.parse(owed))
          let due =
            owed
            + result.unwrap(dict.get(extra, order), 0)
            - result.unwrap(dict.get(paid, order), 0)
          case
            due > 0
            && !list.contains(risky, account)
            && !set.contains(disputed, order)
          {
            True -> Ok(IssueRefund(order, due))
            False -> Error(Nil)
          }
        }
        _ -> Error(Nil)
      }
    })
    |> list.unique
  list.append(
    refunds,
    list.map(risky, fn(account) { FlagAccount(account, flag_reason) }),
  )
}

/// The writes a code arm's Lua printed (`lua`), one per line.
pub fn parse_writes(output: String) -> List(Write) {
  string.split(output, "\n")
  |> list.filter_map(fn(line) {
    case string.split(string.trim(line), " ") {
      ["refund", order, cents] ->
        int.parse(cents) |> result.map(IssueRefund(order, _))
      ["flag", account] -> Ok(FlagAccount(account, flag_reason))
      _ -> Error(Nil)
    }
  })
}

/// Lua that applies `decide`'s rules to the whole workspace and prints
/// one write per line: `refund <order> <cents>` or `flag <account>`.
pub const lua =
  "local function days(s)
  local y, m, d = s:match('(%d+)-(%d+)-(%d+)')
  y, m, d = tonumber(y), tonumber(m), tonumber(d)
  if m <= 2 then y, m = y - 1, m + 12 end
  return 365 * y + y // 4 - y // 100 + y // 400 + (153 * (m - 3) + 2) // 5 + d
end
local function cents(s)
  local a, b = s:match('(%d+)%.(%d%d)')
  return tonumber(a) * 100 + tonumber(b)
end
local function rows(path)
  local out, header = {}, true
  for line in fs.read(path):gmatch('[^\\n]+') do
    if header then header = false else
      local f = {}
      for v in (line .. ','):gmatch('([^,]*),') do f[#f + 1] = v end
      out[#out + 1] = f
    end
  end
  return out
end
local asks, disputed, extra, paid, seen = {}, {}, {}, {}, {}
for _, path in ipairs(fs.list('orders/')) do
  for _, o in ipairs(json.decode(fs.read(path)).orders) do
    if o.request ~= json.null then
      local owed, s = 0, o.shipping
      for _, l in ipairs(o.lines) do
        if l.status ~= 'delivered' then owed = owed + l.qty * l.unit_cents end
      end
      if days(s.delivered) > days(s.promised) then owed = owed + s.fee_cents end
      if days(o.request.received) - days(s.delivered) <= 30 then
        asks[#asks + 1] = {order = o.order, account = o.account, owed = owed}
      end
    end
  end
end
for _, path in ipairs(fs.list('payments/')) do
  for _, f in ipairs(rows(path)) do
    local order, c = f[2], cents(f[5])
    if f[7] == 'chargeback_open' then disputed[order] = true end
    if seen[order .. ':' .. c] then extra[order] = (extra[order] or 0) + c end
    seen[order .. ':' .. c] = true
  end
end
for _, f in ipairs(rows('refunds.csv')) do
  paid[f[2]] = (paid[f[2]] or 0) + cents(f[5])
end
local risky, flags = {}, {}
for _, path in ipairs(fs.list('ledger/')) do
  for account in fs.read(path):gmatch('| RISK%s*| (A%-%d+)') do
    if not risky[account] then risky[account] = true; flags[#flags + 1] = account end
  end
end
local out = {}
for _, a in ipairs(asks) do
  local due = math.floor(a.owed + (extra[a.order] or 0) - (paid[a.order] or 0))
  if due > 0 and not risky[a.account] and not disputed[a.order] then
    out[#out + 1] = string.format('refund %s %d', a.order, due)
  end
end
for _, account in ipairs(flags) do out[#out + 1] = 'flag ' .. account end
return table.concat(out, '\\n')"
