//// Sub-agent workspaces copy their parent's (ADR 0002): a sub-agent's first
//// call starts from the parent's latest tree, each run writes only its own
//// copy, and the parent reads a sub-agent's files by the tree its result
//// names. A continuation starts from its source run's last tree.

import fabric
import fabric/agent
import fabric/graph
import fabric/graph/agent as node
import fabric/graph/definition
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
import gleam/otp/actor
import gleam/result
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
      ToolResultMessage(_, content, _) -> Ok(support.text(content))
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
      use <- codec.record
      use topic <- codec.field("topic", codec.string(), get: fn(topic) { topic })
      codec.build(topic)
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
  assert fabric_sandbox.held(sandbox) == [#(run.id_to_string(id), 1)]
  fabric_sandbox.release(sandbox, id)
  let assert Error(persistence.NotRetained) = fabric_sandbox.tree(sandbox, tree)
  assert fabric_sandbox.held(sandbox) == []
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
  let assert Ok(saves) =
    persistence.in_memory(memory).saves(run.id_to_string(first))
  assert list.last(saves) |> result.map(fn(saved) { saved.tree }) == Ok(left)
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
      let assert run.Succeeded(content, _) = action.state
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
  let owner = run.id_to_string(owner)
  stored.save(
    persistence.Saved(
      owner:,
      root: owner,
      source: None,
      turn: 0,
      call: shared,
      started_from: tree,
      tree:,
    ),
    files,
  )
}

// Lineage, scope, reruns and release -----------------------------------------

/// A lead agent with `tools` whose model answers each request with
/// `script(results)`, delegating `handing` to `child`.
fn lead(
  sandbox: Sandbox,
  child: agent.Agent(Nil, String),
  script: fn(List(String)) -> model.Reply,
) -> agent.Agent(Nil, String) {
  let assert Ok(built) =
    agent.build(fn() {
      agent.new(
        "lead",
        model.new(fn(request) { Ok(script(results(request))) }),
        [fabric_sandbox.tool(sandbox)],
        policy.always_allow(),
      )
      |> agent.with_sub_agent(handing(), to: child, prompt: fn(topic) { topic })
      |> agent.with_max_depth(2)
    })
  built
}

/// Runs `agent` as the root run `id` and returns its answer and the
/// sub-agent runs it started, in the order of its actions.
fn finish_with(
  runs,
  agent: agent.Agent(Nil, String),
  id: run.RunId,
) -> #(String, List(run.RunId)) {
  let assert Ok(handle) =
    fabric.start(
      runs,
      agent,
      id:,
      context: Nil,
      prompt: "go",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(answer))) =
    fabric.await(handle, within: duration.seconds(30))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  #(
    answer,
    list.filter_map(snapshot.actions, fn(action) {
      option.to_result(action.child, Nil)
    }),
  )
}

fn finish(runs, agent: agent.Agent(Nil, String), id: run.RunId) -> String {
  finish_with(runs, agent, id).0
}

fn in_memory_sandbox() -> #(Sandbox, persistence.Persistence) {
  let memory = process.new_name("delegation-memory")
  let assert Ok(Nil) = persistence.start_in_memory(memory)
  let stored = persistence.in_memory(memory)
  let sandbox =
    fabric_sandbox.new(process.new_name("delegation-sandbox"))
    |> fabric_sandbox.with_persistence(stored)
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  #(sandbox, stored)
}

/// A writer whose model first waits until `ready()`.
fn waiting_writer(
  sandbox: Sandbox,
  ready: fn() -> Bool,
) -> agent.Agent(Nil, String) {
  let assert Ok(built) =
    agent.build(fn() {
      agent.new(
        "writer",
        model.new(fn(request) {
          case results(request) {
            [] -> {
              wait_until(ready, 100)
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
            }
            [done, ..] -> Ok(FinalAnswer(done, None))
          }
        }),
        [fabric_sandbox.tool(sandbox)],
        policy.always_allow(),
      )
    })
  built
}

fn wait_until(ready: fn() -> Bool, tries: Int) -> Nil {
  case ready() || tries <= 0 {
    True -> Nil
    False -> {
      process.sleep(20)
      wait_until(ready, tries - 1)
    }
  }
}

