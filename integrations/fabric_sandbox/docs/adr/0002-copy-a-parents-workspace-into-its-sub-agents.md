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
  before the delegating turn, which the first link of the call's ancestor
  chain names. A parent with no tree at that point passes on its own seed,
  recursively up the chain, so a coordinator that never runs Lua still passes
  on its parent's files. A graph run has no workspace and no turns, so it
  passes on its own seed. The root's seed is the last tree of the source its
  input named (`tool.Call.source`), which every run of the family carries;
  with no source it is empty.
- The parent's writes in the delegating turn are never visible to that turn's
  sub-agents, since that turn's calls may run beside them. The tool's
  description tells the model to write files, then delegate in a later turn.
  Sub-agents started in one turn therefore all start from the same tree, by
  construction, and none sees another's writes.
- The sandbox keeps per run its live tree and one turn-boundary tree: the
  latest its earlier turns left. A later turn replaces it and the run's
  release drops it. One is enough because a batch's sub-agents end before the
  parent's next turn. Without a live entry the seed comes from the
  persistence: the last of the parent's saves whose turn is before the
  delegating one. Otherwise the run starts empty, and the first result names
  the run whose tree was not retained.
- `fs.read_tree(tree, path)` and `fs.list_tree(tree, [prefix])` read another
  tree, read only, by the id a result names, such as a sub-agent's final tree.
  They read live workspaces, trees kept for released sub-agents, and the
  persistence.
- A run reads by id only the trees of its family: a tree is readable when one
  of the runs that left it shares the reader's root, or is on the reader's
  source chain (the source, its source, and so on, at most 64 runs). Every
  persisted save records its owner, the owner's root and source. A tree
  outside the scope reads as not available, the same answer as a tree no one
  holds, so an id learnt elsewhere reveals nothing.
  `fabric_sandbox.with_tree_scope(fn(run, owner) -> Bool)` admits more, as
  `agent.with_recall_scope` widens a recall's (parent ADR 0034); a tree is
  readable when either says so. The application's own `fabric_sandbox.tree`
  is not scoped.
- A sub-agent's first call creates its delegating parent's entry if the
  sandbox has none, so a parent that delegates before it runs Lua still keeps
  its children's trees. A released run's final tree is kept with its parent's
  entry, until the parent is released, only when its first link is an agent
  parent whose entry exists. A continuation's source and a graph parent never
  keep one, and a child released after its parent leaves nothing behind. Kept
  trees are held once per id.

Rejected: sharing the parent's workspace, which races parallel sub-agents and
lets a sub-agent change files under its parent; copying the parent's latest
tree, which includes or misses the delegating turn's writes depending on
timing; and copying the tree into the child's prompt, which puts files in the
transcript.

## Consequences

- A parent's files are visible to its sub-agents, and their changes come back
  only as trees the parent reads.
- Memory holds per run its live tree and one turn-boundary tree, and its
  released sub-agents' final trees, until its own release.
- The package depends on Fabric by path until a Fabric release has
  `tool.Call`'s ancestor chain, source and reads.
