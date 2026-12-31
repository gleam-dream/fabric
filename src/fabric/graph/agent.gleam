//// An ordinary agent as a managed graph operation. The agent owns its
//// transcript, tools and approvals. The graph owns its child attachment.
////
//// ```gleam
//// let assert Ok(agent) =
////   agent.build(fn() {
////     agent.new("researcher", model, tools(), policy)
////     |> agent.with_answer(summary_codec())
////   })
//// let assert Ok(researcher) =
////   graph_agent.new(
////     run.DefinitionId("research", 1),
////     agent,
////     input: topic_codec,
////     prompt: fn(topic) { "Research " <> topic.name },
////   )
////   |> graph_agent.runtime(runs, context: fn(_run) { ctx })
//// let node = definition.node(id, graph_agent.as_operation(researcher), ..)
//// ```
////
//// The operation's output is the agent's answer: its type and codec are
//// the agent's (`agent.with_answer`; `String` for a plain agent).
////
//// The child agent run inherits its graph parent's correlation and family
//// root, so its events join the graph's.

import fabric
import fabric/agent as worker
import fabric/graph
import fabric/graph/child
import fabric/graph/operation
import fabric/internal/answer as answers
import fabric/internal/checked_agent
import fabric/internal/controller
import fabric/internal/family
import fabric/internal/graph/agent_child
import fabric/internal/graph/attachment
import fabric/internal/graph/child_driver
import fabric/internal/graph/handle as graph_handle
import fabric/internal/graph/managed
import fabric/internal/graph/runner as graph_runner
import fabric/internal/run_id
import fabric/internal/runner
import fabric/internal/store as store_core
import fabric/internal/stored_json
import fabric/model
import fabric/run
import fabric/store
import fabric/store/backend
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import json/blueprint/codec.{type Codec}

/// An agent bound as a graph operation. Build one with `new`.
pub opaque type Definition(context, input, output) {
  Definition(
    identity: run.DefinitionId,
    agent: worker.Agent(context, output),
    input: Codec(input),
    prompt: fn(input) -> String,
  )
}

/// `agent` as the operation `identity`: the child run's prompt is
/// `prompt(input)`, and its completed answer is the operation's output,
/// encoded with the agent's answer codec. A stored answer that codec does
/// not read is an invalid result the parent must reconcile. Version
/// `identity` when the prompt, the answer's meaning or the deployed agent
/// changes. `prompt` must be pure: recovery and observation may call it
/// again. Only the agent runner performs model and tool effects.
pub fn new(
  identity: run.DefinitionId,
  agent: worker.Agent(context, output),
  input input: Codec(input),
  prompt prompt: fn(input) -> String,
) -> Definition(context, input, output) {
  Definition(identity:, agent:, input:, prompt:)
}

pub opaque type Runtime(context, input, output) {
  Runtime(
    definition: Definition(context, input, output),
    store: store.Store,
    context: fn(run.RunId) -> context,
  )
}

pub type ConfigurationError {
  ChildIdsTooLong(maximum: Int, limit: Int)
}

/// Binds `definition` to `runs`, the parent graph's store. `context` builds
/// the live context of the child agent run it is given, when the child
/// starts or recovers; it is never stored. `ChildIdsTooLong` when the
/// agent's sub-agent limits would make child run ids longer than 128
/// characters.
pub fn runtime(
  definition: Definition(context, input, output),
  runs: store.Store,
  context context: fn(run.RunId) -> context,
) -> Result(Runtime(context, input, output), ConfigurationError) {
  let admitted = checked_agent.admitted(definition.agent)
  let maximum =
    string.length(attachment.reserved_id("parent", 1))
    + suffix_length(admitted, admitted.max_depth)
  case maximum <= 128 {
    True -> Ok(Runtime(definition, runs, context))
    False -> Error(ChildIdsTooLong(maximum, 128))
  }
}

fn suffix_length(
  agent: checked_agent.Admitted(context),
  remaining: Int,
) -> Int {
  let remaining = int.min(remaining, agent.max_depth)
  case
    remaining <= 0 || agent.max_children == 0 || dict.size(agent.children) == 0
  {
    True -> 0
    False ->
      1
      + string.length(int.to_string(agent.max_children))
      + list.fold(dict.values(agent.children), 0, fn(longest, child) {
        int.max(longest, suffix_length(child, remaining - 1))
      })
  }
}

