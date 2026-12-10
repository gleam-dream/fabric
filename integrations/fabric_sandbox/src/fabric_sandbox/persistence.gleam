//// Where workspace trees outlive the sandbox's memory: the package's own
//// optional port. `none` keeps nothing; `in_memory` keeps every tree for
//// the life of its process, for tests and single-node development. An
//// adapter for a database or object storage implements the same three
//// functions.
////
//// Every `lua` call saves the tree it left with the action that left it
//// (`Saved`), so the sandbox can start a run from its latest tree, a
//// sub-agent from its parent's tree as a turn left it, and a rerun of an
//// action from the tree that action started from.

import fabric_sandbox/internal/ask
import fabric_sandbox/workspace.{type TreeId}
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Name, type Subject}
import gleam/list
import gleam/option.{type Option}
import gleam/otp/actor
import gleam/otp/supervision.{type ChildSpecification}
import gleam/result

/// A tree's files, sorted by path, as `workspace.files` returns them.
pub type Files =
  List(#(String, BitArray))

/// One `lua` call's save: the tree it left, who left it and from what.
pub type Saved {
  Saved(
    /// The run whose workspace it is.
    owner: String,
    /// The root run of the owner's family (the last of `tool.Call`'s
    /// `ancestors`, or the owner itself).
    root: String,
    /// The run the owner's family carries on from (`tool.Call.source`).
    source: Option(String),
    /// The action that saved it: its turn and its call id.
    turn: Int,
    call: String,
    /// The tree the call started from; a rerun of the same action starts
    /// from it again.
    started_from: TreeId,
    /// The tree the call left.
    tree: TreeId,
  )
}

/// A tree's files and the saves that left it, by any owner.
pub type Stored {
  Stored(files: Files, saves: List(Saved))
}

/// Why a tree could not be loaded.
pub type LoadError {
  /// The tree is not held: it was never saved, or its storage removed it.
  NotRetained
  /// The storage did not answer; the tree may still be held.
  LoadUnavailable(reason: String)
}

/// The port. Each function may run in any process, and concurrently.
pub type Persistence {
  Persistence(
    /// Keeps a tree under its id, with the save that left it. A tree's id
    /// names its contents, so keeping an id again is harmless; every save
    /// is recorded.
    save: fn(Saved, Files) -> Result(Nil, String),
    /// An owner's saves, oldest first.
    saves: fn(String) -> Result(List(Saved), String),
    /// A tree by its id, with the saves that left it.
    load: fn(TreeId) -> Result(Stored, LoadError),
  )
}

/// Keeps nothing: a workspace lives only while the sandbox holds it, and
/// every tree id is answered as not retained.
pub fn none() -> Persistence {
  Persistence(save: fn(_, _) { Ok(Nil) }, saves: fn(_) { Ok([]) }, load: fn(_) {
    Error(NotRetained)
  })
}

/// A message to the in-memory store.
pub opaque type Memory {
  Save(saved: Saved, files: Files, reply: Subject(Nil))
  Saves(owner: String, reply: Subject(List(Saved)))
  Load(tree: TreeId, reply: Subject(Result(Stored, Nil)))
}

type Held {
  Held(
    /// Each tree's files and the saves that left it, newest first.
    trees: Dict(String, Stored),
    /// Each owner's saves, newest first.
    owners: Dict(String, List(Saved)),
  )
}

const call_timeout_ms = 5000

/// The port over the in-memory store registered under `name`. Start the
/// store with `start_in_memory` or `in_memory_supervised`. While it is not
/// running, or when it does not answer within 5 seconds, saves and lookups
/// answer that it is unavailable.
pub fn in_memory(name: Name(Memory)) -> Persistence {
  Persistence(
    save: fn(saved, files) {
      call(name, fn(reply) { Save(saved:, files:, reply:) })
    },
    saves: fn(owner) { call(name, fn(reply) { Saves(owner:, reply:) }) },
    load: fn(tree) {
      case call(name, fn(reply) { Load(tree:, reply:) }) {
        Error(reason) -> Error(LoadUnavailable(reason))
        Ok(found) -> result.replace_error(found, NotRetained)
      }
    },
  )
}

fn call(
  name: Name(Memory),
  message: fn(Subject(reply)) -> Memory,
) -> Result(reply, String) {
  case process.named(name) {
    Error(Nil) -> Error("the in-memory workspace store is not running")
    Ok(_) ->
      ask.ask(name, call_timeout_ms, message)
      |> result.replace_error("the in-memory workspace store did not answer")
  }
}

/// Starts the in-memory store under `name`, linked to the caller.
pub fn start_in_memory(name: Name(Memory)) -> Result(Nil, actor.StartError) {
  actor.new(Held(trees: dict.new(), owners: dict.new()))
  |> actor.named(name)
  |> actor.on_message(handle)
  |> actor.start
  |> result.replace(Nil)
}

/// The in-memory store as a supervised child.
pub fn in_memory_supervised(name: Name(Memory)) -> ChildSpecification(Nil) {
  supervision.worker(fn() {
    actor.new(Held(trees: dict.new(), owners: dict.new()))
    |> actor.named(name)
    |> actor.on_message(handle)
    |> actor.start
    |> result.map(fn(started) { actor.Started(..started, data: Nil) })
  })
}

fn handle(held: Held, message: Memory) -> actor.Next(Held, Memory) {
  case message {
    Save(saved:, files:, reply:) -> {
      process.send(reply, Nil)
      let key = workspace.tree_to_string(saved.tree)
      let stored = case dict.get(held.trees, key) {
        Ok(Stored(files:, saves:)) -> Stored(files, [saved, ..saves])
        Error(Nil) -> Stored(files, [saved])
      }
      let owned = dict.get(held.owners, saved.owner) |> result.unwrap([])
      actor.continue(Held(
        trees: dict.insert(held.trees, key, stored),
        owners: dict.insert(held.owners, saved.owner, [saved, ..owned]),
      ))
    }
    Saves(owner:, reply:) -> {
      process.send(
        reply,
        dict.get(held.owners, owner) |> result.unwrap([]) |> list.reverse,
      )
      actor.continue(held)
    }
    Load(tree:, reply:) -> {
      process.send(reply, dict.get(held.trees, workspace.tree_to_string(tree)))
      actor.continue(held)
    }
  }
}
