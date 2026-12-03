# Keep each model reply in the run record

<a id="adr-0028"></a>

Proposed with the change that adds it; the pull request's merge accepts it. An
application that keeps a run as training or evaluation data reads the run's
tool calls from `Snapshot.actions` and its totals from `turns_used`, `status`
and `usage`, for any ending. It could not read what each model attempt cost:
the usage of one reply reached only the `model_turn` telemetry event, which a
handler must be attached to receive while the run is live, and no part of
Fabric recorded how long a model call took.

## Decision

The run record keeps one entry per recorded model reply.

- **The value.** `run.ReplyRecord(turn, usage, duration)`: the model attempt
  the reply answered (the same number as `ActionId.turn` of the calls it
  requested), the usage the provider reported for it (`None` when it
  reported none, never zero), and how long its model call took.
  `Snapshot.replies` lists them oldest first.
- **Which attempts.** An entry is written when the controller applies a
  reply. An attempt whose call failed (retried or not), was cancelled, or
  was lost with its runner has none; recovery calls the model again as a new
  attempt. A reply is applied at most once per attempt, so no attempt has
  two entries.
- **The duration.** The runner's model task reads its node's monotonic clock
  in milliseconds just before it calls the model and again when the call
  returns, and sends the difference with the result as a `Duration`, so the
  unit is fixed where the clock is read. The retry wait and
  Fabric's admission checks before the call are outside it. The runner read
  no clock at that point before; this is one process-local read on each
  side of the call, and no store clock is read. The controller stays pure:
  the duration arrives as part of the reply event.
- **The run record.** The entries are stored as an optional `"replies"` key,
  written in any writer version once the run has one. A record without the
  key reads as a run with no recorded reply, which is true of every record
  stored before this change. No record version was added.

## Rejected alternatives

- **Recording failed attempts too.** A failed call has a duration and an
  error worth keeping for latency and reliability figures, but no usage. It
  would need a second variant carrying the stored error, which is more than
  the reported gap requires. What would bring it: an application that needs
  the time spent in failed or retried calls from the record rather than from
  telemetry. The stored shape allows adding a tagged entry later.
- **Wall-clock start and end timestamps.** They would place each reply in
  time, but they need a clock read the runner does not otherwise make, they
  move with clock corrections, and a duration answers the question asked.
- **Leaving per-reply usage to telemetry.** Telemetry is not retained: an
  application that reads a run later, or whose handler was detached, cannot
  recover it, and the event carries no duration.
- **Record version 11.** As in ADR 0022, a new version would make a node
  still on the previous release refuse every record a new default writer
  stores. The key is additive and a reader that ignores it is correct about
  everything else.

## Compatibility

`run.Snapshot` gains a field. Code that reads it by label, or updates it with
`..`, is unaffected; a construction that names every field adds `replies`.
The snapshot's documentation already says Fabric may add fields.

Stored data needs no migration. A node on an earlier release reads a record
that carries the key and ignores it; if that node then writes the record, the
replies are dropped from that write, and later replies start a new list.
`fabric_postgres` stores records as opaque bytes and is unaffected. A record
grows by one small object per reply, bounded by the run's turn limit.