/// Parent and child use the same supervised store. Context is rebuilt when
/// starting or recovering the child, rather than stored in the graph record.
pub fn as_operation(
  runtime: Runtime(context, input, output),
) -> operation.Operation(parent_context, input, output) {
  let runs = runtime.store
  let answer = checked_agent.answer(runtime.definition.agent)
  let output = answers.codec(answer)
  managed.agent(
    runtime.definition.identity,
    runtime.definition.input,
    output,
    child_driver.Driver(
      store: fn() { store_core.pid(runs) },
      reserve: fn(parent, id, input, reservation) {
        reserve(runtime, parent, id, input, reservation, 3)
      },
      read: fn(parent, id, mode) {
        use progress <- result.map(agent_child.progress(runs, parent, id))
        case progress {
          child.Succeeded(text) if mode == child_driver.Observe ->
            case
              answers.decode(answer, text)
              |> result.try(fn(value) {
                codec.encode_json(output, value)
                |> result.map_error(codec.describe_encode_error)
              })
            {
              Ok(encoded) -> child.Succeeded(encoded)
              Error(reason) -> child.InvalidOutput(text, reason)
            }
          other -> other
        }
      },
    ),
  )
}

pub type OpenError {
  DifferentStore
  Unreadable(fabric.Error)
  InvalidAttachment
}

/// Open a retained child, including a completed one. The store and reciprocal
/// attachment must match; use the returned ordinary handle for all agent APIs.
pub fn child(
  parent: graph.Handle(parent_context, state, answer),
  activation: Int,
  runtime: Runtime(context, input, output),
) -> Result(fabric.Run(context, output), OpenError) {
  use _ <- result.try(
    case
      store_core.pid(graph_handle.store(parent)),
      store_core.pid(runtime.store)
    {
      Ok(parent_store), Ok(child_store) if parent_store == child_store -> Ok(Nil)
      _, _ -> Error(DifferentStore)
    },
  )
  let parent = child.Parent(run.id_to_string(graph.id(parent)), activation)
  let id = attachment.reserved_id(parent.run, activation)
  use handle <- result.try(
    fabric.open(
      runtime.store,
      runtime.definition.agent,
      runtime.context(run_id.from_string(id)),
      run_id.from_string(id),
    )
    |> result.map_error(Unreadable),
  )
  use snapshot <- result.try(
    fabric.snapshot(handle) |> result.map_error(Unreadable),
  )
  case snapshot.parent == Some(attachment.parent(parent)) {
    True -> Ok(handle)
    False -> Error(InvalidAttachment)
  }
}

fn reserve(
  runtime: Runtime(context, input, output),
  parent: child.Parent,
  id: String,
  encoded: String,
  reservation: child_driver.Reservation,
  tries: Int,
) -> Result(Nil, child_driver.ReserveError) {
  case reservation {
    child_driver.Cancel ->
      cancel(runtime, parent, id, tries)
      |> result.map_error(child_driver.Unavailable)
    child_driver.Start -> start(runtime, parent, id, encoded, tries)
    child_driver.Discover -> {
      use _ <- result.try(
        runner.load(runtime.store, id)
        |> result.map_error(fn(error) {
          child_driver.Unavailable(string.inspect(error))
        }),
      )
      start(runtime, parent, id, encoded, tries)
    }
  }
}

fn cancel(
  runtime: Runtime(context, input, output),
  parent: child.Parent,
  id: String,
  tries: Int,
) -> Result(Nil, String) {
  case runner.load(runtime.store, id) {
    Ok(#(_, state)) -> {
      use _ <- result.try(agent_child.check(state, parent))
      case controller.child_result(state) {
        Ok(_) -> Ok(Nil)
        Error(_) ->
          runner.cancel_unattended(
            runtime.store,
            id,
            checked_agent.facts(runtime.definition.agent).command_timeout,
            tries,
          )
          |> result.replace(Nil)
          |> result.map_error(string.inspect)
      }
    }
    Error(runner.NotFound) ->
      case tombstone(runtime, parent, id) {
        Ok(Nil) -> Ok(Nil)
        Error(Occupied) if tries > 1 -> cancel(runtime, parent, id, tries - 1)
        Error(Occupied) -> Error(string.inspect(backend.AlreadyExists))
        Error(Unwritten(reason)) -> Error(reason)
      }
    Error(error) -> Error(string.inspect(error))
  }
}

type TombstoneError {
  /// A record already holds the reserved id.
  Occupied
  Unwritten(String)
}

