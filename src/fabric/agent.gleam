//// Pure agent configuration.
////
//// A `Spec` describes an agent: its name, model, tools, policy, its final
//// answer, and the bounds of its runs, set with the `with_*` functions.
//// `build` takes a function that makes the spec, checks it once and
//// reports every problem at once; only it makes the `Agent` that
//// `fabric.start`, `fabric.open` and `fabric.recover` take, so a run never
//// starts under an invalid agent. Building starts nothing.
////
//// ```gleam
//// let assert Ok(desk) =
////   agent.build(fn() {
////     agent.new("desk", model(), [refund_tool()], policy)
////     |> agent.with_answer(resolution_codec())
////     |> agent.with_max_turns(6)
////     |> agent.with_approval_expiry(run.After(duration.hours(24)))
////     |> agent.with_approvers(desk_approvers)  // who may answer approvals
////   })
//// ```
////
//// ## Codecs, processes and the builder
////
//// Every run executes in its own runner process, its tool bodies and model
//// calls in tasks of that runner, and a value sent to another process on
//// the BEAM is copied whole. An agent holds every tool's input and output
//// codec, its answer codec, its policy and its sub-agents, so Fabric never
//// sends it: the `Agent` that `build` returns keeps only the function
//// that makes the spec, and a process that needs the agent builds it
//// there. The caller builds it once per `fabric.start`, `open` or
//// `recover`; each runner once, before it writes anything, and its live
//// commands reuse that build; a process that settles a late result or
//// cancels a child once more. A tool's task receives that one tool with
//// its codecs, never the agent. A build costs a fraction of a millisecond
//// for an agent of a dozen tools.
////
//// The builder must build the same agent every time. Another name or
//// version is refused (`fabric.AgentUnbuildable`) before anything is
//// stored, but `open`, `recover` and the sweeper check only the name and
//// version, so they cannot tell a builder that captured other values:
////
//// - Capture small values that are the same for every run of the agent
////   (an HTTP client, settings, ids the application loads once), never a
////   codec or a tool already built. A sub-agent made with `build`
////   is small: build it once outside and capture it.
//// - Make subjects, names and tables outside the builder and capture
////   them: one made inside is made again in every process that builds the
////   agent, and messages to it go nowhere useful.
//// - A capture that differs per run (a run-time enum of the run's own
////   accounts, say) makes a different agent per run. Re-derive it for
////   `open` and `recover` from what the run stored, and recover such runs
////   yourself: `sweeper.agent` registers one agent per name and version.
////
//// A `fabric.Run` handle holds the agent built: send its id to another
//// process and `open` the run there, rather than the handle.
////
//// Tool and answer codecs follow the json_blueprint codec practice
//// (<https://github.com/gleam-dream/json_blueprint/blob/main/docs/CODEC-PRACTICE.md>,
//// which needs json_blueprint 2.2.0 or later). Fabric's part of it:
////
//// - Make tool and answer codecs inside the builder, by the guide's rules
////   for child codecs and run-time enums.
//// - Do not hand a built agent, tool or codec to other processes yourself
////   (in an actor's state sent per request, say): hand the builder.
////
//// Every wait is bounded by default:
////
//// | Bound | Default | Setter |
//// | --- | --- | --- |
//// | model attempts per run | 8 | `with_max_turns` |
//// | tool bodies at once | 4 | `with_max_concurrency` |
//// | tokens per run | none (opt-in) | `with_token_budget` |
//// | sub-agent runs per run | 4 | `with_max_children` |
//// | sub-agent nesting | 1 level | `with_max_depth` |
//// | policy decision | 5 s | `with_policy_timeout` |
//// | first model retry delay | 200 ms, doubling up to 64 times | `with_model_retry_delay` |
//// | command waiting for the runner | 5 s | `with_command_timeout` |
//// | model call | 600 s | `with_model_timeout` |
//// | tool body | 60 s | `with_tool_timeout`, `tool.with_timeout` |
//// | tool result | 1 MiB | `with_max_result_bytes` |
//// | approval request | 7 days | `with_approval_expiry` |
//// | final answers a typed answer may take | 2 (one corrective turn) | `with_answer_attempts` |
//// | family budget | none (opt-in) | `with_family_budget` |
////
//// A timeout that may be unbounded is a `run.Timeout`: `run.Infinity` must
//// be asked for.
////
//// An agent's final answer is its model's text (`Spec(context, String)`)
//// until `with_answer` gives it a codec: the model is then asked for that
//// schema, and a run completes with the decoded value
//// (`run.Completed(answer)`). An answer that does not decode gets one
//// corrective turn by default (`with_answer_attempts`); the run ends with
//// `run.AnswerInvalid` when that answer does not decode either.

