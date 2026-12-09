//// Recovery of a managed child whose owner was lost, through public
//// imports. A sub-agent recovers through its family: `fabric.recover` or
//// `fabric.open` by its own id is refused and names its root (a graph when
//// the sub-agent's parent is a graph's managed agent), and the root's
//// recovery completes it. A graph's managed agent, subgraph or fork member
//// can be recovered through its own handle, and its parent then receives exactly the child's outcome without
//// the child's work running again. Registered root recovery (the sweeper)
//// of the same paths is covered in family_lease_test and
//// graph_sweeper_test.

import fabric
import fabric/agent.{type Agent}
import fabric/graph
import fabric/graph/agent as graph_agent
import fabric/graph/child
import fabric/graph/definition
import fabric/graph/fork
import fabric/graph/operation
import fabric/model
import fabric/policy
import fabric/run
import fabric/store.{type Store}
import fabric/store/backend
import fabric/store/conformance
import fabric/support
import fabric/support/nodes
import fabric/support/probe.{type Probe}
import fabric/support/restart
import fabric/support/scripted
import fabric/testing
import fabric/tool
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string
import gleam/time/duration
import gleeunit/should
import json/blueprint/codec

// --- agent delegation ----------------------------------------------------------

/// A researcher whose first model call waits at the probe's barrier; it
/// records every call and answers "found".
fn gated_researcher(calls: Probe) -> Agent(Nil, String) {
  agent.new(
    "researcher",
    scripted.model(fn(_) {
      probe.record(calls, "child")
      case probe.count(calls, "child") {
        1 -> probe.gate(calls, "child")
        _ -> Nil
      }
      model.FinalAnswer("found", None)
    }),
    [],
    policy.always_allow(),
  )
  |> support.agent
}

fn research() -> tool.Definition(String, String) {
  tool.define("research", "Research a topic", codec.string(), codec.string())
}

/// Delegates once to `researcher`, then answers with what it was given.
fn delegating(
  calls: Probe,
  researcher: Agent(Nil, String),
) -> Agent(Nil, String) {
  let assert Ok(delegation) = testing.call(research(), "r", "weather")
  agent.new(
    "parent",
    scripted.model(fn(messages) {
      probe.record(calls, "parent")
      case scripted.results(messages) {
        [] ->
          model.ToolRequest(model.AssistantTurn("", [delegation], None), None)
        seen -> model.FinalAnswer(string.join(seen, ","), None)
      }
    }),
    [],
    policy.always_allow(),
  )
  |> agent.with_sub_agent(research(), to: researcher, prompt: fn(x) { x })
  |> support.agent
}

/// The stored snapshots of the root `root_id` and of its sub-agent
/// `child_id`, read through the root.
fn family_snapshots(
  store: Store,
  parent: Agent(Nil, String),
  root_id: run.RunId,
  child_id: run.RunId,
) {
  let assert Ok(root) = fabric.open(store, parent, Nil, root_id)
  let assert Ok(child) = fabric.child(root, child_id)
  #(fabric.snapshot(root), fabric.snapshot(child))
}

/// Every process is lost while a sub-agent's model call is in flight. A
/// sub-agent recovers through its family: recovering it by its own id is
/// refused, under its own agent or its parent's, the refusal names the
/// root, and nothing stored changes or runs. Recovering the root then
/// recovers the sub-agent, whose lost call is issued once more, and the
/// root completes with its answer.
pub fn recovering_a_sub_agent_by_its_id_is_refused_and_names_its_root_test() {
  let dir = restart.temp_dir()
  let calls = probe.new()
  let researcher = gated_researcher(calls)
  let parent = delegating(calls, researcher)
  let #(owner, #(store, root)) =
    restart.owned(fn() {
      let store = support.directory(dir)
      let assert Ok(root) =
        fabric.start(
          store,
          parent,
          id: run.new_id(),
          context: Nil,
          prompt: "go",
          correlation: None,
        )
      #(store, root)
    })
  let _ = probe.arrival(calls)
  let root_id = fabric.id(root)
  let child_id = support.child_id(root_id, 1, "r")
  restart.crash(owner, store)

  let store = support.directory(dir)
  let before = family_snapshots(store, parent, root_id, child_id)
  fabric.recover(store, researcher, Nil, child_id)
  |> should.equal(Error(fabric.SubAgentRun(root: root_id)))
  fabric.recover(store, parent, Nil, child_id)
  |> should.equal(Error(fabric.SubAgentRun(root: root_id)))
  family_snapshots(store, parent, root_id, child_id)
  |> should.equal(before)
  probe.count(calls, "child") |> should.equal(1)

  let assert Ok(root) = fabric.recover(store, parent, Nil, root_id)
  fabric.await(root, within: duration.milliseconds(5000))
  |> should.equal(Ok(run.Finished(run.Completed("\"found\""))))
  probe.count(calls, "child") |> should.equal(2)
  probe.count(calls, "parent") |> should.equal(2)
  restart.remove_dir(dir)
}

