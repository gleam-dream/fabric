# Let code call a run's reads

<a id="adr-0041"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
A model that needs many reads spends a turn, and the whole transcript, on each.
With the sandbox's `lua` tool it could call them in a loop and keep only what
it computed, but the reads it calls must still pass the policy, be recorded
and give one answer per question within the run (ADR 0029).

## Decision

- A tool body may call reads of its own run through `tool.Call.reads`:
  `tool.call_reads` for several at once, `tool.call_read` for one. Only reads
  (`tool.read`) can be called this way; a write cannot.
- Each call is an action of the batch nested under the calling action:
  `ActionRecord.caller` names it, and its id extends the caller's call id. Its
  result goes to the body, never to the model. The record stores `caller`
  from version 11; with an older writer a body's calls get `Unavailable` and
  nothing is recorded.
- The gate and the policy decide each call as they decide a model's. An
  approval cannot be asked for from code, so a call the policy would put to a
  person, or hand over, is refused, and the refusal goes to the body.
- An earlier identical read of the run answers the call from the record (the
  read memo), and identical calls share one body.
- Nested calls run within the agent's concurrency limit. A body waiting for its
  reads lends its slot, and takes the next free slot back when they are done,
  so a limit of one cannot deadlock.
- Recovery: a nested read whose body was lost fails rather than becoming
  uncertain, since a read has no effect. A lost calling body's queued reads are
  withdrawn; a calling tool that may run again (`with_replay`) calls them
  again, and its repeats are answered from the record.
- `tool.callable_from(tool, Direct | Lua | Both)` says who may call a read:
  the model, code, or both (the default). A tool only code may call is not
  declared to the model, and must be a read (`CodeOnlyToolNotRead`).
- `tool.describing_reads` lets a calling tool render its description from the
  reads code may call, with their input and output schemas.

Rejected: letting code call any tool, which would let a write run without the
approval it needs; and running reads outside the run, which loses the record,
the policy and the memo.

## Consequences

- `ActionRecord` gains `caller`, and `tool.Call` gains `reads`.
- A snapshot's actions include nested ones; code that reads actions as the
  model's calls skips those with a caller.
- The sandbox binds the reads into Lua (sandbox ADR 0003).
