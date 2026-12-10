# Name a call's parent run and source run

<a id="adr-0040"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
A tool that keeps state beside the transcript, such as the sandbox's workspace,
keys it by run. A sub-agent's run and a run that continues another's
conversation (ADR 0034) start with nothing: the tool cannot tell which run's
state they should start from, because `tool.Call` names only its own run.

## Decision

`tool.Call` names the runs its run came from:

- `ancestors: List(run.Parent)`: the run's ancestor chain, parent first and
  root last; empty for a root. It replaces a single parent field: the first
  link is the parent. Each link is the `run.Parent` that started the run
  below it: `AgentParent(run, action)` names the delegating action, whose id
  carries the turn it was asked for in; `GraphParent` and `GraphBranch` name
  the graph activation whose node started it, since a graph has no turns.
- `source: Option(RunId)`: the run the family carries on from, the one its
  root's input named (`input.with_source`). Every run of the family carries
  it, a root its own, so a sub-agent of a continuation can reach the source's
  state past the root; `None` when the root named none.

The call's own action id carries its run's current turn, so a tool can tell
which turn each of its calls belongs to.

Fabric builds the chain for each call of a sub-agent from the ancestors'
stored records, so a recovered run's calls carry it too. That costs one store
read per ancestor per tool call. The chain holds at most 64 links and never
names a run twice; when a record cannot be read, the chain stops at the last
link read and `source` is `None`. A run started with a source keeps it in its
record from version 11 (key `"source"`). A store whose writer is older refuses such a start with
`HistoryUnsupported` before storing anything, as it refuses a view's history.
Fabric gives no meaning to these ids beyond naming them; what a tool does with
them is the tool's own contract.

The chain names the delegating turn because a tool that copies state into a
child must pick a point that does not depend on timing: the end of the turn
before the delegation. What the parent did in the delegating turn's batch can
run beside the child, and a copy taken during it would differ from run to run.

Rejected: only the parent's id, which cannot say when the delegation happened
or reach a grandparent's state through a parent that keeps none; passing the
parent's state into the child's prompt, which puts files in the transcript;
and a tool-specific hook on delegation, which ties the core to one tool's
notion of state.

## Consequences

- `tool.Call` gains `ancestors` and `source`: code that builds one with every field, by
  label or by position, no longer compiles; a match with `..` compiles
  unchanged (the 0.9 migration guide).
- Every tool call of a sub-agent reads its ancestors' records, one store read
  per ancestor, whether or not the tool uses the chain.
- The sandbox seeds a child's workspace from its parent's tree at the end of
  the turn before the delegating turn, and a root's from its source's last
  tree (sandbox ADR 0002).