/// Starts a delegating root on `a`, waits until its sub-agent calls its
/// model and the parent has parked (it holds neither runner nor lease),
/// then loses the sub-agent's runner and expires its lease.
fn lose_the_sub_agent(
  memory: conformance.LeasedMemory,
  a: Store,
  calls: Probe,
  parent: Agent(Nil, String),
) -> #(fabric.Run(Nil, String), run.RunId) {
  let assert Ok(root) =
    fabric.start(
      a,
      parent,
      id: run.new_id(),
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let _ = probe.arrival(calls)
  await_parked(memory, a, fabric.id(root), 200)
  let child_id = support.child_id(fabric.id(root), 1, "r")
  let assert Ok(child_runner) = restart.runner(a, child_id)
  restart.kill(child_runner)
  let assert Ok(current) = memory.backend.get(run.id_to_string(child_id))
  let assert backend.Held(owner, True) = current.holder
  memory.backend.renew(owner, [run.id_to_string(child_id)], 0)
  |> should.equal(Ok([run.id_to_string(child_id)]))
  #(root, child_id)
}

/// Waits, up to two seconds, until the parent has parked: no runner of `a`
/// drives `root` and its lease is free. The child can call its model
/// before the parent commits its release.
fn await_parked(
  memory: conformance.LeasedMemory,
  a: Store,
  root: run.RunId,
  tries: Int,
) -> Nil {
  case restart.runner(a, root), nodes.holder(memory.backend, root) {
    Error(Nil), backend.Free -> Nil
    _, _ if tries > 0 -> {
      process.sleep(10)
      await_parked(memory, a, root, tries - 1)
    }
    _, _ -> panic as "the delegating parent never parked"
  }
}

/// On a leased store, recovering a lost sub-agent by its id through `node`
/// is refused and names the root, leaving both records, their revisions
/// and their leases as they were. Recovering the root through `node` then
/// recovers the sub-agent and completes once.
fn refuse_then_recover_the_root(
  memory: conformance.LeasedMemory,
  node: Store,
  calls: Probe,
  researcher: Agent(Nil, String),
  parent: Agent(Nil, String),
  root: fabric.Run(Nil, String),
  child_id: run.RunId,
) -> Nil {
  let root_id = fabric.id(root)
  let entries = fn() {
    [
      memory.backend.get(run.id_to_string(root_id)),
      memory.backend.get(run.id_to_string(child_id)),
    ]
  }
  let before = entries()
  fabric.recover(node, researcher, Nil, child_id)
  |> should.equal(Error(fabric.SubAgentRun(root: root_id)))
  entries() |> should.equal(before)
  probe.count(calls, "child") |> should.equal(1)

  let assert Ok(root) = fabric.recover(node, parent, Nil, root_id)
  fabric.await(root, within: duration.milliseconds(5000))
  |> should.equal(Ok(run.Finished(run.Completed("\"found\""))))
  let assert Ok(snapshot) = fabric.snapshot(root)
  let assert [delegated] = snapshot.actions
  delegated.child |> should.equal(option.Some(child_id))
  probe.count(calls, "child") |> should.equal(2)
  probe.count(calls, "parent") |> should.equal(2)
}

