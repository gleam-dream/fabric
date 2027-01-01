# Tell the model its time limit

<a id="adr-0051"></a>

Proposed with the change that adds it; the pull request's merge accepts it.

`agent.with_model_timeout` bounds a model call. Fabric applied it by stopping the process that ran the call, and the model did not know the limit. A stopped process reports nothing, so the usage that the provider had reported was lost. [ADR 0049](0049-count-the-tokens-of-failed-calls.md#adr-0049) named this as a limit. With a provider that reported its input and then stayed silent, a run made every attempt it had and its totals said zero, also under a token budget.

LLM Wire ends its own call at its own bound and returns the usage with the failure. It needs to know the bound.

## Decision

- `model.Request` has a `timeout`: how long the model has for this call, or `None` for an agent whose model timeout is `run.Infinity`.
- `fabric/llm` bounds LLM Wire's whole call by the smaller of that and the bound of the application's configuration. The error keeps the usage the provider reported.
- Fabric still stops a model that has not returned, a short grace after the timeout, so a model that ignores its limit cannot hold a run. The tokens of a call that is stopped this way are not known.

## Rejected alternatives

- **Require the application to set LLM Wire's bound below the agent's.** Two settings would have to agree, and nothing would say when they do not.
- **An absolute deadline in the request.** A model that calls others in turn could pass it on unchanged. A request would then differ on every attempt and could not be compared or recorded as data, and it would depend on one node's clock.
- **A process that keeps the last reported usage outside the call.** Every model would need a second way to report, for what an ordinary return already does.

## Compatibility

Code that builds a `model.Request` with all its fields must add `timeout`. A model that wraps another passes the request on and needs no change. A model that ignores the timeout is stopped a second later than before.

## Limits

A provider that reports usage only at the end of an answer has reported none when its call is cut, so a run can still cost more than its totals say.

## Verification

- `test/fabric/model_error_test.gleam`: a loopback provider that reports its input and stays silent, until the run ends on its token budget; and the smaller of the two bounds.
- `test/fabric/bounds_test.gleam`: the timeout in the request, a model that ends its own call, and a model that ignores its limit.
- `examples/usage/test/fabric_usage_test.gleam`: a wrapper that gives its model less time, with and without a limit from the agent.
