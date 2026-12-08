# Count cached tokens as input

<a id="adr-0035"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
Providers disagree on what an input-token count means. OpenAI and Google count
every input token and report the cached ones as a part of it; Anthropic counts
only uncached input and reports cache reads and writes beside it. llm_wire
passed the raw count through, so an Anthropic run with prompt caching reported
and budgeted far fewer input tokens than it processed. The status line and the
sizes on view handles (ADR 0033) need the view's exact size, which only the
first meaning gives.

## Decision

Input usage counts every input token the provider processed, cached ones
included, in llm_wire and Fabric alike. Cache read and cache write counts are
parts of it that a provider may report, as a thought count is a part of output
usage; an unreported part stays absent.

Rejected: input as uncached only, which changes OpenAI and Google budgets
instead and makes the view's size a sum; and raw per-provider counts, which
leave every consumer to do provider-specific arithmetic.

## Consequences

- A token limit now counts cached input. An Anthropic agent with caching and a
  token limit reaches the limit sooner after upgrading; the release notes say
  so.
- A token limit no longer tracks cost on Anthropic, where a cached token costs
  about a tenth of an uncached one. Cost belongs to the status line's
  application-supplied pricing.
- llm_wire's design changes with this one; its Anthropic adapter adds the cache
  counts to the input it reports.
