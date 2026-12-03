# Keep each model reply in the run record

Status: in-progress
Category: enhancement

## What

Record each model reply in the run record and expose it as
`Snapshot.replies` (`run.ReplyRecord(turn, usage, duration)`). The runner's
model task times the model call on its node's monotonic clock; the
controller appends the entry when it applies the reply. Stored as an
optional `"replies"` key, with no record version change.

## Acceptance

- A completed run's snapshot lists one entry per reply, with the reported
  usage, `None` for an unreported one, and a duration that covers the call.
- A failed or cancelled run keeps the replies recorded before its ending.
- An attempt whose call failed has no entry.
- The record round-trips the key in every writer version; a record without
  it decodes with no replies; the frozen version-2 reader ignores it.
- `examples/usage` shows reading a rested run's calls, replies and totals.

## Comments

AI-assisted contribution. Built on branch `feat/turn-usage-in-snapshot`.
