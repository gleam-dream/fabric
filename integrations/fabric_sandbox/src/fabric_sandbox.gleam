//// A sandbox gives each run of a Fabric agent a workspace of files and one
//// tool, `lua`, that runs Lua code over it (`fabric_sandbox/lua`).
////
//// The sandbox process holds every run's live workspace and lets one call
//// at a time use it; the call itself, its evaluation and its persistence
//// run in the tool's own task. A tool result ends with a line naming the
//// workspace tree the call produced (`result_tree` reads it), and `tree`
//// returns a named tree while it is held, live or persisted.
////
//// A run's first call starts from the run's own latest persisted tree. A
//// run that has none starts from the tree of the run it came from: a
//// sub-agent run from its parent's latest tree (`tool.Call.parent`), a
//// continuation from its source run's last tree (`tool.Call.source`),
//// else empty. Each run then writes only its own copy, so sub-agents
//// working at once never see each other's writes. The parent reads a
//// sub-agent's files by the tree its result names, with
//// `fs.read_tree(tree, path)` and `fs.list_tree(tree, prefix)` in Lua, and
//// a released sub-agent's final tree stays held for its parent until the
//// parent is released.

import fabric/run
import fabric/tool
import fabric_sandbox/internal/ask
import fabric_sandbox/lua.{type Bounds}
import fabric_sandbox/persistence.{
  type Files, type LoadError, type Persistence, LoadUnavailable, NotRetained,
}
import fabric_sandbox/workspace.{type Limits, type TreeId, type Workspace}
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Name, type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/supervision.{type ChildSpecification}
import gleam/result
import gleam/string
import json/blueprint/codec

/// The workspace file that holds a call's whole output when its result
/// shows only part of it.
pub const output_file = ".sandbox/output.txt"

/// How a sandbox is reached and bounded. Small enough to capture in an
/// agent's builder: it holds a name, not a process.
pub opaque type Sandbox {
  Sandbox(
    name: Name(Message),
    persistence: Persistence,
    limits: Limits,
    bounds: Bounds,
  )
}

/// A message to the sandbox process.
pub opaque type Message {
  Checkout(
    owner: String,
    origin: Option(String),
    caller: Pid,
    reply: Subject(Lease),
  )
  Return(owner: String, caller: Pid, workspace: Option(Workspace))
  Release(owner: String)
  Find(tree: TreeId, reply: Subject(Option(Workspace)))
  Down(process.Down)
}

type Lease {
  Live(Workspace)
  /// The run's workspace is not live. `origin` is the live workspace of the
  /// run it came from, if that one is live.
  Unloaded(origin: Option(Workspace))
}

