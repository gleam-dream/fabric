//// Where an agent's requests mark their cache breakpoints (ADR 0043):
//// after the tools and the system prompt, at the view's frontier and at the
//// end of the latest exchange, with the agent's time to live.

import fabric
import fabric/agent
import fabric/model.{
  type CacheBreakpoint, AssistantTurn, CacheBreakpoint, FinalAnswer, ToolRequest,
  ToolResultMessage,
}
import fabric/policy
import fabric/run
import fabric/support
import fabric/tool
import fabric/view
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should
import json/blueprint/codec

// --- fixtures ------------------------------------------------------------------

/// A tool whose result repeats its path, `size` times.
fn fetch_tool(size: Int) -> tool.Tool(Nil) {
  tool.define(
    "fetch",
    "Fetches a document.",
    {
      use <- codec.record
      use path <- codec.field("path", codec.string(), get: fn(path) { path })
      codec.build(path)
    },
    codec.string(),
  )
  |> tool.bind(fn(_, _, path) { Ok(string.repeat(path, size)) }, fn(_: Nil) {
    tool.Explain("failed")
  })
}

fn calling(id: String, name: String, arguments: String) -> model.Reply {
  ToolRequest(
    AssistantTurn(
      "",
      [model.tool_call(id:, name:, arguments_json: arguments)],
      None,
    ),
    None,
  )
}

/// A model that answers its requests with `replies` in turn, then with a
/// final answer, and sends every request to `seen`.
fn scripted(
  seen: Subject(model.Request),
  replies: List(model.Reply),
) -> model.Model {
  model.new(fn(request: model.Request) {
    process.send(seen, request)
    Ok(case list.drop(replies, request.turn - 1) {
      [reply, ..] -> reply
      [] -> FinalAnswer("done", None)
    })
  })
}

fn run(spec: agent.Spec(Nil, String)) -> Nil {
  let assert Ok(started) =
    fabric.start(
      support.store(),
      support.agent(spec),
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  fabric.await(started, within: duration.seconds(10))
  |> should.equal(Ok(run.Finished(run.Completed("done"))))
}

/// Every request the model received, in order.
fn requests(seen: Subject(model.Request)) -> List(model.Request) {
  case process.receive(seen, 0) {
    Ok(request) -> [request, ..requests(seen)]
    Error(Nil) -> []
  }
}

fn positions(request: model.Request) -> List(Int) {
  list.map(request.cache_breakpoints, fn(mark) { mark.after })
}

/// Every mark after 0 ends on a result, never on an assistant message.
fn ends_on_results(request: model.Request) -> Nil {
  list.each(request.cache_breakpoints, fn(mark: CacheBreakpoint) {
    case mark.after {
      0 -> Nil
      after -> {
        let assert [ToolResultMessage(..), ..] =
          list.drop(request.messages, after - 1)
        Nil
      }
    }
  })
}

fn fetching(seen) -> agent.Spec(Nil, String) {
  agent.new(
    "cached",
    scripted(seen, [
      calling("c1", "fetch", "{\"path\":\"a\"}"),
      calling("c2", "fetch", "{\"path\":\"b\"}"),
    ]),
    [fetch_tool(1)],
    policy.always_allow(),
  )
}

// --- without a view --------------------------------------------------------------

pub fn an_agent_marks_its_tools_and_latest_exchange_for_five_minutes_test() {
  let seen = process.new_subject()
  run(fetching(seen) |> agent.with_system_prompt("Be brief."))
  let requests = requests(seen)
  list.map(requests, positions) |> should.equal([[0], [0, 3], [0, 5]])
  list.each(requests, ends_on_results)
  list.flat_map(requests, fn(request) { request.cache_breakpoints })
  |> list.all(fn(mark) { mark.ttl == model.FiveMinutes })
  |> should.be_true
}

pub fn a_one_hour_cache_marks_every_breakpoint_for_an_hour_test() {
  let seen = process.new_subject()
  run(fetching(seen) |> agent.with_prompt_cache(Some(model.OneHour)))
  let assert [_, _, last] = requests(seen)
  last.cache_breakpoints
  |> should.equal([
    CacheBreakpoint(0, model.OneHour),
    CacheBreakpoint(5, model.OneHour),
  ])
}

pub fn without_a_prompt_cache_no_request_is_marked_test() {
  let seen = process.new_subject()
  run(fetching(seen) |> agent.with_prompt_cache(None))
  requests(seen) |> list.map(positions) |> should.equal([[], [], []])
}

pub fn a_request_with_no_tools_or_system_prompt_marks_no_start_test() {
  let seen = process.new_subject()
  run(agent.new("plain", scripted(seen, []), [], policy.always_allow()))
  requests(seen) |> list.map(positions) |> should.equal([[]])
}

// --- with a view -------------------------------------------------------------------

pub fn a_view_marks_its_frontier_after_a_condensation_test() {
  let seen = process.new_subject()
  run(
    agent.new(
      "viewer",
      scripted(seen, [
        calling("c1", "fetch", "{\"path\":\"a\"}"),
        calling("c2", "fetch", "{\"path\":\"b\"}"),
        calling(
          "c3",
          view.condense_tool,
          "{\"from\":\"x1\",\"to\":\"x1\",\"summary\":\"fetched a\"}",
        ),
        calling("c4", "fetch", "{\"path\":\"c\"}"),
      ]),
      [fetch_tool(1)],
      policy.always_allow(),
    )
    |> agent.with_view(100_000),
  )
  let requests = requests(seen)
  list.map(requests, positions)
  |> should.equal([
    // Each exchange starts with the status line its reply answered.
    [0],
    [0, 4],
    [0, 7],
    // x1 is condensed with its status line; x3 holds its summary and is
    // also the latest exchange, so the frontier and the end are one mark.
    [0, 7],
    // The frontier stays at the end of x3 while x4 follows it.
    [0, 7, 10],
  ])
  list.each(requests, ends_on_results)
}

pub fn a_latest_exchange_fabric_elided_is_not_marked_test() {
  let seen = process.new_subject()
  run(
    agent.new(
      "viewer",
      scripted(seen, [
        calling("c1", "fetch", "{\"path\":\"p\"}"),
        calling("c2", "fetch", "{\"path\":\"q\"}"),
        calling("c3", view.elide_tool, "{\"handles\":[\"x1\"]}"),
      ]),
      [fetch_tool(12_000)],
      policy.always_allow(),
    )
    |> agent.with_view(5000),
  )
  let requests = requests(seen)
  list.map(requests, positions)
  |> should.equal([
    [0],
    [0, 4],
    // Fabric elided x2's result for the window: the next request will not
    // repeat this one up to the end of x2, so no mark is written there.
    [0],
    // The model's elision in x3 leaves x3 whole, so its end is marked.
    [0, 10],
  ])
  list.each(requests, ends_on_results)
}