/// Store a terminal never-started record under the reserved `id`, so the
/// parent's link to its child names a settled run.
fn tombstone(
  runtime: Runtime(context, input, output),
  parent: child.Parent,
  id: String,
) -> Result(Nil, TombstoneError) {
  let agent = checked_agent.facts(runtime.definition.agent)
  use #(correlation, root, root_exact, ancestors) <- result.try(
    graph_runner.lineage(runtime.store, parent.run)
    |> result.map_error(fn(error) { Unwritten(string.inspect(error)) }),
  )
  let tombstone =
    controller.State(
      run: id,
      agent: agent.identity,
      incarnation: 1,
      parent: Some(attachment.parent(parent)),
      depth: 0,
      limits: controller.Limits(
        agent.max_turns,
        agent.token_budget,
        agent.max_children,
        agent.max_depth,
      ),
      turns_used: 0,
      usage: run.no_tokens(),
      model_calls: run.AllKept([]),
      transcript: [],
      initial_message_count: 0,
      history: [],
      approvals_issued: 0,
      phase: controller.NeverStarted,
      family_budget: None,
      correlation:,
      root:,
      root_exact:,
      ancestors:,
      view_elided: [],
      source: None,
    )
  use encoded <- result.try(
    store_core.encode(runtime.store, tombstone)
    |> result.map_error(fn(error) { Unwritten(string.inspect(error)) }),
  )
  case
    store_core.insert(
      runtime.store,
      id,
      encoded,
      store_core.Detached(False, False),
    )
  {
    Ok(_) -> Ok(Nil)
    Error(backend.AlreadyExists) -> Error(Occupied)
    Error(error) -> Error(Unwritten(string.inspect(error)))
  }
}

fn start(
  runtime: Runtime(context, input, output),
  parent: child.Parent,
  id: String,
  encoded: String,
  tries: Int,
) -> Result(Nil, child_driver.ReserveError) {
  let definition = runtime.definition
  use agent <- result.try(
    checked_agent.try_built(definition.agent)
    |> result.map_error(child_driver.Unavailable),
  )
  // A store that cannot write this agent's media refuses it. With no record
  // under the reserved id, nothing has run, so the refusal is definite; a
  // record already there is a child this store cannot carry on.
  let media_refused = case
    checked_agent.returns_media(checked_agent.admitted(agent))
    && !store_core.supports_media(runtime.store)
  {
    True ->
      Some("an agent whose tools return media needs agent record version 13")
    False -> None
  }
  case media_refused {
    None ->
      start_admitted(runtime, agent, parent, id, encoded, tries)
      |> result.map_error(child_driver.Unavailable)
    // Leave a never-started record, as cancellation does, so the parent's
    // link names a settled child. Only that record makes the refusal
    // definite: any other record under the id may be a child that ran.
    Some(reason) ->
      case runner.load(runtime.store, id) {
        Error(runner.NotFound) ->
          case tombstone(runtime, parent, id) {
            Ok(Nil) -> Error(child_driver.Refused(reason))
            Error(_) -> Error(child_driver.Unavailable(reason))
          }
        _ -> Error(child_driver.Unavailable(reason))
      }
  }
}

fn start_admitted(
  runtime: Runtime(context, input, output),
  agent: checked_agent.Agent(context, output),
  parent: child.Parent,
  id: String,
  encoded: String,
  tries: Int,
) -> Result(Nil, String) {
  let definition = runtime.definition
  let setup =
    runner.agent_setup(
      runtime.store,
      agent,
      runtime.context(run_id.from_string(id)),
    )
  use input <- result.try(
    stored_json.decode(definition.input, encoded)
    |> result.map_error(string.inspect),
  )
  let prompt = definition.prompt(input)
  case runner.load_checked(setup, id) {
    Ok(#(_, state)) -> {
      use _ <- result.try(agent_child.check(state, parent))
      use _ <- result.try(case state.phase, state.transcript {
        controller.NeverStarted, [] -> Ok(Nil)
        _, [model.UserMessage(saved), ..] if saved == prompt -> Ok(Nil)
        _, _ -> Error("agent prompt differs from its reserved input")
      })
      case controller.child_result(state) {
        Ok(_) -> Ok(Nil)
        Error(_) ->
          family.take_over(setup, id, 3) |> result.map_error(string.inspect)
      }
    }
    Error(runner.NotFound) -> {
      use #(correlation, root, root_exact, ancestors) <- result.try(
        graph_runner.lineage(runtime.store, parent.run)
        |> result.map_error(string.inspect),
      )
      let #(initial, effects) =
        runner.root_state(setup, id, prompt, correlation)
      let initial =
        controller.State(
          ..initial,
          parent: Some(attachment.parent(parent)),
          root:,
          root_exact:,
          ancestors:,
        )
      use _ <- result.try(
        case runner.ancestors_open(runtime.store, id, initial.parent) {
          True -> Ok(Nil)
          False -> Error("parent no longer accepts child work")
        },
      )
      case runner.launch_new(setup, initial, effects) {
        Ok(_) -> Ok(Nil)
        Error(runner.WriteFailed(backend.AlreadyExists)) if tries > 1 ->
          start_admitted(runtime, agent, parent, id, encoded, tries - 1)
        Error(runner.Unbuildable(reason)) -> Error(reason)
        Error(runner.WriteFailed(error)) -> Error(string.inspect(error))
      }
    }
    Error(error) -> Error(string.inspect(error))
  }
}