type Owner {
  Owner(
    workspace: Option(#(Workspace, TreeId)),
    holder: Option(#(Pid, Monitor)),
    waiting: List(#(Pid, Monitor, Subject(Lease))),
    drop: Bool,
    /// The run this run came from (its parent, else its source), as its
    /// calls named it.
    origin: Option(String),
    /// The final trees of released runs that came from this one, held
    /// until this run is released.
    kept: List(#(TreeId, Workspace)),
  )
}

fn new_owner(origin: Option(String)) -> Owner {
  Owner(None, None, [], False, origin, [])
}

/// A sandbox registered under `name`, with `persistence.none()`, the
/// default workspace limits (`workspace.limits`) and the default bounds
/// (`lua.bounds`). Start it with `start` or `supervised`.
pub fn new(name: Name(Message)) -> Sandbox {
  Sandbox(
    name:,
    persistence: persistence.none(),
    limits: workspace.limits(),
    bounds: lua.bounds(),
  )
}

pub fn with_persistence(sandbox: Sandbox, persistence: Persistence) -> Sandbox {
  Sandbox(..sandbox, persistence:)
}

pub fn with_limits(sandbox: Sandbox, limits: Limits) -> Sandbox {
  Sandbox(..sandbox, limits:)
}

pub fn with_bounds(sandbox: Sandbox, bounds: Bounds) -> Sandbox {
  Sandbox(..sandbox, bounds:)
}

/// Starts the sandbox process, linked to the caller.
pub fn start(sandbox: Sandbox) -> Result(Nil, actor.StartError) {
  builder(sandbox) |> actor.start |> result.replace(Nil)
}

/// The sandbox process as a supervised child. Live workspaces die with it;
/// persisted trees do not.
pub fn supervised(sandbox: Sandbox) -> ChildSpecification(Nil) {
  supervision.worker(fn() {
    builder(sandbox)
    |> actor.start
    |> result.map(fn(started) { actor.Started(..started, data: Nil) })
  })
}

/// Drops a run's live workspace, once no call is using it. Its persisted
/// trees stay; a later call of the run starts from the latest of them. The
/// final tree of a run that came from another (a sub-agent run, or a
/// continuation) stays held for that run, which reads it with
/// `fs.read_tree`, until that run is released in turn; releasing a run
/// drops the trees held for it.
pub fn release(sandbox: Sandbox, run: run.RunId) -> Nil {
  process.send(
    process.named_subject(sandbox.name),
    Release(run.id_to_string(run)),
  )
}

/// The files of a tree a tool result named, from a live workspace or from
/// persistence. A tree held by neither is `NotRetained`.
/// A sandbox that does not answer within 5 seconds is `LoadUnavailable`,
/// since it may hold the tree.
pub fn tree(sandbox: Sandbox, tree: TreeId) -> Result(Files, LoadError) {
  let live = case process.named(sandbox.name) {
    Error(Nil) -> Ok(None)
    Ok(_) -> ask.ask(sandbox.name, 5000, Find(tree, _))
  }
  case live {
    Ok(Some(found)) -> Ok(workspace.files(found))
    Ok(None) -> sandbox.persistence.load(tree)
    Error(Nil) -> Error(LoadUnavailable("the sandbox did not answer"))
  }
}

/// The tree with the id text `id`, as a Lua call reads it.
fn tree_workspace(sandbox: Sandbox, id: String) -> Result(Workspace, String) {
  case workspace.parse_tree(id) {
    Error(Nil) -> Error("no tree has the id " <> id)
    Ok(tree_id) ->
      case tree(sandbox, tree_id) {
        Ok(files) -> Ok(workspace.restore(sandbox.limits, files))
        Error(NotRetained) -> Error("the tree " <> id <> " is no longer held")
        Error(LoadUnavailable(reason)) ->
          Error("the tree " <> id <> " could not be read: " <> reason)
      }
  }
}

/// The tree a `lua` tool result names, from its last line.
pub fn result_tree(result: String) -> Result(TreeId, Nil) {
  let lines = string.split(result, "\n")
  use last <- result.try(list.last(lines))
  case last {
    "-- workspace tree " <> rest ->
      case string.split_once(rest, ":") {
        Ok(#(id, _)) -> workspace.parse_tree(id)
        Error(Nil) -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// The `lua` tool, for an agent's tool list. Each run has its own
/// workspace, keyed by its run id; calls of one run take turns.
pub fn tool(sandbox: Sandbox) -> tool.Tool(context) {
  tool.define("lua", description(sandbox), input(), codec.string())
  |> tool.bind(
    fn(_context, call: tool.Call, source: String) {
      call_lua(sandbox, call, source)
    },
    tool.Explain,
  )
}

fn input() -> codec.Codec(String) {
  use source <- codec.field("source", codec.string(), get: fn(source) { source })
  codec.success(source)
}

fn description(sandbox: Sandbox) -> String {
  let bounds = sandbox.bounds
  "Runs Lua code over this run's workspace of files, which persists between calls. "
  <> "The Lua is Luerl's Lua 5.3, without coroutines, goto, table.move or string.pack. "
  <> "fs.read(path) returns a file's text; fs.write(path, text) creates or replaces it; "
  <> "fs.delete(path); fs.exists(path); fs.list([prefix]) returns the sorted paths. "
  <> "fs.read_tree(tree, path) and fs.list_tree(tree, [prefix]) read another tree, read only, by the id a result names, such as a sub-agent's; a sub-agent's workspace starts as a copy of yours. "
  <> "Paths are relative, like notes/todo.md. The result is what print() writes, then the "
  <> "values the code returns. No network, OS or real files. Each call has "
  <> int.to_string(lua.timeout_ms(bounds) / 1000)
  <> " s; a result shows "
  <> int.to_string(lua.output_bytes(bounds))
  <> " bytes of output and keeps the output in "
  <> output_file
  <> ", up to the file limit, until a later call's output fits."
}

fn call_lua(
  sandbox: Sandbox,
  call: tool.Call,
  code: String,
) -> Result(String, String) {
  let owner = run.id_to_string(call.run)
  use _ <- result.try(
    process.named(sandbox.name)
    |> result.replace_error("the sandbox is not running"),
  )
  let subject = process.named_subject(sandbox.name)
  let caller = process.self()
  let origin = case call.parent, call.source {
    Some(parent), _ -> Some(Origin(run.id_to_string(parent), "parent"))
    None, Some(source) -> Some(Origin(run.id_to_string(source), "source"))
    None, None -> None
  }
  let lease =
    process.call_forever(subject, fn(reply) {
      Checkout(
        owner:,
        origin: option.map(origin, fn(origin) { origin.run }),
        caller:,
        reply:,
      )
    })
  let loaded = case lease {
    Live(found) -> Ok(#(found, [], False))
    Unloaded(live) -> restore(sandbox, owner, origin, live)
  }
  case loaded {
    Error(reason) -> {
      process.send(subject, Return(owner:, caller:, workspace: None))
      Error(reason)
    }
    Ok(#(before, notes, seeded)) -> {
      let #(after, text) = execute(sandbox, owner, before, code, notes, seeded)
      process.send(subject, Return(owner:, caller:, workspace: Some(after)))
      Ok(text)
    }
  }
}

/// The run a run came from: its parent or its source (`kind`).
type Origin {
  Origin(run: String, kind: String)
}

/// The run's latest persisted tree; for a run that has none, the tree of
/// the run it came from (`origin`: its live workspace `live`, or else its
/// latest persisted tree); or an empty workspace. The third element says
/// whether the workspace was seeded from the origin, so the first call
/// saves it as the run's own even when it changes nothing.
fn restore(
  sandbox: Sandbox,
  owner: String,
  origin: Option(Origin),
  live: Option(Workspace),
) -> Result(#(Workspace, List(String), Bool), String) {
  let empty = workspace.new(sandbox.limits)
  case sandbox.persistence.latest(owner) {
    Error(reason) -> Error("the workspace could not be read: " <> reason)
    Ok(Some(tree)) ->
      load(sandbox, tree, "this workspace started empty")
      |> result.map(fn(loaded) { #(loaded.0, loaded.1, False) })
    Ok(None) ->
      case origin, live {
        None, _ -> Ok(#(empty, [], False))
        Some(origin), Some(found) ->
          Ok(#(found, [seeded_note(origin, workspace.tree(found))], True))
        Some(origin), None ->
          case sandbox.persistence.latest(origin.run) {
            Error(reason) ->
              Error(
                "the workspace of the "
                <> origin.kind
                <> " run could not be read: "
                <> reason,
              )
            Ok(None) -> Ok(#(empty, [], False))
            Ok(Some(tree)) ->
              load(sandbox, tree, "this workspace started empty")
              |> result.map(fn(loaded) {
                case loaded.1 {
                  [] -> #(loaded.0, [seeded_note(origin, tree)], True)
                  notes -> #(loaded.0, notes, False)
                }
              })
          }
      }
  }
}

fn seeded_note(origin: Origin, tree: TreeId) -> String {
  "-- this workspace starts from tree "
  <> workspace.tree_to_string(tree)
  <> " of the "
  <> origin.kind
  <> " run "
  <> origin.run
}

/// The persisted tree `tree`, or an empty workspace with a note that it is
/// no longer retained.
fn load(
  sandbox: Sandbox,
  tree: TreeId,
  otherwise: String,
) -> Result(#(Workspace, List(String)), String) {
  case sandbox.persistence.load(tree) {
    Ok(files) -> Ok(#(workspace.restore(sandbox.limits, files), []))
    Error(NotRetained) ->
      Ok(
        #(workspace.new(sandbox.limits), [
          "-- workspace tree "
          <> workspace.tree_to_string(tree)
          <> " is no longer retained; "
          <> otherwise,
        ]),
      )
    Error(LoadUnavailable(reason)) ->
      Error("the workspace could not be read: " <> reason)
  }
}

fn execute(
  sandbox: Sandbox,
  owner: String,
  before: Workspace,
  code: String,
  notes: List(String),
  seeded: Bool,
) -> #(Workspace, String) {
  let bounds = sandbox.bounds
  let unchanged = "; the workspace is unchanged"
  let reach =
    lua.reach()
    |> lua.with_trees(fn(id) { tree_workspace(sandbox, id) })
  let #(after, body) = case lua.evaluate_reaching(before, code, bounds, reach) {
    lua.Finished(workspace: after, output:, output_bytes:, error:) -> {
      let #(after, output) = shown(after, output, output_bytes, bounds)
      let error = case error {
        Some(message) -> ["-- error: " <> message]
        None -> []
      }
      #(after, list.append(output, error))
    }
    lua.TimedOut -> #(before, [
      "-- stopped: the code ran past "
      <> int.to_string(lua.timeout_ms(bounds))
      <> " ms"
      <> unchanged,
    ])
    lua.HeapExceeded -> #(before, [
      "-- stopped: the code passed its memory bound of "
      <> int.to_string(lua.heap_bytes(bounds))
      <> " bytes"
      <> unchanged,
    ])
    lua.Failed(reason) -> #(before, [
      "-- stopped: the evaluator failed (" <> reason <> ")" <> unchanged,
    ])
  }
  let tree = workspace.tree(after)
  let saved = case tree == workspace.tree(before) && !seeded {
    True -> []
    False ->
      case sandbox.persistence.save(owner, tree, workspace.files(after)) {
        Ok(Nil) -> []
        Error(reason) -> [
          "-- the workspace tree was not saved (" <> reason <> ")",
        ]
      }
  }
  let summary =
    "-- workspace tree "
    <> workspace.tree_to_string(tree)
    <> ": "
    <> int.to_string(workspace.file_count(after))
    <> " files, "
    <> int.to_string(workspace.byte_count(after))
    <> " bytes"
  #(after, list.flatten([notes, body, saved, [summary]]) |> string.join("\n"))
}

/// The output lines a result shows, and the workspace after keeping the
/// whole output in `output_file` when the result shows only part of it.
fn shown(
  after: Workspace,
  output: BitArray,
  output_bytes: Int,
  bounds: Bounds,
) -> #(Workspace, List(String)) {
  let limit = lua.output_bytes(bounds)
  let text = fn(bytes) {
    case lua.lossy_text(bytes) {
      "" -> []
      text -> [string.drop_end(text, ends_with_newline(text))]
    }
  }
  case output_bytes <= limit {
    // A file kept by an earlier call would read as this call's output.
    True -> #(
      workspace.delete(after, output_file) |> result.unwrap(after),
      text(output),
    )
    False -> {
      // The evaluator keeps at most the workspace's file limit, which can
      // be below the output bound.
      let kept = bit_array.byte_size(output)
      let shown = int.min(limit, kept)
      let assert Ok(head) = bit_array.slice(output, 0, shown)
      let total = int.to_string(output_bytes)
      let lead =
        "-- output truncated: the first "
        <> int.to_string(shown)
        <> " of "
        <> total
        <> " bytes are shown; "
      case workspace.write(after, output_file, output) {
        Ok(written) -> {
          let where = case kept == output_bytes {
            True -> "all of it is in " <> output_file
            False ->
              "the first "
              <> int.to_string(kept)
              <> " bytes are in "
              <> output_file
          }
          #(written, list.append(text(head), [lead <> where]))
        }
        Error(refusal) -> #(
          after,
          list.append(text(head), [
            lead <> "the rest was not kept: " <> workspace.describe(refusal),
          ]),
        )
      }
    }
  }
}

fn ends_with_newline(text: String) -> Int {
  case string.ends_with(text, "\n") {
    True -> 1
    False -> 0
  }
}

// The sandbox process --------------------------------------------------------

fn builder(
  sandbox: Sandbox,
) -> actor.Builder(Dict(String, Owner), Message, Subject(Message)) {
  actor.new_with_initialiser(1000, fn(subject) {
    let selector =
      process.new_selector()
      |> process.select(subject)
      |> process.select_monitors(Down)
    actor.initialised(dict.new())
    |> actor.selecting(selector)
    |> actor.returning(subject)
    |> Ok
  })
  |> actor.named(sandbox.name)
  |> actor.on_message(handle)
}

fn handle(
  owners: Dict(String, Owner),
  message: Message,
) -> actor.Next(Dict(String, Owner), Message) {
  actor.continue(case message {
    Checkout(owner:, origin:, caller:, reply:) -> {
      let monitor = process.monitor(caller)
      let state =
        dict.get(owners, owner)
        |> result.unwrap(new_owner(origin))
      let state = Owner(..state, origin: option.or(state.origin, origin))
      case state.holder {
        None -> {
          process.send(reply, lease(owners, state))
          dict.insert(
            owners,
            owner,
            Owner(..state, holder: Some(#(caller, monitor)), drop: False),
          )
        }
        Some(_) ->
          dict.insert(
            owners,
            owner,
            Owner(
              ..state,
              waiting: list.append(state.waiting, [#(caller, monitor, reply)]),
              drop: False,
            ),
          )
      }
    }
    Return(owner:, caller:, workspace: returned) ->
      case dict.get(owners, owner) {
        Ok(Owner(holder: Some(#(holder, monitor)), ..) as state)
          if holder == caller
        -> {
          process.demonitor_process(monitor)
          let workspace = case returned {
            Some(found) -> Some(#(found, workspace.tree(found)))
            None -> state.workspace
          }
          next(owners, owner, Owner(..state, workspace:, holder: None))
        }
        _ -> owners
      }
    Release(owner:) ->
      case dict.get(owners, owner) {
        Ok(Owner(holder: None, waiting: [], ..) as state) ->
          dropped(owners, owner, state)
        Ok(state) -> dict.insert(owners, owner, Owner(..state, drop: True))
        Error(Nil) -> owners
      }
    Find(tree:, reply:) -> {
      let found =
        dict.values(owners)
        |> list.find_map(fn(state) {
          case state.workspace {
            Some(#(found, id)) if id == tree -> Ok(found)
            _ ->
              list.key_find(state.kept, tree)
              |> result.replace_error(Nil)
          }
        })
      process.send(reply, option.from_result(found))
      owners
    }
    Down(process.ProcessDown(monitor:, ..)) ->
      dict.fold(owners, owners, fn(owners, owner, state) {
        case state.holder {
          Some(#(_, held)) if held == monitor ->
            next(owners, owner, Owner(..state, holder: None))
          _ ->
            dict.insert(
              owners,
              owner,
              Owner(
                ..state,
                waiting: list.filter(state.waiting, fn(waiter) {
                  waiter.1 != monitor
                }),
              ),
            )
        }
      })
    Down(_) -> owners
  })
}

fn lease(owners: Dict(String, Owner), state: Owner) -> Lease {
  case state.workspace {
    Some(#(found, _)) -> Live(found)
    None ->
      Unloaded(case option.map(state.origin, dict.get(owners, _)) {
        Some(Ok(Owner(workspace: Some(#(found, _)), ..))) -> Some(found)
        _ -> None
      })
  }
}

/// Drops a released owner. Its final tree is kept for the run it came
/// from, which the sandbox holds from then on, until that run is released.
fn dropped(
  owners: Dict(String, Owner),
  owner: String,
  state: Owner,
) -> Dict(String, Owner) {
  let owners = dict.delete(owners, owner)
  case state.origin, state.workspace {
    Some(origin), Some(#(found, tree)) -> {
      let held = dict.get(owners, origin) |> result.unwrap(new_owner(None))
      dict.insert(
        owners,
        origin,
        Owner(..held, kept: [#(tree, found), ..held.kept]),
      )
    }
    _, _ -> owners
  }
}

/// Hands a free owner to its next waiter, or drops it if it was released.
fn next(
  owners: Dict(String, Owner),
  owner: String,
  state: Owner,
) -> Dict(String, Owner) {
  case state.waiting, state.drop {
    [#(caller, monitor, reply), ..rest], _ -> {
      process.send(reply, lease(owners, state))
      dict.insert(
        owners,
        owner,
        Owner(..state, holder: Some(#(caller, monitor)), waiting: rest),
      )
    }
    [], True -> dropped(owners, owner, state)
    [], False -> dict.insert(owners, owner, state)
  }
}
