//// A tool body is never given part of its run's ancestor chain. These tests
//// use nothing that came with the stored chain, so that they also run
//// against a Fabric that looks every chain up.

import fabric
import fabric/agent
import fabric/graph
import fabric/graph/agent as node
import fabric/graph/child
import fabric/graph/definition
import fabric/input
import fabric/internal/controller
import fabric/internal/graph/attachment
import fabric/internal/graph/child_driver
import fabric/internal/graph/contract
import fabric/internal/invocation
import fabric/internal/record
import fabric/internal/runner
import fabric/internal/store as store_core
import fabric/model
import fabric/policy
import fabric/run
import fabric/store
import fabric/support
import fabric/support/codecs
import fabric/support/flaky
import fabric/support/scripted
import fabric/tool
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/time/duration
import gleeunit/should
import json/blueprint/codec
import sinal/correlation

fn noter(calls: Subject(tool.Call)) -> agent.Agent(Nil, String) {
  let note =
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
  agent.new(
    "noter",
    scripted.plan([scripted.call("n1", "note", "{\"x\":\"a\"}")]),
    [note],
    policy.always_allow(),
  )
  |> support.agent
}

fn delegating(
  name: String,
  call: String,
  to: agent.Agent(Nil, String),
) -> agent.Agent(Nil, String) {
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
  |> agent.with_sub_agent(research, to:, prompt: fn(topic) { topic })
  |> agent.with_max_depth(2)
  |> support.agent
}

/// The grandchild of a finished family, over a backend that can fail reads.
type Grandchild {
  Grandchild(
    backend: flaky.Flaky,
    calls: Subject(tool.Call),
    agent: agent.Agent(Nil, String),
    state: controller.State,
    /// The run between it and the root.
    middle: run.RunId,
    chain: #(List(run.Parent), Option(run.RunId)),
  )
}

fn grandchild() -> Grandchild {
  let backend = flaky.new()
  let runs = flaky.store(backend)
  let calls = process.new_subject()
  let agent = noter(calls)
  let front = delegating("front", "f1", delegating("middle", "m1", agent))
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
  let assert Ok(_) = process.receive(calls, 5000)
  let middle = support.child_id(id, 1, "f1")
  let assert Ok(#(_, state)) =
    runner.load(runs, support.text(support.child_id(middle, 1, "m1")))
  Grandchild(backend:, calls:, agent:, state:, middle:, chain: #(
    [
      run.AgentParent(middle, run.ActionId(1, "m1")),
      run.AgentParent(id, run.ActionId(1, "f1")),
    ],
    Some(source),
  ))
}

