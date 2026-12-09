//// A tool call names the run that started its run (`tool.Call.parent`)
//// and the run its run carries on from (`tool.Call.source`), so that a tool
//// keeping state beside the transcript can start a run's state from them.

import fabric
import fabric/agent
import fabric/input
import fabric/internal/controller
import fabric/internal/record
import fabric/internal/registry
import fabric/policy
import fabric/run
import fabric/store
import fabric/support
import fabric/support/codecs
import fabric/support/scripted
import fabric/tool
import gleam/erlang/process.{type Subject}
import gleam/option.{None, Some}
import gleam/time/duration
import gleeunit/should
import json/blueprint/codec
import sinal/correlation

/// A tool `note` that reports the `tool.Call` it answers.
fn call_tool(calls: Subject(tool.Call)) -> tool.Tool(Nil) {
  tool.define(
    "note",
    "Notes a call.",
    codecs.one_field("x", codec.string()),
    codec.string(),
  )
  |> tool.bind(
    fn(_context, call, x: String) -> Result(String, Nil) {
      process.send(calls, call)
      Ok(x)
    },
    fn(_) { tool.Explain("failed") },
  )
}

fn noting(calls: Subject(tool.Call)) -> agent.Spec(Nil, String) {
  agent.new(
    "noter",
    scripted.plan([scripted.call("n1", "note", "{\"x\":\"a\"}")]),
    [call_tool(calls)],
    policy.always_allow(),
  )
}

pub fn a_root_runs_calls_name_no_parent_and_no_source_test() {
  let runs = support.store()
  let calls = process.new_subject()
  let noter = support.agent(noting(calls))
  let assert Ok(handle) =
    fabric.start(
      runs,
      noter,
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(_))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(call) = process.receive(calls, 5000)
  #(call.parent, call.source) |> should.equal(#(None, None))
}

pub fn a_sub_agents_calls_name_the_parent_run_test() {
  let runs = support.store()
  let calls = process.new_subject()
  let child = support.agent(noting(calls))
  let research =
    tool.define(
      "research",
      "Research a topic.",
      codecs.one_field("topic", codec.string()),
      codec.string(),
    )
  let parent =
    agent.new(
      "front",
      scripted.plan([scripted.call("r1", "research", "{\"topic\":\"x\"}")]),
      [],
      policy.always_allow(),
    )
    |> agent.with_sub_agent(research, to: child, prompt: fn(topic) { topic })
    |> support.agent
  let id = run.new_id()
  let assert Ok(handle) =
    fabric.start(
      runs,
      parent,
      id:,
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(_))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(call) = process.receive(calls, 5000)
  call.run |> should.equal(support.child_id(id, 1, "r1"))
  #(call.parent, call.source) |> should.equal(#(Some(id), None))
}

pub fn a_continuations_calls_name_its_source_run_test() {
  let runs = support.store()
  let calls = process.new_subject()
  let noter = support.agent(noting(calls))
  let source = support.id("earlier")
  let assert Ok(follow_on) = input.new([], "go on")
  let assert Ok(handle) =
    fabric.start_with_input(
      runs,
      noter,
      id: run.new_id(),
      context: Nil,
      input: input.with_source(follow_on, source),
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(_))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(call) = process.receive(calls, 5000)
  #(call.parent, call.source) |> should.equal(#(None, Some(source)))
}

/// The record keeps the source, so a recovered run's calls name it too.
pub fn the_record_keeps_a_runs_source_test() {
  let assert Ok(follow_on) = input.new([], "go on")
  let #(state, _) =
    controller.start_with_input(
      env(),
      "follow-on",
      run.DefinitionId("noter", 1),
      controller.Limits(3, None, 0, 0),
      input.with_source(follow_on, support.id("earlier")),
      None,
      0,
      correlation.from_key("follow-on"),
      "follow-on",
    )
  state.source |> should.equal(Some("earlier"))
  record.decode(record.encode(state)) |> should.equal(Ok(state))
  let assert Ok(ten) = record.writer(10)
  let assert Error(record.Unrepresentable(10, _)) = record.encode_as(state, ten)
}

/// A store that writes records older than version 11 refuses a source
/// before storing anything.
pub fn an_older_writer_refuses_a_source_test() {
  let runs = support.store()
  let assert Ok(runs) = store.with_record_version(runs, 10)
  let noter = support.agent(noting(process.new_subject()))
  let assert Ok(follow_on) = input.new([], "go on")
  fabric.start_with_input(
    runs,
    noter,
    id: run.new_id(),
    context: Nil,
    input: input.with_source(follow_on, support.id("earlier")),
    correlation: None,
  )
  |> should.equal(Error(fabric.HistoryUnsupported))
}

fn env() -> controller.Env(Nil) {
  let assert Ok(tools) = registry.new([])
  controller.Env(
    registry: tools,
    policy: policy.always_allow(),
    context: Nil,
    system: None,
    approval_expiry: None,
    clock: fn() { 0 },
    answer: None,
    check_answer: fn(_) { Ok(Nil) },
    answer_attempts: 1,
    child_ids: controller.DerivedChildIds,
    handovers: True,
    view: None,
  )
}
