//// Lua calls the run's reads through the `tools` table (ADR 0003): each
//// call passes the policy, its arguments and output cross as JSON, and a
//// failure raises a Lua error.

import fabric
import fabric/agent
import fabric/model
import fabric/policy
import fabric/run
import fabric/tool
import fabric_sandbox
import fabric_sandbox/lua
import fabric_sandbox/support
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None}
import gleam/string
import gleam/time/duration
import json/blueprint/codec

type Account {
  Account(name: String, tags: List(String), owner: Option(String))
}

fn account_codec() -> codec.Codec(Account) {
  use <- codec.record
  use name <- codec.field("name", codec.string(), get: fn(a: Account) { a.name })
  use tags <- codec.field(
    "tags",
    codec.list(codec.string()),
    get: fn(a: Account) { a.tags },
  )
  use owner <- codec.field(
    "owner",
    codec.nullable(codec.string()),
    get: fn(a: Account) { a.owner },
  )
  codec.build(fn(row) {
    Account(name: name(row), tags: tags(row), owner: owner(row))
  })
}

fn one_field(name: String, inner: codec.Codec(a)) -> codec.Codec(a) {
  use <- codec.record
  use value <- codec.field(name, inner, get: fn(value) { value })
  codec.build(value)
}

/// A read `account`, reporting each body run to `runs`.
fn account(runs: Subject(String)) -> tool.Tool(Nil) {
  tool.define(
    "account",
    "An account by its id.",
    one_field("id", codec.string()),
    account_codec(),
  )
  |> tool.read(fn(_context, _call, id: String) {
    process.send(runs, id)
    case id {
      "missing" -> Error("no such account")
      _ ->
        Ok(Account(name: string.uppercase(id), tags: ["a", "b"], owner: None))
    }
  })
}

/// A read `echo` that returns its argument, any JSON.
fn echo_read() -> tool.Tool(Nil) {
  tool.define(
    "echo",
    "Returns its value.",
    one_field("value", codec.value()),
    codec.value(),
  )
  |> tool.read(fn(_context, _call, value) { Ok(value) })
}

fn deny_secret(_context: Nil, action: policy.Action) {
  case
    action.name == "account" && string.contains(action.arguments_json, "secret")
  {
    True -> Ok(policy.Deny("secret"))
    False -> Ok(policy.Allow)
  }
}

/// Runs `code` as one `lua` call of an agent that has the reads too, and
/// returns the call's result text and the run's snapshot.
fn run_lua(
  code: String,
  runs: Subject(String),
  max_concurrency: Int,
) -> #(String, run.Snapshot(String)) {
  let sandbox = support.sandbox()
  let assert Ok(coder) =
    agent.build(fn() {
      agent.new(
        "coder",
        support.scripted([code]),
        [fabric_sandbox.tool(sandbox), account(runs), echo_read()],
        deny_secret,
      )
      |> agent.with_max_concurrency(max_concurrency)
    })
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      coder,
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(answer))) =
    fabric.await(handle, within: duration.seconds(30))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  #(support.text(answer), snapshot)
}

fn output(text: String) -> List(String) {
  string.split(text, "\n")
  |> list.filter(fn(line) { !string.starts_with(line, "--") && line != "" })
}

