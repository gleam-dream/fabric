# Fabric

> **Fabric 0.10.0 is a breaking release.** Read the [migration guide](https://github.com/gleam-dream/fabric/blob/main/docs/MIGRATION.md) before you upgrade from 0.9. The guide also covers the upgrades from 0.8, 0.7, 0.6 and 0.5.
>
> - Prompt caching is on by default: every request marks where its stable prefixes end (`model.Request` gains `cache_breakpoints`), and Anthropic caches up to each mark for five minutes. `agent.with_prompt_cache(spec, Some(model.OneHour))` keeps a prefix for an hour; `agent.with_prompt_cache(spec, None)` sends no marks. Pass `None` for an agent on Anthropic whose model edits its view often: each edit writes the cache again from the edited message onward. In the [benchmark](https://github.com/gleam-dream/fabric/blob/main/docs/BENCHMARKS.md#anthropic-with-prompt-caching), the view arm's input cost came to 1.03 times its uncached price, against 0.50 and 0.56 in the code arms.
> - The status line of an agent with a view is recorded as sent: `model.Message` has a new variant, `model.StatusLine`, and `history.codec` writes `fabric.history.v3` for a history that holds one.
> - The view's size estimate counts the provider replay data a reply carries, such as thought signatures, so a view fills its window sooner.
> - Records move to version 12. A 0.9 node cannot read one: keep writing version 11 (`store.with_record_version(store, 11)`) until every node runs 0.10.
> - Fabric 0.10.0 depends on `llm_wire >= 0.5.1 and < 0.6.0` and `http_gun >= 0.4.0 and < 0.5.0`. llm_wire 0.5.1 leaves out an Anthropic thinking block whose earlier content a view edit changed, which Anthropic would refuse.
> - The PostgreSQL adapter for Fabric 0.10 is `fabric_postgres-v0.9.0`, and the [sandbox](https://github.com/gleam-dream/fabric/blob/main/integrations/fabric_sandbox/README.md) for it is `fabric_sandbox-v0.2.0`: both require `fabric >= 0.10.0 and < 0.11.0` and change no API and no table. `fabric_postgres-v0.8.0` and `fabric_sandbox-v0.1.1` remain the releases for Fabric 0.9.
> - Depend on `fabric >= 0.10.0 and < 0.11.0`.

[![CI](https://github.com/gleam-dream/fabric/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/fabric/actions/workflows/ci.yml)
[![fabric on Hex](https://img.shields.io/hexpm/v/fabric?label=Hex%3A%20fabric)](https://hex.pm/packages/fabric)
[![Gleam](https://img.shields.io/badge/Gleam-FFAFF3?logo=gleam&logoColor=000000)](https://gleam.run/)

Fabric runs bounded LLM agents and durable control graphs in Gleam on Erlang/OTP.
Typed tools and application policy govern effects; recorded outcomes support
approval and recovery. Applications provide models, domain operations,
authorization and resource supervision.

Use Fabric when an agent or workflow needs typed boundaries, approval, or recovery across process loss. Fabric targets Erlang and requires Gleam 1.18 or later.

## Capabilities

- Build checked agents with typed tools, typed final answers, and explicit limits.
- Bound model attempts, concurrent tool bodies, timeouts, and optional token or family budgets.
- Gate actions with application policy; support approval, rejection, cancellation, and effect reconciliation.
- Retain run records and inspect, reopen, or recover work through a supervised store.
- Build conditional graphs with typed state and durable routes, signals, jobs, managed children, and structured forks.
- Use a model callback or the `llm_wire` adapter, with provider generation settings.
- Serve agents or graphs through protocol-neutral, optionally keyed invocation.

## Typical uses

- Approval-gated external actions such as payments, where an uncertain request must wait for review or reconciliation. See the [tested payment desk](https://github.com/gleam-dream/fabric/blob/main/test/fabric/readme_example.gleam) and its [test](https://github.com/gleam-dream/fabric/blob/main/test/fabric/readme_test.gleam).
- Multi-stage workflows that route on typed results, wait for human signals, or observe external jobs. See the [graph consumer](https://github.com/gleam-dream/fabric/blob/main/consumers/graph/README.md) and [job consumer](https://github.com/gleam-dream/fabric/blob/main/consumers/jobs/README.md).
- Request or job handlers that need to reopen a run by a stable id after a retry or restart. See the [usage examples](https://github.com/gleam-dream/fabric/blob/main/examples/usage/README.md).

Fabric does not provide retrieval or vector storage, agent token streaming, remote agent protocols, distributed Erlang, or general workflow compensation. Saga, Relay, and Hellhound integrations are application recipes; see the [module documentation](https://github.com/gleam-dream/fabric/blob/main/src/fabric/tool.gleam) and [consumer examples](https://github.com/gleam-dream/fabric/tree/main/consumers/).

## Install

Add Fabric from Hex:

```sh
gleam add fabric
```

Commit `gleam.toml` and `manifest.toml` to retain the resolved versions.
The examples below are for Fabric 0.10. The
[migration guide](https://github.com/gleam-dream/fabric/blob/main/docs/MIGRATION.md)
lists every change from 0.9, from 0.8, from 0.7, from 0.6 and from 0.5. In
Fabric 0.5 the function `agent.build` is named `agent.build_with`.
The optional [PostgreSQL adapter](https://github.com/gleam-dream/fabric/blob/main/integrations/fabric_postgres/README.md)
installs from a Git subdirectory; its release `fabric_postgres-v0.9.0`
requires fabric `>= 0.10.0 and < 0.11.0`, and `fabric_postgres-v0.8.0` remains
the adapter for Fabric 0.9. The optional
[sandbox](https://github.com/gleam-dream/fabric/blob/main/integrations/fabric_sandbox/README.md)
installs the same way from its release `fabric_sandbox-v0.2.0`, which also
requires Fabric 0.10.

## Start with an agent

This short-lived summarizer uses an in-memory store. Pass a model made with `fabric/llm.model(client, config, model_id)` and the application's started HTTP Gun client, or provide a custom `fabric/model.Model`.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/usage/summarize.gleam#summarize -->
```gleam
import fabric
import fabric/agent
import fabric/model
import fabric/policy
import fabric/run
import fabric/store
import fabric/store/backend
import gleam/erlang/process
import gleam/option.{None}
import gleam/result
import gleam/time/duration

pub type Error {
  InvalidAgent(List(agent.ConfigError))
  StoreFailed(backend.StoreError)
  RunFailed(fabric.Error)
}

pub fn summarize(
  model: model.Model,
  text: String,
) -> Result(run.Status(String), Error) {
  use summarizer <- result.try(
    agent.build(fn() {
      agent.new("summarizer", model, [], policy.always_allow())
      |> agent.with_system_prompt(
        "Summarize the supplied text in one paragraph.",
      )
      |> agent.with_max_turns(2)
      |> agent.with_model_timeout(run.After(duration.seconds(20)))
    })
    |> result.map_error(InvalidAgent),
  )
  let runs = store.in_memory(process.new_name("summaries"))
  use Nil <- result.try(store.start(runs) |> result.map_error(StoreFailed))
  let outcome =
    fabric.start(
      runs,
      summarizer,
      id: run.new_id(),
      context: Nil,
      prompt: text,
      correlation: None,
    )
    |> result.try(fabric.await(_, within: duration.seconds(45)))
    |> result.map_error(RunFailed)
  use Nil <- result.try(store.stop(runs) |> result.map_error(StoreFailed))
  outcome
}
```

<!-- prettier-ignore-end -->

The in-memory records disappear when the store stops. Services needing recovery supervise a persistent store and keep each run id. A completed answer does not prove every action succeeded; inspect `fabric.snapshot` before treating it as business success.

## Codecs in tools and answers

Every run executes in its own runner process, with its tool bodies and model calls in tasks of that runner, and the BEAM copies a value whole into each process it reaches. Fabric therefore never sends an agent: `agent.build` keeps the function that makes the agent's spec, and a process that needs the agent builds it there. The caller builds it once per `fabric.start`, `open` or `recover`, and each runner once before it writes anything. A tool's task receives only that tool, with its codecs. What a run copies is its builder, its context and its record.

Write tool and answer codecs by the [json_blueprint codec practice](https://github.com/gleam-dream/json_blueprint/blob/main/docs/CODEC-PRACTICE.md) (json_blueprint 3.0.0 or later). Fabric's part of it:

- Give `agent.build` a builder that builds the same agent every time from small values that are the same for every run: an HTTP client, settings, ids loaded once. A builder that captures a built tool or codec brings the copy back. Another name or version is refused before anything is stored (`fabric.AgentUnbuildable`), but `open`, `recover` and the sweeper check only those, not what the builder captured.
- Make subjects, names and tables outside the builder and capture them; one made inside is made again in every process.
- Make tool and answer codecs inside the builder, by the guide's rules for child codecs and run-time enums. A run-time enum from values that differ per run makes a per-run agent: re-derive its values when you `open` or `recover`, and recover those runs yourself, since `sweeper.agent` registers one agent per name and version.
- A `fabric.Run` handle holds the built agent: send the run's id to another process and `open` it there.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/usage/codecs.gleam#codecs -->
```gleam
import fabric/agent.{type Agent}
import fabric/model.{type Model}
import fabric/policy
import fabric/tool
import gleam/list
import gleam/result
import json/blueprint/codec.{type Codec}

pub type Line {
  Line(memo: String, cents: Int)
}

pub type Transfer {
  Transfer(to: String, lines: List(Line))
}

/// Each child codec is made inside its field, by its own function. The
/// payee is a run-time enum: the desk's account ids, made into a codec
/// inside the field.
fn transfer_codec(accounts: List(String)) -> Codec(Transfer) {
  use to <- codec.field(
    "to",
    codec.string_enum(list.map(accounts, fn(id) { #(id, id) })),
    get: fn(transfer: Transfer) { transfer.to },
  )
  use lines <- codec.field(
    "lines",
    codec.list(of: line_codec()),
    get: fn(transfer: Transfer) { transfer.lines },
  )
  codec.success(Transfer(to:, lines:))
}

fn line_codec() -> Codec(Line) {
  use memo <- codec.field("memo", codec.string(), get: fn(line: Line) {
    line.memo
  })
  use cents <- codec.field("cents", codec.int(), get: fn(line: Line) {
    line.cents
  })
  codec.success(Line(memo:, cents:))
}

fn transfer_tool(accounts: List(String)) -> tool.Tool(Nil) {
  tool.define(
    "transfer",
    "Pay one of the desk's accounts.",
    transfer_codec(accounts),
    codec.string(),
  )
  |> tool.bind(
    fn(_context, _call, transfer: Transfer) -> Result(String, Nil) {
      Ok("paid " <> transfer.to)
    },
    fn(_) { tool.Explain("transfer failed") },
  )
}

/// The desk's agent, which may pay `accounts`: ids the application loads
/// once and gives every run, so that the agent `open`, `recover` and the
/// sweeper build is the one each run started with. The builder captures
/// the ids and the model; `transfer_tool` runs in every process that builds
/// it. Run-time labels can repeat, so the codec is checked where they
/// arrive.
pub fn payer(
  model: Model,
  accounts: List(String),
) -> Result(Agent(Nil, String), String) {
  use _ <- result.try(
    codec.check(transfer_codec(accounts))
    |> result.map_error(codec.describe_definition_error),
  )
  agent.build(fn() {
    agent.new("payer", model, [transfer_tool(accounts)], policy.always_allow())
  })
  |> result.map_error(agent.describe_config_errors)
}
```

<!-- prettier-ignore-end -->

## Core model

The application builds a checked `Agent` or `Graph` definition and starts runs in a `Store`. The store retains run state and supervises runners; a handle only addresses a run, not its worker. Typed `Tool` and graph `Operation` boundaries classify external results, while application `Policy` and approval verifiers decide who may proceed.

```mermaid
flowchart LR
  app[Application] -->|defines and starts| control[Agent or graph]
  app -->|owns| supervisor[OTP supervisor]
  supervisor --> store[Store]
  control -->|committed transitions| store
  store -->|supervises| runners[Runners]
  store --> backend[Memory, directory, or custom backend]
  runners --> model[Model or provider]
  runners --> effects[Tools and graph operations]
```

## Ownership and recovery

- The application starts and stops HTTP clients, database pools, verifiers, and store supervision. Context and credentials stay live in the application and are not stored with runs.
- Dropping a run handle does not cancel its run. `open` reads or commands a run; `recover` takes over work only when its prior runner is gone. On an unleased store, recover after the prior owner has stopped. A leased store checks ownership before takeover. A sub-agent recovers through its family: `recover` and `open` refuse a sub-agent run's own id with `fabric.SubAgentRun`, which names the root run to recover or open instead; `child` reaches the sub-agent through the root's handle.
- If a tool or operation may have reached an external system without a saved result, Fabric retains it as uncertain and blocks dependent progress until it is reconciled. Declare replay only when repeating that effect is safe.
- Records carry a format version. Version 11 holds a run whose input carries the stubs and condensations of an earlier run's model-managed view (`fabric.generated_messages` of an agent with `agent.with_view`). Version 12 records the status line each request of an agent with a view ended with, and it is the default writer. During a rolling upgrade, keep every node writing the version every node reads (`store.with_record_version(store, 11)`): a version 11 writer sends the status line unrecorded, and a version 10 writer also refuses a run whose input carries a view's stubs with `fabric.HistoryUnsupported` before storing anything, and stores every other run as before.
- The directory store supports process or VM restart on one host, but does not promise power-loss durability. Use an application backend for production durability; see the [PostgreSQL adapter](https://github.com/gleam-dream/fabric/blob/main/integrations/fabric_postgres/README.md).
- Set execution bounds before starting work. Model/tool timeouts are not a whole-run
  deadline; token and family budgets are opt-in. See [agent](https://github.com/gleam-dream/fabric/blob/main/src/fabric/agent.gleam)
  and [graph](https://github.com/gleam-dream/fabric/blob/main/src/fabric/graph.gleam) for the available limits.

## Prompt caching

Every request an agent sends marks where its stable prefixes end (`model.Request` `cache_breakpoints`): after the tools and the system prompt, at the end of the exchange holding a model-managed view's newest condensation, and at the end of the latest exchange. Anthropic caches a prefix only up to such a mark and bills a later read of it at a fraction of the input price; OpenAI and Google cache by their own rules and receive the same request with or without the marks. A prefix stays cached for five minutes by default. `agent.with_prompt_cache(spec, Some(model.OneHour))` keeps it for an hour, for an agent whose turns are further apart, such as one waiting on people, and `agent.with_prompt_cache(spec, None)` sends no marks. A cache write costs more than uncached input, so a mark pays off only when the next request comes within that time and repeats the prefix up to the mark. Pass `None` for an agent on Anthropic whose model edits its view often: an edit changes the prefix from the edited message onward, so the next request writes the cache again rather than reading it. In the [benchmark](https://github.com/gleam-dream/fabric/blob/main/docs/BENCHMARKS.md#anthropic-with-prompt-caching), the view arm's input cost on Anthropic came to 1.03 times its uncached price, against 0.50 and 0.56 in the code arms; `run.TokenUsage` reports the cache reads and writes ([ADR 0043](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0043-mark-where-the-cached-prefix-ends.md)).

## Tools that only read

Declare a tool that changes nothing with `tool.read` instead of `tool.bind`. One run then reads one world: a call whose arguments decode to the same value as an earlier successful call of that tool in the run is answered with the recorded result, without running the body, and identical calls in one model turn run the body once. The policy and any approval still apply to every call. A failed read is not remembered, a sub-agent's run keeps its own reads, and `run.ActionRecord.recalled_from` names the call a result came from. A tool that must see the source again on every call, such as polling a job's status, stays bound with `tool.bind`; `tool.with_replay` remains for idempotent writes.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/usage/reads.gleam#reads -->
```gleam
import fabric/tool

/// The balance of an account, in cents, as the ledger reports it now.
fn balance(ledger: Ledger) -> tool.Tool(Nil) {
  tool.define(
    "balance",
    "The balance of an account, in cents.",
    support.one_field("account", codec.string()),
    codec.int(),
  )
  |> tool.read(fn(_context, _call, account: String) {
    case current(ledger, account) {
      Ok(cents) -> Ok(cents)
      Error(Nil) -> Error("no account " <> account)
    }
  })
}
```

<!-- prettier-ignore-end -->

The [`usage/reads`](https://github.com/gleam-dream/fabric/blob/main/examples/usage/src/usage/reads.gleam) example reads a ledger that changes between two reads of one run.

## Handing a call over to another system

When a person or another system decides a call, possibly days later, the
policy hands it over with `policy.HandOver(reason)`. The run ends at once as
`run.HandedOver`, with the call's action, tool and arguments as recorded: the
tool never runs, the model takes no further turn, and no approval is left to
answer or expire. Other calls of the same model reply that had not started are
withdrawn. The application files the call keyed by its action's text form
(`run.action_ref_to_string`, read back with `run.parse_action_ref`).

When the decision is recorded, the application starts a fresh follow-on run
under its own id. It builds that run's input from the world as it is then,
with the recorded decision in it. It does not reuse what the handed-over run
read: a decision can take days, and a customer's address that changed
overnight would otherwise be told from the old read. The follow-on run loses
the handed-over run's reasoning; the decision and the application's own record
of the call carry what it needs. The handed-over run itself never continues.

The follow-on run has the same agent and the same policy. A policy that always
hands the call over hands it over again if the follow-on model repeats the
call, so the policy recognises the follow-on, here from its context, and denies
the repeat.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/usage/handover.gleam#handover -->
```gleam
/// Which run the policy decides for: the one that proposes, or the
/// follow-on that tells the customer what was decided.
pub type Stage {
  Deciding
  Telling
}

/// Refunds are decided by finance, never by the agent's run. The follow-on
/// run has the same agent and policy: there a repeated refund call is
/// denied, or it would be handed over again.
fn refund_policy(stage: Stage, action: policy.Action) {
  case action.name, stage {
    "refund_fee", Deciding ->
      Ok(policy.HandOver("refunds are decided by finance"))
    "refund_fee", Telling -> Ok(policy.Deny("the refund is already decided"))
    _, _ -> Ok(policy.Allow)
  }
}

/// Runs the agent until it rests. A handover gives the application the
/// call to file, keyed by its action's text form.
fn file_refund(
  runs: store.Store,
  desk: agent.Agent(Stage, String),
  id: run.RunId,
) -> Result(#(String, String), String) {
  let assert Ok(handle) =
    fabric.start(
      runs,
      desk,
      id:,
      context: Deciding,
      prompt: "Refund Ana's fee.",
      correlation: None,
    )
  case fabric.await(handle, within: duration.seconds(5)) {
    Ok(run.Finished(run.HandedOver(action:, arguments_json:, ..))) ->
      Ok(#(run.action_ref_to_string(action), arguments_json))
    other -> Error(string.inspect(other))
  }
}

/// The customer as the application reads it when the decision is
/// recorded, not as the handed-over run read it.
pub type Customer {
  Customer(name: String, email: String)
}

/// Once the decision is recorded: a fresh follow-on run, built from the
/// customer as they are now, with the decision in its prompt. The caller
/// retains `id` first; a retry after an unconfirmed start reuses it.
fn tell(
  runs: store.Store,
  desk: agent.Agent(Stage, String),
  id: run.RunId,
  customer: Customer,
  decision: String,
) -> Result(fabric.Run(Stage, String), String) {
  fabric.start(
    runs,
    desk,
    id:,
    context: Telling,
    prompt: "Tell "
      <> customer.name
      <> " at "
      <> customer.email
      <> " that finance decided her refund: "
      <> decision
      <> ".",
    correlation: None,
  )
  |> result.map_error(string.inspect)
}
```

<!-- prettier-ignore-end -->

For a short wait, a follow-on run may instead continue the handed-over
conversation. `fabric.handover_history` returns the run's transcript (for an
agent with a model-managed view, its final view) with the decision as the
call's result, and `input.continuation` takes it as the
follow-on run's whole input with no new user message, so the model continues
from the decision as it would have in the original run. That input carries
every read the waiting run made, however stale, and `input.continuation`
takes nothing beside the history, so use it only when nothing the run read can
have changed meanwhile.

<!-- prettier-ignore-start -->

<!-- snips: examples/usage/src/usage/handover/continuation.gleam#handover-continuation -->
```gleam
/// For a short wait: a follow-on run that continues the handed-over
/// conversation from the decision, given as the call's result. It carries
/// every read the handed-over run made, however old. The caller retains
/// `id` first; a retry after an unconfirmed start reuses it.
pub fn continue_handed_over(
  runs: store.Store,
  desk: agent.Agent(context, answer),
  id id: run.RunId,
  handed handed: run.RunId,
  deciding deciding: context,
  following following: context,
  decided decided: String,
) -> Result(fabric.Run(context, answer), String) {
  use first <- result.try(
    fabric.open(runs, desk, deciding, handed)
    |> result.map_error(string.inspect),
  )
  use snapshot <- result.try(
    fabric.snapshot(first) |> result.map_error(string.inspect),
  )
  use history <- result.try(
    fabric.handover_history(snapshot, result: decided)
    |> result.map_error(string.inspect),
  )
  use follow <- result.try(
    input.continuation(history) |> result.map_error(string.inspect),
  )
  fabric.start_with_input(
    runs,
    desk,
    id:,
    context: following,
    input: follow,
    correlation: None,
  )
  |> result.map_error(string.inspect)
}
```

<!-- prettier-ignore-end -->

Only a run that ended `HandedOver` has a handover history;
`fabric.handover_history` returns `NotHandedOver` for any other run. A run that
parked on an approval and was then ended with `fabric.cancel` cannot be
continued this way: the application tells those cases from its own record or
starts a fresh run.

A graph run takes no handover; it waits for the other system as a signal. See
[`usage/handover`](https://github.com/gleam-dream/fabric/blob/main/examples/usage/src/usage/handover.gleam),
[ADR 0021](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0021-hand-a-call-over-by-policy-and-end-the-run.md),
[ADR 0026](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0026-lead-with-a-fresh-follow-on-run-after-a-handover.md)
and the decision it follows,
[ADR 0053 of gleam-dream/decisions](https://github.com/gleam-dream/decisions/blob/main/docs/adr/0053-a-follow-on-run-starts-fresh-from-the-world-as-it-is.md).

## Examples

The [usage examples](https://github.com/gleam-dream/fabric/blob/main/examples/usage/README.md) cover bounds, failure classification, waiting, budgets, reconciliation, and recovery. The [graph consumer](https://github.com/gleam-dream/fabric/blob/main/consumers/graph/README.md), [decision consumer](https://github.com/gleam-dream/fabric/blob/main/consumers/decision/README.md), [jobs consumer](https://github.com/gleam-dream/fabric/blob/main/consumers/jobs/README.md), and [writing consumer](https://github.com/gleam-dream/fabric/blob/main/consumers/writing/README.md) show larger applications. The [PostgreSQL adapter](https://github.com/gleam-dream/fabric/blob/main/integrations/fabric_postgres/README.md) documents database-backed leases and operations.

Generation settings are fixed on a model instance and supplied again when rebuilding a runtime. Fabric retains its own messages, tools, answer decoding, and correlation. This checked excerpt assumes imports from `fabric/agent`, `fabric/llm`, `fabric/policy`, `llm_wire/generation`, and `json/blueprint/codec`; `client` and `config` come from your provider setup.

<!-- prettier-ignore-start -->

<!-- snips: consumers/app/test/generation_settings_test.gleam#generation-settings -->
```gleam
let settings =
  generation.default()
  |> generation.with_max_tokens(128)
  |> generation.with_temperature(0.2)
let assert Ok(agent) =
  agent.build(fn() {
    agent.new(
      "configured",
      llm.configured_model(client, config, "fixture", settings),
      [],
      policy.always_allow(),
    )
    |> agent.with_answer(codec.int())
  })
```

<!-- prettier-ignore-end -->

The [design](https://github.com/gleam-dream/fabric/blob/main/docs/design/design-layer.pdf) defines supported contracts, limits, and unbuilt capabilities. [BENCHMARKS.md](https://github.com/gleam-dream/fabric/blob/main/docs/BENCHMARKS.md) records historical live-provider measurements and their limits; Fabric has no runtime benchmark harness. See [AGENTS.md](https://github.com/gleam-dream/fabric/blob/main/AGENTS.md) for development and validation commands.
