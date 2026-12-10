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
- A body that is itself a read cannot call reads: the call is refused. A read
  that called reads could call itself and wait on its own result.
- Nested calls run within the agent's concurrency limit. A body waiting for its
  reads lends its slot, and takes the next free slot back when they are done,
  so a limit of one cannot deadlock. A draining runner still runs the nested
  reads of bodies it is running, so they can finish.
- Fabric's tool timeout counts the body end to end: it keeps running while the
  body waits for its reads and for its slot back. A tool may bound its own
  work more tightly; the sandbox's Lua limit counts only the time the code
  runs (sandbox ADR 0003).
- Recovery: a nested read lost with its runner while it ran is withdrawn
  (`NotStarted`), as the lost caller's queued reads are, rather than failed or
  uncertain: a read has no effect, and a calling tool that may run again
  (`with_replay`) calls it again and runs it. Its repeats of reads that
  succeeded are answered from the record; a failed read is never recalled.
- Each nested action whose body runs emits `tool_dispatched` and
  `tool_settled` with its own id, as a model's call does; a read answered from
  the record, or waiting on an identical one, emits neither.
- `tool.callable_from(tool, Direct | Code | Both)` says who may call a read:
  the model, code, or both (the default). A tool only code may call is not
  declared to the model, and must be a read (`CodeOnlyToolNotRead`).
- `tool.describing_reads` lets a calling tool render its description from the
  reads code may call, with their input and output schemas.
- `tool.reserving_read_names(tool, names)` lets a calling tool reserve names
  its code uses for itself. `agent.build` refuses a code-callable read that
  takes one with `ReservedReadName(read, tool)`.

Rejected: letting code call any tool, which would let a write run without the
approval it needs; and running reads outside the run, which loses the record,
the policy and the memo.

## Consequences

- `ActionRecord` gains `caller`, and `tool.Call` gains `reads`: code that
  builds either with every field, by label or by position, no longer
  compiles; a match with `..` compiles unchanged.
- Each nested read whose body starts reserves family work at its fence, as a
  model's call does, and one answered from the record reserves none; a family
  budget that runs out stops the run, as it does for a model's call. No other
  limit counts a call's reads. Each is a stored action, so a body that calls
  many grows the record, and the work of storing it, with their number.
- A snapshot's actions include nested ones; code that reads actions as the
  model's calls skips those with a caller.
- The sandbox binds the reads into Lua (sandbox ADR 0003).