/// A parent's writes in the delegating turn stay out of the sub-agents of
/// that turn: a sub-agent starts from the tree the turn before left.
pub fn same_turn_parent_writes_stay_out_of_that_turns_sub_agents_test() {
  let #(sandbox, stored) = in_memory_sandbox()
  let runs = support.store()
  let id = run.new_id()
  // The sub-agent calls only once the parent's write of the same turn is
  // saved.
  let ready = fn() {
    case stored.saves(run.id_to_string(id)) {
      Ok(saves) -> list.any(saves, fn(saved) { saved.turn == 2 })
      Error(_) -> False
    }
  }
  let parent =
    lead(sandbox, waiting_writer(sandbox, ready), fn(seen) {
      case seen {
        [] -> asking([lua("p1", "fs.write('shared.txt', 'base')")])
        [_] ->
          asking([
            lua("p2", "fs.write('shared.txt', 'changed')"),
            delegate_call("d1", "alpha"),
          ])
        [_, _, alpha] ->
          asking([
            lua(
              "p3",
              "print(fs.read_tree('" <> tree_of(alpha) <> "', 'out.txt'))
               print(fs.read('shared.txt'))",
            ),
          ])
        [_, _, _, last] -> FinalAnswer(last, None)
        _ -> panic as "unexpected turn"
      }
    })
  let assert [seen, own, _tree] =
    string.split(support.text(finish(runs, parent, id)), "\n")
  assert seen == "alpha saw base"
  assert own == "changed"
}

/// On a node that holds nothing of the parent, a sub-agent seeds from the
/// parent's latest save made in a turn before the delegating turn.
pub fn a_sub_agent_seeds_from_the_parents_saves_before_its_turn_test() {
  let #(sandbox, stored) = in_memory_sandbox()
  // The sub-agent's calls go to another sandbox over the same persistence,
  // as on a node that restarted.
  let elsewhere =
    fabric_sandbox.new(process.new_name("delegation-sandbox"))
    |> fabric_sandbox.with_persistence(stored)
  let assert Ok(Nil) = fabric_sandbox.start(elsewhere)
  let runs = support.store()
  let id = run.new_id()
  let ready = fn() {
    case stored.saves(run.id_to_string(id)) {
      Ok(saves) -> list.any(saves, fn(saved) { saved.turn == 2 })
      Error(_) -> False
    }
  }
  let parent =
    lead(sandbox, waiting_writer(elsewhere, ready), fn(seen) {
      case seen {
        [] -> asking([lua("p1", "fs.write('shared.txt', 'base')")])
        [_] ->
          asking([
            lua("p2", "fs.write('shared.txt', 'changed')"),
            delegate_call("d1", "alpha"),
          ])
        [_, _, alpha] -> FinalAnswer(alpha, None)
        _ -> panic as "unexpected turn"
      }
    })
  let answer = finish(runs, parent, id)
  let assert [seeded, _tree] = string.split(support.text(answer), "\n")
  assert string.ends_with(seeded, " of the parent run " <> run.id_to_string(id))
  let assert Ok(tree) = fabric_sandbox.result_tree(support.text(answer))
  let assert Ok(files) = fabric_sandbox.tree(elsewhere, tree)
  assert list.key_find(files, "out.txt") == Ok(<<"alpha saw base">>)
}

/// A sub-agent whose parent has no tree starts from the parent's own seed:
/// here the grandparent's tree.
pub fn a_parent_with_no_tree_passes_its_seed_on_test() {
  let sandbox = support.sandbox()
  let runs = support.store()
  let middle =
    lead(sandbox, writer(sandbox), fn(seen) {
      case seen {
        [] -> asking([delegate_call("m1", "alpha")])
        [done, ..] -> FinalAnswer(done, None)
      }
    })
  let root =
    lead(sandbox, middle, fn(seen) {
      case seen {
        [] -> asking([lua("p1", "fs.write('shared.txt', 'base')")])
        [_] -> asking([delegate_call("d1", "x")])
        [_, done] ->
          asking([
            lua(
              "p2",
              "print(fs.read_tree('" <> tree_of(done) <> "', 'out.txt'))",
            ),
          ])
        [_, _, last] -> FinalAnswer(last, None)
        _ -> panic as "unexpected turn"
      }
    })
  let assert [seen, _tree] =
    string.split(support.text(finish(runs, root, run.new_id())), "\n")
  assert seen == "alpha saw base"
}

