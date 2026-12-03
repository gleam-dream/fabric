# A retained run keeps each model reply

## Problem

An application that keeps an agent run as training or evaluation data reads
every tool call (`Snapshot.actions`) and the run's turns, ending and total
usage from the retained run, for every ending. It could not read what each
model attempt cost: one reply's usage reached only the `model_turn` telemetry
event, which is not retained, and no part of Fabric recorded how long a model
call took.

## Outcome

- `run.ReplyRecord(turn, usage, duration)` and `Snapshot.replies`: each
  recorded model reply, oldest first, with the attempt it answered, the usage
  its provider reported (`None` when not reported) and the duration of its
  model call.
- A run that completes, fails, is cancelled or hands a call over keeps its
  replies alike. An attempt whose call failed, was cancelled or was lost with
  its runner has none.
- The run record stores them as an optional `"replies"` key in any writer
  version; records stored earlier read as having none.

The design and its rationale are in `docs/design/design.typ` (subsection
"Attempt and token bounds" and the agent execution entity) and
`docs/adr/0028-keep-each-model-reply-in-the-run-record.md`.

## Issues

- `issues/01-keep-each-model-reply.md`: the runtime change, tests, usage
  example and design layer.
