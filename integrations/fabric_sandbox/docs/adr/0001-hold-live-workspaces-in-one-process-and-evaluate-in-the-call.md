# Hold live workspaces in one process and evaluate in the call

<a id="adr-0001"></a>

Proposed with the change that builds the package; the pull request's merge
accepts it. It implements the parent [ADR 0036](../../../../docs/adr/0036-one-sandbox-package-with-its-own-persistence.md),
which settles the package, the `lua(source)` tool, its bounds and its persistence port.

## Decision

- A workspace belongs to one run, keyed by its run id. A sub-agent's run has its
  own. Two calls of a run that the model makes in one turn take turns, in the
  order they reach the sandbox.
- One sandbox process holds the live workspaces and a turn lock per run. The
  call's own task loads, evaluates and saves, so a slow evaluation or storage
  blocks only its run, and a task that dies releases the lock with the
  workspace as it was.
- Each evaluation runs in a fresh process with a fresh Luerl state; only the
  workspace carries over between calls. A Lua error keeps the writes made
  before it, as running a script does. A kill on the time or heap bound keeps
  nothing, because the writes lived in the killed process.
- The result is text the model reads, ending with a line that names the tree.
  The application reads the id from that line; a structured result would reach
  the model as JSON on every call.
- Persistence saves only a tree whose id changed and records it as the run's
  latest; a run whose workspace is not live starts from its latest tree. A
  failed save is noted in the result and the call still succeeds: the live
  workspace holds the tree.

Rejected: one process per workspace, which needs a dynamic supervisor and lets
storage failures crash shared state. Rejected: a workspace per agent shared by
its runs, which makes concurrent runs race on files that neither owns.

## Consequences

- Live workspaces stay until the application releases their runs; the sandbox
  does not watch runs end.
- A run recovered in another VM finds its workspace only through persistence;
  with `none` it starts empty without notice, since nothing recorded its tree.
