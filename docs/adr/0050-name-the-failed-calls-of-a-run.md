# Name the failed calls of a run

<a id="adr-0050"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

A run's record keeps the model calls whose usage adds up to its totals. [ADR 0028](0028-keep-each-model-reply-in-the-run-record.md#adr-0028) called them replies, which they were. [ADR 0049](0049-count-the-tokens-of-failed-calls.md#adr-0049) added the failed calls that reported tokens and set a `failed` flag on them. The list was still called replies, so its length read as a number of replies and was not one: Fabric's own usage example printed failed calls as replies. A failed entry without usage could also be built, and the record that held it could not be read back.

## Decision

- `run.Snapshot` and `view.Meter` have `model_calls`, a `run.ModelCalls`: `AllKept(calls)`, or `SomeLost(kept)` for a record that lost some.
- An entry is a `run.ModelCall`: `CallReplied`, whose usage is optional, or `CallFailed`, whose usage is required. Both have `turn` and `duration`, so code that adds up time reads either without a match. `run.call_usage` reads the usage of either.
- The stored record does not change. The list keeps the key `replies`, and a failed entry its key `failed`. A stored failed entry without usage is refused as corrupt.

This replaces what ADR 0049 rejected as "a type of its own for a failed entry". Its reason was that every reader would need a second case to add up tokens and durations. The shared fields and `call_usage` remove that case.

## Rejected alternatives

- **Two lists, one of replies and one of failed calls.** The order of the attempts would be lost, and the totals would be the sum of both, so a reader of one list would again miss tokens.
- **`calls` as the field's name.** A run also has tool calls, which are its `actions`.
- **New keys in the stored record.** An earlier release that shares the store would read every run as one that lost its calls.

## Compatibility

Code that reads or builds the entries stops compiling. The migration guide lists the new names. Stored runs need nothing.

## Verification

- `test/fabric/record_test.gleam`: the stored form of a failed call, a record without the mark, and a failed call without usage.
- `test/fabric/controller_test.gleam` and `test/fabric/model_error_test.gleam`: which variant a call becomes.
- `test/fabric/view_test.gleam`: the status line for each.
- `examples/usage/test/fabric_usage_test.gleam`: a run's replies and failed calls counted apart.