import fabric/approvers.{type Approvers}
import fabric/budget
import fabric/internal/answer.{type Answer} as answers
import fabric/internal/answerer
import fabric/internal/checked_agent.{type Admitted, Admitted}
import fabric/internal/limit as bounds
import fabric/internal/registry
import fabric/internal/tool as core_tool
import fabric/internal/view as view_core
import fabric/model.{type Model}
import fabric/policy.{type Policy}
import fabric/run.{
  type DefinitionId, type RunId, type Timeout, After, DefinitionId, Infinity,
}
import fabric/tool.{type Tool}
import fabric/view
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import json/blueprint/codec.{type Codec}

/// An agent's description, checked by `build`. `answer` is the type of its
/// final answer: `String` until `with_answer`.
pub opaque type Spec(context, answer) {
  Spec(
    identity: DefinitionId,
    model: Model,
    tools: List(Tool(context)),
    policy: Policy(context),
    system_prompt: Option(String),
    /// The sub-agent each delegation starts, by delegation name.
    children: List(#(String, checked_agent.Admitted(context))),
    answer: Answer(answer),
    answer_attempts: Int,
    max_turns: Int,
    max_concurrency: Int,
    token_budget: Option(Int),
    max_children: Int,
    max_depth: Int,
    policy_timeout: Duration,
    model_retry_delay: Duration,
    command_timeout: Duration,
    model_timeout: Timeout,
    tool_timeout: Timeout,
    max_result_bytes: Int,
    approval_expiry: Timeout,
    family_budget: Option(budget.Limits),
    approvers: Option(answerer.Answerer),
    /// The model's window, in tokens, for a model-managed view.
    view_window: Option(Int),
    status_line: Option(fn(view.Meter) -> String),
    recall_scope: Option(fn(context, RunId) -> Bool),
    /// How long a provider caches the request's stable prefixes; `None`:
    /// no cache marks.
    prompt_cache: Option(model.CacheTtl),
  )
}

/// A checked agent whose runs end with an `answer`. Only `build` makes one.
pub type Agent(context, answer) =
  checked_agent.Agent(context, answer)

/// Why `build` refused a spec. This union may grow: match the variants you
/// handle and keep a catch-all, or use `describe_config_error`.
pub type ConfigError {
  DuplicateToolName(String)
  /// Providers accept tool names matching `^[a-zA-Z0-9_-]{1,64}$`.
  InvalidToolName(String)
  /// The tool's input codec has no JSON Schema to declare to the model.
  ToolSchemaUnavailable(String)
  /// A tool callable only from code (`tool.callable_from(tool, tool.Code)`)
  /// is not a read: only reads may be called from code.
  CodeOnlyToolNotRead(String)
  /// The read `read`, callable from code, has a name that the code `tool`
  /// runs keeps for itself (`tool.reserving_read_names`).
  ReservedReadName(read: String, tool: String)
  /// The answer codec (`with_answer`) has no JSON Schema to give the model.
  AnswerSchemaUnavailable
  /// A status line (`with_status_line`) is set without a view
  /// (`with_view`): the status line is part of the view.
  StatusLineWithoutView
  /// A recall scope (`with_recall_scope`) is set without a view
  /// (`with_view`): only a view recalls.
  RecallScopeWithoutView
  /// The name is empty or the version is not positive.
  InvalidIdentity(name: String, version: Int)
  /// A bound is outside `minimum..maximum` (both included). Durations are
  /// in milliseconds.
  InvalidLimit(limit: Limit, value: Int, minimum: Int, maximum: Int)
  /// A bound one tool sets for itself (`tool.bind_settling`,
  /// `tool.with_timeout`, `tool.with_replay`) is outside
  /// `minimum..maximum`.
  InvalidToolLimit(
    tool: String,
    limit: Limit,
    value: Int,
    minimum: Int,
    maximum: Int,
  )
}

/// A bound `build` checks, named after its setter. This union may grow.
pub type Limit {
  MaxTurns
  MaxConcurrency
  TokenBudget
  /// At most 999: with the depth limit, every child run id (the parent's
  /// id, `-`, and a sequence number) fits the 128 characters of a run id.
  MaxChildren
  /// At most 16.
  MaxDepth
  /// At most 2^32 - 1 ms, the longest timer the runtime can set, like
  /// every timeout below.
  PolicyTimeout
  /// At most (2^32 - 1) / 64 ms, so that the longest delay still fits a
  /// timer.
  ModelRetryDelay
  CommandTimeout
  ModelTimeout
  ToolTimeout
  MaxResultBytes
  ApprovalExpiry
  /// `budget.limits(work:)`.
  FamilyWork
  /// `budget.with_children`.
  FamilyChildren
  /// `budget.with_depth`, at most 63.
  FamilyDepth
  /// `tool.bind_settling`'s `settle_within`.
  SettleWithin
  /// `tool.with_replay`'s attempts, at most 100.
  ReplayAttempts
  /// `with_answer_attempts`, at most 100.
  AnswerAttempts
  /// `with_view`'s window, in tokens.
  ViewWindow
}

const max_children_limit = 999

const max_depth_limit = 16

const max_answer_attempts = 100

const longest_timer = bounds.longest_timer

const largest = bounds.largest

/// How many times the first model retry delay is doubled, at most (64
/// times the first delay).
const retry_delay_factor = 64

/// An agent named `name`, with the given model, tools, and policy, version
/// 1 and the default bounds (see the module documentation). A stored run
/// records the name and version it started with and continues only under
/// the same pair. The policy is required: there is no implicit allow
/// (`policy.always_allow()` is the explicit one).
pub fn new(
  name: String,
  model: Model,
  tools: List(Tool(context)),
  policy: Policy(context),
) -> Spec(context, String) {
  Spec(
    identity: DefinitionId(name, 1),
    model:,
    tools:,
    policy:,
    system_prompt: None,
    children: [],
    answer: answers.text(),
    answer_attempts: 2,
    max_turns: 8,
    max_concurrency: 4,
    token_budget: None,
    max_children: 4,
    max_depth: 1,
    policy_timeout: duration.seconds(5),
    model_retry_delay: duration.milliseconds(200),
    command_timeout: duration.seconds(5),
    model_timeout: After(duration.seconds(600)),
    tool_timeout: After(duration.seconds(60)),
    max_result_bytes: 1_048_576,
    approval_expiry: After(duration.hours(7 * 24)),
    family_budget: None,
    approvers: None,
    view_window: None,
    status_line: None,
    recall_scope: None,
    prompt_cache: Some(model.FiveMinutes),
  )
}

/// Changes the version a run records. Change it when a change to the agent
/// must not continue older runs.
pub fn with_version(
  spec: Spec(context, answer),
  version: Int,
) -> Spec(context, answer) {
  Spec(..spec, identity: DefinitionId(spec.identity.name, version))
}

pub fn with_system_prompt(
  spec: Spec(context, answer),
  text: String,
) -> Spec(context, answer) {
  Spec(..spec, system_prompt: Some(text))
}

/// Model attempts per run, counting the first request and every retry.
/// Default 8.
pub fn with_max_turns(
  spec: Spec(context, answer),
  turns: Int,
) -> Spec(context, answer) {
  Spec(..spec, max_turns: turns)
}

/// Tool bodies of one run that execute at the same time. Default 4.
pub fn with_max_concurrency(
  spec: Spec(context, answer),
  tools: Int,
) -> Spec(context, answer) {
  Spec(..spec, max_concurrency: tools)
}

/// Input plus output tokens per run, as the provider reports them, also for a
/// model call that then failed. A failed call that reported none counts none
/// and may be tried again. A reply without usage stops the run with
/// `run.BudgetUnverifiable`, which is why there is no default.
pub fn with_token_budget(
  spec: Spec(context, answer),
  tokens: Int,
) -> Spec(context, answer) {
  Spec(..spec, token_budget: Some(tokens))
}

/// Sub-agent runs one run starts, at most 999. A delegation beyond it is
/// refused before the policy, and the model sees why. Default 4.
pub fn with_max_children(
  spec: Spec(context, answer),
  children: Int,
) -> Spec(context, answer) {
  Spec(..spec, max_children: children)
}

/// Levels of sub-agents below a run of this agent, at most 16 (1: its
/// children may not delegate in turn). A child is bounded by its own
/// setting and by what its parent has left. Default 1.
pub fn with_max_depth(
  spec: Spec(context, answer),
  levels: Int,
) -> Spec(context, answer) {
  Spec(..spec, max_depth: levels)
}

/// How long one policy decision may take. A policy that gives no decision
/// in time has failed: the run stops closed. The policy runs in its own
/// process. Default 5 s.
pub fn with_policy_timeout(
  spec: Spec(context, answer),
  timeout: Duration,
) -> Spec(context, answer) {
  Spec(..spec, policy_timeout: timeout)
}

/// The wait before the first retry of a retryable model failure. The delay
/// doubles with each consecutive retryable failure, up to 64 times this
/// value; a provider's own delay (`model.retry_after`) is waited when it is
/// longer, up to 10 minutes. Every attempt still counts against the turn
/// limit, and a cancelled run does not wait. Default 200 ms.
pub fn with_model_retry_delay(
  spec: Spec(context, answer),
  delay: Duration,
) -> Spec(context, answer) {
  Spec(..spec, model_retry_delay: delay)
}

/// How long a command (`approve`, `reject`, `cancel`, `reconcile`) waits
/// for the run's live runner to take it. A runner busy for longer (for
/// example held by a synchronous telemetry handler) refuses the command
/// with `fabric.RunnerBusy`, and never applies it later. Default 5 s.
pub fn with_command_timeout(
  spec: Spec(context, answer),
  timeout: Duration,
) -> Spec(context, answer) {
  Spec(..spec, command_timeout: timeout)
}

/// How long one model call may take, from the moment it is issued (a
/// retry's delay is not counted). The model learns it from its request
/// (`model.Request.timeout`), and `fabric/llm` ends its call by then and
/// reports the tokens the provider had counted. A model that has not returned
/// a second later is stopped, and its tokens are not known. Either way the
/// call is a `model.TimedOut` error, retried like any other and spending a
/// turn. Default 600 s, which is also llm_wire's bound of a whole call.
/// `run.Infinity` gives a model no limit.
pub fn with_model_timeout(
  spec: Spec(context, answer),
  timeout: Timeout,
) -> Spec(context, answer) {
  Spec(..spec, model_timeout: timeout)
}

/// How long one tool body may run once it has started. A body still
/// running then is stopped and its action becomes an uncertain effect (it
/// may have acted), which the run waits to have reconciled, unless the tool
/// is replayable (`tool.with_replay`); a tool bound with
/// `tool.bind_settling` may still settle it. `tool.with_timeout` overrides
/// it for one tool. Sub-agent runs are bounded by their own limits instead.
/// Default 60 s; `run.Infinity` leaves tool bodies unbounded.
pub fn with_tool_timeout(
  spec: Spec(context, answer),
  timeout: Timeout,
) -> Spec(context, answer) {
  Spec(..spec, tool_timeout: timeout)
}

/// The largest tool result, in bytes of its encoded content, that a run
/// keeps: a result is stored and sent to the model on every later turn. A
/// larger result stops the run with `run.OutputEncodingFailed`, naming this
/// limit; the tool's effect has happened. Default 1 MiB.
pub fn with_max_result_bytes(
  spec: Spec(context, answer),
  bytes: Int,
) -> Spec(context, answer) {
  Spec(..spec, max_result_bytes: bytes)
}

/// How long an approval request this agent issues waits for an answer. Its
/// deadline is stored with the request (`run.PendingApproval.expires`).
/// After it the request expires: the action is rejected as `run.Expired`,
/// the model sees that its approval expired, and the run goes on. A late
/// `fabric.approve` or `fabric.reject` is refused with
/// `fabric.ApprovalExpired`.
///
/// An expired request is rejected by whoever touches the run next:
/// `fabric.await`, an answer, `fabric.recover`, or on a leased store the
/// sweeper (`fabric/sweeper`), which finds it when it is due. Deadlines are
/// set and judged by the store's clock (`store.now`), so every node judges
/// them alike. Default 7 days;
/// `run.Infinity` never expires. Requests stored without a deadline never
/// expire.
///
/// An action that another system decides, so that the run must not go on
/// whatever happens to an approval, is handed over instead
/// (`policy.HandOver`): the run ends at once and has no request to expire.
pub fn with_approval_expiry(
  spec: Spec(context, answer),
  expiry: Timeout,
) -> Spec(context, answer) {
  Spec(..spec, approval_expiry: expiry)
}

/// Who may answer this agent's approval requests: `fabric.approve` and
/// `fabric.reject` take a proof from `approvers.check` with these
/// approvers, checked for that very request (see `fabric/approvers`),
/// and refuse any other. An agent without approvers
/// refuses every answer (`approvers.NoApprovers`): its policy may never
/// require an approval, or its requests wait until they expire. A
/// sub-agent without approvers of its own takes its parent's.
///
/// The approvers are not stored: a run opened or recovered with another
/// agent value is answered with that value's approvers.
pub fn with_approvers(
  spec: Spec(context, answer),
  approvers: Approvers(credential),
) -> Spec(context, answer) {
  Spec(..spec, approvers: Some(answerer.from(approvers)))
}

/// One budget shared by a root run of this agent and all the runs it
/// delegates to (see `fabric/budget`), stored with the root. Failed or
/// uncertain reservations keep their charge. It complements the agent's
/// own turn, token and delegation limits, and applies only when this agent
/// starts a root run: a sub-agent shares its root's. The store must write
/// agent records of version 7 or later (`fabric.FamilyBudgetUnsupported`).
pub fn with_family_budget(
  spec: Spec(context, answer),
  limits: budget.Limits,
) -> Spec(context, answer) {
  Spec(..spec, family_budget: Some(limits))
}

/// Gives the agent a typed final answer. The model is asked for
/// `answer`'s JSON Schema (`model.Request.answer`, which `fabric/llm` sends
/// as the provider's structured output format), and Fabric decodes the
/// model's final text with `answer` before it commits the run's end: a run
/// completes with the decoded value (`run.Completed(value)`). A text that
/// does not decode gets a corrective turn (`with_answer_attempts`, one by
/// default), and the run ends with `run.AnswerInvalid(raw:, reason:)` when
/// the last attempt does not decode either. The run stores the text, so the
/// stored record is the same as for a plain agent.
///
/// Any codec with a schema works, a record, a `codec.union`, a list or a
/// scalar: `fabric/llm` wraps an answer whose schema has no object root as
/// `{"answer": ..}` for the provider and unwraps the reply, so the run
/// stores the answer's own JSON. llm_wire's structured output does not
/// take a `codec.union` yet, so through `fabric/llm` such an answer fails
/// the turn as `model.InvalidRequest`; a model built with `model.new`
/// answers it directly. `build` refuses a codec without a schema
/// (`AnswerSchemaUnavailable`).
pub fn with_answer(
  spec: Spec(context, String),
  answer: Codec(answer),
) -> Spec(context, answer) {
  Spec(
    identity: spec.identity,
    model: spec.model,
    tools: spec.tools,
    policy: spec.policy,
    system_prompt: spec.system_prompt,
    children: spec.children,
    answer: answers.typed(answer),
    answer_attempts: spec.answer_attempts,
    max_turns: spec.max_turns,
    max_concurrency: spec.max_concurrency,
    token_budget: spec.token_budget,
    max_children: spec.max_children,
    max_depth: spec.max_depth,
    policy_timeout: spec.policy_timeout,
    model_retry_delay: spec.model_retry_delay,
    command_timeout: spec.command_timeout,
    model_timeout: spec.model_timeout,
    tool_timeout: spec.tool_timeout,
    max_result_bytes: spec.max_result_bytes,
    approval_expiry: spec.approval_expiry,
    family_budget: spec.family_budget,
    approvers: spec.approvers,
    view_window: spec.view_window,
    status_line: spec.status_line,
    recall_scope: spec.recall_scope,
    prompt_cache: spec.prompt_cache,
  )
}

/// How many final answers a run asks the model for, in all, before it
/// gives up on a typed answer (`with_answer`). When the model's final text
/// does not decode, the run does not end at once: the text stays in the
/// transcript, and the model gets one more turn with a message that says
/// why the answer was refused and repeats the answer's JSON Schema. That
/// turn is a model attempt like any other: it counts against
/// `with_max_turns` and `with_token_budget`, and it is stored, so a
/// recovered run goes on with it. The run ends with
/// `run.AnswerInvalid(raw:, reason:)`, for the last answer, when the
/// attempts or the budget run out.
///
/// Default 2 (one corrective turn); 1 ends the run on the first refused
/// answer. `build` refuses fewer than 1 or more than 100
/// (`InvalidLimit(AnswerAttempts, ..)`). A plain agent's answer is its text
/// and is never refused.
pub fn with_answer_attempts(
  spec: Spec(context, answer),
  attempts: Int,
) -> Spec(context, answer) {
  Spec(..spec, answer_attempts: attempts)
}

/// Gives the model a view of its transcript that it manages, instead of the
/// whole transcript, within a model window of `window` tokens (see
/// `fabric/view`). The model is offered four view tools beside the agent's
/// own (`view.elide_tool`, `view.condense_tool`, `view.recall_tool`,
/// `view.note_tool`); a tool of the agent's own with one of those names is
/// refused as `DuplicateToolName`. A view edit passes the policy like any
/// tool call, so a policy that denies or asks approval for unknown tools
/// does so for these too, and each reply that edits the view costs a model
/// turn of `with_max_turns`. An allowed edit is settled at once and never
/// runs a task. The record keeps every message whatever the view shows, and
/// a recovered run derives the same view from it.
///
/// When the view would exceed `window`, Fabric elides the newest results,
/// with a stub that says so, until it fits. Those elisions are recorded:
/// a result Fabric elided stays elided until the model recalls it. When
/// eliding every result is not enough, the run ends with
/// `run.Failed(run.ModelFailed(error))` of kind `model.Rejected`, as when a
/// provider refuses an oversized request, without calling the model.
///
/// `window` bounds the input Fabric sends: the system prompt, the tool
/// declarations and the view, with the status lines it keeps. It reserves
/// nothing for the reply or for the status line of the request being sent,
/// so set it below the provider's context window by at least the output
/// cap (`model.Request` `max_output_tokens`) and a status line. Sizes are
/// estimates: a quarter of a token per byte of text, and about 0.4 a byte
/// of the provider replay data a reply carries (thought signatures, say),
/// so leave headroom for that too.
///
/// Every request then ends with a status line (`with_status_line`,
/// `view.default_status_line` otherwise). `build` refuses a window below 1
/// (`InvalidLimit(ViewWindow, ..)`).
pub fn with_view(
  spec: Spec(context, answer),
  window: Int,
) -> Spec(context, answer) {
  Spec(..spec, view_window: Some(window))
}

/// Which earlier runs an agent with a view (`with_view`) may recall from:
/// `scope(context, run)` says whether this run, with its context, may read
/// the record of `run`. History carried over from another run's view
/// (`fabric.generated_messages`) names the runs whose records keep its
/// elided and condensed content, and a recall of such content reads that
/// record through the store, with the store's access to every run.
///
/// Without a scope, a run recalls only from runs of its own family: those
/// with the same root run (`run.Snapshot` `root`), so a conversation that
/// continues as a new root run needs a scope to recall from the runs before
/// it. A recall outside the scope is answered, and recorded, as content
/// that is not available, whether or not the store holds that run, so the
/// answer says nothing about other runs. The scope runs in the recall's
/// task; one that crashes fails the recall, which the model sees. `build`
/// refuses a scope without a view (`RecallScopeWithoutView`).
pub fn with_recall_scope(
  spec: Spec(context, answer),
  scope: fn(context, RunId) -> Bool,
) -> Spec(context, answer) {
  Spec(..spec, recall_scope: Some(scope))
}

/// Formats the status line of each request of an agent with a view
/// (`with_view`), from the run's `view.Meter`: a message of its own
/// (`model.StatusLine`, sent as a user message) after the view, so that
/// every message before it stays the same from one request to the next.
/// The reply records the line as sent, right before its assistant message,
/// and later requests repeat it with its exchange: condensing the exchange
/// drops it, eliding results keeps it. A failed call records no line, and
/// its retry formats a new line. `fabric.generated_messages`, the final
/// view and imported history leave the lines out. A store writing a record
/// version before 12 (`store.with_record_version`) sends the line
/// unrecorded. A formatter that returns `""` appends and records nothing. One that crashes fails the model call as a
/// crashing model does (`model.Crashed`, not retried). `build` refuses a
/// status line without a view (`StatusLineWithoutView`).
pub fn with_status_line(
  spec: Spec(context, answer),
  format: fn(view.Meter) -> String,
) -> Spec(context, answer) {
  Spec(..spec, status_line: Some(format))
}

/// Sets how long the provider caches the stable prefixes of each request:
/// `Some(ttl)` for `ttl`, or `None` to send no cache marks, so a provider
/// that caches only up to a mark caches nothing of this agent's requests.
/// The default is `Some(model.FiveMinutes)`. Fabric marks where they end
/// (`model.Request` `cache_breakpoints`): after the tools and the system
/// prompt; for an agent with a view (`with_view`), at the end of the
/// exchange that holds the view's newest condensation; and at the end of
/// the latest exchange, unless the view elided or condensed it, since the
/// next request would not repeat this one up to there. Anthropic caches
/// only up to such a mark; OpenAI and Google cache by their own rules and
/// ignore the marks.
///
/// A cache write costs more than uncached input (on Anthropic 1.25 times
/// for five minutes, twice for an hour), and a read costs a fraction of it,
/// so a mark pays off when the next request comes within `ttl`. Choose
/// `model.OneHour` for an agent whose turns are further apart, such as one
/// that waits on people, and `None` for one whose requests are rarely
/// repeated. Pass `None` too for an agent on Anthropic whose model edits
/// its view often: an edit changes the request from the edited message
/// onward, so the next request writes the cache again instead of reading
/// it. In Fabric's benchmark on Anthropic (docs/BENCHMARKS.md), the view
/// arm's input cost came to 1.03 times its uncached price, against 0.50
/// and 0.56 in the code arms.
pub fn with_prompt_cache(
  spec: Spec(context, answer),
  ttl: Option(model.CacheTtl),
) -> Spec(context, answer) {
  Spec(..spec, prompt_cache: ttl)
}

/// Lets the model delegate to a sub-agent: a call to `definition` (declared
/// to the model like any tool) starts a run of `child` in the same store,
/// with `prompt(input)` as its prompt, once the policy allows it. The
/// policy sees `policy.StartAgent` as the action's target, and may require
/// an approval like for any tool; no child run exists before it is
/// allowed. The child is its own run with its own limits and policy, and
/// shares this agent's context type and store. It starts with the context
/// its start was allowed with: this run's, or for an approved start, the
/// context the answer was checked with. Its approvals are this
/// run's pending approvals (their references name the child run), and
/// cancelling this run cancels it.
///
/// The child's answer is the call's output: `definition`'s output type is
/// the child's answer type (`with_answer`, or `String` for a plain child),
/// and its output codec encodes the result the model sees. A child that
/// ended otherwise (its answer invalid, refused, cancelled, out of budget,
/// failed) is a definite failure that names how it ended. A child that
/// ended with effects of unknown status (for example cancelled while a
/// tool ran) makes the call an uncertain effect however it ended.
pub fn with_sub_agent(
  spec: Spec(context, answer),
  definition: tool.Definition(input, output),
  to child: Agent(context, output),
  prompt prompt: fn(input) -> String,
) -> Spec(context, answer) {
  // Built once, here: a child kept as its builder builds on every read.
  let child = checked_agent.built(child)
  let child_answer = checked_agent.answer(child)
  let child = checked_agent.admitted(child)
  let delegation =
    core_tool.delegation(definition, child.identity, prompt, output: fn(raw) {
      answers.decode(child_answer, raw)
    })
  Spec(
    ..spec,
    tools: list.append(spec.tools, [delegation]),
    children: list.append(spec.children, [#(core_tool.name(delegation), child)]),
  )
}

/// Checks the spec `spec` makes, reports every problem at once, and
/// returns an agent that keeps `spec` rather than what it built: every process that needs the agent (the caller of
/// `fabric.start`, the run's runner, a sub-agent's runner) calls `spec`
/// and builds it there, so a built agent and its codecs are never copied
/// between processes (see the module documentation).
///
/// `spec` must build the same agent every time, from small data it
/// captures (see the module documentation): one that fails or builds
/// another name or version is refused, as `fabric.AgentUnbuildable`,
/// before anything is stored. A sub-agent (`with_sub_agent`) is built with
/// its parent, inside `spec`; one made with `build` is small, so make
/// it once outside `spec` and capture it.
pub fn build(
  spec: fn() -> Spec(context, answer),
) -> Result(Agent(context, answer), List(ConfigError)) {
  let first = spec()
  use admitted <- result.map(admit(first))
  checked_agent.deferred(checked_agent.facts_of(admitted), fn() {
    rebuild(spec)
  })
}

/// The agent `spec` makes, built again in the process that needs it. It
/// was valid when `build` checked it; one that is not now breaks the
/// builder's contract.
fn rebuild(
  spec: fn() -> Spec(context, answer),
) -> Result(#(Admitted(context), Answer(answer)), String) {
  let spec = spec()
  case admit(spec) {
    Ok(admitted) -> Ok(#(admitted, spec.answer))
    Error(errors) ->
      Error(
        "the agent's builder (agent.build) built an invalid agent: "
        <> describe_config_errors(errors),
      )
  }
}

/// One line naming the problem and the setter that changes it.
pub fn describe_config_error(error: ConfigError) -> String {
  case error {
    DuplicateToolName(name) -> "two tools are named " <> name
    InvalidToolName(name) ->
      "the tool name "
      <> name
      <> " does not match ^[a-zA-Z0-9_-]{1,64}$, which providers require"
    ToolSchemaUnavailable(name) ->
      "the input codec of the tool " <> name <> " has no JSON Schema"
    CodeOnlyToolNotRead(name) ->
      "the tool "
      <> name
      <> " is callable only from code, which only a read (tool.read) may be"
    ReservedReadName(read, tool) ->
      "the read "
      <> read
      <> " is callable from code, but the code of the tool "
      <> tool
      <> " keeps that name for itself"
    AnswerSchemaUnavailable ->
      "the answer codec given to agent.with_answer has no JSON Schema"
    StatusLineWithoutView ->
      "agent.with_status_line needs a view: set agent.with_view"
    RecallScopeWithoutView ->
      "agent.with_recall_scope needs a view: set agent.with_view"
    InvalidIdentity(name, version) ->
      "the agent identity "
      <> name
      <> " version "
      <> int.to_string(version)
      <> " needs a name and a positive version"
    InvalidLimit(limit, value, minimum, maximum) ->
      bounds.describe(setter(limit), value, minimum, maximum)
    InvalidToolLimit(name, limit, value, minimum, maximum) ->
      bounds.describe(
        setter(limit) <> " of the tool " <> name,
        value,
        minimum,
        maximum,
      )
  }
}

/// One line for every problem `build` reported, in its order, joined
/// with `"; "`:
///
/// ```gleam
/// case agent.build(spec) {
///   Ok(desk) -> desk
///   Error(errors) -> panic as agent.describe_config_errors(errors)
/// }
/// ```
pub fn describe_config_errors(errors: List(ConfigError)) -> String {
  errors
  |> list.map(describe_config_error)
  |> string.join("; ")
}

fn setter(limit: Limit) -> String {
  case limit {
    MaxTurns -> "agent.with_max_turns"
    MaxConcurrency -> "agent.with_max_concurrency"
    TokenBudget -> "agent.with_token_budget"
    MaxChildren -> "agent.with_max_children"
    MaxDepth -> "agent.with_max_depth"
    PolicyTimeout -> "agent.with_policy_timeout (ms)"
    ModelRetryDelay -> "agent.with_model_retry_delay (ms)"
    CommandTimeout -> "agent.with_command_timeout (ms)"
    ModelTimeout -> "agent.with_model_timeout (ms)"
    ToolTimeout -> "agent.with_tool_timeout or tool.with_timeout (ms)"
    MaxResultBytes -> "agent.with_max_result_bytes"
    ApprovalExpiry -> "agent.with_approval_expiry (ms)"
    FamilyWork -> "budget.limits(work:)"
    FamilyChildren -> "budget.with_children"
    FamilyDepth -> "budget.with_depth"
    SettleWithin -> "tool.bind_settling's settle_within (ms)"
    ReplayAttempts -> "tool.with_replay"
    AnswerAttempts -> "agent.with_answer_attempts"
    ViewWindow -> "agent.with_view"
  }
}

fn admit(
  spec: Spec(context, answer),
) -> Result(Admitted(context), List(ConfigError)) {
  let tools = case spec.view_window {
    Some(_) -> list.append(spec.tools, view_core.tools())
    None -> spec.tools
  }
  let registry =
    registry.new(tools)
    |> result.map_error(list.map(_, tool_error))
  let ms = duration.to_milliseconds
  let timeout = fn(timeout) {
    case timeout {
      After(within) -> Some(ms(within))
      Infinity -> None
    }
  }
  let problems =
    bounds.check(
      [
        bounds.Bound(MaxTurns, Some(spec.max_turns), 1, largest),
        bounds.Bound(MaxConcurrency, Some(spec.max_concurrency), 1, largest),
        bounds.Bound(TokenBudget, spec.token_budget, 1, largest),
        bounds.Bound(
          MaxChildren,
          Some(spec.max_children),
          0,
          max_children_limit,
        ),
        bounds.Bound(MaxDepth, Some(spec.max_depth), 0, max_depth_limit),
        bounds.Bound(
          PolicyTimeout,
          Some(ms(spec.policy_timeout)),
          1,
          longest_timer,
        ),
        bounds.Bound(
          ModelRetryDelay,
          Some(ms(spec.model_retry_delay)),
          0,
          longest_timer / retry_delay_factor,
        ),
        bounds.Bound(
          CommandTimeout,
          Some(ms(spec.command_timeout)),
          1,
          longest_timer,
        ),
        bounds.Bound(
          ModelTimeout,
          timeout(spec.model_timeout),
          1,
          longest_timer,
        ),
        bounds.Bound(ToolTimeout, timeout(spec.tool_timeout), 1, longest_timer),
        bounds.Bound(MaxResultBytes, Some(spec.max_result_bytes), 1, largest),
        bounds.Bound(
          AnswerAttempts,
          Some(spec.answer_attempts),
          1,
          max_answer_attempts,
        ),
        bounds.Bound(ApprovalExpiry, timeout(spec.approval_expiry), 1, largest),
        bounds.Bound(ViewWindow, spec.view_window, 1, largest),
        ..bounds.family(
          spec.family_budget,
          work: FamilyWork,
          children: FamilyChildren,
          depth: FamilyDepth,
        )
      ],
      InvalidLimit,
    )
  let #(answer_schema, problems) = case answers.schema(spec.answer) {
    Ok(schema) -> #(schema, problems)
    Error(Nil) -> #(None, [AnswerSchemaUnavailable, ..problems])
  }
  let problems = case spec.view_window, spec.status_line {
    None, Some(_) -> [StatusLineWithoutView, ..problems]
    _, _ -> problems
  }
  let problems = case spec.view_window, spec.recall_scope {
    None, Some(_) -> [RecallScopeWithoutView, ..problems]
    _, _ -> problems
  }
  let problems = case spec.identity {
    DefinitionId(name, version) if name == "" || version < 1 -> [
      InvalidIdentity(name, version),
      ..problems
    ]
    DefinitionId(..) -> problems
  }
  case registry, problems {
    Ok(registry), [] ->
      Ok(Admitted(
        identity: spec.identity,
        model: spec.model,
        registry:,
        policy: spec.policy,
        system_prompt: spec.system_prompt,
        answer_schema:,
        check_answer: answers.check(spec.answer),
        answer_attempts: spec.answer_attempts,
        max_turns: spec.max_turns,
        max_concurrency: spec.max_concurrency,
        token_budget: spec.token_budget,
        policy_timeout: ms(spec.policy_timeout),
        model_retry_delay: ms(spec.model_retry_delay),
        command_timeout: ms(spec.command_timeout),
        model_timeout: timeout(spec.model_timeout),
        tool_timeout: timeout(spec.tool_timeout),
        max_result_bytes: spec.max_result_bytes,
        approval_expiry: timeout(spec.approval_expiry),
        family_budget: spec.family_budget,
        approvers: spec.approvers,
        children: dict.from_list(spec.children),
        max_children: spec.max_children,
        max_depth: spec.max_depth,
        recall_scope: spec.recall_scope,
        prompt_cache: spec.prompt_cache,
        view: option.map(spec.view_window, fn(window) {
          view_core.Setting(
            window:,
            status_line: option.unwrap(
              spec.status_line,
              view.default_status_line,
            ),
          )
        }),
      ))
    Ok(_), errors -> Error(errors)
    Error(tool_errors), errors -> Error(list.append(tool_errors, errors))
  }
}

fn tool_error(error: registry.RegistryError) -> ConfigError {
  case error {
    registry.DuplicateName(name) -> DuplicateToolName(name)
    registry.InvalidName(name) -> InvalidToolName(name)
    registry.SchemaUnavailable(name) -> ToolSchemaUnavailable(name)
    registry.CodeOnlyNotRead(name) -> CodeOnlyToolNotRead(name)
    registry.ReservedReadName(read, tool) -> ReservedReadName(read, tool)
    registry.InvalidToolLimit(name, limit, value, minimum, maximum) ->
      InvalidToolLimit(
        name,
        case limit {
          registry.SettleWithin -> SettleWithin
          registry.Timeout -> ToolTimeout
          registry.ReplayAttempts -> ReplayAttempts
        },
        value,
        minimum,
        maximum,
      )
  }
}
