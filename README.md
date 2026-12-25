# Fabric

[![CI](https://github.com/gleam-dream/fabric/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/gleam-dream/fabric/actions/workflows/ci.yml)
[![fabric on Hex](https://img.shields.io/hexpm/v/fabric?label=Hex%3A%20fabric)](https://hex.pm/packages/fabric)
[![Gleam](https://img.shields.io/badge/Gleam-FFAFF3?logo=gleam&logoColor=000000)](https://gleam.run/)

Fabric runs bounded LLM agents and durable control graphs in Gleam on
Erlang/OTP. Typed tools and application policy govern every effect; recorded
outcomes support approval, cancellation and recovery across process loss. The
application provides models, domain operations, authorization and resource
supervision.

Fabric targets Erlang and requires Gleam 1.18 or later.

## What it gives you

- **Checked agents**: typed tools, typed final answers, and explicit limits on
  model attempts, concurrent tool bodies, timeouts and optional token or
  family budgets.
- **A policy gate**: the application allows, denies, asks for approval or
  hands a call over to another system; uncertain effects wait for
  reconciliation.
- **Durable runs**: a supervised store retains each run, so the application
  can inspect, reopen or recover it by a stable id.
- **Conditional graphs**: typed state with durable routes, signals, jobs,
  managed children and structured forks.
- **A model-managed view**: the model edits what it sees of a long transcript
  while the record stays whole.
- **A sandbox**: a virtual file system per run and a `lua` tool over it, whose
  code may call the run's reads.
- **Providers**: a model callback, or the `llm_wire` adapter with provider
  generation settings and prompt caching.

Fabric does not provide retrieval or vector storage, agent token streaming,
remote agent protocols, distributed Erlang or general workflow compensation.

## Packages

| Package                                                                                                     | Release                       | Gives                                      |
| ----------------------------------------------------------------------------------------------------------- | ----------------------------- | ------------------------------------------ |
| `fabric`                                                                                                    | Hex                           | the runtime                                |
| [`fabric_postgres`](https://github.com/gleam-dream/fabric/blob/main/integrations/fabric_postgres/README.md) | Git `fabric_postgres-v0.11.0` | a PostgreSQL store with leases             |
| [`fabric_sandbox`](https://github.com/gleam-dream/fabric/blob/main/integrations/fabric_sandbox/README.md)   | Git `fabric_sandbox-v0.4.0`   | the virtual file system and the `lua` tool |

```sh
gleam add fabric
```

The two integrations install from Git subdirectories pinned to their tags;
both require `fabric >= 0.12.0 and < 0.13.0`. Commit `gleam.toml` and
`manifest.toml` to keep the resolved versions.

## Start with an agent

A short-lived summarizer with an in-memory store. Pass a model made with
`fabric/llm.model(client, config, model_id)` and the application's started
HTTP Gun client, or your own `fabric/model.Model`.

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

The in-memory records disappear when the store stops; a service that needs
recovery supervises a persistent store and keeps each run id. A completed
answer does not prove every action succeeded: inspect `fabric.snapshot` before
treating it as business success.

## How it fits together

The application builds a checked `Agent` or `Graph` and starts runs in a
`Store`. The store retains run state and supervises runners; a handle only
addresses a run. Typed `Tool` and graph `Operation` boundaries classify
external results, and the application's `Policy` and approval verifiers decide
who may proceed.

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

- **Ownership.** The application starts and stops HTTP clients, database
  pools, verifiers and store supervision. Context and credentials stay live in
  the application and are never stored with runs.
- **Handles.** Dropping a handle does not cancel its run. `open` reads or
  commands a run; `recover` takes over only when its prior runner is gone. A
  sub-agent recovers through its family: `open` and `recover` refuse its own
  id with `fabric.SubAgentRun`, which names the root.
- **Uncertain effects.** A tool that may have reached an external system
  without a saved result is retained as uncertain and blocks dependent
  progress until reconciled. Declare replay only when repeating it is safe.
- **Durability.** The directory store survives a process or VM restart on one
  host but not power loss; use the PostgreSQL adapter or your own backend in
  production.
- **Bounds.** Model and tool timeouts are not a whole-run deadline; token and
  family budgets are opt-in. See
  [agent](https://github.com/gleam-dream/fabric/blob/main/src/fabric/agent.gleam)
  and [graph](https://github.com/gleam-dream/fabric/blob/main/src/fabric/graph.gleam).
- **Rolling upgrades.** Records carry a format version. Keep every node writing
  a version every node reads (`store.with_record_version`). The
  [migration guide](https://github.com/gleam-dream/fabric/blob/main/docs/MIGRATION.md)
  gives the version and the steps for each breaking release.

## Tools and codecs

Each run executes in its own runner process, and the BEAM copies a value whole
into each process it reaches, so Fabric never sends an agent: `agent.build`
keeps the function that makes the agent's spec, and each process that needs
the agent builds it there. Write that builder by the
[json_blueprint codec practice](https://github.com/gleam-dream/json_blueprint/blob/main/docs/CODEC-PRACTICE.md):

- Build the same agent every time from small values that are the same for
  every run: an HTTP client, settings, ids loaded once. Capture no built tool
  or codec.
- Make subjects, names and tables outside the builder and capture them.
- Make tool and answer codecs inside it. A run-time enum from values that
  differ per run makes a per-run agent, which you recover yourself.
- To use a run from another process, send its id and `open` it there.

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

/// The payee is a run-time enum of the desk's account ids. It is made before
/// the record, whose block runs again on each use of the codec.
fn transfer_codec(accounts: List(String)) -> Codec(Transfer) {
  let payee = codec.string_enum(payees(accounts))
  use <- codec.record
  use to <- codec.field("to", payee, get: fn(transfer: Transfer) { transfer.to })
  use lines <- codec.field(
    "lines",
    codec.list(of: line_codec()),
    get: fn(transfer: Transfer) { transfer.lines },
  )
  codec.build(fn(row) { Transfer(to: to(row), lines: lines(row)) })
}

fn payees(accounts: List(String)) -> List(#(String, String)) {
  list.map(accounts, fn(id) { #(id, id) })
}

fn line_codec() -> Codec(Line) {
  use <- codec.record
  use memo <- codec.field("memo", codec.string(), get: fn(line: Line) {
    line.memo
  })
  use cents <- codec.field("cents", codec.int(), get: fn(line: Line) {
    line.cents
  })
  codec.build(fn(row) { Line(memo: memo(row), cents: cents(row)) })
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
/// it. Run-time labels can repeat, which stops the program where the enum
/// is made, so they are checked where they arrive.
pub fn payer(
  model: Model,
  accounts: List(String),
) -> Result(Agent(Nil, String), String) {
  use _ <- result.try(
    codec.try_string_enum(payees(accounts))
    |> result.map_error(codec.describe_definition_error),
  )
  agent.build(fn() {
    agent.new("payer", model, [transfer_tool(accounts)], policy.always_allow())
  })
  |> result.map_error(agent.describe_config_errors)
}
```

<!-- prettier-ignore-end -->

### Tools that only read

Declare a tool that changes nothing with `tool.read` instead of `tool.bind`.
One run then reads one world: a call whose arguments decode to the same value
as an earlier successful call is answered from the record, and identical calls
in one turn run the body once. Policy and approval still apply to every call.
A tool that must see the source again each time, such as a job's status, stays
on `tool.bind`.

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

### Handing a call over

When a person or another system decides a call, possibly days later, the
policy answers `policy.HandOver(reason)`. The run ends at once as
`run.HandedOver` with the call's action and arguments; the tool never runs.
The application files the call by its action's text form and, once it is
decided, starts a fresh follow-on run built from the world as it is then.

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

For a short wait, `fabric.handover_history` and `input.continuation` continue
the handed-over conversation instead; see
[`usage/handover`](https://github.com/gleam-dream/fabric/blob/main/examples/usage/src/usage/handover.gleam),
[ADR 0021](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0021-hand-a-call-over-by-policy-and-end-the-run.md)
and [ADR 0026](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0026-lead-with-a-fresh-follow-on-run-after-a-handover.md).
A graph run waits for the other system as a signal instead.

## A view the model manages

`agent.with_view(spec, window)` lets the model edit what it sees of a long
transcript with four typed tools: elide, condense, recall and note. Each edit
is an action in the run's record, so the record stays complete and recovery
recomputes the view. Every request ends with a status line of turn, view size
and token totals. `fabric.generated_messages` hands the final view to a
follow-on run. A run recalls only from its own family by default, so a
follow-on run that starts a new root recalls what the earlier run elided only
when its agent's `agent.with_recall_scope` admits that run. See
[`usage/managed_view`](https://github.com/gleam-dream/fabric/blob/main/examples/usage/src/usage/managed_view.gleam)
and [ADR 0033](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0033-let-the-model-manage-its-view.md).

## The sandbox: a virtual file system and Lua

[`fabric_sandbox`](https://github.com/gleam-dream/fabric/blob/main/integrations/fabric_sandbox/README.md)
gives each run a workspace of files and one tool, `lua(source)`, that runs
Lua 5.3 over it with [Luerl](https://github.com/rvirding/luerl) on the BEAM.
There is no shell and no container: the code reaches nothing outside its Lua
state but the workspace, `print` and the reads the application lets it call.

<!-- prettier-ignore-start -->

<!-- snips: integrations/fabric_sandbox/test/fabric_sandbox/readme_example.gleam#setup -->
```gleam
import fabric/agent.{type Agent, type ConfigError}
import fabric/model.{type Model}
import fabric/policy
import fabric_sandbox.{type Sandbox}
import fabric_sandbox/persistence
import gleam/erlang/process
import gleam/otp/static_supervisor

pub fn start() -> Sandbox {
  let trees = process.new_name("trees")
  let sandbox =
    fabric_sandbox.new(process.new_name("sandbox"))
    |> fabric_sandbox.with_persistence(persistence.in_memory(trees))

  // The trees first, the sandbox after them: the sandbox saves into them.
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.RestForOne)
    |> static_supervisor.add(persistence.in_memory_supervised(trees))
    |> static_supervisor.add(fabric_sandbox.supervised(sandbox))
    |> static_supervisor.start
  sandbox
}

/// An agent whose one tool is `lua`. The builder captures the sandbox,
/// which is a name and settings, not a process.
pub fn analyst(
  sandbox: Sandbox,
  model: Model,
) -> Result(Agent(Nil, String), List(ConfigError)) {
  agent.build(fn() {
    agent.new(
      "analyst",
      model,
      [fabric_sandbox.tool(sandbox)],
      policy.always_allow(),
    )
  })
}
```

<!-- prettier-ignore-end -->

**The file system.** `fs.read`, `fs.write`, `fs.delete`, `fs.list` and
`fs.exists` work on paths relative to the run's workspace. When a `lua` call
ends, the sandbox saves the tree it left and the result names that tree; the
save is per call, not per `fs` operation, and a save the persistence refuses
is noted in the result as not saved. A sub-agent starts from a copy of its parent's
tree and writes only its own copy, so sub-agents running at once never see
each other's writes; the parent reads their final trees with `fs.read_tree`
and `fs.list_tree`. A rerun after a crash starts from the tree its action
started from, so the workspace sees each action once. Trees outlive the
sandbox process only through its persistence port (`persistence.in_memory`
for tests and single-node work, or your own).

**Lua tools.** Code may call the run's reads, the `tool.read` tools the
application allows from code (`tool.callable_from`, `Both` by default):
`tools.<name>{...}` calls one and `tools.all{...}` calls several at once.
Each call passes the agent's policy and is recorded as an action nested under
the `lua` call. Values cross as JSON, and `json.decode` and `json.encode` run
natively outside Lua. A tool callable only from code (`tool.Code`) is never
declared to the model, so its results reach the model only through what the
code prints. The example below assumes the agent also declares a
`balance` read, such as the one in [Tools that only read](#tools-that-only-read),
beside the sandbox's tool.

```lua
local totals = {}
for _, path in ipairs(fs.list("orders/")) do
  for line in fs.read(path):gmatch("[^\n]+") do
    local order = json.decode(line)
    totals[order.region] = (totals[order.region] or 0) + order.cents
  end
end
fs.write("notes/totals.json", json.encode(totals))
print("north", totals.north, "balance", tools.balance{account = "A-4127"})
```

**Bounds.** Each call is bounded in printed output (16 KiB; the rest goes to
`.sandbox/output.txt` up to the workspace's file limit, or is dropped with a
note when the workspace has no room), time (10 seconds, not counting waits on reads) and
heap (400 MB), and each workspace in file size, file count and total bytes;
every bound has a setter. The [sandbox README](https://github.com/gleam-dream/fabric/blob/main/integrations/fabric_sandbox/README.md)
covers memory sizing, persistence, release and Luerl's gaps.

## Prompt caching

Every request marks where its stable prefixes end: after the tools and system
prompt, at a view's newest condensation, and at the latest exchange. Anthropic
caches up to each mark for five minutes; OpenAI and Google cache by their own
rules. `agent.with_prompt_cache(spec, Some(model.OneHour))` keeps a prefix for
an hour, and `agent.with_prompt_cache(spec, None)` sends no marks. Pass `None`
for an agent on Anthropic whose model edits its view often: each edit writes
the cache again from the edited message on. `run.TokenUsage` reports cache
reads and writes ([ADR 0043](https://github.com/gleam-dream/fabric/blob/main/docs/adr/0043-mark-where-the-cached-prefix-ends.md)).

## Benchmarks

![Fabric benchmark results: on the large refund desk, Fabric, with raised llm_wire limits, and Claude Code each finished 3 of 3 runs with code and 0 of 3 without; Fabric's code arm cost $0.016 a run against $0.030. On Gemini, code arms cost $0.45 against $3.35 for the view and $5.53 for compaction.](https://raw.githubusercontent.com/gleam-dream/fabric/main/docs/images/benchmark-poster.svg)

[`bench/`](https://github.com/gleam-dream/fabric/tree/main/bench) runs generated
tasks with automatic checks through five context arms: the full transcript,
application compaction, the model-managed view, and the view with the sandbox,
where the model or only code calls the reads. The gate replays recorded runs
offline; live runs are explicit commands.

- **Code over the evidence decides long tasks.** On the large refund desk
  (claude-haiku-5-5, 251k tokens of evidence, 120 writes due), no run without
  code finished, in Fabric or in Claude Code. With code Claude Code finished 3 of 3,
  and so did Fabric's Lua arm once llm_wire's limits were raised; at the
  default limits it finished 1 of 3, the other two stopping when the model
  batched 65 tool calls into one reply. With the raised limits Fabric sent
  241k input tokens to Claude Code's 657k and cost $0.016 a run to $0.030,
  with a weaker toolbox than Python and Unix.
- **Code is the cheap arm.** On Gemini, over four tasks and three rounds, the
  code arms cost $0.45 and $0.46 in all against $3.35 for the view and $5.53
  for compaction; the full transcript failed every long task on the window.
- **Beside Freehand.** [Freehand](https://arxiv.org/abs/2612.02442) gives the
  model a shell and its transcript as a file, and measured threshold
  compaction at 7 to 19 percent more cost than self-management. Fabric's view
  cost 43% and 38% less than its compaction arm on the two long Gemini tasks,
  but that arm clears results rather than summarising, so the figures are not
  comparable.
- **Caching and the view pull apart on Anthropic.** A view edit rewrites the
  cached prefix, so the view arm's input cost came to 1.03 of uncached against
  0.50 and 0.56 in the code arms.

These are dated observations on one model per comparison and three rounds,
not thresholds. [BENCHMARKS.md](https://github.com/gleam-dream/fabric/blob/main/docs/BENCHMARKS.md)
holds the method, every table, the raw data and the commands to rerun them.

## Examples and further reading

- [Usage examples](https://github.com/gleam-dream/fabric/blob/main/examples/usage/README.md):
  bounds, failure classification, waiting, budgets, reconciliation, recovery,
  the managed view and handovers.
- Consumers: [graph](https://github.com/gleam-dream/fabric/blob/main/consumers/graph/README.md),
  [decision](https://github.com/gleam-dream/fabric/blob/main/consumers/decision/README.md),
  [jobs](https://github.com/gleam-dream/fabric/blob/main/consumers/jobs/README.md)
  and [writing](https://github.com/gleam-dream/fabric/blob/main/consumers/writing/README.md).
  Saga, Relay and Hellhound integrations are application recipes shown there.
- The [tested payment desk](https://github.com/gleam-dream/fabric/blob/main/test/fabric/readme_example.gleam):
  an approval-gated external action that waits for review or reconciliation.
- Generation settings for a provider model, fixed on the model instance:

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

The [design](https://github.com/gleam-dream/fabric/blob/main/docs/design/design-layer.pdf)
defines the supported contracts, limits and unbuilt capabilities, and
[`docs/adr/`](https://github.com/gleam-dream/fabric/tree/main/docs/adr) records
why. [AGENTS.md](https://github.com/gleam-dream/fabric/blob/main/AGENTS.md)
lists the development and validation commands.