/// A sub-agent of a continuation that has no tree starts from the source
/// run's last tree, and the continuation reads the source's trees.
pub fn a_continuations_sub_agent_starts_from_the_source_test() {
  let #(sandbox, _) = in_memory_sandbox()
  let runs = support.store()
  let first = run.new_id()
  let assert [written] =
    support.run(runs, sandbox, first, ["fs.write('shared.txt', 'base')"])
  fabric_sandbox.release(sandbox, first)
  let follow =
    lead(sandbox, writer(sandbox), fn(seen) {
      case seen {
        [] -> asking([delegate_call("d1", "alpha")])
        [done] ->
          asking([
            lua("p1", "print(fs.read_tree('" <> tree_of(done) <> "', 'out.txt'))
               print(fs.read_tree('" <> tree_of(written) <> "', 'shared.txt'))"),
          ])
        [_, last] -> FinalAnswer(last, None)
        _ -> panic as "unexpected turn"
      }
    })
  let assert Ok(start) = input.new([], "go on")
  let assert Ok(handle) =
    fabric.start_with_input(
      runs,
      follow,
      id: run.new_id(),
      context: Nil,
      input: input.with_source(start, first),
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(answer))) =
    fabric.await(handle, within: duration.seconds(30))
  let assert [seeded, seen, source, _tree] =
    string.split(support.text(answer), "\n")
  // The continuation itself had no tree either.
  assert string.ends_with(
    seeded,
    " of the source run " <> run.id_to_string(first),
  )
  assert seen == "alpha saw base"
  assert source == "base"
}

/// With no persistence, a continuation whose source is no longer held
/// starts empty and says so.
pub fn a_continuation_of_a_source_no_longer_held_says_so_test() {
  let sandbox = support.sandbox()
  let runs = support.store()
  let first = run.new_id()
  let assert [_] = support.run(runs, sandbox, first, ["fs.write('a', '1')"])
  fabric_sandbox.release(sandbox, first)
  let assert Ok(coder) =
    agent.build(fn() {
      agent.new(
        "coder",
        support.scripted(["print(fs.exists('a'))"]),
        [fabric_sandbox.tool(sandbox)],
        policy.always_allow(),
      )
    })
  let assert Ok(start) = input.new([], "carry on")
  let assert Ok(handle) =
    fabric.start_with_input(
      runs,
      coder,
      id: run.new_id(),
      context: Nil,
      input: input.with_source(start, first),
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(answer))) =
    fabric.await(handle, within: duration.seconds(30))
  let assert [note, printed, _tree] = string.split(support.text(answer), "\n")
  assert note
    == "-- no workspace tree of the source run "
    <> run.id_to_string(first)
    <> " is held; this workspace starts empty"
  assert printed == "false"
}

const missing = "0123456789abcdef0123456789abcdef"

/// What a run of another family reads for `tree`, and for a tree no one
/// holds.
fn foreign_reads(sandbox: Sandbox, tree: String) -> #(String, String) {
  let runs = support.store()
  let assert [theirs, nobodys] =
    support.run(runs, sandbox, run.new_id(), [
      "print(pcall(fs.read_tree, '" <> tree <> "', 'a'))",
      "print(pcall(fs.read_tree, '" <> missing <> "', 'a'))",
    ])
  let first_line = fn(text) {
    let assert [line, ..] = string.split(text, "\n")
    line
  }
  #(first_line(theirs), first_line(nobodys))
}

/// A tree of another family reads exactly as a tree that is not held.
pub fn a_tree_outside_the_family_reads_as_missing_test() {
  let sandbox = support.sandbox()
  let runs = support.store()
  let assert [written] =
    support.run(runs, sandbox, run.new_id(), ["fs.write('a', 'secret')"])
  let tree = tree_of(written)
  let #(theirs, nobodys) = foreign_reads(sandbox, tree)
  assert string.replace(theirs, tree, missing) == nobodys
  assert string.contains(nobodys, "the tree " <> missing <> " is not available")
}

