# A child's record always holds its family

Follows the change that stores a child's ancestor chain in its record
(`docs/adr/0040-name-a-calls-parent-and-source-run.md`). For the next breaking
release. The direction is chosen; the design below is a proposal to decide
before anything is built.

## Problem

A run's place in its family is five separate state fields in both the agent
and the graph controller: `parent`, `root`, `root_exact`, `ancestors` and, for
an agent, `source`. They repeat one another: the root is the last link of a
complete chain. They can also disagree, and a child record from an older
release can miss some of them. So Fabric still keeps code that derives a root
or a chain from other runs' records, reports a root it could only guess, and
fails a tool call when it cannot read a chain whole.

## Proposal

One internal value, named here `Family`, replaces the five fields:

- a root, with the source its input named; or
- a child, with the link to its parent, the links above it and the family's
  source.

The root's id is computed from it: the run itself, or the run of the last
link. A child cannot be built or decoded without its chain, so no state is
partial and nothing is looked up.

`tool.Call` keeps `ancestors` and `source` as they are. A type that marks a
chain as whole or cut short is not needed: only whole chains exist.

Optional, additive: `tool.root(call)`, the id of the family's root run. The
sandbox derives it from the last link today, and any tool that groups state
by family needs the same.

## What it deletes

- `root_exact` in both controllers and both record formats, and
  `record.lineage_root`.
- `resolve_root`, `settle_root`, `climb` and `Root` in
  `src/fabric/internal/ancestry.gleam`.
- The chain lookup, its retries, and the tool call that fails when it cannot
  read a chain.
- The public telemetry event `root_inferred`, with `RootInferred` and
  `RootProblem`.
- The tests that exist only for these, much of
  `test/fabric/legacy_root_test.gleam` among them.

The check that every ancestor still accepts work stays: it reads their
present state, which no stored value can answer.

## What changes for applications

- Handlers of `telemetry.root_inferred` are removed. No user of it was found
  in the maintainer's local checkouts; other users are unknown.
- Agent and graph records each move to a new version. Every node that reads
  the store runs the new release before any node writes the new versions.
- A child record of an earlier version is refused as an unsupported version.
  Before upgrading, an application finishes or cancels every family with
  sub-agents or graph children. Root records of earlier versions, which need
  no chain, stay readable.

## To decide

1. Whether refusing earlier child records also covers finished ones, which
   applications may still open to read their history. Refusing them all
   deletes the most. Reading finished ones without a chain keeps a second,
   partial shape.
2. Whether a release first offers a way to list the families that would be
   refused, so that an application knows when it may upgrade.
3. Whether `tool.root(call)` ships with it.

## Issues

- `issues/01-one-family-value.md`: the value, both record formats, the
  deletions, the migration guide and the design layer.
