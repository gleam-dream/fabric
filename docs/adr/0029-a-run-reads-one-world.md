# A run reads one world

<a id="adr-0029"></a>

Proposed with the change that adds it; the pull request's merge accepts it. An
application feeds what an agent read into a decision record that must replay
exactly. Its read tools run in Fabric's processes over a durable run, so when
the model reads one key twice while the source changes, the run holds two
contents for one read, and the consuming record cannot say which the decision
rested on. Fabric already stores every call with its exact arguments and the
full result, and never runs a recorded result again on resume. The record
needed only a rule that a read is asked once per run.

## Decision

A run reads one world: within one run, a read is answered once per distinct
question.

- **Declaring a read.** `tool.read(definition, handler)` binds a handler that
  changes nothing outside the run. Its failure is `Error(message)`, a definite
  failure the model sees: the body changes nothing, so it reports no
  uncertain effect. A read is replayable without `with_replay`, up to
  `tool.read_attempts` starts; `with_replay` on a read changes that bound. A
  read still without a result after those starts, or one queued with an
  executor that died, is uncertain like any tool.
  Every other binding behaves as before, polling included.
- **Recall.** An allowed call of a read whose arguments equal those of an
  earlier call of the same tool in the run that `Succeeded` is committed
  `Succeeded` with that recorded content in the same transition, and is never
  dispatched. A failed read is not remembered: the next identical call runs the
  body, and a later call recalls that success.
- **The same turn.** A queued read waits, instead of running, while an
  identical read of its batch runs or is queued before it in the batch. The
  wait is derived from the record and the batch order at every step and is
  never stored: dispatch, the start fence and the runner's account of what a
  lost executor held all compute it. The run's status does not need it: a
  waiting read always has a queued or running identical read beside it. A call can only wait
  for a running call or an earlier queued one, so the first queued call of a
  set of identical reads always runs and no wait is circular, whatever a
  record holds. A waiting read is never dispatched; if its task was
  dispatched before it began to wait (an earlier identical call was approved
  after it), its fence is refused. When an identical read of the batch has a
  result from its body, a success or a typed failure, every queued identical
  read takes it and names it. A failure shared this way is still not recalled
  later. An identical read whose attempts ran out and that awaits a
  reconciliation is not waited for: the queued read runs itself, and does not
  take the reconciliation (see below).
- **A reconciliation is not a read result.** A read whose attempts ran out
  is uncertain like any tool, and a person may reconcile it. That content is
  an account of what happened, not what the source said: it is never
  recalled, and an identical call in a later turn runs the body, so the
  record then holds the reconciliation and a new result for one question.
  The reconciliation's content was placed in the transcript all the same, so
  a consumer deriving what the model received treats a `Reconciled` read as
  received.
- **The policy decides first.** Recall and waiting happen only for a call the
  policy allowed, or one whose approval was answered and rechecked. A denial, a
  rejection or a handover is that call's result as before; only the body is
  skipped.
- **An approved read that waited asks again.** The runner performs a step's
  effects with that step's context: an answer's recheck context for the
  answer, the run's for its own events. An approved read that waits for an
  identical running read is not started by the answer's step, so it may only
  start in the step that approved it; if it becomes runnable later (the
  running read timed out and was queued again behind it), it asks for its
  approval again, as at recovery
  (`an_approved_read_runnable_after_its_answer_asks_again_test`). If instead
  it takes the identical read's result, it runs no body and no context is
  involved. Deriving dispatch made the same rule visible for an approved
  tool replayed after a crash or a timeout, which on `main` was started
  again with the run's context, not the answer's; it now asks again too
  (`an_approved_tool_replayed_after_a_crash_is_asked_for_again_test`).
