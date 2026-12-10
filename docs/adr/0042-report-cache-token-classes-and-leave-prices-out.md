# Report cache token classes and leave prices out

<a id="adr-0042"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
ADR 0035 made input usage count every input token, cached ones included, and
left cache reads and writes as parts a provider may report. llm_wire 0.4
reports them. What a run's tokens cost depends on them, since a cached token
costs a fraction of an uncached one, and on prices that change by provider,
model, tier and date.

## Decision

- `model.Usage` gains `cache_read_tokens` and `cache_write_tokens`, each
  `Option(Int)`, `None` where the provider reports none. Each reply keeps
  them, and `run.TokenUsage` sums them, `None` while no reply has reported
  one. The record stores them from version 11; an older writer leaves them
  out, so a run it stored reads back without them, its other totals whole.
- The token budget counts every input token, as ADR 0035 decided.
- The default status line shows the share of the input read from the cache,
  where the provider reported it. The share is over all input, so when some
  replies report no cache count it is a lower bound, never an overstatement.
- Fabric holds no prices. The benchmark keeps a dated price table of its own
  and reports each run's cost and each arm's.
- Fabric requires llm_wire 0.4.

Rejected: prices in Fabric, which go stale with every provider change and
would make a release carry billing data; and a cost budget, which needs those
prices.

## Consequences

- `model.Usage` and `run.TokenUsage` gain fields: code that builds either
  with every field, by label or by position, no longer compiles; a match with
  `..` compiles unchanged.
- The `model_turn` telemetry event gains `cache_read_tokens` and
  `cache_write_tokens` beside the other token counts, each present only when
  reported.
- A graph's stored llm receipts keep neither count, as they keep no thought
  count, so a receipt read back has none.
- An application that wants a cost in its status line formats it from the
  meter's token classes and its own prices.
