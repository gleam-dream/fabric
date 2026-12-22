//// A sandbox gives each run of a Fabric agent a workspace of files and one
//// tool, `lua`, that runs Lua code over it (`fabric_sandbox/lua`).
////
//// The sandbox process holds every run's live workspace and lets one call
//// at a time use it; the call itself, its evaluation and its persistence
//// run in the tool's own task. A tool result ends with a line naming the
//// workspace tree the call produced (`result_tree` reads it), and `tree`
//// returns a named tree while it is held, live or persisted.
////
//// A run's first call starts from the run's own latest tree. A run that
//// has none starts from a copy of the run it came from, along its
//// ancestor chain (`tool.Call.ancestors`): a sub-agent from its parent's
//// tree as the turn before the delegating turn left it, so the parent's
//// writes in the delegating turn itself are never seen; a parent with no
//// tree then passes on its own seed, up to the root, whose seed is its
//// source run's last tree (`tool.Call.source`); else the workspace starts
//// empty. Each run then writes only its own copy, so sub-agents working
//// at once never see each other's writes. The parent reads a sub-agent's
//// files by the tree its result names, with `fs.read_tree(tree, path)` and
//// `fs.list_tree(tree, prefix)` in Lua, within the run's family
//// (`with_tree_scope`), and a released sub-agent's final tree stays held
//// for its parent until the parent is released.
////
//// Every call is saved under its action. A rerun of an action, after its
//// task died or its node restarted, starts from the tree the action
//// started from, so the workspace sees each action once.

import fabric/run
import fabric/tool
import fabric_sandbox/internal/ask
import fabric_sandbox/internal/coerce
import fabric_sandbox/internal/signature
import fabric_sandbox/lua.{type Bounds}
import fabric_sandbox/persistence.{
  type Files, type LoadError, type Persistence, type Saved, LoadUnavailable,
  NotRetained, Saved, Stored,
}
import fabric_sandbox/workspace.{type Limits, type TreeId, type Workspace}
import gleam/bit_array
import gleam/bool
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
    tree_scope: fn(run.RunId, run.RunId) -> Bool,
  )
}

