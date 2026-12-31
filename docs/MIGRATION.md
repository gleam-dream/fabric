# Migrating Fabric

This guide has one part for each breaking release, newest first. An application that skips a release works through the older part first, then the newer one.

- [From 0.13 to 0.14](#migrating-from-013-to-014)
- [From 0.12 to 0.13](#migrating-from-012-to-013)
- [From 0.11 to 0.12](#migrating-from-011-to-012)
- [From 0.9 to 0.10](#migrating-from-09-to-010)
- [From 0.8 to 0.9](#migrating-from-08-to-09)
- [From 0.7 to 0.8](#migrating-from-07-to-08)
- [From 0.6 to 0.7](#migrating-from-06-to-07)
- [From 0.5 to 0.6](#migrating-from-05-to-06)

## Migrating from 0.13 to 0.14

Fabric 0.14 is not released yet. This section describes what `main` changes. Fabric 0.14 requires `http_gun >= 0.6.0 and < 0.7.0` and `llm_wire >= 0.9.0 and < 0.10.0`. Stored runs need no migration.

### The tokens of failed model calls count

**What changed.** When a provider reports tokens and the call then fails, Fabric adds them to `Snapshot.usage`. The run's token budget is checked before the call is tried again. These tokens were dropped before, so a run could spend more than its budget without a sign of it.

The list that adds up to those totals now holds failed calls too, so it is a list of model calls and no longer of replies:

| 0.13                                     | 0.14                                             |
| ---------------------------------------- | ------------------------------------------------ |
| `Snapshot.replies`, `view.Meter.replies` | `Snapshot.model_calls`, `view.Meter.model_calls` |
| `run.Replies`                            | `run.ModelCalls`                                 |
| `run.EveryReply(replies)`                | `run.AllKept(calls)`                             |
| `run.RepliesMissing(kept)`               | `run.SomeLost(kept)`                             |
| `run.ReplyRecord(turn, usage, duration)` | `run.CallReplied(turn, usage, duration)`         |
| none                                     | `run.CallFailed(turn, usage, duration)`          |
| `reply.usage`                            | `run.call_usage(call)`, or match the variant     |

`turn` and `duration` are read as before. The stored record keeps its keys.

**Who is affected.** Applications with `agent.with_token_budget`: a run can now end as `BudgetExhausted(TokenLimit)` where it went on trying. Code that reads or builds a run's replies: it stops compiling until it uses the new names.

**What to do.** Rename. To add up tokens or time, treat both variants alike. To count replies, count `CallReplied`:

```gleam
// Before
list.length(replies)

// After
list.count(calls, fn(call) {
  case call {
    run.CallReplied(..) -> True
    run.CallFailed(..) -> False
  }
})
```

A model of your own can report the tokens of a failed call with `model.with_usage(error, usage)`.

During a rolling deployment, a node on 0.13 reads a failed call as a reply. If it writes the run, the mark is lost and the tokens stay counted.

### A model learns its time limit

**What changed.** `model.Request` has a new field `timeout`: the agent's `with_model_timeout`, or `None` for `run.Infinity`. `fabric/llm` ends its call by then and keeps any usage the provider had reported. Before, Fabric stopped the call from outside and that usage was lost. A provider that reports usage only at the end of an answer has reported none by then. A model that has not returned a second after its timeout is still stopped.

**Who is affected.** Code that builds a `model.Request` with all its fields, such as a test of a model. An agent whose model timeout is shorter than LLM Wire's bound: a call that runs out of time now reports LLM Wire's `whole_call` timer in its error, and its tokens count against the run's budget.

**What to do.** Add `timeout: None` where you build a request. A wrapper that passes the request on needs no change. A model of your own that can end its call in time returns `model.error(model.TimedOut, detail)`, with `model.with_usage` when it knows the tokens.

### Fabric moves to HTTP Gun 0.6 and LLM Wire 0.9

**What changed.** A body limit on the HTTP client that you give to Fabric (`http_gun.with_body_limit`) now ends a model's reply that passes it. It was ignored without an error. The model call then fails with the kind `model.InvalidReply`, which is not retried.

An error reply whose body breaks off now keeps its status. Fabric reported it by what cut it, for example `TimedOut` or `Unreachable`, and tried again:

| Reply whose body breaks off       | 0.13, after a deadline or a dropped connection | 0.14                                                          |
| --------------------------------- | ---------------------------------------------- | ------------------------------------------------------------- |
| 429                               | tried again                                    | `RateLimited`, tried again after the provider's `Retry-After` |
| 429 that names a used-up quota    | tried again                                    | `Rejected`, not tried again                                   |
| 408, 503 and others that may pass | tried again                                    | tried again, after the provider's `Retry-After`               |
| 400, 401 and others that will not | tried again                                    | `Rejected`, not tried again                                   |

A deadline that you set on that client with `http_gun.with_deadline` now ends the run once it has passed, with the kind `model.Other`. It was `TimedOut`, so Fabric repeated calls that could not be sent until the run was out of turns, and the run ended as `BudgetExhausted(TurnLimit)`. An error status that arrived before the deadline cut its body keeps its kind, for example `RateLimited`; if turns are left, the next call then ends the run.

**Who is affected.** Applications that set a body limit or a deadline on the client they give to Fabric, applications that name `http_gun` or `llm_wire` in their own `gleam.toml`, and code that uses LLM Wire directly, such as a custom adapter or a custom classification wire.

**What to do.** Set a body limit only on the client you use for downloads:

```gleam
// Before: the limit was ignored for the model
let client = client |> http_gun.with_body_limit(1_048_576, http_gun.Fail)
let desk_model = llm.model(client, config, "gpt-5")

// After
let downloads = client |> http_gun.with_body_limit(1_048_576)
let desk_model = llm.model(client, config, "gpt-5")
```

Code that uses the two packages directly follows [LLM Wire's migration guide](https://github.com/gleam-dream/llm_wire/blob/main/docs/MIGRATION.md) and [HTTP Gun's changelog](https://github.com/gleam-dream/http_gun/blob/main/CHANGELOG.md).

## Migrating from 0.12 to 0.13

Fabric 0.13.0 is a breaking release. Change the dependency to `fabric >= 0.13.0 and < 0.14.0` in `gleam.toml`. `fabric_postgres-v0.12.0` is the PostgreSQL adapter for 0.13 and `fabric_sandbox-v0.5.0` the sandbox for it; neither changes its API. Fabric 0.13 requires `json_blueprint >= 5.0.0 and < 6.0.0` and `llm_wire >= 0.8.0 and < 0.9.0`.

### Fabric moves to JSON Blueprint 5

**What changed.** Fabric uses `json_blueprint` 5, where a record codec opens with `use <- codec.record` and ends in `codec.build`, and `codec.success` and `codec.check` are gone. Fabric's own API, its stored records and histories, and the schemas it sends to a model are unchanged. One error differs: a stored history with both a message its format cannot hold and an unknown field beside `messages` is refused for the unknown field, where 0.12 named the message.

**Who is affected.** Every application that writes a codec for a tool's input or output, an agent's answer or a graph's values.

**What to do.** Change each codec as JSON Blueprint's [migration guide](https://github.com/gleam-dream/json_blueprint/blob/main/docs/MIGRATION.md#from-4x-to-50) shows. The JSON does not change, so stored runs need no migration:

```gleam
// Before
use city <- codec.field("city", codec.string(), get: fn(q: Query) { q.city })
codec.success(Query(city:))

// After
use <- codec.record
use city <- codec.field("city", codec.string(), get: fn(q: Query) { q.city })
codec.build(fn(row) { Query(city: city(row)) })
```

`codec.try_map` and `codec.custom` lose their `placeholder` argument. `codec.try_map` now runs its own `decode` on a write too, and refuses a value that it would not read back, so a tool output or an answer that breaks its own rule fails where it is written. Use `codec.custom` for a costly check that the value's type already proves.

Check an enum's labels that come from data with `codec.try_string_enum` where they arrive, because `codec.string_enum` stops the program at a repeated label.

## Migrating from 0.11 to 0.12

Fabric 0.12.0 is a breaking release. Change the dependency to `fabric >= 0.12.0 and < 0.13.0` in `gleam.toml`, then work through the sections below. `fabric_postgres-v0.11.0` is the PostgreSQL adapter for 0.12 and `fabric_sandbox-v0.4.0` the sandbox for it, as [the last section](#the-integrations-move-with-fabric-012) describes.

| Change                                                                                                          | Who must act                                                                                                                    |
| --------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------- |
| [A tool result carries media](#a-tool-result-carries-media)                                                     | Code that constructs or matches `model.ToolResultMessage` or `run.Succeeded`, and code that matches `fabric.Error` exhaustively |
| [Records move to version 13 and histories to version 4](#records-move-to-version-13-and-histories-to-version-4) | Applications that deploy node by node or keep `history.codec` output that older nodes read                                      |
| [Fabric moves to llm_wire 0.7](#fabric-moves-to-llm_wire-07)                                                    | Applications that name llm_wire in their own `gleam.toml`, and code that matches llm_wire's `message.Message` exhaustively      |
| [The integrations move with Fabric 0.12](#the-integrations-move-with-fabric-012)                                | Applications that use `fabric_postgres` or `fabric_sandbox`                                                                     |

New and not breaking: `tool.bind_with_media`, whose handler returns its typed output with a list of `fabric/media` values, such as `media.png(bytes)` or `media.pdf(name, bytes)`, which the model receives inside the tool's result ([ADR 0048](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0048-let-a-tool-return-media.md)).

### A tool result carries media

**What changed.** `model.ToolResultMessage` gains a third field, `media: List(Media)`, and `run.Succeeded` a second one. A tool bound with `tool.bind`, `tool.read` or `tool.bind_settling` never has media. `fabric.Error` gains `MediaUnsupported`.

**Who is affected.** Code that constructs either variant, code that matches it with every field, and code that matches `fabric.Error` without a catch-all.

**What to do.** Add `[]` where a value is constructed, and `_` or `..` where it is matched:

```gleam
model.ToolResultMessage(call_id, content, [])
run.Succeeded(content, [])
```

A model you write yourself (`model.new`) that sends results to a provider must send a result's media or fail the turn, for example with `model.InvalidRequest`. It must not match them away with `_`; only a test double may ignore them. `fabric/llm` already sends them.

### Records move to version 13 and histories to version 4

**What changed.** Fabric writes run records as version 13 by default, and reads versions 1 through 13. Version 13 records a tool result's media. With an earlier writer, a start of an agent that has a tool bound with `tool.bind_with_media` is refused with `fabric.MediaUnsupported`, and so is a start whose input holds media, before anything is stored. Once a media tool has run, keep writing 13: a run with media recovered under an older writer fails its next commit. `history.codec` writes `fabric.history.v4` for a history whose tool results hold media, and the lowest format that holds any other history; it refuses an older envelope that holds media.

**Who is affected.** Applications that deploy node by node or may roll back: a 0.11 node cannot read a version 13 record, or a version 4 history.

**What to do.** Keep writing version 12 until every node that reads the store runs 0.12, then move to 13 before deploying a tool that returns media:

```gleam
let assert Ok(store) = store.with_record_version(store, 12)
```

The record version does not govern `history.codec`: store a version 4 history only where every node that reads it runs 0.12. Stored records and histories need no migration.

### Fabric moves to llm_wire 0.7

**What changed.** Fabric requires `llm_wire >= 0.7.0 and < 0.8.0`. llm_wire 0.7.0 lets a tool result carry content parts: `message.Message` gains `ToolResultParts(call_id, parts)`, which Fabric sends for a tool result with media. A result of text alone is still `ToolResult`, sent as before. See llm_wire's [ADR 0033](https://github.com/gleam-dream/llm_wire/blob/main/docs/adr/0033-carry-content-parts-in-a-tool-result.md).

**Who is affected.** Applications that name llm_wire in their own `gleam.toml`, and code that matches `message.Message` without a catch-all, such as a custom llm_wire adapter.

**What to do.** Raise the requirement and update, then handle `ToolResultParts` where you match `message.Message`:

```toml
# Before
llm_wire = ">= 0.6.0 and < 0.7.0"

# After
llm_wire = ">= 0.7.0 and < 0.8.0"
```

### The integrations move with Fabric 0.12

**What changed.** `fabric_postgres-v0.11.0` and `fabric_sandbox-v0.4.0` require `fabric >= 0.12.0 and < 0.13.0`, so they work only with Fabric 0.12; `fabric_postgres-v0.10.0` and `fabric_sandbox-v0.3.0` stay the releases for Fabric 0.11. Neither changes an API, and the adapter changes no table: it stores each record as Fabric encoded it, media included.

**Who is affected.** Applications that use `fabric_postgres` or `fabric_sandbox`.

**What to do.** Move Fabric and the integrations together:

```toml
fabric = ">= 0.12.0 and < 0.13.0"
fabric_postgres = { git = "https://github.com/gleam-dream/fabric.git", ref = "fabric_postgres-v0.11.0", path = "integrations/fabric_postgres" }
fabric_sandbox = { git = "https://github.com/gleam-dream/fabric.git", ref = "fabric_sandbox-v0.4.0", path = "integrations/fabric_sandbox" }
```

Name only the integrations the application uses, here and in the update command: `gleam deps update fabric fabric_postgres` for an application on PostgreSQL alone. Stored rows need no migration. Keep writing version 12 records until every node runs 0.12, as [the section above](#records-move-to-version-13-and-histories-to-version-4) describes.

## Migrating from 0.9 to 0.10

Fabric 0.10.0 is a breaking release. Change the dependency to `fabric >= 0.10.0 and < 0.11.0` in `gleam.toml`, then work through the sections below. `fabric_postgres-v0.9.0` is the PostgreSQL adapter for 0.10 and `fabric_sandbox-v0.2.0` the sandbox for it, as [the last section](#the-integrations-move-with-fabric-010) describes.

| Change                                                                                                          | Who must act                                                                                               |
| --------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| [Prompt caching is on by default](#prompt-caching-is-on-by-default)                                             | Agents on Anthropic, above all those whose model edits a view often                                        |
| [`model.Request` has a `cache_breakpoints` field](#modelrequest-has-a-cache_breakpoints-field)                  | Code that constructs a `model.Request` with every field, such as a test that calls a model                 |
| [`model.Message` has a `StatusLine` variant](#modelmessage-has-a-statusline-variant)                            | Code that matches `model.Message` exhaustively, and code that reads the transcript of an agent with a view |
| [The view's size counts replay data](#the-views-size-counts-replay-data)                                        | Agents with a view whose window was tuned on 0.9, above all on Gemini                                      |
| [Fabric moves to llm_wire 0.5](#fabric-moves-to-llm_wire-05)                                                    | Applications that depend on llm_wire themselves, and custom llm_wire adapters                              |
| [Records move to version 12 and histories to version 3](#records-move-to-version-12-and-histories-to-version-3) | Applications that deploy node by node or keep `history.codec` output that older nodes read                 |
| [The integrations move with Fabric 0.10](#the-integrations-move-with-fabric-010)                                | Applications that use `fabric_postgres` or `fabric_sandbox`                                                |

New in 0.10.0 and not breaking: `agent.with_prompt_cache`, with `model.CacheBreakpoint` and `model.CacheTtl` ([ADR 0043](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0043-mark-where-the-cached-prefix-ends.md)). Fabric 0.10.0 depends on llm_wire 0.5.1, as [its section](#fabric-moves-to-llm_wire-05) describes, and on the same ranges of http_gun, json_blueprint and sinal as Fabric 0.9.0.

### Prompt caching is on by default

**What changed.** Every request an agent sends marks where its stable prefixes end (`model.Request` `cache_breakpoints`): after the tools and the system prompt; for an agent with a view, at the end of the exchange that holds the view's newest condensation; and at the end of the latest exchange, unless the view elided or condensed it. `fabric/llm` passes the marks to llm_wire, which sends them to Anthropic as `cache_control` and leaves them out on OpenAI and Google, whose requests are unchanged. A prefix stays cached for five minutes. In 0.9 no request carried a mark, so Anthropic cached nothing of an agent's requests.

On Anthropic a cache write costs 1.25 times uncached input for five minutes, and a read a tenth of it, so a mark pays off only when the next request repeats the prefix within that time. An edit to a view changes the request from the edited message onward, so the next request writes the cache again instead of reading it. In the [benchmark](https://github.com/gleam-dream/fabric/blob/main/docs/BENCHMARKS.md#anthropic-with-prompt-caching), the view arm's input cost on Anthropic came to 1.03 times its uncached price, against 0.50 and 0.56 in the code arms.

**Who is affected.** Agents on Anthropic: their input is now billed as cache reads and writes, and `run.TokenUsage` reports them. The token count of the input is unchanged, so budgets are unaffected. Agents on OpenAI and Google are unaffected.

**What to do.** Nothing for most agents. Pass `None` for an agent whose model edits its view often, and `Some(model.OneHour)` for one whose turns are further apart than five minutes, such as one that waits on people:

```gleam
// Before: 0.9 sent no cache marks
agent.new("auditor", model, tools, policy)
|> agent.with_view(48_000)

// After: send none for a view-heavy agent on Anthropic
agent.new("auditor", model, tools, policy)
|> agent.with_view(48_000)
|> agent.with_prompt_cache(None)
```

### `model.Request` has a `cache_breakpoints` field

**What changed.** `model.Request` gains `cache_breakpoints: List(model.CacheBreakpoint)`. Each `model.CacheBreakpoint(after:, ttl:)` says the request is stable up to `after` of its `messages`, after the tools and the system prompt, for `ttl` (`model.FiveMinutes` or `model.OneHour`). The marks ascend and never repeat a position. A model may use them or ignore them.

**Who is affected.** Code that constructs a `model.Request` with every field, by label or by position, such as a test that calls `model.call`, and code that matches it by position: it no longer compiles. A model wrapper that updates a request with `..` compiles unchanged and passes the marks on.

**What to do.** Add the field; an empty list asks for no caching:

```gleam
// Before
model.Request(run:, turn:, correlation:, system:, messages:, tools: [], answer: None)

// After
model.Request(
  run:,
  turn:,
  correlation:,
  system:,
  messages:,
  tools: [],
  answer: None,
  cache_breakpoints: [],
)
```

A custom `model.Model` for a provider that caches by mark can send the marks; any other can ignore the field.

### `model.Message` has a `StatusLine` variant

**What changed.** The status line that ends each request of an agent with a view is now a message of its own, `model.StatusLine(text)`, sent as a user message. The reply that answers the request records the line as sent, right before its assistant message, and later requests repeat it with its exchange, so the prefix before it stays the same and stays cached. Condensing the exchange drops the line; eliding its results keeps it. A run's transcript (`run.Snapshot` `transcript`) holds the lines. `fabric.generated_messages`, the final view and `fabric.handover_history` leave them out, and `input.new` and `input.continuation` drop any line in the history they are given: another run's standing would mislead the model ([ADR 0044](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0044-record-the-status-line-as-sent.md)).

**Who is affected.** Code that matches `model.Message` exhaustively, such as a custom `model.Model` that converts messages for a provider, or a tool that renders a transcript: it no longer compiles. Code that reads the transcript of an agent with a view, and expects only the model's messages and the tool results there.

**What to do.** Add an arm, or a catch-all. A converter sends the line as `fabric/llm` does, as a user message:

```gleam
// Before
case message {
  model.UserMessage(text) -> user(text)
  // the other variants
}

// After
case message {
  model.UserMessage(text) | model.StatusLine(text) -> user(text)
  // the other variants
}
```

Skip `model.StatusLine` where a transcript should show only the conversation.

### The view's size counts replay data

**What changed.** The size estimate of an agent's view counts the provider replay data each assistant turn carries, such as Gemini's thought signatures and Anthropic's thinking signatures, at about 0.4 tokens a byte; text is still a quarter of a token a byte. The provider bills that data as input on every request, and 0.9 left it out ([ADR 0045](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0045-count-replay-data-in-the-views-size.md)). The view's size also counts the status lines of earlier replies, which the view now keeps.

**Who is affected.** Agents with a view whose replies carry replay data, above all on Gemini: the view reads larger than in 0.9, so Fabric elides the oldest results sooner, handles of new exchanges show larger sizes, and the status line reports a fuller window. A run recovered across the upgrade can show different sizes on exchanges sized before, which breaks its cached prefix once. A view without replay data is sized as before, its status lines aside.

**What to do.** Nothing, unless a window was tuned to hold a task on 0.9. Raise such a window by the replay data the task's replies carry; the benchmark's view arm moved to about 48k tokens:

```gleam
// Before
|> agent.with_view(40_000)

// After
|> agent.with_view(48_000)
```

### Fabric moves to llm_wire 0.5

**What changed.** Fabric 0.10 requires `llm_wire >= 0.5.1 and < 0.6.0`. llm_wire 0.5.0 adds prompt-cache breakpoints, and `provider.Request` gains `cache_breakpoints`. llm_wire 0.5.1 leaves out an Anthropic thinking block whose earlier content changed, as after a view edit: Anthropic refuses such a block with 400 "Invalid `signature` in `thinking` block". Fabric requires 0.5.1 for that fix. See llm_wire's [changelog](https://github.com/gleam-dream/llm_wire/blob/main/CHANGELOG.md) and [migration guide](https://github.com/gleam-dream/llm_wire/blob/main/docs/MIGRATION.md).

**Who is affected.** Applications that name llm_wire in their own `gleam.toml`, and custom llm_wire adapters that build a `provider.Request` with every field.

**What to do.** Raise the requirement and update:

```toml
# Before
llm_wire = ">= 0.4.0 and < 0.5.0"

# After
llm_wire = ">= 0.5.1 and < 0.6.0"
```

Then run `gleam deps update llm_wire`. Add `cache_breakpoints: []` to each `provider.Request` an adapter builds with every field.

### Records move to version 12 and histories to version 3

**What changed.** Fabric 0.10 writes run records as version 12 by default, and reads versions 1 through 12. Version 12 records the status line each request of an agent with a view ended with; with an earlier writer the line is sent unrecorded, as in 0.9, so the next request does not repeat it and its cached prefix ends before it. `history.codec` writes `fabric.history.v3` for a history that holds a status line, and the lowest format that holds any other history, `fabric.history.v1` or `fabric.history.v2`; it reads all three, and refuses a `v1` or `v2` envelope that holds a status line.

**Who is affected.** Applications that deploy node by node or may roll back: a 0.9 node cannot read a version 12 record, or a version 3 history.

**What to do.** Keep writing version 11 until every node that reads the store runs 0.10, then move to 12:

```gleam
// While any 0.9 node still reads the store
let assert Ok(store) = store.with_record_version(store, 11)
```

Store a version 3 history only where 0.10 nodes read it. Stored records and histories need no migration.

### The integrations move with Fabric 0.10

**What changed.** `fabric_postgres-v0.9.0` and `fabric_sandbox-v0.2.0` require `fabric >= 0.10.0 and < 0.11.0`, so they work only with Fabric 0.10; `fabric_postgres-v0.8.0` and `fabric_sandbox-v0.1.1` stay the releases for Fabric 0.9. Neither changes an API, and the adapter changes no table.

**Who is affected.** Applications that use `fabric_postgres` or `fabric_sandbox`.

**What to do.** Move Fabric and the integrations together:

```toml
fabric = ">= 0.10.0 and < 0.11.0"
fabric_postgres = { git = "https://github.com/gleam-dream/fabric.git", ref = "fabric_postgres-v0.9.0", path = "integrations/fabric_postgres" }
fabric_sandbox = { git = "https://github.com/gleam-dream/fabric.git", ref = "fabric_sandbox-v0.2.0", path = "integrations/fabric_sandbox" }
```

Name only the integrations the application uses, here and in the update command: `gleam deps update fabric fabric_postgres` for an application on PostgreSQL alone. Stored rows need no migration. Keep writing version 11 records until every node runs 0.10, as [the section above](#records-move-to-version-12-and-histories-to-version-3) describes.

## Migrating from 0.8 to 0.9

Fabric 0.9.0 is a breaking release. Change the dependency to `fabric >= 0.9.0 and < 0.10.0` in `gleam.toml`, then work through the sections below. `fabric_postgres-v0.8.0` is the PostgreSQL adapter for 0.9, and `fabric_sandbox-v0.1.0` is the first release of the sandbox, as [the last section](#the-postgresql-adapter-moves-with-fabric-09) describes.

| Change                                                                                                            | Who must act                                                                                                                               |
| ----------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| [`open` and `recover` refuse a sub-agent's own id](#open-and-recover-refuse-a-sub-agents-own-id)                  | Applications that open or recover a sub-agent run by its id, and code that matches `fabric.Error`                                          |
| [`graph.RunnerBusy` is removed](#graphrunnerbusy-is-removed)                                                      | Code that matches `graph.Error` exhaustively or names `RunnerBusy`                                                                         |
| [`model.Message` has two new variants](#modelmessage-has-two-new-variants)                                        | Code that matches `model.Message` exhaustively                                                                                             |
| [`agent.ConfigError` and `agent.Limit` have new variants](#agentconfigerror-and-agentlimit-have-new-variants)     | Code that matches either exhaustively                                                                                                      |
| [A string tool output reaches the model as text](#a-string-tool-output-reaches-the-model-as-text)                 | Applications that read transcripts, histories or prompts that hold tool results, and tests that do                                         |
| [Graph callback failures read "timed out" and "crashed: …"](#graph-callback-failures-read-timed-out-and-crashed-) | Applications that read the text of a graph callback failure                                                                                |
| [`tool.Call` has `ancestors` and `source` fields](#toolcall-has-ancestors-and-source-fields)                      | Code that constructs a `tool.Call` with every field, such as tests of a tool's handler                                                     |
| [`run.ActionRecord` has a `caller` field](#runactionrecord-has-a-caller-field)                                    | Code that constructs a `run.ActionRecord` with every field, and code that reads a run's actions as the model's calls                       |
| [`model.Usage` and `run.TokenUsage` count cached input](#modelusage-and-runtokenusage-count-cached-input)         | Code that constructs either with every field, budgets of Anthropic agents with prompt caching, and code that reads the default status line |
| [Fabric moves to llm_wire 0.4](#fabric-moves-to-llm_wire-04)                                                      | Applications that depend on llm_wire themselves, graphs with a classification decision on a custom wire, and agents on Gemini              |
| [Records move to version 11 and histories to version 2](#records-move-to-version-11-and-histories-to-version-2)   | Applications that deploy node by node or keep `history.codec` output that older nodes read                                                 |
| [The PostgreSQL adapter moves with Fabric 0.9](#the-postgresql-adapter-moves-with-fabric-09)                      | Applications that use `fabric_postgres`                                                                                                    |

New in 0.9.0 and not breaking: `model.call`, which runs a model's function in the caller's process, so one model can wrap another to change its requests, observe its replies or route between models ([ADR 0037](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0037-let-applications-call-a-model.md)); and the model-managed view: `agent.with_view(window)` gives the model a view of its transcript that it edits with four view tools (`fabric/view`), `agent.with_status_line` formats the status line that ends each request, and `agent.with_recall_scope` decides which earlier runs a recall may read ([ADR 0033](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0033-let-the-model-manage-its-view.md), [ADR 0034](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0034-continue-a-conversation-from-its-view.md)). An agent without a view runs as in 0.8. Fabric 0.9.0 depends on llm_wire 0.4, as [its section](#fabric-moves-to-llm_wire-04) describes, and on the same ranges of http_gun, json_blueprint and sinal as Fabric 0.8.1.

### `open` and `recover` refuse a sub-agent's own id

**What changed.** `fabric.open` and `fabric.recover` given the id of a sub-agent run (one started by `agent.with_sub_agent`) return the new error `fabric.SubAgentRun(root)`, naming the family's root run, and change nothing. Its `error_kind` is `Refused`.

**Why.** A handle opened by the sub-agent's own id has no parent, so a runner started through it never told the delegating parent that the sub-agent ended, and the parent stayed parked. The decision is [ADR 0032](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0032-a-sub-agent-recovers-through-its-family.md).

**Who is affected.** Applications that open or recover a sub-agent by its id, and code that matches `fabric.Error` exhaustively: it no longer compiles.

**What to do.** Open or recover the root instead, then reach the sub-agent through the root's handle with `fabric.child`; a store's sweeper for the root recovers the family too. A root that is a graph run is recovered with `graph.recover`. Add a `SubAgentRun(root)` arm, or a catch-all, to exhaustive matches.

### `graph.RunnerBusy` is removed

**What changed.** `graph.Error` no longer has `RunnerBusy`. No graph command returned it: `cancel`, the only command a live graph runner takes, commits the cancellation to the record when the runner does not take it within `with_command_timeout`, and the other commands work on the stored record.

**Who is affected.** Code that matches `graph.Error` exhaustively with a `RunnerBusy` arm, or names it: it no longer compiles.

**What to do.** Delete the arm. `Contended` is still the graph error to retry.

### `model.Message` has two new variants

**What changed.** `model.Message` has two new variants, both carried over from an earlier run's view (`fabric.generated_messages` of an agent with a view):

- `model.ElidedResultMessage(call_id, retained)`: a result that view elided, as a stub.
- `model.CondensedMessage(call_id, summary, results)`: the result of the condense call that removed a range of exchanges, with its summary and the results the range held.

`model.Retained` names the run whose record keeps such a result, and where in it. `fabric/llm` sends a stub to a model without a view as the result `[result elided]` and a condensation as `[condensed] summary`.

**Who is affected.** Code that matches `model.Message` exhaustively, such as a custom `model.Model` that converts messages for a provider, or a tool that renders a transcript: it no longer compiles.

**What to do.** Add an arm for each, or a catch-all. A converter for a model without a view can send them as `fabric/llm` does:

```gleam
case message {
  model.ElidedResultMessage(call_id, _) -> tool_result(call_id, "[result elided]")
  model.CondensedMessage(call_id, summary, _) ->
    tool_result(call_id, "[condensed] " <> summary)
  // the other variants as before
}
```

### `agent.ConfigError` and `agent.Limit` have new variants

**What changed.** `agent.build` reports the new view settings' problems with new variants: `agent.StatusLineWithoutView` for `with_status_line` without `with_view`, `agent.RecallScopeWithoutView` for `with_recall_scope` without `with_view`, and `agent.InvalidLimit(agent.ViewWindow, value, 1, maximum)` for a window below 1. A tool of the agent's own named like a view tool is refused with the existing `DuplicateToolName`. A tool callable only from code (`tool.callable_from(tool, tool.Code)`) that is not a read is refused with `agent.CodeOnlyToolNotRead`, and a read callable from code named like a name the code of another tool keeps for itself (`tool.reserving_read_names`; `all` and `null` for the `lua` tool of `fabric_sandbox`) with `agent.ReservedReadName`.

**Who is affected.** Code that matches `agent.ConfigError` or `agent.Limit` exhaustively: it no longer compiles.

**What to do.** Add arms for the new variants, or a catch-all.

### A string tool output reaches the model as text

**What changed.** When a tool's output encodes to a JSON string, the model receives the string's text instead of the quoted JSON literal, and an empty string as `(empty)`, which no provider refuses. Any other output is sent as its JSON, as before. The action's state keeps the encoded JSON, so replay, recovery and the stored action are unchanged. The transcript holds what the model received, so a run's messages carry the text: the transcript of a snapshot, `fabric.generated_messages` and `fabric.handover_history`. A record written by 0.8 keeps the JSON it was written with; nothing rewrites a stored transcript. The decision is [ADR 0038](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0038-send-text-tool-output-as-text.md).

```text
0.8: "{\"page\":1}"   (with escaped quotes and \n for each newline)
0.9: {"page":1}
```

**Who is affected.** Every agent with a tool whose output codec encodes a string: what its model sees changes, and so do the transcript and the messages a follow-on run continues from. Applications that parse tool results out of transcripts or histories, and tests that assert them, see text where they saw JSON. On Gemini, llm_wire sends result text that spells a JSON object as that object.

**What to do.** Read a string tool result as text. A tool that needs the model to tell a string from the number or object it spells returns a structured output instead. A history stored by 0.8 holds JSON literals and stays valid input.

### Graph callback failures read "timed out" and "crashed: …"

**What changed.** A graph callback that runs past `with_callback_timeout` or crashes is now described as `timed out` or `crashed: ` and the reason, wherever its text appears: `graph.CallbackFailed`, `graph.PolicyFailed`, `graph.OperationFailed`, a child read's `graph.Uncertain`, and a blocked run's `graph.InvalidResult` and mapping failures. In 0.8 several of these held the inspected failure instead, such as `Error(TimedOut)`. The design's graph bounds table lists each outcome.

**Who is affected.** Applications or tests that match or display the text of these failures.

**What to do.** Match `timed out` and the `crashed: ` prefix. A record a 0.8 node stored keeps the text it was written with.

### `tool.Call` has `ancestors` and `source` fields

**What changed.** `tool.Call` gains `ancestors: List(run.Parent)`, the run's ancestor chain, parent first and root last (empty for a root run): `run.AgentParent` names the parent run and the delegating action, whose `turn` is the turn it was asked for; `run.GraphParent` and `run.GraphBranch` name the graph activation that started the run. It also gains `source: Option(RunId)`, the run the family carries on from: the run its root's input names with the new `input.with_source`, for a root run its own. Fabric reads the chain from the stored records of the ancestors for each call, so a recovered run's calls carry it too. A run whose input names a source needs record version 11; with an earlier writer the start is refused with `fabric.HistoryUnsupported` before anything is stored.

**Who is affected.** Code that builds a `tool.Call`, usually a test that calls a handler or `tool.idempotency_key` directly. A `tool.Call` built with every field, by label or by position, no longer compiles; a match with `..` compiles unchanged, and so does code that reads fields by label.

It also gains `reads: tool.Reads`, through which the body calls the run's reads (`tool.call_reads`). Fabric fills it; outside a run, pass `tool.no_reads()`.

**What to do.** Add the three fields:

```gleam
tool.Call(
  run: id,
  action: action,
  correlation:,
  ancestors: [],
  source: None,
  reads: tool.no_reads(),
)
```

Compare calls by their fields: `reads` holds a function, so two calls of the same action may not be `==`.

### `run.ActionRecord` has a `caller` field

**What changed.** A tool body can call reads of its run (`tool.call_reads`), as the `lua` tool of `fabric_sandbox` does for Lua code. Each such call is an action of the batch, nested under the calling one: `run.ActionRecord.caller` names its caller, and its id extends the caller's (`c1/1`, `c1/2`). Its result goes to the caller, never to the model; the snapshot's actions include it. `caller` is `None` for every call the model made. The record stores it from version 11; with an earlier writer, a body's calls get `tool.Unavailable` and nothing is recorded.

The policy sees each call as it sees a model's (`policy.ToolCall` with the nested id). An approval cannot be asked for from code, so `RequireApproval` and `HandOver` refuse such a call. Each nested call whose body runs emits the `tool_dispatched` and `tool_settled` telemetry events, with its nested id (`c1/1`), as a model's call does.

**Who is affected.** Code that constructs a `run.ActionRecord` with every field, by label or by position, and code that matches it by position with every field: it no longer compiles. Code that reads fields by label, matches with `..` or updates with `..` compiles unchanged. Code that treats every action of a snapshot as a call the model made must skip the nested ones, and so must telemetry handlers that expect `tool_dispatched` and `tool_settled` only for the model's calls.

**What to do.** Add `caller: None` where you construct a record, and skip actions with a `caller` where only the model's calls matter.

### `model.Usage` and `run.TokenUsage` count cached input

**What changed.** A reply's `model.Usage` has two more fields, `cache_read_tokens` and `cache_write_tokens`: the parts of its input the provider reports as read from or written to its prompt cache, `None` where it reports none. `input_tokens` counts every input token, the cached ones included; a reply whose cache reads and writes add up to more than its input is an `InvalidReply` model failure, like one with a negative count. `run.TokenUsage` sums the cache counts in two fields of the same names, each `None` while no reply has reported one; `run.no_tokens()` is the empty total. The default status line shows the cached share of the input after it, as in `total in 12k (75% cached) out 900`, when the provider reported cache reads: a whole percent, rounded down, and left out when it rounds down to 0. The record stores the counts from version 11.

On Anthropic, `input_tokens` now counts more. With llm_wire 0.3 an Anthropic reply's input was only its uncached input; llm_wire 0.4 adds the cache reads and cache writes to it, as OpenAI and Google already counted them. So for an Anthropic agent with prompt caching, the input the token budgets count (`agent.with_token_budget`, `agent.with_family_budget`, `graph.with_family_budget`) rises, and so do the stored input totals and anything built on them, such as a dashboard. A budget tuned on 0.8 can now end such a run earlier with `BudgetExhausted`.

**Who is affected.** Code that constructs a `model.Usage` or a `run.TokenUsage` with every field, by label or by position, such as a scripted model, and code that matches either by position with every field: it no longer compiles. Code that reads fields by label (`usage.input_tokens`) or matches with `..` compiles unchanged. Applications that run Anthropic models with prompt caching under a token budget, or that chart input totals. Code that compares the default status line's text.

**What to do.** Add the two fields:

```gleam
model.Usage(
  input_tokens: 10,
  output_tokens: 5,
  thought_tokens: None,
  cache_read_tokens: None,
  cache_write_tokens: None,
)
```

Write `run.no_tokens()` for an empty total, and match by label with `..` where only some counts matter. Raise the token budgets of Anthropic agents that use prompt caching by their cached share of the input.

### Fabric moves to llm_wire 0.4

**What changed.** Fabric 0.9 requires `llm_wire >= 0.4.0 and < 0.5.0`, whose `message.Usage` carries the cache counts above. Its other changes reach Fabric's users through Fabric, as its [changelog](https://github.com/gleam-dream/llm_wire/blob/main/CHANGELOG.md) and [migration guide](https://github.com/gleam-dream/llm_wire/blob/main/docs/MIGRATION.md) describe:

- **Anthropic input counts cached input**, as [the section above](#modelusage-and-runtokenusage-count-cached-input) describes.
- **Classification state is checked on every wire.** A graph's classification decision (`fabric/graph/classify`) prepares its request with `classify.prepare`, which now refuses state that is not text, an object or an array, holds a duplicate object key, or nests deeper than 128 levels, on every wire, not only TypeSafe. Such a decision fails before any request is sent.
- **Some stored classification receipts no longer decode.** The decision's receipts are read with `classify.receipt_codec`. A stored custom-wire receipt whose state is null, a number or a boolean, holds a duplicate key, or nests deeper than 128 levels no longer decodes, so a graph record that holds one can no longer be read. TypeSafe receipts are unaffected.
- **Gemini quota errors are retried differently.** A `RESOURCE_EXHAUSTED` error that names a per-day quota is no longer retried: the run ends with a `Rejected` model failure, since waiting does not refill the quota. Any other Gemini quota error that carries a `RetryInfo` delay and no `Retry-After` now has that delay as its provider delay: where it is longer than Fabric's own backoff (`agent.with_model_retry_delay`), Fabric waits it before the next attempt, capped at 10 minutes. Each retry still spends a model turn.

**Who is affected.** Applications that name llm_wire in their own `gleam.toml`; code that constructs an llm_wire `message.Usage`, such as a test that scripts a provider's usage; graphs with a classification decision on a custom wire; and agents on Gemini that meet its quotas.

**What to do.** Raise the requirement to `llm_wire >= 0.4.0 and < 0.5.0` and run `gleam deps update llm_wire`. Add `cache_read_tokens` and `cache_write_tokens` to each `message.Usage` you build. Send a classification's scalar state inside an object or as text. Before upgrading, finish or read with 0.8 any graph record that holds a custom-wire receipt with such state. Expect Gemini runs that spend a daily quota to fail at once rather than after their retries.

### Records move to version 11 and histories to version 2

**What changed.** Fabric 0.9 writes run records as version 11 by default, and reads versions 1 through 11. Version 11 is needed to store original input that holds the stubs and condensations of an earlier run's view, or a run's source run (`input.with_source`); with an earlier writer such a start is refused with `fabric.HistoryUnsupported` before anything is stored. A read called from a tool body (`tool.call_reads`) is recorded from version 11; with an earlier writer the body's call gets `tool.Unavailable`. Cache token counts are stored from version 11; an earlier writer leaves them out, so a run it stored reads back without them. Fabric's own elisions for an agent with a view are kept under an optional key that any version may hold and an older reader ignores. `history.codec` writes `fabric.history.v2` only for a history that holds a stub or a condensation, and `fabric.history.v1` otherwise; it reads both.

**Who is affected.** Applications that deploy node by node or may roll back: a 0.8 node cannot read a version 11 record, or a version 2 history. Applications that start runs from the history of an agent with a view.

**What to do.** Keep writing version 10 until every node that reads the store runs 0.9, then move to 11:

```gleam
// While any 0.8 node still reads the store
let assert Ok(store) = store.with_record_version(store, 10)
```

Start a run from the history of an agent with a view only once every node writes version 11. Store a version 2 history only where 0.9 nodes read it. Stored records and histories need no migration.

### The PostgreSQL adapter moves with Fabric 0.9

**What changed.** `fabric_postgres-v0.8.0` requires `fabric >= 0.9.0 and < 0.10.0`, so it works only with Fabric 0.9; `fabric_postgres-v0.7.0` stays the adapter for Fabric 0.8. The adapter changes no API and no table. The sandbox, the `lua` tool over a bounded workspace ([ADR 0036](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0036-one-sandbox-package-with-its-own-persistence.md)), has its first release, `fabric_sandbox-v0.1.0`, which also requires Fabric 0.9.

**Who is affected.** Applications that use `fabric_postgres`.

**What to do.** Move Fabric and the adapter together:

```toml
fabric = ">= 0.9.0 and < 0.10.0"
fabric_postgres = { git = "https://github.com/gleam-dream/fabric.git", ref = "fabric_postgres-v0.8.0", path = "integrations/fabric_postgres" }
```

Then run `gleam deps update fabric fabric_postgres`. Stored rows need no migration. Keep writing version 10 records until every node runs 0.9, as [the section above](#records-move-to-version-11-and-histories-to-version-2) describes.

## Migrating from 0.7 to 0.8

Fabric 0.8.0 is a breaking release. Change the dependency to `fabric >= 0.8.0 and < 0.9.0` in `gleam.toml`, then work through the sections below. An application that uses `fabric_postgres` moves the adapter in the same change, as [the last section](#the-postgresql-adapter-moves-with-fabric-08) describes.

| Change                                                                                                    | Who must act                                                                         |
| --------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| [`run.ActionRecord` has a `recalled_from` field](#runactionrecord-has-a-recalled_from-field)              | Code that constructs a `run.ActionRecord` with every field or matches it by position |
| [Declare reads with `tool.read`](#declare-reads-with-toolread)                                            | Applications whose read tools must give one answer per run (optional)                |
| [A record written by Fabric 0.7 has no recalls](#a-record-written-by-fabric-07-has-no-recalls)            | Applications that read `recalled_from` and deploy node by node                       |
| [An approved tool replayed after a crash asks again](#an-approved-tool-replayed-after-a-crash-asks-again) | Applications with a replayable tool that needs an approval                           |
| [The PostgreSQL adapter moves with Fabric 0.8](#the-postgresql-adapter-moves-with-fabric-08)              | Applications that use `fabric_postgres`                                              |

New in 0.8.0 and not breaking: `tool.read` and `tool.read_attempts`. Fabric 0.8.0 depends on the same ranges of llm_wire, http_gun, json_blueprint and sinal as Fabric 0.7.0, so no sibling package moves. Stored records need no migration.

New in 0.8.1 and not breaking: `tool.read_key` and `tool.read_key_of`, the text by which Fabric compares two calls of a read. An application that rebuilt that text from `tool.input_codec` replaces its copy with them; the text is the same. Also new: `tool.reconciled`, which reads the content of a `run.Reconciled` action as an output, a failure, an unconfirmed note or none of them (`tool.Reconciliation`), in place of matching `{"error": …}` and `{"unconfirmed": …}` by hand. Neither changes what is stored, so 0.8.0 and 0.8.1 nodes read each other's records.

### `run.ActionRecord` has a `recalled_from` field

**What changed.** `run.ActionRecord` has a new last field, `recalled_from: Option(run.ActionId)`. It names the action of the same run whose body produced this action's result, for a call of a read (`tool.read`) whose body did not run. It is `None` for every other action.

**Why.** An application that keeps what an agent read must be able to tell a result the run read from one it recalled. The decision is [ADR 0029](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0029-a-run-reads-one-world.md).

**Who is affected.** Code that constructs a `run.ActionRecord` with every field, by label or by position, and code that matches it by position with every field: it no longer compiles. This is usually a test fixture. Code that reads fields by label (`action.state`), matches with `..` or updates with `..` compiles unchanged.

**What to do.** Add the field to each construction, and `..` or the new position to each positional match:

```gleam
// 0.7
run.ActionRecord(ActionId(1, "a"), call, run.Running, [], None, 0)

// 0.8
run.ActionRecord(ActionId(1, "a"), call, run.Running, [], None, 0, None)
```

### Declare reads with `tool.read`

**What changed.** A tool bound with `tool.read` only reads. Within one run, a call whose arguments decode to the same value as those of an earlier call of that tool that succeeded gets the earlier call's recorded result, and the body does not run; identical calls in one model turn run the body once and share its result. The policy, and any approval it requires, still decides every call. A failed read is not remembered, and a sub-agent's run keeps its own reads. The handler's failure is a message the model sees, and a read is replayable after a crash, a timeout or a lost runner without `with_replay`: its body starts at most `tool.read_attempts` times in all (3).

A call answered without running its body is recorded as an action of its own, with `recalled_from` naming the action whose body ran, and emits neither the `tool_dispatched` nor the `tool_settled` telemetry event. A policy that hands a call over when a reply is admitted withdraws every other call of that reply that it allowed or that waits for an approval, as in 0.7. A read of that reply that an earlier success would have answered is withdrawn with them: it reads `NotStarted` with `recalled_from: None`. A stop decided after admission (a cancellation, a host fault, a handover on a recheck) keeps the results the reply already has, a recalled read included.

Nothing changes for a tool bound with `tool.bind` or `tool.bind_settling`, with or without `with_replay`: it runs on every call, as in 0.7. `with_replay` keeps its signature and meaning; it is now documented for idempotent writes, and on a read it changes the read's bound.

**Who is affected.** An application whose read tools must give one answer per run, for example because it records what an agent read as evidence for a decision that must replay exactly. A read declared with `tool.bind` and `with_replay` keeps working as before and is not recalled.

**What to do.** Bind each tool that changes nothing with `tool.read`, and map its error to the message the model sees:

```gleam
// 0.7
tool.define("balance", "The balance of an account, in cents.", account_codec(), codec.int())
|> tool.bind(
  fn(_context, _call, account) { ledger.balance(client, account) },
  fn(error) { tool.Explain(ledger.describe(error)) },
)
|> tool.with_replay(3)

// 0.8
tool.define("balance", "The balance of an account, in cents.", account_codec(), codec.int())
|> tool.read(fn(_context, _call, account) {
  ledger.balance(client, account) |> result.map_error(ledger.describe)
})
```

Keep `tool.bind` for a tool that must see its source again on every call, such as one that polls a job until it is done: as a read, its second call would return the first status. The usage example [`usage/reads`](https://github.com/gleam-dream/fabric/blob/main/examples/usage/src/usage/reads.gleam) reads a ledger that changes between two reads of one run.

### A record written by Fabric 0.7 has no recalls

**What changed.** Fabric 0.8 stores `recalled_from` under a new `"recalled_from"` key of an action, only when it is present, and adds no record version, so both releases read each other's records:

- Fabric 0.8 reads a record that Fabric 0.7 wrote: every action reads with `recalled_from: None`, and every result is as stored.
- Fabric 0.7 reads a record that Fabric 0.8 wrote and ignores the key. When it writes the record back, the key is dropped: a recalled result stays, and only the name of the action it came from is lost.
- Fabric 0.8 stores no wait: a read waiting for an identical read of its turn is an ordinary queued call in the record, and a 0.7 node that continues the run runs it. Every record either release writes is readable by the other, so no run gets stuck when a node is upgraded or rolled back.

**One run reads one world only while 0.8 alone runs it.** A 0.7 node knows no reads: it runs every identical call of a turn and recalls nothing, so a run it touched can hold two different results for one read. Fabric 0.8 does not repair that history; a later read recalls the first success. The guarantee holds for a run that only 0.8 nodes have started and continued, and it does not hold for a run a 0.7 node touched, during a rolling deployment or after a rollback.

**Who is affected.** An application that relies on one answer per read within a run, or reads `recalled_from`, and deploys 0.8 node by node while 0.7 nodes still run, or may roll back.

**What to do.** Nothing in stored data: no migration, backfill or record rewrite is needed. Start runs whose reads must agree after every node that can write them runs 0.8, and treat a run that a 0.7 node wrote as one whose reads may differ.

### An approved tool replayed after a crash asks again

**What changed.** A replayable tool (`with_replay`, or a read) whose approved call crashed or ran past its timeout used to start again with the run's context, not the context the approval's recheck passed with. It now asks for its approval again, as it already did after a lost runner, and the replay runs with the context of whoever answers. An approved read that waited for an identical read and becomes runnable later does the same.

**Why.** The context an answer was checked with is live and is not stored, so only the step that approved an action carries it. A later start would run the action as someone the approval never checked.

**Who is affected.** Applications whose replayable tools need an approval: after a crash or timeout of such a call, the run is suspended on a new approval request instead of retrying at once.

**What to do.** Answer the new request as any other; its reference has a new revision, and the earlier reference is stale.

### The PostgreSQL adapter moves with Fabric 0.8

**What changed.** `fabric_postgres-v0.6.0` requires `fabric >= 0.7.0 and < 0.8.0`, so it works only with Fabric 0.7: a project that names it cannot resolve Fabric 0.8. It remains the adapter for Fabric 0.7. `fabric_postgres-v0.7.0` requires `fabric >= 0.8.0 and < 0.9.0`. It changes no adapter API and no table. The adapter stores each record as Fabric encoded it, so the new key needs no schema migration.

**What to do.** Move both together:

```toml
[dependencies]
fabric = ">= 0.8.0 and < 0.9.0"
fabric_postgres = { git = "https://github.com/gleam-dream/fabric.git", ref = "fabric_postgres-v0.7.0", path = "integrations/fabric_postgres" }
```

Stored runs need no migration. They read as [an earlier section](#a-record-written-by-fabric-07-has-no-recalls) describes.

## Migrating from 0.6 to 0.7

Fabric 0.7.0 is a breaking release. Change the dependency to `fabric >= 0.7.0 and < 0.8.0` in `gleam.toml`, then work through the sections below. An application that uses `fabric_postgres` moves the adapter in the same change, as [the last section](#the-postgresql-adapter-moves-with-fabric-07) describes.

| Change                                                                                                 | Who must act                                                                                      |
| ------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------- |
| [`run.Snapshot` has a `replies` field](#runsnapshot-has-a-replies-field)                               | Code that constructs a `run.Snapshot` with every field or matches it by position                  |
| [A negative token count fails the model call](#a-negative-token-count-fails-the-model-call)            | Applications with a custom `model.Model`, and tests whose scripted model reports usage            |
| [A record written by Fabric 0.6 is missing replies](#a-record-written-by-fabric-06-is-missing-replies) | Applications that read `Snapshot.replies` and have runs stored by 0.6 or nodes that still run 0.6 |
| [The PostgreSQL adapter moves with Fabric 0.7](#the-postgresql-adapter-moves-with-fabric-07)           | Applications that use `fabric_postgres`                                                           |

New in 0.7.0: the types `run.ReplyRecord` and `run.Replies`. Fabric 0.7.0 depends on the same ranges of llm_wire, http_gun, json_blueprint and sinal as Fabric 0.6.1, so no sibling package moves. Stored records need no migration.

### `run.Snapshot` has a `replies` field

**What changed.** A run record now keeps one entry for each model reply that was applied to the run. `run.Snapshot` has a new last field, `replies: run.Replies`:

- `run.EveryReply(replies)` holds every reply of the run, oldest first.
- `run.RepliesMissing(kept)` says the record lost some replies and holds the ones it kept. [A later section](#a-record-written-by-fabric-06-is-missing-replies) says when a record reads this way.
- Each entry is a `run.ReplyRecord(turn, usage, duration)`: the model attempt the reply answered (the same number as `ActionId.turn` of the calls it requested), the usage the provider reported for it (`None` when it reported none), and how long the model call took. The duration excludes the wait before a retry.

An attempt whose call failed, was cancelled or was lost with its runner has no entry. The usage of the entries in `EveryReply` adds up to the run's `usage`.

**Why.** In 0.6 the usage of one reply reached only the `model_turn` telemetry event, and nothing recorded how long a model call took. An application that keeps a run as training or evaluation data can now read each attempt's cost from the record, for any ending. The decision is [ADR 0028](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0028-keep-each-model-reply-in-the-run-record.md).

**Who is affected.** Code that constructs a `run.Snapshot` with every field, by label or by position, and code that matches it by position with every field: it no longer compiles. This is usually a test fixture. Code that reads fields by label (`snapshot.usage`), matches with `..` or updates with `..` compiles unchanged.

**What to do.** Add the field to each construction, and add `..` or the new position to each positional match:

```gleam
// 0.6
run.Snapshot(
  run: id,
  agent: run.DefinitionId(name: "desk", version: 1),
  incarnation: 0,
  parent: None,
  status: run.Finished(run.Completed("done")),
  turns_used: 1,
  max_turns: 8,
  usage: run.TokenUsage(
    input_tokens: 12,
    output_tokens: 5,
    unreported_replies: 0,
    thought_tokens: None,
  ),
  transcript: [],
  actions: [],
)

// 0.7
run.Snapshot(
  run: id,
  agent: run.DefinitionId(name: "desk", version: 1),
  incarnation: 0,
  parent: None,
  status: run.Finished(run.Completed("done")),
  turns_used: 1,
  max_turns: 8,
  usage: run.TokenUsage(
    input_tokens: 12,
    output_tokens: 5,
    unreported_replies: 0,
    thought_tokens: None,
  ),
  transcript: [],
  actions: [],
  replies: run.EveryReply([
    run.ReplyRecord(
      turn: 1,
      usage: Some(model.Usage(
        input_tokens: 12,
        output_tokens: 5,
        thought_tokens: None,
      )),
      duration: duration.milliseconds(40),
    ),
  ]),
)
```

A fixture for a run that made no model attempt uses `replies: run.EveryReply([])`.

Reading the replies is new and optional. Match on the variant; do not treat `kept` as the whole run:

```gleam
// 0.6: the record holds only the run's totals
let tokens = snapshot.usage.input_tokens + snapshot.usage.output_tokens

// 0.7: the record also holds each reply
let per_reply = case snapshot.replies {
  run.EveryReply(replies) ->
    Ok(
      list.map(replies, fn(reply) {
        #(reply.turn, reply.usage, duration.to_milliseconds(reply.duration))
      }),
    )
  run.RepliesMissing(kept: _) -> Error(Nil)
}
```

The usage example [`usage/run_record`](https://github.com/gleam-dream/fabric/blob/main/examples/usage/src/usage/run_record.gleam) reads a run's calls, replies and totals this way.

### A negative token count fails the model call

**What changed.** A reply whose `model.Usage` has a negative `input_tokens`, `output_tokens` or `thought_tokens` is refused before anything of it is applied. The attempt fails with a model error of kind `model.InvalidReply`, which is not retried, so the run ends `Finished(Failed(ModelFailed(error)))`. The record holds no reply and no tokens for that attempt. In 0.6 Fabric applied the reply and added the negative count to the run's totals.

**Why.** A token count cannot be negative, and a record that held one could not be read back: decoding refuses a stored reply with a negative count as corrupt.

**Who is affected.** A custom `model.Model`, or a scripted model in a test, that returns a negative count, for example `-1` to mean that the provider reported nothing. `fabric/llm.model` passes on the counts llm_wire reports and is held to the same rule.

**What to do.** Report usage that is not known as `None`, never as a negative number:

```gleam
// 0.6: applied, and -1 entered the totals
Ok(model.FinalAnswer("done", Some(model.Usage(-1, -1, None))))

// 0.7: the reply above ends the run as Failed(ModelFailed); report no usage instead
Ok(model.FinalAnswer("done", None))
```

A reply without usage is counted in `TokenUsage.unreported_replies` and is not counted as zero tokens.

### A record written by Fabric 0.6 is missing replies

**What changed.** Fabric 0.6 keeps no replies. Fabric 0.7 stores them under a new `"replies"` key of the run record and adds no record version, so both releases read each other's records:

- Fabric 0.7 reads a record that Fabric 0.6 wrote. If the run had started a model attempt (`turns_used` above 0), its replies read as `RepliesMissing([])`. If it had started none, they read as `EveryReply([])`.
- Fabric 0.6 reads a record that Fabric 0.7 wrote and ignores the key. When that 0.6 node next writes the record, the replies recorded so far are dropped.
- A reply applied to a record that is missing replies is appended to `kept`. A record that has read as `RepliesMissing` never reads as `EveryReply` again.

`turns_used`, `usage` and `actions` cover the whole run in both cases.

**Who is affected.** An application that reads `Snapshot.replies` and has runs stored by 0.6, or that deploys 0.7 node by node while 0.6 nodes still run. During such a rolling deployment, a run that has started a model attempt and that a 0.6 node writes even once reads as `RepliesMissing` from then on.

**What to do.** Nothing in stored data: no migration, backfill or record rewrite is needed. In code that needs each attempt's cost, match `EveryReply` and handle `RepliesMissing` as a run whose per-reply figures are incomplete; its totals are still in `usage`. To have every reply of a run, start the run after every node that can write it runs 0.7.

### The PostgreSQL adapter moves with Fabric 0.7

**What changed.** `fabric_postgres-v0.5.0` requires `fabric >= 0.6.0 and < 0.7.0`, so it works only with Fabric 0.6: a project that names it cannot resolve Fabric 0.7. It remains the adapter for Fabric 0.6. `fabric_postgres-v0.6.0` requires `fabric >= 0.7.0 and < 0.8.0`. It changes no adapter API and no table. The adapter stores each record as Fabric encoded it, so the new key needs no schema migration.

**What to do.** Move both together:

```toml
[dependencies]
fabric = ">= 0.7.0 and < 0.8.0"
fabric_postgres = { git = "https://github.com/gleam-dream/fabric.git", ref = "fabric_postgres-v0.6.0", path = "integrations/fabric_postgres" }
```

Stored runs need no migration. They read as [the previous section](#a-record-written-by-fabric-06-is-missing-replies) describes.

## Migrating from 0.5 to 0.6

Fabric 0.6.0 is a breaking release. Change the dependency to `fabric >= 0.6.0 and < 0.7.0` in `gleam.toml`, then work through the sections below in order. The first one affects every application.

| Change                                                                                                    | Who must act                                                                       |
| --------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------- |
| [`agent.build_with` is renamed `agent.build`](#agentbuild_with-is-renamed-agentbuild)                     | Every application that builds an agent                                             |
| [Sibling packages moved to new ranges](#sibling-packages-moved-to-new-ranges)                             | Every application that also depends on llm_wire, http_gun, json_blueprint or sinal |
| [A proof answers one request](#a-proof-answers-one-request)                                               | Applications that answer approvals with `approvers`                                |
| [An unrecognized provider stop fails the model call](#an-unrecognized-provider-stop-fails-the-model-call) | Applications that use `fabric/llm` or `fabric/graph/llm`                           |
| [A graph runner retries its commits](#a-graph-runner-retries-its-commits)                                 | Applications that observe graph runs during store outages                          |
| [The PostgreSQL adapter moves with Fabric 0.6](#the-postgresql-adapter-moves-with-fabric-06)              | Applications that use `fabric_postgres`                                            |

New in 0.6.0 and not breaking: `graph.check_approval`, `approvers.Request`, the `fabric/store/projection` module, and `encode_stored` and `inspect_stored` in `fabric/store/discovery`, `fabric/store/retention` and `fabric/store/statistics`.

### `agent.build_with` is renamed `agent.build`

**What changed.** Fabric 0.5.1 had two constructors: `agent.build(spec)`, which took a built spec and was deprecated, and `agent.build_with(builder)`, which took a function that makes the spec. Fabric 0.6 removes the first and gives the second its name. `agent.build` now takes `fn() -> Spec(context, answer)`; its result is unchanged.

**Why.** A built agent sent to each runner and tool task is copied whole, codecs included. Building the agent from its builder in each process is the only path Fabric keeps.

**What to do.** Rename every `agent.build_with` call to `agent.build`. Wrap a spec passed to the old `agent.build` in a function, and move the construction of its tools and codecs inside that function so that the builder does not capture them built:

```gleam
// 0.5
let assert Ok(summarizer) = agent.build_with(fn() { summarizer_spec(model) })
let assert Ok(legacy) = agent.build(summarizer_spec(model))

// 0.6
let assert Ok(summarizer) = agent.build(fn() { summarizer_spec(model) })
let assert Ok(legacy) = agent.build(fn() { summarizer_spec(model) })
```

The rules for what a builder may capture are in the README section [Codecs in tools and answers](https://github.com/gleam-dream/fabric/blob/main/README.md#codecs-in-tools-and-answers).

### Sibling packages moved to new ranges

**What changed.** Fabric 0.6 depends on these ranges:

| Package          | 0.5.1                  | 0.6.0                  | Its migration guide                                                                         |
| ---------------- | ---------------------- | ---------------------- | ------------------------------------------------------------------------------------------- |
| `llm_wire`       | `>= 0.2.0 and < 0.3.0` | `>= 0.3.0 and < 0.4.0` | [llm_wire](https://github.com/gleam-dream/llm_wire/blob/main/docs/MIGRATION.md)             |
| `http_gun`       | `>= 0.2.0 and < 0.3.0` | `>= 0.4.0 and < 0.5.0` | [http_gun](https://github.com/gleam-dream/http_gun/blob/main/docs/MIGRATION.md)             |
| `json_blueprint` | `>= 2.2.0 and < 3.0.0` | `>= 3.0.0 and < 4.0.0` | [json_blueprint](https://github.com/gleam-dream/json_blueprint/blob/main/docs/MIGRATION.md) |
| `sinal`          | `>= 0.1.0 and < 0.2.0` | `>= 0.2.0 and < 0.3.0` | [sinal](https://github.com/gleam-dream/sinal/blob/main/docs/MIGRATION.md)                   |

**Why.** These releases bound every HTTP call and every JSON parse, report provider stops they do not recognize, and bind telemetry handlers to their owner process.

**What to do.** Move the same packages in your `gleam.toml` to these ranges, then follow each package's own guide for the code that calls it directly. A Gleam project resolves one version of each package, so an application that keeps an older range cannot resolve Fabric 0.6. Packages that depend on Sinal 0.1 or an older Fabric-facing range must move too: Saga `>= 0.3.0 and < 0.4.0` ([guide](https://github.com/gleam-dream/saga/blob/main/docs/MIGRATION.md)), Relay `>= 0.3.0 and < 0.4.0` ([guide](https://github.com/gleam-dream/relay/blob/main/docs/MIGRATION.md)) and Hellhound `>= 0.4.0 and < 0.5.0` ([guide](https://github.com/gleam-dream/hellhound/blob/main/docs/MIGRATION.md)), the versions the Saga, Relay and Hellhound recipes in `consumers/` build against. The parts that meet Fabric's own API:

- **The whole model call is always bounded.** `llm_wire.with_call_timeout` takes a `Duration` instead of a `Bound`, so `llm_wire.Infinity` no longer lifts the whole call. Its default stays 600 s, and in 0.5 as in 0.6 it replaces the HTTP Gun client's request timeout for each model call. A turn of `fabric/llm.model` ends at the first of these bounds: the agent's model timeout (`agent.with_model_timeout`, 600 s by default), llm_wire's whole call, its wait for the first token (`llm_wire.with_first_token_timeout`, 180 s by default) and its gap between provider events (`llm_wire.with_idle_timeout`, 60 s by default). Set the model timeout and the whole call to the longest generation the agent accepts:

  ```gleam
  // 0.5
  let config =
    llm_wire.with_call_timeout(config, llm_wire.After(duration.seconds(120)))
  // 0.6
  let config = llm_wire.with_call_timeout(config, duration.seconds(120))
  agent.new("writer", llm.model(client, config, model_id), tools, policy)
  |> agent.with_model_timeout(run.After(duration.seconds(120)))
  ```

- **Parse limits.** Tool and answer codecs are json_blueprint 3 codecs. Fabric decodes the model's tool arguments and final answers with json_blueprint's default parse limits (1 MiB, depth 128), so a larger argument or answer fails to decode like any other invalid one. Fabric reads its own stored records without those limits.

### A proof answers one request

**What changed.** A proof from `approvers.check` was bound to a requirement: a proof checked for one run's `"refund"` request could answer another run's `"refund"` request. Fabric 0.6 binds a proof to the exact request it answers: the run, the action or graph activation, and the revision of the request. Consequences:

- `approvers.check(approvers, credential, requirement)` becomes `approvers.check(approvers, credential, reference)`, with the agent request's `run.ApprovalRef`.
- A graph request is checked with the new `graph.check_approval(approvers, credential, reference)`, with the `graph.ApprovalRef` from `AwaitingApproval`.
- The `verify` callback of `approvers.new` receives an `approvers.Request` (`Request(run:, requirement:)`) instead of a `run.Requirement`. A multi-tenant application can check there that the credential may see `run`.
- `approvers.requirement(proof)` becomes `approvers.request(proof)`.
- `ProofError.OtherRequirement(proof, request)` becomes `OtherRequest(proof: Request, request: Request)`.
- A proof checked for an earlier revision of a request, for example before its requirement changed, no longer answers the new revision.

**Why.** An approval must answer the request the reviewer saw, not every request with the same name.

**What to do.**

```gleam
// 0.5
use token, requirement <- approvers.new("tokens")
let scope = "approve:" <> requirement.name
// ...
let assert Ok(proof) =
  approvers.check(approvers, token, pending.reference.requirement)
let assert Ok(proof) = approvers.check(approvers, token, graph_ref.requirement)

// 0.6
use token, request <- approvers.new("tokens")
let scope = "approve:" <> request.requirement.name
// ...
let assert Ok(proof) = approvers.check(approvers, token, pending.reference)
let assert Ok(proof) = graph.check_approval(approvers, token, graph_ref)
```

Check the credential again for each request, right before answering it; do not keep one proof for several requests. A `case` on `ProofError` that names `OtherRequirement` must name `OtherRequest`.

### An unrecognized provider stop fails the model call

**What changed.** llm_wire 0.3 reports a stop reason it does not recognize as `UnrecognizedStop`. Fabric's agent adapter (`fabric/llm`) turns it into a model error of kind `model.InvalidReply`, which ends the turn without retrying it. The graph decision adapter (`fabric/graph/llm`) fails the decision with `tool.Explain`. In 0.5 llm_wire did not report such a stop.

**Why.** An unknown stop says nothing about whether the text is complete, and its tool calls were never admitted. The same request would likely stop the same way.

**What to do.** Nothing, unless the application treats every `InvalidReply` as a schema problem. The error detail names the provider's reason and the size of the discarded text.

### A graph runner retries its commits

**What changed.** A graph runner now commits a transition by the agent runner's rule: it retries a store that reports `Unavailable`, with a bounded backoff of about 0.6 seconds, and reads the record back after a conflict to confirm whether the write was its own. In 0.5 one transient store error stopped the graph run. A start fence whose write lands late is now confirmed as the runner's own write, and its body runs once; in 0.5 the run became `Unattended` and then blocked on an uncertain effect.

**Why.** Both runners now share one commit rule, so a short store outage no longer stops graph runs.

**What to do.** Nothing in code. Tests that simulate an unconfirmed graph commit with a single store fault must inject faults for longer than the retries last.

### The PostgreSQL adapter moves with Fabric 0.6

**What changed.** `fabric_postgres-v0.4.0` requires `fabric >= 0.5.0 and < 0.6.0`. `fabric_postgres-v0.5.0` requires `fabric >= 0.6.0 and < 0.7.0`. It changes no adapter API and no table: it derives a record's phase from the decoded record (`fabric/store/projection`), and its records stay byte for byte the same. Its version is a minor bump because its `Store` comes from Fabric 0.6.

**What to do.** Move both together:

```toml
[dependencies]
fabric = ">= 0.6.0 and < 0.7.0"
fabric_postgres = { git = "https://github.com/gleam-dream/fabric.git", ref = "fabric_postgres-v0.5.0", path = "integrations/fabric_postgres" }
```

Rename `agent.build_with` and update approval checks as described above. Stored runs need no migration.

### Store changes that need no action

The store process no longer keeps an entry for an ended watch, handles a runner exit or a commit without reading every run, and derives the retention, discovery and statistics projections from one decode of each record (`fabric/store/projection.project`). Record formats, phase tags and the versions of discovery and retention metadata are unchanged. A custom store backend may call `projection.project` instead of decoding a record once per projection.
