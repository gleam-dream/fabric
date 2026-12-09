# Copy a parent's workspace into its sub-agents

<a id="adr-0002"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
It implements the parent [ADR 0040](../../../../docs/adr/0040-name-a-calls-parent-and-source-run.md)
and changes ADR 0001, where a sub-agent's run started with an empty workspace.
A sub-agent asked to work on the parent's files could not see them, and the
parent could not see what the sub-agent wrote.

## Decision

- A run still owns its own workspace; no two runs write one. A run with no
  tree of its own starts, on its first call, from a copy: a sub-agent from its
  parent's latest tree, a continuation from its source run's latest. The live
  workspace of that run is preferred, then its persisted latest tree, then an
  empty workspace. The first result notes the tree it started from, and the
  copy is saved as the run's own once.
- Sub-agents started in one turn each copy the same parent tree and work in
  parallel; none sees another's writes.
- `fs.read_tree(tree, path)` and `fs.list_tree(tree, [prefix])` read another
  tree, read only, by the id a result names, such as a sub-agent's final tree.
  They read live workspaces, trees kept for released sub-agents, and the
  persistence.
- A released sub-agent's final tree is kept with its parent's entry until the
  parent is released, so the parent can read it without persistence.

Rejected: sharing the parent's workspace, which races parallel sub-agents and
lets a sub-agent change files under its parent; and copying the tree into the
child's prompt, which puts files in the transcript.

## Consequences

- A parent's files are visible to its sub-agents, and their changes come back
  only as trees the parent reads.
- Memory holds a released sub-agent's final tree until its parent's release.
- The package depends on Fabric by path until a Fabric release has
  `tool.Call.parent`.