- **A handover at admission withdraws a recall.** A policy that hands a call
  over when the reply is admitted withdraws every other call of that reply it
  allowed or that waits for an approval. A read recalled in that reply is one
  of them: it ran no body, so it becomes `NotStarted` and names no call
  (`a_handover_withdraws_a_recalled_read_of_its_reply_test`). A stop decided
  after admission (a cancellation, a host fault, a handover on a recheck)
  keeps every result the batch already has, as for a tool that finished
  before it, so a recalled read keeps its result and the call it names
  (`a_stop_after_admission_keeps_a_recalled_read_test`).
- **What "equal" is computed from.** The read's own input codec: the arguments
  decoded and encoded again, so key order and spacing do not matter and
  arguments that decode to different values are different reads. The tool
  holds this function beside the decoder that admits its arguments, and the
  pure controller calls it through the registry at each decision, on the
  stored calls, as it already calls admission. Nothing derived is stored, so
  there is one normalisation and a recovered run decides as the run did.
  Arguments the read does not decode are refused before the policy as for any
  tool, so they are never a recall. The encoding is made canonical before it
  is compared: every object's keys are sorted, at every level. json_blueprint
  encodes a record's fields in declared order, but an object held in a
  `codec.value()` field decodes through a BEAM map, whose key order for more
  than 32 keys follows the map's hash and may differ between OTP releases;
  sorting keeps the comparison the same on every node. Equality is only as
  good as the input codec: its encoding must keep every field that changes
  what the read returns (one that drops or redacts a field makes two
  questions equal, and the second gets the first's answer), and it must be the
  same on every node that runs the agent, as the agent's definition version
  already promises.
- **Scope.** One run. The memo is the run's own actions (its history and the
  current batch); a sub-agent's run has its own, and nothing is looked up
  across a family.
- **Provenance.** `run.ActionRecord.recalled_from: Option(ActionId)` names the
  action whose body produced the result, and only an action whose result was
  taken from another call carries it: a `Succeeded` action recalled from an
  earlier success (named through a recalled action to the one that ran), or a
  `Succeeded` or `ToolFailed` action that took the result of an identical read
  of its turn. Decoding refuses the key on any other state. Carrying the link
  inside the result instead (`Succeeded(content, from)`) would make the wrong
  states unrepresentable in the type, but it changes `run.ActionState`, whose
  `Succeeded(content)` and `ToolFailed(content)` application code matches by
  position everywhere, not only this unreleased field; the decoder rule gives
  the stored record the same guarantee at that cost.
- **Resume and durability.** The record is the memo. A recovered run recalls
  from it exactly as the uninterrupted run would have; a read whose attempt
  ended with no result is started again within its bound, as a replayable tool
  is.
- **Telemetry.** A recalled or waiting call runs no body, so it emits neither
  `tool_dispatched` nor `tool_settled`; the read whose body ran emits both
  once. No event is added: the record holds the provenance.
- **Bounds.** A recalled call spends no model turn, no token and adds no reply.
  `max_result_bytes` bounds the body's result when it is recorded; a recalled
  result is that recorded content.

## The stored form

The record stores `"recalled_from"` (an action id object) on an action only
when it is present, in every writer version, with no new record version, as
`"replays"` is stored. A record written by Fabric 0.7 has no key and decodes
with `None`. Decoding refuses a key that does not name another call of the same
tool in the run, as ADR 0020 has decoding validate links.

A 0.7 node reads a record that carries the key and ignores it, and decodes
every record this release writes exactly as before: no wait is stored, and the
key sits only on settled results. When it writes the record back the key is
dropped: a recalled action keeps its content and loses only its provenance.

The guarantee holds only while 0.8 alone runs a run. A 0.7 node knows no
reads: it runs every identical call of a turn and recalls nothing, so a run it
started or continued, during a rolling deployment or after a rollback, can
hold two different `Succeeded` contents for one read. This release does not
repair that history: a later read recalls the first success, and the earlier
pair stays (`after_identical_reads_ran_twice_a_later_call_recalls_the_first_test`).
One run reads one world for a run that only 0.8 nodes have touched; a
consumer that needs the guarantee starts such runs once every node runs 0.8.

