#let terms = (
  (slug: "term-sb-workspace", title: [Workspace], body: [A bounded tree of files, each a normalized relative path and its bytes, held as a value. Every change makes a new workspace.]),
  (slug: "term-sb-tree", title: [Tree id], body: [The name of a workspace's contents, derived from every path and its bytes. Two workspaces with the same files share it; any change gives another.]),
  (slug: "term-sb-live", title: [Live workspace], body: [The workspace the sandbox process holds for one run, between that run's calls. Releasing the run drops it; persisted trees remain.]),
  (slug: "term-sb-seed", title: [Seed tree], body: [The tree a run with none of its own starts from: for a sub-agent, its parent's tree at the end of the turn before the delegating turn, or the parent's own seed when it had none then; for a continuation, its source run's latest. The run works on a copy.]),
  (slug: "term-sb-boundary", title: [Turn-boundary tree], body: [A run's tree as it stood at the end of one of its turns. The sandbox keeps those its live sub-agents may still seed from.]),
  (slug: "term-sb-scope", title: [Tree scope], body: [The runs whose trees a run may read by id: by default those with its root and those it continues from along the source chain. Outside it a tree reads as not available.]),
  (slug: "term-sb-evaluation", title: [Evaluation], body: [One run of a Lua chunk in its own process over a workspace. It finishes, stops at a Lua error, or is killed by its time or heap bound.]),
  (slug: "term-sb-port", title: [Tree persistence], body: [The package's optional port that saves a tree under its id as an owner's latest, answers an owner's latest tree id and loads a tree by id.]),
  (slug: "term-sb-retained", title: [Not retained], body: [The answer for a tree id that neither a live workspace nor the persistence holds, because it was never saved or its storage removed it.]),
)