/// A tree scope widens what a run reads beyond its family.
pub fn a_tree_scope_widens_reads_test() {
  let sandbox =
    fabric_sandbox.new(process.new_name("delegation-sandbox"))
    |> fabric_sandbox.with_tree_scope(fn(_, _) { True })
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let runs = support.store()
  let assert [written] =
    support.run(runs, sandbox, run.new_id(), ["fs.write('a', 'secret')"])
  let #(theirs, _) = foreign_reads(sandbox, tree_of(written))
  assert theirs == "true\tsecret"
}

/// The answer of a run `id` that carries on from `source` and evaluates
/// `code` in one call.
fn carry_on(
  sandbox: Sandbox,
  id: run.RunId,
  source: run.RunId,
  code: String,
) -> String {
  let assert Ok(coder) =
    agent.build(fn() {
      agent.new(
        "coder",
        support.scripted([code]),
        [fabric_sandbox.tool(sandbox)],
        policy.always_allow(),
      )
    })
  let assert Ok(start) = input.new([], "carry on")
  let assert Ok(handle) =
    fabric.start_with_input(
      support.store(),
      coder,
      id:,
      context: Nil,
      input: input.with_source(start, source),
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(answer))) =
    fabric.await(handle, within: duration.seconds(30))
  answer
}

/// A live tree the run may read, as its source's or by the sandbox's scope,
/// is read from the sandbox alone: storage that never answers a load does
/// not hold the read up.
pub fn a_live_tree_in_scope_never_waits_for_storage_test() {
  let loads = process.new_subject()
  let stored =
    persistence.Persistence(
      save: fn(_, _) { Ok(Nil) },
      saves: fn(_) { Ok([]) },
      load: fn(tree) {
        process.send(loads, workspace.tree_to_string(tree))
        process.receive_forever(process.new_subject())
      },
    )
  use #(source, scope) <- list.each([
    #(Some(run.new_id()), fn(_, _) { False }),
    #(None, fn(_, _) { True }),
  ])
  let sandbox =
    fabric_sandbox.new(process.new_name("delegation-sandbox"))
    |> fabric_sandbox.with_persistence(stored)
    |> fabric_sandbox.with_tree_scope(scope)
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let writer = option.unwrap(source, run.new_id())
  let assert [written] =
    support.run(support.store(), sandbox, writer, ["fs.write('a', 'shared')"])
  let code =
    "print(fs.read_tree('"
    <> tree_of(written)
    <> "', 'a'))\nprint(fs.list_tree('"
    <> tree_of(written)
    <> "')[1])"
  let answer = process.new_subject()
  process.spawn(fn() {
    process.send(
      answer,
      carry_on(sandbox, run.new_id(), option.unwrap(source, run.new_id()), code),
    )
  })
  let answered = process.receive(answer, 5000)
  assert process.receive(loads, 0) == Error(Nil)
  let assert Ok(text) = answered
  assert string.contains(text, "shared\na\n")
}

