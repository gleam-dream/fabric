# One sandbox package with its own persistence

<a id="adr-0036"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
Freehand (arXiv 2612.02442) gives the model a bash shell in a container, and
its models keep work outside the transcript by writing files. Fabric's agents
will not get a shell by default: a model-managed view (ADR 0033) and the
application's own tools are the core, and a shell in a container remains a
tool anyone can add. What a Fabric agent lacks is a place to keep files outside
its view and a safe place to compute.

## Decision

- One package, `fabric_sandbox`, beside `fabric_postgres` in the Fabric
  repository, gives an agent a virtual file system and an evaluator over it.
  It depends on Fabric.
- The evaluator is Luerl, Lua implemented on the BEAM. It reaches nothing
  outside the process unless given functions, so its file functions are bound
  to the virtual file system alone, and a process heap limit and a kill on
  timeout bound each evaluation.
- Persistence is the package's own optional port: none, a database or S3.
  Fabric's store is unchanged.
- A tool result names the workspace tree it produced. A tree that is no longer
  held, because it was never persisted or its storage deleted it, is answered
  as no longer retained, as recall answers for a pruned run.

- The model receives one tool, `lua(code)`, that lists, reads, writes and
  computes over the workspace. Its default bounds, each settable by the
  application: 16 KiB of printed output, beyond which the output is truncated
  with a note naming the file that holds all of it; 10 seconds; about 400 MB of
  process heap.
- Luerl 1.5.1, the latest release, leaves `string.gmatch` a stub that always
  fails, though its main branch implements it. The package installs a Lua
  `gmatch` before the model's code runs and tests it, with the standard
  functions models commonly use; it raises its Luerl requirement and drops the
  polyfill once a release implements `gmatch`.

Rejected: files in Fabric's store, retained with the records that name them.
That keeps every named tree available, but it refuses a scratch workspace
under a durable record store, cannot govern deletion rules of external storage
such as S3, and grows every backend's contract. Also rejected for the tool surface: direct file tools beside `lua`, which cost
their declarations on every model call for what one line of Lua does; an
application adds such tools as ordinary Fabric tools when its model needs them.
Also rejected: a workspace and
an evaluator as separate packages, because no one has asked for one without
the other.

## Consequences

- A recovered run can find its workspace gone and continue differently than it
  would have; its record, which holds every tool result, is unaffected, and
  files carry no execution authority.
- Neither the workspace nor the evaluator is usable without Fabric.
