# Mark where the cached prefix ends

<a id="adr-0043"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
Anthropic caches a request's prefix only up to a block marked with
`cache_control`, and Fabric sent no mark, so an Anthropic agent paid full input
price for its tools, system prompt and every earlier turn on every request.
llm_wire 0.5 lets a caller mark up to four positions
(`llm_wire.with_cache_breakpoints`, its ADR 0031), checks them on every
provider and leaves them out of OpenAI and Google requests, which cache by
their own rules. Choosing the positions is left to the caller. ADR 0042 already
reports cache reads and writes, so whether a mark paid off is visible.

The model-managed view (ADR 0033) makes the choice harder: an elision or a
condensation changes the view from the edited message on, so a single mark at
the end of each request is lost by any edit, and the benchmark's view arm read
1 to 2% of its input from the cache.

## Decision

- **The model request carries the marks.** `model.Request` gains a list of
  cache breakpoints, each a position and a time to live. A position counts
  the request's messages, which hold no system text; position 0 ends after
  the tools and the system prompt. `fabric/llm` maps the list onto llm_wire's
  count, which puts the system prompt first as a message of its own. A custom
  model may use the marks or ignore them.
- **The controller places at most three marks**, each derived from the
  record, so recovery places the same ones:
  - at 0, the tools and the system prompt, when the request has either;
  - at the frontier, the end of the view's condensed prefix: the end of the
    exchange that holds the view's newest condensation, imported or the
    run's own. An agent without a view, or a view with no condensation, has
    no frontier. Edits after the frontier leave this prefix cached;
  - at the end of the latest exchange, before the new status line, unless
    that exchange's reply was elided or condensed. Then the next request
    does not repeat this request's bytes up to that point, so a cache write
    there, billed at 1.25 times uncached input (twice for one hour), would
    never be read.
- **The marks are always valid for llm_wire.** A mark at a position already
  marked is left out, and since Fabric counts no system messages, equal
  positions are the only duplicates llm_wire refuses. Every mark after 0 ends
  on the last result of an exchange, never on an assistant message, so a
  prefix never ends on a thinking block or a replayed block llm_wire cannot
  mark. An exchange whose reply made no calls ends on its assistant message
  and gets no mark. An empty result is already sent as `(empty)` (ADR 0038),
  so a prefix never ends on an empty text block. With all marks sharing one
  time to live, they cannot put a one-hour mark after a five-minute one.
- **An agent setting chooses the cache: off, five minutes or one hour.** The
  default is five minutes. One hour suits an agent whose runs wait longer than
  five minutes between turns, such as one waiting on people. Every mark of the
  agent's requests takes that time to live; off sends none.
- **OpenAI and Google ignore the marks**, through llm_wire, so an agent's
  setting is the same whichever provider serves it.
- Fabric requires llm_wire 0.5.

Rejected:

- One mark at the end of each request, which any view edit loses entirely.
- A mark on every exchange, which Anthropic's limit of four does not allow
  and which pays a cache write for prefixes no later request reads.
- Leaving the marks to the application through `model.call` (ADR 0037),
  which would make every application rebuild the view's frontier, a fact
  only the controller holds.
- Caching off by default, which leaves every Anthropic agent paying full
  price for a prefix it repeats every turn.

## Consequences

- Breaking: `model.Request` has one more field, so code that builds it with
  every field or matches it without `..`, such as a scripted model, stops
  compiling. The release is Fabric 0.10.0.
- An Anthropic agent caches by default. A cache write costs more than
  uncached input (1.25 times for five minutes, twice for an hour), so a run
  whose prefix is never read again within the time to live pays more; the
  setting turns it off. A prefix below the model's minimum cacheable length
  is neither cached nor refused.
- Every request of an Anthropic agent changes, so the benchmark's recorded
  cassettes are recorded again.
- Graph LLM decisions and requests an application builds for `model.call`
  carry no marks unless the application adds them.
