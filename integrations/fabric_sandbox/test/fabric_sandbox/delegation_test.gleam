//// Sub-agent workspaces copy their parent's (ADR 0002): a sub-agent's first
//// call starts from the parent's latest tree, each run writes only its own
//// copy, and the parent reads a sub-agent's files by the tree its result
//// names. A continuation starts from its source run's last tree.

import fabric
import fabric/agent
import fabric/input
import fabric/model.{FinalAnswer, ToolRequest, ToolResultMessage, UserMessage}
import fabric/policy
import fabric/run
import fabric/tool
import fabric_sandbox.{type Sandbox}
import fabric_sandbox/persistence
import fabric_sandbox/support
import fabric_sandbox/workspace
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration
import json/blueprint/codec

fn lua(id: String, code: String) -> model.ToolCall {
  model.tool_call(
    id:,
    name: "lua",
    arguments_json: json.object([#("source", json.string(code))])
      |> json.to_string,
  )
}

fn results(request: model.Request) -> List(String) {
  list.filter_map(request.messages, fn(message) {
    case message {
      ToolResultMessage(_, content) -> Ok(support.text(content))
      _ -> Error(Nil)
    }
  })
}

fn prompt(request: model.Request) -> String {
  let assert Ok(text) =
    list.find_map(request.messages, fn(message) {
      case message {
        UserMessage(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  text
}

/// The tree id a result names, wherever its tree line sits.
fn tree_of(result: String) -> String {
  let assert Ok(#(_, rest)) = string.split_once(result, "workspace tree ")
  string.slice(rest, 0, 32)
}

fn asking(calls: List(model.ToolCall)) -> model.Reply {
  ToolRequest(model.AssistantTurn("", calls, None), None)
}

/// A sub-agent that writes `out.txt`, naming its prompt and what it found
/// in its parent's `shared.txt`, then answers with its call's result.
fn writer(sandbox: Sandbox) -> agent.Agent(Nil, String) {
  let assert Ok(built) =
    agent.build(fn() {
      agent.new(
        "writer",
        model.new(fn(request) {
          case results(request) {
            [] ->
              Ok(
                asking([
                  lua(
                    "w1",
                    "fs.write('out.txt', '"
                      <> prompt(request)
                      <> " saw ' .. fs.read('shared.txt'))",
                  ),
                ]),
              )
            [done, ..] -> Ok(FinalAnswer(done, None))
          }
        }),
        [fabric_sandbox.tool(sandbox)],
        policy.always_allow(),
      )
    })
  built
}

fn handing() -> tool.Definition(String, String) {
  tool.define(
    "delegate",
    "Hands a topic to a writer.",
    {
      use topic <- codec.field("topic", codec.string(), get: fn(topic) { topic })
      codec.success(topic)
    },
    codec.string(),
  )
}

fn delegate_call(id: String, topic: String) -> model.ToolCall {
  model.tool_call(
    id:,
    name: "delegate",
    arguments_json: json.object([#("topic", json.string(topic))])
      |> json.to_string,
  )
}

pub fn parallel_sub_agents_start_from_the_parent_and_keep_their_own_writes_test() {
  let sandbox = support.sandbox()
  let runs = support.store()
  let parent =
    agent.build(fn() {
      agent.new(
        "lead",
        model.new(fn(request) {
          case results(request) {
            [] -> Ok(asking([lua("p1", "fs.write('shared.txt', 'base')")]))
            [_] ->
              Ok(
                asking([
                  delegate_call("d1", "alpha"),
                  delegate_call("d2", "beta"),
                ]),
              )
            [_, alpha, beta] ->
              Ok(
                asking([
                  lua(
                    "p2",
                    "print(fs.read_tree('" <> tree_of(alpha) <> "', 'out.txt'))
                     print(fs.read_tree('" <> tree_of(beta) <> "', 'out.txt'))
                     print(table.concat(fs.list_tree('" <> tree_of(alpha) <> "'), ','))
                     print(fs.exists('out.txt'))",
                  ),
                ]),
              )
            [_, _, _, last] -> Ok(FinalAnswer(last, None))
            _ -> panic as "unexpected turn"
          }
        }),
        [fabric_sandbox.tool(sandbox)],
        policy.always_allow(),
      )
      |> agent.with_sub_agent(handing(), to: writer(sandbox), prompt: fn(topic) {
        topic
      })
    })
  let assert Ok(parent) = parent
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
  let assert Ok(run.Finished(run.Completed(answer))) =
    fabric.await(handle, within: duration.seconds(30))
  let assert [alpha, beta, listed, exists, _tree] =
    string.split(support.text(answer), "\n")
  assert alpha == "alpha saw base"
  assert beta == "beta saw base"
  assert listed == "out.txt,shared.txt"
  // The sub-agents' writes stayed in their own copies.
  assert exists == "false"
}

/// A released sub-agent's final tree stays readable by its parent, until
/// the parent is released too.
pub fn a_released_sub_agents_tree_stays_for_its_parent_test() {
  let sandbox = support.sandbox()
  let runs = support.store()
  let trees = process.new_subject()
  let assert Ok(parent) =
    agent.build(fn() {
      agent.new(
        "lead",
        model.new(fn(request) {
          case results(request) {
            [] -> Ok(asking([lua("p1", "fs.write('shared.txt', 'base')")]))
            [_] -> Ok(asking([delegate_call("d1", "alpha")]))
            [_, alpha] -> {
              process.send(trees, tree_of(alpha))
              Ok(FinalAnswer(alpha, None))
            }
            _ -> panic as "unexpected turn"
          }
        }),
        [fabric_sandbox.tool(sandbox)],
        policy.always_allow(),
      )
      |> agent.with_sub_agent(handing(), to: writer(sandbox), prompt: fn(topic) {
        topic
      })
    })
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
    fabric.await(handle, within: duration.seconds(30))
  let assert Ok(text) = process.receive(trees, 1000)
  let assert Ok(tree) =
    fabric_sandbox.result_tree("-- workspace tree " <> text <> ": x")
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert Ok(child) =
    list.find_map(snapshot.actions, fn(action) {
      option.to_result(action.child, Nil)
    })
  fabric_sandbox.release(sandbox, child)
  let assert Ok(files) = fabric_sandbox.tree(sandbox, tree)
  assert list.key_find(files, "out.txt") == Ok(<<"alpha saw base">>)
  fabric_sandbox.release(sandbox, id)
  let assert Error(persistence.NotRetained) = fabric_sandbox.tree(sandbox, tree)
}

/// A continuation's workspace starts from its source run's last tree; the
/// source run's own tree does not change.
pub fn a_continuation_starts_from_its_source_runs_tree_test() {
  let memory = process.new_name("delegation-memory")
  let assert Ok(Nil) = persistence.start_in_memory(memory)
  let sandbox =
    fabric_sandbox.new(process.new_name("delegation-sandbox"))
    |> fabric_sandbox.with_persistence(persistence.in_memory(memory))
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let runs = support.store()
  let first = run.new_id()
  let assert [written] =
    support.run(runs, sandbox, first, ["fs.write('notes.txt', 'first')"])
  // The first run's live workspace is gone; its persisted tree remains.
  fabric_sandbox.release(sandbox, first)
  let assert Ok(coder) =
    agent.build(fn() {
      agent.new(
        "coder",
        support.scripted([
          "print(fs.read('notes.txt')); fs.write('notes.txt', 'second')",
        ]),
        [fabric_sandbox.tool(sandbox)],
        policy.always_allow(),
      )
    })
  let assert Ok(follow_on) = input.new([], "carry on")
  let assert Ok(handle) =
    fabric.start_with_input(
      runs,
      coder,
      id: run.new_id(),
      context: Nil,
      input: input.with_source(follow_on, first),
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(answer))) =
    fabric.await(handle, within: duration.seconds(30))
  let assert [seeded, printed, _tree] = string.split(support.text(answer), "\n")
  assert string.starts_with(seeded, "-- this workspace starts from tree ")
  assert string.ends_with(
    seeded,
    " of the source run " <> run.id_to_string(first),
  )
  assert printed == "first"
  // The source run's latest tree is still the one it left.
  let assert Ok(left) = fabric_sandbox.result_tree(written)
  assert persistence.in_memory(memory).latest(run.id_to_string(first))
    == Ok(Some(left))
}

/// A run starts from the run it came from once: its first call saves the
/// copy as its own, so a run whose live workspace is gone (released, or
/// lost with a restart) comes back to its own tree, not to whatever the
/// run it came from holds by then.
pub fn a_run_comes_back_to_its_own_copy_not_its_origins_test() {
  let memory = process.new_name("delegation-memory")
  let assert Ok(Nil) = persistence.start_in_memory(memory)
  let stored = persistence.in_memory(memory)
  let sandbox =
    fabric_sandbox.new(process.new_name("delegation-sandbox"))
    |> fabric_sandbox.with_persistence(stored)
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let runs = support.store()
  let origin = run.new_id()
  let assert Ok(Nil) = save(stored, origin, "v1")
  let id = run.new_id()
  let assert Ok(coder) =
    agent.build(fn() {
      agent.new(
        "coder",
        support.scripted_turns(
          [["print(fs.read('shared.txt'))"], ["print(fs.read('shared.txt'))"]],
          fn(seen) {
            case seen {
              // Between the calls the run's live workspace goes, and the
              // origin moves on.
              1 -> {
                fabric_sandbox.release(sandbox, id)
                let assert Ok(Nil) = save(stored, origin, "v2")
                Nil
              }
              _ -> Nil
            }
          },
        ),
        [fabric_sandbox.tool(sandbox)],
        policy.always_allow(),
      )
    })
  let assert Ok(follow_on) = input.new([], "carry on")
  let assert Ok(handle) =
    fabric.start_with_input(
      runs,
      coder,
      id:,
      context: Nil,
      input: input.with_source(follow_on, origin),
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(_))) =
    fabric.await(handle, within: duration.seconds(30))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert [first, second] =
    list.map(snapshot.actions, fn(action) {
      let assert run.Succeeded(content) = action.state
      support.text(content)
    })
  assert string.contains(first, "v1")
  assert string.starts_with(second, "v1\n")
}

fn save(
  stored: persistence.Persistence,
  owner: run.RunId,
  shared: String,
) -> Result(Nil, String) {
  let files = [#("shared.txt", <<shared:utf8>>)]
  let tree = workspace.tree(workspace.restore(workspace.limits(), files))
  stored.save(run.id_to_string(owner), tree, files)
}
