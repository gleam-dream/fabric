# Count the tokens of failed calls

<a id="adr-0049"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
Superseded in part by [ADR 0050](0050-name-the-failed-calls-of-a-run.md#adr-0050):
the entries are model calls, and a failed one has a variant of its own.
Its limit on calls that Fabric stops at the model timeout is lifted for models
that keep the timeout, by [ADR 0051](0051-tell-the-model-its-time-limit.md#adr-0051).

A provider can report tokens and then fail the call. Anthropic reports the input it has read before it writes an answer, and the stream can break after that. LLM Wire returns those tokens with the failure. Fabric dropped them: they were not in the run's totals, and a retry did not look at the token budget. A run whose calls kept failing this way could spend several times its budget and report no tokens at all.

[ADR 0028](0028-keep-each-model-reply-in-the-run-record.md#adr-0028) kept no entry for a failed attempt because a failed call had no usage. That is no longer so.

## Decision

- `model.with_usage(error, usage)` puts the reported tokens on a model error. `fabric/llm` sets it from LLM Wire's failure, and for a stop reason that LLM Wire does not recognize. A custom model can set it too.
- The tokens count in the run's one `TokenUsage`. The call is an entry of the run's replies with `failed` set, so the entries still add up to the totals. The error in the run's outcome does not repeat them.
- Before a retry, the run ends as `BudgetExhausted(TokenLimit)` when the totals have reached its token budget.
- A failed call that reported no tokens has no entry, adds nothing, and is retried as before, also under a token budget.
- A failed call with a count that no provider can have reported ends the run as `InvalidReply`, as a reply with such a count does.

## Rejected alternatives

- **A second total for failed calls.** A run's cost would be the sum of two numbers, and a reader that takes one of them repeats the error this change corrects. An earlier release that rewrites the record would also drop the second total.
- **Ending a run with a token budget at a failed call without usage,** as a reply without usage does (`BudgetUnverifiable`). Most such calls never reached the provider or were refused by it. A run would end at the first dropped connection.
- **A type of its own for a failed entry.** It would state in the type that a failed call has usage. Every reader of the list would need a second case to add up tokens and durations, which are the same for both. Decoding checks the rule instead.

## Compatibility

- `run.ReplyRecord` gains `failed`. Code that builds one, or matches all its fields by position, must add it. The number of entries is no longer the number of replies; count those that are not `failed`.
- The stored entry has the key `failed` only when it is true, in any record version. An earlier release reads the entry as a reply, and its check of the totals still holds. If it writes the record, the mark is lost and the tokens stay.
- The measurements of the `model_turn` event now include a failed attempt's tokens, and a thought count reported as zero is present.

## Limits

The totals hold what providers reported. A call can fail before its last report, and a call that Fabric stops at its model timeout reports nothing, so a run can cost more than its totals say.

## Verification

- `test/fabric/controller_test.gleam`: counting, the budget, and the invalid count.
- `test/fabric/record_test.gleam`: the stored mark, and a record without it.
- `test/fabric/model_error_test.gleam`: a run against a loopback provider that reports its input and then fails.
- `test/fabric/telemetry_test.gleam` and `test/fabric/view_test.gleam`: the event and the status line.