pub fn lua_calls_a_read_and_reads_its_output_as_tables_test() {
  let runs = process.new_subject()
  let #(text, snapshot) =
    run_lua(
      "local a = tools.account{id = 'acme'}
       print(a.name, #a.tags, a.tags[1], a.owner == tools.null)",
      runs,
      4,
    )
  assert output(text) == ["ACME\t2\ta\ttrue"]
  let assert [lua_call, nested] = snapshot.actions
  assert nested.caller == option.Some(lua_call.id)
  assert nested.call.name == "account"
}

pub fn arguments_and_outputs_cross_as_json_test() {
  let #(text, _) =
    run_lua(
      "local v = tools.echo{value = {list = {1, 2.5, 'x'}, empty = {}, none = tools.null, flag = true}}
       print(#v.list, v.list[2], v.list[3], type(v.empty), next(v.empty), v.none == tools.null, v.flag)
       print(tools.echo{value = 'text'})",
      process.new_subject(),
      4,
    )
  assert output(text) == ["3\t2.5\tx\ttable\tnil\ttrue\ttrue", "text"]
}

pub fn a_failure_raises_a_lua_error_test() {
  let #(text, _) =
    run_lua(
      "print(pcall(tools.account, {id = 'missing'}))
       print(pcall(tools.account, {id = 'secret'}))
       print(pcall(tools.account, {nope = 1}))
       print(pcall(function() return tools.lua end))",
      process.new_subject(),
      4,
    )
  let assert [missing, secret, invalid, absent] = output(text)
  assert string.starts_with(missing, "false\taccount: failed: ")
  assert string.contains(missing, "no such account")
  assert secret == "false\taccount: refused: secret"
  assert string.starts_with(invalid, "false\taccount: invalid arguments")
  // Only reads are in the table: the lua tool itself is not.
  assert absent == "true\tnil"
}

pub fn tools_all_calls_several_at_once_test() {
  let runs = process.new_subject()
  let #(text, snapshot) =
    run_lua(
      "local r = tools.all{{'account', {id = 'a'}}, {'account', {id = 'b'}}, {'account', {id = 'a'}}}
       print(r[1].name, r[2].name, r[3].name)
       print(pcall(tools.all, {{'account', {id = 'c'}}, {'account', {id = 'missing'}}}))",
      runs,
      1,
    )
  let assert [names, failed] = output(text)
  assert names == "A\tB\tA"
  assert string.starts_with(failed, "false\taccount: failed: ")
  // The identical read ran once; every call is a nested action.
  assert list.length(snapshot.actions) == 6
}

pub fn the_description_lists_the_reads_as_lua_signatures_test() {
  let sandbox = support.sandbox()
  let requests = process.new_subject()
  let assert Ok(coder) =
    agent.build(fn() {
      agent.new(
        "coder",
        model.new(fn(request: model.Request) {
          process.send(requests, request.tools)
          Ok(model.FinalAnswer("done", None))
        }),
        [
          fabric_sandbox.tool(sandbox),
          account(process.new_subject()) |> tool.callable_from(tool.Code),
        ],
        policy.always_allow(),
      )
    })
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      coder,
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let assert Ok(_) = fabric.await(handle, within: duration.seconds(10))
  let assert Ok([lua]) = process.receive(requests, 1000)
  assert string.contains(
    lua.description,
    "tools.account{id = string} -> {name = string, tags = {string...}, owner = string|null}: An account by its id.",
  )
  assert string.contains(lua.description, "json.decode(text)")
  assert string.contains(lua.description, "json.encode(value)")
}

/// A read whose output is JSON text, as many real tools answer, reaches Lua
/// as a string, and `json.decode` reads it.
pub fn json_text_from_a_read_decodes_test() {
  let #(text, _) =
    run_lua(
      "local page = tools.echo{value = '{\"rows\":[{\"id\":\"a\",\"n\":2},{\"id\":\"b\",\"n\":null}]}'}
       local v = json.decode(page)
       print(type(page), #v.rows, v.rows[1].id, v.rows[1].n, v.rows[2].n == tools.null)",
      process.new_subject(),
      4,
    )
  assert output(text) == ["string\t2\ta\t2\ttrue"]
}

/// Runs `code` as one `lua` call over `sandbox` with `tools` beside the
/// `lua` tool, and returns the call's result text.
fn run_with(
  sandbox: fabric_sandbox.Sandbox,
  code: String,
  tools: List(tool.Tool(Nil)),
) -> String {
  let assert Ok(coder) =
    agent.build(fn() {
      agent.new(
        "coder",
        support.scripted([code]),
        [fabric_sandbox.tool(sandbox), ..tools],
        policy.always_allow(),
      )
    })
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      coder,
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(answer))) =
    fabric.await(handle, within: duration.seconds(30))
  support.text(answer)
}

type Total {
  Total(numbers: List(Int), scale: Int)
}

/// A read `total`: the sum of `numbers`, times `scale`.
fn total() -> tool.Tool(Nil) {
  let input = {
    use <- codec.record
    use numbers <- codec.field(
      "numbers",
      codec.list(codec.int()),
      get: fn(t: Total) { t.numbers },
    )
    use scale <- codec.field("scale", codec.int(), get: fn(t: Total) { t.scale })
    codec.build(fn(row) { Total(numbers: numbers(row), scale: scale(row)) })
  }
  tool.define("total", "A scaled sum.", input, codec.int())
  |> tool.read(fn(_context, _call, t: Total) {
    Ok(int.sum(t.numbers) * t.scale)
  })
}

pub fn arguments_are_coerced_to_the_input_schema_test() {
  // An empty table where a list is expected is an empty list, and a whole
  // float where an integer is expected is that integer.
  let text =
    run_with(
      support.sandbox(),
      "print(tools.total{numbers = {}, scale = 4 / 2})
       print(tools.total{numbers = {1, 2}, scale = 6 / 2})
       print(pcall(tools.total, {numbers = {1}, scale = 1.5}))",
      [total()],
    )
  let assert ["0", "9", fractional] = output(text)
  assert string.starts_with(fractional, "false\ttotal: invalid arguments")
}

pub fn waiting_on_reads_is_not_lua_time_test() {
  let sandbox =
    fabric_sandbox.new(process.new_name("sandbox-test"))
    |> fabric_sandbox.with_bounds(
      lua.bounds() |> lua.with_timeout(duration.milliseconds(200)),
    )
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let slow =
    tool.define(
      "slow",
      "Waits, then answers.",
      one_field("ms", codec.int()),
      codec.int(),
    )
    |> tool.read(fn(_context, _call, ms: Int) {
      process.sleep(ms)
      Ok(ms)
    })
  // Three reads of 150 ms each wait 450 ms, past the 200 ms Lua limit.
  let text =
    run_with(
      sandbox,
      "local n = 0 for i = 1, 3 do n = n + tools.slow{ms = 150 + i} end print(n)",
      [slow],
    )
  assert output(text) == ["456"]
}

pub fn a_read_with_a_name_the_bridge_keeps_is_refused_test() {
  let named = fn(name) {
    tool.define(name, "Kept.", one_field("x", codec.string()), codec.string())
    |> tool.read(fn(_, _, x: String) { Ok(x) })
  }
  let built =
    agent.build(fn() {
      agent.new(
        "coder",
        support.scripted([]),
        [fabric_sandbox.tool(support.sandbox()), named("all"), named("null")],
        policy.always_allow(),
      )
    })
  assert built
    == Error([
      agent.ReservedReadName("all", "lua"),
      agent.ReservedReadName("null", "lua"),
    ])
}

pub fn signatures_quote_names_that_are_not_lua_names_test() {
  let requests = process.new_subject()
  let input = {
    use <- codec.record
    use first <- codec.field(
      "first-name",
      codec.string(),
      get: fn(p: #(String, String)) { p.0 },
    )
    use mode <- codec.field(
      "end",
      codec.string_enum([#("say \"hi\"", "hi"), #("plain", "plain")]),
      get: fn(p: #(String, String)) { p.1 },
    )
    codec.build(fn(row) { #(first(row), mode(row)) })
  }
  let orders =
    tool.define("get-orders", "Orders.", input, codec.string())
    |> tool.read(fn(_, _, p: #(String, String)) { Ok(p.0) })
  let assert Ok(coder) =
    agent.build(fn() {
      agent.new(
        "coder",
        model.new(fn(request: model.Request) {
          process.send(requests, request.tools)
          Ok(model.FinalAnswer("done", None))
        }),
        [fabric_sandbox.tool(support.sandbox()), orders],
        policy.always_allow(),
      )
    })
  let assert Ok(handle) =
    fabric.start(
      support.store(),
      coder,
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let assert Ok(_) = fabric.await(handle, within: duration.seconds(10))
  let assert Ok([lua, _]) = process.receive(requests, 1000)
  assert string.contains(
    lua.description,
    "tools[\"get-orders\"]{[\"first-name\"] = string, [\"end\"] = \"say \\\"hi\\\"\"|\"plain\"} -> string: Orders.",
  )
  // The read is called by its quoted name.
  let text =
    run_with(
      support.sandbox(),
      "print(tools['get-orders']{['first-name'] = 'ana', ['end'] = 'plain'})",
      [orders],
    )
  assert output(text) == ["ana"]
}