/// A parked parent's sub-agent loses its runner; recovering the sub-agent
/// through the parent's own node is refused, and the root's recovery there
/// completes the family once.
pub fn a_lost_sub_agent_recovers_through_its_root_on_the_same_node_test() {
  let memory = conformance.leased_memory()
  let a = nodes.node(memory.backend, "a", nodes.long)
  let calls = probe.new()
  let researcher = gated_researcher(calls)
  let parent = delegating(calls, researcher)
  let #(root, child_id) = lose_the_sub_agent(memory, a, calls, parent)
  refuse_then_recover_the_root(
    memory,
    a,
    calls,
    researcher,
    parent,
    root,
    child_id,
  )
}

/// The same loss, refused and recovered through another node's store.
pub fn a_lost_sub_agent_recovers_through_its_root_on_another_node_test() {
  let memory = conformance.leased_memory()
  let a = nodes.node(memory.backend, "a", nodes.long)
  let b = nodes.node(memory.backend, "b", nodes.long)
  let calls = probe.new()
  let researcher = gated_researcher(calls)
  let parent = delegating(calls, researcher)
  let #(root, child_id) = lose_the_sub_agent(memory, a, calls, parent)
  refuse_then_recover_the_root(
    memory,
    b,
    calls,
    researcher,
    parent,
    root,
    child_id,
  )
}

// --- graph-managed agent -------------------------------------------------------

/// A worker whose first model call waits at the probe's barrier; it answers
/// 42.
fn gated_worker(calls: Probe) -> Agent(Nil, Int) {
  agent.new(
    "worker",
    scripted.model(fn(_) {
      probe.record(calls, "model")
      case probe.count(calls, "model") {
        1 -> probe.gate(calls, "model")
        _ -> Nil
      }
      model.FinalAnswer("42", None)
    }),
    [],
    policy.always_allow(),
  )
  |> agent.with_answer(codec.int())
  |> support.agent
}

fn worker_runtime(runs: Store, worker: Agent(Nil, Int)) {
  let assert Ok(runtime) =
    graph_agent.new(
      run.DefinitionId("integer-agent", 1),
      worker,
      input: codec.int(),
      prompt: fn(n) { "number: " <> int.to_string(n) },
    )
    |> graph_agent.runtime(runs, context: fn(_) { Nil })
  runtime
}

fn single_node_graph(
  runs: Store,
  name: String,
  op: operation.Operation(Nil, Int, Int),
) -> graph.Runtime(Nil, Int, Int) {
  let id = definition.node_id("work")
  let node =
    definition.node(
      id,
      op,
      fn(n) { Ok(n) },
      fn(_, n) { Ok(definition.Finish(n, n)) },
      [],
    )
  let assert Ok(spec) =
    definition.build(
      definition.new(
        run.DefinitionId(name, 1),
        entry: id,
        nodes: [node],
        state: codec.int(),
        answer: codec.int(),
      )
      |> definition.with_max_activations(1),
    )
  graph.new(spec, runs, fn(_) { Nil }, fn(_, _) { Ok(policy.Allow) })
  |> graph.with_approvers(testing.trusting_approvers())
  |> graph.build
  |> should.be_ok
}