## Rejected alternatives

- **Normalising the arguments in the runner before the reply enters the
  controller.** The stored call would then differ from what the model sent,
  and the rule would live in a second place that must agree with the
  controller's.
- **Storing the normalised key on each action.** A second stored copy of the
  arguments that every reader must trust and every writer must keep in step;
  computing it from the stored call with the deployed codec needs neither.
- **Storing the wait.** The first draft of this change stored a waiting read
  as `Queued` with `recalled_from` naming the read it waited for. A recovery's
  recheck could then make two queued calls name each other (for instance
  after a tool moved from `bind` to `read`), and the run waited for nothing
  forever. The wait is derived instead, from the batch order, which cannot
  form a cycle, and a record that held one is repaired by recomputation.
- **A new action state for a waiting call.** It would describe the wait
  exactly, but it is stored state derived from the batch, and a 0.7 node could
  not decode a record that holds one mid-batch.
- **Recalling failures too.** A failed read says the source could not be read
  then; remembering it would make a transient failure permanent for the run.
- **Marking reads with `with_replay`.** Replay says re-running an interrupted
  body is safe; it says nothing about whether two completed calls must agree,
  and idempotent writes use it too. Reads declared with `with_replay` alone
  keep running on every call.
- **A cache across runs or a family.** Different runs may legitimately read
  different worlds; the requirement is that one run's record is consistent.
- **A telemetry event for a recall.** The record already holds the
  provenance; an event would add a contract for every handler to follow.

## Verification

Paths are relative to the repository root; the gate (`scripts/test.sh`) runs
all of them.

- Public runtime (`test/fabric/read_test.gleam`): a repeated read is answered
  from the record though the source changed, with the body run once and turns,
  usage and replies unchanged; a recall spends no turn; a failed read runs
  again and its success is recalled; identical reads of one turn run once,
  with key order and spacing ignored and a read of other arguments run on its
  own; a shared failure; a tool bound with `bind` and `with_replay` runs on
  every call; a policy denial and an approval apply to a repeated read; a
  sub-agent and its parent do not recall each other's reads; a run recovered
  after a crash between a read's result and the next reply recalls from the
  record; a crashed read starts again; a recalled result within
  `max_result_bytes`; a recalled read emits no tool events.
- Pure controller (`test/fabric/read_controller_test.gleam`): only the first
  identical read is dispatched and the second takes its result; identical
  calls queued under `bind` and recovered as reads run once rather than wait
  for each other; a read beside an uncertain identical read runs itself and
  does not take the reconciliation; a read approved after a later identical
  read was dispatched runs first and the other's fence is refused, and after a
  recovery the approved one asks again and the other runs; a read waits for a
  running identical read whatever their order; a reconciled read is not
  recalled by a later identical call (`a_reconciled_read_is_not_recalled_test`).
- Canonical key (`test/fabric/read_controller_test.gleam`):
  `a_reads_key_sorts_object_keys_at_every_level_test` compares a 40-key object
  in two orders and checks the key is sorted.
- Record (`test/fabric/record_test.gleam`): the key round-trips in every
  writer version; a record without it, as 0.7 writes, decodes with `None` and
  the same results; a key naming no other call of the same tool, or on an
  action without a result taken from another call, is corrupt.
- Usage (`examples/usage/src/usage/reads.gleam`, asserted in
  `examples/usage/test/fabric_usage_test.gleam`).

## Compatibility

This is a breaking change to the public API: `run.ActionRecord` gains the
field `recalled_from`, so code that constructs an `ActionRecord` with every
field, by label or by position, or matches it positionally with every field,
no longer compiles until it adds the field. Code that reads by label, matches
with `..` or updates with `..` is unaffected. `tool.read` and
`tool.read_attempts` are new; `with_replay` keeps its signature and behaviour,
and its documentation now points reads to `tool.read`. Stored data needs no
migration.
