//// Where workspace trees outlive the sandbox's memory: the package's own
//// optional port. `none` keeps nothing; `in_memory` keeps every tree for
//// the life of its process, for tests and single-node development. An
//// adapter for a database or object storage implements the same three
//// functions.

import fabric_sandbox/internal/ask
import fabric_sandbox/workspace.{type TreeId}
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Name, type Subject}
import gleam/option.{type Option, None}
import gleam/otp/actor
import gleam/otp/supervision.{type ChildSpecification}
import gleam/result

/// A tree's files, sorted by path, as `workspace.files` returns them.
pub type Files =
  List(#(String, BitArray))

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
    /// Keeps a tree under its id, and records it as the owner's latest. A
    /// tree's id names its contents, so saving an id again is harmless.
    save: fn(String, TreeId, Files) -> Result(Nil, String),
    /// The id of the tree last saved for an owner, if any.
    latest: fn(String) -> Result(Option(TreeId), String),
    /// A tree by its id.
    load: fn(TreeId) -> Result(Files, LoadError),
  )
}

/// Keeps nothing: a workspace lives only while the sandbox holds it, and
/// every tree id is answered as not retained.
pub fn none() -> Persistence {
  Persistence(
    save: fn(_, _, _) { Ok(Nil) },
    latest: fn(_) { Ok(None) },
    load: fn(_) { Error(NotRetained) },
  )
}

/// A message to the in-memory store.
pub opaque type Memory {
  Save(owner: String, tree: TreeId, files: Files, reply: Subject(Nil))
  Latest(owner: String, reply: Subject(Option(TreeId)))
  Load(tree: TreeId, reply: Subject(Result(Files, Nil)))
}

type Held {
  Held(trees: Dict(String, Files), latest: Dict(String, TreeId))
}

const call_timeout_ms = 5000

/// The port over the in-memory store registered under `name`. Start the
/// store with `start_in_memory` or `in_memory_supervised`. While it is not
/// running, or when it does not answer within 5 seconds, saves and lookups
/// answer that it is unavailable.
pub fn in_memory(name: Name(Memory)) -> Persistence {
  Persistence(
    save: fn(owner, tree, files) {
      call(name, fn(reply) { Save(owner:, tree:, files:, reply:) })
    },
    latest: fn(owner) { call(name, fn(reply) { Latest(owner:, reply:) }) },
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
  actor.new(Held(trees: dict.new(), latest: dict.new()))
  |> actor.named(name)
  |> actor.on_message(handle)
  |> actor.start
  |> result.replace(Nil)
}

/// The in-memory store as a supervised child.
pub fn in_memory_supervised(name: Name(Memory)) -> ChildSpecification(Nil) {
  supervision.worker(fn() {
    actor.new(Held(trees: dict.new(), latest: dict.new()))
    |> actor.named(name)
    |> actor.on_message(handle)
    |> actor.start
    |> result.map(fn(started) { actor.Started(..started, data: Nil) })
  })
}

fn handle(held: Held, message: Memory) -> actor.Next(Held, Memory) {
  case message {
    Save(owner:, tree:, files:, reply:) -> {
      process.send(reply, Nil)
      let key = workspace.tree_to_string(tree)
      actor.continue(Held(
        trees: dict.insert(held.trees, key, files),
        latest: dict.insert(held.latest, owner, tree),
      ))
    }
    Latest(owner:, reply:) -> {
      process.send(reply, option.from_result(dict.get(held.latest, owner)))
      actor.continue(held)
    }
    Load(tree:, reply:) -> {
      process.send(reply, dict.get(held.trees, workspace.tree_to_string(tree)))
      actor.continue(held)
    }
  }
}