/// `state` as a release that stored no chains wrote it.
fn without_chain(state: controller.State) -> controller.State {
  let encoded = record.encode(state)
  let older = case string.split_once(encoded, ",\"ancestors\":") {
    Error(Nil) -> encoded
    Ok(#(before, rest)) -> {
      let assert Ok(#(_, after)) =
        string.split_once(rest, "\"source\":\"earlier\"}")
      before <> after
    }
  }
  let assert Ok(decoded) = record.decode(older)
  decoded
}

/// Runs the grandchild's tool body again for `state`, as its runner would,
/// while the next `failures` reads of the run above it fail.
fn note_again(
  family: Grandchild,
  state: controller.State,
  failures: Int,
) -> invocation.Outcome {
  note_bounded(family, state, failures, 1_048_576)
}

/// `note_again` under a tool result bound of `max_result_bytes`.
fn note_bounded(
  family: Grandchild,
  state: controller.State,
  failures: Int,
  max_result_bytes: Int,
) -> invocation.Outcome {
  let runs = flaky.store(family.backend)
  let setup = runner.agent_setup(runs, family.agent, Nil)
  let work = runner.work(runner.Setup(..setup, max_result_bytes:), Nil)
  flaky.arm_reads(family.backend, family.middle, failures)
  work.invoke(
    state,
    run.ActionId(1, "n1"),
    model.tool_call("n1", "note", "{\"x\":\"a\"}"),
    process.new_subject(),
  )()
}

/// A child's record keeps its whole chain, so its calls name it while no
/// ancestor can be read.
pub fn a_call_names_its_chain_while_no_ancestor_can_be_read_test() {
  let family = grandchild()
  let _ = note_again(family, family.state, 100)
  let assert Ok(call) = process.receive(family.calls, 1000)
  #(call.ancestors, call.source) |> should.equal(family.chain)
}

/// For a record that keeps no chain, a read the store briefly cannot answer
/// is tried again.
pub fn a_brief_failure_does_not_shorten_a_chain_test() {
  let family = grandchild()
  let _ = note_again(family, without_chain(family.state), 1)
  let assert Ok(call) = process.receive(family.calls, 1000)
  #(call.ancestors, call.source) |> should.equal(family.chain)
}

/// A chain that cannot be read whole reaches no tool: the body never runs,
/// and the model is told so.
pub fn an_unreadable_chain_runs_no_tool_test() {
  let family = grandchild()
  let outcome = note_again(family, without_chain(family.state), 100)
  process.receive(family.calls, 50) |> should.equal(Error(Nil))
  let assert invocation.FailedVisibly(content) = outcome
  content |> string.contains("did not run") |> should.be_true
}

/// The bound on a tool's result does not apply to that message, which no
/// tool returned: the call still fails in a way the model may retry, where a
/// tool's own result of that size stops the run.
pub fn an_unreadable_chain_is_told_whatever_the_result_bound_test() {
  let family = grandchild()
  let assert invocation.OutputUnencodable(_) =
    note_bounded(family, family.state, 0, 1)
  let assert invocation.FailedVisibly(content) =
    note_bounded(family, without_chain(family.state), 100, 1)
  content |> string.contains("did not run") |> should.be_true
}

/// One failed read of a graph's record, just as its child is created, does
/// not leave the child with a root and correlation guessed from the
/// parent's id.
pub fn a_graph_child_keeps_its_parents_correlation_test() {
  let backend = flaky.new()
  let runs = flaky.store(backend)
  let owner_id = support.id("graph-owner")
  let assert Ok(runtime) =
    node.new(
      run.DefinitionId("noter", 1),
      noter(process.new_subject()),
      input: codec.int(),
      prompt: fn(_) { "go" },
    )
    // Fabric builds the context just before it reads the parent.
    |> node.runtime(runs, context: fn(_) {
      flaky.arm_reads(backend, owner_id, 1)
    })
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
  let ticket = correlation.from_key("ticket")
  let assert Ok(_) = graph.start(owner, owner_id, 0, correlation: Some(ticket))
  // Nothing else here reads the graph's record, so that the failure meets
  // the read that creates the child.
  let child =
    stored(runs, attachment.reserved_id(support.text(owner_id), 1), 500)
  child.correlation |> should.equal(ticket)
}

/// A child each kind of graph parent may have to cancel before it started:
/// the driver, the parent's link and the child's reserved id.
fn children(
  runs: store.Store,
  parent: String,
) -> List(#(child_driver.Driver, child.Parent, String)) {
  let assert Ok(managed) =
    node.new(
      run.DefinitionId("noter", 1),
      noter(process.new_subject()),
      input: codec.int(),
      prompt: fn(_) { "go" },
    )
    |> node.runtime(runs, context: fn(_) { Nil })
  let id = definition.node_id("agent")
  let assert Ok(definition) =
    definition.build(
      definition.new(
        run.DefinitionId("inner", 1),
        entry: id,
        nodes: [
          definition.node(
            id,
            node.as_operation(managed),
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
  let assert Ok(inner) =
    graph.new(definition, runs, fn(_) { Nil }, fn(_, _) { Ok(policy.Allow) })
    |> graph.build
  let assert Ok(subgraph) = contract.child_driver(graph.as_subgraph(inner))
  let assert Ok(agent) = contract.child_driver(node.as_operation(managed))
  [
    #(subgraph, child.Parent(parent, 1), attachment.reserved_id(parent, 1)),
    #(subgraph, child.Branch(parent, 2, 1), attachment.branch_id(parent, 2, 1)),
    #(agent, child.Parent(parent, 3), attachment.reserved_id(parent, 3)),
  ]
}

/// A parent whose record is gone, or can never be decoded, still settles a
/// child it cancels before it started: the cancellation does not wait for a
/// read that cannot succeed.
pub fn a_cancelled_child_settles_without_a_readable_parent_test() {
  use unreadable <- list.each([
    None,
    Some("{\"format\":\"fabric.graph\",\"version\":7}"),
  ])
  let runs = support.store()
  let parent = support.text(run.new_id())
  case unreadable {
    None -> Nil
    Some(text) -> {
      let assert Ok(_) =
        store_core.insert(
          runs,
          parent,
          text,
          store_core.Detached(in_flight: False, seize: False),
        )
      Nil
    }
  }
  use #(driver, link, id) <- list.each(children(runs, parent))
  driver.reserve(link, id, "0", child_driver.Cancel) |> should.equal(Ok(Nil))
  driver.read(link, id, child_driver.Settle)
  |> should.equal(Ok(child.Cancelled(False)))
}

/// While the store does not answer, a cancelled child's record is not
/// written with a guessed root: the parent asks again, and settles it once
/// the store answers.
pub fn a_cancelled_child_waits_for_a_store_that_is_down_test() {
  let backend = flaky.new()
  let runs = flaky.store(backend)
  let parent = run.new_id()
  use #(driver, link, id) <- list.each(children(runs, support.text(parent)))
  flaky.arm_reads(backend, parent, 100)
  let assert Error(child_driver.Unavailable(_)) =
    driver.reserve(link, id, "0", child_driver.Cancel)
  let assert Error(_) = store_core.get(runs, id)
  flaky.arm_reads(backend, parent, 0)
  driver.reserve(link, id, "0", child_driver.Cancel) |> should.equal(Ok(Nil))
  driver.read(link, id, child_driver.Settle)
  |> should.equal(Ok(child.Cancelled(False)))
}

/// The record of the run `id`, once it is stored.
fn stored(runs: store.Store, id: String, tries: Int) -> controller.State {
  case runner.load(runs, id) {
    Ok(#(_, state)) -> state
    Error(_) if tries > 0 -> {
      process.sleep(10)
      stored(runs, id, tries - 1)
    }
    Error(error) -> panic as string.inspect(error)
  }
}
