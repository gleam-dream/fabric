//// A tool call names its run's ancestor chain (`tool.Call.ancestors`) and
//// the run its family carries on from (`tool.Call.source`), so that a tool
//// keeping state beside the transcript can start a run's state from them.

import fabric
import fabric/agent
import fabric/graph
import fabric/graph/agent as node
import fabric/graph/definition
import fabric/input
import fabric/internal/ancestors
import fabric/internal/controller
import fabric/internal/graph/controller as graph_controller
import fabric/internal/graph/record as graph_record
import fabric/internal/graph/runner as graph_runner
import fabric/internal/record
import fabric/internal/registry
import fabric/internal/store as store_core
import fabric/policy
import fabric/run
import fabric/store
import fabric/support
import fabric/support/codecs
import fabric/support/flaky
import fabric/support/restart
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

pub fn a_root_runs_calls_name_no_ancestors_and_no_source_test() {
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
  #(call.ancestors, call.source) |> should.equal(#([], None))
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
  #(call.ancestors, call.source)
  |> should.equal(#([run.AgentParent(id, run.ActionId(1, "r1"))], None))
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
  #(call.ancestors, call.source) |> should.equal(#([], Some(source)))
}

fn researching(
  child: agent.Agent(Nil, String),
  name: String,
  call: String,
) -> agent.Spec(Nil, String) {
  let research =
    tool.define(
      "research",
      "Research a topic.",
      codecs.one_field("topic", codec.string()),
      codec.string(),
    )
  agent.new(
    name,
    scripted.plan([scripted.call(call, "research", "{\"topic\":\"x\"}")]),
    [],
    policy.always_allow(),
  )
  |> agent.with_sub_agent(research, to: child, prompt: fn(topic) { topic })
}

/// A grandchild's calls name both delegations, parent first, each with the
/// turn it was asked for; the root's source reaches the whole family.
pub fn a_grandchilds_calls_name_the_chain_and_the_roots_source_test() {
  let runs = support.store()
  let calls = process.new_subject()
  let grandchild = support.agent(noting(calls))
  let middle =
    researching(grandchild, "middle", "m1")
    |> agent.with_max_depth(2)
    |> support.agent
  let front =
    researching(middle, "front", "f1")
    |> agent.with_max_depth(2)
    |> support.agent
  let id = run.new_id()
  let source = support.id("earlier")
  let assert Ok(start) = input.new([], "go")
  let assert Ok(handle) =
    fabric.start_with_input(
      runs,
      front,
      id:,
      context: Nil,
      input: input.with_source(start, source),
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(_))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(call) = process.receive(calls, 5000)
  let child = support.child_id(id, 1, "f1")
  call.run |> should.equal(support.child_id(child, 1, "m1"))
  call.ancestors
  |> should.equal([
    run.AgentParent(child, run.ActionId(1, "m1")),
    run.AgentParent(id, run.ActionId(1, "f1")),
  ])
  call.source |> should.equal(Some(source))
}

/// A child of a run that does not know its own chain does not claim one.
pub fn an_unknown_chain_is_not_passed_on_test() {
  let link = run.AgentParent(run.new_id(), run.ActionId(1, "a"))
  ancestors.of_child(Some(link), None, None) |> should.equal(None)
}

/// Both record formats keep every kind of link.
pub fn both_records_keep_every_kind_of_link_test() {
  let id = support.id("root")
  let link = run.AgentParent(support.id("child"), run.ActionId(1, "m1"))
  let #(state, _) =
    controller.start_with_input(
      env(),
      support.text(support.child_id(support.id("child"), 1, "m1")),
      run.DefinitionId("noter", 1),
      controller.Limits(3, None, 0, 0),
      input.prompt("go"),
      Some(link),
      2,
      correlation.from_key("root"),
      "root",
    )
  let known =
    Some(ancestors.Ancestors(
      [
        run.AgentParent(id, run.ActionId(2, "a")),
        run.GraphParent(id, 3),
        run.GraphBranch(id, 4, 5),
      ],
      Some("earlier"),
    ))
  let agents = controller.State(..state, ancestors: known)
  let assert Ok(decoded) = record.decode(record.encode(agents))
  decoded.ancestors |> should.equal(known)

  let assert Ok(text) =
    restart.read_file("test/fixtures/records/graph-waiting-child-child.json")
  let assert Ok(graph) = graph_record.decode(text)
  graph.ancestors |> should.equal(None)
  let assert Ok(encoded) =
    graph_record.encode(graph_controller.State(..graph, ancestors: known))
  let assert Ok(decoded) = graph_record.decode(encoded)
  decoded.ancestors |> should.equal(known)
}

/// An agent a graph node runs names the graph activation that started it.
pub fn a_graph_owned_agents_calls_name_the_graph_link_test() {
  let runs = support.store()
  let calls = process.new_subject()
  let assert Ok(runtime) =
    node.new(
      run.DefinitionId("noter", 1),
      support.agent(noting(calls)),
      input: codec.int(),
      prompt: fn(_) { "go" },
    )
    |> node.runtime(runs, context: fn(_) { Nil })
  let id = definition.node_id("agent")
  let assert Ok(definition) =
    definition.build(
      definition.new(
        run.DefinitionId("owner", 1),
        entry: id,
        nodes: [
          definition.node(
            id,
            node.as_operation(runtime),
            fn(n) { Ok(n) },
            fn(_, _) { Ok(definition.Finish(1, 1)) },
            [],
          ),
        ],
        state: codec.int(),
        answer: codec.int(),
      )
      |> definition.with_max_activations(1),
    )
  let assert Ok(owner) =
    graph.new(definition, runs, fn(_) { Nil }, fn(_, _) { Ok(policy.Allow) })
    |> graph.build
  let graph_id = support.id("graph-owner")
  let assert Ok(handle) = graph.start(owner, graph_id, 0, correlation: None)
  let assert Ok(graph.Completed(1)) =
    graph.await(handle, within: duration.seconds(5))
  let assert Ok(call) = process.receive(calls, 5000)
  call.ancestors |> should.equal([run.GraphParent(graph_id, 1)])
  call.source |> should.equal(None)
}

/// What a graph's child keeps is read from its parent's record: a lasting
/// failure creates no child instead of one that does not know its chain.
pub fn a_graph_child_needs_its_parents_record_test() {
  let assert Ok(text) =
    restart.read_file("test/fixtures/records/graph-waiting-child.json")
  let assert Ok(parent) = graph_record.decode(text)
  let backend = flaky.new()
  let runs = flaky.store(backend)
  let assert Ok(_) =
    store_core.insert(
      runs,
      parent.run,
      text,
      store_core.Detached(in_flight: False, seize: False),
    )
  let id = support.id(parent.run)
  let assert Ok(#(_, root, True, Some(known))) =
    graph_runner.lineage(runs, parent.run)
  root |> should.equal(parent.run)
  known |> should.equal(ancestors.Ancestors([], None))
  flaky.arm_reads(backend, id, 100)
  let assert Error(graph_runner.StoreFailed(_)) =
    graph_runner.lineage(runs, parent.run)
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
    status_lines: True,
    prompt_cache: None,
  )
}