/// Every process is lost while a graph's managed agent calls its model.
/// The agent is recovered directly, through the handle `graph/agent.child`
/// opens for the parent's activation: it completes. The parent graph,
/// which nothing recovered, has routed nothing. Recovering the graph
/// accepts the agent's stored answer without calling its model again.
pub fn a_directly_recovered_graph_agent_completes_its_graph_once_test() {
  let dir = restart.temp_dir()
  let calls = probe.new()
  let worker = gated_worker(calls)
  let #(owner, #(runs, handle)) =
    restart.owned(fn() {
      let runs = support.directory(dir)
      let assert Ok(handle) =
        graph.start(
          single_node_graph(
            runs,
            "parent",
            graph_agent.as_operation(worker_runtime(runs, worker)),
          ),
          support.id("direct-agent"),
          41,
          correlation: None,
        )
      #(runs, handle)
    })
  let _ = probe.arrival(calls)
  let assert Ok(graph.Child(reference, child.Working)) =
    graph.await(handle, within: duration.milliseconds(0))
  restart.crash(owner, runs)

  let runs = support.directory(dir)
  let runtime = worker_runtime(runs, worker)
  let parent =
    support.open_graph(
      single_node_graph(runs, "parent", graph_agent.as_operation(runtime)),
      graph.id(handle),
    )
  let assert Ok(opened) =
    graph_agent.child(parent, reference.activation, runtime)
  fabric.id(opened) |> should.equal(reference.child)
  let assert Ok(agent_run) = fabric.recover(runs, worker, Nil, reference.child)
  fabric.await(agent_run, within: duration.milliseconds(5000))
  |> should.equal(Ok(run.Finished(run.Completed(42))))
  let assert Ok(before) = graph.snapshot(parent)
  before.receipts |> should.equal([])

  let assert Ok(_) = graph.recover(parent)
  graph.await(parent, within: duration.milliseconds(5000))
  |> should.equal(Ok(graph.Completed(42)))
  probe.count(calls, "model") |> should.equal(2)
  restart.remove_dir(dir)
}

/// A worker a graph manages that delegates once to `researcher`, then
/// answers 42.
fn delegating_worker(
  calls: Probe,
  researcher: Agent(Nil, String),
) -> Agent(Nil, Int) {
  let assert Ok(delegation) = testing.call(research(), "r", "weather")
  agent.new(
    "delegating-worker",
    scripted.model(fn(messages) {
      probe.record(calls, "parent")
      case scripted.results(messages) {
        [] ->
          model.ToolRequest(model.AssistantTurn("", [delegation], None), None)
        _ -> model.FinalAnswer("42", None)
      }
    }),
    [],
    policy.always_allow(),
  )
  |> agent.with_answer(codec.int())
  |> agent.with_sub_agent(research(), to: researcher, prompt: fn(x) { x })
  |> support.agent
}

/// Every process is lost while the sub-agent of a graph's managed agent
/// calls its model. The family's root is the graph: recovering the
/// sub-agent by its id is refused and names the graph, and nothing runs.
/// `graph.recover` on the graph recovers the managed agent and, through
/// it, the sub-agent, whose lost call is issued once more, and the graph
/// completes.
pub fn a_sub_agent_of_a_graph_agent_recovers_through_the_graph_test() {
  let dir = restart.temp_dir()
  let calls = probe.new()
  let researcher = gated_researcher(calls)
  let worker = delegating_worker(calls, researcher)
  let #(owner, #(runs, handle)) =
    restart.owned(fn() {
      let runs = support.directory(dir)
      let assert Ok(handle) =
        graph.start(
          single_node_graph(
            runs,
            "parent",
            graph_agent.as_operation(worker_runtime(runs, worker)),
          ),
          support.id("graph-sub-agent"),
          41,
          correlation: None,
        )
      #(runs, handle)
    })
  let _ = probe.arrival(calls)
  let assert Ok(graph.Child(reference, child.Working)) =
    graph.await(handle, within: duration.milliseconds(0))
  restart.crash(owner, runs)

  let runs = support.directory(dir)
  let child_id = support.child_id(reference.child, 1, "r")
  fabric.recover(runs, researcher, Nil, child_id)
  |> should.equal(Error(fabric.SubAgentRun(root: graph.id(handle))))
  fabric.open(runs, researcher, Nil, child_id)
  |> should.equal(Error(fabric.SubAgentRun(root: graph.id(handle))))
  probe.count(calls, "child") |> should.equal(1)

  let parent =
    support.open_graph(
      single_node_graph(
        runs,
        "parent",
        graph_agent.as_operation(worker_runtime(runs, worker)),
      ),
      graph.id(handle),
    )
  let assert Ok(_) = graph.recover(parent)
  graph.await(parent, within: duration.milliseconds(5000))
  |> should.equal(Ok(graph.Completed(42)))
  probe.count(calls, "child") |> should.equal(2)
  probe.count(calls, "parent") |> should.equal(2)
  restart.remove_dir(dir)
}

// --- subgraph -------------------------------------------------------------------