/// A message to the sandbox process.
pub opaque type Message {
  Checkout(asking: Asking, caller: Pid, reply: Subject(Lease))
  /// The call holding `owner`'s workspace starts `action` from `before`.
  Began(
    owner: String,
    action: run.ActionId,
    before: Workspace,
    turn: Option(Int),
  )
  Return(
    owner: String,
    caller: Pid,
    action: run.ActionId,
    workspace: Option(Workspace),
  )
  Release(owner: String)
  Find(tree: TreeId, reply: Subject(Option(#(Workspace, List(Holder)))))
  Describe(owner: String, reply: Subject(Option(Holder)))
  Holding(reply: Subject(List(#(String, Int))))
  Down(process.Down)
}

/// Who holds a tree: its owner run and that run's family.
type Holder {
  Holder(owner: String, root: String, source: Option(String))
}

/// A call asking for its run's workspace.
type Asking {
  Asking(who: Holder, action: run.ActionId, ancestors: List(run.Parent))
}

/// What the sandbox holds for a call: the tree its action started from
/// when it ran before, the run's live workspace with the turn that left
/// it, each ancestor's tree as the turn before its delegating turn left
/// it, and the source run's live workspace.
type Lease {
  Lease(
    rerun: Option(#(Workspace, Option(Int))),
    live: Option(#(Workspace, Int)),
    seeds: List(Option(Workspace)),
    source: Option(Workspace),
  )
}

/// A live workspace, its tree and the turn of the call that left it.
type Live {
  Live(workspace: Workspace, tree: TreeId, turn: Int)
}

type Owner {
  Owner(
    who: Holder,
    /// The run that delegated this one, when an agent did.
    parent: Option(String),
    workspace: Option(Live),
    /// The workspace as the turns before the live workspace's turn left
    /// it, with the last of those turns: the seed of sub-agents delegated
    /// in that turn that have not called yet. A later turn replaces it.
    boundary: Option(#(Int, Workspace)),
    /// Each action of the live turn with the workspace it started from
    /// and that workspace's turn, for a rerun.
    started: List(#(run.ActionId, Workspace, Option(Int))),
    holder: Option(#(Pid, Monitor)),
    waiting: List(#(Pid, Monitor, Asking, Subject(Lease))),
    drop: Bool,
    /// The final trees of released sub-agents of this run, one per tree,
    /// held until this run is released.
    kept: List(#(TreeId, Workspace, Holder)),
  )
}

fn new_owner(who: Holder, parent: Option(String)) -> Owner {
  Owner(who, parent, None, None, [], None, [], False, [])
}

/// A sandbox registered under `name`, with `persistence.none()`, the
/// default workspace limits (`workspace.limits`), the default bounds
/// (`lua.bounds`) and the family as tree scope. Start it with `start` or
/// `supervised`.
pub fn new(name: Name(Message)) -> Sandbox {
  Sandbox(
    name:,
    persistence: persistence.none(),
    limits: workspace.limits(),
    bounds: lua.bounds(),
    tree_scope: fn(_, _) { False },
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

/// Which other runs' trees a run's `fs.read_tree` and `fs.list_tree` may
/// read, beyond its family: `scope(run, owner)` says whether `run` may
/// read a tree that `owner`'s workspace left.
///
/// Without a scope, a run reads only trees of its own family: those whose
/// owner has the same root run (the last of `tool.Call.ancestors`, or the
/// run itself), so its own, its ancestors', its descendants' and its
/// siblings', and those of the runs its family carries on from
/// (`tool.Call.source`, and their sources in turn). A read outside the
/// scope is answered as a tree that is not available, whether or not the
/// sandbox holds it, so the answer says nothing about other runs. When the
/// sandbox or the persistence does not answer, both are answered as a tree
/// that could not be read. The
/// scope runs in the call's task. `tree` is the application's own read
/// and is not scoped.
pub fn with_tree_scope(
  sandbox: Sandbox,
  scope: fn(run.RunId, run.RunId) -> Bool,
) -> Sandbox {
  Sandbox(..sandbox, tree_scope: scope)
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
/// trees stay; a later call of the run starts from the latest of them.
/// The final tree of a sub-agent run stays held for its parent, which
/// reads it with `fs.read_tree`, while the sandbox holds the parent (from
/// the parent's or a sub-agent's first call) and until the parent is
/// released in turn; releasing a run drops the trees held for it. Any
/// other run's final tree is dropped with it. Release every run whose
/// agent has the tool once it has ended.
///
/// A sandbox that is not running, or that restarted since the run's calls,
/// holds nothing for the run: releasing there does nothing and never
/// crashes the caller.
pub fn release(sandbox: Sandbox, run: run.RunId) -> Nil {
  ask.tell(sandbox.name, Release(run.id_to_string(run)))
}

/// The files of a tree a tool result named, from a live workspace or from
/// persistence. A tree held by neither is `NotRetained`.
/// A sandbox that does not answer within 5 seconds is `LoadUnavailable`,
/// since it may hold the tree.
pub fn tree(sandbox: Sandbox, tree: TreeId) -> Result(Files, LoadError) {
  case find(sandbox, tree) {
    Ok(Some(#(found, _))) -> Ok(workspace.files(found))
    Ok(None) ->
      sandbox.persistence.load(tree)
      |> result.map(fn(stored) { stored.files })
    Error(Nil) -> Error(LoadUnavailable(unanswered))
  }
}

/// The live or kept tree `tree` with its holders, if the sandbox holds it.
fn find(
  sandbox: Sandbox,
  tree: TreeId,
) -> Result(Option(#(Workspace, List(Holder))), Nil) {
  case process.named(sandbox.name) {
    Error(Nil) -> Ok(None)
    Ok(_) -> ask.ask(sandbox.name, 5000, Find(tree, _))
  }
}

/// The runs the sandbox holds, sorted, each with the number of final trees
/// it keeps for its released sub-agents.
@internal
pub fn held(sandbox: Sandbox) -> List(#(String, Int)) {
  let assert Ok(held) = ask.ask(sandbox.name, 5000, Holding)
  held
}

/// The tree with the id text `id`, as a Lua call of `reader` reads it:
/// one outside the reader's scope reads as one that is not held. When the
/// sandbox or the storage did not answer what decides that, both read as a
/// tree that could not be read.
fn tree_workspace(
  sandbox: Sandbox,
  reader: Holder,
  id: String,
) -> Result(Workspace, String) {
  let unreadable = fn(reason) {
    Error("the tree " <> id <> " could not be read: " <> reason)
  }
  // Every tree the reader may not have is answered here, held or not.
  let withheld = fn(found, scope) {
    case found, scope {
      Error(Nil), _ -> unreadable(unanswered)
      Ok(_), Error(reason) -> unreadable(reason)
      Ok(_), Ok(_) -> Error("the tree " <> id <> " is not available")
    }
  }
  case workspace.parse_tree(id) {
    Error(Nil) -> Error("no tree has the id " <> id)
    Ok(tree_id) -> {
      let found = find(sandbox, tree_id)
      let live = case found {
        Ok(Some(#(held, holders))) ->
          case readable(sandbox, reader, holders) {
            Ok(True) -> Some(held)
            _ -> None
          }
        _ -> None
      }
      case live {
        Some(held) -> Ok(held)
        None ->
          case sandbox.persistence.load(tree_id) {
            Ok(Stored(files:, saves:)) ->
              case readable(sandbox, reader, list.map(saves, holder)) {
                Ok(True) -> Ok(workspace.restore(sandbox.limits, files))
                scope -> withheld(found, scope)
              }
            // No one left it, yet the scope is looked up as for a tree
            // that is held, so that a failure there does not tell the two
            // apart.
            Error(NotRetained) -> withheld(found, readable(sandbox, reader, []))
            Error(LoadUnavailable(reason)) -> unreadable(reason)
          }
      }
    }
  }
}

const unanswered = "the sandbox did not answer"

fn holder(saved: Saved) -> Holder {
  Holder(saved.owner, saved.root, saved.source)
}

/// Whether `reader` may read a tree that `holders` left: one of them is
/// of its family or of a family it carries on from, or the sandbox's
/// scope allows it. An error when none of these holds and the families it
/// carries on from are not all known, with why.
fn readable(
  sandbox: Sandbox,
  reader: Holder,
  holders: List(Holder),
) -> Result(Bool, String) {
  use <- bool.guard(
    list.any(holders, fn(held) { held.root == reader.root }),
    Ok(True),
  )
  let #(sources, known) = sources(sandbox, reader.source, [], 64)
  let carried =
    list.any(holders, fn(held) {
      list.contains(sources, held.root) || list.contains(sources, held.owner)
    })
  let allowed =
    carried
    || case run.parse_id(reader.owner) {
      Error(Nil) -> False
      Ok(reading) ->
        list.any(holders, fn(held) {
          case run.parse_id(held.owner) {
            Ok(owner) -> sandbox.tree_scope(reading, owner)
            Error(Nil) -> False
          }
        })
    }
  case allowed {
    True -> Ok(True)
    False -> result.replace(known, False)
  }
}

/// The runs a family carries on from, nearest first, each with its own
/// family's root: `source`, then the source its family named, as far as
/// the sandbox or the persistence knows them. The second value is an error
/// when a lookup failed, so that more of them may exist.
fn sources(
  sandbox: Sandbox,
  source: Option(String),
  found: List(String),
  left: Int,
) -> #(List(String), Result(Nil, String)) {
  case source {
    Some(run) if left > 0 ->
      case list.contains(found, run) {
        True -> #(found, Ok(Nil))
        False ->
          case describe(sandbox, run) {
            Ok(Some(Holder(root:, source:, ..))) ->
              sources(sandbox, source, [root, run, ..found], left - 1)
            Ok(None) -> #([run, ..found], Ok(Nil))
            Error(reason) -> #([run, ..found], Error(reason))
          }
      }
    _ -> #(found, Ok(Nil))
  }
}

/// The family of the run `owner`, from the sandbox or its saves; an error
/// when neither has it and one of them did not answer.
fn describe(sandbox: Sandbox, owner: String) -> Result(Option(Holder), String) {
  let held = case process.named(sandbox.name) {
    Error(Nil) -> Ok(None)
    Ok(_) ->
      ask.ask(sandbox.name, 5000, Describe(owner, _))
      |> result.replace_error(unanswered)
  }
  case held {
    Ok(Some(_)) -> held
    _ -> {
      use saves <- result.try(sandbox.persistence.saves(owner))
      case list.last(saves) {
        Ok(saved) -> Ok(Some(holder(saved)))
        Error(Nil) -> held
      }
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
  |> tool.describing_reads(fn(reads) {
    description(sandbox) <> signature.describe(reads)
  })
  // `tools.all` and `tools.null` are the Lua bridge's own.
  |> tool.reserving_read_names(["all", "null"])
  // A call that crashed or lost its runner runs again: the reads it made
  // are answered from the run's record.
  |> tool.with_replay(replay_attempts)
}

/// How many times in all one `lua` call's evaluation may start.
pub const replay_attempts = 2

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
  <> "fs.read_tree(tree, path) and fs.list_tree(tree, [prefix]) read another tree, read only, by the id a result names, such as a sub-agent's. "
  <> "json.decode(text) and json.encode(value) convert between JSON text and Lua values natively, far faster than Lua code; JSON null is json.null. "
  <> "A sub-agent's workspace starts as a copy of yours as your previous turn left it: write the files it needs, then delegate in a later turn. "
  <> "Paths are relative, like notes/todo.md. The result is what print() writes, then the "
  <> "values the code returns. No network, OS or real files. Each call's code may run for "
  <> int.to_string(lua.timeout_ms(bounds) / 1000)
  <> " s; a result shows "
  <> int.to_string(lua.output_bytes(bounds))
  <> " bytes of output and keeps the output in "
  <> output_file
  <> ", up to the file limit, until a later call's output fits."
}

/// A read's failure as the Lua error its call raises.
fn read_error(name: String, error: tool.ReadError) -> String {
  name
  <> ": "
  <> case error {
    tool.NotCallable(_) -> "no such tool may be called from Lua"
    tool.InvalidArguments(detail) -> "invalid arguments: " <> detail
    tool.Refused(reason) -> "refused: " <> reason
    tool.ReadFailed(content) -> "failed: " <> content
    tool.Unavailable(reason) -> "no result: " <> reason
  }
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
  let tell = ask.tell(sandbox.name, _)
  let caller = process.self()
  let root = case list.last(call.ancestors) {
    Ok(link) -> run.id_to_string(link.run)
    Error(Nil) -> owner
  }
  let who =
    Holder(owner:, root:, source: option.map(call.source, run.id_to_string))
  let asking = Asking(who:, action: call.action, ancestors: call.ancestors)
  let lease =
    process.call_forever(subject, fn(reply) {
      Checkout(asking:, caller:, reply:)
    })
  case starting(sandbox, asking, lease) {
    Error(reason) -> {
      tell(Return(owner:, caller:, action: call.action, workspace: None))
      Error(reason)
    }
    Ok(Start(before:, turn:, notes:)) -> {
      tell(Began(owner:, action: call.action, before:, turn:))
      let reads = tool.callable_reads(call)
      let reach =
        lua.reach()
        |> lua.with_tools(list.map(reads, fn(read) { read.name }), fn(calls) {
          list.map(calls, fn(called: #(String, String)) {
            case list.find(reads, fn(read) { read.name == called.0 }) {
              Ok(read) -> #(called.0, coerce.arguments(read.input, called.1))
              Error(Nil) -> called
            }
          })
          |> tool.call_reads(call, _)
          |> list.zip(calls, _)
          |> list.map(fn(pair) {
            result.map_error(pair.1, read_error(pair.0.0, _))
          })
        })
      let #(after, text) = execute(sandbox, asking, before, code, notes, reach)
      tell(Return(owner:, caller:, action: call.action, workspace: Some(after)))
      Ok(text)
    }
  }
}

/// The workspace a call starts from, the turn of the run's own call that
/// left it (`None` for a seed or an empty workspace), and the notes its
/// result starts with.
type Start {
  Start(before: Workspace, turn: Option(Int), notes: List(String))
}

/// Where a call starts: for a rerun of its action, the tree the action
/// started from; else the run's live workspace, or its latest saved tree;
/// for a run with neither, its seed (`seed`).
fn starting(
  sandbox: Sandbox,
  asking: Asking,
  lease: Lease,
) -> Result(Start, String) {
  case lease.rerun, lease.live {
    Some(#(before, turn)), _ -> Ok(Start(before, turn, []))
    None, Some(#(live, turn)) -> Ok(Start(live, Some(turn), []))
    None, None -> {
      let owner = asking.who.owner
      use saves <- result.try(
        sandbox.persistence.saves(owner)
        |> result.map_error(fn(reason) {
          "the workspace could not be read: " <> reason
        }),
      )
      let action = asking.action
      let #(earlier, rerun) =
        list.split_while(saves, fn(saved) {
          saved.turn != action.turn || saved.call != action.call_id
        })
      case rerun, list.last(earlier) {
        // The action saved before: it starts again from what it started
        // from, which the save before it left, if there was one.
        [saved, ..], last -> {
          let turn = case last {
            Ok(previous) if previous.tree == saved.started_from ->
              Some(previous.turn)
            _ -> None
          }
          rerun_from(sandbox, saved.started_from)
          |> result.map(fn(found) { Start(found, turn, []) })
        }
        [], Ok(latest) ->
          restored(sandbox, latest.tree, "this run", owner)
          |> result.map(fn(found) { Start(found.0, Some(latest.turn), found.1) })
        [], Error(Nil) ->
          seed(
            sandbox,
            asking.ancestors,
            lease.seeds,
            asking.who.source,
            lease.source,
            "parent",
          )
      }
    }
  }
}

/// The seed of a run with no tree of its own: along its ancestor chain,
/// the first agent ancestor's tree as the turn before its delegating turn
/// left it (from the sandbox, else from its saves); past the root, the
/// last tree of the source run; else empty. A graph ancestor has no
/// workspace and passes its own seed on.
fn seed(
  sandbox: Sandbox,
  ancestors: List(run.Parent),
  seeds: List(Option(Workspace)),
  source: Option(String),
  source_live: Option(Workspace),
  kind: String,
) -> Result(Start, String) {
  let empty = workspace.new(sandbox.limits)
  case ancestors, seeds {
    [run.AgentParent(run: parent, id: run.ActionId(turn:, ..)), ..rest],
      [held, ..seeds]
    -> {
      let parent = run.id_to_string(parent)
      case held {
        Some(found) ->
          Ok(
            Start(found, None, [
              seeded_note(kind, parent, workspace.tree(found)),
            ]),
          )
        None -> {
          use saves <- result.try(
            sandbox.persistence.saves(parent)
            |> result.map_error(fn(reason) {
              "the workspace of the "
              <> kind
              <> " run could not be read: "
              <> reason
            }),
          )
          case
            list.filter(saves, fn(saved) { saved.turn < turn }) |> list.last
          {
            Ok(saved) -> seeded(sandbox, saved.tree, kind, parent)
            Error(Nil) ->
              seed(sandbox, rest, seeds, source, source_live, "ancestor")
          }
        }
      }
    }
    [_, ..rest], [_, ..seeds] ->
      seed(sandbox, rest, seeds, source, source_live, "ancestor")
    _, _ ->
      case source, source_live {
        None, _ -> Ok(Start(empty, None, []))
        Some(source), Some(found) ->
          Ok(
            Start(found, None, [
              seeded_note("source", source, workspace.tree(found)),
            ]),
          )
        Some(source), None -> {
          use saves <- result.try(
            sandbox.persistence.saves(source)
            |> result.map_error(fn(reason) {
              "the workspace of the source run could not be read: " <> reason
            }),
          )
          case list.last(saves) {
            Ok(saved) -> seeded(sandbox, saved.tree, "source", source)
            Error(Nil) ->
              Ok(
                Start(empty, None, [
                  "-- no workspace tree of the source run "
                  <> source
                  <> " is held; this workspace starts empty",
                ]),
              )
          }
        }
      }
  }
}

/// A seed from the saved tree `tree` of the `kind` run `run`.
fn seeded(
  sandbox: Sandbox,
  tree: TreeId,
  kind: String,
  run: String,
) -> Result(Start, String) {
  restored(sandbox, tree, "the " <> kind <> " run", run)
  |> result.map(fn(found) {
    case found.1 {
      [] -> Start(found.0, None, [seeded_note(kind, run, tree)])
      notes -> Start(found.0, None, notes)
    }
  })
}

fn seeded_note(kind: String, run: String, tree: TreeId) -> String {
  "-- this workspace starts from tree "
  <> workspace.tree_to_string(tree)
  <> " of the "
  <> kind
  <> " run "
  <> run
}

/// The tree a rerun of an action starts from. When it is no longer held
/// the call fails rather than start from any other tree, so a rerun never
/// applies an action twice nor drops the run's files.
fn rerun_from(sandbox: Sandbox, tree: TreeId) -> Result(Workspace, String) {
  case tree == workspace.tree(workspace.new(sandbox.limits)) {
    True -> Ok(workspace.new(sandbox.limits))
    False ->
      case sandbox.persistence.load(tree) {
        Ok(Stored(files:, ..)) -> Ok(workspace.restore(sandbox.limits, files))
        Error(NotRetained) ->
          Error(
            "this call ran before, from tree "
            <> workspace.tree_to_string(tree)
            <> ", which is no longer held, so it cannot run again without"
            <> " risking its writes twice; the workspace is unchanged. Call"
            <> " again to run the code as a new call",
          )
        Error(LoadUnavailable(reason)) ->
          Error("the workspace could not be read: " <> reason)
      }
  }
}

/// The saved tree `tree` of `whose` run `run`, or an empty workspace with
/// a note naming that run when the tree is no longer retained.
fn restored(
  sandbox: Sandbox,
  tree: TreeId,
  whose: String,
  run: String,
) -> Result(#(Workspace, List(String)), String) {
  case tree == workspace.tree(workspace.new(sandbox.limits)) {
    True -> Ok(#(workspace.new(sandbox.limits), []))
    False ->
      case sandbox.persistence.load(tree) {
        Ok(Stored(files:, ..)) ->
          Ok(#(workspace.restore(sandbox.limits, files), []))
        Error(NotRetained) ->
          Ok(
            #(workspace.new(sandbox.limits), [
              "-- tree "
              <> workspace.tree_to_string(tree)
              <> " of "
              <> whose
              <> " "
              <> run
              <> " is no longer retained; this workspace starts empty",
            ]),
          )
        Error(LoadUnavailable(reason)) ->
          Error("the workspace could not be read: " <> reason)
      }
  }
}

fn execute(
  sandbox: Sandbox,
  asking: Asking,
  before: Workspace,
  code: String,
  notes: List(String),
  reach: lua.Reach,
) -> #(Workspace, String) {
  let bounds = sandbox.bounds
  let unchanged = "; the workspace is unchanged"
  let reach =
    reach
    |> lua.with_trees(fn(id) { tree_workspace(sandbox, asking.who, id) })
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
  let Holder(owner:, root:, source:) = asking.who
  let saved =
    Saved(
      owner:,
      root:,
      source:,
      turn: asking.action.turn,
      call: asking.action.call_id,
      started_from: workspace.tree(before),
      tree:,
    )
  let saved = case sandbox.persistence.save(saved, workspace.files(after)) {
    Ok(Nil) -> []
    Error(reason) -> ["-- the workspace tree was not saved (" <> reason <> ")"]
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
    Checkout(asking:, caller:, reply:) -> {
      let monitor = process.monitor(caller)
      let owners = with_parent(owners, asking)
      let owner = asking.who.owner
      let state =
        dict.get(owners, owner)
        |> result.unwrap(new_owner(asking.who, delegator(asking.ancestors)))
      case state.holder {
        None -> {
          process.send(reply, lease(owners, state, asking))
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
              waiting: list.append(state.waiting, [
                #(caller, monitor, asking, reply),
              ]),
              drop: False,
            ),
          )
      }
    }
    Began(owner:, action:, before:, turn:) ->
      case dict.get(owners, owner) {
        Ok(state) ->
          case list.any(state.started, fn(entry) { entry.0 == action }) {
            True -> owners
            False ->
              dict.insert(
                owners,
                owner,
                Owner(..state, started: [
                  #(action, before, turn),
                  ..state.started
                ]),
              )
          }
        Error(Nil) -> owners
      }
    Return(owner:, caller:, action:, workspace: returned) ->
      case dict.get(owners, owner) {
        Ok(Owner(holder: Some(#(holder, monitor)), ..) as state)
          if holder == caller
        -> {
          process.demonitor_process(monitor)
          let state = case returned {
            Some(after) -> returned_to(state, action, after)
            None -> state
          }
          next(owners, owner, Owner(..state, holder: None))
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
      process.send(reply, found(owners, tree))
      owners
    }
    Describe(owner:, reply:) -> {
      process.send(
        reply,
        dict.get(owners, owner)
          |> result.map(fn(state) { state.who })
          |> option.from_result,
      )
      owners
    }
    Holding(reply:) -> {
      dict.to_list(owners)
      |> list.map(fn(entry) { #(entry.0, list.length({ entry.1 }.kept)) })
      |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
      |> process.send(reply, _)
      owners
    }
    Down(process.ProcessDown(monitor:, ..)) ->
      dict.fold(owners, owners, fn(owners, owner, state) {
        case state.holder {
          // The call died: a rerun of its action starts from what it
          // started from (`started`), whatever it saved.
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

/// The run that delegated a run with `ancestors`, when an agent did.
fn delegator(ancestors: List(run.Parent)) -> Option(String) {
  case ancestors {
    [run.AgentParent(run:, ..), ..] -> Some(run.id_to_string(run))
    _ -> None
  }
}

/// `owners` holding the delegating parent of the asking run, so that the
/// sub-agent's final tree is kept for it once the sub-agent is released.
fn with_parent(
  owners: Dict(String, Owner),
  asking: Asking,
) -> Dict(String, Owner) {
  case delegator(asking.ancestors), asking.ancestors {
    Some(parent), [_, ..above] ->
      case dict.has_key(owners, parent) {
        True -> owners
        False ->
          dict.insert(
            owners,
            parent,
            new_owner(Holder(..asking.who, owner: parent), delegator(above)),
          )
      }
    _, _ -> owners
  }
}

/// `state` once `action` left `after`: the live workspace moves on, and a
/// call of a later turn makes what its first call started from the
/// boundary of the turns before.
fn returned_to(state: Owner, action: run.ActionId, after: Workspace) -> Owner {
  let boundary = case
    list.find(state.started, fn(entry) { entry.0 == action })
  {
    Ok(#(_, before, Some(turn))) if turn < action.turn -> Some(#(turn, before))
    _ -> state.boundary
  }
  Owner(
    ..state,
    workspace: Some(Live(after, workspace.tree(after), action.turn)),
    boundary:,
    started: list.filter(state.started, fn(entry) {
      { entry.0 }.turn == action.turn
    }),
  )
}

fn lease(owners: Dict(String, Owner), state: Owner, asking: Asking) -> Lease {
  let rerun =
    list.find_map(state.started, fn(entry) {
      case entry {
        #(action, before, turn) if action == asking.action -> Ok(#(before, turn))
        _ -> Error(Nil)
      }
    })
    |> option.from_result
  let live =
    option.map(state.workspace, fn(live) { #(live.workspace, live.turn) })
  let seeds =
    list.map(asking.ancestors, fn(link) {
      case link {
        run.AgentParent(run:, id: run.ActionId(turn:, ..)) ->
          case dict.get(owners, run.id_to_string(run)) {
            Ok(parent) -> before_turn(parent, turn)
            Error(Nil) -> None
          }
        run.GraphParent(..) | run.GraphBranch(..) -> None
      }
    })
  let source = case option.map(asking.who.source, dict.get(owners, _)) {
    Some(Ok(Owner(workspace: Some(live), ..))) -> Some(live.workspace)
    _ -> None
  }
  Lease(rerun:, live:, seeds:, source:)
}

/// The workspace of `owner` as the turns before `turn` left it, if the
/// sandbox holds it.
fn before_turn(owner: Owner, turn: Int) -> Option(Workspace) {
  case owner.workspace, owner.boundary {
    Some(live), _ if live.turn < turn -> Some(live.workspace)
    _, Some(#(boundary, found)) if boundary < turn -> Some(found)
    _, _ -> None
  }
}

/// The tree `tree` with every holder the sandbox knows: live workspaces,
/// turn boundaries and kept final trees.
fn found(
  owners: Dict(String, Owner),
  tree: TreeId,
) -> Option(#(Workspace, List(Holder))) {
  let matches =
    dict.values(owners)
    |> list.flat_map(fn(state) {
      let live = case state.workspace {
        Some(live) if live.tree == tree -> [#(live.workspace, state.who)]
        _ -> []
      }
      let boundary = case state.boundary {
        Some(#(_, found)) ->
          case workspace.tree(found) == tree {
            True -> [#(found, state.who)]
            False -> []
          }
        None -> []
      }
      let kept =
        list.filter_map(state.kept, fn(kept) {
          case kept.0 == tree {
            True -> Ok(#(kept.1, kept.2))
            False -> Error(Nil)
          }
        })
      list.flatten([live, boundary, kept])
    })
  case matches {
    [] -> None
    [#(found, _), ..] ->
      Some(#(found, list.map(matches, fn(match) { match.1 })))
  }
}

/// Drops a released owner. A sub-agent's final tree is kept for the parent
/// that delegated it while the sandbox holds that parent, until the parent
/// is released; any other final tree goes with its owner.
fn dropped(
  owners: Dict(String, Owner),
  owner: String,
  state: Owner,
) -> Dict(String, Owner) {
  let owners = dict.delete(owners, owner)
  case option.map(state.parent, dict.get(owners, _)), state.workspace {
    Some(Ok(parent)), Some(live) -> {
      let kept = case list.any(parent.kept, fn(kept) { kept.0 == live.tree }) {
        True -> parent.kept
        False -> [#(live.tree, live.workspace, state.who), ..parent.kept]
      }
      let assert Some(id) = state.parent
      dict.insert(owners, id, Owner(..parent, kept:))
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
    [#(caller, monitor, asking, reply), ..rest], _ -> {
      process.send(reply, lease(owners, state, asking))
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