/// A run reads a saved tree of its own while the lookup of the runs it
/// carries on from fails.
pub fn a_runs_own_saved_tree_is_read_while_its_source_is_unknown_test() {
  let id = run.new_id()
  let me = run.id_to_string(id)
  let empty = workspace.tree(workspace.new(workspace.limits()))
  let mine =
    persistence.Saved(
      owner: me,
      root: me,
      source: None,
      turn: 0,
      call: "earlier",
      started_from: empty,
      tree: empty,
    )
  let stored =
    persistence.Persistence(
      save: fn(_, _) { Ok(Nil) },
      saves: fn(owner) {
        case owner == me {
          True -> Ok([mine])
          False -> Error("storage down")
        }
      },
      load: fn(_) { Ok(persistence.Stored([#("a", <<"mine">>)], [mine])) },
    )
  let sandbox =
    fabric_sandbox.new(process.new_name("delegation-sandbox"))
    |> fabric_sandbox.with_persistence(stored)
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let answer =
    carry_on(
      sandbox,
      id,
      run.new_id(),
      "print(fs.read_tree('00000000000000000000000000000001', 'a'))",
    )
  assert string.contains(answer, "mine\n")
}

/// While the saves of the source run cannot be read, the runs beyond it are
/// not known: a tree one of them may have left could not be read, and a tree
/// no one holds answers the same.
pub fn a_tree_reads_as_unreadable_while_the_source_is_unknown_test() {
  let id = run.new_id()
  let me = run.id_to_string(id)
  let empty = workspace.tree(workspace.new(workspace.limits()))
  let left_by = fn(owner) {
    persistence.Saved(
      owner:,
      root: owner,
      source: None,
      turn: 0,
      call: "earlier",
      started_from: empty,
      tree: empty,
    )
  }
  let held = "00000000000000000000000000000001"
  let stored =
    persistence.Persistence(
      save: fn(_, _) { Ok(Nil) },
      saves: fn(owner) {
        case owner == me {
          True -> Ok([left_by(me)])
          False -> Error("storage down")
        }
      },
      load: fn(tree) {
        case workspace.tree_to_string(tree) == held {
          True ->
            Ok(persistence.Stored([#("a", <<"1">>)], [left_by("earlier")]))
          False -> Error(persistence.NotRetained)
        }
      },
    )
  let sandbox =
    fabric_sandbox.new(process.new_name("delegation-sandbox"))
    |> fabric_sandbox.with_persistence(stored)
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let read = fn(tree) { "print(pcall(fs.read_tree, '" <> tree <> "', 'a'))\n" }
  let answer = carry_on(sandbox, id, run.new_id(), read(held) <> read(missing))
  let assert [theirs, nobodys, ..] = string.split(answer, "\n")
  assert string.contains(
    theirs,
    "the tree " <> held <> " could not be read: storage down",
  )
  assert string.replace(theirs, held, missing) == nobodys
}

/// A lookup of the source run that fails once and would then succeed decides
/// a read the same way for a tree another family's live workspace holds as
/// for a tree no one holds.
pub fn a_brief_lookup_failure_does_not_tell_a_held_tree_apart_test() {
  let id = run.new_id()
  let me = run.id_to_string(id)
  let source = run.new_id()
  let failing = failing_once()
  let empty = workspace.tree(workspace.new(workspace.limits()))
  let mine =
    persistence.Saved(
      owner: me,
      root: me,
      source: None,
      turn: 0,
      call: "earlier",
      started_from: empty,
      tree: empty,
    )
  let own = [
    "00000000000000000000000000000001", "00000000000000000000000000000002",
  ]
  let assert [first, second] = own
  let stored =
    persistence.Persistence(
      save: fn(_, _) { Ok(Nil) },
      saves: fn(owner) {
        case owner == me, owner == run.id_to_string(source) {
          True, _ -> Ok([mine])
          _, True ->
            case process.call(failing, 1000, Take) {
              True -> Error("storage down")
              False -> Ok([])
            }
          _, _ -> Ok([])
        }
      },
      // A read looks the source up before it loads, so loading a tree of the
      // run's own arms the failure for the read after it. A call loads a
      // tree once, so each read is armed by its own.
      load: fn(tree) {
        case list.contains(own, workspace.tree_to_string(tree)) {
          True -> {
            process.send(failing, Arm)
            Ok(persistence.Stored([#("a", <<"1">>)], [mine]))
          }
          False -> Error(persistence.NotRetained)
        }
      },
    )
  let sandbox =
    fabric_sandbox.new(process.new_name("delegation-sandbox"))
    |> fabric_sandbox.with_persistence(stored)
  let assert Ok(Nil) = fabric_sandbox.start(sandbox)
  let assert [written] =
    support.run(support.store(), sandbox, run.new_id(), [
      "fs.write('a', 'secret')",
    ])
  let held = tree_of(written)
  let read = fn(arming, tree) {
    "fs.read_tree('"
    <> arming
    <> "', 'a')\nprint(pcall(fs.read_tree, '"
    <> tree
    <> "', 'a'))\n"
  }
  let answer =
    carry_on(sandbox, id, source, read(first, held) <> read(second, missing))
  let assert [theirs, nobodys, ..] = string.split(answer, "\n")
  assert string.contains(
    nobodys,
    "the tree " <> missing <> " could not be read: storage down",
  )
  assert string.replace(theirs, held, missing) == nobodys
}

type Failing {
  Arm
  /// Answers whether this lookup fails; the next one does not.
  Take(reply: process.Subject(Bool))
}

fn failing_once() -> process.Subject(Failing) {
  let assert Ok(started) =
    actor.new(False)
    |> actor.on_message(fn(armed, message) {
      case message {
        Arm -> actor.continue(True)
        Take(reply) -> {
          process.send(reply, armed)
          actor.continue(False)
        }
      }
    })
    |> actor.start
  started.data
}

const counter =
  "local n = fs.exists('n') and math.floor(tonumber(fs.read('n'))) or 0
fs.write('n', tostring(n + 1))
print(n + 1)"

/// A rerun of an action, whether its task died or its node restarted,
/// starts from the tree the action started from, not from what its first
/// attempt saved: the workspace sees the action once.
pub fn a_rerun_of_an_action_starts_from_where_it_started_test() {
  let #(sandbox, stored) = in_memory_sandbox()
  let id = run.new_id()
  let assert [first] = support.run(support.store(), sandbox, id, [counter])
  // The same action again, while the sandbox holds what it started from.
  let assert [again] = support.run(support.store(), sandbox, id, [counter])
  // And on a new node: a new sandbox over the same persistence.
  let restarted =
    fabric_sandbox.new(process.new_name("delegation-sandbox"))
    |> fabric_sandbox.with_persistence(stored)
  let assert Ok(Nil) = fabric_sandbox.start(restarted)
  let assert [recovered] =
    support.run(support.store(), restarted, id, [counter])
  assert string.starts_with(first, "1\n")
  assert string.starts_with(again, "1\n")
  assert string.starts_with(recovered, "1\n")
  // A later action of the run builds on the action's tree.
  let assert [_, next] =
    support.run(support.store(), restarted, id, [counter, counter])
  assert string.starts_with(next, "2\n")
}

/// A rerun whose starting tree is no longer held fails, leaving the
/// workspace as it is, rather than start from another tree and apply the
/// action twice or drop the run's files.
pub fn a_rerun_without_its_starting_tree_fails_test() {
  let #(sandbox, stored) = in_memory_sandbox()
  let first = run.new_id()
  let assert [_] = support.run(support.store(), sandbox, first, [counter])
  let follow = run.new_id()
  // The continuation's call starts from the source's tree.
  let assert [ran] = continue_from(sandbox, first, follow)
  assert string.contains(ran, "\n2\n")
  let assert Ok(saves) = stored.saves(run.id_to_string(follow))
  let assert [saved] = saves
  // A new node whose storage no longer holds that starting tree.
  let forgetting =
    persistence.Persistence(..stored, load: fn(tree) {
      case tree == saved.started_from {
        True -> Error(persistence.NotRetained)
        False -> stored.load(tree)
      }
    })
  let restarted =
    fabric_sandbox.new(process.new_name("delegation-sandbox"))
    |> fabric_sandbox.with_persistence(forgetting)
  let assert Ok(Nil) = fabric_sandbox.start(restarted)
  let assert [again] = continue_from(restarted, first, follow)
  assert string.starts_with(again, "failed: ")
  assert string.contains(again, "no longer held")
  // The run's latest tree is still the one its first attempt saved.
  let assert Ok(after) = stored.saves(run.id_to_string(follow))
  assert list.map(after, fn(saved) { saved.tree }) == [saved.tree]
}

/// Runs `follow` as a continuation of `source` with one `counter` call and
/// returns each call's result text.
fn continue_from(
  sandbox: Sandbox,
  source: run.RunId,
  follow: run.RunId,
) -> List(String) {
  let assert Ok(coder) =
    agent.build(fn() {
      agent.new(
        "coder",
        support.scripted([counter]),
        [fabric_sandbox.tool(sandbox)],
        policy.always_allow(),
      )
    })
  let assert Ok(start) = input.new([], "carry on")
  let assert Ok(handle) =
    fabric.start_with_input(
      support.store(),
      coder,
      id: follow,
      context: Nil,
      input: input.with_source(start, source),
      correlation: None,
    )
  let assert Ok(_) = fabric.await(handle, within: duration.seconds(30))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  list.map(snapshot.actions, fn(action) {
    case action.state {
      run.Succeeded(content, _) -> support.text(content)
      run.ToolFailed(content) -> "failed: " <> support.text(content)
      other -> "unexpected: " <> run.describe_action_state(other)
    }
  })
}

/// A lead whose two sub-agents write the same tree, released in `order`.
fn released_in_order(child_first: Bool) -> Nil {
  let sandbox = support.sandbox()
  let runs = support.store()
  let id = run.new_id()
  let parent =
    lead(sandbox, writer(sandbox), fn(seen) {
      case seen {
        [] -> asking([lua("p1", "fs.write('shared.txt', 'base')")])
        [_] ->
          asking([delegate_call("d1", "alpha"), delegate_call("d2", "alpha")])
        [_, alpha, _] -> FinalAnswer(alpha, None)
        _ -> panic as "unexpected turn"
      }
    })
  let #(answer, subs) = finish_with(runs, parent, id)
  let assert Ok(tree) = fabric_sandbox.result_tree(support.text(answer))
  case child_first {
    True -> {
      list.each(subs, fabric_sandbox.release(sandbox, _))
      // Both sub-agents left the same tree: the parent keeps it once.
      assert fabric_sandbox.held(sandbox) == [#(run.id_to_string(id), 1)]
      let assert Ok(_) = fabric_sandbox.tree(sandbox, tree)
      fabric_sandbox.release(sandbox, id)
    }
    False -> {
      fabric_sandbox.release(sandbox, id)
      list.each(subs, fabric_sandbox.release(sandbox, _))
    }
  }
  let assert Error(persistence.NotRetained) = fabric_sandbox.tree(sandbox, tree)
  assert fabric_sandbox.held(sandbox) == []
}

pub fn sub_agents_released_before_their_parent_leave_nothing_test() {
  released_in_order(True)
}

pub fn sub_agents_released_after_their_parent_leave_nothing_test() {
  released_in_order(False)
}

/// Releasing a source run and its continuation, in either order, leaves
/// nothing held.
pub fn a_released_continuation_leaves_nothing_test() {
  list.each([True, False], fn(source_first) {
    let sandbox = support.sandbox()
    let runs = support.store()
    let first = run.new_id()
    let assert [_] = support.run(runs, sandbox, first, ["fs.write('a', '1')"])
    let assert Ok(coder) =
      agent.build(fn() {
        agent.new(
          "coder",
          support.scripted(["fs.write('a', '2')"]),
          [fabric_sandbox.tool(sandbox)],
          policy.always_allow(),
        )
      })
    let assert Ok(start) = input.new([], "carry on")
    let follow = run.new_id()
    let assert Ok(handle) =
      fabric.start_with_input(
        runs,
        coder,
        id: follow,
        context: Nil,
        input: input.with_source(start, first),
        correlation: None,
      )
    let assert Ok(run.Finished(run.Completed(_))) =
      fabric.await(handle, within: duration.seconds(30))
    case source_first {
      True -> {
        fabric_sandbox.release(sandbox, first)
        fabric_sandbox.release(sandbox, follow)
      }
      False -> {
        fabric_sandbox.release(sandbox, follow)
        fabric_sandbox.release(sandbox, first)
      }
    }
    assert fabric_sandbox.held(sandbox) == []
  })
}

/// An agent run by a graph node starts empty, and its release leaves
/// nothing held: a graph has no workspace to keep its tree for.
pub fn a_released_graph_child_leaves_nothing_test() {
  let sandbox = support.sandbox()
  let runs = support.store()
  let assert Ok(coder) =
    agent.build(fn() {
      agent.new(
        "coder",
        support.scripted(["print(#fs.list()); fs.write('a', '1')"]),
        [fabric_sandbox.tool(sandbox)],
        policy.always_allow(),
      )
    })
  let assert Ok(runtime) =
    node.new(
      run.DefinitionId("coder", 1),
      coder,
      input: codec.int(),
      prompt: fn(_) { "go" },
    )
    |> node.runtime(runs, context: fn(_) { Nil })
  let id = definition.node_id("agent")
  let assert Ok(owner) =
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
    graph.new(owner, runs, fn(_) { Nil }, fn(_, _) { Ok(policy.Allow) })
    |> graph.build
  let assert Ok(handle) = graph.start(owner, run.new_id(), 0, correlation: None)
  let assert Ok(graph.Completed(1)) =
    graph.await(handle, within: duration.seconds(30))
  let assert Ok(child) = node.child(handle, 1, runtime)
  let assert Ok(snapshot) = fabric.snapshot(child)
  let assert [action] = snapshot.actions
  let assert run.Succeeded(content, _) = action.state
  assert string.starts_with(support.text(content), "0\n")
  fabric_sandbox.release(sandbox, snapshot.run)
  assert fabric_sandbox.held(sandbox) == []
}
