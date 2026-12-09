//// Direct recovery of a managed child through public imports. Every public
//// path that starts a child (an agent's sub-agent, a graph's managed agent,
//// a graph's subgraph) is lost while the child works; the child is then
//// recovered through its own public handle rather than through its root,
//// and its parent must receive exactly the child's outcome, without the
//// child's work running again. Registered root recovery (the sweeper) of
//// the same paths is covered in family_lease_test and graph_sweeper_test.

import fabric
import fabric/agent.{type Agent}
import fabric/graph
import fabric/graph/agent as graph_agent
import fabric/graph/child
import fabric/graph/definition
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

/// Every process is lost while a sub-agent's model call is in flight. The
/// sub-agent is recovered directly, by its id under its own agent: it
/// issues its lost call again and completes. Its parent, which nothing
/// recovered, has no runner: the child's end waits in the store and the
/// parent's delegation is still open. Recovering the parent then applies
/// the child's stored answer without starting or calling the child again.
pub fn a_directly_recovered_sub_agent_completes_its_parent_once_test() {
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
  let assert Ok(child_run) = fabric.recover(store, researcher, Nil, child_id)
  fabric.await(child_run, within: duration.milliseconds(5000))
  |> should.equal(Ok(run.Finished(run.Completed("found"))))

  let assert Ok(root) = fabric.open(store, parent, Nil, root_id)
  fabric.await(root, within: duration.milliseconds(0))
  |> should.equal(Ok(run.Unattended))
  let assert Ok(snapshot) = fabric.snapshot(root)
  let assert [delegated] = snapshot.actions
  delegated.child |> should.equal(option.Some(child_id))
  delegated.state |> should.equal(run.Delegated)

  let assert Ok(root) = fabric.recover(store, parent, Nil, root_id)
  fabric.await(root, within: duration.milliseconds(5000))
  |> should.equal(Ok(run.Finished(run.Completed("\"found\""))))
  probe.count(calls, "child") |> should.equal(2)
  probe.count(calls, "parent") |> should.equal(2)
  restart.remove_dir(dir)
}

/// A sub-agent's id names the child, not its root: recovering it under the
/// root's agent is refused and changes nothing.
pub fn a_sub_agent_is_not_recovered_under_its_parents_agent_test() {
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
  let child_id = support.child_id(fabric.id(root), 1, "r")
  restart.crash(owner, store)

  let store = support.directory(dir)
  let assert Error(fabric.IncompatibleAgent(_)) =
    fabric.recover(store, parent, Nil, child_id)
  probe.count(calls, "child") |> should.equal(1)
  restart.remove_dir(dir)
}

/// Starts a delegating root on `a`, waits until its sub-agent calls its
/// model, then loses the sub-agent's runner and expires its lease. The
/// parked parent holds neither runner nor lease meanwhile.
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
  let child_id = support.child_id(fabric.id(root), 1, "r")
  let assert Ok(child_runner) = restart.runner(a, child_id)
  restart.kill(child_runner)
  let assert Ok(current) = memory.backend.get(run.id_to_string(child_id))
  let assert backend.Held(owner, True) = current.holder
  memory.backend.renew(owner, [run.id_to_string(child_id)], 0)
  |> should.equal(Ok([run.id_to_string(child_id)]))
  restart.runner(a, fabric.id(root)) |> should.equal(Error(Nil))
  nodes.holder(memory.backend, fabric.id(root)) |> should.equal(backend.Free)
  #(root, child_id)
}

/// On a leased store, a parked parent's sub-agent loses its runner and
/// the sub-agent is recovered directly through the parent's own store; it
/// issues its lost call again and completes. Recovering the parent then
/// applies the sub-agent's stored answer without calling it again.
pub fn a_parked_parent_applies_a_directly_recovered_sub_agent_once_test() {
  let memory = conformance.leased_memory()
  let a = nodes.node(memory.backend, "a", nodes.long)
  let calls = probe.new()
  let researcher = gated_researcher(calls)
  let parent = delegating(calls, researcher)
  let #(root, child_id) = lose_the_sub_agent(memory, a, calls, parent)

  let assert Ok(child_run) = fabric.recover(a, researcher, Nil, child_id)
  fabric.await(child_run, within: duration.milliseconds(5000))
  |> should.equal(Ok(run.Finished(run.Completed("found"))))
  let assert Ok(root) = fabric.recover(a, parent, Nil, fabric.id(root))
  fabric.await(root, within: duration.milliseconds(5000))
  |> should.equal(Ok(run.Finished(run.Completed("\"found\""))))
  probe.count(calls, "child") |> should.equal(2)
  probe.count(calls, "parent") |> should.equal(2)
}

/// The same loss, with the sub-agent recovered directly through another
/// node's store and the parent then recovered there: one call per lost
/// attempt, and the parent's one delegation takes the child's answer.
pub fn a_sub_agent_recovered_on_another_node_is_applied_by_its_parents_recovery_test() {
  let memory = conformance.leased_memory()
  let a = nodes.node(memory.backend, "a", nodes.long)
  let b = nodes.node(memory.backend, "b", nodes.long)
  let calls = probe.new()
  let researcher = gated_researcher(calls)
  let parent = delegating(calls, researcher)
  let #(root, child_id) = lose_the_sub_agent(memory, a, calls, parent)

  let assert Ok(child_run) = fabric.recover(b, researcher, Nil, child_id)
  fabric.await(child_run, within: duration.milliseconds(5000))
  |> should.equal(Ok(run.Finished(run.Completed("found"))))
  let assert Ok(root) = fabric.recover(b, parent, Nil, fabric.id(root))
  fabric.await(root, within: duration.milliseconds(5000))
  |> should.equal(Ok(run.Finished(run.Completed("\"found\""))))
  let assert Ok(snapshot) = fabric.snapshot(root)
  let assert [delegated] = snapshot.actions
  delegated.child |> should.equal(option.Some(child_id))
  probe.count(calls, "child") |> should.equal(2)
  probe.count(calls, "parent") |> should.equal(2)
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
