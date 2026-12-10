# Bind the run's reads into Lua

<a id="adr-0003"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
It implements the parent [ADR 0041](../../../../docs/adr/0041-let-code-call-a-runs-reads.md):
Lua code calls the reads of its run, so a model can gather and compute in one
call instead of one turn per read.

## Decision

- The `tools` table holds one function per read code may call:
  `tools.<name>{...}` calls it with a table as its input and returns its
  output. `tools.all{{name, args}, ...}` calls several at once, within the
  run's concurrency, and returns their outputs in order, raising on the first
  failure.
- Values cross as JSON. A Lua table with keys 1..n is an array, any other
  table an object, and an empty table `{}`; JSON null is the single value
  `tools.null`. A text output is a Lua string. Each output is bound by the
  call's result limit, 1 MiB by default.
- A refusal, a failed read or an invalid argument raises a Lua error naming
  the read, which `pcall` catches; an uncaught one ends the evaluation as any
  Lua error does.
- The tool's description lists each read as a compact Lua signature rendered
  from its input and output schemas, with its description:
  `tools.account{id = string} -> {name = string}: Returns an account.` A
  read name that is not a Lua identifier, or is a keyword, is quoted:
  `tools["get-orders"]{...}`, and so is such a property name:
  `{["first-name"] = string}`.
- The tool reserves the read names `all` and `null`
  (`tool.reserving_read_names`), so `agent.build` refuses a code-callable read
  that would hide `tools.all` or `tools.null`.
- Each read the code calls is a nested action of the `lua` call, in the
  parent's sense, recorded and decided by the policy as the model's calls are.
- The evaluation's time limit counts only the time the code runs. It pauses
  while the code waits on a read, its queueing and the wait for its slot back
  included, so slow reads do not use up the code's time. Fabric's tool timeout
  still counts the whole call (parent ADR 0041).
- The `lua` tool replays (two attempts), exactly once over the workspace.
  Saves are keyed by the Fabric action id, and each persisted save carries the
  tree its action started from; the sandbox also holds that tree in memory
  from the start of the call. A rerun of the same action, after its task
  crashed or its node restarted, starts from that tree, never from what the
  crashed attempt saved. When that tree is no longer held (its save failed,
  then the node restarted), the rerun fails with that reason and leaves the
  workspace as it is, rather than start from another tree. An attempt that
  never saved and whose node restarted left no writes and no record, so its
  rerun runs as a new call would, from the run's latest tree, and still
  applies once. Its repeated reads
  that succeeded are answered from the run's record.

Rejected: a Lua module per read, which costs a call to discover; and passing
outputs as JSON text, which leaves every caller to decode.

## Consequences

- A rerun sees the workspace its first attempt saw, so its writes are applied
  once. Its output can differ from the first attempt's only through
  non-determinism, such as the clock or a read that runs again because it
  failed or was withdrawn.
- A rerun starts from its own starting tree even when other `lua` calls of
  the same batch have since run on top of its first attempt. The rerun's
  result becomes the run's latest tree, and those later calls' writes are
  lost from it.
- A rerun whose starting tree is gone fails, and the model sees why. The call
  may have applied once, so a new call may repeat its work; starting empty
  would drop the run's files, and starting from the latest tree would apply
  the call twice.
- A changed set of reads changes the tool's description, and so the requests
  Fabric sends.
