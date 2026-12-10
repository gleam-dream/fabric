# Copy a parent's workspace into its sub-agents

<a id="adr-0002"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
It implements the parent [ADR 0040](../../../../docs/adr/0040-name-a-calls-parent-and-source-run.md)
and changes ADR 0001, where a sub-agent's run started with an empty workspace.
A sub-agent asked to work on the parent's files could not see them, and the
parent could not see what the sub-agent wrote.

## Decision

- A run still owns its own workspace; no two runs write one. A run with no
  tree of its own starts, on its first call, from a copy of its seed tree,
  and the first result names that tree. The copy is saved as the run's own.
- A sub-agent's seed is its parent's tree as it stood at the end of the turn
  before the delegating turn, which the call's ancestor chain names. A parent
  with no tree at that point passes on its own seed, recursively up the chain,
  so a coordinator that never runs Lua still passes on its parent's files. A
  graph run has no workspace and no turns, so it passes on its own seed. At
  the root the seed is empty.
- A continuation's seed is its source run's latest tree.
- The parent's writes in the delegating turn are never visible to that turn's
  sub-agents, since that turn's calls may run beside them. The tool's
  description tells the model to write files, then delegate in a later turn.
  Sub-agents started in one turn therefore all start from the same tree, by
  construction, and none sees another's writes.
- The sandbox keeps a run's turn-boundary trees while sub-agents that may
  still seed from them are live, and drops them when those sub-agents are
  released. Without a live workspace the seed comes from the persistence: the
  parent's latest save of a turn before the delegating one. Otherwise the run
  starts empty, and the first result says which run's tree was not retained.
- `fs.read_tree(tree, path)` and `fs.list_tree(tree, [prefix])` read another
  tree, read only, by the id a result names, such as a sub-agent's final tree.
  They read live workspaces, trees kept for released sub-agents, and the
  persistence.
- A run reads by id only the trees of its family: those owned by a run with
  its root, or by a run it continues from along the source chain. Every
  persisted tree records the run that owns it. A tree outside the scope reads
  as not available, the same answer as a tree no one holds, so an id learnt
  elsewhere reveals nothing. `fabric_sandbox.with_tree_scope(fn(run, owner) ->
Bool)` widens the scope, as `agent.with_recall_scope` widens a recall's
  (parent ADR 0034).
- A released sub-agent's final tree is kept with its parent's entry until the
  parent is released, so the parent can read it without persistence. Only a
  sub-agent's tree is kept, not a continuation's, and only while the parent's
  entry exists; kept trees are held once per id.

Rejected: sharing the parent's workspace, which races parallel sub-agents and
lets a sub-agent change files under its parent; copying the parent's latest
tree, which includes or misses the delegating turn's writes depending on
timing; and copying the tree into the child's prompt, which puts files in the
transcript.

## Consequences

- A parent's files are visible to its sub-agents, and their changes come back
  only as trees the parent reads.
- Memory holds a parent's turn-boundary trees while its sub-agents are live,
  and its released sub-agents' final trees until its own release.
- The package depends on Fabric by path until a Fabric release has
  `tool.Call`'s ancestor chain, source and reads.
