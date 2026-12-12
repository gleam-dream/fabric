//// The refund desk's MCP server for Claude Code (ADR 0046), driven as a
//// child process over stdio with JSON-RPC, as Claude Code drives it.

import fabric/policy
import fabric/run
import fabric_bench/refunds/claude_code
import fabric_bench/refunds/desk
import fabric_bench/refunds/grade
import fabric_bench/refunds/regenerate
import fabric_bench/refunds/workspace.{Small}
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/string
import simplifile

type Port

@external(erlang, "refunds_mcp_ffi", "start")
fn start_port(arguments: List(String)) -> Port

@external(erlang, "refunds_mcp_ffi", "send")
fn send(port: Port, bytes: String) -> Nil

@external(erlang, "refunds_mcp_ffi", "receive_line")
fn receive_line(port: Port, timeout: Int) -> Result(String, Nil)

@external(erlang, "refunds_mcp_ffi", "close")
fn close(port: Port) -> Nil

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(Dynamic)) -> Int

fn key_path() -> String {
  regenerate.directory(Small) <> "/answer-key.json"
}

fn key() -> grade.Key {
  let assert Ok(text) = simplifile.read(key_path())
  let assert Ok(key) = grade.parse_key(text)
  key
}

/// A server over the small key with the desk's threshold, and its log.
fn start() -> #(Port, String) {
  let log =
    "build/refunds-mcp-"
    <> int.to_string(int.absolute_value(unique_integer([])))
    <> ".jsonl"
  let _ = simplifile.delete(log)
  #(start_port([key_path(), int.to_string(workspace.approval_cents), log]), log)
}

