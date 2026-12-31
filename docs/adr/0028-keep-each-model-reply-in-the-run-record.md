# Keep each model reply in the run record

<a id="adr-0028"></a>

Proposed with the change that adds it; the pull request's merge accepts it. An
application that keeps a run as training or evaluation data reads the run's
tool calls from `Snapshot.actions` and its totals from `turns_used`, `status`
and `usage`, for any ending. It could not read what each model attempt cost:
the usage of one reply reached only the `model_turn` telemetry event, which a
handler must be attached to receive while the run is live, and no part of
Fabric recorded how long a model call took.

[ADR 0049](0049-count-the-tokens-of-failed-calls.md#adr-0049) replaces its rule that a failed attempt has no entry.

## Decision

The run record keeps one entry per recorded model reply.

- **The value.** `run.ReplyRecord(turn, usage, duration)`: the model attempt
  the reply answered (the same number as `ActionId.turn` of the calls it
  requested), the usage the provider reported for it (`None` when it
  reported none, never zero), and how long its model call took.
- **Every reply, or known to be missing some.** `Snapshot.replies` is a
  `run.Replies`: `EveryReply(replies)` when the record holds every reply
  of the run, oldest first, or `RepliesMissing(kept)` when it lost some,
  with those it kept. A consumer that wants each attempt's cost matches
  `EveryReply` and has them all, or learns from the type that it does not.
  A plain list could not say this: an empty list, or one that starts at a
  late turn, looked the same whether the run had no earlier reply or an
  earlier release had dropped them, while `usage` and `turns_used` still
  counted the dropped ones.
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
- **The run record.** The replies are stored as a `"replies"` key holding
  a tagged object (`every` or `missing`) with the list. Every write stores
  the key, in any writer version, and no record version was added.
- **How loss is detected.** A release that kept no replies (0.6.1 and
  earlier) ignores the key and drops it when it writes the record. The
  key's absence is therefore the evidence: a record without it reads as
  `RepliesMissing([])`, unless the run has started no model attempt
  (`turns_used` is 0), when it had no reply to lose and reads as
  `EveryReply([])`. This covers records stored before this change and
  records an earlier node wrote during a rolling deployment alike. A reply
  applied to a record that is missing replies is appended to what it kept,
  under the same tag, so a record never returns to `every`: an earlier
  node's next write removes the key again, and this release's writes keep
  the tag.

- **What decoding checks.** As ADR 0020 has decoding validate shape and
  links, a record is corrupt when a stored reply has a negative duration or
  token count, when the replies' turns do not rise from 1 to at most
  `turns_used` (so none is repeated and none answers an attempt the run
  never made), or when a list tagged `every` does not add up to the
  record's usage totals and its count of replies without usage. Kept
  replies are a part of the run and are not held to the totals. The totals
  check confirms a claim the record makes; it is not how loss is detected.

- **Usage a model cannot have reported.** The decoding check would make a
  run unreadable if a model's negative count reached the record. The
  controller therefore refuses a reply that reports a negative input,
  output or thought count before applying anything of it: the attempt ends
  as the existing `model.InvalidReply` failure, which is not retried, so
  the run ends `Failed(ModelFailed)` with no reply recorded and its totals
  unchanged. This is the one place a reply enters the controller, so it
  covers `fabric/llm` and custom models alike. A non-negative reply is
  recorded as before.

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
- **A plain list with the key written only when non-empty.** This was the
  first shape. It kept an untouched record's bytes, and it could not tell
  a run without replies from a record that lost them.
- **Deciding completeness by comparing the list with the totals.** The
  record already totals its replies' tokens and counts those that reported
  none (`unreported_replies`), so a reader could call a list complete when
  it adds up to them. No stored count is of replies as such: a dropped
  reply that reported zero tokens leaves the totals unchanged, so the rule
  would not hold for every record. Storing a count of replies beside the
  list does not help either, because an earlier release drops the count
  with the list. The key's presence needs no arithmetic and has no such
  gap.
- **Reporting how many replies are missing.** Nothing in the record counts
  replies, and `turns_used` also counts failed attempts, so a number would
  be a guess.
- **Making `model.Usage` opaque with a checked constructor.** The invalid
  value could then not be built, but every custom model and test that
  constructs or matches `model.Usage` would break, the published
  `fabric_postgres` test agents among them, one release after ADR 0022
  changed the same type. The check at the controller's entry gives the
  same guarantee for the record with no change to the type.
- **Record version 11.** As in ADR 0022, a new version would make a node
  still on the previous release refuse every record a new default writer
  stores. The key is additive and a reader that ignores it is correct about
  everything else.

## Verification

Each part of the decision is checked by named tests. Paths are relative to
the repository root; the gate (`scripts/test.sh`) runs all of them.

**The codec and the controller** (`test/fabric/record_test.gleam`,
`test/fabric/controller_test.gleam`), with no runner and no store:

- Stored shape: `replies_are_stored_in_every_record_test` (both tags, every
  writer version, the frozen version-2 reader ignoring the key) and
  `the_stored_record_with_replies_is_what_this_release_writes_test` (the
  exact stored text).
- Historical completeness, a record written by a release that kept no
  replies: `a_record_without_replies_reads_as_missing_them_test`,
  `a_record_that_lost_replies_never_reads_as_holding_them_all_test` and
  `a_reply_applied_to_a_record_that_lost_replies_is_kept_as_partial_test`.
  The earlier release's write is reproduced by removing the key from the
  stored text, which is what that release does; no 0.6.x writer runs in
  the suite.
- What decoding refuses: `replies_with_an_unknown_tag_are_corrupt_test`,
  `a_reply_with_a_negative_duration_or_token_count_is_corrupt_test`,
  `replies_out_of_order_repeated_or_beyond_the_turns_used_are_corrupt_test`
  and `every_reply_adds_up_to_the_runs_usage_test`.
- One reply per applied attempt:
  `an_applied_reply_is_recorded_once_with_its_usage_and_duration_test` and
  `handoff_and_recovery_keep_the_recorded_replies_test`.
- The invalid-usage refusal as a pure transition:
  `a_reply_with_a_negative_token_count_is_a_model_failure_test`.

**The public runtime** (`fabric.start`, `fabric.recover`, `fabric.open`
and `fabric.snapshot`, in `test/fabric/reply_record_test.gleam` unless
another file is named):

- Reply capture for each ending:
  `a_completed_run_keeps_each_reply_with_its_usage_and_duration_test`,
  `a_failed_run_keeps_the_replies_before_its_failure_test`,
  `a_cancelled_run_keeps_the_replies_it_recorded_test`,
  `a_handed_over_run_keeps_its_replies_test` and
  `an_attempt_that_failed_without_usage_has_no_reply_test`.
- The replies and the totals:
  `the_replies_of_a_run_add_up_to_its_usage_test`, and for a sub-agent
  `a_sub_agents_replies_are_in_its_own_run_test`
  (`test/fabric/delegation_test.gleam`).
- The duration: `the_wait_before_a_retry_is_outside_a_replys_duration_test`.
- Interrupted commits, with the runner killed while the backend holds the
  write: `a_reply_whose_commit_was_lost_leaves_neither_reply_nor_usage_test`
  and `a_reply_whose_commit_was_stored_is_kept_once_with_its_usage_test`.
- The invalid-usage refusal:
  `a_reply_reporting_a_negative_token_count_is_an_invalid_reply_test` ends
  the run as the model failure and opens it again from a directory store.
- A consumer's reading:
  `a_rested_run_reads_its_calls_replies_and_totals_test`
  (`examples/usage/test/fabric_usage_test.gleam`).

**PostgreSQL** (`integrations/fabric_postgres`, against a disposable
cluster): `a_record_with_replies_round_trips_test` stores the text pinned
by the core's stored-text test, reads it back byte for byte across an
insert and a replacement, and decodes it with the published core that
package builds against, which ignores the key. The adapter cannot run this
release's core until its requirement moves, so a run with replies has not
been driven end to end on PostgreSQL.

## Compatibility

This is a breaking change to the public API. `run.Snapshot` gains the field
`replies`, so code that constructs a `Snapshot` with every field, by label
or by position, and code that matches it positionally with every field, no
longer compiles until it adds the field. Code that reads fields by label,
matches with `..` or updates with `..` is unaffected. The type's
documentation asks callers to read it by label because Fabric may add
fields; that narrows who is affected and does not make the addition
compatible. `run.ReplyRecord` and `run.Replies` are new.

The published `fabric_postgres` 0.5.0 (`fabric >= 0.6.0 and < 0.7.0`) does
not construct or match `run.Snapshot` and uses no internal module, so it
compiles against a core with this change.

Stored data needs no migration. A record stored by 0.6.1 or earlier decodes;
its replies read as missing (or as none, for a run that started no model
attempt). A node on an earlier release reads a record that carries the key
and ignores it; if that node then writes the record, the replies recorded so
far are dropped, and the record reads as missing replies from then on.
`fabric_postgres` stores records as opaque bytes and is unaffected. A record
grows by one small object per reply, bounded by the run's turn limit.
