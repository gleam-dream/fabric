# fabric_sandbox

[![CI](https://github.com/gleam-dream/fabric/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/fabric/actions/workflows/ci.yml)
[![Gleam](https://img.shields.io/badge/Gleam-FFAFF3?logo=gleam&logoColor=000000)](https://gleam.run/)

Gives each run of a [Fabric](../../README.md) agent a workspace of files and one
tool, `lua(source)`, that runs Lua over it with [Luerl](https://github.com/rvirding/luerl).
The code reaches nothing outside its Lua state but the workspace and `print`, and
each call is bounded in output, time and memory.

## Installation

Add Fabric from Hex and the sandbox from its Git subdirectory, pinned to its release tag:

```toml
[dependencies]
fabric = ">= 0.9.0 and < 0.10.0"
fabric_sandbox = { git = "https://github.com/gleam-dream/fabric.git", ref = "fabric_sandbox-v0.1.1", path = "integrations/fabric_sandbox" }
```

Commit `gleam.toml` and `manifest.toml` to retain the resolved versions and Git commit.
Release `fabric_sandbox-v0.1.1` requires `fabric >= 0.9.0 and < 0.10.0`. It fixes 0.1.0, whose `release`, and whose `lua` tool handing a workspace back, crashed the caller when the sandbox was not running or had restarted; they now do nothing there. The API is unchanged.
The package targets Erlang, requires Gleam 1.18 or later and Luerl 1.5.

## Setup

Start the sandbox process, and the persistence it saves into, under the
application's supervisor. Give the agent the tool:

<!-- prettier-ignore-start -->

<!-- snips: test/fabric_sandbox/readme_example.gleam#setup -->
```gleam
import fabric/agent.{type Agent, type ConfigError}
import fabric/model.{type Model}
import fabric/policy
import fabric_sandbox.{type Sandbox}
import fabric_sandbox/persistence
import gleam/erlang/process
import gleam/otp/static_supervisor

pub fn start() -> Sandbox {
  let trees = process.new_name("trees")
  let sandbox =
    fabric_sandbox.new(process.new_name("sandbox"))
    |> fabric_sandbox.with_persistence(persistence.in_memory(trees))

  // The trees first, the sandbox after them: the sandbox saves into them.
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.RestForOne)
    |> static_supervisor.add(persistence.in_memory_supervised(trees))
    |> static_supervisor.add(fabric_sandbox.supervised(sandbox))
    |> static_supervisor.start
  sandbox
}

/// An agent whose one tool is `lua`. The builder captures the sandbox,
/// which is a name and settings, not a process.
pub fn analyst(
  sandbox: Sandbox,
  model: Model,
) -> Result(Agent(Nil, String), List(ConfigError)) {
  agent.build(fn() {
    agent.new(
      "analyst",
      model,
      [fabric_sandbox.tool(sandbox)],
      policy.always_allow(),
    )
  })
}
```

<!-- prettier-ignore-end -->

`test/fabric_sandbox/agent_test.gleam` runs this agent with a scripted model that
writes a CSV file in one call and totals it in the next.

## The tool

Each run has its own workspace, keyed by its run id, and its calls take turns
with it. In Lua, over paths relative to the workspace root:

| Function                       | Does                                                                                             |
| ------------------------------ | ------------------------------------------------------------------------------------------------ |
| `fs.read(path)`                | returns the file's contents                                                                      |
| `fs.write(path, text)`         | creates or replaces the file                                                                     |
| `fs.delete(path)`              | removes the file                                                                                 |
| `fs.list([prefix])`            | returns the sorted paths that start with `prefix`, normalized like a path (`./notes` is `notes`) |
| `fs.exists(path)`              | returns whether the file exists                                                                  |
| `fs.read_tree(tree, path)`     | returns a file of another tree, named by the id a result gives, such as a sub-agent's final tree |
| `fs.list_tree(tree, [prefix])` | lists that tree's paths as `fs.list` does                                                        |
| `print(...)`                   | writes a line of the result                                                                      |

A run's first call starts from the run's own latest tree. A run with none
starts from a copy along its ancestor chain (`tool.Call.ancestors`): a sub-agent
from its parent's tree as the turn before the delegating turn left it, so what
the parent writes in the delegating turn itself is never seen (write the files,
then delegate in a later turn; the tool's description says so). A parent with no
tree then passes on its own seed, up to the root, whose seed is the last tree of
the run its input names with `input.with_source` (`tool.Call.source`). A graph
has no workspace and passes on its own seed too. The result notes the tree it
started from, or that the tree it should have started from is no longer
retained. Each run then writes only its own copy, so sub-agents working at once
never see each other's writes.

`fs.read_tree` and `fs.list_tree` read a tree by the id a result names, within
the run's family: trees whose owner has the same root run, and those of the runs
the family carries on from. A tree outside it reads exactly as a tree that is
not held. `fabric_sandbox.with_tree_scope(sandbox, fn(run, owner) { .. })`
widens it, as `agent.with_recall_scope` does for recalls.

Every call is saved under its action. A rerun of the same action, after its task
died or its node restarted, starts from the tree that action started from, not
from what its first attempt saved, so the workspace sees each action once. When
that tree is no longer held (its save failed, or the persistence keeps nothing,
and the node restarted), the rerun fails and leaves the workspace as it is; the
model can call again as a new call.

The code may also call the run's reads, the tools bound with Fabric's
`tool.read` that the application lets code call (`tool.callable_from`, `Both`
by default): `tools.<name>{...}` calls one and returns its output, and
`tools.all{{name, args}, ...}` calls several at once and returns their outputs
in order. Each call passes the agent's policy as a model's call does, and is
recorded as an action nested under the `lua` call; an approval cannot be asked
for from Lua, so a call that needs one is refused. Arguments and outputs cross
as JSON: a table with keys 1..n is an array, any other table an object, an empty
table `{}`, and JSON null is `tools.null`. A failure raises a Lua error, which
`pcall` catches. The tool's description lists the reads as compact Lua
signatures, rendered from their schemas. A `lua` call that crashed or lost its
runner runs again, and its repeated reads are answered from the run's record.

Every evaluation also has `json.decode(text)` and `json.encode(value)`, which
convert between JSON text and Lua values natively, outside Lua, by the rules
above, so a read that answers JSON text needs no parser written in Lua. JSON
null is `json.null`, the same value as `tools.null`; an encoded object's keys are
sorted; a conversion counts as the code's time and heap, and `json.encode`
refuses a result past the string bound below.

A refused operation (a missing file, a `..` path, a passed limit) raises a Lua
error naming the reason. The result is what `print` wrote, then the values the
code returned, then notes starting with `--`, and last a line naming the
workspace tree the call produced:

```text
north	165
south	80
-- workspace tree 6a0f1c2e9d4b7a3851e0c4f2d9b6a817: 1 files, 42 bytes
```

A Lua error ends the result with `-- error: <message>` and keeps the writes made
before it. A call stopped by its time or memory bound changes nothing.
`fabric_sandbox.result_tree` reads the tree id from a result, and
`fabric_sandbox.tree` returns that tree's files while the sandbox or the
persistence holds it, and `NotRetained` after.

## Bounds

Each bound has a default and a setter. The application passes them with
`fabric_sandbox.with_bounds` and `fabric_sandbox.with_limits`.

| Bound                          | Default    | Setter                           |
| ------------------------------ | ---------- | -------------------------------- |
| Output shown in a result       | 16 KiB     | `lua.with_output_bytes`          |
| Time the code of one call runs | 10 seconds | `lua.with_timeout`               |
| Heap of the evaluating process | 400 MB     | `lua.with_heap_bytes`            |
| One file                       | 4 MiB      | `workspace.with_max_file_bytes`  |
| Files in a workspace           | 1,000      | `workspace.with_max_files`       |
| Bytes of all files             | 32 MiB     | `workspace.with_max_total_bytes` |

The time bound leaves out time the code waits on `tools.*` reads; Fabric's own
tool timeout still bounds the whole call.

Output past the first bound is cut, and the whole output is written to
`.sandbox/output.txt` in the workspace, which the result names; the next call
whose output fits removes it. Output is kept
up to the file bound. The heap bound counts the binaries the process references,
so file contents count against it. The BEAM checks it when the process collects
garbage, so the library calls that can build a string many times longer than
their arguments in one allocation (`string.rep`, `table.concat`, `string.gsub`,
`string.format`, `os.date` and `json.encode`) refuse a result longer than a quarter of the heap
bound with a Lua error before building it (`lua.string_bytes`), and `print`
builds only the output it keeps. `..` joins two strings and relies on
collection.

Size the node's memory for the sum of three things: the runs calling `lua` at
once (one run's calls take turns) times the heap bound, up to twice that for code
that doubles strings; the bytes of all files times the trees held until their
runs are released, which per run are its live workspace, the tree its previous
turns left (kept while that run's sub-agents may still start from it) and, once
its sub-agents are released, their final trees (one per distinct tree); and,
with `persistence.in_memory`, every tree saved since it started, held once
per tree id, plus a small record of every call. Under the defaults, ten runs evaluating at once can take
4 GB.

## Persistence

Live workspaces are held by the sandbox process. `fabric_sandbox.release(sandbox, run)`
drops a run's live workspace once its run has ended; the application calls it,
because the sandbox does not watch runs; release every run whose agent has the
tool. A released sub-agent's final tree stays held for the parent that delegated
it, while the sandbox holds that parent, so the parent can still read it with
`fs.read_tree`, until the parent is released. Any other run's final tree, such
as a continuation's source or an agent a graph node ran, goes with it.
Releasing on a sandbox that is not running, or that restarted since the run's
calls, does nothing: it holds nothing for the run, and `release` never crashes
the caller.

A workspace outlives the sandbox process only through the persistence port in
`fabric_sandbox/persistence`: `save` a tree with the call that left it (its
owner, the owner's root and source, the action's turn and call id, and the tree
it started from), an owner's `saves` in order, and `load` a tree by id with the
saves that left it. The sandbox derives from these a run's latest tree, a
parent's latest tree saved before a delegating turn, a rerun's starting tree
and a tree's owners. `persistence.none()`, the
default, keeps nothing. `persistence.in_memory` keeps every saved tree for the
life of its process, for tests and single-node work. A run whose workspace is not
live starts from its latest saved tree; when that tree is no longer held, its
first result says so, naming the run whose tree it was, and the workspace starts
empty.

## Lua

Luerl implements Lua 5.3 with its sandbox, which removes `io`, `file`, `require`,
`load`, `dofile`, `loadstring`, `package` and the `os` functions that reach the
system. `os.time`, `os.clock` and `os.date` remain.

Luerl 1.5.1 leaves `string.gmatch` a stub, so the package installs a Lua
`string.gmatch` that behaves as Lua 5.4's: a leading `^` is an ordinary
character, an empty match where the previous match ended is skipped, an `init`
past the end starts just after it, and a subject that is neither a string nor a
number raises `string expected`.
Luerl 1.5.1 also lacks `table.move`, `string.pack` and the `coroutine` library,
answers `tonumber("42")` and `select("#", ...)` with floats, and stops the
evaluator on `goto`. The tests in `test/fabric_sandbox/lua_test.gleam` check the
functions models commonly use and these gaps.

## Tests

From the repository root, `nix develop --command bash scripts/test.sh` builds and
tests this package with the others. In this directory, `gleam test` runs its
tests alone.