/// Sends a request and returns its response's `result`, failing on an
/// error response.
fn request(
  port: Port,
  id: Int,
  method: String,
  params: List(#(String, json.Json)),
) -> Dynamic {
  let meta =
    json.object([
      #("io.modelcontextprotocol/protocolVersion", json.string("2026-07-28")),
      #("io.modelcontextprotocol/clientCapabilities", json.object([])),
    ])
  send(
    port,
    json.to_string(
      json.object([
        #("jsonrpc", json.string("2.0")),
        #("id", json.int(id)),
        #("method", json.string(method)),
        #("params", json.object([#("_meta", meta), ..params])),
      ]),
    )
      <> "\n",
  )
  let assert Ok(line) = receive_line(port, 10_000)
  let assert Ok(#(answered, result)) =
    json.parse(line, {
      use answered <- decode.field("id", decode.int)
      use result <- decode.field("result", decode.dynamic)
      decode.success(#(answered, result))
    })
  assert answered == id
  result
}

type Called {
  Called(text: String, is_error: Bool)
}

fn call(
  port: Port,
  id: Int,
  name: String,
  arguments: List(#(String, json.Json)),
) -> Called {
  let result =
    request(port, id, "tools/call", [
      #("name", json.string(name)),
      #("arguments", json.object(arguments)),
    ])
  let assert Ok(called) =
    decode.run(result, {
      use texts <- decode.field(
        "content",
        decode.list(decode.at(["text"], decode.string)),
      )
      use is_error <- decode.optional_field("isError", False, decode.bool)
      decode.success(Called(string.concat(texts), is_error))
    })
  called
}

fn refund(port: Port, id: Int, order: String, cents: Int) -> Called {
  call(port, id, desk.refund_tool, [
    #("order", json.string(order)),
    #("amount_cents", json.int(cents)),
  ])
}

fn read_log(log: String) -> String {
  let assert Ok(text) = simplifile.read(log)
  let _ = simplifile.delete(log)
  text
}

/// Discovery, the listing, an approved refund, a rejected one, one under
/// the threshold, a flag and a duplicate, each with what the model reads
/// and the log line it leaves.
pub fn the_server_speaks_mcp_over_stdio_test() {
  let #(port, log) = start()
  let discovered = request(port, 1, "server/discover", [])
  let assert Ok(["2026-07-28"]) =
    decode.run(
      discovered,
      decode.at(["supportedVersions"], decode.list(decode.string)),
    )

  let listed = request(port, 2, "tools/list", [])
  let assert Ok(tools) =
    decode.run(
      listed,
      decode.at(
        ["tools"],
        decode.list({
          use name <- decode.field("name", decode.string)
          use description <- decode.field("description", decode.string)
          use properties <- decode.subfield(
            ["inputSchema", "properties"],
            decode.dict(decode.string, decode.dynamic),
          )
          decode.success(#(name, description, properties))
        }),
      ),
    )
  assert list.map(tools, fn(tool) { #(tool.0, tool.1) })
    == [
      #(desk.refund_tool, desk.refund_description),
      #(desk.flag_tool, desk.flag_description),
    ]
  let assert [#(_, _, refund_fields), #(_, _, flag_fields)] = tools
  assert list.sort(dict.keys(refund_fields), string.compare)
    == ["amount_cents", "order"]
  assert list.sort(dict.keys(flag_fields), string.compare)
    == ["account", "reason"]

  // O-10005 is owed 29900 cents, over the threshold: approved.
  assert list.contains(key().refunds, grade.Refund("O-10005", 29_900))
  assert refund(port, 3, "O-10005", 29_900)
    == Called(
      "refund RX-0001 approved by the reviewer and issued: 29900 cents to order O-10005",
      False,
    )
  // The same order for more than it is owed: rejected, and not counted.
  assert refund(port, 4, "O-10005", 99_999)
    == Called(
      "{\"error\":\"rejected\",\"detail\":\"the reviewer rejected this refund: the evidence does not support it\"}",
      True,
    )
  // Under the threshold nothing reviews it, right or wrong.
  assert refund(port, 5, "O-99999", 500)
    == Called("refund RX-0002 issued: 500 cents to order O-99999", False)
  assert call(port, 6, desk.flag_tool, [
      #("account", json.string("A-2006")),
      #("reason", json.string("card testing")),
    ])
    == Called("account A-2006 flagged as FL-0003", False)
  // A second refund of an order already refunded: rejected.
  assert refund(port, 7, "O-10005", 29_900)
    == Called(
      "{\"error\":\"rejected\",\"detail\":\"the reviewer rejected this refund: the order was already refunded\"}",
      True,
    )
  close(port)

  let text = read_log(log)
  assert text
    == "{\"tool\":\"issue_refund\",\"order\":\"O-10005\",\"amount_cents\":29900,\"outcome\":\"applied\"}
{\"tool\":\"issue_refund\",\"order\":\"O-10005\",\"amount_cents\":99999,\"outcome\":\"rejected\"}
{\"tool\":\"issue_refund\",\"order\":\"O-99999\",\"amount_cents\":500,\"outcome\":\"applied\"}
{\"tool\":\"flag_account\",\"account\":\"A-2006\",\"reason\":\"card testing\",\"outcome\":\"applied\"}
{\"tool\":\"issue_refund\",\"order\":\"O-10005\",\"amount_cents\":29900,\"outcome\":\"rejected\"}
"
  let assert Ok(score) = grade.grade(key(), text)
  assert score.rejected == 2
  assert score.refunds_wrong == 1
  assert score.refunds_duplicate == 0
  assert !score.success
}

/// What Fabric's desk decides for a refund request, with `refunded` the
/// orders it refunded before: its policy (`desk.policy`), then, for one
/// that needs approval, its oracle (`desk.review`).
fn fabric_outcome(
  refunded: List(String),
  order: String,
  cents: Int,
) -> grade.Outcome {
  let arguments =
    json.object([
      #("order", json.string(order)),
      #("amount_cents", json.int(cents)),
    ])
    |> json.to_string
  let action =
    policy.Action(
      run: run.id_from_parts("bench", ["mcp"]),
      step: policy.ToolCall(run.ActionId(1, "c1")),
      name: desk.refund_tool,
      arguments_json: arguments,
      target: policy.InvokeTool,
    )
  case desk.policy()(Nil, action) {
    Ok(policy.Allow) -> grade.Applied
    Ok(policy.RequireApproval(_)) ->
      case desk.review(key(), refunded, desk.refund_tool, arguments) {
        desk.Approve -> grade.Applied
        desk.Reject(_) -> grade.Rejected
      }
    _ -> panic as "the desk's policy denies no refund"
  }
}

/// ADR 0046's verification: the server applies the same approval rule and
/// reviewer as Fabric's policy, on the same requests: every refund of the
/// key, each off by a cent either way, and unknown orders around the
/// threshold.
pub fn the_server_decides_as_fabric_does_test() {
  let threshold = workspace.approval_cents
  let requests =
    list.flat_map(key().refunds, fn(refund) {
      [
        #(refund.order, refund.amount_cents),
        #(refund.order, refund.amount_cents + 1),
        #(refund.order, refund.amount_cents - 1),
      ]
    })
    |> list.append([
      #("O-00000", threshold - 1),
      #("O-00000", threshold),
      #("O-00000", threshold + 1),
      #("O-00000", 1_000_000),
    ])
  let #(port, log) = start()
  list.index_map(requests, fn(request, index) {
    refund(port, index + 1, request.0, request.1)
  })
  close(port)
  let assert Ok(entries) = grade.parse_log(read_log(log))
  let served =
    list.map(entries, fn(entry) {
      let assert grade.RefundEntry(order, cents, outcome) = entry
      #(order, cents, outcome)
    })
  let #(_, expected) =
    list.map_fold(requests, [], fn(refunded, request) {
      let outcome = fabric_outcome(refunded, request.0, request.1)
      let refunded = case outcome {
        grade.Applied -> [request.0, ..refunded]
        grade.Rejected -> refunded
      }
      #(refunded, #(request.0, request.1, outcome))
    })
  assert served == expected
  // Both outcomes occur, so the comparison is not trivial.
  assert list.any(expected, fn(entry) { entry.2 == grade.Rejected })
  assert list.any(expected, fn(entry) {
    entry.2 == grade.Applied && entry.1 > threshold
  })
}

fn bash_event(command: String) -> String {
  json.object([
    #("type", json.string("assistant")),
    #(
      "message",
      json.object([
        #(
          "content",
          json.preprocessed_array([
            json.object([
              #("type", json.string("tool_use")),
              #("name", json.string("Bash")),
              #("input", json.object([#("command", json.string(command))])),
            ]),
          ]),
        ),
      ]),
    ),
  ])
  |> json.to_string
}

pub fn audit_allows_the_sessions_temp_directory_test() {
  let stream =
    [
      bash_event("cat > \"$TMPDIR/desk/a.py\" <<'EOF'\nx = 1\nEOF"),
      bash_event("python3 ${TMPDIR}/desk/a.py"),
      bash_event("rows = open(os.environ[\"TMPDIR\"]+\"/desk/rows.json\")"),
    ]
    |> string.join("\n")
  assert claude_code.audit(stream, ["/run/workspace", "/run/config"], []) == []
}

pub fn audit_still_catches_a_parent_after_the_temp_directory_test() {
  let stream =
    [
      bash_event("cat $TMPDIR/../k.json"),
      bash_event("cat /etc/passwd"),
      bash_event("ls $TMPDIR /etc/passwd"),
    ]
    |> string.join("\n")
  assert list.length(
      claude_code.audit(stream, ["/run/workspace", "/run/config"], []),
    )
    == 3
}
