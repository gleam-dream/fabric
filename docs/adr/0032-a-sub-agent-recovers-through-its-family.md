# A sub-agent recovers through its family

<a id="adr-0032"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
`fabric.recover` accepted the id of a sub-agent run (`agent.with_sub_agent`)
and drove it to its end, but the end never reached its agent parent. A child
recovered by its own id has no link to its parent, so it sends the parent no
result. An agent record gives discovery no child dependency. The finished
child also leaves no expired lease. So a live or parked parent, and the
sweeper registered for its root, never returned to the delegation; only an
explicit recovery of the root applied the child's answer. Graph parents do
not have this gap: a parked graph watches its child through the store, and
discovery observes changed graph children.

## Decision

A sub-agent recovers through its family, and only there.

- **`fabric.recover` and `fabric.open` refuse a sub-agent run's own id**
  with `fabric.SubAgentRun(root:)`, before anything is taken over or
  checked against the caller's agent. `root` is the family's root run, as
  the record's ancestry resolves it, which may be a graph that manages the
  sub-agent's parent; that root is recovered with `graph.recover`. Its kind
  is `Refused`. Nothing is changed: no lease is taken and no record is
  written. `open` refuses for the same reason as `recover`: a handle opened
  by the child's id builds a runner with no parent, so a command through it
  that starts work drives the child to an end its parent never receives.
  Both decide on the record they load once, so a failed read is reported
  as that failure, never passed over.
- **The family's paths are unchanged.** Recovering the root recovers its
  sub-agents in turn. `fabric.child` reaches a sub-agent through its root's
  handle, and its end reaches the parent. The sweeper registered for the root
  recovers a sub-agent whose lease expired through that root.
- **Graph children keep direct recovery.** A run a graph manages (a managed
  agent or a subgraph) may still be recovered through its own handle, because
  its parked graph parent is woken by the child's commits and discovery
  observes it.

## Rejected alternatives

- **Deliver from a directly recovered sub-agent.** The child would need its
  parent's agent and context to command the parent, and the caller of
  `recover` supplied only the child's.
- **A child dependency for agent parents in discovery.** It changes the
  discovery projection version and backend refresh for a path the family
  already covers.
- **Documenting that direct recovery needs the parent's recovery
  afterwards.** It leaves a public call that strands a delegation unless the
  caller remembers a second one.

## Consequences

- A sub-agent has exactly one way in: through its family's root. A sub-agent
  whose root cannot be read (`CorruptRecord`, or `UnsupportedVersion` after
  a rollback to an older Fabric) has no recovery path and cannot be opened:
  its own id is refused and its root fails to load. This is accepted rather
  than given an escape hatch; the root's record is repaired, or the newer
  Fabric is restored, first.
- A finished sub-agent's typed answer is read through its root's handle
  (`fabric.child`), as the text it stored, which the child's answer codec
  decodes.

## Verification

`test/fabric/child_recovery_test.gleam`: after every process is lost, and on
a leased store from the parent's node and from another node, recovering a
sub-agent by its id is refused naming the root (under the sub-agent's agent
and under its parent's), leaves both records unchanged, and the root's
recovery then completes the family once with no repeated model call. A
sub-agent of a graph's managed agent is refused naming the graph, by
`recover` and by `open`, and `graph.recover` completes it. Graph managed
agents, subgraphs and fork members recovered through their own handles still
complete their parents. `test/fabric/delegation_test.gleam`: opening a
sub-agent by its id is refused, and opening the root and answering the
child's approval through it completes the family.
`test/fabric/stored_answer_test.gleam` reads a sub-agent's typed answer
through its root. `examples/usage` shows the refusal.

## Compatibility

A new variant of `fabric.Error`, whose documentation already asks callers
to keep a catch-all. A caller that recovered or opened a sub-agent by its id
now gets the refusal and recovers or opens the root instead, reaching the
sub-agent with `fabric.child`. Nothing stored changes.
