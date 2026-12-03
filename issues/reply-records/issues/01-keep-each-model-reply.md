# Keep each model reply in the run record

Status: in-progress
Category: enhancement

## What

Record each model reply in the run record and expose it as
`Snapshot.replies`, a `run.Replies` of `run.ReplyRecord(turn, usage,
duration)`: every reply, or those kept by a record that lost some. The
runner's model task times the model call on its node's monotonic clock; the
controller appends the entry when it applies the reply. Stored under a
`"replies"` key in every write, with no record version change.

## Acceptance

- A completed run's snapshot lists one entry per reply, with the reported
  usage, `None` for an unreported one, and a duration that covers the call.
- A failed or cancelled run keeps the replies recorded before its ending.
- An attempt whose call failed has no entry.
- The record round-trips the key in every writer version; the frozen
  version-2 reader ignores it.
- A record without the key reads as missing replies, unless its run started
  no model attempt, and replies applied afterwards stay marked as kept: no
  write makes such a record read as holding every reply.
- Decoding refuses replies with a negative duration or token count, with
  turns repeated, out of order or beyond `turns_used`, and a full list
  that does not add up to the usage totals.
- A reply whose commit was lost with its runner leaves neither the reply
  nor its tokens, and one whose commit was stored is kept once with them.
- A sub-agent's replies are in its own run and absent from its parent's.
- On a run recorded from its start, the replies add up to the usage totals.
- The retry wait is outside a reply's duration.
- `fabric_postgres` returns a record with replies byte for byte.
- `examples/usage` shows reading a rested run's calls, replies and totals.

## Comments

AI-assisted contribution. Built on branch `feat/turn-usage-in-snapshot`.
