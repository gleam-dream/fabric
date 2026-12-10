# Name a call's parent run and source run

<a id="adr-0040"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
A tool that keeps state beside the transcript, such as the sandbox's workspace,
keys it by run. A sub-agent's run and a run that continues another's
conversation (ADR 0034) start with nothing: the tool cannot tell which run's
state they should start from, because `tool.Call` names only its own run.

## Decision

`tool.Call` names the runs its run came from:

- `ancestors`: the run's ancestor chain, parent first and root last; empty for
  a root. Each link names the parent run and, for an agent parent, the
  delegating action that started the child, whose id carries the turn it was
  in. A link to a graph parent names the graph run and no action, since a
  graph has no turns.
- `source`: the run the call's run carries on from, set by the application
  when it starts a run from another's history (`input.with_source`); `None`
  otherwise.

The call's own action id carries its run's current turn, so a tool can tell
which turn each of its calls belongs to.

Fabric fills the chain from the parents it already records, so a recovered
run's calls carry it too. The run keeps its source in its record from version
11 (key `"source"`). A store whose writer is older refuses such a start with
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

- `tool.Call` gains two fields: code that builds one with every field, by
  label or by position, no longer compiles; a match with `..` compiles
  unchanged (the 0.9 migration guide).
- The sandbox seeds a child's workspace from its parent's tree at the end of
  the turn before the delegating turn, and a continuation's from its source's
  latest (sandbox ADR 0002).
