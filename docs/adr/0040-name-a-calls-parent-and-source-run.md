# Name a call's parent run and source run

<a id="adr-0040"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
A tool that keeps state beside the transcript, such as the sandbox's workspace,
keys it by run. A sub-agent's run and a run that continues another's
conversation (ADR 0034) start with nothing: the tool cannot tell which run's
state they should start from, because `tool.Call` names only its own run.

## Decision

`tool.Call` names two more runs, both `Option(RunId)`:

- `parent`: the run that started the call's run, for a sub-agent or a graph's
  child or fork member; `None` for a root.
- `source`: the run the call's run carries on from, set by the application
  when it starts a run from another's history (`input.with_source`); `None`
  otherwise.

The run keeps its source in its record from version 11 (key `"source"`), so a
recovered run's calls name it too. A store whose writer is older refuses such
a start with `HistoryUnsupported` before storing anything, as it refuses a
view's history. Fabric gives no meaning to either id beyond naming it; what a
tool does with them is the tool's own contract.

Rejected: passing the parent's state into the child's prompt, which puts files
in the transcript; and a tool-specific hook on delegation, which ties the core
to one tool's notion of state.

## Consequences

- `tool.Call` gains two fields, a breaking change for code that builds one by
  position (the 0.9 migration guide).
- The sandbox copies a parent's or source's workspace on a child's first call
  (sandbox ADR 0002).