/// An increment whose first start waits at the probe's barrier, safe to
/// start again after a lost runner.
fn gated_increment(calls: Probe) -> operation.Operation(Nil, Int, Int) {
  operation.new(
    run.DefinitionId("increment", 1),
    codec.int(),
    codec.int(),
    fn(_, _, n) {
      probe.record(calls, "start")
      case probe.count(calls, "start") {
        1 -> probe.gate(calls, "start")
        _ -> Nil
      }
      Ok(n + 1)
    },
    fn(_: Nil) { tool.Explain("cannot fail") },
  )
  |> operation.with_replay(2)
}

/// Every process is lost while a subgraph's activity runs. The subgraph is
/// recovered directly, through the handle `graph.child` opens for the
/// parent's activation: its replay-safe activity starts again and it
/// completes. The parent graph has routed nothing until it is recovered;
/// it then accepts the subgraph's answer without starting the activity a
/// third time.
pub fn a_directly_recovered_subgraph_completes_its_parent_once_test() {
  let dir = restart.temp_dir()
  let calls = probe.new()
  let #(owner, #(runs, handle)) =
    restart.owned(fn() {
      let runs = support.directory(dir)
      let leaf = single_node_graph(runs, "child", gated_increment(calls))
      let assert Ok(handle) =
        graph.start(
          single_node_graph(runs, "parent", graph.as_subgraph(leaf)),
          support.id("direct-subgraph"),
          41,
          correlation: None,
        )
      #(runs, handle)
    })
  let _ = probe.arrival(calls)
  let assert Ok(graph.Child(reference, child.Working)) =
    graph.await(handle, within: duration.milliseconds(0))
  restart.crash(owner, runs)

  let runs = support.directory(dir)
  let leaf = single_node_graph(runs, "child", gated_increment(calls))
  let parent =
    support.open_graph(
      single_node_graph(runs, "parent", graph.as_subgraph(leaf)),
      graph.id(handle),
    )
  let assert Ok(leaf_handle) = graph.child(parent, reference.activation, leaf)
  graph.id(leaf_handle) |> should.equal(reference.child)
  graph.recover(leaf_handle) |> should.be_ok
  graph.await(leaf_handle, within: duration.milliseconds(5000))
  |> should.equal(Ok(graph.Completed(42)))
  let assert Ok(before) = graph.snapshot(parent)
  before.receipts |> should.equal([])

  let assert Ok(_) = graph.recover(parent)
  graph.await(parent, within: duration.milliseconds(5000))
  |> should.equal(Ok(graph.Completed(42)))
  probe.count(calls, "start") |> should.equal(2)
  list.length(probe.entries(calls)) |> should.equal(2)
  restart.remove_dir(dir)
}

// --- fork member ----------------------------------------------------------------

/// A graph that maps `leaf` over its input list, one member per item.
fn mapping_graph(
  runs: Store,
  leaf: graph.Runtime(Nil, Int, Int),
) -> graph.Runtime(Nil, List(Int), Result(List(Int), fork.Failure)) {
  let id = definition.node_id("map")
  let node =
    definition.node(
      id,
      graph.map(
        run.DefinitionId("increments", 1),
        leaf,
        max_members: 2,
        concurrency: 2,
      ),
      fn(values) { Ok(values) },
      fn(state, values) { Ok(definition.Finish(state, values)) },
      [],
    )
  let assert Ok(spec) =
    definition.build(
      definition.new(
        run.DefinitionId("mapping", 1),
        entry: id,
        nodes: [node],
        state: codec.list(codec.int()),
        answer: fork.result_codec(codec.list(codec.int())),
      )
      |> definition.with_max_activations(1),
    )
  graph.new(spec, runs, fn(_) { Nil }, fn(_, _) { Ok(policy.Allow) })
  |> graph.with_approvers(testing.trusting_approvers())
  |> graph.build
  |> should.be_ok
}

