#let terms = (
  (slug: "term-sb-workspace", title: [Workspace], body: [A bounded tree of files, each a normalized relative path and its bytes, held as a value. Every change makes a new workspace.]),
  (slug: "term-sb-tree", title: [Tree id], body: [The name of a workspace's contents, derived from every path and its bytes. Two workspaces with the same files share it; any change gives another.]),
  (slug: "term-sb-live", title: [Live workspace], body: [The workspace the sandbox process holds for one run, between that run's calls. Releasing the run drops it; persisted trees remain.]),
  (slug: "term-sb-seed", title: [Seed tree], body: [The tree a run with none of its own starts from: for a sub-agent, its parent's tree at the end of the turn before the delegating turn, or the parent's own seed when it had none then; for the root, the last tree of the source its input named, which every run of the family carries. The run works on a copy.]),
  (slug: "term-sb-boundary", title: [Turn-boundary tree], body: [The latest tree a run's earlier turns left. The sandbox keeps one per run, replaced by a later turn and dropped on release, since a batch's sub-agents end before the parent's next turn.]),
  (slug: "term-sb-scope", title: [Tree scope], body: [The trees a run may read by id: by default those left by a run with its root or by a run on its source chain, and any the application's with_tree_scope admits. Outside it a tree reads as one no one holds.]),
  (slug: "term-sb-evaluation", title: [Evaluation], body: [One run of a Lua chunk in its own process over a workspace. It finishes, stops at a Lua error, or is killed by its time or heap bound.]),
  (slug: "term-sb-port", title: [Tree persistence], body: [The package's optional port that saves a tree with the save that left it (owner, root, source, turn, call id, started-from tree), answers an owner's saves oldest first, and loads a tree by id with its saves.]),
  (slug: "term-sb-retained", title: [Not retained], body: [The answer for a tree id that neither a live workspace nor the persistence holds, because it was never saved or its storage removed it.]),
)
