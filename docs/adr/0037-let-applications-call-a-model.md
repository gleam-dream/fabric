# Let applications call a model

<a id="adr-0037"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
A `Model` wraps one function from a request to a reply, and only Fabric's
runner could call it. An application could not build a model around another:
rewrite the request it sends, log it, add a status line, or route between
providers. The model-managed view's prototype had to import Fabric's internal
port to decorate `fabric/llm.model`.

## Decision

`model.call(model, request)` runs a model's function and returns its reply.
An application builds a new model around another with `model.new` and
`model.call`. `Model` stays opaque.

Rejected: making `Model` the plain function type, which is simpler but leaves no
place to attach what describes a model later (its window, name or price) without
breaking every caller; and request hooks on the agent, which cover only the
changes the hooks foresee.

## Consequences

- A wrapper's own work runs inside the attempt's bounds: the model timeout
  covers it, and a crash in it is the attempt's crash.
- The runner still owns timeouts, containment and attempt accounting; calling a
  model directly outside a run gives none of them.