/// Every process is lost while a fork member's activity runs. A fork
/// member (a `run.GraphBranch` child) keeps direct recovery: recovered
/// through the handle `graph.branch` opens, it completes, and the parent,
/// which nothing recovered, has routed nothing. Recovering the parent then
/// joins the member's answer without starting its activity a third time.
pub fn a_directly_recovered_fork_member_completes_its_parent_once_test() {
  let dir = restart.temp_dir()
  let calls = probe.new()
  let #(owner, #(runs, handle)) =
    restart.owned(fn() {
      let runs = support.directory(dir)
      let leaf = single_node_graph(runs, "member", gated_increment(calls))
      let assert Ok(handle) =
        graph.start(
          mapping_graph(runs, leaf),
          support.id("direct-member"),
          [41],
          correlation: None,
        )
      #(runs, handle)
    })
  let _ = probe.arrival(calls)
  restart.crash(owner, runs)

  let runs = support.directory(dir)
  let leaf = single_node_graph(runs, "member", gated_increment(calls))
  let parent = support.open_graph(mapping_graph(runs, leaf), graph.id(handle))
  let assert Ok(member) = graph.branch(parent, 1, 1, leaf)
  graph.recover(member) |> should.be_ok
  graph.await(member, within: duration.milliseconds(5000))
  |> should.equal(Ok(graph.Completed(42)))
  let assert Ok(before) = graph.snapshot(parent)
  before.receipts |> should.equal([])

  let assert Ok(_) = graph.recover(parent)
  graph.await(parent, within: duration.milliseconds(5000))
  |> should.equal(Ok(graph.Completed(Ok([42]))))
  probe.count(calls, "start") |> should.equal(2)
  restart.remove_dir(dir)
}

// --- live graph parents ---------------------------------------------------------

/// A graph parks while its managed agent calls its model, and only the
/// agent's runner is lost. Recovering the agent directly by its id through
/// the same store wakes the parked graph, which accepts the agent's answer
/// without being recovered itself.
pub fn a_parked_graph_accepts_its_directly_recovered_agent_test() {
  let calls = probe.new()
  let worker = gated_worker(calls)
  let runs = support.store()
  let runtime = worker_runtime(runs, worker)
  let assert Ok(handle) =
    graph.start(
      single_node_graph(runs, "parent", graph_agent.as_operation(runtime)),
      support.id("live-agent"),
      41,
      correlation: None,
    )
  let _ = probe.arrival(calls)
  let assert Ok(graph.Child(reference, child.Working)) =
    graph.await(handle, within: duration.milliseconds(0))
  let assert Ok(agent_runner) = restart.runner(runs, reference.child)
  restart.kill(agent_runner)

  let assert Ok(agent_run) = fabric.recover(runs, worker, Nil, reference.child)
  fabric.await(agent_run, within: duration.milliseconds(5000))
  |> should.equal(Ok(run.Finished(run.Completed(42))))
  graph.await(handle, within: duration.milliseconds(5000))
  |> should.equal(Ok(graph.Completed(42)))
  probe.count(calls, "model") |> should.equal(2)
}

/// A graph parks while its subgraph's activity runs, and only the
/// subgraph's runner is lost. Recovering the subgraph through `graph.child`
/// wakes the parked parent, which accepts its answer without being
/// recovered itself.
pub fn a_parked_graph_accepts_its_directly_recovered_subgraph_test() {
  let calls = probe.new()
  let runs = support.store()
  let leaf = single_node_graph(runs, "child", gated_increment(calls))
  let assert Ok(handle) =
    graph.start(
      single_node_graph(runs, "parent", graph.as_subgraph(leaf)),
      support.id("live-subgraph"),
      41,
      correlation: None,
    )
  let _ = probe.arrival(calls)
  let assert Ok(graph.Child(reference, child.Working)) =
    graph.await(handle, within: duration.milliseconds(0))
  let assert Ok(leaf_runner) = restart.runner(runs, reference.child)
  restart.kill(leaf_runner)

  let assert Ok(leaf_handle) = graph.child(handle, reference.activation, leaf)
  graph.recover(leaf_handle) |> should.be_ok
  graph.await(leaf_handle, within: duration.milliseconds(5000))
  |> should.equal(Ok(graph.Completed(42)))
  graph.await(handle, within: duration.milliseconds(5000))
  |> should.equal(Ok(graph.Completed(42)))
  probe.count(calls, "start") |> should.equal(2)
}
